#!/bin/sh
# usage: build.sh [relief-source-root] [output.wasm]
# Give another checkout's src/root.zig to build a baseline from it.
set -eu
start=$PWD
cd "$(dirname "$0")/../.."
root=${1:-src/root.zig}
out=${2:-zig-out/relief-video-bench.wasm}
[ $# -lt 1 ] || case $root in /*) ;; *) root=$start/$root ;; esac
[ $# -lt 2 ] || case $out in /*) ;; *) out=$start/$out ;; esac
mkdir -p zig-out
zig build-exe \
    -target wasm32-freestanding \
    -mcpu=baseline+simd128 \
    -O ReleaseFast \
    --dep relief \
    -Mroot=bench/video/module.zig \
    -Mrelief="$root" \
    -fno-entry \
    -rdynamic \
    --export-memory \
    -femit-bin="$out"
