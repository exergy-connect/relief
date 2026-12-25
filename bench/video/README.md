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

Node 22.24 on the cloud host where the benchmark was written, 1920 × 1080,
mean ms per frame, one run:

| Clip | Full | Key frames | Speedup | Key frames taken | Tiles redrawn |
|---|---:|---:|---:|---:|---:|
| Still | 874.4 | 197.5 | 4.4× | 2 | 7% |
| Moving object | 821.6 | 164.1 | 5.0× | 2 | 9% |
| Ripple in a quarter | 794.6 | 376.4 | 2.1× | 2 | 38% |
| Pan | 921.2 | 852.7 | 1.1× | 30 | 100% |
| Scene cut | 877.2 | 198.2 | 4.4× | 3 | 13% |
| Noise | 155.5 | 166.6 | 0.9× | 30 | 100% |

Shading with cast shadows dominates a full frame. Noise is quicker because its
rays meet a higher sample almost at once.
