import { clips, load, measure, pixels, sizes } from "./cases.js";

const status = document.querySelector("#status");
const table = document.querySelector("#results");
const rows = table.querySelector("tbody");
const canvas = document.querySelector("#canvas");
const button = document.querySelector("#run");
const sizeSelect = document.querySelector("#size");
const baseline = new URLSearchParams(location.search).get("baseline");

let modules;

async function fetched(path) {
    const response = await fetch(path);
    if (!response.ok) throw new Error(`Could not load ${path} (${response.status}); run bench/video/build.sh first.`);
    return load(await response.arrayBuffer());
}

function show(name, { keyFrames, full }, checksum) {
    const cells = [
        name,
        full.mean.toFixed(1),
        keyFrames.mean.toFixed(1),
        `${(full.mean / keyFrames.mean).toFixed(1)}×`,
        keyFrames.p95.toFixed(1),
        keyFrames.keys,
        `${(keyFrames.redrawn * 100).toFixed(0)}%`,
        checksum,
    ];
    const row = rows.insertRow();
    for (const cell of cells) row.insertCell().textContent = cell;
}

const painted = () => new Promise((resolve) => setTimeout(resolve, 0));

async function run() {
    button.disabled = true;
    rows.replaceChildren();
    table.hidden = false;
    try {
        const [width, height] = sizes[sizeSelect.value];
        for (const [i, item] of clips.entries()) {
            status.textContent = `${i + 1} of ${clips.length}: ${item.name}`;
            await painted();
            const { name, results, checksum } = measure(modules, item, width, height);
            results.forEach((result, k) => show(k ? `${name}, baseline` : name, result, k ? "" : checksum));
        }
        canvas.width = width;
        canvas.height = height;
        canvas.getContext("2d", { alpha: false }).putImageData(new ImageData(pixels(modules[0], width, height), width, height), 0, 0);
        canvas.hidden = false;
        status.textContent = `Done: ${width} × ${height}. Every key-frame picture matches a full render and full shading.`;
    } catch (error) {
        status.textContent = `${error.name}: ${error.message}`;
    } finally {
        button.disabled = false;
    }
}

async function initialize() {
    modules = [await fetched("../../zig-out/relief-video-bench.wasm")];
    if (baseline) modules.push(await fetched(baseline));
    status.textContent = `WASM ready${baseline ? `, with ${baseline} as the baseline` : ""}. Choose a frame size and run the benchmark.`;
    button.disabled = false;
}

button.addEventListener("click", () => void run());
initialize().catch((error) => {
    status.textContent = `${error.name}: ${error.message}`;
});
