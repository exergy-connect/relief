# Local T1000 color lookup benchmark

`bench/color_t1000.py` measures a linear depth-to-palette lookup on a Quadro
T1000 with Max-Q through the CUDA driver API. It needs Python 3 and
`libcuda.so.1`; it does not need `nvcc`. Run it with:

```sh
python3 bench/color_t1000.py
```

The kernel matches relief's linear index calculation: clamp the normalized
depth, then select `round(t × 4095)`. It reads f32 depth and writes one packed
RGBA word from a 4,096-entry palette. The palette assigns a distinct word to
each index. Before timing, the script checks every output against a host
reference, including f32 values immediately below, at and above all 4,095
index transition points. The palette remains resident. Kernel times use CUDA
events; the separate wall time includes one depth upload, launch, output
readback and synchronization.

## Measurements

Measured on 2026-12-24 with an Intel Core i7-10850H (6 cores) and Quadro T1000
with Max-Q (4 GiB), driver 595.112.07 / CUDA 13.2. Each GPU run has three
warm-ups and 21 timed samples. The table gives two GPU runs to show their
spread. CPU values are from `zig build bench -Doptimize=ReleaseFast` on the
same host with Zig 0.17.1. CPU uses the repo's Inlet palette; GPU uses the
index-encoded palette, so output checksums differ even though index selection
matches.

| Workload | CPU single median | CPU six-task median | T1000 kernel median, run 1 / 2 | T1000 kernel p95, run 1 / 2 | Upload + launch + readback, run 1 / 2 | GPU checksum |
|---|---:|---:|---:|---:|---:|---|
| 1920 × 1080 | 4.73 ms | 1.42 ms | 1.107 / 1.101 ms | 1.239 / 1.200 ms | 4.267 / 3.782 ms | `c208a8d05894edfc` |
| 3840 × 2160 | 18.37 ms | 6.12 ms | 3.455 / 3.472 ms | 4.512 / 4.730 ms | 20.606 / 17.661 ms | `192c7d23dc9f37d5` |

The isolated GPU kernel is faster than the six-task CPU call in these runs.
The full transfer-inclusive path is slower at both sizes. This benchmark
therefore does not show an end-to-end improvement for relief's renderer; it
shows the kernel cost separately from the cost of moving a frame across PCIe.
The reported PCIe link was Gen 1 ×16, and GPU clocks were not fixed, so these
measurements describe this host and setup only.

## Reciprocal normalization

The script also times a second kernel that multiplies by the reciprocal of the
span instead of dividing by it. The benchmark's span is 8, a power of two, so
1/8 is exact and both kernels round to the same `f64`. This does not hold for
arbitrary ranges, and relief's renderer keeps the division. Both kernels pass
the check described above and give the same checksums.

Measured on 2026-12-31 on the same host and driver, with a PCIe Gen 3 ×16 link.
The two kernels take turns, with three warm-ups and 21 timed samples each. GPU
clocks were not fixed. Values are for run 1 / run 2.

| Workload | Divide, kernel median | Reciprocal, kernel median | Divide, upload + launch + readback | Reciprocal, upload + launch + readback |
|---|---:|---:|---:|---:|
| 1920 × 1080 | 1.099 / 1.102 ms | 0.595 / 0.597 ms | 3.428 / 3.488 ms | 2.994 / 2.843 ms |
| 3840 × 2160 | 3.337 / 3.341 ms | 1.803 / 1.804 ms | 12.975 / 12.565 ms | 11.388 / 11.323 ms |

The reciprocal cuts the kernel's median by 46% at both sizes. With the
transfers, both kernels remain slower than the six-task CPU times above, so this
helps only when the depth is already on the GPU.
