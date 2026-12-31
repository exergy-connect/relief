const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const relief = b.addModule("relief", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const design = b.addLibrary(.{
        .name = "design",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/reconstruction/design.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "relief", .module = relief }},
        }),
    });
    b.step("install-design", "Build the sampling experiment bridge").dependOn(&b.addInstallArtifact(design, .{}).step);

    const node = b.addLibrary(.{
        .name = "relief_comfy",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("comfy/bridge.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "relief", .module = relief }},
        }),
    });
    const comfy = b.step("comfy", "Package the ComfyUI custom node");
    comfy.dependOn(&b.addInstallFile(node.getEmittedBin(), b.fmt("ComfyUI-Relief/{s}", .{node.out_filename})).step);
    comfy.dependOn(&b.addInstallFile(b.path("comfy/node.py"), "ComfyUI-Relief/__init__.py").step);
    comfy.dependOn(&b.addInstallFile(b.path("LICENSE"), "ComfyUI-Relief/LICENSE").step);

    const test_step = b.step("test", "Test the library and corrugation experiment");
    const experiment = b.createModule(.{
        .root_source_file = b.path("experiments/corrugation.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{ .root_module = relief });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const freestanding = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding });
    test_step.dependOn(&b.addObject(.{
        .name = "freestanding",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/freestanding.zig"),
            .target = freestanding,
            .optimize = optimize,
            .imports = &.{.{ .name = "relief", .module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = freestanding,
                .optimize = optimize,
            }) }},
        }),
    }).step);

    // The standalone experiment writes its numeric report to stderr.
    const report = std.Build.Step.Run.create(b, "Run corrugation experiment");
    report.addArtifactArg(b.addTest(.{ .root_module = experiment }));
    report.stdio = .inherit;
    test_step.dependOn(&report.step);

    // Keep synthetic reference code outside the production import graph.
    for ([_]struct { name: []const u8, path: []const u8, description: []const u8 }{
        .{ .name = "synthetic", .path = "bench/reconstruction/main.zig", .description = "Run the synthetic reconstruction benchmark" },
        .{ .name = "confidence", .path = "bench/reconstruction/blind.zig", .description = "Validate single-image confidence without supplied geometry" },
        .{ .name = "complexity", .path = "bench/reconstruction/complexity.zig", .description = "Measure paired recovery changes across two, three and four waves" },
        .{ .name = "crossed", .path = "bench/reconstruction/crossed.zig", .description = "Map two-dimensional frequency mixtures" },
    }) |suite| {
        const module = b.createModule(.{
            .root_source_file = b.path(suite.path),
            .target = target,
            .optimize = optimize,
        });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        const runner = b.addRunArtifact(b.addExecutable(.{ .name = suite.name, .root_module = module }));
        runner.setCwd(b.path("."));
        runner.stdio = .inherit;
        forwardArgs(b, runner);
        b.step(suite.name, suite.description).dependOn(&runner.step);
    }

    for ([_]struct { name: []const u8, path: []const u8, description: []const u8 }{
        .{ .name = "reconstruct", .path = "bench/reconstruction/recover.zig", .description = "Compare recovery from normals and calibrated intensities" },
        .{ .name = "dense", .path = "examples/dense.zig", .description = "Reconstruct from request.json into results.json" },
        .{ .name = "dense-bench", .path = "bench/reconstruction/timing.zig", .description = "Measure bounded dense reconstruction passes" },
        .{ .name = "patches", .path = "bench/reconstruction/patches.zig", .description = "Compare G3 local quadratics with G2 on paired exposures" },
        .{ .name = "recover-cut", .path = "examples/recover_cut.zig", .description = "Compare the two G2 solvers on the cut G1 fixture" },
        .{ .name = "geometry", .path = "examples/geometry.zig", .description = "Explore normals and graph cuts on a signed surface" },
        .{ .name = "preview", .path = "examples/preview.zig", .description = "Render the sailboat and depth previews under zig-out" },
        .{ .name = "bench", .path = "bench/color.zig", .description = "Benchmark colorization and fitting (use -Doptimize=ReleaseFast)" },
        .{ .name = "bench-bytes", .path = "bench/byte_lookup.zig", .description = "Benchmark white-near depth bytes (-- width file.u8)" },
    }) |tool| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.path),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "relief", .module = relief }},
            }),
        });
        const run = b.addRunArtifact(exe);
        if (std.mem.eql(u8, tool.name, "dense-bench") or std.mem.eql(u8, tool.name, "bench-bytes")) forwardArgs(b, run);
        if (std.mem.eql(u8, tool.name, "dense")) {
            const install = b.addInstallArtifact(exe, .{});
            b.step("install-dense", "Install the headless estimator").dependOn(&install.step);
            forwardArgs(b, run);
        }
        run.setCwd(b.path("."));
        run.stdio = .inherit;
        b.step(tool.name, tool.description).dependOn(&run.step);
    }
}

/// Pass everything after `--` to run. Zig 0.17 replaced Build.args with addPassthruArgs.
fn forwardArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        run.addPassthruArgs();
    } else if (b.args) |args| run.addArgs(args);
}
