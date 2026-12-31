const std = @import("std");
const c = @import("relief").color;

var width: usize = 0;
var height: usize = 0;
var depths: []f32 = &.{};
var pixels: []c.Pixel = &.{};
var palette: c.Palette = undefined;

export fn setup(w: u32, h: u32) i32 {
    const alloc = std.heap.page_allocator;
    if (depths.len != 0) alloc.free(depths);
    if (pixels.len != 0) alloc.free(pixels);
    width = w;
    height = h;
    const count = std.math.mul(usize, width, height) catch return 1;
    if (count == 0) return 1;
    depths = alloc.alloc(f32, count) catch return 2;
    pixels = alloc.alloc(c.Pixel, count) catch return 2;

    var rng = std.Random.DefaultPrng.init(42);
    for (depths) |*d| {
        const bits = rng.random().int(u32);
        d.* = 1 + @as(f32, @floatFromInt(bits >> 8)) * 0x1p-21;
    }
    palette = c.Palette.init(.inlet);
    @memset(pixels, .{ 0, 0, 0, 0 });
    return 0;
}

export fn render_cpu() i32 {
    const depth = c.Depth{ .data = depths, .width = width, .height = height, .stride = width };
    const target = c.Target{ .data = pixels, .width = width, .height = height, .stride = width };
    const mapping = c.Mapping{ .near = 1, .far = 9 };
    c.renderInto(depth, null, target, mapping, &palette) catch return 1;
    return 0;
}

export fn depth_ptr() u32 {
    return @intCast(@intFromPtr(depths.ptr));
}

export fn pixels_ptr() u32 {
    return @intCast(@intFromPtr(pixels.ptr));
}

export fn palette_ptr() u32 {
    return @intCast(@intFromPtr(&palette.table));
}

