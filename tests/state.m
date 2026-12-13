/* state: depth/stencil state, stencil reference, blend colour, texture copies and compute buffer offsets, each checked on the CPU
 * (the same on a Mac and on pearOS).
 *   state                                  (on a Mac: compiles the shaders from source)
 *   state RENDER.metallib COMPUTE.metallib (on pearOS: executable metallibs with quad_vertex + quad_fragment of tests/render.m
 *                                           and scale_and_offset of tests/compute.m)
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/state.m -o state */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"struct V { float4 pos [[position]]; float4 color; };\n"
	"vertex V quad_vertex(uint vid [[vertex_id]], constant float2 *pos [[buffer(0)]], constant float4 &color [[buffer(1)]])\n"
	"{ V v; v.pos = float4(pos[vid], 0, 1); v.color = color; return v; }\n"
	"fragment float4 quad_fragment(V in [[stage_in]]) { return in.color; }\n"
	"kernel void scale_and_offset(device const float *in [[buffer(0)]], device float *out [[buffer(1)]], constant float &scale [[buffer(2)]], uint i [[thread_position_in_grid]])\n"
	"{ out[i] = in[i] * scale + float(i); }\n";

enum { S = 8 };
static int bad;

/* every texel of an 8x8 RGBA8 texture against expect(x, y) */
static void check(const char *what, id<MTLTexture> t, uint32_t (^expect)(int x, int y))
{
	uint32_t px[S * S]; [t getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
	int wrong = 0, wx = 0, wy = 0;
	for (int y = 0; y < S; y++) for (int x = 0; x < S; x++) if (px[y * S + x] != expect(x, y)) { if (!wrong++) { wx = x; wy = y; } }
	if (wrong) printf("state: %s: WRONG: %d texels, first at %d,%d: %08x, not %08x\n", what, wrong, wx, wy, px[wy * S + wx], expect(wx, wy));
	else printf("state: %s: ok\n", what);
	bad += wrong != 0;
}
#define RGBA(r, g, b, a) ((uint32_t)(r) | (uint32_t)(g) << 8 | (uint32_t)(b) << 16 | (uint32_t)(a) << 24)

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("state: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		@autoreleasepool {	/* the two queries Apple's base class cannot answer without an accelerator */
			NSUInteger most = dev.maxBufferLength, before = dev.currentAllocatedSize;
			id<MTLBuffer> one = [dev newBufferWithLength:1 << 20 options:MTLResourceStorageModeShared];
			NSUInteger with = dev.currentAllocatedSize;
			printf("state: limits: maxBufferLength %lu, allocated %lu then %lu: %s\n", (unsigned long)most, (unsigned long)before, (unsigned long)with, most >= 256u << 20 && (with == 0 || with >= before + (1 << 20)) && one ? "ok" : "WRONG");
			bad += !(most >= 256u << 20 && (with == 0 || with >= before + (1 << 20)) && one);
		}
		id<MTLLibrary> rl = argc > 2 ? [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&e] : [dev newLibraryWithSource:src options:nil error:&e];
		id<MTLLibrary> cl = argc > 2 ? [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&e] : rl;
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [rl newFunctionWithName:@"quad_vertex"]; pd.fragmentFunction = [rl newFunctionWithName:@"quad_fragment"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		pd.depthAttachmentPixelFormat = pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		pd.colorAttachments[0].blendingEnabled = YES;	/* source * blend colour, nothing of the destination */
		pd.colorAttachments[0].sourceRGBBlendFactor = pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorBlendColor;
		pd.colorAttachments[0].destinationRGBBlendFactor = pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorZero;
		id<MTLRenderPipelineState> blend = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		id<MTLComputePipelineState> cp = [dev newComputePipelineStateWithFunction:[cl newFunctionWithName:@"scale_and_offset"] error:&e];
		if (!pso || !blend || !cp) { printf("state: pipelines: %s\n", e.localizedDescription.UTF8String); return 1; }

		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> color = [dev newTextureWithDescriptor:td], copy = [dev newTextureWithDescriptor:td], part = [dev newTextureWithDescriptor:td];
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:S height:S mipmapped:NO];
		zd.usage = MTLTextureUsageRenderTarget; zd.storageMode = MTLStorageModePrivate;
		id<MTLTexture> ds = [dev newTextureWithDescriptor:zd];
		uint32_t zero[S * S] = { 0 }; [part replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:zero bytesPerRow:S * 4];

		MTLDepthStencilDescriptor *write = [MTLDepthStencilDescriptor new];
		write.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace; write.backFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
		MTLDepthStencilDescriptor *equal = [MTLDepthStencilDescriptor new];
		equal.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual; equal.backFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
		id<MTLDepthStencilState> wst = [dev newDepthStencilStateWithDescriptor:write], est = [dev newDepthStencilStateWithDescriptor:equal];

		float left[12] = { -1, 1, -1, -1, 0, 1, 0, 1, -1, -1, 0, -1 };
		float all[12] = { -1, 1, -1, -1, 1, 1, 1, 1, -1, -1, 1, -1 };
		float low[12] = { -1, 0, -1, -1, 1, 0, 1, 0, -1, -1, 1, -1 };
		float red[4] = { 1, 0, 0, 1 }, green[4] = { 0, 1, 0, 1 }, white[4] = { 1, 1, 1, 1 };
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		rp.depthAttachment.texture = ds; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 1;
		rp.stencilAttachment.texture = ds; rp.stencilAttachment.loadAction = MTLLoadActionClear; rp.stencilAttachment.clearStencil = 0;

		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
		[enc setRenderPipelineState:pso];
		/* the left half writes 1 into the stencil, in red */
		[enc setDepthStencilState:wst]; [enc setStencilReferenceValue:1];
		[enc setVertexBytes:left length:sizeof left atIndex:0]; [enc setVertexBytes:red length:sizeof red atIndex:1];
		[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		/* everything, green, only where the stencil is 1 */
		[enc setDepthStencilState:est];
		[enc setVertexBytes:all length:sizeof all atIndex:0]; [enc setVertexBytes:green length:sizeof green atIndex:1];
		[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		/* the lower half, white times the blend colour, without the stencil test */
		[enc setDepthStencilState:[dev newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]]]; [enc setRenderPipelineState:blend]; [enc setBlendColorRed:0 green:0 blue:1 alpha:1];
		[enc setVertexBytes:low length:sizeof low atIndex:0]; [enc setVertexBytes:white length:sizeof white atIndex:1];
		[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		[enc endEncoding];

		/* the whole picture into `copy`; its upper left quarter into the lower right quarter of `part` */
		id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
		[bl copyFromTexture:color toTexture:copy];
		[bl copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(S / 2, S / 2, 1)
			toTexture:part destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(S / 2, S / 2, 0)];
		[bl endEncoding];

		/* the same buffers bound once, then only their offsets moved */
		id<MTLBuffer> in = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
		float *ip = in.contents, *op = out.contents, two = 2;
		for (int i = 0; i < 1024; i++) { ip[i] = (float)i; op[i] = -1; }
		id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
		[ce setComputePipelineState:cp]; [ce setBuffer:in offset:0 atIndex:0]; [ce setBuffer:out offset:0 atIndex:1]; [ce setBytes:&two length:4 atIndex:2];
		[ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[ce setBufferOffset:256 atIndex:0]; [ce setBufferOffset:512 atIndex:1];
		[ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[ce endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		printf("state: command buffer status %lu%s%s\n", (unsigned long)cb.status, cb.error ? ": " : "", cb.error ? cb.error.localizedDescription.UTF8String : "");

		uint32_t (^picture)(int, int) = ^uint32_t(int x, int y) { return y >= S / 2 ? RGBA(0, 0, 255, 255) : x < S / 2 ? RGBA(0, 255, 0, 255) : RGBA(0, 0, 0, 255); };
		check("stencil and blend colour", color, picture);
		check("copy of the whole texture", copy, picture);
		check("copy of a region", part, ^uint32_t(int x, int y) { return x >= S / 2 && y >= S / 2 ? picture(x - S / 2, y - S / 2) : 0; });
		int wrong = 0;
		for (int i = 0; i < 64; i++) if (op[i] != 3.0f * i || op[128 + i] != 2.0f * (64 + i) + i) wrong++;
		printf("state: compute buffer offsets: %s\n", wrong ? "WRONG" : "ok");
		bad += wrong != 0;
		printf("state: %s\n", bad ? "FAILED" : "PASS");
		return bad ? 1 : 0;
	}
}
