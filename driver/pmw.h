/* pmw.h: the wire of PearMetalDriver (BSD-2-Clause, this repository) and the Vulkan helper (pearOS-bsd/metal2vulkan, GPL, its own process).
 * The helper is reached only through this protocol: a stream socket (PMW_SOCKET), little endian, every message a header and a body.
 * Requests are answered in order with a reply of the same seq (status 0 = done; else an error text as the body).  The command list of a
 * command buffer is recorded in the driver and travels whole at commit (PMW_COMMIT); its completion comes back as the reply of PMW_WAIT.
 * Memory that both sides use (buffers, linear textures) is POSIX shared memory made by the driver (shm_open name in the request):
 * the helper maps the same object and adopts it as host memory, so -contents of a buffer is the memory the GPU reads and writes.
 * Documentation: docs/HELPER-PROTOCOL.md. */
#ifndef PMW_H
#define PMW_H
#include <stdint.h>

#define PMW_SOCKET	"/var/run/pear-metal.sock"
#define PMW_VERSION	1

typedef struct { uint32_t op, len; uint64_t seq; } pmw_hdr;	/* len: bytes of the body after the header */
typedef struct { uint32_t status, len; uint64_t seq; } pmw_rep;	/* reply: status 0, then len bytes of answer */

enum pmw_op {
	PMW_HELLO = 1,		/* u32 version -> u32 version, u64 registry id, u32 flags, name (NUL-terminated) */
	PMW_RELEASE = 2,	/* u64 handle -> nothing */
	PMW_LIMITS = 3,		/* nothing -> u64 maxBufferLength of the helper's Vulkan device */
	PMW_BUFFER_NEW = 10,	/* u64 length, u64 options (MTLResourceOptions), shm name (NUL-terminated, empty: private memory) -> u64 handle, u64 gpu address */
	PMW_TEXTURE_NEW = 11,	/* pmw_texture_desc, shm name (empty: the helper owns the memory) -> u64 handle, u64 resource id (every request that makes a texture or a sampler answers both) */
	PMW_TEXTURE_REPLACE = 12, /* u64 tex, pmw_region, u32 level, u32 slice, u64 bytesPerRow, u64 bytesPerImage, the bytes -> nothing */
	PMW_TEXTURE_GET = 13,	/* u64 tex, pmw_region, u32 level, u32 slice, u64 bytesPerRow, u64 bytesPerImage -> the bytes */
	PMW_TEXTURE_IOSURFACE = 14, /* pmw_texture_desc, pmw_iosurface_plane -> u64 handle: a texture over the memory of an IOSurface (the helper opens it through darwinator's /dev/iosurface) */
	PMW_TEXTURE_VIEW = 15,	/* u64 texture, u32 MTLPixelFormat -> u64 handle: newTextureViewWithPixelFormat: */
	PMW_BUFFER_TEXTURE = 16, /* u64 buffer, u64 offset, u64 bytesPerRow, pmw_texture_desc -> u64 handle: -[MTLBuffer newTextureWithDescriptor:offset:bytesPerRow:] */
	PMW_TEXTURE_VIEW_FULL = 17, /* u64 texture, u32 format, u32 type, u32 has swizzle, u32 r g b a, u64 level, levels, slice, slices -> u64 handle, u64 resource id */
	PMW_LIBRARY_NEW = 20,	/* the metallib (or AIR bitcode) bytes -> u64 handle, then the function names (NUL-separated) */
	PMW_LIBRARY_FILE = 22,	/* a metallib path (NUL-terminated) the helper reads itself (a system library such as QuartzCore's, for a native client) -> as PMW_LIBRARY_NEW */
	PMW_LIBRARY_SOURCE = 23, /* Metal Shading Language (newLibraryWithSource:): u32 MTLLanguageVersion (0: newest), u32 flags (1: no fast math, 2: a dynamic library, 4: linked against dynamic libraries), u32 n, n x "NAME=VALUE" (NUL-terminated), [flags 2: the install name (NUL-terminated)] [flags 4: u32 count, the install names (NUL-terminated)], the source (the rest)
				  * -> u64 handle, u32 length of the compiler's warnings, the warnings, the function names (NUL-separated); a failure's error text is the compiler's diagnostics */
	PMW_DYNLIB_NEW = 24,	/* u64 library (made with options.libraryType dynamic) -> u64 handle: newDynamicLibrary:error: */
	PMW_DYNLIB_FILE = 25,	/* path (NUL-terminated) -> u64 handle, the install name (NUL-terminated): newDynamicLibraryWithURL:error: */
	PMW_DYNLIB_SERIALIZE = 26, /* u64 dynamic library, path (NUL-terminated) -> nothing: serializeToURL:error: */
	PMW_FUNCTION_NEW = 21,	/* u64 library, name (NUL-terminated) -> u64 handle, u32 function type (MTLFunctionType) */
	PMW_COMPUTE_PSO_NEW = 30, /* u64 function [, u32 n, n x u64 linked function, u32 m, m x u64 private function [, u32 k, k x u64 dynamic library]] -> u64 handle, u32 maxTotalThreadsPerThreadgroup, u32 threadExecutionWidth, u32 static threadgroup memory */
	PMW_RENDER_PSO_NEW = 31,  /* pmw_render_desc [, u32 n, n x {u32 attribute, MTLVertexFormat, offset, buffer}, u32 m, m x {u32 buffer, stride, MTLVertexStepFunction, step rate}] -> u64 handle */
	PMW_SAMPLER_NEW = 32,	/* pmw_sampler_desc -> u64 handle */
	PMW_DEPTH_STENCIL_NEW = 33, /* pmw_depth_stencil_desc -> u64 handle */
	PMW_ARGENC_NEW = 34,	/* u64 function, u32 buffer index -> u64 handle, u64 encodedLength, u64 alignment */
	PMW_ARGENC_ARGS = 35,	/* u32 n, n x {u32 dataType, index, arrayLength, access, textureType, constantBlockAlignment} -> as PMW_ARGENC_NEW */
	PMW_ARGENC_SET = 36,	/* u64 encoder, u64 argument buffer, u64 offset, u32 kind (0 buffer, 1 texture, 2 sampler, 3 constant), u32 index, u64 object, u64 object offset -> kind 3: u64 the constant's offset in the buffer */
	PMW_FUNCTION_HANDLE = 37, /* u64 compute pipeline, u64 function -> u32 found (0: nil), u64 handle: functionHandleWithFunction: */
	PMW_VFT_NEW = 38,	/* u64 compute pipeline, u64 function count -> u64 table, u64 resource id, u64 allocated size: newVisibleFunctionTableWithDescriptor: */
	PMW_VFT_SET = 39,	/* u64 table, u32 first, u32 n, n x u64 function handle (0: null entry) -> nothing */
	PMW_COMMIT = 40,	/* u64 queue id (the driver's), the command list (pmw_cmd records) -> u64 submission id */
	PMW_WAIT = 41,		/* u64 submission id -> u32 MTLCommandBufferStatus, error text */
};

/* the command list of PMW_COMMIT: records of u16 code, u16 size (bytes of the record, header included), the arguments */
enum pmw_cmd_code {
	PMWC_COMPUTE_BEGIN = 1,	/* nothing */
	PMWC_RENDER_BEGIN = 2,	/* pmw_render_pass */
	PMWC_BLIT_BEGIN = 3,
	PMWC_END = 4,		/* end of the encoder */
	PMWC_SET_COMPUTE_PSO = 10,	/* u64 pso */
	PMWC_SET_BUFFER = 11,	/* u32 stage (0 compute, 1 vertex, 2 fragment), u32 index, u64 buffer, u64 offset */
	PMWC_SET_BYTES = 12,	/* u32 stage, u32 index, the bytes */
	PMWC_SET_TEXTURE = 13,	/* u32 stage, u32 index, u64 texture */
	PMWC_SET_SAMPLER = 14,	/* u32 stage, u32 index, u64 sampler */
	PMWC_SET_TG_MEMORY = 15,	/* u32 index, u32 length */
	PMWC_DISPATCH_THREADS = 20,	/* u64 grid w h d, u64 threadgroup w h d */
	PMWC_DISPATCH_TGROUPS = 21,	/* u64 threadgroups w h d, u64 threadgroup w h d */
	PMWC_DISPATCH_INDIRECT = 22, /* u64 buffer, u64 offset, u64 threadgroup w h d */
	PMWC_SET_RENDER_PSO = 30,	/* u64 pso */
	PMWC_SET_VIEWPORT = 31,	/* 6 doubles */
	PMWC_SET_SCISSOR = 32,	/* 4 u64 */
	PMWC_DRAW = 33,		/* u32 primitive, u32 pad, u64 vertexStart, u64 vertexCount, u64 instanceCount, u64 baseInstance */
	PMWC_DRAW_INDEXED = 34,	/* u32 primitive, u32 indexType, u64 indexCount, u64 indexBuffer, u64 indexOffset, u64 instanceCount, i64 baseVertex, u64 baseInstance */
	PMWC_COPY_BUF = 40,	/* u64 src, u64 srcOffset, u64 dst, u64 dstOffset, u64 size */
	PMWC_FILL_BUF = 41,	/* u64 buf, u64 offset, u64 length, u32 value byte */
	PMWC_COPY_BUF_TEX = 42,	/* u64 buf, u64 offset, u64 bytesPerRow, u64 bytesPerImage, u64 size w h d, u64 tex, u64 slice, u64 level, u64 origin x y z */
	PMWC_COPY_TEX_BUF = 43,	/* u64 tex, u64 slice, u64 level, u64 origin x y z, u64 size w h d, u64 buf, u64 offset, u64 bytesPerRow, u64 bytesPerImage */
	PMWC_SET_CULL = 35,	/* u32 MTLCullMode, u32 MTLWinding */
	PMWC_SET_DEPTH_STENCIL = 36, /* u64 depth stencil state (0: nil, Metal's default) */
	PMWC_SET_STENCIL_REF = 37, /* u32 front, u32 back */
	PMWC_SET_BLEND_COLOR = 38, /* 4 floats: red, green, blue, alpha */
	PMWC_SET_FILL_MODE = 39,  /* u32 MTLTriangleFillMode */
	PMWC_COPY_TEX_TEX = 44,	/* u64 src, slice, level, origin x y z, size w h d, u64 dst, slice, level, origin x y z */
	PMWC_SET_DEPTH_BIAS = 45, /* 3 floats: bias, slope scale, clamp */
	PMWC_SET_DEPTH_CLIP = 46, /* u32 MTLDepthClipMode */
	PMWC_COPY_TEXTURE = 47,	/* u64 src, u64 dst: every slice and level the two share */
	PMWC_GEN_MIPMAPS = 48,	/* u64 texture */
	PMWC_DRAW_INDIRECT = 49, /* u32 primitive, u32 pad, u64 buffer, u64 offset */
	PMWC_DRAW_INDEXED_INDIRECT = 50, /* u32 primitive, u32 indexType, u64 indexBuffer, u64 indexOffset, u64 buffer, u64 offset */
	PMWC_SET_LINE_WIDTH = 51, /* f32 */
	PMWC_SET_VISIBILITY = 53, /* u32 MTLVisibilityResultMode, u32 pad, u64 offset */
	PMWC_SET_VFT = 54,	/* u32 stage (0 compute), u32 index, u64 table (0: unbind): setVisibleFunctionTable:atBufferIndex: */
	PMWC_USE_RESOURCE = 52,	/* u32 encoder (0 compute, 1 render), u32 MTLResourceUsage, u32 MTLRenderStages, u32 texture?, u64 handle */
	PMWC_MEMORY_BARRIER = 55, /* u32 encoder (0 compute, 1 render), u32 MTLBarrierScope, u32 after, u32 before (MTLRenderStages, 0 for compute) */
};

/* PMWC_RENDER_BEGIN: the attachments of the pass; visibility = the buffer of visibilityResultBuffer (0: none), vis_type = visibilityResultType (0 reset, 1 accumulate) */
typedef struct { uint64_t tex, level, slice; uint32_t load, store; double clear[4]; } pmw_color_att;
typedef struct { pmw_color_att color[8]; uint64_t depth_tex; uint32_t depth_load, depth_store; double depth_clear; uint64_t stencil_tex; uint32_t stencil_load, stencil_store, stencil_clear, pad; uint64_t visibility; uint32_t vis_type, pad2; } pmw_render_pass;
/* PMW_RENDER_PSO_NEW */
typedef struct { uint32_t format, blending, src_rgb, dst_rgb, rgb_op, src_a, dst_a, a_op, write_mask; } pmw_blend;
typedef struct { uint64_t vertex_fn, fragment_fn; uint32_t samples, depth_format, stencil_format, pad; pmw_blend color[8]; } pmw_render_desc;
/* PMW_SAMPLER_NEW */
typedef struct { uint32_t min, mag, mip, s, t, r, border, normalized, compare, max_aniso; float lod_min, lod_max; } pmw_sampler_desc;

/* PMW_DEPTH_STENCIL_NEW: MTLDepthStencilDescriptor; the values are Metal's (MTLCompareFunction, MTLStencilOperation) */
typedef struct { uint32_t compare, stencil_fail, depth_fail, pass, read_mask, write_mask; } pmw_stencil;
typedef struct { uint32_t depth_compare, depth_write; pmw_stencil front, back; } pmw_depth_stencil_desc;
typedef struct { uint64_t x, y, z, w, h, d; } pmw_region;
/* PMW_TEXTURE_IOSURFACE: the surface (IOSurfaceGetID), the plane, its offset from the surface's base and its bytesPerRow, whether the surface has planes */
typedef struct { uint32_t surface, plane; uint64_t offset, bytes_per_row; uint32_t planar, pad; } pmw_iosurface_plane;
typedef struct { uint32_t type, format, usage, storage; uint64_t width, height, depth, mipmaps, samples, arrayLength, options; } pmw_texture_desc;
#endif
