#!/usr/bin/env python3
"""Measure a resident linear relief color lookup through the CUDA driver API.

No CUDA toolkit is required. Inputs and the 4096-entry RGBA table match the
linear lookup/indexing contract used by relief's renderer. Reports GPU-only
kernel time separately from one upload + launch + readback.
"""
import ctypes as C
import hashlib
import struct
import statistics
import time

cuda = C.CDLL("libcuda.so.1")
CU = C.c_int
PTR = C.c_uint64

def check(rc, operation):
    if rc:
        name = C.c_char_p()
        cuda.cuGetErrorName(rc, C.byref(name))
        raise RuntimeError(f"{operation}: {name.value.decode() if name.value else rc}")

def bind(name, restype, *args):
    fn = getattr(cuda, name)
    fn.restype, fn.argtypes = restype, args
    return fn

init = bind("cuInit", CU, C.c_uint)
device_get = bind("cuDeviceGet", CU, C.POINTER(CU), CU)
device_name = bind("cuDeviceGetName", CU, C.c_char_p, C.c_int, CU)
ctx_create = bind("cuCtxCreate_v2", CU, C.POINTER(PTR), C.c_uint, CU)
module_load = bind("cuModuleLoadData", CU, C.POINTER(PTR), C.c_void_p)
module_function = bind("cuModuleGetFunction", CU, C.POINTER(PTR), PTR, C.c_char_p)
mem_alloc = bind("cuMemAlloc_v2", CU, C.POINTER(PTR), C.c_size_t)
mem_free = bind("cuMemFree_v2", CU, PTR)
copy_htod = bind("cuMemcpyHtoD_v2", CU, PTR, C.c_void_p, C.c_size_t)
copy_dtoh = bind("cuMemcpyDtoH_v2", CU, C.c_void_p, PTR, C.c_size_t)
launch = bind("cuLaunchKernel", CU, PTR, C.c_uint, C.c_uint, C.c_uint,
              C.c_uint, C.c_uint, C.c_uint, C.c_uint, PTR, C.POINTER(C.c_void_p), C.POINTER(C.c_void_p))
sync = bind("cuCtxSynchronize", CU)
event_create = bind("cuEventCreate", CU, C.POINTER(PTR), C.c_uint)
event_record = bind("cuEventRecord", CU, PTR, PTR)
event_sync = bind("cuEventSynchronize", CU, PTR)
event_elapsed = bind("cuEventElapsedTime", CU, C.POINTER(C.c_float), PTR, PTR)

PTX = r'''
.version 6.0
.target sm_70
.address_size 64
.visible .entry color_linear(
 .param .u64 p_depth, .param .u64 p_palette, .param .u64 p_out,
 .param .u32 p_count, .param .f64 p_near, .param .f64 p_span)
{
 .reg .pred %p<2>; .reg .b32 %r<8>; .reg .b64 %rd<6>; .reg .f32 %f<2>; .reg .f64 %fd<4>;
 ld.param.u64 %rd1, [p_depth]; ld.param.u64 %rd2, [p_palette];
 ld.param.u64 %rd3, [p_out]; ld.param.u32 %r1, [p_count];
 ld.param.f64 %fd1, [p_near]; ld.param.f64 %fd2, [p_span];
 mov.u32 %r2, %ctaid.x; mov.u32 %r3, %ntid.x; mov.u32 %r4, %tid.x;
 mad.lo.u32 %r5, %r2, %r3, %r4; setp.ge.u32 %p1, %r5, %r1; @%p1 bra DONE;
 mul.wide.u32 %rd4, %r5, 4; add.u64 %rd5, %rd1, %rd4;
 ld.global.f32 %f1, [%rd5]; cvt.f64.f32 %fd3, %f1; sub.rn.f64 %fd3, %fd3, %fd1; div.rn.f64 %fd3, %fd3, %fd2;
 max.f64 %fd3, %fd3, 0d0000000000000000; min.f64 %fd3, %fd3, 0d3ff0000000000000;
 mul.rn.f64 %fd3, %fd3, 0d40b0000000000000; cvt.rzi.u32.f64 %r6, %fd3;
 min.u32 %r6, %r6, 4095; mul.wide.u32 %rd5, %r6, 4; add.u64 %rd5, %rd2, %rd5;
 ld.global.u32 %r7, [%rd5]; mul.wide.u32 %rd5, %r5, 4; add.u64 %rd5, %rd3, %rd5;
 st.global.u32 [%rd5], %r7;
DONE: ret;
}
.visible .entry color_linear_reciprocal_pow2(
 .param .u64 p_depth, .param .u64 p_palette, .param .u64 p_out,
 .param .u32 p_count, .param .f64 p_near, .param .f64 p_inv_span)
{
 .reg .pred %p<2>; .reg .b32 %r<8>; .reg .b64 %rd<6>; .reg .f32 %f<2>; .reg .f64 %fd<4>;
 ld.param.u64 %rd1, [p_depth]; ld.param.u64 %rd2, [p_palette];
 ld.param.u64 %rd3, [p_out]; ld.param.u32 %r1, [p_count];
 ld.param.f64 %fd1, [p_near]; ld.param.f64 %fd2, [p_inv_span];
 mov.u32 %r2, %ctaid.x; mov.u32 %r3, %ntid.x; mov.u32 %r4, %tid.x;
 mad.lo.u32 %r5, %r2, %r3, %r4; setp.ge.u32 %p1, %r5, %r1; @%p1 bra DONE;
 mul.wide.u32 %rd4, %r5, 4; add.u64 %rd5, %rd1, %rd4;
 ld.global.f32 %f1, [%rd5]; cvt.f64.f32 %fd3, %f1; sub.rn.f64 %fd3, %fd3, %fd1;
 mul.rn.f64 %fd3, %fd3, %fd2;
 max.f64 %fd3, %fd3, 0d0000000000000000; min.f64 %fd3, %fd3, 0d3ff0000000000000;
 mul.rn.f64 %fd3, %fd3, 0d40b0000000000000; cvt.rzi.u32.f64 %r6, %fd3;
 min.u32 %r6, %r6, 4095; mul.wide.u32 %rd5, %r6, 4; add.u64 %rd5, %rd2, %rd5;
 ld.global.u32 %r7, [%rd5]; mul.wide.u32 %rd5, %r5, 4; add.u64 %rd5, %rd3, %rd5;
 st.global.u32 [%rd5], %r7;
DONE: ret;
}
'''

def alloc(size):
    ptr = PTR()
    check(mem_alloc(C.byref(ptr), size), "cuMemAlloc")
    return ptr.value

def adjacent_f32(value, upward):
    bits = struct.unpack("<I", struct.pack("<f", value))[0]
    return struct.unpack("<f", struct.pack("<I", bits + (1 if upward else -1)))[0]

def main():
    check(init(0), "cuInit")
    dev = CU(); check(device_get(C.byref(dev), 0), "cuDeviceGet")
    name = C.create_string_buffer(128); check(device_name(name, len(name), dev), "cuDeviceGetName")
    ctx = PTR(); check(ctx_create(C.byref(ctx), 0, dev), "cuCtxCreate")
    image = C.create_string_buffer(PTX.encode() + b"\0")
    mod = PTR(); check(module_load(C.byref(mod), image), "cuModuleLoadData")
    kernels = {}
    for variant in ("divide", "reciprocal_pow2"):
        handle = PTR()
        name_in_ptx = "color_linear" if variant == "divide" else "color_linear_reciprocal_pow2"
        check(module_function(C.byref(handle), mod, name_in_ptx.encode()), "cuModuleGetFunction")
        kernels[variant] = handle
    print(f"GPU,{name.value.decode()}")
    print("job,width,height,variant,validation,kernel_median_ms,kernel_p95_ms,upload_launch_readback_ms,pixels,checksum")
    # Distinct colors make a wrong index observable in every channel.
    palette = (C.c_uint32 * 4096)(*(0xff000000 | (i << 8) | (4095 - i) for i in range(4096)))
    for width, height in ((1920, 1080), (3840, 2160)):
        count = width * height
        host_in = (C.c_float * count)(*((1.0 + 8.0 * ((i * 2654435761 & 0xffffffff) / 4294967296.0)) for i in range(count)))
        boundary_values = [0.0, 10.0]
        for index in range(4097):
            boundary = struct.unpack("<f", struct.pack("<f", 1.0 + 8.0 * index / 4096))[0]
            boundary_values.extend((adjacent_f32(boundary, False), boundary, adjacent_f32(boundary, True)))
        for i, value in enumerate(boundary_values):
            host_in[i] = value
        host_out = (C.c_uint32 * count)()
        d_in, d_pal, d_out = alloc(count * 4), alloc(4096 * 4), alloc(count * 4)
        check(copy_htod(d_in, host_in, count * 4), "upload depth")
        check(copy_htod(d_pal, palette, 4096 * 4), "upload palette")
        args, param_storage = {}, {}
        for variant, span in (("divide", 8.0), ("reciprocal_pow2", 0.125)):
            params = [C.c_uint64(d_in), C.c_uint64(d_pal), C.c_uint64(d_out), C.c_uint32(count), C.c_double(1), C.c_double(span)]
            param_storage[variant] = params
            args[variant] = (C.c_void_p * 6)(*(C.cast(C.byref(v), C.c_void_p) for v in params))
        grid = (count + 255) // 256
        got = (C.c_uint32 * count)()
        checksums = {}
        for variant, kernel in kernels.items():
            check(launch(kernel, grid, 1, 1, 256, 1, 1, 0, PTR(0), args[variant], None), "launch validation")
            check(sync(), "validation sync")
            check(copy_dtoh(got, d_out, count * 4), "readback")
            for i in range(count):
                t = (float(host_in[i]) - 1.0) / 8.0
                index = min(4095, int(max(0.0, min(1.0, t)) * 4096))
                expected = 0xff000000 | (index << 8) | (4095 - index)
                if got[i] != expected:
                    raise AssertionError(f"{variant} mismatch at {i}: {got[i]:08x} != {expected:08x}")
            checksums[variant] = hashlib.sha256(memoryview(got).cast("B")).hexdigest()[:16]
        if checksums["divide"] != checksums["reciprocal_pow2"]:
            raise AssertionError("variant checksums differ")
        start, stop = PTR(), PTR(); check(event_create(C.byref(start), 0), "event create")
        check(event_create(C.byref(stop), 0), "event create")
        samples = {variant: [] for variant in kernels}
        wall_samples = {variant: [] for variant in kernels}
        for trial in range(21):
            order = ("divide", "reciprocal_pow2") if trial % 2 == 0 else ("reciprocal_pow2", "divide")
            for variant in order:
                kernel = kernels[variant]
                check(event_record(start, PTR(0)), "start event")
                check(launch(kernel, grid, 1, 1, 256, 1, 1, 0, PTR(0), args[variant], None), "launch")
                check(event_record(stop, PTR(0)), "stop event"); check(event_sync(stop), "event sync")
                ms = C.c_float(); check(event_elapsed(C.byref(ms), start, stop), "elapsed")
                samples[variant].append(ms.value)
                t0 = time.perf_counter()
                check(copy_htod(d_in, host_in, count * 4), "timed upload")
                check(launch(kernel, grid, 1, 1, 256, 1, 1, 0, PTR(0), args[variant], None), "timed launch")
                check(copy_dtoh(host_out, d_out, count * 4), "timed readback"); check(sync(), "timed sync")
                wall_samples[variant].append((time.perf_counter() - t0) * 1000)
        for variant in kernels:
            ordered = sorted(samples[variant])
            print(f"linear,{width},{height},{variant},correct,{statistics.median(ordered):.4f},{ordered[19]:.4f},{statistics.median(wall_samples[variant]):.3f},{count},{checksums[variant]}")
        for ptr in (d_in, d_pal, d_out): check(mem_free(ptr), "cuMemFree")

if __name__ == "__main__":
    main()
