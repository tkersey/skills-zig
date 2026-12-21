const std = @import("std");
const definition_core = @import("definition_core");
const definition = @import("definition.zig");
const execution = @import("execution.zig");

pub const schema = "seq-observation-result/v2";

pub const Selection = struct {
    pub const Source = struct { name: []const u8, root: []const u8 };
    sources: [4]?Source = @splat(null),
    brain_roots: []const []const u8 = &.{},
    all_sources: bool = false,
    roots_only: bool = false,
    exclude_current: bool = false,
    excluded_ids: [4]?[]const u8 = @splat(null),
    excluded_pi_path: ?[]const u8 = null,
    path: ?[]const u8 = null,
    root: ?[]const u8 = null,
    archive_root: ?[]const u8 = null,
    root_explicit: bool = false,
    session_id: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    since_ms: ?i64 = null,
    until_ms: ?i64 = null,

    pub fn validateText(self: Selection) !void {
        for (self.sources) |item| {
            const source = item orelse continue;
            if (!std.unicode.utf8ValidateSlice(source.root)) {
                return error.ObservationSelectionNotUtf8;
            }
        }
        for (self.brain_roots) |brain| {
            if (!std.unicode.utf8ValidateSlice(brain)) return error.ObservationSelectionNotUtf8;
        }
        inline for (.{
            "path", "root", "archive_root", "session_id", "repo", "excluded_pi_path",
        }) |field| {
            if (@field(self, field)) |value| {
                if (!std.unicode.utf8ValidateSlice(value)) {
                    return error.ObservationSelectionNotUtf8;
                }
            }
        }
    }

    fn hashText(hasher: *std.crypto.hash.sha2.Sha256, value: ?[]const u8) void {
        const text = value orelse return hasher.update(&.{0});
        hasher.update(&.{1});
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(text.len), .big);
        hasher.update(&length);
        hasher.update(text);
    }

    pub fn exclusionDigest(self: Selection) [71]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("seq-exclude-current/v1\x00");
        for (self.excluded_ids) |id| hashText(&hasher, id);
        hashText(&hasher, self.excluded_pi_path);
        return "sha256:".* ++ std.fmt.bytesToHex(hasher.finalResult(), .lower);
    }

    pub fn digest(self: Selection) [71]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("seq-observation-selection/v3\x00");
        hasher.update(&.{
            @intFromBool(self.root_explicit),
            @intFromBool(self.all_sources),
            @intFromBool(self.roots_only),
            @intFromBool(self.exclude_current),
        });
        if (self.exclude_current) hasher.update(&self.exclusionDigest());
        for (self.sources) |item| {
            if (item) |source| {
                hashText(&hasher, source.name);
                hashText(&hasher, source.root);
            } else hashText(&hasher, null);
        }
        for (self.brain_roots) |brain| hashText(&hasher, brain);
        hashText(&hasher, null);
        inline for (.{ "path", "root", "archive_root", "session_id", "repo" }) |field| {
            hashText(&hasher, @field(self, field));
        }
        inline for (.{ "since_ms", "until_ms" }) |field| {
            if (@field(self, field)) |value| {
                hasher.update(&.{1});
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(i64, &bytes, value, .big);
                hasher.update(&bytes);
            } else hasher.update(&.{0});
        }
        var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        hasher.final(&raw);
        return "sha256:".* ++ std.fmt.bytesToHex(raw, .lower);
    }
};

pub const Context = struct {
    as_of_ms: i64,
    ongoing_threshold_secs: i64,
    source_metadata_digest: []const u8,
};

pub const Corpus = struct {
    adapter: []const u8,
    digest: []const u8,
    files: usize,
    sessions: usize,
    parser_warning_count: usize,
};

pub const Envelope = struct {
    definition_plan: *const definition.Plan,
    projection_name: []const u8,
    parameters_digest: []const u8,
    seq_version: []const u8,
    selection: Selection,
    context: Context,
    corpus: Corpus,
    rows: execution.Rows,
    compile_stats: definition_core.result.CompileStats,
    execution_stats: definition_core.result.ExecutionStats,
    discovery_files_opened: usize = 0,
    discovery_bytes_read: usize = 0,
    limitations: []const []const u8 = &.{},
};

pub fn renderJsonAlloc(
    allocator: std.mem.Allocator,
    envelope: Envelope,
) ![]u8 {
    try validateEnvelope(envelope);
    const projection = findProjection(
        envelope.definition_plan.projections,
        envelope.projection_name,
    ).?;
    var output = BoundedJson.init(
        allocator,
        envelope.definition_plan.bounds.max_output_bytes,
    );
    errdefer output.deinit();

    try writeIdentityAndCorpus(&output, envelope);
    try writeRows(&output, envelope, projection);
    try writeStats(&output, envelope);
    try writeLimitations(&output, envelope.limitations);
    return output.toOwnedMeasuredSlice();
}

fn writeIdentityAndCorpus(
    output: *BoundedJson,
    envelope: Envelope,
) !void {
    try output.raw("{\"schema\":");
    try output.string(schema);
    try output.raw(",\"seq_version\":");
    try output.string(envelope.seq_version);
    try output.raw(",\"definition\":{\"id\":");
    try output.string(envelope.definition_plan.id);
    try output.raw(",\"digest\":");
    try output.string(&envelope.definition_plan.closure_digest);
    try output.raw(",\"abi\":");
    try output.string(definition.abi);
    try output.raw("},\"corpus\":{\"adapter\":");
    try output.string(envelope.corpus.adapter);
    try output.raw(",\"digest\":");
    try output.string(envelope.corpus.digest);
    try output.raw(",\"files\":");
    try output.usizeValue(envelope.corpus.files);
    try output.raw(",\"sessions\":");
    try output.usizeValue(envelope.corpus.sessions);
    try output.raw(",\"parser_warning_count\":");
    try output.usizeValue(envelope.corpus.parser_warning_count);
    try output.raw(",\"semantic_contamination\":\"not_assessed\"");
    try output.raw("},\"parameters_digest\":");
    try output.string(envelope.parameters_digest);
    try output.raw(",\"projection\":");
    try output.string(envelope.projection_name);
    try output.raw(",\"selection\":{");
    inline for (.{ "path", "root", "archive_root", "session_id", "repo" }, 0..) |field, index| {
        if (index != 0) try output.raw(",");
        try output.string(field);
        try output.raw(":");
        if (@field(envelope.selection, field)) |value| {
            try output.string(value);
        } else try output.raw("null");
    }
    inline for (.{ "since_ms", "until_ms" }) |field| {
        try output.raw(",");
        try output.string(field);
        try output.raw(":");
        if (@field(envelope.selection, field)) |value| {
            try output.i128Value(value);
        } else try output.raw("null");
    }
    try output.raw(",\"root_explicit\":");
    try output.boolean(envelope.selection.root_explicit);
    try writeSelectionScope(output, envelope.selection);
    try output.raw("},\"selection_digest\":");
    try output.string(&envelope.selection.digest());
    try output.raw(",\"context\":{\"as_of_ms\":");
    try output.i128Value(envelope.context.as_of_ms);
    try output.raw(",\"ongoing_threshold_secs\":");
    try output.i128Value(envelope.context.ongoing_threshold_secs);
    try output.raw(",\"source_metadata_digest\":");
    try output.string(envelope.context.source_metadata_digest);
    try output.raw("}");
}

fn writeSelectionScope(output: *BoundedJson, selection: Selection) !void {
    try output.raw(",\"sources\":[");
    var first = true;
    for (selection.sources) |item| {
        const source = item orelse continue;
        if (!first) try output.raw(",");
        first = false;
        try output.string(source.name);
    }
    try output.raw("],\"source_roots\":{");
    first = true;
    for (selection.sources) |item| {
        const source = item orelse continue;
        if (!first) try output.raw(",");
        first = false;
        try output.string(source.name);
        try output.raw(":");
        try output.string(source.root);
    }
    try output.raw("},\"antigravity_brain_roots\":[");
    for (selection.brain_roots, 0..) |brain, index| {
        if (index > 0) try output.raw(",");
        try output.string(brain);
    }
    try output.raw("],\"all_sources\":");
    try output.boolean(selection.all_sources);
    try output.raw(",\"roots_only\":");
    try output.boolean(selection.roots_only);
    try output.raw(",\"exclude_current\":");
    try output.boolean(selection.exclude_current);
    if (selection.exclude_current) {
        try output.raw(",\"exclusion_digest\":");
        try output.string(&selection.exclusionDigest());
    }
}

fn writeRows(
    output: *BoundedJson,
    envelope: Envelope,
    projection: *const definition.Projection,
) !void {
    try output.raw(",\"data\":{\"schema\":");
    try output.string(projection.schema_id);
    try output.raw(",\"rows\":[");
    const row_count = try envelope.rows.count();
    for (0..row_count) |row_index| {
        if (row_index != 0) try output.raw(",");
        try output.raw("{");
        const row = envelope.rows.row(row_index);
        for (projection.fields, 0..) |field, field_index| {
            if (field_index != 0) try output.raw(",");
            try output.string(field);
            try output.raw(":");
            try output.writeValue(row[field_index]);
        }
        try output.raw("}");
    }
}

fn writeStats(
    output: *BoundedJson,
    envelope: Envelope,
) !void {
    try output.raw("]},\"stats\":{\"cache_hit\":");
    try output.boolean(envelope.compile_stats.cache_hit);
    try output.raw(",\"cache_write_failed\":");
    try output.boolean(envelope.compile_stats.cache_write_failed);
    try output.raw(",\"compile_ns\":");
    try output.u64Value(envelope.compile_stats.compile_ns);
    try output.raw(",\"closure_files\":");
    try output.usizeValue(envelope.compile_stats.closure_files);
    try output.raw(",\"closure_bytes\":");
    try output.usizeValue(envelope.compile_stats.closure_bytes);
    try output.raw(",\"execution_ns\":");
    try output.u64Value(envelope.execution_stats.execution_ns);
    try output.raw(",\"physical_passes\":");
    try output.usizeValue(envelope.execution_stats.physical_passes);
    try output.raw(",\"files_opened\":");
    try output.usizeValue(envelope.execution_stats.files_opened);
    try output.raw(",\"bytes_read\":");
    try output.usizeValue(envelope.execution_stats.bytes_read);
    try output.raw(",\"discovery_files_opened\":");
    try output.usizeValue(envelope.discovery_files_opened);
    try output.raw(",\"discovery_bytes_read\":");
    try output.usizeValue(envelope.discovery_bytes_read);
    try output.raw(",\"corpus_bytes_read\":");
    try output.usizeValue(envelope.execution_stats.bytes_read - envelope.discovery_bytes_read);
    try output.raw(",\"rows_scanned\":");
    try output.usizeValue(envelope.execution_stats.rows_scanned);
    try output.raw(",\"rows_materialized\":");
    try output.usizeValue(envelope.execution_stats.rows_materialized);
    try output.raw(",\"output_rows\":");
    try output.usizeValue(envelope.execution_stats.output_rows);
    try output.raw(",\"output_bytes\":");
    try output.measuredUsizeValue();
}

fn writeLimitations(
    output: *BoundedJson,
    limitations: []const []const u8,
) !void {
    try output.raw("},\"limitations\":[");
    for (limitations, 0..) |limitation, index| {
        if (index != 0) try output.raw(",");
        try output.string(limitation);
    }
    try output.raw("],\"authority_granted\":false}");
}

fn validateEnvelope(envelope: Envelope) !void {
    const projection = findProjection(
        envelope.definition_plan.projections,
        envelope.projection_name,
    ) orelse return error.UnknownObservationProjection;
    try definition_core.json.digest(envelope.parameters_digest);
    try definition_core.json.digest(envelope.corpus.digest);
    try definition_core.json.digest(envelope.context.source_metadata_digest);
    if (envelope.discovery_files_opened > envelope.execution_stats.files_opened or
        envelope.discovery_bytes_read > envelope.execution_stats.bytes_read)
    {
        return error.ObservationResultStatsMismatch;
    }
    if (envelope.corpus.adapter.len == 0 or
        envelope.corpus.adapter.len > 128 or
        !std.unicode.utf8ValidateSlice(envelope.corpus.adapter))
    {
        return error.InvalidCorpusAdapter;
    }
    if (envelope.rows.width != projection.fields.len) {
        return error.ObservationResultWidthMismatch;
    }
    const row_count = try envelope.rows.count();
    if (row_count > envelope.definition_plan.bounds.max_rows) {
        return error.ObservationRowBoundExceeded;
    }
    if (envelope.execution_stats.output_rows != row_count) {
        return error.ObservationResultStatsMismatch;
    }
    if (envelope.limitations.len >
        envelope.definition_plan.bounds.max_diagnostics)
    {
        return error.ObservationLimitationsBoundExceeded;
    }
    for (envelope.limitations) |limitation| {
        if (!std.unicode.utf8ValidateSlice(limitation)) {
            return error.InvalidObservationLimitation;
        }
    }
}

fn findProjection(
    projections: []const definition.Projection,
    name: []const u8,
) ?*const definition.Projection {
    for (projections) |*projection| {
        if (std.mem.eql(u8, projection.name, name)) return projection;
    }
    return null;
}

const BoundedJson = struct {
    const measurement_width: usize = 20;

    allocator: std.mem.Allocator,
    output: std.Io.Writer.Allocating,
    max_bytes: usize,
    measurement_offset: ?usize = null,

    fn init(allocator: std.mem.Allocator, max_bytes: usize) BoundedJson {
        return .{
            .allocator = allocator,
            .output = .init(allocator),
            .max_bytes = max_bytes,
        };
    }

    fn deinit(self: *BoundedJson) void {
        self.output.deinit();
        self.* = undefined;
    }

    fn toOwnedMeasuredSlice(self: *BoundedJson) ![]u8 {
        const offset = self.measurement_offset orelse
            return error.ObservationOutputMeasurementMissing;
        var bytes = try self.output.toOwnedSlice();
        errdefer self.allocator.free(bytes);
        const base_len = bytes.len - measurement_width;
        var measured_len = base_len + 1;
        for (0..4) |_| {
            const next = base_len + decimalDigits(measured_len);
            if (next == measured_len) break;
            measured_len = next;
        }
        if (measured_len > self.max_bytes) {
            return error.ObservationOutputBytesExceeded;
        }
        var buffer: [measurement_width]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{d}", .{measured_len}) catch
            return error.IntegerFormatFailed;
        const digits = writer.buffered();
        std.mem.copyForwards(
            u8,
            bytes[offset + digits.len .. measured_len],
            bytes[offset + measurement_width ..],
        );
        @memcpy(bytes[offset..][0..digits.len], digits);
        bytes = self.allocator.realloc(bytes, measured_len) catch
            return error.OutOfMemory;
        return bytes;
    }

    fn raw(self: *BoundedJson, bytes: []const u8) !void {
        try self.ensure(bytes.len);
        self.output.writer.writeAll(bytes) catch return error.OutOfMemory;
    }

    fn string(self: *BoundedJson, value: []const u8) !void {
        const encoded_length = try canonicalStringLength(value);
        try self.ensure(encoded_length);
        definition_core.canonical_json.writeCanonicalString(
            &self.output.writer,
            value,
        ) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
    }

    fn boolean(self: *BoundedJson, value: bool) !void {
        try self.raw(if (value) "true" else "false");
    }

    fn usizeValue(self: *BoundedJson, value: usize) !void {
        var buffer: [32]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{d}", .{value}) catch return error.IntegerFormatFailed;
        try self.raw(writer.buffered());
    }

    fn u64Value(self: *BoundedJson, value: u64) !void {
        var buffer: [32]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{d}", .{value}) catch return error.IntegerFormatFailed;
        try self.raw(writer.buffered());
    }

    fn i128Value(self: *BoundedJson, value: i128) !void {
        var buffer: [40]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{d}", .{value}) catch return error.IntegerFormatFailed;
        try self.raw(writer.buffered());
    }

    fn measuredUsizeValue(self: *BoundedJson) !void {
        if (self.measurement_offset != null) {
            return error.ObservationOutputMeasurementDuplicate;
        }
        self.measurement_offset = self.output.written().len;
        try self.raw("00000000000000000000");
    }

    fn writeValue(self: *BoundedJson, item: execution.Value) !void {
        switch (item) {
            .string => |text| try self.string(text),
            .integer => |number| {
                var buffer: [32]u8 = undefined;
                var writer = std.Io.Writer.fixed(&buffer);
                writer.print("{d}", .{number}) catch
                    return error.IntegerFormatFailed;
                try self.raw(writer.buffered());
            },
            .float => |number| {
                var buffer: [64]u8 = undefined;
                var writer = std.Io.Writer.fixed(&buffer);
                definition_core.canonical_json.writeCanonicalFloat(
                    &writer,
                    number,
                ) catch |err| switch (err) {
                    error.WriteFailed => return error.FloatFormatFailed,
                    else => return err,
                };
                try self.raw(writer.buffered());
            },
            .boolean => |flag| try self.boolean(flag),
            .json => |raw_json| try self.jsonValue(raw_json),
            .null => try self.raw("null"),
        }
    }

    fn jsonValue(self: *BoundedJson, raw_json: []const u8) !void {
        var parsed = std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            raw_json,
            .{
                .allocate = .alloc_always,
                .duplicate_field_behavior = .@"error",
                .parse_numbers = false,
            },
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidObservationJsonValue,
        };
        defer parsed.deinit();
        const canonical = definition_core.canonical_json.canonicalJsonAlloc(
            self.allocator,
            parsed.value,
        ) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
        defer self.allocator.free(canonical);
        try self.raw(canonical);
    }

    fn ensure(self: *BoundedJson, additional: usize) !void {
        const next = std.math.add(
            usize,
            self.output.written().len,
            additional,
        ) catch return error.ObservationOutputBytesExceeded;
        if (next > self.max_bytes +| (measurement_width - 1)) {
            return error.ObservationOutputBytesExceeded;
        }
    }
};

fn decimalDigits(value: usize) usize {
    var remaining = value;
    var count: usize = 1;
    while (remaining >= 10) : (count += 1) remaining /= 10;
    return count;
}

fn canonicalStringLength(value: []const u8) !usize {
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
    var length: usize = 2;
    for (value) |byte| {
        const additional: usize = switch (byte) {
            '"', '\\', 0x08, 0x09, 0x0a, 0x0c, 0x0d => 2,
            0x00...0x07, 0x0b, 0x0e...0x1f => 6,
            else => 1,
        };
        length = std.math.add(usize, length, additional) catch
            return error.ObservationOutputBytesExceeded;
    }
    return length;
}

fn renderForAllocationFailure(
    allocator: std.mem.Allocator,
    envelope: Envelope,
) !void {
    const rendered = renderJsonAlloc(allocator, envelope) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer allocator.free(rendered);
}

const zero_digest =
    "sha256:0000000000000000000000000000000000000000000000000000000000000000";

const result_definition =
    \\{
    \\  "schema": "seq-observation-definition/v1",
    \\  "id": "example/result",
    \\  "requires": {"abi": "seq-observation-abi/v1", "operators": ["project"]},
    \\  "parameters": {},
    \\  "selectors": [],
    \\  "relations": [],
    \\  "inputs": [{
    \\    "name": "facts",
    \\    "schema": "example-facts/v1",
    \\    "fields": [
    \\      {"name": "id", "type": "string", "nullable": false},
    \\      {"name": "score", "type": "float", "nullable": false},
    \\      {"name": "detail", "type": "json", "nullable": true}
    \\    ],
    \\    "max_rows": 10,
    \\    "max_bytes": 4096
    \\  }],
    \\  "pipeline": [
    \\    {"op": "project", "input": "facts", "as": "rows",
    \\     "fields": ["id", "score", "detail"]}
    \\  ],
    \\  "projections": {
    \\    "rows": {"relation": "rows", "schema": "example-rows/v1",
    \\             "fields": ["id", "score", "detail"], "renderers": ["json"]}
    \\  },
    \\  "bounds": {
    \\    "max_rows": 10,
    \\    "max_output_bytes": 8192,
    \\    "max_fold_states": 2,
    \\    "max_input_bytes": 4096
    \\  }
    \\}
;

const bounded_result_definition =
    \\{
    \\  "schema": "seq-observation-definition/v1",
    \\  "id": "example/result-bound",
    \\  "requires": {"abi": "seq-observation-abi/v1", "operators": ["project"]},
    \\  "parameters": {},
    \\  "selectors": [],
    \\  "relations": [],
    \\  "inputs": [{
    \\    "name": "facts",
    \\    "schema": "example-facts/v1",
    \\    "fields": [{"name": "id", "type": "string", "nullable": false}],
    \\    "max_rows": 1,
    \\    "max_bytes": 1024
    \\  }],
    \\  "pipeline": [
    \\    {"op": "project", "input": "facts", "as": "rows", "fields": ["id"]}
    \\  ],
    \\  "projections": {
    \\    "rows": {"relation": "rows", "schema": "example-rows/v1",
    \\             "fields": ["id"], "renderers": ["json"]}
    \\  },
    \\  "bounds": {
    \\    "max_rows": 1,
    \\    "max_output_bytes": 64,
    \\    "max_fold_states": 1,
    \\    "max_input_bytes": 1024
    \\  }
    \\}
;

const TestDefinition = struct {
    closure: definition_core.closure.Closure,
    plan: definition.Plan,

    fn init(dir: *std.Io.Dir, source: []const u8) !TestDefinition {
        try dir.writeFile(std.testing.io, .{
            .sub_path = "observation.json",
            .data = source,
        });
        var closure = try definition_core.closure.loadFromDir(
            std.testing.io,
            std.testing.allocator,
            dir,
            "observation.json",
            .{},
        );
        errdefer closure.deinit(std.testing.allocator);
        return .{
            .closure = closure,
            .plan = try definition.compile(
                std.testing.allocator,
                &closure,
                "observation.json",
            ),
        };
    }

    fn deinit(self: *TestDefinition) void {
        self.plan.deinit(std.testing.allocator);
        self.closure.deinit(std.testing.allocator);
        self.* = undefined;
    }
};

fn testEnvelope(
    plan: *const definition.Plan,
    parameters_digest: []const u8,
    values: []const execution.Value,
    compile_stats: definition_core.result.CompileStats,
) Envelope {
    return .{
        .definition_plan = plan,
        .projection_name = "rows",
        .parameters_digest = parameters_digest,
        .seq_version = "1.4.0",
        .selection = .{},
        .context = .{
            .as_of_ms = 1_000,
            .ongoing_threshold_secs = 60,
            .source_metadata_digest = zero_digest,
        },
        .corpus = .{
            .adapter = "immutable-relation/v1",
            .digest = zero_digest,
            .files = 1,
            .sessions = 0,
            .parser_warning_count = 0,
        },
        .rows = .{ .values = values, .width = 3 },
        .compile_stats = compile_stats,
        .execution_stats = .{ .rows_scanned = 1, .output_rows = 1 },
        .limitations = &.{"external facts are caller supplied"},
    };
}

test "observation result preserves identities provenance limits and no authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDefinition.init(&tmp.dir, result_definition);
    defer fixture.deinit();
    var bindings = try definition_core.parameters.bind(
        std.testing.allocator,
        &fixture.plan.parameter_declarations,
        &.{},
    );
    defer bindings.deinit(std.testing.allocator);
    const values = [_]execution.Value{
        .{ .string = "row\none" },
        .{ .float = 1.5 },
        .{ .json = "{\"a\":9007199254740992.1}" },
    };
    const envelope = testEnvelope(
        &fixture.plan,
        &bindings.values_digest,
        &values,
        .{
            .cache_hit = true,
            .closure_files = 1,
            .closure_bytes = 1024,
        },
    );
    const rendered = try renderJsonAlloc(std.testing.allocator, envelope);
    defer std.testing.allocator.free(rendered);
    try expectResultEnvelope(rendered);
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        renderForAllocationFailure,
        .{testEnvelope(&fixture.plan, &bindings.values_digest, &values, .{})},
    );
}

fn expectResultEnvelope(rendered: []const u8) !void {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        rendered,
        .{},
    );
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(
        rendered.len,
        @as(
            usize,
            @intCast(
                root.get("stats").?.object.get("output_bytes").?.integer,
            ),
        ),
    );
    try std.testing.expectEqualStrings(
        schema,
        root.get("schema").?.string,
    );
    try std.testing.expect(!root.get("authority_granted").?.bool);
    try std.testing.expectEqualStrings("1.4.0", root.get("seq_version").?.string);
    const corpus = root.get("corpus").?.object;
    try std.testing.expect(corpus.get("contaminated") == null);
    try std.testing.expectEqual(@as(i64, 0), corpus.get("parser_warning_count").?.integer);
    try std.testing.expectEqualStrings(
        "not_assessed",
        corpus.get("semantic_contamination").?.string,
    );
    try std.testing.expectEqualStrings(
        &(Selection{}).digest(),
        root.get("selection_digest").?.string,
    );
    try std.testing.expectEqualStrings(
        "row\none",
        root.get("data").?.object.get("rows").?.array.items[0]
            .object.get("id").?.string,
    );
    try std.testing.expectEqualStrings(
        zero_digest,
        root.get("corpus").?.object.get("digest").?.string,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            rendered,
            "\"a\":9007199254740992.1",
        ) != null,
    );
}

test "selection identity retains every resolved selector and default-root provenance" {
    const base = Selection{
        .path = "/sessions/one.jsonl",
        .root = "/sessions",
        .session_id = "one",
        .repo = "/repo",
        .since_ms = 1,
        .until_ms = 2,
    };
    inline for (.{ "path", "root", "session_id", "repo" }) |field| {
        var changed = base;
        @field(changed, field) = "different";
        try std.testing.expect(!std.mem.eql(u8, &base.digest(), &changed.digest()));
        @field(changed, field) = null;
        try std.testing.expect(!std.mem.eql(u8, &base.digest(), &changed.digest()));
    }
    inline for (.{ "since_ms", "until_ms" }) |field| {
        var changed = base;
        @field(changed, field) = 3;
        try std.testing.expect(!std.mem.eql(u8, &base.digest(), &changed.digest()));
    }
    var explicit = base;
    explicit.root_explicit = true;
    try std.testing.expect(!std.mem.eql(u8, &base.digest(), &explicit.digest()));
}

test "selection binds source roots and active exclusions even with an unchanged corpus" {
    var base = Selection{ .root = "multi-source", .archive_root = "/archive" };
    base.sources[0] = .{ .name = "codex", .root = "/sessions" };
    base.sources[1] = .{ .name = "claude-code", .root = "/projects" };
    base.sources[2] = .{ .name = "antigravity", .root = "/app" };
    base.brain_roots = &.{ "/app/brain", "/cli/brain" };
    for (0..9) |index| {
        var changed = base;
        switch (index) {
            0 => changed.sources[1] = null,
            1 => changed.sources[1].?.root = "/other",
            2 => changed.archive_root = "/other",
            3 => changed.brain_roots = &.{"/app/brain"},
            4 => changed.roots_only = true,
            5 => changed.all_sources = true,
            6 => changed.exclude_current = true,
            7 => changed.excluded_ids[2] = "x",
            8 => changed.excluded_pi_path = "/current",
            else => unreachable,
        }
        if (index >= 7) {
            try std.testing.expectEqual(base.digest(), changed.digest());
            changed.exclude_current = true;
            var excluded = base;
            excluded.exclude_current = true;
            try std.testing.expect(!std.mem.eql(u8, &excluded.digest(), &changed.digest()));
        }
        try std.testing.expect(!std.mem.eql(u8, &base.digest(), &changed.digest()));
    }
}

test "selection text must be UTF-8 before any corpus is read" {
    try (Selection{ .path = "/sessions/one.jsonl", .root = "/sessions" }).validateText();
    const fields = .{ "path", "root", "archive_root", "session_id", "repo", "excluded_pi_path" };
    inline for (fields) |field| {
        var selection = Selection{};
        @field(selection, field) = "/caf\xe9";
        try std.testing.expectError(error.ObservationSelectionNotUtf8, selection.validateText());
    }
}

test "observation result fails before emitting beyond the declared byte bound" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDefinition.init(&tmp.dir, bounded_result_definition);
    defer fixture.deinit();
    const values = [_]execution.Value{.{ .string = "bounded" }};
    var envelope = testEnvelope(&fixture.plan, zero_digest, &values, .{});
    envelope.rows.width = 1;
    envelope.limitations = &.{};
    try std.testing.expectError(
        error.ObservationOutputBytesExceeded,
        renderJsonAlloc(std.testing.allocator, envelope),
    );
}
