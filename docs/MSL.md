# Metal Shading Language: `newLibraryWithSource:`

```
program -> PearMetalDriver -> PMW_LIBRARY_SOURCE -> pear-metal-helper -> pear-msl (process) -> AIR bitcode -> metal2vulkan -> SPIR-V
```

On a Mac, Metal.framework sends source to `MTLCompilerService`, a process of its own.  Here `pear-metal-helper` runs `pear-msl` for each library.

* **Compiler:** `compiler/pear-msl.cpp` (BSD-2-Clause) over `upstream/reef-msl` (the front end of pearOS-bsd/reef-src, BSD-3-Clause, `PROVENANCE.md`): clang 19 with a Metal standard library of its own, then a lowering to LLVM IR in AIR form.  Build: `compiler/build-bsd.sh OUTDIR` (FreeBSD package `llvm19`); `compiler/smoke.sh` is what CI runs.
* **Why a process:** `pear-metal-helper` is GPL-2.0 and LLVM is Apache-2.0, so they are not linked together.  A source that crashes clang also ends only that compile.
* **Versions:** clang 19 writes LLVM 19 bitcode with opaque pointers; the reader of `metal2vulkan` (`metal2vulkan-air`, its own, not LLVM) takes it as it takes Apple's typed-pointer bitcode.  No container is made: the helper loads bare AIR.
* **Install:** `pear-msl` beside `pear-metal-helper` (`/usr/local/libexec`); `PEAR_MSL` names another path.  clang is linked statically (about 36 MB stripped); `libLLVM.so.19.1` is the one Mesa needs anyway.
* **Options:** `languageVersion`, `preprocessorMacros`, `fastMathEnabled` / `mathMode`.  `libraryType` dynamic answers `MTLLibraryErrorUnsupported`.  `installName`, `libraries`, `preserveInvariance`, `optimizationLevel`, `mathFloatingPointFunctions`, `compileSymbolVisibility`, `maxTotalThreadsPerThreadgroup` are ignored.
* **Errors:** `MTLLibraryErrorDomain`, code 3 (compile failure) with clang's diagnostics (`program_source:LINE:COL: error: ...`) as the description; warnings give a library and an error of code 4.
* **Test:** `tests/msl.m`, the same program on a Mac (CI) and on pearOS.

## Limits
* The standard library is the one of `reef-msl`, not Apple's: a program that uses a function or type it lacks does not compile.
* Sources that are known to crash the front end (`reef-src/docs/METAL.md`): `[[function_constant]]` on a parameter or a struct member, an AIR function declared again with another type.  Here that is a compile error, not a crash of the program.
* The compile runs on the connection of the program: its other Metal requests wait until it ends.  Nothing is cached.
