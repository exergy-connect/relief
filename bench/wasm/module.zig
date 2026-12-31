//! What the WASM benchmark runs. Call `setup`, then `configure` for each case,
//! then `render` or `fitRange` as often as needed. Failures are nonzero.
const std = @import("std");
const c = @import("relief").color;

const Scene = enum(u32) { noise, surface, distant };
const Curve = enum(u32) { linear, square, gamma, inverse, log, custom, equalized };

const percentiles: c.Range = .{ .percentile = .{ .low = 0.01, .high = 0.99 } };
const points = [_]c.Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.2, .y = 0.45 }, .{ .x = 0.7, .y = 0.8 }, .{ .x = 1, .y = 1 } };

var depth: c.Depth = .{ .data = &.{}, .width = 0, .height = 0, .stride = 0 };
var depths: []f32 = &.{};
var flags: []u8 = &.{};
var pixels: []c.Pixel = &.{};
var palette: c.Palette = undefined;
var mapping: c.Mapping = undefined;
var transfer: c.Transfer = undefined;
var cdf: c.Cdf = undefined;
var use_mask = false;

export fn setup(width: u32, height: u32, scene_index: u32) i32 {
    const scene = std.enums.fromInt(Scene, scene_index) orelse return 1;
    const count = std.math.mul(usize, width, height) catch return 1;
    if (count == 0) return 1;
    if (count != depths.len) {
        const alloc = std.heap.page_allocator;
        alloc.free(depths);
        alloc.free(flags);
        alloc.free(pixels);
        depths = &.{};
        flags = &.{};
        pixels = &.{};
        depths = alloc.alloc(f32, count) catch return 2;
        flags = alloc.alloc(u8, count) catch return 2;
        pixels = alloc.alloc(c.Pixel, count) catch return 2;
    }
    depth = .{ .data = depths, .width = width, .height = height, .stride = width };
    var rng = std.Random.DefaultPrng.init(42);
    for (depths, flags, 0..) |*d, *flag, i| {
        const noise = @as(f32, @floatFromInt(rng.random().int(u32) >> 8)) * 0x1p-24;
        d.* = switch (scene) {
            .noise => 1 + 8 * noise,
            // Broad shapes with a little texture, within [1, 9].
            .surface, .distant => blk: {
                const x: f32 = @floatFromInt(i % width);
                const y: f32 = @floatFromInt(i / width);
                const height_here = 5 + 2.4 * @sin(x / 310 + y / 530) + 1.2 * @sin(y / 170 - x / 890) + 0.2 * @sin(x / 9 + y / 23) + 0.2 * noise;
                break :blk if (scene == .distant) 1000 + height_here else height_here;
            },
        };
        flag.* = @intFromBool(i % 5 != 0);
    }
    palette = .init(.inlet);
    @memset(pixels, .{ 0, 0, 0, 0 });
    return 0;
}

/// Choose the mapping: its transfer, and [1, 9] or the 1st and 99th percentiles.
export fn configure(curve_index: u32, fitted: u32, reverse: u32, masked: u32) i32 {
    const curve = std.enums.fromInt(Curve, curve_index) orelse return 1;
    use_mask = masked != 0;
    const range: c.Range = if (fitted != 0) percentiles else .{ .fixed = .{ .near = 1, .far = 9 } };
    transfer = switch (curve) {
        .linear, .equalized => .linear,
        .square => .{ .gamma = 2 },
        .gamma => .{ .gamma = 2.2 },
        .inverse => .inverse_depth,
        .log => .log_depth,
        .custom => .{ .custom = &points },
    };
    const fit = (if (curve == .equalized) c.equalize(depth, mask(), range, &cdf) else c.fitWithTransfer(depth, mask(), range, transfer)) catch return 2;
    mapping = fit.mapping;
    mapping.reverse = reverse != 0;
    return 0;
}

fn mask() ?c.Mask {
    return if (use_mask) .{ .data = flags, .width = depth.width, .height = depth.height, .stride = depth.width } else null;
}

export fn render() i32 {
    c.renderInto(depth, mask(), .{ .data = pixels, .width = depth.width, .height = depth.height, .stride = depth.width }, mapping, &palette) catch return 1;
    return 0;
}

var wide: [65536]usize = undefined;

/// Find the percentiles again, as an editor does when the depths change.
export fn fitRange() i32 {
    // Baselines may be older than `fitWide`.
    const fit = (if (@hasDecl(c, "fitWide"))
        c.fitWide(depth, mask(), percentiles, transfer, &wide)
    else
        c.fitWithTransfer(depth, mask(), percentiles, transfer)) catch return 1;
    std.mem.doNotOptimizeAway(fit);
    return 0;
}

/// Pixels of the last `render` that differ from the scalar sampler.
export fn mismatches() u32 {
    return compare(depths, if (use_mask) flags else null, pixels);
}

fn compare(from: []const f32, chosen: ?[]const u8, got: []const c.Pixel) u32 {
    var wrong: u32 = 0;
    for (from, got, 0..) |d, pixel, i| {
        const want = if (chosen != null and chosen.?[i] == 0) mapping.invalid else palette.sample(mapping, d);
        wrong += @intFromBool(@as(u32, @bitCast(want)) != @as(u32, @bitCast(pixel)));
    }
    return wrong;
}

const steps = 4095;
const special = [_]f32{ -std.math.inf(f32), -1, 0, 1, 9, 10, 1e30, std.math.inf(f32), std.math.nan(f32) };
const checked = steps * 3 + special.len + 4;
var probes: [checked]f32 = undefined;
var probe_flags: [checked]u8 = undefined;
var probe_pixels: [checked]c.Pixel = undefined;

/// Render the depths where the palette index changes under this mapping, their
/// neighbors in f32, the range's ends and exceptional values. The number of
/// pixels that differ from the scalar sampler, with and without a mask.
export fn checkThresholds() u32 {
    const near: f32 = @floatCast(mapping.near);
    const far: f32 = @floatCast(mapping.far);
    for (0..steps) |i| {
        // The first depth past step i. Depths in the range here are positive,
        // so their bits are in order.
        var low: u32 = @bitCast(near);
        var high: u32 = @bitCast(far);
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (index(@bitCast(middle)) > i) high = middle else low = middle;
        }
        const at: f32 = @bitCast(high);
        probes[3 * i ..][0..3].* = .{ @bitCast(low), at, std.math.nextAfter(f32, at, std.math.inf(f32)) };
    }
    probes[3 * steps ..][0..special.len].* = special;
    probes[checked - 4 ..].* = .{ near, std.math.nextAfter(f32, near, 0), far, std.math.nextAfter(f32, far, std.math.inf(f32)) };
    for (&probe_flags, 0..) |*flag, i| flag.* = @intFromBool(i % 5 != 0);

    var wrong: u32 = 0;
    for ([_]?[]const u8{ null, &probe_flags }) |chosen| {
        c.renderInto(
            .{ .data = &probes, .width = checked, .height = 1, .stride = checked },
            if (chosen) |flag| .{ .data = flag, .width = checked, .height = 1, .stride = checked } else null,
            .{ .data = &probe_pixels, .width = checked, .height = 1, .stride = checked },
            mapping,
            &palette,
        ) catch return checked;
        wrong += compare(&probes, chosen, &probe_pixels);
    }
    return wrong;
}

export fn thresholdCount() u32 {
    return checked;
}

/// The palette index, counted from the near end.
fn index(d: f32) usize {
    const i: usize = @intFromFloat(mapping.position(d) * steps + 0.5);
    return if (mapping.reverse) steps - i else i;
}

export fn pixelsAt() u32 {
    return @intCast(@intFromPtr(pixels.ptr));
}
