const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

const slot_bytes: usize = 256 * 1024;
const slots_max: usize = 4;
/// Below this size a helper thread costs more than the hashing it moves.
pub const inline_bytes_max: usize = 1024 * 1024;

/// Hashes one ordered byte stream, moving the work to a helper thread once the
/// stream is large. The digest never depends on whether a helper was available.
pub const BackgroundSha256 = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    hasher: Sha256 = .init(.{}),
    bytes_seen: usize = 0,
    lane: ?*Lane = null,
    inline_only: bool = false,

    pub fn init(io: std.Io, allocator: std.mem.Allocator) BackgroundSha256 {
        const threaded = io.vtable == comptime std.Io.Threaded.io(undefined).vtable;
        return .{ .io = io, .allocator = allocator, .inline_only = !threaded };
    }

    pub fn deinit(self: *BackgroundSha256) void {
        _ = self.finish();
        self.* = undefined;
    }

    pub fn update(self: *BackgroundSha256, bytes: []const u8) !void {
        if (self.lane) |lane| return lane.append(bytes);
        self.hasher.update(bytes);
        self.bytes_seen +|= bytes.len;
        if (self.inline_only or self.bytes_seen < inline_bytes_max) return;
        self.lane = try Lane.start(self.io, self.allocator, self.hasher);
        self.inline_only = self.lane == null;
    }

    /// Joins the helper and returns the state covering every byte so far.
    pub fn finish(self: *BackgroundSha256) Sha256 {
        if (self.lane) |lane| {
            self.hasher = lane.finish();
            self.lane = null;
            self.inline_only = true;
        }
        return self.hasher;
    }
};

const Lane = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    hasher: Sha256,
    thread: std.Thread = undefined,
    fill: usize = 0,
    lengths: [slots_max]usize = @splat(0),
    published: std.atomic.Value(u32) = .init(0),
    consumed: std.atomic.Value(u32) = .init(0),
    slots: [slots_max][slot_bytes]u8 align(std.atomic.cache_line) = undefined,

    fn start(io: std.Io, allocator: std.mem.Allocator, hasher: Sha256) !?*Lane {
        const lane = try allocator.create(Lane);
        lane.* = .{ .io = io, .allocator = allocator, .hasher = hasher };
        lane.thread = std.Thread.spawn(.{}, run, .{lane}) catch {
            allocator.destroy(lane);
            return null;
        };
        return lane;
    }

    fn append(self: *Lane, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len != 0) {
            const slot = &self.slots[self.published.raw % slots_max];
            const count = @min(rest.len, slot_bytes - self.fill);
            @memcpy(slot[self.fill..][0..count], rest[0..count]);
            self.fill += count;
            rest = rest[count..];
            if (self.fill == slot_bytes) self.publish();
        }
    }

    /// Hands over the current slot, then waits until the next one is free.
    /// A slot shorter than `slot_bytes` ends the stream.
    fn publish(self: *Lane) void {
        const sequence = self.published.raw;
        self.lengths[sequence % slots_max] = self.fill;
        self.fill = 0;
        self.published.store(sequence +% 1, .release);
        self.io.futexWake(u32, &self.published.raw, 1);
        while (true) { // tiger: event-loop -- the lane always drains published slots.
            const consumed = self.consumed.load(.acquire);
            if (sequence +% 1 -% consumed < slots_max) return;
            self.io.futexWaitUncancelable(u32, &self.consumed.raw, consumed);
        }
    }

    fn finish(self: *Lane) Sha256 {
        std.debug.assert(self.fill < slot_bytes);
        self.publish();
        self.thread.join();
        const hasher = self.hasher;
        self.allocator.destroy(self);
        return hasher;
    }

    fn run(self: *Lane) void {
        var sequence: u32 = 0;
        // Keep the working state off the cache lines written by the producer.
        var hasher = self.hasher;
        defer self.hasher = hasher;
        // The owner always publishes a short final slot, which ends this loop.
        while (true) : (sequence +%= 1) { // tiger: event-loop
            while (self.published.load(.acquire) == sequence) {
                self.io.futexWaitUncancelable(u32, &self.published.raw, sequence);
            }
            const length = self.lengths[sequence % slots_max];
            hasher.update(self.slots[sequence % slots_max][0..length]);
            self.consumed.store(sequence +% 1, .release);
            self.io.futexWake(u32, &self.consumed.raw, 1);
            if (length < slot_bytes) return;
        }
    }
};

fn expectSameDigest(total: usize, step: usize) !void {
    const allocator = std.testing.allocator;
    const bytes = try allocator.alloc(u8, total);
    defer allocator.free(bytes);
    var prng = std.Random.DefaultPrng.init(total +% step);
    prng.random().bytes(bytes);
    var background = BackgroundSha256.init(std.testing.io, allocator);
    defer background.deinit();
    var start: usize = 0;
    while (start < total) : (start += step) {
        try background.update(bytes[start..@min(total, start + step)]);
    }
    var hasher = background.finish();
    var actual: [Sha256.digest_length]u8 = undefined;
    hasher.final(&actual);
    var expected: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "background digest matches a direct digest at every handoff boundary" {
    const lane_bytes = slot_bytes * slots_max;
    const totals = [_]usize{
        0,
        1,
        inline_bytes_max - 1,
        inline_bytes_max,
        inline_bytes_max + 1,
        inline_bytes_max + slot_bytes - 1,
        inline_bytes_max + slot_bytes,
        inline_bytes_max + slot_bytes + 1,
        inline_bytes_max + lane_bytes,
        inline_bytes_max + 3 * lane_bytes + 17,
    };
    for (totals) |total| {
        for ([_]usize{ 4099, slot_bytes, inline_bytes_max, 5 * slot_bytes + 3 }) |step| {
            try expectSameDigest(total, step);
        }
    }
}

test "background digest joins its helper when the stream is abandoned" {
    const bytes: [8192]u8 = @splat('x');
    var background = BackgroundSha256.init(std.testing.io, std.testing.allocator);
    defer background.deinit();
    for (0..2 * inline_bytes_max / bytes.len) |_| try background.update(&bytes);
    try std.testing.expect(background.lane != null or background.inline_only);
}
