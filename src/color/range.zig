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

/// Fit a range with parallel scans; the result is that of `fit`. The caller
/// runs one of at most `max_tasks` tasks. Small inputs stay on the caller.
pub fn fitParallel(io: std.Io, max_tasks: usize, depth: color.Depth, mask: ?color.Mask, range: Range) !Fit {
    return fitParallelWithTransfer(io, max_tasks, depth, mask, range, .linear);
}

/// `fitWithTransfer` with parallel scans. If canceled, there is no result.
pub fn fitParallelWithTransfer(io: std.Io, max_tasks: usize, depth: color.Depth, mask: ?color.Mask, range: Range, transfer: color.Transfer) !Fit {
    var fitting = try Fitting.init(depth, mask, range, transfer);
    // Validated pitches imply width * height fits usize.
    const tasks = @max(1, @min(max_parallel, max_tasks, depth.height, depth.width * depth.height / 65536));
    var storage: [max_parallel]Fitting.Part = undefined;
    const parts = storage[0..tasks];
    while (fitting.result == null) {
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (parts[1..], 1..) |*part, i| {
            group.async(io, Fitting.scan, .{ &fitting, part, depth.height * i / tasks, depth.height * (i + 1) / tasks });
        }
        fitting.scan(&parts[0], 0, depth.height / tasks);
        try group.await(io);
        try fitting.advance(parts);
    }
    return fitting.result.?;
}

const max_parallel = 6;

/// Fit a transfer and its range together so all scans agree on valid samples.
pub fn fitWithTransfer(depth: color.Depth, mask: ?color.Mask, range: Range, transfer: color.Transfer) !Fit {
    var fitting = try Fitting.init(depth, mask, range, transfer);
    if (fitting.result) |result| return result;
    fitting.stats = summarize(fitting.samples, 0, depth.height);
    if (fitting.stats.count == 0) return error.NoValidSamples;
    var bounds = [2]f32{ fitting.stats.min, fitting.stats.max };
    if (range == .percentile and fitting.stats.min != fitting.stats.max) {
        const p = range.percentile;
        const last: f64 = @floatFromInt(fitting.stats.count - 1);
        bounds = try selectPairRadix16(fitting.samples, .{ @intFromFloat(p.low * last), @intFromFloat(p.high * last) });
    }
    try fitting.finish(bounds);
    return fitting.result.?;
}

/// A fit in steps, for callers with a scheduler of their own. Until there is
/// a `result`, `scan` every row once, divided over any number of parts, then
/// `advance` with all of them. The division does not change the result.
/// Scans may run at the same time; they only write their part.
pub const Fitting = struct {
    samples: Samples,
    range: Range,
    transfer: color.Transfer,
    stats: Stats = .{},
    /// Null while the samples' extremes are still unknown.
    selection: ?Selection = null,
    result: ?Fit = null,
    /// Optional memory, set before the first scan: percentiles then take a
    /// round less. Every round must be one scan of all rows, with one part.
    wide: ?*Wide = null,

    /// 256 KiB on 32-bit targets, 512 KiB on 64-bit ones.
    pub const Wide = [65536]usize;

    /// What one scan found. The caller provides the memory, 4 KiB each; it
    /// needs no initial value and can be used again after `advance`.
    pub const Part = struct { stats: Stats, histogram: Histogram };

    pub fn init(depth: color.Depth, mask: ?color.Mask, range: Range, transfer: color.Transfer) !Fitting {
        var self = Fitting{ .samples = try Samples.init(depth, mask), .range = range, .transfer = transfer };
        self.samples.positive = transfer.positive();
        switch (range) {
            .fixed => |b| {
                const m = color.Mapping{ .near = b.near, .far = b.far, .transfer = transfer };
                try m.validate();
                self.result = .{ .mapping = m, .stats = null };
            },
            .percentile => |p| if (!(0 <= p.low and p.low < p.high and p.high <= 1))
                return error.InvalidPercentiles,
            .min_max => {},
        }
        return self;
    }

    /// Scan the rows from `first` up to `end`; there may be none.
    pub fn scan(self: *const Fitting, part: *Part, first: usize, end: usize) void {
        if (self.selection) |selection| {
            if (self.wide) |wide| if (selection.mask == 0) {
                std.debug.assert(first == 0 and end == self.samples.depth.height);
                @memset(wide, 0);
                return countHigh16(self.samples, wide);
            };
            part.histogram = std.mem.zeroes(Histogram);
            count(self.samples, selection, &part.histogram, first, end);
        } else part.stats = summarize(self.samples, first, end);
    }

    /// Combine the parts of one round of scans. Changes the parts.
    pub fn advance(self: *Fitting, parts: []Part) !void {
        if (self.selection) |*selection| {
            if (self.wide) |wide| if (selection.mask == 0) {
                std.debug.assert(parts.len == 1);
                return selection.narrowWide(wide);
            };
            const total = &parts[0].histogram;
            for (parts[1..]) |*part| {
                for (total, &part.histogram) |*sums, *counts| {
                    for (sums, counts) |*sum, n| sum.* += n;
                }
            }
            if (selection.narrow(total)) try self.finish(selection.bounds());
            return;
        }
        for (parts) |part| {
            self.stats.count += part.stats.count;
            self.stats.min = @min(self.stats.min, part.stats.min);
            self.stats.max = @max(self.stats.max, part.stats.max);
        }
        if (self.stats.count == 0) return error.NoValidSamples;
        if (self.range == .percentile and self.stats.min != self.stats.max) {
            const p = self.range.percentile;
            const last: f64 = @floatFromInt(self.stats.count - 1);
            self.selection = .{ .residual = .{ @intFromFloat(p.low * last), @intFromFloat(p.high * last) } };
        } else try self.finish(.{ self.stats.min, self.stats.max });
    }

    fn finish(self: *Fitting, bounds: [2]f32) !void {
        const stats = self.stats;
        const constant = stats.min == stats.max;
        const fell_back = !constant and bounds[0] == bounds[1];
        const mapping = color.Mapping{
            .near = if (fell_back) stats.min else bounds[0],
            .far = if (fell_back) stats.max else bounds[1],
            .constant = constant,
            .transfer = self.transfer,
        };
        try mapping.validate();
        self.result = .{ .mapping = mapping, .stats = stats, .fell_back = fell_back };
    }
};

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
fn summarize(samples: Samples, first: usize, last: usize) Stats {
    const n = std.simd.suggestVectorLength(f32) orelse 1;
    const V = @Vector(n, f32);
    const Mask = @Vector(n, u8);
    var stats = Stats{};
    if (samples.depth.width == 0) return stats;
    const inf: V = @splat(std.math.inf(f32));
    const end = samples.depth.width - samples.depth.width % n;
    for (first..last) |y| {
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

const Histogram = [2][256]usize;

/// Two order statistics, found one byte of their keys at a time.
const Selection = struct {
    /// Ranks among the samples that share the bytes known so far.
    residual: [2]usize,
    prefix: [2]u32 = .{ 0, 0 },
    mask: u32 = 0,
    shift: u5 = 24,

    /// Take the next byte from the counts of all samples; true after the last.
    fn narrow(self: *Selection, hist: *const Histogram) bool {
        const shared = self.prefix[0] == self.prefix[1];
        for (&self.prefix, &self.residual, 0..) |*bits, *rank, i| {
            for (hist[if (shared) 0 else i], 0..) |n, bin| {
                if (rank.* < n) {
                    bits.* |= @as(u32, @intCast(bin)) << self.shift;
                    break;
                }
                rank.* -= n;
            } else unreachable;
        }
        self.mask |= @as(u32, 255) << self.shift;
        if (self.shift == 0) return true;
        self.shift -= 8;
        return false;
    }

    /// Take the first two bytes at once.
    fn narrowWide(self: *Selection, hist: []const usize) void {
        for (&self.prefix, &self.residual) |*bits, *rank| {
            for (hist, 0..) |n, bin| {
                if (rank.* < n) {
                    bits.* = @as(u32, @intCast(bin)) << 16;
                    break;
                }
                rank.* -= n;
            } else unreachable;
        }
        self.mask = 0xffff0000;
        self.shift = 8;
    }

    fn bounds(self: Selection) [2]f32 {
        return .{ value(self.prefix[0]), value(self.prefix[1]) };
    }
};

fn count(samples: Samples, selection: Selection, hist: *Histogram, first: usize, last: usize) void {
    // A loop for each case, so that no pixel asks whether there is a mask.
    switch (samples.mask != null) {
        inline else => |masked| switch (samples.positive) {
            inline else => |positive| countRows(masked, positive, samples, selection, hist, first, last),
        },
    }
}

fn countRows(comptime masked: bool, comptime positive: bool, samples: Samples, selection: Selection, hist: *Histogram, first: usize, last: usize) void {
    // Locals, so that the counts written cannot alias them.
    const prefix = selection.prefix;
    const mask = selection.mask;
    const shift = selection.shift;
    const n = std.simd.suggestVectorLength(f32) orelse 1;
    if (n == 1) return countRowsScalar(masked, positive, samples, selection, hist, first, last);
    const F = @Vector(n, f32);
    const U = @Vector(n, u32);
    const M = @Vector(n, u8);
    const UInt = @Int(.unsigned, n);
    const inf: F = @splat(std.math.inf(f32));
    const sign_vec: U = @splat(sign);
    const mask_vec: U = @splat(mask);
    const prefix0: U = @splat(prefix[0]);
    const prefix1: U = @splat(prefix[1]);
    const shared = prefix[0] == prefix[1];
    for (first..last) |y| {
        const flags = if (masked) samples.mask.?.row(y) else {};
        const row = samples.depth.row(y);
        const row_end = row.len - row.len % n;
        var i: usize = 0;
        while (i < row_end) : (i += n) {
            const values: F = row[i..][0..n].*;
            const raw: U = @bitCast(values);
            const canonical = @select(u32, values == @as(F, @splat(0)), @as(U, @splat(0)), raw);
            const keys = @select(u32, canonical & sign_vec != @as(U, @splat(0)), ~canonical, canonical ^ sign_vec);
            var valid = @abs(values) < inf;
            if (positive) valid = valid & (values > @as(F, @splat(0)));
            if (masked) valid = valid & (@as(M, flags[i..][0..n].*) != @as(M, @splat(0)));
            var matches = valid & ((keys & mask_vec) == prefix0);
            if (!shared) matches = matches | (valid & ((keys & mask_vec) == prefix1));
            var lanes: UInt = @bitCast(matches);
            while (lanes != 0) {
                const lane: usize = @intCast(@ctz(lanes));
                const k = key(row[i + lane]);
                const bin: u8 = @truncate(k >> shift);
                if (k & mask == prefix[0]) hist[0][bin] += 1 else if (k & mask == prefix[1]) hist[1][bin] += 1;
                lanes &= lanes - 1;
            }
        }
        for (row_end..row.len) |x| {
            const v = row[x];
            if (masked and flags[x] == 0) continue;
            if (!std.math.isFinite(v) or (positive and v <= 0)) continue;
            const k = key(v);
            const bin: u8 = @truncate(k >> shift);
            if (k & mask == prefix[0]) {
                hist[0][bin] += 1;
            } else if (k & mask == prefix[1]) {
                hist[1][bin] += 1;
            }
        }
    }
}

fn countRowsScalar(comptime masked: bool, comptime positive: bool, samples: Samples, selection: Selection, hist: *Histogram, first: usize, last: usize) void {
    const prefix = selection.prefix;
    const mask = selection.mask;
    const shift = selection.shift;
    for (first..last) |y| {
        const flags = if (masked) samples.mask.?.row(y) else {};
        for (samples.depth.row(y), 0..) |v, x| {
            if (masked and flags[x] == 0) continue;
            if (!std.math.isFinite(v) or (positive and v <= 0)) continue;
            const k = key(v);
            const bin: u8 = @truncate(k >> shift);
            if (k & mask == prefix[0]) {
                hist[0][bin] += 1;
            } else if (k & mask == prefix[1]) {
                hist[1][bin] += 1;
            }
        }
    }
}

fn selectPairRadix16(samples: Samples, ranks: [2]usize) ![2]f32 {
    // One shared 16-bit table removes a whole image pass. Keep its 256 KiB
    // wasm32 / 512 KiB 64-bit footprint off caller and worker stacks.
    const wide_hist = try std.heap.page_allocator.alloc(usize, 65536);
    defer std.heap.page_allocator.free(wide_hist);
    @memset(wide_hist, 0);
    countHigh16(samples, wide_hist);

    var selection = Selection{ .residual = ranks };
    selection.narrowWide(wide_hist);
    var hist: Histogram = undefined;
    while (true) {
        hist = std.mem.zeroes(Histogram);
        count(samples, selection, &hist, 0, samples.depth.height);
        if (selection.narrow(&hist)) return selection.bounds();
    }
}

fn countHigh16(samples: Samples, hist: []usize) void {
    switch (samples.mask != null) {
        inline else => |masked| switch (samples.positive) {
            inline else => |positive| countHigh16Rows(masked, positive, samples, hist),
        },
    }
}

fn countHigh16Rows(comptime masked: bool, comptime positive: bool, samples: Samples, hist: []usize) void {
    const n = std.simd.suggestVectorLength(f32) orelse 1;
    const F = @Vector(n, f32);
    const M = @Vector(n, u8);
    const UInt = @Int(.unsigned, n);
    const inf: F = @splat(std.math.inf(f32));
    for (0..samples.depth.height) |y| {
        const row = samples.depth.row(y);
        const flags = if (masked) samples.mask.?.row(y) else {};
        const row_end = row.len - row.len % n;
        var i: usize = 0;
        while (i < row_end) : (i += n) {
            const values: F = row[i..][0..n].*;
            var valid = @abs(values) < inf;
            if (positive) valid = valid & (values > @as(F, @splat(0)));
            if (masked) valid = valid & (@as(M, flags[i..][0..n].*) != @as(M, @splat(0)));
            var lanes: UInt = @bitCast(valid);
            while (lanes != 0) {
                const lane: usize = @intCast(@ctz(lanes));
                const bin: u16 = @truncate(key(row[i + lane]) >> 16);
                hist[bin] += 1;
                lanes &= lanes - 1;
            }
        }
        for (row_end..row.len) |x| {
            const v = row[x];
            if (masked and flags[x] == 0) continue;
            if (!std.math.isFinite(v) or (positive and v <= 0)) continue;
            const bin: u16 = @truncate(key(v) >> 16);
            hist[bin] += 1;
        }
    }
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

test "fits do not depend on how the rows are divided" {
    const t = std.testing;
    const width = 512;
    const height = 300;
    const stride = 517;
    const values = try t.allocator.alloc(f32, stride * height);
    defer t.allocator.free(values);
    const flags = try t.allocator.alloc(u8, stride * height);
    defer t.allocator.free(flags);
    var rng = std.Random.DefaultPrng.init(0x51a7);
    for (values, flags) |*v, *flag| {
        const bits = rng.random().int(u32);
        v.* = @floatFromInt(@as(i16, @bitCast(@as(u16, @truncate(bits)))));
        flag.* = @intFromBool(bits >> 16 & 7 != 0);
    }
    const depth = color.Depth{ .data = values, .width = width, .height = height, .stride = stride };
    const ranges = [_]Range{
        .min_max,
        .{ .fixed = .{ .near = 1, .far = 2 } },
        .{ .percentile = .{ .low = 0.01, .high = 0.99 } },
        .{ .percentile = .{ .low = 0.5, .high = 0.500001 } },
    };
    var parts: [7]Fitting.Part = undefined;
    const wide = try t.allocator.create(Fitting.Wide);
    defer t.allocator.destroy(wide);
    for ([_]?color.Mask{ null, .{ .data = flags, .width = width, .height = height, .stride = stride } }) |mask| {
        for (ranges) |range| for ([_]color.Transfer{ .linear, .log_depth }) |transfer| {
            const expected = try fitWithTransfer(depth, mask, range, transfer);
            try t.expectEqualDeep(expected, try fitParallelWithTransfer(t.io, 6, depth, mask, range, transfer));
            // Parts of different sizes, one of them empty.
            var fitting = try Fitting.init(depth, mask, range, transfer);
            while (fitting.result == null) {
                const ends = [_]usize{ 0, 1, 40, 40, 90, 200, 299, height };
                for (&parts, ends[0..7], ends[1..]) |*part, first, end| fitting.scan(part, first, end);
                try fitting.advance(&parts);
            }
            try t.expectEqualDeep(expected, fitting.result.?);
            fitting = try Fitting.init(depth, mask, range, transfer);
            fitting.wide = wide;
            while (fitting.result == null) {
                fitting.scan(&parts[0], 0, height);
                try fitting.advance(parts[0..1]);
            }
            try t.expectEqualDeep(expected, fitting.result.?);
        };
    }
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
        var selection = Selection{ .residual = .{ i, j } };
        while (true) {
            var hist = std.mem.zeroes(Histogram);
            count(samples, selection, &hist, 0, 1);
            if (selection.narrow(&hist)) break;
        }
        try t.expectEqual([2]f32{ sorted[i], sorted[j] }, selection.bounds());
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
                const actual = summarize(it, 0, 3);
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
