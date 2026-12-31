//! Deterministic, warmed CPU measurements. The timed section excludes hashing and setup.
const std = @import("std");
const c = @import("relief").color;
const Io = std.Io;

const Job = enum { palette, min_max, percentiles, percentiles_wide, percentiles_parallel, linear, changing, squared, gamma, log, inverse, equalized, curve, curve_4, curve_16, curve_32, curve_64, curve_128, curve_256, parallel, parallel_log, parallel_gamma, parallel_curve };
const controls = [_]c.Point{
    .{ .x = 0, .y = 0 }, .{ .x = 0.58, .y = 0.23 }, .{ .x = 0.87, .y = 0.40 }, .{ .x = 1, .y = 1 },
};

/// Evenly spaced control points along y = x * x.
fn parabola(comptime count: usize) []const c.Point {
    const points = comptime blk: {
        var list: [count]c.Point = undefined;
        for (&list, 0..) |*point, i| {
            const x = @as(f64, @floatFromInt(i)) / (count - 1);
            point.* = .{ .x = x, .y = x * x };
        }
        break :blk list;
    };
    return &points;
}

const Scene = struct {
    depth: c.Depth,
    mask: ?c.Mask,
    target: c.Target,
    palette: c.Palette,
    distribution: c.Cdf,
    wide: *c.Fitting.Wide,
    bounds: [2]f64 = undefined,

    fn run(self: *Scene, io: Io, job: Job, i: usize) !void {
        switch (job) {
            .palette => {
                self.palette = c.Palette.init(.inlet);
                std.mem.doNotOptimizeAway(&self.palette);
            },
            .min_max, .percentiles, .percentiles_wide, .percentiles_parallel => {
                const range: c.Range = if (job == .min_max) .min_max else .{ .percentile = .{ .low = 0.01, .high = 0.99 } };
                const fit = if (job == .percentiles_parallel)
                    try c.fitParallel(io, 6, self.depth, self.mask, range)
                else if (job == .percentiles_wide)
                    try c.fitWide(self.depth, self.mask, range, .linear, self.wide)
                else
                    try c.fit(self.depth, self.mask, range);
                self.bounds = .{ fit.mapping.near, fit.mapping.far };
                std.mem.doNotOptimizeAway(&self.bounds);
            },
            else => {
                const m = c.Mapping{ .near = 1, .far = if (job == .changing and i % 2 == 1) 8 else 9, .transfer = switch (job) {
                    .squared => .{ .gamma = 2 },
                    .gamma, .parallel_gamma => .{ .gamma = 2.2 },
                    .log, .parallel_log => .log_depth,
                    .inverse => .inverse_depth,
                    .equalized => .{ .equalized = &self.distribution },
                    .curve, .parallel_curve => .{ .custom = &controls },
                    .curve_4 => .{ .custom = parabola(4) },
                    .curve_16 => .{ .custom = parabola(16) },
                    .curve_32 => .{ .custom = parabola(32) },
                    .curve_64 => .{ .custom = parabola(64) },
                    .curve_128 => .{ .custom = parabola(128) },
                    .curve_256 => .{ .custom = parabola(256) },
                    else => .linear,
                } };
                if (@hasDecl(c, "renderParallel") and (job == .parallel or job == .parallel_log or job == .parallel_gamma or job == .parallel_curve)) {
                    try c.renderParallel(io, 6, self.depth, self.mask, self.target, m, &self.palette);
                } else try c.renderInto(self.depth, self.mask, self.target, m, &self.palette);
                std.mem.doNotOptimizeAway(self.target.data.ptr);
            },
        }
    }

    fn measure(self: *Scene, io: Io, job: Job) !void {
        const n = self.depth.width * self.depth.height;
        const batch: usize = if (job == .palette or n < 10000) 32 else 1;
        var samples: [21]f64 = undefined;
        for (0..samples.len + 3) |i| {
            const start = Io.Clock.awake.now(io);
            for (0..batch) |j| try self.run(io, job, i * batch + j);
            const ns = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
            if (i >= 3) samples[i - 3] = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(batch));
        }
        std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
        const hash = std.hash.Wyhash.hash(0, switch (job) {
            .min_max, .percentiles, .percentiles_wide, .percentiles_parallel => std.mem.asBytes(&self.bounds),
            .palette => std.mem.asBytes(&self.palette),
            else => std.mem.sliceAsBytes(self.target.data),
        });
        const size = if (job == .palette) 4096 else n;
        std.debug.print("{s},{d},{d},{s},{d:.6},{d:.6},{d:.1},{x}\n", .{ @tagName(job), self.depth.width, self.depth.height, if (self.mask == null) "dense" else "padded_mask", samples[10] / 1e6, samples[19] / 1e6, @as(f64, @floatFromInt(size)) * 1000 / samples[10], hash });
    }
};

fn bench(io: Io, allocator: std.mem.Allocator, w: usize, h: usize, padded: bool) !void {
    const stride = w + @as(usize, if (padded) 13 else 0);
    const z = try allocator.alloc(f32, stride * h);
    defer allocator.free(z);
    const flags = try allocator.alloc(u8, z.len);
    defer allocator.free(flags);
    const dst = try allocator.alloc(c.Pixel, z.len);
    defer allocator.free(dst);
    @memset(dst, .{ 0, 0, 0, 0 });
    var rng = std.Random.DefaultPrng.init(42);
    for (z, flags) |*d, *m| {
        const u = rng.random().int(u32);
        d.* = 1 + @as(f32, @floatFromInt(u >> 8)) * 0x1p-21;
        m.* = @intFromBool(u & 7 != 0);
    }
    const wide = try allocator.create(c.Fitting.Wide);
    defer allocator.destroy(wide);
    var scene = Scene{
        .depth = .{ .data = z, .width = w, .height = h, .stride = stride },
        .mask = if (padded) .{ .data = flags, .width = w, .height = h, .stride = stride } else null,
        .target = .{ .data = dst, .width = w, .height = h, .stride = stride },
        .palette = c.Palette.init(.inlet),
        .distribution = undefined,
        .wide = wide,
    };
    if (w == 256) try scene.measure(io, .palette);
    try scene.measure(io, .linear);
    if (w < 256) return;
    if (w == 512) {
        for ([_]Job{ .curve_4, .curve_16, .curve_32, .curve_64, .curve_128, .curve_256 }) |job| try scene.measure(io, job);
        return;
    }
    if (!padded) try scene.measure(io, .changing);
    if (@hasDecl(c, "renderParallel")) try scene.measure(io, .parallel);
    if (w == 1920 and !padded) {
        _ = try c.equalize(scene.depth, null, .{ .fixed = .{ .near = 1, .far = 9 } }, &scene.distribution);
        for ([_]Job{ .squared, .gamma, .log, .inverse, .curve, .equalized }) |job| try scene.measure(io, job);
        if (@hasDecl(c, "renderParallel")) {
            for ([_]Job{ .parallel_log, .parallel_gamma, .parallel_curve }) |job| try scene.measure(io, job);
        }
    }
    try scene.measure(io, .min_max);
    try scene.measure(io, .percentiles);
    try scene.measure(io, .percentiles_wide);
    try scene.measure(io, .percentiles_parallel);
}

pub fn main(init: std.process.Init) !void {
    std.debug.print("job,width,height,layout,median_ms,p95_ms,million_items_s,checksum\n", .{});
    for ([_][2]usize{ .{ 91, 37 }, .{ 256, 256 }, .{ 512, 512 }, .{ 1920, 1080 }, .{ 3840, 2160 } }) |s| {
        try bench(init.io, init.gpa, s[0], s[1], false);
        if (s[0] >= 1920) try bench(init.io, init.gpa, s[0], s[1], true);
    }
}
