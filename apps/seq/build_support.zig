const std = @import("std");

/// Each install operation, not just the aggregate install step, depends on this
/// admission step. Its side-effect flag prevents cached admission of new paths.
pub fn installGuard(b: *std.Build, source: std.Build.LazyPath) *std.Build.Step {
    const executable = b.addExecutable(.{
        .name = "install-guard",
        .root_module = b.createModule(.{
            .root_source_file = source,
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run = b.addRunArtifact(executable);
    run.addDirectoryArg2(b.path("zig-out"), .{ .make_absolute = true });
    run.addDirectoryArg2(b.graph.path(.install_prefix, ""), .{ .make_absolute = true });
    run.addDirectoryArg2(b.graph.path(.install_bin, ""), .{ .make_absolute = true });
    run.has_side_effects = true;
    const step = b.step("check-local-install", "Reject redirected development installs");
    step.dependOn(&run.step);
    b.getUninstallStep().dependOn(step);
    return step;
}

pub fn guardInstall(b: *std.Build, install: *std.Build.Step.InstallArtifact) void {
    install.step.dependOn(&b.top_level_steps.get("check-local-install").?.step);
}

pub fn addVersionModule(b: *std.Build, raw_version: []const u8) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", std.mem.trim(u8, raw_version, " \t\r\n"));
    return options.createModule();
}

pub const BuildContext = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_support: *std.Build.Module,

    pub fn module(
        self: BuildContext,
        path: []const u8,
        imports: []const std.Build.Module.Import,
    ) *std.Build.Module {
        const result = self.b.createModule(.{
            .root_source_file = self.b.path(path),
            .target = self.target,
            .optimize = self.optimize,
            .imports = imports,
        });
        result.addImport("test_support", self.test_support);
        return result;
    }

    pub fn fast(self: BuildContext) BuildContext {
        var result = self;
        result.optimize = .fast;
        return result;
    }
};

const Module = std.Build.Module;

pub const StoreModules = struct {
    io: *Module,
    invariant: *Module,
    jsonl: *Module,
    durable: *Module,

    pub fn init(ctx: BuildContext, comptime libs: []const u8) StoreModules {
        const io = ctx.module(libs ++ "/core/src/io_helpers.zig", &.{});
        const invariant = ctx.module(libs ++ "/core/src/invariant.zig", &.{});
        const jsonl = ctx.module(libs ++ "/jsonl_core/src/lib.zig", &.{});
        const durable = ctx.module(libs ++ "/durable_store/src/lib.zig", &.{
            .{ .name = "core_io", .module = io },
            .{ .name = "core_invariant", .module = invariant },
            .{ .name = "jsonl_core", .module = jsonl },
        });
        return .{ .io = io, .invariant = invariant, .jsonl = jsonl, .durable = durable };
    }
};

pub const SeqLibraries = struct {
    store: StoreModules,
    calendar: *Module,
    selection: *Module,
    definitions: *Module,
    trace: *Module,

    pub fn init(ctx: BuildContext, comptime libs: []const u8) SeqLibraries {
        const store = StoreModules.init(ctx, libs);
        const compat = ctx.module(libs ++ "/definition_compat/src/root.zig", &.{});
        return .{
            .store = store,
            .calendar = ctx.module(libs ++ "/core/src/calendar.zig", &.{}),
            .selection = ctx.module(libs ++ "/core/src/selection.zig", &.{}),
            .definitions = ctx.module(libs ++ "/definition_core/src/root.zig", &.{
                .{ .name = "definition_compat", .module = compat },
                .{ .name = "durable_store", .module = store.durable },
            }),
            .trace = ctx.module(libs ++ "/trace_core/src/root.zig", &.{
                .{ .name = "jsonl_core", .module = store.jsonl },
            }),
        };
    }
};

pub const SeqModules = struct {
    root: *Module,
    core: *Module,
    time: *Module,

    pub fn init(ctx: BuildContext, comptime src: []const u8, libs: SeqLibraries) SeqModules {
        const c_time = ctx.b.addTranslateC(.{
            .root_source_file = ctx.b.path(src ++ "/time.h"),
            .target = ctx.target,
            .optimize = ctx.optimize,
        });
        const time = ctx.module(src ++ "/time_utils.zig", &.{
            .{ .name = "core_calendar", .module = libs.calendar },
            .{ .name = "c_time", .module = c_time.createModule() },
            .{ .name = "trace_core", .module = libs.trace },
        });
        const meta = addVersionModule(ctx.b, @embedFile("VERSION"));
        const core = ctx.module(src ++ "/v1/root.zig", &.{
            .{ .name = "app_meta", .module = meta },
            .{ .name = "core_selection", .module = libs.selection },
            .{ .name = "definition_core", .module = libs.definitions },
            .{ .name = "durable_store", .module = libs.store.durable },
            .{ .name = "jsonl_core", .module = libs.store.jsonl },
            .{ .name = "trace_core", .module = libs.trace },
            .{ .name = "seq_time", .module = time },
        });
        const root = ctx.module(src ++ "/v1/main.zig", &.{
            .{ .name = "app_meta", .module = meta },
            .{ .name = "definition_core", .module = libs.definitions },
            .{ .name = "durable_store", .module = libs.store.durable },
            .{ .name = "seq_v1_core", .module = core },
        });
        root.strip = ctx.optimize == .fast;
        return .{ .root = root, .core = core, .time = time };
    }
};
