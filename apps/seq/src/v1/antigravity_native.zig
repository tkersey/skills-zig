const std = @import("std");
const builtin = @import("builtin");
const trace_core = @import("trace_core");
const native = @import("native.zig");
const parallel = @import("parallel.zig");
const trace_adapter = @import("trace_adapter.zig");

const discovery_mod = trace_core.antigravity_discovery;
const PathIdentity = discovery_mod.PathIdentity;
const isUuid = trace_core.claude_parser.isUuid;
const statPathKindNoSymlink = discovery_mod.statPathKindNoSymlink;
const realPathMatchesTail = discovery_mod.realPathMatchesTail;
const variant_names = discovery_mod.transcript_variants;
const speculative_probe_entries_max: usize = discovery_mod.parent_probe_entries_max;
pub const resolveCanonicalLogInBrain = discovery_mod.resolveCanonicalLogInBrain;

const EdgeKind = enum(u8) { directory, sym_link, file, other };
const CaseMatch = enum(u8) { exact, wrong_case, unknown };
const Edge = struct { kind: EdgeKind, case_match: CaseMatch };
const EdgeResult = union(enum) {
    absent,
    present: Edge,
    unreadable: anyerror,
};

const ChainStep = struct {
    name: []const u8,
    allow_symlink: bool,
};

const ExactChainResult = union(enum) {
    absent,
    non_canonical,
    unreadable: anyerror,
    opened: struct {
        dir: std.Io.Dir,
        symlink_mask: u8,
    },
};

const StandardBrain = struct {
    real: []u8,
    direct: bool,
};

const PeeledComponent = struct {
    name: []const u8,
    full: []const u8,
    parent: []const u8,
};

fn peelTrailingComponent(path: []const u8) ?PeeledComponent {
    var end = path.len;
    while (end > 0) {
        while (end > 0 and std.fs.path.isSep(path[end - 1])) end -= 1;
        if (end == 0) return null;
        var start = end;
        while (start > 0 and !std.fs.path.isSep(path[start - 1])) start -= 1;
        const name = path[start..end];
        if (std.mem.eql(u8, name, ".")) {
            end = start;
            continue;
        }
        if (std.mem.eql(u8, name, "..")) return null;
        var parent_end = start;
        while (parent_end > 1 and std.fs.path.isSep(path[parent_end - 1])) parent_end -= 1;
        const parent: []const u8 = if (parent_end == 0) "." else path[0..parent_end];
        return .{ .name = name, .full = path[0..end], .parent = parent };
    }
    return null;
}

fn openNoFollowHandle(io: std.Io, parent: std.Io.Dir, path: []const u8) !?std.Io.File {
    const threaded = comptime std.Io.Threaded.io(undefined).vtable;
    if (io.vtable.dirOpenDir != threaded.dirOpenDir or
        io.vtable.fileRealPath != threaded.fileRealPath) return null;
    if (path.len == 0 or path.len >= std.posix.PATH_MAX) return null;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    if (builtin.os.tag == .macos) {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        const flags: std.c.O = .{
            .CLOEXEC = true,
            .SYMLINK = true,
            .NONBLOCK = true,
            .NOCTTY = true,
        };
        for (0..64) |_| {
            try io.checkCancel();
            const fd = std.c.openat(parent.handle, buf[0..path.len :0], flags);
            switch (std.posix.errno(fd)) {
                .SUCCESS => return .{ .handle = fd, .flags = .{ .nonblocking = false } },
                .INTR => continue,
                else => return null,
            }
        }
        return null;
    }
    if (builtin.os.tag == .linux) {
        try io.checkCancel();
        const flags: std.posix.O = .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true };
        const fd = std.posix.openat(parent.handle, path, flags, 0) catch return null;
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }
    return null;
}

fn caseMatchFromNoFollowHandle(
    io: std.Io,
    parent: std.Io.Dir,
    path: []const u8,
    expected_name: []const u8,
) !?CaseMatch {
    const file = (try openNoFollowHandle(io, parent, path)) orelse return null;
    defer file.close(io);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = file.realPath(io, &real_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    const actual = std.fs.path.basename(real_buf[0..len]);
    if (std.mem.eql(u8, actual, expected_name)) return .exact;
    if (std.ascii.eqlIgnoreCase(actual, expected_name)) return .wrong_case;
    return null;
}

fn mapExactStatus(status: discovery_mod.ExactCaseStatus) CaseMatch {
    return switch (status) {
        .match => .exact,
        .mismatch => .wrong_case,
        .unknown => .unknown,
    };
}

fn mapEdgeKind(kind: std.Io.File.Kind) EdgeKind {
    return switch (kind) {
        .directory => .directory,
        .sym_link => .sym_link,
        .file => .file,
        else => .other,
    };
}

fn checkSymlinkExactCase(io: std.Io, parent: std.Io.Dir, seg: []const u8) !CaseMatch {
    if (try caseMatchFromNoFollowHandle(io, parent, seg, seg)) |matched| return matched;
    return mapExactStatus(try discovery_mod.scanChildExactCase(io, parent, seg));
}

fn checkDirExactCase(io: std.Io, parent: std.Io.Dir, seg: []const u8) !CaseMatch {
    const first = mapExactStatus(try discovery_mod.checkChildExactCase(io, parent, seg));
    if (first != .unknown) return first;
    var opened = discovery_mod.openSearchDir(io, parent, seg, false) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .unknown,
    };
    defer opened.close(io);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = opened.realPath(io, &real_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .unknown,
    };
    const actual = std.fs.path.basename(real_buf[0..len]);
    if (std.mem.eql(u8, actual, seg)) return .exact;
    if (std.ascii.eqlIgnoreCase(actual, seg)) return .wrong_case;
    return .unknown;
}

fn inspectEdge(io: std.Io, parent: std.Io.Dir, seg: []const u8) !EdgeResult {
    const kind = (statPathKindNoSymlink(io, parent, seg) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .{ .unreadable = err },
    }) orelse return .absent;
    const edge_kind = mapEdgeKind(kind);
    const case_match: CaseMatch = switch (edge_kind) {
        .directory => try checkDirExactCase(io, parent, seg),
        .file => mapExactStatus(try discovery_mod.checkChildExactCase(io, parent, seg)),
        .sym_link, .other => try checkSymlinkExactCase(io, parent, seg),
    };
    return .{ .present = .{ .kind = edge_kind, .case_match = case_match } };
}

fn inspectEdgeDirectNoOpenParent(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    seg: []const u8,
) !EdgeResult {
    const kind = (statPathKindNoSymlink(io, dir, path) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .{ .unreadable = err },
    }) orelse return .absent;
    const base_dir = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
    const case_match = (try caseMatchFromNoFollowHandle(io, base_dir, path, seg)) orelse .unknown;
    return .{ .present = .{ .kind = mapEdgeKind(kind), .case_match = case_match } };
}

fn inspectEdgeAt(io: std.Io, dir: std.Io.Dir, path: []const u8) !EdgeResult {
    const peeled = peelTrailingComponent(path) orelse return .absent;
    if (std.mem.eql(u8, peeled.parent, ".")) return inspectEdge(io, dir, peeled.name);
    const opened_parent = discovery_mod.openSearchDir(io, dir, peeled.parent, true);
    var parent = opened_parent catch |err| switch (err) {
        error.Canceled => return err,
        error.FileNotFound, error.NotDir => return .absent,
        error.AccessDenied, error.PermissionDenied => return inspectEdgeDirectNoOpenParent(
            io,
            dir,
            peeled.full,
            peeled.name,
        ),
        else => return .{ .unreadable = err },
    };
    defer parent.close(io);
    return inspectEdge(io, parent, peeled.name);
}

fn requireExactEdge(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    allow_symlink: bool,
) !void {
    const edge = switch (try inspectEdgeAt(io, dir, path)) {
        .present => |e| e,
        .absent => return,
        .unreadable => |err| return err,
    };
    if (edge.case_match != .exact) return error.SessionPathNonCanonical;
    if (!allow_symlink and edge.kind == .sym_link) return error.SessionPathNonCanonical;
}

fn openChainStepDir(
    io: std.Io,
    cur: std.Io.Dir,
    step: ChainStep,
    edge_kind: EdgeKind,
    iterate: bool,
) !ExactChainResult {
    if (edge_kind == .sym_link) {
        if (!step.allow_symlink) return .non_canonical;
        const opened = (if (iterate)
            discovery_mod.openIterateSearchDir(io, cur, step.name, true)
        else
            discovery_mod.openSearchDir(io, cur, step.name, true)) catch |err| switch (err) {
            error.Canceled => return err,
            error.FileNotFound, error.NotDir => return .absent,
            else => return .{ .unreadable = err },
        };
        return .{ .opened = .{ .dir = opened, .symlink_mask = 1 } };
    }
    if (edge_kind != .directory) return if (step.allow_symlink) .absent else .non_canonical;
    const opened = (if (iterate)
        discovery_mod.openIterateSearchDir(io, cur, step.name, false)
    else
        discovery_mod.openSearchDir(io, cur, step.name, false)) catch |err| switch (err) {
        error.Canceled => return err,
        error.FileNotFound => return .absent,
        error.NotDir, error.SymLinkLoop => return .non_canonical,
        else => return .{ .unreadable = err },
    };
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = opened.realPath(io, &real_buf) catch |err| switch (err) {
        error.Canceled => {
            opened.close(io);
            return err;
        },
        else => {
            opened.close(io);
            return .{ .unreadable = err };
        },
    };
    if (!std.mem.eql(u8, std.fs.path.basename(real_buf[0..len]), step.name)) {
        opened.close(io);
        return .non_canonical;
    }
    return .{ .opened = .{ .dir = opened, .symlink_mask = 0 } };
}

fn openExactDirChain(
    io: std.Io,
    start_dir: std.Io.Dir,
    steps: []const ChainStep,
    iterate_leaf: bool,
) !ExactChainResult {
    std.debug.assert(steps.len > 0 and steps.len <= 8);
    var cur = start_dir;
    var owns_cur = false;
    var symlink_mask: u8 = 0;
    errdefer if (owns_cur) cur.close(io);
    for (steps, 0..) |step, idx| {
        const edge = switch (try inspectEdge(io, cur, step.name)) {
            .present => |e| e,
            .absent => {
                if (owns_cur) cur.close(io);
                return .absent;
            },
            .unreadable => |err| {
                if (owns_cur) cur.close(io);
                return .{ .unreadable = err };
            },
        };
        if (edge.case_match == .wrong_case or
            (edge.case_match == .unknown and edge.kind != .directory))
        {
            if (owns_cur) cur.close(io);
            return .non_canonical;
        }
        const is_last = idx + 1 == steps.len;
        const step_res = try openChainStepDir(io, cur, step, edge.kind, is_last and iterate_leaf);
        switch (step_res) {
            .opened => |o| {
                if (owns_cur) cur.close(io);
                cur = o.dir;
                owns_cur = true;
                if (o.symlink_mask != 0) symlink_mask |= @as(u8, 1) << @intCast(idx);
            },
            else => {
                if (owns_cur) cur.close(io);
                return step_res;
            },
        }
    }
    return .{ .opened = .{ .dir = cur, .symlink_mask = symlink_mask } };
}

fn probeStandardBrainAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: std.Io.Dir,
    steps: []const ChainStep,
    direct_mask: u8,
    propagate_unreadable: bool,
) !?StandardBrain {
    const opened = switch (try openExactDirChain(io, base_dir, steps, propagate_unreadable)) {
        .absent, .non_canonical => return null,
        .unreadable => |err| return if (propagate_unreadable) err else null,
        .opened => |o| o,
    };
    defer opened.dir.close(io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = opened.dir.realPath(io, &buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return if (propagate_unreadable) err else null,
    };
    return .{
        .real = try allocator.dupe(u8, buf[0..len]),
        .direct = (opened.symlink_mask & direct_mask) == 0,
    };
}

pub const PruneMode = union(enum) {
    none,
    auto,
    antigravity,
    configured: struct {
        app: []u8,
        brain: ?[]u8,
    },

    pub fn deinit(self: PruneMode, allocator: std.mem.Allocator) void {
        if (self != .configured) return;
        allocator.free(self.configured.app);
        if (self.configured.brain) |brain| allocator.free(brain);
    }
};

pub fn configuredMode(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    app: []const u8,
) !PruneMode {
    var app_dir = discovery_mod.openSearchDir(io, dir, app, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .auto,
    };
    defer app_dir.close(io);
    var app_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const app_len = app_dir.realPath(io, &app_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .auto,
    };
    const real = try allocator.dupe(u8, app_buf[0..app_len]);
    errdefer allocator.free(real);
    const brain_step = [_]ChainStep{.{ .name = "brain", .allow_symlink = true }};
    const brain_real: ?[]u8 = switch (try openExactDirChain(io, app_dir, &brain_step, false)) {
        .opened => |o| blk: {
            defer o.dir.close(io);
            var b_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const b_len = o.dir.realPath(io, &b_buf) catch |err| switch (err) {
                error.Canceled => return err,
                else => break :blk null,
            };
            break :blk try allocator.dupe(u8, b_buf[0..b_len]);
        },
        .absent, .non_canonical, .unreadable => null,
    };
    return .{ .configured = .{ .app = real, .brain = brain_real } };
}

const family_depth_max: usize = discovery_mod.ancestry_depth_max;

pub const Roots = struct {
    display_root: []u8,
    brain_roots: [][]u8,

    pub fn deinit(self: *Roots, allocator: std.mem.Allocator) void {
        allocator.free(self.display_root);
        for (self.brain_roots) |path| allocator.free(path);
        allocator.free(self.brain_roots);
        self.* = undefined;
    }
};

fn envValue(environment: ?*const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const map = environment orelse return null;
    const value = map.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

fn singleBrainRoots(allocator: std.mem.Allocator, brain: []const u8) !Roots {
    const display = try allocator.dupe(u8, brain);
    errdefer allocator.free(display);
    const list = try allocator.alloc([]u8, 1);
    errdefer allocator.free(list);
    list[0] = try allocator.dupe(u8, brain);
    return .{ .display_root = display, .brain_roots = list };
}

fn emptyBrainRoots(allocator: std.mem.Allocator, display: []const u8) !Roots {
    const duped = try allocator.dupe(u8, display);
    errdefer allocator.free(duped);
    return .{ .display_root = duped, .brain_roots = try allocator.alloc([]u8, 0) };
}

pub const CandidateRoots = struct {
    custom_brain: ?[]u8 = null,
    home_display: ?[]u8 = null,
    app_brain: ?[]u8 = null,
    cli_brain: ?[]u8 = null,

    pub fn deinit(self: *CandidateRoots, allocator: std.mem.Allocator) void {
        if (self.custom_brain) |p| allocator.free(p);
        if (self.home_display) |p| allocator.free(p);
        if (self.app_brain) |p| allocator.free(p);
        if (self.cli_brain) |p| allocator.free(p);
        self.* = undefined;
    }

    pub fn validateUtf8(self: CandidateRoots) !void {
        const items = .{ self.custom_brain, self.home_display, self.app_brain, self.cli_brain };
        inline for (items) |opt| {
            if (opt) |path| {
                if (!std.unicode.utf8ValidateSlice(path)) {
                    return error.ObservationSelectionNotUtf8;
                }
            }
        }
    }
};

pub fn resolveCandidateRootsAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) !CandidateRoots {
    const home_raw = envValue(environment, "HOME");
    const home_abs = if (home_raw) |h|
        try native.absolutePathAlloc(allocator, environment, h, io, dir)
    else
        null;
    defer if (home_abs) |h| allocator.free(h);
    var cli_brain = if (home_abs) |h|
        try std.fs.path.join(allocator, &.{ h, ".gemini", "antigravity-cli", "brain" })
    else
        null;
    errdefer if (cli_brain) |p| allocator.free(p);
    var app_brain = if (home_abs) |h|
        try std.fs.path.join(allocator, &.{ h, ".gemini", "antigravity", "brain" })
    else
        null;
    errdefer if (app_brain) |p| allocator.free(p);

    if (envValue(environment, "ANTIGRAVITY_APP_DATA_DIR")) |raw_dir| {
        const base = try native.absolutePathAlloc(allocator, environment, raw_dir, io, dir);
        defer allocator.free(base);
        const custom_brain = try std.fs.path.join(allocator, &.{ base, "brain" });
        errdefer allocator.free(custom_brain);
        const is_std_cli = cli_brain != null and std.mem.eql(u8, custom_brain, cli_brain.?);
        const is_std_app = app_brain != null and std.mem.eql(u8, custom_brain, app_brain.?);
        if (!is_std_cli and !is_std_app) {
            if (cli_brain) |p| allocator.free(p);
            if (app_brain) |p| allocator.free(p);
            return .{ .custom_brain = custom_brain };
        }
        allocator.free(custom_brain);
    }
    const home = home_abs orelse return error.EnvironmentVariableNotFound;
    const display = try std.fs.path.join(allocator, &.{ home, ".gemini" });
    const out = CandidateRoots{
        .home_display = display,
        .app_brain = app_brain,
        .cli_brain = cli_brain,
    };
    app_brain = null;
    cli_brain = null;
    return out;
}

pub fn validateDefaultRootsUtf8(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) !void {
    var candidates = try resolveCandidateRootsAlloc(allocator, environment, io, dir);
    defer candidates.deinit(allocator);
    try candidates.validateUtf8();
    const custom_brain = candidates.custom_brain orelse return;
    const home_raw = envValue(environment, "HOME") orelse return;
    const home_abs = try native.absolutePathAlloc(allocator, environment, home_raw, io, dir);
    defer allocator.free(home_abs);
    if (std.unicode.utf8ValidateSlice(home_abs)) return;
    const custom_app = std.fs.path.dirname(custom_brain) orelse return;
    if (try matchesStandardAppDir(allocator, io, dir, custom_app, home_abs)) {
        return error.ObservationSelectionNotUtf8;
    }
}

fn realDirPathAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) !?[]u8 {
    var opened = discovery_mod.openSearchDir(io, dir, path, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer opened.close(io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = opened.realPath(io, &buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    return try allocator.dupe(u8, buf[0..len]);
}

fn exactDirRealPathAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: std.Io.Dir,
    steps: []const ChainStep,
) !?[]u8 {
    const opened = switch (try openExactDirChain(io, base_dir, steps, false)) {
        .opened => |o| o,
        .absent, .non_canonical, .unreadable => return null,
    };
    defer opened.dir.close(io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = opened.dir.realPath(io, &buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    return try allocator.dupe(u8, buf[0..len]);
}

fn sameDirIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    a_in: []const u8,
    b_in: []const u8,
) !bool {
    var a = a_in;
    var b = b_in;
    const max_steps = std.Io.Dir.max_path_bytes / 2;
    for (0..max_steps) |_| {
        if (std.mem.eql(u8, a, b)) return true;
        const a_real = try realDirPathAlloc(allocator, io, dir, a);
        defer if (a_real) |p| allocator.free(p);
        const b_real = try realDirPathAlloc(allocator, io, dir, b);
        defer if (b_real) |p| allocator.free(p);
        if (a_real != null or b_real != null) {
            return a_real != null and b_real != null and std.mem.eql(u8, a_real.?, b_real.?);
        }
        const a_base = std.fs.path.basename(a);
        const b_base = std.fs.path.basename(b);
        if (a_base.len == 0 or !std.mem.eql(u8, a_base, b_base)) return false;
        const a_parent = std.fs.path.dirname(a) orelse return false;
        const b_parent = std.fs.path.dirname(b) orelse return false;
        if (std.mem.eql(u8, a_parent, a) or std.mem.eql(u8, b_parent, b)) return false;
        a = a_parent;
        b = b_parent;
    }
    return false;
}

fn matchesStandardAppDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    custom_app: []const u8,
    home_abs: []const u8,
) !bool {
    const base_name = std.fs.path.basename(custom_app);
    const custom_parent = std.fs.path.dirname(custom_app);
    const opened_home: ?std.Io.Dir =
        discovery_mod.openSearchDir(io, dir, home_abs, true) catch |err| switch (err) {
            error.Canceled => return err,
            else => null,
        };
    if (opened_home) |home_dir| {
        defer home_dir.close(io);
        if (try realDirPathAlloc(allocator, io, dir, custom_app)) |custom_real| {
            defer allocator.free(custom_real);
            for ([_][]const u8{ "antigravity-cli", "antigravity" }) |app_name| {
                const steps = [_]ChainStep{
                    .{ .name = ".gemini", .allow_symlink = true },
                    .{ .name = app_name, .allow_symlink = true },
                };
                if (try exactDirRealPathAlloc(allocator, io, home_dir, &steps)) |std_real| {
                    defer allocator.free(std_real);
                    if (std.mem.eql(u8, custom_real, std_real)) return true;
                }
            }
        }
        if (isStandardAppName(base_name)) {
            if (custom_parent) |parent| {
                if (try realDirPathAlloc(allocator, io, dir, parent)) |parent_real| {
                    defer allocator.free(parent_real);
                    const gem_step = [_]ChainStep{.{ .name = ".gemini", .allow_symlink = true }};
                    if (try exactDirRealPathAlloc(allocator, io, home_dir, &gem_step)) |gem_real| {
                        defer allocator.free(gem_real);
                        if (std.mem.eql(u8, parent_real, gem_real)) return true;
                    }
                }
            }
        }
    }
    if (!isStandardAppName(base_name)) return false;
    const parent = custom_parent orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(parent), ".gemini")) return false;
    const custom_home = std.fs.path.dirname(parent) orelse return false;
    return sameDirIdentity(allocator, io, dir, custom_home, home_abs);
}

fn resolveStandardRootsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    home_display: []const u8,
    app_brain: []const u8,
    cli_brain: []const u8,
) !Roots {
    const home_path = std.fs.path.dirname(home_display) orelse ".";
    var home_dir = discovery_mod.openSearchDir(io, dir, home_path, true) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return emptyBrainRoots(allocator, home_display),
        else => return err,
    };
    defer home_dir.close(io);
    const cli_steps = [_]ChainStep{
        .{ .name = ".gemini", .allow_symlink = true },
        .{ .name = "antigravity-cli", .allow_symlink = true },
        .{ .name = "brain", .allow_symlink = true },
    };
    const app_steps = [_]ChainStep{
        .{ .name = ".gemini", .allow_symlink = true },
        .{ .name = "antigravity", .allow_symlink = true },
        .{ .name = "brain", .allow_symlink = true },
    };
    const cli = try probeStandardBrainAlloc(allocator, io, home_dir, &cli_steps, 0b110, true);
    defer if (cli) |c| allocator.free(c.real);
    const app = try probeStandardBrainAlloc(allocator, io, home_dir, &app_steps, 0b110, true);
    defer if (app) |a| allocator.free(a.real);
    if (cli == null and app == null) return emptyBrainRoots(allocator, home_display);
    if (cli != null and app == null) return singleBrainRoots(allocator, cli_brain);
    if (app != null and cli == null) return singleBrainRoots(allocator, app_brain);
    if (std.mem.eql(u8, app.?.real, cli.?.real)) {
        const chosen = if (cli.?.direct and !app.?.direct) cli_brain else app_brain;
        return singleBrainRoots(allocator, chosen);
    }
    const display = try allocator.dupe(u8, home_display);
    errdefer allocator.free(display);
    const list = try allocator.alloc([]u8, 2);
    errdefer allocator.free(list);
    list[0] = try allocator.dupe(u8, app_brain);
    errdefer allocator.free(list[0]);
    list[1] = try allocator.dupe(u8, cli_brain);
    return .{ .display_root = display, .brain_roots = list };
}

fn resolveCustomStandardFallbackAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
    custom_brain: []const u8,
) !?Roots {
    const home_raw = envValue(environment, "HOME") orelse return null;
    const custom_app = std.fs.path.dirname(custom_brain) orelse return null;
    const home_abs = try native.absolutePathAlloc(allocator, environment, home_raw, io, dir);
    defer allocator.free(home_abs);
    if (!try matchesStandardAppDir(allocator, io, dir, custom_app, home_abs)) return null;
    const home_display = try std.fs.path.join(allocator, &.{ home_abs, ".gemini" });
    defer allocator.free(home_display);
    const app_brain = try std.fs.path.join(allocator, &.{ home_display, "antigravity", "brain" });
    defer allocator.free(app_brain);
    const cli_brain = try std.fs.path.join(
        allocator,
        &.{ home_display, "antigravity-cli", "brain" },
    );
    defer allocator.free(cli_brain);
    return try resolveStandardRootsAlloc(allocator, io, dir, home_display, app_brain, cli_brain);
}

pub fn resolveRootsAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) !Roots {
    var candidates = try resolveCandidateRootsAlloc(allocator, environment, io, dir);
    defer candidates.deinit(allocator);
    if (candidates.custom_brain) |custom_brain| {
        if (try resolveCustomStandardFallbackAlloc(
            allocator,
            environment,
            io,
            dir,
            custom_brain,
        )) |std_roots| {
            return std_roots;
        }
        const custom_app = std.fs.path.dirname(custom_brain) orelse ".";
        var app_dir = discovery_mod.openSearchDir(io, dir, custom_app, true) catch |err|
            switch (err) {
                error.FileNotFound, error.NotDir => return emptyBrainRoots(allocator, custom_brain),
                else => return err,
            };
        defer app_dir.close(io);
        const step = [_]ChainStep{.{ .name = "brain", .allow_symlink = true }};
        switch (try openExactDirChain(io, app_dir, &step, true)) {
            .opened => |o| {
                o.dir.close(io);
                return singleBrainRoots(allocator, custom_brain);
            },
            .absent, .non_canonical => return emptyBrainRoots(allocator, custom_brain),
            .unreadable => |err| return err,
        }
    }
    return resolveStandardRootsAlloc(
        allocator,
        io,
        dir,
        candidates.home_display.?,
        candidates.app_brain.?,
        candidates.cli_brain.?,
    );
}

pub fn probeDirectCandidatesAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_roots: []const []const u8,
    wanted: []const u8,
) !std.ArrayList([]u8) {
    var found: std.ArrayList([]u8) = .empty;
    errdefer native.freePaths(allocator, &found);
    if (!isUuid(wanted)) return found;
    for (brain_roots) |brain| {
        var opened = try discovery_mod.openSearchDir(io, dir, brain, true);
        opened.close(io);
        try verifyBrainBaseSpelling(io, dir, brain);
        if (try resolveCanonicalLogInBrain(allocator, io, dir, brain, wanted)) |canon| {
            errdefer allocator.free(canon);
            try found.append(allocator, canon);
        }
        try appendStandaloneCandidatesInBrain(allocator, io, dir, brain, wanted, &found);
    }
    return found;
}

fn appendStandaloneCandidatesInBrain(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain: []const u8,
    wanted: []const u8,
    found: *std.ArrayList([]u8),
) !void {
    for ([_][]const u8{ ".jsonl", ".jsonl.zst" }) |ext| {
        const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ wanted, ext });
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ brain, name });
        errdefer allocator.free(path);
        const kind = try statPathKindNoSymlink(io, dir, path);
        if (kind == .file and try realPathMatchesTail(io, dir, allocator, path, &.{name})) {
            try found.append(allocator, path);
        } else {
            allocator.free(path);
        }
    }
}

const TailComponents = struct {
    prev2: ?[]const u8 = null,
    prev: ?[]const u8 = null,
    last: ?[]const u8 = null,
};

fn pushPathComponents(tail: *TailComponents, part: []const u8) void {
    var idx: usize = 0;
    while (idx < part.len) {
        while (idx < part.len and std.fs.path.isSep(part[idx])) idx += 1;
        const start = idx;
        while (idx < part.len and !std.fs.path.isSep(part[idx])) idx += 1;
        if (idx == start) break;
        const comp = part[start..idx];
        if (std.mem.eql(u8, comp, ".")) continue;
        tail.prev2 = tail.prev;
        tail.prev = tail.last;
        tail.last = comp;
    }
}

fn lastThreeComponents(root: []const u8, rel_parent: []const u8) TailComponents {
    var tail: TailComponents = .{};
    pushPathComponents(&tail, root);
    pushPathComponents(&tail, rel_parent);
    return tail;
}

fn isCanonicalLogsDir(root: []const u8, rel_parent: []const u8) bool {
    const tail = lastThreeComponents(root, rel_parent);
    const last = tail.last orelse return false;
    const prev = tail.prev orelse return false;
    const prev2 = tail.prev2 orelse return false;
    return std.mem.eql(u8, last, "logs") and
        std.mem.eql(u8, prev, ".system_generated") and
        isUuid(prev2);
}

fn resolveEntryKind(
    io: std.Io,
    parent: std.Io.Dir,
    entry: std.Io.Dir.Entry,
) !?std.Io.File.Kind {
    if (entry.kind != .unknown) return entry.kind;
    return statPathKindNoSymlink(io, parent, entry.name);
}

fn dirHasAntigravityConversation(
    io: std.Io,
    brain_dir: std.Io.Dir,
    visited: *usize,
    entry_visit_max: usize,
) !bool {
    var iter = brain_dir.iterate();
    var found = false;
    while (try iter.next(io)) |entry| {
        visited.* += 1;
        if (visited.* > entry_visit_max) return error.SessionTraversalBoundExceeded;
        if (found or !isUuid(entry.name)) continue;
        const kind = (try resolveEntryKind(io, brain_dir, entry)) orelse continue;
        if (kind != .directory) continue;
        if (try hasConversationMarker(io, brain_dir, entry.name)) found = true;
    }
    return found;
}

fn hasConversationMarker(io: std.Io, brain: std.Io.Dir, name: []const u8) !bool {
    var child = discovery_mod.openSearchDir(io, brain, name, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return false,
        error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    defer child.close(io);
    return hasSystemGeneratedDir(io, child) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => false,
        else => return err,
    };
}

fn isStandardAppName(name: []const u8) bool {
    return std.mem.eql(u8, name, "antigravity") or
        std.mem.eql(u8, name, "antigravity-cli");
}

fn hasSystemGeneratedDir(io: std.Io, handle: std.Io.Dir) !bool {
    return discovery_mod.hasExactCaseChildDir(io, handle, ".system_generated");
}

fn speculativeBrainHasConversation(
    io: std.Io,
    parent: std.Io.Dir,
) !bool {
    const edge = switch (try inspectEdge(io, parent, "brain")) {
        .present => |e| e,
        .absent, .unreadable => return false,
    };
    if (edge.case_match != .exact) return false;
    if (edge.kind != .directory and edge.kind != .sym_link) return false;
    var brain = discovery_mod.openIterateSearchDir(
        io,
        parent,
        "brain",
        edge.kind == .sym_link,
    ) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer brain.close(io);
    return speculativeDirHasConversation(io, brain);
}

fn speculativeDirHasConversation(io: std.Io, brain_dir: std.Io.Dir) !bool {
    var iter = brain_dir.iterate();
    var seen: usize = 0;
    while (iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    }) |entry| {
        seen += 1;
        if (seen > speculative_probe_entries_max) return false;
        if (!isUuid(entry.name)) continue;
        const kind = (resolveEntryKind(io, brain_dir, entry) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        }) orelse continue;
        if (kind != .directory) continue;
        if (try hasConversationMarker(io, brain_dir, entry.name)) return true;
    }
    return false;
}

fn isAntigravityAppDir(
    io: std.Io,
    handle: std.Io.Dir,
    prune_mode: PruneMode,
    is_standard_app: bool,
    visited: *usize,
    entry_visit_max: usize,
) !bool {
    if (prune_mode == .none) return false;
    if (is_standard_app) return true;
    const edge = switch (try inspectEdge(io, handle, "brain")) {
        .present => |e| e,
        .absent, .unreadable => return false,
    };
    if (edge.case_match != .exact) return false;
    if (edge.kind != .directory and edge.kind != .sym_link) return false;
    if (prune_mode == .antigravity) {
        if (edge.kind == .directory) return true;
        var linked = discovery_mod.openSearchDir(io, handle, "brain", true) catch |err|
            switch (err) {
                error.Canceled => return err,
                error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => return true,
                error.FileNotFound, error.NotDir => return false,
                else => return err,
            };
        linked.close(io);
        return true;
    }
    const open_brain = discovery_mod.openIterateSearchDir(
        io,
        handle,
        "brain",
        edge.kind == .sym_link,
    );
    var brain = open_brain catch |err|
        switch (err) {
            error.Canceled => return err,
            error.AccessDenied,
            error.PermissionDenied,
            error.FileNotFound,
            error.NotDir,
            error.SymLinkLoop,
            => return false,
            else => return err,
        };
    defer brain.close(io);
    return dirHasAntigravityConversation(io, brain, visited, entry_visit_max);
}

fn speculativeGeminiHasStandardApp(io: std.Io, handle: std.Io.Dir) !bool {
    for ([_][]const u8{ "antigravity", "antigravity-cli" }) |app_name| {
        const edge = switch (try inspectEdge(io, handle, app_name)) {
            .present => |e| e,
            .absent, .unreadable => continue,
        };
        if (edge.case_match != .exact) continue;
        if (edge.kind == .directory) return true;
        if (edge.kind != .sym_link) continue;
        var linked = discovery_mod.openSearchDir(io, handle, app_name, true) catch |err|
            switch (err) {
                error.Canceled => return err,
                error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => return true,
                else => continue,
            };
        linked.close(io);
        return true;
    }
    return false;
}

fn isGeminiContainerDir(io: std.Io, handle: std.Io.Dir, prune_mode: PruneMode) !bool {
    if (prune_mode == .none) return false;
    return speculativeGeminiHasStandardApp(io, handle);
}

fn isSessionSourcePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".jsonl") or std.mem.endsWith(u8, path, ".jsonl.zst");
}

fn lessThanPath(_: void, left: []u8, right: []u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

pub fn collectPrunedJsonlPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    require_existing: bool,
    prune_mode: PruneMode,
    candidate_max: usize,
    entry_visit_max: usize,
) !std.ArrayList([]u8) {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer native.freePaths(allocator, &paths);
    var visited: usize = 0;
    try collectPrunedJsonlPathsInto(
        allocator,
        io,
        dir,
        root,
        require_existing,
        prune_mode,
        candidate_max,
        entry_visit_max,
        &visited,
        &paths,
    );
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    if (prune_mode != .none) try dedupTranscriptVariants(allocator, &paths);
    return paths;
}

const DirRole = enum(u8) {
    unrestricted,
    gemini_root,
    app_root,
    brain_root,
    conv_root,
    system_generated,
    canonical_logs,
    excluded,

    fn child(self: DirRole, name: []const u8) DirRole {
        return switch (self) {
            .gemini_root => if (isStandardAppName(name)) .app_root else .excluded,
            .app_root => if (std.mem.eql(u8, name, "brain")) .brain_root else .excluded,
            .brain_root => if (isUuid(name)) .conv_root else .excluded,
            .conv_root => if (std.mem.eql(u8, name, ".system_generated"))
                .system_generated
            else
                .excluded,
            .system_generated => if (std.mem.eql(u8, name, "logs")) .canonical_logs else .excluded,
            .canonical_logs, .excluded => .excluded,
            .unrestricted => .unrestricted,
        };
    }
};

const WalkFrame = struct {
    dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,
    rel_dir: []u8,
    owns_dir: bool,
    role: DirRole,
    linked: bool = false,
    best_log_prio: ?u8 = null,

    fn deinit(self: *WalkFrame, io: std.Io, allocator: std.mem.Allocator) void {
        if (self.owns_dir) self.dir.close(io);
        allocator.free(self.rel_dir);
        self.* = undefined;
    }
};

fn isSystemGeneratedDir(root: []const u8, rel_dir: []const u8) bool {
    const tail = lastThreeComponents(root, rel_dir);
    const last = tail.last orelse return false;
    const prev = tail.prev orelse return false;
    return std.mem.eql(u8, last, ".system_generated") and isUuid(prev);
}

fn resolveDirRole(
    io: std.Io,
    handle: std.Io.Dir,
    root: []const u8,
    rel_dir: []const u8,
    prune_mode: PruneMode,
    parent_role: DirRole,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    if (prune_mode == .none) return .unrestricted;
    if (parent_role != .unrestricted) return parent_role.child(std.fs.path.basename(rel_dir));
    if (configuredRole(prune_mode, root, rel_dir)) |role| return role;
    if (isCanonicalLogsDir(root, rel_dir)) return .canonical_logs;
    if (isSystemGeneratedDir(root, rel_dir)) return .system_generated;
    const tail = lastThreeComponents(root, rel_dir);
    if (tail.last) |last| {
        if (isUuid(last) and try hasSystemGeneratedDir(io, handle)) return .conv_root;
        const is_standard_brain = tail.prev != null and tail.prev2 != null and
            isStandardAppName(tail.prev.?) and std.mem.eql(u8, tail.prev2.?, ".gemini");
        if (std.mem.eql(u8, last, "brain") and
            (prune_mode == .antigravity or is_standard_brain or
                try dirHasAntigravityConversation(io, handle, visited, entry_visit_max)))
        {
            return .brain_root;
        }
        if (std.mem.eql(u8, last, ".gemini") and
            try isGeminiContainerDir(io, handle, prune_mode))
        {
            return .gemini_root;
        }
    }
    const is_standard_app = tail.last != null and tail.prev != null and
        isStandardAppName(tail.last.?) and std.mem.eql(u8, tail.prev.?, ".gemini");
    if (try isAntigravityAppDir(
        io,
        handle,
        prune_mode,
        is_standard_app,
        visited,
        entry_visit_max,
    )) {
        return .app_root;
    }
    return .unrestricted;
}

fn configuredRole(mode: PruneMode, root: []const u8, rel_dir: []const u8) ?DirRole {
    if (mode != .configured) return null;
    if (matchesWalkPath(mode.configured.app, root, rel_dir)) return .app_root;
    if (mode.configured.brain) |brain| {
        if (matchesWalkPath(brain, root, rel_dir)) return .brain_root;
    }
    return null;
}

fn matchesWalkPath(path: []const u8, root: []const u8, rel_dir: []const u8) bool {
    var root_end = root.len;
    while (root_end > 1 and std.fs.path.isSep(root[root_end - 1])) root_end -= 1;
    const trimmed = root[0..root_end];
    if (rel_dir.len == 0) return std.mem.eql(u8, path, trimmed);
    if (trimmed.len == 1 and std.fs.path.isSep(trimmed[0])) {
        return path.len == 1 + rel_dir.len and std.fs.path.isSep(path[0]) and
            std.mem.endsWith(u8, path, rel_dir);
    }
    return path.len == trimmed.len + 1 + rel_dir.len and
        std.mem.startsWith(u8, path, trimmed) and std.fs.path.isSep(path[trimmed.len]) and
        std.mem.endsWith(u8, path, rel_dir);
}

fn stripTrailingComponents(path: []const u8, count: usize) []const u8 {
    var end = path.len;
    var left = count;
    while (left > 0) {
        while (end > 0 and std.fs.path.isSep(path[end - 1])) end -= 1;
        if (end == 0) return if (path.len > 0 and std.fs.path.isSep(path[0])) "/" else ".";
        var start = end;
        while (start > 0 and !std.fs.path.isSep(path[start - 1])) start -= 1;
        const comp = path[start..end];
        end = start;
        if (std.mem.eql(u8, comp, ".")) continue;
        left -= 1;
    }
    while (end > 1 and std.fs.path.isSep(path[end - 1])) end -= 1;
    if (end == 0) return ".";
    return path[0..end];
}

fn isStandardAppNameIgnoreCase(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "antigravity") or
        std.ascii.eqlIgnoreCase(name, "antigravity-cli");
}

fn isStandardAppTarget(real_path: []const u8) bool {
    const base = std.fs.path.basename(real_path);
    if (!std.mem.eql(u8, base, "antigravity") and
        !std.mem.eql(u8, base, "antigravity-cli")) return false;
    const parent = std.fs.path.dirname(real_path) orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(parent), ".gemini");
}

fn verifyBrainBaseSpelling(io: std.Io, dir: std.Io.Dir, brain_base: []const u8) !void {
    const c0 = peelTrailingComponent(brain_base) orelse return;
    if (!std.ascii.eqlIgnoreCase(c0.name, "brain")) return;
    try requireExactEdge(io, dir, c0.full, true);
    const c1 = peelTrailingComponent(c0.parent) orelse return;
    if (!isStandardAppNameIgnoreCase(c1.name)) return;
    if (peelTrailingComponent(c1.parent)) |c2| {
        if (std.ascii.eqlIgnoreCase(c2.name, ".gemini")) {
            try requireExactEdge(io, dir, c1.full, true);
            try requireExactEdge(io, dir, c2.full, true);
            return;
        }
        const c2_edge = try inspectEdgeAt(io, dir, c2.full);
        if (c2_edge == .present and c2_edge.present.kind == .sym_link) {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (try probeAncestorRealPath(io, dir, c2.full, &buf)) |c2_real| {
                if (std.mem.eql(u8, std.fs.path.basename(c2_real), ".gemini")) {
                    try requireExactEdge(io, dir, c1.full, true);
                    return;
                }
            }
        }
    }
    const c1_edge = try inspectEdgeAt(io, dir, c1.full);
    if (c1_edge != .present or c1_edge.present.kind != .sym_link) return;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const c1_real = (try probeAncestorRealPath(io, dir, c1.full, &buf)) orelse return;
    if (!isStandardAppTarget(c1_real)) return;
    try requireExactEdge(io, dir, c1.full, true);
}

fn verifyCanonicalRootTail(
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    role: DirRole,
) !?std.Io.Dir {
    const tail = lastThreeComponents(root, "");
    var seg_buf: [3][]const u8 = undefined;
    const segments: []const []const u8 = switch (role) {
        .conv_root => blk: {
            seg_buf[0] = tail.last orelse return null;
            break :blk seg_buf[0..1];
        },
        .system_generated => blk: {
            seg_buf[0] = tail.prev orelse return null;
            seg_buf[1] = tail.last orelse return null;
            break :blk seg_buf[0..2];
        },
        .canonical_logs => blk: {
            seg_buf[0] = tail.prev2 orelse return null;
            seg_buf[1] = tail.prev orelse return null;
            seg_buf[2] = tail.last orelse return null;
            break :blk seg_buf[0..3];
        },
        else => return null,
    };
    const base = stripTrailingComponents(root, segments.len);
    const opened_chain = try discovery_mod.openCanonicalSubdirChain(io, dir, base, segments, true);
    var verified = switch (opened_chain) {
        .opened => |opened| opened,
        .non_canonical => return error.SessionPathNonCanonical,
        .absent => return error.FileNotFound,
        .unreadable => |err| return err,
    };
    errdefer verified.close(io);
    try verifyBrainBaseSpelling(io, dir, base);
    return verified;
}

fn verifyWrongCaseStructuralRoot(io: std.Io, dir: std.Io.Dir, root: []const u8) !void {
    const tail = lastThreeComponents(root, "");
    const last = tail.last orelse return;
    const prev = tail.prev orelse return;
    if (tail.prev2) |prev2| {
        if (isUuid(prev2) and std.ascii.eqlIgnoreCase(prev, ".system_generated") and
            std.ascii.eqlIgnoreCase(last, "logs") and
            (!std.mem.eql(u8, prev, ".system_generated") or !std.mem.eql(u8, last, "logs")))
        {
            const base = stripTrailingComponents(root, 3);
            try verifyCaseFoldedStructuralChain(
                io,
                dir,
                base,
                prev2,
                &.{ prev, last },
                &.{ ".system_generated", "logs" },
                null,
                null,
            );
            return;
        }
    }
    if (isUuid(prev) and std.ascii.eqlIgnoreCase(last, ".system_generated") and
        !std.mem.eql(u8, last, ".system_generated"))
    {
        const base = stripTrailingComponents(root, 2);
        try verifyCaseFoldedStructuralChain(
            io,
            dir,
            base,
            prev,
            &.{last},
            &.{".system_generated"},
            null,
            null,
        );
    }
}

fn canonicalAppAuxiliary(name: []const u8) ?[]const u8 {
    for ([_][]const u8{
        "annotations", "conversations", "scratch", "tasks", "messages", "steps", "chunks",
    }) |aux| {
        if (std.ascii.eqlIgnoreCase(aux, name)) return aux;
    }
    return null;
}

fn isAppAuxiliary(name: []const u8) bool {
    const aux = canonicalAppAuxiliary(name) orelse return false;
    return std.mem.eql(u8, aux, name);
}

fn isAppAuxiliaryCaseFolded(
    io: std.Io,
    dir: std.Io.Dir,
    seg_path: []const u8,
    seg_name: []const u8,
    is_lexical: bool,
) !bool {
    const aux = canonicalAppAuxiliary(seg_name) orelse return false;
    if (std.mem.eql(u8, aux, seg_name)) return true;
    if (!is_lexical) return false;
    const peeled = peelTrailingComponent(seg_path) orelse return false;
    var owned_parent: ?std.Io.Dir = null;
    defer if (owned_parent) |*p| p.close(io);
    const parent = if (std.mem.eql(u8, peeled.parent, ".")) dir else blk: {
        const opened = discovery_mod.openSearchDir(io, dir, peeled.parent, true) catch |err|
            switch (err) {
                error.Canceled => return err,
                else => return false,
            };
        owned_parent = opened;
        break :blk opened;
    };
    const requested = switch (try inspectEdge(io, parent, seg_name)) {
        .present => |e| e,
        .absent, .unreadable => return false,
    };
    if (requested.case_match != .wrong_case) return false;
    return switch (try inspectEdge(io, parent, aux)) {
        .present => |e| e.case_match == .exact,
        .absent, .unreadable => false,
    };
}

fn inheritChildRole(
    io: std.Io,
    dir: std.Io.Dir,
    role: DirRole,
    seg_path: []const u8,
    seg_name: []const u8,
    is_lexical: bool,
) !DirRole {
    return switch (role) {
        .gemini_root => if (isStandardAppNameIgnoreCase(seg_name)) blk: {
            if (is_lexical) try requireExactEdge(io, dir, seg_path, true);
            break :blk if (isStandardAppName(seg_name)) .app_root else .unrestricted;
        } else .unrestricted,
        .app_root => if (std.ascii.eqlIgnoreCase(seg_name, "brain")) blk: {
            if (is_lexical) try requireExactEdge(io, dir, seg_path, true);
            break :blk if (std.mem.eql(u8, seg_name, "brain")) .brain_root else .unrestricted;
        } else if (try isAppAuxiliaryCaseFolded(io, dir, seg_path, seg_name, is_lexical))
            .excluded
        else
            .unrestricted,
        .brain_root => if (isUuid(seg_name)) blk: {
            if (is_lexical) try requireExactEdge(io, dir, seg_path, false);
            break :blk .conv_root;
        } else .excluded,
        .conv_root => if (std.ascii.eqlIgnoreCase(seg_name, ".system_generated")) blk: {
            if (is_lexical) try requireExactEdge(io, dir, seg_path, false);
            break :blk if (std.mem.eql(u8, seg_name, ".system_generated"))
                .system_generated
            else
                .excluded;
        } else .excluded,
        .system_generated => if (std.ascii.eqlIgnoreCase(seg_name, "logs")) blk: {
            if (is_lexical) try requireExactEdge(io, dir, seg_path, false);
            break :blk if (std.mem.eql(u8, seg_name, "logs")) .canonical_logs else .excluded;
        } else .excluded,
        .canonical_logs, .excluded => .excluded,
        .unrestricted => .unrestricted,
    };
}

fn probeAncestorRealPath(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    buf: []u8,
) !?[]const u8 {
    var opened = discovery_mod.openSearchDir(io, dir, path, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer opened.close(io);
    const len = opened.realPath(io, buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    return buf[0..len];
}

fn speculativeAncestorDirHasConversation(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    next_name: ?[]const u8,
) !bool {
    var opened = discovery_mod.openSearchDir(io, dir, path, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer opened.close(io);
    if (next_name) |child| {
        if (isUuid(child) and try hasConversationMarker(io, opened, child)) return true;
    }
    var readable = opened.openDir(io, ".", .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer readable.close(io);
    return speculativeDirHasConversation(io, readable);
}

fn speculativeHasSystemGenerated(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    var opened = discovery_mod.openSearchDir(io, dir, path, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer opened.close(io);
    return hasSystemGeneratedDir(io, opened) catch |err| switch (err) {
        error.Canceled => return err,
        else => false,
    };
}

fn speculativeAncestorIsAppDir(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    mode: PruneMode,
) !bool {
    var opened = discovery_mod.openSearchDir(io, dir, path, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer opened.close(io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (opened.realPath(io, &buf)) |len| {
        if (configuredRole(mode, buf[0..len], "") == .app_root) return true;
    } else |err| switch (err) {
        error.Canceled => return err,
        else => {},
    }
    return speculativeBrainHasConversation(io, opened);
}

fn speculativePathGeminiHasStandardApp(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) !bool {
    var opened = discovery_mod.openSearchDir(io, dir, path, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer opened.close(io);
    return speculativeGeminiHasStandardApp(io, opened);
}

const LeafBrainCache = struct {
    checked: bool = false,
    result: bool = false,

    fn check(
        self: *LeafBrainCache,
        io: std.Io,
        leaf: std.Io.Dir,
        visited: *usize,
        entry_visit_max: usize,
    ) !bool {
        if (!self.checked) {
            self.result = try dirHasAntigravityConversation(io, leaf, visited, entry_visit_max);
            self.checked = true;
        }
        return self.result;
    }
};

fn tryEnterRoleAtPart(
    io: std.Io,
    dir: std.Io.Dir,
    root_dir: ?std.Io.Dir,
    part_path: []const u8,
    part_name: []const u8,
    next_name: ?[]const u8,
    mode: PruneMode,
    is_lexical: bool,
    leaf_cache: *LeafBrainCache,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    if (configuredRole(mode, part_path, "")) |cfg| return cfg;
    if (std.ascii.eqlIgnoreCase(part_name, ".gemini")) {
        const is_gem = if (next_name) |next|
            isStandardAppNameIgnoreCase(next)
        else if (root_dir) |leaf|
            try speculativeGeminiHasStandardApp(io, leaf)
        else
            try speculativePathGeminiHasStandardApp(io, dir, part_path);
        if (is_gem) {
            if (is_lexical) try requireExactEdge(io, dir, part_path, true);
            return if (std.mem.eql(u8, part_name, ".gemini")) .gemini_root else .unrestricted;
        }
    }
    if (std.ascii.eqlIgnoreCase(part_name, "brain")) {
        const is_brain = if (next_name == null and root_dir != null)
            mode == .antigravity or
                try leaf_cache.check(io, root_dir.?, visited, entry_visit_max)
        else
            try speculativeAncestorDirHasConversation(io, dir, part_path, next_name);
        if (is_brain) {
            if (is_lexical) try requireExactEdge(io, dir, part_path, true);
            return if (std.mem.eql(u8, part_name, "brain")) .brain_root else .unrestricted;
        }
    }
    if (isUuid(part_name)) {
        const has_sys = if (next_name == null and root_dir != null)
            try hasSystemGeneratedDir(io, root_dir.?)
        else
            try speculativeHasSystemGenerated(io, dir, part_path);
        if (has_sys) {
            if (is_lexical) try requireExactEdge(io, dir, part_path, false);
            return .conv_root;
        }
    }
    if (next_name) |next| {
        if (canonicalAppAuxiliary(next) != null or
            (mode == .configured and std.ascii.eqlIgnoreCase(next, "brain")))
        {
            if (try speculativeAncestorIsAppDir(io, dir, part_path, mode)) return .app_root;
        }
    }
    return .unrestricted;
}

fn tracePhysicalRole(
    io: std.Io,
    dir: std.Io.Dir,
    real: []const u8,
    root_dir: ?std.Io.Dir,
    trailing_child: ?[]const u8,
    mode: PruneMode,
    leaf_cache: *LeafBrainCache,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    var role: DirRole = .unrestricted;
    var parts = std.fs.path.componentIterator(real);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, ".")) continue;
        if (std.mem.eql(u8, part.name, "..")) {
            role = .unrestricted;
            continue;
        }
        const next_name = peekNonDotNext(parts) orelse trailing_child;
        if (role != .unrestricted) {
            const next = try inheritChildRole(io, dir, role, part.path, part.name, false);
            role = configuredRole(mode, part.path, "") orelse next;
            if (role != .unrestricted) continue;
        }
        role = try tryEnterRoleAtPart(
            io,
            dir,
            if (next_name == null) root_dir else null,
            part.path,
            part.name,
            next_name,
            mode,
            false,
            leaf_cache,
            visited,
            entry_visit_max,
        );
    }
    return role;
}

fn peekNonDotNext(parts: std.fs.path.NativeComponentIterator) ?[]const u8 {
    var copy = parts;
    while (copy.next()) |p| {
        if (!std.mem.eql(u8, p.name, ".")) return p.name;
    }
    return null;
}

fn isUuidIgnoreCase(name: []const u8) bool {
    if (name.len != 36) return false;
    var low: [36]u8 = undefined;
    for (name, &low) |c, *o| o.* = std.ascii.toLower(c);
    return isUuid(&low);
}

fn isStructuralNameForRole(role: DirRole, name: []const u8) bool {
    return switch (role) {
        .gemini_root => std.ascii.eqlIgnoreCase(name, ".gemini"),
        .app_root => isStandardAppNameIgnoreCase(name),
        .brain_root => std.ascii.eqlIgnoreCase(name, "brain"),
        .conv_root => isUuidIgnoreCase(name),
        .system_generated => std.ascii.eqlIgnoreCase(name, ".system_generated"),
        .canonical_logs => std.ascii.eqlIgnoreCase(name, "logs"),
        .unrestricted, .excluded => false,
    };
}

fn isStructuralNameForTarget(role: DirRole, name: []const u8, real_path: []const u8) bool {
    if (role == .app_root) {
        return isStandardAppNameIgnoreCase(name) and isStandardAppTarget(real_path);
    }
    return isStructuralNameForRole(role, name);
}

fn configuredRoleAtPath(
    io: std.Io,
    dir: std.Io.Dir,
    mode: PruneMode,
    part_path: []const u8,
    part_name: []const u8,
    may_differ: bool,
) !?DirRole {
    if (mode != .configured) return null;
    if (configuredRole(mode, part_path, "")) |cfg| {
        if (isStructuralNameForTarget(cfg, part_name, mode.configured.app)) {
            try requireExactEdge(io, dir, part_path, true);
        }
        return cfg;
    }
    if (!may_differ) return null;
    const app_base = std.fs.path.basename(mode.configured.app);
    const brain_hit = mode.configured.brain != null and
        std.ascii.eqlIgnoreCase(part_name, std.fs.path.basename(mode.configured.brain.?));
    if (!std.ascii.eqlIgnoreCase(part_name, app_base) and !brain_hit) {
        const edge = try inspectEdgeAt(io, dir, part_path);
        if (edge != .present or edge.present.kind != .sym_link) return null;
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const actual = (try probeAncestorRealPath(io, dir, part_path, &buf)) orelse return null;
    const cfg = configuredRole(mode, actual, "") orelse return null;
    if (isStructuralNameForTarget(cfg, part_name, actual)) {
        try requireExactEdge(io, dir, part_path, true);
    }
    return cfg;
}

fn resolveSymlinkRole(
    io: std.Io,
    dir: std.Io.Dir,
    root_dir: ?std.Io.Dir,
    part_path: []const u8,
    part_name: []const u8,
    next_name: ?[]const u8,
    mode: PruneMode,
    leaf_cache: *LeafBrainCache,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    const edge = try inspectEdgeAt(io, dir, part_path);
    if (edge != .present or edge.present.kind != .sym_link) return .unrestricted;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const actual = (try probeAncestorRealPath(io, dir, part_path, &buf)) orelse
        return .unrestricted;
    const resolved = try tracePhysicalRole(
        io,
        dir,
        actual,
        root_dir,
        next_name,
        mode,
        leaf_cache,
        visited,
        entry_visit_max,
    );
    if (isStructuralNameForTarget(resolved, part_name, actual) and
        edge.present.case_match != .exact)
    {
        return error.SessionPathNonCanonical;
    }
    return resolved;
}

fn resolveUnrestrictedLexicalRole(
    io: std.Io,
    dir: std.Io.Dir,
    root_dir: std.Io.Dir,
    part_path: []const u8,
    part_name: []const u8,
    next_name: ?[]const u8,
    may_differ: bool,
    mode: PruneMode,
    leaf_cache: *LeafBrainCache,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    if (try configuredRoleAtPath(io, dir, mode, part_path, part_name, may_differ)) |cfg| {
        return cfg;
    }
    if (may_differ) {
        const linked = try resolveSymlinkRole(
            io,
            dir,
            if (next_name == null) root_dir else null,
            part_path,
            part_name,
            next_name,
            mode,
            leaf_cache,
            visited,
            entry_visit_max,
        );
        if (linked != .unrestricted) return linked;
    }
    return tryEnterRoleAtPart(
        io,
        dir,
        if (next_name == null) root_dir else null,
        part_path,
        part_name,
        next_name,
        mode,
        true,
        leaf_cache,
        visited,
        entry_visit_max,
    );
}

fn traceLexicalRootRole(
    io: std.Io,
    dir: std.Io.Dir,
    root_dir: std.Io.Dir,
    root: []const u8,
    real: []const u8,
    mode: PruneMode,
    leaf_cache: *LeafBrainCache,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    var role: DirRole = .unrestricted;
    var prev_exact_brain = false;
    const may_differ = !std.mem.eql(u8, root, real);
    var parts = std.fs.path.componentIterator(root);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, ".")) continue;
        if (std.mem.eql(u8, part.name, "..")) {
            role = .unrestricted;
            prev_exact_brain = false;
            continue;
        }
        const next_name = peekNonDotNext(parts);
        if (role != .unrestricted) {
            const next = try inheritChildRole(io, dir, role, part.path, part.name, true);
            role = (try configuredRoleAtPath(
                io,
                dir,
                mode,
                part.path,
                part.name,
                may_differ,
            )) orelse next;
            if (role != .unrestricted) {
                prev_exact_brain = std.mem.eql(u8, part.name, "brain");
                continue;
            }
            prev_exact_brain = false;
        }
        if (prev_exact_brain and isUuid(part.name)) {
            switch (try inspectEdgeAt(io, dir, part.path)) {
                .present => |e| if (e.kind == .sym_link) return error.SessionPathNonCanonical,
                .absent, .unreadable => {},
            }
        }
        role = try resolveUnrestrictedLexicalRole(
            io,
            dir,
            root_dir,
            part.path,
            part.name,
            next_name,
            may_differ,
            mode,
            leaf_cache,
            visited,
            entry_visit_max,
        );
        prev_exact_brain = std.mem.eql(u8, part.name, "brain");
    }
    return role;
}

fn declaredRole(root: []const u8, mode: PruneMode) DirRole {
    var parts = std.fs.path.componentIterator(root);
    var gemini = false;
    var role: DirRole = .unrestricted;
    while (parts.next()) |part| {
        if (configuredRole(mode, part.path, "")) |configured| {
            role = configured;
        } else if (role == .app_root and !isAppAuxiliary(part.name) and
            !std.mem.eql(u8, part.name, "brain"))
        {
            role = .unrestricted;
        } else if (role != .unrestricted) {
            role = role.child(part.name);
        } else if (gemini and isStandardAppName(part.name)) {
            role = .app_root;
        }
        gemini = std.mem.eql(u8, part.name, ".gemini");
    }
    return role;
}

fn walkRootRole(
    io: std.Io,
    dir: std.Io.Dir,
    opened: std.Io.Dir,
    root: []const u8,
    real: []const u8,
    mode: PruneMode,
    visited: *usize,
    entry_visit_max: usize,
) !DirRole {
    var leaf_cache = LeafBrainCache{};
    var role = try traceLexicalRootRole(
        io,
        dir,
        opened,
        root,
        real,
        mode,
        &leaf_cache,
        visited,
        entry_visit_max,
    );
    if (role == .unrestricted and !std.mem.eql(u8, root, real)) {
        role = try tracePhysicalRole(
            io,
            dir,
            real,
            opened,
            null,
            mode,
            &leaf_cache,
            visited,
            entry_visit_max,
        );
    }
    if (role == .excluded and mode == .antigravity) {
        if (peelTrailingComponent(root)) |leaf| {
            if (std.mem.eql(u8, leaf.name, "brain")) {
                try requireExactEdge(io, dir, leaf.full, true);
                try verifyBrainBaseSpelling(io, dir, leaf.full);
                return .brain_root;
            }
        }
    }
    if (role != .unrestricted) return role;
    if (try isAntigravityAppDir(io, opened, mode, false, visited, entry_visit_max)) {
        return .app_root;
    }
    if (mode == .antigravity) {
        const tail = lastThreeComponents(root, "");
        if (tail.last) |last| {
            if (isUuid(last)) return .conv_root;
        }
        return .brain_root;
    }
    return .unrestricted;
}

fn rootTailRole(root: []const u8, role: DirRole) DirRole {
    if (isCanonicalLogsDir(root, "")) return .canonical_logs;
    if (isSystemGeneratedDir(root, "")) return .system_generated;
    const tail = lastThreeComponents(root, "");
    if (isUuid(tail.last orelse return .unrestricted) and
        (role == .conv_root or std.mem.eql(u8, tail.prev orelse "", "brain"))) return .conv_root;
    return .unrestricted;
}

fn walkCandidateRoot(
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    real: []const u8,
    role: DirRole,
    mode: PruneMode,
) ![]const u8 {
    const depth: usize = switch (role) {
        .brain_root => 0,
        .conv_root => 1,
        .system_generated => 2,
        .canonical_logs => 3,
        else => return root,
    };
    const physical = stripTrailingComponents(real, depth);
    const lexical = stripTrailingComponents(root, depth);
    if (!std.mem.eql(u8, std.fs.path.basename(physical), "brain")) return root;
    if (!std.mem.eql(u8, std.fs.path.basename(lexical), "brain")) return real;
    if (mode == .antigravity or std.mem.eql(u8, physical, lexical)) return root;
    if (declaredRole(lexical, mode) == .brain_root) return root;
    const parent = std.fs.path.dirname(lexical) orelse ".";
    var app = discovery_mod.openSearchDir(io, dir, parent, true) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return root,
        else => return err,
    };
    defer app.close(io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const owner = buf[0..try app.realPath(io, &buf)];
    if (std.mem.eql(u8, owner, std.fs.path.dirname(physical) orelse "")) return root;
    if (declaredRole(owner, mode) == .app_root) return root;
    const annotations = statPathKindNoSymlink(io, app, "annotations") catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return root,
        else => return err,
    };
    if (annotations != null) return root;
    return if (std.fs.path.isAbsolute(root)) real else root;
}

const OpenedWalkRoot = struct {
    dir: std.Io.Dir,
    role: DirRole,
    path: []const u8,
    lookup: []const u8,
    index: ?*CandidateIndex = null,
};

fn openAndVerifyWalkRoot(
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    require_existing: bool,
    prune_mode: PruneMode,
    visited: *usize,
    entry_visit_max: usize,
    buf: []u8,
) !?OpenedWalkRoot {
    if (prune_mode != .none) try verifyWrongCaseStructuralRoot(io, dir, root);
    var root_dir = discovery_mod.openIterateSearchDir(io, dir, root, true) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => {
                if (require_existing) return error.SessionRootUnavailable;
                return null;
            },
            else => return err,
        };
    errdefer root_dir.close(io);
    if (prune_mode == .none) return .{
        .dir = root_dir,
        .role = .unrestricted,
        .path = root,
        .lookup = root,
    };
    const real = buf[0..try root_dir.realPath(io, buf)];
    const role = try walkRootRole(
        io,
        dir,
        root_dir,
        root,
        real,
        prune_mode,
        visited,
        entry_visit_max,
    );
    if (role == .excluded) {
        root_dir.close(io);
        return null;
    }
    const lexical = rootTailRole(root, role);
    const tail = if (lexical == .unrestricted) role else lexical;
    const physical = lexical != tail and
        (tail == .conv_root or tail == .system_generated or tail == .canonical_logs);
    const path = if (physical) real else root;
    if (verifyCanonicalRootTail(io, dir, path, tail)) |maybe_verified| {
        if (maybe_verified) |verified| {
            root_dir.close(io);
            root_dir = verified;
        }
    } else |err| switch (err) {
        error.FileNotFound => {
            if (require_existing) return error.SessionRootUnavailable;
            root_dir.close(io);
            return null;
        },
        else => return err,
    }
    const source = try walkCandidateRoot(io, dir, path, real, role, prune_mode);
    return .{ .dir = root_dir, .role = role, .path = source, .lookup = real };
}

pub fn collectPrunedJsonlPathsInto(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    require_existing: bool,
    prune_mode: PruneMode,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    paths: *std.ArrayList([]u8),
) !void {
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var opened = (try openAndVerifyWalkRoot(
        io,
        dir,
        root,
        require_existing,
        prune_mode,
        visited,
        entry_visit_max,
        &real_buf,
    )) orelse return;
    defer opened.dir.close(io);
    var index = CandidateIndex{};
    defer index.deinit(allocator);
    if (opened.role == .unrestricted and prune_mode != .none) opened.index = &index;
    if (opened.index == null and parallel.canParallelize(io, allocator, 2)) {
        const start_visited = visited.*;
        const start_paths_len = paths.items.len;
        if (try tryCollectPrunedJsonlPathsParallel(
            allocator,
            io,
            opened,
            prune_mode,
            candidate_max,
            entry_visit_max,
            visited,
            paths,
        )) return;
        for (paths.items[start_paths_len..]) |p| allocator.free(p);
        paths.items.len = start_paths_len;
        visited.* = start_visited;
    }
    try collectPrunedJsonlPathsSequential(
        allocator,
        io,
        opened,
        prune_mode,
        candidate_max,
        entry_visit_max,
        visited,
        paths,
    );
}

fn collectPrunedJsonlPathsSequential(
    allocator: std.mem.Allocator,
    io: std.Io,
    opened: OpenedWalkRoot,
    prune_mode: PruneMode,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    paths: *std.ArrayList([]u8),
) !void {
    var stack: std.ArrayList(WalkFrame) = .empty;
    defer {
        for (stack.items) |*frame| frame.deinit(io, allocator);
        stack.deinit(allocator);
    }
    try stack.ensureUnusedCapacity(allocator, 1);
    stack.appendAssumeCapacity(.{
        .dir = opened.dir,
        .iter = opened.dir.iterate(),
        .rel_dir = try allocator.dupe(u8, ""),
        .owns_dir = false,
        .role = opened.role,
    });
    while (stack.items.len > 0) {
        try stepWalkFrame(
            allocator,
            io,
            opened,
            prune_mode,
            candidate_max,
            entry_visit_max,
            visited,
            &stack,
            paths,
        );
    }
}

const TopWalkChild = struct {
    name: []u8,
    link: bool,
};

const SubtreeWalkSlot = struct {
    paths: std.ArrayList([]u8) = .empty,
    visited: usize = 0,
    err: ?anyerror = null,

    fn deinit(self: *SubtreeWalkSlot, allocator: std.mem.Allocator) void {
        for (self.paths.items) |p| allocator.free(p);
        self.paths.deinit(allocator);
    }
};

fn collectRootChildrenForParallel(
    allocator: std.mem.Allocator,
    io: std.Io,
    opened: OpenedWalkRoot,
    root_frame: *WalkFrame,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    paths: *std.ArrayList([]u8),
    children: *std.ArrayList(TopWalkChild),
) !bool {
    while (root_frame.iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    }) |entry| {
        visited.* += 1;
        if (visited.* > entry_visit_max) return false;
        const kind = (resolveEntryKind(io, opened.dir, entry) catch |err| switch (err) {
            error.Canceled => return err,
            else => return false,
        }) orelse continue;
        const link = kind == .sym_link and
            (opened.role == .gemini_root or opened.role == .app_root);
        if (kind == .directory or link) {
            if (opened.role.child(entry.name) == .excluded) continue;
            if (opened.role == .gemini_root and
                (skipSharedBrain(allocator, io, opened.dir, entry.name) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => return err,
                    else => return false,
                })) continue;
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try children.append(allocator, .{
                .name = name,
                .link = link,
            });
            continue;
        }
        if (kind != .file or !isSessionSourcePath(entry.name)) continue;
        handleWalkFile(
            allocator,
            io,
            opened,
            root_frame,
            entry.name,
            candidate_max,
            paths,
        ) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return false,
        };
    }
    return true;
}

fn tryCollectPrunedJsonlPathsParallel(
    allocator: std.mem.Allocator,
    io: std.Io,
    opened: OpenedWalkRoot,
    prune_mode: PruneMode,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    paths: *std.ArrayList([]u8),
) !bool {
    var root_frame = WalkFrame{
        .dir = opened.dir,
        .iter = opened.dir.iterate(),
        .rel_dir = "",
        .owns_dir = false,
        .role = opened.role,
    };
    var children: std.ArrayList(TopWalkChild) = .empty;
    defer {
        for (children.items) |child| allocator.free(child.name);
        children.deinit(allocator);
    }
    if (!try collectRootChildrenForParallel(
        allocator,
        io,
        opened,
        &root_frame,
        candidate_max,
        entry_visit_max,
        visited,
        paths,
        &children,
    )) return false;
    if (root_frame.best_log_prio) |prio| {
        appendCandidatePath(
            allocator,
            io,
            opened,
            &root_frame,
            variant_names[prio],
            candidate_max,
            paths,
        ) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return false,
        };
    }
    if (children.items.len == 0) return true;
    return walkTopChildrenParallel(
        allocator,
        io,
        opened,
        &root_frame,
        children.items,
        prune_mode,
        candidate_max,
        entry_visit_max,
        visited,
        paths,
    );
}

fn walkSubtreeWorker(
    allocator: std.mem.Allocator,
    io: std.Io,
    opened: OpenedWalkRoot,
    root_frame: *const WalkFrame,
    child: TopWalkChild,
    prune_mode: PruneMode,
    rem_candidates: usize,
    rem_visits: usize,
    slot: *SubtreeWalkSlot,
) void {
    var stack: std.ArrayList(WalkFrame) = .empty;
    defer {
        for (stack.items) |*frame| frame.deinit(io, allocator);
        stack.deinit(allocator);
    }
    pushChildFrame(
        allocator,
        io,
        opened.lookup,
        prune_mode,
        rem_visits,
        &slot.visited,
        root_frame,
        child.link,
        child.name,
        &stack,
    ) catch |e| {
        slot.err = e;
        return;
    };
    while (stack.items.len > 0) {
        stepWalkFrame(
            allocator,
            io,
            opened,
            prune_mode,
            rem_candidates,
            rem_visits,
            &slot.visited,
            &stack,
            &slot.paths,
        ) catch |e| {
            slot.err = e;
            return;
        };
    }
}

fn dispatchWalkChildren(
    allocator: std.mem.Allocator,
    work_alloc: std.mem.Allocator,
    io: std.Io,
    opened: OpenedWalkRoot,
    root_frame: *const WalkFrame,
    children: []const TopWalkChild,
    prune_mode: PruneMode,
    rem_candidates: usize,
    rem_visits: usize,
    slots: []SubtreeWalkSlot,
) void {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        opened: OpenedWalkRoot,
        root_frame: *const WalkFrame,
        children: []const TopWalkChild,
        prune_mode: PruneMode,
        rem_candidates: usize,
        rem_visits: usize,
        slots: []SubtreeWalkSlot,

        fn work(self: @This(), idx: usize) void {
            walkSubtreeWorker(
                self.allocator,
                self.io,
                self.opened,
                self.root_frame,
                self.children[idx],
                self.prune_mode,
                self.rem_candidates,
                self.rem_visits,
                &self.slots[idx],
            );
        }
    };
    const ctx = Ctx{
        .allocator = work_alloc,
        .io = io,
        .opened = opened,
        .root_frame = root_frame,
        .children = children,
        .prune_mode = prune_mode,
        .rem_candidates = rem_candidates,
        .rem_visits = rem_visits,
        .slots = slots,
    };
    if (children.len >= 4) {
        parallel.runIndexed(io, allocator, children.len, ctx, Ctx.work);
    } else {
        for (0..children.len) |idx| ctx.work(idx);
    }
}

fn walkTopChildrenParallel(
    allocator: std.mem.Allocator,
    io: std.Io,
    opened: OpenedWalkRoot,
    root_frame: *const WalkFrame,
    children: []const TopWalkChild,
    prune_mode: PruneMode,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    paths: *std.ArrayList([]u8),
) !bool {
    const work_alloc = parallel.workerAllocator(allocator);
    const slots = try allocator.alloc(SubtreeWalkSlot, children.len);
    defer {
        for (slots) |*slot| slot.deinit(work_alloc);
        allocator.free(slots);
    }
    @memset(slots, .{});
    dispatchWalkChildren(
        allocator,
        work_alloc,
        io,
        opened,
        root_frame,
        children,
        prune_mode,
        candidate_max -| paths.items.len,
        entry_visit_max -| visited.*,
        slots,
    );
    var total_visited = visited.*;
    var total_paths = paths.items.len;
    for (slots) |slot| {
        if (slot.err) |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return false,
        };
        total_visited = std.math.add(usize, total_visited, slot.visited) catch return false;
        if (total_visited > entry_visit_max) return false;
        total_paths = std.math.add(usize, total_paths, slot.paths.items.len) catch return false;
        if (total_paths > candidate_max) return false;
    }
    const move_direct = parallel.sameAllocator(work_alloc, allocator);
    try paths.ensureTotalCapacity(allocator, total_paths);
    for (slots) |*slot| {
        if (move_direct) {
            paths.appendSliceAssumeCapacity(slot.paths.items);
            slot.paths.items.len = 0;
        } else {
            for (slot.paths.items) |p| {
                paths.appendAssumeCapacity(try allocator.dupe(u8, p));
            }
        }
    }
    visited.* = total_visited;
    return true;
}

const CandidateIndex = struct {
    const Item = struct { index: usize, physical: ?[]u8 = null };
    by_path: std.StringHashMapUnmanaged(Item) = .empty,

    fn deinit(self: *CandidateIndex, allocator: std.mem.Allocator) void {
        var iter = self.by_path.valueIterator();
        while (iter.next()) |item| {
            if (item.physical) |p| allocator.free(p);
        }
        self.by_path.deinit(allocator);
    }

    fn key(root: []const u8, path: []const u8) []const u8 {
        if (!std.mem.startsWith(u8, path, root)) return path;
        if (std.fs.path.isSep(root[root.len - 1])) return path[root.len..];
        if (path.len > root.len and std.fs.path.isSep(path[root.len])) return path[root.len + 1 ..];
        return path;
    }

    fn duplicate(
        self: *CandidateIndex,
        allocator: std.mem.Allocator,
        io: std.Io,
        root: OpenedWalkRoot,
        frame: *const WalkFrame,
        full: []u8,
        paths: [][]u8,
    ) !bool {
        if (self.by_path.count() == 0) {
            if (!frame.linked) return false;
            for (paths, 0..) |path, i| {
                try self.by_path.put(allocator, key(root.path, path), .{ .index = i });
            }
        }
        const physical = if (frame.linked) blk: {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir = buf[0..try frame.dir.realPath(io, &buf)];
            break :blk try std.fs.path.join(allocator, &.{ dir, std.fs.path.basename(full) });
        } else null;
        errdefer if (physical) |p| allocator.free(p);
        const path = if (physical) |p| key(root.lookup, p) else key(root.path, full);
        const entry = try self.by_path.getOrPut(allocator, path);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .index = paths.len, .physical = physical };
            return false;
        }
        if (physical) |p| allocator.free(p);
        const item = entry.value_ptr;
        const selected = &paths[item.index];
        if (item.physical != null and (!frame.linked or lessThanPath({}, full, selected.*))) {
            if (!frame.linked) {
                allocator.free(item.physical.?);
                item.physical = null;
                entry.key_ptr.* = path;
            }
            allocator.free(selected.*);
            selected.* = full;
        } else {
            allocator.free(full);
        }
        return true;
    }
};

fn appendCandidatePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: OpenedWalkRoot,
    frame: *const WalkFrame,
    name: []const u8,
    candidate_max: usize,
    paths: *std.ArrayList([]u8),
) !void {
    const full = if (frame.rel_dir.len == 0)
        try std.fs.path.join(allocator, &.{ root.path, name })
    else
        try std.fs.path.join(allocator, &.{ root.path, frame.rel_dir, name });
    errdefer allocator.free(full);
    if (root.index) |index| {
        if (try index.duplicate(allocator, io, root, frame, full, paths.items)) return;
    }
    if (paths.items.len == candidate_max) return error.SessionCandidateBoundExceeded;
    try paths.append(allocator, full);
}

fn skipSharedBrain(
    allocator: std.mem.Allocator,
    io: std.Io,
    gemini: std.Io.Dir,
    name: []const u8,
) !bool {
    const app_steps = [_]ChainStep{
        .{ .name = "antigravity", .allow_symlink = true },
        .{ .name = "brain", .allow_symlink = true },
    };
    const cli_steps = [_]ChainStep{
        .{ .name = "antigravity-cli", .allow_symlink = true },
        .{ .name = "brain", .allow_symlink = true },
    };
    const app = (try probeStandardBrainAlloc(allocator, io, gemini, &app_steps, 0b11, false)) orelse
        return false;
    defer allocator.free(app.real);
    const cli = (try probeStandardBrainAlloc(allocator, io, gemini, &cli_steps, 0b11, false)) orelse
        return false;
    defer allocator.free(cli.real);
    if (!std.mem.eql(u8, app.real, cli.real)) return false;
    const keep_name = if (cli.direct and !app.direct) "antigravity-cli" else "antigravity";
    return !std.mem.eql(u8, name, keep_name);
}

fn stepWalkFrame(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: OpenedWalkRoot,
    prune_mode: PruneMode,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    stack: *std.ArrayList(WalkFrame),
    paths: *std.ArrayList([]u8),
) !void {
    const top = &stack.items[stack.items.len - 1];
    const maybe_entry = try top.iter.next(io);
    const entry = maybe_entry orelse {
        var finished = stack.pop().?;
        defer finished.deinit(io, allocator);
        if (finished.best_log_prio) |prio| {
            try appendCandidatePath(
                allocator,
                io,
                root,
                &finished,
                variant_names[prio],
                candidate_max,
                paths,
            );
        }
        return;
    };
    visited.* += 1;
    if (visited.* > entry_visit_max) return error.SessionTraversalBoundExceeded;
    const kind = (try resolveEntryKind(io, top.dir, entry)) orelse return;
    const link = kind == .sym_link and (top.role == .gemini_root or top.role == .app_root);
    if (kind == .directory or link) {
        if (top.role.child(entry.name) == .excluded) return;
        if (top.role == .gemini_root and
            try skipSharedBrain(allocator, io, top.dir, entry.name)) return;
        try pushChildFrame(
            allocator,
            io,
            root.lookup,
            prune_mode,
            entry_visit_max,
            visited,
            top,
            link,
            entry.name,
            stack,
        );
        return;
    }
    if (kind != .file or !isSessionSourcePath(entry.name)) return;
    try handleWalkFile(allocator, io, root, top, entry.name, candidate_max, paths);
}

fn pushChildFrame(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    prune_mode: PruneMode,
    entry_visit_max: usize,
    visited: *usize,
    parent: *const WalkFrame,
    link: bool,
    child_name: []const u8,
    stack: *std.ArrayList(WalkFrame),
) !void {
    var child_dir = discovery_mod.openIterateSearchDir(io, parent.dir, child_name, link) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => return,
            error.SymLinkLoop => if (link) return err else return,
            else => return err,
        };
    errdefer child_dir.close(io);
    const child_rel = if (parent.rel_dir.len == 0)
        try allocator.dupe(u8, child_name)
    else
        try std.fs.path.join(allocator, &.{ parent.rel_dir, child_name });
    errdefer allocator.free(child_rel);
    const child_role = try resolveDirRole(
        io,
        child_dir,
        root,
        child_rel,
        prune_mode,
        parent.role,
        visited,
        entry_visit_max,
    );
    try stack.append(allocator, .{
        .dir = child_dir,
        .iter = child_dir.iterate(),
        .rel_dir = child_rel,
        .owns_dir = true,
        .role = child_role,
        .linked = parent.linked or link,
    });
}

fn handleWalkFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: OpenedWalkRoot,
    frame: *WalkFrame,
    name: []const u8,
    candidate_max: usize,
    paths: *std.ArrayList([]u8),
) !void {
    switch (frame.role) {
        .canonical_logs => {
            const prio = variantPriority(name) orelse return;
            if (frame.best_log_prio == null or prio < frame.best_log_prio.?) {
                frame.best_log_prio = prio;
            }
        },
        .gemini_root, .app_root, .conv_root, .system_generated, .excluded => {},
        .brain_root => {
            if (!PathIdentity.read(name).layoutNamed()) return;
            try appendCandidatePath(allocator, io, root, frame, name, candidate_max, paths);
        },
        .unrestricted => {
            if (std.mem.eql(u8, name, ".seq-index.jsonl")) return;
            try appendCandidatePath(allocator, io, root, frame, name, candidate_max, paths);
        },
    }
}

fn variantPriority(path: []const u8) ?u8 {
    const base = std.fs.path.basename(path);
    for (variant_names, 0..) |name, idx| {
        if (std.mem.eql(u8, base, name)) return @intCast(idx);
    }
    return null;
}

pub fn dedupTranscriptVariants(
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
) !void {
    const keep = try allocator.alloc(bool, paths.items.len);
    defer allocator.free(keep);
    {
        var best_by_dir: std.StringHashMapUnmanaged(u8) = .empty;
        defer best_by_dir.deinit(allocator);
        for (paths.items) |path| {
            const pid = PathIdentity.read(path);
            if (!pid.canonical_layout) continue;
            const prio = variantPriority(path) orelse continue;
            const log_dir = std.fs.path.dirname(path) orelse continue;
            const entry = try best_by_dir.getOrPut(allocator, log_dir);
            if (!entry.found_existing or prio < entry.value_ptr.*) {
                entry.value_ptr.* = prio;
            }
        }
        for (paths.items, keep) |path, *kept| {
            kept.* = true;
            if (!PathIdentity.read(path).canonical_layout) continue;
            const prio = variantPriority(path) orelse continue;
            const log_dir = std.fs.path.dirname(path) orelse continue;
            if (best_by_dir.get(log_dir)) |best| kept.* = prio == best;
        }
    }
    var write_idx: usize = 0;
    for (paths.items, keep) |path, kept| {
        if (kept) {
            paths.items[write_idx] = path;
            write_idx += 1;
        } else {
            allocator.free(path);
        }
    }
    paths.items.len = write_idx;
}

pub fn discoverAntigravityIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    reads: ?*native.DiscoveryReads,
) !?trace_adapter.SessionIdentity {
    return discoverAntigravityIdentityCached(allocator, io, dir, path, reads, null);
}

pub fn discoverAntigravityIdentityCached(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    reads: ?*native.DiscoveryReads,
    summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache,
) !?trace_adapter.SessionIdentity {
    return probeAntigravityIdentity(
        allocator,
        io,
        dir,
        path,
        reads,
        null,
        summary_cache,
    ) catch |err|
        switch (err) {
            error.OutOfMemory, error.ObservationMetricOverflow, error.Canceled => return err,
            else => return null,
        };
}

fn probeAntigravityIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    reads: ?*native.DiscoveryReads,
    prefetched: ?*const trace_adapter.SelectedPrefix,
    summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache,
) !?trace_adapter.SessionIdentity {
    if (!PathIdentity.read(path).canonical_layout) return null;
    var failure_bytes: ?usize = null;
    const options = trace_adapter.Options{
        .discovery_failure_bytes = &failure_bytes,
        .antigravity_ancestor_opened = if (reads) |sink| &sink.ancestor_opened else null,
        .antigravity_summary_cache = summary_cache,
    };
    const discovered = if (prefetched) |selected|
        trace_adapter.discoverSessionIdentityFromPrefix(
            io,
            dir,
            allocator,
            path,
            selected.*,
            options,
            null,
        )
    else
        trace_adapter.discoverSessionIdentity(io, dir, allocator, path, options, null);
    var identity = discovered catch |err| {
        if (failure_bytes) |bytes| if (reads) |sink| try sink.charge(bytes);
        return err;
    };
    errdefer identity.deinit(allocator);
    if (reads) |sink| try sink.charge(identity.bytes_read);
    if (identity.source == .antigravity) return identity;
    identity.deinit(allocator);
    return null;
}

const QueueNode = struct {
    id: []u8,
    depth: usize,
};

fn appendDupedPath(
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
    path: []const u8,
) !void {
    try paths.ensureUnusedCapacity(allocator, 1);
    paths.appendAssumeCapacity(try allocator.dupe(u8, path));
}

fn bindSelectedAncestry(
    discovery: *native.DiscoveryReads,
    selected_id: []const u8,
    identity: *const trace_adapter.SessionIdentity,
) void {
    const facts = if (identity.antigravity_discovery) |*d| d else return;
    if (facts.parent_id orelse facts.probed_parent_id) |parent| {
        discovery.family().noteSidecar(parent, selected_id, .{
            .state = facts.subagent_state,
            .digest = facts.subagent_digest,
            .mtime_ns = facts.subagent_mtime_ns,
        });
    }
    if (facts.ancestry_digest) |digest| {
        discovery.family().noteAscent(selected_id, digest, facts.ancestry_mtime_digest.?);
    }
}

fn containsId(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn collectFallbackFamilySeedsAlloc(
    allocator: std.mem.Allocator,
    selected_id: []const u8,
    identity: *const trace_adapter.SessionIdentity,
) !std.ArrayList([]u8) {
    var seeds: std.ArrayList([]u8) = .empty;
    errdefer native.freePaths(allocator, &seeds);
    try appendDupedPath(allocator, &seeds, selected_id);
    const facts = if (identity.antigravity_discovery) |*d| d else return seeds;
    if (facts.ancestor_ids.items.len > family_depth_max) {
        return error.SessionTraversalBoundExceeded;
    }
    for (facts.ancestor_ids.items) |anc| {
        if (!isUuid(anc) or containsId(seeds.items, anc)) continue;
        try appendDupedPath(allocator, &seeds, anc);
    }
    return seeds;
}

fn canonicalVariantIgnoreCase(base_name: []const u8) ?[]const u8 {
    for (variant_names) |name| {
        if (std.ascii.eqlIgnoreCase(base_name, name)) return name;
    }
    return null;
}

fn isCaseFoldedAliasOfLower(
    io: std.Io,
    parent: std.Io.Dir,
    lexical: []const u8,
    lower: []const u8,
) !bool {
    if (std.mem.eql(u8, lexical, lower)) return false;
    const edge = switch (try inspectEdge(io, parent, lexical)) {
        .present => |e| e,
        .absent, .unreadable => return false,
    };
    if (edge.case_match == .exact) return false;
    const lower_edge = switch (try inspectEdge(io, parent, lower)) {
        .present => |e| e,
        .absent, .unreadable => return false,
    };
    return lower_edge.kind == edge.kind and lower_edge.case_match == .exact;
}

fn verifyCaseFoldedStructuralChain(
    io: std.Io,
    dir: std.Io.Dir,
    base: []const u8,
    conv_id: []const u8,
    lex_segs: []const []const u8,
    lower_segs: []const []const u8,
    leaf_lex: ?[]const u8,
    leaf_lower: ?[]const u8,
) !void {
    var base_dir = discovery_mod.openSearchDir(io, dir, base, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    };
    defer base_dir.close(io);
    var cur = discovery_mod.openSearchDir(io, base_dir, conv_id, true) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    };
    defer cur.close(io);
    for (lex_segs, lower_segs) |lex_seg, lower_seg| {
        if (try isCaseFoldedAliasOfLower(io, cur, lex_seg, lower_seg)) {
            return error.SessionPathNonCanonical;
        }
        if (!std.mem.eql(u8, lex_seg, lower_seg)) return;
        const next = discovery_mod.openSearchDir(io, cur, lower_seg, false) catch |err|
            switch (err) {
                error.Canceled => return err,
                error.SymLinkLoop, error.NotDir => {
                    if ((try discovery_mod.scanChildExactCase(io, cur, lower_seg)) != .mismatch) {
                        return error.SessionPathNonCanonical;
                    }
                    return;
                },
                else => return,
            };
        cur.close(io);
        cur = next;
    }
    if (leaf_lex != null and leaf_lower != null) {
        if (try isCaseFoldedAliasOfLower(io, cur, leaf_lex.?, leaf_lower.?)) {
            return error.SessionPathNonCanonical;
        }
    }
}

fn verifyWrongCaseStructuralPath(io: std.Io, dir: std.Io.Dir, selected: []const u8) !void {
    const file_seg = std.fs.path.basename(selected);
    const leaf_lower = canonicalVariantIgnoreCase(file_seg) orelse return;
    const logs_dir = std.fs.path.dirname(selected) orelse return;
    const logs_seg = std.fs.path.basename(logs_dir);
    if (!std.ascii.eqlIgnoreCase(logs_seg, "logs")) return;
    const sys_dir = std.fs.path.dirname(logs_dir) orelse return;
    const sys_seg = std.fs.path.basename(sys_dir);
    if (!std.ascii.eqlIgnoreCase(sys_seg, ".system_generated")) return;
    const conv_dir = std.fs.path.dirname(sys_dir) orelse return;
    const conv_id = std.fs.path.basename(conv_dir);
    if (!isUuid(conv_id)) return;
    const brain_base = std.fs.path.dirname(conv_dir) orelse ".";
    try verifyCaseFoldedStructuralChain(
        io,
        dir,
        brain_base,
        conv_id,
        &.{ sys_seg, logs_seg },
        &.{ ".system_generated", "logs" },
        file_seg,
        leaf_lower,
    );
}

fn verifyCanonicalSelectedPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_base: []const u8,
    selected_id: []const u8,
    selected: []const u8,
) !void {
    var logs_dir = switch (try discovery_mod.openCanonicalSubdirChain(
        io,
        dir,
        brain_base,
        &.{ selected_id, ".system_generated", "logs" },
        false,
    )) {
        .opened => |d| d,
        .absent => return error.FileNotFound,
        .non_canonical => return error.SessionPathNonCanonical,
        .unreadable => |err| return err,
    };
    defer logs_dir.close(io);
    try verifyBrainBaseSpelling(io, dir, brain_base);
    const base_name = std.fs.path.basename(selected);
    const kind = (try statPathKindNoSymlink(io, logs_dir, base_name)) orelse
        return error.FileNotFound;
    if (kind != .file) return error.SessionPathNonCanonical;
    const exact = try realPathMatchesTail(
        io,
        logs_dir,
        allocator,
        base_name,
        &.{ selected_id, ".system_generated", "logs", base_name },
    );
    if (!exact) return error.SessionPathNonCanonical;
}

pub fn verifyCanonicalSelectedPathIfCanonical(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
) !void {
    const pid = PathIdentity.read(selected);
    if (!pid.canonical_layout) {
        try verifyWrongCaseStructuralPath(io, dir, selected);
        return;
    }
    const brain_base = pid.brain_base orelse return;
    const selected_id = pid.conversation_id orelse return;
    try verifyCanonicalSelectedPath(allocator, io, dir, brain_base, selected_id, selected);
}

pub fn probeSelectedPrefixAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) !?trace_adapter.SelectedPrefix {
    try verifyCanonicalSelectedPathIfCanonical(allocator, io, dir, path);
    var selected = try trace_adapter.readSelectedPrefixAlloc(io, dir, allocator, path, .{});
    errdefer selected.deinit(allocator);
    const empty_canonical = selected.prefix.object_free_eof and
        std.mem.trim(u8, selected.prefix.bytes, " \t\r\n").len == 0;
    if (selected.prefix.source == .antigravity or empty_canonical) return selected;
    selected.deinit(allocator);
    return null;
}

pub fn familyPathsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
    discovery: *native.DiscoveryReads,
    candidate_max: usize,
    entry_visit_max: usize,
) !?std.ArrayList([]u8) {
    return familyPathsAllocWithPrefix(
        allocator,
        io,
        dir,
        selected,
        discovery,
        candidate_max,
        entry_visit_max,
        null,
    );
}

pub fn familyPathsAllocWithPrefix(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
    discovery: *native.DiscoveryReads,
    candidate_max: usize,
    entry_visit_max: usize,
    prefetched: ?*const trace_adapter.SelectedPrefix,
) !?std.ArrayList([]u8) {
    if (prefetched == null) {
        try verifyCanonicalSelectedPathIfCanonical(allocator, io, dir, selected);
    }
    const pid = PathIdentity.read(selected);
    if (!pid.canonical_layout) return null;
    const brain_base = pid.brain_base orelse return null;
    const selected_id = pid.conversation_id orelse return null;
    var identity = (try probeAntigravityIdentity(
        allocator,
        io,
        dir,
        selected,
        discovery,
        prefetched,
        discovery.summary_cache,
    )) orelse return null;
    defer identity.deinit(allocator);
    bindSelectedAncestry(discovery, selected_id, &identity);
    if (identity.root_session_id) |root| {
        if (isUuid(root)) {
            return try collectFamilyBfs(
                allocator,
                io,
                dir,
                brain_base,
                &.{root},
                selected_id,
                selected,
                discovery,
                candidate_max,
                entry_visit_max,
            );
        }
    }
    var seeds = try collectFallbackFamilySeedsAlloc(allocator, selected_id, &identity);
    defer native.freePaths(allocator, &seeds);
    return try collectFamilyBfs(
        allocator,
        io,
        dir,
        brain_base,
        seeds.items,
        selected_id,
        selected,
        discovery,
        candidate_max,
        entry_visit_max,
    );
}

const FamilyState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_base: []const u8,
    selected_id: []const u8,
    selected: []const u8,
    discovery: *native.DiscoveryReads,
    candidate_max: usize,
    entry_visit_max: usize,
    visited_entries: usize = 0,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    queue: std.ArrayList(QueueNode) = .empty,
    head: usize = 0,

    fn deinit(self: *FamilyState) void {
        self.visited.deinit(self.allocator);
        for (self.queue.items) |item| self.allocator.free(item.id);
        self.queue.deinit(self.allocator);
    }

    fn drain(self: *FamilyState, paths: *std.ArrayList([]u8)) !void {
        while (self.head < self.queue.items.len) {
            const cur = self.queue.items[self.head];
            self.head += 1;
            if (std.mem.eql(u8, cur.id, self.selected_id)) {
                if (paths.items.len == self.candidate_max) {
                    return error.SessionCandidateBoundExceeded;
                }
                try appendDupedPath(self.allocator, paths, self.selected);
            } else switch (try discovery_mod.resolveCanonicalLogInBrainClassified(
                self.allocator,
                self.io,
                self.dir,
                self.brain_base,
                cur.id,
            )) {
                .found => |p| {
                    errdefer self.allocator.free(p);
                    if (paths.items.len == self.candidate_max) {
                        return error.SessionCandidateBoundExceeded;
                    }
                    try paths.append(self.allocator, p);
                },
                .absent => {},
                .non_canonical => return error.SessionPathNonCanonical,
            }
            try self.enqueueSubagentChildren(cur);
        }
    }

    fn openSubagentsDir(self: *FamilyState, conv_id: []const u8) !?std.Io.Dir {
        return switch (try discovery_mod.openCanonicalSubdirChain(
            self.io,
            self.dir,
            self.brain_base,
            &.{ conv_id, ".system_generated", "subagents" },
            true,
        )) {
            .opened => |opened| opened,
            .absent => null,
            .non_canonical => return error.SessionPathNonCanonical,
            .unreadable => |err| err,
        };
    }

    fn unvisitedChild(
        self: *const FamilyState,
        opened: std.Io.Dir,
        entry: std.Io.Dir.Entry,
    ) !?[36]u8 {
        if (!std.mem.endsWith(u8, entry.name, ".json")) return null;
        const stem = entry.name[0 .. entry.name.len - ".json".len];
        if (!isUuid(stem)) return null;
        const kind = (try resolveEntryKind(self.io, opened, entry)) orelse return null;
        if (kind != .file) return error.SessionPathNonCanonical;
        if (self.visited.contains(stem)) return null;
        return stem[0..36].*;
    }

    fn childLessThan(_: void, a: [36]u8, b: [36]u8) bool {
        return std.mem.order(u8, &a, &b) == .lt;
    }

    fn verifyChild(self: *FamilyState, parent: []const u8, child: []const u8) !bool {
        var sidecar = try discovery_mod.readChildSidecarForParent(
            self.io,
            self.dir,
            self.allocator,
            self.brain_base,
            parent,
            child,
            null,
        );
        defer sidecar.deinit(self.allocator);
        try self.discovery.chargeBytes(sidecar.bytes_len);
        self.discovery.family().noteSidecar(parent, child, sidecar);
        return sidecar.info != null;
    }

    fn enqueueSubagentChildren(self: *FamilyState, cur: QueueNode) !void {
        var opened = (try self.openSubagentsDir(cur.id)) orelse return;
        defer opened.close(self.io);
        var children: std.ArrayList([36]u8) = .empty;
        defer children.deinit(self.allocator);
        var iter = opened.iterate();
        while (try iter.next(self.io)) |entry| {
            self.visited_entries += 1;
            if (self.visited_entries > self.entry_visit_max) {
                return error.SessionTraversalBoundExceeded;
            }
            const child = (try self.unvisitedChild(opened, entry)) orelse continue;
            try children.append(self.allocator, child);
        }
        std.mem.sort([36]u8, children.items, {}, childLessThan);
        for (children.items) |*child| {
            if (self.visited.contains(child) or !try self.verifyChild(cur.id, child)) continue;
            if (cur.depth >= family_depth_max) return error.SessionTraversalBoundExceeded;
            try enqueueFamilyId(
                self.allocator,
                &self.visited,
                &self.queue,
                child,
                cur.depth + 1,
                self.candidate_max,
            );
        }
    }
};

fn collectFamilyBfs(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_base: []const u8,
    seeds: []const []const u8,
    selected_id: []const u8,
    selected: []const u8,
    discovery: *native.DiscoveryReads,
    candidate_max: usize,
    entry_visit_max: usize,
) !std.ArrayList([]u8) {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer native.freePaths(allocator, &paths);
    var state = FamilyState{
        .allocator = allocator,
        .io = io,
        .dir = dir,
        .brain_base = brain_base,
        .selected_id = selected_id,
        .selected = selected,
        .discovery = discovery,
        .candidate_max = candidate_max,
        .entry_visit_max = entry_visit_max,
    };
    defer state.deinit();
    var idx = seeds.len;
    while (idx > 0) {
        idx -= 1;
        const seed = seeds[idx];
        if (state.visited.contains(seed)) continue;
        const seed_depth = (seeds.len - 1) - idx;
        if (seed_depth > family_depth_max) return error.SessionTraversalBoundExceeded;
        try enqueueFamilyId(
            allocator,
            &state.visited,
            &state.queue,
            seed,
            seed_depth,
            candidate_max,
        );
        try state.drain(&paths);
    }
    if (!state.visited.contains(selected_id)) {
        try enqueueFamilyId(
            allocator,
            &state.visited,
            &state.queue,
            selected_id,
            0,
            candidate_max,
        );
        try state.drain(&paths);
    }
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    return paths;
}

fn enqueueFamilyId(
    allocator: std.mem.Allocator,
    visited: *std.StringHashMapUnmanaged(void),
    queue: *std.ArrayList(QueueNode),
    id: []const u8,
    depth: usize,
    candidate_max: usize,
) !void {
    std.debug.assert(!visited.contains(id));
    if (visited.count() >= candidate_max *| 4) return error.SessionCandidateBoundExceeded;
    try visited.ensureUnusedCapacity(allocator, 1);
    try queue.ensureUnusedCapacity(allocator, 1);
    const key = try allocator.dupe(u8, id);
    visited.putAssumeCapacity(key, {});
    queue.appendAssumeCapacity(.{ .id = key, .depth = depth });
}

test "resolveRootsAlloc is caller-invariant across unset and standard CLI/IDE env vars" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain");
    try tmp.dir.createDirPath(io, ".gemini/antigravity/brain");
    try tmp.dir.createDirPath(io, "custom/brain");
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    const std_cli = try std.fs.path.join(allocator, &.{ home, ".gemini", "antigravity-cli" });
    defer allocator.free(std_cli);
    const std_app = try std.fs.path.join(allocator, &.{ home, ".gemini", "antigravity" });
    defer allocator.free(std_app);
    const custom = try std.fs.path.join(allocator, &.{ home, "custom" });
    defer allocator.free(custom);

    var env_unset = std.process.Environ.Map.init(allocator);
    defer env_unset.deinit();
    try env_unset.put("HOME", home);
    var r_unset = try resolveRootsAlloc(allocator, &env_unset, io, tmp.dir);
    defer r_unset.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), r_unset.brain_roots.len);

    for ([_][]const u8{ std_cli, std_app }) |val| {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("ANTIGRAVITY_APP_DATA_DIR", val);
        var r = try resolveRootsAlloc(allocator, &env, io, tmp.dir);
        defer r.deinit(allocator);
        try std.testing.expectEqualStrings(r_unset.display_root, r.display_root);
        try std.testing.expectEqual(r_unset.brain_roots.len, r.brain_roots.len);
        for (r_unset.brain_roots, r.brain_roots) |a, b| {
            try std.testing.expectEqualStrings(a, b);
        }
    }
    var env_custom = std.process.Environ.Map.init(allocator);
    defer env_custom.deinit();
    try env_custom.put("HOME", home);
    try env_custom.put("ANTIGRAVITY_APP_DATA_DIR", custom);
    var r_custom = try resolveRootsAlloc(allocator, &env_custom, io, tmp.dir);
    defer r_custom.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), r_custom.brain_roots.len);
    try std.testing.expect(std.mem.endsWith(u8, r_custom.display_root, "custom/brain"));
}

test "dedupTranscriptVariants retains one winner across 3+ variants without UAF" {
    const allocator = std.testing.allocator;
    const base = "/tmp/brain/a0000000-0000-4000-8000-000000000001/.system_generated/logs/";
    var paths: std.ArrayList([]u8) = .empty;
    defer native.freePaths(allocator, &paths);
    for ([_][]const u8{
        base ++ "transcript.jsonl",
        base ++ "transcript.jsonl.zst",
        base ++ "transcript_full.jsonl",
        base ++ "transcript_full.jsonl.zst",
    }) |p| {
        try paths.append(allocator, try allocator.dupe(u8, p));
    }
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    try dedupTranscriptVariants(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings(base ++ "transcript_full.jsonl", paths.items[0]);
}

test "unrestricted walk keeps non-Antigravity scratch, conversations, and brain files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "10000000-0000-4000-8000-000000000001";
    try tmp.dir.createDirPath(io, "non_agy/brain/" ++ id ++ "/scratch");
    try tmp.dir.createDirPath(io, "non_agy/conversations");
    try tmp.dir.createDirPath(io, "non_agy/.system_generated/proj/" ++ id ++ "/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "non_agy/brain/" ++ id ++ "/scratch/s.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "non_agy/brain/rollout.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "non_agy/conversations/c.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "non_agy/.system_generated/proj/" ++ id ++ "/subagents/w.jsonl",
        .data = "{}\n",
    });
    var paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "non_agy",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 4), paths.items.len);
}

test "familyPathsAlloc propagates FileNotFound on canonical --path instead of returning null" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const missing = try std.fs.path.join(allocator, &.{
        abs,
        "brain",
        "a0000000-0000-4000-8000-000000000099",
        ".system_generated",
        "logs",
        "transcript_full.jsonl",
    });
    defer allocator.free(missing);
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.FileNotFound,
        familyPathsAlloc(allocator, io, tmp.dir, missing, &reads, 64, 256),
    );
}

fn exerciseFamilyPathsOom(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    selected: []const u8,
) !void {
    var reads = native.DiscoveryReads{};
    var paths = (try familyPathsAlloc(
        allocator,
        std.testing.io,
        dir,
        selected,
        &reads,
        64,
        256,
    )) orelse
        return error.TestExpectedFamilyPaths;
    native.freePaths(allocator, &paths);
}

test "familyPathsAlloc unwinds cleanly on every allocation failure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "a0000000-0000-4000-8000-000000000001";
    const p2 = "a0000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ p2 ++ ".json",
        .data = "{\"conversationId\":\"" ++ p2 ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p2 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ p1 ++ " content=go\"}\n",
    });
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const sel = try std.fs.path.join(allocator, &.{
        abs, "brain", p1, ".system_generated", "logs", "transcript_full.jsonl",
    });
    defer allocator.free(sel);
    try @import("test_support").checkAllAllocationFailures(
        allocator,
        exerciseFamilyPathsOom,
        .{ tmp.dir, sel },
    );
}

test "familyPathsAlloc enforces entry_visit_max and expands disconnected selected children" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "a0000000-0000-4000-8000-000000000001";
    const m_id = "a0000000-0000-4000-8000-000000000002";
    const c_id = "a0000000-0000-4000-8000-000000000003";
    for ([_][]const u8{ r_id, m_id, c_id }) |id| {
        const log_dir = try std.fs.path.join(
            allocator,
            &.{ "brain", id, ".system_generated", "logs" },
        );
        defer allocator.free(log_dir);
        try tmp.dir.createDirPath(io, log_dir);
    }
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/subagents");
    const files = [_][2][]const u8{
        .{
            "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
            "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
                "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n",
        },
        .{
            "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl",
            "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ r_id ++ " content=go\"}\n",
        },
        .{
            "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
            "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ m_id ++ " content=go\"}\n",
        },
        .{
            "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
            "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
        },
    };
    for (files) |pair| try tmp.dir.writeFile(io, .{ .sub_path = pair[0], .data = pair[1] });
    for (0..4) |idx| {
        const noise = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/subagents/noise-{d}.txt",
            .{ m_id, idx },
        );
        defer allocator.free(noise);
        try tmp.dir.writeFile(io, .{ .sub_path = noise, .data = "x" });
    }
    const sel = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        familyPathsAlloc(allocator, io, tmp.dir, sel, &reads, 64, 3),
    );
    var disconn = try collectFamilyBfs(
        allocator,
        io,
        tmp.dir,
        "brain",
        &.{r_id},
        m_id,
        sel,
        &reads,
        64,
        64,
    );
    defer native.freePaths(allocator, &disconn);
    try std.testing.expectEqual(@as(usize, 3), disconn.items.len);
}

test "familyPathsAlloc requires verified child identities even through a missing transcript" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "a0000000-0000-4000-8000-000000000001";
    const mid = "a0000000-0000-4000-8000-000000000002";
    const leaf = "a0000000-0000-4000-8000-000000000003";
    const other = "a0000000-0000-4000-8000-000000000004";
    const child = "a0000000-0000-4000-8000-000000000005";
    const log = "/.system_generated/logs/transcript_full.jsonl";
    const selected = "brain/" ++ root ++ log;
    const stale = "brain/" ++ root ++ "/.system_generated/subagents/" ++ other ++ ".json";
    try writeLinearWorkerChain(allocator, io, tmp.dir, &.{ root.*, mid.*, leaf.* });
    try writeLinearWorkerChain(allocator, io, tmp.dir, &.{ other.*, child.* });
    try tmp.dir.deleteFile(io, "brain/" ++ mid ++ log);

    const oversized: [discovery_mod.sidecar_bytes_max + 1]u8 = @splat(' ');
    const mismatch = "{\"conversationId\":\"" ++ child ++ "\"}\n";
    const root_size = (try tmp.dir.statFile(io, selected, .{})).size;
    for ([_][]const u8{ mismatch, "{}", "{", &oversized }) |body| {
        try tmp.dir.writeFile(io, .{ .sub_path = stale, .data = body });
        var reads = native.DiscoveryReads{};
        var paths = (try familyPathsAlloc(allocator, io, tmp.dir, selected, &reads, 64, 4)).?;
        defer native.freePaths(allocator, &paths);
        try std.testing.expectEqual(2, paths.items.len);
        try std.testing.expectEqualStrings(selected, paths.items[0]);
        try std.testing.expectEqualStrings("brain/" ++ leaf ++ log, paths.items[1]);
        const extra = if (body.len > discovery_mod.sidecar_bytes_max) 0 else body.len;
        try std.testing.expectEqual(root_size + 2 * mismatch.len + extra, reads.bytes);
        try std.testing.expectEqual(1, reads.opened);
    }
}

test "familyPathsAlloc fails closed when descendant depth exceeds family_depth_max" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ids: [family_depth_max + 2][36]u8 = undefined;
    for (&ids, 0..) |*slot, idx| {
        _ = try std.fmt.bufPrint(slot, "a0000000-0000-4000-8000-{d:0>12}", .{idx + 1});
    }
    const root_id = "a0000000-0000-4000-8000-000000000001";
    const root_log = "brain/" ++ root_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, "brain/" ++ root_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = root_log,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n",
    });
    for (0..family_depth_max + 1) |idx| {
        const sub_dir = try std.fs.path.join(
            allocator,
            &.{ "brain", &ids[idx], ".system_generated", "subagents" },
        );
        defer allocator.free(sub_dir);
        try tmp.dir.createDirPath(io, sub_dir);
        const sidecar = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}.json",
            .{ sub_dir, &ids[idx + 1] },
        );
        defer allocator.free(sidecar);
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"conversationId\":\"{s}\"}}\n",
            .{&ids[idx + 1]},
        );
        defer allocator.free(body);
        try tmp.dir.writeFile(io, .{ .sub_path = sidecar, .data = body });
    }
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        familyPathsAlloc(allocator, io, tmp.dir, root_log, &reads, 256, 4096),
    );
    const frontier = try std.fmt.allocPrint(
        allocator,
        "brain/{s}/.system_generated/subagents/{s}.json",
        .{ &ids[family_depth_max], &ids[family_depth_max + 1] },
    );
    defer allocator.free(frontier);
    try tmp.dir.writeFile(io, .{
        .sub_path = frontier,
        .data = "{\"conversationId\":\"" ++ root_id ++ "\"}\n",
    });
    var bounded = native.DiscoveryReads{};
    var paths = (try familyPathsAlloc(allocator, io, tmp.dir, root_log, &bounded, 256, 4096)).?;
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(1, paths.items.len);
    try std.testing.expectEqualStrings(root_log, paths.items[0]);
    try std.testing.expectEqual(reads.bytes, bounded.bytes);
}

test "collectPrunedJsonlPaths skips chmod 000 annotations and conversations under auto root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "b0000000-0000-4000-8000-000000000001";
    const log_dir = "app/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.createDirPath(io, "app/annotations");
    try tmp.dir.createDirPath(io, "app/conversations");
    try tmp.dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"ok\"}\n",
    });
    var ann = try tmp.dir.openDir(io, "app/annotations", .{ .iterate = true });
    defer ann.close(io);
    var conv = try tmp.dir.openDir(io, "app/conversations", .{ .iterate = true });
    defer conv.close(io);
    try ann.setPermissions(io, .fromMode(0o000));
    defer ann.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore annotations permissions: {t}", .{err});
    };
    try conv.setPermissions(io, .fromMode(0o000));
    defer conv.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore conversations permissions: {t}", .{err});
    };
    const root = try tmp.dir.realPathFileAlloc(io, "app", allocator);
    defer allocator.free(root);
    var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, root, true, .auto, 64, 4096);
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
}

fn writeLinearWorkerChain(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    ids: []const [36]u8,
) !void {
    for (ids, 0..) |id, idx| {
        const log_dir = try std.fs.path.join(
            allocator,
            &.{ "brain", &id, ".system_generated", "logs" },
        );
        defer allocator.free(log_dir);
        try dir.createDirPath(io, log_dir);
        const log_path = try std.fs.path.join(allocator, &.{ log_dir, "transcript_full.jsonl" });
        defer allocator.free(log_path);
        const log_body = if (idx == 0)
            try allocator.dupe(
                u8,
                "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
                    "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "{{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                    "\"status\":\"DONE\",\"content\":\"[Message] sender={s} content=go\"}}\n",
                .{&ids[idx - 1]},
            );
        defer allocator.free(log_body);
        try dir.writeFile(io, .{ .sub_path = log_path, .data = log_body });
        if (idx + 1 == ids.len) continue;
        const sub_dir = try std.fs.path.join(
            allocator,
            &.{ "brain", &id, ".system_generated", "subagents" },
        );
        defer allocator.free(sub_dir);
        try dir.createDirPath(io, sub_dir);
        const sidecar = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}.json",
            .{ sub_dir, &ids[idx + 1] },
        );
        defer allocator.free(sidecar);
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"conversationId\":\"{s}\"}}\n",
            .{&ids[idx + 1]},
        );
        defer allocator.free(body);
        try dir.writeFile(io, .{ .sub_path = sidecar, .data = body });
    }
}

test "familyPathsAlloc fails closed on fallback leaf and midpoint queries over family_depth_max" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ids: [family_depth_max + 3][36]u8 = undefined;
    for (&ids, 0..) |*slot, idx| {
        _ = try std.fmt.bufPrint(slot, "c0000000-0000-4000-8000-{d:0>12}", .{idx + 1});
    }
    try writeLinearWorkerChain(allocator, io, tmp.dir, &ids);
    const leaf_log = try std.fs.path.join(
        allocator,
        &.{ "brain", &ids[ids.len - 1], ".system_generated", "logs", "transcript_full.jsonl" },
    );
    defer allocator.free(leaf_log);
    const mid_id = &ids[family_depth_max / 2];
    const mid_log = try std.fs.path.join(
        allocator,
        &.{ "brain", mid_id, ".system_generated", "logs", "transcript_full.jsonl" },
    );
    defer allocator.free(mid_log);
    var leaf_reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        familyPathsAlloc(allocator, io, tmp.dir, leaf_log, &leaf_reads, 256, 4096),
    );
    var mid_reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        familyPathsAlloc(allocator, io, tmp.dir, mid_log, &mid_reads, 256, 4096),
    );
}

test "collectPrunedJsonlPaths skips dedup in none mode, confines antigravity, and walks deep" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "d0000000-0000-4000-8000-000000000001";
    const logs = "brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.createDirPath(io, "brain/" ++ id ++ "/.system_generated/other");
    try tmp.dir.createDirPath(io, "brain/" ++ id ++ "/artifacts");
    try tmp.dir.createDirPath(io, "brain/brain");
    const rec = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"ok\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = logs ++ "/transcript_full.jsonl", .data = rec });
    try tmp.dir.writeFile(io, .{ .sub_path = logs ++ "/transcript.jsonl", .data = rec });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ id ++ "/experiment-log.jsonl",
        .data = "{\"step\":1}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ id ++ "/artifacts/notes.jsonl",
        .data = "{\"step\":2}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ id ++ "/.system_generated/other/x.jsonl",
        .data = "{\"step\":3}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "brain/stray.jsonl", .data = "{\"step\":4}\n" });

    var agy = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "brain",
        true,
        .antigravity,
        64,
        4096,
    );
    defer native.freePaths(allocator, &agy);
    try std.testing.expectEqual(@as(usize, 1), agy.items.len);
    try std.testing.expect(std.mem.endsWith(u8, agy.items[0], "/transcript_full.jsonl"));

    var none_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        logs,
        true,
        .none,
        64,
        4096,
    );
    defer native.freePaths(allocator, &none_paths);
    try std.testing.expectEqual(@as(usize, 2), none_paths.items.len);
}

test "collectPrunedJsonlPaths walks 60-level deep tree without NameTooLong" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cur = try tmp.dir.createDirPathOpen(io, "deep", .{});
    defer cur.close(io);
    for (0..60) |level| {
        const seg = try std.fmt.allocPrint(
            allocator,
            "level_{d:0>2}_aaaaaaaaaaaaaaaaaaaa",
            .{level},
        );
        defer allocator.free(seg);
        const next = try cur.createDirPathOpen(io, seg, .{});
        cur.close(io);
        cur = next;
    }
    var deep = try collectPrunedJsonlPaths(allocator, io, tmp.dir, "deep", true, .auto, 64, 4096);
    defer native.freePaths(allocator, &deep);
    try std.testing.expectEqual(@as(usize, 0), deep.items.len);
}

test "fallback family ascent fails closed over depth bound across missing interior transcript" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ids: [family_depth_max + 3][36]u8 = undefined;
    for (&ids, 0..) |*slot, idx| {
        _ = try std.fmt.bufPrint(slot, "e0000000-0000-4000-8000-{d:0>12}", .{idx + 1});
    }
    try writeLinearWorkerChain(allocator, io, tmp.dir, &ids);
    const del_log = try std.fs.path.join(
        allocator,
        &.{ "brain", &ids[ids.len - 3], ".system_generated", "logs", "transcript_full.jsonl" },
    );
    defer allocator.free(del_log);
    try tmp.dir.deleteFile(io, del_log);
    const leaf_log = try std.fs.path.join(
        allocator,
        &.{ "brain", &ids[ids.len - 1], ".system_generated", "logs", "transcript_full.jsonl" },
    );
    defer allocator.free(leaf_log);
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        familyPathsAlloc(allocator, io, tmp.dir, leaf_log, &reads, 256, 4096),
    );
}

test "fallback family ascent admits cycle ancestors and siblings past missing interior log" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cyc = std.testing.tmpDir(.{});
    defer cyc.cleanup();
    const a_id = "f0000000-0000-4000-8000-000000000001";
    const b_id = "f0000000-0000-4000-8000-000000000002";
    const s_id = "f0000000-0000-4000-8000-000000000003";
    const m_id = "f0000000-0000-4000-8000-000000000004";
    const c_id = "f0000000-0000-4000-8000-000000000005";
    for ([_][]const u8{ a_id, b_id, s_id, c_id }) |id| {
        const log_dir = try std.fs.path.join(
            allocator,
            &.{ "brain", id, ".system_generated", "logs" },
        );
        defer allocator.free(log_dir);
        try cyc.dir.createDirPath(io, log_dir);
    }
    for ([_][2][]const u8{
        .{ a_id, b_id },
        .{ b_id, a_id },
        .{ b_id, s_id },
        .{ b_id, m_id },
        .{ m_id, c_id },
    }) |edge| {
        const sub = try std.fs.path.join(
            allocator,
            &.{ "brain", edge[0], ".system_generated", "subagents" },
        );
        defer allocator.free(sub);
        try cyc.dir.createDirPath(io, sub);
        const f = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ sub, edge[1] });
        defer allocator.free(f);
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"conversationId\":\"{s}\"}}\n",
            .{edge[1]},
        );
        defer allocator.free(body);
        try cyc.dir.writeFile(io, .{ .sub_path = f, .data = body });
    }
    for ([_][2][]const u8{
        .{ a_id, b_id },
        .{ b_id, a_id },
        .{ s_id, b_id },
        .{ c_id, m_id },
    }) |p| {
        const lp = try std.fs.path.join(
            allocator,
            &.{ "brain", p[0], ".system_generated", "logs", "transcript_full.jsonl" },
        );
        defer allocator.free(lp);
        const lb = try std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"content\":\"[Message] sender={s} content=go\"}}\n",
            .{p[1]},
        );
        defer allocator.free(lb);
        try cyc.dir.writeFile(io, .{ .sub_path = lp, .data = lb });
    }
    const c_path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var creads = native.DiscoveryReads{};
    var fam = (try familyPathsAlloc(allocator, io, cyc.dir, c_path, &creads, 64, 4096)).?;
    defer native.freePaths(allocator, &fam);
    try std.testing.expectEqual(@as(usize, 4), fam.items.len);
}

test "auto mode confines appDataDir and brain without touching unreadable daemon dirs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "b1000000-0000-4000-8000-000000000001";
    const id2 = "b1000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "app/daemon");
    try tmp.dir.createDirPath(io, "app/brain/" ++ id1 ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "app/brain/" ++ id2);
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/brain/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/brain/stray.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/brain/" ++ id2 ++ "/exp.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/stray.jsonl", .data = "{}\n" });
    var daemon = try tmp.dir.openDir(io, "app/daemon", .{ .iterate = true });
    defer daemon.close(io);
    try daemon.setPermissions(io, .fromMode(0o000));
    defer daemon.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore daemon permissions: {t}", .{err});
    };

    var app_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "app",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &app_paths);
    try std.testing.expectEqual(@as(usize, 1), app_paths.items.len);

    var brain_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "app/brain",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &brain_paths);
    try std.testing.expectEqual(@as(usize, 1), brain_paths.items.len);

    try tmp.dir.createDirPath(io, id2 ++ "/annotations");
    try tmp.dir.createDirPath(io, id2 ++ "/brain/" ++ id1 ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = id2 ++ "/brain/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    var uuid_app = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        id2,
        true,
        .antigravity,
        64,
        4096,
    );
    defer native.freePaths(allocator, &uuid_app);
    try std.testing.expectEqual(@as(usize, 1), uuid_app.items.len);
}

test "auto mode confines exported uuid dirs while leaving claude brain/uuid unrestricted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "b1000000-0000-4000-8000-000000000001";
    try tmp.dir.createDirPath(io, "export/" ++ id1 ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "export/" ++ id1 ++ "/scratch");
    try tmp.dir.writeFile(io, .{
        .sub_path = "export/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "export/" ++ id1 ++ "/scratch/s.jsonl", .data = "{}\n" },
    );
    var exp_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "export/" ++ id1,
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &exp_paths);
    try std.testing.expectEqual(@as(usize, 1), exp_paths.items.len);

    try tmp.dir.createDirPath(io, "claude/brain/" ++ id1 ++ "/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "claude/brain/" ++ id1 ++ "/subagents/agent-1.jsonl",
        .data = "{}\n",
    });
    var claude_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "claude/brain",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &claude_paths);
    try std.testing.expectEqual(@as(usize, 1), claude_paths.items.len);
}

test "validateDefaultRootsUtf8 rejects non-UTF-8 env vars without dirExists probes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env_custom = std.process.Environ.Map.init(allocator);
    defer env_custom.deinit();
    try env_custom.put("ANTIGRAVITY_APP_DATA_DIR", "/nonexistent/caf\xe9");
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        validateDefaultRootsUtf8(allocator, &env_custom, io, std.Io.Dir.cwd()),
    );

    var env_home = std.process.Environ.Map.init(allocator);
    defer env_home.deinit();
    try env_home.put("HOME", "/nonexistent/caf\xe9");
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        validateDefaultRootsUtf8(allocator, &env_home, io, std.Io.Dir.cwd()),
    );
}

test "auto mode confines .gemini container and keeps brain root above nested brain dirs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "b2000000-0000-4000-8000-000000000001";
    const id2 = "b2000000-0000-4000-8000-000000000002";
    const gem_logs = ".gemini/antigravity-cli/brain/" ++ id1 ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, gem_logs);
    try tmp.dir.createDirPath(io, ".gemini/tmp");
    try tmp.dir.createDirPath(io, ".gemini/sandbox");
    try tmp.dir.writeFile(io, .{
        .sub_path = gem_logs ++ "/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gemini/tmp/bad.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gemini/stray.jsonl", .data = "{}\n" });
    var sandbox = try tmp.dir.openDir(io, ".gemini/sandbox", .{ .iterate = true });
    defer sandbox.close(io);
    try sandbox.setPermissions(io, .fromMode(0o000));
    defer sandbox.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore sandbox permissions: {t}", .{err});
    };
    var gem_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &gem_paths);
    try std.testing.expectEqual(@as(usize, 1), gem_paths.items.len);

    try tmp.dir.createDirPath(io, "brain/" ++ id1 ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/brain/" ++ id2 ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/annotations");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/brain/" ++ id2 ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    var brain_paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "brain",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &brain_paths);
    try std.testing.expectEqual(@as(usize, 1), brain_paths.items.len);
    try std.testing.expect(std.mem.indexOf(u8, brain_paths.items[0], id1) != null);
}

test "familyPathsAlloc fails closed on symlinked or wrong-case canonical paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "b3000000-0000-4000-8000-000000000001";
    const c_id = "b3000000-0000-4000-8000-000000000002";
    const alias_id = "b3000000-0000-4000-8000-000000000009";
    const root_body = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "ext_subs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = root_body,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ext_subs/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    try tmp.dir.symLink(io, r_id, "brain/" ++ alias_id, .{});
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);

    const sym_root = try std.fs.path.join(allocator, &.{
        abs, "brain", alias_id, ".system_generated", "logs", "transcript_full.jsonl",
    });
    defer allocator.free(sym_root);
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        familyPathsAlloc(allocator, io, tmp.dir, sym_root, &reads, 64, 256),
    );
    try std.testing.expectEqual(@as(usize, 0), reads.bytes);
    try std.testing.expectEqual(@as(usize, 0), reads.opened);

    try tmp.dir.symLink(
        io,
        "../../../ext_subs",
        "brain/" ++ r_id ++ "/.system_generated/subagents",
        .{},
    );
    const real_root = try std.fs.path.join(allocator, &.{
        abs, "brain", r_id, ".system_generated", "logs", "transcript_full.jsonl",
    });
    defer allocator.free(real_root);
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        familyPathsAlloc(allocator, io, tmp.dir, real_root, &reads, 64, 256),
    );

    try tmp.dir.deleteFile(io, "brain/" ++ r_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ alias_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ alias_id ++ "\"}\n",
    });
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        familyPathsAlloc(allocator, io, tmp.dir, real_root, &reads, 64, 256),
    );
}

test "familyPathsAlloc rejects wrong-case canonical UUID paths on case-insensitive hosts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "b3000000-0000-4000-8000-000000000001";
    const upper_id = "B3000000-0000-4000-8000-000000000001";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n",
    });
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const upper_root = try std.fs.path.join(allocator, &.{
        abs, "brain", upper_id, ".system_generated", "logs", "transcript_full.jsonl",
    });
    defer allocator.free(upper_root);
    const case_insensitive = (try statPathKindNoSymlink(io, tmp.dir, upper_root)) == .file;
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        if (case_insensitive) error.SessionPathNonCanonical else error.FileNotFound,
        familyPathsAlloc(allocator, io, tmp.dir, upper_root, &reads, 64, 256),
    );
    try std.testing.expectEqual(@as(usize, 0), reads.bytes);
}

test "familyPathsAlloc rejects symlinked non-Antigravity target and non-regular subagent json" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "b4000000-0000-4000-8000-000000000001";
    const c_id = "b4000000-0000-4000-8000-000000000002";
    const s_id = "b4000000-0000-4000-8000-000000000003";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ s_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "codex.jsonl",
        .data = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"codex-1\"}}\n",
    });
    try tmp.dir.symLink(
        io,
        "../../../../codex.jsonl",
        "brain/" ++ s_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .{},
    );
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const sym_codex = try std.fs.path.join(allocator, &.{
        abs, "brain", s_id, ".system_generated", "logs", "transcript_full.jsonl",
    });
    defer allocator.free(sym_codex);
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        familyPathsAlloc(allocator, io, tmp.dir, sym_codex, &reads, 64, 256),
    );
    try std.testing.expectEqual(@as(usize, 0), reads.bytes);

    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n",
    });
    try tmp.dir.createDirPath(
        io,
        "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
    );
    const real_root = try std.fs.path.join(allocator, &.{
        abs, "brain", r_id, ".system_generated", "logs", "transcript_full.jsonl",
    });
    defer allocator.free(real_root);
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        familyPathsAlloc(allocator, io, tmp.dir, real_root, &reads, 64, 256),
    );
}

test "resolveRootsAlloc matches canonicalized ANTIGRAVITY_APP_DATA_DIR to standard dual roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real_home/.gemini/antigravity/brain");
    try tmp.dir.createDirPath(io, "real_home/.gemini/antigravity-cli/brain");
    try tmp.dir.symLink(io, "real_home", "link_home", .{});
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const link_home = try std.fs.path.join(allocator, &.{ abs, "link_home" });
    defer allocator.free(link_home);
    const real_app = try std.fs.path.join(
        allocator,
        &.{ abs, "real_home", ".gemini", "antigravity" },
    );
    defer allocator.free(real_app);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", link_home);
    try env.put("ANTIGRAVITY_APP_DATA_DIR", real_app);
    var both = try resolveRootsAlloc(allocator, &env, io, tmp.dir);
    defer both.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), both.brain_roots.len);
    try std.testing.expect(std.mem.endsWith(u8, both.display_root, "/link_home/.gemini"));

    try tmp.dir.deleteTree(io, "real_home/.gemini/antigravity-cli");
    const missing_cli = try std.fs.path.join(
        allocator,
        &.{ abs, "real_home", ".gemini", "antigravity-cli" },
    );
    defer allocator.free(missing_cli);
    try env.put("ANTIGRAVITY_APP_DATA_DIR", missing_cli);
    var fallback = try resolveRootsAlloc(allocator, &env, io, tmp.dir);
    defer fallback.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), fallback.brain_roots.len);
    try std.testing.expect(std.mem.endsWith(u8, fallback.brain_roots[0], "/antigravity/brain"));
}

test "resolveRootsAlloc deduplicates symlinked standard brains and tolerates absent roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);

    var env_absent = std.process.Environ.Map.init(allocator);
    defer env_absent.deinit();
    try env_absent.put("HOME", abs);
    var empty_std = try resolveRootsAlloc(allocator, &env_absent, io, tmp.dir);
    defer empty_std.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_std.brain_roots.len);

    const custom_missing = try std.fs.path.join(allocator, &.{ abs, "no-such-app" });
    defer allocator.free(custom_missing);
    try env_absent.put("ANTIGRAVITY_APP_DATA_DIR", custom_missing);
    var empty_custom = try resolveRootsAlloc(allocator, &env_absent, io, tmp.dir);
    defer empty_custom.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_custom.brain_roots.len);

    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain");
    try tmp.dir.symLink(io, "antigravity-cli", ".gemini/antigravity", .{});
    var env_link = std.process.Environ.Map.init(allocator);
    defer env_link.deinit();
    try env_link.put("HOME", abs);
    var deduped = try resolveRootsAlloc(allocator, &env_link, io, tmp.dir);
    defer deduped.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), deduped.brain_roots.len);
    try std.testing.expect(
        std.mem.endsWith(u8, deduped.brain_roots[0], "/antigravity-cli/brain"),
    );
}

test "validateDefaultRootsUtf8 rejects non-UTF-8 HOME fallback without breaking native roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real_home/.gemini/antigravity");
    const bad_name = "bad_\xff_home";
    tmp.dir.symLink(io, "real_home", bad_name, .{}) catch return;
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const bad_home = try std.fs.path.join(allocator, &.{ abs, bad_name });
    defer allocator.free(bad_home);
    const real_app = try std.fs.path.join(
        allocator,
        &.{ abs, "real_home", ".gemini", "antigravity" },
    );
    defer allocator.free(real_app);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", bad_home);
    try env.put("ANTIGRAVITY_APP_DATA_DIR", real_app);

    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        validateDefaultRootsUtf8(allocator, &env, io, tmp.dir),
    );
    var native_roots = try resolveRootsAlloc(allocator, &env, io, tmp.dir);
    defer native_roots.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), native_roots.brain_roots.len);
}

test "pruned walk confines empty or standalone .gemini and rejects non-canonical nested roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "b5000000-0000-4000-8000-000000000001";
    const alias_id = "b5000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain");
    try tmp.dir.createDirPath(io, ".gemini/tmp");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/brain/" ++ id ++ ".jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gemini/tmp/noise.jsonl", .data = "{}\n" });
    var gem = try collectPrunedJsonlPaths(allocator, io, tmp.dir, ".gemini", true, .auto, 64, 4096);
    defer native.freePaths(allocator, &gem);
    try std.testing.expectEqual(@as(usize, 1), gem.items.len);

    try tmp.dir.createDirPath(io, "brain/" ++ id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.symLink(io, id, "brain/" ++ alias_id, .{});
    for ([_][]const u8{
        "brain/" ++ alias_id,
        "brain/" ++ alias_id ++ "/.system_generated",
        "brain/" ++ alias_id ++ "/.system_generated/logs",
    }) |bad_root| {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(allocator, io, tmp.dir, bad_root, true, .auto, 64, 4096),
        );
    }
    const upper_id = "B5000000-0000-4000-8000-000000000001";
    const upper_root = "brain/" ++ upper_id ++ "/.system_generated/logs";
    const case_fold = (try statPathKindNoSymlink(io, tmp.dir, upper_root)) == .directory;
    try std.testing.expectError(
        if (case_fold) error.SessionPathNonCanonical else error.SessionRootUnavailable,
        collectPrunedJsonlPaths(allocator, io, tmp.dir, upper_root, true, .auto, 64, 4096),
    );
}

test "role probes match exact on-disk casing and preserve mixed-case or backslash trees" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "b6000000-0000-4000-8000-000000000001";
    try tmp.dir.createDirPath(io, "mixed/Brain/" ++ id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "mixed/Brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "mixed/codex.jsonl", .data = "{}\n" });
    var mixed = try collectPrunedJsonlPaths(allocator, io, tmp.dir, "mixed", true, .auto, 64, 4096);
    defer native.freePaths(allocator, &mixed);
    try std.testing.expectEqual(@as(usize, 2), mixed.items.len);

    try tmp.dir.createDirPath(io, "claude/" ++ id ++ "/.System_Generated");
    try tmp.dir.createDirPath(io, "claude/" ++ id ++ "/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "claude/" ++ id ++ "/subagents/agent-1.jsonl",
        .data = "{}\n",
    });
    var cl = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "claude/" ++ id,
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &cl);
    try std.testing.expectEqual(@as(usize, 1), cl.items.len);

    if (@import("builtin").os.tag != .windows) {
        const bs_dir = "bs/foo\\" ++ id;
        try tmp.dir.createDirPath(io, bs_dir ++ "/.system_generated");
        try tmp.dir.writeFile(io, .{ .sub_path = bs_dir ++ "/rollout.jsonl", .data = "{}\n" });
        var bs = try collectPrunedJsonlPaths(allocator, io, tmp.dir, bs_dir, true, .auto, 64, 4096);
        defer native.freePaths(allocator, &bs);
        try std.testing.expectEqual(@as(usize, 1), bs.items.len);
        const bs_logs = "bs/" ++ id ++ "\\.system_generated\\logs";
        try tmp.dir.createDirPath(io, bs_logs);
        try tmp.dir.writeFile(io, .{ .sub_path = bs_logs ++ "/c.jsonl", .data = "{}\n" });
        var bs2 = try collectPrunedJsonlPaths(
            allocator,
            io,
            tmp.dir,
            bs_logs,
            true,
            .auto,
            64,
            4096,
        );
        defer native.freePaths(allocator, &bs2);
        try std.testing.expectEqual(@as(usize, 1), bs2.items.len);
    }
}

test "standard .gemini sub-roots stay confined in auto mode and app dir keeps standalone" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "b7000000-0000-4000-8000-000000000001";
    const id2 = "b7000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain/" ++ id2 ++ "/scratch");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/brain/" ++ id ++ ".jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/brain/stray.jsonl",
        .data = "bad\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/brain/" ++ id2 ++ "/scratch/s.jsonl",
        .data = "bad\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/history.jsonl",
        .data = "bad\n",
    });
    var brain_auto = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini/antigravity-cli/brain",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &brain_auto);
    try std.testing.expectEqual(@as(usize, 1), brain_auto.items.len);

    var app_auto = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini/antigravity-cli",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &app_auto);
    try std.testing.expectEqual(@as(usize, 1), app_auto.items.len);

    try tmp.dir.createDirPath(io, id2 ++ "/brain");
    try tmp.dir.writeFile(io, .{
        .sub_path = id2 ++ "/brain/" ++ id ++ ".jsonl",
        .data = "{}\n",
    });
    var app_agy = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        id2,
        true,
        .antigravity,
        64,
        4096,
    );
    defer native.freePaths(allocator, &app_agy);
    try std.testing.expectEqual(@as(usize, 1), app_agy.items.len);
}

test "standard .gemini and app dirs stay confined in auto mode without or with symlinked brain" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/conversations");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/history.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/conversations/stray.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gemini/tmp.jsonl", .data = "{}\n" });

    var gem_empty = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &gem_empty);
    try std.testing.expectEqual(@as(usize, 0), gem_empty.items.len);

    var app_empty = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini/antigravity-cli",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &app_empty);
    try std.testing.expectEqual(@as(usize, 0), app_empty.items.len);

    try tmp.dir.createDirPath(io, "ext-brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "ext-brain/stray.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "../../ext-brain", ".gemini/antigravity-cli/brain", .{});
    var gem_sym = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &gem_sym);
    try std.testing.expectEqual(@as(usize, 0), gem_sym.items.len);
    var app_sym = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        ".gemini/antigravity-cli",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &app_sym);
    try std.testing.expectEqual(@as(usize, 0), app_sym.items.len);
}

test "wrong-case structural segment aliases fail closed on case-insensitive hosts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "b8000000-0000-4000-8000-000000000001";
    try tmp.dir.createDirPath(io, "brain/" ++ id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"ok\"}\n",
    });
    const case_fold = (try statPathKindNoSymlink(io, tmp.dir, "Brain")) == .directory;
    if (!case_fold) return;
    for ([_][]const u8{
        "brain/" ++ id ++ "/.System_Generated/logs/transcript_full.jsonl",
        "brain/" ++ id ++ "/.system_generated/Logs/transcript_full.jsonl",
        "brain/" ++ id ++ "/.system_generated/logs/Transcript_Full.jsonl",
        "Brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl",
    }) |bad_path| {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, bad_path),
        );
        var reads = native.DiscoveryReads{};
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            familyPathsAlloc(allocator, io, tmp.dir, bad_path, &reads, 64, 256),
        );
    }
    for ([_][]const u8{
        "Brain",
        "Brain/" ++ id ++ "/.system_generated/logs",
        "brain/" ++ id ++ "/.System_Generated",
        "brain/" ++ id ++ "/.system_generated/Logs",
    }) |bad_root| {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(allocator, io, tmp.dir, bad_root, true, .auto, 64, 4096),
        );
    }
}

test "wrong-case populated standard and antigravity roots fail closed while custom wrappers pass" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "b9000000-0000-4000-8000-000000000001";
    const row = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"ok\"}\n";
    const std_log = ".gemini/antigravity-cli/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, std_log);
    try tmp.dir.writeFile(io, .{ .sub_path = std_log ++ "/transcript_full.jsonl", .data = row });
    const wrap_log = "mywrapper/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, wrap_log);
    try tmp.dir.writeFile(io, .{ .sub_path = wrap_log ++ "/transcript_full.jsonl", .data = row });
    const upper_log = "custom/Brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, upper_log);
    try tmp.dir.writeFile(io, .{ .sub_path = upper_log ++ "/transcript_full.jsonl", .data = row });
    if ((try statPathKindNoSymlink(io, tmp.dir, ".Gemini")) != .directory) return;
    for ([_][]const u8{
        ".Gemini",
        ".gemini/Antigravity-Cli",
        ".Gemini/antigravity-cli",
        ".gemini/Antigravity-Cli/brain",
        ".Gemini/antigravity-cli/brain",
        ".gemini/antigravity-cli/Brain",
        "custom/brain",
    }) |bad_root| {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(allocator, io, tmp.dir, bad_root, true, .auto, 64, 4096),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(
                allocator,
                io,
                tmp.dir,
                bad_root,
                true,
                .antigravity,
                64,
                4096,
            ),
        );
    }
    var custom_ok = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "MyWrapper",
        true,
        .auto,
        64,
        4096,
    );
    defer native.freePaths(allocator, &custom_ok);
    try std.testing.expectEqual(@as(usize, 1), custom_ok.items.len);
    var custom_agy = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "MyWrapper/brain",
        true,
        .antigravity,
        64,
        4096,
    );
    defer native.freePaths(allocator, &custom_agy);
    try std.testing.expectEqual(@as(usize, 1), custom_agy.items.len);
}

test "narrow roots inherit configured and standard exclusions before and after export" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const id = "ba000000-0000-4000-8000-000000000001";
    for ([_][]const u8{ "custom", ".gemini/antigravity" }) |app| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var data = try tmp.dir.createDirPathOpen(io, app, .{});
        defer data.close(io);
        try data.createDirPath(io, "brain/" ++ id ++ "/scratch/nested");
        try data.writeFile(io, .{ .sub_path = "history.jsonl", .data = "{}" });
        try data.writeFile(io, .{ .sub_path = "brain/stray.jsonl", .data = "{}" });
        try data.writeFile(io, .{ .sub_path = "brain/" ++ id ++ ".jsonl", .data = "{}" });
        try data.writeFile(io, .{ .sub_path = "brain/" ++ id ++ "/art.jsonl", .data = "{}" });
        try data.writeFile(io, .{
            .sub_path = "brain/" ++ id ++ "/scratch/nested/art.jsonl",
            .data = "{}",
        });
        try tmp.dir.symLink(io, app, "link", .{});
        try tmp.dir.symLink(io, "link/brain", "archive", .{});
        const mode: PruneMode = if (std.mem.eql(u8, app, "custom"))
            try configuredMode(allocator, io, tmp.dir, "link")
        else
            .auto;
        defer mode.deinit(allocator);
        for ([_][]const u8{ app, "link", "archive", "link/brain" }) |p| {
            var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, p, true, mode, 1, 64);
            defer native.freePaths(allocator, &paths);
            try std.testing.expectEqual(1, paths.items.len);
            try std.testing.expect(std.mem.endsWith(u8, paths.items[0], id ++ ".jsonl"));
        }
        for ([_][]const u8{ "archive/" ++ id, "link/brain/" ++ id ++ "/scratch/nested" }) |p| {
            var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, p, true, mode, 0, 64);
            defer native.freePaths(allocator, &paths);
            try std.testing.expectEqual(0, paths.items.len);
        }
    }
}

test "alias to an exported logs directory retains identity and prunes every auxiliary subtree" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "bb000000-0000-4000-8000-000000000001";
    const conv = "app/brain/" ++ id;
    const sys = conv ++ "/.system_generated";
    const logs = sys ++ "/logs";
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.symLink(io, logs, "archive", .{});
    try tmp.dir.symLink(io, "app/brain", "saved", .{});
    for ([_][]const u8{ "/transcript.jsonl", "/transcript_full.jsonl", "/stray.jsonl" }) |file| {
        const p = try std.mem.concat(allocator, u8, &.{ logs, file });
        defer allocator.free(p);
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "{}" });
    }
    for ([_][]const u8{
        "app/annotations",   "app/conversations", conv ++ "/scratch",
        sys ++ "/subagents", sys ++ "/messages",  sys ++ "/tasks",
        sys ++ "/steps",     logs ++ "/chunks",   "archive/chunks",
    }) |path| {
        var aux = try tmp.dir.createDirPathOpen(io, path, .{});
        defer aux.close(io);
        try aux.writeFile(io, .{ .sub_path = "other.jsonl", .data = "{}" });
        var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, path, true, .auto, 0, 64);
        defer native.freePaths(allocator, &paths);
        try std.testing.expectEqual(0, paths.items.len);
    }
    for ([_][]const u8{ "archive", "saved", "saved/" ++ id }) |root| {
        var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, root, true, .auto, 1, 64);
        defer native.freePaths(allocator, &paths);
        try std.testing.expectEqual(1, paths.items.len);
        const full = logs ++ "/transcript_full.jsonl";
        try std.testing.expect(std.mem.endsWith(u8, paths.items[0], full));
    }
}

test "structural case aliases fail for direct probes and canonical targets in both directions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "bc000000-0000-4000-8000-000000000001";
    const tail = "/" ++ id ++ "/.system_generated/logs";
    for ([_][]const u8{ "app/brain", "export/Brain", ".gemini/antigravity/brain" }) |base| {
        const log = try std.mem.concat(allocator, u8, &.{ base, tail });
        defer allocator.free(log);
        var logs = try tmp.dir.createDirPathOpen(io, log, .{});
        defer logs.close(io);
        try logs.writeFile(io, .{ .sub_path = "transcript_full.jsonl", .data = "{}" });
    }
    if ((try statPathKindNoSymlink(io, tmp.dir, "app/Brain")) != .directory) return;
    for ([_][]const u8{
        "app/Brain", "export/brain", ".Gemini/antigravity/brain", ".gemini/Antigravity/brain",
    }) |alias| {
        const logs = try std.mem.concat(allocator, u8, &.{ alias, tail });
        defer allocator.free(logs);
        const path = try std.fs.path.join(allocator, &.{ logs, "transcript_full.jsonl" });
        defer allocator.free(path);
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{alias}, id),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, path),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(allocator, io, tmp.dir, logs, true, .auto, 4, 64),
        );
    }
    var found = try probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{"APP/brain"}, id);
    defer native.freePaths(allocator, &found);
    try std.testing.expectEqual(1, found.items.len);
    try verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, found.items[0]);
}

test "role probes count the entire directory and gemini ignores a stray brain" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "bd000000-0000-4000-8000-000000000001";
    const stray = ".gemini/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, stray);
    try tmp.dir.writeFile(io, .{ .sub_path = stray ++ "/transcript_full.jsonl", .data = "{}" });
    for ([_][]const u8{ ".gemini/brain/a", ".gemini/brain/z" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    const brain = ".gemini/brain";
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        collectPrunedJsonlPaths(allocator, io, tmp.dir, brain, true, .auto, 1, 8),
    );
    var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, brain, true, .auto, 1, 9);
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(1, paths.items.len);
    try tmp.dir.createDirPath(io, ".gemini/antigravity/brain");
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain");
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        collectPrunedJsonlPaths(allocator, io, tmp.dir, ".gemini", true, .auto, 0, 4),
    );
    var gem = try collectPrunedJsonlPaths(allocator, io, tmp.dir, ".gemini", true, .auto, 0, 5);
    defer native.freePaths(allocator, &gem);
    try std.testing.expectEqual(0, gem.items.len);
}

test "explicit live Codex root retains history and variants under a brain-shaped tree" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "be000000-0000-4000-8000-000000000001";
    const logs = "sessions/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, logs);
    for ([_][]const u8{
        "sessions/history.jsonl", logs ++ "/transcript_full.jsonl", logs ++ "/transcript.jsonl",
    }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "{}" });
    }
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", home);
    var paths = try native.resolveTargetPaths(
        allocator,
        io,
        tmp.dir,
        .{ .root = "sessions", .environment = &env },
        false,
    );
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(3, paths.items.len);
}

fn expectSelectedPaths(
    dir: std.Io.Dir,
    app: ?[]const u8,
    selection: native.Options,
    expected: []const []const u8,
) !void {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    if (app) |value| try env.put("ANTIGRAVITY_APP_DATA_DIR", value);
    var options = selection;
    options.environment = &env;
    var paths = try native.resolveTargetPaths(allocator, std.testing.io, dir, options, false);
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(expected.len, paths.items.len);
    for (expected, paths.items) |suffix, path| {
        try std.testing.expect(std.mem.endsWith(u8, path, suffix));
    }
}

test "explicit independent roots survive configured and standard app ancestors" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const app = ".gemini/antigravity-cli/profiles/secondary";
    const file = app ++ "/brain/bf000000-0000-4000-8000-000000000001.jsonl";
    try tmp.dir.createDirPath(io, app ++ "/brain");
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = app ++ "/brain/stray.jsonl", .data = "{}" });
    for ([_][]const u8{ ".gemini/backup", ".claude/projects" }) |name| {
        var other = try tmp.dir.createDirPathOpen(io, name, .{});
        defer other.close(io);
        try other.writeFile(io, .{ .sub_path = "session.jsonl", .data = "{}" });
        try expectSelectedPaths(tmp.dir, null, .{ .root = name }, &.{"session.jsonl"});
        try expectSelectedPaths(tmp.dir, ".", .{ .root = name }, &.{"session.jsonl"});
    }
    try expectSelectedPaths(tmp.dir, app, .{ .source = .antigravity }, &.{file});
    try expectSelectedPaths(tmp.dir, app, .{ .root = app }, &.{file});
    try expectSelectedPaths(tmp.dir, app, .{ .root = app ++ "/brain" }, &.{file});
}

test "walk keeps caller spelling of unrelated exports when a configured app is beneath an alias" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = "app/brain/bf000000-0000-4000-8000-000000000002.jsonl";
    try tmp.dir.createDirPath(io, "base/app/brain");
    try tmp.dir.symLink(io, "base", "alias", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "base/session.jsonl", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "base/" ++ file, .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "base/app/brain/stray.jsonl", .data = "{}" });
    try expectSelectedPaths(tmp.dir, "base/app", .{ .root = "alias" }, &.{
        "alias/" ++ file, "alias/session.jsonl",
    });
}

test "auxiliary paths stay excluded through direct selection and outward symlinks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const conv = "app/brain/bf000000-0000-4000-8000-000000000003";
    const logs = conv ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{}" });
    for ([_][]const u8{ "app/tasks", "app/messages", "app/steps", "app/chunks" }) |path| {
        var aux = try tmp.dir.createDirPathOpen(io, path, .{});
        defer aux.close(io);
        try aux.writeFile(io, .{ .sub_path = "noise.jsonl", .data = "{}" });
        try expectSelectedPaths(tmp.dir, null, .{ .root = path }, &.{});
    }
    try tmp.dir.symLink(io, ".system_generated/logs", conv ++ "/scratch", .{});
    try tmp.dir.symLink(io, logs, "export", .{});
    try tmp.dir.symLink(io, conv, "alias", .{});
    try expectSelectedPaths(tmp.dir, null, .{ .root = "export" }, &.{file});
    try expectSelectedPaths(tmp.dir, null, .{ .root = "alias/scratch" }, &.{});
    try expectSelectedPaths(tmp.dir, null, .{ .root = conv ++ "/scratch" }, &.{});
    try expectSelectedPaths(tmp.dir, "app", .{ .root = conv ++ "/scratch" }, &.{});
}

test "symlinked conversation cannot expand to its brain or escape to an unrelated directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const conv = "app/brain/bf000000-0000-4000-8000-000000000004";
    const alias = "app/brain/bf000000-0000-4000-8000-000000000005";
    const logs = conv ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{}" });
    try tmp.dir.createDirPath(io, "export");
    try tmp.dir.writeFile(io, .{ .sub_path = "export/session.jsonl", .data = "{}" });
    for ([_][]const u8{ ".", "../../export" }) |target| {
        try tmp.dir.symLink(io, target, alias, .{});
        try expectSelectedPaths(tmp.dir, "app", .{ .root = "app/brain" }, &.{file});
        for ([_]?[]const u8{ null, "app" }) |app| {
            try std.testing.expectError(
                error.SessionPathNonCanonical,
                expectSelectedPaths(tmp.dir, app, .{ .root = alias }, &.{}),
            );
        }
        try tmp.dir.deleteFile(io, alias);
    }
    try tmp.dir.createDirPath(io, "other/brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "other/brain/export.jsonl", .data = "{}" });
    try tmp.dir.symLink(io, ".", "other/brain/bf000000-0000-4000-8000-000000000005", .{});
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        expectSelectedPaths(tmp.dir, null, .{
            .root = "other/brain/bf000000-0000-4000-8000-000000000005",
        }, &.{}),
    );
}

test "selected standard and configured brains keep their own annotation base across links" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const app = ".gemini/antigravity-cli";
    const brain = app ++ "/brain";
    const conv = brain ++ "/bf000000-0000-4000-8000-000000000006";
    const logs = conv ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, "physical/brain");
    try tmp.dir.createDirPath(io, app ++ "/annotations");
    try tmp.dir.symLink(io, "../../physical/brain", brain, .{});
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{}" });
    try expectSelectedPaths(tmp.dir, app, .{ .source = .antigravity }, &.{file});
    try expectSelectedPaths(tmp.dir, app, .{ .path = file }, &.{file});
    for ([_][]const u8{ brain, conv, logs, app, ".gemini" }) |root| {
        try expectSelectedPaths(tmp.dir, app, .{ .root = root }, &.{file});
        try expectSelectedPaths(tmp.dir, null, .{ .root = root }, &.{file});
    }
}

test "sole linked standard app confines gemini and shared brains appear once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = "brain/bf000000-0000-4000-8000-000000000007.jsonl";
    try tmp.dir.createDirPath(io, ".gemini");
    try tmp.dir.createDirPath(io, "physical/brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "physical/" ++ file, .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "physical/brain/stray.jsonl", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gemini/stray.jsonl", .data = "{}" });
    try tmp.dir.symLink(io, "../physical", ".gemini/antigravity-cli", .{});
    try expectSelectedPaths(tmp.dir, null, .{ .root = ".gemini" }, &.{"antigravity-cli/" ++ file});
    try tmp.dir.symLink(io, "../physical", ".gemini/antigravity", .{});
    try expectSelectedPaths(tmp.dir, null, .{ .root = ".gemini" }, &.{"antigravity/" ++ file});
}

test "linked brain retains its role across different target names and narrower selections" {
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000008";
    const logs = id ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "store/" ++ logs);
    try tmp.dir.symLink(io, "../store", "app/brain", .{});
    try tmp.dir.symLink(io, "app", "alias", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "store/" ++ file, .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "store/stray.jsonl", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/history.jsonl", .data = "{}" });
    for ([_]?[]const u8{ null, "app", "alias" }) |app| {
        for ([_][]const u8{
            "app", "alias", "app/brain", "alias/brain", "app/brain/" ++ id, "alias/brain/" ++ logs,
        }) |root| {
            try expectSelectedPaths(tmp.dir, app, .{ .root = root }, &.{"brain/" ++ file});
        }
    }
    try expectSelectedPaths(tmp.dir, null, .{ .root = "store" }, &.{ file, "stray.jsonl" });
}

test "links below structural aliases keep exclusions even after another outward link" {
    const io = std.testing.io;
    const conv = "export/bf000000-0000-4000-8000-000000000009";
    const sys = conv ++ "/.system_generated";
    const logs = sys ++ "/logs";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, logs);
    try tmp.dir.createDirPath(io, "ordinary/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "ordinary/nested/session.jsonl", .data = "{}" });
    try tmp.dir.symLink(io, conv, "conversation", .{});
    try tmp.dir.symLink(io, sys, "generated", .{});
    try tmp.dir.symLink(io, logs, "canonical", .{});
    try tmp.dir.symLink(io, "ordinary", "other", .{});
    try tmp.dir.symLink(io, "../../ordinary", conv ++ "/artifacts", .{});
    try tmp.dir.symLink(io, "../../../ordinary", sys ++ "/subagents", .{});
    try tmp.dir.symLink(io, "../../../../ordinary", logs ++ "/chunks", .{});
    for ([_][]const u8{
        "conversation/artifacts",        "generated/subagents",        "canonical/chunks",
        "conversation/artifacts/nested", "generated/subagents/nested", "canonical/chunks/nested",
    }) |root| try expectSelectedPaths(tmp.dir, null, .{ .root = root }, &.{});
    const other = "other/nested";
    try expectSelectedPaths(tmp.dir, null, .{ .root = other }, &.{other ++ "/session.jsonl"});
}

test "nested linked apps are classified by their conversation marker" {
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000010";
    const logs = id ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    for ([_][]const u8{ "backup/antigravity-cli", "backup/custom" }) |app| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var data = try tmp.dir.createDirPathOpen(io, app, .{});
        defer data.close(io);
        try tmp.dir.createDirPath(io, "store/" ++ id ++ "/subagents");
        try tmp.dir.symLink(io, "backup", "alias", .{});
        try data.symLink(io, "../../store", "brain", .{});
        try data.writeFile(io, .{ .sub_path = "history.jsonl", .data = "{}" });
        try tmp.dir.writeFile(io, .{ .sub_path = "backup/session.jsonl", .data = "{}" });
        const roots = [_][]const u8{ "backup", "alias" };
        for (roots) |root| {
            const ordinary = &.{ "history.jsonl", "session.jsonl" };
            try expectSelectedPaths(tmp.dir, null, .{ .root = root }, ordinary);
        }
        try tmp.dir.createDirPath(io, "store/" ++ logs);
        try tmp.dir.writeFile(io, .{ .sub_path = "store/" ++ file, .data = "{}" });
        for (roots) |root| {
            try expectSelectedPaths(tmp.dir, null, .{ .root = root }, &.{ file, "session.jsonl" });
        }
    }
}

test "a shared nested brain contributes once and distinct stores keep matching ids" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const logs = "bf000000-0000-4000-8000-000000000011/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "backup/store/brain", "backup/copy/brain" }) |path| {
        var brain = try tmp.dir.createDirPathOpen(io, path, .{});
        defer brain.close(io);
        try brain.createDirPath(io, logs);
        try brain.writeFile(io, .{ .sub_path = file, .data = "{}" });
    }
    const app = "backup/antigravity-cli";
    try tmp.dir.createDirPath(io, app);
    try tmp.dir.symLink(io, "../store/brain", app ++ "/brain", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = app ++ "/history.jsonl", .data = "{}" });
    try tmp.dir.symLink(io, "backup", "outer", .{});
    try expectSelectedPaths(tmp.dir, null, .{ .root = app }, &.{app ++ "/brain/" ++ file});
    for ([_][]const u8{ "backup", "outer" }) |root| {
        var paths = try collectPrunedJsonlPaths(allocator, io, tmp.dir, root, true, .auto, 2, 64);
        defer native.freePaths(allocator, &paths);
        try std.testing.expectEqual(2, paths.items.len);
        try std.testing.expect(std.mem.endsWith(u8, paths.items[0], "copy/brain/" ++ file));
        try std.testing.expect(std.mem.endsWith(u8, paths.items[1], "store/brain/" ++ file));
    }
}

test "structural links preserve exact spelling when the target has another name" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const id = "bf000000-0000-4000-8000-000000000012";
    const tail = "/" ++ id ++ "/.system_generated/logs";
    const file = tail ++ "/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.createDirPath(io, "store" ++ tail);
    try tmp.dir.writeFile(io, .{ .sub_path = "store" ++ file, .data = "{}" });
    try tmp.dir.symLink(io, "../store", "app/brain", .{});
    try tmp.dir.symLink(io, "../store", "other/Brain", .{});
    try tmp.dir.createDirPath(io, ".gemini");
    try tmp.dir.symLink(io, "../app", ".gemini/antigravity", .{});
    try tmp.dir.symLink(io, "../app", ".gemini/antigravity-cli", .{});
    for ([_][]const u8{
        "app/brain", ".gemini/antigravity/brain", ".gemini/antigravity-cli/brain",
    }) |selected| {
        try expectSelectedPaths(tmp.dir, null, .{ .root = selected }, &.{"brain" ++ file});
        var paths = try probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{selected}, id);
        defer native.freePaths(allocator, &paths);
        try std.testing.expectEqual(1, paths.items.len);
    }
    if ((try statPathKindNoSymlink(io, tmp.dir, "app/Brain")) == null) {
        try tmp.dir.createDirPath(io, "app/Brain");
        try tmp.dir.writeFile(io, .{ .sub_path = "app/Brain/session.jsonl", .data = "{}" });
        try expectSelectedPaths(tmp.dir, null, .{ .root = "app/Brain" }, &.{"session.jsonl"});
        return;
    }
    for ([_][]const u8{
        "app/Brain",
        "other/brain",
        ".gemini/Antigravity/brain",
        ".gemini/Antigravity-Cli/brain",
        ".Gemini/antigravity-cli/brain",
    }) |alias| {
        const path = try std.mem.concat(allocator, u8, &.{ alias, file });
        defer allocator.free(path);
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{alias}, id),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, path),
        );
        for ([_][]const u8{ alias, std.fs.path.dirname(path).? }) |root| {
            try std.testing.expectError(
                error.SessionPathNonCanonical,
                expectSelectedPaths(tmp.dir, null, .{ .root = root }, &.{}),
            );
        }
    }
}

test "exact-case standard brain resolution ignores case-folded siblings and preserves links" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000020";
    const tail = id ++ "/.system_generated/logs/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".gemini/Antigravity/brain/" ++ id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/Antigravity/brain/" ++ tail,
        .data = "{}\n",
    });
    if ((try statPathKindNoSymlink(io, tmp.dir, ".gemini/antigravity")) != .directory) return;
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli");
    try tmp.dir.symLink(io, "../Antigravity/brain", ".gemini/antigravity-cli/brain", .{});
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", abs);
    var roots = try resolveRootsAlloc(allocator, &env, io, tmp.dir);
    defer roots.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), roots.brain_roots.len);
    try std.testing.expect(std.mem.endsWith(u8, roots.brain_roots[0], "/antigravity-cli/brain"));
    try expectSelectedPaths(
        tmp.dir,
        null,
        .{ .root = ".gemini" },
        &.{"antigravity-cli/brain/" ++ tail},
    );
    var walked = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        roots.brain_roots[0],
        true,
        .antigravity,
        16,
        256,
    );
    defer native.freePaths(allocator, &walked);
    try std.testing.expectEqual(@as(usize, 1), walked.items.len);
}

test "exact-case symlinked structural directories allow case-variant targets across platforms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000021";
    const logs = "/" ++ id ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "target/Brain" ++ logs);
    try tmp.dir.writeFile(io, .{ .sub_path = "target/Brain" ++ file, .data = "{}\n" });
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.symLink(io, "../target/Brain", "app/brain", .{});
    try tmp.dir.createDirPath(io, ".gemini");
    try tmp.dir.symLink(io, "../app", ".gemini/antigravity", .{});
    try tmp.dir.createDirPath(io, "target/Antigravity/brain" ++ logs);
    try tmp.dir.writeFile(io, .{ .sub_path = "target/Antigravity/brain" ++ file, .data = "{}\n" });
    try tmp.dir.symLink(io, "../target/Antigravity", ".gemini/antigravity-cli", .{});
    for ([_][]const u8{
        "app/brain", ".gemini/antigravity/brain", ".gemini/antigravity-cli/brain",
    }) |brain| {
        try expectSelectedPaths(tmp.dir, null, .{ .root = brain }, &.{"brain" ++ file});
        var found = try probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{brain}, id);
        defer native.freePaths(allocator, &found);
        try std.testing.expectEqual(@as(usize, 1), found.items.len);
        try verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, found.items[0]);
    }
    try expectSelectedPaths(tmp.dir, null, .{ .root = "app" }, &.{"app/brain" ++ file});
}

test "wrong-case app segments under symlinked gemini fail closed across all entry points" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000022";
    const logs = "/" ++ id ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dotfiles/gemini/antigravity/brain" ++ logs);
    try tmp.dir.writeFile(io, .{
        .sub_path = "dotfiles/gemini/antigravity/brain" ++ file,
        .data = "{}\n",
    });
    try tmp.dir.symLink(io, "dotfiles/gemini", ".gemini", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, ".gemini/Antigravity")) != .directory) return;
    try expectSelectedPaths(
        tmp.dir,
        null,
        .{ .root = ".gemini/antigravity/brain" },
        &.{"brain" ++ file},
    );
    for ([_][]const u8{ ".gemini/Antigravity/brain", ".Gemini/antigravity/brain" }) |bad_brain| {
        const bad_file = try std.mem.concat(allocator, u8, &.{ bad_brain, file });
        defer allocator.free(bad_file);
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(allocator, io, tmp.dir, bad_brain, true, .auto, 16, 256),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{bad_brain}, id),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, bad_file),
        );
    }
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(
            allocator,
            io,
            tmp.dir,
            ".gemini/Antigravity",
            true,
            .auto,
            16,
            256,
        ),
    );
}

test "wrong-case linked standard roots without system_generated fail closed and stay confined" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000023";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ext-brain/" ++ id);
    try tmp.dir.writeFile(io, .{ .sub_path = "ext-brain/stray.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ext-brain/" ++ id ++ "/note.jsonl", .data = "{}\n" });
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli");
    try tmp.dir.symLink(io, "../../ext-brain", ".gemini/antigravity-cli/brain", .{});
    try tmp.dir.createDirPath(io, "physical/brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "physical/history.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "physical/brain/stray.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "../physical", ".gemini/antigravity", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, ".Gemini")) != .directory) return;
    for ([_][]const u8{
        ".gemini/antigravity-cli/Brain",
        ".gemini/antigravity-cli/Brain/" ++ id,
        ".gemini/Antigravity-Cli/brain",
        ".Gemini/antigravity-cli/brain",
        ".gemini/Antigravity",
        ".Gemini/antigravity",
        ".gemini/Antigravity/brain",
        ".Gemini/antigravity/brain",
    }) |bad_root| {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(allocator, io, tmp.dir, bad_root, true, .auto, 16, 256),
        );
    }
}

test "configuredMode ignores mixed-case Brain directories and preserves external corpora" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/Brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/Brain/session.jsonl", .data = "{}\n" });
    try tmp.dir.createDirPath(io, "codex_export");
    try tmp.dir.writeFile(io, .{ .sub_path = "codex_export/rollout.jsonl", .data = "{}\n" });
    try tmp.dir.createDirPath(io, "app2");
    try tmp.dir.symLink(io, "../codex_export", "app2/Brain", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, "app/brain")) != .directory) return;
    const mode1 = try configuredMode(allocator, io, tmp.dir, "app");
    defer mode1.deinit(allocator);
    try std.testing.expect(mode1.configured.brain == null);
    const mode2 = try configuredMode(allocator, io, tmp.dir, "app2");
    defer mode2.deinit(allocator);
    try std.testing.expect(mode2.configured.brain == null);
    try expectSelectedPaths(tmp.dir, "app", .{ .root = "app/Brain" }, &.{"session.jsonl"});
    try expectSelectedPaths(tmp.dir, "app2", .{ .root = "codex_export" }, &.{"rollout.jsonl"});
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        expectSelectedPaths(tmp.dir, "app", .{ .root = "app/brain" }, &.{}),
    );
}

test "speculative role probes tolerate symlink loops and unreadable outside-root dirs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "codex/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "codex/session.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "brain", "codex/brain", .{});
    try tmp.dir.createDirPath(io, "locked");
    var locked = try tmp.dir.openDir(io, "locked", .{ .iterate = true });
    defer locked.close(io);
    try locked.setPermissions(io, .fromMode(0o000));
    defer locked.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore locked permissions: {t}", .{err});
    };
    try tmp.dir.symLink(io, "../../locked", "codex/sub/brain", .{});
    try expectSelectedPaths(tmp.dir, null, .{ .root = "codex" }, &.{"codex/session.jsonl"});

    try tmp.dir.createDirPath(io, "work/tasks");
    try tmp.dir.createDirPath(io, "work/brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/tasks/session.jsonl", .data = "{}\n" });
    var sib_brain = try tmp.dir.openDir(io, "work/brain", .{ .iterate = true });
    defer sib_brain.close(io);
    try sib_brain.setPermissions(io, .fromMode(0o000));
    defer sib_brain.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore sibling brain permissions: {t}", .{err});
    };
    try expectSelectedPaths(
        tmp.dir,
        null,
        .{ .root = "work/tasks" },
        &.{"work/tasks/session.jsonl"},
    );

    try tmp.dir.createDirPath(io, "restricted/tasks");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "restricted/tasks/session.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "../other", "restricted/brain", .{});
    var restr = try tmp.dir.openDir(io, "restricted", .{ .iterate = true });
    defer restr.close(io);
    try restr.setPermissions(io, .fromMode(0o111));
    defer restr.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore restricted permissions: {t}", .{err});
    };
    var paths = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "restricted/tasks",
        true,
        .auto,
        16,
        16,
    );
    defer native.freePaths(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
}

test "double-indirection aliases, 0111 structural symlinks, and unreadable roots stay sound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const id = "bf000000-0000-4000-8000-000000000024";
    const logs = "/" ++ id ++ "/.system_generated/logs";
    const file = logs ++ "/transcript_full.jsonl";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store" ++ logs);
    try tmp.dir.writeFile(io, .{ .sub_path = "store" ++ file, .data = "{}\n" });
    try tmp.dir.createDirPath(io, "locked_parent");
    try tmp.dir.symLink(io, "../store", "locked_parent/brain", .{});
    var lp = try tmp.dir.openDir(io, "locked_parent", .{ .iterate = true });
    defer lp.close(io);
    try lp.setPermissions(io, .fromMode(0o111));
    defer lp.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore locked_parent permissions: {t}", .{err});
    };
    try expectSelectedPaths(tmp.dir, null, .{ .root = "locked_parent/brain" }, &.{"brain" ++ file});
    var probed = try probeDirectCandidatesAlloc(
        allocator,
        io,
        tmp.dir,
        &.{"locked_parent/brain"},
        id,
    );
    defer native.freePaths(allocator, &probed);
    try std.testing.expectEqual(@as(usize, 1), probed.items.len);
    try verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, probed.items[0]);
    if ((try statPathKindNoSymlink(io, tmp.dir, "locked_parent/Brain")) == .sym_link) {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(
                allocator,
                io,
                tmp.dir,
                "locked_parent/Brain",
                true,
                .auto,
                8,
                64,
            ),
        );
    }
}

test "outside-root big brain and double-indirection gemini aliases stay bounded and canonical" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "big/tasks");
    try tmp.dir.createDirPath(io, "big/brain");
    try tmp.dir.writeFile(io, .{ .sub_path = "big/tasks/session.jsonl", .data = "{}\n" });
    for (0..12) |i| {
        const nm = try std.fmt.allocPrint(allocator, "big/brain/f{d}", .{i});
        defer allocator.free(nm);
        try tmp.dir.writeFile(io, .{ .sub_path = nm, .data = "" });
    }
    var bounded = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        "big/tasks",
        true,
        .auto,
        8,
        4,
    );
    defer native.freePaths(allocator, &bounded);
    try std.testing.expectEqual(@as(usize, 1), bounded.items.len);

    try tmp.dir.createDirPath(io, "home/.gemini/antigravity-cli/brain");
    try tmp.dir.createDirPath(io, "home/.gemini/antigravity");
    try tmp.dir.symLink(io, "home/.gemini", "gem_alias", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, "home/.gemini/Antigravity")) == .directory) {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(
                allocator,
                io,
                tmp.dir,
                "gem_alias/Antigravity-Cli/brain",
                true,
                .auto,
                8,
                64,
            ),
        );
    }
}

test "resolveRootsAlloc fails on unreadable exact-case brain and skips unreadable wrong-case app" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "h1/.gemini/antigravity/brain");
    var b1 = try tmp.dir.openDir(io, "h1/.gemini/antigravity/brain", .{ .iterate = true });
    defer b1.close(io);
    try b1.setPermissions(io, .fromMode(0o000));
    defer b1.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore brain permissions: {t}", .{err});
    };
    const h1 = try tmp.dir.realPathFileAlloc(io, "h1", allocator);
    defer allocator.free(h1);
    var env1 = std.process.Environ.Map.init(allocator);
    defer env1.deinit();
    try env1.put("HOME", h1);
    try std.testing.expectError(
        error.AccessDenied,
        resolveRootsAlloc(allocator, &env1, io, tmp.dir),
    );

    try tmp.dir.createDirPath(io, "h2/.gemini/Antigravity/brain");
    try tmp.dir.createDirPath(io, "h2/.gemini/antigravity-cli/brain");
    if ((try statPathKindNoSymlink(io, tmp.dir, "h2/.gemini/antigravity")) != .directory) return;
    var a2 = try tmp.dir.openDir(io, "h2/.gemini/Antigravity", .{ .iterate = true });
    defer a2.close(io);
    try a2.setPermissions(io, .fromMode(0o000));
    defer a2.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore Antigravity permissions: {t}", .{err});
    };
    const h2 = try tmp.dir.realPathFileAlloc(io, "h2", allocator);
    defer allocator.free(h2);
    var env2 = std.process.Environ.Map.init(allocator);
    defer env2.deinit();
    try env2.put("HOME", h2);
    var roots = try resolveRootsAlloc(allocator, &env2, io, tmp.dir);
    defer roots.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), roots.brain_roots.len);
    try std.testing.expect(std.mem.endsWith(u8, roots.brain_roots[0], "/antigravity-cli/brain"));
}

test "nested custom app data dir survives excluded ancestors and symlinked prefix" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const outer = "real/.gemini/antigravity-cli/brain/e2000000-0000-4000-8000-000000000001";
    const app = outer ++ "/scratch/custom_app";
    const id = "e2000000-0000-4000-8000-000000000002";
    const log = app ++ "/brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, outer ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = outer ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.createDirPath(io, std.fs.path.dirname(log).?);
    try tmp.dir.writeFile(io, .{ .sub_path = log, .data = "{}\n" });
    try tmp.dir.symLink(io, "real", "sym_prefix", .{});

    try expectSelectedPaths(tmp.dir, app, .{ .source = .antigravity }, &.{log});
    const via_prefix = "sym_prefix/.gemini/antigravity-cli/brain/" ++
        "e2000000-0000-4000-8000-000000000001/scratch/custom_app";
    const expected_prefix_log = via_prefix ++ "/brain/" ++ id ++
        "/.system_generated/logs/transcript_full.jsonl";
    try expectSelectedPaths(tmp.dir, via_prefix, .{ .source = .antigravity }, &.{
        expected_prefix_log,
    });
    try expectSelectedPaths(tmp.dir, via_prefix, .{ .root = via_prefix }, &.{
        expected_prefix_log,
    });
    try expectSelectedPaths(tmp.dir, via_prefix, .{ .root = via_prefix ++ "/brain" }, &.{
        expected_prefix_log,
    });
    var via_cfg = try configuredMode(allocator, io, tmp.dir, via_prefix);
    defer via_cfg.deinit(allocator);
    if ((try statPathKindNoSymlink(io, tmp.dir, via_prefix ++ "/Brain")) == .directory) {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(
                allocator,
                io,
                tmp.dir,
                via_prefix ++ "/Brain",
                true,
                via_cfg,
                8,
                64,
            ),
        );
    }
}

test "symlinked structural containers keep excluded descendants confined" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "e3000000-0000-4000-8000-000000000001";
    const id2 = "e3000000-0000-4000-8000-000000000002";
    const id3 = "e3000000-0000-4000-8000-000000000003";
    const log1 = "app/brain/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl";
    const nested = "app/brain/brain/" ++ id2 ++ "/.system_generated/logs/transcript_full.jsonl";
    const scratch = "app/brain/" ++ id1 ++ "/scratch/" ++ id2 ++
        "/.system_generated/logs/transcript_full.jsonl";
    for ([_][]const u8{ log1, nested, scratch }) |p| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(p).?);
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "{}\n" });
    }
    try tmp.dir.symLink(io, "app/brain", "saved", .{});
    try tmp.dir.symLink(io, "app/brain/" ++ id1, "conv_alias", .{});
    try tmp.dir.symLink(io, id2, "app/brain/" ++ id1 ++ "/scratch/" ++ id3, .{});

    var cfg = try configuredMode(allocator, io, tmp.dir, "app");
    defer cfg.deinit(allocator);
    for ([_]PruneMode{ .auto, cfg }) |mode| {
        for ([_][]const u8{
            "saved/brain",
            "conv_alias/scratch/" ++ id2,
            "app/brain/" ++ id1 ++ "/scratch/" ++ id3 ++ "/.system_generated/logs",
        }) |excluded| {
            var got = try collectPrunedJsonlPaths(
                allocator,
                io,
                tmp.dir,
                excluded,
                true,
                mode,
                16,
                256,
            );
            defer native.freePaths(allocator, &got);
            try std.testing.expectEqual(@as(usize, 0), got.items.len);
        }
    }
}

test "verifyBrainBaseSpelling and probeDirectCandidatesAlloc reject renamed gemini alias" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "e4000000-0000-4000-8000-000000000001";
    const real_log = "home/.gemini/antigravity-cli/brain/" ++ id ++
        "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, std.fs.path.dirname(real_log).?);
    try tmp.dir.writeFile(io, .{ .sub_path = real_log, .data = "{}\n" });
    try tmp.dir.symLink(io, "home/.gemini", "gem_alias", .{});

    const wrap_log = "wrap/Antigravity-Cli/brain/" ++ id ++
        "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, std.fs.path.dirname(wrap_log).?);
    try tmp.dir.writeFile(io, .{ .sub_path = wrap_log, .data = "{}\n" });
    try verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, wrap_log);

    if ((try statPathKindNoSymlink(io, tmp.dir, "home/.gemini/Antigravity-Cli")) != .directory) {
        return;
    }
    const bad_brain = "gem_alias/Antigravity-Cli/brain";
    const bad_file = bad_brain ++ "/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl";
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        verifyCanonicalSelectedPathIfCanonical(allocator, io, tmp.dir, bad_file),
    );
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        probeDirectCandidatesAlloc(allocator, io, tmp.dir, &.{bad_brain}, id),
    );
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(allocator, io, tmp.dir, bad_brain, true, .auto, 8, 64),
    );
}

test "openExactDirChain fails closed on 0000 brain under 0111 parent and allows nested 0111" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "h1/.gemini/antigravity/brain");
    var a1 = try tmp.dir.openDir(io, "h1/.gemini/antigravity", .{ .iterate = true });
    defer a1.close(io);
    var b1 = try tmp.dir.openDir(io, "h1/.gemini/antigravity/brain", .{ .iterate = true });
    defer b1.close(io);
    try b1.setPermissions(io, .fromMode(0o000));
    defer b1.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore b1 permissions: {t}", .{err});
    };
    try a1.setPermissions(io, .fromMode(0o111));
    defer a1.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore a1 permissions: {t}", .{err});
    };
    const h1 = try tmp.dir.realPathFileAlloc(io, "h1", allocator);
    defer allocator.free(h1);
    var env1 = std.process.Environ.Map.init(allocator);
    defer env1.deinit();
    try env1.put("HOME", h1);
    try std.testing.expectError(
        error.AccessDenied,
        resolveRootsAlloc(allocator, &env1, io, tmp.dir),
    );

    const id = "e5000000-0000-4000-8000-000000000001";
    const log = "h2/.gemini/antigravity/brain/" ++ id ++
        "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, std.fs.path.dirname(log).?);
    try tmp.dir.writeFile(io, .{ .sub_path = log, .data = "{}\n" });
    var g2 = try tmp.dir.openDir(io, "h2/.gemini", .{ .iterate = true });
    defer g2.close(io);
    var a2 = try tmp.dir.openDir(io, "h2/.gemini/antigravity", .{ .iterate = true });
    defer a2.close(io);
    try a2.setPermissions(io, .fromMode(0o111));
    defer a2.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore a2 permissions: {t}", .{err});
    };
    try g2.setPermissions(io, .fromMode(0o111));
    defer g2.setPermissions(io, .fromMode(0o700)) catch |err| {
        std.debug.panic("restore g2 permissions: {t}", .{err});
    };
    const h2 = try tmp.dir.realPathFileAlloc(io, "h2", allocator);
    defer allocator.free(h2);
    var env2 = std.process.Environ.Map.init(allocator);
    defer env2.deinit();
    try env2.put("HOME", h2);
    var roots = try resolveRootsAlloc(allocator, &env2, io, tmp.dir);
    defer roots.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), roots.brain_roots.len);
    var walked = try collectPrunedJsonlPaths(
        allocator,
        io,
        std.Io.Dir.cwd(),
        roots.brain_roots[0],
        true,
        .auto,
        8,
        64,
    );
    defer native.freePaths(allocator, &walked);
    try std.testing.expectEqual(@as(usize, 1), walked.items.len);
}

test "walkCandidateRoot preserves lexical path for non-symlinked brain under symlinked ancestor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "e8000000-0000-4000-8000-000000000001";
    const log = "real/export/brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, std.fs.path.dirname(log).?);
    try tmp.dir.writeFile(io, .{ .sub_path = log, .data = "{}\n" });
    try tmp.dir.symLink(io, "real", "alias_top", .{});
    const base_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base_abs);
    const lex_brain = try std.fs.path.join(
        allocator,
        &.{ base_abs, "alias_top", "export", "brain" },
    );
    defer allocator.free(lex_brain);

    var without_ann = try collectPrunedJsonlPaths(
        allocator,
        io,
        std.Io.Dir.cwd(),
        lex_brain,
        true,
        .auto,
        8,
        64,
    );
    defer native.freePaths(allocator, &without_ann);
    try std.testing.expectEqual(@as(usize, 1), without_ann.items.len);
    try std.testing.expect(std.mem.startsWith(u8, without_ann.items[0], lex_brain));

    try tmp.dir.createDirPath(io, "real/export/annotations");
    var with_ann = try collectPrunedJsonlPaths(
        allocator,
        io,
        std.Io.Dir.cwd(),
        lex_brain,
        true,
        .auto,
        8,
        64,
    );
    defer native.freePaths(allocator, &with_ann);
    try std.testing.expectEqual(@as(usize, 1), with_ann.items.len);
    try std.testing.expectEqualStrings(without_ann.items[0], with_ann.items[0]);
}

test "bindSelectedAncestry binds failed upward parent sidecar probes into family digests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent_id = "e7000000-0000-4000-8000-000000000001";
    const worker_id = "e7000000-0000-4000-8000-000000000002";
    const worker_log = "brain/" ++ worker_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const sidecar_path = "brain/" ++ parent_id ++ "/.system_generated/subagents/" ++
        worker_id ++ ".json";
    try tmp.dir.createDirPath(io, std.fs.path.dirname(worker_log).?);
    try tmp.dir.createDirPath(io, std.fs.path.dirname(sidecar_path).?);
    const worker_row = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ parent_id ++ " content=hi\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = worker_log, .data = worker_row });
    try tmp.dir.writeFile(io, .{ .sub_path = sidecar_path, .data = "{bad" });

    var reads1 = native.DiscoveryReads{};
    var fam1 = (try familyPathsAlloc(allocator, io, tmp.dir, worker_log, &reads1, 16, 256)).?;
    defer native.freePaths(allocator, &fam1);
    try std.testing.expect(reads1.family_hashers != null);
    var d1: [32]u8 = undefined;
    var c1 = reads1.family_hashers.?.content;
    c1.final(&d1);

    try tmp.dir.writeFile(io, .{ .sub_path = sidecar_path, .data = "{worse" });
    var reads2 = native.DiscoveryReads{};
    var fam2 = (try familyPathsAlloc(allocator, io, tmp.dir, worker_log, &reads2, 16, 256)).?;
    defer native.freePaths(allocator, &fam2);
    try std.testing.expect(reads2.family_hashers != null);
    var d2: [32]u8 = undefined;
    var c2 = reads2.family_hashers.?.content;
    c2.final(&d2);
    try std.testing.expect(!std.mem.eql(u8, &d1, &d2));

    try tmp.dir.deleteFile(io, sidecar_path);
    var reads3 = native.DiscoveryReads{};
    var fam3 = (try familyPathsAlloc(allocator, io, tmp.dir, worker_log, &reads3, 16, 256)).?;
    defer native.freePaths(allocator, &fam3);
    try std.testing.expect(reads3.family_hashers != null);
    var d3: [32]u8 = undefined;
    var c3 = reads3.family_hashers.?.content;
    c3.final(&d3);
    try tmp.dir.writeFile(io, .{ .sub_path = sidecar_path, .data = "{bad" });
    const sib_row = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"no sender\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = worker_log, .data = sib_row });
    var reads4 = native.DiscoveryReads{};
    var fam4 = (try familyPathsAlloc(allocator, io, tmp.dir, worker_log, &reads4, 16, 256)).?;
    defer native.freePaths(allocator, &fam4);
    try std.testing.expect(reads4.family_hashers != null);
}

test "familyPathsAlloc reuses single-pass ancestry without doubling ancestor opens on cycles" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a_id = "e9000000-0000-4000-8000-000000000001";
    const b_id = "e9000000-0000-4000-8000-000000000002";
    const c_id = "e9000000-0000-4000-8000-000000000003";
    const specs = [_]struct { id: []const u8, sender: []const u8, child: ?[]const u8 }{
        .{ .id = a_id, .sender = b_id, .child = b_id },
        .{ .id = b_id, .sender = a_id, .child = a_id },
        .{ .id = c_id, .sender = b_id, .child = null },
    };
    for (specs) |s| {
        const log = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/logs/transcript_full.jsonl",
            .{s.id},
        );
        defer allocator.free(log);
        const row = try std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"content\":\"[Message] sender={s} content=x\"}}\n",
            .{s.sender},
        );
        defer allocator.free(row);
        try tmp.dir.createDirPath(io, std.fs.path.dirname(log).?);
        try tmp.dir.writeFile(io, .{ .sub_path = log, .data = row });
        if (s.child) |ch| {
            const sc = try std.fmt.allocPrint(
                allocator,
                "brain/{s}/.system_generated/subagents/{s}.json",
                .{ s.id, ch },
            );
            defer allocator.free(sc);
            const body = try std.fmt.allocPrint(
                allocator,
                "{{\"conversationId\":\"{s}\"}}\n",
                .{ch},
            );
            defer allocator.free(body);
            try tmp.dir.createDirPath(io, std.fs.path.dirname(sc).?);
            try tmp.dir.writeFile(io, .{ .sub_path = sc, .data = body });
        }
    }
    const bc_sc = "brain/" ++ b_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json";
    try tmp.dir.writeFile(io, .{
        .sub_path = bc_sc,
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });

    const c_log = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var probe_reads = native.DiscoveryReads{};
    var probe_id = (try discoverAntigravityIdentity(allocator, io, tmp.dir, c_log, &probe_reads)).?;
    defer probe_id.deinit(allocator);

    var fam_reads = native.DiscoveryReads{};
    var fam = (try familyPathsAlloc(allocator, io, tmp.dir, c_log, &fam_reads, 16, 256)).?;
    defer native.freePaths(allocator, &fam);
    try std.testing.expectEqual(@as(usize, 3), fam.items.len);
    try std.testing.expectEqual(probe_reads.ancestor_opened, fam_reads.ancestor_opened);
}

fn writeEmptyRow(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !void {
    try dir.createDirPath(io, std.fs.path.dirname(sub_path).?);
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = "{}\n" });
}

fn runConfinementPropertyTrial(
    allocator: std.mem.Allocator,
    io: std.Io,
    aux: []const u8,
    nested_kind: bool,
    add_ann: bool,
) !void {
    const id1 = "ea000000-0000-4000-8000-000000000001";
    const id2 = "ea000000-0000-4000-8000-000000000002";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const outer_conv = "root/.gemini/antigravity-cli/brain/" ++ id1;
    try writeEmptyRow(io, tmp.dir, outer_conv ++ "/.system_generated/logs/transcript_full.jsonl");
    const excl_log = if (nested_kind)
        try std.fmt.allocPrint(
            allocator,
            "root/.gemini/antigravity-cli/brain/brain/{s}/.system_generated/logs/" ++
                "transcript_full.jsonl",
            .{id2},
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "{s}/{s}/{s}/.system_generated/logs/transcript_full.jsonl",
            .{ outer_conv, aux, id2 },
        );
    defer allocator.free(excl_log);
    try writeEmptyRow(io, tmp.dir, excl_log);
    if (add_ann) try tmp.dir.createDirPath(io, "root/export/annotations");
    try writeEmptyRow(
        io,
        tmp.dir,
        "root/export/brain/" ++ id2 ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    try tmp.dir.symLink(io, "root", "top_link", .{});
    const target = if (nested_kind) "root/.gemini/antigravity-cli/brain" else outer_conv;
    try tmp.dir.symLink(io, target, "cont_link", .{});
    const via_alias = if (nested_kind)
        try allocator.dupe(u8, "cont_link/brain")
    else
        try std.fmt.allocPrint(allocator, "cont_link/{s}/{s}", .{ aux, id2 });
    defer allocator.free(via_alias);

    var leaked = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        via_alias,
        true,
        .auto,
        16,
        64,
    );
    defer native.freePaths(allocator, &leaked);
    try std.testing.expectEqual(@as(usize, 0), leaked.items.len);

    const base_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base_abs);
    const lex_brain = try std.fs.path.join(allocator, &.{ base_abs, "top_link/export/brain" });
    defer allocator.free(lex_brain);
    const cwd = std.Io.Dir.cwd();
    var exp = try collectPrunedJsonlPaths(allocator, io, cwd, lex_brain, true, .auto, 8, 64);
    defer native.freePaths(allocator, &exp);
    try std.testing.expectEqual(@as(usize, 1), exp.items.len);
    try std.testing.expect(std.mem.startsWith(u8, exp.items[0], lex_brain));
}

fn runConfiguredPropertyTrial(
    allocator: std.mem.Allocator,
    io: std.Io,
    aux: []const u8,
    override_aux: bool,
) !void {
    const id1 = "ea100000-0000-4000-8000-000000000001";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const app = "root/.gemini/antigravity-cli";
    try writeEmptyRow(
        io,
        tmp.dir,
        app ++ "/brain/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    try writeEmptyRow(io, tmp.dir, "ext/leak.jsonl");
    const sub = if (override_aux) aux else "secondary";
    const sub_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ app, sub });
    defer allocator.free(sub_path);
    const sub_log = try std.fmt.allocPrint(
        allocator,
        "{s}/brain/{s}/.system_generated/logs/transcript_full.jsonl",
        .{ sub_path, id1 },
    );
    defer allocator.free(sub_log);
    try writeEmptyRow(io, tmp.dir, sub_log);
    const sub_stray = try std.fmt.allocPrint(allocator, "{s}/history.jsonl", .{sub_path});
    defer allocator.free(sub_stray);
    try writeEmptyRow(io, tmp.dir, sub_stray);
    var cfg = try configuredMode(allocator, io, tmp.dir, sub_path);
    defer cfg.deinit(allocator);
    var found = try collectPrunedJsonlPaths(allocator, io, tmp.dir, sub_path, true, cfg, 16, 64);
    defer native.freePaths(allocator, &found);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    const link_aux = if (std.mem.eql(u8, aux, "tasks")) "annotations" else "tasks";
    const aux_link = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ app, link_aux });
    defer allocator.free(aux_link);
    try tmp.dir.symLink(io, "../../../ext", aux_link, .{});
    var std_cfg = try configuredMode(allocator, io, tmp.dir, app);
    defer std_cfg.deinit(allocator);
    var pruned = try collectPrunedJsonlPaths(
        allocator,
        io,
        tmp.dir,
        aux_link,
        true,
        std_cfg,
        16,
        64,
    );
    defer native.freePaths(allocator, &pruned);
    try std.testing.expectEqual(@as(usize, 0), pruned.items.len);
}

test "seeded path symlink role property generator upholds confinement laws" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var prng = std.Random.DefaultPrng.init(0x5e0a_1642);
    const rng = prng.random();
    const aux_names = [_][]const u8{ "scratch", "artifacts", "tasks" };
    const cfg_aux = [_][]const u8{ "scratch", "tasks", "annotations" };
    for (0..12) |_| {
        const aux = aux_names[rng.uintLessThan(usize, aux_names.len)];
        try runConfinementPropertyTrial(allocator, io, aux, rng.boolean(), rng.boolean());
        const caux = cfg_aux[rng.uintLessThan(usize, cfg_aux.len)];
        try runConfiguredPropertyTrial(allocator, io, caux, rng.boolean());
    }
}

test "configuredMode rescues direct-child app and brain overrides" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "eb000000-0000-4000-8000-000000000001";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, ".gemini/antigravity-cli/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, ".gemini/antigravity-cli/scratch/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, ".gemini/antigravity-cli/secondary/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, ".gemini/antigravity-cli/secondary/history.jsonl");
    try writeEmptyRow(io, tmp.dir, ".gemini/antigravity-cli/secondary/brain/stray.jsonl");
    try writeEmptyRow(io, tmp.dir, "app3/brain_store/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, "app3/brain_store/stray.jsonl");
    try tmp.dir.symLink(io, "brain_store", "app3/brain", .{});

    const cases = [_]struct { []const u8, []const u8 }{
        .{ ".gemini/antigravity-cli/scratch", ".gemini/antigravity-cli/scratch" },
        .{ ".gemini/antigravity-cli/secondary", ".gemini/antigravity-cli/secondary" },
        .{ "app3", "app3/brain_store" },
    };
    for (cases) |c| {
        var cfg = try configuredMode(a, io, tmp.dir, c[0]);
        defer cfg.deinit(a);
        var res = try collectPrunedJsonlPaths(a, io, tmp.dir, c[1], true, cfg, 16, 64);
        defer native.freePaths(a, &res);
        try std.testing.expectEqual(@as(usize, 1), res.items.len);
    }
}

test "configuredMode enforces exact-case structural edges on standard apps and symlinked brains" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "eb000000-0000-4000-8000-000000000001";
    const id2 = "eb000000-0000-4000-8000-000000000002";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, ".gemini/antigravity-cli/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, "store/brain/" ++ id2 ++ sfx);
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.symLink(io, "../store/brain", "app/brain", .{});
    try writeEmptyRow(io, tmp.dir, "store2/Brain/" ++ id2 ++ sfx);
    try tmp.dir.createDirPath(io, "app2");
    try tmp.dir.symLink(io, "../store2/Brain", "app2/brain", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, ".gemini/Antigravity-Cli")) != .directory) return;

    var std_cfg = try configuredMode(a, io, tmp.dir, ".gemini/antigravity-cli");
    defer std_cfg.deinit(a);
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(
            a,
            io,
            tmp.dir,
            ".gemini/Antigravity-Cli/brain",
            true,
            std_cfg,
            16,
            64,
        ),
    );
    var app_cfg = try configuredMode(a, io, tmp.dir, "app");
    defer app_cfg.deinit(a);
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(a, io, tmp.dir, "store/Brain", true, app_cfg, 16, 64),
    );
    var app2_cfg = try configuredMode(a, io, tmp.dir, "app2");
    defer app2_cfg.deinit(a);
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(a, io, tmp.dir, "store2/brain", true, app2_cfg, 16, 64),
    );
    var ok2 = try collectPrunedJsonlPaths(a, io, tmp.dir, "store2/Brain", true, app2_cfg, 16, 64);
    defer native.freePaths(a, &ok2);
    try std.testing.expectEqual(@as(usize, 1), ok2.items.len);
}

test "resolveSymlinkRole enforces exact case on structural symlinks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "ec000000-0000-4000-8000-000000000001";
    const id2 = "ec000000-0000-4000-8000-000000000002";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, "dotfiles/.gemini/antigravity/brain/" ++ id1 ++ sfx);
    try tmp.dir.symLink(io, "dotfiles/.gemini", ".gemini", .{});
    try writeEmptyRow(io, tmp.dir, "store/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, "store/brain/" ++ id1 ++ "/scratch/" ++ id2 ++ sfx);
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.symLink(io, "../store/brain", "app/brain", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, ".Gemini")) != .sym_link) return;

    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(a, io, tmp.dir, ".Gemini/antigravity/brain", true, .auto, 16, 64),
    );
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        collectPrunedJsonlPaths(
            a,
            io,
            tmp.dir,
            "app/Brain/" ++ id1 ++ "/scratch",
            true,
            .auto,
            16,
            64,
        ),
    );
}

test "auxiliary pruning blocks case-folded outward symlinks while keeping capitalized dirs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "ec000000-0000-4000-8000-000000000001";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, "dotfiles/.gemini/antigravity/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, "ext/leak.jsonl");
    try tmp.dir.symLink(io, "../../../ext", "dotfiles/.gemini/antigravity/annotations", .{});
    try writeEmptyRow(io, tmp.dir, "app2/brain/" ++ id1 ++ sfx);
    try tmp.dir.symLink(io, "../ext", "app2/tasks", .{});
    try writeEmptyRow(io, tmp.dir, "app3/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, "app3/Annotations/notes.jsonl");

    var keep_cap = try collectPrunedJsonlPaths(
        a,
        io,
        tmp.dir,
        "app3/Annotations",
        true,
        .auto,
        16,
        64,
    );
    defer native.freePaths(a, &keep_cap);
    try std.testing.expectEqual(@as(usize, 1), keep_cap.items.len);
    if ((try statPathKindNoSymlink(io, tmp.dir, "app2/Tasks")) != .sym_link) return;

    var ann = try collectPrunedJsonlPaths(
        a,
        io,
        tmp.dir,
        "dotfiles/.gemini/antigravity/Annotations",
        true,
        .auto,
        16,
        64,
    );
    defer native.freePaths(a, &ann);
    try std.testing.expectEqual(@as(usize, 0), ann.items.len);
    var tsk = try collectPrunedJsonlPaths(a, io, tmp.dir, "app2/Tasks", true, .auto, 16, 64);
    defer native.freePaths(a, &tsk);
    try std.testing.expectEqual(@as(usize, 0), tsk.items.len);
}

test "symlinked brain probes honor antigravity mode and entry_visit_max" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "ed000000-0000-4000-8000-000000000001";
    try writeEmptyRow(io, tmp.dir, "store/" ++ id1 ++ ".jsonl");
    try writeEmptyRow(io, tmp.dir, "app/history.jsonl");
    try tmp.dir.symLink(io, "../store", "app/brain", .{});

    var agy = try collectPrunedJsonlPaths(a, io, tmp.dir, "app", true, .antigravity, 16, 64);
    defer native.freePaths(a, &agy);
    try std.testing.expectEqual(@as(usize, 1), agy.items.len);
    try std.testing.expect(std.mem.endsWith(u8, agy.items[0], id1 ++ ".jsonl"));

    try tmp.dir.createDirPath(io, "many");
    for (0..20) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "many/f{d}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    try tmp.dir.createDirPath(io, "app_many");
    try tmp.dir.symLink(io, "../many", "app_many/brain", .{});
    try std.testing.expectError(
        error.SessionTraversalBoundExceeded,
        collectPrunedJsonlPaths(a, io, tmp.dir, "app_many", true, .auto, 16, 8),
    );
}

test "matchesWalkPath handles root slash and trailing separators" {
    try std.testing.expect(matchesWalkPath("/app", "/", "app"));
    try std.testing.expect(matchesWalkPath("/app/brain", "/", "app/brain"));
    try std.testing.expect(matchesWalkPath("/app/brain", "/app/", "brain"));
    try std.testing.expect(matchesWalkPath("/app", "/app/", ""));
    try std.testing.expect(!matchesWalkPath("/appx", "/", "app"));
}

test "probeSelectedFormat propagates canceled read errors" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = "{}\n" });
    const CancelRead = struct {
        fn readPositional(
            _: ?*anyopaque,
            _: std.Io.File,
            _: []const []u8,
            _: u64,
        ) std.Io.File.ReadPositionalError!usize {
            return error.Canceled;
        }
    };
    var vt = io.vtable.*;
    vt.fileReadPositional = CancelRead.readPositional;
    const cancel_io: std.Io = .{ .userdata = io.userdata, .vtable = &vt };
    try std.testing.expectError(
        error.Canceled,
        probeSelectedPrefixAlloc(a, cancel_io, tmp.dir, "s.jsonl"),
    );
}

test "leaf structural symlinks enforce exact case in auto mode" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "ef000000-0000-4000-8000-000000000001";
    const conv = "dotfiles/.gemini/antigravity/brain/" ++ id1;
    try writeEmptyRow(io, tmp.dir, conv ++ "/.system_generated/logs/transcript_full.jsonl");
    try writeEmptyRow(io, tmp.dir, "dotfiles/.gemini/antigravity-cli/brain/" ++ id1 ++ ".jsonl");
    try tmp.dir.createDirPath(io, "export");
    try tmp.dir.symLink(io, "../dotfiles/.gemini/antigravity", "export/antigravity", .{});
    try tmp.dir.symLink(io, "../dotfiles/.gemini/antigravity-cli/brain", "export/brain", .{});
    try tmp.dir.symLink(io, "../" ++ conv ++ "/.system_generated", "export/.system_generated", .{});
    try tmp.dir.symLink(io, "../" ++ conv ++ "/.system_generated/logs", "export/logs", .{});
    if ((try statPathKindNoSymlink(io, tmp.dir, "export/Antigravity")) != .sym_link) return;
    for ([_][]const u8{
        "export/Antigravity",
        "export/Brain",
        "export/.System_Generated",
        "export/Logs",
    }) |wrong| {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(a, io, tmp.dir, wrong, true, .auto, 16, 64),
        );
    }
}

test "exiting app_root to unrestricted re-enters role and confinement checks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "f1000000-0000-4000-8000-000000000001";
    const id2 = "f1000000-0000-4000-8000-000000000002";
    const app = ".gemini/antigravity";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, app ++ "/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, app ++ "/brain/brain/" ++ id2 ++ sfx);
    try tmp.dir.symLink(io, "brain", app ++ "/saved", .{});
    try writeEmptyRow(io, tmp.dir, app ++ "/profiles/brain/" ++ id2 ++ sfx);
    try writeEmptyRow(io, tmp.dir, app ++ "/profiles/annotations/noise.jsonl");
    try tmp.dir.symLink(io, app ++ "/profiles/annotations", "ann_alias", .{});
    try writeEmptyRow(io, tmp.dir, app ++ "/" ++ id2 ++ sfx);
    try writeEmptyRow(io, tmp.dir, app ++ "/" ++ id2 ++ "/scratch/noise.jsonl");
    try writeEmptyRow(io, tmp.dir, app ++ "/.gemini/antigravity/brain/" ++ id2 ++ sfx);

    for ([_][]const u8{
        app ++ "/saved/brain",
        app ++ "/profiles/annotations",
        "ann_alias",
    }) |excluded| {
        var res = try collectPrunedJsonlPaths(a, io, tmp.dir, excluded, true, .auto, 16, 64);
        defer native.freePaths(a, &res);
        try std.testing.expectEqual(@as(usize, 0), res.items.len);
    }
    var conv = try collectPrunedJsonlPaths(a, io, tmp.dir, app ++ "/" ++ id2, true, .auto, 16, 64);
    defer native.freePaths(a, &conv);
    try std.testing.expectEqual(@as(usize, 1), conv.items.len);
    if ((try statPathKindNoSymlink(io, tmp.dir, app ++ "/.Gemini")) == .directory) {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(
                a,
                io,
                tmp.dir,
                app ++ "/.Gemini/antigravity/brain",
                true,
                .auto,
                16,
                64,
            ),
        );
    }
}

test "symlinked unreadable structural roots preserve confinement and fail closed" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "f2000000-0000-4000-8000-000000000001";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, "locked_app/brain/" ++ id1 ++ sfx);
    try writeEmptyRow(io, tmp.dir, ".gemini/tmp/stray.jsonl");
    try tmp.dir.symLink(io, "../locked_app", ".gemini/antigravity", .{});
    var locked_app = try tmp.dir.openDir(io, "locked_app", .{ .iterate = true });
    defer {
        locked_app.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore locked_app: {t}", .{err});
        };
        locked_app.close(io);
    }
    try locked_app.setPermissions(io, .fromMode(0o000));
    if (tmp.dir.openDir(io, "locked_app", .{ .iterate = true })) |opened| {
        opened.close(io);
        return;
    } else |_| {}
    for ([_]u16{ 0o000, 0o111 }) |mode| {
        try locked_app.setPermissions(io, .fromMode(mode));
        try std.testing.expectError(
            error.AccessDenied,
            collectPrunedJsonlPaths(a, io, tmp.dir, ".gemini", true, .auto, 16, 64),
        );
    }
    if ((try statPathKindNoSymlink(io, tmp.dir, ".Gemini")) == .directory) {
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            collectPrunedJsonlPaths(a, io, tmp.dir, ".Gemini", true, .auto, 16, 64),
        );
    }
    try writeEmptyRow(io, tmp.dir, "app_locked/" ++ id1 ++ ".jsonl");
    try tmp.dir.symLink(io, "../locked_app", "app_locked/brain", .{});
    try locked_app.setPermissions(io, .fromMode(0o000));
    try std.testing.expectError(
        error.AccessDenied,
        collectPrunedJsonlPaths(a, io, tmp.dir, "app_locked", true, .antigravity, 16, 64),
    );
}

test "structural symlink loops and mode 0444 subagents fail closed" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "f2000000-0000-4000-8000-000000000001";
    const id2 = "f2000000-0000-4000-8000-000000000002";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, "loop_gem/.gemini/antigravity");
    try tmp.dir.symLink(io, "brain", "loop_gem/.gemini/antigravity/brain", .{});
    try std.testing.expectError(
        error.SymLinkLoop,
        collectPrunedJsonlPaths(a, io, tmp.dir, "loop_gem/.gemini", true, .auto, 16, 64),
    );
    try std.testing.expectError(
        error.SymLinkLoop,
        collectPrunedJsonlPaths(
            a,
            io,
            tmp.dir,
            "loop_gem/.gemini/antigravity",
            true,
            .auto,
            16,
            64,
        ),
    );
    const agy_row = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n";
    try tmp.dir.createDirPath(io, "fam/brain/" ++ id1 ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "fam/brain/" ++ id1 ++ sfx, .data = agy_row });
    try tmp.dir.createDirPath(io, "fam/brain/" ++ id2 ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "fam/brain/" ++ id2 ++ sfx, .data = agy_row });
    try tmp.dir.createDirPath(io, "fam/brain/" ++ id1 ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "fam/brain/" ++ id1 ++ "/.system_generated/subagents/" ++ id2 ++ ".json",
        .data = "{\"conversationId\":\"" ++ id2 ++ "\"}\n",
    });
    var sub = try tmp.dir.openDir(
        io,
        "fam/brain/" ++ id1 ++ "/.system_generated/subagents",
        .{ .iterate = true },
    );
    defer {
        sub.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore subagents: {t}", .{err});
        };
        sub.close(io);
    }
    try sub.setPermissions(io, .fromMode(0o444));
    const sub_path = "fam/brain/" ++ id1 ++ "/.system_generated/subagents";
    if (discovery_mod.openSearchDir(io, tmp.dir, sub_path, false)) |opened| {
        opened.close(io);
        return;
    } else |_| {}
    var reads = native.DiscoveryReads{};
    try std.testing.expectError(
        error.AccessDenied,
        familyPathsAlloc(a, io, tmp.dir, "fam/brain/" ++ id1 ++ sfx, &reads, 16, 64),
    );
}

test "structural case enforcement agrees on symlinked standard apps and non-gemini wrappers" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "f3000000-0000-4000-8000-000000000001";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, "dotfiles/.gemini/antigravity/brain/" ++ id ++ sfx);
    try tmp.dir.createDirPath(io, "export");
    try tmp.dir.symLink(io, "../dotfiles/.gemini/antigravity", "export/antigravity", .{});
    try writeEmptyRow(io, tmp.dir, "wrap/antigravity/brain/" ++ id ++ sfx);
    if ((try statPathKindNoSymlink(io, tmp.dir, "export/Antigravity")) != .sym_link) return;
    const bad_brain = "export/Antigravity/brain";
    const bad_file = bad_brain ++ "/" ++ id ++ sfx;
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        verifyCanonicalSelectedPathIfCanonical(a, io, tmp.dir, bad_file),
    );
    try std.testing.expectError(
        error.SessionPathNonCanonical,
        probeDirectCandidatesAlloc(a, io, tmp.dir, &.{bad_brain}, id),
    );
    const mode = try configuredMode(a, io, tmp.dir, "wrap/antigravity");
    defer mode.deinit(a);
    var wrapped = try collectPrunedJsonlPaths(
        a,
        io,
        tmp.dir,
        "wrap/Antigravity/brain",
        true,
        mode,
        16,
        64,
    );
    defer native.freePaths(a, &wrapped);
    try std.testing.expectEqual(@as(usize, 1), wrapped.items.len);
}

test "speculative brain probe treats mode 0444 outside-root target as unreadable" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "codex/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "codex/session.jsonl", .data = "{}\n" });
    try tmp.dir.createDirPath(io, "locked_444");
    for (0..20) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "locked_444/file-{d}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    var locked = try tmp.dir.openDir(io, "locked_444", .{ .iterate = true });
    defer {
        locked.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore locked_444: {t}", .{err});
        };
        locked.close(io);
    }
    try locked.setPermissions(io, .fromMode(0o444));
    if (discovery_mod.openSearchDir(io, tmp.dir, "locked_444", false)) |opened| {
        opened.close(io);
        return;
    } else |_| {}
    try tmp.dir.symLink(io, "../../locked_444", "codex/sub/brain", .{});
    var got = try collectPrunedJsonlPaths(a, io, tmp.dir, "codex", true, .auto, 16, 16);
    defer native.freePaths(a, &got);
    try std.testing.expectEqual(@as(usize, 1), got.items.len);
    try std.testing.expectEqualStrings("codex/session.jsonl", got.items[0]);
}

test "UUID-named symlink alias to brain root is admitted consistently" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "f4000000-0000-4000-8000-000000000001";
    const id2 = "f4000000-0000-4000-8000-000000000002";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, "app/brain/" ++ id1 ++ sfx);
    try tmp.dir.createDirPath(io, "exports");
    try tmp.dir.symLink(io, "../app/brain", "exports/" ++ id2, .{});
    var got = try collectPrunedJsonlPaths(a, io, tmp.dir, "exports/" ++ id2, true, .auto, 16, 64);
    defer native.freePaths(a, &got);
    try std.testing.expectEqual(@as(usize, 1), got.items.len);
}

test "matchesStandardAppDir keeps canonicalized roots invariant without exact .gemini" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real_home");
    try tmp.dir.symLink(io, "real_home", "link_home", .{});
    const abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs);
    const link_home = try std.fs.path.join(a, &.{ abs, "link_home" });
    defer a.free(link_home);
    const expected_display = try std.fs.path.join(a, &.{ link_home, ".gemini" });
    defer a.free(expected_display);

    var env_unset = std.process.Environ.Map.init(a);
    defer env_unset.deinit();
    try env_unset.put("HOME", link_home);
    var unset_roots = try resolveRootsAlloc(a, &env_unset, io, tmp.dir);
    defer unset_roots.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), unset_roots.brain_roots.len);
    try std.testing.expectEqualStrings(expected_display, unset_roots.display_root);

    for ([_][]const u8{ "antigravity-cli", "antigravity" }) |app_name| {
        const real_app = try std.fs.path.join(a, &.{ abs, "real_home", ".gemini", app_name });
        defer a.free(real_app);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("HOME", link_home);
        try env.put("ANTIGRAVITY_APP_DATA_DIR", real_app);
        var roots = try resolveRootsAlloc(a, &env, io, tmp.dir);
        defer roots.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), roots.brain_roots.len);
        try std.testing.expectEqualStrings(expected_display, roots.display_root);
    }

    const bad_name = "bad_\xff_home";
    if (tmp.dir.symLink(io, "real_home", bad_name, .{})) |_| {
        const bad_home = try std.fs.path.join(a, &.{ abs, bad_name });
        defer a.free(bad_home);
        const real_app = try std.fs.path.join(
            a,
            &.{ abs, "real_home", ".gemini", "antigravity-cli" },
        );
        defer a.free(real_app);
        var bad_env = std.process.Environ.Map.init(a);
        defer bad_env.deinit();
        try bad_env.put("HOME", bad_home);
        try bad_env.put("ANTIGRAVITY_APP_DATA_DIR", real_app);
        try std.testing.expectError(
            error.ObservationSelectionNotUtf8,
            validateDefaultRootsUtf8(a, &bad_env, io, tmp.dir),
        );
    } else |_| {}

    const id = "f5000000-0000-4000-8000-000000000001";
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeEmptyRow(io, tmp.dir, "real_home/.Gemini/antigravity/brain/" ++ id ++ sfx);
    if ((try statPathKindNoSymlink(io, tmp.dir, "real_home/.gemini")) == .directory) {
        const real_app = try std.fs.path.join(a, &.{ abs, "real_home", ".gemini", "antigravity" });
        defer a.free(real_app);
        var env_ci = std.process.Environ.Map.init(a);
        defer env_ci.deinit();
        try env_ci.put("HOME", link_home);
        try env_ci.put("ANTIGRAVITY_APP_DATA_DIR", real_app);
        var roots = try resolveRootsAlloc(a, &env_ci, io, tmp.dir);
        defer roots.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), roots.brain_roots.len);
        try std.testing.expectEqualStrings(expected_display, roots.display_root);
    }
}

fn assertWalkCapParity(
    a: std.mem.Allocator,
    par_io: std.Io,
    seq_io: std.Io,
    dir: std.Io.Dir,
    cand_cap: usize,
) !void {
    var par_paths: std.ArrayList([]u8) = .empty;
    defer native.freePaths(a, &par_paths);
    var par_vis: usize = 0;
    const par_res = collectPrunedJsonlPathsInto(
        a,
        par_io,
        dir,
        "root",
        true,
        .none,
        cand_cap,
        1000,
        &par_vis,
        &par_paths,
    );
    var seq_paths: std.ArrayList([]u8) = .empty;
    defer native.freePaths(a, &seq_paths);
    var seq_vis: usize = 0;
    const seq_res = collectPrunedJsonlPathsInto(
        a,
        seq_io,
        dir,
        "root",
        true,
        .none,
        cand_cap,
        1000,
        &seq_vis,
        &seq_paths,
    );
    if (seq_res) |_| {
        try par_res;
        try std.testing.expectEqual(seq_vis, par_vis);
        try std.testing.expectEqual(seq_paths.items.len, par_paths.items.len);
    } else |seq_err| {
        try std.testing.expectError(seq_err, par_res);
    }
}

test "parallel directory walk matches sequential error precedence across candidate bounds" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try writeEmptyRow(io, tmp.dir, "root/z1.jsonl");
    try writeEmptyRow(io, tmp.dir, "root/z2.jsonl");
    try writeEmptyRow(io, tmp.dir, "root/z3.jsonl");
    var locked_dirs: [6]std.Io.Dir = undefined;
    var locked_count: usize = 0;
    defer {
        for (locked_dirs[0..locked_count]) |*d| {
            d.setPermissions(io, .fromMode(0o755)) catch |err| {
                std.debug.panic("restore permissions: {t}", .{err});
            };
            d.close(io);
        }
    }
    const names = [_][]const u8{ "a0", "a1", "a2", "a3", "a4", "a5" };
    for (names) |d| {
        const sub = try std.fmt.allocPrint(a, "root/{s}", .{d});
        defer a.free(sub);
        try tmp.dir.createDirPath(io, sub);
        locked_dirs[locked_count] = try tmp.dir.openDir(io, sub, .{ .iterate = true });
        try locked_dirs[locked_count].setPermissions(io, .fromMode(0o000));
        locked_count += 1;
    }
    const SeqIo = struct {
        fn open(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            sub_path: []const u8,
            flags: std.Io.Dir.OpenFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            return std.testing.io.vtable.dirOpenFile(ud, dir, sub_path, flags);
        }
    };
    var seq_vtable = io.vtable.*;
    seq_vtable.dirOpenFile = SeqIo.open;
    const seq_io = std.Io{ .userdata = io.userdata, .vtable = &seq_vtable };
    for ([_]usize{ 1, 2, 100 }) |cand_cap| {
        try assertWalkCapParity(a, io, seq_io, tmp.dir, cand_cap);
    }
}

test "collectRootChildrenForParallel cleans up duped child names on every OOM point" {
    const base_alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/a");
    try tmp.dir.createDirPath(io, "root/b");
    try tmp.dir.createDirPath(io, "root/c");
    try tmp.dir.createDirPath(io, "root/d");
    var root_dir = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root_dir.close(io);
    const opened = OpenedWalkRoot{
        .dir = root_dir,
        .role = .unrestricted,
        .path = "root",
        .lookup = "root",
    };
    var saw_oom = false;
    for (0..64) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
        const a = failing.allocator();
        var root_frame = WalkFrame{
            .dir = opened.dir,
            .iter = opened.dir.iterate(),
            .rel_dir = "",
            .owns_dir = false,
            .role = opened.role,
        };
        var visited: usize = 0;
        var paths: std.ArrayList([]u8) = .empty;
        defer native.freePaths(a, &paths);
        var children: std.ArrayList(TopWalkChild) = .empty;
        defer {
            for (children.items) |child| a.free(child.name);
            children.deinit(a);
        }
        const res = collectRootChildrenForParallel(
            a,
            io,
            opened,
            &root_frame,
            100,
            100,
            &visited,
            &paths,
            &children,
        );
        if (res) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}
