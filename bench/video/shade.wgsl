// Shade the same rays as relief's shade.apply. Large frames first calculate
// reachable height ceilings for 32 x 32 output blocks and use them to end rays
// early. Smaller frames run the original single-pass ray loop.
struct Params {
    width: u32,
    height: u32,
    reach: u32,
    casts: u32,
    scale: f32,
    ambient: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    use_ceilings: f32,
    invalid: u32,
    pad2: f32,
}

@group(0) @binding(0) var<storage, read> depth: array<f32>;
@group(0) @binding(1) var<storage, read> colors: array<u32>;
@group(0) @binding(2) var<storage, read> steps: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read_write> shaded: array<u32>;
@group(0) @binding(4) var<uniform> p: Params;
@group(0) @binding(5) var<storage, read> ceilings: array<f32>;

@group(0) @binding(6) var<storage, read> ceiling_depth: array<f32>;
@group(0) @binding(7) var<storage, read> ceiling_steps: array<vec4<f32>>;
@group(0) @binding(8) var<storage, read_write> ceiling_out: array<f32>;
@group(0) @binding(9) var<uniform> ceiling_params: Params;

var<workgroup> min_lanes: array<f32, 64>;

@compute @workgroup_size(8, 8)
fn find_ceilings(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) local: vec3<u32>, @builtin(local_invocation_index) lane: u32) {
    let tiles_x = (ceiling_params.width + 31u) / 32u;
    let bx = group.x * 32u;
    let by = group.y * 32u;
    let bx1 = min(bx + 32u, ceiling_params.width);
    let by1 = min(by + 32u, ceiling_params.height);
    let last = ceiling_steps[ceiling_params.reach];
    let rx = u32(abs(last.x)) + 2u;
    let ry = u32(abs(last.y)) + 2u;
    let x_negative = last.x < 0.0 || (last.x == 0.0 && ceiling_params.lx < 0.0);
    let y_negative = last.y < 0.0 || (last.y == 0.0 && ceiling_params.ly < 0.0);
    let x_positive = last.x > 0.0 || (last.x == 0.0 && ceiling_params.lx > 0.0);
    let y_positive = last.y > 0.0 || (last.y == 0.0 && ceiling_params.ly > 0.0);
    // The extra two samples conservatively cover ceil(reach * direction) + 1,
    // even when the final rounded step lands just below that extent.
    let x0 = select(bx, bx - min(bx, rx), x_negative);
    let y0 = select(by, by - min(by, ry), y_negative);
    let x1 = min(ceiling_params.width, bx1 + select(0u, rx, x_positive));
    let y1 = min(ceiling_params.height, by1 + select(0u, ry, y_positive));
    // The highest surface has the least depth, or the greatest if scale is
    // negative, so then look for the least negated depth.
    let sign = select(1.0, -1.0, ceiling_params.scale < 0.0);
    var least = 3.402823466e+38;
    var y = y0 + local.y;
    loop {
        if (y >= y1) { break; }
        var x = x0 + local.x;
        loop {
            if (x >= x1) { break; }
            let d = ceiling_depth[y * ceiling_params.width + x];
            if (d == d && abs(d) < 3.402823466e+38) { least = min(least, d * sign); }
            x += 8u;
        }
        y += 8u;
    }
    min_lanes[lane] = least;
    workgroupBarrier();
    var stride = 32u;
    loop {
        if (stride == 0u) { break; }
        if (lane < stride) { min_lanes[lane] = min(min_lanes[lane], min_lanes[lane + stride]); }
        workgroupBarrier();
        stride = stride / 2u;
    }
    if (lane == 0u) {
        ceiling_out[group.y * tiles_x + group.x] = -min_lanes[0] * abs(ceiling_params.scale);
    }
}

fn at(x: i32, y: i32) -> f32 {
    return depth[u32(y) * p.width + u32(x)];
}

// Shade the colored pixel `c` at `id`; transparent pixels stay as they are.
fn shade_pixel(id: vec2<u32>, c: u32) -> u32 {
    if ((c >> 24u) == 0u) {
        return c;
    }
    let w = i32(p.width);
    let h = i32(p.height);
    let x = i32(id.x);
    let y = i32(id.y);
    let d = at(x, y);
    let left = at(max(x - 1, 0), y);
    let right = at(min(x + 1, w - 1), y);
    let above = at(x, max(y - 1, 0));
    let below = at(x, min(y + 1, h - 1));
    let half = 0.5 * p.scale;
    let nx = (right - left) * half;
    let ny = (below - above) * half;
    let len = sqrt(nx * nx + ny * ny + 1.0);
    var lit = max(0.0, (nx * p.lx + ny * p.ly + p.lz) / len);
    if (lit > 0.0 && p.casts != 0u) {
        let h0 = -d * p.scale;
        let tiles_x = (p.width + 31u) / 32u;
        var ceiling = 3.402823466e+38;
        if (p.use_ceilings > 0.5) {
            ceiling = ceilings[(id.y / 32u) * tiles_x + (id.x / 32u)];
        }
        for (var s = 1u; s <= p.reach; s++) {
            let step = steps[s];
            // No later sample can be taller than this block's reachable maximum.
            if (p.use_ceilings > 0.5 && h0 + step.z >= ceiling) {
                break;
            }
            let sx = x + i32(step.x);
            let sy = y + i32(step.y);
            if (sx < 0 || sy < 0 || sx >= w || sy >= h) {
                break;
            }
            if (-at(sx, sy) * p.scale > h0 + step.z) {
                lit = 0.0;
                break;
            }
        }
    }
    let f = p.ambient + (1.0 - p.ambient) * lit;
    // Round half away from zero, as the CPU does; WGSL round() is half to even.
    let r = u32(floor(f32(c & 255u) * f + 0.5));
    let g = u32(floor(f32((c >> 8u) & 255u) * f + 0.5));
    let b = u32(floor(f32((c >> 16u) & 255u) * f + 0.5));
    return r | (g << 8u) | (b << 16u) | (c & 0xff000000u);
}

// Shade colors that the CPU uploaded.
@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= p.width || id.y >= p.height) {
        return;
    }
    let i = id.y * p.width + id.x;
    shaded[i] = shade_pixel(id.xy, colors[i]);
}

// Color on the GPU too, so only depths are uploaded. `thresholds[j]` is the
// smallest f32 depth whose palette index exceeds j under the CPU's mapping,
// from the module's gpuColorTable, so the index is the count of thresholds at
// or below the depth: the same index the CPU picks.
@group(0) @binding(10) var<storage, read> thresholds: array<f32, 4095>;
@group(0) @binding(11) var<storage, read> palette: array<u32, 4096>;

fn color_of(d: f32) -> u32 {
    // Nonfinite depths take the mapping's invalid color.
    if (!(d == d) || abs(d) > 3.402823466e+38) {
        return p.invalid;
    }
    var lo = 0u;
    var hi = 4095u;
    loop {
        if (lo >= hi) { break; }
        let mid = (lo + hi) / 2u;
        if (thresholds[mid] <= d) { lo = mid + 1u; } else { hi = mid; }
    }
    return palette[lo];
}

@compute @workgroup_size(8, 8)
fn color_and_shade(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= p.width || id.y >= p.height) {
        return;
    }
    let i = id.y * p.width + id.x;
    shaded[i] = shade_pixel(id.xy, color_of(depth[i]));
}

// Draw the shaded pixels to the canvas with one full-screen triangle.
@group(0) @binding(12) var<storage, read> picture: array<u32>;
@group(0) @binding(13) var<uniform> picture_params: Params;

struct VertexOut {
    @builtin(position) position: vec4<f32>,
}

@vertex
fn fullscreen(@builtin(vertex_index) vertex: u32) -> VertexOut {
    var positions = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>(3.0, -1.0),
        vec2<f32>(-1.0, 3.0),
    );
    var out: VertexOut;
    out.position = vec4<f32>(positions[vertex], 0.0, 1.0);
    return out;
}

@fragment
fn present(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let at = vec2<u32>(position.xy);
    return vec4<f32>(unpack4x8unorm(picture[at.y * picture_params.width + at.x]).rgb, 1.0);
}
