/* visibility: occlusion results (setVisibilityResultMode:offset:) of a render pass, as a program reads them (same lines on a Mac and on pearOS).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/visibility.m -o visibility */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"struct V { float4 pos [[position]]; float4 color; };\n"
	"vertex V quad_vertex(uint vid [[vertex_id]], constant float2 *pos [[buffer(0)]], constant float4 &color [[buffer(1)]], constant float &z [[buffer(2)]])\n"
	"{ V v; v.pos = float4(pos[vid], z, 1); v.color = color; return v; }\n"
	"fragment float4 quad_fragment(V in [[stage_in]]) { return in.color; }\n";

enum { S = 8 };

/* a quad from column x0 to x1 (of S) at depth z */
static void quad(id<MTLRenderCommandEncoder> e, int x0, int x1, float z)
{
	static const float c[4] = { 1, 1, 1, 1 };
	float a = x0 * 2.0f / S - 1, b = x1 * 2.0f / S - 1, v[12] = { a, 1, a, -1, b, 1, b, 1, a, -1, b, -1 };
	[e setVertexBytes:v length:sizeof v atIndex:0]; [e setVertexBytes:c length:16 atIndex:1]; [e setVertexBytes:&z length:4 atIndex:2];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("visibility: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"quad_vertex"]; pd.fragmentFunction = [lib newFunctionWithName:@"quad_fragment"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pso) { printf("visibility: pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new]; dd.depthCompareFunction = MTLCompareFunctionLess; dd.depthWriteEnabled = YES;
		id<MTLDepthStencilState> ds = [dev newDepthStencilStateWithDescriptor:dd];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> color = [dev newTextureWithDescriptor:td];
		td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:S height:S mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
		id<MTLTexture> depth = [dev newTextureWithDescriptor:td];
		id<MTLBuffer> vis = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
		uint64_t *r = vis.contents; memset(r, 0xAA, 64);
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		rp.depthAttachment.texture = depth; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.storeAction = MTLStoreActionDontCare; rp.depthAttachment.clearDepth = 1;
		rp.visibilityResultBuffer = vis;
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
		[re setRenderPipelineState:pso]; [re setDepthStencilState:ds];
		/* a wall: columns 0-3 at depth 0.5 (32 samples), not counted */
		quad(re, 0, 4, 0.5f);
		/* offset 0, counting: columns 2-5 behind the wall at 0.7 (columns 2-3 fail, 4-5 pass: 16 samples) */
		[re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0]; quad(re, 2, 6, 0.7f);
		/* offset 8, boolean: a draw in front of everything */
		[re setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:8]; quad(re, 6, 8, 0.1f);
		/* offset 16, counting: a draw entirely behind the wall, then two draws summed in one offset */
		[re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:16]; quad(re, 0, 4, 0.9f);
		/* offset 24, counting: two draws, 8 + 16 samples */
		[re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:24]; quad(re, 6, 7, 0.05f); quad(re, 4, 6, 0.05f);
		/* offset 32 is set to disabled: it keeps what was in it; draws after a disabled mode write nothing */
		[re setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:32]; quad(re, 7, 8, 0.01f);
		[re endEncoding]; [cb commit]; [cb waitUntilCompleted];
		printf("visibility: command buffer status %ld\n", (long)cb.status);
		printf("visibility: counting, 2 columns hidden and 2 visible: %llu\n", (unsigned long long)r[0]);
		printf("visibility: boolean, a visible draw: %s\n", r[1] ? "nonzero" : "zero");
		printf("visibility: counting, a hidden draw: %llu\n", (unsigned long long)r[2]);
		printf("visibility: counting, two draws: %llu\n", (unsigned long long)r[3]);
		printf("visibility: disabled offset untouched: %s\n", r[4] == 0xAAAAAAAAAAAAAAAAull ? "yes" : "no");
		printf("visibility: an offset never set untouched: %s\n", r[5] == 0xAAAAAAAAAAAAAAAAull ? "yes" : "no");
	}
	return 0;
}
