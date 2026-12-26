import { clips, load, measure, pixels, sizes } from "./cases.js";
import { compare, drawOnGpu, initGpu, shadeOnGpu } from "./gpu.js";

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
    gpuButton.disabled = false;
}

const gpuStatus = document.querySelector("#gpu-status");
const gpuTable = document.querySelector("#gpu-results");
const gpuRows = gpuTable.querySelector("tbody");
const gpuButton = document.querySelector("#gpu-run");
const Clip = { still: 0, object: 1, ripple: 2, pan: 3, cut: 4, noise: 5 };
const gpuCanvas = document.querySelector("#gpu-canvas");
let gpu;
let gpuContext;

function medianOf(run, count) {
    const times = [];
    for (let k = 0; k < count; k++) {
        const start = performance.now();
        run();
        times.push(performance.now() - start);
    }
    times.sort((a, b) => a - b);
    return times[times.length >> 1];
}

function must(code, what) {
    if (code !== 0) throw new Error(`${what} failed (${code})`);
}

async function runGpu() {
    gpuButton.disabled = true;
    button.disabled = true;
    gpuRows.replaceChildren();
    gpuTable.hidden = false;
    try {
        gpu ??= await initGpu();
        const wasm = modules[0];
        const [width, height] = sizes[sizeSelect.value];
        gpuCanvas.width = width;
        gpuCanvas.height = height;
        gpuCanvas.hidden = false;
        gpuContext ??= gpuCanvas.getContext("webgpu");
        gpuContext.configure({ device: gpu.device, format: gpu.format, alphaMode: "opaque" });
        for (const [i, item] of clips.entries()) {
            gpuStatus.textContent = `${i + 1} of ${clips.length}: ${item.name} on ${gpu.name}`;
            await painted();
            must(wasm.setup(width, height, Clip[item.clip]), "setup");
            must(wasm.start(1), "start");
            must(wasm.prepare(0), "prepare");
            must(wasm.process(), "process");
            must(wasm.colorOnly(), "colorOnly");
            must(wasm.gpuTable(), "gpuTable");
            must(wasm.gpuColorTable(), "gpuColorTable");
            const shadeCpu = medianOf(() => must(wasm.shadeOnly(), "shadeOnly"), 5);
            const bothCpu = medianOf(() => {
                must(wasm.colorOnly(), "colorOnly");
                must(wasm.shadeOnly(), "shadeOnly");
            }, 5);
            const result = await shadeOnGpu(gpu, wasm, width, height, 10);
            const drawn = await drawOnGpu(gpu, wasm, width, height, 10, gpuContext);
            const want = pixels(wasm, width, height);
            const a = compare(result.pixels, want);
            const b = compare(drawn.pixels, want);
            const cells = [item.name, shadeCpu.toFixed(1), result.compute.toFixed(2), result.round.toFixed(1),
                bothCpu.toFixed(1), drawn.draw.toFixed(1), `${a.far} / ${b.far}`, `${a.most} / ${b.most}`];
            const row = gpuRows.insertRow();
            for (const cell of cells) row.insertCell().textContent = cell;
        }
        gpuStatus.textContent = `Done: ${width} × ${height} on ${gpu.name}. A handful of channels off by more than 1 means a shadow edge fell on the other side of a pixel; many means a bug.`;
    } catch (error) {
        gpuStatus.textContent = `${error.name}: ${error.message}`;
    } finally {
        gpuButton.disabled = false;
        button.disabled = false;
    }
}

button.addEventListener("click", () => void run());
gpuButton.addEventListener("click", () => void runGpu());
initialize().catch((error) => {
    status.textContent = `${error.name}: ${error.message}`;
});
