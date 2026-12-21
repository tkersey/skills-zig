const std = @import("std");

pub const max_ancestor_depth: usize = 64;
pub const max_worktrees: usize = 512;
pub const max_git_meta_file_bytes: usize = 256 * 1024;
pub const max_gitdir_file_bytes: usize = 4096;

const OriginCache = struct {
    const slots_max = 128;
    const scratch_bytes_max = 2 * max_git_meta_file_bytes + 16 * max_gitdir_file_bytes;
    const Entry = struct {
        path: [std.Io.Dir.max_path_bytes]u8,
        len: usize,
        matches: bool,
    };

    io: std.Io,
    dir: std.Io.Dir,
    mutex: std.Io.Mutex,
    entries: [slots_max]Entry,
    scratch: [scratch_bytes_max]u8,

    fn init(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator) !*OriginCache {
        const cache = try allocator.create(OriginCache);
        cache.io = io;
        cache.dir = dir;
        cache.mutex = .init;
        for (&cache.entries) |*entry| entry.len = 0;
        return cache;
    }

    fn matches(self: *OriginCache, path: []const u8, expected: []const u8) bool {
        if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes or
            std.mem.indexOfScalar(u8, path, 0) != null) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = &self.entries[std.hash.Wyhash.hash(0, path) % slots_max];
        if (std.mem.eql(u8, entry.path[0..entry.len], path)) return entry.matches;
        const result = self.lookup(path, expected) catch |err| {
            if (err == error.Canceled) self.io.recancel();
            return false;
        };
        @memcpy(entry.path[0..path.len], path);
        entry.len = path.len;
        entry.matches = result;
        return result;
    }

    fn lookup(self: *OriginCache, path: []const u8, expected: []const u8) !bool {
        var fba = std.heap.FixedBufferAllocator.init(&self.scratch);
        const allocator = fba.allocator();
        const common = try findGitCommonDirAlloc(self.io, self.dir, allocator, path) orelse
            return false;
        const key = try readOriginKeyAlloc(self.io, self.dir, allocator, common) orelse
            return false;
        return std.mem.eql(u8, key, expected);
    }
};

pub const RepoMatcher = struct {
    requested_root: []u8,
    worktree_roots: std.ArrayList([]u8) = .empty,
    origin_key: ?[]u8 = null,
    origin_cache: ?*OriginCache = null,
    exact_only: bool = false,

    pub fn init(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        repo_path: []const u8,
        exact_only: bool,
    ) !RepoMatcher {
        var self = RepoMatcher{
            .requested_root = try std.fs.path.resolveAlloc(allocator, &.{repo_path}),
            .exact_only = exact_only,
        };
        errdefer self.deinit(allocator);
        if (exact_only) return self;
        if (try resolveRealPathOpt(io, dir, allocator, self.requested_root)) |real_req| {
            try appendUniqueOwned(allocator, &self.worktree_roots, real_req);
        }
        try self.discoverGitFamily(io, dir, allocator);
        if (self.origin_key != null) self.origin_cache = try OriginCache.init(io, dir, allocator);
        return self;
    }

    pub fn deinit(self: *RepoMatcher, allocator: std.mem.Allocator) void {
        allocator.free(self.requested_root);
        for (self.worktree_roots.items) |wt| allocator.free(wt);
        self.worktree_roots.deinit(allocator);
        if (self.origin_key) |k| allocator.free(k);
        if (self.origin_cache) |cache| allocator.destroy(cache);
        self.* = undefined;
    }

    pub fn matchesPath(self: *const RepoMatcher, cwd: ?[]const u8) bool {
        const actual = cwd orelse return false;
        if (pathEqualOrDescendant(actual, self.requested_root)) return true;
        if (self.exact_only) return false;
        for (self.worktree_roots.items) |root| {
            if (pathEqualOrDescendant(actual, root)) return true;
        }
        return false;
    }

    pub fn matchesSession(
        self: *const RepoMatcher,
        cwd: ?[]const u8,
        workspace_paths: []const []const u8,
        git_repository_url: ?[]const u8,
    ) bool {
        if (self.matchesPath(cwd)) return true;
        for (workspace_paths) |ws| {
            if (self.matchesPath(ws)) return true;
        }
        if (self.exact_only) return false;
        const expected = self.origin_key orelse return false;
        const raw_url = git_repository_url orelse {
            const cache = self.origin_cache orelse return false;
            if (cwd) |path| {
                if (cache.matches(path, expected)) return true;
            }
            for (workspace_paths) |path| {
                if (cache.matches(path, expected)) return true;
            }
            return false;
        };
        var stack_buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        const norm = normalizeGitUrlAlloc(fba.allocator(), raw_url) catch return false;
        const key = norm orelse return false;
        return std.mem.eql(u8, key, expected);
    }

    fn discoverGitFamily(
        self: *RepoMatcher,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
    ) !void {
        const common = (try findGitCommonDirAlloc(io, dir, allocator, self.requested_root)) orelse
            return;
        defer allocator.free(common);
        if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) {
            if (std.fs.path.dirname(common)) |main_root| {
                try appendUniqueDup(allocator, &self.worktree_roots, main_root);
            }
        }
        try collectWorktrees(io, dir, allocator, common, &self.worktree_roots);
        self.origin_key = try readOriginKeyAlloc(io, dir, allocator, common);
    }
};

pub fn sessionMatchesRepo(session: anytype, repo: []const u8, matcher: ?*const RepoMatcher) bool {
    if (matcher) |m| {
        return m.matchesSession(
            session.cwd,
            session.workspace_paths.items,
            session.git_repository_url,
        );
    }
    if (session.cwd) |cwd| {
        if (pathEqualOrDescendant(cwd, repo)) return true;
    }
    for (session.workspace_paths.items) |ws| {
        if (pathEqualOrDescendant(ws, repo)) return true;
    }
    return false;
}

pub fn pathEqualOrDescendant(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, path, root)) return true;
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (root.len == 0 or std.fs.path.isSep(root[root.len - 1])) return true;
    return path.len > root.len and std.fs.path.isSep(path[root.len]);
}

pub fn normalizeGitUrlAlloc(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    const scheme = std.mem.indexOf(u8, s, "://");
    if (scheme) |scheme_idx| {
        s = s[scheme_idx + 3 ..];
    }
    if (std.mem.indexOfScalar(u8, s, '@')) |at_idx| {
        const slash_idx = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
        const colon_idx = std.mem.indexOfScalar(u8, s, ':') orelse s.len;
        if (at_idx < @min(slash_idx, colon_idx)) s = s[at_idx + 1 ..];
    }
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.endsWith(u8, s, ".git")) s = s[0 .. s.len - 4];
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (s.len == 0) return null;
    const out = try allocator.alloc(u8, s.len);
    errdefer allocator.free(out);
    const first_slash = std.mem.indexOfScalar(u8, s, '/');
    const first_colon = std.mem.indexOfScalar(u8, s, ':');
    const host_end = if (scheme == null and first_colon != null and
        (first_slash == null or first_colon.? < first_slash.?))
        first_colon.?
    else
        first_slash orelse s.len;
    for (s[0..host_end], 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    if (host_end < s.len) {
        out[host_end] = if (s[host_end] == ':') '/' else s[host_end];
        @memcpy(out[host_end + 1 ..], s[host_end + 1 ..]);
    }
    return out;
}

fn findGitCommonDirAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    start_path: []const u8,
) !?[]u8 {
    var cur = start_path;
    var depth: usize = 0;
    while (depth < max_ancestor_depth) : (depth += 1) {
        const dot_git = try std.fs.path.join(allocator, &.{ cur, ".git" });
        defer allocator.free(dot_git);
        const st = statAbsoluteOrRel(io, dir, dot_git) catch |err| switch (err) {
            error.Canceled => return err,
            else => null,
        };
        if (st) |info| {
            if (info.kind == .directory) {
                return (try resolveRealPathOpt(io, dir, allocator, dot_git)) orelse
                    try allocator.dupe(u8, dot_git);
            }
            if (info.kind == .file) {
                return try resolveLinkedGitCommonAlloc(io, dir, allocator, cur, dot_git);
            }
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return null;
}

fn resolveLinkedGitCommonAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    wt_root: []const u8,
    dot_git_file: []const u8,
) !?[]u8 {
    const raw = (try readSmallFileOpt(
        io,
        dir,
        allocator,
        dot_git_file,
        max_gitdir_file_bytes,
    )) orelse return null;
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "gitdir:")) return null;
    const target = std.mem.trim(u8, trimmed["gitdir:".len..], " \t\r\n");
    if (target.len == 0) return null;
    const wt_gitdir = if (std.fs.path.isAbsolute(target))
        try std.fs.path.resolveAlloc(allocator, &.{target})
    else
        try std.fs.path.resolveAlloc(allocator, &.{ wt_root, target });
    defer allocator.free(wt_gitdir);
    const commondir_path = try std.fs.path.join(allocator, &.{ wt_gitdir, "commondir" });
    defer allocator.free(commondir_path);
    const common_raw = try readSmallFileOpt(
        io,
        dir,
        allocator,
        commondir_path,
        max_gitdir_file_bytes,
    );
    if (common_raw) |cr| {
        defer allocator.free(cr);
        const rel = std.mem.trim(u8, cr, " \t\r\n");
        if (rel.len > 0) {
            const joined = if (std.fs.path.isAbsolute(rel))
                try std.fs.path.resolveAlloc(allocator, &.{rel})
            else
                try std.fs.path.resolveAlloc(allocator, &.{ wt_gitdir, rel });
            defer allocator.free(joined);
            return (try resolveRealPathOpt(io, dir, allocator, joined)) orelse
                try allocator.dupe(u8, joined);
        }
    }
    return (try resolveRealPathOpt(io, dir, allocator, wt_gitdir)) orelse
        try allocator.dupe(u8, wt_gitdir);
}

fn collectWorktrees(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    git_common_dir: []const u8,
    out: *std.ArrayList([]u8),
) !void {
    const wt_dir_path = try std.fs.path.join(allocator, &.{ git_common_dir, "worktrees" });
    defer allocator.free(wt_dir_path);
    var wt_dir = openDirAbsoluteOrRel(io, dir, wt_dir_path) catch return;
    defer wt_dir.close(io);
    var it = wt_dir.iterate();
    var count: usize = 0;
    while (count < max_worktrees) : (count += 1) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        const gitdir_file = try std.fs.path.join(
            allocator,
            &.{ wt_dir_path, entry.name, "gitdir" },
        );
        defer allocator.free(gitdir_file);
        const raw = (try readSmallFileOpt(
            io,
            dir,
            allocator,
            gitdir_file,
            max_gitdir_file_bytes,
        )) orelse continue;
        defer allocator.free(raw);
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) continue;
        const target = try std.fs.path.resolveAlloc(
            allocator,
            &.{ wt_dir_path, entry.name, trimmed },
        );
        defer allocator.free(target);
        const wt_root = if (std.mem.eql(u8, std.fs.path.basename(target), ".git"))
            std.fs.path.dirname(target) orelse continue
        else
            target;
        const resolved = (try resolveRealPathOpt(io, dir, allocator, wt_root)) orelse
            try std.fs.path.resolveAlloc(allocator, &.{wt_root});
        try appendUniqueOwned(allocator, out, resolved);
    }
}

fn readOriginKeyAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    git_common_dir: []const u8,
) !?[]u8 {
    const cfg_path = try std.fs.path.join(allocator, &.{ git_common_dir, "config" });
    defer allocator.free(cfg_path);
    const bytes = (try readSmallFileOpt(
        io,
        dir,
        allocator,
        cfg_path,
        max_git_meta_file_bytes,
    )) orelse return null;
    defer allocator.free(bytes);
    const url = parseOriginUrlFromConfig(bytes) orelse return null;
    return try normalizeGitUrlAlloc(allocator, url);
}

pub fn parseOriginUrlFromConfig(config_bytes: []const u8) ?[]const u8 {
    var in_origin = false;
    var lines = std.mem.splitScalar(u8, config_bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            in_origin = isOriginRemoteHeader(line);
            continue;
        }
        if (!in_origin) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(key, "url")) continue;
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
        if (val.len > 0) return val;
    }
    return null;
}

fn isOriginRemoteHeader(line: []const u8) bool {
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return false;
    const inner = std.mem.trim(u8, line[1..close], " \t");
    if (inner.len < 8) return false;
    if (!std.ascii.startsWithIgnoreCase(inner, "remote")) return false;
    const rest = std.mem.trim(u8, inner[6..], " \t");
    return std.mem.eql(u8, rest, "\"origin\"");
}

fn statAbsoluteOrRel(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File.Stat {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    }
    return dir.statFile(io, path, .{ .follow_symlinks = false });
}

fn openDirAbsoluteOrRel(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    }
    return dir.openDir(io, path, .{ .iterate = true });
}

fn resolveRealPathOpt(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) !?[]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = (if (std.fs.path.isAbsolute(path))
        std.Io.Dir.cwd().realPathFile(io, path, &buf)
    else
        dir.realPathFile(io, path, &buf)) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    return try allocator.dupe(u8, buf[0..len]);
}

fn readSmallFileOpt(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    max_bytes: usize,
) !?[]u8 {
    const file = (if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        dir.openFile(io, path, .{})) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer file.close(io);
    const st = file.stat(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    if (st.kind != .file or st.size > max_bytes) return null;
    const size: usize = @intCast(st.size);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    const n = file.readPositionalAll(io, buf, 0) catch |err| {
        if (err == error.Canceled) return err;
        allocator.free(buf);
        return null;
    };
    if (n != size) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

fn appendUniqueDup(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    path: []const u8,
) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    const copy = try allocator.dupe(u8, path);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

fn appendUniqueOwned(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), path: []u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, path)) {
            allocator.free(path);
            return;
        }
    }
    errdefer allocator.free(path);
    try list.append(allocator, path);
}

test "normalizeGitUrlAlloc normalizes ssh and https GitHub URLs equally" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        "git@github.com:tkersey/skills-zig.git",
        "https://github.com/tkersey/skills-zig.git",
        "https://GitHub.com/tkersey/skills-zig/",
        "ssh://git@github.com/tkersey/skills-zig.git",
    };
    for (cases) |raw| {
        const norm = (try normalizeGitUrlAlloc(allocator, raw)).?;
        defer allocator.free(norm);
        try std.testing.expectEqualStrings("github.com/tkersey/skills-zig", norm);
    }
}

test "normalization distinguishes explicit ports from SCP path prefixes" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "ssh://git@HOST:2222/team/r.git", "host:2222/team/r" },
        .{ "https://HOST:8443/team/r.git", "host:8443/team/r" },
        .{ "git@HOST:team/r.git", "host/team/r" },
        .{ "git@HOST:2222/team/r.git", "host/2222/team/r" },
    };
    for (cases) |case| {
        const result = (try normalizeGitUrlAlloc(allocator, case[0])).?;
        defer allocator.free(result);
        try std.testing.expectEqualStrings(case[1], result);
    }
}

test "origin fallback resolves each checkout independently and honors explicit URL" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git");
    try tmp.dir.createDirPath(io, "clone/.git");
    try tmp.dir.createDirPath(io, "clone/pkg");
    try tmp.dir.createDirPath(io, "other/.git");
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/config",
        .data = "[remote \"origin\"]\nurl=git@host:team/r.git\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "clone/.git/config",
        .data = "[remote \"origin\"]\nurl=https://HOST/team/r.git\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "other/.git/config",
        .data = "[remote \"origin\"]\nurl=ssh://git@host:2222/team/r.git\n",
    });
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer matcher.deinit(allocator);
    try std.testing.expect(matcher.matchesSession("clone/pkg", &.{}, null));
    try std.testing.expect(!matcher.matchesSession("other", &.{}, null));
    try std.testing.expect(matcher.matchesSession(null, &.{ "other", "clone" }, null));
    try std.testing.expect(!matcher.matchesSession("clone", &.{}, "git@host:team/other"));
    try tmp.dir.deleteFile(io, "clone/.git/config");
    try std.testing.expect(matcher.matchesSession("clone", &.{}, null));
    var fresh = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer fresh.deinit(allocator);
    try std.testing.expect(!fresh.matchesSession("clone", &.{}, null));
}

test "linked worktree gitdir is relative to its metadata directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/topic");
    try tmp.dir.createDirPath(io, "main/src");
    try tmp.dir.createDirPath(io, "sibling");
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/worktrees/topic/gitdir",
        .data = "../../../../sibling/.git\n",
    });
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "main/src", false);
    defer matcher.deinit(allocator);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "sibling", &buf);
    try std.testing.expect(matcher.matchesPath(buf[0..len]));
}

test "RepoMatcher discovers linked worktrees and remote origin in pure Zig" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/feat");
    try tmp.dir.createDirPath(io, "wt-feat");
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    const wt_git_path = try std.fs.path.join(allocator, &.{ base, "wt-feat/.git" });
    defer allocator.free(wt_git_path);
    const main_wt_gitdir = try std.fs.path.join(allocator, &.{ base, "main/.git/worktrees/feat" });
    defer allocator.free(main_wt_gitdir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/worktrees/feat/gitdir",
        .data = wt_git_path,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/worktrees/feat/commondir",
        .data = "../..\n",
    });
    const dot_git_body = try std.fmt.allocPrint(allocator, "gitdir: {s}\n", .{main_wt_gitdir});
    defer allocator.free(dot_git_body);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt-feat/.git", .data = dot_git_body });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/config",
        .data = "[remote \"origin\"]\n\turl = git@github.com:tkersey/skills-zig.git\n",
    });

    const main_path = try std.fs.path.join(allocator, &.{ base, "main" });
    defer allocator.free(main_path);
    const wt_path = try std.fs.path.join(allocator, &.{ base, "wt-feat" });
    defer allocator.free(wt_path);
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, wt_path, false);
    defer matcher.deinit(allocator);
    try std.testing.expect(matcher.matchesSession(main_path, &.{}, null));
    try std.testing.expect(matcher.matchesSession(wt_path, &.{}, null));
    try std.testing.expect(matcher.matchesSession(
        "/deleted/clone",
        &.{},
        "https://github.com/tkersey/skills-zig.git",
    ));
    try std.testing.expect(!matcher.matchesSession("/other/repo", &.{}, null));
}
