const std = @import("std");

pub const max_workers: usize = 8;

pub fn workerCount(item_count: usize, min_items_per_worker: usize) usize {
    const threshold = @max(min_items_per_worker, 1);
    if (item_count < threshold * 2) return 1;
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const bounded_cpus = @min(@max(cpu_count, 1), max_workers);
    const needed = item_count / threshold;
    return @min(bounded_cpus, @max(needed, 1));
}

const JobFn = *const fn (
    worker_index: usize,
    start: usize,
    end: usize,
    ctx: *const anyopaque,
) void;

pub const LockedAllocator = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    child: std.mem.Allocator,

    pub fn init(io: std.Io, child: std.mem.Allocator) LockedAllocator {
        return .{ .io = io, .child = child };
    }

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const Pool = struct {
    io: std.Io,
    threads: [max_workers - 1]?std.Thread = @splat(null),
    spawned: usize = 0,
    generation: std.atomic.Value(u32) = .init(0),
    remaining_workers: std.atomic.Value(u32) = .init(0),
    shutdown: std.atomic.Value(bool) = .init(false),
    next_index: std.atomic.Value(usize) = .init(0),
    active_workers: usize = 1,
    total_items: usize = 0,
    chunk_size: usize = 1,
    job_ctx: ?*const anyopaque = null,
    job_fn: ?JobFn = null,

    pub fn init(io: std.Io) Pool {
        return .{ .io = io };
    }

    pub fn deinit(self: *Pool) void {
        if (self.spawned == 0) return;
        self.shutdown.store(true, .release);
        _ = self.generation.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.generation.raw, @intCast(self.spawned));
        for (self.threads[0..self.spawned]) |maybe_thread| {
            if (maybe_thread) |thread| thread.join();
        }
        self.spawned = 0;
        self.threads = @splat(null);
    }

    pub fn runChunks(
        self: *Pool,
        item_count: usize,
        chunk_size: usize,
        workers: usize,
        context: anytype,
        comptime run_fn: fn (
            worker_index: usize,
            start: usize,
            end: usize,
            ctx: @TypeOf(context),
        ) void,
    ) void {
        if (item_count == 0) return;
        std.debug.assert(workers >= 1 and workers <= max_workers);
        if (workers <= 1) {
            run_fn(0, 0, item_count, context);
            return;
        }
        self.ensureWorkers(workers - 1);
        if (self.spawned == 0) {
            run_fn(0, 0, item_count, context);
            return;
        }
        const Ctx = @TypeOf(context);
        const Adapter = struct {
            fn call(
                worker_index: usize,
                start: usize,
                end: usize,
                raw: *const anyopaque,
            ) void {
                const ptr: *const Ctx = @ptrCast(@alignCast(raw));
                run_fn(worker_index, start, end, ptr.*);
            }
        };
        self.next_index.store(0, .monotonic);
        self.active_workers = @min(workers, self.spawned + 1);
        self.total_items = item_count;
        self.chunk_size = @max(chunk_size, 1);
        self.job_ctx = @ptrCast(&context);
        self.job_fn = Adapter.call;
        self.remaining_workers.store(@intCast(self.spawned), .release);
        _ = self.generation.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.generation.raw, @intCast(self.spawned));
        self.executeChunks(0);
        self.waitWorkersDone();
    }

    fn ensureWorkers(self: *Pool, desired: usize) void {
        const capped = @min(desired, max_workers - 1);
        const initial_gen = self.generation.load(.acquire);
        while (self.spawned < capped) {
            const worker_index = self.spawned + 1;
            const thread = std.Thread.spawn(
                .{},
                workerLoop,
                .{ self, worker_index, initial_gen },
            ) catch return;
            self.threads[self.spawned] = thread;
            self.spawned += 1;
        }
    }

    fn executeChunks(self: *Pool, worker_index: usize) void {
        const func = self.job_fn.?;
        const ctx = self.job_ctx.?;
        const total = self.total_items;
        const step = self.chunk_size;
        var claimed: usize = 0;
        while (claimed <= total) : (claimed += step) {
            const start = self.next_index.fetchAdd(step, .monotonic);
            if (start >= total) return;
            const end = @min(start + step, total);
            func(worker_index, start, end, ctx);
        }
    }

    fn waitWorkersDone(self: *Pool) void {
        var spins: usize = 0;
        while (spins < 64) : (spins += 1) {
            if (self.remaining_workers.load(.acquire) == 0) return;
            std.atomic.spinLoopHint();
        }
        var rem = self.remaining_workers.load(.acquire);
        while (rem != 0) : (rem = self.remaining_workers.load(.acquire)) {
            self.io.futexWaitUncancelable(u32, &self.remaining_workers.raw, rem);
        }
    }

    fn workerLoop(self: *Pool, worker_index: usize, initial_gen: u32) void {
        var seen_gen = initial_gen;
        while (!self.shutdown.load(.acquire)) {
            const gen = self.waitForGeneration(seen_gen);
            if (self.shutdown.load(.acquire)) return;
            if (gen == seen_gen) continue;
            seen_gen = gen;
            if (worker_index < self.active_workers) {
                self.executeChunks(worker_index);
            }
            if (self.remaining_workers.fetchSub(1, .acq_rel) == 1) {
                self.io.futexWake(u32, &self.remaining_workers.raw, 1);
            }
        }
    }

    fn waitForGeneration(self: *Pool, seen_gen: u32) u32 {
        var spins: usize = 0;
        while (spins < 64) : (spins += 1) {
            const gen = self.generation.load(.acquire);
            if (gen != seen_gen or self.shutdown.load(.acquire)) return gen;
            std.atomic.spinLoopHint();
        }
        var gen = self.generation.load(.acquire);
        while (gen == seen_gen and
            !self.shutdown.load(.acquire)) : (gen = self.generation.load(.acquire))
        {
            self.io.futexWaitUncancelable(u32, &self.generation.raw, seen_gen);
        }
        return gen;
    }
};

test "parallel Pool visits every item across repeated batches" {
    var pool = Pool.init(std.testing.io);
    defer pool.deinit();
    const sizes = [_]usize{ 0, 1, 7, 32, 129, 513, 257 };
    for (sizes) |count| {
        const marks = try std.testing.allocator.alloc(usize, count);
        defer std.testing.allocator.free(marks);
        @memset(marks, 0);
        const Ctx = struct {
            slots: []usize,
        };
        const ctx: Ctx = .{ .slots = marks };
        const workers = workerCount(count, 16);
        pool.runChunks(count, 8, workers, ctx, struct {
            fn call(_: usize, start: usize, end: usize, c: Ctx) void {
                for (start..end) |i| c.slots[i] += i + 1;
            }
        }.call);
        for (marks, 0..) |val, i| {
            try std.testing.expectEqual(i + 1, val);
        }
    }
}

test "parallel Pool bounds worker_index strictly below requested workers on shrinking batches" {
    var pool = Pool.init(std.testing.io);
    defer pool.deinit();
    const Ctx = struct {
        limit: usize,
        out_of_bounds: *std.atomic.Value(usize),
        slots: []usize,
    };
    const batches = [_]usize{ 4, 2, 3, 2, 1 };
    var oob = std.atomic.Value(usize).init(0);
    for (batches) |requested| {
        const count: usize = 256;
        const marks = try std.testing.allocator.alloc(usize, count);
        defer std.testing.allocator.free(marks);
        @memset(marks, 0);
        const ctx: Ctx = .{
            .limit = requested,
            .out_of_bounds = &oob,
            .slots = marks,
        };
        pool.runChunks(count, 4, requested, ctx, struct {
            fn call(worker_index: usize, start: usize, end: usize, c: Ctx) void {
                if (worker_index >= c.limit) {
                    _ = c.out_of_bounds.fetchAdd(1, .monotonic);
                }
                for (start..end) |i| c.slots[i] += i + 1;
            }
        }.call);
        try std.testing.expectEqual(@as(usize, 0), oob.load(.acquire));
        for (marks, 0..) |val, i| {
            try std.testing.expectEqual(i + 1, val);
        }
    }
}
