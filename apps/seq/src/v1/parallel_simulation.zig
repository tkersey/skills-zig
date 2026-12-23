const std = @import("std");

const tasks_max: usize = 64;
const context_bytes_max: usize = 256;
const threaded = std.Io.Threaded.io(undefined).vtable;

pub fn owns(io: std.Io) bool {
    return io.vtable == &simulated_vtable;
}

const simulated_vtable: std.Io.VTable = table: {
    var result = threaded.*;
    result.groupConcurrent = groupConcurrent;
    result.groupAwait = groupAwait;
    result.recancel = recancel;
    result.checkCancel = checkCancel;
    result.futexWait = futexWait;
    result.futexWaitUncancelable = futexWaitUncancelable;
    result.dirOpenFile = dirOpenFile;
    result.dirStatFile = dirStatFile;
    result.dirOpenDir = dirOpenDir;
    result.fileReadPositional = fileReadPositional;
    break :table result;
};

var active: ?*Simulation = null;
threadlocal var current_task: ?*Task = null;

const Baton = struct {
    event: std.Io.Event = .unset,

    fn give(self: *Baton) void {
        self.event.set(std.testing.io);
    }

    fn take(self: *Baton) void {
        self.event.waitUncancelable(std.testing.io);
        self.event.reset();
    }
};

const CancelState = enum { none, pending, delivered };

const Task = struct {
    baton: Baton = .{},
    thread: std.Thread = undefined,
    group: *std.Io.Group,
    parent: ?*Task,
    start: *const fn (context: *const anyopaque) void,
    context: [context_bytes_max]u8 align(16) = undefined,
    cancel: CancelState = .none,
    waiting_on: ?*std.Io.Group = null,
    finished: bool = false,
    id: usize,
};

pub const EventKind = enum {
    spawn,
    spawn_refused,
    task_end,
    task_switch,
    fault,
    cancel_requested,
    cancel_delivered,
    recancel,
    lock_wait,
};

pub const Options = struct {
    refuse_spawn_percent: u8 = 0,
    fault_percent: u8 = 0,
    cancel_at_event: ?u64 = null,
};

pub const Simulation = struct {
    allocator: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    options: Options,
    tasks: std.ArrayList(*Task) = .empty,
    main_baton: Baton = .{},
    main_cancel: CancelState = .none,
    main_waiting_on: ?*std.Io.Group = null,
    coordinator_canceled: bool = false,
    events: u64 = 0,
    trace: std.hash.Wyhash = .init(0),
    counts: std.EnumArray(EventKind, usize) = .initFill(0),

    pub fn init(allocator: std.mem.Allocator, seed: u64, options: Options) Simulation {
        return .{
            .allocator = allocator,
            .prng = .init(seed),
            .options = options,
        };
    }

    pub fn enter(self: *Simulation) std.Io {
        std.debug.assert(active == null);
        active = self;
        return .{ .userdata = std.testing.io.userdata, .vtable = &simulated_vtable };
    }

    pub fn leave(self: *Simulation) void {
        std.debug.assert(active == self);
        active = null;
        for (self.tasks.items) |task| {
            std.debug.assert(task.finished);
            task.thread.join();
            self.allocator.destroy(task);
        }
        self.tasks.deinit(self.allocator);
        self.tasks = .empty;
    }

    pub fn traceDigest(self: *Simulation) u64 {
        return self.trace.final();
    }

    fn note(self: *Simulation, kind: EventKind, detail: u64) void {
        self.counts.getPtr(kind).* += 1;
        self.trace.update(std.mem.asBytes(&[_]u64{ @backingInt(kind), taskId(), detail }));
    }

    fn rolls(self: *Simulation, percent: u8) bool {
        if (percent == 0) return false;
        return self.prng.random().uintLessThan(u8, 100) < percent;
    }

    fn runnable(waiting_on: ?*std.Io.Group, tasks: []const *Task) bool {
        const group = waiting_on orelse return true;
        for (tasks) |task| if (task.group == group and !task.finished) return false;
        return true;
    }

    fn pick(self: *Simulation) ?*Task {
        var ready: [tasks_max + 1]?*Task = undefined;
        var count: usize = 0;
        if (runnable(self.main_waiting_on, self.tasks.items)) {
            ready[0] = null;
            count = 1;
        }
        for (self.tasks.items) |task| {
            if (task.finished or !runnable(task.waiting_on, self.tasks.items)) continue;
            ready[count] = task;
            count += 1;
        }
        std.debug.assert(count > 0);
        return ready[self.prng.random().uintLessThan(usize, count)];
    }

    fn pass(self: *Simulation) void {
        const mine = current_task;
        const next = self.pick();
        if (next == mine) return;
        self.note(.task_switch, if (next) |task| task.id else 0);
        const my_baton = if (mine) |task| &task.baton else &self.main_baton;
        const next_baton = if (next) |task| &task.baton else &self.main_baton;
        const retire = if (mine) |task| task.finished else false;
        next_baton.give();
        if (!retire) my_baton.take();
    }

    fn cancelState(self: *Simulation) *CancelState {
        return if (current_task) |task| &task.cancel else &self.main_cancel;
    }

    fn step(self: *Simulation) std.Io.Cancelable!void {
        self.events += 1;
        if (self.options.cancel_at_event) |at| if (self.events == at) {
            self.note(.cancel_requested, at);
            self.main_cancel = .pending;
            if (self.main_waiting_on) |group| self.cancelGroup(group);
        };
        self.pass();
        try self.deliver();
    }

    fn deliver(self: *Simulation) std.Io.Cancelable!void {
        const state = self.cancelState();
        if (state.* != .pending) return;
        state.* = .delivered;
        if (current_task == null) self.coordinator_canceled = true;
        self.note(.cancel_delivered, 0);
        return error.Canceled;
    }

    fn cancelGroup(self: *Simulation, group: *std.Io.Group) void {
        for (0..self.tasks.items.len) |_| {
            var changed = false;
            for (self.tasks.items) |task| {
                if (task.finished or task.cancel != .none) continue;
                const inherited = if (task.parent) |parent|
                    parent.cancel != .none and parent.waiting_on == task.group
                else
                    false;
                if (task.group != group and !inherited) continue;
                task.cancel = .pending;
                changed = true;
            }
            if (!changed) return;
        }
    }

    fn speculativeFault(self: *Simulation, path: []const u8) bool {
        if (current_task == null) return false;
        if (!std.mem.endsWith(u8, path, ".jsonl")) return false;
        if (!self.rolls(self.options.fault_percent)) return false;
        self.note(.fault, path.len);
        return true;
    }
};

fn taskId() u64 {
    return if (current_task) |task| task.id else 0;
}

fn runTask(task: *Task) void {
    current_task = task;
    task.baton.take();
    task.start(&task.context);
    const simulation = active.?;
    task.finished = true;
    simulation.note(.task_end, task.id);
    simulation.pass();
}

fn groupConcurrent(
    _: ?*anyopaque,
    group: *std.Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) std.Io.ConcurrentError!void {
    const simulation = active.?;
    if (simulation.rolls(simulation.options.refuse_spawn_percent)) {
        simulation.note(.spawn_refused, 0);
        return error.ConcurrencyUnavailable;
    }
    std.debug.assert(context.len <= context_bytes_max);
    std.debug.assert(context_alignment.toByteUnits() <= 16);
    for (simulation.tasks.items, 0..) |task, index| {
        if (!task.finished) continue;
        task.thread.join();
        simulation.allocator.destroy(task);
        _ = simulation.tasks.orderedRemove(index);
        break;
    }
    if (simulation.tasks.items.len == tasks_max) return error.ConcurrencyUnavailable;
    simulation.tasks.ensureUnusedCapacity(simulation.allocator, 1) catch
        return error.ConcurrencyUnavailable;
    const task = simulation.allocator.create(Task) catch return error.ConcurrencyUnavailable;
    task.* = .{
        .group = group,
        .parent = current_task,
        .start = start,
        .id = simulation.counts.get(.spawn) + 1,
    };
    @memcpy(task.context[0..context.len], context);
    task.thread = std.Thread.spawn(.{}, runTask, .{task}) catch {
        simulation.allocator.destroy(task);
        return error.ConcurrencyUnavailable;
    };
    simulation.tasks.appendAssumeCapacity(task);
    group.token.store(group, .release);
    simulation.note(.spawn, task.id);
}

fn groupAwait(
    _: ?*anyopaque,
    group: *std.Io.Group,
    _: *anyopaque,
) std.Io.Cancelable!void {
    const simulation = active.?;
    const waiting = if (current_task) |task| &task.waiting_on else &simulation.main_waiting_on;
    const state = simulation.cancelState();
    waiting.* = group;
    const canceled_before = state.* == .pending;
    if (canceled_before) simulation.cancelGroup(group);
    simulation.pass();
    waiting.* = null;
    group.token.store(null, .release);
    return simulation.deliver();
}

fn recancel(_: ?*anyopaque) void {
    const simulation = active.?;
    const state = simulation.cancelState();
    std.debug.assert(state.* == .delivered);
    state.* = .pending;
    simulation.note(.recancel, 0);
}

fn checkCancel(_: ?*anyopaque) std.Io.Cancelable!void {
    return active.?.step();
}

fn futexWait(
    _: ?*anyopaque,
    _: *const u32,
    _: u32,
    _: std.Io.Timeout,
) std.Io.Cancelable!void {
    active.?.note(.lock_wait, 0);
    return active.?.step();
}

fn futexWaitUncancelable(_: ?*anyopaque, _: *const u32, _: u32) void {
    active.?.note(.lock_wait, 0);
    active.?.pass();
}

fn dirOpenFile(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.OpenFileOptions,
) std.Io.File.OpenError!std.Io.File {
    try active.?.step();
    if (active.?.speculativeFault(path)) return error.SystemResources;
    return threaded.dirOpenFile(userdata, dir, path, options);
}

fn dirStatFile(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    try active.?.step();
    return threaded.dirStatFile(userdata, dir, path, options);
}

fn dirOpenDir(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.OpenOptions,
) std.Io.Dir.OpenError!std.Io.Dir {
    try active.?.step();
    return threaded.dirOpenDir(userdata, dir, path, options);
}

fn fileReadPositional(
    userdata: ?*anyopaque,
    file: std.Io.File,
    data: []const []u8,
    offset: u64,
) std.Io.File.ReadPositionalError!usize {
    try active.?.step();
    return threaded.fileReadPositional(userdata, file, data, offset);
}

pub fn sequentialIo(table: *std.Io.VTable) std.Io {
    table.* = std.testing.io.vtable.*;
    return .{ .userdata = std.testing.io.userdata, .vtable = table };
}

pub fn seededOptions(seed: u64) Options {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9e37_79b9_7f4a_7c15);
    const rng = prng.random();
    const percents = [_]u8{ 0, 0, 10, 35, 100 };
    return .{
        .refuse_spawn_percent = percents[rng.uintLessThan(usize, percents.len)],
        .fault_percent = percents[rng.uintLessThan(usize, percents.len)],
        .cancel_at_event = if (rng.uintLessThan(u8, 3) == 0)
            1 + rng.uintLessThan(u64, 200)
        else
            null,
    };
}

const zstd_raw_block_max: usize = 128 * 1024;

const corpus_transcript =
    "{{\"timestamp\":\"2026-07-26T10:00:00Z\",\"type\":\"session_meta\"," ++
    "\"payload\":{{\"id\":\"s-{d}\"}}}}\n" ++
    "{{\"timestamp\":\"2026-07-26T10:00:01Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{{\"type\":\"task_started\",\"turn_id\":\"t-{d}\"}}}}\n" ++
    "{{\"timestamp\":\"2026-07-26T10:00:02Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{{\"type\":\"user_message\",\"message\":\"needle {s}\"}}}}\n" ++
    "{{\"timestamp\":\"2026-07-26T10:00:04Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{{\"type\":\"task_complete\",\"turn_id\":\"t-{d}\"}}}}\n";

pub fn writeCorpus(dir: std.Io.Dir, root: []const u8, count: usize, seed: u64) !usize {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    try dir.createDirPath(io, root);
    var total: usize = 0;
    for (0..count) |index| {
        var padding: [300]u8 = undefined;
        const pad = padding[0..rng.uintAtMost(usize, padding.len)];
        @memset(pad, 'x');
        const body = try std.fmt.allocPrint(allocator, corpus_transcript, .{
            index,
            index,
            pad,
            index,
        });
        defer allocator.free(body);
        std.debug.assert(body.len <= zstd_raw_block_max);
        total += body.len;
        var path_buffer: [128]u8 = undefined;
        if (rng.boolean()) {
            const path = try std.fmt.bufPrint(&path_buffer, "{s}/{d:0>3}.jsonl", .{ root, index });
            try dir.writeFile(io, .{ .sub_path = path, .data = body });
            continue;
        }
        var header = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0xa0 } ++ @as([7]u8, @splat(0));
        std.mem.writeInt(u32, header[5..9], @intCast(body.len), .little);
        std.mem.writeInt(u24, header[9..12], @intCast(body.len << 3 | 1), .little);
        const frame = try std.mem.concat(allocator, u8, &.{ &header, body });
        defer allocator.free(frame);
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{d:0>3}.jsonl.zst", .{ root, index });
        try dir.writeFile(io, .{ .sub_path = path, .data = frame });
    }
    return total;
}

const ModelStep = struct {
    const parallel = @import("parallel.zig");
    const Behavior = enum { ready, abstain, exhaust, reject_replay, stop, fail, barrier };

    pub const window_max: usize = 8;
    pub const Result = struct { value: []u8, live: *std.atomic.Value(usize) };

    io: std.Io,
    allocator: std.mem.Allocator,
    behaviors: []const Behavior,
    width: usize,
    live: *std.atomic.Value(usize),
    committed: std.ArrayList(usize) = .empty,
    direct_calls: usize = 0,

    pub fn window(
        self: *ModelStep,
        first: usize,
        offered: usize,
        _: usize,
    ) !parallel.Window {
        const width = @min(offered, self.width);
        for (self.behaviors[first..][0..width], 0..) |behavior, index| {
            if (behavior == .barrier) return .{ .items = index };
        }
        return .{ .items = width };
    }

    pub fn speculate(
        self: *const ModelStep,
        allocator: std.mem.Allocator,
        index: usize,
        _: usize,
    ) !Result {
        try self.io.checkCancel();
        switch (self.behaviors[index]) {
            .abstain, .fail => return error.ModelFault,
            .exhaust => return error.OutOfMemory,
            else => {},
        }
        const value = try allocator.dupe(u8, std.mem.asBytes(&index));
        errdefer allocator.free(value);
        try self.io.checkCancel();
        _ = self.live.fetchAdd(1, .monotonic);
        return .{ .value = value, .live = self.live };
    }

    pub fn discard(allocator: std.mem.Allocator, result: *Result) void {
        _ = result.live.fetchSub(1, .monotonic);
        allocator.free(result.value);
    }

    pub fn adopt(self: *ModelStep, index: usize, result: *Result) !parallel.Adoption {
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&index), result.value);
        if (self.behaviors[index] == .reject_replay) return .replay;
        return switch (try self.commit(index)) {
            .next => .next,
            .stop => .stop,
        };
    }

    pub fn direct(self: *ModelStep, index: usize) !parallel.Feed {
        self.direct_calls += 1;
        if (self.behaviors[index] == .exhaust) {
            try std.testing.expectEqual(0, self.live.load(.monotonic));
        }
        try self.io.checkCancel();
        if (self.behaviors[index] == .fail) return error.ModelFault;
        return self.commit(index);
    }

    fn commit(self: *ModelStep, index: usize) !parallel.Feed {
        try std.testing.expectEqual(self.committed.items.len, index);
        try self.committed.append(self.allocator, index);
        return if (self.behaviors[index] == .stop) .stop else .next;
    }
};

fn runModelSeed(seed: u64) !u64 {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var behaviors: [40]ModelStep.Behavior = undefined;
    for (&behaviors) |*behavior| {
        behavior.* = if (rng.uintLessThan(u8, 5) != 0)
            .ready
        else
            rng.enumValue(ModelStep.Behavior);
    }
    const count = rng.uintAtMost(usize, behaviors.len);
    var expected: usize = count;
    var failure: ?anyerror = null;
    for (behaviors[0..count], 0..) |behavior, index| switch (behavior) {
        .stop => {
            expected = index + 1;
            break;
        },
        .fail => {
            expected = index;
            failure = error.ModelFault;
            break;
        },
        else => {},
    };
    var simulation = Simulation.init(allocator, seed, seededOptions(seed));
    const io = simulation.enter();
    defer simulation.leave();
    var live: std.atomic.Value(usize) = .init(0);
    var step = ModelStep{
        .io = io,
        .allocator = allocator,
        .behaviors = behaviors[0..count],
        .width = rng.intRangeAtMost(usize, 1, ModelStep.window_max),
        .live = &live,
    };
    defer step.committed.deinit(allocator);
    const outcome = ModelStep.parallel.ordered(io, allocator, count, .stoppable, &step);
    if (simulation.coordinator_canceled) try std.testing.expectError(error.Canceled, outcome);
    if (outcome) |_| {
        try std.testing.expectEqual(null, failure);
        try std.testing.expectEqual(expected, step.committed.items.len);
    } else |err| if (err == error.Canceled) {
        try std.testing.expect(simulation.coordinator_canceled);
        try std.testing.expect(step.committed.items.len <= expected);
    } else {
        try std.testing.expectEqual(failure orelse return err, err);
        try std.testing.expectEqual(expected, step.committed.items.len);
    }
    if (simulation.options.refuse_spawn_percent == 100) {
        try std.testing.expectEqual(0, simulation.counts.get(.spawn));
        try std.testing.expect(step.direct_calls >= step.committed.items.len);
    }
    try std.testing.expectEqual(0, live.load(.monotonic));
    return simulation.traceDigest();
}

test "simulated ordered speculation commits exactly the sequential prefix for every seed" {
    var coverage: usize = 0;
    for (0..600) |seed| {
        const digest = runModelSeed(seed) catch |err| {
            std.debug.print("model seed {d}: {t}\n", .{ seed, err });
            return err;
        };
        if (seed < 20) try std.testing.expectEqual(digest, try runModelSeed(seed));
        coverage += 1;
    }
    try std.testing.expectEqual(600, coverage);
}

const NativeRun = struct {
    output: std.Io.Writer.Allocating,
    outcome: anyerror!u8,

    fn init(
        io: std.Io,
        dir: std.Io.Dir,
        command: native.Command,
        argv: []const []const u8,
    ) !NativeRun {
        const allocator = std.testing.allocator;
        try dir.deleteTree(std.testing.io, "cache");
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("SEQ_CACHE_DIR", "cache");
        var self = NativeRun{ .output = .init(allocator), .outcome = undefined };
        self.outcome = native.run(
            allocator,
            &env,
            command,
            argv,
            &self.output.writer,
            io,
            dir,
            null,
        );
        return self;
    }
};

const native = @import("native.zig");

const native_cases = [_]struct { native.Command, []const []const u8 }{
    .{ .sessions, &.{ "--root", "corpus", "--limit", "100" } },
    .{ .sessions, &.{ "--root", "corpus", "--limit", "12" } },
    .{ .turns, &.{ "--root", "corpus", "--limit", "100" } },
    .{ .turns, &.{ "--root", "corpus", "--since", "2026-07-26T00:00:00Z", "--limit", "7" } },
    .{ .find_session, &.{ "--root", "corpus", "--prompt", "needle", "--limit", "100" } },
    .{ .index, &.{ "build", "--root", "corpus" } },
};

fn runNativeSeed(seed: u64, corrupt: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try writeCorpus(tmp.dir, "corpus", 22, seed);
    if (corrupt) try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "corpus/011x.jsonl.zst",
        .data = "not a zstd frame",
    });
    const command, const argv = native_cases[seed % native_cases.len];
    var table: std.Io.VTable = undefined;
    var expected = try NativeRun.init(sequentialIo(&table), tmp.dir, command, argv);
    defer expected.output.deinit();
    var options = seededOptions(seed);
    if (options.cancel_at_event) |*at| at.* *= 4;
    var simulation = Simulation.init(std.testing.allocator, seed, options);
    const io = simulation.enter();
    defer simulation.leave();
    var actual = try NativeRun.init(io, tmp.dir, command, argv);
    defer actual.output.deinit();
    if (simulation.coordinator_canceled) {
        return std.testing.expectError(error.Canceled, actual.outcome);
    }
    try std.testing.expectEqual(expected.outcome, actual.outcome);
    try std.testing.expectEqualStrings(expected.output.written(), actual.output.written());
    if (options.refuse_spawn_percent == 0) {
        try std.testing.expect(simulation.counts.get(.spawn) != 0);
    }
}

test "simulated native pipelines equal sequential execution under faults and cancellation" {
    for (0..60) |seed| runNativeSeed(seed, seed % 4 == 3) catch |err| {
        std.debug.print("native seed {d}: {t}\n", .{ seed, err });
        return err;
    };
}

fn duplicateDescriptor(source: std.posix.fd_t, lowest: usize) !std.posix.fd_t {
    const fd = std.c.fcntl(source, std.c.F.DUPFD_CLOEXEC, @as(c_int, @intCast(lowest)));
    return if (fd < 0) error.DescriptorUnavailable else fd;
}

fn limitLeavingFree(source: std.posix.fd_t, comptime free: usize) !usize {
    var held: [free]std.posix.fd_t = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |fd| {
        _ = std.c.close(fd);
    };
    while (count < free) : (count += 1) held[count] = try duplicateDescriptor(source, 0);
    return @as(usize, @intCast(held[free - 1])) + 1;
}

fn writeWorkerFamily(dir: std.Io.Dir, index: usize) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var id_buffer: [36]u8 = undefined;
    const id = try std.fmt.bufPrint(&id_buffer, "00000001-0000-4000-8000-{x:0>12}", .{index});
    const base = try std.fmt.allocPrint(allocator, "corpus/{s}/subagents", .{id});
    defer allocator.free(base);
    try dir.createDirPath(io, base);
    const record = "{{\"type\":\"user\",\"version\":\"2.1.0\",\"uuid\":\"{s}\"," ++
        "\"parentUuid\":null,\"sessionId\":\"{s}\",\"cwd\":\"/r\"," ++
        "\"timestamp\":\"2026-07-26T10:00:00Z\",\"isSidechain\":{s}," ++
        "\"message\":{{\"role\":\"user\",\"content\":\"x\"}}}}\n";
    const agent = "\"agentId\":\"a{x:0>16}\"";
    const files = [_]struct { suffix: []const u8, worker: bool, sidecar: bool }{
        .{ .suffix = ".jsonl", .worker = false, .sidecar = false },
        .{ .suffix = ".jsonl", .worker = true, .sidecar = false },
        .{ .suffix = ".meta.json", .worker = true, .sidecar = true },
    };
    for (files) |file| {
        const path = if (file.worker)
            try std.fmt.allocPrint(allocator, "{s}/agent-a{x:0>16}{s}", .{
                base,
                index,
                file.suffix,
            })
        else
            try std.fmt.allocPrint(allocator, "corpus/{s}{s}", .{ id, file.suffix });
        defer allocator.free(path);
        var flag_buffer: [64]u8 = undefined;
        const flag = if (file.worker)
            try std.fmt.bufPrint(&flag_buffer, "true," ++ agent, .{index})
        else
            "false";
        const body = if (file.sidecar)
            try allocator.dupe(u8, "{\"agentType\":\"general-purpose\",\"description\":\"d\"}")
        else
            try std.fmt.allocPrint(allocator, record, .{ id, id, flag });
        defer allocator.free(body);
        try dir.writeFile(io, .{ .sub_path = path, .data = body });
    }
}

test "scarce descriptors never change what a parallel pipeline reports" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..24) |index| try writeWorkerFamily(tmp.dir, index);
    const argv = [_][]const u8{ "--root", "corpus", "--limit", "100" };
    var table: std.Io.VTable = undefined;
    var expected = try NativeRun.init(sequentialIo(&table), tmp.dir, .sessions, &argv);
    defer expected.output.deinit();
    try std.testing.expectEqual(0, try expected.outcome);
    const conflict = "\"lineage_conflict\":true";
    try std.testing.expect(std.mem.find(u8, expected.output.written(), conflict) == null);
    const original = try std.posix.getrlimit(.NOFILE);
    defer std.posix.setrlimit(.NOFILE, original) catch |err| {
        std.debug.panic("restore descriptor limit: {t}", .{err});
    };
    const above_lowest = try limitLeavingFree(tmp.dir.handle, 1);
    const gaps = [_]std.posix.fd_t{
        try duplicateDescriptor(tmp.dir.handle, above_lowest),
        try duplicateDescriptor(tmp.dir.handle, above_lowest),
    };
    defer for (gaps) |fd| {
        _ = std.c.close(fd);
    };
    inline for (.{ 5, 6, 7, 8, 10, 12, 16, 24, 31, 32, 33, 48, 128 }) |free| {
        try std.posix.setrlimit(.NOFILE, original);
        const limit = try limitLeavingFree(tmp.dir.handle, free);
        try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(limit), .max = original.max });
        for (0..4) |_| {
            var actual = try NativeRun.init(std.testing.io, tmp.dir, .sessions, &argv);
            defer actual.output.deinit();
            try std.testing.expectEqual(0, try actual.outcome);
            try std.testing.expectEqualStrings(expected.output.written(), actual.output.written());
        }
    }
}

const NestingStep = struct {
    const parallel = @import("parallel.zig");
    pub const window_max: usize = 4;
    pub const Result = usize;

    io: std.Io,
    nested_workers: usize = 0,

    pub fn window(_: *NestingStep, _: usize, offered: usize, _: usize) !parallel.Window {
        return .{ .items = offered };
    }

    pub fn speculate(
        self: *const NestingStep,
        _: std.mem.Allocator,
        _: usize,
        _: usize,
    ) !usize {
        var slots: [4]parallel.Slot(u8) = @splat(.abstained);
        return parallel.speculate(u8, self.io, &slots, {}, inner);
    }

    fn inner(_: void, _: usize) anyerror!u8 {
        return 0;
    }

    pub fn discard(_: std.mem.Allocator, _: *usize) void {}

    pub fn adopt(self: *NestingStep, _: usize, workers: *usize) !parallel.Adoption {
        self.nested_workers += workers.*;
        return .next;
    }

    pub fn direct(self: *NestingStep, index: usize) !parallel.Feed {
        self.nested_workers += try self.speculate(std.testing.allocator, index, 0);
        return .next;
    }
};

test "a fan-out never starts inside another fan-out" {
    var step = NestingStep{ .io = std.testing.io };
    const allocator = std.testing.allocator;
    try NestingStep.parallel.ordered(std.testing.io, allocator, 16, .exhaustive, &step);
    try std.testing.expectEqual(0, step.nested_workers);
    try std.testing.expect(try step.speculate(allocator, 0, 0) != 0);
}

const EarlyStopStep = struct {
    const parallel = @import("parallel.zig");
    const files_max = 48;
    pub const window_max = parallel.TranscriptWindow.max;
    pub const Result = usize;

    dir: std.Io.Dir,
    paths: []const []const u8,
    sizes: []const usize,
    stop_at: usize,
    speculated: *std.atomic.Value(usize),
    adopted: usize = 0,
    needed: usize = 0,

    pub fn window(
        self: *EarlyStopStep,
        first: usize,
        offered: usize,
        allowance: usize,
    ) !parallel.Window {
        const paths = self.paths[first..][0..offered];
        const budget = std.math.maxInt(usize);
        return parallel.TranscriptWindow.plan(std.testing.io, self.dir, paths, budget, allowance);
    }

    pub fn speculate(
        self: *const EarlyStopStep,
        _: std.mem.Allocator,
        index: usize,
        _: usize,
    ) !usize {
        _ = self.speculated.fetchAdd(self.sizes[index], .monotonic);
        return index;
    }

    pub fn discard(_: std.mem.Allocator, _: *usize) void {}

    pub fn adopt(self: *EarlyStopStep, index: usize, _: *usize) !parallel.Adoption {
        self.adopted += self.sizes[index];
        return if (try self.direct(index) == .stop) .stop else .next;
    }

    pub fn direct(self: *EarlyStopStep, index: usize) !parallel.Feed {
        self.needed += self.sizes[index];
        return if (index == self.stop_at) .stop else .next;
    }
};

test "a stopped scan speculates no more bytes than it needed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var prng = std.Random.DefaultPrng.init(171);
    const rng = prng.random();
    var names: [EarlyStopStep.files_max][8]u8 = undefined;
    var paths: [names.len][]const u8 = undefined;
    var sizes: [names.len]usize = undefined;
    for (&names, &paths, &sizes, 0..) |*name, *path, *size, index| {
        path.* = try std.fmt.bufPrint(name, "{d:0>2}.jsonl", .{index});
        size.* = @as(usize, 1) << rng.uintAtMost(u5, 24);
        const file = try tmp.dir.createFile(std.testing.io, path.*, .{});
        defer file.close(std.testing.io);
        try file.setLength(std.testing.io, size.*);
    }
    var speculated_total: usize = 0;
    for (0..names.len) |stop_at| {
        var speculated: std.atomic.Value(usize) = .init(0);
        var step = EarlyStopStep{
            .dir = tmp.dir,
            .paths = &paths,
            .sizes = &sizes,
            .stop_at = stop_at,
            .speculated = &speculated,
        };
        const allocator = std.testing.allocator;
        const count = names.len;
        try EarlyStopStep.parallel.ordered(std.testing.io, allocator, count, .stoppable, &step);
        const wasted = speculated.load(.monotonic) - step.adopted;
        try std.testing.expect(wasted <= step.needed);
        speculated_total += speculated.load(.monotonic);
    }
    try std.testing.expect(speculated_total != 0);
}
