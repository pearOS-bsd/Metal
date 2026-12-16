# The Vulkan helper protocol (PearMetalDriver <-> pear-metal-helper)

pearOS' Metal is Apple's `Metal.framework` (from the dyld cache) with our driver bundle `PearMetalDriver` (this repository, BSD-2-Clause), loaded by Metal through the `IOAccelerator` node of darwinator's registry.  The GPU work is done by **pear-metal-helper**, a native FreeBSD program in `pearOS-bsd/metal2vulkan` (GPL-2.0-or-later, the Metal API of `metal2vulkan-runtime` on a Vulkan device: lavapipe in the VM, a real GPU later).  The two meet only here, through a socket: no GPL code is linked into a BSD repository (owner decision 2026-11-22).

```
Mac program -> Metal.framework (Apple) -> PearMetalDriver (MTLDevice, MTLBuffer, MTLCommandBuffer ... in the process)
                                              | stream socket /var/run/pear-metal.sock (PEAR_METAL_SOCKET), pmw.h
                                              v
                                  pear-metal-helper (FreeBSD, Rust) -> metal2vulkan-runtime -> Vulkan
```

## Messages
`driver/pmw.h` is the definition.  Every message is a 16-byte header (`op`, `len`, `seq`) and `len` bytes; every request gets a reply with the same `seq` (`status` 0 and an answer, or an error text).  Requests are answered in order, except `PMW_WAIT`, which the helper answers from a thread of its own when the GPU is done (the driver's reader thread hands each reply to its request by `seq`, so a wait does not hold the connection).

| request | body | answer |
|---|---|---|
| HELLO | u32 version | u32 version, u64 registry id, u32 flags, device name |
| BUFFER_NEW | u64 length (pages), u64 MTLResourceOptions, shm name | u64 handle, u64 GPU address |
| LIBRARY_NEW | metallib / AIR bytes | u64 handle, function names |
| LIBRARY_SOURCE | u32 language version, u32 flags, macros, Metal source (`docs/MSL.md`) | u64 handle, the compiler's warnings, function names |
| FUNCTION_NEW | u64 library, name | u64 handle, u32 MTLFunctionType |
| DYNLIB_NEW / DYNLIB_FILE / DYNLIB_SERIALIZE | u64 library; path; u64 dynamic library and path | u64 handle; u64 handle and install name; nothing |
| COMPUTE_PSO_NEW | u64 function | u64 handle, max threads per threadgroup, execution width, static threadgroup memory |
| COMMIT | u64 queue id, the command list | u64 submission id |
| WAIT | u64 submission id | u32 MTLCommandBufferStatus, error text |
| TEXTURE_IOSURFACE | pmw_texture_desc, pmw_iosurface_plane (surface id, plane, offset, bytesPerRow, planar) | u64 handle |
| DEPTH_STENCIL_NEW | pmw_depth_stencil_desc | u64 handle |
| LIMITS | - | u64 maxBufferLength of the Vulkan device |
| TEXTURE_VIEW_FULL | texture, format, type, swizzle, levels, slices | u64 handle, u64 resource id |
| ARGENC_NEW / ARGENC_ARGS | function and buffer index / descriptors | u64 handle, u64 encodedLength, u64 alignment |
| ARGENC_SET | encoder, argument buffer, offset, what, index, object | - (a constant: its offset) |
| RELEASE | u64 handle | - |

The command list of a commit is a sequence of records (`u16 code, u16 size, arguments`): encoder begin / end, set pipeline / buffer / bytes / threadgroup memory, dispatches, buffer copies and fills render pass, textures, samplers, pipelines, draws, render state (depth/stencil state, stencil reference, blend colour, fill mode, depth bias and clip), texture copies and mipmap generation, indirect dispatch and draws, line width, `useResource`.  Events and fences never reach the helper: the driver cuts a command buffer at its signals and waits and holds the later part back.  `pmw.h` lists every record.  A helper that does not know a record answers an error, so the driver and the helper are built and shipped together.

## Memory
A buffer is POSIX shared memory: the driver `shm_open`s a fresh name, sizes it to whole pages, maps it (that mapping is `-contents`), sends the name, the helper maps the same object and adopts it with `new_buffer_with_bytes_no_copy` (Vulkan external host memory), then the driver unlinks the name.  CPU writes before a commit and GPU writes after a completed command buffer are therefore seen by both sides without a copy.  darwinator passes `shm_open` of a Mac program to FreeBSD's `shm_open2`, so both processes name the same object.

`newBufferWithBytesNoCopy:` gets the caller's own pages: the driver copies them into a shared memory object and maps that object over them (`MAP_FIXED`), so the pointer does not change and both processes see the same memory; when the buffer dies the pages are made private again before the deallocator runs.

## IOSurface
`newTextureWithDescriptor:iosurface:plane:` (CAMetalLayer's drawables, CoreAnimation, CoreImage) sends the surface's id: the helper opens the surface's memory through darwinator's `/dev/iosurface` (`IOSURF_IOC_OPEN`, `src/iosurface_dev.h`: a descriptor of the POSIX shared memory object that backs every surface), maps it, adopts it as a no-copy buffer and makes the texture over the plane (`Buffer::new_texture_with_iosurface_plane`).  What the GPU draws is then in the surface's memory, where `IOSurfaceGetBaseAddress` of the program and the window server read it (`tests/surface.m`).

## Status
2026-11-28: compute and render work end to end (tests/compute, tests/render, tests/art); textures over IOSurfaces (tests/surface: the picture read back from the surface's memory).  Earlier the same day: the compute path (buffers, libraries, functions, compute pipelines, compute and blit encoders, commit, completion handlers, waitUntilCompleted) in the driver and the helper; render passes, textures, samplers, IOSurface-backed textures (WindowServer, CoreAnimation, RenderBox) next.

2026-12-15: compute pipelines take an optional list of linked functions (`PMW_COMPUTE_PSO_NEW`: `u32 n`, handles, `u32 m`, private handles); `PMW_FUNCTION_HANDLE`, `PMW_VFT_NEW`, `PMW_VFT_SET` and the record `PMWC_SET_VFT` carry function handles and visible function tables.  The helper must be the build of `metal2vulkan` branch `feature/metal-r4` or later: `feature/metal-r3` was based before rows 7 to 12 and lacked the constant of `PMWC_SET_VISIBILITY`, so its match swallowed every later record.

2026-12-16: `PMW_FUNCTION_HANDLE` and `PMW_VFT_NEW` take an optional trailing `u32 MTLRenderStages` (1 vertex, 2 fragment) when the pipeline is a render pipeline; `PMWC_SET_VFT` carries the stage (0 compute, 1 vertex, 2 fragment).  `FUNCTION_NEW` answers 5 / 6 / 7 / 8 for visible / intersection / mesh / object functions (it answered 0, so a handle's `functionType` was wrong).  Run: `tests/functiontable` all ok on the build VM.

2026-12-16: dynamic libraries.  `PMW_LIBRARY_SOURCE` flags 2 (dynamic: install name follows the macros) and 4 (linked against: count and install names); `PMW_DYNLIB_NEW` (24), `PMW_DYNLIB_FILE` (25), `PMW_DYNLIB_SERIALIZE` (26); `PMW_COMPUTE_PSO_NEW` takes `u32 k, k x dynamic library` after the private functions, `PMW_RENDER_PSO_NEW` one such list per stage after the linked functions.  Needs `metal2vulkan` `feature/metal-r4` at 4357efa or later (the helper now depends on `metal2vulkan-devtools` for the metallib writer).
