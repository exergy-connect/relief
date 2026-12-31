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
git worktree add --detach /tmp/relief-before origin/main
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
| Linear, fixed range, noise | Random depths in exactly `[1, 9]`, so that neighboring pixels differ |
| Linear, fixed range | Neighboring pixels with similar colors |
| Linear | A fitted range, the common case |
| Linear, reversed / masked | Those options; the mask leaves out every fifth pixel |
| Linear, 1000 from zero | A range far from zero, with bounds that happen to be exact in `f32` |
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

Measured on 2026-12-31 on an Intel Core i7-10850H with Zig 0.16.0, 1920 × 1080,
medians in ms. "Before" is relief at `fc278ff`, which took turns with the build
that added the path below. The pictures are the same.

| Case | Node 24, before | After | Chrome 158, before | After |
|---|---:|---:|---:|---:|
| Linear, fixed range, noise | 11.50 | 5.80 | 13.10 | 6.20 |
| Linear, fixed range | 11.50 | 5.81 | 12.30 | 5.90 |
| Linear | 11.64 | 5.80 | 12.50 | 5.80 |
| Linear, reversed | 11.84 | 6.04 | 12.70 | 6.10 |
| Linear, masked | 12.10 | 6.42 | 12.50 | 6.50 |
| Linear, 1000 from zero | 11.68 | 5.81 | 12.60 | 5.90 |
| Gamma 2 | 19.63 | 11.07 | 19.10 | 10.70 |
| Gamma 2.2 | 78.78 | 74.12 | 79.00 | 72.20 |
| Inverse depth | 26.39 | 14.01 | 24.80 | 13.00 |
| Log depth | 49.26 | 47.15 | 46.00 | 43.00 |
| Custom curve | 29.66 | 22.19 | 27.50 | 20.30 |
| Equalized | 30.20 | 21.88 | 29.10 | 20.90 |
| Finding the range | 27.05 | 16.80 | 26.00 | 16.50 |

`putImageData` took 0.9 ms in headless Chrome.

## What makes it fast

- `@min` and `@max` on float vectors compile to a function call per lane, because
  WebAssembly's own instructions treat NaN differently. The renderer and the
  min/max scan compare and `@select` instead. This is the gain in every case but
  the linear ones.
- WebAssembly SIMD has four `f32` lanes but only two `f64` lanes. Linear mappings
  estimate four palette indices at once in `f32` and send values within
  `0.0078125` of a rounding boundary through the exact `f64` sampler. One test
  covers four pixels; only when it fails are they looked at one by one.

The `f32` path takes bounds that are exact in `f32`, and others when the near bound
is at most 8 spans from zero. Further away, rounding it could use up the margin.
Those mappings, and all other transfers, use the general vector path.
