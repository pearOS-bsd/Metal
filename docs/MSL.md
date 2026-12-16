# Metal Shading Language: `newLibraryWithSource:`

```
program -> PearMetalDriver -> PMW_LIBRARY_SOURCE -> pear-metal-helper -> pear-msl (process) -> AIR bitcode -> metal2vulkan -> SPIR-V
```

On a Mac, Metal.framework sends source to `MTLCompilerService`, a process of its own.  Here `pear-metal-helper` runs `pear-msl` for each library.

* **Compiler:** `compiler/pear-msl.cpp` (BSD-2-Clause) over `upstream/reef-msl` (the front end of pearOS-bsd/reef-src, BSD-3-Clause, `PROVENANCE.md`): clang 19 with a Metal standard library of its own, then a lowering to LLVM IR in AIR form.  Build: `compiler/build-bsd.sh OUTDIR` (FreeBSD package `llvm19`); `compiler/smoke.sh` is what CI runs.
* **Changed for pearOS** (`compiler/reef-msl`, each file says `Modified for pearOS`; `build-bsd.sh` puts them over the upstream ones).  `reef-src` wrote AIR for its own GLSL translator; `metal2vulkan` reads what Apple's compiler writes: texture reads and writes with the read sampler, offset and access operands; depth format operand; atomics with the volatile flag and no sign token on load, store and exchange; compare-exchange returning the old value; integer names without sign (`clz`, `ctz` with their `i1`, `popcount`, `rotate`); functions AIR does not have written out (`step`, `smoothstep`, `fdim`, `cross`, `length`, `normalize`, `distance`, `reflect`, `refract`, `faceforward`); `copysign` as `llvm.copysign`; threadgroup arguments as `air.buffer` of address space 3; a `sampler` of one word (argument buffer layout); `abs` returning `T`; the SIMD-group and quad-group functions, which were missing.
* **Why a process:** `pear-metal-helper` is GPL-2.0 and LLVM is Apache-2.0, so they are not linked together.  A source that crashes clang also ends only that compile.
* **Versions:** clang 19 writes LLVM 19 bitcode with opaque pointers; the reader of `metal2vulkan` (`metal2vulkan-air`, its own, not LLVM) takes it as it takes Apple's typed-pointer bitcode.  No container is made: the helper loads bare AIR.
* **Install:** `pear-msl` beside `pear-metal-helper` (`/usr/local/libexec`); `PEAR_MSL` names another path.  clang is linked statically (about 36 MB stripped); `libLLVM.so.19.1` is the one Mesa needs anyway.
* **Options:** `languageVersion`, `preprocessorMacros`, `fastMathEnabled` / `mathMode`.  `libraryType` dynamic answers `MTLLibraryErrorUnsupported`.  `installName`, `libraries`, `preserveInvariance`, `optimizationLevel`, `mathFloatingPointFunctions`, `compileSymbolVisibility`, `maxTotalThreadsPerThreadgroup` are ignored.
* **Errors:** `MTLLibraryErrorDomain`, code 3 (compile failure) with clang's diagnostics (`program_source:LINE:COL: error: ...`) as the description.  A program with warnings gives a library and no error, as measured on a Mac (macOS 15).
* **Tests:** `tests/msl/probe.py SOCKET tests/msl/ops.metal` on FreeBSD (no Mac stack): every kernel of texture, SIMD-group, atomic, math, integer and pack operations must make a pipeline (14 of 14 on 2026-12-14, lavapipe).  `tests/msl.m`, the same program on a Mac (CI) and on pearOS.  `tests/features`, `tests/objects`, `tests/state`, `tests/nocopy` pass on pearOS with their shaders compiled from source.

## Function tables
`visible_function_table<R(A...)>` is a template of `compiler/reef-msl/include/metal_compute` (`Modified for pearOS`): a kernel or fragment argument with `[[buffer(n)]]` becomes an `air.visible_function_table` argument (a `ptr addrspace(1)` and a location index, as a texture is), `t[i]` is `air.get_function_pointer_visible_function_table`, and `size()` / `is_null()` are the two other intrinsics; a call through the pointer is an ordinary indirect call that `metal2vulkan` resolves among the `[[visible]]` functions.  Checked on pearOS with `tests/functiontable` (`all ok`) and in CI by `compiler/smoke.sh`.  Not the same as Apple's AIR: `air.arg_type_name` says `visible_function_table`, Apple's carries the signature; no reference AIR of a table was at hand.

## Limits
* A division by a literal zero (`x / 0.0f`) with safe math does not give infinity on pearOS: `metal2vulkan` (seen on lavapipe, 2026-12-14) returns other bits, with the same AIR a runtime zero divisor gives infinity as on a Mac.  To be fixed in `metal2vulkan`.
* The standard library is the one of `reef-msl`, not Apple's: a program that uses a function or type it lacks does not compile (for example `mad24` of vectors).
* A function of that library that `tests/msl/ops.metal` does not call may still be written in a form `metal2vulkan` does not read: the pipeline then fails with `UnknownIntrinsic` or `DeclaredSignatureMismatch`, naming it.  Add it to `ops.metal` with the fix.  Ray tracing, mesh shaders, imageblocks, sparse textures and indirect command encoding in shaders were not tried.
* Sources that are known to crash the front end (`reef-src/docs/METAL.md`): `[[function_constant]]` on a parameter or a struct member, an AIR function declared again with another type.  The compiler then ends with a signal, and the program gets a compile error.
* The compile runs on the connection of the program: its other Metal requests wait until it ends.  Nothing is cached.
