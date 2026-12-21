const std = @import("std");
const builtin = @import("builtin");
const jsonl_core = @import("jsonl_core");
const claude_parser = @import("claude_parser.zig");
const core = @import("root.zig");
pub const summary_db = @import("antigravity_summary_db.zig");
pub const SummaryDbState = summary_db.SummaryDbState;
pub const SummaryDb = summary_db.SummaryDb;
pub const SummaryDbCache = summary_db.SummaryDbCache;

const stringField = claude_parser.stringField;
const objectField = claude_parser.objectField;
const valueObject = claude_parser.valueObject;
const valueArray = claude_parser.valueArray;
const integerField = claude_parser.integerField;
const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;

pub const sidecar_bytes_max: usize = 64 * 1024;
pub const parent_probe_max: usize = 4096;
pub const parent_probe_entries_max: usize = 16384;
pub const ancestry_depth_max: usize = 64;
pub const parent_header_line_max: usize = jsonl_core.default_max_line_bytes;
pub const empty_digest: [71]u8 = "sha256:".* ++ @as([64]u8, @splat('0'));

comptime {
    std.debug.assert(parent_probe_entries_max >= parent_probe_max);
}

pub const transcript_variants = [_][]const u8{
    "transcript_full.jsonl",
    "transcript_full.jsonl.zst",
    "transcript.jsonl",
    "transcript.jsonl.zst",
};

const VariantSet = std.bit_set.Integer(transcript_variants.len);

pub const SidecarState = enum(u8) {
    absent = 0,
    unreadable = 1,
    parsed = 2,
};

pub const Limitations = struct {
    worker_parent_missing: bool = false,
    worker_parent_unread: bool = false,
    annotation_unreadable: bool = false,
    summary_db_unavailable: bool = false,
    summary_db_schema_unsupported: bool = false,
    artifacts_incomplete: bool = false,
    workspaces_incomplete: bool = false,
};

pub const PathIdentity = struct {
    source_path: []const u8 = "",
    conversation_id: ?[]const u8 = null,
    brain_base: ?[]const u8 = null,
    is_compact: bool = false,
    is_compressed: bool = false,
    canonical_layout: bool = false,

    pub fn read(path: []const u8) PathIdentity {
        if (path.len == 0 or std.fs.path.isSep(path[path.len - 1])) return .{ .source_path = path };
        const name = std.fs.path.basename(path);
        const stem = stripTranscriptExtension(name) orelse return .{ .source_path = path };
        if (std.mem.eql(u8, stem, "transcript_full") or std.mem.eql(u8, stem, "transcript")) {
            const logs_dir = parentDirectory(path) orelse return .{ .source_path = path };
            if (!std.mem.eql(u8, std.fs.path.basename(logs_dir), "logs")) {
                return .{ .source_path = path };
            }
            const sys_dir = parentDirectory(logs_dir) orelse return .{ .source_path = path };
            if (!std.mem.eql(u8, std.fs.path.basename(sys_dir), ".system_generated")) {
                return .{ .source_path = path };
            }
            const conv_dir = parentDirectory(sys_dir) orelse return .{ .source_path = path };
            const conv_id = std.fs.path.basename(conv_dir);
            if (!claude_parser.isUuid(conv_id)) return .{ .source_path = path };
            return .{
                .source_path = path,
                .conversation_id = conv_id,
                .brain_base = parentDirectory(conv_dir) orelse ".",
                .is_compact = std.mem.eql(u8, stem, "transcript"),
                .is_compressed = core.SessionInput.isCompressed(path),
                .canonical_layout = true,
            };
        }
        if (claude_parser.isUuid(stem)) {
            return .{
                .source_path = path,
                .conversation_id = stem,
                .is_compressed = core.SessionInput.isCompressed(path),
            };
        }
        return .{ .source_path = path };
    }

    fn parentDirectory(path: []const u8) ?[]const u8 {
        var parts = std.fs.path.componentIterator(path);
        _ = parts.last() orelse return null;
        while (parts.previous()) |part| {
            if (!std.mem.eql(u8, part.name, ".")) return part.path;
        }
        return parts.root();
    }

    pub fn layoutNamed(self: PathIdentity) bool {
        return self.conversation_id != null;
    }

    fn discoveryKey(self: PathIdentity, io: std.Io, dir: std.Io.Dir) !?[32]u8 {
        if (!self.canonical_layout) return null;
        const base = self.brain_base orelse return null;
        const id = self.conversation_id orelse return null;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        if (!std.fs.path.isAbsolute(base)) {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = dir.realPath(io, &buf) catch |err| switch (err) {
                error.Canceled => return err,
                else => return null,
            };
            hashFramedSlice(&hash, 'D', buf[0..len]);
        }
        hashFramedSlice(&hash, 'B', base);
        hashFramedSlice(&hash, 'C', id);
        hash.update(&.{ @intFromBool(self.is_compact), @intFromBool(self.is_compressed) });
        return hash.finalResult();
    }
};

fn stripTranscriptExtension(name: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, name, ".jsonl.zst")) {
        return name[0 .. name.len - ".jsonl.zst".len];
    }
    if (std.mem.endsWith(u8, name, ".jsonl")) {
        return name[0 .. name.len - ".jsonl".len];
    }
    return null;
}

pub const SubagentInfo = struct {
    conversation_id: []u8,
    type_name: ?[]u8 = null,
    role: ?[]u8 = null,
    state: ?[]u8 = null,
    cwd: ?[]u8 = null,
    spawn_step_index: ?i64 = null,

    pub fn deinit(self: *SubagentInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.conversation_id);
        freeOpt(allocator, self.type_name);
        freeOpt(allocator, self.role);
        freeOpt(allocator, self.state);
        freeOpt(allocator, self.cwd);
        self.* = undefined;
    }
};

pub const ChildSidecarRead = struct {
    info: ?SubagentInfo = null,
    state: SidecarState = .absent,
    digest: [71]u8 = empty_digest,
    mtime_ns: ?i128 = null,
    bytes_len: usize = 0,

    pub fn deinit(self: *ChildSidecarRead, allocator: std.mem.Allocator) void {
        if (self.info) |*info| info.deinit(allocator);
        self.* = undefined;
    }
};

pub const Discovery = struct {
    queried: bool = false,
    queried_path_digest: ?[32]u8 = null,
    queried_variants: [ancestry_depth_max]VariantSet = @splat(.empty),
    queried_sender_parent: ?[]u8 = null,
    probed_parent_id: ?[]u8 = null,
    queried_first_line_is_user_input: bool = false,
    queried_header_unreadable: bool = false,
    subagent_state: SidecarState = .absent,
    subagent_digest: [71]u8 = empty_digest,
    subagent_mtime_ns: ?i128 = null,
    subagent_bytes: usize = 0,
    parent_id: ?[]u8 = null,
    root_session_id: ?[]u8 = null,
    ancestor_ids: std.ArrayList([]u8) = .empty,
    cwd: ?[]u8 = null,
    agent_type: ?[]u8 = null,
    agent_role: ?[]u8 = null,
    worker_state: ?[]u8 = null,
    spawn_step_index: ?i64 = null,
    parent_cycle: bool = false,
    sibling_probe_unreadable: bool = false,
    sibling_ambiguous: bool = false,
    sibling_worker_evidence: bool = false,
    ancestor_unreadable: bool = false,
    parent_transcript_absent: bool = false,
    annotation_state: SidecarState = .absent,
    annotation_digest: [71]u8 = empty_digest,
    annotation_mtime_ns: ?i128 = null,
    annotation_bytes: usize = 0,
    title: ?[]u8 = null,
    summary_db_state: SummaryDbState = .absent,
    summary_db_row_digest: [71]u8 = empty_digest,
    summary_db_mtime_ns: ?i128 = null,
    summary_wal_mtime_ns: ?i128 = null,
    workspace_paths: std.ArrayList([]u8) = .empty,
    workspaces_incomplete: bool = false,
    summary_title: ?[]u8 = null,
    summary_preview: ?[]u8 = null,
    artifact_paths: std.ArrayList([]u8) = .empty,
    artifacts_incomplete: bool = false,
    conv_dir_mtime_ns: ?i128 = null,
    child_sidecars_count: usize = 0,
    child_sidecars_digest: [71]u8 = empty_digest,
    child_sidecars_mtime_digest: ?[71]u8 = null,
    child_sidecars_bytes: usize = 0,
    ancestry_digest: ?[71]u8 = null,
    ancestry_mtime_digest: ?[71]u8 = null,
    ancestry_bytes: usize = 0,
    ancestor_min_budget: usize = 0,

    pub fn totalBytes(self: Discovery) usize {
        return self.subagent_bytes +| self.annotation_bytes +| self.child_sidecars_bytes +|
            self.ancestry_bytes;
    }

    pub fn matchesSource(
        self: *const Discovery,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        layout: PathIdentity,
        admission: ?*const core.Admission,
    ) !bool {
        const key = self.queried_path_digest orelse return false;
        const current = try layout.discoveryKey(io, dir) orelse return false;
        if (!std.mem.eql(u8, &key, &current)) return false;
        const queried = @min(self.ancestor_ids.items.len, ancestry_depth_max);
        for (self.ancestor_ids.items[0..queried], 0..) |id, i| {
            const variants = try admittedVariants(io, dir, allocator, layout, id, admission);
            if (!self.queried_variants[i].eql(variants)) return false;
        }
        return true;
    }

    pub fn clone(self: Discovery, allocator: std.mem.Allocator) !Discovery {
        var copy = try self.cloneWithoutEdges(allocator);
        copy.child_sidecars_count = self.child_sidecars_count;
        copy.child_sidecars_digest = self.child_sidecars_digest;
        copy.child_sidecars_mtime_digest = self.child_sidecars_mtime_digest;
        copy.child_sidecars_bytes = self.child_sidecars_bytes;
        return copy;
    }

    pub fn cloneWithoutEdges(self: Discovery, allocator: std.mem.Allocator) !Discovery {
        var copy = Discovery{
            .queried = self.queried,
            .queried_path_digest = self.queried_path_digest,
            .queried_variants = self.queried_variants,
            .queried_first_line_is_user_input = self.queried_first_line_is_user_input,
            .queried_header_unreadable = self.queried_header_unreadable,
            .subagent_state = self.subagent_state,
            .subagent_digest = self.subagent_digest,
            .subagent_mtime_ns = self.subagent_mtime_ns,
            .subagent_bytes = self.subagent_bytes,
            .spawn_step_index = self.spawn_step_index,
            .parent_cycle = self.parent_cycle,
            .sibling_probe_unreadable = self.sibling_probe_unreadable,
            .sibling_ambiguous = self.sibling_ambiguous,
            .sibling_worker_evidence = self.sibling_worker_evidence,
            .ancestor_unreadable = self.ancestor_unreadable,
            .parent_transcript_absent = self.parent_transcript_absent,
            .annotation_state = self.annotation_state,
            .annotation_digest = self.annotation_digest,
            .annotation_mtime_ns = self.annotation_mtime_ns,
            .annotation_bytes = self.annotation_bytes,
            .summary_db_state = self.summary_db_state,
            .summary_db_row_digest = self.summary_db_row_digest,
            .summary_db_mtime_ns = self.summary_db_mtime_ns,
            .summary_wal_mtime_ns = self.summary_wal_mtime_ns,
            .workspaces_incomplete = self.workspaces_incomplete,
            .artifacts_incomplete = self.artifacts_incomplete,
            .conv_dir_mtime_ns = self.conv_dir_mtime_ns,
            .ancestry_digest = self.ancestry_digest,
            .ancestry_mtime_digest = self.ancestry_mtime_digest,
            .ancestry_bytes = self.ancestry_bytes,
            .ancestor_min_budget = self.ancestor_min_budget,
        };
        errdefer copy.deinit(allocator);
        copy.queried_sender_parent = try dupOpt(allocator, self.queried_sender_parent);
        copy.probed_parent_id = try dupOpt(allocator, self.probed_parent_id);
        copy.parent_id = try dupOpt(allocator, self.parent_id);
        copy.root_session_id = try dupOpt(allocator, self.root_session_id);
        try copyAncestors(allocator, &copy.ancestor_ids, self.ancestor_ids.items);
        copy.cwd = try dupOpt(allocator, self.cwd);
        copy.agent_type = try dupOpt(allocator, self.agent_type);
        copy.agent_role = try dupOpt(allocator, self.agent_role);
        copy.worker_state = try dupOpt(allocator, self.worker_state);
        copy.title = try dupOpt(allocator, self.title);
        try copyAncestors(allocator, &copy.workspace_paths, self.workspace_paths.items);
        copy.summary_title = try dupOpt(allocator, self.summary_title);
        copy.summary_preview = try dupOpt(allocator, self.summary_preview);
        try copyAncestors(allocator, &copy.artifact_paths, self.artifact_paths.items);
        return copy;
    }

    pub fn deinit(self: *Discovery, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.queried_sender_parent);
        freeOpt(allocator, self.probed_parent_id);
        freeOpt(allocator, self.parent_id);
        freeOpt(allocator, self.root_session_id);
        for (self.ancestor_ids.items) |anc| allocator.free(anc);
        self.ancestor_ids.deinit(allocator);
        freeOpt(allocator, self.cwd);
        freeOpt(allocator, self.agent_type);
        freeOpt(allocator, self.agent_role);
        freeOpt(allocator, self.worker_state);
        freeOpt(allocator, self.title);
        for (self.workspace_paths.items) |p| allocator.free(p);
        self.workspace_paths.deinit(allocator);
        freeOpt(allocator, self.summary_title);
        freeOpt(allocator, self.summary_preview);
        for (self.artifact_paths.items) |p| allocator.free(p);
        self.artifact_paths.deinit(allocator);
        self.* = undefined;
    }
};

fn copyAncestors(
    allocator: std.mem.Allocator,
    dst: *std.ArrayList([]u8),
    src: []const []const u8,
) !void {
    if (src.len == 0) return;
    try dst.ensureUnusedCapacity(allocator, src.len);
    for (src) |anc| dst.appendAssumeCapacity(try allocator.dupe(u8, anc));
}

pub fn decodeFileUriAlloc(allocator: std.mem.Allocator, uri: []const u8) !?[]u8 {
    const suffix = if (std.mem.startsWith(u8, uri, "file:///"))
        uri["file://".len..]
    else if (std.mem.startsWith(u8, uri, "file://localhost/"))
        uri["file://localhost".len..]
    else
        return null;
    const raw_path = suffix[0 .. std.mem.indexOfAny(u8, suffix, "?#") orelse suffix.len];
    const decoded = try allocator.alloc(u8, raw_path.len);
    defer allocator.free(decoded);
    var rest = raw_path;
    var len: usize = 0;
    while (rest.len > 0) : (len += 1) {
        if (rest[0] == '%') {
            if (rest.len < 3) return null;
            const hi = hexDigit(rest[1]) orelse return null;
            const lo = hexDigit(rest[2]) orelse return null;
            decoded[len] = (hi << 4) | lo;
            rest = rest[3..];
        } else {
            decoded[len] = rest[0];
            rest = rest[1..];
        }
        if (decoded[len] == 0) return null;
    }
    if (!std.unicode.utf8ValidateSlice(decoded[0..len])) return null;
    return try std.fs.path.resolveAllocPosix(allocator, &.{decoded[0..len]});
}

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

pub fn parseAnnotationTitleAlloc(allocator: std.mem.Allocator, pbtxt: []const u8) !?[]u8 {
    if (!std.unicode.utf8ValidateSlice(pbtxt) or std.mem.indexOfScalar(u8, pbtxt, 0) != null)
        return error.InvalidAnnotation;
    var input = AnnotationText{ .allocator = allocator, .rest = pbtxt };
    defer input.title.deinit(allocator);
    var found = false;
    while (input.peek() != 0) {
        const is_title = try input.isTitleField();
        const colon = input.take(':');
        const value = input.peek();
        if (is_title) {
            if (found or !colon or !isQuote(value)) return error.InvalidAnnotation;
            found = true;
        }
        switch (value) {
            '[', '{', '<' => try input.skipGroup(),
            '"', '\'' => {
                if (!colon) return error.InvalidAnnotation;
                while (isQuote(input.peek())) try input.quoted(is_title);
            },
            else => {
                if (!colon) return error.InvalidAnnotation;
                try input.skipScalar();
            },
        }
        _ = input.take(';') or input.take(',');
    }
    if (!found) return null;
    if (!std.unicode.utf8ValidateSlice(input.title.items)) return error.InvalidAnnotation;
    return try input.title.toOwnedSlice(allocator);
}

fn isQuote(byte: u8) bool {
    return byte == '"' or byte == '\'';
}

const AnnotationText = struct {
    allocator: std.mem.Allocator,
    rest: []const u8,
    title: std.ArrayList(u8) = .empty,

    fn peek(self: *AnnotationText) u8 {
        while (self.rest.len != 0) {
            self.rest = std.mem.trimStart(u8, self.rest, " \t\r\n\x0b\x0c");
            if (self.rest.len == 0) return 0;
            if (self.rest[0] != '#') return self.rest[0];
            self.rest = self.rest[std.mem.sliceTo(self.rest, '\n').len..];
        }
        return 0;
    }

    fn take(self: *AnnotationText, byte: u8) bool {
        if (self.peek() != byte) return false;
        self.rest = self.rest[1..];
        return true;
    }

    fn isTitleField(self: *AnnotationText) !bool {
        const first = self.peek();
        if (first == '[') {
            try self.skipGroup();
            return false;
        }
        if (!std.ascii.isAlphabetic(first) and first != '_') return error.InvalidAnnotation;
        const start = self.rest;
        while (self.rest.len > 0) : (self.rest = self.rest[1..]) {
            const byte = self.rest[0];
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') break;
        }
        return std.mem.eql(u8, start[0 .. start.len - self.rest.len], "title");
    }

    fn skipScalar(self: *AnnotationText) !void {
        _ = self.take('-');
        const first = self.peek();
        if (!std.ascii.isAlphanumeric(first) and first != '_' and first != '.')
            return error.InvalidAnnotation;
        while (self.rest.len > 0) : (self.rest = self.rest[1..]) {
            const byte = self.rest[0];
            if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_.+-", byte) == null)
                break;
        }
    }

    fn skipGroup(self: *AnnotationText) !void {
        var closers: std.ArrayList(u8) = .empty;
        defer closers.deinit(self.allocator);
        while (self.rest.len != 0) {
            const byte = self.peek();
            switch (byte) {
                0 => return error.InvalidAnnotation,
                '{' => try closers.append(self.allocator, '}'),
                '<' => try closers.append(self.allocator, '>'),
                '[' => try closers.append(self.allocator, ']'),
                '}', '>', ']' => if (closers.pop() != byte) return error.InvalidAnnotation,
                '"', '\'' => {
                    try self.quoted(false);
                    continue;
                },
                else => {},
            }
            self.rest = self.rest[1..];
            if (closers.items.len == 0) return;
        }
        return error.InvalidAnnotation;
    }

    fn quoted(self: *AnnotationText, capture: bool) !void {
        const quote = self.rest[0];
        self.rest = self.rest[1..];
        while (self.rest.len > 0) {
            var byte = self.rest[0];
            self.rest = self.rest[1..];
            if (byte == quote) return;
            if (byte == '\n') return error.InvalidAnnotation;
            if (byte == '\\') {
                if (self.rest.len == 0) return error.InvalidAnnotation;
                const escape = self.rest[0];
                if (!std.ascii.isDigit(escape)) self.rest = self.rest[1..];
                byte = switch (escape) {
                    '\\', '"', '\'', '?' => escape,
                    'a' => 7,
                    'b' => 8,
                    'f' => 12,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'v' => 11,
                    'x', 'X' => @intCast(try self.digits(16, 1, 2)),
                    '0'...'7' => blk: {
                        const value = try self.digits(8, 1, 3);
                        break :blk std.math.cast(u8, value) orelse return error.InvalidAnnotation;
                    },
                    'u', 'U' => {
                        var bytes: [4]u8 = undefined;
                        const cp = try self.codepoint(escape);
                        const n = std.unicode.utf8Encode(cp, &bytes) catch
                            return error.InvalidAnnotation;
                        if (capture) try self.title.appendSlice(self.allocator, bytes[0..n]);
                        continue;
                    },
                    else => return error.InvalidAnnotation,
                };
            }
            if (capture) try self.title.append(self.allocator, byte);
        }
        return error.InvalidAnnotation;
    }

    fn digits(self: *AnnotationText, base: u32, min: usize, max: usize) !u32 {
        var n: usize = 0;
        var value: u32 = 0;
        while (n < max and n < self.rest.len) : (n += 1) {
            const digit = hexDigit(self.rest[n]) orelse break;
            if (digit >= base) break;
            value = value * base + digit;
        }
        if (n < min) return error.InvalidAnnotation;
        self.rest = self.rest[n..];
        return value;
    }

    fn codepoint(self: *AnnotationText, escape: u8) !u21 {
        if (escape == 'U') {
            const value = try self.digits(16, 8, 8);
            return std.math.cast(u21, value) orelse return error.InvalidAnnotation;
        }
        const first: u16 = @intCast(try self.digits(16, 4, 4));
        if (!std.unicode.utf16IsHighSurrogate(first)) return first;
        if (!std.mem.startsWith(u8, self.rest, "\\u")) return error.InvalidAnnotation;
        self.rest = self.rest[2..];
        const second: u16 = @intCast(try self.digits(16, 4, 4));
        return std.unicode.utf16DecodeSurrogatePair(&.{ first, second }) catch
            return error.InvalidAnnotation;
    }
};

const SidecarRead = struct {
    state: SidecarState = .absent,
    digest: [71]u8 = empty_digest,
    mtime_ns: ?i128 = null,
    bytes: ?[]u8 = null,
    bytes_read: usize = 0,

    fn deinit(self: *SidecarRead, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.bytes);
        self.* = undefined;
    }
};

const OpenRegularResult = union(enum) {
    absent,
    non_regular: ?i128,
    unreadable: struct { cause: anyerror, mtime_ns: ?i128 = null },
    opened: struct {
        file: std.Io.File,
        stat: std.Io.File.Stat,
    },
};

pub const PinnedDirResult = union(enum) {
    absent,
    non_canonical,
    unreadable: anyerror,
    opened: std.Io.Dir,
};

pub fn statPathKindNoSymlink(io: std.Io, dir: std.Io.Dir, path: []const u8) !?std.Io.File.Kind {
    const stat = (if (std.fs.path.isAbsolute(path))
        std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })
    else
        dir.statFile(io, path, .{ .follow_symlinks = false })) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return stat.kind;
}

pub fn pathTailMatches(real: []const u8, expected: []const []const u8) bool {
    var cur: []const u8 = real;
    var idx = expected.len;
    while (idx > 0) {
        idx -= 1;
        if (!std.mem.eql(u8, std.fs.path.basename(cur), expected[idx])) return false;
        if (idx > 0) cur = std.fs.path.dirname(cur) orelse return false;
    }
    return true;
}

fn realPathViaAbsolute(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    out: []u8,
) !usize {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.realPathFileAbsolute(io, path, out);
    }
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try dir.realPath(io, &dir_buf);
    const abs = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], path });
    defer allocator.free(abs);
    return std.Io.Dir.realPathFileAbsolute(io, abs, out);
}

pub fn realPathMatchesTail(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    expected: []const []const u8,
) !bool {
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = realPathViaAbsolute(io, dir, allocator, path, &real_buf) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return pathTailMatches(real_buf[0..len], expected);
}

pub fn openIterateSearchDir(
    io: std.Io,
    parent: std.Io.Dir,
    path: []const u8,
    follow_symlinks: bool,
) !std.Io.Dir {
    try io.checkCancel();
    const opts: std.Io.Dir.OpenOptions = .{
        .follow_symlinks = follow_symlinks,
        .iterate = true,
    };
    const opened = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.openDirAbsolute(io, path, opts)
    else
        try parent.openDir(io, path, opts);
    if (builtin.os.tag != .windows) {
        opened.access(io, ".", .{ .execute = true }) catch |err| {
            opened.close(io);
            return err;
        };
    }
    return opened;
}

pub fn openSearchDir(
    io: std.Io,
    parent: std.Io.Dir,
    path: []const u8,
    follow_symlinks: bool,
) !std.Io.Dir {
    try io.checkCancel();
    const is_abs = std.fs.path.isAbsolute(path);
    const effective_parent = if (is_abs) std.Io.Dir.cwd() else parent;
    const opened = (if (is_abs)
        std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = follow_symlinks })
    else
        parent.openDir(io, path, .{ .follow_symlinks = follow_symlinks })) catch |err| {
        if (builtin.os.tag != .macos or err != error.AccessDenied) return err;
        const native_opener = comptime std.Io.Threaded.io(undefined).vtable.dirOpenDir;
        if (io.vtable.dirOpenDir != native_opener) return err;
        return openDarwinSearchDir(io, effective_parent, path, follow_symlinks);
    };
    if (builtin.os.tag != .windows) {
        opened.access(io, ".", .{ .execute = true }) catch |err| {
            opened.close(io);
            return err;
        };
    }
    return opened;
}

noinline fn openDarwinSearchDir(
    io: std.Io,
    parent: std.Io.Dir,
    path: []const u8,
    follow_symlinks: bool,
) !std.Io.Dir {
    if (path.len >= std.posix.PATH_MAX) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    const base_flags: std.c.O = .{
        .DIRECTORY = true,
        .NOFOLLOW = !follow_symlinks,
        .CLOEXEC = true,
    };
    const flags: std.c.O = @bitCast(@as(u32, @bitCast(base_flags)) | 0x40000000);
    // Interrupted syscalls retry until cancellation or a result.
    while (true) { // tiger: event-loop
        try io.checkCancel();
        const result = std.c.openat(parent.handle, buffer[0..path.len :0], flags);
        switch (std.posix.errno(result)) {
            .SUCCESS => return .{ .handle = result },
            .INTR => continue,
            .INVAL, .ILSEQ => return error.BadPathName,
            .ACCES => return error.AccessDenied,
            .LOOP => return error.SymLinkLoop,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NAMETOOLONG => return error.NameTooLong,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NODEV, .NXIO => return error.NoDevice,
            .NOENT => return error.FileNotFound,
            .NOMEM => return error.SystemResources,
            .NOTDIR => return error.NotDir,
            .PERM => return error.PermissionDenied,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn dirTailMismatches(
    io: std.Io,
    dir: std.Io.Dir,
    segments: []const []const u8,
) !bool {
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &real_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    return !pathTailMatches(real_buf[0..len], segments);
}

fn openSubdirChainFromDir(
    io: std.Io,
    start_dir: std.Io.Dir,
    segments: []const []const u8,
    iterate_leaf: bool,
) !PinnedDirResult {
    std.debug.assert(segments.len > 0);
    var cur = start_dir;
    var owns_cur = false;
    errdefer if (owns_cur) cur.close(io);
    for (segments, 0..) |seg, idx| {
        const is_last = idx + 1 == segments.len;
        const opened = if (is_last and iterate_leaf)
            openIterateSearchDir(io, cur, seg, false)
        else
            openSearchDir(io, cur, seg, false);
        const next = opened catch |err| switch (err) {
            error.Canceled => return err,
            else => {
                const res: PinnedDirResult = switch (err) {
                    error.FileNotFound => .absent,
                    error.NotDir, error.SymLinkLoop => .non_canonical,
                    error.AccessDenied, error.PermissionDenied => blk: {
                        if (idx > 0 and try dirTailMismatches(io, cur, segments[0..idx])) {
                            break :blk .non_canonical;
                        }
                        const status = try checkChildExactCase(io, cur, seg);
                        break :blk if (status == .mismatch)
                            .non_canonical
                        else
                            .{ .unreadable = err };
                    },
                    else => .{ .unreadable = err },
                };
                if (owns_cur) cur.close(io);
                return res;
            },
        };
        if (owns_cur) cur.close(io);
        cur = next;
        owns_cur = true;
    }
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = cur.realPath(io, &real_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => {
            cur.close(io);
            return .{ .unreadable = err };
        },
    };
    if (!pathTailMatches(real_buf[0..len], segments)) {
        cur.close(io);
        return .non_canonical;
    }
    return .{ .opened = cur };
}

pub fn openCanonicalSubdirChainFromDir(
    io: std.Io,
    start_dir: std.Io.Dir,
    segments: []const []const u8,
    iterate_leaf: bool,
) !PinnedDirResult {
    return openSubdirChainFromDir(io, start_dir, segments, iterate_leaf);
}

pub const ExactCaseStatus = enum { match, mismatch, unknown };

pub fn scanChildExactCase(
    io: std.Io,
    dir: std.Io.Dir,
    file_name: []const u8,
) !ExactCaseStatus {
    var opened = dir.openDir(io, ".", .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .unknown,
    };
    defer opened.close(io);
    var iter = opened.iterate();
    var seen: usize = 0;
    var saw_case_fold = false;
    while (iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .unknown,
    }) |entry| {
        if (std.mem.eql(u8, entry.name, file_name)) return .match;
        if (std.ascii.eqlIgnoreCase(entry.name, file_name)) saw_case_fold = true;
        seen += 1;
        if (seen >= parent_probe_entries_max) return .unknown;
    }
    return if (saw_case_fold) .mismatch else .unknown;
}

pub fn checkChildExactCase(
    io: std.Io,
    dir: std.Io.Dir,
    file_name: []const u8,
) !ExactCaseStatus {
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = dir.realPath(io, &dir_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return scanChildExactCase(io, dir, file_name),
    };
    const need_sep: usize = if (dir_len > 0 and dir_buf[dir_len - 1] != '/') 1 else 0;
    if (dir_len + need_sep + file_name.len >= dir_buf.len) {
        return scanChildExactCase(io, dir, file_name);
    }
    if (need_sep == 1) dir_buf[dir_len] = '/';
    @memcpy(dir_buf[dir_len + need_sep ..][0..file_name.len], file_name);
    const abs = dir_buf[0 .. dir_len + need_sep + file_name.len];
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = std.Io.Dir.realPathFileAbsolute(io, abs, &real_buf) catch |err|
        switch (err) {
            error.Canceled => return err,
            else => return scanChildExactCase(io, dir, file_name),
        };
    return if (pathTailMatches(real_buf[0..real_len], &.{file_name})) .match else .mismatch;
}

pub fn hasExactCaseChildDir(io: std.Io, parent: std.Io.Dir, name: []const u8) !bool {
    const kind = (try statPathKindNoSymlink(io, parent, name)) orelse return false;
    if (kind != .directory) return false;
    return (try checkChildExactCase(io, parent, name)) == .match;
}

pub fn openCanonicalSubdirChain(
    io: std.Io,
    dir: std.Io.Dir,
    base: []const u8,
    segments: []const []const u8,
    iterate_leaf: bool,
) !PinnedDirResult {
    var base_dir = openSearchDir(io, dir, base, true) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .absent,
        error.Canceled => return err,
        else => return .{ .unreadable = err },
    };
    defer base_dir.close(io);
    return openSubdirChainFromDir(io, base_dir, segments, iterate_leaf);
}

const ByteBudget = struct {
    limit: ?usize = null,
    used: usize = 0,
    ancestor_min_budget: usize = 0,
    ancestor_opened: ?*usize = null,

    fn charge(self: *ByteBudget, bytes: usize) !void {
        self.used +|= bytes;
        if (self.limit) |lim| {
            if (self.used > lim) return error.SessionInputByteBoundExceeded;
        }
    }

    fn remaining(self: ByteBudget) usize {
        return if (self.limit) |lim| lim -| self.used else parent_header_line_max;
    }
};

pub fn openTranscriptFile(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File {
    return openTranscriptFileTracked(io, dir, path, null);
}

fn recordOpen(open_count: ?*usize) !void {
    const count = open_count orelse return;
    count.* = std.math.add(usize, count.*, 1) catch return error.ObservationMetricOverflow;
}

pub fn openTranscriptFileTracked(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    open_count: ?*usize,
) !std.Io.File {
    const layout = PathIdentity.read(path);
    if (!layout.canonical_layout) {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);
        try recordOpen(open_count);
        return file;
    }
    const segments = &.{ layout.conversation_id.?, ".system_generated", "logs" };
    const brain = layout.brain_base.?;
    var logs = switch (try openCanonicalSubdirChain(io, dir, brain, segments, false)) {
        .opened => |opened| opened,
        .absent => return error.FileNotFound,
        .non_canonical => return error.SessionPathNonCanonical,
        .unreadable => |err| return err,
    };
    defer logs.close(io);
    return switch (try openRegularInPinnedDir(io, logs, std.fs.path.basename(path), open_count)) {
        .opened => |opened| opened.file,
        .absent => error.FileNotFound,
        .non_regular => error.SessionPathNonCanonical,
        .unreadable => |failure| failure.cause,
    };
}

pub fn openPinnedFile(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    const threaded = comptime std.Io.Threaded.io(undefined).vtable.dirOpenFile;
    if ((builtin.os.tag == .macos or builtin.os.tag == .linux) and
        io.vtable.dirOpenFile == threaded)
    {
        try io.checkCancel();
        if (std.mem.indexOfScalar(u8, name, 0) != null) return error.BadPathName;
        var flags: std.posix.O = .{
            .ACCMODE = .RDONLY,
            .NONBLOCK = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NOCTTY = true,
        };
        if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
        const fd = try std.posix.openat(dir.handle, name, flags, 0);
        return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    }
    return dir.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false });
}

pub fn openRegularInPinnedDir(
    io: std.Io,
    dir: std.Io.Dir,
    file_name: []const u8,
    opened: ?*usize,
) !OpenRegularResult {
    const pre = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => return .absent,
            error.Canceled => return err,
            else => return .{ .unreadable = .{ .cause = err } },
        };
    if (pre.kind != .file) return .{ .non_regular = pre.mtime.nanoseconds };
    if ((try checkChildExactCase(io, dir, file_name)) == .mismatch) {
        return .{ .non_regular = pre.mtime.nanoseconds };
    }
    const file = openPinnedFile(io, dir, file_name) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .{ .unreadable = .{ .cause = err, .mtime_ns = pre.mtime.nanoseconds } },
    };
    errdefer file.close(io);
    try recordOpen(opened);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => {
            file.close(io);
            return .{ .unreadable = .{ .cause = err, .mtime_ns = pre.mtime.nanoseconds } };
        },
    };
    if (stat.kind != .file) {
        file.close(io);
        return .{ .non_regular = stat.mtime.nanoseconds };
    }
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = file.realPath(io, &real_buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => {
            file.close(io);
            return .{ .unreadable = .{ .cause = err, .mtime_ns = stat.mtime.nanoseconds } };
        },
    };
    if (!pathTailMatches(real_buf[0..real_len], &.{file_name})) {
        file.close(io);
        return .{ .non_regular = stat.mtime.nanoseconds };
    }
    return .{ .opened = .{ .file = file, .stat = stat } };
}

fn openRegularInChain(
    io: std.Io,
    dir: std.Io.Dir,
    base: []const u8,
    dir_segments: []const []const u8,
    file_name: []const u8,
) !OpenRegularResult {
    var leaf_dir = switch (try openCanonicalSubdirChain(io, dir, base, dir_segments, false)) {
        .absent => return .absent,
        .non_canonical => return .{ .non_regular = null },
        .unreadable => |err| return .{ .unreadable = .{ .cause = err } },
        .opened => |d| d,
    };
    defer leaf_dir.close(io);
    return openRegularInPinnedDir(io, leaf_dir, file_name, null);
}

fn readBoundedFileInChain(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    base: []const u8,
    dir_segments: []const []const u8,
    file_name: []const u8,
    budget: *ByteBudget,
) !SidecarRead {
    const open_res = try openRegularInChain(io, dir, base, dir_segments, file_name);
    const opened = switch (open_res) {
        .absent => return .{ .state = .absent },
        .non_regular => |mt| return .{ .state = .unreadable, .mtime_ns = mt },
        .unreadable => |failure| return .{ .state = .unreadable, .mtime_ns = failure.mtime_ns },
        .opened => |o| o,
    };
    defer opened.file.close(io);
    if (opened.stat.size > sidecar_bytes_max) {
        return .{ .state = .unreadable, .mtime_ns = opened.stat.mtime.nanoseconds };
    }
    if (budget.limit) |lim| {
        if (opened.stat.size > lim -| budget.used) return error.SessionInputByteBoundExceeded;
    }
    var reader = opened.file.reader(io, &.{});
    reader.mode = reader.mode.toSimple();
    const read_limit = @min(sidecar_bytes_max, budget.remaining());
    var bytes = try std.ArrayList(u8).initCapacity(allocator, @intCast(opened.stat.size + 1));
    defer bytes.deinit(allocator);
    const read = reader.interface.appendRemaining(
        allocator,
        &bytes,
        .limited(read_limit + 1),
    );
    const state: SidecarState = if (read) .parsed else |err| switch (err) {
        error.OutOfMemory => return err,
        error.StreamTooLong => .unreadable,
        error.ReadFailed => blk: {
            if (reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
            break :blk .unreadable;
        },
    };
    const prefix = bytes.items;
    try budget.charge(prefix.len);
    return .{
        .state = state,
        .digest = if (state == .parsed or prefix.len != 0) digestOf(prefix) else empty_digest,
        .mtime_ns = opened.stat.mtime.nanoseconds,
        .bytes_read = prefix.len,
        .bytes = if (state == .parsed) try bytes.toOwnedSlice(allocator) else null,
    };
}

pub fn parseSubagentSidecarAlloc(allocator: std.mem.Allocator, bytes: []const u8) !?SubagentInfo {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
    defer parsed.deinit();
    const obj = valueObject(parsed.value) orelse return null;
    const cid = stringField(obj, "conversationId") orelse return null;
    if (!claude_parser.isUuid(cid)) return null;
    var info = SubagentInfo{
        .conversation_id = try allocator.dupe(u8, cid),
        .spawn_step_index = integerField(obj, "spawnStepIndex"),
    };
    errdefer info.deinit(allocator);
    if (objectField(obj, "subagentDescriptor")) |desc| {
        info.type_name = try dupOpt(allocator, stringField(desc, "typeName"));
        info.role = try dupOpt(allocator, stringField(desc, "role"));
    }
    info.state = try dupOpt(allocator, stringField(obj, "state"));
    if (obj.get("workspaceUris")) |raw_uris| {
        if (valueArray(raw_uris)) |arr| {
            if (arr.items.len > 0) {
                if (arr.items[0] == .string) {
                    info.cwd = try decodeFileUriAlloc(allocator, arr.items[0].string);
                }
            }
        }
    }
    return info;
}

pub fn readChildSidecarForParent(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    parent_id: []const u8,
    child_id: []const u8,
    max_bytes: ?usize,
) !ChildSidecarRead {
    var budget = ByteBudget{ .limit = max_bytes };
    return readChildSidecarForParentBounded(
        io,
        dir,
        allocator,
        brain_base,
        parent_id,
        child_id,
        &budget,
    );
}

fn readChildSidecarForParentBounded(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    parent_id: []const u8,
    child_id: []const u8,
    budget: *ByteBudget,
) !ChildSidecarRead {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{child_id});
    defer allocator.free(file_name);
    var raw = try readBoundedFileInChain(
        io,
        dir,
        allocator,
        brain_base,
        &.{ parent_id, ".system_generated", "subagents" },
        file_name,
        budget,
    );
    defer raw.deinit(allocator);
    var out = ChildSidecarRead{
        .state = raw.state,
        .digest = raw.digest,
        .mtime_ns = raw.mtime_ns,
        .bytes_len = raw.bytes_read,
    };
    if (raw.state != .parsed) return out;
    var info = (try parseSubagentSidecarAlloc(allocator, raw.bytes.?)) orelse {
        out.state = .unreadable;
        return out;
    };
    if (!std.mem.eql(u8, info.conversation_id, child_id)) {
        info.deinit(allocator);
        out.state = .unreadable;
        return out;
    }
    out.info = info;
    return out;
}

pub fn readHeaderUnreadableDiscovery(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    max_bytes: ?usize,
) !Discovery {
    return readHeaderUnreadableDiscoveryWithSummary(io, dir, allocator, layout, max_bytes, null);
}

pub fn readHeaderUnreadableDiscoveryWithSummary(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    max_bytes: ?usize,
    cache: ?*SummaryDbCache,
) !Discovery {
    var result = Discovery{
        .queried = true,
        .queried_path_digest = try layout.discoveryKey(io, dir),
        .queried_header_unreadable = true,
    };
    errdefer result.deinit(allocator);
    if (!layout.canonical_layout) return result;
    const conv_id = layout.conversation_id orelse return result;
    const brain_base = layout.brain_base orelse return result;
    var budget = ByteBudget{ .limit = max_bytes };
    try readAnnotationInto(io, dir, allocator, brain_base, conv_id, &budget, &result);
    try summary_db.applySummaryDbInto(io, dir, allocator, brain_base, conv_id, cache, &result);
    try summary_db.readBrainArtifactsAlloc(io, dir, allocator, brain_base, conv_id, &result);
    return result;
}

pub fn readDiscovery(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    sender_parent: ?[]const u8,
    first_line_is_user_input: bool,
    max_bytes: ?usize,
) !Discovery {
    return readDiscoveryTracked(
        io,
        dir,
        allocator,
        layout,
        sender_parent,
        first_line_is_user_input,
        max_bytes,
        null,
        null,
    );
}

pub fn readDiscoveryTracked(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    sender_parent: ?[]const u8,
    first_line_is_user_input: bool,
    max_bytes: ?usize,
    ancestor_opened: ?*usize,
    admission: ?*const core.Admission,
) !Discovery {
    return readDiscoveryTrackedWithSummary(
        io,
        dir,
        allocator,
        layout,
        sender_parent,
        first_line_is_user_input,
        max_bytes,
        ancestor_opened,
        admission,
        null,
    );
}

pub fn readDiscoveryTrackedWithSummary(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    sender_parent: ?[]const u8,
    first_line_is_user_input: bool,
    max_bytes: ?usize,
    ancestor_opened: ?*usize,
    admission: ?*const core.Admission,
    cache: ?*SummaryDbCache,
) !Discovery {
    var result = Discovery{
        .queried = true,
        .queried_path_digest = try layout.discoveryKey(io, dir),
        .queried_first_line_is_user_input = first_line_is_user_input,
    };
    errdefer result.deinit(allocator);
    result.queried_sender_parent = try dupOpt(allocator, sender_parent);
    if (!layout.canonical_layout) return result;
    const conv_id = layout.conversation_id orelse return result;
    const brain_base = layout.brain_base orelse return result;
    var budget = ByteBudget{ .limit = max_bytes, .ancestor_opened = ancestor_opened };
    try readAnnotationInto(io, dir, allocator, brain_base, conv_id, &budget, &result);
    try summary_db.applySummaryDbInto(io, dir, allocator, brain_base, conv_id, cache, &result);
    try summary_db.readBrainArtifactsAlloc(io, dir, allocator, brain_base, conv_id, &result);
    if (sender_parent) |parent_id| {
        try probeParentSidecar(
            io,
            dir,
            allocator,
            brain_base,
            parent_id,
            conv_id,
            &budget,
            &result,
        );
    } else if (!first_line_is_user_input) {
        try probeSiblingParents(io, dir, allocator, brain_base, conv_id, cache, &budget, &result);
    }
    if (result.parent_id) |parent_id| {
        try resolveRootSession(
            io,
            dir,
            allocator,
            layout,
            conv_id,
            parent_id,
            admission,
            cache,
            &budget,
            &result,
        );
        result.ancestor_min_budget = budget.ancestor_min_budget;
    }
    return result;
}

fn readAnnotationInto(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
    budget: *ByteBudget,
    result: *Discovery,
) !void {
    if (!std.mem.eql(u8, std.fs.path.basename(brain_base), "brain")) return;
    const app_dir = std.fs.path.dirname(brain_base) orelse ".";
    const file_name = try std.fmt.allocPrint(allocator, "{s}.pbtxt", .{conv_id});
    defer allocator.free(file_name);
    var raw = try readBoundedFileInChain(
        io,
        dir,
        allocator,
        app_dir,
        &.{"annotations"},
        file_name,
        budget,
    );
    defer raw.deinit(allocator);
    result.annotation_state = raw.state;
    result.annotation_mtime_ns = raw.mtime_ns;
    result.annotation_bytes = raw.bytes_read;
    result.annotation_digest = raw.digest;
    if (raw.state != .parsed) return;
    result.title = parseAnnotationTitleAlloc(allocator, raw.bytes.?) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidAnnotation => {
            result.annotation_state = .unreadable;
            return;
        },
    };
}

fn probeParentSidecar(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    parent_id: []const u8,
    child_id: []const u8,
    budget: *ByteBudget,
    result: *Discovery,
) !void {
    var read = try readChildSidecarForParentBounded(
        io,
        dir,
        allocator,
        brain_base,
        parent_id,
        child_id,
        budget,
    );
    defer read.deinit(allocator);
    result.subagent_state = read.state;
    result.subagent_mtime_ns = read.mtime_ns;
    result.subagent_digest = read.digest;
    result.subagent_bytes = read.bytes_len;
    freeOpt(allocator, result.probed_parent_id);
    result.probed_parent_id = try allocator.dupe(u8, parent_id);
    if (read.info) |*info| {
        result.parent_id = try allocator.dupe(u8, parent_id);
        result.cwd = info.cwd;
        info.cwd = null;
        result.agent_type = info.type_name;
        info.type_name = null;
        result.agent_role = info.role;
        info.role = null;
        result.worker_state = info.state;
        info.state = null;
        result.spawn_step_index = info.spawn_step_index;
    }
}

const SiblingMatch = struct {
    kind: enum { absent, found, ambiguous, unreadable } = .absent,
    parent_id: ?[]u8 = null,
    parent_mtime_ns: ?i128 = null,
    worker_evidence: bool = false,
    saw_unreadable: bool = false,
    conflict_digest: ?[71]u8 = null,
    conflict_mtime_digest: ?[71]u8 = null,

    fn deinit(self: *SiblingMatch, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.parent_id);
        self.* = undefined;
    }
};

fn unreadableSiblingMatch(tag: []const u8, child_id: []const u8) SiblingMatch {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(tag);
    hasher.update(child_id);
    const digest = digestOfSha256(&hasher);
    return .{
        .kind = .unreadable,
        .saw_unreadable = true,
        .conflict_digest = digest,
        .conflict_mtime_digest = digest,
    };
}

fn lessThanSlice(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub const DirStamp = struct {
    inode: std.Io.File.INode,
    nlink: std.Io.File.NLink,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,
    kind: std.Io.File.Kind,
    permissions: std.Io.File.Permissions,
};

const StampState = union(enum) {
    absent,
    unreadable,
    present: DirStamp,
};

const CandidateStamp = struct {
    cand: StampState = .absent,
    sysgen: StampState = .absent,
    subagents: StampState = .absent,
};

fn dirStampFromStat(stat: std.Io.File.Stat) DirStamp {
    return .{
        .inode = stat.inode,
        .nlink = stat.nlink,
        .size = stat.size,
        .mtime_ns = stat.mtime.nanoseconds,
        .ctime_ns = stat.ctime.nanoseconds,
        .kind = stat.kind,
        .permissions = stat.permissions,
    };
}

fn statPathStamp(
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    follow_symlinks: bool,
) !StampState {
    const stat = (if (std.fs.path.isAbsolute(sub_path))
        std.Io.Dir.cwd().statFile(io, sub_path, .{ .follow_symlinks = follow_symlinks })
    else
        dir.statFile(io, sub_path, .{ .follow_symlinks = follow_symlinks })) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => return .absent,
            error.Canceled => return err,
            else => return .unreadable,
        };
    return .{ .present = dirStampFromStat(stat) };
}

fn statCandidateStamp(
    io: std.Io,
    brain_dir: std.Io.Dir,
    cand: []const u8,
) !CandidateStamp {
    var out = CandidateStamp{};
    out.cand = try statPathStamp(io, brain_dir, cand, false);
    if (out.cand != .present or out.cand.present.kind != .directory) return out;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sysgen_path = std.fmt.bufPrint(&path_buf, "{s}/.system_generated", .{cand}) catch
        return .{ .cand = out.cand, .sysgen = .unreadable };
    out.sysgen = try statPathStamp(io, brain_dir, sysgen_path, false);
    if (out.sysgen != .present or out.sysgen.present.kind != .directory) return out;
    const sub_path = std.fmt.bufPrint(&path_buf, "{s}/.system_generated/subagents", .{cand}) catch
        return .{ .cand = out.cand, .sysgen = out.sysgen, .subagents = .unreadable };
    out.subagents = try statPathStamp(io, brain_dir, sub_path, false);
    return out;
}

pub const SiblingBrainIndex = struct {
    state: enum(u8) { absent, unreadable, indexed } = .absent,
    brain_stamp: StampState = .absent,
    global_error_tag: []const u8 = "",
    candidates: [][]u8 = &.{},
    cand_stamps: []CandidateStamp = &.{},
    unreadable_dirs: []u32 = &.{},
    fallback_dirs: []u32 = &.{},
    by_lower_name: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,

    pub fn deinit(self: *SiblingBrainIndex, allocator: std.mem.Allocator) void {
        for (self.candidates) |c| allocator.free(c);
        if (self.candidates.len > 0) allocator.free(self.candidates);
        if (self.cand_stamps.len > 0) allocator.free(self.cand_stamps);
        if (self.unreadable_dirs.len > 0) allocator.free(self.unreadable_dirs);
        if (self.fallback_dirs.len > 0) allocator.free(self.fallback_dirs);
        var it = self.by_lower_name.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(allocator);
        }
        self.by_lower_name.deinit(allocator);
        self.* = undefined;
    }

    pub fn isValid(
        self: *const SiblingBrainIndex,
        io: std.Io,
        dir: std.Io.Dir,
        brain_base: []const u8,
    ) !bool {
        const current_brain = try statPathStamp(io, dir, brain_base, true);
        if (!std.meta.eql(self.brain_stamp, current_brain)) return false;
        if (self.state == .absent) return true;
        if (self.state == .unreadable) return self.brain_stamp == .present;
        var brain_dir = openBrainDir(io, dir, brain_base) catch |err| switch (err) {
            error.Canceled => return err,
            else => return false,
        };
        defer brain_dir.close(io);
        for (self.candidates, self.cand_stamps) |cand, expected| {
            const actual = try statCandidateStamp(io, brain_dir, cand);
            if (!std.meta.eql(actual, expected)) return false;
        }
        return true;
    }

    pub fn build(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        brain_base: []const u8,
    ) !SiblingBrainIndex {
        const stamp = try statPathStamp(io, dir, brain_base, true);
        var brain_dir = openBrainDir(io, dir, brain_base) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .{
                .state = .absent,
                .brain_stamp = stamp,
            },
            error.Canceled => return err,
            else => return .{
                .state = .unreadable,
                .brain_stamp = stamp,
                .global_error_tag = "\x00sibling-brain-open\x00",
            },
        };
        defer brain_dir.close(io);
        var candidates: std.ArrayList([]u8) = .empty;
        errdefer {
            for (candidates.items) |item| allocator.free(item);
            candidates.deinit(allocator);
        }
        if (try collectBrainCandidates(
            io,
            brain_dir,
            allocator,
            &candidates,
            parent_probe_entries_max,
        )) |err_tag| {
            for (candidates.items) |item| allocator.free(item);
            candidates.deinit(allocator);
            return .{
                .state = .unreadable,
                .brain_stamp = stamp,
                .global_error_tag = err_tag,
            };
        }
        std.mem.sort([]u8, candidates.items, {}, lessThanSlice);
        var indexed = try indexBrainSubagents(io, brain_dir, allocator, &candidates);
        indexed.brain_stamp = stamp;
        return indexed;
    }

    fn query(
        self: *const SiblingBrainIndex,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        brain_base: []const u8,
        child_id: []const u8,
    ) !SiblingMatch {
        if (self.state == .absent) return .{ .kind = .absent };
        if (self.state == .unreadable) {
            return unreadableSiblingMatch(self.global_error_tag, child_id);
        }
        var name_buf: [256]u8 = undefined;
        var lower_buf: [256]u8 = undefined;
        const owned_name = if (child_id.len + 5 > name_buf.len)
            try std.fmt.allocPrint(allocator, "{s}.json", .{child_id})
        else
            null;
        defer if (owned_name) |n| allocator.free(n);
        const file_name: []const u8 = owned_name orelse blk: {
            @memcpy(name_buf[0..child_id.len], child_id);
            @memcpy(name_buf[child_id.len..][0..5], ".json");
            break :blk name_buf[0 .. child_id.len + 5];
        };
        const owned_lower = if (file_name.len > lower_buf.len)
            try asciiLowerAlloc(allocator, file_name)
        else
            null;
        defer if (owned_lower) |l| allocator.free(l);
        const lower_name: []const u8 = owned_lower orelse asciiLowerSlice(&lower_buf, file_name);
        const hits: []const u32 = if (self.by_lower_name.get(lower_name)) |list|
            list.items
        else
            &.{};
        if (self.unreadable_dirs.len == 0 and self.fallback_dirs.len == 0 and hits.len == 0) {
            return .{ .kind = .absent };
        }
        return self.replayQuery(io, dir, allocator, brain_base, file_name, hits);
    }

    fn replayQuery(
        self: *const SiblingBrainIndex,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        brain_base: []const u8,
        file_name: []const u8,
        hits: []const u32,
    ) !SiblingMatch {
        var scan = SiblingScan{};
        var brain_opt: ?std.Io.Dir = null;
        defer if (brain_opt) |d| d.close(io);
        var u_idx: usize = 0;
        var f_idx: usize = 0;
        var h_idx: usize = 0;
        const max_steps = self.unreadable_dirs.len + self.fallback_dirs.len + hits.len;
        for (0..max_steps) |_| {
            const u_c = if (u_idx < self.unreadable_dirs.len)
                self.unreadable_dirs[u_idx]
            else
                std.math.maxInt(u32);
            const f_c = if (f_idx < self.fallback_dirs.len)
                self.fallback_dirs[f_idx]
            else
                std.math.maxInt(u32);
            const h_c = if (h_idx < hits.len) hits[h_idx] else std.math.maxInt(u32);
            const next_c = @min(u_c, @min(f_c, h_c));
            if (next_c == std.math.maxInt(u32)) break;
            if (u_c == next_c) {
                scan.noteUnreadable(
                    "\x00sibling-dir-unreadable\x00",
                    self.candidates[next_c],
                    null,
                    false,
                );
                u_idx += 1;
            } else {
                try self.probeLive(
                    io,
                    dir,
                    allocator,
                    brain_base,
                    &brain_opt,
                    &scan,
                    next_c,
                    file_name,
                );
                if (f_c == next_c) f_idx += 1;
                if (h_c == next_c) h_idx += 1;
            }
        }
        return scan.finish(allocator);
    }

    fn probeLive(
        self: *const SiblingBrainIndex,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        brain_base: []const u8,
        brain_opt: *?std.Io.Dir,
        scan: *SiblingScan,
        cand_index: u32,
        file_name: []const u8,
    ) !void {
        if (brain_opt.* == null) {
            brain_opt.* = openBrainDir(io, dir, brain_base) catch |err| switch (err) {
                error.Canceled => return err,
                else => {
                    scan.noteUnreadable(
                        "\x00sibling-dir-unreadable\x00",
                        self.candidates[cand_index],
                        null,
                        false,
                    );
                    return;
                },
            };
        }
        try scan.probeCandidate(
            io,
            brain_opt.*.?,
            allocator,
            self.candidates[cand_index],
            file_name,
        );
    }
};

fn openBrainDir(io: std.Io, dir: std.Io.Dir, brain_base: []const u8) !std.Io.Dir {
    return if (std.fs.path.isAbsolute(brain_base))
        std.Io.Dir.openDirAbsolute(io, brain_base, .{ .iterate = true })
    else
        dir.openDir(io, brain_base, .{ .iterate = true });
}

fn asciiLowerSlice(buf: []u8, text: []const u8) []const u8 {
    for (text, 0..) |b, i| buf[i] = std.ascii.toLower(b);
    return buf[0..text.len];
}

fn asciiLowerAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, text.len);
    for (text, 0..) |b, i| out[i] = std.ascii.toLower(b);
    return out;
}

fn collectBrainCandidates(
    io: std.Io,
    brain_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList([]u8),
    entries_max: usize,
) !?[]const u8 {
    const overflow_tag = "\x00sibling-probe-cap\x00";
    var entries_seen: usize = 0;
    var iter = brain_dir.iterate();
    while (iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return "\x00sibling-brain-iter\x00",
    }) |entry| {
        entries_seen += 1;
        if (entries_seen > entries_max) return overflow_tag;
        if (!claude_parser.isUuid(entry.name)) continue;
        const kind = if (entry.kind == .unknown)
            (statPathKindNoSymlink(io, brain_dir, entry.name) catch |err| switch (err) {
                error.Canceled => return err,
                else => return "\x00sibling-entry-stat\x00",
            }) orelse continue
        else
            entry.kind;
        if (kind != .directory and kind != .sym_link) continue;
        if (candidates.items.len >= parent_probe_max) return overflow_tag;
        try candidates.ensureUnusedCapacity(allocator, 1);
        candidates.appendAssumeCapacity(try allocator.dupe(u8, entry.name));
    }
    return null;
}

fn indexBrainSubagents(
    io: std.Io,
    brain_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList([]u8),
) !SiblingBrainIndex {
    var out = SiblingBrainIndex{ .state = .indexed };
    errdefer out.deinit(allocator);
    out.candidates = try candidates.toOwnedSlice(allocator);
    out.cand_stamps = try allocator.alloc(CandidateStamp, out.candidates.len);
    @memset(out.cand_stamps, .{});
    var unreadable: std.ArrayList(u32) = .empty;
    defer unreadable.deinit(allocator);
    var fallback: std.ArrayList(u32) = .empty;
    defer fallback.deinit(allocator);
    for (out.candidates, 0..) |cand, i| {
        const cand_idx: u32 = @intCast(i);
        out.cand_stamps[i] = try statCandidateStamp(io, brain_dir, cand);
        try indexOneSubagentsDir(
            io,
            brain_dir,
            allocator,
            cand,
            cand_idx,
            &unreadable,
            &fallback,
            &out.by_lower_name,
        );
    }
    out.unreadable_dirs = try unreadable.toOwnedSlice(allocator);
    out.fallback_dirs = try fallback.toOwnedSlice(allocator);
    return out;
}

fn indexOneSubagentsDir(
    io: std.Io,
    brain_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    cand: []const u8,
    cand_idx: u32,
    unreadable: *std.ArrayList(u32),
    fallback: *std.ArrayList(u32),
    by_lower: *std.StringHashMapUnmanaged(std.ArrayList(u32)),
) !void {
    const segs = [_][]const u8{ cand, ".system_generated", "subagents" };
    var subagents_dir = switch (try openSubdirChainFromDir(io, brain_dir, &segs, true)) {
        .absent => return,
        .non_canonical => return try unreadable.append(allocator, cand_idx),
        .unreadable => |err| {
            if (err == error.AccessDenied or err == error.PermissionDenied) {
                switch (try openSubdirChainFromDir(io, brain_dir, &segs, false)) {
                    .opened => |d| {
                        d.close(io);
                        return try fallback.append(allocator, cand_idx);
                    },
                    .absent => return,
                    .non_canonical, .unreadable => {},
                }
            }
            return try unreadable.append(allocator, cand_idx);
        },
        .opened => |d| d,
    };
    defer subagents_dir.close(io);
    if (!try scanSubagentsEntries(io, subagents_dir, allocator, cand_idx, by_lower)) {
        try fallback.append(allocator, cand_idx);
    }
}

fn scanSubagentsEntries(
    io: std.Io,
    subagents_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    cand_idx: u32,
    by_lower: *std.StringHashMapUnmanaged(std.ArrayList(u32)),
) !bool {
    var iter = subagents_dir.iterate();
    var seen: usize = 0;
    while (iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    }) |entry| {
        seen += 1;
        if (seen > parent_probe_entries_max) return false;
        if (entry.name.len <= 5) continue;
        if (!std.ascii.eqlIgnoreCase(entry.name[entry.name.len - 5 ..], ".json")) continue;
        try recordSubagentEntry(allocator, cand_idx, entry.name, by_lower);
    }
    return true;
}

fn recordSubagentEntry(
    allocator: std.mem.Allocator,
    cand_idx: u32,
    name: []const u8,
    by_lower: *std.StringHashMapUnmanaged(std.ArrayList(u32)),
) !void {
    const lower = try asciiLowerAlloc(allocator, name);
    const gop = by_lower.getOrPut(allocator, lower) catch |err| {
        allocator.free(lower);
        return err;
    };
    if (gop.found_existing) {
        allocator.free(lower);
    } else {
        gop.value_ptr.* = .empty;
    }
    const items = gop.value_ptr.items;
    if (items.len > 0 and items[items.len - 1] == cand_idx) return;
    try gop.value_ptr.append(allocator, cand_idx);
}

fn findSiblingParentCachedAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    child_id: []const u8,
    cache: ?*SummaryDbCache,
) !SiblingMatch {
    if (cache) |c| {
        const index = try c.getOrLoadSiblings(io, dir, allocator, brain_base);
        return index.query(io, dir, allocator, brain_base, child_id);
    }
    return findSiblingParentAlloc(io, dir, allocator, brain_base, child_id);
}

fn findSiblingParentAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    child_id: []const u8,
) !SiblingMatch {
    return findSiblingParentBoundedAlloc(
        io,
        dir,
        allocator,
        brain_base,
        child_id,
        parent_probe_entries_max,
    );
}

fn findSiblingParentBoundedAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    child_id: []const u8,
    entries_max: usize,
) !SiblingMatch {
    var brain_dir = (if (std.fs.path.isAbsolute(brain_base))
        std.Io.Dir.openDirAbsolute(io, brain_base, .{ .iterate = true })
    else
        dir.openDir(io, brain_base, .{ .iterate = true })) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .kind = .absent },
        error.Canceled => return err,
        else => return unreadableSiblingMatch("\x00sibling-brain-open\x00", child_id),
    };
    defer brain_dir.close(io);
    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |item| allocator.free(item);
        candidates.deinit(allocator);
    }
    const overflow_tag = "\x00sibling-probe-cap\x00";
    var entries_seen: usize = 0;
    var iter = brain_dir.iterate();
    while (iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return unreadableSiblingMatch("\x00sibling-brain-iter\x00", child_id),
    }) |entry| {
        entries_seen += 1;
        if (entries_seen > entries_max) {
            return unreadableSiblingMatch(overflow_tag, child_id);
        }
        if (!claude_parser.isUuid(entry.name)) continue;
        const kind = if (entry.kind == .unknown)
            (statPathKindNoSymlink(io, brain_dir, entry.name) catch |err| switch (err) {
                error.Canceled => return err,
                else => return unreadableSiblingMatch("\x00sibling-entry-stat\x00", child_id),
            }) orelse continue
        else
            entry.kind;
        if (kind != .directory and kind != .sym_link) continue;
        if (candidates.items.len >= parent_probe_max) {
            return unreadableSiblingMatch(overflow_tag, child_id);
        }
        try candidates.ensureUnusedCapacity(allocator, 1);
        candidates.appendAssumeCapacity(try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, candidates.items, {}, lessThanSlice);
    return statSiblingCandidates(io, brain_dir, allocator, candidates.items, child_id);
}

const SiblingScan = struct {
    first_parent: ?[]const u8 = null,
    first_mtime: i128 = 0,
    match_count: usize = 0,
    saw_unreadable: bool = false,
    saw_direct_child_entry: bool = false,
    content_hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    mtime_hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),

    fn noteUnreadable(
        self: *SiblingScan,
        tag: []const u8,
        cand: []const u8,
        mtime_ns: ?i128,
        direct_child: bool,
    ) void {
        self.saw_unreadable = true;
        if (direct_child) self.saw_direct_child_entry = true;
        self.content_hasher.update(tag);
        self.content_hasher.update(cand);
        self.mtime_hasher.update(tag);
        self.mtime_hasher.update(cand);
        hashOptMtime(&self.mtime_hasher, mtime_ns);
    }

    fn noteMatch(self: *SiblingScan, cand: []const u8, mtime_ns: i128) void {
        self.match_count += 1;
        if (self.match_count == 1) {
            self.first_parent = cand;
            self.first_mtime = mtime_ns;
            return;
        }
        if (self.match_count == 2) {
            hashSiblingConflict(
                &self.content_hasher,
                &self.mtime_hasher,
                self.first_parent.?,
                self.first_mtime,
            );
        }
        hashSiblingConflict(&self.content_hasher, &self.mtime_hasher, cand, mtime_ns);
    }

    fn probeCandidate(
        self: *SiblingScan,
        io: std.Io,
        brain_dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        cand: []const u8,
        file_name: []const u8,
    ) !void {
        var subagents_dir = switch (try openSubdirChainFromDir(
            io,
            brain_dir,
            &.{ cand, ".system_generated", "subagents" },
            false,
        )) {
            .absent => return,
            .non_canonical, .unreadable => {
                self.noteUnreadable("\x00sibling-dir-unreadable\x00", cand, null, false);
                return;
            },
            .opened => |d| d,
        };
        defer subagents_dir.close(io);
        const st = subagents_dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.FileNotFound, error.NotDir => return,
                error.Canceled => return err,
                else => {
                    self.noteUnreadable("\x00sibling-stat-unreadable\x00", cand, null, false);
                    return;
                },
            };
        if (st.kind != .file) {
            self.noteUnreadable("\x00sibling-non-regular\x00", cand, st.mtime.nanoseconds, true);
            return;
        }
        const exact = realPathMatchesTail(
            io,
            subagents_dir,
            allocator,
            file_name,
            &.{ cand, ".system_generated", "subagents", file_name },
        ) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                self.noteUnreadable(
                    "\x00sibling-realpath-err\x00",
                    cand,
                    st.mtime.nanoseconds,
                    true,
                );
                return;
            },
        };
        if (!exact) {
            self.noteUnreadable("\x00sibling-wrong-case\x00", cand, st.mtime.nanoseconds, true);
            return;
        }
        self.noteMatch(cand, st.mtime.nanoseconds);
    }

    fn finish(self: *SiblingScan, allocator: std.mem.Allocator) !SiblingMatch {
        if (self.match_count >= 2) {
            return .{
                .kind = .ambiguous,
                .worker_evidence = true,
                .saw_unreadable = self.saw_unreadable,
                .conflict_digest = digestOfSha256(&self.content_hasher),
                .conflict_mtime_digest = digestOfSha256(&self.mtime_hasher),
            };
        }
        if (self.saw_unreadable) {
            if (self.match_count == 1) {
                hashSiblingConflict(
                    &self.content_hasher,
                    &self.mtime_hasher,
                    self.first_parent.?,
                    self.first_mtime,
                );
            }
            return .{
                .kind = .unreadable,
                .worker_evidence = self.match_count >= 1 or self.saw_direct_child_entry,
                .saw_unreadable = true,
                .conflict_digest = digestOfSha256(&self.content_hasher),
                .conflict_mtime_digest = digestOfSha256(&self.mtime_hasher),
            };
        }
        if (self.match_count == 1) {
            return .{
                .kind = .found,
                .parent_id = try allocator.dupe(u8, self.first_parent.?),
                .parent_mtime_ns = self.first_mtime,
            };
        }
        return .{ .kind = .absent };
    }
};

fn statSiblingCandidates(
    io: std.Io,
    brain_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    candidates: []const []const u8,
    child_id: []const u8,
) !SiblingMatch {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{child_id});
    defer allocator.free(file_name);
    var scan = SiblingScan{};
    for (candidates) |cand| {
        try scan.probeCandidate(io, brain_dir, allocator, cand, file_name);
    }
    return scan.finish(allocator);
}

fn hashSiblingConflict(
    content_hasher: *std.crypto.hash.sha2.Sha256,
    mtime_hasher: *std.crypto.hash.sha2.Sha256,
    parent_id: []const u8,
    mtime_ns: i128,
) void {
    content_hasher.update("\x00sibling-conflict\x00");
    content_hasher.update(parent_id);
    var mtime_buf: [16]u8 = undefined;
    std.mem.writeInt(i128, &mtime_buf, mtime_ns, .big);
    mtime_hasher.update("\x00sibling-conflict\x00");
    mtime_hasher.update(parent_id);
    mtime_hasher.update(&mtime_buf);
}

fn probeSiblingParents(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    child_id: []const u8,
    cache: ?*SummaryDbCache,
    budget: *ByteBudget,
    result: *Discovery,
) !void {
    var match = try findSiblingParentCachedAlloc(io, dir, allocator, brain_base, child_id, cache);
    defer match.deinit(allocator);
    switch (match.kind) {
        .absent => {},
        .unreadable => {
            result.sibling_probe_unreadable = true;
            result.sibling_worker_evidence = match.worker_evidence;
            result.ancestry_digest = match.conflict_digest;
            result.ancestry_mtime_digest = match.conflict_mtime_digest;
        },
        .ambiguous => {
            result.sibling_ambiguous = true;
            result.sibling_probe_unreadable = match.saw_unreadable;
            result.sibling_worker_evidence = true;
            result.parent_cycle = true;
            result.ancestry_digest = match.conflict_digest;
            result.ancestry_mtime_digest = match.conflict_mtime_digest;
        },
        .found => {
            try probeParentSidecar(
                io,
                dir,
                allocator,
                brain_base,
                match.parent_id.?,
                child_id,
                budget,
                result,
            );
            if (result.subagent_state == .absent) {
                result.sibling_probe_unreadable = true;
                result.sibling_worker_evidence = true;
                var hashers = AncestryHashers{};
                hashers.noteTag("\x00sibling-vanished\x00", match.parent_id.?);
                hashOptMtime(&hashers.mtime, match.parent_mtime_ns);
                hashers.apply(result);
            } else if (result.subagent_state == .unreadable) {
                var hashers = AncestryHashers{};
                hashers.noteTag("\x00sibling-unreadable\x00", match.parent_id.?);
                hashOptMtime(&hashers.mtime, match.parent_mtime_ns);
                hashers.apply(result);
            }
        },
    }
}

const TranscriptHintKind = enum(u8) {
    user_input = 0,
    sender_parent = 1,
    no_sender = 2,
    absent = 3,
    unreadable = 4,
};

const TranscriptHint = struct {
    kind: TranscriptHintKind = .absent,
    sender: ?[]u8 = null,
    digest: [71]u8 = empty_digest,
    mtime_ns: ?i128 = null,
    bytes_read: usize = 0,

    fn deinit(self: *TranscriptHint, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.sender);
        self.* = undefined;
    }
};

pub const AncestryHashers = struct {
    content: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    mtime: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    touched: bool = false,

    fn noteHint(self: *AncestryHashers, conv_id: []const u8, hint: TranscriptHint) void {
        self.touched = true;
        self.content.update("\x00hop-hint\x00");
        self.content.update(conv_id);
        self.content.update(&.{@backingInt(hint.kind)});
        self.content.update(&hint.digest);
        self.mtime.update("\x00hop-hint\x00");
        self.mtime.update(conv_id);
        self.mtime.update(&.{@backingInt(hint.kind)});
        hashOptMtime(&self.mtime, hint.mtime_ns);
    }

    pub fn noteSidecar(
        self: *AncestryHashers,
        parent_id: []const u8,
        child_id: []const u8,
        read: ChildSidecarRead,
    ) void {
        self.touched = true;
        self.content.update("\x00hop-sidecar\x00");
        self.content.update(parent_id);
        self.content.update("\x00");
        self.content.update(child_id);
        self.content.update(&.{@backingInt(read.state)});
        self.content.update(&read.digest);
        self.mtime.update("\x00hop-sidecar\x00");
        self.mtime.update(parent_id);
        self.mtime.update("\x00");
        self.mtime.update(child_id);
        self.mtime.update(&.{@backingInt(read.state)});
        hashOptMtime(&self.mtime, read.mtime_ns);
    }

    fn noteTag(self: *AncestryHashers, tag: []const u8, conv_id: []const u8) void {
        self.touched = true;
        self.content.update(tag);
        self.content.update(conv_id);
        self.mtime.update(tag);
        self.mtime.update(conv_id);
    }

    pub fn noteAscent(
        self: *AncestryHashers,
        conv_id: []const u8,
        digest: [71]u8,
        mtime_digest: [71]u8,
    ) void {
        self.noteTag("\x00family-ascent\x00", conv_id);
        self.content.update(&digest);
        self.mtime.update(&mtime_digest);
    }

    fn apply(self: *AncestryHashers, result: *Discovery) void {
        if (!self.touched) return;
        result.ancestry_digest = digestOfSha256(&self.content);
        result.ancestry_mtime_digest = digestOfSha256(&self.mtime);
    }
};

fn hashOptMtime(hasher: *std.crypto.hash.sha2.Sha256, mtime_ns: ?i128) void {
    if (mtime_ns) |mt| {
        var buf: [16]u8 = undefined;
        std.mem.writeInt(i128, &buf, mt, .big);
        hasher.update(&.{1});
        hasher.update(&buf);
    } else {
        hasher.update(&.{0});
    }
}

fn finishUnresolvedRoot(
    allocator: std.mem.Allocator,
    hashers: *AncestryHashers,
    ancestors: []const []const u8,
    unreadable: bool,
    result: *Discovery,
) !void {
    hashers.apply(result);
    result.parent_cycle = true;
    if (unreadable) result.ancestor_unreadable = true;
    try copyAncestors(allocator, &result.ancestor_ids, ancestors);
}

fn resolveRootSession(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    child_id: []const u8,
    parent_id: []const u8,
    admission: ?*const core.Admission,
    cache: ?*SummaryDbCache,
    budget: *ByteBudget,
    result: *Discovery,
) !void {
    var visited: std.ArrayList([]u8) = .empty;
    defer {
        for (visited.items) |item| allocator.free(item);
        visited.deinit(allocator);
    }
    try visited.ensureUnusedCapacity(allocator, 1);
    visited.appendAssumeCapacity(try allocator.dupe(u8, child_id));
    var current = try allocator.dupe(u8, parent_id);
    defer allocator.free(current);
    var hashers = AncestryHashers{};
    for (0..ancestry_depth_max) |depth| {
        if (containsSlice(visited.items, current)) {
            hashers.noteTag("\x00hop-cycle\x00", current);
            return finishUnresolvedRoot(allocator, &hashers, visited.items[1..], false, result);
        }
        try visited.ensureUnusedCapacity(allocator, 1);
        visited.appendAssumeCapacity(try allocator.dupe(u8, current));
        const variants = try admittedVariants(io, dir, allocator, layout, current, admission);
        result.queried_variants[depth] = variants;
        const step = try advanceRootHop(
            io,
            dir,
            allocator,
            layout.brain_base.?,
            &current,
            variants,
            cache,
            budget,
            &hashers,
            result,
        );
        switch (step) {
            .reached_root => break,
            .ascend => {},
            .conflict => |unreadable| return finishUnresolvedRoot(
                allocator,
                &hashers,
                visited.items[1..],
                unreadable,
                result,
            ),
        }
    } else {
        hashers.noteTag("\x00hop-depth-limit\x00", current);
        if (!containsSlice(visited.items, current)) {
            try visited.ensureUnusedCapacity(allocator, 1);
            visited.appendAssumeCapacity(try allocator.dupe(u8, current));
        }
        return finishUnresolvedRoot(allocator, &hashers, visited.items[1..], false, result);
    }
    hashers.apply(result);
    try copyAncestors(allocator, &result.ancestor_ids, visited.items[1..]);
    result.root_session_id = try allocator.dupe(u8, current);
}

const RootHopOutcome = union(enum) {
    reached_root,
    ascend,
    conflict: bool,
};

fn advanceRootHop(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    current: *[]u8,
    variants: VariantSet,
    cache: ?*SummaryDbCache,
    budget: *ByteBudget,
    hashers: *AncestryHashers,
    result: *Discovery,
) !RootHopOutcome {
    var next_step = try resolveNextAncestorHop(
        io,
        dir,
        allocator,
        brain_base,
        current.*,
        variants,
        cache,
        budget,
        hashers,
        result,
    );
    defer next_step.deinit(allocator);
    if (next_step.transcript_absent) result.parent_transcript_absent = true;
    return switch (next_step.action) {
        .reached_root => .reached_root,
        .conflict => .{ .conflict = next_step.unreadable },
        .ascend => blk: {
            const next_copy = try allocator.dupe(u8, next_step.next_parent.?);
            allocator.free(current.*);
            current.* = next_copy;
            break :blk .ascend;
        },
    };
}

const HopResolution = struct {
    action: enum { reached_root, ascend, conflict } = .reached_root,
    next_parent: ?[]u8 = null,
    unreadable: bool = false,
    transcript_absent: bool = false,

    fn deinit(self: *HopResolution, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.next_parent);
        self.* = undefined;
    }
};

fn resolveSiblingHop(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    current: []const u8,
    cache: ?*SummaryDbCache,
    transcript_absent: bool,
    hashers: *AncestryHashers,
    next_parent: *?[]u8,
) !?HopResolution {
    var sib = try findSiblingParentCachedAlloc(io, dir, allocator, brain_base, current, cache);
    defer sib.deinit(allocator);
    switch (sib.kind) {
        .absent => {
            hashers.noteTag("\x00hop-sibling-absent\x00", current);
            return .{ .action = .reached_root, .transcript_absent = transcript_absent };
        },
        .unreadable => {
            hashers.noteTag("\x00hop-sibling-unreadable\x00", current);
            if (sib.conflict_digest) |d| hashers.content.update(&d);
            if (sib.conflict_mtime_digest) |m| hashers.mtime.update(&m);
            return .{
                .action = .conflict,
                .unreadable = true,
                .transcript_absent = transcript_absent,
            };
        },
        .ambiguous => {
            hashers.noteTag("\x00hop-sibling-ambiguous\x00", current);
            if (sib.conflict_digest) |d| hashers.content.update(&d);
            if (sib.conflict_mtime_digest) |m| hashers.mtime.update(&m);
            return .{
                .action = .conflict,
                .unreadable = true,
                .transcript_absent = transcript_absent,
            };
        },
        .found => {
            hashOptMtime(&hashers.mtime, sib.parent_mtime_ns);
            next_parent.* = sib.parent_id;
            sib.parent_id = null;
            return null;
        },
    }
}

fn resolveNextAncestorHop(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    current: []const u8,
    variants: VariantSet,
    cache: ?*SummaryDbCache,
    budget: *ByteBudget,
    hashers: *AncestryHashers,
    result: *Discovery,
) !HopResolution {
    var hint =
        try peekTranscriptHintsAlloc(io, dir, allocator, brain_base, current, variants, budget);
    defer hint.deinit(allocator);
    result.ancestry_bytes +|= hint.bytes_read;
    hashers.noteHint(current, hint);
    const transcript_absent = hint.kind == .absent;
    var next_parent: ?[]u8 = null;
    defer freeOpt(allocator, next_parent);
    switch (hint.kind) {
        .user_input => return .{ .action = .reached_root },
        .unreadable => return .{ .action = .conflict, .unreadable = true },
        .sender_parent => {
            next_parent = hint.sender;
            hint.sender = null;
        },
        .no_sender, .absent => {
            if (try resolveSiblingHop(
                io,
                dir,
                allocator,
                brain_base,
                current,
                cache,
                transcript_absent,
                hashers,
                &next_parent,
            )) |done| return done;
        },
    }
    var verified = try readChildSidecarForParentBounded(
        io,
        dir,
        allocator,
        brain_base,
        next_parent.?,
        current,
        budget,
    );
    defer verified.deinit(allocator);
    result.ancestry_bytes +|= verified.bytes_len;
    hashers.noteSidecar(next_parent.?, current, verified);
    if (verified.info == null) {
        return .{
            .action = .conflict,
            .unreadable = true,
            .transcript_absent = transcript_absent,
        };
    }
    const out = next_parent;
    next_parent = null;
    return .{
        .action = .ascend,
        .next_parent = out,
        .transcript_absent = transcript_absent,
    };
}

pub const ParentStep = struct {
    action: enum { reached_root, ascend, conflict } = .reached_root,
    parent_id: ?[]u8 = null,
    bytes_read: usize = 0,
    ancestor_opened: usize = 0,
    digest: [71]u8,
    mtime_digest: [71]u8,

    pub fn deinit(self: *ParentStep, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.parent_id);
        self.* = undefined;
    }
};

pub fn resolveVerifiedParentStepAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
    max_bytes: ?usize,
) !ParentStep {
    var opened: usize = 0;
    var budget = ByteBudget{ .limit = max_bytes, .ancestor_opened = &opened };
    var hashers = AncestryHashers{};
    var scratch = Discovery{};
    defer scratch.deinit(allocator);
    var hop = try resolveNextAncestorHop(
        io,
        dir,
        allocator,
        brain_base,
        conv_id,
        .full,
        null,
        &budget,
        &hashers,
        &scratch,
    );
    defer hop.deinit(allocator);
    const parent = hop.next_parent;
    hop.next_parent = null;
    return .{
        .action = switch (hop.action) {
            .reached_root => .reached_root,
            .ascend => .ascend,
            .conflict => .conflict,
        },
        .parent_id = parent,
        .bytes_read = scratch.ancestry_bytes,
        .ancestor_opened = opened,
        .digest = digestOfSha256(&hashers.content),
        .mtime_digest = digestOfSha256(&hashers.mtime),
    };
}

fn containsSlice(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

pub const CanonicalLogLookup = union(enum) {
    found: []u8,
    absent,
    non_canonical,
};

pub fn resolveCanonicalLogInBrainClassified(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain: []const u8,
    conv_id: []const u8,
) !CanonicalLogLookup {
    var logs_dir = switch (try openCanonicalSubdirChain(
        io,
        dir,
        brain,
        &.{ conv_id, ".system_generated", "logs" },
        false,
    )) {
        .absent => return .absent,
        .non_canonical => return .non_canonical,
        .unreadable => |err| return err,
        .opened => |d| d,
    };
    defer logs_dir.close(io);
    var saw_non_canonical = false;
    for (transcript_variants) |name| {
        const kind = (try statPathKindNoSymlink(io, logs_dir, name)) orelse continue;
        if (kind == .file and try realPathMatchesTail(
            io,
            logs_dir,
            allocator,
            name,
            &.{ conv_id, ".system_generated", "logs", name },
        )) {
            return .{ .found = try std.fs.path.join(
                allocator,
                &.{ brain, conv_id, ".system_generated", "logs", name },
            ) };
        }
        saw_non_canonical = true;
    }
    return if (saw_non_canonical) .non_canonical else .absent;
}

pub fn resolveCanonicalLogInBrain(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    brain: []const u8,
    conv_id: []const u8,
) !?[]u8 {
    return switch (try resolveCanonicalLogInBrainClassified(allocator, io, dir, brain, conv_id)) {
        .found => |path| path,
        .absent, .non_canonical => null,
    };
}

fn peekTranscriptHintsAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
    variants: VariantSet,
    budget: *ByteBudget,
) !TranscriptHint {
    if (variants.count() == 0) return .{ .kind = .absent };
    var logs_dir = switch (try openCanonicalSubdirChain(
        io,
        dir,
        brain_base,
        &.{ conv_id, ".system_generated", "logs" },
        false,
    )) {
        .absent => return .{ .kind = .absent },
        .non_canonical, .unreadable => return .{ .kind = .unreadable },
        .opened => |d| d,
    };
    defer logs_dir.close(io);
    var saw_non_regular = false;
    var first_non_regular_mt: ?i128 = null;
    for (transcript_variants, 0..) |name, index| {
        if (!variants.isSet(index)) continue;
        switch (try openRegularInPinnedDir(io, logs_dir, name, budget.ancestor_opened)) {
            .absent => continue,
            .non_regular => |mt| {
                saw_non_regular = true;
                if (first_non_regular_mt == null) first_non_regular_mt = mt;
                continue;
            },
            .unreadable => |failure| return .{ .kind = .unreadable, .mtime_ns = failure.mtime_ns },
            .opened => |o| {
                defer o.file.close(io);
                return try readFirstRecordHintsAlloc(
                    io,
                    allocator,
                    name,
                    o.file,
                    o.stat.mtime.nanoseconds,
                    budget,
                );
            },
        }
    }
    if (saw_non_regular) return .{ .kind = .unreadable, .mtime_ns = first_non_regular_mt };
    return .{ .kind = .absent };
}

const HeaderLine = struct {
    bytes: []u8,
    had_newline: bool,
};

const HeaderLineReader = struct {
    failure_hasher: ?*std.crypto.hash.sha2.Sha256 = null,
    reader: *std.Io.Reader,
    buf: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    bytes_consumed: usize = 0,

    fn checkBudget(self: *HeaderLineReader, step: usize, max_total_bytes: ?usize) !void {
        if (max_total_bytes) |total_lim| {
            if (self.bytes_consumed +| step > total_lim) {
                self.bytes_consumed = total_lim +| 1;
                return error.ByteBudgetExceeded;
            }
        }
    }

    fn fillBuf(
        self: *HeaderLineReader,
        payload_len: usize,
        max_line_payload: usize,
        max_total_bytes: ?usize,
    ) !usize {
        const payload_rem = max_line_payload -| payload_len;
        var want = @min(self.buf.len, payload_rem +| 1);
        if (max_total_bytes) |total_lim| {
            const total_rem = total_lim -| self.bytes_consumed;
            want = @min(want, total_rem +| 1);
        }
        var writer = std.Io.Writer.fixed(self.buf[0..want]);
        while (writer.end == 0) {
            _ = self.reader.stream(&writer, .limited(want)) catch |err| switch (err) {
                error.EndOfStream => return 0,
                error.ReadFailed => return err,
                error.WriteFailed => unreachable,
            };
        }
        self.start = 0;
        self.end = writer.end;
        return writer.end;
    }

    fn nextLineAlloc(
        self: *HeaderLineReader,
        allocator: std.mem.Allocator,
        max_line_payload: usize,
        max_total_bytes: ?usize,
    ) !?HeaderLine {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var tail: []const u8 = &.{};
        errdefer if (self.failure_hasher) |hasher| {
            hashFrameHeader(hasher, 'P', out.items.len + tail.len);
            hasher.update(out.items);
            hasher.update(tail);
        };
        while (out.items.len <= max_line_payload) {
            if (max_total_bytes) |total_lim| {
                if (self.bytes_consumed > total_lim) return error.ByteBudgetExceeded;
            }
            if (self.start == self.end) {
                const n = try self.fillBuf(out.items.len, max_line_payload, max_total_bytes);
                if (n == 0) {
                    if (out.items.len == 0) return null;
                    return .{
                        .bytes = try out.toOwnedSlice(allocator),
                        .had_newline = false,
                    };
                }
            }
            const payload_rem = max_line_payload -| out.items.len;
            const avail = self.buf[self.start..self.end];
            const window = avail[0..@min(avail.len, payload_rem +| 1)];
            if (std.mem.indexOfScalar(u8, window, '\n')) |nl| {
                const step = nl + 1;
                try self.checkBudget(step, max_total_bytes);
                try out.appendSlice(allocator, window[0..nl]);
                self.start += step;
                self.bytes_consumed += step;
                return .{ .bytes = try out.toOwnedSlice(allocator), .had_newline = true };
            }
            if (avail.len > payload_rem) {
                const need = payload_rem +| 1;
                try self.checkBudget(need, max_total_bytes);
                tail = avail[0..need];
                self.start += need;
                self.bytes_consumed +|= need;
                return error.LineTooLong;
            }
            try self.checkBudget(avail.len, max_total_bytes);
            try out.appendSlice(allocator, avail);
            self.start = self.end;
            self.bytes_consumed += avail.len;
        }
        return error.LineTooLong;
    }
};

fn hashFramedSlice(hasher: *std.crypto.hash.sha2.Sha256, tag: u8, bytes: []const u8) void {
    hashFrameHeader(hasher, tag, bytes.len);
    hasher.update(bytes);
}

fn hashFrameHeader(hasher: *std.crypto.hash.sha2.Sha256, tag: u8, len: usize) void {
    var header: [9]u8 = undefined;
    header[0] = tag;
    std.mem.writeInt(u64, header[1..9], @intCast(len), .big);
    hasher.update(&header);
}

fn hashFramedLine(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8, had_newline: bool) void {
    hashFramedSlice(hasher, if (had_newline) 'N' else 'E', bytes);
}

fn headerInputCap(max_total: ?usize) usize {
    const header_cap = parent_header_line_max +| 1;
    return if (max_total) |lim| @min(lim, header_cap) else header_cap;
}

const LineHintResult = union(enum) {
    skip,
    neutral,
    unreadable,
    decided: TranscriptHint,
};

fn finishUnreadableHint(
    budget: *ByteBudget,
    hasher: *std.crypto.hash.sha2.Sha256,
    mtime_ns: i128,
    bytes_read: usize,
) !TranscriptHint {
    try budget.charge(bytes_read);
    return .{
        .kind = .unreadable,
        .digest = digestOfSha256(hasher),
        .mtime_ns = mtime_ns,
        .bytes_read = bytes_read,
    };
}

fn headerLineCap(line_num: usize, line_end_offset: usize) usize {
    if (line_num == 0) return parent_header_line_max;
    if (line_num >= claude_parser.prefix_lines_max) return 0;
    return claude_parser.prefix_bytes_max -| line_end_offset -| 1;
}

fn finishDecidedHint(
    allocator: std.mem.Allocator,
    decided: TranscriptHint,
    budget: *ByteBudget,
    hasher: *std.crypto.hash.sha2.Sha256,
    mtime_ns: i128,
    bytes_read: usize,
) !TranscriptHint {
    var out = decided;
    errdefer out.deinit(allocator);
    try budget.charge(bytes_read);
    out.digest = digestOfSha256(hasher);
    out.mtime_ns = mtime_ns;
    out.bytes_read = bytes_read;
    return out;
}

fn readFirstRecordHintsAlloc(
    io: std.Io,
    allocator: std.mem.Allocator,
    log_path: []const u8,
    file: std.Io.File,
    mtime_ns: i128,
    budget: *ByteBudget,
) !TranscriptHint {
    const max_total: ?usize = if (budget.limit != null) budget.remaining() else null;
    const input_cap = headerInputCap(max_total);
    const budget_bound = max_total != null and max_total.? <= parent_header_line_max +| 1;
    var raw = file.reader(io, &.{});
    var input = try core.SessionInput.init(allocator, log_path, &raw.interface, input_cap);
    defer input.deinit(allocator);
    const before = budget.used;
    defer budget.ancestor_min_budget = @max(
        budget.ancestor_min_budget,
        before +| input.minimumDecodedLimit(),
    );
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var reader = HeaderLineReader{ .reader = input.reader(), .failure_hasher = &hasher };
    hashFramedSlice(&hasher, 'V', std.fs.path.basename(log_path));
    var saw_neutral_first = false;
    var line_end_offset: usize = 0;
    var line_num: usize = 0;
    while (line_num <= claude_parser.prefix_lines_max) : (line_num += 1) {
        const max_line = headerLineCap(line_num, line_end_offset);
        const line = reader.nextLineAlloc(allocator, max_line, max_total) catch |err| {
            return handleHeaderReadError(
                err,
                raw.err,
                &input,
                budget,
                max_total,
                budget_bound,
                &hasher,
                mtime_ns,
                reader.bytes_consumed,
            );
        };
        const owned = line orelse {
            try budget.charge(reader.bytes_consumed);
            return finishHeaderEof(saw_neutral_first, &hasher, mtime_ns, reader.bytes_consumed);
        };
        defer allocator.free(owned.bytes);
        hashFramedLine(&hasher, owned.bytes, owned.had_newline);
        line_end_offset +|= owned.bytes.len + 1;
        if (!claude_parser.withinPrefix(line_num + 1, line_end_offset)) {
            return finishUnreadableHint(budget, &hasher, mtime_ns, reader.bytes_consumed);
        }
        const trimmed = std.mem.trim(u8, owned.bytes, " \t\r\n");
        if (trimmed.len == 0) continue;
        switch (try classifyHintLineAlloc(allocator, trimmed, line_num + 1, saw_neutral_first)) {
            .skip => {},
            .neutral => saw_neutral_first = true,
            .unreadable => {
                return finishUnreadableHint(budget, &hasher, mtime_ns, reader.bytes_consumed);
            },
            .decided => |decided| return finishDecidedHint(
                allocator,
                decided,
                budget,
                &hasher,
                mtime_ns,
                reader.bytes_consumed,
            ),
        }
    }
    return finishUnreadableHint(budget, &hasher, mtime_ns, reader.bytes_consumed);
}

fn finishHeaderEof(
    saw_neutral_first: bool,
    hasher: *std.crypto.hash.sha2.Sha256,
    mtime_ns: i128,
    bytes_read: usize,
) TranscriptHint {
    return .{
        .kind = if (saw_neutral_first) .unreadable else .no_sender,
        .digest = digestOfSha256(hasher),
        .mtime_ns = mtime_ns,
        .bytes_read = bytes_read,
    };
}

fn handleHeaderReadError(
    err: anyerror,
    raw_err: ?anyerror,
    input: *const core.SessionInput,
    budget: *ByteBudget,
    max_total: ?usize,
    budget_bound: bool,
    hasher: *std.crypto.hash.sha2.Sha256,
    mtime_ns: i128,
    bytes_consumed: usize,
) !TranscriptHint {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (raw_err) |io_err| if (io_err == error.Canceled) return error.Canceled;
    const mapped = input.sourceError(err);
    if (err == error.ByteBudgetExceeded) return error.SessionInputByteBoundExceeded;
    if (mapped == error.CompressedSessionInputByteBoundExceeded and budget_bound) {
        return error.SessionInputByteBoundExceeded;
    }
    const charged = if (max_total) |lim| @min(bytes_consumed, lim) else bytes_consumed;
    try budget.charge(charged);
    hashFramedSlice(hasher, 'X', @errorName(mapped));
    return .{
        .kind = .unreadable,
        .digest = digestOfSha256(hasher),
        .mtime_ns = mtime_ns,
        .bytes_read = charged,
    };
}

fn classifyHintLineAlloc(
    allocator: std.mem.Allocator,
    trimmed: []const u8,
    line_number: usize,
    saw_neutral_first: bool,
) !LineHintResult {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trimmed,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .neutral,
    };
    defer parsed.deinit();
    const obj = valueObject(parsed.value) orelse return .skip;
    const sig = claude_parser.signature(obj, line_number);
    switch (sig) {
        .codex, .claude, .pi => return .unreadable,
        .neutral => return .neutral,
        .antigravity => {},
    }
    if (saw_neutral_first) return .{ .decided = .{ .kind = .no_sender } };
    const step_index = integerField(obj, "step_index") orelse return .unreadable;
    const rec_type = stringField(obj, "type") orelse return .unreadable;
    if (step_index == 0 and std.mem.eql(u8, rec_type, "USER_INPUT")) {
        return .{ .decided = .{ .kind = .user_input } };
    }
    if (step_index == 0 and std.mem.eql(u8, rec_type, "SYSTEM_MESSAGE")) {
        if (stringField(obj, "content")) |content| {
            if (@import("antigravity_turns.zig").extractSystemMessageSender(content)) |sender| {
                return .{ .decided = .{
                    .kind = .sender_parent,
                    .sender = try allocator.dupe(u8, sender),
                } };
            }
        }
    }
    return .{ .decided = .{ .kind = .no_sender } };
}

pub fn parentTranscriptPresent(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    parent_id: []const u8,
    admission: ?*const core.Admission,
) !bool {
    return (try admittedVariants(io, dir, allocator, layout, parent_id, admission)).count() != 0;
}

fn admittedVariants(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    parent_id: []const u8,
    admission: ?*const core.Admission,
) !VariantSet {
    const brain_base = layout.brain_base orelse return .empty;
    const set = admission orelse return .full;
    if (set.excludesAntigravityId(parent_id)) return .empty;
    const discovered = set.antigravity_ancestry == .discovered and set.admits(layout.source_path);
    if (discovered and set.excluded_path == null and set.excluded_real_path == null) {
        return .full;
    }
    var variants: VariantSet = .empty;
    for (transcript_variants, 0..) |name, index| {
        const p = try std.fs.path.join(
            allocator,
            &.{ brain_base, parent_id, ".system_generated", "logs", name },
        );
        defer allocator.free(p);
        if (try set.excludesPath(io, dir, p)) continue;
        if (discovered or set.admits(p)) variants.set(index);
    }
    return variants;
}

pub fn digestOfSha256(hasher: *std.crypto.hash.sha2.Sha256) [71]u8 {
    var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    var encoded: [71]u8 = undefined;
    @memcpy(encoded[0..7], "sha256:");
    @memcpy(encoded[7..], &hex);
    return encoded;
}

fn digestOf(bytes: []const u8) [71]u8 {
    var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &raw, .{});
    const hex = std.fmt.bytesToHex(raw, .lower);
    var encoded: [71]u8 = undefined;
    @memcpy(encoded[0..7], "sha256:");
    @memcpy(encoded[7..], &hex);
    return encoded;
}

test "antigravity path identity, file URI decoder, and pbtxt title parser" {
    const allocator = std.testing.allocator;
    const id = "0a8b36b3-5fd2-47c6-98e4-908d21452104";
    const full = "/home/.gemini/antigravity-cli/brain/" ++ id ++
        "/.system_generated/logs/transcript_full.jsonl";
    const pid = PathIdentity.read(full);
    try std.testing.expect(pid.canonical_layout and !pid.is_compact);
    try std.testing.expectEqualStrings(id, pid.conversation_id.?);
    try std.testing.expectEqualStrings("/home/.gemini/antigravity-cli/brain", pid.brain_base.?);

    const compact = "/brain/" ++ id ++ "/.system_generated/logs/transcript.jsonl.zst";
    const cid = PathIdentity.read(compact);
    try std.testing.expect(cid.canonical_layout and cid.is_compact);

    const decoded = (try decodeFileUriAlloc(allocator, "file:///Users/tk/my%20repo/a%2Fb")).?;
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("/Users/tk/my repo/a/b", decoded);
    try std.testing.expect((try decodeFileUriAlloc(allocator, "file:///bad%00path")) == null);
    try std.testing.expect((try decodeFileUriAlloc(allocator, "https://example.com")) == null);

    const title = (try parseAnnotationTitleAlloc(
        allocator,
        "id: \"x\"\ntitle: \"Audit \\\"seq\\\"\\nline2\"\n",
    )).?;
    defer allocator.free(title);
    try std.testing.expectEqualStrings("Audit \"seq\"\nline2", title);
}

test "antigravity metadata normalizes both workspace tiers after decoding exactly once" {
    const allocator = std.testing.allocator;
    const child = "20000000-0000-4000-8000-000000000002";
    const path = "/brain/10000000-0000-4000-8000-000000000001/" ++
        ".system_generated/logs/transcript_full.jsonl";
    const prefix = "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":";
    const paths = [_][]const u8{
        "/work/a/%2e%2e/b",
        "/work/a/../b/",
        "/work%2Fa%2F.%2E//./b",
        "/work/b#notes/../../other",
        "/work/b?path=/../../other#here",
    };
    for ([_][]const u8{ "file://", "file://localhost" }) |scheme| {
        for (paths) |suffix| {
            const sidecar = try allocator.print(
                "{{\"conversationId\":\"{s}\",\"workspaceUris\":[\"{s}{s}\"]}}",
                .{ child, scheme, suffix },
            );
            defer allocator.free(sidecar);
            var info = (try parseSubagentSidecarAlloc(allocator, sidecar)).?;
            defer info.deinit(allocator);
            const body = try allocator.print("{s}{f}}}\n", .{
                prefix, std.json.fmt(sidecar, .{}),
            });
            defer allocator.free(body);
            var trace = try core.parseSessionTraceBytes(std.testing.io, allocator, path, body, 0, .{
                .as_of_ns = 0,
            });
            defer trace.deinit(allocator);
            try std.testing.expectEqualStrings("/work/b", info.cwd.?);
            try std.testing.expectEqualStrings("/work/b", trace.session.cwd.?);
        }
    }
    const literal = (try decodeFileUriAlloc(allocator, "file:///../a/%252E%252E/b")).?;
    defer allocator.free(literal);
    try std.testing.expectEqualStrings("/a/%2E%2E/b", literal);
    const encoded = (try decodeFileUriAlloc(allocator, "file:///repo%23a%3Fb")).?;
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("/repo#a?b", encoded);
}

test "antigravity metadata preserves protobuf strings across escapes and quoted parts" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Caf\\u00e9", "Café" },
        .{ "Caf\\303\\251", "Café" },
        .{ "Caf\\xC3\\Xa9", "Café" },
        .{ "\\a\\b\\f\\n\\r\\t\\v\\?", "\x07\x08\x0c\n\r\t\x0b?" },
        .{ "\\x3z\\x213\\7Z\\1234", "\x03z!3\x07ZS4" },
        .{ "\\U0001F680", "🚀" },
        .{ "\\uD83D\\uDE80", "🚀" },
        .{ "\\U0010ffff", "\u{10ffff}" },
        .{ "\\\"\\'\\\\", "\"'\\" },
        .{ "", "" },
    };
    for (cases) |case| {
        for ([_][]const u8{ "\"", "'" }) |quote| {
            const pbtxt = try allocator.print(
                "title: {0s}{1s}{0s} # continue\n '!'",
                .{ quote, case[0] },
            );
            defer allocator.free(pbtxt);
            const title = (try parseAnnotationTitleAlloc(allocator, pbtxt)).?;
            defer allocator.free(title);
            const expected = try allocator.print("{s}!", .{case[1]});
            defer allocator.free(expected);
            try std.testing.expectEqualStrings(expected, title);
        }
    }
}

test "antigravity metadata only reads a top-level title field" {
    const allocator = std.testing.allocator;
    const others = [_][]const u8{
        "section {\n title: \"nested\" \n}\n",
        "section: [< title: \"nested\" >, { text: '}#' }]\n",
        "# title: \"comment\" \nsubtitle: \"other\"\n",
        "[ext.title]: \"alias\" flags: title; data: '\\xff', ",
        "id: 'title: \"other\"' ",
    };
    for (others) |other| {
        const absent = try parseAnnotationTitleAlloc(allocator, other);
        defer freeOpt(allocator, absent);
        try std.testing.expect(absent == null);
        const pbtxt = try allocator.print("{s}title # note\n : 'root'; {s}", .{ other, other });
        defer allocator.free(pbtxt);
        const title = (try parseAnnotationTitleAlloc(allocator, pbtxt)).?;
        defer allocator.free(title);
        try std.testing.expectEqualStrings("root", title);
    }
}

test "antigravity metadata distinguishes unreadable titles while retaining annotation facts" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "annotations");
    const id = "20000000-0000-4000-8000-000000000002";
    const file = "annotations/" ++ id ++ ".pbtxt";
    const layout = PathIdentity.read("brain/" ++ id ++ "/.system_generated/logs/transcript.jsonl");
    const inputs = [_][]const u8{
        "info: \"hi\"",
        "title: \"broken",
        "title: '\xff'",
        "title: '\\xff'",
        "title: 3",
        "title",
        "title 'x'",
        "title: '\\q'",
        "title: '\\x'",
        "title: '\\400'",
        "title: 'a\nb'",
        "title: '\\uD800'",
        "title: '\\uD800\\u0000'",
        "title: '\\uDC00'",
        "title: '\\u1'",
        "title: '\\U00110000'",
        "title: 'x' garbage",
        "title: 'a' title: 'b'",
        "title: 'ok' '",
        "title: 'ok' extra {",
        "title: 'ok' extra { ]",
    };
    for (inputs, 0..) |bytes, i| {
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = bytes });
        const stat = try tmp.dir.statFile(io, file, .{});
        for ([_]bool{ false, true }) |broken_header| {
            var facts = if (broken_header)
                try readHeaderUnreadableDiscovery(io, tmp.dir, allocator, layout, bytes.len)
            else
                try readDiscovery(io, tmp.dir, allocator, layout, null, true, bytes.len);
            defer facts.deinit(allocator);
            const state: SidecarState = if (i == 0) .parsed else .unreadable;
            try std.testing.expectEqual(state, facts.annotation_state);
            try std.testing.expect(facts.title == null);
            try std.testing.expectEqual(bytes.len, facts.annotation_bytes);
            try std.testing.expectEqual(digestOf(bytes), facts.annotation_digest);
            try std.testing.expectEqual(stat.mtime.nanoseconds, facts.annotation_mtime_ns.?);
        }
    }
}

fn exerciseMetadataOom(allocator: std.mem.Allocator, dir: std.Io.Dir) !void {
    const cwd = (try decodeFileUriAlloc(allocator, "file:///a/b/%2E./c")).?;
    defer allocator.free(cwd);
    try std.testing.expectEqualStrings("/a/c", cwd);
    const id = "20000000-0000-4000-8000-000000000002";
    const layout = PathIdentity.read("brain/" ++ id ++ "/.system_generated/logs/transcript.jsonl");
    var cache = SummaryDbCache{ .allocator = allocator };
    defer cache.deinit(allocator);
    var facts = try readDiscoveryTrackedWithSummary(
        std.testing.io,
        dir,
        allocator,
        layout,
        null,
        true,
        null,
        null,
        null,
        &cache,
    );
    defer facts.deinit(allocator);
    try std.testing.expectEqualStrings("Café", facts.title.?);
    try std.testing.expectEqualStrings("Done", facts.summary_preview.?);
    try std.testing.expectEqual(1, facts.artifact_paths.items.len);
}

test "antigravity metadata propagates allocation failures through discovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "20000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(std.testing.io, "brain/" ++ id);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "brain/" ++ id ++ "/a.md", .data = "" });
    try core.sqlite_readonly.writeTestSummaryDb(
        std.testing.io,
        tmp.dir,
        std.testing.allocator,
        "conversation_summaries.db",
        id,
        "[\"file:///repo\"]",
        "Title",
        "Done",
    );
    try tmp.dir.createDirPath(std.testing.io, "annotations");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "annotations/20000000-0000-4000-8000-000000000002.pbtxt",
        .data = "title: \"Caf\\u00e9\" other: [{ title: 'ignored' }]",
    });
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseMetadataOom,
        .{tmp.dir},
    );
}

fn writeZstdSingleFrameAlloc(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const block: u24 = @as(u24, @intCast(payload.len)) * 8 + 1;
    try out.appendSlice(allocator, "\x28\xb5\x2f\xfd");
    try out.appendSlice(allocator, &[_]u8{
        0x20,
        @intCast(payload.len),
        @truncate(block),
        @truncate(block >> 8),
        @truncate(block >> 16),
    });
    try out.appendSlice(allocator, payload);
    return out.toOwnedSlice(allocator);
}

fn setupAncestryFixture(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator) !void {
    const r_id = "60000000-0000-4000-8000-000000000001";
    const m1_id = "60000000-0000-4000-8000-000000000002";
    const g1_id = "60000000-0000-4000-8000-000000000003";
    const m2_id = "60000000-0000-4000-8000-000000000004";
    const g2_id = "60000000-0000-4000-8000-000000000005";
    for ([_][]const u8{ r_id, m1_id, g1_id, m2_id, g2_id }) |cid| {
        const logs = try std.fmt.allocPrint(allocator, "brain/{s}/.system_generated/logs", .{cid});
        defer allocator.free(logs);
        try dir.createDirPath(io, logs);
        const subs = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/subagents",
            .{cid},
        );
        defer allocator.free(subs);
        try dir.createDirPath(io, subs);
    }
    const pairs = [_][2][]const u8{
        .{ r_id, m1_id },
        .{ m1_id, g1_id },
        .{ r_id, m2_id },
        .{ m2_id, g2_id },
    };
    for (pairs) |pair| {
        const sub = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/subagents/{s}.json",
            .{ pair[0], pair[1] },
        );
        defer allocator.free(sub);
        const data = try std.fmt.allocPrint(
            allocator,
            "{{\"conversationId\":\"{s}\",\"state\":\"FINISHED\"}}\n",
            .{pair[1]},
        );
        defer allocator.free(data);
        try dir.writeFile(io, .{ .sub_path = sub, .data = data });
    }
    const m1_line = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ r_id ++ " content=go\"}\n";
    const zst_bytes = try writeZstdSingleFrameAlloc(allocator, m1_line);
    defer allocator.free(zst_bytes);
    try dir.writeFile(io, .{
        .sub_path = "brain/" ++ m1_id ++ "/.system_generated/logs/transcript_full.jsonl.zst",
        .data = zst_bytes,
    });
    const pad = try allocator.alloc(u8, 20 * 1024);
    defer allocator.free(pad);
    @memset(pad, 'x');
    const big_line = try std.fmt.allocPrint(
        allocator,
        "{{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender={s} content={s}\"}}\n",
        .{ r_id, pad },
    );
    defer allocator.free(big_line);
    try dir.writeFile(io, .{
        .sub_path = "brain/" ++ m2_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = big_line,
    });
}

test "antigravity ancestry walk handles .zst and >16 KiB intermediate worker headers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupAncestryFixture(io, tmp.dir, allocator);
    const r_id = "60000000-0000-4000-8000-000000000001";
    const m1_id = "60000000-0000-4000-8000-000000000002";
    const g1_id = "60000000-0000-4000-8000-000000000003";
    const m2_id = "60000000-0000-4000-8000-000000000004";
    const g2_id = "60000000-0000-4000-8000-000000000005";
    const layout1 = PathIdentity.read(
        "brain/" ++ g1_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d1 = try readDiscovery(io, tmp.dir, allocator, layout1, m1_id, false, null);
    defer d1.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d1.root_session_id.?);
    const layout2 = PathIdentity.read(
        "brain/" ++ g2_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d2 = try readDiscovery(io, tmp.dir, allocator, layout2, m2_id, false, null);
    defer d2.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d2.root_session_id.?);
    try std.testing.expect(d2.ancestry_bytes >= 20 * 1024);
    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        readDiscovery(io, tmp.dir, allocator, layout2, m2_id, false, 2048),
    );
}

fn exerciseAncestryOom(allocator: std.mem.Allocator, dir: std.Io.Dir) !void {
    const g1_id = "60000000-0000-4000-8000-000000000003";
    const m1_id = "60000000-0000-4000-8000-000000000002";
    const layout = PathIdentity.read(
        "brain/" ++ g1_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(std.testing.io, dir, allocator, layout, m1_id, false, null);
    defer d.deinit(allocator);
}

test "antigravity ancestry walk propagates OOM and leaks no memory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupAncestryFixture(std.testing.io, tmp.dir, std.testing.allocator);
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseAncestryOom,
        .{tmp.dir},
    );
}

test "decodeFileUriAlloc rejects invalid percent-decoded UTF-8" {
    try std.testing.expect((try decodeFileUriAlloc(std.testing.allocator, "file:///work/%ff")) ==
        null);
}

test "PathIdentity.read resolves brain-relative canonical paths to dot" {
    const id = "60000000-0000-4000-8000-000000000001";
    const pid = PathIdentity.read(id ++ "/.system_generated/logs/transcript_full.jsonl");
    try std.testing.expect(pid.canonical_layout);
    try std.testing.expectEqualStrings(".", pid.brain_base.?);
}

test "PathIdentity preserves the encoding of UUID exports without inferring a brain" {
    const id = "60000000-0000-4000-8000-000000000001";
    for ([_][]const u8{ id ++ ".jsonl", "./" ++ id ++ ".jsonl.zst" }, 0..) |path, i| {
        const identity = PathIdentity.read(path);
        try std.testing.expectEqualStrings(id, identity.conversation_id.?);
        try std.testing.expectEqual(i == 1, identity.is_compressed);
        try std.testing.expect(!identity.canonical_layout);
        try std.testing.expect(identity.brain_base == null);
    }
}

test "Antigravity annotations follow the brain directory across dot components" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "60000000-0000-4000-8000-000000000001";
    const log = id ++ "/.system_generated/logs/transcript_full.jsonl";
    const title = "title: 'One'";
    try tmp.dir.createDirPath(io, "brain/" ++ id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "annotations");
    try tmp.dir.writeFile(io, .{ .sub_path = "annotations/" ++ id ++ ".pbtxt", .data = title });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ log,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"hi\"}\n",
    });
    for ([_][]const u8{
        "brain/" ++ log,
        "brain/./" ++ log,
        "./brain/././" ++ id ++ "/./.system_generated/./logs/./transcript_full.jsonl",
    }) |path| {
        var trace = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
        defer trace.deinit(allocator);
        const facts = trace.antigravity_discovery.?;
        try std.testing.expectEqual(.parsed, facts.annotation_state);
        try std.testing.expectEqualStrings("One", trace.session.thread_name.?);
        try std.testing.expectEqual(digestOf(title), facts.annotation_digest);
        try std.testing.expectEqual(title.len, facts.annotation_bytes);
    }
}

test "parentTranscriptPresent strictly respects Admission without live-disk bypass" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "60000000-0000-4000-8000-000000000011";
    const c_id = "60000000-0000-4000-8000-000000000012";
    const p_path = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const c_path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = p_path, .data = "{}\n" });
    var admission = try core.Admission.initAlloc(allocator, &.{c_path});
    defer admission.deinit(allocator);
    const layout = PathIdentity.read(c_path);
    try std.testing.expect(!try parentTranscriptPresent(
        io,
        tmp.dir,
        allocator,
        layout,
        p_id,
        &admission,
    ));
}

test "resolveRootSession flags broken ancestor sidecar instead of promoting intermediate root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "60000000-0000-4000-8000-000000000021";
    const m_id = "60000000-0000-4000-8000-000000000022";
    const g_id = "60000000-0000-4000-8000-000000000023";
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ r_id ++ " content=go\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ g_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ g_id ++ "\"}\n",
    });
    const layout = PathIdentity.read(
        "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, layout, m_id, false, null);
    defer d.deinit(allocator);
    try std.testing.expect(d.parent_cycle);
    try std.testing.expect(d.root_session_id == null);
}

test "readDiscovery rejects symlinked sidecar and annotation files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "60000000-0000-4000-8000-000000000031";
    const c_id = "60000000-0000-4000-8000-000000000032";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "annotations");
    try tmp.dir.writeFile(io, .{
        .sub_path = "real_sidecar.json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "real_ann.pbtxt", .data = "title: \"t\"\n" });
    try tmp.dir.symLink(
        io,
        "../../../../real_sidecar.json",
        "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .{},
    );
    try tmp.dir.symLink(io, "../real_ann.pbtxt", "annotations/" ++ c_id ++ ".pbtxt", .{});
    const layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, layout, p_id, false, null);
    defer d.deinit(allocator);
    try std.testing.expectEqual(SidecarState.unreadable, d.subagent_state);
    try std.testing.expectEqual(SidecarState.unreadable, d.annotation_state);
}

test "decodeFileUriAlloc rejects raw NUL and header walk avoids 64 KiB readahead overrun" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expect((try decodeFileUriAlloc(allocator, "file:///work/a\x00b")) == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "60000000-0000-4000-8000-000000000041";
    const w_id = "60000000-0000-4000-8000-000000000042";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/subagents");
    var root_buf: std.ArrayList(u8) = .empty;
    defer root_buf.deinit(allocator);
    try root_buf.appendSlice(
        allocator,
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"hi\"}\n",
    );
    const pad: [1000]u8 = @splat('a');
    const pad_line = "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"content\":\"" ++ pad ++ "\"}\n";
    for (0..80) |_| try root_buf.appendSlice(allocator, pad_line);
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = root_buf.items,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ w_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ w_id ++ "\"}\n",
    });
    const layout = PathIdentity.read(
        "brain/" ++ w_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, layout, r_id, false, 4096);
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d.root_session_id.?);
    try std.testing.expect(d.ancestry_bytes < 512);
}

test "readDiscovery rejects symlinked intermediate dirs and corrupt ancestor transcripts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const real_p = "60000000-0000-4000-8000-000000000051";
    const sym_p = "60000000-0000-4000-8000-000000000052";
    const c_id = "60000000-0000-4000-8000-000000000053";
    try tmp.dir.createDirPath(io, "brain/" ++ real_p ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ real_p ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ real_p ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ real_p ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "not-json\n",
    });
    try tmp.dir.symLink(io, real_p, "brain/" ++ sym_p, .{});
    const layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d_sym = try readDiscovery(io, tmp.dir, allocator, layout, sym_p, false, null);
    defer d_sym.deinit(allocator);
    try std.testing.expectEqual(SidecarState.unreadable, d_sym.subagent_state);

    var d_bad = try readDiscovery(io, tmp.dir, allocator, layout, real_p, false, null);
    defer d_bad.deinit(allocator);
    try std.testing.expect(d_bad.parent_cycle);
    try std.testing.expect(d_bad.root_session_id == null);
    try std.testing.expect(!std.mem.eql(u8, &empty_digest, &d_bad.ancestry_digest.?));
}

test "peekTranscriptHints falls back past symlinked transcript_full and matches typeless line 1" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "60000000-0000-4000-8000-000000000061";
    const m_id = "60000000-0000-4000-8000-000000000062";
    const g_id = "60000000-0000-4000-8000-000000000063";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ m_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ m_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ m_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ g_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ g_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/logs/transcript.jsonl",
        .data = "{\"step_index\":0,\"source\":\"MODEL\"}\n" ++
            "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"mid\"}\n",
    });
    try tmp.dir.symLink(
        io,
        "transcript.jsonl",
        "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .{},
    );
    const layout = PathIdentity.read(
        "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, layout, m_id, false, null);
    defer d.deinit(allocator);
    try std.testing.expect(!d.parent_cycle);
    try std.testing.expectEqualStrings(r_id, d.root_session_id.?);
}

test "findSiblingParentBoundedAlloc enforces total directory entry cap on non-UUID noise" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "60000000-0000-4000-8000-000000000071";
    const c_id = "60000000-0000-4000-8000-000000000072";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    for (0..4) |idx| {
        const noise = try std.fmt.allocPrint(allocator, "brain/noise-{d}.txt", .{idx});
        defer allocator.free(noise);
        try tmp.dir.writeFile(io, .{ .sub_path = noise, .data = "x" });
    }
    var ok = try findSiblingParentBoundedAlloc(io, tmp.dir, allocator, "brain", c_id, 5);
    defer ok.deinit(allocator);
    try std.testing.expectEqual(.found, ok.kind);
    try std.testing.expectEqualStrings(p_id, ok.parent_id.?);

    var capped = try findSiblingParentBoundedAlloc(io, tmp.dir, allocator, "brain", c_id, 4);
    defer capped.deinit(allocator);
    try std.testing.expectEqual(.unreadable, capped.kind);
}

test "sibling overflow digests are invariant to directory iteration order" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const child = "61000000-0000-4000-8000-000000000001";
    const Listing = struct {
        var reversed: bool = false;

        fn read(
            _: ?*anyopaque,
            reader: *std.Io.Dir.Reader,
            out: []std.Io.Dir.Entry,
        ) std.Io.Dir.Reader.Error!usize {
            if (reader.index > parent_probe_max + 1) {
                reader.state = .finished;
                return 0;
            }
            const i = if (reversed) parent_probe_max + 1 - reader.index else reader.index;
            reader.index += 1;
            const name = if (i == 0) "noise" else std.fmt.bufPrint(
                reader.buffer,
                "{d:0>8}-0000-4000-8000-000000000000",
                .{i},
            ) catch return error.SystemResources;
            out[0] = .{ .name = name, .kind = .directory, .inode = 0 };
            return 1;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRead = Listing.read;
    const ordered = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    const limit = parent_probe_max + 1;
    Listing.reversed = false;
    var a = try findSiblingParentBoundedAlloc(ordered, tmp.dir, allocator, ".", child, limit);
    defer a.deinit(allocator);
    Listing.reversed = true;
    var b = try findSiblingParentBoundedAlloc(ordered, tmp.dir, allocator, ".", child, limit);
    defer b.deinit(allocator);
    try std.testing.expectEqual(.unreadable, a.kind);
    try std.testing.expectEqual(.unreadable, b.kind);
    try std.testing.expectEqual(a.conflict_digest.?, b.conflict_digest.?);
    try std.testing.expectEqual(a.conflict_mtime_digest.?, b.conflict_mtime_digest.?);
}

test "ancestor hint reader skips non-object JSON and enforces 4 MiB withinPrefix parity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "60000000-0000-4000-8000-000000000081";
    const m_id = "60000000-0000-4000-8000-000000000082";
    const g_id = "60000000-0000-4000-8000-000000000083";
    for ([_][]const u8{ r_id, m_id, g_id }) |id| {
        const logs = try std.fmt.allocPrint(allocator, "brain/{s}/.system_generated/logs", .{id});
        defer allocator.free(logs);
        try tmp.dir.createDirPath(io, logs);
        const subs = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/subagents",
            .{id},
        );
        defer allocator.free(subs);
        try tmp.dir.createDirPath(io, subs);
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ m_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ m_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ g_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ g_id ++ "\"}\n",
    });
    const m_log = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = m_log,
        .data = "[]\nnull\n123\n{\"step_index\":0,\"source\":\"SYSTEM\"," ++
            "\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"[Message] sender=" ++
            r_id ++ " content=go\"}\n",
    });
    const g_layout = PathIdentity.read(
        "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d_ok = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_ok.deinit(allocator);
    try std.testing.expect(!d_ok.parent_cycle);
    try std.testing.expectEqualStrings(r_id, d_ok.root_session_id.?);

    const spaces = try allocator.alloc(u8, claude_parser.prefix_bytes_max + 16);
    defer allocator.free(spaces);
    @memset(spaces, ' ');
    const past_prefix = try std.fmt.allocPrint(
        allocator,
        "{s}\n{{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"late\"}}\n",
        .{spaces},
    );
    defer allocator.free(past_prefix);
    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = past_prefix });
    var d_late = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_late.deinit(allocator);
    try std.testing.expect(d_late.parent_cycle);
    try std.testing.expect(d_late.ancestor_unreadable);
    try std.testing.expect(d_late.root_session_id == null);
}

test "ancestor EOF hashes skipped JSON, probes EOF after 256 lines, and skips malformed prefix" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "60000000-0000-4000-8000-000000000091";
    const m_id = "60000000-0000-4000-8000-000000000092";
    const g_id = "60000000-0000-4000-8000-000000000093";
    for ([_][]const u8{ r_id, m_id, g_id }) |id| {
        const logs = try std.fmt.allocPrint(allocator, "brain/{s}/.system_generated/logs", .{id});
        defer allocator.free(logs);
        try tmp.dir.createDirPath(io, logs);
        const subs = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/subagents",
            .{id},
        );
        defer allocator.free(subs);
        try tmp.dir.createDirPath(io, subs);
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ m_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ m_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ g_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ g_id ++ "\"}\n",
    });
    const m_log = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const g_layout = PathIdentity.read(
        "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );

    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = "" });
    var d_empty = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_empty.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d_empty.root_session_id.?);

    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = "[]\n" });
    var d_arr = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_arr.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d_arr.root_session_id.?);
    try std.testing.expect(!std.mem.eql(u8, &d_empty.ancestry_digest.?, &d_arr.ancestry_digest.?));

    var lines_256: [3 * claude_parser.prefix_lines_max]u8 = undefined;
    for (0..claude_parser.prefix_lines_max) |i| @memcpy(lines_256[i * 3 .. i * 3 + 3], "[]\n");
    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = &lines_256 });
    var d_256 = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_256.deinit(allocator);
    try std.testing.expect(!d_256.parent_cycle);
    try std.testing.expectEqualStrings(r_id, d_256.root_session_id.?);

    try tmp.dir.writeFile(io, .{
        .sub_path = m_log,
        .data = "not-json\n{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"mid\"}\n",
    });
    var d_mal = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_mal.deinit(allocator);
    try std.testing.expect(!d_mal.parent_cycle);
    try std.testing.expectEqualStrings(r_id, d_mal.root_session_id.?);
}

test "sibling discovery flags self-parenting cycles and handles chmod 000 sidecars" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "60000000-0000-4000-8000-0000000000a1";
    const c_id = "60000000-0000-4000-8000-0000000000a2";
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ c_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const c_layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var self_cycle = try readDiscovery(io, tmp.dir, allocator, c_layout, null, false, null);
    defer self_cycle.deinit(allocator);
    try std.testing.expect(self_cycle.parent_cycle);
    try std.testing.expect(self_cycle.root_session_id == null);

    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    const p_sub = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json";
    try tmp.dir.writeFile(io, .{
        .sub_path = p_sub,
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    var locked = try tmp.dir.openFile(io, p_sub, .{});
    defer locked.close(io);
    try locked.setPermissions(io, .fromMode(0o000));
    defer locked.setPermissions(io, .fromMode(0o600)) catch |err| {
        std.debug.panic("restore sidecar permissions: {t}", .{err});
    };
    var amb = try readDiscovery(io, tmp.dir, allocator, c_layout, null, false, null);
    defer amb.deinit(allocator);
    try std.testing.expect(amb.sibling_ambiguous);
    try std.testing.expect(amb.parent_cycle);
    try std.testing.expect(!amb.sibling_probe_unreadable);
    try std.testing.expect(amb.ancestry_digest != null);
    try std.testing.expect(amb.ancestry_mtime_digest != null);
}

test "cancel in pinned dir and file opens closes handles exactly once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/f.json", .data = "{}\n" });

    const Probe = struct {
        var dir_opens: usize = 0;
        var dir_closes: usize = 0;
        var file_closes: usize = 0;
        var cancel_open_on: usize = 0;
        var cancel_dir_rp: bool = false;
        var cancel_file_rp: bool = false;

        fn openDir(
            ud: ?*anyopaque,
            d: std.Io.Dir,
            sub: []const u8,
            opts: std.Io.Dir.OpenOptions,
        ) std.Io.Dir.OpenError!std.Io.Dir {
            dir_opens += 1;
            if (dir_opens == cancel_open_on) return error.Canceled;
            return std.testing.io.vtable.dirOpenDir(ud, d, sub, opts);
        }

        fn closeDir(ud: ?*anyopaque, dirs: []const std.Io.Dir) void {
            dir_closes += dirs.len;
            std.testing.io.vtable.dirClose(ud, dirs);
        }

        fn dirRealPath(
            ud: ?*anyopaque,
            d: std.Io.Dir,
            out: []u8,
        ) std.Io.Dir.RealPathError!usize {
            if (cancel_dir_rp) return error.Canceled;
            return std.testing.io.vtable.dirRealPath(ud, d, out);
        }

        fn fileRealPath(
            ud: ?*anyopaque,
            f: std.Io.File,
            out: []u8,
        ) std.Io.File.RealPathError!usize {
            if (cancel_file_rp) return error.Canceled;
            return std.testing.io.vtable.fileRealPath(ud, f, out);
        }

        fn closeFile(ud: ?*anyopaque, files: []const std.Io.File) void {
            file_closes += files.len;
            std.testing.io.vtable.fileClose(ud, files);
        }
    };

    var vtable = io.vtable.*;
    vtable.dirOpenDir = Probe.openDir;
    vtable.dirClose = Probe.closeDir;
    vtable.dirRealPath = Probe.dirRealPath;
    vtable.fileRealPath = Probe.fileRealPath;
    vtable.fileClose = Probe.closeFile;
    const cancel_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };

    Probe.dir_opens = 0;
    Probe.dir_closes = 0;
    Probe.cancel_open_on = 2;
    Probe.cancel_dir_rp = false;
    try std.testing.expectError(
        error.Canceled,
        openSubdirChainFromDir(cancel_io, tmp.dir, &.{ "a", "b" }, false),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.dir_closes);

    Probe.dir_opens = 0;
    Probe.dir_closes = 0;
    Probe.cancel_open_on = 0;
    Probe.cancel_dir_rp = true;
    try std.testing.expectError(
        error.Canceled,
        openSubdirChainFromDir(cancel_io, tmp.dir, &.{ "a", "b" }, false),
    );
    try std.testing.expectEqual(@as(usize, 2), Probe.dir_closes);

    Probe.file_closes = 0;
    Probe.cancel_dir_rp = false;
    Probe.cancel_file_rp = true;
    var sub = try tmp.dir.openDir(io, "a/b", .{});
    defer sub.close(io);
    const open = openRegularInPinnedDir(cancel_io, sub, "f.json", null);
    try std.testing.expectError(error.Canceled, open);
    try std.testing.expectEqual(@as(usize, 1), Probe.file_closes);
}

test "search-only chmod 111 directories work for discovery and canonical log lookup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "60000000-0000-4000-8000-0000000000b1";
    const c_id = "60000000-0000-4000-8000-0000000000b2";
    try tmp.dir.createDirPath(io, "annotations");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "annotations/" ++ c_id ++ ".pbtxt",
        .data = "title: \"S\"\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const lock_paths = [_][]const u8{
        "annotations",
        "brain/" ++ p_id ++ "/.system_generated/logs",
        "brain/" ++ p_id ++ "/.system_generated/subagents",
        "brain/" ++ p_id ++ "/.system_generated",
    };
    var handles: [lock_paths.len]std.Io.Dir = undefined;
    var opened_count: usize = 0;
    defer {
        while (opened_count > 0) {
            opened_count -= 1;
            handles[opened_count].setPermissions(io, .fromMode(0o700)) catch |err| {
                std.debug.panic("restore permissions: {t}", .{err});
            };
            handles[opened_count].close(io);
        }
    }
    for (lock_paths, 0..) |lp, idx| {
        handles[idx] = try tmp.dir.openDir(io, lp, .{ .iterate = true });
        opened_count = idx + 1;
        try handles[idx].setPermissions(io, .fromMode(0o111));
    }
    const c_layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings(p_id, d.root_session_id.?);
    try std.testing.expectEqualStrings("S", d.title.?);
    try std.testing.expect(!d.parent_transcript_absent);

    const lookup = try resolveCanonicalLogInBrainClassified(allocator, io, tmp.dir, "brain", p_id);
    switch (lookup) {
        .found => |p| allocator.free(p),
        else => return error.TestUnexpectedResult,
    }
}

fn writeThreeLevelStub(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    r_id: []const u8,
    m_id: []const u8,
    g_id: []const u8,
) !void {
    for ([_][]const u8{ r_id, m_id, g_id }) |id| {
        const logs = try std.fmt.allocPrint(allocator, "brain/{s}/.system_generated/logs", .{id});
        defer allocator.free(logs);
        try dir.createDirPath(io, logs);
        const subs = try std.fmt.allocPrint(
            allocator,
            "brain/{s}/.system_generated/subagents",
            .{id},
        );
        defer allocator.free(subs);
        try dir.createDirPath(io, subs);
    }
    const r_log = try std.fmt.allocPrint(
        allocator,
        "brain/{s}/.system_generated/logs/transcript_full.jsonl",
        .{r_id},
    );
    defer allocator.free(r_log);
    try dir.writeFile(io, .{
        .sub_path = r_log,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    const r_sub = try std.fmt.allocPrint(
        allocator,
        "brain/{s}/.system_generated/subagents/{s}.json",
        .{ r_id, m_id },
    );
    defer allocator.free(r_sub);
    const r_sub_body = try std.fmt.allocPrint(
        allocator,
        "{{\"conversationId\":\"{s}\"}}\n",
        .{m_id},
    );
    defer allocator.free(r_sub_body);
    try dir.writeFile(io, .{ .sub_path = r_sub, .data = r_sub_body });
    const m_sub = try std.fmt.allocPrint(
        allocator,
        "brain/{s}/.system_generated/subagents/{s}.json",
        .{ m_id, g_id },
    );
    defer allocator.free(m_sub);
    const m_sub_body = try std.fmt.allocPrint(
        allocator,
        "{{\"conversationId\":\"{s}\"}}\n",
        .{g_id},
    );
    defer allocator.free(m_sub_body);
    try dir.writeFile(io, .{ .sub_path = m_sub, .data = m_sub_body });
}

test "ancestor header parity rejects >256 skipped lines and exact 4 MiB unterminated blanks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "60000000-0000-4000-8000-0000000000c1";
    const m_id = "60000000-0000-4000-8000-0000000000c2";
    const g_id = "60000000-0000-4000-8000-0000000000c3";
    try writeThreeLevelStub(io, tmp.dir, allocator, r_id, m_id, g_id);
    const m_log = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const g_layout = PathIdentity.read(
        "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var lines_257: [3 * (claude_parser.prefix_lines_max + 1)]u8 = undefined;
    for (0..claude_parser.prefix_lines_max + 1) |i| @memcpy(lines_257[i * 3 .. i * 3 + 3], "[]\n");
    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = &lines_257 });
    var d_257 = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_257.deinit(allocator);
    try std.testing.expect(d_257.parent_cycle and d_257.ancestor_unreadable);
    var t_257 = try core.parseSessionTrace(io, tmp.dir, allocator, m_log, .{});
    defer t_257.deinit(allocator);
    try std.testing.expect(t_257.session.lineage_conflict);
    try std.testing.expect(t_257.antigravity_limitations.worker_parent_unread);

    const exact_unterm = try allocator.alloc(u8, claude_parser.prefix_bytes_max);
    defer allocator.free(exact_unterm);
    exact_unterm[0] = '\n';
    @memset(exact_unterm[1..], ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = exact_unterm });
    var d_unterm = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_unterm.deinit(allocator);
    try std.testing.expect(d_unterm.parent_cycle and d_unterm.ancestor_unreadable);
    var t_unterm = try core.parseSessionTrace(io, tmp.dir, allocator, m_log, .{});
    defer t_unterm.deinit(allocator);
    try std.testing.expect(t_unterm.session.lineage_conflict);
    try std.testing.expect(t_unterm.antigravity_limitations.worker_parent_unread);

    exact_unterm[exact_unterm.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = m_log, .data = exact_unterm });
    var d_term = try readDiscovery(io, tmp.dir, allocator, g_layout, m_id, false, null);
    defer d_term.deinit(allocator);
    try std.testing.expect(!d_term.parent_cycle);
    try std.testing.expectEqualStrings(r_id, d_term.root_session_id.?);
    var t_term = try core.parseSessionTrace(io, tmp.dir, allocator, m_log, .{});
    defer t_term.deinit(allocator);
    try std.testing.expect(!t_term.session.lineage_conflict);
    try std.testing.expectEqualStrings(r_id, t_term.session.root_session_id.?);
    try std.testing.expectEqual(jsonl_core.default_max_line_bytes, parent_header_line_max);
}

test "sibling probe preserves worker evidence and binds unreadable state into ancestry mtime" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "61000000-0000-4000-8000-000000000001";
    const p2 = "61000000-0000-4000-8000-000000000002";
    const c_id = "61000000-0000-4000-8000-000000000009";
    const s_id = "61000000-0000-4000-8000-00000000000a";
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ s_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "ext_subs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const c_log = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const s_log = "brain/" ++ s_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const no_sender_line = "{\"step_index\":0,\"source\":\"MODEL\"," ++
        "\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"hi\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = c_log, .data = no_sender_line });
    try tmp.dir.writeFile(io, .{ .sub_path = s_log, .data = no_sender_line });

    const s_id_path = PathIdentity.read(s_log);
    const c_id_path = PathIdentity.read(c_log);
    var clean_s = try readDiscovery(io, tmp.dir, allocator, s_id_path, null, false, null);
    defer clean_s.deinit(allocator);
    try std.testing.expect(clean_s.ancestry_mtime_digest == null);

    try tmp.dir.symLink(
        io,
        "../../../ext_subs",
        "brain/" ++ p2 ++ "/.system_generated/subagents",
        .{},
    );
    var bad_c = try readDiscovery(io, tmp.dir, allocator, c_id_path, null, false, null);
    defer bad_c.deinit(allocator);
    try std.testing.expect(bad_c.sibling_probe_unreadable);
    try std.testing.expect(bad_c.sibling_worker_evidence);
    try std.testing.expect(bad_c.ancestry_mtime_digest != null);

    var parsed_c = try core.parseSessionTrace(io, tmp.dir, allocator, c_log, .{});
    defer parsed_c.deinit(allocator);
    try std.testing.expect(parsed_c.session.is_external_worker);
    try std.testing.expectEqualStrings("subagent", parsed_c.session.parent_relation.?);
    try std.testing.expect(parsed_c.session.lineage_conflict);

    var bad_s = try readDiscovery(io, tmp.dir, allocator, s_id_path, null, false, null);
    defer bad_s.deinit(allocator);
    try std.testing.expect(bad_s.sibling_probe_unreadable);
    try std.testing.expect(!bad_s.sibling_worker_evidence);
    try std.testing.expect(bad_s.ancestry_mtime_digest != null);
}

test "readBoundedFileInChain enforces exact sidecar byte limit and budget boundary" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "annotations");
    const exact_buf = try allocator.alloc(u8, sidecar_bytes_max);
    defer allocator.free(exact_buf);
    @memset(exact_buf, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "annotations/exact.pbtxt", .data = exact_buf });

    var exact_budget = ByteBudget{ .limit = sidecar_bytes_max };
    var ok = try readBoundedFileInChain(
        io,
        tmp.dir,
        allocator,
        ".",
        &.{"annotations"},
        "exact.pbtxt",
        &exact_budget,
    );
    defer ok.deinit(allocator);
    try std.testing.expectEqual(SidecarState.parsed, ok.state);
    try std.testing.expectEqual(sidecar_bytes_max, ok.bytes_read);
    try std.testing.expectEqual(sidecar_bytes_max, exact_budget.used);

    var short_budget = ByteBudget{ .limit = sidecar_bytes_max - 1 };
    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        readBoundedFileInChain(
            io,
            tmp.dir,
            allocator,
            ".",
            &.{"annotations"},
            "exact.pbtxt",
            &short_budget,
        ),
    );
}

test "HeaderLineReader separates per-line payload cap excluding newline from total budget" {
    const allocator = std.testing.allocator;
    {
        var fixed: std.Io.Reader = .fixed("0123456789abcdef\n");
        var hr = HeaderLineReader{ .reader = &fixed };
        const line = (try hr.nextLineAlloc(allocator, 16, null)).?;
        defer allocator.free(line.bytes);
        try std.testing.expectEqualStrings("0123456789abcdef", line.bytes);
        try std.testing.expectEqual(@as(usize, 17), hr.bytes_consumed);
    }
    {
        var fixed: std.Io.Reader = .fixed("0123456789abcdefX\n");
        var hr = HeaderLineReader{ .reader = &fixed };
        try std.testing.expectError(error.LineTooLong, hr.nextLineAlloc(allocator, 16, null));
    }
    {
        var fixed: std.Io.Reader = .fixed("0123456789abcdef\n");
        var hr = HeaderLineReader{ .reader = &fixed };
        try std.testing.expectError(
            error.ByteBudgetExceeded,
            hr.nextLineAlloc(allocator, 16, 16),
        );
    }
    {
        var fixed: std.Io.Reader = .fixed("0123456789abcdef\n");
        var hr = HeaderLineReader{ .reader = &fixed };
        const line = (try hr.nextLineAlloc(allocator, 16, 17)).?;
        defer allocator.free(line.bytes);
        try std.testing.expectEqualStrings("0123456789abcdef", line.bytes);
    }
    {
        var fixed: std.Io.Reader = .fixed("0123456789ab\n0123456789ab\n");
        var hr = HeaderLineReader{ .reader = &fixed };
        const l1 = (try hr.nextLineAlloc(allocator, 16, null)).?;
        defer allocator.free(l1.bytes);
        const l2 = (try hr.nextLineAlloc(allocator, 16, null)).?;
        defer allocator.free(l2.bytes);
        try std.testing.expectEqualStrings("0123456789ab", l1.bytes);
        try std.testing.expectEqualStrings("0123456789ab", l2.bytes);
    }
}

test "sibling scan flags symlinked brain UUID dir and ambiguous ancestor hop flags unreadable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "62000000-0000-4000-8000-000000000001";
    const p2 = "62000000-0000-4000-8000-000000000002";
    const mid = "62000000-0000-4000-8000-000000000003";
    const leaf = "62000000-0000-4000-8000-000000000004";
    const sym_p = "62000000-0000-4000-8000-000000000005";
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ mid ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ mid ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ leaf ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ mid ++ ".json",
        .data = "{\"conversationId\":\"" ++ mid ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p2 ++ "/.system_generated/subagents/" ++ mid ++ ".json",
        .data = "{\"conversationId\":\"" ++ mid ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ mid ++ "/.system_generated/subagents/" ++ leaf ++ ".json",
        .data = "{\"conversationId\":\"" ++ leaf ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ mid ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = "",
    });
    try tmp.dir.symLink(io, p1, "brain/" ++ sym_p, .{});

    const leaf_layout = PathIdentity.read(
        "brain/" ++ leaf ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var anc = try readDiscovery(io, tmp.dir, allocator, leaf_layout, mid, false, null);
    defer anc.deinit(allocator);
    try std.testing.expect(anc.parent_cycle);
    try std.testing.expect(anc.ancestor_unreadable);

    const solo_id = "62000000-0000-4000-8000-000000000006";
    try tmp.dir.createDirPath(io, "brain/" ++ solo_id ++ "/.system_generated/logs");
    const solo_layout = PathIdentity.read(
        "brain/" ++ solo_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var solo = try readDiscovery(io, tmp.dir, allocator, solo_layout, null, false, null);
    defer solo.deinit(allocator);
    try std.testing.expect(solo.sibling_probe_unreadable);
}

test "ancestor hint reader bounds skipped lines at 4 MiB and enforces step byte budget" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "63000000-0000-4000-8000-000000000001";
    const c_id = "63000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    const huge_len = claude_parser.prefix_bytes_max + 4096;
    const blanks = try allocator.alloc(u8, huge_len);
    defer allocator.free(blanks);
    @memset(blanks, '\n');
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .data = blanks,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const c_layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d.deinit(allocator);
    try std.testing.expect(d.ancestor_unreadable);
    try std.testing.expect(d.ancestry_bytes <= claude_parser.prefix_bytes_max + 64);

    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        resolveVerifiedParentStepAlloc(io, tmp.dir, allocator, "brain", p_id, 64),
    );
}

test "mode-000 wrong-case transcript_full falls back to compact transcript on case-folding hosts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "64000000-0000-4000-8000-000000000001";
    const c_id = "64000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ r_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    const upper_path = "brain/" ++ r_id ++ "/.system_generated/logs/TRANSCRIPT_FULL.JSONL";
    try tmp.dir.writeFile(io, .{ .sub_path = upper_path, .data = "ignored\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/logs/transcript.jsonl",
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
            "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ r_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const upper_file = try tmp.dir.openFile(io, upper_path, .{});
    defer upper_file.close(io);
    try upper_file.setPermissions(io, .fromMode(0o000));
    defer upper_file.setPermissions(io, .fromMode(0o644)) catch |err| {
        std.debug.panic("restore upper transcript permissions: {t}", .{err});
    };
    const c_layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(io, tmp.dir, allocator, c_layout, r_id, false, null);
    defer d.deinit(allocator);
    try std.testing.expect(!d.parent_cycle);
    try std.testing.expect(!d.ancestor_unreadable);
    try std.testing.expectEqualStrings(r_id, d.root_session_id.?);
}

test "HeaderLineReader enforces max_line_payload before lookahead byte budget and clamps cap" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(
        parent_header_line_max +| 1,
        headerInputCap(64 * 1024 * 1024 * 1024),
    );
    try std.testing.expectEqual(@as(usize, 512), headerInputCap(512));

    var exact_src = std.Io.Reader.fixed("0123456789abcdefXY\n");
    var exact_reader = HeaderLineReader{ .reader = &exact_src };
    try std.testing.expectError(
        error.LineTooLong,
        exact_reader.nextLineAlloc(allocator, 16, 17),
    );
    try std.testing.expectEqual(@as(usize, 17), exact_reader.bytes_consumed);

    var tight_src = std.Io.Reader.fixed("0123456789abcdefXY\n");
    var tight_reader = HeaderLineReader{ .reader = &tight_src };
    try std.testing.expectError(
        error.ByteBudgetExceeded,
        tight_reader.nextLineAlloc(allocator, 16, 16),
    );

    const multi = "line1\n" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n";
    var multi_src = std.Io.Reader.fixed(multi);
    var multi_reader = HeaderLineReader{ .reader = &multi_src };
    const first = (try multi_reader.nextLineAlloc(allocator, 64, 10)).?;
    defer allocator.free(first.bytes);
    try std.testing.expect(first.had_newline);
    try std.testing.expectEqual(@as(usize, 6), multi_reader.bytes_consumed);
    try std.testing.expectError(
        error.LineTooLong,
        multi_reader.nextLineAlloc(allocator, 0, 10),
    );
    try std.testing.expectEqual(@as(usize, 7), multi_reader.bytes_consumed);
}

test "ancestor header digest distinguishes blanks, NUL framing, and variant filename" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p_id = "65000000-0000-4000-8000-000000000001";
    const c_id = "65000000-0000-4000-8000-000000000002";
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p_id ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ c_id ++ "/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    });
    const full_log = "brain/" ++ p_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const compact_log = "brain/" ++ p_id ++ "/.system_generated/logs/transcript.jsonl";
    const c_layout = PathIdentity.read(
        "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );

    try tmp.dir.writeFile(io, .{ .sub_path = full_log, .data = "" });
    var d_empty = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d_empty.deinit(allocator);
    try tmp.dir.writeFile(io, .{ .sub_path = full_log, .data = "\n\n\n\n" });
    var d_blanks = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d_blanks.deinit(allocator);
    try std.testing.expect(
        !std.mem.eql(u8, &d_empty.ancestry_digest.?, &d_blanks.ancestry_digest.?),
    );

    try tmp.dir.writeFile(io, .{ .sub_path = full_log, .data = "bad\x00a\nb\n" });
    var d_nul1 = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d_nul1.deinit(allocator);
    try tmp.dir.writeFile(io, .{ .sub_path = full_log, .data = "bad\na\x00b\n" });
    var d_nul2 = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d_nul2.deinit(allocator);
    try std.testing.expect(!std.mem.eql(u8, &d_nul1.ancestry_digest.?, &d_nul2.ancestry_digest.?));

    const valid = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"root\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = full_log, .data = valid });
    var d_full = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d_full.deinit(allocator);
    try tmp.dir.deleteFile(io, full_log);
    try tmp.dir.writeFile(io, .{ .sub_path = compact_log, .data = valid });
    var d_compact = try readDiscovery(io, tmp.dir, allocator, c_layout, p_id, false, null);
    defer d_compact.deinit(allocator);
    try std.testing.expect(
        !std.mem.eql(u8, &d_full.ancestry_digest.?, &d_compact.ancestry_digest.?),
    );
}

test "headerLineCap stays within prefix budget and handleHeaderReadError checks budget_bound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try allocator.alloc(u8, claude_parser.prefix_bytes_max + 4096);
    defer allocator.free(big);
    big[0] = '\n';
    @memset(big[1..], 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.jsonl", .data = big });
    var file = try tmp.dir.openFile(io, "big.jsonl", .{});
    defer file.close(io);
    var exact_budget = ByteBudget{ .limit = claude_parser.prefix_bytes_max };
    var hint = try readFirstRecordHintsAlloc(io, allocator, "big.jsonl", file, 0, &exact_budget);
    defer hint.deinit(allocator);
    try std.testing.expect(hint.kind == .unreadable);
    try std.testing.expectEqual(claude_parser.prefix_bytes_max, exact_budget.used);

    var dummy_src = std.Io.Reader.fixed("");
    var input = try core.SessionInput.init(allocator, "c.jsonl.zst", &dummy_src, 1024);
    defer input.deinit(allocator);
    input.compressed.?.err = error.CompressedSessionInputByteBoundExceeded;
    var unbounded = ByteBudget{ .limit = null };
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var deg = try handleHeaderReadError(
        error.ReadFailed,
        null,
        &input,
        &unbounded,
        null,
        false,
        &hasher,
        0,
        64,
    );
    defer deg.deinit(allocator);
    try std.testing.expect(deg.kind == .unreadable);
    var tight = ByteBudget{ .limit = 1024 };
    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        handleHeaderReadError(
            error.ReadFailed,
            null,
            &input,
            &tight,
            1024,
            true,
            &hasher,
            0,
            64,
        ),
    );
}

test "resolveRootSession preserves ancestor_ids on cycles and conflicts for Admission" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r_id = "66000000-0000-4000-8000-000000000001";
    const m_id = "66000000-0000-4000-8000-000000000002";
    const g_id = "66000000-0000-4000-8000-000000000003";
    try writeThreeLevelStub(io, tmp.dir, allocator, r_id, m_id, g_id);
    const r_log = "brain/" ++ r_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const m_log = "brain/" ++ m_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const g_log = "brain/" ++ g_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ m_id ++ "/.system_generated/subagents/" ++ r_id ++ ".json",
        .data = "{\"conversationId\":\"" ++ r_id ++ "\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = r_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ m_id ++ " content=x\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = m_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ r_id ++ " content=x\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = g_log,
        .data = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
            "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ m_id ++ " content=x\"}\n",
    });
    var adm = try core.Admission.initAlloc(allocator, &.{ m_log, g_log });
    defer adm.deinit(allocator);
    var trace = try core.parseSessionTrace(io, tmp.dir, allocator, g_log, .{ .admission = &adm });
    defer trace.deinit(allocator);
    try std.testing.expect(trace.session.lineage_conflict);
    try std.testing.expect(trace.antigravity_limitations.worker_parent_missing);
    try std.testing.expectEqual(
        @as(usize, 2),
        trace.antigravity_discovery.?.ancestor_ids.items.len,
    );
}

fn expectChainResultTag(
    io: std.Io,
    res: PinnedDirResult,
    expected: std.meta.Tag(PinnedDirResult),
) !void {
    defer switch (res) {
        .opened => |d| {
            var opened = d;
            opened.close(io);
        },
        else => {},
    };
    try std.testing.expectEqual(expected, std.meta.activeTag(res));
}

fn dirMode000Enforced(io: std.Io, parent: std.Io.Dir, name: []const u8) bool {
    if (parent.openDir(io, name, .{ .iterate = true })) |probe| {
        var opened = probe;
        opened.close(io);
        return false;
    } else |_| return true;
}

test "openCanonicalSubdirChainFromDir maps unreadable wrong-case dir to non_canonical" {
    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Logs");
    if ((try statPathKindNoSymlink(io, tmp.dir, "logs")) != .directory) return;
    var dir = try tmp.dir.openDir(io, "Logs", .{ .iterate = true });
    defer {
        dir.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore permissions: {t}", .{err});
        };
        dir.close(io);
    }
    try dir.setPermissions(io, .fromMode(0o000));
    if (!dirMode000Enforced(io, tmp.dir, "Logs")) return;
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &.{"logs"}, false),
        .non_canonical,
    );
    try dir.setPermissions(io, .fromMode(0o111));
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &.{"logs"}, true),
        .non_canonical,
    );
    try std.testing.expect(!(try hasExactCaseChildDir(io, tmp.dir, "logs")));
}

test "openCanonicalSubdirChainFromDir checks ancestor case on unreadable exact-case leaf" {
    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".System_Generated/logs");
    if ((try statPathKindNoSymlink(io, tmp.dir, ".system_generated")) != .directory) return;
    var logs = try tmp.dir.openDir(io, ".System_Generated/logs", .{ .iterate = true });
    defer {
        logs.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore permissions: {t}", .{err});
        };
        logs.close(io);
    }
    try logs.setPermissions(io, .fromMode(0o000));
    if (!dirMode000Enforced(io, tmp.dir, ".System_Generated/logs")) return;
    const segs = [_][]const u8{ ".system_generated", "logs" };
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &segs, false),
        .non_canonical,
    );
    try logs.setPermissions(io, .fromMode(0o111));
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &segs, true),
        .non_canonical,
    );
    try tmp.dir.createDirPath(io, "exact/.system_generated/logs");
    var exact_logs = try tmp.dir.openDir(io, "exact/.system_generated/logs", .{ .iterate = true });
    defer {
        exact_logs.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore permissions: {t}", .{err});
        };
        exact_logs.close(io);
    }
    try exact_logs.setPermissions(io, .fromMode(0o000));
    const exact_segs = [_][]const u8{ "exact", ".system_generated", "logs" };
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &exact_segs, false),
        .unreadable,
    );
}

test "openSearchDir and openCanonicalSubdirChainFromDir reject mode 0000 and admit 0111" {
    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "exact/.system_generated/logs");
    var logs = try tmp.dir.openDir(io, "exact/.system_generated/logs", .{ .iterate = true });
    defer {
        logs.setPermissions(io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore permissions: {t}", .{err});
        };
        logs.close(io);
    }
    try logs.setPermissions(io, .fromMode(0o000));
    if (!dirMode000Enforced(io, tmp.dir, "exact/.system_generated/logs")) return;
    try std.testing.expectError(
        error.AccessDenied,
        openSearchDir(io, tmp.dir, "exact/.system_generated/logs", false),
    );
    const exact_segs = [_][]const u8{ "exact", ".system_generated", "logs" };
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &exact_segs, false),
        .unreadable,
    );
    try logs.setPermissions(io, .fromMode(0o444));
    try std.testing.expectError(
        error.AccessDenied,
        openSearchDir(io, tmp.dir, "exact/.system_generated/logs", false),
    );
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &exact_segs, false),
        .unreadable,
    );
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &exact_segs, true),
        .unreadable,
    );
    try logs.setPermissions(io, .fromMode(0o111));
    var searchable = try openSearchDir(io, tmp.dir, "exact/.system_generated/logs", false);
    searchable.close(io);
    try expectChainResultTag(
        io,
        try openCanonicalSubdirChainFromDir(io, tmp.dir, &exact_segs, false),
        .opened,
    );
}

test "an overlong ancestor binds every charged prefix byte and excludes unread suffixes" {
    const allocator = std.testing.allocator;
    var data: [8200]u8 = @splat('a');
    for ([_]usize{ 1, 4095, 4096, 4097, 8192 }) |limit| {
        for ([_]usize{ 0, limit / 2, limit, limit + 1 }) |changed| {
            data[changed] = 'b';
            defer data[changed] = 'a';
            var expected = std.crypto.hash.sha2.Sha256.init(.{});
            hashFramedSlice(&expected, 'P', data[0 .. limit + 1]);
            var actual = std.crypto.hash.sha2.Sha256.init(.{});
            var src = std.Io.Reader.fixed(&data);
            var reader = HeaderLineReader{ .reader = &src, .failure_hasher = &actual };
            try std.testing.expectError(error.LineTooLong, reader.nextLineAlloc(
                allocator,
                limit,
                null,
            ));
            try std.testing.expectEqual(limit + 1, reader.bytes_consumed);
            try std.testing.expectEqual(digestOfSha256(&expected), digestOfSha256(&actual));
        }
    }
}

test "bounded discovery retains failed sidecar prefixes and propagates cancellation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes: [4098]u8 = @splat('a');
    try tmp.dir.createDirPath(io, "d");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/file.json", .data = &bytes });
    try tmp.dir.createDirPath(io, "annotations");
    const id = "20000000-0000-4000-8000-000000000002";
    const layout = PathIdentity.read("brain/" ++ id ++ "/.system_generated/logs/transcript.jsonl");
    try tmp.dir.writeFile(io, .{ .sub_path = "annotations/" ++ id ++ ".pbtxt", .data = &bytes });
    const Probe = struct {
        var fail_at: usize = 0;
        var failure: std.Io.File.ReadPositionalError = error.InputOutput;

        fn read(
            ud: ?*anyopaque,
            file: std.Io.File,
            data: []const []u8,
            offset: u64,
        ) std.Io.File.ReadPositionalError!usize {
            if (offset >= fail_at) return failure;
            const n = @min(data[0].len, fail_at - @as(usize, @intCast(offset)));
            return std.testing.io.vtable.fileReadPositional(ud, file, &.{data[0][0..n]}, offset);
        }
    };
    var vtable = io.vtable.*;
    vtable.fileReadPositional = Probe.read;
    const fault: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    Probe.failure = error.InputOutput;
    for ([_]usize{ 1, 4095, 4096, 4097 }) |len| {
        Probe.fail_at = len;
        var budget = ByteBudget{ .used = 2, .limit = bytes.len + 2 };
        var result = try readBoundedFileInChain(
            fault,
            tmp.dir,
            allocator,
            ".",
            &.{"d"},
            "file.json",
            &budget,
        );
        defer result.deinit(allocator);
        try std.testing.expectEqual(SidecarState.unreadable, result.state);
        try std.testing.expect(result.bytes == null);
        try std.testing.expectEqual(len, result.bytes_read);
        try std.testing.expectEqual(digestOf(bytes[0..len]), result.digest);
        try std.testing.expectEqual(len + 2, budget.used);
        try std.testing.expectError(error.SessionInputByteBoundExceeded, budget.charge(bytes.len));
        var facts = try readHeaderUnreadableDiscovery(fault, tmp.dir, allocator, layout, bytes.len);
        defer facts.deinit(allocator);
        try std.testing.expectEqual(SidecarState.unreadable, facts.annotation_state);
        try std.testing.expectEqual(len, facts.annotation_bytes);
        try std.testing.expectEqual(digestOf(bytes[0..len]), facts.annotation_digest);
    }
    Probe.failure = error.Canceled;
    var budget: ByteBudget = .{};
    try std.testing.expectError(
        error.Canceled,
        readBoundedFileInChain(fault, tmp.dir, allocator, ".", &.{"d"}, "file.json", &budget),
    );
}

test "bounded discovery binds the first excess byte on sidecar growth" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [sidecar_bytes_max + 2]u8 = @splat('a');
    bytes[sidecar_bytes_max] = 'b';
    try tmp.dir.createDirPath(io, "d");
    const Probe = struct {
        var first: bool = true;

        fn stat(ud: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            var result = try std.testing.io.vtable.fileStat(ud, file);
            if (first) result.size = sidecar_bytes_max;
            first = false;
            return result;
        }
    };
    var vtable = io.vtable.*;
    vtable.fileStat = Probe.stat;
    const growth: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    for ([_]usize{ sidecar_bytes_max + 1, sidecar_bytes_max + 2 }) |grown_len| {
        try tmp.dir.writeFile(io, .{ .sub_path = "d/file.pbtxt", .data = bytes[0..grown_len] });
        Probe.first = true;
        var budget = ByteBudget{ .limit = sidecar_bytes_max + 1 };
        var result = try readBoundedFileInChain(
            growth,
            tmp.dir,
            allocator,
            ".",
            &.{"d"},
            "file.pbtxt",
            &budget,
        );
        defer result.deinit(allocator);
        try std.testing.expectEqual(SidecarState.unreadable, result.state);
        try std.testing.expectEqual(sidecar_bytes_max + 1, budget.used);
        try std.testing.expectEqual(sidecar_bytes_max + 1, result.bytes_read);
        try std.testing.expectEqual(digestOf(bytes[0 .. sidecar_bytes_max + 1]), result.digest);
    }
    Probe.first = true;
    var tight = ByteBudget{ .limit = sidecar_bytes_max };
    try std.testing.expectError(
        error.SessionInputByteBoundExceeded,
        readBoundedFileInChain(growth, tmp.dir, allocator, ".", &.{"d"}, "file.pbtxt", &tight),
    );
}

test "bounded discovery accounts for decoded ancestor bytes before a truncated frame" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "transcript.jsonl.zst";
    const complete = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\"," ++
        "\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n";
    for ([_][]const u8{ "\nabc", "\nabd", complete }) |prefix| {
        const frame = try writeZstdSingleFrameAlloc(allocator, prefix);
        defer allocator.free(frame);
        const joined = try std.mem.concat(allocator, u8, &.{ frame, "\x28\xb5\x2f" });
        defer allocator.free(joined);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = joined });
        const file = try tmp.dir.openFile(io, path, .{});
        defer file.close(io);
        var budget = ByteBudget{ .limit = 1024 };
        var hint = try readFirstRecordHintsAlloc(io, allocator, path, file, 0, &budget);
        defer hint.deinit(allocator);
        try std.testing.expectEqual(prefix.len, budget.used);
        try std.testing.expectEqual(prefix.len, hint.bytes_read);
        var expected = std.crypto.hash.sha2.Sha256.init(.{});
        hashFramedSlice(&expected, 'V', path);
        if (prefix[prefix.len - 1] == '\n') {
            try std.testing.expect(hint.kind == .user_input);
            hashFramedSlice(&expected, 'N', prefix[0 .. prefix.len - 1]);
        } else {
            try std.testing.expect(hint.kind == .unreadable);
            hashFramedSlice(&expected, 'N', "");
            hashFramedSlice(&expected, 'P', prefix[1..]);
            hashFramedSlice(&expected, 'X', "InvalidCompressedSession");
        }
        try std.testing.expectEqual(digestOfSha256(&expected), hint.digest);
    }
}

test "Antigravity discovery binds each ancestor to its admitted transcript variant" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "66000000-0000-4000-8000-000000000011";
    const mid = "66000000-0000-4000-8000-000000000012";
    const leaf = "66000000-0000-4000-8000-000000000013";
    try writeThreeLevelStub(io, tmp.dir, allocator, root, mid, leaf);
    const root_log = "brain/" ++ root ++ "/.system_generated/logs/transcript_full.jsonl";
    const plain = "brain/" ++ mid ++ "/.system_generated/logs/transcript_full.jsonl";
    const zipped = plain ++ ".zst";
    const compact = "brain/" ++ mid ++ "/.system_generated/logs/transcript.jsonl";
    const path = "brain/" ++ leaf ++ "/.system_generated/logs/transcript_full.jsonl";
    const msg = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=";
    const suffix = " content=go\"}\n";
    const middle = msg ++ root ++ suffix;
    const bytes = try writeZstdSingleFrameAlloc(allocator, middle);
    defer allocator.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = zipped, .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = compact, .data = middle });
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = msg ++ mid ++ suffix });
    try tmp.dir.writeFile(io, .{
        .sub_path = plain,
        .data = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
            "\"status\":\"DONE\"}\n",
    });
    var old = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
    defer old.deinit(allocator);
    try std.testing.expectEqualStrings(mid, old.session.root_session_id.?);
    for ([_][]const u8{ zipped, compact }) |selected| {
        var admission = try core.Admission.initAlloc(allocator, &.{ root_log, selected, path });
        defer admission.deinit(allocator);
        const options = core.TraceParseOptions{ .admission = &admission };
        var fresh = try core.parseSessionTrace(io, tmp.dir, allocator, path, options);
        defer fresh.deinit(allocator);
        try std.testing.expectEqualStrings(root, fresh.session.root_session_id.?);
        try std.testing.expect(!fresh.session.lineage_conflict);
        var replay = options;
        replay.antigravity_discovery = &old.antigravity_discovery.?;
        var changed = try core.parseSessionTrace(io, tmp.dir, allocator, path, replay);
        defer changed.deinit(allocator);
        try std.testing.expectEqualStrings(root, changed.session.root_session_id.?);
        try std.testing.expectEqual(
            fresh.antigravity_discovery_bytes,
            changed.antigravity_discovery_bytes,
        );
        replay.antigravity_discovery = &changed.antigravity_discovery.?;
        var hit = try core.parseSessionTrace(io, tmp.dir, allocator, path, replay);
        defer hit.deinit(allocator);
        try std.testing.expectEqual(0, hit.antigravity_discovery_bytes);
        try std.testing.expectEqualStrings(root, hit.session.root_session_id.?);
    }
}

test "Antigravity discovery reports a missing or corrupt selected ancestor despite a plain log" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "66000000-0000-4000-8000-000000000031";
    const mid = "66000000-0000-4000-8000-000000000032";
    const leaf = "66000000-0000-4000-8000-000000000033";
    try writeThreeLevelStub(io, tmp.dir, allocator, root, mid, leaf);
    const root_log = "brain/" ++ root ++ "/.system_generated/logs/transcript_full.jsonl";
    const mid_log = "brain/" ++ mid ++ "/.system_generated/logs/transcript_full.jsonl";
    const path = "brain/" ++ leaf ++ "/.system_generated/logs/transcript_full.jsonl";
    const msg = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=";
    const suffix = " content=go\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = mid_log, .data = msg ++ root ++ suffix });
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = msg ++ mid ++ suffix });
    var initial = try core.Admission.initAlloc(allocator, &.{ root_log, mid_log, path });
    defer initial.deinit(allocator);
    var clean = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{
        .admission = &initial,
    });
    defer clean.deinit(allocator);
    try std.testing.expect(!clean.session.lineage_conflict);
    const selected = root_log ++ ".zst";
    var admission = try core.Admission.initAlloc(allocator, &.{ selected, mid_log, path });
    defer admission.deinit(allocator);
    for ([_]bool{ false, true }) |corrupt| {
        if (corrupt) try tmp.dir.writeFile(io, .{ .sub_path = selected, .data = "broken" });
        var trace = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{
            .admission = &admission,
            .antigravity_discovery = &clean.antigravity_discovery.?,
        });
        defer trace.deinit(allocator);
        try std.testing.expect(trace.session.lineage_conflict);
        try std.testing.expectEqualStrings(mid, trace.session.control_parent_session_id.?);
        try std.testing.expectEqual(!corrupt, trace.antigravity_limitations.worker_parent_missing);
        try std.testing.expectEqual(corrupt, trace.antigravity_limitations.worker_parent_unread);
    }
}

test "corpus Admission excluding an ancestor reads zero bytes and avoids cache collisions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "66000000-0000-4000-8000-000000000041";
    const mid = "66000000-0000-4000-8000-000000000042";
    const leaf = "66000000-0000-4000-8000-000000000043";
    try writeThreeLevelStub(io, tmp.dir, allocator, root, mid, leaf);
    const root_log = "brain/" ++ root ++ "/.system_generated/logs/transcript_full.jsonl";
    const mid_log = "brain/" ++ mid ++ "/.system_generated/logs/transcript_full.jsonl";
    const path = "brain/" ++ leaf ++ "/.system_generated/logs/transcript_full.jsonl";
    const msg = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=";
    const suffix = " content=go\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = root_log, .data = "broken\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = mid_log, .data = msg ++ root ++ suffix });
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = msg ++ mid ++ suffix });
    var unrestricted = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{});
    defer unrestricted.deinit(allocator);
    try std.testing.expect(unrestricted.antigravity_limitations.worker_parent_unread);
    var adm = try core.Admission.initAlloc(allocator, &.{ mid_log, path });
    defer adm.deinit(allocator);
    var opened: usize = 0;
    var scoped = try core.parseSessionTrace(io, tmp.dir, allocator, path, .{
        .admission = &adm,
        .antigravity_discovery = &unrestricted.antigravity_discovery.?,
        .antigravity_ancestor_opened = &opened,
    });
    defer scoped.deinit(allocator);
    try std.testing.expect(scoped.session.lineage_conflict);
    try std.testing.expect(scoped.antigravity_limitations.worker_parent_missing);
    try std.testing.expect(!scoped.antigravity_limitations.worker_parent_unread);
    try std.testing.expectEqual(@as(usize, 1), opened);
}

test "a vanished ancestor sidecar retains its observed mtime separately from content" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "66000000-0000-4000-8000-000000000020";
    const parent = "66000000-0000-4000-8000-000000000021";
    const child = "66000000-0000-4000-8000-000000000022";
    try writeThreeLevelStub(io, tmp.dir, allocator, root, parent, child);
    const path = "brain/" ++ child ++ "/.system_generated/logs/transcript_full.jsonl";
    const layout = PathIdentity.read(path);
    var original = try readDiscovery(io, tmp.dir, allocator, layout, parent, false, null);
    defer original.deinit(allocator);
    try std.testing.expectEqualStrings(root, original.root_session_id.?);
    const Probe = struct {
        var seen: usize = 0;
        var mtime: i96 = 0;

        fn stat(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            var result = try std.testing.io.vtable.dirStatFile(ud, dir, name, options);
            if (std.mem.eql(u8, name, parent ++ ".json")) {
                seen += 1;
                if (seen == 2) return error.FileNotFound;
                result.mtime.nanoseconds = mtime;
            }
            return result;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirStatFile = Probe.stat;
    const race = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var digests: [2][71]u8 = undefined;
    var mtimes: [2][71]u8 = undefined;
    for (0..2) |i| {
        Probe.seen = 0;
        Probe.mtime = @intCast(i);
        var facts = try readDiscovery(race, tmp.dir, allocator, layout, parent, false, null);
        defer facts.deinit(allocator);
        try std.testing.expectEqual(2, Probe.seen);
        try std.testing.expect(facts.ancestor_unreadable and facts.root_session_id == null);
        digests[i] = facts.ancestry_digest.?;
        mtimes[i] = facts.ancestry_mtime_digest.?;
    }
    try std.testing.expectEqual(digests[0], digests[1]);
    try std.testing.expect(!std.mem.eql(u8, &mtimes[0], &mtimes[1]));
}

test "Antigravity discovery keeps worker evidence when a sibling disappears" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = "66000000-0000-4000-8000-000000000021";
    const child = "66000000-0000-4000-8000-000000000022";
    const folder = "brain/" ++ parent ++ "/.system_generated/subagents";
    const path = "brain/" ++ child ++ "/.system_generated/logs/transcript_full.jsonl";
    const msg = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"no sender\"}\n";
    try tmp.dir.createDirPath(io, folder);
    try tmp.dir.writeFile(io, .{
        .sub_path = folder ++ "/" ++ child ++ ".json",
        .data = "{\"conversationId\":\"" ++ child ++ "\"}\n",
    });
    const Probe = struct {
        var seen: usize = 0;

        fn stat(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            if (std.mem.eql(u8, name, child ++ ".json")) {
                seen += 1;
                if (seen == 2) return error.FileNotFound;
            }
            return std.testing.io.vtable.dirStatFile(ud, dir, name, options);
        }
    };
    Probe.seen = 0;
    var vtable = io.vtable.*;
    vtable.dirStatFile = Probe.stat;
    const race = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var trace = try core.parseSessionTraceBytes(race, allocator, path, msg, 0, .{
        .sidecar_dir = tmp.dir,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqual(2, Probe.seen);
    try std.testing.expect(trace.session.is_external_worker);
    try std.testing.expect(trace.session.lineage_conflict);
    try std.testing.expect(trace.session.root_session_id == null);
    try std.testing.expect(trace.session.control_parent_session_id == null);
    try std.testing.expect(trace.antigravity_limitations.worker_parent_unread);
    try std.testing.expect(trace.antigravity_discovery.?.ancestry_digest != null);
}

test "native pinned file opens remain nonblocking through the kind check" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sidecar.json", .data = "{}" });
    const result = try openRegularInPinnedDir(io, tmp.dir, "sidecar.json", null);
    const file = result.opened.file;
    defer file.close(io);
    try std.testing.expect(file.flags.nonblocking);
}

test "losing an annotation during open preserves its observed mtime" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "66000000-0000-4000-8000-000000000020";
    const layout = PathIdentity.read("brain/" ++ id ++ "/.system_generated/logs/transcript.jsonl");
    const file = "annotations/" ++ id ++ ".pbtxt";
    const Probe = struct {
        var cause: std.Io.File.OpenError = error.FileNotFound;
        fn open(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.OpenFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            if (std.mem.eql(u8, name, id ++ ".pbtxt")) return cause;
            return std.testing.io.vtable.dirOpenFile(ud, dir, name, options);
        }
    };
    var vtable = io.vtable.*;
    vtable.dirOpenFile = Probe.open;
    const race = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    try tmp.dir.createDirPath(io, "annotations");
    var missing = try readDiscovery(race, tmp.dir, allocator, layout, null, true, null);
    defer missing.deinit(allocator);
    try std.testing.expectEqual(.absent, missing.annotation_state);
    try std.testing.expect(missing.annotation_mtime_ns == null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "title: 'hello'" });
    const stat = try tmp.dir.statFile(io, file, .{});
    for ([_]std.Io.File.OpenError{ error.FileNotFound, error.NotDir, error.AccessDenied }) |cause| {
        Probe.cause = cause;
        var facts = try readDiscovery(race, tmp.dir, allocator, layout, null, true, null);
        defer facts.deinit(allocator);
        try std.testing.expectEqual(.unreadable, facts.annotation_state);
        try std.testing.expectEqual(stat.mtime.nanoseconds, facts.annotation_mtime_ns.?);
        try std.testing.expectEqual(0, facts.annotation_bytes);
    }
}

test "trailing path separators reject canonical and standalone transcript paths consistently" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "66000000-0000-4000-8000-000000000021";
    const logs = "brain/" ++ id ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(io, logs);
    const body = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"ok\"}\n";
    const block: u24 = body.len * 8 + 1;
    const zst_frame = "\x28\xb5\x2f\xfd" ++ [_]u8{ 0x20, body.len } ++
        [_]u8{ @truncate(block), @truncate(block >> 8), @truncate(block >> 16) } ++ body;
    for (transcript_variants) |name| {
        const sub = try std.fs.path.join(allocator, &.{ logs, name });
        defer allocator.free(sub);
        const data: []const u8 = if (std.mem.endsWith(u8, name, ".zst")) zst_frame else body;
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = data });
        for ([_][]const u8{ "/", "//" }) |slash| {
            const bad = try std.mem.concat(allocator, u8, &.{ sub, slash });
            defer allocator.free(bad);
            const pid = PathIdentity.read(bad);
            try std.testing.expect(!pid.canonical_layout);
            try std.testing.expect(!pid.is_compressed);
            try std.testing.expect(pid.conversation_id == null);
            try std.testing.expectError(
                error.NotDir,
                openTranscriptFileTracked(io, tmp.dir, bad, null),
            );
            try std.testing.expectError(
                error.NotDir,
                core.parseSessionTrace(io, tmp.dir, allocator, bad, .{}),
            );
        }
    }
    for ([_][]const u8{ id ++ ".jsonl/", id ++ ".jsonl.zst/", id ++ ".jsonl.zst//" }) |bad| {
        const pid = PathIdentity.read(bad);
        try std.testing.expect(!pid.canonical_layout);
        try std.testing.expect(!pid.is_compressed);
        try std.testing.expect(pid.conversation_id == null);
    }
}

test "unreadable sibling-discovered sidecar binds probed parent identity and stat mtime" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "66000000-0000-4000-8000-000000000051";
    const p2 = "66000000-0000-4000-8000-000000000052";
    const child = "66000000-0000-4000-8000-000000000053";
    const c_log = "brain/" ++ child ++ "/.system_generated/logs/transcript_full.jsonl";
    const s1 = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ child ++ ".json";
    const s2 = "brain/" ++ p2 ++ "/.system_generated/subagents/" ++ child ++ ".json";
    try tmp.dir.createDirPath(io, "brain/" ++ child ++ "/.system_generated/logs");
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{ .sub_path = c_log, .data = "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = s1, .data = "{bad" });
    const stamp: std.Io.Timestamp = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s };
    var f1 = try tmp.dir.openFile(io, s1, .{ .mode = .read_write });
    try f1.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
    f1.close(io);
    const layout = PathIdentity.read(c_log);
    var d1 = try readDiscovery(io, tmp.dir, allocator, layout, null, false, null);
    defer d1.deinit(allocator);
    try std.testing.expectEqual(SidecarState.unreadable, d1.subagent_state);
    try std.testing.expect(d1.ancestry_digest != null);
    try std.testing.expect(d1.ancestry_mtime_digest != null);
    try tmp.dir.deleteFile(io, s1);
    try tmp.dir.writeFile(io, .{ .sub_path = s2, .data = "{bad" });
    var f2 = try tmp.dir.openFile(io, s2, .{ .mode = .read_write });
    try f2.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
    f2.close(io);
    var d2 = try readDiscovery(io, tmp.dir, allocator, layout, null, false, null);
    defer d2.deinit(allocator);
    try std.testing.expectEqual(SidecarState.unreadable, d2.subagent_state);
    try std.testing.expect(!std.mem.eql(u8, &d1.ancestry_digest.?, &d2.ancestry_digest.?));
    try std.testing.expect(
        !std.mem.eql(u8, &d1.ancestry_mtime_digest.?, &d2.ancestry_mtime_digest.?),
    );
}

test "cached SiblingBrainIndex matches uncached findSiblingParentAlloc across states" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "66000000-0000-4000-8000-000000000061";
    const p2 = "66000000-0000-4000-8000-000000000062";
    const c_absent = "66000000-0000-4000-8000-000000000063";
    const c_found = "66000000-0000-4000-8000-000000000064";
    const c_ambig = "66000000-0000-4000-8000-000000000065";
    const c_dir = "66000000-0000-4000-8000-000000000066";
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ c_found ++ ".json",
        .data = "{}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ c_ambig ++ ".json",
        .data = "{}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p2 ++ "/.system_generated/subagents/" ++ c_ambig ++ ".json",
        .data = "{}",
    });
    try tmp.dir.createDirPath(
        io,
        "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ c_dir ++ ".json",
    );
    var cache = SummaryDbCache{ .allocator = allocator };
    defer cache.deinit(allocator);
    for ([_][]const u8{ c_absent, c_found, c_ambig, c_dir }) |cid| {
        var raw = try findSiblingParentAlloc(io, tmp.dir, allocator, "brain", cid);
        defer raw.deinit(allocator);
        var cached = try findSiblingParentCachedAlloc(io, tmp.dir, allocator, "brain", cid, &cache);
        defer cached.deinit(allocator);
        try std.testing.expectEqual(raw.kind, cached.kind);
        try std.testing.expectEqual(raw.parent_id != null, cached.parent_id != null);
        if (raw.parent_id) |p| try std.testing.expectEqualStrings(p, cached.parent_id.?);
        try std.testing.expectEqual(raw.conflict_digest, cached.conflict_digest);
        try std.testing.expectEqual(raw.conflict_mtime_digest, cached.conflict_mtime_digest);
    }
}

fn expectSiblingParity(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    cache: *SummaryDbCache,
    children: []const []const u8,
) !void {
    for (children) |cid| {
        var raw = try findSiblingParentAlloc(io, dir, allocator, "brain", cid);
        defer raw.deinit(allocator);
        var cached = try findSiblingParentCachedAlloc(io, dir, allocator, "brain", cid, cache);
        defer cached.deinit(allocator);
        try std.testing.expectEqual(raw.kind, cached.kind);
        try std.testing.expectEqual(raw.parent_mtime_ns, cached.parent_mtime_ns);
        try std.testing.expectEqual(raw.parent_id != null, cached.parent_id != null);
        if (raw.parent_id) |p| try std.testing.expectEqualStrings(p, cached.parent_id.?);
        try std.testing.expectEqual(raw.conflict_digest, cached.conflict_digest);
        try std.testing.expectEqual(raw.conflict_mtime_digest, cached.conflict_mtime_digest);
    }
}

fn setPathMtimeNs(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, ns: i96) !void {
    var f = try dir.openFile(io, sub_path, .{ .mode = .read_write });
    defer f.close(io);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ns } } });
}

fn removeEntryAny(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !void {
    dir.deleteFile(io, sub_path) catch |err| switch (err) {
        error.FileNotFound => {},
        error.IsDir => try dir.deleteTree(io, sub_path),
        else => return err,
    };
}

test "cached SiblingBrainIndex revalidates nested sidecar creates, edits, deletes, and chmods" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "77000000-0000-4000-8000-000000000001";
    const p2 = "77000000-0000-4000-8000-000000000002";
    const c1 = "77000000-0000-4000-8000-000000000011";
    const c2 = "77000000-0000-4000-8000-000000000012";
    const kids = [_][]const u8{ c1, c2 };
    const sub1 = "brain/" ++ p1 ++ "/.system_generated/subagents";
    const sub2 = "brain/" ++ p2 ++ "/.system_generated/subagents";
    try tmp.dir.createDirPath(io, sub1);
    try tmp.dir.createDirPath(io, "brain/" ++ p2);
    var cache = SummaryDbCache{ .allocator = allocator };
    defer cache.deinit(allocator);
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);

    const s1 = sub1 ++ "/" ++ c1 ++ ".json";
    try tmp.dir.writeFile(io, .{ .sub_path = s1, .data = "{}" });
    try setPathMtimeNs(io, tmp.dir, s1, 1_700_000_001 * std.time.ns_per_s);
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);

    try setPathMtimeNs(io, tmp.dir, s1, 1_700_000_099 * std.time.ns_per_s);
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);

    try tmp.dir.createDirPath(io, sub2);
    const s2 = sub2 ++ "/" ++ c1 ++ ".json";
    try tmp.dir.writeFile(io, .{ .sub_path = s2, .data = "{}" });
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);

    try tmp.dir.deleteFile(io, s1);
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);

    try tmp.dir.deleteFile(io, s2);
    try tmp.dir.createDirPath(io, s2);
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);
    try tmp.dir.deleteTree(io, s2);
    try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);

    if (builtin.os.tag != .windows) {
        var d1 = try tmp.dir.openDir(io, sub1, .{ .iterate = true });
        defer {
            d1.setPermissions(io, .fromMode(0o755)) catch |err| {
                std.debug.panic("restore permissions: {t}", .{err});
            };
            d1.close(io);
        }
        try d1.setPermissions(io, .fromMode(0o000));
        try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);
        try d1.setPermissions(io, .fromMode(0o111));
        try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);
        try d1.setPermissions(io, .fromMode(0o755));
        try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);
    }
}

test "seeded SiblingBrainIndex filesystem mutation simulator matches uncached oracle" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const parents = [_][]const u8{
        "88000000-0000-4000-8000-000000000001",
        "88000000-0000-4000-8000-000000000002",
        "88000000-0000-4000-8000-000000000003",
    };
    const kids = [_][]const u8{
        "88000000-0000-4000-8000-000000000011",
        "88000000-0000-4000-8000-000000000012",
        "88000000-0000-4000-8000-000000000013",
    };
    const seeds = [_]u64{ 0x51b1_0001, 0x51b1_0002, 0x51b1_0003, 0x51b1_0004 };
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "brain");
        for (parents) |p| {
            const p_dir = try std.fmt.allocPrint(
                allocator,
                "brain/{s}/.system_generated/subagents",
                .{p},
            );
            defer allocator.free(p_dir);
            try tmp.dir.createDirPath(io, p_dir);
        }
        var cache = SummaryDbCache{ .allocator = allocator };
        defer cache.deinit(allocator);
        for (0..12) |step| {
            const p = parents[rng.intRangeLessThan(usize, 0, parents.len)];
            const c = kids[rng.intRangeLessThan(usize, 0, kids.len)];
            const sidecar = try std.fmt.allocPrint(
                allocator,
                "brain/{s}/.system_generated/subagents/{s}.json",
                .{ p, c },
            );
            defer allocator.free(sidecar);
            const op = rng.intRangeLessThan(u8, 0, 4);
            switch (op) {
                0 => {
                    try removeEntryAny(io, tmp.dir, sidecar);
                    try tmp.dir.writeFile(io, .{ .sub_path = sidecar, .data = "{}" });
                    const ns = (@as(i96, 1_700_000_000) + @as(i96, @intCast(step + 1))) *
                        std.time.ns_per_s;
                    try setPathMtimeNs(io, tmp.dir, sidecar, ns);
                },
                1 => {
                    if (tmp.dir.statFile(io, sidecar, .{ .follow_symlinks = false })) |st| {
                        if (st.kind == .file) {
                            const ns = (@as(i96, 1_700_001_000) + @as(i96, @intCast(step * 7))) *
                                std.time.ns_per_s;
                            try setPathMtimeNs(io, tmp.dir, sidecar, ns);
                        }
                    } else |_| {}
                },
                2 => try removeEntryAny(io, tmp.dir, sidecar),
                else => {
                    try removeEntryAny(io, tmp.dir, sidecar);
                    try tmp.dir.createDirPath(io, sidecar);
                },
            }
            try expectSiblingParity(io, tmp.dir, allocator, &cache, &kids);
        }
    }
}

test "SiblingBrainIndex.build cleans up without double-free or leak on every OOM point" {
    const base_alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p1 = "99000000-0000-4000-8000-000000000001";
    const p2 = "99000000-0000-4000-8000-000000000002";
    const c1 = "99000000-0000-4000-8000-000000000011";
    try tmp.dir.createDirPath(io, "brain/" ++ p1 ++ "/.system_generated/subagents");
    try tmp.dir.createDirPath(io, "brain/" ++ p2 ++ "/.system_generated/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p1 ++ "/.system_generated/subagents/" ++ c1 ++ ".json",
        .data = "{}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "brain/" ++ p2 ++ "/.system_generated/subagents/" ++ c1 ++ ".json",
        .data = "{}",
    });
    var saw_oom = false;
    for (0..128) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
        const res = SiblingBrainIndex.build(io, tmp.dir, failing.allocator(), "brain");
        if (res) |idx_val| {
            var owned = idx_val;
            owned.deinit(failing.allocator());
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}
