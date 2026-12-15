const std = @import("std");
const claude_usage = @import("claude_usage.zig");
const core = @import("root.zig");

pub const QuantityState = claude_usage.QuantityState;
pub const Counter = claude_usage.Counter;
pub const counter = claude_usage.counter;

pub const Quantity = struct {
    present: bool = false,
    state: QuantityState = .missing,
    input: i64 = 0,
    cached: i64 = 0,
    output: i64 = 0,
    total: i64 = 0,

    pub fn usable(self: Quantity) bool {
        return self.state == .usable;
    }
};

pub fn read(root: std.json.ObjectMap) Quantity {
    const raw_in = counter(root, "input_tokens");
    const raw_cache = counter(root, "cache_read_tokens");
    const raw_out = counter(root, "output_tokens");
    if (raw_in == .absent and raw_cache == .absent and raw_out == .absent) {
        return .{ .present = false, .state = .missing };
    }
    if (raw_in == .invalid or raw_cache == .invalid or raw_out == .invalid) {
        return .{ .present = true, .state = .invalid };
    }
    const uncached = switch (raw_in) {
        .value => |v| v,
        else => return .{ .present = true, .state = .missing },
    };
    const output = switch (raw_out) {
        .value => |v| v,
        else => return .{ .present = true, .state = .missing },
    };
    const cached: i64 = switch (raw_cache) {
        .value => |v| v,
        .absent => 0,
        .invalid => unreachable,
    };
    const norm_in = std.math.add(i64, uncached, cached) catch {
        return .{ .present = true, .state = .invalid };
    };
    const norm_total = std.math.add(i64, norm_in, output) catch {
        return .{ .present = true, .state = .invalid };
    };
    return .{
        .present = true,
        .state = .usable,
        .input = norm_in,
        .cached = cached,
        .output = output,
        .total = norm_total,
    };
}

pub const Summer = struct {
    has_any: bool = false,
    overflow: bool = false,
    invalid: bool = false,
    input: i64 = 0,
    cached: i64 = 0,
    output: i64 = 0,
    total: i64 = 0,

    pub fn add(self: *Summer, quantity: Quantity) void {
        switch (quantity.state) {
            .missing => {
                if (quantity.present) self.invalid = true;
                return;
            },
            .invalid, .unsupported => {
                self.invalid = true;
                return;
            },
            .usable => {},
        }
        self.has_any = true;
        if (self.overflow or self.invalid) return;
        const next_in = std.math.add(i64, self.input, quantity.input) catch {
            self.overflow = true;
            return;
        };
        const next_cached = std.math.add(i64, self.cached, quantity.cached) catch {
            self.overflow = true;
            return;
        };
        const next_out = std.math.add(i64, self.output, quantity.output) catch {
            self.overflow = true;
            return;
        };
        const next_total = std.math.add(i64, self.total, quantity.total) catch {
            self.overflow = true;
            return;
        };
        self.input = next_in;
        self.cached = next_cached;
        self.output = next_out;
        self.total = next_total;
    }

    pub fn applySession(self: Summer, session: *core.SessionRecord) void {
        if (!self.has_any or self.overflow or self.invalid) return;
        session.input_tokens = self.input;
        session.cached_input_tokens = self.cached;
        session.output_tokens = self.output;
        session.reasoning_output_tokens = null;
        session.total_tokens = self.total;
    }

    pub fn applyTurn(self: Summer, turn: *core.TurnRecord) void {
        if (!self.has_any or self.overflow or self.invalid) return;
        turn.input_tokens = self.input;
        turn.cached_input_tokens = self.cached;
        turn.output_tokens = self.output;
        turn.reasoning_output_tokens = null;
        turn.total_tokens = self.total;
    }
};

fn quantityFromJson(text: []const u8) !Quantity {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    return read(parsed.value.object);
}

test "antigravity usage sums uncached input and cache reads into normalized input" {
    const q = try quantityFromJson(
        \\{"input_tokens":120,"cache_read_tokens":800,"output_tokens":45}
    );
    try std.testing.expect(q.present and q.usable());
    try std.testing.expectEqual(@as(i64, 920), q.input);
    try std.testing.expectEqual(@as(i64, 800), q.cached);
    try std.testing.expectEqual(@as(i64, 45), q.output);
    try std.testing.expectEqual(@as(i64, 965), q.total);

    const no_cache = try quantityFromJson(
        \\{"input_tokens":50,"output_tokens":10}
    );
    try std.testing.expect(no_cache.usable());
    try std.testing.expectEqual(@as(i64, 50), no_cache.input);
    try std.testing.expectEqual(@as(i64, 0), no_cache.cached);
    try std.testing.expectEqual(@as(i64, 60), no_cache.total);
}

test "antigravity usage classifies absent, partial, invalid, and overflowed counters" {
    const cases = [_]struct { json: []const u8, present: bool, state: QuantityState }{
        .{ .json = "{}", .present = false, .state = .missing },
        .{ .json = "{\"input_tokens\":10}", .present = true, .state = .missing },
        .{ .json = "{\"cache_read_tokens\":10}", .present = true, .state = .missing },
        .{ .json = "{\"output_tokens\":10}", .present = true, .state = .missing },
        .{
            .json = "{\"input_tokens\":-1,\"cache_read_tokens\":0,\"output_tokens\":1}",
            .present = true,
            .state = .invalid,
        },
        .{
            .json = "{\"input_tokens\":1,\"cache_read_tokens\":-2,\"output_tokens\":1}",
            .present = true,
            .state = .invalid,
        },
        .{
            .json = "{\"input_tokens\":1.5,\"cache_read_tokens\":0,\"output_tokens\":1}",
            .present = true,
            .state = .invalid,
        },
        .{
            .json = "{\"input_tokens\":9223372036854775807,\"cache_read_tokens\":1," ++
                "\"output_tokens\":0}",
            .present = true,
            .state = .invalid,
        },
        .{
            .json = "{\"input_tokens\":9223372036854775807,\"cache_read_tokens\":0," ++
                "\"output_tokens\":1}",
            .present = true,
            .state = .invalid,
        },
    };
    for (cases) |case| {
        const q = try quantityFromJson(case.json);
        try std.testing.expectEqual(case.present, q.present);
        try std.testing.expectEqual(case.state, q.state);
    }
}

test "antigravity summer accumulates checked sums and guards overflow" {
    var sum = Summer{};
    sum.add(.{
        .present = true,
        .state = .usable,
        .input = 10,
        .cached = 4,
        .output = 2,
        .total = 12,
    });
    sum.add(.{ .present = false, .state = .missing });
    sum.add(.{
        .present = true,
        .state = .usable,
        .input = 20,
        .cached = 6,
        .output = 5,
        .total = 25,
    });
    try std.testing.expect(sum.has_any and !sum.overflow);
    try std.testing.expectEqual(@as(i64, 30), sum.input);
    try std.testing.expectEqual(@as(i64, 10), sum.cached);
    try std.testing.expectEqual(@as(i64, 7), sum.output);
    try std.testing.expectEqual(@as(i64, 37), sum.total);

    sum.add(.{
        .present = true,
        .state = .usable,
        .input = std.math.maxInt(i64),
        .cached = 0,
        .output = 0,
        .total = std.math.maxInt(i64),
    });
    try std.testing.expect(sum.overflow);
}

test "antigravity summer voids session and turn totals on invalid usage" {
    const allocator = std.testing.allocator;
    var sum = Summer{};
    sum.add(.{
        .present = true,
        .state = .usable,
        .input = 100,
        .cached = 20,
        .output = 10,
        .total = 110,
    });
    const per_record_overflow = try quantityFromJson(
        "{\"input_tokens\":9223372036854775807,\"cache_read_tokens\":1,\"output_tokens\":0}",
    );
    try std.testing.expectEqual(QuantityState.invalid, per_record_overflow.state);
    sum.add(per_record_overflow);
    try std.testing.expect(sum.invalid);

    var session = try core.SessionRecord.init(allocator, "invalid-usage.jsonl");
    defer session.deinit(allocator);
    sum.applySession(&session);
    try std.testing.expect(session.input_tokens == null);
    try std.testing.expect(session.total_tokens == null);

    var turn = core.TurnRecord{
        .path = try allocator.dupe(u8, "invalid-usage.jsonl"),
        .turn_id = try allocator.dupe(u8, "step-0"),
        .turn_index = 1,
        .status = .complete,
    };
    defer turn.deinit(allocator);
    sum.applyTurn(&turn);
    try std.testing.expect(turn.input_tokens == null);
    try std.testing.expect(turn.total_tokens == null);

    var neg_sum = Summer{};
    neg_sum.add(try quantityFromJson(
        "{\"input_tokens\":-1,\"cache_read_tokens\":0,\"output_tokens\":5}",
    ));
    neg_sum.add(try quantityFromJson(
        "{\"input_tokens\":5,\"cache_read_tokens\":0,\"output_tokens\":5}",
    ));
    try std.testing.expect(neg_sum.invalid);
    neg_sum.applySession(&session);
    try std.testing.expect(session.total_tokens == null);
}

test "antigravity summer voids session and turn totals on partial usage" {
    const allocator = std.testing.allocator;
    var sum = Summer{};
    sum.add(try quantityFromJson(
        "{\"input_tokens\":100,\"cache_read_tokens\":20,\"output_tokens\":10}",
    ));
    const partial = try quantityFromJson("{\"input_tokens\":10}");
    try std.testing.expect(partial.present);
    try std.testing.expectEqual(QuantityState.missing, partial.state);
    sum.add(partial);
    try std.testing.expect(sum.invalid);

    var session = try core.SessionRecord.init(allocator, "partial-usage.jsonl");
    defer session.deinit(allocator);
    sum.applySession(&session);
    try std.testing.expect(session.input_tokens == null);
    try std.testing.expect(session.total_tokens == null);

    var turn = core.TurnRecord{
        .path = try allocator.dupe(u8, "partial-usage.jsonl"),
        .turn_id = try allocator.dupe(u8, "step-0"),
        .turn_index = 1,
        .status = .complete,
    };
    defer turn.deinit(allocator);
    sum.applyTurn(&turn);
    try std.testing.expect(turn.input_tokens == null);
    try std.testing.expect(turn.total_tokens == null);
}
