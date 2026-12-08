const std = @import("std");
const trace_core = @import("trace_core");
const native = @import("native.zig");
const trace_adapter = @import("trace_adapter.zig");

const PathIdentity = trace_core.antigravity_parser.PathIdentity;
const isUuid = trace_core.claude_parser.isUuid;

const system_generated_pruned = [_][]const u8{
    "chunks",
    "steps",
    "messages",
    "tasks",
    "subagents",
};

const app_root_pruned = [_][]const u8{
    "conversations",
    "annotations",
};

const variant_names = [_][]const u8{
    "transcript_full.jsonl",
    "transcript_full.jsonl.zst",
    "transcript.jsonl",
    "transcript.jsonl.zst",
};

const family_depth_max: usize = 64;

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

fn dirExists(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    var opened = (if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openDirAbsolute(io, path, .{})
    else
        dir.openDir(io, path, .{})) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    opened.close(io);
    return true;
}

fn singleBrainRoots(allocator: std.mem.Allocator, brain: []const u8) !Roots {
    const display = try allocator.dupe(u8, brain);
    errdefer allocator.free(display);
    const list = try allocator.alloc([]u8, 1);
    errdefer allocator.free(list);
    list[0] = try allocator.dupe(u8, brain);
    return .{ .display_root = display, .brain_roots = list };
}

pub fn resolveRootsAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) !Roots {
    const home_raw = envValue(environment, "HOME");
    const home_abs = if (home_raw) |h|
        try native.absolutePathAlloc(allocator, environment, h, io, dir)
    else
        null;
    defer if (home_abs) |h| allocator.free(h);
    const cli_brain = if (home_abs) |h|
        try std.fs.path.join(allocator, &.{ h, ".gemini", "antigravity-cli", "brain" })
    else
        null;
    defer if (cli_brain) |p| allocator.free(p);
    const app_brain = if (home_abs) |h|
        try std.fs.path.join(allocator, &.{ h, ".gemini", "antigravity", "brain" })
    else
        null;
    defer if (app_brain) |p| allocator.free(p);

    if (envValue(environment, "ANTIGRAVITY_APP_DATA_DIR")) |raw_dir| {
        const base = try native.absolutePathAlloc(allocator, environment, raw_dir, io, dir);
        defer allocator.free(base);
        const custom_brain = try std.fs.path.join(allocator, &.{ base, "brain" });
        defer allocator.free(custom_brain);
        const is_std_cli = cli_brain != null and std.mem.eql(u8, custom_brain, cli_brain.?);
        const is_std_app = app_brain != null and std.mem.eql(u8, custom_brain, app_brain.?);
        if (!is_std_cli and !is_std_app) {
            if (!try dirExists(io, dir, custom_brain)) return error.SessionRootUnavailable;
            return singleBrainRoots(allocator, custom_brain);
        }
    }
    const home = home_abs orelse return error.EnvironmentVariableNotFound;
    const cli_ok = try dirExists(io, dir, cli_brain.?);
    const app_ok = try dirExists(io, dir, app_brain.?);
    if (!cli_ok and !app_ok) return error.SessionRootUnavailable;
    if (cli_ok and !app_ok) return singleBrainRoots(allocator, cli_brain.?);
    if (app_ok and !cli_ok) return singleBrainRoots(allocator, app_brain.?);
    const display = try std.fs.path.join(allocator, &.{ home, ".gemini" });
    errdefer allocator.free(display);
    const list = try allocator.alloc([]u8, 2);
    errdefer allocator.free(list);
    list[0] = try allocator.dupe(u8, app_brain.?);
    errdefer allocator.free(list[0]);
    list[1] = try allocator.dupe(u8, cli_brain.?);
    return .{ .display_root = display, .brain_roots = list };
}

pub fn probeDirectSessionAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_roots: []const []const u8,
    wanted: []const u8,
) !?[]u8 {
    if (!isUuid(wanted)) return null;
    var found: ?[]u8 = null;
    errdefer if (found) |p| allocator.free(p);
    for (brain_roots) |brain| {
        const candidate = (try resolveCanonicalLogInBrain(allocator, io, dir, brain, wanted)) orelse
            continue;
        if (found != null) {
            allocator.free(candidate);
            return error.AmbiguousSessionTarget;
        }
        found = candidate;
    }
    return found;
}

fn resolveCanonicalLogInBrain(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain: []const u8,
    conv_id: []const u8,
) !?[]u8 {
    for (variant_names) |name| {
        const path = try std.fs.path.join(
            allocator,
            &.{ brain, conv_id, ".system_generated", "logs", name },
        );
        errdefer allocator.free(path);
        const stat = (if (std.fs.path.isAbsolute(path))
            std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })
        else
            dir.statFile(io, path, .{ .follow_symlinks = false })) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                allocator.free(path);
                continue;
            },
            else => return err,
        };
        if (stat.kind == .file) return path;
        allocator.free(path);
    }
    return null;
}

fn nameInList(name: []const u8, list: []const []const u8) bool {
    for (list) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn hasPathComponent(path: []const u8, needle: []const u8) bool {
    var iter = std.mem.tokenizeAny(u8, path, "/\\");
    while (iter.next()) |component| {
        if (std.mem.eql(u8, component, needle)) return true;
    }
    return false;
}

pub fn shouldPruneDirectory(
    name: []const u8,
    root: []const u8,
    rel_parent: []const u8,
    agy_root: bool,
    has_brain: bool,
) bool {
    if (nameInList(name, &system_generated_pruned)) {
        return agy_root or
            hasPathComponent(rel_parent, ".system_generated") or
            hasPathComponent(root, ".system_generated");
    }
    if (std.mem.eql(u8, name, "scratch")) {
        const parent_base = if (rel_parent.len > 0)
            std.fs.path.basename(rel_parent)
        else
            std.fs.path.basename(root);
        return agy_root or isUuid(parent_base);
    }
    if (nameInList(name, &app_root_pruned)) {
        return agy_root or (rel_parent.len == 0 and has_brain);
    }
    return false;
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
    agy_root: bool,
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
        agy_root,
        candidate_max,
        entry_visit_max,
        &visited,
        &paths,
    );
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    try dedupTranscriptVariants(allocator, &paths);
    return paths;
}

pub fn collectPrunedJsonlPathsInto(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    require_existing: bool,
    agy_root: bool,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    paths: *std.ArrayList([]u8),
) !void {
    var root_dir = dir.openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            if (require_existing) return error.SessionRootUnavailable;
            return;
        },
        else => return err,
    };
    defer root_dir.close(io);
    const has_brain = try dirExists(io, root_dir, "brain");
    var stack: std.ArrayList([]u8) = .empty;
    defer {
        for (stack.items) |item| allocator.free(item);
        stack.deinit(allocator);
    }
    try stack.append(allocator, try allocator.dupe(u8, ""));
    while (stack.pop()) |rel_dir| {
        defer allocator.free(rel_dir);
        try visitDirectory(
            allocator,
            io,
            root_dir,
            root,
            rel_dir,
            agy_root,
            has_brain,
            candidate_max,
            entry_visit_max,
            visited,
            &stack,
            paths,
        );
    }
}

fn visitDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    root: []const u8,
    rel_dir: []const u8,
    agy_root: bool,
    has_brain: bool,
    candidate_max: usize,
    entry_visit_max: usize,
    visited: *usize,
    stack: *std.ArrayList([]u8),
    paths: *std.ArrayList([]u8),
) !void {
    var opened = if (rel_dir.len == 0)
        null
    else
        root_dir.openDir(io, rel_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };
    defer if (opened) |*d| d.close(io);
    const handle = if (opened) |d| d else root_dir;
    var iter = handle.iterate();
    while (try iter.next(io)) |entry| {
        visited.* += 1;
        if (visited.* > entry_visit_max) return error.SessionTraversalBoundExceeded;
        if (entry.kind == .directory) {
            if (shouldPruneDirectory(entry.name, root, rel_dir, agy_root, has_brain)) continue;
            const child = if (rel_dir.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ rel_dir, entry.name });
            errdefer allocator.free(child);
            try stack.append(allocator, child);
            continue;
        }
        if (entry.kind != .file or !isSessionSourcePath(entry.name)) continue;
        if (std.mem.eql(u8, entry.name, ".seq-index.jsonl")) continue;
        if (rel_dir.len == 0 and (agy_root or has_brain) and
            std.mem.eql(u8, entry.name, "history.jsonl")) continue;
        if (paths.items.len == candidate_max) return error.SessionCandidateBoundExceeded;
        const full = if (rel_dir.len == 0)
            try std.fs.path.join(allocator, &.{ root, entry.name })
        else
            try std.fs.path.join(allocator, &.{ root, rel_dir, entry.name });
        errdefer allocator.free(full);
        try paths.append(allocator, full);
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
    var write_idx: usize = 0;
    for (paths.items) |path| {
        const pid = PathIdentity.read(path);
        var keep = true;
        if (pid.canonical_layout) {
            if (variantPriority(path)) |prio| {
                if (std.fs.path.dirname(path)) |log_dir| {
                    if (best_by_dir.get(log_dir)) |best| {
                        keep = prio == best;
                    }
                }
            }
        }
        if (keep) {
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
    return probeAntigravityIdentity(allocator, io, dir, path, reads) catch |err| switch (err) {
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
) !?trace_adapter.SessionIdentity {
    if (!PathIdentity.read(path).canonical_layout) return null;
    var failure_bytes: ?usize = null;
    const options = trace_adapter.Options{ .discovery_failure_bytes = &failure_bytes };
    const discovered =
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

pub fn familyPathsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
    discovery: *native.DiscoveryReads,
    candidate_max: usize,
) !?std.ArrayList([]u8) {
    const pid = PathIdentity.read(selected);
    if (!pid.canonical_layout) return null;
    const brain_base = pid.brain_base orelse return null;
    const selected_id = pid.conversation_id orelse return null;
    var identity = (try discoverAntigravityIdentity(
        allocator,
        io,
        dir,
        selected,
        discovery,
    )) orelse return null;
    defer identity.deinit(allocator);
    const start_id = if (identity.root_session_id) |root|
        if (isUuid(root)) root else selected_id
    else
        selected_id;
    var paths = try collectFamilyBfs(
        allocator,
        io,
        dir,
        brain_base,
        start_id,
        selected_id,
        selected,
        candidate_max,
    );
    errdefer native.freePaths(allocator, &paths);
    var has_selected = false;
    for (paths.items) |p| {
        if (std.mem.eql(u8, p, selected)) {
            has_selected = true;
            break;
        }
    }
    if (!has_selected) {
        if (paths.items.len == candidate_max) return error.SessionCandidateBoundExceeded;
        try paths.append(allocator, try allocator.dupe(u8, selected));
        std.mem.sort([]u8, paths.items, {}, lessThanPath);
    }
    return paths;
}

fn collectFamilyBfs(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_base: []const u8,
    start_id: []const u8,
    selected_id: []const u8,
    selected: []const u8,
    candidate_max: usize,
) !std.ArrayList([]u8) {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer native.freePaths(allocator, &paths);
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = visited.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        visited.deinit(allocator);
    }
    var queue: std.ArrayList(QueueNode) = .empty;
    defer {
        for (queue.items) |item| allocator.free(item.id);
        queue.deinit(allocator);
    }
    try enqueueFamilyId(allocator, &visited, &queue, start_id, 0, candidate_max);
    var head: usize = 0;
    while (head < queue.items.len) {
        const cur = queue.items[head];
        head += 1;
        if (std.mem.eql(u8, cur.id, selected_id)) {
            if (paths.items.len == candidate_max) return error.SessionCandidateBoundExceeded;
            try paths.append(allocator, try allocator.dupe(u8, selected));
        } else if (try resolveCanonicalLogInBrain(allocator, io, dir, brain_base, cur.id)) |p| {
            errdefer allocator.free(p);
            if (paths.items.len == candidate_max) return error.SessionCandidateBoundExceeded;
            try paths.append(allocator, p);
        }
        if (cur.depth >= family_depth_max) continue;
        try enqueueSubagentChildren(
            allocator,
            io,
            dir,
            brain_base,
            cur,
            &visited,
            &queue,
            candidate_max,
        );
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
    if (visited.contains(id)) return;
    if (visited.count() >= candidate_max *| 4) return error.SessionCandidateBoundExceeded;
    const key = try allocator.dupe(u8, id);
    errdefer allocator.free(key);
    try visited.put(allocator, key, {});
    const qid = try allocator.dupe(u8, id);
    errdefer allocator.free(qid);
    try queue.append(allocator, .{ .id = qid, .depth = depth });
}

fn enqueueSubagentChildren(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_base: []const u8,
    cur: QueueNode,
    visited: *std.StringHashMapUnmanaged(void),
    queue: *std.ArrayList(QueueNode),
    candidate_max: usize,
) !void {
    const sub_dir = try std.fs.path.join(
        allocator,
        &.{ brain_base, cur.id, ".system_generated", "subagents" },
    );
    defer allocator.free(sub_dir);
    var opened = (if (std.fs.path.isAbsolute(sub_dir))
        std.Io.Dir.openDirAbsolute(io, sub_dir, .{ .iterate = true })
    else
        dir.openDir(io, sub_dir, .{ .iterate = true })) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer opened.close(io);
    var iter = opened.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const stem = entry.name[0 .. entry.name.len - ".json".len];
        if (!isUuid(stem)) continue;
        try enqueueFamilyId(allocator, visited, queue, stem, cur.depth + 1, candidate_max);
    }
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
