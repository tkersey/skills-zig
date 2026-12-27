const std = @import("std");
const audit_module = @import("audit.zig");
const limits = @import("limits.zig");

const git_override_vars = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",
    "GIT_SHALLOW_FILE",
    "GIT_CEILING_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_QUARANTINE_PATH",
    "GIT_ATTR_SOURCE",
};

const TreeEntry = struct {
    oid: []const u8,
    path: []const u8,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    environment: *const std.process.Environ.Map,
    writer: anytype,
    requested_head: []const u8,
    audit: *audit_module.Audit,
) !void {
    var env = try sanitizeEnvironment(allocator, environment);
    defer env.deinit();

    const head = try verifyCleanHead(allocator, io, dir, &env, writer, requested_head);
    defer allocator.free(head);

    try rejectBinaryZigFiles(allocator, io, dir, &env, writer, head);

    const tree_listing = try runGitChecked(
        allocator,
        io,
        dir,
        &env,
        writer,
        &.{ "git", "ls-tree", "-r", "-z", "--full-tree", head },
        limits.tree_bytes_max,
    );
    defer allocator.free(tree_listing);

    var entries = try collectRegularZigEntries(
        allocator,
        io,
        dir,
        writer,
        tree_listing,
    );
    defer entries.deinit(allocator);
    if (entries.items.len == 0) {
        try writer.writeAll("TigerStyle requires at least one tracked Zig file.\n");
        return error.NoTrackedZigFiles;
    }

    for (entries.items) |entry| {
        try audit_module.countFile(audit);
        const blob = try runGitChecked(
            allocator,
            io,
            dir,
            &env,
            writer,
            &.{ "git", "cat-file", "blob", entry.oid },
            limits.file_bytes_max,
        );
        defer allocator.free(blob);
        try audit_module.source(allocator, writer, entry.path, blob, audit);
    }
}

pub fn sanitizeEnvironment(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var sanitized = try environment.clone(allocator);
    errdefer sanitized.deinit();
    for (git_override_vars) |key| {
        _ = sanitized.swapRemove(key);
    }
    try sanitized.put("GIT_NO_REPLACE_OBJECTS", "1");
    try sanitized.put("GIT_OPTIONAL_LOCKS", "0");
    return sanitized;
}

fn verifyCleanHead(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    writer: anytype,
    requested_head: []const u8,
) ![]u8 {
    const requested_sha = try resolveCommitSha(allocator, io, dir, env, writer, requested_head);
    defer allocator.free(requested_sha);
    const actual_sha = try resolveHeadSha(allocator, io, dir, env, writer);
    errdefer allocator.free(actual_sha);

    if (!std.mem.eql(u8, requested_sha, actual_sha)) {
        try writer.writeAll("TigerStyle requires HEAD to match the requested candidate.\n");
        return error.HeadMismatch;
    }

    const worktree_clean = try gitExitZero(
        allocator,
        io,
        dir,
        env,
        &.{ "git", "diff", "--quiet", "--no-ext-diff", "--no-textconv", actual_sha, "--" },
    );
    const index_clean = try gitExitZero(
        allocator,
        io,
        dir,
        env,
        &.{
            "git",
            "diff",
            "--cached",
            "--quiet",
            "--no-ext-diff",
            "--no-textconv",
            actual_sha,
            "--",
        },
    );
    if (!worktree_clean or !index_clean) {
        try writer.writeAll(
            "TigerStyle requires a clean committed candidate; commit tracked changes first.\n",
        );
        return error.DirtyCandidate;
    }
    return actual_sha;
}

pub fn resolveCommitSha(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    writer: anytype,
    revision: []const u8,
) ![]u8 {
    const rev_spec = try std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{revision});
    defer allocator.free(rev_spec);
    const output = try runGitChecked(
        allocator,
        io,
        dir,
        env,
        writer,
        &.{ "git", "rev-parse", "--verify", "--end-of-options", rev_spec },
        limits.revision_bytes_max,
    );
    defer allocator.free(output);
    return allocator.dupe(u8, std.mem.trim(u8, output, " \t\r\n"));
}

fn resolveHeadSha(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    writer: anytype,
) ![]u8 {
    const output = try runGitChecked(
        allocator,
        io,
        dir,
        env,
        writer,
        &.{ "git", "rev-parse", "--verify", "HEAD" },
        limits.revision_bytes_max,
    );
    defer allocator.free(output);
    return allocator.dupe(u8, std.mem.trim(u8, output, " \t\r\n"));
}

fn rejectBinaryZigFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    writer: anytype,
    head: []const u8,
) !void {
    const empty_out = try runGitChecked(
        allocator,
        io,
        dir,
        env,
        writer,
        &.{ "git", "hash-object", "-t", "tree", "/dev/null" },
        limits.revision_bytes_max,
    );
    defer allocator.free(empty_out);
    const empty_tree = std.mem.trim(u8, empty_out, " \t\r\n");

    const attr_flag = try std.fmt.allocPrint(allocator, "--attr-source={s}", .{head});
    defer allocator.free(attr_flag);

    const numstat = try runGitChecked(
        allocator,
        io,
        dir,
        env,
        writer,
        &.{
            "git",
            attr_flag,
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--numstat",
            "-z",
            empty_tree,
            head,
            "--",
            ":(glob)**/*.zig",
        },
        limits.tree_bytes_max,
    );
    defer allocator.free(numstat);

    var records = std.mem.splitScalar(u8, numstat, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        if (std.mem.startsWith(u8, record, "-\t-\t")) {
            try writer.print(
                "TigerStyle cannot audit a binary-classified Zig file: {s}\n",
                .{record[4..]},
            );
            return error.BinaryZigFile;
        }
    }
}

fn collectRegularZigEntries(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    writer: anytype,
    tree_listing: []const u8,
) !std.ArrayList(TreeEntry) {
    var entries: std.ArrayList(TreeEntry) = .empty;
    errdefer entries.deinit(allocator);

    var records = std.mem.splitScalar(u8, tree_listing, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, record, '\t') orelse return error.InvalidTreeEntry;
        const metadata = record[0..tab];
        const path = record[tab + 1 ..];
        if (!std.mem.endsWith(u8, path, ".zig")) continue;

        const first_space = std.mem.indexOfScalar(u8, metadata, ' ') orelse {
            return error.InvalidTreeEntry;
        };
        const last_space = std.mem.lastIndexOfScalar(u8, metadata, ' ') orelse {
            return error.InvalidTreeEntry;
        };
        const mode = metadata[0..first_space];
        const oid = metadata[last_space + 1 ..];

        const regular_mode = std.mem.eql(u8, mode, "100644") or std.mem.eql(u8, mode, "100755");
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch null;
        if (!regular_mode or stat == null or stat.?.kind != .file) {
            try writer.print("TigerStyle requires regular tracked Zig files: {s}\n", .{path});
            return error.NonRegularZigFile;
        }
        try entries.append(allocator, .{ .oid = oid, .path = path });
    }
    return entries;
}

pub fn readHeadBlob(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    writer: anytype,
    head_sha: []const u8,
    path: []const u8,
) ![]u8 {
    const listing = try runGitChecked(
        allocator,
        io,
        dir,
        env,
        writer,
        &.{ "git", "--literal-pathspecs", "ls-tree", "-z", "--full-tree", head_sha, "--", path },
        limits.tree_bytes_max,
    );
    defer allocator.free(listing);

    var records = std.mem.splitScalar(u8, listing, 0);
    const record = records.next() orelse return error.MissingHeadBlob;
    if (record.len == 0) return error.MissingHeadBlob;
    const tab = std.mem.indexOfScalar(u8, record, '\t') orelse return error.InvalidTreeEntry;
    const metadata = record[0..tab];
    const entry_path = record[tab + 1 ..];
    if (!std.mem.eql(u8, entry_path, path)) return error.MissingHeadBlob;

    const first_space = std.mem.indexOfScalar(u8, metadata, ' ') orelse {
        return error.InvalidTreeEntry;
    };
    const last_space = std.mem.lastIndexOfScalar(u8, metadata, ' ') orelse {
        return error.InvalidTreeEntry;
    };
    const mode = metadata[0..first_space];
    const oid = metadata[last_space + 1 ..];
    const regular_mode = std.mem.eql(u8, mode, "100644") or std.mem.eql(u8, mode, "100755");
    if (!regular_mode) {
        try writer.print("TigerStyle requires regular tracked Zig files: {s}\n", .{path});
        return error.NonRegularZigFile;
    }

    return runGitChecked(
        allocator,
        io,
        dir,
        env,
        writer,
        &.{ "git", "cat-file", "blob", oid },
        limits.file_bytes_max,
    );
}

pub fn runGitChecked(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    writer: anytype,
    argv: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .environ_map = env,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    defer allocator.free(result.stdout);
    const message = std.mem.trim(u8, result.stderr, " \t\r\n");
    try writer.print("git command failed: term={any} stderr={s}\n", .{ result.term, message });
    return error.GitCommandFailed;
}

fn gitExitZero(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !bool {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .environ_map = env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

fn testGit(dir: std.Io.Dir, argv: []const []const u8) !void {
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
}

fn initTestRepo(dir: std.Io.Dir) !void {
    try testGit(dir, &.{ "git", "init", "--quiet" });
    try testGit(dir, &.{ "git", "config", "user.name", "TigerStyle Test" });
    try testGit(dir, &.{ "git", "config", "user.email", "test@example.com" });
}

test "audit-commit audits raw blobs and rejects dirty candidates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initTestRepo(tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ok.zig",
        .data = "pub fn answer() u32 {\n    return 42;\n}\n",
    });
    try testGit(tmp.dir, &.{ "git", "add", "ok.zig" });
    try testGit(tmp.dir, &.{ "git", "commit", "--quiet", "-m", "init" });

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var audit = audit_module.Audit{};
    try run(std.testing.allocator, std.testing.io, tmp.dir, &env, &output.writer, "HEAD", &audit);
    try std.testing.expectEqual(@as(u32, 1), audit.files);
    try std.testing.expectEqual(@as(u32, 0), audit.diagnostics);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ok.zig",
        .data = "pub fn answer() u32 {\n    return 43;\n}\n",
    });
    try std.testing.expectError(error.DirtyCandidate, run(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        &env,
        &output.writer,
        "HEAD",
        &audit,
    ));
}

test "audit-commit rejects symlinks, binary attributes, and empty repos" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initTestRepo(tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "README.md", .data = "no zig\n" });
    try testGit(tmp.dir, &.{ "git", "add", "README.md" });
    try testGit(tmp.dir, &.{ "git", "commit", "--quiet", "-m", "empty" });

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var audit = audit_module.Audit{};
    try std.testing.expectError(error.NoTrackedZigFiles, run(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        &env,
        &output.writer,
        "HEAD",
        &audit,
    ));

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "a.zig",
        .data = "pub fn f() void {}\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".gitattributes",
        .data = "*.zig binary\n",
    });
    try testGit(tmp.dir, &.{ "git", "add", "a.zig", ".gitattributes" });
    try testGit(tmp.dir, &.{ "git", "commit", "--quiet", "-m", "binary" });
    try std.testing.expectError(error.BinaryZigFile, run(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        &env,
        &output.writer,
        "HEAD",
        &audit,
    ));

    try tmp.dir.deleteFile(std.testing.io, ".gitattributes");
    try tmp.dir.symLink(std.testing.io, "a.zig", "link.zig", .{});
    try testGit(tmp.dir, &.{ "git", "rm", "--quiet", ".gitattributes" });
    try testGit(tmp.dir, &.{ "git", "add", "link.zig" });
    try testGit(tmp.dir, &.{ "git", "commit", "--quiet", "-m", "symlink" });
    try std.testing.expectError(error.NonRegularZigFile, run(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        &env,
        &output.writer,
        "HEAD",
        &audit,
    ));
}
