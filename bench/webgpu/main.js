const status = document.querySelector("#status");
const results = document.querySelector("#results");
const canvas = document.querySelector("#canvas");
const cpuCanvas = document.querySelector("#cpu-canvas");
const button = document.querySelector("#run");
const sizeSelect = document.querySelector("#size");
const presentSelect = document.querySelector("#present");
const SAMPLE_COUNT = 21;
const WARMUPS = 3;

let wasm;
let gpu;
let context;
let cpuContext;
let resources;

function percentile(sorted, fraction) {
    return sorted[Math.min(sorted.length - 1, Math.floor(fraction * sorted.length))];
}

function summary(samples) {
    samples.sort((a, b) => a - b);
    return { median: percentile(samples, 0.5), p95: percentile(samples, 0.95) };
}

function view(ptr, type, count) {
    return new type(wasm.memory.buffer, ptr, count);
}

function buildResources(width, height) {
    resources?.depth.destroy();
    resources?.palette.destroy();
    resources?.output.destroy();
    resources?.params.destroy();
    resources?.readback.destroy();

    const count = width * height;
    const bytes = count * 4;
    const depth = gpu.device.createBuffer({ size: bytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
    const palette = gpu.device.createBuffer({ size: 4096 * 4, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
    const output = gpu.device.createBuffer({ size: bytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
    const params = gpu.device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
    const readback = gpu.device.createBuffer({ size: bytes, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });

    const computeGroup = gpu.device.createBindGroup({
        layout: gpu.compute.getBindGroupLayout(0),
        entries: [
            { binding: 0, resource: { buffer: depth } },
            { binding: 1, resource: { buffer: palette } },
            { binding: 2, resource: { buffer: output } },
            { binding: 3, resource: { buffer: params } },
        ],
    });
    const renderGroup = gpu.device.createBindGroup({
        layout: gpu.render.getBindGroupLayout(0),
        entries: [
            { binding: 3, resource: { buffer: params } },
            { binding: 4, resource: { buffer: output } },
        ],
    });
    resources = { width, height, count, depth, palette, output, params, readback, computeGroup, renderGroup };
    canvas.width = width;
    canvas.height = height;
    cpuCanvas.width = width;
    cpuCanvas.height = height;
    gpu.device.queue.writeBuffer(params, 0, new Uint32Array([width, height, 0, 0]));
}

function encodeFrame(copyForReadback = false, present = true) {
    const encoder = gpu.device.createCommandEncoder();
    const compute = encoder.beginComputePass();
    compute.setPipeline(gpu.compute);
    compute.setBindGroup(0, resources.computeGroup);
    compute.dispatchWorkgroups(Math.ceil(resources.count / 256));
    compute.end();

    if (present) {
        const pass = encoder.beginRenderPass({
            colorAttachments: [{
                view: context.getCurrentTexture().createView(),
                clearValue: { r: 0, g: 0, b: 0, a: 1 },
                loadOp: "clear",
                storeOp: "store",
            }],
        });
        pass.setPipeline(gpu.render);
        pass.setBindGroup(0, resources.renderGroup);
        pass.draw(3);
        pass.end();
    }
    if (copyForReadback) encoder.copyBufferToBuffer(resources.output, 0, resources.readback, 0, resources.count * 4);
    gpu.device.queue.submit([encoder.finish()]);
}

async function timeGpu(depths, present) {
    const samples = [];
    for (let i = 0; i < WARMUPS + SAMPLE_COUNT; i++) {
        const start = performance.now();
        gpu.device.queue.writeBuffer(resources.depth, 0, depths);
        encodeFrame(false, present);
        await gpu.device.queue.onSubmittedWorkDone();
        if (i >= WARMUPS) samples.push(performance.now() - start);
    }
    return summary(samples);
}

function timeCpu(image) {
    const samples = [];
    for (let i = 0; i < WARMUPS + SAMPLE_COUNT; i++) {
        const start = performance.now();
        if (wasm.render_cpu() !== 0) throw new Error("relief CPU render failed");
        cpuContext.putImageData(image, 0, 0);
        const elapsed = performance.now() - start;
        if (i >= WARMUPS) samples.push(elapsed);
    }
    return summary(samples);
}

async function verifyOutput(cpuPixels) {
    gpu.device.queue.writeBuffer(resources.depth, 0, view(wasm.depth_ptr(), Float32Array, resources.count));
    encodeFrame(true, false);
    await gpu.device.queue.onSubmittedWorkDone();
    await resources.readback.mapAsync(GPUMapMode.READ);
    const actual = new Uint32Array(resources.readback.getMappedRange());
    let mismatches = 0;
    let first = -1;
    for (let i = 0; i < resources.count; i++) {
        if (actual[i] !== cpuPixels[i]) {
            mismatches++;
            if (first < 0) first = i;
        }
    }
    resources.readback.unmap();
    return { mismatches, first };
}

async function run() {
    button.disabled = true;
    results.textContent = "Preparing WASM input and GPU resources…";
    try {
        const [width, height] = sizeSelect.value === "4k" ? [3840, 2160] : [1920, 1080];
        if (wasm.setup(width, height) !== 0) throw new Error("WASM input allocation failed");
        const count = width * height;
        const depths = view(wasm.depth_ptr(), Float32Array, count);
        const pixelPtr = wasm.pixels_ptr();
        const cpuPixels = view(pixelPtr, Uint32Array, count);
        const cpuBytes = view(pixelPtr, Uint8ClampedArray, count * 4);
        const rgb = view(wasm.palette_ptr(), Uint8Array, 4096 * 3);

        if (wasm.render_cpu() !== 0) throw new Error("relief CPU reference render failed");
        const packedPalette = new Uint32Array(4096);
        for (let i = 0; i < 4096; i++) packedPalette[i] = rgb[i * 3] | (rgb[i * 3 + 1] << 8) | (rgb[i * 3 + 2] << 16);
        buildResources(width, height);
        gpu.device.queue.writeBuffer(resources.palette, 0, packedPalette);
        cpuCanvas.hidden = true;
        const includePresentation = presentSelect.checked;
        canvas.hidden = !includePresentation;

        const check = await verifyOutput(cpuPixels);
        if (check.mismatches !== 0) {
            results.textContent = `Correctness check failed: ${check.mismatches} pixels differ; first at pixel ${check.first}. Timing was not run.`;
            return;
        }
        canvas.hidden = true;
        cpuCanvas.hidden = false;
        const cpuImage = new ImageData(cpuBytes, width, height);
        const cpu = timeCpu(cpuImage);
        cpuCanvas.hidden = true;
        canvas.hidden = !includePresentation;
        const webgpu = await timeGpu(depths, includePresentation);
        results.textContent = [
            `${width} × ${height}, exact output match`,
            `CPU WASM render + canvas upload: median ${cpu.median.toFixed(2)} ms, p95 ${cpu.p95.toFixed(2)} ms`,
            `WebGPU depth upload + compute${includePresentation ? " + canvas pass" : ""} + queue completion: median ${webgpu.median.toFixed(2)} ms, p95 ${webgpu.p95.toFixed(2)} ms`,
            `End-to-end ratio: ${(cpu.median / webgpu.median).toFixed(2)}×`,
            `The CPU timing includes canvas upload. The correctness readback is outside timed samples.`,
        ].join("\n");
        canvas.hidden = false;
    } catch (error) {
        results.textContent = `${error.name}: ${error.message}`;
    } finally {
        button.disabled = false;
    }
}

async function initialize() {
    if (!navigator.gpu) throw new Error("WebGPU is unavailable. Use Safari 26 or later on iOS 26 or later over HTTPS.");
    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) throw new Error("No WebGPU adapter was returned.");
    const device = await adapter.requestDevice();
    context = canvas.getContext("webgpu");
    if (!context) throw new Error("Could not create a WebGPU canvas context.");
    const format = navigator.gpu.getPreferredCanvasFormat();
    context.configure({ device, format, alphaMode: "opaque" });
    cpuContext = cpuCanvas.getContext("2d", { alpha: false });
    if (!cpuContext) throw new Error("Could not create the CPU reference canvas.");
    const source = await fetch("./shader.wgsl").then((r) => {
        if (!r.ok) throw new Error(`Could not load shader.wgsl (${r.status})`);
        return r.text();
    });
    const module = device.createShaderModule({ code: source });
    const compute = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "colorize" } });
    const render = device.createRenderPipeline({
        layout: "auto",
        vertex: { module, entryPoint: "fullscreen" },
        fragment: { module, entryPoint: "present", targets: [{ format }] },
        primitive: { topology: "triangle-list" },
    });
    gpu = { device, compute, render };

    const response = await fetch("../../zig-out/relief-webgpu-bench.wasm");
    if (!response.ok) throw new Error(`Could not load WASM module (${response.status}); run bench/webgpu/build.sh first.`);
    const { instance } = await WebAssembly.instantiateStreaming(response, {});
    wasm = instance.exports;
    if (!(wasm.memory instanceof WebAssembly.Memory)) throw new Error("WASM module did not export memory.");
    status.textContent = "WebGPU ready. Output will be checked pixel-for-pixel before timings are shown.";
    button.disabled = false;
}

button.addEventListener("click", () => void run());
initialize().catch((error) => {
    status.textContent = `${error.name}: ${error.message}`;
});
