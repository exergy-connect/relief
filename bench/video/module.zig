//! What the relief-video benchmark runs. Call `setup` for a clip, then `start`
//! for a mode, then for each frame `prepare` (not timed) and `process` (timed).
//! `mismatches` compares the last frame with a full render. Failures are nonzero.
const std = @import("std");
const relief = @import("relief");
const c = relief.color;
const shade = relief.shade;
const video = relief.video;

const Clip = enum(u32) { still, object, ripple, pan, cut, noise };
const Mode = enum(u32) { key_frames, full };

pub const frame_count = 30;
const pan_step = 2;
const cut_at = 20;
const light = shade.Light{ .scale = 40, .reach = 64 };

const alloc = std.heap.page_allocator;
var width: usize = 0;
var height: usize = 0;
var clip: Clip = .still;
var depths: []f32 = &.{};
var base: []f32 = &.{};
var other: []f32 = &.{};
var pixels: []c.Pixel = &.{};
var check: []c.Pixel = &.{};
var palette: c.Palette = undefined;
var sequence: ?video.Video = null;
var scratch: []c.Pixel = &.{};
var steps: [shade.max_reach + 1][4]f32 = undefined;
var toward: [3]f32 = undefined;
var last: video.Frame = .{ .key = false, .reason = .none, .drawn = 0, .tiles = 0 };

fn replace(comptime T: type, old: []T, len: usize) ![]T {
    alloc.free(old);
    return alloc.alloc(T, len);
}

fn surface(x: f32, y: f32, alt: bool) f32 {
    if (alt) return 6 + 1.8 * @sin(x / 140 - y / 260) + 0.25 * @sin(x / 13 - y / 17) * @cos(y / 11);
    return 5 + 2.4 * @sin(x / 310 + y / 530) + 1.2 * @sin(y / 170 - x / 890) + 0.2 * @sin(x / 9 + y / 23);
}

export fn setup(w: u32, h: u32, clip_index: u32) i32 {
    clip = std.enums.fromInt(Clip, clip_index) orelse return 1;
    const count = std.math.mul(usize, w, h) catch return 1;
    if (count == 0) return 1;
    width = w;
    height = h;
    const wide = (w + pan_step * frame_count) * h;
    depths = replace(f32, depths, count) catch return 2;
    base = replace(f32, base, wide) catch return 2;
    other = replace(f32, other, count) catch return 2;
    pixels = replace(c.Pixel, pixels, count) catch return 2;
    check = replace(c.Pixel, check, count) catch return 2;
    scratch = replace(c.Pixel, scratch, count) catch return 2;
    const bw = w + pan_step * frame_count;
    for (base, 0..) |*d, i| d.* = surface(@floatFromInt(i % bw), @floatFromInt(i / bw), false);
    for (other, 0..) |*d, i| d.* = surface(@floatFromInt(i % w), @floatFromInt(i / w), true);
    palette = .init(.inlet);
    return 0;
}

/// Begin the clip again in a mode: key frames, or every frame in full.
export fn start(mode_index: u32) i32 {
    const mode = std.enums.fromInt(Mode, mode_index) orelse return 1;
    if (sequence) |*s| s.deinit();
    sequence = null;
    sequence = video.Video.init(alloc, width, height, &palette, light, .{
        .key_interval = if (mode == .full) 1 else 15,
        .cache_shading = mode != .full,
    }) catch return 2;
    @memset(pixels, .{ 0, 0, 0, 0 });
    return 0;
}

/// Write frame `f` of the clip into the depth buffer.
export fn prepare(f: u32) i32 {
    const bw = width + pan_step * frame_count;
    const ff: f32 = @floatFromInt(f);
    switch (clip) {
        .pan => for (0..height) |y| @memcpy(depths[y * width ..][0..width], base[y * bw + pan_step * f ..][0..width]),
        .noise => {
            var rng = std.Random.DefaultPrng.init(f);
            for (depths) |*d| d.* = 1 + 8 * @as(f32, @floatFromInt(rng.random().int(u32) >> 8)) * 0x1p-24;
        },
        .cut => if (f < cut_at) copyBase() else @memcpy(depths, other),
        else => copyBase(),
    }
    switch (clip) {
        .object, .cut => {
            // A sphere of radius 60 crossing the frame.
            const cx = 200 + 12 * ff;
            const cy = @as(f32, @floatFromInt(height)) / 2 + 80 * @sin(ff / 5);
            const r: f32 = 60;
            const y0: usize = @intFromFloat(@max(0, cy - r));
            const y1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(height)), cy + r + 1));
            const x0: usize = @intFromFloat(@max(0, cx - r));
            const x1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(width)), cx + r + 1));
            for (y0..y1) |y| for (x0..x1) |x| {
                const dx = @as(f32, @floatFromInt(x)) - cx;
                const dy = @as(f32, @floatFromInt(y)) - cy;
                const q = (dx * dx + dy * dy) / (r * r);
                if (q < 1) depths[y * width + x] -= 3 * @sqrt(1 - q);
            };
        },
        .ripple => {
            // Waves over the middle quarter of the picture.
            for (height / 4..3 * height / 4) |y| for (width / 4..3 * width / 4) |x| {
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                depths[y * width + x] += 0.3 * @sin(fx / 12 + ff / 2) * @cos(fy / 15 - ff / 3);
            };
        },
        else => {},
    }
    return 0;
}

fn copyBase() void {
    const bw = width + pan_step * frame_count;
    for (0..height) |y| @memcpy(depths[y * width ..][0..width], base[y * bw ..][0..width]);
}

fn view() c.Depth {
    return .{ .data = depths, .width = width, .height = height, .stride = width };
}

export fn process() i32 {
    const s = if (sequence) |*v| v else return 1;
    last = s.frame(view(), .{ .data = pixels, .width = width, .height = height, .stride = width }) catch return 2;
    return 0;
}

/// Pixels of the last frame that differ from a full render and full shading
/// with the same mapping.
export fn mismatches() u32 {
    const s = if (sequence) |*v| v else return std.math.maxInt(u32);
    const target = c.Target{ .data = check, .width = width, .height = height, .stride = width };
    c.renderInto(view(), null, target, s.mapping, &palette) catch return std.math.maxInt(u32);
    shade.apply(view(), target, light, .{ .x = 0, .y = 0, .width = width, .height = height }) catch return std.math.maxInt(u32);
    var wrong: u32 = 0;
    for (pixels, check) |a, b| wrong += @intFromBool(@as(u32, @bitCast(a)) != @as(u32, @bitCast(b)));
    return wrong;
}

export fn lastKey() u32 {
    return @intFromBool(last.key);
}

export fn lastDrawn() u32 {
    return @intCast(last.drawn);
}

export fn tileCount() u32 {
    return @intCast(last.tiles);
}

export fn frames() u32 {
    return frame_count;
}

export fn pixelsAt() u32 {
    return @intCast(@intFromPtr(pixels.ptr));
}

// For the WebGPU comparison: color the current depths with the current
// mapping into `check`, then time shading a copy of it on the CPU.

export fn colorOnly() i32 {
    const s = if (sequence) |*v| v else return 1;
    c.renderInto(view(), null, .{ .data = check, .width = width, .height = height, .stride = width }, s.mapping, &palette) catch return 2;
    return 0;
}

export fn shadeOnly() i32 {
    @memcpy(scratch, check);
    shade.apply(view(), .{ .data = scratch, .width = width, .height = height, .stride = width }, light, .{ .x = 0, .y = 0, .width = width, .height = height }) catch return 1;
    return 0;
}

/// Fill the ray table and the light vector. Returns 0 on success.
export fn gpuTable() i32 {
    toward = shade.table(light, &steps) catch return 1;
    return 0;
}

export fn depthAt() u32 {
    return @intCast(@intFromPtr(depths.ptr));
}

export fn checkAt() u32 {
    return @intCast(@intFromPtr(check.ptr));
}

export fn stepsAt() u32 {
    return @intCast(@intFromPtr(&steps));
}

export fn towardAt() u32 {
    return @intCast(@intFromPtr(&toward));
}

export fn lightScale() f32 {
    return light.scale;
}

export fn lightAmbient() f32 {
    return light.ambient;
}

export fn lightReach() u32 {
    return light.reach;
}

export fn lightCasts() u32 {
    return @intFromBool(light.shadows and light.reach > 0 and light.elevation < 90);
}

// For WebGPU coloring: the palette and, for the current mapping, the smallest
// f32 depth past each palette step. Linear, unreversed mappings only.

var thresholds: [4095]f32 = undefined;
var palette_words: [4096]u32 = undefined;

fn paletteIndex(m: c.Mapping, d: f32) usize {
    return @intFromFloat(m.position(d) * 4095 + 0.5);
}

/// f32 bits in numeric order, and back.
fn ordered(x: f32) u32 {
    const b: u32 = @bitCast(x);
    return if (b >> 31 != 0) ~b else b | 0x80000000;
}

fn unordered(k: u32) f32 {
    return @bitCast(if (k >> 31 != 0) k & 0x7fffffff else ~k);
}

export fn gpuColorTable() i32 {
    const s = if (sequence) |*v| v else return 1;
    const m = s.mapping;
    if (m.transfer != .linear or m.constant or m.reverse) return 2;
    const near: f32 = @floatCast(m.near);
    const far: f32 = @floatCast(m.far);
    if (paletteIndex(m, near) != 0 or paletteIndex(m, far) != 4095) return 3;
    for (&thresholds, 0..) |*t, i| {
        var low = ordered(near);
        var high = ordered(far);
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (paletteIndex(m, unordered(middle)) > i) high = middle else low = middle;
        }
        t.* = unordered(high);
    }
    for (&palette_words, 0..) |*word, i| {
        const rgb = palette.table[i];
        word.* = @as(u32, rgb[0]) | @as(u32, rgb[1]) << 8 | @as(u32, rgb[2]) << 16 | 0xff000000;
    }
    return 0;
}

export fn thresholdsAt() u32 {
    return @intCast(@intFromPtr(&thresholds));
}

export fn paletteAt() u32 {
    return @intCast(@intFromPtr(&palette_words));
}

export fn invalidColor() u32 {
    const s = if (sequence) |*v| v else return 0;
    return @bitCast(s.mapping.invalid);
}
