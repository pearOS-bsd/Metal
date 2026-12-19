// mlt: a window with a CAMetalLayer view, redrawn 30 times a second with a shader compiled from source; MODE=present (presentDrawable:) or MODE=sched (addScheduledHandler: [drawable present], as Chess does)
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <MetalKit/MetalKit.h>
@interface MLView : NSView @end
@implementation MLView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)wantsUpdateLayer { return YES; }
@end
static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 p [[position]]; float2 uv; };\nvertex V vs(uint i [[vertex_id]]) { float2 p = float2((i << 1) & 2, i & 2); V o; o.p = float4(p * 2.0 - 1.0, 0, 1); o.uv = p; return o; }\nfragment float4 fs(V v [[stage_in]], constant float &t [[buffer(0)]]) { return float4(v.uv.x, v.uv.y, 0.5 + 0.5 * sin(t), 1); }\n";
@interface Dlg : NSObject <MTKViewDelegate> @end
static id<MTLCommandQueue> q; static id<MTLRenderPipelineState> pso2; static int mtkframes, mtksched;
@implementation Dlg
- (void)mtkView:(MTKView *)v drawableSizeWillChange:(CGSize)s {}
- (void)drawInMTKView:(MTKView *)v
{
	if (mtkframes > 0 && getenv("MTK_ONCE")) return;
	MTLRenderPassDescriptor *rp = v.currentRenderPassDescriptor; if (!rp) return;
	float tt = mtkframes * 0.1f; id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp]; [enc setRenderPipelineState:pso2]; [enc setFragmentBytes:&tt length:4 atIndex:0]; [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [enc endEncoding];
	id<MTLDrawable> d = v.currentDrawable;
	if (mtksched) [cb addScheduledHandler:^(id<MTLCommandBuffer> b) { [d present]; }]; else [cb presentDrawable:d];
	[cb commit]; if (mtkframes++ % 60 == 0) fprintf(stderr, "mlt: mtk frame %d\n", mtkframes);
}
@end static id<MTLRenderPipelineState> pso; static CAMetalLayer *ml; static int frames, sched;
int main(void)
{
	@autoreleasepool {
		[NSApplication sharedApplication];
		sched = getenv("MODE") && !strcmp(getenv("MODE"), "sched");
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); q = [dev newCommandQueue];
		NSError *e = nil; id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
		if (!lib) { fprintf(stderr, "mlt: library: %s\n", [[e description] UTF8String]); return 1; }
		MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.vertexFunction = [lib newFunctionWithName:@"vs"]; d.fragmentFunction = [lib newFunctionWithName:@"fs"]; d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		pso = [dev newRenderPipelineStateWithDescriptor:d error:&e]; if (!pso) { fprintf(stderr, "mlt: pso: %s\n", [[e description] UTF8String]); return 1; }
		NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 600, 400) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
		MLView *v = [[MLView alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)]; v.wantsLayer = YES; ml = (CAMetalLayer *)v.layer; ml.device = dev; ml.pixelFormat = MTLPixelFormatBGRA8Unorm; ml.drawableSize = CGSizeMake(600, 400);
		w.contentView = v; w.title = sched ? @"mlt sched" : @"mlt present"; [w makeKeyAndOrderFront:nil];
		if (getenv("MODE") && !strncmp(getenv("MODE"), "mtk", 3)) {
			mtksched = !strcmp(getenv("MODE"), "mtk-sched");
			MTLRenderPipelineDescriptor *d2 = [MTLRenderPipelineDescriptor new]; d2.vertexFunction = [lib newFunctionWithName:@"vs"]; d2.fragmentFunction = [lib newFunctionWithName:@"fs"]; d2.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
			pso2 = [dev newRenderPipelineStateWithDescriptor:d2 error:&e];
			MTKView *mv = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, 600, 400) device:dev]; mv.colorPixelFormat = MTLPixelFormatBGRA8Unorm; static Dlg *dg; dg = [Dlg new]; mv.delegate = dg;
			if (getenv("NEST")) { NSView *c = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)]; c.wantsLayer = YES; NSView *bk = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)]; bk.wantsLayer = YES; bk.layer.backgroundColor = [NSColor.blackColor CGColor]; [c addSubview:bk]; mv.frame = NSMakeRect(0, 0, 600, 400); [c addSubview:mv]; w.contentView = c; } else w.contentView = mv;
			w.title = [NSString stringWithUTF8String:getenv("MODE")]; [w makeKeyAndOrderFront:nil]; [NSApp run]; return 0;
		}
		[NSTimer scheduledTimerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *t) {
			@autoreleasepool {
				id<CAMetalDrawable> dr = [ml nextDrawable]; if (!dr) { fprintf(stderr, "mlt: no drawable\n"); return; }
				MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
				float tt = frames * 0.1f; id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp]; [enc setRenderPipelineState:pso]; [enc setFragmentBytes:&tt length:4 atIndex:0]; [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [enc endEncoding];
				if (sched) [cb addScheduledHandler:^(id<MTLCommandBuffer> b) { [dr present]; }]; else [cb presentDrawable:dr];
				[cb commit]; if (frames++ % 60 == 0) fprintf(stderr, "mlt: frame %d\n", frames);
			}
		}];
		[NSApp run];
	}
	return 0;
}
