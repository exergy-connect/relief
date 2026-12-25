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
| Linear, 1000 from zero | A range far from zero, which `linearWasmRow` leaves to the general path |
| Gamma to Equalized | The other transfer functions |
| Finding the range | `fitWithTransfer` with percentiles, no coloring |

## Method

The module is built with Zig `ReleaseFast` and `simd128`. Making the depths,
allocation and startup are not timed. Each case gets three warmups and 7 to 21
samples, fewer for slow ones. For device comparisons, use the same browser, frame
size and power state, and repeat runs to see variability.

The check covers every pixel of the picture. It also renders the two `f32` depths
on either side of each of the 4,095 palette steps under the case's own mapping,
the next one, the range's ends and exceptional values, with and without a mask.

## Results

Zig 0.17.1, Intel Core i7-10850H, relief at `a96f373`, median milliseconds:

| Case | Chrome 158, 1080p | Node 24, 1080p | Node 24, 4K |
|---|---:|---:|---:|
| Linear, fixed range, noise | 8.3 | 8.2 | 33.5 |
| Linear, fixed range | 8.1 | 8.3 | 34.3 |
| Linear | 8.4 | 8.6 | 34.8 |
| Linear, reversed | 8.9 | 8.9 | 35.3 |
| Linear, masked | 7.8 | 8.0 | 32.0 |
| Linear, 1000 from zero | 11.6 | 11.7 | 47.7 |
| Gamma 2 | 11.9 | 12.3 | 49.6 |
| Gamma 2.2 | 70.6 | 71.5 | 286.6 |
| Inverse depth | 20.5 | 21.1 | 84.9 |
| Log depth | 48.9 | 49.7 | 202.5 |
| Custom curve | 34.3 | 35.1 | 140.2 |
| Equalized | 23.7 | 24.3 | 93.8 |
| Finding the range | 8.8 | 8.8 | 35.6 |

`putImageData` took 0.7 ms at 1080p in headless Chrome.

## WASM SIMD linear path

WebAssembly SIMD has four `f32` lanes and two `f64` lanes. The WASM-only linear
path estimates four palette indices at once, then uses the exact `f64` sampler
for values within `0.0078125` of a half-integer palette boundary. It uses the
general vector path when the near bound is more than 8 spans from zero, because
rounding it to `f32` could then use up that margin, and preserves the regular clamp, mask, and invalid-depth behavior.

Chrome 158 headless with SwiftShader on an Intel Core i7-10850H, Zig 0.17.1
`ReleaseFast`, deterministic depths, and the Inlet palette:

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
