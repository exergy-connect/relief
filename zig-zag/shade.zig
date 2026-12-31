//! Benchmarks of shading, for zig-zag; see README.md. zig-zag provides the
//! `benchmark` module and finds the others by their names in src/. A source
//! file can be in one module only, so `color` and `shade` come with the
//! reference.
const std = @import("std");
const benchmark = @import("benchmark");
const reference = @import("shade_reference");
const color = reference.color;
const shade = reference.shade;

const width = 1024;
const height = 512;
const light = shade.Light{ .scale = 40 };

const Scene = enum { smooth, objects, noise };

/// A wave between -1 and 1 made of parabolas, the same with every math library.
fn wave(x: f32) f32 {
    const t = x - 2 * @floor(x / 2) - 1;
    return 4 * t * (1 - @abs(t));
}

fn fill(scene: Scene, depths: []f32, random: std.Random) void {
    for (depths, 0..) |*d, i| {
        const x: f32 = @floatFromInt(i % width);
        const y: f32 = @floatFromInt(i / width);
        const n = random.float(f32);
        const surface = 5 + 2.4 * wave(x / 970 + y / 1660) + 1.2 * wave(y / 530 - x / 2800) + 0.2 * wave(x / 28 + y / 72) + 0.02 * n;
        d.* = switch (scene) {
            .smooth => surface,
            // Boxes in front of the surface, with sharp edges.
            .objects => if (@mod(x, 190) < 70 and @mod(y + x / 4, 130) < 55) surface - 0.8 else surface,
            .noise => 1 + 8 * n,
        };
    }
}

fn run(comptime scene: Scene) !void {
    var b = try benchmark.init(.{
        .name = "shade " ++ @tagName(scene),
        .unit = "ns/frame",
        .warmup_iterations = 3,
        .iterations_per_sample = 5,
        .samples = 9,
        .regression_tolerance = 0.03,
        .counters = &.{
            .{ .event = .cpu_cycles },
            .{ .event = .instructions_retired },
            .{ .event = .branches_retired },
            .{ .event = .branch_misses },
        },
    });
    defer b.deinit();
    const memory = try std.heap.page_allocator.alloc(f32, 3 * width * height);
    defer std.heap.page_allocator.free(memory);
    const depths = memory[0 .. width * height];
    const factors = memory[width * height ..][0 .. width * height];
    const expected = memory[2 * width * height ..];
    fill(scene, depths, b.random());
    const depth = color.Depth{ .data = depths, .width = width, .height = height, .stride = width };
    const target = shade.Factors{ .data = factors, .width = width, .height = height, .stride = width };
    const all = color.Rect{ .x = 0, .y = 0, .width = width, .height = height };
    while (try b.next()) {
        try shade.factorsInto(depth, target, light, all);
        b.consume(factors.ptr);
    }
    try reference.factors(depth, light, expected);
    b.verify(std.mem.eql(u8, std.mem.sliceAsBytes(factors), std.mem.sliceAsBytes(expected)));
    try b.report();
}

test "benchmark: shade smooth" {
    try run(.smooth);
}

test "benchmark: shade objects" {
    try run(.objects);
}

test "benchmark: shade noise" {
    try run(.noise);
}

// Darkening the colors alone, with the brightness of the smooth scene.
test "benchmark: shade colors" {
    var b = try benchmark.init(.{
        .name = "shade colors",
        .unit = "ns/frame",
        .warmup_iterations = 10,
        .iterations_per_sample = 40,
        .samples = 9,
        .regression_tolerance = 0.03,
        .counters = &.{ .{ .event = .cpu_cycles }, .{ .event = .instructions_retired } },
    });
    defer b.deinit();
    const gpa = std.heap.page_allocator;
    const floats = try gpa.alloc(f32, 2 * width * height);
    defer gpa.free(floats);
    const depths = floats[0 .. width * height];
    const factors = floats[width * height ..];
    const pixels = try gpa.alloc([4]u8, width * height);
    defer gpa.free(pixels);
    fill(.smooth, depths, b.random());
    const all = color.Rect{ .x = 0, .y = 0, .width = width, .height = height };
    const brightness = shade.Factors{ .data = factors, .width = width, .height = height, .stride = width };
    try shade.factorsInto(.{ .data = depths, .width = width, .height = height, .stride = width }, brightness, light, all);
    const target = color.Target{ .data = pixels, .width = width, .height = height, .stride = width };
    paint(pixels);
    while (try b.next()) {
        try shade.applyFactors(target, brightness, all);
        b.consume(pixels.ptr);
    }
    paint(pixels);
    try shade.applyFactors(target, brightness, all);
    var correct = true;
    for (pixels, factors, 0..) |px, f, i| {
        const old = painted(i);
        for (px[0..3], old[0..3]) |new, v| {
            if (old[3] != 0 and new != @as(u8, @intFromFloat(@round(@as(f32, @floatFromInt(v)) * f)))) correct = false;
            if (old[3] == 0 and new != v) correct = false;
        }
        if (px[3] != old[3]) correct = false;
    }
    b.verify(correct);
    try b.report();
}

/// Every color value, and a transparent pixel now and then.
fn painted(i: usize) [4]u8 {
    return .{ @truncate(i), @truncate(i / 3), @truncate(i *% 7), if (i % 97 == 0) 0 else 255 };
}

fn paint(pixels: [][4]u8) void {
    for (pixels, 0..) |*px, i| px.* = painted(i);
}
