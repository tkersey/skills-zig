const std = @import("std");
const zlinter = @import("zlinter");

pub fn build(b: *std.Build) void {
    var lint = zlinter.builder(b, .{
        .target = b.graph.host,
        .optimize = .fast,
    });
    lint.addRule(.{ .builtin = .no_unused }, .{});
    const step = lint.build();
    @import("zlinter_compat.zig").apply(b, step);
    b.default_step.dependOn(step);
}
