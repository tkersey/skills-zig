const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const core = @import("root.zig");
const iso_time = @import("iso_time.zig");
const usage = @import("antigravity_usage.zig");

const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;
const replaceOpt = claude_parser.replaceOpt;
const replaceNullable = claude_parser.replaceNullable;

pub const State = enum {
    idle,
    awaiting_model,
    awaiting_tools,
    errored,
    completed,
};

fn findClosingUserRequest(content: []const u8, after_open: usize) ?usize {
    const close_tag = "</USER_REQUEST>";
    const skill_open = "<SKILL>";
    const skill_close = "</SKILL>";
    var scan: usize = after_open;
    var last_close: ?usize = null;
    while (std.mem.indexOfPos(u8, content, scan, close_tag)) |close_idx| {
        if (std.mem.indexOfPos(u8, content, scan, skill_open)) |s_open| {
            if (s_open < close_idx) {
                const search_end = s_open + skill_open.len;
                if (std.mem.indexOfPos(u8, content, search_end, skill_close)) |s_close| {
                    scan = s_close + skill_close.len;
                    continue;
                }
                if (last_close != null) break;
            }
        }
        last_close = close_idx;
        scan = close_idx + close_tag.len;
    }
    return last_close;
}

pub fn extractUserRequest(content: []const u8) []const u8 {
    const open_tag = "<USER_REQUEST>";
    const skill_open = "<SKILL>";
    const skill_close = "</SKILL>";
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, content, cursor, open_tag)) |open_idx| {
        if (std.mem.indexOfPos(u8, content, cursor, skill_open)) |s_open| {
            if (s_open < open_idx) {
                const search_end = s_open + skill_open.len;
                if (std.mem.indexOfPos(u8, content, search_end, skill_close)) |s_close| {
                    cursor = s_close + skill_close.len;
                    continue;
                }
            }
        }
        const after_open = open_idx + open_tag.len;
        if (findClosingUserRequest(content, after_open)) |close_idx| {
            return std.mem.trim(u8, content[after_open..close_idx], " \t\r\n");
        }
        break;
    }
    return std.mem.trim(u8, content, " \t\r\n");
}

pub fn extractSystemMessageSender(content: []const u8) ?[]const u8 {
    const msg_tag = "[Message]";
    const msg_idx = std.mem.indexOf(u8, content, msg_tag) orelse return null;
    const after_msg = content[msg_idx + msg_tag.len ..];
    const header_end = std.mem.indexOf(u8, after_msg, "content=") orelse
        std.mem.indexOf(u8, after_msg, "</SYSTEM_MESSAGE>") orelse after_msg.len;
    const header = after_msg[0..header_end];
    const key = "sender=";
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, header, cursor, key)) |idx| {
        const start = idx + key.len;
        const rest = header[start..];
        const end = std.mem.indexOfAny(u8, rest, " \t\r\n<") orelse rest.len;
        const candidate = rest[0..end];
        if (claude_parser.isUuid(candidate)) return candidate;
        cursor = start;
    }
    return null;
}

pub fn extractSystemMessageBody(content: []const u8) []const u8 {
    const marker = "content=";
    var slice = content;
    if (std.mem.indexOf(u8, content, marker)) |idx| {
        slice = content[idx + marker.len ..];
    }
    if (std.mem.lastIndexOf(u8, slice, "</SYSTEM_MESSAGE>")) |close_idx| {
        slice = slice[0..close_idx];
    }
    return std.mem.trim(u8, slice, " \t\r\n");
}

const PendingOpener = struct {
    step_index: i64,
    timestamp: ?[]u8 = null,
    origin: []const u8,
    body: []u8,
    occ_idx: ?usize = null,

    fn deinit(self: *PendingOpener, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.timestamp);
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub const Machine = struct {
    allocator: std.mem.Allocator,
    trace: *core.CanonicalSessionTrace,
    options: core.TraceParseOptions,
    summary: bool,
    state: State = .idle,
    pending_tools: usize = 0,
    in_flight_tool: bool = false,
    current_turn: ?usize = null,
    summary_turn_count: i64 = 0,
    summary_status_reason: ?[]const u8 = null,
    pending_opener: ?PendingOpener = null,
    turn_summers: std.ArrayList(usage.Summer) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        trace: *core.CanonicalSessionTrace,
        options: core.TraceParseOptions,
        summary: bool,
    ) Machine {
        return .{
            .allocator = allocator,
            .trace = trace,
            .options = options,
            .summary = summary,
        };
    }

    pub fn deinit(self: *Machine) void {
        if (self.pending_opener) |*opener| opener.deinit(self.allocator);
        self.turn_summers.deinit(self.allocator);
    }

    pub fn openTurnPos(self: *const Machine) ?usize {
        if (self.state == .idle or self.state == .completed) return null;
        return self.current_turn;
    }

    pub fn setPendingOpenerOccurrence(self: *Machine, occ_idx: ?usize) void {
        if (self.pending_opener) |*opener| opener.occ_idx = occ_idx;
    }

    pub fn onUserInput(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        content: ?[]const u8,
    ) !?usize {
        try self.closeOpenAsSuperseded();
        self.clearPendingOpener();
        const prompt = if (content) |raw| extractUserRequest(raw) else null;
        const turn_pos = try self.openTurn(step_index, timestamp, "user", prompt);
        self.state = .awaiting_model;
        self.pending_tools = 0;
        self.in_flight_tool = false;
        return turn_pos;
    }

    pub fn onSystemMessage(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        content: ?[]const u8,
    ) !?usize {
        if (self.state == .awaiting_model or self.state == .awaiting_tools) {
            return self.current_turn;
        }
        self.clearPendingOpener();
        const text = content orelse return null;
        const origin: []const u8 = if (extractSystemMessageSender(text) != null)
            "peer"
        else
            "system";
        const body = try self.allocator.dupe(u8, extractSystemMessageBody(text));
        errdefer self.allocator.free(body);
        const ts = try dupOpt(self.allocator, timestamp);
        self.pending_opener = .{
            .step_index = step_index,
            .timestamp = ts,
            .origin = origin,
            .body = body,
        };
        return null;
    }

    pub fn onCheckpoint(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        quantity: usage.Quantity,
    ) !usize {
        const pos = try self.ensureOpenTurn(step_index, timestamp);
        if (!self.summary) {
            self.trace.turns.items[pos].has_compaction = true;
            self.turn_summers.items[pos].add(quantity);
        }
        return pos;
    }

    pub fn onPlannerResponse(
        self: *Machine,
        step_index: i64,
        line_number: usize,
        timestamp: ?[]const u8,
        status: []const u8,
        model: ?[]const u8,
        content: ?[]const u8,
        err_text: ?[]const u8,
        tool_call_count: usize,
        quantity: usage.Quantity,
    ) !usize {
        const pos = try self.ensureOpenTurn(step_index, timestamp);
        if (!self.summary) {
            self.turn_summers.items[pos].add(quantity);
            if (model) |m| try replaceOpt(self.allocator, &self.trace.turns.items[pos].model, m);
        }
        if (std.mem.eql(u8, status, "CANCELED")) {
            try self.completeAborted(
                pos,
                timestamp,
                "antigravity_canceled",
                err_text orelse "canceled",
            );
            return pos;
        }
        if (std.mem.eql(u8, status, "ERROR")) {
            try self.completeError(pos, timestamp, err_text);
            return pos;
        }
        if (tool_call_count > 0) {
            try self.markAwaitingTools(pos, tool_call_count, content);
            return pos;
        }
        if (std.mem.eql(u8, status, "DONE")) {
            try self.completeDone(pos, line_number, timestamp, content);
            return pos;
        }
        try self.markAwaitingModel(pos, content);
        return pos;
    }

    pub fn onGeneric(self: *Machine, status: []const u8) ?usize {
        if (self.state == .idle or self.state == .completed or self.state == .errored) return null;
        if (std.mem.eql(u8, status, "RUNNING")) self.in_flight_tool = true;
        if (self.pending_tools > 0) {
            self.pending_tools -= 1;
            if (self.pending_tools == 0 and self.state == .awaiting_tools) {
                self.state = .awaiting_model;
            }
        }
        return self.current_turn;
    }

    pub fn onErrorMessage(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        err_text: ?[]const u8,
    ) !usize {
        const pos = try self.ensureOpenTurn(step_index, timestamp);
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .@"error";
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_error");
            try replaceNullable(self.allocator, &turn.@"error", err_text);
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = "antigravity_error";
        self.state = .errored;
        self.pending_tools = 0;
        self.in_flight_tool = false;
        return pos;
    }

    pub fn finish(self: *Machine, io: std.Io, source_mtime_ns: i128) !void {
        const count: i64 = if (self.summary)
            self.summary_turn_count
        else
            @intCast(self.trace.turns.items.len);
        self.trace.session.turn_count = count;
        if (!self.summary) {
            for (self.trace.turns.items, self.turn_summers.items) |*turn, summer| {
                summer.applyTurn(turn);
            }
        }
        const open_at_eof = self.state == .awaiting_model or
            self.state == .awaiting_tools or self.in_flight_tool;
        if (open_at_eof and self.current_turn != null) {
            const as_of_ns = self.options.as_of_ns orelse std.Io.Clock.real.now(io).nanoseconds;
            const age_secs = @divTrunc(as_of_ns - source_mtime_ns, std.time.ns_per_s);
            const fresh = age_secs <= self.options.ongoing_threshold_secs;
            const reason = if (fresh) "fresh_ongoing_turn" else "stale_ongoing_file";
            self.trace.session.is_ongoing = fresh;
            try replaceOpt(self.allocator, &self.trace.session.status_reason, reason);
            if (!self.summary) {
                const turn = &self.trace.turns.items[self.current_turn.?];
                turn.status = if (fresh) .ongoing else .aborted;
                try replaceOpt(self.allocator, &turn.status_reason, reason);
            }
            return;
        }
        self.trace.session.is_ongoing = false;
        const final_reason = if (!self.summary and self.current_turn != null)
            self.trace.turns.items[self.current_turn.?].status_reason
        else
            self.summary_status_reason;
        if (final_reason) |reason| {
            try replaceOpt(self.allocator, &self.trace.session.status_reason, reason);
        }
    }

    fn ensureOpenTurn(self: *Machine, step_index: i64, timestamp: ?[]const u8) !usize {
        if (self.pending_opener == null) {
            if (self.current_turn) |pos| {
                if (self.state != .completed) return pos;
            }
        }
        if (self.pending_opener) |*opener| {
            const opener_occ = opener.occ_idx;
            defer self.clearPendingOpener();
            const pos = try self.openTurn(
                opener.step_index,
                opener.timestamp orelse timestamp,
                opener.origin,
                opener.body,
            );
            if (!self.summary) {
                if (opener_occ) |idx| {
                    if (idx < self.trace.occurrences.items.len) {
                        self.trace.occurrences.items[idx].turn_index = @intCast(pos + 1);
                    }
                }
            }
            self.state = .awaiting_model;
            self.pending_tools = 0;
            self.in_flight_tool = false;
            return pos;
        }
        const pos = try self.openTurn(step_index, timestamp, "system", null);
        self.state = .awaiting_model;
        self.pending_tools = 0;
        self.in_flight_tool = false;
        return pos;
    }

    fn openTurn(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        origin: []const u8,
        prompt: ?[]const u8,
    ) !usize {
        if (self.summary) {
            const idx: usize = @intCast(self.summary_turn_count);
            self.summary_turn_count += 1;
            self.current_turn = idx;
            self.summary_status_reason = null;
            return idx;
        }
        const pos = self.trace.turns.items.len;
        const turn_id = try std.fmt.allocPrint(self.allocator, "step-{d}", .{step_index});
        const path = self.allocator.dupe(u8, self.trace.session.path) catch |err| {
            self.allocator.free(turn_id);
            return err;
        };
        var turn = core.TurnRecord{
            .path = path,
            .turn_id = turn_id,
            .turn_index = @intCast(pos + 1),
            .status = .ongoing,
        };
        errdefer turn.deinit(self.allocator);
        turn.session_id = try dupOpt(self.allocator, self.trace.session.session_id);
        turn.started_at = try dupOpt(self.allocator, timestamp);
        turn.origin = try self.allocator.dupe(u8, origin);
        if (prompt) |text| {
            if (text.len > 0) {
                if (self.options.include_message_bodies) {
                    turn.user_message = try self.allocator.dupe(u8, text);
                }
                turn.user_preview = try core.previewAlloc(self.allocator, text);
            }
        }
        try self.turn_summers.append(self.allocator, .{});
        errdefer _ = self.turn_summers.pop();
        try self.trace.turns.append(self.allocator, turn);
        self.current_turn = pos;
        return pos;
    }

    fn closeOpenAsSuperseded(self: *Machine) !void {
        if (self.state != .awaiting_model and self.state != .awaiting_tools) return;
        const pos = self.current_turn orelse return;
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .aborted;
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_superseded");
        }
        self.summary_status_reason = "antigravity_superseded";
        self.state = .completed;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn completeAborted(
        self: *Machine,
        pos: usize,
        timestamp: ?[]const u8,
        reason: []const u8,
        aborted_reason: []const u8,
    ) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .aborted;
            try replaceOpt(self.allocator, &turn.status_reason, reason);
            try replaceOpt(self.allocator, &turn.aborted_reason, aborted_reason);
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = reason;
        self.state = .completed;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn completeError(
        self: *Machine,
        pos: usize,
        timestamp: ?[]const u8,
        err_text: ?[]const u8,
    ) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .@"error";
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_error");
            try replaceNullable(self.allocator, &turn.@"error", err_text);
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = "antigravity_error";
        self.state = .errored;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn resetTransientCompletion(self: *Machine, turn: *core.TurnRecord) void {
        freeOpt(self.allocator, turn.@"error");
        turn.@"error" = null;
        freeOpt(self.allocator, turn.aborted_reason);
        turn.aborted_reason = null;
        freeOpt(self.allocator, turn.status_reason);
        turn.status_reason = null;
        freeOpt(self.allocator, turn.completed_at);
        turn.completed_at = null;
        turn.duration_ms = null;
    }

    fn markAwaitingTools(self: *Machine, pos: usize, count: usize, content: ?[]const u8) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .ongoing;
            turn.tool_count = std.math.add(
                i64,
                turn.tool_count,
                @intCast(count),
            ) catch turn.tool_count;
            self.resetTransientCompletion(turn);
            try self.updateInterimPreview(turn, content);
        }
        self.summary_status_reason = null;
        self.pending_tools = count;
        self.state = .awaiting_tools;
    }

    fn markAwaitingModel(self: *Machine, pos: usize, content: ?[]const u8) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .ongoing;
            self.resetTransientCompletion(turn);
            try self.updateInterimPreview(turn, content);
        }
        self.summary_status_reason = null;
        self.pending_tools = 0;
        self.state = .awaiting_model;
    }

    fn updateInterimPreview(
        self: *Machine,
        turn: *core.TurnRecord,
        content: ?[]const u8,
    ) !void {
        if (content) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                const preview = try core.previewAlloc(self.allocator, trimmed);
                freeOpt(self.allocator, turn.assistant_preview);
                turn.assistant_preview = preview;
            }
        }
    }

    fn completeDone(
        self: *Machine,
        pos: usize,
        line_number: usize,
        timestamp: ?[]const u8,
        content: ?[]const u8,
    ) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .complete;
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_done");
            freeOpt(self.allocator, turn.@"error");
            turn.@"error" = null;
            freeOpt(self.allocator, turn.aborted_reason);
            turn.aborted_reason = null;
            if (content) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len > 0) {
                    if (self.options.include_message_bodies) {
                        try replaceOpt(self.allocator, &turn.final_answer, trimmed);
                    }
                    const preview = try core.previewAlloc(self.allocator, trimmed);
                    freeOpt(self.allocator, turn.assistant_preview);
                    turn.assistant_preview = preview;
                    turn.final_answer_line = line_number;
                }
            }
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = "antigravity_done";
        self.state = .completed;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn setCompletedTime(self: *Machine, turn: *core.TurnRecord, timestamp: ?[]const u8) !void {
        const ts = timestamp orelse return;
        try replaceOpt(self.allocator, &turn.completed_at, ts);
        const start = turn.started_at orelse return;
        const start_ms = iso_time.parseIsoTimestampMillis(start) orelse return;
        const end_ms = iso_time.parseIsoTimestampMillis(ts) orelse return;
        turn.duration_ms = @max(@as(i64, 0), end_ms - start_ms);
    }

    fn clearPendingOpener(self: *Machine) void {
        if (self.pending_opener) |*opener| {
            opener.deinit(self.allocator);
            self.pending_opener = null;
        }
    }
};

test "antigravity prompt extractors unwrap user request and system message envelopes" {
    const wrapped = "<USER_REQUEST>\n  build seq  \n</USER_REQUEST>\n<SKILL>extra</SKILL>";
    try std.testing.expectEqualStrings("build seq", extractUserRequest(wrapped));
    try std.testing.expectEqualStrings("plain", extractUserRequest("  plain \n"));

    const sys = "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-07T00:00:00Z " ++
        "sender=0a8b36b3-5fd2-47c6-98e4-908d21452104 priority=HIGH content=Audit trace_core\n" ++
        "</SYSTEM_MESSAGE>";
    try std.testing.expectEqualStrings(
        "0a8b36b3-5fd2-47c6-98e4-908d21452104",
        extractSystemMessageSender(sys).?,
    );
    try std.testing.expectEqualStrings("Audit trace_core", extractSystemMessageBody(sys));
    try std.testing.expect(extractSystemMessageSender("sender=not-a-uuid") == null);
}

test "antigravity turn machine handles tool loops, mid-turn system messages, and liveness" {
    const allocator = std.testing.allocator;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "t.jsonl"),
    };
    defer trace.deinit(allocator);
    var machine = Machine.init(allocator, &trace, .{ .as_of_ns = 100 * std.time.ns_per_s }, false);
    defer machine.deinit();

    const t0 = (try machine.onUserInput(
        0,
        "2026-12-07T10:00:00Z",
        "<USER_REQUEST>hi</USER_REQUEST>",
    )).?;
    try std.testing.expectEqual(@as(usize, 0), t0);
    _ = try machine.onPlannerResponse(
        1,
        2,
        "2026-12-07T10:00:01Z",
        "DONE",
        "gemini",
        "",
        null,
        2,
        .{},
    );
    try std.testing.expectEqual(State.awaiting_tools, machine.state);
    const mid = try machine.onSystemMessage(2, "2026-12-07T10:00:02Z", "interleaved");
    try std.testing.expectEqual(@as(?usize, 0), mid);
    _ = machine.onGeneric("DONE");
    try std.testing.expectEqual(State.awaiting_tools, machine.state);
    _ = machine.onGeneric("DONE");
    try std.testing.expectEqual(State.awaiting_model, machine.state);
    _ = try machine.onPlannerResponse(
        5,
        6,
        "2026-12-07T10:00:05Z",
        "DONE",
        "gemini",
        "done",
        null,
        0,
        .{},
    );
    try std.testing.expectEqual(State.completed, machine.state);
    try machine.finish(std.testing.io, 90 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expectEqual(core.TurnStatus.complete, trace.turns.items[0].status);
    try std.testing.expectEqual(@as(?i64, 5000), trace.turns.items[0].duration_ms);
    try std.testing.expect(!trace.session.is_ongoing);
}

test "antigravity turn machine preserves ERROR_MESSAGE at EOF, across turns, and allows retry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var err_eof = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err.jsonl"),
    };
    defer err_eof.deinit(allocator);
    var m1 = Machine.init(allocator, &err_eof, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m1.deinit();
    _ = try m1.onUserInput(0, "2026-12-07T10:00:00Z", "hi");
    _ = try m1.onErrorMessage(1, "2026-12-07T10:00:01Z", "upstream failure");
    try m1.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.@"error", err_eof.turns.items[0].status);
    try std.testing.expectEqualStrings("antigravity_error", err_eof.turns.items[0].status_reason.?);
    try std.testing.expectEqualStrings("antigravity_error", err_eof.session.status_reason.?);
    try std.testing.expect(!err_eof.session.is_ongoing);

    var err_next = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err2.jsonl"),
    };
    defer err_next.deinit(allocator);
    var m2 = Machine.init(allocator, &err_next, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m2.deinit();
    _ = try m2.onUserInput(0, "2026-12-07T10:00:00Z", "first");
    _ = try m2.onErrorMessage(1, "2026-12-07T10:00:01Z", "boom");
    _ = try m2.onUserInput(2, "2026-12-07T10:00:02Z", "second");
    _ = try m2.onErrorMessage(3, "2026-12-07T10:00:03Z", "transient");
    _ = try m2.onPlannerResponse(
        4,
        5,
        "2026-12-07T10:00:04Z",
        "DONE",
        "gemini",
        "recovered",
        null,
        0,
        .{},
    );
    try m2.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.@"error", err_next.turns.items[0].status);
    try std.testing.expectEqualStrings(
        "antigravity_error",
        err_next.turns.items[0].status_reason.?,
    );
    try std.testing.expectEqual(core.TurnStatus.complete, err_next.turns.items[1].status);
    try std.testing.expect(err_next.turns.items[1].@"error" == null);
}

test "antigravity turn machine treats RUNNING planner response without tool calls as ongoing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var running = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "run.jsonl"),
    };
    defer running.deinit(allocator);
    var m = Machine.init(allocator, &running, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();
    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "stream");
    _ = try m.onPlannerResponse(
        1,
        2,
        "2026-12-07T10:00:01Z",
        "RUNNING",
        "gemini",
        "thinking...",
        null,
        0,
        .{},
    );
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.ongoing, running.turns.items[0].status);
    try std.testing.expectEqualStrings(
        "fresh_ongoing_turn",
        running.turns.items[0].status_reason.?,
    );
    try std.testing.expect(running.session.is_ongoing);
}

const GeneratedStepOutcome = struct {
    last_was_error: bool,
    last_was_running: bool,
};

fn stepGeneratedTurn(
    m: *Machine,
    random: std.Random,
    s: usize,
    prev: GeneratedStepOutcome,
) !GeneratedStepOutcome {
    const step: i64 = @intCast(s);
    switch (random.uintLessThan(u8, 6)) {
        0 => {
            _ = try m.onUserInput(step, "2026-12-07T10:00:00Z", "u");
            return .{ .last_was_error = false, .last_was_running = false };
        },
        1 => {
            _ = try m.onErrorMessage(step, "2026-12-07T10:00:01Z", "err");
            return .{ .last_was_error = true, .last_was_running = false };
        },
        2 => {
            _ = try m.onPlannerResponse(
                step,
                s + 1,
                "2026-12-07T10:00:02Z",
                "RUNNING",
                "g",
                "...",
                null,
                0,
                .{},
            );
            return .{ .last_was_error = false, .last_was_running = true };
        },
        3 => {
            _ = try m.onPlannerResponse(
                step,
                s + 1,
                "2026-12-07T10:00:02Z",
                "DONE",
                "g",
                "ok",
                null,
                0,
                .{},
            );
            return .{ .last_was_error = false, .last_was_running = false };
        },
        4 => {
            _ = try m.onPlannerResponse(
                step,
                s + 1,
                "2026-12-07T10:00:02Z",
                "DONE",
                "g",
                "",
                null,
                1,
                .{},
            );
            return .{ .last_was_error = false, .last_was_running = false };
        },
        else => {
            _ = m.onGeneric("DONE");
            return prev;
        },
    }
}

test "antigravity turn machine satisfies error and running laws across generated sequences" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var prng = std.Random.DefaultPrng.init(0x7051_a911);
    const random = prng.random();
    for (0..64) |_| {
        var trace = core.CanonicalSessionTrace{
            .session = try core.SessionRecord.init(allocator, "gen.jsonl"),
        };
        defer trace.deinit(allocator);
        var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
        defer m.deinit();
        var outcome = GeneratedStepOutcome{ .last_was_error = false, .last_was_running = false };
        const steps = 1 + random.uintLessThan(usize, 14);
        for (0..steps) |s| outcome = try stepGeneratedTurn(&m, random, s, outcome);
        try m.finish(io, 10 * std.time.ns_per_s);
        if (outcome.last_was_error) {
            const last_turn = trace.turns.items[trace.turns.items.len - 1];
            try std.testing.expectEqual(core.TurnStatus.@"error", last_turn.status);
            try std.testing.expectEqualStrings("antigravity_error", trace.session.status_reason.?);
            try std.testing.expect(!trace.session.is_ongoing);
        }
        if (outcome.last_was_running) {
            try std.testing.expect(trace.session.is_ongoing);
            try std.testing.expectEqualStrings("fresh_ongoing_turn", trace.session.status_reason.?);
        }
    }
}

test "extractSystemMessageSender ignores sender=<uuid> inside content payload" {
    const body =
        "<SYSTEM_MESSAGE>[Message] sender=scheduler content=Quoted " ++
        "sender=10000000-0000-4000-8000-000000000001</SYSTEM_MESSAGE>";
    try std.testing.expect(extractSystemMessageSender(body) == null);
    const valid =
        "<SYSTEM_MESSAGE>[Message] timestamp=2026-12-07T00:00:00Z " ++
        "sender=10000000-0000-4000-8000-000000000001 content=hi</SYSTEM_MESSAGE>";
    try std.testing.expectEqualStrings(
        "10000000-0000-4000-8000-000000000001",
        extractSystemMessageSender(valid).?,
    );
}

test "planner ERROR stays recoverable in same turn and retry clears stale completed_at" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "retry.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();
    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "go");
    _ = try m.onPlannerResponse(
        1,
        2,
        "2026-12-07T10:00:01Z",
        "ERROR",
        "gemini-3",
        null,
        "429",
        0,
        .{},
    );
    _ = try m.onPlannerResponse(
        2,
        3,
        "2026-12-07T10:00:02Z",
        "RUNNING",
        "gemini-3",
        "retrying",
        null,
        0,
        .{},
    );
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expect(trace.turns.items[0].completed_at == null);
    try std.testing.expect(trace.turns.items[0].duration_ms == null);
}

test "extractUserRequest skips USER_REQUEST inside SKILL block and onGeneric keeps errored turn" {
    const wrapped = "<SKILL>Mention <USER_REQUEST>doc</USER_REQUEST></SKILL>\n" ++
        "<USER_REQUEST>real prompt</USER_REQUEST>";
    try std.testing.expectEqualStrings("real prompt", extractUserRequest(wrapped));

    const trailing_skill = "<USER_REQUEST>\n  build seq  \n</USER_REQUEST>\n" ++
        "<SKILL>Strip <USER_REQUEST> and </USER_REQUEST> tags</SKILL>";
    try std.testing.expectEqualStrings("build seq", extractUserRequest(trailing_skill));

    const embedded_skill = "<USER_REQUEST>Handle <SKILL>foo</SKILL> safely</USER_REQUEST>";
    try std.testing.expectEqualStrings(
        "Handle <SKILL>foo</SKILL> safely",
        extractUserRequest(embedded_skill),
    );

    const quoted_close = "<USER_REQUEST>fix </USER_REQUEST> tag</USER_REQUEST>";
    try std.testing.expectEqualStrings("fix </USER_REQUEST> tag", extractUserRequest(quoted_close));

    const unclosed_trailing = "<USER_REQUEST>hi</USER_REQUEST>\n<SKILL>cut </USER_REQUEST>";
    try std.testing.expectEqualStrings("hi", extractUserRequest(unclosed_trailing));

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err-generic.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();
    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "go");
    _ = try m.onErrorMessage(1, "2026-12-07T10:00:01Z", "boom");
    try std.testing.expect(m.onGeneric("RUNNING") == null);
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.@"error", trace.turns.items[0].status);
}
