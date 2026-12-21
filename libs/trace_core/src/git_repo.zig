const std = @import("std");
const discovery = @import("antigravity_discovery.zig");

pub const ancestor_depth_max: u32 = 64;
pub const worktrees_max: u32 = 512;
pub const git_meta_file_bytes_max: u32 = 256 * 1024;
pub const gitdir_file_bytes_max: u32 = 4096;
const local_origin_prefix = "local:";
const file_url_scheme = "file://";
const file_url_local_host = "localhost";

const OriginCache = struct {
    const slots_max = 128;
    const scratch_bytes_max = 3 * git_meta_file_bytes_max + 16 * gitdir_file_bytes_max;
    const Verdict = struct {
        family: bool = false,
        origin: bool = false,
    };
    const Entry = struct {
        path: [std.Io.Dir.max_path_bytes]u8,
        len: usize,
        verdict: Verdict,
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

    fn verdict(self: *OriginCache, matcher: *const RepoMatcher, path: []const u8) Verdict {
        if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes or
            std.mem.indexOfScalar(u8, path, 0) != null) return .{};
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = &self.entries[std.hash.Wyhash.hash(0, path) % slots_max];
        if (std.mem.eql(u8, entry.path[0..entry.len], path)) return entry.verdict;
        const result = self.lookup(matcher, path) catch |err| {
            if (err == error.Canceled) self.io.recancel();
            return .{};
        };
        @memcpy(entry.path[0..path.len], path);
        entry.len = path.len;
        entry.verdict = result;
        return result;
    }

    fn lookup(self: *OriginCache, matcher: *const RepoMatcher, path: []const u8) !Verdict {
        var fba = std.heap.FixedBufferAllocator.init(&self.scratch);
        const allocator = fba.allocator();
        const real = try resolveRealPathOpt(self.io, self.dir, allocator, path);
        defer if (real) |owned| allocator.free(owned);
        const lexical = if (real == null and hasParentSegment(path))
            try std.fs.path.resolveAlloc(allocator, &.{path})
        else
            null;
        defer if (lexical) |owned| allocator.free(owned);
        const candidate = real orelse lexical orelse path;
        if (matcher.matchesPath(candidate)) return .{ .family = true };
        const checkout = try findCheckout(
            self.io,
            self.dir,
            allocator,
            candidate,
            ancestor_depth_max,
        ) orelse return .{};
        if (matcher.git_common_dir) |common| {
            if (std.mem.eql(u8, checkout.common, common)) return .{ .family = true };
        }
        const expected = matcher.origin_key orelse return .{};
        const key = try readOriginKeyAlloc(self.io, self.dir, allocator, checkout) orelse
            return .{};
        return .{ .origin = std.mem.eql(u8, key, expected) };
    }
};

pub fn resolveRepoPathAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) ![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.realPathFile(io, path, &buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return std.fs.path.resolveAlloc(allocator, &.{path}),
    };
    return allocator.dupe(u8, buffer[0..len]);
}

pub const RepoMatcher = struct {
    requested_root: []u8,
    worktree_roots: std.ArrayList([]u8) = .empty,
    origin_key: ?[]u8 = null,
    git_common_dir: ?[]u8 = null,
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
            .requested_root = try resolveRepoPathAlloc(io, dir, allocator, repo_path),
            .exact_only = exact_only,
        };
        errdefer self.deinit(allocator);
        if (exact_only) return self;
        try self.discoverGitFamily(io, dir, allocator, repo_path);
        self.origin_cache = try OriginCache.init(io, dir, allocator);
        return self;
    }

    pub fn initVerbatim(allocator: std.mem.Allocator, repo_path: []const u8) !RepoMatcher {
        return .{ .requested_root = try allocator.dupe(u8, repo_path), .exact_only = true };
    }

    pub fn deinit(self: *RepoMatcher, allocator: std.mem.Allocator) void {
        allocator.free(self.requested_root);
        for (self.worktree_roots.items) |wt| allocator.free(wt);
        self.worktree_roots.deinit(allocator);
        if (self.origin_key) |k| allocator.free(k);
        if (self.git_common_dir) |common| allocator.free(common);
        if (self.origin_cache) |cache| allocator.destroy(cache);
        self.* = undefined;
    }

    pub fn matchesPath(self: *const RepoMatcher, cwd: ?[]const u8) bool {
        const actual = cwd orelse return false;
        if (!self.exact_only and hasParentSegment(actual)) return false;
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
        if (self.checkoutMatches(cwd, workspace_paths, .family)) return true;
        const expected = self.origin_key orelse return false;
        const raw_url = recordedRemoteUrl(git_repository_url) orelse
            return self.checkoutMatches(cwd, workspace_paths, .origin);
        const key = normalizedGitUrl(raw_url) orelse return false;
        if (expected.len != key.len()) return false;
        for (expected, 0..) |byte, i| {
            if (byte != key.at(i)) return false;
        }
        return true;
    }

    const CheckoutRelation = enum { family, origin };

    fn checkoutMatches(
        self: *const RepoMatcher,
        cwd: ?[]const u8,
        workspace_paths: []const []const u8,
        relation: CheckoutRelation,
    ) bool {
        const cache = self.origin_cache orelse return false;
        if (cwd) |path| {
            if (self.checkoutRelates(cache, path, relation)) return true;
        }
        for (workspace_paths) |path| {
            if (self.checkoutRelates(cache, path, relation)) return true;
        }
        return false;
    }

    fn checkoutRelates(
        self: *const RepoMatcher,
        cache: *OriginCache,
        path: []const u8,
        relation: CheckoutRelation,
    ) bool {
        const found = cache.verdict(self, path);
        return switch (relation) {
            .family => found.family,
            .origin => found.origin,
        };
    }

    fn discoverGitFamily(
        self: *RepoMatcher,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        repo_path: []const u8,
    ) !void {
        const start = self.requested_root;
        const normalized = try std.fs.path.resolveAlloc(allocator, &.{repo_path});
        defer allocator.free(normalized);
        const aliased = repo_path.len != 0 and
            try self.aliasesRequestedRoot(io, dir, allocator, normalized);
        if (aliased) try appendUniqueDup(allocator, &self.worktree_roots, normalized);
        const checkout = try findCheckout(
            io,
            dir,
            allocator,
            start,
            ancestor_depth_max,
        ) orelse return;
        const common = checkout.common;
        self.git_common_dir = common;
        try appendUniqueDup(allocator, &self.worktree_roots, checkout.root);
        if (aliased) try self.addCheckoutAlias(io, dir, allocator, normalized, checkout.root);
        if (try resolveRealPathOpt(io, dir, allocator, checkout.root)) |root| {
            try appendUniqueOwned(allocator, &self.worktree_roots, root);
        }
        if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) {
            if (std.fs.path.dirname(common)) |main_root| {
                try appendUniqueDup(allocator, &self.worktree_roots, main_root);
            }
        }
        try collectWorktrees(io, dir, allocator, common, &self.worktree_roots);
        self.origin_key = try readOriginKeyAlloc(io, dir, allocator, checkout);
    }

    fn aliasesRequestedRoot(
        self: *const RepoMatcher,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        normalized: []const u8,
    ) !bool {
        if (std.mem.eql(u8, normalized, self.requested_root)) return false;
        const real = try resolveRealPathOpt(io, dir, allocator, normalized) orelse return false;
        defer allocator.free(real);
        return std.mem.eql(u8, real, self.requested_root);
    }

    fn addCheckoutAlias(
        self: *RepoMatcher,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        repo_path: []const u8,
        root: []const u8,
    ) !void {
        const suffix = self.requested_root[root.len..];
        if (suffix.len == 0 or !std.mem.endsWith(u8, repo_path, suffix)) return;
        const alias = repo_path[0 .. repo_path.len - suffix.len];
        if (alias.len == 0 or std.mem.eql(u8, alias, root)) return;
        const resolved = try resolveRealPathOpt(io, dir, allocator, alias) orelse return;
        defer allocator.free(resolved);
        if (std.mem.eql(u8, resolved, root)) {
            try appendUniqueDup(allocator, &self.worktree_roots, alias);
        }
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

fn hasParentSegment(path: []const u8) bool {
    var start: usize = 0;
    while (start < path.len) {
        while (start < path.len and std.fs.path.isSep(path[start])) : (start += 1) {}
        var end = start;
        while (end < path.len and !std.fs.path.isSep(path[end])) : (end += 1) {}
        if (std.mem.eql(u8, path[start..end], "..")) return true;
        start = end;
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
    const key = normalizedGitUrl(raw) orelse return null;
    const out = try allocator.alloc(u8, key.len());
    for (out, 0..) |*byte, i| byte.* = key.at(i);
    return out;
}

const GitUrl = struct {
    host: []const u8,
    path: []const u8,

    fn len(self: GitUrl) usize {
        return self.host.len + self.path.len;
    }

    fn at(self: GitUrl, i: usize) u8 {
        if (i < self.host.len) return std.ascii.toLower(self.host[i]);
        if (i == self.host.len) return '/';
        return self.path[i - self.host.len];
    }
};

fn normalizedGitUrl(raw: []const u8) ?GitUrl {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    const scheme = std.mem.indexOf(u8, s, "://");
    if (scheme) |scheme_idx| {
        s = s[scheme_idx + 3 ..];
        const authority_end = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
        if (std.mem.lastIndexOfScalar(u8, s[0..authority_end], '@')) |at_idx| {
            s = s[at_idx + 1 ..];
        }
    } else if (std.mem.indexOfScalar(u8, s, '@')) |at_idx| {
        const slash_idx = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
        const colon_idx = std.mem.indexOfScalar(u8, s, ':') orelse s.len;
        if (at_idx < @min(slash_idx, colon_idx)) s = s[at_idx + 1 ..];
    }
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.endsWith(u8, s, ".git")) s = s[0 .. s.len - 4];
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (s.len == 0) return null;
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
    const host_end = if (scheme == null) scpHostEnd(s[0..slash]) else slash;
    const path = s[host_end..];
    return .{
        .host = s[0..host_end],
        .path = if (std.mem.startsWith(u8, path, ":/")) path[1..] else path,
    };
}

fn scpHostEnd(prefix: []const u8) usize {
    if (!std.mem.startsWith(u8, prefix, "[")) {
        return std.mem.indexOfScalar(u8, prefix, ':') orelse prefix.len;
    }
    const end = std.mem.indexOfScalar(u8, prefix, ']') orelse return prefix.len;
    return if (end + 1 < prefix.len and prefix[end + 1] == ':') end + 1 else prefix.len;
}

const Checkout = struct {
    root: []const u8,
    common: []u8,
};

fn findCheckout(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    start_path: []const u8,
    depth_max: usize,
) !?Checkout {
    var cur = start_path;
    var depth: usize = 0;
    while (depth < depth_max) : (depth += 1) {
        const dot_git = try std.fs.path.join(allocator, &.{ cur, ".git" });
        defer allocator.free(dot_git);
        const st = statAbsoluteOrRel(io, dir, dot_git) catch |err| switch (err) {
            error.Canceled => return err,
            else => null,
        };
        if (st) |info| {
            if (info.kind == .directory) {
                const common = (try resolveRealPathOpt(io, dir, allocator, dot_git)) orelse
                    try allocator.dupe(u8, dot_git);
                return .{ .root = cur, .common = common };
            }
            if (info.kind == .file) {
                const common = (try resolveLinkedGitCommonAlloc(
                    io,
                    dir,
                    allocator,
                    cur,
                    dot_git,
                )) orelse return null;
                return .{ .root = cur, .common = common };
            }
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return null;
}

fn resolveGitPointerPathAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    target: []const u8,
) ![]u8 {
    const joined = if (std.fs.path.isAbsolute(target))
        try allocator.dupe(u8, target)
    else
        try std.fs.path.join(allocator, &.{ base_dir, target });
    defer allocator.free(joined);
    return (try resolveRealPathOpt(io, dir, allocator, joined)) orelse
        try std.fs.path.resolveAlloc(allocator, &.{joined});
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
        gitdir_file_bytes_max,
    )) orelse return null;
    defer allocator.free(raw);
    const line = std.mem.trimEnd(u8, raw, "\r\n");
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    const target = std.mem.trimStart(u8, line["gitdir:".len..], " \t");
    if (target.len == 0) return null;
    const wt_gitdir = try resolveGitPointerPathAlloc(io, dir, allocator, wt_root, target);
    defer allocator.free(wt_gitdir);
    const commondir_path = try std.fs.path.join(allocator, &.{ wt_gitdir, "commondir" });
    defer allocator.free(commondir_path);
    const common_raw = try readSmallFileOpt(
        io,
        dir,
        allocator,
        commondir_path,
        gitdir_file_bytes_max,
    );
    if (common_raw) |cr| {
        defer allocator.free(cr);
        const rel = std.mem.trimEnd(u8, cr, "\r\n");
        if (rel.len > 0) {
            return try resolveGitPointerPathAlloc(io, dir, allocator, wt_gitdir, rel);
        }
    }
    return try allocator.dupe(u8, wt_gitdir);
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
    var wt_dir = openDirAbsoluteOrRel(io, dir, wt_dir_path) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    };
    defer wt_dir.close(io);
    var it = wt_dir.iterate();
    var count: usize = 0;
    while (count < worktrees_max) : (count += 1) {
        const entry = (it.next(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => break,
        }) orelse break;
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        const entry_dir = try std.fs.path.join(allocator, &.{ wt_dir_path, entry.name });
        defer allocator.free(entry_dir);
        const gitdir_file = try std.fs.path.join(allocator, &.{ entry_dir, "gitdir" });
        defer allocator.free(gitdir_file);
        const raw = (try readSmallFileOpt(
            io,
            dir,
            allocator,
            gitdir_file,
            gitdir_file_bytes_max,
        )) orelse continue;
        defer allocator.free(raw);
        const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
        if (trimmed.len == 0) continue;
        const target = try resolveGitPointerPathAlloc(io, dir, allocator, entry_dir, trimmed);
        defer allocator.free(target);
        const wt_root = if (std.mem.eql(u8, std.fs.path.basename(target), ".git"))
            std.fs.path.dirname(target) orelse continue
        else
            target;
        if (try resolveRealPathOpt(io, dir, allocator, wt_root)) |resolved| {
            defer allocator.free(resolved);
            if (try findCheckout(io, dir, allocator, resolved, 1)) |checkout| {
                defer allocator.free(checkout.common);
                if (!std.mem.eql(u8, checkout.common, git_common_dir)) continue;
            }
            try appendUniqueDup(allocator, out, resolved);
        } else {
            try appendUniqueDup(allocator, out, wt_root);
        }
    }
}

fn readOriginKeyAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    checkout: Checkout,
) !?[]u8 {
    const cfg_path = try std.fs.path.join(allocator, &.{ checkout.common, "config" });
    defer allocator.free(cfg_path);
    const bytes = (try readSmallFileOpt(
        io,
        dir,
        allocator,
        cfg_path,
        git_meta_file_bytes_max,
    )) orelse return null;
    defer allocator.free(bytes);
    const url = (try parseOriginUrlFromConfigAlloc(allocator, bytes)) orelse return null;
    defer allocator.free(url);
    if (isLocalOriginUrl(url)) {
        return localOriginKeyAlloc(io, dir, allocator, checkout.root, url);
    }
    return try normalizeGitUrlAlloc(allocator, url);
}

fn recordedRemoteUrl(git_repository_url: ?[]const u8) ?[]const u8 {
    const url = git_repository_url orelse return null;
    if (std.mem.trim(u8, url, " \t\r\n").len == 0) return null;
    return if (isLocalOriginUrl(url)) null else url;
}

fn fileUrlPath(url: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(url, file_url_scheme)) return null;
    const rest = url[file_url_scheme.len..];
    if (rest.len > 0 and rest[0] == '/') return rest;
    if (!std.ascii.startsWithIgnoreCase(rest, file_url_local_host)) return null;
    const path = rest[file_url_local_host.len..];
    return if (path.len > 0 and path[0] == '/') path else null;
}

fn isLocalOriginUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    if (fileUrlPath(url) != null) return true;
    if (std.mem.indexOf(u8, url, "://") != null) return false;
    const colon_idx = std.mem.indexOfScalar(u8, url, ':') orelse return true;
    const slash_idx = std.mem.indexOfScalar(u8, url, '/') orelse return false;
    return slash_idx < colon_idx;
}

fn localOriginKeyAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    checkout: []const u8,
    raw_url: []const u8,
) !?[]u8 {
    const url = fileUrlPath(raw_url) orelse raw_url;
    const root = try resolveRealPathOpt(io, dir, allocator, checkout);
    defer if (root) |owned| allocator.free(owned);
    const parts = [_][]const u8{ root orelse checkout, url };
    const real = if (std.fs.path.isAbsolute(url))
        try resolveRealPathOpt(io, dir, allocator, url)
    else blk: {
        const joined = try std.fs.path.join(allocator, &parts);
        defer allocator.free(joined);
        break :blk try resolveRealPathOpt(io, dir, allocator, joined);
    };
    const path = real orelse try std.fs.path.resolveAlloc(allocator, &parts);
    defer allocator.free(path);
    const target = if (std.mem.eql(u8, std.fs.path.basename(path), ".git"))
        std.fs.path.dirname(path) orelse return null
    else
        path;
    if (target.len == 0 or !std.fs.path.isAbsolute(target)) return null;
    return try std.mem.concat(allocator, u8, &.{ local_origin_prefix, target });
}

pub fn parseOriginUrlFromConfigAlloc(
    allocator: std.mem.Allocator,
    config_bytes: []const u8,
) !?[]u8 {
    var in_origin = false;
    var remaining = config_bytes;
    while (nextConfigLine(&remaining)) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        while (std.mem.startsWith(u8, line, "[")) {
            const close = configHeaderEnd(line) orelse {
                in_origin = false;
                break;
            };
            in_origin = isOriginRemoteHeader(line[1..close]);
            line = std.mem.trimStart(u8, line[close + 1 ..], " \t");
        }
        if (!in_origin or line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(key, "url")) continue;
        const value = try decodeConfigValueAlloc(allocator, line[eq + 1 ..]);
        if (value.len > 0) return value;
        allocator.free(value);
    }
    return null;
}

fn nextConfigLine(remaining: *[]const u8) ?[]const u8 {
    const bytes = remaining.*;
    if (bytes.len == 0) return null;
    var quoted = false;
    var end: usize = 0;
    while (end < bytes.len) : (end += 1) {
        switch (bytes[end]) {
            '\n' => break,
            '"' => quoted = !quoted,
            '#', ';' => if (!quoted) {
                end = std.mem.indexOfScalarPos(u8, bytes, end, '\n') orelse bytes.len;
                break;
            },
            '\\' => if (end + 1 < bytes.len) {
                end += 1;
                if (std.mem.startsWith(u8, bytes[end..], "\r\n")) end += 1;
            },
            else => {},
        }
    }
    remaining.* = if (end == bytes.len) "" else bytes[end + 1 ..];
    return bytes[0..end];
}

fn decodeConfigValueAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const decoded = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(decoded);
    var written: usize = 0;
    var significant: usize = 0;
    var quoted = false;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        if (byte == '"') {
            quoted = !quoted;
            significant = written;
            continue;
        }
        if (!quoted and (byte == '#' or byte == ';')) break;
        const escaped = byte == '\\' and index + 1 < raw.len;
        if (escaped) {
            index += 1;
            if (raw[index] == '\n') continue;
            if (std.mem.startsWith(u8, raw[index..], "\r\n")) {
                index += 1;
                continue;
            }
        }
        const blank = !quoted and !escaped and (byte == ' ' or byte == '\t');
        if (blank and written == 0) continue;
        decoded[written] = if (escaped) unescapedConfigByte(raw[index]) else byte;
        written += 1;
        if (!blank) significant = written;
    }
    return allocator.realloc(decoded, significant);
}

fn unescapedConfigByte(escape: u8) u8 {
    return switch (escape) {
        'n' => '\n',
        't' => '\t',
        'b' => 0x08,
        else => escape,
    };
}

fn configHeaderEnd(line: []const u8) ?usize {
    var quoted = false;
    var index: usize = 1;
    while (index < line.len) : (index += 1) {
        switch (line[index]) {
            '"' => quoted = !quoted,
            '\\' => if (quoted and index + 1 < line.len) {
                index += 1;
            },
            ']' => if (!quoted) return index,
            else => {},
        }
    }
    return null;
}

fn isOriginRemoteHeader(header: []const u8) bool {
    const inner = std.mem.trim(u8, header, " \t");
    const section = "remote";
    if (!std.ascii.startsWithIgnoreCase(inner, section)) return false;
    const tail = inner[section.len..];
    if (tail.len > 0 and tail[0] == '.') {
        return std.ascii.eqlIgnoreCase(tail[1..], "origin");
    }
    return std.mem.eql(u8, std.mem.trim(u8, tail, " \t"), "\"origin\"");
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
    bytes_max: usize,
) !?[]u8 {
    const base = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
    const before = base.statFile(io, path, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.Canceled => return err,
            else => return null,
        };
    if (before.kind != .file or before.size > bytes_max) return null;
    const file = discovery.openPinnedFile(io, base, path) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer file.close(io);
    const st = file.stat(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    if (st.kind != .file or st.size > bytes_max) return null;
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
        .{ "git@[2001:db8::1]:team/repo.git", "[2001:db8::1]/team/repo" },
        .{ "ssh://git@[2001:db8::1]/team/repo.git", "[2001:db8::1]/team/repo" },
        .{ "[2001:DB8::1]:Team/repo.git", "[2001:db8::1]/Team/repo" },
        .{ "ssh://[::1]:2222/team/r.git", "[::1]:2222/team/r" },
    };
    for (cases) |case| {
        const result = (try normalizeGitUrlAlloc(allocator, case[0])).?;
        defer allocator.free(result);
        try std.testing.expectEqualStrings(case[1], result);
    }
}

test "absolute SCP and SSH origins match for host names and bracketed IPv6" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    inline for (.{ "host", "[2001:db8::1]" }) |host| {
        const scp = "git@" ++ host ++ ":/srv/repo.git";
        const ssh = "ssh://git@" ++ host ++ "/srv/repo.git";
        for ([_][]const u8{ scp, ssh }) |url| {
            const key = (try normalizeGitUrlAlloc(allocator, url)).?;
            defer allocator.free(key);
            try std.testing.expectEqualStrings(host ++ "/srv/repo", key);
        }
        try tmp.dir.writeFile(io, .{
            .sub_path = "repo/.git/config",
            .data = "[remote.origin]\nurl = " ++ ssh ++ "\n",
        });
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "repo", false);
        defer matcher.deinit(allocator);
        try std.testing.expect(matcher.matchesSession(null, &.{}, scp));
        try std.testing.expect(!matcher.matchesSession(null, &.{}, "git@" ++ host ++ ":/other"));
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
    try std.testing.expect(matcher.matchesSession("clone/pkg", &.{}, ""));
    try std.testing.expect(matcher.matchesSession(null, &.{"clone"}, " \t\r\n"));
    try std.testing.expect(!matcher.matchesSession("other", &.{}, null));
    try std.testing.expect(matcher.matchesSession(null, &.{ "other", "clone" }, null));
    try std.testing.expect(!matcher.matchesSession("clone", &.{}, "git@host:team/other"));
    try tmp.dir.deleteFile(io, "clone/.git/config");
    try std.testing.expect(matcher.matchesSession("clone", &.{}, null));
    var fresh = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer fresh.deinit(allocator);
    try std.testing.expect(!fresh.matchesSession("clone", &.{}, null));
}

test "recorded and on-disk origins compare across the entire configured URL" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const prefix = "[remote \"origin\"]\nurl = git@HOST:";
    const path = @as([git_meta_file_bytes_max - prefix.len - ".git\n".len]u8, @splat('a'));
    const config = prefix ++ path ++ ".git\n";
    const recorded = "https://host/" ++ path;
    inline for (.{ "main", "clone" }) |checkout| {
        try tmp.dir.createDirPath(io, checkout ++ "/.git");
        try tmp.dir.writeFile(io, .{ .sub_path = checkout ++ "/.git/config", .data = config });
    }
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer matcher.deinit(allocator);
    try std.testing.expect(matcher.matchesSession(null, &.{}, recorded));
    try std.testing.expect(!matcher.matchesSession(null, &.{}, recorded[0 .. recorded.len - 1]));
    const mutated = recorded[0 .. recorded.len - 1] ++ "b";
    try std.testing.expect(!matcher.matchesSession(null, &.{}, mutated));
    try std.testing.expect(matcher.matchesSession("clone", &.{}, null));
    const cfg = "main/.git/config";
    try tmp.dir.writeFile(io, .{ .sub_path = cfg, .data = config[0 .. config.len - 1] });
    var shorter = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer shorter.deinit(allocator);
    try std.testing.expect(shorter.matchesSession(null, &.{}, recorded));
    try tmp.dir.writeFile(io, .{ .sub_path = cfg, .data = config ++ "\n" });
    var longer = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer longer.deinit(allocator);
    try std.testing.expect(longer.origin_key == null);
}

test "stale worktree pointers retain missing roots but reject unrelated checkouts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/topic");
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/worktrees/topic/gitdir",
        .data = "../../../../sibling/.git\n",
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const path = try std.fs.path.join(allocator, &.{ base, "sibling/pkg" });
    defer allocator.free(path);
    var missing = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer missing.deinit(allocator);
    try std.testing.expect(missing.matchesPath(path));
    try tmp.dir.createDirPath(io, "sibling/.git");
    var reused = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer reused.deinit(allocator);
    try std.testing.expect(!reused.matchesSession(path, &.{}, null));
    try tmp.dir.deleteDir(io, "sibling/.git");
    try tmp.dir.writeFile(io, .{
        .sub_path = "sibling/.git",
        .data = "gitdir: ../main/.git/worktrees/topic\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/worktrees/topic/commondir",
        .data = "../..\n",
    });
    var linked = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer linked.deinit(allocator);
    try std.testing.expect(linked.matchesPath(path));
}

test "enclosing checkout with separate gitdir includes sibling directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "checkout/src");
    try tmp.dir.createDirPath(io, "checkout/test");
    try tmp.dir.createDirPath(io, "admin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "checkout/.git",
        .data = "gitdir: ../admin\n",
    });
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "checkout/src", false);
    defer matcher.deinit(allocator);
    const sibling = try tmp.dir.realPathFileAlloc(io, "checkout/test", allocator);
    defer allocator.free(sibling);
    try std.testing.expect(matcher.matchesPath(sibling));
    try std.testing.expect(matcher.matchesPath("checkout/test"));
    try std.testing.expect(!matcher.matchesPath("admin"));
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

test "normalization strips credentials only from the URL authority" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "https://user:token@host/owner/repo.git", "host/owner/repo" },
        .{ "https://user:p@ss@HOST:8443/team/r.git", "host:8443/team/r" },
        .{ "https://host/team/r@v2.git", "host/team/r@v2" },
        .{ "ssh://git@host/team/r.git", "host/team/r" },
    };
    for (cases) |case| {
        const result = (try normalizeGitUrlAlloc(allocator, case[0])).?;
        defer allocator.free(result);
        try std.testing.expectEqualStrings(case[1], result);
    }
}

test "origin URL parsing honors inline comments, quotes, and escapes" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "url = https://host/team/r.git # mirror", "https://host/team/r.git" },
        .{ "url = https://host/team/r.git ; mirror", "https://host/team/r.git" },
        .{ "url = \"https://host/a#b;c\" # note", "https://host/a#b;c" },
        .{ "url = \"/srv/my repo \"", "/srv/my repo " },
        .{ "url = /srv/a\\\\b\\\"c", "/srv/a\\b\"c" },
        .{ "url = git@host:te\\\nam/r.git", "git@host:team/r.git" },
        .{ "url = \"https://host/\\\r\nr#1.git\"", "https://host/r#1.git" },
        .{ "url = /a\\\\\nurl = b", "/a\\" },
        .{ "url = # comment\\\nurl = /b", "/b" },
        .{ "other = a\\\nurl = /ignored\nurl = /b", "/b" },
        .{ "url = # only a comment", null },
        .{ "# url = https://host/skipped.git", null },
    };
    for (cases) |case| {
        const config = try std.mem.concat(
            allocator,
            u8,
            &.{ "[remote \"origin\"]\n\t", case[0], "\n" },
        );
        defer allocator.free(config);
        const url = try parseOriginUrlFromConfigAlloc(allocator, config);
        defer if (url) |owned| allocator.free(owned);
        if (case[1]) |expected| {
            try std.testing.expectEqualStrings(expected, url.?);
        } else {
            try std.testing.expect(url == null);
        }
    }
}

test "local origin paths preserve bare names and quoted whitespace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/project/.git");
    try tmp.dir.createDirPath(io, "main/project.git");
    try tmp.dir.createDirPath(io, "main/ project ");
    const prefix = "[remote \"origin\"]\nurl = ";
    inline for (.{
        .{ "main", "project" },
        .{ "bare", "../main/project.git" },
        .{ "child", "../main/project/.git" },
        .{ "spaces", "\"../main/ project \"" },
    }) |entry| {
        try tmp.dir.createDirPath(io, entry[0] ++ "/.git");
        try tmp.dir.writeFile(io, .{
            .sub_path = entry[0] ++ "/.git/config",
            .data = prefix ++ entry[1],
        });
    }
    var plain = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer plain.deinit(allocator);
    try std.testing.expect(!plain.matchesSession("bare", &.{}, null));
    try std.testing.expect(plain.matchesSession(null, &.{"child"}, null));
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/config",
        .data = prefix ++ "\" project \"",
    });
    var spaced = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer spaced.deinit(allocator);
    try std.testing.expect(!spaced.matchesSession("child", &.{}, null));
    try std.testing.expect(spaced.matchesSession("spaces", &.{}, null));
}

test "local origin traversal follows a symlink before its parent component" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/.git");
    try tmp.dir.createDirPath(io, "work/server.git");
    try tmp.dir.createDirPath(io, "storage/subdir");
    try tmp.dir.createDirPath(io, "storage/server.git");
    try tmp.dir.symLink(io, "../storage/subdir", "work/link", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{
        .sub_path = "work/.git/config",
        .data = "[remote.origin]\nurl = link/../server.git\n",
    });
    const target = try tmp.dir.realPathFileAlloc(io, "storage/server.git", allocator);
    defer allocator.free(target);
    const expected = try std.mem.concat(allocator, u8, &.{ local_origin_prefix, target });
    defer allocator.free(expected);
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "work", false);
    defer matcher.deinit(allocator);
    try std.testing.expectEqualStrings(expected, matcher.origin_key.?);
}

test "local origins resolve per checkout and match one bare repository by any spelling" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "a", "b" }) |family| {
        try tmp.dir.createDirPath(io, family ++ "/server.git");
        try tmp.dir.createDirPath(io, family ++ "/work/.git");
        try tmp.dir.writeFile(io, .{
            .sub_path = family ++ "/work/.git/config",
            .data = "[remote \"origin\"]\n\turl = ../server.git\n",
        });
    }
    const bare = try tmp.dir.realPathFileAlloc(io, "a/server.git", allocator);
    defer allocator.free(bare);
    const absolute_config = try std.fmt.allocPrint(
        allocator,
        "[remote \"origin\"]\n\turl = {s}/\n",
        .{bare},
    );
    defer allocator.free(absolute_config);
    try tmp.dir.createDirPath(io, "c/work/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "c/work/.git/config", .data = absolute_config });
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "a/work", false);
    defer matcher.deinit(allocator);
    try std.testing.expect(std.mem.startsWith(u8, matcher.origin_key.?, local_origin_prefix));
    try std.testing.expect(!matcher.matchesSession("b/work", &.{}, null));
    try std.testing.expect(matcher.matchesSession("c/work", &.{}, null));
    try std.testing.expect(!matcher.matchesSession("b/work", &.{}, "../server.git"));
    try std.testing.expect(matcher.matchesSession("c/work", &.{}, "../server.git"));
    try std.testing.expect(!matcher.matchesSession("c/work", &.{}, "git@host:team/other.git"));
}

test "Git metadata reads reject special files, symlinks, and oversized files before opening" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const fifo = try std.fs.path.join(allocator, &.{ root, "repo/.git/config" });
    defer allocator.free(fifo);
    const created = try std.process.run(allocator, io, .{ .argv = &.{ "mkfifo", fifo } });
    defer allocator.free(created.stdout);
    defer allocator.free(created.stderr);
    try std.testing.expect(created.term == .exited and created.term.exited == 0);
    const config = "repo/.git/config";
    try std.testing.expect(try readSmallFileOpt(io, tmp.dir, allocator, config, 64) == null);
    try std.testing.expect(try readSmallFileOpt(io, tmp.dir, allocator, fifo, 64) == null);
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "repo", false);
    defer matcher.deinit(allocator);
    try std.testing.expect(matcher.origin_key == null);
    const pointer = "repo/.git/gitdir";
    try tmp.dir.writeFile(io, .{ .sub_path = pointer, .data = "0123456789" });
    try std.testing.expect(try readSmallFileOpt(io, tmp.dir, allocator, pointer, 9) == null);
    const bytes = (try readSmallFileOpt(io, tmp.dir, allocator, pointer, 10)).?;
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("0123456789", bytes);
    const link = "repo/.git/link";
    try tmp.dir.symLink(io, "gitdir", link, .{});
    try std.testing.expect(try readSmallFileOpt(io, tmp.dir, allocator, link, 64) == null);
}

test "worktree discovery propagates cancellation and tolerates unreadable listings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/topic");
    const Probe = struct {
        var cancel: bool = false;

        fn read(
            _: ?*anyopaque,
            _: *std.Io.Dir.Reader,
            _: []std.Io.Dir.Entry,
        ) std.Io.Dir.Reader.Error!usize {
            return if (cancel) error.Canceled else error.SystemResources;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRead = Probe.read;
    const failing = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var matcher = try RepoMatcher.init(failing, tmp.dir, allocator, "main", false);
    matcher.deinit(allocator);
    Probe.cancel = true;
    try std.testing.expectError(
        error.Canceled,
        RepoMatcher.init(failing, tmp.dir, allocator, "main", false),
    );
}

test "file URLs normalize as local origins and keep bare repository names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bare = "local:/srv/seq-origin/project.git";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "file:///srv/seq-origin/project", "local:/srv/seq-origin/project" },
        .{ "file:///srv/seq-origin/project.git", bare },
        .{ "file://localhost/srv/seq-origin/project.git", bare },
        .{ "FILE://LocalHost/srv/seq-origin/project.git", bare },
        .{ "/srv/seq-origin/project.git", bare },
        .{ "file:///srv/seq-origin/project/.git", "local:/srv/seq-origin/project" },
    };
    for (cases) |case| {
        try std.testing.expect(isLocalOriginUrl(case[0]));
        try std.testing.expect(recordedRemoteUrl(case[0]) == null);
        const key = (try localOriginKeyAlloc(io, tmp.dir, allocator, "work", case[0])).?;
        defer allocator.free(key);
        try std.testing.expectEqualStrings(case[1], key);
    }
    const remote = [_][]const u8{
        "file://host/srv/project.git",
        "file://localhost",
        "file://",
        "https://host/srv/project.git",
    };
    for (remote) |url| {
        try std.testing.expect(!isLocalOriginUrl(url));
        try std.testing.expect(recordedRemoteUrl(url) != null);
    }
}

test "file URL origins retain significant whitespace in quoted config values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/.git");
    inline for (.{ "", "file://", "file://localhost" }) |prefix| {
        try tmp.dir.writeFile(io, .{
            .sub_path = "work/.git/config",
            .data = "[remote.origin]\nurl = \"" ++ prefix ++ "/srv/project \"\n",
        });
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "work", false);
        defer matcher.deinit(allocator);
        try std.testing.expectEqualStrings("local:/srv/project ", matcher.origin_key.?);
    }
    try std.testing.expect(fileUrlPath(" file:///srv/project") == null);
}

test "file URL origins match one bare repository and reject its non-bare sibling" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "server.git");
    try tmp.dir.createDirPath(io, "server");
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    inline for (.{
        .{ "main", "file://{s}/server.git" },
        .{ "plain", "{s}/server.git" },
        .{ "hosted", "file://localhost{s}/server.git" },
        .{ "other", "file://{s}/server" },
    }) |entry| {
        try tmp.dir.createDirPath(io, entry[0] ++ "/.git");
        const config = try std.fmt.allocPrint(
            allocator,
            "[remote \"origin\"]\n\turl = " ++ entry[1] ++ "\n",
            .{base},
        );
        defer allocator.free(config);
        try tmp.dir.writeFile(io, .{ .sub_path = entry[0] ++ "/.git/config", .data = config });
    }
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer matcher.deinit(allocator);
    const expected = try std.mem.concat(
        allocator,
        u8,
        &.{ local_origin_prefix, base, "/server.git" },
    );
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, matcher.origin_key.?);
    try std.testing.expect(matcher.matchesSession("plain", &.{}, null));
    try std.testing.expect(matcher.matchesSession("hosted", &.{}, null));
    try std.testing.expect(!matcher.matchesSession("other", &.{}, null));
    const recorded = try std.mem.concat(allocator, u8, &.{ "file://", base, "/server.git" });
    defer allocator.free(recorded);
    try std.testing.expect(matcher.matchesSession("plain", &.{}, recorded));
    try std.testing.expect(!matcher.matchesSession("other", &.{}, recorded));
}

test "origin header accepts the quoted and dotted subsection spellings" {
    const allocator = std.testing.allocator;
    const body = "\nurl = /srv/r.git\n";
    const accepted = [_][]const u8{
        "[remote \"origin\"]",
        "[remote.origin]",
        "[REMOTE.Origin]",
        "[ remote.origin\t]",
        "[Remote\t\"origin\"]",
    };
    for (accepted) |header| {
        const config = try std.mem.concat(allocator, u8, &.{ header, body });
        defer allocator.free(config);
        const url = (try parseOriginUrlFromConfigAlloc(allocator, config)).?;
        defer allocator.free(url);
        try std.testing.expectEqualStrings("/srv/r.git", url);
    }
    const rejected = [_][]const u8{
        "[remote.upstream]",
        "[remote.origin.extra]",
        "[remote \"Origin\"]",
        "[remotes.origin]",
        "[branch.origin]",
        "[remote.]",
        "[remote]",
    };
    for (rejected) |header| {
        const config = try std.mem.concat(allocator, u8, &.{ header, body });
        defer allocator.free(config);
        try std.testing.expect(try parseOriginUrlFromConfigAlloc(allocator, config) == null);
    }
}

test "origin assignments after one or more section headers honor quoted brackets" {
    const allocator = std.testing.allocator;
    const url = "https://host/team/r.git";
    const headers = [_][]const u8{
        "[remote \"origin\"] ",
        "[remote.origin] ",
        "[core] [remote \"origin\"] ",
        "[branch \"a]b\"] [remote.origin]\t",
        "[branch \"a\\\"]b\"] [remote.origin] ",
    };
    for (headers) |header| {
        const config = try std.mem.concat(allocator, u8, &.{ header, "url = ", url });
        defer allocator.free(config);
        const value = (try parseOriginUrlFromConfigAlloc(allocator, config)).?;
        defer allocator.free(value);
        try std.testing.expectEqualStrings(url, value);
    }
    for ([_][]const u8{
        "[remote.origin] [core] url = /other",
        "[remote.origin] # url = /ignored",
        "[remote.origin] [branch \"bad] url = /ignored\nurl = /other",
    }) |config| {
        try std.testing.expect(try parseOriginUrlFromConfigAlloc(allocator, config) == null);
    }
}

fn writeGitPointer(
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    comptime format: []const u8,
    base: []const u8,
) !void {
    var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
    const data = try std.fmt.bufPrint(&buffer, format, .{base});
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
}

test "a separate Git directory relates its main and linked worktrees in both directions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "admin/worktrees/topic");
    try tmp.dir.createDirPath(io, "main/pkg");
    try tmp.dir.createDirPath(io, "topic/pkg");
    try tmp.dir.createDirPath(io, "stranger/.git");
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const linked = "admin/worktrees/topic";
    try writeGitPointer(io, tmp.dir, "main/.git", "gitdir: {s}/admin\n", base);
    try writeGitPointer(io, tmp.dir, "topic/.git", "gitdir: {s}/" ++ linked ++ "\n", base);
    try writeGitPointer(io, tmp.dir, linked ++ "/gitdir", "{s}/topic/.git\n", base);
    try tmp.dir.writeFile(io, .{ .sub_path = linked ++ "/commondir", .data = "../..\n" });
    const stranger = try std.fs.path.join(allocator, &.{ base, "stranger" });
    defer allocator.free(stranger);
    const Pair = struct { repo: []const u8, session: []const u8 };
    const pairs = [_]Pair{
        .{ .repo = "main", .session = "topic/pkg" },
        .{ .repo = "topic", .session = "main/pkg" },
    };
    for (pairs) |pair| {
        const repo = try std.fs.path.join(allocator, &.{ base, pair.repo });
        defer allocator.free(repo);
        const session = try std.fs.path.join(allocator, &.{ base, pair.session });
        defer allocator.free(session);
        const workspaces = [_][]const u8{session};
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, repo, false);
        defer matcher.deinit(allocator);
        try std.testing.expect(matcher.origin_key == null);
        try std.testing.expect(std.mem.endsWith(u8, matcher.git_common_dir.?, "/admin"));
        try std.testing.expect(matcher.matchesSession(session, &.{}, null));
        try std.testing.expect(matcher.matchesSession(null, &workspaces, null));
        try std.testing.expect(!matcher.matchesSession(stranger, &.{}, null));
    }
}

test "symlinked aliases of a worktree match its canonical family without an origin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pointer = "real/main/.git/worktrees/topic";
    try tmp.dir.createDirPath(io, pointer);
    try tmp.dir.createDirPath(io, "real/topic/pkg");
    try tmp.dir.createDirPath(io, "real/other/pkg");
    try tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
    try tmp.dir.symLink(io, "real/topic/pkg", "shortcut", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    try writeGitPointer(io, tmp.dir, pointer ++ "/gitdir", "{s}/alias/topic/.git\n", base);
    const repo = try std.fs.path.join(allocator, &.{ base, "real/main" });
    defer allocator.free(repo);
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, repo, false);
    defer matcher.deinit(allocator);
    try std.testing.expect(matcher.origin_key == null);
    const Case = struct { path: []const u8, related: bool };
    const cases = [_]Case{
        .{ .path = "alias/topic/pkg", .related = true },
        .{ .path = "alias/main", .related = true },
        .{ .path = "shortcut", .related = true },
        .{ .path = "alias/other/pkg", .related = false },
        .{ .path = "alias/missing", .related = false },
    };
    for (cases) |case| {
        const path = try std.fs.path.join(allocator, &.{ base, case.path });
        defer allocator.free(path);
        try std.testing.expect(!matcher.matchesPath(path));
        try std.testing.expectEqual(case.related, matcher.matchesSession(path, &.{}, null));
    }
}

test "symlinked subdirectories select the physical checkout for requests and recorded paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outside/.git");
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "repo/tests");
    inline for (.{ "repo", "clone" }) |name| {
        try tmp.dir.createDirPath(io, name ++ "/.git");
        try tmp.dir.writeFile(io, .{
            .sub_path = name ++ "/.git/config",
            .data = "[remote.origin]\nurl = https://host/team/r.git\n",
        });
    }
    const outside = try tmp.dir.realPathFileAlloc(io, "outside", allocator);
    defer allocator.free(outside);
    const tests = try tmp.dir.realPathFileAlloc(io, "repo/tests", allocator);
    defer allocator.free(tests);
    var clone = try RepoMatcher.init(io, tmp.dir, allocator, "clone", false);
    defer clone.deinit(allocator);
    try std.testing.expect(!clone.matchesSession(outside, &.{}, null));
    for ([_][]const u8{ "shortcut", "src" }) |name| {
        const shortcut = try std.fs.path.join(allocator, &.{ outside, name });
        defer allocator.free(shortcut);
        try tmp.dir.symLink(io, "../repo/src", shortcut, .{ .is_directory = true });
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, shortcut, false);
        defer matcher.deinit(allocator);
        try std.testing.expect(matcher.matchesSession(tests, &.{}, null));
        try std.testing.expect(!matcher.matchesSession(outside, &.{}, null));
        try std.testing.expect(clone.matchesSession(shortcut, &.{}, null));
    }
}

test "repo selectors traverse symlinks before parents and resolve missing paths lexically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outside/.git");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "repo/tests");
    try tmp.dir.symLink(io, "../repo/src", "outside/shortcut", .{ .is_directory = true });
    const outside = try tmp.dir.realPathFileAlloc(io, "outside", allocator);
    defer allocator.free(outside);
    const tests = try tmp.dir.realPathFileAlloc(io, "repo/tests", allocator);
    defer allocator.free(tests);
    const selector = try std.fs.path.join(allocator, &.{ outside, "shortcut/.." });
    defer allocator.free(selector);
    for ([_][]const u8{ selector, "outside/shortcut/.." }) |path| {
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, path, false);
        defer matcher.deinit(allocator);
        try std.testing.expect(matcher.matchesSession(tests, &.{}, null));
        try std.testing.expect(!matcher.matchesSession(outside, &.{}, null));
        try std.testing.expect(!hasWorktreeRoot(&matcher, outside));
        try std.testing.expect(!hasWorktreeRoot(&matcher, "outside"));
        try std.testing.expect(!hasWorktreeRoot(&matcher, path));
        try std.testing.expect(!matcher.matchesPath("outside"));
    }
    const missing = try resolveRepoPathAlloc(io, tmp.dir, allocator, "gone/../missing");
    defer allocator.free(missing);
    try std.testing.expectEqualStrings("missing", missing);
}

test "repo selectors propagate cancellation and allocation failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(
        error.OutOfMemory,
        resolveRepoPathAlloc(io, tmp.dir, std.testing.failing_allocator, "."),
    );
    const Probe = struct {
        fn cancel(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: []u8,
        ) std.Io.Dir.RealPathFileError!usize {
            return error.Canceled;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRealPathFile = Probe.cancel;
    const canceled = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    try std.testing.expectError(
        error.Canceled,
        RepoMatcher.init(canceled, tmp.dir, std.testing.allocator, "shortcut/..", false),
    );
}

test "repo selectors fall back to lexical paths when canonicalization fails uncanceled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    const Probe = struct {
        var failure: std.Io.Dir.RealPathFileError = error.Canceled;

        fn fail(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: []u8,
        ) std.Io.Dir.RealPathFileError!usize {
            return failure;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRealPathFile = Probe.fail;
    const failing = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    const failures = [_]std.Io.Dir.RealPathFileError{
        error.PermissionDenied,
        error.SymLinkLoop,
        error.NameTooLong,
    };
    for (failures) |kind| {
        Probe.failure = kind;
        const lexical = try resolveRepoPathAlloc(failing, tmp.dir, allocator, "gone/../repo/.");
        defer allocator.free(lexical);
        try std.testing.expectEqualStrings("repo", lexical);
        var matcher = try RepoMatcher.init(failing, tmp.dir, allocator, "repo/.", false);
        defer matcher.deinit(allocator);
        try std.testing.expectEqualStrings("repo", matcher.requested_root);
        try std.testing.expect(matcher.matchesPath("repo/src"));
        try std.testing.expect(!matcher.matchesPath("other"));
    }
    Probe.failure = error.Canceled;
    try std.testing.expectError(
        error.Canceled,
        resolveRepoPathAlloc(failing, tmp.dir, allocator, "repo"),
    );
    try std.testing.expectError(
        error.Canceled,
        RepoMatcher.init(failing, tmp.dir, allocator, "repo", false),
    );
}

test "verbatim repo matchers compare selector bytes without discovering a Git family" {
    const allocator = std.testing.allocator;
    const raw = "/alias/caf\xe9/../repo";
    var matcher = try RepoMatcher.initVerbatim(allocator, raw);
    defer matcher.deinit(allocator);
    try std.testing.expectEqualStrings(raw, matcher.requested_root);
    try std.testing.expect(matcher.exact_only and matcher.origin_cache == null);
    try std.testing.expectEqual(0, matcher.worktree_roots.items.len);
    try std.testing.expect(matcher.matchesSession(raw ++ "/pkg", &.{}, null));
    try std.testing.expect(!matcher.matchesSession("/alias/repo", &.{}, null));
}

fn hasWorktreeRoot(matcher: *const RepoMatcher, path: []const u8) bool {
    for (matcher.worktree_roots.items) |root| {
        if (std.mem.eql(u8, root, path)) return true;
    }
    return false;
}

fn expectAliasRecorded(
    dir: std.Io.Dir,
    selector: []const u8,
    alias: []const u8,
    recorded: []const u8,
) !void {
    const allocator = std.testing.allocator;
    var matcher = try RepoMatcher.init(std.testing.io, dir, allocator, selector, false);
    defer matcher.deinit(allocator);
    try std.testing.expect(hasWorktreeRoot(&matcher, alias));
    try std.testing.expect(!hasWorktreeRoot(&matcher, selector));
    try std.testing.expect(matcher.matchesPath(recorded));
    try std.testing.expect(matcher.matchesSession(recorded, &.{}, null));
}

test "repo selectors normalize lexical aliases before recording symlinked roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/workspace");
    try tmp.dir.createDirPath(io, "real/git-repo/.git");
    try tmp.dir.createDirPath(io, "real/git-repo/src");
    try tmp.dir.createDirPath(io, "real/git-repo/tests");
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const Case = struct { selector: []const u8, alias: []const u8, recorded: []const u8 };
    const cases = [_]Case{
        .{
            .selector = "link/workspace/.",
            .alias = "link/workspace",
            .recorded = "link/workspace/sub",
        },
        .{
            .selector = "link//workspace/./",
            .alias = "link/workspace",
            .recorded = "link/workspace/sub",
        },
        .{
            .selector = "link/git-repo/src/.",
            .alias = "link/git-repo",
            .recorded = "link/git-repo/tests",
        },
    };
    for (cases) |case| {
        try expectAliasRecorded(tmp.dir, case.selector, case.alias, case.recorded);
        const selector = try std.fs.path.join(allocator, &.{ base, case.selector });
        defer allocator.free(selector);
        const alias = try std.fs.path.join(allocator, &.{ base, case.alias });
        defer allocator.free(alias);
        const recorded = try std.fs.path.join(allocator, &.{ base, case.recorded });
        defer allocator.free(recorded);
        try expectAliasRecorded(tmp.dir, selector, alias, recorded);
    }
}

test "Git pointer files honor the 4095, 4096 and 4097 byte boundaries independently" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const linked = "main/.git/worktrees/topic";
    try tmp.dir.createDirPath(io, linked);
    try tmp.dir.createDirPath(io, "topic");
    const common = try tmp.dir.realPathFileAlloc(io, "main/.git", allocator);
    defer allocator.free(common);
    const topic = try tmp.dir.realPathFileAlloc(io, "topic", allocator);
    defer allocator.free(topic);
    const pointers = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "topic/.git", .data = "gitdir: ../" ++ linked },
        .{ .path = linked ++ "/commondir", .data = "../.." },
        .{ .path = linked ++ "/gitdir", .data = "../../../../topic/.git" },
    };
    for (pointers) |pointer| {
        try tmp.dir.writeFile(io, .{ .sub_path = pointer.path, .data = pointer.data });
    }
    const limit = gitdir_file_bytes_max;
    for (pointers) |pointer| {
        var padded: [limit + 1]u8 = @splat('\n');
        @memcpy(padded[0..pointer.data.len], pointer.data);
        for ([_]u32{ limit - 1, limit, limit + 1 }) |size| {
            try tmp.dir.writeFile(io, .{ .sub_path = pointer.path, .data = padded[0..size] });
            if (std.mem.eql(u8, pointer.path, linked ++ "/gitdir")) {
                var main = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
                defer main.deinit(allocator);
                try std.testing.expectEqual(size <= limit, main.matchesPath(topic));
            } else {
                var wt = try RepoMatcher.init(io, tmp.dir, allocator, topic, false);
                defer wt.deinit(allocator);
                const linked_to_main = std.mem.eql(u8, wt.git_common_dir orelse "", common);
                try std.testing.expectEqual(size <= limit, linked_to_main);
            }
        }
        try tmp.dir.writeFile(io, .{ .sub_path = pointer.path, .data = pointer.data });
    }
}

test "checkout discovery honors the ancestor depth limit at 63, 64, and 65 levels" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit = ancestor_depth_max;
    var deepest: [1 + 2 * limit]u8 = undefined;
    deepest[0] = 'r';
    for (0..limit) |level| {
        deepest[1 + 2 * level] = '/';
        deepest[2 + 2 * level] = 'd';
    }
    try tmp.dir.createDirPath(io, &deepest);
    try tmp.dir.createDirPath(io, "r/.git");
    for ([_]u32{ limit - 1, limit, limit + 1 }) |levels| {
        const path = deepest[0 .. 1 + 2 * (levels - 1)];
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, path, false);
        defer matcher.deinit(allocator);
        try std.testing.expectEqual(levels <= limit, matcher.git_common_dir != null);
        const found = try findCheckout(io, tmp.dir, allocator, path, limit);
        defer if (found) |checkout| allocator.free(checkout.common);
        try std.testing.expectEqual(levels <= limit, found != null);
        if (found) |checkout| try std.testing.expectEqualStrings("r", checkout.root);
    }
}

fn writeMissingWorktreePointer(io: std.Io, dir: std.Io.Dir, index: u32) !void {
    var entry_buffer: [64]u8 = undefined;
    const entry = try std.fmt.bufPrint(&entry_buffer, "main/.git/worktrees/w{d}", .{index});
    try dir.createDirPath(io, entry);
    var pointer_buffer: [80]u8 = undefined;
    const pointer = try std.fmt.bufPrint(&pointer_buffer, "{s}/gitdir", .{entry});
    var data_buffer: [64]u8 = undefined;
    const data = try std.fmt.bufPrint(&data_buffer, "../../../../gone-{d}/.git\n", .{index});
    try dir.writeFile(io, .{ .sub_path = pointer, .data = data });
}

test "worktree discovery honors the entry limit at 511, 512, and 513 worktrees" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git");
    var bare = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    const base_roots = bare.worktree_roots.items.len;
    bare.deinit(allocator);
    const limit = worktrees_max;
    var written: u32 = 0;
    for ([_]u32{ limit - 1, limit, limit + 1 }) |count| {
        while (written < count) : (written += 1) {
            try writeMissingWorktreePointer(io, tmp.dir, written);
        }
        var matcher = try RepoMatcher.init(io, tmp.dir, allocator, "main", false);
        defer matcher.deinit(allocator);
        const discovered = matcher.worktree_roots.items.len - base_roots;
        try std.testing.expectEqual(@min(count, limit), discovered);
    }
}

test "recorded parent-traversal paths resolve before matching enclosing Git roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "checkout/.git");
    try tmp.dir.createDirPath(io, "checkout/apps/seq");
    const root = try tmp.dir.realPathFileAlloc(io, "checkout", allocator);
    defer allocator.free(root);
    const app = try tmp.dir.realPathFileAlloc(io, "checkout/apps/seq", allocator);
    defer allocator.free(app);
    var matcher = try RepoMatcher.init(io, tmp.dir, allocator, app, false);
    defer matcher.deinit(allocator);
    const escape = try std.mem.concat(allocator, u8, &.{ root, "/../outside" });
    defer allocator.free(escape);
    const inside = try std.mem.concat(allocator, u8, &.{ root, "/apps/../apps/seq" });
    defer allocator.free(inside);
    try std.testing.expect(!matcher.matchesSession(escape, &.{}, null));
    try std.testing.expect(matcher.matchesSession(inside, &.{}, null));
}

test "Git pointers traverse symlinks before parent segments and keep trailing spaces" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store/admin");
    try tmp.dir.createDirPath(io, "storage/subdir");
    try tmp.dir.createDirPath(io, "storage/admin");
    try tmp.dir.createDirPath(io, "storage/admin ");
    try tmp.dir.createDirPath(io, "wt-link");
    try tmp.dir.createDirPath(io, "wt-space");
    try tmp.dir.symLink(io, "../storage/subdir", "store/link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const link_target = try std.fmt.allocPrint(allocator, "gitdir: {s}/store/link/../admin\n", .{
        base,
    });
    defer allocator.free(link_target);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt-link/.git", .data = link_target });
    try tmp.dir.writeFile(io, .{
        .sub_path = "wt-space/.git",
        .data = "gitdir: ../storage/admin \n",
    });
    const phys_admin = try tmp.dir.realPathFileAlloc(io, "storage/admin", allocator);
    defer allocator.free(phys_admin);
    const space_admin = try tmp.dir.realPathFileAlloc(io, "storage/admin ", allocator);
    defer allocator.free(space_admin);
    var m_link = try RepoMatcher.init(io, tmp.dir, allocator, "wt-link", false);
    defer m_link.deinit(allocator);
    try std.testing.expectEqualStrings(phys_admin, m_link.git_common_dir.?);
    var m_space = try RepoMatcher.init(io, tmp.dir, allocator, "wt-space", false);
    defer m_space.deinit(allocator);
    try std.testing.expectEqualStrings(space_admin, m_space.git_common_dir.?);
}
