const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const claude_usage = @import("claude_usage.zig");
const core = @import("root.zig");

pub const QuantityState = claude_usage.QuantityState;
pub const Counter = claude_usage.Counter;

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

const counter_names = [_][]const u8{ "input_tokens", "cache_read_tokens", "output_tokens" };

pub fn exactRoot(
    allocator: std.mem.Allocator,
    root: std.json.ObjectMap,
    line: []const u8,
) !?std.json.ObjectMap {
    for (counter_names) |name| {
        if ((root.get(name) orelse continue) == .float) break;
    } else return null;

    var exact = try root.clone(allocator);
    errdefer exact.deinit(allocator);
    var scanner = std.json.Scanner.initCompleteInput(allocator, line);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return error.UnexpectedToken;
    for (0..root.count()) |_| {
        const token = try scanner.nextAllocMax(allocator, .alloc_if_needed, line.len);
        const key = switch (token) {
            .string, .allocated_string => |key| key,
            else => return error.UnexpectedToken,
        };
        defer if (token == .allocated_string) allocator.free(key);
        const field = exact.getPtr(key) orelse return error.UnexpectedToken;
        if (field.* == .float and claude_parser.oneOf(key, &counter_names)) {
            field.* = switch (try scanner.next()) {
                .number => |number| .{ .number_string = number },
                else => return error.UnexpectedToken,
            };
        } else {
            try scanner.skipValue();
        }
    }
    return exact;
}

fn counter(root: std.json.ObjectMap, key: []const u8) Counter {
    return switch (root.get(key) orelse return .absent) {
        .null => .absent,
        .integer => |n| if (n < 0) .invalid else .{ .value = n },
        .number_string => |text| decimalCounter(text),
        else => .invalid,
    };
}

fn decimalCounter(text: []const u8) Counter {
    const e = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
    const mantissa = std.mem.trimStart(u8, text[0..e], "-");
    const significant = std.mem.trimEnd(u8, mantissa, "0.");
    if (significant.len == 0) return .{ .value = 0 };
    if (text[0] == '-') return .invalid;
    const exponent = if (e == text.len) 0 else std.fmt.parseInt(i64, text[e + 1 ..], 10) catch
        return .invalid;
    const point = std.mem.indexOfScalar(u8, mantissa, '.') orelse mantissa.len;
    var scale = @as(i128, point) + exponent;
    var value: i64 = 0;
    for (significant) |byte| {
        if (byte == '.') continue;
        value = std.math.mul(i64, value, 10) catch return .invalid;
        value = std.math.add(i64, value, byte - '0') catch return .invalid;
        scale -= 1;
    }
    if (scale < 0 or scale > 18) return .invalid;
    while (scale > 0) : (scale -= 1) {
        value = std.math.mul(i64, value, 10) catch return .invalid;
    }
    return .{ .value = value };
}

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

    pub fn merge(self: *Summer, other: Summer) void {
        if (other.invalid) self.invalid = true;
        if (other.overflow) self.overflow = true;
        if (!other.has_any) return;
        self.has_any = true;
        if (self.overflow or self.invalid) return;
        const next_in = std.math.add(i64, self.input, other.input) catch {
            self.overflow = true;
            return;
        };
        const next_cached = std.math.add(i64, self.cached, other.cached) catch {
            self.overflow = true;
            return;
        };
        const next_out = std.math.add(i64, self.output, other.output) catch {
            self.overflow = true;
            return;
        };
        const next_total = std.math.add(i64, self.total, other.total) catch {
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
    var exact = try exactRoot(std.testing.allocator, parsed.value.object, text);
    defer if (exact) |*map| map.deinit(std.testing.allocator);
    return read(exact orelse parsed.value.object);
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

test "antigravity usage preserves integer values under decimal point shifts" {
    const values = [_]i64{ 0, 1, 10, (1 << 53) - 1, (1 << 53) + 1, std.math.maxInt(i64) };
    for (values) |value| {
        var buf: [128]u8 = undefined;
        const decimal = try std.fmt.bufPrint(
            &buf,
            "{{\"input_tokens\":{d}.00,\"output_tokens\":0}}",
            .{value},
        );
        const q = try quantityFromJson(decimal);
        try std.testing.expect(q.usable());
        try std.testing.expectEqual(value, q.input);
        try std.testing.expectEqual(value, q.total);

        const digits = std.fmt.count("{d}", .{value});
        const shifted = try std.fmt.bufPrint(
            &buf,
            "{{\"input_tokens\":0,\"output_tokens\":0.00{d}00E+{d}}}",
            .{ value, digits + 2 },
        );
        const out = try quantityFromJson(shifted);
        try std.testing.expect(out.usable());
        try std.testing.expectEqual(value, out.output);
        try std.testing.expectEqual(value, out.total);
    }
    const cached = try quantityFromJson(
        \\{"nested":[{"cache_read_tokens":3.4}],"input_tokens":-0.0,"output_tokens":2,
        \\ "cache_read\u005ftokens":9007199254740993000e-3}
    );
    try std.testing.expect(cached.usable());
    try std.testing.expectEqual(@as(i64, 9007199254740993), cached.cached);
    try std.testing.expectEqual(@as(i64, 9007199254740995), cached.total);
}

test "antigravity usage rejects fractions despite rounding and rejects decimal overflow" {
    for ([_][]const u8{
        "1.0000000000000001",
        "0.99999999999999999",
        "9007199254740992.1",
        "10000000000000001e-16",
        "1e-400",
        "-1e-400",
        "9223372036854775808.0",
        "1e19",
        "1e400",
        "1e9999999999999999999999999999",
    }) |number| {
        var buf: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(
            &buf,
            "{{\"input_tokens\":{s},\"output_tokens\":0}}",
            .{number},
        );
        try std.testing.expectEqual(QuantityState.invalid, (try quantityFromJson(line)).state);
    }
    const cache = try quantityFromJson(
        \\{"input_tokens":2,"cache_read_tokens":1.0000000000000001,"output_tokens":3}
    );
    try std.testing.expectEqual(QuantityState.invalid, cache.state);
    const sum = try quantityFromJson(
        \\{"input_tokens":9.223372036854775807e18,"output_tokens":1}
    );
    try std.testing.expectEqual(QuantityState.invalid, sum.state);
}

test "antigravity usage preserves invalid planner and checkpoint event identity" {
    const allocator = std.testing.allocator;
    const prefix =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n";
    for ([_][]const u8{ "PLANNER_RESPONSE", "CHECKPOINT" }) |kind| {
        for ([_]bool{ true, false }) |keyed| {
            const body = try std.fmt.allocPrint(
                allocator,
                "{s}{{{s}\"source\":\"{s}\",\"type\":\"{s}\",\"status\":\"DONE\"," ++
                    "\"input_tokens\":1.0000000000000001,\"output_tokens\":2}}\n",
                .{
                    prefix,
                    if (keyed) "\"step_index\":1," else "",
                    if (std.mem.eql(u8, kind, "CHECKPOINT")) "SYSTEM" else "MODEL",
                    kind,
                },
            );
            defer allocator.free(body);
            var trace = try core.parseSessionTraceBytes(
                std.testing.io,
                allocator,
                "usage.jsonl",
                body,
                0,
                .{ .include_token_events = true },
            );
            defer trace.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 1), trace.token_events.items.len);
            const event = trace.token_events.items[0];
            try std.testing.expectEqual(keyed, event.request_key != null);
            try std.testing.expect(event.has_last_usage);
            try std.testing.expectEqualStrings("invalid", event.quantity_state.?);
            try std.testing.expect(event.total_tokens == null and event.last_total_tokens == null);
            try std.testing.expect(trace.session.total_tokens == null);
            try std.testing.expect(trace.turns.items[0].total_tokens == null);
        }
    }
}

test "antigravity usage and redacted payloads agree on exact decimal counters" {
    const allocator = std.testing.allocator;
    const base =
        "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":9007199254740993.0,\"output_tokens\":2.00";
    for ([_][]const u8{ "}", ",\"thinking\":\"hidden\"}" }) |suffix| {
        const line = try std.mem.concat(allocator, u8, &.{ base, suffix });
        defer allocator.free(line);
        var trace = try core.parseSessionTraceBytes(
            std.testing.io,
            allocator,
            "decimal.jsonl",
            line,
            0,
            .{ .include_token_events = true, .include_raw = true },
        );
        defer trace.deinit(allocator);
        var raw = (try core.parseRawTraceEvent(allocator, "decimal.jsonl", 1, line)).?;
        defer raw.deinit(allocator);
        const occurrence = trace.occurrences.items[0];
        try std.testing.expectEqualStrings(base ++ "}", occurrence.payload_json.?);
        try std.testing.expectEqualStrings(base ++ "}", raw.payload_json.?);
        try std.testing.expectEqualStrings(line, occurrence.raw_json.?);
        try std.testing.expectEqualStrings(line, raw.raw_json.?);
        const expected: ?i64 = 9007199254740995;
        try std.testing.expectEqual(expected, trace.token_events.items[0].last_total_tokens);
        try std.testing.expectEqual(expected, trace.session.total_tokens);
        try std.testing.expectEqual(expected, trace.turns.items[0].total_tokens);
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
