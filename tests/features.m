/* features: what the device's "supports..." answers promise, and the encoder calls behind them: 64-bit integers, SIMD groups, textures and samplers in a
 * kernel, read-write textures, argument buffers (argument encoder, resource ids, addresses, use of the resources), indirect dispatch and draws, line
 * drawing, mipmaps and the slice/level copy.  The same lines on a Mac and on pearOS (tests/t.h says how it is run).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/features.m -o features */
#include "t.h"

static const char *pre = "struct Args { device const uint *in [[id(0)]]; device uint *out [[id(1)]]; texture2d<float> tex [[id(2)]]; sampler s [[id(3)]]; uint add [[id(4)]]; };\n"
	"struct V { float4 pos [[position]]; };\n";
static const struct fn fns[] = {
	{ "wide", "kernel void wide(device ulong *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { ulong x = 0x100000001ul * (i + 1); o[i] = x * 3ul + (x >> 33); }" },
	{ "lanes", "kernel void lanes(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]], uint n [[threads_per_simdgroup]], uint k [[thread_index_in_simdgroup]]) { uint s = simd_sum(1u); uint first = simd_broadcast_first(i); o[i] = (s == n && first == i - k && simd_shuffle(k, k) == k) ? 1u : 0u; }" },
	{ "sample", "kernel void sample(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = t.sample(s, float2((i + 0.5) / 4.0, 0.5), level(0)); }" },
	{ "invert", "kernel void invert(texture2d<float, access::read_write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) { float4 c = t.read(p); t.write(float4(1.0 - c.rgb, c.a), p); }" },
	{ "args", "kernel void args(constant Args &a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a.out[i] = a.in[i] + a.add + uint(a.tex.sample(a.s, float2(0.5, 0.5), level(0)).r * 255.0 + 0.5); }" },
	{ "count", "kernel void count(device atomic_uint *o [[buffer(0)]]) { atomic_fetch_add_explicit(o, 1, memory_order_relaxed); }" },
	{ "vs", "vertex V vs(uint vid [[vertex_id]], constant float2 *p [[buffer(0)]]) { V v; v.pos = float4(p[vid], 0, 1); return v; }" },
	{ "fs", "fragment float4 fs(V in [[stage_in]], constant float4 &c [[buffer(0)]]) { return c; }" },
};
#define N (int)(sizeof fns / sizeof *fns)
#define FN(n) t_fn(dev, fns, N, pre, n)
#define PSO(n) [dev newComputePipelineStateWithFunction:FN(n) error:&e]
#define SHARED(len) [dev newBufferWithLength:(len) options:MTLResourceStorageModeShared]

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat f, NSUInteger w, NSUInteger h, BOOL mips, MTLTextureUsage usage)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:mips];
	d.storageMode = MTLStorageModeShared; d.usage = usage;
	return [dev newTextureWithDescriptor:d];
}
static void run(id<MTLCommandQueue> q, void (^work)(id<MTLCommandBuffer>))
{
	id<MTLCommandBuffer> cb = [q commandBuffer]; work(cb); [cb commit]; [cb waitUntilCompleted];
	if (cb.status != MTLCommandBufferStatusCompleted) { printf("%s: command buffer: %s\n", t_name, cb.error.localizedDescription.UTF8String); bad++; }
}

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0); t_name = "features";
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("features: device (none)\n"); return 1; }
		if (t_air(dev, argc, argv, fns, N, pre)) return 0;
		printf("features: device %s\n", dev.name.UTF8String);
		printf("features: says: int64 %d simd %d argbuf tier %lu heaps %d indirect %d readwrite %lu\n", [dev respondsToSelector:NSSelectorFromString(@"supportsInt64")] ? [[(id)dev valueForKey:@"supportsInt64"] intValue] : -1,
			[[(id)dev valueForKey:@"supportsSIMDGroup"] intValue], (unsigned long)dev.argumentBuffersSupport + 1, [[(id)dev valueForKey:@"supportsResourceHeaps"] intValue], [[(id)dev valueForKey:@"supportsIndirectDrawAndDispatch"] intValue], (unsigned long)dev.readWriteTextureSupport);
		id<MTLCommandQueue> q = [dev newCommandQueue];
		NSError *e = nil;

		id<MTLBuffer> o = SHARED(4096);
		id<MTLComputePipelineState> wide = PSO("wide");
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:wide]; [c setBuffer:o offset:0 atIndex:0]; [c dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [c endEncoding]; });
		{ const uint64_t *r = o.contents; int w = 0; for (uint64_t i = 0; i < 64; i++) { uint64_t x = 0x100000001ull * (i + 1); if (r[i] != x * 3 + (x >> 33)) w++; } SAY(!w, "64-bit integers, %d of 64 differ", w); }

		id<MTLComputePipelineState> lanes = PSO("lanes");
		memset(o.contents, 0, 4096);
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:lanes]; [c setBuffer:o offset:0 atIndex:0]; [c dispatchThreads:MTLSizeMake(256, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [c endEncoding]; });
		{ const uint32_t *r = o.contents; int w = 0; for (int i = 0; i < 256; i++) if (r[i] != 1) w++; SAY(!w, "SIMD group sum, broadcast and shuffle, %d of 256 wrong", w); }

		id<MTLTexture> t = texture(dev, MTLPixelFormatRGBA8Unorm, 4, 1, NO, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
		uint8_t texels[16] = { 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 51, 102, 153, 255 };
		[t replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:texels bytesPerRow:16];
		MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new]; sd.supportArgumentBuffers = YES;
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
		id<MTLComputePipelineState> sample = PSO("sample");
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:sample]; [c setTexture:t atIndex:0]; [c setSamplerState:smp atIndex:0]; [c setBuffer:o offset:0 atIndex:0]; [c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)]; [c endEncoding]; });
		{ const float *r = o.contents; int w = 0; for (int i = 0; i < 16; i++) if (fabsf(r[i] - texels[i] / 255.0f) > 0.01f) w++; SAY(!w, "texture and sampler in a kernel, %d of 16 differ", w); }

		id<MTLComputePipelineState> inv = PSO("invert");
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:inv]; [c setTexture:t atIndex:0]; [c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)]; [c endEncoding]; });
		{ uint8_t r[16]; [t getBytes:r bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0]; int w = 0; for (int i = 0; i < 16; i++) { int want = i % 4 == 3 ? 255 : 255 - texels[i]; if (abs(r[i] - want) > 1) w++; } SAY(!w, "read-write texture, %d of 16 differ", w); }

		/* argument buffer: buffers, a texture, a sampler and a constant, written by an argument encoder; the kernel reaches them through the buffer */
		id<MTLFunction> argf = FN("args");
		id<MTLArgumentEncoder> ae = [argf newArgumentEncoderWithBufferIndex:0];
		id<MTLBuffer> ab = SHARED(ae.encodedLength ? ae.encodedLength : 64), in = SHARED(256), out = SHARED(256);
		uint32_t *ip = in.contents; for (int i = 0; i < 64; i++) ip[i] = 10 * i;
		uint8_t one[4] = { 7, 0, 0, 255 }; id<MTLTexture> t1 = texture(dev, MTLPixelFormatRGBA8Unorm, 1, 1, NO, MTLTextureUsageShaderRead);
		[t1 replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:one bytesPerRow:4];
		[ae setArgumentBuffer:ab offset:0]; [ae setBuffer:in offset:0 atIndex:0]; [ae setBuffer:out offset:0 atIndex:1]; [ae setTexture:t1 atIndex:2]; [ae setSamplerState:smp atIndex:3];
		*(uint32_t *)[ae constantDataAtIndex:4] = 1000;
		id<MTLComputePipelineState> args = [dev newComputePipelineStateWithFunction:argf error:&e];
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:args]; [c setBuffer:ab offset:0 atIndex:0]; [c useResource:in usage:MTLResourceUsageRead]; [c useResource:out usage:MTLResourceUsageWrite]; [c useResource:t1 usage:MTLResourceUsageRead]; [c dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [c endEncoding]; });
		{ const uint32_t *r = out.contents; int w = 0; for (int i = 0; i < 64; i++) if (r[i] != 10 * i + 1000 + 7) w++; SAY(!w, "argument buffer (encoded length %lu), %d of 64 differ, first %u", (unsigned long)ae.encodedLength, w, r[0]); }
		/* the same buffer written by hand, the way a program does it with tier 2: addresses and resource ids */
		memset(out.contents, 0, 256);
		{ uint64_t *a = ab.contents; a[0] = in.gpuAddress; a[1] = out.gpuAddress; MTLResourceID tid = t1.gpuResourceID, sid = smp.gpuResourceID; memcpy(&a[2], &tid, 8); memcpy(&a[3], &sid, 8); *(uint32_t *)&a[4] = 2000; }
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:args]; [c setBuffer:ab offset:0 atIndex:0]; [c useResource:in usage:MTLResourceUsageRead]; [c useResource:out usage:MTLResourceUsageWrite]; [c useResource:t1 usage:MTLResourceUsageRead]; [c dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [c endEncoding]; });
		{ const uint32_t *r = out.contents; int w = 0; for (int i = 0; i < 64; i++) if (r[i] != 10 * i + 2000 + 7) w++; SAY(!w, "argument buffer written with gpuAddress and gpuResourceID, %d of 64 differ, first %u", w, r[0]); }

		id<MTLBuffer> ind = SHARED(64), hits = SHARED(4);
		MTLDispatchThreadgroupsIndirectArguments da = { { 3, 2, 1 } }; memcpy(ind.contents, &da, sizeof da); memset(hits.contents, 0, 4);
		id<MTLComputePipelineState> count = PSO("count");
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder]; [c setComputePipelineState:count]; [c setBuffer:hits offset:0 atIndex:0]; [c dispatchThreadgroupsWithIndirectBuffer:ind indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(4, 1, 1)]; [c endEncoding]; });
		SAY(*(uint32_t *)hits.contents == 24, "indirect dispatch ran %u threads of 24", *(uint32_t *)hits.contents);

		/* indirect draws and a line, into 8 x 8 */
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = FN("vs"); pd.fragmentFunction = FN("fs"); pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> rp = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		id<MTLTexture> rt = texture(dev, MTLPixelFormatRGBA8Unorm, 8, 8, NO, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = rt; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		float quads[] = { -1, 1, -1, 0, 0, 1, 0, 1, -1, 0, 0, 0,		/* upper left quarter */
			0, 0, 0, -1, 1, 0, 1, 0, 0, -1, 1, -1 };		/* lower right quarter */
		float red[4] = { 1, 0, 0, 1 }, green[4] = { 0, 1, 0, 1 }, blue[4] = { 0, 0, 1, 1 };
		float line[4] = { -1, -0.875f, 0, -0.875f };		/* the middle of the bottom row, left half */
		uint16_t idx[6] = { 0, 1, 2, 3, 4, 5 }; id<MTLBuffer> ib = [dev newBufferWithBytes:idx length:sizeof idx options:MTLResourceStorageModeShared];
		MTLDrawPrimitivesIndirectArguments a1 = { 6, 1, 0, 0 }; MTLDrawIndexedPrimitivesIndirectArguments a2 = { 6, 1, 0, 6, 0 };
		memcpy(ind.contents, &a1, sizeof a1); memcpy((char *)ind.contents + 32, &a2, sizeof a2);
		const float *pq = quads, *pl = line, *pr = red, *pg = green, *pb = blue;
		run(q, ^(id<MTLCommandBuffer> cb) {
			id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass]; [r setRenderPipelineState:rp];
			[r setVertexBytes:pq length:96 atIndex:0]; [r setFragmentBytes:pr length:16 atIndex:0];
			[r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:ind indirectBufferOffset:0];
			[r setFragmentBytes:pg length:16 atIndex:0];
			[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0 indirectBuffer:ind indirectBufferOffset:32];
			[r setVertexBytes:pl length:16 atIndex:0]; [r setFragmentBytes:pb length:16 atIndex:0]; [r drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:2];
			[r endEncoding];
		});
		{ uint32_t px[64]; [rt getBytes:px bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
		  SAY(px[0] == 0xff0000ff && px[3 * 8 + 3] == 0xff0000ff && px[4 * 8 + 4] == 0xff00ff00 && px[63] == 0xff00ff00 && px[4] == 0xff000000, "indirect draws: %08x %08x %08x", px[0], px[4 * 8 + 4], px[4]);
		  SAY(px[7 * 8] == 0xffff0000 && px[7 * 8 + 3] == 0xffff0000 && px[6 * 8] == 0xff000000, "line: %08x above it %08x", px[7 * 8], px[6 * 8]); }

		/* mipmaps, then a copy of one level of one slice to another texture */
		id<MTLTexture> mt = texture(dev, MTLPixelFormatRGBA8Unorm, 4, 4, YES, MTLTextureUsageShaderRead), md = texture(dev, MTLPixelFormatRGBA8Unorm, 4, 4, YES, MTLTextureUsageShaderRead);
		uint32_t fill[16]; for (int i = 0; i < 16; i++) fill[i] = 0xff204060;
		[mt replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:fill bytesPerRow:16];
		run(q, ^(id<MTLCommandBuffer> cb) { id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b generateMipmapsForTexture:mt]; [b copyFromTexture:mt sourceSlice:0 sourceLevel:1 toTexture:md destinationSlice:0 destinationLevel:1 sliceCount:1 levelCount:2]; [b endEncoding]; });
		{ uint32_t l1[4] = { 0 }, l2 = 0; [md getBytes:l1 bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:1]; [md getBytes:&l2 bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:2];
		  SAY(l1[0] == 0xff204060 && l1[3] == 0xff204060 && l2 == 0xff204060, "mipmaps and level copy: %08x %08x", l1[0], l2); }

		printf("features: %s\n", bad ? "FAILED" : "PASS");
		return bad ? 1 : 0;
	}
}
