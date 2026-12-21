const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const discovery = @import("antigravity_discovery.zig");

pub const page_size_bytes_max: u32 = 65536;
pub const page_size_bytes_min: u32 = 512;
const usable_page_bytes_min: u32 = 480;
pub const pages_visited_max: u32 = 8192;
pub const btree_depth_max: u8 = 32;
pub const overflow_pages_max: u32 = 256;
pub const record_bytes_max: u32 = 1024 * 1024;
pub const wal_frames_max: u32 = 65536;
pub const rows_max: u32 = 250_000;
pub const retries_max: u32 = 3;
pub const text_field_bytes_max: u32 = 64 * 1024;
pub const workspaces_per_row_max: u32 = 32;

const sqlite_magic = "SQLite format 3\x00";
const wal_magic_le: u32 = 0x377f0682;
const wal_magic_be: u32 = 0x377f0683;
const wal_format_version: u32 = 3007000;
const wal_file_format: u8 = 2;
pub const rollback_file_format: u8 = 1;

pub const Error = error{
    InvalidSqliteHeader,
    InvalidSqliteData,
    UnsupportedSqliteEncoding,
    UnsupportedSqliteFormat,
    SqliteSchemaUnsupported,
    SqliteBoundsExceeded,
    SqliteConcurrentModification,
};

pub const SummaryRow = struct {
    conversation_id: []u8,
    workspace_uris: []u8,
    workspaces_incomplete: bool = false,
    title: ?[]u8 = null,
    preview: ?[]u8 = null,

    pub fn deinit(self: *SummaryRow, allocator: std.mem.Allocator) void {
        allocator.free(self.conversation_id);
        allocator.free(self.workspace_uris);
        if (self.title) |t| allocator.free(t);
        if (self.preview) |p| allocator.free(p);
        self.* = undefined;
    }
};

pub const SummaryReadResult = struct {
    rows: std.StringHashMapUnmanaged(SummaryRow) = .empty,
    bytes_read: usize = 0,
    db_mtime_ns: i128,
    wal_mtime_ns: ?i128,

    pub fn deinit(self: *SummaryReadResult, allocator: std.mem.Allocator) void {
        var it = self.rows.valueIterator();
        while (it.next()) |row| row.deinit(allocator);
        self.rows.deinit(allocator);
        self.* = undefined;
    }
};

const DbHeader = struct {
    page_size: usize,
    usable_size: usize,
    page_count: u32,
};

const WalState = struct {
    endian: std.builtin.Endian = .little,
    salt1: u32 = 0,
    salt2: u32 = 0,
    committed_frames: usize = 0,
    effective_page_count: ?u32 = null,
    pages: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    header: [32]u8 = @splat(0),

    fn deinit(self: *WalState, allocator: std.mem.Allocator) void {
        self.pages.deinit(allocator);
        self.* = undefined;
    }
};

const TableMeta = struct {
    root_page: u32,
    sql: []u8,

    fn deinit(self: *TableMeta, allocator: std.mem.Allocator) void {
        allocator.free(self.sql);
        self.* = undefined;
    }
};

const ColumnLayout = struct {
    conversation_id: usize,
    workspace_uris: usize,
    title: ?usize = null,
    preview: ?usize = null,
};

pub const SnapshotPaths = struct {
    dir: std.Io.Dir,
    db: []const u8,
    wal: []const u8,
    journal: []const u8,
    opened: ?*usize = null,

    fn journalIsHot(self: SnapshotPaths, pr: *const PageReader) !bool {
        const journal = discovery.openPinnedFile(pr.io, self.dir, self.journal) catch |err|
            switch (err) {
                error.FileNotFound => return false,
                error.Canceled => return err,
                else => return true,
            };
        defer journal.close(pr.io);
        if (self.opened) |opened| {
            opened.* = std.math.add(usize, opened.*, 1) catch
                return error.ObservationMetricOverflow;
        }
        const stat = journal.stat(pr.io) catch |err| switch (err) {
            error.Canceled => return err,
            else => return true,
        };
        if (stat.kind != .file) return true;
        if (stat.size == 0) return false;
        var header: [28]u8 = undefined;
        if (stat.size < header.len) return true;
        pr.readExact(journal, &header, 0) catch |err| switch (err) {
            error.Canceled, error.SqliteBoundsExceeded => return err,
            else => return true,
        };
        return !std.mem.allEqual(u8, &header, 0);
    }

    fn unchanged(
        self: SnapshotPaths,
        io: std.Io,
        name: []const u8,
        before: ?std.Io.File.Stat,
    ) !bool {
        const after = self.dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.FileNotFound => return before == null,
                else => return err,
            };
        const initial = before orelse return false;
        return after.kind == .file and after.inode == initial.inode and
            after.size == initial.size and after.mtime.nanoseconds == initial.mtime.nanoseconds;
    }
};

const PageReader = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    db_file: std.Io.File,
    wal_file: ?std.Io.File,
    db_stat: std.Io.File.Stat,
    wal_stat: ?std.Io.File.Stat,
    db_header: [100]u8 = undefined,
    header: DbHeader = undefined,
    wal: WalState = .{},
    total_bytes: *usize,
    pages_visited: usize = 0,
    rows_visited: usize = 0,
    byte_limit: ?usize,

    fn deinit(self: *PageReader) void {
        self.wal.deinit(self.allocator);
        self.* = undefined;
    }

    fn effectivePageCount(self: *const PageReader) u32 {
        return self.wal.effective_page_count orelse self.header.page_count;
    }

    fn readExact(self: *const PageReader, file: std.Io.File, buf: []u8, off: u64) !void {
        const limit = self.byte_limit orelse std.math.maxInt(usize);
        if (buf.len > limit -| self.total_bytes.*) return error.SqliteBoundsExceeded;
        var pos: usize = 0;
        while (pos < buf.len) {
            const n = try file.readPositional(self.io, &.{buf[pos..]}, off + pos);
            if (n == 0) return error.SqliteConcurrentModification;
            self.total_bytes.* += n;
            pos += n;
        }
    }

    fn readPage(self: *PageReader, page_no: u32, out: []u8) !void {
        if (page_no == 0 or page_no > self.effectivePageCount()) {
            return error.InvalidSqliteData;
        }
        if (self.pages_visited >= pages_visited_max) return error.SqliteBoundsExceeded;
        if (out.len < self.header.page_size) return error.InvalidSqliteData;
        const buf = out[0..self.header.page_size];
        self.pages_visited += 1;
        if (self.wal.pages.get(page_no)) |wal_off| {
            const f = self.wal_file orelse return error.InvalidSqliteData;
            return self.readExact(f, buf, wal_off);
        }
        const offset = @as(u64, page_no - 1) * @as(u64, self.header.page_size);
        if (offset + buf.len > self.db_stat.size) return error.InvalidSqliteData;
        try self.readExact(self.db_file, buf, offset);
    }

    fn readHeaders(self: *PageReader) !void {
        try self.readExact(self.db_file, &self.db_header, 0);
        self.header = try parseDbHeader(&self.db_header, self.db_stat.size);
        const wf = self.wal_file orelse return;
        try loadWalState(self, wf, self.wal_stat.?.size);
        if (self.wal.pages.get(1)) |offset| {
            var header: [100]u8 = undefined;
            try self.readExact(wf, &header, offset);
            const overlay = try parseDbHeader(&header, self.db_stat.size);
            if (overlay.page_size != self.header.page_size) return error.InvalidSqliteHeader;
            self.header = overlay;
        }
    }

    fn snapshotUnchanged(self: *const PageReader, paths: SnapshotPaths) !bool {
        var hdr: [100]u8 = undefined;
        try self.readExact(self.db_file, &hdr, 0);
        if (!std.mem.eql(u8, &hdr, &self.db_header)) return false;
        if (self.wal_file) |wf| {
            if (self.wal_stat.?.size >= self.wal.header.len) {
                var wh: [32]u8 = undefined;
                try self.readExact(wf, &wh, 0);
                if (!std.mem.eql(u8, &wh, &self.wal.header)) return false;
            }
        }
        if (try self.rollbackJournalIsHot(paths)) return false;
        return try paths.unchanged(self.io, paths.db, self.db_stat) and
            try paths.unchanged(self.io, paths.wal, self.wal_stat);
    }

    fn rollbackJournalIsHot(self: *const PageReader, paths: SnapshotPaths) !bool {
        const write_version = self.db_header[18];
        const read_version = self.db_header[19];
        if (write_version == wal_file_format and read_version == wal_file_format) return false;
        return paths.journalIsHot(self);
    }
};

pub fn readConversationSummaries(
    io: std.Io,
    allocator: std.mem.Allocator,
    db_file: std.Io.File,
    wal_file: ?std.Io.File,
    byte_limit: ?usize,
) !SummaryReadResult {
    var db_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const db_path = db_buf[0..try db_file.realPath(io, &db_buf)];
    var wal_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wal_path = if (wal_file) |wf|
        wal_buf[0..try wf.realPath(io, &wal_buf)]
    else
        try std.fmt.bufPrint(&wal_buf, "{s}-wal", .{db_path});
    var journal_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const journal_path = try std.fmt.bufPrint(&journal_buf, "{s}-journal", .{db_path});
    const paths = SnapshotPaths{
        .dir = .cwd(),
        .db = db_path,
        .wal = wal_path,
        .journal = journal_path,
    };
    var total_bytes: usize = 0;
    for (0..retries_max) |_| {
        return readSummariesOnce(
            io,
            allocator,
            db_file,
            wal_file,
            byte_limit,
            &total_bytes,
            paths,
        ) catch |err| switch (err) {
            error.SqliteConcurrentModification => continue,
            else => return err,
        };
    }
    return error.SqliteConcurrentModification;
}

pub fn readSummariesOnce(
    io: std.Io,
    allocator: std.mem.Allocator,
    db_file: std.Io.File,
    wal_file: ?std.Io.File,
    byte_limit: ?usize,
    total_bytes: *usize,
    paths: SnapshotPaths,
) !SummaryReadResult {
    const db_stat = try db_file.stat(io);
    if (db_stat.kind != .file or db_stat.size < 100) return error.InvalidSqliteHeader;
    var pr = PageReader{
        .io = io,
        .allocator = allocator,
        .db_file = db_file,
        .wal_file = wal_file,
        .db_stat = db_stat,
        .wal_stat = if (wal_file) |wf| try wf.stat(io) else null,
        .byte_limit = byte_limit,
        .total_bytes = total_bytes,
    };
    defer pr.deinit();
    try pr.readHeaders();
    if (try pr.rollbackJournalIsHot(paths)) return error.SqliteConcurrentModification;
    var meta = (try findTableMeta(&pr, "conversation_summaries")) orelse
        return error.SqliteSchemaUnsupported;
    defer meta.deinit(allocator);
    const layout = try parseSummaryColumns(meta.sql);
    var out = SummaryReadResult{
        .db_mtime_ns = db_stat.mtime.nanoseconds,
        .wal_mtime_ns = if (pr.wal_stat) |st| st.mtime.nanoseconds else null,
    };
    errdefer out.deinit(allocator);
    try scanSummaryTable(&pr, meta.root_page, layout, &out.rows);
    if (!try pr.snapshotUnchanged(paths)) return error.SqliteConcurrentModification;
    out.bytes_read = total_bytes.*;
    return out;
}

fn parseDbHeader(buf: *const [100]u8, file_size: u64) Error!DbHeader {
    if (!std.mem.eql(u8, buf[0..16], sqlite_magic)) return error.InvalidSqliteHeader;
    const read_version = buf[19];
    if (read_version != rollback_file_format and read_version != wal_file_format) {
        return error.UnsupportedSqliteFormat;
    }
    const raw_ps = readU16Be(buf[16..18]);
    const page_size: usize = if (raw_ps == 1) 65536 else raw_ps;
    if (page_size < page_size_bytes_min or page_size > page_size_bytes_max or
        !std.math.isPowerOfTwo(page_size))
    {
        return error.InvalidSqliteHeader;
    }
    const reserved: usize = buf[20];
    const usable_size = page_size -| reserved;
    if (usable_size < usable_page_bytes_min) return error.InvalidSqliteHeader;
    const encoding = readU32Be(buf[56..60]);
    if (encoding != 1 and encoding != 0) return error.UnsupportedSqliteEncoding;
    const hdr_pages = readU32Be(buf[28..32]);
    const file_pages_u64 = file_size / page_size;
    const file_pages: u32 = std.math.cast(u32, file_pages_u64) orelse
        return error.SqliteBoundsExceeded;
    const change_counter = readU32Be(buf[24..28]);
    const version_valid_for = readU32Be(buf[92..96]);
    const page_count = if (hdr_pages > 0 and change_counter == version_valid_for)
        @min(hdr_pages, file_pages)
    else
        file_pages;
    if (page_count == 0) return error.InvalidSqliteHeader;
    return .{
        .page_size = page_size,
        .usable_size = usable_size,
        .page_count = page_count,
    };
}

fn loadWalState(pr: *PageReader, wal_file: std.Io.File, wal_size: u64) !void {
    const out = &pr.wal;
    const wh = &out.header;
    if (wal_size < wh.len) return;
    try pr.readExact(wal_file, wh, 0);
    const magic = readU32Be(wh[0..4]);
    const endian: std.builtin.Endian = switch (magic) {
        wal_magic_le => .little,
        wal_magic_be => .big,
        else => return,
    };
    if (readU32Be(wh[4..8]) != wal_format_version) return error.UnsupportedSqliteFormat;
    if (readU32Be(wh[8..12]) != pr.header.page_size) return;
    var s0: u32 = 0;
    var s1: u32 = 0;
    walChecksum(endian, &s0, &s1, wh[0..24]);
    if (s0 != readU32Be(wh[24..28]) or s1 != readU32Be(wh[28..32])) return;
    out.endian = endian;
    out.salt1 = readU32Be(wh[16..20]);
    out.salt2 = readU32Be(wh[20..24]);
    try walkWalFrames(pr, wal_file, wal_size, s0, s1);
}

fn walkWalFrames(
    pr: *PageReader,
    wal_file: std.Io.File,
    wal_size: u64,
    init_s0: u32,
    init_s1: u32,
) !void {
    const allocator = pr.allocator;
    const page_size = pr.header.page_size;
    const out = &pr.wal;
    const Pending = struct { page_no: u32, off: u64 };
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(allocator);
    const frame_bytes: u64 = 24 + @as(u64, page_size);
    const page_buf = try allocator.alloc(u8, page_size);
    defer allocator.free(page_buf);
    var s0 = init_s0;
    var s1 = init_s1;
    var frame_idx: usize = 0;
    while (frame_idx <= wal_frames_max) : (frame_idx += 1) {
        const off = 32 + @as(u64, frame_idx) * frame_bytes;
        if (off + frame_bytes > wal_size) break;
        var fh: [24]u8 = undefined;
        try pr.readExact(wal_file, &fh, off);
        if (readU32Be(fh[8..12]) != out.salt1 or readU32Be(fh[12..16]) != out.salt2) break;
        try pr.readExact(wal_file, page_buf, off + 24);
        var next_s0 = s0;
        var next_s1 = s1;
        walChecksum(out.endian, &next_s0, &next_s1, fh[0..8]);
        walChecksum(out.endian, &next_s0, &next_s1, page_buf);
        if (next_s0 != readU32Be(fh[16..20]) or next_s1 != readU32Be(fh[20..24])) break;
        if (frame_idx == wal_frames_max) return error.SqliteBoundsExceeded;
        s0 = next_s0;
        s1 = next_s1;
        const page_no = readU32Be(fh[0..4]);
        if (page_no == 0) return error.InvalidSqliteData;
        try pending.append(allocator, .{ .page_no = page_no, .off = off + 24 });
        const db_size = readU32Be(fh[4..8]);
        if (db_size > 0) {
            for (pending.items) |p| try out.pages.put(allocator, p.page_no, p.off);
            pending.clearRetainingCapacity();
            out.effective_page_count = db_size;
            out.committed_frames = frame_idx + 1;
        }
    }
}

fn walChecksum(endian: std.builtin.Endian, s0: *u32, s1: *u32, data: []const u8) void {
    var i: usize = 0;
    while (i + 8 <= data.len) : (i += 8) {
        const w0 = readU32(endian, data[i .. i + 4]);
        const w1 = readU32(endian, data[i + 4 .. i + 8]);
        s0.* = s0.* +% w0 +% s1.*;
        s1.* = s1.* +% w1 +% s0.*;
    }
}

const StackItem = struct { page_no: u32, depth: u8 };

fn findTableMeta(pr: *PageReader, table_name: []const u8) !?TableMeta {
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(pr.allocator);
    var stack: std.ArrayList(StackItem) = .empty;
    defer stack.deinit(pr.allocator);
    const page_buf = try pr.allocator.alloc(u8, pr.header.page_size);
    defer pr.allocator.free(page_buf);
    var payload_buf: std.ArrayList(u8) = .empty;
    defer payload_buf.deinit(pr.allocator);
    try stack.append(pr.allocator, .{ .page_no = 1, .depth = 0 });
    while (stack.pop()) |item| {
        if ((try visited.getOrPut(pr.allocator, item.page_no)).found_existing) {
            return error.InvalidSqliteData;
        }
        try pr.readPage(item.page_no, page_buf);
        const hdr_off: usize = if (item.page_no == 1) 100 else 0;
        if (hdr_off + 8 > pr.header.usable_size) return error.InvalidSqliteData;
        const ptype = page_buf[hdr_off];
        if (ptype == 0x05) {
            try pushInteriorChildren(
                pr.allocator,
                page_buf,
                pr.header.usable_size,
                hdr_off,
                item.depth,
                &stack,
            );
            continue;
        }
        if (ptype != 0x0d) return error.InvalidSqliteData;
        if (try findTableInLeaf(pr, page_buf, hdr_off, table_name, &payload_buf)) |meta| {
            return meta;
        }
    }
    return null;
}

fn findTableInLeaf(
    pr: *PageReader,
    page: []const u8,
    hdr_off: usize,
    table_name: []const u8,
    payload_buf: *std.ArrayList(u8),
) !?TableMeta {
    const cell_count = readU16Be(page[hdr_off + 3 .. hdr_off + 5]);
    const ptr_base = hdr_off + 8;
    if (ptr_base + @as(usize, cell_count) * 2 > pr.header.usable_size) {
        return error.InvalidSqliteData;
    }
    for (0..cell_count) |i| {
        const ptr_off = ptr_base + i * 2;
        const cell_off = readU16Be(page[ptr_off .. ptr_off + 2]);
        const rec = try readLeafCellPayload(pr, page, cell_off, payload_buf);
        if (try matchSchemaRecord(pr.allocator, rec, table_name)) |meta| return meta;
    }
    return null;
}

fn matchSchemaRecord(
    allocator: std.mem.Allocator,
    rec: []const u8,
    table_name: []const u8,
) !?TableMeta {
    var fields: [5]FieldVal = @splat(.none);
    try decodeRecordFields(rec, &.{ 0, 1, 3, 4 }, &fields);
    const kind = switch (fields[0]) {
        .text => |t| t,
        else => return null,
    };
    const name = switch (fields[1]) {
        .text => |t| t,
        else => return null,
    };
    if (!std.ascii.eqlIgnoreCase(kind, "table") or !std.ascii.eqlIgnoreCase(name, table_name)) {
        return null;
    }
    const root_i = switch (fields[3]) {
        .int => |v| v,
        else => return error.SqliteSchemaUnsupported,
    };
    const root_page = std.math.cast(u32, root_i) orelse return error.SqliteSchemaUnsupported;
    if (root_page == 0) return error.SqliteSchemaUnsupported;
    const sql_text = switch (fields[4]) {
        .text => |t| t,
        else => return error.SqliteSchemaUnsupported,
    };
    return .{ .root_page = root_page, .sql = try allocator.dupe(u8, sql_text) };
}

fn scanSummaryTable(
    pr: *PageReader,
    root_page: u32,
    layout: ColumnLayout,
    rows: *std.StringHashMapUnmanaged(SummaryRow),
) !void {
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(pr.allocator);
    var stack: std.ArrayList(StackItem) = .empty;
    defer stack.deinit(pr.allocator);
    const page_buf = try pr.allocator.alloc(u8, pr.header.page_size);
    defer pr.allocator.free(page_buf);
    var payload_buf: std.ArrayList(u8) = .empty;
    defer payload_buf.deinit(pr.allocator);
    try stack.append(pr.allocator, .{ .page_no = root_page, .depth = 0 });
    while (stack.pop()) |item| {
        if ((try visited.getOrPut(pr.allocator, item.page_no)).found_existing) {
            return error.InvalidSqliteData;
        }
        try pr.readPage(item.page_no, page_buf);
        const hdr_off: usize = if (item.page_no == 1) 100 else 0;
        if (hdr_off + 8 > pr.header.usable_size) return error.InvalidSqliteData;
        const ptype = page_buf[hdr_off];
        if (ptype == 0x05) {
            try pushInteriorChildren(
                pr.allocator,
                page_buf,
                pr.header.usable_size,
                hdr_off,
                item.depth,
                &stack,
            );
            continue;
        }
        if (ptype != 0x0d) return error.InvalidSqliteData;
        try scanSummaryLeaf(pr, page_buf, hdr_off, layout, &payload_buf, rows);
    }
}

fn scanSummaryLeaf(
    pr: *PageReader,
    page: []const u8,
    hdr_off: usize,
    layout: ColumnLayout,
    payload_buf: *std.ArrayList(u8),
    rows: *std.StringHashMapUnmanaged(SummaryRow),
) !void {
    const cell_count = readU16Be(page[hdr_off + 3 .. hdr_off + 5]);
    const ptr_base = hdr_off + 8;
    if (ptr_base + @as(usize, cell_count) * 2 > pr.header.usable_size) {
        return error.InvalidSqliteData;
    }
    for (0..cell_count) |i| {
        pr.rows_visited += 1;
        try checkSummaryRowCount(pr.rows_visited);
        const ptr_off = ptr_base + i * 2;
        const cell_off = readU16Be(page[ptr_off .. ptr_off + 2]);
        const rec = try readLeafCellPayload(pr, page, cell_off, payload_buf);
        try decodeSummaryRow(pr.allocator, rec, layout, rows);
    }
}

fn checkSummaryRowCount(count: usize) Error!void {
    if (count > rows_max) return error.SqliteBoundsExceeded;
}

fn decodeSummaryRow(
    allocator: std.mem.Allocator,
    rec: []const u8,
    layout: ColumnLayout,
    rows: *std.StringHashMapUnmanaged(SummaryRow),
) !void {
    var wanted_buf: [4]usize = undefined;
    var wlen: usize = 0;
    wanted_buf[wlen] = layout.conversation_id;
    wlen += 1;
    wanted_buf[wlen] = layout.workspace_uris;
    wlen += 1;
    if (layout.title) |t| {
        wanted_buf[wlen] = t;
        wlen += 1;
    }
    if (layout.preview) |p| {
        wanted_buf[wlen] = p;
        wlen += 1;
    }
    var vals: [4]FieldVal = @splat(.none);
    try decodeRecordFieldsMapped(rec, wanted_buf[0..wlen], vals[0..wlen]);
    const cid = switch (vals[0]) {
        .text => |t| t,
        else => return,
    };
    if (!claude_parser.isUuid(cid)) return;
    const ws = switch (vals[1]) {
        .text => |t| t,
        else => "",
    };
    var title_slice: ?[]const u8 = null;
    var preview_slice: ?[]const u8 = null;
    var idx: usize = 2;
    if (layout.title != null) {
        if (vals[idx] == .text and vals[idx].text.len > 0 and
            vals[idx].text.len <= text_field_bytes_max and
            std.unicode.utf8ValidateSlice(vals[idx].text))
        {
            title_slice = vals[idx].text;
        }
        idx += 1;
    }
    if (layout.preview != null) {
        if (vals[idx] == .text and vals[idx].text.len > 0 and
            vals[idx].text.len <= text_field_bytes_max and
            std.unicode.utf8ValidateSlice(vals[idx].text))
        {
            preview_slice = vals[idx].text;
        }
    }
    try storeSummaryRow(allocator, rows, cid, ws, title_slice, preview_slice);
}

fn storeSummaryRow(
    allocator: std.mem.Allocator,
    rows: *std.StringHashMapUnmanaged(SummaryRow),
    cid: []const u8,
    ws: []const u8,
    title_slice: ?[]const u8,
    preview_slice: ?[]const u8,
) !void {
    const conversation_id = try allocator.dupe(u8, cid);
    errdefer allocator.free(conversation_id);
    const workspace_uris = try allocator.dupe(u8, ws[0..@min(ws.len, text_field_bytes_max)]);
    errdefer allocator.free(workspace_uris);
    const title = if (title_slice) |t| try allocator.dupe(u8, t) else null;
    errdefer if (title) |t| allocator.free(t);
    const preview = if (preview_slice) |p| try allocator.dupe(u8, p) else null;
    errdefer if (preview) |p| allocator.free(p);
    const gop = try rows.getOrPut(allocator, conversation_id);
    if (gop.found_existing) {
        gop.value_ptr.deinit(allocator);
        gop.key_ptr.* = conversation_id;
    }
    gop.value_ptr.* = .{
        .conversation_id = conversation_id,
        .workspace_uris = workspace_uris,
        .workspaces_incomplete = ws.len > text_field_bytes_max,
        .title = title,
        .preview = preview,
    };
}

fn pushInteriorChildren(
    allocator: std.mem.Allocator,
    page: []const u8,
    usable_size: usize,
    hdr_off: usize,
    depth: u8,
    stack: *std.ArrayList(StackItem),
) !void {
    if (depth >= btree_depth_max) return error.SqliteBoundsExceeded;
    if (hdr_off + 12 > usable_size) return error.InvalidSqliteData;
    const cell_count = readU16Be(page[hdr_off + 3 .. hdr_off + 5]);
    const right_child = readU32Be(page[hdr_off + 8 .. hdr_off + 12]);
    const ptr_base = hdr_off + 12;
    if (ptr_base + @as(usize, cell_count) * 2 > usable_size) return error.InvalidSqliteData;
    if (right_child == 0) return error.InvalidSqliteData;
    try stack.append(allocator, .{ .page_no = right_child, .depth = depth + 1 });
    var i: usize = cell_count;
    while (i > 0) {
        i -= 1;
        const ptr_off = ptr_base + i * 2;
        const cell_off: usize = readU16Be(page[ptr_off .. ptr_off + 2]);
        if (cell_off + 4 > usable_size) return error.InvalidSqliteData;
        const left_child = readU32Be(page[cell_off .. cell_off + 4]);
        if (left_child == 0) return error.InvalidSqliteData;
        try stack.append(allocator, .{ .page_no = left_child, .depth = depth + 1 });
    }
}

fn readLeafCellPayload(
    pr: *PageReader,
    page: []const u8,
    cell_off: u16,
    overflow_buf: *std.ArrayList(u8),
) ![]const u8 {
    const usable = pr.header.usable_size;
    var pos: usize = cell_off;
    if (pos >= usable) return error.InvalidSqliteData;
    const payload_size_u64 = try readVarint(page[0..usable], &pos);
    _ = try readVarint(page[0..usable], &pos);
    const payload_size = std.math.cast(usize, payload_size_u64) orelse
        return error.SqliteBoundsExceeded;
    if (payload_size > record_bytes_max) return error.SqliteBoundsExceeded;
    const local_bytes_max = usable - 35;
    if (payload_size <= local_bytes_max) {
        if (pos + payload_size > usable) return error.InvalidSqliteData;
        return page[pos .. pos + payload_size];
    }
    const local_bytes_min = ((usable - 12) * 32) / 255 - 23;
    const k = local_bytes_min + ((payload_size - local_bytes_min) % (usable - 4));
    const local_len = if (k <= local_bytes_max) k else local_bytes_min;
    if (pos + local_len + 4 > usable) return error.InvalidSqliteData;
    overflow_buf.clearRetainingCapacity();
    try overflow_buf.ensureTotalCapacity(pr.allocator, payload_size);
    overflow_buf.appendSliceAssumeCapacity(page[pos .. pos + local_len]);
    const next_ovf = readU32Be(page[pos + local_len .. pos + local_len + 4]);
    return try readOverflowChain(pr, next_ovf, payload_size, overflow_buf);
}

fn readOverflowChain(
    pr: *PageReader,
    first_page: u32,
    payload_size: usize,
    out: *std.ArrayList(u8),
) ![]const u8 {
    const usable = pr.header.usable_size;
    const ovf_buf = try pr.allocator.alloc(u8, pr.header.page_size);
    defer pr.allocator.free(ovf_buf);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(pr.allocator);
    var cur = first_page;
    var steps: usize = 0;
    while (out.items.len < payload_size) {
        if (cur == 0) return error.InvalidSqliteData;
        if (steps >= overflow_pages_max) return error.SqliteBoundsExceeded;
        if ((try seen.getOrPut(pr.allocator, cur)).found_existing) {
            return error.InvalidSqliteData;
        }
        try pr.readPage(cur, ovf_buf);
        const next_page = readU32Be(ovf_buf[0..4]);
        const rem = payload_size - out.items.len;
        const take = @min(rem, usable - 4);
        out.appendSliceAssumeCapacity(ovf_buf[4 .. 4 + take]);
        cur = next_page;
        steps += 1;
    }
    return out.items;
}

const FieldVal = union(enum) {
    none,
    null_val,
    int: i64,
    text: []const u8,
    other,
};

fn decodeRecordFields(rec: []const u8, cols: []const usize, out: []FieldVal) !void {
    var hdr_pos: usize = 0;
    const hdr_len_u64 = try readVarint(rec, &hdr_pos);
    const hdr_len = std.math.cast(usize, hdr_len_u64) orelse return error.InvalidSqliteData;
    if (hdr_len < hdr_pos or hdr_len > rec.len) return error.InvalidSqliteData;
    var body_pos: usize = hdr_len;
    var col_idx: usize = 0;
    while (hdr_pos < hdr_len) : (col_idx += 1) {
        const st = try readVarint(rec[0..hdr_len], &hdr_pos);
        const flen = try serialTypeLen(st);
        if (body_pos + flen > rec.len) return error.InvalidSqliteData;
        for (cols) |target| {
            if (target == col_idx and target < out.len) {
                out[target] = decodeScalar(st, rec[body_pos .. body_pos + flen]);
            }
        }
        body_pos += flen;
    }
}

fn decodeRecordFieldsMapped(rec: []const u8, cols: []const usize, out: []FieldVal) !void {
    var hdr_pos: usize = 0;
    const hdr_len_u64 = try readVarint(rec, &hdr_pos);
    const hdr_len = std.math.cast(usize, hdr_len_u64) orelse return error.InvalidSqliteData;
    if (hdr_len < hdr_pos or hdr_len > rec.len) return error.InvalidSqliteData;
    var body_pos: usize = hdr_len;
    var col_idx: usize = 0;
    while (hdr_pos < hdr_len) : (col_idx += 1) {
        const st = try readVarint(rec[0..hdr_len], &hdr_pos);
        const flen = try serialTypeLen(st);
        if (body_pos + flen > rec.len) return error.InvalidSqliteData;
        for (cols, 0..) |target, slot| {
            if (target == col_idx) {
                out[slot] = decodeScalar(st, rec[body_pos .. body_pos + flen]);
            }
        }
        body_pos += flen;
    }
}

fn serialTypeLen(st: u64) Error!usize {
    return switch (st) {
        0, 8, 9 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        5 => 6,
        6, 7 => 8,
        10, 11 => error.InvalidSqliteData,
        else => std.math.cast(usize, (st - 12) / 2) orelse error.SqliteBoundsExceeded,
    };
}

fn decodeScalar(st: u64, bytes: []const u8) FieldVal {
    return switch (st) {
        0 => .null_val,
        1...6 => .{ .int = decodeSignedBe(bytes) },
        8 => .{ .int = 0 },
        9 => .{ .int = 1 },
        else => if (st >= 13 and (st & 1) == 1) .{ .text = bytes } else .other,
    };
}

fn decodeSignedBe(bytes: []const u8) i64 {
    if (bytes.len == 0) return 0;
    var v: u64 = if ((bytes[0] & 0x80) != 0) std.math.maxInt(u64) else 0;
    for (bytes) |b| v = (v << 8) | b;
    return @bitCast(v);
}

fn readVarint(buf: []const u8, pos: *usize) Error!u64 {
    var result: u64 = 0;
    var count: usize = 0;
    while (count < 9) : (count += 1) {
        if (pos.* >= buf.len) return error.InvalidSqliteData;
        const b = buf[pos.*];
        pos.* += 1;
        if (count == 8) {
            result = (result << 8) | b;
            return result;
        }
        result = (result << 7) | (b & 0x7f);
        if ((b & 0x80) == 0) return result;
    }
    return error.InvalidSqliteData;
}

pub fn parseSummaryColumns(sql: []const u8) Error!ColumnLayout {
    const open = findTopLevelParen(sql) orelse return error.SqliteSchemaUnsupported;
    const body = sliceBalancedParens(sql, open) orelse return error.SqliteSchemaUnsupported;
    if (tableWithoutRowid(sql[open + body.len + 2 ..])) return error.SqliteSchemaUnsupported;
    var conv_id: ?usize = null;
    var workspace_uris: ?usize = null;
    var title: ?usize = null;
    var preview: ?usize = null;
    var col_idx: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;
    while (i <= body.len) : (i += 1) {
        if (i < body.len) {
            if (skipSqlQuotedOrComment(body, &i)) continue;
            if (body[i] == '(') {
                depth += 1;
                continue;
            }
            if (body[i] == ')') {
                depth -|= 1;
                continue;
            }
            if (body[i] != ',' or depth != 0) continue;
        }
        const part = std.mem.trim(u8, body[start..i], " \t\r\n");
        start = i + 1;
        const ident = parseFirstSqlIdent(part) orelse return error.SqliteSchemaUnsupported;
        if (!ident.quoted and isTableConstraintKeyword(ident.name)) continue;
        const definition = part[ident.end..];
        const decoded = isDecodedSummaryColumn(ident.name);
        if (columnStorageUnsupported(definition, decoded)) return error.SqliteSchemaUnsupported;
        if (std.ascii.eqlIgnoreCase(ident.name, "conversation_id")) conv_id = col_idx;
        if (std.ascii.eqlIgnoreCase(ident.name, "workspace_uris")) workspace_uris = col_idx;
        if (std.ascii.eqlIgnoreCase(ident.name, "title")) title = col_idx;
        if (std.ascii.eqlIgnoreCase(ident.name, "preview")) preview = col_idx;
        col_idx += 1;
    }
    return .{
        .conversation_id = conv_id orelse return error.SqliteSchemaUnsupported,
        .workspace_uris = workspace_uris orelse return error.SqliteSchemaUnsupported,
        .title = title,
        .preview = preview,
    };
}

const SqlIdent = struct { name: []const u8, quoted: bool, end: usize };

fn tableWithoutRowid(options: []const u8) bool {
    var i: usize = 0;
    while (i < options.len) : (i += 1) {
        if (skipSqlQuotedOrComment(options, &i) or !isSqlWordByte(options[i])) continue;
        if (!std.ascii.eqlIgnoreCase(sqlWord(options, &i), "WITHOUT")) continue;
        const next = parseFirstSqlIdent(options[i + 1 ..]) orelse continue;
        if (!next.quoted and std.ascii.eqlIgnoreCase(next.name, "ROWID")) return true;
    }
    return false;
}

fn isDecodedSummaryColumn(name: []const u8) bool {
    const names = [_][]const u8{ "conversation_id", "workspace_uris", "title", "preview" };
    for (names) |decoded| {
        if (std.ascii.eqlIgnoreCase(name, decoded)) return true;
    }
    return false;
}

fn columnStorageUnsupported(definition: []const u8, decoded: bool) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < definition.len) : (i += 1) {
        if (skipSqlQuotedOrComment(definition, &i)) continue;
        const c = definition[i];
        if (c == '(') depth += 1;
        if (c == ')') depth -|= 1;
        if (depth != 0 or !isSqlWordByte(c)) continue;
        const word = sqlWord(definition, &i);
        if (std.ascii.eqlIgnoreCase(word, "GENERATED")) return true;
        if (std.ascii.eqlIgnoreCase(word, "AS")) return true;
        if (std.ascii.eqlIgnoreCase(word, "SET")) {
            const action = parseFirstSqlIdent(definition[i + 1 ..]) orelse continue;
            if (!action.quoted and std.ascii.eqlIgnoreCase(action.name, "DEFAULT")) i += action.end;
            continue;
        }
        if (!decoded or !std.ascii.eqlIgnoreCase(word, "DEFAULT")) continue;
        if (!columnDefaultIsEmpty(definition[i + 1 ..])) return true;
    }
    return false;
}

fn columnDefaultIsEmpty(value_sql: []const u8) bool {
    const value = parseFirstSqlIdent(value_sql) orelse return false;
    if (!value.quoted) return std.ascii.eqlIgnoreCase(value.name, "NULL");
    const quote = value_sql[value.end - 1];
    if (value.name.len != 0 or (quote != '\'' and quote != '"')) return false;
    const rest = value_sql[value.end..];
    const next = parseFirstSqlIdent(rest) orelse return sqlBlank(rest);
    return !next.quoted and std.ascii.isAlphabetic(next.name[0]);
}

fn sqlBlank(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (std.ascii.isWhitespace(s[i])) continue;
        if (s[i] != '-' and s[i] != '/') return false;
        if (!skipSqlQuotedOrComment(s, &i)) return false;
    }
    return true;
}

fn sqlWord(s: []const u8, i: *usize) []const u8 {
    const start = i.*;
    while (i.* + 1 < s.len and isSqlWordByte(s[i.* + 1])) : (i.* += 1) {}
    return s[start .. i.* + 1];
}

fn isSqlWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

fn parseFirstSqlIdent(s: []const u8) ?SqlIdent {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (std.ascii.isWhitespace(s[i])) continue;
        if (s[i] != '-' and s[i] != '/') break;
        if (!skipSqlQuotedOrComment(s, &i)) break;
    }
    if (i >= s.len) return null;
    const c = s[i];
    if (c == '`' or c == '"' or c == '\'' or c == '[') {
        const start = i + 1;
        if (!skipSqlQuotedOrComment(s, &i) or i >= s.len) return null;
        return .{ .name = s[start..i], .quoted = true, .end = i + 1 };
    }
    const start = i;
    while (i < s.len and isSqlWordByte(s[i])) : (i += 1) {}
    if (i == start) return null;
    return .{ .name = s[start..i], .quoted = false, .end = i };
}

fn isTableConstraintKeyword(word: []const u8) bool {
    const kws = [_][]const u8{ "PRIMARY", "UNIQUE", "CHECK", "FOREIGN", "CONSTRAINT" };
    for (kws) |kw| {
        if (std.ascii.eqlIgnoreCase(word, kw)) return true;
    }
    return false;
}

fn findTopLevelParen(sql: []const u8) ?usize {
    var i: usize = 0;
    while (i < sql.len) : (i += 1) {
        if (skipSqlQuotedOrComment(sql, &i)) continue;
        if (sql[i] == '(') return i;
    }
    return null;
}

fn sliceBalancedParens(sql: []const u8, open: usize) ?[]const u8 {
    var depth: usize = 0;
    var i: usize = open;
    while (i < sql.len) : (i += 1) {
        if (skipSqlQuotedOrComment(sql, &i)) continue;
        if (sql[i] == '(') {
            depth += 1;
        } else if (sql[i] == ')') {
            depth -= 1;
            if (depth == 0) return sql[open + 1 .. i];
        }
    }
    return null;
}

fn skipSqlQuotedOrComment(s: []const u8, i: *usize) bool {
    const c = s[i.*];
    if (c == '\'' or c == '"' or c == '`' or c == '[') {
        const close: u8 = if (c == '[') ']' else c;
        i.* += 1;
        while (i.* < s.len) : (i.* += 1) {
            if (s[i.*] == close) {
                if (close != ']' and i.* + 1 < s.len and s[i.* + 1] == close) {
                    i.* += 1;
                    continue;
                }
                return true;
            }
        }
        return true;
    }
    if (c == '-' and i.* + 1 < s.len and s[i.* + 1] == '-') {
        while (i.* < s.len and s[i.*] != '\n') : (i.* += 1) {}
        return true;
    }
    if (c == '/' and i.* + 1 < s.len and s[i.* + 1] == '*') {
        i.* += 2;
        while (i.* + 1 < s.len and !(s[i.*] == '*' and s[i.* + 1] == '/')) : (i.* += 1) {}
        if (i.* + 1 < s.len) i.* += 1;
        return true;
    }
    return false;
}

fn readU16Be(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}

fn readU32Be(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

fn readU32(endian: std.builtin.Endian, b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], endian);
}

fn encodeVarint(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var tmp: [9]u8 = undefined;
    var n: usize = 0;
    var v = value;
    if (v <= 0x7f) {
        try out.append(allocator, @intCast(v));
        return;
    }
    while (v > 0 and n < 8) : (n += 1) {
        tmp[n] = @as(u8, @intCast(v & 0x7f)) | (if (n == 0) @as(u8, 0) else @as(u8, 0x80));
        v >>= 7;
    }
    while (n > 0) {
        n -= 1;
        try out.append(allocator, tmp[n]);
    }
}

fn buildRecord(allocator: std.mem.Allocator, cols: []const FieldVal) ![]u8 {
    var hdr_body: std.ArrayList(u8) = .empty;
    defer hdr_body.deinit(allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    for (cols) |col| {
        switch (col) {
            .null_val, .none, .other => try encodeVarint(&hdr_body, allocator, 0),
            .int => |v| {
                if (v == 0) {
                    try encodeVarint(&hdr_body, allocator, 8);
                } else if (v == 1) {
                    try encodeVarint(&hdr_body, allocator, 9);
                } else {
                    try encodeVarint(&hdr_body, allocator, 4);
                    var b: [4]u8 = undefined;
                    std.mem.writeInt(i32, &b, @intCast(v), .big);
                    try body.appendSlice(allocator, &b);
                }
            },
            .text => |t| {
                try encodeVarint(&hdr_body, allocator, @as(u64, t.len) * 2 + 13);
                try body.appendSlice(allocator, t);
            },
        }
    }
    const total_hdr: usize = if (hdr_body.items.len + 1 > 127)
        hdr_body.items.len + 2
    else
        hdr_body.items.len + 1;
    var rec: std.ArrayList(u8) = .empty;
    errdefer rec.deinit(allocator);
    try encodeVarint(&rec, allocator, total_hdr);
    try rec.appendSlice(allocator, hdr_body.items);
    try rec.appendSlice(allocator, body.items);
    return rec.toOwnedSlice(allocator);
}

fn writeLeafPage(
    allocator: std.mem.Allocator,
    page: []u8,
    hdr_off: usize,
    records: []const []const u8,
) !void {
    @memset(page[hdr_off..], 0);
    page[hdr_off] = 0x0d;
    std.mem.writeInt(u16, page[hdr_off + 3 ..][0..2], @intCast(records.len), .big);
    var content_end: usize = page.len;
    for (records, 0..) |rec, idx| {
        var cell: std.ArrayList(u8) = .empty;
        defer cell.deinit(allocator);
        try encodeVarint(&cell, allocator, rec.len);
        try encodeVarint(&cell, allocator, idx + 1);
        try cell.appendSlice(allocator, rec);
        content_end -= cell.items.len;
        @memcpy(page[content_end .. content_end + cell.items.len], cell.items);
        const ptr_off = hdr_off + 8 + idx * 2;
        std.mem.writeInt(u16, page[ptr_off..][0..2], @intCast(content_end), .big);
    }
    std.mem.writeInt(u16, page[hdr_off + 5 ..][0..2], @intCast(content_end), .big);
}

pub fn writeTestSummaryDb(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    sub_path: []const u8,
    conv_id: []const u8,
    workspace_uris_json: []const u8,
    title: ?[]const u8,
    preview: ?[]const u8,
) !void {
    const db = try buildTestSummaryDbAlloc(
        allocator,
        conv_id,
        workspace_uris_json,
        title,
        preview,
    );
    defer allocator.free(db);
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = db });
}

pub fn buildTestSummaryDbAlloc(
    allocator: std.mem.Allocator,
    conv_id: []const u8,
    workspace_uris_json: []const u8,
    title: ?[]const u8,
    preview: ?[]const u8,
) ![]u8 {
    const d_rec = try buildRecord(allocator, &.{
        .{ .text = conv_id },
        .{ .text = workspace_uris_json },
        if (title) |t| .{ .text = t } else .null_val,
        if (preview) |p| .{ .text = p } else .null_val,
    });
    defer allocator.free(d_rec);
    return buildSingleRowDbAlloc(allocator, 4096, d_rec);
}

fn initTestDbHeader(page1: []u8, page_size: u16, page_count: u32) void {
    @memcpy(page1[0..16], sqlite_magic);
    std.mem.writeInt(u16, page1[16..18], page_size, .big);
    page1[18] = 2;
    page1[19] = 2;
    page1[20] = 0;
    page1[21] = 64;
    page1[22] = 32;
    page1[23] = 32;
    std.mem.writeInt(u32, page1[24..28], 1, .big);
    std.mem.writeInt(u32, page1[28..32], page_count, .big);
    std.mem.writeInt(u32, page1[56..60], 1, .big);
    std.mem.writeInt(u32, page1[92..96], 1, .big);
}

const test_wal_salt1: u32 = 0x12345678;
const test_wal_salt2: u32 = 0x9abcdef0;

fn testWalHeader(page_size: usize, version: u32, s0: *u32, s1: *u32) [32]u8 {
    var wh: [32]u8 = @splat(0);
    std.mem.writeInt(u32, wh[0..4], wal_magic_le, .big);
    std.mem.writeInt(u32, wh[4..8], version, .big);
    std.mem.writeInt(u32, wh[8..12], @intCast(page_size), .big);
    std.mem.writeInt(u32, wh[16..20], test_wal_salt1, .big);
    std.mem.writeInt(u32, wh[20..24], test_wal_salt2, .big);
    walChecksum(.little, s0, s1, wh[0..24]);
    std.mem.writeInt(u32, wh[24..28], s0.*, .big);
    std.mem.writeInt(u32, wh[28..32], s1.*, .big);
    return wh;
}

fn appendWalFrame(
    allocator: std.mem.Allocator,
    wal: *std.ArrayList(u8),
    page_no: u32,
    db_size: u32,
    s0: *u32,
    s1: *u32,
    page: []const u8,
) !void {
    var fh: [24]u8 = @splat(0);
    std.mem.writeInt(u32, fh[0..4], page_no, .big);
    std.mem.writeInt(u32, fh[4..8], db_size, .big);
    std.mem.writeInt(u32, fh[8..12], test_wal_salt1, .big);
    std.mem.writeInt(u32, fh[12..16], test_wal_salt2, .big);
    walChecksum(.little, s0, s1, fh[0..8]);
    walChecksum(.little, s0, s1, page);
    std.mem.writeInt(u32, fh[16..20], s0.*, .big);
    std.mem.writeInt(u32, fh[20..24], s1.*, .big);
    try wal.appendSlice(allocator, &fh);
    try wal.appendSlice(allocator, page);
}

test "parseSummaryColumns counts commented columns and skips commented constraints" {
    const sql =
        "CREATE TABLE conversation_summaries (" ++
        "/* unrelated, ) */ extra int, -- ignoring (,)\n [conversation_id] text, " ++
        "/* a */ -- b\n/* c */ title text, /* d */ preview text, " ++
        "-- e\n workspace_uris text, /* f */ PRIMARY KEY (conversation_id))";
    const cols = try parseSummaryColumns(sql);
    try std.testing.expectEqual(1, cols.conversation_id);
    try std.testing.expectEqual(2, cols.title.?);
    try std.testing.expectEqual(3, cols.preview.?);
    try std.testing.expectEqual(4, cols.workspace_uris);
}

test "parseSummaryColumns keeps physical positions through extended and escaped identifiers" {
    const sql = "CREATE TABLE t (备注 TEXT, conversation_id TEXT, title TEXT, " ++
        "title$extra TEXT, \"title\"\"copy\" TEXT, [preview] TEXT, " ++
        "`preview``copy` TEXT, workspace_uris TEXT)";
    const cols = try parseSummaryColumns(sql);
    try std.testing.expectEqual(1, cols.conversation_id);
    try std.testing.expectEqual(2, cols.title.?);
    try std.testing.expectEqual(5, cols.preview.?);
    try std.testing.expectEqual(7, cols.workspace_uris);
}

test "parseSummaryColumns rejects an unparseable column instead of shifting fields" {
    for ([_][]const u8{ "? TEXT", "/* no name */", "", "\"unclosed TEXT" }) |bad| {
        var buffer: [128]u8 = undefined;
        const sql = try std.fmt.bufPrint(
            &buffer,
            "CREATE TABLE t (conversation_id TEXT, {s}, workspace_uris TEXT)",
            .{bad},
        );
        try std.testing.expectError(error.SqliteSchemaUnsupported, parseSummaryColumns(sql));
    }
}

test "parseSummaryColumns handles quoted identifiers and table constraints" {
    const sql =
        "CREATE TABLE `conversation_summaries` (" ++
        "`conversation_id` text, `title` text NOT NULL, " ++
        "`preview` text, `workspace_uris` text NOT NULL, " ++
        "PRIMARY KEY (`conversation_id`))";
    const cols = try parseSummaryColumns(sql);
    try std.testing.expectEqual(@as(usize, 0), cols.conversation_id);
    try std.testing.expectEqual(@as(usize, 1), cols.title.?);
    try std.testing.expectEqual(@as(usize, 2), cols.preview.?);
    try std.testing.expectEqual(@as(usize, 3), cols.workspace_uris);
}

const decoded_default_accepts = [_][]const u8{
    "NULL",
    "null",
    "''",
    "\"\"",
    "'' NOT NULL",
    "\"\" COLLATE NOCASE",
    "/* a */ ''-- b\n CHECK (1)",
    "\"\"/* c */",
    "'' DEFAULT NULL",
};

const decoded_default_rejects = [_][]const u8{
    "'[\"file:///repo\"]'",
    "'x'",
    "\"x\"",
    "' '",
    "''''",
    "\"\"\"\"",
    "``",
    "[]",
    "0",
    "-1",
    "false",
    "(1)",
    "(CAST(1 AS TEXT))",
    "CURRENT_TIMESTAMP",
    "'WITHOUT ROWID'",
    "'NULL'",
    "\"NULL\"",
    "NULLIFY",
    "NULL DEFAULT 0",
    "'' DEFAULT 0",
    "'' || 'x'",
    "'' ''",
    "\"\" 0",
    "",
};

const unread_default_accepts = [_][]const u8{
    "0",
    "-1",
    "'x'",
    "\"x\"",
    "(1)",
    "(CAST(1 AS TEXT))",
    "false",
    "CURRENT_TIMESTAMP",
    "'[\"file:///repo\"]'",
    "''''",
    "'GENERATED ALWAYS AS (1)'",
    "NULL DEFAULT 0",
};

const unread_generated_rejects = [_][]const u8{
    "INT GENERATED ALWAYS AS (1) VIRTUAL",
    "INT GENERATED ALWAYS AS (1) STORED",
    "INT AS (1)",
    "TEXT aS ('x') STORED",
    "INT DEFAULT 0 GENERATED ALWAYS AS (1)",
    "TEXT DEFAULT 'x' AS (1)",
};

test "parseSummaryColumns accepts only NULL and empty defaults on decoded columns" {
    const prefix = "CREATE TABLE t (conversation_id TEXT, workspace_uris TEXT ";
    _ = try parseSummaryColumns(prefix ++ "dEfAuLt /* 'x' */ -- skip\n nUlL UNIQUE)");
    _ = try parseSummaryColumns(prefix ++ "CHECK (title != 'DEFAULT 1'), title \"DEFAULT\")");
    _ = try parseSummaryColumns(prefix ++ "/* DEFAULT 1 */ -- DEFAULT 2\n)");
    const foreign_key = prefix ++ "REFERENCES dirs(name) ON DELETE SET /* action */ DEFAULT";
    _ = try parseSummaryColumns(foreign_key ++ ")");
    try std.testing.expectError(
        error.SqliteSchemaUnsupported,
        parseSummaryColumns(foreign_key ++ " DEFAULT 0)"),
    );
    inline for (decoded_default_accepts) |value| {
        _ = try parseSummaryColumns(prefix ++ "DEFAULT " ++ value ++ ")");
    }
    inline for (decoded_default_rejects) |value| {
        try std.testing.expectError(
            error.SqliteSchemaUnsupported,
            parseSummaryColumns(prefix ++ "DEFAULT " ++ value ++ ")"),
        );
    }
}

test "parseSummaryColumns checks defaults on each of the four decoded columns" {
    const columns = "CREATE TABLE t (conversation_id TEXT{s}, workspace_uris TEXT{s}, " ++
        "title TEXT{s}, preview TEXT{s})";
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ " DEFAULT ''", " DEFAULT \"\"", " DEFAULT NULL" }) |clause| {
        const sql = try std.fmt.bufPrint(&buffer, columns, .{ clause, clause, clause, clause });
        const cols = try parseSummaryColumns(sql);
        try std.testing.expectEqual(0, cols.conversation_id);
        try std.testing.expectEqual(1, cols.workspace_uris);
        try std.testing.expectEqual(2, cols.title.?);
        try std.testing.expectEqual(3, cols.preview.?);
    }
    for ([_][]const u8{ " DEFAULT 'x'", " DEFAULT 0", " DEFAULT (1)" }) |clause| {
        for (0..4) |slot| {
            var clauses: [4][]const u8 = @splat("");
            clauses[slot] = clause;
            const sql = try std.fmt.bufPrint(&buffer, columns, .{
                clauses[0],
                clauses[1],
                clauses[2],
                clauses[3],
            });
            try std.testing.expectError(error.SqliteSchemaUnsupported, parseSummaryColumns(sql));
        }
    }
}

test "parseSummaryColumns ignores unread column defaults but rejects generated columns" {
    const head = "CREATE TABLE t (conversation_id TEXT, extra ";
    const tail = ", workspace_uris TEXT, title TEXT)";
    inline for (unread_default_accepts) |value| {
        const cols = try parseSummaryColumns(head ++ "INT DEFAULT " ++ value ++ tail);
        try std.testing.expectEqual(0, cols.conversation_id);
        try std.testing.expectEqual(2, cols.workspace_uris);
        try std.testing.expectEqual(3, cols.title.?);
    }
    inline for (unread_generated_rejects) |definition| {
        try std.testing.expectError(
            error.SqliteSchemaUnsupported,
            parseSummaryColumns(head ++ definition ++ tail),
        );
    }
    const decoded_generated = "CREATE TABLE t (conversation_id TEXT, " ++
        "workspace_uris TEXT, title TEXT GENERATED ALWAYS AS ('x'))";
    try std.testing.expectError(
        error.SqliteSchemaUnsupported,
        parseSummaryColumns(decoded_generated),
    );
}

const production_summary_ddl =
    "CREATE TABLE `conversation_summaries` (`conversation_id` text," ++
    "`title` text NOT NULL DEFAULT \"\"," ++
    "`preview` text NOT NULL DEFAULT \"\"," ++
    "`step_count` integer NOT NULL DEFAULT 0," ++
    "`last_modified_time` datetime NOT NULL," ++
    "`workspace_uris` text NOT NULL," ++
    "`status` text NOT NULL DEFAULT \"\"," ++
    "`source` text NOT NULL DEFAULT \"\"," ++
    "`project_id` text NOT NULL DEFAULT \"\"," ++
    "`agent_name` text NOT NULL DEFAULT \"\"," ++
    "`parent_conversation_id` text NOT NULL DEFAULT \"\"," ++
    "`nesting_depth` integer NOT NULL DEFAULT 0," ++
    "`battle_id` text NOT NULL DEFAULT \"\"," ++
    "`winning_conversation_id` text NOT NULL DEFAULT \"\"," ++
    "`not_fully_idle` numeric NOT NULL DEFAULT false," ++
    "`killed` numeric NOT NULL DEFAULT false," ++
    "`last_user_input_time` datetime NOT NULL," ++
    "`last_user_input_step_index` integer NOT NULL DEFAULT -1," ++
    "`app_data_dir` text NOT NULL DEFAULT \"\"," ++
    "`raw_summary` blob," ++
    "`group_id` text NOT NULL DEFAULT \"\"," ++
    "PRIMARY KEY (`conversation_id`))";

test "the production Antigravity schema parses and loads full and pre-ALTER rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cols = try parseSummaryColumns(production_summary_ddl);
    try std.testing.expectEqual(0, cols.conversation_id);
    try std.testing.expectEqual(1, cols.title.?);
    try std.testing.expectEqual(2, cols.preview.?);
    try std.testing.expectEqual(5, cols.workspace_uris);
    const blank = FieldVal{ .text = "" };
    var fields: [21]FieldVal = @splat(blank);
    fields[1] = .{ .text = "Title" };
    fields[2] = .{ .text = "Preview" };
    fields[3] = .{ .int = 7 };
    fields[4] = .{ .text = "2026-12-01 10:00:00+00:00" };
    fields[5] = .{ .text = "[\"file:///repo\"]" };
    for ([_]usize{ 11, 14, 15 }) |zeroed| fields[zeroed] = .{ .int = 0 };
    fields[16] = fields[4];
    fields[17] = .{ .int = -1 };
    fields[19] = .null_val;
    const ids = [_][]const u8{
        boundary_row_id,
        "22222222-2222-4222-8222-222222222222",
        "33333333-3333-4333-8333-333333333333",
    };
    const widths = [_]usize{ fields.len, 6, 1 };
    var rows: [ids.len][]const u8 = undefined;
    var built: usize = 0;
    defer for (rows[0..built]) |row| allocator.free(row);
    for (ids, widths) |id, width| {
        fields[0] = .{ .text = id };
        rows[built] = try buildRecord(allocator, fields[0..width]);
        built += 1;
    }
    const size = 4096;
    var bytes: [size * 2]u8 = @splat(0);
    try writeSchemaPage(allocator, bytes[0..size], 2, production_summary_ddl);
    try writeLeafPage(allocator, bytes[size..], 0, &rows);
    try tmp.dir.writeFile(io, .{ .sub_path = "conversation_summaries.db", .data = &bytes });
    var db = try discovery.SummaryDb.load(io, tmp.dir, allocator, ".", null);
    defer db.deinit(allocator);
    try std.testing.expectEqual(discovery.SummaryDbState.parsed, db.state);
    try std.testing.expectEqual(ids.len, db.entries.count());
    for (ids[0..2]) |id| {
        const entry = db.entries.get(id).?;
        try std.testing.expectEqualStrings("Title", entry.title.?);
        try std.testing.expectEqualStrings("Preview", entry.preview.?);
        try std.testing.expectEqual(1, entry.workspace_paths.len);
        try std.testing.expectEqualStrings("/repo", entry.workspace_paths[0]);
    }
    const bare = db.entries.get(ids[2]).?;
    try std.testing.expect(bare.title == null and bare.preview == null);
    try std.testing.expectEqual(0, bare.workspace_paths.len);
}

test "SummaryDb loads short rows only under NULL or empty defaults on decoded columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const row = try buildRecord(allocator, &.{.{ .text = boundary_row_id }});
    defer allocator.free(row);
    const size = page_size_bytes_min;
    var bytes: [size * 2]u8 = @splat(0);
    try writeLeafPage(allocator, bytes[size..], 0, &.{row});
    const head = "CREATE TABLE conversation_summaries (" ++
        "conversation_id TEXT, extra INT DEFAULT 7, workspace_uris TEXT";
    inline for (.{
        "NULL",
        "''",
        "\"\"",
        "'[\"file:///repo\"]'",
        "'x'",
        "\"x\"",
        "''''",
        "\"\"\"\"",
        "0",
        "(1)",
        "CURRENT_TIMESTAMP",
    }, 0..) |value, i| {
        const clause = " DEFAULT " ++ value;
        const sql = head ++ clause ++ ", title TEXT" ++ clause ++ ", preview TEXT" ++ clause;
        try writeSchemaPage(allocator, bytes[0..size], 2, sql ++ ")");
        try tmp.dir.writeFile(io, .{ .sub_path = "conversation_summaries.db", .data = &bytes });
        var db = try discovery.SummaryDb.load(io, tmp.dir, allocator, ".", null);
        defer db.deinit(allocator);
        const supported = i < 3;
        const expected: discovery.SummaryDbState = if (supported) .parsed else .schema_unsupported;
        try std.testing.expectEqual(expected, db.state);
        try std.testing.expectEqual(supported, db.entries.contains(boundary_row_id));
        if (db.entries.get(boundary_row_id)) |entry| {
            try std.testing.expectEqual(0, entry.workspace_paths.len);
            try std.testing.expect(entry.title == null and entry.preview == null);
        }
    }
}

test "parseSummaryColumns distinguishes WITHOUT ROWID table options from comments" {
    const sql = "CREATE TABLE conversation_summaries (" ++
        "conversation_id TEXT PRIMARY KEY, workspace_uris TEXT CHECK ('WITHOUT ROWID' != ''))";
    const unsupported = [_][]const u8{
        sql ++ " WITHOUT ROWID",
        sql ++ "\nWiThOuT/* option */-- gap\nrOwId, STRICT",
        sql ++ " STRICT /* option */, WITHOUT\tROWID",
    };
    for (unsupported) |ddl| {
        try std.testing.expectError(error.SqliteSchemaUnsupported, parseSummaryColumns(ddl));
    }
    _ = try parseSummaryColumns(sql ++ " /* WITHOUT ROWID */ STRICT -- WITHOUT ROWID");
}

test "SummaryDb classifies a WITHOUT ROWID index tree as an unsupported schema" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sql = "CREATE TABLE conversation_summaries (" ++
        "conversation_id TEXT PRIMARY KEY, workspace_uris TEXT) WITHOUT ROWID";
    const size = page_size_bytes_min;
    var bytes: [size * 2]u8 = @splat(0);
    try writeSchemaPage(allocator, bytes[0..size], 2, sql);
    bytes[size] = 0x0a;
    std.mem.writeInt(u16, bytes[size + 5 ..][0..2], size, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "conversation_summaries.db", .data = &bytes });
    var db = try discovery.SummaryDb.load(io, tmp.dir, allocator, ".", null);
    defer db.deinit(allocator);
    try std.testing.expectEqual(discovery.SummaryDbState.schema_unsupported, db.state);
}

fn buildWalTestFixture(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    id1: []const u8,
    id2: []const u8,
    id3: []const u8,
    version: u32,
) !void {
    const ps: usize = 4096;
    const sql =
        "CREATE TABLE conversation_summaries " ++
        "(conversation_id text, title text, preview text, workspace_uris text)";
    const schema_rec = try buildRecord(allocator, &.{
        .{ .text = "table" },
        .{ .text = "conversation_summaries" },
        .{ .text = "conversation_summaries" },
        .{ .int = 2 },
        .{ .text = sql },
    });
    defer allocator.free(schema_rec);
    const rec1 = try buildRecord(allocator, &.{
        .{ .text = id1 },
        .{ .text = "Base Title" },
        .{ .text = "Base Preview" },
        .{ .text = "[\"file:///repo/base\"]" },
    });
    defer allocator.free(rec1);
    const rec2 = try buildRecord(allocator, &.{
        .{ .text = id2 },
        .{ .text = "Committed WAL Title" },
        .{ .text = "WAL Preview" },
        .{ .text = "[\"file:///repo/wal\"]" },
    });
    defer allocator.free(rec2);
    const rec3 = try buildRecord(allocator, &.{
        .{ .text = id3 },
        .{ .text = "Uncommitted" },
        .{ .text = "Ignored" },
        .{ .text = "[\"file:///repo/uncommitted\"]" },
    });
    defer allocator.free(rec3);

    var db_bytes: [ps * 2]u8 = @splat(0);
    initTestDbHeader(db_bytes[0..ps], ps, 2);
    try writeLeafPage(allocator, db_bytes[0..ps], 100, &.{schema_rec});
    try writeLeafPage(allocator, db_bytes[ps .. ps * 2], 0, &.{rec1});
    try dir.writeFile(io, .{ .sub_path = "test.db", .data = &db_bytes });

    var wal_page2: [ps]u8 = @splat(0);
    try writeLeafPage(allocator, &wal_page2, 0, &.{ rec1, rec2 });
    var wal_uncommitted: [ps]u8 = @splat(0);
    try writeLeafPage(allocator, &wal_uncommitted, 0, &.{ rec1, rec2, rec3 });
    std.mem.writeInt(u32, db_bytes[24..28], 2, .big);
    try writeTestWalFile(
        io,
        dir,
        allocator,
        db_bytes[0..ps],
        &wal_page2,
        &wal_uncommitted,
        version,
    );
}

fn writeTestWalFile(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    committed_p1: []const u8,
    committed_p2: []const u8,
    uncommitted_p2: []const u8,
    version: u32,
) !void {
    var wal_bytes: std.ArrayList(u8) = .empty;
    defer wal_bytes.deinit(allocator);
    var s0: u32 = 0;
    var s1: u32 = 0;
    const wh = testWalHeader(committed_p1.len, version, &s0, &s1);
    try wal_bytes.appendSlice(allocator, &wh);
    try appendWalFrame(allocator, &wal_bytes, 1, 0, &s0, &s1, committed_p1);
    try appendWalFrame(allocator, &wal_bytes, 2, 2, &s0, &s1, committed_p2);
    try appendWalFrame(allocator, &wal_bytes, 2, 0, &s0, &s1, uncommitted_p2);
    try dir.writeFile(io, .{ .sub_path = "test.db-wal", .data = wal_bytes.items });
}

test "readConversationSummaries overlays committed WAL frames and ignores uncommitted ones" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "11111111-1111-4111-8111-111111111111";
    const id2 = "22222222-2222-4222-8222-222222222222";
    const id3 = "33333333-3333-4333-8333-333333333333";
    try buildWalTestFixture(io, tmp.dir, allocator, id1, id2, id3, wal_format_version);

    const dbf = try tmp.dir.openFile(io, "test.db", .{});
    defer dbf.close(io);
    const walf = try tmp.dir.openFile(io, "test.db-wal", .{});
    defer walf.close(io);
    var res = try readConversationSummaries(io, allocator, dbf, walf, null);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), res.rows.count());
    try std.testing.expectEqualStrings(
        "[\"file:///repo/base\"]",
        res.rows.get(id1).?.workspace_uris,
    );
    try std.testing.expectEqualStrings(
        "[\"file:///repo/wal\"]",
        res.rows.get(id2).?.workspace_uris,
    );
    try std.testing.expectEqualStrings("Committed WAL Title", res.rows.get(id2).?.title.?);
    try std.testing.expect(res.rows.get(id3) == null);
    const bytes = 3 * 100 + 2 * 32 + 3 * (4096 + 24) + 2 * 4096;
    try std.testing.expectEqual(bytes, res.bytes_read);
    try std.testing.expectError(
        error.SqliteBoundsExceeded,
        readConversationSummaries(io, allocator, dbf, walf, bytes - 1),
    );
    try @import("test_support").checkAllAllocationFailures(
        allocator,
        readWalForAllocationProbe,
        .{ dbf, walf, bytes },
    );
}

test "WAL replay needs a complete commit and intact frames and rejects other versions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = "11111111-1111-4111-8111-111111111111";
    const committed = "22222222-2222-4222-8222-222222222222";
    const pending = "33333333-3333-4333-8333-333333333333";
    const wal_name = "test.db-wal";
    const frame_bytes = 24 + 4096;
    const commit_end = 32 + 2 * frame_bytes;
    const wal_bytes = 32 + 3 * frame_bytes;
    const Case = struct {
        length: usize,
        corrupt: bool = false,
        version: u32 = wal_format_version,
        visible: bool = false,
        supported: bool = true,
    };
    for ([_]Case{
        .{ .length = commit_end - 1 },
        .{ .length = commit_end, .visible = true },
        .{ .length = commit_end + 1, .visible = true },
        .{ .length = commit_end, .corrupt = true },
        .{ .length = commit_end, .version = wal_format_version + 1, .supported = false },
        .{ .length = commit_end, .version = wal_format_version - 1, .supported = false },
    }) |case| {
        try buildWalTestFixture(io, tmp.dir, allocator, base, committed, pending, case.version);
        const db = try tmp.dir.openFile(io, "test.db", .{});
        defer db.close(io);
        const bytes = try tmp.dir.readFileAlloc(io, wal_name, allocator, .limited(wal_bytes + 1));
        defer allocator.free(bytes);
        try std.testing.expectEqual(wal_bytes, bytes.len);
        if (case.corrupt) bytes[commit_end - 1] ^= 1;
        try tmp.dir.writeFile(io, .{ .sub_path = wal_name, .data = bytes[0..case.length] });
        const wal = try tmp.dir.openFile(io, wal_name, .{});
        defer wal.close(io);
        const read = readConversationSummaries(io, allocator, db, wal, null);
        if (!case.supported) {
            try std.testing.expectError(error.UnsupportedSqliteFormat, read);
            continue;
        }
        var result = try read;
        defer result.deinit(allocator);
        try std.testing.expect(result.rows.contains(base));
        try std.testing.expectEqual(case.visible, result.rows.contains(committed));
        try std.testing.expect(!result.rows.contains(pending));
    }
}

fn readWalForAllocationProbe(
    allocator: std.mem.Allocator,
    db: std.Io.File,
    wal: std.Io.File,
    limit: usize,
) !void {
    var res = try readConversationSummaries(std.testing.io, allocator, db, wal, limit);
    defer res.deinit(allocator);
    try std.testing.expectEqual(limit, res.bytes_read);
}

test "readConversationSummaries shares one budget when a WAL appears after opening" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "11111111-1111-4111-8111-111111111111";
    try writeTestSummaryDb(io, tmp.dir, allocator, "test.db", id, "[]", null, null);
    const db = try tmp.dir.openFile(io, "test.db", .{});
    defer db.close(io);
    const bytes = 2 * 100 + 2 * 4096;
    var initial = try readConversationSummaries(io, allocator, db, null, bytes);
    defer initial.deinit(allocator);
    try std.testing.expectEqual(bytes, initial.bytes_read);
    try tmp.dir.writeFile(io, .{ .sub_path = "test.db-wal", .data = "" });
    try std.testing.expectError(
        error.SqliteBoundsExceeded,
        readConversationSummaries(io, allocator, db, null, bytes),
    );
    try std.testing.expectError(
        error.SqliteConcurrentModification,
        readConversationSummaries(io, allocator, db, null, retries_max * bytes),
    );
}

test "readConversationSummaries compares original DB header, mtime and empty WAL size" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = SnapshotPaths{
        .dir = tmp.dir,
        .db = "test.db",
        .wal = "test.db-wal",
        .journal = "test.db-journal",
    };
    const id = "11111111-1111-4111-8111-111111111111";
    try writeTestSummaryDb(io, tmp.dir, allocator, paths.db, id, "[]", null, null);
    try tmp.dir.writeFile(io, .{ .sub_path = paths.wal, .data = "" });
    const db = try tmp.dir.openFile(io, paths.db, .{});
    defer db.close(io);
    const wal = try tmp.dir.openFile(io, paths.wal, .{});
    defer wal.close(io);
    var total: usize = 0;
    var pr = PageReader{
        .io = io,
        .allocator = allocator,
        .db_file = db,
        .wal_file = wal,
        .db_stat = try db.stat(io),
        .wal_stat = try wal.stat(io),
        .total_bytes = &total,
        .byte_limit = 600,
    };
    defer pr.deinit();
    try pr.readHeaders();
    try std.testing.expect(try pr.snapshotUnchanged(paths));
    for ([_]usize{ 24, 92 }) |offset| {
        pr.db_header[offset] ^= 1;
        try std.testing.expect(!try pr.snapshotUnchanged(paths));
        pr.db_header[offset] ^= 1;
    }
    pr.db_stat.mtime.nanoseconds -= 1;
    try std.testing.expect(!try pr.snapshotUnchanged(paths));
    pr.db_stat.mtime.nanoseconds += 1;
    try tmp.dir.writeFile(io, .{ .sub_path = paths.wal, .data = "growing" });
    try std.testing.expect(!try pr.snapshotUnchanged(paths));
    try std.testing.expectEqual(600, total);
}

test "readConversationSummaries traverses interior B-tree pages and overflow chains" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ps: usize = 512;
    const sql = "CREATE TABLE conversation_summaries (conversation_id text, workspace_uris text)";
    const schema_rec = try buildRecord(allocator, &.{
        .{ .text = "table" },
        .{ .text = "conversation_summaries" },
        .{ .text = "conversation_summaries" },
        .{ .int = 2 },
        .{ .text = sql },
    });
    defer allocator.free(schema_rec);
    const id1 = "44444444-4444-4444-8444-444444444444";
    const id2 = "55555555-5555-4555-8555-555555555555";
    const long_ws = "[\"file:///" ++ @as([600]u8, @splat('a')) ++ "\"]";
    const rec1 = try buildRecord(allocator, &.{ .{ .text = id1 }, .{ .text = long_ws } });
    defer allocator.free(rec1);
    const rec2 = try buildRecord(allocator, &.{ .{ .text = id2 }, .{ .text = "[\"file:///b\"]" } });
    defer allocator.free(rec2);

    var db: [ps * 5]u8 = @splat(0);
    initTestDbHeader(db[0..ps], ps, 5);
    try writeLeafPage(allocator, db[0..ps], 100, &.{schema_rec});
    const p2 = db[ps .. ps * 2];
    p2[0] = 0x05;
    std.mem.writeInt(u16, p2[3..5], 1, .big);
    std.mem.writeInt(u32, p2[8..12], 4, .big);
    const icell_off: u16 = ps - 5;
    std.mem.writeInt(u16, p2[12..14], icell_off, .big);
    std.mem.writeInt(u32, p2[icell_off..][0..4], 3, .big);
    p2[icell_off + 4] = 1;
    const p3 = db[ps * 2 .. ps * 3];
    p3[0] = 0x0d;
    std.mem.writeInt(u16, p3[3..5], 1, .big);
    const local_bytes_min = ((ps - 12) * 32) / 255 - 23;
    const k = local_bytes_min + ((rec1.len - local_bytes_min) % (ps - 4));
    const local_len = if (k <= ps - 35) k else local_bytes_min;
    var cell: std.ArrayList(u8) = .empty;
    defer cell.deinit(allocator);
    try encodeVarint(&cell, allocator, rec1.len);
    try encodeVarint(&cell, allocator, 1);
    try cell.appendSlice(allocator, rec1[0..local_len]);
    var ovf_ptr: [4]u8 = undefined;
    std.mem.writeInt(u32, &ovf_ptr, 5, .big);
    try cell.appendSlice(allocator, &ovf_ptr);
    const c_off: usize = ps - cell.items.len;
    @memcpy(p3[c_off .. c_off + cell.items.len], cell.items);
    std.mem.writeInt(u16, p3[8..10], @intCast(c_off), .big);
    try writeLeafPage(allocator, db[ps * 3 .. ps * 4], 0, &.{rec2});
    const p5 = db[ps * 4 .. ps * 5];
    @memcpy(p5[4 .. 4 + (rec1.len - local_len)], rec1[local_len..]);

    try tmp.dir.writeFile(io, .{ .sub_path = "ovf.db", .data = &db });
    const dbf = try tmp.dir.openFile(io, "ovf.db", .{});
    defer dbf.close(io);
    var res = try readConversationSummaries(io, allocator, dbf, null, null);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), res.rows.count());
    try std.testing.expectEqualStrings(long_ws, res.rows.get(id1).?.workspace_uris);
    try std.testing.expectEqualStrings("[\"file:///b\"]", res.rows.get(id2).?.workspace_uris);
}

test "readConversationSummaries rejects corrupt header and page cycles without panic" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.db", .data = "not a sqlite database" });
    const badf = try tmp.dir.openFile(io, "bad.db", .{});
    defer badf.close(io);
    try std.testing.expectError(
        error.InvalidSqliteHeader,
        readConversationSummaries(io, allocator, badf, null, null),
    );

    var cyc: [4096]u8 = @splat(0);
    initTestDbHeader(&cyc, 4096, 1);
    cyc[100] = 0x05;
    std.mem.writeInt(u16, cyc[103..105], 0, .big);
    std.mem.writeInt(u32, cyc[108..112], 1, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "cyc.db", .data = &cyc });
    const cycf = try tmp.dir.openFile(io, "cyc.db", .{});
    defer cycf.close(io);
    try std.testing.expectError(
        error.InvalidSqliteData,
        readConversationSummaries(io, allocator, cycf, null, null),
    );
}

test "parseSummaryColumns rejects generated columns and ignores nested or quoted keywords" {
    const generated = [_][]const u8{
        "CREATE TABLE t (conversation_id TEXT, v TEXT AS ('x') VIRTUAL, workspace_uris TEXT, " ++
            "title TEXT, preview TEXT)",
        "CREATE TABLE t (conversation_id TEXT, workspace_uris TEXT, " ++
            "v TEXT GENERATED ALWAYS AS (title) STORED)",
        "CREATE TABLE t (conversation_id TEXT, workspace_uris TEXT, v as (1))",
    };
    for (generated) |sql| {
        try std.testing.expectError(error.SqliteSchemaUnsupported, parseSummaryColumns(sql));
    }
    const plain =
        "CREATE TABLE t (conversation_id TEXT, note TEXT CHECK (CAST(1 AS TEXT)), " ++
        "\"as\" TEXT, kind \"generated\" /* AS */, workspace_uris TEXT -- GENERATED\n)";
    const cols = try parseSummaryColumns(plain);
    try std.testing.expectEqual(0, cols.conversation_id);
    try std.testing.expectEqual(4, cols.workspace_uris);
}

test "interior cell offsets at the end of a 65536-byte page neither wrap nor overrun" {
    const allocator = std.testing.allocator;
    const page = try allocator.alloc(u8, page_size_bytes_max);
    defer allocator.free(page);
    @memset(page, 0);
    page[0] = 0x05;
    std.mem.writeInt(u16, page[3..5], 1, .big);
    std.mem.writeInt(u32, page[8..12], 3, .big);
    std.mem.writeInt(u32, page[page_size_bytes_max - 4 ..][0..4], 2, .big);
    var stack: std.ArrayList(StackItem) = .empty;
    defer stack.deinit(allocator);
    std.mem.writeInt(u16, page[12..14], page_size_bytes_max - 4, .big);
    try pushInteriorChildren(allocator, page, page_size_bytes_max, 0, 0, &stack);
    try std.testing.expectEqual(2, stack.items.len);
    try std.testing.expectEqual(3, stack.items[0].page_no);
    try std.testing.expectEqual(2, stack.items[1].page_no);
    std.mem.writeInt(u16, page[12..14], page_size_bytes_max - 3, .big);
    try std.testing.expectError(
        error.InvalidSqliteData,
        pushInteriorChildren(allocator, page, page_size_bytes_max, 0, 0, &stack),
    );
}

const boundary_row_id = "11111111-1111-4111-8111-111111111111";
const boundary_record_header_len: usize = 6;

fn writeBoundarySchemaPage(allocator: std.mem.Allocator, page: []u8, page_count: usize) !void {
    const sql =
        "CREATE TABLE conversation_summaries (" ++
        "conversation_id TEXT PRIMARY KEY, workspace_uris TEXT NOT NULL, " ++
        "title TEXT, preview TEXT)";
    try writeSchemaPage(allocator, page, page_count, sql);
}

fn writeSchemaPage(
    allocator: std.mem.Allocator,
    page: []u8,
    page_count: usize,
    sql: []const u8,
) !void {
    initTestDbHeader(page, @intCast(page.len), @intCast(page_count));
    const schema = try buildRecord(allocator, &.{
        .{ .text = "table" },
        .{ .text = "conversation_summaries" },
        .{ .text = "conversation_summaries" },
        .{ .int = 2 },
        .{ .text = sql },
    });
    defer allocator.free(schema);
    try writeLeafPage(allocator, page, 100, &.{schema});
}

fn buildDepthChainDbAlloc(allocator: std.mem.Allocator, interior_levels: usize) ![]u8 {
    const ps: usize = page_size_bytes_min;
    const page_count = interior_levels + 2;
    const db = try allocator.alloc(u8, ps * page_count);
    errdefer allocator.free(db);
    @memset(db, 0);
    try writeBoundarySchemaPage(allocator, db[0..ps], page_count);
    for (0..interior_levels) |level| {
        const page = db[ps * (level + 1) ..][0..ps];
        page[0] = 0x05;
        std.mem.writeInt(u32, page[8..12], @intCast(level + 3), .big);
    }
    const row = try buildRecord(allocator, &.{ .{ .text = boundary_row_id }, .{ .text = "[]" } });
    defer allocator.free(row);
    try writeLeafPage(allocator, db[ps * (page_count - 1) ..][0..ps], 0, &.{row});
    return db;
}

fn buildOverflowChainDbAlloc(allocator: std.mem.Allocator, overflow_pages: usize) ![]u8 {
    const ps: usize = page_size_bytes_min;
    const local_len = ((ps - 12) * 32) / 255 - 23;
    const payload_len = local_len + overflow_pages * (ps - 4);
    const fixed_len = boundary_record_header_len + boundary_row_id.len + "[]".len;
    const filler = try allocator.alloc(u8, payload_len - fixed_len);
    defer allocator.free(filler);
    @memset(filler, 'f');
    const row = try buildRecord(allocator, &.{
        .{ .text = boundary_row_id },
        .{ .text = "[]" },
        .{ .text = filler },
    });
    defer allocator.free(row);
    try std.testing.expectEqual(payload_len, row.len);
    return buildSingleRowDbAlloc(allocator, ps, row);
}

fn buildSingleRowDbAlloc(allocator: std.mem.Allocator, ps: usize, row: []const u8) ![]u8 {
    const local_bytes_min = ((ps - 12) * 32) / 255 - 23;
    var local_len = row.len;
    if (row.len > ps - 35) {
        const k = local_bytes_min + ((row.len - local_bytes_min) % (ps - 4));
        local_len = if (k <= ps - 35) k else local_bytes_min;
    }
    const overflow_pages = std.math.divCeil(usize, row.len - local_len, ps - 4) catch
        return error.SqliteBoundsExceeded;
    const db = try allocator.alloc(u8, ps * (overflow_pages + 2));
    errdefer allocator.free(db);
    @memset(db, 0);
    try writeBoundarySchemaPage(allocator, db[0..ps], overflow_pages + 2);
    if (overflow_pages == 0) {
        try writeLeafPage(allocator, db[ps..][0..ps], 0, &.{row});
        return db;
    }
    try writeOverflowLeafCell(allocator, db[ps..][0..ps], row, local_len);
    for (0..overflow_pages) |index| {
        const page = db[ps * (index + 2) ..][0..ps];
        const next: u32 = if (index + 1 == overflow_pages) 0 else @intCast(index + 4);
        std.mem.writeInt(u32, page[0..4], next, .big);
        const start = local_len + index * (ps - 4);
        const len = @min(ps - 4, row.len - start);
        @memcpy(page[4..][0..len], row[start..][0..len]);
    }
    return db;
}

fn writeOverflowLeafCell(
    allocator: std.mem.Allocator,
    page: []u8,
    record: []const u8,
    local_len: usize,
) !void {
    var cell: std.ArrayList(u8) = .empty;
    defer cell.deinit(allocator);
    try encodeVarint(&cell, allocator, record.len);
    try encodeVarint(&cell, allocator, 1);
    try cell.appendSlice(allocator, record[0..local_len]);
    var first_overflow_page: [4]u8 = undefined;
    std.mem.writeInt(u32, &first_overflow_page, 3, .big);
    try cell.appendSlice(allocator, &first_overflow_page);
    const cell_off = page.len - cell.items.len;
    @memcpy(page[cell_off..], cell.items);
    page[0] = 0x0d;
    std.mem.writeInt(u16, page[3..5], 1, .big);
    std.mem.writeInt(u16, page[8..10], @intCast(cell_off), .big);
}

fn expectBoundedRead(dir: std.Io.Dir, db: []const u8, within_bounds: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "boundary.db", .data = db });
    const file = try dir.openFile(io, "boundary.db", .{});
    defer file.close(io);
    const read = readConversationSummaries(io, allocator, file, null, null);
    if (!within_bounds) return std.testing.expectError(error.SqliteBoundsExceeded, read);
    var result = try read;
    defer result.deinit(allocator);
    try std.testing.expectEqual(1, result.rows.count());
}

test "B-tree traversal accepts btree_depth_max interior levels and rejects one more" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit: usize = btree_depth_max;
    for ([_]usize{ limit - 1, limit, limit + 1 }) |interior_levels| {
        const db = try buildDepthChainDbAlloc(allocator, interior_levels);
        defer allocator.free(db);
        try expectBoundedRead(tmp.dir, db, interior_levels <= limit);
    }
}

test "summary text fields retain exactly the bounded prefix and flag oversized workspaces" {
    const allocator = std.testing.allocator;
    const limit = text_field_bytes_max;
    const bytes = try allocator.alloc(u8, limit + 1);
    defer allocator.free(bytes);
    @memset(bytes, 'x');
    const layout = ColumnLayout{
        .conversation_id = 0,
        .workspace_uris = 1,
        .title = 2,
        .preview = 3,
    };
    for ([_]usize{ limit - 1, limit, limit + 1 }) |size| {
        const field = FieldVal{ .text = bytes[0..size] };
        const row = try buildRecord(allocator, &.{
            .{ .text = boundary_row_id }, field, field, field,
        });
        defer allocator.free(row);
        var result = SummaryReadResult{ .db_mtime_ns = 0, .wal_mtime_ns = null };
        defer result.deinit(allocator);
        try decodeSummaryRow(allocator, row, layout, &result.rows);
        const summary = result.rows.get(boundary_row_id).?;
        try std.testing.expectEqual(size > limit, summary.workspaces_incomplete);
        try std.testing.expectEqualStrings(bytes[0..@min(size, limit)], summary.workspace_uris);
        if (size > limit) {
            try std.testing.expect(summary.title == null and summary.preview == null);
        } else {
            try std.testing.expectEqualStrings(bytes[0..size], summary.title.?);
            try std.testing.expectEqualStrings(bytes[0..size], summary.preview.?);
        }
    }
}

test "summary records accept record_bytes_max bytes and reject one more" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit = record_bytes_max;
    const fixed = boundary_record_header_len + boundary_row_id.len + "[]".len;
    const filler = try allocator.alloc(u8, limit + 1 - fixed);
    defer allocator.free(filler);
    @memset(filler, 'x');
    for ([_]usize{ limit - 1, limit, limit + 1 }) |size| {
        const row = try buildRecord(allocator, &.{
            .{ .text = boundary_row_id },
            .{ .text = "[]" },
            .{ .text = filler[0 .. size - fixed] },
        });
        defer allocator.free(row);
        try std.testing.expectEqual(size, row.len);
        const db = try buildSingleRowDbAlloc(allocator, 4096, row);
        defer allocator.free(db);
        try expectBoundedRead(tmp.dir, db, size <= limit);
    }
}

test "summary leaf accepts rows_max rows and rejects one more" {
    try checkSummaryRowCount(rows_max - 1);
    try checkSummaryRowCount(rows_max);
    try std.testing.expectError(error.SqliteBoundsExceeded, checkSummaryRowCount(rows_max + 1));
}

test "overflow chains accept overflow_pages_max pages and reject one more" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit = overflow_pages_max;
    for ([_]usize{ limit - 1, limit, limit + 1 }) |overflow_pages| {
        const db = try buildOverflowChainDbAlloc(allocator, overflow_pages);
        defer allocator.free(db);
        try expectBoundedRead(tmp.dir, db, overflow_pages <= limit);
    }
}

test "page reads accept pages_visited_max visits and reject one more" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSummaryDb(io, tmp.dir, allocator, "test.db", boundary_row_id, "[]", null, null);
    const db = try tmp.dir.openFile(io, "test.db", .{});
    defer db.close(io);
    var total: usize = 0;
    var pr = PageReader{
        .io = io,
        .allocator = allocator,
        .db_file = db,
        .wal_file = null,
        .db_stat = try db.stat(io),
        .wal_stat = null,
        .total_bytes = &total,
        .byte_limit = null,
    };
    defer pr.deinit();
    try pr.readHeaders();
    var page: [4096]u8 = undefined;
    pr.pages_visited = pages_visited_max - 2;
    try pr.readPage(2, &page);
    try std.testing.expectEqual(pages_visited_max - 1, pr.pages_visited);
    try pr.readPage(2, &page);
    try std.testing.expectEqual(pages_visited_max, pr.pages_visited);
    try std.testing.expectError(error.SqliteBoundsExceeded, pr.readPage(2, &page));
    try std.testing.expectEqual(pages_visited_max, pr.pages_visited);
}

fn buildCommitFramesAlloc(allocator: std.mem.Allocator, page: []const u8, frames: usize) ![]u8 {
    var wal: std.ArrayList(u8) = .empty;
    errdefer wal.deinit(allocator);
    try wal.ensureTotalCapacity(allocator, 32 + frames * (24 + page.len));
    var s0: u32 = 0;
    var s1: u32 = 0;
    const header = testWalHeader(page.len, wal_format_version, &s0, &s1);
    wal.appendSliceAssumeCapacity(&header);
    for (0..frames) |_| try appendWalFrame(allocator, &wal, 2, 2, &s0, &s1, page);
    return wal.toOwnedSlice(allocator);
}

test "SummaryDb.load charges retries up to exactly 16 MiB including the final WAL read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit = discovery.summary_db.summary_db_bytes_max;
    try std.testing.expectEqual(16 * 1024 * 1024, limit);
    const row = try buildRecord(allocator, &.{ .{ .text = boundary_row_id }, .{ .text = "[]" } });
    defer allocator.free(row);
    const page_size: u32 = 2048;
    const db = try buildSingleRowDbAlloc(allocator, page_size, row);
    defer allocator.free(db);
    const header_bytes: u32 = 2 * (100 + 32);
    const frames = (limit - 2 * page_size - header_bytes) / (page_size + 24);
    const wal = try buildCommitFramesAlloc(allocator, db[page_size..], frames);
    defer allocator.free(wal);
    const name = "conversation_summaries.db";
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = db });
    try tmp.dir.writeFile(io, .{ .sub_path = name ++ "-wal", .data = wal });
    const snapshot_bytes = db.len + wal.len + 2 * 100 + 32;
    try std.testing.expectEqual(limit - 16, snapshot_bytes);
    const ShortHeader = struct {
        var remaining: ?usize = null;

        fn read(
            ud: ?*anyopaque,
            file: std.Io.File,
            buffers: []const []u8,
            offset: u64,
        ) std.Io.File.ReadPositionalError!usize {
            const read_file = std.testing.io.vtable.fileReadPositional;
            const left = remaining orelse return read_file(ud, file, buffers, offset);
            if (left == 0) {
                remaining = null;
                return 0;
            }
            const count = try read_file(ud, file, &.{buffers[0][0..left]}, offset);
            remaining = left - count;
            return count;
        }
    };
    var vtable = io.vtable.*;
    vtable.fileReadPositional = ShortHeader.read;
    const race = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    for ([_]u32{ limit - 1, limit, limit + 1 }) |total| {
        ShortHeader.remaining = total - snapshot_bytes;
        var result = try discovery.SummaryDb.load(race, tmp.dir, allocator, ".", null);
        defer result.deinit(allocator);
        if (total <= limit) {
            try std.testing.expectEqual(.parsed, result.state);
            try std.testing.expectEqual(total, result.bytes_read);
            try std.testing.expect(result.entries.contains(boundary_row_id));
        } else {
            try std.testing.expectEqual(.unreadable, result.state);
            try std.testing.expectEqual(total - 32, result.bytes_read);
            try std.testing.expectEqual(0, result.entries.count());
        }
    }
    const db_file = try tmp.dir.openFile(io, name, .{});
    defer db_file.close(io);
    const wal_file = try tmp.dir.openFile(io, name ++ "-wal", .{});
    defer wal_file.close(io);
    ShortHeader.remaining = limit + 1 - snapshot_bytes;
    try std.testing.expectError(
        error.SqliteBoundsExceeded,
        readConversationSummaries(race, allocator, db_file, wal_file, limit),
    );
}

test "WAL replay accepts wal_frames_max valid frames and rejects one more" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ps: usize = page_size_bytes_min;
    const db_bytes = try buildDepthChainDbAlloc(allocator, 0);
    defer allocator.free(db_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "frames.db", .data = db_bytes });
    const wal_bytes = try buildCommitFramesAlloc(allocator, db_bytes[ps..], wal_frames_max + 1);
    defer allocator.free(wal_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "frames.db-wal", .data = wal_bytes });
    const db = try tmp.dir.openFile(io, "frames.db", .{});
    defer db.close(io);
    const wal = try tmp.dir.openFile(io, "frames.db-wal", .{});
    defer wal.close(io);
    for ([_]usize{ wal_frames_max - 1, wal_frames_max, wal_frames_max + 1 }) |frames| {
        var total: usize = 0;
        var pr = PageReader{
            .io = io,
            .allocator = allocator,
            .db_file = db,
            .wal_file = wal,
            .db_stat = try db.stat(io),
            .wal_stat = try wal.stat(io),
            .total_bytes = &total,
            .byte_limit = null,
        };
        defer pr.deinit();
        pr.header = try parseDbHeader(db_bytes[0..100], db_bytes.len);
        const replay = loadWalState(&pr, wal, 32 + @as(u64, frames) * (24 + ps));
        if (frames > wal_frames_max) {
            try std.testing.expectError(error.SqliteBoundsExceeded, replay);
            continue;
        }
        try replay;
        try std.testing.expectEqual(frames, pr.wal.committed_frames);
        try std.testing.expectEqual(2, pr.wal.effective_page_count.?);
    }
}

test "rollback-mode databases with a hot journal are treated as concurrently modified" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const journal = "test.db-journal";
    const db_bytes = try buildTestSummaryDbAlloc(allocator, boundary_row_id, "[]", null, null);
    defer allocator.free(db_bytes);
    db_bytes[18] = rollback_file_format;
    db_bytes[19] = rollback_file_format;
    try tmp.dir.writeFile(io, .{ .sub_path = "test.db", .data = db_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "" });
    const db = try tmp.dir.openFile(io, "test.db", .{});
    defer db.close(io);
    var settled = try readConversationSummaries(io, allocator, db, null, null);
    settled.deinit(allocator);
    try tmp.dir.writeFile(io, .{ .sub_path = journal, .data = "hot" });
    try std.testing.expectError(
        error.SqliteConcurrentModification,
        readConversationSummaries(io, allocator, db, null, null),
    );
    db_bytes[18] = wal_file_format;
    db_bytes[19] = wal_file_format;
    try tmp.dir.writeFile(io, .{ .sub_path = "test.db", .data = db_bytes });
    var wal_mode = try readConversationSummaries(io, allocator, db, null, null);
    wal_mode.deinit(allocator);
}

test "PERSIST journals require an empty file or the entire zeroed 28-byte header" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_bytes = try buildTestSummaryDbAlloc(allocator, boundary_row_id, "[]", null, null);
    defer allocator.free(db_bytes);
    db_bytes[18] = rollback_file_format;
    db_bytes[19] = rollback_file_format;
    try tmp.dir.writeFile(io, .{ .sub_path = "test.db", .data = db_bytes });
    const db = try tmp.dir.openFile(io, "test.db", .{});
    defer db.close(io);
    var journal: [29]u8 = @splat(0);
    journal[28] = 1;
    const path = "test.db-journal";
    for ([_]usize{ 27, 28, 29 }) |size| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = journal[0..size] });
        const read = readConversationSummaries(io, allocator, db, null, null);
        if (size < 28) {
            try std.testing.expectError(error.SqliteConcurrentModification, read);
            continue;
        }
        var settled = try read;
        defer settled.deinit(allocator);
        try std.testing.expectEqual(1, settled.rows.count());
        try std.testing.expectEqual(db_bytes.len + 200 + 56, settled.bytes_read);
    }
    journal[27] = 1;
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = &journal });
    try std.testing.expectError(
        error.SqliteConcurrentModification,
        readConversationSummaries(io, allocator, db, null, null),
    );
}

test "rollback journal checks reject symlinks and read failures and propagate cancellation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header: [28]u8 = @splat(0);
    try tmp.dir.writeFile(io, .{ .sub_path = "journal", .data = &header });
    try tmp.dir.symLink(io, "journal", "alias", .{});
    var paths = SnapshotPaths{ .dir = tmp.dir, .db = "db", .wal = "wal", .journal = "alias" };
    const Probe = struct {
        var failure: std.Io.File.ReadPositionalError = error.InputOutput;
        fn read(
            _: ?*anyopaque,
            _: std.Io.File,
            _: []const []u8,
            _: u64,
        ) std.Io.File.ReadPositionalError!usize {
            return failure;
        }
    };
    var total: usize = 0;
    var vtable = io.vtable.*;
    const pr = PageReader{
        .io = .{ .userdata = io.userdata, .vtable = &vtable },
        .allocator = std.testing.allocator,
        .db_file = undefined,
        .db_stat = undefined,
        .wal_file = null,
        .wal_stat = null,
        .total_bytes = &total,
        .byte_limit = header.len,
    };
    try std.testing.expect(try paths.journalIsHot(&pr));
    paths.journal = "journal";
    vtable.fileReadPositional = Probe.read;
    Probe.failure = error.InputOutput;
    try std.testing.expect(try paths.journalIsHot(&pr));
    Probe.failure = error.Canceled;
    try std.testing.expectError(error.Canceled, paths.journalIsHot(&pr));
    try std.testing.expectEqual(0, total);
}

test "a journal that turns hot during a rollback-mode read invalidates the snapshot" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = SnapshotPaths{
        .dir = tmp.dir,
        .db = "test.db",
        .wal = "test.db-wal",
        .journal = "test.db-journal",
    };
    const db_bytes = try buildTestSummaryDbAlloc(allocator, boundary_row_id, "[]", null, null);
    defer allocator.free(db_bytes);
    db_bytes[18] = rollback_file_format;
    db_bytes[19] = rollback_file_format;
    try tmp.dir.writeFile(io, .{ .sub_path = paths.db, .data = db_bytes });
    const db = try tmp.dir.openFile(io, paths.db, .{});
    defer db.close(io);
    var total: usize = 0;
    var pr = PageReader{
        .io = io,
        .allocator = allocator,
        .db_file = db,
        .wal_file = null,
        .db_stat = try db.stat(io),
        .wal_stat = null,
        .total_bytes = &total,
        .byte_limit = null,
    };
    defer pr.deinit();
    try pr.readHeaders();
    try std.testing.expect(try pr.snapshotUnchanged(paths));
    try tmp.dir.writeFile(io, .{ .sub_path = paths.journal, .data = "hot" });
    try std.testing.expect(!try pr.snapshotUnchanged(paths));
    try tmp.dir.writeFile(io, .{ .sub_path = paths.journal, .data = "" });
    try std.testing.expect(try pr.snapshotUnchanged(paths));
    try tmp.dir.createDirPath(io, "test.db-journal.d");
    const special = SnapshotPaths{
        .dir = tmp.dir,
        .db = paths.db,
        .wal = paths.wal,
        .journal = "test.db-journal.d",
    };
    try std.testing.expect(!try pr.snapshotUnchanged(special));
}

test "database header trusts a nonzero page count only when the change counters match" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try buildTestSummaryDbAlloc(allocator, boundary_row_id, "[]", null, null);
    defer allocator.free(bytes);
    const header = bytes[0..100];
    std.mem.writeInt(u32, header[28..32], 0, .big);
    try std.testing.expectEqual(2, (try parseDbHeader(header, bytes.len)).page_count);
    std.mem.writeInt(u32, header[28..32], 1, .big);
    try std.testing.expectEqual(1, (try parseDbHeader(header, bytes.len)).page_count);
    std.mem.writeInt(u32, header[24..28], 2, .big);
    try std.testing.expectEqual(2, (try parseDbHeader(header, bytes.len)).page_count);
    try expectBoundedRead(tmp.dir, bytes, true);
}

test "database header checks the minimum page size and usable bytes" {
    var header: [100]u8 = @splat(0);
    initTestDbHeader(&header, 511, 1);
    try std.testing.expectError(error.InvalidSqliteHeader, parseDbHeader(&header, 1024));
    initTestDbHeader(&header, 513, 1);
    try std.testing.expectError(error.InvalidSqliteHeader, parseDbHeader(&header, 1024));
    initTestDbHeader(&header, 512, 1);
    try std.testing.expectEqual(512, (try parseDbHeader(&header, 1024)).page_size);
    header[20] = 31;
    try std.testing.expectEqual(481, (try parseDbHeader(&header, 1024)).usable_size);
    header[20] = 32;
    try std.testing.expectEqual(480, (try parseDbHeader(&header, 1024)).usable_size);
    header[20] = 33;
    try std.testing.expectError(error.InvalidSqliteHeader, parseDbHeader(&header, 1024));
}

test "database header accepts only raw page size 1 for a 65536-byte page" {
    var header: [100]u8 = @splat(0);
    for ([_]u16{ 0, 1, 2, 65535 }) |raw| {
        initTestDbHeader(&header, raw, 1);
        const parsed = parseDbHeader(&header, 65536);
        if (raw == 1) {
            try std.testing.expectEqual(65536, (try parsed).page_size);
        } else {
            try std.testing.expectError(error.InvalidSqliteHeader, parsed);
        }
    }
}

test "database header accepts read versions 1 and 2 and rejects 0 and 3" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try buildTestSummaryDbAlloc(allocator, boundary_row_id, "[]", null, null);
    defer allocator.free(bytes);
    for ([_]u8{ 0, 1, 2, 3 }) |read_version| {
        bytes[19] = read_version;
        const header = parseDbHeader(bytes[0..100], bytes.len);
        try tmp.dir.writeFile(io, .{ .sub_path = "version.db", .data = bytes });
        const db = try tmp.dir.openFile(io, "version.db", .{});
        defer db.close(io);
        const read = readConversationSummaries(io, allocator, db, null, null);
        if (read_version != rollback_file_format and read_version != wal_file_format) {
            try std.testing.expectError(error.UnsupportedSqliteFormat, header);
            try std.testing.expectError(error.UnsupportedSqliteFormat, read);
            continue;
        }
        _ = try header;
        var result = try read;
        defer result.deinit(allocator);
        try std.testing.expectEqual(1, result.rows.count());
    }
}

fn buildTwoLeafDbAlloc(
    allocator: std.mem.Allocator,
    left: []const []const u8,
    right: []const []const u8,
) ![]u8 {
    const ps: usize = page_size_bytes_min;
    const db = try allocator.alloc(u8, ps * 4);
    errdefer allocator.free(db);
    @memset(db, 0);
    try writeBoundarySchemaPage(allocator, db[0..ps], 4);
    const interior = db[ps..][0..ps];
    interior[0] = 0x05;
    std.mem.writeInt(u16, interior[3..5], 1, .big);
    std.mem.writeInt(u32, interior[8..12], 4, .big);
    const cell_off: u16 = @intCast(ps - 5);
    std.mem.writeInt(u16, interior[12..14], cell_off, .big);
    std.mem.writeInt(u32, interior[cell_off..][0..4], 3, .big);
    interior[cell_off + 4] = 1;
    try writeLeafPage(allocator, db[ps * 2 ..][0..ps], 0, left);
    try writeLeafPage(allocator, db[ps * 3 ..][0..ps], 0, right);
    return db;
}

test "summary traversal counts duplicate and non-UUID rows across leaves against rows_max" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty = FieldVal{ .text = "[]" };
    const same = try buildRecord(allocator, &.{ .{ .text = boundary_row_id }, empty });
    defer allocator.free(same);
    const foreign = try buildRecord(allocator, &.{ .{ .text = "not-a-uuid" }, empty });
    defer allocator.free(foreign);
    const bytes = try buildTwoLeafDbAlloc(allocator, &.{ same, foreign }, &.{ foreign, same });
    defer allocator.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "rows.db", .data = bytes });
    const db = try tmp.dir.openFile(io, "rows.db", .{});
    defer db.close(io);
    var settled = try readConversationSummaries(io, allocator, db, null, null);
    defer settled.deinit(allocator);
    try std.testing.expectEqual(1, settled.rows.count());
    const layout = ColumnLayout{ .conversation_id = 0, .workspace_uris = 1 };
    const traversed: usize = 4;
    for ([_]usize{ rows_max - 5, rows_max - 4, rows_max - 3 }) |visited_before| {
        var total: usize = 0;
        var pr = PageReader{
            .io = io,
            .allocator = allocator,
            .db_file = db,
            .wal_file = null,
            .db_stat = try db.stat(io),
            .wal_stat = null,
            .total_bytes = &total,
            .byte_limit = null,
        };
        defer pr.deinit();
        try pr.readHeaders();
        pr.rows_visited = visited_before;
        var result = SummaryReadResult{ .db_mtime_ns = 0, .wal_mtime_ns = null };
        defer result.deinit(allocator);
        const scan = scanSummaryTable(&pr, 2, layout, &result.rows);
        if (visited_before + traversed > rows_max) {
            try std.testing.expectError(error.SqliteBoundsExceeded, scan);
            try std.testing.expectEqual(rows_max + 1, pr.rows_visited);
        } else {
            try scan;
            try std.testing.expectEqual(visited_before + traversed, pr.rows_visited);
        }
        try std.testing.expectEqual(1, result.rows.count());
    }
}
