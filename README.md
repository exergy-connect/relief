# relief

Relief is a Zig library for visualizing depth and a research project in
training-free surface reconstruction. The current API colorizes an existing
depth field. The [recoverability atlas](docs/recoverability-atlas.md) measures
which signed surface details survive a simulated single exposure.

![A sunset sailboat, its Inlet depth map and grayscale depth map](docs/sailboat.png)

The example generates a lake scene and its depth together. The sun and
reflections change the illustration without adding bumps to the water.
The mast, sails and rigging have their own depth. Inlet maps near to red
and far to blue. Grayscale runs from black to white.

## Run the preview

With Zig 0.16 or 0.17 in the repository root, run

```sh
zig build test
zig build preview
```

Open the PPM files in `zig-out/`. The example writes the original scene,
nine preset maps, three custom maps, six transfer studies and their legends. Inlet retains
`legend.ppm`. Other legends use `<name>-legend.ppm`. The example checks the
depth buffer after rendering and verifies a partial redraw against a full
render. See [the example](examples/preview.zig).

## Compare palettes

![Nine built-in palettes and three Ember interpolation variants](docs/palettes.png)

All maps use the same bounds. Each strip runs from near on the left to far
on the right. The final row uses identical Ember stops in three color spaces.
Compare the distant ridges and the transition from the hull to the water.

Use `color.Palette.init` with `.inlet`, `.grayscale`, `.turbo`, `.jet`,
`.spectral`, `.viridis`, `.magma`, `.inferno` or `.plasma`.
Jet uses triangular RGB lobes centered at 0.75, 0.5 and 0.25 with channel
value clamp(1.5 − 4 × distance, 0, 1). Spectral interpolates the 11-class
ColorBrewer scale. Named ramps interpolate encoded sRGB samples.
[Table sources, versions and licenses](src/color/data/README.md) ship
with the package. There are no runtime downloads.

## Colorize a depth plane

Import the package module `relief`. For a contiguous 2 × 2 input, the entire
render path can use caller storage.

```zig
const color = @import("relief").color;

pub fn example() ![4]color.Pixel {
    const palette = color.Palette.init(.inlet);
    var pixels: [4]color.Pixel = undefined;
    try color.renderInto(
        .{ .data = &.{ 0, 0.25, 0.5, 1 }, .width = 2, .height = 2, .stride = 2 },
        null,
        .{ .data = &pixels, .width = 2, .height = 2, .stride = 2 },
        .{ .near = 0, .far = 1 },
        &palette,
    );
    return pixels;
}
```

The [renderer](src/color.zig) writes straight-alpha sRGB RGBA8. Pass an
optional byte mask as the second argument. Zero mask entries and nonfinite
depths become transparent black unless `.invalid` is set on the mapping.
Use finite, increasing bounds in depth units and set `.reverse = true` to
reverse the palette. Compare frames using the same bounds.

Strides count elements. Source and destination memory must be disjoint.
Reuse the palette and mapping across calls. For a dirty rectangle, pass
matching `.subview(rect)` results for depth, target and any mask.

## Interactive rendering

Use `renderInto` for brush rectangles. For large redraws, pass the host's
Zig I/O runtime and a maximum task count including the caller.

```zig
try color.renderParallel(io, 6, depth, mask, target, mapping, &palette);
```

The call waits for all row partitions. Small views stay serial. Keep the
mapping fixed during a stroke and discard a canceled frame. The existing
single-threaded API uses vector kernels automatically on supported targets.

Run `zig build bench -Doptimize=ReleaseFast` for CSV measurements on stderr.
See [timings, verification and integration notes](docs/performance.md).

## Custom ramps

```zig
const ember = try color.Palette.custom(&.{
    .{ .position = 0, .rgb = .{ 27, 15, 61 } },
    .{ .position = 0.36, .rgb = .{ 226, 60, 93 } },
    .{ .position = 0.72, .rgb = .{ 255, 219, 133 } },
    .{ .position = 1, .rgb = .{ 21, 46, 96 } },
}, .oklab);
```

Provide at least two sRGB byte triples at strictly increasing finite positions
from exactly 0 to 1. Choose `.srgb`, `.linear_rgb` or `.oklab`. Conversion
clips out-of-gamut components in linear RGB before encoding. Construction
returns `error.InvalidStops` for malformed ramps. Each palette owns 4,096
RGB8 entries (12 KiB) and retains no reference to its stops. Reuse it by
pointer. Very narrow stop intervals can fall between lookup entries.

## Fit once and reuse

```zig
const fitted = try color.fit(depth, mask, .{ .percentile = .{ .low = 0.01, .high = 0.99 } });
try color.renderInto(depth, mask, target, fitted.mapping, &palette);
const clipped = try fitted.clipping(depth, mask);
```

Choose `.min_max`, `.{ .fixed = .{ .near = 0, .far = 1 } }` or percentiles.
Automatic fitting ignores masked and nonfinite values, returns `NoValidSamples`
when none remain and records valid count and extrema in `stats`. Fixed ranges
skip the scan. A constant field maps to the midpoint. Collapsed percentile
bounds on a varying field fall back to the full range and set `fell_back`.

Percentiles use zero-based rank floor(p × (count − 1)). After the statistics
pass, four radix passes select both ranks with two 256-entry counters
(4 KiB total on 64-bit targets). The input stays in place. Reuse the mapping
for dirty regions and fitting comparisons. Request clipping counts separately.

`color.fitParallel(io, max_tasks, depth, mask, range)` gives the same result
with parallel scans. A host with its own scheduler can use `color.Fitting`:

```zig
var fitting = try color.Fitting.init(depth, mask, range, .linear);
while (fitting.result == null) {
    // Scan every row once, on as many threads as there are parts.
    fitting.scan(&parts[0], 0, middle);
    fitting.scan(&parts[1], middle, depth.height);
    try fitting.advance(&parts);
}
```

With a single part, set `fitting.wide` to a `color.Fitting.Wide` before the
first scan: percentiles then need one scan less.

## Depth transfers

![Sailboat with six different transfers and the Inlet palette](docs/transfers.png)

Every panel uses the same synthetic scene with depth rescaled to 1–9 by
`d = 1 + 8*z`. These are illustrative units. The strips show the color
assigned to uniformly spaced distances. The custom curve spends 60% of
the palette on the last 13% of depth, separating distant mountain layers.
Inverse depth spends half on the first 10%, emphasizing nearby water.
Changing the transfer preserves all source samples.

| Transfer | Result |
|---|---|
| `.linear` | Uniform progression between bounds. Default for `fit`. |
| `.{ .gamma = 2 }` | Raise normalized depth to a finite positive exponent. |
| `.log_depth` | Equal ratios of positive distances span equal intervals. |
| `.inverse_depth` | Map reciprocal depth to near = 0 and far = 1. |
| `.{ .custom = &points }` | Interpolate a piecewise linear curve with optional plateaus. |
| `color.equalize` | Fit the cumulative distribution of the visible samples. |

Use `fitWithTransfer` when fitting a range. For log and inverse modes, it
excludes nonpositive depths in every pass, including clipping diagnostics.
Rendering writes the invalid pixel for those samples. These two modes
require positive linear distances. Avoid applying them to signed heights
or fields already expressed as log depth. A fixed range can also set
`Mapping.transfer` directly.

```zig
const logarithmic = try color.fitWithTransfer(depth, mask, .min_max, .log_depth);
try color.renderInto(depth, mask, target, logarithmic.mapping, &palette);

const points = [_]color.Point{
    .{ .x = 0, .y = 0 }, .{ .x = 0.58, .y = 0.23 },
    .{ .x = 0.87, .y = 0.40 }, .{ .x = 1, .y = 1 },
};
const curve = try color.fitWithTransfer(depth, mask, .min_max, .{ .custom = &points });
try color.renderInto(depth, mask, target, curve.mapping, &palette);

var storage: color.Cdf = undefined;
const equalized = try color.equalize(depth, mask, .min_max, &storage);
try color.renderInto(depth, mask, target, equalized.mapping, &palette);
```

Custom points must run from (0,0) to (1,1) with strictly increasing x and
nondecreasing y. The mapping borrows the points or the caller's CDF.
Keep that memory alive and unchanged across all renders. Refit only when
the entire preview can be redrawn. Use separate storage for in-flight frames.

Equalization clamps samples to the fitted bounds and accumulates 4,096 bins.
The first occupied cumulative count is subtracted before normalization.
A single occupied bin falls back to linear. An automatically fitted constant
always uses the midpoint. Empty valid input cannot produce a CDF.
Reversal follows the transfer. Call `mapping.validate()` before standalone
legend sampling through `palette.sample(mapping, depthValue)`.
The shared [preview](examples/preview.zig) writes `transfer-*.ppm` files.

## Shaded video

`relief.shade.apply` shades a colored picture in place from its depths:
directional light, and shadows cast along the light up to `reach` pixels. Any
rectangle shades to the same bytes as the whole frame. `shade.factorsInto` stores each
pixel's brightness instead, and `shade.applyFactors` shades a picture colored
with any mapping to the same bytes.

`relief.video.Video` processes depth video with key frames. A key frame fits
the range, colors and shades everything. Frames in between keep that range and
redraw only the tiles whose output can change, so each frame matches a full
render with the same mapping. Keep the target between frames. See
[the relief-video benchmark](bench/video/README.md).

## Reconstruction research

**How much detail survives in one image?** A shallow ridge can leave measurable
contrast even when its height is a fraction of a pixel pitch. Rotate the light
and the same ridge can become indistinguishable from a groove. Allow arbitrary
paint and a flat sheet can reproduce both images individually. Resolution alone
cannot answer the question.

Generate the **[recoverability atlas](docs/recoverability-atlas.md)** with Zig 0.16 or 0.17.
Open the printed HTML path to inspect individual trials, switch estimators
and download a case for replay. The report works offline.

```sh
zig build synthetic -Doptimize=ReleaseFast -- --suite atlas --seed 41
```

![Success by illumination angle and period with a trial profile](docs/atlas.png)

The [2D crossed-wave atlas](docs/crossed-waves.md) tests overlapping
frequencies and orientations. Run `zig build crossed -Doptimize=ReleaseFast -- --seed 41`
to compare the same ripple alone and under a stronger wave.
[Joint nonlinear refinement](docs/joint-refinement.md) recovers signed
waves at 90° by fitting the interactions between overlapping gradients.
At 40×, 105 of 143 tested configurations pass with seed 41.
[Nonlinear harmonic cancellation](docs/crossed-waves.md#nonlinear-harmonic-cancellation)
raises the 40×, 45° result from zero to 104 passing cells out of 143.

[Atlas III · Surface complexity](docs/complexity.md) compares two, three
and four waves with matched noise and phases. Try
`zig build complexity -Doptimize=ReleaseFast -- --seed 41` to see when
another wave helps identify the original target, even at fixed RMS slope.

[Atlas IV · Predicting recovery](docs/fisher.md) adds Fisher information,
opposite-sign separation and forecast validation to the same command.
Use `--seed 43` to reproduce the published prediction map.

[Atlas V · Image-only confidence](docs/confidence.md) tests whether a
single calibrated tile can tell us when to trust its tallest recovered wave.
Run `zig build confidence -Doptimize=ReleaseFast -- --seed 46` for the
interactive maps, reliability diagrams and coverage curves.

- [Reconstruction implementation plan](docs/reconstruction-plan.md) sequences the numerical engine and its review gates.
- [Synthetic ground-truth suite](docs/synthetic-benchmark.md) defines the first milestone, controls and resolution sweep.
- [Evidence and literature](docs/evidence.md) examines what published results establish.
- [Mathematical specification](docs/specification.md) defines the inverse problem, gauges, solver and outputs.
- [Experiment and evaluation protocol](docs/evaluation.md) quantifies a controlled case and defines tests for real recovery.
- [False-color implementation plan](docs/colorization-plan.md) covers the Zig API, palette design, interactive updates and verification.

## Reproduce the first experiment

With Zig 0.16 or 0.17, from the repository root run

```sh
zig test experiments/corrugation.zig
```

The test renders a periodic profile with exact diffuse shading, filters it,
then estimates signed amplitude with a linear inverse. It checks two distinct
ambiguities and reports the predicted standard deviation under independent
sensor noise. No assets, weights or third-party packages are required.

For a period of eight samples and true amplitude 0.05 in pixel-pitch units,
the favorable case gives an expected estimate of 0.049971 and a noise standard
deviation of 0.001820. This is a known-pattern measurement over 256 samples.
It establishes neither subpixel lateral resolution nor accuracy on photographs.
