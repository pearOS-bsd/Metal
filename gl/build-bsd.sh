#!/bin/sh
# Builds pear-metal-gl (gl/pear-metal-gl.cpp + upstream/reef-metal-translator, unchanged) on FreeBSD.
# Packages: llvm19 libglvnd mesa-libs libdrm.  DARWINATOR: a darwinator checkout (src/iosurface_dev.h).
#   sh build-bsd.sh OUTDIR        -> OUTDIR/pear-metal-gl
set -e
OUT="${1:?output directory}"; H="$(cd "$(dirname "$0")" && pwd)"; T="$(dirname "$H")/upstream/reef-metal-translator"
L="${LLVM19:-/usr/local/llvm19}"; P="${LOCALBASE:-/usr/local}"; D="${DARWINATOR:-$H/../../darwinator}"
CXX="${CXX:-$L/bin/clang++}"
# translator.cpp includes "../metal-msl/msl.h" (reef-src layout): give it that path next to a directory of the include list
mkdir -p "$OUT/o" "$OUT/inc/x" "$OUT/inc/metal-msl"
cp "$(dirname "$H")"/upstream/reef-msl/*.h "$OUT/inc/metal-msl/"
# SYSROOT: build against a sysroot (a machine whose image carries no headers); CPPDIR: where the headers of the packages are then.
S=""; [ -z "$SYSROOT" ] || S="--sysroot=$SYSROOT"
I="${CPPDIR:-$P}/include"; LI="${CPPDIR:+$CPPDIR/llvm19}"; LI="${LI:-$L}/include"
FLAGS="$S -pthread -std=c++20 -O2 -I$OUT/translator -I$OUT/inc/x -I$I -I$I/libdrm -I$LI -I$D/src -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS -Wno-deprecated-declarations"
OBJ=""; PIDS=""
# the translator: upstream/reef-metal-translator, with the files of gl/reef-metal-translator ("Modified for pearOS") in place of theirs
mkdir -p "$OUT/translator"; cp "$T"/*.cpp "$T"/*.h "$OUT/translator/"; cp "$H"/reef-metal-translator/*.cpp "$OUT/translator/"; T="$OUT/translator"
for f in "$H/pear-metal-gl.cpp" "$T"/*.cpp; do
	o="$OUT/o/$(basename "$f" .cpp).o"; OBJ="$OBJ $o"
	"$CXX" $FLAGS -c "$f" -o "$o" & PIDS="$PIDS $!"
done
for p in $PIDS; do wait "$p"; done
# libreef-metal-msl.so: the Metal Shading Language front end (newLibraryWithSource:), which the translator loads from its own folder.
# The same sources and overlay as compiler/build-bsd.sh; clang's libraries are linked statically.
M="$OUT/reef-msl"; C="$(dirname "$H")/compiler/reef-msl"
mkdir -p "$M" "$OUT/msl"; cp -R "$(dirname "$H")/upstream/reef-msl/." "$M/"; cp -R "$C/." "$M/"
{
	printf '#include "frontend.h"\n\nnamespace cutefish::reef::metal::msl {\n\nconst Header headers[] = {\n'
	for n in metal_stdlib metal_types metal_type_traits metal_swizzle metal_matrix metal_math metal_common metal_integer metal_geometric metal_relational metal_texture metal_compute metal_atomic metal_pack metal_graphics simd/simd.h; do
		printf '    {"%s", R"__msl__(' "$n"; cat "$M/include/$n"; printf ')__msl__"},\n'
	done
	printf '    {nullptr, nullptr},\n};\n\n}\n'
} > "$OUT/msl/headers.cpp"
MOBJ=""; PIDS=""
for f in "$M/attributes.cpp" "$M/compile.cpp" "$M/entry_points.cpp" "$M/types.cpp" "$M/argument_buffers.cpp" "$M/lower.cpp" "$M/source.cpp" "$OUT/msl/headers.cpp"; do
	o="$OUT/msl/$(basename "$f" .cpp).o"; MOBJ="$MOBJ $o"
	"$CXX" $S -std=c++20 -O2 -fPIC -fno-rtti -I"$M" -I"$LI" -D_GNU_SOURCE -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS -Wno-deprecated-declarations -c "$f" -o "$o" & PIDS="$PIDS $!"
done
for p in $PIDS; do wait "$p"; done
A=""; for n in CodeGen Frontend FrontendTool Serialization Driver Parse Sema Analysis AST ASTMatchers Edit Lex Basic APINotes Support; do [ -f "$L/lib/libclang$n.a" ] && A="$A $L/lib/libclang$n.a"; done
"$CXX" $S -shared $MOBJ -Wl,--start-group $A -Wl,--end-group "$L/lib/libLLVM-19.so" -Wl,-rpath,"$L/lib" -o "$OUT/libreef-metal-msl.so"
"$CXX" $S -pthread $OBJ "$L/lib/libLLVM-19.so" "$P/lib/libgbm.so.1" "$P/lib/libEGL.so.1" "$P/lib/libOpenGL.so.0" \
	-Wl,--allow-shlib-undefined -Wl,-rpath,"$L/lib" -o "$OUT/pear-metal-gl"
ls -l "$OUT/pear-metal-gl"
