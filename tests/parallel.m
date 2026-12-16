/* parallel: a parallel render command encoder (one pass, sub-encoders filled on two threads, drawn in the order they were made), checked on the CPU (the same
 * on a Mac and on pearOS).  Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/parallel.m -o parallel */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"struct V { float4 pos [[position]]; float4 color; };\n"
	"vertex V quad_vertex(uint vid [[vertex_id]], constant float2 *pos [[buffer(0)]], constant float4 &color [[buffer(1)]])\n"
	"{ V v; v.pos = float4(pos[vid], 0, 1); v.color = color; return v; }\n"
	"fragment float4 quad_fragment(V in [[stage_in]]) { return in.color; }\n";

enum { S = 8 };
#define RGBA(r, g, b, a) ((uint32_t)(r) | (uint32_t)(g) << 8 | (uint32_t)(b) << 16 | (uint32_t)(a) << 24)

/* a quad from column x0 to x1 (of S), in colour c */
static void quad(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> pso, int x0, int x1, const float *c)
{
	float a = x0 * 2.0f / S - 1, b = x1 * 2.0f / S - 1, v[12] = { a, 1, a, -1, b, 1, b, 1, a, -1, b, -1 };
	[e setRenderPipelineState:pso];
	[e setVertexBytes:v length:sizeof v atIndex:0]; [e setVertexBytes:c length:16 atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	int bad = 0;
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("parallel: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"quad_vertex"]; pd.fragmentFunction = [lib newFunctionWithName:@"quad_fragment"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pso) { printf("parallel: pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> color = [dev newTextureWithDescriptor:td];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLParallelRenderCommandEncoder> par = [cb parallelRenderCommandEncoderWithDescriptor:rp];
		static const float red[4] = { 1, 0, 0, 1 }, green[4] = { 0, 1, 0, 1 }, blue[4] = { 0, 0, 1, 1 };
		/* three sub-encoders, made in this order; the third is filled first, the second on another thread.  The pass draws them first, second, third:
		 * columns 0-4 red, 3-5 green (over the red), 4-7 blue (over both) */
		id<MTLRenderCommandEncoder> s1 = [par renderCommandEncoder], s2 = [par renderCommandEncoder], s3 = [par renderCommandEncoder];
		quad(s3, pso, 4, 8, blue); [s3 endEncoding];
		dispatch_semaphore_t done = dispatch_semaphore_create(0);
		dispatch_async(dispatch_get_global_queue(0, 0), ^{ quad(s2, pso, 3, 6, green); [s2 endEncoding]; dispatch_semaphore_signal(done); });
		quad(s1, pso, 0, 5, red); [s1 endEncoding];
		dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
		[par endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		printf("parallel: command buffer status %ld\n", (long)cb.status);
		bad += cb.status != MTLCommandBufferStatusCompleted;
		uint32_t px[S * S]; [color getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
		uint32_t R = RGBA(255, 0, 0, 255), G = RGBA(0, 255, 0, 255), B = RGBA(0, 0, 255, 255);
		int wrong = 0;
		for (int y = 0; y < S; y++) for (int x = 0; x < S; x++) {
			uint32_t want = x >= 4 ? B : x >= 3 ? G : R;
			if (px[y * S + x] != want) { if (!wrong++) printf("parallel: first wrong texel %d,%d: %08x, not %08x\n", x, y, px[y * S + x], want); }
		}
		printf("parallel: three sub-encoders drawn in the order made: %s\n", wrong ? "WRONG" : "ok"); bad += wrong != 0;

		/* a second pass: one sub-encoder, the store action changed to dontcare after the fact is not drawn, just accepted */
		cb = [q commandBuffer]; par = [cb parallelRenderCommandEncoderWithDescriptor:rp];
		[par setColorStoreAction:MTLStoreActionStore atIndex:0];
		id<MTLRenderCommandEncoder> only = [par renderCommandEncoder]; quad(only, pso, 0, 8, green); [only endEncoding]; [par endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		[color getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
		wrong = 0; for (int i = 0; i < S * S; i++) wrong += px[i] != G;
		printf("parallel: a second pass with one sub-encoder: %s\n", wrong ? "WRONG" : "ok"); bad += wrong != 0;
	}
	return bad != 0;
}
