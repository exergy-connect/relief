//! Directional shading and cast shadows over a colored depth plane.
//!
//! Each output pixel depends only on the depths around it: its four neighbors
//! for the surface normal, and the samples along the ray toward the light for
//! the cast shadow. Shading a rectangle therefore gives the same bytes as
//! shading the whole frame, which is what lets `video` redraw only the tiles
//! that changed.
const std = @import("std");
const builtin = @import("builtin");
const color = @import("color.zig");

pub const Light = struct {
    /// Direction toward the light in the image plane, in degrees. 0 points
    /// along +x and 90 along +y (down the image). 225 is a light at top left.
    azimuth: f32 = 225,
    /// Height of the light above the image plane, in degrees.
    elevation: f32 = 35,
    /// Pixels of height per depth unit. Increasing depth points away from the
    /// camera, so height is `-depth * scale`.
    scale: f32 = 1,
    /// Brightness of surfaces that face away from the light or lie in shadow.
    ambient: f32 = 0.25,
    shadows: bool = true,
    /// Longest cast shadow, in pixels along the light direction.
    reach: u16 = 64,

    pub fn validate(self: Light) !void {
        if (!std.math.isFinite(self.azimuth) or !(self.elevation > 0 and self.elevation <= 90) or
            !std.math.isFinite(self.scale) or !(self.ambient >= 0 and self.ambient <= 1))
            return error.InvalidLight;
    }

    /// How far, in pixels, a depth change can move the output: one pixel for
    /// the normals, plus the shadow reach on the side away from the light.
    pub fn spread(self: Light) Spread {
        const p = Prepared.init(self);
        var s = Spread{};
        if (p.casts) {
            const rx: usize = @intFromFloat(@ceil(@as(f32, @floatFromInt(self.reach)) * @abs(p.dx)));
            const ry: usize = @intFromFloat(@ceil(@as(f32, @floatFromInt(self.reach)) * @abs(p.dy)));
            // A change at q shades the pixels whose rays pass q: q - s * direction.
            if (p.dx > 0) s.left += rx else s.right += rx;
            if (p.dy > 0) s.up += ry else s.down += ry;
        }
        return s;
    }
};

/// Pixels of influence on each side of a change. Includes the normals' one pixel.
pub const Spread = struct { left: usize = 1, right: usize = 1, up: usize = 1, down: usize = 1 };

const Prepared = struct {
    light: [3]f32,
    dx: f32,
    dy: f32,
    rise: f32,
    casts: bool,

    fn init(l: Light) Prepared {
        const az = l.azimuth * std.math.pi / 180;
        const el = l.elevation * std.math.pi / 180;
        const flat = @cos(el);
        const casts = l.shadows and l.reach > 0 and l.elevation < 90;
        return .{
            .light = .{ flat * @cos(az), flat * @sin(az), @sin(el) },
            .dx = @cos(az),
            .dy = @sin(az),
            .rise = if (casts) @tan(el) else 0,
            .casts = casts,
        };
    }
};

/// Longest `reach` that `apply` accepts.
pub const max_reach = 1024;

/// Side of the blocks that share one early-exit ceiling.
const block = 32;

/// The ray's integer steps and its height above the start at each step.
const Steps = struct {
    dx: [max_reach + 1]i32 = undefined,
    dy: [max_reach + 1]i32 = undefined,
    rise: [max_reach + 1]f32 = undefined,
};

/// Shade `rect` of `target`, already colored from `depth`, in place. Reads
/// depths outside the rectangle as needed. Leaves pixels with nonfinite depth
/// or zero alpha as they are.
pub fn apply(depth: color.Depth, target: color.Target, light: Light, rect: color.Rect) !void {
    try light.validate();
    if (light.reach > max_reach) return error.InvalidLight;
    try depth.validate();
    try target.validate();
    if (target.width != depth.width or target.height != depth.height) return error.ShapeMismatch;
    _ = try target.subview(rect);
    if (rect.width == 0 or rect.height == 0) return;
    const p = Prepared.init(light);
    var steps: Steps = .{};
    fillSteps(p, light.reach, &steps);
    // Each block gets the lowest ceiling that still covers every ray from it.
    var by = rect.y;
    while (by < rect.y + rect.height) : (by += block) {
        var bx = rect.x;
        while (bx < rect.x + rect.width) : (bx += block) {
            const b = color.Rect{ .x = bx, .y = by, .width = @min(block, rect.x + rect.width - bx), .height = @min(block, rect.y + rect.height - by) };
            const ceiling = if (p.casts) highest(depth, light, p, b) else 0;
            shadeBlock(depth, target, light, p, &steps, ceiling, b);
        }
    }
}

fn fillSteps(p: Prepared, reach: usize, steps: *Steps) void {
    if (p.casts) for (1..reach + 1) |s| {
        const t: f32 = @floatFromInt(s);
        steps.dx[s] = @intFromFloat(@round(t * p.dx));
        steps.dy[s] = @intFromFloat(@round(t * p.dy));
        steps.rise[s] = t * p.rise;
    };
}

/// What a GPU port needs to shade like `apply`. `steps[s]` for s in
/// 1..reach holds the ray's x and y offsets and its rise at step s. Returns
/// the unit vector toward the light, and zero steps when nothing casts.
pub fn table(light: Light, steps: [][4]f32) ![3]f32 {
    try light.validate();
    if (light.reach > max_reach or steps.len < @as(usize, light.reach) + 1) return error.InvalidLight;
    const p = Prepared.init(light);
    var all: Steps = .{};
    fillSteps(p, light.reach, &all);
    @memset(steps, .{ 0, 0, 0, 0 });
    if (p.casts) for (1..@as(usize, light.reach) + 1) |s| {
        steps[s] = .{ @floatFromInt(all.dx[s]), @floatFromInt(all.dy[s]), all.rise[s], 0 };
    };
    return p.light;
}

fn shadeBlock(depth: color.Depth, target: color.Target, light: Light, p: Prepared, steps: *const Steps, ceiling: f32, rect: color.Rect) void {
    var buffer: [block]f32 = undefined;
    const factors = buffer[0..rect.width];
    for (rect.y..rect.y + rect.height) |y| {
        // Where the depth is nonfinite the factor is 1, which keeps the color.
        factorRow(depth, light, p, steps, ceiling, rect.x, y, factors);
        darken(target.row(y)[rect.x..][0..rect.width], factors);
    }
}

fn factorBlock(depth: color.Depth, factors: Factors, light: Light, p: Prepared, steps: *const Steps, ceiling: f32, rect: color.Rect) void {
    for (rect.y..rect.y + rect.height) |y| {
        factorRow(depth, light, p, steps, ceiling, rect.x, y, factors.row(y)[rect.x..][0..rect.width]);
    }
}

/// Brightness of the pixels from (x0, y) on, and 1 where the depth is nonfinite.
fn factorRow(depth: color.Depth, light: Light, p: Prepared, steps: *const Steps, ceiling: f32, x0: usize, y: usize, out: []f32) void {
    const row = depth.row(y);
    var i: usize = 0;
    if (std.simd.suggestVectorLength(f32)) |n| {
        // Packets need both neighbors of each pixel, so the first and last
        // columns of the picture are left to the scalar code.
        if (x0 == 0 and out.len > 0) {
            out[0] = if (std.math.isFinite(row[0])) factorAt(depth, light, p, steps, ceiling, 0, y) else 1;
            i = 1;
        }
        while (i + n <= out.len and x0 + i + n < depth.width) : (i += n) {
            out[i..][0..n].* = factorPacket(n, depth, light, p, steps, ceiling, x0 + i, y);
        }
    }
    for (out[i..], x0 + i..) |*f, x| {
        f.* = if (std.math.isFinite(row[x])) factorAt(depth, light, p, steps, ceiling, x, y) else 1;
    }
}

/// `factorAt` for n pixels side by side, with the same operations in the same
/// order, and 1 where the depth is nonfinite.
inline fn factorPacket(comptime n: usize, depth: color.Depth, light: Light, p: Prepared, steps: *const Steps, ceiling: f32, x: usize, y: usize) @Vector(n, f32) {
    const V = @Vector(n, f32);
    const zero: V = @splat(0);
    const one: V = @splat(1);
    const row = depth.row(y);
    const d: V = row[x..][0..n].*;
    const finite = d - d == zero;
    const left = finiteOrPacket(n, row[x - 1 ..][0..n].*, d);
    const right = finiteOrPacket(n, row[x + 1 ..][0..n].*, d);
    const above = finiteOrPacket(n, depth.row(y -| 1)[x..][0..n].*, d);
    const below = finiteOrPacket(n, depth.row(@min(y + 1, depth.height - 1))[x..][0..n].*, d);
    const half: V = @splat(0.5 * light.scale);
    const nx = (right - left) * half;
    const ny = (below - above) * half;
    const dot = nx * @as(V, @splat(p.light[0])) + ny * @as(V, @splat(p.light[1])) + @as(V, @splat(p.light[2]));
    var lit = @select(f32, dot > zero, dot / @sqrt(nx * nx + ny * ny + one), zero);
    if (p.casts) {
        const cast = finite & (lit > zero);
        if (@reduce(.Or, cast)) lit = @select(f32, shadowedPacket(n, depth, light, steps, ceiling, x, y, -d * @as(V, @splat(light.scale)), cast), zero, lit);
    }
    const ambient: V = @splat(light.ambient);
    return @select(f32, finite, ambient + @as(V, @splat(1 - light.ambient)) * lit, one);
}

inline fn finiteOrPacket(comptime n: usize, v: @Vector(n, f32), fallback: @Vector(n, f32)) @Vector(n, f32) {
    return @select(f32, v - v == @as(@Vector(n, f32), @splat(0)), v, fallback);
}

/// Brightness of the pixel at (x, y), whose depth is finite.
inline fn factorAt(depth: color.Depth, light: Light, p: Prepared, steps: *const Steps, ceiling: f32, x: usize, y: usize) f32 {
    const w = depth.width;
    const h = depth.height;
    const half = 0.5 * light.scale;
    const row = depth.row(y);
    const d = row[x];
    const left = finiteOr(row[if (x == 0) 0 else x - 1], d);
    const right = finiteOr(row[@min(x + 1, w - 1)], d);
    const above = finiteOr(depth.row(if (y == 0) 0 else y - 1)[x], d);
    const below = finiteOr(depth.row(@min(y + 1, h - 1))[x], d);
    // Height is -depth * scale; the normal is (-dh/dx, -dh/dy, 1).
    const nx = (right - left) * half;
    const ny = (below - above) * half;
    const dot = nx * p.light[0] + ny * p.light[1] + p.light[2];
    var lit: f32 = 0;
    // A finite nonpositive dot is ambient-only, so skip sqrt and divide.
    if (dot > 0) {
        const len = @sqrt(nx * nx + ny * ny + 1);
        lit = dot / len;
    } else if (!std.math.isFinite(dot)) {
        // Preserve the old NaN and infinity behavior for extreme inputs.
        const len = @sqrt(nx * nx + ny * ny + 1);
        lit = @max(0, dot / len);
    }
    if (lit > 0 and p.casts and shadowed(depth, light.reach, light.scale, steps, ceiling, x, y, -d * light.scale, 1)) lit = 0;
    return light.ambient + (1 - light.ambient) * lit;
}

/// Per-pixel brightness, the part of shading that depends only on depths.
/// Row-major; the stride counts elements.
pub const Factors = struct {
    data: []f32,
    width: usize,
    height: usize,
    stride: usize,

    pub fn row(self: Factors, y: usize) []f32 {
        return self.data[y * self.stride ..][0..self.width];
    }

    fn validate(self: Factors) !void {
        if (self.width == 0 or self.height == 0) return;
        if (self.stride < self.width) return error.InvalidStride;
        const last = try std.math.mul(usize, self.height - 1, self.stride);
        if (try std.math.add(usize, last, self.width) > self.data.len) return error.ShortBuffer;
    }
};

/// Store the brightness `apply` would use for each pixel of `rect`, and 1
/// where the depth is nonfinite. `applyFactors` then shades a picture colored
/// with any mapping to the same bytes as `apply`.
pub fn factorsInto(depth: color.Depth, factors: Factors, light: Light, rect: color.Rect) !void {
    try light.validate();
    if (light.reach > max_reach) return error.InvalidLight;
    try depth.validate();
    try factors.validate();
    if (factors.width != depth.width or factors.height != depth.height) return error.ShapeMismatch;
    _ = try depth.subview(rect);
    if (rect.width == 0 or rect.height == 0) return;
    const p = Prepared.init(light);
    var steps: Steps = .{};
    fillSteps(p, light.reach, &steps);
    var by = rect.y;
    while (by < rect.y + rect.height) : (by += block) {
        var bx = rect.x;
        while (bx < rect.x + rect.width) : (bx += block) {
            const b = color.Rect{ .x = bx, .y = by, .width = @min(block, rect.x + rect.width - bx), .height = @min(block, rect.y + rect.height - by) };
            const ceiling = if (p.casts) highest(depth, light, p, b) else 0;
            factorBlock(depth, factors, light, p, &steps, ceiling, b);
        }
    }
}

/// Shade `rect` of `target` with stored factors. Leaves zero-alpha pixels.
pub fn applyFactors(target: color.Target, factors: Factors, rect: color.Rect) !void {
    try target.validate();
    try factors.validate();
    if (factors.width != target.width or factors.height != target.height) return error.ShapeMismatch;
    _ = try target.subview(rect);
    for (rect.y..rect.y + rect.height) |y| {
        darken(target.row(y)[rect.x..][0..rect.width], factors.row(y)[rect.x..][0..rect.width]);
    }
}

/// Multiply the colors of `pixels` by `factors`, from 0 to 1, rounding halves
/// up. Alpha stays, and so do pixels without any.
fn darken(pixels: [][4]u8, factors: []const f32) void {
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) if (std.simd.suggestVectorLength(f32)) |n| {
        const U = @Vector(n, u32);
        const F = @Vector(n, f32);
        while (i + n <= pixels.len) : (i += n) {
            const bytes = std.mem.sliceAsBytes(pixels[i..][0..n])[0 .. 4 * n];
            const old: U = @bitCast(@as(@Vector(4 * n, u8), bytes.*));
            const f: F = factors[i..][0..n].*;
            const alpha = old & @as(U, @splat(0xff00_0000));
            var new = alpha;
            inline for (.{ 0, 8, 16 }) |shift| {
                const value: @Vector(n, i32) = @intCast((old >> @splat(shift)) & @as(U, @splat(255)));
                const exact = @as(F, @floatFromInt(value)) * f;
                // Adding 0.5 first would round some values just below a half up.
                const whole: @Vector(n, i32) = @intFromFloat(exact);
                const up = exact - @as(F, @floatFromInt(whole)) >= @as(F, @splat(0.5));
                const rounded: @Vector(n, u8) = @intCast(whole + @as(@Vector(n, i32), @intFromBool(up)));
                new |= @as(U, rounded) << @splat(shift);
            }
            const kept: U = @select(u32, alpha == @as(U, @splat(0)), old, new);
            bytes.* = @as(@Vector(4 * n, u8), @bitCast(kept));
        }
    };
    for (pixels[i..], factors[i..]) |*px, f| {
        if (px[3] == 0) continue;
        inline for (0..3) |c| px[c] = darkened(px[c], f);
    }
}

fn darkened(value: u8, factor: f32) u8 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(value)) * factor));
}

test "colors darken exactly around every rounding step, alone and side by side" {
    var pixels: [23][4]u8 = undefined;
    var factors: [23]f32 = undefined;
    var expected: [23][4]u8 = undefined;
    var count: usize = 0;
    for (1..256) |value| for (0..value) |step| {
        // The factor nearest to a product of step + 0.5, and those beside it.
        const v: f32 = @floatFromInt(value);
        const middle = (@as(f32, @floatFromInt(step)) + 0.5) / v;
        for ([_]f32{ std.math.nextAfter(f32, middle, 0), middle, std.math.nextAfter(f32, middle, 1), @as(f32, @floatFromInt(step)) / v, 1 }) |f| {
            const c: u8 = @intCast(value);
            const alpha: u8 = switch (count % 5) {
                0 => 0,
                1 => 1,
                else => 255,
            };
            pixels[count] = .{ c, 255 - c, c / 2, alpha };
            factors[count] = f;
            expected[count] = pixels[count];
            if (alpha != 0) for (expected[count][0..3]) |*e| {
                e.* = darkened(e.*, f);
            };
            count += 1;
            if (count < pixels.len) continue;
            count = 0;
            darken(&pixels, &factors);
            try std.testing.expectEqualSlices([4]u8, &expected, &pixels);
        }
    };
}

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

/// Follow the rays of n pixels side by side. Every ray takes the same steps, so
/// step s of all of them reads n adjacent depths. Pixels without `cast` give false.
inline fn shadowedPacket(comptime n: usize, depth: color.Depth, light: Light, steps: *const Steps, ceiling: f32, x: usize, y: usize, h0: @Vector(n, f32), cast: @Vector(n, bool)) @Vector(n, bool) {
    const V = @Vector(n, f32);
    const w: i64 = @intCast(depth.width);
    const h: i64 = @intCast(depth.height);
    const stride: i64 = @intCast(depth.stride);
    const ix: i64 = @intCast(x);
    const iy: i64 = @intCast(y);
    const top: V = @splat(ceiling);
    const scale: V = @splat(light.scale);
    var active = cast;
    var hits: @Vector(n, bool) = @splat(false);
    for (1..@as(usize, light.reach) + 1) |s| {
        const ray = h0 + @as(V, @splat(steps.rise[s]));
        active = active & (ray < top);
        if (!@reduce(.Or, active)) break;
        const sx = ix + steps.dx[s];
        const sy = iy + steps.dy[s];
        if (sy < 0 or sy >= h) break;
        if (sx < 0 or sx + n > w) {
            // Some rays leave the picture before others: finish them one by one.
            inline for (0..n) |lane| {
                if (active[lane]) hits[lane] = shadowed(depth, light.reach, light.scale, steps, ceiling, x + lane, y, h0[lane], s);
            }
            break;
        }
        const v: V = depth.data[@intCast(sy * stride + sx)..][0..n].*;
        const hit = active & (v - v == @as(V, @splat(0))) & (-v * scale > ray);
        hits = hits | hit;
        active = active & !hit;
    }
    return hits;
}

/// Whether the ray from (x, y) at height h0 meets a surface from step `first` on.
fn shadowed(depth: color.Depth, reach: usize, scale: f32, steps: *const Steps, ceiling: f32, x: usize, y: usize, h0: f32, first: usize) bool {
    const w: i64 = @intCast(depth.width);
    const h: i64 = @intCast(depth.height);
    const stride: i64 = @intCast(depth.stride);
    const ix: i64 = @intCast(x);
    const iy: i64 = @intCast(y);
    var s = first;
    while (s <= reach) : (s += 1) {
        const ray = h0 + steps.rise[s];
        // Nothing the ray can still meet is higher: the answer is already known.
        if (ray >= ceiling) return false;
        const sx = ix + steps.dx[s];
        const sy = iy + steps.dy[s];
        if (sx < 0 or sy < 0 or sx >= w or sy >= h) return false;
        const d = depth.data[@intCast(sy * stride + sx)];
        if (std.math.isFinite(d) and -d * scale > ray) return true;
    }
    return false;
}

/// The highest surface any ray from `rect` can reach. Only used to stop rays
/// early, so the result does not depend on the rectangle.
fn highest(depth: color.Depth, light: Light, p: Prepared, rect: color.Rect) f32 {
    const reach: f32 = @floatFromInt(light.reach);
    const rx: usize = @intFromFloat(@ceil(reach * @abs(p.dx)) + 1);
    const ry: usize = @intFromFloat(@ceil(reach * @abs(p.dy)) + 1);
    const x0 = if (p.dx < 0) rect.x -| rx else rect.x;
    const x1 = @min(depth.width, rect.x + rect.width + if (p.dx > 0) rx else 0);
    const y0 = if (p.dy < 0) rect.y -| ry else rect.y;
    const y1 = @min(depth.height, rect.y + rect.height + if (p.dy > 0) ry else 0);
    // The highest surface has the least depth, or the greatest if scale is negative.
    const sign: f32 = if (light.scale < 0) -1 else 1;
    const V = @Vector(8, f32);
    const signs: V = @splat(sign);
    const inf: V = @splat(std.math.inf(f32));
    var lanes = inf;
    var least = std.math.inf(f32);
    for (y0..y1) |y| {
        const r = depth.row(y)[x0..x1];
        var i: usize = 0;
        while (i + 8 <= r.len) : (i += 8) {
            const v: V = r[i..][0..8].*;
            // Nonfinite depths are skipped: NaN fails the test, and an
            // infinity minus itself is NaN.
            lanes = @min(lanes, @select(f32, v - v == @as(V, @splat(0)), v * signs, inf));
        }
        for (r[i..]) |d| {
            if (std.math.isFinite(d)) least = @min(least, d * sign);
        }
    }
    least = @min(least, @reduce(.Min, lanes));
    return if (std.math.isFinite(least)) -least * @abs(light.scale) else -std.math.inf(f32);
}

test "a flat plane facing the camera takes the light's elevation" {
    const t = std.testing;
    var depths: [16]f32 = @splat(2);
    var pixels: [16]color.Pixel = @splat(.{ 200, 100, 50, 255 });
    const depth = color.Depth{ .data = &depths, .width = 4, .height = 4, .stride = 4 };
    const light = Light{ .elevation = 30, .ambient = 0 };
    try apply(depth, .{ .data = &pixels, .width = 4, .height = 4, .stride = 4 }, light, .{ .x = 0, .y = 0, .width = 4, .height = 4 });
    try t.expectEqual(color.Pixel{ 100, 50, 25, 255 }, pixels[5]);
}

test "a tall block casts a shadow away from the light" {
    const t = std.testing;
    const w = 16;
    var depths: [w * w]f32 = @splat(10);
    depths[8 * w + 4] = 0;
    var pixels: [w * w]color.Pixel = @splat(.{ 255, 255, 255, 255 });
    const depth = color.Depth{ .data = &depths, .width = w, .height = w, .stride = w };
    // Light along -x: the shadow falls to +x of the block.
    const light = Light{ .azimuth = 180, .elevation = 45, .scale = 1, .ambient = 0.2, .reach = 16 };
    try apply(depth, .{ .data = &pixels, .width = w, .height = w, .stride = w }, light, .{ .x = 0, .y = 0, .width = w, .height = w });
    try t.expectEqual(@as(u8, 51), pixels[8 * w + 9][0]);
    try t.expect(pixels[8 * w + 2][0] > 51);
    try t.expect(pixels[2 * w + 9][0] > 51);
}

test "shading any rectangle matches shading the whole frame" {
    const t = std.testing;
    const w = 40;
    const h = 30;
    var depths: [w * h]f32 = undefined;
    for (&depths, 0..) |*d, i| {
        const x: f32 = @floatFromInt(i % w);
        const y: f32 = @floatFromInt(i / w);
        d.* = 5 + 2 * @sin(x / 3) * @cos(y / 4);
    }
    depths[7] = std.math.nan(f32);
    const depth = color.Depth{ .data = &depths, .width = w, .height = h, .stride = w };
    const palette = color.Palette.init(.inlet);
    const mapping = color.Mapping{ .near = 3, .far = 7 };
    var whole: [w * h]color.Pixel = undefined;
    var parts: [w * h]color.Pixel = undefined;
    const light = Light{ .scale = 4, .reach = 12 };
    const all = color.Rect{ .x = 0, .y = 0, .width = w, .height = h };
    const target = color.Target{ .data = &whole, .width = w, .height = h, .stride = w };
    try color.renderInto(depth, null, target, mapping, &palette);
    try apply(depth, target, light, all);
    const pieces = color.Target{ .data = &parts, .width = w, .height = h, .stride = w };
    var y: usize = 0;
    while (y < h) : (y += 7) {
        var x: usize = 0;
        while (x < w) : (x += 9) {
            const r = color.Rect{ .x = x, .y = y, .width = @min(9, w - x), .height = @min(7, h - y) };
            try color.renderInto(try depth.subview(r), null, try pieces.subview(r), mapping, &palette);
            try apply(depth, pieces, light, r);
        }
    }
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&whole), std.mem.sliceAsBytes(&parts));
}

test "factors match the reference at edges, over holes and in every direction" {
    const t = std.testing;
    const reference = @import("shade_reference.zig");
    const stride = 83;
    const data = try t.allocator.alloc(f32, stride * 70);
    defer t.allocator.free(data);
    var out: [80 * 70]f32 = undefined;
    var expected: [80 * 70]f32 = undefined;
    var rng = std.Random.DefaultPrng.init(0x5ade);
    const random = rng.random();
    for ([_][2]usize{ .{ 80, 70 }, .{ 67, 41 }, .{ 9, 33 }, .{ 8, 8 }, .{ 3, 70 }, .{ 1, 1 } }) |size| {
        for (0..12) |round| {
            for (data, 0..) |*d, i| {
                const x: f32 = @floatFromInt(i % stride);
                const y: f32 = @floatFromInt(i / stride);
                d.* = 3 + @sin(x / 9 + y / 14) + 0.1 * random.float(f32);
                if (random.uintLessThan(u32, 40) == 0) d.* -= 1.5;
                // Every third round has holes and values that overflow.
                if (round % 3 == 2 and random.uintLessThan(u32, 25) == 0) {
                    d.* = ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 3e38, -3e38 })[random.uintLessThan(usize, 5)];
                }
            }
            const light = Light{
                .azimuth = @as(f32, @floatFromInt(round)) * 45 + if (round >= 8) @as(f32, 17) else 0,
                .elevation = ([_]f32{ 35, 8, 70, 90 })[round % 4],
                .scale = ([_]f32{ 20, 1, -20, 0 })[(round / 3) % 4],
                .reach = ([_]u16{ 64, 7, 200 })[round % 3],
                .shadows = round != 10,
            };
            const depth = color.Depth{ .data = data, .width = size[0], .height = size[1], .stride = stride };
            const count = size[0] * size[1];
            const factors = Factors{ .data = &out, .width = size[0], .height = size[1], .stride = size[0] };
            try factorsInto(depth, factors, light, .{ .x = 0, .y = 0, .width = size[0], .height = size[1] });
            try reference.factors(depth, light, expected[0..count]);
            // NaN is a possible brightness of overflowing depths, whatever its bits.
            for (out[0..count], expected[0..count]) |actual, want| {
                if (std.math.isNan(want)) try t.expect(std.math.isNan(actual)) else try t.expectEqual(want, actual);
            }
        }
    }
}

test "stored factors shade like apply under any mapping" {
    const t = std.testing;
    const w = 40;
    const h = 24;
    var depths: [w * h]f32 = undefined;
    for (&depths, 0..) |*d, i| {
        const x: f32 = @floatFromInt(i % w);
        const y: f32 = @floatFromInt(i / w);
        d.* = 5 + 2 * @sin(x / 3) * @cos(y / 4);
    }
    depths[9] = std.math.inf(f32);
    const depth = color.Depth{ .data = &depths, .width = w, .height = h, .stride = w };
    const palette = color.Palette.init(.turbo);
    const light = Light{ .scale = 4, .reach = 12 };
    const all = color.Rect{ .x = 0, .y = 0, .width = w, .height = h };
    var store: [w * h]f32 = undefined;
    const factors = Factors{ .data = &store, .width = w, .height = h, .stride = w };
    try factorsInto(depth, factors, light, all);
    for ([_]color.Mapping{ .{ .near = 3, .far = 7 }, .{ .near = 4, .far = 6, .reverse = true } }) |mapping| {
        var want: [w * h]color.Pixel = undefined;
        var got: [w * h]color.Pixel = undefined;
        const a = color.Target{ .data = &want, .width = w, .height = h, .stride = w };
        const b = color.Target{ .data = &got, .width = w, .height = h, .stride = w };
        try color.renderInto(depth, null, a, mapping, &palette);
        try apply(depth, a, light, all);
        try color.renderInto(depth, null, b, mapping, &palette);
        try applyFactors(b, factors, all);
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&want), std.mem.sliceAsBytes(&got));
    }
}
