const std = @import("std");
const builtin = @import("builtin");
const trace_core = @import("trace_core");
const opencode_adapter = @import("opencode_adapter.zig");
pub const simulation = @import("parallel_simulation.zig");

pub const workers_max: usize = 8;
pub const worker_descriptors_max: usize = 16;

pub const Feed = enum { next, stop };
pub const Extent = enum { exhaustive, stoppable };
pub const Adoption = enum { next, stop, replay };

pub fn canParallelize(io: std.Io, allocator: std.mem.Allocator, count: usize) bool {
    if (count < 2) return false;
    if (comptime builtin.is_test) {
        if (allocator.vtable != std.testing.allocator.vtable) return false;
        if (simulation.owns(io)) return true;
    }
    return io.vtable == comptime std.Io.Threaded.io(undefined).vtable;
}

pub fn workerAllocator(fallback: std.mem.Allocator) std.mem.Allocator {
    return if (comptime builtin.is_test) fallback else std.heap.smp_allocator;
}

pub fn ownsWorkerMemory(allocator: std.mem.Allocator) bool {
    return builtin.is_test or allocator.vtable == std.heap.smp_allocator.vtable;
}

fn workerCount(count: usize, limit: usize) usize {
    const cpus = std.Thread.getCpuCount() catch return 0;
    const wanted = @min(count, @max(2, @min(cpus, limit)));
    const provisioned = freeDescriptors(wanted * worker_descriptors_max) / worker_descriptors_max;
    return if (provisioned < 2) 0 else provisioned;
}

/// Counts descriptors this process could still open, up to `needed`, without opening any.
fn freeDescriptors(needed: usize) usize {
    if (comptime builtin.os.tag == .windows) return needed;
    const limit = std.posix.getrlimit(.NOFILE) catch return 0;
    var free: usize = 0;
    var fd: std.posix.fd_t = 0;
    while (free < needed and fd < limit.cur and fd < std.math.maxInt(std.posix.fd_t)) : (fd += 1) {
        if (std.c.fcntl(fd, std.c.F.GETFD) < 0) free += 1;
    }
    return free;
}

pub fn Slot(comptime Result: type) type {
    return union(enum) { abstained, exhausted, ready: Result };
}

fn failedSlot(comptime Result: type, err: anyerror) Slot(Result) {
    return switch (err) {
        error.OutOfMemory,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => .exhausted,
        else => .abstained,
    };
}

var fan_out_active = std.atomic.Value(bool).init(false);

pub fn speculate(
    comptime Result: type,
    io: std.Io,
    slots: []Slot(Result),
    context: anytype,
    comptime work: fn (@TypeOf(context), usize) anyerror!Result,
) std.Io.Cancelable!usize {
    return speculateLimited(Result, io, workers_max, slots, context, work);
}

pub fn speculateLimited(
    comptime Result: type,
    io: std.Io,
    limit: usize,
    slots: []Slot(Result),
    context: anytype,
    comptime work: fn (@TypeOf(context), usize) anyerror!Result,
) std.Io.Cancelable!usize {
    const Shared = struct {
        next: std.atomic.Value(usize) = .init(0),
        slots: []Slot(Result),
        context: @TypeOf(context),

        fn run(self: *@This()) std.Io.Cancelable!void {
            for (0..self.slots.len) |_| {
                const index = self.next.fetchAdd(1, .monotonic);
                if (index >= self.slots.len) return;
                self.slots[index] = if (work(self.context, index)) |result|
                    .{ .ready = result }
                else |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => failedSlot(Result, err),
                };
            }
        }
    };
    if (fan_out_active.swap(true, .acquire)) return 0;
    defer fan_out_active.store(false, .release);
    var shared = Shared{ .slots = slots, .context = context };
    var group: std.Io.Group = .init;
    var started: usize = 0;
    for (0..workerCount(slots.len, limit)) |_| {
        group.concurrent(io, Shared.run, .{&shared}) catch break;
        started += 1;
    }
    try group.await(io);
    return started;
}

pub fn ordered(
    io: std.Io,
    allocator: std.mem.Allocator,
    count: usize,
    extent: Extent,
    step: anytype,
) !void {
    const Step = @typeInfo(@TypeOf(step)).pointer.child;
    var needed_bytes: usize = 0;
    var speculating = canParallelize(io, allocator, count);
    var index: usize = 0;
    while (index < count) {
        const offered = @min(count - index, Step.window_max);
        const allowance = switch (extent) {
            .exhaustive => window_bytes_max,
            .stoppable => @min(needed_bytes, window_bytes_max),
        };
        const window: Window = if (speculating)
            try step.window(index, offered, allowance)
        else
            .{ .items = 0 };
        const width = window.count();
        std.debug.assert(width <= offered);
        needed_bytes +|= window.bytes();
        if (width < 2) {
            if (try step.direct(index) == .stop) {
                std.debug.assert(extent == .stoppable);
                return;
            }
            index += 1;
            continue;
        }
        const progress = try runWindow(Step, io, allocator, index, &window, step);
        std.debug.assert(progress.consumed > 0);
        if (progress.stopped) {
            std.debug.assert(extent == .stoppable);
            return;
        }
        index += progress.consumed;
        speculating = progress.workers != 0;
    }
}

const WindowProgress = struct { consumed: usize, workers: usize, stopped: bool };

fn runWindow(
    comptime Step: type,
    io: std.Io,
    allocator: std.mem.Allocator,
    first: usize,
    window: *const Window,
    step: *Step,
) !WindowProgress {
    const Context = struct {
        step: *const Step,
        allocator: std.mem.Allocator,
        first: usize,
        window: *const Window,

        fn work(self: @This(), offset: usize) anyerror!Step.Result {
            const limit = self.window.limit(offset);
            return self.step.speculate(self.allocator, self.first + offset, limit);
        }
    };
    const work_allocator = workerAllocator(allocator);
    var storage: [Step.window_max]Slot(Step.Result) = @splat(.abstained);
    const width = window.count();
    const slots = storage[0..width];
    defer releaseSlots(Step, work_allocator, slots);
    const limit = if (@hasDecl(Step, "workersMax"))
        step.workersMax(first, width)
    else
        workers_max;
    const workers = try speculateLimited(Step.Result, io, limit, slots, Context{
        .step = step,
        .allocator = work_allocator,
        .first = first,
        .window = window,
    }, Context.work);
    for (slots, 0..) |*slot, offset| {
        const index = first + offset;
        const exhausted = slot.* == .exhausted;
        if (exhausted) releaseSlots(Step, work_allocator, slots);
        const adoption: Adoption = switch (slot.*) {
            .ready => |*result| try step.adopt(index, result),
            .abstained, .exhausted => .replay,
        };
        if (adoption == .replay) releaseSlots(Step, work_allocator, slots[offset..][0..1]);
        const feed: Feed = switch (adoption) {
            .next => .next,
            .stop => .stop,
            .replay => try step.direct(index),
        };
        if (feed == .stop or exhausted) return .{
            .consumed = offset + 1,
            .workers = workers,
            .stopped = feed == .stop,
        };
        const consumed = offset + 1;
        if (consumed % release_batch == 0 or consumed == width) {
            const batch = slots[offset - offset % release_batch .. consumed];
            try releaseOnWorkers(Step, io, work_allocator, limit, batch);
        }
    }
    return .{ .consumed = width, .workers = workers, .stopped = false };
}

/// Consumed results wait for at most this many others before their memory is freed.
const release_batch: usize = workers_max;

/// The allocator keeps freed blocks for the thread that frees them, so results freed by their
/// consumer would leave every later window to map its memory anew.
fn releaseOnWorkers(
    comptime Step: type,
    io: std.Io,
    allocator: std.mem.Allocator,
    limit: usize,
    slots: []Slot(Step.Result),
) !void {
    const Context = struct {
        allocator: std.mem.Allocator,
        slots: []Slot(Step.Result),

        fn work(self: @This(), index: usize) anyerror!void {
            releaseSlots(Step, self.allocator, self.slots[index..][0..1]);
        }
    };
    var released: [release_batch]Slot(void) = @splat(.abstained);
    _ = try speculateLimited(void, io, limit, released[0..slots.len], Context{
        .allocator = allocator,
        .slots = slots,
    }, Context.work);
}

fn releaseSlots(
    comptime Step: type,
    allocator: std.mem.Allocator,
    slots: []Slot(Step.Result),
) void {
    for (slots) |*slot| {
        switch (slot.*) {
            .ready => |*result| Step.discard(allocator, result),
            .abstained, .exhausted => {},
        }
        slot.* = .abstained;
    }
}

const window_bytes_max: usize = 512 * 1024 * 1024;
const decoded_estimate_ratio: usize = 8;
const decoded_estimate_min: usize = 4 * 1024 * 1024;

pub const Window = union(enum) {
    items: usize,
    transcripts: TranscriptWindow,

    fn count(self: *const Window) usize {
        return switch (self.*) {
            .items => |items| items,
            .transcripts => |*transcripts| transcripts.count,
        };
    }

    fn bytes(self: *const Window) usize {
        return switch (self.*) {
            .items => 0,
            .transcripts => |*transcripts| if (transcripts.count < 2)
                transcripts.first_bytes
            else
                transcripts.reserved_bytes,
        };
    }

    fn limit(self: *const Window, offset: usize) usize {
        return switch (self.*) {
            .items => std.math.maxInt(usize),
            .transcripts => |*transcripts| transcripts.limits[0..transcripts.count][offset],
        };
    }
};

pub const TranscriptWindow = struct {
    pub const max: usize = 64;

    count: usize = 0,
    count_min: usize = 0,
    bound: usize,
    first_bytes: usize = 0,
    reserved_bytes: usize = 0,
    limits: [max]usize = undefined,

    pub fn plan(
        io: std.Io,
        dir: std.Io.Dir,
        paths: []const []const u8,
        budget: usize,
        allowance: usize,
    ) !Window {
        var self = TranscriptWindow{ .bound = @min(budget, allowance) };
        for (paths) |path| if (!try self.admit(io, dir, path, budget)) break;
        return .{ .transcripts = self };
    }

    pub fn admit(
        self: *TranscriptWindow,
        io: std.Io,
        dir: std.Io.Dir,
        path: []const u8,
        plain_limit: usize,
    ) !bool {
        if (opencode_adapter.recognizes(path)) return false;
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err|
            return if (err == error.Canceled) error.Canceled else false;
        const size = std.math.cast(usize, stat.size) orelse return false;
        const compressed = trace_core.SessionInput.isCompressed(path);
        const reserved = if (compressed)
            @max(decoded_estimate_min, size *| decoded_estimate_ratio)
        else
            size;
        if (self.count == 0) self.first_bytes = reserved;
        const fits = reserved <= self.bound -| self.reserved_bytes;
        if (!fits and self.count >= self.count_min) return false;
        self.reserved_bytes +|= reserved;
        self.limits[self.count] = if (compressed) reserved else plain_limit;
        self.count += 1;
        return true;
    }
};
