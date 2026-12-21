const std = @import("std");
const durable_store = @import("durable_store");

pub fn fromDirectory(fs: durable_store.Fs, path: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = fs.directory().realPathFile(fs.io, ".", &buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return path,
    };
    if (path.len <= len + 1 or path[len] != std.fs.path.sep) return path;
    if (!std.mem.eql(u8, path[0..len], buf[0..len])) return path;
    const suffix = path[len + 1 ..];
    var components = std.mem.splitScalar(u8, suffix, std.fs.path.sep);
    while (components.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return path;
    }
    return suffix;
}

fn environmentValue(
    environment: *const std.process.Environ.Map,
    key: []const u8,
) ?[]const u8 {
    const value = environment.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

pub fn expandHomePathAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    path: []const u8,
) ![]u8 {
    if (std.mem.eql(u8, path, "~")) {
        const home = environmentValue(environment, "HOME") orelse
            return error.EnvironmentVariableNotFound;
        return allocator.dupe(u8, home);
    }
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = environmentValue(environment, "HOME") orelse
            return error.EnvironmentVariableNotFound;
        return std.fs.path.join(allocator, &.{ home, path[2..] });
    }
    return allocator.dupe(u8, path);
}

pub fn canonicalizeExistingAncestorAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) ![]u8 {
    var suffix: std.ArrayList([]const u8) = .empty;
    defer suffix.deinit(allocator);
    var current = path;
    for (0..path.len + 1) |_| {
        if (dir.realPathFileAlloc(io, current, allocator)) |real| {
            defer allocator.free(real);
            if (suffix.items.len == 0) return allocator.dupe(u8, real);
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(allocator);
            try parts.ensureTotalCapacity(allocator, suffix.items.len + 1);
            parts.appendAssumeCapacity(real);
            var idx = suffix.items.len;
            while (idx > 0) {
                idx -= 1;
                parts.appendAssumeCapacity(suffix.items[idx]);
            }
            return std.fs.path.join(allocator, parts.items);
        } else |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            error.FileNotFound, error.NotDir => {
                if (dir.statFile(io, current, .{ .follow_symlinks = false })) |_| {
                    return allocator.dupe(u8, path);
                } else |stat_err| switch (stat_err) {
                    error.Canceled => return stat_err,
                    error.FileNotFound, error.NotDir => {},
                    else => return allocator.dupe(u8, path),
                }
                const parent = std.fs.path.dirname(current) orelse
                    return allocator.dupe(u8, path);
                if (std.mem.eql(u8, parent, current)) return allocator.dupe(u8, path);
                try suffix.append(allocator, std.fs.path.basename(current));
                current = parent;
            },
            else => return allocator.dupe(u8, path),
        }
    }
    return allocator.dupe(u8, path);
}

const SeqCacheRoot = struct {
    base: []const u8,
    namespace: ?[]const u8,
};

fn seqCacheRoot(environment: *const std.process.Environ.Map) ?SeqCacheRoot {
    if (environmentValue(environment, "SEQ_CACHE_DIR")) |value| {
        return .{ .base = value, .namespace = null };
    }
    if (environmentValue(environment, "XDG_CACHE_HOME")) |value| {
        return .{ .base = value, .namespace = "seq" };
    }
    if (environmentValue(environment, "HOME")) |value| {
        return .{ .base = value, .namespace = ".cache/seq" };
    }
    return null;
}

pub fn seqSubdirAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    leaf: []const u8,
) !?[]u8 {
    const root = seqCacheRoot(environment) orelse return null;
    const expanded_base = expandHomePathAlloc(allocator, environment, root.base) catch |err|
        switch (err) {
            error.OutOfMemory => return err,
            error.EnvironmentVariableNotFound => return null,
        };
    defer allocator.free(expanded_base);
    const namespace = root.namespace orelse ".";
    const resolved = if (std.fs.path.isAbsolute(expanded_base))
        try std.fs.path.resolve(allocator, &.{ expanded_base, namespace })
    else blk: {
        const cwd = dir.realPathFileAlloc(io, ".", allocator) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return null,
        };
        defer allocator.free(cwd);
        break :blk try std.fs.path.resolve(allocator, &.{ cwd, expanded_base, namespace });
    };
    defer allocator.free(resolved);
    const parent = try canonicalizeExistingAncestorAlloc(io, dir, allocator, resolved);
    defer allocator.free(parent);
    return try std.fs.path.join(allocator, &.{ parent, leaf });
}

test "cache roots resolve ancestor links but private leaves reject links without changing targets" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cache");
    try tmp.dir.symLink(io, "cache", "alias", .{ .is_directory = true });
    try tmp.dir.createDirPath(io, "target");
    try tmp.dir.setFilePermissions(io, "target", .fromMode(0o755), .{});
    var target = try tmp.dir.openDir(io, "target", .{ .iterate = true });
    defer target.close(io);
    const before = try target.stat(io);
    const fs = durable_store.Fs.init(io, tmp.dir);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SEQ_CACHE_DIR", "alias");
    inline for (.{ "index", "definitions" }) |leaf| {
        try tmp.dir.symLink(io, "../target", "cache/" ++ leaf, .{ .is_directory = true });
        const path = (try seqSubdirAlloc(io, tmp.dir, allocator, &env, leaf)).?;
        defer allocator.free(path);
        const relative = try fromDirectory(fs, path);
        try std.testing.expectEqualStrings("cache/" ++ leaf, relative);
        try std.testing.expectError(
            error.SymlinkComponent,
            durable_store.PrivateDirectory.open(fs, relative, .create),
        );
        try std.testing.expectEqual(before.permissions, (try target.stat(io)).permissions);
        var iterator = target.iterate();
        try std.testing.expect(try iterator.next(io) == null);
    }
}

test "cache path uses only direct descendants of the supplied directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = durable_store.Fs.init(io, tmp.dir);
    const allocator = std.testing.allocator;
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const tails = [_][]const u8{
        "/cache/index", "/../cache", "/./cache", "-other/cache", "//cache",
    };
    for (tails, 0..) |tail, i| {
        const path = try std.mem.concat(allocator, u8, &.{ base, tail });
        defer allocator.free(path);
        const expected = if (i == 0) "cache/index" else path;
        try std.testing.expectEqualStrings(expected, try fromDirectory(fs, path));
    }
}
