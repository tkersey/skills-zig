const std = @import("std");
const discovery = @import("antigravity_discovery.zig");
const sqlite = @import("sqlite_readonly.zig");

pub const summary_db_max_bytes: usize = 16 * 1024 * 1024;
pub const max_conv_dir_entries: usize = 1024;
pub const max_artifacts_per_session: usize = 64;

pub const SummaryDbState = enum(u8) {
    absent = 0,
    unreadable = 1,
    schema_unsupported = 2,
    parsed = 3,
};

pub const SummaryEntry = struct {
    workspace_paths: [][]u8,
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
        max_bytes: ?usize,
    ) !SummaryDb {
        var opened_dir = discovery.openSearchDir(io, dir, app_dir, true) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .{ .state = .absent },
            error.Canceled => return err,
            else => return .{ .state = .unreadable },
        };
        defer opened_dir.close(io);
        const db_res = try discovery.openRegularInPinnedDir(
            io,
            opened_dir,
            "conversation_summaries.db",
            null,
        );
        const db_open = switch (db_res) {
            .absent => return .{ .state = .absent },
            .non_regular => |mt| return .{ .state = .unreadable, .db_mtime_ns = mt },
            .unreadable => |f| return .{ .state = .unreadable, .db_mtime_ns = f.mtime_ns },
            .opened => |o| o,
        };
        defer db_open.file.close(io);
        const wal_res = try discovery.openRegularInPinnedDir(
            io,
            opened_dir,
            "conversation_summaries.db-wal",
            null,
        );
        var wal_file: ?std.Io.File = null;
        var wal_mtime: ?i128 = null;
        switch (wal_res) {
            .absent => {},
            .opened => |o| {
                wal_file = o.file;
                wal_mtime = o.stat.mtime.nanoseconds;
            },
            .non_regular => |mt| {
                return .{
                    .state = .unreadable,
                    .db_mtime_ns = db_open.stat.mtime.nanoseconds,
                    .wal_mtime_ns = mt,
                };
            },
            .unreadable => |f| {
                return .{
                    .state = .unreadable,
                    .db_mtime_ns = db_open.stat.mtime.nanoseconds,
                    .wal_mtime_ns = f.mtime_ns,
                };
            },
        }
        defer if (wal_file) |wf| wf.close(io);
        return readIntoSummaryDb(
            io,
            allocator,
            db_open.file,
            wal_file,
            db_open.stat.mtime.nanoseconds,
            wal_mtime,
            max_bytes orelse summary_db_max_bytes,
        );
    }
};

fn readIntoSummaryDb(
    io: std.Io,
    allocator: std.mem.Allocator,
    db_file: std.Io.File,
    wal_file: ?std.Io.File,
    db_mtime_ns: i128,
    wal_mtime_ns: ?i128,
    budget: usize,
) !SummaryDb {
    var raw = sqlite.readConversationSummaries(io, allocator, db_file, wal_file, budget) catch |err|
        switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            error.SqliteSchemaUnsupported => return .{
                .state = .schema_unsupported,
                .db_mtime_ns = db_mtime_ns,
                .wal_mtime_ns = wal_mtime_ns,
            },
            else => return .{
                .state = .unreadable,
                .db_mtime_ns = db_mtime_ns,
                .wal_mtime_ns = wal_mtime_ns,
            },
        };
    defer raw.deinit(allocator);
    var out = SummaryDb{
        .state = .parsed,
        .bytes_read = raw.bytes_read,
        .db_mtime_ns = db_mtime_ns,
        .wal_mtime_ns = wal_mtime_ns,
    };
    errdefer out.deinit(allocator);
    var it = raw.rows.valueIterator();
    while (it.next()) |row| {
        const key = try allocator.dupe(u8, row.conversation_id);
        errdefer allocator.free(key);
        var entry = try buildSummaryEntry(allocator, row);
        errdefer entry.deinit(allocator);
        try out.entries.put(allocator, key, entry);
    }
    return out;
}

fn buildSummaryEntry(allocator: std.mem.Allocator, row: *const sqlite.SummaryRow) !SummaryEntry {
    var paths = try decodeWorkspaceUrisAlloc(allocator, row.workspace_uris);
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    const owned_paths = try paths.toOwnedSlice(allocator);
    errdefer {
        for (owned_paths) |p| allocator.free(p);
        allocator.free(owned_paths);
    }
    const title = if (row.title) |t| try allocator.dupe(u8, t) else null;
    errdefer if (title) |t| allocator.free(t);
    const preview = if (row.preview) |p| try allocator.dupe(u8, p) else null;
    errdefer if (preview) |p| allocator.free(p);
    return .{
        .workspace_paths = owned_paths,
        .title = title,
        .preview = preview,
        .row_digest = computeSummaryRowDigest(row.conversation_id, owned_paths, title),
    };
}

pub fn decodeWorkspaceUrisAlloc(
    allocator: std.mem.Allocator,
    json_text: []const u8,
) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    if (json_text.len == 0) return out;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return out,
        };
    defer parsed.deinit();
    const arr = switch (parsed.value) {
        .array => |a| a,
        else => return out,
    };
    for (arr.items) |item| {
        if (out.items.len >= sqlite.max_workspaces_per_row) break;
        const uri = switch (item) {
            .string => |s| s,
            else => continue,
        };
        const decoded = (try discovery.decodeFileUriAlloc(allocator, uri)) orelse continue;
        if (containsSlice(out.items, decoded)) {
            allocator.free(decoded);
            continue;
        }
        errdefer allocator.free(decoded);
        try out.append(allocator, decoded);
    }
    return out;
}

fn containsSlice(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn computeSummaryRowDigest(
    conv_id: []const u8,
    paths: []const []const u8,
    title: ?[]const u8,
) [71]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("\x00agy-summary-row/v1\x00");
    hashTagged(&hasher, 'I', conv_id);
    for (paths) |p| hashTagged(&hasher, 'W', p);
    if (title) |t| hashTagged(&hasher, 'T', t);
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
    by_app_dir: std.StringHashMapUnmanaged(SummaryDb) = .empty,
    total_bytes_read: usize = 0,

    pub fn deinit(self: *SummaryDbCache, allocator: std.mem.Allocator) void {
        var it = self.by_app_dir.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(allocator);
        }
        self.by_app_dir.deinit(allocator);
        self.* = undefined;
    }

    pub fn getOrLoad(
        self: *SummaryDbCache,
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        app_dir: []const u8,
    ) !*const SummaryDb {
        const key = try canonicalCacheKeyAlloc(io, dir, allocator, app_dir);
        errdefer allocator.free(key);
        const gop = try self.by_app_dir.getOrPut(allocator, key);
        if (gop.found_existing) {
            allocator.free(key);
            return gop.value_ptr;
        }
        errdefer _ = self.by_app_dir.remove(key);
        const loaded = try SummaryDb.load(io, dir, allocator, app_dir, null);
        gop.value_ptr.* = loaded;
        self.total_bytes_read = self.total_bytes_read +| loaded.bytes_read;
        return gop.value_ptr;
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
) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    var conv_dir = switch (try discovery.openCanonicalSubdirChain(
        io,
        dir,
        brain_base,
        &.{conv_id},
        true,
    )) {
        .opened => |d| d,
        else => return out,
    };
    defer conv_dir.close(io);
    var it = conv_dir.iterate();
    var scanned: usize = 0;
    while (scanned < max_conv_dir_entries) : (scanned += 1) {
        const entry = (it.next(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => break,
        }) orelse break;
        if (entry.name.len <= 3 or entry.name[0] == '.') continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        if (entry.kind != .file and entry.kind != .unknown) continue;
        const st = conv_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
            continue;
        if (st.kind != .file) continue;
        if (out.items.len >= max_artifacts_per_session) break;
        const full = try std.fs.path.join(allocator, &.{ brain_base, conv_id, entry.name });
        try out.append(allocator, full);
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return out;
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
    if (db.state != .parsed) return;
    const entry = db.entries.get(conv_id) orelse return;
    result.summary_db_row_digest = entry.row_digest;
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
    var list = try decodeWorkspaceUrisAlloc(allocator, raw);
    defer {
        for (list.items) |p| allocator.free(p);
        list.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("/Users/tk/repo", list.items[0]);
    try std.testing.expectEqualStrings("/Users/tk/other dir", list.items[1]);
}
