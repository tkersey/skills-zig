const std = @import("std");
const app_meta = @import("app_meta");
const definition_core = @import("definition_core");
const seq = @import("seq_v1_core");
const durable_store = @import("durable_store");

const Version = app_meta.version;
const source_adapter_version = "seq-source-adapter-set/v5";
const max_output_cells: usize = 4_000_000;
const ongoing_threshold_secs: i64 = 60;

const Help =
    \\seq
    \\
    \\Provenance-preserving observations over agent execution and session evidence.
    \\
    \\usage: seq <command> [options]
    \\
    \\definition commands:
    \\  seq definition check --definition <file> [--format json|text]
    \\  seq definition describe --definition <file> [--format json|text]
    \\
    \\observation commands:
    \\  seq observe --definition <file> --projection <name>
    \\    [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\    [--session-id <id> | --path <file>] [--repo <dir>]
    \\    [--roots-only] [--exclude-current]
    \\    [--since <time>] [--until <time>] [--last <duration>]
    \\    [--input <name>=<file|->]... [--param <name>=<value>]...
    \\    [--format json]
    \\  seq explain --definition <file> --projection <name>
    \\    [--param <name>=<value>]... [--format json|text]
    \\
    \\physical commands:
    \\  sessions
    \\  turns
    \\  session-detail
    \\  tool-lifecycle
    \\  session-graph
    \\  tail
    \\  find-session
    \\  datasets
    \\  dataset-schema
    \\  query
    \\  index
    \\
    \\metadata commands:
    \\  seq capabilities [--format json|text]
    \\  seq version
    \\
    \\Sources: codex (default), claude-code, antigravity, pi. --source chooses a default root;
    \\explicit roots and paths detect content.
    \\
    \\Definitions are passive JSON. Seq reports observations and limitations
    \\without granting authority.
    \\
;

const Format = enum {
    json,
    text,

    fn parse(raw: []const u8) !Format {
        if (std.mem.eql(u8, raw, "json")) return .json;
        if (std.mem.eql(u8, raw, "text")) return .text;
        return error.UnsupportedFormat;
    }
};

const DefinitionArgs = struct {
    definition_path: []const u8,
    format: Format,
};

const ObserveArgs = struct {
    definition_path: []const u8,
    projection: []const u8,
    selectors: seq.native.Options,
    input_specs: []const []const u8,
    parameter_specs: []const []const u8,
    format: Format,
    resolved_root: ?[]const u8 = null,
    antigravity_roots: ?seq.antigravity_native.Roots = null,
    resolved_archive_root: ?[]const u8 = null,
    multi_roots: [4]?[]const u8 = @splat(null),
    as_of_ms: i64 = 0,
    repo_matcher_owned: ?seq.trace_core.git_repo.RepoMatcher = null,

    fn selection(self: *const ObserveArgs) seq.result.Selection {
        var result = seq.result.Selection{
            .all_sources = self.selectors.sources.explicit_all,
            .roots_only = self.selectors.roots_only,
            .exclude_current = self.selectors.exclude_current,
            .excluded_ids = seq.native.currentSessionIds(self.selectors.environment),
            .excluded_pi_path = self.selectors.excluded_pi_path,
            .brain_roots = self.selectors.antigravity_brains orelse &.{},
            .path = self.selectors.path,
            .root = self.resolved_root orelse self.selectors.root,
            .archive_root = self.resolved_archive_root,
            .root_explicit = self.selectors.root != null,
            .session_id = self.selectors.session_id,
            .repo = self.selectors.repo,
            .since_ms = self.selectors.since_ms,
            .until_ms = self.selectors.until_ms,
        };
        if (self.selectors.root != null or self.selectors.path != null) return result;
        for (std.enums.values(seq.native.Source), 0..) |source, index| {
            const root = if (self.selectors.sources.isMulti())
                self.multi_roots[index]
            else if (source == (self.selectors.source orelse .codex))
                self.resolved_root
            else
                null;
            const resolved = root orelse continue;
            result.sources[index] = .{ .name = source.label(), .root = resolved };
        }
        return result;
    }

    fn freshnessOptions(self: *const ObserveArgs) seq.trace_adapter.Options {
        return .{
            .ongoing_threshold_secs = ongoing_threshold_secs,
            .as_of_ns = @as(i128, self.as_of_ms) * std.time.ns_per_ms,
            .antigravity_summary_cache = self.selectors.antigravity_summary_cache,
            .repo_matcher = self.selectors.repo_matcher,
        };
    }

    fn traceOptions(self: *const ObserveArgs, max_input_bytes: usize) seq.trace_adapter.Options {
        var options = self.freshnessOptions();
        options.max_input_bytes = max_input_bytes;
        return options;
    }

    fn bindRepoMatcher(
        self: *ObserveArgs,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
    ) !void {
        try self.selection().validateText();
        if (self.selectors.repo_matcher != null) return;
        self.repo_matcher_owned = try self.selectors.initRepoMatcher(allocator, io, dir);
        if (self.repo_matcher_owned) |*matcher| self.selectors.repo_matcher = matcher;
    }

    fn resolveRoots(
        self: *ObserveArgs,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
    ) !void {
        try self.selection().validateText();
        if (self.selectors.path != null) return;
        try validateDefaultObservationRootUtf8(allocator, self, io, dir);
        if (self.selectors.root == null and self.selectors.sources.isMulti()) {
            try self.resolveMultiRoots(allocator, io, dir);
        } else if (self.selectors.root == null and self.selectors.source == .antigravity) {
            self.antigravity_roots = try seq.antigravity_native.resolveRootsAlloc(
                allocator,
                self.selectors.environment,
                io,
                dir,
            );
            self.resolved_root = self.antigravity_roots.?.display_root;
            self.selectors.antigravity_brains = self.antigravity_roots.?.brain_roots;
        } else {
            self.resolved_root = try resolveObservationRootAlloc(allocator, self, io, dir);
            if (observesCodexDefaultRoot(self)) {
                self.resolved_archive_root = try seq.native.archiveRootAlloc(
                    allocator,
                    self.resolved_root.?,
                );
            }
        }
        try self.selection().validateText();
    }

    fn resolveMultiRoots(
        self: *ObserveArgs,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
    ) !void {
        for (std.enums.values(seq.native.Source), 0..) |source, index| {
            if (!self.selectors.sources.contains(source)) continue;
            if (source == .antigravity) {
                self.antigravity_roots = seq.antigravity_native.resolveRootsAlloc(
                    allocator,
                    self.selectors.environment,
                    io,
                    dir,
                ) catch |err| {
                    if (err != error.EnvironmentVariableNotFound) return err;
                    if (self.selectors.sources.explicit_all) continue;
                    return error.SessionRootUnavailable;
                };
                const roots = self.antigravity_roots.?;
                self.selectors.antigravity_brains = roots.brain_roots;
                self.multi_roots[index] = roots.display_root;
                continue;
            }
            const root = seq.native.resolveSourceRootAlloc(
                allocator,
                self.selectors,
                source,
                io,
                dir,
            ) catch |err| {
                if (err != error.EnvironmentVariableNotFound) return err;
                if (self.selectors.sources.explicit_all) continue;
                return error.SessionRootUnavailable;
            };
            self.multi_roots[index] = root;
            if (source == .codex) {
                self.resolved_archive_root = try seq.native.archiveRootAlloc(allocator, root);
            }
        }
        self.resolved_root = "multi-source";
    }

    fn deinit(self: *ObserveArgs, allocator: std.mem.Allocator) void {
        for (std.enums.values(seq.native.Source), self.multi_roots) |source, root| {
            if (source == .antigravity) continue;
            if (root) |owned| allocator.free(owned);
        }
        if (self.antigravity_roots) |*roots| {
            roots.deinit(allocator);
        } else if (!self.selectors.sources.isMulti()) {
            if (self.resolved_root) |root| allocator.free(root);
        }
        if (self.resolved_archive_root) |root| allocator.free(root);
        if (self.repo_matcher_owned) |*matcher| matcher.deinit(allocator);
        allocator.free(self.input_specs);
        allocator.free(self.parameter_specs);
        self.* = undefined;
    }
};

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (isHostSequenceInvocation(argv[1..])) {
        const system_argv = try init.arena.allocator().alloc(
            []const u8,
            argv.len,
        );
        system_argv[0] = "/usr/bin/seq";
        @memcpy(system_argv[1..], argv[1..]);
        return std.process.replace(init.io, .{ .argv = system_argv });
    }
    const code = runWithArgv(
        init.io,
        std.Io.Dir.cwd(),
        init.gpa,
        init.environ_map,
        argv,
    ) catch |err| blk: {
        emitCommandError(init.io, err) catch |write_err| {
            if (isClosedPipe(write_err)) return;
            return write_err;
        };
        break :blk @as(u8, 2);
    };
    if (code != 0) std.process.exit(code);
}

pub fn runWithArgv(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    if (argv.len < 2) {
        try writeStdout(io, Help);
        return 0;
    }
    if (isHelp(argv[1])) {
        if (argv.len != 2) return error.UnexpectedArgument;
        try writeStdout(io, Help);
        return 0;
    }
    if (std.mem.eql(u8, argv[1], "version") or isVersion(argv[1])) {
        if (argv.len != 2) return error.UnexpectedArgument;
        var stdout_writer = std.Io.File.stdout().writer(io, &.{});
        try stdout_writer.interface.print("{s}\n", .{Version});
        return 0;
    }
    return runSubcommand(io, dir, allocator, environment, argv[1], argv[2..]);
}

fn runSubcommand(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    command_name: []const u8,
    argv: []const []const u8,
) !u8 {
    if (std.mem.eql(u8, command_name, "capabilities")) {
        if (isOnlyHelp(argv)) {
            try writeStdout(io, Help);
            return 0;
        }
        return emitCapabilities(io, argv);
    }
    if (std.mem.eql(u8, command_name, "definition")) {
        return runDefinitionCommand(io, dir, allocator, environment, argv);
    }
    if (std.mem.eql(u8, command_name, "observe")) {
        if (isOnlyHelp(argv)) {
            try writeStdout(io, Help);
            return 0;
        }
        return runObserve(io, dir, allocator, environment, argv);
    }
    if (std.mem.eql(u8, command_name, "explain")) {
        if (isOnlyHelp(argv)) {
            try writeStdout(io, Help);
            return 0;
        }
        return runExplain(io, dir, allocator, environment, argv);
    }
    if (seq.native.Command.parse(command_name)) |command| {
        if (isOnlyHelp(argv)) {
            try writeStdout(io, seq.native.help(command));
            return 0;
        }
        var stdout_writer = std.Io.File.stdout().writer(io, &.{});
        var diagnostic: seq.native.SourceDiagnostic = .{ .allocator = allocator };
        defer diagnostic.deinit();
        return seq.native.run(
            allocator,
            environment,
            command,
            argv,
            &stdout_writer.interface,
            io,
            dir,
            &diagnostic,
        ) catch |err| {
            if (diagnostic.path == null) return err;
            try emitSourceError(io, allocator, err, &diagnostic);
            return 2;
        };
    }
    return error.UnknownCommand;
}

fn runDefinitionCommand(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    if (argv.len == 0) return error.MissingDefinitionAction;
    if (std.mem.eql(u8, argv[0], "check")) {
        if (isOnlyHelp(argv[1..])) {
            try writeStdout(io, Help);
            return 0;
        }
        return runDefinitionCheck(io, dir, allocator, environment, argv[1..]);
    }
    if (std.mem.eql(u8, argv[0], "describe")) {
        if (isOnlyHelp(argv[1..])) {
            try writeStdout(io, Help);
            return 0;
        }
        return runDefinitionDescribe(io, dir, allocator, environment, argv[1..]);
    }
    return error.UnknownDefinitionAction;
}

fn runExplain(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    var args = try parseObserveArgs(io, allocator, argv);
    defer args.deinit(allocator);
    args.selectors.environment = environment;
    const normalized_repo = if (args.selectors.repo) |repo|
        try seq.native.absolutePathAlloc(allocator, environment, repo, io, dir)
    else
        null;
    defer if (normalized_repo) |repo| allocator.free(repo);
    if (normalized_repo) |repo| args.selectors.repo = repo;
    if (hasPhysicalSelector(args.selectors) or args.input_specs.len != 0) {
        return error.ExplainDoesNotReadCorpus;
    }
    const projection_names = [_][]const u8{args.projection};
    var context = try loadDefinition(
        io,
        dir,
        allocator,
        environment,
        args.definition_path,
        .{ .projection_names = &projection_names },
    );
    defer context.deinit(allocator);
    var bindings = try bindParameters(
        allocator,
        &context.definition_plan.parameter_declarations,
        args.parameter_specs,
    );
    defer bindings.deinit(allocator);
    if (usesRelationGraph(&context.definition_plan)) {
        var stdout_writer = std.Io.File.stdout().writer(io, &.{});
        try writeGraphExplanation(
            allocator,
            &stdout_writer.interface,
            &context,
            &args,
        );
        return 0;
    }
    var program = try seq.execution.compile(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        &bindings,
        args.projection,
    );
    defer program.deinit(allocator);

    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    if (args.format == .text) {
        try writeExplanationText(
            &stdout_writer.interface,
            &context,
            &args,
            &program,
        );
        return 0;
    }
    try writeExplanationJson(&stdout_writer.interface, &context, &args, &program);
    return 0;
}

fn writeGraphExplanation(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
    args: *const ObserveArgs,
) !void {
    const scans = try seq.relation_graph.requiredScanStages(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    );
    defer allocator.free(scans);
    const streaming = try seq.relation_graph.streamingLineagePlan(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    );
    const native_prefix = try seq.relation_graph.boundedNativePrefix(
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    );
    if (args.format == .text) {
        try writeGraphExplanationText(writer, context, args, scans.len, streaming, native_prefix);
        return;
    }
    try writer.writeAll(
        "{\"schema\":\"seq-observation-plan/v1\",\"definition\":{\"id\":",
    );
    try writeString(writer, context.definition_plan.id);
    try writer.writeAll(",\"digest\":");
    try writeString(writer, &context.definition_plan.closure_digest);
    try writer.writeAll(",\"abi\":\"");
    try writer.writeAll(seq.definition.abi);
    try writer.writeAll("\"},\"projection\":");
    try writeString(writer, args.projection);
    try writer.writeAll(",\"sources\":[");
    for (scans, 0..) |stage_index, index| {
        if (index != 0) try writer.writeByte(',');
        const scan = context.native_plan.stages[stage_index].operation.scan;
        try writer.writeAll("{\"kind\":\"physical\",\"relation\":");
        try writeString(writer, @tagName(scan.relation));
        try writer.writeByte('}');
    }
    try writer.print(
        "],\"stage_count\":{d},\"max_rows\":{d},\"compile_stats\":",
        .{ context.native_plan.stages.len, context.definition_plan.bounds.max_rows },
    );
    try writeCompileStats(writer, context.stats);
    try writeGraphStrategyJson(writer, context, streaming, native_prefix);
    try writer.writeAll(",\"corpus_read\":false,\"authority_granted\":false}\n");
}

fn writeGraphStrategyJson(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
    streaming: ?seq.relation_graph.StreamingLineagePlan,
    native_prefix: ?u16,
) !void {
    if (streaming) |schedule| {
        try writer.writeAll(
            ",\"strategy\":{\"kind\":\"partition-lineage-stream\",\"partition_relation\":",
        );
        try writeString(
            writer,
            @tagName(context.native_plan.stages[schedule.scan_stage].operation.scan.relation),
        );
        try writer.print(",\"retained_byte_bound\":{d}}}", .{streaming_retained_byte_bound});
    } else if (native_prefix) |stage| {
        try writer.writeAll(
            ",\"strategy\":{\"kind\":\"bounded-native-prefix\",\"prefix_relation\":",
        );
        try writeString(writer, context.native_plan.stages[stage].name);
        try writer.print(",\"retained_value_byte_bound\":{d}}}", .{
            context.definition_plan.bounds.max_output_bytes,
        });
    } else {
        try writer.writeAll(",\"strategy\":{\"kind\":\"materialized-graph\"}");
    }
}

fn writeGraphExplanationText(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
    args: *const ObserveArgs,
    scan_count: usize,
    streaming: ?seq.relation_graph.StreamingLineagePlan,
    native_prefix: ?u16,
) !void {
    try writer.print(
        "{s}@{s}\nprojection: {s}\nsources: {d}\nstages: {d}\nmax_rows: {d}\n",
        .{
            context.definition_plan.id,
            context.definition_plan.closure_digest[0..],
            args.projection,
            scan_count,
            context.native_plan.stages.len,
            context.definition_plan.bounds.max_rows,
        },
    );
    if (streaming) |schedule| {
        const scan = context.native_plan.stages[schedule.scan_stage].operation.scan;
        try writer.print(
            "strategy: partition-lineage-stream\npartition_relation: {s}\n" ++
                "retained_byte_bound: {d}\n",
            .{ @tagName(scan.relation), streaming_retained_byte_bound },
        );
    } else if (native_prefix) |stage| {
        try writer.print(
            "strategy: bounded-native-prefix\nprefix_relation: {s}\n" ++
                "retained_value_byte_bound: {d}\n",
            .{
                context.native_plan.stages[stage].name,
                context.definition_plan.bounds.max_output_bytes,
            },
        );
    } else {
        try writer.writeAll("strategy: materialized-graph\n");
    }
}

fn usesRelationGraph(definition_plan: *const seq.definition.Plan) bool {
    return definition_plan.requires(.derive) or
        definition_plan.requires(.join) or
        definition_plan.requires(.ordered_fold) or
        definition_plan.requires(.reachability) or
        definition_plan.requires(.union_relations);
}

fn emitGraphObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
) !u8 {
    const execution_start = monotonicNanoseconds(io);
    var graph = try executeGraphObservation(
        io,
        dir,
        allocator,
        args,
        context,
        bindings,
    );
    defer graph.deinit(allocator);
    return emitObservationResult(
        io,
        allocator,
        args,
        context,
        bindings,
        &graph,
        elapsedNanoseconds(io, execution_start),
        graph.projection_bounded or try seq.relation_graph.projectionMayTruncate(
            allocator,
            &context.definition_plan,
            &context.native_plan,
            args.projection,
        ),
    );
}

fn writeExplanationText(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
) !void {
    try writer.print(
        "{s}@{s}\nprojection: {s}\nsource: {s}\nfields: {d}\nmax_rows: {d}\n",
        .{
            context.definition_plan.id,
            context.definition_plan.closure_digest[0..],
            args.projection,
            explanationSourceName(context, program),
            program.source_field_indices.len,
            program.max_rows,
        },
    );
}

fn explanationSourceName(
    context: *const seq.compiled_plan.PlanSet,
    program: *const seq.execution.Program,
) []const u8 {
    return switch (program.source) {
        .physical => |relation| @tagName(relation),
        .external => |index| context.definition_plan.inputs[index].name,
    };
}

fn writeExplanationJson(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
) !void {
    try writer.writeAll(
        "{\"schema\":\"seq-observation-plan/v1\",\"definition\":{\"id\":",
    );
    try writeString(writer, context.definition_plan.id);
    try writer.writeAll(",\"digest\":");
    try writeString(
        writer,
        &context.definition_plan.closure_digest,
    );
    try writer.writeAll(",\"abi\":\"");
    try writer.writeAll(seq.definition.abi);
    try writer.writeAll("\"},\"projection\":");
    try writeString(writer, args.projection);
    try writer.writeAll(",\"source\":{\"kind\":");
    switch (program.source) {
        .physical => |relation| {
            try writer.writeAll("\"physical\",\"relation\":");
            try writeString(writer, @tagName(relation));
        },
        .external => |index| {
            try writer.writeAll("\"external\",\"input\":");
            try writeString(writer, context.definition_plan.inputs[index].name);
        },
    }
    try writer.writeAll("},\"required_fields\":[");
    try writeExplanationFields(writer, context, program);
    try writer.print(
        "],\"source_width\":{d},\"output_width\":{d}," ++
            "\"max_rows\":{d},\"compile_stats\":",
        .{
            program.source_width,
            program.output_field_indices.len,
            program.max_rows,
        },
    );
    try writeCompileStats(writer, context.stats);
    try writer.writeAll(
        ",\"corpus_read\":false,\"authority_granted\":false}\n",
    );
}

fn writeExplanationFields(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
    program: *const seq.execution.Program,
) !void {
    switch (program.source) {
        .physical => |relation| {
            for (program.source_field_indices, 0..) |field_index, index| {
                if (index != 0) try writer.writeByte(',');
                try writeString(writer, relation.fields()[field_index].name);
            }
        },
        .external => |input_index| {
            const fields = context.definition_plan.inputs[input_index].fields;
            for (program.source_field_indices, 0..) |field_index, index| {
                if (index != 0) try writer.writeByte(',');
                try writeString(writer, fields[field_index].name);
            }
        },
    }
}

fn runDefinitionCheck(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const args = try parseDefinitionArgs(argv);
    var context = loadDefinition(
        io,
        dir,
        allocator,
        environment,
        args.definition_path,
        .{},
    ) catch |err| {
        try emitDefinitionCheckFailure(io, args.format, err);
        return 2;
    };
    defer context.deinit(allocator);
    switch (args.format) {
        .json => {
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            try output.writer.writeAll(
                "{\"schema\":\"seq-definition-check-result/v1\",\"definition\":{\"id\":",
            );
            try writeString(&output.writer, context.definition_plan.id);
            try output.writer.writeAll(",\"digest\":");
            try writeString(
                &output.writer,
                &context.definition_plan.closure_digest,
            );
            try output.writer.writeAll(",\"abi\":\"");
            try output.writer.writeAll(seq.definition.abi);
            try output.writer.writeAll(
                "\"},\"valid\":true,\"errors\":[],\"compile_stats\":",
            );
            try writeCompileStats(&output.writer, context.stats);
            try output.writer.writeAll(
                ",\"passive\":true,\"authority_granted\":false}\n",
            );
            try writeStdout(io, output.written());
        },
        .text => {
            var stdout_writer = std.Io.File.stdout().writer(io, &.{});
            try stdout_writer.interface.print(
                "structurally valid definition {s}@{s}\n",
                .{
                    context.definition_plan.id,
                    context.definition_plan.closure_digest[0..],
                },
            );
        },
    }
    return 0;
}

fn emitDefinitionCheckFailure(io: std.Io, format: Format, err: anyerror) !void {
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    if (format == .text) {
        try stdout_writer.interface.print(
            "structurally invalid definition: {s}\n",
            .{@errorName(err)},
        );
        return;
    }
    try stdout_writer.interface.writeAll(
        "{\"schema\":\"seq-definition-check-result/v1\"," ++
            "\"definition\":null,\"valid\":false,\"errors\":[{\"code\":",
    );
    try writeString(&stdout_writer.interface, @errorName(err));
    try stdout_writer.interface.writeAll(
        "}],\"compile_stats\":null,\"passive\":false," ++
            "\"authority_granted\":false}\n",
    );
}

fn runDefinitionDescribe(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const args = try parseDefinitionArgs(argv);
    var context = try loadDefinition(
        io,
        dir,
        allocator,
        environment,
        args.definition_path,
        .{},
    );
    defer context.deinit(allocator);
    switch (args.format) {
        .json => {
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            try writeDefinitionDescriptionJson(&output.writer, &context);
            try writeStdout(io, output.written());
        },
        .text => {
            var stdout_writer = std.Io.File.stdout().writer(io, &.{});
            try writeDefinitionDescriptionText(
                &stdout_writer.interface,
                &context,
            );
        },
    }
    return 0;
}

fn writeDefinitionDescriptionJson(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
) !void {
    try writer.writeAll(
        "{\"schema\":\"seq-definition-description/v1\",\"definition\":{\"id\":",
    );
    try writeString(writer, context.definition_plan.id);
    try writer.writeAll(",\"digest\":");
    try writeString(writer, &context.definition_plan.closure_digest);
    try writer.writeAll(",\"abi\":\"");
    try writer.writeAll(seq.definition.abi);
    try writer.writeAll("\"},\"operators\":[");
    var first = true;
    for (std.enums.values(seq.definition.Operator)) |operator| {
        if (!context.definition_plan.requires(operator)) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try writeString(writer, operator.id());
    }
    try writer.writeAll("],\"selectors\":[");
    first = true;
    for (std.enums.values(seq.definition.Selector)) |selector| {
        if (!selectorAllowed(&context.definition_plan, selector)) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try writeString(writer, selector.id());
    }
    try writer.writeAll("],\"projections\":[");
    for (context.definition_plan.projections, 0..) |projection, index| {
        if (index != 0) try writer.writeByte(',');
        try writeString(writer, projection.name);
    }
    try writer.writeAll("],\"compile_stats\":");
    try writeCompileStats(writer, context.stats);
    try writer.writeAll(
        ",\"passive\":true,\"authority_granted\":false}\n",
    );
}

fn writeDefinitionDescriptionText(
    writer: *std.Io.Writer,
    context: *const seq.compiled_plan.PlanSet,
) !void {
    try writer.print(
        "{s}\ndigest: {s}\nabi: {s}\n",
        .{
            context.definition_plan.id,
            context.definition_plan.closure_digest[0..],
            seq.definition.abi,
        },
    );
}

fn runObserve(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    var args = try parseObserveArgs(io, allocator, argv);
    defer args.deinit(allocator);
    args.selectors.environment = environment;
    var normalized_paths = try ObservationPaths.init(allocator, io, dir, &args.selectors);
    defer normalized_paths.deinit(allocator);
    args.selectors.excluded_pi_path = try seq.native.excludedPiPathAlloc(
        allocator,
        args.selectors,
        io,
        dir,
    );
    defer if (args.selectors.excluded_pi_path) |path| allocator.free(path);
    var summary_cache = seq.trace_core.antigravity_discovery.SummaryDbCache{
        .allocator = allocator,
    };
    defer summary_cache.deinit(allocator);
    args.selectors.antigravity_summary_cache = &summary_cache;
    if (args.format != .json) return error.UnsupportedObservationRenderer;
    const projection_names = [_][]const u8{args.projection};
    var context = try loadDefinition(
        io,
        dir,
        allocator,
        environment,
        args.definition_path,
        .{ .projection_names = &projection_names },
    );
    defer context.deinit(allocator);
    const projection = findProjection(
        context.definition_plan.projections,
        args.projection,
    ) orelse return error.UnknownObservationProjection;
    args.as_of_ms = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    const json_renderer_bit = @as(u8, 1) <<
        @intCast(@backingInt(seq.definition.Renderer.json));
    if ((projection.renderer_mask & json_renderer_bit) == 0) {
        return error.ObservationRendererNotDeclared;
    }
    var bindings = try bindParameters(
        allocator,
        &context.definition_plan.parameter_declarations,
        args.parameter_specs,
    );
    defer bindings.deinit(allocator);
    if (usesRelationGraph(&context.definition_plan)) {
        return emitValidatedGraphObservation(io, dir, allocator, &args, &context, &bindings);
    }
    return emitLinearObservation(io, dir, allocator, &args, &context, &bindings);
}

fn emitValidatedGraphObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
) !u8 {
    if (args.input_specs.len != 0) {
        return error.ExternalInputNotAcceptedForPhysicalObservation;
    }
    try validateSelectedSelectors(&context.definition_plan, args.selectors);
    try seq.relation_graph.requireBoundParameters(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        bindings,
        args.projection,
    );
    try args.bindRepoMatcher(allocator, io, dir);
    try args.resolveRoots(allocator, io, dir);
    return emitGraphObservation(io, dir, allocator, args, context, bindings);
}

fn emitLinearObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
) !u8 {
    var program = try seq.execution.compile(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        bindings,
        args.projection,
    );
    defer program.deinit(allocator);
    if (program.source == .physical) {
        if (args.input_specs.len != 0) {
            return error.ExternalInputNotAcceptedForPhysicalObservation;
        }
        try validateSelectedSelectors(&context.definition_plan, args.selectors);
        try args.bindRepoMatcher(allocator, io, dir);
        try args.resolveRoots(allocator, io, dir);
    } else try args.selection().validateText();
    return emitObservation(
        io,
        dir,
        allocator,
        args,
        context,
        bindings,
        &program,
    );
}

const ObservationPaths = struct {
    const fields = .{ "path", "root" };
    values: [fields.len]?[]u8 = @splat(null),

    fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        selectors: *seq.native.Options,
    ) !ObservationPaths {
        var paths = ObservationPaths{};
        errdefer paths.deinit(allocator);
        inline for (fields, 0..) |field, index| {
            if (@field(selectors, field)) |raw| {
                paths.values[index] = if (std.mem.eql(u8, field, "path"))
                    try seq.native.explicitPathAlloc(
                        allocator,
                        selectors.environment,
                        raw,
                        io,
                        dir,
                    )
                else
                    try seq.native.absolutePathAlloc(
                        allocator,
                        selectors.environment,
                        raw,
                        io,
                        dir,
                    );
            }
        }
        inline for (fields, 0..) |field, index| @field(selectors, field) = paths.values[index];
        return paths;
    }

    fn deinit(self: *ObservationPaths, allocator: std.mem.Allocator) void {
        for (self.values) |value| if (value) |path| allocator.free(path);
        self.* = undefined;
    }
};

fn emitObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
    program: *const seq.execution.Program,
) !u8 {
    const output_width = program.output_field_indices.len;
    const output_cells = std.math.mul(
        usize,
        program.max_rows,
        output_width,
    ) catch return error.ObservationOutputCellBoundExceeded;
    if (output_cells > max_output_cells) {
        return error.ObservationOutputCellBoundExceeded;
    }
    const output = try allocator.alloc(seq.execution.Value, output_cells);
    defer allocator.free(output);
    const execution_start = monotonicNanoseconds(io);
    var execution = try executeObservation(
        io,
        dir,
        allocator,
        args,
        context,
        program,
        output,
    );
    defer execution.deinit(allocator);
    return emitObservationResult(
        io,
        allocator,
        args,
        context,
        bindings,
        &execution,
        elapsedNanoseconds(io, execution_start),
        programMayTruncate(program),
    );
}

fn emitObservationResult(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
    execution: *const ObservationExecution,
    execution_ns: u64,
    projection_bounded: bool,
) !u8 {
    var limitation_arena = std.heap.ArenaAllocator.init(allocator);
    defer limitation_arena.deinit();
    const limitations = try observationLimitationsAlloc(
        limitation_arena.allocator(),
        execution,
        projection_bounded,
    );
    var execution_stats = definition_core.result.ExecutionStats{
        .execution_ns = execution_ns,
        .physical_passes = 1,
        .files_opened = execution.files_opened,
        .bytes_read = execution.bytes_read,
        .rows_scanned = execution.result.source_row_count,
        .rows_materialized = execution.result.materialized_row_count,
        .output_rows = execution.result.row_count,
    };
    var selection = args.selection();
    if (execution.has_selection_override) {
        selection.root = execution.selection_root_override;
        selection.archive_root = execution.selection_archive_override;
    }
    try selection.validateText();
    const rendered = try renderObservationAlloc(
        allocator,
        .{
            .definition_plan = &context.definition_plan,
            .projection_name = args.projection,
            .parameters_digest = &bindings.values_digest,
            .seq_version = Version,
            .selection = selection,
            .context = .{
                .as_of_ms = args.as_of_ms,
                .ongoing_threshold_secs = ongoing_threshold_secs,
                .source_metadata_digest = &execution.source_metadata_digest,
            },
            .corpus = .{
                .adapter = execution.corpus_adapter,
                .digest = &execution.corpus_digest,
                .files = execution.corpus_files,
                .sessions = execution.corpus_sessions,
                .parser_warning_count = execution.warning_count,
            },
            .rows = execution.result.rows(),
            .compile_stats = context.stats,
            .execution_stats = execution_stats,
            .discovery_files_opened = execution.discovery_files_opened,
            .discovery_bytes_read = execution.discovery_bytes_read,
            .limitations = limitations,
        },
        &execution_stats,
    );
    defer allocator.free(rendered);
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    try stdout_writer.interface.writeAll(rendered);
    try stdout_writer.interface.writeByte('\n');
    return 0;
}

const ObservationExecution = struct {
    result: seq.execution.Result,
    runner: ?seq.execution.Runner = null,
    external_relation: ?seq.external_input.Relation = null,
    corpus_adapter: []const u8,
    corpus_digest: [71]u8,
    corpus_files: usize,
    corpus_sessions: usize,
    files_opened: usize,
    bytes_read: usize,
    discovery_files_opened: usize = 0,
    discovery_bytes_read: usize = 0,
    source_metadata_digest: [71]u8,
    warning_count: usize = 0,
    claude_limitations: ClaudeLimitationCounts = .{},
    antigravity_limitations: AntigravityLimitationCounts = .{},
    graph_arena: ?*std.heap.ArenaAllocator = null,
    graph_result_owned: bool = false,
    projection_bounded: bool = false,
    has_selection_override: bool = false,
    selection_root_override: ?[]const u8 = null,
    selection_archive_override: ?[]const u8 = null,

    fn deinit(self: *ObservationExecution, allocator: std.mem.Allocator) void {
        if (self.runner) |*runner| runner.deinit();
        if (self.external_relation) |*relation| relation.deinit(allocator);
        if (self.graph_arena) |arena| {
            if (self.graph_result_owned) allocator.free(self.result.values);
            arena.deinit();
            allocator.destroy(arena);
        }
        self.* = undefined;
    }
};

const GraphScanRows = struct {
    stage_index: u16,
    relation: seq.physical.Relation,
    field_indices: []const u16,
    values: std.ArrayList(seq.execution.Value) = .empty,
};

// Arguments and allocators are borrowed for one observation; returned values live in arena.
const GraphObservationContext = struct {
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    table_allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    plans: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
    programs: seq.relation_graph.StagePrograms,
    admission: ?*const seq.trace_adapter.Admission = null,
    has_selection_override: bool = false,
    selection_root_override: ?[]const u8 = null,
    selection_archive_override: ?[]const u8 = null,

    fn init(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        args: *const ObserveArgs,
        plans: *const seq.compiled_plan.PlanSet,
        bindings: *const definition_core.parameters.Bindings,
    ) !GraphObservationContext {
        return .{
            .io = io,
            .dir = dir,
            .allocator = allocator,
            .arena = arena,
            .table_allocator = allocator,
            .args = args,
            .plans = plans,
            .bindings = bindings,
            .programs = try .init(arena.allocator(), &plans.definition_plan, &plans.native_plan),
        };
    }

    fn traceOptions(
        self: *const GraphObservationContext,
        max_input_bytes: usize,
    ) seq.trace_adapter.Options {
        var options = self.args.traceOptions(max_input_bytes);
        options.admission = self.admission;
        return options;
    }

    fn execute(
        self: *const GraphObservationContext,
        scans: []seq.relation_graph.ScanInput,
    ) !seq.relation_graph.Result {
        return seq.relation_graph.execute(
            self.table_allocator,
            self.arena.allocator(),
            &self.plans.definition_plan,
            &self.plans.native_plan,
            self.bindings,
            graphRuntimeSelectors(self.args),
            &self.programs,
            self.args.projection,
            scans,
        );
    }

    fn executeTarget(
        self: *const GraphObservationContext,
        table_allocator: std.mem.Allocator,
        retained_allocator: std.mem.Allocator,
        stage: u16,
        scans: []seq.relation_graph.ScanInput,
    ) !seq.relation_graph.TargetResult {
        return seq.relation_graph.executeTarget(
            table_allocator,
            retained_allocator,
            &self.plans.definition_plan,
            &self.plans.native_plan,
            self.bindings,
            graphRuntimeSelectors(self.args),
            &self.programs,
            stage,
            scans,
        );
    }

    fn retainResult(
        self: *const GraphObservationContext,
        result: seq.relation_graph.Result,
        metrics: PhysicalMetrics,
        digest: [71]u8,
    ) !ObservationExecution {
        defer self.table_allocator.free(result.table.values);
        const row_count = try result.table.rowCount();
        const values = try self.arena.allocator().dupe(seq.execution.Value, result.table.values);
        return .{
            .result = .{
                .values = values,
                .width = result.table.width,
                .row_count = row_count,
                .source_row_count = result.source_rows,
                .materialized_row_count = result.materialized_rows,
            },
            .corpus_adapter = metrics.reportedAdapter() orelse source_adapter_version,
            .corpus_digest = digest,
            .corpus_files = metrics.files,
            .corpus_sessions = metrics.sessions,
            .files_opened = metrics.opened,
            .bytes_read = metrics.bytes_read,
            .discovery_files_opened = metrics.discovery_opened,
            .discovery_bytes_read = metrics.discovery_bytes,
            .source_metadata_digest = metrics.source_metadata.digest(),
            .warning_count = metrics.warnings,
            .graph_arena = self.arena,
            .claude_limitations = metrics.claude,
            .antigravity_limitations = metrics.antigravity,
            .has_selection_override = self.has_selection_override,
            .selection_root_override = self.selection_root_override,
            .selection_archive_override = self.selection_archive_override,
        };
    }
};

const MaterializedGraphScans = struct {
    rows: []GraphScanRows,
    relations: std.ArrayList(seq.physical.Relation) = .empty,
    fields: std.ArrayList(seq.trace_adapter.ScanFields) = .empty,

    fn init(
        graph: *const GraphObservationContext,
        stages: []const u16,
    ) !MaterializedGraphScans {
        var result: MaterializedGraphScans = .{
            .rows = try graph.allocator.alloc(GraphScanRows, stages.len),
        };
        for (result.rows) |*rows| rows.* = .{
            .stage_index = 0,
            .relation = .sessions,
            .field_indices = &.{},
        };
        errdefer result.deinit(graph);
        for (stages, result.rows) |stage_index, *rows| {
            const scan = switch (graph.plans.native_plan.stages[stage_index].operation) {
                .scan => |value| value,
                else => return error.ObservationPhysicalScanMissing,
            };
            rows.* = .{
                .stage_index = stage_index,
                .relation = scan.relation,
                .field_indices = scan.field_indices,
            };
            try result.fields.append(graph.allocator, .{
                .relation = scan.relation,
                .fields = scan.field_indices,
            });
            const existing = std.mem.indexOfScalar(
                seq.physical.Relation,
                result.relations.items,
                scan.relation,
            );
            if (existing == null) {
                try result.relations.append(graph.allocator, scan.relation);
            }
        }
        return result;
    }

    fn deinit(self: *MaterializedGraphScans, graph: *const GraphObservationContext) void {
        for (self.rows) |*rows| rows.values.deinit(graph.table_allocator);
        graph.allocator.free(self.rows);
        self.relations.deinit(graph.allocator);
        self.fields.deinit(graph.allocator);
        self.* = undefined;
    }

    fn reserve(
        self: *MaterializedGraphScans,
        graph: *const GraphObservationContext,
        path_count: usize,
    ) !void {
        for (self.rows) |*rows| {
            const capacity_rows = if (rows.relation == .token_events)
                graph.plans.definition_plan.bounds.max_rows
            else
                path_count;
            try rows.values.ensureTotalCapacity(
                graph.table_allocator,
                try std.math.mul(usize, capacity_rows, rows.field_indices.len),
            );
        }
    }

    fn takeInputs(
        self: *MaterializedGraphScans,
        allocator: std.mem.Allocator,
    ) ![]seq.relation_graph.ScanInput {
        const scans = try allocator.alloc(seq.relation_graph.ScanInput, self.rows.len);
        for (self.rows, scans) |*rows, *scan| {
            scan.* = takeGraphScan(rows.stage_index, rows.field_indices.len, &rows.values);
        }
        return scans;
    }
};

fn takeGraphScan(
    stage_index: u16,
    width: usize,
    values: *std.ArrayList(seq.execution.Value),
) seq.relation_graph.ScanInput {
    const scan: seq.relation_graph.ScanInput = .{
        .stage_index = stage_index,
        .table = .{ .values = values.items, .width = width },
        .allocation = values.items.ptr[0..values.capacity],
        .owned = true,
    };
    values.* = .empty;
    return scan;
}

fn freeGraphScans(allocator: std.mem.Allocator, scans: []seq.relation_graph.ScanInput) void {
    for (scans) |*scan| {
        if (scan.owned) allocator.free(scan.allocation orelse scan.table.values);
        scan.owned = false;
    }
}

fn graphDiscoverySelectors(args: *const ObserveArgs) seq.native.Options {
    var selectors = args.selectors;
    selectors.path = null;
    selectors.session_id = null;
    selectors.since_ms = null;
    selectors.until_ms = null;
    return selectors;
}

fn bindGraphSelectionRoot(
    io: std.Io,
    dir: std.Io.Dir,
    args: *const ObserveArgs,
    graph: *GraphObservationContext,
    antigravity_path: ?[]const u8,
) !void {
    if (antigravity_path) |selected_path| {
        const brain_base = seq.native.antigravityBrainBase(selected_path);
        const root = if (brain_base) |base|
            try graph.arena.allocator().dupe(u8, base)
        else
            null;
        var selection = args.selection();
        selection.root = root;
        selection.archive_root = null;
        try selection.validateText();
        graph.has_selection_override = true;
        graph.selection_root_override = root;
        graph.selection_archive_override = null;
        return;
    }
    if (graph.has_selection_override or args.selectors.path == null or
        args.resolved_root != null) return;
    try validateDefaultObservationRootUtf8(graph.arena.allocator(), args, io, dir);
    const root = try resolveObservationRootAlloc(graph.arena.allocator(), args, io, dir);
    const archive = if (observesCodexDefaultRoot(args))
        try seq.native.archiveRootAlloc(graph.arena.allocator(), root)
    else
        null;
    var selection = args.selection();
    selection.root = root;
    selection.archive_root = archive;
    try selection.validateText();
    graph.has_selection_override = true;
    graph.selection_root_override = root;
    graph.selection_archive_override = archive;
}

fn validateFamilyFallback(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: *const ObserveArgs,
    path: []const u8,
    graph: *GraphObservationContext,
) !?seq.trace_adapter.SelectedPrefix {
    if (!observesCodexDefaultRoot(args)) return null;
    var selection = args.selection();
    selection.root = seq.native.antigravityBrainBase(path) orelse return null;
    selection.archive_root = null;
    try selection.validateText();
    bindGraphSelectionRoot(io, dir, args, graph, null) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return null,
        error.ObservationSelectionNotUtf8 => {
            const matched = seq.antigravity_native.probeSelectedPrefixAlloc(
                allocator,
                io,
                dir,
                path,
            ) catch |probe_err| switch (probe_err) {
                error.Canceled, error.OutOfMemory => return probe_err,
                else => return err,
            };
            return matched orelse return err;
        },
        else => return err,
    };
    return null;
}

fn resolveAntigravitySelectedFamily(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: *const ObserveArgs,
    path: []const u8,
    discovery: *seq.native.DiscoveryReads,
    graph: ?*GraphObservationContext,
) !?std.ArrayList([]u8) {
    var prefetched = if (graph) |g|
        try validateFamilyFallback(allocator, io, dir, args, path, g)
    else
        null;
    defer if (prefetched) |*p| p.deinit(allocator);
    const family = try seq.native.antigravityFamilyPathsAllocWithPrefix(
        allocator,
        io,
        dir,
        path,
        discovery,
        if (prefetched) |*p| p else null,
    );
    var paths = family orelse return null;
    errdefer seq.native.freePaths(allocator, &paths);
    if (graph) |g| try bindGraphSelectionRoot(io, dir, args, g, path);
    return paths;
}

fn resolveGraphPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: *const ObserveArgs,
    physical_selection: bool,
    discovery: *seq.native.DiscoveryReads,
    graph: ?*GraphObservationContext,
) !std.ArrayList([]u8) {
    discovery.summary_cache = args.selectors.antigravity_summary_cache;
    discovery.excluded_pi_path = args.selectors.excluded_pi_path;
    if (physical_selection) {
        return resolvePhysicalPaths(allocator, io, dir, args, discovery);
    }
    const allow_agy = args.selectors.root == null and
        (args.selectors.source == null or args.selectors.source == .antigravity);
    const selection = graphSessionSelection(args.selectors, .corpus, false);
    if (args.selectors.path) |path| {
        std.debug.assert(std.fs.path.isAbsolute(path));
        try args.selection().validateText();
        if (!try selection.acceptsPath(io, dir, path)) return .empty;
        if (try seq.native.excludesCurrentOpenCode(io, dir, args.selectors, path)) return .empty;
        if (allow_agy) {
            if (try resolveAntigravitySelectedFamily(
                allocator,
                io,
                dir,
                args,
                path,
                discovery,
                graph,
            )) |paths| return paths;
        }
    }
    if (graph) |g| try bindGraphSelectionRoot(io, dir, args, g, null);
    if (!allow_agy) {
        if (args.selectors.path) |path| {
            try seq.native.verifyCanonicalAntigravityPath(allocator, io, dir, path);
        }
    }
    var corpus_selectors = graphDiscoverySelectors(args);
    corpus_selectors.discovery_reads = discovery;
    var paths = try seq.native.resolveTargetPaths(allocator, io, dir, corpus_selectors, false);
    errdefer seq.native.freePaths(allocator, &paths);
    const selected_path = args.selectors.path orelse return paths;
    for (paths.items) |path| {
        if (std.mem.eql(u8, path, selected_path)) return paths;
    }
    if (args.selectors.root == null) {
        seq.native.freePaths(allocator, &paths);
        paths = .empty;
        const family = try seq.native.claudeFamilyPathsAlloc(
            allocator,
            io,
            dir,
            selected_path,
            discovery,
        );
        if (family) |admitted| return admitted;
    }
    // Native discovery keeps its traversal bounds; this adds at most one file.
    const owned_path = try allocator.dupe(u8, selected_path);
    errdefer allocator.free(owned_path);
    try paths.append(allocator, owned_path);
    return paths;
}

const GraphSelection = enum { corpus, physical };

fn observesAntigravityDefaultRoot(selectors: seq.native.Options) bool {
    return selectors.root == null and selectors.source == .antigravity;
}

fn graphSessionSelection(
    selectors: seq.native.Options,
    selection: GraphSelection,
    sessions_only: bool,
) seq.trace_adapter.SessionSelection {
    var scoped: seq.trace_adapter.SessionSelection = switch (selection) {
        .corpus => .{
            .repo = selectors.repo,
            .repo_matcher = selectors.repo_matcher,
            .roots_only = selectors.roots_only,
        },
        .physical => .{
            .session_id = selectors.session_id,
            .repo = selectors.repo,
            .repo_matcher = selectors.repo_matcher,
            .roots_only = selectors.roots_only,
            .since_ms = selectors.since_ms,
            .until_ms = selectors.until_ms,
            .filter_time = sessions_only,
            .antigravity_only = observesAntigravityDefaultRoot(selectors),
        },
    };
    excludeCurrentSession(&scoped, selectors);
    return scoped;
}

fn excludeCurrentSession(
    selection: *seq.trace_adapter.SessionSelection,
    selectors: seq.native.Options,
) void {
    selection.exclude_current = selectors.exclude_current;
    selection.current_path = selectors.excluded_pi_path;
    selection.current_ids = seq.native.currentSessionIds(selectors.environment);
}

fn materializedSessionRejected(
    selection: GraphSelection,
    sessions_only: bool,
    selectors: seq.native.Options,
    trace: *const seq.trace_adapter.Trace,
) bool {
    if (selection == .physical) {
        if (selectors.session_id) |wanted| {
            if (!trace.matchesSessionId(wanted, observesAntigravityDefaultRoot(selectors))) {
                return true;
            }
        }
        return !(if (sessions_only)
            seq.native.sessionPasses(trace.session, selectors)
        else
            seq.native.sessionMetadataPasses(trace.session, selectors));
    }
    var scope = selectors;
    if (trace.source != .antigravity) scope.repo = null;
    return !seq.native.sessionMetadataPasses(trace.session, scope);
}

fn isDeferredAntigravityRepoReject(
    selected: seq.trace_adapter.SelectedParse,
    selectors: seq.native.Options,
    session: seq.trace_adapter.SessionRecord,
) bool {
    const wanted = selectors.repo orelse return false;
    return selected.deferred_antigravity_repo and
        !seq.trace_adapter.sessionMatchesRepo(session, wanted, selectors.repo_matcher);
}

fn recordRejectedTrace(
    metrics: *PhysicalMetrics,
    selected: seq.trace_adapter.SelectedParse,
    selectors: seq.native.Options,
    parsed: *const seq.trace_adapter.ParsedTrace,
    input_bound: usize,
) !void {
    try metrics.antigravity.addDiscovery(parsed.trace.antigravity_limitations);
    if (isDeferredAntigravityRepoReject(selected, selectors, parsed.trace.session)) {
        noteAntigravityRootCwdUnavailable(&metrics.antigravity, selectors.repo, &parsed.trace);
        try recordDiscoveryBytes(metrics, parsed.metrics.bytes_read);
        metrics.discovery_opened += 1;
    } else {
        try recordCorpusBytes(metrics, parsed.metrics.bytes_read, input_bound);
    }
}

const TranscriptWindow = seq.parallel.TranscriptWindow;

fn discardSelected(allocator: std.mem.Allocator, selected: *seq.trace_adapter.SelectedParse) void {
    if (selected.parsed) |*parsed| parsed.deinit(allocator);
    selected.parsed = null;
}

fn fitsBudget(
    selected: *const seq.trace_adapter.SelectedParse,
    selectors: seq.native.Options,
    remaining: usize,
) bool {
    if (selected.parsed) |*parsed| {
        if (isDeferredAntigravityRepoReject(selected.*, selectors, parsed.trace.session)) {
            return true;
        }
    }
    return !slotExceedsBudget(selected.*, remaining);
}

const MaterializedGraphStep = struct {
    pub const window_max = TranscriptWindow.max;
    pub const Result = seq.trace_adapter.SelectedParse;

    graph: *const GraphObservationContext,
    rows: *MaterializedGraphScans,
    interner: *seq.trace_adapter.ValueInterner,
    paths: []const []const u8,
    metrics: *PhysicalMetrics,
    digest_set: *CorpusSetHasher,
    selection: GraphSelection,

    fn inputBound(self: *const MaterializedGraphStep) usize {
        return self.graph.plans.definition_plan.bounds.max_input_bytes;
    }

    fn remaining(self: *const MaterializedGraphStep) usize {
        return self.inputBound() -| self.metrics.corpus_bytes;
    }

    fn sessionsOnly(self: *const MaterializedGraphStep) bool {
        const relations = self.rows.relations.items;
        return relations.len == 1 and relations[0] == .sessions;
    }

    pub fn window(
        self: *MaterializedGraphStep,
        first: usize,
        offered: usize,
        allowance: usize,
    ) !seq.parallel.Window {
        const paths = self.paths[first..][0..offered];
        const budget = self.remaining();
        return TranscriptWindow.plan(self.graph.io, self.graph.dir, paths, budget, allowance);
    }

    pub fn speculate(
        self: *const MaterializedGraphStep,
        allocator: std.mem.Allocator,
        index: usize,
        limit: usize,
    ) !Result {
        return self.parse(allocator, index, limit);
    }

    pub fn discard(allocator: std.mem.Allocator, selected: *Result) void {
        discardSelected(allocator, selected);
    }

    pub fn adopt(
        self: *MaterializedGraphStep,
        index: usize,
        selected: *Result,
    ) !seq.parallel.Adoption {
        if (!fitsBudget(selected, self.graph.args.selectors, self.remaining())) return .replay;
        try self.fold(index, selected);
        return .next;
    }

    pub fn direct(self: *MaterializedGraphStep, index: usize) !seq.parallel.Feed {
        const graph = self.graph;
        const path = self.paths[index];
        if (seq.opencode_adapter.recognizes(path)) {
            const selectors = graph.args.selectors;
            if (try seq.native.excludesCurrentOpenCode(graph.io, graph.dir, selectors, path)) {
                return .next;
            }
            return error.GraphObservationOpenCodeUnsupported;
        }
        var selected = try self.parse(graph.allocator, index, self.remaining());
        defer discardSelected(graph.allocator, &selected);
        try self.fold(index, &selected);
        return .next;
    }

    fn parse(
        self: *const MaterializedGraphStep,
        allocator: std.mem.Allocator,
        index: usize,
        limit: usize,
    ) !Result {
        const graph = self.graph;
        const selectors = graph.args.selectors;
        var options = graph.traceOptions(limit);
        options.scan_fields = self.rows.fields.items;
        if (selectors.repo != null) options.repo_probe_max_input_bytes = self.inputBound();
        return seq.trace_adapter.parseRelationsFileSelected(
            graph.io,
            graph.dir,
            allocator,
            self.rows.relations.items,
            self.paths[index],
            options,
            graphSessionSelection(selectors, self.selection, self.sessionsOnly()),
        );
    }

    fn fold(self: *MaterializedGraphStep, index: usize, selected: *const Result) !void {
        const selectors = self.graph.args.selectors;
        try foldMaterializedGraphTrace(
            self.graph,
            self.rows,
            self.interner,
            self.paths[index],
            selected.*,
            self.metrics,
            self.digest_set,
            self.selection,
            self.sessionsOnly(),
            switch (self.selection) {
                .corpus => .{},
                .physical => .{ .since_ms = selectors.since_ms, .until_ms = selectors.until_ms },
            },
        );
    }
};

fn readMaterializedGraph(
    graph: *const GraphObservationContext,
    rows: *MaterializedGraphScans,
    paths: []const []const u8,
    metrics: *PhysicalMetrics,
    digest_set: *CorpusSetHasher,
    selection: GraphSelection,
) !void {
    var interner = seq.trace_adapter.ValueInterner{};
    defer interner.deinit(graph.table_allocator);
    var step = MaterializedGraphStep{
        .graph = graph,
        .rows = rows,
        .interner = &interner,
        .paths = paths,
        .metrics = metrics,
        .digest_set = digest_set,
        .selection = selection,
    };
    try seq.parallel.ordered(graph.io, graph.allocator, paths.len, .exhaustive, &step);
}

fn slotExceedsBudget(
    selected: seq.trace_adapter.SelectedParse,
    remaining_budget: usize,
) bool {
    if (selected.min_decoded_limit > remaining_budget) return true;
    const parsed = selected.parsed orelse return selected.discovery_bytes_read > remaining_budget;
    if (parsed.metrics.bytes_read > remaining_budget) return true;
    parsed.checkAncestorBudget(remaining_budget) catch return true;
    return false;
}

fn foldMaterializedGraphTrace(
    graph: *const GraphObservationContext,
    rows: *MaterializedGraphScans,
    interner: *seq.trace_adapter.ValueInterner,
    path: []const u8,
    selected: seq.trace_adapter.SelectedParse,
    metrics: *PhysicalMetrics,
    digest_set: *CorpusSetHasher,
    selection: GraphSelection,
    sessions_only: bool,
    row_selection: seq.trace_adapter.RowSelection,
) !void {
    const selectors = graph.args.selectors;
    const input_bound = graph.plans.definition_plan.bounds.max_input_bytes;
    try recordTraceRead(metrics, selected);
    const parsed = if (selected.parsed) |*value| value else return;
    if (materializedSessionRejected(selection, sessions_only, selectors, &parsed.trace)) {
        try recordRejectedTrace(metrics, selected, selectors, parsed, input_bound);
        return;
    }
    try metrics.admitTrace(&parsed.trace);
    try recordCorpusBytes(metrics, parsed.metrics.bytes_read, input_bound);
    try admitTraceSession(metrics, parsed);
    digest_set.add(path, &parsed.corpus_digest);
    for (rows.rows) |*scan| {
        _ = try seq.trace_adapter.appendRelationRowsAlloc(
            graph.table_allocator,
            graph.arena.allocator(),
            interner,
            &scan.values,
            &parsed.trace,
            scan.relation,
            scan.field_indices,
            row_selection,
        );
    }
}

fn executeGraphObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
) !ObservationExecution {
    if (args.input_specs.len != 0) {
        return error.ExternalInputNotAcceptedForPhysicalObservation;
    }
    try validateSelectedSelectors(&context.definition_plan, args.selectors);
    try seq.relation_graph.requireBoundParameters(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        bindings,
        args.projection,
    );
    if (try seq.relation_graph.streamingLineagePlan(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    )) |schedule| {
        return executeStreamingGraphObservation(
            io,
            dir,
            allocator,
            args,
            context,
            bindings,
            schedule,
        );
    }
    if (try seq.relation_graph.boundedNativePrefix(
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    )) |stage| {
        return executeNativePrefixObservation(io, dir, allocator, args, context, bindings, stage);
    }
    if ((args.selectors.path != null or args.selectors.session_id != null) and
        try seq.relation_graph.reachesLineageJoin(
            allocator,
            &context.definition_plan,
            &context.native_plan,
            args.projection,
        ))
    {
        return error.ObservationStreamingLineageShapeUnsupported;
    }
    return executeMaterializedGraphObservation(io, dir, allocator, args, context, bindings);
}

fn executeMaterializedGraphObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
) !ObservationExecution {
    const scan_stages = try seq.relation_graph.requiredScanStages(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    );
    defer allocator.free(scan_stages);
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = .init(allocator);
    errdefer arena.deinit();
    var graph: GraphObservationContext =
        try .init(io, dir, allocator, arena, args, context, bindings);
    var rows = try MaterializedGraphScans.init(&graph, scan_stages);
    defer rows.deinit(&graph);
    const physical_selection = try seq.relation_graph.selectsPhysically(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        args.projection,
    );
    var family = seq.native.DiscoveryReads{};
    var paths = try resolveGraphPaths(
        allocator,
        io,
        dir,
        args,
        physical_selection,
        &family,
        &graph,
    );
    defer seq.native.freePaths(allocator, &paths);
    try rows.reserve(&graph, paths.items.len);
    var metrics = PhysicalMetrics{
        .allow_mixed_adapters = args.selectors.sources.isMulti(),
    };
    var digest_set = CorpusSetHasher{};
    try recordFamilyDiscovery(&metrics, &digest_set, family);
    const selection: GraphSelection = if (physical_selection) .physical else .corpus;
    var admission = try seq.native.physicalAdmission(
        allocator,
        paths.items,
        physical_selection and args.selectors.path != null,
    );
    defer admission.deinit(allocator);
    try seq.native.applyAdmissionExclusions(allocator, io, dir, &admission, args.selectors);
    graph.admission = &admission;
    try readMaterializedGraph(&graph, &rows, paths.items, &metrics, &digest_set, selection);
    try metrics.recordSummaryReads(args);
    if (physical_selection and args.selectors.session_id != null) {
        if (metrics.sessions == 0) return error.SessionNotFound;
        if (metrics.sessions != 1) return error.AmbiguousSessionTarget;
    }
    const scans = try rows.takeInputs(allocator);
    defer allocator.free(scans);
    defer freeGraphScans(graph.table_allocator, scans);
    return graph.retainResult(try graph.execute(scans), metrics, digest_set.digest());
}

fn executeNativePrefixObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
    stage: u16,
) !ObservationExecution {
    var program = try seq.execution.compileTarget(
        allocator,
        &context.definition_plan,
        &context.native_plan,
        bindings,
        stage,
        graphRuntimeSelectors(args),
    );
    defer program.deinit(allocator);
    const count = program.operations[program.operations.len - 1].top_k.count;
    const cells = try std.math.mul(usize, count, program.output_field_indices.len);
    if (cells > max_output_cells) return error.ObservationOutputCellBoundExceeded;
    const output = try allocator.alloc(seq.execution.Value, cells);
    defer allocator.free(output);
    var prefix = try executeObservation(io, dir, allocator, args, context, &program, output);
    defer prefix.deinit(allocator);
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = .init(allocator);
    errdefer arena.deinit();
    const graph: GraphObservationContext =
        try .init(io, dir, allocator, arena, args, context, bindings);
    const retained = try retainPrefixRows(arena.allocator(), prefix.result.rows().values);
    var scans = [_]seq.relation_graph.ScanInput{.{
        .stage_index = stage,
        .table = .{ .values = retained, .width = prefix.result.width },
    }};
    const result = try graph.execute(&scans);
    defer graph.table_allocator.free(result.table.values);
    var execution = prefix;
    execution.runner = null;
    execution.graph_arena = arena;
    execution.projection_bounded = true;
    execution.result = .{
        .values = try arena.allocator().dupe(seq.execution.Value, result.table.values),
        .width = result.table.width,
        .row_count = try result.table.rowCount(),
        .source_row_count = prefix.result.source_row_count,
        .materialized_row_count = try std.math.add(
            usize,
            prefix.result.materialized_row_count,
            result.materialized_rows - prefix.result.row_count,
        ),
    };
    return execution;
}

fn retainPrefixRows(
    allocator: std.mem.Allocator,
    values: []const seq.execution.Value,
) ![]seq.execution.Value {
    const result = try allocator.alloc(seq.execution.Value, values.len);
    for (values, result) |value, *retained| {
        retained.* = switch (value) {
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            .json => |text| .{ .json = try allocator.dupe(u8, text) },
            else => value,
        };
    }
    return result;
}

const DiscoveredSession = struct {
    path_index: usize,
    identity: seq.trace_adapter.SessionIdentity,
    excluded: bool = false,

    fn excludedByScope(
        self: *const DiscoveredSession,
        path: []const u8,
        selectors: seq.native.Options,
    ) bool {
        const id = self.identity;
        if (selectors.roots_only and (id.is_external_worker or
            id.parent_session_id != null or id.control_parent_session_id != null)) return true;
        return selectors.exclude_current and
            seq.native.matchesCurrentSession(path, id.session_id, selectors);
    }

    fn included(self: *const DiscoveredSession) bool {
        return !self.excluded and self.identity.repo_matches;
    }
};

const StreamingPartitioner = struct {
    graph: *const GraphObservationContext,
    schedule: seq.relation_graph.StreamingLineagePlan,

    fn partitionScan(self: *const StreamingPartitioner) seq.plan.Scan {
        return self.graph.plans.native_plan.stages[self.schedule.scan_stage].operation.scan;
    }

    /// Runs the stages that need only this transcript. Touches no shared state.
    fn run(
        self: *const StreamingPartitioner,
        allocator: std.mem.Allocator,
        trace: *const seq.trace_core.CanonicalSessionTrace,
    ) !StreamingPartition {
        const graph = self.graph;
        const scan = self.partitionScan();
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var interner: seq.trace_adapter.ValueInterner = .{};
        defer interner.deinit(allocator);
        var values: std.ArrayList(seq.execution.Value) = .empty;
        defer values.deinit(allocator);
        _ = try seq.trace_adapter.appendRelationRowsAlloc(
            allocator,
            arena.allocator(),
            &interner,
            &values,
            trace,
            scan.relation,
            scan.field_indices,
            .{},
        );
        var seeds = [_]seq.relation_graph.ScanInput{
            takeGraphScan(self.schedule.scan_stage, scan.field_indices.len, &values),
        };
        defer freeGraphScans(allocator, &seeds);
        const result = try graph.executeTarget(
            allocator,
            arena.allocator(),
            self.schedule.local_stage,
            &seeds,
        );
        return .{ .allocator = allocator, .arena = arena, .result = result };
    }
};

const StreamingPartition = struct {
    allocator: std.mem.Allocator,
    /// Owns the text of the rows.
    arena: std.heap.ArenaAllocator,
    result: seq.relation_graph.TargetResult,

    fn deinit(self: *StreamingPartition) void {
        self.allocator.free(self.result.table.values);
        self.arena.deinit();
        self.* = undefined;
    }
};

const StreamedTranscript = struct {
    selected: seq.trace_adapter.SelectedParse,
    partition: ?StreamingPartition = null,

    fn deinit(self: *StreamedTranscript, allocator: std.mem.Allocator) void {
        if (self.partition) |*partition| partition.deinit();
        self.partition = null;
        discardSelected(allocator, &self.selected);
    }
};

const StreamingParseTask = struct {
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    relation: seq.physical.Relation,
    options: seq.trace_adapter.Options,
    reserved_bytes: usize,
    compressed: bool = false,
    session_seed_row: ?usize = null,
    path_index: usize = 0,
    session: ?[]const u8 = null,
    rank: usize = 0,
    repo: ?[]const u8,
    roots_only: bool = false,
    /// Lets the worker that parses the transcript also run its partition of the graph.
    partitioner: ?StreamingPartitioner = null,

    fn parse(
        self: *const StreamingParseTask,
        allocator: std.mem.Allocator,
        limit: usize,
    ) !seq.trace_adapter.SelectedParse {
        var options = self.options;
        options.max_input_bytes = limit;
        var fields: [1]seq.trace_adapter.ScanFields = undefined;
        if (self.partitioner) |partitioner| {
            const scan = partitioner.partitionScan();
            if (scan.relation == .source_events) {
                fields[0] = .{ .relation = scan.relation, .fields = scan.field_indices };
                options.scan_fields = &fields;
            }
        }
        return seq.trace_adapter.parseRelationsFileSelected(
            self.io,
            self.dir,
            allocator,
            &.{self.relation},
            self.path,
            options,
            .{ .repo = self.repo, .repo_matcher = options.repo_matcher },
        );
    }

    fn validateReopened(
        self: *const StreamingParseTask,
        identity: *const seq.trace_adapter.SessionIdentity,
        result: *seq.trace_adapter.SelectedParse,
    ) !*seq.trace_adapter.ParsedTrace {
        const parsed = if (result.parsed) |*value| value else return error.ObservationSourceChanged;
        try identity.validateReopened(&parsed.trace);
        if (self.roots_only and parsed.trace.session.is_external_worker) {
            return error.ObservationSourceChanged;
        }
        if (parsed.trace.source != .antigravity) return parsed;
        if (self.repo) |repo| {
            if (!seq.trace_adapter.sessionMatchesRepo(
                parsed.trace.session,
                repo,
                self.options.repo_matcher,
            )) {
                return error.ObservationSourceChanged;
            }
        }
        return parsed;
    }
};

const DiscoveryStep = struct {
    pub const window_max: usize = 512;
    pub const Result = struct {
        identity: ?seq.trace_adapter.SessionIdentity,
        ancestor_opened: usize,
    };

    io: std.Io,
    dir: std.Io.Dir,
    paths: []const []const u8,
    options: seq.trace_adapter.Options,
    args: *const ObserveArgs,
    result: *DiscoveredSessions,

    pub fn window(
        _: *DiscoveryStep,
        _: usize,
        offered: usize,
        _: usize,
    ) !seq.parallel.Window {
        return .{ .items = offered };
    }

    pub fn speculate(
        self: *const DiscoveryStep,
        allocator: std.mem.Allocator,
        index: usize,
        _: usize,
    ) !Result {
        var found = Result{ .identity = null, .ancestor_opened = 0 };
        var options = self.options;
        options.antigravity_ancestor_opened = &found.ancestor_opened;
        found.identity = try seq.trace_adapter.discoverSessionIdentity(
            self.io,
            self.dir,
            allocator,
            self.paths[index],
            options,
            self.args.selectors.repo,
        );
        return found;
    }

    pub fn discard(allocator: std.mem.Allocator, found: *Result) void {
        if (found.identity) |*identity| identity.deinit(allocator);
    }

    pub fn adopt(self: *DiscoveryStep, index: usize, found: *Result) !seq.parallel.Adoption {
        const result = self.result;
        const item = &result.items[index];
        item.* = .{ .path_index = index, .identity = found.identity.? };
        found.identity = null;
        result.initialized_count += 1;
        result.extra_opened = std.math.add(
            usize,
            result.extra_opened,
            found.ancestor_opened,
        ) catch return error.ObservationMetricOverflow;
        result.identity_bytes = try std.math.add(
            usize,
            result.identity_bytes,
            item.identity.bytes_read,
        );
        item.excluded = item.excludedByScope(self.paths[index], self.args.selectors);
        if (!item.excluded) try indexDiscoveredSession(&result.indices, item.*, index);
        return .next;
    }

    pub fn direct(self: *DiscoveryStep, index: usize) !seq.parallel.Feed {
        const allocator = self.result.identity_allocator;
        var found = try self.speculate(allocator, index, std.math.maxInt(usize));
        defer discard(allocator, &found);
        std.debug.assert(try self.adopt(index, &found) == .next);
        return .next;
    }
};

const streaming_retained_byte_bound: usize = 1536 * 1024 * 1024;

const DiscoveredSessions = struct {
    items: []DiscoveredSession,
    identity_allocator: std.mem.Allocator,
    admission: seq.trace_adapter.Admission = .{},
    initialized_count: usize = 0,
    indices: std.StringHashMap(usize),
    identity_bytes: usize = 0,
    extra_opened: usize = 0,
    antigravity_root_cwd_unavailable: usize = 0,

    fn init(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        paths: *std.ArrayList([]u8),
        args: *const ObserveArgs,
    ) !DiscoveredSessions {
        if (args.selectors.exclude_current) {
            const selection = graphSessionSelection(args.selectors, .corpus, false);
            var retained: usize = 0;
            for (paths.items, 0..) |path, index| {
                if (!try selection.acceptsPath(io, dir, path)) continue;
                if (try seq.native.excludesCurrentOpenCode(io, dir, args.selectors, path)) continue;
                if (retained != index) {
                    std.mem.swap([]u8, &paths.items[retained], &paths.items[index]);
                }
                retained += 1;
            }
            for (paths.items[retained..]) |path| allocator.free(path);
            paths.items.len = retained;
        }
        var options = args.freshnessOptions();
        options.bind_antigravity_seed = args.selectors.path != null or
            args.selectors.session_id != null;
        var result: DiscoveredSessions = .{
            .items = try allocator.alloc(DiscoveredSession, paths.items.len),
            .identity_allocator = seq.parallel.workerAllocator(allocator),
            .indices = .init(allocator),
        };
        errdefer result.deinit(allocator);
        result.admission = try seq.trace_adapter.Admission.initAlloc(allocator, paths.items);
        options.admission = &result.admission;
        var step = DiscoveryStep{
            .io = io,
            .dir = dir,
            .paths = paths.items,
            .options = options,
            .args = args,
            .result = &result,
        };
        try seq.parallel.ordered(io, allocator, step.paths.len, .exhaustive, &step);
        return result;
    }

    fn resolveUnknownRepoMatches(
        self: *DiscoveredSessions,
        graph: *const GraphObservationContext,
        paths: []const []const u8,
    ) !void {
        const repo = graph.args.selectors.repo orelse return;
        const bound = graph.plans.definition_plan.bounds.max_input_bytes;
        for (self.items) |*item| {
            if (item.identity.source != .antigravity) continue;
            if (!item.included() or item.identity.cwd_known) continue;
            var options = graph.traceOptions(bound);
            options.antigravity_ancestor_opened = &self.extra_opened;
            if (item.identity.claude_discovery) |*facts| options.claude_discovery = facts;
            if (item.identity.antigravity_discovery) |*facts| options.antigravity_discovery = facts;
            const resolved = try seq.trace_adapter.resolveSessionRepoMatch(
                graph.io,
                graph.dir,
                graph.allocator,
                paths[item.path_index],
                options,
                repo,
                &item.identity,
            );
            item.identity.repo_matches = resolved.repo_matches;
            item.identity.antigravity_seed_digest = resolved.antigravity_seed_digest;
            item.identity.cwd_known = true;
            if (resolved.source == .antigravity and
                !resolved.is_external_worker and
                resolved.cwd_missing)
            {
                self.antigravity_root_cwd_unavailable += 1;
            }
            self.extra_opened += 1;
            self.identity_bytes = try std.math.add(
                usize,
                self.identity_bytes,
                resolved.bytes_read,
            );
        }
    }

    fn deinit(self: *DiscoveredSessions, allocator: std.mem.Allocator) void {
        self.admission.deinit(allocator);
        self.indices.deinit();
        for (self.items[0..self.initialized_count]) |*item| {
            item.identity.deinit(self.identity_allocator);
        }
        allocator.free(self.items);
        self.* = undefined;
    }
};

fn buildSessionSeed(
    graph: *const GraphObservationContext,
    schedule: seq.relation_graph.StreamingLineagePlan,
    discovered: *const DiscoveredSessions,
    paths: []const []const u8,
) !seq.relation_graph.ScanInput {
    const stage = schedule.seed_stage;
    const scan = graph.plans.native_plan.stages[stage].operation.scan;
    var values: std.ArrayList(seq.execution.Value) = .empty;
    defer values.deinit(graph.table_allocator);
    try values.ensureTotalCapacity(
        graph.table_allocator,
        try std.math.mul(usize, discovered.items.len, scan.field_indices.len),
    );
    for (discovered.items) |item| {
        if (!item.included()) continue;
        try appendDiscoveredSession(
            graph.table_allocator,
            graph.arena.allocator(),
            &values,
            scan.field_indices,
            paths[item.path_index],
            item.identity,
        );
    }
    return takeGraphScan(stage, scan.field_indices.len, &values);
}

fn copyGraphScan(
    allocator: std.mem.Allocator,
    source: seq.relation_graph.ScanInput,
) !seq.relation_graph.ScanInput {
    const values = try allocator.dupe(seq.execution.Value, source.table.values);
    return .{
        .stage_index = source.stage_index,
        .table = .{ .values = values, .width = source.table.width },
        .allocation = values,
        .owned = true,
    };
}

fn createStreamingParseTasks(
    graph: *const GraphObservationContext,
    schedule: seq.relation_graph.StreamingLineagePlan,
    discovered: *const DiscoveredSessions,
    paths: []const []const u8,
    reducer: *seq.relation_graph.StreamingLineageReducer,
) ![]StreamingParseTask {
    var tasks: std.ArrayList(StreamingParseTask) = .empty;
    defer tasks.deinit(graph.allocator);
    const selected = try sessionSelectionClosure(
        graph.allocator,
        discovered.items,
        &discovered.indices,
        graph.args.selectors.session_id,
        graph.args.selectors.path,
        paths,
        observesAntigravityDefaultRoot(graph.args.selectors),
    );
    defer graph.allocator.free(selected);
    const ranks = try partitionRanks(graph.allocator, schedule.partition_order, discovered);
    defer graph.allocator.free(ranks);
    var reserved_bytes: usize = 0;
    var seed_row: usize = 0;
    for (discovered.items, 0..) |item, index| {
        if (!item.included()) continue;
        const row = seed_row;
        seed_row += 1;
        if (!selected[index]) continue;
        const path = paths[item.path_index];
        if (seq.opencode_adapter.recognizes(path)) {
            return error.GraphObservationOpenCodeUnsupported;
        }
        const compressed = seq.trace_adapter.SessionInput.isCompressed(path);
        if (!compressed) try reserveInputBytes(
            &reserved_bytes,
            item.identity.file_size,
            graph.plans.definition_plan.bounds.max_input_bytes,
        );
        try tasks.append(graph.allocator, .{
            .io = graph.io,
            .dir = graph.dir,
            .path = path,
            .relation = graph.plans.native_plan.stages[schedule.scan_stage].operation.scan.relation,
            .options = graph.traceOptions(if (compressed)
                graph.plans.definition_plan.bounds.max_input_bytes
            else
                item.identity.file_size),
            .reserved_bytes = if (compressed) 0 else item.identity.file_size,
            .compressed = compressed,
            .session_seed_row = row,
            .path_index = item.path_index,
            .session = item.identity.session_id,
            .rank = ranks[item.path_index],
            .repo = graph.args.selectors.repo,
            .roots_only = graph.args.selectors.roots_only,
            .partitioner = .{ .graph = graph, .schedule = schedule },
        });
        const discovery = &discovered.items[index].identity.claude_discovery;
        if (discovery.*) |*facts| tasks.items[tasks.items.len - 1].options.claude_discovery = facts;
        const agy_disc = &discovered.items[index].identity.antigravity_discovery;
        if (agy_disc.*) |*facts| {
            tasks.items[tasks.items.len - 1].options.antigravity_discovery = facts;
        }
    }
    const bound = graph.plans.definition_plan.bounds.max_input_bytes;
    shareSpareBudget(tasks.items, bound, reserved_bytes);
    return scheduleParseTasks(graph.allocator, reducer, tasks.items);
}

fn scheduleParseTasks(
    allocator: std.mem.Allocator,
    reducer: *seq.relation_graph.StreamingLineageReducer,
    tasks: []const StreamingParseTask,
) ![]StreamingParseTask {
    const sessions = try allocator.alloc(?[]const u8, tasks.len);
    defer allocator.free(sessions);
    for (sessions, tasks) |*session, task| session.* = task.session;
    const order = try reducer.scheduleSessions(allocator, sessions);
    defer allocator.free(order);
    const scheduled = try allocator.alloc(StreamingParseTask, tasks.len);
    for (scheduled, order) |*slot, index| slot.* = tasks[index];
    return scheduled;
}

fn shareSpareBudget(tasks: []StreamingParseTask, bound: usize, reserved_bytes: usize) void {
    const spare_bytes = bound - reserved_bytes;
    for (tasks) |*task| {
        if (!task.compressed) task.options.max_input_bytes = task.reserved_bytes + spare_bytes;
    }
}

const StreamingReservations = struct {
    bound: usize = 0,
    unconsumed: usize = 0,

    fn init(bound: usize, tasks: []const StreamingParseTask) StreamingReservations {
        var unconsumed: usize = 0;
        for (tasks) |task| unconsumed += task.reserved_bytes;
        std.debug.assert(unconsumed <= bound);
        return .{ .bound = bound, .unconsumed = unconsumed };
    }

    fn readLimit(
        self: *const StreamingReservations,
        metrics: *const PhysicalMetrics,
        reserved_bytes: usize,
    ) usize {
        std.debug.assert(reserved_bytes <= self.unconsumed);
        std.debug.assert(metrics.corpus_bytes <= self.bound - self.unconsumed);
        return self.bound - metrics.corpus_bytes - (self.unconsumed - reserved_bytes);
    }

    fn admit(
        self: *StreamingReservations,
        metrics: *PhysicalMetrics,
        reserved_bytes: usize,
        actual_bytes: usize,
    ) !void {
        std.debug.assert(reserved_bytes <= self.unconsumed);
        self.unconsumed -= reserved_bytes;
        try recordCorpusBytes(metrics, actual_bytes, self.bound - self.unconsumed);
    }
};

const StreamingGraphState = struct {
    graph: *const GraphObservationContext,
    schedule: seq.relation_graph.StreamingLineagePlan,
    metrics: PhysicalMetrics = .{},
    digest_set: CorpusSetHasher = .{},
    interner: seq.trace_adapter.ValueInterner = .{},
    reservations: StreamingReservations = .{},
    source_rows: usize = 0,
    materialized_rows: usize,
    session_seed: ?*seq.relation_graph.ScanInput = null,
    seed_columns: SeedColumns = .{},

    corpus_entries: std.ArrayList(CorpusEntry) = .empty,
    discovered: []const DiscoveredSession = &.{},
    paths: []const []const u8 = &.{},

    const CorpusEntry = struct {
        path_index: usize,
        digest: [71]u8,
        source_mtime_ns: i128,
        sidecars: SidecarMtimes = .{},
    };

    fn patchSeed(
        self: *StreamingGraphState,
        task: *const StreamingParseTask,
        session: *const seq.trace_adapter.SessionRecord,
    ) !void {
        const columns = self.seed_columns;
        if (columns.usage == null and columns.lineage == null) return;
        const seed = self.session_seed orelse return error.ObservationPhysicalParseMissing;
        const row = task.session_seed_row orelse return error.ObservationPhysicalParseMissing;
        const values = seed.table.values[row * seed.table.width ..][0..seed.table.width];
        if (columns.usage) |column| {
            values[column] = if (session.source_format == .pi_session_jsonl)
                .null
            else
                .{ .integer = session.token_usage_observation_count };
        }
        if (columns.lineage) |column| values[column] = .{ .boolean = session.lineage_conflict };
    }

    fn deinit(self: *StreamingGraphState) void {
        self.interner.deinit(self.graph.table_allocator);
        self.corpus_entries.deinit(self.graph.allocator);
    }

    fn recordDiscovery(
        self: *StreamingGraphState,
        discovered: *const DiscoveredSessions,
        paths: []const []const u8,
    ) !void {
        self.metrics.opened = discovered.items.len + discovered.extra_opened;
        self.metrics.discovery_opened = discovered.items.len + discovered.extra_opened;
        self.metrics.antigravity.root_cwd_unavailable = std.math.add(
            usize,
            self.metrics.antigravity.root_cwd_unavailable,
            discovered.antigravity_root_cwd_unavailable,
        ) catch return error.ObservationMetricOverflow;
        try recordDiscoveryBytes(&self.metrics, discovered.identity_bytes);
        for (discovered.items) |item| {
            if (item.included()) continue;
            try self.metrics.antigravity.addDiscovery(item.identity.antigravity_limitations);
        }
        self.discovered = discovered.items;
        self.paths = paths;
    }

    fn bindSessions(self: *StreamingGraphState) !void {
        const parsed = self.corpus_entries.items;
        var index: usize = 0;
        for (self.discovered) |*item| {
            if (!item.included()) continue;
            const path = self.paths[item.path_index];
            if (index < parsed.len and parsed[index].path_index == item.path_index) {
                const entry = &parsed[index];
                self.digest_set.add(path, &entry.digest);
                self.metrics.source_metadata.add(path, entry.source_mtime_ns, entry.sidecars);
                index += 1;
            } else {
                try self.bindUnreadSeed(path, &item.identity);
            }
        }
        std.debug.assert(index == parsed.len);
    }

    fn bindUnreadSeed(
        self: *StreamingGraphState,
        path: []const u8,
        identity: *const seq.trace_adapter.SessionIdentity,
    ) !void {
        if (seq.trace_adapter.adapterIdForSource(identity.source)) |vote| {
            try self.metrics.admitVote(vote, identity.source_unparsed);
        }
        try self.metrics.claude.add(.{
            .worker_parent_unread = identity.claude_limitations.worker_parent_unread,
            .worker_parent_missing = identity.claude_limitations.worker_parent_missing,
        });
        try self.metrics.antigravity.add(identity.antigravity_limitations);
        var sidecars = SidecarMtimes{ .claude = identity.sidecar_mtime_ns };
        if (identity.antigravity_discovery) |*facts| {
            const digest = identity.antigravity_seed_digest orelse
                return error.ObservationPhysicalParseMissing;
            self.digest_set.add(path, &digest);
            sidecars.agy_subagent_state = @backingInt(facts.subagent_state);
            sidecars.agy_subagent = facts.subagent_mtime_ns;
            sidecars.agy_annotation_state = @backingInt(facts.annotation_state);
            sidecars.agy_annotation = facts.annotation_mtime_ns;
            sidecars.agy_ancestry_mtime = facts.ancestry_mtime_digest;
            sidecars.agy_artifacts = identity.antigravity_artifacts_digest;
        }
        self.metrics.source_metadata.add(path, identity.source_mtime_ns, sidecars);
    }

    fn consume(
        self: *StreamingGraphState,
        task: *const StreamingParseTask,
        streamed: *StreamedTranscript,
        reducer: *seq.relation_graph.StreamingLineageReducer,
    ) !void {
        const selected = &streamed.selected;
        const identity = &self.discovered[task.path_index].identity;
        const parsed = try task.validateReopened(identity, selected);
        try recordTraceRead(&self.metrics, selected.*);
        self.metrics.discovery_bytes -= selected.cached_discovery_bytes;
        self.metrics.bytes_read -= selected.cached_discovery_bytes;
        const available = self.reservations.readLimit(&self.metrics, task.reserved_bytes);
        try parsed.checkAncestorBudget(available);
        try self.reservations.admit(&self.metrics, task.reserved_bytes, parsed.metrics.bytes_read);
        try self.metrics.admitTrace(&parsed.trace);
        try countTraceSession(&self.metrics, parsed);
        try self.patchSeed(task, &parsed.trace.session);
        try self.corpus_entries.append(self.graph.allocator, .{
            .path_index = task.path_index,
            .digest = parsed.corpus_digest,
            .source_mtime_ns = parsed.source_mtime_ns,
            .sidecars = .{
                .claude = parsed.sidecar_mtime_ns,
                .agy_subagent_state = parsed.antigravity_subagent_state,
                .agy_subagent = parsed.antigravity_subagent_mtime_ns,
                .agy_annotation_state = parsed.antigravity_annotation_state,
                .agy_annotation = parsed.antigravity_annotation_mtime_ns,
                .agy_child_sidecars_mtime = parsed.antigravity_child_sidecars_mtime_digest,
                .agy_ancestry_mtime = parsed.antigravity_ancestry_mtime_digest,
                .agy_artifacts = parsed.antigravity_artifacts_digest,
            },
        });
        if (streamed.partition == null) {
            const partitioner: StreamingPartitioner = .{
                .graph = self.graph,
                .schedule = self.schedule,
            };
            streamed.partition = try partitioner.run(self.graph.allocator, &parsed.trace);
        }
        try self.appendPartition(&streamed.partition.?.result, task, reducer);
    }

    fn appendPartition(
        self: *StreamingGraphState,
        local: *const seq.relation_graph.TargetResult,
        task: *const StreamingParseTask,
        reducer: *seq.relation_graph.StreamingLineageReducer,
    ) !void {
        self.source_rows = try std.math.add(usize, self.source_rows, local.source_rows);
        self.materialized_rows = try std.math.add(
            usize,
            self.materialized_rows,
            local.materialized_rows,
        );
        try self.interner.retainRows(
            self.graph.table_allocator,
            self.graph.arena.allocator(),
            local.table.values,
            local.table.width,
        );
        try reducer.appendPartition(task.session, task.rank, local.table);
    }

    fn finish(
        self: *StreamingGraphState,
        reducer: *seq.relation_graph.StreamingLineageReducer,
        session_seed: *seq.relation_graph.ScanInput,
    ) !ObservationExecution {
        const graph = self.graph;
        std.mem.sort(CorpusEntry, self.corpus_entries.items, {}, corpusEntryLessThan);
        try self.bindSessions();
        try self.metrics.recordSummaryReads(graph.args);
        const owned = try reducer.finish();
        var scans = [_]seq.relation_graph.ScanInput{
            session_seed.*,
            .{
                .stage_index = self.schedule.lineage_stage,
                .table = owned,
                .allocation = owned.values,
                .owned = true,
            },
        };
        session_seed.owned = false;
        defer freeGraphScans(graph.table_allocator, &scans);
        var result = try graph.execute(&scans);
        result.source_rows = self.source_rows;
        result.materialized_rows = std.math.add(
            usize,
            self.materialized_rows,
            result.materialized_rows,
        ) catch |err| {
            graph.table_allocator.free(result.table.values);
            return err;
        };
        return graph.retainResult(result, self.metrics, self.digest_set.digest());
    }
};

const StreamingStep = struct {
    pub const window_max: usize = TranscriptWindow.max;
    const plain_window_min: usize = 3;
    pub const Result = StreamedTranscript;

    allocator: std.mem.Allocator,
    state: *StreamingGraphState,
    tasks: []const StreamingParseTask,
    reducer: *seq.relation_graph.StreamingLineageReducer,
    has_compressed: bool,

    fn readLimit(self: *const StreamingStep, index: usize) usize {
        const task = &self.tasks[index];
        if (!self.has_compressed) return task.options.max_input_bytes;
        return self.state.reservations.readLimit(&self.state.metrics, task.reserved_bytes);
    }

    pub fn window(
        self: *StreamingStep,
        first: usize,
        offered: usize,
        allowance: usize,
    ) !seq.parallel.Window {
        const reservations = &self.state.reservations;
        const budget = if (self.has_compressed)
            reservations.bound - self.state.metrics.corpus_bytes
        else
            std.math.maxInt(usize);
        var transcripts = TranscriptWindow{
            .bound = @min(budget, allowance),
            .count_min = if (self.has_compressed) 0 else plain_window_min,
        };
        for (self.tasks[first..][0..offered], first..) |*task, index| {
            const limit = self.readLimit(index);
            if (!try transcripts.admit(task.io, task.dir, task.path, limit)) break;
        }
        return .{ .transcripts = transcripts };
    }

    pub fn speculate(
        self: *const StreamingStep,
        allocator: std.mem.Allocator,
        index: usize,
        limit: usize,
    ) !Result {
        const task = &self.tasks[index];
        var streamed: Result = .{ .selected = try task.parse(allocator, limit) };
        errdefer streamed.deinit(allocator);
        const parsed = if (streamed.selected.parsed) |*parsed| parsed else return streamed;
        if (task.partitioner) |*partitioner| {
            streamed.partition = try partitioner.run(allocator, &parsed.trace);
            // The consumer reads only what describes the transcript.
            parsed.trace.releaseRecords(allocator);
        }
        return streamed;
    }

    pub fn discard(allocator: std.mem.Allocator, streamed: *Result) void {
        streamed.deinit(allocator);
    }

    pub fn adopt(self: *StreamingStep, index: usize, streamed: *Result) !seq.parallel.Adoption {
        if (slotExceedsBudget(streamed.selected, self.readLimit(index))) return .replay;
        try self.state.consume(&self.tasks[index], streamed, self.reducer);
        return .next;
    }

    pub fn direct(self: *StreamingStep, index: usize) !seq.parallel.Feed {
        const task = &self.tasks[index];
        var streamed: Result = .{
            .selected = try task.parse(self.allocator, self.readLimit(index)),
        };
        defer streamed.deinit(self.allocator);
        try self.state.consume(task, &streamed, self.reducer);
        return .next;
    }
};

fn runStreamingParseTasks(
    allocator: std.mem.Allocator,
    state: *StreamingGraphState,
    tasks: []const StreamingParseTask,
    reducer: *seq.relation_graph.StreamingLineageReducer,
) !void {
    if (tasks.len == 0) return;
    var step = StreamingStep{
        .allocator = allocator,
        .state = state,
        .tasks = tasks,
        .reducer = reducer,
        .has_compressed = for (tasks) |task| {
            if (task.compressed) break true;
        } else false,
    };
    try seq.parallel.ordered(tasks[0].io, allocator, tasks.len, .exhaustive, &step);
}

const SeedColumns = struct {
    usage: ?usize = null,
    lineage: ?usize = null,

    fn init(context: *const seq.compiled_plan.PlanSet, session_stage: u16) SeedColumns {
        return .{
            .usage = sessionSeedColumn(context, session_stage, "token_usage_observation_count"),
            .lineage = sessionSeedColumn(context, session_stage, "lineage_conflict"),
        };
    }
};

fn sessionSeedColumn(
    context: *const seq.compiled_plan.PlanSet,
    session_stage: u16,
    wanted: []const u8,
) ?usize {
    const session_scan = context.native_plan.stages[session_stage].operation.scan;
    for (session_scan.field_indices, 0..) |field, column| {
        const name = seq.physical.Relation.sessions.fields()[field].name;
        if (std.mem.eql(u8, name, wanted)) return column;
    }
    return null;
}

fn executeLineageGraph(
    graph: *const GraphObservationContext,
    schedule: seq.relation_graph.StreamingLineagePlan,
    session_seed: seq.relation_graph.ScanInput,
) !seq.relation_graph.TargetResult {
    const tables = graph.table_allocator;
    var seeds = [_]seq.relation_graph.ScanInput{try copyGraphScan(tables, session_seed)};
    defer freeGraphScans(tables, &seeds);
    return graph.executeTarget(tables, graph.arena.allocator(), schedule.graph_stage, &seeds);
}

fn executeStreamingGraphObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    bindings: *const definition_core.parameters.Bindings,
    schedule: seq.relation_graph.StreamingLineagePlan,
) !ObservationExecution {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = .init(allocator);
    errdefer arena.deinit();
    var graph: GraphObservationContext =
        try .init(io, dir, allocator, arena, args, context, bindings);
    var family = seq.native.DiscoveryReads{};
    var paths = try resolveGraphPaths(allocator, io, dir, args, false, &family, &graph);
    defer seq.native.freePaths(allocator, &paths);
    var discovered = try DiscoveredSessions.init(io, dir, allocator, &paths, args);
    defer discovered.deinit(allocator);
    graph.admission = &discovered.admission;
    try discovered.resolveUnknownRepoMatches(&graph, paths.items);
    var session_seed = [_]seq.relation_graph.ScanInput{
        try buildSessionSeed(&graph, schedule, &discovered, paths.items),
    };
    defer freeGraphScans(graph.table_allocator, &session_seed);
    const lineage_graph = try executeLineageGraph(&graph, schedule, session_seed[0]);
    defer graph.table_allocator.free(lineage_graph.table.values);
    var reducer = try seq.relation_graph.StreamingLineageReducer.init(
        graph.table_allocator,
        &context.definition_plan,
        &context.native_plan,
        schedule,
        lineage_graph.table,
        streaming_retained_byte_bound,
    );
    defer reducer.deinit();
    var state: StreamingGraphState = .{
        .graph = &graph,
        .schedule = schedule,
        .metrics = .{ .allow_mixed_adapters = args.selectors.sources.isMulti() },
        .materialized_rows = lineage_graph.materialized_rows,
        .session_seed = &session_seed[0],
        .seed_columns = .init(context, session_seed[0].stage_index),
    };
    try requireDiscoveredSession(&discovered, args.selectors);
    try state.recordDiscovery(&discovered, paths.items);
    defer state.deinit();
    try recordFamilyDiscovery(&state.metrics, &state.digest_set, family);
    const tasks = try createStreamingParseTasks(
        &graph,
        schedule,
        &discovered,
        paths.items,
        &reducer,
    );
    defer allocator.free(tasks);
    state.reservations = .init(context.definition_plan.bounds.max_input_bytes, tasks);
    try runStreamingParseTasks(allocator, &state, tasks, &reducer);
    return state.finish(&reducer, &session_seed[0]);
}

fn partitionRanks(
    allocator: std.mem.Allocator,
    order: seq.relation_graph.PartitionOrder,
    discovered: *const DiscoveredSessions,
) ![]usize {
    var count: usize = 0;
    for (discovered.items) |item| count = @max(count, item.path_index + 1);
    const sessions = try allocator.alloc(?[]const u8, count);
    defer allocator.free(sessions);
    @memset(sessions, null);
    for (discovered.items) |item| sessions[item.path_index] = item.identity.session_id;
    return seq.relation_graph.rankPartitions(allocator, order, sessions);
}

fn corpusEntryLessThan(
    _: void,
    left: StreamingGraphState.CorpusEntry,
    right: StreamingGraphState.CorpusEntry,
) bool {
    return left.path_index < right.path_index;
}

fn requireDiscoveredSession(
    discovered: *const DiscoveredSessions,
    selectors: seq.native.Options,
) !void {
    const wanted = selectors.session_id orelse return;
    const antigravity_only = observesAntigravityDefaultRoot(selectors);
    for (discovered.items) |item| {
        if (!item.included()) continue;
        if (item.identity.matchesSessionId(wanted, antigravity_only)) return;
    }
    return error.SessionNotFound;
}

fn sessionSelectionClosure(
    allocator: std.mem.Allocator,
    sessions: []const DiscoveredSession,
    indices: *const std.StringHashMap(usize),
    selected_session_id: ?[]const u8,
    selected_path: ?[]const u8,
    paths: []const []const u8,
    antigravity_only: bool,
) ![]bool {
    const needed = try allocator.alloc(bool, sessions.len);
    errdefer allocator.free(needed);
    @memset(needed, selected_session_id == null and selected_path == null);
    if (selected_session_id == null and selected_path == null) return needed;
    const scope = try allocator.alloc(SelectionScope, sessions.len);
    defer allocator.free(scope);
    for (sessions, scope) |session, *state| {
        if (session.excluded) {
            state.* = .outside;
            continue;
        }
        const id_matches = if (selected_session_id) |wanted|
            session.identity.matchesSessionId(wanted, antigravity_only)
        else
            false;
        const path_matches = if (selected_path) |wanted|
            std.mem.eql(u8, wanted, paths[session.path_index])
        else
            false;
        state.* = if (id_matches or path_matches) .inside else .unknown;
    }
    const walk = try allocator.alloc(usize, sessions.len);
    defer allocator.free(walk);
    for (0..sessions.len) |index| {
        if (scopeDescendsFromSeed(sessions, indices, index, scope, walk)) {
            includeHistoryAncestors(sessions, indices, index, needed);
        }
    }
    return needed;
}

const SelectionScope = enum { unknown, visiting, inside, outside };

fn scopeDescendsFromSeed(
    sessions: []const DiscoveredSession,
    indices: *const std.StringHashMap(usize),
    start: usize,
    scope: []SelectionScope,
    walk: []usize,
) bool {
    var walked: usize = 0;
    var verdict: SelectionScope = .outside;
    var current = start;
    for (0..sessions.len) |_| {
        switch (scope[current]) {
            .inside, .outside => |known| {
                verdict = known;
                break;
            },
            .visiting => break,
            .unknown => {},
        }
        scope[current] = .visiting;
        walk[walked] = current;
        walked += 1;
        const identity = sessions[current].identity;
        const parent = identity.control_parent_session_id orelse
            identity.parent_session_id orelse break;
        current = indices.get(parent) orelse break;
    }
    for (walk[0..walked]) |index| scope[index] = verdict;
    return verdict == .inside;
}

fn includeHistoryAncestors(
    sessions: []const DiscoveredSession,
    indices: *const std.StringHashMap(usize),
    start: usize,
    needed: []bool,
) void {
    var current = start;
    for (0..sessions.len) |_| {
        if (needed[current]) return;
        needed[current] = true;
        const parent = sessions[current].identity.parent_session_id orelse return;
        current = indices.get(parent) orelse return;
    }
}

fn graphRuntimeSelectors(args: *const ObserveArgs) seq.relation_graph.RuntimeSelectors {
    return .{
        .roots_only = args.selectors.roots_only,
        .exclude_current = args.selectors.exclude_current,
        .path = args.selectors.path,
        .root = args.selectors.root,
        .session_id = args.selectors.session_id,
        .repo = args.selectors.repo,
        .since_ms = args.selectors.since_ms,
        .until_ms = args.selectors.until_ms,
    };
}

fn indexDiscoveredSession(
    indices: *std.StringHashMap(usize),
    session: DiscoveredSession,
    index: usize,
) !void {
    if (session.identity.session_id) |session_id| {
        const entry = try indices.getOrPut(session_id);
        if (entry.found_existing) return error.DuplicateObservationLineageNode;
        entry.value_ptr.* = index;
    }
}

fn appendDiscoveredSession(
    allocator: std.mem.Allocator,
    retained_allocator: std.mem.Allocator,
    output: *std.ArrayList(seq.execution.Value),
    field_indices: []const u16,
    path: []const u8,
    identity: seq.trace_adapter.SessionIdentity,
) !void {
    for (field_indices) |field_index| {
        const field = seq.physical.Relation.sessions.fields()[field_index];
        const value: seq.execution.Value = if (std.mem.eql(u8, field.name, "session_id"))
            if (identity.session_id) |text|
                .{ .string = try retained_allocator.dupe(u8, text) }
            else
                .null
        else if (std.mem.eql(u8, field.name, "parent_session_id") or
            std.mem.eql(u8, field.name, "control_parent_session_id") or
            std.mem.eql(u8, field.name, "forked_from_session_id") or
            std.mem.eql(u8, field.name, "parent_relation"))
            if (if (std.mem.eql(u8, field.name, "parent_session_id"))
                identity.parent_session_id
            else if (std.mem.eql(u8, field.name, "control_parent_session_id"))
                identity.control_parent_session_id
            else if (std.mem.eql(u8, field.name, "forked_from_session_id"))
                identity.forked_from_session_id
            else
                identity.parent_relation) |text|
                .{ .string = try retained_allocator.dupe(u8, text) }
            else
                .null
        else if (std.mem.eql(u8, field.name, "lineage_conflict"))
            .{ .boolean = identity.lineage_conflict }
        else if (std.mem.eql(u8, field.name, "subagent_history_start_ordinal"))
            if (identity.subagent_history_start_ordinal) |value|
                .{ .integer = @intCast(value) }
            else
                .null
        else if (std.mem.eql(u8, field.name, "path"))
            .{ .string = try retained_allocator.dupe(u8, path) }
        else if (field.nullable)
            .null
        else
            return error.ObservationSessionDiscoveryFieldUnsupported;
        try output.append(allocator, value);
    }
}

fn executeObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    program: *const seq.execution.Program,
    output: []seq.execution.Value,
) !ObservationExecution {
    return switch (program.source) {
        .physical => |relation| executePhysicalObservation(
            io,
            dir,
            allocator,
            args,
            context,
            program,
            relation,
            output,
        ),
        .external => |input_index| executeExternalObservation(
            io,
            dir,
            allocator,
            args,
            context,
            program,
            input_index,
            output,
        ),
    };
}

fn executePhysicalObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    program: *const seq.execution.Program,
    relation: seq.physical.Relation,
    output: []seq.execution.Value,
) !ObservationExecution {
    if (args.input_specs.len != 0) {
        return error.ExternalInputNotAcceptedForPhysicalObservation;
    }
    try validateSelectedSelectors(&context.definition_plan, args.selectors);
    var resolution_reads = seq.native.DiscoveryReads{};
    var paths = try resolvePhysicalPaths(allocator, io, dir, args, &resolution_reads);
    defer seq.native.freePaths(allocator, &paths);
    var runner = try seq.execution.Runner.initOwnedAllocBounded(
        allocator,
        program,
        output,
        context.definition_plan.bounds.max_output_bytes,
    );
    errdefer runner.deinit();
    var metrics = PhysicalMetrics{
        .allow_mixed_adapters = args.selectors.sources.isMulti(),
    };
    var digest_set = CorpusSetHasher{};
    try recordFamilyDiscovery(&metrics, &digest_set, resolution_reads);
    var admission = try seq.native.physicalAdmission(
        allocator,
        paths.items,
        args.selectors.path != null,
    );
    defer admission.deinit(allocator);
    try seq.native.applyAdmissionExclusions(allocator, io, dir, &admission, args.selectors);
    var step = PhysicalStep{
        .io = io,
        .dir = dir,
        .allocator = allocator,
        .args = args,
        .program = program,
        .relation = relation,
        .paths = paths.items,
        .bounds = context.definition_plan.bounds,
        .runner = &runner,
        .digest_set = &digest_set,
        .metrics = &metrics,
        .admission = &admission,
        .can_stop = program.canStopEarly() and args.selectors.session_id == null,
    };
    const extent: seq.parallel.Extent = if (step.can_stop) .stoppable else .exhaustive;
    try seq.parallel.ordered(io, allocator, paths.items.len, extent, &step);
    if (args.selectors.session_id != null) {
        if (metrics.sessions == 0) return error.SessionNotFound;
        if (metrics.sessions != 1) return error.AmbiguousSessionTarget;
    }
    try metrics.recordSummaryReads(args);
    return physicalExecution(&runner, &metrics, digest_set);
}

const PhysicalStep = struct {
    pub const window_max = TranscriptWindow.max;
    pub const Result = seq.trace_adapter.SelectedParse;

    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
    relation: seq.physical.Relation,
    paths: []const []const u8,
    bounds: seq.definition.Bounds,
    runner: *seq.execution.Runner,
    digest_set: *CorpusSetHasher,
    metrics: *PhysicalMetrics,
    admission: *const seq.trace_adapter.Admission,
    can_stop: bool,

    fn remaining(self: *const PhysicalStep) usize {
        return self.bounds.max_input_bytes -| self.metrics.corpus_bytes;
    }

    pub fn window(
        self: *PhysicalStep,
        first: usize,
        offered: usize,
        allowance: usize,
    ) !seq.parallel.Window {
        const paths = self.paths[first..][0..offered];
        const run = if (self.can_stop) antigravityFreeRun(paths) else paths.len;
        const budget = self.remaining();
        return TranscriptWindow.plan(self.io, self.dir, paths[0..run], budget, allowance);
    }

    pub fn speculate(
        self: *const PhysicalStep,
        allocator: std.mem.Allocator,
        index: usize,
        limit: usize,
    ) !Result {
        return self.parse(allocator, index, limit);
    }

    pub fn discard(allocator: std.mem.Allocator, selected: *Result) void {
        discardSelected(allocator, selected);
    }

    pub fn adopt(self: *PhysicalStep, index: usize, selected: *Result) !seq.parallel.Adoption {
        if (!fitsBudget(selected, self.args.selectors, self.remaining())) return .replay;
        return switch (try self.fold(index, selected)) {
            .next => .next,
            .stop => .stop,
        };
    }

    pub fn direct(self: *PhysicalStep, index: usize) !seq.parallel.Feed {
        const path = self.paths[index];
        if (seq.opencode_adapter.recognizes(path)) {
            if (try seq.native.excludesCurrentOpenCode(
                self.io,
                self.dir,
                self.args.selectors,
                path,
            )) return .next;
            return self.feedResult(try feedOpenCodeFile(
                self.io,
                self.dir,
                self.allocator,
                self.args,
                self.program,
                path,
                self.bounds,
                self.runner,
                self.digest_set,
                self.metrics,
            ));
        }
        var selected = try self.parse(self.allocator, index, self.remaining());
        defer discardSelected(self.allocator, &selected);
        return self.fold(index, &selected);
    }

    fn parse(
        self: *const PhysicalStep,
        allocator: std.mem.Allocator,
        index: usize,
        limit: usize,
    ) !Result {
        var options = self.args.traceOptions(limit);
        if (self.args.selectors.repo != null) {
            options.repo_probe_max_input_bytes = self.bounds.max_input_bytes;
        }
        options.admission = self.admission;
        return seq.trace_adapter.parseFileSelected(
            self.io,
            self.dir,
            allocator,
            self.program,
            self.paths[index],
            options,
            physicalSessionSelection(self.args, self.program, self.relation),
        );
    }

    fn fold(self: *PhysicalStep, index: usize, selected: *const Result) !seq.parallel.Feed {
        return self.feedResult(try foldPhysicalTrace(
            self.allocator,
            self.args,
            self.program,
            self.relation,
            self.paths[index],
            selected.*,
            self.bounds,
            self.runner,
            self.digest_set,
            self.metrics,
        ));
    }

    fn feedResult(self: *const PhysicalStep, feed: seq.execution.Feed) seq.parallel.Feed {
        return if (feed == .stop and self.args.selectors.session_id == null) .stop else .next;
    }
};

fn physicalExecution(
    runner: *seq.execution.Runner,
    metrics: *const PhysicalMetrics,
    digest_set: CorpusSetHasher,
) !ObservationExecution {
    return .{
        .result = try runner.finish(),
        .runner = runner.*,
        .corpus_adapter = metrics.reportedAdapter() orelse source_adapter_version,
        .corpus_digest = digest_set.digest(),
        .corpus_files = metrics.files,
        .corpus_sessions = metrics.sessions,
        .files_opened = metrics.opened,
        .bytes_read = metrics.bytes_read,
        .discovery_files_opened = metrics.discovery_opened,
        .discovery_bytes_read = metrics.discovery_bytes,
        .source_metadata_digest = metrics.source_metadata.digest(),
        .warning_count = metrics.warnings,
        .claude_limitations = metrics.claude,
        .antigravity_limitations = metrics.antigravity,
    };
}

const PhysicalMetrics = struct {
    files: usize = 0,
    sessions: usize = 0,
    opened: usize = 0,
    bytes_read: usize = 0,
    corpus_bytes: usize = 0,
    discovery_opened: usize = 0,
    discovery_bytes: usize = 0,
    source_metadata: SourceMetadataHasher = .{},
    warnings: usize = 0,
    adapter: ?[]const u8 = null,
    weak_codex: bool = false,
    weak_antigravity: bool = false,
    weak_other: ?[]const u8 = null,
    allow_mixed_adapters: bool = false,
    multi_adapter_seen: bool = false,
    claude: ClaudeLimitationCounts = .{},
    antigravity: AntigravityLimitationCounts = .{},

    fn recordSummaryReads(self: *PhysicalMetrics, args: *const ObserveArgs) !void {
        const cache = args.selectors.antigravity_summary_cache orelse return;
        try recordDiscoveryOpens(self, cache.total_opened);
        try recordDiscoveryBytes(self, cache.total_bytes_read);
    }

    fn admitTrace(self: *PhysicalMetrics, trace: *const seq.trace_adapter.Trace) !void {
        const vote = seq.trace_adapter.adapterId(trace) orelse return;
        return self.admitVote(vote, trace.source_unparsed);
    }

    fn reportedAdapter(self: PhysicalMetrics) ?[]const u8 {
        if (self.multi_adapter_seen) return "seq-multi-source/v1";
        if (self.adapter) |strong| return strong;
        if (self.weak_antigravity) return seq.trace_adapter.antigravity_adapter_id;
        if (self.weak_other) |other| return other;
        if (self.weak_codex) return seq.trace_adapter.codex_adapter_id;
        return null;
    }

    fn admitVote(self: *PhysicalMetrics, vote: []const u8, fallback: bool) !void {
        if (self.allow_mixed_adapters) {
            if (self.reportedAdapter()) |prior| {
                if (!std.mem.eql(u8, prior, vote)) self.multi_adapter_seen = true;
            } else self.adapter = vote;
            return;
        }
        if (fallback) {
            if (std.mem.eql(u8, vote, seq.trace_adapter.codex_adapter_id)) {
                self.weak_codex = true;
            } else if (std.mem.eql(u8, vote, seq.trace_adapter.antigravity_adapter_id)) {
                self.weak_antigravity = true;
            } else if (self.weak_other) |current| {
                if (!std.mem.eql(u8, current, vote)) {
                    return error.MixedPhysicalSourceAdapters;
                }
            } else {
                self.weak_other = vote;
            }
        } else if (self.adapter) |current| {
            if (!std.mem.eql(u8, current, vote)) {
                return error.MixedPhysicalSourceAdapters;
            }
        } else {
            self.adapter = vote;
        }
        return self.validateAdapters();
    }

    fn validateAdapters(self: *PhysicalMetrics) !void {
        if (self.weak_antigravity and self.weak_other != null) {
            return error.MixedPhysicalSourceAdapters;
        }
        if (self.weak_codex) {
            if (self.weak_other) |other| {
                if (!std.mem.eql(u8, other, seq.trace_adapter.claude_adapter_id)) {
                    return error.MixedPhysicalSourceAdapters;
                }
            }
        }
        const strong = self.adapter orelse return;
        if (self.weak_antigravity and
            !std.mem.eql(u8, strong, seq.trace_adapter.antigravity_adapter_id))
        {
            return error.MixedPhysicalSourceAdapters;
        }
        if (self.weak_other) |other| {
            if (!std.mem.eql(u8, strong, other)) return error.MixedPhysicalSourceAdapters;
        }
        if (self.weak_codex and
            !std.mem.eql(u8, strong, seq.trace_adapter.codex_adapter_id) and
            !std.mem.eql(u8, strong, seq.trace_adapter.claude_adapter_id) and
            !std.mem.eql(u8, strong, seq.trace_adapter.antigravity_adapter_id))
        {
            return error.MixedPhysicalSourceAdapters;
        }
    }
};

fn feedOpenCodeFile(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
    path: []const u8,
    bounds: seq.definition.Bounds,
    runner: *seq.execution.Runner,
    digest_set: *CorpusSetHasher,
    metrics: *PhysicalMetrics,
) !seq.execution.Feed {
    if (args.selectors.repo != null or
        args.selectors.since_ms != null or
        args.selectors.until_ms != null)
    {
        return error.OpenCodePromptHistorySelectorUnavailable;
    }
    if (!try openCodeSessionPasses(args, program, path)) {
        return .continue_scanning;
    }
    const remaining_bytes = if (metrics.corpus_bytes < bounds.max_input_bytes)
        bounds.max_input_bytes - metrics.corpus_bytes
    else
        return error.ObservationInputByteBoundExceeded;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const observed = try seq.opencode_adapter.feedFile(
        io,
        dir,
        allocator,
        program,
        runner,
        path,
        .{ .max_input_bytes = remaining_bytes, .hasher = &hasher },
    );
    try metrics.admitVote(seq.opencode_adapter.adapter_id, false);
    metrics.opened += 1;
    try recordCorpusBytes(metrics, observed.bytes_read, bounds.max_input_bytes);
    metrics.warnings = try std.math.add(
        usize,
        metrics.warnings,
        observed.warnings,
    );
    metrics.files += 1;
    metrics.sessions += 1;
    const digest = "sha256:".* ++ std.fmt.bytesToHex(hasher.finalResult(), .lower);
    digest_set.add(path, &digest);
    return if (runner.stopped) .stop else .continue_scanning;
}

fn openCodeSessionPasses(
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
    path: []const u8,
) !bool {
    const wanted = args.selectors.session_id;
    const excluded = prunableExcludedSessionId(args, program);
    if (wanted == null and excluded == null) return true;
    if (wanted != null and observesAntigravityDefaultRoot(args.selectors)) return false;
    var buffer: [64]u8 = undefined;
    const actual = try seq.opencode_adapter.sessionId(&buffer, path);
    if (wanted) |value| {
        if (!std.mem.eql(u8, value, actual)) return false;
    }
    if (excluded) |value| {
        if (std.mem.eql(u8, value, actual)) return false;
    }
    return true;
}

fn prunableExcludedSessionId(
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
) ?[]const u8 {
    const excluded = seq.execution.excludedSessionId(program) orelse return null;
    if (args.selectors.session_id) |selected| {
        if (std.mem.eql(u8, selected, excluded)) return null;
    }
    return excluded;
}

fn physicalSessionSelection(
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
    relation: seq.physical.Relation,
) seq.trace_adapter.SessionSelection {
    var scoped = seq.trace_adapter.SessionSelection{
        .session_id = args.selectors.session_id,
        .exclude_session_id = prunableExcludedSessionId(args, program),
        .repo = args.selectors.repo,
        .repo_matcher = args.selectors.repo_matcher,
        .roots_only = args.selectors.roots_only,
        .since_ms = args.selectors.since_ms,
        .until_ms = args.selectors.until_ms,
        .filter_time = relation == .sessions,
        .antigravity_only = observesAntigravityDefaultRoot(args.selectors),
    };
    excludeCurrentSession(&scoped, args.selectors);
    return scoped;
}

fn antigravityFreeRun(paths: []const []const u8) usize {
    const PathIdentity = seq.trace_core.antigravity_discovery.PathIdentity;
    for (paths, 0..) |path, index| {
        if (PathIdentity.read(path).canonical_layout) return index;
    }
    return paths.len;
}

fn foldPhysicalTrace(
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
    relation: seq.physical.Relation,
    path: []const u8,
    selected: seq.trace_adapter.SelectedParse,
    bounds: seq.definition.Bounds,
    runner: *seq.execution.Runner,
    digest_set: *CorpusSetHasher,
    metrics: *PhysicalMetrics,
) !seq.execution.Feed {
    try recordTraceRead(metrics, selected);
    var parsed = selected.parsed orelse return .continue_scanning;
    const id_ok = if (args.selectors.session_id) |wanted|
        parsed.trace.matchesSessionId(wanted, observesAntigravityDefaultRoot(args.selectors))
    else
        true;
    const passes = id_ok and if (relation == .sessions)
        seq.native.sessionPasses(parsed.trace.session, args.selectors)
    else
        seq.native.sessionMetadataPasses(parsed.trace.session, args.selectors);
    if (!passes) {
        try recordRejectedTrace(metrics, selected, args.selectors, &parsed, bounds.max_input_bytes);
        return .continue_scanning;
    }
    try metrics.admitTrace(&parsed.trace);
    try recordCorpusBytes(metrics, parsed.metrics.bytes_read, bounds.max_input_bytes);
    try admitTraceSession(metrics, &parsed);
    digest_set.add(path, &parsed.corpus_digest);
    return feedTraceRows(allocator, args, program, relation, bounds, runner, &parsed);
}

fn recordTraceRead(metrics: *PhysicalMetrics, selected: seq.trace_adapter.SelectedParse) !void {
    try metrics.antigravity.addDiscovery(selected.rejected_limitations);
    if (selected.file_opened) {
        metrics.opened += 1;
        if (selected.parsed == null) metrics.discovery_opened += 1;
    }
    try recordDiscoveryBytes(metrics, selected.discovery_bytes_read);
    try recordDiscoveryOpens(metrics, selected.ancestor_opened);
}

fn recordDiscoveryOpens(metrics: *PhysicalMetrics, opened: usize) !void {
    metrics.opened = std.math.add(usize, metrics.opened, opened) catch
        return error.ObservationMetricOverflow;
    metrics.discovery_opened = std.math.add(usize, metrics.discovery_opened, opened) catch
        return error.ObservationMetricOverflow;
}

fn recordFamilyDiscovery(
    metrics: *PhysicalMetrics,
    digest_set: *CorpusSetHasher,
    family: seq.native.DiscoveryReads,
) !void {
    try recordDiscoveryBytes(metrics, family.bytes);
    try recordDiscoveryOpens(metrics, family.opened);
    try recordDiscoveryOpens(metrics, family.ancestor_opened);
    metrics.claude.workflow_journals_excluded = std.math.add(
        usize,
        metrics.claude.workflow_journals_excluded,
        family.workflow_journals_excluded,
    ) catch return error.ObservationMetricOverflow;
    if (family.family_hashers) |hashers| {
        var evidence = hashers;
        const tag = "\x00agy-family\x00";
        digest_set.hasher.update(tag);
        digest_set.hasher.update(&evidence.content.finalResult());
        metrics.source_metadata.hasher.update(tag);
        metrics.source_metadata.hasher.update(&evidence.mtime.finalResult());
    }
}

fn recordDiscoveryBytes(metrics: *PhysicalMetrics, bytes: usize) !void {
    metrics.discovery_bytes = std.math.add(usize, metrics.discovery_bytes, bytes) catch
        return error.ObservationMetricOverflow;
    metrics.bytes_read = std.math.add(
        usize,
        metrics.bytes_read,
        bytes,
    ) catch return error.ObservationMetricOverflow;
}

fn reserveInputBytes(reserved: *usize, bytes: usize, bound: usize) !void {
    if (reserved.* > bound or bytes > bound - reserved.*) {
        return error.ObservationInputByteBoundExceeded;
    }
    reserved.* += bytes;
}

fn recordCorpusBytes(metrics: *PhysicalMetrics, bytes: usize, bound: usize) !void {
    try reserveInputBytes(&metrics.corpus_bytes, bytes, bound);
    metrics.bytes_read = std.math.add(
        usize,
        metrics.bytes_read,
        bytes,
    ) catch return error.ObservationMetricOverflow;
}

fn admitTraceSession(
    metrics: *PhysicalMetrics,
    parsed: *const seq.trace_adapter.ParsedTrace,
) !void {
    try countTraceSession(metrics, parsed);
    metrics.source_metadata.add(
        parsed.trace.session.path,
        parsed.source_mtime_ns,
        .{
            .claude = parsed.sidecar_mtime_ns,
            .agy_subagent_state = parsed.antigravity_subagent_state,
            .agy_subagent = parsed.antigravity_subagent_mtime_ns,
            .agy_annotation_state = parsed.antigravity_annotation_state,
            .agy_annotation = parsed.antigravity_annotation_mtime_ns,
            .agy_child_sidecars_mtime = parsed.antigravity_child_sidecars_mtime_digest,
            .agy_ancestry_mtime = parsed.antigravity_ancestry_mtime_digest,
            .agy_artifacts = parsed.antigravity_artifacts_digest,
        },
    );
}

fn countTraceSession(
    metrics: *PhysicalMetrics,
    parsed: *const seq.trace_adapter.ParsedTrace,
) !void {
    metrics.warnings = std.math.add(
        usize,
        metrics.warnings,
        parsed.trace.warnings.items.len,
    ) catch return error.ObservationMetricOverflow;
    metrics.files += 1;
    metrics.sessions += 1;
    try metrics.claude.add(parsed.trace.claude_limitations);
    try metrics.antigravity.add(parsed.trace.antigravity_limitations);
}

fn feedTraceRows(
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    program: *const seq.execution.Program,
    relation: seq.physical.Relation,
    bounds: seq.definition.Bounds,
    runner: *seq.execution.Runner,
    parsed: *const seq.trace_adapter.ParsedTrace,
) !seq.execution.Feed {
    return switch (relation) {
        .structured_documents, .structured_values => result: {
            var index = try seq.structured.build(
                allocator,
                &parsed.trace,
                relation == .structured_values,
                structuredLimitsFor(bounds),
            );
            defer index.deinit(allocator);
            break :result try seq.structured.feedSelected(
                runner,
                program,
                &index,
                args.selectors.since_ms,
                args.selectors.until_ms,
            );
        },
        else => try seq.trace_adapter.feedTraceSelected(
            runner,
            program,
            &parsed.trace,
            .{
                .since_ms = args.selectors.since_ms,
                .until_ms = args.selectors.until_ms,
            },
        ),
    };
}

fn structuredLimitsFor(
    bounds: seq.definition.Bounds,
) seq.structured.Limits {
    return .{
        .max_documents = bounds.max_graph_nodes,
        .max_document_bytes = bounds.max_input_bytes,
        .max_values = bounds.max_graph_nodes,
        .max_depth = bounds.max_graph_depth,
        .max_owned_bytes = @min(
            bounds.max_input_bytes,
            bounds.max_output_bytes,
        ),
    };
}

fn executeExternalObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    context: *const seq.compiled_plan.PlanSet,
    program: *const seq.execution.Program,
    input_index: u16,
    output: []seq.execution.Value,
) !ObservationExecution {
    if (hasPhysicalSelector(args.selectors)) {
        return error.PhysicalSelectorNotAcceptedForExternalObservation;
    }
    if (input_index >= context.definition_plan.inputs.len) {
        return error.ExternalInputProgramMismatch;
    }
    const input_name = context.definition_plan.inputs[input_index].name;
    var relation = try loadExternalInput(
        io,
        dir,
        allocator,
        &context.definition_plan,
        input_name,
        args.input_specs,
    );
    errdefer relation.deinit(allocator);
    const result = try seq.external_input.execute(
        allocator,
        program,
        &relation,
        output,
    );
    const files_opened: usize = if (externalInputIsStdin(args.input_specs))
        0
    else
        1;
    return .{
        .result = result,
        .external_relation = relation,
        .corpus_adapter = "immutable-relation-json/v1",
        .corpus_digest = relation.raw_digest,
        .corpus_files = files_opened,
        .corpus_sessions = 0,
        .files_opened = files_opened,
        .bytes_read = relation.input_bytes,
        .source_metadata_digest = (SourceMetadataHasher{}).digest(),
    };
}

fn externalInputIsStdin(specs: []const []const u8) bool {
    if (specs.len != 1) return false;
    const separator = std.mem.indexOfScalar(u8, specs[0], '=') orelse
        return false;
    return std.mem.eql(u8, specs[0][separator + 1 ..], "-");
}

fn observationLimitations(
    warning_count: usize,
    projection_bounded: bool,
) []const []const u8 {
    if (warning_count != 0 and projection_bounded) {
        return &.{
            "selected corpus contains parser warnings; evidence may be incomplete",
            "projection is definition-bounded; additional matching evidence may be omitted",
        };
    }
    if (warning_count != 0) {
        return &.{
            "selected corpus contains parser warnings; evidence may be incomplete",
        };
    }
    if (projection_bounded) {
        return &.{
            "projection is definition-bounded; additional matching evidence may be omitted",
        };
    }
    return &.{};
}

fn programMayTruncate(program: *const seq.execution.Program) bool {
    for (program.operations) |operation| {
        switch (operation) {
            .limit, .top_k => return true,
            else => {},
        }
    }
    return false;
}

fn renderObservationAlloc(
    allocator: std.mem.Allocator,
    base: seq.result.Envelope,
    stats: *definition_core.result.ExecutionStats,
) ![]u8 {
    var envelope = base;
    envelope.execution_stats = stats.*;
    const rendered = try seq.result.renderJsonAlloc(allocator, envelope);
    stats.output_bytes = rendered.len;
    return rendered;
}

fn parseDefinitionArgs(argv: []const []const u8) !DefinitionArgs {
    var definition_path: ?[]const u8 = null;
    var format: Format = .json;
    var format_seen = false;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--definition")) {
            index += 1;
            if (index >= argv.len) return error.MissingOptionValue;
            if (definition_path != null) return error.DuplicateDefinitionOption;
            definition_path = argv[index];
            continue;
        }
        if (std.mem.eql(u8, token, "--format")) {
            index += 1;
            if (index >= argv.len) return error.MissingOptionValue;
            if (format_seen) return error.DuplicateFormatOption;
            format_seen = true;
            format = try Format.parse(argv[index]);
            continue;
        }
        return error.UnknownOption;
    }
    return .{
        .definition_path = definition_path orelse
            return error.MissingDefinition,
        .format = format,
    };
}

const ObserveOption = enum {
    definition,
    projection,
    path,
    root,
    source,
    session_id,
    repo,
    roots_only,
    exclude_current,
    since,
    until,
    last,
    input,
    parameter,
    format,

    fn parse(token: []const u8) !ObserveOption {
        if (std.mem.eql(u8, token, "--definition")) return .definition;
        if (std.mem.eql(u8, token, "--projection")) return .projection;
        if (std.mem.eql(u8, token, "--path")) return .path;
        if (std.mem.eql(u8, token, "--root")) return .root;
        if (std.mem.eql(u8, token, "--source")) return .source;
        if (std.mem.eql(u8, token, "--session-id")) return .session_id;
        if (std.mem.eql(u8, token, "--repo")) return .repo;
        if (std.mem.eql(u8, token, "--roots-only")) return .roots_only;
        if (std.mem.eql(u8, token, "--exclude-current")) return .exclude_current;
        if (std.mem.eql(u8, token, "--since")) return .since;
        if (std.mem.eql(u8, token, "--until")) return .until;
        if (std.mem.eql(u8, token, "--last")) return .last;
        if (std.mem.eql(u8, token, "--input")) return .input;
        if (std.mem.eql(u8, token, "--param")) return .parameter;
        if (std.mem.eql(u8, token, "--format")) return .format;
        return error.UnknownOption;
    }

    fn requiresValue(self: ObserveOption) bool {
        return self != .roots_only and self != .exclude_current;
    }
};

const ObserveParseState = struct {
    definition_path: ?[]const u8 = null,
    projection: ?[]const u8 = null,
    selectors: seq.native.Options = .{},
    format: Format = .json,
    format_seen: bool = false,
    inputs: std.ArrayList([]const u8) = .empty,
    parameters: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ObserveParseState, allocator: std.mem.Allocator) void {
        self.inputs.deinit(allocator);
        self.parameters.deinit(allocator);
        self.* = undefined;
    }

    fn apply(
        self: *ObserveParseState,
        allocator: std.mem.Allocator,
        option: ObserveOption,
        value: []const u8,
    ) !void {
        switch (option) {
            .definition => try setOnce(
                &self.definition_path,
                value,
                error.DuplicateDefinitionOption,
            ),
            .projection => try setOnce(
                &self.projection,
                value,
                error.DuplicateProjectionOption,
            ),
            .path => try setOnce(
                &self.selectors.path,
                value,
                error.DuplicatePathOption,
            ),
            .root => try setOnce(
                &self.selectors.root,
                value,
                error.DuplicateRootOption,
            ),
            .source => {
                try self.selectors.sources.add(value, error.DuplicateSourceOption);
                self.selectors.source = self.selectors.sources.singleSource();
            },
            .roots_only => self.selectors.roots_only = true,
            .exclude_current => self.selectors.exclude_current = true,
            .session_id => try setOnce(
                &self.selectors.session_id,
                value,
                error.DuplicateSessionIdOption,
            ),
            .repo => try setOnce(
                &self.selectors.repo,
                value,
                error.DuplicateRepoOption,
            ),
            .since => try setOnce(
                &self.selectors.since,
                value,
                error.DuplicateSinceOption,
            ),
            .until => try setOnce(
                &self.selectors.until,
                value,
                error.DuplicateUntilOption,
            ),
            .last => try setOnce(
                &self.selectors.last,
                value,
                error.DuplicateLastOption,
            ),
            .input => try self.inputs.append(allocator, value),
            .parameter => try self.parameters.append(allocator, value),
            .format => {
                if (self.format_seen) return error.DuplicateFormatOption;
                self.format_seen = true;
                self.format = try Format.parse(value);
            },
        }
    }

    fn finish(
        self: *ObserveParseState,
        io: std.Io,
        allocator: std.mem.Allocator,
    ) !ObserveArgs {
        const definition_path = self.definition_path orelse
            return error.MissingDefinition;
        const projection = self.projection orelse
            return error.MissingProjection;
        if (self.selectors.path != null and
            (self.selectors.root != null or
                self.selectors.session_id != null))
        {
            return error.ConflictingSessionSelectors;
        }
        try seq.native.rejectSourceConflict(self.selectors);
        try seq.native.resolveTemporalBounds(&self.selectors, io);
        const input_specs = try self.inputs.toOwnedSlice(allocator);
        errdefer allocator.free(input_specs);
        const parameter_specs =
            try self.parameters.toOwnedSlice(allocator);
        return .{
            .definition_path = definition_path,
            .projection = projection,
            .selectors = self.selectors,
            .input_specs = input_specs,
            .parameter_specs = parameter_specs,
            .format = self.format,
        };
    }
};

fn setOnce(
    slot: *?[]const u8,
    value: []const u8,
    duplicate_error: anyerror,
) !void {
    if (slot.* != null) return duplicate_error;
    slot.* = value;
}

fn parseObserveArgs(
    io: std.Io,
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) !ObserveArgs {
    var state = ObserveParseState{};
    defer state.deinit(allocator);
    var index: usize = 0;
    while (index < argv.len) {
        const option = try ObserveOption.parse(argv[index]);
        index += 1;
        if (!option.requiresValue()) {
            try state.apply(allocator, option, "");
            continue;
        }
        if (index >= argv.len) return error.MissingOptionValue;
        try state.apply(allocator, option, argv[index]);
        index += 1;
    }
    return state.finish(io, allocator);
}

fn hasPhysicalSelector(options: seq.native.Options) bool {
    return options.root != null or
        options.source != null or
        options.sources.hasAny() or
        options.path != null or
        options.session_id != null or
        options.repo != null or
        options.roots_only or
        options.exclude_current or
        options.since != null or
        options.until != null or
        options.last != null;
}

fn validateSelectedSelectors(
    definition_plan: *const seq.definition.Plan,
    options: seq.native.Options,
) !void {
    const selected = [_]struct {
        active: bool,
        selector: seq.definition.Selector,
    }{
        .{
            .active = options.root != null or options.source != null or options.sources.hasAny(),
            .selector = .root,
        },
        .{ .active = options.session_id != null, .selector = .session_id },
        .{ .active = options.path != null, .selector = .path },
        .{ .active = options.repo != null, .selector = .repo },
        .{ .active = options.since != null, .selector = .since },
        .{ .active = options.until != null, .selector = .until },
        .{ .active = options.last != null, .selector = .last },
    };
    for (selected) |item| {
        if (item.active and
            !selectorAllowed(definition_plan, item.selector))
        {
            return error.ObservationSelectorNotDeclared;
        }
    }
    if (options.path == null and
        !selectorAllowed(definition_plan, .root))
    {
        return error.MissingPathSelector;
    }
}

const SidecarMtimes = struct {
    claude: ?i128 = null,
    agy_subagent_state: u8 = 0,
    agy_subagent: ?i128 = null,
    agy_annotation_state: u8 = 0,
    agy_annotation: ?i128 = null,
    agy_child_sidecars_mtime: ?[71]u8 = null,
    agy_ancestry_mtime: ?[71]u8 = null,
    agy_artifacts: ?[71]u8 = null,
};

const SourceMetadataHasher = struct {
    hasher: std.crypto.hash.sha2.Sha256 = init: {
        var value = std.crypto.hash.sha2.Sha256.init(.{});
        value.update("seq-source-metadata/v1\x00");
        break :init value;
    },

    fn add(
        self: *SourceMetadataHasher,
        path: []const u8,
        mtime_ns: i128,
        sidecars: SidecarMtimes,
    ) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(path.len), .big);
        self.hasher.update(&length);
        self.hasher.update(path);
        var modified: [16]u8 = undefined;
        std.mem.writeInt(i128, &modified, mtime_ns, .big);
        self.hasher.update(&modified);
        if (sidecars.claude) |sidecar| {
            std.mem.writeInt(i128, &modified, sidecar, .big);
            self.hasher.update("\x00claude-sidecar\x00");
            self.hasher.update(&modified);
        }
        if (sidecars.agy_subagent_state != 0 or sidecars.agy_subagent != null) {
            self.hasher.update("\x00agy-subagent-sidecar\x00");
            self.hasher.update(&.{sidecars.agy_subagent_state});
            if (sidecars.agy_subagent) |sidecar| {
                std.mem.writeInt(i128, &modified, sidecar, .big);
                self.hasher.update(&.{1});
                self.hasher.update(&modified);
            } else {
                self.hasher.update(&.{0});
            }
        }
        if (sidecars.agy_annotation_state != 0 or sidecars.agy_annotation != null) {
            self.hasher.update("\x00agy-annotation\x00");
            self.hasher.update(&.{sidecars.agy_annotation_state});
            if (sidecars.agy_annotation) |sidecar| {
                std.mem.writeInt(i128, &modified, sidecar, .big);
                self.hasher.update(&.{1});
                self.hasher.update(&modified);
            } else {
                self.hasher.update(&.{0});
            }
        }
        if (sidecars.agy_child_sidecars_mtime) |digest_bytes| {
            self.hasher.update("\x00agy-child-sidecars\x00");
            self.hasher.update(&digest_bytes);
        }
        if (sidecars.agy_artifacts) |digest_bytes| {
            self.hasher.update("\x00agy-artifacts\x00");
            self.hasher.update(&digest_bytes);
        }
        if (sidecars.agy_ancestry_mtime) |digest_bytes| {
            self.hasher.update("\x00agy-ancestry\x00");
            self.hasher.update(&digest_bytes);
        }
    }

    fn digest(self: SourceMetadataHasher) [71]u8 {
        var mutable = self;
        var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        mutable.hasher.final(&raw);
        return "sha256:".* ++ std.fmt.bytesToHex(raw, .lower);
    }
};

const CorpusSetHasher = struct {
    hasher: std.crypto.hash.sha2.Sha256 = init: {
        var value = std.crypto.hash.sha2.Sha256.init(.{});
        value.update("seq-corpus-set/v1\x00");
        break :init value;
    },

    fn add(
        self: *CorpusSetHasher,
        path: []const u8,
        file_digest: []const u8,
    ) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(path.len), .big);
        self.hasher.update(&length);
        self.hasher.update(path);
        self.hasher.update(file_digest);
    }

    fn digest(self: CorpusSetHasher) [71]u8 {
        var mutable = self;
        var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        mutable.hasher.final(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        var encoded: [71]u8 = undefined;
        @memcpy(encoded[0..7], "sha256:");
        @memcpy(encoded[7..], &hex);
        return encoded;
    }
};

fn loadDefinition(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    path: []const u8,
    request: seq.compiled_plan.Request,
) !seq.compiled_plan.PlanSet {
    const expanded = try seq.cache_path.expandHomePathAlloc(allocator, environment, path);
    defer allocator.free(expanded);
    const cwd_for_rel = if (!std.fs.path.isAbsolute(expanded))
        try dir.realPathFileAlloc(io, ".", allocator)
    else
        null;
    defer if (cwd_for_rel) |owned| allocator.free(owned);
    const lexical_abs = if (cwd_for_rel) |cwd_path|
        try std.fs.path.resolve(allocator, &.{ cwd_path, expanded })
    else
        try std.fs.path.resolve(allocator, &.{expanded});
    defer allocator.free(lexical_abs);
    const package_location = try definition_core.closure.admittedPackageLocation(
        io,
        lexical_abs,
        "skills",
    );
    const canonical_pkg_root = if (package_location) |pkg|
        try dir.realPathFileAlloc(io, pkg.root, allocator)
    else
        null;
    defer if (canonical_pkg_root) |owned| allocator.free(owned);
    const cwd_for_admit = if (package_location == null and cwd_for_rel == null)
        try dir.realPathFileAlloc(io, ".", allocator)
    else
        null;
    defer if (cwd_for_admit) |owned| allocator.free(owned);
    const location = if (package_location) |pkg|
        definition_core.closure.AdmittedLocation{
            .root = canonical_pkg_root.?,
            .entry = pkg.entry,
        }
    else
        try definition_core.closure.admittedLocation(
            io,
            lexical_abs,
            cwd_for_rel orelse cwd_for_admit.?,
            "skills",
        );
    const cache_dir = try seqCacheDirAlloc(io, dir, allocator, environment);
    defer if (cache_dir) |owned| allocator.free(owned);
    return seq.compiled_plan.load(
        durable_store.Fs.init(io, dir),
        allocator,
        location.root,
        location.entry,
        request,
        Version,
        source_adapter_version,
        .{ .cache_dir = cache_dir },
    );
}

fn seqCacheDirAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]u8 {
    return seq.cache_path.seqSubdirAlloc(io, dir, allocator, environment, "definitions");
}

fn loadExternalInput(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    definition_plan: *const seq.definition.Plan,
    expected_name: []const u8,
    specs: []const []const u8,
) !seq.external_input.Relation {
    if (specs.len != 1) return error.ExpectedOneExternalInput;
    const separator = std.mem.indexOfScalar(u8, specs[0], '=') orelse
        return error.InvalidInputBinding;
    if (separator == 0 or separator + 1 >= specs[0].len) {
        return error.InvalidInputBinding;
    }
    const name = specs[0][0..separator];
    const source = specs[0][separator + 1 ..];
    if (!std.mem.eql(u8, name, expected_name)) {
        return error.ExternalInputProgramMismatch;
    }
    if (!std.mem.eql(u8, source, "-")) {
        return seq.external_input.loadFile(
            durable_store.Fs.init(io, dir),
            allocator,
            definition_plan,
            name,
            source,
        );
    }
    const input = findInput(definition_plan.inputs, name) orelse
        return error.UnknownExternalInput;
    const max_bytes = @min(
        input.max_bytes,
        definition_plan.bounds.max_input_bytes,
    );
    var stdin_reader = std.Io.File.stdin().reader(io, &.{});
    const bytes = try stdin_reader.interface.allocRemaining(
        allocator,
        .limited(max_bytes),
    );
    defer allocator.free(bytes);
    return seq.external_input.parseBytes(
        allocator,
        definition_plan,
        name,
        bytes,
    );
}

fn bindParameters(
    allocator: std.mem.Allocator,
    declarations: *const definition_core.parameters.Declarations,
    specs: []const []const u8,
) !definition_core.parameters.Bindings {
    const inputs = try allocator.alloc(
        definition_core.parameters.Input,
        specs.len,
    );
    defer allocator.free(inputs);
    for (specs, 0..) |spec, index| {
        const separator = std.mem.indexOfScalar(u8, spec, '=') orelse
            return error.InvalidParameterBinding;
        if (separator == 0) {
            return error.InvalidParameterBinding;
        }
        inputs[index] = .{
            .name = spec[0..separator],
            .raw_value = spec[separator + 1 ..],
        };
    }
    return definition_core.parameters.bind(allocator, declarations, inputs);
}

fn emitCapabilities(io: std.Io, argv: []const []const u8) !u8 {
    var format: Format = .json;
    var format_seen = false;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        if (!std.mem.eql(u8, argv[index], "--format")) {
            return error.UnknownOption;
        }
        index += 1;
        if (index >= argv.len) return error.MissingOptionValue;
        if (format_seen) return error.DuplicateFormatOption;
        format_seen = true;
        format = try Format.parse(argv[index]);
    }
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    if (format == .text) {
        try stdout_writer.interface.print(
            "Seq {s}\nABI: {s}\n",
            .{ Version, seq.definition.abi },
        );
        return 0;
    }
    try stdout_writer.interface.print(
        "{{\"schema\":\"seq-capabilities/v1\",\"version\":\"{s}\"," ++
            "\"observation_abis\":[\"{s}\"],\"source_adapters\":" ++
            "[\"codex-rollout-jsonl/v1\"," ++
            "\"pi-session-jsonl/v1\"," ++
            "\"claude-code-transcript-jsonl/v1\"," ++
            "\"antigravity-transcript-jsonl/v1\"," ++
            "\"opencode-prompt-history-jsonl/v1\"," ++
            "\"immutable-relation-json/v1\"]," ++
            "\"source_encodings\":[\"jsonl\",\"jsonl.zst\"],\"operators\":[",
        .{ Version, seq.definition.abi },
    );
    var first = true;
    for (std.enums.values(seq.definition.Operator)) |operator| {
        if (!seq.plan.supports(operator)) continue;
        if (!first) try stdout_writer.interface.writeByte(',');
        first = false;
        try stdout_writer.interface.writeAll("{\"id\":");
        try writeString(&stdout_writer.interface, operator.id());
        try stdout_writer.interface.print(
            ",\"version\":{d}}}",
            .{operator.version()},
        );
    }
    try stdout_writer.interface.print(
        "],\"expression_operators\":[\"text-prefix\",\"text-suffix\",\"text-len\"]," ++
            "\"renderers\":[\"json\"],\"cache_format\":{d}," ++
            "\"limits\":{{\"max_output_cells\":{d}}}," ++
            "\"result_schemas\":[\"seq-capabilities/v1\"," ++
            "\"seq-command-error/v1\"," ++
            "\"seq-definition-check-result/v1\"," ++
            "\"seq-definition-description/v1\"," ++
            "\"seq-index-result/v1\"," ++
            "\"seq-observation-plan/v1\"," ++
            "\"seq-observation-result/v2\"],\"authority_granted\":false}}\n",
        .{ definition_core.cache.format_version, max_output_cells },
    );
    return 0;
}

fn writeCompileStats(
    writer: *std.Io.Writer,
    stats: definition_core.result.CompileStats,
) !void {
    try writer.print(
        "{{\"cache_hit\":{},\"cache_write_failed\":{}," ++
            "\"compile_ns\":{d},\"closure_files\":{d}," ++
            "\"closure_bytes\":{d}}}",
        .{
            stats.cache_hit,
            stats.cache_write_failed,
            stats.compile_ns,
            stats.closure_files,
            stats.closure_bytes,
        },
    );
}

fn emitCommandError(io: std.Io, err: anyerror) !void {
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    stdout_writer.interface.writeAll(
        "{\"schema\":\"seq-command-error/v1\",\"code\":",
    ) catch |write_err| return stdout_writer.err orelse write_err;
    writeString(&stdout_writer.interface, @errorName(err)) catch |write_err|
        return stdout_writer.err orelse write_err;
    stdout_writer.interface.writeAll(
        ",\"authority_granted\":false}\n",
    ) catch |write_err| return stdout_writer.err orelse write_err;
}

fn emitSourceError(
    io: std.Io,
    allocator: std.mem.Allocator,
    err: anyerror,
    diagnostic: *const seq.native.SourceDiagnostic,
) !void {
    var document: std.Io.Writer.Allocating = .init(allocator);
    defer document.deinit();
    writeSourceError(&document.writer, err, diagnostic) catch |render_err| switch (render_err) {
        error.InvalidUtf8 => return emitCommandError(io, err),
        else => return render_err,
    };
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    stdout_writer.interface.writeAll(document.written()) catch |write_err|
        return stdout_writer.err orelse write_err;
}

fn writeSourceError(
    writer: *std.Io.Writer,
    err: anyerror,
    diagnostic: *const seq.native.SourceDiagnostic,
) !void {
    try writer.writeAll("{\"schema\":\"seq-command-error/v1\",\"code\":");
    try writeString(writer, @errorName(err));
    try writer.writeAll(",\"path\":");
    try writeString(writer, diagnostic.path.?);
    try writer.print(",\"warning_count\":{d},\"message\":", .{diagnostic.warning_count});
    try writeString(writer, diagnostic.message.?);
    try writer.writeAll(",\"authority_granted\":false}\n");
}

fn findProjection(
    projections: []const seq.definition.Projection,
    name: []const u8,
) ?*const seq.definition.Projection {
    for (projections) |*projection| {
        if (std.mem.eql(u8, projection.name, name)) return projection;
    }
    return null;
}

fn findInput(
    inputs: []const seq.definition.ExternalInput,
    name: []const u8,
) ?seq.definition.ExternalInput {
    for (inputs) |input| {
        if (std.mem.eql(u8, input.name, name)) return input;
    }
    return null;
}

fn selectorAllowed(
    plan: *const seq.definition.Plan,
    selector: seq.definition.Selector,
) bool {
    const bit = @as(u8, 1) << @intCast(@backingInt(selector));
    return (plan.selector_mask & bit) != 0;
}

fn writeString(writer: *std.Io.Writer, value: []const u8) !void {
    try definition_core.canonical_json.writeCanonicalString(writer, value);
}

fn monotonicNanoseconds(io: std.Io) i128 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn elapsedNanoseconds(io: std.Io, start: i128) u64 {
    const finish = monotonicNanoseconds(io);
    if (finish <= start) return 0;
    return std.math.cast(u64, finish - start) orelse std.math.maxInt(u64);
}

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    try stdout_writer.interface.writeAll(bytes);
}

fn isClosedPipe(err: anyerror) bool {
    return err == error.BrokenPipe;
}

fn isHelp(token: []const u8) bool {
    return std.mem.eql(u8, token, "-h") or
        std.mem.eql(u8, token, "--help");
}

fn isOnlyHelp(argv: []const []const u8) bool {
    return argv.len == 1 and isHelp(argv[0]);
}

fn isVersion(token: []const u8) bool {
    return std.mem.eql(u8, token, "-V") or
        std.mem.eql(u8, token, "--version");
}

fn isHostSequenceInvocation(argv: []const []const u8) bool {
    if (!std.process.can_replace or argv.len == 0) return false;
    const first = argv[0];
    if (isHostSequenceOperand(first)) return true;
    inline for (.{ "-f", "-s", "-t", "-w" }) |option| {
        if (std.mem.startsWith(u8, first, option)) return true;
    }
    inline for (.{ "--format", "--separator", "--equal-width" }) |option| {
        if (std.mem.eql(u8, first, option) or
            (std.mem.startsWith(u8, first, option) and
                first.len > option.len and first[option.len] == '='))
        {
            return true;
        }
    }
    return false;
}

fn isHostSequenceOperand(raw: []const u8) bool {
    if (raw.len == 0) return false;
    const offset: usize = if (raw[0] == '+' or raw[0] == '-') 1 else 0;
    if (offset == raw.len) return false;
    return std.ascii.isDigit(raw[offset]) or raw[offset] == '.';
}

test "native cache version matches the shipped seq version" {
    try std.testing.expectEqualStrings(Version, (seq.native.Options{}).seq_version);
    const current = seq.session_index.indexCacheKey((seq.native.Options{}).seq_version, "/", null);
    const other = seq.session_index.indexCacheKey(Version ++ "-other", "/", null);
    try std.testing.expect(!std.mem.eql(u8, &current, &other));
}

test "final command surface contains no skill or artifact commands" {
    try std.testing.expect(
        std.mem.indexOf(u8, Help, "skill-decision-audit") == null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, Help, "execution-policy-compile") == null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, Help, "definition check") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, Help, "observe") != null);
}

test "host numeric seq syntax is disjoint from the product command surface" {
    try std.testing.expect(isHostSequenceInvocation(&.{"1"}));
    try std.testing.expect(isHostSequenceInvocation(&.{ "-1", "1" }));
    try std.testing.expect(isHostSequenceInvocation(&.{ "-w", "1", "9" }));
    try std.testing.expect(isHostSequenceInvocation(&.{
        "--format=%02g",
        "1",
        "9",
    }));
    try std.testing.expect(!isHostSequenceInvocation(&.{"version"}));
    try std.testing.expect(!isHostSequenceInvocation(&.{"sessions"}));
    try std.testing.expect(!isHostSequenceInvocation(&.{"--help"}));
    try std.testing.expect(!isHostSequenceInvocation(&.{"--future"}));
}

test "observe parser accepts explicit definition selectors and parameters" {
    var args = try parseObserveArgs(std.testing.io, std.testing.allocator, &.{
        "--definition",
        "observation.json",
        "--projection",
        "rows",
        "--path",
        "rollout.jsonl",
        "--param",
        "needle=failure",
        "--format",
        "json",
    });
    defer args.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("rows", args.projection);
    try std.testing.expectEqualStrings(
        "rollout.jsonl",
        args.selectors.path.?,
    );
    try std.testing.expectEqual(@as(usize, 1), args.parameter_specs.len);
}

test "explicit empty string parameters remain distinct from missing bindings" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"excluded":{"type":"string","required":true},"count":{"type":"integer","default":1}}
    , .{});
    defer parsed.deinit();
    var declarations = try definition_core.parameters.compile(allocator, parsed.value);
    defer declarations.deinit(allocator);
    var bindings = try bindParameters(allocator, &declarations, &.{"excluded="});
    defer bindings.deinit(allocator);
    try std.testing.expectEqualStrings("", bindings.find("excluded").?.value.string);
    try std.testing.expectError(
        error.MissingParameter,
        bindParameters(allocator, &declarations, &.{}),
    );
    try std.testing.expectError(
        error.InvalidParameterBinding,
        bindParameters(allocator, &declarations, &.{"excluded"}),
    );
    try std.testing.expectError(
        error.InvalidParameterBinding,
        bindParameters(allocator, &declarations, &.{"=value"}),
    );
    try std.testing.expectError(
        error.InvalidInteger,
        bindParameters(allocator, &declarations, &.{ "excluded=", "count=" }),
    );
}

test "aggregate input reservation admits the exact bound and rejects before overcommit" {
    var reserved: usize = 0;
    try reserveInputBytes(&reserved, 7, 14);
    try reserveInputBytes(&reserved, 7, 14);
    try std.testing.expectEqual(14, reserved);
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        reserveInputBytes(&reserved, 1, 14),
    );
    try std.testing.expectEqual(14, reserved);
    try reserveInputBytes(&reserved, 0, 14);
    var large: usize = std.math.maxInt(usize) - 1;
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        reserveInputBytes(&large, 2, std.math.maxInt(usize)),
    );
}

test "source metadata identity binds the modification time independently of bytes" {
    var first = SourceMetadataHasher{};
    first.add("/session.jsonl", 10, .{});
    var same = SourceMetadataHasher{};
    same.add("/session.jsonl", 10, .{});
    var changed = SourceMetadataHasher{};
    changed.add("/session.jsonl", 11, .{});
    try std.testing.expectEqualStrings(&first.digest(), &same.digest());
    try std.testing.expect(!std.mem.eql(u8, &first.digest(), &changed.digest()));
    var sidecar = SourceMetadataHasher{};
    sidecar.add("/session.jsonl", 10, .{ .claude = 12 });
    try std.testing.expect(!std.mem.eql(u8, &first.digest(), &sidecar.digest()));
    var agy_sub = SourceMetadataHasher{};
    agy_sub.add("/session.jsonl", 10, .{ .agy_subagent = 12 });
    try std.testing.expect(!std.mem.eql(u8, &first.digest(), &agy_sub.digest()));
    try std.testing.expect(!std.mem.eql(u8, &sidecar.digest(), &agy_sub.digest()));
    var agy_ann = SourceMetadataHasher{};
    agy_ann.add("/session.jsonl", 10, .{ .agy_annotation = 12 });
    try std.testing.expect(!std.mem.eql(u8, &first.digest(), &agy_ann.digest()));
    try std.testing.expect(!std.mem.eql(u8, &agy_sub.digest(), &agy_ann.digest()));
    var agy_child = SourceMetadataHasher{};
    agy_child.add("/session.jsonl", 10, .{
        .agy_child_sidecars_mtime = "sha256:".* ++ @as([64]u8, @splat('a')),
    });
    try std.testing.expect(!std.mem.eql(u8, &first.digest(), &agy_child.digest()));
    try std.testing.expect(!std.mem.eql(u8, &agy_ann.digest(), &agy_child.digest()));
    var agy_anc = SourceMetadataHasher{};
    agy_anc.add("/session.jsonl", 10, .{
        .agy_ancestry_mtime = "sha256:".* ++ @as([64]u8, @splat('b')),
    });
    try std.testing.expect(!std.mem.eql(u8, &first.digest(), &agy_anc.digest()));
    try std.testing.expect(!std.mem.eql(u8, &agy_child.digest(), &agy_anc.digest()));
}

fn testObservation(selectors: seq.native.Options) ObserveArgs {
    return .{
        .definition_path = "definition.json",
        .projection = "rows",
        .selectors = selectors,
        .input_specs = &.{},
        .parameter_specs = &.{},
        .format = .json,
    };
}

test "graph discovery normalizes selectors and unions an explicit file with lineage candidates" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/ancestor.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.jsonl", .data = "{}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    var args = testObservation(.{
        .path = "./outside.jsonl",
        .root = "~/sessions",
        .repo = ".",
        .environment = &environment,
    });
    var normalized = try ObservationPaths.init(allocator, io, tmp.dir, &args.selectors);
    defer normalized.deinit(allocator);
    const selected = try std.fs.path.join(allocator, &.{ root, "outside.jsonl" });
    defer allocator.free(selected);
    const session_root = try std.fs.path.join(allocator, &.{ root, "sessions" });
    defer allocator.free(session_root);
    try std.testing.expectEqualStrings(selected, args.selectors.path.?);
    try std.testing.expectEqualStrings(session_root, args.selectors.root.?);
    try std.testing.expectEqualStrings(".", args.selectors.repo.?);
    try std.testing.expect(args.selectors.repo_matcher == null);
    try args.bindRepoMatcher(allocator, io, tmp.dir);
    defer args.deinit(allocator);
    try std.testing.expect(args.selectors.repo_matcher != null);
    try std.testing.expectEqualStrings(root, args.selectors.repo.?);
    var paths = try testGraphPaths(allocator, io, tmp.dir, &args, false);
    defer seq.native.freePaths(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 2), paths.items.len);
    try std.testing.expectEqualStrings("ancestor.jsonl", std.fs.path.basename(paths.items[0]));
    try std.testing.expectEqualStrings(selected, paths.items[1]);
    var selected_inside = args;
    selected_inside.selectors.path = paths.items[0];
    var deduplicated = try testGraphPaths(allocator, io, tmp.dir, &selected_inside, false);
    defer seq.native.freePaths(allocator, &deduplicated);
    try std.testing.expectEqual(@as(usize, 1), deduplicated.items.len);
    try std.testing.expectEqualStrings(paths.items[0], deduplicated.items[0]);
}

test "graph discovery keeps an explicit file when the default corpus is absent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "pi.jsonl", .data = "{}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    var args = testObservation(.{ .path = "pi.jsonl", .environment = &environment });
    var normalized = try ObservationPaths.init(allocator, io, tmp.dir, &args.selectors);
    defer normalized.deinit(allocator);
    var paths = try testGraphPaths(allocator, io, tmp.dir, &args, false);
    defer seq.native.freePaths(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings(args.selectors.path.?, paths.items[0]);
}

test "an outside explicit file excludes default corpus while an inside file retains lineage" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".codex/sessions");
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/one.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/two.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pi.jsonl", .data = "{}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    var outside = testObservation(.{ .path = "pi.jsonl", .environment = &environment });
    var outside_paths = try ObservationPaths.init(allocator, io, tmp.dir, &outside.selectors);
    defer outside_paths.deinit(allocator);
    var selected = try testGraphPaths(allocator, io, tmp.dir, &outside, false);
    defer seq.native.freePaths(allocator, &selected);
    try std.testing.expectEqual(@as(usize, 1), selected.items.len);
    try std.testing.expectEqualStrings(outside.selectors.path.?, selected.items[0]);
    var inside = testObservation(.{
        .path = ".codex/sessions/one.jsonl",
        .environment = &environment,
    });
    var inside_paths = try ObservationPaths.init(allocator, io, tmp.dir, &inside.selectors);
    defer inside_paths.deinit(allocator);
    var lineage = try testGraphPaths(allocator, io, tmp.dir, &inside, false);
    defer seq.native.freePaths(allocator, &lineage);
    try std.testing.expectEqual(@as(usize, 2), lineage.items.len);
    try std.testing.expectEqualStrings(inside.selectors.path.?, lineage.items[0]);
    try std.testing.expectEqualStrings("two.jsonl", std.fs.path.basename(lineage.items[1]));
    var single_source = try testGraphPaths(allocator, io, tmp.dir, &inside, true);
    defer seq.native.freePaths(allocator, &single_source);
    try std.testing.expectEqual(@as(usize, 1), single_source.items.len);
    try std.testing.expectEqualStrings(inside.selectors.path.?, single_source.items[0]);
}

test "selected parser warnings qualify observation completeness" {
    try std.testing.expectEqual(
        @as(usize, 0),
        observationLimitations(0, false).len,
    );
    const limitations = observationLimitations(1, false);
    try std.testing.expectEqual(@as(usize, 1), limitations.len);
    try std.testing.expectEqualStrings(
        "selected corpus contains parser warnings; evidence may be incomplete",
        limitations[0],
    );
    const bounded = observationLimitations(0, true);
    try std.testing.expectEqual(@as(usize, 1), bounded.len);
    try std.testing.expectEqualStrings(
        "projection is definition-bounded; additional matching evidence may be omitted",
        bounded[0],
    );
}

const SessionFixture = struct {
    sessions: []DiscoveredSession,
    names: [][20]u8,
    indices: std.StringHashMap(usize),

    fn init(count: usize) !SessionFixture {
        const allocator = std.testing.allocator;
        const sessions = try allocator.alloc(DiscoveredSession, count);
        errdefer allocator.free(sessions);
        const names = try allocator.alloc([20]u8, count);
        errdefer allocator.free(names);
        var indices = std.StringHashMap(usize).init(allocator);
        errdefer indices.deinit();
        for (sessions, names, 0..) |*session, *name, index| {
            session.* = .{ .path_index = index, .identity = .{
                .session_id = try std.fmt.bufPrint(name, "session-{d}", .{index}),
                .parent_session_id = null,
                .bytes_read = 0,
                .file_size = 0,
            } };
            try indexDiscoveredSession(&indices, session.*, index);
        }
        for (sessions, 0..) |*session, index| {
            if (index + 1 < count) {
                session.identity.parent_session_id = sessions[index + 1].identity.session_id;
            }
        }
        return .{ .sessions = sessions, .names = names, .indices = indices };
    }

    fn deinit(self: *SessionFixture) void {
        self.indices.deinit();
        std.testing.allocator.free(self.names);
        std.testing.allocator.free(self.sessions);
    }

    fn closure(
        self: *const SessionFixture,
        session_id: ?[]const u8,
        path: ?[]const u8,
        paths: []const []const u8,
    ) ![]bool {
        return sessionSelectionClosure(
            std.testing.allocator,
            self.sessions,
            &self.indices,
            session_id,
            path,
            paths,
            false,
        );
    }
};

test "duplicate discovered session ids stay rejected" {
    var fixture = try SessionFixture.init(2);
    defer fixture.deinit();
    try std.testing.expectError(
        error.DuplicateObservationLineageNode,
        indexDiscoveredSession(&fixture.indices, fixture.sessions[0], 1),
    );
    try std.testing.expectEqual(0, fixture.indices.get("session-0").?);
}

test "selection follows worker control and reads every selected worker history ancestor" {
    var fixture = try SessionFixture.init(6);
    defer fixture.deinit();
    for (fixture.sessions) |*session| session.identity.parent_session_id = null;
    fixture.sessions[1].identity.parent_session_id = fixture.sessions[3].identity.session_id;
    fixture.sessions[2].identity.parent_session_id = fixture.sessions[1].identity.session_id;
    fixture.sessions[2].identity.control_parent_session_id =
        fixture.sessions[0].identity.session_id;
    fixture.sessions[4].identity.parent_session_id = fixture.sessions[1].identity.session_id;
    fixture.sessions[5].identity.parent_session_id = fixture.sessions[2].identity.session_id;
    const paths: []const []const u8 = &.{ "x", "y", "child", "ancestor", "unrelated", "worker" };
    const selected = try fixture.closure(fixture.sessions[0].identity.session_id, null, paths);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true, false, true }, selected);
    const child = try fixture.closure(null, "child", paths);
    defer std.testing.allocator.free(child);
    try std.testing.expectEqualSlices(bool, &.{ false, true, true, true, false, true }, child);
}

test "selection includes chains of any depth without the call stack" {
    var fixture = try SessionFixture.init(16_384);
    defer fixture.deinit();
    const descendants = try fixture.closure("session-16383", null, &.{});
    defer std.testing.allocator.free(descendants);
    for (descendants) |needed| try std.testing.expect(needed);
    const ancestors = try fixture.closure("session-0", null, &.{});
    defer std.testing.allocator.free(ancestors);
    for (ancestors) |needed| try std.testing.expect(needed);
}

test "selection walks terminate on control and history cycles without failing" {
    var fixture = try SessionFixture.init(4);
    defer fixture.deinit();
    for (fixture.sessions) |*session| session.identity.parent_session_id = null;
    fixture.sessions[0].identity.control_parent_session_id =
        fixture.sessions[1].identity.session_id;
    fixture.sessions[1].identity.control_parent_session_id =
        fixture.sessions[0].identity.session_id;
    fixture.sessions[2].identity.parent_session_id = fixture.sessions[3].identity.session_id;
    fixture.sessions[3].identity.parent_session_id = fixture.sessions[2].identity.session_id;
    const control = try fixture.closure(fixture.sessions[0].identity.session_id, null, &.{});
    defer std.testing.allocator.free(control);
    try std.testing.expectEqualSlices(bool, &.{ true, true, false, false }, control);
    const history = try fixture.closure(fixture.sessions[2].identity.session_id, null, &.{});
    defer std.testing.allocator.free(history);
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, true }, history);
}

test "discovery seed preserves lineage conflicts and leaves token coverage unknown" {
    var retained = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer retained.deinit();
    var values: std.ArrayList(seq.execution.Value) = .empty;
    defer values.deinit(std.testing.allocator);
    const fields = [_]u16{
        try seq.physical.Relation.sessions.fieldIndex("parent_session_id"),
        try seq.physical.Relation.sessions.fieldIndex("control_parent_session_id"),
        try seq.physical.Relation.sessions.fieldIndex("lineage_conflict"),
        try seq.physical.Relation.sessions.fieldIndex("token_usage_observation_count"),
    };
    try appendDiscoveredSession(
        std.testing.allocator,
        retained.allocator(),
        &values,
        &fields,
        "child.jsonl",
        .{
            .session_id = @constCast("child"),
            .parent_session_id = @constCast("history"),
            .control_parent_session_id = @constCast("controller"),
            .lineage_conflict = true,
            .bytes_read = 10,
            .file_size = 100,
        },
    );
    try std.testing.expectEqualStrings("history", values.items[0].string);
    try std.testing.expectEqualStrings("controller", values.items[1].string);
    try std.testing.expect(values.items[2].boolean);
    try std.testing.expect(values.items[3] == .null);
}

fn streamingPlainTask(dir: std.Io.Dir, path: []const u8) StreamingParseTask {
    return .{
        .io = std.testing.io,
        .dir = dir,
        .path = path,
        .relation = .sessions,
        .options = .{ .max_input_bytes = 4096, .as_of_ns = 0 },
        .reserved_bytes = 4096,
        .repo = null,
    };
}

test "streaming source event parses retain only requested payload and raw JSON" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const record =
        \\{"type":"session_meta","payload":{"id":"s"}}
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "s.jsonl", .data = record });
    var task = streamingPlainTask(tmp.dir, "s.jsonl");
    task.relation = .source_events;
    var stages: [1]seq.plan.Stage = undefined;
    var plans: seq.compiled_plan.PlanSet = undefined;
    plans.native_plan.stages = &stages;
    var graph: GraphObservationContext = undefined;
    graph.plans = &plans;
    var schedule: seq.relation_graph.StreamingLineagePlan = undefined;
    schedule.scan_stage = 0;
    var indices = [_]u16{ 0, 1, 11, 7, 8 };
    for ([_]usize{ 3, 4, 5, 0 }) |count| {
        stages[0].operation = .{ .scan = .{
            .relation = task.relation,
            .field_indices = indices[0..count],
        } };
        task.partitioner = if (count == 0) null else .{ .graph = &graph, .schedule = schedule };
        var selected = try task.parse(allocator, task.options.max_input_bytes);
        defer discardSelected(allocator, &selected);
        const rows = selected.parsed.?.trace.occurrences.items;
        try std.testing.expectEqual(1, rows.len);
        try std.testing.expectEqual(count != 3, rows[0].payload_json != null);
        try std.testing.expectEqual(count == 0 or count == 5, rows[0].raw_json != null);
    }
}

test "failed first parse joins and releases prefetched successful results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const record =
        \\{"type":"session_meta","payload":{"id":"session-prefetch"}}
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.jsonl", .data = record });
    const padding: [8192]u8 = @splat(' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.jsonl", .data = &padding });
    var tasks = [_]StreamingParseTask{
        streamingPlainTask(tmp.dir, "a.jsonl"),
        streamingPlainTask(tmp.dir, "b.jsonl"),
    };
    var state: StreamingGraphState = undefined;
    var reducer: seq.relation_graph.StreamingLineageReducer = undefined;
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        runStreamingParseTasks(std.testing.allocator, &state, &tasks, &reducer),
    );
}

test "plain streaming keeps three parses in flight whatever their size" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][]const u8{ "a.jsonl", "b.jsonl", "c.jsonl", "d.jsonl" };
    var tasks: [names.len]StreamingParseTask = undefined;
    for (names, &tasks) |name, *task| {
        const file = try tmp.dir.createFile(std.testing.io, name, .{});
        defer file.close(std.testing.io);
        try file.setLength(std.testing.io, 1 << 30);
        task.* = streamingPlainTask(tmp.dir, name);
    }
    var state: StreamingGraphState = undefined;
    var reducer: seq.relation_graph.StreamingLineageReducer = undefined;
    var step = StreamingStep{
        .allocator = std.testing.allocator,
        .state = &state,
        .tasks = &tasks,
        .reducer = &reducer,
        .has_compressed = false,
    };
    const window = try step.window(0, names.len, 512 << 20);
    try std.testing.expectEqual(3, window.transcripts.count);
}

test "streaming reservations let growth borrow only unreserved budget" {
    var metrics = PhysicalMetrics{};
    var reservations = StreamingReservations{ .bound = 25, .unconsumed = 20 };
    try reservations.admit(&metrics, 10, 14);
    try reservations.admit(&metrics, 10, 11);
    try std.testing.expectEqual(25, metrics.corpus_bytes);
    try std.testing.expectEqual(0, reservations.unconsumed);
    var held_metrics = PhysicalMetrics{};
    var held = StreamingReservations{ .bound = 25, .unconsumed = 20 };
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        held.admit(&held_metrics, 10, 16),
    );
    var skipped_metrics = PhysicalMetrics{};
    var skipped = StreamingReservations{ .bound = 25, .unconsumed = 20 };
    try skipped.admit(&skipped_metrics, 10, 0);
    try skipped.admit(&skipped_metrics, 10, 25);
    try std.testing.expectEqual(25, skipped_metrics.corpus_bytes);
    var sequential_metrics = PhysicalMetrics{};
    var sequential = StreamingReservations{ .bound = 30, .unconsumed = 20 };
    try std.testing.expectEqual(20, sequential.readLimit(&sequential_metrics, 10));
    try sequential.admit(&sequential_metrics, 10, 12);
    try std.testing.expectEqual(18, sequential.readLimit(&sequential_metrics, 10));
    try std.testing.expectEqual(8, sequential.readLimit(&sequential_metrics, 0));
}

fn runGrownTask(
    path: []const u8,
    reserved: usize,
    spare: usize,
) !seq.trace_adapter.SelectedParse {
    var tasks = [_]StreamingParseTask{.{
        .io = std.testing.io,
        .dir = std.Io.Dir.cwd(),
        .path = path,
        .relation = .sessions,
        .options = .{ .max_input_bytes = reserved, .as_of_ns = 0 },
        .reserved_bytes = reserved,
        .repo = null,
    }};
    shareSpareBudget(&tasks, reserved + spare, reserved);
    return tasks[0].parse(std.testing.allocator, tasks[0].options.max_input_bytes);
}

test "a session that grows after discovery reads into spare budget on the production path" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"growing\"}}\n" ++
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":null}}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "growing.jsonl", .data = source });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "growing.jsonl", allocator);
    defer allocator.free(path);
    const discovered = source.len - 20;
    var within = try runGrownTask(path, discovered, 20);
    defer discardSelected(allocator, &within);
    try std.testing.expectEqual(source.len, within.parsed.?.metrics.bytes_read);
    const beyond = runGrownTask(path, discovered, 19);
    try std.testing.expectError(error.ObservationInputByteBoundExceeded, beyond);
}

fn exerciseRetainedGraphResultFailure(allocator: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const graph: GraphObservationContext = .{
        .io = std.testing.io,
        .dir = std.Io.Dir.cwd(),
        .allocator = allocator,
        .arena = &arena,
        .table_allocator = std.testing.allocator,
        .args = undefined,
        .plans = undefined,
        .bindings = undefined,
        .programs = undefined,
    };
    const source = try std.testing.allocator.alloc(seq.execution.Value, 1);
    source[0] = .{ .integer = 42 };
    const result = try graph.retainResult(
        .{ .table = .{ .values = source, .width = 1 }, .source_rows = 1, .materialized_rows = 1 },
        .{},
        @as([71]u8, @splat('0')),
    );
    try std.testing.expectEqual(42, result.result.values[0].integer);
    try std.testing.expectEqual(1, result.result.row_count);
}

test "graph result retention releases the source table on every allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseRetainedGraphResultFailure,
        .{},
    );
}

test "command diagnostics preserve supplied I/O failure identity" {
    const Failure = struct {
        failure: std.Io.File.WritePositionalError,
        calls: usize = 0,

        fn write(
            userdata: ?*anyopaque,
            _: std.Io.File,
            _: []const u8,
            _: []const []const u8,
            _: usize,
            _: u64,
        ) std.Io.File.WritePositionalError!usize {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.calls += 1;
            return self.failure;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.fileWritePositional = Failure.write;
    const failures = [_]std.Io.File.WritePositionalError{
        error.BrokenPipe, error.AccessDenied, error.Canceled,
    };
    for (failures) |failure| {
        var witness: Failure = .{ .failure = failure };
        const io: std.Io = .{ .userdata = &witness, .vtable = &vtable };
        try std.testing.expectError(failure, emitCommandError(io, error.UnknownCommand));
        try std.testing.expectEqual(1, witness.calls);
        try std.testing.expectEqual(failure == error.BrokenPipe, isClosedPipe(failure));
    }
}

fn testGraphPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: *const ObserveArgs,
    physical_selection: bool,
) !std.ArrayList([]u8) {
    var family = seq.native.DiscoveryReads{};
    return resolveGraphPaths(allocator, io, dir, args, physical_selection, &family, null);
}

const ClaudeLimitationCounts = struct {
    inline_sidechain_records: usize = 0,
    unlocated_spawn_count: usize = 0,
    worker_parent_unread: usize = 0,
    worker_parent_missing: usize = 0,
    workflow_journals_excluded: usize = 0,

    fn add(self: *ClaudeLimitationCounts, file: seq.trace_adapter.ClaudeLimitations) !void {
        self.inline_sidechain_records = std.math.add(
            usize,
            self.inline_sidechain_records,
            file.inline_sidechain_records,
        ) catch return error.ObservationMetricOverflow;
        self.unlocated_spawn_count = std.math.add(
            usize,
            self.unlocated_spawn_count,
            file.unlocated_spawn_count,
        ) catch return error.ObservationMetricOverflow;
        if (file.worker_parent_unread) self.worker_parent_unread += 1;
        if (file.worker_parent_missing) self.worker_parent_missing += 1;
    }

    fn appendLimitations(
        self: ClaudeLimitationCounts,
        allocator: std.mem.Allocator,
        limitations: *std.ArrayList([]const u8),
    ) !void {
        const entries = [_]struct { name: []const u8, count: usize }{
            .{ .name = "claude_inline_sidechain_records", .count = self.inline_sidechain_records },
            .{ .name = "claude_unlocated_spawn_count", .count = self.unlocated_spawn_count },
            .{ .name = "claude_worker_parent_unread", .count = self.worker_parent_unread },
            .{ .name = "claude_worker_parent_missing", .count = self.worker_parent_missing },
            .{
                .name = "claude_workflow_journals_excluded",
                .count = self.workflow_journals_excluded,
            },
        };
        for (entries) |entry| {
            if (entry.count == 0) continue;
            const text = try std.fmt.allocPrint(
                allocator,
                "{s}: {d}",
                .{ entry.name, entry.count },
            );
            try limitations.append(allocator, text);
        }
    }
};

const AntigravityLimitationCounts = struct {
    worker_parent_missing: usize = 0,
    worker_parent_unread: usize = 0,
    root_cwd_unavailable: usize = 0,
    annotation_unreadable: usize = 0,
    summary_db_unavailable: usize = 0,
    summary_db_schema_unsupported: usize = 0,
    artifacts_incomplete: usize = 0,
    workspaces_incomplete: usize = 0,

    fn add(
        self: *AntigravityLimitationCounts,
        file: seq.trace_adapter.AntigravityLimitations,
    ) !void {
        if (file.worker_parent_missing) {
            self.worker_parent_missing = std.math.add(usize, self.worker_parent_missing, 1) catch
                return error.ObservationMetricOverflow;
        }
        if (file.worker_parent_unread) {
            self.worker_parent_unread = std.math.add(usize, self.worker_parent_unread, 1) catch
                return error.ObservationMetricOverflow;
        }
        if (file.annotation_unreadable) {
            self.annotation_unreadable = std.math.add(usize, self.annotation_unreadable, 1) catch
                return error.ObservationMetricOverflow;
        }
        try self.addDiscovery(file);
    }

    fn addDiscovery(
        self: *AntigravityLimitationCounts,
        file: seq.trace_adapter.AntigravityLimitations,
    ) !void {
        if (file.artifacts_incomplete) {
            self.artifacts_incomplete = std.math.add(usize, self.artifacts_incomplete, 1) catch
                return error.ObservationMetricOverflow;
        }
        if (file.workspaces_incomplete) {
            self.workspaces_incomplete = std.math.add(usize, self.workspaces_incomplete, 1) catch
                return error.ObservationMetricOverflow;
        }
        if (file.summary_db_unavailable) {
            self.summary_db_unavailable = std.math.add(usize, self.summary_db_unavailable, 1) catch
                return error.ObservationMetricOverflow;
        }
        if (file.summary_db_schema_unsupported) {
            self.summary_db_schema_unsupported = std.math.add(
                usize,
                self.summary_db_schema_unsupported,
                1,
            ) catch return error.ObservationMetricOverflow;
        }
    }

    fn appendLimitations(
        self: AntigravityLimitationCounts,
        allocator: std.mem.Allocator,
        limitations: *std.ArrayList([]const u8),
    ) !void {
        const entries = [_]struct { name: []const u8, count: usize }{
            .{ .name = "antigravity_worker_parent_missing", .count = self.worker_parent_missing },
            .{ .name = "antigravity_worker_parent_unread", .count = self.worker_parent_unread },
            .{ .name = "antigravity_root_cwd_unavailable", .count = self.root_cwd_unavailable },
            .{ .name = "antigravity_annotation_unreadable", .count = self.annotation_unreadable },
            .{ .name = "antigravity_artifacts_incomplete", .count = self.artifacts_incomplete },
            .{ .name = "antigravity_workspaces_incomplete", .count = self.workspaces_incomplete },
            .{ .name = "antigravity_summary_db_unavailable", .count = self.summary_db_unavailable },
            .{
                .name = "antigravity_summary_db_schema_unsupported",
                .count = self.summary_db_schema_unsupported,
            },
        };
        for (entries) |entry| {
            if (entry.count == 0) continue;
            const text = try std.fmt.allocPrint(
                allocator,
                "{s}: {d}",
                .{ entry.name, entry.count },
            );
            try limitations.append(allocator, text);
        }
    }
};

fn noteAntigravityRootCwdUnavailable(
    counts: *AntigravityLimitationCounts,
    repo: ?[]const u8,
    trace: *const seq.trace_adapter.Trace,
) void {
    if (repo == null) return;
    if (trace.source != .antigravity) return;
    if (trace.session.is_external_worker or trace.session.cwd != null) return;
    counts.root_cwd_unavailable +|= 1;
}

fn observationLimitationsAlloc(
    allocator: std.mem.Allocator,
    execution: *const ObservationExecution,
    projection_bounded: bool,
) ![]const []const u8 {
    var limitations: std.ArrayList([]const u8) = .empty;
    try limitations.appendSlice(
        allocator,
        observationLimitations(execution.warning_count, projection_bounded),
    );
    try execution.claude_limitations.appendLimitations(allocator, &limitations);
    try execution.antigravity_limitations.appendLimitations(allocator, &limitations);
    return limitations.items;
}

fn validateDefaultObservationRootUtf8(
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    io: std.Io,
    dir: std.Io.Dir,
) !void {
    if (args.selectors.root != null) return;
    if ((args.selectors.source orelse .codex) == .antigravity or
        args.selectors.sources.antigravity)
    {
        seq.native.validateAntigravityDefaultRootUtf8(
            allocator,
            args.selectors.environment,
            io,
            dir,
        ) catch |err| {
            if (err != error.EnvironmentVariableNotFound or !args.selectors.sources.isMulti()) {
                return err;
            }
            if (!args.selectors.sources.explicit_all) return error.SessionRootUnavailable;
        };
    }
}

fn resolveObservationRootAlloc(
    allocator: std.mem.Allocator,
    args: *const ObserveArgs,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    const source = args.selectors.source orelse .codex;
    return seq.native.resolveSourceRootAlloc(allocator, args.selectors, source, io, dir);
}

fn observesCodexDefaultRoot(args: *const ObserveArgs) bool {
    return args.selectors.root == null and (args.selectors.source orelse .codex) == .codex;
}

fn resolvePhysicalPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: *const ObserveArgs,
    reads: *seq.native.DiscoveryReads,
) !std.ArrayList([]u8) {
    var selectors = args.selectors;
    selectors.session_id = null;
    reads.summary_cache = selectors.antigravity_summary_cache;
    selectors.discovery_reads = reads;
    selectors.row_time_filter = true;
    return seq.native.resolveTargetPaths(allocator, io, dir, selectors, false);
}

test "explicit multi-source votes count distinct weak and strong adapters in either order" {
    const adapters = [_][]const u8{
        seq.trace_adapter.codex_adapter_id,
        seq.trace_adapter.claude_adapter_id,
        seq.trace_adapter.antigravity_adapter_id,
        "pi-session-jsonl/v1",
    };
    for (adapters) |first| {
        for (adapters) |second| {
            for ([_]bool{ false, true }) |weak| {
                var metrics = PhysicalMetrics{ .allow_mixed_adapters = true };
                try metrics.admitVote(first, weak);
                try metrics.admitVote(second, !weak);
                const same = std.mem.eql(u8, first, second);
                const expected = if (same) first else "seq-multi-source/v1";
                try std.testing.expectEqualStrings(expected, metrics.reportedAdapter().?);
            }
        }
    }
}

test "adapter votes: a fallback Codex vote yields only to Claude, in either order" {
    const codex = "codex-rollout-jsonl/v1";
    const others = [_][]const u8{ seq.opencode_adapter.adapter_id, "pi-session-jsonl/v1" };
    for (others) |other| {
        var first = PhysicalMetrics{};
        try first.admitVote(codex, true);
        const mixed = error.MixedPhysicalSourceAdapters;
        try std.testing.expectError(mixed, first.admitVote(other, false));
        var second = PhysicalMetrics{};
        try second.admitVote(other, false);
        try std.testing.expectError(mixed, second.admitVote(codex, true));
    }
    var claude = PhysicalMetrics{};
    try claude.admitVote(codex, true);
    try claude.admitVote(seq.trace_adapter.claude_adapter_id, false);
    const claude_id = seq.trace_adapter.claude_adapter_id;
    try std.testing.expectEqualStrings(claude_id, claude.reportedAdapter().?);
    var alone = PhysicalMetrics{};
    try alone.admitVote(codex, true);
    try std.testing.expectEqualStrings(codex, alone.reportedAdapter().?);

    var agy_then_codex = PhysicalMetrics{};
    try agy_then_codex.admitVote(seq.trace_adapter.antigravity_adapter_id, true);
    try agy_then_codex.admitVote(codex, true);
    try std.testing.expectError(
        error.MixedPhysicalSourceAdapters,
        agy_then_codex.admitVote(seq.trace_adapter.claude_adapter_id, false),
    );
    var codex_then_agy = PhysicalMetrics{};
    try codex_then_agy.admitVote(codex, true);
    try codex_then_agy.admitVote(seq.trace_adapter.antigravity_adapter_id, true);
    try std.testing.expectError(
        error.MixedPhysicalSourceAdapters,
        codex_then_agy.admitVote(seq.trace_adapter.claude_adapter_id, false),
    );
}

test "streaming seed rows take lineage conflicts and token coverage from the body parse" {
    const unset = seq.execution.Value{ .boolean = false };
    var values = [_]seq.execution.Value{ .null, unset, .null, unset };
    var seed = seq.relation_graph.ScanInput{
        .stage_index = 0,
        .table = .{ .values = &values, .width = 2 },
    };
    var state: StreamingGraphState = .{
        .graph = undefined,
        .schedule = undefined,
        .materialized_rows = 0,
        .session_seed = &seed,
        .seed_columns = .{ .usage = 0, .lineage = 1 },
    };
    const task = StreamingParseTask{
        .io = std.testing.io,
        .dir = undefined,
        .path = "worker.jsonl",
        .relation = .sessions,
        .options = .{},
        .reserved_bytes = 0,
        .session_seed_row = 1,
        .repo = null,
    };
    var session = std.mem.zeroInit(seq.trace_adapter.SessionRecord, .{});
    session.lineage_conflict = true;
    session.token_usage_observation_count = 3;
    try state.patchSeed(&task, &session);
    try std.testing.expect(values[0] == .null and !values[1].boolean);
    try std.testing.expectEqual(@as(i64, 3), values[2].integer);
    try std.testing.expect(values[3].boolean);
}

const phase0_sessions_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/phase0-sessions",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan"]},
    \\ "parameters":{},"selectors":["path","root","repo"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"rows"}],
    \\ "projections":{"rows":{"relation":"rows","schema":"test-rows/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":4096}}
;

const phase0_lineage_repo_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/lineage-repo",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["join","scan"]},
    \\ "parameters":{},"selectors":["root","repo"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id","parent_session_id"]},
    \\   {"name":"messages","fields":["session_id","text"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"},
    \\   {"op":"scan","relation":"messages","as":"m"},
    \\   {"op":"join","inputs":["m","m","s"],"as":"out",
    \\    "on":{"kind":"anti","keys":[{"left":"text","right":"text"}],
    \\      "lineage":{"left":"session_id","right":"session_id","node":"session_id",
    \\        "parent":"parent_session_id"}},
    \\    "fields":[{"source":0,"field":"session_id","name":"session_id","type":"string",
    \\      "nullable":false}]}],
    \\ "projections":{"rows":{"relation":"out","schema":"test-rows/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":4096,
    \\   "max_graph_depth":8,"max_graph_nodes":16}}
;

fn setupSymlinkedSkillFixture(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
) ![]u8 {
    try dir.createDirPath(io, "real/skills/pkg/definitions/seq");
    try dir.writeFile(io, .{
        .sub_path = "real/skills/pkg/definitions/manifest.json",
        .data = "{\"schema\":\"definition-manifest/v1\",\"entries\":[\"seq/obs.json\"]}\n",
    });
    try dir.writeFile(io, .{
        .sub_path = "real/skills/pkg/definitions/seq/obs.json",
        .data = phase0_sessions_def,
    });
    try dir.createDirPath(io, "home/.agents");
    try dir.createDirPath(io, "home/.claude");
    try dir.createDirPath(io, "real/cache-root");
    const real_skills = try std.fs.path.join(allocator, &.{ root, "real/skills" });
    defer allocator.free(real_skills);
    const hop1 = try std.fs.path.join(allocator, &.{ root, "home/.agents/skills" });
    defer allocator.free(hop1);
    const cache_target = try std.fs.path.join(allocator, &.{ root, "real/cache-root" });
    defer allocator.free(cache_target);
    const real_def = try std.fs.path.join(
        allocator,
        &.{ real_skills, "pkg/definitions/seq/obs.json" },
    );
    errdefer allocator.free(real_def);
    try dir.symLink(io, real_skills, "home/.agents/skills", .{ .is_directory = true });
    try dir.symLink(io, hop1, "home/.claude/skills", .{ .is_directory = true });
    try dir.symLink(io, cache_target, "cache-link", .{ .is_directory = true });
    try dir.symLink(io, real_def, "leaf-link.json", .{});
    return real_def;
}

test "symlinked parent definition roots canonicalize while leaf symlinks stay rejected" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const real_def = try setupSymlinkedSkillFixture(allocator, io, tmp.dir, root);
    defer allocator.free(real_def);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const home_dir = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home_dir);
    try env.put("HOME", home_dir);
    const cache_via_link = try std.fs.path.join(allocator, &.{ root, "cache-link/new-sub" });
    defer allocator.free(cache_via_link);
    try env.put("SEQ_CACHE_DIR", cache_via_link);
    var canonical_plan = try loadDefinition(io, tmp.dir, allocator, &env, real_def, .{});
    defer canonical_plan.deinit(allocator);
    try std.testing.expect(!canonical_plan.stats.cache_hit);
    const abs_hop1 = try std.fs.path.join(
        allocator,
        &.{ home_dir, ".agents/skills/pkg/definitions/seq/obs.json" },
    );
    defer allocator.free(abs_hop1);
    const paths = [_][]const u8{
        abs_hop1,
        "~/.agents/skills/pkg/definitions/seq/obs.json",
        "~/.claude/skills/pkg/definitions/seq/obs.json",
    };
    for (paths) |symlinked| {
        var loaded = try loadDefinition(io, tmp.dir, allocator, &env, symlinked, .{});
        defer loaded.deinit(allocator);
        try std.testing.expect(loaded.stats.cache_hit);
        try std.testing.expectEqualStrings(
            &canonical_plan.closure.digest,
            &loaded.closure.digest,
        );
    }
    try std.testing.expectError(
        error.SymlinkDefinitionPath,
        loadDefinition(io, tmp.dir, allocator, &env, "leaf-link.json", .{}),
    );
}

test "loadDefinition rejects interior directory symlinks in skills packages and cwd" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const real_def = try setupSymlinkedSkillFixture(allocator, io, tmp.dir, root);
    defer allocator.free(real_def);
    try tmp.dir.createDirPath(io, "outside/seq");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/seq/obs.json", .data = phase0_sessions_def });
    const outside_seq = try std.fs.path.join(allocator, &.{ root, "outside/seq" });
    defer allocator.free(outside_seq);
    try tmp.dir.symLink(
        io,
        outside_seq,
        "real/skills/pkg/definitions/seq-link",
        .{ .is_directory = true },
    );
    try tmp.dir.symLink(io, outside_seq, "sub-link", .{ .is_directory = true });
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const home_dir = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home_dir);
    try env.put("HOME", home_dir);
    const real_interior = try std.fs.path.join(
        allocator,
        &.{ root, "real/skills/pkg/definitions/seq-link/obs.json" },
    );
    defer allocator.free(real_interior);
    for ([_][]const u8{
        real_interior,
        "~/.claude/skills/pkg/definitions/seq-link/obs.json",
        "sub-link/obs.json",
    }) |escaped| {
        try std.testing.expectError(
            error.SymlinkDefinitionPath,
            loadDefinition(io, tmp.dir, allocator, &env, escaped, .{}),
        );
    }
}

test "filtered-out Pi sessions count toward input bytes without casting an adapter vote" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "corpus");
    try tmp.dir.writeFile(io, .{
        .sub_path = "corpus/codex.jsonl",
        .data = "{\"type\":\"session_meta\",\"timestamp\":\"2026-11-01T10:00:00Z\"," ++
            "\"payload\":{\"id\":\"c1\",\"cwd\":\"/repo-a\"}}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "corpus/pi.jsonl",
        .data = "{\"type\":\"session\",\"id\":\"p1\",\"timestamp\":\"2026-11-01T10:00:00Z\"}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_sessions_def });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    const corpus_root = try std.fs.path.join(allocator, &.{ root, "corpus" });
    defer allocator.free(corpus_root);
    var args = testObservation(.{ .root = corpus_root, .repo = "/repo-a", .environment = &env });
    args.projection = "rows";
    const bindings = definition_core.parameters.Bindings{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    var program = try seq.execution.compile(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        &bindings,
        "rows",
    );
    defer program.deinit(allocator);
    const out = try allocator.alloc(seq.execution.Value, 10);
    defer allocator.free(out);
    var exec = try executeObservation(io, tmp.dir, allocator, &args, &plans, &program, out);
    defer exec.deinit(allocator);
    const codex = try tmp.dir.statFile(io, "corpus/codex.jsonl", .{});
    const pi = try tmp.dir.statFile(io, "corpus/pi.jsonl", .{});
    try std.testing.expectEqual(codex.size + pi.size, exec.bytes_read - exec.discovery_bytes_read);
    try std.testing.expectEqual(@as(usize, 1), exec.corpus_sessions);
    try std.testing.expectEqualStrings("codex-rollout-jsonl/v1", exec.corpus_adapter);
}

test "native and observation repo selectors traverse a symlink before its parent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "outside/.git", "repo/.git", "repo/src", "repo/tests", "logs" }) |path| {
        try tmp.dir.createDirPath(io, path);
    }
    try tmp.dir.symLink(io, "../repo/src", "outside/shortcut", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const ids = [_][]const u8{ "wanted", "unrelated" };
    for ([_][]const u8{ "repo/tests", "outside" }, ids) |cwd, id| {
        const data = try std.mem.concat(allocator, u8, &.{
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"", id,
            "\",\"cwd\":\"",                                     base,
            "/",                                                 cwd,
            "\"}}\n",
        });
        defer allocator.free(data);
        const file = try std.fmt.allocPrint(allocator, "logs/{s}.jsonl", .{id});
        defer allocator.free(file);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = data });
    }
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", base);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const selector = "outside/shortcut/..";
    const argv = [_][]const u8{ "--root", "logs", "--repo", "~/" ++ selector };
    _ = try seq.native.run(allocator, &env, .sessions, &argv, &output.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "wanted") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "unrelated") == null);
    var args = testObservation(.{ .root = "logs", .repo = selector, .environment = &env });
    var normalized = try ObservationPaths.init(allocator, io, tmp.dir, &args.selectors);
    defer normalized.deinit(allocator);
    try args.bindRepoMatcher(allocator, io, tmp.dir);
    defer args.deinit(allocator);
    try std.testing.expect(args.selectors.repo_matcher != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_sessions_def });
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    var program = try seq.execution.compile(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer program.deinit(allocator);
    var out: [10]seq.execution.Value = undefined;
    var exec = try executeObservation(io, tmp.dir, allocator, &args, &plans, &program, &out);
    defer exec.deinit(allocator);
    try std.testing.expectEqual(1, exec.result.row_count);
    try std.testing.expectEqualStrings("wanted", exec.result.rows().row(0)[0].string);
}

test "an excluded PI_SESSION_FILE is skipped before any of its bytes are read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "corpus");
    try tmp.dir.writeFile(io, .{
        .sub_path = "corpus/codex.jsonl",
        .data = "{\"type\":\"session_meta\",\"timestamp\":\"2026-11-01T10:00:00Z\"," ++
            "\"payload\":{\"id\":\"c1\",\"cwd\":\"/repo-a\"}}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "corpus/pi.jsonl",
        .data = "{\"type\":\"session\",\"id\":\"p1\",\"timestamp\":\"2026-11-01T10:00:00Z\"}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_sessions_def });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const corpus_root = try std.fs.path.join(allocator, &.{ root, "corpus" });
    defer allocator.free(corpus_root);
    const pi_path = try std.fs.path.join(allocator, &.{ corpus_root, "pi.jsonl" });
    defer allocator.free(pi_path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("PI_SESSION_FILE", pi_path);
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    var selectors = seq.native.Options{
        .root = corpus_root,
        .environment = &env,
        .exclude_current = true,
    };
    selectors.excluded_pi_path = try seq.native.excludedPiPathAlloc(
        allocator,
        selectors,
        io,
        tmp.dir,
    );
    defer allocator.free(selectors.excluded_pi_path.?);
    var args = testObservation(selectors);
    args.projection = "rows";
    const bindings = definition_core.parameters.Bindings{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    var program = try seq.execution.compile(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        &bindings,
        "rows",
    );
    defer program.deinit(allocator);
    const out = try allocator.alloc(seq.execution.Value, 10);
    defer allocator.free(out);
    var exec = try executeObservation(io, tmp.dir, allocator, &args, &plans, &program, out);
    defer exec.deinit(allocator);
    const codex = try tmp.dir.statFile(io, "corpus/codex.jsonl", .{});
    try std.testing.expectEqual(codex.size, exec.bytes_read - exec.discovery_bytes_read);
    try std.testing.expectEqual(@as(usize, 0), exec.discovery_bytes_read);
    try std.testing.expectEqual(@as(usize, 1), exec.files_opened);
    try std.testing.expectEqual(@as(usize, 1), exec.corpus_sessions);
}

test "every spelling of one PI_SESSION_FILE yields identical exclusion bytes and digests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real_dir/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "real_dir/active.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "real_dir", "link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const canonical = try std.fs.path.join(allocator, &.{ base, "real_dir/active.jsonl" });
    defer allocator.free(canonical);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var expected = testObservation(.{ .environment = &env, .exclude_current = true });
    expected.selectors.excluded_pi_path = canonical;
    const spellings = [_][]const u8{
        "link/active.jsonl",
        "link/./active.jsonl",
        "link/sub/../active.jsonl",
        "real_dir/active.jsonl",
    };
    for (spellings) |spelling| {
        const absolute = try std.fs.path.join(allocator, &.{ base, spelling });
        defer allocator.free(absolute);
        for ([_][]const u8{ spelling, absolute }) |value| {
            try env.put("PI_SESSION_FILE", value);
            var args = testObservation(.{ .environment = &env, .exclude_current = true });
            const exclude = seq.native.excludedPiPathAlloc;
            const excluded = (try exclude(allocator, args.selectors, io, tmp.dir)).?;
            defer allocator.free(excluded);
            args.selectors.excluded_pi_path = excluded;
            try std.testing.expectEqualStrings(canonical, excluded);
            const want = expected.selection();
            const have = args.selection();
            try std.testing.expectEqualStrings(&want.exclusionDigest(), &have.exclusionDigest());
            try std.testing.expectEqualStrings(&want.digest(), &have.digest());
        }
    }
}

test "observation skips aliased Pi files before opening explicit paths or scanning a root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pi");
    try tmp.dir.symLink(io, "pi", "linked", .{ .is_directory = true });
    const file = "pi/active.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "invalid transcript" });
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_sessions_def });
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    var program = try seq.execution.compile(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer program.deinit(allocator);
    var out: [10]seq.execution.Value = undefined;
    for ([_][]const u8{ "linked/active.jsonl", "PI/ACTIVE.jsonl" }, 0..) |alias, index| {
        _ = tmp.dir.statFile(io, alias, .{}) catch |err| switch (err) {
            error.FileNotFound => if (index == 1) continue else return err,
            else => return err,
        };
        const cases = [_]seq.native.Options{
            .{ .root = "pi" },
            .{ .path = file },
            .{ .path = alias },
        };
        for (cases, 0..) |options, i| {
            try env.put("PI_SESSION_FILE", if (i == 2) file else alias);
            var args = testObservation(options);
            const selectors = &args.selectors;
            selectors.environment = &env;
            selectors.exclude_current = true;
            var paths = try ObservationPaths.init(allocator, io, tmp.dir, selectors);
            defer paths.deinit(allocator);
            const exclude = seq.native.excludedPiPathAlloc;
            const excluded = try exclude(allocator, selectors.*, io, tmp.dir);
            defer allocator.free(excluded.?);
            selectors.excluded_pi_path = excluded;
            try args.resolveRoots(allocator, io, tmp.dir);
            defer args.deinit(allocator);
            const execute = executeObservation;
            var exec = try execute(io, tmp.dir, allocator, &args, &plans, &program, &out);
            defer exec.deinit(allocator);
            try std.testing.expectEqual(0, exec.files_opened);
            try std.testing.expectEqual(0, exec.bytes_read);
            try std.testing.expectEqual(0, exec.result.row_count);
            var graph = try testGraphPaths(allocator, io, tmp.dir, &args, false);
            defer seq.native.freePaths(allocator, &graph);
            try std.testing.expectEqual(0, graph.items.len);
        }
    }
}

test "an excluded explicit OpenCode prompt history is never opened" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const history = @embedFile("fixtures/opencode/prompt-history.jsonl");
    try tmp.dir.writeFile(io, .{ .sub_path = "prompt-history.jsonl", .data = history });
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_sessions_def });
    const path = try tmp.dir.realPathFileAlloc(io, "prompt-history.jsonl", allocator);
    defer allocator.free(path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var buffer: [64]u8 = undefined;
    const id = try seq.opencode_adapter.sessionId(&buffer, path);
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(history, &hash, .{});
    var corpus = CorpusSetHasher{};
    corpus.add(path, &("sha256:".* ++ std.fmt.bytesToHex(hash, .lower)));
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    var program = try seq.execution.compile(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer program.deinit(allocator);
    const out = try allocator.alloc(seq.execution.Value, 10);
    defer allocator.free(out);
    try tmp.dir.symLink(io, ".", "linked", .{ .is_directory = true });
    const keys = [_][]const u8{
        "PI_SESSION_FILE",        "PI_SESSION_FILE",             "PI_SESSION_ID", "CODEX_THREAD_ID",
        "CLAUDE_CODE_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID",
    };
    for (keys, 0..) |key, index| {
        try env.put(key, switch (index) {
            0 => path,
            1 => "linked/prompt-history.jsonl",
            else => id,
        });
        defer env.clearRetainingCapacity();
        for ([_]bool{ false, true }) |exclude_current| {
            var selectors = seq.native.Options{
                .path = path,
                .environment = &env,
                .exclude_current = exclude_current,
            };
            const exclude = seq.native.excludedPiPathAlloc;
            selectors.excluded_pi_path = try exclude(allocator, selectors, io, tmp.dir);
            defer if (selectors.excluded_pi_path) |excluded| allocator.free(excluded);
            const has_path = selectors.excluded_pi_path != null;
            try std.testing.expectEqual(exclude_current and index < 2, has_path);
            const args = testObservation(selectors);
            var exec = try executeObservation(io, tmp.dir, allocator, &args, &plans, &program, out);
            defer exec.deinit(allocator);
            const expected: usize = if (exclude_current) 0 else 1;
            try std.testing.expectEqual(expected, exec.files_opened);
            try std.testing.expectEqual(expected, exec.corpus_sessions);
            try std.testing.expectEqual(expected * history.len, exec.bytes_read);
            if (!exclude_current) try std.testing.expectEqual(corpus.digest(), exec.corpus_digest);
            try std.testing.expectEqual(exclude_current, exec.result.row_count == 0);
            try std.testing.expectEqual(@as(usize, 0), exec.discovery_bytes_read);
            if (!exclude_current) continue;
            var paths = try testGraphPaths(allocator, io, tmp.dir, &args, false);
            defer seq.native.freePaths(allocator, &paths);
            try std.testing.expectEqual(0, paths.items.len);
        }
    }
}

test "streaming lineage never opens current Pi paths or canonical rollouts for discovery" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const current = "019f9cf9-37b3-7692-9bd6-f479dc16e385";
    const rollout = "corpus/rollout-2026-07-25T22-50-06-" ++ current ++ ".jsonl";
    const workflow = "corpus/" ++ current ++ "/subagents/workflows/wf_1";
    const pi = workflow ++ "/journal.jsonl";
    try tmp.dir.createDirPath(io, workflow);
    try tmp.dir.writeFile(io, .{ .sub_path = pi, .data = "{\"type\":\"launched\"}\n" });
    for ([_][]const u8{ rollout, rollout ++ ".zst" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "invalid transcript" });
        try tmp.dir.setFilePermissions(io, path, .fromMode(0), .{});
    }
    const renamed = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"" ++ current ++ "\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "corpus/renamed.jsonl", .data = renamed });
    const retained = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"retained\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "corpus/z.jsonl", .data = retained });
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_lineage_repo_def });
    const root = try tmp.dir.realPathFileAlloc(io, "corpus", allocator);
    defer allocator.free(root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_THREAD_ID", current);
    try tmp.dir.symLink(io, workflow, "linked", .{ .is_directory = true });
    try env.put("PI_SESSION_FILE", "linked/journal.jsonl");
    const history = "corpus/prompt-history.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = history, .data = "invalid transcript" });
    const history_path = try tmp.dir.realPathFileAlloc(io, history, allocator);
    defer allocator.free(history_path);
    var buffer: [64]u8 = undefined;
    try env.put("PI_SESSION_ID", try seq.opencode_adapter.sessionId(&buffer, history_path));
    try tmp.dir.setFilePermissions(io, history, .fromMode(0), .{});
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    const schedule = (try seq.relation_graph.streamingLineagePlan(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    var args = testObservation(.{ .root = root, .environment = &env, .exclude_current = true });
    const excluded = (try seq.native.excludedPiPathAlloc(allocator, args.selectors, io, tmp.dir)).?;
    defer allocator.free(excluded);
    args.selectors.excluded_pi_path = excluded;
    var run = try executeStreamingGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &empty_test_bindings,
        schedule,
    );
    defer run.deinit(allocator);
    try std.testing.expectEqual(1, run.corpus_sessions);
    try std.testing.expectEqual(3, run.files_opened);
    try std.testing.expectEqual(2, run.discovery_files_opened);
    try std.testing.expectEqual(renamed.len + retained.len, run.discovery_bytes_read);
    try std.testing.expectEqual(renamed.len + 2 * retained.len, run.bytes_read);
    try std.testing.expectEqual(0, run.claude_limitations.workflow_journals_excluded);
}

test "excluded explicit paths never trigger lineage family probes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    const id = "019f9cf9-37b3-7692-9bd6-f479dc16e385";
    const logs = "brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, logs);
    for ([_][]const u8{ id ++ ".jsonl", logs ++ "/transcript_full.jsonl" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}\n" });
        const path = try std.fs.path.join(allocator, &.{ root, name });
        defer allocator.free(path);
        const args = testObservation(.{
            .path = path,
            .environment = &env,
            .exclude_current = true,
            .excluded_pi_path = path,
        });
        var reads = seq.native.DiscoveryReads{};
        var paths = try resolveGraphPaths(allocator, io, tmp.dir, &args, false, &reads, null);
        defer seq.native.freePaths(allocator, &paths);
        try std.testing.expectEqual(0, reads.opened);
        try std.testing.expectEqual(0, reads.bytes);
        try std.testing.expectEqual(0, paths.items.len);
    }
}

fn writeAntigravityRepoLineageFixture(
    io: std.Io,
    dir: std.Io.Dir,
    in_id: []const u8,
    solo_id: []const u8,
) !void {
    const child_id = "c0000000-0000-4000-8000-000000000002";
    var path_buf: [256]u8 = undefined;
    const in_dir = try std.fmt.bufPrint(
        &path_buf,
        "corpus/brain/{s}/.system_generated/logs",
        .{in_id},
    );
    try dir.createDirPath(io, in_dir);
    const solo_dir = try std.fmt.bufPrint(
        &path_buf,
        "corpus/brain/{s}/.system_generated/logs",
        .{solo_id},
    );
    try dir.createDirPath(io, solo_dir);
    const in_path = try std.fmt.bufPrint(
        &path_buf,
        "corpus/brain/{s}/.system_generated/logs/transcript_full.jsonl",
        .{in_id},
    );
    try dir.writeFile(io, .{
        .sub_path = in_path,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"created_at\":\"2026-11-01T10:00:00Z\",\"content\":\"hi\"}\n" ++
            "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"created_at\":\"2026-11-01T10:00:01Z\"," ++
            "\"tool_calls\":[{\"name\":\"invoke_subagent\"," ++
            "\"args\":{\"Workspace\":\"inherit\"}}]}\n" ++
            "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
            "\"created_at\":\"2026-11-01T10:00:02Z\",\"content\":\"Created the following " ++
            "subagent:\\n{\\\"conversationId\\\":\\\"" ++ child_id ++ "\\\"," ++
            "\\\"workspaceUris\\\":[\\\"file:///repo-a\\\"]}\"}\n",
    });
    const solo_path = try std.fmt.bufPrint(
        &path_buf,
        "corpus/brain/{s}/.system_generated/logs/transcript_full.jsonl",
        .{solo_id},
    );
    try dir.writeFile(io, .{
        .sub_path = solo_path,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"created_at\":\"2026-11-01T10:00:00Z\",\"content\":\"bye\"}\n",
    });
    try dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_lineage_repo_def });
}

test "streaming and materialized lineage exclude cwd-less antigravity roots under --repo" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_id = "c0000000-0000-4000-8000-000000000001";
    const solo_id = "c0000000-0000-4000-8000-000000000003";
    try writeAntigravityRepoLineageFixture(io, tmp.dir, in_id, solo_id);
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    const corpus_root = try std.fs.path.join(allocator, &.{ root, "corpus/brain" });
    defer allocator.free(corpus_root);
    var args = testObservation(.{ .root = corpus_root, .repo = "/repo-a", .environment = &env });
    args.projection = "rows";
    const bindings = definition_core.parameters.Bindings{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    const schedule = (try seq.relation_graph.streamingLineagePlan(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    var streamed = try executeStreamingGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &bindings,
        schedule,
    );
    defer streamed.deinit(allocator);
    var materialized = try executeMaterializedGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &bindings,
    );
    defer materialized.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), streamed.result.row_count);
    try std.testing.expectEqual(@as(usize, 1), materialized.result.row_count);
    try std.testing.expectEqualStrings(in_id, streamed.result.rows().row(0)[0].string);
    try std.testing.expectEqualStrings(in_id, materialized.result.rows().row(0)[0].string);
    try std.testing.expectEqual(
        @as(usize, 1),
        streamed.antigravity_limitations.root_cwd_unavailable,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        materialized.antigravity_limitations.root_cwd_unavailable,
    );
}

test "seqCacheDirAlloc degrades gracefully on symlink loops and unset HOME" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io, "loop_b", "loop_a", .{});
    try tmp.dir.symLink(io, "loop_a", "loop_b", .{});
    const abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs);
    const loop_path = try std.fs.path.join(allocator, &.{ abs, "loop_a" });
    defer allocator.free(loop_path);

    var loop_env = std.process.Environ.Map.init(allocator);
    defer loop_env.deinit();
    try loop_env.put("SEQ_CACHE_DIR", loop_path);
    const degraded = (try seqCacheDirAlloc(io, tmp.dir, allocator, &loop_env)).?;
    defer allocator.free(degraded);
    try std.testing.expect(std.mem.endsWith(u8, degraded, "/loop_a/definitions"));

    var no_home_env = std.process.Environ.Map.init(allocator);
    defer no_home_env.deinit();
    try no_home_env.put("SEQ_CACHE_DIR", "~/cache");
    try std.testing.expect((try seqCacheDirAlloc(io, tmp.dir, allocator, &no_home_env)) == null);
}

const phase0_lineage_repo_bound_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/lineage-repo-bound",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["join","scan"]},
    \\ "parameters":{},"selectors":["root","repo","session-id"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id","parent_session_id"]},
    \\   {"name":"messages","fields":["session_id","text"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"},
    \\   {"op":"scan","relation":"messages","as":"m"},
    \\   {"op":"join","inputs":["m","m","s"],"as":"out",
    \\    "on":{"kind":"anti","keys":[{"left":"text","right":"text"}],
    \\      "lineage":{"left":"session_id","right":"session_id","node":"session_id",
    \\        "parent":"parent_session_id"}},
    \\    "fields":[{"source":0,"field":"session_id","name":"session_id","type":"string",
    \\      "nullable":false}]}],
    \\ "projections":{"rows":{"relation":"out","schema":"test-rows/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,
    \\   "max_input_bytes":1100,"max_graph_depth":8,"max_graph_nodes":16}}
;

fn writeAntigravityRepoBoundFixture(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    in_ids: []const []const u8,
) !void {
    try dir.writeFile(io, .{ .sub_path = "def.json", .data = phase0_lineage_repo_bound_def });
    const rejected = [_][]const u8{
        "90000000-0000-4000-8000-000000000012",
        "90000000-0000-4000-8000-000000000013",
        "90000000-0000-4000-8000-000000000014",
    };
    const matching =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"input_tokens\":5,\"output_tokens\":2," ++
        "\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{\"Workspace\":\"inherit\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"Created the following subagent:\\n{\\\"conversationId\\\":" ++
        "\\\"90000000-0000-4000-8000-000000000099\\\"," ++
        "\\\"workspaceUris\\\":[\\\"file:///repo-a\\\"]}\"}\n";
    const other_repo =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"Created the following subagent:\\n{\\\"conversationId\\\":" ++
        "\\\"90000000-0000-4000-8000-000000000098\\\"," ++
        "\\\"workspaceUris\\\":[\\\"file:///repo-b\\\"]}\"}\n";
    for (in_ids) |in_id| {
        const in_dir = try std.fs.path.join(
            allocator,
            &.{ "corpus/brain", in_id, ".system_generated", "logs" },
        );
        defer allocator.free(in_dir);
        try dir.createDirPath(io, in_dir);
        const in_path = try std.fs.path.join(allocator, &.{ in_dir, "transcript_full.jsonl" });
        defer allocator.free(in_path);
        try dir.writeFile(io, .{ .sub_path = in_path, .data = matching });
    }
    for (rejected) |id| {
        const d = try std.fs.path.join(
            allocator,
            &.{ "corpus/brain", id, ".system_generated", "logs" },
        );
        defer allocator.free(d);
        try dir.createDirPath(io, d);
        const p = try std.fs.path.join(allocator, &.{ d, "transcript_full.jsonl" });
        defer allocator.free(p);
        try dir.writeFile(io, .{ .sub_path = p, .data = other_repo });
    }
}

test "streaming and materialized --repo preserve roots and exclude rejected bytes from bound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_id = "90000000-0000-4000-8000-000000000011";
    const in_id_2 = "90000000-0000-4000-8000-000000000015";
    try writeAntigravityRepoBoundFixture(allocator, io, tmp.dir, &.{ in_id, in_id_2 });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    var plans = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer plans.deinit(allocator);
    const corpus_root = try std.fs.path.join(allocator, &.{ root, "corpus/brain" });
    defer allocator.free(corpus_root);
    var args = testObservation(.{ .root = corpus_root, .repo = "/repo-a", .environment = &env });
    args.projection = "rows";
    const bindings: definition_core.parameters.Bindings = .{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    const schedule = (try seq.relation_graph.streamingLineagePlan(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    var streamed = try executeStreamingGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &bindings,
        schedule,
    );
    defer streamed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), streamed.result.row_count);
    var materialized = try executeMaterializedGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &bindings,
    );
    defer materialized.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), materialized.result.row_count);
    try std.testing.expectEqual(@as(usize, 2), materialized.corpus_files);
    try std.testing.expect(materialized.discovery_files_opened >= 3);
    var scoped_args = args;
    scoped_args.selectors.session_id = in_id;
    var scoped = try executeStreamingGraphObservation(
        io,
        tmp.dir,
        allocator,
        &scoped_args,
        &plans,
        &bindings,
        schedule,
    );
    defer scoped.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), scoped.result.row_count);
    try std.testing.expectEqualStrings(in_id, scoped.result.rows().row(0)[0].string);
    const d1 = &streamed.source_metadata_digest;
    try std.testing.expectEqualStrings(d1, &scoped.source_metadata_digest);
}

test "antigravity --path graph observation binds brain_base without HOME or CODEX_HOME" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "90000000-0000-4000-8000-000000000001";
    const log_dir = "app/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    const abs_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(abs_root);
    const brain_base = try std.fs.path.join(allocator, &.{ abs_root, "app", "brain" });
    defer allocator.free(brain_base);
    const sel_path = try std.fs.path.join(
        allocator,
        &.{ brain_base, id, ".system_generated", "logs", "transcript_full.jsonl" },
    );
    defer allocator.free(sel_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "lineage.json", .data = phase0_lineage_repo_def });
    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();
    var plans = try loadDefinition(io, tmp.dir, allocator, &empty_env, "lineage.json", .{});
    defer plans.deinit(allocator);
    const bindings: definition_core.parameters.Bindings = .{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    var args = testObservation(.{ .path = sel_path, .environment = &empty_env });
    args.projection = "rows";
    const schedule = (try seq.relation_graph.streamingLineagePlan(
        allocator,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    var streamed = try executeStreamingGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &bindings,
        schedule,
    );
    defer streamed.deinit(allocator);
    try std.testing.expect(streamed.has_selection_override);
    try std.testing.expectEqualStrings(brain_base, streamed.selection_root_override.?);
    try std.testing.expect(streamed.selection_archive_override == null);

    var mat = try executeMaterializedGraphObservation(
        io,
        tmp.dir,
        allocator,
        &args,
        &plans,
        &bindings,
    );
    defer mat.deinit(allocator);
    try std.testing.expect(mat.has_selection_override);
    try std.testing.expectEqualStrings(brain_base, mat.selection_root_override.?);
    try std.testing.expect(mat.selection_archive_override == null);
}

test "graph --path validates deferred fallback root UTF-8 before reading corpus" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lineage.json", .data = phase0_lineage_repo_def });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", "/nonexistent/caf\xe9");
    var plans = try loadDefinition(io, tmp.dir, a, &env, "lineage.json", .{});
    defer plans.deinit(a);
    const b: definition_core.parameters.Bindings = .{ .items = &.{}, .values_digest = @splat('0') };
    const sched = (try seq.relation_graph.streamingLineagePlan(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    var bad = testObservation(.{
        .path = "/nonexistent/not-antigravity.jsonl",
        .environment = &env,
    });
    bad.projection = "rows";
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        executeStreamingGraphObservation(io, tmp.dir, a, &bad, &plans, &b, sched),
    );
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        executeMaterializedGraphObservation(io, tmp.dir, a, &bad, &plans, &b),
    );

    const log_dir = "app/brain/90000000-0000-4000-8000-000000000002/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"ok\"}\n",
    });
    const abs_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs_root);
    const agy_path = try std.fs.path.join(a, &.{ abs_root, log_dir, "transcript_full.jsonl" });
    defer a.free(agy_path);
    var agy_args = testObservation(.{ .path = agy_path, .environment = &env });
    agy_args.projection = "rows";
    var ok = try executeStreamingGraphObservation(io, tmp.dir, a, &agy_args, &plans, &b, sched);
    defer ok.deinit(a);
    try std.testing.expect(ok.has_selection_override);

    var codex_src = testObservation(.{ .path = agy_path, .source = .codex, .environment = &env });
    codex_src.projection = "rows";
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        executeStreamingGraphObservation(io, tmp.dir, a, &codex_src, &plans, &b, sched),
    );

    const bad_utf8_agy = "/tmp/caf\xe9/brain/90000000-0000-4000-8000-000000000003/" ++
        ".system_generated/logs/transcript_full.jsonl";
    var bad_agy = testObservation(.{ .path = bad_utf8_agy, .environment = &env });
    bad_agy.projection = "rows";
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        executeStreamingGraphObservation(io, tmp.dir, a, &bad_agy, &plans, &b, sched),
    );
}

test "graph --path rejects wrong-case Antigravity structural paths before default root binding" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "94000000-0000-4000-8000-000000000001";
    const log_dir = "app/brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, log_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = log_dir ++ "/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"ok\"}\n",
    });
    const probe_stat = tmp.dir.statFile(
        io,
        "app/brain/" ++ id ++ "/.System_Generated",
        .{ .follow_symlinks = false },
    ) catch null;
    if (probe_stat == null or probe_stat.?.kind != .directory) return;
    try tmp.dir.writeFile(io, .{ .sub_path = "lineage.json", .data = phase0_lineage_repo_def });
    var empty_env = std.process.Environ.Map.init(a);
    defer empty_env.deinit();
    var plans = try loadDefinition(io, tmp.dir, a, &empty_env, "lineage.json", .{});
    defer plans.deinit(a);
    const b: definition_core.parameters.Bindings = .{ .items = &.{}, .values_digest = @splat('0') };
    const sched = (try seq.relation_graph.streamingLineagePlan(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    const abs_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs_root);
    for ([_][]const u8{
        "app/brain/" ++ id ++ "/.System_Generated/logs/transcript_full.jsonl",
        "app/brain/" ++ id ++ "/.system_generated/Logs/transcript_full.jsonl",
        "app/brain/" ++ id ++ "/.system_generated/logs/Transcript_Full.jsonl",
    }) |rel_alias| {
        const alias = try std.fs.path.join(a, &.{ abs_root, rel_alias });
        defer a.free(alias);
        var args = testObservation(.{ .path = alias, .environment = &empty_env });
        args.projection = "rows";
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            executeStreamingGraphObservation(io, tmp.dir, a, &args, &plans, &b, sched),
        );
        try std.testing.expectError(
            error.SessionPathNonCanonical,
            executeMaterializedGraphObservation(io, tmp.dir, a, &args, &plans, &b),
        );
    }
    const bad_utf8_alias = "/tmp/caf\xe9/brain/" ++ id ++
        "/.System_Generated/logs/transcript_full.jsonl";
    var bad_utf8 = testObservation(.{ .path = bad_utf8_alias, .environment = &empty_env });
    bad_utf8.projection = "rows";
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        executeStreamingGraphObservation(io, tmp.dir, a, &bad_utf8, &plans, &b, sched),
    );
}

const tight_sessions_bound_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/tight-sessions-bound",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan"]},
    \\ "parameters":{},"selectors":["root","repo","since"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"}],
    \\ "projections":{"rows":{"relation":"s","schema":"test-rows/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":200}}
;

test "time-filtered sessions stay filename-order-independent under max_input_bytes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = tight_sessions_bound_def });
    const abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", abs);
    var plans = try loadDefinition(io, tmp.dir, a, &env, "def.json", .{});
    defer plans.deinit(a);
    const bindings: definition_core.parameters.Bindings = .{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    var program = try seq.execution.compile(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        &bindings,
        "rows",
    );
    defer program.deinit(a);
    const out = try a.alloc(seq.execution.Value, 10);
    defer a.free(out);

    const pad40: [40]u8 = @splat(' ');
    const match_line = "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-02T00:00:00Z\"," ++
        "\"payload\":{\"id\":\"m1\",\"cwd\":\"/repo-a\"}}\n" ++ pad40 ++ "\n";
    const legacy_body = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"old\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"payload\":{}}\n";
    for ([_][2][]const u8{
        .{ "ord1/a-legacy.jsonl", "ord1/b-match.jsonl" },
        .{ "ord2/b-legacy.jsonl", "ord2/a-match.jsonl" },
    }) |pair| {
        const dir_name = std.fs.path.dirname(pair[0]).?;
        try tmp.dir.createDirPath(io, dir_name);
        try tmp.dir.writeFile(io, .{ .sub_path = pair[0], .data = legacy_body });
        try tmp.dir.writeFile(io, .{ .sub_path = pair[1], .data = match_line });
        const root_path = try std.fs.path.join(a, &.{ abs, dir_name });
        defer a.free(root_path);
        var args = testObservation(.{
            .root = root_path,
            .since_ms = 1_796_083_200_000, // 2026-12-01T00:00:00Z
            .environment = &env,
        });
        args.projection = "rows";
        try std.testing.expectError(
            error.ObservationInputByteBoundExceeded,
            executeObservation(io, tmp.dir, a, &args, &plans, &program, out),
        );
    }
}

const repo_zst_bound_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/repo-zst-bound",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan"]},
    \\ "parameters":{},"selectors":["root","repo"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"}],
    \\ "projections":{"rows":{"relation":"s","schema":"test-rows/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":80000}}
;

fn buildCorruptTailZstAlloc(allocator: std.mem.Allocator) ![]u8 {
    const zhdr = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"m2\",\"cwd\":\"/repo-a\"}}\n";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const pad_len: usize = 65536;
    const b1: u24 = zhdr.len * 8;
    const b2: u24 = @intCast(pad_len * 8);
    try out.appendSlice(allocator, "\x28\xb5\x2f\xfd");
    try out.appendSlice(allocator, &[_]u8{ 0x00, 0x40 });
    const h1 = [_]u8{ @truncate(b1), @truncate(b1 >> 8), @truncate(b1 >> 16) };
    try out.appendSlice(allocator, &h1);
    try out.appendSlice(allocator, zhdr);
    const h2 = [_]u8{ @truncate(b2), @truncate(b2 >> 8), @truncate(b2 >> 16) };
    try out.appendSlice(allocator, &h2);
    try out.appendNTimes(allocator, ' ', pad_len - 1);
    try out.append(allocator, '\n');
    try out.appendSlice(allocator, "\xff\xff\xff\xff");
    return out.toOwnedSlice(allocator);
}

test "prefix-confirmed --repo enforces remaining byte bound before corrupt compressed tail" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = repo_zst_bound_def });
    try tmp.dir.createDirPath(io, "zcorpus");
    var m1: std.ArrayList(u8) = .empty;
    defer m1.deinit(a);
    try m1.appendSlice(
        a,
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"m1\",\"cwd\":\"/repo-a\"}}\n",
    );
    try m1.appendNTimes(a, ' ', 79800);
    try m1.append(a, '\n');
    try tmp.dir.writeFile(io, .{ .sub_path = "zcorpus/a-first.jsonl", .data = m1.items });
    const corrupt_zst = try buildCorruptTailZstAlloc(a);
    defer a.free(corrupt_zst);
    try tmp.dir.writeFile(io, .{ .sub_path = "zcorpus/b-corrupt.jsonl.zst", .data = corrupt_zst });

    const abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", abs);
    var plans = try loadDefinition(io, tmp.dir, a, &env, "def.json", .{});
    defer plans.deinit(a);
    const bindings: definition_core.parameters.Bindings = .{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    var program = try seq.execution.compile(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        &bindings,
        "rows",
    );
    defer program.deinit(a);
    const out = try a.alloc(seq.execution.Value, 10);
    defer a.free(out);
    const root_path = try std.fs.path.join(a, &.{ abs, "zcorpus" });
    defer a.free(root_path);
    var args = testObservation(.{ .root = root_path, .repo = "/repo-a", .environment = &env });
    args.projection = "rows";
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        executeObservation(io, tmp.dir, a, &args, &plans, &program, out),
    );
}

test "runObserve validates selectors, parameters, and UTF-8 before antigravity root probes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = tight_sessions_bound_def });
    const abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs);
    const def_path = try std.fs.path.join(a, &.{ abs, "def.json" });
    defer a.free(def_path);

    var empty_home = std.process.Environ.Map.init(a);
    defer empty_home.deinit();
    try empty_home.put("HOME", abs);
    try std.testing.expectError(
        error.ObservationSelectorNotDeclared,
        runObserve(io, tmp.dir, a, &empty_home, &.{
            "--definition", def_path, "--projection", "rows", "--source", "antigravity",
            "--last",       "1h",
        }),
    );
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        runObserve(io, tmp.dir, a, &empty_home, &.{
            "--definition", def_path,    "--projection", "rows", "--source", "antigravity",
            "--repo",       "/bad/\xff",
        }),
    );

    var bad_env = std.process.Environ.Map.init(a);
    defer bad_env.deinit();
    try bad_env.put("ANTIGRAVITY_APP_DATA_DIR", "/nonexistent/caf\xe9");
    try std.testing.expectError(
        error.ObservationSelectionNotUtf8,
        runObserve(io, tmp.dir, a, &bad_env, &.{
            "--definition", def_path, "--projection", "rows", "--source", "antigravity",
        }),
    );
}

const path_only_sessions_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/path-only-sessions",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan"]},
    \\ "parameters":{},"selectors":["path"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"}],
    \\ "projections":{"rows":{"relation":"s","schema":"test-rows/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":200}}
;

const external_only_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/external-only",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["limit","filter","project"]},
    \\ "parameters":{},"selectors":[],"relations":[],
    \\ "inputs":[{"name":"facts","schema":"example-facts/v1",
    \\   "fields":[{"name":"id","type":"string","nullable":false},
    \\     {"name":"score","type":"integer","nullable":false}],
    \\   "max_rows":3,"max_bytes":4096}],
    \\ "pipeline":[{"op":"limit","input":"facts","as":"first","limit":2},
    \\   {"op":"filter","input":"first","as":"matched",
    \\    "where":[{"field":"score","op":"exact","value":1}]},
    \\   {"op":"project","input":"matched","as":"rows","fields":["id"]}],
    \\ "projections":{"rows":{"relation":"rows","schema":"example-rows/v1",
    \\   "fields":["id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":3,"max_output_bytes":4096,"max_fold_states":2}}
;

const RepoProbe = struct {
    var hits: u32 = 0;

    fn resolve(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        path: []const u8,
        buffer: []u8,
    ) std.Io.Dir.RealPathFileError!usize {
        const named = std.mem.indexOf(u8, path, "unprobed-") != null;
        if (named or std.mem.indexOfScalar(u8, path, 0xff) != null) hits += 1;
        return std.testing.io.vtable.dirRealPathFile(userdata, dir, path, buffer);
    }
};

fn expectRepoUnprobed(
    expected: anyerror,
    io: std.Io,
    dir: std.Io.Dir,
    environment: *const std.process.Environ.Map,
    definition_path: []const u8,
    extra: [2][]const u8,
    repo: []const u8,
) !void {
    const argv = [_][]const u8{
        "--definition",
        definition_path,
        "--projection",
        "rows",
        extra[0],
        extra[1],
        "--repo",
        repo,
    };
    try std.testing.expectError(
        expected,
        runObserve(io, dir, std.testing.allocator, environment, &argv),
    );
    try std.testing.expectEqual(@as(u32, 0), RepoProbe.hits);
}

test "runObserve rejects undeclared and external repo selectors without resolving the repo" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var vtable = std.testing.io.vtable.*;
    vtable.dirRealPathFile = RepoProbe.resolve;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    RepoProbe.hits = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = "path.json", .data = path_only_sessions_def });
    try tmp.dir.writeFile(io, .{ .sub_path = "graph.json", .data = FamilySidecars.graph });
    try tmp.dir.writeFile(io, .{ .sub_path = "external.json", .data = external_only_def });
    try tmp.dir.writeFile(io, .{ .sub_path = "session.jsonl", .data = "{}\n" });
    try tmp.dir.createDirPath(io, "unprobed-repo");
    try tmp.dir.symLink(io, "unprobed-loop", "unprobed-loop", .{ .is_directory = true });
    const abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(abs);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", abs);
    const session = try std.fs.path.join(a, &.{ abs, "session.jsonl" });
    defer a.free(session);
    const repos = [_][]const u8{ "unprobed-loop", "unprobed-repo", "/bad/\xff" };
    const by_path = [2][]const u8{ "--path", session };
    const undeclared = error.ObservationSelectorNotDeclared;
    for ([_][]const u8{ "path.json", "graph.json" }) |name| {
        const def_path = try std.fs.path.join(a, &.{ abs, name });
        defer a.free(def_path);
        for (repos) |repo| {
            try expectRepoUnprobed(undeclared, io, tmp.dir, &env, def_path, by_path, repo);
        }
    }
    const external = try std.fs.path.join(a, &.{ abs, "external.json" });
    defer a.free(external);
    const as_json = [2][]const u8{ "--format", "json" };
    const rejected = error.PhysicalSelectorNotAcceptedForExternalObservation;
    for (repos[0..2]) |repo| {
        try expectRepoUnprobed(rejected, io, tmp.dir, &env, external, as_json, repo);
    }
    const not_utf8 = error.ObservationSelectionNotUtf8;
    try expectRepoUnprobed(not_utf8, io, tmp.dir, &env, external, as_json, repos[2]);
    var args = testObservation(.{ .repo = repos[1], .environment = &env });
    try args.bindRepoMatcher(a, io, tmp.dir);
    defer args.deinit(a);
    try std.testing.expect(RepoProbe.hits != 0);
}

test "observe builds no repo matcher until selectors and selection text are validated" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io, "loop", "loop", .{ .is_directory = true });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const undeclared = error.ObservationSelectorNotDeclared;
    const rejected = error.PhysicalSelectorNotAcceptedForExternalObservation;
    const not_utf8 = error.ObservationSelectionNotUtf8;
    const bad = "/bad/\xff";
    const Case = struct { file: []const u8, def: []const u8, repo: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .file = "a.json", .def = path_only_sessions_def, .repo = "loop", .err = undeclared },
        .{ .file = "b.json", .def = path_only_sessions_def, .repo = bad, .err = undeclared },
        .{ .file = "c.json", .def = FamilySidecars.graph, .repo = "loop", .err = undeclared },
        .{ .file = "d.json", .def = external_only_def, .repo = "loop", .err = rejected },
        .{ .file = "e.json", .def = external_only_def, .repo = bad, .err = not_utf8 },
        .{ .file = "f.json", .def = tight_sessions_bound_def, .repo = bad, .err = not_utf8 },
        .{ .file = "g.json", .def = phase0_lineage_repo_def, .repo = bad, .err = not_utf8 },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = case.file, .data = case.def });
        var plans = try loadDefinition(io, tmp.dir, a, &env, case.file, .{});
        defer plans.deinit(a);
        const by_root = selectorAllowed(&plans.definition_plan, .root);
        var args = testObservation(.{ .repo = case.repo, .environment = &env });
        if (by_root) args.selectors.root = "/absent" else args.selectors.path = "/absent.jsonl";
        const none = &empty_test_bindings;
        if (usesRelationGraph(&plans.definition_plan)) {
            const outcome = emitValidatedGraphObservation(io, tmp.dir, a, &args, &plans, none);
            try std.testing.expectError(case.err, outcome);
        } else {
            const outcome = emitLinearObservation(io, tmp.dir, a, &args, &plans, none);
            try std.testing.expectError(case.err, outcome);
        }
        try std.testing.expect(args.repo_matcher_owned == null);
        try std.testing.expect(args.selectors.repo_matcher == null);
        try std.testing.expectEqualStrings(case.repo, args.selectors.repo.?);
    }
}

const empty_test_bindings: definition_core.parameters.Bindings = .{
    .items = &.{},
    .values_digest = @splat('0'),
};

const tight_edges_repo_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/agy-edges-repo",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan"]},
    \\ "parameters":{},"selectors":["root","repo"],"inputs":[],
    \\ "relations":[{"name":"session_edges","fields":["parent_session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"session_edges","as":"e"}],
    \\ "projections":{"rows":{"relation":"e","schema":"test-rows/v1",
    \\   "fields":["parent_session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":512}}
;

test "deferred repo session_edges skips child sidecars of unmatched Antigravity roots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ok_id = "91000000-0000-4000-8000-000000000001";
    const other_id = "91000000-0000-4000-8000-000000000002";
    const child_id = "91000000-0000-4000-8000-000000000003";
    const ok_line = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{}}]}\n" ++
        "{\"step_index\":1,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"{\\\"conversationId\\\":\\\"" ++ child_id ++ "\\\"," ++
        "\\\"workspaceUris\\\":[\\\"file:///repo-wanted\\\"]}\"}\n";
    const other_line = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{}}]}\n" ++
        "{\"step_index\":1,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"{\\\"conversationId\\\":\\\"" ++ child_id ++ "\\\"," ++
        "\\\"workspaceUris\\\":[\\\"file:///repo-other\\\"]}\"}\n";
    try tmp.dir.createDirPath(io, "brain/" ++ ok_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ other_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ other_id ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ ok_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = ok_line,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ other_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = other_line,
    });
    const big_pad: [400]u8 = @splat('x');
    const sidecar_body = try std.fmt.allocPrint(
        a,
        "{{\"conversationId\":\"{s}\",\"role\":\"{s}\"}}\n",
        .{ child_id, big_pad },
    );
    defer a.free(sidecar_body);
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ other_id ++ "/.system_generated/subagents/" ++ child_id ++ ".json",
        .data = sidecar_body,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "edges.json", .data = tight_edges_repo_def });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var plans = try loadDefinition(io, tmp.dir, a, &env, "edges.json", .{});
    defer plans.deinit(a);
    var program = try seq.execution.compile(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer program.deinit(a);
    var args = testObservation(.{ .root = "brain", .repo = "/repo-wanted", .environment = &env });
    args.projection = "rows";
    const out = try a.alloc(seq.execution.Value, 10);
    defer a.free(out);
    var linear = try executeObservation(io, tmp.dir, a, &args, &plans, &program, out);
    defer linear.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), linear.result.row_count);
    try std.testing.expectEqual(@as(usize, 1), linear.corpus_files);
    try std.testing.expectEqual(other_line.len, linear.discovery_bytes_read);
}

test "source_metadata_digest distinguishes unreadable annotations and sibling probes from absent" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s_id = "92000000-0000-4000-8000-000000000001";
    const u_id = "92000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "app/brain/" ++ s_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "app/brain/" ++ u_id ++ "/.system_generated");
    try tmp.dir.createDirPath(io, "ext_dir");
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/brain/" ++ s_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
            "\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = tight_sessions_bound_def });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var plans = try loadDefinition(io, tmp.dir, a, &env, "def.json", .{});
    defer plans.deinit(a);
    var program = try seq.execution.compile(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer program.deinit(a);
    var args = testObservation(.{ .root = "app/brain", .environment = &env });
    args.projection = "rows";
    const out = try a.alloc(seq.execution.Value, 10);
    defer a.free(out);

    var clean = try executeObservation(io, tmp.dir, a, &args, &plans, &program, out);
    defer clean.deinit(a);

    try tmp.dir.symLink(io, "../ext_dir", "app/annotations", .{});
    var bad_ann = try executeObservation(io, tmp.dir, a, &args, &plans, &program, out);
    defer bad_ann.deinit(a);
    try std.testing.expect(!std.mem.eql(
        u8,
        &clean.source_metadata_digest,
        &bad_ann.source_metadata_digest,
    ));

    try tmp.dir.deleteFile(io, "app/annotations");
    try tmp.dir.symLink(
        io,
        "../../../../ext_dir",
        "app/brain/" ++ u_id ++ "/.system_generated/subagents",
        .{},
    );
    var bad_sib = try executeObservation(io, tmp.dir, a, &args, &plans, &program, out);
    defer bad_sib.deinit(a);
    try std.testing.expect(!std.mem.eql(
        u8,
        &clean.source_metadata_digest,
        &bad_sib.source_metadata_digest,
    ));
}

test "streaming graph observation rejects mixed-adapter unread seeds under session-id" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agy_id = "93000000-0000-4000-8000-000000000001";
    try tmp.dir.createDirPath(io, "mixed");
    try tmp.dir.writeFile(io, .{
        .sub_path = "mixed/" ++ agy_id ++ ".jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "mixed/codex.jsonl",
        .data = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"codex-other\"}}\n",
    });
    const stream_graph_def =
        \\{"schema":"seq-observation-definition/v1","id":"test/streaming-mixed-unread",
        \\ "requires":{"abi":"seq-observation-abi/v1","operators":["join","scan"]},
        \\ "parameters":{},"selectors":["root","session-id"],"inputs":[],
        \\ "relations":[{"name":"sessions","fields":["session_id","parent_session_id"]},
        \\   {"name":"messages","fields":["session_id","text"]}],
        \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"},
        \\   {"op":"scan","relation":"messages","as":"m"},
        \\   {"op":"join","inputs":["m","m","s"],"as":"out",
        \\    "on":{"kind":"anti","keys":[{"left":"text","right":"text"}],
        \\      "lineage":{"left":"session_id","right":"session_id","node":"session_id",
        \\        "parent":"parent_session_id"}},
        \\    "fields":[{"source":0,"field":"session_id","name":"session_id","type":"string",
        \\      "nullable":false}]}],
        \\ "projections":{"rows":{"relation":"out","schema":"test-rows/v1",
        \\   "fields":["session_id"],"renderers":["json"]}},
        \\ "bounds":{"max_rows":32,"max_output_bytes":4096,"max_fold_states":4,
        \\   "max_input_bytes":1048576,"max_graph_nodes":32,"max_graph_depth":8}}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "def.json", .data = stream_graph_def });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var plans = try loadDefinition(io, tmp.dir, a, &env, "def.json", .{});
    defer plans.deinit(a);
    const sched = (try seq.relation_graph.streamingLineagePlan(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    var args = testObservation(.{
        .root = "mixed",
        .session_id = agy_id,
        .environment = &env,
    });
    args.projection = "rows";
    try std.testing.expectError(
        error.MixedPhysicalSourceAdapters,
        executeStreamingGraphObservation(
            io,
            tmp.dir,
            a,
            &args,
            &plans,
            &empty_test_bindings,
            sched,
        ),
    );
}

const TranscriptFamily = struct {
    const root = "92000000-0000-4000-8000-000000000001";
    const mid = "92000000-0000-4000-8000-000000000002";
    const leaf = "92000000-0000-4000-8000-000000000003";
    const ids = [_][]const u8{ root, mid, leaf };
    const suffix = "/.system_generated/logs/transcript_full.jsonl";
    const first = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n";

    fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
        try dir.createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn generate(dir: std.Io.Dir) ![ids.len]usize {
        var bytes: [ids.len]usize = undefined;
        try write(dir, "brain/" ++ root ++ suffix, first);
        bytes[0] = first.len;
        inline for (1..ids.len) |i| {
            const parent = ids[i - 1];
            const child = ids[i];
            const side = "{\"conversationId\":\"" ++ child ++
                "\",\"workspaceUris\":[\"file:///repo\"]}\n";
            const line = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
                "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ parent ++
                " content=x\"}\n";
            const base = "brain/" ++ parent ++ "/.system_generated/subagents/";
            try write(dir, base ++ child ++ ".json", side);
            try write(dir, "brain/" ++ child ++ suffix, line);
            bytes[i] = bytes[i - 1] + side.len + line.len;
        }
        return bytes;
    }

    fn check(run: *const ObservationExecution, corpus: usize, extra: usize, bytes: usize) !void {
        try std.testing.expectEqual(corpus, run.corpus_files);
        try std.testing.expectEqual(corpus + extra, run.files_opened);
        try std.testing.expectEqual(extra, run.discovery_files_opened);
        try std.testing.expectEqual(bytes, run.bytes_read - run.discovery_bytes_read);
    }
};

const FamilySidecars = struct {
    const tree = TranscriptFamily;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const graph =
        \\{"schema":"seq-observation-definition/v1","id":"test/family-discovery",
        \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan","join"]},
        \\ "parameters":{},"selectors":["path"],"inputs":[],
        \\ "relations":[{"name":"sessions","fields":["session_id"]}],
        \\ "pipeline":[{"op":"scan","relation":"sessions","as":"s"},
        \\   {"op":"scan","relation":"sessions","as":"t"},
        \\   {"op":"join","inputs":["s","t"],"as":"out",
        \\    "on":{"kind":"inner","keys":[{"left":"session_id","right":"session_id"}]},
        \\    "fields":[{"source":0,"field":"session_id","name":"session_id","type":"string",
        \\      "nullable":false}]}],
        \\ "projections":{"rows":{"relation":"out","schema":"test-rows/v1",
        \\   "fields":["session_id"],"renderers":["json"]}},
        \\ "bounds":{"max_rows":10,"max_output_bytes":4096,"max_fold_states":4,"max_input_bytes":4096,
        \\   "max_graph_depth":8,"max_graph_nodes":16}}
    ;
    const Digests = struct { corpus: [71]u8, metadata: [71]u8 };

    fn edge(
        dir: std.Io.Dir,
        parent: []const u8,
        child: []const u8,
        state: u8,
        seconds: i64,
    ) !usize {
        var path_buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(
            &path_buf,
            "brain/{s}/.system_generated/subagents/{s}.json",
            .{ parent, child },
        );
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(
            &body_buf,
            "{{\"conversationId\":\"{s}\",\"state\":\"{c}\"}}\n",
            .{ child, state },
        );
        return stamped(dir, path, body, seconds);
    }

    fn stamped(dir: std.Io.Dir, path: []const u8, body: []const u8, seconds: i64) !usize {
        try tree.write(dir, path, body);
        const file = try dir.openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        const stamp: std.Io.Timestamp = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s };
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
        return body.len;
    }

    fn observe(
        dir: std.Io.Dir,
        args: *const ObserveArgs,
        plans: *const seq.compiled_plan.PlanSet,
        discovery: usize,
        streaming: bool,
    ) !Digests {
        var run = try executeGraphObservation(io, dir, a, args, plans, &empty_test_bindings);
        defer run.deinit(a);
        const parsed: usize = if (streaming) 1 else 2;
        const opened: usize = if (streaming) 3 else 1;
        try tree.check(&run, parsed, opened, parsed * tree.first.len);
        try std.testing.expectEqual(opened * tree.first.len + discovery, run.discovery_bytes_read);
        if (!streaming) {
            try std.testing.expectEqual(2, run.result.row_count);
            try std.testing.expectEqualStrings(tree.leaf, run.result.rows().row(1)[0].string);
        }
        return .{ .corpus = run.corpus_digest, .metadata = run.source_metadata_digest };
    }
};

const UnreadSeeds = struct {
    const tree = TranscriptFamily;
    const f = FamilySidecars;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const epoch = 1_600_000_000;
    const worker = ReopenedTranscript.moved;
    const selected = "brain/" ++ tree.mid ++ tree.suffix;
    const other = "brain/" ++ tree.leaf ++ tree.suffix;
    const note = "annotations/" ++ tree.leaf ++ ".pbtxt";
    const title = "title: \"a\"";

    dir: std.Io.Dir,
    args: ObserveArgs,
    plans: *const seq.compiled_plan.PlanSet,
    opens: usize,
    corpus: usize,
    discovery: usize,

    fn load(dir: std.Io.Dir, env: *std.process.Environ.Map) !seq.compiled_plan.PlanSet {
        const source = try std.mem.replaceOwned(
            u8,
            a,
            phase0_lineage_repo_def,
            "[\"root\",\"repo\"]",
            "[\"root\",\"repo\",\"path\",\"session-id\"]",
        );
        defer a.free(source);
        try dir.writeFile(io, .{ .sub_path = "graph.json", .data = source });
        return loadDefinition(io, dir, a, env, "graph.json", .{});
    }

    fn observe(self: @This(), annotation: usize, unreadable: bool) !f.Digests {
        var run = try executeGraphObservation(
            io,
            self.dir,
            a,
            &self.args,
            self.plans,
            &empty_test_bindings,
        );
        defer run.deinit(a);
        try tree.check(&run, 1, self.opens, self.corpus);
        try std.testing.expectEqual(self.discovery + annotation, run.discovery_bytes_read);
        const unread = run.antigravity_limitations.annotation_unreadable;
        try std.testing.expectEqual(@intFromBool(unreadable), unread);
        try std.testing.expectEqual(1, run.corpus_sessions);
        return .{ .corpus = run.corpus_digest, .metadata = run.source_metadata_digest };
    }

    fn check(self: @This(), path: []const u8) !void {
        const before = try self.observe(try f.stamped(self.dir, path, title, epoch), false);
        const updated = "title: \"b\"";
        const edited = try self.observe(try f.stamped(self.dir, path, updated, epoch), false);
        try expectEdit(before, edited);
        const touched = try self.observe(try f.stamped(self.dir, path, updated, epoch + 1), false);
        try std.testing.expectEqual(edited.corpus, touched.corpus);
        try std.testing.expect(!std.mem.eql(u8, &edited.metadata, &touched.metadata));
        const corrupt = try self.observe(try f.stamped(self.dir, path, "\xff", epoch), true);
        try std.testing.expect(!std.mem.eql(u8, &before.corpus, &corrupt.corpus));
        const restored = try self.observe(try f.stamped(self.dir, path, title, epoch), false);
        try std.testing.expectEqualDeep(before, restored);
    }

    fn expectEdit(before: f.Digests, after: f.Digests) !void {
        try std.testing.expectEqual(before.metadata, after.metadata);
        try std.testing.expect(!std.mem.eql(u8, &before.corpus, &after.corpus));
    }
};

test "Antigravity --session-id binds unrelated unread seeds around the parsed path" {
    const s = UnreadSeeds;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var env = std.process.Environ.Map.init(s.a);
    defer env.deinit();
    var plans = try s.load(dir, &env);
    defer plans.deinit(s.a);
    const args = testObservation(.{ .root = "brain", .session_id = tree.mid, .environment = &env });
    try tree.write(dir, s.selected, tree.first);
    inline for (.{ tree.root, tree.leaf }) |id| {
        const path = "brain/" ++ id ++ tree.suffix;
        const annotation = "annotations/" ++ id ++ ".pbtxt";
        try tree.write(dir, path, tree.first);
        const scope = s{
            .dir = dir,
            .args = args,
            .plans = &plans,
            .opens = 2,
            .corpus = tree.first.len,
            .discovery = 2 * tree.first.len,
        };
        try scope.check(annotation);
        try dir.deleteFile(s.io, path);
        try dir.deleteFile(s.io, annotation);
    }
}

test "Antigravity --path binds an unread sibling annotation with its own mtime" {
    const s = UnreadSeeds;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var env = std.process.Environ.Map.init(s.a);
    defer env.deinit();
    var plans = try s.load(dir, &env);
    defer plans.deinit(s.a);
    try tree.write(dir, "brain/" ++ tree.root ++ tree.suffix, tree.first);
    const edge = try s.f.edge(dir, tree.root, tree.leaf, 'a', s.epoch);
    _ = try s.f.edge(dir, tree.root, tree.mid, 'a', s.epoch);
    try tree.write(dir, s.selected, s.worker);
    try tree.write(dir, s.other, s.worker);
    const path = try dir.realPathFileAlloc(s.io, s.selected, s.a);
    defer s.a.free(path);
    const scope = s{
        .dir = dir,
        .args = testObservation(.{ .path = path, .environment = &env }),
        .plans = &plans,
        .opens = 7,
        .corpus = s.worker.len + edge + tree.first.len,
        .discovery = 3 * (tree.first.len + s.worker.len) + 4 * edge,
    };
    try scope.check(s.note);
}

test "Antigravity --session-id binds the unread worker sidecar and discovery prefix" {
    const s = UnreadSeeds;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var env = std.process.Environ.Map.init(s.a);
    defer env.deinit();
    var plans = try s.load(dir, &env);
    defer plans.deinit(s.a);
    try tree.write(dir, s.selected, tree.first);
    try tree.write(dir, "brain/" ++ tree.root ++ tree.suffix, tree.first);
    const edge = try s.f.edge(dir, tree.root, tree.leaf, 'a', s.epoch);
    _ = try s.f.stamped(dir, s.other, s.worker, s.epoch);
    const scope = s{
        .dir = dir,
        .args = testObservation(.{ .root = "brain", .session_id = tree.mid, .environment = &env }),
        .plans = &plans,
        .opens = 4,
        .corpus = tree.first.len,
        .discovery = 3 * tree.first.len + s.worker.len + edge,
    };
    const first = try scope.observe(0, false);
    _ = try s.f.edge(dir, tree.root, tree.leaf, 'b', s.epoch);
    const edited = try scope.observe(0, false);
    try s.expectEdit(first, edited);
    _ = try s.f.edge(dir, tree.root, tree.leaf, 'b', s.epoch + 1);
    const touched = try scope.observe(0, false);
    try std.testing.expectEqual(edited.corpus, touched.corpus);
    try std.testing.expect(!std.mem.eql(u8, &edited.metadata, &touched.metadata));
    const replacement = try std.mem.replaceOwned(u8, s.a, s.worker, "content=go", "content=ok");
    defer s.a.free(replacement);
    _ = try s.f.stamped(dir, s.other, replacement, s.epoch);
    try s.expectEdit(touched, try scope.observe(0, false));
}

test "Antigravity unread seeds distinguish a repo probe from an unobserved tail" {
    const s = UnreadSeeds;
    const body = CachedAdmission.body;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var env = std.process.Environ.Map.init(s.a);
    defer env.deinit();
    var plans = try s.load(dir, &env);
    defer plans.deinit(s.a);
    try s.tree.write(dir, s.selected, body);
    _ = try s.f.stamped(dir, s.other, body, s.epoch);
    const args = testObservation(.{
        .root = "brain",
        .session_id = s.tree.mid,
        .environment = &env,
    });
    const scope = s{
        .dir = dir,
        .args = args,
        .plans = &plans,
        .opens = 2,
        .corpus = body.len,
        .discovery = 2 * body.len,
    };
    var probed = scope;
    probed.args.selectors.repo = "/";
    probed.opens += 2;
    probed.discovery += 2 * body.len;
    const first = try scope.observe(0, false);
    const read = try probed.observe(0, false);
    const changed = try std.mem.replaceOwned(u8, s.a, body, "/repo-a", "/repo-b");
    defer s.a.free(changed);
    _ = try s.f.stamped(dir, s.other, changed, s.epoch);
    try std.testing.expectEqualDeep(first, try scope.observe(0, false));
    try s.expectEdit(read, try probed.observe(0, false));
    probed.args.selectors.repo = "/repo-a";
    const excluded = try probed.observe(0, false);
    const bytes = try s.f.stamped(dir, s.note, "\xff", s.epoch);
    try std.testing.expectEqualDeep(excluded, try probed.observe(bytes, false));
}

test "Antigravity graph --path binds family sidecar bytes and mtimes across missing logs" {
    const f = FamilySidecars;
    const tree = TranscriptFamily;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    for ([_]bool{ false, true }) |streaming| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = tmp.dir;
        const root_log = "brain/" ++ tree.root ++ tree.suffix;
        try tree.write(dir, root_log, tree.first);
        try tree.write(dir, "brain/" ++ tree.leaf ++ tree.suffix, tree.first);
        const selected = try dir.realPathFileAlloc(io, root_log, a);
        defer a.free(selected);
        const args = testObservation(.{ .path = selected, .environment = &env });
        const definition = if (streaming)
            @embedFile("fixtures/claude/observations/family-lineage.json")
        else
            f.graph;
        try dir.writeFile(io, .{ .sub_path = "graph.json", .data = definition });
        var plans = try loadDefinition(io, dir, a, &env, "graph.json", .{});
        defer plans.deinit(a);
        plans.definition_plan.bounds.max_input_bytes = tree.first.len * 2;
        const epoch = 1_600_000_000;
        for ([_][]const u8{ tree.leaf, tree.mid }) |target| {
            const next = if (std.mem.eql(u8, target, tree.mid))
                try f.edge(dir, tree.mid, tree.leaf, 'X', epoch)
            else
                0;
            const bytes = next + try f.edge(dir, tree.root, target, 'A', epoch);
            const first = try f.observe(dir, &args, &plans, bytes, streaming);
            _ = try f.edge(dir, tree.root, target, 'B', epoch);
            const edited = try f.observe(dir, &args, &plans, bytes, streaming);
            try std.testing.expect(!std.mem.eql(u8, &first.corpus, &edited.corpus));
            try std.testing.expectEqual(first.metadata, edited.metadata);
            _ = try f.edge(dir, tree.root, target, 'B', epoch + 1);
            const touched = try f.observe(dir, &args, &plans, bytes, streaming);
            try std.testing.expectEqual(edited.corpus, touched.corpus);
            try std.testing.expect(!std.mem.eql(u8, &edited.metadata, &touched.metadata));
            if (next == 0) {
                try dir.deleteFile(io, "brain/" ++ tree.root ++
                    "/.system_generated/subagents/" ++ tree.leaf ++ ".json");
            }
        }
        const alternate = "92000000-0000-4000-8000-000000000004";
        const size = try f.edge(dir, tree.root, alternate, 'C', epoch);
        _ = try f.edge(dir, alternate, tree.leaf, 'D', epoch);
        const ordered = try f.observe(dir, &args, &plans, 3 * size, streaming);
        try dir.deleteFile(io, "brain/" ++ tree.root ++
            "/.system_generated/subagents/" ++ tree.mid ++ ".json");
        _ = try f.edge(dir, tree.root, tree.mid, 'B', epoch + 1);
        _ = try f.edge(dir, alternate, tree.leaf, 'E', epoch + 1);
        const reordered = try f.observe(dir, &args, &plans, 3 * size, streaming);
        try std.testing.expectEqualDeep(ordered, reordered);
        _ = try f.edge(dir, tree.mid, tree.leaf, 'Y', epoch);
        const changed = try f.observe(dir, &args, &plans, 3 * size, streaming);
        try std.testing.expect(!std.mem.eql(u8, &changed.corpus, &ordered.corpus));
    }
}

fn writeEncodedRoot(dir: std.Io.Dir, encoded_size: usize) !void {
    const tree = TranscriptFamily;
    const a = std.testing.allocator;
    const bytes = try a.alloc(u8, encoded_size);
    defer a.free(bytes);
    const skip = bytes[0 .. bytes.len - 9 - tree.first.len];
    @memset(skip, 0);
    @memcpy(skip[0..4], "\x50\x2a\x4d\x18");
    std.mem.writeInt(u32, skip[4..8], @intCast(skip.len - 8), .little);
    const frame = bytes[skip.len..];
    @memcpy(frame[0..6], "\x28\xb5\x2f\xfd\x00\x40");
    std.mem.writeInt(u24, frame[6..9], tree.first.len * 8 + 1, .little);
    @memcpy(frame[9..], tree.first);
    try tree.write(dir, "brain/" ++ tree.root ++ tree.suffix ++ ".zst", bytes);
}

test "Antigravity cached ancestor headers obey the same encoded cap as direct reads" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const sizes = try tree.generate(dir);
    try dir.deleteFile(io, "brain/" ++ tree.root ++ tree.suffix);
    const bound = 4096;
    const parse = seq.trace_adapter.parseRelationsFileSelected;
    inline for (1..3) |depth| {
        const path = "brain/" ++ tree.ids[depth] ++ tree.suffix;
        const exact = 1024 * 1024 + 2 * (bound - sizes[depth] + tree.first.len);
        for ([_]usize{ exact, exact + 1, 2 * 1024 * 1024 }) |encoded| {
            try writeEncodedRoot(dir, encoded);
            const discover = seq.trace_adapter.discoverSessionIdentity;
            var identity = try discover(io, dir, a, path, .{}, null);
            defer identity.deinit(a);
            try std.testing.expectEqualStrings(tree.root, identity.root_session_id.?);
            for ([_]bool{ false, true }) |cached| {
                var opts = seq.trace_adapter.Options{ .max_input_bytes = bound };
                if (cached) opts.antigravity_discovery = &identity.antigravity_discovery.?;
                const other = seq.trace_adapter.SessionSelection{ .repo = "/other" };
                const skip = try parse(io, dir, a, &.{.messages}, path, opts, other);
                try std.testing.expect(skip.parsed == null);
                const filters = [_]?seq.trace_adapter.SessionSelection{
                    null, .{ .repo = "/repo" },
                };
                for (filters) |filter| {
                    var result = parse(io, dir, a, &.{.messages}, path, opts, filter) catch |err| {
                        if (encoded > exact and err == error.ObservationInputByteBoundExceeded)
                            continue;
                        return err;
                    };
                    defer result.parsed.?.deinit(a);
                    try std.testing.expectEqual(exact, encoded);
                    try std.testing.expectEqual(sizes[depth], result.parsed.?.metrics.bytes_read);
                    const count: usize = if (cached) 0 else depth;
                    try std.testing.expectEqual(count, result.ancestor_opened);
                }
            }
        }
    }
}

test "Antigravity deferred repo match applies the admitted ancestor cap to the full body" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const path = "brain/" ++ tree.mid ++ tree.suffix;
    const parent = "brain/" ++ tree.root ++ "/.system_generated/subagents/";
    const side = "{\"conversationId\":\"" ++ tree.mid ++ "\"}\n";
    const annotation = "title: \"worker\"\n";
    const body = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ tree.root ++ " content=x\"}\n" ++
        CachedAdmission.body[tree.first.len..];
    try tree.write(dir, path, body);
    try tree.write(dir, parent ++ tree.mid ++ ".json", side);
    try tree.write(dir, "annotations/" ++ tree.mid ++ ".pbtxt", annotation);
    const opts = seq.trace_adapter.Options{
        .max_input_bytes = 4096,
        .repo_probe_max_input_bytes = 8192,
    };
    const consumed = body.len + side.len + annotation.len;
    const exact = 1024 * 1024 + 2 * (opts.max_input_bytes - consumed);
    const parse = seq.trace_adapter.parseRelationsFileSelected;
    for ([_]usize{ exact, exact + 1 }) |encoded| {
        try writeEncodedRoot(dir, encoded);
        for ([_][]const u8{ "/other", "/repo-a" }) |repo| {
            const accept = std.mem.eql(u8, repo, "/repo-a");
            const filter = seq.trace_adapter.SessionSelection{ .repo = repo };
            var probe = parse(io, dir, a, &.{.messages}, path, opts, filter) catch |err| {
                if (accept and encoded > exact and err == error.ObservationInputByteBoundExceeded)
                    continue;
                return err;
            };
            defer probe.parsed.?.deinit(a);
            try std.testing.expect(!accept or encoded == exact);
            try std.testing.expect(probe.deferred_antigravity_repo);
            try std.testing.expectEqualStrings("/repo-a", probe.parsed.?.trace.session.cwd.?);
            const bytes = probe.parsed.?.metrics.bytes_read;
            try std.testing.expectEqual(consumed + tree.first.len, bytes);
        }
    }
}

test "Antigravity prefetch applies the encoded ancestor cap after earlier workers spend spare" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const sizes = try tree.generate(dir);
    try dir.deleteFile(io, "brain/" ++ tree.root ++ tree.suffix);
    const bound = 4096;
    const total = sizes[1] + sizes[2];
    const exact = 1024 * 1024 + 2 * (bound - total + tree.first.len);
    try dir.writeFile(io, .{ .sub_path = "graph.json", .data = phase0_lineage_repo_def });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var graph = try loadDefinition(io, dir, a, &env, "graph.json", .{});
    defer graph.deinit(a);
    graph.definition_plan.bounds.max_input_bytes = bound;
    const schedule = (try seq.relation_graph.streamingLineagePlan(
        a,
        &graph.definition_plan,
        &graph.native_plan,
        "rows",
    )).?;
    const args = testObservation(.{ .root = "brain", .repo = "/repo", .environment = &env });
    for ([_]usize{ exact, exact + 1 }) |encoded| {
        try writeEncodedRoot(dir, encoded);
        var run = executeStreamingGraphObservation(
            io,
            dir,
            a,
            &args,
            &graph,
            &empty_test_bindings,
            schedule,
        ) catch |err| {
            if (encoded > exact and err == error.ObservationInputByteBoundExceeded) continue;
            return err;
        };
        defer run.deinit(a);
        try std.testing.expectEqual(exact, encoded);
        try std.testing.expectEqual(total, run.bytes_read - run.discovery_bytes_read);
    }
}

test "Antigravity counts each ancestor open across selection, rejection and streaming reuse" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const tree = TranscriptFamily;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const sizes = try tree.generate(dir);
    const total = sizes[0] + sizes[1] + sizes[2];
    try dir.writeFile(io, .{ .sub_path = "linear.json", .data = phase0_sessions_def });
    try dir.writeFile(io, .{ .sub_path = "graph.json", .data = phase0_lineage_repo_def });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var linear = try loadDefinition(io, dir, a, &env, "linear.json", .{});
    defer linear.deinit(a);
    var graph = try loadDefinition(io, dir, a, &env, "graph.json", .{});
    defer graph.deinit(a);
    const bindings = &empty_test_bindings;
    var program = try seq.execution.compile(
        a,
        &linear.definition_plan,
        &linear.native_plan,
        bindings,
        "rows",
    );
    defer program.deinit(a);
    var out: [10]seq.execution.Value = undefined;
    inline for (tree.ids, 0..) |id, depth| {
        const path = "brain/" ++ id ++ tree.suffix;
        const args = testObservation(.{ .path = path, .environment = &env });
        linear.definition_plan.bounds.max_input_bytes = sizes[depth];
        var selected = try executeObservation(io, dir, a, &args, &linear, &program, &out);
        defer selected.deinit(a);
        try tree.check(&selected, 1, depth, sizes[depth]);
    }
    const schedule = (try seq.relation_graph.streamingLineagePlan(
        a,
        &graph.definition_plan,
        &graph.native_plan,
        "rows",
    )).?;
    graph.definition_plan.bounds.max_input_bytes = total;
    for ([_]?[]const u8{ null, "/other" }) |repo| {
        const args = testObservation(.{ .root = "brain", .repo = repo, .environment = &env });
        const corpus: usize = if (repo == null) 3 else 0;
        const bytes = if (repo == null) total else 0;
        var full = try executeMaterializedGraphObservation(io, dir, a, &args, &graph, bindings);
        defer full.deinit(a);
        try tree.check(&full, corpus, 6 - corpus, bytes);
        var streamed = try executeStreamingGraphObservation(
            io,
            dir,
            a,
            &args,
            &graph,
            bindings,
            schedule,
        );
        defer streamed.deinit(a);
        try tree.check(&streamed, corpus, if (repo == null) 6 else 7, bytes);
        try std.testing.expectEqual(full.corpus_digest, streamed.corpus_digest);
        try std.testing.expectEqual(full.source_metadata_digest, streamed.source_metadata_digest);
    }
}

const CachedAdmission = struct {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"{\\\"conversationId\\\":\\\"91000000-0000-4000-8000-000000000099\\\"," ++
        "\\\"workspaceUris\\\":[\\\"file:///repo-a\\\"]}\"}\n";
    const block: u24 = body.len * 8 + 1;
    const zst = "\x28\xb5\x2f\xfd\x00\x40" ++
        [_]u8{ @truncate(block), @truncate(block >> 8), @truncate(block >> 16) } ++ body;

    fn generate(dir: std.Io.Dir, index: usize, seed: usize) !usize {
        const id = try allocator.print("91000000-0000-4000-8000-{d:0>12}", .{index});
        defer allocator.free(id);
        const logs = try allocator.print("brain/{s}/.system_generated/logs", .{id});
        defer allocator.free(logs);
        try dir.createDirPath(io, logs);
        const compressed = seed & 1 != 0 and index == 1;
        const ext = if (compressed) ".zst" else "";
        const path = try allocator.print("{s}/transcript_full.jsonl{s}", .{ logs, ext });
        defer allocator.free(path);
        try dir.writeFile(io, .{ .sub_path = path, .data = if (compressed) zst else body });
        const annotation = try allocator.print("annotations/{s}.pbtxt", .{id});
        defer allocator.free(annotation);
        const title = "title: \"Budget\"\n" ++ @as([1024]u8, @splat(' '));
        const len = 16 + (seed * 149 + index * 79) % 1024;
        try dir.writeFile(io, .{ .sub_path = annotation, .data = title[0..len] });
        return body.len + len;
    }

    fn check(dir: std.Io.Dir, seed: usize, count: usize, repo: ?[]const u8) !void {
        try dir.createDirPath(io, "annotations");
        var total: usize = 0;
        var largest: usize = 0;
        for (1..count + 1) |index| {
            const size = try generate(dir, index, seed);
            largest = @max(largest, size);
            total += size;
        }
        try dir.writeFile(io, .{ .sub_path = "linear.json", .data = phase0_sessions_def });
        try dir.writeFile(io, .{ .sub_path = "graph.json", .data = phase0_lineage_repo_def });
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        var linear = try loadDefinition(io, dir, allocator, &env, "linear.json", .{});
        defer linear.deinit(allocator);
        var graph = try loadDefinition(io, dir, allocator, &env, "graph.json", .{});
        defer graph.deinit(allocator);
        const bindings = &empty_test_bindings;
        const schedule = (try seq.relation_graph.streamingLineagePlan(
            allocator,
            &graph.definition_plan,
            &graph.native_plan,
            "rows",
        )).?;
        var program = try seq.execution.compile(
            allocator,
            &linear.definition_plan,
            &linear.native_plan,
            bindings,
            "rows",
        );
        defer program.deinit(allocator);
        const a = allocator;
        var out: [10]seq.execution.Value = undefined;
        const args = testObservation(.{ .root = "brain", .repo = repo, .environment = &env });
        const rejected = repo != null and !std.mem.eql(u8, repo.?, "/repo-a");
        const required = if (rejected) largest else total;
        for ([_]usize{ required, required - 1 }) |bound| {
            linear.definition_plan.bounds.max_input_bytes = bound;
            graph.definition_plan.bounds.max_input_bytes = bound;
            const law = Law{
                .fails = bound < required,
                .corpus = if (rejected) 0 else total,
                .rejected = if (rejected) total else 0,
                .extra = count * body.len * @as(usize, if (!rejected and repo != null) 2 else 1),
            };
            const direct = try law.expect(
                executeObservation(io, dir, allocator, &args, &linear, &program, &out),
                false,
            );
            const materialized = try law.expect(
                executeMaterializedGraphObservation(io, dir, allocator, &args, &graph, bindings),
                false,
            );
            const streamed = try law.expect(
                executeStreamingGraphObservation(io, dir, a, &args, &graph, bindings, schedule),
                true,
            );
            try std.testing.expectEqualDeep(direct, materialized);
            try std.testing.expectEqualDeep(direct, streamed);
        }
    }

    const Digests = struct { corpus: [71]u8, metadata: [71]u8 };

    const Law = struct {
        fails: bool,
        corpus: usize,
        rejected: usize,
        extra: usize,

        fn expect(law: Law, result: anyerror!ObservationExecution, streaming: bool) !?Digests {
            var run = result catch |err| {
                if (law.fails and err == error.ObservationInputByteBoundExceeded) return null;
                return err;
            };
            defer run.deinit(allocator);
            try std.testing.expect(!law.fails);
            try std.testing.expectEqual(law.corpus, run.bytes_read - run.discovery_bytes_read);
            const overhead = if (streaming) law.extra else 0;
            try std.testing.expectEqual(law.rejected + overhead, run.discovery_bytes_read);
            return .{ .corpus = run.corpus_digest, .metadata = run.source_metadata_digest };
        }
    };
};

test "README max_input_bytes and discovery stats charge admitted Antigravity metadata once" {
    for (0..12) |seed| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const count: usize = if (seed & 2 != 0) 4 else 1;
        const repo: ?[]const u8 = switch (seed / 4) {
            0 => null,
            1 => "/repo-a",
            else => "/other",
        };
        errdefer std.debug.print("cached admission seed {d}\n", .{seed});
        try CachedAdmission.check(tmp.dir, seed, count, repo);
    }
}

test "physical and graph discovery use the roots bound to observation selection" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", home);
    const first = ".gemini/antigravity/brain";
    const second = ".gemini/antigravity-cli/brain";
    var args = testObservation(.{ .environment = &env, .source = .antigravity });
    defer args.deinit(allocator);
    try tmp.dir.createDirPath(io, first);
    try args.resolveRoots(allocator, io, tmp.dir);
    try std.testing.expect(std.mem.endsWith(u8, args.selection().root.?, first));
    try tmp.dir.createDirPath(io, second);
    const name = "/91000000-0000-4000-8000-000000000001.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = second ++ name, .data = CachedAdmission.body });
    var reads = seq.native.DiscoveryReads{};
    var linear = try resolvePhysicalPaths(allocator, io, tmp.dir, &args, &reads);
    defer seq.native.freePaths(allocator, &linear);
    try std.testing.expectEqual(0, linear.items.len);
    var graph = try resolveGraphPaths(allocator, io, tmp.dir, &args, false, &reads, null);
    defer seq.native.freePaths(allocator, &graph);
    try std.testing.expectEqual(0, graph.items.len);
    var fresh = testObservation(.{ .environment = &env, .source = .antigravity });
    defer fresh.deinit(allocator);
    try fresh.resolveRoots(allocator, io, tmp.dir);
    var both = try resolvePhysicalPaths(allocator, io, tmp.dir, &fresh, &reads);
    defer seq.native.freePaths(allocator, &both);
    try std.testing.expectEqual(1, both.items.len);
}

test "streaming rechecks deferred workspace membership on reopened transcripts" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "annotations");
    _ = try CachedAdmission.generate(tmp.dir, 1, 0);
    const relative = "brain/91000000-0000-4000-8000-000000000001/" ++
        ".system_generated/logs/transcript_full.jsonl";
    const path = try tmp.dir.realPathFileAlloc(io, relative, allocator);
    defer allocator.free(path);
    var identity = try seq.trace_adapter.discoverSessionIdentity(
        io,
        tmp.dir,
        allocator,
        path,
        .{},
        null,
    );
    defer identity.deinit(allocator);
    var matcher = try seq.trace_core.git_repo.RepoMatcher.init(
        io,
        tmp.dir,
        allocator,
        "/main",
        false,
    );
    defer matcher.deinit(allocator);
    try matcher.worktree_roots.ensureUnusedCapacity(allocator, 1);
    matcher.worktree_roots.appendAssumeCapacity(try allocator.dupe(u8, "/repo-a"));
    for ([_][]const u8{ "/repo-a", "/repo-b", "/main" }) |repo| {
        const task = StreamingParseTask{
            .io = io,
            .dir = tmp.dir,
            .path = path,
            .relation = .sessions,
            .options = .{
                .max_input_bytes = 4096,
                .as_of_ns = 0,
                .repo_matcher = if (std.mem.eql(u8, repo, "/main")) &matcher else null,
            },
            .reserved_bytes = 4096,
            .repo = repo,
        };
        var result = try task.parse(allocator, task.options.max_input_bytes);
        defer discardSelected(allocator, &result);
        try std.testing.expect(result.parsed != null);
        const validation = task.validateReopened(&identity, &result);
        if (!std.mem.eql(u8, repo, "/repo-b")) {
            _ = try validation;
        } else try std.testing.expectError(error.ObservationSourceChanged, validation);
    }
}

test "ambiguous lineage paths probe only the selected format before invalid fallback" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", "/nonexistent/caf\xe9");
    try tmp.dir.writeFile(io, .{ .sub_path = "lineage.json", .data = phase0_lineage_repo_def });
    var plans = try loadDefinition(io, tmp.dir, a, &env, "lineage.json", .{});
    defer plans.deinit(a);
    const bindings: definition_core.parameters.Bindings = .{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    const sched = (try seq.relation_graph.streamingLineagePlan(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    const logs = "brain/90000000-0000-4000-8000-000000000002/.system_generated/logs";
    try tmp.dir.createDirPath(io, logs);
    const base = try tmp.dir.realPathFileAlloc(io, logs, a);
    defer a.free(base);
    for ([_][]const u8{ "transcript_full.jsonl", "transcript_full.jsonl.zst" }) |name| {
        const path = try std.fs.path.join(a, &.{ base, name });
        defer a.free(path);
        const args = testObservation(.{ .path = path, .environment = &env });
        for ([_]?[]const u8{
            null,
            "{bad json}\n",
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"other\"}}\n",
        }) |content| {
            if (content) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
            try std.testing.expectError(
                error.ObservationSelectionNotUtf8,
                executeStreamingGraphObservation(io, tmp.dir, a, &args, &plans, &bindings, sched),
            );
            try std.testing.expectError(
                error.ObservationSelectionNotUtf8,
                executeMaterializedGraphObservation(io, tmp.dir, a, &args, &plans, &bindings),
            );
        }
    }
}

test "lineage paths admit whitespace-only canonical files without double-charging" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", "/nonexistent/caf\xe9");
    try tmp.dir.writeFile(io, .{ .sub_path = "lineage.json", .data = phase0_lineage_repo_def });
    var plans = try loadDefinition(io, tmp.dir, a, &env, "lineage.json", .{});
    defer plans.deinit(a);
    const bindings: definition_core.parameters.Bindings = .{
        .items = &.{},
        .values_digest = @splat('0'),
    };
    const sched = (try seq.relation_graph.streamingLineagePlan(
        a,
        &plans.definition_plan,
        &plans.native_plan,
        "rows",
    )).?;
    const logs = "brain/90000000-0000-4000-8000-000000000003/.system_generated/logs";
    try tmp.dir.createDirPath(io, logs);
    const base = try tmp.dir.realPathFileAlloc(io, logs, a);
    defer a.free(base);
    const path = try std.fs.path.join(a, &.{ base, "transcript_full.jsonl" });
    defer a.free(path);
    const bad = testObservation(.{ .path = path, .environment = &env });
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "  \n" });
    var blank_s = try executeStreamingGraphObservation(
        io,
        tmp.dir,
        a,
        &bad,
        &plans,
        &bindings,
        sched,
    );
    defer blank_s.deinit(a);
    var blank_m = try executeMaterializedGraphObservation(io, tmp.dir, a, &bad, &plans, &bindings);
    defer blank_m.deinit(a);
    const row = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"hi\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = row });
    var good_env = std.process.Environ.Map.init(a);
    defer good_env.deinit();
    try good_env.put("CODEX_HOME", "/tmp");
    const good = testObservation(.{ .path = path, .environment = &good_env });
    const run = executeStreamingGraphObservation;
    var res_bad = try run(io, tmp.dir, a, &bad, &plans, &bindings, sched);
    defer res_bad.deinit(a);
    var res_good = try run(io, tmp.dir, a, &good, &plans, &bindings, sched);
    defer res_good.deinit(a);
    try std.testing.expectEqual(res_good.files_opened, res_bad.files_opened);
    try std.testing.expectEqual(res_good.discovery_files_opened, res_bad.discovery_files_opened);
    try std.testing.expectEqual(res_good.bytes_read, res_bad.bytes_read);
    try std.testing.expectEqual(res_good.discovery_bytes_read, res_bad.discovery_bytes_read);
}

const ReopenedTranscript = struct {
    const tree = TranscriptFamily;
    const path = "brain/" ++ tree.leaf ++ tree.suffix;
    const codex = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"" ++ tree.leaf ++ "\"}}\n";
    const worker_start = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=";
    const worker_end = " content=go\"}\n";
    const worker = worker_start ++ tree.mid ++ worker_end;
    const moved = worker_start ++ tree.root ++ worker_end;

    fn reopen(dir: std.Io.Dir, before: []const u8, after: []const u8) !void {
        return reopenSelected(dir, before, after, null);
    }

    fn reopenSelected(
        dir: std.Io.Dir,
        before: []const u8,
        after: []const u8,
        repo: ?[]const u8,
    ) !void {
        const io = std.testing.io;
        const allocator = std.testing.allocator;
        try tree.write(dir, path, before);
        var identity = try seq.trace_adapter.discoverSessionIdentity(
            io,
            dir,
            allocator,
            path,
            .{},
            repo,
        );
        defer identity.deinit(allocator);
        try std.testing.expect(identity.repo_matches);
        var task = StreamingParseTask{
            .io = io,
            .dir = dir,
            .path = path,
            .relation = .messages,
            .options = .{ .max_input_bytes = 4096, .as_of_ns = 0 },
            .reserved_bytes = before.len,
            .session = identity.session_id,
            .repo = repo,
        };
        if (identity.antigravity_discovery) |*facts| task.options.antigravity_discovery = facts;
        try tree.write(dir, path, after);
        var selected = try task.parse(allocator, task.options.max_input_bytes);
        defer discardSelected(allocator, &selected);
        _ = try task.validateReopened(&identity, &selected);
    }
};

test "streaming reopens require the discovered adapter even when session ids agree" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = ReopenedTranscript;
    const changed = error.ObservationSourceChanged;
    try t.reopen(tmp.dir, t.codex, t.codex ++ "\n");
    const late_codex = "{}\n" ++ @as([255]u8, @splat('\n')) ++ t.codex;
    try t.reopen(tmp.dir, late_codex, late_codex);
    try t.reopen(tmp.dir, "", t.tree.first);
    try std.testing.expectError(changed, t.reopen(tmp.dir, t.tree.first, t.codex));
    try std.testing.expectError(changed, t.reopen(tmp.dir, t.codex, t.tree.first));
}

test "streaming reopens require the discovered control parent even under the same root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = ReopenedTranscript;
    const tree = t.tree;
    _ = try tree.generate(tmp.dir);
    try tree.write(
        tmp.dir,
        "brain/" ++ tree.root ++ "/.system_generated/subagents/" ++ tree.leaf ++ ".json",
        "{\"conversationId\":\"" ++ tree.leaf ++ "\",\"workspaceUris\":[\"file:///repo\"]}\n",
    );
    try t.reopen(tmp.dir, t.worker, t.worker ++ "\n");
    try t.reopen(tmp.dir, t.moved, t.moved);
    const changed = error.ObservationSourceChanged;
    try std.testing.expectError(changed, t.reopen(tmp.dir, t.worker, t.moved));
    try std.testing.expectError(changed, t.reopen(tmp.dir, t.worker, tree.first));
    try std.testing.expectError(changed, t.reopen(tmp.dir, tree.first, t.worker));
    try t.reopenSelected(tmp.dir, t.worker, t.worker, "/repo");
    try std.testing.expectError(changed, t.reopenSelected(tmp.dir, t.codex, t.worker, "/other"));
}

test "streaming reopens reject empty canonical roots becoming unresolved workers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = ReopenedTranscript;
    try t.reopen(tmp.dir, "", "");
    try std.testing.expectError(error.ObservationSourceChanged, t.reopen(tmp.dir, "", t.worker));
}

test "streaming reopens reject changed session ids and history boundaries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = ReopenedTranscript;
    const first = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"A\"";
    const fork = first ++ ",\"forked_from_id\":\"P\",\"subagent_history_start_ordinal\":";
    const before = fork ++ "2}}\n";
    try t.reopen(tmp.dir, before, before ++ "\n");
    const changed = error.ObservationSourceChanged;
    try std.testing.expectError(changed, t.reopen(tmp.dir, t.codex, first ++ "}}\n"));
    try std.testing.expectError(changed, t.reopen(tmp.dir, before, fork ++ "3}}\n"));
    const pag_a =
        \\{"ordinal":100,"type":"session_meta","payload":{"id":"A","forked_from_id":"P","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"P","end_ordinal_exclusive":100}}}
        \\
    ;
    const pag_b =
        \\{"ordinal":101,"type":"session_meta","payload":{"id":"A","forked_from_id":"P","history_mode":"paginated","forked_from_ordinal_exclusive":101,"history_base":{"thread_id":"P","end_ordinal_exclusive":101}}}
        \\
    ;
    try t.reopen(tmp.dir, pag_a, pag_a);
    try std.testing.expectError(changed, t.reopen(tmp.dir, pag_a, pag_b));
}

test "deferred workspace lookup rejects a different session on reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = ReopenedTranscript;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try t.tree.write(tmp.dir, t.path, t.tree.first);
    var identity = try seq.trace_adapter.discoverSessionIdentity(
        io,
        tmp.dir,
        allocator,
        t.path,
        .{},
        "/repo",
    );
    defer identity.deinit(allocator);
    try t.tree.write(tmp.dir, t.path, t.codex);
    try std.testing.expectError(
        error.ObservationSourceChanged,
        seq.trace_adapter.resolveSessionRepoMatch(
            io,
            tmp.dir,
            allocator,
            t.path,
            .{ .antigravity_discovery = &identity.antigravity_discovery.? },
            "/repo",
            &identity,
        ),
    );
}

const session_id_linear_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/sid-linear",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan"]},
    \\ "parameters":{},"selectors":["root","session-id"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"rows"}],
    \\ "projections":{"rows":{"relation":"rows","schema":"test/sid-linear/v1",
    \\   "fields":["session_id"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":32,"max_output_bytes":65536,"max_fold_states":4}}
;

const session_id_materialized_def =
    \\{"schema":"seq-observation-definition/v1","id":"test/sid-mat",
    \\ "requires":{"abi":"seq-observation-abi/v1","operators":["scan","derive"]},
    \\ "parameters":{},"selectors":["root","session-id"],"inputs":[],
    \\ "relations":[{"name":"sessions","fields":["session_id"]}],
    \\ "pipeline":[{"op":"scan","relation":"sessions","as":"src"},
    \\   {"op":"derive","input":"src","as":"rows","preserve_input":true,
    \\    "fields":[{"name":"tag","type":"string","nullable":false,"expr":"ok"}]}],
    \\ "projections":{"rows":{"relation":"rows","schema":"test/sid-mat/v1",
    \\   "fields":["session_id","tag"],"renderers":["json"]}},
    \\ "bounds":{"max_rows":32,"max_output_bytes":65536,"max_fold_states":4}}
;

fn runSessionIdStrategyCheck(
    dir: std.Io.Dir,
    env: *std.process.Environ.Map,
    linear: *const seq.compiled_plan.PlanSet,
    mat: *const seq.compiled_plan.PlanSet,
    stream: *const seq.compiled_plan.PlanSet,
    selectors: seq.native.Options,
    expect_found: bool,
) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var prog = try seq.execution.compile(
        a,
        &linear.definition_plan,
        &linear.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer prog.deinit(a);
    const out = try a.alloc(seq.execution.Value, 32);
    defer a.free(out);
    var opts = selectors;
    opts.environment = env;
    var lin_args = testObservation(opts);
    lin_args.projection = "rows";
    var mat_args = testObservation(opts);
    mat_args.projection = "rows";
    var str_args = testObservation(opts);
    str_args.projection = "rows";
    if (!expect_found) {
        try std.testing.expectError(
            error.SessionNotFound,
            executeObservation(io, dir, a, &lin_args, linear, &prog, out),
        );
        try std.testing.expectError(
            error.SessionNotFound,
            executeGraphObservation(io, dir, a, &mat_args, mat, &empty_test_bindings),
        );
        try std.testing.expectError(
            error.SessionNotFound,
            executeGraphObservation(io, dir, a, &str_args, stream, &empty_test_bindings),
        );
        return;
    }
    var r1 = try executeObservation(io, dir, a, &lin_args, linear, &prog, out);
    defer r1.deinit(a);
    var r2 = try executeGraphObservation(io, dir, a, &mat_args, mat, &empty_test_bindings);
    defer r2.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r1.corpus_sessions);
    try std.testing.expectEqual(@as(usize, 1), r2.corpus_sessions);
    if (opts.source == .antigravity) {
        var r3 = try executeGraphObservation(io, dir, a, &str_args, stream, &empty_test_bindings);
        defer r3.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), r3.corpus_sessions);
    }
}

test "observe --session-id rejects unparsed canonical antigravity and default-root foreign files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty_id = "c1000000-0000-4000-8000-000000000001";
    const codex_id = "c1000000-0000-4000-8000-000000000002";
    const valid_id = "c1000000-0000-4000-8000-000000000003";
    const brain = ".gemini/antigravity/brain";
    try TranscriptFamily.write(tmp.dir, brain ++ "/" ++ empty_id ++ TranscriptFamily.suffix, "");
    try TranscriptFamily.write(
        tmp.dir,
        brain ++ "/" ++ codex_id ++ TranscriptFamily.suffix,
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"" ++ codex_id ++ "\"}}\n",
    );
    try TranscriptFamily.write(
        tmp.dir,
        brain ++ "/" ++ valid_id ++ TranscriptFamily.suffix,
        TranscriptFamily.first,
    );
    const home_abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home_abs);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home_abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "lin.json", .data = session_id_linear_def });
    try tmp.dir.writeFile(io, .{ .sub_path = "mat.json", .data = session_id_materialized_def });
    var linear = try loadDefinition(io, tmp.dir, a, &env, "lin.json", .{});
    defer linear.deinit(a);
    var mat = try loadDefinition(io, tmp.dir, a, &env, "mat.json", .{});
    defer mat.deinit(a);
    var stream = try UnreadSeeds.load(tmp.dir, &env);
    defer stream.deinit(a);
    const cases = [_]struct { seq.native.Options, bool }{
        .{ .{ .root = brain, .session_id = empty_id }, false },
        .{ .{ .source = .antigravity, .session_id = empty_id }, false },
        .{ .{ .source = .antigravity, .session_id = codex_id }, false },
        .{ .{ .root = brain, .session_id = codex_id }, true },
    };
    for (cases) |c| {
        try runSessionIdStrategyCheck(tmp.dir, &env, &linear, &mat, &stream, c[0], c[1]);
    }
    try tmp.dir.deleteFile(io, brain ++ "/" ++ codex_id ++ TranscriptFamily.suffix);
    try runSessionIdStrategyCheck(
        tmp.dir,
        &env,
        &linear,
        &mat,
        &stream,
        .{ .source = .antigravity, .session_id = valid_id },
        true,
    );
}

fn writeMultiSourceObserveFixture(io: std.Io, dir: std.Io.Dir) !void {
    try dir.createDirPath(io, "codex/sessions/2026/12/19");
    try dir.createDirPath(io, "claude/projects/-r");
    try dir.createDirPath(io, "mixed");
    const cx =
        "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-19T10:00:00Z\"," ++
        "\"payload\":{\"id\":\"cx-m\",\"cwd\":\"/repo\"}}\n";
    const cl_id = "f2000000-0000-4000-8000-000000000002";
    const cl =
        "{\"type\":\"user\",\"uuid\":\"u1\",\"parentUuid\":null,\"sessionId\":\"" ++ cl_id ++
        "\",\"cwd\":\"/repo\",\"timestamp\":\"2026-12-19T10:01:00Z\"," ++
        "\"message\":{\"role\":\"user\",\"content\":\"hello\"}}\n";
    try dir.writeFile(io, .{ .sub_path = "codex/sessions/2026/12/19/cx.jsonl", .data = cx });
    try dir.writeFile(io, .{ .sub_path = "claude/projects/-r/" ++ cl_id ++ ".jsonl", .data = cl });
    try dir.writeFile(io, .{ .sub_path = "mixed/cx.jsonl", .data = cx });
    try dir.writeFile(io, .{ .sub_path = "mixed/" ++ cl_id ++ ".jsonl", .data = cl });
    const def_json =
        "{\"schema\":\"seq-observation-definition/v1\",\"id\":\"example/multi-test\"," ++
        "\"requires\":{\"abi\":\"seq-observation-abi/v1\",\"operators\":[\"scan\",\"project\"]}," ++
        "\"parameters\":{},\"selectors\":[\"root\"],\"inputs\":[]," ++
        "\"relations\":[{\"name\":\"sessions\",\"fields\":[\"session_id\",\"source_adapter\"]}]," ++
        "\"pipeline\":[{\"op\":\"scan\",\"relation\":\"sessions\",\"as\":\"s\"}," ++
        "{\"op\":\"project\",\"input\":\"s\",\"as\":\"rows\"," ++
        "\"fields\":[\"session_id\",\"source_adapter\"]}]," ++
        "\"projections\":{\"rows\":{\"relation\":\"rows\",\"schema\":\"example/multi/v1\"," ++
        "\"fields\":[\"session_id\",\"source_adapter\"],\"renderers\":[\"json\"]}}," ++
        "\"bounds\":{\"max_rows\":32,\"max_output_bytes\":65536,\"max_fold_states\":4}}";
    try dir.writeFile(io, .{ .sub_path = "def.json", .data = def_json });
}

test "observe --source all emits seq-multi-source/v1 while mixed --root stays strict" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    try writeMultiSourceObserveFixture(io, tmp.dir);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const codex_home = try std.fs.path.join(allocator, &.{ base, "codex" });
    defer allocator.free(codex_home);
    const claude_dir = try std.fs.path.join(allocator, &.{ base, "claude" });
    defer allocator.free(claude_dir);
    const cache_dir = try std.fs.path.join(allocator, &.{ base, "cache" });
    defer allocator.free(cache_dir);
    try env.put("HOME", base);
    try env.put("CODEX_HOME", codex_home);
    try env.put("CLAUDE_CONFIG_DIR", claude_dir);
    try env.put("SEQ_CACHE_DIR", cache_dir);
    var loaded = try loadDefinition(io, tmp.dir, allocator, &env, "def.json", .{});
    defer loaded.deinit(allocator);
    var prog = try seq.execution.compile(
        allocator,
        &loaded.definition_plan,
        &loaded.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer prog.deinit(allocator);
    const out = try allocator.alloc(seq.execution.Value, 64);
    defer allocator.free(out);
    var all_sources: seq.native.SourceSet = .{};
    try all_sources.add("all", error.DuplicateSourceOption);
    var multi_args = testObservation(.{ .sources = all_sources, .environment = &env });
    multi_args.projection = "rows";
    var multi_res = try executeObservation(
        io,
        tmp.dir,
        allocator,
        &multi_args,
        &loaded,
        &prog,
        out,
    );
    defer multi_res.deinit(allocator);
    try std.testing.expectEqualStrings("seq-multi-source/v1", multi_res.corpus_adapter);
    try std.testing.expectEqual(@as(usize, 2), multi_res.corpus_sessions);
    var mixed_args = testObservation(.{ .root = "mixed", .environment = &env });
    mixed_args.projection = "rows";
    try std.testing.expectError(
        error.MixedPhysicalSourceAdapters,
        executeObservation(io, tmp.dir, allocator, &mixed_args, &loaded, &prog, out),
    );
}

test "slotExceedsBudget flags every input whose sequential read would exceed the budget" {
    const allocator = std.testing.allocator;
    try std.testing.expect(slotExceedsBudget(.{
        .parsed = null,
        .file_opened = true,
        .discovery_bytes_read = 200,
    }, 100));
    try std.testing.expect(!slotExceedsBudget(.{
        .parsed = null,
        .file_opened = true,
        .discovery_bytes_read = 100,
    }, 100));
    try std.testing.expect(slotExceedsBudget(.{
        .parsed = null,
        .file_opened = true,
        .discovery_bytes_read = 0,
        .min_decoded_limit = 500,
    }, 499));
    try std.testing.expect(!slotExceedsBudget(.{
        .parsed = null,
        .file_opened = true,
        .discovery_bytes_read = 0,
        .min_decoded_limit = 500,
    }, 500));

    var trace = seq.trace_core.CanonicalSessionTrace{
        .session = try seq.trace_core.SessionRecord.init(allocator, "worker.jsonl"),
        .antigravity_discovery = .{
            .ancestry_bytes = 50,
            .ancestor_min_budget = 400,
        },
    };
    defer trace.deinit(allocator);
    const agy_parsed = seq.trace_adapter.ParsedTrace{
        .trace = trace,
        .metrics = .{ .bytes_read = 150, .lines_seen = 1 },
        .corpus_digest = @splat('0'),
        .source_mtime_ns = 0,
    };
    try std.testing.expect(slotExceedsBudget(.{
        .parsed = agy_parsed,
        .file_opened = true,
        .discovery_bytes_read = 0,
    }, 499));
    try std.testing.expect(!slotExceedsBudget(.{
        .parsed = agy_parsed,
        .file_opened = true,
        .discovery_bytes_read = 0,
    }, 500));
}

fn writeLimitAntigravityFixture(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
) !void {
    inline for (.{ "a", "b", "c" }, .{ 4096, 2, 2 }) |app, content_bytes| {
        const id = "92000000-0000-4000-8000-00000000000" ++ app;
        const content: [content_bytes]u8 = @splat('x');
        const logs = "apps/" ++ app ++ "/brain/" ++ id ++ "/.system_generated/logs";
        try dir.createDirPath(io, logs);
        try dir.writeFile(io, .{
            .sub_path = logs ++ "/transcript_full.jsonl",
            .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
                "\"status\":\"DONE\",\"created_at\":\"2026-12-19T10:00:00Z\",\"content\":\"" ++
                content ++ "\"}\n",
        });
        try seq.trace_core.sqlite_readonly.writeTestSummaryDb(
            io,
            dir,
            allocator,
            "apps/" ++ app ++ "/conversation_summaries.db",
            id,
            "[]",
            "t" ++ app,
            "p" ++ app,
        );
    }
    const def_json =
        "{\"schema\":\"seq-observation-definition/v1\",\"id\":\"example/limit-agy\"," ++
        "\"requires\":{\"abi\":\"seq-observation-abi/v1\"," ++
        "\"operators\":[\"scan\",\"limit\",\"project\"]}," ++
        "\"parameters\":{},\"selectors\":[\"root\"],\"inputs\":[]," ++
        "\"relations\":[{\"name\":\"sessions\",\"fields\":[\"session_id\"]}]," ++
        "\"pipeline\":[{\"op\":\"scan\",\"relation\":\"sessions\",\"as\":\"s\"}," ++
        "{\"op\":\"limit\",\"input\":\"s\",\"as\":\"l\",\"limit\":2}," ++
        "{\"op\":\"project\",\"input\":\"l\",\"as\":\"rows\",\"fields\":[\"session_id\"]}]," ++
        "\"projections\":{\"rows\":{\"relation\":\"rows\",\"schema\":\"example/limit/v1\"," ++
        "\"fields\":[\"session_id\"],\"renderers\":[\"json\"]}}," ++
        "\"bounds\":{\"max_rows\":8,\"max_output_bytes\":65536,\"max_fold_states\":4}}";
    try dir.writeFile(io, .{ .sub_path = "limit_def.json", .data = def_json });
}

fn runLimitObservation(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    loaded: *const seq.compiled_plan.PlanSet,
    prog: *const seq.execution.Program,
    cache: *seq.trace_core.antigravity_discovery.SummaryDbCache,
    out: []seq.execution.Value,
) !ObservationExecution {
    var args = testObservation(.{
        .root = "apps",
        .environment = env,
        .antigravity_summary_cache = cache,
    });
    args.projection = "rows";
    return executeObservation(io, dir, allocator, &args, loaded, prog, out);
}

test "physical observation with limit does not charge later Antigravity app SummaryDb" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeLimitAntigravityFixture(io, tmp.dir, allocator);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var loaded = try loadDefinition(io, tmp.dir, allocator, &env, "limit_def.json", .{});
    defer loaded.deinit(allocator);
    var prog = try seq.execution.compile(
        allocator,
        &loaded.definition_plan,
        &loaded.native_plan,
        &empty_test_bindings,
        "rows",
    );
    defer prog.deinit(allocator);
    const out_par = try allocator.alloc(seq.execution.Value, 16);
    defer allocator.free(out_par);
    const out_seq = try allocator.alloc(seq.execution.Value, 16);
    defer allocator.free(out_seq);

    var par_cache = seq.trace_core.antigravity_discovery.SummaryDbCache{ .allocator = allocator };
    defer par_cache.deinit(allocator);
    var par_res = try runLimitObservation(
        io,
        tmp.dir,
        allocator,
        &env,
        &loaded,
        &prog,
        &par_cache,
        out_par,
    );
    defer par_res.deinit(allocator);

    const SeqIo = struct {
        fn open(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            sub_path: []const u8,
            flags: std.Io.Dir.OpenFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            return std.testing.io.vtable.dirOpenFile(ud, dir, sub_path, flags);
        }
    };
    var seq_vtable = io.vtable.*;
    seq_vtable.dirOpenFile = SeqIo.open;
    const seq_io = std.Io{ .userdata = io.userdata, .vtable = &seq_vtable };
    var seq_cache = seq.trace_core.antigravity_discovery.SummaryDbCache{ .allocator = allocator };
    defer seq_cache.deinit(allocator);
    var seq_res = try runLimitObservation(
        seq_io,
        tmp.dir,
        allocator,
        &env,
        &loaded,
        &prog,
        &seq_cache,
        out_seq,
    );
    defer seq_res.deinit(allocator);

    try std.testing.expectEqual(seq_cache.total_opened, par_cache.total_opened);
    try std.testing.expectEqual(seq_cache.total_bytes_read, par_cache.total_bytes_read);
    try std.testing.expectEqual(seq_res.files_opened, par_res.files_opened);
    try std.testing.expectEqual(seq_res.bytes_read, par_res.bytes_read);
    try std.testing.expectEqual(seq_res.discovery_files_opened, par_res.discovery_files_opened);
    try std.testing.expectEqual(seq_res.discovery_bytes_read, par_res.discovery_bytes_read);
}

test "streaming mixed tasks update uncompressed read limits after compressed consumption" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pi_line = "{\"type\":\"session\",\"id\":\"pi-1\",\"version\":1," ++
        "\"timestamp\":\"2026-12-19T10:00:00Z\",\"cwd\":\"/workspace/project\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "grow.jsonl", .data = pi_line });

    var tasks = [_]StreamingParseTask{
        .{
            .io = io,
            .dir = tmp.dir,
            .path = "grow.jsonl",
            .relation = .token_events,
            .options = .{ .max_input_bytes = 200, .as_of_ns = 0 },
            .reserved_bytes = 20,
            .compressed = false,
            .repo = null,
        },
        .{
            .io = io,
            .dir = tmp.dir,
            .path = "other.jsonl.zst",
            .relation = .token_events,
            .options = .{ .max_input_bytes = 200, .as_of_ns = 0 },
            .reserved_bytes = 0,
            .compressed = true,
            .repo = null,
        },
    };
    var state: StreamingGraphState = undefined;
    state.metrics = .{ .corpus_bytes = 100 };
    state.reservations = .{ .bound = 150, .unconsumed = 20 };
    var reducer: seq.relation_graph.StreamingLineageReducer = undefined;
    try std.testing.expectError(
        error.ObservationInputByteBoundExceeded,
        runStreamingParseTasks(allocator, &state, &tasks, &reducer),
    );
}

const SimulatedObservation = struct {
    const simulation = seq.parallel.simulation;
    const allocator = std.testing.allocator;
    const Shape = enum { physical, physical_limit, materialized, streaming };

    const Outcome = struct {
        failure: ?anyerror = null,
        rows: []u8 = &.{},
        counts: [8]usize = @splat(0),
        corpus: [71]u8 = @splat(0),
        metadata: [71]u8 = @splat(0),

        fn deinit(self: *Outcome) void {
            allocator.free(self.rows);
        }
    };

    fn definition(shape: Shape) []const u8 {
        return switch (shape) {
            .physical, .physical_limit => phase0_sessions_def,
            .materialized => FamilySidecars.graph,
            .streaming => phase0_lineage_repo_def,
        };
    }

    fn writeDefinition(dir: std.Io.Dir, shape: Shape, max_input_bytes: usize) !void {
        var text = try allocator.dupe(u8, definition(shape));
        defer allocator.free(text);
        var bound_buffer: [48]u8 = undefined;
        const bound = try std.fmt.bufPrint(
            &bound_buffer,
            "\"max_input_bytes\":{d}",
            .{max_input_bytes},
        );
        const edits = [_][2][]const u8{
            .{ "\"max_input_bytes\":4096", bound },
            .{ "\"max_rows\":10", "\"max_rows\":1000" },
            .{ "\"max_output_bytes\":4096", "\"max_output_bytes\":65536" },
            .{ "\"max_graph_nodes\":16", "\"max_graph_nodes\":256" },
            .{ "\"selectors\":[\"path\"]", "\"selectors\":[\"path\",\"root\"]" },
            .{ "\"operators\":[\"scan\"]", "\"operators\":[\"scan\",\"limit\"]" },
            .{
                "\"relation\":\"sessions\",\"as\":\"rows\"}]",
                "\"relation\":\"sessions\",\"as\":\"s\"}," ++
                    "{\"op\":\"limit\",\"input\":\"s\",\"as\":\"rows\",\"limit\":5}]",
            },
        };
        const applied = if (shape == .physical_limit) edits.len else edits.len - 2;
        for (edits[0..applied]) |edit| {
            const next = try std.mem.replaceOwned(u8, allocator, text, edit[0], edit[1]);
            allocator.free(text);
            text = next;
        }
        try dir.writeFile(std.testing.io, .{ .sub_path = "definition.json", .data = text });
    }

    fn observe(io: std.Io, dir: std.Io.Dir, plans: *const seq.compiled_plan.PlanSet) !Outcome {
        const args = testObservation(.{ .root = "corpus" });
        var program: ?seq.execution.Program = null;
        defer if (program) |*value| value.deinit(allocator);
        var values: [2048]seq.execution.Value = undefined;
        const outcome = if (usesRelationGraph(&plans.definition_plan))
            executeGraphObservation(io, dir, allocator, &args, plans, &empty_test_bindings)
        else physical: {
            program = try seq.execution.compile(
                allocator,
                &plans.definition_plan,
                &plans.native_plan,
                &empty_test_bindings,
                "rows",
            );
            break :physical executeObservation(
                io,
                dir,
                allocator,
                &args,
                plans,
                &program.?,
                &values,
            );
        };
        var run = outcome catch |err| return .{ .failure = err };
        defer run.deinit(allocator);
        var rows: std.Io.Writer.Allocating = .init(allocator);
        errdefer rows.deinit();
        const table = run.result.rows();
        for (0..run.result.row_count) |index| {
            try rows.writer.print("{s}\n", .{table.row(index)[0].string});
        }
        return .{
            .rows = try rows.toOwnedSlice(),
            .counts = .{
                run.corpus_files,
                run.corpus_sessions,
                run.files_opened,
                run.bytes_read,
                run.discovery_files_opened,
                run.discovery_bytes_read,
                run.warning_count,
                run.result.row_count,
            },
            .corpus = run.corpus_digest,
            .metadata = run.source_metadata_digest,
        };
    }

    fn check(seed: u64) !void {
        const shapes = std.enums.values(Shape);
        const shape = shapes[seed % shapes.len];
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const total = try simulation.writeCorpus(tmp.dir, "corpus", 24, seed);
        var prng = std.Random.DefaultPrng.init(seed ^ 0xb0d9e7);
        const rng = prng.random();
        const bound = switch (rng.uintLessThan(u8, 5)) {
            0 => total,
            1 => total - 1,
            2 => rng.intRangeAtMost(usize, 1, total),
            3 => total + 16 * 1024 * 1024,
            else => 1024 * 1024 * 1024,
        };
        try writeDefinition(tmp.dir, shape, bound);
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        const io = std.testing.io;
        var plans = try loadDefinition(io, tmp.dir, allocator, &env, "definition.json", .{});
        defer plans.deinit(allocator);
        var table: std.Io.VTable = undefined;
        var expected = try observe(simulation.sequentialIo(&table), tmp.dir, &plans);
        defer expected.deinit();
        if (bound >= total) try std.testing.expectEqual(null, expected.failure);
        var options = simulation.seededOptions(seed);
        if (options.cancel_at_event) |*at| at.* *= 3;
        var run = simulation.Simulation.init(allocator, seed, options);
        const simulated = run.enter();
        defer run.leave();
        var actual = try observe(simulated, tmp.dir, &plans);
        defer actual.deinit();
        if (run.coordinator_canceled) {
            return std.testing.expectEqual(error.Canceled, actual.failure orelse error.Completed);
        }
        try std.testing.expectEqual(expected.failure, actual.failure);
        try std.testing.expectEqualStrings(expected.rows, actual.rows);
        try std.testing.expectEqual(expected.counts, actual.counts);
        try std.testing.expectEqual(expected.corpus, actual.corpus);
        try std.testing.expectEqual(expected.metadata, actual.metadata);
        if (bound > total + 1024 * 1024 and options.refuse_spawn_percent == 0) {
            try std.testing.expect(run.counts.get(.spawn) != 0);
        }
    }
};

test "simulated observations equal sequential execution across budgets faults and cancellation" {
    for (0..64) |seed| SimulatedObservation.check(seed) catch |err| {
        std.debug.print("observation seed {d}: {t}\n", .{ seed, err });
        return err;
    };
}

test "speculative parses that outgrow the remaining budget replay before any fold" {
    const allocator = std.testing.allocator;
    var trace = seq.trace_core.CanonicalSessionTrace{
        .session = try seq.trace_core.SessionRecord.init(allocator, "grown.jsonl"),
    };
    defer trace.deinit(allocator);
    var selected = seq.trace_adapter.SelectedParse{
        .parsed = .{
            .trace = trace,
            .metrics = .{ .bytes_read = 60, .lines_seen = 1 },
            .corpus_digest = @splat('0'),
            .source_mtime_ns = 0,
        },
        .file_opened = true,
        .discovery_bytes_read = 0,
    };
    var args = testObservation(.{});
    var metrics = PhysicalMetrics{ .corpus_bytes = 50 };
    var bounds: seq.definition.Bounds = undefined;
    bounds.max_input_bytes = 100;
    var physical_step: PhysicalStep = undefined;
    physical_step.args = &args;
    physical_step.metrics = &metrics;
    physical_step.bounds = bounds;
    try std.testing.expectEqual(.replay, try physical_step.adopt(0, &selected));
    var state: StreamingGraphState = undefined;
    state.metrics = metrics;
    state.reservations = .{ .bound = 100, .unconsumed = 10 };
    const tasks = [_]StreamingParseTask{.{
        .io = std.testing.io,
        .dir = std.Io.Dir.cwd(),
        .path = "grown.jsonl",
        .relation = .sessions,
        .options = .{},
        .reserved_bytes = 10,
        .repo = null,
    }};
    var streaming_step: StreamingStep = undefined;
    streaming_step.state = &state;
    streaming_step.tasks = &tasks;
    streaming_step.has_compressed = true;
    var streamed: StreamedTranscript = .{ .selected = selected };
    try std.testing.expectEqual(.replay, try streaming_step.adopt(0, &streamed));
    try std.testing.expectEqual(50, metrics.corpus_bytes);
    try std.testing.expect(fitsBudget(&selected, args.selectors, 60));
    args.selectors.repo = "/unrelated";
    selected.deferred_antigravity_repo = true;
    try std.testing.expect(fitsBudget(&selected, args.selectors, 0));
}
