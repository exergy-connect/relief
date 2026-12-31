# relief

Relief is a Zig library for visualizing depth and a research project in
training-free surface reconstruction. On main, the Zig API colorizes depth, computes
orthographic normals, integrates measured normals and reconstructs
relief from calibrated diffuse intensities and optional sparse anchors. The [recoverability atlas](docs/recoverability-atlas.md) measures
which signed surface details survive a simulated single exposure.

![A sunset sailboat, its Inlet depth map and grayscale depth map](docs/sailboat.png)

The example generates a lake scene and its depth together. The sun and
reflections change the illustration without adding bumps to the water.
The mast, sails and rigging have their own depth. Inlet maps near to red
and far to blue. Grayscale runs from black to white.

## PNG and JPEG command line

Run a single photo without installing ComfyUI. Build the shared library with
Zig 0.16.0. Use Python 3.10+ with Pillow, NumPy and PyTorch (CPU is fine).
Fusion also needs SciPy. The CLI calls the same non-neural solvers as the nodes.

```sh
zig build comfy -Doptimize=ReleaseFast
python3 relief_photo.py library.jpg out/natural
python3 relief_photo.py library.jpg out/joint --mode joint
python3 relief_photo.py library.jpg out/scene --mode scene --max-side 1024
python3 relief_photo.py bust.png out/portrait --mode portrait
python3 relief_photo.py library.jpg out/fusion --mode fusion --max-side 1024
python3 relief_photo.py bust.png out/fusion-bust --mode fusion --geometry portrait
```

Use a new or empty output directory per run. Inputs follow EXIF orientation,
use sRGB and ignore alpha. The default long side is at most 512 pixels.
Natural, Scene and Portrait accept a maximum of 2048. Fusion requires the
resized dimensions to be between 48 and 1024. Outputs are 8-bit display PNGs.
Natural writes white-raised local depth, normals, confidence and a spectral
preview. Scene and Portrait write white-near depth, a spectral preview and a
region prior or subject mask. Fusion writes split and matched maps in both
encodings plus geometry and support. Status and warnings go to the terminal.

Experimental `--mode joint` needs SciPy and OpenCV (opencv-python-headless).
It exports joint, protected, single-scale, surface-only and bounded fits with matching
spectral PNGs. Use an input at least 512 pixels on its long side and at least
48 on the short side after resizing to 512. The protected fit preserves
surface boundaries, including mistakes in the supplied estimates.

The [boundary experiment G5](docs/persistent-boundaries.md) adds `bounded.png`
and `bounded_spectral.png` to that command. It uses the single-scale order,
restores local jumps at recurring boundaries and limits steep changes elsewhere.

[G6–G9](docs/owner-encoding.md) add local surface matching and a direction check
in `owned.png` and `owned_spectral.png`. For a depth conditioner, compare
`bounded_luma.png` and `owned_luma.png`. Their spectral colors preserve
the brightness of their respective monochrome maps to half an 8-bit level.

[G10–G13](docs/plane-evidence.md) test whether another viewpoint can distinguish
a print from a three-dimensional scene and how spectral strength affects generation.

[G14–G17](docs/local-plane.md) recover local protrusions on a print with
registered views and test folded surfaces in physical stereo.

[G18–G21](docs/active-view.md) choose camera motion from a reference patch
and test when the observed texture can distinguish relief from a flat print.

[G22–G25](docs/transfer.md) test persistent uncertainty, camera travel and
single-photo controls with matched monochrome and spectral generations.

[G26–G29](docs/channels.md) separate visible boundaries from depth stability
and compare ways to preserve the skyline in diffusion controls.

[G30–G33](docs/skyline.md) track the mountain outline across exposure changes
and measure how closely diffusion preserves its placement.

[Geometry experiments G1–G4](docs/geometry-lab.md) compare the shipped paths
with experimental surface fits and multiscale ordering.

## ComfyUI

Build with Zig 0.16 or 0.17 for the machine running ComfyUI. Relief runs on the CPU
with NumPy and PyTorch. [Experimental Fusion](docs/fixed-diffusion.md) also
uses SciPy and includes a [paired ControlNet workflow](comfy/experimental.json).

```sh
zig build comfy -Doptimize=ReleaseFast
python3 comfy/test_node.py
cp -R zig-out/ComfyUI-Relief /path/to/ComfyUI/custom_nodes/
```

Start or restart ComfyUI.

### Photographs and artwork

The [diffusion conditioning roadmap](docs/scene-roadmap.md) lays out how to test
monochrome and colored depth against source geometry and generated images.

For mixed scenes try the experimental [Scene Ordering solver](docs/scene.md)
and [workflow](comfy/scene.json). It exposes the vertical prior separately.
The optional [Automatic Architecture workflow](comfy/architecture.json) tests
converging planes without a supplied mask.
[Bidirectional boundary transport](docs/boundary-transport.md) is an opt-in experiment in the ownership node.
See the [ownership research notebook](docs/ownership-experiments.md) for competing hierarchies and the placement experiment.

[Surface Ownership](docs/ownership.md) compares connected surface fits in a
[separate workflow](comfy/ownership.json).
[Joint lighting and depth](docs/joint.md) adds optional shading evidence to the same solver.

For a single subject against a smooth backdrop, try the experimental
[Portrait Depth solver](docs/portrait-depth.md) and its [ComfyUI workflow](comfy/portrait.json).
For matte subjects, [Multiscale refinement](docs/multiscale.md) adds lighting selection
and local detail after surface ownership in a [dedicated workflow](comfy/multiscale.json).
Try the opt-in [frequency-separated workflow](comfy/bands.json) for [B3 with a separate fine-detail pass](docs/bands.md).
Try the opt-in [material workflow](comfy/material.json) for [foreground repair and periodic reflectance suppression](docs/material.md).
The [artist guidance experiments](docs/guidance.md) add native sparse depth edits, ordinal constraints, diagnostics and an offline WebAssembly viewer.
[Head Pose](docs/pose.md) adds optional pose-conditioned reconstruction with a private template bank.

Use **Relief • Natural Image**. Load [the natural workflow](comfy/natural.json),
select your own RGB image in Load Image and run. The three Save Image nodes
write depth, normals and confidence under `Relief/`. The original workflow
keeps its existing ports and solver.

- Start with **sRGB**, **auto**, convexity **0.65**, radius **16** and max
  side **512**. Compare **auto flipped** if ridges appear recessed.
  **Manual** uses the specified azimuth clockwise from image right.
- Increase **radius** to include broader forms. The solver uses powers
  of two through the chosen radius or half the shorter side.
  **Convexity** sets the maximum influence of a local bright-is-raised
  prior. Set it to zero for the directional estimate alone.
- **Depth** is local relief. White is raised and midgray is the reference.
  **Normals** come from the unclipped relief. **Confidence** measures
  directional support conditional on the assumed lighting sign. Even a
  bright confidence map can accompany globally inverted relief.
- **Status** lists the selected azimuth, mean linear luminance and axis
  anisotropy per image. Low anisotropy means the inferred axis is weak.

See [the model and limitations](docs/natural.md). This path estimates
surface detail. It cannot place separate objects in scene depth order.

### Calibrated shading

Load [the example graph](comfy/workflow.json)
and upload [the calibrated waves](comfy/relief-waves.png) in Load Image.
The example uses a light from the right at 60° from the camera.
For your own graph, search for **Relief • Shape from Shading**.

- Use **sRGB** for ordinary PNGs or **linear** for linear RGB. The node
  converts to linear luminance and area-downsamples to fit **max_side**.
  All three images have the resulting resolution.
- **Azimuth** increases clockwise from image right. −90° is above.
  **Tilt** measures the angle away from the viewing direction.
  **Smoothing** penalizes slope (η). **Steps** caps the outer iterations
  with up to 50 inner iterations each.
- **Depth** maps the nearest point to white and the farthest to black
  independently per frame. Flat depth is midgray. **Normals** encode
  right, up and toward the viewer as RGB mapped from [−1, 1] to [0, 1].
  **Absolute error** is the unsigned linear luminance residual. Inspect it
  before 8-bit export to retain small differences.
- **Status** lists one result per frame. An iteration limit or stall
  returns the last accepted estimate.

This fits an orthographic, unit-albedo diffuse surface with no ambient
light, starting flat. A low residual measures agreement with that model.
Paint, shadows and highlights can appear as geometry, and a single
exposure cannot establish unique or metric depth.

### Portrait conditioning research

The [Portrait v0.1 audit](docs/portrait.md) measures projected alignment
for 12,000 synthetic head views and tests a depth-preserving RGB input
adapter. It includes no trained checkpoint or dataset.

## Reconstruction on main

The [G4–G8 report](docs/dense.md) covers dense nonlinear fitting,
sparse depth refinement, blind hypotheses, pinhole geometry,
[real captures](docs/captures.md) and full-resolution timings. These
are experimental APIs. The release tag predates the reconstruction engine.

```sh
zig build dense -Doptimize=ReleaseFast -- examples/observation.json result.json
```

![Transverse recovery with and without independent depth anchors](docs/dense.png)

### Sampling geometry at 90°

The [sampling study](docs/sampling.md) compares fixed depth layouts,
a lower smoothing penalty and image-guided crest/trough measurements.
The unchanged G5 solver cleared 99% height R² in 200/200 clean synthetic
trials with 31 samples on a 32 × 32 tile. A separate experimental
initializer uses a doubled shading frequency to propose two signed fits.

```sh
python3 bench/reconstruction/sampling_report.py
zig build dense -Doptimize=ReleaseFast -- examples/transverse.json result.json
```

Open `zig-out/sampling.html` for the layout explorer and failure controls.

### Adaptive depth acquisition

The [adaptive atlas](docs/adaptive.md) compares sequential depth queries
with random and winding layouts as image noise increases. The Zig
selector scores competing surfaces and their local uncertainties.
At image σ = 0.03, four adaptive measurements recovered ≥99% of height
variance in all 150 synthetic three-wave trials. At higher noise the
winding layout won when depth could reopen the frequency search.

Run `python3 -s bench/reconstruction/adaptive_report.py` to explore
the recorded paths in `zig-out/adaptive.html`.

### Discovering surface components

The [discovery experiment](docs/discovery.md) starts flat, proposes
frequencies from shading residuals and prunes redundant components.
It recovered ≥99% height variance in all 60 previous fourth-wave failures.
Changing the fourth frequency exposed failures at higher noise, especially
for a second transverse wave. The library supplies the Zig projection and
point selector. The NumPy experiment handles model selection and fitting.

### Depth-driven hypothesis discovery

The [depth audit](docs/depth-discovery.md) reuses measured heights to
test whether the image search missed a wave. On the original sweep it
repaired 41 of 55 failures with no new depth, and all 55 within two
additional readings. The default policy repaired 97 of 100 failures on
fresh draws. A stricter three-reading policy repaired all 100 at higher
cost. Zig computes conditional evidence and selects sites. The NumPy
experiment fits the surfaces and manages the acquisition loop.

### Continuous frequencies

The [finite-window experiment](docs/continuous.md) fits real-valued
wavevectors using a Zig height and slope Jacobian kernel. With image
noise σ = 0.03, seven adaptive depths passed 59/60 fresh half-bin and
random-offset tiles at ≥99% height R². A wider search passed all 30
fresh half-bin cases with eight depths. The report includes an exact
integer-frequency approximation bound and separate stopping costs.

### Spatially varying frequencies

The [chirp experiment](docs/chirps.md) fits waves whose spacing and
direction change across the tile. At image σ = 0.02, the strongest
ridge bending passed from the image alone on 20 fresh surfaces. The
corresponding spacing change required ten adaptive depths to pass all
20. The Zig library evaluates quadratic phase, slopes and Jacobians.
The NumPy driver discovers components and runs the acquisition study.

### Localized geometry

The [localized atlas](docs/localized.md) tests whether a small ridge survives
inside a wider ripple. At image σ = 0.01 and a two-pixel Gaussian width,
19/20 development images passed the whole-tile test without depth. Only
one passed both the tile and feature tests. Eight adaptive readings brought
both scores to ≥99% on all 20. The report compares sampling rules and
checks fixed budgets on new surfaces.

### Linear baselines

`@import("relief").reconstruction` exposes weighted normal integration
and a linearized calibrated image solver. Both use caller-owned scratch
space and return convergence diagnostics. See [G2 recovery](docs/recovery.md)
for the API, assumptions and accuracy checks.

Run `zig build reconstruct -Doptimize=ReleaseFast` for the offline
comparison in `zig-out/recovery.html` and its trial data in
`zig-out/recovery.csv`. Run `zig build recover-cut -Doptimize=ReleaseFast`
for the surface with a hole and two independent offsets.

![True height, diffuse exposure and two recovered surfaces](docs/recovery.png)

### Local quadratic alternatives

Use `relief.reconstruction.patches` to fit local slopes and curvature
under calibrated diffuse lighting. Run `zig build patches -Doptimize=ReleaseFast`
for the interactive comparison in `zig-out/patches.html` and paired
trials in `zig-out/patches.json`. The [G3 results](docs/patches.md)
separate the contribution of the patch prior from stronger regularization.

![G3 comparison of a three-wave surface at 60 degrees](docs/patches.png)

## Geometry on main

`@import("relief").geometry` provides camera-facing normals, graph cuts,
matrix-free derivatives and component-wise height projection. These
primitives take known geometry. General image-to-depth inference remains
research work. The published 0.1.0 package predates this module.

Run `zig build geometry` and open `zig-out/geometry.html` offline. Toggle
the cut to see how crossing a depth discontinuity changes the lighting.
See [G1 geometry](docs/geometry.md) for the API, conventions and tests.

![A three-wave height field with a hole, its normals and a relit view](docs/geometry.png)

## Use Relief 0.1.0

Unpack the source archive and run `zig build test` with Zig 0.16 or 0.17.
To use Relief in another project, place the extracted directory at
`vendor/relief` inside that project. Add the following entry under
`.dependencies` in its `build.zig.zon`.

```zig
.relief = .{ .path = "vendor/relief" },
```

In your build function, add the module to the consuming compile step.
Here `exe` is the executable, and `target` and `optimize` are its build options.

```zig
const relief = b.dependency("relief", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("relief", relief.module("relief"));
```

See the [release notes](docs/release-0.1.0.md) for research tools,
experimental results and limitations.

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

## Colorize a saved 8-bit depth map

Pass decoded grayscale bytes as a `color.ByteDepth` with the same view and
mask rules as above. For a white-near PNG, use normalized distance bounds.

```zig
const mapping = color.Mapping{ .near = 0, .far = 1 };
const palette = color.Palette.init(.spectral);
try color.renderBytesInto(bytes, mask, target, .white_near, mapping, &palette);
```

For repeated frames or tiles, compile once and share the immutable table.

```zig
const table = try color.ByteTable.init(.white_near, mapping, &palette);
try table.renderInto(bytes, mask, target);
```

For code `q`, `.white_near` uses `f32(255 - q) / 255` and `.black_near`
uses `f32(q) / 255`. Palette reversal remains independent. The table owns
256 RGBA pixels and the masked-out color. Rebuild it when the encoding,
bounds, constant mode, transfer (including curve points or histogram),
reversal, invalid color or palette changes. Changing the mask alone is fine.

Use `renderInto` or `renderParallel` directly for full-precision depths.
Converting those samples to bytes loses information. See the
[byte lookup measurements](docs/performance.md#saved-8-bit-depth-maps).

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

`color.fitWide(depth, mask, range, transfer, wide)` spares percentiles one scan. It
needs a `color.Fitting.Wide`, 512 KiB on 64-bit targets, which can be used again.
With `Fitting` and a single part, set `fitting.wide` to one before the first scan.
No fit allocates memory.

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

[Project Looking Glass](docs/looking-glass.md) compares classical operators with individual attention heads in Depth Anything V2 Small.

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

[Atlas VI · Competing hypotheses](docs/competing.md) compares alternate
wave configurations on the same tiles and tracks corrected, withheld and
newly introduced errors. Append `--compete` to the Atlas V command.

[Atlas VII · Signed geometry](docs/signed.md) revisits the two possible
signs of the dominant wave. Compare corrections with abstentions using
`zig build confidence -Doptimize=ReleaseFast -- --seed 46 --signed`.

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

## Community

[Ask a question or share an experiment](https://github.com/LynnColeArt/relief/discussions)
or [open an issue](https://github.com/LynnColeArt/relief/issues/new/choose).
**Every pull request must reference a Relief issue.** See the
[contribution guide](CONTRIBUTING.md) and [code of conduct](CODE_OF_CONDUCT.md).
For sensitive reports, follow the
[security policy](SECURITY.md).

## License

Relief is available under the [MIT License](LICENSE), including version
0.1.0. The vendored palette data retains its [third-party licenses and
notices](src/color/data/README.md).
