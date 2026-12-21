const std = @import("std");
const support = @import("../support.zig");
const BuildContext = support.BuildContext;
const SharedModules = support.SharedModules;
const AppSurface = support.AppSurface;

pub const Assay = struct {
    surface: AppSurface,
    acceptance: *std.Build.Step,
};

pub fn build(ctx: BuildContext, shared: SharedModules) Assay {
    const b = ctx.b;
    const exact_number = ctx.module("libs/definition_core/src/exact_number.zig", &.{});
    const core = ctx.module("apps/assay/src/root.zig", &.{
        .{ .name = "exact_number", .module = exact_number },
        .{ .name = "core_cli", .module = shared.cli },
    });
    const meta = support.addVersionModule(b, @embedFile("../../apps/assay/VERSION"));
    const cli = ctx.module("apps/assay/src/main.zig", &.{
        .{ .name = "assay", .module = core },
        .{ .name = "core_cli", .module = shared.cli },
        .{ .name = "app_meta", .module = meta },
    });
    const executable = support.addInstalledExecutable(b, "assay", cli);
    support.addRunStep(b, executable.exe, "run-assay", "Run the Assay assessment kernel");
    const core_tests = support.addTestStep(b, core, "test-assay-core", "Test Assay kernel");
    const cli_tests = support.addTestStep(b, cli, "test-assay-cli", "Test Assay entry point");
    const helper = b.path("apps/assay/scripts/hoare_case.py");
    const smoke = b.addSystemCommand(&.{"python3"});
    smoke.addFileArg(b.path("apps/assay/scripts/cli_smoke.py"));
    smoke.addFileInput(helper);
    smoke.addFileInput(b.path("apps/assay/scripts/hoare_acceptance.py"));
    smoke.addArtifactArg(executable.exe);
    smoke.addFileArg(b.path("apps/assay/VERSION"));
    smoke.has_side_effects = true;
    const smoke_step = b.step("test-assay-cli-smoke", "Test Assay executable process behavior");
    smoke_step.dependOn(&smoke.step);
    const acceptance_step = addAcceptance(b, executable.exe, helper);
    const tests = b.step("test-assay", "Run Assay kernel, entry point, and process tests");
    tests.dependOn(&core_tests.step);
    tests.dependOn(&cli_tests.step);
    tests.dependOn(smoke_step);
    const surface = support.appSurface(b, .{
        .path = b.path("apps/assay"),
        .build_step_name = "build-assay",
        .build_description = "Build Assay CLI",
        .build_deps = &.{&executable.install.step},
        .test_deps = &.{tests},
    });
    return .{ .surface = surface, .acceptance = acceptance_step };
}

fn addAcceptance(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    helper: std.Build.LazyPath,
) *std.Build.Step {
    const codec = b.path("apps/assay/scripts/codec_acceptance.py");
    const observer = b.path("apps/assay/fixtures/codec/observe-codec.mjs");
    const fixture = b.path("apps/assay/fixtures/codec/review-action-fixture.mjs");
    const acceptance = b.addSystemCommand(&.{"python3"});
    acceptance.addFileArg(codec);
    acceptance.addFileInput(observer);
    acceptance.addFileInput(fixture);
    acceptance.addFileInput(b.path("apps/assay/fixtures/codec/episode-codec.mjs"));
    acceptance.addArtifactArg(exe);
    acceptance.addDirectoryArg(b.path("apps/assay/fixtures/codec"));
    acceptance.has_side_effects = true;
    const acceptance_step = b.step(
        "test-assay-acceptance",
        "Run the Assay retained codec separating-control suite",
    );
    acceptance_step.dependOn(&acceptance.step);
    const hoare = b.step("test-assay-hoare", "Check finite decisions and replayable witnesses");
    for ([_][]const u8{
        "hoare_acceptance.py", "hoare_oracle.py", "hoare_controls.py", "hoare_limits.py",
    }) |script| {
        const check = b.addSystemCommand(&.{ "python3", "-B" });
        check.addFileArg(b.path(b.pathJoin(&.{ "apps/assay/scripts", script })));
        check.addFileInput(helper);
        if (std.mem.eql(u8, script, "hoare_controls.py")) {
            check.addFileInput(codec);
            check.addFileInput(observer);
            check.addFileInput(fixture);
        }
        check.addArtifactArg(exe);
        check.has_side_effects = true;
        hoare.dependOn(&check.step);
    }
    acceptance_step.dependOn(hoare);
    return acceptance_step;
}
