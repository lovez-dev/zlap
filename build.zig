//! Build steps for the zlap library, tests, and benchmark example.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zlap = b.addModule("zlap", .{
        .root_source_file = b.path("src/zlap.zig"),
        .target = target,
        .optimize = optimize,
    });

    const example = b.addExecutable(.{
        .name = "basic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/basic.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zlap", .module = zlap },
            },
        }),
    });
    b.installArtifact(example);

    const tests = b.addTest(.{ .root_module = zlap });
    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_tests.step);

    const run_example = b.addRunArtifact(example);

    const run_step = b.step("run-example", "Run the basic example");
    run_step.dependOn(&run_example.step);

    // Benchmarks reuse the run-example executable; only the step name differs.
    b.step("bench", "Run the basic benchmark").dependOn(&run_example.step);
}
