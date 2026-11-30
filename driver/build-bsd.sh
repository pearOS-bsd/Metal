#!/bin/sh
# Builds PearMetalDriver.bundle ON FreeBSD (no Mac): clang for x86_64-apple-macosx + ld64.lld, the open header tree of dyld/tools/sdk (SDK_WORK), the declarations of
# compat/ (the Metal API surface this driver uses), text stubs of the frameworks (symbols bind at run time: -undefined dynamic_lookup), like apps/spotlight-cocoa/build-bsd.sh.
#   sh build-bsd.sh OUTDIR        -> OUTDIR/PearMetalDriver.bundle (goes to /System/Library/Extensions of the image)
#   SDK_WORK (default /root/oss) = where dyld/tools/sdk was run; the repositories next to Metal/ (SDK, darwinator, apps)
set -e
OUT="${1:?output directory}"; H="$(cd "$(dirname "$0")" && pwd)"; P="$(dirname "$(dirname "$H")")"; W="${SDK_WORK:-/root/oss}"; I="$W/sdk/usr/include"; CC="$P/apps/controlcenter-cocoa"
RES=$(ls -d /usr/local/llvm*/lib/clang/*/include 2>/dev/null | tail -1); LD=$(ls /usr/local/llvm*/bin/ld64.lld 2>/dev/null | tail -1)
mkdir -p "$OUT/o" "$OUT/fw"
[ -d "$OUT/ravyn" ] || { cp -R "$W/sdk/ravyn" "$OUT/ravyn"; grep -rl "typedef float CGFloat;" "$OUT/ravyn" | while read f; do sed -i.bak "s/typedef float CGFloat;/typedef double CGFloat;/" "$f"; rm -f "$f.bak"; done; }
T="--target=x86_64-apple-macosx14.0 -DXNU_PLATFORM_MacOSX -nostdinc -isystem $RES -isystem $I"
clang $T -x objective-c -fobjc-runtime=macosx-14.0 -fblocks -Wno-everything -Werror=implicit-function-declaration -Werror=int-conversion -O1 -isystem "$H/compat" -isystem "$OUT/ravyn" -isystem "$W/sdk/stubs" -isystem "$P/SDK/include" -I"$CC/compat" -I"$H" -c "$H/PearMetalDriver.m" -o "$OUT/o/driver.o"
FW=""; for n in Foundation CoreFoundation Metal IOKit IOSurface; do V=A; [ $n = Foundation ] && V=C; mkdir -p "$OUT/fw/$n.framework"; printf -- "--- !tapi-tbd\ntbd-version:     4\ntargets:         [ x86_64-macos ]\ninstall-name:    '/System/Library/Frameworks/$n.framework/Versions/$V/$n'\ncurrent-version: 1\nexports:\n  - targets:         [ x86_64-macos ]\n    symbols:         []\n...\n" > "$OUT/fw/$n.framework/$n.tbd"; FW="$FW -framework $n"; done
B="$OUT/PearMetalDriver.bundle/Contents"; mkdir -p "$B/MacOS"; cp "$H/Info.plist" "$B/Info.plist"
$LD -arch x86_64 -bundle -platform_version macos 14.0 14.0 -undefined dynamic_lookup -F"$OUT/fw" -L"$P/darwinator/tests/macho-toolchain" -L"$P/darwinator/tests/macho-toolchain/objc" -lSystem -lobjc $FW -o "$B/MacOS/PearMetalDriver" "$OUT/o/driver.o"
file "$B/MacOS/PearMetalDriver" | cut -c1-120
