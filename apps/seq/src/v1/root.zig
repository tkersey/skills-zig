pub const antigravity_native = @import("antigravity_native.zig");
pub const compiled_plan = @import("compiled_plan.zig");
pub const definition = @import("definition.zig");
pub const execution = @import("execution.zig");
pub const external_input = @import("external_input.zig");
pub const native = @import("native.zig");
pub const opencode_adapter = @import("opencode_adapter.zig");
pub const plan = @import("plan.zig");
pub const physical = @import("physical.zig");
pub const result = @import("result.zig");
pub const relation_graph = @import("relation_graph.zig");
pub const session_index = @import("session_index.zig");
pub const structured = @import("structured.zig");
pub const trace_adapter = @import("trace_adapter.zig");
pub const trace_core = @import("trace_core");

test {
    _ = antigravity_native;
    _ = compiled_plan;
    _ = definition;
    _ = execution;
    _ = external_input;
    _ = native;
    _ = opencode_adapter;
    _ = plan;
    _ = physical;
    _ = result;
    _ = relation_graph;
    _ = session_index;
    _ = structured;
    _ = trace_adapter;
    _ = @import("claude_turn_tests.zig");
    _ = @import("claude_token_tests.zig");
    _ = @import("claude_source_tests.zig");
    _ = @import("claude_regression_tests.zig");
    _ = @import("antigravity_regression_tests.zig");
}
