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
