const std = @import("std");
const jsonl_stream = @import("jsonl_core");
const claude_parser = @import("claude_parser.zig");
const core = @import("root.zig");

const stringField = claude_parser.stringField;
const objectField = claude_parser.objectField;
const valueObject = claude_parser.valueObject;
const valueArray = claude_parser.valueArray;
const integerField = claude_parser.integerField;
const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;

pub const sidecar_bytes_max: usize = 64 * 1024;
pub const parent_probe_max: usize = 4096;
pub const ancestry_depth_max: usize = 64;
pub const parent_header_line_max: usize = 16 * 1024 * 1024;
pub const empty_digest: [71]u8 = "sha256:".* ++ @as([64]u8, @splat('0'));

const transcript_variants = [_][]const u8{
    "transcript_full.jsonl",
    "transcript_full.jsonl.zst",
    "transcript.jsonl",
    "transcript.jsonl.zst",
};

pub const SidecarState = enum(u8) {
    absent = 0,
    unreadable = 1,
    parsed = 2,
};

pub const Limitations = struct {
    worker_parent_missing: bool = false,
    worker_parent_unread: bool = false,
    annotation_unreadable: bool = false,
};

pub const PathIdentity = struct {
    conversation_id: ?[]const u8 = null,
    brain_base: ?[]const u8 = null,
    is_compact: bool = false,
    canonical_layout: bool = false,

    pub fn read(path: []const u8) PathIdentity {
        const name = std.fs.path.basename(path);
        const stem = stripTranscriptExtension(name) orelse return .{};
        if (std.mem.eql(u8, stem, "transcript_full") or std.mem.eql(u8, stem, "transcript")) {
            const logs_dir = std.fs.path.dirname(path) orelse return .{};
            if (!std.mem.eql(u8, std.fs.path.basename(logs_dir), "logs")) return .{};
            const sys_dir = std.fs.path.dirname(logs_dir) orelse return .{};
            if (!std.mem.eql(u8, std.fs.path.basename(sys_dir), ".system_generated")) return .{};
            const conv_dir = std.fs.path.dirname(sys_dir) orelse return .{};
            const conv_id = std.fs.path.basename(conv_dir);
            if (!claude_parser.isUuid(conv_id)) return .{};
            return .{
                .conversation_id = conv_id,
                .brain_base = std.fs.path.dirname(conv_dir),
                .is_compact = std.mem.eql(u8, stem, "transcript"),
                .canonical_layout = true,
            };
        }
        if (claude_parser.isUuid(stem)) {
            return .{ .conversation_id = stem };
        }
        return .{};
    }

    pub fn layoutNamed(self: PathIdentity) bool {
        return self.conversation_id != null;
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
    subagent_state: SidecarState = .absent,
    subagent_digest: [71]u8 = empty_digest,
    subagent_mtime_ns: ?i128 = null,
    subagent_bytes: usize = 0,
    parent_id: ?[]u8 = null,
    root_session_id: ?[]u8 = null,
    cwd: ?[]u8 = null,
    agent_type: ?[]u8 = null,
    agent_role: ?[]u8 = null,
    worker_state: ?[]u8 = null,
    spawn_step_index: ?i64 = null,
    parent_cycle: bool = false,
    annotation_state: SidecarState = .absent,
    annotation_digest: [71]u8 = empty_digest,
    annotation_mtime_ns: ?i128 = null,
    annotation_bytes: usize = 0,
    title: ?[]u8 = null,
    child_sidecars_count: usize = 0,
    child_sidecars_digest: [71]u8 = empty_digest,
    child_sidecars_mtime_digest: ?[71]u8 = null,
    child_sidecars_bytes: usize = 0,

    pub fn totalBytes(self: Discovery) usize {
        return self.subagent_bytes +| self.annotation_bytes +| self.child_sidecars_bytes;
    }

    pub fn clone(self: Discovery, allocator: std.mem.Allocator) !Discovery {
        var copy = Discovery{
            .subagent_state = self.subagent_state,
            .subagent_digest = self.subagent_digest,
            .subagent_mtime_ns = self.subagent_mtime_ns,
            .subagent_bytes = self.subagent_bytes,
            .spawn_step_index = self.spawn_step_index,
            .parent_cycle = self.parent_cycle,
            .annotation_state = self.annotation_state,
            .annotation_digest = self.annotation_digest,
            .annotation_mtime_ns = self.annotation_mtime_ns,
            .annotation_bytes = self.annotation_bytes,
            .child_sidecars_count = self.child_sidecars_count,
            .child_sidecars_digest = self.child_sidecars_digest,
            .child_sidecars_mtime_digest = self.child_sidecars_mtime_digest,
            .child_sidecars_bytes = self.child_sidecars_bytes,
        };
        errdefer copy.deinit(allocator);
        copy.parent_id = try dupOpt(allocator, self.parent_id);
        copy.root_session_id = try dupOpt(allocator, self.root_session_id);
        copy.cwd = try dupOpt(allocator, self.cwd);
        copy.agent_type = try dupOpt(allocator, self.agent_type);
        copy.agent_role = try dupOpt(allocator, self.agent_role);
        copy.worker_state = try dupOpt(allocator, self.worker_state);
        copy.title = try dupOpt(allocator, self.title);
        return copy;
    }

    pub fn deinit(self: *Discovery, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.parent_id);
        freeOpt(allocator, self.root_session_id);
        freeOpt(allocator, self.cwd);
        freeOpt(allocator, self.agent_type);
        freeOpt(allocator, self.agent_role);
        freeOpt(allocator, self.worker_state);
        freeOpt(allocator, self.title);
        self.* = undefined;
    }
};

pub fn decodeFileUriAlloc(allocator: std.mem.Allocator, uri: []const u8) !?[]u8 {
    const raw_path = if (std.mem.startsWith(u8, uri, "file:///"))
        uri["file://".len..]
    else if (std.mem.startsWith(u8, uri, "file://localhost/"))
        uri["file://localhost".len..]
    else
        return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw_path.len);
    var idx: usize = 0;
    while (idx < raw_path.len) {
        if (raw_path[idx] == '%') {
            if (idx + 2 >= raw_path.len) {
                out.deinit(allocator);
                return null;
            }
            const hi = hexDigit(raw_path[idx + 1]) orelse {
                out.deinit(allocator);
                return null;
            };
            const lo = hexDigit(raw_path[idx + 2]) orelse {
                out.deinit(allocator);
                return null;
            };
            const decoded: u8 = (hi << 4) | lo;
            if (decoded == 0) {
                out.deinit(allocator);
                return null;
            }
            try out.append(allocator, decoded);
            idx += 3;
            continue;
        }
        try out.append(allocator, raw_path[idx]);
        idx += 1;
    }
    return try out.toOwnedSlice(allocator);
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
    var lines = std.mem.splitScalar(u8, pbtxt, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "title")) continue;
        var rest = std.mem.trimStart(u8, line["title".len..], " \t");
        if (rest.len == 0 or rest[0] != ':') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
        if (rest.len == 0 or rest[0] != '"') continue;
        return try unescapePbtxtStringAlloc(allocator, rest[1..]);
    }
    return null;
}

fn unescapePbtxtStringAlloc(allocator: std.mem.Allocator, input: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var idx: usize = 0;
    while (idx < input.len) {
        const ch = input[idx];
        if (ch == '"') {
            if (!std.unicode.utf8ValidateSlice(out.items)) {
                out.deinit(allocator);
                return null;
            }
            return try out.toOwnedSlice(allocator);
        }
        if (ch != '\\') {
            try out.append(allocator, ch);
            idx += 1;
            continue;
        }
        idx += 1;
        if (idx >= input.len) break;
        const esc = input[idx];
        idx += 1;
        switch (esc) {
            '\\' => try out.append(allocator, '\\'),
            '"' => try out.append(allocator, '"'),
            '\'' => try out.append(allocator, '\''),
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            'x', 'X' => {
                if (idx + 1 >= input.len) break;
                const hi = hexDigit(input[idx]) orelse break;
                const lo = hexDigit(input[idx + 1]) orelse break;
                try out.append(allocator, (hi << 4) | lo);
                idx += 2;
            },
            '0'...'7' => {
                var val: u16 = esc - '0';
                var digits: usize = 1;
                while (digits < 3 and idx < input.len and input[idx] >= '0' and input[idx] <= '7') {
                    val = val * 8 + (input[idx] - '0');
                    idx += 1;
                    digits += 1;
                }
                if (val > 255) break;
                try out.append(allocator, @intCast(val));
            },
            else => try out.append(allocator, esc),
        }
    }
    out.deinit(allocator);
    return null;
}

const SidecarRead = struct {
    state: SidecarState = .absent,
    digest: [71]u8 = empty_digest,
    mtime_ns: ?i128 = null,
    bytes: ?[]u8 = null,

    fn deinit(self: *SidecarRead, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.bytes);
        self.* = undefined;
    }
};

fn readBoundedFile(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) !SidecarRead {
    const opened = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        dir.openFile(io, path, .{});
    const file = opened catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .state = .absent },
        error.Canceled => return err,
        else => return .{ .state = .unreadable },
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return .{ .state = .unreadable },
    };
    if (stat.kind != .file or stat.size > sidecar_bytes_max) {
        return .{ .state = .unreadable, .mtime_ns = stat.mtime.nanoseconds };
    }
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(
        allocator,
        .limited(sidecar_bytes_max + 1),
    ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                if (reader.err) |io_err| {
                    if (io_err == error.Canceled) return error.Canceled;
                }
                return .{ .state = .unreadable, .mtime_ns = stat.mtime.nanoseconds };
            },
        };
    if (bytes.len > sidecar_bytes_max) {
        allocator.free(bytes);
        return .{ .state = .unreadable, .mtime_ns = stat.mtime.nanoseconds };
    }
    return .{
        .state = .parsed,
        .digest = digestOf(bytes),
        .mtime_ns = stat.mtime.nanoseconds,
        .bytes = bytes,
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
) !ChildSidecarRead {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{child_id});
    defer allocator.free(file_name);
    const sidecar_path = try std.fs.path.join(
        allocator,
        &.{ brain_base, parent_id, ".system_generated", "subagents", file_name },
    );
    defer allocator.free(sidecar_path);
    var raw = try readBoundedFile(io, dir, allocator, sidecar_path);
    defer raw.deinit(allocator);
    var out = ChildSidecarRead{
        .state = raw.state,
        .digest = raw.digest,
        .mtime_ns = raw.mtime_ns,
        .bytes_len = if (raw.bytes) |b| b.len else 0,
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

pub fn readDiscovery(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    sender_parent: ?[]const u8,
    first_line_is_user_input: bool,
) !Discovery {
    var result = Discovery{};
    errdefer result.deinit(allocator);
    if (!layout.canonical_layout) return result;
    const conv_id = layout.conversation_id orelse return result;
    const brain_base = layout.brain_base orelse return result;
    try readAnnotationInto(io, dir, allocator, brain_base, conv_id, &result);
    if (sender_parent) |parent_id| {
        try probeParentSidecar(io, dir, allocator, brain_base, parent_id, conv_id, &result);
    } else if (!first_line_is_user_input) {
        try probeSiblingParents(io, dir, allocator, brain_base, conv_id, &result);
    }
    if (result.parent_id) |parent_id| {
        try resolveRootSession(io, dir, allocator, brain_base, conv_id, parent_id, &result);
    }
    return result;
}

fn readAnnotationInto(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
    result: *Discovery,
) !void {
    if (std.mem.eql(u8, brain_base, "/")) return;
    const app_dir = std.fs.path.dirname(brain_base) orelse ".";
    const file_name = try std.fmt.allocPrint(allocator, "{s}.pbtxt", .{conv_id});
    defer allocator.free(file_name);
    const ann_path = try std.fs.path.join(allocator, &.{ app_dir, "annotations", file_name });
    defer allocator.free(ann_path);
    var raw = try readBoundedFile(io, dir, allocator, ann_path);
    defer raw.deinit(allocator);
    result.annotation_state = raw.state;
    result.annotation_mtime_ns = raw.mtime_ns;
    if (raw.state != .parsed) return;
    result.annotation_digest = raw.digest;
    result.annotation_bytes = raw.bytes.?.len;
    result.title = try parseAnnotationTitleAlloc(allocator, raw.bytes.?);
}

fn probeParentSidecar(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    parent_id: []const u8,
    child_id: []const u8,
    result: *Discovery,
) !void {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{child_id});
    defer allocator.free(file_name);
    const sidecar_path = try std.fs.path.join(
        allocator,
        &.{ brain_base, parent_id, ".system_generated", "subagents", file_name },
    );
    defer allocator.free(sidecar_path);
    var raw = try readBoundedFile(io, dir, allocator, sidecar_path);
    defer raw.deinit(allocator);
    result.subagent_state = raw.state;
    result.subagent_mtime_ns = raw.mtime_ns;
    if (raw.state != .parsed) return;
    result.subagent_digest = raw.digest;
    result.subagent_bytes = raw.bytes.?.len;
    var info = (try parseSubagentSidecarAlloc(allocator, raw.bytes.?)) orelse {
        result.subagent_state = .unreadable;
        return;
    };
    defer info.deinit(allocator);
    if (!std.mem.eql(u8, info.conversation_id, child_id)) {
        result.subagent_state = .unreadable;
        return;
    }
    result.parent_id = try allocator.dupe(u8, parent_id);
    result.cwd = try dupOpt(allocator, info.cwd);
    result.agent_type = try dupOpt(allocator, info.type_name);
    result.agent_role = try dupOpt(allocator, info.role);
    result.worker_state = try dupOpt(allocator, info.state);
    result.spawn_step_index = info.spawn_step_index;
}

fn probeSiblingParents(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    child_id: []const u8,
    result: *Discovery,
) !void {
    var brain_dir = (if (std.fs.path.isAbsolute(brain_base))
        std.Io.Dir.openDirAbsolute(io, brain_base, .{ .iterate = true })
    else
        dir.openDir(io, brain_base, .{ .iterate = true })) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    };
    defer brain_dir.close(io);
    const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{child_id});
    defer allocator.free(file_name);
    var iter = brain_dir.iterate();
    var probed: usize = 0;
    var matched_parent: ?[]u8 = null;
    defer freeOpt(allocator, matched_parent);
    while (iter.next(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    }) |entry| {
        if (entry.kind != .directory or !claude_parser.isUuid(entry.name)) continue;
        if (std.mem.eql(u8, entry.name, child_id)) continue;
        probed += 1;
        if (probed > parent_probe_max) break;
        const rel = try std.fs.path.join(
            allocator,
            &.{ entry.name, ".system_generated", "subagents", file_name },
        );
        defer allocator.free(rel);
        const st = brain_dir.statFile(io, rel, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.Canceled => return err,
                else => continue,
            };
        if (st.kind != .file) continue;
        if (matched_parent != null) {
            result.parent_cycle = true;
            return;
        }
        matched_parent = try allocator.dupe(u8, entry.name);
    }
    if (matched_parent) |parent_id| {
        try probeParentSidecar(io, dir, allocator, brain_base, parent_id, child_id, result);
    }
}

fn resolveRootSession(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    child_id: []const u8,
    parent_id: []const u8,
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
    for (0..ancestry_depth_max) |_| {
        for (visited.items) |seen| {
            if (std.mem.eql(u8, seen, current)) {
                result.parent_cycle = true;
                return;
            }
        }
        try visited.ensureUnusedCapacity(allocator, 1);
        visited.appendAssumeCapacity(try allocator.dupe(u8, current));
        const next_parent = (try peekTranscriptSenderAlloc(
            io,
            dir,
            allocator,
            brain_base,
            current,
        )) orelse break;
        defer allocator.free(next_parent);
        var verified = try readChildSidecarForParent(
            io,
            dir,
            allocator,
            brain_base,
            next_parent,
            current,
        );
        defer verified.deinit(allocator);
        if (verified.info == null) break;
        const next_copy = try allocator.dupe(u8, next_parent);
        allocator.free(current);
        current = next_copy;
    } else {
        result.parent_cycle = true;
        return;
    }
    result.root_session_id = try allocator.dupe(u8, current);
}

fn peekTranscriptSenderAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
) !?[]u8 {
    for (transcript_variants) |name| {
        const log_path = try std.fs.path.join(
            allocator,
            &.{ brain_base, conv_id, ".system_generated", "logs", name },
        );
        defer allocator.free(log_path);
        const opened = if (std.fs.path.isAbsolute(log_path))
            std.Io.Dir.openFileAbsolute(io, log_path, .{})
        else
            dir.openFile(io, log_path, .{});
        const file = opened catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        defer file.close(io);
        return try readFirstLineSenderAlloc(io, allocator, log_path, file);
    }
    return null;
}

fn readFirstLineSenderAlloc(
    io: std.Io,
    allocator: std.mem.Allocator,
    log_path: []const u8,
    file: std.Io.File,
) !?[]u8 {
    var raw = file.reader(io, &.{});
    var input = try core.SessionInput.init(
        allocator,
        log_path,
        &raw.interface,
        parent_header_line_max,
    );
    defer input.deinit(allocator);
    var bounded = input.reader().limited(.limited(parent_header_line_max +| 1), &.{});
    var lines = try jsonl_stream.Stream.init(allocator, &bounded.interface, .{
        .max_line_bytes = parent_header_line_max,
    });
    defer lines.deinit();
    var blank_lines: usize = 0;
    while (blank_lines < 64) : (blank_lines += 1) {
        const next = lines.next() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                if (raw.err) |io_err| if (io_err == error.Canceled) return error.Canceled;
                return null;
            },
        };
        const record = next orelse return null;
        const trimmed = std.mem.trim(u8, record.bytes, " \t\r\n");
        if (trimmed.len == 0) continue;
        return parseSenderFromLineAlloc(allocator, trimmed);
    }
    return null;
}

fn parseSenderFromLineAlloc(allocator: std.mem.Allocator, trimmed: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trimmed,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    const obj = valueObject(parsed.value) orelse return null;
    if (!claude_parser.eql(stringField(obj, "type"), "SYSTEM_MESSAGE")) return null;
    const content = stringField(obj, "content") orelse return null;
    const sender = @import("antigravity_turns.zig").extractSystemMessageSender(content) orelse
        return null;
    return try allocator.dupe(u8, sender);
}

pub fn parentTranscriptPresent(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    layout: PathIdentity,
    parent_id: []const u8,
    admission: ?*const core.Admission,
) !bool {
    const brain_base = layout.brain_base orelse return false;
    for (transcript_variants) |name| {
        const p = try std.fs.path.join(
            allocator,
            &.{ brain_base, parent_id, ".system_generated", "logs", name },
        );
        defer allocator.free(p);
        if (admission) |set| {
            if (set.admits(p)) return true;
        }
        const st = (if (std.fs.path.isAbsolute(p))
            std.Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false })
        else
            dir.statFile(io, p, .{ .follow_symlinks = false })) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        if (st.kind == .file) return true;
    }
    return false;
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
        "\"status\":\"DONE\",\"content\":\"sender=" ++ r_id ++ " go\"}\n";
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
            "\"status\":\"DONE\",\"content\":\"sender={s} {s}\"}}\n",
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
    var d1 = try readDiscovery(io, tmp.dir, allocator, layout1, m1_id, false);
    defer d1.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d1.root_session_id.?);
    const layout2 = PathIdentity.read(
        "brain/" ++ g2_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d2 = try readDiscovery(io, tmp.dir, allocator, layout2, m2_id, false);
    defer d2.deinit(allocator);
    try std.testing.expectEqualStrings(r_id, d2.root_session_id.?);
}

fn exerciseAncestryOom(allocator: std.mem.Allocator, dir: std.Io.Dir) !void {
    const g1_id = "60000000-0000-4000-8000-000000000003";
    const m1_id = "60000000-0000-4000-8000-000000000002";
    const layout = PathIdentity.read(
        "brain/" ++ g1_id ++ "/.system_generated/logs/transcript_full.jsonl",
    );
    var d = try readDiscovery(std.testing.io, dir, allocator, layout, m1_id, false);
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
