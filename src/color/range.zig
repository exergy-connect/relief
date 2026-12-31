//! Exact order statistics over masked, strided f32 planes.
const std = @import("std");
const color = @import("../color.zig");

pub const Range = union(enum) {
    fixed: struct { near: f64, far: f64 },
    min_max,
    percentile: struct { low: f64, high: f64 },
};

const Stats = struct { count: usize = 0, min: f32 = std.math.inf(f32), max: f32 = -std.math.inf(f32) };
pub const Fit = struct {
    mapping: color.Mapping,
    stats: ?Stats,
    fell_back: bool = false,

    /// Count strict clipping on demand, including when applying a frozen range to a new frame.
    pub fn clipping(self: Fit, depth: color.Depth, mask: ?color.Mask) !struct { below: usize, above: usize } {
        var it = try Samples.init(depth, mask);
        it.positive = self.mapping.transfer.positive();
        var below: usize = 0;
        var above: usize = 0;
        while (it.next()) |v| {
            below += @intFromBool(v < self.mapping.near);
            above += @intFromBool(v > self.mapping.far);
        }
        return .{ .below = below, .above = above };
    }
};

const Samples = struct {
    depth: color.Depth,
    mask: ?color.Mask,
    positive: bool = false,
    x: usize = 0,
    y: usize = 0,

    fn init(depth: color.Depth, mask: ?color.Mask) !Samples {
        try depth.validate();
        if (mask) |m| {
            try m.validate();
            if (m.width != depth.width or m.height != depth.height) return error.ShapeMismatch;
        }
        return .{ .depth = depth, .mask = mask };
    }

    fn next(self: *Samples) ?f32 {
        if (self.depth.width == 0) return null;
        while (self.y < self.depth.height) : (self.y += 1) {
            while (self.x < self.depth.width) {
                const x = self.x;
                self.x += 1;
                if (self.mask) |m| if (m.row(self.y)[x] == 0) continue;
                const v = self.depth.row(self.y)[x];
                if (std.math.isFinite(v) and (!self.positive or v > 0)) return if (v == 0) 0 else v;
            }
            self.x = 0;
        }
        return null;
    }
};

pub fn fit(depth: color.Depth, mask: ?color.Mask, range: Range) !Fit {
    return fitWithTransfer(depth, mask, range, .linear);
}

/// Fit a transfer and its range together so all scans agree on valid samples.
pub fn fitWithTransfer(depth: color.Depth, mask: ?color.Mask, range: Range, transfer: color.Transfer) !Fit {
    var samples = try Samples.init(depth, mask);
    samples.positive = transfer.positive();
    switch (range) {
        .fixed => |b| {
            const m = color.Mapping{ .near = b.near, .far = b.far, .transfer = transfer };
            try m.validate();
            return .{ .mapping = m, .stats = null };
        },
        .percentile => |p| if (!(0 <= p.low and p.low < p.high and p.high <= 1))
            return error.InvalidPercentiles,
        .min_max => {},
    }
    const stats = summarize(samples);
    if (stats.count == 0) return error.NoValidSamples;
    var result = Fit{ .mapping = .{ .near = stats.min, .far = stats.max, .constant = stats.min == stats.max }, .stats = stats };
    if (range == .percentile and !result.mapping.constant) {
        const p = range.percentile;
        const last: f64 = @floatFromInt(stats.count - 1);
        const bounds = selectPair(samples, .{ @intFromFloat(p.low * last), @intFromFloat(p.high * last) });
        if (bounds[0] == bounds[1]) {
            result.fell_back = true;
        } else {
            result.mapping = .{ .near = bounds[0], .far = bounds[1] };
        }
    }
    result.mapping.transfer = transfer;
    try result.mapping.validate();
    return result;
}

/// Fit a global distribution. The returned mapping borrows storage until discarded.
pub fn equalize(depth: color.Depth, mask: ?color.Mask, range: Range, storage: *color.Cdf) !Fit {
    var result = try fit(depth, mask, range);
    const m = result.mapping;
    storage.* = .{ .near = m.near, .far = m.far };
    var it = try Samples.init(depth, mask);
    while (it.next()) |v| storage.counts[color.Cdf.bin(m.position(v))] += 1;
    try storage.finish();
    result.mapping.transfer = .{ .equalized = storage };
    return result;
}

// Reduce lanes independently so each row needs only one scalar min/max merge.
// Invalid lanes contribute the identity of each reduction.
fn summarize(samples: Samples) Stats {
    const n = std.simd.suggestVectorLength(f32) orelse 1;
    const V = @Vector(n, f32);
    const Mask = @Vector(n, u8);
    var stats = Stats{};
    if (samples.depth.width == 0) return stats;
    const inf: V = @splat(std.math.inf(f32));
    const end = samples.depth.width - samples.depth.width % n;
    for (0..samples.depth.height) |y| {
        const row = samples.depth.row(y);
        const flags = if (samples.mask) |m| m.row(y) else null;
        var lo = inf;
        var hi = -inf;
        var i: usize = 0;
        while (i < end) : (i += n) {
            const v: V = row[i..][0..n].*;
            var keep = @abs(v) < inf;
            if (samples.positive) keep = keep & (v > @as(V, @splat(0)));
            if (flags) |f| keep = keep & (@as(Mask, f[i..][0..n].*) != @as(Mask, @splat(0)));
            stats.count += @popCount(@as(@Int(.unsigned, n), @bitCast(keep)));
            // Not @min and @max: WebAssembly's own treat NaN differently, so the
            // compiler calls a function for each lane. No lane is NaN here.
            const low = @select(f32, keep, v, inf);
            const high = @select(f32, keep, v, -inf);
            lo = @select(f32, low < lo, low, lo);
            hi = @select(f32, high > hi, high, hi);
        }
        stats.min = @min(stats.min, @reduce(.Min, lo));
        stats.max = @max(stats.max, @reduce(.Max, hi));
        for (end..row.len) |x| {
            const v = row[x];
            if (flags != null and flags.?[x] == 0) continue;
            if (!std.math.isFinite(v) or (samples.positive and v <= 0)) continue;
            stats.min = @min(stats.min, v);
            stats.max = @max(stats.max, v);
            stats.count += 1;
        }
    }
    if (stats.min == 0) stats.min = 0;
    if (stats.max == 0) stats.max = 0;
    return stats;
}

// Negative IEEE encodings run backwards. Both signed zeros must sort into the same bin.
const sign = 1 << 31;
fn key(v: f32) u32 {
    const bits: u32 = @bitCast(if (v == 0) @as(f32, 0) else v);
    return if (bits & sign == 0) bits ^ sign else ~bits;
}

fn value(k: u32) f32 {
    return @bitCast(if (k & sign == 0) ~k else k ^ sign);
}

fn selectPair(samples: Samples, ranks: [2]usize) [2]f32 {
    var prefix = [2]u32{ 0, 0 };
    var mask: u32 = 0;
    var residual = ranks;
    for ([_]u5{ 24, 16, 8, 0 }) |shift| {
        var hist = std.mem.zeroes([2][256]usize);
        const shared = prefix[0] == prefix[1];
        for (0..samples.depth.height) |y| {
            const flags = if (samples.mask) |m| m.row(y) else null;
            for (samples.depth.row(y), 0..) |v, x| {
                if (flags != null and flags.?[x] == 0) continue;
                if (!std.math.isFinite(v) or (samples.positive and v <= 0)) continue;
                const k = key(v);
                const bin: u8 = @truncate(k >> shift);
                if (k & mask == prefix[0]) {
                    hist[0][bin] += 1;
                } else if (k & mask == prefix[1]) {
                    hist[1][bin] += 1;
                }
            }
        }
        for (&prefix, &residual, 0..) |*bits, *rank, i| {
            for (hist[if (shared) 0 else i], 0..) |n, bin| {
                if (rank.* < n) {
                    bits.* |= @as(u32, @intCast(bin)) << shift;
                    break;
                }
                rank.* -= n;
            } else unreachable;
        }
        mask |= @as(u32, 255) << shift;
    }
    return .{ value(prefix[0]), value(prefix[1]) };
}

test "masked fitting skips row padding, handles collapsed ranks and counts clipping" {
    const t = std.testing;
    const d = color.Depth{ .width = 4, .height = 2, .stride = 5, .data = &.{ -9, 2, 2, 2, 100, 2, 9, 100, std.math.inf(f32) } };
    const mask = color.Mask{ .width = 4, .height = 2, .stride = 4, .data = &.{ 1, 1, 1, 1, 1, 1, 0, 1 } };
    const f = try fit(d, mask, .{ .percentile = .{ .low = 0.2, .high = 0.8 } });
    try t.expect(f.fell_back);
    try t.expectEqual(6, f.stats.?.count);
    try t.expectEqual(-9, f.mapping.near);
    try t.expectEqual(9, f.mapping.far);
    const fixed = try fit(d, mask, .{ .fixed = .{ .near = 1, .far = 3 } });
    try t.expect(fixed.stats == null);
    const c = try fixed.clipping(d, mask);
    try t.expectEqual(1, c.above);
    try t.expectEqual(1, c.below);
}

test "constant range remains useful after a brush stroke" {
    const t = std.testing;
    const d = color.Depth{ .width = 3, .height = 1, .stride = 3, .data = &.{ -0.0, 0.0, std.math.nan(f32) } };
    const f = try fit(d, null, .min_max);
    try f.mapping.validate();
    try t.expectEqual(0.5, f.mapping.position(0));
    try t.expectEqual(0, f.mapping.position(-1));
    try t.expectEqual(1, f.mapping.position(1));
    try t.expectError(error.InvalidPercentiles, fit(d, null, .{ .percentile = .{ .low = 0, .high = std.math.nan(f64) } }));
    try t.expectError(error.NoValidSamples, fit(d, .{ .width = 3, .height = 1, .stride = 3, .data = &.{ 0, 0, 1 } }, .min_max));
}

test "paired radix selection agrees with sorting over signed, repeated and adjacent floats" {
    const t = std.testing;
    var rng = std.Random.DefaultPrng.init(782);
    var data: [1025]f32 = undefined;
    for (&data, 0..) |*v, i| {
        const raw: f32 = @bitCast(rng.random().int(u32));
        v.* = if (i % 5 == 0 or !std.math.isFinite(raw)) 1 else raw;
    }
    data[1] = std.math.floatMax(f32);
    data[2] = -data[1];
    data[3] = 1 + std.math.floatEps(f32);
    var sorted = data;
    std.mem.sort(f32, &sorted, {}, std.sort.asc(f32));
    const d = color.Depth{ .width = data.len, .height = 1, .stride = data.len, .data = &data };
    const samples = try Samples.init(d, null);
    for (0..513) |i| {
        const j = data.len - 1 - i;
        try t.expectEqual([2]f32{ sorted[i], sorted[j] }, selectPair(samples, .{ i, j }));
    }
    const f = try fit(d, null, .{ .percentile = .{ .low = 0.01, .high = 0.99 } });
    try t.expectEqual(sorted[10], f.mapping.near);
    try t.expectEqual(sorted[1013], f.mapping.far);
}

test "vector summaries match scalar enumeration including masks, invalid lanes and short rows" {
    const t = std.testing;
    var data: [71 * 3]f32 = undefined;
    var flags: [data.len]u8 = undefined;
    var random = std.Random.DefaultPrng.init(43);
    for (&data, &flags, 0..) |*z, *flag, i| {
        z.* = switch (i % 11) {
            0 => std.math.inf(f32),
            1 => std.math.nan(f32),
            2 => -std.math.inf(f32),
            3 => -0.0,
            else => @bitCast(random.random().int(u32)),
        };
        flag.* = @intFromBool(i % 7 != 0);
    }
    for (1..72) |w| {
        const depth = color.Depth{ .data = &data, .width = w, .height = 3, .stride = 71 };
        const mask = color.Mask{ .data = &flags, .width = w, .height = 3, .stride = 71 };
        for ([_]?color.Mask{ null, mask }) |selected| {
            for ([_]bool{ false, true }) |positive| {
                var it = try Samples.init(depth, selected);
                it.positive = positive;
                const actual = summarize(it);
                var expected = Stats{};
                while (it.next()) |v| {
                    expected.count += 1;
                    expected.min = @min(expected.min, v);
                    expected.max = @max(expected.max, v);
                }
                try t.expectEqual(expected, actual);
            }
        }
    }
}
