// The clips, how they are timed and how they are checked. The page (main.js)
// and Node (run.mjs) both use this.
const Clip = { still: 0, object: 1, ripple: 2, pan: 3, cut: 4, noise: 5 };
const Mode = { keyFrames: 0, full: 1 };

export const sizes = { "1080p": [1920, 1080], "4k": [3840, 2160] };

export const clips = [
    { name: "Still", clip: "still" },
    { name: "Moving object", clip: "object" },
    { name: "Ripple in a quarter", clip: "ripple" },
    { name: "Pan", clip: "pan" },
    { name: "Scene cut", clip: "cut" },
    { name: "Noise", clip: "noise" },
];

/** Compile a module's bytes. */
export async function load(bytes) {
    const { instance } = await WebAssembly.instantiate(bytes, {});
    return instance.exports;
}

function must(code, what) {
    if (code !== 0) throw new Error(`${what} failed (${code})`);
}

function checksum(pixels) {
    let hash = 0x811c9dc5;
    for (let i = 0; i < pixels.length; i++) {
        hash ^= pixels[i];
        hash = Math.imul(hash, 0x01000193);
    }
    return (hash >>> 0).toString(16).padStart(8, "0");
}

export function pixels(wasm, width, height) {
    return new Uint8ClampedArray(wasm.memory.buffer, wasm.pixelsAt(), width * height * 4);
}

/**
 * Run the clip once in a mode. Making each frame's depths is not timed.
 * With `checked`, compare every frame with a full render (not timed).
 */
function pass(wasm, mode, checked) {
    must(wasm.start(Mode[mode]), "start");
    const times = [];
    let keys = 0, drawn = 0, tiles = 0, wrong = 0;
    for (let f = 0; f < wasm.frames(); f++) {
        must(wasm.prepare(f), "prepare");
        const begin = performance.now();
        must(wasm.process(), "process");
        times.push(performance.now() - begin);
        keys += wasm.lastKey();
        drawn += wasm.lastDrawn();
        tiles += wasm.tileCount();
        if (checked) wrong += wasm.mismatches();
    }
    const sorted = [...times].sort((a, b) => a - b);
    return {
        mean: times.reduce((a, b) => a + b, 0) / times.length,
        median: sorted[sorted.length >> 1],
        p95: sorted[Math.floor(sorted.length * 0.95)],
        keys,
        redrawn: drawn / tiles,
        wrong,
    };
}

/**
 * Check a clip in key-frame mode against full renders in every module, then
 * time key frames and full frames. `modules` hold the build to measure and,
 * optionally, a baseline. Each module times both modes in turn.
 */
export function measure(modules, item, width, height) {
    let output = "";
    const results = [];
    for (const wasm of modules) {
        must(wasm.setup(width, height, Clip[item.clip]), "setup");
        const checked = pass(wasm, "keyFrames", true);
        if (checked.wrong > 0) throw new Error(`${item.name}: ${checked.wrong} pixels differ from full renders`);
        const sum = checksum(pixels(wasm, width, height));
        if (output && sum !== output) throw new Error(`${item.name}: the two builds' pictures differ`);
        output = sum;
        const keyFrames = pass(wasm, "keyFrames", false);
        const full = pass(wasm, "full", false);
        results.push({ keyFrames, full });
    }
    return { name: item.name, checksum: output, results };
}
