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
Gamma 2.2 and custom curves remain scalar per task. The single-threaded
measurements for those cases were slightly slower than baseline. Neither a
general exponent nor an arbitrary curve is silently approximated.

[Baseline CSV](../bench/baseline.csv) · [Optimized CSV](../bench/optimized.csv) ·
[Benchmark source](../bench/color.zig)

For the local Quadro T1000 CUDA-driver result, see the
[T1000 color lookup benchmark](t1000-color-benchmark.md).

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

## General transfer vectorization follow-up

On 2026-12-24, vector paths were added for general gamma and piecewise custom
curves. Gamma evaluates `exp(log(u) * gamma)` over target-sized vectors.
Custom curves evaluate every segment with vector comparisons and select the
active interpolation. Lanes within `1e-8` of a palette-index rounding boundary
are recomputed with `Palette.sample` to preserve byte output.

Two baseline/candidate pairs ran in alternating order on an Intel Core
i7-10850H, CPUs 0–5 pinned, Zig 0.17.1, ReleaseFast. Each CSV median is over
21 samples. The baseline values average both runs; the vector values are from
a final pinned run after the rounding-boundary fallback was corrected:

| 1080p dense transfer | Baseline | Vector path | Speedup | Checksum |
|---|---:|---:|---:|---|
| Gamma 2.2 | 93.61 ms | 57.11 ms | 1.64× | `5f99a7582a262e4c` (same) |
| Four-point curve | 27.55 ms | 14.64 ms | 1.88× | `e9e4cff88bc31fe5` (same) |

ReleaseSafe tests compare each output pixel to scalar sampling for gamma 0.45,
2.2 and 4.7 and a nonuniform four-point curve, including masks, reversal,
padding, random values and palette-boundary inputs.

## Log-depth vectorization follow-up

The scalar log-depth path was replaced with a vector `log1p` calculation,
including the rounding correction needed when `1 + x` rounds back to 1. Lanes
near palette-index boundaries are recomputed by the scalar reference. Extremely
wide ranges use a difference of logs when the relative range overflows.

Two baseline/candidate pairs ran in alternating order on the Intel Core
i7-10850H, CPUs 0–5 pinned, Zig 0.17.1, ReleaseFast. Each benchmark row is the
median of 21 samples; the values below average the two run medians:

| 1080p log-depth render | Baseline | Vector path | Speedup | Checksum |
|---|---:|---:|---:|---|
| Serial | 38.43 ms | 28.08 ms | 1.37× | `b6db439df92bd42e` (same) |
| Six-task | 6.79 ms | 6.84 ms | — | `b6db439df92bd42e` (same) |

ReleaseSafe tests compare vector log output exactly with scalar sampling for
normal, narrow and extremely wide ranges, including masks, reversal, invalid
values and scalar tails.

## Gamma `f32` vectorization follow-up

General gamma now evaluates `log` and `exp` in wider `f32` SIMD vectors. Values
within 0.01 palette-index units of a lookup boundary are recomputed with the
scalar reference. The rest of the transfer pipeline and lookup index remain
`f64`.

Four baseline/candidate pairs ran in alternating order on the Intel Core
i7-10850H, CPUs 0–5 pinned, Zig 0.17.1, ReleaseFast. Each benchmark row is the
median of 21 samples; values below average the four run medians:

| 1080p gamma 2.2 render | Baseline | `f32` vector path | Speedup | Checksum |
|---|---:|---:|---:|---|
| Serial | 56.28 ms | 45.33 ms | 1.24× | `5f99a7582a262e4c` (same) |
| Six-task | 10.39 ms | 8.42 ms | 1.23× | `5f99a7582a262e4c` (same) |

ReleaseSafe tests compare gamma 2.2 exactly at every palette transition and at
the adjacent `f32` values, in both normal and reversed output. Existing tests
also compare gamma 0.45, 2.2 and 4.7 across random values, masks and invalid
samples.

## Parallel percentile fitting follow-up

On 2026-12-24, fitting gained `fitParallel`. Each pass scans row stripes into
private results and merges them before the next pass. The bounds are identical
to those of `fit`. It uses at most six tasks, the caller included, and stays
on the caller below 131,072 pixels.

`fit`, `fitParallel` and `Fitting` share one implementation. `Fitting` is for
hosts with a scheduler of their own: it needs no `std.Io`, and the caller
provides the 4 KiB each part takes, so small worker stacks suffice.

Measured on the Intel Core i7-10850H, CPUs 0–5 pinned, Zig 0.17.1,
ReleaseFast, with the warmed 21-sample color benchmark. Values are the mean of
two alternating runs' medians, in milliseconds per fit. "Before" is the
serial fit without this change:

| Input | Before | `fit` | `fitParallel` | Speedup | Checksum |
|---|---:|---:|---:|---:|---|
| 1080p dense | 16.64 | 16.69 | 3.47 | 4.8× | `fe50bda35a517f92` (same) |
| 1080p masked | 22.69 | 23.13 | 4.79 | 4.7× | `8dc95968792ddd8e` (same) |
| 4K dense | 66.43 | 67.95 | 14.30 | 4.6× | `9074027bc2e868d5` (same) |
| 4K masked | 93.21 | 93.98 | 19.08 | 4.9× | `79cc20615a486caa` (same) |

The counting loop is compiled once for each combination of mask and sign
policy. With those tests inside the loop, a dense serial fit was about 20%
slower. ReleaseSafe tests compare serial, parallel and unevenly divided fits
for every range kind, with and without a mask.

## WASM SIMD percentile scan follow-up

The percentile scan compares SIMD lanes against the current radix prefix and
only performs scalar histogram updates for matching lanes. Targets with a
suggested vector length of one keep the scalar scan. On 2026-12-24, two
baseline/candidate pairs ran in alternating order on the same host; values
below average the two run medians. Checksums matched in every pair.

| 4K percentile fit | Scalar scan | SIMD prefix filter | Speedup |
|---|---:|---:|---:|
| WASM `simd128`, dense | 103.65 ms | 92.65 ms | 1.12× |
| WASM `simd128`, masked | 150.80 ms | 105.31 ms | 1.43× |
| Native CPU, dense | 65.92 ms | 46.31 ms | 1.42× |
| Native CPU, masked | 90.72 ms | 53.60 ms | 1.69× |

The gain is clearest for masked inputs. The single-threaded WASI runtime still
does not benefit from parallel percentile tasks; this change accelerates the
scan itself.

## 16-bit first radix pass

The serial `fitWithTransfer` selector now counts the shared high 16 key bits
in one pass, then uses the existing 8-bit passes for the remaining bits. This
replaces two full-image byte passes with one. The shared histogram is heap
allocated to keep its 256 KiB WASM32 / 512 KiB 64-bit footprint off small
worker stacks. `Fitting` and `fitParallel` retain their smaller per-part
histograms. `Fitting` takes the 16-bit pass too when it has a single part and the
caller sets `wide`.

Two focused baseline/candidate pairs ran in alternating order on the same
i7-10850H host. Values are average medians; checksums matched exactly.

| 4K serial percentile fit | Current 8-bit selector | 16-bit first pass | Speedup |
|---|---:|---:|---:|
| WASM `simd128`, dense | 122.80 ms | 83.66 ms | 1.47× |
| WASM `simd128`, masked | 135.65 ms | 100.57 ms | 1.35× |
| Native CPU, dense | 48.99 ms | 23.35 ms | 2.10× |
| Native CPU, masked | 56.38 ms | 30.10 ms | 1.87× |

## Vector minimum and maximum on WebAssembly

`@min` and `@max` on float vectors compile to a function call per lane on
WebAssembly, whose own instructions treat NaN differently. The min/max scan and the
renderer now use a comparison and `@select`. In micro-root's `relief.wasm` (Node,
one thread, i7-10850H, 1600 x 1600), the stage with the scan went from 37.8 to
30.7 ms and coloring from 15.9 to 13.1. The output is identical and native speed did
not change.

## Four-lane linear colorization on WebAssembly

On 2026-12-25, the fixed linear color path gained a WASM SIMD implementation
that estimates palette indices in four `f32` lanes. Lanes near a palette
rounding boundary use the exact `f64` sampler; mappings whose near bound is more
than 8 spans from zero keep the existing path. This uses the
WASM SIMD four-lane `f32` width instead of the two-lane `f64` width.

Chrome 158 headless with SwiftShader, Intel Core i7-10850H, Zig 0.17.1
`ReleaseFast`, deterministic depths, Inlet palette. The prior-path medians are
averages of two alternating paired runs; integrated-path values are 21-sample
medians. Setup and allocation are excluded.

| Frame | Prior WASM path | Integrated path | Change | Checksum |
|---|---:|---:|---:|---|
| 1920 × 1080 | 11.6 ms | 8.9 ms | −23% | `9eeee5a3` (same) |
| 3840 × 2160 | 49.3 ms | 37.0 ms | −25% | `61a15f3a` (same) |

The browser harness checked every output byte against scalar `palette.sample`
for both benchmark images and 12,293 inputs around every palette threshold,
range edges, and exceptional values. It also checked masked forward and reverse
mapping against the scalar reference. These headless SwiftShader timings measure
WASM CPU work, not iPhone GPU performance.

At first the path also required bounds and a span that are exact in `f32`, and
other mappings fell through to the scalar loop. Few fitted ranges are exact: one
of three photographs was. The bound now covers the rounding instead, and what it
rejects takes the general vector path. Coloring in the relief engine, Node, one
thread, i7-10850H, percentile ranges, medians of 8, identical output:

| Picture | Before this path | Exact ranges only | Now |
|---|---:|---:|---:|
| 1200 × 900 | 5.5 ms | 10.9 ms | 4.5 ms |
| 1600 × 1600 | 13.4 ms | 26.3 ms | 11.0 ms |
| 1200 × 675, exact range | 4.1 ms | 3.4 ms | 3.4 ms |

Compiled to WebAssembly, 16.4 million pixels over 4,000 random ranges matched
scalar `palette.sample`, half of them on or next to a palette threshold.

### One test for four pixels

The path branched up to three times a pixel. Now depths outside the range are
clamped in the vector, and one test tells whether all four pixels are valid and
away from a rounding boundary. The equalized and inverse mappings use a comparison
and a select instead of vector `@min`, as in `range.zig`. Ranges far from zero
with exact bounds are back on this path: accepting fitted ranges had excluded
them. Chrome 158, headless, 1920 × 1080, i7-10850H, medians in ms, the two builds
taking turns:

| Mapping | Before | Now |
|---|---:|---:|
| Linear, fitted range | 8.2 | 5.8 |
| Linear, every fifth pixel masked | 8.1 | 6.6 |
| Linear, 1000 from zero | 11.2 | 5.9 |
| Inverse depth | 20.9 | 15.1 |
| Equalized | 25.2 | 24.2 |

Sending all four pixels to the scalar sampler when one failed the test was simpler,
but took 16.8 ms instead of 7.5 with the mask. Native speed and output did not
change.

Exact bounds must include the far one. With only the near bound exact, a far bound
that rounds badly puts the clamp past the end of the palette.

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
