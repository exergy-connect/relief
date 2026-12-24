# Local T1000 color lookup benchmark

`bench/color_t1000.py` measures a linear depth-to-palette lookup on a Quadro
T1000 with Max-Q through the installed CUDA driver. It needs Python 3 and
`libcuda.so.1`; it does not need `nvcc`. Run it with:

```sh
python3 bench/color_t1000.py
```

The CUDA kernel reads f32 depth, performs the renderer's f64 normalization and
4096-entry index calculation, then writes one packed RGBA value. The test
palette encodes each index uniquely. Every output pixel is checked against a
host reference before timing. Twenty-one CUDA-event trials follow a warm-up;
the script reports median and p95 kernel time. A separate wall-clock sample
includes depth upload, launch, output readback and synchronization. The
palette stays resident, as it would when reused across frames. Masking, row
padding and non-linear transfers are not included.

## Result on this host

Measured 2026-12-24 on an Intel Core i7-10850H (6 cores) and Quadro T1000 with
Max-Q (4 GiB). The driver was 595.112.07 / CUDA 13.2. The CUDA event medians
were stable across two runs. Dense CPU results below are from `zig build
bench -Doptimize=ReleaseFast` on the same host; those CPU cases use relief's
Inlet palette. GPU validation used the index-encoded palette described above,
so timings compare the lookup work, while output checksums are not comparable.

| Workload | CPU single median | CPU parallel median | T1000 kernel median (p95) | T1000 upload + launch + readback | GPU output checksum |
|---|---:|---:|---:|---:|---|
| 1920 × 1080 | 5.98 ms | 3.24 ms | 1.03 ms (1.08 ms) | 3.66 ms | `ce113d48fb251947` |
| 3840 × 2160 | 38.79 ms | 6.97 ms | 4.10 ms (4.75 ms) | 14.65 ms | `f5807fd91908831a` |

The kernel-only result is faster than the CPU render in this run. A full-frame
round trip is slower than the CPU's parallel render at both sizes. This
supports relief's existing rule to keep accelerator data resident and count
packing and transfers in end-to-end measurements. A useful follow-up would
benchmark repeated resident frames and a tiled GPU palette layout, while
keeping an explicit CPU fallback for small or PCIe-bound updates.

The GPU was not held at a fixed clock. `nvidia-smi` showed 300 MHz SM and
405 MHz memory before the run, at about 60 °C. The reported PCIe link was
Gen 1 ×16 at that time. CUDA may raise clocks during the timed work. These
are host-specific prototype numbers, not a portable performance claim.
