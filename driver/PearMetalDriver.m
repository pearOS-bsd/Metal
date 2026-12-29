/* PearMetalDriver: the Metal driver bundle of pearOS.  Apple's Metal.framework finds it through the IOAccelerator node of the registry (properties MetalPluginName =
 * PearMetalDriver, MetalPluginClassName = PearMTLDevice), loads it from /System/Library/Extensions and makes the device: [[PearMTLDevice alloc] initWithAcceleratorPort:].
 * Built without ARC: the base classes of Apple's Metal were written for an accelerator and their dealloc must not run on an object that never got one.
 * Status: the class is instantiated by the real Metal; the device answers a first set of queries; everything else is traced (see `trace`) to learn what Metal asks next. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <IOKit/IOKitLib.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>
#include <errno.h>
#include <mach/mach_time.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/time.h>
#include <sys/sysctl.h>
#include "pmw.h"

extern void instrumentObjcMessageSends(BOOL);
static void say(const char *s) { write(2, s, strlen(s)); }
static void trace(const char *what, SEL sel) { char b[240]; snprintf(b, sizeof b, "PearMetalDriver: %s %s\n", what, sel ? sel_getName(sel) : ""); say(b); }

/* ---- the Vulkan helper (pmw.h): one connection per process, a reader thread that hands every reply to the request with its seq ---- */
typedef void (^pmw_done)(uint32_t status, NSData *answer);
static int pmw_fd = -1;
static pthread_mutex_t pmw_mx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pmw_cv = PTHREAD_COND_INITIALIZER;
static uint64_t pmw_seq;
static int pmw_dead;				/* the helper closed the connection: every handle it gave is gone, the requests fail from then on */
static NSMutableDictionary *pmw_waiting;		/* seq -> pmw_done (asynchronous requests) or a NSMutableArray slot (synchronous ones) */

static int pmw_read_all(int fd, void *p, size_t n) { size_t got = 0; while (got < n) { ssize_t k = read(fd, (char *)p + got, n - got); if (k <= 0) return -1; got += (size_t)k; } return 0; }
static int pmw_write_all(int fd, const void *p, size_t n) { size_t done = 0; while (done < n) { ssize_t k = write(fd, (const char *)p + done, n - done); if (k < 0 && errno == EINTR) continue; if (k <= 0) return -1; done += (size_t)k; } return 0; }
static void *pmw_reader(void *arg)
{
	(void)arg;
	for (;;) {
		pmw_rep rp; if (pmw_read_all(pmw_fd, &rp, sizeof rp)) break;
		NSMutableData *ans = [[NSMutableData alloc] initWithLength:rp.len];
		if (rp.len && pmw_read_all(pmw_fd, ans.mutableBytes, rp.len)) { [ans release]; break; }
		pthread_mutex_lock(&pmw_mx);
		id w = [[pmw_waiting objectForKey:@(rp.seq)] retain]; [pmw_waiting removeObjectForKey:@(rp.seq)];
		if ([w isKindOfClass:[NSMutableArray class]]) { [(NSMutableArray *)w addObject:@(rp.status)]; [(NSMutableArray *)w addObject:ans]; pthread_cond_broadcast(&pmw_cv); }
		pthread_mutex_unlock(&pmw_mx);
		if (w && ![w isKindOfClass:[NSMutableArray class]]) ((pmw_done)w)(rp.status, ans);
		[w release]; [ans release];
	}
	say("PearMetalDriver: the Vulkan helper went away\n");
	/* whoever waits for an answer gets an error instead of waiting for ever (the helper died, or the program would hang in its first draw) */
	pthread_mutex_lock(&pmw_mx);
	pmw_dead = 1;
	NSArray *left = [pmw_waiting.allValues retain]; [pmw_waiting removeAllObjects];
	for (id w in left) if ([w isKindOfClass:[NSMutableArray class]]) { [(NSMutableArray *)w addObject:@2]; [(NSMutableArray *)w addObject:[NSData data]]; }
	pthread_cond_broadcast(&pmw_cv);
	pthread_mutex_unlock(&pmw_mx);
	for (id w in left) if (![w isKindOfClass:[NSMutableArray class]]) ((pmw_done)w)(2, nil);
	[left release];
	return NULL;
}
static int pmw_connect(void)
{
	if (pmw_fd >= 0) return 0;
	const char *path = getenv("PEAR_METAL_SOCKET") ? getenv("PEAR_METAL_SOCKET") : PMW_SOCKET;
	struct sockaddr_un a; memset(&a, 0, sizeof a); a.sun_family = AF_UNIX; strncpy(a.sun_path, path, sizeof a.sun_path - 1);
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0 || connect(fd, (struct sockaddr *)&a, sizeof a) != 0) { if (fd >= 0) close(fd); char b[200]; snprintf(b, sizeof b, "PearMetalDriver: no Vulkan helper at %s\n", path); say(b); return -1; }
	int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);	/* a dead helper must not kill the program with SIGPIPE */
	pmw_fd = fd; pmw_waiting = [[NSMutableDictionary alloc] init];
	pthread_t t; pthread_create(&t, NULL, pmw_reader, NULL); pthread_detach(t);
	return 0;
}
/* sends a request; with done == nil waits for the reply (status returned, the answer in *answer, autoreleased) */
static uint32_t pmw_send(uint32_t op, const void *body, size_t len, NSData **answer, pmw_done done)
{
	pthread_mutex_lock(&pmw_mx);
	if (pmw_dead || pmw_connect() != 0) { pthread_mutex_unlock(&pmw_mx); if (done) done(2, nil); return 2; }
	pmw_hdr h = { op, (uint32_t)len, ++pmw_seq };
	NSMutableArray *slot = done ? nil : [NSMutableArray array];
	[pmw_waiting setObject:(done ? (id)[[done copy] autorelease] : (id)slot) forKey:@(h.seq)];
	if (pmw_write_all(pmw_fd, &h, sizeof h) || (len && pmw_write_all(pmw_fd, body, len))) shutdown(pmw_fd, SHUT_RDWR);	/* the reader sees the end and fails everything that waits, this request too */
	if (done) { pthread_mutex_unlock(&pmw_mx); return 0; }
	while (slot.count < 2) pthread_cond_wait(&pmw_cv, &pmw_mx);
	uint32_t st = [slot[0] unsignedIntValue]; if (answer) *answer = slot[1];
	pthread_mutex_unlock(&pmw_mx);
	if (st) { NSData *a = slot[1]; char b[300]; snprintf(b, sizeof b, "PearMetalDriver: request %u failed: %.*s\n", op, (int)MIN(a.length, (NSUInteger)250), (const char *)a.bytes); say(b); }
	return st;
}
static uint64_t pmw_u64(NSData *d, size_t off) { uint64_t v = 0; if (d.length >= off + 8) memcpy(&v, (const char *)d.bytes + off, 8); return v; }
static uint32_t pmw_u32(NSData *d, size_t off) { uint32_t v = 0; if (d.length >= off + 4) memcpy(&v, (const char *)d.bytes + off, 4); return v; }
static void pmw_release(uint64_t h) { if (h && pmw_fd >= 0) pmw_send(PMW_RELEASE, &h, 8, NULL, ^(uint32_t st, NSData *a) { (void)st; (void)a; }); }
static NSError *pmw_library_error(NSInteger code, NSString *text) { return [NSError errorWithDomain:@"MTLLibraryErrorDomain" code:code userInfo:@{ NSLocalizedDescriptionKey: text ? text : @"" }]; }
NSString *pear_compute_key(id d); NSString *pear_render_key(id d); NSError *pear_archive_miss(id desc, MTLPipelineOption o, NSString *key);
static NSError *pmw_error(NSString *what, NSData *a) { return [NSError errorWithDomain:@"MTLLibraryErrorDomain" code:3 userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", what, a ? [[[NSString alloc] initWithData:a encoding:NSUTF8StringEncoding] autorelease] : @"no Vulkan helper"] }]; }

/* Apple's classes in Metal.framework, found at run time (the bundle is linked with -undefined dynamic_lookup) */
@interface MTLIOAccelDevice : NSObject
@end

@interface PearMTLCommandQueue : NSObject <MTLCommandQueue>
{ @public id<MTLDevice> _device; NSString *_label; unsigned int _prio, _bgprio; dispatch_queue_t _submit; BOOL _ordered; }
- (instancetype)initWithDevice:(id<MTLDevice>)d;
@end

/* MTLDynamicLibrary: a library of type dynamic that was made into one (newDynamicLibrary:error:), or read from a file written by serializeToURL:error:.  It lives in the helper
 * (metal2vulkan-runtime's DynamicLibrary); a pipeline links it by its handle. */
@interface PearMTLDynamicLibrary : NSObject <MTLDynamicLibrary>
{ @public id<MTLDevice> _device; NSString *_label, *_installName; uint64_t _h; }
@end
@implementation PearMTLDynamicLibrary
- (void)dealloc { pmw_release(_h); [_label release]; [_installName release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (NSString *)installName { return _installName; }
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)e
{
	NSMutableData *q = [NSMutableData dataWithBytes:&_h length:8]; const char *p = [url.path UTF8String]; [q appendBytes:p length:strlen(p) + 1];
	NSData *a = nil;
	if (pmw_send(PMW_DYNLIB_SERIALIZE, q.bytes, q.length, &a, nil) != 0) { if (e) *e = pmw_library_error(3, a ? [[[NSString alloc] initWithData:a encoding:NSUTF8StringEncoding] autorelease] : @"no Vulkan helper"); return NO; }
	return YES;
}
@end
/* the dynamic libraries a pipeline stage links: those its library was compiled against, then the preloaded ones (ours only) */
static NSArray *pear_dylibs(NSArray *a, NSArray *b)
{
	NSMutableArray *r = [NSMutableArray array];
	for (NSArray *l in @[ a ?: @[], b ?: @[] ]) for (id x in l) if ([x isKindOfClass:[PearMTLDynamicLibrary class]]) [r addObject:x];
	return r;
}
static void pear_append_dylibs(NSMutableData *q, NSArray *l)
{
	uint32_t n = (uint32_t)l.count; [q appendBytes:&n length:4];
	for (PearMTLDynamicLibrary *d in l) [q appendBytes:&d->_h length:8];
}

@interface PearMTLDevice : MTLIOAccelDevice <MTLDevice>
{ unsigned _acc; }
@end


/* ---- resources: plain memory.  A GPU resource of this device is host memory; the Vulkan helper will map or copy it when a command buffer that uses it runs. ---- */

static size_t pear_bytes_per_pixel(MTLPixelFormat f)
{
	switch (f) {
	case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Unorm_sRGB: case MTLPixelFormatR8Snorm: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: case MTLPixelFormatStencil8: return 1;
	case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint: case MTLPixelFormatR16Float: case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Unorm_sRGB: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint: case MTLPixelFormatDepth16Unorm: return 2;
	case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatRGBA8Snorm: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint: case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
	case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB9E5Float: case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm: case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
	case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatR32Float: case MTLPixelFormatDepth32Float: case MTLPixelFormatBGR10A2Unorm: return 4;
	case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm: case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float: case MTLPixelFormatDepth32Float_Stencil8: return 8;
	case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatRGBA32Float: return 16;
	default: return 4;	/* compressed and the formats of other GPUs: 4 bytes a pixel is enough as a size for now */
	}
}

/* bytes of the buffers and textures of this process that are alive: -[MTLDevice currentAllocatedSize] */
static volatile long pear_allocated;

/* the pages of the live no-copy buffers: a second remap over them would pull the memory from under the first */
static pthread_mutex_t pear_ranges_mx = PTHREAD_MUTEX_INITIALIZER;
static struct { uintptr_t at; size_t len; } pear_ranges[1024];
static int pear_range_take(void *at, size_t len)
{
	int free_slot = -1; uintptr_t a = (uintptr_t)at;
	pthread_mutex_lock(&pear_ranges_mx);
	for (int i = 0; i < 1024; i++) {
		if (!pear_ranges[i].len) { if (free_slot < 0) free_slot = i; }
		else if (a < pear_ranges[i].at + pear_ranges[i].len && pear_ranges[i].at < a + len) { pthread_mutex_unlock(&pear_ranges_mx); return 0; }
	}
	if (free_slot >= 0) { pear_ranges[free_slot].at = a; pear_ranges[free_slot].len = len; }
	pthread_mutex_unlock(&pear_ranges_mx);
	return free_slot >= 0;
}
static void pear_range_drop(void *at)
{
	pthread_mutex_lock(&pear_ranges_mx);
	for (int i = 0; i < 1024; i++) if (pear_ranges[i].len && pear_ranges[i].at == (uintptr_t)at) pear_ranges[i].len = 0;
	pthread_mutex_unlock(&pear_ranges_mx);
}

/* a fresh name for a shared memory object */
static void pear_shm_name(char *name, size_t n) { static int k; snprintf(name, n, "/pearmtl.%d.%d", getpid(), __sync_add_and_fetch(&k, 1)); }

@interface PearMTLBuffer : NSObject <MTLBuffer>
{ @public id<MTLDevice> _device; NSString *_label; void *_mem; NSUInteger _length; MTLResourceOptions _options; BOOL _owned; void (^_dealloc)(void *, NSUInteger); uint64_t _h, _gpu; size_t _maplen, _remapped, _counted; id _heap; NSUInteger _heapBytes, _heapOffset; BOOL _aliasable; }
@end

@interface NSObject (PearHeapAccount)
- (void)pear_give:(NSUInteger)n;
@end
@interface NSObject (PearEventWait)
- (void)pear_waitFor:(uint64_t)v;
- (void)setSignaledValue:(uint64_t)v;
@end

@implementation PearMTLBuffer
- (void)dealloc
{
	if (_counted) __sync_fetch_and_sub(&pear_allocated, (long)_counted);
	pmw_release(_h);
	if (_heap) { if (!_aliasable) [_heap pear_give:_heapBytes]; [_heap release]; }
	if (_remapped) {
		void *copy = malloc(_remapped);
		if (copy) { memcpy(copy, _mem, _remapped); if (mmap(_mem, _remapped, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) == _mem) memcpy(_mem, copy, _remapped); free(copy); }
		pear_range_drop(_mem);
	}
	if (_dealloc) _dealloc(_mem, _length); else if (_maplen) munmap(_mem, _maplen); else if (_owned) free(_mem);
	[_dealloc release]; [_label release]; [super dealloc];
}
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (void *)contents { return _mem; }
- (NSUInteger)length { return _length; }
- (NSUInteger)allocatedSize { return _length; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_options >> 4) & 0xf); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)(_options & 0xf); }
- (MTLHazardTrackingMode)hazardTrackingMode { return (MTLHazardTrackingMode)((_options >> 8) & 0x3); }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)st { return MTLPurgeableStateNonVolatile; }
- (id<MTLHeap>)heap { return _heap; }
- (NSUInteger)heapOffset { return _heapOffset; }
- (void)makeAliasable { if (_heap && !_aliasable) { _aliasable = YES; [_heap pear_give:_heapBytes]; } }
- (BOOL)isAliasable { return _aliasable; }
- (void)didModifyRange:(NSRange)r {}
- (void)addDebugMarker:(NSString *)m range:(NSRange)r {}
- (void)removeAllDebugMarkers {}
- (uint64_t)gpuAddress { return _gpu ? _gpu : (uint64_t)(uintptr_t)_mem; }
- (id)remoteStorageBuffer { return nil; }
@end

@interface PearMTLTexture : NSObject <MTLTexture>
{ @public id<MTLDevice> _device; NSString *_label; void *_mem; size_t _size; MTLTextureDescriptor *_desc; uint64_t _h; IOSurfaceRef _surface; NSUInteger _plane; size_t _counted; uint64_t _rid; id _parent, _buffer, _heap; NSUInteger _level0, _slice0, _bufferOffset, _bufferRow, _heapBytes, _heapOffset; uint8_t _swizzle[4]; BOOL _aliasable; }
@end

@implementation PearMTLBuffer (PearTextureOver)
/* a texture over the buffer's memory (RenderBox's glyph and path data): the helper's texture over its buffer */
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)off bytesPerRow:(NSUInteger)bpr
{
	if (!_h) return nil;
	pmw_texture_desc td = { (uint32_t)d.textureType, (uint32_t)d.pixelFormat, (uint32_t)d.usage, (uint32_t)d.storageMode, d.width, d.height, d.depth, d.mipmapLevelCount, d.sampleCount, d.arrayLength, (uint64_t)d.resourceOptions };
	uint64_t w3[3] = { _h, off, bpr }; NSMutableData *q = [NSMutableData dataWithBytes:w3 length:24]; [q appendBytes:&td length:sizeof td]; NSData *a = nil;
	if (pmw_send(PMW_BUFFER_TEXTURE, q.bytes, q.length, &a, nil) != 0) return nil;
	PearMTLTexture *t = [[PearMTLTexture alloc] init]; t->_device = _device; t->_desc = [d copy]; t->_h = pmw_u64(a, 0); t->_size = bpr * d.height; t->_rid = pmw_u64(a, 8); t->_buffer = [self retain]; t->_bufferOffset = off; t->_bufferRow = bpr;
	return t;
}
@end

@implementation PearMTLTexture
- (instancetype)init { self = [super init]; _swizzle[0] = 2; _swizzle[1] = 3; _swizzle[2] = 4; _swizzle[3] = 5; /* MTLTextureSwizzle red, green, blue, alpha */ return self; }
/* a view of the texture with another pixel format (the helper's Vulkan image view of the same image) */
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f
{
	if (!_h) return nil;
	struct { uint64_t h; uint32_t f; } __attribute__((packed)) q = { _h, (uint32_t)f }; NSData *a = nil;
	if (pmw_send(PMW_TEXTURE_VIEW, &q, sizeof q, &a, nil) != 0) return nil;
	PearMTLTexture *t = [[PearMTLTexture alloc] init]; t->_device = _device; t->_desc = [_desc copy]; t->_desc.pixelFormat = f; t->_h = pmw_u64(a, 0); t->_size = _size; t->_rid = pmw_u64(a, 8); t->_parent = [self retain];
	return t;
}
- (void)dealloc { if (_counted) __sync_fetch_and_sub(&pear_allocated, (long)_counted); pmw_release(_h); free(_mem); if (_surface) CFRelease(_surface); if (_heap) { if (!_aliasable) [_heap pear_give:_heapBytes]; [_heap release]; } [_parent release]; [_buffer release]; [_desc release]; [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (MTLTextureType)textureType { return _desc.textureType; }
- (MTLPixelFormat)pixelFormat { return _desc.pixelFormat; }
- (NSUInteger)width { return _desc.width; }
- (NSUInteger)height { return _desc.height; }
- (NSUInteger)depth { return _desc.depth; }
- (NSUInteger)mipmapLevelCount { return _desc.mipmapLevelCount; }
- (NSUInteger)sampleCount { return _desc.sampleCount; }
- (NSUInteger)arrayLength { return _desc.arrayLength; }
- (MTLTextureUsage)usage { return _desc.usage; }
- (MTLResourceOptions)resourceOptions { return _desc.resourceOptions; }
- (MTLStorageMode)storageMode { return _desc.storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _desc.cpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _desc.hazardTrackingMode; }
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)allowGPUOptimizedContents { return YES; }
- (NSUInteger)allocatedSize { return _size; }
- (id<MTLTexture>)parentTexture { return [_parent isKindOfClass:[PearMTLTexture class]] ? _parent : nil; }
- (NSUInteger)parentRelativeLevel { return _level0; }
- (NSUInteger)parentRelativeSlice { return _slice0; }
- (id<MTLBuffer>)buffer { return _buffer; }
- (NSUInteger)bufferOffset { return _bufferOffset; }
- (NSUInteger)bufferBytesPerRow { return _bufferRow; }
- (IOSurfaceRef)iosurface { return _surface; }
- (NSUInteger)iosurfacePlane { return _plane; }
- (BOOL)isShareable { return NO; }
- (BOOL)isSparse { return NO; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)st { return MTLPurgeableStateNonVolatile; }
- (id<MTLHeap>)heap { return _heap; }
- (NSUInteger)heapOffset { return _heapOffset; }
- (void)makeAliasable { if (_heap && !_aliasable) { _aliasable = YES; [_heap pear_give:_heapBytes]; } }
- (BOOL)isAliasable { return _aliasable; }
- (void)pear_io:(uint32_t)op bytes:(void *)p bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi region:(MTLRegion)r level:(NSUInteger)lvl slice:(NSUInteger)sl
{
	NSUInteger d = r.size.depth ? r.size.depth : 1, n = bpi ? bpi * d : bpr * r.size.height;
	NSMutableData *q = [NSMutableData dataWithBytes:&_h length:8];
	uint64_t reg[6] = { r.origin.x, r.origin.y, r.origin.z, r.size.width, r.size.height, d }; uint32_t ls[2] = { (uint32_t)lvl, (uint32_t)sl }; uint64_t rows[2] = { bpr, bpi };
	[q appendBytes:reg length:48]; [q appendBytes:ls length:8]; [q appendBytes:rows length:16];
	if (op == PMW_TEXTURE_REPLACE) { [q appendBytes:p length:n]; pmw_send(op, q.bytes, q.length, NULL, nil); return; }
	NSData *a = nil; if (pmw_send(op, q.bytes, q.length, &a, nil) == 0) memcpy(p, a.bytes, MIN(n, a.length));
}
- (void)getBytes:(void *)dst bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)lvl slice:(NSUInteger)sl
{ if (_h) [self pear_io:PMW_TEXTURE_GET bytes:dst bytesPerRow:bpr bytesPerImage:bpi region:r level:lvl slice:sl]; }
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)lvl slice:(NSUInteger)sl withBytes:(const void *)src bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi
{ if (_h) [self pear_io:PMW_TEXTURE_REPLACE bytes:(void *)src bytesPerRow:bpr bytesPerImage:bpi region:r level:lvl slice:sl]; }
- (void)getBytes:(void *)dst bytesPerRow:(NSUInteger)bpr fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)lvl
{
	if (_h) { [self pear_io:PMW_TEXTURE_GET bytes:dst bytesPerRow:bpr bytesPerImage:0 region:r level:lvl slice:0]; return; }
	size_t bpp = pear_bytes_per_pixel(_desc.pixelFormat), rowsize = _desc.width * bpp;
	for (NSUInteger y = 0; y < r.size.height && lvl == 0; y++)
		memcpy((char *)dst + y * bpr, (char *)_mem + (r.origin.y + y) * rowsize + r.origin.x * bpp, r.size.width * bpp);
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)lvl withBytes:(const void *)src bytesPerRow:(NSUInteger)bpr
{
	if (_h) { [self pear_io:PMW_TEXTURE_REPLACE bytes:(void *)src bytesPerRow:bpr bytesPerImage:0 region:r level:lvl slice:0]; return; }
	size_t bpp = pear_bytes_per_pixel(_desc.pixelFormat), rowsize = _desc.width * bpp;
	for (NSUInteger y = 0; y < r.size.height && lvl == 0; y++)
		memcpy((char *)_mem + (r.origin.y + y) * rowsize + r.origin.x * bpp, (const char *)src + y * bpr, r.size.width * bpp);
}
@end


/* ---- libraries, functions, pipelines: objects of the helper, named by a handle ---- */
@interface PearMTLFunction : NSObject <MTLFunction>
{ @public id<MTLDevice> _device; NSString *_name, *_label; uint64_t _h; MTLFunctionType _type; NSArray *_dylibs; /* the dynamic libraries its library was compiled against */ }
@end
@implementation PearMTLFunction
- (void)dealloc { pmw_release(_h); [_name release]; [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)name { return _name; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (MTLFunctionType)functionType { return _type; }
- (MTLPatchType)patchType { return MTLPatchTypeNone; }
- (NSInteger)patchControlPointCount { return -1; }
- (NSArray *)vertexAttributes { return @[]; }
- (NSArray *)stageInputAttributes { return @[]; }
- (NSDictionary *)functionConstantsDictionary { return @{}; }
- (MTLFunctionOptions)options { return MTLFunctionOptionNone; }
@end

@interface PearMTLLibrary : NSObject <MTLLibrary>
{ @public id<MTLDevice> _device; NSString *_label, *_installName; NSArray<NSString *> *_names; NSArray *_dylibs; MTLLibraryType _libType; uint64_t _h; }
@end
@implementation PearMTLLibrary
- (void)dealloc { pmw_release(_h); [_names release]; [_label release]; [_installName release]; [_dylibs release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (NSArray<NSString *> *)functionNames { return _names; }
- (MTLLibraryType)type { return _libType; }
- (NSString *)installName { return _installName; }
/* the bytes of a value of a MTLDataType (scalars and vectors of 2, 3, 4: packed) */
static size_t pear_datatype_size(NSUInteger t)
{
	static const struct { unsigned lo, hi, scalar; } r[] = { { 3, 6, 4 } /* float */, { 16, 19, 2 } /* half */, { 29, 32, 4 } /* int */, { 33, 36, 4 } /* uint */, { 37, 40, 2 } /* short */,
		{ 41, 44, 2 } /* ushort */, { 45, 48, 1 } /* char */, { 49, 52, 1 } /* uchar */, { 53, 56, 1 } /* bool */, { 81, 84, 8 } /* long */, { 85, 88, 8 } /* ulong */, { 121, 124, 2 } /* bfloat */ };
	for (size_t i = 0; i < sizeof r / sizeof *r; i++) if (t >= r[i].lo && t <= r[i].hi) return r[i].scalar * (t - r[i].lo + 1);
	return 0;
}
/* a function, with the constant values it is specialized with (nil: none).  Apple's MTLFunctionConstantValues keeps them in its private storage; its own
 * -newIndexedConstantArray / -newNamedConstantArray give MTLIndexedConstantValue / MTLNamedConstantValue objects (index or name, dataType, data), read here */
- (id<MTLFunction>)pear_functionWithName:(NSString *)name constants:(MTLFunctionConstantValues *)v specializedName:(NSString *)spname
{
	NSMutableData *q = [NSMutableData dataWithBytes:&_h length:8]; [q appendBytes:name.UTF8String length:strlen(name.UTF8String) + 1];
	SEL si = NSSelectorFromString(@"newIndexedConstantArray"), sn = NSSelectorFromString(@"newNamedConstantArray");
	if (v && [v respondsToSelector:si] && [v respondsToSelector:sn]) {
		NSArray *ia = ((id (*)(id, SEL))objc_msgSend)(v, si), *na = ((id (*)(id, SEL))objc_msgSend)(v, sn);
		uint32_t n = (uint32_t)(ia.count + na.count); [q appendBytes:&n length:4];
		for (int pass = 0; pass < 2; pass++) for (id c in pass ? na : ia) {
			uint8_t kind = (uint8_t)pass; [q appendBytes:&kind length:1];
			if (pass == 0) { uint32_t idx = (uint32_t)((NSUInteger (*)(id, SEL))objc_msgSend)(c, @selector(index)); [q appendBytes:&idx length:4]; }
			else { NSString *cn = ((id (*)(id, SEL))objc_msgSend)(c, @selector(name)); [q appendBytes:cn.UTF8String length:strlen(cn.UTF8String) + 1]; }
			NSUInteger dt = ((NSUInteger (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"dataType")); const void *bytes = ((const void *(*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"data"));
			uint32_t t32 = (uint32_t)dt, len = (uint32_t)pear_datatype_size(dt); [q appendBytes:&t32 length:4]; [q appendBytes:&len length:4]; if (len && bytes) [q appendBytes:bytes length:len];
		}
		[ia release]; [na release];
	}
	if (spname.length) {	/* MTLFunctionDescriptor.specializedName: the name the function answers and links under (RenderBox makes its custom effect function as "custom_fn" this way) */
		if (!(v && [v respondsToSelector:si])) { uint32_t z = 0; [q appendBytes:&z length:4]; }
		[q appendBytes:spname.UTF8String length:strlen(spname.UTF8String) + 1];
	}
	NSData *a = nil;
	if (pmw_send(PMW_FUNCTION_NEW, q.bytes, q.length, &a, nil) != 0) return nil;
	PearMTLFunction *f = [[PearMTLFunction alloc] init]; f->_device = _device; f->_name = [(spname.length ? spname : name) copy]; f->_h = pmw_u64(a, 0); f->_type = (MTLFunctionType)pmw_u32(a, 8); f->_dylibs = [_dylibs retain];
	return f;
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name { return [self pear_functionWithName:name constants:nil specializedName:nil]; }
- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)v error:(NSError **)e { id f = [self pear_functionWithName:name constants:v specializedName:nil]; if (!f && e) *e = pmw_error(name, nil); return f; }
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d error:(NSError **)e { id f = [self pear_functionWithName:d.name constants:d.constantValues specializedName:d.specializedName]; if (!f && e) *e = pmw_error(d.name, nil); return f; }
- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)v completionHandler:(void (^)(id<MTLFunction>, NSError *))h { NSError *e = nil; id f = [self newFunctionWithName:name constantValues:v error:&e]; h(f, e); [f release]; }
@end

@interface PearMTLComputePipelineState : NSObject <MTLComputePipelineState>
{ @public id<MTLDevice> _device; NSString *_label; uint64_t _h; NSUInteger _maxThreads, _width, _staticTG; BOOL _icb; }
@end
@implementation PearMTLComputePipelineState
- (void)dealloc { pmw_release(_h); [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return _maxThreads; }
- (NSUInteger)threadExecutionWidth { return _width; }
- (NSUInteger)staticThreadgroupMemoryLength { return _staticTG; }
- (BOOL)supportIndirectCommandBuffers { return _icb; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)d { return 0; }
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = _h; return r; }
@end

/* ---- command buffers: the commands are recorded here (pmw_cmd records) and sent whole at commit ---- */
@class PearMTLCommandBuffer;
static void pmw_rec(NSMutableData *l, uint16_t code, const void *args, size_t n) { uint16_t h[2] = { code, (uint16_t)(4 + n) }; [l appendBytes:h length:4]; if (n) [l appendBytes:args length:n]; }

@interface PearMTLCommandBuffer : NSObject <MTLCommandBuffer>
{ @public id<MTLCommandQueue> _queue; NSString *_label; NSMutableData *_list; NSMutableArray *_keep, *_completed, *_scheduled; MTLCommandBufferStatus _status; NSError *_error; uint64_t _sid; CFTimeInterval _tKernelStart, _tKernelEnd, _tGPUStart, _tGPUEnd; pthread_mutex_t _mx; pthread_cond_t _cv; NSMutableArray *_segments, *_waits; }
- (void)pear_keep:(id)o;
@end

/* RenderBox accumulates coverage in a color attachment that a later draw of the pass samples, with a barrier between: without it the helper reads the texels from before the pass (empty icons) */
static void pear_barrier(NSMutableData *l, uint32_t encoder, uint32_t scope, uint32_t after, uint32_t before) { uint32_t a[4] = { encoder, scope, after, before }; pmw_rec(l, PMWC_MEMORY_BARRIER, a, sizeof a); }

@interface PearMTLComputeCommandEncoder : NSObject <MTLComputeCommandEncoder>
{ @public PearMTLCommandBuffer *_cb; NSString *_label; id<MTLBuffer> _bound[31]; }
@end
@implementation PearMTLComputeCommandEncoder
- (void)dealloc { [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _cb.device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (MTLDispatchType)dispatchType { return MTLDispatchTypeSerial; }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)p { [_cb pear_keep:p]; uint64_t h = ((PearMTLComputePipelineState *)p)->_h; pmw_rec(_cb->_list, PMWC_SET_COMPUTE_PSO, &h, 8); }
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i { if (i < 31) _bound[i] = b; [_cb pear_keep:b]; struct { uint32_t st, idx; uint64_t h, off; } a = { 0, (uint32_t)i, b ? ((PearMTLBuffer *)b)->_h : 0, off }; pmw_rec(_cb->_list, PMWC_SET_BUFFER, &a, sizeof a); }
- (void)setBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i { if (i < 31 && _bound[i]) [self setBuffer:_bound[i] offset:off atIndex:i]; }
- (void)setBuffers:(const id<MTLBuffer> *)bs offsets:(const NSUInteger *)offs withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setBuffer:bs[k] offset:offs[k] atIndex:r.location + k]; }
- (void)setBytes:(const void *)bytes length:(NSUInteger)n atIndex:(NSUInteger)i { NSMutableData *a = [NSMutableData dataWithLength:8]; uint32_t *w = a.mutableBytes; w[0] = 0; w[1] = (uint32_t)i; [a appendBytes:bytes length:n]; pmw_rec(_cb->_list, PMWC_SET_BYTES, a.bytes, a.length); }
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i { uint32_t a[2] = { (uint32_t)i, (uint32_t)n }; pmw_rec(_cb->_list, PMWC_SET_TG_MEMORY, a, 8); }
- (void)dispatchThreads:(MTLSize)g threadsPerThreadgroup:(MTLSize)t { uint64_t a[6] = { g.width, g.height, g.depth, t.width, t.height, t.depth }; pmw_rec(_cb->_list, PMWC_DISPATCH_THREADS, a, sizeof a); }
- (void)dispatchThreadgroups:(MTLSize)g threadsPerThreadgroup:(MTLSize)t { uint64_t a[6] = { g.width, g.height, g.depth, t.width, t.height, t.depth }; pmw_rec(_cb->_list, PMWC_DISPATCH_TGROUPS, a, sizeof a); }
- (void)memoryBarrierWithScope:(MTLBarrierScope)s { pear_barrier(_cb->_list, 0, (uint32_t)s, 0, 0); }
/* one global barrier over buffers and textures: what the named resources need, and more */
- (void)memoryBarrierWithResources:(const id<MTLResource> *)r count:(NSUInteger)n { if (n) pear_barrier(_cb->_list, 0, MTLBarrierScopeBuffers | MTLBarrierScopeTextures, 0, 0); }
- (void)updateFence:(id<MTLFence>)f {}
- (void)waitForFence:(id<MTLFence>)f {}
- (void)pushDebugGroup:(NSString *)s {}
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)s {}
- (void)endEncoding { pmw_rec(_cb->_list, PMWC_END, NULL, 0); }
@end

@interface PearMTLBlitCommandEncoder : NSObject <MTLBlitCommandEncoder>
{ @public PearMTLCommandBuffer *_cb; NSString *_label; }
@end
@implementation PearMTLBlitCommandEncoder
- (void)dealloc { [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _cb.device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)d destinationOffset:(NSUInteger)dof size:(NSUInteger)n { [_cb pear_keep:s]; [_cb pear_keep:d]; uint64_t a[5] = { ((PearMTLBuffer *)s)->_h, so, ((PearMTLBuffer *)d)->_h, dof, n }; pmw_rec(_cb->_list, PMWC_COPY_BUF, a, sizeof a); }
- (void)fillBuffer:(id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v { [_cb pear_keep:b]; struct { uint64_t h, off, n; uint32_t v; } __attribute__((packed)) a = { ((PearMTLBuffer *)b)->_h, r.location, r.length, v }; pmw_rec(_cb->_list, PMWC_FILL_BUF, &a, sizeof a); }
- (void)copyFromBuffer:(id<MTLBuffer>)b sourceOffset:(NSUInteger)off sourceBytesPerRow:(NSUInteger)bpr sourceBytesPerImage:(NSUInteger)bpi sourceSize:(MTLSize)sz toTexture:(id<MTLTexture>)t destinationSlice:(NSUInteger)sl destinationLevel:(NSUInteger)lv destinationOrigin:(MTLOrigin)o
{ [_cb pear_keep:b]; [_cb pear_keep:t]; uint64_t a[14] = { ((PearMTLBuffer *)b)->_h, off, bpr, bpi, sz.width, sz.height, sz.depth, ((PearMTLTexture *)t)->_h, sl, lv, o.x, o.y, o.z }; pmw_rec(_cb->_list, PMWC_COPY_BUF_TEX, a, 13 * 8); }
- (void)copyFromTexture:(id<MTLTexture>)t sourceSlice:(NSUInteger)sl sourceLevel:(NSUInteger)lv sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)sz toBuffer:(id<MTLBuffer>)b destinationOffset:(NSUInteger)off destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi
{ [_cb pear_keep:b]; [_cb pear_keep:t]; uint64_t a[13] = { ((PearMTLTexture *)t)->_h, sl, lv, o.x, o.y, o.z, sz.width, sz.height, sz.depth, ((PearMTLBuffer *)b)->_h, off, bpr, bpi }; pmw_rec(_cb->_list, PMWC_COPY_TEX_BUF, a, sizeof a); }
- (void)copyFromTexture:(id<MTLTexture>)t sourceSlice:(NSUInteger)sl sourceLevel:(NSUInteger)lv sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)sz toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)dsl destinationLevel:(NSUInteger)dlv destinationOrigin:(MTLOrigin)dp
{ [_cb pear_keep:t]; [_cb pear_keep:d]; uint64_t a[15] = { ((PearMTLTexture *)t)->_h, sl, lv, o.x, o.y, o.z, sz.width, sz.height, sz.depth, ((PearMTLTexture *)d)->_h, dsl, dlv, dp.x, dp.y, dp.z }; pmw_rec(_cb->_list, PMWC_COPY_TEX_TEX, a, sizeof a); }
- (void)copyFromTexture:(id<MTLTexture>)t sourceSlice:(NSUInteger)sl sourceLevel:(NSUInteger)lv toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)dsl destinationLevel:(NSUInteger)dlv sliceCount:(NSUInteger)ns levelCount:(NSUInteger)nl
{
	for (NSUInteger l = 0; l < nl; l++) for (NSUInteger k = 0; k < ns; k++) {
		MTLTextureDescriptor *td = ((PearMTLTexture *)t)->_desc; NSUInteger w = td.width >> (lv + l), h = td.height >> (lv + l), z = td.depth >> (lv + l);
		[self copyFromTexture:t sourceSlice:sl + k sourceLevel:lv + l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w ? w : 1, h ? h : 1, z ? z : 1) toTexture:d destinationSlice:dsl + k destinationLevel:dlv + l destinationOrigin:MTLOriginMake(0, 0, 0)];
	}
}
- (void)copyFromTexture:(id<MTLTexture>)t toTexture:(id<MTLTexture>)d { [_cb pear_keep:t]; [_cb pear_keep:d]; uint64_t a[2] = { ((PearMTLTexture *)t)->_h, ((PearMTLTexture *)d)->_h }; pmw_rec(_cb->_list, PMWC_COPY_TEXTURE, a, sizeof a); }
- (void)generateMipmapsForTexture:(id<MTLTexture>)t { [_cb pear_keep:t]; uint64_t h = ((PearMTLTexture *)t)->_h; pmw_rec(_cb->_list, PMWC_GEN_MIPMAPS, &h, 8); }
- (void)synchronizeResource:(id<MTLResource>)r {}
- (void)synchronizeTexture:(id<MTLTexture>)t slice:(NSUInteger)s level:(NSUInteger)l {}
- (void)updateFence:(id<MTLFence>)f {}
- (void)waitForFence:(id<MTLFence>)f {}
- (void)pushDebugGroup:(NSString *)s {}
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)s {}
- (void)endEncoding { pmw_rec(_cb->_list, PMWC_END, NULL, 0); }
@end


@interface PearMTLSamplerState : NSObject <MTLSamplerState>
{ @public id<MTLDevice> _device; NSString *_label; uint64_t _h, _rid; }
@end
@implementation PearMTLSamplerState
- (void)dealloc { pmw_release(_h); [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = _rid; return r; }
@end

@interface PearMTLRenderPipelineState : NSObject <MTLRenderPipelineState>
{ @public id<MTLDevice> _device; NSString *_label; uint64_t _h; BOOL _icb; }
@end
@implementation PearMTLRenderPipelineState
- (void)dealloc { pmw_release(_h); [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return 1024; }
- (BOOL)threadgroupSizeMatchesTileSize { return NO; }
- (NSUInteger)imageblockSampleLength { return 0; }
- (BOOL)supportIndirectCommandBuffers { return _icb; }
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = _h; return r; }
@end

@interface PearMTLDepthStencilState : NSObject <MTLDepthStencilState>
{ @public id<MTLDevice> _device; NSString *_label; uint64_t _h; }
@end
@implementation PearMTLDepthStencilState
- (void)dealloc { pmw_release(_h); [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = _h; return r; }
@end

/* a face's stencil settings; nil: Metal's defaults (always, keep, every mask bit) */
static pmw_stencil pear_stencil(MTLStencilDescriptor *x)
{
	if (!x) return (pmw_stencil){ 7 /* MTLCompareFunctionAlways */, 0, 0, 0, 0xffffffffu, 0xffffffffu };
	return (pmw_stencil){ (uint32_t)x.stencilCompareFunction, (uint32_t)x.stencilFailureOperation, (uint32_t)x.depthFailureOperation, (uint32_t)x.depthStencilPassOperation, x.readMask, x.writeMask };
}

@interface PearMTLRenderCommandEncoder : NSObject <MTLRenderCommandEncoder>
{ @public PearMTLCommandBuffer *_cb; NSString *_label; MTLCullMode _cull; MTLWinding _wind; id<MTLBuffer> _bound[3][32];
  NSMutableData *_l, *_own; /* the list it writes to: the command buffer's, or its own when it is a sub-encoder of a parallel encoder (_own) */ }
@end
@implementation PearMTLRenderCommandEncoder
- (void)dealloc { [_label release]; [_own release]; [super dealloc]; }
- (id<MTLDevice>)device { return _cb.device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)p { [_cb pear_keep:p]; uint64_t h = ((PearMTLRenderPipelineState *)p)->_h; pmw_rec(_l, PMWC_SET_RENDER_PSO, &h, 8); }
- (void)pear_buffer:(id<MTLBuffer>)b offset:(NSUInteger)off index:(NSUInteger)i stage:(uint32_t)st { if (st < 3 && i < 32) _bound[st][i] = b; [_cb pear_keep:b]; struct { uint32_t st, idx; uint64_t h, off; } a = { st, (uint32_t)i, b ? ((PearMTLBuffer *)b)->_h : 0, off }; pmw_rec(_l, PMWC_SET_BUFFER, &a, sizeof a); }
- (void)pear_bytes:(const void *)p length:(NSUInteger)n index:(NSUInteger)i stage:(uint32_t)st { NSMutableData *a = [NSMutableData dataWithLength:8]; uint32_t *w = a.mutableBytes; w[0] = st; w[1] = (uint32_t)i; [a appendBytes:p length:n]; pmw_rec(_l, PMWC_SET_BYTES, a.bytes, a.length); }
- (void)pear_texture:(id<MTLTexture>)t index:(NSUInteger)i stage:(uint32_t)st { [_cb pear_keep:t]; struct { uint32_t st, idx; uint64_t h; } a = { st, (uint32_t)i, t ? ((PearMTLTexture *)t)->_h : 0 }; pmw_rec(_l, PMWC_SET_TEXTURE, &a, sizeof a); }
- (void)pear_sampler:(id<MTLSamplerState>)s index:(NSUInteger)i stage:(uint32_t)st { [_cb pear_keep:s]; struct { uint32_t st, idx; uint64_t h; } a = { st, (uint32_t)i, s ? ((PearMTLSamplerState *)s)->_h : 0 }; pmw_rec(_l, PMWC_SET_SAMPLER, &a, sizeof a); }
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [self pear_buffer:b offset:o index:i stage:1]; }
/* a new offset into the buffer already bound at the index (RenderBox sets the offset alone): the binding again, with the buffer remembered */
- (void)setVertexBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { if (i < 32 && _bound[1][i]) [self pear_buffer:_bound[1][i] offset:o index:i stage:1]; }
- (void)setFragmentBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { if (i < 32 && _bound[2][i]) [self pear_buffer:_bound[2][i] offset:o index:i stage:2]; }
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [self pear_buffer:b offset:o index:i stage:2]; }
- (void)setVertexBuffers:(const id<MTLBuffer> *)bs offsets:(const NSUInteger *)os withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_buffer:bs[k] offset:os[k] index:r.location + k stage:1]; }
- (void)setFragmentBuffers:(const id<MTLBuffer> *)bs offsets:(const NSUInteger *)os withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_buffer:bs[k] offset:os[k] index:r.location + k stage:2]; }
- (void)setVertexBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { [self pear_bytes:p length:n index:i stage:1]; }
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { [self pear_bytes:p length:n index:i stage:2]; }
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [self pear_texture:t index:i stage:1]; }
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [self pear_texture:t index:i stage:2]; }
- (void)setFragmentTextures:(const id<MTLTexture> *)ts withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_texture:ts[k] index:r.location + k stage:2]; }
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [self pear_sampler:s index:i stage:1]; }
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [self pear_sampler:s index:i stage:2]; }
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> *)ss withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_sampler:ss[k] index:r.location + k stage:2]; }
- (void)setViewport:(MTLViewport)v { double a[6] = { v.originX, v.originY, v.width, v.height, v.znear, v.zfar }; pmw_rec(_l, PMWC_SET_VIEWPORT, a, sizeof a); }
- (void)setScissorRect:(MTLScissorRect)r { uint64_t a[4] = { r.x, r.y, r.width, r.height }; pmw_rec(_l, PMWC_SET_SCISSOR, a, sizeof a); }
- (void)setCullMode:(MTLCullMode)m { _cull = m; uint32_t a[2] = { (uint32_t)_cull, (uint32_t)_wind }; pmw_rec(_l, PMWC_SET_CULL, a, 8); }
- (void)setFrontFacingWinding:(MTLWinding)w { _wind = w; uint32_t a[2] = { (uint32_t)_cull, (uint32_t)_wind }; pmw_rec(_l, PMWC_SET_CULL, a, 8); }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { uint32_t a = (uint32_t)m; pmw_rec(_l, PMWC_SET_FILL_MODE, &a, 4); }
- (void)setDepthStencilState:(id<MTLDepthStencilState>)s { [_cb pear_keep:s]; uint64_t h = s ? ((PearMTLDepthStencilState *)s)->_h : 0; pmw_rec(_l, PMWC_SET_DEPTH_STENCIL, &h, 8); }
- (void)setStencilReferenceValue:(uint32_t)v { [self setStencilFrontReferenceValue:v backReferenceValue:v]; }
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b { uint32_t a[2] = { f, b }; pmw_rec(_l, PMWC_SET_STENCIL_REF, a, 8); }
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)x { float a[4] = { r, g, b, x }; pmw_rec(_l, PMWC_SET_BLEND_COLOR, a, 16); }
- (void)setDepthBias:(float)b slopeScale:(float)s clamp:(float)c { float a[3] = { b, s, c }; pmw_rec(_l, PMWC_SET_DEPTH_BIAS, a, 12); }
- (void)setDepthClipMode:(MTLDepthClipMode)m { uint32_t a = (uint32_t)m; pmw_rec(_l, PMWC_SET_DEPTH_CLIP, &a, 4); }
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)o { struct { uint32_t m, pad; uint64_t o; } a = { (uint32_t)m, 0, o }; pmw_rec(_l, PMWC_SET_VISIBILITY, &a, sizeof a); }
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)ic baseInstance:(NSUInteger)bi { struct { uint32_t p, pad; uint64_t s, n, ic, bi; } a = { (uint32_t)p, 0, s, n, ic, bi }; pmw_rec(_l, PMWC_DRAW, &a, sizeof a); }
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)ic { [self drawPrimitives:p vertexStart:s vertexCount:n instanceCount:ic baseInstance:0]; }
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n { [self drawPrimitives:p vertexStart:s vertexCount:n instanceCount:1 baseInstance:0]; }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)ic baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi
{ [_cb pear_keep:ib]; struct { uint32_t p, t; uint64_t n, ib, o, ic; int64_t bv; uint64_t bi; } a = { (uint32_t)p, (uint32_t)t, n, ((PearMTLBuffer *)ib)->_h, o, ic, bv, bi }; pmw_rec(_l, PMWC_DRAW_INDEXED, &a, sizeof a); }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)ic { [self drawIndexedPrimitives:p indexCount:n indexType:t indexBuffer:ib indexBufferOffset:o instanceCount:ic baseVertex:0 baseInstance:0]; }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)o { [self drawIndexedPrimitives:p indexCount:n indexType:t indexBuffer:ib indexBufferOffset:o instanceCount:1 baseVertex:0 baseInstance:0]; }
- (void)memoryBarrierWithScope:(MTLBarrierScope)s afterStages:(MTLRenderStages)a beforeStages:(MTLRenderStages)b { pear_barrier(_l, 1, (uint32_t)s, (uint32_t)a, (uint32_t)b); }
- (void)memoryBarrierWithResources:(const id<MTLResource> *)r count:(NSUInteger)n afterStages:(MTLRenderStages)a beforeStages:(MTLRenderStages)b { if (n) pear_barrier(_l, 1, MTLBarrierScopeBuffers | MTLBarrierScopeTextures | MTLBarrierScopeRenderTargets, (uint32_t)a, (uint32_t)b); }
- (void)updateFence:(id<MTLFence>)f afterStages:(MTLRenderStages)s {}
- (void)waitForFence:(id<MTLFence>)f beforeStages:(MTLRenderStages)s {}
- (void)textureBarrier { pear_barrier(_l, 1, MTLBarrierScopeRenderTargets, MTLRenderStageFragment, MTLRenderStageFragment); }
- (void)pushDebugGroup:(NSString *)s {}
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)s {}
- (void)endEncoding { if (!_own) pmw_rec(_l, PMWC_END, NULL, 0); }
@end

/* a parallel render encoder: the pass is written to the command buffer when it ends (PearMTLCommandBuffer parallelRenderCommandEncoderWithDescriptor:) */
@interface PearMTLParallelRenderCommandEncoder : NSObject <MTLParallelRenderCommandEncoder>
{ @public PearMTLCommandBuffer *_cb; NSString *_label; NSData *_pass; NSMutableArray *_subs; }
@end
@implementation PearMTLParallelRenderCommandEncoder
- (void)dealloc { [_label release]; [_pass release]; [_subs release]; [super dealloc]; }
- (id<MTLDevice>)device { return _cb.device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (id<MTLRenderCommandEncoder>)renderCommandEncoder
{
	PearMTLRenderCommandEncoder *e = [[[PearMTLRenderCommandEncoder alloc] init] autorelease];
	e->_cb = _cb; e->_own = [[NSMutableData alloc] init]; e->_l = e->_own; e->_wind = MTLWindingClockwise;
	@synchronized(_subs) { [_subs addObject:e]; }
	return e;
}
/* the actions in the descriptor can be changed before the pass ends: the record of the pass has them at these offsets */
- (void)pear_store:(uint32_t)a at:(size_t)off { NSMutableData *m = [_pass mutableCopy]; if (off + 4 <= m.length) memcpy((char *)m.mutableBytes + off, &a, 4); [_pass release]; _pass = m; }
- (void)setColorStoreAction:(MTLStoreAction)a atIndex:(NSUInteger)i { if (i < 8) [self pear_store:(uint32_t)a at:offsetof(pmw_render_pass, color[i].store)]; }
- (void)setDepthStoreAction:(MTLStoreAction)a { [self pear_store:(uint32_t)a at:offsetof(pmw_render_pass, depth_store)]; }
- (void)setStencilStoreAction:(MTLStoreAction)a { [self pear_store:(uint32_t)a at:offsetof(pmw_render_pass, stencil_store)]; }
- (void)setColorStoreActionOptions:(NSUInteger)o atIndex:(NSUInteger)i {}
- (void)setDepthStoreActionOptions:(NSUInteger)o {}
- (void)setStencilStoreActionOptions:(NSUInteger)o {}
- (void)memoryBarrierWithScope:(MTLBarrierScope)s afterStages:(MTLRenderStages)a beforeStages:(MTLRenderStages)b {}
- (void)pushDebugGroup:(NSString *)s {}
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)s {}
- (void)endEncoding
{
	NSMutableData *l = _cb->_list;
	pmw_rec(l, PMWC_RENDER_BEGIN, (void *)_pass.bytes, _pass.length);
	for (PearMTLRenderCommandEncoder *e in _subs) [l appendData:e->_own];
	pmw_rec(l, PMWC_END, NULL, 0);
}
@end

/* PEAR_METAL_CBTRACE=1: every 5 s, how many command buffers were committed, answered by the helper, finished (handlers run) and how many drawables were presented */
static volatile long cbt_commit, cbt_answer, cbt_finish, cbt_present;
static void *cbt_thread(void *a) { (void)a; for (;;) { sleep(5); char b[200]; snprintf(b, sizeof b, "PearMetalDriver: command buffers committed %ld answered %ld finished %ld, drawables presented %ld\n", cbt_commit, cbt_answer, cbt_finish, cbt_present); say(b); } return NULL; }
static void cbt_start(void) { static dispatch_once_t once; if (getenv("PEAR_METAL_CBTRACE")) dispatch_once(&once, ^{ pthread_t t; pthread_create(&t, NULL, cbt_thread, NULL); pthread_detach(t); }); }
static char pear_completion_key;
static dispatch_queue_t pear_completion_queue(void)
{
	static dispatch_queue_t q; static dispatch_once_t once;
	dispatch_once(&once, ^{ q = dispatch_queue_create("com.pearos.metal.completion", DISPATCH_QUEUE_SERIAL); dispatch_queue_set_specific(q, &pear_completion_key, q, NULL); });
	return q;
}

/* A present made from a scheduled handler.  Apple's samples (and Chess) present with `[cb addScheduledHandler:^{ [drawable present]; }]`: on the Mac the display then waits for
 * the GPU's writes through the drawable's fences.  Here nothing tells the window server when the helper's work ends (see -presentDrawable: below), so such a present put the
 * drawable's half-drawn surface on screen once and never again (CAImageQueue: one insert, then nothing; a black window).  While the scheduled handlers of a command buffer
 * run, -[CAMetalDrawable present], -presentAtTime: and -presentAfterMinimumDuration: are held back until the buffer completes, as -presentDrawable: does. */
static __thread id t_sched_cb;				/* the PearMTLCommandBuffer whose scheduled handlers are running on this thread */
static IMP pear_o_present, pear_o_present_at, pear_o_present_after;
static void pear_h_present(id d, SEL c)
{
	id cb = t_sched_cb;
	if (!cb) { ((void (*)(id, SEL))pear_o_present)(d, c); return; }
	id dr = [d retain]; [(id<MTLCommandBuffer>)cb addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; ((void (*)(id, SEL))pear_o_present)(dr, c); __sync_fetch_and_add(&cbt_present, 1); [dr release]; }];
}
static void pear_h_present_at(id d, SEL c, CFTimeInterval t)
{
	id cb = t_sched_cb;
	if (!cb) { ((void (*)(id, SEL, CFTimeInterval))pear_o_present_at)(d, c, t); return; }
	id dr = [d retain]; [(id<MTLCommandBuffer>)cb addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; ((void (*)(id, SEL, CFTimeInterval))pear_o_present_at)(dr, c, t); [dr release]; }];
}
static void pear_h_present_after(id d, SEL c, CFTimeInterval t)
{
	id cb = t_sched_cb;
	if (!cb) { ((void (*)(id, SEL, CFTimeInterval))pear_o_present_after)(d, c, t); return; }
	id dr = [d retain]; [(id<MTLCommandBuffer>)cb addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; ((void (*)(id, SEL, CFTimeInterval))pear_o_present_after)(dr, c, t); [dr release]; }];
}
static void pear_hook_present(void)
{
	static BOOL done;
	if (done) return;
	Class k = objc_getClass("CAMetalDrawable");	/* QuartzCore's drawable class: not there until a CAMetalLayer exists */
	if (!k) return;
	done = YES;
	Method m = class_getInstanceMethod(k, @selector(present)); if (m) pear_o_present = method_setImplementation(m, (IMP)pear_h_present);
	m = class_getInstanceMethod(k, @selector(presentAtTime:)); if (m) pear_o_present_at = method_setImplementation(m, (IMP)pear_h_present_at);
	m = class_getInstanceMethod(k, @selector(presentAfterMinimumDuration:)); if (m) pear_o_present_after = method_setImplementation(m, (IMP)pear_h_present_after);
	if (!pear_o_present) done = NO;
}

/* PEAR_METAL_DUMP=DIR: a diagnostic: when a command buffer finishes, every IOSurface it referred to is written to DIR/surface-ID-WxH-fmtF-bprB.raw (the raw bytes of the
 * surface), so that what the GPU drew can be looked at without the window server */
static void pear_dump_surfaces(NSArray *used)
{
	const char *dir = getenv("PEAR_METAL_DUMP");
	if (!dir) return;
	for (id o in used) {
		if (![o isKindOfClass:[PearMTLTexture class]] || !((PearMTLTexture *)o)->_surface) continue;
		PearMTLTexture *t = o; size_t bpr = IOSurfaceGetBytesPerRow(t->_surface); char path[1024];
		snprintf(path, sizeof path, "%s/surface-%u-%lux%lu-fmt%lu-bpr%zu.raw", dir, IOSurfaceGetID(t->_surface), (unsigned long)t->_desc.width, (unsigned long)t->_desc.height, (unsigned long)t->_desc.pixelFormat, bpr);
		int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
		if (fd >= 0) { write(fd, IOSurfaceGetBaseAddress(t->_surface), bpr * t->_desc.height); close(fd); }
	}
}

/* seconds on the clock of CACurrentMediaTime (mach_absolute_time), what a command buffer's times are measured in */
static CFTimeInterval pear_now(void)
{
	static mach_timebase_info_data_t tb;
	if (!tb.denom) mach_timebase_info(&tb);
	return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}
@implementation PearMTLCommandBuffer
- (instancetype)initWithQueue:(id<MTLCommandQueue>)q
{
	self = [super init]; _queue = [q retain]; _list = [[NSMutableData alloc] init]; _keep = [[NSMutableArray alloc] init]; _completed = [[NSMutableArray alloc] init]; _scheduled = [[NSMutableArray alloc] init];
	_status = MTLCommandBufferStatusNotEnqueued; pthread_mutex_init(&_mx, NULL); pthread_cond_init(&_cv, NULL);
	return self;
}
- (void)dealloc { [_queue release]; [_list release]; [_keep release]; [_completed release]; [_scheduled release]; [_error release]; [_label release]; [_segments release]; [_waits release]; pthread_mutex_destroy(&_mx); pthread_cond_destroy(&_cv); [super dealloc]; }
- (void)pear_keep:(id)o { if (o) @synchronized(_keep) { [_keep addObject:o]; } }
/* a signal or a wait cuts the command list: what is before a signal is sent to the helper and waited for before the value is set, what is after a wait is
 * not sent before the event has the value.  A segment: the commands, the waits before them, the signals after them */
- (void)pear_cut:(NSArray *)signals
{
	if (!_segments) _segments = [[NSMutableArray alloc] init];
	[_segments addObject:@[ [[_list copy] autorelease], _waits ? [[_waits copy] autorelease] : @[], signals ]];
	[_list setLength:0]; [_waits removeAllObjects];
}
- (void)encodeSignalEvent:(id<MTLEvent>)e value:(uint64_t)v { if (e) [self pear_cut:@[ @[ e, @(v) ] ]]; }
- (void)encodeWaitForEvent:(id<MTLEvent>)e value:(uint64_t)v
{
	if (!e) return;
	if (_list.length) [self pear_cut:@[]];
	if (!_waits) _waits = [[NSMutableArray alloc] init];
	[_waits addObject:@[ e, @(v) ]];
}
- (id<MTLDevice>)device { return _queue.device; }
- (id<MTLCommandQueue>)commandQueue { return _queue; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (BOOL)retainedReferences { return YES; }
- (MTLCommandBufferErrorOption)errorOptions { return MTLCommandBufferErrorOptionNone; }
- (MTLCommandBufferStatus)status { pthread_mutex_lock(&_mx); MTLCommandBufferStatus s = _status; pthread_mutex_unlock(&_mx); return s; }
- (NSError *)error { return _error; }
- (id<MTLLogContainer>)logs { return nil; }
- (CFTimeInterval)kernelStartTime { return _tKernelStart; }
- (CFTimeInterval)kernelEndTime { return _tKernelEnd; }
- (CFTimeInterval)GPUStartTime { return _tGPUStart; }
- (CFTimeInterval)GPUEndTime { return _tGPUEnd; }
- (id<MTLComputeCommandEncoder>)computeCommandEncoder { pmw_rec(_list, PMWC_COMPUTE_BEGIN, NULL, 0); PearMTLComputeCommandEncoder *e = [[[PearMTLComputeCommandEncoder alloc] init] autorelease]; e->_cb = self; return e; }
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)t { return [self computeCommandEncoder]; }
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)d { return [self computeCommandEncoder]; }
- (NSData *)pear_renderPass:(MTLRenderPassDescriptor *)d
{
	pmw_render_pass p; memset(&p, 0, sizeof p);
	for (int i = 0; i < 8; i++) {
		MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[i];
		if (!c.texture) continue;
		[self pear_keep:c.texture];
		p.color[i].tex = ((PearMTLTexture *)c.texture)->_h; p.color[i].level = c.level; p.color[i].slice = c.slice; p.color[i].load = (uint32_t)c.loadAction; p.color[i].store = (uint32_t)c.storeAction;
		p.color[i].clear[0] = c.clearColor.red; p.color[i].clear[1] = c.clearColor.green; p.color[i].clear[2] = c.clearColor.blue; p.color[i].clear[3] = c.clearColor.alpha;
	}
	if (d.depthAttachment.texture) { [self pear_keep:d.depthAttachment.texture]; p.depth_tex = ((PearMTLTexture *)d.depthAttachment.texture)->_h; p.depth_load = (uint32_t)d.depthAttachment.loadAction; p.depth_store = (uint32_t)d.depthAttachment.storeAction; p.depth_clear = d.depthAttachment.clearDepth; }
	if (d.stencilAttachment.texture) { [self pear_keep:d.stencilAttachment.texture]; p.stencil_tex = ((PearMTLTexture *)d.stencilAttachment.texture)->_h; p.stencil_load = (uint32_t)d.stencilAttachment.loadAction; p.stencil_store = (uint32_t)d.stencilAttachment.storeAction; p.stencil_clear = d.stencilAttachment.clearStencil; }
	id<MTLBuffer> vb = [d valueForKey:@"visibilityResultBuffer"];
	if ([(id)vb isKindOfClass:[PearMTLBuffer class]]) { [self pear_keep:vb]; p.visibility = ((PearMTLBuffer *)vb)->_h; if ([d respondsToSelector:NSSelectorFromString(@"visibilityResultType")]) p.vis_type = (uint32_t)[[d valueForKey:@"visibilityResultType"] unsignedIntegerValue]; }
	return [NSData dataWithBytes:&p length:sizeof p];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d
{
	NSData *p = [self pear_renderPass:d]; pmw_rec(_list, PMWC_RENDER_BEGIN, (void *)p.bytes, p.length);
	PearMTLRenderCommandEncoder *e = [[[PearMTLRenderCommandEncoder alloc] init] autorelease]; e->_cb = self; e->_l = _list; e->_wind = MTLWindingClockwise; return e;
}
/* a parallel render encoder: one pass, whose sub-encoders may be filled on several threads.  Each writes its own list; the lists are put into the pass in the
 * order the sub-encoders were made (the order Metal draws them in) when the parallel encoder ends */
- (id)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d
{
	PearMTLParallelRenderCommandEncoder *e = [[[PearMTLParallelRenderCommandEncoder alloc] init] autorelease];
	e->_cb = self; e->_pass = [[self pear_renderPass:d] retain]; e->_subs = [[NSMutableArray alloc] init]; return e;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder { pmw_rec(_list, PMWC_BLIT_BEGIN, NULL, 0); PearMTLBlitCommandEncoder *e = [[[PearMTLBlitCommandEncoder alloc] init] autorelease]; e->_cb = self; return e; }
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)d { return [self blitCommandEncoder]; }
- (void)addScheduledHandler:(MTLCommandBufferHandler)h { [_scheduled addObject:[[h copy] autorelease]]; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)h { [_completed addObject:[[h copy] autorelease]]; }
- (void)enqueue { pthread_mutex_lock(&_mx); if (_status < MTLCommandBufferStatusEnqueued) _status = MTLCommandBufferStatusEnqueued; pthread_mutex_unlock(&_mx); }
- (void)pear_finish:(MTLCommandBufferStatus)st error:(NSError *)err
{
	_tGPUEnd = _tKernelEnd = pear_now();
	pthread_mutex_lock(&_mx); _status = st; _error = [err retain]; pthread_cond_broadcast(&_cv); pthread_mutex_unlock(&_mx);
	for (MTLCommandBufferHandler h in _completed) h(self);
	__sync_fetch_and_add(&cbt_finish, 1);
	pear_dump_surfaces(_keep);
	[_keep removeAllObjects];
	[self release];				/* the reference that commit took */
}
- (void)commit
{
	[self retain]; _tKernelStart = pear_now();
	cbt_start(); __sync_fetch_and_add(&cbt_commit, 1);
	PearMTLCommandQueue *q = (PearMTLCommandQueue *)_queue;
	if (!q->_ordered && !_segments && !_waits.count) { [self pear_submit]; return; }
	/* events: the queue's command buffers are submitted by one thread of their own from now on, so that a wait holds back what comes after it and -commit returns */
	q->_ordered = YES;
	pthread_mutex_lock(&_mx); _status = MTLCommandBufferStatusCommitted; pthread_mutex_unlock(&_mx);
	dispatch_async(q->_submit, ^{
		for (NSArray *seg in _segments) {
			for (NSArray *w in seg[1]) [(id)w[0] pear_waitFor:[w[1] unsignedLongLongValue]];
			uint64_t qid = (uint64_t)(uintptr_t)_queue; NSMutableData *m = [NSMutableData dataWithBytes:&qid length:8]; [m appendData:seg[0]];
			NSData *a = nil;
			if (pmw_send(PMW_COMMIT, m.bytes, m.length, &a, nil) != 0) { [self pear_finish:MTLCommandBufferStatusError error:pmw_error(@"commit", a)]; return; }
			if ([seg[2] count]) {
				uint64_t sid = pmw_u64(a, 0); NSData *done = nil;
				pmw_send(PMW_WAIT, &sid, 8, &done, nil);
				for (NSArray *x in seg[2]) [(id)x[0] setSignaledValue:[x[1] unsignedLongLongValue]];
			}
		}
		for (NSArray *w in _waits) [(id)w[0] pear_waitFor:[w[1] unsignedLongLongValue]];
		[self pear_submit];
	});
}
- (void)pear_submit
{
	NSMutableData *q = [NSMutableData data]; uint64_t qid = (uint64_t)(uintptr_t)_queue; [q appendBytes:&qid length:8]; [q appendData:_list];
	pthread_mutex_lock(&_mx); _status = MTLCommandBufferStatusCommitted; pthread_mutex_unlock(&_mx);
	NSData *a = nil;
	if (pmw_send(PMW_COMMIT, q.bytes, q.length, &a, nil) != 0) { [self pear_finish:MTLCommandBufferStatusError error:pmw_error(@"commit", a)]; return; }
	_sid = pmw_u64(a, 0); _tGPUStart = pear_now();
	pthread_mutex_lock(&_mx); _status = MTLCommandBufferStatusScheduled; pthread_cond_broadcast(&_cv); pthread_mutex_unlock(&_mx);
	pear_hook_present();
	{ id was = t_sched_cb; t_sched_cb = self; for (MTLCommandBufferHandler h in _scheduled) h(self); t_sched_cb = was; }
	pmw_send(PMW_WAIT, &_sid, 8, NULL, ^(uint32_t st, NSData *ans) {
		uint32_t code = st ? 5 : pmw_u32(ans, 0);
		__sync_fetch_and_add(&cbt_answer, 1);
		if (code != 4) { char b[300]; snprintf(b, sizeof b, "PearMetalDriver: command buffer %llu ended with status %u: %.*s\n", (unsigned long long)_sid, code, (int)MIN(ans.length > 4 ? ans.length - 4 : 0, (NSUInteger)200), ans.length > 4 ? (const char *)ans.bytes + 4 : ""); say(b); }
		NSError *err = code == 4 ? nil : [NSError errorWithDomain:@"MTLCommandBufferErrorDomain" code:1 userInfo:@{ NSLocalizedDescriptionKey: ans.length > 4 ? [[[NSString alloc] initWithBytes:(const char *)ans.bytes + 4 length:ans.length - 4 encoding:NSUTF8StringEncoding] autorelease] : @"the helper failed" }];
		/* the handlers run on a queue of their own, not on the reader thread of the socket: a completed handler that presents a drawable or makes
		 * a resource waits for answers that only the reader thread can read (on the Mac they run on Metal's completion queue too) */
		[err retain];
		dispatch_async(pear_completion_queue(), ^{ [self pear_finish:(MTLCommandBufferStatus)code error:err]; [err release]; });
	});
}
- (void)waitUntilScheduled { pthread_mutex_lock(&_mx); while (_status < MTLCommandBufferStatusScheduled) pthread_cond_wait(&_cv, &_mx); pthread_mutex_unlock(&_mx); }
/* MTLCommandBufferSPI, sent by RenderBox and QuartzCore: the caller goes on once the work is with the GPU, which -commit does.  But what follows on the Mac is
 * that the caller hands an IOSurface it drew into to CoreAnimation, and the window server waits on the surface's fences before it reads it.  There are none
 * here: the window server read RenderBox's surface half drawn.  So a command buffer that uses an IOSurface is waited for.  (Not on the completion queue,
 * where the status that ends the wait is set.) */
- (void)commitAndWaitUntilSubmitted
{
	BOOL surface = NO;
	for (id o in _keep) if ([o isKindOfClass:[PearMTLTexture class]] && ((PearMTLTexture *)o)->_surface) surface = YES;
	[self retain];		/* -commit's own reference goes when the handlers have run */
	[self commit];
	if (surface && !dispatch_get_specific(&pear_completion_key)) [self waitUntilCompleted];
	[self release];
}
- (void)waitUntilCompleted { pthread_mutex_lock(&_mx); while (_status < MTLCommandBufferStatusCompleted) pthread_cond_wait(&_cv, &_mx); pthread_mutex_unlock(&_mx); }
/* the drawable is presented when the GPU is done with the command buffer: on the Mac the present is scheduled and the display waits for the GPU's
 * writes through the drawable's fences; here nothing tells the window server when the helper's work ends, so the present waits for completion */
- (void)presentDrawable:(id<MTLDrawable>)d { id<MTLDrawable> dr = [d retain]; [self addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; [dr present]; __sync_fetch_and_add(&cbt_present, 1); [dr release]; }]; }
- (void)presentDrawable:(id<MTLDrawable>)d atTime:(CFTimeInterval)t { id<MTLDrawable> dr = [d retain]; [self addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; [dr presentAtTime:t]; [dr release]; }]; }
- (void)presentDrawable:(id<MTLDrawable>)d afterMinimumDuration:(CFTimeInterval)t { id<MTLDrawable> dr = [d retain]; [self addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; [dr presentAfterMinimumDuration:t]; [dr release]; }]; }
- (void)pushDebugGroup:(NSString *)s {}
- (void)popDebugGroup {}
@end

@implementation PearMTLCommandQueue
- (instancetype)initWithDevice:(id<MTLDevice>)d { self = [super init]; _device = d; _submit = dispatch_queue_create("com.pearos.metal.submit", DISPATCH_QUEUE_SERIAL); return self; }
- (void)dealloc { dispatch_release(_submit); [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (id<MTLCommandBuffer>)commandBuffer { return [[[PearMTLCommandBuffer alloc] initWithQueue:self] autorelease]; }
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)d { return [self commandBuffer]; }
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences { return [self commandBuffer]; }
- (void)insertDebugCaptureBoundary {}
/* QuartzCore's context for Core Graphics (CA::OGL::new_metal_context, a PDFView drawing a page) gives the queue dispatch queues for submission and completion; our command buffers complete on their own */
- (void)setSubmissionQueue:(dispatch_queue_t)q { (void)q; }
- (void)setCompletionQueue:(dispatch_queue_t)q { (void)q; }
/* MTLCommandQueue SPI that CoreImage / IconServices use (found 2026-11-30: -[PearMTLCommandQueue getGPUPriority] unrecognized in iconservicesagent): the queue's GPU priority, kept as given */
- (unsigned int)getGPUPriority { return _prio; }
- (BOOL)setGPUPriority:(unsigned int)p { _prio = p; return YES; }
- (unsigned int)getBackgroundGPUPriority { return _bgprio; }
- (BOOL)setBackgroundGPUPriority:(unsigned int)p { _bgprio = p; return YES; }
- (BOOL)setBackgroundGPUPriority:(unsigned int)p offset:(unsigned short)o { _bgprio = p; return YES; }
@end

static id pear_survey_zero(id self, SEL _cmd, ...) { (void)self; return nil; }
static BOOL pear_survey_resolve(id cls, SEL _cmd, SEL sel)
{
	(void)_cmd; char b[240]; snprintf(b, sizeof b, "PearMetalDriver: MISSING -[%s %s] (answers 0)\n", class_getName((Class)cls), sel_getName(sel)); say(b);
	class_addMethod((Class)cls, sel, (IMP)pear_survey_zero, "@@:");
	return YES;
}

@interface PearMTLDevice (PearCompute)
- (id<MTLComputePipelineState>)pear_computeWithFunction:(id<MTLFunction>)f linked:(MTLLinkedFunctions *)lk error:(NSError **)e;
@end
@interface PearMTLDevice (PearBuffers)
- (void)pear_adopt:(PearMTLBuffer *)buf shm:(const char *)name length:(size_t)maplen options:(MTLResourceOptions)o;
@end

static void pear_listener_hook(void);

@implementation PearMTLDevice

- (id<MTLBuffer>)pear_makeBufferLength:(NSUInteger)len options:(MTLResourceOptions)o bytes:(const void *)b
{
	/* POSIX shared memory that the Vulkan helper maps and adopts: -contents is the memory the GPU uses (pages: what a no-copy Vulkan import wants) */
	PearMTLBuffer *buf = [[PearMTLBuffer alloc] init];
	size_t pg = (size_t)getpagesize(), maplen = ((len ? len : 1) + pg - 1) / pg * pg;
	buf->_device = self; buf->_length = len; buf->_options = o;
	if (((o >> 4) & 0xf) >= 2) {	/* private (and memoryless) storage: the helper's own memory, no -contents.  The helper refuses to adopt shared memory for it */
		[self pear_adopt:buf shm:"" length:maplen options:o];
		return buf;
	}
	char name[64]; pear_shm_name(name, sizeof name);
	int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
	if (fd >= 0 && ftruncate(fd, (off_t)maplen) == 0) { buf->_mem = mmap(NULL, maplen, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0); if (buf->_mem == MAP_FAILED) buf->_mem = NULL; else buf->_maplen = maplen; }
	if (fd >= 0) close(fd);
	if (!buf->_mem) { shm_unlink(name); buf->_mem = calloc(1, maplen); buf->_owned = YES; name[0] = 0; }
	if (b && len) memcpy(buf->_mem, b, len);
	[self pear_adopt:buf shm:name length:maplen options:o];
	return buf;
}
/* the helper's buffer over the shared memory `name` (empty: none, the helper makes private memory); the name is removed once both sides have it mapped */
- (void)pear_adopt:(PearMTLBuffer *)buf shm:(const char *)name length:(size_t)maplen options:(MTLResourceOptions)o
{
	NSMutableData *q = [NSMutableData data]; uint64_t l64 = maplen, o64 = o; [q appendBytes:&l64 length:8]; [q appendBytes:&o64 length:8]; [q appendBytes:name length:strlen(name) + 1];
	NSData *a = nil;
	if (pmw_send(PMW_BUFFER_NEW, q.bytes, q.length, &a, nil) == 0) { buf->_h = pmw_u64(a, 0); buf->_gpu = pmw_u64(a, 8); }
	buf->_counted = maplen; __sync_fetch_and_add(&pear_allocated, (long)maplen);
	if (name[0]) shm_unlink(name);
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)len options:(MTLResourceOptions)o { trace("newBufferWithLength", NULL); return [self pear_makeBufferLength:len options:o bytes:NULL]; }
- (id<MTLBuffer>)newBufferWithBytes:(const void *)b length:(NSUInteger)len options:(MTLResourceOptions)o { trace("newBufferWithBytes", NULL); return [self pear_makeBufferLength:len options:o bytes:b]; }
/* memory the caller owns.  The helper is another process: it can only see shared memory.  So the caller's pages are turned into pages of a shared memory
 * object at the same address (copy, then mmap MAP_FIXED over them): -contents stays the caller's pointer and both sides see every write.  When the buffer
 * dies the pages become private again (copy back) before the deallocator gets them.  As on the Mac, the pointer and the length must be whole pages. */
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)b length:(NSUInteger)len options:(MTLResourceOptions)o deallocator:(void (^)(void *, NSUInteger))d
{
	size_t pg = (size_t)getpagesize();
	trace("newBufferWithBytesNoCopy", NULL);
	if (!b || !len || ((uintptr_t)b % pg) || (len % pg)) { say("PearMetalDriver: newBufferWithBytesNoCopy: the memory is not whole pages: nil\n"); return nil; }
	if (!pear_range_take(b, len)) { say("PearMetalDriver: newBufferWithBytesNoCopy: the pages already belong to a buffer: nil\n"); return nil; }
	char name[64]; pear_shm_name(name, sizeof name);
	int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
	if (fd < 0) { pear_range_drop(b); return nil; }
	void *tmp = MAP_FAILED;
	if (ftruncate(fd, (off_t)len) == 0) tmp = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (tmp == MAP_FAILED) { close(fd); shm_unlink(name); pear_range_drop(b); return nil; }
	memcpy(tmp, b, len); munmap(tmp, len);
	void *m = mmap(b, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, 0);
	close(fd);
	if (m != b) { shm_unlink(name); pear_range_drop(b); say("PearMetalDriver: newBufferWithBytesNoCopy: the pages could not be remapped: nil\n"); return nil; }
	PearMTLBuffer *buf = [[PearMTLBuffer alloc] init];
	buf->_device = self; buf->_length = len; buf->_options = o; buf->_mem = b; buf->_dealloc = [d copy]; buf->_remapped = len;
	[self pear_adopt:buf shm:name length:len options:o];
	return buf;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d
{
	PearMTLTexture *t = [[PearMTLTexture alloc] init];
	size_t bpp = pear_bytes_per_pixel(d.pixelFormat), total = 0;
	NSUInteger w = d.width, h = d.height, dp = d.depth, layers = d.arrayLength ? d.arrayLength : 1;
	for (NSUInteger l = 0; l < (d.mipmapLevelCount ? d.mipmapLevelCount : 1); l++) { total += (w ? w : 1) * (h ? h : 1) * (dp ? dp : 1) * bpp; w >>= 1; h >>= 1; dp >>= 1; }
	total *= (d.textureType == MTLTextureTypeCube ? 6 : layers);
	t->_device = self; t->_desc = [d copy]; t->_size = total;
	pmw_texture_desc td = { (uint32_t)d.textureType, (uint32_t)d.pixelFormat, (uint32_t)d.usage, (uint32_t)d.storageMode, d.width, d.height, d.depth, d.mipmapLevelCount, d.sampleCount, d.arrayLength, (uint64_t)d.resourceOptions };
	NSMutableData *q = [NSMutableData dataWithBytes:&td length:sizeof td]; [q appendBytes:"" length:1];
	NSData *a = nil;
	if (pmw_send(PMW_TEXTURE_NEW, q.bytes, q.length, &a, nil) == 0) { t->_h = pmw_u64(a, 0); t->_rid = pmw_u64(a, 8); } else t->_mem = calloc(1, total ? total : 1);	/* no helper: host memory, as before */
	t->_counted = total; __sync_fetch_and_add(&pear_allocated, (long)total);
	return t;
}
/* a texture over an IOSurface (CAMetalLayer's drawables, CoreAnimation, CoreImage, the window server's buffers): the helper maps the surface's memory (/dev/iosurface), so what the GPU draws is in
 * the surface, where IOSurfaceGetBaseAddress and the window server read it */
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane
{
	if (!surface) return nil;
	size_t planes = IOSurfaceGetPlaneCount(surface);
	pmw_texture_desc td = { (uint32_t)d.textureType, (uint32_t)d.pixelFormat, (uint32_t)d.usage, (uint32_t)d.storageMode, d.width, d.height, d.depth, d.mipmapLevelCount, d.sampleCount, d.arrayLength, (uint64_t)d.resourceOptions };
	pmw_iosurface_plane sp = { IOSurfaceGetID(surface), (uint32_t)plane,
		planes ? (uint64_t)((char *)IOSurfaceGetBaseAddressOfPlane(surface, plane) - (char *)IOSurfaceGetBaseAddress(surface)) : 0,
		planes ? IOSurfaceGetBytesPerRowOfPlane(surface, plane) : IOSurfaceGetBytesPerRow(surface), planes > 0, 0 };
	NSMutableData *q = [NSMutableData dataWithBytes:&td length:sizeof td]; [q appendBytes:&sp length:sizeof sp];
	NSData *a = nil;
	if (pmw_send(PMW_TEXTURE_IOSURFACE, q.bytes, q.length, &a, nil) != 0) { NSLog(@"PearMetalDriver: texture over IOSurface %u: %@", sp.surface, a ? [[[NSString alloc] initWithData:a encoding:NSUTF8StringEncoding] autorelease] : @"no helper"); return nil; }
	PearMTLTexture *t = [[PearMTLTexture alloc] init];
	t->_device = self; t->_desc = [d copy]; t->_size = IOSurfaceGetAllocSize(surface); t->_h = pmw_u64(a, 0); t->_rid = pmw_u64(a, 8);
	t->_surface = (IOSurfaceRef)CFRetain(surface); t->_plane = plane;
	return t;
}
/* a library's reply: u64 handle first, the function names from `at` on */
- (id<MTLLibrary>)pear_libraryWithAnswer:(NSData *)a namesAt:(size_t)at
{
	PearMTLLibrary *l = [[PearMTLLibrary alloc] init]; l->_device = self; l->_h = pmw_u64(a, 0);
	NSMutableArray *names = [NSMutableArray array]; const char *p = (const char *)a.bytes + at, *end = (const char *)a.bytes + a.length;
	while (p < end) { size_t k = strnlen(p, (size_t)(end - p)); if (k) [names addObject:[[[NSString alloc] initWithBytes:p length:k encoding:NSUTF8StringEncoding] autorelease]]; p += k + 1; }
	l->_names = [names copy];
	return l;
}
- (id<MTLLibrary>)pear_libraryWithBytes:(const void *)b length:(size_t)n error:(NSError **)e
{
	NSData *a = nil;
	if (pmw_send(PMW_LIBRARY_NEW, b, n, &a, nil) != 0) { if (e) *e = pmw_error(@"library", a); return nil; }
	return [self pear_libraryWithAnswer:a namesAt:8];
}
/* Metal Shading Language: the helper has pear-msl compile it (compiler/, PMW_LIBRARY_SOURCE).  The errors are the Mac's: MTLLibraryErrorDomain, compile failure 3 with the compiler's
 * diagnostics as the description. */
- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)o error:(NSError **)e
{
	if (e) *e = nil;
	BOOL dynamic = o && [o respondsToSelector:@selector(libraryType)] && o.libraryType == MTLLibraryTypeDynamic;
	NSArray *links = (o && [o respondsToSelector:@selector(libraries)]) ? o.libraries : nil;
	/* as Metal: a dynamic library needs an install name */
	if (dynamic && !o.installName.length) { if (e) *e = pmw_library_error(1, @"installName is required for a dynamic library"); return nil; }
	uint32_t head[3] = { o ? (uint32_t)o.languageVersion : 0, 0, 0 };
	/* either says it: macOS 15 added mathMode (0: safe), and setting fastMathEnabled = NO does not have to change what it answers */
	if (o && (!o.fastMathEnabled || ([o respondsToSelector:@selector(mathMode)] && o.mathMode == 0))) head[1] |= 1;
	NSDictionary *macros = o.preprocessorMacros;
	head[2] = (uint32_t)macros.count;
	NSMutableData *q = [NSMutableData dataWithBytes:head length:sizeof head];
	for (NSString *name in macros) {
		const char *m = [[NSString stringWithFormat:@"%@=%@", name, [macros objectForKey:name]] UTF8String];
		[q appendBytes:m length:strlen(m) + 1];
	}
	/* dynamic libraries (pmw.h PMW_LIBRARY_SOURCE): flags 2 + the install name; flags 4 + the install names of the libraries it is linked against */
	if (dynamic) { head[1] |= 2; }
	if (links.count) { head[1] |= 4; }
	[q replaceBytesInRange:NSMakeRange(0, sizeof head) withBytes:head];
	if (dynamic) { const char *n = [o.installName UTF8String]; [q appendBytes:n length:strlen(n) + 1]; }
	if (links.count) { uint32_t nl = (uint32_t)links.count; [q appendBytes:&nl length:4]; for (id l in links) { const char *n = [[l installName] UTF8String]; [q appendBytes:n length:strlen(n) + 1]; } }
	[q appendData:[source dataUsingEncoding:NSUTF8StringEncoding]];
	NSData *a = nil;
	if (pmw_send(PMW_LIBRARY_SOURCE, q.bytes, q.length, &a, nil) != 0) {
		if (e) *e = pmw_library_error(3, a ? [[[NSString alloc] initWithData:a encoding:NSUTF8StringEncoding] autorelease] : @"no Vulkan helper");
		return nil;
	}
	/* a library with warnings comes without an error, as on the Mac (measured on macOS 15: a #warning leaves the error nil) */
	size_t warnings = pmw_u32(a, 8);
	if (12 + warnings > a.length) warnings = 0;
	PearMTLLibrary *lib = [self pear_libraryWithAnswer:a namesAt:12 + warnings];
	if (dynamic) { lib->_libType = MTLLibraryTypeDynamic; lib->_installName = [o.installName copy]; }
	lib->_dylibs = [links copy];
	return lib;
}
- (void)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)o completionHandler:(MTLNewLibraryCompletionHandler)h
{
	NSString *s = [[source copy] autorelease];
	MTLCompileOptions *options = [[o copy] autorelease];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
		NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
		NSError *error = nil;
		id<MTLLibrary> l = [self newLibraryWithSource:s options:options error:&error];
		h(l, error);
		[l release];
		[pool drain];
	});
}
- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)e
{
	const void *b = NULL; size_t n = 0; dispatch_data_t flat = dispatch_data_create_map(data, &b, &n);
	id l = [self pear_libraryWithBytes:b length:n error:e]; dispatch_release(flat); return l;
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)e { NSData *d = [NSData dataWithContentsOfURL:url options:0 error:e]; return d ? [self pear_libraryWithBytes:d.bytes length:d.length error:e] : nil; }
- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)e { return [self newLibraryWithURL:[NSURL fileURLWithPath:path] error:e]; }
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)e { NSString *p = [bundle pathForResource:@"default" ofType:@"metallib"]; if (!p) { if (e) *e = pmw_error(@"no default.metallib", nil); return nil; } return [self newLibraryWithFile:p error:e]; }
- (id<MTLLibrary>)newDefaultLibrary { return [self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:NULL]; }
- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)library error:(NSError **)e
{
	if (e) *e = nil;
	if (![(id)library isKindOfClass:[PearMTLLibrary class]] || ((PearMTLLibrary *)library)->_libType != MTLLibraryTypeDynamic || !((PearMTLLibrary *)library)->_installName.length) {
		if (e) *e = pmw_library_error(1, @"Library must have type MTLLibraryTypeDynamic and an install name to create a dynamic library");
		return nil;
	}
	PearMTLLibrary *l = (PearMTLLibrary *)library; NSData *a = nil;
	if (pmw_send(PMW_DYNLIB_NEW, &l->_h, 8, &a, nil) != 0) { if (e) *e = pmw_error(@"dynamic library", a); return nil; }
	PearMTLDynamicLibrary *d = [[PearMTLDynamicLibrary alloc] init]; d->_device = self; d->_h = pmw_u64(a, 0); d->_installName = [l->_installName copy];
	return d;
}
- (void)newDynamicLibrary:(id<MTLLibrary>)library completionHandler:(void (^)(id<MTLDynamicLibrary>, NSError *))h { NSError *e = nil; id d = [self newDynamicLibrary:library error:&e]; h(d, e); [d release]; }
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)e
{
	if (e) *e = nil;
	NSMutableData *q = [NSMutableData data]; const char *p = [url.path UTF8String]; [q appendBytes:p length:strlen(p) + 1]; NSData *a = nil;
	if (pmw_send(PMW_DYNLIB_FILE, q.bytes, q.length, &a, nil) != 0) { if (e) *e = pmw_error(@"dynamic library", a); return nil; }
	PearMTLDynamicLibrary *d = [[PearMTLDynamicLibrary alloc] init]; d->_device = self; d->_h = pmw_u64(a, 0);
	d->_installName = [[NSString alloc] initWithUTF8String:(const char *)a.bytes + 8];
	return d;
}
- (void)newDynamicLibraryWithURL:(NSURL *)url completionHandler:(void (^)(id<MTLDynamicLibrary>, NSError *))h { NSError *e = nil; id d = [self newDynamicLibraryWithURL:url error:&e]; h(d, e); [d release]; }
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f error:(NSError **)e { return [self pear_computeWithFunction:f linked:nil error:e]; }
/* a kernel and the functions it links (MTLLinkedFunctions.functions and .privateFunctions): the helper numbers their handles among them */
- (id<MTLComputePipelineState>)pear_computeWithFunction:(id<MTLFunction>)f linked:(MTLLinkedFunctions *)lk error:(NSError **)e { return [self pear_computeWithFunction:f linked:lk preloaded:nil error:e]; }
- (id<MTLComputePipelineState>)pear_computeWithFunction:(id<MTLFunction>)f linked:(MTLLinkedFunctions *)lk preloaded:(NSArray *)preloaded error:(NSError **)e
{
	if (![(id)f isKindOfClass:[PearMTLFunction class]]) { if (e) *e = pmw_error(@"compute pipeline: no function", nil); return nil; }
	NSMutableData *q = [NSMutableData data]; uint64_t fh = ((PearMTLFunction *)f)->_h; [q appendBytes:&fh length:8]; NSData *a = nil;
	NSArray *dyl = pear_dylibs(((PearMTLFunction *)f)->_dylibs, preloaded);
	if (lk.functions.count || lk.privateFunctions.count || dyl.count) {
		for (NSArray *l in @[ lk.functions ?: @[], lk.privateFunctions ?: @[] ]) {
			uint32_t n = (uint32_t)l.count; [q appendBytes:&n length:4];
			for (id g in l) { uint64_t gh = [(id)g isKindOfClass:[PearMTLFunction class]] ? ((PearMTLFunction *)g)->_h : 0; [q appendBytes:&gh length:8]; }
		}
		pear_append_dylibs(q, dyl);	/* the dynamic libraries it links (pmw.h PMW_COMPUTE_PSO_NEW) */
	}
	if (pmw_send(PMW_COMPUTE_PSO_NEW, q.bytes, q.length, &a, nil) != 0) { if (e) *e = pmw_error(@"compute pipeline", a); return nil; }
	PearMTLComputePipelineState *p = [[PearMTLComputePipelineState alloc] init]; p->_device = self; p->_h = pmw_u64(a, 0); p->_maxThreads = pmw_u32(a, 8); p->_width = pmw_u32(a, 12); p->_staticTG = pmw_u32(a, 16);
	return p;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f options:(MTLPipelineOption)o reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError **)e { if (r) *r = nil; return [self newComputePipelineStateWithFunction:f error:e]; }
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)o reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError **)e { if (r) *r = nil; NSError *miss = pear_archive_miss(d, o, pear_compute_key(d)); if (miss) { if (e) *e = miss; return nil; } id p = [self pear_computeWithFunction:d.computeFunction linked:d.linkedFunctions preloaded:d.preloadedLibraries error:e]; if (p) ((PearMTLComputePipelineState *)p)->_icb = [[d valueForKey:@"supportIndirectCommandBuffers"] boolValue]; return p; }
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)f completionHandler:(MTLNewComputePipelineStateCompletionHandler)h { NSError *e = nil; id p = [self newComputePipelineStateWithFunction:f error:&e]; h(p, e); [p release]; }
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d
{
	pmw_sampler_desc sd = { (uint32_t)d.minFilter, (uint32_t)d.magFilter, (uint32_t)d.mipFilter, (uint32_t)d.sAddressMode, (uint32_t)d.tAddressMode, (uint32_t)d.rAddressMode, (uint32_t)d.borderColor, d.normalizedCoordinates, (uint32_t)d.compareFunction, (uint32_t)d.maxAnisotropy, d.lodMinClamp, d.lodMaxClamp };
	NSData *a = nil; if (pmw_send(PMW_SAMPLER_NEW, &sd, sizeof sd, &a, nil) != 0) return nil;
	PearMTLSamplerState *s = [[PearMTLSamplerState alloc] init]; s->_device = self; s->_h = pmw_u64(a, 0); s->_rid = pmw_u64(a, 8); return s;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)e
{
	if (![(id)d.vertexFunction isKindOfClass:[PearMTLFunction class]] || (d.fragmentFunction && ![(id)d.fragmentFunction isKindOfClass:[PearMTLFunction class]])) { if (e) *e = pmw_error(@"render pipeline: no vertex function", nil); return nil; }
	pmw_render_desc rd; memset(&rd, 0, sizeof rd);
	rd.vertex_fn = ((PearMTLFunction *)d.vertexFunction)->_h; rd.fragment_fn = d.fragmentFunction ? ((PearMTLFunction *)d.fragmentFunction)->_h : 0;
	rd.samples = (uint32_t)d.rasterSampleCount; rd.depth_format = (uint32_t)d.depthAttachmentPixelFormat; rd.stencil_format = (uint32_t)d.stencilAttachmentPixelFormat;
	for (int i = 0; i < 8; i++) {
		MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
		rd.color[i] = (pmw_blend){ (uint32_t)c.pixelFormat, c.blendingEnabled, (uint32_t)c.sourceRGBBlendFactor, (uint32_t)c.destinationRGBBlendFactor, (uint32_t)c.rgbBlendOperation, (uint32_t)c.sourceAlphaBlendFactor, (uint32_t)c.destinationAlphaBlendFactor, (uint32_t)c.alphaBlendOperation, (uint32_t)c.writeMask };
	}
	NSMutableData *q = [NSMutableData dataWithBytes:&rd length:sizeof rd];
	MTLVertexDescriptor *vd = d.vertexDescriptor;	/* the vertex descriptor (pmw.h: after pmw_render_desc): its attributes and layouts with a format / a stride */
	NSMutableData *at = [NSMutableData data], *ly = [NSMutableData data]; uint32_t na = 0, nl = 0;
	for (uint32_t i = 0; vd && i < 31; i++) { MTLVertexAttributeDescriptor *x = vd.attributes[i]; if (x.format == MTLVertexFormatInvalid) continue; uint32_t w[4] = { i, (uint32_t)x.format, (uint32_t)x.offset, (uint32_t)x.bufferIndex }; [at appendBytes:w length:16]; na++; }
	for (uint32_t i = 0; vd && i < 31; i++) { MTLVertexBufferLayoutDescriptor *x = vd.layouts[i]; if (x.stride == 0) continue; uint32_t w[4] = { i, (uint32_t)x.stride, (uint32_t)x.stepFunction, (uint32_t)x.stepRate }; [ly appendBytes:w length:16]; nl++; }
	[q appendBytes:&na length:4]; [q appendData:at]; [q appendBytes:&nl length:4]; [q appendData:ly];	/* always (empty lists when there is no vertex descriptor): the linked functions follow */
	/* the linked functions of each stage (MTLLinkedFunctions: functions, privateFunctions, binaryFunctions): u32 count, the helper's function handles; RenderBox links its
	 * custom_fn this way (found 2026-11-30: "NeedsInput(LinkedFunction custom_fn)" from the helper) */
	for (int st = 0; st < 2; st++) {
		MTLLinkedFunctions *lf = st ? d.fragmentLinkedFunctions : d.vertexLinkedFunctions; NSMutableData *hs = [NSMutableData data]; uint32_t n = 0;
		for (NSArray *list in lf ? @[ lf.functions ?: @[], lf.privateFunctions ?: @[], lf.binaryFunctions ?: @[] ] : @[]) for (id f in list) if ([f isKindOfClass:[PearMTLFunction class]]) { [hs appendBytes:&((PearMTLFunction *)f)->_h length:8]; n++; }
		[q appendBytes:&n length:4]; [q appendData:hs];
		if (getenv("PEAR_METAL_LIST")) { char b[400]; snprintf(b, sizeof b, "PearMetalDriver: pipeline %s / %s stage %d linked %u (object %s; functions %lu private %lu binary %lu; class of first %s)\n", [((PearMTLFunction *)d.vertexFunction)->_name UTF8String], d.fragmentFunction ? [((PearMTLFunction *)d.fragmentFunction)->_name UTF8String] : "-", st, n, lf ? object_getClassName(lf) : "nil", (unsigned long)lf.functions.count, (unsigned long)lf.privateFunctions.count, (unsigned long)lf.binaryFunctions.count, lf.functions.count ? object_getClassName(lf.functions[0]) : "-"); say(b); }
	}
	/* the dynamic libraries of each stage (preloaded ones, and those its function's library was compiled against): u32 count, the dynamic library handles */
	{ NSArray *vd2 = pear_dylibs(((PearMTLFunction *)d.vertexFunction)->_dylibs, d.vertexPreloadedLibraries), *fd2 = pear_dylibs(d.fragmentFunction ? ((PearMTLFunction *)d.fragmentFunction)->_dylibs : nil, d.fragmentPreloadedLibraries);
	  if (vd2.count || fd2.count) { pear_append_dylibs(q, vd2); pear_append_dylibs(q, fd2); } }
	NSData *a = nil; if (pmw_send(PMW_RENDER_PSO_NEW, q.bytes, q.length, &a, nil) != 0) { if (e) *e = pmw_error(@"render pipeline", a); return nil; }
	PearMTLRenderPipelineState *p = [[PearMTLRenderPipelineState alloc] init]; p->_device = self; p->_h = pmw_u64(a, 0); p->_icb = [[d valueForKey:@"supportIndirectCommandBuffers"] boolValue]; return p;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)o reflection:(MTLAutoreleasedRenderPipelineReflection *)r error:(NSError **)e { if (r) *r = nil; NSError *miss = pear_archive_miss(d, o, pear_render_key(d)); if (miss) { if (e) *e = miss; return nil; } return [self newRenderPipelineStateWithDescriptor:d error:e]; }
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d completionHandler:(MTLNewRenderPipelineStateCompletionHandler)h { NSError *e = nil; id p = [self newRenderPipelineStateWithDescriptor:d error:&e]; h(p, e); [p release]; }
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d
{
	pmw_depth_stencil_desc dd = { (uint32_t)d.depthCompareFunction, d.isDepthWriteEnabled, pear_stencil(d.frontFaceStencil), pear_stencil(d.backFaceStencil) };
	NSData *a = nil; if (pmw_send(PMW_DEPTH_STENCIL_NEW, &dd, sizeof dd, &a, nil) != 0) return nil;
	PearMTLDepthStencilState *s = [[PearMTLDepthStencilState alloc] init]; s->_device = self; s->_h = pmw_u64(a, 0); return s;
}
- (NSUInteger)maxThreadgroupMemoryLength { return 32768; }
/* Apple's base class answers 0 (it has no accelerator to read it from); CoreImage and MetalKit size their buffers by it */
- (NSUInteger)maxBufferLength { NSData *a = nil; return pmw_send(PMW_LIMITS, NULL, 0, &a, nil) == 0 ? (NSUInteger)pmw_u64(a, 0) : 0; }
/* bytes of the buffers and textures that are alive (the base class reads the accelerator and crashes) */
- (NSUInteger)currentAllocatedSize { return (NSUInteger)pear_allocated; }
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)f { return 16; }	/* a texture made from a buffer (RenderBox asks): its bytes per row and offset are multiples of this (16 as on Apple GPUs) */
- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)f { return 16; }
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 64); }
- (BOOL)supportsFamily:(MTLGPUFamily)f { return f == MTLGPUFamilyCommon1 || f == MTLGPUFamilyCommon2 || f == MTLGPUFamilyMac2 || f == MTLGPUFamilyMetal3; }
- (id<MTLCommandQueue>)newCommandQueue { trace("newCommandQueue", NULL); return [[PearMTLCommandQueue alloc] initWithDevice:self]; }
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n { trace("newCommandQueueWithMaxCommandBufferCount", NULL); return [[PearMTLCommandQueue alloc] initWithDevice:self]; }
+ (void)load
{
	/* the private protocols that MTLAddDevice asserts the device conforms to: added from Metal's own objects at run time (they are not in the SDK) */
	static const char *names[] = { "MTLDeviceSPI", NULL };
	for (int i = 0; names[i]; i++) {
		Protocol *p = objc_getProtocol(names[i]);
		char b[100];

		if (p) {
			class_addProtocol(self, p);
			if (getenv("PEAR_METAL_LIST")) for (int req = 1; req >= 0; req--) {	/* the work list: every method of the protocol, required first */
				unsigned n = 0; struct objc_method_description *d = protocol_copyMethodDescriptionList(p, req, YES, &n);
				for (unsigned k = 0; k < n; k++) { snprintf(b, sizeof b, "PearMetalDriver: %s %s %s\n", names[i], req ? "required" : "optional", sel_getName(d[k].name)); say(b); }
				free(d);
			}
		}
		snprintf(b, sizeof b, "PearMetalDriver: protocol %s %s\n", names[i], p ? "added" : "NOT FOUND"); say(b);
	}
	say("PearMetalDriver: bundle loaded, class PearMTLDevice\n");
	pear_listener_hook();
	if (getenv("PEAR_METAL_MISSING")) {	/* a survey for development: every selector a PearMTL* object is sent and does not implement is logged and answers 0 / nil, so that one run lists them all */
		int n = objc_getClassList(NULL, 0); Class *cl = malloc(sizeof(Class) * (size_t)n); n = objc_getClassList(cl, n);
		for (int k = 0; k < n; k++) if (!strncmp(class_getName(cl[k]), "PearMTL", 7)) class_addMethod(object_getClass(cl[k]), @selector(resolveInstanceMethod:), (IMP)pear_survey_resolve, "c@::");
		free(cl);
	}
}
- (instancetype)initWithAcceleratorPort:(unsigned)port { if (getenv("PEAR_METAL_MSGLOG")) instrumentObjcMessageSends(YES); _acc = port; char b[100]; snprintf(b, sizeof b, "PearMetalDriver: initWithAcceleratorPort: %u\n", port); say(b);
	/* without the Vulkan helper nothing would run on a GPU: there is no device, as on a Mac whose GPU has no driver (MTLCreateSystemDefaultDevice answers nil and RenderBox, Core Image ... draw on the CPU;
	 * a device without the helper made RenderBox abort on a nil sampler state: the Dock's icons never came).  PEAR_METAL_NO_HELPER=1 keeps the device anyway, for tests of the driver alone */
	/* the same when the helper answers but has no Vulkan device (HELLO makes it): no loader, no driver, a GPU it refuses */
	if (!getenv("PEAR_METAL_NO_HELPER")) { uint32_t v = PMW_VERSION; if (pmw_connect() != 0 || pmw_send(PMW_HELLO, &v, sizeof v, NULL, nil) != 0) { [self release]; return nil; } }
	return self; }
- (void)dealloc { say("PearMetalDriver: dealloc (the base class dealloc is not run)\n"); }
- (unsigned long)featureProfile { trace("device ", @selector(featureProfile)); return 10002; }
- (NSString *)name { trace("device ", @selector(name)); return @"Pear Software GPU"; }
- (uint64_t)registryID { trace("device ", @selector(registryID)); uint64_t rid = 0; if (getenv("PEAR_METAL_RID0")) return 0; if (_acc && IORegistryEntryGetRegistryEntryID(_acc, &rid) == 0 && rid) return rid; return 0x100000100ULL; }	/* the registry entry id of the accelerator service (what IORegistryEntryIDMatching finds again: RenderBox looks the device up by it) */
- (BOOL)isLowPower { trace("device ", @selector(isLowPower)); return NO; }
- (BOOL)isHeadless { trace("device ", @selector(isHeadless)); return YES; }
- (BOOL)isRemovable { trace("device ", @selector(isRemovable)); return NO; }
- (BOOL)hasUnifiedMemory { trace("device ", @selector(hasUnifiedMemory)); return YES; }
- (NSUInteger)registryIDHigh { trace("device ", @selector(registryIDHigh)); return 1; }
/* whatever else Metal sends that the base classes do not answer is named here (they crash on an accelerator that is not there: the next thing to implement) */
+ (BOOL)resolveInstanceMethod:(SEL)sel { trace("instance selector asked and not implemented:", sel); return [super resolveInstanceMethod:sel]; }
- (void)forwardInvocation:(NSInvocation *)inv { trace("forwardInvocation:", inv.selector); }
@end

#include "more.inc"
