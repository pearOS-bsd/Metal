/* nocopy: newBufferWithBytesNoCopy: and commitAndWaitUntilSubmitted, checked on the CPU (the same on a Mac and on pearOS).
 *   nocopy                     (on a Mac: compiles the kernel from source)
 *   nocopy LIB.metallib        (on pearOS: an executable metallib with the same kernel, scale_and_offset of tests/compute.m)
 * Both run scale_and_offset from the caller's own pages into the caller's own pages.
 * Checks: what the CPU writes AFTER the buffer is made reaches the GPU; what the GPU writes is at the caller's pointer; the deallocator runs when the
 * buffer dies, and the memory is then still there and writable.  An unaligned pointer is only reported (what the machine answers).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/nocopy.m -o nocopy */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdlib.h>
#include <unistd.h>

@protocol PearTestSPI
- (void)commitAndWaitUntilSubmitted;	/* MTLCommandBufferSPI: what RenderBox and QuartzCore send */
@end

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"kernel void scale_and_offset(device const float *in [[buffer(0)]], device float *out [[buffer(1)]], constant float &scale [[buffer(2)]], uint i [[thread_position_in_grid]])\n"
	"{ out[i] = in[i] * scale + float(i); }\n";

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	int bad = 0;
	enum { N = 1000 };
	size_t pg = (size_t)getpagesize(), len = (N * 4 + pg - 1) / pg * pg;
	float *in = NULL, *out = NULL;
	if (posix_memalign((void **)&in, pg, len) || posix_memalign((void **)&out, pg, len)) return 1;
	memset(in, 0, len); memset(out, 0, len);
	dispatch_semaphore_t freed = dispatch_semaphore_create(0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("nocopy: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		id<MTLLibrary> lib = argc > 1 ? [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&e] : [dev newLibraryWithSource:src options:nil error:&e];
		id<MTLFunction> f = [lib newFunctionWithName:@"scale_and_offset"];
		id<MTLComputePipelineState> pso = f ? [dev newComputePipelineStateWithFunction:f error:&e] : nil;
		if (!pso) { printf("nocopy: pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		id<MTLBuffer> bi = [dev newBufferWithBytesNoCopy:in length:len options:MTLResourceStorageModeShared deallocator:^(void *p, NSUInteger n) { (void)p; (void)n; dispatch_semaphore_signal(freed); }];
		id<MTLBuffer> bo = [dev newBufferWithBytesNoCopy:out length:len options:MTLResourceStorageModeShared deallocator:^(void *p, NSUInteger n) { (void)p; (void)n; dispatch_semaphore_signal(freed); }];
		if (!bi || !bo || bi.contents != in || bo.contents != out) { printf("nocopy: WRONG: buffers %p %p, contents %p %p, memory %p %p\n", bi, bo, bi.contents, bo.contents, in, out); return 1; }
		for (int i = 0; i < N; i++) in[i] = (float)i;	/* after the buffer exists */
		float scale = 2;
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
		[enc setComputePipelineState:pso]; [enc setBuffer:bi offset:0 atIndex:0]; [enc setBuffer:bo offset:0 atIndex:1]; [enc setBytes:&scale length:4 atIndex:2];
		[enc dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[enc endEncoding];
		[(id<PearTestSPI>)cb commitAndWaitUntilSubmitted];
		printf("nocopy: after commitAndWaitUntilSubmitted: status %lu\n", (unsigned long)cb.status);
		if (cb.status < MTLCommandBufferStatusCommitted) bad++;
		[cb waitUntilCompleted];
		int wrong = 0; for (int i = 0; i < N; i++) if (out[i] != 3.0f * i) wrong++;
		printf("nocopy: status %lu, out[0..3] = %g %g %g %g, out[999] = %g: %s\n", (unsigned long)cb.status, out[0], out[1], out[2], out[3], out[N - 1], wrong ? "WRONG" : "ok");
		bad += wrong != 0;
		id<MTLBuffer> again = [dev newBufferWithBytesNoCopy:in length:len options:MTLResourceStorageModeShared deallocator:nil];
		printf("nocopy: the same pages a second time: %s\n", again ? "a buffer" : "nil");
		id<MTLBuffer> u = [dev newBufferWithBytesNoCopy:in + 1 length:len options:MTLResourceStorageModeShared deallocator:nil];
		printf("nocopy: unaligned pointer: %s\n", u ? "a buffer" : "nil");
	}
	for (int k = 0; k < 2; k++) if (dispatch_semaphore_wait(freed, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) { printf("nocopy: WRONG: deallocator %d did not run\n", k); bad++; break; }
	int kept = out[N - 1] == 3.0f * (N - 1) && in[N - 1] == (float)(N - 1);
	out[0] = 42; in[0] = 43;
	printf("nocopy: after the buffers died: data %s, writable %s\n", kept ? "kept" : "WRONG", out[0] == 42 && in[0] == 43 ? "ok" : "WRONG");
	bad += !kept;
	free(in); free(out);
	printf("nocopy: %s\n", bad ? "FAILED" : "PASS");
	return bad ? 1 : 0;
}
