// WebGPU shading for the relief-video page: the same shading and cast shadows
// as the WASM module, compared within one shade per channel.

/** A WebGPU device and the shading pipeline, or an error explaining why not. */
export async function initGpu() {
    if (!navigator.gpu) throw new Error("WebGPU is not available in this browser.");
    const adapter = await navigator.gpu.requestAdapter({ powerPreference: "high-performance" });
    if (!adapter) throw new Error("No WebGPU adapter.");
    const device = await adapter.requestDevice({
        requiredLimits: {
            maxStorageBufferBindingSize: adapter.limits.maxStorageBufferBindingSize,
            maxBufferSize: adapter.limits.maxBufferSize,
        },
    });
    const source = await fetch("./shade.wgsl").then((r) => {
        if (!r.ok) throw new Error(`Could not load shade.wgsl (${r.status})`);
        return r.text();
    });
    const module = device.createShaderModule({ code: source });
    const info = await module.getCompilationInfo();
    const errors = info.messages.filter((m) => m.type === "error");
    if (errors.length) throw new Error(`shade.wgsl: ${errors.map((m) => `${m.lineNum}:${m.linePos} ${m.message}`).join("; ")}`);
    const pipeline = {
        shade: device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "main" } }),
        ceiling: device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "find_ceilings" } }),
        colorShade: device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "color_and_shade" } }),
    };
    const format = navigator.gpu.getPreferredCanvasFormat();
    pipeline.present = device.createRenderPipeline({
        layout: "auto",
        vertex: { module, entryPoint: "fullscreen" },
        fragment: { module, entryPoint: "present", targets: [{ format }] },
        primitive: { topology: "triangle-list" },
    });
    const info2 = adapter.info ?? {};
    return { device, pipeline, format, name: [info2.vendor, info2.architecture, info2.description].filter(Boolean).join(" ") || "unknown adapter" };
}

/** The shader's Params: sizes, light, whether to use ceilings, invalid color. */
function paramBytes(wasm, width, height, useCeilings) {
    const toward = new Float32Array(wasm.memory.buffer, wasm.towardAt(), 3);
    const values = new ArrayBuffer(48);
    const view = new DataView(values);
    [width, height, wasm.lightReach(), wasm.lightCasts()].forEach((v, i) => view.setUint32(4 * i, v, true));
    [wasm.lightScale(), wasm.lightAmbient(), toward[0], toward[1], toward[2], useCeilings ? 1 : 0].forEach((v, i) => view.setFloat32(16 + 4 * i, v, true));
    view.setUint32(40, wasm.invalidColor(), true);
    return values;
}

function median(samples) {
    const s = [...samples].sort((a, b) => a - b);
    return s[s.length >> 1];
}

/**
 * Shade the module's current colored frame on the GPU. The module must have
 * processed a frame and run colorOnly and gpuTable. Returns the GPU's pixels
 * and timings: compute alone, and with upload and readback.
 */
export async function shadeOnGpu(gpu, wasm, width, height, reps) {
    const { device, pipeline } = gpu;
    const count = width * height;
    const bytes = count * 4;
    // The ceiling prepass pays off at 4K, but not in the upload/readback path at 1080p.
    const useCeilings = bytes >= 30 * 1024 * 1024 && wasm.lightCasts() !== 0;
    const mem = () => wasm.memory.buffer;
    const reach = wasm.lightReach();
    const depth = device.createBuffer({ size: bytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
    const colors = device.createBuffer({ size: bytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
    const steps = device.createBuffer({ size: (reach + 1) * 16, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
    const shaded = device.createBuffer({ size: bytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
    const readback = device.createBuffer({ size: bytes, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    const params = device.createBuffer({ size: 48, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
    const ceilingBuffer = device.createBuffer({
        size: Math.ceil(width / 32) * Math.ceil(height / 32) * 4,
        usage: GPUBufferUsage.STORAGE,
    });
    try {
        device.queue.writeBuffer(params, 0, paramBytes(wasm, width, height, useCeilings));
        device.queue.writeBuffer(steps, 0, new Float32Array(mem(), wasm.stepsAt(), (reach + 1) * 4));
        const upload = () => {
            device.queue.writeBuffer(depth, 0, new Uint8Array(mem(), wasm.depthAt(), bytes));
            device.queue.writeBuffer(colors, 0, new Uint8Array(mem(), wasm.checkAt(), bytes));
        };
        const group = device.createBindGroup({
            layout: pipeline.shade.getBindGroupLayout(0),
            entries: [depth, colors, steps, shaded, params, ceilingBuffer].map((buffer, binding) => ({ binding, resource: { buffer } })),
        });
        const ceilingGroup = device.createBindGroup({
            layout: pipeline.ceiling.getBindGroupLayout(0),
            entries: [depth, steps, ceilingBuffer, params].map((buffer, i) => ({ binding: i + 6, resource: { buffer } })),
        });
        const dispatch = (copy) => {
            const encoder = device.createCommandEncoder();
            if (useCeilings) {
                const ceilingPass = encoder.beginComputePass();
                ceilingPass.setPipeline(pipeline.ceiling);
                ceilingPass.setBindGroup(0, ceilingGroup);
                ceilingPass.dispatchWorkgroups(Math.ceil(width / 32), Math.ceil(height / 32));
                ceilingPass.end();
            }
            const pass = encoder.beginComputePass();
            pass.setPipeline(pipeline.shade);
            pass.setBindGroup(0, group);
            pass.dispatchWorkgroups(Math.ceil(width / 8), Math.ceil(height / 8));
            pass.end();
            if (copy) encoder.copyBufferToBuffer(shaded, 0, readback, 0, bytes);
            device.queue.submit([encoder.finish()]);
        };
        const read = async () => {
            await readback.mapAsync(GPUMapMode.READ);
            const out = new Uint8Array(readback.getMappedRange()).slice();
            readback.unmap();
            return out;
        };
        // Warm up and keep the first result for the check.
        upload();
        dispatch(true);
        const result = await read();
        const compute = [];
        const round = [];
        for (let i = 0; i < reps; i++) {
            let start = performance.now();
            dispatch(false);
            await device.queue.onSubmittedWorkDone();
            compute.push(performance.now() - start);
            start = performance.now();
            upload();
            dispatch(true);
            await read();
            round.push(performance.now() - start);
        }
        return { pixels: result, compute: median(compute), round: median(round) };
    } finally {
        for (const b of [depth, colors, steps, shaded, readback, params, ceilingBuffer]) b.destroy();
    }
}

/** Channels that differ, and how many differ by more than one shade. */
export function compare(gpuPixels, cpuPixels) {
    let differ = 0, far = 0, most = 0;
    for (let i = 0; i < cpuPixels.length; i++) {
        const delta = Math.abs(gpuPixels[i] - cpuPixels[i]);
        differ += delta > 0;
        far += delta > 1;
        most = Math.max(most, delta);
    }
    return { differ, far, most };
}

/**
 * Color and shade the module's current depths on the GPU and draw them to
 * `context`, a canvas configured for this device, so only depths are
 * uploaded and nothing is read back. The module must have processed a frame
 * and run gpuTable and gpuColorTable. Returns the median time of upload,
 * compute and draw until the GPU is done, and the pixels of one more run,
 * read back for the check only.
 */
export async function drawOnGpu(gpu, wasm, width, height, reps, context) {
    const { device, pipeline } = gpu;
    const bytes = width * height * 4;
    const mem = () => wasm.memory.buffer;
    const reach = wasm.lightReach();
    const useCeilings = bytes >= 30 * 1024 * 1024 && wasm.lightCasts() !== 0;
    const make = (size, usage) => device.createBuffer({ size, usage });
    const depth = make(bytes, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST);
    const steps = make((reach + 1) * 16, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST);
    const shaded = make(bytes, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC);
    const readback = make(bytes, GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST);
    const params = make(48, GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST);
    const ceilings = make(Math.ceil(width / 32) * Math.ceil(height / 32) * 4, GPUBufferUsage.STORAGE);
    const thresholds = make(4095 * 4, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST);
    const palette = make(4096 * 4, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST);
    const buffers = [depth, steps, shaded, readback, params, ceilings, thresholds, palette];
    try {
        device.queue.writeBuffer(params, 0, paramBytes(wasm, width, height, useCeilings));
        device.queue.writeBuffer(steps, 0, new Float32Array(mem(), wasm.stepsAt(), (reach + 1) * 4));
        device.queue.writeBuffer(thresholds, 0, new Float32Array(mem(), wasm.thresholdsAt(), 4095));
        device.queue.writeBuffer(palette, 0, new Uint32Array(mem(), wasm.paletteAt(), 4096));
        const bind = (p, entries) => device.createBindGroup({
            layout: p.getBindGroupLayout(0),
            entries: Object.entries(entries).map(([binding, buffer]) => ({ binding: +binding, resource: { buffer } })),
        });
        const colorGroup = bind(pipeline.colorShade, { 0: depth, 2: steps, 3: shaded, 4: params, 5: ceilings, 10: thresholds, 11: palette });
        const ceilingGroup = bind(pipeline.ceiling, { 6: depth, 7: steps, 8: ceilings, 9: params });
        const presentGroup = bind(pipeline.present, { 12: shaded, 13: params });
        const frame = (copy) => {
            device.queue.writeBuffer(depth, 0, new Uint8Array(mem(), wasm.depthAt(), bytes));
            const encoder = device.createCommandEncoder();
            if (useCeilings) {
                const pass = encoder.beginComputePass();
                pass.setPipeline(pipeline.ceiling);
                pass.setBindGroup(0, ceilingGroup);
                pass.dispatchWorkgroups(Math.ceil(width / 32), Math.ceil(height / 32));
                pass.end();
            }
            const pass = encoder.beginComputePass();
            pass.setPipeline(pipeline.colorShade);
            pass.setBindGroup(0, colorGroup);
            pass.dispatchWorkgroups(Math.ceil(width / 8), Math.ceil(height / 8));
            pass.end();
            const draw = encoder.beginRenderPass({
                colorAttachments: [{ view: context.getCurrentTexture().createView(), loadOp: "clear", storeOp: "store", clearValue: { r: 0, g: 0, b: 0, a: 1 } }],
            });
            draw.setPipeline(pipeline.present);
            draw.setBindGroup(0, presentGroup);
            draw.draw(3);
            draw.end();
            if (copy) encoder.copyBufferToBuffer(shaded, 0, readback, 0, bytes);
            device.queue.submit([encoder.finish()]);
        };
        frame(false);
        await device.queue.onSubmittedWorkDone();
        const times = [];
        for (let i = 0; i < reps; i++) {
            const start = performance.now();
            frame(false);
            await device.queue.onSubmittedWorkDone();
            times.push(performance.now() - start);
        }
        frame(true);
        await readback.mapAsync(GPUMapMode.READ);
        const result = new Uint8Array(readback.getMappedRange()).slice();
        readback.unmap();
        return { pixels: result, draw: median(times) };
    } finally {
        for (const b of buffers) b.destroy();
    }
}
