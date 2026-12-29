# Metal API surface: what programs ask, what we answer

Measured on 2026-12-14 on the FreeBSD lab VM (lavapipe) with the real `Metal.framework` of macOS 26.7.2 and `PearMetalDriver`, and compared with the same programs on macOS 26.7.2.

## How it is measured
* `tools/apisurface` runs **on pearOS**: it loads a framework from the cache, reads the selectors the image references (`__objc_selrefs`), matches them against the methods of the Metal protocols (read from Apple's `Metal.framework` at run time) and says whether our class implements each one.  A reference is an upper bound: the image can send it, not necessarily does.
* `apisurface --queries` asks the device every `max...` / `supports...` / size question; run it on the Mac and on pearOS and compare.
* A run of a program with `PEAR_METAL_MISSING=1` logs each selector sent to a `PearMTL*` object that nobody implements; `PEAR_METAL_DUMP=DIR` writes the IOSurfaces each command buffer used, so what the GPU drew can be seen without the window server.

## Surface by protocol, before this round (public and SPI methods together)
| protocol | implemented | inherited from Apple's base class | missing |
|---|---|---|---|
| MTLDevice | 33 | 551 | 40 |
| MTLCommandQueue | 14 | 0 | 44 |
| MTLCommandBuffer | 30 | 0 | 62 |
| MTLRenderCommandEncoder | 47 | 0 | 140 |
| MTLComputeCommandEncoder | 23 | 0 | 52 |
| MTLBlitCommandEncoder | 15 | 0 | 31 |
| MTLBuffer | 21 | 0 | 28 |
| MTLTexture | 39 | 0 | 47 |
| MTLLibrary / MTLFunction | 10 / 11 | 0 | 17 / 25 |
| MTLRenderPipelineState / MTLComputePipelineState | 7 / 8 | 0 | 20 / 11 |
| MTLHeap, MTLFence, MTLEvent, MTLSharedEvent, MTLArgumentEncoder, MTLParallelRenderCommandEncoder, MTLIndirectCommandBuffer, MTLDynamicLibrary, MTLBinaryArchive, MTLVisibleFunctionTable | no class at all | | all |

"Implemented" counted empty methods too: several state setters recorded nothing (below).

After this round: MTLDevice 35 / 549 / 40, MTLCommandBuffer 31 / 0 / 61, MTLRenderCommandEncoder 48 / 0 / 139, MTLBlitCommandEncoder 19 / 0 / 27 (and the state setters that were empty now record).

## What real programs did
| program | on pearOS before | cause |
|---|---|---|
| SwiftUI `Canvas` + `drawingGroup` | nothing drawn | RenderBox commits with `commitAndWaitUntilSubmitted`, which answered 0: nothing was committed |
| SwiftUI gradients with 3 or more stops (linear, radial, angular, elliptical) | black | `newBufferWithBytesNoCopy:` made a buffer the helper never saw |
| SwiftUI, any of the above, **on screen** | text only; now `Canvas`, `drawingGroup` and the five gradients are on screen, at the same places as on the Mac | three server-side causes and one in the driver (row 6); the app's own layer tree was already identical to the Mac's, including the 0 x 0 surface layers |
| Calculator | stopped with `SIGILL` in SwiftUICore before drawing | the lab VM, not Metal: `+[SFSCoreGlyphsBundle public]` answered nil and SwiftUI traps on it, because the SFSymbols framework there had no `Resources` link and no `Info.plist` for `NSBundle` (the image has both).  With them it runs: window, symbols, display.  Its button labels are blurred under the glass: window server compositing, open |

RenderBox itself aborts at start when `RenderBox.framework/Resources/default.metallib` is absent (`load_library`); the lab VM lacked it (the image gets it from `macdeps`).

## Gaps, in order
Order: what stops or corrupts what a real program draws, then what the four frameworks reference most.

| # | gap | who references it | state |
|---|---|---|---|
| 1 | `commitAndWaitUntilSubmitted` | QuartzCore, RenderBox | done |
| 2 | `newBufferWithBytesNoCopy:` (RenderBox gradients) | RenderBox at run time | done |
| 3 | Render state silently dropped: depth/stencil state, stencil reference, blend colour, fill mode, depth bias, depth clip; compute `setBufferOffset:atIndex:` | RenderBox at run time (depth/stencil, reference) | done; fill mode, depth bias and depth clip tested by `tests/raster` (same lines as Apple's) |
| 4 | Blit: texture to texture (three forms), `generateMipmapsForTexture:` | CoreImage, MetalKit, QuartzCore, RenderBox | done; mipmaps and the slice/level copy tested by `tests/raster` (same lines as Apple's) |
| 5 | `maxBufferLength` answered 0; `currentAllocatedSize` crashed | CoreImage, MetalKit | done |
| 6 | Show what was rendered: (a) WindowServer read `set_colorspace` / `GradientLayer` with a wrong length (`unknown command 0x40`; WindowServer `fix/ca-cmd40`); (b) the surface arrives as a port that `carender-stub` did not resolve; (c) WindowServer did not paint a layer with bounds 0 x 0, which is what the Mac sends (`contentsGravity bottomLeft` + `contentsRect`); (d) the server read the surface before the GPU was done: `commitAndWaitUntilSubmitted` now waits when the buffer writes an IOSurface | every SwiftUI drawing | done, merged 2026-12-14 (WindowServer, `d`, this repository, `metal2vulkan` `pearos`); checked on the GPU VM with the GL compositor: `Canvas`, `drawingGroup` and the gradients as on the Mac |
| 7 | Device queries answered by Apple's base class (some crashed) | CoreImage, QuartzCore, MetalKit | done for what a test runs: 64-bit integers, SIMD groups, argument buffers tier 2, resource heaps, indirect work, read-write textures, `recommendedMaxWorkingSetSize`, `sharedMemorySize`, `maxBufferLength`, `currentAllocatedSize`; no query crashes any more.  The others stay as the base class answers (mostly no): a feature must work before the query says yes |
| 8 | `MTLHeap`, `newTextureWithBytesNoCopy:length:descriptor:deallocator:` | QuartzCore, RenderBox | done.  A heap accounts its size; every resource has memory of its own, so two placement resources laid over the same bytes on purpose do not share them.  The no-copy texture packs its rows (width x bytes per pixel, as measured); a width whose row is not a multiple of 16 bytes answers nil here, a texture on the Mac |
| 9 | Events, shared events, fences | QuartzCore, RenderBox | done inside a process: CPU and GPU signal and wait, listeners, two queues (a command buffer is cut at its signals and waits).  Not across processes (`newSharedEventHandle`, mach ports: nil) |
| 10 | Texture views, what Metal asks of any texture or buffer | CoreImage, QuartzCore | done: views of a type, levels, slices and swizzle, parent and buffer properties, resource ids.  `newTextureViewWithDescriptor:` (macOS 26) done 2026-12-29 (`tests/objects` prints the Mac's line).  Open: shared texture handles |
| 11 | Compute textures and samplers, indirect dispatch and draws, `useResource` / `useHeap`, line width | CoreImage, QuartzCore, RenderBox | done.  Open: tile shading and imageblocks (QuartzCore) |
| 12 | Argument encoders, visible function tables, function handles, binary archives, dynamic libraries, `newLibraryWithSource:` | CoreImage, RenderBox | argument encoders done (and argument buffers written by hand with `gpuAddress` / `gpuResourceID`); `newLibraryWithSource:` done (both variants, `docs/MSL.md`); binary archives done in the driver (`tests/archive` prints Apple's lines: made empty, filled, serialized, read back, `FailOnBinaryArchiveMiss`; the file is ours and holds pipeline names, a Mac's holds machine code of its GPU, so an archive does not travel between the two).  Visible function tables and function handles, compute and render stages (`MTLComputePipelineDescriptor.linkedFunctions`, `functionHandleWithFunction:` and `functionHandleWithFunction:stage:`, `newVisibleFunctionTableWithDescriptor:` and `...stage:`, `setFunction:atIndex:`, `setFunctions:withRange:`, `setVisibleFunctionTable:atBufferIndex:` on the compute encoder, `setVertexVisibleFunctionTable:` / `setFragmentVisibleFunctionTable:` on the render encoder, `supportsFunctionPointers` YES; helper requests `PMW_FUNCTION_HANDLE`, `PMW_VFT_NEW`, `PMW_VFT_SET` and record `PMWC_SET_VFT` over `metal2vulkan-runtime`'s `function_table.rs`; `pear-msl` knows `visible_function_table<R(A...)>`).  **Run on pearOS 2026-12-16 (build VM, lavapipe): `tests/functiontable` prints "all ok" with the expected lines 11 22 9 14 28 12, then 7 22 13 10 28 16 (compute) and pixels 1.5 3 3.5 7 (fragment stage).**  CI cannot be the reference: Apple's paravirtual device has no function pointers (`-[_MTLComputePipelineState functionHandleWithFunction:]` asserts "Driver needs to override this"), so `tests/functiontable` stops there on the CI runner; its expected lines are the program's own arithmetic, and the runtime's answers (allocated size 256 + 8 per entry, handle type `MTLFunctionTypeVisible` 5) were measured on an M3 Max and an M4 per the `function_table.rs` doc comments, not re-checked here.  **Dynamic libraries, run on pearOS 2026-12-16 (build VM, lavapipe): `tests/dynlib` prints "all ok"**: `newLibraryWithSource:` with `libraryType` dynamic and an `installName` (refused without one, as the Mac answers), `newDynamicLibrary:error:` (refuses an executable library), `label`, `installName`, `MTLCompileOptions.libraries` (a client kernel calls `dyl_scale` and `dyl_add` of the library: 1 102 4 103 7 104 ...), `preloadedLibraries` of a compute descriptor and `vertexPreloadedLibraries` / `fragmentPreloadedLibraries` of a render one (the render path is written, not run), `serializeToURL:error:` and `newDynamicLibraryWithURL:error:` (read back, linked), a missing file refused; `supportsDynamicLibraries` YES.  How: `pear-msl --dynamic` keeps the mangled C++ name of a `[[visible]]` function (what a dynamic library exports), `--link INSTALLNAME` writes `air.dyld_lib_table`, `air.dyld_str_table` and `air.dyld_flat_table` (the imports) as Apple's AIR linker does; the helper makes the dynamic library a metallib of file type 2 (one shared module, `HDYN` with the install name) and `metal2vulkan-runtime`'s `DynamicLibrary` links it at pipeline creation; the driver passes the libraries of a library's compile options and of the descriptor in the pipeline request.  Not the same as Apple: (a) the libraries of the compile options are linked from the objects given, not loaded by install name from a file at pipeline creation, so a file replaced afterwards is not picked up; (b) a library read from a file (`newLibraryWithData:` / URL of a dynamic metallib) still says type executable; (c) a client compiled without `libraries` and linked only through `preloadedLibraries` is refused (its visible declarations keep their plain names, as a function table's entries need), which is unverified against Apple because the CI runner's paravirtual device has no dynamic libraries (`tests/dynlib` stops there with a notice), so no Mac reference line exists yet; the "refused without install name" and "type 1" lines were measured on that runner.  Open: tile-stage tables, intersection tables |
| 14 | A drawable presented from a scheduled handler (`[cb addScheduledHandler:^{ [drawable present]; }]`, what Chess does; Apple's samples too) | Chess, MetalKit samples | done 2026-12-19: while the scheduled handlers of a command buffer run, `-[CAMetalDrawable present]`, `presentAtTime:` and `presentAfterMinimumDuration:` are held until the buffer completes (a present at submit time put the half-drawn surface on screen once and never again); `tests/presentsched.m` (MODE=present, sched, mtk-present, mtk-sched; NEST=1, MTK_ONCE=1), all four draw in a window on pearOS.  NOT enough for Chess itself, see `docs/development/apps/chess.md` |
| 13 | Parallel render encoders, indirect command buffers, counters, ray tracing, mesh shaders | few or none of the four | parallel render encoders done (driver only: each sub-encoder writes its own list and the lists join the pass in the order the sub-encoders were made, `tests/parallel` equals Apple's lines with the sub-encoders filled on two threads; a sub-encoder does not start from default state, it inherits the previous one's, since the helper has one pass).  Command buffer times (`kernelStartTime`, `GPUStartTime`, `GPUEndTime`...) were zero and are now host time at commit, submission answer and completion, not GPU time.  Counters: Apple's paravirtual device has no counter sets, ours neither (`tests/counters`, same lines).  Indirect command buffers done in the driver (`tests/icb`: render and compute, filled on the CPU, executed by both encoders, same lines as Apple's; the helper never sees the buffer, the encoder replays its commands).  Visibility results done (`tests/visibility`: `visibilityResultBuffer`, `setVisibilityResultMode:offset:`, over a new record).  Open: ray tracing, mesh shaders (the device says no to both) |

**Rows 12 and 13: where the missing parts are.**  The shader translator of `reef-src` (`src/metal-translator`) does not fill them: it turns AIR into GLSL for an OpenGL host, and here AIR goes to SPIR-V in `metal2vulkan`.  Its metallib reader, reflection, function constants, linked functions and the encoding of indirect command buffers all have a counterpart in `metal2vulkan`, whose layout of an indirect command buffer is its own.  What is open is protocol and driver code over APIs that `metal2vulkan-runtime` already has: visible function tables and function handles (`function_table.rs`), indirect command buffers (`indirect_command_buffer.rs`, `execute_commands_in_buffer` on both encoders), dynamic libraries (`dynamic_library.rs`; `pear-msl` would also need to compile one), binary archives (`binary_archive/`).  None is a few lines: each needs new driver classes, new requests and a test against a Mac.

**Versions that belong together:** the driver changes of rows 3 to 5 need the helper of the same date (`pearOS-bsd/metal2vulkan`, branch `pearos`): an older helper refuses the new requests, `newDepthStencilStateWithDescriptor:` then answers nil.  Row 6 needs WindowServer and `d`'s `carender-stub` of the same date.

## State of the merge of rows 7 to 12 (2026-12-14, now on main)
Rows 7 to 12 above are on this branch and on `metal2vulkan`'s branch of the same name; they need each other.  Checked on the lab VM (the seven test programs, the SwiftUI programs on screen) and on the runner's Apple Metal.  On the GPU VM e2e `s01` passes 15/15 with them and the Dock and window glass are intact, but **`s36` could not be passed**: 13, 13, 20 and 18 of 24 with this branch, 18 and 5 of 24 with `main`'s driver and helper in the same session setup, the misses being late or lost menu input.  The same `main` passed 24/24 earlier that day.  The Finder is a client of the helper, so an effect of this branch is not excluded: run `s36` on a freshly booted VM for both before merging.

## Metal on by default for applications (`wsbsd_metal_enable="AUTO"`, decided 2026-12-29)
`iso/launchd/pearos.conf` says `AUTO`: `pear-metal-helper` starts when the machine has at least 3.5 GB of memory (`YES` starts it always, `NO` never).  A program gets a device only when the whole path works; otherwise `MTLCreateSystemDefaultDevice` answers nil and it draws on the CPU, as with Metal off:

| case | what happens (`tests/helpergone`, pearOS VM) |
|---|---|
| no helper (little memory, `NO`, not installed) | device nil, `MTLCopyAllDevices` empty |
| helper without a usable Vulkan device | device nil: the driver sends `HELLO` when the device is made, and the helper fails it |
| helper dies under a running program | the command buffers end with an error; before, the next request killed the program with `SIGPIPE` |
| helper dies | `daemon -r` starts it again; programs started afterwards use it, running ones keep the error |

**Who gets a device.**  Applications outside `/System` and `/usr` (what a user installs: the programs that need Metal).  The system's own programs get none, so the desktop draws as it did with Metal off; `PEAR_METAL_SYSTEM=1` gives them one.  WindowServer is not a Mac program and talks to the helper itself: `boot/macdesktop` sets `WS_GLASS_GPU=0` (its software compositor would run QuartzCore's glass shaders on lavapipe for every frame).

Why the system's programs are left out, measured with a device for everything (lavapipe):
* The Finder's desktop drew no files and no names (one boot: still empty after 6 minutes and two restarts of the Finder; with the helper stopped and the Finder started again, all there).  Twice it came late or after a restart.  Cause not found.
* The Dock of a cold session showed three broken icons (the last ones asked for).  `iconservicesagent`'s first renders came back nearly flat, it fell back to the bundle's `.icns`, and the Dock got garbage at 128 px.  Cause not found.

Calculator and TextEdit drew right with a device.  Both bugs have to be found before the system's programs get one.

Measured on a private VM (ISO dv26 with the changes copied in, 6 GB, 4 CPUs, lavapipe): the helper holds about 20 MB until a program uses Metal, about 150 MB with Calculator, about 500 MB when the icon agent used it too.  Calculator draws as on the Mac.  Not run: the full e2e suite, a real GPU, arm64.

## Not done, and why
* **Compiling Metal source** is done by `pear-msl` (`docs/MSL.md`), not by Apple's compiler service.
* **A real GPU.**  None is available to the VMs; see the next section.
* **Visible / intersection function tables, function handles, dynamic libraries, stitched libraries** (CoreImage, RenderBox reference them): each needs its own path through the helper.
* **Tile shaders and imageblocks, residency sets, ray tracing, mesh shaders, tessellation, the `MTL4` types** (indirect command buffers, visibility results and parallel encoders are done; the device has no counter sets, as the Mac's paravirtual device).  The device answers no, or does not implement the call.
* **Across processes:** shared event and shared texture handles.
* **Nested argument encoders** (`newArgumentEncoderForBufferAtIndex:`).

## Using the host GPU instead of lavapipe
The helper asks the runtime for its default device, which prefers a discrete GPU, then integrated, virtual and CPU: it already takes a real GPU when a Vulkan driver shows one.

**Real hardware.** Needed: the DRM driver of the GPU loaded (`i915kms` / `amdgpu` of `drm-61-kmod`) before `wsbsd_metal` starts, Mesa's ANV / RADV (in `mesa-dri`, already copied into the image), and the Vulkan loader (in the image).  **Not verified on any hardware**: that the drivers accept the helper's imports of shared memory and IOSurface memory as buffers (`VK_EXT_external_memory_host`), and the tests of this repository on ANV and RADV.

**In QEMU.** virgl gives OpenGL only, so it cannot carry Metal.  The way is Venus (Vulkan over virtio-gpu), and all three parts are missing today:
1. Host: QEMU 9.2 or later with `virtio-vga-gl,venus=on,blob=on,hostmem=...` and virglrenderer built with Venus (the development laptop has QEMU 8.2.2).
2. Guest kernel: `pearOS-bsd/virtio` has no blob resources, no host-visible shared memory region and no `context_init` (its `PORTING.md`).
3. Guest user space: Mesa's `virtio` Vulkan driver (`libvulkan_virtio.so`); FreeBSD 14.5's `mesa-dri` package does not ship it, so Mesa has to be built with `-Dvulkan-drivers=virtio` (not tried).

A PCI passthrough of a second GPU is the other way (VFIO on the host, the hardware path in the guest); not tried.

## Differences from the Mac that are known and kept
* `newBufferWithBytesNoCopy:` with a pointer or length that is not whole pages answers nil; the Mac measured (a virtual GPU) answered a buffer.
* `commitAndWaitUntilSubmitted` waits for completion when the command buffer uses an IOSurface (the Mac returns at submission and lets the display wait on the surface's fences; `MTLFence` / shared events are not implemented).  Not on the completion queue, where the wait could not end.
* Two no-copy buffers over the same pages at once are not supported: the second is refused (the Mac measured answered a buffer).
* The Mac VM's virtual GPU refuses shared-storage heaps and answers nil for the no-copy texture; Apple's Metal on a GitHub runner makes it.
* The Mac measured answers 0 to `currentAllocatedSize`; ours counts the bytes of the live buffers and textures.
