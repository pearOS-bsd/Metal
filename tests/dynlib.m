/* dynlib: dynamic libraries (MTLLibraryTypeDynamic, newDynamicLibrary:error:, serializeToURL:, newDynamicLibraryWithURL:, MTLCompileOptions.libraries, preloadedLibraries).
 * The same program on a Mac and on pearOS; the lines on stdout are what is compared.
 *   clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal dynlib.m -o dynlib && ./dynlib */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static int bad;
#define FAIL(...) do { bad++; printf("FAIL " __VA_ARGS__); printf("\n"); } while (0)

static NSString *const libSource =
@"#include <metal_stdlib>\n"
 "using namespace metal;\n"
 "[[visible]] float dyl_scale(float x) { return 3.0f * x + 1.0f; }\n"
 "[[visible]] int dyl_add(int a, int b) { return a + b + 100; }\n";

static NSString *const clientSource =
@"#include <metal_stdlib>\n"
 "using namespace metal;\n"
 "[[visible]] float dyl_scale(float x);\n"
 "[[visible]] int dyl_add(int a, int b);\n"
 "kernel void client(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i * 2] = dyl_scale(float(i)); o[i * 2 + 1] = float(dyl_add(int(i), 2)); }\n";

/* runs the kernel `client` of `lib` on 8 threads; the pipeline links `pre` (preloadedLibraries) too */
static void run(const char *what, id<MTLLibrary> lib, NSArray *pre)
{
	NSError *e = nil;
	id<MTLFunction> f = [lib newFunctionWithName:@"client"];
	if (!f) { FAIL("%s: no function", what); return; }
	MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
	d.computeFunction = f;
	if (pre) d.preloadedLibraries = pre;
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:&e];
	if (!p) { printf("%s: no pipeline\n", what); return; }
	id<MTLBuffer> out = [dev newBufferWithLength:16 * 4 options:MTLResourceStorageModeShared];
	memset(out.contents, 0, 64);
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:p];
	[c setBuffer:out offset:0 atIndex:0];
	[c dispatchThreads:MTLSizeMake(8, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.status != MTLCommandBufferStatusCompleted) { FAIL("%s: command buffer %lu", what, (unsigned long)cb.status); return; }
	const float *v = out.contents;
	printf("%s:", what);
	for (int i = 0; i < 16; i++) printf(" %g", v[i]);
	printf("\n");
}

int main(void)
{
	@autoreleasepool {
		dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("device (none)\n"); return 0; }
		queue = [dev newCommandQueue];
		if (!dev.supportsDynamicLibraries) { printf("this device does not support dynamic libraries\n"); return 0; }
		NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"dynlib-%d", getpid()]];
		[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
		NSString *install = [dir stringByAppendingPathComponent:@"libdyl.metallib"];

		NSError *e = nil;
		/* a dynamic library needs an install name */
		MTLCompileOptions *o = [MTLCompileOptions new];
		o.libraryType = MTLLibraryTypeDynamic;
		id<MTLLibrary> none = [dev newLibraryWithSource:libSource options:o error:&e];
		printf("no install name: %s\n", none ? "library" : "refused");
		/* the library */
		o.installName = install;
		id<MTLLibrary> lib = [dev newLibraryWithSource:libSource options:o error:&e];
		if (!lib) { FAIL("dynamic library: %s", e.localizedDescription.UTF8String); return 1; }
		printf("type %ld installName %s\n", (long)lib.type, [lib.installName isEqualToString:install] ? "ok" : "wrong");
		/* an executable library is refused */
		id<MTLLibrary> exe = [dev newLibraryWithSource:clientSource options:nil error:&e];
		NSError *e2 = nil;
		id<MTLDynamicLibrary> bad1 = exe ? [dev newDynamicLibrary:exe error:&e2] : nil;
		printf("dynamic library of an executable library: %s\n", bad1 ? "made" : "refused");
		id<MTLDynamicLibrary> dl = [dev newDynamicLibrary:lib error:&e];
		if (!dl) { FAIL("newDynamicLibrary: %s", e.localizedDescription.UTF8String); return 1; }
		printf("dynamic library installName %s\n", [dl.installName isEqualToString:install] ? "ok" : "wrong");
		dl.label = @"dyl";
		printf("label %s\n", dl.label.UTF8String);

		/* a client linked against it (options.libraries) */
		MTLCompileOptions *co = [MTLCompileOptions new];
		co.libraries = @[ dl ];
		id<MTLLibrary> client = [dev newLibraryWithSource:clientSource options:co error:&e];
		if (!client) { FAIL("client: %s", e.localizedDescription.UTF8String); return 1; }
		run("linked", client, nil);
		/* the same client, the library preloaded in the pipeline descriptor */
		id<MTLLibrary> plain = [dev newLibraryWithSource:clientSource options:nil error:&e];
		run("unlinked", plain, nil);
		run("preloaded", plain, @[ dl ]);

		/* written to its install name and read back */
		NSError *se = nil;
		BOOL ok = [dl serializeToURL:[NSURL fileURLWithPath:install] error:&se];
		printf("serialize %d\n", (int)ok);
		id<MTLDynamicLibrary> back = [dev newDynamicLibraryWithURL:[NSURL fileURLWithPath:install] error:&e];
		printf("read back %s installName %s\n", back ? "ok" : "failed", [back.installName isEqualToString:install] ? "ok" : "wrong");
		if (back) run("read back, preloaded", plain, @[ back ]);
		id<MTLDynamicLibrary> missing = [dev newDynamicLibraryWithURL:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"nothing"]] error:&e];
		printf("missing file: %s\n", missing ? "library" : "refused");
		[[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
		printf(bad ? "FAILED\n" : "all ok\n");
	}
	return bad != 0;
}
