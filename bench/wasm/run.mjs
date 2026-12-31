// Run the benchmark in Node:
//   node bench/wasm/run.mjs [--size 1080p|4k] [--baseline old.wasm] [new.wasm]
import { readFile } from "node:fs/promises";
import { parseArgs } from "node:util";
import { cases, load, measure, sizes } from "./cases.js";

const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: { size: { type: "string", default: "1080p" }, baseline: { type: "string" } },
});
if (!sizes[values.size]) throw new Error(`--size is one of ${Object.keys(sizes).join(", ")}`);
const [width, height] = sizes[values.size];
const built = positionals[0] ?? new URL("../../zig-out/relief-wasm-bench.wasm", import.meta.url);
const modules = [await load(await readFile(built))];
if (values.baseline) modules.push(await load(await readFile(values.baseline)));

console.log(`${width} x ${height}, Node ${process.versions.node}, median ms${values.baseline ? ", baseline, change" : ""}, p95, pixel checksum`);
for (const item of cases) {
    const { name, checksum, times: [now, before] } = measure(modules, item, width, height);
    const change = before ? [before.median.toFixed(2).padStart(9), `${((now.median / before.median - 1) * 100).toFixed(0)}%`.padStart(6)] : [];
    console.log([name.padEnd(28), now.median.toFixed(2).padStart(8), ...change, now.p95.toFixed(2).padStart(9), checksum.padStart(10)].join(" "));
}
