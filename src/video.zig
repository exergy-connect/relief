//! Shaded depth video with key frames.
//!
//! A key frame fits the depth range and colors and shades the whole picture.
//! The frames after it keep that range, which also keeps colors from
//! flickering, and redraw only the tiles whose output can have changed: tiles
//! with any changed depth, grown by the normals' one pixel and the reach of
//! cast shadows. Every frame matches a full render with the same mapping
//! exactly. A new key frame starts after `key_interval` frames, when too many
//! tiles would be redrawn, or when too many changed depths fall outside the
//! range.
//!
//! The caller keeps the target between frames: it holds the last picture.
//! Everything runs on the calling thread with storage allocated in `init`.
const std = @import("std");
const color = @import("color.zig");
const shade = @import("shade.zig");

pub const Options = struct {
    /// Tile side in pixels.
    tile: usize = 32,
    /// Frames from one key frame to the next. 1 makes every frame a key frame.
    key_interval: u32 = 30,
    /// Start a key frame when more than this share of tiles would be redrawn.
    max_redrawn: f32 = 0.6,
    /// Start a key frame when changed depths outside the range exceed this
    /// share of all pixels.
    max_clipped: f32 = 0.02,
    /// Keep shading between frames, so key frames recolor everything but
    /// reshade only tiles whose depths can have changed. False reshades every
    /// tile of a key frame, as a plain full render does.
    cache_shading: bool = true,
    range: color.Range = .{ .percentile = .{ .low = 0.01, .high = 0.99 } },
    transfer: color.Transfer = .linear,
};

pub const Reason = enum { first, interval, redrawn, clipped, none, forced };

pub const Frame = struct {
    key: bool,
    reason: Reason,
    /// Tiles whose shading was worked out again. Key frames recolor every
    /// tile but reshade only those whose depths can have changed.
    drawn: usize,
    tiles: usize,
};

pub const Video = struct {
    allocator: std.mem.Allocator,
    width: usize,
    height: usize,
    columns: usize,
    rows: usize,
    options: Options,
    light: shade.Light,
    palette: *const color.Palette,
    previous: []f32,
    changed: []bool,
    dirty: []bool,
    factors: []f32,
    /// Spares each key frame a scan of the depths; only percentiles use it.
    wide: ?*color.Fitting.Wide,
    mapping: color.Mapping = .{ .near = 0, .far = 1 },
    since_key: u32 = 0,
    started: bool = false,
    force: bool = false,

    pub fn init(allocator: std.mem.Allocator, width: usize, height: usize, palette: *const color.Palette, light: shade.Light, options: Options) !Video {
        if (width == 0 or height == 0 or options.tile == 0 or options.key_interval == 0) return error.InvalidOptions;
        try light.validate();
        const count = try std.math.mul(usize, width, height);
        const columns = (width + options.tile - 1) / options.tile;
        const rows = (height + options.tile - 1) / options.tile;
        const previous = try allocator.alloc(f32, count);
        errdefer allocator.free(previous);
        const changed = try allocator.alloc(bool, columns * rows);
        errdefer allocator.free(changed);
        const dirty = try allocator.alloc(bool, columns * rows);
        errdefer allocator.free(dirty);
        const factors = try allocator.alloc(f32, count);
        errdefer allocator.free(factors);
        const wide = if (options.range == .percentile) try allocator.create(color.Fitting.Wide) else null;
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .columns = columns,
            .rows = rows,
            .options = options,
            .light = light,
            .palette = palette,
            .previous = previous,
            .changed = changed,
            .dirty = dirty,
            .factors = factors,
            .wide = wide,
        };
    }

    pub fn deinit(self: *Video) void {
        self.allocator.free(self.previous);
        self.allocator.free(self.changed);
        self.allocator.free(self.dirty);
        self.allocator.free(self.factors);
        if (self.wide) |wide| self.allocator.destroy(wide);
        self.* = undefined;
    }

    /// Make the next frame a key frame, for example after a known scene cut.
    pub fn keyNext(self: *Video) void {
        self.force = true;
    }

    /// Process one frame into `target`, which must still hold the last one.
    pub fn frame(self: *Video, depth: color.Depth, target: color.Target) !Frame {
        try depth.validate();
        try target.validate();
        if (depth.width != self.width or depth.height != self.height or
            target.width != self.width or target.height != self.height) return error.ShapeMismatch;
        const tiles = self.columns * self.rows;
        const first = !self.started;
        var reason: Reason = if (first) .first else if (self.force) .forced else if (self.since_key + 1 >= self.options.key_interval) .interval else .none;
        // Shading depends only on depths, so even a key frame reshades only
        // the tiles whose depths can have changed, unless that is unknown.
        var every = first;
        var drawn: usize = 0;
        if (!first) {
            const total: f32 = @floatFromInt(self.width * self.height);
            if (self.findChanges(depth)) |clipped| {
                if (reason == .none and @as(f32, @floatFromInt(clipped)) > self.options.max_clipped * total) reason = .clipped;
                drawn = self.grow();
                if (reason == .none and @as(f32, @floatFromInt(drawn)) > self.options.max_redrawn * @as(f32, @floatFromInt(tiles))) reason = .redrawn;
            } else {
                every = true;
                if (reason == .none) reason = .redrawn;
            }
        }
        const all = color.Rect{ .x = 0, .y = 0, .width = self.width, .height = self.height };
        const factors = shade.Factors{ .data = self.factors, .width = self.width, .height = self.height, .stride = self.width };
        if (reason != .none and !self.options.cache_shading) every = true;
        if (every) {
            drawn = tiles;
            try shade.factorsInto(depth, factors, self.light, all);
        }
        if (reason != .none) {
            const range = self.options.range;
            const transfer = self.options.transfer;
            const fit = if (self.wide) |wide|
                try color.fitWide(depth, null, range, transfer, wide)
            else
                try color.fitWithTransfer(depth, null, range, transfer);
            self.mapping = fit.mapping;
            if (!every) try self.redraw(depth, null, factors);
            try color.renderInto(depth, null, target, self.mapping, self.palette);
            try shade.applyFactors(target, factors, all);
        } else {
            try self.redraw(depth, target, factors);
        }
        if (every) {
            for (0..self.height) |y| @memcpy(self.previous[y * self.width ..][0..self.width], depth.row(y));
        } else for (0..self.rows) |ty| for (0..self.columns) |tx| {
            if (!self.changed[ty * self.columns + tx]) continue;
            const r = self.tileRect(tx, ty);
            for (r.y..r.y + r.height) |y| @memcpy(self.previous[y * self.width + r.x ..][0..r.width], depth.row(y)[r.x..][0..r.width]);
        };
        self.started = true;
        if (reason == .none) {
            self.since_key += 1;
        } else {
            self.force = false;
            self.since_key = 0;
        }
        return .{ .key = reason != .none, .reason = reason, .drawn = drawn, .tiles = tiles };
    }

    fn tileRect(self: *const Video, tx: usize, ty: usize) color.Rect {
        const t = self.options.tile;
        return .{ .x = tx * t, .y = ty * t, .width = @min(t, self.width - tx * t), .height = @min(t, self.height - ty * t) };
    }

    /// Mark tiles whose depths differ bit for bit from the last frame. Returns
    /// how many changed depths fall outside the current range, or null as soon
    /// as so many tiles changed that the frame must be a key frame anyway.
    fn findChanges(self: *Video, depth: color.Depth) ?usize {
        var clipped: usize = 0;
        var count: usize = 0;
        const most = self.options.max_redrawn * @as(f32, @floatFromInt(self.columns * self.rows));
        const near: f32 = @floatCast(self.mapping.near);
        const far: f32 = @floatCast(self.mapping.far);
        for (0..self.rows) |ty| for (0..self.columns) |tx| {
            const r = self.tileRect(tx, ty);
            var any = false;
            for (r.y..r.y + r.height) |y| {
                const now = depth.row(y)[r.x..][0..r.width];
                const before = self.previous[y * self.width + r.x ..][0..r.width];
                if (same(now, before)) continue;
                any = true;
                for (now, before) |a, b| {
                    if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b)) and !(a >= near and a <= far)) clipped += 1;
                }
            }
            self.changed[ty * self.columns + tx] = any;
            count += @intFromBool(any);
            if (@as(f32, @floatFromInt(count)) > most) return null;
        };
        return clipped;
    }

    fn same(a: []const f32, b: []const f32) bool {
        const V = @Vector(8, u32);
        var diff: V = @splat(0);
        var i: usize = 0;
        while (i + 8 <= a.len) : (i += 8) {
            const x: V = @bitCast(@as(@Vector(8, f32), a[i..][0..8].*));
            const y: V = @bitCast(@as(@Vector(8, f32), b[i..][0..8].*));
            diff |= x ^ y;
        }
        var rest: u32 = @reduce(.Or, diff);
        for (a[i..], b[i..]) |x, y| rest |= @as(u32, @bitCast(x)) ^ @as(u32, @bitCast(y));
        return rest == 0;
    }

    /// Grow changed tiles by the shading's spread. Returns the dirty count.
    fn grow(self: *Video) usize {
        @memset(self.dirty, false);
        const s = self.light.spread();
        const t = self.options.tile;
        var count: usize = 0;
        for (0..self.rows) |ty| for (0..self.columns) |tx| {
            if (!self.changed[ty * self.columns + tx]) continue;
            const r = self.tileRect(tx, ty);
            const x0 = (r.x -| s.left) / t;
            const x1 = @min(self.columns - 1, (r.x + r.width - 1 + s.right) / t);
            const y0 = (r.y -| s.up) / t;
            const y1 = @min(self.rows - 1, (r.y + r.height - 1 + s.down) / t);
            for (y0..y1 + 1) |y| for (x0..x1 + 1) |x| {
                const i = y * self.columns + x;
                count += @intFromBool(!self.dirty[i]);
                self.dirty[i] = true;
            };
        };
        return count;
    }

    /// Reshade dirty tiles, joining neighbors in a row into one rectangle, and
    /// with a target, color and shade them there.
    fn redraw(self: *Video, depth: color.Depth, target: ?color.Target, factors: shade.Factors) !void {
        const t = self.options.tile;
        for (0..self.rows) |ty| {
            var tx: usize = 0;
            while (tx < self.columns) {
                if (!self.dirty[ty * self.columns + tx]) {
                    tx += 1;
                    continue;
                }
                const first = tx;
                while (tx < self.columns and self.dirty[ty * self.columns + tx]) tx += 1;
                const top = self.tileRect(first, ty);
                const r = color.Rect{ .x = first * t, .y = top.y, .width = @min(self.width, tx * t) - first * t, .height = top.height };
                try shade.factorsInto(depth, factors, self.light, r);
                if (target) |out| {
                    try color.renderInto(try depth.subview(r), null, try out.subview(r), self.mapping, self.palette);
                    try shade.applyFactors(out, factors, r);
                }
            }
        }
    }
};

test "every frame matches a full render with the same mapping" {
    const t = std.testing;
    const w = 192;
    const h = 96;
    const alloc = t.allocator;
    var depths: [w * h]f32 = undefined;
    var got: [w * h]color.Pixel = undefined;
    var want: [w * h]color.Pixel = undefined;
    const palette = color.Palette.init(.inlet);
    const light = shade.Light{ .scale = 6, .reach = 20 };
    var video = try Video.init(alloc, w, h, &palette, light, .{ .tile = 16, .key_interval = 8, .max_clipped = 0.05 });
    defer video.deinit();
    const target = color.Target{ .data = &got, .width = w, .height = h, .stride = w };
    const check = color.Target{ .data = &want, .width = w, .height = h, .stride = w };
    var keys: usize = 0;
    var partial: usize = 0;
    for (0..20) |f| {
        const cx: f32 = @floatFromInt(10 + 4 * f);
        for (&depths, 0..) |*d, i| {
            const x: f32 = @floatFromInt(i % w);
            const y: f32 = @floatFromInt(i / w);
            const r2 = ((x - cx) * (x - cx) + (y - 30) * (y - 30)) / 64;
            d.* = 5 + @sin(x / 5) * @cos(y / 7) - if (r2 < 1) 2 * @sqrt(1 - r2) else 0;
        }
        const depth = color.Depth{ .data = &depths, .width = w, .height = h, .stride = w };
        const info = try video.frame(depth, target);
        if (info.key) keys += 1 else if (info.drawn < info.tiles) partial += 1;
        try color.renderInto(depth, null, check, video.mapping, &palette);
        try shade.apply(depth, check, light, .{ .x = 0, .y = 0, .width = w, .height = h });
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&want), std.mem.sliceAsBytes(&got));
    }
    try t.expectEqual(3, keys);
    try t.expect(partial > 10);
}

test "a key frame over unchanged depths reshades nothing" {
    const t = std.testing;
    var depths: [64]f32 = undefined;
    for (&depths, 0..) |*d, i| d.* = @floatFromInt(1 + i % 4);
    var pixels: [64]color.Pixel = undefined;
    const palette = color.Palette.init(.grayscale);
    var video = try Video.init(t.allocator, 8, 8, &palette, .{}, .{ .tile = 4, .key_interval = 2 });
    defer video.deinit();
    const depth = color.Depth{ .data = &depths, .width = 8, .height = 8, .stride = 8 };
    const target = color.Target{ .data = &pixels, .width = 8, .height = 8, .stride = 8 };
    _ = try video.frame(depth, target);
    _ = try video.frame(depth, target);
    const key = try video.frame(depth, target);
    try t.expect(key.key);
    try t.expectEqual(.interval, key.reason);
    try t.expectEqual(0, key.drawn);
}

test "an unchanged frame redraws nothing" {
    const t = std.testing;
    var depths: [64]f32 = undefined;
    for (&depths, 0..) |*d, i| d.* = @floatFromInt(1 + i % 4);
    var pixels: [64]color.Pixel = undefined;
    const palette = color.Palette.init(.grayscale);
    var video = try Video.init(t.allocator, 8, 8, &palette, .{}, .{ .tile = 4 });
    defer video.deinit();
    const depth = color.Depth{ .data = &depths, .width = 8, .height = 8, .stride = 8 };
    const target = color.Target{ .data = &pixels, .width = 8, .height = 8, .stride = 8 };
    try t.expect((try video.frame(depth, target)).key);
    const second = try video.frame(depth, target);
    try t.expect(!second.key);
    try t.expectEqual(0, second.drawn);
}
