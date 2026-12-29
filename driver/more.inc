/* more.inc (BSD-2-Clause), part of PearMetalDriver.m: texture views, heaps, events and fences, indirect draws and dispatches, resource use, argument encoders
 * and the device's answers to its feature queries (rows 7 to 12 of docs/API-SURFACE.md). */

@protocol PearViewDescriptor
- (MTLPixelFormat)pixelFormat;
- (MTLTextureType)textureType;
- (NSRange)levelRange;
- (NSRange)sliceRange;
- (MTLTextureSwizzleChannels)swizzle;
@end

/* ---- textures: views of a part of a texture, and what Metal's users ask of any resource ---- */
@implementation PearMTLTexture (More)
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = _rid; return r; }
- (id<MTLTexture>)pear_view:(MTLPixelFormat)f type:(MTLTextureType)ty level:(NSUInteger)l0 count:(NSUInteger)ln slice:(NSUInteger)s0 count:(NSUInteger)sn swizzle:(const uint8_t *)swz
{
	if (!_h) return nil;
	NSMutableData *q = [NSMutableData dataWithBytes:&_h length:8];
	uint32_t w[7] = { (uint32_t)f, (uint32_t)ty, swz != NULL, swz ? swz[0] : 2, swz ? swz[1] : 3, swz ? swz[2] : 4, swz ? swz[3] : 5 };
	uint64_t r[4] = { l0, ln, s0, sn };
	[q appendBytes:w length:sizeof w]; [q appendBytes:r length:sizeof r];
	NSData *a = nil; if (pmw_send(PMW_TEXTURE_VIEW_FULL, q.bytes, q.length, &a, nil) != 0) return nil;
	PearMTLTexture *t = [[PearMTLTexture alloc] init]; t->_device = _device; t->_desc = [_desc copy]; t->_h = pmw_u64(a, 0); t->_rid = pmw_u64(a, 8);
	t->_desc.pixelFormat = f; t->_desc.textureType = ty; t->_desc.mipmapLevelCount = ln;
	t->_desc.width = MAX((NSUInteger)1, _desc.width >> l0); t->_desc.height = MAX((NSUInteger)1, _desc.height >> l0); t->_desc.depth = MAX((NSUInteger)1, _desc.depth >> l0);
	t->_desc.arrayLength = ty == MTLTextureTypeCube || ty == MTLTextureTypeCubeArray ? MAX((NSUInteger)1, sn / 6) : sn;
	t->_parent = [self retain]; t->_level0 = l0; t->_slice0 = s0;
	if (swz) memcpy(t->_swizzle, swz, 4); else memcpy(t->_swizzle, _swizzle, 4);
	return t;
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f textureType:(MTLTextureType)ty levels:(NSRange)levels slices:(NSRange)slices
{ return [self pear_view:f type:ty level:levels.location count:levels.length slice:slices.location count:slices.length swizzle:NULL]; }
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f textureType:(MTLTextureType)ty levels:(NSRange)levels slices:(NSRange)slices swizzle:(MTLTextureSwizzleChannels)c
{
	uint8_t s[4] = { (uint8_t)c.red, (uint8_t)c.green, (uint8_t)c.blue, (uint8_t)c.alpha };
	return [self pear_view:f type:ty level:levels.location count:levels.length slice:slices.location count:slices.length swizzle:s];
}
/* macOS 26: the same view, described by an object (Apple's MTLTextureViewDescriptor; read through PearViewDescriptor, so older SDKs build this too) */
- (id<MTLTexture>)newTextureViewWithDescriptor:(id<PearViewDescriptor>)d
{
	MTLTextureSwizzleChannels c = d.swizzle;
	uint8_t s[4] = { (uint8_t)c.red, (uint8_t)c.green, (uint8_t)c.blue, (uint8_t)c.alpha };
	return [self pear_view:d.pixelFormat type:d.textureType level:d.levelRange.location count:d.levelRange.length slice:d.sliceRange.location count:d.sliceRange.length swizzle:s];
}
- (MTLTextureSwizzleChannels)swizzle
{
	MTLTextureSwizzleChannels c = { (MTLTextureSwizzle)_swizzle[0], (MTLTextureSwizzle)_swizzle[1], (MTLTextureSwizzle)_swizzle[2], (MTLTextureSwizzle)_swizzle[3] };
	return c;
}
- (id<MTLResource>)rootResource { return (id<MTLResource>)(_parent ? [_parent rootResource] : self); }
- (NSUInteger)rotation { return 0; }
- (NSInteger)compressionType { return 0; }
- (NSUInteger)numFaces { return _desc.textureType == MTLTextureTypeCube || _desc.textureType == MTLTextureTypeCubeArray ? 6 : 1; }
- (BOOL)isDrawable { return NO; }
- (BOOL)isCompressed { NSUInteger f = _desc.pixelFormat; return (f >= 130 && f <= 153) || (f >= 160 && f <= 222); }
- (NSUInteger)protectionOptions { return 0; }
- (BOOL)setOwnerWithIdentity:(unsigned)ident { return YES; }
- (void)setResponsibleProcess:(int)pid {}
- (NSUInteger)sparseTextureTier { return 0; }
- (NSUInteger)firstMipmapInTail { return 0; }
- (NSUInteger)tailSizeInBytes { return 0; }
- (id)remoteStorageTexture { return nil; }
- (id)newRemoteTextureViewForDevice:(id)d { return nil; }
- (id)newSharedTextureHandle { say("PearMetalDriver: textures shared between processes by handle are not implemented\n"); return nil; }
- (void)waitUntilComplete {}
@end

@implementation PearMTLBuffer (More)
- (IOSurfaceRef)iosurface { return NULL; }
- (NSUInteger)protectionOptions { return 0; }
- (BOOL)setOwnerWithIdentity:(unsigned)ident { return YES; }
- (void)setResponsibleProcess:(int)pid {}
- (void)waitUntilComplete {}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)off bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi
{ return [self newTextureWithDescriptor:d offset:off bytesPerRow:bpr]; }
@end

/* ---- heaps: the size is accounted, every resource has memory of its own.  A program that lays two placement resources over the same bytes on purpose sees two
 * separate ones; contents after -makeAliasable are undefined on the Mac too ---- */
@interface PearMTLHeap : NSObject <MTLHeap>
{ @public id<MTLDevice> _device; NSString *_label; NSUInteger _size, _used; MTLStorageMode _storage; MTLCPUCacheMode _cache; MTLHazardTrackingMode _hazard; NSInteger _type; NSPointerArray *_live; }
@end
#define PEAR_HEAP_ALIGN 256
static NSUInteger pear_align(NSUInteger n) { return (n + PEAR_HEAP_ALIGN - 1) / PEAR_HEAP_ALIGN * PEAR_HEAP_ALIGN; }
static NSUInteger pear_texture_bytes(MTLTextureDescriptor *d)
{
	NSUInteger bpp = pear_bytes_per_pixel(d.pixelFormat), total = 0, w = d.width, h = d.height, z = d.depth;
	for (NSUInteger l = 0; l < MAX((NSUInteger)1, d.mipmapLevelCount); l++) { total += MAX((NSUInteger)1, w) * MAX((NSUInteger)1, h) * MAX((NSUInteger)1, z) * bpp; w >>= 1; h >>= 1; z >>= 1; }
	total *= MAX((NSUInteger)1, d.arrayLength) * MAX((NSUInteger)1, d.sampleCount) * (d.textureType == MTLTextureTypeCube || d.textureType == MTLTextureTypeCubeArray ? 6 : 1);
	return total;
}
@implementation PearMTLHeap
- (instancetype)init { self = [super init]; _live = [[NSPointerArray weakObjectsPointerArray] retain]; return self; }
- (void)dealloc { [_live release]; [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (NSUInteger)size { return _size; }
- (NSUInteger)usedSize { @synchronized(self) { return _used; } }
- (NSUInteger)currentAllocatedSize { return _size; }
- (NSUInteger)allocatedSize { return _size; }
- (NSInteger)type { return _type; }
- (MTLStorageMode)storageMode { return _storage; }
- (MTLCPUCacheMode)cpuCacheMode { return _cache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _hazard ? _hazard : (MTLHazardTrackingMode)1 /* untracked, a heap's default */; }
- (MTLResourceOptions)resourceOptions { return (MTLResourceOptions)((_storage << 4) | _cache | (self.hazardTrackingMode << 8)); }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)s { return MTLPurgeableStateNonVolatile; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)al
{
	@synchronized(self) { NSUInteger at = al ? (_used + al - 1) / al * al : _used; return at < _size ? _size - at : 0; }
}
- (BOOL)pear_take:(NSUInteger)n { @synchronized(self) { if (_type == 1) return n <= _size; if (_used + n > _size) return NO; _used += n; return YES; } }
- (void)pear_give:(NSUInteger)n { @synchronized(self) { if (_type != 1) _used -= MIN(n, _used); } }
- (NSArray *)pear_live { @synchronized(self) { return [_live allObjects]; } }
- (id)pear_adopt:(id)res bytes:(NSUInteger)n
{
	if (!res) { [self pear_give:n]; return nil; }
	if ([res isKindOfClass:[PearMTLBuffer class]]) { PearMTLBuffer *b = res; b->_heap = [self retain]; b->_heapBytes = n; }
	else { PearMTLTexture *t = res; t->_heap = [self retain]; t->_heapBytes = n; }
	@synchronized(self) { [_live addPointer:(void *)res]; }
	return res;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)len options:(MTLResourceOptions)o
{
	NSUInteger n = pear_align(len); if (![self pear_take:n]) return nil;
	return [self pear_adopt:[(id<MTLDevice>)_device newBufferWithLength:len options:o] bytes:n];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d
{
	NSUInteger n = pear_align(pear_texture_bytes(d)); if (![self pear_take:n]) return nil;
	return [self pear_adopt:[(id<MTLDevice>)_device newTextureWithDescriptor:d] bytes:n];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)len options:(MTLResourceOptions)o offset:(NSUInteger)off
{
	if (_type != 1 || off + len > _size) return nil;
	PearMTLBuffer *b = [self newBufferWithLength:len options:o]; if (b) b->_heapOffset = off; return b;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)off
{
	if (_type != 1 || off + pear_texture_bytes(d) > _size) return nil;
	PearMTLTexture *t = [self newTextureWithDescriptor:d]; if (t) t->_heapOffset = off; return t;
}
@end

@implementation PearMTLDevice (PearHeaps)
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)d
{
	if (!d.size) return nil;
	PearMTLHeap *h = [[PearMTLHeap alloc] init];
	h->_device = self; h->_size = d.size; h->_storage = d.storageMode; h->_cache = d.cpuCacheMode; h->_hazard = d.hazardTrackingMode; h->_type = (NSInteger)d.type;
	return (id<MTLHeap>)h;
}
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)len options:(MTLResourceOptions)o { MTLSizeAndAlign r = { pear_align(len), PEAR_HEAP_ALIGN }; return r; }
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)d { MTLSizeAndAlign r = { pear_align(pear_texture_bytes(d)), PEAR_HEAP_ALIGN }; return r; }
/* MTLDevice SPI (QuartzCore and RenderBox reference it): a linear texture over the caller's pages, its rows packed tightly, width x bytes per pixel (measured
 * with Apple's Metal on a GitHub macOS runner, tests/objects.m: 64 wide and 63 wide, over a buffer much longer than the picture).  Uncompressed formats.
 * A width whose row is not a multiple of the linear alignment is refused by the helper: nil then, where the Mac measured made a texture */
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)p length:(NSUInteger)len descriptor:(MTLTextureDescriptor *)d deallocator:(void (^)(void *, NSUInteger))dealloc
{
	id<MTLBuffer> b = [self newBufferWithBytesNoCopy:p length:len options:d.resourceOptions deallocator:dealloc];
	id<MTLTexture> t = [b newTextureWithDescriptor:d offset:0 bytesPerRow:d.width * pear_bytes_per_pixel(d.pixelFormat)];
	[(id)b release];	/* the texture holds it, and with it the pages */
	return t;
}
@end

/* ---- events: a value that only grows, signalled by the CPU or by a command buffer when the work before the signal is done.  Fences order encoders, which
 * the helper's one queue per MTLCommandQueue and the runtime's hazard tracking already do: the object exists, the calls record nothing ---- */
/* MTLSharedEventListener is Apple's class and its initialiser answers nil here (it sets up a notification port for events that the kernel driver of a GPU
 * would signal).  Our events are signalled inside the process, a listener is only its queue: when Apple's initialiser gives up, this is what the program gets */
@interface PearListener : NSObject
{ @public dispatch_queue_t _q; }
@end
@implementation PearListener
- (dispatch_queue_t)dispatchQueue { return _q; }
- (void)dealloc { if (_q) dispatch_release(_q); [super dealloc]; }
@end
static id (*pear_listener_init_q)(id, SEL, dispatch_queue_t);
static id (*pear_listener_init)(id, SEL);
static id pear_listener(dispatch_queue_t q)
{
	PearListener *l = [[PearListener alloc] init];
	if (q) dispatch_retain(q);
	l->_q = q ? q : dispatch_queue_create("com.pearos.metal.listener", DISPATCH_QUEUE_SERIAL);
	return l;
}
/* -init and -initWithDispatchQueue: of Apple's concrete class (-init does not go through the other) */
static id pear_listener_plain(id self, SEL _cmd) { id r = pear_listener_init(self, _cmd); return r ? r : pear_listener(NULL); }
static id pear_listener_with_queue(id self, SEL _cmd, dispatch_queue_t q) { id r = pear_listener_init_q(self, _cmd, q); return r ? r : pear_listener(q); }
static void pear_listener_hook(void)
{
	Class c = objc_getClass("MTLSharedEventListenerInternal");	/* what +alloc of the public class gives */
	if (!c) c = objc_getClass("MTLSharedEventListener");
	Method m = class_getInstanceMethod(c, @selector(init)), mq = class_getInstanceMethod(c, NSSelectorFromString(@"initWithDispatchQueue:"));
	if (m) pear_listener_init = (id (*)(id, SEL))method_setImplementation(m, (IMP)pear_listener_plain);
	if (mq) pear_listener_init_q = (id (*)(id, SEL, dispatch_queue_t))method_setImplementation(mq, (IMP)pear_listener_with_queue);
}

@interface PearMTLSharedEvent : NSObject <MTLSharedEvent>
{ @public id<MTLDevice> _device; NSString *_label; uint64_t _value; pthread_mutex_t _mx; pthread_cond_t _cv; NSMutableArray *_listeners; }
@end
@implementation PearMTLSharedEvent
- (instancetype)init { self = [super init]; pthread_mutex_init(&_mx, NULL); pthread_cond_init(&_cv, NULL); _listeners = [[NSMutableArray alloc] init]; return self; }
- (void)dealloc { pthread_mutex_destroy(&_mx); pthread_cond_destroy(&_cv); [_listeners release]; [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (uint64_t)signaledValue { pthread_mutex_lock(&_mx); uint64_t v = _value; pthread_mutex_unlock(&_mx); return v; }
- (void)setSignaledValue:(uint64_t)v
{
	NSMutableArray *due = [NSMutableArray array];
	pthread_mutex_lock(&_mx);
	_value = v;
	for (NSUInteger i = _listeners.count; i-- > 0;) if ([_listeners[i][1] unsignedLongLongValue] <= v) { [due insertObject:_listeners[i] atIndex:0]; [_listeners removeObjectAtIndex:i]; }
	pthread_cond_broadcast(&_cv);
	pthread_mutex_unlock(&_mx);
	for (NSArray *l in due) {
		void (^block)(id<MTLSharedEvent>, uint64_t) = l[2];
		dispatch_async(((MTLSharedEventListener *)l[0]).dispatchQueue, ^{ block((id<MTLSharedEvent>)self, v); });
	}
}
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)v block:(void (^)(id<MTLSharedEvent>, uint64_t))b
{
	void (^block)(id<MTLSharedEvent>, uint64_t) = [[b copy] autorelease];
	pthread_mutex_lock(&_mx);
	uint64_t now = _value;
	if (now < v) [_listeners addObject:@[ listener, @(v), block ]];
	pthread_mutex_unlock(&_mx);
	if (now >= v) dispatch_async(listener.dispatchQueue, ^{ block((id<MTLSharedEvent>)self, now); });
}
- (BOOL)waitUntilSignaledValue:(uint64_t)v timeoutMS:(uint64_t)ms
{
	struct timeval now; gettimeofday(&now, NULL);
	uint64_t ns = (uint64_t)now.tv_usec * 1000 + (ms % 1000) * 1000000;
	struct timespec until = { now.tv_sec + (time_t)MIN(ms / 1000, (uint64_t)1 << 30) + (time_t)(ns / 1000000000), (long)(ns % 1000000000) };
	pthread_mutex_lock(&_mx);
	while (_value < v) if (pthread_cond_timedwait(&_cv, &_mx, &until) != 0) break;
	BOOL r = _value >= v;
	pthread_mutex_unlock(&_mx);
	return r;
}
- (void)pear_waitFor:(uint64_t)v { pthread_mutex_lock(&_mx); while (_value < v) pthread_cond_wait(&_cv, &_mx); pthread_mutex_unlock(&_mx); }
- (MTLSharedEventHandle *)newSharedEventHandle { say("PearMetalDriver: shared events between processes are not implemented\n"); return nil; }
@end

@interface PearMTLFence : NSObject <MTLFence>
{ @public id<MTLDevice> _device; NSString *_label; }
@end
@implementation PearMTLFence
- (void)dealloc { [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
@end

@implementation PearMTLDevice (PearEvents)
- (id<MTLEvent>)newEvent { PearMTLSharedEvent *e = [[PearMTLSharedEvent alloc] init]; e->_device = self; return (id<MTLEvent>)e; }
- (id<MTLSharedEvent>)newSharedEvent { PearMTLSharedEvent *e = [[PearMTLSharedEvent alloc] init]; e->_device = self; return (id<MTLSharedEvent>)e; }
- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)h { return nil; }
- (id<MTLSharedEvent>)newSharedEventWithMachPort:(unsigned)p { return nil; }
- (id<MTLFence>)newFence { PearMTLFence *f = [[PearMTLFence alloc] init]; f->_device = self; return (id<MTLFence>)f; }
@end

/* ---- encoders: bindings, indirect work, the resources a shader reaches through an address or a resource ID ---- */
static void pear_use(NSMutableData *list, PearMTLCommandBuffer *cb, id res, uint32_t encoder, MTLResourceUsage usage, NSUInteger stages)
{
	if (!res) return;
	if ([res isKindOfClass:[PearMTLHeap class]]) { for (id r in [(PearMTLHeap *)res pear_live]) pear_use(list, cb, r, encoder, MTLResourceUsageRead, stages); return; }
	uint32_t tex = [res isKindOfClass:[PearMTLTexture class]];
	if (!tex && ![res isKindOfClass:[PearMTLBuffer class]]) return;
	uint64_t h = tex ? ((PearMTLTexture *)res)->_h : ((PearMTLBuffer *)res)->_h;
	if (!h) return;
	[cb pear_keep:res];
	uint32_t u = (uint32_t)(usage & 3); if (!u) u = MTLResourceUsageRead;
	struct { uint32_t enc, usage, stages, tex; uint64_t h; } a = { encoder, u, (uint32_t)(stages ? stages : 3), tex, h };
	pmw_rec(list, PMWC_USE_RESOURCE, &a, sizeof a);
}

@implementation PearMTLComputeCommandEncoder (More)
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [_cb pear_keep:t]; struct { uint32_t st, idx; uint64_t h; } a = { 0, (uint32_t)i, t ? ((PearMTLTexture *)t)->_h : 0 }; pmw_rec(_cb->_list, PMWC_SET_TEXTURE, &a, sizeof a); }
- (void)setTextures:(const id<MTLTexture> *)t withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setTexture:t[k] atIndex:r.location + k]; }
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [_cb pear_keep:s]; struct { uint32_t st, idx; uint64_t h; } a = { 0, (uint32_t)i, s ? ((PearMTLSamplerState *)s)->_h : 0 }; pmw_rec(_cb->_list, PMWC_SET_SAMPLER, &a, sizeof a); }
- (void)setSamplerStates:(const id<MTLSamplerState> *)s withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setSamplerState:s[k] atIndex:r.location + k]; }
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)off threadsPerThreadgroup:(MTLSize)t
{ [_cb pear_keep:b]; uint64_t a[5] = { ((PearMTLBuffer *)b)->_h, off, t.width, t.height, t.depth }; pmw_rec(_cb->_list, PMWC_DISPATCH_INDIRECT, a, sizeof a); }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u { pear_use(_cb->_list, _cb, r, 0, u, 0); }
- (void)useResources:(const id<MTLResource> *)r count:(NSUInteger)n usage:(MTLResourceUsage)u { for (NSUInteger k = 0; k < n; k++) pear_use(_cb->_list, _cb, r[k], 0, u, 0); }
- (void)useHeap:(id<MTLHeap>)h { pear_use(_cb->_list, _cb, h, 0, MTLResourceUsageRead, 0); }
- (void)useHeaps:(const id<MTLHeap> *)h count:(NSUInteger)n { for (NSUInteger k = 0; k < n; k++) [self useHeap:h[k]]; }
@end

@implementation PearMTLRenderCommandEncoder (More)
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u { pear_use(_l, _cb, r, 1, u, 3); }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s { pear_use(_l, _cb, r, 1, u, s); }
- (void)useResources:(const id<MTLResource> *)r count:(NSUInteger)n usage:(MTLResourceUsage)u { for (NSUInteger k = 0; k < n; k++) pear_use(_l, _cb, r[k], 1, u, 3); }
- (void)useResources:(const id<MTLResource> *)r count:(NSUInteger)n usage:(MTLResourceUsage)u stages:(MTLRenderStages)s { for (NSUInteger k = 0; k < n; k++) pear_use(_l, _cb, r[k], 1, u, s); }
- (void)useHeap:(id<MTLHeap>)h { pear_use(_l, _cb, h, 1, MTLResourceUsageRead, 3); }
- (void)useHeap:(id<MTLHeap>)h stages:(MTLRenderStages)s { pear_use(_l, _cb, h, 1, MTLResourceUsageRead, s); }
- (void)setVertexTextures:(const id<MTLTexture> *)ts withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_texture:ts[k] index:r.location + k stage:1]; }
- (void)setVertexSamplerStates:(const id<MTLSamplerState> *)ss withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_sampler:ss[k] index:r.location + k stage:1]; }
- (void)setFragmentTexture:(id<MTLTexture>)t atTextureIndex:(NSUInteger)ti samplerState:(id<MTLSamplerState>)s atSamplerIndex:(NSUInteger)si { [self pear_texture:t index:ti stage:2]; [self pear_sampler:s index:si stage:2]; }
- (void)setLineWidth:(float)w { pmw_rec(_l, PMWC_SET_LINE_WIDTH, &w, 4); }
- (void)drawPrimitives:(MTLPrimitiveType)p indirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)off
{ [_cb pear_keep:b]; struct { uint32_t p, pad; uint64_t b, off; } a = { (uint32_t)p, 0, ((PearMTLBuffer *)b)->_h, off }; pmw_rec(_l, PMWC_DRAW_INDIRECT, &a, sizeof a); }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexType:(MTLIndexType)t indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)io indirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)off
{ [_cb pear_keep:ib]; [_cb pear_keep:b]; struct { uint32_t p, t; uint64_t ib, io, b, off; } a = { (uint32_t)p, (uint32_t)t, ((PearMTLBuffer *)ib)->_h, io, ((PearMTLBuffer *)b)->_h, off }; pmw_rec(_l, PMWC_DRAW_INDEXED_INDIRECT, &a, sizeof a); }
@end

/* ---- argument encoders: the helper knows the layout and writes into the argument buffer, which both processes see ---- */
@interface PearMTLArgumentEncoder : NSObject <MTLArgumentEncoder>
{ @public id<MTLDevice> _device; NSString *_label; uint64_t _h; NSUInteger _length, _alignment, _offset; id<MTLBuffer> _buffer; }
@end
@implementation PearMTLArgumentEncoder
- (void)dealloc { pmw_release(_h); [(id)_buffer release]; [_label release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (NSUInteger)encodedLength { return _length; }
- (NSUInteger)alignment { return _alignment; }
- (void)setArgumentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off { [(id)b retain]; [(id)_buffer release]; _buffer = b; _offset = off; }
- (void)setArgumentBuffer:(id<MTLBuffer>)b startOffset:(NSUInteger)start arrayElement:(NSUInteger)e { [self setArgumentBuffer:b offset:start + e * _length]; }
- (NSData *)pear_set:(uint32_t)kind index:(NSUInteger)i object:(uint64_t)h offset:(NSUInteger)off
{
	if (!_buffer) { say("PearMetalDriver: argument encoder without an argument buffer\n"); return nil; }
	struct { uint64_t enc, buf, at; uint32_t kind, index; uint64_t h, off; } a = { _h, ((PearMTLBuffer *)_buffer)->_h, _offset, kind, (uint32_t)i, h, off };
	NSData *r = nil; return pmw_send(PMW_ARGENC_SET, &a, sizeof a, &r, nil) == 0 ? r : nil;
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i { [self pear_set:0 index:i object:b ? ((PearMTLBuffer *)b)->_h : 0 offset:off]; }
- (void)setBuffers:(const id<MTLBuffer> *)b offsets:(const NSUInteger *)o withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setBuffer:b[k] offset:o[k] atIndex:r.location + k]; }
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [self pear_set:1 index:i object:t ? ((PearMTLTexture *)t)->_h : 0 offset:0]; }
- (void)setTextures:(const id<MTLTexture> *)t withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setTexture:t[k] atIndex:r.location + k]; }
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [self pear_set:2 index:i object:s ? ((PearMTLSamplerState *)s)->_h : 0 offset:0]; }
- (void)setSamplerStates:(const id<MTLSamplerState> *)s withRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setSamplerState:s[k] atIndex:r.location + k]; }
- (void *)constantDataAtIndex:(NSUInteger)i
{
	NSData *a = [self pear_set:3 index:i object:0 offset:0];
	return a ? (char *)((PearMTLBuffer *)_buffer)->_mem + pmw_u64(a, 0) : NULL;
}
- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)i { say("PearMetalDriver: nested argument encoders are not implemented\n"); return nil; }
@end
static PearMTLArgumentEncoder *pear_encoder(id<MTLDevice> dev, NSData *a)
{
	PearMTLArgumentEncoder *e = [[PearMTLArgumentEncoder alloc] init];
	e->_device = dev; e->_h = pmw_u64(a, 0); e->_length = pmw_u64(a, 8); e->_alignment = pmw_u64(a, 16); return e;
}
@implementation PearMTLFunction (More)
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)i
{
	struct { uint64_t f; uint32_t i; } __attribute__((packed)) q = { _h, (uint32_t)i }; NSData *a = nil;
	return pmw_send(PMW_ARGENC_NEW, &q, sizeof q, &a, nil) == 0 ? (id<MTLArgumentEncoder>)pear_encoder(_device, a) : nil;
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)i reflection:(id *)r { if (r) *r = nil; return [self newArgumentEncoderWithBufferIndex:i]; }
@end
@implementation PearMTLDevice (PearArguments)
- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)args
{
	uint32_t n = (uint32_t)args.count; NSMutableData *q = [NSMutableData dataWithBytes:&n length:4];
	for (MTLArgumentDescriptor *d in args) {
		uint32_t w[6] = { (uint32_t)d.dataType, (uint32_t)d.index, (uint32_t)d.arrayLength, (uint32_t)d.access, (uint32_t)d.textureType, (uint32_t)d.constantBlockAlignment };
		[q appendBytes:w length:sizeof w];
	}
	NSData *a = nil; return pmw_send(PMW_ARGENC_ARGS, q.bytes, q.length, &a, nil) == 0 ? (id<MTLArgumentEncoder>)pear_encoder(self, a) : nil;
}
@end

/* ---- the queue's and the command buffer's remaining SPI ---- */
@implementation PearMTLCommandQueue (More)
- (void)finish
{
	id<MTLCommandBuffer> b = [self commandBuffer]; [b commit]; [b waitUntilCompleted];
}
@end

/* ---- what the device says it can do.  Apple's base class answers from an accelerator that is not there (mostly "no", and some queries crash).  "Yes" is said
 * only for what a test of this repository runs on the helper's device (tests/features.m) ---- */
static uint64_t pear_memsize(void)
{
	static uint64_t m; size_t n = sizeof m;
	if (!m && sysctlbyname("hw.memsize", &m, &n, NULL, 0) != 0) m = 4ull << 30;
	return m;
}
@implementation PearMTLDevice (PearQueries)
- (BOOL)supportsInt64 { return YES; }
- (BOOL)supportsSIMDGroup { return YES; }
- (BOOL)supportsSIMDReduction { return YES; }
- (BOOL)supportsSIMDShuffleAndFill { return YES; }
- (BOOL)supportsNonUniformThreadgroupSize { return YES; }
- (BOOL)supportsIndirectDrawAndDispatch { return YES; }
- (BOOL)supportsBaseVertexInstanceDrawing { return YES; }
- (BOOL)supportsArgumentBuffers { return YES; }
- (BOOL)supportsArgumentBuffersTier2 { return YES; }
- (NSUInteger)argumentBuffersSupport { return 1 /* MTLArgumentBuffersTier2 */; }
- (BOOL)supportsResourceHeaps { return YES; }
- (BOOL)supportsReadWriteBufferArguments { return YES; }
- (BOOL)supportsReadWriteTextureArguments { return YES; }
- (NSUInteger)readWriteTextureSupport { return 2 /* MTLReadWriteTextureTier2 */; }
- (BOOL)supportsDepthClipMode { return YES; }
- (BOOL)supportsComputeMemoryBarrier { return YES; }
- (BOOL)supportsRenderMemoryBarrier { return YES; }
- (BOOL)supportsPlacementSparse { return NO; }
- (BOOL)supportsPrimitiveMotionBlur { return NO; }
- (BOOL)supportsFunctionPointers { return YES; }	/* compute: function handles and visible function tables (the helper's metal2vulkan-runtime) */
- (BOOL)supportsFunctionPointersFromRender { return YES; }	/* vertex and fragment stages too */
- (BOOL)supportsDynamicLibraries { return YES; }	/* newDynamicLibrary:, newDynamicLibraryWithURL:, the libraries of a library's compile options and preloadedLibraries (the helper's DynamicLibrary) */
- (uint64_t)recommendedMaxWorkingSetSize { return pear_memsize() / 4 * 3; }
- (uint64_t)sharedMemorySize { return pear_memsize(); }
@end

/* ---- binary archives.  A Mac's archive holds the machine code of the pipelines of the program's GPU, which nobody but Metal reads; ours holds what a program can
 * observe of it: which pipelines were added.  The file is ours (the magic below, then the keys, one a line) and is not read by Apple's Metal, as Apple's is
 * not read here: the machine code is of another GPU.  A key names a pipeline by its functions (compute: "C:kernel", render: "R:vertex|fragment"), so two functions of
 * the same name in two libraries are one pipeline to an archive here.  What a program is told is the same as on a Mac (tests/archive.m) ---- */
static NSString *const PearArchiveDomain = @"MTLBinaryArchiveDomain";
static const char PearArchiveMagic[8] = { 'P', 'E', 'A', 'R', 'B', 'A', '0', '1' };

@interface PearMTLBinaryArchive : NSObject <MTLBinaryArchive>
{ @public PearMTLDevice *_device; NSString *_label; NSMutableSet *_keys; }
@end
@implementation PearMTLBinaryArchive
- (void)dealloc { [_label release]; [_keys release]; [super dealloc]; }
- (id<MTLDevice>)device { return (id<MTLDevice>)_device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (BOOL)pear_add:(NSString *)key { @synchronized(self) { [_keys addObject:key]; } return YES; }
- (BOOL)pear_has:(NSString *)key { @synchronized(self) { return [_keys containsObject:key]; } }
- (BOOL)addComputePipelineFunctionsWithDescriptor:(id)d error:(NSError **)e { return [self pear_add:pear_compute_key(d)]; }
- (BOOL)addRenderPipelineFunctionsWithDescriptor:(id)d error:(NSError **)e { return [self pear_add:pear_render_key(d)]; }
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)e
{
	NSString *text; @synchronized(self) { text = [[[_keys allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"\n"]; }
	NSMutableData *d = [NSMutableData dataWithBytes:PearArchiveMagic length:sizeof PearArchiveMagic]; [d appendData:[text dataUsingEncoding:NSUTF8StringEncoding]];
	return [d writeToURL:url options:NSDataWritingAtomic error:e];
}
@end

NSString *pear_compute_key(id d) { id f = [d valueForKey:@"computeFunction"]; return [NSString stringWithFormat:@"C:%@", [f name]]; }
NSString *pear_render_key(id d) { id v = [d valueForKey:@"vertexFunction"], f = [d valueForKey:@"fragmentFunction"]; return [NSString stringWithFormat:@"R:%@|%@", [v name], [f name]]; }
/* what a pipeline does with the archives of its descriptor: with MTLPipelineOptionFailOnBinaryArchiveMiss (4) a pipeline that no archive holds is an error */
NSError *pear_archive_miss(id desc, MTLPipelineOption o, NSString *key)
{
	if (!(o & 4)) return nil;
	for (id a in [desc valueForKey:@"binaryArchives"] ?: @[]) if ([a isKindOfClass:[PearMTLBinaryArchive class]] && [(PearMTLBinaryArchive *)a pear_has:key]) return nil;
	return [NSError errorWithDomain:@"CompilerError" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"Compilation failed: the pipeline is not in the binary archives (MTLPipelineOptionFailOnBinaryArchiveMiss)" }];
}

@implementation PearMTLDevice (PearArchives)
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(id)d error:(NSError **)e
{
	PearMTLBinaryArchive *a = [[PearMTLBinaryArchive alloc] init]; a->_device = self; a->_keys = [[NSMutableSet alloc] init];
	NSURL *url = [d valueForKey:@"url"];
	if (url) {
		NSData *f = [NSData dataWithContentsOfURL:url]; NSArray *k = nil;
		if (f.length >= sizeof PearArchiveMagic && !memcmp(f.bytes, PearArchiveMagic, sizeof PearArchiveMagic))
			k = [[[[NSString alloc] initWithData:[f subdataWithRange:NSMakeRange(sizeof PearArchiveMagic, f.length - sizeof PearArchiveMagic)] encoding:NSUTF8StringEncoding] autorelease] componentsSeparatedByString:@"\n"];
		if (!k) {
			[a release];
			if (e) *e = [NSError errorWithDomain:PearArchiveDomain code:1 userInfo:@{ NSLocalizedDescriptionKey: f ? @"the file is not a binary archive" : @"the binary archive file cannot be read" }];
			return nil;
		}
		[a->_keys addObjectsFromArray:k];
	}
	return a;
}
@end

/* ---- indirect command buffers, filled on the CPU: a slot per command holds the helper records of that command (the ones an encoder would write), and an encoder
 * that executes the buffer appends the slots of the range to its own list.  Commands written by a GPU function (a kernel that encodes into the buffer) are not
 * implemented.  The resources a command names are held until the buffer is released ---- */
@interface PearICBKeeper : NSObject { @public NSMutableSet *_keep; }
@end
@implementation PearICBKeeper
- (instancetype)init { if ((self = [super init])) _keep = [[NSMutableSet alloc] init]; return self; }
- (void)dealloc { [_keep release]; [super dealloc]; }
- (void)pear_keep:(id)o { if (o) @synchronized(self) { [_keep addObject:o]; } }
@end

@interface PearMTLIndirectCommandBuffer : NSObject <MTLIndirectCommandBuffer>
{ @public id<MTLDevice> _device; NSString *_label; NSUInteger _size; BOOL _compute; NSMutableArray *_slots; PearICBKeeper *_keeper; MTLResourceOptions _options; }
@end

/* what a render command of the buffer does: the same records as the render encoder, which writes them into the slot of the command */
@interface PearMTLIndirectRenderCommand : NSObject <MTLIndirectRenderCommand>
{ @public PearMTLRenderCommandEncoder *_e; NSMutableData *_slot; }
@end
@implementation PearMTLIndirectRenderCommand
- (void)dealloc { [_e release]; [_slot release]; [super dealloc]; }
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)p { [_e setRenderPipelineState:p]; }
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [_e setVertexBuffer:b offset:o atIndex:i]; }
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [_e setFragmentBuffer:b offset:o atIndex:i]; }
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)ic baseInstance:(NSUInteger)bi { [_e drawPrimitives:p vertexStart:s vertexCount:n instanceCount:ic baseInstance:bi]; }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)ic baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi
{ [_e drawIndexedPrimitives:p indexCount:n indexType:t indexBuffer:ib indexBufferOffset:o instanceCount:ic baseVertex:bv baseInstance:bi]; }
- (void)reset { @synchronized(_slot) { [_slot setLength:0]; } }
@end

@interface PearMTLIndirectComputeCommand : NSObject <MTLIndirectComputeCommand>
{ @public PearICBKeeper *_keeper; NSMutableData *_slot; }
@end
@implementation PearMTLIndirectComputeCommand
- (void)dealloc { [_keeper release]; [_slot release]; [super dealloc]; }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)p { [_keeper pear_keep:p]; uint64_t h = ((PearMTLComputePipelineState *)p)->_h; pmw_rec(_slot, PMWC_SET_COMPUTE_PSO, &h, 8); }
- (void)setKernelBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i { [_keeper pear_keep:b]; struct { uint32_t st, idx; uint64_t h, off; } a = { 0, (uint32_t)i, b ? ((PearMTLBuffer *)b)->_h : 0, off }; pmw_rec(_slot, PMWC_SET_BUFFER, &a, sizeof a); }
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i { uint32_t a[2] = { (uint32_t)i, (uint32_t)n }; pmw_rec(_slot, PMWC_SET_TG_MEMORY, a, 8); }
- (void)concurrentDispatchThreadgroups:(MTLSize)g threadsPerThreadgroup:(MTLSize)t { uint64_t a[6] = { g.width, g.height, g.depth, t.width, t.height, t.depth }; pmw_rec(_slot, PMWC_DISPATCH_TGROUPS, a, sizeof a); }
- (void)concurrentDispatchThreads:(MTLSize)g threadsPerThreadgroup:(MTLSize)t { uint64_t a[6] = { g.width, g.height, g.depth, t.width, t.height, t.depth }; pmw_rec(_slot, PMWC_DISPATCH_THREADS, a, sizeof a); }
- (void)setBarrier {}
- (void)clearBarrier {}
- (void)setImageblockWidth:(NSUInteger)w height:(NSUInteger)h {}
- (void)reset { @synchronized(_slot) { [_slot setLength:0]; } }
@end

@implementation PearMTLIndirectCommandBuffer
- (void)dealloc { [_label release]; [_slots release]; [_keeper release]; [super dealloc]; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (NSUInteger)size { return _size; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode { return (_options >> 4) & 15; }
- (MTLCPUCacheMode)cpuCacheMode { return _options & 15; }
- (MTLHazardTrackingMode)hazardTrackingMode { return (_options >> 8) & 3; }
- (NSUInteger)allocatedSize { return _size * 64; }
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)s { return 1; }
- (void)makeAliasable {}
- (BOOL)isAliasable { return NO; }
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = (uint64_t)(uintptr_t)self; return r; }
- (void)resetWithRange:(NSRange)r { for (NSUInteger i = r.location; i < r.location + r.length && i < _size; i++) { NSMutableData *s = _slots[i]; @synchronized(s) { [s setLength:0]; } } }
- (id<MTLIndirectRenderCommand>)indirectRenderCommandAtIndex:(NSUInteger)i
{
	if (i >= _size || _compute) return nil;
	PearMTLIndirectRenderCommand *c = [[[PearMTLIndirectRenderCommand alloc] init] autorelease];
	c->_slot = [_slots[i] retain];
	PearMTLRenderCommandEncoder *e = [[PearMTLRenderCommandEncoder alloc] init];
	e->_cb = (PearMTLCommandBuffer *)_keeper; e->_own = [c->_slot retain]; e->_l = c->_slot; e->_wind = MTLWindingClockwise;
	c->_e = e;
	return c;
}
- (id<MTLIndirectComputeCommand>)indirectComputeCommandAtIndex:(NSUInteger)i
{
	if (i >= _size || !_compute) return nil;
	PearMTLIndirectComputeCommand *c = [[[PearMTLIndirectComputeCommand alloc] init] autorelease];
	c->_slot = [_slots[i] retain]; c->_keeper = [_keeper retain];
	return c;
}
/* the records of the range, for an encoder to append to its list; the resources of the buffer are kept by the command buffer */
- (void)pear_appendRange:(NSRange)r to:(NSMutableData *)l keep:(PearMTLCommandBuffer *)cb
{
	[cb pear_keep:self];
	@synchronized(_keeper) { for (id o in _keeper->_keep) [cb pear_keep:o]; }
	for (NSUInteger i = r.location; i < r.location + r.length && i < _size; i++) { NSMutableData *s = _slots[i]; @synchronized(s) { [l appendData:s]; } }
}
@end

/* the range an indirect buffer holds (location and length, 32 bits each), read when the command is encoded: it has to be a buffer the CPU can read */
static NSRange pear_icb_range(id<MTLBuffer> b, NSUInteger off)
{
	const uint32_t *p = (const uint32_t *)[(id)b contents];
	if (!p) { say("PearMetalDriver: an execution range in a buffer the CPU cannot read is not implemented\n"); return NSMakeRange(0, 0); }
	p = (const uint32_t *)((const char *)p + off);
	return NSMakeRange(p[0], p[1]);
}

@implementation PearMTLRenderCommandEncoder (PearICB)
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)b withRange:(NSRange)r { if ([(id)b isKindOfClass:[PearMTLIndirectCommandBuffer class]]) [(PearMTLIndirectCommandBuffer *)b pear_appendRange:r to:_l keep:_cb]; }
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)b indirectBuffer:(id<MTLBuffer>)ib indirectBufferOffset:(NSUInteger)off { [self executeCommandsInBuffer:b withRange:pear_icb_range(ib, off)]; }
@end
@implementation PearMTLComputeCommandEncoder (PearICB)
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)b withRange:(NSRange)r { if ([(id)b isKindOfClass:[PearMTLIndirectCommandBuffer class]]) [(PearMTLIndirectCommandBuffer *)b pear_appendRange:r to:_cb->_list keep:_cb]; }
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)b indirectBuffer:(id<MTLBuffer>)ib indirectBufferOffset:(NSUInteger)off { [self executeCommandsInBuffer:b withRange:pear_icb_range(ib, off)]; }
@end

@implementation PearMTLDevice (PearICB)
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(id)d maxCommandCount:(NSUInteger)n options:(MTLResourceOptions)o
{
	if (!n) return nil;
	NSUInteger types = [[d valueForKey:@"commandTypes"] unsignedIntegerValue];
	PearMTLIndirectCommandBuffer *b = [[PearMTLIndirectCommandBuffer alloc] init];
	b->_device = self; b->_size = n; b->_options = o; b->_compute = (types & (32 | 64)) != 0; b->_keeper = [[PearICBKeeper alloc] init];
	b->_slots = [[NSMutableArray alloc] init];
	for (NSUInteger i = 0; i < n; i++) [b->_slots addObject:[NSMutableData data]];
	return b;
}
@end

/* ---- function handles and visible function tables (compute): the table's words live in the helper (docs/HELPER-PROTOCOL.md, PMW_VFT_*) ---- */
@interface PearMTLFunctionHandle : NSObject <MTLFunctionHandle>
{ @public id _pso; id<MTLDevice> _dev; NSString *_name; uint64_t _h; MTLFunctionType _type; }
@end
@implementation PearMTLFunctionHandle
- (void)dealloc { pmw_release(_h); [_pso release]; [_name release]; [super dealloc]; }
- (MTLFunctionType)functionType { return _type; }
- (NSString *)name { return _name; }
- (id<MTLDevice>)device { return _dev; }
@end

@interface PearMTLVisibleFunctionTable : NSObject <MTLVisibleFunctionTable>
{ @public id _pso; id<MTLDevice> _dev; NSString *_label; uint64_t _h, _rid, _alloc; NSUInteger _count; NSMutableArray *_held; }
@end
@implementation PearMTLVisibleFunctionTable
- (void)dealloc { pmw_release(_h); [_pso release]; [_label release]; [_held release]; [super dealloc]; }
- (id<MTLDevice>)device { return _dev; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)l { [_label release]; _label = [l copy]; }
- (MTLResourceOptions)resourceOptions { return 512; }
- (MTLStorageMode)storageMode { return 0; }
- (MTLCPUCacheMode)cpuCacheMode { return 0; }
- (MTLHazardTrackingMode)hazardTrackingMode { return 2; }
- (NSUInteger)allocatedSize { return _alloc; }
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)s { return 2; }
- (void)makeAliasable {}
- (BOOL)isAliasable { return NO; }
- (MTLResourceID)gpuResourceID { MTLResourceID r; r._impl = _rid; return r; }
- (void)setFunction:(id<MTLFunctionHandle>)f atIndex:(NSUInteger)i { [self setFunctions:&f withRange:NSMakeRange(i, 1)]; }
- (void)setFunctions:(const id<MTLFunctionHandle> *)fs withRange:(NSRange)r
{
	if (r.location + r.length > _count) { say("PearMetalDriver: setFunctions: range past the table\n"); return; }
	NSMutableData *q = [NSMutableData dataWithBytes:&_h length:8]; uint32_t w[2] = { (uint32_t)r.location, (uint32_t)r.length }; [q appendBytes:w length:8];
	for (NSUInteger k = 0; k < r.length; k++) {
		uint64_t h = fs[k] ? ((PearMTLFunctionHandle *)fs[k])->_h : 0; [q appendBytes:&h length:8];
		@synchronized(self) { if (fs[k]) [_held addObject:fs[k]]; }	/* a handle named by an entry lives as long as the table */
	}
	NSData *a = nil; if (pmw_send(PMW_VFT_SET, q.bytes, q.length, &a, nil) != 0) say("PearMetalDriver: setFunctions: refused by the helper\n");
}
@end

@implementation PearMTLComputePipelineState (PearTables)
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)f
{
	if (![(id)f isKindOfClass:[PearMTLFunction class]]) return nil;
	uint64_t q[2] = { _h, ((PearMTLFunction *)f)->_h }; NSData *a = nil;
	if (pmw_send(PMW_FUNCTION_HANDLE, q, sizeof q, &a, nil) != 0 || !pmw_u32(a, 0)) return nil;
	PearMTLFunctionHandle *h = [[PearMTLFunctionHandle alloc] init]; h->_pso = [self retain]; h->_dev = _device; h->_h = pmw_u64(a, 4); h->_name = [((PearMTLFunction *)f)->_name copy]; h->_type = ((PearMTLFunction *)f)->_type;
	return [h autorelease];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)d
{
	uint64_t q[2] = { _h, d.functionCount }; NSData *a = nil;
	if (pmw_send(PMW_VFT_NEW, q, sizeof q, &a, nil) != 0) return nil;
	PearMTLVisibleFunctionTable *t = [[PearMTLVisibleFunctionTable alloc] init]; t->_pso = [self retain]; t->_dev = _device; t->_h = pmw_u64(a, 0); t->_rid = pmw_u64(a, 8); t->_alloc = pmw_u64(a, 16);
	t->_count = d.functionCount; t->_held = [[NSMutableArray alloc] init];
	return t;
}
@end

@implementation PearMTLComputeCommandEncoder (PearTables)
- (void)setVisibleFunctionTable:(id<MTLVisibleFunctionTable>)t atBufferIndex:(NSUInteger)i
{
	[_cb pear_keep:t]; struct { uint32_t st, idx; uint64_t h; } a = { 0, (uint32_t)i, t ? ((PearMTLVisibleFunctionTable *)t)->_h : 0 }; pmw_rec(_cb->_list, PMWC_SET_VFT, &a, sizeof a);
}
- (void)setVisibleFunctionTables:(const id<MTLVisibleFunctionTable> *)ts withBufferRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self setVisibleFunctionTable:ts[k] atBufferIndex:r.location + k]; }
@end

/* the render stages of a render pipeline: functionHandleWithFunction:stage: and newVisibleFunctionTableWithDescriptor:stage: (one stage: vertex 1 or fragment 2) */
@implementation PearMTLRenderPipelineState (PearTables)
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)f stage:(NSUInteger)stage
{
	if (![(id)f isKindOfClass:[PearMTLFunction class]]) return nil;
	struct { uint64_t p, f; uint32_t st; } q = { _h, ((PearMTLFunction *)f)->_h, (uint32_t)stage }; NSData *a = nil;
	if (pmw_send(PMW_FUNCTION_HANDLE, &q, 20, &a, nil) != 0 || !pmw_u32(a, 0)) return nil;
	PearMTLFunctionHandle *h = [[PearMTLFunctionHandle alloc] init]; h->_pso = [self retain]; h->_dev = _device; h->_h = pmw_u64(a, 4); h->_name = [((PearMTLFunction *)f)->_name copy]; h->_type = ((PearMTLFunction *)f)->_type;
	return [h autorelease];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)d stage:(NSUInteger)stage
{
	struct { uint64_t p, n; uint32_t st; } q = { _h, d.functionCount, (uint32_t)stage }; NSData *a = nil;
	if (pmw_send(PMW_VFT_NEW, &q, 20, &a, nil) != 0) return nil;
	PearMTLVisibleFunctionTable *t = [[PearMTLVisibleFunctionTable alloc] init]; t->_pso = [self retain]; t->_dev = _device; t->_h = pmw_u64(a, 0); t->_rid = pmw_u64(a, 8); t->_alloc = pmw_u64(a, 16);
	t->_count = d.functionCount; t->_held = [[NSMutableArray alloc] init];
	return t;
}
@end

@implementation PearMTLRenderCommandEncoder (PearTables)
- (void)pear_vft:(id<MTLVisibleFunctionTable>)t index:(NSUInteger)i stage:(uint32_t)st
{
	[_cb pear_keep:t]; struct { uint32_t st, idx; uint64_t h; } a = { st, (uint32_t)i, t ? ((PearMTLVisibleFunctionTable *)t)->_h : 0 }; pmw_rec(_l, PMWC_SET_VFT, &a, sizeof a);
}
- (void)setVertexVisibleFunctionTable:(id<MTLVisibleFunctionTable>)t atBufferIndex:(NSUInteger)i { [self pear_vft:t index:i stage:1]; }
- (void)setFragmentVisibleFunctionTable:(id<MTLVisibleFunctionTable>)t atBufferIndex:(NSUInteger)i { [self pear_vft:t index:i stage:2]; }
- (void)setVertexVisibleFunctionTables:(const id<MTLVisibleFunctionTable> *)ts withBufferRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_vft:ts[k] index:r.location + k stage:1]; }
- (void)setFragmentVisibleFunctionTables:(const id<MTLVisibleFunctionTable> *)ts withBufferRange:(NSRange)r { for (NSUInteger k = 0; k < r.length; k++) [self pear_vft:ts[k] index:r.location + k stage:2]; }
@end
