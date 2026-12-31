//! Borrowed, row-major planes. Strides count elements, not bytes.
const std = @import("std");
const builtin = @import("builtin");

/// Straight-alpha sRGB in memory order R, G, B, A.
pub const Pixel = [4]u8;
pub const Depth = View([]const f32);
pub const ByteDepth = View([]const u8);
pub const Mask = View([]const u8);
pub const Target = View([]Pixel);

const plane = @import("plane.zig");
const View = plane.View;
pub const Rect = plane.Rect;

test "views check both overflow paths and require no trailing padding" {
    const t = std.testing;
    var v = Depth{ .data = &.{ 0, 1, 99, 2, 3 }, .width = 2, .height = 2, .stride = 3 };
    const r = Rect{ .x = 1, .y = 0, .width = 1, .height = 2 };
    const col = try v.subview(r);
    try t.expectEqual(3, col.row(1)[0]);
    try t.expectError(error.OutOfBounds, v.subview(.{ .x = 1, .y = 0, .width = std.math.maxInt(usize), .height = 1 }));
    v.stride = 1;
    try t.expectError(error.InvalidStride, v.validate());
    v.stride = 4;
    try t.expectError(error.ShortBuffer, v.validate());
    v.stride = std.math.maxInt(usize);
    try t.expectError(error.Overflow, v.validate());
    v.height = 3;
    try t.expectError(error.Overflow, v.validate());
}

const curves = @import("color/transfer.zig");
pub const Transfer = curves.Transfer;
pub const Point = curves.Point;
pub const Cdf = curves.Cdf;
pub const fitWithTransfer = @import("color/range.zig").fitWithTransfer;
pub const equalize = @import("color/range.zig").equalize;
pub const fit = @import("color/range.zig").fit;
pub const fitParallel = @import("color/range.zig").fitParallel;
pub const fitParallelWithTransfer = @import("color/range.zig").fitParallelWithTransfer;
pub const fitWide = @import("color/range.zig").fitWide;
pub const Fit = @import("color/range.zig").Fit;
pub const Fitting = @import("color/range.zig").Fitting;
pub const Range = @import("color/range.zig").Range;

test {
    _ = @import("color/range.zig");
}

/// Fixed bounds in source units. Increasing depth points away from the camera.
pub const Mapping = struct {
    near: f64,
    far: f64,
    constant: bool = false,
    transfer: Transfer = .linear,
    reverse: bool = false,
    invalid: Pixel = .{ 0, 0, 0, 0 },

    pub fn validate(self: Mapping) !void {
        if (!std.math.isFinite(self.near) or !std.math.isFinite(self.far) or
            (if (self.constant) self.near != self.far else self.near >= self.far) or !std.math.isFinite(self.far - self.near))
            return error.InvalidRange;
        try self.transfer.validate(self.near, self.far);
    }

    pub fn accepts(self: Mapping, depth: f64) bool {
        return std.math.isFinite(depth) and (!self.transfer.positive() or depth > 0);
    }

    /// Requires validated bounds and a sample accepted by the mapping.
    pub fn position(self: Mapping, depth: f64) f64 {
        const t: f64 = if (self.constant)
            (if (depth == self.near) 0.5 else if (depth < self.near) 0 else 1)
        else
            self.transfer.apply(self.near, self.far, depth);
        return if (self.reverse) 1 - t else t;
    }
};

const palettes = @import("color/palette.zig");
pub const Palette = palettes.Palette;
pub const Preset = palettes.Preset;
pub const Stop = palettes.Stop;
pub const Space = palettes.Space;

fn validateViews(depth: anytype, mask: ?Mask, target: Target) !void {
    try depth.validate();
    try target.validate();
    if (target.width != depth.width or target.height != depth.height) return error.ShapeMismatch;
    if (mask) |m| {
        try m.validate();
        if (m.width != depth.width or m.height != depth.height) return error.ShapeMismatch;
    }
}

/// The near endpoint of a normalized 8-bit depth map, independent of palette reversal.
pub const ByteEncoding = enum { black_near, white_near };

/// Snapshot of a mapping, palette and encoding. No borrowed data survives init.
pub const ByteTable = struct {
    pixels: [256]Pixel,
    invalid: Pixel,

    pub fn init(encoding: ByteEncoding, mapping: Mapping, palette: *const Palette) !ByteTable {
        try mapping.validate();
        var table: ByteTable = .{ .pixels = undefined, .invalid = mapping.invalid };
        for (&table.pixels, 0..) |*pixel, i| {
            // Subtract before f32 conversion. 1 - (i / 255) can round differently.
            const distance = if (encoding == .white_near) 255 - i else i;
            const depth = @as(f32, @floatFromInt(distance)) / 255;
            pixel.* = palette.sample(mapping, depth);
        }
        return table;
    }

    /// As with renderInto, the target must not overlap any input.
    pub fn renderInto(self: *const ByteTable, depth: ByteDepth, mask: ?Mask, target: Target) !void {
        try validateViews(depth, mask, target);
        if (depth.width == 0) return;
        for (0..depth.height) |y| {
            const src = depth.row(y);
            const dst = target.row(y);
            if (mask) |m| {
                for (src, m.row(y), dst) |code, flag, *pixel| {
                    pixel.* = if (flag == 0) self.invalid else self.pixels[code];
                }
            } else {
                for (src, dst) |code, *pixel| pixel.* = self.pixels[code];
            }
        }
    }
};

/// Compile once per render. Use ByteTable directly for repeated frames or tiles.
pub fn renderBytesInto(depth: ByteDepth, mask: ?Mask, target: Target, encoding: ByteEncoding, mapping: Mapping, palette: *const Palette) !void {
    const table = try ByteTable.init(encoding, mapping, palette);
    try table.renderInto(depth, mask, target);
}

test {
    _ = @import("color/byte_test.zig");
}

/// Validate all inputs before writing. Target storage must not overlap inputs.
pub fn renderInto(depth: Depth, mask: ?Mask, target: Target, mapping: Mapping, palette: *const Palette) !void {
    const job = Render{ .depth = depth, .mask = mask, .target = target, .mapping = mapping, .palette = palette };
    try job.validate();
    job.rows(0, depth.height);
}

/// Optional row partitioning on the host's Io runtime. All jobs finish before return.
/// max_tasks includes the caller. Cancellation can leave a partially updated target.
pub fn renderParallel(io: std.Io, max_tasks: usize, depth: Depth, mask: ?Mask, target: Target, mapping: Mapping, palette: *const Palette) !void {
    const job = Render{ .depth = depth, .mask = mask, .target = target, .mapping = mapping, .palette = palette };
    try job.validate();
    // Validated pitches imply width * height fits usize. Avoid scheduling brush strokes.
    const tasks = @min(max_tasks, depth.height, depth.width * depth.height / 65536);
    if (tasks < 2) return job.rows(0, depth.height);
    const chunk = 1 + (depth.height - 1) / tasks;
    var group: std.Io.Group = .init;
    var first: usize = 0;
    while (depth.height - first > chunk) : (first += chunk) {
        group.async(io, Render.worker, .{ &job, first, first + chunk });
    }
    job.rows(first, depth.height);
    try group.await(io);
}

const Render = struct {
    depth: Depth,
    mask: ?Mask,
    target: Target,
    mapping: Mapping,
    palette: *const Palette,

    fn validate(self: Render) !void {
        try self.mapping.validate();
        try validateViews(self.depth, self.mask, self.target);
    }

    fn worker(self: *const Render, first: usize, end: usize) std.Io.Cancelable!void {
        self.rows(first, end);
    }

    fn rows(self: *const Render, first: usize, end: usize) void {
        if (self.depth.width == 0) return;
        const mode: Mode = if (self.mapping.constant) .scalar else switch (self.mapping.transfer) {
            .linear => .linear,
            .gamma => |g| if (g == 2) .square else if (g == 1) .linear else if (g >= 0.25 and g <= 32) .gamma_f32 else .gamma,
            .inverse_depth => .inverse,
            .log_depth => .log,
            .equalized => |cdf| if (cdf.first == cdf.counts[Cdf.size - 1]) .linear else .cdf,
            .custom => .curve,
        };
        const m = self.mapping;
        const log_span = if (mode == .log) curves.logRatio(m.far, m.near) else 0;
        switch (mode) {
            inline else => |kind| for (first..end) |y| {
                const src = self.depth.row(y);
                const dst = self.target.row(y);
                const mask = if (self.mask) |flags| flags.row(y) else null;
                const start = switch (kind) {
                    .scalar => 0,
                    // Out of line: inlined, these larger kernels slow the square loop on x86-64.
                    .gamma, .gamma_f32, .log, .curve => @call(.never_inline, vectorRow, .{ self, kind, src, dst, mask, log_span }),
                    .linear => if (builtin.cpu.arch == .wasm32)
                        self.linearWasmRow(src, dst, mask) orelse self.vectorRow(kind, src, dst, mask, log_span)
                    else
                        self.vectorRow(kind, src, dst, mask, log_span),
                    else => self.vectorRow(kind, src, dst, mask, log_span),
                };
                for (start..src.len) |x| {
                    const d = src[x];
                    if (mask != null and mask.?[x] == 0) {
                        dst[x] = m.invalid;
                    } else if (kind == .log and d > m.near and d < m.far) {
                        const t = curves.logRatio(d, m.near) / log_span;
                        dst[x] = self.palette.at(if (m.reverse) 1 - t else t);
                    } else {
                        dst[x] = self.palette.sample(m, d);
                    }
                }
            },
        }
    }

    const Mode = enum { scalar, linear, square, gamma, gamma_f32, inverse, log, curve, cdf };

    // WebAssembly SIMD has four f32 lanes but only two f64 lanes. Estimate
    // linear palette indices in f32, and send values near a half-integer
    // rounding boundary through the exact f64 sampler.
    //
    // With e = 2^-24, rounding `near` moves an index by at most
    // 4095 e |near| / span, and rounding the span, the subtraction, the
    // division, the reversal and the product by about 4095 e each. With |near|
    // at most 8 spans that is 13 * 4095 e = 0.0032, less than half the margin.
    // Bounds that are exact in f32 may be anywhere. Null for other mappings:
    // they keep the general path.
    fn linearWasmRow(self: *const Render, src: []const f32, dst: []Pixel, mask: ?[]const u8) ?usize {
        const n = std.simd.suggestVectorLength(f32) orelse return null;
        const m = self.mapping;
        const near: f32 = @floatCast(m.near);
        const far: f32 = @floatCast(m.far);
        const span: f32 = @floatCast(m.far - m.near);
        if (!std.math.isFinite(span) or span < std.math.floatMin(f32) or !((near == m.near and far == m.far) or @abs(near) <= 8 * span)) return null;

        const F = @Vector(n, f32);
        const I = @Vector(n, i32);
        const near_v: F = @splat(near);
        const span_v: F = @splat(span);
        const one: F = @splat(1);
        const scale: F = @splat(4095);
        const half: F = @splat(0.5);
        const safe_margin: f32 = 0.0078125; // 16 * f32 epsilon * 4095
        const end = src.len - src.len % n;
        var i: usize = 0;
        while (i < end) : (i += n) {
            const z: F = src[i..][0..n].*;
            var valid = @abs(z) < @as(F, @splat(std.math.inf(f32)));
            if (mask) |flags| {
                const bytes: @Vector(n, u8) = flags[i..][0..n].*;
                valid = valid & (bytes != @as(@Vector(n, u8), @splat(0)));
            }
            const far_v: F = @splat(far);
            const above = @select(f32, z > near_v, z, near_v);
            const d = @select(f32, above < far_v, above, far_v);
            const u = (d - near_v) / span_v;
            const v = (if (m.reverse) one - u else u) * scale;
            const indices: I = @intFromFloat(v + half);
            const sure = valid & (@abs(v - @floor(v) - half) > @as(F, @splat(safe_margin)));
            if (@reduce(.And, sure)) {
                inline for (0..n) |lane| {
                    const rgb = self.palette.table[@intCast(indices[lane])];
                    dst[i + lane] = .{ rgb[0], rgb[1], rgb[2], 255 };
                }
            } else inline for (0..n) |lane| {
                dst[i + lane] = if (sure[lane]) blk: {
                    const rgb = self.palette.table[@intCast(indices[lane])];
                    break :blk .{ rgb[0], rgb[1], rgb[2], 255 };
                } else if (valid[lane]) self.palette.sample(m, @floatCast(z[lane])) else m.invalid;
            }
        }
        return end;
    }

    // Preserve the reference f64 division and rounding at lookup boundaries.
    // Replace invalid lanes before conversion to integer, then restore their RGBA.
    fn vectorRow(self: *const Render, comptime mode: Mode, src: []const f32, dst: []Pixel, mask: ?[]const u8, log_span: f64) usize {
        const n = std.simd.suggestVectorLength(if (mode == .gamma_f32) f32 else f64) orelse return 0;
        const V = @Vector(n, f64);
        const F = @Vector(n, f32);
        const m = self.mapping;
        const a: V = @splat(m.near);
        const b: V = @splat(m.far);
        const one: V = @splat(1);
        const finite_log_delta = mode != .log or std.math.isFinite((m.far - m.near) / m.near);
        const end = src.len - src.len % n;
        var i: usize = 0;
        while (i < end) : (i += n) {
            const z: F = src[i..][0..n].*;
            var valid = @abs(z) < @as(F, @splat(std.math.inf(f32)));
            if (mode == .inverse or mode == .log) valid = valid & (z > @as(F, @splat(0)));
            if (mask) |flags| {
                const bytes: @Vector(n, u8) = flags[i..][0..n].*;
                valid = valid & (bytes != @as(@Vector(n, u8), @splat(0)));
            }
            const wide: V = @floatCast(@select(f32, valid, z, @as(F, @splat(0))));
            // Not @min and @max, which are slow on WebAssembly (see range.zig).
            const above = @select(f64, wide > a, wide, a);
            const d = @select(f64, above < b, above, b);
            const u = (d - a) / (b - a);
            const t = switch (mode) {
                .linear => u,
                .square => u * u,
                .gamma => @exp(@log(u) * @as(V, @splat(m.transfer.gamma))),
                // Let r = 2^-24, P = gamma * log(u) and t = exp(P). Rounding u
                // moves P by gamma r. The logarithm (within one ulp), gamma and
                // the product move it by 4 r |P|, and the exponential moves t
                // by 2 r t. As t |P| <= 1/e and t <= 1, an index moves by at most
                // 4095 r (gamma + 3.5), or 0.0087 at gamma 32. The tolerance
                // below is 0.01. A u below the normal f32 range rounds worse,
                // but from gamma 0.25 its index is 0 either way.
                .gamma_f32 => blk: {
                    const uf: F = @floatCast(u);
                    const gamma: F = @splat(@floatCast(m.transfer.gamma));
                    break :blk @as(V, @floatCast(@exp(@log(uf) * gamma)));
                },
                .log => blk: {
                    const delta = (d - a) / a;
                    const one_plus = one + delta;
                    const numerator = if (finite_log_delta)
                        @log(one_plus) - ((one_plus - one) - delta) / one_plus
                    else
                        @log(d) - @log(a);
                    break :blk numerator / @as(V, @splat(log_span));
                },
                .inverse => blk: {
                    const q = ((d - a) / d) / ((b - a) / b);
                    break :blk @select(f64, q < one, q, one);
                },
                .curve => blk: {
                    // Every lane halves the same number of segments, so the search needs no branches.
                    const points = m.transfer.custom;
                    var left: @Vector(n, usize) = @splat(0);
                    var segments = points.len - 1;
                    while (segments > 1) {
                        const half = segments / 2;
                        var x: V = undefined;
                        inline for (0..n) |lane| x[lane] = points[left[lane] + half].x;
                        left = @select(usize, x <= u, left + @as(@Vector(n, usize), @splat(half)), left);
                        segments -= half;
                    }
                    var x0: V = undefined;
                    var y0: V = undefined;
                    var x1: V = undefined;
                    var y1: V = undefined;
                    inline for (0..n) |lane| {
                        const p = points[left[lane]];
                        const q = points[left[lane] + 1];
                        x0[lane] = p.x;
                        y0[lane] = p.y;
                        x1[lane] = q.x;
                        y1[lane] = q.y;
                    }
                    break :blk y0 + (y1 - y0) * ((u - x0) / (x1 - x0));
                },
                .cdf => blk: {
                    const histogram = m.transfer.equalized;
                    const top: V = @splat(Cdf.size - 1);
                    const place = u * @as(V, @splat(Cdf.size));
                    const bins: @Vector(n, i32) = @intFromFloat(@select(f64, place < top, place, top));
                    var ranks: V = undefined;
                    inline for (0..n) |lane| {
                        ranks[lane] = @floatFromInt(histogram.counts[@intCast(bins[lane])] -| histogram.first);
                    }
                    break :blk ranks / @as(V, @splat(@floatFromInt(histogram.counts[Cdf.size - 1] - histogram.first)));
                },
                .scalar => unreachable,
            };
            const v = if (m.reverse) one - t else t;
            const indices: @Vector(n, i32) = @intFromFloat(v * @as(V, @splat(4095)) + @as(V, @splat(0.5)));
            inline for (0..n) |lane| {
                const rgb = self.palette.table[@intCast(indices[lane])];
                dst[i + lane] = if (valid[lane]) .{ rgb[0], rgb[1], rgb[2], 255 } else m.invalid;
            }
            // Vector exp and log can differ from the scalar reference by a few ulps.
            // Re-evaluate only lanes close enough to affect palette rounding.
            if (mode == .gamma or mode == .gamma_f32 or mode == .log) {
                const tolerance: V = @splat(if (mode == .gamma_f32) 0.01 else 1e-8);
                const shifted = v * @as(V, @splat(4095)) + @as(V, @splat(0.5));
                const close = valid & (@abs(shifted - @round(shifted)) < tolerance);
                if (@reduce(.Or, close)) inline for (0..n) |lane| {
                    if (close[lane]) dst[i + lane] = self.palette.sample(m, z[lane]);
                };
            }
        }
        return end;
    }
};

test "fixed mapping, reversal, clipping, extreme and adjacent values" {
    const t = std.testing;
    const gray = Palette.init(.grayscale);
    var m = Mapping{ .near = 0, .far = 1 };
    for ([_]f32{ -1, 0, 0.5, 1, 2 }, [_]u8{ 0, 0, 128, 255, 255 }) |d, b| {
        try t.expectEqual(Pixel{ b, b, b, 255 }, gray.sample(m, d));
    }
    const inlet = Palette.init(.inlet);
    try t.expectEqual(Pixel{ 128, 255, 128, 255 }, inlet.sample(m, 0.5));
    m.reverse = true;
    try t.expectEqual(Pixel{ 0, 0, 255, 255 }, inlet.sample(m, 0));
    try t.expectEqual(Pixel{ 255, 0, 0, 255 }, inlet.sample(m, 1));
    const limit = std.math.floatMax(f32);
    m = .{ .near = -limit, .far = limit };
    try t.expectEqual(0.5, m.position(0));
    m = .{ .near = 1, .far = 1 + std.math.floatEps(f32) };
    try t.expectEqual(1, m.position(m.far));
}

test "dirty subview matches full frame with padded masks, invalid data and untouched sentinels" {
    const inf = std.math.inf(f32);
    const input = [_]f32{ 0, 0.1, 0.2, 0.3, 9, 0.4, -inf, inf, 0.7, 9, 0.8, std.math.nan(f32), 0.9, 1 };
    const d = Depth{ .data = &input, .width = 4, .height = 3, .stride = 5 };
    const mask = Mask{ .data = &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1 }, .width = 4, .height = 3, .stride = 4 };
    const guard = Pixel{ 9, 8, 7, 6 };
    var a: [18]Pixel = @splat(guard);
    var b = a;
    const full = Target{ .data = &a, .width = 4, .height = 3, .stride = 6 };
    var partial = full;
    partial.data = &b;
    const p = Palette.init(.inlet);
    const m = Mapping{ .near = 0, .far = 1, .invalid = .{ 1, 2, 3, 4 } };
    try renderInto(d, mask, full, m, &p);
    const r = Rect{ .x = 1, .y = 1, .width = 3, .height = 2 };
    try renderInto(try d.subview(r), try mask.subview(r), try partial.subview(r), m, &p);
    for (a, b, 0..) |all, part, i| {
        const x = i % 6;
        if (x >= 4) try std.testing.expectEqual(guard, all);
        if (i >= 6 and (x == 1 or x == 2)) try std.testing.expectEqual(m.invalid, all);
        try std.testing.expectEqual(if (i >= 6 and x >= 1 and x < 4) all else guard, part);
    }
}

test "failed validation is atomic and empty views are allowed" {
    const t = std.testing;
    var out = [_]Pixel{.{ 1, 2, 3, 4 }};
    const before = out;
    var d = Depth{ .data = &.{0}, .width = 1, .height = 1, .stride = 1 };
    var dst = Target{ .data = &out, .width = 1, .height = 1, .stride = 1 };
    const p = Palette.init(.inlet);
    const m = Mapping{ .near = 0, .far = 1 };
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64) }) |far| {
        try t.expectError(error.InvalidRange, renderInto(d, null, dst, .{ .near = 0, .far = far }, &p));
    }
    dst.width = 0;
    try t.expectError(error.ShapeMismatch, renderInto(d, null, dst, m, &p));
    d.width = 0;
    try renderInto(d, null, dst, m, &p);
    try t.expectEqual(before, out);
}

test "nonzero mask accepts signed depths and zero uses the default transparent pixel" {
    const p = Palette.init(.grayscale);
    const m = Mapping{ .near = -1, .far = 1 };
    const d = Depth{ .data = &.{ -1, 0, 1 }, .width = 3, .height = 1, .stride = 3 };
    var pixels: [3]Pixel = @splat(.{ 7, 7, 7, 7 });
    const target = Target{ .data = &pixels, .width = 3, .height = 1, .stride = 3 };
    var mask = Mask{ .data = &.{ 255, 2, 0 }, .width = 2, .height = 1, .stride = 3 };
    const before = pixels;
    try std.testing.expectError(error.ShapeMismatch, renderInto(d, mask, target, m, &p));
    try std.testing.expectEqual(before, pixels);
    mask.width = 3;
    try renderInto(d, mask, target, m, &p);
    try std.testing.expectEqual([_]Pixel{
        .{ 0, 0, 0, 255 },
        .{ 128, 128, 128, 255 },
        .{ 0, 0, 0, 0 },
    }, pixels);
}

test "optimized rows match independent scalar sampling across masks, padding and transfer boundaries" {
    const t = std.testing;
    const w = 4099;
    const pitch = w + 5;
    var input: [pitch * 3]f32 = undefined;
    var flags: [pitch * 3]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(405);
    for (&input, &flags, 0..) |*v, *flag, i| {
        const k: f64 = @floatFromInt(i % pitch);
        v.* = switch (i / pitch) {
            0 => @floatCast(1 + 8 * (k + 0.5) / 4095),
            1 => @bitCast(rng.random().int(u32)),
            else => rng.random().float(f32) * 13 - 2,
        };
        flag.* = @intFromBool(i % 13 != 0);
    }
    input[1] = std.math.inf(f32);
    input[2] = -std.math.inf(f32);
    input[3] = std.math.nan(f32);
    const depth = Depth{ .data = &input, .width = w, .height = 3, .stride = pitch };
    const mask = Mask{ .data = &flags, .width = w, .height = 3, .stride = pitch };
    const guard = Pixel{ 3, 4, 5, 6 };
    var pixels: [input.len]Pixel = @splat(guard);
    const dst = Target{ .data = &pixels, .width = w, .height = 3, .stride = pitch };
    var palette: Palette = undefined;
    // Encode unique palette indices so equal neighboring colors cannot hide an error.
    for (&palette.table, 0..) |*rgb, i| rgb.* = .{ @truncate(i), @truncate(i >> 8), 42 };
    var cdf: Cdf = undefined;
    const hist = try equalize(depth, mask, .{ .fixed = .{ .near = 1, .far = 9 } }, &cdf);
    const points = [_]Point{
        .{ .x = 0, .y = 0 },       .{ .x = 0.13, .y = 0.31 },
        .{ .x = 0.71, .y = 0.77 }, .{ .x = 1, .y = 1 },
    };
    for ([_]Transfer{
        .linear,        .{ .gamma = 2 }, .{ .gamma = 0.45 },     .{ .gamma = 2.2 },     .{ .gamma = 4.7 },
        .inverse_depth, .log_depth,      .{ .custom = &points }, hist.mapping.transfer,
    }) |curve| {
        for ([_]?Mask{ null, mask }) |selection| {
            for ([_]bool{ false, true }) |reverse| {
                const m = Mapping{ .near = 1, .far = 9, .transfer = curve, .reverse = reverse, .invalid = .{ 1, 2, 3, 4 } };
                try renderInto(depth, selection, dst, m, &palette);
                for (pixels, 0..) |actual, i| {
                    const expected = if (i % pitch >= w) guard else if (selection != null and flags[i] == 0) m.invalid else palette.sample(m, input[i]);
                    try t.expectEqual(expected, actual);
                }
            }
        }
    }
}

test "curve search matches scalar sampling at every length and control point" {
    const t = std.testing;
    var palette: Palette = undefined;
    for (&palette.table, 0..) |*rgb, i| rgb.* = .{ @truncate(i), @truncate(i >> 8), 42 };
    var rng = std.Random.DefaultPrng.init(77);
    for ([_]usize{ 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 33, 64, 65, 128, 257 }) |count| {
        var points: [257]Point = undefined;
        const curve = points[0..count];
        for (curve, 0..) |*point, i| {
            const x = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count - 1));
            // Every fourth segment is flat.
            const y = if (i % 4 == 2 and i + 1 < count) curve[i - 1].y else x * x;
            point.* = .{ .x = x, .y = y };
        }
        // Each control point with its neighbors, then random samples and a scalar tail.
        var input: [3 * 257 + 250]f32 = undefined;
        for (curve, 0..) |point, i| {
            const x: f32 = @floatCast(point.x);
            input[3 * i ..][0..3].* = .{ std.math.nextAfter(f32, x, -1), x, std.math.nextAfter(f32, x, 2) };
        }
        for (input[3 * count ..]) |*v| v.* = rng.random().float(f32) * 1.2 - 0.1;
        const depth = Depth{ .data = &input, .width = input.len, .height = 1, .stride = input.len };
        var pixels: [input.len]Pixel = undefined;
        const target = Target{ .data = &pixels, .width = pixels.len, .height = 1, .stride = pixels.len };
        for ([_]bool{ false, true }) |reverse| {
            const m = Mapping{ .near = 0, .far = 1, .transfer = .{ .custom = curve }, .reverse = reverse };
            try renderInto(depth, null, target, m, &palette);
            for (pixels, input) |actual, z| try t.expectEqual(palette.sample(m, z), actual);
        }
    }
}

test "vector log transfer matches scalar sampling for narrow and extreme ranges" {
    const depth_values = [_]f32{
        -1,                 0,                  1,                  1.0000001192092896, 1.000000238418579,
        1.0000003576278687, 1.0000004768371582, 2,                  1e-30,              1e30,
        3.4e38,             std.math.inf(f32),  -std.math.inf(f32), std.math.nan(f32),  0.5,
    };
    const flags = [_]u8{ 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1 };
    const depth = Depth{ .data = &depth_values, .width = depth_values.len, .height = 1, .stride = depth_values.len };
    const mask = Mask{ .data = &flags, .width = flags.len, .height = 1, .stride = flags.len };
    var pixels: [depth_values.len]Pixel = undefined;
    const target = Target{ .data = &pixels, .width = pixels.len, .height = 1, .stride = pixels.len };
    const palette = Palette.init(.inlet);
    const mappings = [_]Mapping{
        .{ .near = 1, .far = 1 + 4 * @as(f64, std.math.floatEps(f32)), .transfer = .log_depth },
        .{ .near = 1e-300, .far = 1e300, .transfer = .log_depth },
    };
    for (mappings) |base| for ([_]bool{ false, true }) |reverse| {
        var m = base;
        m.reverse = reverse;
        try renderInto(depth, mask, target, m, &palette);
        for (pixels, depth_values, flags) |actual, z, selected| {
            const expected = if (selected == 0) m.invalid else palette.sample(m, z);
            try std.testing.expectEqual(expected, actual);
        }
    };
}

test "f32 gamma vector matches scalar at and around every palette boundary" {
    const boundaries = 4095;
    const values_per_boundary = 3;
    const depth_count = boundaries * values_per_boundary;
    var depth_values: [depth_count]f32 = undefined;
    for (0..boundaries) |i| {
        const output: f64 = (@as(f64, @floatFromInt(i)) + 0.5) / 4095;
        const u = std.math.pow(f64, output, 1.0 / 2.2);
        const center: f32 = @floatCast(1 + 8 * u);
        const first = i * values_per_boundary;
        depth_values[first] = std.math.nextAfter(f32, center, -std.math.inf(f32));
        depth_values[first + 1] = center;
        depth_values[first + 2] = std.math.nextAfter(f32, center, std.math.inf(f32));
    }
    const depth = Depth{ .data = &depth_values, .width = depth_count, .height = 1, .stride = depth_count };
    var pixels: [depth_count]Pixel = undefined;
    const target = Target{ .data = &pixels, .width = depth_count, .height = 1, .stride = depth_count };
    const palette = Palette.init(.inlet);
    for ([_]bool{ false, true }) |reverse| {
        const m = Mapping{ .near = 1, .far = 9, .transfer = .{ .gamma = 2.2 }, .reverse = reverse };
        try renderInto(depth, null, target, m, &palette);
        for (pixels, depth_values) |actual, z| try std.testing.expectEqual(palette.sample(m, z), actual);
    }
}

test "gamma matches scalar sampling beyond the f32 range" {
    const t = std.testing;
    var palette: Palette = undefined;
    for (&palette.table, 0..) |*rgb, i| rgb.* = .{ @truncate(i), @truncate(i >> 8), 42 };
    const offsets = 5;
    const input = try t.allocator.alloc(f32, 4095 * offsets + 32);
    defer t.allocator.free(input);
    const pixels = try t.allocator.alloc(Pixel, input.len);
    defer t.allocator.free(pixels);
    const depth = Depth{ .data = input, .width = input.len, .height = 1, .stride = input.len };
    const target = Target{ .data = pixels, .width = input.len, .height = 1, .stride = input.len };
    // Spans that are not powers of two, so that positions are inexact in f32.
    for ([_][2]f64{ .{ 0.3, 7.1 }, .{ 100.1, 103.7 }, .{ 0, 1000 } }) |range| {
        for ([_]f64{ 0.01, 0.1, 0.24, 0.25, 2.2, 32, 33, 100, 1000 }) |gamma| {
            for (0..4095) |i| {
                const u = std.math.pow(f64, (@as(f64, @floatFromInt(i)) + 0.5) / 4095, 1 / gamma);
                var z: f32 = @floatCast(range[0] + (range[1] - range[0]) * u);
                for (0..offsets / 2) |_| z = std.math.nextAfter(f32, z, -std.math.inf(f32));
                for (input[i * offsets ..][0..offsets]) |*v| {
                    v.* = z;
                    z = std.math.nextAfter(f32, z, std.math.inf(f32));
                }
            }
            // From zero, these positions are subnormal in f32 or round to zero.
            for (input[4095 * offsets ..], 0..) |*v, i| v.* = std.math.scalbn(@as(f32, 1), -@as(i32, @intCast(i)) - 118);
            const m = Mapping{ .near = range[0], .far = range[1], .transfer = .{ .gamma = gamma } };
            try renderInto(depth, null, target, m, &palette);
            for (pixels, input) |actual, z| try t.expectEqual(palette.sample(m, z), actual);
        }
    }
}

test "parallel slices join before return and respect pitched rows" {
    const t = std.testing;
    const w = 701;
    const h = 303;
    const pitch = w + 3;
    const z = try t.allocator.alloc(f32, h * pitch);
    defer t.allocator.free(z);
    const output = try t.allocator.alloc(Pixel, z.len);
    defer t.allocator.free(output);
    const guard = Pixel{ 6, 7, 8, 9 };
    @memset(output, guard);
    for (z, 0..) |*v, i| v.* = @floatFromInt(i % 997);
    const d = Depth{ .width = w, .height = h, .stride = pitch, .data = z };
    const dst = Target{ .width = w, .height = h, .stride = pitch, .data = output };
    const p = Palette.init(.turbo);
    const m = Mapping{ .near = 0, .far = 997 };
    try renderParallel(t.io, 3, d, null, dst, m, &p);
    for (output, z, 0..) |pixel, v, i| try t.expectEqual(if (i % pitch >= w) guard else p.sample(m, v), pixel);
}

test "arbitrarily split tiles preserve scalar results and input bytes" {
    const w = 139;
    const h = 19;
    var z: [w * h]f32 = undefined;
    var flags: [(w + 2) * h]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(51);
    const rand = rng.random();
    for (&z) |*v| v.* = rand.float(f32);
    rand.bytes(&flags);
    const input_hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&z));
    const d = Depth{ .data = &z, .width = w, .height = h, .stride = w };
    const mask = Mask{ .data = &flags, .width = w, .height = h, .stride = w + 2 };
    const p = Palette.init(.magma);
    var pixels: [w * h]Pixel = undefined;
    const dst = Target{ .data = &pixels, .width = w, .height = h, .stride = w };
    const m = Mapping{ .near = 0, .far = 1, .transfer = .{ .gamma = 2 }, .reverse = true };
    var y: usize = 0;
    while (y < h) {
        const height = @min(h - y, 1 + rand.uintLessThan(usize, 5));
        var x: usize = 0;
        while (x < w) {
            const width = @min(w - x, 1 + rand.uintLessThan(usize, 23));
            const rect = Rect{ .x = x, .y = y, .width = width, .height = height };
            try renderInto(try d.subview(rect), try mask.subview(rect), try dst.subview(rect), m, &p);
            x += width;
        }
        y += height;
    }
    for (pixels, z, 0..) |actual, v, i| {
        const ok = mask.row(i / w)[i % w] != 0;
        try std.testing.expectEqual(if (ok) p.sample(m, v) else m.invalid, actual);
    }
    try std.testing.expectEqual(input_hash, std.hash.Wyhash.hash(0, std.mem.asBytes(&z)));
}
