const std = @import("std");
const lex = @import("lex.zig");
const limits = @import("limits.zig");
const Ast = std.zig.Ast;

pub const Options = struct {
    forbid_global_capabilities: bool = false,
    allow_global_paths: []const []const u8 = &.{},
};

const Function = struct {
    start: u32,
    body: u32,
    end: u32,
    first_line: u32,
    own_lines: u32 = 0,
    counted_line: u32 = 0,
    name: ?[]const u8 = null,
    receiver: ?[]const u8 = null,
    parent: ?usize = null,
    recursion_line: ?u32 = null,
    type_factory: bool = false,
    inlined: bool = false,
    is_test: bool = false,

    fn before(_: void, left: Function, right: Function) bool {
        return left.start < right.start;
    }
};

const Span = struct {
    start: u32,
    end: u32,
};

const ContainerScope = struct {
    start: u32,
    end: u32,
    name: []const u8,
};

const ContainerIndex = struct {
    spans: std.ArrayList(Span),
    named: std.ArrayList(ContainerScope),

    fn deinit(self: *ContainerIndex, allocator: std.mem.Allocator) void {
        self.spans.deinit(allocator);
        self.named.deinit(allocator);
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    writer: anytype,
    path: []const u8,
    input: []const u8,
    audit: anytype,
) !void {
    const source = try allocator.dupeSentinel(u8, input, 0);
    defer allocator.free(source);
    var tree = try Ast.parse(allocator, source, .{});
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) {
        try audit.record(
            writer,
            path,
            1,
            "syntax",
            "whole-file auditing requires valid Zig syntax",
        );
        return;
    }
    const lines = try tokenLines(allocator, tree);
    defer allocator.free(lines);
    const line_starts = try lineStarts(allocator, tree.source);
    defer allocator.free(line_starts);
    var names = std.heap.ArenaAllocator.init(allocator);
    defer names.deinit();
    var containers = try collectContainers(allocator, names.allocator(), tree);
    defer containers.deinit(allocator);
    var functions = try declarations(
        allocator,
        names.allocator(),
        tree,
        lines,
        &containers,
    );
    defer functions.deinit(allocator);
    establishParents(functions.items);
    countOwnedLines(tree.source, functions.items);
    try collectCalls(names.allocator(), tree, lines, functions.items);
    try emitFunctionDiagnostics(writer, path, functions.items, audit);
    try checkErrorHandling(names.allocator(), writer, path, tree, lines, audit);
    try checkLoopBounds(writer, path, tree, lines, line_starts, audit);
    if (audit.options.forbid_global_capabilities and
        !pathAllowsGlobal(path, audit.options.allow_global_paths))
    {
        try checkGlobalCapabilities(
            names.allocator(),
            writer,
            path,
            tree,
            lines,
            functions.items,
            audit,
        );
    }
}

fn emitFunctionDiagnostics(
    writer: anytype,
    path: []const u8,
    functions: []const Function,
    audit: anytype,
) !void {
    for (functions) |function| {
        if (function.own_lines > limits.function_lines_max) {
            try audit.record(
                writer,
                path,
                function.first_line,
                "function-length",
                "function or test block exceeds 70 lines",
            );
        }
        if (function.recursion_line) |line| {
            try audit.record(
                writer,
                path,
                line,
                "recursion",
                "replace direct recursion with an explicitly bounded iteration",
            );
        }
    }
}

fn tokenLines(allocator: std.mem.Allocator, tree: Ast) ![]u32 {
    const lines = try allocator.alloc(u32, tree.tokens.len);
    var offset: usize = 0;
    var line: u32 = 1;
    for (lines, 0..) |*entry, i| {
        const start = tree.tokenStart(@intCast(i));
        for (tree.source[offset..start]) |byte| if (byte == '\n') {
            line += 1;
        };
        offset = start;
        entry.* = line;
    }
    return lines;
}

fn lineStarts(allocator: std.mem.Allocator, source: []const u8) ![]usize {
    var count: usize = 1;
    for (source) |byte| if (byte == '\n') {
        count += 1;
    };
    const starts = try allocator.alloc(usize, count);
    starts[0] = 0;
    var index: usize = 1;
    for (source, 0..) |byte, offset| {
        if (byte == '\n') {
            starts[index] = offset + 1;
            index += 1;
        }
    }
    return starts;
}

fn sourceLineSlice(source: []const u8, starts: []const usize, line_number: u32) []const u8 {
    if (line_number == 0 or line_number > starts.len) return "";
    const start = starts[line_number - 1];
    const end = if (line_number < starts.len) starts[line_number] - 1 else source.len;
    return source[start..end];
}

fn collectContainers(
    allocator: std.mem.Allocator,
    names: std.mem.Allocator,
    tree: Ast,
) !ContainerIndex {
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(allocator);
    try spans.append(allocator, .{ .start = 0, .end = @intCast(tree.source.len) });
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        if (tree.nodeTag(node) == .root) continue;
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node) != null) {
            try spans.append(allocator, nodeSpan(tree, node));
        }
    }

    var named: std.ArrayList(ContainerScope) = .empty;
    errdefer named.deinit(allocator);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        const decl = tree.fullVarDecl(node) orelse continue;
        const init_node = decl.ast.init_node.unwrap() orelse continue;
        const name_token = decl.ast.mut_token + 1;
        if (tree.tokenTag(name_token) != .identifier) continue;
        const target = ungroup(tree, init_node);
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, target) != null) {
            const span = nodeSpan(tree, target);
            try named.append(allocator, .{
                .start = span.start,
                .end = span.end,
                .name = try identifier(names, tree, name_token),
            });
        } else if (isThisBuiltin(tree, target)) {
            const decl_offset = tree.tokenStart(decl.firstToken());
            const enclosing = smallestSpanContaining(spans.items, decl_offset);
            try named.append(allocator, .{
                .start = enclosing.start,
                .end = enclosing.end,
                .name = try identifier(names, tree, name_token),
            });
        }
    }
    return .{ .spans = spans, .named = named };
}

fn nodeSpan(tree: Ast, node: Ast.Node.Index) Span {
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    return .{
        .start = tree.tokenStart(first),
        .end = tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len)),
    };
}

fn smallestSpanContaining(spans: []const Span, offset: u32) Span {
    var best = spans[0];
    for (spans[1..]) |candidate| {
        if (candidate.start <= offset and offset < candidate.end) {
            if (candidate.end - candidate.start < best.end - best.start) {
                best = candidate;
            }
        }
    }
    return best;
}

fn isThisBuiltin(tree: Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node) orelse return false;
    if (params.len != 0) return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@This");
}

fn declarations(
    allocator: std.mem.Allocator,
    names: std.mem.Allocator,
    tree: Ast,
    lines: []const u32,
    containers: *const ContainerIndex,
) !std.ArrayList(Function) {
    var result: std.ArrayList(Function) = .empty;
    errdefer result.deinit(allocator);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        const tag = tree.nodeTag(node);
        const body = switch (tag) {
            .fn_decl => tree.nodeData(node).node_and_node[1],
            .test_decl => tree.nodeData(node).opt_token_and_node[1],
            else => continue,
        };
        const first = tree.firstToken(node);
        const last = tree.lastToken(node);
        var function: Function = .{
            .start = tree.tokenStart(first),
            .body = tree.tokenStart(tree.firstToken(body)),
            .end = tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len)),
            .first_line = lines[first],
            .is_test = tag == .test_decl,
        };
        var buffer: [1]Ast.Node.Index = undefined;
        if (tree.fullFnProto(&buffer, node)) |proto| {
            try setSignature(names, &function, tree, proto, containers);
        }
        try result.append(allocator, function);
    }
    std.mem.sort(Function, result.items, {}, Function.before);
    return result;
}

fn setSignature(
    allocator: std.mem.Allocator,
    function: *Function,
    tree: Ast,
    proto: Ast.full.FnProto,
    containers: *const ContainerIndex,
) !void {
    if (proto.name_token) |token| function.name = try identifier(allocator, tree, token);
    if (proto.extern_export_inline_token) |token| {
        function.inlined = tree.tokenTag(token) == .keyword_inline;
    }
    if (proto.ast.return_type.unwrap()) |node| {
        function.type_factory = typeResult(tree, node);
    }
    var parameters = proto.iterate(&tree);
    const first = parameters.next() orelse return;
    const token = first.name_token orelse return;
    const name = try identifier(allocator, tree, token);
    if (std.mem.eql(u8, name, "self")) {
        function.receiver = name;
        return;
    }
    const type_expr = first.type_expr orelse return;
    if (try isReceiverType(allocator, tree, type_expr, function.start, containers)) {
        function.receiver = name;
    }
}

fn isReceiverType(
    allocator: std.mem.Allocator,
    tree: Ast,
    root: Ast.Node.Index,
    function_start: u32,
    containers: *const ContainerIndex,
) !bool {
    var node = ungroup(tree, root);
    if (tree.fullPtrType(node)) |ptr| {
        if (ptr.size != .one) return false;
        node = ungroup(tree, ptr.ast.child_type);
    }
    if (isThisBuiltin(tree, node)) return true;
    if (tree.nodeTag(node) != .identifier) return false;
    const type_name = try identifier(allocator, tree, tree.nodeMainToken(node));
    // Match only the immediate enclosing container (and its @This() aliases) so
    // Inner.run(outer: *Outer) delegating to outer.run() is not misclassified.
    const enclosing = smallestSpanContaining(containers.spans.items, function_start);
    for (containers.named.items) |scope| {
        if (scope.start == enclosing.start and scope.end == enclosing.end) {
            if (std.mem.eql(u8, scope.name, type_name)) return true;
        }
    }
    return false;
}

fn typeResult(tree: Ast, root: Ast.Node.Index) bool {
    var node = root;
    while (tree.nodeTag(node) != .identifier) {
        node = switch (tree.nodeTag(node)) {
            .error_union => tree.nodeData(node).node_and_node[1],
            .optional_type => tree.nodeData(node).node,
            .grouped_expression => tree.nodeData(node).node_and_token[0],
            else => return false,
        };
    }
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "type");
}

fn identifier(allocator: std.mem.Allocator, tree: Ast, token: Ast.TokenIndex) ![]const u8 {
    const bytes = tree.tokenSlice(token);
    if (std.mem.startsWith(u8, bytes, "@\"")) {
        return std.zig.string_literal.parseAlloc(allocator, bytes[1..]);
    }
    return bytes;
}

fn ungroup(tree: Ast, root: Ast.Node.Index) Ast.Node.Index {
    var node = root;
    while (tree.nodeTag(node) == .grouped_expression) {
        node = tree.nodeData(node).node_and_token[0];
    }
    return node;
}

fn establishParents(functions: []Function) void {
    var previous: ?usize = null;
    for (functions, 0..) |*function, index| {
        var parent = previous;
        while (parent) |candidate| {
            if (functions[candidate].end >= function.end) break;
            parent = functions[candidate].parent;
        }
        function.parent = parent;
        previous = index;
    }
}

fn countOwnedLines(source: []const u8, functions: []Function) void {
    var next: usize = 0;
    var owner: ?usize = null;
    var line: u32 = 1;
    var occupied = false;
    for (source, 0..) |byte, offset| {
        while (owner) |index| {
            if (offset < functions[index].end) break;
            owner = functions[index].parent;
        }
        if (next < functions.len and offset == functions[next].start) {
            owner = next;
            next += 1;
        }
        if (byte == '\n') {
            if (!occupied) countLine(functions, owner, line);
            occupied = false;
            line += 1;
        } else if (!std.ascii.isWhitespace(byte)) {
            occupied = true;
            countLine(functions, owner, line);
        }
    }
}

fn countLine(functions: []Function, owner: ?usize, line: u32) void {
    const function = &functions[owner orelse return];
    if (function.counted_line == line) return;
    function.counted_line = line;
    function.own_lines += 1;
}

fn ownerAt(functions: []const Function, offset: u32) ?usize {
    var low: usize = 0;
    var high = functions.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (functions[middle].start <= offset) low = middle + 1 else high = middle;
    }
    if (low == 0) return null;
    var owner: ?usize = low - 1;
    while (owner) |index| {
        const function = functions[index];
        if (offset < function.end) return if (offset >= function.body) index else null;
        owner = function.parent;
    }
    return null;
}

fn ownerIsTest(functions: []const Function, offset: u32) bool {
    var owner = ownerAt(functions, offset);
    while (owner) |index| {
        if (functions[index].is_test) return true;
        owner = functions[index].parent;
    }
    return false;
}

fn collectCalls(
    allocator: std.mem.Allocator,
    tree: Ast,
    lines: []const u32,
    functions: []Function,
) !void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const token = tree.firstToken(call.ast.fn_expr);
        const owner = ownerAt(functions, tree.tokenStart(token)) orelse continue;
        const function = &functions[owner];
        if (function.type_factory or function.inlined or function.recursion_line != null) continue;
        const name = function.name orelse continue;
        if (try callsSelf(allocator, tree, call.ast.fn_expr, name, function.receiver)) {
            function.recursion_line = lines[token];
        }
    }
}

fn callsSelf(
    allocator: std.mem.Allocator,
    tree: Ast,
    root: Ast.Node.Index,
    name: []const u8,
    receiver: ?[]const u8,
) !bool {
    const node = ungroup(tree, root);
    switch (tree.nodeTag(node)) {
        .identifier => return std.mem.eql(
            u8,
            try identifier(allocator, tree, tree.nodeMainToken(node)),
            name,
        ),
        .field_access => {
            const expected = receiver orelse return false;
            const object, const field = tree.nodeData(node).node_and_token;
            const target = ungroup(tree, object);
            if (tree.nodeTag(target) != .identifier) return false;
            return std.mem.eql(u8, try identifier(allocator, tree, field), name) and
                std.mem.eql(
                    u8,
                    try identifier(allocator, tree, tree.nodeMainToken(target)),
                    expected,
                );
        },
        else => return false,
    }
}

fn checkErrorHandling(
    allocator: std.mem.Allocator,
    writer: anytype,
    path: []const u8,
    tree: Ast,
    lines: []const u32,
    audit: anytype,
) !void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        if (tree.nodeTag(node) != .@"catch") continue;
        const rhs = ungroup(tree, tree.nodeData(node).node_and_node[1]);
        if (try isDiscardedCatch(allocator, tree, node, rhs)) {
            try audit.record(
                writer,
                path,
                lines[tree.nodeMainToken(node)],
                "error-handling",
                "handle the error explicitly",
            );
        }
    }
}

fn isDiscardedCatch(
    allocator: std.mem.Allocator,
    tree: Ast,
    catch_node: Ast.Node.Index,
    rhs: Ast.Node.Index,
) !bool {
    if (tree.nodeTag(rhs) == .unreachable_literal) return true;
    var buffer: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, rhs) orelse return false;
    if (statements.len == 0) return true;
    if (statements.len != 1) return false;
    const only = ungroup(tree, statements[0]);
    if (tree.nodeTag(only) == .unreachable_literal) return true;
    if (tree.nodeTag(only) != .assign) return false;
    const lhs, const value = tree.nodeData(only).node_and_node;
    if (tree.nodeTag(lhs) != .identifier or tree.nodeTag(value) != .identifier) return false;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) return false;
    const catch_token = tree.nodeMainToken(catch_node);
    if (catch_token + 2 >= tree.tokens.len) return false;
    if (tree.tokenTag(catch_token + 1) != .pipe) return false;
    if (tree.tokenTag(catch_token + 2) != .identifier) return false;
    const captured = try identifier(allocator, tree, catch_token + 2);
    const assigned = try identifier(allocator, tree, tree.nodeMainToken(value));
    return std.mem.eql(u8, captured, assigned);
}

fn checkLoopBounds(
    writer: anytype,
    path: []const u8,
    tree: Ast,
    lines: []const u32,
    starts: []const usize,
    audit: anytype,
) !void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        const while_node = tree.fullWhile(node) orelse continue;
        const cond = ungroup(tree, while_node.ast.cond_expr);
        if (tree.nodeTag(cond) != .identifier) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(cond)), "true")) continue;
        const start_line = lines[while_node.ast.while_token];
        const end_line = lines[tree.lastToken(while_node.ast.cond_expr)];
        if (!rangeHasEventLoopMarker(tree.source, starts, start_line, end_line)) {
            try audit.record(
                writer,
                path,
                start_line,
                "loop-bound",
                "bound the loop or justify it with `tiger: event-loop`",
            );
        }
    }
}

fn rangeHasEventLoopMarker(
    source: []const u8,
    starts: []const usize,
    start_line: u32,
    end_line: u32,
) bool {
    var line = start_line;
    while (line <= end_line) : (line += 1) {
        const text = sourceLineSlice(source, starts, line);
        if (lex.commentContains(text, "tiger: event-loop")) return true;
    }
    return false;
}

fn pathAllowsGlobal(path: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

fn checkGlobalCapabilities(
    allocator: std.mem.Allocator,
    writer: anytype,
    path: []const u8,
    tree: Ast,
    lines: []const u32,
    functions: []const Function,
    audit: anytype,
) !void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        if (tree.nodeTag(node) != .field_access) continue;
        const object, const field = tree.nodeData(node).node_and_token;
        const field_name = try identifier(allocator, tree, field);
        const forbidden =
            ((std.mem.eql(u8, field_name, "page_allocator") or
                std.mem.eql(u8, field_name, "smp_allocator")) and
                try receiverEndsWith(allocator, tree, object, "heap")) or
            (std.mem.eql(u8, field_name, "global_single_threaded") and
                try receiverEndsWith(allocator, tree, object, "Threaded"));
        if (!forbidden) continue;
        if (ownerIsTest(functions, tree.tokenStart(field))) continue;
        try audit.record(
            writer,
            path,
            lines[field],
            "global-capability",
            "thread allocator or I/O capability explicitly instead of acquiring a global",
        );
    }
}

fn receiverEndsWith(
    allocator: std.mem.Allocator,
    tree: Ast,
    root: Ast.Node.Index,
    expected: []const u8,
) !bool {
    const node = ungroup(tree, root);
    const token = switch (tree.nodeTag(node)) {
        .identifier => tree.nodeMainToken(node),
        .field_access => tree.nodeData(node).node_and_token[1],
        else => return false,
    };
    return std.mem.eql(u8, try identifier(allocator, tree, token), expected);
}
