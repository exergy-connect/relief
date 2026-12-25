const status = document.querySelector("#status");
const results = document.querySelector("#results");
const canvas = document.querySelector("#canvas");
const button = document.querySelector("#run");
const sizeSelect = document.querySelector("#size");
const SAMPLE_COUNT = 21;
const WARMUPS = 3;

let wasm;
let context;

function summary(samples) {
    samples.sort((a, b) => a - b);
    return { median: samples[Math.floor(samples.length / 2)], p95: samples[Math.floor(samples.length * 0.95)] };
}

function view(ptr, type, count) {
    return new type(wasm.memory.buffer, ptr, count);
}

function measure(renderName, image) {
    const samples = [];
    for (let i = 0; i < WARMUPS + SAMPLE_COUNT; i++) {
        const start = performance.now();
        if (wasm[renderName]() !== 0) throw new Error("relief render failed");
        if (image) context.putImageData(image, 0, 0);
        const elapsed = performance.now() - start;
        if (i >= WARMUPS) samples.push(elapsed);
    }
    return summary(samples);
}

function checksum(pixels) {
    let hash = 0x811c9dc5;
    for (let i = 0; i < pixels.length; i++) {
        hash ^= pixels[i];
        hash = Math.imul(hash, 0x01000193);
    }
    return (hash >>> 0).toString(16).padStart(8, "0");
}

function adjacentF32(value, direction) {
    const bits = new Uint32Array(1);
    const number = new Float32Array(bits.buffer);
    number[0] = value;
    if (number[0] === 0) bits[0] = direction < 0 ? 0x80000001 : 1;
    else bits[0] += (number[0] > 0) === (direction > 0) ? 1 : -1;
    return number[0];
}

function verifyBoundaries() {
    const values = [];
    for (let i = 0; i < 4095; i++) {
        const boundary = 1 + (i + 0.5) * 8 / 4095;
        const center = Math.fround(boundary);
        values.push(adjacentF32(center, -1), center, adjacentF32(center, 1));
    }
    values.push(-Infinity, -1, 0, 1, 9, 10, Infinity, NaN);
    const width = 128;
    const height = 128;
    if (wasm.setup(width, height) !== 0) throw new Error("WASM boundary-test allocation failed");
    const count = width * height;
    const depths = view(wasm.depth_ptr(), Float32Array, count);
    const flags = view(wasm.flags_ptr(), Uint8Array, count);
    for (let i = 0; i < count; i++) depths[i] = values[i % values.length];
    for (let i = 0; i < count; i++) flags[i] = i % 5 === 0 ? 0 : 1;
    const pixels = view(wasm.pixels_ptr(), Uint8Array, count * 4);
    if (wasm.render_reference() !== 0) throw new Error("reference boundary render failed");
    const reference = pixels.slice();
    if (wasm.render() !== 0) throw new Error("optimized boundary render failed");
    for (let i = 0; i < pixels.length; i++) {
        if (pixels[i] !== reference[i]) throw new Error(`boundary mismatch at byte ${i}`);
    }
    for (const reverse of [0, 1]) {
        if (wasm.render_masked_reference(reverse) !== 0) throw new Error("masked reference render failed");
        const maskedReference = pixels.slice();
        if (wasm.render_masked(reverse) !== 0) throw new Error("masked optimized render failed");
        for (let i = 0; i < pixels.length; i++) {
            if (pixels[i] !== maskedReference[i]) throw new Error(`masked/reverse mismatch at byte ${i}`);
        }
    }
}

async function run() {
    button.disabled = true;
    results.textContent = "Rendering and measuring…";
    try {
        const [width, height] = sizeSelect.value === "4k" ? [3840, 2160] : [1920, 1080];
        verifyBoundaries();
        if (wasm.setup(width, height) !== 0) throw new Error("WASM input allocation failed");
        const count = width * height;
        const pixels = view(wasm.pixels_ptr(), Uint8ClampedArray, count * 4);
        canvas.width = width;
        canvas.height = height;
        const image = new ImageData(pixels, width, height);

        if (wasm.render_reference() !== 0) throw new Error("relief scalar reference render failed");
        const reference = pixels.slice();
        const outputHash = checksum(reference);
        if (wasm.render() !== 0) throw new Error("optimized relief render failed");
        let mismatches = 0;
        let first = -1;
        for (let i = 0; i < pixels.length; i++) {
            if (pixels[i] !== reference[i]) {
                mismatches++;
                if (first < 0) first = i;
            }
        }
        if (mismatches !== 0) throw new Error(`optimized renderer differs at ${mismatches} bytes; first byte ${first}`);
        const renderOnly = measure("render", null);
        const withCanvas = measure("render", image);
        results.textContent = [
            `${width} × ${height}, exact output match, Inlet palette, deterministic depths`,
            `WASM render: median ${renderOnly.median.toFixed(2)} ms, p95 ${renderOnly.p95.toFixed(2)} ms`,
            `WASM render + canvas upload: median ${withCanvas.median.toFixed(2)} ms, p95 ${withCanvas.p95.toFixed(2)} ms`,
            `Pixel checksum: ${outputHash}`,
            `Exact check: all pixels, 12,293 threshold/edge/exception values, and masked forward/reverse variants matched.`,
            `${WARMUPS} warmups, ${SAMPLE_COUNT} timed samples; setup and allocation excluded.`,
        ].join("\n");
        canvas.hidden = false;
    } catch (error) {
        results.textContent = `${error.name}: ${error.message}`;
    } finally {
        button.disabled = false;
    }
}

async function initialize() {
    const response = await fetch("../../zig-out/relief-wasm-bench.wasm");
    if (!response.ok) throw new Error(`Could not load WASM (${response.status}); run bench/wasm/build.sh first.`);
    const { instance } = await WebAssembly.instantiateStreaming(response, {});
    wasm = instance.exports;
    if (!(wasm.memory instanceof WebAssembly.Memory)) throw new Error("WASM module did not export memory.");
    context = canvas.getContext("2d", { alpha: false });
    if (!context) throw new Error("Could not create a 2D canvas context.");
    status.textContent = "WASM ready. Choose a frame size and run the benchmark.";
    button.disabled = false;
}

button.addEventListener("click", () => void run());
initialize().catch((error) => {
    status.textContent = `${error.name}: ${error.message}`;
});
