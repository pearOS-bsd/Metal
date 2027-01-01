/* glasspic: QuartzCore's own glass shaders (sdf_filter_vert_lpf + glass_background_sdf_lpf of its default.metallib) over a
 * backdrop, through the Metal API: the same program and the same inputs on a Mac and on pearOS, so the two pictures and the frame
 * times can be compared.  The constant block is what GlassBackgroundFilter::render writes with every key at its default
 * (WindowServer src/glass_gpu.c ws_glass_block; Solarium docs/CONTROLCENTER-GLASS.md), for a rounded rectangle of radius 40.
 *   glasspic LIB.metallib OUT.ppm [WIDTH HEIGHT FRAMES]
 *   glasspic mklib SOURCE.metal OUT.metallib          (on a Mac: a metallib for the tests that load one, as tests/render.m)
 * Build: clang -fobjc-arc -framework Foundation -framework Metal tests/glasspic.m -o glasspic
 * SPDX-License-Identifier: BSD-2-Clause */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <time.h>

static double now_ms(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e6; }
static uint16_t half(float f) { __fp16 h = f; uint16_t u; memcpy(&u, &h, 2); return u; }
/* CA::ColorMatrix::set_ycc_composite(white, black, saturation, no tint): RGBfromYCC * S * C * YCCfromRGB (BT.709) */
static void ycc_composite(float white, float black, float sat, uint8_t *dst)
{
	static const float Y[5][5] = { { 0.2126f, 0.7152f, 0.0722f, 0, 0 }, { -0.11457f, -0.38543f, 0.5f, 0, 0.5f }, { 0.5f, -0.45415f, -0.04585f, 0, 0.5f }, { 0, 0, 0, 1, 0 }, { 0, 0, 0, 0, 1 } };
	static const float R[5][5] = { { 1, 0, 1.5748f, 0, -0.7874f }, { 1, -0.18733f, -0.46812f, 0, 0.32773f }, { 1, 1.8556f, 0, 0, -0.9278f }, { 0, 0, 0, 1, 0 }, { 0, 0, 0, 0, 1 } };
	float C[5][5] = { { white - black, 0, 0, 0, black }, { 0, 1, 0, 0, 0 }, { 0, 0, 1, 0, 0 }, { 0, 0, 0, 1, 0 }, { 0, 0, 0, 0, 1 } };
	float S[5][5] = { { 1, 0, 0, 0, 0 }, { 0, sat, 0, 0, 0.5f - 0.5f * sat }, { 0, 0, sat, 0, 0.5f - 0.5f * sat }, { 0, 0, 0, 1, 0 }, { 0, 0, 0, 0, 1 } };
	float t1[5][5], t2[5][5], t3[5][5];
#define MUL(A, B, O) for (int i = 0; i < 5; i++) for (int j = 0; j < 5; j++) { float v = 0; for (int k = 0; k < 5; k++) v += A[i][k] * B[k][j]; O[i][j] = v; }
	MUL(C, Y, t1); MUL(S, t1, t2); MUL(R, t2, t3);
	for (int k = 0; k < 3; k++) { uint16_t h[4] = { half(t3[k][0]), half(t3[k][1]), half(t3[k][2]), half(t3[k][4]) }; memcpy(dst + 8 * k, h, 8); }
}
static void putf(uint8_t *u, int off, float v) { memcpy(u + off, &v, 4); }

/* SdfFragmentUniforms (48) + GlassBackgroundUniforms (272) for a shape of sw x sh in a backdrop of W x H */
static void glass_block(float sw, float sh, int W, int H, float R, uint8_t *u)
{
	float hx = sw / 2, hy = sh / 2;
	float ax = 2.8915570f - 1.4457785f * 2 * hx / (1.528665f * R), ay = 2.8915570f - 1.4457785f * 2 * hy / (1.528665f * R);
	float sdf[12] = { hx, hy, 4, 0,  1, 0, 0, 1,  ax < 0 ? 0 : ax > 1 ? 1 : ax, ay < 0 ? 0 : ay > 1 ? 1 : ay, R, 0 };
	memcpy(u, sdf, sizeof sdf);
	uint8_t *G = u + 48;
	float dm[4] = { 1.0f / W, 0, 0, 1.0f / H }; memcpy(G, dm, 16);
	float f[] = { -150, 1 / 60.0f, 100, 1 / 50.0f, -11, -3, 1.6f * 30, 1.6f * 50, 400, 1 / 500.0f, 200, 1 / 250.0f, 0, -10, 1.6f * 12.5f, 1 / 25.0f };
	for (int i = 0; i < 16; i++) putf(G, 16 + 4 * i, f[i]);
	ycc_composite(1, 0, 1, G + 80); ycc_composite(1, 0, 1, G + 104); ycc_composite(1, 0, 1, G + 128);
	putf(G, 152, 1); putf(G, 156, 0);
	float g[] = { 1, 0.9f, 0, -0.3f, -450, -3, 0, 0, -400, -42, 0.2f, 1, -1, 1, -50, 1, 0.75f, 0, -2.5f, -1.5f, 1, 0, 0.97f, 1, 1 };
	for (int i = 0; i < 25; i++) putf(G, 160 + 4 * i, g[i]);
}

static int by_value(const void *a, const void *b) { double d = *(const double *)a - *(const double *)b; return d < 0 ? -1 : d > 0; }

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		if (argc < 3) return 2;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); NSError *e = nil;
		printf("glasspic: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		if (argc > 3 && !strcmp(argv[1], "mklib")) {
			MTLCompileOptions *o = [MTLCompileOptions new]; o.libraryType = MTLLibraryTypeDynamic; o.installName = @"@executable_path/test.metallib";
			NSString *src = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:&e];
			id<MTLLibrary> lib = src ? [dev newLibraryWithSource:src options:o error:&e] : nil;
			id<MTLDynamicLibrary> dyn = lib ? [dev newDynamicLibrary:lib error:&e] : nil;
			BOOL ok = dyn && [dyn serializeToURL:[NSURL fileURLWithPath:@(argv[3])] error:&e];
			printf("glasspic: %s %s\n", ok ? "wrote" : "FAILED", ok ? argv[3] : e.description.UTF8String);
			return ok ? 0 : 1;
		}
		int W = argc > 3 ? atoi(argv[3]) : 400, H = argc > 4 ? atoi(argv[4]) : 300, N = argc > 5 ? atoi(argv[5]) : 30;
		float GW = W * 0.65f, GH = H * 0.4f;
		double t0 = now_ms();
		id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&e];
		id<MTLFunction> vf = [lib newFunctionWithName:@"sdf_filter_vert_lpf"], ff = [lib newFunctionWithName:@"glass_background_sdf_lpf"];
		if (!vf || !ff) { printf("glasspic: library: %s\n", e.description.UTF8String); return 1; }
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = vf; pd.fragmentFunction = ff;
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		pd.colorAttachments[0].blendingEnabled = YES;		/* premultiplied over the backdrop */
		pd.colorAttachments[0].sourceRGBBlendFactor = pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
		pd.colorAttachments[0].destinationRGBBlendFactor = pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
		MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
		vd.attributes[0].format = MTLVertexFormatFloat4; vd.attributes[0].offset = 0;
		vd.attributes[1].format = MTLVertexFormatFloat2; vd.attributes[1].offset = 16;
		vd.attributes[2].format = MTLVertexFormatFloat2; vd.attributes[2].offset = 24;
		vd.layouts[0].stride = 32;
		pd.vertexDescriptor = vd;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pso) { printf("glasspic: pipeline: %s\n", e.description.UTF8String); return 1; }
		printf("glasspic: library and pipeline %.0f ms\n", now_ms() - t0);

		int levels = 1; while ((W >> levels) > 0 || (H >> levels) > 0) levels++;
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:YES];
		td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> src = [dev newTextureWithDescriptor:td];
		td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> dst = [dev newTextureWithDescriptor:td];
		uint8_t *px = malloc((size_t)W * H * 4), *lv = malloc((size_t)W * H * 4), *nx = malloc((size_t)W * H * 4);
		for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {	/* diagonal colour bands and dark lines: refraction shows */
			uint8_t *p = px + (y * W + x) * 4; float t = (x + y) * 0.02f;
			p[2] = (uint8_t)(127 + 127 * sinf(t)); p[1] = (uint8_t)(127 + 127 * sinf(t + 2.1f)); p[0] = (uint8_t)(127 + 127 * sinf(t + 4.2f)); p[3] = 255;
			if ((x / 20 + y / 20) % 2 == 0 && (x % 20 < 2 || y % 20 < 2)) p[0] = p[1] = p[2] = 20;
		}
		MTLRegion all = MTLRegionMake2D(0, 0, W, H);
		[dst replaceRegion:all mipmapLevel:0 withBytes:px bytesPerRow:W * 4];
		memcpy(lv, px, (size_t)W * H * 4);
		for (int l = 0, lw = W, lh = H; l < levels; l++) {	/* the same mipmaps on both machines: 2 x 2 averages */
			[src replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:l withBytes:lv bytesPerRow:lw * 4];
			int nw = lw > 1 ? lw / 2 : 1, nh = lh > 1 ? lh / 2 : 1;
			for (int y = 0; y < nh; y++) for (int x = 0; x < nw; x++) for (int c = 0; c < 4; c++) {
				int x1_ = 2 * x + 1 < lw ? 2 * x + 1 : lw - 1, y1_ = 2 * y + 1 < lh ? 2 * y + 1 : lh - 1;
				nx[(y * nw + x) * 4 + c] = (lv[(2 * y * lw + 2 * x) * 4 + c] + lv[(2 * y * lw + x1_) * 4 + c] + lv[(y1_ * lw + 2 * x) * 4 + c] + lv[(y1_ * lw + x1_) * 4 + c] + 2) / 4;
			}
			uint8_t *t = lv; lv = nx; nx = t; lw = nw; lh = nh;
		}

		/* a quad over the whole region: clip-space position, sdf_uv = pixels from the shape's centre, src_uv in the backdrop */
		float vx[6][8], cx[6] = { 0, W, 0, W, W, 0 }, cy[6] = { 0, 0, H, 0, H, H };
		for (int i = 0; i < 6; i++) { vx[i][0] = cx[i] / W * 2 - 1; vx[i][1] = 1 - cy[i] / H * 2; vx[i][2] = 0; vx[i][3] = 1;
			vx[i][4] = cx[i] - W / 2.0f; vx[i][5] = cy[i] - H / 2.0f; vx[i][6] = cx[i] / W; vx[i][7] = cy[i] / H; }
		float mvp[16] = { 1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1 }, texmat[4] = { 1, 1, 0, 0 };
		uint8_t u[320] = { 0 };
		glass_block(GW, GH, W, H, 40, u);
		float edr = 1;

		id<MTLCommandQueue> q = [dev newCommandQueue];
		double *ms = calloc(N, sizeof *ms); int bad = 0;
		for (int f = 0; f < N; f++) @autoreleasepool {
			[dst replaceRegion:all mipmapLevel:0 withBytes:px bytesPerRow:W * 4];
			double t = now_ms();
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = dst; rp.colorAttachments[0].loadAction = MTLLoadActionLoad; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
			[enc setRenderPipelineState:pso];
			[enc setVertexBytes:vx length:sizeof vx atIndex:0];
			[enc setVertexBytes:mvp length:sizeof mvp atIndex:2];
			[enc setVertexBytes:texmat length:sizeof texmat atIndex:3];
			[enc setFragmentBytes:u length:sizeof u atIndex:1];
			[enc setFragmentBytes:&edr length:4 atIndex:6];
			[enc setFragmentTexture:src atIndex:3];
			[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			[enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
			ms[f] = now_ms() - t;
			if (cb.status != MTLCommandBufferStatusCompleted) { bad = 1; printf("glasspic: %s\n", cb.error.description.UTF8String); break; }
		}
		if (bad) return 1;
		printf("glasspic: %dx%d, %d frames, first %.2f ms, median %.2f ms\n", W, H, N, ms[0], (qsort(ms, N, sizeof *ms, by_value), ms[N / 2]));
		[dst getBytes:px bytesPerRow:W * 4 fromRegion:all mipmapLevel:0];
		FILE *o = fopen(argv[2], "wb"); if (!o) return 1;
		fprintf(o, "P6\n%d %d\n255\n", W, H);
		for (int i = 0; i < W * H; i++) { fputc(px[i * 4 + 2], o); fputc(px[i * 4 + 1], o); fputc(px[i * 4], o); }
		fclose(o);
	}
	return 0;
}
