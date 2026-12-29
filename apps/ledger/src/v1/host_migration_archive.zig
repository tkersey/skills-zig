const std = @import("std");
const catalog = @import("host_catalog.zig");

pub const directory_name = ".migration-archive";
const declaration_name = "migration-archive.json";
const schema = "ledger-migration-archive/v1";
const Declaration = struct { schema: []const u8, store_id: []const u8, store_root: []const u8 };
const Expected = struct { kind: std.Io.File.Kind, size: u64 = 0 };
const Member = struct { path: []const u8, kind: std.Io.File.Kind };
const bytes_max: u64 = 2 * 1024 * 1024 * 1024;
pub const manifest_bytes_max: usize = 2 * 1024 * 1024 * 1024;

pub const Scratch = struct {
    root: std.Io.Dir,

    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        controls: std.Io.Dir,
        root: std.Io.Dir,
        store_id: []const u8,
        store_root: []const u8,
    ) !Scratch {
        return openObserved(allocator, io, controls, root, store_id, store_root, null, null);
    }

    pub fn openObserved(
        allocator: std.mem.Allocator,
        io: std.Io,
        controls: std.Io.Dir,
        root: std.Io.Dir,
        store_id: []const u8,
        store_root: []const u8,
        controls_path: ?[]const u8,
        diagnostic: ?*catalog.Diagnostic,
    ) !Scratch {
        const expected: Declaration = .{
            .schema = schema,
            .store_id = store_id,
            .store_root = store_root,
        };
        if (try catalog.existsAt(io, controls, declaration_name)) {
            try verifyDeclaration(
                allocator,
                io,
                controls,
                expected,
                controls_path,
                diagnostic,
            );
        } else {
            const archive_stat = root.statFile(
                io,
                directory_name,
                .{ .follow_symlinks = false },
            ) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return catalog.failChild(diagnostic, store_root, directory_name, err),
            };
            if (archive_stat) |stat| {
                return catalog.failChild(
                    diagnostic,
                    store_root,
                    directory_name,
                    if (stat.kind == .sym_link)
                        error.SymlinkComponent
                    else
                        error.UndeclaredMigrationArchive,
                );
            }
            catalog.writeJson(allocator, io, controls, declaration_name, expected, 4096) catch |err|
                return catalog.failChild(diagnostic, controls_path, declaration_name, err);
        }
        const declaration = catalog.openChildFile(io, controls, declaration_name, .{}) catch |err|
            return catalog.failChild(diagnostic, controls_path, declaration_name, err);
        defer declaration.close(io);
        const stat = try declaration.stat(io);
        if (stat.kind != .file or stat.nlink != 1) {
            return catalog.failChild(
                diagnostic,
                controls_path,
                declaration_name,
                error.InvalidMigrationArchive,
            );
        }
        try declaration.sync(io);
        try catalog.sync(io, controls);
        return .{ .root = try root.openDir(io, ".", .{ .follow_symlinks = false }) };
    }

    pub fn deinit(self: Scratch, io: std.Io) void {
        self.root.close(io);
    }

    pub fn restart(
        self: Scratch,
        allocator: std.mem.Allocator,
        io: std.Io,
        snapshot: anytype,
    ) !void {
        return self.restartObserved(allocator, io, snapshot, null, null);
    }

    pub fn restartObserved(
        self: Scratch,
        allocator: std.mem.Allocator,
        io: std.Io,
        snapshot: anytype,
        root_path: ?[]const u8,
        diagnostic: ?*catalog.Diagnostic,
    ) !void {
        try self.clearObserved(allocator, io, snapshot, root_path, diagnostic);
        try self.root.createDir(io, directory_name, .fromMode(0o700));
        try catalog.sync(io, self.root);
    }

    pub fn clear(
        self: Scratch,
        allocator: std.mem.Allocator,
        io: std.Io,
        snapshot: anytype,
    ) !void {
        return self.clearObserved(allocator, io, snapshot, null, null);
    }

    pub fn clearObserved(
        self: Scratch,
        allocator: std.mem.Allocator,
        io: std.Io,
        snapshot: anytype,
        root_path: ?[]const u8,
        diagnostic: ?*catalog.Diagnostic,
    ) !void {
        if (!try catalog.existsAt(io, self.root, directory_name)) return;
        const stage = catalog.openChildDirectory(io, self.root, directory_name, false) catch |err|
            return catalog.failChild(diagnostic, root_path, directory_name, err);
        defer stage.close(io);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const owned = arena.allocator();
        const stage_path: ?[]const u8 = if (root_path) |root|
            try std.fs.path.join(owned, &.{ root, directory_name })
        else
            null;
        var iterator = stage.iterate();
        const first = try iterator.next(io);
        if (first == null or
            (std.mem.eql(u8, first.?.name, "manifest.json") and try iterator.next(io) == null))
        {
            if (first != null) try removeSingleManifest(io, stage, stage_path, diagnostic);
            try self.root.deleteDir(io, directory_name);
            try catalog.sync(io, self.root);
            return;
        }
        const expected = try expectedMembers(
            @TypeOf(snapshot.sources),
            owned,
            io,
            stage,
            stage_path,
            diagnostic,
        );
        const members = try inspect(owned, io, stage, &expected, stage_path, diagnostic);
        var remaining = members.len;
        while (remaining > 0) {
            remaining -= 1;
            const member = members[remaining];
            if (std.mem.eql(u8, member.path, "manifest.json")) continue;
            if (member.kind == .directory) {
                try stage.deleteDir(io, member.path);
            } else {
                try stage.deleteFile(io, member.path);
            }
        }
        try catalog.sync(io, stage);
        try stage.deleteFile(io, "manifest.json");
        try self.root.deleteDir(io, directory_name);
        try catalog.sync(io, self.root);
    }
};

fn removeSingleManifest(
    io: std.Io,
    stage: std.Io.Dir,
    stage_path: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const stat = stage.statFile(
        io,
        "manifest.json",
        .{ .follow_symlinks = false },
    ) catch |err| {
        return catalog.failChild(diagnostic, stage_path, "manifest.json", err);
    };
    if (stat.kind == .sym_link) {
        return catalog.failChild(diagnostic, stage_path, "manifest.json", error.SymlinkComponent);
    }
    if (stat.kind != .file or stat.nlink != 1 or stat.size > bytes_max) {
        return catalog.failChild(
            diagnostic,
            stage_path,
            "manifest.json",
            error.UnknownMigrationArchive,
        );
    }
    try catalog.sync(io, stage);
    try stage.deleteFile(io, "manifest.json");
}

fn verifyDeclaration(
    allocator: std.mem.Allocator,
    io: std.Io,
    controls: std.Io.Dir,
    expected: Declaration,
    controls_path: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const bytes = catalog.readBytes(allocator, io, controls, declaration_name, 4096) catch |err|
        return catalog.failChild(diagnostic, controls_path, declaration_name, err);
    defer allocator.free(bytes);
    var parsed = std.json.parseFromSlice(Declaration, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| return catalog.failChild(diagnostic, controls_path, declaration_name, err);
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.schema, expected.schema) or
        !std.mem.eql(u8, parsed.value.store_id, expected.store_id) or
        !std.mem.eql(u8, parsed.value.store_root, expected.store_root))
    {
        return catalog.failChild(
            diagnostic,
            controls_path,
            declaration_name,
            error.InvalidMigrationArchive,
        );
    }
}

fn expectedMembers(
    comptime Sources: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    stage: std.Io.Dir,
    stage_path: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) !std.StringHashMap(Expected) {
    const Manifest = struct { schema: []const u8, sources: Sources };
    const bytes = catalog.readBytes(
        allocator,
        io,
        stage,
        "manifest.json",
        manifest_bytes_max,
    ) catch |err| return catalog.failChild(diagnostic, stage_path, "manifest.json", err);
    const prior = std.json.parseFromSlice(Manifest, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| return catalog.failChild(diagnostic, stage_path, "manifest.json", err);
    if (!std.mem.eql(u8, prior.value.schema, "ledger-legacy-archive/v1") or
        prior.value.sources.map.count() > 128)
        return error.UnknownMigrationArchive;
    var expected: std.StringHashMap(Expected) = .init(allocator);
    try expected.put("manifest.json", .{ .kind = .file, .size = bytes.len });
    var total: u64 = 0;
    var count: usize = 0;
    for (prior.value.sources.map.keys(), prior.value.sources.map.values()) |index, source| {
        if (index.len == 0 or index.len > 3) return error.UnknownMigrationArchive;
        for (index) |byte| if (!std.ascii.isDigit(byte)) return error.UnknownMigrationArchive;
        for (source.entries.map.keys(), source.entries.map.values()) |name, entry| {
            count += 1;
            if (count > 100000) return error.UnknownMigrationArchive;
            if (name.len == 0 or name.len > std.fs.max_path_bytes or std.fs.path.isAbsolute(name))
                return error.UnknownMigrationArchive;
            var components = std.fs.path.componentIterator(name);
            while (components.next()) |component| {
                if (std.mem.eql(u8, component.name, ".") or
                    std.mem.eql(u8, component.name, "..")) return error.UnknownMigrationArchive;
            }
            const kind: std.Io.File.Kind = if (std.mem.eql(u8, entry.kind, "file"))
                .file
            else if (std.mem.eql(u8, entry.kind, "directory"))
                .directory
            else
                continue;
            const size = if (kind == .file) try fileSize(entry) else 0;
            if (size > bytes_max - total) return error.UnknownMigrationArchive;
            total += size;
            const path = try std.fmt.allocPrint(allocator, "worktree-{s}/{s}", .{ index, name });
            try expected.put(path, .{ .kind = kind, .size = size });
            var parent = std.fs.path.dirname(path);
            while (parent) |directory| {
                try expected.put(directory, .{ .kind = .directory });
                parent = std.fs.path.dirname(directory);
            }
        }
    }
    return expected;
}

fn fileSize(entry: anytype) !u64 {
    const size = entry.size orelse return error.UnknownMigrationArchive;
    const digest = entry.sha256 orelse return error.UnknownMigrationArchive;
    if (digest.len != 64) return error.UnknownMigrationArchive;
    for (digest) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f'))
            return error.UnknownMigrationArchive;
    }
    return size;
}

fn inspect(
    allocator: std.mem.Allocator,
    io: std.Io,
    stage: std.Io.Dir,
    expected: *const std.StringHashMap(Expected),
    stage_path: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) ![]const Member {
    var directories: std.ArrayList([]const u8) = .empty;
    try directories.append(allocator, ".");
    var members: std.ArrayList(Member) = .empty;
    var cursor: usize = 0;
    while (cursor < directories.items.len) : (cursor += 1) {
        const prefix = directories.items[cursor];
        const dir = catalog.openChildDirectory(io, stage, prefix, false) catch |err|
            return catalog.failChild(diagnostic, stage_path, prefix, err);
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (members.items.len >= expected.count()) return error.UnknownMigrationArchive;
            const path = if (std.mem.eql(u8, prefix, "."))
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ prefix, entry.name });
            const admitted = expected.get(path) orelse return error.UnknownMigrationArchive;
            const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
            if (stat.kind != admitted.kind or
                (stat.kind == .file and (stat.nlink != 1 or stat.size > admitted.size)))
                return error.UnknownMigrationArchive;
            try members.append(allocator, .{ .path = path, .kind = stat.kind });
            if (stat.kind == .directory) try directories.append(allocator, path);
        }
    }
    return members.toOwnedSlice(allocator);
}

pub const TestFault = struct {
    pub const Kind = enum { manifest, write, before_rename, after_rename, directory_sync };
    var kind: Kind = .write;
    var file: ?std.Io.File = null;
    var writes: usize = 0;
    var published: bool = false;
    pub var reached: bool = false;

    pub fn install(vtable: *std.Io.VTable, selected: Kind) void {
        kind = selected;
        file = null;
        writes = 0;
        published = false;
        reached = false;
        vtable.dirCreateFile = create;
        vtable.operate = operate;
        vtable.dirRenamePreserve = rename;
        vtable.fileSync = sync;
    }

    fn create(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        name: []const u8,
        options: std.Io.Dir.CreateFileOptions,
    ) std.Io.File.OpenError!std.Io.File {
        const result = try std.testing.io.vtable.dirCreateFile(userdata, dir, name, options);
        if (file != null) return result;
        const path = dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator) catch |err| {
            std.debug.panic("archive probe directory: {s}", .{@errorName(err)});
        };
        defer std.testing.allocator.free(path);
        if ((kind == .manifest and std.mem.eql(u8, std.fs.path.basename(path), directory_name)) or
            (kind == .write and std.mem.indexOf(u8, path, "/.migration-archive/") != null))
            file = result;
        return result;
    }

    fn operate(
        userdata: ?*anyopaque,
        operation: std.Io.Operation,
    ) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation == .file_write_streaming and file != null) {
            const write = operation.file_write_streaming;
            if (write.file.handle == file.?.handle) {
                reached = true;
                writes += 1;
                if (writes > 1) return .{ .file_write_streaming = error.NoSpaceLeft };
                return std.testing.io.vtable.operate(userdata, .{ .file_write_streaming = .{
                    .file = write.file,
                    .data = &.{write.data[0][0..@min(2, write.data[0].len)]},
                } });
            }
        }
        return std.testing.io.vtable.operate(userdata, operation);
    }

    fn rename(
        userdata: ?*anyopaque,
        from: std.Io.Dir,
        name: []const u8,
        to: std.Io.Dir,
        leaf: []const u8,
    ) std.Io.Dir.RenamePreserveError!void {
        const selected = std.mem.eql(u8, name, directory_name);
        if (selected and kind == .before_rename) {
            reached = true;
            return error.Canceled;
        }
        try std.testing.io.vtable.dirRenamePreserve(userdata, from, name, to, leaf);
        if (selected) {
            published = true;
            if (kind == .after_rename) {
                reached = true;
                return error.HardwareFailure;
            }
        }
    }

    fn sync(userdata: ?*anyopaque, target: std.Io.File) std.Io.File.SyncError!void {
        if (published and kind == .directory_sync) {
            reached = true;
            return error.InputOutput;
        }
        return std.testing.io.vtable.fileSync(userdata, target);
    }
};

test "archive declaration rejects occupied unowned paths and survives publication errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try tmp.dir.createDir(io, "controls", .fromMode(0o700));
    const controls = try tmp.dir.openDir(io, "controls", .{});
    defer controls.close(io);
    try tmp.dir.createDir(io, directory_name, .fromMode(0o700));
    try std.testing.expectError(error.UndeclaredMigrationArchive, Scratch.open(
        allocator,
        io,
        controls,
        tmp.dir,
        id,
        root,
    ));
    try std.testing.expect(!try catalog.existsAt(io, controls, declaration_name));
    try tmp.dir.deleteDir(io, directory_name);
    var vtable = io.vtable.*;
    vtable.dirRename = struct {
        fn rename(
            userdata: ?*anyopaque,
            from: std.Io.Dir,
            name: []const u8,
            to: std.Io.Dir,
            leaf: []const u8,
        ) std.Io.Dir.RenameError!void {
            try std.testing.io.vtable.dirRename(userdata, from, name, to, leaf);
            if (std.mem.eql(u8, leaf, declaration_name)) return error.HardwareFailure;
        }
    }.rename;
    var injected = io;
    injected.vtable = &vtable;
    try std.testing.expectError(error.HardwareFailure, Scratch.open(
        allocator,
        injected,
        controls,
        tmp.dir,
        id,
        root,
    ));
    try std.testing.expect(!try catalog.existsAt(io, tmp.dir, directory_name));
    const before = try controls.statFile(io, declaration_name, .{});
    const scratch = try Scratch.open(allocator, io, controls, tmp.dir, id, root);
    defer scratch.deinit(io);
    const after = try controls.statFile(io, declaration_name, .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectError(error.InvalidMigrationArchive, Scratch.open(
        allocator,
        io,
        controls,
        tmp.dir,
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        root,
    ));
    const unchanged = try controls.statFile(io, declaration_name, .{});
    try std.testing.expectEqual(before.inode, unchanged.inode);
}

test "archive cleanup retains payload until its persisted file witness is valid" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const legacy = @import("host_legacy.zig");
    const snapshot = .{ .sources = legacy.Sources{} };
    const scratch: Scratch = .{ .root = tmp.dir };
    try tmp.dir.createDirPath(io, directory_name ++ "/worktree-0/.ledger");
    const payload = directory_name ++ "/worktree-0/.ledger/events.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = payload, .data = "part" });
    const valid_digest = "0000000000000000000000000000000000000000000000000000000000000000";
    const entries = [_][]const u8{
        "{\"kind\":\"file\",\"size\":8}",
        "{\"kind\":\"file\",\"sha256\":\"" ++ valid_digest ++ "\"}",
        "{\"kind\":\"file\",\"size\":8,\"sha256\":\"bad\"}",
        "{\"kind\":\"file\",\"size\":8,\"sha256\":\"g" ++ valid_digest[1..] ++ "\"}",
    };
    for (entries) |entry| {
        const manifest = try std.fmt.allocPrint(
            allocator,
            "{{\"schema\":\"ledger-legacy-archive/v1\",\"sources\":{{\"0\":" ++
                "{{\"workspace\":\"/source\",\"entries\":{{\".ledger/events.jsonl\":{s}}}}}}}}}",
            .{entry},
        );
        defer allocator.free(manifest);
        try tmp.dir.writeFile(io, .{
            .sub_path = directory_name ++ "/manifest.json",
            .data = manifest,
        });
        try std.testing.expectError(
            error.UnknownMigrationArchive,
            scratch.clear(allocator, io, &snapshot),
        );
        const retained = try catalog.readBytes(allocator, io, tmp.dir, payload, 8);
        defer allocator.free(retained);
        try std.testing.expectEqualStrings("part", retained);
        try std.testing.expect(try catalog.existsAt(
            io,
            tmp.dir,
            directory_name ++ "/manifest.json",
        ));
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = directory_name ++ "/manifest.json",
        .data = "{\"schema\":\"ledger-legacy-archive/v1\",\"sources\":{\"0\":" ++
            "{\"workspace\":\"/source\",\"entries\":{\".ledger/events.jsonl\":" ++
            "{\"kind\":\"file\",\"size\":8,\"sha256\":\"" ++ valid_digest ++ "\"}}}}}",
    });
    try scratch.clear(allocator, io, &snapshot);
    try std.testing.expect(!try catalog.existsAt(io, tmp.dir, directory_name));
}

test "archive open classifies undeclared symlinked scratch directory as SymlinkComponent" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDir(io, "controls", .default_dir);
    try tmp.dir.createDir(io, "store", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.symLink(io, "../outside", "store/" ++ directory_name, .{ .is_directory = true });
    const controls = try tmp.dir.openDir(io, "controls", .{});
    defer controls.close(io);
    const store = try tmp.dir.openDir(io, "store", .{});
    defer store.close(io);
    const controls_path = try std.fs.path.join(allocator, &.{ root, "controls" });
    defer allocator.free(controls_path);
    const store_path = try std.fs.path.join(allocator, &.{ root, "store" });
    defer allocator.free(store_path);
    const bad = try std.fs.path.join(allocator, &.{ store_path, directory_name });
    defer allocator.free(bad);
    var diagnostic = catalog.Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(error.SymlinkComponent, Scratch.openObserved(
        allocator,
        io,
        controls,
        store,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        store_path,
        controls_path,
        &diagnostic,
    ));
    try std.testing.expectEqualStrings(bad, diagnostic.path.?);
}
