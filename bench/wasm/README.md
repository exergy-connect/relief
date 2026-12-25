# WASM depth-render benchmark

This browser benchmark measures relief's `color.renderInto` implementation
compiled to WebAssembly. It uses deterministic synthetic `f32` depths, fixed
bounds `[1, 9]`, and the Inlet palette.

## Build and run

```sh
bench/wasm/build.sh
python3 -m http.server 8765 --bind 127.0.0.1
```

Open `http://127.0.0.1:8765/bench/wasm/` in a browser and press **Run
benchmark**. Choose 1080p or 4K. The page reports the render time separately
from the render plus canvas upload, along with an FNV-1a checksum of the output.

## Method

The WASM module is built with Zig `ReleaseFast` and `simd128`. Input generation,
allocation, and module startup are outside the timed section. Each measurement
uses three warmups and 21 samples; the page reports median and p95. The canvas
upload measurement uses `putImageData`, which does not guarantee compositor
presentation. For device comparisons, use the same browser, frame size, and
power state, and repeat runs to see variability.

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
produce the same checksums (`9eeee5a3` and `61a15f3a`). Before timing, the page compares
the optimized renderer byte-for-byte against a scalar `palette.sample` reference
for all pixels and for 12,293 values around every palette threshold, the range
edges, and exceptional depths. It also checks masked forward and reverse
mapping against the scalar reference. These are host SwiftShader/WASM timings,
not iPhone measurements.
