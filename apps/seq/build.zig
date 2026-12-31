const std = @import("std");
const build_support = @import("build_support.zig");

pub fn build(b: *std.Build) void {
    _ = build_support.installGuard(b, b.path("../../tools/install_guard.zig"));

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ctx: build_support.BuildContext = .{
        .b = b,
        .target = target,
        .optimize = optimize,
        .test_support = b.createModule(.{
            .root_source_file = b.path("../../libs/core/src/testing_helpers.zig"),
            .target = target,
            .optimize = optimize,
        }),
    };
    const libraries = build_support.SeqLibraries.init(ctx, "../../libs");
    const modules = build_support.SeqModules.init(ctx, "src", libraries);

    const exe = b.addExecutable(.{
        .name = "seq",
        .root_module = modules.root,
    });
    const install = b.addInstallArtifact(exe, .{});
    build_support.guardInstall(b, install);
    b.getInstallStep().dependOn(&install.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run Seq");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = modules.root,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const seq_core_tests = b.addTest(.{
        .root_module = modules.core,
    });
    const run_seq_core_tests = b.addRunArtifact(seq_core_tests);
    const trace_core_tests = b.addTest(.{
        .root_module = libraries.trace,
    });
    const run_trace_core_tests = b.addRunArtifact(trace_core_tests);
    run_trace_core_tests.setCwd(b.path("../.."));
    const compile_test_step = b.step(
        "compile-tests",
        "Compile Seq 1.0 tests without executing",
    );
    compile_test_step.dependOn(&unit_tests.step);
    compile_test_step.dependOn(&seq_core_tests.step);
    compile_test_step.dependOn(&trace_core_tests.step);

    const test_step = b.step("test", "Run Seq 1.0 tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_seq_core_tests.step);
    test_step.dependOn(&run_trace_core_tests.step);
}
