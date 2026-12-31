import { cases, load, measure, pixels, sizes, time } from "./cases.js";

const status = document.querySelector("#status");
const table = document.querySelector("#results");
const rows = table.querySelector("tbody");
const canvas = document.querySelector("#canvas");
const button = document.querySelector("#run");
const sizeSelect = document.querySelector("#size");
const baseline = new URLSearchParams(location.search).get("baseline");

let modules;
let context;

async function fetched(path) {
    const response = await fetch(path);
    if (!response.ok) throw new Error(`Could not load ${path} (${response.status}); run bench/wasm/build.sh first.`);
    return load(await response.arrayBuffer());
}

function show(name, [now, before], checksum) {
    const change = before ? `${((now.median / before.median - 1) * 100).toFixed(0)}%` : "";
    const cells = [name, now.median.toFixed(2), before?.median.toFixed(2) ?? "", change, now.p95.toFixed(2), checksum];
    const row = rows.insertRow();
    for (const cell of cells) row.insertCell().textContent = cell;
}

/** Let the page show what it has. */
const painted = () => new Promise((resolve) => setTimeout(resolve, 0));

async function run() {
    button.disabled = true;
    rows.replaceChildren();
    table.hidden = false;
    try {
        const [width, height] = sizes[sizeSelect.value];
        for (const [i, item] of cases.entries()) {
            status.textContent = `${i + 1} of ${cases.length + 1}: ${item.name}`;
            await painted();
            const { name, times, checksum } = measure(modules, item, width, height);
            show(name, times, checksum);
        }
        status.textContent = "Canvas upload";
        await painted();
        canvas.width = width;
        canvas.height = height;
        const uploads = modules.map((wasm) => {
            const image = new ImageData(pixels(wasm, width, height), width, height);
            return () => context.putImageData(image, 0, 0);
        });
        show("Canvas upload alone", time(uploads), "");
        canvas.hidden = false;
        status.textContent = `Done: ${width} × ${height}. All pixels and all palette thresholds match the scalar sampler.`;
    } catch (error) {
        status.textContent = `${error.name}: ${error.message}`;
    } finally {
        button.disabled = false;
    }
}

async function initialize() {
    modules = [await fetched("../../zig-out/relief-wasm-bench.wasm")];
    if (baseline) modules.push(await fetched(baseline));
    context = canvas.getContext("2d", { alpha: false });
    if (!context) throw new Error("Could not create a 2D canvas context.");
    status.textContent = `WASM ready${baseline ? `, with ${baseline} as the baseline` : ""}. Choose a frame size and run the benchmark.`;
    button.disabled = false;
}

button.addEventListener("click", () => void run());
initialize().catch((error) => {
    status.textContent = `${error.name}: ${error.message}`;
});
