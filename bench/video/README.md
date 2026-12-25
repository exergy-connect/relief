# relief-video benchmark

This benchmark measures shaded depth video with key frames (`relief.video`),
compiled to WebAssembly, in a browser or in Node. It compares two modes on the
same 30-frame synthetic clips:

- **Full:** every frame fits the range, colors the whole picture and shades it,
  with cast shadows (`key_interval = 1`).
- **Key frames:** a key frame every 15 frames, or sooner when too much changes.
  Frames in between keep the key frame's range and redraw only the 32 × 32
  tiles whose output can change.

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
the depths and colors and reading the picture back. It needs a browser with
WebGPU (Chrome or Edge 113+, Safari 26+) and a secure context: `127.0.0.1`
works, and another device needs HTTPS (see [the WebGPU
benchmark](../webgpu/README.md)).

The shader steps its rays through the same pixels as the CPU, from
`shade.table`. GPU division, square roots and rounding can differ slightly, so
the page reports the channels off by more than one shade instead of requiring
exact bytes. A few mean a shadow edge fell on the other side of a pixel; many
mean a bug. A JavaScript copy of the shader's arithmetic in `f32` matched the
WASM pictures exactly, but the shader itself has not run yet: the machine it
was written on has no GPU.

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
1080, mean ms per frame, one run. Full frames varied from about 165 to 255 ms
between runs on this host, so compare runs on a quiet machine.

| Clip | Full | Key frames | Speedup | Key frames taken | Tiles redrawn |
|---|---:|---:|---:|---:|---:|
| Still | 216.2 | 14.1 | 15.3× | 2 | 7% |
| Moving object | 243.9 | 19.8 | 12.3× | 2 | 9% |
| Ripple in a quarter | 255.3 | 101.0 | 2.5× | 2 | 38% |
| Pan | 201.9 | 252.3 | 0.8× | 30 | 100% |
| Scene cut | 199.4 | 32.6 | 6.1× | 3 | 13% |
| Noise | 193.9 | 169.2 | 1.1× | 30 | 100% |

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
