//! `zig build test` compiles this for a target without an operating system.
//! Fitting and rendering must not need an allocator there.
const c = @import("relief").color;

export fn colorize(depths: [*]const f32, pixels: [*]c.Pixel, palette: *const c.Palette, width: usize, height: usize) bool {
    const depth = c.Depth{ .data = depths[0 .. width * height], .width = width, .height = height, .stride = width };
    const target = c.Target{ .data = pixels[0 .. width * height], .width = width, .height = height, .stride = width };
    const fitted = c.fit(depth, null, .{ .percentile = .{ .low = 0.01, .high = 0.99 } }) catch return false;
    c.renderInto(depth, null, target, fitted.mapping, palette) catch return false;
    return true;
}
