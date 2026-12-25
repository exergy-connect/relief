const std = @import("std");
const c = @import("relief").color;

var width: usize = 0;
var height: usize = 0;
var depths: []f32 = &.{};
var flags: []u8 = &.{};
var pixels: []c.Pixel = &.{};
var palette: c.Palette = undefined;

export fn setup(w: u32, h: u32) i32 {
    const alloc = std.heap.page_allocator;
    if (depths.len != 0) alloc.free(depths);
    if (flags.len != 0) alloc.free(flags);
    if (pixels.len != 0) alloc.free(pixels);
    width = w;
    height = h;
    const count = std.math.mul(usize, width, height) catch return 1;
    if (count == 0) return 1;
    depths = alloc.alloc(f32, count) catch return 2;
    flags = alloc.alloc(u8, count) catch return 2;
    pixels = alloc.alloc(c.Pixel, count) catch return 2;

    var rng = std.Random.DefaultPrng.init(42);
    for (depths, flags, 0..) |*d, *flag, i| {
        const bits = rng.random().int(u32);
        d.* = 1 + @as(f32, @floatFromInt(bits >> 8)) * 0x1p-21;
        flag.* = @intFromBool(i % 5 != 0);
    }
    palette = c.Palette.init(.inlet);
    @memset(pixels, .{ 0, 0, 0, 0 });
    return 0;
}

export fn render() i32 {
    const depth = c.Depth{ .data = depths, .width = width, .height = height, .stride = width };
    const target = c.Target{ .data = pixels, .width = width, .height = height, .stride = width };
    c.renderInto(depth, null, target, .{ .near = 1, .far = 9 }, &palette) catch return 1;
    return 0;
}

// Benchmark-only candidate for the fixed [1, 9] linear mapping. The f32
// estimate is exact except near palette rounding boundaries; those lanes use
// the normal f64 sampler.
export fn render_reference() i32 {
    const mapping = c.Mapping{ .near = 1, .far = 9 };
    for (depths, pixels) |depth, *pixel| pixel.* = palette.sample(mapping, depth);
    return 0;
}

export fn render_masked(reverse: u32) i32 {
    const depth = c.Depth{ .data = depths, .width = width, .height = height, .stride = width };
    const mask = c.Mask{ .data = flags, .width = width, .height = height, .stride = width };
    const target = c.Target{ .data = pixels, .width = width, .height = height, .stride = width };
    c.renderInto(depth, mask, target, .{ .near = 1, .far = 9, .reverse = reverse != 0 }, &palette) catch return 1;
    return 0;
}

export fn render_masked_reference(reverse: u32) i32 {
    const mapping = c.Mapping{ .near = 1, .far = 9, .reverse = reverse != 0 };
    for (depths, flags, pixels) |depth, flag, *pixel| {
        pixel.* = if (flag == 0) mapping.invalid else palette.sample(mapping, depth);
    }
    return 0;
}

export fn depth_ptr() u32 {
    return @intCast(@intFromPtr(depths.ptr));
}

export fn flags_ptr() u32 {
    return @intCast(@intFromPtr(flags.ptr));
}

export fn pixels_ptr() u32 {
    return @intCast(@intFromPtr(pixels.ptr));
}
