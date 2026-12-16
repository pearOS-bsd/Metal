/* functiontable: visible function tables and function handles of a compute pipeline, as a program sees them (same lines on a Mac and on pearOS).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/functiontable.m -o functiontable */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"[[visible]] int f_add(int x) { return x + 1; }\n"
	"[[visible]] int f_dbl(int x) { return x * 2; }\n"
	"[[visible]] int f_sub(int x) { return x - 3; }\n"
	"kernel void k(device int *out [[buffer(0)]], visible_function_table<int(int)> tbl [[buffer(1)]], uint tid [[thread_position_in_grid]])\n"
	"{ out[tid] = tbl[tid % 3](int(tid) + 10); }\n"
	"kernel void other(device int *out [[buffer(0)]], uint tid [[thread_position_in_grid]]) { out[tid] = 1; }\n";

/* a fragment function calls the entry of its pixel's column through a table bound to the fragment stage */
static NSString *const rsrc = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"[[visible]] float g_inc(float x) { return x + 1.0; }\n"
	"[[visible]] float g_dbl(float x) { return x * 2.0; }\n"
	"struct VOut { float4 pos [[position]]; };\n"
	"vertex VOut vs(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2); VOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o; }\n"
	"fragment float4 fs(VOut in [[stage_in]], visible_function_table<float(float)> tbl [[buffer(0)]]) { return float4(tbl[uint(in.pos.x) % 2](in.pos.x), 0.0, 0.0, 1.0); }\n";

static int bad;
#define SAY(ok, ...) do { int ok_ = (ok); printf("functiontable: "); printf(__VA_ARGS__); printf(": %s\n", ok_ ? "ok" : "WRONG"); bad += !ok_; } while (0)

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("functiontable: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		/* Apple's paravirtual device (the CI runners) has no function pointers: its pipeline states assert "Driver needs to override this" */
		if (![dev supportsFunctionPointers]) { printf("functiontable: this device does not support function pointers\n"); return 0; }
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
		if (!lib) { printf("functiontable: library: %s\n", e.localizedDescription.UTF8String); return 1; }
		id<MTLFunction> k = [lib newFunctionWithName:@"k"], fa = [lib newFunctionWithName:@"f_add"], fd = [lib newFunctionWithName:@"f_dbl"], fs = [lib newFunctionWithName:@"f_sub"];
		id<MTLFunction> other = [lib newFunctionWithName:@"other"];
		MTLLinkedFunctions *lf = [MTLLinkedFunctions new]; lf.functions = @[ fa, fd, fs ];
		MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new]; cd.computeFunction = k; cd.linkedFunctions = lf;
		id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithDescriptor:cd options:MTLPipelineOptionNone reflection:nil error:&e];
		if (!pso) { printf("functiontable: pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		id<MTLFunctionHandle> ha = [pso functionHandleWithFunction:fa], hd = [pso functionHandleWithFunction:fd], hs = [pso functionHandleWithFunction:fs];
		SAY(ha && hd && hs, "handles of the three linked functions");
		SAY([ha.name isEqualToString:@"f_add"] && ha.functionType == MTLFunctionTypeVisible, "a handle: name %s, type %d", ha.name.UTF8String, (int)ha.functionType);
		SAY([pso functionHandleWithFunction:k] == nil, "no handle of the kernel itself");
		SAY([pso functionHandleWithFunction:other] == nil, "no handle of a function the kernel does not link");

		MTLVisibleFunctionTableDescriptor *td = [MTLVisibleFunctionTableDescriptor new]; td.functionCount = 3;
		id<MTLVisibleFunctionTable> tbl = [pso newVisibleFunctionTableWithDescriptor:td];
		SAY(tbl != nil, "a table of 3 entries");
		SAY(tbl.storageMode == MTLStorageModeShared && tbl.resourceOptions == 512, "table: storage %d, options %d", (int)tbl.storageMode, (int)tbl.resourceOptions);
		SAY(tbl.allocatedSize == 256 + 8 * 3, "table: allocated size %d", (int)tbl.allocatedSize);
		[tbl setFunction:ha atIndex:0]; [tbl setFunction:hd atIndex:1]; [tbl setFunction:hs atIndex:2];

		id<MTLBuffer> out = [dev newBufferWithLength:6 * 4 options:MTLResourceStorageModeShared];
		memset(out.contents, 0, 24);
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
		[ce setComputePipelineState:pso]; [ce setBuffer:out offset:0 atIndex:0]; [ce setVisibleFunctionTable:tbl atBufferIndex:1];
		[ce dispatchThreads:MTLSizeMake(6, 1, 1) threadsPerThreadgroup:MTLSizeMake(6, 1, 1)];
		[ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
		const int *r = out.contents; int want[6] = { 11, 22, 9, 14, 28, 12 };
		SAY(cb.status == MTLCommandBufferStatusCompleted, "completed, status %d", (int)cb.status);
		printf("functiontable: results %d %d %d %d %d %d\n", r[0], r[1], r[2], r[3], r[4], r[5]);
		SAY(!memcmp(r, want, 24), "every thread called the entry of its index");

		/* an entry set again before the next dispatch is the one it calls */
		[tbl setFunction:hs atIndex:0]; [tbl setFunction:ha atIndex:2];
		cb = [q commandBuffer]; ce = [cb computeCommandEncoder];
		[ce setComputePipelineState:pso]; [ce setBuffer:out offset:0 atIndex:0]; [ce setVisibleFunctionTable:tbl atBufferIndex:1];
		[ce dispatchThreads:MTLSizeMake(6, 1, 1) threadsPerThreadgroup:MTLSizeMake(6, 1, 1)];
		[ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
		int want2[6] = { 7, 22, 13, 10, 28, 16 };
		printf("functiontable: results %d %d %d %d %d %d\n", r[0], r[1], r[2], r[3], r[4], r[5]);
		SAY(!memcmp(r, want2, 24), "entries set again");

		/* the same through a render pipeline's fragment stage */
		id<MTLLibrary> rlib = [dev newLibraryWithSource:rsrc options:nil error:&e];
		if (!rlib) { printf("functiontable: render library: %s\n", e.localizedDescription.UTF8String); return 1; }
		id<MTLFunction> ga = [rlib newFunctionWithName:@"g_inc"], gd = [rlib newFunctionWithName:@"g_dbl"];
		MTLLinkedFunctions *rlf = [MTLLinkedFunctions new]; rlf.functions = @[ ga, gd ];
		MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
		rd.vertexFunction = [rlib newFunctionWithName:@"vs"]; rd.fragmentFunction = [rlib newFunctionWithName:@"fs"]; rd.fragmentLinkedFunctions = rlf;
		rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
		id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithDescriptor:rd error:&e];
		if (!rpso) { printf("functiontable: render pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		id<MTLFunctionHandle> rga = [rpso functionHandleWithFunction:ga stage:MTLRenderStageFragment], rgd = [rpso functionHandleWithFunction:gd stage:MTLRenderStageFragment];
		SAY(rga && rgd, "fragment handles of the two linked functions");
		SAY([rpso functionHandleWithFunction:ga stage:MTLRenderStageVertex] == nil, "no handle for the vertex stage's linked functions (it links none)");
		id<MTLVisibleFunctionTable> rt = [rpso newVisibleFunctionTableWithDescriptor:td stage:MTLRenderStageFragment];
		MTLVisibleFunctionTableDescriptor *td2 = [MTLVisibleFunctionTableDescriptor new]; td2.functionCount = 2;
		rt = [rpso newVisibleFunctionTableWithDescriptor:td2 stage:MTLRenderStageFragment];
		SAY(rt != nil, "a fragment table of 2 entries");
		[rt setFunction:rga atIndex:0]; [rt setFunction:rgd atIndex:1];
		MTLTextureDescriptor *tx = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:4 height:1 mipmapped:NO];
		tx.usage = MTLTextureUsageRenderTarget; tx.storageMode = MTLStorageModeShared;
		id<MTLTexture> color = [dev newTextureWithDescriptor:tx];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		cb = [q commandBuffer];
		id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
		[re setRenderPipelineState:rpso]; [re setFragmentVisibleFunctionTable:rt atBufferIndex:0];
		[re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[re endEncoding]; [cb commit]; [cb waitUntilCompleted];
		float px[16] = { 0 }; [color getBytes:px bytesPerRow:64 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
		float rwant[4] = { 1.5f, 3.0f, 3.5f, 7.0f };
		printf("functiontable: pixels %g %g %g %g\n", px[0], px[4], px[8], px[12]);
		SAY(cb.status == MTLCommandBufferStatusCompleted && px[0] == rwant[0] && px[4] == rwant[1] && px[8] == rwant[2] && px[12] == rwant[3], "every fragment called the entry of its column");
	}
	printf("functiontable: %s\n", bad ? "FAILED" : "all ok");
	return bad != 0;
}
