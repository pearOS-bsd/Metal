/* msl: newLibraryWithSource: (both variants, options, errors).  The same program on a Mac and on pearOS; the lines on stdout are what is compared.
 *   clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal msl.m -o msl && ./msl
 * Diagnostics are the compiler's own text (clang 19 here, Apple's there): only their first line is printed, on stderr in full. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static int bad;

#define FAIL(...) do { bad++; printf("FAIL " __VA_ARGS__); printf("\n"); } while (0)

static id<MTLLibrary> compile(NSString *name, NSString *src, MTLCompileOptions *o)
{
	NSError *e = nil;
	id<MTLLibrary> l = [dev newLibraryWithSource:src options:o error:&e];
	if (!l) { FAIL("%s: no library: %s", name.UTF8String, e.localizedDescription.UTF8String); return nil; }
	if (e) fprintf(stderr, "%s: %ld %s\n", name.UTF8String, (long)e.code, e.localizedDescription.UTF8String);
	return l;
}

/* runs a kernel over n uint/float slots of buffer 0, with in at buffer 1 */
static id<MTLBuffer> run(NSString *what, id<MTLLibrary> l, NSString *fn, NSUInteger n, const float *in, id<MTLTexture> tex)
{
	NSError *e = nil;
	id<MTLFunction> f = [l newFunctionWithName:fn];
	if (!f) { FAIL("%s: no function %s", what.UTF8String, fn.UTF8String); return nil; }
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:f error:&e];
	if (!p) { FAIL("%s: pipeline: %s", what.UTF8String, e.localizedDescription.UTF8String); return nil; }
	id<MTLBuffer> out = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> inb = [dev newBufferWithBytes:in length:n * 4 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:p];
	[c setBuffer:out offset:0 atIndex:0];
	[c setBuffer:inb offset:0 atIndex:1];
	if (tex) [c setTexture:tex atIndex:0];
	[c setThreadgroupMemoryLength:32 atIndex:0];
	[c dispatchThreadgroups:MTLSizeMake(n / 8, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.status != MTLCommandBufferStatusCompleted) { FAIL("%s: command buffer %lu %s", what.UTF8String, (unsigned long)cb.status, cb.error.localizedDescription.UTF8String); return nil; }
	return out;
}

static void print_floats(const char *what, id<MTLBuffer> b, NSUInteger n)
{
	if (!b) return;
	const float *v = b.contents;
	printf("%s:", what);
	for (NSUInteger i = 0; i < n; i++) printf(" %.4g", v[i]);
	printf("\n");
}

static NSString *const kernels =
@"#include <metal_stdlib>\n"
 "#include <simd/simd.h>\n"
 "using namespace metal;\n"
 "constant float table[4] = { 1.0, 10.0, 100.0, 1000.0 };\n"
 "struct Pair { float2 a; float b; };\n"
 "static float helper(float x) { return fma(x, 2.0f, 1.0f); }\n"
 "kernel void math(device float *out [[buffer(0)]], const device float *in [[buffer(1)]], uint i [[thread_position_in_grid]])\n"
 "{\n"
 "    float x = in[i];\n"
 "    float4 v = float4(x, x + 1, x + 2, x + 3);\n"
 "    float3 n = normalize(float3(3, 0, 4));\n"
 "    out[i] = helper(x) + table[i & 3] * SCALE + dot(v, v.wzyx) + length(v.xy) + clamp(x, 1.0f, 2.0f) + sqrt(abs(x)) + floor(x / 3.0f) + n.x + n.z + mix(0.0f, x, 0.5f) + float(popcount(i)) + max(sin(0.0f), cos(0.0f));\n"
 "}\n"
 "kernel void groups(device uint *out [[buffer(0)]], const device float *in [[buffer(1)]], threadgroup uint *scratch [[threadgroup(0)]], uint i [[thread_position_in_grid]],\n"
 "                   uint l [[thread_index_in_threadgroup]], uint g [[threadgroup_position_in_grid]], uint w [[threads_per_threadgroup]])\n"
 "{\n"
 "    scratch[l] = uint(in[i]) + 1;\n"
 "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
 "    out[i] = scratch[w - 1 - l] * 100 + g * 10 + l;\n"
 "}\n"
 "kernel void atomics(device atomic_uint *out [[buffer(0)]], const device float *in [[buffer(1)]], uint i [[thread_position_in_grid]])\n"
 "{\n"
 "    atomic_fetch_add_explicit(&out[i % 4], uint(in[i]), memory_order_relaxed);\n"
 "    atomic_fetch_max_explicit(&out[4], uint(in[i]), memory_order_relaxed);\n"
 "}\n"
 "kernel void texels(device float *out [[buffer(0)]], texture2d<float, access::read> t [[texture(0)]], uint i [[thread_position_in_grid]])\n"
 "{\n"
 "    float4 c = t.read(uint2(i % 4, (i / 4) % 4));\n"
 "    out[i] = c.r * 255.0 + c.g * 255.0 * 1000.0;\n"
 "}\n";

static NSString *const shaders =
@"#include <metal_stdlib>\n"
 "using namespace metal;\n"
 "struct VOut { float4 position [[position]]; float2 uv; float3 color; uint flag [[flat]]; };\n"
 "struct Uniforms { float4 tint; float2 offset; };\n"
 "vertex VOut vs(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]], const device packed_float2 *p [[buffer(1)]])\n"
 "{\n"
 "    VOut o;\n"
 "    o.position = float4(float2(p[vid]) + u.offset, 0.0, 1.0);\n"
 "    o.uv = float2(p[vid]) * 0.5 + 0.5;\n"
 "    o.color = float3(1.0, 0.5, 0.25);\n"
 "    o.flag = 1;\n"
 "    return o;\n"
 "}\n"
 "fragment float4 fs(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]], texture2d<float> t [[texture(0)]])\n"
 "{\n"
 "    constexpr sampler s(filter::nearest, address::clamp_to_edge);\n"
 "    if (in.position.x < 4.0) discard_fragment();\n"
 "    float4 c = t.sample(s, float2(0.1, 0.1));\n"
 "    return float4(in.color * u.tint.rgb * float(in.flag), 1.0) * 0.5 + c * 0.5;\n"
 "}\n";

static void render(id<MTLLibrary> l)
{
	NSError *e = nil;
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [l newFunctionWithName:@"vs"];
	d.fragmentFunction = [l newFunctionWithName:@"fs"];
	d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	if (!d.vertexFunction || !d.fragmentFunction) { FAIL("render: functions"); return; }
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
	if (!p) { FAIL("render: pipeline: %s", e.localizedDescription.UTF8String); return; }
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	td.storageMode = MTLStorageModeManaged;
	id<MTLTexture> target = [dev newTextureWithDescriptor:td];
	MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2 height:2 mipmapped:NO];
	id<MTLTexture> source = [dev newTextureWithDescriptor:sd];
	uint8_t texels[16]; for (int i = 0; i < 16; i++) texels[i] = (i & 3) == 0 ? 0 : (i & 3) == 1 ? 200 : (i & 3) == 2 ? 100 : 255;
	[source replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:texels bytesPerRow:8];
	struct { float tint[4]; float offset[2], pad[2]; } u = { { 1, 1, 1, 1 }, { 0, 0 }, { 0, 0 } };
	float corners[] = { -1, -1, 1, -1, -1, 1 };	/* the lower left half */
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass];
	[r setRenderPipelineState:p];
	[r setVertexBytes:&u length:sizeof u atIndex:0];
	[r setVertexBytes:corners length:sizeof corners atIndex:1];
	[r setFragmentBytes:&u length:sizeof u atIndex:0];
	[r setFragmentTexture:source atIndex:0];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
	id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
	[blit synchronizeResource:target];
	[blit endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.status != MTLCommandBufferStatusCompleted) { FAIL("render: command buffer %s", cb.error.localizedDescription.UTF8String); return; }
	uint8_t px[16 * 16 * 4];
	[target getBytes:px bytesPerRow:64 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	int points[][2] = { { 2, 14 }, { 6, 12 }, { 14, 2 } };	/* discarded, drawn, outside the triangle */
	for (int i = 0; i < 3; i++) {
		uint8_t *q = px + (points[i][1] * 16 + points[i][0]) * 4;
		printf("render pixel %d,%d: %d %d %d %d\n", points[i][0], points[i][1], q[0], q[1], q[2], q[3]);
	}
}

int main(void)
{
	@autoreleasepool {
		dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("device (none)\n"); return 1; }
		queue = [dev newCommandQueue];
		float in[64]; for (int i = 0; i < 64; i++) in[i] = i;

		MTLCompileOptions *o = [MTLCompileOptions new];
		o.preprocessorMacros = @{ @"SCALE": @2 };
		id<MTLLibrary> l = compile(@"kernels", kernels, o);
		if (l) {
			printf("kernels: %s\n", [[l.functionNames sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@" "].UTF8String);
			print_floats("math", run(@"math", l, @"math", 16, in, nil), 16);
			id<MTLBuffer> g = run(@"groups", l, @"groups", 16, in, nil);
			if (g) { const uint32_t *v = g.contents; printf("groups:"); for (int i = 0; i < 16; i++) printf(" %u", v[i]); printf("\n"); }
			id<MTLBuffer> a = run(@"atomics", l, @"atomics", 64, in, nil);
			if (a) { const uint32_t *v = a.contents; printf("atomics: %u %u %u %u %u\n", v[0], v[1], v[2], v[3], v[4]); }
			MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
			id<MTLTexture> t = [dev newTextureWithDescriptor:td];
			uint8_t texels[64]; for (int i = 0; i < 16; i++) { texels[i * 4] = i; texels[i * 4 + 1] = 2 * i; texels[i * 4 + 2] = 0; texels[i * 4 + 3] = 255; }
			[t replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:texels bytesPerRow:16];
			print_floats("texels", run(@"texels", l, @"texels", 16, in, t), 16);
		}
		l = compile(@"shaders", shaders, nil);
		if (l) render(l);

		/* options: safe math and an older language version */
		MTLCompileOptions *safe = [MTLCompileOptions new];
		safe.fastMathEnabled = NO;
		safe.languageVersion = MTLLanguageVersion2_4;
		l = compile(@"safe", @"#include <metal_stdlib>\nusing namespace metal;\nkernel void k(device float *o [[buffer(0)]], const device float *in [[buffer(1)]], uint i [[thread_position_in_grid]])\n"
			     "{ float x = (in[i] + 1.0f) / (in[i] - in[i]); o[i] = float(__METAL_VERSION__) + (isinf(x) ? 1.0f : 0.0f) + (isnan(in[i] - in[i] + 0.0f/0.0f) ? 0.5f : 0.0f); }\n", safe);
		if (l) print_floats("safe math", run(@"safe", l, @"k", 8, in, nil), 8);

		/* errors */
		NSError *e = nil;
		id<MTLLibrary> broken = [dev newLibraryWithSource:@"#include <metal_stdlib>\nkernel void k(device float *o [[buffer(0)]])\n{\n    o[0] = nothing_here;\n}\n" options:nil error:&e];
		printf("error: library %d domain %s code %ld names-the-place %d names-the-identifier %d\n", broken != nil, e.domain.UTF8String, (long)e.code,
		       [e.localizedDescription containsString:@"program_source:4:12: error:"], [e.localizedDescription containsString:@"nothing_here"]);
		fprintf(stderr, "[%s]\n", e.localizedDescription.UTF8String);

		e = nil;
		id<MTLLibrary> warned = [dev newLibraryWithSource:@"#include <metal_stdlib>\n#warning mind this\nkernel void k(device float *o [[buffer(0)]]) { o[0] = 1; }\n" options:nil error:&e];
		printf("warning: library %d error %d code %ld says-it %d\n", warned != nil, e != nil, (long)e.code, [e.localizedDescription containsString:@"mind this"]);
		fprintf(stderr, "[%s]\n", e.localizedDescription.UTF8String);

		e = nil;
		id<MTLLibrary> empty = [dev newLibraryWithSource:@"static inline float f(float x) { return x; }\n" options:nil error:&e];
		printf("no functions: library %d names %lu error %d\n", empty != nil, (unsigned long)empty.functionNames.count, e != nil);
		printf("missing function: %d\n", [warned newFunctionWithName:@"not_there"] != nil);

		/* the asynchronous variant, success and failure */
		dispatch_semaphore_t done = dispatch_semaphore_create(0);
		__block id<MTLLibrary> al = nil;
		__block NSError *ae = nil;
		[dev newLibraryWithSource:kernels options:o completionHandler:^(id<MTLLibrary> library, NSError *error) { al = library; ae = error; dispatch_semaphore_signal(done); }];
		long late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
		printf("async: timeout %d library %d functions %lu error %d\n", late != 0, al != nil, (unsigned long)al.functionNames.count, ae != nil);
		if (al) print_floats("async math", run(@"async", al, @"math", 8, in, nil), 8);
		[dev newLibraryWithSource:@"kernel void broken(" options:nil completionHandler:^(id<MTLLibrary> library, NSError *error) { al = library; ae = error; dispatch_semaphore_signal(done); }];
		late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
		printf("async error: timeout %d library %d code %ld\n", late != 0, al != nil, (long)ae.code);
	}
	printf("msl: %s\n", bad ? "FAILED" : "done");
	return bad != 0;
}
