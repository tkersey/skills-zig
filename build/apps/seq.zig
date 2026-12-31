const support = @import("../support.zig");
const BuildContext = support.BuildContext;
const SharedModules = support.SharedModules;
const DefinitionApp = support.DefinitionApp;

pub fn build(ctx: BuildContext, shared: SharedModules) DefinitionApp {
    const b = ctx.b;
    const SeqModules = @import("../../apps/seq/build_support.zig").SeqModules;
    const modules = SeqModules.init(ctx, "apps/seq/src", shared.seq_libs);
    const seq = support.addInstalledExecutable(b, "seq", modules.root);
    const run_seq_tests = support.addTestStep(
        b,
        modules.root,
        "test-seq",
        "Run Seq 1.0 command and observation tests",
    );
    const timezone_tests = support.addTestStep(b, ctx.module("apps/seq/src/timezone_tests.zig", &.{
        .{ .name = "seq_time", .module = modules.time },
    }), "test-seq-time-local", "Verify translated local timezone semantics");
    timezone_tests.setEnvironmentVariable("TZ", "America/Los_Angeles");
    run_seq_tests.step.dependOn(&timezone_tests.step);
    const run_seq_core_tests = support.addTestStep(
        b,
        modules.core,
        "test-seq-core",
        "Run Seq 1.0 observation-definition compiler tests",
    );
    const seq_cli_smoke_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/test-seq-cli.sh",
    });
    seq_cli_smoke_cmd.addArtifactArg(seq.exe);
    const run_seq_cli_smoke = b.step(
        "test-seq-cli-smoke",
        "Run Seq 1.0 definition and observation smoke tests",
    );
    run_seq_cli_smoke.dependOn(&seq_cli_smoke_cmd.step);
    support.addRunStep(b, seq.exe, "run-seq", "Run seq");
    return .{
        .core = modules.core,
        .surface = support.appSurface(b, .{
            .path = b.path("apps/seq"),
            .build_step_name = "build-seq",
            .build_description = "Build seq binary",
            .build_deps = &.{&seq.install.step},
            .test_deps = &.{ &run_seq_tests.step, &run_seq_core_tests.step, run_seq_cli_smoke },
        }),
    };
}
