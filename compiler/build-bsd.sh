#!/bin/sh
# Builds pear-msl (compiler/pear-msl.cpp + upstream/reef-msl) on FreeBSD with the llvm19 package.  clang's libraries are linked statically, LLVM is the shared
# libLLVM.so.19.1 that Mesa (mesa-dri) already needs in the image.
#   sh build-bsd.sh OUTDIR        -> OUTDIR/pear-msl (goes to /usr/local/libexec, next to pear-metal-helper)
set -e
OUT="${1:?output directory}"; H="$(cd "$(dirname "$0")" && pwd)"; S="$(dirname "$H")/upstream/reef-msl"; L="${LLVM19:-/usr/local/llvm19}"
[ -x "$L/bin/clang++" ] && [ -f "$L/lib/libclangCodeGen.a" ] || { echo "pear-msl: the llvm19 package is needed ($L)" >&2; exit 1; }
mkdir -p "$OUT/o"
# the front end: upstream/reef-msl, with the files of compiler/reef-msl ("Modified for pearOS") in place of theirs
rm -rf "$OUT/reef-msl"; cp -R "$S" "$OUT/reef-msl"; cp -R "$H/reef-msl/." "$OUT/reef-msl/"; S="$OUT/reef-msl"
# the Metal standard library headers as string literals (what upstream's embed.cmake writes)
{
	printf '#include "frontend.h"\n\nnamespace cutefish::reef::metal::msl {\n\nconst Header headers[] = {\n'
	for n in metal_stdlib metal_types metal_type_traits metal_swizzle metal_matrix metal_math metal_common metal_integer metal_geometric metal_relational metal_texture metal_compute metal_atomic metal_pack metal_graphics simd/simd.h; do
		printf '    {"%s", R"__msl__(' "$n"; cat "$S/include/$n"; printf ')__msl__"},\n'
	done
	printf '    {nullptr, nullptr},\n};\n\n}\n'
} > "$OUT/o/headers.cpp"
CXXFLAGS="-std=c++20 -O2 -fno-rtti -I$S -I$L/include -D_GNU_SOURCE -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS -Wno-deprecated-declarations"
OBJ=""; PIDS=""
for f in "$H/pear-msl.cpp" "$S/attributes.cpp" "$S/compile.cpp" "$S/entry_points.cpp" "$S/types.cpp" "$S/argument_buffers.cpp" "$S/lower.cpp" "$S/source.cpp" "$OUT/o/headers.cpp"; do
	o="$OUT/o/$(basename "$f" .cpp).o"; OBJ="$OBJ $o"
	"$L/bin/clang++" $CXXFLAGS -c "$f" -o "$o" & PIDS="$PIDS $!"
done
for p in $PIDS; do wait "$p"; done
A=""; for n in CodeGen Frontend FrontendTool Serialization Driver Parse Sema Analysis AST ASTMatchers Edit Lex Basic APINotes Support; do [ -f "$L/lib/libclang$n.a" ] && A="$A $L/lib/libclang$n.a"; done
"$L/bin/clang++" $OBJ -Wl,--start-group $A -Wl,--end-group "$L/lib/libLLVM-19.so" -Wl,-rpath,"$L/lib" -Wl,--gc-sections -o "$OUT/pear-msl"
"$L/bin/llvm-strip" "$OUT/pear-msl"
ls -l "$OUT/pear-msl"
