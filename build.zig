const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const use_f64 = b.option(
        bool,
        "use-f64-numbers",
        "Use f64 numbers instead of the self-implemented decimal128 backend",
    ) orelse false;
    const num_opts = b.addOptions();
    num_opts.addOption(bool, "use_f64_numbers", use_f64);

    // CLI: zig build run -- "1 + 2 * 3" --set x=10
    const exe = b.addExecutable(.{
        .name = "feel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addOptions("build_options", num_opts);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Evaluate a FEEL expression");
    run_step.dependOn(&run_cmd.step);

    // TCK conformance report: zig build tck-report -- conformance/tck-cl3.json
    const tck_report = b.addExecutable(.{
        .name = "tck-report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tck_report_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tck_report.root_module.addOptions("build_options", num_opts);
    b.installArtifact(tck_report);

    const tck_run = b.addRunArtifact(tck_report);
    tck_run.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        tck_run.addArgs(args);
    }
    const tck_step = b.step("tck-report", "Run the DMN TCK conformance report");
    tck_step.dependOn(&tck_run.step);

    // Tests: zig build test
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/feel.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    unit_tests.root_module.addOptions("build_options", num_opts);
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run the FEEL conformance suite");
    test_step.dependOn(&run_unit_tests.step);
}
