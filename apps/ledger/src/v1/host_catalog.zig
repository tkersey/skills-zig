const std = @import("std");
const durable_store = @import("durable_store");
const storage_root = @import("storage_root");

pub const filename = "catalog.json";
pub const schema = "ledger-personal-catalog/v1";
pub const registration_name = "ledger-store.json";
pub const registration_schema = "ledger-repository-registration/v1";
pub const max_catalog_bytes = 1048576;

pub const Document = struct {
    schema: []const u8,
    stores: std.json.ArrayHashMap([]const u8),
    aliases: std.json.ArrayHashMap([]const u8),
    workspace_identities: std.json.ArrayHashMap(?[]const u8) = .{},
};

pub const Diagnostic = struct {
    allocator: std.mem.Allocator,
    path: ?[]const u8 = null,
    observed: ?u64 = null,
    limit: ?u64 = null,

    pub const Payload = struct {
        path: ?[]const u8 = null,
        observed: ?u64 = null,
        limit: ?u64 = null,

        pub fn jsonStringify(self: Payload, jws: anytype) !void {
            try jws.beginObject();
            if (self.path) |value| {
                try jws.objectField("path");
                try jws.write(value);
            }
            if (self.observed) |value| {
                try jws.objectField("observed");
                try jws.write(value);
            }
            if (self.limit) |value| {
                try jws.objectField("limit");
                try jws.write(value);
            }
            try jws.endObject();
        }
    };

    pub fn init(allocator: std.mem.Allocator) Diagnostic {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostic) void {
        if (self.path) |value| self.allocator.free(value);
        self.path = null;
        self.observed = null;
        self.limit = null;
    }

    pub fn populated(self: Diagnostic) bool {
        return self.path != null or self.observed != null or self.limit != null;
    }

    pub fn payload(self: Diagnostic) Payload {
        return .{ .path = self.path, .observed = self.observed, .limit = self.limit };
    }
};

pub fn clearDiagnostic(diagnostic: ?*Diagnostic) void {
    if (diagnostic) |value| value.deinit();
}

pub fn failPath(
    diagnostic: ?*Diagnostic,
    path: []const u8,
    err: anyerror,
) anyerror {
    const value = diagnostic orelse return err;
    const copied = value.allocator.dupe(u8, path) catch return error.OutOfMemory;
    value.deinit();
    value.path = copied;
    return err;
}

pub fn failChild(
    diagnostic: ?*Diagnostic,
    parent_path: ?[]const u8,
    name: []const u8,
    err: anyerror,
) anyerror {
    const value = diagnostic orelse return err;
    const dir_path = parent_path orelse return err;
    const joined = std.fs.path.join(value.allocator, &.{ dir_path, name }) catch
        return error.OutOfMemory;
    defer value.allocator.free(joined);
    return failPath(diagnostic, joined, err);
}

pub fn failDefinitionError(
    diagnostic: ?*Diagnostic,
    path: []const u8,
    err: anyerror,
) anyerror {
    const mapped = switch (err) {
        error.SymlinkDefinitionPath, error.SymLinkLoop => error.SymlinkComponent,
        else => err,
    };
    return failPath(diagnostic, path, mapped);
}

pub fn checkDefinitionPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    diagnostic: ?*Diagnostic,
) !void {
    const checked = if (std.fs.path.isAbsolute(path))
        try allocator.dupe(u8, path)
    else blk: {
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
        defer allocator.free(cwd);
        break :blk try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd, path });
    };
    defer allocator.free(checked);
    try noSymlinksObserved(io, checked, diagnostic);
    const resolved = try std.fs.path.resolve(allocator, &.{checked});
    defer allocator.free(resolved);
    if (!std.mem.eql(u8, resolved, checked)) {
        try noSymlinksObserved(io, resolved, diagnostic);
    }
}

pub fn failBound(
    diagnostic: ?*Diagnostic,
    path: []const u8,
    observed: ?u64,
    limit: u64,
    err: anyerror,
) anyerror {
    const value = diagnostic orelse return err;
    const copied = value.allocator.dupe(u8, path) catch return error.OutOfMemory;
    value.deinit();
    value.path = copied;
    value.observed = observed;
    value.limit = limit;
    return err;
}

pub fn empty() Document {
    return .{ .schema = schema, .stores = .{}, .aliases = .{} };
}

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    value: Document,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn containsStoreRoot(
        self: *const Catalog,
        allocator: std.mem.Allocator,
        io: std.Io,
        store_id: []const u8,
        root: []const u8,
    ) !bool {
        return self.containsStoreRootObserved(allocator, io, store_id, root, null);
    }

    pub fn containsStoreRootObserved(
        self: *const Catalog,
        allocator: std.mem.Allocator,
        io: std.Io,
        store_id: []const u8,
        root: []const u8,
        diagnostic: ?*Diagnostic,
    ) !bool {
        clearDiagnostic(diagnostic);
        const registered = self.value.stores.map.get(store_id) orelse return false;
        if (std.mem.eql(u8, registered, root)) return true;
        const selected_control = try checkedRootObserved(allocator, io, root, store_id, diagnostic);
        defer selected_control.close(io);
        const registered_control = try checkedRootObserved(
            allocator,
            io,
            registered,
            store_id,
            diagnostic,
        );
        defer registered_control.close(io);
        const selected_path = std.Io.Dir.cwd().realPathFileAlloc(io, root, allocator) catch |err|
            return failPath(diagnostic, root, err);
        defer allocator.free(selected_path);
        const registered_path = std.Io.Dir.cwd().realPathFileAlloc(
            io,
            registered,
            allocator,
        ) catch |err| return failPath(diagnostic, registered, err);
        defer allocator.free(registered_path);
        return std.mem.eql(u8, selected_path, registered_path);
    }

    pub fn associate(self: *Catalog, aliases: []const []const u8, store_id: []const u8) !bool {
        var changed = false;
        for (aliases) |alias| {
            if (self.value.aliases.map.get(alias)) |existing| {
                if (!std.mem.eql(u8, existing, store_id))
                    return error.ConflictingWorkspaceAssociations;
            }
        }
        const allocator = self.arena.allocator();
        const common = commonAlias(aliases);
        for (aliases) |alias| {
            if (!self.value.aliases.map.contains(alias)) {
                try self.value.aliases.map.put(
                    allocator,
                    try allocator.dupe(u8, alias),
                    try allocator.dupe(u8, store_id),
                );
                changed = true;
            }
            if (std.mem.startsWith(u8, alias, "workspace:")) {
                const existing = self.value.workspace_identities.map.getEntry(alias);
                if (existing == null or !optionalEqual(existing.?.value_ptr.*, common)) {
                    try self.value.workspace_identities.map.put(
                        allocator,
                        try allocator.dupe(u8, alias),
                        if (common) |path| try allocator.dupe(u8, path) else null,
                    );
                    changed = true;
                }
            }
        }
        return changed;
    }

    pub fn register(self: *Catalog, store_id: []const u8, root: []const u8) !bool {
        try validStoreId(store_id);
        if (!std.fs.path.isAbsolute(root)) return error.StorageRootNotAbsolute;
        if (self.value.stores.map.get(store_id)) |existing| {
            if (!std.mem.eql(u8, existing, root)) return error.StoreAlreadyCatalogedAtAnotherRoot;
            return false;
        }
        const allocator = self.arena.allocator();
        try self.value.stores.map.put(
            allocator,
            try allocator.dupe(u8, store_id),
            try allocator.dupe(u8, root),
        );
        return true;
    }

    pub fn select(
        self: *const Catalog,
        aliases: []const []const u8,
        store_id: ?[]const u8,
        attach: bool,
    ) !?[]const u8 {
        if (store_id) |id| {
            try validStoreId(id);
            if (!self.value.stores.map.contains(id)) return error.SelectedStoreNotCataloged;
        }
        var associated: ?[]const u8 = null;
        var workspace_id: ?[]const u8 = null;
        for (aliases) |alias| {
            if (self.value.aliases.map.get(alias)) |id| {
                if (associated) |previous| {
                    if (!std.mem.eql(u8, previous, id))
                        return error.ConflictingWorkspaceAssociations;
                }
                if (store_id) |explicit| {
                    if (!std.mem.eql(u8, explicit, id))
                        return error.ConflictingWorkspaceAssociations;
                }
                associated = id;
                if (std.mem.startsWith(u8, alias, "workspace:")) workspace_id = id;
            }
        }
        if (!attach) {
            if (workspace_id) |id| {
                for (aliases) |alias| {
                    if (std.mem.startsWith(u8, alias, "git-common-dir:") and
                        !optionalEqual(
                            self.value.aliases.map.get(alias),
                            id,
                        )) return error.UnregisteredGitCommonDirectory;
                }
            }
        }
        const live_common = commonAlias(aliases);
        for (aliases) |alias| {
            if (!std.mem.startsWith(u8, alias, "workspace:")) continue;
            const id = self.value.aliases.map.get(alias) orelse continue;
            if (self.value.workspace_identities.map.getEntry(alias)) |identity| {
                if (identity.value_ptr.*) |expected| {
                    if (!optionalEqual(live_common, expected) and
                        (live_common == null or
                            !attach))
                    {
                        return error.GitCommonDirectoryIdentityChanged;
                    }
                }
            } else if (live_common == null) {
                for (
                    self.value.aliases.map.keys(),
                    self.value.aliases.map.values(),
                ) |key, selected| {
                    if (std.mem.startsWith(u8, key, "git-common-dir:") and
                        std.mem.eql(u8, selected, id))
                    {
                        return error.LegacyGitCommonDirectoryUnverifiable;
                    }
                }
            }
        }
        return store_id orelse associated;
    }
};

pub fn validStoreId(id: []const u8) !void {
    if (id.len != 32) return error.InvalidStoreIdentity;
    for (id) |byte| {
        if (!std.ascii.isDigit(byte) and
            !(byte >= 'a' and
                byte <= 'f'))
            return error.InvalidStoreIdentity;
    }
}

pub fn optionalEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn commonAlias(aliases: []const []const u8) ?[]const u8 {
    for (aliases) |alias| {
        if (std.mem.startsWith(u8, alias, "git-common-dir:")) return alias["git-common-dir:".len..];
    }
    return null;
}

pub fn read(allocator: std.mem.Allocator, io: std.Io, home: []const u8) !Catalog {
    return readObserved(allocator, io, home, null);
}

pub fn readObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    diagnostic: ?*Diagnostic,
) !Catalog {
    clearDiagnostic(diagnostic);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const dir = openDirectoryObserved(io, home, false, diagnostic) catch |err| switch (err) {
        error.FileNotFound => {
            clearDiagnostic(diagnostic);
            return .{ .arena = arena, .value = empty() };
        },
        else => return err,
    };
    defer dir.close(io);
    const value = readAt(arena.allocator(), io, dir) catch |err| {
        const catalog_path = try std.fs.path.join(arena.allocator(), &.{ home, filename });
        return failPath(diagnostic, catalog_path, err);
    };
    return .{ .arena = arena, .value = value };
}

pub fn readAt(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Document {
    const bytes = readBytes(
        allocator,
        io,
        dir,
        filename,
        max_catalog_bytes,
    ) catch |err| switch (err) {
        error.FileNotFound => return empty(),
        else => return err,
    };
    defer allocator.free(bytes);
    const value = std.json.parseFromSliceLeaky(Document, allocator, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch return error.InvalidPersonalCatalog;
    try validate(value);
    return value;
}

pub fn validate(value: Document) !void {
    if (!std.mem.eql(u8, value.schema, schema)) return error.InvalidPersonalCatalog;
    for (value.stores.map.keys(), value.stores.map.values()) |id, root| {
        try validStoreId(id);
        if (!std.fs.path.isAbsolute(root)) return error.InvalidCatalogRoot;
    }
    for (value.aliases.map.keys(), value.aliases.map.values()) |alias, id| {
        const split = std.mem.findScalar(u8, alias, ':') orelse
            return error.InvalidWorkspaceAssociation;
        if ((!std.mem.eql(u8, alias[0..split], "workspace") and
            !std.mem.eql(u8, alias[0..split], "git-common-dir")) or
            !std.fs.path.isAbsolute(alias[split + 1 ..]) or !value.stores.map.contains(id))
        {
            return error.InvalidWorkspaceAssociation;
        }
    }
    for (
        value.workspace_identities.map.keys(),
        value.workspace_identities.map.values(),
    ) |alias, common| {
        const id = value.aliases.map.get(alias) orelse return error.InvalidWorkspaceIdentity;
        if (!std.mem.startsWith(u8, alias, "workspace:")) return error.InvalidWorkspaceIdentity;
        if (common) |path| {
            if (!std.fs.path.isAbsolute(path)) return error.InvalidWorkspaceIdentity;
            var found = false;
            for (value.aliases.map.keys(), value.aliases.map.values()) |candidate, selected| {
                if (std.mem.startsWith(u8, candidate, "git-common-dir:") and
                    std.mem.eql(
                        u8,
                        candidate["git-common-dir:".len..],
                        path,
                    ) and std.mem.eql(u8, selected, id)) found = true;
            }
            if (!found) return error.InvalidWorkspaceIdentity;
        }
    }
}

pub const Lock = struct {
    dir: std.Io.Dir,
    file: std.Io.File,
    io: std.Io,

    pub fn acquire(io: std.Io, home: []const u8) !Lock {
        return acquireObserved(io, home, null);
    }

    pub fn acquireObserved(
        io: std.Io,
        home: []const u8,
        diagnostic: ?*Diagnostic,
    ) !Lock {
        const dir = try openDirectoryObserved(io, home, true, diagnostic);
        errdefer dir.close(io);
        const file = openLock(io, dir, "catalog.lock") catch |err|
            return failChild(diagnostic, home, "catalog.lock", err);
        errdefer file.close(io);
        if ((try file.stat(io)).kind != .file) {
            return failChild(diagnostic, home, "catalog.lock", error.InvalidCatalogLock);
        }
        lockExclusive(io, file) catch |err| switch (err) {
            error.LockBusy => return error.CatalogLockBusy,
            else => return err,
        };
        return .{ .dir = dir, .file = file, .io = io };
    }

    pub fn deinit(self: *Lock) void {
        self.file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }

    pub fn read(self: *const Lock, allocator: std.mem.Allocator) !Catalog {
        return self.readObserved(allocator, "", null);
    }

    pub fn readObserved(
        self: *const Lock,
        allocator: std.mem.Allocator,
        home: []const u8,
        diagnostic: ?*Diagnostic,
    ) !Catalog {
        clearDiagnostic(diagnostic);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const value = readAt(arena.allocator(), self.io, self.dir) catch |err| {
            const catalog_path = try std.fs.path.join(arena.allocator(), &.{ home, filename });
            return failPath(diagnostic, catalog_path, err);
        };
        return .{ .arena = arena, .value = value };
    }

    pub fn publish(self: *const Lock, allocator: std.mem.Allocator, value: Document) !void {
        var visible = false;
        try self.publishObserved(allocator, value, &visible);
    }

    pub fn publishObserved(
        self: *const Lock,
        allocator: std.mem.Allocator,
        value: Document,
        visible: *bool,
    ) !void {
        try validate(value);
        try writeJsonObserved(
            allocator,
            self.io,
            self.dir,
            filename,
            value,
            max_catalog_bytes,
            visible,
        );
    }
};

pub fn openLock(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    for (0..4) |_| {
        return dir.createFile(io, name, .{
            .exclusive = true,
            .read = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        }) catch |create_error| switch (create_error) {
            error.PathAlreadyExists => blk: {
                const fd = std.posix.openat(dir.handle, name, .{
                    .ACCMODE = .RDWR,
                    .NOFOLLOW = true,
                    .NONBLOCK = true,
                    .CLOEXEC = true,
                }, 0) catch |open_error| switch (open_error) {
                    error.FileNotFound => continue,
                    error.SymLinkLoop => return error.SymlinkComponent,
                    else => return open_error,
                };
                break :blk .{ .handle = fd, .flags = .{ .nonblocking = true } };
            },
            else => return create_error,
        };
    }
    return error.LockFileDisappeared;
}

pub fn lockExclusive(io: std.Io, file: std.Io.File) !void {
    for (0..301) |attempt| {
        if (try file.tryLock(io, .exclusive)) return;
        if (attempt == 300) return error.LockBusy;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    unreachable;
}

pub fn openDirectory(io: std.Io, path: []const u8, create: bool) !std.Io.Dir {
    return openDirectoryObserved(io, path, create, null);
}

pub fn openDirectoryObserved(
    io: std.Io,
    path: []const u8,
    create: bool,
    diagnostic: ?*Diagnostic,
) !std.Io.Dir {
    clearDiagnostic(diagnostic);
    if (!std.fs.path.isAbsolute(path)) {
        return failPath(diagnostic, path, error.StorageRootNotAbsolute);
    }
    var current = try std.Io.Dir.openDirAbsolute(
        io,
        "/",
        .{ .follow_symlinks = false, .iterate = true },
    );
    errdefer current.close(io);
    var components = std.fs.path.componentIterator(path);
    while (components.next()) |component| {
        if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
            return failPath(diagnostic, path, error.InvalidStorageRootPath);
        }
        const next = openChildDirectory(io, current, component.name, create) catch |err| {
            return failPath(diagnostic, component.path, err);
        };
        errdefer next.close(io);
        if (create) try sync(io, current);
        current.close(io);
        current = next;
    }
    return current;
}

pub fn openChildDirectory(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
    create: bool,
) !std.Io.Dir {
    return parent.openDir(
        io,
        name,
        .{ .follow_symlinks = false, .iterate = true },
    ) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (!create) return err;
            parent.createDir(
                io,
                name,
                .fromMode(0o700),
            ) catch |create_error| switch (create_error) {
                error.PathAlreadyExists => {},
                else => return create_error,
            };
            break :blk parent.openDir(
                io,
                name,
                .{ .follow_symlinks = false, .iterate = true },
            ) catch |retry_err| return classifyOpenDirError(io, parent, name, retry_err);
        },
        else => return classifyOpenDirError(io, parent, name, err),
    };
}

fn classifyOpenDirError(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
    err: anyerror,
) anyerror {
    return switch (err) {
        error.SymLinkLoop => error.SymlinkComponent,
        error.NotDir => blk: {
            const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |stat_err| {
                break :blk switch (stat_err) {
                    error.FileNotFound, error.NotDir => err,
                    else => stat_err,
                };
            };
            break :blk if (stat.kind == .sym_link) error.SymlinkComponent else err;
        },
        else => err,
    };
}

pub fn openChildFile(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
    flags: std.Io.Dir.OpenFileOptions,
) !std.Io.File {
    var no_follow = flags;
    no_follow.follow_symlinks = false;
    return parent.openFile(io, name, no_follow) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkComponent,
        else => return err,
    };
}

pub fn readBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    limit: usize,
) ![]u8 {
    var budget: durable_store.ReadBudget = .{ .max_bytes = limit + 1, .max_files = 1 };
    var fs = durable_store.Fs.anchored(io, dir);
    fs.read_budget = &budget;
    return durable_store.readRegularFileNoSymlink(fs, allocator, path, limit);
}

pub fn readJson(
    comptime T: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: usize,
) !std.json.Parsed(T) {
    return readJsonObserved(T, allocator, io, path, limit, null);
}

pub fn readJsonObserved(
    comptime T: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: usize,
    diagnostic: ?*Diagnostic,
) !std.json.Parsed(T) {
    clearDiagnostic(diagnostic);
    const parent = std.fs.path.dirname(path) orelse
        return failPath(diagnostic, path, error.InvalidPath);
    const dir = try openDirectoryObserved(io, parent, false, diagnostic);
    defer dir.close(io);
    const bytes = readBytes(allocator, io, dir, std.fs.path.basename(path), limit) catch |err|
        return failPath(diagnostic, path, err);
    defer allocator.free(bytes);
    return std.json.parseFromSlice(
        T,
        allocator,
        bytes,
        .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" },
    ) catch |err| return failPath(diagnostic, path, err);
}

pub fn writeJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    value: anytype,
    limit: usize,
) !void {
    var visible = false;
    try writeJsonObserved(allocator, io, dir, name, value, limit, &visible);
}

fn writeJsonObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    value: anytype,
    limit: usize,
    visible: *bool,
) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    if (bytes.len >= limit) return error.CatalogSizeBoundExceeded;
    if (try existsAt(io, dir, name)) {
        if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file)
            return error.InvalidMetadataFile;
    }
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const temporary = try std.fmt.allocPrint(allocator, ".{s}.{s}", .{ name, hex });
    defer allocator.free(temporary);
    const file = try dir.createFile(
        io,
        temporary,
        .{ .exclusive = true, .permissions = .fromMode(0o600) },
    );
    defer file.close(io);
    defer dir.deleteFile(io, temporary) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("catalog temporary cleanup failed: {s}", .{@errorName(err)}),
    };
    try file.writeStreamingAll(io, bytes);
    try file.writeStreamingAll(io, "\n");
    try file.sync(io);
    try dir.rename(temporary, dir, name, io);
    // Visibility survives a later durability failure; callers retain both facts.
    visible.* = true;
    try sync(io, dir);
}

pub fn existsAt(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    _ = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn exists(io: std.Io, path: []const u8) !bool {
    return existsObserved(io, path, null);
}

pub fn existsObserved(io: std.Io, path: []const u8, diagnostic: ?*Diagnostic) !bool {
    clearDiagnostic(diagnostic);
    try noSymlinksObserved(io, path, diagnostic);
    return existsAt(io, std.Io.Dir.cwd(), path) catch |err| return failPath(diagnostic, path, err);
}

pub fn noSymlinks(io: std.Io, path: []const u8) !void {
    try durable_store.rejectSymlinkComponents(durable_store.Fs.init(io, std.Io.Dir.cwd()), path);
}

pub fn noSymlinksObserved(
    io: std.Io,
    path: []const u8,
    diagnostic: ?*Diagnostic,
) !void {
    clearDiagnostic(diagnostic);
    if (diagnostic == null) return noSymlinks(io, path);
    var it = std.fs.path.componentIterator(path);
    while (it.next()) |component| {
        const stat = std.Io.Dir.cwd().statFile(
            io,
            component.path,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return failPath(diagnostic, component.path, err),
        };
        if (stat.kind == .sym_link) {
            return failPath(diagnostic, component.path, error.SymlinkComponent);
        }
        if (stat.kind != .directory and it.peekNext() != null) {
            return failPath(diagnostic, component.path, error.NotDir);
        }
    }
}

pub const max_transaction_scan_entries: usize = 32768;
pub const max_control_entries: usize = 100000;

const ScanFrame = struct {
    dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,
    path: []const u8,
};

pub fn openCheckedCustody(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    id: []const u8,
    slots: []const []const u8,
    diagnostic: ?*Diagnostic,
) !std.Io.Dir {
    const control = try checkedRootObserved(allocator, io, root, id, diagnostic);
    errdefer control.close(io);
    try checkCustodySymlinks(allocator, io, root, slots, true, diagnostic);
    return control;
}

pub fn checkCustodySymlinks(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    slots: []const []const u8,
    include_controls: bool,
    diagnostic: ?*Diagnostic,
) !void {
    const tx_dir = try std.fs.path.join(allocator, &.{ root, ".ledger", ".transactions" });
    defer allocator.free(tx_dir);
    var tx_remaining: usize = max_transaction_scan_entries;
    try scanDirSymlinks(
        allocator,
        io,
        tx_dir,
        2,
        max_transaction_scan_entries,
        &tx_remaining,
        diagnostic,
    );
    for (slots) |slot| {
        const slot_path = try std.fs.path.join(allocator, &.{ root, ".ledger", slot });
        defer allocator.free(slot_path);
        try noSymlinksObserved(io, slot_path, diagnostic);
        const advisory = try std.fmt.allocPrint(allocator, "{s}.cas.lock.advisory", .{slot_path});
        defer allocator.free(advisory);
        try noSymlinksObserved(io, advisory, diagnostic);
        const lease = try std.fmt.allocPrint(allocator, "{s}.cas.lock", .{slot_path});
        defer allocator.free(lease);
        try noSymlinksObserved(io, lease, diagnostic);
    }
    var seg_remaining: usize = max_control_entries;
    const segments = try std.fs.path.join(allocator, &.{ root, ".ledger", ".segments" });
    defer allocator.free(segments);
    try scanDirSymlinks(
        allocator,
        io,
        segments,
        3,
        max_control_entries,
        &seg_remaining,
        diagnostic,
    );
    if (!include_controls) return;
    try checkCustodyControls(allocator, io, root, diagnostic);
}

fn checkCustodyControls(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    diagnostic: ?*Diagnostic,
) !void {
    const files = [_][]const u8{
        ".preparation",
        ".preparation.json",
        ".preparation.cas.lock.advisory",
        ".preparation.cas.lock",
        ".preparation.json.cas.lock.advisory",
        ".preparation.json.cas.lock",
        ".fencing.counter",
        ".fencing.counter.lock",
        ".fencing.counter.lock.advisory",
    };
    for (files) |name| {
        const path = try std.fs.path.join(allocator, &.{ root, ".ledger", name });
        defer allocator.free(path);
        try noSymlinksObserved(io, path, diagnostic);
    }
    var remaining: usize = max_control_entries;
    for ([_][]const u8{ ".bindings", ".definitions", ".revisions" }) |name| {
        const dir_path = try std.fs.path.join(allocator, &.{ root, ".ledger", name });
        defer allocator.free(dir_path);
        try scanDirSymlinks(
            allocator,
            io,
            dir_path,
            2,
            max_control_entries,
            &remaining,
            diagnostic,
        );
    }
}

fn openScanRoot(
    io: std.Io,
    dir_path: []const u8,
    diagnostic: ?*Diagnostic,
) !?std.Io.Dir {
    try noSymlinksObserved(io, dir_path, diagnostic);
    const root_stat = std.Io.Dir.cwd().statFile(
        io,
        dir_path,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return failPath(diagnostic, dir_path, err),
    };
    if (root_stat.kind == .sym_link) return failPath(diagnostic, dir_path, error.SymlinkComponent);
    if (root_stat.kind != .directory) return null;
    return openDirectoryObserved(io, dir_path, false, diagnostic) catch |err| switch (err) {
        error.FileNotFound => {
            clearDiagnostic(diagnostic);
            return null;
        },
        else => return err,
    };
}

fn scanDirSymlinks(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    max_depth: usize,
    limit: usize,
    remaining: *usize,
    diagnostic: ?*Diagnostic,
) !void {
    std.debug.assert(max_depth >= 1 and max_depth <= 3);
    const root_dir = (try openScanRoot(io, dir_path, diagnostic)) orelse return;
    var stack: [3]ScanFrame = undefined;
    stack[0] = .{ .dir = root_dir, .iter = root_dir.iterate(), .path = dir_path };
    var depth: usize = 1;
    defer while (depth > 0) {
        depth -= 1;
        stack[depth].dir.close(io);
        if (depth > 0) allocator.free(stack[depth].path);
    };
    while (depth > 0) {
        const frame = &stack[depth - 1];
        const entry = (frame.iter.next(io) catch |err|
            return failPath(diagnostic, frame.path, err)) orelse {
            depth -= 1;
            frame.dir.close(io);
            if (depth > 0) allocator.free(frame.path);
            continue;
        };
        if (remaining.* == 0) {
            return failBound(diagnostic, frame.path, null, @intCast(limit), error.TooManyFiles);
        }
        remaining.* -= 1;
        const stat = frame.dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.FileNotFound => continue,
                else => return failChild(diagnostic, frame.path, entry.name, err),
            };
        if (stat.kind == .sym_link) {
            return failChild(diagnostic, frame.path, entry.name, error.SymlinkComponent);
        }
        if (stat.kind == .directory and depth < max_depth) {
            const child = openChildDirectory(io, frame.dir, entry.name, false) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    else => return failChild(diagnostic, frame.path, entry.name, err),
                };
            errdefer child.close(io);
            const child_path = try std.fs.path.join(allocator, &.{ frame.path, entry.name });
            stack[depth] = .{ .dir = child, .iter = child.iterate(), .path = child_path };
            depth += 1;
        }
    }
}

pub fn sync(io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.openFile(io, ".", .{
        .allow_directory = true,
        .follow_symlinks = false,
        .path_only = false,
    });
    defer file.close(io);
    try file.sync(io);
}

pub fn checkedRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    id: []const u8,
) !std.Io.Dir {
    return checkedRootObserved(allocator, io, path, id, null);
}

pub fn checkedRootObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    id: []const u8,
    diagnostic: ?*Diagnostic,
) !std.Io.Dir {
    clearDiagnostic(diagnostic);
    try validStoreId(id);
    return storage_root.checkedRoot(allocator, io, path, id) catch |err|
        return attributeCheckedRootError(allocator, io, path, diagnostic, err);
}

fn attributeCheckedRootError(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    diagnostic: ?*Diagnostic,
    err: anyerror,
) anyerror {
    if (diagnostic == null) return err;
    if (!std.fs.path.isAbsolute(path) or err == error.InvalidStorageRootPath) {
        return failPath(diagnostic, path, err);
    }
    noSymlinksObserved(io, path, diagnostic) catch |probe_err| {
        if (probe_err == error.OutOfMemory) return error.OutOfMemory;
        return err;
    };
    const root_stat = std.Io.Dir.cwd().statFile(
        io,
        path,
        .{ .follow_symlinks = false },
    ) catch return failPath(diagnostic, path, err);
    if (root_stat.kind != .directory) return failPath(diagnostic, path, err);
    const marker = std.fs.path.join(allocator, &.{ path, storage_root.marker_name }) catch
        return error.OutOfMemory;
    defer allocator.free(marker);
    if (err == error.StorageRootUnregistered or err == error.InvalidStorageRootMarker or
        err == error.StorageRootIdentityMismatch)
    {
        return failPath(diagnostic, marker, err);
    }
    if (std.Io.Dir.cwd().statFile(io, marker, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .sym_link or stat.kind != .file) return failPath(diagnostic, marker, err);
    } else |_| {}
    const control = std.fs.path.join(allocator, &.{ path, ".ledger" }) catch
        return error.OutOfMemory;
    defer allocator.free(control);
    const control_stat = std.Io.Dir.cwd().statFile(
        io,
        control,
        .{ .follow_symlinks = false },
    ) catch return failPath(diagnostic, control, err);
    if (control_stat.kind != .directory) return failPath(diagnostic, control, err);
    return failPath(diagnostic, path, err);
}

test "catalog distinguishes missing Git provenance from plain workspace identity" {
    var catalog = Catalog{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .value = empty(),
    };
    defer catalog.deinit();
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    _ = try catalog.register(id, "/custody");
    _ = try catalog.associate(&.{ "workspace:/plain", "git-common-dir:/repo/.git" }, id);
    _ = try catalog.associate(&.{"workspace:/plain"}, id);
    try std.testing.expectEqualStrings(
        id,
        (try catalog.select(&.{"workspace:/plain"}, null, false)).?,
    );
    _ = catalog.value.workspace_identities.map.swapRemove("workspace:/plain");
    try std.testing.expectError(
        error.LegacyGitCommonDirectoryUnverifiable,
        catalog.select(&.{"workspace:/plain"}, null, false),
    );
}

test "catalog association rejects replacement and requires explicit Git attachment" {
    var catalog = Catalog{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .value = empty(),
    };
    defer catalog.deinit();
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    _ = try catalog.register(id, "/custody");
    _ = try catalog.associate(&.{ "workspace:/repo", "git-common-dir:/old" }, id);
    try std.testing.expectError(
        error.UnregisteredGitCommonDirectory,
        catalog.select(&.{ "workspace:/repo", "git-common-dir:/new" }, null, false),
    );
    try std.testing.expectEqualStrings(
        id,
        (try catalog.select(&.{ "workspace:/repo", "git-common-dir:/new" }, id, true)).?,
    );
    try std.testing.expectError(
        error.GitCommonDirectoryIdentityChanged,
        catalog.select(&.{"workspace:/repo"}, id, true),
    );
    try std.testing.expectError(
        error.StoreAlreadyCatalogedAtAnotherRoot,
        catalog.register(id, "/replacement"),
    );
}

test "catalog metadata rejects missing fields duplicate keys and dangling associations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    for ([_][]const u8{
        "{}",
        "{\"schema\":\"ledger-personal-catalog/v1\",\"stores\":{}}",
        "{\"schema\":\"bad\",\"schema\":\"ledger-personal-catalog/v1\"," ++
            "\"stores\":{},\"aliases\":{}}",
        "{\"schema\":\"ledger-personal-catalog/v1\",\"stores\":{}," ++
            "\"aliases\":{\"workspace:/x\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}",
        "{\"schema\":\"ledger-personal-catalog/v1\",\"stores\":{}," ++
            "\"aliases\":{},\"unknown\":{}}",
    }) |bytes| {
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = bytes });
        if (read(allocator, io, root)) |value| {
            var unexpected = value;
            unexpected.deinit();
            return error.TestExpectedError;
        } else |_| {}
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data = "{\"schema\":\"ledger-personal-catalog/v1\",\"stores\":{},\"aliases\":{}}",
    });
    var legacy = try read(allocator, io, root);
    defer legacy.deinit();
    try std.testing.expectEqual(@as(usize, 0), legacy.value.workspace_identities.map.count());
}

test "catalog oversized publication leaves prior readable metadata intact" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var lock = try Lock.acquire(io, root);
    defer lock.deinit();
    try lock.publish(allocator, empty());
    const before = try readBytes(allocator, io, tmp.dir, filename, max_catalog_bytes);
    defer allocator.free(before);
    var selected = try lock.read(allocator);
    defer selected.deinit();
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    _ = try selected.register(id, "/custody");
    const alias = try allocator.alloc(u8, max_catalog_bytes);
    defer allocator.free(alias);
    @memset(alias, 'x');
    @memcpy(alias[0..11], "workspace:/");
    _ = try selected.associate(&.{alias}, id);
    try std.testing.expectError(
        error.CatalogSizeBoundExceeded,
        lock.publish(allocator, selected.value),
    );
    const after = try readBytes(allocator, io, tmp.dir, filename, max_catalog_bytes);
    defer allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

const ContendedLockWait = struct {
    var slept_ns: i96 = 0;

    fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        std.debug.assert(timeout == .duration);
        std.debug.assert(timeout.duration.clock == .awake);
        slept_ns += timeout.duration.raw.nanoseconds;
    }

    fn blockingLock(
        _: ?*anyopaque,
        _: std.Io.File,
        _: std.Io.File.Lock,
    ) std.Io.File.LockError!void {
        return error.Unexpected;
    }
};

test "catalog contention has a bounded wait and preserves the active lock" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var vtable = io.vtable.*;
    vtable.sleep = ContendedLockWait.sleep;
    vtable.fileLock = ContendedLockWait.blockingLock;
    var bounded = io;
    bounded.vtable = &vtable;
    ContendedLockWait.slept_ns = 0;
    var inode: std.Io.File.INode = undefined;
    {
        var active = try Lock.acquire(io, home);
        defer active.deinit();
        inode = (try active.file.stat(io)).inode;
        try std.testing.expectError(error.CatalogLockBusy, Lock.acquire(bounded, home));
        try std.testing.expectEqual(@as(i96, 30 * std.time.ns_per_s), ContendedLockWait.slept_ns);
        try std.testing.expectEqual(inode, (try active.file.stat(io)).inode);
        try std.testing.expect(!try existsAt(io, tmp.dir, filename));
    }
    var acquired = try Lock.acquire(bounded, home);
    defer acquired.deinit();
    try std.testing.expectEqual(inode, (try acquired.file.stat(io)).inode);
    try std.testing.expectEqual(@as(i96, 30 * std.time.ns_per_s), ContendedLockWait.slept_ns);
}

const DirectorySyncFault = struct {
    var selected: []const u8 = "";
    var parent_inode: ?std.Io.File.INode = null;
    var fail = true;
    var calls: usize = 0;
    var matched: usize = 0;

    fn create(
        userdata: ?*anyopaque,
        parent: std.Io.Dir,
        name: []const u8,
        permissions: std.Io.Dir.Permissions,
    ) std.Io.Dir.CreateDirError!void {
        try std.testing.io.vtable.dirCreateDir(userdata, parent, name, permissions);
        if (std.mem.eql(u8, name, selected)) {
            parent_inode = (parent.stat(std.testing.io) catch |err| {
                std.debug.panic("directory sync probe: {s}", .{@errorName(err)});
            }).inode;
        }
    }

    fn sync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        calls += 1;
        const stat = file.stat(std.testing.io) catch return error.InputOutput;
        if (parent_inode != null and stat.kind == .directory and stat.inode == parent_inode.?) {
            matched += 1;
            if (fail) return error.InputOutput;
        }
        return std.testing.io.vtable.fileSync(userdata, file);
    }
};

test "catalog path admission retries each nested parent sync without read only effects" {
    for ([_][]const u8{ "outer", "inner", "home" }) |part| try testDirectorySyncRetry(part);
}

fn testDirectorySyncRetry(part: []const u8) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const home = try std.fs.path.join(allocator, &.{ root, "outer/inner/home" });
    defer allocator.free(home);
    DirectorySyncFault.selected = part;
    DirectorySyncFault.parent_inode = null;
    DirectorySyncFault.fail = true;
    DirectorySyncFault.calls = 0;
    DirectorySyncFault.matched = 0;
    var vtable = io.vtable.*;
    vtable.dirCreateDir = DirectorySyncFault.create;
    vtable.fileSync = DirectorySyncFault.sync;
    var injected = io;
    injected.vtable = &vtable;
    try std.testing.expectError(error.InputOutput, Lock.acquire(injected, home));
    try std.testing.expectEqual(@as(usize, 1), DirectorySyncFault.matched);
    const suffix = if (std.mem.eql(u8, part, "outer"))
        "outer"
    else if (std.mem.eql(u8, part, "inner"))
        "outer/inner"
    else
        "outer/inner/home";
    const created = try std.fs.path.join(allocator, &.{ root, suffix });
    defer allocator.free(created);
    const before = try std.Io.Dir.cwd().statFile(io, created, .{ .follow_symlinks = false });
    DirectorySyncFault.calls = 0;
    const observed = try openDirectory(injected, created, false);
    observed.close(injected);
    try std.testing.expectEqual(@as(usize, 0), DirectorySyncFault.calls);
    DirectorySyncFault.matched = 0;
    try std.testing.expectError(error.InputOutput, Lock.acquire(injected, home));
    try std.testing.expectEqual(@as(usize, 1), DirectorySyncFault.matched);
    DirectorySyncFault.fail = false;
    DirectorySyncFault.matched = 0;
    var retry = try Lock.acquire(injected, home);
    defer retry.deinit();
    try std.testing.expect(DirectorySyncFault.matched > 0);
    try retry.publish(allocator, empty());
    const after = try std.Io.Dir.cwd().statFile(io, created, .{ .follow_symlinks = false });
    try std.testing.expectEqual(before.inode, after.inode);
    var catalog = try read(allocator, io, home);
    defer catalog.deinit();
    try std.testing.expectEqual(@as(usize, 0), catalog.value.stores.map.count());
}

pub const TestPublicationFault = struct {
    pub const Kind = enum { before_rename, after_rename };
    var kind: Kind = undefined;
    var renamed = false;
    pub var reached = false;

    pub fn install(vtable: *std.Io.VTable, selected: Kind) void {
        kind = selected;
        renamed = false;
        reached = false;
        vtable.dirRename = rename;
        vtable.fileSync = fileSync;
    }

    fn rename(
        userdata: ?*anyopaque,
        from: std.Io.Dir,
        name: []const u8,
        to: std.Io.Dir,
        leaf: []const u8,
    ) std.Io.Dir.RenameError!void {
        const selected = std.mem.eql(u8, leaf, filename);
        if (selected and kind == .before_rename) {
            reached = true;
            return error.HardwareFailure;
        }
        try std.testing.io.vtable.dirRename(userdata, from, name, to, leaf);
        if (selected) renamed = true;
    }

    fn fileSync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        if (renamed and kind == .after_rename) {
            reached = true;
            return error.InputOutput;
        }
        return std.testing.io.vtable.fileSync(userdata, file);
    }
};

test "openDirectory and readJson classify symlink components separately from non-directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, "target/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "target/nested/item.json", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "regular", .data = "file\n" });
    try tmp.dir.symLink(io, "target", "linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "item.json", "target/nested/linked.json", .{});
    const linked_prefix = try std.fs.path.join(allocator, &.{ root, "linked" });
    defer allocator.free(linked_prefix);
    const linked_nested = try std.fs.path.join(allocator, &.{ root, "linked", "nested" });
    defer allocator.free(linked_nested);
    var diagnostic = Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(
        error.SymlinkComponent,
        openDirectoryObserved(io, linked_nested, false, &diagnostic),
    );
    try std.testing.expectEqualStrings(linked_prefix, diagnostic.path.?);
    const regular_path = try std.fs.path.join(allocator, &.{ root, "regular" });
    defer allocator.free(regular_path);
    const regular_nested = try std.fs.path.join(allocator, &.{ root, "regular", "nested" });
    defer allocator.free(regular_nested);
    try std.testing.expectError(
        error.NotDir,
        openDirectoryObserved(io, regular_nested, false, &diagnostic),
    );
    try std.testing.expectEqualStrings(regular_path, diagnostic.path.?);
    const linked_item = try std.fs.path.join(allocator, &.{ linked_nested, "item.json" });
    defer allocator.free(linked_item);
    try std.testing.expectError(
        error.SymlinkComponent,
        readJsonObserved(std.json.Value, allocator, io, linked_item, 1024, &diagnostic),
    );
    try std.testing.expectEqualStrings(linked_prefix, diagnostic.path.?);
    const linked_leaf = try std.fs.path.join(allocator, &.{ root, "target/nested/linked.json" });
    defer allocator.free(linked_leaf);
    try std.testing.expectError(
        error.SymlinkComponent,
        readJsonObserved(std.json.Value, allocator, io, linked_leaf, 1024, &diagnostic),
    );
    try std.testing.expectEqualStrings(linked_leaf, diagnostic.path.?);
    const serialized = try std.json.Stringify.valueAlloc(allocator, diagnostic.payload(), .{});
    defer allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"observed\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"limit\"") == null);
}

test "Lock.acquireObserved maps symlinked catalog.lock to SymlinkComponent with diagnostic" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.lock", .data = "" });
    try tmp.dir.symLink(io, "../outside.lock", "home/catalog.lock", .{});
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    const lock_path = try std.fs.path.join(allocator, &.{ home, "catalog.lock" });
    defer allocator.free(lock_path);
    var diagnostic = Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(
        error.SymlinkComponent,
        Lock.acquireObserved(io, home, &diagnostic),
    );
    try std.testing.expectEqualStrings(lock_path, diagnostic.path.?);
}

test "noSymlinksObserved attributes NotDir to the blocking regular file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "regular", .data = "file\n" });
    const regular = try std.fs.path.join(allocator, &.{ root, "regular" });
    defer allocator.free(regular);
    const nested = try std.fs.path.join(allocator, &.{ root, "regular", "child", "leaf.json" });
    defer allocator.free(nested);
    var diagnostic = Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(error.NotDir, noSymlinksObserved(io, nested, &diagnostic));
    try std.testing.expectEqualStrings(regular, diagnostic.path.?);
    try noSymlinksObserved(io, regular, &diagnostic);
    try std.testing.expect(diagnostic.path == null);
}

test "checkCustodySymlinks catches nested transaction, preparation, fencing, and segment symlinks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.json", .data = "{}\n" });
    try tmp.dir.createDirPath(io, ".ledger/.transactions/tx-1");
    try tmp.dir.createDirPath(io, ".ledger/.segments/abc/events");
    var diagnostic = Diagnostic.init(allocator);
    defer diagnostic.deinit();
    const cases = [_]struct { rel: []const u8, target: []const u8 }{
        .{ .rel = ".ledger/.transactions/tx-1/commit.json", .target = "../../../outside.json" },
        .{ .rel = ".ledger/.preparation.json", .target = "../outside.json" },
        .{ .rel = ".ledger/.preparation.json.cas.lock.advisory", .target = "../outside.json" },
        .{ .rel = ".ledger/.fencing.counter.lock", .target = "../outside.json" },
        .{
            .rel = ".ledger/.segments/abc/events/0000000000000000.jsonl",
            .target = "../../../../outside.json",
        },
    };
    for (cases) |case| {
        try tmp.dir.symLink(io, case.target, case.rel, .{});
        const expected = try std.fs.path.join(allocator, &.{ root, case.rel });
        defer allocator.free(expected);
        try std.testing.expectError(
            error.SymlinkComponent,
            checkCustodySymlinks(
                allocator,
                io,
                root,
                &.{"example/events.jsonl"},
                true,
                &diagnostic,
            ),
        );
        try std.testing.expectEqualStrings(expected, diagnostic.path.?);
        try tmp.dir.deleteFile(io, case.rel);
    }
    try checkCustodySymlinks(allocator, io, root, &.{"example/events.jsonl"}, true, &diagnostic);
    const tx_dir = try std.fs.path.join(allocator, &.{ root, ".ledger", ".transactions" });
    defer allocator.free(tx_dir);
    var zero: usize = 0;
    try std.testing.expectError(
        error.TooManyFiles,
        scanDirSymlinks(allocator, io, tx_dir, 2, max_transaction_scan_entries, &zero, &diagnostic),
    );
    try std.testing.expectEqualStrings(tx_dir, diagnostic.path.?);
    try std.testing.expectEqual(@as(?u64, max_transaction_scan_entries), diagnostic.limit);
}

test "checkedRootObserved attributes ancestor, marker, and control failures accurately" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const marker_json = "{\"schema\":\"ledger-storage-root/v1\",\"store_id\":\"" ++ id ++ "\"}\n";
    try tmp.dir.createDirPath(io, "real/store/.ledger");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/store/.ledger-root.json", .data = marker_json });
    try tmp.dir.symLink(io, "real", "linked", .{ .is_directory = true });
    var diagnostic = Diagnostic.init(allocator);
    defer diagnostic.deinit();
    const linked_store = try std.fs.path.join(allocator, &.{ root, "linked", "store" });
    defer allocator.free(linked_store);
    const linked_parent = try std.fs.path.join(allocator, &.{ root, "linked" });
    defer allocator.free(linked_parent);
    try std.testing.expectError(
        error.SymlinkComponent,
        checkedRootObserved(allocator, io, linked_store, id, &diagnostic),
    );
    try std.testing.expectEqualStrings(linked_parent, diagnostic.path.?);
    const store = try std.fs.path.join(allocator, &.{ root, "real", "store" });
    defer allocator.free(store);
    try tmp.dir.deleteDir(io, "real/store/.ledger");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/store/.ledger", .data = "not-a-dir\n" });
    const bad_control = try std.fs.path.join(allocator, &.{ store, ".ledger" });
    defer allocator.free(bad_control);
    try std.testing.expectError(
        error.StorageRootNotDirectory,
        checkedRootObserved(allocator, io, store, id, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_control, diagnostic.path.?);
    try tmp.dir.deleteFile(io, "real/store/.ledger");
    try tmp.dir.symLink(io, "../../real", "real/store/.ledger", .{ .is_directory = true });
    try std.testing.expectError(
        error.SymlinkComponent,
        checkedRootObserved(allocator, io, store, id, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_control, diagnostic.path.?);
    try tmp.dir.deleteFile(io, "real/store/.ledger-root.json");
    try tmp.dir.symLink(io, "../../real", "real/store/.ledger-root.json", .{});
    const bad_marker = try std.fs.path.join(allocator, &.{ store, ".ledger-root.json" });
    defer allocator.free(bad_marker);
    try std.testing.expectError(
        error.SymlinkComponent,
        checkedRootObserved(allocator, io, store, id, &diagnostic),
    );
    try std.testing.expectEqualStrings(bad_marker, diagnostic.path.?);
}
