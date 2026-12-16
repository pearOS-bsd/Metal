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
| 10 | Texture views, what Metal asks of any texture or buffer | CoreImage, QuartzCore | done: views of a type, levels, slices and swizzle, parent and buffer properties, resource ids.  Open: `newTextureViewWithDescriptor:`, shared texture handles |
| 11 | Compute textures and samplers, indirect dispatch and draws, `useResource` / `useHeap`, line width | CoreImage, QuartzCore, RenderBox | done.  Open: tile shading and imageblocks (QuartzCore) |
| 12 | Argument encoders, visible function tables, function handles, binary archives, dynamic libraries, `newLibraryWithSource:` | CoreImage, RenderBox | argument encoders done (and argument buffers written by hand with `gpuAddress` / `gpuResourceID`); `newLibraryWithSource:` done (both variants, `docs/MSL.md`); binary archives done in the driver (`tests/archive` prints Apple's lines: made empty, filled, serialized, read back, `FailOnBinaryArchiveMiss`; the file is ours and holds pipeline names, a Mac's holds machine code of its GPU, so an archive does not travel between the two).  Visible function tables and function handles, compute and render stages (`MTLComputePipelineDescriptor.linkedFunctions`, `functionHandleWithFunction:` and `functionHandleWithFunction:stage:`, `newVisibleFunctionTableWithDescriptor:` and `...stage:`, `setFunction:atIndex:`, `setFunctions:withRange:`, `setVisibleFunctionTable:atBufferIndex:` on the compute encoder, `setVertexVisibleFunctionTable:` / `setFragmentVisibleFunctionTable:` on the render encoder, `supportsFunctionPointers` YES; helper requests `PMW_FUNCTION_HANDLE`, `PMW_VFT_NEW`, `PMW_VFT_SET` and record `PMWC_SET_VFT` over `metal2vulkan-runtime`'s `function_table.rs`; `pear-msl` knows `visible_function_table<R(A...)>`).  **Run on pearOS 2026-12-16 (build VM, lavapipe): `tests/functiontable` prints "all ok" with the expected lines 11 22 9 14 28 12, then 7 22 13 10 28 16 (compute) and pixels 1.5 3 3.5 7 (fragment stage).**  CI cannot be the reference: Apple's paravirtual device has no function pointers (`-[_MTLComputePipelineState functionHandleWithFunction:]` asserts "Driver needs to override this"), so `tests/functiontable` stops there on the CI runner; its expected lines are the program's own arithmetic, and the runtime's answers (allocated size 256 + 8 per entry, handle type `MTLFunctionTypeVisible` 5) were measured on an M3 Max and an M4 per the `function_table.rs` doc comments, not re-checked here.  Open: `supportsFunctionPointersFromRender` still says NO, tile-stage tables, intersection tables, dynamic libraries (`supportsDynamicLibraries` says no, as the feature is not there) |
| 13 | Parallel render encoders, indirect command buffers, counters, ray tracing, mesh shaders | few or none of the four | parallel render encoders done (driver only: each sub-encoder writes its own list and the lists join the pass in the order the sub-encoders were made, `tests/parallel` equals Apple's lines with the sub-encoders filled on two threads; a sub-encoder does not start from default state, it inherits the previous one's, since the helper has one pass).  Command buffer times (`kernelStartTime`, `GPUStartTime`, `GPUEndTime`...) were zero and are now host time at commit, submission answer and completion, not GPU time.  Counters: Apple's paravirtual device has no counter sets, ours neither (`tests/counters`, same lines).  Indirect command buffers done in the driver (`tests/icb`: render and compute, filled on the CPU, executed by both encoders, same lines as Apple's; the helper never sees the buffer, the encoder replays its commands).  Visibility results done (`tests/visibility`: `visibilityResultBuffer`, `setVisibilityResultMode:offset:`, over a new record).  Open: ray tracing, mesh shaders (the device says no to both) |

**Rows 12 and 13: where the missing parts are.**  The shader translator of `reef-src` (`src/metal-translator`) does not fill them: it turns AIR into GLSL for an OpenGL host, and here AIR goes to SPIR-V in `metal2vulkan`.  Its metallib reader, reflection, function constants, linked functions and the encoding of indirect command buffers all have a counterpart in `metal2vulkan`, whose layout of an indirect command buffer is its own.  What is open is protocol and driver code over APIs that `metal2vulkan-runtime` already has: visible function tables and function handles (`function_table.rs`), indirect command buffers (`indirect_command_buffer.rs`, `execute_commands_in_buffer` on both encoders), dynamic libraries (`dynamic_library.rs`; `pear-msl` would also need to compile one), binary archives (`binary_archive/`).  None is a few lines: each needs new driver classes, new requests and a test against a Mac.

**Versions that belong together:** the driver changes of rows 3 to 5 need the helper of the same date (`pearOS-bsd/metal2vulkan`, branch `pearos`): an older helper refuses the new requests, `newDepthStencilStateWithDescriptor:` then answers nil.  Row 6 needs WindowServer and `d`'s `carender-stub` of the same date.

## State of the merge of rows 7 to 12 (2026-12-14, now on main)
Rows 7 to 12 above are on this branch and on `metal2vulkan`'s branch of the same name; they need each other.  Checked on the lab VM (the seven test programs, the SwiftUI programs on screen) and on the runner's Apple Metal.  On the GPU VM e2e `s01` passes 15/15 with them and the Dock and window glass are intact, but **`s36` could not be passed**: 13, 13, 20 and 18 of 24 with this branch, 18 and 5 of 24 with `main`'s driver and helper in the same session setup, the misses being late or lost menu input.  The same `main` passed 24/24 earlier that day.  The Finder is a client of the helper, so an effect of this branch is not excluded: run `s36` on a freshly booted VM for both before merging.

## Metal on by default?  (`wsbsd_metal_enable`, decided 2026-12-15: not yet)
`iso/overlay/etc-rc.conf` says `wsbsd_metal_enable="NO"`; the rc script itself defaults to YES.  Turning it on changes what every AppKit program does at start: each finds a device and connects to the helper, IconServices, QuartzCore and CoreImage then draw through Vulkan, which in a VM is lavapipe, that is the CPU, with the helper's own threads.  The earlier blocker, `s36` at 13 to 20 of 24 with this driver and also 18 and 5 of 24 with `main`'s, was not Metal: STATE.md ("SESSION SLOWDOWN", 2026-12-15) found the cause in the session getting slower with its age (darwinator's `ns_check` scanned every name for each no-more-senders request on every `mach_port_deallocate`, a 32-slot table that filled and dropped requests; wsbridge kept 53475 port names; NotificationCenter polled WindowServer 80 times a second), fixed in darwinator, `d` and WindowServer, after which `s36` runs again (35/38 of the whole suite).  What is left of the question is cost: with Metal on, IconServices, QuartzCore and CoreImage draw on lavapipe, that is on the CPU, in the helper's threads.  Not decided by measurement: a private VM with Metal off and on, `s01` and `s36` each run three times on a freshly booted machine, with the host's other VMs idle.  That was not possible on 2026-12-15 (5 GB of the host's memory free; the Mac VM and the GPU VM running), so the default stays NO.  What to run when the host is free: boot the same ISO twice (`wsbsd_metal_enable` NO, YES), `apps/finder-cocoa/test/e2e/run-all.sh` for s01 and s36 three times each, and compare the load average and the helper's CPU time (`top -b`) during s36.

**Measured 2026-12-15 evening, private VM** (ISO 31 `dv11.iso` + `cache4.img`, 6 GB, 4 CPUs, own ports; `wsbsd_metal` started with `service wsbsd_metal onestart` at the login window for ON, as `/etc` is read-only): the session with Metal ON starts normally (Dock, Finder, helper 470 MB, no error in the helper's log, load about 1.0 to 1.5, helper CPU time 17.6 s after 15 minutes, i.e. idle).  `s01`: ON 14/15 (once); OFF 15/15, 13/15, 13/15, 13/15 (fixture slots, a new file on the Desktop).  `s36`: ON and OFF both fail the tiling checks on this small VM (16/24 OFF), so it does not tell the two apart here.  So: Metal ON breaks nothing that OFF does not also break on this VM, but this VM is too small and its harness too noisy to certify the switch.  The default stays NO until the same two runs are made on the 16 GB / 8 CPU GPU VM when the release e2e is done with it.  Script: `wsbsd_metal onestart` before typing the password, then `run-all.sh -n 01 36`.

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
