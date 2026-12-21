const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const core = @import("root.zig");
const discovery_mod = @import("antigravity_discovery.zig");
const tools_mod = @import("antigravity_tools.zig");
const turns_mod = @import("antigravity_turns.zig");
const usage_mod = @import("antigravity_usage.zig");

pub const adapter_id = "antigravity-transcript-jsonl/v1";
pub const PathIdentity = discovery_mod.PathIdentity;
pub const Discovery = discovery_mod.Discovery;
pub const Limitations = discovery_mod.Limitations;
pub const SidecarState = discovery_mod.SidecarState;
pub const decodeFileUriAlloc = discovery_mod.decodeFileUriAlloc;
pub const parseAnnotationTitleAlloc = discovery_mod.parseAnnotationTitleAlloc;

const stringField = claude_parser.stringField;
const valueArray = claude_parser.valueArray;
const integerField = claude_parser.integerField;
const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;
const replaceOpt = claude_parser.replaceOpt;

pub fn isAntigravitySource(source: []const u8) bool {
    return claude_parser.oneOf(source, &.{ "USER_EXPLICIT", "MODEL", "SYSTEM" });
}

pub fn isAntigravitySignature(root: std.json.ObjectMap) bool {
    const step_index = integerField(root, "step_index") orelse return false;
    if (step_index < 0) return false;
    const source = stringField(root, "source") orelse return false;
    if (!isAntigravitySource(source)) return false;
    const rec_type = stringField(root, "type") orelse return false;
    const status = stringField(root, "status") orelse return false;
    if (rec_type.len == 0 or status.len == 0) return false;
    return !core.isCodexModeledRecord(root) and !claude_parser.isClaudeSignature(root) and
        !core.isPiStandaloneEntry(root);
}

const UsageFinality = enum {
    final,
    provisional,
    unknown,

    fn asSlice(self: UsageFinality) ?[]const u8 {
        return switch (self) {
            .final => "final",
            .provisional => "provisional",
            .unknown => null,
        };
    }
};

fn classifyStatusFinality(status: []const u8) UsageFinality {
    if (std.mem.eql(u8, status, "DONE")) return .final;
    if (claude_parser.oneOf(status, &.{ "CANCELED", "ERROR", "RUNNING" })) return .provisional;
    return .unknown;
}

const PendingTokenRow = struct {
    const Kind = enum { planner, checkpoint, other };

    occurrence_index: usize,
    turn_index: ?i64,
    step_index: ?i64,
    finality: UsageFinality,
    kind: Kind,
    model: ?[]u8 = null,
    quantity: usage_mod.Quantity,

    fn deinit(self: *PendingTokenRow, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.model);
    }
};

pub const AntigravityParser = struct {
    allocator: std.mem.Allocator,
    trace: *core.CanonicalSessionTrace,
    options: core.TraceParseOptions,
    summary: bool,
    turns: turns_mod.Machine,
    tools: tools_mod.Queue,
    session_summer: usage_mod.Summer = .{},
    pending_tokens: std.ArrayList(PendingTokenRow) = .empty,
    seen_steps: std.AutoHashMapUnmanaged(i64, ?usize) = .empty,
    token_observation_count: i64 = 0,
    first_record_seen: bool = false,
    first_line_is_user_input: bool = false,
    sender_parent: ?[]u8 = null,

    pub fn init(
        allocator: std.mem.Allocator,
        trace: *core.CanonicalSessionTrace,
        options: core.TraceParseOptions,
        summary: bool,
    ) AntigravityParser {
        return .{
            .allocator = allocator,
            .trace = trace,
            .options = options,
            .summary = summary,
            .turns = turns_mod.Machine.init(allocator, trace, options, summary),
            .tools = tools_mod.Queue.init(allocator, trace, options, summary),
        };
    }

    pub fn deinit(self: *AntigravityParser) void {
        self.turns.deinit();
        self.tools.deinit();
        for (self.pending_tokens.items) |*row| row.deinit(self.allocator);
        self.pending_tokens.deinit(self.allocator);
        self.seen_steps.deinit(self.allocator);
        freeOpt(self.allocator, self.sender_parent);
    }

    pub fn endToolBatch(self: *AntigravityParser) void {
        self.tools.expirePending();
        self.turns.expirePendingTools();
    }

    pub fn apply(
        self: *AntigravityParser,
        parsed: std.json.ObjectMap,
        line_number: usize,
        line: []const u8,
    ) !void {
        var exact = try usage_mod.exactRoot(self.allocator, parsed, line);
        defer if (exact) |*map| map.deinit(self.allocator);
        const root = exact orelse parsed;
        const is_first_record = !self.first_record_seen and self.trace.warnings.items.len == 0;
        self.first_record_seen = true;
        const raw_step = integerField(root, "step_index");
        const source = stringField(root, "source");
        const rec_type = stringField(root, "type") orelse "UNKNOWN";
        const status = stringField(root, "status") orelse "UNKNOWN";
        const ctx = RecordContext{
            .root = root,
            .step_index = if (raw_step) |si| if (si >= 0) si else null else null,
            .line_number = line_number,
            .line = line,
            .source = source orelse "UNKNOWN",
            .rec_type = rec_type,
            .status = status,
            .created_at = stringField(root, "created_at"),
            .content = stringField(root, "content"),
            .err_text = stringField(root, "error"),
        };
        if (!claude_parser.oneOf(rec_type, &.{ "GENERIC", "SYSTEM_MESSAGE", "CHECKPOINT" })) {
            self.endToolBatch();
        }
        try self.checkTruncatedFields(root, line_number);
        const step = ctx.step_index orelse {
            try self.warn(line_number, "Antigravity record missing or negative step_index");
            return self.rejectRecord(ctx, null);
        };
        if (self.seen_steps.contains(step)) {
            try self.warn(line_number, "Duplicate Antigravity record step_index");
            return self.rejectRecord(ctx, step);
        }
        if (!isAntigravitySource(ctx.source)) {
            try self.warn(line_number, "Unknown Antigravity record source");
            return self.rejectRecord(ctx, null);
        }
        try self.seen_steps.putNoClobber(self.allocator, step, null);
        try self.captureFirstLineHints(
            is_first_record and isAntigravitySignature(ctx.root),
            step,
            ctx.rec_type,
            ctx.content,
        );
        try applyTimestamp(self.allocator, &self.trace.session, ctx.created_at);
        const opener = self.turns.pendingOpenerStep();
        const had_post_error = self.turns.inPostErrorGap();
        if (try self.dispatchRecord(ctx)) |turn_pos| {
            self.seen_steps.getPtr(step).?.* = turn_pos;
            if (opener) |anchor| {
                if (claude_parser.oneOf(rec_type, &.{ "PLANNER_RESPONSE", "ERROR_MESSAGE" })) {
                    self.seen_steps.getPtr(anchor).?.* = turn_pos;
                }
            } else if (had_post_error and
                claude_parser.oneOf(rec_type, &.{ "PLANNER_RESPONSE", "ERROR_MESSAGE" }))
            {
                self.turns.consumePostErrorSteps(&self.seen_steps, turn_pos);
            }
        }
    }

    const RecordContext = struct {
        root: std.json.ObjectMap,
        step_index: ?i64,
        line_number: usize,
        line: []const u8,
        source: []const u8,
        rec_type: []const u8,
        status: []const u8,
        created_at: ?[]const u8,
        content: ?[]const u8,
        err_text: ?[]const u8,
    };

    fn recordUnaccountableUsage(
        self: *AntigravityParser,
        occurrence_index: ?usize,
        turn_pos: ?usize,
        ctx: RecordContext,
        duplicate_step: ?i64,
    ) !void {
        const quantity = usage_mod.read(ctx.root);
        if (!quantity.present and !std.mem.eql(u8, ctx.rec_type, "PLANNER_RESPONSE")) return;
        self.session_summer.invalid = true;
        if (duplicate_step) |step| {
            if (self.seen_steps.get(step).?) |pos| {
                self.turns.invalidateTurnUsage(.{ .turn = pos });
            } else if (self.turns.pendingOpenerStep() == step) {
                self.turns.invalidateTurnUsage(.pending_opener);
            } else if (self.turns.hasPostErrorStep(step)) {
                self.turns.invalidateTurnUsage(.pending_or_post_error);
            }
        }
        const target: turns_mod.TurnUsageTarget = if (turn_pos) |pos|
            .{ .turn = pos }
        else
            self.unassignedUsageTarget(ctx.rec_type);
        self.turns.invalidateTurnUsage(target);
        if (quantity.present) self.token_observation_count += 1;
        if (!self.summary and self.options.include_token_events) {
            const emit_qty = if (quantity.present)
                quantity
            else
                usage_mod.Quantity{ .present = false, .state = .invalid };
            try self.recordTokenRow(
                occurrence_index,
                turn_pos,
                null,
                .final,
                if (std.mem.eql(u8, ctx.rec_type, "CHECKPOINT")) .checkpoint else .other,
                stringField(ctx.root, "model"),
                emit_qty,
            );
        }
    }

    fn unassignedUsageTarget(
        self: *const AntigravityParser,
        rec_type: []const u8,
    ) turns_mod.TurnUsageTarget {
        if (std.mem.eql(u8, rec_type, "USER_INPUT")) return .none;
        if (self.turns.awaitingResponse()) return .active_or_pending;
        if (std.mem.eql(u8, rec_type, "CHECKPOINT")) {
            return if (self.turns.inPostErrorGap()) .pending_or_post_error else .none;
        }
        if (std.mem.eql(u8, rec_type, "GENERIC") or
            std.mem.eql(u8, rec_type, "SYSTEM_MESSAGE")) return .pending_or_post_error;
        return .active_or_pending;
    }

    fn rejectRecord(
        self: *AntigravityParser,
        ctx: RecordContext,
        duplicate_step: ?i64,
    ) !void {
        var rejected = ctx;
        rejected.step_index = null;
        const occ_idx = try self.appendOccurrence(
            rejected,
            null,
            ctx.rec_type,
            null,
            null,
            true,
            false,
        );
        try self.recordUnaccountableUsage(occ_idx, null, ctx, duplicate_step);
        if (std.mem.eql(u8, ctx.rec_type, "GENERIC") and self.turns.pending_tools > 0) {
            self.tools.rejectNext();
            _ = self.turns.onGeneric(ctx.status);
        }
    }

    fn dispatchRecord(self: *AntigravityParser, ctx: RecordContext) !?usize {
        if (std.mem.eql(u8, ctx.rec_type, "USER_INPUT")) return self.applyUserInput(ctx);
        if (std.mem.eql(u8, ctx.rec_type, "PLANNER_RESPONSE")) return self.applyPlanner(ctx);
        if (std.mem.eql(u8, ctx.rec_type, "GENERIC")) return self.applyGeneric(ctx);
        if (std.mem.eql(u8, ctx.rec_type, "SYSTEM_MESSAGE")) return self.applySystemMessage(ctx);
        if (std.mem.eql(u8, ctx.rec_type, "CHECKPOINT")) return self.applyCheckpoint(ctx);
        if (std.mem.eql(u8, ctx.rec_type, "ERROR_MESSAGE")) return self.applyErrorMessage(ctx);
        try self.warn(ctx.line_number, "Unknown Antigravity record type");
        const turn_pos = self.turns.openTurnPos();
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            ctx.rec_type,
            null,
            null,
            true,
            false,
        );
        try self.recordUnaccountableUsage(occ_idx, turn_pos, ctx, null);
        return turn_pos;
    }

    fn edgeRepoFilterPasses(self: *const AntigravityParser) bool {
        const repo = self.options.antigravity_edge_repo_filter orelse return true;
        return core.git_repo.sessionMatchesRepo(
            self.trace.session,
            repo,
            self.options.antigravity_edge_repo_matcher,
        );
    }

    pub fn finish(
        self: *AntigravityParser,
        io: std.Io,
        source_mtime_ns: i128,
        transcript_bytes_read: usize,
        transcript_prefix_exhausted: bool,
    ) !void {
        const layout = PathIdentity.read(self.trace.session.path);
        const header_unreadable = layout.canonical_layout and self.trace.source_unparsed and
            (self.trace.warnings.items.len > 0 or
                self.options.discovery_prefix_exhausted or
                transcript_prefix_exhausted);
        if (layout.is_compact) {
            try self.warn(1, "Antigravity compact transcript.jsonl may contain truncated fields");
        }
        self.trace.session.source_format = .antigravity_transcript_jsonl;
        try replaceOpt(self.allocator, &self.trace.session.originator, "antigravity");
        if (layout.conversation_id) |cid| {
            try replaceOpt(self.allocator, &self.trace.session.session_id, cid);
        }
        try self.applyDiscoveryAndLineage(io, layout, transcript_bytes_read, header_unreadable);
        try self.applyDerivedCwd();
        self.trace.session.token_usage_observation_count = self.token_observation_count;
        try self.applySpawnCounts();
        if (!self.summary) {
            try self.emitTokenEvents();
            if (self.options.include_session_edges and self.edgeRepoFilterPasses()) {
                try self.emitEdges(io, layout, transcript_bytes_read);
            }
        }
        self.session_summer.applySession(&self.trace.session);
        try self.turns.finish(io, source_mtime_ns);
        try self.backfillMetadata();
        try self.tools.finish();
    }

    fn checkTruncatedFields(
        self: *AntigravityParser,
        root: std.json.ObjectMap,
        line_number: usize,
    ) !void {
        const raw = root.get("truncated_fields") orelse return;
        if (valueArray(raw)) |arr| {
            if (arr.items.len == 0) return;
        }
        try self.warn(line_number, "Antigravity record has truncated_fields");
    }

    fn captureFirstLineHints(
        self: *AntigravityParser,
        is_first_record: bool,
        step_index: i64,
        rec_type: []const u8,
        content: ?[]const u8,
    ) !void {
        if (!is_first_record or step_index != 0) return;
        if (std.mem.eql(u8, rec_type, "USER_INPUT")) {
            self.first_line_is_user_input = true;
            return;
        }
        if (std.mem.eql(u8, rec_type, "SYSTEM_MESSAGE")) {
            if (content) |text| {
                if (turns_mod.extractSystemMessageSender(text)) |sender| {
                    self.sender_parent = try self.allocator.dupe(u8, sender);
                }
            }
        }
    }

    fn applyUserInput(self: *AntigravityParser, ctx: RecordContext) !?usize {
        if (ctx.content) |raw| {
            const prompt = turns_mod.extractUserRequest(raw);
            try core.recordPromptExcerpt(self.allocator, &self.trace.session, prompt);
        }
        const turn_pos = try self.turns.onUserInput(ctx.step_index.?, ctx.created_at, ctx.content);
        const visible = ctx.content != null and ctx.content.?.len > 0;
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            "USER_INPUT",
            "user",
            ctx.content,
            false,
            visible,
        );
        try self.recordUnaccountableUsage(occ_idx, turn_pos, ctx, null);
        return turn_pos;
    }

    fn summerQuantity(finality: UsageFinality, quantity: usage_mod.Quantity) usage_mod.Quantity {
        if (finality == .unknown and quantity.present) {
            return .{ .present = true, .state = .invalid };
        }
        return quantity;
    }

    fn readToolCalls(self: *AntigravityParser, ctx: RecordContext) ![]const std.json.Value {
        const raw = ctx.root.get("tool_calls") orelse return &.{};
        const calls = valueArray(raw) orelse {
            try self.warn(ctx.line_number, "Antigravity tool_calls is not an array");
            return &.{};
        };
        for (calls.items) |item| {
            if (item == .object) continue;
            try self.warn(ctx.line_number, "Antigravity tool_calls contains a non-object");
            break;
        }
        return calls.items;
    }

    fn applyPlanner(self: *AntigravityParser, ctx: RecordContext) !?usize {
        const step = ctx.step_index.?;
        const finality = classifyStatusFinality(ctx.status);
        if (finality == .unknown) {
            try self.warn(ctx.line_number, "Unknown Antigravity PLANNER_RESPONSE status");
        }
        const model = stringField(ctx.root, "model");
        if (model) |m| try replaceOpt(self.allocator, &self.trace.session.model, m);
        const quantity = usage_mod.read(ctx.root);
        const sum_qty: usage_mod.Quantity = if (finality == .unknown or !quantity.usable())
            .{ .present = true, .state = .invalid }
        else
            quantity;
        self.session_summer.add(sum_qty);
        const tool_calls = try self.readToolCalls(ctx);
        const turn_pos = try self.turns.onPlannerResponse(
            step,
            ctx.line_number,
            ctx.created_at,
            ctx.status,
            model,
            ctx.content,
            ctx.err_text,
            tool_calls.len,
            sum_qty,
        );
        const is_terminal_failure = std.mem.eql(u8, ctx.status, "CANCELED") or
            std.mem.eql(u8, ctx.status, "ERROR");
        if (!is_terminal_failure and tool_calls.len > 0) {
            try self.tools.declareBatch(
                step,
                ctx.line_number,
                ctx.created_at,
                turn_pos,
                tool_calls,
            );
        }
        const trimmed_content = if (ctx.content) |raw| std.mem.trim(u8, raw, " \t\r\n") else "";
        const has_text = trimmed_content.len > 0;
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            "PLANNER_RESPONSE",
            "assistant",
            if (has_text) ctx.content else null,
            !has_text,
            has_text,
        );
        if (quantity.present) self.token_observation_count += 1;
        if (!self.summary and self.options.include_token_events) {
            try self.recordTokenRow(occ_idx, turn_pos, step, finality, .planner, model, quantity);
        }
        return turn_pos;
    }

    fn applyGeneric(self: *AntigravityParser, ctx: RecordContext) !?usize {
        const turn_pos = self.turns.onGeneric(ctx.status);
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            "GENERIC",
            null,
            null,
            true,
            false,
        );
        if (turn_pos == null and self.turns.inPostErrorGap()) {
            std.debug.assert(self.tools.pending_head == self.tools.pending.items.len);
            try self.turns.recordPostError(ctx.step_index.?, occ_idx);
            try self.recordUnaccountableUsage(occ_idx, turn_pos, ctx, null);
            if (try self.tools.buildInferredToolAlloc(
                ctx.step_index.?,
                ctx.line_number,
                ctx.created_at,
                ctx.status,
                ctx.content,
                ctx.err_text,
                null,
                occ_idx,
            )) |tool| {
                try self.turns.bufferPostErrorTool(tool);
            }
            return null;
        }
        try self.recordUnaccountableUsage(occ_idx, turn_pos, ctx, null);
        try self.tools.finalizeNext(
            ctx.step_index.?,
            ctx.line_number,
            ctx.created_at,
            ctx.status,
            ctx.content,
            ctx.err_text,
            turn_pos,
            occ_idx,
        );
        return turn_pos;
    }

    fn applySystemMessage(self: *AntigravityParser, ctx: RecordContext) !?usize {
        const turn_pos = try self.turns.onSystemMessage(
            ctx.step_index.?,
            ctx.created_at,
            ctx.content,
        );
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            "SYSTEM_MESSAGE",
            "system",
            ctx.content,
            true,
            false,
        );
        if (turn_pos == null and ctx.content != null) {
            self.turns.setPendingOpenerOccurrence(occ_idx);
        } else if (turn_pos == null) {
            try self.turns.recordPostError(ctx.step_index.?, occ_idx);
        }
        try self.recordUnaccountableUsage(occ_idx, turn_pos, ctx, null);
        return turn_pos;
    }

    fn applyCheckpoint(self: *AntigravityParser, ctx: RecordContext) !?usize {
        const step = ctx.step_index.?;
        const finality = classifyStatusFinality(ctx.status);
        if (finality == .unknown) {
            try self.warn(ctx.line_number, "Unknown Antigravity CHECKPOINT status");
        }
        const quantity = usage_mod.read(ctx.root);
        const sum_qty = summerQuantity(finality, quantity);
        self.session_summer.add(sum_qty);
        const turn_pos = self.turns.onCheckpoint(sum_qty);
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            "CHECKPOINT",
            "system",
            null,
            true,
            false,
        );
        if (turn_pos == null) try self.turns.recordPostError(step, occ_idx);
        if (quantity.present) {
            self.token_observation_count += 1;
            if (!self.summary and self.options.include_token_events) {
                try self.recordTokenRow(
                    occ_idx,
                    turn_pos,
                    step,
                    finality,
                    .checkpoint,
                    stringField(ctx.root, "model"),
                    quantity,
                );
            }
        }
        return turn_pos;
    }

    fn applyErrorMessage(self: *AntigravityParser, ctx: RecordContext) !?usize {
        const turn_pos = try self.turns.onErrorMessage(
            ctx.step_index.?,
            ctx.created_at,
            ctx.err_text,
        );
        const occ_idx = try self.appendOccurrence(
            ctx,
            turn_pos,
            "ERROR_MESSAGE",
            "system",
            ctx.err_text,
            true,
            false,
        );
        try self.recordUnaccountableUsage(occ_idx, turn_pos, ctx, null);
        return turn_pos;
    }

    fn appendOccurrence(
        self: *AntigravityParser,
        ctx: RecordContext,
        turn_pos: ?usize,
        entry_type: []const u8,
        role: ?[]const u8,
        text: ?[]const u8,
        private: bool,
        message_visible: bool,
    ) !?usize {
        if (self.summary or !self.options.include_occurrences) return null;
        const ordinal = self.trace.occurrences.items.len;
        const turn_index: ?i64 = if (turn_pos) |pos| @intCast(pos + 1) else null;
        var occ = try core.TraceOccurrence.init(
            self.allocator,
            self.trace.session.path,
            ctx.line_number,
            ordinal,
            turn_index,
            entry_type,
            ctx.source,
            role,
            text,
            private,
        );
        errdefer occ.deinit(self.allocator);
        occ.format = .antigravity_transcript_jsonl;
        occ.message_visible = message_visible;
        occ.timestamp = try dupOpt(self.allocator, ctx.created_at);
        occ.native_id = if (ctx.step_index) |si|
            try std.fmt.allocPrint(self.allocator, "step-{d}", .{si})
        else
            null;
        if (message_visible) {
            std.debug.assert(occ.native_id != null);
            occ.message_id = try self.allocator.dupe(u8, occ.native_id.?);
        }
        if (self.options.include_occurrence_payloads) {
            occ.payload_json = if (ctx.root.contains("thinking"))
                try payloadJsonWithoutThinkingAlloc(self.allocator, ctx.root)
            else
                try std.json.Stringify.valueAlloc(
                    self.allocator,
                    std.json.Value{ .object = ctx.root },
                    .{},
                );
        }
        if (self.options.include_raw and !self.options.implicit_raw) {
            occ.raw_json = try self.allocator.dupe(u8, ctx.line);
        }
        try self.trace.occurrences.append(self.allocator, occ);
        return ordinal;
    }

    fn recordTokenRow(
        self: *AntigravityParser,
        occurrence_index: ?usize,
        turn_pos: ?usize,
        step_index: ?i64,
        finality: UsageFinality,
        kind: PendingTokenRow.Kind,
        model: ?[]const u8,
        quantity: usage_mod.Quantity,
    ) !void {
        const occ_idx = occurrence_index orelse return error.TokenEventOccurrenceMissing;
        var row = PendingTokenRow{
            .occurrence_index = occ_idx,
            .turn_index = if (turn_pos) |pos| @intCast(pos + 1) else null,
            .step_index = step_index,
            .finality = finality,
            .kind = kind,
            .model = try dupOpt(self.allocator, model),
            .quantity = quantity,
        };
        errdefer row.deinit(self.allocator);
        try self.pending_tokens.append(self.allocator, row);
    }

    fn loadDiscoveryFacts(
        self: *AntigravityParser,
        io: std.Io,
        layout: PathIdentity,
        transcript_bytes_read: usize,
        header_unreadable: bool,
    ) !discovery_mod.Discovery {
        const dir = self.options.sidecar_dir orelse std.Io.Dir.cwd();
        const discovery_budget: ?usize = if (self.options.discovery_prefix)
            null
        else
            self.options.max_input_bytes -| transcript_bytes_read;
        if (self.options.antigravity_discovery) |given| {
            if (try cachedDiscoveryMatches(self, given, io, dir, layout, header_unreadable)) {
                if (discovery_budget) |available| {
                    const decoded = given.totalBytes() - given.child_sidecars_bytes;
                    if (@max(decoded, given.ancestor_min_budget) > available)
                        return error.SessionInputByteBoundExceeded;
                }
                return given.cloneWithoutEdges(self.allocator);
            }
        }
        const facts = if (header_unreadable)
            try discovery_mod.readHeaderUnreadableDiscoveryWithSummary(
                io,
                dir,
                self.allocator,
                layout,
                discovery_budget,
                self.options.antigravity_summary_cache,
            )
        else
            try discovery_mod.readDiscoveryTrackedWithSummary(
                io,
                dir,
                self.allocator,
                layout,
                self.sender_parent,
                self.first_line_is_user_input,
                discovery_budget,
                self.options.antigravity_ancestor_opened,
                self.options.admission,
                self.options.antigravity_summary_cache,
            );
        self.trace.antigravity_discovery_bytes = facts.totalBytes();
        return facts;
    }

    fn applyDiscoveryAndLineage(
        self: *AntigravityParser,
        io: std.Io,
        layout: PathIdentity,
        transcript_bytes_read: usize,
        header_unreadable: bool,
    ) !void {
        if (!self.options.discovery_prefix and
            transcript_bytes_read > self.options.max_input_bytes)
        {
            return error.SessionInputByteBoundExceeded;
        }
        const facts = try self.loadDiscoveryFacts(
            io,
            layout,
            transcript_bytes_read,
            header_unreadable,
        );
        self.trace.antigravity_discovery = facts;
        try self.applySummaryAndArtifacts(facts);
        if (header_unreadable) {
            self.trace.session.lineage_conflict = true;
            self.trace.antigravity_limitations.worker_parent_unread = true;
            return;
        }
        if (facts.parent_cycle or facts.ancestor_unreadable or facts.sibling_probe_unreadable) {
            self.trace.session.lineage_conflict = true;
        }
        if (facts.ancestor_unreadable or facts.sibling_probe_unreadable) {
            self.trace.antigravity_limitations.worker_parent_unread = true;
        }
        if (layout.canonical_layout and
            (facts.subagent_state == .unreadable or
                facts.sibling_ambiguous or
                facts.sibling_worker_evidence or
                (self.sender_parent != null and facts.subagent_state != .parsed)))
        {
            self.trace.session.is_external_worker = true;
            try replaceOpt(self.allocator, &self.trace.session.parent_relation, "subagent");
            self.trace.session.lineage_conflict = true;
            self.trace.antigravity_limitations.worker_parent_unread = true;
            return;
        }
        if (facts.parent_id) |parent_id| {
            try self.applyWorkerParentLineage(io, layout, facts, parent_id);
        } else if (!self.trace.session.lineage_conflict) {
            if (self.trace.session.session_id) |sid| {
                try replaceOpt(self.allocator, &self.trace.session.root_session_id, sid);
            }
        }
    }

    fn applySummaryAndArtifacts(
        self: *AntigravityParser,
        facts: discovery_mod.Discovery,
    ) !void {
        self.trace.antigravity_limitations.artifacts_incomplete = facts.artifacts_incomplete;
        self.trace.antigravity_limitations.workspaces_incomplete = facts.workspaces_incomplete;
        if (facts.annotation_state == .unreadable) {
            self.trace.antigravity_limitations.annotation_unreadable = true;
        }
        switch (facts.summary_db_state) {
            .unreadable => self.trace.antigravity_limitations.summary_db_unavailable = true,
            .schema_unsupported => {
                self.trace.antigravity_limitations.summary_db_schema_unsupported = true;
            },
            .absent, .parsed => {},
        }
        if (facts.title orelse facts.summary_title) |title| {
            try replaceOpt(self.allocator, &self.trace.session.thread_name, title);
        }
        for (facts.workspace_paths.items) |ws| {
            try core.appendUniquePath(self.allocator, &self.trace.session.workspace_paths, ws);
        }
        for (facts.artifact_paths.items) |art| {
            try core.appendUniquePath(self.allocator, &self.trace.session.artifact_paths, art);
        }
        if (self.trace.session.first_user_prompt == null) {
            if (facts.summary_preview) |preview| {
                try core.recordPromptExcerpt(self.allocator, &self.trace.session, preview);
            }
        }
    }

    fn ancestorsAdmitted(
        self: *AntigravityParser,
        io: std.Io,
        layout: PathIdentity,
        facts: discovery_mod.Discovery,
        parent_id: []const u8,
    ) !bool {
        const admission = self.options.admission orelse return true;
        const dir = self.options.sidecar_dir orelse std.Io.Dir.cwd();
        if (admission.antigravity_ancestry == .discovered and
            admission.admits(self.trace.session.path) and
            !admission.hasExclusion()) return true;
        if (facts.ancestor_ids.items.len == 0) {
            return discovery_mod.parentTranscriptPresent(
                io,
                dir,
                self.allocator,
                layout,
                parent_id,
                admission,
            );
        }
        for (facts.ancestor_ids.items) |anc_id| {
            if (!try discovery_mod.parentTranscriptPresent(
                io,
                dir,
                self.allocator,
                layout,
                anc_id,
                admission,
            )) {
                return false;
            }
        }
        return true;
    }

    fn applyWorkerParentLineage(
        self: *AntigravityParser,
        io: std.Io,
        layout: PathIdentity,
        facts: discovery_mod.Discovery,
        parent_id: []const u8,
    ) !void {
        self.trace.session.is_external_worker = true;
        try replaceOpt(self.allocator, &self.trace.session.control_parent_session_id, parent_id);
        try replaceOpt(self.allocator, &self.trace.session.parent_relation, "subagent");
        if (facts.root_session_id) |root_id| {
            try replaceOpt(self.allocator, &self.trace.session.root_session_id, root_id);
        }
        if (facts.cwd) |cwd| {
            try replaceOpt(self.allocator, &self.trace.session.cwd, cwd);
        }
        const parent_missing = facts.parent_transcript_absent or
            !try self.ancestorsAdmitted(io, layout, facts, parent_id);
        if (parent_missing) {
            self.trace.session.lineage_conflict = true;
            self.trace.antigravity_limitations.worker_parent_missing = true;
        }
    }

    fn applySpawnCounts(self: *AntigravityParser) !void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.allocator);
        for (self.tools.spawned.items) |child| {
            const entry = try seen.getOrPut(self.allocator, child.conversation_id);
            if (entry.found_existing) continue;
            if (!self.summary) {
                if (child.turn_pos) |pos| self.trace.turns.items[pos].spawned_worker_count += 1;
            }
        }
        self.trace.session.spawned_worker_count = @intCast(seen.count());
    }

    fn applyDerivedCwd(self: *AntigravityParser) !void {
        if (self.trace.session.cwd != null) return;
        const workspaces = self.trace.session.workspace_paths.items;
        if (workspaces.len > 0) {
            self.trace.session.cwd = try self.allocator.dupe(u8, workspaces[0]);
            return;
        }
        for (self.tools.spawned.items) |child| {
            if (!child.inherits_workspace) continue;
            const uri = child.workspace_uri orelse continue;
            const decoded = (try decodeFileUriAlloc(self.allocator, uri)) orelse continue;
            self.trace.session.cwd = decoded;
            return;
        }
    }

    fn backfillMetadata(self: *AntigravityParser) !void {
        if (self.summary) return;
        const sid = self.trace.session.session_id;
        const cwd = self.trace.session.cwd;
        const title = self.trace.session.thread_name;
        for (self.trace.turns.items) |*turn| {
            if (turn.session_id == null and sid != null) {
                turn.session_id = try self.allocator.dupe(u8, sid.?);
            }
            std.debug.assert(turn.cwd == null and turn.thread_name == null);
            turn.cwd = cwd;
            turn.thread_name = title;
            turn.session_metadata_borrowed = true;
        }
        for (self.trace.tools.items) |*tool| {
            if (tool.session_id == null and sid != null) {
                tool.session_id = try self.allocator.dupe(u8, sid.?);
            }
            std.debug.assert(tool.cwd == null);
            tool.cwd = cwd;
            tool.cwd_borrowed = true;
        }
    }

    fn emitTokenEvents(self: *AntigravityParser) !void {
        const conflict = self.trace.session.lineage_conflict;
        var planner_model: ?[]u8 = null;
        for (self.pending_tokens.items) |*row| {
            if (row.kind == .planner and row.model != null) planner_model = row.model;
            const inherit = row.kind == .checkpoint and row.model == null;
            const resolved_turn = row.turn_index orelse
                if (row.occurrence_index < self.trace.occurrences.items.len)
                    self.trace.occurrences.items[row.occurrence_index].turn_index
                else
                    null;
            var event = core.TokenEventRecord{
                .occurrence_index = row.occurrence_index,
                .turn_index = resolved_turn,
                .has_total_usage = false,
                .has_last_usage = row.quantity.present,
                .usage_model = "per-request",
                .request_record = if (conflict) "unplaced" else "here",
                .usage_finality = row.finality.asSlice(),
                .quantity_state = @tagName(row.quantity.state),
                .cache_creation_input_tokens = null,
                .reasoning_output_tokens = null,
                .model = if (inherit) planner_model else row.model,
                .model_borrowed = inherit and planner_model != null,
            };
            row.model = null;
            errdefer event.deinit(self.allocator);
            event.request_key = if (row.step_index) |step| blk: {
                const key_prefix = self.trace.session.session_id orelse self.trace.session.path;
                break :blk try std.fmt.allocPrint(
                    self.allocator,
                    "{s}:step-{d}",
                    .{ key_prefix, step },
                );
            } else null;
            if (row.quantity.usable()) {
                event.input_tokens = row.quantity.input;
                event.cached_input_tokens = row.quantity.cached;
                event.output_tokens = row.quantity.output;
                event.total_tokens = row.quantity.total;
                event.last_input_tokens = row.quantity.input;
                event.last_cached_input_tokens = row.quantity.cached;
                event.last_output_tokens = row.quantity.output;
                event.last_total_tokens = row.quantity.total;
            }
            try self.trace.token_events.append(self.allocator, event);
        }
    }

    fn emitWorkerSelfEdge(self: *AntigravityParser) !void {
        const session = &self.trace.session;
        if (!session.is_external_worker or session.control_parent_session_id == null or
            session.session_id == null) return;
        const facts = self.trace.antigravity_discovery;
        var child_edge = core.SessionGraphEdge{};
        errdefer child_edge.deinit(self.allocator);
        child_edge.parent_session_id = try dupOpt(
            self.allocator,
            session.control_parent_session_id,
        );
        child_edge.worker_session_id = try dupOpt(self.allocator, session.session_id);
        child_edge.worker_path = try self.allocator.dupe(u8, session.path);
        if (facts) |f| {
            child_edge.agent_nickname = try dupOpt(self.allocator, f.agent_type);
            child_edge.agent_role = try dupOpt(self.allocator, f.agent_role);
            child_edge.worker_status = try dupOpt(self.allocator, f.worker_state);
        }
        try self.trace.graph_edges.append(self.allocator, child_edge);
    }

    const SidecarField = struct {
        text: ?[]u8 = null,
        claimed: bool = false,

        fn assign(self: *SidecarField, dest: *?[]u8, borrowed: *bool) void {
            if (dest.* != null) return;
            dest.* = self.text;
            borrowed.* = self.claimed;
            self.claimed = true;
        }

        fn deinit(self: *SidecarField, allocator: std.mem.Allocator) void {
            if (!self.claimed) freeOpt(allocator, self.text);
        }
    };

    const EdgeDefaults = struct {
        role: SidecarField = .{},
        nickname: SidecarField = .{},
        status: SidecarField = .{},

        fn deinit(self: *EdgeDefaults, allocator: std.mem.Allocator) void {
            self.role.deinit(allocator);
            self.nickname.deinit(allocator);
            self.status.deinit(allocator);
        }
    };

    fn emitEdges(
        self: *AntigravityParser,
        io: std.Io,
        layout: PathIdentity,
        transcript_bytes_read: usize,
    ) !void {
        try self.emitWorkerSelfEdge();
        const session = &self.trace.session;
        var child_map: std.StringHashMapUnmanaged(EdgeDefaults) = .empty;
        defer {
            var it = child_map.valueIterator();
            while (it.next()) |val| val.deinit(self.allocator);
            child_map.deinit(self.allocator);
        }
        if (layout.brain_base != null and session.session_id != null and
            self.tools.spawned.items.len > 0)
        {
            try self.loadChildSidecars(
                io,
                layout.brain_base.?,
                session.session_id.?,
                transcript_bytes_read,
                &child_map,
            );
        }
        for (self.tools.spawned.items) |*child| {
            var edge = core.SessionGraphEdge{};
            errdefer edge.deinit(self.allocator);
            edge.parent_session_id = try dupOpt(self.allocator, session.session_id);
            edge.worker_session_id = try self.allocator.dupe(u8, child.conversation_id);
            edge.parent_path = try self.allocator.dupe(u8, session.path);
            edge.call_id = try self.allocator.dupe(u8, child.call_id);
            edge.agent_role = try dupOpt(self.allocator, child.role);
            edge.agent_nickname = try dupOpt(self.allocator, child.type_name);
            edge.model = try dupOpt(self.allocator, child.model);
            edge.spawned_at = child.spawned_at;
            edge.batch_start = child.batch_start;
            child.spawned_at = null;
            child.batch_start = null;
            if (child_map.getPtr(child.conversation_id)) |defaults| {
                defaults.role.assign(&edge.agent_role, &edge.role_borrowed);
                defaults.nickname.assign(&edge.agent_nickname, &edge.nickname_borrowed);
                defaults.status.assign(&edge.worker_status, &edge.status_borrowed);
            }
            try self.trace.graph_edges.append(self.allocator, edge);
        }
    }

    fn loadChildSidecars(
        self: *AntigravityParser,
        io: std.Io,
        brain_base: []const u8,
        parent_id: []const u8,
        transcript_bytes_read: usize,
        child_map: *std.StringHashMapUnmanaged(EdgeDefaults),
    ) !void {
        var unique_ids: std.ArrayList([]const u8) = .empty;
        defer unique_ids.deinit(self.allocator);
        for (self.tools.spawned.items) |child| {
            if (child_map.contains(child.conversation_id)) continue;
            try child_map.put(self.allocator, child.conversation_id, .{});
            try unique_ids.append(self.allocator, child.conversation_id);
        }
        std.mem.sort([]const u8, unique_ids.items, {}, lessThanSlice);
        const dir = self.options.sidecar_dir orelse std.Io.Dir.cwd();
        var content_hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var mtime_hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var total_bytes: usize = 0;
        const facts = &self.trace.antigravity_discovery.?;
        for (unique_ids.items) |cid| {
            const prefix_used = facts.totalBytes() +| total_bytes;
            const remaining: ?usize = if (self.options.discovery_prefix)
                null
            else
                self.options.max_input_bytes -| transcript_bytes_read -| prefix_used;
            var read = try discovery_mod.readChildSidecarForParent(
                io,
                dir,
                self.allocator,
                brain_base,
                parent_id,
                cid,
                remaining,
            );
            defer read.deinit(self.allocator);
            hashChildSidecar(&content_hasher, &mtime_hasher, cid, read);
            total_bytes +|= read.bytes_len;
            if (read.info) |*info| {
                const defaults = child_map.getPtr(cid).?;
                defaults.role.text = info.role;
                defaults.nickname.text = info.type_name;
                defaults.status.text = info.state;
                info.role = null;
                info.type_name = null;
                info.state = null;
            }
        }
        facts.child_sidecars_count = unique_ids.items.len;
        facts.child_sidecars_digest = discovery_mod.digestOfSha256(&content_hasher);
        facts.child_sidecars_mtime_digest = discovery_mod.digestOfSha256(&mtime_hasher);
        facts.child_sidecars_bytes = total_bytes;
        self.trace.antigravity_discovery_bytes +|= total_bytes;
    }

    fn warn(self: *AntigravityParser, line: usize, description: []const u8) !void {
        const warning = try std.fmt.allocPrint(
            self.allocator,
            "{s}:{d}: {s}",
            .{ self.trace.session.path, line, description },
        );
        errdefer self.allocator.free(warning);
        try self.trace.warnings.append(self.allocator, warning);
    }
};

fn lessThanSlice(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

fn cachedDiscoveryMatches(
    parser: *const AntigravityParser,
    given: *const discovery_mod.Discovery,
    io: std.Io,
    dir: std.Io.Dir,
    layout: PathIdentity,
    header_unreadable: bool,
) !bool {
    if (!given.queried) return false;
    if (given.queried_header_unreadable != header_unreadable) return false;
    if (given.queried_first_line_is_user_input != parser.first_line_is_user_input) return false;
    if (parser.sender_parent) |expected| {
        const actual = given.queried_sender_parent orelse return false;
        if (!std.mem.eql(u8, actual, expected)) return false;
    } else if (given.queried_sender_parent != null) return false;
    return given.matchesSource(io, dir, parser.allocator, layout, parser.options.admission);
}

fn hashChildSidecar(
    content_hasher: *std.crypto.hash.sha2.Sha256,
    mtime_hasher: *std.crypto.hash.sha2.Sha256,
    child_id: []const u8,
    read: discovery_mod.ChildSidecarRead,
) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(child_id.len), .big);
    const state_byte = [_]u8{@backingInt(read.state)};
    content_hasher.update(&len_buf);
    content_hasher.update(child_id);
    content_hasher.update(&state_byte);
    content_hasher.update(&read.digest);

    mtime_hasher.update(&len_buf);
    mtime_hasher.update(child_id);
    mtime_hasher.update(&state_byte);
    var mtime_buf: [17]u8 = @splat(0);
    if (read.mtime_ns) |ns| {
        mtime_buf[0] = 1;
        std.mem.writeInt(i128, mtime_buf[1..17], ns, .big);
    }
    mtime_hasher.update(&mtime_buf);
}

fn applyTimestamp(
    allocator: std.mem.Allocator,
    session: *core.SessionRecord,
    timestamp: ?[]const u8,
) !void {
    if (session.start_time == null) session.start_time = try dupOpt(allocator, timestamp);
    if (timestamp) |value| try replaceOpt(allocator, &session.end_time, value);
}

pub fn rawPayloadJsonAlloc(
    allocator: std.mem.Allocator,
    root: std.json.ObjectMap,
    line: []const u8,
) ![]u8 {
    var exact = try usage_mod.exactRoot(allocator, root, line);
    defer if (exact) |*map| map.deinit(allocator);
    return payloadJsonWithoutThinkingAlloc(allocator, exact orelse root);
}

fn payloadJsonWithoutThinkingAlloc(
    allocator: std.mem.Allocator,
    root: std.json.ObjectMap,
) ![]u8 {
    var projected: std.json.ObjectMap = .empty;
    defer projected.deinit(allocator);
    var iter = root.iterator();
    while (iter.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "thinking")) continue;
        try projected.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
    }
    return std.json.Stringify.valueAlloc(
        allocator,
        std.json.Value{ .object = projected },
        .{},
    );
}

const batch_fixture =
    \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:00Z","tool_calls":[{"name":"invoke_subagent","args":{"Role":"custom"}},{"name":"invoke_subagent","args":{"TypeName":"local"}},{"name":"invoke_subagent"}]}
    \\{"step_index":1,"source":"SYSTEM","type":"GENERIC","status":"DONE","created_at":"2026-12-07T10:00:03Z","content":"Created At: 2026-12-07T10:00:01Z\n{\"conversationId\":\"20000000-0000-4000-8000-000000000002\"}"}
    \\{"step_index":2,"source":"SYSTEM","type":"GENERIC","status":"DONE","created_at":"2026-12-07T10:00:03Z","content":"{\"conversationId\":\"20000000-0000-4000-8000-000000000002\",\"workspaceUris\":[\"file:///work/project\"]}"}
    \\{"step_index":3,"source":"SYSTEM","type":"GENERIC","status":"DONE","created_at":"2026-12-07T10:00:03Z","content":"{\"conversationId\":\"20000000-0000-4000-8000-000000000002\"}"}
    \\{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"again"}
    \\{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"invalid","tool_calls":[{"name":"read_file"}]}
    \\{"step_index":6,"source":"SYSTEM","type":"GENERIC","status":"ERROR","created_at":"2026-12-07T10:00:04Z"}
;

fn exerciseBatch(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    options: core.TraceParseOptions,
) !void {
    const path = "brain/10000000-0000-4000-8000-000000000001/.system_generated/logs/" ++
        "transcript_full.jsonl";
    var opts = options;
    opts.sidecar_dir = dir;
    const io = std.testing.io;
    var trace = try core.parseSessionTraceBytes(io, allocator, path, batch_fixture, 0, opts);
    defer trace.deinit(allocator);
    const tools = trace.tools.items;
    const edges = trace.graph_edges.items;
    const count = opts.max_tools orelse 4;
    try std.testing.expectEqual(count, tools.len);
    try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
    try std.testing.expectEqualStrings("/work/project", trace.session.cwd.?);
    try std.testing.expectEqualStrings("Root Title", trace.session.thread_name.?);
    for (trace.turns.items) |turn| {
        try std.testing.expect(turn.thread_name.?.ptr == trace.session.thread_name.?.ptr);
        try std.testing.expect(turn.cwd.?.ptr == trace.session.cwd.?.ptr);
    }
    for (tools, 0..) |tool, i| {
        try std.testing.expect(tool.cwd.?.ptr == trace.session.cwd.?.ptr);
        if (i + 1 == count) {
            try std.testing.expectEqualStrings("invalid", tool.started_at.?);
            try std.testing.expect(tool.duration_ms == null);
        } else {
            const expected: i64 = if (i == 0) 2000 else 3000;
            try std.testing.expectEqual(expected, tool.duration_ms.?);
        }
    }
    if (!opts.include_session_edges) return std.testing.expectEqual(0, edges.len);
    try std.testing.expectEqual(3, edges.len);
    try std.testing.expectEqualStrings("2026-12-07T10:00:01Z", edges[0].spawned_at.?);
    try std.testing.expectEqualStrings("2026-12-07T10:00:00Z", edges[1].spawned_at.?);
    try std.testing.expect(edges[1].spawned_at.?.ptr == edges[2].spawned_at.?.ptr);
    if (count > 2) try std.testing.expect(tools[1].started_at.?.ptr == edges[1].spawned_at.?.ptr);
    try std.testing.expectEqualStrings("custom", edges[0].agent_role.?);
    try std.testing.expectEqualStrings("local", edges[1].agent_nickname.?);
    try std.testing.expectEqualStrings("Auditor", edges[2].agent_role.?);
    try std.testing.expectEqualStrings("research", edges[2].agent_nickname.?);
    try std.testing.expectEqualStrings("FINISHED", edges[2].worker_status.?);
    try std.testing.expect(edges[1].agent_role.?.ptr == edges[2].agent_role.?.ptr);
    try std.testing.expect(edges[0].agent_nickname.?.ptr == edges[2].agent_nickname.?.ptr);
    try std.testing.expect(edges[0].worker_status.?.ptr == edges[2].worker_status.?.ptr);
}

test "shared workspace, title, planner and sidecar fields survive eviction and overrides" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSidecarFixture(std.testing.io, tmp.dir);
    for ([_]?usize{ 0, 1, 2, 3, null }) |limit| {
        for ([_]bool{ false, true }) |edges| {
            try exerciseBatch(std.testing.allocator, tmp.dir, .{
                .max_tools = limit,
                .include_session_edges = edges,
                .include_occurrences = false,
            });
        }
    }
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseBatch,
        .{ tmp.dir, core.TraceParseOptions{ .max_tools = 3 } },
    );
}

fn batchAllocationCost(
    comptime read: anytype,
    digits: []const u8,
    calls: usize,
    batches: usize,
) !usize {
    const allocator = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (0..batches) |step| {
        try input.print(
            allocator,
            "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:00.{s}Z\",\"tool_calls\":[",
            .{ step, digits },
        );
        for (0..calls) |i| {
            if (i > 0) try input.append(allocator, ',');
            try input.appendSlice(allocator, "{\"name\":\"invoke_subagent\"}");
        }
        try input.appendSlice(allocator, "]}\n");
    }
    var counted = std.testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    var reader: std.Io.Reader = .fixed(input.items);
    var trace = try read(std.testing.io, counted.allocator(), "batch.jsonl", &reader, 0, .{
        .include_occurrences = false,
        .max_tools = if (batches == 1) null else 1,
    });
    defer trace.deinit(counted.allocator());
    try std.testing.expectEqual(@as(i64, 1), trace.session.turn_count);
    if (batches == 1) return counted.allocated_bytes;
    try std.testing.expectEqual(1, trace.tools.items.len);
    return counted.allocated_bytes - counted.freed_bytes;
}

test "planner timestamp storage is independent of batch width and discarded batches" {
    const long: [16 * 1024]u8 = @splat('0');
    inline for (test_readers) |read| {
        const short_growth = try batchAllocationCost(read, "0", 64, 1) -
            try batchAllocationCost(read, "0", 1, 1);
        const long_growth = try batchAllocationCost(read, &long, 64, 1) -
            try batchAllocationCost(read, &long, 1, 1);
        try std.testing.expect(long_growth <= short_growth + 4 * long.len);
    }
    const full = core.parseSessionTraceReader;
    const short_cost = try batchAllocationCost(full, "0", 1, 16);
    const long_cost = try batchAllocationCost(full, &long, 1, 16);
    try std.testing.expect(long_cost <= short_cost + 4 * long.len);
}

test "antigravity signature is disjoint from codex, claude, and pi records" {
    const valid =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"hi"}
    ;
    const negs = [_][]const u8{
        \\{"type":"session_meta","payload":{"id":"codex"}}
        ,
        \\{"type":"user","uuid":"u1","sessionId":"s1","message":{"role":"user","content":"hi"}}
        ,
        \\{"type":"session","id":"pi-1","version":3}
        ,
        \\{"step_index":-1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        ,
        \\{"step_index":0,"source":"OTHER","type":"USER_INPUT","status":"DONE"}
        ,
    };
    var parsed_ok = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, valid, .{});
    defer parsed_ok.deinit();
    try std.testing.expect(isAntigravitySignature(parsed_ok.value.object));
    for (negs) |raw| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
        defer parsed.deinit();
        try std.testing.expect(!isAntigravitySignature(parsed.value.object));
    }
}

test "antigravity parser redacts thinking, pairs tools, and normalizes usage and checkpoints" {
    const allocator = std.testing.allocator;
    const sample =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-07T10:00:00Z","content":"<USER_REQUEST>run check</USER_REQUEST>\n<SKILL>seq</SKILL>"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:01Z","model":"gemini-3","input_tokens":100,"cache_read_tokens":500,"output_tokens":40,"thinking":"SECRET_REASONING","content":"","tool_calls":[{"name":"run_command","args":{"CommandLine":"echo ok"}}]}
        \\{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-07T10:00:03Z","content":"Created At: 2026-12-07T10:00:01Z\nCompleted At: 2026-12-07T10:00:03Z\nCommand exited with code 0.\n\nCommand output:\n{\"ok\":true}\n"}
        \\{"step_index":3,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","created_at":"2026-12-07T10:00:04Z","input_tokens":50,"cache_read_tokens":10,"output_tokens":5}
        \\{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:05Z","model":"gemini-3","input_tokens":20,"cache_read_tokens":80,"output_tokens":15,"thinking":"MORE_SECRET","content":"All clear."}
        \\
    ;
    const id = "0a8b36b3-5fd2-47c6-98e4-908d21452104";
    const path = "/brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl";
    var trace = try core.parseSessionTraceBytes(std.testing.io, allocator, path, sample, 0, .{
        .include_token_events = true,
        .include_raw = true,
        .as_of_ns = 1_000_000_000,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqual(core.TraceSource.antigravity, trace.source);
    try std.testing.expectEqual(
        core.TraceFormat.antigravity_transcript_jsonl,
        trace.session.source_format,
    );
    try std.testing.expectEqualStrings(id, trace.session.session_id.?);
    try std.testing.expectEqual(@as(i64, 760), trace.session.input_tokens.?);
    try std.testing.expectEqual(@as(i64, 590), trace.session.cached_input_tokens.?);
    try std.testing.expectEqual(@as(i64, 60), trace.session.output_tokens.?);
    try std.testing.expectEqual(@as(i64, 820), trace.session.total_tokens.?);
    try std.testing.expectEqual(@as(usize, 3), trace.token_events.items.len);
    try std.testing.expectEqualStrings("run check", trace.turns.items[0].user_message.?);
    try std.testing.expect(trace.turns.items[0].has_compaction);
    try std.testing.expectEqualStrings("{\"ok\":true}\n", trace.tools.items[0].output_text.?);
    try std.testing.expectEqual(@as(?i64, 0), trace.tools.items[0].exit_code);
    for (trace.occurrences.items) |occ| {
        if (occ.text) |t| try std.testing.expect(std.mem.indexOf(u8, t, "SECRET") == null);
        if (occ.payload_json) |p| try std.testing.expect(std.mem.indexOf(u8, p, "SECRET") == null);
    }
    try std.testing.expect(
        std.mem.indexOf(u8, trace.occurrences.items[0].text.?, "<SKILL>") != null,
    );
}

fn setupSidecarFixture(io: std.Io, dir: std.Io.Dir) !void {
    const root_id = "10000000-0000-4000-8000-000000000001";
    const child_id = "20000000-0000-4000-8000-000000000002";
    const orphan_id = "30000000-0000-4000-8000-000000000003";
    try dir.createDirPath(io, "annotations");
    try dir.createDirPath(io, "brain/" ++ root_id ++ "/.system_generated/logs");
    try dir.createDirPath(io, "brain/" ++ root_id ++ "/.system_generated/subagents");
    try dir.createDirPath(io, "brain/" ++ child_id ++ "/.system_generated/logs");
    try dir.createDirPath(io, "brain/" ++ orphan_id ++ "/.system_generated/logs");
    try dir.writeFile(io, .{
        .sub_path = "annotations/" ++ root_id ++ ".pbtxt",
        .data = "title: \"Root Title\"\n",
    });
    try dir.writeFile(io, .{
        .sub_path = "brain/" ++ root_id ++ "/.system_generated/subagents/" ++ child_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ child_id ++ "\",\"subagentDescriptor\":" ++
            "{\"typeName\":\"research\",\"role\":\"Auditor\"},\"state\":\"FINISHED\"," ++
            "\"spawnStepIndex\":1,\"workspaceUris\":[\"file:///work/project\"]}\n",
    });
    try dir.writeFile(io, .{
        .sub_path = "brain/" ++ root_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-07T10:00:00Z","content":"go"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:01Z","model":"gemini-3","input_tokens":10,"cache_read_tokens":5,"output_tokens":3,"tool_calls":[{"name":"invoke_subagent","args":{"TypeName":"research","Role":"Auditor","Prompt":"check"}}]}
        \\{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-07T10:00:02Z","content":"Created the following subagent:\n{\"conversationId\":\"20000000-0000-4000-8000-000000000002\",\"workspaceUris\":[\"file:///work/project\"]}"}
        \\{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:03Z","model":"gemini-3","input_tokens":4,"cache_read_tokens":6,"output_tokens":2,"content":"ok"}
        \\
        ,
    });
    try dir.writeFile(io, .{
        .sub_path = "brain/" ++ child_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data =
        \\{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-07T10:00:01Z","content":"<SYSTEM_MESSAGE>[Message] sender=10000000-0000-4000-8000-000000000001 content=check</SYSTEM_MESSAGE>"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:02Z","model":"gemini-3","input_tokens":7,"cache_read_tokens":3,"output_tokens":2,"content":"audited"}
        \\
        ,
    });
    try dir.writeFile(io, .{
        .sub_path = "brain/" ++ orphan_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data =
        \\{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-07T10:00:01Z","content":"<SYSTEM_MESSAGE>[Message] sender=99999999-0000-4000-8000-000000000009 content=lost</SYSTEM_MESSAGE>"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:02Z","model":"gemini-3","input_tokens":7,"cache_read_tokens":3,"output_tokens":2,"content":"lost"}
        \\
        ,
    });
}

test "antigravity sidecars resolve nested workers, tier-2 cwd, annotations, and conflicts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSidecarFixture(io, tmp.dir);
    const root_id = "10000000-0000-4000-8000-000000000001";
    const child_id = "20000000-0000-4000-8000-000000000002";
    const orphan_id = "30000000-0000-4000-8000-000000000003";
    const root_log = "brain/" ++ root_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const child_log = "brain/" ++ child_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const orphan_log = "brain/" ++ orphan_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var root_trace = try core.parseSessionTrace(io, tmp.dir, allocator, root_log, .{
        .include_token_events = true,
        .as_of_ns = 0,
    });
    defer root_trace.deinit(allocator);
    try std.testing.expectEqualStrings("Root Title", root_trace.session.thread_name.?);
    try std.testing.expectEqualStrings("/work/project", root_trace.session.cwd.?);
    try std.testing.expectEqual(@as(i64, 1), root_trace.session.spawned_worker_count);
    try std.testing.expectEqual(@as(usize, 1), root_trace.graph_edges.items.len);
    var child_trace = try core.parseSessionTrace(io, tmp.dir, allocator, child_log, .{
        .include_token_events = true,
        .as_of_ns = 0,
    });
    defer child_trace.deinit(allocator);
    try std.testing.expect(child_trace.session.is_external_worker);
    try std.testing.expect(child_trace.session.parent_session_id == null);
    try std.testing.expectEqualStrings(root_id, child_trace.session.control_parent_session_id.?);
    try std.testing.expectEqualStrings(root_id, child_trace.session.root_session_id.?);
    try std.testing.expectEqualStrings("/work/project", child_trace.session.cwd.?);
    try std.testing.expect(!child_trace.session.lineage_conflict);
    try std.testing.expectEqualStrings("here", child_trace.token_events.items[0].request_record.?);
    var orphan_trace = try core.parseSessionTrace(io, tmp.dir, allocator, orphan_log, .{
        .include_token_events = true,
        .as_of_ns = 0,
    });
    defer orphan_trace.deinit(allocator);
    try std.testing.expect(orphan_trace.session.lineage_conflict);
    try std.testing.expect(orphan_trace.antigravity_limitations.worker_parent_unread);
    try std.testing.expectEqualStrings(
        "unplaced",
        orphan_trace.token_events.items[0].request_record.?,
    );
}

fn generateSpawnPairAlloc(allocator: std.mem.Allocator, step: usize) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
            "\"model\":\"gemini-3\",\"input_tokens\":4,\"cache_read_tokens\":1," ++
            "\"output_tokens\":2,\"content\":\"\"," ++
            "\"tool_calls\":[{{\"name\":\"invoke_subagent\"," ++
            "\"args\":{{\"TypeName\":\"research\",\"Role\":\"Helper\"}}}}]}}\n" ++
            "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"GENERIC\"," ++
            "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
            "\"content\":\"{{\\\"conversationId\\\":" ++
            "\\\"60000000-0000-4000-8000-0000000000{d:0>2}\\\"}}\"}}\n",
        .{ step, step % 60, step + 100, step % 60, step % 99 },
    );
}

fn generateSequenceLineAlloc(
    allocator: std.mem.Allocator,
    random: std.Random,
    step: usize,
) ![]u8 {
    const sec = step % 60;
    return switch (random.uintLessThan(u8, 9)) {
        0 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"content\":\"<USER_REQUEST>u{d}</USER_REQUEST>\"}}\n",
            .{ step, sec, step },
        ),
        1 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"model\":\"gemini-3\",\"input_tokens\":{d},\"cache_read_tokens\":{d}," ++
                "\"output_tokens\":{d},\"thinking\":\"HIDE\",\"content\":\"ans{d}\"}}\n",
            .{ step, sec, step + 1, step * 2, step + 3, step },
        ),
        2 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                "\"status\":\"CANCELED\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"model\":\"gemini-3\",\"content\":\"\"}}\n",
            .{ step, sec },
        ),
        3 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"input_tokens\":3,\"cache_read_tokens\":1,\"output_tokens\":1}}\n",
            .{ step, sec },
        ),
        4 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"content\":\"note\"}}\n",
            .{ step, sec },
        ),
        5 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"SYSTEM\",\"type\":\"ERROR_MESSAGE\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"error\":\"boom\"}}\n",
            .{ step, sec },
        ),
        6 => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                "\"status\":\"RUNNING\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"model\":\"gemini-3\",\"input_tokens\":2,\"cache_read_tokens\":0," ++
                "\"output_tokens\":1,\"content\":\"partial\"}}\n",
            .{ step, sec },
        ),
        7 => generateSpawnPairAlloc(allocator, step),
        else => std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                "\"status\":\"ERROR\",\"created_at\":\"2026-12-07T10:00:{d:0>2}Z\"," ++
                "\"model\":\"gemini-3\",\"error\":\"api_fail\"}}\n",
            .{ step, sec },
        ),
    };
}

fn countUsageObservations(events: []const core.TokenEventRecord) usize {
    var count: usize = 0;
    for (events) |event| {
        if (event.has_last_usage) count += 1;
    }
    return count;
}

test "antigravity summary oracle matches full parse across generated step sequences" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xa971_9a02);
    const random = prng.random();
    const path = "/brain/40000000-0000-4000-8000-000000000004/" ++
        ".system_generated/logs/transcript_full.jsonl";
    for (0..64) |_| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        const steps = 1 + random.uintLessThan(usize, 14);
        for (0..steps) |step| {
            const line = try generateSequenceLineAlloc(allocator, random, step);
            defer allocator.free(line);
            try buf.appendSlice(allocator, line);
        }
        var full = try core.parseSessionTraceBytes(std.testing.io, allocator, path, buf.items, 0, .{
            .include_token_events = true,
            .as_of_ns = 100 * std.time.ns_per_s,
        });
        defer full.deinit(allocator);
        var reader = std.Io.Reader.fixed(buf.items);
        var summary = try core.parseSessionSummaryTraceReader(
            std.testing.io,
            allocator,
            path,
            &reader,
            0,
            .{ .as_of_ns = 100 * std.time.ns_per_s },
        );
        defer summary.deinit(allocator);
        try std.testing.expectEqual(full.session.turn_count, summary.session.turn_count);
        try std.testing.expectEqual(full.session.input_tokens, summary.session.input_tokens);
        try std.testing.expectEqual(full.session.total_tokens, summary.session.total_tokens);
        try std.testing.expectEqual(full.session.is_ongoing, summary.session.is_ongoing);
        try std.testing.expectEqual(
            full.session.spawned_worker_count,
            summary.session.spawned_worker_count,
        );
        try std.testing.expectEqualStrings(
            full.session.status_reason orelse "",
            summary.session.status_reason orelse "",
        );
        try std.testing.expectEqual(
            full.session.token_usage_observation_count,
            summary.session.token_usage_observation_count,
        );
        try std.testing.expectEqual(
            @as(usize, @intCast(full.session.token_usage_observation_count)),
            countUsageObservations(full.token_events.items),
        );
    }
}

test "antigravity malformed canonical transcript keeps antigravity source and warnings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const bad_id = "51000000-0000-4000-8000-000000000051";
    const bad_path = "/brain/" ++ bad_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var malformed = try core.parseSessionTraceBytes(
        io,
        allocator,
        bad_path,
        "{not-json\n",
        0,
        .{},
    );
    defer malformed.deinit(allocator);
    try std.testing.expectEqual(core.TraceSource.antigravity, malformed.source);
    try std.testing.expect(malformed.source_unparsed);
    try std.testing.expectEqualStrings(bad_id, malformed.session.session_id.?);
    try std.testing.expectEqual(@as(usize, 1), malformed.warnings.items.len);
}

test "antigravity unreadable sibling-discovered sidecar sets lineage conflict" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "52000000-0000-4000-8000-000000000052";
    const c_id = "53000000-0000-4000-8000-000000000053";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{broken-sidecar",
    });
    const child_log = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = child_log,
        .data =
        \\{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-07T10:00:00Z","content":"no sender here"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:01Z","model":"gemini-3","input_tokens":5,"cache_read_tokens":0,"output_tokens":2,"content":"ok"}
        \\
        ,
    });
    var child = try core.parseSessionTrace(io, tmp.dir, allocator, child_log, .{
        .include_token_events = true,
        .as_of_ns = 0,
    });
    defer child.deinit(allocator);
    try std.testing.expect(child.session.lineage_conflict);
    try std.testing.expect(child.antigravity_limitations.worker_parent_unread);
    try std.testing.expectEqualStrings("unplaced", child.token_events.items[0].request_record.?);
}

test "antigravity empty canonical transcript and compact warnings are classified cleanly" {
    const allocator = std.testing.allocator;
    const base_id = "50000000-0000-4000-8000-000000000005";
    const empty_path = "/brain/" ++ base_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var empty = try core.parseSessionTraceBytes(std.testing.io, allocator, empty_path, "", 0, .{});
    defer empty.deinit(allocator);
    try std.testing.expectEqual(core.TraceSource.antigravity, empty.source);
    try std.testing.expect(empty.source_unparsed);
    try std.testing.expectEqualStrings(base_id, empty.session.session_id.?);
    const compact_path = "/brain/" ++ base_id ++ "/.system_generated/logs/transcript.jsonl";
    const compact_body =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"hi","truncated_fields":["content"]}
        \\
    ;
    var compact = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        compact_path,
        compact_body,
        0,
        .{},
    );
    defer compact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), compact.warnings.items.len);
}

fn checkpointAllocationCost(model: []const u8, count: usize) !usize {
    const allocator = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.print(
        allocator,
        "{{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"model\":\"{s}\",\"input_tokens\":1,\"output_tokens\":1}}\n",
        .{model},
    );
    for (0..count) |i| {
        try input.print(
            allocator,
            "{{\"step_index\":{d},\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
                "\"status\":\"DONE\",\"input_tokens\":1,\"output_tokens\":1}}\n",
            .{i + 1},
        );
    }
    var counted = std.testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        counted.allocator(),
        "models.jsonl",
        input.items,
        0,
        .{ .include_token_events = true, .include_occurrence_payloads = false },
    );
    defer trace.deinit(counted.allocator());
    try std.testing.expectEqual(count + 1, trace.token_events.items.len);
    try std.testing.expectEqual(@as(i64, @intCast(2 * (count + 1))), trace.session.total_tokens.?);
    for (trace.token_events.items) |event| {
        try std.testing.expectEqualStrings(model, event.model.?);
    }
    return counted.allocated_bytes;
}

test "checkpoint allocation cost is independent of inherited model length" {
    const short = "m";
    const long: [16 * 1024]u8 = @splat('m');
    const short_growth = try checkpointAllocationCost(short, 64) -
        try checkpointAllocationCost(short, 0);
    const long_growth = try checkpointAllocationCost(&long, 64) -
        try checkpointAllocationCost(&long, 0);
    try std.testing.expect(long_growth <= short_growth + long.len);
}

test "only explicit accepted planner models change checkpoint inheritance" {
    const checkpoint = ",\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\",\"status\":\"DONE\"," ++
        "\"input_tokens\":1,\"output_tokens\":1";
    const planner = ",\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\"";
    const sample = "{\"step_index\":0" ++ checkpoint ++ "}\n" ++
        "{\"step_index\":1" ++ planner ++ ",\"model\":\"first\"}\n" ++
        "{\"step_index\":2" ++ checkpoint ++ "}\n" ++
        "{\"step_index\":3" ++ checkpoint ++ ",\"model\":\"own\"}\n" ++
        "{\"step_index\":4" ++ planner ++ "}\n" ++
        "{\"step_index\":4" ++ planner ++ ",\"model\":\"rejected\"}\n" ++
        "{\"step_index\":4" ++ checkpoint ++ "}\n" ++
        "{\"step_index\":5" ++ checkpoint ++ "}\n" ++
        "{\"step_index\":6" ++ planner ++ ",\"model\":\"next\"}\n" ++
        "{\"step_index\":7" ++ checkpoint ++ "}\n";
    const expected = [_]?[]const u8{
        null, "first", "first", "own", null, "rejected", "first", "first", "next", "next",
    };
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "models.jsonl",
        sample,
        0,
        .{ .include_token_events = true },
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("next", trace.session.model.?);
    try std.testing.expectEqual(expected.len, trace.token_events.items.len);
    for (trace.token_events.items, expected) |event, model| {
        try std.testing.expectEqualDeep(model, event.model);
    }
}

fn exerciseAntigravityOom(allocator: std.mem.Allocator) !void {
    const sample =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-07T10:00:00Z","content":"<USER_REQUEST>oom</USER_REQUEST>"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:01Z","model":"gemini-3","input_tokens":10,"cache_read_tokens":5,"output_tokens":3,"thinking":"hide","content":"","tool_calls":[{"name":"run_command","args":{"CommandLine":"true"}}]}
        \\{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-07T10:00:02Z","content":"Created At: 2026-12-07T10:00:01Z\nCompleted At: 2026-12-07T10:00:02Z\nCommand exited with code 0.\n\nCommand output:\nok\n"}
        \\{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T10:00:03Z","model":"gemini-3","input_tokens":4,"cache_read_tokens":2,"output_tokens":1,"content":"done"}
        \\{"step_index":4,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","input_tokens":2,"output_tokens":1}
        \\
    ;
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "0a8b36b3-5fd2-47c6-98e4-908d21452104.jsonl",
        sample,
        0,
        .{ .include_token_events = true, .include_raw = true, .as_of_ns = 0 },
    );
    defer trace.deinit(allocator);
}

test "antigravity parser releases all memory on every allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseAntigravityOom,
        .{},
    );
}

test "root_session_id, flat subagent conflict, and opener turn_index" {
    const allocator = std.testing.allocator;
    const root_id = "80000000-0000-4000-8000-000000000001";
    const root_body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"hi\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\"," ++
        "\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"ok\"}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++
        "80000000-0000-4000-8000-000000000002 content=wake\"}\n" ++
        "{\"step_index\":3,\"source\":\"MODEL\"," ++
        "\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"done2\"}\n";
    var root_trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        root_id ++ ".jsonl",
        root_body,
        0,
        .{},
    );
    defer root_trace.deinit(allocator);
    try std.testing.expectEqualStrings(root_id, root_trace.session.root_session_id.?);
    try std.testing.expectEqual(@as(?i64, 2), root_trace.occurrences.items[2].turn_index);

    const flat_sub =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++
        "80000000-0000-4000-8000-000000000001 content=go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":5,\"cache_read_tokens\":0," ++
        "\"output_tokens\":2,\"content\":\"ok\"}\n";
    var sub_trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "80000000-0000-4000-8000-000000000002.jsonl",
        flat_sub,
        0,
        .{ .include_token_events = true },
    );
    defer sub_trace.deinit(allocator);
    try std.testing.expect(!sub_trace.session.lineage_conflict);
    try std.testing.expect(!sub_trace.antigravity_limitations.worker_parent_unread);
    try std.testing.expectEqualStrings("here", sub_trace.token_events.items[0].request_record.?);
    try std.testing.expectEqual(@as(?i64, 1), sub_trace.occurrences.items[0].turn_index);
}

test "parser validates post-decision records and syncs tools across cancel and error" {
    const allocator = std.testing.allocator;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"CANCELED\",\"tool_calls\":[{\"name\":\"run_command\"," ++
        "\"args\":{\"CommandLine\":\"ls\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"next\"}\n" ++
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\"," ++
        "\"args\":{\"TypeName\":\"t\",\"Role\":\"r\",\"Prompt\":\"p\"}},123]}\n" ++
        "{\"step_index\":4,\"source\":\"MODEL\",\"type\":\"GENERIC\",\"status\":\"ERROR\"," ++
        "\"content\":\"{\\\"conversationId\\\":" ++
        "\\\"80000000-0000-4000-8000-000000000099\\\"}\"}\n" ++
        "{\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\"," ++
        "\"input_tokens\":1,\"cache_read_tokens\":0,\"output_tokens\":1,\"content\":\"bad\"}\n";
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "80000000-0000-4000-8000-000000000003.jsonl",
        body,
        0,
        .{ .include_token_events = true },
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
    try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
    try std.testing.expectEqual(@as(usize, 1), trace.tools.items.len);
    try std.testing.expectEqual(@as(i64, 1), trace.turns.items[1].tool_count);
    try std.testing.expect(trace.warnings.items.len >= 1);
    try std.testing.expectEqual(@as(usize, 3), trace.token_events.items.len);
    try std.testing.expect(trace.token_events.items[2].request_key == null);
    try std.testing.expect(trace.session.total_tokens == null);
    try std.testing.expectEqual(@as(i64, 1), trace.session.token_usage_observation_count);
    const missing_step_occ = trace.occurrences.items[trace.occurrences.items.len - 1];
    try std.testing.expect(missing_step_occ.native_id == null);
    try std.testing.expect(missing_step_occ.message_id == null);
}

test "parser reconciles stale cached discovery when body sender_parent differs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "80000000-0000-4000-8000-000000000041";
    const c_id = "80000000-0000-4000-8000-000000000042";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"r\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++
            "\",\"workspaceUris\":[\"file:///repo-fresh\"]}\n",
    });
    const body =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ p_id ++ " content=go\"}\n";
    const stale = discovery_mod.Discovery{};
    const path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var trace = try core.parseSessionTraceBytes(io, allocator, path, body, 0, .{
        .sidecar_dir = tmp.dir,
        .antigravity_discovery = &stale,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqualStrings(p_id, trace.session.control_parent_session_id.?);
    try std.testing.expectEqualStrings("/repo-fresh", trace.session.cwd.?);
    try std.testing.expect(trace.antigravity_discovery_bytes > 0);
}

test "parser preserves direct parent on broken ancestor and redacts fallback thinking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "80000000-0000-4000-8000-000000000051";
    const m_id = "80000000-0000-4000-8000-000000000052";
    const g_id = "80000000-0000-4000-8000-000000000053";
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ r_id ++ " content=go\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ g_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ g_id ++
            "\",\"workspaceUris\":[\"file:///repo-tier1\"]}\n",
    });
    const g_body =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ m_id ++ " content=sub\"}\n" ++
        "{\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\"," ++
        "\"thinking\":\"SECRET_THOUGHT\",\"content\":\"bad\"}\n";
    const g_path = "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl";
    var trace = try core.parseSessionTraceBytes(io, allocator, g_path, g_body, 0, .{
        .sidecar_dir = tmp.dir,
        .include_occurrences = true,
        .include_occurrence_payloads = true,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqualStrings(m_id, trace.session.control_parent_session_id.?);
    try std.testing.expectEqualStrings("/repo-tier1", trace.session.cwd.?);
    try std.testing.expect(trace.session.root_session_id == null);
    try std.testing.expect(trace.session.lineage_conflict);
    try std.testing.expect(trace.antigravity_limitations.worker_parent_unread);
    try std.testing.expectEqual(@as(usize, 1), trace.graph_edges.items.len);
    const payload = trace.occurrences.items[1].payload_json.?;
    try std.testing.expect(std.mem.indexOf(u8, payload, "SECRET_THOUGHT") == null);
}

test "parser reuses orphan discovery cache and keeps sibling probe on nonzero USER_INPUT" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "80000000-0000-4000-8000-000000000061";
    const c_id = "80000000-0000-4000-8000-000000000062";
    const w_id = "80000000-0000-4000-8000-000000000063";
    try tmp.dir.createDirPath(io, "annotations");
    try tmp.dir.writeFile(io, .{
        .sub_path = "annotations/" ++ c_id ++ ".pbtxt",
        .data = "title: \"Orphan\"\n",
    });
    const c_path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const c_body =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ p_id ++ " content=sub\"}\n";
    var cached = try discovery_mod.readDiscovery(
        io,
        tmp.dir,
        allocator,
        PathIdentity.read(c_path),
        p_id,
        false,
        null,
    );
    defer cached.deinit(allocator);
    var orphan = try core.parseSessionTraceBytes(io, allocator, c_path, c_body, 0, .{
        .sidecar_dir = tmp.dir,
        .antigravity_discovery = &cached,
    });
    defer orphan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), orphan.antigravity_discovery_bytes);

    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ w_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ w_id ++ "\"}\n",
    });
    const w_path = "brain/" ++ w_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const w_body =
        "{\"step_index\":3,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"later\"}\n";
    var linked = try core.parseSessionTraceBytes(io, allocator, w_path, w_body, 0, .{
        .sidecar_dir = tmp.dir,
    });
    defer linked.deinit(allocator);
    try std.testing.expectEqualStrings(p_id, linked.session.control_parent_session_id.?);
}

test "parser distinguishes speculative sibling unreadability from ambiguous worker conflict" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "80000000-0000-4000-8000-000000000071";
    const p2 = "80000000-0000-4000-8000-000000000072";
    const c_id = "80000000-0000-4000-8000-000000000073";
    const c_path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const body =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"no sender\"}\n";
    var probe_fail = try discovery_mod.readDiscovery(
        io,
        tmp.dir,
        allocator,
        PathIdentity.read(c_path),
        null,
        false,
        null,
    );
    defer probe_fail.deinit(allocator);
    probe_fail.sibling_probe_unreadable = true;
    var spec = try core.parseSessionTraceBytes(io, allocator, c_path, body, 0, .{
        .sidecar_dir = tmp.dir,
        .antigravity_discovery = &probe_fail,
    });
    defer spec.deinit(allocator);
    try std.testing.expect(!spec.session.is_external_worker);
    try std.testing.expect(spec.session.parent_relation == null);
    try std.testing.expect(spec.session.lineage_conflict);
    try std.testing.expect(spec.antigravity_limitations.worker_parent_unread);
    try std.testing.expect(spec.session.root_session_id == null);

    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated/subagents");
    const sc = "{\"conversationId\":\"" ++ c_id ++ "\"}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = sc,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p2 ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = sc,
    });
    var amb = try core.parseSessionTraceBytes(io, allocator, c_path, body, 0, .{
        .sidecar_dir = tmp.dir,
    });
    defer amb.deinit(allocator);
    try std.testing.expect(amb.session.is_external_worker);
    try std.testing.expectEqualStrings("subagent", amb.session.parent_relation.?);
    try std.testing.expect(amb.session.lineage_conflict);
    try std.testing.expect(amb.antigravity_limitations.worker_parent_unread);
}

test "parser enforces shared max_input_bytes across transcript, discovery, and child sidecars" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSidecarFixture(io, tmp.dir);
    const root_id = "10000000-0000-4000-8000-000000000001";
    const child_id = "20000000-0000-4000-8000-000000000002";
    const root_log = "brain/" ++ root_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const log_stat = try tmp.dir.statFile(io, root_log, .{});
    const ann_stat = try tmp.dir.statFile(io, "annotations/" ++ root_id ++ ".pbtxt", .{});
    const child_sc = "brain/" ++ root_id ++ "/.system_generated/subagents/" ++ child_id ++ ".json";
    const sc_stat = try tmp.dir.statFile(io, child_sc, .{});
    const exact_total: usize = @intCast(log_stat.size + ann_stat.size + sc_stat.size);
    const transcript_only: usize = @intCast(log_stat.size);
    try std.testing.expect(exact_total > transcript_only);

    var ok = try core.parseSessionTrace(io, tmp.dir, allocator, root_log, .{
        .max_input_bytes = exact_total,
        .as_of_ns = 0,
    });
    defer ok.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), ok.graph_edges.items.len);

    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        core.parseSessionTrace(io, tmp.dir, allocator, root_log, .{
            .max_input_bytes = exact_total - 1,
            .as_of_ns = 0,
        }),
    );
    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        core.parseSessionSummaryTrace(io, tmp.dir, allocator, root_log, .{
            .max_input_bytes = transcript_only,
            .as_of_ns = 0,
        }),
    );
}

test "first-record hint parity ignores missing-status line 1 across direct and ancestor parses" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "90000000-0000-4000-8000-000000000001";
    const g_id = "90000000-0000-4000-8000-000000000009";
    const m_id = "90000000-0000-4000-8000-000000000002";
    const c_id = "90000000-0000-4000-8000-000000000003";
    const u_id = "90000000-0000-4000-8000-000000000004";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ u_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ m_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ m_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ u_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ u_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const m_log = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = m_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"content\":\"[Message] sender=" ++ g_id ++ " content=go\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"content\":\"ok\"}\n",
    });
    const c_log = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = c_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ m_id ++ " content=sub\"}\n",
    });
    const u_log = "brain/" ++ u_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = u_log,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"content\":\"no status\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"content\":\"ok\"}\n",
    });
    var m_trace = try core.parseSessionTrace(io, tmp.dir, allocator, m_log, .{});
    defer m_trace.deinit(allocator);
    var c_trace = try core.parseSessionTrace(io, tmp.dir, allocator, c_log, .{});
    defer c_trace.deinit(allocator);
    var u_trace = try core.parseSessionTrace(io, tmp.dir, allocator, u_log, .{});
    defer u_trace.deinit(allocator);
    try std.testing.expectEqualStrings(p_id, m_trace.session.control_parent_session_id.?);
    try std.testing.expectEqualStrings(p_id, m_trace.session.root_session_id.?);
    try std.testing.expectEqualStrings(p_id, c_trace.session.root_session_id.?);
    try std.testing.expect(!m_trace.session.lineage_conflict);
    try std.testing.expect(!c_trace.session.lineage_conflict);
    try std.testing.expectEqualStrings(p_id, u_trace.session.control_parent_session_id.?);
}

test "unkeyed usage records void totals and discovery_prefix ignores line-limit sidecar squeeze" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"cache_read_tokens\":0,\"output_tokens\":5}\n" ++
        "{\"step_index\":-1,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
        "\"status\":\"DONE\",\"input_tokens\":3,\"cache_read_tokens\":0,\"output_tokens\":2}\n";
    var trace = try core.parseSessionTraceBytes(
        io,
        allocator,
        "80000000-0000-4000-8000-000000000090.jsonl",
        body,
        0,
        .{ .include_token_events = true },
    );
    defer trace.deinit(allocator);
    try std.testing.expect(trace.session.total_tokens == null);
    try std.testing.expectEqual(@as(i64, 2), trace.session.token_usage_observation_count);
    try std.testing.expectEqual(@as(usize, 2), trace.token_events.items.len);
    try std.testing.expect(trace.token_events.items[0].request_key != null);
    try std.testing.expect(trace.token_events.items[1].request_key == null);
    try std.testing.expectEqualStrings("usable", trace.token_events.items[1].quantity_state.?);
    try std.testing.expect(trace.occurrences.items[2].native_id == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cid = "80000000-0000-4000-8000-000000000091";
    try tmp.dir.createDirPath(io, "annotations");
    try tmp.dir.createDirPath(io, "brain/" ++ cid ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "annotations/" ++ cid ++ ".pbtxt",
        .data = "title: \"Exact Prefix Boundary\"\n",
    });
    const header =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n";
    const path = "brain/" ++ cid ++ "/.system_generated/logs/transcript_full.jsonl";
    var reader = std.Io.Reader.fixed(header);
    var summary = try core.parseSessionSummaryTraceReader(io, allocator, path, &reader, 0, .{
        .sidecar_dir = tmp.dir,
        .max_input_bytes = header.len - 1,
        .discovery_prefix = true,
    });
    defer summary.deinit(allocator);
    try std.testing.expectEqualStrings("Exact Prefix Boundary", summary.session.thread_name.?);
    try std.testing.expect(summary.antigravity_discovery_bytes > 0);
}

test "unkeyed non-DONE, unknown status, and unknown source/type usage fail closed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const unkeyed_body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5}\n" ++
        "{\"step_index\":-1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"CANCELED\",\"input_tokens\":3,\"output_tokens\":2}\n" ++
        "{\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\",\"status\":\"RUNNING\"," ++
        "\"input_tokens\":1,\"output_tokens\":1}\n" ++
        "{\"step_index\":2,\"source\":\"BOGUS\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":4,\"output_tokens\":1}\n" ++
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"FUTURE_REC\"," ++
        "\"status\":\"DONE\",\"input_tokens\":2,\"output_tokens\":1}\n";
    var t1 = try core.parseSessionTraceBytes(io, allocator, "u1.jsonl", unkeyed_body, 0, .{
        .include_token_events = true,
    });
    defer t1.deinit(allocator);
    try std.testing.expect(t1.session.total_tokens == null);
    try std.testing.expectEqual(@as(i64, 5), t1.session.token_usage_observation_count);
    try std.testing.expectEqual(@as(usize, 5), t1.token_events.items.len);
    for (t1.token_events.items[1..]) |ev| {
        try std.testing.expect(ev.request_key == null);
        try std.testing.expectEqualStrings("final", ev.usage_finality.?);
    }

    const unknown_status =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"input_tokens\":7}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
        "\"status\":\"WEIRD\",\"input_tokens\":3}\n";
    var t2 = try core.parseSessionTraceBytes(io, allocator, "u2.jsonl", unknown_status, 0, .{
        .include_token_events = true,
    });
    defer t2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), t2.token_events.items.len);
    try std.testing.expect(t2.token_events.items[0].usage_finality == null);
    try std.testing.expect(t2.token_events.items[1].usage_finality == null);
    try std.testing.expectEqual(@as(usize, 2), t2.warnings.items.len);
}

test "default parseSessionTrace without admission flags deleted parent transcript" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "91000000-0000-4000-8000-000000000001";
    const c_id = "91000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const c_log = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = c_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ p_id ++ " content=go\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":5,\"output_tokens\":2,\"content\":\"ok\"}\n",
    });
    var trace = try core.parseSessionTrace(io, tmp.dir, allocator, c_log, .{
        .include_token_events = true,
    });
    defer trace.deinit(allocator);
    try std.testing.expect(trace.session.lineage_conflict);
    try std.testing.expect(trace.antigravity_limitations.worker_parent_missing);
    try std.testing.expectEqualStrings("unplaced", trace.token_events.items[0].request_record.?);
}

test "unaccountable usage voids affected turn totals including pending opener and mid-turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const mid_turn =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5," ++
        "\"tool_calls\":[{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"true\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"content\":\"ok\",\"input_tokens\":50,\"output_tokens\":2}\n" ++
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":4,\"output_tokens\":1,\"content\":\"done\"}\n";
    var t1 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "turn-void-generic.jsonl",
        mid_turn,
        0,
        .{ .include_token_events = true },
    );
    defer t1.deinit(allocator);
    try std.testing.expect(t1.session.total_tokens == null);
    try std.testing.expect(t1.turns.items[0].total_tokens == null);

    const missing_step_mid =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"RUNNING\",\"input_tokens\":10,\"output_tokens\":5}\n" ++
        "{\"step_index\":-1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":3,\"output_tokens\":1}\n";
    var t2 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "turn-void-unkeyed.jsonl",
        missing_step_mid,
        0,
        .{ .include_token_events = true },
    );
    defer t2.deinit(allocator);
    try std.testing.expect(t2.session.total_tokens == null);
    try std.testing.expect(t2.turns.items[0].total_tokens == null);

    const opener_usage =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"wake\",\"input_tokens\":7,\"output_tokens\":1}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5,\"content\":\"done\"}\n";
    var t3 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "turn-void-opener.jsonl",
        opener_usage,
        0,
        .{ .include_token_events = true },
    );
    defer t3.deinit(allocator);
    try std.testing.expect(t3.session.total_tokens == null);
    try std.testing.expect(t3.turns.items[0].total_tokens == null);
    try std.testing.expectEqual(@as(?i64, 1), t3.token_events.items[0].turn_index);
}

test "post-error SYSTEM_MESSAGE and GENERIC usage never void prior errored turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const errored_prefix =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"ERROR\",\"input_tokens\":10,\"output_tokens\":5,\"error\":\"boom\"}\n";

    var t1 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "errored-then-opener.jsonl",
        errored_prefix ++
            "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"wake\",\"input_tokens\":7,\"output_tokens\":1}\n" ++
            "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":20,\"output_tokens\":4,\"content\":\"ok\"}\n",
        0,
        .{ .include_token_events = true },
    );
    defer t1.deinit(allocator);
    try std.testing.expect(t1.session.total_tokens == null);
    try std.testing.expectEqual(@as(?i64, 15), t1.turns.items[0].total_tokens);
    try std.testing.expect(t1.turns.items[1].total_tokens == null);
    try std.testing.expectEqual(@as(?i64, 2), t1.token_events.items[1].turn_index);

    var t2 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "errored-then-generic.jsonl",
        errored_prefix ++
            "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
            "\"status\":\"DONE\",\"content\":\"stray\",\"input_tokens\":4,\"output_tokens\":1}\n",
        0,
        .{ .include_token_events = true },
    );
    defer t2.deinit(allocator);
    try std.testing.expect(t2.session.total_tokens == null);
    try std.testing.expectEqual(@as(?i64, 15), t2.turns.items[0].total_tokens);
    try std.testing.expect(t2.token_events.items[1].turn_index == null);

    var t3 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "errored-then-null-sys.jsonl",
        errored_prefix ++
            "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":4,\"output_tokens\":1}\n",
        0,
        .{ .include_token_events = true },
    );
    defer t3.deinit(allocator);
    try std.testing.expect(t3.session.total_tokens == null);
    try std.testing.expectEqual(@as(?i64, 15), t3.turns.items[0].total_tokens);
}

test "pending opener captures unkeyed and unknown-type usage without touching errored turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var t1 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "opener-then-unkeyed.jsonl",
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"wake\"}\n" ++
            "{\"step_index\":-1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":7,\"output_tokens\":1}\n" ++
            "{\"step_index\":2,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5,\"content\":\"ok\"}\n",
        0,
        .{ .include_token_events = true },
    );
    defer t1.deinit(allocator);
    try std.testing.expect(t1.session.total_tokens == null);
    try std.testing.expect(t1.turns.items[0].total_tokens == null);

    var t2 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "errored-opener-unknown-type.jsonl",
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"ERROR\",\"input_tokens\":10,\"output_tokens\":5,\"error\":\"boom\"}\n" ++
            "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"wake\"}\n" ++
            "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"FUTURE_STEP\"," ++
            "\"status\":\"DONE\",\"input_tokens\":6,\"output_tokens\":2}\n" ++
            "{\"step_index\":4,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5,\"content\":\"ok\"}\n",
        0,
        .{ .include_token_events = true },
    );
    defer t2.deinit(allocator);
    try std.testing.expectEqual(@as(?i64, 15), t2.turns.items[0].total_tokens);
    try std.testing.expect(t2.turns.items[1].total_tokens == null);
    try std.testing.expect(t2.occurrences.items[3].turn_index == null);

    var t3 = try core.parseSessionTraceBytes(
        io,
        allocator,
        "errored-retry-unkeyed.jsonl",
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"ERROR\",\"input_tokens\":10,\"output_tokens\":5,\"error\":\"boom\"}\n" ++
            "{\"step_index\":-1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":3,\"output_tokens\":1}\n" ++
            "{\"step_index\":2,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5,\"content\":\"ok\"}\n",
        0,
        .{ .include_token_events = true },
    );
    defer t3.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), t3.turns.items.len);
    try std.testing.expect(t3.turns.items[0].total_tokens == null);
}

test "duplicate step_index, unknown finality, and post-turn checkpoint enforce parser invariants" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dup_body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":100,\"output_tokens\":50,\"content\":\"a\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":100,\"output_tokens\":50,\"content\":\"b\"," ++
        "\"tool_calls\":[{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"ls\"}}]}\n";
    var dup = try core.parseSessionTraceBytes(io, allocator, "dup-step.jsonl", dup_body, 0, .{
        .include_token_events = true,
    });
    defer dup.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), dup.warnings.items.len);
    try std.testing.expect(dup.session.total_tokens == null);
    try std.testing.expect(dup.turns.items[0].total_tokens == null);
    try std.testing.expectEqual(@as(usize, 0), dup.tools.items.len);
    try std.testing.expect(dup.occurrences.items[2].native_id == null);
    try std.testing.expectEqualStrings(
        "dup-step.jsonl:step-1",
        dup.token_events.items[0].request_key.?,
    );
    try std.testing.expect(dup.token_events.items[1].request_key == null);

    const unk_body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"PENDING_RETRY\",\"input_tokens\":10,\"output_tokens\":5}\n" ++
        "{\"step_index\":2,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":20,\"output_tokens\":5,\"content\":\"done\"}\n" ++
        "{\"step_index\":3,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
        "\"status\":\"DONE\",\"input_tokens\":5,\"output_tokens\":2}\n";
    var unk = try core.parseSessionTraceBytes(io, allocator, "unk-cp.jsonl", unk_body, 0, .{
        .include_token_events = true,
        .as_of_ns = 10 * std.time.ns_per_s,
    });
    defer unk.deinit(allocator);
    try std.testing.expect(unk.session.total_tokens == null);
    try std.testing.expect(unk.turns.items[0].total_tokens == null);
    try std.testing.expectEqual(@as(usize, 1), unk.turns.items.len);
    try std.testing.expect(!unk.session.is_ongoing);
    try std.testing.expect(unk.token_events.items[2].turn_index == null);
}

test "content-less SYSTEM_MESSAGE preserves pending_opener occurrence and propagates taint" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const body =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++
        "0a8b36b3-5fd2-47c6-98e4-908d21452104 content=hello\"}\n" ++
        "{\"step_index\":1,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":4,\"output_tokens\":1}\n" ++
        "{\"step_index\":2,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5,\"content\":\"ok\"}\n";
    var trace = try core.parseSessionTraceBytes(io, allocator, "sys-null.jsonl", body, 0, .{
        .include_token_events = true,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expectEqualStrings("peer", trace.turns.items[0].origin.?);
    try std.testing.expectEqualStrings("hello", trace.turns.items[0].user_message.?);
    try std.testing.expectEqual(@as(?i64, 1), trace.occurrences.items[0].turn_index);
    try std.testing.expect(trace.occurrences.items[1].turn_index == null);
    try std.testing.expect(trace.session.total_tokens == null);
    try std.testing.expect(trace.turns.items[0].total_tokens == null);
}

test "usage-bearing GENERIC taints queued pending_opener and usageless unkeyed planner voids" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const gen_body =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"wake up\"}\n" ++
        "{\"step_index\":1,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"input_tokens\":7,\"output_tokens\":2}\n" ++
        "{\"step_index\":2,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5,\"content\":\"ok\"}\n";
    var gen = try core.parseSessionTraceBytes(io, allocator, "gen-pend.jsonl", gen_body, 0, .{
        .include_token_events = true,
    });
    defer gen.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), gen.turns.items.len);
    try std.testing.expect(gen.session.total_tokens == null);
    try std.testing.expect(gen.turns.items[0].total_tokens == null);

    const unkeyed_body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"RUNNING\",\"input_tokens\":10,\"output_tokens\":5}\n" ++
        "{\"step_index\":-1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"done\"}\n";
    var unkeyed = try core.parseSessionTraceBytes(
        io,
        allocator,
        "unkeyed.jsonl",
        unkeyed_body,
        0,
        .{ .include_token_events = true },
    );
    defer unkeyed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), unkeyed.token_events.items.len);
    try std.testing.expect(unkeyed.token_events.items[1].request_key == null);
    try std.testing.expect(!unkeyed.token_events.items[1].has_last_usage);
    try std.testing.expectEqualStrings("invalid", unkeyed.token_events.items[1].quantity_state.?);
    try std.testing.expect(unkeyed.session.total_tokens == null);
    try std.testing.expect(unkeyed.turns.items[0].total_tokens == null);
}

test "multi-level deleted root ancestor and corrupt unparsed canonical transcript fail closed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "95000000-0000-4000-8000-000000000001";
    const m_id = "95000000-0000-4000-8000-000000000002";
    const g_id = "95000000-0000-4000-8000-000000000003";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ g_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ m_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ m_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ g_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ g_id ++ "\"}\n",
    });
    const m_log = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const g_log = "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = m_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ r_id ++ " content=go\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = g_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ m_id ++ " content=go\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":5,\"output_tokens\":2,\"content\":\"ok\"}\n",
    });
    var g_no_adm = try core.parseSessionTrace(io, tmp.dir, allocator, g_log, .{
        .include_token_events = true,
    });
    defer g_no_adm.deinit(allocator);
    try std.testing.expect(g_no_adm.session.lineage_conflict);
    try std.testing.expect(g_no_adm.antigravity_limitations.worker_parent_missing);
    try std.testing.expectEqualStrings("unplaced", g_no_adm.token_events.items[0].request_record.?);

    var adm = try core.Admission.initAlloc(allocator, &.{ m_log, g_log });
    defer adm.deinit(allocator);
    var g_adm = try core.parseSessionTrace(io, tmp.dir, allocator, g_log, .{
        .include_token_events = true,
        .admission = &adm,
    });
    defer g_adm.deinit(allocator);
    try std.testing.expect(g_adm.session.lineage_conflict);
    try std.testing.expect(g_adm.antigravity_limitations.worker_parent_missing);
    try std.testing.expectEqualStrings("unplaced", g_adm.token_events.items[0].request_record.?);

    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = "not-json\n" });
    var m_bad = try core.parseSessionTrace(io, tmp.dir, allocator, m_log, .{});
    defer m_bad.deinit(allocator);
    try std.testing.expect(m_bad.session.lineage_conflict);
    try std.testing.expect(m_bad.antigravity_limitations.worker_parent_unread);
    try std.testing.expect(m_bad.session.root_session_id == null);
}

test "keyed usageless PLANNER_RESPONSE voids totals while usageless CHECKPOINT keeps them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const missing_planner =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":5,\"cache_read_tokens\":15,\"output_tokens\":10," ++
        "\"tool_calls\":[{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"true\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"}\n" ++
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"Worker finished.\"}\n";
    var mp = try core.parseSessionTraceBytes(io, allocator, "mp.jsonl", missing_planner, 0, .{
        .include_token_events = true,
    });
    defer mp.deinit(allocator);
    try std.testing.expect(mp.session.total_tokens == null);
    try std.testing.expect(mp.turns.items[0].total_tokens == null);
    try std.testing.expectEqual(@as(usize, 2), mp.token_events.items.len);
    try std.testing.expect(!mp.token_events.items[1].has_last_usage);
    try std.testing.expectEqualStrings("missing", mp.token_events.items[1].quantity_state.?);

    const dup_usageless =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"dup\"}\n";
    var dup = try core.parseSessionTraceBytes(io, allocator, "dup-u.jsonl", dup_usageless, 0, .{
        .include_token_events = true,
    });
    defer dup.deinit(allocator);
    try std.testing.expect(dup.session.total_tokens == null);
    try std.testing.expect(dup.turns.items[0].total_tokens == null);
    try std.testing.expectEqual(@as(usize, 2), dup.token_events.items.len);
    try std.testing.expect(dup.token_events.items[1].request_key == null);
    try std.testing.expect(!dup.token_events.items[1].has_last_usage);
    try std.testing.expectEqualStrings("invalid", dup.token_events.items[1].quantity_state.?);

    const bare_ckpt =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\",\"status\":\"DONE\"}\n";
    var ck = try core.parseSessionTraceBytes(io, allocator, "ck.jsonl", bare_ckpt, 0, .{
        .include_token_events = true,
    });
    defer ck.deinit(allocator);
    try std.testing.expectEqual(@as(?i64, 15), ck.session.total_tokens);
    try std.testing.expectEqual(@as(?i64, 15), ck.turns.items[0].total_tokens);
    try std.testing.expectEqual(@as(usize, 1), ck.token_events.items.len);
}

test "unkeyed usage follows turn attachment across the error and retry boundary" {
    const start =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"go"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","input_tokens":10,"output_tokens":5}
    ;
    const kinds = [_][]const u8{ "SYSTEM_MESSAGE", "GENERIC", "CHECKPOINT", "PLANNER_RESPONSE" };
    for (kinds) |kind| {
        const retry = std.mem.eql(u8, kind, "PLANNER_RESPONSE");
        for ([_][]const u8{ "", "\"step_index\":-1,", "\"step_index\":null," }) |index| {
            const allocator = std.testing.allocator;
            const body = try std.fmt.allocPrint(
                allocator,
                "{s}\n{{{s}\"type\":\"{s}\",\"source\":\"{s}\",\"status\":\"DONE\"," ++
                    "\"content\":\"next\",\"input_tokens\":4,\"output_tokens\":1}}\n",
                .{ start, index, kind, if (retry) "MODEL" else "SYSTEM" },
            );
            defer allocator.free(body);
            var trace = try core.parseSessionTraceBytes(
                std.testing.io,
                allocator,
                "after-error.jsonl",
                body,
                0,
                .{ .include_token_events = true },
            );
            defer trace.deinit(allocator);
            try std.testing.expect(trace.session.total_tokens == null);
            try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
            const expected: ?i64 = if (retry) null else 15;
            try std.testing.expectEqual(expected, trace.turns.items[0].total_tokens);
        }
    }
}

const test_readers = .{ core.parseSessionTraceReader, core.parseSessionSummaryTraceReader };

test "modeled foreign rows with step metadata retain their source" {
    const allocator = std.testing.allocator;
    const codex = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"codex\"}}\n";
    const pi = "{\"type\":\"session\",\"id\":\"pi\",\"version\":3}\n";
    const cases = [_]struct { core.TraceSource, []const u8, []const u8 }{
        .{ .codex, codex, "\"type\":\"response_item\",\"payload\":{\"type\":\"message\"}" },
        .{ .codex, codex, "\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}" },
        .{ .codex, "", "\"type\":\"session_meta\",\"payload\":{\"id\":\"codex\"}" },
        .{ .claude, "", "\"type\":\"user\",\"uuid\":\"u\",\"sessionId\":\"s\"" },
        .{ .pi, "", "\"type\":\"session\",\"id\":\"pi\",\"version\":3" },
        .{ .pi, pi, "\"type\":\"message\",\"id\":\"m\",\"message\":{\"role\":\"user\"}" },
        .{ .pi, pi, "\"type\":\"model_change\",\"id\":\"m\"" },
        .{ .antigravity, "", "\"type\":\"FUTURE_STEP\"" },
    };
    for (cases) |case| {
        const expected, const prefix, const fields = case;
        const line = try std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":0,\"source\":\"MODEL\",\"status\":\"DONE\",{s}}}\n",
            .{fields},
        );
        defer allocator.free(line);
        const body = try std.mem.concat(allocator, u8, &.{ prefix, line });
        defer allocator.free(body);
        inline for (test_readers) |read| {
            var reader: std.Io.Reader = .fixed(body);
            var trace = try read(std.testing.io, allocator, "mixed.jsonl", &reader, 0, .{});
            defer trace.deinit(allocator);
            try std.testing.expectEqual(expected, trace.source);
            if (expected == .codex or expected == .claude) {
                const mixed = try std.mem.concat(allocator, u8, &.{
                    "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"FUTURE_STEP\"," ++
                        "\"status\":\"DONE\"}\n",
                    line,
                });
                defer allocator.free(mixed);
                var conflict: std.Io.Reader = .fixed(mixed);
                try std.testing.expectError(error.UnsupportedSessionFormat, read(
                    std.testing.io,
                    allocator,
                    "mixed.jsonl",
                    &conflict,
                    0,
                    .{},
                ));
            }
        }
        var raw = (try core.parseRawTraceEvent(allocator, "mixed.jsonl", 2, line)).?;
        defer raw.deinit(allocator);
        try std.testing.expectEqual(expected == .pi, raw.format == .pi_session_jsonl);
        const antigravity = raw.format == .antigravity_transcript_jsonl;
        try std.testing.expectEqual(expected == .antigravity, antigravity);
    }
}

test "rejected sources follow turn attachment and retain missing planner diagnostics" {
    const allocator = std.testing.allocator;
    const start =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"go"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","input_tokens":10,"output_tokens":5}
    ;
    const sources = [_][]const u8{ "", "\"source\":\"OTHER\",", "\"source\":null," };
    const indices = [_]struct { []const u8, bool }{
        .{ "\"step_index\":2,", false },
        .{ "\"step_index\":-1,", false },
        .{ "", false },
        .{ "\"step_index\":1,", true },
    };
    const kinds = [_][]const u8{
        "CHECKPOINT", "GENERIC", "SYSTEM_MESSAGE", "PLANNER_RESPONSE", "USER_INPUT",
    };
    for (kinds) |kind| {
        const retry = std.mem.eql(u8, kind, "PLANNER_RESPONSE");
        const usage = if (retry) "" else ",\"input_tokens\":4,\"output_tokens\":1";
        for (sources) |source| {
            for (indices) |case| {
                const index, const duplicate = case;
                const body = try std.fmt.allocPrint(
                    allocator,
                    "{s}\n{{{s}{s}\"type\":\"{s}\",\"status\":\"DONE\"{s}}}\n",
                    .{ start, source, index, kind, usage },
                );
                defer allocator.free(body);
                inline for (test_readers, 0..) |read, mode| {
                    var reader: std.Io.Reader = .fixed(body);
                    var trace = try read(
                        std.testing.io,
                        allocator,
                        "rejected.jsonl",
                        &reader,
                        0,
                        .{ .include_token_events = true },
                    );
                    defer trace.deinit(allocator);
                    try std.testing.expect(trace.session.total_tokens == null);
                    try std.testing.expectEqual(@as(i64, 1), trace.session.turn_count);
                    if (mode == 0) {
                        const expected: ?i64 = if (retry or duplicate) null else 15;
                        try std.testing.expectEqual(expected, trace.turns.items[0].total_tokens);
                        try std.testing.expectEqual(@as(usize, 2), trace.token_events.items.len);
                        const event = trace.token_events.items[1];
                        try std.testing.expect(event.request_key == null);
                        try std.testing.expectEqual(!retry, event.has_last_usage);
                        if (retry) {
                            try std.testing.expectEqualStrings("invalid", event.quantity_state.?);
                        }
                    }
                }
            }
        }
    }
}

test "conflicting usage follows the opener step before and after a turn materializes" {
    const allocator = std.testing.allocator;
    const prefix =
        \\{"step_index":0,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE"}
        \\{"step_index":1,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"open"}
    ;
    const response =
        \\{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","input_tokens":10,"output_tokens":5}
    ;
    for (0..2) |conflict| {
        for ([_]bool{ true, false }) |pending| {
            const dup = try std.fmt.allocPrint(
                allocator,
                "{{\"step_index\":{d},\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
                    "\"status\":\"DONE\",\"input_tokens\":1,\"output_tokens\":1}}",
                .{conflict},
            );
            defer allocator.free(dup);
            const body = try std.mem.join(allocator, "\n", &.{
                prefix,
                if (pending) dup else response,
                if (pending) response else dup,
            });
            defer allocator.free(body);
            var trace = try core.parseSessionTraceBytes(
                std.testing.io,
                allocator,
                "conflict.jsonl",
                body,
                0,
                .{ .include_occurrences = false },
            );
            defer trace.deinit(allocator);
            const expected: ?i64 = if (conflict == 1) null else 15;
            try std.testing.expect(trace.session.total_tokens == null);
            try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
            try std.testing.expectEqual(expected, trace.turns.items[0].total_tokens);
        }
    }
}

test "malformed truncation markers warn even on rejected rows" {
    const allocator = std.testing.allocator;
    const fields = [_][]const u8{ "null", "true", "1", "{}", "\"content\"", "[\"content\"]" };
    for (fields) |marker| {
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"step_index\":0,\"type\":\"USER_INPUT\",\"source\":\"USER_EXPLICIT\"," ++
                "\"status\":\"DONE\",\"truncated_fields\":[]}}\n" ++
                "{{\"step_index\":1,\"type\":\"CHECKPOINT\",\"source\":\"SYSTEM\"," ++
                "\"status\":\"DONE\",\"truncated_fields\":{s}}}\n" ++
                "{{\"type\":\"GENERIC\",\"truncated_fields\":{s}}}\n",
            .{ marker, marker },
        );
        defer allocator.free(body);
        inline for (test_readers) |read| {
            var reader: std.Io.Reader = .fixed(body);
            var trace = try read(std.testing.io, allocator, "marked.jsonl", &reader, 0, .{});
            defer trace.deinit(allocator);
            var marked: usize = 0;
            for (trace.warnings.items) |warning| {
                if (std.mem.indexOf(u8, warning, "truncated_fields") != null) marked += 1;
            }
            try std.testing.expectEqual(@as(usize, 2), marked);
        }
    }
}

const spawn_result =
    \\{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","content":"{\"conversationId\":\"a0000000-0000-4000-8000-000000000002\",\"workspaceUris\":[\"file:///work/project\"]}"}
;

test "deferred edge filtering uses the same worktree family as session selection" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/topic");
    try tmp.dir.createDirPath(io, "sibling");
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.git/worktrees/topic/gitdir",
        .data = "../../../../sibling/.git\n",
    });
    var matcher = try core.git_repo.RepoMatcher.init(io, tmp.dir, allocator, "main", false);
    defer matcher.deinit(allocator);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "sibling", &buf);
    const workspace = buf[0..len];
    const cid = "d0000000-0000-4000-8000-000000000001";
    const log_dir = "app/brain/" ++ cid ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    const uris = try std.fmt.allocPrint(allocator, "[\"file:///a\",\"file://{s}\"]", .{workspace});
    defer allocator.free(uris);
    try core.sqlite_readonly.writeTestSummaryDb(
        io,
        tmp.dir,
        allocator,
        "app/conversation_summaries.db",
        cid,
        uris,
        "Title",
        "Preview",
    );
    var cache = discovery_mod.SummaryDbCache{};
    defer cache.deinit(allocator);
    const body =
        \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"invoke_subagent"}]}
        \\
    ;
    for ([_]bool{ true, false }) |use_matcher| {
        var trace = try core.parseSessionTraceBytes(
            io,
            allocator,
            log_dir ++ "/transcript_full.jsonl",
            body ++ spawn_result,
            0,
            .{
                .sidecar_dir = tmp.dir,
                .antigravity_summary_cache = &cache,
                .antigravity_edge_repo_filter = "main",
                .antigravity_edge_repo_matcher = if (use_matcher) &matcher else null,
            },
        );
        defer trace.deinit(allocator);
        try std.testing.expectEqualStrings("/a", trace.session.cwd.?);
        try std.testing.expectEqualStrings(workspace, trace.session.workspace_paths.items[1]);
        try std.testing.expectEqual(@intFromBool(use_matcher), trace.graph_edges.items.len);
    }
}

test "only absent or explicitly inherited workspace supplies a root cwd" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, bool }{
        .{ "", true },
        .{ ",\"args\":{}", true },
        .{ ",\"args\":{\"Workspace\":\"share\"}", true },
        .{ ",\"args\":{\"Workspace\":\"inherit\"}", true },
        .{ ",\"args\":{\"Workspace\":\"create\"}", false },
        .{ ",\"args\":{\"Workspace\":null}", false },
        .{ ",\"args\":{\"Workspace\":false}", false },
        .{ ",\"args\":{\"Workspace\":{}}", false },
        .{ ",\"args\":{\"Workspace\":[]}", false },
        .{ ",\"args\":{\"Workspace\":1}", false },
        .{ ",\"args\":null", false },
        .{ ",\"args\":false", false },
        .{ ",\"args\":[]", false },
        .{ ",\"args\":\"{}\"", false },
        .{ ",\"args\":1", false },
    };
    for (cases) |case| {
        const args, const inherits = case;
        const body = try std.mem.concat(allocator, u8, &.{
            "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\"",
            args,
            "}]}\n",
            spawn_result,
        });
        defer allocator.free(body);
        inline for (test_readers) |read| {
            var reader: std.Io.Reader = .fixed(body);
            var trace = try read(std.testing.io, allocator, "workspace.jsonl", &reader, 0, .{});
            defer trace.deinit(allocator);
            try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
            try std.testing.expectEqual(inherits, trace.session.cwd != null);
            if (inherits) try std.testing.expectEqualStrings("/work/project", trace.session.cwd.?);
        }
    }
}

test "rejected generic occupies exactly one result position without fabricating a spawn" {
    const allocator = std.testing.allocator;
    const invalid = [_][]const u8{
        "\"step_index\":0,\"source\":\"MODEL\"",
        "\"step_index\":-1,\"source\":\"MODEL\"",
        "\"source\":\"MODEL\"",
        "\"step_index\":1,\"source\":\"OTHER\"",
        "\"step_index\":1",
    };
    for (invalid) |bad| {
        for ([_]bool{ true, false }) |spawn_second| {
            const names = if (spawn_second)
                "{\"name\":\"read_file\"},{\"name\":\"invoke_subagent\"}"
            else
                "{\"name\":\"invoke_subagent\"},{\"name\":\"read_file\"}";
            const body = try std.mem.concat(allocator, u8, &.{
                "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                    "\"status\":\"DONE\",\"tool_calls\":[",
                names,
                "]}\n{",
                bad,
                ",\"type\":\"GENERIC\",\"status\":\"DONE\",\"content\":\"discard\"}\n",
                spawn_result,
            });
            defer allocator.free(body);
            inline for (test_readers, 0..) |read, mode| {
                var reader: std.Io.Reader = .fixed(body);
                var trace = try read(std.testing.io, allocator, "batch.jsonl", &reader, 0, .{});
                defer trace.deinit(allocator);
                const count: i64 = @intFromBool(spawn_second);
                try std.testing.expectEqual(count, trace.session.spawned_worker_count);
                try std.testing.expectEqual(spawn_second, trace.session.cwd != null);
                if (mode == 0) {
                    try std.testing.expectEqual(@as(usize, 2), trace.tools.items.len);
                    const first = trace.tools.items[0];
                    const second = trace.tools.items[1];
                    try std.testing.expectEqual(.unresolved, first.lifecycle_status);
                    try std.testing.expect(first.finalized_line == null);
                    try std.testing.expect(first.output_text == null);
                    try std.testing.expectEqual(@as(?i64, 3), second.finalized_line);
                    try std.testing.expectEqualStrings("step-0:call-1", second.call_id.?);
                }
            }
        }
    }
}

test "rejected batch boundaries expire pending calls while interleaves preserve them" {
    const allocator = std.testing.allocator;
    const planner =
        \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"invoke_subagent"}]}
    ;
    const invalid = [_][]const u8{
        "\"step_index\":0,\"source\":\"MODEL\"",
        "\"step_index\":-1,\"source\":\"MODEL\"",
        "\"source\":\"MODEL\"",
        "\"step_index\":1,\"source\":\"OTHER\"",
        "\"step_index\":1",
    };
    for (invalid) |bad| {
        for ([_][]const u8{
            "PLANNER_RESPONSE", "USER_INPUT", "ERROR_MESSAGE", "CHECKPOINT", "SYSTEM_MESSAGE",
        }) |kind| {
            const keep = claude_parser.oneOf(kind, &.{ "CHECKPOINT", "SYSTEM_MESSAGE" });
            const body = try std.mem.concat(allocator, u8, &.{
                planner ++ "\n{",
                bad,
                ",\"type\":\"",
                kind,
                "\",\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"}]}\n",
                spawn_result,
            });
            defer allocator.free(body);
            inline for (test_readers, 0..) |read, mode| {
                var reader: std.Io.Reader = .fixed(body);
                var trace = try read(std.testing.io, allocator, "batch.jsonl", &reader, 0, .{});
                defer trace.deinit(allocator);
                const count: i64 = @intFromBool(keep);
                try std.testing.expectEqual(count, trace.session.spawned_worker_count);
                try std.testing.expectEqual(keep, trace.session.cwd != null);
                if (mode == 0) {
                    const tools = trace.tools.items;
                    try std.testing.expectEqual(@as(usize, if (keep) 1 else 2), tools.len);
                    if (keep) {
                        try std.testing.expectEqual(.completed, tools[0].lifecycle_status);
                    } else {
                        try std.testing.expectEqual(.unresolved, tools[0].lifecycle_status);
                        try std.testing.expect(tools[0].finalized_line == null);
                        try std.testing.expectEqual(.inferred, tools[1].lifecycle_status);
                        try std.testing.expectEqualStrings("step-3:inferred", tools[1].call_id.?);
                    }
                }
            }
        }
    }
}

test "malformed tool slots keep each result at its declared ordinal" {
    const allocator = std.testing.allocator;
    const result =
        \\{"step_index":2,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"no child"}
    ;
    const call = "{\"name\":\"invoke_subagent\"}";
    for ([_][]const u8{ "null", "0", "[]", "false", "\"bad\"" }) |hole| {
        for ([_]bool{ true, false }) |spawn_second| {
            const body = try std.mem.concat(allocator, u8, &.{
                "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
                    "\"status\":\"DONE\",\"tool_calls\":[",
                if (spawn_second) hole else call,
                ",",
                if (spawn_second) call else hole,
                "]}\n",
                result ++ "\n",
                spawn_result,
            });
            defer allocator.free(body);
            inline for (test_readers, 0..) |read, mode| {
                var reader: std.Io.Reader = .fixed(body);
                var trace = try read(std.testing.io, allocator, "slots.jsonl", &reader, 0, .{});
                defer trace.deinit(allocator);
                const count: i64 = @intFromBool(spawn_second);
                try std.testing.expectEqual(count, trace.session.spawned_worker_count);
                try std.testing.expectEqual(spawn_second, trace.session.cwd != null);
                try std.testing.expect(trace.warnings.items.len > 0);
                if (mode == 0) {
                    const tools = trace.tools.items;
                    try std.testing.expectEqual(@as(usize, 2), tools.len);
                    try std.testing.expectEqual(@as(i64, 2), trace.turns.items[0].tool_count);
                    try std.testing.expectEqual(.completed, tools[0].lifecycle_status);
                    try std.testing.expectEqual(@as(?i64, 2 + count), tools[0].finalized_line);
                    const id = if (spawn_second) "step-0:call-1" else "step-0:call-0";
                    try std.testing.expectEqualStrings(id, tools[0].call_id.?);
                    try std.testing.expectEqual(.inferred, tools[1].lifecycle_status);
                    try std.testing.expectEqual(@as(?i64, 3 - count), tools[1].finalized_line);
                }
            }
        }
    }
}

test "tool retention preserves pending ordinals across inferred results and evictions" {
    const allocator = std.testing.allocator;
    const body =
        \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"a"},{"name":"b"},{"name":"c"}]}
        \\{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"next"}
        \\{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[null,{"name":"invoke_subagent"},[],{"name":"run_command"}]}
        \\{"step_index":4,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"first"}
        \\
    ;
    const rest =
        \\{"step_index":-1,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"reject"}
        \\{"step_index":5,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"Command exited with code 4.\n\nCommand output:\nlast"}
    ;
    for (0..7) |limit| {
        var trace = try core.parseSessionTraceBytes(
            std.testing.io,
            allocator,
            "bounded.jsonl",
            body ++ spawn_result ++ "\n" ++ rest,
            0,
            .{ .max_tools = limit },
        );
        defer trace.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
        try std.testing.expectEqual(@as(i64, 3), trace.turns.items[1].tool_count);
        const tools = trace.tools.items;
        try std.testing.expectEqual(limit, tools.len);
        const rows = tools[limit -| 3..];
        if (limit >= 1) {
            try std.testing.expectEqualStrings("step-2:call-1", rows[0].call_id.?);
            try std.testing.expectEqual(@as(?i64, 5), rows[0].finalized_line);
        }
        if (limit >= 2) {
            try std.testing.expectEqualStrings("step-2:call-3", rows[1].call_id.?);
            try std.testing.expectEqual(@as(?i64, 4), rows[1].exit_code);
            try std.testing.expectEqualStrings("last", rows[1].output_text.?);
        }
        if (limit >= 3) {
            try std.testing.expectEqualStrings("step-4:inferred", rows[2].call_id.?);
            try std.testing.expectEqualStrings("first", rows[2].output_text.?);
        }
    }
}

fn exerciseToolSlotsOom(allocator: std.mem.Allocator) !void {
    const body =
        \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[null,{"name":"invoke_subagent","args":{"Role":"reader"}},{"name":"invoke_subagent"}]}
        \\{"step_index":1,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"first"}
        \\
    ;
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "slots.jsonl",
        body ++ spawn_result,
        0,
        .{ .max_tools = 1 },
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
    try std.testing.expectEqualStrings("step-0:call-1", trace.tools.items[0].call_id.?);
}

test "tool retention, pending spawns and inferred slots release every allocation on failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseToolSlotsOom,
        .{},
    );
}

test "Antigravity discovery cache isolates siblings and sidecar roots with equal hints" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSidecarFixture(io, tmp.dir);
    const child = "20000000-0000-4000-8000-000000000002";
    const sibling = "30000000-0000-4000-8000-000000000003";
    const tail = "/.system_generated/logs/transcript_full.jsonl";
    const path = "brain/" ++ child ++ tail;
    const body = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++
        "10000000-0000-4000-8000-000000000001 content=go\"}\n";
    var initial = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
    defer initial.deinit(allocator);
    try std.testing.expectEqualStrings("/work/project", initial.session.cwd.?);
    try tmp.dir.createDirPath(io, "more/annotations");
    try tmp.dir.writeFile(io, .{
        .sub_path = "more/annotations/" ++ child ++ ".pbtxt",
        .data = "title: \"Other root\"\n",
    });
    var other = try tmp.dir.openDir(io, "more", .{});
    defer other.close(io);
    const cases = [_]struct { dir: std.Io.Dir, path: []const u8, title: ?[]const u8 }{
        .{ .dir = tmp.dir, .path = "brain/" ++ sibling ++ tail, .title = null },
        .{ .dir = tmp.dir, .path = "more/" ++ path, .title = "Other root" },
        .{ .dir = other, .path = path, .title = "Other root" },
    };
    for (cases) |case| {
        var trace = try core.parseSessionTraceBytes(io, allocator, case.path, body, 0, .{
            .sidecar_dir = case.dir,
            .antigravity_discovery = &initial.antigravity_discovery.?,
        });
        defer trace.deinit(allocator);
        try std.testing.expect(trace.session.lineage_conflict);
        try std.testing.expect(trace.session.control_parent_session_id == null);
        try std.testing.expect(trace.session.cwd == null);
        if (case.title) |title| {
            try std.testing.expectEqualStrings(title, trace.session.thread_name.?);
        }
    }
    const compact = "brain/" ++ child ++ "/.system_generated/logs/transcript.jsonl";
    for ([_][]const u8{ compact, path ++ ".zst" }) |variant| {
        var decoded = std.Io.Reader.fixed(body);
        var trace = try core.parseSessionTraceReader(io, allocator, variant, &decoded, 0, .{
            .sidecar_dir = tmp.dir,
            .antigravity_discovery = &initial.antigravity_discovery.?,
        });
        defer trace.deinit(allocator);
        try std.testing.expect(trace.antigravity_discovery_bytes > 0);
        try std.testing.expectEqualStrings("/work/project", trace.session.cwd.?);
    }
}

test "Antigravity discovery from an edge parse reuses only parent and annotation facts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSidecarFixture(io, tmp.dir);
    const root = "10000000-0000-4000-8000-000000000001";
    const path = "brain/" ++ root ++ "/.system_generated/logs/transcript_full.jsonl";
    var initial = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
    defer initial.deinit(allocator);
    const cached = &initial.antigravity_discovery.?;
    try std.testing.expect(cached.child_sidecars_bytes > 0);
    var summary = try core.parseSessionSummaryTrace(io, tmp.dir, allocator, path, .{
        .antigravity_discovery = cached,
    });
    defer summary.deinit(allocator);
    const facts = summary.antigravity_discovery.?;
    try std.testing.expectEqual(0, summary.antigravity_discovery_bytes);
    try std.testing.expectEqual(cached.annotation_bytes, facts.totalBytes());
    try std.testing.expectEqual(0, facts.child_sidecars_count);
    try std.testing.expectEqual(discovery_mod.empty_digest, facts.child_sidecars_digest);
    try std.testing.expect(facts.child_sidecars_mtime_digest == null);
    var full = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{
        .antigravity_discovery = cached,
    });
    defer full.deinit(allocator);
    try std.testing.expectEqual(cached.child_sidecars_bytes, full.antigravity_discovery_bytes);
    try std.testing.expectEqual(cached.totalBytes(), full.antigravity_discovery.?.totalBytes());
}

test "a gap in a result batch cannot turn later file content into worker evidence" {
    const allocator = std.testing.allocator;
    const planner =
        \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","tool_calls":[{"name":"invoke_subagent"},{"name":"read_file"}]
    ;
    const renewal =
        \\{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"invoke_subagent"}]}
    ;
    const gaps = [_][]const u8{
        "{\"type\":\"GENERIC\",",
        "false",
        "[]",
        "{}",
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"?\",\"status\":\"DONE\"}",
        "\t  ",
    };
    for (gaps, 0..) |gap, index| {
        for ([_]bool{ false, true }) |buffered| {
            for ([_]bool{ false, true }) |restart| {
                const body = try std.mem.concat(allocator, u8, &.{
                    planner,
                    if (buffered) "}\n" else ",\"status\":\"DONE\"}\n",
                    gap,
                    "\n",
                    if (restart) renewal ++ "\n" else "",
                    spawn_result,
                });
                defer allocator.free(body);
                const paired = restart or index == gaps.len - 1;
                inline for (test_readers, 0..) |read, mode| {
                    var reader: std.Io.Reader = .fixed(body);
                    var trace = try read(std.testing.io, allocator, "gaps.jsonl", &reader, 0, .{});
                    defer trace.deinit(allocator);
                    const expected: i64 = @intFromBool(paired);
                    try std.testing.expectEqual(expected, trace.session.spawned_worker_count);
                    try std.testing.expectEqual(paired, trace.session.cwd != null);
                    if (mode == 0) {
                        const first = trace.tools.items[0];
                        const finalized = first.finalized_line != null;
                        try std.testing.expectEqual(paired and !restart, finalized);
                        const edges: usize = @intFromBool(paired);
                        try std.testing.expectEqual(edges, trace.graph_edges.items.len);
                    }
                }
            }
        }
    }
}

test "retried errored turns fold intervening compaction, attribution, and invalid usage" {
    const allocator = std.testing.allocator;
    const head =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"ERROR\",\"input_tokens\":10,\"output_tokens\":5}\n";
    const retry =
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":30,\"output_tokens\":10,\"content\":\"ok\"}\n";
    const valid = head ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
        "\"status\":\"DONE\",\"input_tokens\":100,\"output_tokens\":20}\n" ++ retry;
    const opts = core.TraceParseOptions{
        .include_occurrences = true,
        .include_token_events = true,
    };
    inline for (test_readers, 0..) |read, mode| {
        var reader: std.Io.Reader = .fixed(valid);
        var trace = try read(std.testing.io, allocator, "retry-ck.jsonl", &reader, 0, opts);
        defer trace.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 1), trace.session.turn_count);
        try std.testing.expectEqual(@as(?i64, 175), trace.session.total_tokens);
        if (mode == 0) {
            try std.testing.expect(trace.turns.items[0].has_compaction);
            try std.testing.expectEqual(@as(?i64, 175), trace.turns.items[0].total_tokens);
            try std.testing.expectEqual(@as(?i64, 1), trace.occurrences.items[2].turn_index);
            try std.testing.expectEqual(@as(?i64, 1), trace.token_events.items[1].turn_index);
        }
    }
    const invalid_mids = [_][]const u8{
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
            "\"status\":\"DONE\",\"input_tokens\":-1,\"output_tokens\":20}\n",
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
            "\"status\":\"WEIRD\",\"input_tokens\":100,\"output_tokens\":20}\n",
        "{\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\",\"status\":\"DONE\"," ++
            "\"input_tokens\":100,\"output_tokens\":20}\n",
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
            "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5}\n",
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":5}\n",
    };
    const parse = core.parseSessionTraceBytes;
    for (invalid_mids) |mid| {
        const body = try std.mem.concat(allocator, u8, &.{ head, mid, retry });
        defer allocator.free(body);
        var trace = try parse(std.testing.io, allocator, "inv.jsonl", body, 0, opts);
        defer trace.deinit(allocator);
        try std.testing.expect(trace.session.total_tokens == null);
        try std.testing.expect(trace.turns.items[0].total_tokens == null);
    }
    const non_retried = head ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\"," ++
        "\"status\":\"DONE\",\"input_tokens\":100,\"output_tokens\":20}\n" ++
        "{\"step_index\":3,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"new turn\"}\n" ++
        "{\"step_index\":4,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":30,\"output_tokens\":10,\"content\":\"t2\"}\n";
    var nr = try parse(std.testing.io, allocator, "nr.jsonl", non_retried, 0, opts);
    defer nr.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), nr.turns.items.len);
    try std.testing.expect(!nr.turns.items[0].has_compaction);
    try std.testing.expectEqual(@as(?i64, 15), nr.turns.items[0].total_tokens);
    try std.testing.expectEqual(@as(?i64, 40), nr.turns.items[1].total_tokens);
}

test "retried errored turns fold post-error inferred tools and tool_count" {
    const allocator = std.testing.allocator;
    const head =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"ERROR\",\"error\":\"transient\"}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"content\":\"late output\"}\n";
    const retried = head ++
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"recovered\"}\n";
    const parse = core.parseSessionTraceBytes;
    var tr = try parse(std.testing.io, allocator, "retry-tool.jsonl", retried, 0, .{
        .include_occurrences = true,
    });
    defer tr.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), tr.turns.items.len);
    try std.testing.expectEqual(@as(i64, 1), tr.turns.items[0].tool_count);
    try std.testing.expectEqual(@as(usize, 1), tr.tools.items.len);
    try std.testing.expectEqual(@as(?i64, 1), tr.tools.items[0].turn_index);
    try std.testing.expectEqualStrings("step-0", tr.tools.items[0].turn_id.?);
    try std.testing.expectEqual(@as(?i64, 1), tr.occurrences.items[2].turn_index);
    var nr = try parse(std.testing.io, allocator, "nr-tool.jsonl", head, 0, .{
        .include_occurrences = true,
    });
    defer nr.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 0), nr.turns.items[0].tool_count);
    try std.testing.expectEqual(@as(?i64, null), nr.tools.items[0].turn_index);
    try std.testing.expect(nr.tools.items[0].turn_id == null);
}

test "duplicate JSON keys with float counters are rejected before exactRoot" {
    const allocator = std.testing.allocator;
    const dup =
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":null,\"input_tokens\":10.0,\"output_tokens\":5}\n";
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++ dup;
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "dup.jsonl",
        body,
        0,
        .{},
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(core.TraceSource.antigravity, trace.source);
    try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
    try std.testing.expect(trace.session.total_tokens == null);
    const raw = try core.parseRawTraceEvent(allocator, "dup.jsonl", 2, dup);
    try std.testing.expect(raw == null);
}

test "post-error inferred tools survive max_tools until retry folding or flush" {
    const allocator = std.testing.allocator;
    const prefix =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"t1\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"content\":\"old\"}\n" ++
        "{\"step_index\":3,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"done1\"}\n" ++
        "{\"step_index\":4,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"t2\"}\n" ++
        "{\"step_index\":5,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"ERROR\",\"error\":\"transient\"}\n" ++
        "{\"step_index\":6,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"content\":\"late\"}\n";
    const retried = prefix ++
        "{\"step_index\":7,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"recovered\"}\n";
    const parse = core.parseSessionTraceBytes;
    var tr = try parse(std.testing.io, allocator, "cap1.jsonl", retried, 0, .{ .max_tools = 1 });
    defer tr.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), tr.tools.items.len);
    try std.testing.expectEqualStrings("step-6:inferred", tr.tools.items[0].call_id.?);
    try std.testing.expectEqual(@as(?i64, 2), tr.tools.items[0].turn_index);
    try std.testing.expectEqualStrings("step-4", tr.tools.items[0].turn_id.?);
    try std.testing.expectEqual(@as(i64, 1), tr.turns.items[1].tool_count);
    var nr2 = try parse(std.testing.io, allocator, "nr2.jsonl", prefix, 0, .{ .max_tools = 2 });
    defer nr2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), nr2.tools.items.len);
    try std.testing.expectEqual(@as(?i64, null), nr2.tools.items[1].turn_index);
    var nr1 = try parse(std.testing.io, allocator, "nr1.jsonl", prefix, 0, .{ .max_tools = 1 });
    defer nr1.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), nr1.tools.items.len);
    try std.testing.expectEqualStrings("step-1:call-0", nr1.tools.items[0].call_id.?);
}

test "EOF-flushed post-error inferred tools receive backfilled session_id and cwd" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "99000000-0000-4000-8000-000000000001";
    const path = "brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, "brain/" ++ id ++ "/.system_generated/logs");
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{}}]}\n" ++
        spawn_result ++ "\n" ++
        "{\"step_index\":4,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"ERROR\",\"error\":\"transient\"}\n" ++
        "{\"step_index\":5,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"content\":\"late\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = body });
    var trace = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), trace.tools.items.len);
    const eof_tool = trace.tools.items[1];
    try std.testing.expectEqualStrings("step-5:inferred", eof_tool.call_id.?);
    try std.testing.expectEqualStrings(id, eof_tool.session_id.?);
    try std.testing.expectEqualStrings("/work/project", eof_tool.cwd.?);
}

test "rejected unknown-source record does not poison seen_steps or steal native_id" {
    const allocator = std.testing.allocator;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"OTHER\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"model\":\"gemini-3\",\"input_tokens\":100," ++
        "\"output_tokens\":50,\"content\":\"real answer\"}\n";
    inline for (test_readers, 0..) |read, mode| {
        var reader: std.Io.Reader = .fixed(body);
        var trace = try read(
            std.testing.io,
            allocator,
            "unknown-before-real.jsonl",
            &reader,
            0,
            .{ .include_token_events = true },
        );
        defer trace.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
        try std.testing.expectEqual(@as(i64, 1), trace.session.turn_count);
        try std.testing.expectEqualStrings("gemini-3", trace.session.model.?);
        try std.testing.expectEqual(@as(?i64, 150), trace.session.total_tokens);
        if (mode == 0) {
            try std.testing.expectEqual(core.TurnStatus.complete, trace.turns.items[0].status);
            try std.testing.expectEqualStrings("real answer", trace.turns.items[0].final_answer.?);
            try std.testing.expectEqual(@as(?i64, 150), trace.turns.items[0].total_tokens);
            try std.testing.expect(trace.occurrences.items[1].native_id == null);
            try std.testing.expectEqualStrings("step-1", trace.occurrences.items[2].native_id.?);
            try std.testing.expect(trace.occurrences.items[2].message_visible);
            try std.testing.expectEqual(@as(usize, 1), trace.token_events.items.len);
            try std.testing.expect(trace.token_events.items[0].request_key != null);
        }
    }

    const step0 =
        "{\"step_index\":0,\"source\":\"OTHER\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\"}\n" ++
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n";
    var r0: std.Io.Reader = .fixed(step0);
    var t0 = try core.parseSessionTraceReader(
        std.testing.io,
        allocator,
        "unknown-step0.jsonl",
        &r0,
        0,
        .{},
    );
    defer t0.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), t0.warnings.items.len);
    try std.testing.expectEqual(@as(usize, 1), t0.turns.items.len);
    try std.testing.expectEqualStrings("hi", t0.turns.items[0].user_message.?);
    try std.testing.expect(t0.occurrences.items[0].native_id == null);
    try std.testing.expectEqualStrings("step-0", t0.occurrences.items[1].native_id.?);
}

test "antigravity summary DB populates cwd, workspaces, title, preview, artifacts, and file_ops" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cid = "c1000000-0000-4000-8000-000000000001";
    const log_dir = "app/brain/" ++ cid ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/brain/" ++ cid ++ "/plan.md",
        .data = "# Plan\n",
    });
    const transcript =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-12-19T10:00:00Z\"," ++
        "\"content\":\"<USER_REQUEST>Build Option A</USER_REQUEST>\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-12-19T10:00:01Z\",\"tool_calls\":[" ++
        "{\"name\":\"read_file\",\"args\":{\"Path\":\"/repo/a.zig\"}}," ++
        "{\"name\":\"edit_file\",\"args\":{\"Path\":\"/repo/b.zig\"}}]}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = transcript,
    });
    try core.sqlite_readonly.writeTestSummaryDb(
        io,
        tmp.dir,
        allocator,
        "app/conversation_summaries.db",
        cid,
        "[\"file:///repo\",\"file:///repo2\"]",
        "DB Title",
        "DB Preview",
    );
    var cache = discovery_mod.SummaryDbCache{};
    defer cache.deinit(allocator);
    var full = try core.parseSessionTrace(
        io,
        tmp.dir,
        allocator,
        log_dir ++ "/transcript_full.jsonl",
        .{ .antigravity_summary_cache = &cache },
    );
    defer full.deinit(allocator);
    try std.testing.expectEqualStrings("/repo", full.session.cwd.?);
    try std.testing.expectEqualStrings("DB Title", full.session.thread_name.?);
    try std.testing.expectEqualStrings("Build Option A", full.session.first_user_prompt.?);
    try std.testing.expectEqualStrings(
        "[\"/repo\",\"/repo2\"]",
        full.session.workspace_paths_json.?,
    );
    try std.testing.expect(full.session.artifact_paths_json != null);
    try std.testing.expect(
        std.mem.indexOf(u8, full.session.artifact_paths_json.?, "plan.md") != null,
    );
    try std.testing.expectEqual(@as(usize, 2), full.tools.items.len);
    try std.testing.expectEqual(core.FileOp.read, full.tools.items[0].file_op.?);
    try std.testing.expectEqualStrings(
        "[\"/repo/a.zig\"]",
        full.tools.items[0].touched_paths_json.?,
    );
    try std.testing.expectEqual(core.FileOp.edit, full.tools.items[1].file_op.?);
}

test "Antigravity worker without a sidecar retains its summary workspace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSidecarFixture(io, tmp.dir);
    const id = "30000000-0000-4000-8000-000000000003";
    const path = "brain/" ++ id ++ "/.system_generated/logs/transcript_full.jsonl";
    try core.sqlite_readonly.writeTestSummaryDb(
        io,
        tmp.dir,
        allocator,
        "conversation_summaries.db",
        id,
        "[\"file:///worker\",\"file:///second\"]",
        null,
        null,
    );
    inline for (.{ core.parseSessionTrace, core.parseSessionSummaryTrace }) |parse| {
        var trace = try parse(io, tmp.dir, allocator, path, .{});
        defer trace.deinit(allocator);
        try std.testing.expect(trace.session.is_external_worker);
        try std.testing.expect(trace.session.lineage_conflict);
        try std.testing.expect(trace.antigravity_limitations.worker_parent_unread);
        try std.testing.expectEqualStrings("/worker", trace.session.cwd.?);
    }
}

test "corrupt antigravity summary DB degrades softly with limitation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cid = "c2000000-0000-4000-8000-000000000002";
    const log_dir = "app/brain/" ++ cid ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/conversation_summaries.db",
        .data = "not-sqlite",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    var trace = try core.parseSessionSummaryTrace(
        io,
        tmp.dir,
        allocator,
        log_dir ++ "/transcript_full.jsonl",
        .{},
    );
    defer trace.deinit(allocator);
    try std.testing.expect(trace.session.cwd == null);
    try std.testing.expect(trace.antigravity_limitations.summary_db_unavailable);
}

fn parseWithSummaryWorkspaces(
    io: std.Io,
    dir: std.Io.Dir,
    workspace_uris_json: []const u8,
) !core.CanonicalSessionTrace {
    const allocator = std.testing.allocator;
    const cid = "c3000000-0000-4000-8000-000000000003";
    const log_dir = "app/brain/" ++ cid ++ "/.system_generated/logs";
    try dir.createDirPath(io, log_dir);
    try dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    try core.sqlite_readonly.writeTestSummaryDb(
        io,
        dir,
        allocator,
        "app/conversation_summaries.db",
        cid,
        workspace_uris_json,
        null,
        null,
    );
    return core.parseSessionSummaryTrace(
        io,
        dir,
        allocator,
        log_dir ++ "/transcript_full.jsonl",
        .{},
    );
}

test "summary workspace paths keep percent-encoded trailing spaces" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var trace = try parseWithSummaryWorkspaces(
        io,
        tmp.dir,
        "[\"file:///repo%20\",\"file:///repo\"]",
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/repo ", trace.session.cwd.?);
    try std.testing.expectEqualStrings(
        "[\"/repo \",\"/repo\"]",
        trace.session.workspace_paths_json.?,
    );
}

test "summary rows over the workspace limit raise the workspaces_incomplete limitation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit = core.sqlite_readonly.workspaces_per_row_max;
    for ([_]usize{ limit, limit + 1 }) |distinct| {
        var uris: std.ArrayList(u8) = .empty;
        defer uris.deinit(allocator);
        for (0..distinct) |index| {
            const separator: []const u8 = if (index == 0) "[" else ",";
            const uri = try std.fmt.allocPrint(
                allocator,
                "{s}\"file:///repo/w{d}\"",
                .{ separator, index },
            );
            defer allocator.free(uri);
            try uris.appendSlice(allocator, uri);
        }
        try uris.append(allocator, ']');
        var trace = try parseWithSummaryWorkspaces(io, tmp.dir, uris.items);
        defer trace.deinit(allocator);
        const limitations = trace.antigravity_limitations;
        try std.testing.expectEqual(distinct > limit, limitations.workspaces_incomplete);
        try std.testing.expectEqual(limit, trace.session.workspace_paths.items.len);
    }
}
