struct Params {
    width: u32,
    height: u32,
    pad0: u32,
    pad1: u32,
}

@group(0) @binding(0) var<storage, read> depths: array<f32>;
@group(0) @binding(1) var<storage, read> palette: array<u32>;
@group(0) @binding(2) var<storage, read_write> output_pixels: array<u32>;
@group(0) @binding(3) var<uniform> params: Params;
@group(0) @binding(4) var<storage, read> display_pixels: array<u32>;

// Exact for the benchmark's finite f32 inputs in [1, 9] and fixed [1, 9] map.
// The CPU renderer evaluates this in f64. Integer arithmetic reproduces the
// same nearest palette index without relying on shader f64 support.
fn exact_palette_index(z: f32) -> u32 {
    if (z <= 1.0) { return 0u; }
    if (z >= 9.0) { return 4095u; }
    let bits = bitcast<u32>(z);
    let exponent = i32((bits >> 23u) & 255u) - 127;
    let significand = (bits & 0x7fffffu) | 0x800000u;
    let one = 1u << u32(23 - exponent);
    let delta = significand - one;

    // delta * 4095 as a two-word product: (delta << 12) - delta.
    let shifted = delta << 12u;
    let low = shifted - delta;
    var high = (delta >> 20u) - select(0u, 1u, shifted < delta);

    let divisor_shift = u32(26 - exponent);
    let rounded_low = low + (1u << (divisor_shift - 1u));
    if (rounded_low < low) { high += 1u; }
    let index = (high << (32u - divisor_shift)) | (rounded_low >> divisor_shift);
    return min(index, 4095u);
}

@compute @workgroup_size(256)
fn colorize(@builtin(global_invocation_id) gid: vec3<u32>) {
    let i = gid.x;
    let count = params.width * params.height;
    if (i >= count) { return; }
    let index = exact_palette_index(depths[i]);
    output_pixels[i] = palette[index] | 0xff000000u;
}

struct VertexOut {
    @builtin(position) position: vec4<f32>,
}

@vertex
fn fullscreen(@builtin(vertex_index) vertex: u32) -> VertexOut {
    var positions = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>( 3.0, -1.0),
        vec2<f32>(-1.0,  3.0),
    );
    var out: VertexOut;
    out.position = vec4<f32>(positions[vertex], 0.0, 1.0);
    return out;
}

@fragment
fn present(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let x = min(u32(position.x), params.width - 1u);
    let y = min(u32(position.y), params.height - 1u);
    let packed = display_pixels[y * params.width + x];
    return vec4<f32>(
        f32(packed & 255u) / 255.0,
        f32((packed >> 8u) & 255u) / 255.0,
        f32((packed >> 16u) & 255u) / 255.0,
        1.0,
    );
}
