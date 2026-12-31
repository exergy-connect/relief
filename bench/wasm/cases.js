// The cases, how they are timed and how they are checked. The page (main.js)
// and Node (run.mjs) both use this.
const Scene = { noise: 0, surface: 1, distant: 2 };
const Curve = { linear: 0, square: 1, gamma: 2, inverse: 3, log: 4, custom: 5, equalized: 6 };

export const sizes = { "1080p": [1920, 1080], "4k": [3840, 2160] };

export const cases = [
    // Random depths in a range that nothing falls outside: the first benchmark.
    { name: "Linear, fixed range, noise", scene: "noise", curve: "linear", fixed: true },
    { name: "Linear, fixed range", curve: "linear", fixed: true },
    { name: "Linear", curve: "linear" },
    { name: "Linear, reversed", curve: "linear", reverse: true },
    { name: "Linear, masked", curve: "linear", masked: true },
    { name: "Linear, 1000 from zero", scene: "distant", curve: "linear" },
    { name: "Gamma 2", curve: "square" },
    { name: "Gamma 2.2", curve: "gamma" },
    { name: "Inverse depth", curve: "inverse" },
    { name: "Log depth", curve: "log" },
    { name: "Custom curve", curve: "custom" },
    { name: "Equalized", curve: "equalized" },
    { name: "Finding the range", curve: "linear", run: "fitRange" },
];

const warmups = 3, most = 21, least = 7, budget = 1500;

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

function summary(samples) {
    samples.sort((a, b) => a - b);
    return { median: samples[samples.length >> 1], p95: samples[Math.floor(samples.length * 0.95)] };
}

/**
 * Time one function per module, taking turns, so that a clock change or a busy
 * moment meets all of them. Slow ones get fewer samples.
 */
export function time(functions) {
    const samples = functions.map(() => []);
    let spent = 0;
    for (let i = 0; i < warmups + most && (i < warmups + least || spent < budget * functions.length); i++) {
        for (let k = 0; k < functions.length; k++) {
            const j = (i + k) % functions.length;
            const start = performance.now();
            functions[j]();
            const elapsed = performance.now() - start;
            spent += elapsed;
            if (i >= warmups) samples[j].push(elapsed);
        }
    }
    return samples.map((s) => ({ count: s.length, ...summary(s) }));
}

/**
 * Check a case against the scalar sampler in every module, then time it.
 * `modules` hold the build to measure and, optionally, a baseline.
 */
export function measure(modules, item, width, height) {
    let output = "";
    for (const wasm of modules) {
        must(wasm.setup(width, height, Scene[item.scene ?? "surface"]), "setup");
        must(wasm.configure(Curve[item.curve], +!item.fixed, +!!item.reverse, +!!item.masked), "configure");
        if (item.run) continue;
        const near = wasm.checkThresholds();
        must(wasm.render(), "render");
        const wrong = wasm.mismatches();
        if (wrong + near > 0) throw new Error(`${item.name}: ${wrong} pixels and ${near} threshold depths differ from the scalar sampler`);
        const sum = checksum(pixels(wasm, width, height));
        if (output && sum !== output) throw new Error(`${item.name}: the two builds' pictures differ`);
        output = sum;
    }
    const run = item.run ?? "render";
    return { name: item.name, checksum: output, times: time(modules.map((wasm) => () => must(wasm[run](), run))) };
}
