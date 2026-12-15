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
		SAY(tbl.allocatedSize == 256, "table: allocated size %d", (int)tbl.allocatedSize);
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
	}
	printf("functiontable: %s\n", bad ? "FAILED" : "all ok");
	return bad != 0;
}
