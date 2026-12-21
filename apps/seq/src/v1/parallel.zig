const std = @import("std");
const builtin = @import("builtin");

pub const max_workers: usize = 8;

pub fn canParallelize(io: std.Io, allocator: std.mem.Allocator, count: usize) bool {
    if (count < 2) return false;
    const threaded_open = comptime std.Io.Threaded.io(undefined).vtable.dirOpenFile;
    if (io.vtable.dirOpenFile != threaded_open) return false;
    if (comptime builtin.is_test) {
        if (allocator.vtable != std.testing.allocator.vtable) return false;
    }
    return true;
}

pub fn workerAllocator(fallback: std.mem.Allocator) std.mem.Allocator {
    return if (comptime builtin.is_test) fallback else std.heap.smp_allocator;
}

pub fn sameAllocator(a: std.mem.Allocator, b: std.mem.Allocator) bool {
    return a.vtable == b.vtable and a.ptr == b.ptr;
}

pub fn workerCount(io: std.Io, allocator: std.mem.Allocator, count: usize) usize {
    if (!canParallelize(io, allocator, count)) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    const capped = @min(cpus, max_workers);
    return @max(@as(usize, 1), @min(count, capped));
}

pub fn runIndexed(
    io: std.Io,
    allocator: std.mem.Allocator,
    count: usize,
    ctx: anytype,
    comptime workFn: fn (@TypeOf(ctx), usize) void,
) void {
    const workers = workerCount(io, allocator, count);
    if (workers <= 1) {
        for (0..count) |index| workFn(ctx, index);
        return;
    }
    const Shared = struct {
        next: std.atomic.Value(usize),
        limit: usize,
        context: @TypeOf(ctx),

        fn run(self: *@This()) void {
            for (0..self.limit) |_| {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= self.limit) return;
                workFn(self.context, idx);
            }
        }
    };
    var shared = Shared{
        .next = std.atomic.Value(usize).init(0),
        .limit = count,
        .context = ctx,
    };
    var threads: [max_workers - 1]?std.Thread = @splat(null);
    defer for (&threads) |*slot| {
        if (slot.*) |thread| thread.join();
    };
    const spawn_count = workers - 1;
    for (0..spawn_count) |slot| {
        threads[slot] = std.Thread.spawn(.{}, Shared.run, .{&shared}) catch break;
    }
    shared.run();
}

test "runIndexed executes every index exactly once in parallel" {
    const count: usize = 64;
    var results: [count]usize = @splat(0);
    const Ctx = struct {
        out: []usize,
        fn work(self: @This(), idx: usize) void {
            self.out[idx] = idx * 3 + 1;
        }
    };
    runIndexed(std.testing.io, std.testing.allocator, count, Ctx{ .out = &results }, Ctx.work);
    for (results, 0..) |val, idx| {
        try std.testing.expectEqual(idx * 3 + 1, val);
    }
}

test "canParallelize guards small counts and non-testing allocators" {
    try std.testing.expect(!canParallelize(std.testing.io, std.testing.allocator, 0));
    try std.testing.expect(!canParallelize(std.testing.io, std.testing.allocator, 1));
    try std.testing.expect(canParallelize(std.testing.io, std.testing.allocator, 2));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    try std.testing.expect(!canParallelize(std.testing.io, failing.allocator(), 8));
}
