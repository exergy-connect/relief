# Local T1000 color lookup benchmark

`bench/color_t1000.py` measures a linear depth-to-palette lookup on a Quadro
T1000 with Max-Q through the installed CUDA driver. It needs Python 3 and
`libcuda.so.1`; it does not need `nvcc`. Run it with:

```sh
python3 bench/color_t1000.py
```

The input depth and 4,096-entry palette stay resident for kernel-only timing.
The palette encodes its index uniquely in each output word. Each measured
variant also gets a separate upload, launch and readback timing. The script
alternates variants for 21 trials, then reports median and p95. Its exact
output check covers every pixel in the deterministic image plus the f32 value
immediately below, at and above each of the 4,097 lookup boundaries.

## T1000 reciprocal experiment

**Hypothesis.** The original kernel performs one f64 division per pixel for
normalization. With fixed bounds 1 and 9, the span is 8, so multiplying by
the exact reciprocal 1/8 should produce the same rounded f64 value while
avoiding that division.

The candidate is a separate PTX entry point. It is specialized to this
power-of-two span; it does not replace relief's general CPU renderer or claim
that reciprocal multiplication is exact for arbitrary ranges. The experiment
checked both kernels against the host reference and required identical output
checksums before timing.

Measured 2026-12-24 on an Intel Core i7-10850H (6 cores) and Quadro T1000 with
Max-Q (4 GiB), driver 595.112.07 / CUDA 13.2. CPU timings are from the repo's
`zig build bench -Doptimize=ReleaseFast` run on the same host with Zig 0.17.1;
the six-task column is the existing parallel renderer. CPU uses the Inlet
palette, while GPU uses the index-encoded palette, so their output checksums
are deliberately not compared.

| Workload | CPU single median | CPU six-task median | GPU divide median (p95) | GPU reciprocal median (p95) | Divide upload + launch + readback | Reciprocal upload + launch + readback | GPU checksum (both) |
|---|---:|---:|---:|---:|---:|---:|---|
| 1920 × 1080 | 4.73 ms | 1.42 ms | 1.039 ms (1.137 ms) | 0.523 ms (0.693 ms) | 3.95 ms | 3.27 ms | `8e6ba19501a78e0e` |
| 3840 × 2160 | 18.37 ms | 6.12 ms | 3.745 ms (4.261 ms) | 1.639 ms (2.146 ms) | 13.79 ms | 12.39 ms | `52a17d5e6841a2aa` |

The reciprocal kernel cut median GPU time by **49.6% at 1080p** and **56.2%
at 4K**, with byte-identical output. A second alternating run put 4K medians
at 3.323 ms for divide and 1.624 ms for reciprocal; the reciprocal result was
stable while the divide result varied with GPU clock state. Transfer-inclusive
time also fell, but remained slower than the CPU six-task render: 3.27 vs
1.42 ms at 1080p and 12.39 vs 6.12 ms at 4K in the latest run. The
specialization is useful when the image is already GPU-resident; this
experiment does not justify moving relief's interactive full-frame path to
the GPU.

The GPU was not held at a fixed clock. `nvidia-smi` showed 300 MHz SM and
405 MHz memory before the run, at about 60 °C. The reported PCIe link was
Gen 1 ×16 at that time. CUDA may raise clocks during timed work. These are
host-specific prototype numbers, not a portable performance claim.
