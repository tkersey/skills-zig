const std = @import("std");
const audit_module = @import("audit.zig");
const commit = @import("commit.zig");
const diff = @import("diff.zig");
const lex = @import("lex.zig");
const limits = @import("limits.zig");
const repository = @import("repository.zig");
const structure = @import("structure.zig");

const usage =
    \\tiger_style
    \\
    \\Usage:
    \\  tiger_style audit-commit [--head SHA] [FLAGS]
    \\  tiger_style audit-diff --base SHA --head SHA [FLAGS]
    \\  tiger_style audit-files [FLAGS] PATH...
    \\  tiger_style audit-repository
    \\
    \\Flags:
    \\  --forbid-global-capabilities
    \\  --allow-global-path PREFIX
    \\
    \\audit-commit reads raw Git blobs for every tracked Zig file in a clean commit.
    \\audit-diff audits added Zig lines and structurally audits new and modified Zig files.
;

const ParsedFlags = struct {
    forbid_global_capabilities: bool = false,
    allow_global_paths: [limits.allow_global_paths_max][]const u8 = undefined,
    allow_global_count: usize = 0,

    fn toStructureOptions(self: *const ParsedFlags) structure.Options {
        return .{
            .forbid_global_capabilities = self.forbid_global_capabilities,
            .allow_global_paths = self.allow_global_paths[0..self.allow_global_count],
        };
    }

    fn consume(self: *ParsedFlags, argv: []const []const u8, index: *usize) !bool {
        const argument = argv[index.*];
        if (std.mem.eql(u8, argument, "--forbid-global-capabilities")) {
            self.forbid_global_capabilities = true;
            return true;
        }
        if (std.mem.eql(u8, argument, "--allow-global-path")) {
            index.* += 1;
            if (index.* >= argv.len) return error.MissingAllowGlobalPath;
            if (self.allow_global_count == limits.allow_global_paths_max) {
                return error.AllowGlobalPathLimitExceeded;
            }
            self.allow_global_paths[self.allow_global_count] = argv[index.*];
            self.allow_global_count += 1;
            return true;
        }
        return false;
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_writer = std.Io.File.stdout().writer(init.io, &.{});
    const stdout = &stdout_writer.interface;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});
    const stderr = &stderr_writer.interface;

    if (argv.len < 2 or isHelp(argv[1])) {
        try stdout.writeAll(usage);
        return;
    }

    const dir = try std.Io.Dir.cwd().openDir(init.io, ".", .{});
    defer dir.close(init.io);

    var flags: ParsedFlags = .{};
    var audit = audit_module.Audit{};
    if (std.mem.eql(u8, argv[1], "audit-diff")) {
        const options = parseDiffOptions(argv, &flags) catch |err| {
            try stderr.print(
                "invalid audit-diff arguments: {s}\n\n{s}",
                .{ @errorName(err), usage },
            );
            std.process.exit(64);
        };
        audit.options = flags.toStructureOptions();
        try diff.run(allocator, init.io, dir, init.environ_map, stderr, options, &audit);
    } else if (std.mem.eql(u8, argv[1], "audit-commit")) {
        const head = parseCommitOptions(argv, &flags) catch |err| {
            try stderr.print(
                "invalid audit-commit arguments: {s}\n\n{s}",
                .{ @errorName(err), usage },
            );
            std.process.exit(64);
        };
        audit.options = flags.toStructureOptions();
        try commit.run(allocator, init.io, dir, init.environ_map, stderr, head, &audit);
    } else if (std.mem.eql(u8, argv[1], "audit-files")) {
        try runAuditFiles(allocator, init.io, dir, stderr, argv, &flags, &audit);
    } else if (std.mem.eql(u8, argv[1], "audit-repository")) {
        if (argv.len != 2) {
            try stderr.writeAll("audit-repository accepts no arguments\n\n");
            try stderr.writeAll(usage);
            std.process.exit(64);
        }
        const result = try repository.run(allocator, init.io, dir, stderr);
        try writeRepositorySummary(stderr, result);
        if (result.diagnostics > 0) std.process.exit(2);
        return;
    } else {
        try stderr.print("unknown command: {s}\n\n{s}", .{ argv[1], usage });
        std.process.exit(64);
    }

    try writeSummary(stderr, audit);
    if (audit.diagnostics > 0) std.process.exit(2);
}

fn writeRepositorySummary(
    writer: anytype,
    result: repository.Result,
) !void {
    if (result.diagnostics == 0) {
        try writer.print(
            "TigerStyle repository passed: checks={d} diagnostics=0\n",
            .{result.checks},
        );
    } else {
        try writer.print(
            "TigerStyle repository failed: checks={d} diagnostics={d}\n",
            .{ result.checks, result.diagnostics },
        );
    }
}

fn runAuditFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    writer: anytype,
    argv: []const []const u8,
    flags: *ParsedFlags,
    audit: *audit_module.Audit,
) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    var index: usize = 2;
    while (index < argv.len) : (index += 1) {
        const consumed = flags.consume(argv, &index) catch |err| {
            try writer.print("invalid audit-files flag: {s}\n\n{s}", .{ @errorName(err), usage });
            std.process.exit(64);
        };
        if (!consumed) try paths.append(allocator, argv[index]);
    }
    if (paths.items.len == 0) {
        try writer.writeAll("audit-files requires at least one path\n\n");
        try writer.writeAll(usage);
        std.process.exit(64);
    }
    audit.options = flags.toStructureOptions();
    for (paths.items) |path| {
        try audit_module.file(allocator, io, dir, writer, path, audit, true);
    }
}

fn isHelp(argument: []const u8) bool {
    return std.mem.eql(u8, argument, "--help") or
        std.mem.eql(u8, argument, "-h") or
        std.mem.eql(u8, argument, "help");
}

fn parseCommitOptions(argv: []const []const u8, flags: *ParsedFlags) ![]const u8 {
    var head: ?[]const u8 = null;
    var index: usize = 2;
    while (index < argv.len) : (index += 1) {
        if (try flags.consume(argv, &index)) continue;
        const argument = argv[index];
        if (std.mem.eql(u8, argument, "--head")) {
            index += 1;
            if (index >= argv.len or head != null) return error.InvalidHead;
            head = argv[index];
        } else {
            return error.UnknownArgument;
        }
    }
    const selected = head orelse "HEAD";
    if (!revisionValid(selected)) return error.InvalidHead;
    return selected;
}

fn parseDiffOptions(argv: []const []const u8, flags: *ParsedFlags) !diff.Options {
    var base: ?[]const u8 = null;
    var head: ?[]const u8 = null;
    var index: usize = 2;

    while (index < argv.len) : (index += 1) {
        if (try flags.consume(argv, &index)) continue;
        const argument = argv[index];
        if (std.mem.eql(u8, argument, "--base")) {
            index += 1;
            if (index >= argv.len or base != null) return error.InvalidBase;
            base = argv[index];
        } else if (std.mem.eql(u8, argument, "--head")) {
            index += 1;
            if (index >= argv.len or head != null) return error.InvalidHead;
            head = argv[index];
        } else {
            return error.UnknownArgument;
        }
    }

    if (base == null) return error.MissingBase;
    if (head == null) return error.MissingHead;
    if (!revisionValid(base.?)) return error.InvalidBase;
    if (!revisionValid(head.?)) return error.InvalidHead;
    return .{ .base = base.?, .head = head.? };
}

fn revisionValid(revision: []const u8) bool {
    if (revision.len == 0 or revision.len > limits.revision_bytes_max) return false;
    if (revision[0] == '-') return false;
    for (revision) |byte| {
        if (std.ascii.isControl(byte) or std.ascii.isWhitespace(byte)) return false;
    }
    return true;
}

fn writeSummary(writer: anytype, audit: audit_module.Audit) !void {
    if (audit.diagnostics == 0) {
        try writer.print(
            "TigerStyle passed: files={d} lines={d} diagnostics=0\n",
            .{ audit.files, audit.lines },
        );
    } else {
        try writer.print(
            "TigerStyle failed: files={d} lines={d} diagnostics={d}\n",
            .{ audit.files, audit.lines, audit.diagnostics },
        );
    }
}

test "diff options require one base and one head" {
    var flags: ParsedFlags = .{};
    const valid = [_][]const u8{
        "tiger_style",
        "audit-diff",
        "--base",
        "a",
        "--head",
        "b",
        "--forbid-global-capabilities",
    };
    const options = try parseDiffOptions(&valid, &flags);
    try std.testing.expectEqualStrings("a", options.base);
    try std.testing.expectEqualStrings("b", options.head);
    try std.testing.expect(flags.forbid_global_capabilities);

    var missing_flags: ParsedFlags = .{};
    const missing = [_][]const u8{ "tiger_style", "audit-diff", "--base", "a" };
    try std.testing.expectError(error.MissingHead, parseDiffOptions(&missing, &missing_flags));

    var option_flags: ParsedFlags = .{};
    const option = [_][]const u8{
        "tiger_style",
        "audit-diff",
        "--base",
        "--output=unsafe",
        "--head",
        "b",
    };
    try std.testing.expectError(error.InvalidBase, parseDiffOptions(&option, &option_flags));
}

test "commit options default to HEAD and validate revisions" {
    var flags: ParsedFlags = .{};
    const defaults = [_][]const u8{ "tiger_style", "audit-commit" };
    try std.testing.expectEqualStrings("HEAD", try parseCommitOptions(&defaults, &flags));

    const bad = [_][]const u8{ "tiger_style", "audit-commit", "--head", "--bad" };
    try std.testing.expectError(error.InvalidHead, parseCommitOptions(&bad, &flags));
}

test "revision validation covers the byte boundary" {
    const at_limit = @as([limits.revision_bytes_max]u8, @splat('a'));
    const above_limit = @as([(limits.revision_bytes_max + 1)]u8, @splat('a'));
    try std.testing.expect(revisionValid(&at_limit));
    try std.testing.expect(!revisionValid(&above_limit));
    try std.testing.expect(!revisionValid("has space"));
    try std.testing.expect(!revisionValid(""));
}

test {
    _ = audit_module;
    _ = commit;
    _ = diff;
    _ = lex;
    _ = repository;
    _ = structure;
}
