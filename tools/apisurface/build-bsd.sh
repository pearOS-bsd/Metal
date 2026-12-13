#!/bin/sh
# Builds apisurface ON FreeBSD, the way driver/build-bsd.sh builds the driver (same inputs).   sh build-bsd.sh OUTDIR  ->  OUTDIR/apisurface
set -e
OUT="${1:?output directory}"; H="$(cd "$(dirname "$0")" && pwd)"; P="$(dirname "$(dirname "$(dirname "$H")")")"; W="${SDK_WORK:-/root/oss}"; I="$W/sdk/usr/include"
RES=$(ls -d /usr/local/llvm*/lib/clang/*/include 2>/dev/null | tail -1); LD=$(ls /usr/local/llvm*/bin/ld64.lld 2>/dev/null | tail -1)
mkdir -p "$OUT/o" "$OUT/fw/Metal.framework"
clang --target=x86_64-apple-macosx14.0 -DXNU_PLATFORM_MacOSX -nostdinc -isystem "$RES" -isystem "$I" -fblocks -Wno-everything -Werror=implicit-function-declaration -O1 -c "$H/apisurface.c" -o "$OUT/o/apisurface.o"
printf -- "--- !tapi-tbd\ntbd-version:     4\ntargets:         [ x86_64-macos ]\ninstall-name:    '/System/Library/Frameworks/Metal.framework/Versions/A/Metal'\ncurrent-version: 1\nexports:\n  - targets:         [ x86_64-macos ]\n    symbols:         [ _MTLCreateSystemDefaultDevice ]\n...\n" > "$OUT/fw/Metal.framework/Metal.tbd"
$LD -arch x86_64 -platform_version macos 14.0 14.0 -undefined dynamic_lookup -F"$OUT/fw" -L"$P/darwinator/tests/macho-toolchain" -L"$P/darwinator/tests/macho-toolchain/objc" -lSystem -lobjc -framework Metal -o "$OUT/apisurface" "$OUT/o/apisurface.o"
