const std = @import("std");
const definition_core = @import("definition_core");
const trace_core = @import("trace_core");
const antigravity_native = @import("antigravity_native.zig");
const execution = @import("execution.zig");
const native_plan = @import("plan.zig");
const opencode_adapter = @import("opencode_adapter.zig");
const parallel = @import("parallel.zig");
const physical = @import("physical.zig");
const seq_time = @import("seq_time");
const session_index = @import("session_index.zig");
const structured = @import("structured.zig");
const trace_adapter = @import("trace_adapter.zig");

const query_output_bytes_max: usize = 16 * 1024 * 1024;
const native_output_bytes_max: usize = 16 * 1024 * 1024;
const native_output_rows_max: usize = 100_000;
const session_candidate_max: usize = 1_000_000;
const session_entry_visit_max: usize = 4_000_000;

pub const Command = enum {
    sessions,
    turns,
    session_detail,
    tool_lifecycle,
    session_graph,
    tail,
    find_session,
    datasets,
    dataset_schema,
    query,
    index,

    pub fn parse(raw: []const u8) ?Command {
        if (std.mem.eql(u8, raw, "sessions")) return .sessions;
        if (std.mem.eql(u8, raw, "turns")) return .turns;
        if (std.mem.eql(u8, raw, "session-detail")) return .session_detail;
        if (std.mem.eql(u8, raw, "tool-lifecycle")) return .tool_lifecycle;
        if (std.mem.eql(u8, raw, "session-graph")) return .session_graph;
        if (std.mem.eql(u8, raw, "tail")) return .tail;
        if (std.mem.eql(u8, raw, "find-session")) return .find_session;
        if (std.mem.eql(u8, raw, "datasets")) return .datasets;
        if (std.mem.eql(u8, raw, "dataset-schema")) return .dataset_schema;
        if (std.mem.eql(u8, raw, "query")) return .query;
        if (std.mem.eql(u8, raw, "index")) return .index;
        return null;
    }
};

const help_sessions =
    \\usage: seq sessions [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\  [--repo <dir>] [--roots-only] [--exclude-current]
    \\  [--contains <text>] [--since <time>] [--until <time>]
    \\  [--last <duration>] [--limit <rows>] [--format json]
    \\
;
const help_turns =
    \\usage: seq turns [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\  [--session-id <id> | --path <file>] [--exclude-current]
    \\  [--contains <text>] [--status <status>]
    \\  [--since <time>] [--until <time>] [--last <duration>] [--limit <rows>]
    \\  [--format json]
    \\
;
const help_session_detail =
    \\usage: seq session-detail [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\  [--session-id <id> | --path <file>] [--format json]
    \\
;
const help_tool_lifecycle =
    \\usage: seq tool-lifecycle [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\  [--session-id <id> | --path <file>] [--exclude-current]
    \\  [--limit <rows>] [--format json]
    \\
;
const help_session_graph =
    \\usage: seq session-graph [--source codex|claude-code|antigravity|pi | --root <dir>]
    \\  [--session-id <id> | --path <file>] [--limit <rows>]
    \\  [--format json|dot]
    \\
;
const help_tail =
    \\usage: seq tail --once [--source codex|claude-code|antigravity|pi | --root <dir>]
    \\  [--current | --session-id <id> | --path <file>]
    \\  [--limit <rows>] [--format json]
    \\
;
const help_find_session =
    \\usage: seq find-session (--prompt <text> | --session-id <id>)
    \\  [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\  [--repo <dir>] [--roots-only] [--exclude-current]
    \\  [--since <time>] [--until <time>] [--last <duration>]
    \\  [--limit <rows>] [--format json]
    \\
;
const help_datasets =
    \\usage: seq datasets [--format json|text]
    \\
;
const help_dataset_schema =
    \\usage: seq dataset-schema --dataset <name> [--format json|text]
    \\
;
const help_query =
    \\usage: seq query --spec <json|@file>
    \\  [--source codex|claude-code|antigravity|pi | --root <dir>]
    \\  [--session-id <id> | --path <file>] [--repo <dir>]
    \\  [--since <time>] [--until <time>] [--last <duration>]
    \\  [--format json]
    \\
;
const help_index =
    \\usage: seq index [build|refresh|status]
    \\  [--source codex|claude-code|antigravity|pi|all ... | --root <dir>]
    \\  [--format json]
    \\
;

pub fn help(command: Command) []const u8 {
    return switch (command) {
        .sessions => help_sessions,
        .turns => help_turns,
        .session_detail => help_session_detail,
        .tool_lifecycle => help_tool_lifecycle,
        .session_graph => help_session_graph,
        .tail => help_tail,
        .find_session => help_find_session,
        .datasets => help_datasets,
        .dataset_schema => help_dataset_schema,
        .query => help_query,
        .index => help_index,
    };
}

const Format = enum {
    json,
    text,
    dot,

    fn parse(raw: []const u8) !Format {
        if (std.mem.eql(u8, raw, "json")) return .json;
        if (std.mem.eql(u8, raw, "text")) return .text;
        if (std.mem.eql(u8, raw, "dot")) return .dot;
        return error.UnsupportedNativeFormat;
    }
};

pub const Source = enum {
    codex,
    claude_code,
    antigravity,
    pi,

    pub fn parse(raw: []const u8) !Source {
        if (std.mem.eql(u8, raw, "codex")) return .codex;
        if (std.mem.eql(u8, raw, "claude-code")) return .claude_code;
        if (std.mem.eql(u8, raw, "antigravity")) return .antigravity;
        if (std.mem.eql(u8, raw, "pi")) return .pi;
        return error.UnsupportedSourceSelector;
    }

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .codex => "codex",
            .claude_code => "claude-code",
            .antigravity => "antigravity",
            .pi => "pi",
        };
    }
};

pub const SourceSet = struct {
    codex: bool = false,
    claude_code: bool = false,
    antigravity: bool = false,
    pi: bool = false,
    explicit_all: bool = false,

    pub fn add(self: *SourceSet, raw: []const u8, duplicate_err: anyerror) !void {
        if (std.mem.eql(u8, raw, "all")) {
            if (self.explicit_all or self.hasAny()) return duplicate_err;
            self.codex = true;
            self.claude_code = true;
            self.antigravity = true;
            self.pi = true;
            self.explicit_all = true;
            return;
        }
        if (self.explicit_all) return duplicate_err;
        const src = try Source.parse(raw);
        if (self.contains(src)) return duplicate_err;
        self.set(src);
    }

    pub fn set(self: *SourceSet, src: Source) void {
        switch (src) {
            .codex => self.codex = true,
            .claude_code => self.claude_code = true,
            .antigravity => self.antigravity = true,
            .pi => self.pi = true,
        }
    }

    pub fn contains(self: SourceSet, src: Source) bool {
        return switch (src) {
            .codex => self.codex,
            .claude_code => self.claude_code,
            .antigravity => self.antigravity,
            .pi => self.pi,
        };
    }

    pub fn count(self: SourceSet) usize {
        return @as(usize, @intFromBool(self.codex)) +
            @as(usize, @intFromBool(self.claude_code)) +
            @as(usize, @intFromBool(self.antigravity)) +
            @as(usize, @intFromBool(self.pi));
    }

    pub fn hasAny(self: SourceSet) bool {
        return self.count() > 0;
    }

    pub fn isMulti(self: SourceSet) bool {
        return self.explicit_all or self.count() > 1;
    }

    pub fn singleSource(self: SourceSet) ?Source {
        if (self.isMulti() or self.count() != 1) return null;
        if (self.codex) return .codex;
        if (self.claude_code) return .claude_code;
        if (self.antigravity) return .antigravity;
        if (self.pi) return .pi;
        return null;
    }
};

pub const Options = struct {
    antigravity_brains: ?[]const []const u8 = null,
    row_time_filter: bool = false,
    root: ?[]const u8 = null,
    source: ?Source = null,
    sources: SourceSet = .{},
    discovery_reads: ?*DiscoveryReads = null,
    path: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    contains: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    since: ?[]const u8 = null,
    until: ?[]const u8 = null,
    last: ?[]const u8 = null,
    since_ms: ?i64 = null,
    until_ms: ?i64 = null,
    status: ?[]const u8 = null,
    dataset: ?[]const u8 = null,
    spec: ?[]const u8 = null,
    action: ?[]const u8 = null,
    current: bool = false,
    once: bool = false,
    roots_only: bool = false,
    exclude_current: bool = false,
    excluded_pi_path: ?[]const u8 = null,
    limit: usize = native_output_rows_max,
    format: Format = .json,
    environment: ?*const std.process.Environ.Map = null,
    diagnostic: ?*SourceDiagnostic = null,
    antigravity_summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache = null,
    repo_matcher: ?*const trace_core.git_repo.RepoMatcher = null,
    session_index: ?*const SessionIndexContext = null,
    seq_version: []const u8 = std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n"),

    pub fn excludesPath(self: Options, io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
        if (!self.exclude_current) return false;
        var exclusion = trace_adapter.PathExclusion{ .path = self.excluded_pi_path };
        return exclusion.matches(io, dir, path);
    }

    pub fn initRepoMatcher(
        self: *Options,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
    ) !?trace_core.git_repo.RepoMatcher {
        if (self.repo_matcher != null) return null;
        const repo = self.repo orelse return null;
        const absolute = try expandPathAlloc(allocator, self.environment, repo, io, dir, .join);
        defer allocator.free(absolute);
        const RepoMatcher = trace_core.git_repo.RepoMatcher;
        const matcher = if (std.unicode.utf8ValidateSlice(absolute))
            try RepoMatcher.init(io, dir, allocator, absolute, false)
        else
            try RepoMatcher.initVerbatim(allocator, absolute);
        self.repo = matcher.requested_root;
        return matcher;
    }
};

pub const SourceDiagnostic = struct {
    allocator: std.mem.Allocator,
    path: ?[]u8 = null,
    message: ?[]u8 = null,
    warning_count: usize = 0,

    pub fn deinit(self: *SourceDiagnostic) void {
        if (self.path) |path| self.allocator.free(path);
        if (self.message) |message| self.allocator.free(message);
    }

    fn record(self: *SourceDiagnostic, path: []const u8, message: []const u8, count: usize) !void {
        if (self.path != null) return;
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        self.message = try self.allocator.dupe(u8, message);
        self.path = owned_path;
        self.warning_count = count;
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    command: Command,
    argv: []const []const u8,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    diagnostic: ?*SourceDiagnostic,
) !u8 {
    return runWithVersion(
        allocator,
        environment,
        command,
        argv,
        writer,
        io,
        dir,
        diagnostic,
        (Options{}).seq_version,
    );
}

pub fn runWithVersion(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    command: Command,
    argv: []const []const u8,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    diagnostic: ?*SourceDiagnostic,
    seq_version: []const u8,
) !u8 {
    var options = try parseOptions(command, argv, io);
    options.environment = environment;
    options.diagnostic = diagnostic;
    options.seq_version = seq_version;
    options.excluded_pi_path = try excludedPiPathAlloc(allocator, options, io, dir);
    defer if (options.excluded_pi_path) |path| allocator.free(path);
    var summary_cache = trace_core.antigravity_discovery.SummaryDbCache{ .allocator = allocator };
    defer summary_cache.deinit(allocator);
    options.antigravity_summary_cache = &summary_cache;
    var matcher_opt = try options.initRepoMatcher(allocator, io, dir);
    defer if (matcher_opt) |*m| m.deinit(allocator);
    if (matcher_opt) |*m| options.repo_matcher = m;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var output_buffer: [8 * 1024]u8 = undefined;
    var bounded = BoundedWriter.init(
        &output.writer,
        native_output_bytes_max,
        &output_buffer,
    );
    runCommand(
        allocator,
        &bounded.interface,
        io,
        dir,
        command,
        options,
    ) catch |err| {
        if (err == error.WriteFailed and bounded.exceeded) {
            return error.NativeOutputByteBoundExceeded;
        }
        return err;
    };
    bounded.interface.flush() catch |err| {
        if (err == error.WriteFailed and bounded.exceeded) {
            return error.NativeOutputByteBoundExceeded;
        }
        return err;
    };
    try writer.writeAll(output.written());
    return 0;
}

fn runCommand(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    command: Command,
    options: Options,
) !void {
    switch (command) {
        .sessions => try runRelation(
            allocator,
            writer,
            io,
            dir,
            .sessions,
            options,
            false,
        ),
        .turns => try runRelation(
            allocator,
            writer,
            io,
            dir,
            .turns,
            options,
            false,
        ),
        .tool_lifecycle => try runRelation(
            allocator,
            writer,
            io,
            dir,
            .tool_lifecycle,
            options,
            false,
        ),
        .session_graph => try runSessionGraph(
            allocator,
            writer,
            io,
            dir,
            options,
        ),
        .session_detail => try runSessionDetail(
            allocator,
            writer,
            io,
            dir,
            options,
        ),
        .tail => try runTail(allocator, writer, io, dir, options),
        .find_session => try runFindSession(
            allocator,
            writer,
            io,
            dir,
            options,
        ),
        .datasets => try runDatasets(writer, options),
        .dataset_schema => try runDatasetSchema(writer, options),
        .query => try runQuery(allocator, writer, io, dir, options),
        .index => try runIndex(allocator, writer, io, dir, options),
    }
}

const BoundedWriter = struct {
    sink: *std.Io.Writer,
    max_bytes: usize,
    bytes_written: usize = 0,
    exceeded: bool = false,
    interface: std.Io.Writer,

    fn init(
        sink: *std.Io.Writer,
        max_bytes: usize,
        buffer: []u8,
    ) BoundedWriter {
        return .{
            .sink = sink,
            .max_bytes = max_bytes,
            .interface = .{
                .vtable = &.{ .drain = drain, .flush = flush },
                .buffer = buffer,
            },
        };
    }

    fn drain(
        interface: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *BoundedWriter = @fieldParentPtr("interface", interface);
        const buffered = interface.buffered();
        var data_count: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            data_count = std.math.add(usize, data_count, bytes.len) catch {
                self.exceeded = true;
                return error.WriteFailed;
            };
        }
        const repeated = std.math.mul(
            usize,
            data[data.len - 1].len,
            splat,
        ) catch {
            self.exceeded = true;
            return error.WriteFailed;
        };
        data_count = std.math.add(usize, data_count, repeated) catch {
            self.exceeded = true;
            return error.WriteFailed;
        };
        const count = std.math.add(
            usize,
            buffered.len,
            data_count,
        ) catch {
            self.exceeded = true;
            return error.WriteFailed;
        };
        if (count > self.max_bytes -| self.bytes_written) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        try self.sink.writeAll(buffered);
        interface.end = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.sink.writeAll(bytes);
        }
        for (0..splat) |_| {
            try self.sink.writeAll(data[data.len - 1]);
        }
        self.bytes_written += count;
        return data_count;
    }

    fn flush(interface: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *BoundedWriter = @fieldParentPtr("interface", interface);
        try interface.defaultFlush();
        try self.sink.flush();
    }
};

const NativeOption = enum {
    current,
    once,
    roots_only,
    exclude_current,
    root,
    source,
    path,
    session_id,
    prompt,
    contains,
    repo,
    since,
    until,
    status,
    dataset,
    spec,
    limit,
    last,
    format,

    fn parse(raw: []const u8) !NativeOption {
        if (std.mem.eql(u8, raw, "--current")) return .current;
        if (std.mem.eql(u8, raw, "--once")) return .once;
        if (std.mem.eql(u8, raw, "--roots-only")) return .roots_only;
        if (std.mem.eql(u8, raw, "--exclude-current")) return .exclude_current;
        if (std.mem.eql(u8, raw, "--root")) return .root;
        if (std.mem.eql(u8, raw, "--source")) return .source;
        if (std.mem.eql(u8, raw, "--path")) return .path;
        if (std.mem.eql(u8, raw, "--session-id")) return .session_id;
        if (std.mem.eql(u8, raw, "--prompt")) return .prompt;
        if (std.mem.eql(u8, raw, "--contains")) return .contains;
        if (std.mem.eql(u8, raw, "--repo")) return .repo;
        if (std.mem.eql(u8, raw, "--since")) return .since;
        if (std.mem.eql(u8, raw, "--until")) return .until;
        if (std.mem.eql(u8, raw, "--status")) return .status;
        if (std.mem.eql(u8, raw, "--dataset")) return .dataset;
        if (std.mem.eql(u8, raw, "--spec")) return .spec;
        if (std.mem.eql(u8, raw, "--limit")) return .limit;
        if (std.mem.eql(u8, raw, "--last")) return .last;
        if (std.mem.eql(u8, raw, "--format")) return .format;
        return error.UnknownNativeOption;
    }

    fn requiresValue(self: NativeOption) bool {
        return self != .current and self != .once and
            self != .roots_only and self != .exclude_current;
    }
};

fn applyNativeOption(
    options: *Options,
    option: NativeOption,
    value: ?[]const u8,
) !void {
    switch (option) {
        .current => {
            if (options.current) return error.DuplicateCurrentSelector;
            options.current = true;
        },
        .once => options.once = true,
        .roots_only => options.roots_only = true,
        .exclude_current => options.exclude_current = true,
        .root => options.root = value.?,
        .source => {
            try options.sources.add(value.?, error.DuplicateNativeOption);
            options.source = options.sources.singleSource();
        },
        .path => options.path = value.?,
        .session_id => options.session_id = value.?,
        .prompt => options.prompt = value.?,
        .contains => options.contains = value.?,
        .repo => options.repo = value.?,
        .since => options.since = value.?,
        .until => options.until = value.?,
        .status => options.status = value.?,
        .dataset => options.dataset = value.?,
        .spec => options.spec = value.?,
        .limit => options.limit = try parseNativeLimit(value.?),
        .last => options.last = value.?,
        .format => options.format = try Format.parse(value.?),
    }
}

fn parseNativeLimit(raw: []const u8) !usize {
    const limit = try std.fmt.parseUnsigned(usize, raw, 10);
    if (limit == 0 or limit > native_output_rows_max) {
        return error.InvalidNativeLimit;
    }
    return limit;
}

fn validateNativeSelectors(options: *Options, io: std.Io) !void {
    try rejectSourceConflict(options.*);
    if (options.path != null and
        (options.session_id != null or options.current))
    {
        return error.ConflictingSessionSelectors;
    }
    if (options.session_id != null and options.current) {
        return error.ConflictingSessionSelectors;
    }
    try resolveTemporalBounds(options, io);
}

fn parseOptions(command: Command, argv: []const []const u8, io: std.Io) !Options {
    var options = Options{};
    var seen_options: u32 = 0;
    var index: usize = 0;
    if (command == .index and argv.len > 0 and
        !std.mem.startsWith(u8, argv[0], "-"))
    {
        options.action = argv[0];
        index = 1;
    }
    while (index < argv.len) : (index += 1) {
        const option = try NativeOption.parse(argv[index]);
        const option_bit = @as(u32, 1) << @backingInt(option);
        if (option != .source and seen_options & option_bit != 0) {
            return error.DuplicateNativeOption;
        }
        seen_options |= option_bit;
        if (!optionAllowed(command, option)) {
            return error.UnsupportedNativeOption;
        }
        const value = if (option.requiresValue())
            try optionValue(argv, &index)
        else
            null;
        try applyNativeOption(&options, option, value);
    }
    try validateNativeSelectors(&options, io);
    return options;
}

fn optionAllowed(command: Command, option: NativeOption) bool {
    return switch (option) {
        .current, .once => command == .tail,
        .roots_only => command == .sessions or command == .find_session,
        .exclude_current => switch (command) {
            .sessions, .find_session, .turns, .tool_lifecycle => true,
            else => false,
        },
        .root, .source => switch (command) {
            .sessions,
            .turns,
            .session_detail,
            .tool_lifecycle,
            .session_graph,
            .tail,
            .find_session,
            .query,
            .index,
            => true,
            .datasets, .dataset_schema => false,
        },
        .path => switch (command) {
            .turns,
            .session_detail,
            .tool_lifecycle,
            .session_graph,
            .tail,
            .query,
            => true,
            else => false,
        },
        .session_id => switch (command) {
            .turns,
            .session_detail,
            .tool_lifecycle,
            .session_graph,
            .tail,
            .find_session,
            .query,
            => true,
            else => false,
        },
        .prompt => command == .find_session,
        .contains => command == .sessions or command == .turns,
        .repo => command == .sessions or command == .find_session or command == .query,
        .since, .until, .last => switch (command) {
            .sessions, .turns, .find_session, .query => true,
            else => false,
        },
        .status => command == .turns,
        .dataset => command == .dataset_schema,
        .spec => command == .query,
        .limit => switch (command) {
            .sessions,
            .turns,
            .tool_lifecycle,
            .session_graph,
            .tail,
            .find_session,
            => true,
            else => false,
        },
        .format => true,
    };
}

pub fn resolveTemporalBounds(options: *Options, io: std.Io) !void {
    if (options.last != null and options.since != null) {
        return error.ConflictingTimeSelectors;
    }
    const until_ms = if (options.until) |raw|
        seq_time.parseIsoTimestampMillis(raw) orelse
            return error.InvalidTimestampSelector
    else
        null;
    options.until_ms = until_ms;
    if (options.last) |raw| {
        const anchor = until_ms orelse currentUnixMillis(io);
        options.since_ms = std.math.sub(
            i64,
            anchor,
            try parseDurationMillis(raw),
        ) catch return error.InvalidDurationSelector;
        options.until_ms = anchor;
    } else if (options.since) |raw| {
        options.since_ms = seq_time.parseIsoTimestampMillis(raw) orelse
            return error.InvalidTimestampSelector;
    }
    if (options.since_ms != null and options.until_ms != null and
        options.since_ms.? > options.until_ms.?)
    {
        return error.InvalidTemporalWindow;
    }
}

fn parseDurationMillis(raw: []const u8) !i64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len < 2) return error.InvalidDurationSelector;
    const value = try std.fmt.parseInt(
        i64,
        trimmed[0 .. trimmed.len - 1],
        10,
    );
    if (value <= 0) return error.InvalidDurationSelector;
    const multiplier: i64 = switch (trimmed[trimmed.len - 1]) {
        'm' => 60_000,
        'h' => 3_600_000,
        'd' => 86_400_000,
        else => return error.InvalidDurationSelector,
    };
    return std.math.mul(i64, value, multiplier) catch
        error.InvalidDurationSelector;
}

fn currentUnixMillis(io: std.Io) i64 {
    return @intCast(@divFloor(
        std.Io.Clock.real.now(io).nanoseconds,
        1_000_000,
    ));
}

fn optionValue(
    argv: []const []const u8,
    index: *usize,
) ![]const u8 {
    index.* += 1;
    if (index.* >= argv.len) return error.MissingOptionValue;
    return argv[index.*];
}

fn runRelation(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    relation: physical.Relation,
    options: Options,
    require_single: bool,
) !void {
    if (options.format != .json) return error.UnsupportedNativeFormat;
    var agy_roots = if (options.path == null)
        try resolveOptionalAntigravityRoots(allocator, io, dir, options)
    else
        null;
    defer if (agy_roots) |*r| r.deinit(allocator);
    var target_options = options;
    if (agy_roots) |*r| target_options.antigravity_brains = r.brain_roots;
    var idx_ctx = if (relation == .sessions and options.path == null)
        try SessionIndexContext.open(
            io,
            dir,
            allocator,
            target_options,
            if (agy_roots) |*r| r else null,
        )
    else
        null;
    defer if (idx_ctx) |*ctx| ctx.deinit(allocator);
    errdefer if (idx_ctx) |*ctx| ctx.saveAfterFailure(io, dir, allocator);
    if (idx_ctx) |*ctx| target_options.session_index = ctx;
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(
        allocator,
        io,
        dir,
        relationTargets(target_options, relation),
        require_single,
        &admitted,
    );
    defer freePaths(allocator, &paths);

    try writer.writeByte('[');
    var first = true;
    var remaining = options.limit;
    const selection = relationRowSelection(options, relation, &remaining);
    const trace_options = traceOptions(relation, &admitted, target_options);
    const idx_ptr: ?*SessionIndexContext = if (idx_ctx) |*ctx| ctx else null;
    try emitRelationPaths(
        io,
        dir,
        allocator,
        writer,
        relation,
        options,
        trace_options,
        paths.items,
        idx_ptr,
        &first,
        &remaining,
        selection,
    );
    try writer.writeAll("]\n");
    if (idx_ctx) |*ctx| try ctx.saveDirtyBuckets(io, dir, allocator);
}

const native_parallel_batch_max: usize = 64;

fn batchHasOpenCodePaths(paths: []const []const u8) bool {
    for (paths) |path| if (opencode_adapter.recognizes(path)) return true;
    return false;
}

const RelationSlot = struct {
    trace: ?trace_core.CanonicalSessionTrace = null,
    from_cache: bool = false,
    err: ?anyerror = null,
    is_source_err: bool = false,
};

fn emitRelationPaths(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    relation: physical.Relation,
    options: Options,
    trace_options: trace_core.TraceParseOptions,
    paths: []const []const u8,
    idx_ctx: ?*SessionIndexContext,
    first: *bool,
    remaining: *usize,
    selection: trace_adapter.RowSelection,
) !void {
    var batch_cap: usize = 16;
    var pos: usize = 0;
    while (pos < paths.len) {
        if (selection.remaining != null and remaining.* == 0) break;
        const left = paths.len - pos;
        const batch_len = @min(left, batch_cap);
        const batch = paths[pos .. pos + batch_len];
        if (!parallel.canParallelize(io, allocator, batch_len) or batchHasOpenCodePaths(batch)) {
            try emitRelationPath(
                io,
                dir,
                allocator,
                writer,
                relation,
                options,
                trace_options,
                paths[pos],
                idx_ctx,
                first,
                remaining,
                selection,
            );
            pos += 1;
            continue;
        }
        try emitRelationBatch(
            io,
            dir,
            allocator,
            writer,
            relation,
            options,
            trace_options,
            batch,
            idx_ctx,
            first,
            remaining,
            selection,
        );
        pos += batch_len;
        batch_cap = @min(native_parallel_batch_max, batch_cap * 2);
    }
}

fn loadRelationSlotWorker(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    relation: physical.Relation,
    path: []const u8,
    trace_options: trace_core.TraceParseOptions,
    options: Options,
    idx_ctx: ?*const SessionIndexContext,
    slot: *RelationSlot,
) void {
    if (relation != .sessions) {
        slot.trace = trace_core.parseSessionTrace(
            io,
            dir,
            allocator,
            path,
            trace_options,
        ) catch |e| {
            slot.err = e;
            slot.is_source_err = true;
            return;
        };
        return;
    }
    if (idx_ctx) |ctx| {
        const stat_opt = optionalFileStat(io, dir, path) catch |e| {
            slot.err = e;
            return;
        };
        if (stat_opt) |stat| {
            const entry = ctx.freshEntry(io, dir, allocator, path, stat, options) catch |e| {
                slot.err = e;
                return;
            };
            if (entry) |hit| {
                slot.trace = hit.toTrace(allocator) catch |e| {
                    slot.err = e;
                    return;
                };
                slot.from_cache = true;
                return;
            }
        }
    }
    slot.trace = trace_core.parseSessionSummaryTrace(
        io,
        dir,
        allocator,
        path,
        trace_options,
    ) catch |e| {
        slot.err = e;
        slot.is_source_err = true;
        return;
    };
}

fn emitRelationBatch(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    relation: physical.Relation,
    options: Options,
    trace_options: trace_core.TraceParseOptions,
    batch: []const []const u8,
    idx_ctx: ?*SessionIndexContext,
    first: *bool,
    remaining: *usize,
    selection: trace_adapter.RowSelection,
) !void {
    const work_alloc = parallel.workerAllocator(allocator);
    var slots: [native_parallel_batch_max]RelationSlot = @splat(.{});
    defer for (slots[0..batch.len]) |*slot| {
        if (slot.trace) |*t| t.deinit(work_alloc);
    };
    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        relation: physical.Relation,
        batch: []const []const u8,
        trace_options: trace_core.TraceParseOptions,
        options: Options,
        idx_ctx: ?*const SessionIndexContext,
        slots: []RelationSlot,

        fn work(self: @This(), idx: usize) void {
            loadRelationSlotWorker(
                self.io,
                self.dir,
                self.allocator,
                self.relation,
                self.batch[idx],
                self.trace_options,
                self.options,
                self.idx_ctx,
                &self.slots[idx],
            );
        }
    };
    parallel.runIndexed(io, allocator, batch.len, Ctx{
        .io = io,
        .dir = dir,
        .allocator = work_alloc,
        .relation = relation,
        .batch = batch,
        .trace_options = trace_options,
        .options = options,
        .idx_ctx = idx_ctx,
        .slots = slots[0..batch.len],
    }, Ctx.work);
    for (batch, slots[0..batch.len]) |path, *slot| {
        if (selection.remaining != null and remaining.* == 0) break;
        if (slot.err) |err| {
            return if (slot.is_source_err) sourceFailure(options, path, err) else err;
        }
        const trace = &slot.trace.?;
        if (relation == .sessions and !slot.from_cache) {
            if (idx_ctx) |ctx| _ = try ctx.recordTrace(allocator, path, trace);
        }
        try rejectTraceWarnings(trace, options);
        if (relation == .sessions and !sessionPasses(trace.session, options)) continue;
        if (relation != .sessions and options.exclude_current and
            matchesCurrentEnvSession(trace.session, options)) continue;
        _ = try trace_adapter.writeRelationRowsJsonSelected(
            writer,
            trace,
            relation,
            first,
            selection,
        );
    }
}

fn emitRelationPath(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    relation: physical.Relation,
    options: Options,
    trace_options: trace_core.TraceParseOptions,
    path: []const u8,
    idx_ctx: ?*SessionIndexContext,
    first: *bool,
    remaining: *usize,
    selection: trace_adapter.RowSelection,
) !void {
    if (opencode_adapter.recognizes(path)) {
        return writeOpenCodeRelationRows(
            io,
            dir,
            allocator,
            writer,
            relation,
            options,
            path,
            first,
            remaining,
        );
    }
    var trace = try loadRelationTrace(
        io,
        dir,
        allocator,
        relation,
        path,
        trace_options,
        options,
        idx_ctx,
    );
    defer trace.deinit(allocator);
    try rejectTraceWarnings(&trace, options);
    if (relation == .sessions and !sessionPasses(trace.session, options)) return;
    if (relation != .sessions and options.exclude_current and
        matchesCurrentEnvSession(trace.session, options)) return;
    _ = try trace_adapter.writeRelationRowsJsonSelected(
        writer,
        &trace,
        relation,
        first,
        selection,
    );
}

fn relationTargets(options: Options, relation: physical.Relation) Options {
    var targets = options;
    targets.row_time_filter = relation != .sessions;
    return targets;
}

fn relationRowSelection(
    options: Options,
    relation: physical.Relation,
    remaining: *usize,
) trace_adapter.RowSelection {
    var selection = trace_adapter.RowSelection{
        .remaining = remaining,
    };
    if (relation == .turns) {
        selection.since_ms = options.since_ms;
        selection.until_ms = options.until_ms;
        selection.status = options.status;
        selection.contains = options.contains;
    }
    return selection;
}

fn runSessionDetail(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    if (options.format != .json) return error.UnsupportedNativeFormat;
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, dir, options, true, &admitted);
    defer freePaths(allocator, &paths);
    if (opencode_adapter.recognizes(paths.items[0])) {
        return error.OpenCodeSessionDetailUnavailable;
    }
    const detail_relations = [_]physical.Relation{
        .sessions,
        .turns,
        .tool_lifecycle,
        .session_edges,
    };
    const detail_options = trace_adapter.relationParseOptions(&detail_relations, .{
        .admission = &admitted,
        .antigravity_summary_cache = options.antigravity_summary_cache,
    });
    var trace = trace_core.parseSessionTrace(
        io,
        dir,
        allocator,
        paths.items[0],
        detail_options,
    ) catch |err| return sourceFailure(options, paths.items[0], err);
    defer trace.deinit(allocator);
    try trace_adapter.writeTraceDetailJson(writer, &trace);
    try writer.writeByte('\n');
}

const GraphEdgeView = struct {
    parent: []const u8,
    worker: []const u8,
    call: ?[]const u8,
    claude: bool = true,
    antigravity: bool = false,

    fn reconciled(self: GraphEdgeView) bool {
        return self.claude or self.antigravity;
    }
};

fn runSessionGraph(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    if (options.format == .json) {
        return runRelation(allocator, writer, io, dir, .session_edges, options, false);
    }
    if (options.format != .dot) return error.UnsupportedNativeFormat;
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, dir, options, false, &admitted);
    defer freePaths(allocator, &paths);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var edges: std.ArrayList(GraphEdgeView) = .empty;
    var corpus = GraphCorpus{};
    for (paths.items) |path| {
        if (!corpus.reconciled() and edges.items.len >= options.limit) break;
        if (opencode_adapter.recognizes(path)) continue;
        var trace = trace_core.parseSessionTrace(
            io,
            dir,
            allocator,
            path,
            traceOptions(.session_edges, &admitted, options),
        ) catch |err| return sourceFailure(options, path, err);
        defer trace.deinit(allocator);
        try rejectTraceWarnings(&trace, options);
        corpus.note(trace.source);
        for (trace.graph_edges.items) |edge| {
            const parent = edge.parent_session_id orelse continue;
            const worker = edge.worker_session_id orelse edge.agent_path orelse continue;
            try edges.append(arena, .{
                .parent = try arena.dupe(u8, parent),
                .worker = try arena.dupe(u8, worker),
                .call = if (edge.call_id) |call| try arena.dupe(u8, call) else null,
                .claude = trace.source == .claude,
                .antigravity = trace.source == .antigravity,
            });
        }
    }
    try writer.print("digraph {s} {{\n", .{corpus.graphName()});
    try writeReconciledEdges(arena, writer, edges.items, options.limit);
    try writer.writeAll("}\n");
}

const GraphCorpus = struct {
    claude: bool = false,
    antigravity: bool = false,
    other: bool = false,

    fn note(self: *GraphCorpus, source: trace_core.TraceSource) void {
        switch (source) {
            .claude => self.claude = true,
            .antigravity => self.antigravity = true,
            .codex, .pi => self.other = true,
            .none => {},
        }
    }

    fn reconciled(self: GraphCorpus) bool {
        return self.claude or self.antigravity;
    }

    fn graphName(self: GraphCorpus) []const u8 {
        if (self.claude and !self.antigravity and !self.other) return "claude_sessions";
        if (self.antigravity and !self.claude and !self.other) return "antigravity_sessions";
        return "codex_sessions";
    }
};

const WorkerAssertion = struct {
    parent: []const u8,
    contradicted: bool = false,
};

fn writeReconciledEdges(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    edges: []const GraphEdgeView,
    limit: usize,
) !void {
    var workers: std.StringHashMapUnmanaged(WorkerAssertion) = .empty;
    var agy_called_pairs: std.StringHashMapUnmanaged(void) = .empty;
    for (edges) |edge| {
        if (!edge.reconciled()) continue;
        if (edge.antigravity and edge.call != null) {
            const pair = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ edge.parent, edge.worker });
            try agy_called_pairs.put(arena, pair, {});
        }
        const entry = try workers.getOrPut(arena, edge.worker);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .parent = edge.parent };
            continue;
        }
        if (!std.mem.eql(u8, entry.value_ptr.parent, edge.parent)) {
            entry.value_ptr.contradicted = true;
        }
    }
    var written: std.StringHashMapUnmanaged(void) = .empty;
    var count: usize = 0;
    for (edges) |edge| {
        if (count == limit) break;
        if (!edge.reconciled()) {
            try writeGraphEdge(writer, edge, false);
            count += 1;
            continue;
        }
        if (edge.antigravity and edge.call == null) {
            const pair = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ edge.parent, edge.worker });
            if (agy_called_pairs.contains(pair)) continue;
        }
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{c}{s}", .{
            edge.parent,
            edge.worker,
            @as(u8, if (edge.call == null) '0' else '1'),
            edge.call orelse "",
        });
        const seen = try written.getOrPut(arena, key);
        if (seen.found_existing) continue;
        try writeGraphEdge(writer, edge, workers.get(edge.worker).?.contradicted);
        count += 1;
    }
}

fn writeGraphEdge(writer: *std.Io.Writer, edge: GraphEdgeView, contradicted: bool) !void {
    try writer.writeAll("  ");
    try definition_core.canonical_json.writeCanonicalString(writer, edge.parent);
    try writer.writeAll(" -> ");
    try definition_core.canonical_json.writeCanonicalString(writer, edge.worker);
    try writer.writeAll(if (contradicted) " [contradiction=true];\n" else ";\n");
}

fn runTail(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    if (!options.once) return error.TailFollowRequiresExplicitRuntime;
    if (options.format != .json) return error.UnsupportedNativeFormat;
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, dir, options, true, &admitted);
    defer freePaths(allocator, &paths);
    const path = paths.items[0];
    try writer.writeByte('[');
    var first = true;
    var remaining = options.limit;
    if (opencode_adapter.recognizes(path)) {
        try writeOpenCodeTailRows(
            io,
            dir,
            allocator,
            writer,
            options,
            path,
            &first,
            &remaining,
        );
    } else {
        var trace_options = traceOptions(.source_events, &admitted, options);
        trace_options.implicit_raw = true;
        var trace = trace_core.parseSessionTrace(
            io,
            dir,
            allocator,
            path,
            trace_options,
        ) catch |err|
            return sourceFailure(options, path, err);
        defer trace.deinit(allocator);
        try rejectTraceWarnings(&trace, options);
        _ = try trace_adapter.writeRelationRowsJsonSelected(
            writer,
            &trace,
            .source_events,
            &first,
            .{ .remaining = &remaining, .tail_limit = options.limit },
        );
    }
    try writer.writeAll("]\n");
}

fn writeOpenCodeTailRows(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: Options,
    path: []const u8,
    first: *bool,
    remaining: *usize,
) !void {
    if (!try openCodePathPasses(io, dir, options, path)) return;
    var compilation = try compileTailAllFieldsQuery(allocator, remaining.*);
    defer compilation.deinit(allocator);
    const output_cells = try std.math.mul(
        usize,
        compilation.program.max_rows,
        compilation.program.output_field_indices.len,
    );
    if (output_cells > 4_000_000) return error.PhysicalQueryOutputBoundExceeded;
    const output = try allocator.alloc(execution.Value, output_cells);
    defer allocator.free(output);
    var runner = try execution.Runner.initOwnedAllocBounded(
        allocator,
        &compilation.program,
        output,
        query_output_bytes_max,
    );
    defer runner.deinit();
    const metrics = try opencode_adapter.feedFileSelected(
        io,
        dir,
        allocator,
        &compilation.program,
        &runner,
        path,
        256 * 1024 * 1024,
        .{},
    );
    try rejectSourceWarnings(
        options,
        path,
        metrics.warnings,
        "Malformed OpenCode prompt-history records",
    );
    const result = try runner.finish();
    const count = try writeOpenCodeQueryRowsReversed(
        writer,
        compilation.output_names,
        result.rows(),
        first,
    );
    remaining.* -|= count;
}

fn runFindSession(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    if (options.prompt == null and options.session_id == null) {
        return error.MissingFindSessionSelector;
    }
    if (options.format != .json) return error.UnsupportedNativeFormat;
    var agy_roots = if (options.path == null)
        try resolveOptionalAntigravityRoots(allocator, io, dir, options)
    else
        null;
    defer if (agy_roots) |*r| r.deinit(allocator);
    var target_options = options;
    if (agy_roots) |*r| target_options.antigravity_brains = r.brain_roots;
    var idx_ctx = if (options.path == null)
        try SessionIndexContext.open(
            io,
            dir,
            allocator,
            target_options,
            if (agy_roots) |*r| r else null,
        )
    else
        SessionIndexContext{};
    defer idx_ctx.deinit(allocator);
    errdefer idx_ctx.saveAfterFailure(io, dir, allocator);
    idx_ctx.require_full_warnings_clean = true;
    if (options.path == null) target_options.session_index = &idx_ctx;
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, dir, target_options, false, &admitted);
    defer freePaths(allocator, &paths);

    try writer.writeByte('[');
    var first = true;
    var remaining = options.limit;
    const selection = trace_adapter.RowSelection{
        .remaining = &remaining,
    };
    try emitFindSessionPaths(
        io,
        dir,
        allocator,
        writer,
        options,
        &admitted,
        &idx_ctx,
        paths.items,
        &first,
        &remaining,
        selection,
    );
    try writer.writeAll("]\n");
    try idx_ctx.saveDirtyBuckets(io, dir, allocator);
}

const FindSessionSlot = struct {
    trace: ?trace_core.CanonicalSessionTrace = null,
    summary: ?trace_core.CanonicalSessionTrace = null,
    err: ?anyerror = null,
    is_source_err: bool = false,
    skipped: bool = false,
};

fn emitFindSessionPaths(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: Options,
    admitted: *const trace_core.Admission,
    idx_ctx: *SessionIndexContext,
    paths: []const []const u8,
    first: *bool,
    remaining: *usize,
    selection: trace_adapter.RowSelection,
) !void {
    const msg_options = traceOptions(.turns, admitted, options);
    const summary_options = traceOptions(.sessions, admitted, options);
    var batch_cap: usize = 16;
    var pos: usize = 0;
    while (pos < paths.len) {
        if (selection.remaining != null and remaining.* == 0) break;
        const batch_len = @min(paths.len - pos, batch_cap);
        const batch = paths[pos .. pos + batch_len];
        if (!parallel.canParallelize(io, allocator, batch_len) or batchHasOpenCodePaths(batch)) {
            try emitFindSessionPath(
                io,
                dir,
                allocator,
                writer,
                options,
                admitted,
                idx_ctx,
                paths[pos],
                first,
                remaining,
                selection,
            );
            pos += 1;
            continue;
        }
        try emitFindSessionBatch(
            io,
            dir,
            allocator,
            writer,
            options,
            msg_options,
            summary_options,
            idx_ctx,
            batch,
            first,
            remaining,
            selection,
        );
        pos += batch_len;
        batch_cap = @min(native_parallel_batch_max, batch_cap * 2);
    }
}

fn loadFindSessionSlotWorker(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    options: Options,
    msg_options: trace_core.TraceParseOptions,
    summary_options: trace_core.TraceParseOptions,
    idx_ctx: *const SessionIndexContext,
    path: []const u8,
    slot: *FindSessionSlot,
) void {
    const skip = idx_ctx.canSkipFindPath(io, dir, allocator, path, options) catch |e| {
        slot.err = e;
        return;
    };
    if (skip) {
        slot.skipped = true;
        return;
    }
    const trace = trace_core.parseSessionTrace(io, dir, allocator, path, msg_options) catch |e| {
        slot.err = e;
        slot.is_source_err = true;
        return;
    };
    slot.trace = trace;
    if (trace.warnings.items.len != 0) return;
    const full_stat = trace.parsed_file_stat orelse return;
    const bucket = idx_ctx.bucketForPathConst(path) orelse return;
    const fresh = bucket.index.isFresh(
        io,
        dir,
        allocator,
        path,
        full_stat,
        options.antigravity_summary_cache,
    ) catch |e| {
        slot.err = e;
        return;
    };
    if (fresh != null) return;
    slot.summary = trace_core.parseSessionSummaryTrace(
        io,
        dir,
        allocator,
        path,
        summary_options,
    ) catch |e| switch (e) {
        error.Canceled, error.OutOfMemory => {
            slot.err = e;
            return;
        },
        else => return,
    };
}

fn dispatchFindSessionBatch(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    work_alloc: std.mem.Allocator,
    options: Options,
    msg_options: trace_core.TraceParseOptions,
    summary_options: trace_core.TraceParseOptions,
    idx_ctx: *const SessionIndexContext,
    batch: []const []const u8,
    slots: []FindSessionSlot,
) void {
    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        options: Options,
        msg_options: trace_core.TraceParseOptions,
        summary_options: trace_core.TraceParseOptions,
        idx_ctx: *const SessionIndexContext,
        batch: []const []const u8,
        slots: []FindSessionSlot,

        fn work(self: @This(), idx: usize) void {
            loadFindSessionSlotWorker(
                self.io,
                self.dir,
                self.allocator,
                self.options,
                self.msg_options,
                self.summary_options,
                self.idx_ctx,
                self.batch[idx],
                &self.slots[idx],
            );
        }
    };
    parallel.runIndexed(io, allocator, batch.len, Ctx{
        .io = io,
        .dir = dir,
        .allocator = work_alloc,
        .options = options,
        .msg_options = msg_options,
        .summary_options = summary_options,
        .idx_ctx = idx_ctx,
        .batch = batch,
        .slots = slots,
    }, Ctx.work);
}

fn emitFindSessionBatch(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: Options,
    msg_options: trace_core.TraceParseOptions,
    summary_options: trace_core.TraceParseOptions,
    idx_ctx: *SessionIndexContext,
    batch: []const []const u8,
    first: *bool,
    remaining: *usize,
    selection: trace_adapter.RowSelection,
) !void {
    const work_alloc = parallel.workerAllocator(allocator);
    var slots: [native_parallel_batch_max]FindSessionSlot = @splat(.{});
    defer for (slots[0..batch.len]) |*slot| {
        if (slot.trace) |*t| t.deinit(work_alloc);
        if (slot.summary) |*s| s.deinit(work_alloc);
    };
    dispatchFindSessionBatch(
        io,
        dir,
        allocator,
        work_alloc,
        options,
        msg_options,
        summary_options,
        idx_ctx,
        batch,
        slots[0..batch.len],
    );
    for (batch, slots[0..batch.len]) |path, *slot| {
        if (selection.remaining != null and remaining.* == 0) break;
        if (slot.err) |err| {
            return if (slot.is_source_err) sourceFailure(options, path, err) else err;
        }
        if (slot.skipped) continue;
        const trace = &slot.trace.?;
        try rejectTraceWarnings(trace, options);
        const summary_ptr: ?*const trace_core.CanonicalSessionTrace =
            if (slot.summary) |*s| s else null;
        try idx_ctx.recordCleanFullParseWithPrefetched(
            io,
            dir,
            allocator,
            path,
            trace,
            summary_ptr,
            options,
        );
        if (!findSessionMatches(trace, options)) continue;
        _ = try trace_adapter.writeRelationRowsJsonSelected(
            writer,
            trace,
            .sessions,
            first,
            selection,
        );
    }
}

fn emitFindSessionPath(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: Options,
    admitted: *const trace_core.Admission,
    idx_ctx: *SessionIndexContext,
    path: []const u8,
    first: *bool,
    remaining: *usize,
    selection: trace_adapter.RowSelection,
) !void {
    if (opencode_adapter.recognizes(path)) {
        var opencode_options = options;
        opencode_options.contains = options.prompt;
        return writeOpenCodeRelationRows(
            io,
            dir,
            allocator,
            writer,
            .sessions,
            opencode_options,
            path,
            first,
            remaining,
        );
    }
    if (try idx_ctx.canSkipFindPath(io, dir, allocator, path, options)) return;
    var trace = trace_core.parseSessionTrace(
        io,
        dir,
        allocator,
        path,
        traceOptions(.turns, admitted, options),
    ) catch |err| return sourceFailure(options, path, err);
    defer trace.deinit(allocator);
    try rejectTraceWarnings(&trace, options);
    const summary_options = traceOptions(.sessions, admitted, options);
    try idx_ctx.recordCleanFullParse(io, dir, allocator, path, &trace, summary_options, options);
    if (!findSessionMatches(&trace, options)) return;
    _ = try trace_adapter.writeRelationRowsJsonSelected(
        writer,
        &trace,
        .sessions,
        first,
        selection,
    );
}

fn findSessionMatches(trace: *const trace_core.CanonicalSessionTrace, options: Options) bool {
    if (options.session_id) |wanted| {
        const actual = trace.session.session_id orelse return false;
        if (!std.mem.eql(u8, actual, wanted)) return false;
    }
    if (options.prompt) |needle| {
        if (!traceContainsPrompt(trace, needle)) return false;
    }
    return sessionPasses(trace.session, options);
}

fn runDatasets(writer: *std.Io.Writer, options: Options) !void {
    if (options.format == .text) {
        inline for (@typeInfo(physical.Relation).@"enum".field_names) |field_name| {
            try writer.print("{s}\n", .{field_name});
        }
        return;
    }
    if (options.format != .json) return error.UnsupportedNativeFormat;
    try writer.writeByte('[');
    inline for (@typeInfo(physical.Relation).@"enum".field_names, 0..) |field_name, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"dataset\":");
        try definition_core.canonical_json.writeCanonicalString(writer, field_name);
        try writer.writeAll(",\"description\":\"canonical physical execution relation\"}");
    }
    try writer.writeAll("]\n");
}

fn runDatasetSchema(
    writer: *std.Io.Writer,
    options: Options,
) !void {
    const name = options.dataset orelse return error.MissingDataset;
    const relation = try physical.Relation.parse(name);
    if (options.format == .text) {
        for (relation.fields()) |field| {
            try writer.print(
                "{s}\t{s}\t{s}\n",
                .{
                    field.name,
                    @tagName(field.kind),
                    if (field.nullable) "nullable" else "required",
                },
            );
        }
        return;
    }
    if (options.format != .json) return error.UnsupportedNativeFormat;
    try writer.writeByte('[');
    for (relation.fields(), 0..) |field, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"dataset\":");
        try definition_core.canonical_json.writeCanonicalString(writer, name);
        try writer.writeAll(",\"field\":");
        try definition_core.canonical_json.writeCanonicalString(writer, field.name);
        try writer.print(",\"index\":{d},\"kind\":", .{index});
        try definition_core.canonical_json.writeCanonicalString(
            writer,
            @tagName(field.kind),
        );
        try writer.print(",\"nullable\":{}}}", .{field.nullable});
    }
    try writer.writeAll("]\n");
}

const QueryFormat = enum {
    json,
    jsonl,
};

const QueryCompilation = struct {
    program: execution.Program,
    output_names: [][]const u8,
    relation: physical.Relation,
    format: QueryFormat,
    explicit_raw: bool,

    fn deinit(self: *QueryCompilation, allocator: std.mem.Allocator) void {
        self.program.deinit(allocator);
        allocator.free(self.output_names);
        self.* = undefined;
    }
};

const Demand = struct {
    relation: physical.Relation,
    physical_indices: [256]u16 = undefined,
    explicit_raw: bool = false,
    count: usize = 0,

    fn add(self: *Demand, name: []const u8) !u16 {
        const physical_index = try self.relation.fieldIndex(name);
        for (self.physical_indices[0..self.count], 0..) |existing, index| {
            if (existing == physical_index) return @intCast(index);
        }
        if (self.count == self.physical_indices.len) {
            return error.PhysicalQueryTooWide;
        }
        self.physical_indices[self.count] = physical_index;
        self.count += 1;
        return @intCast(self.count - 1);
    }
};

fn runQuery(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    const raw_spec = options.spec orelse return error.MissingQuerySpec;
    const spec_bytes = try loadQuerySpecAlloc(allocator, io, dir, raw_spec);
    defer allocator.free(spec_bytes);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        spec_bytes,
        .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .@"error",
        },
    );
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return error.InvalidQuerySpec,
    };
    return runQueryObject(allocator, writer, io, dir, options, object);
}

fn runQueryObject(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    object: std.json.ObjectMap,
) !void {
    var query_options = try queryTargetOptions(options, object);
    var matcher_opt = try query_options.initRepoMatcher(allocator, io, dir);
    defer if (matcher_opt) |*m| m.deinit(allocator);
    if (matcher_opt) |*m| query_options.repo_matcher = m;
    var compilation = try compileQuery(allocator, object);
    defer compilation.deinit(allocator);
    if (query_options.format != .json) return error.UnsupportedNativeFormat;

    const output_cells = std.math.mul(
        usize,
        compilation.program.max_rows,
        compilation.program.output_field_indices.len,
    ) catch return error.PhysicalQueryOutputBoundExceeded;
    if (output_cells > 4_000_000) {
        return error.PhysicalQueryOutputBoundExceeded;
    }
    const output = try allocator.alloc(execution.Value, output_cells);
    defer allocator.free(output);
    var runner = try execution.Runner.initOwnedAllocBounded(
        allocator,
        &compilation.program,
        output,
        query_output_bytes_max,
    );
    defer runner.deinit();
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(
        allocator,
        io,
        dir,
        relationTargets(query_options, compilation.relation),
        false,
        &admitted,
    );
    defer freePaths(allocator, &paths);
    try feedQueryPaths(
        io,
        dir,
        allocator,
        paths.items,
        query_options,
        &compilation,
        &runner,
        &admitted,
    );
    const result = try runner.finish();
    try writeQueryRows(
        writer,
        result.rows(),
        compilation.output_names,
        compilation.format,
    );
}

const QuerySlot = struct {
    trace: ?trace_core.CanonicalSessionTrace = null,
    err: ?anyerror = null,
};

fn feedQueryPaths(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    options: Options,
    compilation: *const QueryCompilation,
    runner: *execution.Runner,
    admission: *const trace_core.Admission,
) !void {
    var trace_options = trace_adapter.traceParseOptions(
        compilation.relation,
        compilation.program.source_field_indices,
        .{
            .admission = admission,
            .antigravity_summary_cache = options.antigravity_summary_cache,
            .repo_matcher = options.repo_matcher,
        },
    );
    trace_options.implicit_raw = !compilation.explicit_raw;
    var batch_cap: usize = 16;
    var pos: usize = 0;
    while (pos < paths.len) {
        const batch_len = @min(paths.len - pos, batch_cap);
        const batch = paths[pos .. pos + batch_len];
        if (!parallel.canParallelize(io, allocator, batch_len) or batchHasOpenCodePaths(batch)) {
            const feed_result = try feedQueryPath(
                io,
                dir,
                allocator,
                paths[pos],
                options,
                compilation,
                runner,
                admission,
            );
            if (feed_result == .stop) break;
            pos += 1;
            continue;
        }
        const feed_result = try feedQueryBatch(
            io,
            dir,
            allocator,
            batch,
            options,
            compilation,
            trace_options,
            runner,
        );
        if (feed_result == .stop) break;
        pos += batch_len;
        batch_cap = @min(native_parallel_batch_max, batch_cap * 2);
    }
}

fn feedQueryBatch(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    batch: []const []const u8,
    options: Options,
    compilation: *const QueryCompilation,
    trace_options: trace_core.TraceParseOptions,
    runner: *execution.Runner,
) !execution.Feed {
    const work_alloc = parallel.workerAllocator(allocator);
    var slots: [native_parallel_batch_max]QuerySlot = @splat(.{});
    defer for (slots[0..batch.len]) |*slot| {
        if (slot.trace) |*t| t.deinit(work_alloc);
    };
    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        batch: []const []const u8,
        summary: bool,
        trace_options: trace_core.TraceParseOptions,
        slots: []QuerySlot,

        fn work(self: @This(), idx: usize) void {
            const parsed = if (self.summary)
                trace_core.parseSessionSummaryTrace(
                    self.io,
                    self.dir,
                    self.allocator,
                    self.batch[idx],
                    self.trace_options,
                )
            else
                trace_core.parseSessionTrace(
                    self.io,
                    self.dir,
                    self.allocator,
                    self.batch[idx],
                    self.trace_options,
                );
            self.slots[idx].trace = parsed catch |e| {
                self.slots[idx].err = e;
                return;
            };
        }
    };
    parallel.runIndexed(io, allocator, batch.len, Ctx{
        .io = io,
        .dir = dir,
        .allocator = work_alloc,
        .batch = batch,
        .summary = compilation.relation == .sessions,
        .trace_options = trace_options,
        .slots = slots[0..batch.len],
    }, Ctx.work);
    for (batch, slots[0..batch.len]) |path, *slot| {
        if (slot.err) |err| return sourceFailure(options, path, err);
        const trace = &slot.trace.?;
        try rejectTraceWarnings(trace, options);
        if (compilation.relation == .sessions) {
            if (!sessionPasses(trace.session, options)) continue;
        } else if (!sessionMetadataPasses(trace.session, options)) {
            continue;
        }
        const feed = try feedParsedQueryTrace(allocator, options, compilation, runner, trace);
        if (feed == .stop) return .stop;
    }
    return .continue_scanning;
}

fn feedQueryPath(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
    compilation: *const QueryCompilation,
    runner: *execution.Runner,
    admission: *const trace_core.Admission,
) !execution.Feed {
    if (opencode_adapter.recognizes(path)) {
        return feedOpenCodeQueryPath(
            io,
            dir,
            allocator,
            path,
            options,
            compilation,
            runner,
        );
    }
    var trace_options = trace_adapter.traceParseOptions(
        compilation.relation,
        compilation.program.source_field_indices,
        .{
            .admission = admission,
            .antigravity_summary_cache = options.antigravity_summary_cache,
            .repo_matcher = options.repo_matcher,
        },
    );
    trace_options.implicit_raw = !compilation.explicit_raw;
    var trace = (if (compilation.relation == .sessions)
        trace_core.parseSessionSummaryTrace(io, dir, allocator, path, trace_options)
    else
        trace_core.parseSessionTrace(io, dir, allocator, path, trace_options)) catch |err|
        return sourceFailure(options, path, err);
    defer trace.deinit(allocator);
    try rejectTraceWarnings(&trace, options);
    if (compilation.relation == .sessions) {
        if (!sessionPasses(trace.session, options)) {
            return .continue_scanning;
        }
    } else if (!sessionMetadataPasses(trace.session, options)) {
        return .continue_scanning;
    }
    return feedParsedQueryTrace(allocator, options, compilation, runner, &trace);
}

fn feedParsedQueryTrace(
    allocator: std.mem.Allocator,
    options: Options,
    compilation: *const QueryCompilation,
    runner: *execution.Runner,
    trace: *const trace_core.CanonicalSessionTrace,
) !execution.Feed {
    const selection = trace_adapter.RowSelection{
        .since_ms = options.since_ms,
        .until_ms = options.until_ms,
    };
    return switch (compilation.relation) {
        .structured_documents, .structured_values => result: {
            var index = try structured.build(
                allocator,
                trace,
                compilation.relation == .structured_values,
                .{},
            );
            defer index.deinit(allocator);
            break :result try structured.feedSelected(
                runner,
                &compilation.program,
                &index,
                options.since_ms,
                options.until_ms,
            );
        },
        else => try trace_adapter.feedTraceSelected(
            runner,
            &compilation.program,
            trace,
            selection,
        ),
    };
}

fn feedOpenCodeQueryPath(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
    compilation: *const QueryCompilation,
    runner: *execution.Runner,
) !execution.Feed {
    if (options.repo != null or
        options.since_ms != null or
        options.until_ms != null)
    {
        return error.OpenCodePromptHistorySelectorUnavailable;
    }
    if (options.session_id) |wanted| {
        var session_id_buffer: [64]u8 = undefined;
        const session_id = try opencode_adapter.sessionId(
            &session_id_buffer,
            path,
        );
        if (!std.mem.eql(u8, wanted, session_id)) {
            return .continue_scanning;
        }
    }
    const metrics = try opencode_adapter.feedFile(
        io,
        dir,
        allocator,
        &compilation.program,
        runner,
        path,
        256 * 1024 * 1024,
    );
    try rejectSourceWarnings(
        options,
        path,
        metrics.warnings,
        "Malformed OpenCode prompt-history records",
    );
    return if (runner.stopped) .stop else .continue_scanning;
}

fn rejectTraceWarnings(trace: *const trace_core.CanonicalSessionTrace, options: Options) !void {
    if (trace.warnings.items.len != 0) {
        try rejectSourceWarnings(
            options,
            trace.session.path,
            trace.warnings.items.len,
            trace.warnings.items[0],
        );
    }
}

fn rejectSourceWarnings(
    options: Options,
    path: []const u8,
    count: usize,
    message: []const u8,
) !void {
    if (count != 0) {
        if (options.diagnostic) |diagnostic| try diagnostic.record(path, message, count);
        return error.PhysicalSourceWarningsPresent;
    }
}

fn sourceFailure(options: Options, path: []const u8, err: anyerror) anyerror {
    if (options.diagnostic) |diagnostic| {
        diagnostic.record(path, @errorName(err), 0) catch |failure| return failure;
    }
    return err;
}

fn loadQuerySpecAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    raw: []const u8,
) ![]u8 {
    if (raw.len > 1 and raw[0] == '@') {
        return dir.readFileAlloc(
            io,
            raw[1..],
            allocator,
            .limited(4 * 1024 * 1024),
        );
    }
    if (raw.len > 4 * 1024 * 1024) return error.QuerySpecTooLarge;
    return allocator.dupe(u8, raw);
}

fn queryTargetOptions(
    base: Options,
    object: std.json.ObjectMap,
) !Options {
    var options = base;
    if (object.get("params")) |params_value| {
        const params = switch (params_value) {
            .object => |value| value,
            else => return error.InvalidQueryParams,
        };
        try definition_core.json.requireExactKeys(params, &.{
            "path",
            "session_id",
            "root",
            "repo",
        });
        if (params.get("path")) |value| {
            if (options.path != null) return error.DuplicatePathSelector;
            options.path = try jsonString(value, error.InvalidQueryPath);
        }
        if (params.get("session_id")) |value| {
            if (options.session_id != null) {
                return error.DuplicateSessionSelector;
            }
            options.session_id = try jsonString(
                value,
                error.InvalidQuerySession,
            );
        }
        if (params.get("root")) |value| {
            if (options.root != null) return error.DuplicateRootSelector;
            options.root = try jsonString(value, error.InvalidQueryRoot);
        }
        if (params.get("repo")) |value| {
            if (options.repo != null) return error.DuplicateRepoSelector;
            options.repo = try jsonString(value, error.InvalidQueryRepo);
        }
    }
    if (options.path != null and
        (options.session_id != null or options.current))
    {
        return error.ConflictingSessionSelectors;
    }
    if (options.session_id != null and options.current) {
        return error.ConflictingSessionSelectors;
    }
    try rejectSourceConflict(options);
    return options;
}

fn compileQuery(
    allocator: std.mem.Allocator,
    object: std.json.ObjectMap,
) !QueryCompilation {
    try definition_core.json.requireExactKeys(object, &.{
        "dataset",
        "select",
        "where",
        "sort",
        "limit",
        "format",
        "params",
    });
    const dataset = try jsonString(
        object.get("dataset") orelse return error.MissingQueryDataset,
        error.InvalidQueryDataset,
    );
    const relation = try physical.Relation.parse(dataset);
    var demand = Demand{ .relation = relation };

    var output_names: std.ArrayList([]const u8) = .empty;
    defer output_names.deinit(allocator);
    var output_fields: std.ArrayList(u16) = .empty;
    defer output_fields.deinit(allocator);
    try appendQueryOutputFields(
        allocator,
        object,
        relation,
        &demand,
        &output_names,
        &output_fields,
    );

    var predicates: std.ArrayList(execution.RuntimePredicate) = .empty;
    defer predicates.deinit(allocator);
    try appendQueryPredicates(allocator, object, &demand, &predicates);

    var sort_keys: std.ArrayList(execution.RuntimeSortKey) = .empty;
    defer sort_keys.deinit(allocator);
    try appendQuerySortKeys(allocator, object, &demand, &sort_keys);

    const limit = if (object.get("limit")) |value|
        try queryLimit(value)
    else
        0;
    const format = if (object.get("format")) |value|
        try queryFormat(try jsonString(value, error.InvalidQueryFormat))
    else
        .json;
    return finishQueryCompilation(
        allocator,
        relation,
        &demand,
        &output_names,
        &output_fields,
        &predicates,
        &sort_keys,
        limit,
        format,
    );
}

fn appendQueryOutputFields(
    allocator: std.mem.Allocator,
    object: std.json.ObjectMap,
    relation: physical.Relation,
    demand: *Demand,
    names: *std.ArrayList([]const u8),
    fields: *std.ArrayList(u16),
) !void {
    if (object.get("select")) |select_value| {
        const select = switch (select_value) {
            .array => |value| value,
            else => return error.InvalidQuerySelect,
        };
        if (select.items.len == 0) return error.EmptyQuerySelect;
        for (select.items) |item| {
            const name = try jsonString(item, error.InvalidQuerySelect);
            for (names.items) |prior| {
                if (std.mem.eql(u8, prior, name)) {
                    return error.DuplicateQueryProjection;
                }
            }
            try names.append(allocator, name);
            try fields.append(allocator, try demand.add(name));
            if (std.mem.eql(u8, name, "raw_json")) demand.explicit_raw = true;
        }
        return;
    }
    for (relation.fields()) |field| {
        try names.append(allocator, field.name);
        try fields.append(allocator, try demand.add(field.name));
    }
}

fn appendQueryPredicates(
    allocator: std.mem.Allocator,
    object: std.json.ObjectMap,
    demand: *Demand,
    predicates: *std.ArrayList(execution.RuntimePredicate),
) !void {
    const where_value = object.get("where") orelse return;
    const where = switch (where_value) {
        .array => |value| value,
        else => return error.InvalidQueryWhere,
    };
    if (where.items.len > 128) return error.TooManyQueryPredicates;
    for (where.items) |item| {
        const clause = switch (item) {
            .object => |value| value,
            else => return error.InvalidQueryWhere,
        };
        try definition_core.json.requireExactKeys(clause, &.{
            "field",
            "op",
            "value",
            "case_insensitive",
        });
        const field = try jsonString(
            clause.get("field") orelse return error.MissingQueryField,
            error.InvalidQueryField,
        );
        const operator = try queryPredicateOperator(
            if (clause.get("op")) |value|
                try jsonString(value, error.InvalidQueryOperator)
            else
                "eq",
        );
        const operand = try queryValue(
            clause.get("value") orelse return error.MissingQueryValue,
        );
        const case_insensitive =
            if (clause.get("case_insensitive")) |value|
                try jsonBool(value, error.InvalidQueryCaseFlag)
            else
                false;
        try predicates.append(allocator, .{
            .field_index = try demand.add(field),
            .operator = operator,
            .operand = operand,
            .case_insensitive = case_insensitive,
        });
    }
}

fn appendQuerySortKeys(
    allocator: std.mem.Allocator,
    object: std.json.ObjectMap,
    demand: *Demand,
    sort_keys: *std.ArrayList(execution.RuntimeSortKey),
) !void {
    const sort_value = object.get("sort") orelse return;
    const sort = switch (sort_value) {
        .array => |value| value,
        else => return error.InvalidQuerySort,
    };
    if (sort.items.len > 32) return error.TooManyQuerySortKeys;
    for (sort.items) |item| {
        const raw = try jsonString(item, error.InvalidQuerySort);
        if (raw.len == 0) return error.InvalidQuerySort;
        const descending = raw[0] == '-';
        const name = if (descending) raw[1..] else raw;
        if (name.len == 0) return error.InvalidQuerySort;
        try sort_keys.append(allocator, .{
            .field_index = try demand.add(name),
            .direction = if (descending) .descending else .ascending,
            .nulls = .last,
        });
    }
}

const QueryOperations = struct {
    items: []execution.RuntimeOperation,
    first_blocking: ?u16,
    limit_state_count: u16,
    max_rows: usize,
};

fn buildQueryOperations(
    allocator: std.mem.Allocator,
    predicate_count: usize,
    sort_count: usize,
    limit: usize,
) !QueryOperations {
    var operations: std.ArrayList(execution.RuntimeOperation) = .empty;
    defer operations.deinit(allocator);
    if (predicate_count != 0) {
        try operations.append(allocator, .{
            .filter_all = .{ .start = 0, .len = @intCast(predicate_count) },
        });
    }
    var first_blocking: ?u16 = null;
    var limit_state_count: u16 = 0;
    if (sort_count != 0 and limit != 0) {
        first_blocking = @intCast(operations.items.len);
        try operations.append(allocator, .{
            .top_k = .{
                .keys = .{ .start = 0, .len = @intCast(sort_count) },
                .count = limit,
            },
        });
    } else {
        if (sort_count != 0) {
            first_blocking = @intCast(operations.items.len);
            try operations.append(allocator, .{
                .sort = .{ .start = 0, .len = @intCast(sort_count) },
            });
        }
        if (limit != 0) {
            limit_state_count = 1;
            try operations.append(allocator, .{
                .limit = .{ .count = limit, .state_index = 0 },
            });
        }
    }
    return .{
        .items = try operations.toOwnedSlice(allocator),
        .first_blocking = first_blocking,
        .limit_state_count = limit_state_count,
        .max_rows = if (limit != 0) limit else 100_000,
    };
}

fn finishQueryCompilation(
    allocator: std.mem.Allocator,
    relation: physical.Relation,
    demand: *const Demand,
    output_names: *std.ArrayList([]const u8),
    output_fields: *std.ArrayList(u16),
    predicates: *std.ArrayList(execution.RuntimePredicate),
    sort_keys: *std.ArrayList(execution.RuntimeSortKey),
    limit: usize,
    format: QueryFormat,
) !QueryCompilation {
    const operation_set = try buildQueryOperations(
        allocator,
        predicates.items.len,
        sort_keys.items.len,
        limit,
    );
    errdefer allocator.free(operation_set.items);
    const source_fields = try allocator.dupe(
        u16,
        demand.physical_indices[0..demand.count],
    );
    errdefer allocator.free(source_fields);
    const materialized_fields = try allocator.alloc(
        u16,
        if (operation_set.first_blocking == null) 0 else demand.count,
    );
    errdefer allocator.free(materialized_fields);
    for (materialized_fields, 0..) |*field, index| {
        field.* = @intCast(index);
    }
    const owned_predicates = try predicates.toOwnedSlice(allocator);
    errdefer allocator.free(owned_predicates);
    const owned_sort_keys = try sort_keys.toOwnedSlice(allocator);
    errdefer allocator.free(owned_sort_keys);
    const distinct_fields = try allocator.alloc(u16, 0);
    errdefer allocator.free(distinct_fields);
    const aggregate_metrics = try allocator.alloc(
        execution.RuntimeAggregateMetric,
        0,
    );
    errdefer allocator.free(aggregate_metrics);
    const owned_output_fields = try output_fields.toOwnedSlice(allocator);
    errdefer allocator.free(owned_output_fields);
    const owned_output_names = try output_names.toOwnedSlice(allocator);
    errdefer allocator.free(owned_output_names);

    return .{
        .program = .{
            .source = .{ .physical = relation },
            .source_width = @intCast(demand.count),
            .source_field_indices = source_fields,
            .materialized_field_indices = materialized_fields,
            .source_row_bound = null,
            .operations = operation_set.items,
            .predicates = owned_predicates,
            .sort_keys = owned_sort_keys,
            .distinct_fields = distinct_fields,
            .aggregate_metrics = aggregate_metrics,
            .output_field_indices = owned_output_fields,
            .limit_state_count = operation_set.limit_state_count,
            .first_blocking_operation = operation_set.first_blocking,
            .max_rows = operation_set.max_rows,
        },
        .output_names = owned_output_names,
        .explicit_raw = demand.explicit_raw,
        .relation = relation,
        .format = format,
    };
}

fn queryPredicateOperator(
    raw: []const u8,
) !native_plan.PredicateOperator {
    if (std.mem.eql(u8, raw, "eq") or
        std.mem.eql(u8, raw, "exact"))
    {
        return .exact;
    }
    if (std.mem.eql(u8, raw, "neq") or
        std.mem.eql(u8, raw, "not-equal"))
    {
        return .not_equal;
    }
    if (std.mem.eql(u8, raw, "contains")) return .contains;
    if (std.mem.eql(u8, raw, "prefix")) return .prefix;
    if (std.mem.eql(u8, raw, "suffix")) return .suffix;
    return error.UnsupportedQueryPredicate;
}

fn queryValue(value: std.json.Value) !execution.Value {
    return switch (value) {
        .string => |text| .{ .string = text },
        .integer => |number| .{ .integer = number },
        .float => |number| if (std.math.isFinite(number))
            .{ .float = number }
        else
            error.InvalidQueryValue,
        .bool => |boolean| .{ .boolean = boolean },
        .null => .null,
        else => error.InvalidQueryValue,
    };
}

fn queryLimit(value: std.json.Value) !usize {
    const number = switch (value) {
        .integer => |integer| integer,
        else => return error.InvalidQueryLimit,
    };
    if (number <= 0 or number > 100_000) return error.InvalidQueryLimit;
    return @intCast(number);
}

fn queryFormat(raw: []const u8) !QueryFormat {
    if (std.mem.eql(u8, raw, "json")) return .json;
    if (std.mem.eql(u8, raw, "jsonl")) return .jsonl;
    return error.InvalidQueryFormat;
}

fn writeQueryRows(
    writer: *std.Io.Writer,
    rows: execution.Rows,
    names: []const []const u8,
    format: QueryFormat,
) !void {
    const count = try rows.count();
    if (format == .json) try writer.writeByte('[');
    for (0..count) |row_index| {
        if (format == .json and row_index != 0) try writer.writeByte(',');
        const row = rows.row(row_index);
        try writer.writeByte('{');
        for (names, row, 0..) |name, value, field_index| {
            if (field_index != 0) try writer.writeByte(',');
            try definition_core.canonical_json.writeCanonicalString(writer, name);
            try writer.writeByte(':');
            try writeQueryValue(writer, value);
        }
        try writer.writeByte('}');
        if (format == .jsonl) try writer.writeByte('\n');
    }
    if (format == .json) try writer.writeAll("]\n");
}

fn writeOpenCodeRelationRows(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    relation: physical.Relation,
    options: Options,
    path: []const u8,
    first: *bool,
    remaining: *usize,
) !void {
    if (!try openCodePathPasses(io, dir, options, path)) return;
    const limit = remaining.*;
    var compilation = try compileAllFieldsQuery(
        allocator,
        relation,
        limit,
    );
    defer compilation.deinit(allocator);
    const output_cells = try std.math.mul(
        usize,
        compilation.program.max_rows,
        compilation.program.output_field_indices.len,
    );
    if (output_cells > 4_000_000) {
        return error.PhysicalQueryOutputBoundExceeded;
    }
    const output = try allocator.alloc(execution.Value, output_cells);
    defer allocator.free(output);
    var runner = try execution.Runner.initOwnedAllocBounded(
        allocator,
        &compilation.program,
        output,
        query_output_bytes_max,
    );
    defer runner.deinit();
    const metrics = try opencode_adapter.feedFileSelected(
        io,
        dir,
        allocator,
        &compilation.program,
        &runner,
        path,
        256 * 1024 * 1024,
        .{
            .status = if (relation == .turns) options.status else null,
            .contains = if (relation == .turns or relation == .sessions)
                options.contains
            else
                null,
        },
    );
    try rejectSourceWarnings(
        options,
        path,
        metrics.warnings,
        "Malformed OpenCode prompt-history records",
    );
    const result = try runner.finish();
    const rows = result.rows();
    const count = try writeOpenCodeQueryRows(
        writer,
        compilation.output_names,
        rows,
        first,
    );
    remaining.* -|= count;
}

pub fn excludesCurrentOpenCode(
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    path: []const u8,
) !bool {
    if (!options.exclude_current or !opencode_adapter.recognizes(path)) return false;
    if (try options.excludesPath(io, dir, path)) return true;
    var buffer: [64]u8 = undefined;
    const id = try opencode_adapter.sessionId(&buffer, path);
    return matchesCurrentSession(path, id, options);
}

fn openCodePathPasses(io: std.Io, dir: std.Io.Dir, options: Options, path: []const u8) !bool {
    if (try excludesCurrentOpenCode(io, dir, options, path)) return false;
    if (options.repo != null or
        options.since_ms != null or
        options.until_ms != null)
    {
        return error.OpenCodePromptHistorySelectorUnavailable;
    }
    if (options.session_id) |wanted| {
        var session_id_buffer: [64]u8 = undefined;
        const session_id = try opencode_adapter.sessionId(
            &session_id_buffer,
            path,
        );
        return std.mem.eql(u8, wanted, session_id);
    }
    return true;
}

fn writeOpenCodeQueryRows(
    writer: *std.Io.Writer,
    names: []const []const u8,
    rows: execution.Rows,
    first: *bool,
) !usize {
    const count = try rows.count();
    for (0..count) |row_index| {
        if (!first.*) try writer.writeByte(',');
        first.* = false;
        const row = rows.row(row_index);
        try writer.writeByte('{');
        for (names, row, 0..) |name, value, field_index| {
            if (field_index != 0) try writer.writeByte(',');
            try definition_core.canonical_json.writeCanonicalString(
                writer,
                name,
            );
            try writer.writeByte(':');
            try writeQueryValue(writer, value);
        }
        try writer.writeByte('}');
    }
    return count;
}

fn writeOpenCodeQueryRowsReversed(
    writer: *std.Io.Writer,
    names: []const []const u8,
    rows: execution.Rows,
    first: *bool,
) !usize {
    const count = try rows.count();
    var idx = count;
    while (idx > 0) {
        idx -= 1;
        if (!first.*) try writer.writeByte(',');
        first.* = false;
        const row = rows.row(idx);
        try writer.writeByte('{');
        for (names, row, 0..) |name, value, field_index| {
            if (field_index != 0) try writer.writeByte(',');
            try definition_core.canonical_json.writeCanonicalString(writer, name);
            try writer.writeByte(':');
            try writeQueryValue(writer, value);
        }
        try writer.writeByte('}');
    }
    return count;
}

fn compileTailAllFieldsQuery(
    allocator: std.mem.Allocator,
    limit: usize,
) !QueryCompilation {
    var demand = Demand{ .relation = .source_events };
    var output_names: std.ArrayList([]const u8) = .empty;
    defer output_names.deinit(allocator);
    var output_fields: std.ArrayList(u16) = .empty;
    defer output_fields.deinit(allocator);
    for (physical.Relation.source_events.fields()) |field| {
        try output_names.append(allocator, field.name);
        try output_fields.append(allocator, try demand.add(field.name));
    }
    var predicates: std.ArrayList(execution.RuntimePredicate) = .empty;
    defer predicates.deinit(allocator);
    var sort_keys: std.ArrayList(execution.RuntimeSortKey) = .empty;
    defer sort_keys.deinit(allocator);
    try sort_keys.append(allocator, .{
        .field_index = try demand.add("line_number"),
        .direction = .descending,
        .nulls = .last,
    });
    return finishQueryCompilation(
        allocator,
        .source_events,
        &demand,
        &output_names,
        &output_fields,
        &predicates,
        &sort_keys,
        limit,
        .json,
    );
}

fn compileAllFieldsQuery(
    allocator: std.mem.Allocator,
    relation: physical.Relation,
    limit: usize,
) !QueryCompilation {
    var demand = Demand{ .relation = relation };
    var output_names: std.ArrayList([]const u8) = .empty;
    defer output_names.deinit(allocator);
    var output_fields: std.ArrayList(u16) = .empty;
    defer output_fields.deinit(allocator);
    for (relation.fields()) |field| {
        try output_names.append(allocator, field.name);
        try output_fields.append(allocator, try demand.add(field.name));
    }
    var predicates: std.ArrayList(execution.RuntimePredicate) = .empty;
    defer predicates.deinit(allocator);
    var sort_keys: std.ArrayList(execution.RuntimeSortKey) = .empty;
    defer sort_keys.deinit(allocator);
    return finishQueryCompilation(
        allocator,
        relation,
        &demand,
        &output_names,
        &output_fields,
        &predicates,
        &sort_keys,
        limit,
        .json,
    );
}

fn writeQueryValue(
    writer: *std.Io.Writer,
    value: execution.Value,
) !void {
    switch (value) {
        .string => |text| {
            try definition_core.canonical_json.writeCanonicalString(writer, text);
        },
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{d}", .{number}),
        .boolean => |boolean| {
            try writer.writeAll(if (boolean) "true" else "false");
        },
        .json => |json| try writer.writeAll(json),
        .null => try writer.writeAll("null"),
    }
}

fn jsonString(value: std.json.Value, err: anyerror) ![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => err,
    };
}

fn jsonBool(value: std.json.Value, err: anyerror) !bool {
    return switch (value) {
        .bool => |boolean| boolean,
        else => err,
    };
}

fn runIndex(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    if (options.format != .json) return error.UnsupportedNativeFormat;
    const action = options.action orelse "build";
    if (!std.mem.eql(u8, action, "build") and
        !std.mem.eql(u8, action, "refresh") and
        !std.mem.eql(u8, action, "status"))
    {
        return error.UnknownIndexAction;
    }
    const status_only = std.mem.eql(u8, action, "status");
    const stats = try executeIndexAction(allocator, io, dir, options, status_only);
    defer allocator.free(stats.root);
    defer if (stats.archive_root) |a| allocator.free(a);
    try writer.writeAll("{\"schema\":\"seq-index-result/v1\",\"root\":");
    try definition_core.canonical_json.writeCanonicalString(writer, stats.root);
    try writer.writeAll(",\"archive_root\":");
    if (stats.archive_root) |a|
        try definition_core.canonical_json.writeCanonicalString(writer, a)
    else
        try writer.writeAll("null");
    try writer.writeAll(",\"action\":");
    try definition_core.canonical_json.writeCanonicalString(writer, action);
    try writer.print(
        ",\"files\":{d},\"indexed\":{d},\"reused\":{d},\"parsed\":{d}," ++
            "\"failed_files\":{d},\"total_bytes\":{d},\"newest_mtime_ns\":{d}," ++
            "\"authority_granted\":false}}\n",
        .{
            stats.files,
            stats.indexed,
            stats.reused,
            stats.parsed,
            stats.failed_files,
            stats.total_bytes,
            stats.newest_mtime_ns,
        },
    );
}

const IndexStats = struct {
    root: []u8,
    archive_root: ?[]u8 = null,
    files: u64 = 0,
    indexed: u64 = 0,
    reused: u64 = 0,
    parsed: u64 = 0,
    failed_files: u64 = 0,
    total_bytes: u64 = 0,
    newest_mtime_ns: i128 = 0,

    fn indexFile(
        self: *IndexStats,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        idx_ctx: *SessionIndexContext,
        path: []const u8,
        options: Options,
        summary_opts: trace_core.TraceParseOptions,
        status_only: bool,
    ) !void {
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.FileNotFound => return,
                else => return err,
            };
        if (stat.kind != .file) return;
        self.total_bytes = std.math.add(u64, self.total_bytes, stat.size) catch
            return error.SessionCorpusByteCountOverflow;
        self.newest_mtime_ns = @max(self.newest_mtime_ns, stat.mtime.nanoseconds);
        self.files += 1;
        if (opencode_adapter.recognizes(path)) return;
        if (try idx_ctx.freshEntry(io, dir, allocator, path, stat, options) != null) {
            self.reused += 1;
            self.indexed += 1;
            return;
        }
        if (status_only) return;
        var trace = trace_core.parseSessionSummaryTrace(
            io,
            dir,
            allocator,
            path,
            summary_opts,
        ) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {
                self.failed_files += 1;
                return;
            },
        };
        defer trace.deinit(allocator);
        self.parsed += 1;
        if (try idx_ctx.recordTrace(allocator, path, &trace)) self.indexed += 1;
    }
};

fn executeIndexAction(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    status_only: bool,
) !IndexStats {
    var agy_roots = try resolveOptionalAntigravityRoots(allocator, io, dir, options);
    defer if (agy_roots) |*r| r.deinit(allocator);
    var target_options = options;
    if (agy_roots) |*r| target_options.antigravity_brains = r.brain_roots;
    const agy_ptr: ?*const antigravity_native.Roots = if (agy_roots) |*r| r else null;
    var idx_ctx = try SessionIndexContext.open(io, dir, allocator, target_options, agy_ptr);
    defer idx_ctx.deinit(allocator);
    if (!status_only and idx_ctx.cache_dir == null) return error.CacheDirectoryUnavailable;
    const root_buf = try resolveIndexDisplayRoot(allocator, io, dir, target_options, agy_ptr);
    errdefer allocator.free(root_buf.root);
    errdefer if (root_buf.archive_root) |a| allocator.free(a);
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, dir, target_options, false, &admitted);
    defer freePaths(allocator, &paths);
    var out = IndexStats{ .root = root_buf.root, .archive_root = root_buf.archive_root };
    const summary_opts = traceOptions(.sessions, &admitted, target_options);
    try indexAllPaths(
        &out,
        io,
        dir,
        allocator,
        &idx_ctx,
        paths.items,
        target_options,
        summary_opts,
        status_only,
    );
    if (!status_only) {
        try idx_ctx.pruneAndSave(io, dir, allocator, paths.items);
    }
    return out;
}

const IndexSlot = struct {
    stat: ?std.Io.File.Stat = null,
    reused: bool = false,
    failed: bool = false,
    trace: ?trace_core.CanonicalSessionTrace = null,
    err: ?anyerror = null,
};

fn indexAllPaths(
    out: *IndexStats,
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    idx_ctx: *SessionIndexContext,
    paths: []const []const u8,
    options: Options,
    summary_opts: trace_core.TraceParseOptions,
    status_only: bool,
) !void {
    if (!parallel.canParallelize(io, allocator, paths.len)) {
        for (paths) |path| {
            try out.indexFile(
                io,
                dir,
                allocator,
                idx_ctx,
                path,
                options,
                summary_opts,
                status_only,
            );
        }
        return;
    }
    var pos: usize = 0;
    while (pos < paths.len) {
        const batch_len = @min(paths.len - pos, native_parallel_batch_max);
        try indexPathBatch(
            out,
            io,
            dir,
            allocator,
            idx_ctx,
            paths[pos .. pos + batch_len],
            options,
            summary_opts,
            status_only,
        );
        pos += batch_len;
    }
}

fn loadIndexSlotWorker(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    idx_ctx: *const SessionIndexContext,
    path: []const u8,
    options: Options,
    summary_opts: trace_core.TraceParseOptions,
    status_only: bool,
    slot: *IndexSlot,
) void {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            slot.err = err;
            return;
        },
    };
    if (stat.kind != .file) return;
    slot.stat = stat;
    if (opencode_adapter.recognizes(path)) return;
    const fresh = idx_ctx.freshEntry(io, dir, allocator, path, stat, options) catch |err| {
        slot.err = err;
        return;
    };
    if (fresh != null) {
        slot.reused = true;
        return;
    }
    if (status_only) return;
    slot.trace = trace_core.parseSessionSummaryTrace(
        io,
        dir,
        allocator,
        path,
        summary_opts,
    ) catch |e| switch (e) {
        error.Canceled, error.OutOfMemory => {
            slot.err = e;
            return;
        },
        else => {
            slot.failed = true;
            return;
        },
    };
}

fn indexPathBatch(
    out: *IndexStats,
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    idx_ctx: *SessionIndexContext,
    batch: []const []const u8,
    options: Options,
    summary_opts: trace_core.TraceParseOptions,
    status_only: bool,
) !void {
    const work_alloc = parallel.workerAllocator(allocator);
    var slots: [native_parallel_batch_max]IndexSlot = @splat(.{});
    defer for (slots[0..batch.len]) |*slot| {
        if (slot.trace) |*t| t.deinit(work_alloc);
    };
    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        idx_ctx: *const SessionIndexContext,
        batch: []const []const u8,
        options: Options,
        summary_opts: trace_core.TraceParseOptions,
        status_only: bool,
        slots: []IndexSlot,

        fn work(self: @This(), idx: usize) void {
            loadIndexSlotWorker(
                self.io,
                self.dir,
                self.allocator,
                self.idx_ctx,
                self.batch[idx],
                self.options,
                self.summary_opts,
                self.status_only,
                &self.slots[idx],
            );
        }
    };
    parallel.runIndexed(io, allocator, batch.len, Ctx{
        .io = io,
        .dir = dir,
        .allocator = work_alloc,
        .idx_ctx = idx_ctx,
        .batch = batch,
        .options = options,
        .summary_opts = summary_opts,
        .status_only = status_only,
        .slots = slots[0..batch.len],
    }, Ctx.work);
    for (batch, slots[0..batch.len]) |path, *slot| {
        if (slot.err) |err| return err;
        const stat = slot.stat orelse continue;
        out.total_bytes = std.math.add(u64, out.total_bytes, stat.size) catch
            return error.SessionCorpusByteCountOverflow;
        out.newest_mtime_ns = @max(out.newest_mtime_ns, stat.mtime.nanoseconds);
        out.files += 1;
        if (slot.reused) {
            out.reused += 1;
            out.indexed += 1;
            continue;
        }
        if (slot.failed) {
            out.failed_files += 1;
            continue;
        }
        if (slot.trace) |*trace| {
            out.parsed += 1;
            if (try idx_ctx.recordTrace(allocator, path, trace)) out.indexed += 1;
        }
    }
}

const DisplayRoot = struct { root: []u8, archive_root: ?[]u8 = null };

fn resolveOptionalAntigravityRoots(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !?antigravity_native.Roots {
    if (options.root != null or options.antigravity_brains != null) return null;
    const needs_agy = if (options.sources.isMulti())
        options.sources.antigravity
    else
        (options.source orelse .codex) == .antigravity;
    if (!needs_agy) return null;
    return antigravity_native.resolveRootsAlloc(allocator, options.environment, io, dir) catch |err|
        switch (err) {
            error.SessionRootUnavailable,
            error.FileNotFound,
            error.NotDir,
            error.EnvironmentVariableNotFound,
            => {
                if (options.sources.explicit_all) return null;
                if (options.sources.isMulti()) return error.SessionRootUnavailable;
                return err;
            },
            else => return err,
        };
}

fn resolveIndexDisplayRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    agy_roots: ?*const antigravity_native.Roots,
) !DisplayRoot {
    if (options.sources.isMulti() and options.root == null) {
        return .{ .root = try allocator.dupe(u8, "multi-source") };
    }
    const source = options.source orelse .codex;
    if (source == .antigravity and options.root == null) {
        if (agy_roots) |roots| {
            return .{ .root = try allocator.dupe(u8, roots.display_root) };
        }
        var roots = try antigravity_native.resolveRootsAlloc(
            allocator,
            options.environment,
            io,
            dir,
        );
        defer roots.deinit(allocator);
        return .{ .root = try allocator.dupe(u8, roots.display_root) };
    }
    const root = try resolveSourceRootAlloc(allocator, options, source, io, dir);
    errdefer allocator.free(root);
    const archive = if (options.root == null and source == .codex)
        try archiveRootAlloc(allocator, root)
    else
        null;
    return .{ .root = root, .archive_root = archive };
}

const CurrentSession = struct {
    path: ?[]const u8 = null,
    id: ?[]const u8 = null,
    family: ?Source = null,

    fn fromEnvironment(options: Options) !CurrentSession {
        var found: ?CurrentSession = null;
        for (all_sources) |family| {
            if (options.source != null and family != options.source.?) continue;
            if (options.sources.hasAny() and !options.sources.contains(family)) continue;
            const candidate = CurrentSession{
                .family = family,
                .id = currentSessionId(options.environment, family),
                .path = if (family == .pi)
                    environmentValue(options.environment, "PI_SESSION_FILE")
                else
                    null,
            };
            if (!candidate.present()) continue;
            if (found != null) return error.AmbiguousCurrentSessionSource;
            found = candidate;
        }
        return found orelse error.CurrentSessionUnavailable;
    }

    fn present(self: CurrentSession) bool {
        return self.path != null or self.id != null;
    }
};

pub fn resolveSourceRootAlloc(
    allocator: std.mem.Allocator,
    options: Options,
    source: Source,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    if (options.root != null) {
        return resolveRootAlloc(allocator, options.environment, options.root, io, dir);
    }
    return switch (source) {
        .codex => resolveRootAlloc(allocator, options.environment, null, io, dir),
        .pi => resolvePiRootAlloc(allocator, options.environment, io, dir),
        .claude_code => resolveClaudeRootAlloc(allocator, options.environment, io, dir),
        .antigravity => resolveAntigravityDisplayRootAlloc(allocator, options.environment, io, dir),
    };
}

pub fn validateAntigravityDefaultRootUtf8(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) !void {
    return antigravity_native.validateDefaultRootsUtf8(allocator, environment, io, dir);
}

fn resolveAntigravityDisplayRootAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    const roots = try antigravity_native.resolveRootsAlloc(allocator, environment, io, dir);
    const display = roots.display_root;
    for (roots.brain_roots) |p| allocator.free(p);
    allocator.free(roots.brain_roots);
    return display;
}

fn resolveClaudeRootAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    if (environmentValue(environment, "CLAUDE_CONFIG_DIR")) |config| {
        const base = try absolutePathAlloc(allocator, environment, config, io, dir);
        defer allocator.free(base);
        return std.fs.path.join(allocator, &.{ base, "projects" });
    }
    const home = environmentValue(environment, "HOME") orelse
        return error.EnvironmentVariableNotFound;
    const base = try absolutePathAlloc(allocator, environment, home, io, dir);
    defer allocator.free(base);
    return std.fs.path.join(allocator, &.{ base, ".claude", "projects" });
}

const RootFacts = struct {
    source: Source,
    live_codex_root: bool,
    live_claude_root: bool,
    claude_candidates: bool,
    live_antigravity_root: bool,
    antigravity_candidates: bool,
};

fn collectAntigravityDefaultPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain_roots: []const []const u8,
    require_existing: bool,
) !std.ArrayList([]u8) {
    if (require_existing and brain_roots.len == 0) return error.SessionRootUnavailable;
    var paths: std.ArrayList([]u8) = .empty;
    errdefer freePaths(allocator, &paths);
    var visited: usize = 0;
    for (brain_roots) |brain| {
        try antigravity_native.collectPrunedJsonlPathsInto(
            allocator,
            io,
            dir,
            brain,
            require_existing,
            .antigravity,
            session_candidate_max,
            session_entry_visit_max,
            &visited,
            &paths,
        );
    }
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    try antigravity_native.dedupTranscriptVariants(allocator, &paths);
    return paths;
}

pub fn physicalAdmission(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    direct_target: bool,
) !trace_core.Admission {
    var admission = try trace_core.Admission.initAlloc(allocator, paths);
    if (direct_target and paths.len == 1 and antigravityBrainBase(paths[0]) != null) {
        admission.antigravity_ancestry = .discovered;
    }
    return admission;
}

pub fn applyAdmissionExclusions(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    admission: *trace_core.Admission,
    options: Options,
) !void {
    if (!options.exclude_current) return;
    const agy_id = currentSessionId(options.environment, .antigravity);
    const owned_pi = if (options.excluded_pi_path == null)
        try excludedPiPathAlloc(allocator, options, io, dir)
    else
        null;
    defer if (owned_pi) |path| allocator.free(path);
    const excluded_path = options.excluded_pi_path orelse owned_pi;
    try admission.setCurrentExclusionAlloc(allocator, io, dir, agy_id, excluded_path);
}

fn resolveAntigravityId(
    allocator: std.mem.Allocator,
    brains: []const []const u8,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    wanted: *const [36]u8,
    admitted: ?*trace_core.Admission,
) !std.ArrayList([]u8) {
    var candidates = try antigravity_native.probeDirectCandidatesAlloc(
        allocator,
        io,
        dir,
        brains,
        wanted,
    );
    defer freePaths(allocator, &candidates);
    const excluded = try excludeCurrentPath(allocator, io, dir, &candidates, options);
    const hit = try verifiedAntigravityPath(allocator, io, dir, candidates.items, wanted, options);
    if (hit == null and excluded) return .empty;
    return singleAntigravityTarget(
        allocator,
        hit orelse return error.SessionNotFound,
        wanted.*,
        admitted,
    );
}

fn namesConversation(path: []const u8, wanted: []const u8) bool {
    const identity = trace_core.antigravity_parser.PathIdentity.read(path);
    return std.mem.eql(u8, identity.conversation_id orelse return false, wanted);
}

fn verifiedAntigravityPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    candidates: []const []const u8,
    wanted: []const u8,
    options: Options,
) !?[]const u8 {
    var matched: ?[]const u8 = null;
    for (candidates) |path| {
        if (!namesConversation(path, wanted)) continue;
        const verdict = try summaryPathVerdict(io, dir, allocator, path, wanted, options, true);
        switch (verdict) {
            .drop => continue,
            .failed => |err| return err,
            .keep => {
                if (matched != null) return error.AmbiguousSessionTarget;
                matched = path;
            },
        }
    }
    return matched;
}

fn singleAntigravityTarget(
    allocator: std.mem.Allocator,
    direct: []const u8,
    wanted: [36]u8,
    admitted: ?*trace_core.Admission,
) !std.ArrayList([]u8) {
    var single: std.ArrayList([]u8) = .empty;
    errdefer freePaths(allocator, &single);
    try single.ensureUnusedCapacity(allocator, 1);
    single.appendAssumeCapacity(try allocator.dupe(u8, direct));
    if (admitted) |set| {
        set.* = try physicalAdmission(allocator, single.items, true);
        set.required_id = .{ .antigravity = wanted };
    }
    return single;
}

pub fn resolveTargetPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    require_single: bool,
) !std.ArrayList([]u8) {
    return resolveTargets(allocator, io, dir, options, require_single, null);
}

pub fn resolveAdmittedTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    require_single: bool,
    admitted: *trace_core.Admission,
) !std.ArrayList([]u8) {
    return resolveTargets(allocator, io, dir, options, require_single, admitted);
}

fn buildRootFacts(source: Source, options: Options, live_codex_root: bool) RootFacts {
    return .{
        .source = source,
        .live_codex_root = live_codex_root,
        .live_claude_root = source == .claude_code and options.root == null,
        .claude_candidates = source == .claude_code or (options.root != null and !live_codex_root),
        .live_antigravity_root = source == .antigravity and options.root == null,
        .antigravity_candidates = source == .antigravity or
            (options.root != null and !live_codex_root),
    };
}

fn resolveExplicitPathTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    path: []const u8,
    admitted: ?*trace_core.Admission,
) !std.ArrayList([]u8) {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer paths.deinit(allocator);
    const abs = try explicitPathAlloc(allocator, options.environment, path, io, dir);
    errdefer allocator.free(abs);
    if (try options.excludesPath(io, dir, abs)) {
        allocator.free(abs);
        return .empty;
    }
    antigravity_native.verifyCanonicalSelectedPathIfCanonical(
        allocator,
        io,
        dir,
        abs,
    ) catch |err| return sourceFailure(options, abs, err);
    try paths.append(allocator, abs);
    if (admitted) |set| {
        set.* = try physicalAdmission(allocator, paths.items, true);
    }
    return paths;
}

fn resolveTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    require_single: bool,
    admitted: ?*trace_core.Admission,
) !std.ArrayList([]u8) {
    const current = if (options.current)
        try CurrentSession.fromEnvironment(options)
    else
        CurrentSession{};
    if (options.current and options.sources.isMulti() and !options.sources.explicit_all) {
        try requireCurrentRoots(allocator, io, dir, options);
    }
    var paths = if (options.path orelse current.path) |path|
        try resolveExplicitPathTarget(allocator, io, dir, options, path, admitted)
    else if (!options.current and options.sources.isMulti() and options.root == null)
        try resolveMultiSourceTargets(allocator, io, dir, options, require_single, admitted)
    else blk: {
        var selected = options;
        selected.source = current.family orelse options.source;
        selected.session_id = options.session_id orelse current.id;
        var excluded = false;
        break :blk try resolveSingleSourceTargets(
            allocator,
            io,
            dir,
            selected,
            require_single,
            admitted,
            &excluded,
        );
    };
    errdefer freePaths(allocator, &paths);
    if (admitted) |set| {
        try applyAdmissionExclusions(allocator, io, dir, set, options);
    }
    return paths;
}

fn requireCurrentRoots(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
) !void {
    for (all_sources) |source| {
        if (!options.sources.contains(source)) continue;
        if (source == .antigravity) {
            var owned = try resolveOptionalAntigravityRoots(allocator, io, dir, options);
            defer if (owned) |*roots| roots.deinit(allocator);
            const brains = options.antigravity_brains orelse owned.?.brain_roots;
            if (brains.len == 0) return error.SessionRootUnavailable;
            continue;
        }
        const root = resolveSourceRootAlloc(allocator, options, source, io, dir) catch |err|
            switch (err) {
                error.EnvironmentVariableNotFound => return error.SessionRootUnavailable,
                else => return err,
            };
        defer allocator.free(root);
        const handle = dir.openDir(io, root, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.SessionRootUnavailable,
            else => return err,
        };
        handle.close(io);
    }
}

fn requiresExistingRoot(options: Options) bool {
    return options.root != null or (options.sources.isMulti() and !options.sources.explicit_all);
}

fn excludeCurrentPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: *std.ArrayList([]u8),
    options: Options,
) !bool {
    if (!options.exclude_current or options.excluded_pi_path == null) return false;
    var exclusion = trace_adapter.PathExclusion{ .path = options.excluded_pi_path };
    var kept: usize = 0;
    for (paths.items, 0..) |path, index| {
        if (try exclusion.matches(io, dir, path)) continue;
        if (kept != index) std.mem.swap([]u8, &paths.items[kept], &paths.items[index]);
        kept += 1;
    }
    if (kept == paths.items.len) return false;
    for (paths.items[kept..]) |path| allocator.free(path);
    paths.items.len = kept;
    return true;
}

fn resolveSingleSourceTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    require_single: bool,
    admitted: ?*trace_core.Admission,
    excluded: *bool,
) !std.ArrayList([]u8) {
    const source = options.source orelse .codex;
    const exact_session_id = options.session_id;
    const use_brains = source == .antigravity and options.root == null;
    var owned = if (use_brains and options.antigravity_brains == null)
        try antigravity_native.resolveRootsAlloc(allocator, options.environment, io, dir)
    else
        null;
    defer if (owned) |*roots| roots.deinit(allocator);
    const brains = if (use_brains) options.antigravity_brains orelse owned.?.brain_roots else null;
    if (brains != null and exact_session_id != null) {
        const id = exact_session_id.?;
        if (!trace_core.claude_parser.isUuid(id)) return error.SessionNotFound;
        return resolveAntigravityId(allocator, brains.?, io, dir, options, id[0..36], admitted);
    }
    const root = if (use_brains)
        null
    else
        try resolveSourceRootAlloc(allocator, options, source, io, dir);
    defer if (root) |path| allocator.free(path);
    const live_codex = source == .codex and
        try isLiveNativeSessionRoot(allocator, options, root.?, io, dir);
    const facts = buildRootFacts(source, options, live_codex);
    var paths = if (brains) |list|
        try collectAntigravityDefaultPaths(allocator, io, dir, list, requiresExistingRoot(options))
    else
        try collectTargetJsonlPaths(allocator, io, dir, root.?, options, source, live_codex);
    errdefer freePaths(allocator, &paths);
    const archive = if (options.root == null and source == .codex)
        try archiveRootAlloc(allocator, root.?)
    else
        null;
    defer if (archive) |archive_root| allocator.free(archive_root);
    try finalizeResolvedTargets(
        allocator,
        io,
        dir,
        &paths,
        options,
        facts,
        archive,
        excluded,
        require_single,
        admitted,
    );
    return paths;
}

fn finalizeResolvedTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: *std.ArrayList([]u8),
    options: Options,
    facts: RootFacts,
    archive: ?[]const u8,
    excluded: *bool,
    require_single: bool,
    admitted: ?*trace_core.Admission,
) !void {
    if (archive != null) try appendArchivedPaths(allocator, io, dir, archive.?, paths);
    if (try excludeCurrentPath(allocator, io, dir, paths, options)) excluded.* = true;
    if (facts.claude_candidates) {
        try excludeClaudeWorkflowJournals(allocator, io, dir, paths, options.discovery_reads);
    }
    const exact_session_id = options.session_id;
    if (exact_session_id == null) {
        try retainCanonicalRolloutWindow(allocator, io, dir, paths, options, facts, archive);
    }
    if (admitted) |set| set.* = try trace_core.Admission.initAlloc(allocator, paths.items);
    if (exact_session_id == null) {
        try retainAntigravityRolloutWindow(allocator, io, dir, paths, options, facts);
    }
    if (exact_session_id) |wanted| {
        try retainSessionId(io, dir, allocator, paths, wanted, facts.live_codex_root, options);
        if (paths.items.len != 0) try bindRequiredSessionId(allocator, admitted, wanted);
    }
    if (require_single or exact_session_id != null) {
        if (paths.items.len == 0 and excluded.* and !require_single) return;
        if (paths.items.len == 0) return error.SessionNotFound;
        if (paths.items.len != 1) return error.AmbiguousSessionTarget;
    }
}

fn appendArchivedPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    archive: []const u8,
    paths: *std.ArrayList([]u8),
) !void {
    var archived = try collectJsonlPaths(allocator, io, dir, archive, false);
    defer freePaths(allocator, &archived);
    if (archived.items.len > session_candidate_max -| paths.items.len) {
        return error.SessionCandidateBoundExceeded;
    }
    try paths.appendSlice(allocator, archived.items);
    archived.items.len = 0;
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
}

const WindowSlot = struct {
    keep: bool = false,
    reads: DiscoveryReads = .{},
    err: ?anyerror = null,
};

fn initWorkerDiscoveryReads(src_opt: ?*const DiscoveryReads) DiscoveryReads {
    const src = src_opt orelse return .{};
    return .{
        .excluded_pi_path = src.excluded_pi_path,
        .summary_cache = src.summary_cache,
    };
}

fn mergeDiscoveryReads(dst_opt: ?*DiscoveryReads, src: DiscoveryReads) !void {
    const dst = dst_opt orelse return;
    try dst.chargeBytes(src.bytes);
    dst.opened = std.math.add(usize, dst.opened, src.opened) catch
        return error.ObservationMetricOverflow;
    dst.ancestor_opened = std.math.add(usize, dst.ancestor_opened, src.ancestor_opened) catch
        return error.ObservationMetricOverflow;
    dst.workflow_journals_excluded = std.math.add(
        usize,
        dst.workflow_journals_excluded,
        src.workflow_journals_excluded,
    ) catch return error.ObservationMetricOverflow;
}

fn compactRetainedPaths(
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
    slots: []const WindowSlot,
    reads_dst: ?*DiscoveryReads,
) !void {
    for (slots) |slot| {
        try mergeDiscoveryReads(reads_dst, slot.reads);
        if (slot.err) |err| return err;
    }
    var write_index: usize = 0;
    for (paths.items, slots) |path, slot| {
        if (slot.keep) {
            paths.items[write_index] = path;
            write_index += 1;
        } else {
            allocator.free(path);
        }
    }
    paths.items.len = write_index;
}

fn retainCanonicalRolloutWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: *std.ArrayList([]u8),
    options: Options,
    facts: RootFacts,
    archive: ?[]const u8,
) !void {
    if (options.since_ms == null and options.until_ms == null) return;
    const slots = try allocator.alloc(WindowSlot, paths.items.len);
    defer allocator.free(slots);
    @memset(slots, .{});
    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        paths: []const []const u8,
        options: Options,
        facts: RootFacts,
        archive: ?[]const u8,
        slots: []WindowSlot,

        fn work(self: @This(), idx: usize) void {
            const path = self.paths[idx];
            var local_opts = self.options;
            if (self.options.discovery_reads) |src_reads| {
                self.slots[idx].reads = initWorkerDiscoveryReads(src_reads);
                local_opts.discovery_reads = &self.slots[idx].reads;
            } else {
                local_opts.discovery_reads = null;
            }
            const modified_ms: ?i64 = if (self.facts.live_codex_root and
                local_opts.since_ms != null)
                modifiedMillis(self.io, self.dir, path) catch |e| {
                    self.slots[idx].err = e;
                    return;
                }
            else
                null;
            const archived = self.archive != null and
                std.mem.eql(u8, std.fs.path.dirname(path) orelse "", self.archive.?);
            const ok = canonicalRolloutPathPassesWindow(path, local_opts, modified_ms, archived) and
                (claudePathPassesWindow(
                    self.allocator,
                    self.io,
                    self.dir,
                    path,
                    local_opts,
                    self.facts,
                ) catch |e| {
                    self.slots[idx].err = e;
                    return;
                });
            self.slots[idx].keep = ok;
        }
    };
    parallel.runIndexed(io, allocator, paths.items.len, Ctx{
        .io = io,
        .dir = dir,
        .allocator = parallel.workerAllocator(allocator),
        .paths = paths.items,
        .options = options,
        .facts = facts,
        .archive = archive,
        .slots = slots,
    }, Ctx.work);
    try compactRetainedPaths(allocator, paths, slots, options.discovery_reads);
}

fn retainAntigravityRolloutWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: *std.ArrayList([]u8),
    options: Options,
    facts: RootFacts,
) !void {
    if (options.since_ms == null and options.until_ms == null) return;
    if (!facts.antigravity_candidates or options.row_time_filter) return;
    const slots = try allocator.alloc(WindowSlot, paths.items.len);
    defer allocator.free(slots);
    @memset(slots, .{});
    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        paths: []const []const u8,
        options: Options,
        facts: RootFacts,
        slots: []WindowSlot,

        fn work(self: @This(), idx: usize) void {
            var local_opts = self.options;
            if (self.options.discovery_reads) |src_reads| {
                self.slots[idx].reads = initWorkerDiscoveryReads(src_reads);
                local_opts.discovery_reads = &self.slots[idx].reads;
            } else {
                local_opts.discovery_reads = null;
            }
            self.slots[idx].keep = antigravityPathPassesWindow(
                self.allocator,
                self.io,
                self.dir,
                self.paths[idx],
                local_opts,
                self.facts,
            ) catch |e| {
                self.slots[idx].err = e;
                return;
            };
        }
    };
    parallel.runIndexed(io, allocator, paths.items.len, Ctx{
        .io = io,
        .dir = dir,
        .allocator = parallel.workerAllocator(allocator),
        .paths = paths.items,
        .options = options,
        .facts = facts,
        .slots = slots,
    }, Ctx.work);
    try compactRetainedPaths(allocator, paths, slots, options.discovery_reads);
}

const claude_window_margin_ms: i64 = 2 * std.time.ms_per_day;

fn optionalFileStat(io: std.Io, dir: std.Io.Dir, path: []const u8) !?std.Io.File.Stat {
    return dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => null,
    };
}

fn cachedWindowStart(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    options: Options,
    stat: ?std.Io.File.Stat,
    source: trace_core.TraceSource,
) !?[]const u8 {
    const index = options.session_index orelse return null;
    const current = stat orelse return null;
    const fresh = try index.freshEntry(io, dir, allocator, path, current, options);
    const entry = fresh orelse return null;
    if (entry.source != source) return null;
    return entry.start_time;
}

fn claudePathPassesWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    options: Options,
    facts: RootFacts,
) !bool {
    if (!facts.claude_candidates or !isClaudeLayoutPath(path)) return true;
    if (isCanonicalRolloutBasename(std.fs.path.basename(path))) return true;
    if (opencode_adapter.recognizes(path)) return true;
    if (trace_core.antigravity_parser.PathIdentity.read(path).canonical_layout) return true;
    const stat_opt = if (facts.live_claude_root or options.session_index != null)
        try optionalFileStat(io, dir, path)
    else
        null;
    const since_rejects = facts.live_claude_root and
        modifiedBeforeStat(stat_opt, options.since_ms);
    const upper: ?i64 = if (options.until_ms) |until|
        std.math.add(i64, until, claude_window_margin_ms) catch null
    else
        null;
    if (!since_rejects and upper == null) return true;
    const cached = try cachedWindowStart(allocator, io, dir, path, options, stat_opt, .claude);
    var identity = if (cached == null)
        try discoverClaudeIdentity(allocator, io, dir, path, options.discovery_reads)
    else
        null;
    defer if (identity) |*value| value.deinit(allocator);
    const start = cached orelse (identity orelse return true).start_time orelse return true;
    if (since_rejects) return false;
    const limit = upper orelse return true;
    const start_ms = seq_time.parseIsoTimestampMillis(start) orelse return true;
    return start_ms <= limit;
}

fn antigravityPathPassesWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    options: Options,
    facts: RootFacts,
) !bool {
    if (!facts.antigravity_candidates or options.row_time_filter) return true;
    if (!trace_core.antigravity_parser.PathIdentity.read(path).canonical_layout) return true;
    const stat_opt = if (facts.live_antigravity_root or options.session_index != null)
        try optionalFileStat(io, dir, path)
    else
        null;
    const since_rejects = facts.live_antigravity_root and
        modifiedBeforeStat(stat_opt, options.since_ms);
    const upper: ?i64 = if (options.until_ms) |until|
        std.math.add(i64, until, claude_window_margin_ms) catch null
    else
        null;
    if (!since_rejects and upper == null) return true;
    const cached = try cachedWindowStart(allocator, io, dir, path, options, stat_opt, .antigravity);
    var identity = if (cached == null)
        try antigravity_native.discoverAntigravityIdentityCached(
            allocator,
            io,
            dir,
            path,
            options.discovery_reads,
            options.antigravity_summary_cache,
        )
    else
        null;
    defer if (identity) |*value| value.deinit(allocator);
    const start = cached orelse (identity orelse return true).start_time orelse return true;
    const start_ms = seq_time.parseIsoTimestampMillis(start) orelse return true;
    if (since_rejects and start_ms < options.since_ms.?) return false;
    const limit = upper orelse return true;
    return start_ms <= limit;
}

fn modifiedBeforeStat(stat_opt: ?std.Io.File.Stat, since_ms: ?i64) bool {
    const since = since_ms orelse return false;
    const st = stat_opt orelse return false;
    const lower = std.math.sub(i64, since, claude_window_margin_ms) catch return false;
    const modified = std.math.cast(
        i64,
        @divFloor(st.mtime.nanoseconds, std.time.ns_per_ms),
    ) orelse return false;
    return modified < lower;
}

test "window pruning keeps files with modification times outside i64 milliseconds" {
    var stat = try std.Io.Dir.cwd().statFile(std.testing.io, ".", .{});
    const scale: i96 = std.time.ns_per_ms;
    const low: i96 = std.math.minInt(i64);
    const high: i96 = std.math.maxInt(i64);
    stat.mtime.nanoseconds = low * scale;
    try std.testing.expect(modifiedBeforeStat(stat, 0));
    stat.mtime.nanoseconds -= 1;
    try std.testing.expect(!modifiedBeforeStat(stat, 0));
    stat.mtime.nanoseconds = (high + 1) * scale;
    try std.testing.expect(!modifiedBeforeStat(stat, 0));
}

pub fn isClaudeLayoutPath(path: []const u8) bool {
    return trace_core.claude_parser.PathIdentity.read(path).layoutNamed();
}

/// Claude Code opens each workflow journal with a short `launched` record. The probe
/// reads at most this many bytes, newline included; a first line that does not fit is
/// not recognized, so that file stays in the corpus and classifies as before.
pub const workflow_journal_probe_bytes_max: usize = 4 * 1024;

/// Removes Claude Code workflow journals from a resolved Claude corpus and counts them.
/// Every other path keeps its order and its existing classification.
fn excludeClaudeWorkflowJournals(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: *std.ArrayList([]u8),
    reads: ?*DiscoveryReads,
) !void {
    // Swaps keep every owned path in the list until truncation, so a failed probe
    // leaves the caller's cleanup exact.
    var kept: usize = 0;
    for (paths.items, 0..) |path, index| {
        if (try isClaudeWorkflowJournal(allocator, io, dir, path, reads)) continue;
        std.mem.swap([]u8, &paths.items[kept], &paths.items[index]);
        kept += 1;
    }
    const excluded = paths.items.len - kept;
    for (paths.items[kept..]) |path| allocator.free(path);
    paths.items.len = kept;
    const sink = reads orelse return;
    sink.workflow_journals_excluded = std.math.add(
        usize,
        sink.workflow_journals_excluded,
        excluded,
    ) catch return error.ObservationMetricOverflow;
}

/// A workflow journal matches the journal layout and its first line is a journal record.
fn isClaudeWorkflowJournal(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    reads: ?*DiscoveryReads,
) !bool {
    if (!trace_core.claude_parser.isWorkflowJournalPath(path)) return false;
    var buffer: [workflow_journal_probe_bytes_max]u8 = undefined;
    const line = (try readWorkflowJournalFirstLine(io, dir, path, &buffer, reads)) orelse
        return false;
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{});
    var document = parsed catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer document.deinit();
    const root = switch (document.value) {
        .object => |object| object,
        else => return false,
    };
    return trace_core.claude_parser.isWorkflowJournalRecord(root);
}

/// Returns null when the file cannot be opened or read, or its first line exceeds the
/// buffer. Such a file stays in the corpus, where its body read reports any failure.
/// Cancellation ends discovery.
fn readWorkflowJournalFirstLine(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    buffer: []u8,
    reads: ?*DiscoveryReads,
) !?[]const u8 {
    const opened = trace_core.antigravity_discovery.openTranscriptFile(io, dir, path);
    const file = opened catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer file.close(io);
    var reader = file.reader(io, buffer);
    const taken = reader.interface.takeDelimiter('\n');
    std.debug.assert(reader.pos <= buffer.len);
    if (reads) |sink| try sink.charge(@intCast(reader.pos));
    return taken catch |err| switch (err) {
        error.StreamTooLong => null,
        error.ReadFailed => {
            const read_error = reader.err orelse return null;
            if (read_error == error.Canceled) return error.Canceled;
            return null;
        },
    };
}

fn discoverClaudeIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    reads: ?*DiscoveryReads,
) !?trace_adapter.SessionIdentity {
    return probeClaudeIdentity(allocator, io, dir, path, reads) catch |err| switch (err) {
        error.OutOfMemory, error.ObservationMetricOverflow => return err,
        else => return null,
    };
}

fn probeClaudeIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    reads: ?*DiscoveryReads,
) !?trace_adapter.SessionIdentity {
    if (!isClaudeLayoutPath(path)) return null;
    var failure_bytes: ?usize = null;
    const options = trace_adapter.Options{ .discovery_failure_bytes = &failure_bytes };
    const discovered =
        trace_adapter.discoverSessionIdentity(io, dir, allocator, path, options, null);
    var identity = discovered catch |err| {
        if (failure_bytes) |bytes| if (reads) |sink| try sink.charge(bytes);
        return err;
    };
    errdefer identity.deinit(allocator);
    if (reads) |sink| try sink.charge(identity.bytes_read);
    if (identity.source == .claude) return identity;
    identity.deinit(allocator);
    return null;
}

fn modifiedMillis(io: std.Io, dir: std.Io.Dir, path: []const u8) !?i64 {
    const stat = try optionalFileStat(io, dir, path) orelse return null;
    if (stat.kind != .file) return null;
    return std.math.cast(
        i64,
        @divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms),
    );
}

fn canonicalRolloutPathPassesWindow(
    path: []const u8,
    options: Options,
    modified_ms: ?i64,
    archived: bool,
) bool {
    const basename = std.fs.path.basename(path);
    const prefix = "rollout-";
    if (!std.mem.startsWith(u8, basename, prefix) or
        basename.len < prefix.len + 11 or
        basename[prefix.len + 10] != 'T')
    {
        return true;
    }
    const filename_date = seq_time.parseDayLiteral(
        basename[prefix.len .. prefix.len + 10],
    ) orelse return true;
    if (!archived) {
        const canonical_parent_date = canonicalPartitionDate(path) orelse return true;
        if (compareDates(filename_date, canonical_parent_date) != .eq) return true;
    }

    // A canonical partition is a session-start index. On the live native
    // source, filesystem modification time is the append frontier: a resumed
    // session updates it even when its start partition is arbitrarily old.
    // Imported roots do not carry that source guarantee and remain
    // conservative by passing no modification frontier.
    const margin_ms: i64 = 2 * std.time.ms_per_day;
    if (options.since_ms) |since| {
        const lower_ms = std.math.sub(i64, since, margin_ms) catch
            return true;
        const lower = seq_time.dateFromUtcTimestampMillis(lower_ms);
        if (compareDates(filename_date, lower) == .lt) {
            const modified = modified_ms orelse return true;
            if (modified < lower_ms) return false;
        }
    }
    if (options.until_ms) |until| {
        const upper_ms = std.math.add(i64, until, margin_ms) catch
            return true;
        const upper = seq_time.dateFromUtcTimestampMillis(upper_ms);
        if (compareDates(filename_date, upper) == .gt) return false;
    }
    return true;
}

fn canonicalPartitionDate(path: []const u8) ?seq_time.Date {
    const day_dir = std.fs.path.dirname(path) orelse return null;
    const month_dir = std.fs.path.dirname(day_dir) orelse return null;
    const year_dir = std.fs.path.dirname(month_dir) orelse return null;
    return parsePartitionDate(
        std.fs.path.basename(year_dir),
        std.fs.path.basename(month_dir),
        std.fs.path.basename(day_dir),
    );
}

fn parsePartitionDate(
    year: []const u8,
    month: []const u8,
    day: []const u8,
) ?seq_time.Date {
    if (year.len != 4 or month.len != 2 or day.len != 2) return null;
    var text: [10]u8 = undefined;
    @memcpy(text[0..4], year);
    text[4] = '-';
    @memcpy(text[5..7], month);
    text[7] = '-';
    @memcpy(text[8..10], day);
    return seq_time.parseDayLiteral(&text);
}

fn compareDates(left: seq_time.Date, right: seq_time.Date) std.math.Order {
    if (left.year != right.year) return std.math.order(left.year, right.year);
    if (left.month != right.month) {
        return std.math.order(left.month, right.month);
    }
    return std.math.order(left.day, right.day);
}

/// Accepts `<root>`, `<root>/agent-<id>` and `<root>/workflows/<run>/agent-<id>`; the
/// identity probe of each candidate confirms the whole ID.
fn claudeTranscriptStem(wanted: []const u8) ?[]const u8 {
    const isUuid = trace_core.claude_parser.isUuid;
    if (isUuid(wanted)) return wanted;
    const root_len = 36;
    if (wanted.len <= root_len or wanted[root_len] != '/') return null;
    if (!isUuid(wanted[0..root_len])) return null;
    const separator = std.mem.lastIndexOf(u8, wanted, "/agent-") orelse return null;
    if (wanted.len == separator + "/agent-".len) return null;
    return wanted[separator + 1 ..];
}

fn basenameStemEquals(path: []const u8, stem: []const u8) bool {
    const identity = trace_core.claude_parser.PathIdentity.read(path);
    return identity.transcript and std.mem.eql(u8, identity.stem, stem);
}

const NamedProbe = enum { match, other_claude, not_claude };

fn retainNamedClaudeSession(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
    wanted: []const u8,
    reads: ?*DiscoveryReads,
    probes: []?NamedProbe,
) !bool {
    const stem = claudeTranscriptStem(wanted) orelse return false;
    var confirmed: ?usize = null;
    var ambiguous = false;
    for (paths.items, 0..) |path, index| {
        if (!basenameStemEquals(path, stem)) continue;
        const probe = try claudeIdentityProbe(allocator, io, dir, path, wanted, reads);
        probes[index] = probe;
        if (probe != .match) continue;
        if (confirmed != null) ambiguous = true;
        confirmed = index;
    }
    if (ambiguous) return false;
    const keep = confirmed orelse return false;
    for (paths.items, 0..) |path, index| {
        if (index != keep) allocator.free(path);
    }
    paths.items[0] = paths.items[keep];
    paths.items.len = 1;
    return true;
}

fn claudeIdentityProbe(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    wanted: []const u8,
    reads: ?*DiscoveryReads,
) !NamedProbe {
    const discovered = try discoverClaudeIdentity(allocator, io, dir, path, reads);
    var identity = discovered orelse return .not_claude;
    defer identity.deinit(allocator);
    const actual = identity.session_id orelse return .other_claude;
    return if (std.mem.eql(u8, actual, wanted)) .match else .other_claude;
}

fn retainSessionId(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
    wanted: []const u8,
    live_native_root: bool,
    options: Options,
) !void {
    const reads = options.discovery_reads;
    const probes = try allocator.alloc(?NamedProbe, paths.items.len);
    defer allocator.free(probes);
    @memset(probes, null);
    if (options.root == null and
        try retainNamedClaudeSession(io, dir, allocator, paths, wanted, reads, probes)) return;
    const verdicts = try allocator.alloc(PathVerdict, paths.items.len);
    defer allocator.free(verdicts);
    for (paths.items, probes, verdicts) |path, probe, *verdict| {
        verdict.* = try sessionPathVerdict(
            io,
            dir,
            allocator,
            path,
            wanted,
            live_native_root,
            options,
            probe,
        );
    }
    var write_index: usize = 0;
    var failure: ?anyerror = null;
    for (paths.items, verdicts) |path, verdict| {
        switch (verdict) {
            .keep => {
                paths.items[write_index] = path;
                write_index += 1;
            },
            .drop => allocator.free(path),
            .failed => |err| {
                if (failure == null) failure = err;
                allocator.free(path);
            },
        }
    }
    paths.items.len = write_index;
    if (failure) |err| return err;
}

const PathVerdict = union(enum) { keep, drop, failed: anyerror };

fn sessionPathVerdict(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    wanted: []const u8,
    live_native_root: bool,
    options: Options,
    probe: ?NamedProbe,
) !PathVerdict {
    if (opencode_adapter.recognizes(path)) {
        var session_id_buffer: [64]u8 = undefined;
        const session_id = opencode_adapter.sessionId(&session_id_buffer, path) catch |err|
            return .{ .failed = sourceFailure(options, path, err) };
        return if (std.mem.eql(u8, session_id, wanted)) .keep else .drop;
    }
    if (live_native_root and options.root == null and
        isCanonicalRolloutBasename(std.fs.path.basename(path)) and
        !rolloutBasenameMatchesSessionId(path, wanted)) return .drop;
    const reads = options.discovery_reads;
    const known = probe orelse try claudeIdentityProbe(allocator, io, dir, path, wanted, reads);
    return switch (known) {
        .match => .keep,
        .other_claude => .drop,
        .not_claude => summaryPathVerdict(io, dir, allocator, path, wanted, options, false),
    };
}

fn summaryPathVerdict(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    wanted: []const u8,
    options: Options,
    antigravity_only: bool,
) !PathVerdict {
    var admission: ?trace_core.Admission = null;
    defer if (admission) |*set| set.deinit(allocator);
    if (options.exclude_current) {
        var set = try physicalAdmission(allocator, &.{path}, true);
        errdefer set.deinit(allocator);
        try applyAdmissionExclusions(allocator, io, dir, &set, options);
        admission = set;
    }
    const admission_ptr = if (admission) |*set| set else null;
    const summary_options = traceOptions(.sessions, admission_ptr, options);
    const parsed = trace_core.parseSessionSummaryTrace(io, dir, allocator, path, summary_options);
    var trace = parsed catch |err|
        return .{ .failed = sourceFailure(options, path, err) };
    defer trace.deinit(allocator);
    return if (trace.matchesSessionId(wanted, antigravity_only)) .keep else .drop;
}

fn isCanonicalRolloutBasename(basename: []const u8) bool {
    return std.mem.startsWith(u8, basename, "rollout-") and
        isSessionSourcePath(basename);
}

fn isSessionSourcePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".jsonl") or
        std.mem.endsWith(u8, path, ".jsonl.zst");
}

fn rolloutBasenameMatchesSessionId(
    path: []const u8,
    wanted: []const u8,
) bool {
    const basename = std.fs.path.basename(path);
    const extension = if (std.mem.endsWith(u8, basename, ".zst")) ".jsonl.zst" else ".jsonl";
    if (!isCanonicalRolloutBasename(basename) or
        basename.len < wanted.len + extension.len + 1)
    {
        return false;
    }
    const id_start = basename.len - extension.len - wanted.len;
    return id_start != 0 and basename[id_start - 1] == '-' and
        std.mem.eql(
            u8,
            basename[id_start .. basename.len - extension.len],
            wanted,
        );
}

fn collectJsonlPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    require_existing: bool,
) !std.ArrayList([]u8) {
    return antigravity_native.collectPrunedJsonlPaths(
        allocator,
        io,
        dir,
        root,
        require_existing,
        .none,
        session_candidate_max,
        session_entry_visit_max,
    );
}

fn resolvePruneMode(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    source: Source,
    options: Options,
    live_codex: bool,
) !antigravity_native.PruneMode {
    if (options.root == null) return if (source == .antigravity) .antigravity else .none;
    if (live_codex or (options.source != null and source != .antigravity)) return .none;
    const raw = environmentValue(options.environment, "ANTIGRAVITY_APP_DATA_DIR") orelse
        return .auto;
    if (raw.len == 0) return .auto;
    const app = absolutePathAlloc(allocator, options.environment, raw, io, dir) catch |err|
        switch (err) {
            error.EnvironmentVariableNotFound => return .auto,
            else => return err,
        };
    defer allocator.free(app);
    return antigravity_native.configuredMode(allocator, io, dir, app);
}

fn collectTargetJsonlPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    options: Options,
    source: Source,
    live_codex: bool,
) !std.ArrayList([]u8) {
    const mode = try resolvePruneMode(allocator, io, dir, source, options, live_codex);
    defer mode.deinit(allocator);
    return antigravity_native.collectPrunedJsonlPaths(
        allocator,
        io,
        dir,
        root,
        requiresExistingRoot(options),
        mode,
        session_candidate_max,
        session_entry_visit_max,
    );
}

fn lessThanPath(_: void, left: []u8, right: []u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

pub fn freePaths(
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
) void {
    for (paths.items) |path| allocator.free(path);
    paths.deinit(allocator);
}

pub fn resolveRootAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    root: ?[]const u8,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    if (root) |explicit| {
        return absolutePathAlloc(allocator, environment, explicit, io, dir);
    }
    if (environmentValue(environment, "CODEX_HOME")) |codex_home| {
        const base = try absolutePathAlloc(allocator, environment, codex_home, io, dir);
        defer allocator.free(base);
        return std.fs.path.join(allocator, &.{ base, "sessions" });
    }
    const home = environmentValue(environment, "HOME") orelse
        return error.EnvironmentVariableNotFound;
    const base = try absolutePathAlloc(allocator, environment, home, io, dir);
    defer allocator.free(base);
    return std.fs.path.join(allocator, &.{ base, ".codex", "sessions" });
}

pub fn archiveRootAlloc(allocator: std.mem.Allocator, session_root: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{
        std.fs.path.dirname(session_root) orelse return error.InvalidSessionRoot,
        "archived_sessions",
    });
}

fn resolvePiRootAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    if (environmentValue(environment, "PI_CODING_AGENT_SESSION_DIR")) |root| {
        return absolutePathAlloc(allocator, environment, root, io, dir);
    }
    if (environmentValue(environment, "PI_CODING_AGENT_DIR")) |agent_dir| {
        const base = try absolutePathAlloc(allocator, environment, agent_dir, io, dir);
        defer allocator.free(base);
        return std.fs.path.join(allocator, &.{ base, "sessions" });
    }
    const home = environmentValue(environment, "HOME") orelse
        return error.EnvironmentVariableNotFound;
    const base = try absolutePathAlloc(allocator, environment, home, io, dir);
    defer allocator.free(base);
    return std.fs.path.join(allocator, &.{ base, ".pi", "agent", "sessions" });
}

fn isLiveNativeSessionRoot(
    allocator: std.mem.Allocator,
    options: Options,
    root: []const u8,
    io: std.Io,
    dir: std.Io.Dir,
) !bool {
    if (options.root == null) return true;
    const native_root = resolveRootAlloc(
        allocator,
        options.environment,
        null,
        io,
        dir,
    ) catch return false;
    defer allocator.free(native_root);
    return std.mem.eql(u8, root, native_root);
}

pub fn absolutePathAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    path: []const u8,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    return expandPathAlloc(allocator, environment, path, io, dir, .resolve);
}

fn expandPathAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    path: []const u8,
    io: std.Io,
    dir: std.Io.Dir,
    comptime mode: enum { join, resolve },
) ![]u8 {
    const combine = if (mode == .join) std.fs.path.join else std.fs.path.resolve;
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = environmentValue(environment, "HOME") orelse
            return error.EnvironmentVariableNotFound;
        return combine(allocator, &.{ home, path[2..] });
    }
    if (std.fs.path.isAbsolute(path)) return combine(allocator, &.{path});
    const cwd = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd);
    return combine(allocator, &.{ cwd, path });
}

pub fn sessionPasses(
    session: trace_core.SessionRecord,
    options: Options,
) bool {
    const timestamp = session.start_time orelse session.end_time;
    if (options.since_ms) |since| {
        const actual = seq_time.parseIsoTimestampMillis(
            timestamp orelse return false,
        ) orelse return false;
        if (actual < since) return false;
    }
    if (options.until_ms) |until| {
        const actual = seq_time.parseIsoTimestampMillis(
            timestamp orelse return false,
        ) orelse return false;
        if (actual > until) return false;
    }
    return sessionMetadataPasses(session, options);
}

pub fn sessionMetadataPasses(
    session: trace_core.SessionRecord,
    options: Options,
) bool {
    if (options.roots_only) {
        if (session.is_external_worker or
            session.parent_session_id != null or
            session.control_parent_session_id != null)
        {
            return false;
        }
    }
    if (options.exclude_current and matchesCurrentEnvSession(session, options)) {
        return false;
    }
    if (options.repo) |repo| {
        if (!trace_adapter.sessionMatchesRepo(session, repo, options.repo_matcher)) return false;
    }
    if (options.status) |status| {
        const actual = if (session.is_ongoing) "ongoing" else "complete";
        if (!std.mem.eql(u8, actual, status) and
            !(std.mem.eql(u8, status, "completed") and
                std.mem.eql(u8, actual, "complete")))
        {
            return false;
        }
    }
    if (options.contains) |needle| {
        if (!containsIgnoreCase(session.session_id, needle) and
            !containsIgnoreCase(session.thread_name, needle) and
            !containsIgnoreCase(session.first_user_prompt, needle) and
            !containsIgnoreCase(session.last_user_prompt, needle) and
            !containsIgnoreCase(session.cwd, needle) and
            !containsIgnoreCase(session.git_branch, needle) and
            !containsIgnoreCase(session.model, needle) and
            !containsIgnoreCase(session.path, needle))
        {
            return false;
        }
    }
    return true;
}

fn hasParentPathSegment(path: []const u8) bool {
    var start: usize = 0;
    while (start < path.len) {
        while (start < path.len and std.fs.path.isSep(path[start])) : (start += 1) {}
        var end = start;
        while (end < path.len and !std.fs.path.isSep(path[end])) : (end += 1) {}
        if (std.mem.eql(u8, path[start..end], "..")) return true;
        start = end;
    }
    return false;
}

pub fn explicitPathAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    path: []const u8,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    if (hasParentPathSegment(path)) {
        return try canonicalPathAlloc(allocator, environment, path, io, dir);
    }
    return try absolutePathAlloc(allocator, environment, path, io, dir);
}

pub fn canonicalPathAlloc(
    allocator: std.mem.Allocator,
    environment: ?*const std.process.Environ.Map,
    path: []const u8,
    io: std.Io,
    dir: std.Io.Dir,
) ![]u8 {
    const joined = try expandPathAlloc(allocator, environment, path, io, dir, .join);
    defer allocator.free(joined);
    if (!std.unicode.utf8ValidateSlice(joined)) return try allocator.dupe(u8, joined);
    var exclusion = trace_adapter.PathExclusion{ .path = joined };
    if (try exclusion.canonical(io, dir)) |real| return try allocator.dupe(u8, real);
    return try std.fs.path.resolve(allocator, &.{joined});
}

pub fn excludedPiPathAlloc(
    allocator: std.mem.Allocator,
    options: Options,
    io: std.Io,
    dir: std.Io.Dir,
) !?[]u8 {
    if (!options.exclude_current) return null;
    const path = environmentValue(options.environment, "PI_SESSION_FILE") orelse return null;
    return try canonicalPathAlloc(allocator, options.environment, path, io, dir);
}

fn currentSessionId(
    environment: ?*const std.process.Environ.Map,
    source: Source,
) ?[]const u8 {
    return environmentValue(environment, switch (source) {
        .codex => "CODEX_THREAD_ID",
        .claude_code => "CLAUDE_CODE_SESSION_ID",
        .antigravity => "ANTIGRAVITY_CONVERSATION_ID",
        .pi => "PI_SESSION_ID",
    });
}

pub fn currentSessionIds(
    environment: ?*const std.process.Environ.Map,
) [all_sources.len]?[]const u8 {
    var ids: [all_sources.len]?[]const u8 = undefined;
    for (all_sources, &ids) |source, *id| id.* = currentSessionId(environment, source);
    return ids;
}

pub fn matchesCurrentEnvSession(session: trace_core.SessionRecord, options: Options) bool {
    return matchesCurrentSession(session.path, session.session_id, options);
}

pub fn matchesCurrentSession(
    path: []const u8,
    id: ?[]const u8,
    options: Options,
) bool {
    if (options.excluded_pi_path) |p| {
        if (std.mem.eql(u8, path, p)) return true;
    }
    const sid = id orelse return false;
    for (currentSessionIds(options.environment)) |value| {
        if (std.mem.eql(u8, sid, value orelse continue)) return true;
    }
    return false;
}

fn traceContainsPrompt(
    trace: *const trace_core.CanonicalSessionTrace,
    needle: []const u8,
) bool {
    if (containsIgnoreCase(trace.session.first_user_prompt, needle) or
        containsIgnoreCase(trace.session.last_user_prompt, needle))
    {
        return true;
    }
    for (trace.turns.items) |turn| {
        if (turn.origin) |origin| {
            if (std.mem.eql(u8, origin, "system") or std.mem.eql(u8, origin, "peer")) continue;
        }
        if (containsIgnoreCase(turn.user_message, needle) or
            containsIgnoreCase(turn.user_preview, needle))
        {
            return true;
        }
    }
    return false;
}

fn containsIgnoreCase(
    haystack: ?[]const u8,
    needle: []const u8,
) bool {
    const value = haystack orelse return false;
    if (needle.len == 0) return true;
    if (needle.len > value.len) return false;
    var index: usize = 0;
    while (index + needle.len <= value.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(
            value[index .. index + needle.len],
            needle,
        )) return true;
    }
    return false;
}

fn traceOptions(
    relation: physical.Relation,
    admission: ?*const trace_core.Admission,
    options: Options,
) trace_core.TraceParseOptions {
    return trace_adapter.relationParseOptions(&.{relation}, .{
        .admission = admission,
        .antigravity_summary_cache = options.antigravity_summary_cache,
        .repo_matcher = options.repo_matcher,
    });
}

fn environmentValue(
    environment: ?*const std.process.Environ.Map,
    key: []const u8,
) ?[]const u8 {
    const map = environment orelse return null;
    const value = map.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

test "relations that expose source event identity retain occurrences" {
    inline for ([_]physical.Relation{
        .source_events,
        .messages,
        .tool_invocations,
        .tool_results,
        .structured_documents,
        .structured_values,
        .token_events,
    }) |relation| {
        try std.testing.expect(traceOptions(relation, null, .{}).include_occurrences);
    }
}

test "final native command registry is physical only" {
    try std.testing.expectEqual(Command.sessions, Command.parse("sessions").?);
    try std.testing.expectEqual(Command.index, Command.parse("index").?);
    try std.testing.expect(Command.parse("skill-audit") == null);
    try std.testing.expect(Command.parse("execution-policy-compile") == null);
}

test "native options reject conflicting session selectors" {
    try std.testing.expectError(
        error.ConflictingSessionSelectors,
        parseOptions(
            .turns,
            &.{
                "--path",
                "one.jsonl",
                "--session-id",
                "session",
            },
            std.testing.io,
        ),
    );
}

test "native options reject ignored command modifiers" {
    try std.testing.expectError(
        error.UnsupportedNativeOption,
        parseOptions(.datasets, &.{ "--root", "/tmp/sessions" }, std.testing.io),
    );
    try std.testing.expectError(
        error.UnsupportedNativeOption,
        parseOptions(.query, &.{ "--limit", "1" }, std.testing.io),
    );
}

test "current session resolves CODEX_THREAD_ID exactly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "current.jsonl",
        .data = testSession("current-session", "2026-07-26T10:00:00Z"),
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "newer.jsonl",
        .data = testSession("newer-session", "2026-07-27T10:00:00Z"),
    });
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("CODEX_THREAD_ID", "current-session");
    var paths = try resolveTargetPaths(
        std.testing.allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{
            .root = root,
            .current = true,
            .environment = &environment,
        },
        false,
    );
    defer freePaths(std.testing.allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings(
        "current.jsonl",
        std.fs.path.basename(paths.items[0]),
    );
}

test "Pi current session file is selected without scanning a default root" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("PI_SESSION_FILE", "/pi/custom-session.jsonl");
    try environment.put("PI_SESSION_ID", "pi-custom");
    var paths = try resolveTargetPaths(
        std.testing.allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{ .current = true, .environment = &environment },
        true,
    );
    defer freePaths(std.testing.allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings("/pi/custom-session.jsonl", paths.items[0]);
}

test "Pi current ID resolves the configured session directory from headers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "custom-name.jsonl",
        .data =
        \\{"type":"session","version":3,"id":"pi-custom","timestamp":"2026-10-01T10:00:00Z","cwd":"/repo"}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("PI_SESSION_ID", "pi-custom");
    try environment.put("PI_CODING_AGENT_SESSION_DIR", root);
    var paths = try resolveTargetPaths(
        std.testing.allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{ .current = true, .environment = &environment },
        true,
    );
    defer freePaths(std.testing.allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings("custom-name.jsonl", std.fs.path.basename(paths.items[0]));
}

test "current selector rejects conflicting Codex and Pi hints" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("CODEX_THREAD_ID", "codex-session");
    try environment.put("PI_SESSION_FILE", "/pi/session.jsonl");
    try std.testing.expectError(error.AmbiguousCurrentSessionSource, resolveTargetPaths(
        std.testing.allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{ .current = true, .environment = &environment },
        true,
    ));
}

test "current session selection respects repeated sources and normalizes relative Pi paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PI_SESSION_FILE", "./pi/../active.jsonl");
    try env.put("CODEX_HOME", ".");
    try env.put("CLAUDE_CONFIG_DIR", ".");
    var options = Options{
        .environment = &env,
        .sources = .{ .codex = true, .claude_code = true },
        .current = true,
    };
    try std.testing.expectError(
        error.CurrentSessionUnavailable,
        resolveTargetPaths(allocator, io, tmp.dir, options, true),
    );
    try env.put("CODEX_THREAD_ID", "codex-id");
    try tmp.dir.createDirPath(io, "sessions");
    try std.testing.expectError(
        error.SessionRootUnavailable,
        resolveTargetPaths(allocator, io, tmp.dir, options, true),
    );
    try tmp.dir.createDirPath(io, "projects");
    try tmp.dir.writeFile(io, .{
        .sub_path = "sessions/codex.jsonl",
        .data = testSession("codex-id", "2026-01-01T00:00:00Z"),
    });
    try expectTarget(tmp.dir, options, "sessions/codex.jsonl");
    options.current = false;
    options.exclude_current = true;
    options.excluded_pi_path = try excludedPiPathAlloc(allocator, options, io, tmp.dir);
    defer allocator.free(options.excluded_pi_path.?);
    const active = try absolutePathAlloc(allocator, &env, "active.jsonl", io, tmp.dir);
    defer allocator.free(active);
    try std.testing.expect(matchesCurrentSession(active, null, options));
    try std.testing.expect(!matchesCurrentSession("elsewhere", null, options));
}

test "Pi root overrides do not change the ordinary Codex default" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", "/user");
    try environment.put("PI_CODING_AGENT_DIR", "~/pi-custom");
    const pi_root = try resolvePiRootAlloc(
        std.testing.allocator,
        &environment,
        std.testing.io,
        std.Io.Dir.cwd(),
    );
    defer std.testing.allocator.free(pi_root);
    try std.testing.expectEqualStrings("/user/pi-custom/sessions", pi_root);
    const codex_root = try resolveRootAlloc(
        std.testing.allocator,
        &environment,
        null,
        std.testing.io,
        std.Io.Dir.cwd(),
    );
    defer std.testing.allocator.free(codex_root);
    try std.testing.expectEqualStrings("/user/.codex/sessions", codex_root);
}

test "exact session selector inspects noncanonical files under imported roots" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "rollout-export.jsonl",
        .data = testSession("fixture-session", "2026-07-26T10:00:00Z"),
    });
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var paths = try resolveTargetPaths(
        std.testing.allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{
            .root = root,
            .session_id = "fixture-session",
        },
        false,
    );
    defer freePaths(std.testing.allocator, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings(
        "rollout-export.jsonl",
        std.fs.path.basename(paths.items[0]),
    );
}

test "exact session selector rejects duplicate corpus matches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "one.jsonl",
        .data = testSession("duplicate-session", "2026-07-26T10:00:00Z"),
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "two.jsonl",
        .data = testSession("duplicate-session", "2026-07-27T10:00:00Z"),
    });
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    try std.testing.expectError(
        error.AmbiguousSessionTarget,
        resolveTargetPaths(
            std.testing.allocator,
            std.testing.io,
            std.Io.Dir.cwd(),
            .{
                .root = root,
                .session_id = "duplicate-session",
            },
            false,
        ),
    );
}

test "bounded temporal selectors preserve all possible session directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "2026/07/26");
    try tmp.dir.createDirPath(std.testing.io, "2026/07/27");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "2026/07/26/old.jsonl",
        .data = testSession("old-session", "2026-07-26T10:00:00Z"),
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "2026/07/27/current.jsonl",
        .data = testSession("current-session", "2026-07-27T10:00:00Z"),
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "flat.jsonl",
        .data = testSession("flat-session", "2026-07-27T10:00:00Z"),
    });
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var paths = try resolveTargetPaths(
        std.testing.allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{
            .root = root,
            .since_ms = seq_time.parseIsoTimestampMillis(
                "2026-07-27T00:00:00Z",
            ),
            .until_ms = seq_time.parseIsoTimestampMillis(
                "2026-07-27T23:59:59Z",
            ),
        },
        false,
    );
    defer freePaths(std.testing.allocator, &paths);
    try std.testing.expectEqual(@as(usize, 3), paths.items.len);
    try std.testing.expectEqualStrings(
        "old.jsonl",
        std.fs.path.basename(paths.items[0]),
    );
    try std.testing.expectEqualStrings(
        "flat.jsonl",
        std.fs.path.basename(paths.items[2]),
    );
}

test "canonical rollout partitions preserve resumed sessions" {
    const options: Options = .{
        .since_ms = seq_time.parseIsoTimestampMillis(
            "2026-07-27T00:00:00Z",
        ),
        .until_ms = seq_time.parseIsoTimestampMillis(
            "2026-07-27T23:59:59Z",
        ),
    };
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/sessions/2026/06/01/rollout-2026-06-01T10-00-00-old.jsonl",
        options,
        null,
        false,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/sessions/2026/07/25/rollout-2026-07-25T23-59-59-margin.jsonl",
        options,
        null,
        false,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/sessions/2026/06/01/renamed.jsonl",
        options,
        null,
        false,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/sessions/2026/06/02/rollout-2026-06-01T10-00-00-mismatch.jsonl",
        options,
        null,
        false,
    ));
    try std.testing.expect(!canonicalRolloutPathPassesWindow(
        "/sessions/2026/06/01/rollout-2026-06-01T10-00-00-old.jsonl",
        options,
        seq_time.parseIsoTimestampMillis(
            "2026-06-02T00:00:00Z",
        ),
        false,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/sessions/2026/06/01/rollout-2026-06-01T10-00-00-resumed.jsonl",
        options,
        seq_time.parseIsoTimestampMillis(
            "2026-07-27T12:00:00Z",
        ),
        false,
    ));
}

test "archived rollouts window by start date and modification time" {
    const options: Options = .{
        .since_ms = seq_time.parseIsoTimestampMillis(
            "2026-07-27T00:00:00Z",
        ),
        .until_ms = seq_time.parseIsoTimestampMillis(
            "2026-07-27T23:59:59Z",
        ),
    };
    try std.testing.expect(!canonicalRolloutPathPassesWindow(
        "/archived_sessions/rollout-2026-06-01T10-00-00-old.jsonl.zst",
        options,
        seq_time.parseIsoTimestampMillis("2026-06-02T00:00:00Z"),
        true,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/archived_sessions/rollout-2026-06-01T10-00-00-resumed.jsonl.zst",
        options,
        seq_time.parseIsoTimestampMillis("2026-07-27T12:00:00Z"),
        true,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/archived_sessions/rollout-2026-06-01T10-00-00-imported.jsonl.zst",
        options,
        null,
        true,
    ));
    try std.testing.expect(!canonicalRolloutPathPassesWindow(
        "/archived_sessions/rollout-2026-08-01T10-00-00-later.jsonl.zst",
        options,
        null,
        true,
    ));
    try std.testing.expect(canonicalRolloutPathPassesWindow(
        "/archived_sessions/rollout-2026-08-01T10-00-00-later.jsonl.zst",
        options,
        null,
        false,
    ));
}

test "an explicit canonical session root retains live-source semantics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".codex/sessions");
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".codex/sessions",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    const codex_home = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".codex",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(codex_home);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("CODEX_HOME", codex_home);
    try std.testing.expect(try isLiveNativeSessionRoot(
        std.testing.allocator,
        .{ .root = root, .environment = &environment },
        root,
        std.testing.io,
        std.Io.Dir.cwd(),
    ));
    try std.testing.expect(!(try isLiveNativeSessionRoot(
        std.testing.allocator,
        .{ .root = "/tmp/imported", .environment = &environment },
        "/tmp/imported",
        std.testing.io,
        std.Io.Dir.cwd(),
    )));
}

test "canonical rollout basenames cut exact session discovery" {
    const wanted = "019c1234-5678-7000-8000-000000000001";
    try std.testing.expect(rolloutBasenameMatchesSessionId(
        "/sessions/2026/07/28/rollout-2026-07-28T12-00-00-" ++
            wanted ++ ".jsonl",
        wanted,
    ));
    try std.testing.expect(!rolloutBasenameMatchesSessionId(
        "/sessions/2026/07/28/rollout-2026-07-28T12-00-00-" ++
            "019c1234-5678-7000-8000-000000000002.jsonl",
        wanted,
    ));
}

test "physical queries select row timestamps across session directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "2026/07/25");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "2026/07/25/rollout-2026-07-25T23-59-00-multi-day.jsonl",
        .data = "{\"timestamp\":\"2026-07-25T23:59:00Z\",\"type\":\"session_meta\"," ++
            "\"payload\":{\"id\":\"multi-day\"}}\n" ++
            "{\"timestamp\":\"2026-07-25T23:59:30Z\",\"type\":\"event_msg\"," ++
            "\"payload\":{\"type\":\"agent_message\",\"message\":\"early\"}}\n" ++
            "{\"timestamp\":\"2026-07-29T00:01:00Z\",\"type\":\"event_msg\"," ++
            "\"payload\":{\"type\":\"agent_message\",\"message\":\"later\"}}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"dataset\":\"messages\",\"select\":[\"text\",\"timestamp\"]}",
        .{},
    );
    defer parsed.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try runQueryObject(
        std.testing.allocator,
        &output.writer,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{
            .root = root,
            .since_ms = seq_time.parseIsoTimestampMillis(
                "2026-07-29T00:00:00Z",
            ),
            .until_ms = seq_time.parseIsoTimestampMillis(
                "2026-07-29T00:02:00Z",
            ),
        },
        parsed.value.object,
    );
    try std.testing.expectEqualStrings(
        "[{\"text\":\"later\",\"timestamp\":\"2026-07-29T00:01:00+00:00\"}]\n",
        output.written(),
    );
}

test "OpenCode native surfaces preserve valid turn numbering and filtering" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "prompt-history.jsonl",
        .data = "{\"input\":\"alpha prompt\",\"mode\":\"build\",\"parts\":[]}\n" ++
            "{\"input\":\"beta needle\",\"mode\":\"ask\",\"parts\":[]}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "prompt-history.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);

    try expectOpenCodeSessionSurfaces(root);
    try expectOpenCodeTurnSurfaces(path);
}

test "native commands exclude OpenCode by path or environment ID before opening" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "prompt-history.jsonl";
    const history = @embedFile("fixtures/opencode/prompt-history.jsonl");
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = history });
    const path = try tmp.dir.realPathFileAlloc(io, name, allocator);
    defer allocator.free(path);
    var buffer: [64]u8 = undefined;
    const id = try opencode_adapter.sessionId(&buffer, path);
    const direct = [_][]const u8{ "--exclude-current", "--path", path };
    const root = [_][]const u8{ "--exclude-current", "--root", "." };
    const cases = [_]struct { command: Command, args: []const []const u8 }{
        .{ .command = .turns, .args = &direct },
        .{ .command = .tool_lifecycle, .args = &direct },
        .{ .command = .sessions, .args = &root },
        .{ .command = .find_session, .args = &(root ++ [_][]const u8{ "--prompt", "inspect" }) },
        .{ .command = .find_session, .args = &(root ++ [_][]const u8{ "--session-id", id }) },
    };
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PI_SESSION_FILE", "other.jsonl");
    try env.put("PI_SESSION_ID", "other");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (cases) |case| {
        out.clearRetainingCapacity();
        _ = try run(allocator, &env, case.command, case.args, &out.writer, io, tmp.dir, null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), id) != null);
    }
    try tmp.dir.setFilePermissions(io, name, .fromMode(0), .{});
    const keys = [_][]const u8{
        "PI_SESSION_FILE",        "PI_SESSION_ID",               "CODEX_THREAD_ID",
        "CLAUDE_CODE_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID",
    };
    for (keys, 0..) |key, index| {
        env.clearRetainingCapacity();
        try env.put(key, if (index == 0) name else id);
        for (cases) |case| {
            out.clearRetainingCapacity();
            _ = try run(allocator, &env, case.command, case.args, &out.writer, io, tmp.dir, null);
            try std.testing.expectEqualStrings("[]\n", out.written());
        }
    }
}

test "OpenCode native surfaces reject malformed source records" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "prompt-history.jsonl",
        .data = "{bad-json\n" ++
            "{\"input\":\"valid\",\"mode\":\"build\",\"parts\":[]}\n",
    });
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "prompt-history.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectError(
        error.PhysicalSourceWarningsPresent,
        runRelation(
            std.testing.allocator,
            &output.writer,
            std.testing.io,
            std.Io.Dir.cwd(),
            .turns,
            .{ .path = path },
            true,
        ),
    );
}

fn expectOpenCodeSessionSurfaces(root: []const u8) !void {
    var sessions_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sessions_output.deinit();
    try runRelation(
        std.testing.allocator,
        &sessions_output.writer,
        std.testing.io,
        std.Io.Dir.cwd(),
        .sessions,
        .{ .root = root, .contains = "beta" },
        false,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            sessions_output.written(),
            "\"turn_count\":2",
        ) != null,
    );

    var find_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer find_output.deinit();
    try runFindSession(
        std.testing.allocator,
        &find_output.writer,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{ .root = root, .prompt = "beta" },
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            find_output.written(),
            "\"turn_count\":2",
        ) != null,
    );
}

fn expectOpenCodeTurnSurfaces(path: []const u8) !void {
    var turns_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer turns_output.deinit();
    try runRelation(
        std.testing.allocator,
        &turns_output.writer,
        std.testing.io,
        std.Io.Dir.cwd(),
        .turns,
        .{ .path = path },
        true,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, turns_output.written(), "\"turn_index\":0") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, turns_output.written(), "\"turn_index\":1") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, turns_output.written(), "\"turn_index\":2") == null,
    );

    var detail_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer detail_output.deinit();
    try std.testing.expectError(
        error.OpenCodeSessionDetailUnavailable,
        runSessionDetail(
            std.testing.allocator,
            &detail_output.writer,
            std.testing.io,
            std.Io.Dir.cwd(),
            .{ .path = path },
        ),
    );
}

test "repository selectors require path-component boundaries" {
    const session = trace_core.SessionRecord{
        .path = @constCast("session.jsonl"),
        .cwd = @constCast("/repo/project"),
    };
    try std.testing.expect(sessionPasses(
        session,
        .{ .repo = "/repo" },
    ));
    try std.testing.expect(!sessionPasses(
        session,
        .{ .repo = "/rep" },
    ));
}

test "absolute repository selectors normalize lexical aliases" {
    const normalized = try absolutePathAlloc(
        std.testing.allocator,
        null,
        "/repo/project/sub/../",
        std.testing.io,
        std.Io.Dir.cwd(),
    );
    defer std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("/repo/project", normalized);
}

test "repo matchers never canonicalize a selector that is not UTF-8" {
    const allocator = std.testing.allocator;
    const Probe = struct {
        var calls: u32 = 0;

        fn resolve(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            buffer: []u8,
        ) std.Io.Dir.RealPathFileError!usize {
            calls += 1;
            const real = "/canonical";
            @memcpy(buffer[0..real.len], real);
            return real.len;
        }
    };
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirRealPathFile = Probe.resolve;
    io.vtable = &vtable;
    const raw = "/alias/caf\xe9/../repo";
    var options = Options{ .repo = raw };
    var matcher = (try options.initRepoMatcher(allocator, io, .cwd())).?;
    defer matcher.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 0), Probe.calls);
    try std.testing.expectEqualStrings(raw, options.repo.?);
    try std.testing.expect(!std.unicode.utf8ValidateSlice(options.repo.?));
    try std.testing.expect(matcher.exact_only and matcher.origin_cache == null);
    try std.testing.expect(matcher.matchesPath(raw ++ "/pkg"));
    try std.testing.expect(!matcher.matchesPath("/canonical"));
    var valid = Options{ .repo = "/alias/repo" };
    var canonical = (try valid.initRepoMatcher(allocator, io, .cwd())).?;
    defer canonical.deinit(allocator);
    try std.testing.expect(Probe.calls != 0);
    try std.testing.expectEqualStrings("/canonical", valid.repo.?);
}

test "relative native paths and query specs use the supplied directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "query.json",
        .data = "{\"dataset\":\"sessions\"}",
    });
    const expected = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "query.json",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(expected);
    const resolved = try absolutePathAlloc(
        std.testing.allocator,
        null,
        "query.json",
        std.testing.io,
        tmp.dir,
    );
    defer std.testing.allocator.free(resolved);
    try std.testing.expectEqualStrings(expected, resolved);
    const spec = try loadQuerySpecAlloc(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        "@query.json",
    );
    defer std.testing.allocator.free(spec);
    try std.testing.expectEqualStrings("{\"dataset\":\"sessions\"}", spec);
}

test "relative temporal windows use the supplied clock" {
    const FixedClock = struct {
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            return .{ .nanoseconds = 90 * std.time.ns_per_s };
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = FixedClock.now;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var options: Options = .{ .last = "1m" };
    try resolveTemporalBounds(&options, io);
    try std.testing.expectEqual(@as(?i64, 30_000), options.since_ms);
    try std.testing.expectEqual(@as(?i64, 90_000), options.until_ms);
}

fn testSession(
    comptime session_id: []const u8,
    comptime timestamp: []const u8,
) []const u8 {
    return "{\"timestamp\":\"" ++ timestamp ++
        "\",\"type\":\"session_meta\",\"payload\":{\"id\":\"" ++
        session_id ++ "\"}}\n";
}

const demanded_query_trace =
    "{\"timestamp\":\"2026-07-26T10:00:00Z\",\"type\":\"session_meta\"," ++
    "\"payload\":{\"id\":\"session-1\",\"cwd\":\"/different-repo\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:01Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"task_started\",\"turn_id\":\"turn-1\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:02Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"user_message\",\"message\":\"question\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:03Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"agent_message\",\"message\":\"answer\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:04Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"turn-1\"}}\n";

test "native query demand preserves projected and hidden message fields" {
    const cases = [_]struct { query: []const u8, expected: []const u8 }{
        .{
            .query = "{\"dataset\":\"turns\",\"select\":[\"turn_id\"]}",
            .expected = "[{\"turn_id\":\"turn-1\"}]\n",
        },
        .{
            .query = "{\"dataset\":\"turns\",\"select\":[\"user_message\",\"final_answer\"]}",
            .expected = "[{\"user_message\":\"question\",\"final_answer\":\"answer\"}]\n",
        },
        .{
            .query = "{\"dataset\":\"turns\",\"select\":[\"turn_id\"],\"where\":[" ++
                "{\"field\":\"user_message\",\"op\":\"eq\",\"value\":\"question\"}]}",
            .expected = "[{\"turn_id\":\"turn-1\"}]\n",
        },
        .{
            .query = "{\"dataset\":\"messages\",\"select\":[\"text\"]}",
            .expected = "[{\"text\":\"question\"},{\"text\":\"answer\"}]\n",
        },
        .{
            .query = "{\"dataset\":\"source_events\",\"select\":[\"payload_json\"]," ++
                "\"where\":[{\"field\":\"event_type\",\"value\":\"agent_message\"}]}",
            .expected = "[{\"payload_json\":{\"type\":\"agent_message\"," ++
                "\"message\":\"answer\"}}]\n",
        },
    };
    for (cases) |case| {
        const output = try runDemandedQueryFixture(demanded_query_trace, case.query, .{});
        defer std.testing.allocator.free(output);
        try std.testing.expectEqualStrings(case.expected, output);
    }
}

test "native demanded queries validate rejected repository sources" {
    const query = "{\"dataset\":\"turns\",\"select\":[\"turn_id\"]}";
    const invalid_sources = [_][]const u8{
        demanded_query_trace ++ "{invalid-json\n",
        demanded_query_trace ++ "{\"type\":\"session_meta\",\"payload\":{\"id\":\"other\"}}\n",
    };
    for (invalid_sources) |source| {
        try std.testing.expectError(
            error.PhysicalSourceWarningsPresent,
            runDemandedQueryFixture(source, query, .{ .repo = "/selected-repo" }),
        );
    }
}

fn runDemandedQueryFixture(
    source: []const u8,
    query: []const u8,
    options: Options,
) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "trace.jsonl", .data = source });
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "trace.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, query, .{});
    defer parsed.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var selected = options;
    selected.path = path;
    try runQueryObject(
        std.testing.allocator,
        &output.writer,
        std.testing.io,
        std.Io.Dir.cwd(),
        selected,
        parsed.value.object,
    );
    return output.toOwnedSlice();
}

test "native queries reject unknown spec keys" {
    var top = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"dataset\":\"sessions\",\"selct\":[\"session_id\"]}",
        .{},
    );
    defer top.deinit();
    try std.testing.expectError(
        error.UnknownField,
        compileQuery(std.testing.allocator, top.value.object),
    );

    var params = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"dataset\":\"sessions\",\"params\":{\"rot\":\"sessions\"}}",
        .{},
    );
    defer params.deinit();
    try std.testing.expectError(
        error.UnknownField,
        queryTargetOptions(.{}, params.value.object),
    );

    var clause = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"dataset\":\"sessions\",\"where\":[{\"field\":\"session_id\",\"vaule\":\"x\"}]}",
        .{},
    );
    defer clause.deinit();
    try std.testing.expectError(
        error.UnknownField,
        compileQuery(std.testing.allocator, clause.value.object),
    );
}

test "native parsing rejects duplicate singleton options and unbounded limits" {
    try std.testing.expectError(
        error.DuplicateNativeOption,
        parseOptions(
            .sessions,
            &.{
                "--format",
                "json",
                "--format",
                "json",
            },
            std.testing.io,
        ),
    );
    try std.testing.expectError(
        error.InvalidNativeLimit,
        parseOptions(.sessions, &.{ "--limit", "0" }, std.testing.io),
    );
    try std.testing.expectError(
        error.InvalidNativeLimit,
        parseOptions(.sessions, &.{ "--limit", "100001" }, std.testing.io),
    );
}

test "native help exposes command-specific required options" {
    try std.testing.expect(
        std.mem.indexOf(u8, help(.query), "--spec") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, help(.dataset_schema), "--dataset") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, help(.tail), "--once") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, help(.find_session), "--prompt") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            help(.index),
            "[build|refresh|status]",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, help(.index), "json|text") == null,
    );
}

test "native output writer fails closed at the aggregate byte bound" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var buffer: [16]u8 = undefined;
    var bounded = BoundedWriter.init(&output.writer, 4, &buffer);
    try bounded.interface.writeAll("1234");
    try bounded.interface.writeByte('5');
    try std.testing.expectError(
        error.WriteFailed,
        bounded.interface.flush(),
    );
    try std.testing.expect(bounded.exceeded);
    try std.testing.expectEqualStrings("", output.written());
}

test "native failure discards every staged row and identifies the damaged source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const large_name = @as([12_000]u8, @splat('x'));
    const source = try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"good\",\"thread_name\":\"{s}\"}}}}\n",
        .{&large_name},
    );
    defer allocator.free(source);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a-good.jsonl", .data = source });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b-bad.jsonl", .data = "{bad-json\n" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostic: SourceDiagnostic = .{ .allocator = allocator };
    defer diagnostic.deinit();
    try std.testing.expectError(error.PhysicalSourceWarningsPresent, run(
        allocator,
        &environment,
        .sessions,
        &.{ "--root", root },
        &output.writer,
        std.testing.io,
        std.Io.Dir.cwd(),
        &diagnostic,
    ));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.path.?, "b-bad.jsonl"));
    try std.testing.expectEqual(@as(usize, 1), diagnostic.warning_count);
    try std.testing.expect(diagnostic.message.?.len != 0);
}

test "default discovery windows archived rollouts by their start date" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sessions");
    try tmp.dir.createDirPath(std.testing.io, "archived_sessions");
    for ([_][]const u8{
        "archived_sessions/rollout-2026-06-01T10-00-00-earlier.jsonl.zst",
        "archived_sessions/rollout-2026-08-01T10-00-00-later.jsonl.zst",
        "archived_sessions/renamed.jsonl.zst",
    }) |sub_path| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("CODEX_HOME", root);
    var paths = try resolveTargetPaths(
        allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{
            .environment = &environment,
            .until_ms = seq_time.parseIsoTimestampMillis("2026-07-27T23:59:59Z"),
        },
        false,
    );
    defer freePaths(allocator, &paths);
    try std.testing.expectEqual(@as(usize, 2), paths.items.len);
    for (paths.items) |path| {
        try std.testing.expect(std.mem.indexOf(u8, path, "later") == null);
    }
}

test "default Codex discovery includes archives while explicit roots retain their scope" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sessions");
    try tmp.dir.createDirPath(std.testing.io, "archived_sessions");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sessions/live.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "archived_sessions/old.jsonl.zst",
        .data = "",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "unrelated.jsonl", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const sessions = try std.fs.path.join(allocator, &.{ root, "sessions" });
    defer allocator.free(sessions);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("CODEX_HOME", root);
    var all = try resolveTargetPaths(
        allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{ .environment = &environment },
        false,
    );
    defer freePaths(allocator, &all);
    try std.testing.expectEqual(@as(usize, 2), all.items.len);
    try std.testing.expect(std.mem.endsWith(u8, all.items[0], "archived_sessions/old.jsonl.zst"));
    var selected = try resolveTargetPaths(
        allocator,
        std.testing.io,
        std.Io.Dir.cwd(),
        .{ .environment = &environment, .root = sessions },
        false,
    );
    defer freePaths(allocator, &selected);
    try std.testing.expectEqual(@as(usize, 1), selected.items.len);
    try std.testing.expect(std.mem.endsWith(u8, selected.items[0], "sessions/live.jsonl"));
}

pub const DiscoveryReads = struct {
    const AncestryHashers = trace_core.antigravity_discovery.AncestryHashers;

    excluded_pi_path: ?[]const u8 = null,
    summary_cache: ?*trace_core.antigravity_discovery.SummaryDbCache = null,
    bytes: usize = 0,
    opened: usize = 0,
    ancestor_opened: usize = 0,
    family_hashers: ?AncestryHashers = null,
    /// Claude Code workflow journals that corpus resolution excluded.
    workflow_journals_excluded: usize = 0,

    pub fn family(self: *DiscoveryReads) *AncestryHashers {
        if (self.family_hashers == null) self.family_hashers = .{};
        return &self.family_hashers.?;
    }

    pub fn charge(self: *DiscoveryReads, bytes: usize) !void {
        try self.chargeBytes(bytes);
        self.opened += 1;
    }

    pub fn chargeBytes(self: *DiscoveryReads, bytes: usize) !void {
        self.bytes = std.math.add(usize, self.bytes, bytes) catch
            return error.ObservationMetricOverflow;
    }
};

const FamilyLayout = struct {
    base: []const u8,
    root: []const u8,
};

fn claudeFamilyLayout(path: []const u8, root: []const u8) FamilyLayout {
    return .{ .base = trace_core.claude_parser.PathIdentity.read(path).base, .root = root };
}

pub fn antigravityBrainBase(path: []const u8) ?[]const u8 {
    return trace_core.antigravity_parser.PathIdentity.read(path).brain_base;
}

pub fn verifyCanonicalAntigravityPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
) !void {
    try antigravity_native.verifyCanonicalSelectedPathIfCanonical(allocator, io, dir, selected);
}

pub fn antigravityFamilyPathsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
    discovery: *DiscoveryReads,
) !?std.ArrayList([]u8) {
    return antigravityFamilyPathsAllocWithPrefix(allocator, io, dir, selected, discovery, null);
}

pub fn antigravityFamilyPathsAllocWithPrefix(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
    discovery: *DiscoveryReads,
    prefetched: ?*const trace_adapter.SelectedPrefix,
) !?std.ArrayList([]u8) {
    return antigravity_native.familyPathsAllocWithPrefix(
        allocator,
        io,
        dir,
        selected,
        discovery,
        session_candidate_max,
        session_entry_visit_max,
        prefetched,
    );
}

pub fn claudeFamilyPathsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected: []const u8,
    discovery: *DiscoveryReads,
) !?std.ArrayList([]u8) {
    const discovered = try discoverClaudeIdentity(allocator, io, dir, selected, discovery);
    var identity = discovered orelse return null;
    defer identity.deinit(allocator);
    const root = identity.root_session_id orelse return null;
    if (!trace_core.claude_parser.isUuid(root)) return null;
    const layout = claudeFamilyLayout(selected, root);
    var paths: std.ArrayList([]u8) = .empty;
    errdefer freePaths(allocator, &paths);
    try appendClaudeMain(allocator, io, dir, layout, &paths);
    const workers = try std.fs.path.join(allocator, &.{ layout.base, root, "subagents" });
    defer allocator.free(workers);
    try appendClaudeWorkers(allocator, io, dir, workers, null, &paths, discovery);
    try appendClaudeWorkflowWorkers(allocator, io, dir, workers, &paths, discovery);
    try appendClaudeWorkers(allocator, io, dir, layout.base, root, &paths, discovery);
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    for (paths.items) |path| {
        if (std.mem.eql(u8, path, selected)) return paths;
    }
    const owned = try allocator.dupe(u8, selected);
    errdefer allocator.free(owned);
    try paths.append(allocator, owned);
    std.mem.sort([]u8, paths.items, {}, lessThanPath);
    return paths;
}

fn appendClaudeMain(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    layout: FamilyLayout,
    paths: *std.ArrayList([]u8),
) !void {
    for ([_][]const u8{ ".jsonl", ".jsonl.zst" }) |extension| {
        const name = try std.mem.concat(allocator, u8, &.{ layout.root, extension });
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ layout.base, name });
        errdefer allocator.free(path);
        const stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                allocator.free(path);
                continue;
            },
            else => return err,
        };
        if (stat.kind != .file) {
            allocator.free(path);
            continue;
        }
        try paths.append(allocator, path);
    }
}

fn appendClaudeWorkers(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    directory: []const u8,
    recorded_root: ?[]const u8,
    paths: *std.ArrayList([]u8),
    discovery: *DiscoveryReads,
) !void {
    var handle = dir.openDir(io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer handle.close(io);
    var entries = handle.iterate();
    var visited: usize = 0;
    while (try entries.next(io)) |entry| {
        visited += 1;
        if (visited > session_entry_visit_max) return error.SessionTraversalBoundExceeded;
        if (entry.kind != .file or !isSessionSourcePath(entry.name)) continue;
        if (!std.mem.startsWith(u8, entry.name, "agent-")) continue;
        if (paths.items.len == session_candidate_max) return error.SessionCandidateBoundExceeded;
        const path = try std.fs.path.join(allocator, &.{ directory, entry.name });
        errdefer allocator.free(path);
        var exclusion = trace_adapter.PathExclusion{ .path = discovery.excluded_pi_path };
        if (try exclusion.matches(io, dir, path)) {
            allocator.free(path);
            continue;
        }
        if (recorded_root) |root| {
            if (!try flatWorkerBelongs(allocator, io, dir, path, root, discovery)) {
                allocator.free(path);
                continue;
            }
        }
        try paths.append(allocator, path);
    }
}

/// Adds the workers of every run under `<subagents>/workflows/`.
fn appendClaudeWorkflowWorkers(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    subagents: []const u8,
    paths: *std.ArrayList([]u8),
    discovery: *DiscoveryReads,
) !void {
    const workflows = try std.fs.path.join(allocator, &.{ subagents, "workflows" });
    defer allocator.free(workflows);
    var handle = dir.openDir(io, workflows, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer handle.close(io);
    var entries = handle.iterate();
    var visited: usize = 0;
    while (try entries.next(io)) |entry| {
        visited += 1;
        if (visited > session_entry_visit_max) return error.SessionTraversalBoundExceeded;
        if (entry.kind != .directory) continue;
        const run_dir = try std.fs.path.join(allocator, &.{ workflows, entry.name });
        defer allocator.free(run_dir);
        try appendClaudeWorkers(allocator, io, dir, run_dir, null, paths, discovery);
    }
}

fn flatWorkerBelongs(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    root: []const u8,
    discovery: *DiscoveryReads,
) !bool {
    const discovered = try probeClaudeIdentity(allocator, io, dir, path, discovery);
    var identity = discovered orelse return false;
    defer identity.deinit(allocator);
    const actual = identity.root_session_id orelse return false;
    return std.mem.eql(u8, actual, root);
}

pub fn rejectSourceConflict(options: Options) !void {
    if ((options.source != null or options.sources.hasAny()) and
        (options.root != null or options.path != null))
    {
        return error.ConflictingSourceSelectors;
    }
}

const all_sources = std.enums.values(Source);

const MultiSourceSlot = struct {
    active: bool = false,
    missing_root: bool = false,
    excluded: bool = false,
    reads: DiscoveryReads = .{},
    err: ?anyerror = null,
};

fn resolveMultiSourceWorker(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    src: Source,
    corpus: *std.ArrayList([]u8),
    slot: *MultiSourceSlot,
) void {
    var sub = options;
    sub.source = src;
    sub.session_id = null;
    sub.since_ms = null;
    sub.until_ms = null;
    if (options.discovery_reads) |src_reads| {
        slot.reads = initWorkerDiscoveryReads(src_reads);
        sub.discovery_reads = &slot.reads;
    } else {
        sub.discovery_reads = null;
    }
    corpus.* = resolveSingleSourceTargets(
        allocator,
        io,
        dir,
        sub,
        false,
        null,
        &slot.excluded,
    ) catch |err| switch (err) {
        error.SessionRootUnavailable, error.EnvironmentVariableNotFound => {
            slot.missing_root = true;
            return;
        },
        else => {
            slot.err = err;
            return;
        },
    };
}

fn dispatchMultiSourceResolve(
    allocator: std.mem.Allocator,
    work_alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    corpora: *[all_sources.len]std.ArrayList([]u8),
    slots: *[all_sources.len]MultiSourceSlot,
) void {
    var active_indices: [all_sources.len]usize = undefined;
    var active_count: usize = 0;
    for (all_sources, 0..) |src, idx| {
        if (!options.sources.contains(src)) continue;
        slots[idx].active = true;
        active_indices[active_count] = idx;
        active_count += 1;
    }
    const Ctx = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        options: Options,
        active: []const usize,
        corpora: *[all_sources.len]std.ArrayList([]u8),
        slots: *[all_sources.len]MultiSourceSlot,

        fn work(self: @This(), pos: usize) void {
            const idx = self.active[pos];
            resolveMultiSourceWorker(
                self.allocator,
                self.io,
                self.dir,
                self.options,
                all_sources[idx],
                &self.corpora[idx],
                &self.slots[idx],
            );
        }
    };
    parallel.runIndexed(io, allocator, active_count, Ctx{
        .allocator = work_alloc,
        .io = io,
        .dir = dir,
        .options = options,
        .active = active_indices[0..active_count],
        .corpora = corpora,
        .slots = slots,
    }, Ctx.work);
}

fn adoptWorkerPaths(
    allocator: std.mem.Allocator,
    work_alloc: std.mem.Allocator,
    src: *std.ArrayList([]u8),
    dst: *std.ArrayList([]u8),
) !void {
    if (parallel.sameAllocator(work_alloc, allocator)) {
        dst.* = src.*;
        src.* = .empty;
        return;
    }
    try dst.ensureTotalCapacity(allocator, src.items.len);
    for (src.items) |p| dst.appendAssumeCapacity(try allocator.dupe(u8, p));
}

fn resolveMultiSourceTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    options: Options,
    require_single: bool,
    admitted: ?*trace_core.Admission,
) !std.ArrayList([]u8) {
    const work_alloc = parallel.workerAllocator(allocator);
    var work_corpora: [all_sources.len]std.ArrayList([]u8) = @splat(.empty);
    defer for (&work_corpora) |*corpus| freePaths(work_alloc, corpus);
    var corpora: [all_sources.len]std.ArrayList([]u8) = @splat(.empty);
    defer for (&corpora) |*corpus| freePaths(allocator, corpus);
    var slots: [all_sources.len]MultiSourceSlot = @splat(.{});
    dispatchMultiSourceResolve(allocator, work_alloc, io, dir, options, &work_corpora, &slots);
    var combined: std.ArrayList([]u8) = .empty;
    errdefer combined.deinit(allocator);
    var any_root_found = false;
    var candidate_count: usize = 0;
    var excluded = false;
    for (all_sources, &work_corpora, &corpora, &slots) |src, *work_corpus, *corpus, *slot| {
        if (!slot.active) continue;
        try mergeDiscoveryReads(options.discovery_reads, slot.reads);
        if (slot.missing_root) {
            if (options.sources.explicit_all) continue;
            return error.SessionRootUnavailable;
        }
        if (slot.err) |err| return err;
        if (slot.excluded) excluded = true;
        any_root_found = true;
        if (work_corpus.items.len > session_candidate_max -| candidate_count) {
            return error.SessionCandidateBoundExceeded;
        }
        candidate_count += work_corpus.items.len;
        try adoptWorkerPaths(allocator, work_alloc, work_corpus, corpus);
        if (options.session_id == null) {
            try retainSourceCanonicalWindow(allocator, io, dir, src, corpus, options);
        }
        try combined.appendSlice(allocator, corpus.items);
    }
    if (!any_root_found) return error.SessionRootUnavailable;
    if (admitted) |set| set.* = try trace_core.Admission.initAlloc(allocator, combined.items);
    combined.clearRetainingCapacity();
    for (all_sources, &corpora) |src, *corpus| {
        if (corpus.items.len == 0) continue;
        try narrowSourceTargets(allocator, io, dir, src, corpus, options, admitted);
        combined.appendSliceAssumeCapacity(corpus.items);
    }
    for (&corpora) |*corpus| corpus.items.len = 0;
    errdefer for (combined.items) |path| allocator.free(path);
    std.mem.sort([]u8, combined.items, {}, lessThanPath);
    dedupSortedPaths(allocator, &combined);
    if (require_single or options.session_id != null) {
        if (combined.items.len == 0 and excluded and !require_single) return combined;
        if (combined.items.len == 0) return error.SessionNotFound;
        if (combined.items.len != 1) return error.AmbiguousSessionTarget;
    }
    return combined;
}

fn retainSourceCanonicalWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    src: Source,
    paths: *std.ArrayList([]u8),
    options: Options,
) !void {
    if (options.since_ms == null and options.until_ms == null) return;
    const facts = buildRootFacts(src, options, src == .codex);
    const root = if (src == .codex)
        try resolveSourceRootAlloc(allocator, options, src, io, dir)
    else
        null;
    defer if (root) |value| allocator.free(value);
    const archive = if (root) |value| try archiveRootAlloc(allocator, value) else null;
    defer if (archive) |value| allocator.free(value);
    try retainCanonicalRolloutWindow(allocator, io, dir, paths, options, facts, archive);
}

fn narrowSourceTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    src: Source,
    paths: *std.ArrayList([]u8),
    options: Options,
    admitted: ?*trace_core.Admission,
) !void {
    const wanted = options.session_id orelse {
        const facts = buildRootFacts(src, options, src == .codex);
        return retainAntigravityRolloutWindow(allocator, io, dir, paths, options, facts);
    };
    if (src != .antigravity) {
        try retainSessionId(io, dir, allocator, paths, wanted, src == .codex, options);
        if (paths.items.len != 0) try bindRequiredSessionId(allocator, admitted, wanted);
        return;
    }
    const hit = if (trace_core.claude_parser.isUuid(wanted))
        try verifiedAntigravityPath(allocator, io, dir, paths.items, wanted, options)
    else
        null;
    var kept: usize = 0;
    for (paths.items) |path| {
        if (hit != null and path.ptr == hit.?.ptr) {
            paths.items[kept] = path;
            kept += 1;
        } else allocator.free(path);
    }
    paths.items.len = kept;
    if (hit != null) {
        if (admitted) |set| {
            set.antigravity_ancestry = .discovered;
            if (set.required_id == null) set.required_id = .{ .antigravity = wanted[0..36].* };
        }
    }
}

fn bindRequiredSessionId(
    allocator: std.mem.Allocator,
    admitted: ?*trace_core.Admission,
    wanted: []const u8,
) !void {
    const set = admitted orelse return;
    if (set.required_id != null) return;
    set.required_id = .{ .any_source = try allocator.dupe(u8, wanted) };
}

fn dedupSortedPaths(allocator: std.mem.Allocator, paths: *std.ArrayList([]u8)) void {
    if (paths.items.len <= 1) return;
    var write_idx: usize = 1;
    for (paths.items[1..]) |item| {
        if (std.mem.eql(u8, item, paths.items[write_idx - 1])) {
            allocator.free(item);
        } else {
            paths.items[write_idx] = item;
            write_idx += 1;
        }
    }
    paths.items.len = write_idx;
}

const IndexBucket = struct {
    cache_key: [32]u8,
    prefixes: std.ArrayList([]u8) = .empty,
    index: session_index.Index = .{},

    fn deinit(self: *IndexBucket, allocator: std.mem.Allocator) void {
        for (self.prefixes.items) |p| allocator.free(p);
        self.prefixes.deinit(allocator);
        self.index.deinit(allocator);
        self.* = undefined;
    }

    fn bestPrefixLen(self: *const IndexBucket, path: []const u8) ?usize {
        if (self.prefixes.items.len == 0) return 0;
        var best: ?usize = null;
        for (self.prefixes.items) |prefix| {
            if (pathHasPrefix(path, prefix)) {
                const len = prefix.len;
                if (best == null or len > best.?) best = len;
            }
        }
        return best;
    }
};

fn pathHasPrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    const trimmed = std.mem.trimEnd(u8, prefix, "/\\");
    if (trimmed.len == 0) return std.fs.path.isAbsolute(path);
    if (!std.mem.startsWith(u8, path, trimmed)) return false;
    return path.len == trimmed.len or std.fs.path.isSep(path[trimmed.len]);
}

const SessionIndexContext = struct {
    cache_dir: ?[]u8 = null,
    buckets: std.ArrayList(IndexBucket) = .empty,
    save_attempted: bool = false,
    require_full_warnings_clean: bool = false,

    fn open(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        options: Options,
        agy_roots: ?*const antigravity_native.Roots,
    ) !SessionIndexContext {
        const cache_dir = (try session_index.indexCacheDirAlloc(
            io,
            dir,
            allocator,
            options.environment,
        )) orelse return .{};
        var out = SessionIndexContext{ .cache_dir = cache_dir };
        errdefer out.deinit(allocator);
        if (options.sources.isMulti() and options.root == null) {
            try out.openMultiBuckets(io, dir, allocator, options, agy_roots);
            return out;
        }
        const disp = try resolveIndexDisplayRoot(allocator, io, dir, options, agy_roots);
        defer allocator.free(disp.root);
        defer if (disp.archive_root) |a| allocator.free(a);
        const key = session_index.indexCacheKey(options.seq_version, disp.root, disp.archive_root);
        try out.buckets.ensureUnusedCapacity(allocator, 1);
        out.buckets.appendAssumeCapacity(.{
            .cache_key = key,
            .index = try session_index.Index.load(io, dir, allocator, cache_dir, key),
        });
        return out;
    }

    fn openMultiBuckets(
        self: *SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        options: Options,
        agy_roots: ?*const antigravity_native.Roots,
    ) !void {
        const cache_dir = self.cache_dir orelse return;
        sources: for (all_sources) |src| {
            if (!options.sources.contains(src)) continue;
            var bucket = (try sourceBucket(
                io,
                dir,
                allocator,
                options,
                src,
                agy_roots,
            )) orelse continue;
            errdefer bucket.deinit(allocator);
            for (self.buckets.items) |*existing| {
                if (!std.mem.eql(u8, &existing.cache_key, &bucket.cache_key)) continue;
                try existing.prefixes.appendSlice(allocator, bucket.prefixes.items);
                bucket.prefixes.deinit(allocator);
                continue :sources;
            }
            const key = bucket.cache_key;
            bucket.index = try session_index.Index.load(io, dir, allocator, cache_dir, key);
            try self.buckets.append(allocator, bucket);
        }
    }

    fn bucketIndexForPath(self: *const SessionIndexContext, path: []const u8) ?usize {
        const buckets = self.buckets.items;
        if (buckets.len == 0) return null;
        if (buckets.len == 1 and buckets[0].prefixes.items.len == 0) return 0;
        var best: ?usize = null;
        var best_len: usize = 0;
        for (buckets, 0..) |*b, index| {
            const matched = b.bestPrefixLen(path) orelse continue;
            if (best == null or matched > best_len) {
                best = index;
                best_len = matched;
            }
        }
        return best;
    }

    fn bucketForPath(self: *SessionIndexContext, path: []const u8) ?*IndexBucket {
        const index = self.bucketIndexForPath(path) orelse return null;
        return &self.buckets.items[index];
    }

    fn bucketForPathConst(self: *const SessionIndexContext, path: []const u8) ?*const IndexBucket {
        const index = self.bucketIndexForPath(path) orelse return null;
        return &self.buckets.items[index];
    }

    fn deinit(self: *SessionIndexContext, allocator: std.mem.Allocator) void {
        if (self.cache_dir) |d| allocator.free(d);
        for (self.buckets.items) |*b| b.deinit(allocator);
        self.buckets.deinit(allocator);
        self.* = undefined;
    }

    fn saveDirtyBuckets(
        self: *SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
    ) !void {
        const cache_dir = self.cache_dir orelse return;
        self.save_attempted = true;
        for (self.buckets.items) |*b| {
            if (!b.index.dirty) continue;
            b.index.save(io, dir, allocator, cache_dir, b.cache_key) catch |err| {
                if (!isExpectedCachePersistenceFailure(err)) return err;
            };
        }
    }

    fn saveAfterFailure(
        self: *SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
    ) void {
        if (self.save_attempted) return;
        self.saveDirtyBuckets(io, dir, allocator) catch |err| {
            if (err == error.Canceled) io.recancel();
        };
    }

    fn pruneAndSave(
        self: *SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        live_paths: []const []const u8,
    ) !void {
        const cache_dir = self.cache_dir orelse return;
        for (self.buckets.items) |*b| {
            if (b.prefixes.items.len == 0) {
                try b.index.retainPaths(allocator, live_paths);
            } else {
                var subset: std.ArrayList([]const u8) = .empty;
                defer subset.deinit(allocator);
                for (live_paths) |p| {
                    if (self.bucketForPathConst(p) == b) try subset.append(allocator, p);
                }
                try b.index.retainPaths(allocator, subset.items);
            }
            if (b.index.dirty) try b.index.save(io, dir, allocator, cache_dir, b.cache_key);
        }
    }

    fn freshEntry(
        self: *const SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
        stat: std.Io.File.Stat,
        options: Options,
    ) !?*const session_index.Entry {
        const b = self.bucketForPathConst(path) orelse return null;
        const cache = options.antigravity_summary_cache;
        const entry = try b.index.isFresh(io, dir, allocator, path, stat, cache) orelse return null;
        if (self.require_full_warnings_clean and !entry.full_warnings_clean) return null;
        return entry;
    }

    fn recordTrace(
        self: *SessionIndexContext,
        allocator: std.mem.Allocator,
        path: []const u8,
        trace: *const trace_core.CanonicalSessionTrace,
    ) !bool {
        const parsed_stat = trace.parsed_file_stat orelse return false;
        const b = self.bucketForPath(path) orelse return false;
        return b.index.putFromTrace(allocator, path, parsed_stat, trace, false);
    }

    fn recordCleanFullParseWithPrefetched(
        self: *SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
        full: *const trace_core.CanonicalSessionTrace,
        summary_opt: ?*const trace_core.CanonicalSessionTrace,
        options: Options,
    ) !void {
        std.debug.assert(full.warnings.items.len == 0);
        const full_stat = full.parsed_file_stat orelse return;
        const b = self.bucketForPath(path) orelse return;
        if (try b.index.confirmFullParseIfFresh(
            io,
            dir,
            allocator,
            path,
            full_stat,
            options.antigravity_summary_cache,
        )) return;
        const summary = summary_opt orelse return;
        const summary_stat = summary.parsed_file_stat orelse return;
        if (summary_stat.size != full_stat.size) return;
        if (summary_stat.mtime.nanoseconds != full_stat.mtime.nanoseconds) return;
        _ = try b.index.putFromTrace(allocator, path, summary_stat, summary, true);
    }

    fn recordCleanFullParse(
        self: *SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
        full: *const trace_core.CanonicalSessionTrace,
        summary_options: trace_core.TraceParseOptions,
        options: Options,
    ) !void {
        std.debug.assert(full.warnings.items.len == 0);
        const full_stat = full.parsed_file_stat orelse return;
        const b = self.bucketForPath(path) orelse return;
        if (try b.index.confirmFullParseIfFresh(
            io,
            dir,
            allocator,
            path,
            full_stat,
            options.antigravity_summary_cache,
        )) return;
        var summary = trace_core.parseSessionSummaryTrace(
            io,
            dir,
            allocator,
            path,
            summary_options,
        ) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return,
        };
        defer summary.deinit(allocator);
        const summary_stat = summary.parsed_file_stat orelse return;
        if (summary_stat.size != full_stat.size) return;
        if (summary_stat.mtime.nanoseconds != full_stat.mtime.nanoseconds) return;
        _ = try b.index.putFromTrace(allocator, path, summary_stat, &summary, true);
    }

    fn canSkipFindPath(
        self: *const SessionIndexContext,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
        options: Options,
    ) !bool {
        if (self.cache_dir == null) return false;
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.Canceled => return err,
                else => return false,
            };
        const entry = (try self.freshEntry(io, dir, allocator, path, stat, options)) orelse
            return false;
        std.debug.assert(self.require_full_warnings_clean and entry.full_warnings_clean);
        var trace = try entry.toTrace(allocator);
        defer trace.deinit(allocator);
        if (options.session_id) |wanted| {
            const actual = trace.session.session_id orelse return true;
            if (!std.mem.eql(u8, actual, wanted)) return true;
        }
        return !sessionPasses(trace.session, options);
    }
};

fn isExpectedCachePersistenceFailure(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.SymlinkComponent,
        error.SymLinkLoop,
        error.NotDir,
        error.NotFile,
        error.IsDir,
        error.FileNotFound,
        error.PathAlreadyExists,
        error.NameTooLong,
        error.InvalidPath,
        error.FileTooBig,
        error.LockBusy,
        error.WouldBlock,
        error.FileBusy,
        error.DeviceBusy,
        error.InputOutput,
        error.HardwareFailure,
        error.InsecurePrivateDirectory,
        error.InsecurePrivateFile,
        error.DirectoryIdentityChanged,
        error.StagingNameExhausted,
        error.CachePayloadTooLarge,
        error.CacheEntryTooLarge,
        error.CacheDirectoryUnavailable,
        => true,
        else => false,
    };
}

fn appendOwnedPrefix(
    allocator: std.mem.Allocator,
    prefixes: *std.ArrayList([]u8),
    owned: []u8,
) !void {
    errdefer allocator.free(owned);
    try prefixes.append(allocator, owned);
}

fn sourceBucket(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    options: Options,
    src: Source,
    agy_roots: ?*const antigravity_native.Roots,
) !?IndexBucket {
    var prefixes: std.ArrayList([]u8) = .empty;
    errdefer freePaths(allocator, &prefixes);
    const key = if (src == .antigravity) agy: {
        const roots = agy_roots orelse return null;
        if (roots.brain_roots.len == 0) return null;
        try prefixes.ensureUnusedCapacity(allocator, roots.brain_roots.len);
        for (roots.brain_roots) |br| prefixes.appendAssumeCapacity(try allocator.dupe(u8, br));
        break :agy session_index.indexCacheKey(options.seq_version, roots.display_root, null);
    } else regular: {
        const root = resolveSourceRootAlloc(allocator, options, src, io, dir) catch |err|
            switch (err) {
                error.EnvironmentVariableNotFound => {
                    if (options.sources.explicit_all) return null;
                    return error.SessionRootUnavailable;
                },
                else => return err,
            };
        try appendOwnedPrefix(allocator, &prefixes, root);
        const archive = if (src == .codex) try archiveRootAlloc(allocator, root) else null;
        if (archive) |arch| try appendOwnedPrefix(allocator, &prefixes, arch);
        break :regular session_index.indexCacheKey(options.seq_version, root, archive);
    };
    return .{
        .cache_key = key,
        .prefixes = prefixes,
    };
}

fn loadRelationTrace(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    relation: physical.Relation,
    path: []const u8,
    trace_options: trace_core.TraceParseOptions,
    options: Options,
    idx_ctx: ?*SessionIndexContext,
) !trace_core.CanonicalSessionTrace {
    if (relation != .sessions) {
        return trace_core.parseSessionTrace(io, dir, allocator, path, trace_options) catch |err|
            return sourceFailure(options, path, err);
    }
    if (idx_ctx) |ctx| {
        const stat_opt = try optionalFileStat(io, dir, path);
        if (stat_opt) |stat| {
            if (try ctx.freshEntry(io, dir, allocator, path, stat, options)) |entry| {
                return entry.toTrace(allocator);
            }
        }
    }
    var trace = trace_core.parseSessionSummaryTrace(
        io,
        dir,
        allocator,
        path,
        trace_options,
    ) catch |err| return sourceFailure(options, path, err);
    errdefer trace.deinit(allocator);
    if (idx_ctx) |ctx| _ = try ctx.recordTrace(allocator, path, &trace);
    return trace;
}

test "session graph reconciliation marks contradictions only for disagreeing parents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const resumed = [_]GraphEdgeView{
        .{ .parent = "root", .worker = "root/agent-w", .call = "call-a" },
        .{ .parent = "root", .worker = "root/agent-w", .call = "call-b" },
        .{ .parent = "root", .worker = "root/agent-w", .call = "call-a" },
    };
    try writeReconciledEdges(arena_state.allocator(), &output.writer, &resumed, 10);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "contradiction") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output.written(), " -> "));
    output.clearRetainingCapacity();
    const disagreeing = [_]GraphEdgeView{
        .{ .parent = "root", .worker = "root/agent-w", .call = "call-a" },
        .{ .parent = "root/agent-x", .worker = "root/agent-w", .call = "call-a" },
    };
    try writeReconciledEdges(arena_state.allocator(), &output.writer, &disagreeing, 10);
    const marked = std.mem.count(u8, output.written(), "contradiction=true");
    try std.testing.expectEqual(@as(usize, 2), marked);
}

test "session graph reconciles Claude edges in a mixed corpus and leaves others as read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const mixed = [_]GraphEdgeView{
        .{ .parent = "codex-root", .worker = "codex-w", .call = "c", .claude = false },
        .{ .parent = "root", .worker = "root/agent-w", .call = "call-a" },
        .{ .parent = "codex-root", .worker = "codex-w", .call = "c", .claude = false },
        .{ .parent = "root", .worker = "root/agent-w", .call = "call-a" },
        .{ .parent = "root/agent-x", .worker = "root/agent-w", .call = "call-a" },
    };
    try writeReconciledEdges(arena_state.allocator(), &output.writer, &mixed, 10);
    const text = output.written();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\"codex-w\";"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "contradiction=true"));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, text, " -> "));
}

const regression_root = "d0000000-0000-4000-8000-000000000001";
const regression_transcript = @embedFile(
    "fixtures/claude/worker/proj/" ++ regression_root ++ ".jsonl",
);

test "multi-source exact ID preserves admission for the selected Claude worker parent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    try env.put("CLAUDE_CONFIG_DIR", ".");
    const agent = "agent-a1b2c3d4e5f600001";
    const stem = regression_root ++ "/subagents/" ++ agent;
    const relative = stem ++ ".jsonl";
    const parent = "projects/proj/" ++ regression_root ++ ".jsonl";
    try tmp.dir.createDirPath(io, "projects/proj/" ++ regression_root ++ "/subagents");
    try tmp.dir.writeFile(io, .{ .sub_path = parent, .data = regression_transcript });
    try tmp.dir.writeFile(io, .{
        .sub_path = "projects/proj/" ++ relative,
        .data = @embedFile("fixtures/claude/worker/proj/" ++ relative),
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "projects/proj/" ++ stem ++ ".meta.json",
        .data = @embedFile("fixtures/claude/worker/proj/" ++ stem ++ ".meta.json"),
    });
    const opts = Options{
        .environment = &env,
        .sources = .{ .codex = true, .claude_code = true },
        .session_id = regression_root ++ "/" ++ agent,
    };
    try std.testing.expectError(
        error.SessionRootUnavailable,
        resolveTargetPaths(allocator, io, tmp.dir, opts, true),
    );
    try tmp.dir.createDirPath(io, "sessions");
    var admission = trace_core.Admission{};
    defer admission.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, tmp.dir, opts, true, &admission);
    defer freePaths(allocator, &paths);
    try std.testing.expectEqual(1, paths.items.len);
    const root = try tmp.dir.realPathFileAlloc(io, parent, allocator);
    defer allocator.free(root);
    try std.testing.expect(admission.admits(root));
    var trace = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, paths.items[0], .{
        .admission = &admission,
    });
    defer trace.deinit(allocator);
    try std.testing.expect(!trace.session.lineage_conflict);
    try std.testing.expectEqualStrings(regression_root, trace.session.control_parent_session_id.?);
}

const regression_worker_stem = regression_root ++ "/subagents/agent-a1b2c3d4e5f600001";
const regression_parent_path = "projects/proj/" ++ regression_root ++ ".jsonl";

fn writeClaudeWorkerFixture(io: std.Io, dir: std.Io.Dir) !void {
    try dir.createDirPath(io, "projects/proj/" ++ regression_root ++ "/subagents");
    try dir.createDirPath(io, "sessions");
    try dir.writeFile(io, .{ .sub_path = regression_parent_path, .data = regression_transcript });
    inline for (.{ ".jsonl", ".meta.json" }) |extension| {
        const relative = regression_worker_stem ++ extension;
        try dir.writeFile(io, .{
            .sub_path = "projects/proj/" ++ relative,
            .data = @embedFile("fixtures/claude/worker/proj/" ++ relative),
        });
    }
}

fn setModifiedSeconds(io: std.Io, dir: std.Io.Dir, path: []const u8, seconds: i64) !void {
    const file = try dir.openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const stamp: std.Io.Timestamp = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s };
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
}

test "single- and multi-source windows agree on a Claude worker whose parent predates --since" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeClaudeWorkerFixture(io, tmp.dir);
    try setModifiedSeconds(io, tmp.dir, regression_parent_path, 1_600_000_000);
    const parent = try tmp.dir.realPathFileAlloc(io, regression_parent_path, allocator);
    defer allocator.free(parent);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    try env.put("CLAUDE_CONFIG_DIR", ".");
    const since_ms = seq_time.parseIsoTimestampMillis("2021-01-01T00:00:00Z");
    const scopes = [_]Options{
        .{ .environment = &env, .source = .claude_code, .since_ms = since_ms },
        .{
            .environment = &env,
            .sources = .{ .codex = true, .claude_code = true },
            .since_ms = since_ms,
        },
    };
    var conflicts: [scopes.len]bool = undefined;
    for (scopes, &conflicts) |scope, *conflict| {
        var admission = trace_core.Admission{};
        defer admission.deinit(allocator);
        var paths = try resolveAdmittedTargets(allocator, io, tmp.dir, scope, false, &admission);
        defer freePaths(allocator, &paths);
        try std.testing.expectEqual(1, paths.items.len);
        const worker = paths.items[0];
        try std.testing.expect(std.mem.endsWith(u8, worker, regression_worker_stem ++ ".jsonl"));
        try std.testing.expect(!admission.admits(parent));
        var trace = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, worker, .{
            .admission = &admission,
        });
        defer trace.deinit(allocator);
        conflict.* = trace.session.lineage_conflict;
    }
    try std.testing.expectEqual(conflicts[0], conflicts[1]);
}

test "Claude window pruning rechecks eligibility before using a cached start time" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = regression_root ++ ".jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = regression_transcript });
    var ctx = SessionIndexContext{};
    defer ctx.deinit(allocator);
    try ctx.buckets.append(allocator, .{ .cache_key = @splat(0) });
    var trace = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, path, .{});
    defer trace.deinit(allocator);
    try std.testing.expect(try ctx.recordTrace(allocator, path, &trace));
    const entry = ctx.buckets.items[0].index.entries.getPtr(path).?;
    const saved = entry.start_time.?;
    try std.testing.expect(std.mem.startsWith(u8, saved, "2026-"));
    @memcpy(saved[0..4], "2040");
    const opts = Options{
        .until_ms = seq_time.parseIsoTimestampMillis("2027-01-01T00:00:00Z"),
        .session_index = &ctx,
    };
    const facts = buildRootFacts(.claude_code, opts, false);
    try std.testing.expect(!try claudePathPassesWindow(allocator, io, tmp.dir, path, opts, facts));
    ctx.require_full_warnings_clean = true;
    try std.testing.expect(try claudePathPassesWindow(allocator, io, tmp.dir, path, opts, facts));
    entry.full_warnings_clean = true;
    try std.testing.expect(!try claudePathPassesWindow(allocator, io, tmp.dir, path, opts, facts));
    entry.was_ongoing_open = true;
    try std.testing.expect(try claudePathPassesWindow(allocator, io, tmp.dir, path, opts, facts));
}

test "session id lookup probes each named Claude candidate once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const names = [_][]const u8{
        "a/" ++ regression_root ++ ".jsonl",
        "b/" ++ regression_root ++ ".jsonl",
    };
    var paths: std.ArrayList([]u8) = .empty;
    defer freePaths(allocator, &paths);
    for (names) |name| {
        try tmp.dir.createDirPath(std.testing.io, std.fs.path.dirname(name).?);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = regression_transcript });
        try paths.append(allocator, try allocator.dupe(u8, name));
    }
    var reads = DiscoveryReads{};
    try retainSessionId(
        std.testing.io,
        tmp.dir,
        allocator,
        &paths,
        regression_root,
        false,
        .{ .discovery_reads = &reads },
    );
    try std.testing.expectEqual(@as(usize, 2), paths.items.len);
    try std.testing.expectEqual(@as(usize, 2), reads.opened);
}

test "family admission reports an undecodable flat sibling instead of dropping it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const main_path = "proj/" ++ regression_root ++ ".jsonl";
    try tmp.dir.createDirPath(std.testing.io, "proj");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = main_path,
        .data = regression_transcript,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "proj/agent-broken.jsonl.zst",
        .data = "not a zstd frame",
    });
    var reads = DiscoveryReads{};
    if (claudeFamilyPathsAlloc(allocator, std.testing.io, tmp.dir, main_path, &reads)) |admitted| {
        var paths = admitted orelse return error.TestExpectedFamily;
        freePaths(allocator, &paths);
        return error.TestExpectedAdmissionFailure;
    } else |err| {
        try std.testing.expect(err != error.OutOfMemory);
    }
}

test "tail --once --limit emits the final N events in chronological order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_data =
        "{\"type\":\"session_meta\",\"timestamp\":\"2026-11-01T10:00:00Z\"," ++
        "\"payload\":{\"id\":\"tail-s1\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-11-01T10:00:01Z\"," ++
        "\"payload\":{\"type\":\"user_message\",\"message\":\"m1\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-11-01T10:00:02Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"message\":\"m2\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-11-01T10:00:03Z\"," ++
        "\"payload\":{\"type\":\"user_message\",\"message\":\"m3\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-11-01T10:00:04Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"message\":\"m4\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "tail.jsonl", .data = trace_data });
    const path = try tmp.dir.realPathFileAlloc(io, "tail.jsonl", allocator);
    defer allocator.free(path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var full_out: std.Io.Writer.Allocating = .init(allocator);
    defer full_out.deinit();
    _ = try run(
        allocator,
        &env,
        .tail,
        &.{ "--once", "--path", path },
        &full_out.writer,
        io,
        tmp.dir,
        null,
    );
    var full_parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        full_out.written(),
        .{},
    );
    defer full_parsed.deinit();
    const all_rows = full_parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 5), all_rows.len);
    for ([_]usize{ 1, 2, 3, 5, 10 }) |limit| {
        var lim_buf: [16]u8 = undefined;
        const lim_str = try std.fmt.bufPrint(&lim_buf, "{d}", .{limit});
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        _ = try run(
            allocator,
            &env,
            .tail,
            &.{ "--once", "--path", path, "--limit", lim_str },
            &out.writer,
            io,
            tmp.dir,
            null,
        );
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
        defer parsed.deinit();
        const got = parsed.value.array.items;
        const expected_len = @min(limit, all_rows.len);
        const start = all_rows.len - expected_len;
        try std.testing.expectEqual(expected_len, got.len);
        for (got, 0..) |item, idx| {
            const want_line = all_rows[start + idx].object.get("line_number").?.integer;
            const got_line = item.object.get("line_number").?.integer;
            try std.testing.expectEqual(want_line, got_line);
        }
    }
}

test "opencode tail --once --limit streams via top_k past retained byte bound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pad: [4096]u8 = @splat('x');
    var file = try tmp.dir.createFile(io, "prompt-history.jsonl", .{});
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var writer = file.writer(io, &buf);
    const total_rows: usize = 1600;
    for (1..total_rows + 1) |idx| {
        try writer.interface.print("{{\"input\":\"row-{d}-{s}\"}}\n", .{ idx, pad });
    }
    try writer.interface.flush();
    const path = try tmp.dir.realPathFileAlloc(io, "prompt-history.jsonl", allocator);
    defer allocator.free(path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try run(
        allocator,
        &env,
        .tail,
        &.{ "--once", "--path", path, "--limit", "2" },
        &out.writer,
        io,
        tmp.dir,
        null,
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    const rows = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(
        @as(i64, @intCast(total_rows - 1)),
        rows[0].object.get("line_number").?.integer,
    );
    try std.testing.expectEqual(
        @as(i64, @intCast(total_rows)),
        rows[1].object.get("line_number").?.integer,
    );
}

const id_fixture_dir = "brain/" ++ regression_root ++ "/.system_generated/logs/";
const id_fixture_name = "transcript_full.jsonl";
const id_fixture_path = id_fixture_dir ++ id_fixture_name;
const id_fixture_record =
    \\{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","content":"ok"}
    \\
;

fn expectTarget(dir: std.Io.Dir, options: Options, suffix: []const u8) !void {
    const allocator = std.testing.allocator;
    var paths = try resolveTargetPaths(allocator, std.testing.io, dir, options, true);
    defer freePaths(allocator, &paths);
    try std.testing.expectEqual(1, paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, paths.items[0], suffix));
}

test "prompt search excludes only system and peer turn origins" {
    var turns: [1]trace_core.TurnRecord = undefined;
    var trace: trace_core.CanonicalSessionTrace = .{
        .session = .{ .path = &.{} },
        .turns = .initBuffer(&turns),
    };
    trace.turns.appendAssumeCapacity(.{
        .path = &.{},
        .turn_id = &.{},
        .turn_index = 0,
        .user_message = @constCast("needle"),
    });
    try std.testing.expect(traceContainsPrompt(&trace, "needle"));
    for ([_][]const u8{ "human", "user", "sdk" }) |origin| {
        turns[0].origin = @constCast(origin);
        try std.testing.expect(traceContainsPrompt(&trace, "needle"));
    }
    for ([_][]const u8{ "peer", "system" }) |origin| {
        turns[0].origin = @constCast(origin);
        try std.testing.expect(!traceContainsPrompt(&trace, "needle"));
    }
}

test "cache persistence ignores only expected filesystem failures" {
    const ignored = [_]anyerror{
        error.AccessDenied,
        error.ReadOnlyFileSystem,
        error.NoSpaceLeft,
        error.SymlinkComponent,
        error.LockBusy,
        error.CacheDirectoryUnavailable,
    };
    for (ignored) |failure| try std.testing.expect(isExpectedCachePersistenceFailure(failure));
    const propagated = [_]anyerror{ error.Canceled, error.OutOfMemory, error.Unexpected };
    for (propagated) |failure| {
        try std.testing.expect(!isExpectedCachePersistenceFailure(failure));
    }
}

test "session index entries record the stat of the parsed file handle" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = regression_root ++ ".jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = regression_transcript });
    const Stale = struct {
        fn stat(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            var observed = try std.testing.io.vtable.dirStatFile(ud, dir, name, options);
            if (std.mem.eql(u8, name, path)) observed.size -= 1;
            return observed;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirStatFile = Stale.stat;
    const racing = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var ctx = SessionIndexContext{};
    defer ctx.deinit(allocator);
    try ctx.buckets.append(allocator, .{ .cache_key = @splat(0) });
    var stats = IndexStats{ .root = &.{} };
    try stats.indexFile(racing, tmp.dir, allocator, &ctx, path, .{}, .{}, false);
    try std.testing.expectEqual(1, stats.indexed);
    const transcript_bytes: u64 = regression_transcript.len;
    const entry = ctx.buckets.items[0].index.entries.getPtr(path).?;
    try std.testing.expectEqual(transcript_bytes, entry.file_size);
    var parsed = try loadRelationTrace(io, tmp.dir, allocator, .sessions, path, .{}, .{}, null);
    defer parsed.deinit(allocator);
    const handle_stat = parsed.parsed_file_stat.?;
    try std.testing.expectEqual(transcript_bytes, handle_stat.size);
    const handle_mtime_ns: i128 = handle_stat.mtime.nanoseconds;
    try std.testing.expectEqual(entry.mtime_ns, handle_mtime_ns);
}

test "prompt search excludes Antigravity system wakeups while retaining human messages" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, id_fixture_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = id_fixture_path,
        .data =
        \\{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"[Message] sender=scheduler content=scheduled wakeup"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"awake"}
        \\{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"human request"}
        ,
    });
    var trace = try trace_core.parseSessionTrace(io, tmp.dir, allocator, id_fixture_path, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqual(2, trace.turns.items.len);
    try std.testing.expect(containsIgnoreCase(trace.turns.items[0].user_message, "wakeup"));
    try std.testing.expect(!traceContainsPrompt(&trace, "wakeup"));
    try std.testing.expect(traceContainsPrompt(&trace, "human request"));
}

test "multi-source exact Antigravity target retains verified identity and ancestry" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    try env.put("ANTIGRAVITY_APP_DATA_DIR", ".");
    try tmp.dir.createDirPath(io, "sessions");
    const opts = Options{
        .environment = &env,
        .sources = .{ .codex = true, .antigravity = true },
        .session_id = regression_root,
    };
    try std.testing.expectError(
        error.SessionRootUnavailable,
        resolveTargetPaths(allocator, io, tmp.dir, opts, true),
    );
    try tmp.dir.createDirPath(io, id_fixture_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = id_fixture_path, .data = id_fixture_record });
    var admission = trace_core.Admission{};
    defer admission.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, tmp.dir, opts, true, &admission);
    defer freePaths(allocator, &paths);
    try std.testing.expectEqual(1, paths.items.len);
    try std.testing.expect(admission.antigravity_ancestry == .discovered);
    try std.testing.expectEqualStrings(regression_root, &admission.required_id.?.antigravity);
    try tmp.dir.writeFile(io, .{
        .sub_path = id_fixture_path,
        .data = testSession(regression_root, "2026-11-11T10:00:00Z"),
    });
    try std.testing.expectError(
        error.SessionNotFound,
        trace_core.parseSessionTrace(io, tmp.dir, allocator, paths.items[0], .{
            .admission = &admission,
        }),
    );
}

test "native exact IDs require positive evidence even when canonical layout votes Antigravity" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, id_fixture_dir);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", ".");
    try env.put("ANTIGRAVITY_CONVERSATION_ID", regression_root);
    const selections = [_]Options{
        .{ .source = .antigravity, .session_id = regression_root, .environment = &env },
        .{ .current = true, .environment = &env },
        .{ .root = "brain", .session_id = regression_root },
    };
    const standalone = "brain/" ++ regression_root ++ ".jsonl";
    for ([_][]const u8{ "", "\n", "[]\n", "false\n", "{bad}\n" }) |weak| {
        try tmp.dir.writeFile(io, .{ .sub_path = id_fixture_path, .data = weak });
        var trace = try trace_core.parseSessionTrace(io, tmp.dir, allocator, id_fixture_path, .{});
        defer trace.deinit(allocator);
        try std.testing.expectEqual(trace_core.TraceSource.antigravity, trace.source);
        try std.testing.expect(trace.source_unparsed);
        for (selections) |options| {
            try std.testing.expectError(
                error.SessionNotFound,
                expectTarget(tmp.dir, options, id_fixture_path),
            );
        }
        try tmp.dir.writeFile(io, .{ .sub_path = standalone, .data = id_fixture_record });
        for (selections) |options| try expectTarget(tmp.dir, options, standalone);
        try tmp.dir.deleteFile(io, standalone);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = id_fixture_path, .data = id_fixture_record });
    for (selections) |options| try expectTarget(tmp.dir, options, id_fixture_path);
    var admitted = trace_core.Admission{};
    defer admitted.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, tmp.dir, selections[0], true, &admitted);
    defer freePaths(allocator, &paths);
    const other = "brain/e0000000-0000-4000-8000-000000000002.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = other, .data = id_fixture_record });
    inline for (.{ trace_core.parseSessionTrace, trace_core.parseSessionSummaryTrace }) |parse| {
        try std.testing.expectError(
            error.SessionNotFound,
            parse(io, tmp.dir, allocator, other, .{ .admission = &admitted }),
        );
    }
}

test "explicit roots compare a Claude worker ID with every imported session" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent = "agent-a1b2c3d4e5f600001";
    const relative = regression_root ++ "/subagents/" ++ agent ++ ".jsonl";
    const worker = @embedFile("fixtures/claude/worker/proj/" ++ relative);
    try tmp.dir.createDirPath(io, "sessions/" ++ regression_root ++ "/subagents");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/" ++ relative, .data = worker });
    const wanted = regression_root ++ "/" ++ agent;
    const codex = testSession(wanted, "2026-11-11T10:00:00Z");
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    for ([_]?*const std.process.Environ.Map{ null, &env }) |environment| {
        const options = Options{
            .root = "sessions",
            .session_id = wanted,
            .environment = environment,
        };
        try expectTarget(tmp.dir, options, relative);
        for ([_][]const u8{ "sessions/other.jsonl", "sessions/rollout-import.jsonl" }) |path| {
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = codex });
            try std.testing.expectError(
                error.AmbiguousSessionTarget,
                expectTarget(tmp.dir, options, relative),
            );
            try tmp.dir.deleteFile(io, path);
        }
    }
}

fn swapTranscriptOnReopen(
    _: ?*anyopaque,
    dir: std.Io.Dir,
    name: []const u8,
    options: std.Io.Dir.OpenFileOptions,
) std.Io.File.OpenError!std.Io.File {
    const io = std.testing.io;
    if (std.mem.eql(u8, std.fs.path.basename(name), id_fixture_name)) {
        dir.rename("pending", dir, "ready", io) catch |err| switch (err) {
            error.FileNotFound => dir.rename("ready", dir, name, io) catch return error.Unexpected,
            else => return error.Unexpected,
        };
    }
    return dir.openFile(io, name, options);
}

test "native Antigravity consumers validate the transcript reopened after ID resolution" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, id_fixture_dir);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", ".");
    try env.put("ANTIGRAVITY_CONVERSATION_ID", regression_root);
    var vtable = std.testing.io.vtable.*;
    vtable.dirOpenFile = swapTranscriptOnReopen;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const ag = [_][]const u8{ "--source", "antigravity" };
    const id = ag ++ .{ "--session-id", regression_root };
    const sessions = "{\"dataset\":\"sessions\",\"select\":[\"session_id\"],\"limit\":1," ++
        "\"params\":{\"session_id\":\"" ++ regression_root ++ "\"}}";
    const turns = "{\"dataset\":\"turns\",\"select\":[\"turn_id\"],\"limit\":1}";
    const cases = [_]struct { Command, []const []const u8 }{
        .{ .session_detail, &id },
        .{ .tail, &.{ "--once", "--current" } },
        .{ .tail, &(id ++ .{"--once"}) },
        .{ .find_session, &id },
        .{ .turns, &id },
        .{ .tool_lifecycle, &id },
        .{ .session_graph, &id },
        .{ .session_graph, &(id ++ .{ "--format", "dot" }) },
        .{ .query, &(ag ++ .{ "--spec", sessions }) },
        .{ .query, &(id ++ .{ "--spec", turns }) },
    };
    for (cases) |case| {
        for ([_][]const u8{
            id_fixture_record,
            testSession(regression_root, "2026-11-11T10:00:00Z"),
            testSession("different", "2026-11-11T10:00:00Z"),
            "",
            "false\n",
        }, 0..) |replacement, index| {
            try tmp.dir.writeFile(io, .{ .sub_path = id_fixture_path, .data = id_fixture_record });
            try tmp.dir.writeFile(io, .{
                .sub_path = id_fixture_dir ++ "pending",
                .data = replacement,
            });
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            const result = run(allocator, &env, case[0], case[1], &out.writer, io, tmp.dir, null);
            if (index == 0) {
                try std.testing.expectEqual(0, try result);
                try std.testing.expect(out.written().len > 0);
            } else {
                try std.testing.expectError(error.SessionNotFound, result);
                try std.testing.expectEqual(0, out.written().len);
            }
        }
    }
}

test "a reopened explicit ID target must still match but may change adapter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, id_fixture_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = id_fixture_path, .data = id_fixture_record });
    const selection = Options{ .root = "brain", .session_id = regression_root };
    var admission = trace_core.Admission{};
    defer admission.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, tmp.dir, selection, true, &admission);
    defer freePaths(allocator, &paths);
    const records = [_][]const u8{
        testSession(regression_root, "2026-11-11T10:00:00Z"),
        testSession("other", "2026-11-11T10:00:00Z"),
        "[]\n",
    };
    for (records, 0..) |body, i| {
        try tmp.dir.writeFile(io, .{ .sub_path = id_fixture_path, .data = body });
        const readers = .{ trace_core.parseSessionTrace, trace_core.parseSessionSummaryTrace };
        inline for (readers) |parse| {
            const result = parse(io, tmp.dir, allocator, paths.items[0], .{
                .admission = &admission,
            });
            if (result) |value| {
                var trace = value;
                defer trace.deinit(allocator);
                try std.testing.expectEqual(0, i);
                try std.testing.expectEqualStrings(regression_root, trace.session.session_id.?);
            } else |err| {
                if (i == 0 or err != error.SessionNotFound) return err;
            }
        }
    }
}

const pi_session_fixture = @embedFile("fixtures/pi/session.jsonl");
const pi_replaced_header =
    \\{"type":"session","version":3,"id":"pi-replaced","timestamp":"2026-10-01T10:00:00Z","cwd":"/repo"}
    \\
;

test "tail --current --source all --once and single-source ID reject a replaced Pi header" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_SESSION_DIR", ".");
    try env.put("PI_SESSION_ID", "pi-fixture");
    var vtable = std.testing.io.vtable.*;
    vtable.dirOpenFile = swapTranscriptOnReopen;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const cases = [_][]const []const u8{
        &.{ "--current", "--source", "all", "--once" },
        &.{ "--session-id", "pi-fixture", "--source", "pi", "--once" },
    };
    for (cases) |args| {
        for ([_][]const u8{ pi_session_fixture, pi_replaced_header }, 0..) |replacement, i| {
            try tmp.dir.writeFile(io, .{
                .sub_path = id_fixture_name,
                .data = pi_session_fixture,
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "pending", .data = replacement });
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            const result = run(allocator, &env, .tail, args, &out.writer, io, tmp.dir, null);
            if (i == 0) {
                try std.testing.expectEqual(0, try result);
                try std.testing.expect(std.mem.indexOf(u8, out.written(), "pi-fixture") != null);
            } else {
                try std.testing.expectError(error.SessionNotFound, result);
                try std.testing.expectEqual(0, out.written().len);
            }
        }
    }
}

test "multi-source exact ID binds the admitted Pi session against a replaced header" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "pi");
    try tmp.dir.writeFile(io, .{ .sub_path = "pi/active.jsonl", .data = pi_session_fixture });
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    try env.put("PI_CODING_AGENT_SESSION_DIR", "pi");
    const selection = Options{
        .environment = &env,
        .sources = .{ .codex = true, .pi = true },
        .session_id = "pi-fixture",
    };
    var admission = trace_core.Admission{};
    defer admission.deinit(allocator);
    var paths = try resolveAdmittedTargets(allocator, io, tmp.dir, selection, true, &admission);
    defer freePaths(allocator, &paths);
    try std.testing.expectEqual(1, paths.items.len);
    try std.testing.expectEqualStrings("pi-fixture", admission.required_id.?.any_source);
    const readers = .{ trace_core.parseSessionTrace, trace_core.parseSessionSummaryTrace };
    inline for (readers) |parse| {
        var kept = try parse(io, tmp.dir, allocator, paths.items[0], .{ .admission = &admission });
        defer kept.deinit(allocator);
        try std.testing.expectEqualStrings("pi-fixture", kept.session.session_id.?);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "pi/active.jsonl", .data = pi_replaced_header });
    inline for (readers) |parse| {
        try std.testing.expectError(
            error.SessionNotFound,
            parse(io, tmp.dir, allocator, paths.items[0], .{ .admission = &admission }),
        );
    }
}

test "exact-ID find-session drops the current Pi file alike for one source and several" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "pi");
    try tmp.dir.writeFile(io, .{ .sub_path = "pi/active.jsonl", .data = pi_session_fixture });
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    try env.put("PI_CODING_AGENT_SESSION_DIR", "pi");
    try env.put("PI_SESSION_FILE", "pi/active.jsonl");
    const id = "pi-fixture";
    const one = [_][]const u8{ "--source", "pi", "--session-id", id };
    const several = [_][]const u8{ "--source", "codex", "--source", "pi", "--session-id", id };
    const flag = [_][]const u8{"--exclude-current"};
    const cases = [_][2][]const []const u8{
        .{ &one, &(one ++ flag) },
        .{ &several, &(several ++ flag) },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        _ = try run(allocator, &env, .find_session, case[0], &out.writer, io, tmp.dir, null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), id) != null);
        out.clearRetainingCapacity();
        _ = try run(allocator, &env, .find_session, case[1], &out.writer, io, tmp.dir, null);
        try std.testing.expectEqualStrings("[]\n", out.written());
    }
}

test "native selectors exclude Pi path aliases before identity probes or transcript reads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pi");
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.symLink(io, "pi", "linked", .{ .is_directory = true });
    try tmp.dir.createDirPath(io, "pi/sub");
    try tmp.dir.symLink(io, "pi/sub", "nested", .{ .is_directory = true });
    const file = "pi/active.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "invalid transcript" });
    try tmp.dir.setFilePermissions(io, file, .fromMode(0), .{});
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_SESSION_DIR", "pi");
    try env.put("CODEX_HOME", ".");
    try env.put("SEQ_CACHE_DIR", "cache");
    const root = [_][]const u8{ "--exclude-current", "--root", "pi" };
    const pi = [_][]const u8{ "--exclude-current", "--source", "pi" };
    const exact = [_][]const u8{ "--session-id", "pi-fixture" };
    const direct = [_][]const u8{ "--exclude-current", "--path", file };
    const cases = [_]struct { Command, []const []const u8 }{
        .{ .sessions, &root },
        .{ .sessions, &pi },
        .{ .find_session, &(root ++ .{ "--prompt", "question" }) },
        .{ .find_session, &(pi ++ exact) },
        .{ .find_session, &(pi ++ .{ "--source", "codex" } ++ exact) },
        .{ .turns, &direct },
        .{ .tool_lifecycle, &direct },
        .{ .turns, &(root ++ exact) },
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const aliases = [_][]const u8{
        "linked/active.jsonl",
        "nested/../active.jsonl",
        "PI/ACTIVE.jsonl",
    };
    for (aliases, 0..) |alias, index| {
        _ = tmp.dir.statFile(io, alias, .{}) catch |err| switch (err) {
            error.FileNotFound => if (index == aliases.len - 1) continue else return err,
            else => return err,
        };
        try env.put("PI_SESSION_FILE", alias);
        for (cases) |case| {
            out.clearRetainingCapacity();
            _ = try run(allocator, &env, case[0], case[1], &out.writer, io, tmp.dir, null);
            try std.testing.expectEqualStrings("[]\n", out.written());
        }
    }
    try env.put("PI_SESSION_FILE", file);
    const reverse = [_][]const u8{ "--exclude-current", "--path", "linked/active.jsonl" };
    out.clearRetainingCapacity();
    _ = try run(allocator, &env, .turns, &reverse, &out.writer, io, tmp.dir, null);
    try std.testing.expectEqualStrings("[]\n", out.written());
}

test "SourceSet supports all, repeatable distinct sources, and rejects duplicates" {
    var all: SourceSet = .{};
    try all.add("all", error.DuplicateSourceOption);
    try std.testing.expect(all.isMulti());
    try std.testing.expectEqual(@as(usize, 4), all.count());
    try std.testing.expectError(
        error.DuplicateSourceOption,
        all.add("codex", error.DuplicateSourceOption),
    );
    var pair: SourceSet = .{};
    try pair.add("codex", error.DuplicateSourceOption);
    try std.testing.expect(!pair.isMulti());
    try std.testing.expectEqual(Source.codex, pair.singleSource().?);
    try pair.add("claude-code", error.DuplicateSourceOption);
    try std.testing.expect(pair.isMulti());
    try std.testing.expect(pair.singleSource() == null);
    try std.testing.expectError(
        error.DuplicateSourceOption,
        pair.add("codex", error.DuplicateSourceOption),
    );
}

fn writeWorktreeMultiSourceFixture(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    base: []const u8,
    repo_abs: []const u8,
    cl_id: []const u8,
) !void {
    try dir.createDirPath(io, "repo/.git/worktrees/wt1");
    try dir.createDirPath(io, "wt1");
    const wt_gitdir = try std.fs.path.join(
        allocator,
        &.{ base, "repo", ".git", "worktrees", "wt1" },
    );
    defer allocator.free(wt_gitdir);
    const wt_git = try std.fmt.allocPrint(allocator, "gitdir: {s}\n", .{wt_gitdir});
    defer allocator.free(wt_git);
    try dir.writeFile(io, .{ .sub_path = "wt1/.git", .data = wt_git });
    try dir.writeFile(io, .{
        .sub_path = "repo/.git/worktrees/wt1/commondir",
        .data = "../..\n",
    });
    const wt_abs = try std.fs.path.join(allocator, &.{ base, "wt1" });
    defer allocator.free(wt_abs);
    const wt_git_file = try std.fs.path.join(allocator, &.{ wt_abs, ".git" });
    defer allocator.free(wt_git_file);
    const wt_gitdir_data = try std.fmt.allocPrint(allocator, "{s}\n", .{wt_git_file});
    defer allocator.free(wt_gitdir_data);
    try dir.writeFile(io, .{
        .sub_path = "repo/.git/worktrees/wt1/gitdir",
        .data = wt_gitdir_data,
    });
    try writeMultiSourceTranscriptFixtures(allocator, io, dir, repo_abs, wt_abs, cl_id);
}

fn writeMultiSourceTranscriptFixtures(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    repo_abs: []const u8,
    wt_abs: []const u8,
    cl_id: []const u8,
) !void {
    try dir.createDirPath(io, "codex/sessions/2026/12/19");
    try dir.createDirPath(io, "claude/projects/-wt");
    const cx_root = try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"session_meta\",\"timestamp\":\"2026-12-19T10:00:00Z\"," ++
            "\"payload\":{{\"id\":\"cx-root\",\"cwd\":\"{s}\"}}}}\n" ++
            "{{\"type\":\"event_msg\",\"timestamp\":\"2026-12-19T10:00:01Z\"," ++
            "\"payload\":{{\"type\":\"user_message\",\"message\":\"Fix worktree\"}}}}\n",
        .{repo_abs},
    );
    defer allocator.free(cx_root);
    const cx_worker = try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"session_meta\",\"timestamp\":\"2026-12-19T10:01:00Z\"," ++
            "\"payload\":{{\"id\":\"cx-w\",\"cwd\":\"{s}\"," ++
            "\"source\":{{\"subagent\":{{\"thread_spawn\":" ++
            "{{\"parent_thread_id\":\"cx-root\"}}}}}}}}}}\n",
        .{repo_abs},
    );
    defer allocator.free(cx_worker);
    const cl_rec = try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"user\",\"uuid\":\"u1\",\"parentUuid\":null," ++
            "\"sessionId\":\"{s}\",\"cwd\":\"{s}\"," ++
            "\"timestamp\":\"2026-12-19T10:02:00Z\"," ++
            "\"message\":{{\"role\":\"user\",\"content\":\"Check worktree\"}}}}\n" ++
            "{{\"type\":\"assistant\",\"uuid\":\"a1\",\"parentUuid\":\"u1\"," ++
            "\"sessionId\":\"{s}\",\"cwd\":\"{s}\"," ++
            "\"timestamp\":\"2026-12-19T10:02:01Z\"," ++
            "\"message\":{{\"id\":\"m1\",\"role\":\"assistant\",\"stop_reason\":\"end_turn\"," ++
            "\"content\":[{{\"type\":\"text\",\"text\":\"Done\"}}]}}}}\n",
        .{ cl_id, wt_abs, cl_id, wt_abs },
    );
    defer allocator.free(cl_rec);
    try dir.writeFile(io, .{ .sub_path = "codex/sessions/2026/12/19/root.jsonl", .data = cx_root });
    try dir.writeFile(io, .{ .sub_path = "codex/sessions/2026/12/19/w.jsonl", .data = cx_worker });
    const cl_sub = try std.fmt.allocPrint(allocator, "claude/projects/-wt/{s}.jsonl", .{cl_id});
    defer allocator.free(cl_sub);
    try dir.writeFile(io, .{ .sub_path = cl_sub, .data = cl_rec });
}

test "source bucket owns its prefixes across allocation failures" {
    const Case = struct {
        fn runCase(
            allocator: std.mem.Allocator,
            dir: std.Io.Dir,
            env: *const std.process.Environ.Map,
        ) !void {
            var bucket = (try sourceBucket(
                std.testing.io,
                dir,
                allocator,
                .{ .environment = env },
                .codex,
                null,
            )).?;
            defer bucket.deinit(allocator);
            try std.testing.expectEqual(2, bucket.prefixes.items.len);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", ".");
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        Case.runCase,
        .{ tmp.dir, &env },
    );
}

test "Claude and Antigravity window probes propagate stat cancellation" {
    var table = std.testing.io.vtable.*;
    table.dirStatFile = struct {
        fn cancel(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            return error.Canceled;
        }
    }.cancel;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &table };
    const allocator = std.testing.allocator;
    const dir = std.Io.Dir.cwd();
    const opts = Options{ .since_ms = 1 };
    const claude = buildRootFacts(.claude_code, opts, false);
    const agy = buildRootFacts(.antigravity, opts, false);
    try std.testing.expectError(
        error.Canceled,
        claudePathPassesWindow(allocator, io, dir, regression_parent_path, opts, claude),
    );
    try std.testing.expectError(
        error.Canceled,
        antigravityPathPassesWindow(allocator, io, dir, id_fixture_path, opts, agy),
    );
}

test "Codex window probes propagate stat cancellation" {
    var table = std.testing.io.vtable.*;
    table.dirStatFile = struct {
        fn cancel(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            return error.Canceled;
        }
    }.cancel;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &table };
    const allocator = std.testing.allocator;
    const dir = std.Io.Dir.cwd();
    const rollout = "sessions/rollout-2026-01-01T00-00-00-probe.jsonl";
    try std.testing.expectError(error.Canceled, modifiedMillis(io, dir, rollout));
    try std.testing.expect(try modifiedMillis(std.testing.io, dir, rollout) == null);
    const opts = Options{ .since_ms = 1 };
    const facts = buildRootFacts(.codex, opts, true);
    var paths: std.ArrayList([]u8) = .empty;
    defer freePaths(allocator, &paths);
    try paths.ensureTotalCapacity(allocator, 1);
    paths.appendAssumeCapacity(try allocator.dupe(u8, rollout));
    try std.testing.expectError(
        error.Canceled,
        retainCanonicalRolloutWindow(allocator, io, dir, &paths, opts, facts, null),
    );
    try std.testing.expectEqual(1, paths.items.len);
}

test "coincident Claude and Pi roots share one index and unchanged actions preserve the file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "data/projects";
    try tmp.dir.createDirPath(io, root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SEQ_CACHE_DIR", "cache");
    try env.put("CLAUDE_CONFIG_DIR", "data");
    try env.put("PI_CODING_AGENT_SESSION_DIR", root);
    const sources = [_][]const u8{ "--source", "claude-code", "--source", "pi" };
    const build = [_][]const u8{"build"} ++ sources;
    const options = Options{ .environment = &env, .sources = .{ .claude_code = true, .pi = true } };
    var ctx = try SessionIndexContext.open(io, tmp.dir, allocator, options, null);
    defer ctx.deinit(allocator);
    try std.testing.expectEqual(1, ctx.buckets.items.len);
    const hex = definition_core.cache.keyHex(ctx.buckets.items[0].cache_key);
    const file = try std.fmt.allocPrint(allocator, "cache/index/{s}.bin", .{hex});
    defer allocator.free(file);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try run(allocator, &env, .index, &build, &out.writer, io, tmp.dir, null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, file, .{}));
    const pi = root ++ "/pi.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = pi, .data = pi_session_fixture });
    try tmp.dir.writeFile(io, .{
        .sub_path = root ++ "/" ++ regression_root ++ ".jsonl",
        .data = regression_transcript,
    });
    out.clearRetainingCapacity();
    _ = try run(allocator, &env, .index, &build, &out.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"indexed\":2") != null);
    try setModifiedSeconds(io, tmp.dir, file, 1_600_000_000);
    const before = try tmp.dir.statFile(io, file, .{});
    for ([_][]const []const u8{ &sources, &.{ "--root", root } }) |scope| {
        for ([_][]const u8{ "status", "refresh", "build" }) |action| {
            const args = try std.mem.concat(allocator, []const u8, &.{ &.{action}, scope });
            defer allocator.free(args);
            out.clearRetainingCapacity();
            _ = try run(allocator, &env, .index, args, &out.writer, io, tmp.dir, null);
            const counts = "\"files\":2,\"indexed\":2,\"reused\":2,\"parsed\":0";
            try std.testing.expect(std.mem.indexOf(u8, out.written(), counts) != null);
            const after = try tmp.dir.statFile(io, file, .{});
            try std.testing.expectEqual(before.inode, after.inode);
            try std.testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
        }
    }
    try tmp.dir.deleteFile(io, pi);
    out.clearRetainingCapacity();
    _ = try run(allocator, &env, .index, &build, &out.writer, io, tmp.dir, null);
    var pruned = try SessionIndexContext.open(io, tmp.dir, allocator, options, null);
    defer pruned.deinit(allocator);
    try std.testing.expectEqual(1, pruned.buckets.items[0].index.entries.count());
}

test "index result file counters have fixed unsigned 64-bit width" {
    inline for (.{ "files", "indexed", "reused", "parsed", "failed_files" }) |field| {
        try std.testing.expectEqual(u64, @FieldType(IndexStats, field));
    }
}

test "cold find-session persists parsed transcripts for index status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.writeFile(io, .{
        .sub_path = "sessions/trace.jsonl",
        .data = demanded_query_trace,
    });
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SEQ_CACHE_DIR", "cache");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const find = [_][]const u8{ "--root", "sessions", "--prompt", "question" };
    _ = try run(allocator, &env, .find_session, &find, &out.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "session-1") != null);
    out.clearRetainingCapacity();
    const status = [_][]const u8{ "status", "--root", "sessions" };
    _ = try run(allocator, &env, .index, &status, &out.writer, io, tmp.dir, null);
    const counts = "\"files\":1,\"indexed\":1,\"reused\":1,\"parsed\":0,\"failed_files\":0";
    try std.testing.expect(std.mem.indexOf(u8, out.written(), counts) != null);
}

const legacy_rollout_transcript =
    \\{"id":"old-session","timestamp":"2025-08-01T10:00:00Z","cwd":"/old","model":"gpt-4.1"}
    \\{"timestamp":"2025-08-01T10:00:01Z","role":"user","content":[{"type":"input_text","text":"first"}]}
    \\{"timestamp":"2025-08-01T10:00:02Z","role":"assistant","content":[{"type":"output_text","text":"first answer"}]}
    \\{"timestamp":"2025-08-01T10:01:01Z","role":"user","content":[{"type":"input_text","text":"second"}]}
    \\{"timestamp":"2025-08-01T10:01:02Z","call_id":"old-call","name":"exec_command","arguments":"{\"cmd\":\"pwd\"}"}
    \\{"timestamp":"2025-08-01T10:01:03Z","call_id":"old-call","output":"Process exited with code 0\nOutput:\n/old"}
    \\{"timestamp":"2025-08-01T10:01:04Z","role":"assistant","content":[{"type":"output_text","text":"second answer"}]}
    \\
;

const aborted_rollout_transcript =
    "{\"timestamp\":\"2026-07-26T10:00:00Z\",\"type\":\"session_meta\"," ++
    "\"payload\":{\"id\":\"aborted-session\",\"cwd\":\"/different-repo\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:01Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"task_started\",\"turn_id\":\"turn-1\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:02Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"user_message\",\"message\":\"first\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:03Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"turn_aborted\",\"turn_id\":\"turn-1\"," ++
    "\"reason\":\"interrupted\"}}\n";

const malformed_tail_transcript =
    "{\"timestamp\":\"2026-07-26T10:00:00Z\",\"type\":\"session_meta\"," ++
    "\"payload\":{\"id\":\"malformed-tail\",\"cwd\":\"/different-repo\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:01Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"user_message\",\"message\":\"needle\"}}\n" ++
    "{\"timestamp\":\"2026-07-26T10:00:02Z\",\"type\":\"event_msg\"," ++
    "\"payload\":{\"type\":\"agent_message\",\"message\":\"answer\"}} trailing\n";

fn expectFindSessionWarmingKeepsSessions(
    transcript: []const u8,
    session_id: []const u8,
) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/trace.jsonl", .data = transcript });
    try setModifiedSeconds(io, tmp.dir, "sessions/trace.jsonl", 1_600_000_000);
    var cold: std.Io.Writer.Allocating = .init(allocator);
    defer cold.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const sessions = [_][]const u8{ "--root", "sessions" };
    try env.put("SEQ_CACHE_DIR", "cold-cache");
    _ = try run(allocator, &env, .sessions, &sessions, &cold.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, cold.written(), session_id) != null);
    try env.put("SEQ_CACHE_DIR", "cache");
    const find = [_][]const u8{ "--root", "sessions", "--prompt", "first" };
    _ = try run(allocator, &env, .find_session, &find, &out.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), session_id) != null);
    out.clearRetainingCapacity();
    const status = [_][]const u8{ "status", "--root", "sessions" };
    _ = try run(allocator, &env, .index, &status, &out.writer, io, tmp.dir, null);
    const counts = "\"files\":1,\"indexed\":1,\"reused\":1,\"parsed\":0,\"failed_files\":0";
    try std.testing.expect(std.mem.indexOf(u8, out.written(), counts) != null);
    out.clearRetainingCapacity();
    _ = try run(allocator, &env, .sessions, &sessions, &out.writer, io, tmp.dir, null);
    try std.testing.expectEqualStrings(cold.written(), out.written());
}

test "find-session warming leaves sessions output identical to a cold summary parse" {
    try expectFindSessionWarmingKeepsSessions(legacy_rollout_transcript, "old-session");
    try expectFindSessionWarmingKeepsSessions(aborted_rollout_transcript, "aborted-session");
}

test "find-session --since and session detail use the root timestamp after a late state marker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "sessions/trace.jsonl";
    const stamp = "2026-02-01T00:00:00Z";
    const transcript = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"cx-time\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2025-01-01T00:00:00Z\"," ++
        "\"payload\":{\"type\":\"agent_message\"},\"record_type\":\"state\"}\n" ++
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\"," ++
        "\"timestamp\":\"2025-02-01T00:00:00Z\",\"message\":\"needle\"}," ++
        "\"timestamp\":\"" ++ stamp ++ "\"}\n";
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = transcript });
    try setModifiedSeconds(io, tmp.dir, path, 1_600_000_000);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SEQ_CACHE_DIR", "cache");
    var cold: std.Io.Writer.Allocating = .init(allocator);
    defer cold.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const root = [_][]const u8{ "--root", "sessions" };
    const find = root ++ .{ "--prompt", "needle", "--since", "2026-01-01T00:00:00Z" };
    _ = try run(allocator, &env, .find_session, &find, &cold.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, cold.written(), "cx-time") != null);
    const status = [_][]const u8{"status"} ++ root;
    _ = try run(allocator, &env, .index, &status, &out.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reused\":1") != null);
    out.clearRetainingCapacity();
    _ = try run(allocator, &env, .find_session, &find, &out.writer, io, tmp.dir, null);
    try std.testing.expectEqualStrings(cold.written(), out.written());
    const cases = [_]struct { Command, []const []const u8 }{
        .{ .sessions, &root },
        .{ .session_detail, &.{ "--path", path } },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        _ = try run(allocator, &env, case[0], case[1], &out.writer, io, tmp.dir, null);
        inline for (.{ "start_time", "end_time" }) |field| {
            const expected = "\"" ++ field ++ "\":\"" ++ stamp ++ "\"";
            try std.testing.expect(std.mem.indexOf(u8, out.written(), expected) != null);
        }
    }
}

test "sessions and find-session reject malformed tails and the index never reuses them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.createDirPath(io, "other-repo");
    try tmp.dir.writeFile(io, .{
        .sub_path = "sessions/trace.jsonl",
        .data = malformed_tail_transcript,
    });
    try setModifiedSeconds(io, tmp.dir, "sessions/trace.jsonl", 1_600_000_000);
    const parse = trace_core.parseSessionSummaryTrace;
    var summary = try parse(io, tmp.dir, allocator, "sessions/trace.jsonl", .{});
    defer summary.deinit(allocator);
    try std.testing.expectEqual(1, summary.warnings.items.len);
    try std.testing.expectEqualStrings("2026-07-26T10:00:01Z", summary.session.end_time.?);
    const repo = try tmp.dir.realPathFileAlloc(io, "other-repo", allocator);
    defer allocator.free(repo);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SEQ_CACHE_DIR", "cache");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const common = [_][]const u8{ "--root", "sessions", "--prompt", "needle" };
    const searches = [_][]const []const u8{
        &(common ++ .{ "--repo", repo }),
        &(common ++ .{ "--until", "2025-01-01T00:00:00Z" }),
    };
    const status = [_][]const u8{ "status", "--root", "sessions" };
    const warmers = [_]struct { command: Command, args: []const []const u8 }{
        .{ .command = .index, .args = &.{ "build", "--root", "sessions" } },
        .{ .command = .sessions, .args = &.{ "--root", "sessions" } },
    };
    for (searches) |find| {
        try std.testing.expectError(
            error.PhysicalSourceWarningsPresent,
            run(allocator, &env, .find_session, find, &out.writer, io, tmp.dir, null),
        );
    }
    for (warmers) |warmer| {
        out.clearRetainingCapacity();
        const cmd = warmer.command;
        const result = run(allocator, &env, cmd, warmer.args, &out.writer, io, tmp.dir, null);
        if (warmer.command == .sessions) {
            try std.testing.expectError(error.PhysicalSourceWarningsPresent, result);
        } else {
            _ = try result;
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"indexed\":0") != null);
        }
        out.clearRetainingCapacity();
        _ = try run(allocator, &env, .index, &status, &out.writer, io, tmp.dir, null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reused\":0") != null);
        out.clearRetainingCapacity();
        for (searches) |find| {
            try std.testing.expectError(
                error.PhysicalSourceWarningsPresent,
                run(allocator, &env, .find_session, find, &out.writer, io, tmp.dir, null),
            );
        }
    }
}

test "find-session pruning requires full_warnings_clean even on a fresh summary hit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "legacy.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = legacy_rollout_transcript });
    var ctx = SessionIndexContext{
        .cache_dir = try allocator.dupe(u8, "cache"),
        .require_full_warnings_clean = true,
    };
    defer ctx.deinit(allocator);
    try ctx.buckets.append(allocator, .{ .cache_key = @splat(0) });
    var summary = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, path, .{});
    defer summary.deinit(allocator);
    try std.testing.expect(try ctx.recordTrace(allocator, path, &summary));
    const entry = ctx.buckets.items[0].index.entries.getPtr(path).?;
    try std.testing.expect(!entry.full_warnings_clean);
    const opts = Options{ .since_ms = seq_time.parseIsoTimestampMillis("2026-01-01T00:00:00Z") };
    try std.testing.expect(!try ctx.canSkipFindPath(io, tmp.dir, allocator, path, opts));
    var full = try trace_core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
    defer full.deinit(allocator);
    try ctx.recordCleanFullParse(io, tmp.dir, allocator, path, &full, .{}, opts);
    try std.testing.expect(entry.full_warnings_clean);
    try std.testing.expect(try ctx.canSkipFindPath(io, tmp.dir, allocator, path, opts));
}

test "image-only open turns and closed legacy turns have full-parse cache eligibility" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image =
        \\{"type":"session_meta","payload":{"id":"img"}}
        \\{"type":"event_msg","payload":{"type":"user_message","images":["image"]}}
    ;
    var ctx = SessionIndexContext{};
    defer ctx.deinit(allocator);
    try ctx.buckets.append(allocator, .{ .cache_key = @splat(0) });
    const path = "trace.jsonl";
    for ([_][]const u8{ legacy_rollout_transcript, image }, 0..) |body, index| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = body });
        const stat = try tmp.dir.statFile(io, path, .{});
        const opts = trace_core.TraceParseOptions{ .as_of_ns = stat.mtime.nanoseconds };
        const parse = trace_core.parseSessionSummaryTrace;
        var summary = try parse(io, tmp.dir, allocator, path, opts);
        defer summary.deinit(allocator);
        var full = try trace_core.parseSessionTrace(io, tmp.dir, allocator, path, opts);
        defer full.deinit(allocator);
        const open = index == 1;
        const reason = if (open) "fresh_ongoing_turn" else "synthetic_message_boundary";
        for ([_]trace_core.SessionRecord{ summary.session, full.session }) |session| {
            try std.testing.expectEqual(@as(i64, if (open) 1 else 2), session.turn_count);
            try std.testing.expectEqualStrings(reason, session.status_reason.?);
            try std.testing.expectEqual(open, session.is_ongoing);
        }
        try std.testing.expectEqual(!open, try ctx.recordTrace(allocator, path, &summary));
        try std.testing.expectEqual(!open, ctx.buckets.items[0].index.entries.contains(path));
    }
}

test "query spec repo selects a sibling worktree like the CLI flag" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const repo = try std.fs.path.join(allocator, &.{ base, "repo" });
    defer allocator.free(repo);
    const id = "f1000000-0000-4000-8000-000000000001";
    try writeWorktreeMultiSourceFixture(allocator, io, tmp.dir, base, repo, id);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const query = "{\"dataset\":\"sessions\",\"select\":[\"session_id\"]";
    const spec = query ++ ",\"params\":{\"repo\":\"repo\"}}";
    const root = "claude/projects";
    const cases = [_][]const []const u8{
        &.{ "--root", root, "--spec", spec },
        &.{ "--root", root, "--spec", query ++ "}", "--repo", "repo" },
    };
    for (cases) |args| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        _ = try run(allocator, &env, .query, args, &out.writer, io, tmp.dir, null);
        try std.testing.expectEqualStrings("[{\"session_id\":\"" ++ id ++ "\"}]\n", out.written());
    }
}

test "index build and refresh fail without a cache while status remains read only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_][]const u8{ "build", "refresh" }) |action| {
        const args = [_][]const u8{ action, "--root", "." };
        try std.testing.expectError(
            error.CacheDirectoryUnavailable,
            run(allocator, &env, .index, &args, &out.writer, io, tmp.dir, null),
        );
        try std.testing.expectEqual(0, out.written().len);
    }
    const args = [_][]const u8{ "status", "--root", "." };
    _ = try run(allocator, &env, .index, &args, &out.writer, io, tmp.dir, null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"failed_files\":0") != null);
}

test "index counts failed transcripts and propagates cancellation and allocation failure" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "invalid.jsonl.zst";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "not a zstd frame" });
    var idx = SessionIndexContext{};
    defer idx.deinit(allocator);
    var stats = IndexStats{ .root = &.{} };
    try stats.indexFile(io, tmp.dir, allocator, &idx, path, .{}, .{}, false);
    try std.testing.expectEqual(1, stats.failed_files);
    try std.testing.expectEqual(0, stats.indexed);
    try std.testing.expectEqual(0, stats.parsed);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        stats.indexFile(io, tmp.dir, failing.allocator(), &idx, path, .{}, .{}, false),
    );
    var table = io.vtable.*;
    table.dirOpenFile = struct {
        fn cancel(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
            _: std.Io.Dir.OpenFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            return error.Canceled;
        }
    }.cancel;
    const canceled = std.Io{ .userdata = io.userdata, .vtable = &table };
    try std.testing.expectError(
        error.Canceled,
        stats.indexFile(canceled, tmp.dir, allocator, &idx, path, .{}, .{}, false),
    );
    try std.testing.expectEqual(1, stats.failed_files);
    const stray = "stray.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = stray, .data = "{\"type\":\"paused\"}\n" });
    try stats.indexFile(io, tmp.dir, allocator, &idx, stray, .{}, .{}, false);
    try std.testing.expectEqual(2, stats.failed_files);
}

test "multi-source index, roots-only, exclude-current, and worktree repo matching" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const repo_abs = try std.fs.path.join(allocator, &.{ base, "repo" });
    defer allocator.free(repo_abs);
    const cl_id = "f1000000-0000-4000-8000-000000000001";
    try writeWorktreeMultiSourceFixture(allocator, io, tmp.dir, base, repo_abs, cl_id);
    const cache_dir = try std.fs.path.join(allocator, &.{ base, "cache" });
    defer allocator.free(cache_dir);
    const codex_home = try std.fs.path.join(allocator, &.{ base, "codex" });
    defer allocator.free(codex_home);
    const claude_dir = try std.fs.path.join(allocator, &.{ base, "claude" });
    defer allocator.free(claude_dir);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("SEQ_CACHE_DIR", cache_dir);
    try env.put("CODEX_HOME", codex_home);
    try env.put("CLAUDE_CONFIG_DIR", claude_dir);
    try env.put("CODEX_THREAD_ID", "cx-root");
    try verifyMultiSourceIndexAndQueries(allocator, io, tmp.dir, &env, repo_abs, cl_id);
}

fn verifyMultiSourceIndexAndQueries(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    repo_abs: []const u8,
    cl_id: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try run(
        allocator,
        env,
        .index,
        &.{ "build", "--source", "all" },
        &out.writer,
        io,
        dir,
        null,
    );
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"parsed\":3") != null);
    out.clearRetainingCapacity();
    _ = try run(
        allocator,
        env,
        .index,
        &.{ "status", "--source", "claude-code" },
        &out.writer,
        io,
        dir,
        null,
    );
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reused\":1") != null);
    out.clearRetainingCapacity();
    _ = try run(
        allocator,
        env,
        .sessions,
        &.{ "--source", "all", "--repo", repo_abs, "--roots-only", "--exclude-current" },
        &out.writer,
        io,
        dir,
        null,
    );
    try std.testing.expect(std.mem.indexOf(u8, out.written(), cl_id) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "cx-root") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "cx-w") == null);
    out.clearRetainingCapacity();
    _ = try run(
        allocator,
        env,
        .find_session,
        &.{ "--source", "all", "--repo", repo_abs, "--prompt", "worktree", "--roots-only" },
        &out.writer,
        io,
        dir,
        null,
    );
    try std.testing.expect(std.mem.indexOf(u8, out.written(), cl_id) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "cx-root") != null);
}

test "explicit --path and PI_SESSION_FILE traverse symlinks before parent segments consistently" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b/sub");
    try tmp.dir.symLink(io, "../b/sub", "a/link", .{ .is_directory = true });
    const session_a =
        "{\"type\":\"session\",\"id\":\"pi-a\",\"cwd\":\"/a\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m1\",\"message\":{\"role\":\"user\"," ++
        "\"content\":\"from-a\"}}\n";
    const session_b =
        "{\"type\":\"session\",\"id\":\"pi-b\",\"cwd\":\"/b\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m2\",\"message\":{\"role\":\"user\"," ++
        "\"content\":\"from-b\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "a/active.jsonl", .data = session_a });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/active.jsonl", .data = session_b });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const aliased = try std.fmt.allocPrint(allocator, "{s}/a/link/../active.jsonl", .{base});
    defer allocator.free(aliased);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PI_SESSION_FILE", aliased);
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    _ = try run(
        allocator,
        &env,
        .turns,
        &.{ "--path", aliased, "--exclude-current" },
        &out.writer,
        io,
        tmp.dir,
        null,
    );
    try std.testing.expectEqualStrings("[]\n", out.written());
}

test "Antigravity direct worker targets never open an excluded parent ancestor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "90000000-0000-4000-8000-000000000001";
    const w_id = "90000000-0000-4000-8000-000000000002";
    const p_log = "app/brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const w_log = "app/brain/" ++ w_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const sub_path = "app/brain/" ++ p_id ++ "/.system_generated/subagents/" ++ w_id ++ ".json";
    try tmp.dir.createDirPath(io, "app/brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "app/brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "app/brain/" ++ w_id ++ "/.system_generated/logs");
    const p_data =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-11-10T10:00:00Z\",\"content\":\"parent\"}\n";
    const w_data =
        "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-11-10T10:00:02Z\"," ++
        "\"content\":\"[Message] timestamp=2026-11-10T10:00:02Z sender=" ++ p_id ++
        " priority=MESSAGE_PRIORITY_HIGH content=work\"}\n";
    const s_data = "{\"conversationId\":\"" ++ w_id ++ "\",\"spawnStepIndex\":1}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = p_log, .data = p_data });
    try tmp.dir.writeFile(io, .{ .sub_path = w_log, .data = w_data });
    try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = s_data });
    const p_abs = try tmp.dir.realPathFileAlloc(io, p_log, allocator);
    defer allocator.free(p_abs);
    const w_abs = try tmp.dir.realPathFileAlloc(io, w_log, allocator);
    defer allocator.free(w_abs);
    const Case = struct { key: []const u8, val: []const u8 };
    for ([_]Case{
        .{ .key = "PI_SESSION_FILE", .val = p_abs },
        .{ .key = "ANTIGRAVITY_CONVERSATION_ID", .val = p_id },
    }) |case| {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put(case.key, case.val);
        var admitted: trace_core.Admission = .{};
        defer admitted.deinit(allocator);
        var paths = try resolveAdmittedTargets(
            allocator,
            io,
            tmp.dir,
            .{ .environment = &env, .path = w_abs, .exclude_current = true },
            true,
            &admitted,
        );
        defer freePaths(allocator, &paths);
        var trace = try trace_core.parseSessionSummaryTrace(io, tmp.dir, allocator, w_abs, .{
            .admission = &admitted,
        });
        defer trace.deinit(allocator);
        try std.testing.expect(trace.antigravity_limitations.worker_parent_missing);
        try std.testing.expectEqual(@as(usize, 0), trace.antigravity_discovery.?.ancestry_bytes);
    }
}

test "parallel DiscoveryReads worker init preserves excluded_pi_path and summary_cache" {
    var cache = trace_core.antigravity_discovery.SummaryDbCache{};
    const src = DiscoveryReads{
        .excluded_pi_path = "/tmp/active.jsonl",
        .summary_cache = &cache,
        .bytes = 123,
        .opened = 4,
    };
    const worker = initWorkerDiscoveryReads(&src);
    try std.testing.expectEqualStrings("/tmp/active.jsonl", worker.excluded_pi_path.?);
    try std.testing.expect(worker.summary_cache == &cache);
    try std.testing.expectEqual(@as(usize, 0), worker.bytes);
    try std.testing.expectEqual(@as(usize, 0), worker.opened);
}

test "resolveMultiSourceTargets enforces missing root before merging later source reads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const cl_id = "91000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "claude/projects/-r");
    const claude_line =
        "{\"type\":\"user\",\"uuid\":\"u1\",\"parentUuid\":null,\"sessionId\":\"" ++ cl_id ++
        "\",\"cwd\":\"/r\",\"timestamp\":\"2026-12-19T10:00:00Z\"," ++
        "\"message\":{\"role\":\"user\",\"content\":\"hi\"}}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = "claude/projects/-r/" ++ cl_id ++ ".jsonl",
        .data = claude_line,
    });
    const codex_missing = try std.fs.path.join(allocator, &.{ base, "no-codex" });
    defer allocator.free(codex_missing);
    const claude_dir = try std.fs.path.join(allocator, &.{ base, "claude" });
    defer allocator.free(claude_dir);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("CODEX_HOME", codex_missing);
    try env.put("CLAUDE_CONFIG_DIR", claude_dir);
    var sources = SourceSet{};
    try sources.add("codex", error.DuplicateSourceOption);
    try sources.add("claude-code", error.DuplicateSourceOption);
    var reads = DiscoveryReads{};
    try std.testing.expectError(
        error.SessionRootUnavailable,
        resolveMultiSourceTargets(
            allocator,
            io,
            tmp.dir,
            .{
                .sources = sources,
                .environment = &env,
                .since_ms = 1_766_000_000_000,
                .discovery_reads = &reads,
            },
            false,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), reads.opened);
    try std.testing.expectEqual(@as(usize, 0), reads.bytes);
}
