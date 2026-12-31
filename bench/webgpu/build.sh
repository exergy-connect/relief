#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p zig-out
zig build-exe \
    -target wasm32-freestanding \
    -mcpu=baseline+simd128 \
    -O ReleaseFast \
    --dep relief \
    -Mroot=bench/webgpu/module.zig \
    -Mrelief=src/root.zig \
    -fno-entry \
    -rdynamic \
    --export-memory \
    -femit-bin=zig-out/relief-webgpu-bench.wasm
