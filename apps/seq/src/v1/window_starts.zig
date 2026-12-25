const std = @import("std");
const cache_path = @import("cache_path.zig");
const definition_core = @import("definition_core");
const durable_store = @import("durable_store");
const session_index = @import("session_index.zig");

const format_version: u16 = 1;
const entries_max: u32 = 100_000;
const path_bytes_max: u32 = 4096;
const limits = definition_core.cache.Limits{
    .max_payload_bytes = 32 * 1024 * 1024,
    .max_entry_bytes = 32 * 1024 * 1024 + definition_core.cache.header_bytes,
};
const leaf_name = "window-starts.bin";

/// The start of a transcript that a time window excluded, read from its own bytes alone.
/// The session index holds parsed transcripts only, so it never covers these.
pub const Start = struct {
    file_size: u64,
    mtime_ns: i128,
    start_ms: i64,
};

pub const WindowStarts = struct {
    entries: std.StringHashMapUnmanaged(Start) = .empty,
    /// Backs the keys that `load` decoded.
    payload: []u8 = &.{},
    added: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *WindowStarts, allocator: std.mem.Allocator) void {
        for (self.added.items) |path| allocator.free(path);
        self.added.deinit(allocator);
        self.entries.deinit(allocator);
        allocator.free(self.payload);
        self.* = undefined;
    }

    pub fn load(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cache_dir: []const u8,
        seq_version: []const u8,
    ) !WindowStarts {
        return loadStrict(io, dir, allocator, cache_dir, seq_version) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => .{},
        };
    }

    fn loadStrict(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cache_dir: []const u8,
        seq_version: []const u8,
    ) !WindowStarts {
        const fs = durable_store.Fs.init(io, dir);
        const path = try cache_path.fromDirectory(fs, cache_dir);
        var private = try durable_store.PrivateDirectory.open(fs, path, .read_only);
        defer private.deinit();
        var out = WindowStarts{};
        errdefer out.deinit(allocator);
        out.payload = try private.readAlloc(allocator, leaf_name, limits.max_entry_bytes);
        const key = cacheKey(seq_version);
        try out.decode(allocator, try definition_core.cache.decode(key, out.payload, limits));
        return out;
    }

    fn decode(self: *WindowStarts, allocator: std.mem.Allocator, payload: []const u8) !void {
        var decoder = definition_core.cache.Decoder.init(payload);
        if (try decoder.readU16() != format_version) return error.CacheFormatMismatch;
        const count = try decoder.readCount(entries_max);
        try self.entries.ensureTotalCapacity(allocator, @intCast(count));
        for (0..count) |_| {
            const path = try decoder.readFixed(try decoder.readCount(path_bytes_max));
            self.entries.putAssumeCapacity(path, .{
                .file_size = try decoder.readU64(),
                .mtime_ns = @bitCast(try decoder.readU128()),
                .start_ms = try decoder.readI64(),
            });
        }
        try decoder.finish();
    }

    pub fn save(
        self: *const WindowStarts,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cache_dir: []const u8,
        seq_version: []const u8,
    ) !void {
        const payload = try self.encode(allocator);
        defer allocator.free(payload);
        const fs = durable_store.Fs.init(io, dir);
        const path = try cache_path.fromDirectory(fs, cache_dir);
        var private = try durable_store.PrivateDirectory.open(fs, path, .create);
        defer private.deinit();
        const key = cacheKey(seq_version);
        const header = try definition_core.cache.encodeHeader(key, payload, limits);
        try private.replace(leaf_name, &.{ &header, payload });
    }

    fn encode(self: *const WindowStarts, allocator: std.mem.Allocator) ![]u8 {
        var encoder = definition_core.cache.Encoder.init(allocator, limits.max_payload_bytes);
        defer encoder.deinit();
        try encoder.writeU16(format_version);
        try encoder.writeCount(self.entries.count());
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            try encoder.writeBytes(entry.key_ptr.*);
            try encoder.writeU64(entry.value_ptr.file_size);
            try encoder.writeU128(@bitCast(entry.value_ptr.mtime_ns));
            try encoder.writeI64(entry.value_ptr.start_ms);
        }
        return encoder.toOwnedSlice();
    }

    pub fn isDirty(self: *const WindowStarts) bool {
        return self.added.items.len > 0;
    }

    pub fn get(
        self: *const WindowStarts,
        io: std.Io,
        dir: std.Io.Dir,
        path: []const u8,
        stat: std.Io.File.Stat,
    ) !?i64 {
        const start = self.entries.get(path) orelse return null;
        if (stat.kind != .file or start.file_size != stat.size) return null;
        if (start.mtime_ns != stat.mtime.nanoseconds) return null;
        if (!try session_index.isReadableFile(io, dir, path)) return null;
        return start.start_ms;
    }

    /// Relative paths change meaning with the working directory, so they are not kept.
    pub fn put(
        self: *WindowStarts,
        allocator: std.mem.Allocator,
        path: []const u8,
        start: Start,
    ) !void {
        if (path.len > path_bytes_max or !std.fs.path.isAbsolute(path)) return;
        // Deleted transcripts leave entries behind; starting over bounds them.
        if (self.entries.count() >= entries_max) self.entries.clearRetainingCapacity();
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try self.added.ensureUnusedCapacity(allocator, 1);
        const slot = try self.entries.getOrPut(allocator, owned);
        slot.key_ptr.* = owned;
        slot.value_ptr.* = start;
        self.added.appendAssumeCapacity(owned);
    }
};

fn cacheKey(seq_version: []const u8) [32]u8 {
    return definition_core.cache.key(&.{ "seq-window-starts/v1", seq_version });
}

test "window starts survive a save and hold only for the same readable bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "session.jsonl" });
    defer allocator.free(path);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "session.jsonl", .data = "{}\n" });
    const stat = try tmp.dir.statFile(io, "session.jsonl", .{});
    const start = Start{
        .file_size = stat.size,
        .mtime_ns = stat.mtime.nanoseconds,
        .start_ms = -7,
    };
    {
        var starts = WindowStarts{};
        defer starts.deinit(allocator);
        try starts.put(allocator, "session.jsonl", start);
        try std.testing.expect(!starts.isDirty());
        try starts.put(allocator, path, .{
            .file_size = 0,
            .mtime_ns = 0,
            .start_ms = 0,
        });
        try starts.put(allocator, path, start);
        try std.testing.expect(starts.isDirty());
        try starts.save(io, tmp.dir, allocator, cache_dir, "1");
    }
    var other = try WindowStarts.load(io, tmp.dir, allocator, cache_dir, "2");
    defer other.deinit(allocator);
    try std.testing.expectEqual(0, other.entries.count());
    var starts = try WindowStarts.load(io, tmp.dir, allocator, cache_dir, "1");
    defer starts.deinit(allocator);
    try std.testing.expect(!starts.isDirty());
    try std.testing.expectEqual(1, starts.entries.count());
    try std.testing.expectEqual(-7, try starts.get(io, tmp.dir, path, stat));
    var changed = stat;
    changed.size += 1;
    try std.testing.expectEqual(null, try starts.get(io, tmp.dir, path, changed));
    changed = stat;
    changed.mtime.nanoseconds += 1;
    try std.testing.expectEqual(null, try starts.get(io, tmp.dir, path, changed));
    try tmp.dir.deleteFile(io, "session.jsonl");
    try std.testing.expectEqual(null, try starts.get(io, tmp.dir, path, stat));
}

test "window starts reject every truncated payload" {
    const allocator = std.testing.allocator;
    var starts = WindowStarts{};
    defer starts.deinit(allocator);
    try starts.put(allocator, "/a", .{
        .file_size = 1,
        .mtime_ns = -1,
        .start_ms = 2,
    });
    const payload = try starts.encode(allocator);
    defer allocator.free(payload);
    for (0..payload.len) |length| {
        var decoded = WindowStarts{};
        defer decoded.deinit(allocator);
        const result = decoded.decode(allocator, payload[0..length]);
        try std.testing.expectError(error.CachePayloadTruncated, result);
    }
}
