/* raster: what docs/API-SURFACE.md rows 3 and 4 called "no test yet": depth clip mode, depth bias, triangle fill mode, mipmap generation and the copy of one
 * level of a texture, each checked on the CPU (the same lines on a Mac and on pearOS).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/raster.m -o raster */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"struct V { float4 pos [[position]]; float4 color; };\n"
	"vertex V zquad_vertex(uint vid [[vertex_id]], constant float2 *pos [[buffer(0)]], constant float4 &color [[buffer(1)]], constant float &z [[buffer(2)]])\n"
	"{ V v; v.pos = float4(pos[vid], z, 1); v.color = color; return v; }\n"
	"fragment float4 zquad_fragment(V in [[stage_in]]) { return in.color; }\n";
enum { S = 8 };
static int bad;
#define RGBA(r, g, b, a) ((uint32_t)(r) | (uint32_t)(g) << 8 | (uint32_t)(b) << 16 | (uint32_t)(a) << 24)
static void readback(id<MTLTexture> t, uint32_t *px, int level, int w) { [t getBytes:px bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, w) mipmapLevel:level]; }
static int count(const uint32_t *px, int n, uint32_t v) { int c = 0; for (int i = 0; i < n; i++) c += px[i] == v; return c; }
static void report(const char *what, int ok) { printf("raster: %s: %s\n", what, ok ? "ok" : "WRONG"); bad += !ok; }

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("raster: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"zquad_vertex"]; pd.fragmentFunction = [lib newFunctionWithName:@"zquad_fragment"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pso) { printf("raster: pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:S height:S mipmapped:NO];
		zd.usage = MTLTextureUsageRenderTarget; zd.storageMode = MTLStorageModePrivate;
		id<MTLTexture> color = [dev newTextureWithDescriptor:td], depth = [dev newTextureWithDescriptor:zd];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		rp.depthAttachment.texture = depth; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 1; rp.depthAttachment.storeAction = MTLStoreActionDontCare;
		MTLDepthStencilDescriptor *always = [MTLDepthStencilDescriptor new]; always.depthWriteEnabled = YES;
		MTLDepthStencilDescriptor *less = [MTLDepthStencilDescriptor new]; less.depthCompareFunction = MTLCompareFunctionLess; less.depthWriteEnabled = YES;
		id<MTLDepthStencilState> sAlways = [dev newDepthStencilStateWithDescriptor:always], sLess = [dev newDepthStencilStateWithDescriptor:less];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		float all[12] = { -1, 1, -1, -1, 1, 1, 1, 1, -1, -1, 1, -1 };
		float red[4] = { 1, 0, 0, 1 }, green[4] = { 0, 1, 0, 1 };
		uint32_t px[S * S];
		uint32_t R = RGBA(255, 0, 0, 255), G = RGBA(0, 255, 0, 255), K = RGBA(0, 0, 0, 255);

		/* depth clip: a quad beyond the far plane is dropped (clip) or drawn at depth 1 (clamp) */
		for (int clamp = 0; clamp < 2; clamp++) {
			id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
			float z = 1.5f;
			[en setRenderPipelineState:pso]; [en setDepthStencilState:sAlways]; [en setDepthClipMode:clamp ? MTLDepthClipModeClamp : MTLDepthClipModeClip];
			[en setVertexBytes:all length:sizeof all atIndex:0]; [en setVertexBytes:green length:16 atIndex:1]; [en setVertexBytes:&z length:4 atIndex:2];
			[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
			readback(color, px, 0, S);
			report(clamp ? "depth clip mode clamp: a quad beyond the far plane is drawn" : "depth clip mode clip: a quad beyond the far plane is not", count(px, S * S, clamp ? G : K) == S * S);
		}
		/* depth bias: the second quad has the depth of the first; "less" fails it without a bias and passes it with a negative one */
		for (int bias = 0; bias < 2; bias++) {
			id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
			float z = 0.5f;
			[en setRenderPipelineState:pso]; [en setDepthStencilState:sAlways];
			[en setVertexBytes:all length:sizeof all atIndex:0]; [en setVertexBytes:green length:16 atIndex:1]; [en setVertexBytes:&z length:4 atIndex:2];
			[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			[en setDepthStencilState:sLess]; [en setDepthBias:bias ? -1000000 : 0 slopeScale:0 clamp:0];
			[en setVertexBytes:red length:16 atIndex:1];
			[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
			readback(color, px, 0, S);
			report(bias ? "depth bias: a negative bias lets an equal depth pass" : "depth bias: without one an equal depth fails", count(px, S * S, bias ? R : G) == S * S);
		}
		/* fill mode lines: a big triangle has its edge drawn and its middle empty */
		{
			id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
			float z = 0.5f, tri[6] = { -0.9f, -0.9f, 0.9f, -0.9f, 0, 0.9f };
			[en setRenderPipelineState:pso]; [en setDepthStencilState:sAlways]; [en setTriangleFillMode:MTLTriangleFillModeLines];
			[en setVertexBytes:tri length:sizeof tri atIndex:0]; [en setVertexBytes:green length:16 atIndex:1]; [en setVertexBytes:&z length:4 atIndex:2];
			[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
			readback(color, px, 0, S);
			int lit = S * S - count(px, S * S, K);
			report("fill mode lines: some edge texels are lit, not all", lit > 6 && lit < 30);
			report("fill mode lines: the middle is empty", px[3 * S + 4] == K || px[4 * S + 4] == K);
		}
		/* mipmaps: the base level is white on the left half, black on the right; each level is the average of the one above */
		{
			MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:YES];
			md.usage = MTLTextureUsageShaderRead; md.storageMode = MTLStorageModeShared;
			id<MTLTexture> m = [dev newTextureWithDescriptor:md], l1 = nil;
			uint32_t base[S * S]; for (int y = 0; y < S; y++) for (int x = 0; x < S; x++) base[y * S + x] = x < S / 2 ? RGBA(255, 255, 255, 255) : K;
			[m replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:base bytesPerRow:S * 4];
			MTLTextureDescriptor *d1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S / 2 height:S / 2 mipmapped:NO];
			d1.storageMode = MTLStorageModeShared; l1 = [dev newTextureWithDescriptor:d1];
			id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
			[bl generateMipmapsForTexture:m];
			[bl copyFromTexture:m sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(S / 2, S / 2, 1)
				toTexture:l1 destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
			[bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
			uint32_t a[16], b[16], c[1];
			readback(m, a, 1, 4); readback(l1, b, 0, 4); readback(m, c, 3, 1);
			report("mipmaps: level 1 is white on the left half, black on the right", count(a, 16, RGBA(255, 255, 255, 255)) == 8 && count(a, 16, K) == 8);
			report("copy of level 1 into a texture: the same texels", !memcmp(a, b, sizeof a));
			uint32_t r = c[0] & 255; report("mipmaps: the last level is the average (127 or 128)", r >= 127 && r <= 128);
		}
	}
	return bad != 0;
}
