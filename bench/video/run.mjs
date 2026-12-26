// Run the benchmark in Node:
//   node bench/video/run.mjs [--size 1080p|4k] [--clip name] [--baseline old.wasm] [new.wasm]
import { readFile } from "node:fs/promises";
import { parseArgs } from "node:util";
import { clips, load, measure, sizes } from "./cases.js";

const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: { size: { type: "string", default: "1080p" }, clip: { type: "string", multiple: true }, baseline: { type: "string" } },
});
if (!sizes[values.size]) throw new Error(`--size is one of ${Object.keys(sizes).join(", ")}`);
const [width, height] = sizes[values.size];
const built = positionals[0] ?? new URL("../../zig-out/relief-video-bench.wasm", import.meta.url);
const modules = [await load(await readFile(built))];
if (values.baseline) modules.push(await load(await readFile(values.baseline)));

const ms = (v) => v.toFixed(1).padStart(8);
console.log(`${width} x ${height}, Node ${process.versions.node}, 30 frames, ms per frame`);
console.log(["Clip".padEnd(20), "full", "keyed", "speedup", "keyed p95", "keys", "redrawn", "checksum"].map((s, i) => (i ? s.padStart(9) : s)).join(" "));
for (const item of clips.filter((c) => !values.clip || values.clip.includes(c.clip))) {
    const { name, checksum, results } = measure(modules, item, width, height);
    results.forEach(({ keyFrames, full }, i) => {
        console.log([
            (i ? `  baseline` : name).padEnd(20),
            ms(full.mean).padStart(9),
            ms(keyFrames.mean).padStart(9),
            `${(full.mean / keyFrames.mean).toFixed(1)}x`.padStart(9),
            ms(keyFrames.p95).padStart(9),
            String(keyFrames.keys).padStart(9),
            `${(keyFrames.redrawn * 100).toFixed(0)}%`.padStart(9),
            (i ? "" : checksum).padStart(9),
        ].join(" "));
    });
}
