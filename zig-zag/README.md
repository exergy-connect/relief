# zig-zag benchmarks

These benchmarks run with zig-zag,
a private tool. It compares the working tree with the last commit in turns,
and accepts a change only if the output is still right. `zig build` and
`zig build test` do not use this folder.

| Benchmark | What it times | Checked against |
|---|---|---|
| `shade smooth` | `shade.factorsInto` with cast shadows, on a smooth surface | `src/shade_reference.zig`, byte for byte |
| `shade objects` | The same, with sharp-edged boxes in front of the surface | The same |
| `shade noise` | The same, with random depths | The same |
| `shade colors` | `shade.applyFactors`: darkening the colors | Rounding each channel by itself |

All use 1024 x 512 pixels and one thread. Start zig-zag in the root of this
repository and have it run one of them by name:

```sh
zig-zag --root . --web 8765 -- zig build test
```

The progress page is then at `http://127.0.0.1:8765/`.

A change to a benchmark has to be committed before it can be used to compare
anything else. zig-zag finds modules by name in `src/`, so import a source
file as `@import("name")`, not by its path.
