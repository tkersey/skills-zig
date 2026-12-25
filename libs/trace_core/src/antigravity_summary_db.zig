const std = @import("std");
const discovery = @import("antigravity_discovery.zig");
const sqlite = @import("sqlite_readonly.zig");
const SiblingIndex = @import("antigravity_sibling_index.zig").SiblingIndex;

pub const summary_db_bytes_max: u32 = 16 * 1024 * 1024;
pub const conv_dir_entries_max: u32 = 1024;
pub const artifacts_per_session_max: u32 = 64;

pub const SummaryDbState = enum(u8) {
    absent = 0,
    unreadable = 1,
    schema_unsupported = 2,
    parsed = 3,
};

pub const SummaryEntry = struct {
    workspace_paths: [][]u8,
    workspaces_incomplete: bool = false,
    title: ?[]u8 = null,
    preview: ?[]u8 = null,
    row_digest: [71]u8,

    pub fn deinit(self: *SummaryEntry, allocator: std.mem.Allocator) void {
        for (self.workspace_paths) |p| allocator.free(p);
        allocator.free(self.workspace_paths);
        if (self.title) |t| allocator.free(t);
        if (self.preview) |p| allocator.free(p);
        self.* = undefined;
    }
};

pub const SummaryDb = struct {
    state: SummaryDbState = .absent,
    entries: std.StringHashMapUnmanaged(SummaryEntry) = .empty,
    opened: usize = 0,
    bytes_read: usize = 0,
    db_mtime_ns: ?i128 = null,
    wal_mtime_ns: ?i128 = null,

    pub fn deinit(self: *SummaryDb, allocator: std.mem.Allocator) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(allocator);
        }
        self.entries.deinit(allocator);
        self.* = undefined;
    }

    pub fn load(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        app_dir: []const u8,
        bytes_max: ?usize,
    ) !SummaryDb {
        var opened_dir = discovery.openSearchDir(io, dir, app_dir, true) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .{ .state = .absent },
            error.Canceled => return err,
            else => return .{ .state = .unreadable },
        };
        defer opened_dir.close(io);
        var out = SummaryDb{ .state = .unreadable };
        errdefer out.deinit(allocator);
        const limit = bytes_max orelse summary_db_bytes_max;
        for (0..sqlite.retries_max) |_| {
            out.readOnce(io, opened_dir, allocator, limit) catch |err| switch (err) {
                error.SqliteConcurrentModification => continue,
                error.OutOfMemory, error.Canceled, error.ObservationMetricOverflow => return err,
                error.SqliteSchemaUnsupported => out.state = .schema_unsupported,
                else => out.state = .unreadable,
            };
            break;
        }
        return out;
    }

    fn readOnce(
        self: *SummaryDb,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        budget: usize,
    ) !void {
        const db_name = "conversation_summaries.db";
        const wal_name = db_name ++ "-wal";
        const journal_name = db_name ++ "-journal";
        self.db_mtime_ns = null;
        self.wal_mtime_ns = null;
        const db = try discovery.openRegularInPinnedDir(io, dir, db_name, &self.opened);
        const db_file = switch (db) {
            .absent => {
                self.state = .absent;
                return;
            },
            .non_regular => |mt| {
                self.db_mtime_ns = mt;
                return;
            },
            .unreadable => |f| {
                self.db_mtime_ns = f.mtime_ns;
                return;
            },
            .opened => |o| o,
        };
        defer db_file.file.close(io);
        self.db_mtime_ns = db_file.stat.mtime.nanoseconds;
        const wal = try discovery.openRegularInPinnedDir(io, dir, wal_name, &self.opened);
        const wal_file: ?std.Io.File = switch (wal) {
            .absent => null,
            .opened => |o| blk: {
                self.wal_mtime_ns = o.stat.mtime.nanoseconds;
                break :blk o.file;
            },
            .non_regular => |mt| {
                self.wal_mtime_ns = mt;
                return;
            },
            .unreadable => |f| {
                self.wal_mtime_ns = f.mtime_ns;
                return;
            },
        };
        defer if (wal_file) |wf| wf.close(io);
        var raw = try sqlite.readSummariesOnce(
            io,
            allocator,
            db_file.file,
            wal_file,
            budget,
            &self.bytes_read,
            .{
                .dir = dir,
                .db = db_name,
                .wal = wal_name,
                .journal = journal_name,
                .opened = &self.opened,
            },
        );
        defer raw.deinit(allocator);
        self.db_mtime_ns = raw.db_mtime_ns;
        self.wal_mtime_ns = raw.wal_mtime_ns;
        try self.copyRows(allocator, &raw);
        self.state = .parsed;
    }

    fn copyRows(
        self: *SummaryDb,
        allocator: std.mem.Allocator,
        raw: *const sqlite.SummaryReadResult,
    ) !void {
        var it = raw.rows.valueIterator();
        while (it.next()) |row| {
            const key = try allocator.dupe(u8, row.conversation_id);
            errdefer allocator.free(key);
            var entry = try buildSummaryEntry(allocator, row);
            errdefer entry.deinit(allocator);
            try self.entries.put(allocator, key, entry);
        }
    }
};

fn buildSummaryEntry(allocator: std.mem.Allocator, row: *const sqlite.SummaryRow) !SummaryEntry {
    var workspaces = try decodeWorkspaceList(
        allocator,
        row.workspace_uris,
        row.workspaces_incomplete,
    );
    errdefer workspaces.deinit(allocator);
    const incomplete = workspaces.incomplete;
    const owned_paths = try workspaces.paths.toOwnedSlice(allocator);
    errdefer {
        for (owned_paths) |p| allocator.free(p);
        allocator.free(owned_paths);
    }
    const title = if (row.title) |t| try allocator.dupe(u8, t) else null;
    errdefer if (title) |t| allocator.free(t);
    const preview = if (row.preview) |p| try allocator.dupe(u8, p) else null;
    errdefer if (preview) |p| allocator.free(p);
    var entry = SummaryEntry{
        .workspace_paths = owned_paths,
        .workspaces_incomplete = incomplete,
        .title = title,
        .preview = preview,
        .row_digest = undefined,
    };
    entry.row_digest = computeSummaryRowDigest(row.conversation_id, &entry);
    return entry;
}

pub const WorkspaceUris = struct {
    paths: std.ArrayList([]u8) = .empty,
    incomplete: bool = false,

    pub fn deinit(self: *WorkspaceUris, allocator: std.mem.Allocator) void {
        for (self.paths.items) |p| allocator.free(p);
        self.paths.deinit(allocator);
        self.* = undefined;
    }
};

pub fn decodeWorkspaceUrisAlloc(
    allocator: std.mem.Allocator,
    json_text: []const u8,
) !WorkspaceUris {
    return decodeWorkspaceList(allocator, json_text, false);
}

fn decodeWorkspaceList(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    truncated: bool,
) !WorkspaceUris {
    var out = WorkspaceUris{};
    errdefer out.deinit(allocator);
    scanWorkspaceUris(allocator, json_text, &out) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (!truncated or err != error.UnexpectedEndOfInput) {
            out.deinit(allocator);
            return .{ .incomplete = truncated };
        }
    };
    out.incomplete = out.incomplete or truncated;
    return out;
}

fn scanWorkspaceUris(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    out: *WorkspaceUris,
) !void {
    var scanner = std.json.Scanner.initCompleteInput(allocator, json_text);
    defer scanner.deinit();
    if (try scanner.next() != .array_begin) return error.SyntaxError;
    for (0..json_text.len) |_| {
        switch (try scanner.peekNextTokenType()) {
            .array_end => {
                _ = try scanner.next();
                if (try scanner.next() != .end_of_document) return error.SyntaxError;
                return;
            },
            .end_of_document => return error.UnexpectedEndOfInput,
            .object_end => return error.SyntaxError,
            .string => {},
            else => {
                try scanner.skipValue();
                continue;
            },
        }
        const token = try scanner.nextAllocMax(allocator, .alloc_if_needed, json_text.len);
        const uri = switch (token) {
            .string, .allocated_string => |s| s,
            else => return error.SyntaxError,
        };
        defer if (token == .allocated_string) allocator.free(uri);
        if (out.incomplete) continue;
        const decoded = (try discovery.decodeFileUriAlloc(allocator, uri)) orelse continue;
        if (containsSlice(out.paths.items, decoded)) {
            allocator.free(decoded);
            continue;
        }
        if (out.paths.items.len == sqlite.workspaces_per_row_max) {
            allocator.free(decoded);
            out.incomplete = true;
            continue;
        }
        errdefer allocator.free(decoded);
        try out.paths.append(allocator, decoded);
    }
    return error.UnexpectedEndOfInput;
}

fn containsSlice(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn computeSummaryRowDigest(conv_id: []const u8, entry: *const SummaryEntry) [71]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("\x00agy-summary-row/v1\x00");
    hashTagged(&hasher, 'I', conv_id);
    for (entry.workspace_paths) |p| hashTagged(&hasher, 'W', p);
    if (entry.workspaces_incomplete) hashTagged(&hasher, 'L', "workspaces_incomplete");
    if (entry.title) |t| hashTagged(&hasher, 'T', t);
    if (entry.preview) |p| hashTagged(&hasher, 'P', p);
    const raw = hasher.finalResult();
    const hex = std.fmt.bytesToHex(raw, .lower);
    var out: [71]u8 = undefined;
    @memcpy(out[0..7], "sha256:");
    @memcpy(out[7..], &hex);
    return out;
}

fn hashTagged(hasher: *std.crypto.hash.sha2.Sha256, tag: u8, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .big);
    hasher.update(&.{tag});
    hasher.update(&len_buf);
    hasher.update(bytes);
}

pub const SummaryDbCache = struct {
    allocator: ?std.mem.Allocator = null,
    mutex: std.Io.Mutex = .init,
    by_app_dir: std.StringHashMapUnmanaged(*SummaryDb) = .empty,
    total_opened: usize = 0,
    total_bytes_read: usize = 0,
    sibling_indexes: std.StringHashMapUnmanaged(SiblingSlot) = .empty,

    const SiblingSlot = union(enum) { unqueried, queried, unavailable, ready: *SiblingIndex };

    pub fn deinit(self: *SummaryDbCache, fallback: std.mem.Allocator) void {
        const owner = self.allocator orelse fallback;
        var slots = self.sibling_indexes.iterator();
        while (slots.next()) |slot| {
            owner.free(slot.key_ptr.*);
            switch (slot.value_ptr.*) {
                .ready => |index| {
                    index.deinit();
                    owner.destroy(index);
                },
                .unqueried, .queried, .unavailable => {},
            }
        }
        self.sibling_indexes.deinit(owner);
        var it = self.by_app_dir.iterator();
        while (it.next()) |kv| {
            owner.free(kv.key_ptr.*);
            kv.value_ptr.*.deinit(owner);
            owner.destroy(kv.value_ptr.*);
        }
        self.by_app_dir.deinit(owner);
        self.* = undefined;
    }

    pub fn getOrLoad(
        self: *SummaryDbCache,
        io: std.Io,
        dir: std.Io.Dir,
        fallback: std.mem.Allocator,
        app_dir: []const u8,
    ) !*const SummaryDb {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const owner = self.allocator orelse fallback;
        self.allocator = owner;
        const key = try canonicalCacheKeyAlloc(io, dir, owner, app_dir);
        errdefer owner.free(key);
        if (self.by_app_dir.get(key)) |db| {
            owner.free(key);
            return db;
        }
        const loaded = try owner.create(SummaryDb);
        errdefer owner.destroy(loaded);
        loaded.* = try SummaryDb.load(io, dir, owner, app_dir, null);
        errdefer loaded.deinit(owner);
        const opened = std.math.add(usize, self.total_opened, loaded.opened) catch
            return error.ObservationMetricOverflow;
        const bytes = std.math.add(usize, self.total_bytes_read, loaded.bytes_read) catch
            return error.ObservationMetricOverflow;
        try self.by_app_dir.putNoClobber(owner, key, loaded);
        self.total_opened = opened;
        self.total_bytes_read = bytes;
        return loaded;
    }

    /// Returns the shared index once a command scans the same siblings repeatedly. A null
    /// result means the caller scans live.
    pub fn siblingIndex(
        self: *SummaryDbCache,
        io: std.Io,
        dir: std.Io.Dir,
        fallback: std.mem.Allocator,
        brain_base: []const u8,
    ) !?*const SiblingIndex {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const owner = self.allocator orelse fallback;
        self.allocator = owner;
        const key = try canonicalCacheKeyAlloc(io, dir, owner, brain_base);
        const slot = self.sibling_indexes.getOrPut(owner, key) catch |err| {
            owner.free(key);
            return err;
        };
        if (slot.found_existing) owner.free(key) else slot.value_ptr.* = .unqueried;
        switch (slot.value_ptr.*) {
            .unqueried => {
                slot.value_ptr.* = .queried;
                return null;
            },
            .queried => {},
            .unavailable => return null,
            .ready => |index| return index,
        }
        var built = try SiblingIndex.build(io, dir, owner, brain_base) orelse {
            slot.value_ptr.* = .unavailable;
            return null;
        };
        errdefer built.deinit();
        const index = try owner.create(SiblingIndex);
        index.* = built;
        slot.value_ptr.* = .{ .ready = index };
        return index;
    }
};

fn canonicalCacheKeyAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    app_dir: []const u8,
) ![]u8 {
    if (std.fs.path.isAbsolute(app_dir)) {
        return std.fs.path.resolveAlloc(allocator, &.{app_dir});
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = dir.realPath(io, &buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return allocator.dupe(u8, app_dir),
    };
    return std.fs.path.resolveAlloc(allocator, &.{ buf[0..base_len], app_dir });
}

pub fn readBrainArtifactsAlloc(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
    result: *discovery.Discovery,
) !void {
    const out = &result.artifact_paths;
    var conv_dir = switch (try discovery.openCanonicalSubdirChain(
        io,
        dir,
        brain_base,
        &.{conv_id},
        true,
    )) {
        .opened => |d| d,
        else => {
            result.artifacts_incomplete = true;
            return;
        },
    };
    defer conv_dir.close(io);
    if (conv_dir.stat(io)) |st| {
        result.conv_dir_mtime_ns = st.mtime.nanoseconds;
    } else |err| switch (err) {
        error.Canceled => return err,
        else => result.artifacts_incomplete = true,
    }
    var it = conv_dir.iterate();
    for (0..conv_dir_entries_max) |_| {
        const entry = (it.next(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => {
                result.artifacts_incomplete = true;
                break;
            },
        }) orelse break;
        if (entry.name.len <= 3 or entry.name[0] == '.') continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        if (entry.kind != .file and entry.kind != .unknown) continue;
        if (!std.unicode.utf8ValidateSlice(entry.name)) {
            result.artifacts_incomplete = true;
            continue;
        }
        const st = conv_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.Canceled => return err,
                else => {
                    result.artifacts_incomplete = true;
                    continue;
                },
            };
        if (st.kind != .file) continue;
        const full = try std.fs.path.join(allocator, &.{ brain_base, conv_id, entry.name });
        errdefer allocator.free(full);
        try out.append(allocator, full);
        if (out.items.len == artifacts_per_session_max) {
            result.artifacts_incomplete = true;
            break;
        }
    } else {
        result.artifacts_incomplete = true;
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
}

pub fn applySummaryDbInto(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    brain_base: []const u8,
    conv_id: []const u8,
    cache: ?*SummaryDbCache,
    result: *discovery.Discovery,
) !void {
    if (!std.mem.eql(u8, std.fs.path.basename(brain_base), "brain")) return;
    const app_dir = std.fs.path.dirname(brain_base) orelse ".";
    var owned_db: ?SummaryDb = null;
    defer if (owned_db) |*db| db.deinit(allocator);
    const db: *const SummaryDb = if (cache) |c|
        try c.getOrLoad(io, dir, allocator, app_dir)
    else blk: {
        owned_db = try SummaryDb.load(io, dir, allocator, app_dir, null);
        break :blk &owned_db.?;
    };
    result.summary_db_state = db.state;
    result.summary_db_mtime_ns = db.db_mtime_ns;
    result.summary_wal_mtime_ns = db.wal_mtime_ns;
    if (db.state != .parsed) return;
    const entry = db.entries.get(conv_id) orelse return;
    result.summary_db_row_digest = entry.row_digest;
    result.workspaces_incomplete = entry.workspaces_incomplete;
    for (entry.workspace_paths) |p| {
        const copy = try allocator.dupe(u8, p);
        errdefer allocator.free(copy);
        try result.workspace_paths.append(allocator, copy);
    }
    if (entry.title) |t| result.summary_title = try allocator.dupe(u8, t);
    if (entry.preview) |p| result.summary_preview = try allocator.dupe(u8, p);
}

test "decodeWorkspaceUrisAlloc decodes and deduplicates file URIs" {
    const allocator = std.testing.allocator;
    const raw =
        "[\"file:///Users/tk/repo\",\"file:///Users/tk/repo\"," ++
        "\"https://example.com\",\"file:///Users/tk/other%20dir\"]";
    var workspaces = try decodeWorkspaceUrisAlloc(allocator, raw);
    defer workspaces.deinit(allocator);
    try std.testing.expect(!workspaces.incomplete);
    try std.testing.expectEqual(@as(usize, 2), workspaces.paths.items.len);
    try std.testing.expectEqualStrings("/Users/tk/repo", workspaces.paths.items[0]);
    try std.testing.expectEqualStrings("/Users/tk/other dir", workspaces.paths.items[1]);
}

test "only a truncated workspace list can retain a partial JSON array" {
    const allocator = std.testing.allocator;
    const raw =
        \\["file:\/\/\/repo",{},false,"file:///other","file:///partial
    ;
    var complete = try decodeWorkspaceUrisAlloc(allocator, raw);
    defer complete.deinit(allocator);
    try std.testing.expectEqual(0, complete.paths.items.len);
    var prefix = try decodeWorkspaceList(allocator, raw, true);
    defer prefix.deinit(allocator);
    try std.testing.expect(prefix.incomplete);
    try std.testing.expectEqual(2, prefix.paths.items.len);
    try std.testing.expectEqualStrings("/repo", prefix.paths.items[0]);
    try std.testing.expectEqualStrings("/other", prefix.paths.items[1]);
}

test "oversized workspace JSON keeps the summary and complete URIs before the byte limit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "11111111-2222-4333-8444-555555555555";
    const json = "[\"file:///repo\",\"file:///" ++
        @as([sqlite.text_field_bytes_max]u8, @splat('a')) ++ "\"]";
    try sqlite.writeTestSummaryDb(
        io,
        tmp.dir,
        allocator,
        "conversation_summaries.db",
        id,
        json,
        "title",
        "preview",
    );
    var result = discovery.Discovery{};
    defer result.deinit(allocator);
    try applySummaryDbInto(io, tmp.dir, allocator, "brain", id, null, &result);
    try std.testing.expectEqual(SummaryDbState.parsed, result.summary_db_state);
    try std.testing.expect(result.workspaces_incomplete);
    try std.testing.expectEqual(1, result.workspace_paths.items.len);
    try std.testing.expectEqualStrings("/repo", result.workspace_paths.items[0]);
    try std.testing.expectEqualStrings("title", result.summary_title.?);
    try std.testing.expectEqualStrings("preview", result.summary_preview.?);
}

fn workspaceUrisJsonAlloc(allocator: std.mem.Allocator, distinct: usize) ![]u8 {
    var json: std.ArrayList(u8) = .empty;
    errdefer json.deinit(allocator);
    try json.append(allocator, '[');
    for (0..distinct) |index| {
        if (index > 0) try json.append(allocator, ',');
        const uri = try std.fmt.allocPrint(allocator, "\"file:///repo/w{d}\"", .{index});
        defer allocator.free(uri);
        try json.appendSlice(allocator, uri);
    }
    try json.appendSlice(allocator, ",\"file:///repo/w0\"]");
    return json.toOwnedSlice(allocator);
}

test "workspace URI decoding reports rows that exceed the per-row workspace limit" {
    const allocator = std.testing.allocator;
    const limit = sqlite.workspaces_per_row_max;
    for ([_]usize{ limit - 1, limit, limit + 1 }) |distinct| {
        const json = try workspaceUrisJsonAlloc(allocator, distinct);
        defer allocator.free(json);
        var workspaces = try decodeWorkspaceUrisAlloc(allocator, json);
        defer workspaces.deinit(allocator);
        const retained: usize = @min(distinct, limit);
        try std.testing.expectEqual(distinct > limit, workspaces.incomplete);
        try std.testing.expectEqual(retained, workspaces.paths.items.len);
    }
}

test "summary rows with more workspaces than the limit surface workspaces_incomplete" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const conv_id = "11111111-2222-4333-8444-555555555555";
    var digests: [2][71]u8 = undefined;
    for ([_]usize{ 32, 33 }, &digests) |distinct, *digest| {
        const json = try workspaceUrisJsonAlloc(allocator, distinct);
        defer allocator.free(json);
        const bytes = try sqlite.buildTestSummaryDbAlloc(allocator, conv_id, json, "t", "p");
        defer allocator.free(bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "conversation_summaries.db", .data = bytes });
        var result = discovery.Discovery{};
        defer result.deinit(allocator);
        try applySummaryDbInto(io, tmp.dir, allocator, "brain", conv_id, null, &result);
        try std.testing.expectEqual(SummaryDbState.parsed, result.summary_db_state);
        try std.testing.expectEqual(distinct > 32, result.workspaces_incomplete);
        try std.testing.expectEqual(@as(usize, 32), result.workspace_paths.items.len);
        digest.* = result.summary_db_row_digest;
    }
    try std.testing.expect(!std.mem.eql(u8, &digests[0], &digests[1]));
}

test "Antigravity artifact scan reports both ceilings and preserves the discovery timestamp" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "brain/id");
    for (0..artifacts_per_session_max + 1) |i| {
        var name: [64]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "brain/id/{d}.md", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
        if (i + 2 < artifacts_per_session_max) continue;
        var facts = discovery.Discovery{};
        defer facts.deinit(allocator);
        const st = try tmp.dir.statFile(io, "brain/id", .{});
        try readBrainArtifactsAlloc(io, tmp.dir, allocator, "brain", "id", &facts);
        var replay = try facts.clone(allocator);
        defer replay.deinit(allocator);
        try std.testing.expectEqual(st.mtime.nanoseconds, replay.conv_dir_mtime_ns.?);
        const capped = i + 1 >= artifacts_per_session_max;
        try std.testing.expectEqual(capped, replay.artifacts_incomplete);
        const expected = @min(i + 1, artifacts_per_session_max);
        try std.testing.expectEqual(expected, replay.artifact_paths.items.len);
    }
    const Listing = struct {
        var count: usize = 0;

        fn read(
            _: ?*anyopaque,
            reader: *std.Io.Dir.Reader,
            out: []std.Io.Dir.Entry,
        ) std.Io.Dir.Reader.Error!usize {
            if (reader.index == count) {
                reader.state = .finished;
                return 0;
            }
            reader.index += 1;
            out[0] = .{ .name = "directory", .kind = .directory, .inode = 0 };
            return 1;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRead = Listing.read;
    const listed = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    for (conv_dir_entries_max - 1..conv_dir_entries_max + 2) |n| {
        Listing.count = n;
        var facts = discovery.Discovery{};
        defer facts.deinit(allocator);
        try readBrainArtifactsAlloc(listed, tmp.dir, allocator, "brain", "id", &facts);
        try std.testing.expectEqual(n >= conv_dir_entries_max, facts.artifacts_incomplete);
        try std.testing.expectEqual(0, facts.artifact_paths.items.len);
    }
}

test "Antigravity artifact scan distinguishes incomplete scans and cancellation" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "brain/id");
    try tmp.dir.writeFile(io, .{ .sub_path = "brain/id/file.md", .data = "" });
    const Probe = struct {
        var cancel: bool = false;

        fn stat(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            if (std.mem.eql(u8, name, "file.md")) {
                return if (cancel) error.Canceled else error.FileNotFound;
            }
            return std.testing.io.vtable.dirStatFile(ud, dir, name, options);
        }

        fn read(
            _: ?*anyopaque,
            _: *std.Io.Dir.Reader,
            _: []std.Io.Dir.Entry,
        ) std.Io.Dir.Reader.Error!usize {
            return if (cancel) error.Canceled else error.SystemResources;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirStatFile = Probe.stat;
    const race = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    for ([_]bool{ false, true }) |fail_iterator| {
        if (fail_iterator) vtable.dirRead = Probe.read;
        var facts = discovery.Discovery{};
        defer facts.deinit(allocator);
        Probe.cancel = false;
        try readBrainArtifactsAlloc(race, tmp.dir, allocator, "brain", "id", &facts);
        try std.testing.expect(facts.artifacts_incomplete);
        try std.testing.expectEqual(0, facts.artifact_paths.items.len);
        Probe.cancel = true;
        try std.testing.expectError(
            error.Canceled,
            readBrainArtifactsAlloc(race, tmp.dir, allocator, "brain", "id", &facts),
        );
    }
}

test "Antigravity summary cache reopens a new WAL once and preserves metadata" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "20000000-0000-4000-8000-000000000002";
    const db = "conversation_summaries.db";
    const wal = db ++ "-wal";
    try sqlite.writeTestSummaryDb(io, tmp.dir, allocator, db, id, "[]", null, "first");
    try tmp.dir.writeFile(io, .{ .sub_path = wal, .data = "" });
    const Probe = struct {
        var initial: bool = true;

        fn stat(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            if (initial and std.mem.eql(u8, name, wal)) {
                initial = false;
                return error.FileNotFound;
            }
            return std.testing.io.vtable.dirStatFile(ud, dir, name, options);
        }
    };
    var vtable = io.vtable.*;
    vtable.dirStatFile = Probe.stat;
    const race = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var cache = SummaryDbCache{ .allocator = allocator };
    defer cache.deinit(allocator);
    var first = discovery.Discovery{};
    defer first.deinit(allocator);
    try applySummaryDbInto(race, tmp.dir, allocator, "brain", id, &cache, &first);
    try std.testing.expectEqual(.parsed, first.summary_db_state);
    try std.testing.expectEqual(3, cache.total_opened);
    const bytes = 2 * (2 * 4096 + 2 * 100);
    try std.testing.expectEqual(bytes, cache.total_bytes_read);
    const stat = try tmp.dir.statFile(io, db, .{});
    const wal_stat = try tmp.dir.statFile(io, wal, .{});
    var replay = try first.clone(allocator);
    defer replay.deinit(allocator);
    try std.testing.expectEqual(stat.mtime.nanoseconds, replay.summary_db_mtime_ns.?);
    try std.testing.expectEqual(wal_stat.mtime.nanoseconds, replay.summary_wal_mtime_ns.?);
    try sqlite.writeTestSummaryDb(io, tmp.dir, allocator, db, id, "[]", null, "next");
    var cached = discovery.Discovery{};
    defer cached.deinit(allocator);
    try applySummaryDbInto(io, tmp.dir, allocator, "./brain", id, &cache, &cached);
    try std.testing.expectEqual(first.summary_db_row_digest, cached.summary_db_row_digest);
    try std.testing.expectEqual(3, cache.total_opened);
    try std.testing.expectEqual(bytes, cache.total_bytes_read);
    var fresh = discovery.Discovery{};
    defer fresh.deinit(allocator);
    try applySummaryDbInto(io, tmp.dir, allocator, "brain", id, null, &fresh);
    try std.testing.expectEqualStrings("next", fresh.summary_preview.?);
    try std.testing.expect(!std.mem.eql(
        u8,
        &first.summary_db_row_digest,
        &fresh.summary_db_row_digest,
    ));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, db ++ "-shm", .{}));
}

test "Antigravity summary cache retains failed read costs without charging repeated lookups" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const garbage: [100]u8 = @splat(0);
    try tmp.dir.writeFile(io, .{ .sub_path = "conversation_summaries.db", .data = &garbage });
    var cache = SummaryDbCache{};
    defer cache.deinit(allocator);
    for (0..2) |_| {
        const db = try cache.getOrLoad(io, tmp.dir, allocator, ".");
        try std.testing.expectEqual(.unreadable, db.state);
        try std.testing.expectEqual(1, cache.total_opened);
        try std.testing.expectEqual(100, cache.total_bytes_read);
    }
}

test "Antigravity artifact scan skips non-UTF-8 names and reports the scan incomplete" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "brain/id");
    try tmp.dir.writeFile(io, .{ .sub_path = "brain/id/valid.md", .data = "" });
    const Listing = struct {
        const names = [_][]const u8{ "invalid\xff.md", "valid.md" };

        fn read(
            _: ?*anyopaque,
            reader: *std.Io.Dir.Reader,
            out: []std.Io.Dir.Entry,
        ) std.Io.Dir.Reader.Error!usize {
            if (reader.index == names.len) {
                reader.state = .finished;
                return 0;
            }
            out[0] = .{ .name = names[reader.index], .kind = .file, .inode = 0 };
            reader.index += 1;
            return 1;
        }

        fn stat(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            name: []const u8,
            options: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            const existing = if (std.mem.eql(u8, name, names[0])) names[1] else name;
            return std.testing.io.vtable.dirStatFile(ud, dir, existing, options);
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRead = Listing.read;
    vtable.dirStatFile = Listing.stat;
    const listed = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var facts = discovery.Discovery{};
    defer facts.deinit(allocator);
    try readBrainArtifactsAlloc(listed, tmp.dir, allocator, "brain", "id", &facts);
    try std.testing.expect(facts.artifacts_incomplete);
    try std.testing.expectEqual(1, facts.artifact_paths.items.len);
    try std.testing.expectEqualStrings("brain/id/valid.md", facts.artifact_paths.items[0]);
}

test "Antigravity summary DB is unavailable while its rollback journal is hot" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "30000000-0000-4000-8000-000000000003";
    const db_name = "conversation_summaries.db";
    const bytes = try sqlite.buildTestSummaryDbAlloc(allocator, id, "[]", null, "preview");
    defer allocator.free(bytes);
    bytes[18] = sqlite.rollback_file_format;
    bytes[19] = sqlite.rollback_file_format;
    try tmp.dir.writeFile(io, .{ .sub_path = db_name, .data = bytes });
    const journals = [_]struct { data: ?[]const u8, state: SummaryDbState }{
        .{ .data = null, .state = .parsed },
        .{ .data = "hot", .state = .unreadable },
        .{ .data = "", .state = .parsed },
    };
    for (journals) |journal| {
        if (journal.data) |data| {
            try tmp.dir.writeFile(io, .{ .sub_path = db_name ++ "-journal", .data = data });
        }
        var db = try SummaryDb.load(io, tmp.dir, allocator, ".", null);
        defer db.deinit(allocator);
        try std.testing.expectEqual(journal.state, db.state);
    }
}

test "Antigravity summary DB is unreadable under an unsupported SQLite read version" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "30000000-0000-4000-8000-000000000004";
    const bytes = try sqlite.buildTestSummaryDbAlloc(allocator, id, "[]", null, "preview");
    defer allocator.free(bytes);
    const versions = [_]struct { read: u8, state: SummaryDbState }{
        .{ .read = 0, .state = .unreadable },
        .{ .read = 1, .state = .parsed },
        .{ .read = 2, .state = .parsed },
        .{ .read = 3, .state = .unreadable },
    };
    for (versions) |version| {
        bytes[19] = version.read;
        try tmp.dir.writeFile(io, .{ .sub_path = "conversation_summaries.db", .data = bytes });
        var db = try SummaryDb.load(io, tmp.dir, allocator, ".", null);
        defer db.deinit(allocator);
        try std.testing.expectEqual(version.state, db.state);
        try std.testing.expectEqual(version.state == .parsed, db.entries.contains(id));
    }
}
