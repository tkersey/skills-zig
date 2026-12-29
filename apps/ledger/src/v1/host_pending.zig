const std = @import("std");
const host = @import("host_context.zig");
const catalog = host.catalog;
const workspace = host.workspace;
const migration_copy = @import("host_migration_copy.zig");
const migration_archive = @import("host_migration_archive.zig");

const max_sources = 128;
const marker_name = ".ledger-root.json";
const candidate_name = ".root-marker.json";
const Marker = struct { schema: []const u8, store_id: []const u8 };
const migration_copy_name = "migration-copy.json";
const migration_copy_schema = "ledger-migration-copy/v1";
const MigrationCopy = struct {
    schema: []const u8,
    store_id: []const u8,
    store_root: []const u8,
    source_sha256: ?[]const u8 = null,
};

pub const Registration = struct {
    schema: []const u8,
    store_id: []const u8,
    store_root: []const u8,
    workspace_root: []const u8,
    git_common_dir: ?[]const u8,
};

pub const Retained = struct {
    registration: Registration,
    // Allocation can survive before the marker is materialized. Neither state
    // establishes owner health, source coverage, or publication in the catalog.
    state: enum { allocated, materialized },
};

pub fn retained(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    registered: *const catalog.Catalog,
) ![]Retained {
    return scanRetained(allocator, io, home, registered, null, null);
}

pub fn retainedObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    registered: *const catalog.Catalog,
    diagnostic: ?*catalog.Diagnostic,
) ![]Retained {
    catalog.clearDiagnostic(diagnostic);
    return scanRetained(allocator, io, home, registered, null, diagnostic);
}

fn isIgnoredHostMetadata(io: std.Io, dir: std.Io.Dir, entry: std.Io.Dir.Entry) !bool {
    if (!std.mem.eql(u8, entry.name, ".DS_Store")) return false;
    const stat = dir.statFile(
        io,
        entry.name,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    if (stat.kind == .sym_link) return error.SymlinkComponent;
    return stat.kind == .file;
}

fn scanRetained(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    registered: *const catalog.Catalog,
    selected_id: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) ![]Retained {
    const path = try std.fs.path.join(allocator, &.{ home, "preparations" });
    const controls = catalog.openDirectoryObserved(io, path, false, diagnostic) catch |err|
        switch (err) {
            error.FileNotFound => {
                if (diagnostic) |value| value.deinit();
                return allocator.alloc(Retained, 0);
            },
            else => return err,
        };
    defer controls.close(io);
    var values: std.ArrayList(Retained) = .empty;
    var entries = controls.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        const ignored = isIgnoredHostMetadata(io, controls, entry) catch |err| {
            const entry_path = try std.fs.path.join(allocator, &.{ path, entry.name });
            return catalog.failPath(diagnostic, entry_path, err);
        };
        if (ignored) continue;
        if (count == max_sources) return catalog.failBound(
            diagnostic,
            path,
            null,
            max_sources,
            error.PendingCustodyDiscoveryBoundExceeded,
        );
        count += 1;
        const child = catalog.openChildDirectory(io, controls, entry.name, false) catch |err| {
            const entry_path = try std.fs.path.join(allocator, &.{ path, entry.name });
            return catalog.failPath(diagnostic, entry_path, err);
        };
        defer child.close(io);
        try appendRetainedEntry(
            allocator,
            io,
            home,
            path,
            registered,
            selected_id,
            child,
            entry.name,
            &values,
            diagnostic,
        );
    }
    std.mem.sort(Retained, values.items, {}, struct {
        fn less(_: void, left: Retained, right: Retained) bool {
            return std.mem.lessThan(u8, left.registration.store_id, right.registration.store_id);
        }
    }.less);
    return values.toOwnedSlice(allocator);
}

fn appendRetainedEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    preps_path: []const u8,
    registered: *const catalog.Catalog,
    selected_id: ?[]const u8,
    child: std.Io.Dir,
    name: []const u8,
    values: *std.ArrayList(Retained),
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const value = try readRetainedRegistration(
        allocator,
        io,
        home,
        preps_path,
        child,
        name,
        diagnostic,
    ) orelse return;
    if (selected_id) |id| if (!std.mem.eql(u8, id, value.store_id)) return;
    if (registered.value.stores.map.contains(value.store_id)) return;
    for (values.items) |previous| {
        if (std.mem.eql(u8, previous.registration.store_id, value.store_id)) {
            const locator = try std.fs.path.join(
                allocator,
                &.{ preps_path, name, "registration.json" },
            );
            return catalog.failPath(diagnostic, locator, error.ConflictingPendingIdentity);
        }
    }
    const marker = try std.fs.path.join(allocator, &.{ value.store_root, marker_name });
    const materialized = try catalog.existsObserved(io, marker, diagnostic);
    if (materialized) {
        const control = try catalog.checkedRootObserved(
            allocator,
            io,
            value.store_root,
            value.store_id,
            diagnostic,
        );
        control.close(io);
    } else try checkSkeletonObserved(io, value.store_root, diagnostic);
    try values.append(allocator, .{
        .registration = value,
        .state = if (materialized) .materialized else .allocated,
    });
}

fn readRetainedRegistration(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    preps_path: []const u8,
    directory: std.Io.Dir,
    name: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !?Registration {
    if (!try catalog.existsAt(io, directory, "registration.json")) return null;
    const locator = try std.fs.path.join(allocator, &.{ preps_path, name, "registration.json" });
    const bytes = catalog.readBytes(allocator, io, directory, "registration.json", 4096) catch |err|
        return catalog.failPath(diagnostic, locator, err);
    const value = std.json.parseFromSliceLeaky(Registration, allocator, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return catalog.failPath(diagnostic, locator, err);
    validRegistration(io, value, home) catch |err|
        return catalog.failPath(diagnostic, locator, err);
    const expected = try controlsPath(allocator, value.workspace_root, value.git_common_dir, home);
    if (!std.mem.eql(u8, name, std.fs.path.basename(expected))) {
        return catalog.failPath(diagnostic, locator, error.ConflictingPendingIdentity);
    }
    return value;
}

pub fn readById(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    id: []const u8,
) !host.Context {
    return readByIdObserved(allocator, io, home, id, null);
}

pub fn readByIdObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    id: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !host.Context {
    catalog.clearDiagnostic(diagnostic);
    try catalog.validStoreId(id);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var registered = try catalog.readObserved(allocator, io, home, diagnostic);
    defer registered.deinit();
    // Publication can complete after the caller's first catalog lookup.
    if (registered.value.stores.map.get(id)) |root| {
        return host.checkedRootObserved(
            allocator,
            io,
            root,
            id,
            null,
            null,
            false,
            true,
            diagnostic,
        );
    }
    const values = try scanRetained(arena.allocator(), io, home, &registered, id, diagnostic);
    for (values) |value| {
        if (!std.mem.eql(u8, value.registration.store_id, id)) continue;
        if (value.state == .allocated) return error.PendingInitializationRequiresPreparation;
        return host.checkedRootObserved(
            allocator,
            io,
            value.registration.store_root,
            id,
            null,
            null,
            false,
            false,
            diagnostic,
        );
    }
    return error.SelectedStoreNotCataloged;
}

test "pending inventory rejects transplanted locators and conflicting root markers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try prepareTarget(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .workspace = root },
        true,
    );
    defer target.deinit();
    const id = target.context.value.store_id;
    const controls_path = try controlsPath(owned, root, null, home);
    const controls = try catalog.openDirectory(io, std.fs.path.dirname(controls_path).?, false);
    defer controls.close(io);
    const basename = std.fs.path.basename(controls_path);
    try controls.renamePreserve(basename, controls, "displaced", io);
    try std.testing.expectError(error.ConflictingPendingIdentity, host.list(allocator, io, home));
    try controls.renamePreserve("displaced", controls, basename, io);
    const custody = try catalog.openDirectory(io, target.context.value.store_root, false);
    defer custody.close(io);
    const original = try catalog.readBytes(owned, io, custody, marker_name, 4096);
    try custody.deleteFile(io, marker_name);
    var allocated = try host.list(allocator, io, home);
    defer allocated.deinit();
    try std.testing.expectEqual(.allocated, allocated.value.pending[0].state);
    try std.testing.expectError(
        error.PendingInitializationRequiresPreparation,
        readById(allocator, io, home, id),
    );
    try std.testing.expect(!try catalog.existsAt(io, custody, marker_name));
    try catalog.writeJson(allocator, io, custody, marker_name, Marker{
        .schema = "ledger-storage-root/v1",
        .store_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    }, 4096);
    try std.testing.expectError(
        error.StorageRootIdentityMismatch,
        readById(allocator, io, home, id),
    );
    try custody.writeFile(io, .{ .sub_path = marker_name, .data = original });
    var verified = try host.list(allocator, io, home);
    defer verified.deinit();
    try std.testing.expectEqual(@as(usize, 1), verified.value.pending.len);
    try std.testing.expectEqualStrings(id, verified.value.pending[0].registration.store_id);
    try std.testing.expect(!verified.value.storage_mutated);
    try testUnrelatedPendingRoot(&environment, tmp.dir, root, home, id);
}

test "pending inventory preserves absent and materialized roots across equivalent homes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try prepareTarget(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .workspace = root },
        true,
    );
    const id = try owned.dupe(u8, target.context.value.store_id);
    const custody = try owned.dupe(u8, target.context.value.store_root);
    target.deinit();
    const controls_path = try controlsPath(owned, root, null, home);
    const controls = try catalog.openDirectory(io, controls_path, false);
    defer controls.close(io);
    const original = try catalog.readBytes(owned, io, controls, "registration.json", 4096);
    const homes = [_][]const u8{
        home,
        try std.fmt.allocPrint(owned, "{s}/", .{home}),
        try std.fmt.allocPrint(owned, "{s}//home//", .{root}),
    };
    for ([_]@FieldType(Retained, "state"){ .materialized, .allocated }) |state| {
        if (state == .allocated) try std.Io.Dir.cwd().deleteTree(io, custody);
        for (homes) |selected_home| {
            var listed = try host.list(allocator, io, selected_home);
            defer listed.deinit();
            try std.testing.expectEqual(@as(usize, 1), listed.value.pending.len);
            const pending = listed.value.pending[0];
            try std.testing.expectEqual(state, pending.state);
            try std.testing.expectEqualStrings(id, pending.registration.store_id);
            try std.testing.expectEqualStrings(custody, pending.registration.store_root);
            try std.testing.expect(!listed.value.storage_mutated);
            try std.testing.expectEqual(state == .materialized, try catalog.exists(io, custody));
            const after = try catalog.readBytes(owned, io, controls, "registration.json", 4096);
            try std.testing.expectEqualStrings(original, after);
        }
    }
}

test "pending inventory recognizes canonical publication without rewriting retained paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fmt.allocPrint(owned, "{s}//home", .{root});
    const home_dir = try catalog.openDirectory(io, home, true);
    defer home_dir.close(io);
    try home_dir.createDir(io, "Repos", .fromMode(0o700));
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try prepareTarget(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .workspace = root },
        true,
    );
    const id = try owned.dupe(u8, target.context.value.store_id);
    const custody = try owned.dupe(u8, target.context.value.store_root);
    target.deinit();
    const controls_path = try controlsPath(owned, root, null, home);
    const controls = try catalog.openDirectory(io, controls_path, false);
    defer controls.close(io);
    const original = try catalog.readBytes(owned, io, controls, "registration.json", 4096);
    var published = try host.registerRoot(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .store_id = id },
        custody,
        id,
    );
    defer published.deinit();
    var listed = try host.list(allocator, io, home);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 0), listed.value.pending.len);
    try std.testing.expectEqual(@as(usize, 1), listed.value.stores.len);
    try std.testing.expectEqualStrings(id, listed.value.stores[0].store_id);
    try std.testing.expect(!listed.value.storage_mutated);
    try testPublishedRootUnavailable(owned, home, custody, id);
    try testPublishedSelectionRejectsConflictingPreparation(
        owned,
        &environment,
        tmp.dir,
        root,
        home,
        id,
    );
    const after = try catalog.readBytes(owned, io, controls, "registration.json", 4096);
    try std.testing.expectEqualStrings(original, after);
}

fn testPublishedRootUnavailable(
    allocator: std.mem.Allocator,
    home: []const u8,
    root: []const u8,
    id: []const u8,
) !void {
    const io = std.testing.io;
    const repos = try catalog.openDirectory(io, std.fs.path.dirname(root).?, false);
    defer repos.close(io);
    try repos.renamePreserve(id, repos, "unavailable", io);
    var listed = try host.list(allocator, io, home);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 0), listed.value.pending.len);
    try std.testing.expectEqual(@as(usize, 1), listed.value.stores.len);
    try std.testing.expectEqualStrings(id, listed.value.stores[0].store_id);
    try std.testing.expect(!listed.value.storage_mutated);
    try std.testing.expectError(error.StorageRootMissing, readById(allocator, io, home, id));
    try repos.renamePreserve("unavailable", repos, id, io);
    const home_dir = try catalog.openDirectory(io, home, false);
    defer home_dir.close(io);
    try home_dir.renamePreserve("repos", home_dir, "unavailable-repos", io);
    var missing_parent = try host.list(allocator, io, home);
    defer missing_parent.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing_parent.value.pending.len);
    try std.testing.expectEqual(@as(usize, 1), missing_parent.value.stores.len);
    try std.testing.expectEqualStrings(id, missing_parent.value.stores[0].store_id);
    try std.testing.expect(!missing_parent.value.storage_mutated);
    try std.testing.expectError(error.StorageRootMissing, readById(allocator, io, home, id));
    try home_dir.renamePreserve("unavailable-repos", home_dir, "repos", io);
}

fn testPublishedSelectionRejectsConflictingPreparation(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    directory: std.Io.Dir,
    root: []const u8,
    home: []const u8,
    id: []const u8,
) !void {
    const io = std.testing.io;
    try directory.createDir(io, "other", .default_dir);
    const other = try directory.openDir(io, "other", .{});
    defer other.close(io);
    try other.createDir(io, ".ledger", .default_dir);
    try catalog.writeJson(allocator, io, other, marker_name, Marker{
        .schema = "ledger-storage-root/v1",
        .store_id = id,
    }, 4096);
    var registered = try catalog.read(allocator, io, home);
    defer registered.deinit();
    const other_root = try std.fs.path.join(allocator, &.{ root, "other" });
    registered.value.stores.map.getPtr(id).?.* = other_root;
    const values = try retained(allocator, io, home, &registered);
    defer allocator.free(values);
    try std.testing.expectEqual(@as(usize, 0), values.len);
    {
        var lock = try catalog.Lock.acquire(io, home);
        defer lock.deinit();
        try lock.publish(allocator, registered.value);
    }
    var listed = try host.list(allocator, io, home);
    defer listed.deinit();
    try std.testing.expectEqualStrings(other_root, listed.value.stores[0].store_root);
    try std.testing.expectEqual(@as(usize, 0), listed.value.pending.len);
    var selected = try readById(allocator, io, home, id);
    defer selected.deinit();
    try std.testing.expect(selected.value.cataloged);
    try std.testing.expectEqualStrings(other_root, selected.value.store_root);
    try std.testing.expectError(error.PendingCustodyConflictsWithCatalog, host.registerRoot(
        allocator,
        io,
        environment,
        .{ .catalog_root = home, .workspace = root, .store_id = id },
        other_root,
        id,
    ));
}

test "pending inventory admits verified home aliases without requiring custody" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const alias = try std.fs.path.join(owned, &.{ root, "HOME" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try prepareTarget(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .workspace = root },
        true,
    );
    defer target.deinit();
    const control_path = try controlsPath(owned, root, null, home);
    const control = try catalog.openDirectory(io, control_path, false);
    defer control.close(io);
    const original = try catalog.readBytes(owned, io, control, "registration.json", 4096);
    const registration = try std.json.parseFromSliceLeaky(Registration, owned, original, .{});
    const aliased = catalog.openDirectory(io, alias, false) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (aliased) |dir| {
        defer dir.close(io);
        const id = target.context.value.store_id;
        const repos = try catalog.openDirectory(
            io,
            std.fs.path.dirname(target.context.value.store_root).?,
            false,
        );
        defer repos.close(io);
        for ([_]bool{ true, false }) |materialized| {
            if (!materialized) try repos.renamePreserve(id, repos, "unavailable", io);
            var listed = try host.list(allocator, io, alias);
            defer listed.deinit();
            try std.testing.expectEqual(@as(usize, 1), listed.value.pending.len);
            try std.testing.expectEqualStrings(id, listed.value.pending[0].registration.store_id);
            const expected_state: @TypeOf(listed.value.pending[0].state) =
                if (materialized) .materialized else .allocated;
            try std.testing.expectEqual(expected_state, listed.value.pending[0].state);
            try std.testing.expect(!listed.value.storage_mutated);
            const after = try catalog.readBytes(owned, io, control, "registration.json", 4096);
            try std.testing.expectEqualStrings(original, after);
        }
    } else {
        try std.testing.expectError(error.InvalidPendingTarget, validRegistration(
            io,
            registration,
            alias,
        ));
    }
    const foreign = try std.fs.path.join(owned, &.{ root, "foreign" });
    const other = try catalog.openDirectory(io, foreign, true);
    defer other.close(io);
    try std.testing.expectError(error.InvalidPendingTarget, validRegistration(
        io,
        registration,
        foreign,
    ));
}

test "pending registration placement rejects dot relative and relocated paths" {
    const io = std.testing.io;
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var value: Registration = .{
        .schema = catalog.registration_schema,
        .store_id = id,
        .store_root = "/home/repos/" ++ id,
        .workspace_root = "/workspace",
        .git_common_dir = null,
    };
    const accepted = [_][]const u8{
        "/home/repos/" ++ id,
        "/home/repos/" ++ id ++ "/",
        "//home//repos//" ++ id ++ "//",
    };
    for (accepted) |path| {
        value.store_root = path;
        try validRegistration(io, value, "/home");
        try validRegistration(io, value, "//home//");
    }
    const rejected = [_][]const u8{
        "home/repos/" ++ id,
        "/home/./repos/" ++ id,
        "/home/other/../repos/" ++ id,
        "/home/repos/" ++ id ++ "/.",
        "/other/repos/" ++ id,
        "/home/repos/" ++ id ++ "/extra",
    };
    for (rejected) |path| {
        value.store_root = path;
        try std.testing.expectError(
            error.InvalidPendingTarget,
            validRegistration(io, value, "/home"),
        );
    }
}

fn testUnrelatedPendingRoot(
    environment: *const std.process.Environ.Map,
    directory: std.Io.Dir,
    root: []const u8,
    home: []const u8,
    id: []const u8,
) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try directory.createDir(io, "other", .default_dir);
    const other_workspace = try std.fs.path.join(allocator, &.{ root, "other" });
    defer allocator.free(other_workspace);
    var other = try prepareTarget(
        allocator,
        io,
        environment,
        .{ .catalog_root = home, .workspace = other_workspace },
        true,
    );
    defer other.deinit();
    const other_custody = try catalog.openDirectory(io, other.context.value.store_root, false);
    defer other_custody.close(io);
    try other_custody.deleteDir(io, ".ledger");
    var readable = try readById(allocator, io, home, id);
    defer readable.deinit();
    try std.testing.expectEqualStrings(id, readable.value.store_id);
    try std.testing.expect(!readable.value.cataloged);
    try std.testing.expectError(error.StorageRootMissing, host.list(allocator, io, home));
}

pub fn migrationScratch(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    guard: *const Guard,
    source_sha256: ?[]const u8,
) !migration_copy.Scratch {
    return migrationScratchObserved(
        allocator,
        io,
        associations,
        home,
        selected,
        guard,
        source_sha256,
        null,
    );
}

pub fn migrationScratchObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    guard: *const Guard,
    source_sha256: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) !migration_copy.Scratch {
    _ = guard;
    catalog.clearDiagnostic(diagnostic);
    const controls_path = try controlsPath(
        allocator,
        associations.workspace_root.?,
        associations.git_common_dir,
        home,
    );
    defer allocator.free(controls_path);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const locator = try std.fs.path.join(
        arena.allocator(),
        &.{ controls_path, "registration.json" },
    );
    const value = try readPendingRegistrationObserved(
        arena.allocator(),
        io,
        associations,
        home,
        locator,
        diagnostic,
    );
    if (!std.mem.eql(u8, value.store_id, selected.store_id) or
        !std.mem.eql(u8, value.store_root, selected.store_root))
        return catalog.failPath(diagnostic, locator, error.PendingCustodyConflictsWithCatalog);
    var checked = try host.checkedRootObserved(
        allocator,
        io,
        value.store_root,
        value.store_id,
        associations.workspace_root,
        associations.git_common_dir,
        false,
        selected.cataloged,
        diagnostic,
    );
    defer checked.deinit();
    const root = try catalog.openDirectoryObserved(io, checked.value.store_root, false, diagnostic);
    defer root.close(io);
    const controls = try catalog.openDirectoryObserved(io, controls_path, false, diagnostic);
    defer controls.close(io);
    try declareMigrationCopy(
        allocator,
        io,
        controls,
        controls_path,
        root,
        value,
        source_sha256,
        diagnostic,
    );
    return migration_copy.Scratch.open(io, root) catch |err| return catalog.failChild(
        diagnostic,
        checked.value.store_root,
        migration_copy.directory_name,
        err,
    );
}

pub fn migrationCopyMatches(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    source_sha256: []const u8,
) !bool {
    return migrationCopyMatchesObserved(
        allocator,
        io,
        associations,
        home,
        selected,
        source_sha256,
        null,
    );
}

pub fn migrationCopyMatchesObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    source_sha256: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !bool {
    catalog.clearDiagnostic(diagnostic);
    const controls = try controlsPath(
        allocator,
        associations.workspace_root.?,
        associations.git_common_dir,
        home,
    );
    defer allocator.free(controls);
    const path = try std.fs.path.join(allocator, &.{ controls, migration_copy_name });
    defer allocator.free(path);
    if (!try catalog.existsObserved(io, path, diagnostic)) return false;
    var parsed = try catalog.readJsonObserved(MigrationCopy, allocator, io, path, 4096, diagnostic);
    defer parsed.deinit();
    const value = parsed.value;
    if (!std.mem.eql(u8, value.schema, migration_copy_schema) or
        !std.mem.eql(u8, value.store_id, selected.store_id) or
        !std.mem.eql(u8, value.store_root, selected.store_root))
        return catalog.failPath(diagnostic, path, error.InvalidMigrationCopy);
    const admitted = value.source_sha256 orelse return false;
    return std.mem.eql(u8, admitted, source_sha256);
}

pub fn retireMigrationCopy(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    guard: *const Guard,
) !bool {
    return retireMigrationCopyObserved(allocator, io, associations, home, selected, guard, null);
}

pub fn retireMigrationCopyObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    guard: *const Guard,
    diagnostic: ?*catalog.Diagnostic,
) !bool {
    _ = guard;
    catalog.clearDiagnostic(diagnostic);
    const controls_path = try controlsPath(
        allocator,
        associations.workspace_root.?,
        associations.git_common_dir,
        home,
    );
    defer allocator.free(controls_path);
    const controls = catalog.openDirectoryObserved(io, controls_path, false, diagnostic) catch |err|
        switch (err) {
            error.FileNotFound => {
                catalog.clearDiagnostic(diagnostic);
                return false;
            },
            else => return err,
        };
    defer controls.close(io);
    if (!try catalog.existsAt(io, controls, migration_copy_name)) {
        try catalog.sync(io, controls);
        return false;
    }
    try verifyMigrationCopyDeclaration(
        allocator,
        io,
        controls,
        controls_path,
        selected,
        diagnostic,
    );
    try clearMigrationCopyScratch(allocator, io, selected, diagnostic);
    try controls.deleteFile(io, migration_copy_name);
    try catalog.sync(io, controls);
    return true;
}

fn verifyMigrationCopyDeclaration(
    allocator: std.mem.Allocator,
    io: std.Io,
    controls: std.Io.Dir,
    controls_path: []const u8,
    selected: host.ContextValue,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const bytes = catalog.readBytes(allocator, io, controls, migration_copy_name, 4096) catch |err|
        return catalog.failChild(diagnostic, controls_path, migration_copy_name, err);
    defer allocator.free(bytes);
    var parsed = std.json.parseFromSlice(MigrationCopy, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| return catalog.failChild(diagnostic, controls_path, migration_copy_name, err);
    defer parsed.deinit();
    const value = parsed.value;
    if (!std.mem.eql(u8, value.schema, migration_copy_schema) or
        !std.mem.eql(u8, value.store_id, selected.store_id) or
        !std.mem.eql(u8, value.store_root, selected.store_root))
    {
        return catalog.failChild(
            diagnostic,
            controls_path,
            migration_copy_name,
            error.InvalidMigrationCopy,
        );
    }
}

fn clearMigrationCopyScratch(
    allocator: std.mem.Allocator,
    io: std.Io,
    selected: host.ContextValue,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const control = try catalog.checkedRootObserved(
        allocator,
        io,
        selected.store_root,
        selected.store_id,
        diagnostic,
    );
    defer control.close(io);
    const root = try catalog.openDirectoryObserved(io, selected.store_root, false, diagnostic);
    defer root.close(io);
    const anchored = catalog.openChildDirectory(io, root, ".ledger", false) catch |err|
        return catalog.failChild(diagnostic, selected.store_root, ".ledger", err);
    defer anchored.close(io);
    if (!try @import("durable_store").sameDirectoryObject(io, control, anchored))
        return error.StorageRootChanged;
    if (try catalog.existsAt(io, root, migration_copy.directory_name)) {
        const dir = catalog.openChildDirectory(
            io,
            root,
            migration_copy.directory_name,
            false,
        ) catch |err| return catalog.failChild(
            diagnostic,
            selected.store_root,
            migration_copy.directory_name,
            err,
        );
        defer dir.close(io);
        const scratch: migration_copy.Scratch = .{ .dir = dir };
        scratch.clear(io) catch |err| return catalog.failChild(
            diagnostic,
            selected.store_root,
            migration_copy.directory_name,
            err,
        );
        try catalog.sync(io, dir);
        root.deleteDir(io, migration_copy.directory_name) catch |err| return catalog.failChild(
            diagnostic,
            selected.store_root,
            migration_copy.directory_name,
            err,
        );
    }
    try catalog.sync(io, root);
}

pub fn archiveScratch(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    guard: *const Guard,
) !migration_archive.Scratch {
    return archiveScratchObserved(allocator, io, associations, home, selected, guard, null);
}

pub fn archiveScratchObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    guard: *const Guard,
    diagnostic: ?*catalog.Diagnostic,
) !migration_archive.Scratch {
    _ = guard;
    catalog.clearDiagnostic(diagnostic);
    try checkPendingContextObserved(allocator, io, associations, home, selected, diagnostic);
    try archiveIdentity(allocator, io, associations, home, selected, diagnostic);
    const control = try catalog.checkedRootObserved(
        allocator,
        io,
        selected.store_root,
        selected.store_id,
        diagnostic,
    );
    defer control.close(io);
    const root = try catalog.openDirectoryObserved(io, selected.store_root, false, diagnostic);
    defer root.close(io);
    const path = try controlsPath(
        allocator,
        associations.workspace_root.?,
        associations.git_common_dir,
        home,
    );
    defer allocator.free(path);
    const controls = try catalog.openDirectoryObserved(io, path, false, diagnostic);
    defer controls.close(io);
    return migration_archive.Scratch.openObserved(
        allocator,
        io,
        controls,
        root,
        selected.store_id,
        selected.store_root,
        path,
        diagnostic,
    );
}

fn archiveIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    var registered = try catalog.readObserved(allocator, io, home, diagnostic);
    defer registered.deinit();
    if (registered.value.stores.map.get(selected.store_id)) |path| {
        if (!std.mem.eql(u8, path, selected.store_root)) {
            return catalog.failChild(
                diagnostic,
                home,
                catalog.filename,
                error.PendingCustodyConflictsWithCatalog,
            );
        }
        _ = try registered.select(associations.aliases, selected.store_id, false);
        return;
    }
    if (associations.git_common_dir) |common| {
        const path = try std.fs.path.join(allocator, &.{ common, catalog.registration_name });
        defer allocator.free(path);
        if (try catalog.existsObserved(io, path, diagnostic)) {
            var registration = try host.readRegistrationObserved(allocator, io, path, diagnostic);
            defer registration.deinit();
            if (!std.mem.eql(u8, registration.value.store_root, selected.store_root) or
                !std.mem.eql(u8, registration.value.store_id, selected.store_id))
                return catalog.failPath(diagnostic, path, error.ConflictingLegacyRegistration);
            return;
        }
    }
    const path = try controlsPath(
        allocator,
        associations.workspace_root.?,
        associations.git_common_dir,
        home,
    );
    defer allocator.free(path);
    var pending = try pendingTargetDiagnostic(
        allocator,
        io,
        associations,
        home,
        path,
        false,
        diagnostic,
    );
    defer pending.deinit();
    if (!std.mem.eql(u8, pending.value.store_root, selected.store_root) or
        !std.mem.eql(u8, pending.value.store_id, selected.store_id))
    {
        return catalog.failChild(
            diagnostic,
            path,
            "registration.json",
            error.PendingCustodyConflictsWithCatalog,
        );
    }
}

fn declareMigrationCopy(
    allocator: std.mem.Allocator,
    io: std.Io,
    controls: std.Io.Dir,
    controls_path: []const u8,
    root: std.Io.Dir,
    registration: Registration,
    source_sha256: ?[]const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const expected: MigrationCopy = .{
        .schema = migration_copy_schema,
        .store_id = registration.store_id,
        .store_root = registration.store_root,
        .source_sha256 = source_sha256,
    };
    if (try catalog.existsAt(io, controls, migration_copy_name)) {
        const bytes = catalog.readBytes(
            allocator,
            io,
            controls,
            migration_copy_name,
            4096,
        ) catch |err| return catalog.failChild(diagnostic, controls_path, migration_copy_name, err);
        defer allocator.free(bytes);
        var parsed = std.json.parseFromSlice(MigrationCopy, allocator, bytes, .{
            .duplicate_field_behavior = .@"error",
        }) catch |err| {
            return catalog.failChild(diagnostic, controls_path, migration_copy_name, err);
        };
        defer parsed.deinit();
        const value = parsed.value;
        if (!std.mem.eql(u8, value.schema, expected.schema) or
            !std.mem.eql(u8, value.store_id, expected.store_id) or
            !std.mem.eql(u8, value.store_root, expected.store_root) or
            !catalog.optionalEqual(value.source_sha256, expected.source_sha256))
            return catalog.failChild(
                diagnostic,
                controls_path,
                migration_copy_name,
                error.InvalidMigrationCopy,
            );
    } else {
        try rejectUndeclaredCopyScratch(io, root, registration.store_root, diagnostic);
        catalog.writeJson(allocator, io, controls, migration_copy_name, expected, 4096) catch |err|
            return catalog.failChild(diagnostic, controls_path, migration_copy_name, err);
    }
    const declaration = catalog.openChildFile(io, controls, migration_copy_name, .{}) catch |err|
        return catalog.failChild(diagnostic, controls_path, migration_copy_name, err);
    defer declaration.close(io);
    try declaration.sync(io);
    try catalog.sync(io, controls);
}

fn rejectUndeclaredCopyScratch(
    io: std.Io,
    root: std.Io.Dir,
    store_root: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const stat = root.statFile(
        io,
        migration_copy.directory_name,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return catalog.failChild(
            diagnostic,
            store_root,
            migration_copy.directory_name,
            err,
        ),
    };
    return catalog.failChild(
        diagnostic,
        store_root,
        migration_copy.directory_name,
        if (stat.kind == .sym_link) error.SymlinkComponent else error.UndeclaredMigrationScratch,
    );
}

pub const Guard = struct {
    dir: std.Io.Dir,
    file: std.Io.File,
    io: std.Io,

    pub fn acquire(io: std.Io, path: []const u8) !Guard {
        return acquireObserved(io, path, null);
    }

    pub fn acquireObserved(
        io: std.Io,
        path: []const u8,
        diagnostic: ?*catalog.Diagnostic,
    ) !Guard {
        catalog.clearDiagnostic(diagnostic);
        const parent = std.fs.path.dirname(path) orelse
            return catalog.failPath(diagnostic, path, error.InvalidPath);
        const dir = try catalog.openDirectoryObserved(io, parent, false, diagnostic);
        errdefer dir.close(io);
        const basename = std.fs.path.basename(path);
        const file = catalog.openLock(io, dir, basename) catch |err|
            return catalog.failPath(diagnostic, path, err);
        errdefer file.close(io);
        const stat = file.stat(io) catch |err| return catalog.failPath(diagnostic, path, err);
        if (stat.kind != .file or stat.nlink != 1) {
            return catalog.failPath(diagnostic, path, error.InvalidRegistrationLock);
        }
        catalog.lockExclusive(io, file) catch |err| switch (err) {
            error.LockBusy => return error.RegistrationLockBusy,
            else => return err,
        };
        return .{ .dir = dir, .file = file, .io = io };
    }

    pub fn deinit(self: *Guard) void {
        self.file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }
};

pub const Target = struct {
    context: host.Context,
    guard: ?Guard,

    pub fn deinit(self: *Target) void {
        self.context.deinit();
        if (self.guard) |*guard| guard.deinit();
        self.* = undefined;
    }
};

pub fn controlsPath(
    allocator: std.mem.Allocator,
    root: []const u8,
    common: ?[]const u8,
    home: []const u8,
) ![]u8 {
    const identity = if (common) |path|
        try std.json.Stringify.valueAlloc(allocator, .{ .git_common_dir = path }, .{})
    else
        try std.json.Stringify.valueAlloc(allocator, .{ .workspace_root = root }, .{});
    defer allocator.free(identity);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fs.path.join(allocator, &.{ home, "preparations", &hex });
}

pub fn reserveControls(io: std.Io, home: []const u8, path: []const u8) !void {
    return reserveControlsObserved(io, home, path, null);
}

pub fn reserveControlsObserved(
    io: std.Io,
    home: []const u8,
    path: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    catalog.clearDiagnostic(diagnostic);
    var lock = try catalog.Lock.acquireObserved(io, home, diagnostic);
    defer lock.deinit();
    const controls = try openReservedControls(&lock, home, path, diagnostic);
    controls.close(io);
}

fn openReservedControls(
    lock: *const catalog.Lock,
    home: []const u8,
    path: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !std.Io.Dir {
    const io = lock.io;
    const existing = catalog.openDirectoryObserved(io, path, false, diagnostic) catch |err|
        switch (err) {
            error.FileNotFound => blk: {
                if (diagnostic) |value| value.deinit();
                break :blk null;
            },
            else => return err,
        };
    if (existing) |dir| {
        dir.close(io);
    } else {
        try checkPreparationCapacity(lock, home, diagnostic);
    }
    return catalog.openDirectoryObserved(io, path, true, diagnostic);
}

fn checkPreparationCapacity(
    lock: *const catalog.Lock,
    home: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const io = lock.io;
    const controls = catalog.openChildDirectory(io, lock.dir, "preparations", false) catch |err|
        switch (err) {
            error.FileNotFound => return,
            else => {
                if (diagnostic) |value| {
                    const preps = try std.fs.path.join(value.allocator, &.{ home, "preparations" });
                    defer value.allocator.free(preps);
                    return catalog.failPath(diagnostic, preps, err);
                }
                return err;
            },
        };
    defer controls.close(io);
    var entries = controls.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        const ignored = isIgnoredHostMetadata(io, controls, entry) catch |err| {
            if (diagnostic) |value| {
                const full = try std.fs.path.join(
                    value.allocator,
                    &.{ home, "preparations", entry.name },
                );
                defer value.allocator.free(full);
                return catalog.failPath(diagnostic, full, err);
            }
            return err;
        };
        if (ignored) continue;
        count += 1;
        if (count == max_sources) {
            if (diagnostic) |value| {
                const preps = try std.fs.path.join(value.allocator, &.{ home, "preparations" });
                defer value.allocator.free(preps);
                return catalog.failBound(
                    diagnostic,
                    preps,
                    null,
                    max_sources,
                    error.PendingCustodyDiscoveryBoundExceeded,
                );
            }
            return error.PendingCustodyDiscoveryBoundExceeded;
        }
    }
}

pub fn prepareTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: host.Options,
    apply: bool,
) !Target {
    return prepareTargetObserved(allocator, io, environment, options, apply, null);
}

pub fn prepareTargetObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: host.Options,
    apply: bool,
    diagnostic: ?*catalog.Diagnostic,
) !Target {
    catalog.clearDiagnostic(diagnostic);
    var associations = try workspace.resolve(allocator, io, environment, options.workspace);
    defer associations.deinit();
    const root = associations.workspace_root orelse return error.PreparationRequiresWorkspace;
    if (!try workspace.isDirectory(io, root)) return error.NewWorkspaceRequiresExistingDirectory;
    if (host.resolveObserved(allocator, io, environment, options, diagnostic)) |selected| {
        var current = selected;
        errdefer current.deinit();
        try checkPendingContextObserved(
            allocator,
            io,
            &associations,
            options.catalog_root,
            current.value,
            diagnostic,
        );
        return .{ .context = current, .guard = null };
    } else |err| switch (err) {
        error.UnregisteredContext => {},
        else => return err,
    }
    if (associations.git_common_dir) |common| {
        const registration = try std.fs.path.join(
            allocator,
            &.{ common, catalog.registration_name },
        );
        defer allocator.free(registration);
        if (try catalog.existsObserved(io, registration, diagnostic)) {
            return error.ExistingRegistrationRequiresImport;
        }
    }
    const controls = try controlsPath(
        allocator,
        root,
        associations.git_common_dir,
        options.catalog_root,
    );
    defer allocator.free(controls);
    if (!apply) return .{
        .context = try pendingTargetDiagnostic(
            allocator,
            io,
            &associations,
            options.catalog_root,
            controls,
            false,
            diagnostic,
        ),
        .guard = null,
    };
    return applyPreparedTarget(
        allocator,
        io,
        environment,
        options,
        &associations,
        controls,
        diagnostic,
    );
}

fn applyPreparedTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: host.Options,
    associations: *const workspace.Associations,
    controls: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !Target {
    try reserveControlsObserved(io, options.catalog_root, controls, diagnostic);
    const lock_path = try std.fs.path.join(
        allocator,
        &.{ associations.git_common_dir orelse controls, "ledger-store.lock" },
    );
    defer allocator.free(lock_path);
    var guard = try Guard.acquireObserved(io, lock_path, diagnostic);
    errdefer guard.deinit();
    var resolved = host.resolveObserved(
        allocator,
        io,
        environment,
        options,
        diagnostic,
    ) catch |err| switch (err) {
        error.UnregisteredContext => try pendingTargetDiagnostic(
            allocator,
            io,
            associations,
            options.catalog_root,
            controls,
            true,
            diagnostic,
        ),
        else => return err,
    };
    errdefer resolved.deinit();
    try checkPendingContextObserved(
        allocator,
        io,
        associations,
        options.catalog_root,
        resolved.value,
        diagnostic,
    );
    return .{ .context = resolved, .guard = guard };
}

pub fn checkPendingContext(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
) !void {
    return admitPendingContext(allocator, io, associations, home, selected, null, null);
}

pub fn checkPendingContextObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    return admitPendingContext(allocator, io, associations, home, selected, null, diagnostic);
}

pub fn syncPendingContext(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    lock: *const catalog.Lock,
) !void {
    return admitPendingContext(allocator, io, associations, home, selected, lock, null);
}

pub fn syncPendingContextObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    lock: *const catalog.Lock,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    return admitPendingContext(allocator, io, associations, home, selected, lock, diagnostic);
}

fn admitPendingContext(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    selected: host.ContextValue,
    lock: ?*const catalog.Lock,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    catalog.clearDiagnostic(diagnostic);
    const root = associations.workspace_root orelse return;
    const controls = try controlsPath(allocator, root, associations.git_common_dir, home);
    defer allocator.free(controls);
    const locator = try std.fs.path.join(allocator, &.{ controls, "registration.json" });
    defer allocator.free(locator);
    if (!try catalog.existsObserved(io, locator, diagnostic)) return;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = try readPendingRegistrationObserved(
        arena.allocator(),
        io,
        associations,
        home,
        locator,
        diagnostic,
    );
    if (!std.mem.eql(u8, value.store_id, selected.store_id) or
        !std.mem.eql(u8, value.store_root, selected.store_root))
    {
        return catalog.failPath(diagnostic, locator, error.PendingCustodyConflictsWithCatalog);
    }
    if (lock != null) try syncRegistration(io, controls, diagnostic);
    var pending = try materializePending(
        allocator,
        io,
        associations,
        value,
        controls,
        lock,
        selected.cataloged,
        diagnostic,
    );
    defer pending.deinit();
}

fn validRegistration(io: std.Io, value: Registration, home: []const u8) !void {
    if (!std.mem.eql(
        u8,
        value.schema,
        catalog.registration_schema,
    )) return error.InvalidPendingIdentity;
    try catalog.validStoreId(value.store_id);
    if (!std.fs.path.isAbsolute(value.workspace_root)) return error.InvalidPendingIdentity;
    if (value.git_common_dir) |common| {
        if (!std.fs.path.isAbsolute(common)) return error.InvalidPendingIdentity;
    }
    if (!std.fs.path.isAbsolute(value.store_root)) return error.InvalidPendingTarget;
    const path = std.mem.trimEnd(u8, value.store_root, "/");
    if (!std.mem.eql(u8, std.fs.path.basename(path), value.store_id))
        return error.InvalidPendingTarget;
    const repos = std.fs.path.dirname(path) orelse return error.InvalidPendingTarget;
    if (!std.mem.eql(u8, std.fs.path.basename(repos), "repos")) return error.InvalidPendingTarget;
    const recorded_home = std.fs.path.dirname(repos) orelse return error.InvalidPendingTarget;
    if (sameAbsoluteComponents(recorded_home, home)) return;
    const recorded = catalog.openDirectory(io, recorded_home, false) catch
        return error.InvalidPendingTarget;
    defer recorded.close(io);
    const selected = catalog.openDirectory(io, home, false) catch return error.InvalidPendingTarget;
    defer selected.close(io);
    if (!try @import("durable_store").sameDirectoryObject(io, recorded, selected))
        return error.InvalidPendingTarget;
}

fn sameAbsoluteComponents(left: []const u8, right: []const u8) bool {
    if (!std.fs.path.isAbsolute(left) or !std.fs.path.isAbsolute(right)) return false;
    var left_parts = std.fs.path.componentIterator(left);
    var right_parts = std.fs.path.componentIterator(right);
    if (!std.mem.eql(u8, left_parts.root().?, right_parts.root().?)) return false;
    while (left_parts.next()) |part| {
        if (std.mem.eql(u8, part.name, ".") or std.mem.eql(u8, part.name, "..")) return false;
        const other = right_parts.next() orelse return false;
        if (!std.mem.eql(u8, part.name, other.name)) return false;
    }
    return right_parts.next() == null;
}

pub fn rejectUnregisteredCustody(
    allocator: std.mem.Allocator,
    lock: *const catalog.Lock,
    root: ?[]const u8,
    common: ?[]const u8,
    home: []const u8,
) !void {
    return rejectUnregisteredCustodyObserved(allocator, lock, root, common, home, null);
}

pub fn rejectUnregisteredCustodyObserved(
    allocator: std.mem.Allocator,
    lock: *const catalog.Lock,
    root: ?[]const u8,
    common: ?[]const u8,
    home: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    catalog.clearDiagnostic(diagnostic);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    var selected = try lock.readObserved(owned, home, diagnostic);
    defer selected.deinit();
    var known: std.StringHashMap(void) = .init(owned);
    for (selected.value.stores.map.values()) |path| try known.put(path, {});
    try collectPendingCustody(owned, lock, root, common, home, &known, diagnostic);
    try scanCustodyRoots(owned, lock, home, &known, diagnostic);
}

fn collectPendingCustody(
    owned: std.mem.Allocator,
    lock: *const catalog.Lock,
    root: ?[]const u8,
    common: ?[]const u8,
    home: []const u8,
    known: *std.StringHashMap(void),
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const io = lock.io;
    if (!try catalog.existsAt(io, lock.dir, "preparations")) return;
    const preps_path = try std.fs.path.join(owned, &.{ home, "preparations" });
    const controls = catalog.openChildDirectory(io, lock.dir, "preparations", false) catch |err|
        return catalog.failPath(diagnostic, preps_path, err);
    defer controls.close(io);
    var entries = controls.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        const entry_path = try std.fs.path.join(owned, &.{ preps_path, entry.name });
        const ignored = isIgnoredHostMetadata(io, controls, entry) catch |err|
            return catalog.failPath(diagnostic, entry_path, err);
        if (ignored) continue;
        if (count == max_sources) return catalog.failBound(
            diagnostic,
            preps_path,
            null,
            max_sources,
            error.PendingCustodyDiscoveryBoundExceeded,
        );
        count += 1;
        const child = catalog.openChildDirectory(io, controls, entry.name, false) catch |err|
            return catalog.failPath(diagnostic, entry_path, err);
        defer child.close(io);
        if (!try catalog.existsAt(io, child, "registration.json")) continue;
        const locator = try std.fs.path.join(owned, &.{ entry_path, "registration.json" });
        const bytes = catalog.readBytes(owned, io, child, "registration.json", 4096) catch |err|
            return catalog.failPath(diagnostic, locator, err);
        const value = std.json.parseFromSliceLeaky(
            Registration,
            owned,
            bytes,
            .{ .duplicate_field_behavior = .@"error" },
        ) catch |err| return catalog.failPath(diagnostic, locator, err);
        validRegistration(io, value, home) catch |err|
            return catalog.failPath(diagnostic, locator, err);
        if (root != null and std.mem.eql(u8, value.workspace_root, root.?) and
            !catalog.optionalEqual(value.git_common_dir, common))
        {
            return catalog.failPath(diagnostic, locator, error.PendingWorkspaceGitIdentityChanged);
        }
        try known.put(value.store_root, {});
    }
}

fn scanCustodyRoots(
    owned: std.mem.Allocator,
    lock: *const catalog.Lock,
    home: []const u8,
    known: *const std.StringHashMap(void),
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const io = lock.io;
    if (!try catalog.existsAt(io, lock.dir, "repos")) return;
    const repos_path = try std.fs.path.join(owned, &.{ home, "repos" });
    const repos = catalog.openChildDirectory(io, lock.dir, "repos", false) catch |err|
        return catalog.failPath(diagnostic, repos_path, err);
    defer repos.close(io);
    var entries = repos.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        const path = try std.fs.path.join(owned, &.{ repos_path, entry.name });
        const ignored = isIgnoredHostMetadata(io, repos, entry) catch |err|
            return catalog.failPath(diagnostic, path, err);
        if (ignored) continue;
        if (count == max_sources) return catalog.failBound(
            diagnostic,
            repos_path,
            null,
            max_sources,
            error.CustodyDiscoveryBoundExceeded,
        );
        count += 1;
        if (try isSymlinkEntry(io, repos, entry)) {
            return catalog.failPath(diagnostic, path, error.SymlinkComponent);
        }
        if (!known.contains(path)) {
            return catalog.failPath(diagnostic, path, error.UnregisteredCustodyExists);
        }
    }
}

fn isSymlinkEntry(io: std.Io, dir: std.Io.Dir, entry: std.Io.Dir.Entry) !bool {
    if (entry.kind == .sym_link) return true;
    if (entry.kind != .unknown) return false;
    const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
    return stat.kind == .sym_link;
}

pub fn pendingTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    controls_path: []const u8,
    apply: bool,
) !host.Context {
    return pendingTargetDiagnostic(allocator, io, associations, home, controls_path, apply, null);
}

pub fn pendingTargetDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    controls_path: []const u8,
    apply: bool,
    diagnostic: ?*catalog.Diagnostic,
) !host.Context {
    catalog.clearDiagnostic(diagnostic);
    if (!apply) return pendingTargetObserved(
        allocator,
        io,
        associations,
        home,
        controls_path,
        null,
        diagnostic,
    );
    var lock = try catalog.Lock.acquireObserved(io, home, diagnostic);
    defer lock.deinit();
    return pendingTargetLockedObserved(
        allocator,
        io,
        associations,
        home,
        controls_path,
        &lock,
        diagnostic,
    );
}

pub fn pendingTargetLocked(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    controls_path: []const u8,
    lock: *const catalog.Lock,
) !host.Context {
    return pendingTargetLockedObserved(
        allocator,
        io,
        associations,
        home,
        controls_path,
        lock,
        null,
    );
}

pub fn pendingTargetLockedObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    controls_path: []const u8,
    lock: *const catalog.Lock,
    diagnostic: ?*catalog.Diagnostic,
) !host.Context {
    catalog.clearDiagnostic(diagnostic);
    return pendingTargetObserved(
        allocator,
        io,
        associations,
        home,
        controls_path,
        lock,
        diagnostic,
    );
}

fn pendingTargetObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    controls_path: []const u8,
    publication_lock: ?*const catalog.Lock,
    diagnostic: ?*catalog.Diagnostic,
) !host.Context {
    const root = associations.workspace_root orelse return error.PreparationRequiresWorkspace;
    var selected = if (publication_lock) |lock|
        try lock.readObserved(allocator, home, diagnostic)
    else
        try catalog.readObserved(allocator, io, home, diagnostic);
    defer selected.deinit();
    if (publication_lock != null) {
        if (try selected.select(associations.aliases, null, false)) |id| {
            const store_root = selected.value.stores.map.get(id).?;
            return host.checkedRootObserved(
                allocator,
                io,
                store_root,
                id,
                root,
                associations.git_common_dir,
                false,
                true,
                diagnostic,
            );
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const value = try pendingRegistration(
        owned,
        io,
        associations,
        home,
        controls_path,
        publication_lock,
        diagnostic,
    );
    return materializePending(
        allocator,
        io,
        associations,
        value,
        controls_path,
        publication_lock,
        try selected.containsStoreRootObserved(
            allocator,
            io,
            value.store_id,
            value.store_root,
            diagnostic,
        ),
        diagnostic,
    );
}

fn pendingRegistration(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    controls_path: []const u8,
    publication_lock: ?*const catalog.Lock,
    diagnostic: ?*catalog.Diagnostic,
) !Registration {
    const root = associations.workspace_root orelse return error.PreparationRequiresWorkspace;
    const locator_path = try std.fs.path.join(allocator, &.{ controls_path, "registration.json" });
    if (try catalog.existsObserved(io, locator_path, diagnostic)) {
        const value = try readPendingRegistrationObserved(
            allocator,
            io,
            associations,
            home,
            locator_path,
            diagnostic,
        );
        if (publication_lock != null) try syncRegistration(io, controls_path, diagnostic);
        return value;
    }
    const lock = publication_lock orelse return error.PendingInitializationRequiresPreparation;
    try rejectUnregisteredCustodyObserved(
        allocator,
        lock,
        root,
        associations.git_common_dir,
        home,
        diagnostic,
    );
    const id = try allocator.dupe(u8, &(try host.newStoreId(io)));
    const value: Registration = .{
        .schema = catalog.registration_schema,
        .store_id = id,
        .store_root = try std.fs.path.join(allocator, &.{ home, "repos", id }),
        .workspace_root = root,
        .git_common_dir = associations.git_common_dir,
    };
    if (try catalog.existsObserved(io, value.store_root, diagnostic)) {
        return error.PendingTargetAlreadyExists;
    }
    const controls = try openReservedControls(lock, home, controls_path, diagnostic);
    defer controls.close(io);
    catalog.writeJson(allocator, io, controls, "registration.json", value, 4096) catch |err|
        return catalog.failChild(diagnostic, controls_path, "registration.json", err);
    return value;
}

fn syncRegistration(
    io: std.Io,
    controls_path: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const controls = try catalog.openDirectoryObserved(io, controls_path, false, diagnostic);
    defer controls.close(io);
    const locator = catalog.openChildFile(io, controls, "registration.json", .{}) catch |err|
        return catalog.failChild(diagnostic, controls_path, "registration.json", err);
    defer locator.close(io);
    const stat = try locator.stat(io);
    if (stat.kind != .file or stat.nlink != 1) {
        return catalog.failChild(
            diagnostic,
            controls_path,
            "registration.json",
            error.InvalidPendingRegistration,
        );
    }
    try locator.sync(io);
    try catalog.sync(io, controls);
}

fn readPendingRegistration(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    path: []const u8,
) !Registration {
    return readPendingRegistrationObserved(allocator, io, associations, home, path, null);
}

fn readPendingRegistrationObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    home: []const u8,
    path: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !Registration {
    var parsed = try catalog.readJsonObserved(Registration, allocator, io, path, 4096, diagnostic);
    defer parsed.deinit();
    validRegistration(io, parsed.value, home) catch |err|
        return catalog.failPath(diagnostic, path, err);
    if (!catalog.optionalEqual(parsed.value.git_common_dir, associations.git_common_dir) or
        (associations.git_common_dir == null and
            !std.mem.eql(u8, parsed.value.workspace_root, associations.workspace_root.?)))
    {
        return catalog.failPath(diagnostic, path, error.ConflictingPendingIdentity);
    }
    return .{
        .schema = catalog.registration_schema,
        .store_id = try allocator.dupe(u8, parsed.value.store_id),
        .store_root = try allocator.dupe(u8, parsed.value.store_root),
        .workspace_root = try allocator.dupe(u8, parsed.value.workspace_root),
        .git_common_dir = if (parsed.value.git_common_dir) |common|
            try allocator.dupe(u8, common)
        else
            null,
    };
}

fn materializePending(
    allocator: std.mem.Allocator,
    io: std.Io,
    associations: *const workspace.Associations,
    value: Registration,
    controls_path: []const u8,
    publication_lock: ?*const catalog.Lock,
    cataloged: bool,
    diagnostic: ?*catalog.Diagnostic,
) !host.Context {
    const marker_path = try std.fs.path.join(allocator, &.{ value.store_root, marker_name });
    defer allocator.free(marker_path);
    if (try catalog.existsObserved(io, marker_path, diagnostic)) {
        var checked = try host.checkedRootObserved(
            allocator,
            io,
            value.store_root,
            value.store_id,
            associations.workspace_root,
            associations.git_common_dir,
            false,
            cataloged,
            diagnostic,
        );
        errdefer checked.deinit();
        if (publication_lock != null) {
            try syncPending(io, value.store_root, controls_path, diagnostic);
        }
        return checked;
    }
    if (publication_lock == null) return error.PendingInitializationRequiresPreparation;
    try checkSkeletonObserved(io, value.store_root, diagnostic);
    const custody = try catalog.openDirectoryObserved(io, value.store_root, true, diagnostic);
    defer custody.close(io);
    custody.createDir(io, ".ledger", .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    try checkSkeletonObserved(io, value.store_root, diagnostic);
    const controls = try catalog.openDirectoryObserved(io, controls_path, false, diagnostic);
    defer controls.close(io);
    try prepareMarker(allocator, io, controls, controls_path, value.store_id, diagnostic);
    try controls.renamePreserve(candidate_name, custody, marker_name, io);
    try syncPending(io, value.store_root, controls_path, diagnostic);
    return host.checkedRootObserved(
        allocator,
        io,
        value.store_root,
        value.store_id,
        associations.workspace_root,
        associations.git_common_dir,
        true,
        cataloged,
        diagnostic,
    );
}

fn syncPending(
    io: std.Io,
    root: []const u8,
    controls_path: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const controls = try catalog.openDirectoryObserved(io, controls_path, false, diagnostic);
    defer controls.close(io);
    try catalog.sync(io, controls);
    const custody = try catalog.openDirectoryObserved(io, root, false, diagnostic);
    defer custody.close(io);
    const marker = catalog.openChildFile(io, custody, marker_name, .{}) catch |err|
        return catalog.failChild(diagnostic, root, marker_name, err);
    defer marker.close(io);
    const stat = try marker.stat(io);
    if (stat.kind != .file or stat.nlink != 1) {
        return catalog.failChild(diagnostic, root, marker_name, error.InvalidPendingMarker);
    }
    try marker.sync(io);
    const control = catalog.openChildDirectory(io, custody, ".ledger", false) catch |err|
        return catalog.failChild(diagnostic, root, ".ledger", err);
    defer control.close(io);
    try catalog.sync(io, control);
    try catalog.sync(io, custody);
    const repos_path = std.fs.path.dirname(root).?;
    const repos = try catalog.openDirectoryObserved(io, repos_path, false, diagnostic);
    defer repos.close(io);
    try catalog.sync(io, repos);
    const home = try catalog.openDirectoryObserved(
        io,
        std.fs.path.dirname(repos_path).?,
        false,
        diagnostic,
    );
    defer home.close(io);
    try catalog.sync(io, home);
}

fn checkSkeletonObserved(
    io: std.Io,
    root: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const custody = catalog.openDirectoryObserved(io, root, false, diagnostic) catch |err|
        switch (err) {
            error.FileNotFound => {
                catalog.clearDiagnostic(diagnostic);
                return;
            },
            else => return err,
        };
    defer custody.close(io);
    var entries = custody.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.name, ".ledger")) {
            return catalog.failChild(diagnostic, root, entry.name, error.UnverifiedPendingFiles);
        }
        const control = catalog.openChildDirectory(io, custody, ".ledger", false) catch |err|
            return catalog.failChild(diagnostic, root, ".ledger", err);
        defer control.close(io);
        var files = control.iterate();
        if (try files.next(io) != null) {
            return catalog.failChild(
                diagnostic,
                root,
                ".ledger",
                error.UnverifiedPendingControlData,
            );
        }
    }
}

fn prepareMarker(
    allocator: std.mem.Allocator,
    io: std.Io,
    controls: std.Io.Dir,
    controls_path: []const u8,
    id: []const u8,
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const marker: Marker = .{ .schema = "ledger-storage-root/v1", .store_id = id };
    const file = controls.createFile(
        io,
        candidate_name,
        .{ .exclusive = true, .permissions = .fromMode(0o600) },
    ) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const bytes = catalog.readBytes(allocator, io, controls, candidate_name, 4096) catch |e|
                return catalog.failChild(diagnostic, controls_path, candidate_name, e);
            defer allocator.free(bytes);
            var parsed = std.json.parseFromSlice(
                Marker,
                allocator,
                bytes,
                .{ .duplicate_field_behavior = .@"error" },
            ) catch |e| return catalog.failChild(diagnostic, controls_path, candidate_name, e);
            defer parsed.deinit();
            if (!std.mem.eql(u8, parsed.value.schema, marker.schema) or
                !std.mem.eql(u8, parsed.value.store_id, id))
            {
                return catalog.failChild(
                    diagnostic,
                    controls_path,
                    candidate_name,
                    error.ConflictingPendingMarker,
                );
            }
            const existing = catalog.openChildFile(io, controls, candidate_name, .{}) catch |e|
                return catalog.failChild(diagnostic, controls_path, candidate_name, e);
            defer existing.close(io);
            try existing.sync(io);
            return;
        },
        else => return catalog.failChild(diagnostic, controls_path, candidate_name, err),
    };
    defer file.close(io);
    const created = try file.stat(io);
    errdefer discardMarkerCandidate(io, controls, created.inode);
    const bytes = try std.json.Stringify.valueAlloc(allocator, marker, .{});
    defer allocator.free(bytes);
    try file.writeStreamingAll(io, bytes);
    try file.writeStreamingAll(io, "\n");
    try file.sync(io);
}

fn discardMarkerCandidate(io: std.Io, controls: std.Io.Dir, inode: std.Io.File.INode) void {
    const current = controls.statFile(io, candidate_name, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return,
            else => {
                std.log.warn("pending marker cleanup inspection failed: {s}", .{@errorName(err)});
                return;
            },
        };
    if (current.inode != inode or current.kind != .file) return;
    controls.deleteFile(io, candidate_name) catch |err| {
        std.log.warn("pending marker cleanup failed: {s}", .{@errorName(err)});
        return;
    };
    catalog.sync(io, controls) catch |err| {
        std.log.warn("pending marker cleanup sync failed: {s}", .{@errorName(err)});
    };
}

const MigrationScratchTest = struct {
    associations: *const workspace.Associations,
    home: []const u8,
    context: host.ContextValue,
    guard: *const Guard,

    fn acquire(self: MigrationScratchTest, io: std.Io) !migration_copy.Scratch {
        return migrationScratch(
            std.testing.allocator,
            io,
            self.associations,
            self.home,
            self.context,
            self.guard,
            null,
        );
    }
};

test "pending migration scratch owns only its declared fixed layout across retries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var target = try prepareTarget(allocator, io, &environment, options, true);
    defer target.deinit();
    var associations = try workspace.resolve(allocator, io, &environment, root);
    defer associations.deinit();
    const context = target.context.value;
    const fixture: MigrationScratchTest = .{
        .associations = &associations,
        .home = home,
        .context = context,
        .guard = &target.guard.?,
    };
    const custody = try catalog.openDirectory(io, context.store_root, false);
    defer custody.close(io);
    try custody.createDir(io, migration_copy.directory_name, .fromMode(0o700));
    try std.testing.expectError(error.UndeclaredMigrationScratch, fixture.acquire(io));
    try custody.deleteDir(io, migration_copy.directory_name);
    const scratch = try fixture.acquire(io);
    defer scratch.deinit(io);
    const controls = try controlsPath(owned, root, null, home);
    const locator = try std.fs.path.join(owned, &.{ controls, "registration.json" });
    const value = try readPendingRegistration(owned, io, &associations, home, locator);
    try std.testing.expectEqualStrings(context.store_id, value.store_id);
    try scratch.dir.writeFile(io, .{ .sub_path = "payload", .data = "partial" });
    const retry = try fixture.acquire(io);
    defer retry.deinit(io);
    try std.testing.expect(!try catalog.existsAt(io, retry.dir, "payload"));
    try scratch.dir.writeFile(io, .{ .sub_path = "foreign", .data = "retain" });
    try std.testing.expectError(error.UnknownMigrationScratch, fixture.acquire(io));
    try std.testing.expect(try catalog.existsAt(io, scratch.dir, "foreign"));
}

test "pending migration scratch declaration rejects other versions and identities" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const registration: Registration = .{
        .schema = catalog.registration_schema,
        .store_id = "id",
        .store_root = "/root",
        .workspace_root = "/workspace",
        .git_common_dir = null,
    };
    for (0..3) |field| {
        try catalog.writeJson(allocator, io, tmp.dir, migration_copy_name, MigrationCopy{
            .schema = if (field == 0) "ledger-migration-copy/v2" else migration_copy_schema,
            .store_id = if (field == 1) "foreign" else registration.store_id,
            .store_root = if (field == 2) "/foreign" else registration.store_root,
        }, 4096);
        try std.testing.expectError(
            error.InvalidMigrationCopy,
            declareMigrationCopy(allocator, io, tmp.dir, "", tmp.dir, registration, null, null),
        );
        try std.testing.expect(!try catalog.existsAt(io, tmp.dir, migration_copy.directory_name));
    }
}

test "pending migration declaration failure creates no scratch and retry reuses identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try prepareTarget(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .workspace = root },
        true,
    );
    defer target.deinit();
    var associations = try workspace.resolve(allocator, io, &environment, root);
    defer associations.deinit();
    const fixture: MigrationScratchTest = .{
        .associations = &associations,
        .home = home,
        .context = target.context.value,
        .guard = &target.guard.?,
    };
    const custody = try catalog.openDirectory(io, target.context.value.store_root, false);
    defer custody.close(io);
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
            if (std.mem.eql(u8, leaf, migration_copy_name)) return error.HardwareFailure;
        }
    }.rename;
    var injected = io;
    injected.vtable = &vtable;
    try std.testing.expectError(error.HardwareFailure, fixture.acquire(injected));
    try std.testing.expect(!try catalog.existsAt(io, custody, migration_copy.directory_name));
    const scratch = try fixture.acquire(io);
    defer scratch.deinit(io);
    const controls = try controlsPath(owned, root, null, home);
    const locator = try std.fs.path.join(owned, &.{ controls, "registration.json" });
    const registration = try readPendingRegistration(owned, io, &associations, home, locator);
    try std.testing.expectEqualStrings(target.context.value.store_id, registration.store_id);
}

test "pending target persists identity across preparation retries and does not publish catalog" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var first = try prepareTarget(allocator, io, &environment, options, true);
    const id = try allocator.dupe(u8, first.context.value.store_id);
    defer allocator.free(id);
    first.deinit();
    var second = try prepareTarget(allocator, io, &environment, options, false);
    defer second.deinit();
    try std.testing.expectEqualStrings(id, second.context.value.store_id);
    try std.testing.expect(!second.context.value.storage_mutated);
    try std.testing.expectError(
        error.UnregisteredContext,
        host.resolve(allocator, io, &environment, options),
    );
    var published = try host.registerRoot(
        allocator,
        io,
        &environment,
        options,
        second.context.value.store_root,
        id,
    );
    defer published.deinit();
    try std.testing.expect(published.value.storage_mutated);
}

test "pending target observes catalog membership without workspace aliases" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var first = try prepareTarget(allocator, io, &environment, options, true);
    const id = try allocator.dupe(u8, first.context.value.store_id);
    defer allocator.free(id);
    const custody = try allocator.dupe(u8, first.context.value.store_root);
    defer allocator.free(custody);
    try std.testing.expect(!first.context.value.cataloged);
    first.deinit();
    var published = try host.registerRoot(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .store_id = id },
        custody,
        id,
    );
    defer published.deinit();
    try std.testing.expect(published.value.cataloged);
    try std.testing.expectError(error.UnregisteredContext, host.resolve(
        allocator,
        io,
        &environment,
        options,
    ));
    for ([_]bool{ false, true }) |apply| {
        var retry = try prepareTarget(allocator, io, &environment, options, apply);
        defer retry.deinit();
        try std.testing.expectEqualStrings(id, retry.context.value.store_id);
        try std.testing.expectEqualStrings(custody, retry.context.value.store_root);
        try std.testing.expect(retry.context.value.cataloged);
        try std.testing.expect(!retry.context.value.storage_mutated);
    }
}

test "pending target refuses foreign skeleton data and retains locator identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var first = try prepareTarget(allocator, io, &environment, options, true);
    const custody = try allocator.dupe(u8, first.context.value.store_root);
    defer allocator.free(custody);
    first.deinit();
    const dir = try catalog.openDirectory(io, custody, false);
    defer dir.close(io);
    try dir.deleteFile(io, marker_name);
    try dir.writeFile(io, .{ .sub_path = ".ledger/foreign", .data = "preserve" });
    try std.testing.expectError(
        error.UnverifiedPendingControlData,
        prepareTarget(allocator, io, &environment, options, true),
    );
    try std.testing.expect(try catalog.existsAt(io, dir, ".ledger/foreign"));
}

test "pending bootstrap resumes durable locator root and control boundaries with one identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for (0..3) |boundary| {
        var tmp = try workspace.testPlainDirectory();
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root);
        const home = try std.fs.path.join(allocator, &.{ root, "home" });
        defer allocator.free(home);
        const controls_path = try controlsPath(allocator, root, null, home);
        defer allocator.free(controls_path);
        const controls = try catalog.openDirectory(io, controls_path, true);
        defer controls.close(io);
        const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        const target_path = try std.fs.path.join(allocator, &.{ home, "repos", id });
        defer allocator.free(target_path);
        try catalog.writeJson(allocator, io, controls, "registration.json", Registration{
            .schema = catalog.registration_schema,
            .store_id = id,
            .store_root = target_path,
            .workspace_root = root,
            .git_common_dir = null,
        }, 4096);
        if (boundary > 0) {
            const target = try catalog.openDirectory(io, target_path, true);
            defer target.close(io);
            if (boundary > 1) try target.createDir(io, ".ledger", .fromMode(0o700));
        }
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        const options: host.Options = .{ .catalog_root = home, .workspace = root };
        const before = try catalog.readBytes(allocator, io, controls, "registration.json", 4096);
        defer allocator.free(before);
        try std.testing.expectError(error.PendingInitializationRequiresPreparation, prepareTarget(
            allocator,
            io,
            &environment,
            options,
            false,
        ));
        var resumed = try prepareTarget(allocator, io, &environment, options, true);
        defer resumed.deinit();
        try std.testing.expectEqualStrings(id, resumed.context.value.store_id);
        const after = try catalog.readBytes(allocator, io, controls, "registration.json", 4096);
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "pending matching marker candidate keeps its inode and malformed candidate survives failure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try tmp.dir.writeFile(io, .{ .sub_path = candidate_name, .data = "{partial" });
    if (prepareMarker(allocator, io, tmp.dir, "", id, null)) |_| {
        return error.TestExpectedError;
    } else |_| {}
    const retained_bytes = try catalog.readBytes(allocator, io, tmp.dir, candidate_name, 4096);
    defer allocator.free(retained_bytes);
    try std.testing.expectEqualStrings("{partial", retained_bytes);
    try tmp.dir.deleteFile(io, candidate_name);
    try catalog.writeJson(allocator, io, tmp.dir, candidate_name, Marker{
        .schema = "ledger-storage-root/v1",
        .store_id = id,
    }, 4096);
    const before = try tmp.dir.statFile(io, candidate_name, .{ .follow_symlinks = false });
    try prepareMarker(allocator, io, tmp.dir, "", id, null);
    try tmp.dir.renamePreserve(candidate_name, tmp.dir, marker_name, io);
    const after = try tmp.dir.statFile(io, marker_name, .{ .follow_symlinks = false });
    try std.testing.expectEqual(before.inode, after.inode);
}

test "pending identity prevents replacement initialization without holding catalog custody" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    const other = try std.fs.path.join(allocator, &.{ root, "other" });
    defer allocator.free(other);
    try tmp.dir.createDir(io, "other", .fromMode(0o700));
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var pending = try prepareTarget(allocator, io, &environment, options, true);
    defer pending.deinit();
    try std.testing.expectError(error.PendingInitializationRequiresPreparation, host.initialize(
        allocator,
        io,
        &environment,
        options,
    ));
    var unrelated = try host.initialize(
        allocator,
        io,
        &environment,
        .{ .catalog_root = home, .workspace = other },
    );
    defer unrelated.deinit();
    try std.testing.expect(!std.mem.eql(
        u8,
        pending.context.value.store_id,
        unrelated.value.store_id,
    ));
    var resumed = try prepareTarget(allocator, io, &environment, options, false);
    defer resumed.deinit();
    try std.testing.expectEqualStrings(
        pending.context.value.store_id,
        resumed.context.value.store_id,
    );
    var selected = try catalog.read(allocator, io, home);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 1), selected.value.stores.map.count());
    try std.testing.expect(!selected.value.stores.map.contains(pending.context.value.store_id));
}

const CatalogPublicationInterleaving = struct {
    var active: ?*CatalogPublicationInterleaving = null;

    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: host.Options,
    ready: std.Io.Event = .unset,
    worker: ?std.Thread = null,
    failure: ?anyerror = null,
    store_id: [32]u8 = undefined,
    waited_for_catalog: bool = false,

    fn prepare(self: *CatalogPublicationInterleaving) void {
        defer self.ready.set(self.io);
        var vtable = self.io.vtable.*;
        vtable.fileTryLock = waitForCatalog;
        var injected = self.io;
        injected.vtable = &vtable;
        var target = prepareTarget(
            std.heap.page_allocator,
            injected,
            self.environment,
            self.options,
            true,
        ) catch |err| {
            self.failure = err;
            return;
        };
        defer target.deinit();
        @memcpy(&self.store_id, target.context.value.store_id);
    }

    fn waitForCatalog(
        userdata: ?*anyopaque,
        file: std.Io.File,
        mode: std.Io.File.Lock,
    ) std.Io.File.LockError!bool {
        const self = active.?;
        const acquired = try self.io.vtable.fileTryLock(userdata, file, mode);
        if (!acquired) {
            self.waited_for_catalog = true;
            self.ready.set(self.io);
        }
        return acquired;
    }

    fn rename(
        userdata: ?*anyopaque,
        old_dir: std.Io.Dir,
        old_name: []const u8,
        new_dir: std.Io.Dir,
        new_name: []const u8,
    ) std.Io.Dir.RenameError!void {
        const self = active.?;
        try self.io.vtable.dirRename(userdata, old_dir, old_name, new_dir, new_name);
        if (self.worker == null and std.mem.eql(u8, new_name, marker_name)) {
            self.worker = std.Thread.spawn(.{}, prepare, .{self}) catch |err| {
                std.debug.panic("catalog interleaving worker failed: {s}", .{@errorName(err)});
            };
            self.ready.waitUncancelable(self.io);
        }
    }
};

test "pending target waits for catalog publication and reuses its initialized identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var interleaving: CatalogPublicationInterleaving = .{
        .io = io,
        .environment = &environment,
        .options = options,
    };
    CatalogPublicationInterleaving.active = &interleaving;
    defer CatalogPublicationInterleaving.active = null;
    defer if (interleaving.worker) |worker| worker.join();
    var vtable = io.vtable.*;
    vtable.dirRename = CatalogPublicationInterleaving.rename;
    var injected = io;
    injected.vtable = &vtable;
    var initialized = try host.initialize(allocator, injected, &environment, options);
    defer initialized.deinit();
    const worker = interleaving.worker orelse return error.TestExpectedWorker;
    worker.join();
    interleaving.worker = null;
    if (interleaving.failure) |err| return err;
    try std.testing.expect(interleaving.waited_for_catalog);
    try std.testing.expectEqualStrings(initialized.value.store_id, &interleaving.store_id);
    var selected = try catalog.read(allocator, io, home);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 1), selected.value.stores.map.count());
}

const PendingSyncFault = struct {
    const Kind = enum { registration, marker };
    var kind: Kind = .registration;
    var renamed = false;
    var fail = true;
    var reached = false;
    var calls: usize = 0;
    var mask: u8 = 0;
    var last_file: ?std.Io.File = null;
    var last_bit: u8 = 0;
    var root: []const u8 = "";
    var controls: []const u8 = "";
    var fail_bit: u8 = 0;

    fn install(vtable: *std.Io.VTable, selected: Kind, failing: bool) void {
        kind = selected;
        renamed = false;
        fail = failing;
        reached = false;
        calls = 0;
        mask = 0;
        fail_bit = 0;
        last_file = null;
        last_bit = 0;
        vtable.dirRename = rename;
        vtable.dirRenamePreserve = renamePreserve;
        vtable.dirOpenFile = open;
        vtable.fileSync = sync;
    }

    fn rename(
        userdata: ?*anyopaque,
        from: std.Io.Dir,
        name: []const u8,
        to: std.Io.Dir,
        leaf: []const u8,
    ) std.Io.Dir.RenameError!void {
        try std.testing.io.vtable.dirRename(userdata, from, name, to, leaf);
        if (kind == .registration and std.mem.eql(u8, leaf, "registration.json")) renamed = true;
    }

    fn renamePreserve(
        userdata: ?*anyopaque,
        from: std.Io.Dir,
        name: []const u8,
        to: std.Io.Dir,
        leaf: []const u8,
    ) std.Io.Dir.RenamePreserveError!void {
        try std.testing.io.vtable.dirRenamePreserve(userdata, from, name, to, leaf);
        if (kind == .marker and std.mem.eql(u8, leaf, marker_name)) renamed = true;
    }

    fn open(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        name: []const u8,
        options: std.Io.Dir.OpenFileOptions,
    ) std.Io.File.OpenError!std.Io.File {
        const file = try std.testing.io.vtable.dirOpenFile(userdata, dir, name, options);
        last_file = file;
        last_bit = 0;
        if (std.mem.eql(u8, name, "registration.json")) last_bit = 1;
        if (std.mem.eql(u8, name, marker_name)) last_bit = 2;
        if (root.len == 0 or !std.mem.eql(u8, name, ".")) return file;
        const path = dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator) catch |err| {
            std.debug.panic("pending sync probe directory: {s}", .{@errorName(err)});
        };
        defer std.testing.allocator.free(path);
        if (std.mem.eql(u8, std.fs.path.basename(path), ".ledger")) last_bit = 4;
        if (std.mem.eql(u8, path, root)) last_bit = 8;
        if (std.mem.eql(u8, path, std.fs.path.dirname(root).?)) last_bit = 16;
        if (std.mem.eql(u8, path, controls)) last_bit = 32;
        const home = std.fs.path.dirname(std.fs.path.dirname(root).?).?;
        if (std.mem.eql(u8, path, home)) last_bit = 64;
        return file;
    }

    fn sync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        calls += 1;
        if (fail and renamed and (fail_bit == 0 or last_bit == fail_bit)) {
            reached = true;
            return error.InputOutput;
        }
        if (last_file != null and last_file.?.handle == file.handle) mask |= last_bit;
        return std.testing.io.vtable.fileSync(userdata, file);
    }
};

test "pending apply retries durability after locator and marker rename while inspect never syncs" {
    for (std.enums.values(PendingSyncFault.Kind)) |kind| try testPendingSyncRetry(kind);
}

fn testPendingSyncRetry(kind: PendingSyncFault.Kind) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var vtable = io.vtable.*;
    PendingSyncFault.root = "";
    PendingSyncFault.install(&vtable, kind, true);
    var injected = io;
    injected.vtable = &vtable;
    try std.testing.expectError(error.InputOutput, prepareTarget(
        allocator,
        injected,
        &environment,
        options,
        true,
    ));
    try std.testing.expect(PendingSyncFault.reached);
    var associations = try workspace.resolve(allocator, io, &environment, root);
    defer associations.deinit();
    const controls = try controlsPath(owned, root, null, home);
    const path = try std.fs.path.join(owned, &.{ controls, "registration.json" });
    const registration = try readPendingRegistration(owned, io, &associations, home, path);
    const before = try catalog.readJson(std.json.Value, owned, io, path, 4096);
    try std.testing.expectEqual(@as(usize, 5), before.value.object.count());
    PendingSyncFault.install(&vtable, kind, false);
    if (prepareTarget(allocator, injected, &environment, options, false)) |value| {
        var observed = value;
        observed.deinit();
        try std.testing.expectEqual(PendingSyncFault.Kind.marker, kind);
    } else |err| {
        try std.testing.expectEqual(error.PendingInitializationRequiresPreparation, err);
        try std.testing.expectEqual(PendingSyncFault.Kind.registration, kind);
    }
    try std.testing.expectEqual(@as(usize, 0), PendingSyncFault.calls);
    PendingSyncFault.root = registration.store_root;
    PendingSyncFault.controls = controls;
    PendingSyncFault.install(&vtable, kind, false);
    var retry = try prepareTarget(allocator, injected, &environment, options, true);
    defer retry.deinit();
    try std.testing.expectEqualStrings(registration.store_id, retry.context.value.store_id);
    try std.testing.expectEqualStrings(registration.store_root, retry.context.value.store_root);
    try std.testing.expectEqual(@as(u8, 127), PendingSyncFault.mask);
    var selected = try catalog.read(allocator, io, home);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 0), selected.value.stores.map.count());
    PendingSyncFault.root = "";
}

test "registration preserves pending identity and completes marker durability before association" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var target = try prepareTarget(allocator, io, &environment, options, true);
    defer target.deinit();
    const selected = target.context.value;
    var other = try host.initialize(allocator, io, &environment, .{ .catalog_root = home });
    defer other.deinit();
    try std.testing.expectError(error.PendingCustodyConflictsWithCatalog, host.registerRoot(
        allocator,
        io,
        &environment,
        options,
        other.value.store_root,
        other.value.store_id,
    ));
    const before = try catalog.readBytes(owned, io, tmp.dir, "home/catalog.json", 65536);
    var vtable = io.vtable.*;
    PendingSyncFault.root = selected.store_root;
    PendingSyncFault.controls = try controlsPath(owned, root, null, home);
    defer PendingSyncFault.root = "";
    PendingSyncFault.install(&vtable, .marker, true);
    PendingSyncFault.renamed = true;
    PendingSyncFault.fail_bit = 2;
    var injected = io;
    injected.vtable = &vtable;
    try std.testing.expectError(error.InputOutput, host.registerRoot(
        allocator,
        injected,
        &environment,
        options,
        selected.store_root,
        selected.store_id,
    ));
    try std.testing.expect(PendingSyncFault.reached);
    const after = try catalog.readBytes(owned, io, tmp.dir, "home/catalog.json", 65536);
    try std.testing.expectEqualStrings(before, after);
    PendingSyncFault.install(&vtable, .marker, false);
    var registered = try host.registerRoot(
        allocator,
        injected,
        &environment,
        options,
        selected.store_root,
        selected.store_id,
    );
    defer registered.deinit();
    try std.testing.expectEqual(@as(u8, 127), PendingSyncFault.mask);
    try std.testing.expectEqualStrings(selected.store_id, registered.value.store_id);
    var resolved = try host.resolve(allocator, io, &environment, options);
    defer resolved.deinit();
    try std.testing.expectEqualStrings(selected.store_id, resolved.value.store_id);
}
const ReservationContender = struct {
    threadlocal var active: ?*ReservationContender = null;

    io: std.Io,
    home: []const u8,
    path: []const u8,
    contended: std.Io.Event = .unset,
    failure: ?anyerror = null,

    fn run(self: *ReservationContender) void {
        active = self;
        defer active = null;
        var vtable = self.io.vtable.*;
        vtable.fileTryLock = observeLock;
        var injected = self.io;
        injected.vtable = &vtable;
        reserveControls(injected, self.home, self.path) catch |err| {
            self.failure = err;
        };
    }

    fn observeLock(
        userdata: ?*anyopaque,
        file: std.Io.File,
        mode: std.Io.File.Lock,
    ) std.Io.File.LockError!bool {
        const self = active.?;
        const acquired = try self.io.vtable.fileTryLock(userdata, file, mode);
        if (!acquired) self.contended.set(self.io);
        return acquired;
    }
};

fn runReservationContenders(contenders: *[2]ReservationContender) !void {
    const io = contenders[0].io;
    var lock: ?catalog.Lock = try catalog.Lock.acquire(io, contenders[0].home);
    var workers: [2]?std.Thread = .{ null, null };
    defer {
        if (lock) |*held| held.deinit();
        for (workers) |worker| if (worker) |thread| thread.join();
    }
    for (contenders, &workers) |*contender, *worker| {
        worker.* = try std.Thread.spawn(.{}, ReservationContender.run, .{contender});
    }
    for (contenders) |*contender| {
        try contender.contended.waitTimeout(io, .{ .duration = .{
            .raw = .fromSeconds(5),
            .clock = .awake,
        } });
    }
    lock.?.deinit();
    lock = null;
    for (&workers) |*worker| {
        worker.*.?.join();
        worker.* = null;
    }
}

fn preparationChildCount(io: std.Io, dir: std.Io.Dir) !usize {
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(io) != null) count += 1;
    return count;
}

test "pending reservations serialize the last slot and reuse existing controls at capacity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const parent = try std.fs.path.join(owned, &.{ home, "preparations" });
    const preparations = try catalog.openDirectory(io, parent, true);
    defer preparations.close(io);
    for (0..max_sources - 3) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "reserved-{d}", .{index});
        try preparations.createDir(io, name, .fromMode(0o700));
    }
    try preparations.writeFile(io, .{ .sub_path = "file", .data = "preserve" });
    try preparations.symLink(io, root, "link", .{});
    try std.testing.expectEqual(max_sources - 1, try preparationChildCount(io, preparations));
    const first = try std.fs.path.join(owned, &.{ parent, "first" });
    const second = try std.fs.path.join(owned, &.{ parent, "second" });
    var contenders: [2]ReservationContender = .{
        .{ .io = io, .home = home, .path = first },
        .{ .io = io, .home = home, .path = second },
    };
    try runReservationContenders(&contenders);
    const winner: usize = if (contenders[0].failure == null) 0 else 1;
    try std.testing.expectEqual(@as(?anyerror, null), contenders[winner].failure);
    try std.testing.expectEqual(
        @as(?anyerror, error.PendingCustodyDiscoveryBoundExceeded),
        contenders[1 - winner].failure,
    );
    try std.testing.expectEqual(max_sources, try preparationChildCount(io, preparations));
    const winning_path = contenders[winner].path;
    try reserveControls(io, home, winning_path);
    contenders = .{
        .{ .io = io, .home = home, .path = winning_path },
        .{ .io = io, .home = home, .path = winning_path },
    };
    try runReservationContenders(&contenders);
    for (contenders) |contender| {
        try std.testing.expectEqual(@as(?anyerror, null), contender.failure);
    }
    try std.testing.expectError(
        error.NotDir,
        reserveControls(io, home, try std.fs.path.join(owned, &.{ parent, "file" })),
    );
    try std.testing.expectError(
        error.SymlinkComponent,
        reserveControls(io, home, try std.fs.path.join(owned, &.{ parent, "link" })),
    );
    try std.testing.expectEqual(max_sources, try preparationChildCount(io, preparations));
    const bytes = try catalog.readBytes(owned, io, preparations, "file", 64);
    try std.testing.expectEqualStrings("preserve", bytes);
    const link = try preparations.statFile(io, "link", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, link.kind);
}

const PreparationParentSyncFault = struct {
    var active: ?*PreparationParentSyncFault = null;

    parent: []const u8,
    controls: []const u8,
    parent_file: ?std.Io.File = null,
    fail: bool = true,
    reached: bool = false,
    synced: bool = false,
    published: bool = false,
    published_before_sync: bool = false,

    fn open(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        name: []const u8,
        options: std.Io.Dir.OpenFileOptions,
    ) std.Io.File.OpenError!std.Io.File {
        const io = std.testing.io;
        const file = try io.vtable.dirOpenFile(userdata, dir, name, options);
        const self = active.?;
        self.parent_file = null;
        if (!std.mem.eql(u8, name, ".")) return file;
        const path = dir.realPathFileAlloc(io, ".", std.testing.allocator) catch |err| {
            std.debug.panic("preparation parent sync probe: {s}", .{@errorName(err)});
        };
        defer std.testing.allocator.free(path);
        if (std.mem.eql(u8, path, self.parent)) self.parent_file = file;
        return file;
    }

    fn sync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        const self = active.?;
        const parent = if (self.parent_file) |opened| opened.handle == file.handle else false;
        if (parent) {
            const visible = catalog.exists(std.testing.io, self.controls) catch |err| {
                std.debug.panic("preparation visibility probe: {s}", .{@errorName(err)});
            };
            if (visible and self.fail) {
                self.reached = true;
                return error.InputOutput;
            }
        }
        try std.testing.io.vtable.fileSync(userdata, file);
        if (parent) self.synced = true;
    }

    fn rename(
        userdata: ?*anyopaque,
        from: std.Io.Dir,
        name: []const u8,
        to: std.Io.Dir,
        leaf: []const u8,
    ) std.Io.Dir.RenameError!void {
        const self = active.?;
        try std.testing.io.vtable.dirRename(userdata, from, name, to, leaf);
        if (std.mem.eql(u8, leaf, "registration.json")) {
            self.published = true;
            self.published_before_sync = !self.synced;
        }
    }
};

const PreparationSyncRoute = enum { prepare, target, locked };

fn applyPreparationSyncRoute(
    route: PreparationSyncRoute,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: host.Options,
    associations: *const workspace.Associations,
    controls: []const u8,
) !void {
    const allocator = std.testing.allocator;
    switch (route) {
        .prepare => {
            var target = try prepareTarget(allocator, io, environment, options, true);
            target.deinit();
        },
        .target => {
            var target = try pendingTarget(
                allocator,
                io,
                associations,
                options.catalog_root,
                controls,
                true,
            );
            target.deinit();
        },
        .locked => {
            var lock = try catalog.Lock.acquire(io, options.catalog_root);
            defer lock.deinit();
            var target = try pendingTargetLocked(
                allocator,
                io,
                associations,
                options.catalog_root,
                controls,
                &lock,
            );
            target.deinit();
        },
    }
}

fn testPreparationParentSyncRetry(route: PreparationSyncRoute) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const parent = try std.fs.path.join(owned, &.{ home, "preparations" });
    const controls = try controlsPath(owned, root, null, home);
    const registration = try std.fs.path.join(owned, &.{ controls, "registration.json" });
    const guard = try std.fs.path.join(owned, &.{ controls, "ledger-store.lock" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var associations = try workspace.resolve(allocator, io, &environment, root);
    defer associations.deinit();
    const options: host.Options = .{ .catalog_root = home, .workspace = root };
    var fault: PreparationParentSyncFault = .{ .parent = parent, .controls = controls };
    PreparationParentSyncFault.active = &fault;
    defer PreparationParentSyncFault.active = null;
    var vtable = io.vtable.*;
    vtable.dirOpenFile = PreparationParentSyncFault.open;
    vtable.fileSync = PreparationParentSyncFault.sync;
    vtable.dirRename = PreparationParentSyncFault.rename;
    var injected = io;
    injected.vtable = &vtable;
    try std.testing.expectError(error.InputOutput, applyPreparationSyncRoute(
        route,
        injected,
        &environment,
        options,
        &associations,
        controls,
    ));
    try std.testing.expect(fault.reached);
    try std.testing.expect(!fault.published);
    try std.testing.expect(try catalog.exists(io, controls));
    try std.testing.expect(!try catalog.exists(io, registration));
    try std.testing.expect(!try catalog.exists(io, guard));
    fault = .{ .parent = parent, .controls = controls, .fail = false };
    try applyPreparationSyncRoute(route, injected, &environment, options, &associations, controls);
    try std.testing.expect(fault.synced);
    try std.testing.expect(fault.published);
    try std.testing.expect(!fault.published_before_sync);
    try std.testing.expect(try catalog.exists(io, registration));
    var selected = try catalog.read(allocator, io, home);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 0), selected.value.stores.map.count());
}

test "pending registration retries preparations parent sync before publication across routes" {
    for (std.enums.values(PreparationSyncRoute)) |route| try testPreparationParentSyncRetry(route);
}

test "custody and preparation scans ignore regular .DS_Store files including at capacity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const repo_a = try std.fs.path.join(owned, &.{ root, "repo-a" });
    const repo_b = try std.fs.path.join(owned, &.{ root, "repo-b" });
    try tmp.dir.createDirPath(io, "home/repos");
    try tmp.dir.createDirPath(io, "home/preparations");
    try tmp.dir.createDir(io, "repo-a", .default_dir);
    try tmp.dir.createDir(io, "repo-b", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/repos/.DS_Store", .data = "finder\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/preparations/.DS_Store", .data = "finder\n" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var diagnostic = catalog.Diagnostic.init(allocator);
    defer diagnostic.deinit();
    var first = try host.initializeObserved(allocator, io, &environment, .{
        .catalog_root = home,
        .workspace = repo_a,
    }, &diagnostic);
    defer first.deinit();
    var second = try host.initializeObserved(allocator, io, &environment, .{
        .catalog_root = home,
        .workspace = repo_b,
    }, &diagnostic);
    defer second.deinit();
    var listed = try host.listObserved(allocator, io, home, &diagnostic);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 2), listed.value.stores.len);
    const preps = try tmp.dir.openDir(io, "home/preparations", .{});
    defer preps.close(io);
    for (0..max_sources - 1) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "slot-{d}", .{index});
        try preps.createDir(io, name, .fromMode(0o700));
    }
    const last_slot = try std.fs.path.join(owned, &.{ home, "preparations", "last-slot" });
    try reserveControlsObserved(io, home, last_slot, &diagnostic);
    const overflow = try std.fs.path.join(owned, &.{ home, "preparations", "overflow-slot" });
    try std.testing.expectError(
        error.PendingCustodyDiscoveryBoundExceeded,
        reserveControlsObserved(io, home, overflow, &diagnostic),
    );
    const preps_path = try std.fs.path.join(owned, &.{ home, "preparations" });
    try std.testing.expectEqualStrings(preps_path, diagnostic.path.?);
    try std.testing.expectEqual(@as(?u64, max_sources), diagnostic.limit);
}

test "custody scans reject non-regular .DS_Store, stray files, and orphans with diagnostics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const repo = try std.fs.path.join(owned, &.{ root, "repo" });
    try tmp.dir.createDirPath(io, "home/repos");
    try tmp.dir.createDirPath(io, "home/preparations");
    try tmp.dir.createDir(io, "repo", .default_dir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var diagnostic = catalog.Diagnostic.init(allocator);
    defer diagnostic.deinit();
    const opts: host.Options = .{ .catalog_root = home, .workspace = repo };
    try tmp.dir.symLink(io, root, "home/repos/.DS_Store", .{});
    try std.testing.expectError(
        error.SymlinkComponent,
        host.initializeObserved(allocator, io, &environment, opts, &diagnostic),
    );
    const repos_ds = try std.fs.path.join(owned, &.{ home, "repos", ".DS_Store" });
    try std.testing.expectEqualStrings(repos_ds, diagnostic.path.?);
    try tmp.dir.deleteFile(io, "home/repos/.DS_Store");
    try tmp.dir.createDir(io, "home/repos/.DS_Store", .default_dir);
    try std.testing.expectError(
        error.ExistingCustodyWithoutCatalog,
        host.initializeObserved(allocator, io, &environment, opts, &diagnostic),
    );
    try std.testing.expectEqualStrings(repos_ds, diagnostic.path.?);
    try tmp.dir.deleteDir(io, "home/repos/.DS_Store");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/repos/.DS_Store", .data = "finder\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/repos/stray.txt", .data = "unexpected\n" });
    try std.testing.expectError(
        error.ExistingCustodyWithoutCatalog,
        host.initializeObserved(allocator, io, &environment, opts, &diagnostic),
    );
    const stray = try std.fs.path.join(owned, &.{ home, "repos", "stray.txt" });
    try std.testing.expectEqualStrings(stray, diagnostic.path.?);
    try tmp.dir.deleteFile(io, "home/repos/stray.txt");
    try tmp.dir.symLink(io, root, "home/preparations/.DS_Store", .{});
    try std.testing.expectError(
        error.SymlinkComponent,
        host.listObserved(allocator, io, home, &diagnostic),
    );
    const preps_ds = try std.fs.path.join(owned, &.{ home, "preparations", ".DS_Store" });
    try std.testing.expectEqualStrings(preps_ds, diagnostic.path.?);
}

test "pending skeleton, readById, and Guard classify symlinks with diagnostic paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const repo = try std.fs.path.join(owned, &.{ root, "repo" });
    try tmp.dir.createDir(io, "repo", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.lock", .data = "" });
    try tmp.dir.symLink(io, "outside.lock", "ledger-store.lock", .{});
    const bad_lock = try std.fs.path.join(owned, &.{ root, "ledger-store.lock" });
    var diagnostic = catalog.Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(
        error.SymlinkComponent,
        Guard.acquireObserved(io, bad_lock, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_lock, diagnostic.path.?);
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const controls = try controlsPath(owned, repo, null, home);
    const controls_dir = try catalog.openDirectory(io, controls, true);
    defer controls_dir.close(io);
    const store_root = try std.fs.path.join(owned, &.{ home, "repos", id });
    try catalog.writeJson(owned, io, controls_dir, "registration.json", Registration{
        .schema = catalog.registration_schema,
        .store_id = id,
        .store_root = store_root,
        .workspace_root = repo,
        .git_common_dir = null,
    }, 4096);
    const store_dir = try catalog.openDirectory(io, store_root, true);
    defer store_dir.close(io);
    try store_dir.symLink(io, root, ".ledger", .{ .is_directory = true });
    const bad_control = try std.fs.path.join(owned, &.{ store_root, ".ledger" });
    try std.testing.expectError(
        error.SymlinkComponent,
        host.listObserved(allocator, io, home, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_control, diagnostic.path.?);
    try std.testing.expectError(
        error.SymlinkComponent,
        readByIdObserved(allocator, io, home, id, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_control, diagnostic.path.?);
}

test "pending registration validation and marker symlink report diagnostic paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", owned);
    const home = try std.fs.path.join(owned, &.{ root, "home" });
    const repo = try std.fs.path.join(owned, &.{ root, "repo" });
    try tmp.dir.createDir(io, "repo", .default_dir);
    const bad_dir = try std.fs.path.join(owned, &.{ home, "preparations", "displaced" });
    const bad_dir_handle = try catalog.openDirectory(io, bad_dir, true);
    defer bad_dir_handle.close(io);
    try bad_dir_handle.writeFile(io, .{ .sub_path = "registration.json", .data = "{broken" });
    const bad_locator = try std.fs.path.join(owned, &.{ bad_dir, "registration.json" });
    var diagnostic = catalog.Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(
        error.SyntaxError,
        host.listObserved(allocator, io, home, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_locator, diagnostic.path.?);
    try bad_dir_handle.deleteFile(io, "registration.json");
    const preps_path = try std.fs.path.join(owned, &.{ home, "preparations" });
    const preps = try catalog.openDirectory(io, preps_path, false);
    defer preps.close(io);
    try preps.deleteDir(io, "displaced");
    const controls = try controlsPath(owned, repo, null, home);
    const controls_dir = try catalog.openDirectory(io, controls, true);
    defer controls_dir.close(io);
    const id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const store_root = try std.fs.path.join(owned, &.{ home, "repos", id });
    try catalog.writeJson(owned, io, controls_dir, "registration.json", Registration{
        .schema = catalog.registration_schema,
        .store_id = id,
        .store_root = store_root,
        .workspace_root = repo,
        .git_common_dir = null,
    }, 4096);
    try controls_dir.symLink(io, "/missing/target", candidate_name, .{});
    const bad_marker = try std.fs.path.join(owned, &.{ controls, candidate_name });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try std.testing.expectError(
        error.SymlinkComponent,
        prepareTargetObserved(
            allocator,
            io,
            &environment,
            .{ .catalog_root = home, .workspace = repo },
            true,
            &diagnostic,
        ),
    );
    try std.testing.expectEqualStrings(bad_marker, diagnostic.path.?);
}
