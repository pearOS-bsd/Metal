#!/bin/sh
# Builds pear-metal-gl, starts it (without a GPU: Mesa's software OpenGL) and runs gl/smoke.c against it.
#   sh gl/smoke.sh OUTDIR        (packages and DARWINATOR as build-bsd.sh)
set -e
OUT="${1:?output directory}"; H="$(cd "$(dirname "$0")" && pwd)"
sh "$H/build-bsd.sh" "$OUT"
"${CC:-${LLVM19:-/usr/local/llvm19}/bin/clang}" -O2 -Wall -o "$OUT/smoke" "$H/smoke.c" "$H/../client/pmwc.c"
"$OUT/pear-metal-gl" "$OUT/pmw.sock" &
server=$!
n=0
while [ ! -S "$OUT/pmw.sock" ] && [ "$n" -lt 30 ]; do sleep 1; n=$((n + 1)); done
"$OUT/smoke" "$OUT/pmw.sock" && code=0 || code=$?
kill "$server" 2>/dev/null || true
exit "$code"
