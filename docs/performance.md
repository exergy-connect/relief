# CPU colorization performance

The most effective editor optimization is to **keep the fitted mapping
stable during a stroke**. A 91 × 37 update took 4.67 microseconds in this
run. Fitting new 1st and 99th percentile bounds over a 4K image took 67 ms
and would require recoloring the entire frame.

## Measurements

One Linux x86-64 host, AMD Ryzen 5 5600X, Zig 0.16.0, ReleaseFast,
native CPU target, affinity CPUs 0–5 (one logical CPU per physical core).
Values are milliseconds per call. The baseline is commit `e578a8d`.
The last column measures the six-task call when available and the optimized
single-threaded call otherwise. Times include validation and worker scheduling.
They exclude image generation, storage allocation, hashing, I/O, compositing
and display. These are CPU timings on synthetic data, not application frame rates.

| Workload | Baseline median | Single median | Six-task median | Optimized p95 |
|---|---:|---:|---:|---:|
| 91 × 37 linear | 0.0165 | 0.0047 | — | 0.0058 |
| 256² linear | 0.317 | 0.079 | — | 0.150 |
| 1080p linear | 10.19 | 2.52 | 0.94 | 1.42 |
| 4K linear | 51.05 | 11.67 | 5.17 | 6.46 |
| 4K linear, masked and padded | 47.50 | 18.95 | 6.50 | 7.21 |
| 4K min/max fit | 62.76 | 2.88 | — | 3.19 |
| 4K percentile fit | 334.70 | 67.09 | — | 79.22 |
| 1080p gamma 2 | 60.80 | 2.96 | — | 3.44 |
| 1080p gamma 2.2 | 82.85 | 84.15 | 21.23 | 29.30 |
| 1080p log depth | 54.66 | 26.11 | 9.02 | 12.59 |
| 1080p inverse depth | 13.64 | 3.40 | — | 5.86 |
| 1080p four-point curve | 28.90 | 31.16 | 9.51 | 11.90 |
| 1080p frozen equalization | 22.17 | 6.52 | — | 8.14 |

The dense 4K run processed 711 million pixels/s on one thread and 1.60
billion pixels/s with up to six tasks. At least 63.3 MiB of pixel data
moves per dense frame. Scaling depends on memory traffic and scheduling.
A 16.67 ms budget leaves little room for a full 4K serial redraw at p95.
Gamma 2.2 and custom curves were still scalar per task in this run, and
slightly slower than baseline on one thread. They have since been
[vectorized](#gamma-curve-and-log-depth-vectorization). Neither a
general exponent nor an arbitrary curve is silently approximated.

[Baseline CSV](../bench/baseline.csv) · [Optimized CSV](../bench/optimized.csv) ·
[Benchmark source](../bench/color.zig)

For the local Quadro T1000 CUDA-driver result, see the
[T1000 color lookup benchmark](t1000-color-benchmark.md). For WebAssembly, see the
[browser and Node benchmark](../bench/wasm/README.md).

## Reproduce

Run from the root with Zig 0.16.0 on an otherwise idle system. Example
commands for the CPU layout above follow. Omit taskset on other platforms
or select physical cores appropriate to the machine.

```sh
zig build test -Doptimize=ReleaseSafe
taskset -c 0-5 zig build bench -Doptimize=ReleaseFast 2> results.csv
```

To compare the original implementation, use the current benchmark source
against the original library, in a temporary directory. The harness detects
the optional parallel API at compile time.

```sh
base=$(mktemp -d)
git archive e578a8d src | tar -x -C "$base"
zig build-exe -O ReleaseFast --dep relief -Mroot=bench/color.zig \
    -Mrelief="$base/src/root.zig" -femit-bin="$base/before"
taskset -c 0-5 "$base/before" 2> baseline.csv
rm -r "$base"
```

Each row uses three warm-up batches followed by 21 timed batches. Sort the
times, then report the 11th and 20th observations as median and p95. Batches
contain one invocation except for palette construction and small brush
rectangles, which use 32 calls per batch. The monotonic clock is
`std.Io.Clock.awake`. Each scene resets the PRNG to seed 42. Depth samples
are uniform in [1,9). Padded rows add 13 elements and reject about one
sample in eight with a byte mask. The changing case alternates the far bound
between 9 and 8. The equalization case freezes a CDF before timing. The
palette case measures 4,096 Inlet entries. The parallel case at 256² uses the
small-image fallback. CSV checksums cover the final output including padding,
palette bytes or fitted bounds. All 34 optimized rows matched the corresponding
26 baseline workloads, including parallel variants compared to serial results.

## What changed

- The renderer selects the kernel outside the pixel loop. Linear, square,
  inverse and frozen CDF paths use target-sized vectors with double-precision
  normalization. Invalid lanes are sanitized before conversion to table
  indices. Scalar tails handle unaligned widths. Log depth computes its
  denominator once per stripe.
- Min/max fitting masks invalid lanes before reducing. Percentile fitting
  traverses each row directly for the four exact radix passes. The two
  histograms use 4 KiB on a 64-bit target. No frame-sized sort buffer is needed.
- `renderInto` uses no heap, scratch image or scheduler. The caller owns the
  12 KiB palette, pixel buffers and optional frozen CDF (32 KiB of counts
  plus metadata on this host). Per-worker temporary vectors are fixed size.
  `renderParallel` delegates task storage and execution to the supplied
  `std.Io`. Runtime stack and scheduling memory depend on that implementation.
- Scalar `Palette.sample` remains the reference. Tests encode each lookup
  index uniquely so adjacent duplicate colors cannot hide errors. They cover
  lookup boundaries, special floats, masks, reversal, independent row pitches,
  random tile partitions and parallel completion. All 37 Stage 5 scene,
  map and legend files matched their preceding SHA-256 hashes in ReleaseSafe.
  Maximum observed channel difference on those images was zero.

## Gamma, curve and log-depth vectorization

General gamma, custom curves and log depth also use target-sized vectors.

- Gamma evaluates `exp(log(u) * gamma)`. Log depth evaluates `log1p` with the
  correction for `1 + x` rounding, or a difference of logs when the relative
  range overflows. Vector `exp` and `log` can differ from the scalar functions
  by a few ulps, so lanes within `1e-8` of a palette-index rounding boundary
  are recomputed with `Palette.sample`.
- Curves use a binary search. All lanes halve the same number of segments, so
  it has no data-dependent branches and takes ⌈log2(segments)⌉ steps. The
  interpolation is the scalar expression on the same segment, so it needs no
  recomputation. One path serves every curve length.
- These kernels are compiled out of line. Inlined, they slowed the gamma 2
  loop by 8% on the i7-10850H.

Measured on 2026-12-29 on an Intel Core i7-10850H, CPUs 0–5, ReleaseFast. The
baseline is the library at `5d48a78`. Runs were baseline, new, new, baseline;
each time is the mean of two run medians in ms. All 41 checksums match. Zig
0.17.1 needs compatibility edits, applied equally to both sides.

| 1080p dense | Zig 0.16.0 | Zig 0.17.1 |
|---|---:|---:|
| Gamma 2.2 | 93.05 → 51.60 (1.80×) | 91.47 → 51.18 (1.79×) |
| Four-point curve | 27.02 → 11.76 (2.30×) | 27.15 → 11.81 (2.30×) |
| Log depth | 33.69 → 19.84 (1.70×) | 34.05 → 19.81 (1.72×) |
| Six-task gamma 2.2 | 17.05 → 9.61 (1.77×) | 17.03 → 9.56 (1.78×) |
| Six-task curve | 5.01 → 2.29 (2.19×) | 5.05 → 2.24 (2.25×) |
| Six-task log depth | 6.39 → 3.76 (1.70×) | 6.49 → 3.76 (1.73×) |
| Linear | 4.04 → 4.09 (0.99×) | 4.03 → 4.02 (1.00×) |
| Gamma 2 | 4.29 → 4.33 (0.99×) | 4.25 → 4.25 (1.00×) |
| Inverse depth | 5.09 → 5.07 (1.00×) | 4.93 → 5.06 (0.97×) |
| Frozen equalization | 8.80 → 8.85 (0.99×) | 8.65 → 8.92 (0.97×) |

Curve length, 512 × 512 dense on one thread, evenly spaced points along y = x²:

| Points | Zig 0.16.0 | Zig 0.17.1 |
|---:|---:|---:|
| 4 | 3.74 → 1.46 (2.57×) | 3.82 → 1.47 (2.59×) |
| 16 | 6.07 → 2.21 (2.75×) | 6.11 → 2.20 (2.78×) |
| 32 | 7.17 → 2.62 (2.74×) | 7.16 → 2.57 (2.79×) |
| 64 | 8.11 → 2.96 (2.74×) | 8.18 → 2.93 (2.80×) |
| 128 | 9.11 → 3.33 (2.74×) | 9.20 → 3.29 (2.79×) |
| 256 | 10.46 → 3.72 (2.81×) | 10.40 → 3.68 (2.83×) |

Two more CPUs ran the renderer bare-metal on one core, Zig 0.17.1, 512 × 512
dense. Values are median core cycles per pixel over 15 samples, with the
variants alternating at every sample. The Cortex-A55 has two `f64` lanes, the
others four.

| Transfer | Core i7-8650U | Cortex-A55 (RK3588S) |
|---|---:|---:|
| Gamma 2.2 | 210.4 → 117.7 | 399.8 → 273.5 |
| Log depth | 76.4 → 44.8 | 205.3 → 152.0 |
| Curve, 4 points | 66.4 → 26.6 | 159.2 → 75.8 |
| Curve, 16 points | 109.3 → 40.2 | 182.0 → 89.8 |
| Curve, 64 points | 154.1 → 54.0 | 204.3 → 103.8 |
| Curve, 256 points | 195.0 → 67.9 | 226.6 → 118.0 |
| Linear | 8.5 → 8.9 | 39.0 → 40.1 |
| Gamma 2 | 9.2 → 9.6 | 41.1 → 42.1 |
| Inverse depth | 10.9 → 11.3 | 58.9 → 61.0 |
| Frozen equalization | 19.6 → 19.9 | 67.4 → 68.6 |

The modes that were already vectorized cost up to 5% more on these two CPUs.

For every transfer above, both directions were compared with `Palette.sample`
at all 4,095 palette transitions with four neighboring floats on each side, and
on the 512 × 512 image, using unique palette indices. There were no mismatches
in 597,998 comparisons per transfer on each of the three CPUs. The unit tests
cover curves of 2 to 257 points at and around every control point, gamma 0.45,
2.2 and 4.7, and narrow and extreme log ranges.

## Editor integration

1. Validate and fit once. Keep the input, mask, palette, custom control points
   and CDF alive and immutable for the duration of each render. Give the
   renderer exclusive access to the target region.
2. Use `renderInto` on matching subviews for dirty rectangles. If the host
   already dispatches independent tiles, use one serial call per tile.
3. Use `renderParallel` for an occasional full-frame redraw. The task limit
   includes the caller. Zero or one requests serial execution. Task count
   also depends on row count and a grain size of 65,536 pixels. The host
   runtime may run tasks synchronously. The call joins all stripes before
   returning. If canceled, discard the incomplete frame.
4. A new palette, mapping or histogram invalidates the whole frame. Schedule
   percentile refits after the stroke, then publish a completed frame with
   the corresponding legend. Keep the previous frame until the new one is ready.

## Saved 8-bit depth maps

[Issue #7](https://github.com/LynnColeArt/relief/issues/7) covers a separate
input type for decoded maps. Each code has one exact scalar result for a
fixed mapping, encoding and palette. An immutable snapshot stores the
1,024-byte table plus four bytes for masked pixels. A fresh render computes
256 scalar samples and then does one lookup per valid pixel. Reuse can
matter for small tiles where setup dominates.

### Four G9 maps

Ryzen 5 5600X, Linux x86-64, Zig 0.17.1 ReleaseFast, one pinned thread.
The table shows medians in microseconds over 21 measured rounds on each
of logical CPUs 2 and 4, pooled per scene. The speedup column is the median
of the 42 paired ratios. Each run uses a 64-point custom curve and the
inlet palette. Fresh includes table setup.

| Scene | Dimensions | Vector µs | Fresh µs | Reused µs | Fresh speedup |
|---|---:|---:|---:|---:|---:|
| Sculpture | 411 × 512 | 2617.30 | 95.96 | 94.27 | 27.93× |
| Library | 512 × 387 | 2461.37 | 85.72 | 85.25 | 28.75× |
| Basket | 512 × 435 | 2510.81 | 84.80 | 89.02 | 29.14× |
| Field | 512 × 384 | 2329.37 | 75.41 | 78.05 | 28.56× |

[All 80 measurements and RGBA checksums](byte-lookup.csv) cover four
maps, five curve lengths, Zig 0.16.0 and 0.17.1 and two independent core
runs. Fresh won every median comparison with the vector path. The median
paired speedup across conditions was 28.81×. Setup alone ranged from 2.09
to 6.50 µs. Reuse sometimes measured slightly slower than fresh under
variable desktop load. A separate 0.17.1 linear spectral check on CPU 4
gave 3.65–3.81× with fresh tables. These numbers measure colorization only.

Every measured output matched scalar sampling byte for byte. Additional
checks exercised all four maps with independently padded rows, a sparse
mask, an appended zero-distance column, both encodings and both reversal
settings. For full-precision G9 inputs, the stripped ReleaseFast float-only
benchmark executable was identical before and after this change on each
compiler (baseline `6f61888`). The float path performs no grid detection
or quantization. Saved bytes cannot reconstruct the original float samples.

### Reproduce

Use the [benchmark](../bench/byte_lookup.zig) with a packed grayscale
byte plane. For example, from a single-channel 411-pixel-wide sculpture
PNG, using Pillow and Linux CPU affinity,

```sh
python - <<'PY'
from PIL import Image
from pathlib import Path

with Image.open("owned.png") as im:
    assert im.mode == "L" and im.width == 411
    Path("bust.u8").write_bytes(im.tobytes())
PY
taskset -c 4 zig build bench-bytes -Doptimize=ReleaseFast -- 411 bust.u8 2> timings.csv
```

The runner constructs the corresponding white-near float input before
timing. It samples a parabola at 4, 16, 64, 256 and 1024 evenly spaced
points. Each condition rotates the three paths over three warmups and
21 recorded rounds. CSV times use thread CPU nanoseconds. Setup is timed
separately in batches of 64. File I/O, allocation, reconstruction, palette
compilation, checksums and output comparisons are outside the timers.
