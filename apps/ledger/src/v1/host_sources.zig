const std = @import("std");
const host = @import("host_context.zig");
const catalog = @import("host_catalog.zig");
const workspace = @import("host_workspace.zig");
const preparation = @import("ledger_v1_core").preparation;
const legacy = @import("host_legacy.zig");

pub const Trees = struct {
    arena: std.heap.ArenaAllocator,
    roots: []const []const u8,
    workspace_root: []const u8,
    git_common_dir: ?[]const u8,

    pub fn deinit(self: *Trees) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Sources = struct {
    arena: std.heap.ArenaAllocator,
    trees: []const []const u8,
    sources: []preparation.Source,

    pub fn deinit(self: *Sources) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Diagnostic = struct {
    source_root: ?[]const u8 = null,
    error_code: ?[]const u8 = null,
    observed: ?u64 = null,
    limit: ?u64 = null,

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        if (self.source_root) |root| allocator.free(root);
        self.* = .{};
    }

    pub fn jsonStringify(self: Diagnostic, jws: anytype) !void {
        try jws.beginObject();
        if (self.source_root) |value| {
            try jws.objectField("source_root");
            try jws.write(value);
        }
        if (self.error_code) |value| {
            try jws.objectField("error_code");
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

const Marker = struct { schema: []const u8, store_id: []const u8 };
const archive_sources_max = 128;
const owner_worktrees_max = 512;

pub fn trees(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: []const u8,
) !Trees {
    return listTrees(allocator, io, environment, selected, null, null, null, legacy.worktrees_max);
}

pub fn treesObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: []const u8,
    diagnostic: ?*Diagnostic,
) !Trees {
    return listTrees(
        allocator,
        io,
        environment,
        selected,
        null,
        diagnostic,
        null,
        legacy.worktrees_max,
    );
}

pub fn treesWithDiagnostics(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: []const u8,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !Trees {
    return listTrees(
        allocator,
        io,
        environment,
        selected,
        null,
        diagnostic,
        catalog_diagnostic,
        legacy.worktrees_max,
    );
}

pub fn treesForTargetObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: []const u8,
    target: ?host.ContextValue,
    diagnostic: ?*Diagnostic,
) !Trees {
    return listTrees(
        allocator,
        io,
        environment,
        selected,
        target,
        diagnostic,
        null,
        owner_worktrees_max,
    );
}

pub fn treesForTargetWithDiagnostics(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: []const u8,
    target: ?host.ContextValue,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !Trees {
    return listTrees(
        allocator,
        io,
        environment,
        selected,
        target,
        diagnostic,
        catalog_diagnostic,
        owner_worktrees_max,
    );
}

fn listTrees(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: []const u8,
    target: ?host.ContextValue,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
    worktrees_max: usize,
) !Trees {
    if (diagnostic) |value| value.deinit(allocator);
    catalog.clearDiagnostic(catalog_diagnostic);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const selected_dir = catalog.openDirectoryObserved(
        io,
        selected,
        false,
        catalog_diagnostic,
    ) catch |err| return diagnosticError(allocator, diagnostic, selected, err);
    defer selected_dir.close(io);
    const canonical = selected_dir.realPathFileAlloc(io, ".", owned) catch |err|
        return diagnosticError(allocator, diagnostic, selected, err);
    admitSelectedRoot(
        allocator,
        io,
        selected_dir,
        canonical,
        target,
        catalog_diagnostic,
    ) catch |err| return diagnosticError(allocator, diagnostic, canonical, err);
    const paths = workspace.gitOrPlain(
        owned,
        io,
        environment,
        canonical,
    ) catch |err| return diagnosticError(allocator, diagnostic, canonical, err);
    const roots = if (paths) |git|
        try listGitFamilyRoots(
            owned,
            allocator,
            io,
            environment,
            git,
            target,
            diagnostic,
            catalog_diagnostic,
            worktrees_max,
        )
    else
        try owned.dupe([]const u8, &.{canonical});
    for (roots) |root| {
        const control = try std.fs.path.join(owned, &.{ root, ".ledger" });
        _ = noSymlinks(io, control) catch |err| {
            const failed = if (err == error.SymlinkInSourcePath)
                catalog.failPath(catalog_diagnostic, control, err)
            else
                err;
            return diagnosticError(allocator, diagnostic, root, failed);
        };
    }
    std.mem.sort([]const u8, roots, {}, lessString);
    return .{
        .arena = arena,
        .roots = roots,
        .workspace_root = if (paths) |git| git.root else canonical,
        .git_common_dir = if (paths) |git| git.common else null,
    };
}

fn listGitFamilyRoots(
    owned: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    git: workspace.GitPaths,
    target: ?host.ContextValue,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
    worktrees_max: usize,
) ![][]const u8 {
    const root_dir = catalog.openDirectoryObserved(
        io,
        git.root,
        false,
        catalog_diagnostic,
    ) catch |err| return diagnosticError(allocator, diagnostic, git.root, err);
    defer root_dir.close(io);
    admitSelectedRoot(allocator, io, root_dir, git.root, target, catalog_diagnostic) catch |err|
        return diagnosticError(allocator, diagnostic, git.root, err);
    return gitTrees(
        owned,
        allocator,
        io,
        environment,
        git,
        diagnostic,
        catalog_diagnostic,
        worktrees_max,
    );
}

fn admitSelectedRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
    path: []const u8,
    target: ?host.ContextValue,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !void {
    const stat = directory.statFile(
        io,
        ".ledger-root.json",
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return catalog.failChild(catalog_diagnostic, path, ".ledger-root.json", err),
    };
    if (stat.kind == .sym_link) {
        return catalog.failChild(
            catalog_diagnostic,
            path,
            ".ledger-root.json",
            error.SymlinkComponent,
        );
    }
    const current = target orelse return error.ManagedRootRequiresRegistration;
    const control = try catalog.checkedRootObserved(
        allocator,
        io,
        path,
        current.store_id,
        catalog_diagnostic,
    );
    defer control.close(io);
    if (!try targetOwnsControl(allocator, io, target, control, catalog_diagnostic))
        return error.ManagedRootRequiresRegistration;
}

fn targetOwnsControl(
    allocator: std.mem.Allocator,
    io: std.Io,
    target: ?host.ContextValue,
    source: std.Io.Dir,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !bool {
    const current = target orelse return false;
    const control = try catalog.checkedRootObserved(
        allocator,
        io,
        current.store_root,
        current.store_id,
        catalog_diagnostic,
    );
    defer control.close(io);
    return @import("durable_store").sameDirectoryObject(io, control, source);
}

fn gitTrees(
    owned: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    git: workspace.GitPaths,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
    worktrees_max: usize,
) ![][]const u8 {
    const output = workspace.git(
        owned,
        io,
        environment,
        git.root,
        &.{ "worktree", "list", "--porcelain", "-z" },
    ) catch |err| return diagnosticError(allocator, diagnostic, git.root, err);
    var observed_count: usize = 0;
    const paths = worktreePathsObserved(owned, output, worktrees_max, &observed_count) catch |err| {
        if (err == error.WorkspaceDiscoveryBoundExceeded) {
            return diagnosticBoundError(
                allocator,
                diagnostic,
                git.root,
                observed_count,
                worktrees_max,
                err,
            );
        }
        return diagnosticError(allocator, diagnostic, git.root, err);
    };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    for (paths) |*entry| {
        const path = entry.*;
        defer _ = scratch.reset(.retain_capacity);
        const dir = catalog.openDirectoryObserved(io, path, false, catalog_diagnostic) catch |err| {
            if (err == error.FileNotFound) catalog.clearDiagnostic(catalog_diagnostic);
            return diagnosticError(allocator, diagnostic, path, switch (err) {
                error.FileNotFound => error.UnavailableWorktree,
                else => err,
            });
        };
        defer dir.close(io);
        const canonical = dir.realPathFileAlloc(io, ".", owned) catch |err|
            return diagnosticError(allocator, diagnostic, path, err);
        const verified = listedGitIdentity(
            scratch.allocator(),
            io,
            environment,
            canonical,
        ) catch |err| return diagnosticError(allocator, diagnostic, path, err);
        if (!std.mem.eql(u8, verified.root, canonical) or
            !std.mem.eql(u8, verified.common, git.common))
            return diagnosticError(allocator, diagnostic, path, error.WorktreeGitIdentityChanged);
        entry.* = canonical;
    }
    return paths;
}

// Every listed root must itself be the Git top level. Query both paths from
// that directory in one process, including during catalog-locked rechecks.
fn listedGitIdentity(
    scratch: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
) !workspace.GitPaths {
    const output = try workspace.git(scratch, io, environment, root, &.{
        "rev-parse",
        "--is-inside-work-tree",
        "--show-toplevel",
        "--path-format=absolute",
        "--git-common-dir",
    });
    // rev-parse separates answers with LF. Query paths individually when
    // embedded newlines make the combined response ambiguous.
    if (std.mem.count(u8, output, "\n") > 3)
        return workspace.verifiedGit(scratch, io, environment, root);
    var lines = std.mem.splitScalar(u8, output, '\n');
    if (!std.mem.eql(u8, lines.first(), "true")) return error.GitContextUnavailable;
    const top = lines.next() orelse return error.GitContextUnavailable;
    const common = lines.next() orelse return error.GitContextUnavailable;
    if (!std.fs.path.isAbsolute(top) or !std.fs.path.isAbsolute(common) or
        !std.mem.endsWith(u8, output, "\n")) return error.GitContextUnavailable;
    return .{
        .root = try std.Io.Dir.cwd().realPathFileAlloc(io, top, scratch),
        .common = try std.Io.Dir.cwd().realPathFileAlloc(io, common, scratch),
    };
}

fn worktreePaths(
    allocator: std.mem.Allocator,
    output: []const u8,
    worktrees_max: usize,
) ![][]const u8 {
    return worktreePathsObserved(allocator, output, worktrees_max, null);
}

fn worktreePathsObserved(
    allocator: std.mem.Allocator,
    output: []const u8,
    worktrees_max: usize,
    observed: ?*usize,
) ![][]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(allocator);
    var fields = std.mem.splitScalar(u8, output, 0);
    while (fields.next()) |field| {
        if (!std.mem.startsWith(u8, field, "worktree ")) continue;
        if (paths.items.len == worktrees_max) {
            if (observed) |count| {
                var total: usize = paths.items.len + 1;
                while (fields.next()) |remaining| {
                    if (std.mem.startsWith(u8, remaining, "worktree ")) total += 1;
                }
                count.* = total;
            }
            return error.WorkspaceDiscoveryBoundExceeded;
        }
        try paths.append(allocator, field["worktree ".len..]);
    }
    if (paths.items.len == 0) return error.IncompleteWorkspaceDiscovery;
    return paths.toOwnedSlice(allocator);
}

pub fn discover(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: ?[]const u8,
    target: ?host.ContextValue,
    slot: []const u8,
    retired: []const []const u8,
    discover_archives: bool,
) !Sources {
    return discoverObserved(
        allocator,
        io,
        environment,
        selected,
        target,
        slot,
        retired,
        discover_archives,
        null,
    );
}

pub fn discoverObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: ?[]const u8,
    target: ?host.ContextValue,
    slot: []const u8,
    retired: []const []const u8,
    discover_archives: bool,
    diagnostic: ?*Diagnostic,
) !Sources {
    return discoverWithDiagnostics(
        allocator,
        io,
        environment,
        selected,
        target,
        slot,
        retired,
        discover_archives,
        diagnostic,
        null,
    );
}

pub fn discoverWithDiagnostics(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    selected: ?[]const u8,
    target: ?host.ContextValue,
    slot: []const u8,
    retired: []const []const u8,
    discover_archives: bool,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !Sources {
    if (diagnostic) |value| value.deinit(allocator);
    catalog.clearDiagnostic(catalog_diagnostic);
    try legacy.relative(slot);
    for (retired) |path| try legacy.relative(path);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    var roots: []const []const u8 = &.{};
    if (selected) |path| {
        var discovered = try treesForTargetWithDiagnostics(
            allocator,
            io,
            environment,
            path,
            target,
            diagnostic,
            catalog_diagnostic,
        );
        defer discovered.deinit();
        const copied = try owned.alloc([]const u8, discovered.roots.len);
        for (discovered.roots, copied) |root, *copy| copy.* = try owned.dupe(u8, root);
        roots = copied;
    }
    var result: std.ArrayList(preparation.Source) = .empty;
    try collectSourcesForRoots(
        allocator,
        owned,
        io,
        roots,
        target,
        slot,
        retired,
        &result,
        diagnostic,
        catalog_diagnostic,
    );
    if (target) |current| {
        if (discover_archives) try appendArchives(
            owned,
            allocator,
            io,
            current.store_root,
            slot,
            &result,
            catalog_diagnostic,
        );
    }
    const source_slice = try result.toOwnedSlice(owned);
    return .{ .arena = arena, .trees = roots, .sources = source_slice };
}

fn collectSourcesForRoots(
    allocator: std.mem.Allocator,
    owned: std.mem.Allocator,
    io: std.Io,
    roots: []const []const u8,
    target: ?host.ContextValue,
    slot: []const u8,
    retired: []const []const u8,
    result: *std.ArrayList(preparation.Source),
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !void {
    for (roots) |root| {
        try rejectRetiredRoot(allocator, owned, io, root, retired, diagnostic, catalog_diagnostic);
        const source = try sourceForRoot(
            allocator,
            owned,
            io,
            root,
            target,
            slot,
            diagnostic,
            catalog_diagnostic,
        ) orelse continue;
        try result.append(owned, source);
    }
}

fn rejectRetiredRoot(
    allocator: std.mem.Allocator,
    owned: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    retired: []const []const u8,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !void {
    for (retired) |path| {
        const full = try std.fs.path.join(owned, &.{ root, path });
        const exists = catalog.existsObserved(io, full, catalog_diagnostic) catch |err|
            return diagnosticError(allocator, diagnostic, root, err);
        if (exists) {
            return diagnosticError(
                allocator,
                diagnostic,
                root,
                error.RetiredSourceRequiresOwnerImporter,
            );
        }
    }
}

fn sourceForRoot(
    allocator: std.mem.Allocator,
    owned: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    target: ?host.ContextValue,
    slot: []const u8,
    diagnostic: ?*Diagnostic,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !?preparation.Source {
    const marker_path = try std.fs.path.join(owned, &.{ root, ".ledger-root.json" });
    var source: preparation.Source = .{ .root = root };
    var control: ?std.Io.Dir = null;
    defer if (control) |directory| directory.close(io);
    const marked = existsWithoutFollowing(io, marker_path, catalog_diagnostic) catch |err|
        return diagnosticError(allocator, diagnostic, root, err);
    if (marked) {
        const marker = catalog.readJsonObserved(
            Marker,
            allocator,
            io,
            marker_path,
            4096,
            catalog_diagnostic,
        ) catch |err| return diagnosticError(allocator, diagnostic, root, err);
        defer marker.deinit();
        if (!std.mem.eql(u8, marker.value.schema, "ledger-storage-root/v1"))
            return diagnosticError(allocator, diagnostic, root, error.InvalidSourceRootIdentity);
        control = catalog.checkedRootObserved(
            allocator,
            io,
            root,
            marker.value.store_id,
            catalog_diagnostic,
        ) catch |err| return diagnosticError(allocator, diagnostic, root, err);
        source.store_id = try owned.dupe(u8, marker.value.store_id);
    } else if (target != null) {
        const path = try std.fs.path.join(owned, &.{ root, ".ledger" });
        control = catalog.openDirectoryObserved(io, path, false, catalog_diagnostic) catch |err|
            switch (err) {
                error.FileNotFound => blk: {
                    catalog.clearDiagnostic(catalog_diagnostic);
                    break :blk null;
                },
                else => return diagnosticError(allocator, diagnostic, root, err),
            };
    }
    if (control) |directory| {
        const is_target = targetOwnsControl(
            allocator,
            io,
            target,
            directory,
            catalog_diagnostic,
        ) catch |err| return diagnosticError(allocator, diagnostic, target.?.store_root, err);
        if (is_target) return null;
    }
    catalog.checkCustodySymlinks(
        allocator,
        io,
        root,
        &.{slot},
        true,
        catalog_diagnostic,
    ) catch |err| return diagnosticError(allocator, diagnostic, root, err);
    return source;
}

fn diagnosticError(
    allocator: std.mem.Allocator,
    diagnostic: ?*Diagnostic,
    root: []const u8,
    err: anyerror,
) anyerror {
    const value = diagnostic orelse return err;
    const copied = allocator.dupe(u8, root) catch return error.OutOfMemory;
    value.deinit(allocator);
    value.* = .{ .source_root = copied, .error_code = @errorName(err) };
    return err;
}

fn diagnosticBoundError(
    allocator: std.mem.Allocator,
    diagnostic: ?*Diagnostic,
    root: []const u8,
    observed: usize,
    limit: usize,
    err: anyerror,
) anyerror {
    const value = diagnostic orelse return err;
    const copied = allocator.dupe(u8, root) catch return error.OutOfMemory;
    value.deinit(allocator);
    value.* = .{
        .source_root = copied,
        .error_code = @errorName(err),
        .observed = @intCast(observed),
        .limit = @intCast(limit),
    };
    return err;
}

fn appendArchives(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    slot: []const u8,
    sources: *std.ArrayList(preparation.Source),
    diagnostic: ?*catalog.Diagnostic,
) !void {
    const path = try std.fs.path.join(allocator, &.{ root, "legacy-archive" });
    const archive_dir = catalog.openDirectoryObserved(io, path, false, diagnostic) catch |err|
        switch (err) {
            error.FileNotFound => {
                catalog.clearDiagnostic(diagnostic);
                return;
            },
            else => return err,
        };
    defer archive_dir.close(io);
    const selected_slot = try std.fmt.allocPrint(allocator, ".ledger/{s}", .{slot});
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(slot, &hash, .{});
    const binding = try std.fmt.allocPrint(
        allocator,
        ".ledger/.bindings/{s}.jsonl",
        .{std.fmt.bytesToHex(hash, .lower)},
    );
    var selected: std.StringHashMapUnmanaged(void) = .empty;
    var total: u64 = 0;
    var flat_manifest: ?std.json.Parsed(std.json.Value) = null;
    defer if (flat_manifest) |parsed| parsed.deinit();
    var flat: ?[]const preparation.ArchiveTree = null;
    if (try catalog.existsAt(io, archive_dir, "manifest.json")) {
        flat_manifest = try readArchiveManifest(scratch, io, archive_dir, path, &total, diagnostic);
        flat = try selectArchiveTrees(
            allocator,
            io,
            flat_manifest.?.value,
            .flat,
            selected_slot,
            binding,
            path,
            &selected,
            diagnostic,
        );
    }
    const generations = try archiveGenerations(allocator, io, archive_dir, path, flat, diagnostic);
    try appendArchiveGenerations(
        allocator,
        scratch,
        io,
        archive_dir,
        path,
        generations,
        selected_slot,
        binding,
        &total,
        &selected,
        diagnostic,
    );
    const ordered = try allocator.alloc([]const u8, selected.count());
    var keys = selected.keyIterator();
    var index: usize = 0;
    while (keys.next()) |key| : (index += 1) ordered[index] = key.*;
    std.mem.sort([]const u8, ordered, {}, lessString);
    for (ordered) |original| try sources.append(allocator, .{ .root = original, .archive = true });
}

fn appendArchiveGenerations(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    archive_dir: std.Io.Dir,
    path: []const u8,
    generations: []const []const u8,
    selected_slot: []const u8,
    binding: []const u8,
    total: *u64,
    selected: *std.StringHashMapUnmanaged(void),
    diagnostic: ?*catalog.Diagnostic,
) !void {
    for (generations) |name| {
        const generation = catalog.openChildDirectory(io, archive_dir, name, false) catch |err|
            return catalog.failChild(diagnostic, path, name, err);
        defer generation.close(io);
        const trees_root = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, name });
        const parsed = try readArchiveManifest(
            scratch,
            io,
            generation,
            trees_root,
            total,
            diagnostic,
        );
        defer parsed.deinit();
        _ = try selectArchiveTrees(
            allocator,
            io,
            parsed.value,
            .generation,
            selected_slot,
            binding,
            trees_root,
            selected,
            diagnostic,
        );
    }
}

fn readArchiveManifest(
    scratch: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
    dir_path: []const u8,
    total: *u64,
    diagnostic: ?*catalog.Diagnostic,
) !std.json.Parsed(std.json.Value) {
    const bytes = catalog.readBytes(
        scratch,
        io,
        directory,
        "manifest.json",
        32 * 1024 * 1024,
    ) catch |err| return catalog.failChild(diagnostic, dir_path, "manifest.json", err);
    defer scratch.free(bytes);
    total.* += bytes.len;
    if (total.* > 2 * 1024 * 1024 * 1024) return error.ArchiveManifestByteBoundExceeded;
    return std.json.parseFromSlice(std.json.Value, scratch, bytes, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
    }) catch |err| return catalog.failChild(diagnostic, dir_path, "manifest.json", err);
}

fn noSymlinks(io: std.Io, path: []const u8) !bool {
    if (!std.fs.path.isAbsolute(path)) return error.StorageRootNotAbsolute;
    var dir = try std.Io.Dir.openDirAbsolute(io, "/", .{ .follow_symlinks = false });
    defer dir.close(io);
    var parts = std.fs.path.componentIterator(path);
    while (parts.next()) |component| {
        if (std.mem.eql(u8, component.name, ".") or
            std.mem.eql(u8, component.name, ".."))
            return error.InvalidStorageRootPath;
        const info = dir.statFile(
            io,
            component.name,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        if (info.kind == .sym_link) return error.SymlinkInSourcePath;
        if (parts.peekNext() == null) return true;
        const next = catalog.openChildDirectory(io, dir, component.name, false) catch |err|
            switch (err) {
                error.SymlinkComponent => return error.SymlinkInSourcePath,
                else => return err,
            };
        dir.close(io);
        dir = next;
    }
    return true;
}

fn existsWithoutFollowing(
    io: std.Io,
    path: []const u8,
    catalog_diagnostic: ?*catalog.Diagnostic,
) !bool {
    const parent_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const parent = catalog.openDirectoryObserved(
        io,
        parent_path,
        false,
        catalog_diagnostic,
    ) catch |err| switch (err) {
        error.FileNotFound => {
            catalog.clearDiagnostic(catalog_diagnostic);
            return false;
        },
        else => return err,
    };
    defer parent.close(io);
    return catalog.existsAt(io, parent, std.fs.path.basename(path));
}

fn selectArchiveTrees(
    allocator: std.mem.Allocator,
    io: std.Io,
    value: std.json.Value,
    layout: preparation.ArchiveLayout,
    selected_slot: []const u8,
    binding: []const u8,
    trees_root: []const u8,
    selected: *std.StringHashMapUnmanaged(void),
    diagnostic: ?*catalog.Diagnostic,
) ![]const preparation.ArchiveTree {
    const inventory = try preparation.archiveTrees(allocator, value, layout);
    for (inventory) |tree| {
        if (!archiveSelects(tree, selected_slot, binding)) continue;
        const original = try std.fmt.allocPrint(
            allocator,
            "{s}/worktree-{s}",
            .{ trees_root, tree.index },
        );
        try admitArchiveTree(
            allocator,
            io,
            original,
            selected_slot,
            binding,
            selected,
            diagnostic,
        );
    }
    return inventory;
}

fn archiveSelects(
    tree: preparation.ArchiveTree,
    selected_slot: []const u8,
    binding: []const u8,
) bool {
    return tree.entry(selected_slot) != null or tree.entry(binding) != null;
}

fn admitArchiveTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    original: []const u8,
    selected_slot: []const u8,
    binding: []const u8,
    selected: *std.StringHashMapUnmanaged(void),
    diagnostic: ?*catalog.Diagnostic,
) !void {
    try catalog.noSymlinksObserved(io, original, diagnostic);
    const control_path = try std.fs.path.join(allocator, &.{ original, ".ledger" });
    defer allocator.free(control_path);
    try catalog.noSymlinksObserved(io, control_path, diagnostic);
    const slot = if (std.mem.startsWith(u8, selected_slot, ".ledger/"))
        selected_slot[".ledger/".len..]
    else
        selected_slot;
    try catalog.checkCustodySymlinks(allocator, io, original, &.{slot}, true, diagnostic);
    const binding_path = try std.fs.path.join(allocator, &.{ original, binding });
    defer allocator.free(binding_path);
    try catalog.noSymlinksObserved(io, binding_path, diagnostic);
    try selected.put(allocator, original, {});
    if (selected.count() > archive_sources_max) return error.PreparationSourceBoundExceeded;
}

fn lessString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn testWrite(root: []const u8, name: []const u8, bytes: []const u8) !void {
    const allocator = std.testing.allocator;
    const parent = try std.fs.path.join(allocator, &.{ root, std.fs.path.dirname(name) orelse "" });
    defer allocator.free(parent);
    const dir = try catalog.openDirectory(std.testing.io, parent, true);
    defer dir.close(std.testing.io);
    const file = try dir.createFile(std.testing.io, std.fs.path.basename(name), .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
}

fn testGit(
    environment: *const std.process.Environ.Map,
    root: []const u8,
    arguments: []const []const u8,
) !void {
    const bytes = try workspace.git(
        std.testing.allocator,
        std.testing.io,
        environment,
        root,
        arguments,
    );
    defer std.testing.allocator.free(bytes);
}

test "discovery counts complete worktree fields against the selected operation's limit" {
    const allocator = std.testing.allocator;
    const row = "worktree /tmp/path with\nnewline\x00branch refs/heads/test\x00\x00";
    const rows: [owner_worktrees_max + 1][row.len]u8 = @splat(row.*);
    const listing = std.mem.asBytes(&rows);
    try std.testing.expectError(
        error.IncompleteWorkspaceDiscovery,
        worktreePaths(allocator, "HEAD abc\x00", owner_worktrees_max),
    );
    for ([_]usize{ legacy.worktrees_max, owner_worktrees_max }) |limit| {
        for ([_]usize{ limit - 1, limit }) |count| {
            const paths = try worktreePaths(allocator, listing[0 .. count * row.len], limit);
            defer allocator.free(paths);
            try std.testing.expectEqual(count, paths.len);
            try std.testing.expectEqualStrings("/tmp/path with\nnewline", paths[count - 1]);
        }
        try std.testing.expectError(
            error.WorkspaceDiscoveryBoundExceeded,
            worktreePaths(allocator, listing[0 .. (limit + 1) * row.len], limit),
        );
        var observed: usize = 0;
        try std.testing.expectError(
            error.WorkspaceDiscoveryBoundExceeded,
            worktreePathsObserved(allocator, listing[0 .. (limit + 1) * row.len], limit, &observed),
        );
        try std.testing.expectEqual(limit + 1, observed);
    }
    var observed_wide: usize = 0;
    try std.testing.expectError(
        error.WorkspaceDiscoveryBoundExceeded,
        worktreePathsObserved(
            allocator,
            listing[0 .. 267 * row.len],
            legacy.worktrees_max,
            &observed_wide,
        ),
    );
    try std.testing.expectEqual(@as(usize, 267), observed_wide);
    const plain_json = try std.json.Stringify.valueAlloc(allocator, Diagnostic{
        .source_root = "/repo",
        .error_code = "UnavailableWorktree",
    }, .{});
    defer allocator.free(plain_json);
    try std.testing.expectEqualStrings(
        "{\"source_root\":\"/repo\",\"error_code\":\"UnavailableWorktree\"}",
        plain_json,
    );
    const bound_json = try std.json.Stringify.valueAlloc(allocator, Diagnostic{
        .source_root = "/repo",
        .error_code = "WorkspaceDiscoveryBoundExceeded",
        .observed = 267,
        .limit = 128,
    }, .{});
    defer allocator.free(bound_json);
    try std.testing.expectEqualStrings(
        "{\"source_root\":\"/repo\",\"error_code\":\"WorkspaceDiscoveryBoundExceeded\"," ++
            "\"observed\":267,\"limit\":128}",
        bound_json,
    );
}

test "selected archive capacity is independent of live worktree discovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var selected: std.StringHashMapUnmanaged(void) = .empty;
    for (0..archive_sources_max + 1) |index| {
        const path = try std.fmt.allocPrint(allocator, "{s}/worktree-{d}", .{ root, index });
        if (index == archive_sources_max) {
            try std.testing.expectError(
                error.PreparationSourceBoundExceeded,
                admitArchiveTree(
                    allocator,
                    io,
                    path,
                    ".ledger/owner/events.jsonl",
                    ".ledger/.bindings/test.jsonl",
                    &selected,
                    null,
                ),
            );
        } else {
            try admitArchiveTree(
                allocator,
                io,
                path,
                ".ledger/owner/events.jsonl",
                ".ledger/.bindings/test.jsonl",
                &selected,
                null,
            );
            try std.testing.expectEqual(index + 1, selected.count());
        }
    }
}

test "host sources discovery is read only and retired evidence blocks native preparation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const parent = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer parent.close(io);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const temporary = std.fmt.bytesToHex(random, .lower);
    try parent.createDir(io, &temporary, .fromMode(0o700));
    defer parent.deleteTree(io, &temporary) catch |err| @panic(@errorName(err));
    const dir = try parent.openDir(io, &temporary, .{});
    defer dir.close(io);
    const root = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var plain = try discover(
        allocator,
        io,
        &environment,
        root,
        null,
        "owner/events.jsonl",
        &.{".retired.jsonl"},
        true,
    );
    defer plain.deinit();
    try std.testing.expectEqual(@as(usize, 1), plain.trees.len);
    try std.testing.expectEqual(@as(usize, 1), plain.sources.len);
    try std.testing.expect(plain.sources[0].store_id == null and !plain.sources[0].archive);
    try std.testing.expect(!try catalog.existsAt(io, dir, ".ledger"));
    try testWrite(root, ".retired.jsonl", "old owner material");
    try std.testing.expectError(
        error.RetiredSourceRequiresOwnerImporter,
        discover(
            allocator,
            io,
            &environment,
            root,
            null,
            "owner/events.jsonl",
            &.{".retired.jsonl"},
            true,
        ),
    );
    try dir.deleteFile(io, ".retired.jsonl");
    try dir.symLink(io, "/missing", ".ledger", .{});
    try std.testing.expectError(
        error.SymlinkInSourcePath,
        trees(allocator, io, &environment, root),
    );
}

test "host sources reject broken Git and preserve sibling identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try testInitializeGitFamily(root, tmp.dir, &environment);
    const linked = try std.fs.path.join(allocator, &.{ root, "linked" });
    defer allocator.free(linked);
    try testGit(&environment, root, &.{ "worktree", "add", "--detach", linked });
    try testWrite(
        linked,
        ".ledger-root.json",
        "{\"schema\":\"ledger-storage-root/v1\",\"store_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}",
    );
    try testWrite(linked, ".ledger/owner/events.jsonl", "");
    var found = try discover(
        allocator,
        io,
        &environment,
        root,
        null,
        "owner/events.jsonl",
        &.{},
        false,
    );
    defer found.deinit();
    try std.testing.expectEqual(@as(usize, 2), found.sources.len);
    try std.testing.expectEqualStrings(
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        found.sources[1].store_id.?,
    );
    try std.testing.expectError(
        error.ManagedRootRequiresRegistration,
        trees(allocator, io, &environment, linked),
    );
    try testWrite(
        linked,
        ".ledger-root.json",
        "{\"schema\":\"wrong\",\"store_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}",
    );
    try std.testing.expectError(
        error.InvalidSourceRootIdentity,
        discover(allocator, io, &environment, root, null, "owner/events.jsonl", &.{}, false),
    );
    try tmp.dir.deleteTree(io, "linked");
    try std.testing.expectError(
        error.UnavailableWorktree,
        trees(allocator, io, &environment, root),
    );
    try testMissingSourceDiagnostic(allocator, io, &environment, root, linked);
}

fn testMissingSourceDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    linked: []const u8,
) !void {
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    try std.testing.expectError(
        error.UnavailableWorktree,
        discoverObserved(
            allocator,
            io,
            environment,
            root,
            null,
            "owner/events.jsonl",
            &.{},
            false,
            &diagnostic,
        ),
    );
    try std.testing.expectEqualStrings(linked, diagnostic.source_root.?);
    try std.testing.expectEqualStrings("UnavailableWorktree", diagnostic.error_code.?);
    try std.testing.expect(!try catalog.exists(io, linked));
    const registered = try workspace.git(
        allocator,
        io,
        environment,
        root,
        &.{ "worktree", "list", "--porcelain", "-z" },
    );
    defer allocator.free(registered);
    try std.testing.expect(std.mem.indexOf(u8, registered, linked) != null);
    var empty = try discoverObserved(
        allocator,
        io,
        environment,
        null,
        null,
        "owner/events.jsonl",
        &.{},
        false,
        &diagnostic,
    );
    defer empty.deinit();
    try std.testing.expect(diagnostic.source_root == null and diagnostic.error_code == null);
}

test "host sources exclude the physical target and retain independently copied identities" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try testInitializeGitFamily(root, tmp.dir, &environment);
    const linked = try std.fs.path.join(allocator, &.{ root, "linked" });
    defer allocator.free(linked);
    try testGit(&environment, root, &.{ "worktree", "add", "--detach", linked });
    const marker = "{\"schema\":\"ledger-storage-root/v1\"," ++
        "\"store_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}";
    try testWrite(root, ".ledger-root.json", marker);
    try tmp.dir.createDir(io, ".ledger", .fromMode(0o700));
    const alias = try std.fmt.allocPrint(allocator, "{s}/", .{root});
    defer allocator.free(alias);
    var target = try host.context(
        allocator,
        alias,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        null,
        null,
        false,
        true,
    );
    defer target.deinit();
    var discovered = try discover(
        allocator,
        io,
        &environment,
        linked,
        target.value,
        "owner/events.jsonl",
        &.{},
        false,
    );
    defer discovered.deinit();
    try std.testing.expectEqual(@as(usize, 2), discovered.trees.len);
    try std.testing.expectEqualStrings(root, discovered.trees[0]);
    try std.testing.expectEqual(@as(usize, 1), discovered.sources.len);
    try std.testing.expectEqualStrings(linked, discovered.sources[0].root);
    try std.testing.expect(!try catalog.existsAt(io, tmp.dir, ".ledger/owner/events.jsonl"));
    try testCopiedSourceIdentity(allocator, io, &environment, root, linked, target.value, marker);
    try testSourceMarkerFailures(allocator, io, &environment, root, linked, target.value);
}

fn testCopiedSourceIdentity(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    linked: []const u8,
    target: host.ContextValue,
    marker: []const u8,
) !void {
    try testWrite(linked, ".ledger-root.json", marker);
    try testWrite(linked, ".ledger/owner/events.jsonl", "copied evidence\n");
    var copied = try discover(
        allocator,
        io,
        environment,
        root,
        target,
        "owner/events.jsonl",
        &.{},
        false,
    );
    defer copied.deinit();
    try std.testing.expectEqual(@as(usize, 2), copied.trees.len);
    try std.testing.expectEqual(@as(usize, 1), copied.sources.len);
    try std.testing.expectEqualStrings(linked, copied.sources[0].root);
    try std.testing.expectEqualStrings(target.store_id, copied.sources[0].store_id.?);
    try std.testing.expectError(
        error.ManagedRootRequiresRegistration,
        treesForTargetObserved(allocator, io, environment, linked, target, null),
    );
}

fn testSourceMarkerFailures(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    linked: []const u8,
    target: host.ContextValue,
) !void {
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    try testWrite(
        linked,
        ".ledger-root.json",
        "{\"schema\":\"wrong\",\"store_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}",
    );
    try std.testing.expectError(
        error.InvalidSourceRootIdentity,
        discoverObserved(
            allocator,
            io,
            environment,
            root,
            target,
            "owner/events.jsonl",
            &.{},
            false,
            &diagnostic,
        ),
    );
    try std.testing.expectEqualStrings(
        "InvalidSourceRootIdentity",
        diagnostic.error_code orelse "missing-source-diagnostic",
    );
    try std.testing.expect(diagnostic.source_root != null);
    try std.testing.expectEqualStrings(linked, diagnostic.source_root.?);
    try testWrite(
        root,
        ".ledger-root.json",
        "{\"schema\":\"ledger-storage-root/v1\"," ++
            "\"store_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}",
    );
    try std.testing.expectError(
        error.StorageRootIdentityMismatch,
        discoverObserved(
            allocator,
            io,
            environment,
            root,
            target,
            "owner/events.jsonl",
            &.{},
            false,
            &diagnostic,
        ),
    );
    try std.testing.expectEqualStrings(root, diagnostic.source_root.?);
    try std.testing.expectEqualStrings("StorageRootIdentityMismatch", diagnostic.error_code.?);
}

test "host sources attribute retired source refusals to the known root" {
    var temporary = try workspace.testPlainDirectory();
    defer temporary.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try temporary.dir.writeFile(io, .{ .sub_path = "retired.jsonl", .data = "retained history\n" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var diagnostic: Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    try std.testing.expectError(error.RetiredSourceRequiresOwnerImporter, discoverObserved(
        allocator,
        io,
        &environment,
        root,
        null,
        "owner/events.jsonl",
        &.{"retired.jsonl"},
        false,
        &diagnostic,
    ));
    try std.testing.expectEqualStrings(
        "RetiredSourceRequiresOwnerImporter",
        diagnostic.error_code orelse "missing-source-diagnostic",
    );
    try std.testing.expect(diagnostic.source_root != null);
    try std.testing.expectEqualStrings(root, diagnostic.source_root.?);
    const bytes = try temporary.dir.readFileAlloc(io, "retired.jsonl", allocator, .limited(1024));
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("retained history\n", bytes);
}

test "host sources select archived events and bindings without unrelated reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try host.context(
        allocator,
        root,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        null,
        null,
        false,
        false,
    );
    defer target.deinit();
    const slot = "owner/events.jsonl";
    try testArchiveManifest(root, slot);
    var found = try discover(allocator, io, &environment, null, target.value, slot, &.{}, true);
    defer found.deinit();
    try std.testing.expectEqual(@as(usize, 0), found.trees.len);
    try std.testing.expectEqual(@as(usize, 2), found.sources.len);
    try std.testing.expect(found.sources[0].archive and found.sources[1].archive);
    try std.testing.expect(std.mem.endsWith(u8, found.sources[0].root, "worktree-0"));
    var skipped = try discover(allocator, io, &environment, null, target.value, slot, &.{}, false);
    defer skipped.deinit();
    try std.testing.expectEqual(@as(usize, 0), skipped.sources.len);
    try testWrite(
        root,
        "legacy-archive/a/manifest.json",
        "{\"schema\":\"ledger-legacy-archive/v1\",\"sources\":{\"../escape\":{\"entries\":{}}}}",
    );
    try std.testing.expectError(
        error.InvalidArchiveWorktreeIndex,
        discover(allocator, io, &environment, null, target.value, slot, &.{}, true),
    );
    try testWrite(
        root,
        "legacy-archive/a/manifest.json",
        "{\"schema\":\"ledger-legacy-archive/v1\"," ++
            "\"sources\":{\"0\":{\"entries\":{\".ledger/owner/events.jsonl\":42}}}}",
    );
    try std.testing.expectError(
        error.InvalidArchiveEntry,
        discover(allocator, io, &environment, null, target.value, slot, &.{}, true),
    );
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = arena.allocator();
    var oversized: std.json.ArrayHashMap(struct { entries: std.json.ArrayHashMap(u8) = .{} }) = .{};
    for (0..129) |index| try oversized.map.put(
        owned,
        try std.fmt.allocPrint(owned, "{d}", .{index}),
        .{},
    );
    const too_many = try legacy.canonicalAlloc(
        allocator,
        .{ .schema = "ledger-legacy-archive/v1", .sources = oversized },
    );
    defer allocator.free(too_many);
    try testWrite(root, "legacy-archive/a/manifest.json", too_many);
    try std.testing.expectError(
        error.InvalidArchiveManifest,
        discover(allocator, io, &environment, null, target.value, slot, &.{}, true),
    );
}

fn testInitializeGitFamily(
    root: []const u8,
    dir: std.Io.Dir,
    environment: *const std.process.Environ.Map,
) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try testWrite(root, ".git", "gitdir: /missing/repository\n");
    try std.testing.expectError(
        error.UnverifiableGitFamily,
        trees(allocator, io, environment, root),
    );
    try dir.deleteFile(io, ".git");
    try testGit(environment, root, &.{ "init", "-q" });
    try testGit(
        environment,
        root,
        &.{
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "commit",
            "--allow-empty",
            "-qm",
            "fixture",
        },
    );
}

fn testArchiveManifest(root: []const u8, slot: []const u8) !void {
    const allocator = std.testing.allocator;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(slot, &hash, .{});
    const manifest = try std.fmt.allocPrint(
        allocator,
        "{{\"schema\":\"ledger-legacy-archive/v1\",\"sources\":{{" ++
            "\"0\":{{\"entries\":{{\".ledger/owner/events.jsonl\":{{\"kind\":\"file\"}}," ++
            "\".ledger/other\":{{\"kind\":\"file\"}}}}}}," ++
            "\"1\":{{\"entries\":{{\".ledger/.bindings/{s}.jsonl\":{{\"kind\":\"file\"}}}}}}," ++
            "\"2\":{{\"entries\":{{\".ledger/unrelated\":{{\"kind\":\"file\"}}}}}}}}}}",
        .{std.fmt.bytesToHex(hash, .lower)},
    );
    defer allocator.free(manifest);
    try testWrite(root, "legacy-archive/a/manifest.json", manifest);
}

fn archiveGenerations(
    allocator: std.mem.Allocator,
    io: std.Io,
    archive_dir: std.Io.Dir,
    archive_path: []const u8,
    flat: ?[]const preparation.ArchiveTree,
    diagnostic: ?*catalog.Diagnostic,
) ![]const []const u8 {
    var generations: std.ArrayList([]const u8) = .empty;
    var iterator = archive_dir.iterate();
    var observed: usize = 0;
    while (try iterator.next(io)) |entry| {
        observed += 1;
        if (observed > 100000) return error.ArchiveManifestBoundExceeded;
        if (unpublishedArchive(entry.name)) continue;
        if (flat) |inventory| {
            if (flatArchiveMember(inventory, entry.name)) continue;
        }
        if (generations.items.len == archive_sources_max) return error.ArchiveManifestBoundExceeded;
        const generation = catalog.openChildDirectory(io, archive_dir, entry.name, false) catch |e|
            return catalog.failChild(diagnostic, archive_path, entry.name, e);
        generation.close(io);
        try generations.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, generations.items, {}, lessString);
    return generations.toOwnedSlice(allocator);
}

fn flatArchiveMember(inventory: []const preparation.ArchiveTree, name: []const u8) bool {
    if (std.mem.eql(u8, name, "manifest.json")) return true;
    const prefix = "worktree-";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    for (inventory) |tree| {
        if (std.mem.eql(u8, tree.index, name[prefix.len..])) return true;
    }
    return false;
}

fn unpublishedArchive(name: []const u8) bool {
    const prefix = ".archiving-";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    if (name.len == prefix.len + 8) {
        for (name[prefix.len..]) |byte| {
            if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'z') and byte != '_')
                return false;
        }
        return true;
    }
    if (name.len != prefix.len + 32) return false;
    for (name[prefix.len..]) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

test "host archive discovery retains old stages beside valid generations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var target = try host.context(
        allocator,
        root,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        null,
        null,
        false,
        false,
    );
    defer target.deinit();
    const slot = "owner/events.jsonl";
    try testArchiveManifest(root, slot);
    const native = "legacy-archive/.archiving-0123456789abcdef0123456789abcdef/partial";
    const python_stage = "legacy-archive/.archiving-a1b2c3d_/partial";
    try testWrite(root, native, "retain native stage");
    try testWrite(root, python_stage, "retain Python stage");
    var found = try discover(allocator, io, &environment, null, target.value, slot, &.{}, true);
    defer found.deinit();
    try std.testing.expectEqual(@as(usize, 2), found.sources.len);
    try std.testing.expect(found.sources[0].archive and found.sources[1].archive);
    for (&[_][]const u8{ native, python_stage }) |path| {
        const bytes = try catalog.readBytes(allocator, io, tmp.dir, path, 128);
        defer allocator.free(bytes);
        try std.testing.expect(std.mem.startsWith(u8, bytes, "retain "));
    }
    try testWrite(root, "legacy-archive/.archiving-unknown/partial", "unclassified");
    try std.testing.expectError(
        error.FileNotFound,
        discover(allocator, io, &environment, null, target.value, slot, &.{}, true),
    );
}

const TestArchive = struct {
    const slot = "owner/events.jsonl";
    const manifest_path = "legacy-archive/manifest.json";
    const retained_path = "legacy-archive/worktree-0/.ledger/owner/events.jsonl";

    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    environment: std.process.Environ.Map,
    target: host.Context,

    fn init(self: *TestArchive) !void {
        const allocator = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        errdefer allocator.free(self.root);
        self.environment = std.process.Environ.Map.init(allocator);
        errdefer self.environment.deinit();
        const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        self.target = try host.context(allocator, self.root, id, null, null, false, false);
        errdefer self.target.deinit();
        try testArchiveManifest(self.root, slot);
        try testWrite(self.root, retained_path, "retain original evidence\n");
    }

    fn deinit(self: *TestArchive) void {
        self.target.deinit();
        self.environment.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn manifest(self: *TestArchive, bytes: []const u8) !void {
        try testWrite(self.root, manifest_path, bytes);
    }

    fn discover(self: *TestArchive, archives: bool) !Sources {
        return discoverObserved(
            std.testing.allocator,
            std.testing.io,
            &self.environment,
            null,
            self.target.value,
            slot,
            &.{},
            archives,
            null,
        );
    }
};

test "host archive discovery selects flat inventory trees beside generations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var archive: TestArchive = undefined;
    try archive.init();
    defer archive.deinit();
    try archive.manifest("{\"schema\":\"ledger-legacy-archive/v1\"}");
    try std.testing.expectError(error.InvalidArchiveManifest, archive.discover(true));

    try archive.manifest("{\"schema\":\"ledger-legacy-archive/v1\",\"worktrees\":[" ++
        "{\"directory\":\"worktree-0\",\"entries\":{\".ledger/other\":{\"kind\":\"file\"}}}]}");
    var generations = try archive.discover(true);
    defer generations.deinit();
    try std.testing.expectEqual(@as(usize, 2), generations.sources.len);
    for (generations.sources) |source| {
        try std.testing.expect(source.archive);
        try std.testing.expect(std.mem.indexOf(u8, source.root, "/legacy-archive/a/") != null);
    }

    const owned = "{\"schema\":\"ledger-legacy-archive/v1\",\"worktrees\":[" ++
        "{\"directory\":\"worktree-0\",\"entries\":{" ++
        "\".ledger/owner/events.jsonl\":{\"kind\":\"file\",\"sha256\":\"0\"}}}]}";
    try archive.manifest(owned);
    var found = try archive.discover(true);
    defer found.deinit();
    try std.testing.expectEqual(@as(usize, 3), found.sources.len);
    const flat_root = try std.fs.path.join(
        allocator,
        &.{ archive.root, "legacy-archive/worktree-0" },
    );
    defer allocator.free(flat_root);
    try std.testing.expectEqualStrings(flat_root, found.sources[2].root);
    try std.testing.expect(found.sources[2].archive);
    const directory = archive.tmp.dir;
    const saved = try catalog.readBytes(allocator, io, directory, TestArchive.manifest_path, 4096);
    defer allocator.free(saved);
    try std.testing.expectEqualStrings(owned, saved);
    const retained_path = TestArchive.retained_path;
    const retained = try catalog.readBytes(allocator, io, directory, retained_path, 4096);
    defer allocator.free(retained);
    try std.testing.expectEqualStrings("retain original evidence\n", retained);
    var skipped = try archive.discover(false);
    defer skipped.deinit();
    try std.testing.expectEqual(@as(usize, 0), skipped.sources.len);
}

test "host archive discovery reads null entries as absent" {
    const allocator = std.testing.allocator;
    var archive: TestArchive = undefined;
    try archive.init();
    defer archive.deinit();
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(TestArchive.slot, &hash, .{});
    const binding = try std.fmt.allocPrint(
        allocator,
        ".ledger/.bindings/{s}.jsonl",
        .{std.fmt.bytesToHex(hash, .lower)},
    );
    defer allocator.free(binding);
    const tree = "{{\"schema\":\"ledger-legacy-archive/v1\",\"worktrees\":[" ++
        "{{\"directory\":\"worktree-0\",\"entries\":{{\".ledger/owner/events.jsonl\":null,";
    const absent = try std.fmt.allocPrint(allocator, tree ++ "\"{s}\":null}}}}]}}", .{binding});
    defer allocator.free(absent);
    try archive.manifest(absent);
    var unselected = try archive.discover(true);
    defer unselected.deinit();
    try std.testing.expectEqual(@as(usize, 2), unselected.sources.len);
    const present = try std.fmt.allocPrint(
        allocator,
        tree ++ "\"{s}\":{{\"kind\":\"file\"}}}}}}]}}",
        .{binding},
    );
    defer allocator.free(present);
    try archive.manifest(present);
    var selected = try archive.discover(true);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 3), selected.sources.len);
}

test "host archive discovery rejects unlisted and malformed flat inventory" {
    const io = std.testing.io;
    var archive: TestArchive = undefined;
    try archive.init();
    defer archive.deinit();
    try archive.manifest("{\"schema\":\"ledger-legacy-archive/v1\",\"worktrees\":[" ++
        "{\"directory\":\"worktree-0\",\"entries\":{}}]}");
    try testWrite(archive.root, "legacy-archive/worktree-1/.ledger/other", "unlisted\n");
    try std.testing.expectError(error.FileNotFound, archive.discover(true));
    try archive.manifest("{\"schema\":\"ledger-legacy-archive/v1\",\"worktrees\":[" ++
        "{\"directory\":\"worktree-0\",\"entries\":{}}," ++
        "{\"directory\":\"worktree-1\",\"entries\":{}}]}");
    var listed = try archive.discover(true);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 2), listed.sources.len);

    const prefix = "{\"schema\":\"ledger-legacy-archive/v1\",\"worktrees\":[";
    const tree = "{\"directory\":\"worktree-0\",\"entries\":{}}";
    const invalid = [_]struct { manifest: []const u8, expected: anyerror }{
        .{
            .manifest = prefix ++ "{\"directory\":\"../escape\",\"entries\":{}}]}",
            .expected = error.InvalidArchiveWorktreeIndex,
        },
        .{
            .manifest = prefix ++ tree ++ "," ++ tree ++ "]}",
            .expected = error.InvalidArchiveManifest,
        },
        .{
            .manifest = prefix ++ "{\"directory\":\"worktree-0\"}]}",
            .expected = error.InvalidArchiveSourceInventory,
        },
        .{
            .manifest = prefix ++ "{\"directory\":\"worktree-0\"," ++
                "\"entries\":{\".ledger/owner/events.jsonl\":42}}]}",
            .expected = error.InvalidArchiveEntry,
        },
        .{
            .manifest = prefix ++ tree ++ ",{\"directory\":\"worktree-1\"," ++
                "\"entries\":{\".ledger/other\":42}}]}",
            .expected = error.InvalidArchiveEntry,
        },
        .{
            .manifest = prefix ++ tree ++ "],\"sources\":{}}",
            .expected = error.InvalidArchiveManifest,
        },
        .{ .manifest = "[]", .expected = error.InvalidArchiveManifest },
    };
    for (invalid) |case| {
        try archive.manifest(case.manifest);
        try std.testing.expectError(case.expected, archive.discover(true));
    }
    try archive.tmp.dir.deleteFile(io, TestArchive.manifest_path);
    try archive.tmp.dir.symLink(io, "a/manifest.json", TestArchive.manifest_path, .{});
    try std.testing.expectError(error.SymlinkComponent, archive.discover(true));
}

test "archive discovery classifies symlinked generation directories as SymlinkComponent" {
    const io = std.testing.io;
    var archive: TestArchive = undefined;
    try archive.init();
    defer archive.deinit();
    try archive.tmp.dir.createDirPath(io, "outside");
    try archive.tmp.dir.symLink(
        io,
        "../outside",
        "legacy-archive/linked-gen",
        .{ .is_directory = true },
    );
    var diagnostic = catalog.Diagnostic.init(std.testing.allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(
        error.SymlinkComponent,
        discoverWithDiagnostics(
            std.testing.allocator,
            io,
            &archive.environment,
            null,
            archive.target.value,
            TestArchive.slot,
            &.{},
            true,
            null,
            &diagnostic,
        ),
    );
    const bad_gen = try std.fs.path.join(
        std.testing.allocator,
        &.{ archive.root, "legacy-archive", "linked-gen" },
    );
    defer std.testing.allocator.free(bad_gen);
    try std.testing.expectEqualStrings(bad_gen, diagnostic.path.?);
    try archive.tmp.dir.deleteFile(io, "legacy-archive/linked-gen");
    try archive.tmp.dir.writeFile(
        io,
        .{ .sub_path = "legacy-archive/stray-file", .data = "x" },
    );
    try std.testing.expectError(error.NotDir, archive.discover(true));
}

test "archive tree admission rejects symlinked archived slot and binding with diagnostic path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, "worktree-0/.ledger/owner");
    try tmp.dir.createDirPath(io, "worktree-0/.ledger/.bindings");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "../../../outside.jsonl", "worktree-0/.ledger/owner/events.jsonl", .{});
    const original = try std.fs.path.join(allocator, &.{ root, "worktree-0" });
    defer allocator.free(original);
    const bad_slot = try std.fs.path.join(
        allocator,
        &.{ original, ".ledger/owner/events.jsonl" },
    );
    defer allocator.free(bad_slot);
    var selected: std.StringHashMapUnmanaged(void) = .empty;
    defer selected.deinit(allocator);
    var diagnostic = catalog.Diagnostic.init(allocator);
    defer diagnostic.deinit();
    try std.testing.expectError(error.SymlinkComponent, admitArchiveTree(
        allocator,
        io,
        original,
        ".ledger/owner/events.jsonl",
        ".ledger/.bindings/test.jsonl",
        &selected,
        &diagnostic,
    ));
    try std.testing.expectEqualStrings(bad_slot, diagnostic.path.?);
    try tmp.dir.deleteFile(io, "worktree-0/.ledger/owner/events.jsonl");
    try tmp.dir.symLink(
        io,
        "../../../outside.jsonl",
        "worktree-0/.ledger/.bindings/test.jsonl",
        .{},
    );
    const bad_binding = try std.fs.path.join(
        allocator,
        &.{ original, ".ledger/.bindings/test.jsonl" },
    );
    defer allocator.free(bad_binding);
    try std.testing.expectError(error.SymlinkComponent, admitArchiveTree(
        allocator,
        io,
        original,
        ".ledger/owner/events.jsonl",
        ".ledger/.bindings/test.jsonl",
        &selected,
        &diagnostic,
    ));
    try std.testing.expectEqualStrings(bad_binding, diagnostic.path.?);
}

test "live source discovery rejects retired leaf symlinks and inner custody symlinks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try workspace.testPlainDirectory();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, "ws/.ledger/owner");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.jsonl", .data = "{}\n" });
    try tmp.dir.symLink(io, "../outside.jsonl", "ws/.retired.jsonl", .{});
    const ws = try std.fs.path.join(allocator, &.{ root, "ws" });
    defer allocator.free(ws);
    const bad_retired = try std.fs.path.join(allocator, &.{ ws, ".retired.jsonl" });
    defer allocator.free(bad_retired);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var source_diag: Diagnostic = .{};
    defer source_diag.deinit(allocator);
    var cat_diag = catalog.Diagnostic.init(allocator);
    defer cat_diag.deinit();
    try std.testing.expectError(error.SymlinkComponent, discoverWithDiagnostics(
        allocator,
        io,
        &environment,
        ws,
        null,
        "owner/events.jsonl",
        &.{".retired.jsonl"},
        false,
        &source_diag,
        &cat_diag,
    ));
    try std.testing.expectEqualStrings(bad_retired, cat_diag.path.?);
    try std.testing.expectEqualStrings(ws, source_diag.source_root.?);
    try tmp.dir.deleteFile(io, "ws/.retired.jsonl");
    try tmp.dir.symLink(io, "../../../outside.jsonl", "ws/.ledger/owner/events.jsonl", .{});
    const bad_slot = try std.fs.path.join(allocator, &.{ ws, ".ledger/owner/events.jsonl" });
    defer allocator.free(bad_slot);
    try std.testing.expectError(error.SymlinkComponent, discoverWithDiagnostics(
        allocator,
        io,
        &environment,
        ws,
        null,
        "owner/events.jsonl",
        &.{},
        false,
        &source_diag,
        &cat_diag,
    ));
    try std.testing.expectEqualStrings(bad_slot, cat_diag.path.?);
    try std.testing.expectEqualStrings(ws, source_diag.source_root.?);
    try tmp.dir.deleteFile(io, "ws/.ledger/owner/events.jsonl");
    try tmp.dir.symLink(io, "../outside.jsonl", "ws/.ledger-root.json", .{});
    const bad_marker = try std.fs.path.join(allocator, &.{ ws, ".ledger-root.json" });
    defer allocator.free(bad_marker);
    try std.testing.expectError(error.SymlinkComponent, treesWithDiagnostics(
        allocator,
        io,
        &environment,
        ws,
        &source_diag,
        &cat_diag,
    ));
    try std.testing.expectEqualStrings(bad_marker, cat_diag.path.?);
    try std.testing.expectEqualStrings(ws, source_diag.source_root.?);
}
