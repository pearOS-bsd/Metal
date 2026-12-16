/* icb: indirect command buffers filled on the CPU and executed by a render or a compute encoder (same lines on a Mac and on pearOS).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/icb.m -o icb */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
	"struct V { float4 pos [[position]]; float4 color; };\n"
	"vertex V quad_vertex(uint vid [[vertex_id]], constant float2 *pos [[buffer(0)]], constant float4 &color [[buffer(1)]])\n"
	"{ V v; v.pos = float4(pos[vid], 0, 1); v.color = color; return v; }\n"
	"fragment float4 quad_fragment(V in [[stage_in]]) { return in.color; }\n"
	"kernel void add_one(device uint *buf [[buffer(0)]], uint i [[thread_position_in_grid]]) { buf[i] += 1; }\n";

enum { S = 8 };
#define RGBA(r, g, b, a) ((uint32_t)(r) | (uint32_t)(g) << 8 | (uint32_t)(b) << 16 | (uint32_t)(a) << 24)

/* one way of making a buffer, in a process of its own: a device that cannot make one may abort in Metal instead of answering nil */
static void probe(int variant)
{
	id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
	MTLIndirectCommandBufferDescriptor *d = [MTLIndirectCommandBufferDescriptor new];
	d.commandTypes = variant == 3 ? MTLIndirectCommandTypeConcurrentDispatch : MTLIndirectCommandTypeDraw;
	d.inheritPipelineState = variant == 2; d.inheritBuffers = variant == 2; d.maxVertexBufferBindCount = 2; d.maxKernelBufferBindCount = 1;
	id<MTLIndirectCommandBuffer> b = [dev newIndirectCommandBufferWithDescriptor:d maxCommandCount:variant == 4 ? 0 : 4
		options:variant == 1 ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate];
	printf("%s", b ? "made" : "nil");
}

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	if (argc > 2 && !strcmp(argv[1], "probe")) { probe(atoi(argv[2])); return 0; }
	int bad = 0, works = 0;
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("icb: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"quad_vertex"]; pd.fragmentFunction = [lib newFunctionWithName:@"quad_fragment"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		pd.supportIndirectCommandBuffers = YES;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pso) { printf("icb: pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }
		printf("icb: pipeline supports indirect command buffers: %s\n", pso.supportIndirectCommandBuffers ? "yes" : "no");
		pd.supportIndirectCommandBuffers = NO;
		id<MTLRenderPipelineState> plain = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		printf("icb: plain pipeline supports indirect command buffers: %s\n", plain.supportIndirectCommandBuffers ? "yes" : "no");

		static const char *names[] = { "draw, private", "draw, shared", "draw, inherited state", "dispatch, private", "no commands" };
		for (int v = 0; v < 5; v++) {
			char num[8]; snprintf(num, sizeof num, "%d", v); char *args[] = { argv[0], "probe", num, NULL };
			int fds[2]; pipe(fds);
			posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa); posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
			pid_t pid; int st = 0; char out[16] = "";
			if (posix_spawn(&pid, argv[0], &fa, NULL, args, environ) == 0) { close(fds[1]); ssize_t n = read(fds[0], out, sizeof out - 1); if (n > 0) out[n] = 0; waitpid(pid, &st, 0); }
			close(fds[0]);
			printf("icb: %s: %s\n", names[v], WIFEXITED(st) && WEXITSTATUS(st) == 0 ? out : "the process died");
			if (v == 0) works = WIFEXITED(st) && !strcmp(out, "made");
		}
		if (!works) { printf("icb: this device does not make indirect command buffers\n"); return 0; }
		MTLIndirectCommandBufferDescriptor *id_ = [MTLIndirectCommandBufferDescriptor new];
		id_.commandTypes = MTLIndirectCommandTypeDraw; id_.inheritPipelineState = NO; id_.inheritBuffers = NO;
		id_.maxVertexBufferBindCount = 2; id_.maxFragmentBufferBindCount = 0;
		id<MTLIndirectCommandBuffer> icb = [dev newIndirectCommandBufferWithDescriptor:id_ maxCommandCount:4 options:MTLResourceStorageModePrivate];
		printf("icb: render buffer %s, size %lu\n", icb ? "made" : "nil", icb ? (unsigned long)icb.size : 0UL);
		if (!icb) return 0;

		/* four commands: three quads (red, green, blue), the fourth left empty */
		static const float cols[3][4] = { { 1, 0, 0, 1 }, { 0, 1, 0, 1 }, { 0, 0, 1, 1 } };
		id<MTLBuffer> pos[3], col[3];
		for (int k = 0; k < 3; k++) {
			float a = k * 2.0f / 3 - 1, b = (k + 1) * 2.0f / 3 - 1;
			if (k == 2) b = 1;
			float v[12] = { a, 1, a, -1, b, 1, b, 1, a, -1, b, -1 };
			pos[k] = [dev newBufferWithBytes:v length:sizeof v options:MTLResourceStorageModeShared];
			col[k] = [dev newBufferWithBytes:cols[k] length:16 options:MTLResourceStorageModeShared];
			id<MTLIndirectRenderCommand> c = [icb indirectRenderCommandAtIndex:k];
			[c setRenderPipelineState:pso];
			[c setVertexBuffer:pos[k] offset:0 atIndex:0]; [c setVertexBuffer:col[k] offset:0 atIndex:1];
			[c drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:1 baseInstance:0];
		}
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> color = [dev newTextureWithDescriptor:td];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		id<MTLCommandQueue> q = [dev newCommandQueue];
		for (int pass = 0; pass < 2; pass++) {
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
			[re executeCommandsInBuffer:icb withRange:pass == 0 ? NSMakeRange(0, 3) : NSMakeRange(1, 2)];
			[re endEncoding]; [cb commit]; [cb waitUntilCompleted];
			printf("icb: pass %d status %ld\n", pass, (long)cb.status); bad += cb.status != MTLCommandBufferStatusCompleted;
			uint32_t px[S * S]; [color getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
			/* columns 0-2 red, 3-4 green, 5-7 blue (the quads are cut at x = -1/3 and 1/3, which are 2.67 and 5.33 texels: centres 2.5 / 3.5, 4.5 / 5.5 fall either side) */
			uint32_t R = RGBA(255, 0, 0, 255), G = RGBA(0, 255, 0, 255), B = RGBA(0, 0, 255, 255), K = RGBA(0, 0, 0, 255);
			int wrong = 0;
			for (int y = 0; y < S; y++) for (int x = 0; x < S; x++) {
				uint32_t want = x < 3 ? (pass == 0 ? R : K) : x < 5 ? G : B;
				if (px[y * S + x] != want) { if (!wrong++) printf("icb: first wrong texel %d,%d: %08x, not %08x\n", x, y, px[y * S + x], want); }
			}
			printf("icb: pass %d (commands %s): %s\n", pass, pass == 0 ? "0-2" : "1-2", wrong ? "WRONG" : "ok"); bad += wrong != 0;
		}
		/* reset the second command, execute the whole buffer: only the first and third are drawn */
		[icb resetWithRange:NSMakeRange(1, 1)];
		{
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
			[re executeCommandsInBuffer:icb withRange:NSMakeRange(0, 4)];
			[re endEncoding]; [cb commit]; [cb waitUntilCompleted];
			uint32_t px[S * S]; [color getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
			uint32_t R = RGBA(255, 0, 0, 255), B = RGBA(0, 0, 255, 255), K = RGBA(0, 0, 0, 255);
			printf("icb: after a reset of command 1: left %s, middle %s, right %s\n", px[0] == R ? "red" : "other", px[4] == K ? "black" : "other", px[7] == B ? "blue" : "other");
		}

		/* compute */
		MTLIndirectCommandBufferDescriptor *cd = [MTLIndirectCommandBufferDescriptor new];
		cd.commandTypes = MTLIndirectCommandTypeConcurrentDispatch; cd.inheritPipelineState = NO; cd.inheritBuffers = NO; cd.maxKernelBufferBindCount = 1;
		id<MTLIndirectCommandBuffer> cicb = [dev newIndirectCommandBufferWithDescriptor:cd maxCommandCount:2 options:MTLResourceStorageModePrivate];
		printf("icb: compute buffer %s, size %lu\n", cicb ? "made" : "nil", cicb ? (unsigned long)cicb.size : 0UL);
		MTLComputePipelineDescriptor *cpd = [MTLComputePipelineDescriptor new];
		cpd.computeFunction = [lib newFunctionWithName:@"add_one"]; cpd.supportIndirectCommandBuffers = YES;
		id<MTLComputePipelineState> cps = [dev newComputePipelineStateWithDescriptor:cpd options:0 reflection:nil error:&e];
		printf("icb: compute pipeline %s, supports indirect command buffers: %s\n", cps ? "made" : "nil", cps.supportIndirectCommandBuffers ? "yes" : "no");
		if (cicb && cps) {
			id<MTLBuffer> data = [dev newBufferWithLength:64 * 4 options:MTLResourceStorageModeShared]; memset(data.contents, 0, 256);
			for (int k = 0; k < 2; k++) {
				id<MTLIndirectComputeCommand> c = [cicb indirectComputeCommandAtIndex:k];
				[c setComputePipelineState:cps]; [c setKernelBuffer:data offset:0 atIndex:0];
				[c concurrentDispatchThreadgroups:MTLSizeMake(2, 1, 1) threadsPerThreadgroup:MTLSizeMake(k ? 16 : 32, 1, 1)];
			}
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
			[ce executeCommandsInBuffer:cicb withRange:NSMakeRange(0, 2)];
			[ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
			uint32_t *p = data.contents; int n1 = 0, n2 = 0;
			for (int i = 0; i < 64; i++) { n1 += p[i] == 1; n2 += p[i] == 2; }
			printf("icb: compute status %ld, cells at 1: %d, at 2: %d\n", (long)cb.status, n1, n2);
		}
		/* out of range and a descriptor that cannot be satisfied */
		id<MTLIndirectCommandBuffer> zero = [dev newIndirectCommandBufferWithDescriptor:id_ maxCommandCount:0 options:MTLResourceStorageModePrivate];
		printf("icb: zero commands: %s\n", zero ? "made" : "nil");
	}
	return bad != 0;
}
