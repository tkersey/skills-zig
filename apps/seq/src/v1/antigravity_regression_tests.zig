const std = @import("std");
const trace_core = @import("trace_core");
const antigravity_native = @import("antigravity_native.zig");
const native = @import("native.zig");
const structured = @import("structured.zig");
const trace_adapter = @import("trace_adapter.zig");

const testing = std.testing;
const allocator = testing.allocator;

const root_id = "a0000000-0000-4000-8000-000000000001";
const worker_id = "a0000000-0000-4000-8000-000000000002";
const sub_id = "a0000000-0000-4000-8000-000000000003";
const zst_id = "a0000000-0000-4000-8000-000000000004";

const root_rel = "brain/" ++ root_id ++ "/.system_generated/logs/transcript_full.jsonl";
const worker_rel = "brain/" ++ worker_id ++ "/.system_generated/logs/transcript_full.jsonl";
const sub_rel = "brain/" ++ sub_id ++ "/.system_generated/logs/transcript_full.jsonl";
const root_sidecar_rel = "brain/" ++ root_id ++ "/.system_generated/subagents/" ++
    worker_id ++ ".json";
const worker_sidecar_rel = "brain/" ++ worker_id ++ "/.system_generated/subagents/" ++
    sub_id ++ ".json";
const ann_rel = "annotations/" ++ root_id ++ ".pbtxt";

const fx_base = "fixtures/antigravity/";
const fx_root = @embedFile(fx_base ++ root_rel);
const fx_worker = @embedFile(fx_base ++ worker_rel);
const fx_sub = @embedFile(fx_base ++ sub_rel);
const fx_root_sidecar = @embedFile(fx_base ++ root_sidecar_rel);
const fx_worker_sidecar = @embedFile(fx_base ++ worker_sidecar_rel);
const fx_ann = @embedFile(fx_base ++ ann_rel);
const fx_zst = @embedFile(fx_base ++ "compressed.jsonl.zst");

fn writeFixtureFile(dir: std.Io.Dir, rel: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = rel, .data = bytes });
}

fn writeTreeFixture(dir: std.Io.Dir) !void {
    try writeFixtureFile(dir, root_rel, fx_root);
    try writeFixtureFile(dir, worker_rel, fx_worker);
    try writeFixtureFile(dir, sub_rel, fx_sub);
    try writeFixtureFile(dir, root_sidecar_rel, fx_root_sidecar);
    try writeFixtureFile(dir, worker_sidecar_rel, fx_worker_sidecar);
    try writeFixtureFile(dir, ann_rel, fx_ann);
}

test "antigravity 2-level tree: lineage, cwd, redaction, tokens, and structured values" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);

    const opts = trace_core.TraceParseOptions{
        .sidecar_dir = tmp.dir,
        .include_occurrences = true,
        .include_occurrence_payloads = true,
        .include_token_events = true,
        .include_raw = true,
    };
    var root_trace = try trace_core.parseSessionTrace(
        testing.io,
        tmp.dir,
        allocator,
        root_rel,
        opts,
    );
    defer root_trace.deinit(allocator);
    try testing.expectEqual(trace_core.TraceSource.antigravity, root_trace.source);
    try testing.expectEqualStrings(root_id, root_trace.session.session_id.?);
    try testing.expectEqualStrings("antigravity", root_trace.session.originator.?);
    try testing.expectEqualStrings("Audit \"seq\" adapter", root_trace.session.thread_name.?);
    try testing.expectEqualStrings("/Users/tk/work dir/repo", root_trace.session.cwd.?);
    try testing.expectEqual(@as(i64, 1), root_trace.session.spawned_worker_count);
    try testing.expectEqual(@as(usize, 3), root_trace.token_events.items.len);
    for (root_trace.occurrences.items) |occ| {
        if (occ.payload_json) |p| {
            try testing.expect(std.mem.indexOf(u8, p, "SECRET_THINKING") == null);
        }
        if (occ.text) |t| try testing.expect(std.mem.indexOf(u8, t, "SECRET_THINKING") == null);
    }
    const raw1 = root_trace.occurrences.items[1].raw_json.?;
    try testing.expect(std.mem.indexOf(u8, raw1, "SECRET_THINKING") != null);

    var index = try structured.build(allocator, &root_trace, true, .{});
    defer index.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), index.documents.items.len);
    var saw_ok = false;
    var saw_count = false;
    for (index.values.items) |val| {
        if (std.mem.eql(u8, val.json_pointer, "/status") and
            std.mem.eql(u8, val.scalar_value orelse "", "ok")) saw_ok = true;
        if (std.mem.eql(u8, val.json_pointer, "/count") and
            std.mem.eql(u8, val.scalar_value orelse "", "3")) saw_count = true;
    }
    try testing.expect(saw_ok and saw_count);

    var sub_trace = try trace_core.parseSessionTrace(testing.io, tmp.dir, allocator, sub_rel, opts);
    defer sub_trace.deinit(allocator);
    try testing.expect(sub_trace.session.is_external_worker);
    try testing.expect(sub_trace.session.parent_session_id == null);
    try testing.expectEqualStrings(worker_id, sub_trace.session.control_parent_session_id.?);
    try testing.expectEqualStrings(root_id, sub_trace.session.root_session_id.?);
    try testing.expectEqualStrings("/Users/tk/work dir/repo", sub_trace.session.cwd.?);
    try testing.expect(!sub_trace.session.lineage_conflict);
}

test "antigravity family expansion is bidirectional from root, worker, and subworker" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);

    for ([_][]const u8{ root_rel, worker_rel, sub_rel }, 0..) |selected, depth| {
        var reads = native.DiscoveryReads{};
        var family = (try native.antigravityFamilyPathsAlloc(
            allocator,
            testing.io,
            tmp.dir,
            selected,
            &reads,
        )).?;
        defer native.freePaths(allocator, &family);
        try testing.expectEqual(@as(usize, 3), family.items.len);
        try testing.expectEqualStrings(root_rel, family.items[0]);
        try testing.expectEqualStrings(worker_rel, family.items[1]);
        try testing.expectEqualStrings(sub_rel, family.items[2]);
        try testing.expectEqual(1, reads.opened);
        try testing.expectEqual(depth, reads.ancestor_opened);
    }

    try writeFixtureFile(
        tmp.dir,
        "plain.jsonl",
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"c\"}}\n",
    );
    var reads = native.DiscoveryReads{};
    const non_agy = try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        "plain.jsonl",
        &reads,
    );
    try testing.expect(non_agy == null);
}

test "pruned collection excludes antigravity noise while keeping claude subagents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const base_dir = "brain/" ++ root_id ++ "/.system_generated/";
    try writeFixtureFile(tmp.dir, base_dir ++ "logs/transcript.jsonl", fx_root);
    try writeFixtureFile(tmp.dir, base_dir ++ "logs/chunks/chunk-0.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, base_dir ++ "steps/step-0.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, base_dir ++ "messages/m.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, base_dir ++ "tasks/t.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, base_dir ++ "subagents/noise.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "brain/" ++ root_id ++ "/scratch/s.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "conversations/c.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "annotations/a.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "history.jsonl", "{}\n");
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ zst_id ++ "/.system_generated/logs/transcript_full.jsonl.zst",
        fx_zst,
    );

    var agy_paths = try antigravity_native.collectPrunedJsonlPaths(
        allocator,
        testing.io,
        tmp.dir,
        ".",
        true,
        .auto,
        1024,
        4096,
    );
    defer native.freePaths(allocator, &agy_paths);
    try testing.expectEqual(@as(usize, 4), agy_paths.items.len);
    for (agy_paths.items) |p| {
        try testing.expect(!std.mem.endsWith(u8, p, "/transcript.jsonl"));
        try testing.expect(std.mem.indexOf(u8, p, "chunks") == null);
        try testing.expect(std.mem.indexOf(u8, p, "history.jsonl") == null);
    }

    var claude_tmp = testing.tmpDir(.{});
    defer claude_tmp.cleanup();
    const claude_worker = "proj/" ++ root_id ++ "/subagents/agent-1.jsonl";
    try writeFixtureFile(claude_tmp.dir, "proj/" ++ root_id ++ ".jsonl", "{}\n");
    try writeFixtureFile(claude_tmp.dir, claude_worker, "{}\n");
    var claude_paths = try antigravity_native.collectPrunedJsonlPaths(
        allocator,
        testing.io,
        claude_tmp.dir,
        ".",
        true,
        .auto,
        1024,
        4096,
    );
    defer native.freePaths(allocator, &claude_paths);
    try testing.expectEqual(@as(usize, 2), claude_paths.items.len);
}

test "current-session env matrix and O(1) direct session probe vs walk oracle" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const app_root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app_root);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app_root);
    try env.put("ANTIGRAVITY_CONVERSATION_ID", worker_id);

    var direct = try native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .current = true, .environment = &env },
        true,
    );
    defer native.freePaths(allocator, &direct);
    try testing.expectEqual(@as(usize, 1), direct.items.len);
    try testing.expect(std.mem.endsWith(u8, direct.items[0], worker_rel));

    const explicit_brain = try std.fs.path.join(allocator, &.{ app_root, "brain" });
    defer allocator.free(explicit_brain);
    var walked = try native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .root = explicit_brain, .session_id = worker_id, .environment = &env },
        true,
    );
    defer native.freePaths(allocator, &walked);
    try testing.expectEqualStrings(direct.items[0], walked.items[0]);

    try env.put("CODEX_THREAD_ID", "codex-1");
    try testing.expectError(
        error.AmbiguousCurrentSessionSource,
        native.resolveTargetPaths(
            allocator,
            testing.io,
            std.Io.Dir.cwd(),
            .{ .current = true, .environment = &env },
            true,
        ),
    );
    var disambig = try native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .current = true, .source = .antigravity, .environment = &env },
        true,
    );
    defer native.freePaths(allocator, &disambig);
    try testing.expectEqualStrings(direct.items[0], disambig.items[0]);
    try testing.expectError(
        error.CurrentSessionUnavailable,
        native.resolveTargetPaths(
            allocator,
            testing.io,
            std.Io.Dir.cwd(),
            .{ .current = true, .source = .claude_code, .environment = &env },
            true,
        ),
    );
}

test "antigravity session-graph dot deduplicates child edges and flags conflicts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const app_root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app_root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app_root);

    var dot_out: std.Io.Writer.Allocating = .init(allocator);
    defer dot_out.deinit();
    _ = try native.run(
        allocator,
        &env,
        .session_graph,
        &.{ "--source", "antigravity", "--format", "dot" },
        &dot_out.writer,
        testing.io,
        std.Io.Dir.cwd(),
        null,
    );
    const dot = dot_out.written();
    try testing.expect(std.mem.startsWith(u8, dot, "digraph antigravity_sessions {\n"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, dot, " -> "));
    try testing.expect(std.mem.indexOf(u8, dot, "contradiction") == null);
}

test "antigravity sidecar digest sensitivity and corrupt sidecar conflict" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);

    var before = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .token_events },
        worker_rel,
        .{},
        null,
    );
    defer before.parsed.?.deinit(allocator);
    const digest_before = before.parsed.?.corpus_digest;
    const rec0 = before.parsed.?.trace.token_events.items[0].request_record.?;
    try testing.expectEqualStrings("here", rec0);

    try writeFixtureFile(
        tmp.dir,
        root_sidecar_rel,
        "{\"conversationId\":\"" ++ worker_id ++
            "\",\"state\":\"DONE\",\"workspaceUris\":[\"file:///other\"]}\n",
    );
    var after = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .token_events },
        worker_rel,
        .{},
        null,
    );
    defer after.parsed.?.deinit(allocator);
    try testing.expect(!std.mem.eql(u8, &digest_before, &after.parsed.?.corpus_digest));

    try writeFixtureFile(tmp.dir, root_sidecar_rel, "{corrupt");
    var corrupt = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .token_events },
        worker_rel,
        .{},
        null,
    );
    defer corrupt.parsed.?.deinit(allocator);
    try testing.expect(corrupt.parsed.?.trace.session.lineage_conflict);
    try testing.expect(corrupt.parsed.?.trace.antigravity_limitations.worker_parent_unread);
    try testing.expectEqualStrings(
        "unplaced",
        corrupt.parsed.?.trace.token_events.items[0].request_record.?,
    );
}

test "antigravity zst compressed transcript parses session identity and token usage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const zst_rel = "brain/" ++ zst_id ++ "/.system_generated/logs/transcript_full.jsonl.zst";
    try writeFixtureFile(tmp.dir, zst_rel, fx_zst);

    var zst_parsed = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .token_events },
        zst_rel,
        .{},
        null,
    );
    defer zst_parsed.parsed.?.deinit(allocator);
    try testing.expectEqualStrings(zst_id, zst_parsed.parsed.?.trace.session.session_id.?);
    const zst_tok = zst_parsed.parsed.?.trace.token_events.items[0].total_tokens.?;
    try testing.expectEqual(@as(i64, 12), zst_tok);
}

test "metadata fetched during selection preserves the source's encoded allowance" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bound = fx_root.len + fx_ann.len + 1;
    const bytes = try allocator.alloc(u8, 2 * bound + 1024 * 1024);
    defer allocator.free(bytes);
    const header = "\x28\xb5\x2f\xfd\x00\x40";
    const skip = bytes[0 .. bytes.len - header.len - 3 - fx_root.len];
    @memset(skip, 0);
    @memcpy(skip[0..4], "\x50\x2a\x4d\x18");
    std.mem.writeInt(u32, skip[4..8], @intCast(skip.len - 8), .little);
    const frame = bytes[skip.len..];
    @memcpy(frame[0..header.len], header);
    std.mem.writeInt(u24, frame[header.len..][0..3], fx_root.len * 8 + 1, .little);
    @memcpy(frame[header.len + 3 ..], fx_root);
    const path = root_rel ++ ".zst";
    try writeFixtureFile(tmp.dir, path, bytes);
    try writeFixtureFile(tmp.dir, ann_rel, fx_ann);
    const parse = trace_adapter.parseRelationsFileSelected;
    var probe = try parse(
        testing.io,
        tmp.dir,
        allocator,
        &.{.sessions},
        path,
        .{ .max_input_bytes = 0, .repo_probe_max_input_bytes = bound },
        .{ .repo = "/other" },
    );
    defer probe.parsed.?.deinit(allocator);
    try testing.expect(probe.deferred_antigravity_repo);
    try testing.expectEqualStrings("/Users/tk/work dir/repo", probe.parsed.?.trace.session.cwd.?);
    for ([_]?trace_adapter.SessionSelection{
        null, .{ .session_id = root_id }, .{ .repo = "/Users/tk" },
    }) |selection| {
        var selected = try parse(
            testing.io,
            tmp.dir,
            allocator,
            &.{.sessions},
            path,
            .{ .max_input_bytes = bound },
            selection,
        );
        defer selected.parsed.?.deinit(allocator);
        const title = selected.parsed.?.trace.session.thread_name.?;
        try testing.expectEqualStrings("Audit \"seq\" adapter", title);
        try testing.expectError(
            error.CompressedSessionInputByteBoundExceeded,
            parse(
                testing.io,
                tmp.dir,
                allocator,
                &.{.sessions},
                path,
                .{ .max_input_bytes = bound - 1, .repo_probe_max_input_bytes = bound },
                selection,
            ),
        );
    }
}

test "resolveSessionRepoMatch enforces max_input_bytes on plain and zst files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const zst_rel = "brain/" ++ zst_id ++ "/.system_generated/logs/transcript_full.jsonl.zst";
    try writeFixtureFile(tmp.dir, zst_rel, fx_zst);
    const repo = "/Users/tk/work dir/repo";
    for ([_][]const u8{ root_rel, zst_rel }) |path| {
        var identity = try trace_adapter.discoverSessionIdentity(
            testing.io,
            tmp.dir,
            allocator,
            path,
            .{},
            repo,
        );
        defer identity.deinit(allocator);
        try testing.expectError(
            error.ObservationInputByteBoundExceeded,
            trace_adapter.resolveSessionRepoMatch(
                testing.io,
                tmp.dir,
                allocator,
                path,
                .{ .max_input_bytes = 32 },
                repo,
                &identity,
            ),
        );
    }
}

test "pruned collection prunes antigravity noise when root targets conversation subdirs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const conv = "brain/" ++ root_id;
    const sys = conv ++ "/.system_generated";
    const logs = sys ++ "/logs";
    try writeFixtureFile(tmp.dir, logs ++ "/chunks/chunk-0.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, sys ++ "/steps/step-0.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, sys ++ "/subagents/noise.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, conv ++ "/scratch/s.jsonl", "{}\n");

    for ([_][]const u8{ conv, sys, logs }) |nested_root| {
        var paths = try antigravity_native.collectPrunedJsonlPaths(
            allocator,
            testing.io,
            tmp.dir,
            nested_root,
            true,
            .auto,
            1024,
            4096,
        );
        defer native.freePaths(allocator, &paths);
        try testing.expectEqual(@as(usize, 1), paths.items.len);
        try testing.expectEqualStrings(root_rel, paths.items[0]);
    }
}

test "parent-only observation binds parent-read child sidecars into corpus digest and bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);

    var before = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .session_edges },
        root_rel,
        .{},
        null,
    );
    defer before.parsed.?.deinit(allocator);
    const digest_before = before.parsed.?.corpus_digest;
    const mtime_before = before.parsed.?.antigravity_child_sidecars_mtime_digest.?;
    const bytes_before = before.parsed.?.metrics.bytes_read;
    try testing.expect(bytes_before > fx_root.len);
    try testing.expectEqualStrings(
        "IDLE",
        before.parsed.?.trace.graph_edges.items[0].worker_status.?,
    );

    try writeFixtureFile(
        tmp.dir,
        root_sidecar_rel,
        "{\"conversationId\":\"" ++ worker_id ++
            "\",\"subagentDescriptor\":{\"typeName\":\"research\",\"role\":\"Auditor\"}," ++
            "\"state\":\"RUNNING\",\"spawnStepIndex\":1," ++
            "\"workspaceUris\":[\"file:///Users/tk/work%20dir/repo\"]}\n",
    );
    var after = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .session_edges },
        root_rel,
        .{},
        null,
    );
    defer after.parsed.?.deinit(allocator);
    try testing.expectEqualStrings(
        "RUNNING",
        after.parsed.?.trace.graph_edges.items[0].worker_status.?,
    );
    try testing.expect(!std.mem.eql(u8, &digest_before, &after.parsed.?.corpus_digest));
    try testing.expect(after.parsed.?.antigravity_child_sidecars_mtime_digest != null);

    try tmp.dir.deleteFile(testing.io, root_sidecar_rel);
    var deleted = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{ .sessions, .session_edges },
        root_rel,
        .{},
        null,
    );
    defer deleted.parsed.?.deinit(allocator);
    try testing.expect(deleted.parsed.?.trace.graph_edges.items[0].worker_status == null);
    try testing.expect(!std.mem.eql(u8, &digest_before, &deleted.parsed.?.corpus_digest));
    const mtime_deleted = deleted.parsed.?.antigravity_child_sidecars_mtime_digest.?;
    try testing.expect(!std.mem.eql(u8, &mtime_before, &mtime_deleted));
}

test "non-edge observations skip child sidecars while keeping digest parity and spawn counts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    var sess = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{.sessions},
        root_rel,
        .{},
        null,
    );
    defer sess.parsed.?.deinit(allocator);
    var turns = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{.turns},
        root_rel,
        .{},
        null,
    );
    defer turns.parsed.?.deinit(allocator);
    try testing.expectEqualStrings(&sess.parsed.?.corpus_digest, &turns.parsed.?.corpus_digest);
    try testing.expectEqual(sess.parsed.?.metrics.bytes_read, turns.parsed.?.metrics.bytes_read);
    try testing.expect(sess.parsed.?.antigravity_child_sidecars_mtime_digest == null);
    try testing.expectEqual(@as(i64, 1), sess.parsed.?.trace.session.spawned_worker_count);
    try testing.expectEqual(@as(i64, 1), turns.parsed.?.trace.session.spawned_worker_count);
    try testing.expectEqual(@as(usize, 0), sess.parsed.?.trace.graph_edges.items.len);
}

test "explicit root time-window pruning probes each Antigravity transcript once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const brain = try tmp.dir.realPathFileAlloc(testing.io, "brain", allocator);
    defer allocator.free(brain);
    var reads = native.DiscoveryReads{};
    var paths = try native.resolveTargetPaths(allocator, testing.io, std.Io.Dir.cwd(), .{
        .root = brain,
        .until_ms = 2_000_000_000_000,
        .discovery_reads = &reads,
    }, false);
    defer native.freePaths(allocator, &paths);
    try testing.expectEqual(@as(usize, 3), paths.items.len);
    try testing.expectEqual(@as(usize, 3), reads.opened);
    try testing.expectEqual(@as(usize, 3), reads.ancestor_opened);
}

test "Antigravity identity rejection counts an opened handle even before the first read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureFile(tmp.dir, root_rel, fx_root);
    const Reject = struct {
        fn realPath(_: ?*anyopaque, _: std.Io.File, _: []u8) std.Io.File.RealPathError!usize {
            return error.FileNotFound;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Reject.realPath;
    const io = std.Io{ .userdata = testing.io.userdata, .vtable = &vtable };
    const open = trace_core.antigravity_discovery.openTranscriptFile;
    try testing.expectError(error.FileNotFound, open(io, tmp.dir, root_rel));
    var reads = native.DiscoveryReads{};
    for ([_][]const u8{ root_rel, worker_rel }) |path| {
        const result = try antigravity_native.discoverAntigravityIdentity(
            allocator,
            io,
            tmp.dir,
            path,
            &reads,
        );
        try testing.expect(result == null);
        try testing.expectEqual(1, reads.opened);
        try testing.expectEqual(0, reads.ancestor_opened);
        try testing.expectEqual(0, reads.bytes);
    }
}

test "empty and absent Antigravity ancestors cost identical bytes but distinct opens" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    try writeFixtureFile(tmp.dir, root_rel, "");
    var previous: ?usize = null;
    for ([_]usize{ 1, 0 }) |expected| {
        if (expected == 0) try tmp.dir.deleteFile(testing.io, root_rel);
        var reads = native.DiscoveryReads{};
        var identity = (try antigravity_native.discoverAntigravityIdentity(
            allocator,
            testing.io,
            tmp.dir,
            worker_rel,
            &reads,
        )).?;
        defer identity.deinit(allocator);
        try testing.expectEqual(1, reads.opened);
        try testing.expectEqual(expected, reads.ancestor_opened);
        if (previous) |bytes| try testing.expectEqual(bytes, reads.bytes);
        previous = reads.bytes;
        var step = try trace_core.antigravity_discovery.resolveVerifiedParentStepAlloc(
            testing.io,
            tmp.dir,
            allocator,
            "brain",
            root_id,
            0,
        );
        defer step.deinit(allocator);
        try testing.expectEqual(0, step.bytes_read);
        try testing.expectEqual(expected, step.ancestor_opened);
    }
}

test "ancestor discovery has per-file limits while admission charges every byte" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const root_bytes = std.mem.indexOfScalar(u8, fx_root, '\n').? + 1;
    const worker_bytes = std.mem.indexOfScalar(u8, fx_worker, '\n').? + 1;
    const ancestry = root_bytes + worker_bytes + fx_root_sidecar.len + fx_worker_sidecar.len;
    const total = fx_sub.len + ancestry;
    var options = trace_adapter.Options{
        .discovery_prefix_limit = @max(root_bytes, worker_bytes) - 1,
        .max_input_bytes = 0,
    };
    var identity = try trace_adapter.discoverSessionIdentity(
        testing.io,
        tmp.dir,
        allocator,
        sub_rel,
        options,
        null,
    );
    defer identity.deinit(allocator);
    try testing.expectEqualStrings(root_id, identity.root_session_id.?);
    try testing.expectEqual(total, identity.bytes_read);
    const parse = trace_adapter.parseRelationsFileSelected;
    const rejected = try parse(testing.io, tmp.dir, allocator, &.{.sessions}, sub_rel, options, .{
        .repo = "/other",
    });
    try testing.expect(rejected.parsed == null);
    try testing.expectEqual(total, rejected.discovery_bytes_read);
    try testing.expectEqual(2, rejected.ancestor_opened);
    for ([_]?trace_adapter.SessionSelection{ null, .{ .repo = "/Users/tk" } }) |filter| {
        options.max_input_bytes = total;
        var ok = try parse(testing.io, tmp.dir, allocator, &.{.sessions}, sub_rel, options, filter);
        defer ok.parsed.?.deinit(allocator);
        try testing.expectEqual(total, ok.parsed.?.metrics.bytes_read);
        try testing.expectEqual(2, ok.ancestor_opened);
        options.max_input_bytes -= 1;
        try testing.expectError(
            error.ObservationInputByteBoundExceeded,
            parse(testing.io, tmp.dir, allocator, &.{.sessions}, sub_rel, options, filter),
        );
    }
}

test "ancestry edits, moved sidecar, and sidecar byte bounds update digests and fail closed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    var base = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{.sessions},
        sub_rel,
        .{},
        null,
    );
    defer base.parsed.?.deinit(allocator);
    try testing.expect(base.parsed.?.antigravity_ancestry_mtime_digest != null);
    const base_digest = base.parsed.?.corpus_digest;
    try testing.expectError(
        error.ObservationInputByteBoundExceeded,
        trace_adapter.parseRelationsFileSelected(
            testing.io,
            tmp.dir,
            allocator,
            &.{.sessions},
            sub_rel,
            .{ .max_input_bytes = fx_sub.len + 16 },
            null,
        ),
    );
    try writeFixtureFile(
        tmp.dir,
        root_sidecar_rel,
        "{\"conversationId\":\"" ++ worker_id ++ "\",\"state\":\"RUNNING\"}\n",
    );
    var edited = try trace_adapter.parseRelationsFileSelected(
        testing.io,
        tmp.dir,
        allocator,
        &.{.sessions},
        sub_rel,
        .{},
        null,
    );
    defer edited.parsed.?.deinit(allocator);
    try testing.expect(!std.mem.eql(u8, &base_digest, &edited.parsed.?.corpus_digest));
}

test "direct Antigravity probe rejects uppercase mismatch, symlinks, and foreign logs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const app_root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app_root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app_root);

    var upper_id: [36]u8 = undefined;
    for (worker_id, 0..) |ch, i| upper_id[i] = std.ascii.toUpper(ch);
    try testing.expectError(error.SessionNotFound, native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .source = .antigravity, .session_id = &upper_id, .environment = &env },
        true,
    ));

    const sym_id = "a0000000-0000-4000-8000-000000000088";
    try tmp.dir.symLink(testing.io, worker_id, "brain/" ++ sym_id, .{});
    try testing.expectError(error.SessionNotFound, native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .source = .antigravity, .session_id = sym_id, .environment = &env },
        true,
    ));

    const foreign_id = "a0000000-0000-4000-8000-000000000089";
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ foreign_id ++ "/.system_generated/logs/transcript_full.jsonl",
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"other-codex-id\"}}\n",
    );
    try testing.expectError(error.SessionNotFound, native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .source = .antigravity, .session_id = foreign_id, .environment = &env },
        true,
    ));
}

test "direct Antigravity probe admits worker parent and detects standalone ambiguity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    const app_root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app_root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app_root);

    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    var direct = try native.resolveAdmittedTargets(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .source = .antigravity, .session_id = worker_id, .environment = &env },
        true,
        &admitted,
    );
    defer native.freePaths(allocator, &direct);
    var worker_trace = try trace_core.parseSessionTrace(
        testing.io,
        std.Io.Dir.cwd(),
        allocator,
        direct.items[0],
        .{ .admission = &admitted },
    );
    defer worker_trace.deinit(allocator);
    try testing.expect(!worker_trace.antigravity_limitations.worker_parent_missing);
    try testing.expect(!worker_trace.session.lineage_conflict);

    const standalone = "brain/" ++ worker_id ++ ".jsonl";
    try writeFixtureFile(tmp.dir, standalone, fx_worker);
    try testing.expectError(error.AmbiguousSessionTarget, native.resolveTargetPaths(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        .{ .source = .antigravity, .session_id = worker_id, .environment = &env },
        true,
    ));
}

test "antigravity logs allowlist rejects stray jsonl and avoids pre-dedup candidate_max blowup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const id1 = "a0000000-0000-4000-8000-000000000091";
    const id2 = "a0000000-0000-4000-8000-000000000092";
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ id1 ++ "/.system_generated/logs/transcript_full.jsonl",
        fx_root,
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ id1 ++ "/.system_generated/logs/transcript.jsonl",
        fx_root,
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ id1 ++ "/.system_generated/logs/debug.jsonl",
        "{\"debug\":true}\n",
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ id2 ++ "/.system_generated/logs/transcript_full.jsonl",
        fx_root,
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ id2 ++ "/.system_generated/logs/transcript.jsonl",
        fx_root,
    );
    var paths = try antigravity_native.collectPrunedJsonlPaths(
        allocator,
        testing.io,
        tmp.dir,
        "brain",
        true,
        .antigravity,
        2,
        100,
    );
    defer native.freePaths(allocator, &paths);
    try testing.expectEqual(@as(usize, 2), paths.items.len);
}

test "antigravity familyPathsAlloc keeps live parent when upstream cycle clears root_session_id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a_id = "a0000000-0000-4000-8000-000000000093";
    const b_id = "a0000000-0000-4000-8000-000000000094";
    const c_id = "a0000000-0000-4000-8000-000000000095";
    const a_line = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ b_id ++ " content=a\"}\n";
    const b_line = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ a_id ++ " content=b\"}\n";
    const c_line = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"content\":\"[Message] sender=" ++ b_id ++ " content=c\"}\n";
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ a_id ++ "/.system_generated/logs/transcript_full.jsonl",
        a_line,
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ b_id ++ "/.system_generated/logs/transcript_full.jsonl",
        b_line,
    );
    const c_path = "brain/" ++ c_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try writeFixtureFile(tmp.dir, c_path, c_line);
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ a_id ++ "/.system_generated/subagents/" ++ b_id ++ ".json",
        "{\"conversationId\":\"" ++ b_id ++ "\"}\n",
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ b_id ++ "/.system_generated/subagents/" ++ a_id ++ ".json",
        "{\"conversationId\":\"" ++ a_id ++ "\"}\n",
    );
    try writeFixtureFile(
        tmp.dir,
        "brain/" ++ b_id ++ "/.system_generated/subagents/" ++ c_id ++ ".json",
        "{\"conversationId\":\"" ++ c_id ++ "\"}\n",
    );
    var reads = native.DiscoveryReads{};
    var fam = (try antigravity_native.familyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        c_path,
        &reads,
        16,
        256,
    )).?;
    defer native.freePaths(allocator, &fam);
    try testing.expectEqual(@as(usize, 3), fam.items.len);
}

test "pruning preserves non-Antigravity sources and prunes nested appDataDir roots" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "a0000000-0000-4000-8000-000000000096";
    try writeFixtureFile(tmp.dir, "codex_root/" ++ id ++ "/scratch/session.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "codex_root/brain/rollout.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "codex_root/history.jsonl", "{}\n");
    var codex_paths = try native.resolveTargetPaths(
        allocator,
        testing.io,
        tmp.dir,
        .{ .root = "codex_root", .source = .codex },
        false,
    );
    defer native.freePaths(allocator, &codex_paths);
    try testing.expectEqual(@as(usize, 3), codex_paths.items.len);

    try writeFixtureFile(
        tmp.dir,
        "gemini_backup/antigravity-cli/brain/" ++ id ++
            "/.system_generated/logs/transcript_full.jsonl",
        fx_root,
    );
    try writeFixtureFile(tmp.dir, "gemini_backup/antigravity-cli/history.jsonl", "bad\n");
    try writeFixtureFile(tmp.dir, "gemini_backup/antigravity-cli/conversations/c.jsonl", "bad\n");
    var nested = try native.resolveTargetPaths(
        allocator,
        testing.io,
        tmp.dir,
        .{ .root = "gemini_backup" },
        false,
    );
    defer native.freePaths(allocator, &nested);
    try testing.expectEqual(@as(usize, 1), nested.items.len);

    var agy_env = std.process.Environ.Map.init(allocator);
    defer agy_env.deinit();
    try agy_env.put("ANTIGRAVITY_CONVERSATION_ID", id);
    var current_in_wrapper = try native.resolveTargetPaths(
        allocator,
        testing.io,
        tmp.dir,
        .{ .root = "gemini_backup", .current = true, .environment = &agy_env },
        true,
    );
    defer native.freePaths(allocator, &current_in_wrapper);
    try testing.expectEqual(@as(usize, 1), current_in_wrapper.items.len);
}

test "native resolveTargets enforces canonical Antigravity --path hardening" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const real_id = "a0000000-0000-4000-8000-000000000097";
    const alias_id = "a0000000-0000-4000-8000-000000000098";
    const upper_id = "A0000000-0000-4000-8000-000000000097";
    const real_log = "brain/" ++ real_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try writeFixtureFile(tmp.dir, real_log, fx_root);
    try tmp.dir.symLink(testing.io, real_id, "brain/" ++ alias_id, .{});
    const alias_log = "brain/" ++ alias_id ++ "/.system_generated/logs/transcript_full.jsonl";
    try testing.expectError(
        error.SessionPathNonCanonical,
        native.resolveTargetPaths(allocator, testing.io, tmp.dir, .{ .path = alias_log }, true),
    );
    var admitted: trace_core.Admission = .{};
    defer admitted.deinit(allocator);
    try testing.expectError(
        error.SessionPathNonCanonical,
        native.resolveAdmittedTargets(
            allocator,
            testing.io,
            tmp.dir,
            .{ .path = alias_log },
            true,
            &admitted,
        ),
    );
    const sym_file_id = "a0000000-0000-4000-8000-000000000099";
    try tmp.dir.createDirPath(testing.io, "brain/" ++ sym_file_id ++ "/.system_generated/logs");
    try tmp.dir.symLink(
        testing.io,
        "../../../" ++ real_id ++ "/.system_generated/logs/transcript_full.jsonl",
        "brain/" ++ sym_file_id ++ "/.system_generated/logs/transcript_full.jsonl",
        .{},
    );
    try testing.expectError(
        error.SessionPathNonCanonical,
        native.resolveTargetPaths(
            allocator,
            testing.io,
            tmp.dir,
            .{ .path = "brain/" ++ sym_file_id ++ "/.system_generated/logs/transcript_full.jsonl" },
            true,
        ),
    );
    const upper_log = "brain/" ++ upper_id ++ "/.system_generated/logs/transcript_full.jsonl";
    const case_fold = (tmp.dir.statFile(testing.io, upper_log, .{ .follow_symlinks = false }) catch
        null) != null;
    try testing.expectError(
        if (case_fold) error.SessionPathNonCanonical else error.FileNotFound,
        native.resolveTargetPaths(allocator, testing.io, tmp.dir, .{ .path = upper_log }, true),
    );
}

test "direct --session-id admits multi-level ancestors and fails closed when root is deleted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureFile(tmp.dir, "app/" ++ root_rel, fx_root);
    try writeFixtureFile(tmp.dir, "app/" ++ root_sidecar_rel, fx_root_sidecar);
    try writeFixtureFile(tmp.dir, "app/" ++ worker_rel, fx_worker);
    try writeFixtureFile(tmp.dir, "app/" ++ worker_sidecar_rel, fx_worker_sidecar);
    try writeFixtureFile(tmp.dir, "app/" ++ sub_rel, fx_sub);
    const app_abs = try tmp.dir.realPathFileAlloc(testing.io, "app", allocator);
    defer allocator.free(app_abs);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app_abs);
    const opts = native.Options{
        .source = .antigravity,
        .session_id = sub_id,
        .environment = &env,
    };

    var adm_ok: trace_core.Admission = .{};
    defer adm_ok.deinit(allocator);
    var paths_ok = try native.resolveAdmittedTargets(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        opts,
        true,
        &adm_ok,
    );
    defer native.freePaths(allocator, &paths_ok);
    var ok_trace = try trace_core.parseSessionTrace(
        testing.io,
        std.Io.Dir.cwd(),
        allocator,
        paths_ok.items[0],
        .{ .include_token_events = true, .admission = &adm_ok },
    );
    defer ok_trace.deinit(allocator);
    try testing.expect(!ok_trace.session.lineage_conflict);
    try testing.expectEqualStrings("here", ok_trace.token_events.items[0].request_record.?);

    try tmp.dir.deleteFile(testing.io, "app/" ++ root_rel);
    var adm_bad: trace_core.Admission = .{};
    defer adm_bad.deinit(allocator);
    var paths_bad = try native.resolveAdmittedTargets(
        allocator,
        testing.io,
        std.Io.Dir.cwd(),
        opts,
        true,
        &adm_bad,
    );
    defer native.freePaths(allocator, &paths_bad);
    var bad_trace = try trace_core.parseSessionTrace(
        testing.io,
        std.Io.Dir.cwd(),
        allocator,
        paths_bad.items[0],
        .{ .include_token_events = true, .admission = &adm_bad },
    );
    defer bad_trace.deinit(allocator);
    try testing.expect(bad_trace.session.lineage_conflict);
    try testing.expect(bad_trace.antigravity_limitations.worker_parent_missing);
    try testing.expectEqualStrings("unplaced", bad_trace.token_events.items[0].request_record.?);
}

test "familyPathsAlloc agrees symmetrically on corrupt and blank-exhausted middle transcripts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureFile(tmp.dir, root_rel, fx_root);
    try writeFixtureFile(tmp.dir, root_sidecar_rel, fx_root_sidecar);
    try writeFixtureFile(tmp.dir, worker_rel, "not-json\n");
    try writeFixtureFile(tmp.dir, worker_sidecar_rel, fx_worker_sidecar);
    try writeFixtureFile(tmp.dir, sub_rel, fx_sub);
    var reads_m = native.DiscoveryReads{};
    var fam_m = (try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        worker_rel,
        &reads_m,
    )).?;
    defer native.freePaths(allocator, &fam_m);
    var reads_g = native.DiscoveryReads{};
    var fam_g = (try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        sub_rel,
        &reads_g,
    )).?;
    defer native.freePaths(allocator, &fam_g);
    try testing.expectEqual(@as(usize, 2), fam_m.items.len);
    try testing.expectEqual(@as(usize, 2), fam_g.items.len);
    for (fam_m.items, fam_g.items) |a, b| try testing.expectEqualStrings(a, b);

    const blanks = try allocator.alloc(u8, trace_core.claude_parser.prefix_bytes_max + 4096);
    defer allocator.free(blanks);
    @memset(blanks, '\n');
    try writeFixtureFile(tmp.dir, worker_rel, blanks);
    var reads_m2 = native.DiscoveryReads{};
    var fam_m2 = (try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        worker_rel,
        &reads_m2,
    )).?;
    defer native.freePaths(allocator, &fam_m2);
    var reads_g2 = native.DiscoveryReads{};
    var fam_g2 = (try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        sub_rel,
        &reads_g2,
    )).?;
    defer native.freePaths(allocator, &fam_g2);
    try testing.expectEqual(@as(usize, 2), fam_m2.items.len);
    try testing.expectEqual(@as(usize, 2), fam_g2.items.len);
}

fn zstdRepeatedNewlinesAlloc(alloc: std.mem.Allocator, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58 });
    var rem = count;
    while (rem > 0) {
        const block_len: usize = @min(rem, 128 * 1024);
        rem -= block_len;
        const last: u24 = if (rem == 0) 1 else 0;
        const header: u24 = (@as(u24, @intCast(block_len)) << 3) | (1 << 1) | last;
        try out.appendSlice(alloc, &.{
            @truncate(header),
            @truncate(header >> 8),
            @truncate(header >> 16),
            '\n',
        });
    }
    return out.toOwnedSlice(alloc);
}

test "discovery prefix agrees with full parse on line-257 malformed and compressed >4MiB blanks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureFile(tmp.dir, root_rel, fx_root);
    try writeFixtureFile(tmp.dir, root_sidecar_rel, fx_root_sidecar);
    try writeFixtureFile(tmp.dir, worker_sidecar_rel, fx_worker_sidecar);
    try writeFixtureFile(tmp.dir, sub_rel, fx_sub);

    var late_bad: [trace_core.claude_parser.prefix_lines_max + 9]u8 = @splat('\n');
    @memcpy(late_bad[trace_core.claude_parser.prefix_lines_max..], "not-json\n");
    try writeFixtureFile(tmp.dir, worker_rel, &late_bad);
    var id_plain = try trace_adapter.discoverSessionIdentity(
        testing.io,
        tmp.dir,
        allocator,
        worker_rel,
        .{},
        null,
    );
    defer id_plain.deinit(allocator);
    try testing.expect(id_plain.lineage_conflict);
    try testing.expect(id_plain.root_session_id == null);
    var reads_m = native.DiscoveryReads{};
    var fam_m = (try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        worker_rel,
        &reads_m,
    )).?;
    defer native.freePaths(allocator, &fam_m);
    try testing.expectEqual(@as(usize, 2), fam_m.items.len);

    try tmp.dir.deleteFile(testing.io, worker_rel);
    const worker_zst = worker_rel ++ ".zst";
    const zst_blanks = try zstdRepeatedNewlinesAlloc(
        allocator,
        trace_core.claude_parser.prefix_bytes_max + 4096,
    );
    defer allocator.free(zst_blanks);
    try writeFixtureFile(tmp.dir, worker_zst, zst_blanks);
    var id_zst = try trace_adapter.discoverSessionIdentity(
        testing.io,
        tmp.dir,
        allocator,
        worker_zst,
        .{},
        null,
    );
    defer id_zst.deinit(allocator);
    try testing.expect(id_zst.lineage_conflict);
    try testing.expect(id_zst.root_session_id == null);
    var reads_z = native.DiscoveryReads{};
    var fam_z = (try native.antigravityFamilyPathsAlloc(
        allocator,
        testing.io,
        tmp.dir,
        worker_zst,
        &reads_z,
    )).?;
    defer native.freePaths(allocator, &fam_z);
    try testing.expectEqual(@as(usize, 2), fam_z.items.len);
}

fn exerciseExplicitTarget(alloc: std.mem.Allocator, dir: std.Io.Dir) !void {
    var admission: trace_core.Admission = .{};
    defer admission.deinit(alloc);
    var paths = try native.resolveAdmittedTargets(
        alloc,
        testing.io,
        dir,
        .{ .path = sub_rel },
        true,
        &admission,
    );
    defer native.freePaths(alloc, &paths);
    try testing.expectEqual(@as(usize, 1), paths.items.len);
    try testing.expect(admission.admits(paths.items[0]));
}

test "explicit worker target transfers path ownership once across admission failures" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    try @import("test_support").checkAllAllocationFailures(
        allocator,
        exerciseExplicitTarget,
        .{tmp.dir},
    );
}

fn checkPathLineage(dir: std.Io.Dir, rel: []const u8, missing: bool) !void {
    var admission: trace_core.Admission = .{};
    defer admission.deinit(allocator);
    var paths = try native.resolveAdmittedTargets(
        allocator,
        testing.io,
        dir,
        .{ .path = rel },
        true,
        &admission,
    );
    defer native.freePaths(allocator, &paths);
    try testing.expectEqual(@as(usize, 1), paths.items.len);
    var trace = try trace_core.parseSessionTrace(testing.io, dir, allocator, paths.items[0], .{
        .admission = &admission,
        .include_token_events = true,
    });
    defer trace.deinit(allocator);
    try testing.expectEqual(missing, trace.session.lineage_conflict);
    try testing.expectEqual(missing, trace.antigravity_limitations.worker_parent_missing);
    for (trace.token_events.items) |event| {
        try testing.expectEqualStrings(if (missing) "unplaced" else "here", event.request_record.?);
    }
}

test "explicit path binds verified ancestry without treating one corpus file as a direct target" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTreeFixture(tmp.dir);
    var strict = try trace_core.Admission.initAlloc(allocator, &.{sub_rel});
    defer strict.deinit(allocator);
    var scoped = try trace_core.parseSessionTrace(testing.io, tmp.dir, allocator, sub_rel, .{
        .admission = &strict,
    });
    defer scoped.deinit(allocator);
    try testing.expect(scoped.session.lineage_conflict);
    for ([_][]const u8{ worker_rel, sub_rel }) |rel| {
        try checkPathLineage(tmp.dir, rel, false);
        try tmp.dir.deleteFile(testing.io, root_rel);
        try checkPathLineage(tmp.dir, rel, true);
        try writeFixtureFile(tmp.dir, root_rel, fx_root);
        try checkPathLineage(tmp.dir, rel, false);
    }
}

test "an Antigravity-shaped path cannot override a Codex session identity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureFile(tmp.dir, root_rel, @embedFile("fixtures/rollout.jsonl"));
    const wanted = "fixture-session";
    var paths = try native.resolveTargetPaths(allocator, testing.io, tmp.dir, .{
        .root = "brain",
        .session_id = wanted,
    }, true);
    defer native.freePaths(allocator, &paths);
    try testing.expectEqual(@as(usize, 1), paths.items.len);
    for ([_]trace_adapter.SessionSelection{
        .{ .session_id = wanted },
        .{ .exclude_session_id = root_id },
    }) |selection| {
        var selected = try trace_adapter.parseRelationsFileSelected(
            testing.io,
            tmp.dir,
            allocator,
            &.{.sessions},
            root_rel,
            .{},
            selection,
        );
        defer if (selected.parsed) |*parsed| parsed.deinit(allocator);
        try testing.expect(selected.parsed != null);
        try testing.expectEqualStrings(wanted, selected.parsed.?.trace.session.session_id.?);
    }
}

test "configured app and brain roots isolate standalone exports from runtime files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const target = "app/brain/" ++ root_id ++ ".jsonl";
    try writeFixtureFile(tmp.dir, target, fx_root);
    try writeFixtureFile(tmp.dir, "app/history.jsonl", "{}\n");
    try writeFixtureFile(tmp.dir, "app/brain/stray.jsonl", "{}\n");
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const app = try tmp.dir.realPathFileAlloc(testing.io, "app", allocator);
    defer allocator.free(app);
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app);
    for ([_][]const u8{ "app", "app/brain" }) |root| {
        var paths = try native.resolveTargetPaths(allocator, testing.io, tmp.dir, .{
            .root = root,
            .environment = &env,
        }, false);
        defer native.freePaths(allocator, &paths);
        try testing.expectEqual(@as(usize, 1), paths.items.len);
        try testing.expect(std.mem.endsWith(u8, paths.items[0], target));
    }
}

test "native Antigravity ID resolves verified source and explicit roots retain mixed ambiguity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const app = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app);
    const brain = try std.fs.path.join(allocator, &.{ app, "brain" });
    defer allocator.free(brain);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app);
    try env.put("ANTIGRAVITY_CONVERSATION_ID", root_id);
    const codex = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"" ++ root_id ++ "\"}}\n";
    const id = native.Options{ .source = .antigravity, .session_id = root_id, .environment = &env };
    const current = native.Options{ .current = true, .environment = &env };
    const walk = native.Options{ .root = brain, .session_id = root_id, .environment = &env };
    for ([_][]const u8{ worker_rel, root_rel, "brain/" ++ root_id ++ ".jsonl" }) |relative| {
        try writeFixtureFile(tmp.dir, relative, codex);
        for ([_]native.Options{ current, id }) |options| {
            try testing.expectError(
                error.SessionNotFound,
                native.resolveTargetPaths(allocator, testing.io, tmp.dir, options, true),
            );
        }
        var walked = try native.resolveTargetPaths(allocator, testing.io, tmp.dir, walk, true);
        defer native.freePaths(allocator, &walked);
        try testing.expect(std.mem.endsWith(u8, walked.items[0], relative));
        if (std.mem.eql(u8, relative, root_rel)) {
            try tmp.dir.deleteFile(testing.io, relative);
            continue;
        }
        try writeFixtureFile(tmp.dir, root_rel, fx_root);
        for ([_]native.Options{ current, id }) |options| {
            var hit = try native.resolveTargetPaths(allocator, testing.io, tmp.dir, options, true);
            defer native.freePaths(allocator, &hit);
            try testing.expect(std.mem.endsWith(u8, hit.items[0], root_rel));
        }
        try testing.expectError(
            error.AmbiguousSessionTarget,
            native.resolveTargetPaths(allocator, testing.io, tmp.dir, walk, true),
        );
        try tmp.dir.deleteFile(testing.io, relative);
        try tmp.dir.deleteFile(testing.io, root_rel);
    }
}

test "live antigravity time window keeps older parents admitted for child lineage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_root = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2025-01-01T00:00:00Z\",\"content\":\"root\"}\n";
    const fresh_worker = "{\"step_index\":0,\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\"," ++
        "\"status\":\"DONE\",\"created_at\":\"2026-06-01T00:00:00Z\"," ++
        "\"content\":\"[Message] sender=" ++ root_id ++ " content=go\"}\n";
    try writeFixtureFile(tmp.dir, root_rel, old_root);
    try writeFixtureFile(tmp.dir, root_sidecar_rel, fx_root_sidecar);
    try writeFixtureFile(tmp.dir, worker_rel, fresh_worker);
    var root_file = try tmp.dir.openFile(testing.io, root_rel, .{ .mode = .read_write });
    defer root_file.close(testing.io);
    const old_sec = @divTrunc(
        trace_core.iso_time.parseIsoTimestampMillis("2025-01-01T00:00:00Z").?,
        std.time.ms_per_s,
    );
    try root_file.setTimestamps(testing.io, .{
        .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, old_sec) * std.time.ns_per_s } },
    });
    const app = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app);
    var admitted = trace_core.Admission{};
    defer admitted.deinit(allocator);
    var paths = try native.resolveAdmittedTargets(allocator, testing.io, tmp.dir, .{
        .source = .antigravity,
        .since_ms = trace_core.iso_time.parseIsoTimestampMillis("2026-05-01T00:00:00Z"),
        .environment = &env,
    }, false, &admitted);
    defer native.freePaths(allocator, &paths);
    try testing.expectEqual(@as(usize, 1), paths.items.len);
    try testing.expect(std.mem.endsWith(u8, paths.items[0], worker_rel));
    var trace = try trace_core.parseSessionTrace(testing.io, tmp.dir, allocator, paths.items[0], .{
        .admission = &admitted,
    });
    defer trace.deinit(allocator);
    try testing.expect(!trace.session.lineage_conflict);
    try testing.expect(!trace.antigravity_limitations.worker_parent_missing);
    try testing.expectEqualStrings(root_id, trace.session.control_parent_session_id.?);
}

test "direct antigravity session-id misses stay isolated from unreadable siblings" {
    if (@import("builtin").os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "brain/" ++ worker_id);
    var sibling = try tmp.dir.openDir(testing.io, "brain/" ++ worker_id, .{ .iterate = true });
    defer {
        sibling.setPermissions(testing.io, .fromMode(0o700)) catch |err| {
            std.debug.panic("restore sibling permissions: {t}", .{err});
        };
        sibling.close(testing.io);
    }
    try sibling.setPermissions(testing.io, .fromMode(0o000));
    if (tmp.dir.openDir(testing.io, "brain/" ++ worker_id, .{ .iterate = true })) |opened| {
        opened.close(testing.io);
        return;
    } else |_| {}
    const app = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(app);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ANTIGRAVITY_APP_DATA_DIR", app);
    const opts = native.Options{
        .source = .antigravity,
        .session_id = root_id,
        .environment = &env,
    };
    try testing.expectError(
        error.SessionNotFound,
        native.resolveTargetPaths(allocator, testing.io, tmp.dir, opts, true),
    );
    const codex = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"" ++ root_id ++ "\"}}\n";
    try writeFixtureFile(tmp.dir, root_rel, codex);
    try testing.expectError(
        error.SessionNotFound,
        native.resolveTargetPaths(allocator, testing.io, tmp.dir, opts, true),
    );
}

test "seq index --source antigravity resolves default roots once per invocation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sfx = "/.system_generated/logs/transcript_full.jsonl";
    try writeFixtureFile(tmp.dir, "home/.gemini/antigravity/brain/" ++ root_id ++ sfx, fx_root);
    try writeFixtureFile(tmp.dir, "staged/brain/" ++ worker_id ++ sfx, fx_worker);
    const home = try tmp.dir.realPathFileAlloc(testing.io, "home", allocator);
    defer allocator.free(home);
    const cli_target = try std.fs.path.join(allocator, &.{ home, ".gemini", "antigravity-cli" });
    defer allocator.free(cli_target);
    const staged = try tmp.dir.realPathFileAlloc(testing.io, "staged", allocator);
    defer allocator.free(staged);
    const Hook = struct {
        var armed: bool = false;
        var dst: []const u8 = "";
        var src: []const u8 = "";

        fn statFile(
            ud: ?*anyopaque,
            dir: std.Io.Dir,
            sub_path: []const u8,
            opts: std.Io.Dir.StatFileOptions,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            const res = testing.io.vtable.dirStatFile(ud, dir, sub_path, opts);
            if (armed and std.mem.eql(u8, sub_path, "antigravity-cli")) {
                armed = false;
                std.Io.Dir.cwd().symLink(testing.io, src, dst, .{}) catch |err| {
                    std.debug.panic("create cli symlink: {t}", .{err});
                };
            }
            return res;
        }
    };
    Hook.armed = true;
    Hook.dst = cli_target;
    Hook.src = staged;
    var vt = testing.io.vtable.*;
    vt.dirStatFile = Hook.statFile;
    const hooked_io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vt };
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", home);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const rc = try native.run(
        allocator,
        &env,
        .index,
        &.{ "--source", "antigravity", "--format", "json" },
        &out.writer,
        hooked_io,
        tmp.dir,
        null,
    );
    try testing.expectEqual(@as(u8, 0), rc);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"files\":1,") != null);
}
