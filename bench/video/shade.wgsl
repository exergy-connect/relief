// Shading and cast shadows like relief's shade.apply, one invocation per pixel.
// The ray table and the light vector come from shade.table, so the rays step
// through the same pixels. Division, square roots and rounding can differ
// slightly from the CPU, so the page compares within one shade per channel.
// Depths are assumed finite; nonfinite ones are transparent and skipped.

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
    pad0: f32,
    pad1: f32,
    pad2: f32,
}

@group(0) @binding(0) var<storage, read> depth: array<f32>;
@group(0) @binding(1) var<storage, read> colors: array<u32>;
@group(0) @binding(2) var<storage, read> steps: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read_write> shaded: array<u32>;
@group(0) @binding(4) var<uniform> p: Params;

fn at(x: i32, y: i32) -> f32 {
    return depth[u32(y) * p.width + u32(x)];
}

@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= p.width || id.y >= p.height) {
        return;
    }
    let i = id.y * p.width + id.x;
    let c = colors[i];
    if ((c >> 24u) == 0u) {
        shaded[i] = c;
        return;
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
        for (var s = 1u; s <= p.reach; s++) {
            let step = steps[s];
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
    // Round half away from zero, as the CPU does; WGSL's round() is half to even.
    let r = u32(floor(f32(c & 255u) * f + 0.5));
    let g = u32(floor(f32((c >> 8u) & 255u) * f + 0.5));
    let b = u32(floor(f32((c >> 16u) & 255u) * f + 0.5));
    shaded[i] = r | (g << 8u) | (b << 16u) | (c & 0xff000000u);
}
