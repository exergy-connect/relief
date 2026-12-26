# relief-video benchmark

This benchmark measures shaded depth video with key frames (`relief.video`),
compiled to WebAssembly, in a browser or in Node. It compares two modes on the
same 30-frame synthetic clips:

- **Full:** every frame fits the range, colors the whole picture and shades it,
  with cast shadows (`key_interval = 1`, `cache_shading = false`).
- **Key frames:** a key frame every 15 frames, or sooner when too much changes.
  Frames in between keep the key frame's range and redraw only the 32 × 32
  tiles whose output can change. Shading depends only on depths, so each
  pixel's brightness is kept between frames: a key frame recolors everything
  with its new range but reshades only the tiles whose depths can have
  changed. The `Redrawn` column counts those reshaded tiles.

Before it times a clip, it checks every key-frame-mode picture against a full
render and full shading with the same mapping. They must match byte for byte.

## Build and run

```sh
bench/video/build.sh
node bench/video/run.mjs            # 1920 × 1080; --size 4k for 3840 × 2160
python3 -m http.server 8765 --bind 127.0.0.1
```

For the browser, open `http://127.0.0.1:8765/bench/video/` and press **Run
benchmark**.

## Shading on WebGPU

The page's second button, **Run WebGPU shading**, takes each clip's first
frame, colored by WASM, and shades it three ways: WASM `shade.apply`, a WebGPU
compute shader ([shade.wgsl](shade.wgsl)) alone, and the shader with uploading
the depths and colors and reading the picture back. It then times coloring as
well: WASM coloring and shading, against WebGPU uploading only the depths,
coloring and shading them (`color_and_shade`) and drawing the result straight
to the canvas, with no readback. One more frame is read back for the check
only. The last two columns give the readback path, then the drawing path.

GPU coloring is exact: the module's `gpuColorTable` finds, for the CPU's
mapping, the smallest `f32` depth past each of the 4,095 palette steps, and the
shader's palette index is the number of those thresholds at or below the
depth. It handles linear, unreversed mappings, which is what `relief.video`
fits by default; the page reports an error for others. It needs a browser with
WebGPU (Chrome or Edge 113+, Safari 26+) and a secure context: `127.0.0.1`
works, and another device needs HTTPS (see [the WebGPU
benchmark](../webgpu/README.md)).

The shader steps its rays through the same pixels as the CPU, from
`shade.table`. GPU division, square roots and rounding can differ slightly, so
the page reports the channels off by more than one shade instead of requiring
exact bytes. A few mean a shadow edge fell on the other side of a pixel; many
mean a bug. The shader was checked on an NVIDIA Quadro T1000 (Turing) with
Chrome 158 and the NVIDIA 595.112.07 driver. At both sizes, the optimized
shader produced the same mismatch counts and largest differences as the
original shader on every clip.

For frames at least 30 MiB, shading first computes a maximum reachable surface
height for each 32 × 32 block. A ray stops when it rises above that height, so
it avoids loading the remaining depth samples. Smaller frames keep the single
pass: the prepass cost did not improve the upload and readback round trip at
1080p.

Two alternating baseline/candidate pairs, 10 samples per clip and run, gave
these pooled 4K medians on the T1000. `Compute` includes the ceiling pass;
`round trip` includes depth and color uploads plus output readback.

| WASM shading | Original compute | Optimized compute | Original round trip | Optimized round trip |
|---:|---:|---:|---:|---:|
| 726.5 ms | 15.6 ms | 10.6 ms | 70.6 ms | 59.7 ms |

At 4K the two-pass shader cut compute time by about 32% and round-trip time by
about 15%. At 1080p it keeps the original one-pass path. The final code passed
all six 1080p and 4K clip checks; the 4K mismatch counts and maximum channel
differences were identical to the original shader. Timings are medians from
this host; use the benchmark on the target GPU before drawing conclusions for
other hardware.

### Checking without a GPU

Both WebGPU paths were run in headless Chrome 160 with SwiftShader, the
software GPU, from a clean checkout. All six 1080p clips matched the CPU
pictures byte for byte on both paths, and neither page logged an error.
SwiftShader runs on the CPU, so its timings say nothing about a real GPU.
Canvas drawing needs its Vulkan backend:

```sh
chrome --headless=new --no-sandbox --enable-unsafe-webgpu \
  --enable-unsafe-swiftshader --use-webgpu-adapter=swiftshader \
  --use-angle=swiftshader --enable-features=Vulkan --use-vulkan=swiftshader
```

## WASM shading on the CPU

The WASM path builds with Zig 0.17.1, `ReleaseFast`, and `simd128`. On the
4K noise clip, `shadeOnly` takes about 500 ms and dominates the full-frame
pipeline. For each pixel, the normal-light dot product is the numerator of the
diffuse term. When it is finite and nonpositive, the pixel is ambient-only, so
the renderer now skips the square root and division. Nonfinite dot products
keep the original arithmetic path.

Two alternating baseline/candidate pairs on the Intel Core i7-10850H,
3840 × 2160 noise input, Node 24.23.0:

| Measurement | Baseline | Dot gate | Change |
|---|---:|---:|---:|
| `shadeOnly` median of run medians | 498.4 ms | 469.1 ms | −5.9% |
| `perf stat` cycles, median of two runs | 28.20 billion | 26.87 billion | −4.7% |
| `perf stat` instructions, median of two runs | 60.84 billion | 59.67 billion | −1.9% |

The PMU runs used the same Node runner, with two warmups and seven timed
`shadeOnly` calls. The full 30-frame noise benchmark then measured 544.7 ms
full / 557.8 ms key-frame mode for the baseline and 523.7 / 532.7 ms for the
dot gate. Both builds produced checksum `100a4535`; the benchmark's per-frame
key-frame checks passed. First-frame checksums also matched between builds for
all six clips at both 1080p and 4K.

Other CPU variants were rejected. A 16 × 16 shading block took 1424.4 ms full
and 964.4 ms keyed on 4K noise, against 608.2 and 645.7 ms for the 32 × 32
baseline; both had checksum `100a4535`. A 64 × 64 block varied sharply by run
order and showed no repeatable gain. Changing the ceiling reduction from eight
to four `f32` lanes moved the isolated 4K noise median from 511.32 to 505.19
ms (1.2%), too small to keep.

## Compare with a baseline

As with `bench/wasm`, build the baseline from another checkout with this
benchmark and pass it with `--baseline zig-out/before.wasm`, or add
`?baseline=../../zig-out/before.wasm` to the page's address. Both builds must
produce the same pictures.

## Clips

The light comes from the top left at 35°, with 40 pixels of height per depth
unit and shadows up to 64 pixels long.

| Clip | What changes |
|---|---|
| Still | Nothing: the in-between frames only compare depths |
| Moving object | A sphere of radius 60 crossing a still surface |
| Ripple in a quarter | Waves over the middle quarter of the picture |
| Pan | Everything, two pixels a frame: key frames fall back to full frames |
| Scene cut | A moving sphere, then a new surface at frame 20 |
| Noise | Every depth, every frame: the worst case |

## Method

The module is built with Zig `ReleaseFast` and `simd128`. Making each frame's
depths, checking and startup are not timed. The report gives the mean time per
frame (key frames are slow and the others fast, so the mean is the throughput),
the key-frame mode's 95th percentile frame, how many key frames it took and the
share of tiles it redrew, key frames counted in full.

## Results

Node 22.24 on the shared cloud host where the benchmark was written, 1920 ×
1080, mean ms per frame, one run from a clean checkout with cached shading.
Full frames varied from about 130 to 265 ms between runs on this host, so
compare runs on a quiet machine. The key-frame 95th percentile is the key
frames' own cost: they now recolor and reshade only what changed.

| Clip | Full | Key frames | Speedup | Key-frame p95 | Key frames taken | Tiles reshaded |
|---|---:|---:|---:|---:|---:|---:|
| Still | 246.6 | 13.2 | 18.7× | 54.7 | 2 | 3% |
| Moving object | 263.7 | 24.3 | 10.9× | 82.0 | 2 | 6% |
| Ripple in a quarter | 244.8 | 98.5 | 2.5× | 144.5 | 2 | 36% |
| Pan | 156.5 | 161.8 | 1.0× | 173.8 | 30 | 100% |
| Scene cut | 169.8 | 20.1 | 8.4× | 147.6 | 3 | 9% |
| Noise | 131.9 | 134.1 | 1.0× | 137.0 | 30 | 100% |

Before shading was cached, the key-frame 95th percentile was about 160 to
170 ms on both the still and the moving-object clips, as much as a full frame.

Pan and noise change every tile, so every frame is a key frame. The first
version took about 870 ms for a full frame and about 95 ms for an unchanged
one. Two changes brought that down with the same pictures, checksum for
checksum:

- Cast shadows stop a ray once it rises above the highest surface it can still
  meet. That ceiling is now found per 32 × 32 block instead of per call, with
  the ray's steps in a table, so most rays stop after a few steps.
- Finding changed tiles compares depths as 8-lane integer vectors and stops
  as soon as the frame must be a key frame anyway.

`node bench/video/run.mjs --clip object` runs only the clips named.
