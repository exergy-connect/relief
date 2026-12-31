# WebGPU depth-render prototype

This browser benchmark compares relief's WASM CPU renderer with a WebGPU
fragment shader that colors the depths as it draws them. It uses deterministic
synthetic `f32` depths in `[1, 9]`, the Inlet palette, and a fixed `[1, 9]`
linear map.
The shader computes palette indices with integer arithmetic so its output
matches relief's `f64` CPU mapping exactly for this input domain.

## Build and open

Build the freestanding module:

```sh
bench/webgpu/build.sh
```

Serve the repository root over HTTPS, then open
`/bench/webgpu/index.html` in Safari 26 or later on iOS 26 or later. WebGPU
requires a secure context. The page reports a clear error if WebGPU or the
WASM artifact is unavailable.

For local headless Chrome shader checks, launch Chrome with WebGPU enabled and
the SwiftShader adapter selected:

```sh
google-chrome --headless=new --no-sandbox --disable-dev-shm-usage \
  --enable-unsafe-webgpu --enable-unsafe-swiftshader \
  --use-webgpu-adapter=swiftshader --use-angle=swiftshader
```

Open the page from `http://127.0.0.1` and uncheck “Draw to canvas” for the
headless run. SwiftShader uses the CPU and its timings do not represent an
iPhone GPU. The headless canvas presentation path is browser/backend dependent;
use Safari on the iPhone for the end-to-end canvas measurement.

## Run on a Linux desktop GPU

Build as above, then serve the repository root. Browsers treat `localhost` as
secure, so it needs no HTTPS:

```sh
python3 -m http.server 8765 --bind 127.0.0.1
```

Start Chrome in a second terminal. The separate profile matters: without it, a
Chrome that is already running opens the page and ignores the flags.

```sh
google-chrome --user-data-dir=/tmp/relief-webgpu --no-first-run \
  --enable-unsafe-webgpu --enable-features=Vulkan --use-angle=vulkan \
  http://localhost:8765/bench/webgpu/index.html
```

On a machine with two GPUs, choose one with variables in front of
`google-chrome`:

| GPU | Variables |
|---|---|
| Intel | `VK_DRIVER_FILES=/usr/share/vulkan/icd.d/intel_icd.json` |
| NVIDIA | `__NV_PRIME_RENDER_OFFLOAD=1 __VK_LAYER_NV_optimus=NVIDIA_only __GLX_VENDOR_LIBRARY_NAME=nvidia` |

Before trusting the times, check which GPU runs them, in the page's developer
console:

```js
(await navigator.gpu.requestAdapter()).info
```

`swiftshader` means Chrome fell back to the CPU: check the flags and variables.
If the page finds no adapter right after Chrome starts, reload it.

Then choose a frame size and press **Run checked benchmark**. Times are shown only
if every GPU pixel matches the CPU's. Run each size at least twice, because medians
differ between runs.

These flags and variables were tested with headless Chrome 158 on an Intel Gen9 GPU
and a Quadro T1000, not yet with a visible window.

## What the benchmark measures

- The CPU sample times relief's synchronous WASM `renderInto` call and
  `putImageData` canvas upload.
- Each WebGPU sample includes depth upload, one draw, and
  `queue.onSubmittedWorkDone()`. The draw goes to the canvas, or to an offscreen
  texture when “Draw to canvas” is unchecked.
- “Same depths” samples leave out the upload: the cost of a redraw when only the
  palette or range changes.
- The palette, device, pipelines, and buffers are initialized outside timed
  samples. Output readback is also outside the timing.
- Three warmups precede 21 samples. The page reports median and p95.
- Before timing, it reads one GPU output and checks every packed pixel against
  the CPU output. A mismatch stops the benchmark.

The shader reads the depths and the palette from storage buffers and writes the
colors straight to its target; the timed path does not read them back.
`putImageData` and WebGPU queue completion do not guarantee that the compositor
has presented the frame. An earlier version colored the pixels in a compute pass
and drew them in a second pass. At 4K it needed a 33 MB color buffer, took 3 to
4 ms longer on an Intel Gen9 GPU and equally long on a Quadro T1000.

Depths go to the GPU through one mapped buffer that is reused, 33 MB at 4K.
Medians of a frame with new depths in headless Chrome 158, in milliseconds:

| Upload | Intel, 1080p | Intel, 4K | T1000, 1080p | T1000, 4K |
|---|---:|---:|---:|---:|
| `queue.writeBuffer` | 12.9 | 35.4 | 8.9 | 23.9 |
| One reused mapped buffer | 8.4 | 22.1 | 5.4 | 12.0 |
| Three of them in turn | 8.3 | 22.0 | 5.1 | 11.7 |

In another run, a new mapped buffer for every frame took 50.1 ms at 4K on the
Intel GPU and 26.7 on the T1000, and `writeBuffer` in pieces of 4 MB 37.6 and 29.8.
The reuse pays off when frames follow each other; a single picture also pays for
creating the buffer.

Uncheck “Draw to canvas” to measure upload plus drawing without presentation,
which is useful for headless SwiftShader runs. The one correctness readback
copies the full frame, so start with 1080p on a device with limited memory.

This is a prototype, not a device result. The WGSL index arithmetic was checked
against relief's CPU pixels for all 8,294,400 generated 4K depths on the host.
Run it on the target iPhone to validate WebGPU pipeline creation, exact output,
and end-to-end timing there.
