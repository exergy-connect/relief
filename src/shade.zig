//! Directional shading and cast shadows over a colored depth plane.
//!
//! Each output pixel depends only on the depths around it: its four neighbors
//! for the surface normal, and the samples along the ray toward the light for
//! the cast shadow. Shading a rectangle therefore gives the same bytes as
//! shading the whole frame, which is what lets `video` redraw only the tiles
//! that changed.
const std = @import("std");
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

/// Shade `rect` of `target`, already colored from `depth`, in place. Reads
/// depths outside the rectangle as needed. Leaves pixels with nonfinite depth
/// or zero alpha as they are.
pub fn apply(depth: color.Depth, target: color.Target, light: Light, rect: color.Rect) !void {
    try light.validate();
    try depth.validate();
    try target.validate();
    if (target.width != depth.width or target.height != depth.height) return error.ShapeMismatch;
    _ = try target.subview(rect);
    if (rect.width == 0 or rect.height == 0) return;
    const p = Prepared.init(light);
    const ceiling = if (p.casts) highest(depth, light, p, rect) else 0;
    const w = depth.width;
    const h = depth.height;
    for (rect.y..rect.y + rect.height) |y| {
        const row = depth.row(y);
        const up = depth.row(if (y == 0) 0 else y - 1);
        const down = depth.row(@min(y + 1, h - 1));
        const out = target.row(y);
        for (rect.x..rect.x + rect.width) |x| {
            const d = row[x];
            if (!std.math.isFinite(d) or out[x][3] == 0) continue;
            const left = finiteOr(row[if (x == 0) 0 else x - 1], d);
            const right = finiteOr(row[@min(x + 1, w - 1)], d);
            const above = finiteOr(up[x], d);
            const below = finiteOr(down[x], d);
            // Height is -depth * scale; the normal is (-dh/dx, -dh/dy, 1).
            const half = 0.5 * light.scale;
            const nx = (right - left) * half;
            const ny = (below - above) * half;
            const len = @sqrt(nx * nx + ny * ny + 1);
            var lit = @max(0, (nx * p.light[0] + ny * p.light[1] + p.light[2]) / len);
            if (lit > 0 and p.casts and shadowed(depth, light, p, ceiling, x, y, -d * light.scale)) lit = 0;
            const f = light.ambient + (1 - light.ambient) * lit;
            inline for (0..3) |c| {
                out[x][c] = @intFromFloat(@round(@as(f32, @floatFromInt(out[x][c])) * f));
            }
        }
    }
}

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

/// The step `s` sample of the ray from (x, y), or null past the frame edge.
inline fn sampleAt(p: Prepared, x: usize, y: usize, s: usize, w: usize, h: usize) ?[2]usize {
    const t: f32 = @floatFromInt(s);
    const fx = @as(f32, @floatFromInt(x)) + @round(t * p.dx);
    const fy = @as(f32, @floatFromInt(y)) + @round(t * p.dy);
    if (fx < 0 or fy < 0 or fx >= @as(f32, @floatFromInt(w)) or fy >= @as(f32, @floatFromInt(h))) return null;
    return .{ @intFromFloat(fx), @intFromFloat(fy) };
}

fn shadowed(depth: color.Depth, light: Light, p: Prepared, ceiling: f32, x: usize, y: usize, h0: f32) bool {
    var s: usize = 1;
    while (s <= light.reach) : (s += 1) {
        const ray = h0 + @as(f32, @floatFromInt(s)) * p.rise;
        // Nothing the ray can still meet is higher: the answer is already known.
        if (ray >= ceiling) return false;
        const at = sampleAt(p, x, y, s, depth.width, depth.height) orelse return false;
        const d = depth.row(at[1])[at[0]];
        if (std.math.isFinite(d) and -d * light.scale > ray) return true;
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
    var least = std.math.inf(f32);
    for (y0..y1) |y| {
        for (depth.row(y)[x0..x1]) |d| {
            if (std.math.isFinite(d)) least = @min(least, d);
        }
    }
    return if (std.math.isFinite(least)) -least * light.scale else -std.math.inf(f32);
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
