const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;

// Beyond these GitHub's REST transport requires a clone to guarantee complete data.
// https://docs.github.com/en/rest/gists/gists#truncation
pub const max_files = 300;
pub const max_file_bytes = 10 * 1024 * 1024;
// One full file even at six JSON bytes per input byte, plus room for metadata.
// Operators can budget for larger collections without changing the protocol.
const default_budget_bytes = 64 * 1024 * 1024;
const raw_origin = "https://gist.githubusercontent.com";
pub const request_timeout_ms = 30_000;
pub const max_error_document_bytes = 1024;

pub const help =
    \\ledger gist create --input <request.json> [--format json]
    \\ledger gist read --gist <id|url> [--revision <40-hex-sha>] [--format json]
    \\
    \\Create accepts {"description":"...","files":{"handoff.md":{"content":"..."}}}.
    \\Only those fields are accepted. Creation always sets public=false and
    \\verifies every file at its new revision before reporting success.
    \\Secret gists are unlisted: anyone with the URL can read their contents.
    \\
    \\Read returns complete text at one immutable revision. Without --revision,
    \\the current revision is resolved once, then fetched by SHA.
    \\Up to 300 files, 10 MiB each. A truncated file is fetched anonymously
    \\at the pinned revision. Incomplete file lists and redirects fail.
    \\LEDGER_GIST_MAX_BYTES sets the budget for each JSON document received or
    \\submitted and for aggregate file contents (default 64 MiB, decimal bytes).
    \\
    \\Authentication: LEDGER_GITHUB_TOKEN, then GH_TOKEN, then GITHUB_TOKEN;
    \\empty variables are ignored.
    \\Creation requires a token with permission to create gists. Reading can
    \\be anonymous. Requests use the GitHub API directly.
    \\A failed create can have published a gist. Never retry an uncertain
    \\creation automatically; inspect the reported ID or your GitHub account.
    \\
;

pub const Diagnostics = struct {
    attempted_create: bool = false,
    writing_output: bool = false,
    id: [64]u8 = undefined,
    id_len: u8 = 0,
    revision: ?[40]u8 = null,

    pub fn gistId(self: *const Diagnostics) ?[]const u8 {
        return if (self.id_len == 0) null else self.id[0..self.id_len];
    }

    fn remember(self: *Diagnostics, id: []const u8) void {
        if (!validId(id)) return;
        @memcpy(self.id[0..id.len], id);
        self.id_len = @intCast(id.len);
    }
};

pub const Ref = struct {
    id: []const u8,
    revision: ?[]const u8 = null,
};

pub const Options = union(enum) {
    help,
    create: []const u8,
    read: Ref,
};

pub fn parseArgs(args: []const []const u8) !Options {
    if (args.len == 0 or (args.len == 1 and isHelp(args[0]))) return .help;
    if (args.len == 2 and isHelp(args[1])) return .help;
    const is_create = std.mem.eql(u8, args[0], "create");
    if (!is_create and !std.mem.eql(u8, args[0], "read")) return error.UnknownGistCommand;
    var input: ?[]const u8 = null;
    var gist: ?[]const u8 = null;
    var revision: ?[]const u8 = null;
    var format_seen = false;
    var index: usize = 1;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) return error.MissingGistArgument;
        const flag = args[index];
        const value = args[index + 1];
        if (value.len == 0) return error.MissingGistArgument;
        if (std.mem.eql(u8, flag, "--input") and is_create) {
            if (input != null) return error.DuplicateGistArgument;
            input = value;
        } else if (std.mem.eql(u8, flag, "--gist") and !is_create) {
            if (gist != null) return error.DuplicateGistArgument;
            gist = value;
        } else if (std.mem.eql(u8, flag, "--revision") and !is_create) {
            if (revision != null) return error.DuplicateGistArgument;
            revision = value;
        } else if (std.mem.eql(u8, flag, "--format")) {
            if (format_seen) return error.DuplicateGistArgument;
            if (!std.mem.eql(u8, value, "json")) return error.UnsupportedGistFormat;
            format_seen = true;
        } else return error.UnknownGistArgument;
    }
    if (is_create) return .{ .create = input orelse return error.MissingGistInput };
    var ref = try parseGistRef(gist orelse return error.MissingGistId);
    if (revision) |sha| {
        if (!validRevision(sha)) return error.InvalidGistRevision;
        if (ref.revision) |embedded| {
            if (!std.mem.eql(u8, sha, embedded)) return error.ConflictingGistRevision;
        }
        ref.revision = sha;
    }
    return .{ .read = ref };
}

fn isHelp(value: []const u8) bool {
    return std.mem.eql(u8, value, "--help") or std.mem.eql(u8, value, "-h");
}

pub fn parseGistRef(value: []const u8) !Ref {
    if (validId(value)) return .{ .id = value };
    if (value.len > 512 or std.mem.indexOfAny(u8, value, "\\?# \t\r\n") != null)
        return error.InvalidGistUrl;
    const gist_prefix = "https://gist.github.com/";
    const api_prefix = "https://api.github.com/gists/";
    const api = std.mem.startsWith(u8, value, api_prefix);
    const path = if (api)
        value[api_prefix.len..]
    else if (std.mem.startsWith(u8, value, gist_prefix))
        value[gist_prefix.len..]
    else
        return error.InvalidGistUrl;
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var split = std.mem.splitScalar(u8, path, '/');
    while (split.next()) |part| {
        if (part.len == 0 or count == parts.len) return error.InvalidGistUrl;
        parts[count] = part;
        count += 1;
    }
    const ref: Ref = if (count == 1)
        .{ .id = parts[0] }
    else if (count == 2 and (api or (validId(parts[0]) and validRevision(parts[1]))))
        .{ .id = parts[0], .revision = parts[1] }
    else if (!api and count == 2 and validOwner(parts[0]))
        .{ .id = parts[1] }
    else if (!api and count == 3 and validOwner(parts[0]))
        .{ .id = parts[1], .revision = parts[2] }
    else
        return error.InvalidGistUrl;
    if (!validId(ref.id)) return error.InvalidGistId;
    if (ref.revision) |sha| if (!validRevision(sha)) return error.InvalidGistRevision;
    return ref;
}

fn validId(value: []const u8) bool {
    return value.len >= 5 and value.len <= 64 and lowerHex(value);
}

fn validRevision(value: []const u8) bool {
    return value.len == 40 and lowerHex(value);
}

fn lowerHex(value: []const u8) bool {
    for (value) |byte| if (!(byte >= '0' and byte <= '9') and
        !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

fn validOwner(value: []const u8) bool {
    if (value.len == 0 or value.len > 39) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    return true;
}

fn validateFilename(name: []const u8) !void {
    if (name.len == 0 or name.len > 128 or !std.ascii.isAlphanumeric(name[0]))
        return error.InvalidGistFilename;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and
        byte != '.' and byte != '-' and byte != '_') return error.InvalidGistFilename;
}

fn validateText(value: []const u8, max_bytes: usize) !void {
    if (value.len > max_bytes) return error.GistTextLimitExceeded;
    if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null)
        return error.InvalidGistText;
}

const File = struct { content: []const u8 };
const Create = struct {
    description: []const u8 = "",
    files: std.json.ArrayHashMap(File),
};

fn budgetFromEnvironment(environment: *const std.process.Environ.Map) !usize {
    const value = environment.get("LEDGER_GIST_MAX_BYTES") orelse return default_budget_bytes;
    for (value) |char| if (!std.ascii.isDigit(char)) return error.InvalidGistBudget;
    const bytes = std.fmt.parseInt(usize, value, 10) catch return error.InvalidGistBudget;
    // Keep space for the end-of-input probe and the unlimited sentinel.
    if (bytes == 0 or bytes > std.math.maxInt(usize) - 2) return error.InvalidGistBudget;
    return bytes;
}

pub fn parseCreate(allocator: Allocator, bytes: []const u8) !std.json.Parsed(Create) {
    return parseRequest(allocator, bytes, default_budget_bytes);
}

fn parseRequest(
    allocator: Allocator,
    bytes: []const u8,
    budget_bytes: usize,
) !std.json.Parsed(Create) {
    if (bytes.len > budget_bytes) return error.GistJsonLimitExceeded;
    const parsed = try std.json.parseFromSlice(Create, allocator, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    });
    errdefer parsed.deinit();
    try validateText(parsed.value.description, 2048);
    if (parsed.value.files.map.count() == 0 or parsed.value.files.map.count() > max_files)
        return error.GistFileLimitExceeded;
    // The bounded request JSON is at least as large as all its decoded text.
    var files = parsed.value.files.map.iterator();
    while (files.next()) |entry| {
        try validateFilename(entry.key_ptr.*);
        try validateText(entry.value_ptr.content, max_file_bytes);
    }
    return parsed;
}

fn tokenFromEnvironment(environment: *const std.process.Environ.Map) !?[]const u8 {
    for ([_][]const u8{ "LEDGER_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN" }) |name| {
        const token = environment.get(name) orelse continue;
        if (token.len == 0) continue;
        try validateToken(token);
        return token;
    }
    return null;
}

fn validateToken(token: []const u8) !void {
    if (token.len == 0 or token.len > 4096) return error.InvalidGistToken;
    for (token) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidGistToken;
}

pub fn runCommand(
    io: Io,
    dir: Io.Dir,
    allocator: Allocator,
    environment: *const std.process.Environ.Map,
    args: []const []const u8,
    output: *Writer,
) !u8 {
    var diagnostics: Diagnostics = .{};
    // Validate the entire document before the first write. Once output starts,
    // a failing sink must never receive a second, misleading JSON document.
    run(io, dir, allocator, environment, args, output, &diagnostics) catch |err| {
        if (diagnostics.writing_output and err == error.WriteFailed) return err;
        var buffer: [max_error_document_bytes]u8 = undefined;
        var failure: Writer = .fixed(&buffer);
        try writeError(&failure, err, &diagnostics);
        try output.writeAll(failure.buffered());
        return 2;
    };
    return 0;
}

fn writeError(output: *Writer, err: anyerror, diagnostics: *const Diagnostics) !void {
    const revision: ?[]const u8 = if (diagnostics.revision) |*value| value else null;
    try std.json.Stringify.value(.{
        .schema = "ledger-gist-error/v1",
        .@"error" = @errorName(err),
        .authority_granted = false,
        .attempted_create = diagnostics.attempted_create,
        .gist_id = diagnostics.gistId(),
        .revision = revision,
    }, .{}, output);
    try output.writeByte('\n');
}

pub fn run(
    io: Io,
    dir: Io.Dir,
    allocator: Allocator,
    environment: *const std.process.Environ.Map,
    args: []const []const u8,
    output: *Writer,
    diagnostics: *Diagnostics,
) !void {
    var http: Http = .{};
    return execute(io, dir, allocator, environment, args, http.transport(), output, diagnostics);
}

fn execute(
    io: Io,
    dir: Io.Dir,
    allocator: Allocator,
    environment: *const std.process.Environ.Map,
    args: []const []const u8,
    backend: Transport,
    output: *Writer,
    diagnostics: *Diagnostics,
) !void {
    const options = try parseArgs(args);
    if (options == .help) {
        diagnostics.writing_output = true;
        return output.writeAll(help);
    }
    if (options == .read) {
        diagnostics.remember(options.read.id);
        if (options.read.revision) |sha| diagnostics.revision = sha[0..40].*;
    }
    var transport = backend;
    transport.budget_bytes = try budgetFromEnvironment(environment);
    const token = try tokenFromEnvironment(environment);
    var document = switch (options) {
        .help => unreachable,
        .read => |ref| try read(allocator, io, transport, ref, token, diagnostics),
        .create => |path| created: {
            if (token == null) return error.GistTokenRequired;
            var input = parsed: {
                const bytes = try readRequest(io, dir, allocator, path, transport.budget_bytes);
                defer allocator.free(bytes);
                break :parsed try parseRequest(allocator, bytes, transport.budget_bytes);
            };
            defer input.deinit();
            break :created try create(
                allocator,
                io,
                transport,
                input.value,
                token.?,
                diagnostics,
            );
        },
    };
    defer document.deinit();
    diagnostics.writing_output = true;
    try document.write(allocator, output);
}

fn readRequest(
    io: Io,
    dir: Io.Dir,
    allocator: Allocator,
    path: []const u8,
    budget_bytes: usize,
) ![]u8 {
    return dir.readFileAlloc(io, path, allocator, .limited(budget_bytes + 1)) catch |err|
        return if (err == error.StreamTooLong) error.GistJsonLimitExceeded else err;
}

const RawFile = struct {
    owner: []const u8,
    id: []const u8,
    revision: [40]u8,
    filename: []const u8,
    destination: []u8,
};

const ApiRequest = struct {
    operation: union(enum) { create: []const u8, latest: []const u8, read: Ref, raw: RawFile },
    token: ?[]const u8,
    budget_bytes: usize = default_budget_bytes,

    fn validate(self: ApiRequest) !void {
        if (self.token) |token| try validateToken(token);
        switch (self.operation) {
            .create => |bytes| {
                if (self.token == null) return error.GistTokenRequired;
                if (bytes.len > self.budget_bytes) return error.GistJsonLimitExceeded;
            },
            .raw => |file| {
                if (self.token != null) return error.UnexpectedAuthorization;
                if (!validOwner(file.owner) or !validId(file.id)) return error.InvalidGistUrl;
                if (!validRevision(&file.revision)) return error.InvalidGistRevision;
                try validateFilename(file.filename);
                if (file.destination.len > @min(max_file_bytes, self.budget_bytes))
                    return error.GistTextLimitExceeded;
            },
            .latest => |id| if (!validId(id)) return error.InvalidGistId,
            .read => |ref| {
                if (!validId(ref.id)) return error.InvalidGistId;
                const sha = ref.revision orelse return error.InvalidGistRevision;
                if (!validRevision(sha)) return error.InvalidGistRevision;
            },
        }
    }
};

const Response = struct {
    allocator: Allocator,
    status: u16,
    body: []u8,

    fn deinit(self: *Response) void {
        self.allocator.free(self.body);
        self.* = undefined;
    }
};

const Transport = struct {
    budget_bytes: usize = default_budget_bytes,
    context: *anyopaque,
    request_fn: *const fn (*anyopaque, Allocator, Io, ApiRequest) anyerror!Response,

    fn request(self: Transport, allocator: Allocator, io: Io, value: ApiRequest) !Response {
        var request_value = value;
        request_value.budget_bytes = self.budget_bytes;
        try request_value.validate();
        var response = try self.request_fn(self.context, allocator, io, request_value);
        errdefer response.deinit();
        if (response.body.len > self.budget_bytes) return error.GistJsonLimitExceeded;
        return response;
    }
};

const RemoteFile = struct {
    filename: []const u8,
    size: usize,
    truncated: bool,
    content: []const u8,
    encoding: []const u8 = "utf-8",
};

const Remote = struct {
    id: []const u8,
    public: bool,
    owner: ?struct { login: []const u8 } = null,
    description: ?[]const u8 = null,
    truncated: bool,
    files: std.json.ArrayHashMap(RemoteFile),
};

const Document = struct {
    parsed: std.json.Parsed(Remote),
    revision: [40]u8,

    fn parse(
        allocator: Allocator,
        bytes: []const u8,
        ref: Ref,
        budget_bytes: usize,
    ) !Document {
        if (bytes.len > budget_bytes) return error.GistJsonLimitExceeded;
        const parsed = try std.json.parseFromSlice(Remote, allocator, bytes, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        });
        errdefer parsed.deinit();
        const value = parsed.value;
        if (!std.mem.eql(u8, value.id, ref.id)) return error.GistIdentityMismatch;
        const revision = ref.revision orelse return error.InvalidGistRevision;
        if (!validRevision(revision)) return error.InvalidGistRevision;
        if (value.truncated) return error.GistContentTruncated;
        if (value.files.map.count() == 0 or value.files.map.count() > max_files)
            return error.GistFileLimitExceeded;
        try validateText(value.description orelse "", 2048);
        var remaining = budget_bytes;
        var files = value.files.map.iterator();
        while (files.next()) |entry| {
            try validateFilename(entry.key_ptr.*);
            const file = entry.value_ptr.*;
            if (!std.mem.eql(u8, file.filename, entry.key_ptr.*))
                return error.GistFilenameMismatch;
            if (file.size > @min(remaining, max_file_bytes)) return error.GistTextLimitExceeded;
            remaining -= file.size;
            if (!std.mem.eql(u8, file.encoding, "utf-8")) return error.InvalidGistText;
            try validateText(file.content, max_file_bytes);
            if (file.size < file.content.len or (!file.truncated and file.size != file.content.len))
                return error.GistContentSizeMismatch;
            if (file.truncated) {
                const owner = value.owner orelse return error.GistContentTruncated;
                if (!validOwner(owner.login)) return error.InvalidGistUrl;
            }
        }
        return .{ .parsed = parsed, .revision = revision[0..40].* };
    }

    // Only the pinned response can identify a file. Never follow a returned URL,
    // resolve the tip again, or forward API credentials to the raw content host.
    fn complete(self: *Document, allocator: Allocator, io: Io, transport: Transport) !void {
        const value = self.parsed.value;
        var files = value.files.map.iterator();
        while (files.next()) |entry| {
            const file = entry.value_ptr;
            if (!file.truncated) continue;
            const body = try self.parsed.arena.allocator().alloc(u8, file.size);
            const raw: RawFile = .{
                .owner = value.owner.?.login,
                .id = value.id,
                .revision = self.revision,
                .filename = file.filename,
                .destination = body,
            };
            var response = try fetch(allocator, io, transport, .{ .raw = raw }, null);
            defer response.deinit();
            try validateText(body, max_file_bytes);
            if (!std.mem.startsWith(u8, body, file.content)) return error.GistContentMismatch;
            file.content = body;
            file.truncated = false;
        }
    }

    fn deinit(self: *Document) void {
        self.parsed.deinit();
        self.* = undefined;
    }

    fn matches(self: *const Document, expected: Create) !void {
        const actual = self.parsed.value;
        if (actual.public) return error.GistUnexpectedPublic;
        if (!std.mem.eql(u8, actual.description orelse "", expected.description))
            return error.GistContentMismatch;
        if (actual.files.map.count() != expected.files.map.count())
            return error.GistContentMismatch;
        var files = expected.files.map.iterator();
        while (files.next()) |entry| {
            const file = actual.files.map.get(entry.key_ptr.*) orelse
                return error.GistContentMismatch;
            if (!std.mem.eql(u8, file.content, entry.value_ptr.content))
                return error.GistContentMismatch;
        }
    }

    fn write(self: *const Document, allocator: Allocator, output: *Writer) !void {
        const value = self.parsed.value;
        const url = try std.fmt.allocPrint(allocator, "https://gist.github.com/{s}", .{value.id});
        defer allocator.free(url);
        const revision_url = try apiUrl(allocator, .{
            .operation = .{ .read = .{ .id = value.id, .revision = &self.revision } },
            .token = null,
        });
        defer allocator.free(revision_url);
        try std.json.Stringify.value(.{
            .schema = "ledger-gist/v1",
            .gist_id = value.id,
            .revision = &self.revision,
            .url = url,
            .revision_url = revision_url,
            .public = value.public,
            .description = value.description orelse "",
            .files = OutputFiles{ .files = value.files },
        }, .{}, output);
        try output.writeByte('\n');
    }
};

const OutputFiles = struct {
    files: std.json.ArrayHashMap(RemoteFile),

    pub fn jsonStringify(self: OutputFiles, json: anytype) !void {
        try json.beginObject();
        var files = self.files.map.iterator();
        while (files.next()) |entry| {
            try json.objectField(entry.key_ptr.*);
            try json.write(File{ .content = entry.value_ptr.content });
        }
        try json.endObject();
    }
};

fn read(
    allocator: Allocator,
    io: Io,
    transport: Transport,
    ref: Ref,
    token: ?[]const u8,
    diagnostics: ?*Diagnostics,
) !Document {
    var revision: [40]u8 = undefined;
    if (ref.revision) |sha| {
        if (!validRevision(sha)) return error.InvalidGistRevision;
        revision = sha[0..40].*;
    } else revision = try latestRevision(allocator, io, transport, ref.id, token);
    if (diagnostics) |known| known.revision = revision;
    const pinned: Ref = .{ .id = ref.id, .revision = &revision };
    var document = parsed: {
        var response = try fetch(allocator, io, transport, .{ .read = pinned }, token);
        defer response.deinit();
        break :parsed try Document.parse(allocator, response.body, pinned, transport.budget_bytes);
    };
    errdefer document.deinit();
    try document.complete(allocator, io, transport);
    return document;
}

fn latestRevision(
    allocator: Allocator,
    io: Io,
    transport: Transport,
    id: []const u8,
    token: ?[]const u8,
) ![40]u8 {
    var response = try fetch(allocator, io, transport, .{ .latest = id }, token);
    defer response.deinit();
    const commits = try std.json.parseFromSlice(
        []const struct { version: []const u8 },
        allocator,
        response.body,
        .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" },
    );
    defer commits.deinit();
    if (commits.value.len == 0 or !validRevision(commits.value[0].version))
        return error.InvalidGistRevision;
    return commits.value[0].version[0..40].*;
}

fn fetch(
    allocator: Allocator,
    io: Io,
    transport: Transport,
    operation: @FieldType(ApiRequest, "operation"),
    token: ?[]const u8,
) !Response {
    var response = try transport.request(allocator, io, .{
        .operation = operation,
        .token = token,
    });
    errdefer response.deinit();
    if (response.status != 200) return statusError(response.status);
    return response;
}

fn create(
    allocator: Allocator,
    io: Io,
    transport: Transport,
    input: Create,
    token: []const u8,
    diagnostics: *Diagnostics,
) !Document {
    try post(allocator, io, transport, input, token, diagnostics);
    const ref: Ref = .{ .id = diagnostics.gistId().? };
    var confirmed = read(allocator, io, transport, ref, token, diagnostics) catch
        return error.GistCreatedButUnverified;
    errdefer confirmed.deinit();
    confirmed.matches(input) catch return error.GistCreatedButUnverified;
    return confirmed;
}

fn post(
    allocator: Allocator,
    io: Io,
    transport: Transport,
    input: Create,
    token: []const u8,
    diagnostics: *Diagnostics,
) !void {
    try validateToken(token);
    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .description = input.description,
        .files = input.files,
        .public = false,
    }, .{});
    defer allocator.free(payload);
    if (payload.len > transport.budget_bytes) return error.GistJsonLimitExceeded;
    diagnostics.attempted_create = true;
    var response = transport.request(allocator, io, .{
        .operation = .{ .create = payload },
        .token = token,
    }) catch |err| return if (err == error.GistCreatedButUnverified)
        err
    else
        error.GistCreateOutcomeUnknown;
    defer response.deinit();
    if (response.status != 201) {
        if (response.status >= 400 and response.status < 500) return statusError(response.status);
        return error.GistCreateOutcomeUnknown;
    }
    rememberCreatedId(allocator, response.body, diagnostics) catch
        return error.GistCreatedButUnverified;
}

fn rememberCreatedId(allocator: Allocator, bytes: []const u8, diagnostics: *Diagnostics) !void {
    const parsed = try std.json.parseFromSlice(struct { id: []const u8 }, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    });
    defer parsed.deinit();
    if (!validId(parsed.value.id)) return error.InvalidGistId;
    diagnostics.remember(parsed.value.id);
}

fn statusError(status: u16) anyerror {
    return switch (status) {
        401 => error.GistAuthenticationFailed,
        403 => error.GistAccessDenied,
        404 => error.GistNotFound,
        422 => error.GistRequestRejected,
        429 => error.GistRateLimited,
        else => error.GistHttpError,
    };
}

fn apiUrl(allocator: Allocator, request: ApiRequest) ![]u8 {
    try request.validate();
    return switch (request.operation) {
        .create => allocator.dupe(u8, "https://api.github.com/gists"),
        .raw => |file| std.fmt.allocPrint(
            allocator,
            raw_origin ++ "/{s}/{s}/raw/{s}/{s}",
            .{ file.owner, file.id, file.revision, file.filename },
        ),
        .latest => |id| std.fmt.allocPrint(
            allocator,
            "https://api.github.com/gists/{s}/commits?per_page=1",
            .{id},
        ),
        .read => |ref| std.fmt.allocPrint(
            allocator,
            "https://api.github.com/gists/{s}/{s}",
            .{ ref.id, ref.revision.? },
        ),
    };
}

const Http = struct {
    fn transport(self: *Http) Transport {
        return .{ .context = self, .request_fn = request };
    }

    fn request(_: *anyopaque, allocator: Allocator, io: Io, value: ApiRequest) !Response {
        const url = try apiUrl(allocator, value);
        defer allocator.free(url);
        return exchangeAt(allocator, io, value, try std.Uri.parse(url), request_timeout_ms);
    }

    fn exchangeAt(
        allocator: Allocator,
        io: Io,
        value: ApiRequest,
        uri: std.Uri,
        timeout_ms: u32,
    ) !Response {
        var job: Job = .{ .allocator = allocator, .io = io, .request = value, .uri = uri };
        defer if (job.response) |*response| response.deinit();
        var results: [2]Outcome = undefined;
        var select = Io.Select(Outcome).init(io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.request, Job.run, .{&job});
        try select.concurrent(.timeout, waitTimeout, .{ io, timeout_ms });
        const outcome = select.await() catch |err| {
            select.cancelDiscard();
            return if (job.creation_acknowledged) error.GistCreatedButUnverified else err;
        };
        select.cancelDiscard();
        switch (outcome) {
            .request => |result| result catch |err| {
                return if (job.creation_acknowledged) error.GistCreatedButUnverified else err;
            },
            .timeout => |result| {
                try result;
                if (job.creation_acknowledged) return error.GistCreatedButUnverified;
                return error.GistRequestTimedOut;
            },
        }
        const response = job.response orelse return error.GistResponseMissing;
        job.response = null;
        return response;
    }
};

const Outcome = union(enum) { request: anyerror!void, timeout: Io.Cancelable!void };

fn waitTimeout(io: Io, timeout_ms: u32) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(timeout_ms), .awake);
}

const Job = struct {
    allocator: Allocator,
    io: Io,
    request: ApiRequest,
    uri: std.Uri,
    response: ?Response = null,
    creation_acknowledged: bool = false,

    fn run(self: *Job) !void {
        var client = std.http.Client{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        const bearer = if (self.request.token) |token|
            try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{token})
        else
            null;
        defer if (bearer) |bytes| {
            std.crypto.secureZero(u8, bytes);
            self.allocator.free(bytes);
        };
        const payload: ?[]const u8 = switch (self.request.operation) {
            .create => |bytes| bytes,
            .latest, .read, .raw => null,
        };
        var request = try client.request(if (payload == null) .GET else .POST, self.uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .authorization = if (bearer) |value| .{ .override = value } else .omit,
                .user_agent = .{ .override = "ledger" },
                .content_type = if (payload == null) .omit else .{ .override = "application/json" },
                .accept_encoding = .omit,
            },
            .extra_headers = &.{
                .{ .name = "Accept", .value = "application/vnd.github+json" },
                .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
            },
        });
        defer {
            if (request.connection) |connection| connection.closing = true;
            request.deinit();
        }
        if (payload) |bytes| {
            request.transfer_encoding = .{ .content_length = bytes.len };
            var body = try request.sendBodyUnflushed(&.{});
            try body.writer.writeAll(bytes);
            try body.end();
            try request.connection.?.flush();
        } else try request.sendBodiless();
        var response = try request.receiveHead(&.{});
        self.creation_acknowledged = self.request.operation == .create and
            response.head.status == .created;
        if (response.head.status.class() == .redirect) return error.GistRedirectNotAllowed;
        const status: u16 = @backingInt(response.head.status);
        if (status != 200 and status != 201) {
            self.response = .{
                .allocator = self.allocator,
                .status = status,
                .body = try self.allocator.dupe(u8, ""),
            };
            return;
        }
        if (response.head.content_encoding != .identity) return error.InvalidGistEncoding;
        var transfer: [4096]u8 = undefined;
        const bytes = try receiveBody(self.allocator, response.reader(&transfer), self.request);
        self.response = .{ .allocator = self.allocator, .status = status, .body = bytes };
    }
};

// Stream raw bytes straight into the final, budgeted file allocation. An exact
// length without an end-of-body check would silently accept an oversized reply.
fn receiveBody(allocator: Allocator, reader: *Io.Reader, request: ApiRequest) ![]u8 {
    if (request.operation != .raw) {
        return reader.allocRemaining(allocator, .limited(request.budget_bytes)) catch |err|
            if (err == error.StreamTooLong) error.GistJsonLimitExceeded else err;
    }
    reader.readSliceAll(request.operation.raw.destination) catch |err|
        return if (err == error.EndOfStream) error.GistContentSizeMismatch else err;
    _ = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => return &.{},
        else => return err,
    };
    return error.GistContentSizeMismatch;
}

const test_id = "0123456789abcdef0123456789abcdef";
const test_revision = "0123456789abcdef0123456789abcdef01234567";
const test_commits = "[{\"version\":\"" ++ test_revision ++
    "\",\"url\":\"https://untrusted.invalid\"}]";
const test_input =
    \\{"description":"handoff","files":{"handoff.md":{"content":"Goal\nEvidence\n"}}}
;

fn testResponse(allocator: Allocator, content: []const u8, public: bool, truncated: bool) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .id = test_id,
        .public = public,
        .description = "handoff",
        .truncated = truncated,
        .files = .{ .@"handoff.md" = .{
            .filename = "handoff.md",
            .size = content.len,
            .truncated = truncated,
            .content = content,
            .raw_url = "https://untrusted.invalid/do-not-fetch",
        } },
    }, .{});
}

test "gist request admission excludes public controls paths duplicate fields and invalid text" {
    var accepted = try parseCreate(std.testing.allocator, test_input);
    defer accepted.deinit();
    try std.testing.expectEqualStrings(
        "Goal\nEvidence\n",
        accepted.value.files.map.get("handoff.md").?.content,
    );
    for ([_][]const u8{
        \\{"public":true,"files":{"handoff.md":{"content":"data"}}}
        ,
        \\{"public":false,"files":{"handoff.md":{"content":"data"}}}
        ,
        \\{"files":{"handoff.md":{"content":"data","filename":"other.md"}}}
        ,
        \\{"files":{"handoff.md":{"content":"first"},"handoff.md":{"content":"second"}}}
        ,
        \\{"files":{"../handoff.md":{"content":"data"}}}
        ,
        \\{"files":{"C:\\handoff.md":{"content":"data"}}}
        ,
        \\{"files":{".env":{"content":"data"}}}
        ,
        \\{"files":{"handoff.md":{"content":"\u0000"}}}
        ,
        \\{"files":{}}
        ,
    }) |input| {
        if (parseCreate(std.testing.allocator, input)) |unexpected| {
            unexpected.deinit();
            return error.InvalidGistInputAccepted;
        } else |err| try std.testing.expect(err != error.OutOfMemory);
    }
    try std.testing.expectError(error.InvalidGistText, validateText("\xff", 10));
    const oversized = try std.testing.allocator.alloc(u8, max_file_bytes + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(
        error.GistTextLimitExceeded,
        validateText(oversized, max_file_bytes),
    );
}

test "gist file count follows the complete REST manifest boundary" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 17, max_files - 1, max_files, max_files + 1 }) |count| {
        var output: Writer.Allocating = .init(allocator);
        defer output.deinit();
        const writer = &output.writer;
        try writer.writeAll("{\"files\":{");
        for (0..count) |index| {
            if (index != 0) try writer.writeByte(',');
            try writer.print("\"{d}.txt\":{{\"content\":\"x\"}}", .{index});
        }
        try writer.writeAll("}}");
        if (count > max_files) {
            try std.testing.expectError(
                error.GistFileLimitExceeded,
                parseCreate(allocator, output.written()),
            );
        } else {
            var input = try parseCreate(allocator, output.written());
            defer input.deinit();
            try std.testing.expectEqual(count, input.value.files.map.count());
        }
    }
}

test "gist budget is explicit and independent of file size and encoded JSON limits" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const key = "LEDGER_GIST_MAX_BYTES";
    try std.testing.expectEqual(default_budget_bytes, try budgetFromEnvironment(&env));
    for ([_][]const u8{ "", "0", "-1", "1_000", "+1", "xyz", "18446744073709551616" }) |bad| {
        try env.put(key, bad);
        try std.testing.expectError(error.InvalidGistBudget, budgetFromEnvironment(&env));
    }
    try env.put(key, "134217728");
    try std.testing.expectEqual(128 * 1024 * 1024, try budgetFromEnvironment(&env));
    try env.put(key, "1");
    try std.testing.expectEqual(1, try budgetFromEnvironment(&env));
    const allocator = std.testing.allocator;
    const content = try allocator.alloc(u8, max_file_bytes + 1);
    defer allocator.free(content);
    @memset(content, 'x');
    try validateText(content[0 .. max_file_bytes - 1], max_file_bytes);
    try validateText(content[0..max_file_bytes], max_file_bytes);
    try std.testing.expectError(error.GistTextLimitExceeded, validateText(content, max_file_bytes));
}

test "gist references retain explicit revision and reject alternate authorities" {
    for ([_][]const u8{
        "https://gist.github.com/person/" ++ test_id ++ "/" ++ test_revision,
        "https://gist.github.com/" ++ test_id ++ "/" ++ test_revision,
        "https://api.github.com/gists/" ++ test_id ++ "/" ++ test_revision,
    }) |url| {
        const ref = try parseGistRef(url);
        try std.testing.expectEqualStrings(test_id, ref.id);
        try std.testing.expectEqualStrings(test_revision, ref.revision.?);
    }
    for ([_][]const u8{
        "https://gist.github.com.evil/" ++ test_id,
        "https://gist.github.com@evil/" ++ test_id,
        "http://gist.github.com/person/" ++ test_id,
        "https://gist.github.com/person/" ++ test_id ++ "?x=1",
        "https://api.github.com/repos/" ++ test_id,
        "https://gist.github.com/person/" ++ test_id ++ "/abcd",
        "https://gist.github.com/person/../" ++ test_id,
    }) |url| {
        if (parseGistRef(url)) |_| return error.InvalidGistUrlAccepted else |_| {}
    }
    const pinned = "https://gist.github.com/person/" ++ test_id ++ "/" ++ test_revision;
    try std.testing.expectError(error.ConflictingGistRevision, parseArgs(&.{
        "read", "--gist", pinned, "--revision", "ffffffffffffffffffffffffffffffffffffffff",
    }));
    try std.testing.expectError(error.UnknownGistArgument, parseArgs(&.{
        "create", "--input", "request.json", "--public", "true",
    }));
}

test "gist credentials retain explicit precedence and cannot inject headers" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqual(null, try tokenFromEnvironment(&environment));
    try environment.put("SEQ_GITHUB_TOKEN", "ignored-seq-token");
    try std.testing.expectEqual(null, try tokenFromEnvironment(&environment));
    try environment.put("GITHUB_TOKEN", "synthetic-third");
    try std.testing.expectEqualStrings(
        "synthetic-third",
        (try tokenFromEnvironment(&environment)).?,
    );
    try environment.put("GH_TOKEN", "synthetic-second");
    try std.testing.expectEqualStrings(
        "synthetic-second",
        (try tokenFromEnvironment(&environment)).?,
    );
    try environment.put("LEDGER_GITHUB_TOKEN", "synthetic-first");
    try std.testing.expectEqualStrings(
        "synthetic-first",
        (try tokenFromEnvironment(&environment)).?,
    );
    try environment.put("LEDGER_GITHUB_TOKEN", "bad\r\nX-Leak: injected");
    try std.testing.expectError(error.InvalidGistToken, tokenFromEnvironment(&environment));
}

test "gist credentials treat empty variables as unset so reads stay anonymous" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    for ([_][]const u8{ "LEDGER_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN" }) |name| {
        try environment.put(name, "");
    }
    try std.testing.expectEqual(null, try tokenFromEnvironment(&environment));
    try environment.put("GITHUB_TOKEN", "synthetic-third");
    try std.testing.expectEqualStrings(
        "synthetic-third",
        (try tokenFromEnvironment(&environment)).?,
    );
}

test "gist request files admit exactly the JSON bound and name the excess" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const max_json_bytes = 8 * 1024 * 1024 + 1;
    const exact = try allocator.alloc(u8, max_json_bytes);
    defer allocator.free(exact);
    @memset(exact, ' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "exact.json", .data = exact });
    const bytes = try readRequest(std.testing.io, tmp.dir, allocator, "exact.json", max_json_bytes);
    defer allocator.free(bytes);
    try std.testing.expectEqual(max_json_bytes, bytes.len);
    try std.testing.expectError(
        error.GistJsonLimitExceeded,
        readRequest(std.testing.io, tmp.dir, allocator, "exact.json", max_json_bytes - 1),
    );
    const excess = try allocator.alloc(u8, max_json_bytes + 1);
    defer allocator.free(excess);
    @memset(excess, ' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "excess.json", .data = excess });
    try std.testing.expectError(
        error.GistJsonLimitExceeded,
        readRequest(std.testing.io, tmp.dir, allocator, "excess.json", max_json_bytes),
    );
}

const MockReply = struct {
    operation: enum { create, latest, revision, raw },
    status: u16 = 200,
    body: []const u8 = "",
    fail: bool = false,
};

const Mock = struct {
    replies: []const MockReply,
    calls: usize = 0,

    fn transport(self: *Mock) Transport {
        return .{ .context = self, .request_fn = request };
    }

    fn request(context: *anyopaque, allocator: Allocator, _: Io, value: ApiRequest) !Response {
        const self: *Mock = @ptrCast(@alignCast(context));
        if (self.calls >= self.replies.len) return error.UnexpectedRequest;
        const reply = self.replies[self.calls];
        self.calls += 1;
        switch (reply.operation) {
            .create => {
                try std.testing.expect(value.operation == .create);
                var parsed = try std.json.parseFromSlice(
                    std.json.Value,
                    allocator,
                    value.operation.create,
                    .{},
                );
                defer parsed.deinit();
                try std.testing.expectEqual(false, parsed.value.object.get("public").?.bool);
            },
            .latest => {
                try std.testing.expect(value.operation == .latest);
                try std.testing.expectEqualStrings(test_id, value.operation.latest);
            },
            .raw => {
                try std.testing.expect(value.operation == .raw);
                try std.testing.expect(value.token == null);
                const file = value.operation.raw;
                try std.testing.expectEqualStrings(test_revision, &file.revision);
                try std.testing.expectEqualStrings(test_id, file.id);
                if (reply.status == 200 and !reply.fail) {
                    var reader = Io.Reader.fixed(reply.body);
                    return .{
                        .allocator = allocator,
                        .status = reply.status,
                        .body = try receiveBody(allocator, &reader, value),
                    };
                }
            },
            .revision => {
                try std.testing.expect(value.operation == .read);
                try std.testing.expectEqualStrings(test_id, value.operation.read.id);
                try std.testing.expectEqualStrings(test_revision, value.operation.read.revision.?);
            },
        }
        if (reply.fail) return error.ConnectionLost;
        return .{
            .allocator = allocator,
            .status = reply.status,
            .body = try allocator.dupe(u8, reply.body),
        };
    }
};

fn testPartial(owner: []const u8, prefix: []const u8, size: usize) ![]u8 {
    return std.json.Stringify.valueAlloc(std.testing.allocator, .{
        .id = test_id,
        .public = false,
        .description = "handoff",
        .truncated = false,
        .owner = .{ .login = owner },
        .files = .{ .@"handoff.md" = .{
            .filename = "handoff.md",
            .size = size,
            .truncated = true,
            .content = prefix,
            .raw_url = "https://untrusted.invalid/do-not-fetch",
        } },
    }, .{});
}

test "gist verifies a large create from a pinned raw file and never repeats the post" {
    const allocator = std.testing.allocator;
    const content = try allocator.alloc(u8, 8 * 1024 * 1024 + 1);
    defer allocator.free(content);
    @memset(content, 'x');
    const input_json = try std.json.Stringify.valueAlloc(allocator, .{
        .description = "handoff",
        .files = .{ .@"handoff.md" = File{ .content = content } },
    }, .{});
    defer allocator.free(input_json);
    var input = try parseCreate(allocator, input_json);
    defer input.deinit();
    const manifest = try testPartial("owner", content[0..512], content.len);
    defer allocator.free(manifest);
    for ([_]bool{ true, false }) |matches| {
        if (!matches) content[content.len - 1] = 'y';
        var mock: Mock = .{ .replies = &.{
            .{ .operation = .create, .status = 201, .body = manifest },
            .{ .operation = .latest, .body = test_commits },
            .{ .operation = .revision, .body = manifest },
            .{ .operation = .raw, .body = content },
        } };
        var diagnostics: Diagnostics = .{};
        const result = create(
            allocator,
            std.testing.io,
            mock.transport(),
            input.value,
            "synthetic-token",
            &diagnostics,
        );
        if (matches) {
            var document = try result;
            defer document.deinit();
            const file = document.parsed.value.files.map.get("handoff.md").?;
            try std.testing.expectEqualStrings(content, file.content);
        } else try std.testing.expectError(error.GistCreatedButUnverified, result);
        try std.testing.expectEqualStrings(test_id, diagnostics.gistId().?);
        try std.testing.expectEqualStrings(test_revision, &diagnostics.revision.?);
        try std.testing.expectEqual(@as(usize, 4), mock.calls);
    }
}

test "gist refuses raw errors and mismatches without emitting partial contents" {
    const allocator = std.testing.allocator;
    const manifest = try testPartial("owner", "abc", 4);
    defer allocator.free(manifest);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    const Case = struct { body: []const u8, status: u16 = 200, err: anyerror };
    for ([_]Case{
        .{ .body = "abc", .err = error.GistContentSizeMismatch },
        .{ .body = "abcde", .err = error.GistContentSizeMismatch },
        .{ .body = "xbcd", .err = error.GistContentMismatch },
        .{ .body = "abc\xff", .err = error.InvalidGistText },
        .{ .body = "abc\x00", .err = error.InvalidGistText },
        .{ .body = "abcd", .status = 404, .err = error.GistNotFound },
    }) |case| {
        var mock: Mock = .{ .replies = &.{
            .{ .operation = .revision, .body = manifest },
            .{ .operation = .raw, .body = case.body, .status = case.status },
        } };
        var diagnostics: Diagnostics = .{};
        var output: Writer.Allocating = .init(allocator);
        defer output.deinit();
        try std.testing.expectError(case.err, execute(
            std.testing.io,
            Io.Dir.cwd(),
            allocator,
            &env,
            &.{ "read", "--gist", test_id, "--revision", test_revision },
            mock.transport(),
            &output.writer,
            &diagnostics,
        ));
        try std.testing.expectEqual(@as(usize, 2), mock.calls);
        try std.testing.expectEqual(@as(usize, 0), output.written().len);
        try std.testing.expectEqualStrings(test_revision, &diagnostics.revision.?);
    }
}

test "gist checks all declared sizes and path components before issuing any raw read" {
    const allocator = std.testing.allocator;
    const ref: Ref = .{ .id = test_id, .revision = test_revision };
    const Case = struct { owner: []const u8, size: usize, err: anyerror };
    for ([_]Case{
        .{ .owner = "owner/../other", .size = 10, .err = error.InvalidGistUrl },
        .{ .owner = "owner", .size = max_file_bytes + 1, .err = error.GistTextLimitExceeded },
        .{ .owner = "owner", .size = 1, .err = error.GistContentSizeMismatch },
    }) |case| {
        const body = try testPartial(case.owner, "abc", case.size);
        defer allocator.free(body);
        var mock: Mock = .{ .replies = &.{.{ .operation = .revision, .body = body }} };
        const result = read(allocator, std.testing.io, mock.transport(), ref, null, null);
        try std.testing.expectError(case.err, result);
        try std.testing.expectEqual(@as(usize, 1), mock.calls);
    }
    const mixed =
        \\{"id":"0123456789abcdef0123456789abcdef","owner":{"login":"owner"},
        \\"public":false,"truncated":false,"files":{
        \\"handoff.md":{"filename":"handoff.md","truncated":true,"size":4096,"content":"x"},
        \\"b.txt":{"filename":"b.txt","truncated":false,"size":1,"content":"y"}}}
    ;
    var content: [4096]u8 = @splat('x');
    content[4095] = 'z';
    for ([_]usize{ 4096, 4097, 4098 }) |budget| {
        var mock: Mock = .{ .replies = &.{
            .{ .operation = .revision, .body = mixed },
            .{ .operation = .raw, .body = &content },
        } };
        var transport = mock.transport();
        transport.budget_bytes = budget;
        const result = read(allocator, std.testing.io, transport, ref, null, null);
        if (budget < 4097) {
            try std.testing.expectError(error.GistTextLimitExceeded, result);
            try std.testing.expectEqual(@as(usize, 1), mock.calls);
        } else {
            var doc = try result;
            defer doc.deinit();
            const files = doc.parsed.value.files.map;
            try std.testing.expectEqualStrings(&content, files.get("handoff.md").?.content);
            try std.testing.expectEqualStrings("y", files.get("b.txt").?.content);
            try std.testing.expectEqual(@as(usize, 2), mock.calls);
        }
    }
}

test "gist create verifies secret content with an immutable read before success" {
    const allocator = std.testing.allocator;
    const body = try testResponse(allocator, "Goal\nEvidence\n", false, false);
    defer allocator.free(body);
    var input = try parseCreate(allocator, test_input);
    defer input.deinit();
    var mock: Mock = .{ .replies = &.{
        .{ .operation = .create, .status = 201, .body = body },
        .{ .operation = .latest, .body = test_commits },
        .{ .operation = .revision, .body = body },
    } };
    var diagnostics: Diagnostics = .{};
    var document = try create(
        allocator,
        std.testing.io,
        mock.transport(),
        input.value,
        "synthetic-token",
        &diagnostics,
    );
    defer document.deinit();
    try std.testing.expectEqual(@as(usize, 3), mock.calls);
    try std.testing.expectEqualStrings(test_id, diagnostics.gistId().?);
    try std.testing.expectEqualStrings(test_revision, &diagnostics.revision.?);
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    try document.write(allocator, &output.writer);
    var decoded = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings(
        "ledger-gist/v1",
        decoded.value.object.get("schema").?.string,
    );
    try std.testing.expectEqualStrings(
        test_revision,
        decoded.value.object.get("revision").?.string,
    );
    try std.testing.expectEqualStrings(
        "https://api.github.com/gists/" ++ test_id ++ "/" ++ test_revision,
        decoded.value.object.get("revision_url").?.string,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "raw_url") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "synthetic-token") == null);
}

test "gist read resolves latest once then ignores untrusted raw URLs" {
    const allocator = std.testing.allocator;
    const body = try testResponse(allocator, "Goal\nEvidence\n", false, false);
    defer allocator.free(body);
    var mock: Mock = .{ .replies = &.{
        .{ .operation = .latest, .body = test_commits },
        .{ .operation = .revision, .body = body },
    } };
    var document = try read(allocator, std.testing.io, mock.transport(), .{
        .id = test_id,
    }, null, null);
    defer document.deinit();
    try std.testing.expectEqual(@as(usize, 2), mock.calls);
    try std.testing.expectEqualStrings(test_revision, &document.revision);
}

test "gist creation uncertainty and failed verification preserve recovery without replay" {
    const allocator = std.testing.allocator;
    var input = try parseCreate(allocator, test_input);
    defer input.deinit();
    var lost: Mock = .{ .replies = &.{.{ .operation = .create, .fail = true }} };
    var unknown: Diagnostics = .{};
    try std.testing.expectError(error.GistCreateOutcomeUnknown, create(
        allocator,
        std.testing.io,
        lost.transport(),
        input.value,
        "synthetic-token",
        &unknown,
    ));
    try std.testing.expectEqual(@as(usize, 1), lost.calls);
    try std.testing.expect(unknown.attempted_create);
    try std.testing.expect(unknown.gistId() == null);
    const initial = try testResponse(allocator, "Goal\nEvidence\n", false, false);
    defer allocator.free(initial);
    const changed = try testResponse(allocator, "changed", false, false);
    defer allocator.free(changed);
    const public = try testResponse(allocator, "Goal\nEvidence\n", true, false);
    defer allocator.free(public);
    const truncated = try testResponse(allocator, "Goal\nEvidence\n", false, true);
    defer allocator.free(truncated);
    for ([_][]const u8{ changed, public, truncated }) |body| {
        var mock: Mock = .{ .replies = &.{
            .{ .operation = .create, .status = 201, .body = initial },
            .{ .operation = .latest, .body = test_commits },
            .{ .operation = .revision, .body = body },
        } };
        var diagnostics: Diagnostics = .{};
        try std.testing.expectError(error.GistCreatedButUnverified, create(
            allocator,
            std.testing.io,
            mock.transport(),
            input.value,
            "synthetic-token",
            &diagnostics,
        ));
        try std.testing.expectEqual(@as(usize, 3), mock.calls);
        try std.testing.expectEqualStrings(test_id, diagnostics.gistId().?);
        try std.testing.expectEqualStrings(test_revision, &diagnostics.revision.?);
    }
}

test "gist read rejects truncation instead of presenting an incomplete document" {
    const allocator = std.testing.allocator;
    const body = try testResponse(allocator, "Goal\nEvidence\n", false, true);
    defer allocator.free(body);
    var mock: Mock = .{ .replies = &.{.{ .operation = .revision, .body = body }} };
    try std.testing.expectError(error.GistContentTruncated, read(
        allocator,
        std.testing.io,
        mock.transport(),
        .{ .id = test_id, .revision = test_revision },
        null,
        null,
    ));
    try std.testing.expectEqual(@as(usize, 1), mock.calls);
}

test "gist read failures report the requested id and resolved revision" {
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    var mock: Mock = .{ .replies = &.{
        .{ .operation = .latest, .body = test_commits },
        .{ .operation = .revision, .status = 404 },
    } };
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(error.GistNotFound, execute(
        std.testing.io,
        Io.Dir.cwd(),
        allocator,
        &environment,
        &.{ "read", "--gist", test_id },
        mock.transport(),
        &output.writer,
        &diagnostics,
    ));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expect(!diagnostics.attempted_create);
    try std.testing.expectEqualStrings(test_id, diagnostics.gistId().?);
    try std.testing.expectEqualStrings(test_revision, &diagnostics.revision.?);
}

test "gist read failures before any request keep the admitted id and revision" {
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    try environment.put("GH_TOKEN", "bad token");
    var mock: Mock = .{ .replies = &.{} };
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(error.InvalidGistToken, execute(
        std.testing.io,
        Io.Dir.cwd(),
        allocator,
        &environment,
        &.{ "read", "--gist", test_id, "--revision", test_revision },
        mock.transport(),
        &output.writer,
        &diagnostics,
    ));
    try std.testing.expectEqual(@as(usize, 0), mock.calls);
    try std.testing.expectEqualStrings(test_id, diagnostics.gistId().?);
    try std.testing.expectEqualStrings(test_revision, &diagnostics.revision.?);
}

test "gist errors stay structured when allocation fails" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var output: Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectEqual(@as(u8, 2), try runCommand(
        std.testing.io,
        Io.Dir.cwd(),
        failing.allocator(),
        &environment,
        &.{ "read", "--gist", test_id },
        &output.writer,
    ));
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.written(),
        .{},
    );
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("ledger-gist-error/v1", object.get("schema").?.string);
    try std.testing.expectEqualStrings("OutOfMemory", object.get("error").?.string);
    try std.testing.expectEqualStrings(test_id, object.get("gist_id").?.string);
}

test "gist error documents fit their fixed bound at maximum identifier size" {
    var diagnostics: Diagnostics = .{ .attempted_create = true };
    const longest_id: [64]u8 = @splat('a');
    diagnostics.remember(&longest_id);
    diagnostics.revision = test_revision.*;
    var buffer: [max_error_document_bytes]u8 = undefined;
    var output: Writer = .fixed(&buffer);
    try writeError(&output, error.GistCreatedButUnverified, &diagnostics);
    try std.testing.expect(output.buffered().len < max_error_document_bytes / 2);
}

const HttpFixture = struct {
    server: Io.net.Server,
    replies: []const MockReply,
    calls: std.atomic.Value(usize) = .init(0),
    wire: ?[]const u8 = null,
    stall: bool = false,
    authorization: ?[]const u8 = "Bearer synthetic-token",

    fn open(replies: []const MockReply) !HttpFixture {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{
            .server = try address.listen(std.testing.io, .{ .mode = .stream, .protocol = .tcp }),
            .replies = replies,
        };
    }

    fn transport(self: *HttpFixture) Transport {
        return .{ .context = self, .request_fn = request };
    }

    fn request(context: *anyopaque, allocator: Allocator, io: Io, value: ApiRequest) !Response {
        const self: *HttpFixture = @ptrCast(@alignCast(context));
        const canonical = try apiUrl(allocator, value);
        defer allocator.free(canonical);
        const origin = if (value.operation == .raw) raw_origin else "https://api.github.com";
        try std.testing.expect(std.mem.startsWith(u8, canonical, origin));
        var buffer: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}{s}", .{
            self.server.socket.address.getPort(), canonical[origin.len..],
        });
        return Http.exchangeAt(allocator, io, value, try std.Uri.parse(url), 1_000);
    }

    fn serve(self: *HttpFixture) !void {
        for (self.replies) |reply| {
            const stream = try self.server.accept(std.testing.io);
            defer stream.close(std.testing.io);
            var input: [4096]u8 = undefined;
            var output: [4096]u8 = undefined;
            var reader = stream.reader(std.testing.io, &input);
            var writer = stream.writer(std.testing.io, &output);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var incoming = try server.receiveHead();
            _ = self.calls.fetchAdd(1, .monotonic);
            try std.testing.expectEqual(
                if (reply.operation == .create) std.http.Method.POST else .GET,
                incoming.head.method,
            );
            const target = switch (reply.operation) {
                .create => "/gists",
                .latest => "/gists/" ++ test_id ++ "/commits?per_page=1",
                .revision => "/gists/" ++ test_id ++ "/" ++ test_revision,
                .raw => "/owner/" ++ test_id ++ "/raw/" ++ test_revision ++ "/handoff.md",
            };
            try std.testing.expectEqualStrings(target, incoming.head.target);
            var headers = incoming.iterateHeaders();
            const auth = if (reply.operation == .raw) null else self.authorization;
            var authorization_count: usize = 0;
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                    authorization_count += 1;
                    const expected = auth orelse return error.UnexpectedAuthorization;
                    try std.testing.expectEqualStrings(expected, header.value);
                }
            }
            try std.testing.expectEqual(
                @as(usize, if (auth == null) 0 else 1),
                authorization_count,
            );
            const body_reader = incoming.server.reader.bodyReader(
                &.{},
                incoming.head.transfer_encoding,
                incoming.head.content_length orelse 0,
            );
            const payload = try body_reader.allocRemaining(
                std.testing.allocator,
                .limited(default_budget_bytes),
            );
            defer std.testing.allocator.free(payload);
            if (reply.operation == .create) {
                var parsed = try std.json.parseFromSlice(
                    std.json.Value,
                    std.testing.allocator,
                    payload,
                    .{},
                );
                defer parsed.deinit();
                try std.testing.expectEqual(false, parsed.value.object.get("public").?.bool);
                const file = parsed.value.object.get("files").?.object.get("handoff.md").?;
                const sent = file.object.get("content").?.string;
                try std.testing.expectEqualStrings("Goal\nEvidence\n", sent);
            }
            if (reply.fail) return;
            if (self.wire) |wire| {
                try writer.interface.writeAll(wire);
                try writer.interface.flush();
            } else try incoming.respond(reply.body, .{
                .status = @fromBackingInt(@intCast(reply.status)),
            });
            if (self.stall) try std.testing.io.sleep(.fromSeconds(10), .awake);
        }
    }
};

test "native HTTP authenticates only the API and streams a revision-pinned raw file" {
    const allocator = std.testing.allocator;
    const content = try allocator.alloc(u8, 1024 * 1024 + 37);
    defer allocator.free(content);
    @memset(content, 'x');
    content[content.len - 1] = 'z';
    const manifest = try testPartial("owner", content[0..1024], content.len);
    defer allocator.free(manifest);
    var fixture = try HttpFixture.open(&.{
        .{ .operation = .latest, .body = test_commits },
        .{ .operation = .revision, .body = manifest },
        .{ .operation = .raw, .body = content },
    });
    defer fixture.server.deinit(std.testing.io);
    var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
    defer _ = worker.cancel(std.testing.io) catch null;
    var document = try read(
        allocator,
        std.testing.io,
        fixture.transport(),
        .{ .id = test_id },
        "synthetic-token",
        null,
    );
    defer document.deinit();
    try worker.await(std.testing.io);
    try std.testing.expectEqual(@as(usize, 3), fixture.calls.load(.monotonic));
    const file = document.parsed.value.files.map.get("handoff.md").?;
    try std.testing.expectEqualStrings(content, file.content);
    try std.testing.expectEqualStrings(test_revision, &document.revision);
}

test "native HTTP creates secret payload and reads exact revision without external commands" {
    const allocator = std.testing.allocator;
    const body = try testResponse(allocator, "Goal\nEvidence\n", false, false);
    defer allocator.free(body);
    var fixture = try HttpFixture.open(&.{
        .{ .operation = .create, .status = 201, .body = body },
        .{ .operation = .latest, .body = test_commits },
        .{ .operation = .revision, .body = body },
    });
    defer fixture.server.deinit(std.testing.io);
    var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
    defer _ = worker.cancel(std.testing.io) catch null;
    var input = try parseCreate(allocator, test_input);
    defer input.deinit();
    var diagnostics: Diagnostics = .{};
    var document = try create(
        allocator,
        std.testing.io,
        fixture.transport(),
        input.value,
        "synthetic-token",
        &diagnostics,
    );
    defer document.deinit();
    try worker.await(std.testing.io);
    try std.testing.expectEqual(@as(usize, 3), fixture.calls.load(.monotonic));
    try std.testing.expectEqualStrings(test_revision, &document.revision);
}

test "native HTTP rejects redirects without following locations or waiting for response body" {
    var fixture = try HttpFixture.open(&.{.{ .operation = .revision }});
    defer fixture.server.deinit(std.testing.io);
    fixture.wire = "HTTP/1.1 302 Found\r\n" ++
        "Location: https://untrusted.invalid/steal\r\nContent-Length: 1000\r\n\r\n";
    fixture.stall = true;
    var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
    defer _ = worker.cancel(std.testing.io) catch null;
    try std.testing.expectError(error.GistRedirectNotAllowed, read(
        std.testing.allocator,
        std.testing.io,
        fixture.transport(),
        .{ .id = test_id, .revision = test_revision },
        "synthetic-token",
        null,
    ));
    try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.monotonic));
}

test "native HTTP never replays a create after lost response" {
    var fixture = try HttpFixture.open(&.{.{ .operation = .create, .fail = true }});
    defer fixture.server.deinit(std.testing.io);
    var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
    defer _ = worker.cancel(std.testing.io) catch null;
    var input = try parseCreate(std.testing.allocator, test_input);
    defer input.deinit();
    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(error.GistCreateOutcomeUnknown, create(
        std.testing.allocator,
        std.testing.io,
        fixture.transport(),
        input.value,
        "synthetic-token",
        &diagnostics,
    ));
    try worker.await(std.testing.io);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.monotonic));
}

test "native HTTP preserves acknowledged creation when its response body is lost" {
    for ([_]bool{ false, true }) |stall| {
        var fixture = try HttpFixture.open(&.{.{ .operation = .create }});
        defer fixture.server.deinit(std.testing.io);
        fixture.wire = "HTTP/1.1 201 Created\r\nContent-Length: 1000\r\n\r\n{";
        fixture.stall = stall;
        var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
        defer _ = worker.cancel(std.testing.io) catch null;
        var input = try parseCreate(std.testing.allocator, test_input);
        defer input.deinit();
        var diagnostics: Diagnostics = .{};
        try std.testing.expectError(error.GistCreatedButUnverified, create(
            std.testing.allocator,
            std.testing.io,
            fixture.transport(),
            input.value,
            "synthetic-token",
            &diagnostics,
        ));
        if (!stall) try worker.await(std.testing.io);
        try std.testing.expect(diagnostics.attempted_create);
        try std.testing.expect(diagnostics.gistId() == null);
        try std.testing.expect(diagnostics.revision == null);
        try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.monotonic));
    }
}

test "gist command stages no output or network publication for rejected input" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "request.json",
        .data =
        \\{"public":true,"files":{"handoff.md":{"content":"must not publish"}}}
        ,
    });
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    try environment.put("LEDGER_GITHUB_TOKEN", "synthetic-token");
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(error.UnknownField, run(
        std.testing.io,
        tmp.dir,
        allocator,
        &environment,
        &.{ "create", "--input", "request.json" },
        &output.writer,
        &diagnostics,
    ));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expect(!diagnostics.attempted_create);
}

test "gist command errors distinguish transport from local storage" {
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.testing.expectEqual(@as(u8, 2), try runCommand(
        std.testing.io,
        Io.Dir.cwd(),
        allocator,
        &environment,
        &.{ "create", "--input", "not-read.json" },
        &output.writer,
    ));
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("ledger-gist-error/v1", object.get("schema").?.string);
    try std.testing.expectEqualStrings("GistTokenRequired", object.get("error").?.string);
    try std.testing.expect(!object.get("authority_granted").?.bool);
    try std.testing.expect(!object.get("attempted_create").?.bool);
    try std.testing.expect(object.get("gist_id").? == .null);
    try std.testing.expect(object.get("revision").? == .null);
    try std.testing.expect(!object.contains("storage_mutated"));
}

test "gist error documents preserve creation outcomes and recovery identifiers" {
    const allocator = std.testing.allocator;
    for ([_]anyerror{ error.GistCreateOutcomeUnknown, error.GistCreatedButUnverified }) |err| {
        var diagnostics: Diagnostics = .{ .attempted_create = true };
        const acknowledged = err == error.GistCreatedButUnverified;
        if (acknowledged) {
            diagnostics.remember(test_id);
            diagnostics.revision = test_revision.*;
        }
        var output: Writer.Allocating = .init(allocator);
        defer output.deinit();
        try writeError(&output.writer, err, &diagnostics);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        try std.testing.expectEqualStrings("ledger-gist-error/v1", object.get("schema").?.string);
        try std.testing.expectEqualStrings(@errorName(err), object.get("error").?.string);
        try std.testing.expect(object.get("attempted_create").?.bool);
        try std.testing.expect(!object.contains("storage_mutated"));
        if (acknowledged) {
            try std.testing.expectEqualStrings(test_id, object.get("gist_id").?.string);
            try std.testing.expectEqualStrings(test_revision, object.get("revision").?.string);
        } else {
            try std.testing.expect(object.get("gist_id").? == .null);
            try std.testing.expect(object.get("revision").? == .null);
        }
    }
}

test "native HTTP anonymous read omits credentials and still pins a revision" {
    const allocator = std.testing.allocator;
    const body = try testResponse(allocator, "Goal\nEvidence\n", false, false);
    defer allocator.free(body);
    var fixture = try HttpFixture.open(&.{.{ .operation = .revision, .body = body }});
    defer fixture.server.deinit(std.testing.io);
    fixture.authorization = null;
    var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
    defer _ = worker.cancel(std.testing.io) catch null;
    var document = try read(allocator, std.testing.io, fixture.transport(), .{
        .id = test_id,
        .revision = test_revision,
    }, null, null);
    defer document.deinit();
    try worker.await(std.testing.io);
    try std.testing.expectEqualStrings(test_revision, &document.revision);
}

test "native HTTP incomplete response ends at deadline without reporting content" {
    var fixture = try HttpFixture.open(&.{.{ .operation = .revision }});
    defer fixture.server.deinit(std.testing.io);
    fixture.wire = "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n{";
    fixture.stall = true;
    var worker = try std.testing.io.concurrent(HttpFixture.serve, .{&fixture});
    defer _ = worker.cancel(std.testing.io) catch null;
    try std.testing.expectError(error.GistRequestTimedOut, read(
        std.testing.allocator,
        std.testing.io,
        fixture.transport(),
        .{ .id = test_id, .revision = test_revision },
        "synthetic-token",
        null,
    ));
    try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.monotonic));
}
