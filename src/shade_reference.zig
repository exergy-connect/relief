//! The brightness of one pixel, worked out alone: every ray sample up to
//! `reach`, without the ceilings and vectors of `shade`. For tests and
//! benchmarks, which compare bytes with it.
const std = @import("std");
pub const color = @import("color.zig");
pub const shade = @import("shade.zig");

/// Fill `out` (width * height, no padding) with the factors of the whole frame.
pub fn factors(depth: color.Depth, light: shade.Light, out: []f32) !void {
    var steps: [shade.max_reach + 1][4]f32 = undefined;
    const toward = try shade.table(light, &steps);
    const casts = light.shadows and light.reach > 0 and light.elevation < 90;
    for (0..depth.height) |y| for (0..depth.width) |x| {
        out[y * depth.width + x] = pixel(depth, light, toward, if (casts) steps[1 .. @as(usize, light.reach) + 1] else &.{}, x, y);
    };
}

fn pixel(depth: color.Depth, light: shade.Light, toward: [3]f32, steps: []const [4]f32, x: usize, y: usize) f32 {
    const d = depth.row(y)[x];
    if (!std.math.isFinite(d)) return 1;
    const left = finiteOr(depth.row(y)[x -| 1], d);
    const right = finiteOr(depth.row(y)[@min(x + 1, depth.width - 1)], d);
    const above = finiteOr(depth.row(y -| 1)[x], d);
    const below = finiteOr(depth.row(@min(y + 1, depth.height - 1))[x], d);
    const half = 0.5 * light.scale;
    const nx = (right - left) * half;
    const ny = (below - above) * half;
    const dot = nx * toward[0] + ny * toward[1] + toward[2];
    var lit: f32 = if (dot > 0) dot / @sqrt(nx * nx + ny * ny + 1) else 0;
    if (lit > 0) for (steps) |step| {
        const sx = @as(i64, @intCast(x)) + @as(i64, @intFromFloat(step[0]));
        const sy = @as(i64, @intCast(y)) + @as(i64, @intFromFloat(step[1]));
        if (sx < 0 or sy < 0 or sx >= depth.width or sy >= depth.height) break;
        const v = depth.row(@intCast(sy))[@intCast(sx)];
        if (std.math.isFinite(v) and -v * light.scale > -d * light.scale + step[2]) {
            lit = 0;
            break;
        }
    };
    return light.ambient + (1 - light.ambient) * lit;
}

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}
