#!/bin/sh
# Builds pear-msl and checks its contract: bitcode for a good program, exit 1 with the diagnostics for a bad one.    sh smoke.sh OUTDIR
set -e
OUT="${1:?output directory}"; H="$(cd "$(dirname "$0")" && pwd)"
sh "$H/build-bsd.sh" "$OUT"
printf '#include <metal_stdlib>\nusing namespace metal;\nkernel void k(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = sin(float(i)) * SCALE; }\n' >"$OUT/good.metal"
"$OUT/pear-msl" -D SCALE=2 <"$OUT/good.metal" >"$OUT/good.air"
magic=$(od -An -tx1 -N4 "$OUT/good.air" | tr -d ' ')
[ "$magic" = dec0170b ] || [ "$magic" = 4243c0de ] || { echo "smoke: no bitcode"; exit 1; }
# a visible function table: the argument is described as one, an entry is looked up with air.get_function_pointer_visible_function_table
printf '#include <metal_stdlib>\nusing namespace metal;\n[[visible]] int f(int x) { return x + 1; }\nkernel void k(device int *o [[buffer(0)]], visible_function_table<int(int)> t [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = t[i & 1](int(i)); }\n' >"$OUT/vft.metal"
"$OUT/pear-msl" <"$OUT/vft.metal" >"$OUT/vft.air"
"${LLVM19:-/usr/local/llvm19}/bin/llvm-dis" <"$OUT/vft.air" >"$OUT/vft.ll"
grep -q '!"air.visible_function_table"' "$OUT/vft.ll" && grep -q 'air.get_function_pointer_visible_function_table' "$OUT/vft.ll" || { echo "smoke: no function table in the AIR"; exit 1; }
# dynamic libraries: the library exports its visible function under the mangled name, the client declares it and lists it as an import of the install name
printf '#include <metal_stdlib>\nusing namespace metal;\n[[visible]] float dyl_scale(float x) { return 3.0f * x + 1.0f; }\n' >"$OUT/dyl.metal"
"$OUT/pear-msl" --dynamic <"$OUT/dyl.metal" >"$OUT/dyl.air"
"${LLVM19:-/usr/local/llvm19}/bin/llvm-dis" <"$OUT/dyl.air" | grep -q 'define .*@_Z9dyl_scalef' || { echo "smoke: the dynamic library does not define _Z9dyl_scalef"; exit 1; }
printf '#include <metal_stdlib>\nusing namespace metal;\n[[visible]] float dyl_scale(float);\nkernel void k(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = dyl_scale(float(i)); }\n' >"$OUT/cl.metal"
"$OUT/pear-msl" --link /tmp/libdyl.metallib <"$OUT/cl.metal" >"$OUT/cl.air"
"${LLVM19:-/usr/local/llvm19}/bin/llvm-dis" <"$OUT/cl.air" >"$OUT/cl.ll"
grep -q 'declare .*@_Z9dyl_scalef' "$OUT/cl.ll" && grep -q 'air.dyld_flat_table' "$OUT/cl.ll" && grep -q 'libdyl.metallib' "$OUT/cl.ll" || { echo "smoke: no import in the client's AIR"; exit 1; }
printf 'kernel void k() { nothing_here(); }\n' >"$OUT/bad.metal"
code=0; "$OUT/pear-msl" <"$OUT/bad.metal" >/dev/null 2>"$OUT/bad.log" || code=$?
cat "$OUT/bad.log"
[ $code = 1 ] && grep -q "^program_source:1:19: error:" "$OUT/bad.log" || { echo "smoke: wrong answer to a bad program ($code)"; exit 1; }
echo "smoke: ok"
