/* objects: heaps, events and shared events, fences, texture views, the device's no-copy texture and the queries programs size their memory by.  The same
 * lines on a Mac and on pearOS (tests/t.h says how it is run).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/objects.m -o objects */
#include "t.h"
#include <objc/message.h>
#include <stdlib.h>
#include <unistd.h>

static const struct fn fns[] = {
	{ "readone", "kernel void readone(texture2d<float> t [[texture(0)]], device float4 *o [[buffer(0)]]) { o[0] = t.read(uint2(0, 0)); }" },
};
#define N (int)(sizeof fns / sizeof *fns)
#define SHARED(len) [dev newBufferWithLength:(len) options:MTLResourceStorageModeShared]
static void done(id<MTLCommandBuffer> cb)
{
	[cb waitUntilCompleted];
	if (cb.status != MTLCommandBufferStatusCompleted) { printf("%s: command buffer: %s\n", t_name, cb.error.localizedDescription.UTF8String); bad++; }
}
static void fill(id<MTLCommandBuffer> cb, id<MTLBuffer> b, uint8_t v) { id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder]; [e fillBuffer:b range:NSMakeRange(0, b.length) value:v]; [e endEncoding]; }

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0); t_name = "objects";
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("objects: device (none)\n"); return 1; }
		if (t_air(dev, argc, argv, fns, N, "")) return 0;
		printf("objects: device %s\n", dev.name.UTF8String);
		SAY(dev.recommendedMaxWorkingSetSize >= 256u << 20 && dev.maxBufferLength >= 256u << 20, "recommendedMaxWorkingSetSize %llu, maxBufferLength %lu", dev.recommendedMaxWorkingSetSize, (unsigned long)dev.maxBufferLength);
		id<MTLCommandQueue> q = [dev newCommandQueue], q2 = [dev newCommandQueue];

		/* events on the CPU */
		id<MTLSharedEvent> ev = [dev newSharedEvent];
		MTLSharedEventListener *listener = [MTLSharedEventListener new];
		dispatch_semaphore_t heard = dispatch_semaphore_create(0);
		__block uint64_t told = 0;
		[ev notifyListener:listener atValue:5 block:^(id<MTLSharedEvent> x, uint64_t v) { (void)x; told = v; dispatch_semaphore_signal(heard); }];
		long early = dispatch_semaphore_wait(heard, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10));
		ev.signaledValue = 5;
		long late = dispatch_semaphore_wait(heard, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
		SAY(early != 0 && late == 0 && told >= 5 && ev.signaledValue == 5, "listener: told %llu, not before the value", told);
		SAY([ev waitUntilSignaledValue:3 timeoutMS:100] == YES && [ev waitUntilSignaledValue:9 timeoutMS:100] == NO, "waitUntilSignaledValue: reached and timed out");

		/* a command buffer that waits for the CPU, then signals; another queue waits for that */
		id<MTLSharedEvent> go = [dev newSharedEvent];
		id<MTLBuffer> a = SHARED(256), b = SHARED(256);
		memset(a.contents, 0, 256); memset(b.contents, 0, 256);
		id<MTLCommandBuffer> first = [q commandBuffer];
		[first encodeWaitForEvent:go value:1]; fill(first, a, 7); [first encodeSignalEvent:go value:2];
		id<MTLCommandBuffer> second = [q2 commandBuffer];
		[second encodeWaitForEvent:go value:2];
		{ id<MTLBlitCommandEncoder> e = [second blitCommandEncoder]; [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:256]; [e endEncoding]; }
		[first commit]; [second commit];
		usleep(300000);
		SAY(((char *)a.contents)[0] == 0 && first.status < MTLCommandBufferStatusCompleted, "nothing runs before the CPU signals (status %lu)", (unsigned long)first.status);
		go.signaledValue = 1;
		done(first); done(second);
		SAY(((char *)a.contents)[255] == 7 && ((char *)b.contents)[255] == 7 && [go waitUntilSignaledValue:2 timeoutMS:5000], "after the signal: %d copied %d, value %llu", ((char *)a.contents)[255], ((char *)b.contents)[255], go.signaledValue);
		id<MTLEvent> plain = [dev newEvent];
		id<MTLCommandBuffer> c1 = [q commandBuffer]; fill(c1, a, 9); [c1 encodeSignalEvent:plain value:1]; [c1 commit];
		id<MTLCommandBuffer> c2 = [q2 commandBuffer]; [c2 encodeWaitForEvent:plain value:1];
		{ id<MTLBlitCommandEncoder> e = [c2 blitCommandEncoder]; [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:256]; [e endEncoding]; }
		[c2 commit]; done(c2);
		SAY(((char *)b.contents)[0] == 9, "MTLEvent between two queues: %d", ((char *)b.contents)[0]);

		/* a fence between two encoders */
		id<MTLFence> fence = [dev newFence];
		id<MTLCommandBuffer> fc = [q commandBuffer];
		{ id<MTLBlitCommandEncoder> e = [fc blitCommandEncoder]; [e fillBuffer:a range:NSMakeRange(0, 256) value:11]; [e updateFence:fence]; [e endEncoding]; }
		{ id<MTLBlitCommandEncoder> e = [fc blitCommandEncoder]; [e waitForFence:fence]; [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:256]; [e endEncoding]; }
		[fc commit]; done(fc);
		SAY(fence && ((char *)b.contents)[100] == 11, "fence: %d", ((char *)b.contents)[100]);

		/* heaps */
		MTLHeapDescriptor *hd = [MTLHeapDescriptor new]; hd.size = 1 << 20; hd.storageMode = MTLStorageModePrivate;	/* a Mac without unified memory refuses shared heaps */
		id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
		MTLSizeAndAlign sa = [dev heapBufferSizeAndAlignWithLength:1000 options:MTLResourceStorageModePrivate];
		SAY(heap && heap.size >= 1 << 20 && heap.usedSize == 0 && sa.size >= 1000 && sa.align && !(sa.align & (sa.align - 1)), "heap of %lu, a buffer of 1000 takes %lu aligned to %lu", (unsigned long)heap.size, (unsigned long)sa.size, (unsigned long)sa.align);
		id<MTLBuffer> hb = [heap newBufferWithLength:65536 options:MTLResourceStorageModePrivate];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO]; td.storageMode = MTLStorageModePrivate;
		id<MTLTexture> ht = [heap newTextureWithDescriptor:td];
		NSUInteger used = heap.usedSize;
		SAY(hb && ht && hb.heap == heap && ht.heap == heap && used >= 65536 + 16384 && [heap maxAvailableSizeWithAlignment:256] <= heap.size - used, "heap resources: used %lu", (unsigned long)used);
		SAY([heap newBufferWithLength:2 << 20 options:MTLResourceStorageModePrivate] == nil, "a buffer larger than the heap is refused");
		id<MTLBuffer> back = SHARED(65536);
		id<MTLCommandBuffer> hc = [q commandBuffer]; fill(hc, hb, 5);
		{ id<MTLBlitCommandEncoder> e = [hc blitCommandEncoder]; [e copyFromBuffer:hb sourceOffset:0 toBuffer:back destinationOffset:0 size:65536]; [e endEncoding]; }
		[hc commit]; done(hc);
		SAY(((char *)back.contents)[65535] == 5, "a heap buffer is filled: %d", ((char *)back.contents)[65535]);
		[hb makeAliasable];
		SAY([hb isAliasable] && heap.usedSize < used, "makeAliasable: used %lu", (unsigned long)heap.usedSize);

		/* views: one slice of an array, a part of the mip chain, a swizzle */
		MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:YES];
		ad.textureType = MTLTextureType2DArray; ad.arrayLength = 2; ad.storageMode = MTLStorageModeShared; ad.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
		id<MTLTexture> arr = [dev newTextureWithDescriptor:ad];
		uint32_t px[16]; for (int i = 0; i < 16; i++) px[i] = 0xff000000u | i;
		[arr replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:1 slice:1 withBytes:px bytesPerRow:8 bytesPerImage:16];
		id<MTLTexture> v = [arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D levels:NSMakeRange(1, 1) slices:NSMakeRange(1, 1)];
		uint32_t got[4] = { 0 }; [v getBytes:got bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0];
		SAY(v.width == 2 && v.height == 2 && v.textureType == MTLTextureType2D && v.parentTexture == arr && v.parentRelativeLevel == 1 && v.parentRelativeSlice == 1 && got[3] == (0xff000000u | 3),
		    "view of level 1, slice 1: %lux%lu, texel %08x", (unsigned long)v.width, (unsigned long)v.height, got[3]);
		MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
		sd.storageMode = MTLStorageModeShared; sd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
		id<MTLTexture> one = [dev newTextureWithDescriptor:sd];
		uint32_t red = 0xff0000ffu; [one replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&red bytesPerRow:4];
		MTLTextureSwizzleChannels swap = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen, MTLTextureSwizzleRed, MTLTextureSwizzleOne);
		id<MTLTexture> sv = [one newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1) swizzle:swap];
		NSError *e = nil;
		id<MTLComputePipelineState> rd = [dev newComputePipelineStateWithFunction:t_fn(dev, fns, N, "", "readone") error:&e];
		id<MTLBuffer> out = SHARED(64);
		id<MTLCommandBuffer> vc = [q commandBuffer];
		{ id<MTLComputeCommandEncoder> c = [vc computeCommandEncoder]; [c setComputePipelineState:rd]; [c setTexture:sv atIndex:0]; [c setBuffer:out offset:0 atIndex:0]; [c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; [c endEncoding]; }
		[vc commit]; done(vc);
		{ const float *f = out.contents; SAY(f[0] == 0 && f[2] == 1 && f[3] == 1 && sv.swizzle.red == MTLTextureSwizzleBlue, "swizzled view reads %g %g %g %g", f[0], f[1], f[2], f[3]); }

		/* macOS 26: the same views from an MTLTextureViewDescriptor */
		Class vdc = NSClassFromString(@"MTLTextureViewDescriptor");
		if (vdc) {
			id vd = [vdc new];
			[vd setValue:@(MTLPixelFormatRGBA8Unorm) forKey:@"pixelFormat"]; [vd setValue:@(MTLTextureType2D) forKey:@"textureType"];
			[vd setValue:[NSValue valueWithRange:NSMakeRange(1, 1)] forKey:@"levelRange"]; [vd setValue:[NSValue valueWithRange:NSMakeRange(1, 1)] forKey:@"sliceRange"];
			SEL nv = NSSelectorFromString(@"newTextureViewWithDescriptor:");
			id<MTLTexture> dv = ((id (*)(id, SEL, id))objc_msgSend)(arr, nv, vd);
			uint32_t g2[4] = { 0 }; [dv getBytes:g2 bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0];
			SAY(dv.width == 2 && dv.textureType == MTLTextureType2D && dv.parentRelativeLevel == 1 && dv.parentRelativeSlice == 1 && g2[3] == (0xff000000u | 3),
			    "descriptor view: %lux%lu, texel %08x, swizzle %lu %lu %lu %lu", (unsigned long)dv.width, (unsigned long)dv.height, g2[3], (unsigned long)dv.swizzle.red, (unsigned long)dv.swizzle.green, (unsigned long)dv.swizzle.blue, (unsigned long)dv.swizzle.alpha);
		}

		/* the device's no-copy linear texture (what QuartzCore and RenderBox reference) */
		size_t page = (size_t)getpagesize(), len = 16384 > page ? 16384 : page;
		void *mem = NULL; posix_memalign(&mem, page, len); memset(mem, 0, len);
		((uint32_t *)mem)[65] = 0xff112233u;	/* pixel 1,1 of rows of 64 pixels */
		MTLTextureDescriptor *nd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
		nd.storageMode = MTLStorageModeShared; nd.resourceOptions = MTLResourceStorageModeShared; nd.usage = MTLTextureUsageShaderRead;
		SEL sel = NSSelectorFromString(@"newTextureWithBytesNoCopy:length:descriptor:deallocator:");
		id<MTLTexture> nc = [(id)dev respondsToSelector:sel] ? ((id (*)(id, SEL, void *, NSUInteger, id, id))objc_msgSend)(dev, sel, mem, 16384, nd, nil) : nil;
		uint32_t p11 = 0; if (nc) [nc getBytes:&p11 bytesPerRow:4 fromRegion:MTLRegionMake2D(1, 1, 1, 1) mipmapLevel:0];
		printf("objects: no-copy texture from the device (SPI): %s, pixel %08x\n", nc ? "made" : "nil", p11);
		/* how the rows are laid: the same 64 x 64 pixels over twice the length, with a mark at pixel 1,1 of rows of 256 bytes and another of rows of 512 */
		{ void *m2 = NULL; posix_memalign(&m2, page, 2 * len); memset(m2, 0, 2 * len); ((uint32_t *)m2)[65] = 0xff000100u; ((uint32_t *)m2)[129] = 0xff000200u;
		  id<MTLTexture> t2 = [(id)dev respondsToSelector:sel] ? ((id (*)(id, SEL, void *, NSUInteger, id, id))objc_msgSend)(dev, sel, m2, 32768, nd, nil) : nil;
		  uint32_t q = 0; if (t2) [t2 getBytes:&q bytesPerRow:4 fromRegion:MTLRegionMake2D(1, 1, 1, 1) mipmapLevel:0];
		  printf("objects: no-copy texture of 64 x 64 over 32768 bytes: %s, pixel 1,1 %08x (%s)\n", t2 ? "made" : "nil", q, q == 0xff000100u ? "rows of width x 4" : q == 0xff000200u ? "rows of length / height" : "other"); }

		/* and with a width that no alignment divides: 63 pixels of 4 bytes; a mark per candidate row size at pixel 0,1 */
		{ void *m3 = NULL; posix_memalign(&m3, page, 2 * len); memset(m3, 0, 2 * len); ((uint32_t *)m3)[63] = 0xff000001u; ((uint32_t *)m3)[64] = 0xff000002u; ((uint32_t *)m3)[128] = 0xff000003u;
		  MTLTextureDescriptor *od = [nd copy]; od.width = 63; od.height = 8;
		  id<MTLTexture> t3 = [(id)dev respondsToSelector:sel] ? ((id (*)(id, SEL, void *, NSUInteger, id, id))objc_msgSend)(dev, sel, m3, 32768, od, nil) : nil;
		  uint32_t q = 0; if (t3) [t3 getBytes:&q bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 1, 1, 1) mipmapLevel:0];
		  printf("objects: no-copy texture 63 wide: %s, pixel 0,1 %08x (%s); linear alignment %lu\n", t3 ? "made" : "nil", q, q == 0xff000001u ? "rows of 252" : q == 0xff000002u ? "rows of 256" : q == 0xff000003u ? "rows of 512" : "other",
		         (unsigned long)[dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm]); }
		id<MTLLibrary> src = [dev newLibraryWithSource:@"kernel void k() {}" options:nil error:&e];
		printf("objects: newLibraryWithSource: %s\n", src ? "a library" : e.localizedDescription.UTF8String);
		printf("objects: %s\n", bad ? "FAILED" : "PASS");
		return bad ? 1 : 0;
	}
}
