# WASM depth-render benchmark

This benchmark measures relief's `color.renderInto` and range fitting compiled
to WebAssembly, in a browser or in Node. Before it times a case, it checks the
output against the scalar `palette.sample`.

## Build and run

```sh
bench/wasm/build.sh
node bench/wasm/run.mjs            # 1920 × 1080; --size 4k for 3840 × 2160
python3 -m http.server 8765 --bind 127.0.0.1
```

For the browser, open `http://127.0.0.1:8765/bench/wasm/` and press **Run
benchmark**. The page also times `putImageData`, which does not guarantee
compositor presentation.

## Compare with a baseline

Build the baseline from another checkout of relief with this benchmark:

```sh
git worktree add /tmp/relief-before origin/main
bench/wasm/build.sh /tmp/relief-before/src/root.zig zig-out/before.wasm
node bench/wasm/run.mjs --baseline zig-out/before.wasm
```

In the browser, add `?baseline=../../zig-out/before.wasm` to the address. The two
builds take turns, so that a change of clock speed meets both, and their pictures
must be identical.

## Cases

All use the Inlet palette. Unless a case says otherwise, the depths are a smooth
surface with a little texture, and the range is its 1st to 99th percentile. Two in
a hundred pixels then fall outside, and the bounds are rarely exact in `f32`.

| Case | What it adds |
|---|---|
| Linear, fixed range, noise | Random depths in exactly `[1, 9]`: the first version of this benchmark, with the same checksums |
| Linear, fixed range | Neighboring pixels with similar colors |
| Linear | A fitted range, the common case |
| Linear, reversed / masked | Those options; the mask leaves out every fifth pixel |
| Linear, 1000 from zero | A range far from zero, with bounds that happen to be exact in `f32` |
| Gamma to Equalized | The other transfer functions |
| Finding the range | `fitWide` with percentiles, no coloring; `fitWithTransfer` in a baseline without it |

## Method

The module is built with Zig `ReleaseFast` and `simd128`. Making the depths,
allocation and startup are not timed. Each case gets three warmups and 7 to 21
samples, fewer for slow ones. For device comparisons, use the same browser, frame
size and power state, and repeat runs to see variability.

The check covers every pixel of the picture. It also renders the two `f32` depths
on either side of each of the 4,095 palette steps under the case's own mapping,
the next one, the range's ends and exceptional values, with and without a mask.

## Results

Zig 0.17.1, Intel Core i7-10850H, median milliseconds. "Before" is relief at
`a96f373`, which took turns with the current build:

| Case | Chrome 158, 1080p, before | Now | Node 24, 1080p, now | Node 24, 4K, now |
|---|---:|---:|---:|---:|
| Linear, fixed range, noise | 8.2 | 6.0 | 6.1 | 25.4 |
| Linear, fixed range | 8.2 | 5.9 | 6.1 | 25.6 |
| Linear | 8.2 | 5.8 | 6.1 | 27.1 |
| Linear, reversed | 8.5 | 5.9 | 6.3 | 26.2 |
| Linear, masked | 8.1 | 6.6 | 6.6 | 27.5 |
| Linear, 1000 from zero | 11.2 | 5.9 | 6.1 | 25.5 |
| Gamma 2 | 11.9 | 11.6 | 12.3 | 51.0 |
| Gamma 2.2 | 74.0 | 74.4 | 71.0 | 287.1 |
| Inverse depth | 20.9 | 15.1 | 15.2 | 61.7 |
| Log depth | 50.6 | 51.2 | 50.1 | 214.4 |
| Custom curve | 35.6 | 36.1 | 35.1 | 141.1 |
| Equalized | 25.2 | 24.2 | 22.5 | 92.4 |
| Finding the range | 9.5 | 9.3 | 8.9 | 35.9 |

`putImageData` took about 1 ms at 1080p in headless Chrome.

## WASM SIMD linear path

WebAssembly SIMD has four `f32` lanes and two `f64` lanes. The WASM-only linear
path estimates four palette indices at once, then uses the exact `f64` sampler
for values within `0.0078125` of a half-integer palette boundary. One test covers
four pixels; only when it fails are they looked at one by one. The path takes
bounds that are exact in `f32`, and others when the near bound is at most 8 spans
from zero: further away, rounding it could use up the margin. The rest use the
general vector path. The clamp, mask and invalid-depth behavior are the same.

When the path was added, in Chrome 158 headless with SwiftShader on an Intel Core
i7-10850H, Zig 0.17.1 `ReleaseFast`, deterministic depths, and the Inlet palette:

| Frame | Existing `f64` SIMD path | Integrated `f32` path | Median change |
|---|---:|---:|---:|
| 1920 × 1080 | 11.6 ms | 8.9 ms | −23% |
| 3840 × 2160 | 49.3 ms | 37.0 ms | −25% |

The existing-path medians average two paired baseline/candidate trials. The
integrated measurements use the same frame inputs and 21 timed samples. Both
produce the same checksums (`9eeee5a3` and `61a15f3a`). Before timing, the page compared
the optimized renderer byte-for-byte against a scalar `palette.sample` reference
for all pixels and for 12,293 values around every palette threshold, the range
edges, and exceptional depths. It also checked masked forward and reverse
mapping against the scalar reference. These are host SwiftShader/WASM timings,
not iPhone measurements.
