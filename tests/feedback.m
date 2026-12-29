// A draw writes the second color attachment, memoryBarrierWithScope:, a draw of the same pass samples that attachment's texture and writes the first.  What RenderBox does to
// accumulate coverage (the icons of the system): without the barrier at the helper the second draw read the texels from before the pass, and every icon came out empty.  The pass
// has a stencil attachment, as RenderBox's has.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>

static const char *src =
	"#include <metal_stdlib>\n"
	"using namespace metal;\n"
	"struct V { float4 p [[position]]; };\n"
	"vertex V vs(uint i [[vertex_id]]) { float2 c[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) }; V v; v.p = float4(c[i], 0, 1); return v; }\n"
	"struct O { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; };\n"
	"fragment O fill(V v [[stage_in]]) { O o; o.c0 = float4(0); o.c1 = float4(0.25, 0.5, 0.75, 1); return o; }\n"
	"fragment O copy(V v [[stage_in]], texture2d<float> t [[texture(0)]]) { O o; o.c0 = t.read(uint2(v.p.xy)); o.c1 = float4(0); return o; }\n";

int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	@autoreleasepool {
		id<MTLDevice> d = MTLCreateSystemDefaultDevice();
		if (!d) { printf("feedback: device (none)\n"); return 1; }
		/* an Apple GPU has no barrier over the render targets (a Mac2 GPU has): it reads the texels from before the pass, and there is nothing to check (GitHub's runners) */
		if ([d supportsFamily:MTLGPUFamilyApple1]) { printf("feedback: device (none) with a render target barrier: %s, not checked\n", d.name.UTF8String); return 0; }
		NSError *e = nil;
		id<MTLLibrary> l = [d newLibraryWithSource:@(src) options:nil error:&e];
		if (!l) { printf("feedback: library: %s\n", e.description.UTF8String); return 1; }
		id<MTLTexture> tex[3];
		for (int i = 0; i < 3; i++) {
			MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i < 2 ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatStencil8 width:64 height:64 mipmapped:NO];
			td.usage = MTLTextureUsageRenderTarget | (i < 2 ? MTLTextureUsageShaderRead : 0); td.storageMode = MTLStorageModePrivate;
			tex[i] = [d newTextureWithDescriptor:td];
		}
		id<MTLRenderPipelineState> pso[2];
		for (int i = 0; i < 2; i++) {
			MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
			pd.vertexFunction = [l newFunctionWithName:@"vs"]; pd.fragmentFunction = [l newFunctionWithName:i ? @"copy" : @"fill"];
			pd.colorAttachments[0].pixelFormat = pd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm; pd.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
			pd.colorAttachments[i ? 1 : 0].writeMask = MTLColorWriteMaskNone;
			pso[i] = [d newRenderPipelineStateWithDescriptor:pd error:&e];
			if (!pso[i]) { printf("feedback: pipeline: %s\n", e.description.UTF8String); return 1; }
		}
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		for (int i = 0; i < 2; i++) { rp.colorAttachments[i].texture = tex[i]; rp.colorAttachments[i].loadAction = MTLLoadActionClear; rp.colorAttachments[i].storeAction = MTLStoreActionStore; }
		rp.stencilAttachment.texture = tex[2]; rp.stencilAttachment.loadAction = MTLLoadActionClear; rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
		id<MTLBuffer> out = [d newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
		id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		[r setRenderPipelineState:pso[0]];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r memoryBarrierWithScope:MTLBarrierScopeRenderTargets afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
		[r setRenderPipelineState:pso[1]];
		[r setFragmentTexture:tex[1] atIndex:0];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
		id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
		[b copyFromTexture:tex[0] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:64 * 256];
		[b endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		const uint8_t *p = (const uint8_t *)out.contents + 32 * 256 + 32 * 4;
		int ok = cb.status == MTLCommandBufferStatusCompleted && p[0] >= 63 && p[0] <= 65 && p[1] >= 127 && p[1] <= 129 && p[2] >= 190 && p[2] <= 192 && p[3] == 255;
		printf("feedback: read after the barrier %u %u %u %u: %s\n", p[0], p[1], p[2], p[3], ok ? "ok" : "WRONG");
		printf("feedback: %s\n", ok ? "PASS" : "FAILED");
		return !ok;
	}
}
