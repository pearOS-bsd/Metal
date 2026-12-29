/* compat/Metal/Metal.h: the declarations of the Metal API that PearMetalDriver.m uses, for a build on FreeBSD (build-bsd.sh) where Apple's SDK is not.
 * Written for pearOS (BSD-2-Clause) from the public ABI: the names, the numeric values of the enumerations and the layouts of the structures are the ones every
 * Metal program depends on; nothing here is copied from Apple's headers.  The real Metal.framework (from the owner's Mac, at run time) provides the classes and
 * protocols; the bundle is linked with -undefined dynamic_lookup. */
#ifndef PEAR_COMPAT_METAL_H
#define PEAR_COMPAT_METAL_H
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

typedef NSUInteger MTLPixelFormat;
enum {
	MTLPixelFormatInvalid = 0, MTLPixelFormatA8Unorm = 1,
	MTLPixelFormatR8Unorm = 10, MTLPixelFormatR8Unorm_sRGB = 11, MTLPixelFormatR8Snorm = 12, MTLPixelFormatR8Uint = 13, MTLPixelFormatR8Sint = 14,
	MTLPixelFormatR16Unorm = 20, MTLPixelFormatR16Snorm = 22, MTLPixelFormatR16Uint = 23, MTLPixelFormatR16Sint = 24, MTLPixelFormatR16Float = 25,
	MTLPixelFormatRG8Unorm = 30, MTLPixelFormatRG8Unorm_sRGB = 31, MTLPixelFormatRG8Snorm = 32, MTLPixelFormatRG8Uint = 33, MTLPixelFormatRG8Sint = 34,
	MTLPixelFormatR32Uint = 53, MTLPixelFormatR32Sint = 54, MTLPixelFormatR32Float = 55,
	MTLPixelFormatRG16Unorm = 60, MTLPixelFormatRG16Snorm = 62, MTLPixelFormatRG16Uint = 63, MTLPixelFormatRG16Sint = 64, MTLPixelFormatRG16Float = 65,
	MTLPixelFormatRGBA8Unorm = 70, MTLPixelFormatRGBA8Unorm_sRGB = 71, MTLPixelFormatRGBA8Snorm = 72, MTLPixelFormatRGBA8Uint = 73, MTLPixelFormatRGBA8Sint = 74,
	MTLPixelFormatBGRA8Unorm = 80, MTLPixelFormatBGRA8Unorm_sRGB = 81,
	MTLPixelFormatRGB10A2Unorm = 90, MTLPixelFormatRGB10A2Uint = 91, MTLPixelFormatRG11B10Float = 92, MTLPixelFormatRGB9E5Float = 93, MTLPixelFormatBGR10A2Unorm = 94,
	MTLPixelFormatRG32Uint = 103, MTLPixelFormatRG32Sint = 104, MTLPixelFormatRG32Float = 105,
	MTLPixelFormatRGBA16Unorm = 110, MTLPixelFormatRGBA16Snorm = 112, MTLPixelFormatRGBA16Uint = 113, MTLPixelFormatRGBA16Sint = 114, MTLPixelFormatRGBA16Float = 115,
	MTLPixelFormatRGBA32Uint = 123, MTLPixelFormatRGBA32Sint = 124, MTLPixelFormatRGBA32Float = 125,
	MTLPixelFormatDepth16Unorm = 250, MTLPixelFormatDepth32Float = 252, MTLPixelFormatStencil8 = 253, MTLPixelFormatDepth24Unorm_Stencil8 = 255, MTLPixelFormatDepth32Float_Stencil8 = 260,
};
typedef NSUInteger MTLResourceOptions, MTLStorageMode, MTLCPUCacheMode, MTLHazardTrackingMode, MTLPurgeableState, MTLTextureType, MTLTextureUsage, MTLResourceUsage,
	MTLRenderStages, MTLBarrierScope, MTLPrimitiveType, MTLIndexType, MTLCullMode, MTLWinding, MTLTriangleFillMode, MTLDepthClipMode, MTLVisibilityResultMode,
	MTLCommandBufferStatus, MTLCommandBufferErrorOption, MTLDispatchType, MTLFunctionType, MTLFunctionOptions, MTLLibraryType, MTLPatchType, MTLPipelineOption,
	MTLLoadAction, MTLStoreAction, MTLBlendFactor, MTLBlendOperation, MTLColorWriteMask, MTLCompareFunction, MTLSamplerMinMagFilter, MTLSamplerMipFilter,
	MTLSamplerAddressMode, MTLSamplerBorderColor, MTLVertexFormat, MTLVertexStepFunction;
typedef NSInteger MTLGPUFamily;
typedef NSUInteger MTLDataType, MTLBindingAccess, MTLHeapType, MTLSparsePageSize;
typedef uint8_t MTLTextureSwizzle;
typedef struct { MTLTextureSwizzle red, green, blue, alpha; } MTLTextureSwizzleChannels;
typedef struct { NSUInteger size, align; } MTLSizeAndAlign;
enum { MTLResourceUsageRead = 1, MTLResourceUsageWrite = 2 };
enum { MTLBarrierScopeBuffers = 1, MTLBarrierScopeTextures = 2, MTLBarrierScopeRenderTargets = 4 };
enum { MTLRenderStageVertex = 1, MTLRenderStageFragment = 2 };
enum { MTLPurgeableStateKeepCurrent = 1, MTLPurgeableStateNonVolatile = 2, MTLPurgeableStateVolatile = 3, MTLPurgeableStateEmpty = 4 };
enum { MTLCommandBufferStatusNotEnqueued = 0, MTLCommandBufferStatusEnqueued = 1, MTLCommandBufferStatusCommitted = 2, MTLCommandBufferStatusScheduled = 3, MTLCommandBufferStatusCompleted = 4, MTLCommandBufferStatusError = 5 };
enum { MTLTextureType1D = 0, MTLTextureType1DArray = 1, MTLTextureType2D = 2, MTLTextureType2DArray = 3, MTLTextureType2DMultisample = 4, MTLTextureTypeCube = 5, MTLTextureTypeCubeArray = 6, MTLTextureType3D = 7 };
enum { MTLWindingClockwise = 0, MTLWindingCounterClockwise = 1 };
enum { MTLVertexFormatInvalid = 0 };
enum { MTLPatchTypeNone = 0 };
enum { MTLLibraryTypeExecutable = 0, MTLLibraryTypeDynamic = 1 };
enum { MTLFunctionOptionNone = 0 };
enum { MTLDispatchTypeSerial = 0, MTLDispatchTypeConcurrent = 1 };
enum { MTLCommandBufferErrorOptionNone = 0 };
enum { MTLGPUFamilyCommon1 = 3001, MTLGPUFamilyCommon2 = 3002, MTLGPUFamilyCommon3 = 3003, MTLGPUFamilyMac1 = 2001, MTLGPUFamilyMac2 = 2002, MTLGPUFamilyMetal3 = 5001 };

typedef struct { NSUInteger width, height, depth; } MTLSize;
typedef struct { NSUInteger x, y, z; } MTLOrigin;
typedef struct { MTLOrigin origin; MTLSize size; } MTLRegion;
typedef struct { double originX, originY, width, height, znear, zfar; } MTLViewport;
typedef struct { NSUInteger x, y, width, height; } MTLScissorRect;
typedef struct { double red, green, blue, alpha; } MTLClearColor;
typedef struct { uint64_t _impl; } MTLResourceID;
static inline MTLSize MTLSizeMake(NSUInteger w, NSUInteger h, NSUInteger d) { MTLSize s = { w, h, d }; return s; }
static inline MTLOrigin MTLOriginMake(NSUInteger x, NSUInteger y, NSUInteger z) { MTLOrigin o = { x, y, z }; return o; }

extern NSString *const MTLLibraryErrorDomain;
extern NSString *const MTLCommandBufferErrorDomain;

@protocol MTLDevice, MTLBuffer, MTLTexture, MTLCommandQueue, MTLCommandBuffer, MTLFunction, MTLLibrary, MTLSamplerState, MTLFence, MTLDrawable, MTLHeap,
	MTLComputePipelineState, MTLRenderPipelineState, MTLDepthStencilState, MTLComputeCommandEncoder, MTLRenderCommandEncoder, MTLBlitCommandEncoder,
	MTLLogContainer, MTLResource, MTLCommandEncoder, MTLEvent, MTLSharedEvent, MTLArgumentEncoder, MTLIndirectCommandBuffer, MTLCounterSampleBuffer, MTLBinaryArchive,
	MTLFunctionHandle, MTLDynamicLibrary, MTLRasterizationRateMap, MTLAccelerationStructure, MTLIntersectionFunctionTable, MTLVisibleFunctionTable, MTLParallelRenderCommandEncoder,
	MTLResourceStateCommandEncoder, MTLAccelerationStructureCommandEncoder;
@protocol MTLResource <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLDynamicLibrary <NSObject> @property(copy, nullable) NSString *label; @property(readonly) id<MTLDevice> device; @property(readonly) NSString *installName; - (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error; @end
@protocol MTLBuffer <MTLResource> @end
@protocol MTLTexture <MTLResource> @end
@protocol MTLDevice <NSObject> @end
@protocol MTLCommandQueue <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLCommandBuffer <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLFunction <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLLibrary <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLSamplerState <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLFence <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLDrawable <NSObject> - (void)present; - (void)presentAtTime:(double)t; - (void)presentAfterMinimumDuration:(double)d; @end
@protocol MTLHeap <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLEvent <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLSharedEvent <MTLEvent> @end
@protocol MTLArgumentEncoder <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLComputePipelineState <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLRenderPipelineState <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLDepthStencilState <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLCommandEncoder <NSObject> @property(readonly) id<MTLDevice> device; @end
@protocol MTLComputeCommandEncoder <MTLCommandEncoder> @end
@protocol MTLRenderCommandEncoder <MTLCommandEncoder> @end
@protocol MTLBlitCommandEncoder <MTLCommandEncoder> @end
@protocol MTLParallelRenderCommandEncoder <MTLCommandEncoder> @end
@protocol MTLBinaryArchive <NSObject> @end
@protocol MTLIndirectCommandBuffer <MTLResource> @end
@protocol MTLIndirectRenderCommand <NSObject> @end
@protocol MTLIndirectComputeCommand <NSObject> @end
@protocol MTLLogContainer <NSObject> @end
typedef void (^MTLCommandBufferHandler)(id<MTLCommandBuffer>);
typedef void (^MTLNewLibraryCompletionHandler)(id<MTLLibrary>, NSError *);
typedef id MTLAutoreleasedComputePipelineReflection;
typedef id MTLAutoreleasedRenderPipelineReflection;
typedef void (^MTLNewRenderPipelineStateCompletionHandler)(id<MTLRenderPipelineState>, NSError *);
typedef void (^MTLNewComputePipelineStateCompletionHandler)(id<MTLComputePipelineState>, NSError *);

/* the descriptor classes: the properties the driver reads */
@interface MTLTextureDescriptor : NSObject <NSCopying>
@property MTLTextureType textureType; @property MTLPixelFormat pixelFormat; @property NSUInteger width, height, depth, mipmapLevelCount, sampleCount, arrayLength;
@property MTLResourceOptions resourceOptions; @property MTLStorageMode storageMode; @property MTLTextureUsage usage;
@property MTLCPUCacheMode cpuCacheMode; @property MTLHazardTrackingMode hazardTrackingMode;
@end
@interface MTLSamplerDescriptor : NSObject <NSCopying>
@property MTLSamplerMinMagFilter minFilter, magFilter; @property MTLSamplerMipFilter mipFilter; @property NSUInteger maxAnisotropy;
@property MTLSamplerAddressMode sAddressMode, tAddressMode, rAddressMode; @property MTLSamplerBorderColor borderColor; @property BOOL normalizedCoordinates;
@property float lodMinClamp, lodMaxClamp; @property MTLCompareFunction compareFunction;
@end
@interface MTLFunctionConstantValues : NSObject <NSCopying> @end
@interface MTLFunctionDescriptor : NSObject <NSCopying> @property(copy) NSString *name, *specializedName; @property(copy) MTLFunctionConstantValues *constantValues; @end
@class MTLLinkedFunctions;
@interface MTLComputePipelineDescriptor : NSObject <NSCopying> @property(strong) id<MTLFunction> computeFunction; @property(copy) MTLLinkedFunctions *linkedFunctions; @property(copy) NSArray *preloadedLibraries; @end
@interface MTLVertexAttributeDescriptor : NSObject <NSCopying> @property MTLVertexFormat format; @property NSUInteger offset, bufferIndex; @end
@interface MTLVertexBufferLayoutDescriptor : NSObject <NSCopying> @property NSUInteger stride, stepRate; @property MTLVertexStepFunction stepFunction; @end
@interface MTLVertexAttributeDescriptorArray : NSObject - (MTLVertexAttributeDescriptor *)objectAtIndexedSubscript:(NSUInteger)i; @end
@interface MTLVertexBufferLayoutDescriptorArray : NSObject - (MTLVertexBufferLayoutDescriptor *)objectAtIndexedSubscript:(NSUInteger)i; @end
@interface MTLVertexDescriptor : NSObject <NSCopying> @property(readonly) MTLVertexAttributeDescriptorArray *attributes; @property(readonly) MTLVertexBufferLayoutDescriptorArray *layouts; @end
@interface MTLRenderPipelineColorAttachmentDescriptor : NSObject <NSCopying>
@property MTLPixelFormat pixelFormat; @property(getter=isBlendingEnabled) BOOL blendingEnabled;
@property MTLBlendFactor sourceRGBBlendFactor, destinationRGBBlendFactor, sourceAlphaBlendFactor, destinationAlphaBlendFactor;
@property MTLBlendOperation rgbBlendOperation, alphaBlendOperation; @property MTLColorWriteMask writeMask;
@end
@interface MTLRenderPipelineColorAttachmentDescriptorArray : NSObject - (MTLRenderPipelineColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i; @end
@protocol MTLFunctionHandle <NSObject> @property(readonly) MTLFunctionType functionType; @property(readonly) NSString *name; @property(readonly) id<MTLDevice> device; @end
@interface MTLVisibleFunctionTableDescriptor : NSObject <NSCopying> @property NSUInteger functionCount; + (MTLVisibleFunctionTableDescriptor *)visibleFunctionTableDescriptor; @end
@protocol MTLVisibleFunctionTable <MTLResource> - (void)setFunction:(id<MTLFunctionHandle>)f atIndex:(NSUInteger)i; - (void)setFunctions:(const id<MTLFunctionHandle> *)fs withRange:(NSRange)r; @end
@interface MTLLinkedFunctions : NSObject <NSCopying> @property(copy) NSArray *functions, *binaryFunctions, *privateFunctions; @property(copy) NSDictionary *groups; @end
@interface MTLRenderPipelineDescriptor : NSObject <NSCopying>
@property(strong) id<MTLFunction> vertexFunction, fragmentFunction; @property(copy) MTLVertexDescriptor *vertexDescriptor;
@property(readonly) MTLRenderPipelineColorAttachmentDescriptorArray *colorAttachments;
@property MTLPixelFormat depthAttachmentPixelFormat, stencilAttachmentPixelFormat; @property NSUInteger rasterSampleCount, sampleCount;
@property(copy) MTLLinkedFunctions *vertexLinkedFunctions, *fragmentLinkedFunctions;
@property(copy) NSArray *vertexPreloadedLibraries, *fragmentPreloadedLibraries;
@end
@interface MTLRenderPassAttachmentDescriptor : NSObject <NSCopying>
@property(strong) id<MTLTexture> texture; @property NSUInteger level, slice; @property MTLLoadAction loadAction; @property MTLStoreAction storeAction;
@end
@interface MTLRenderPassColorAttachmentDescriptor : MTLRenderPassAttachmentDescriptor @property MTLClearColor clearColor; @end
@interface MTLRenderPassDepthAttachmentDescriptor : MTLRenderPassAttachmentDescriptor @property double clearDepth; @end
@interface MTLRenderPassStencilAttachmentDescriptor : MTLRenderPassAttachmentDescriptor @property uint32_t clearStencil; @end
@interface MTLRenderPassColorAttachmentDescriptorArray : NSObject - (MTLRenderPassColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i; @end
@interface MTLRenderPassDescriptor : NSObject <NSCopying>
@property(readonly) MTLRenderPassColorAttachmentDescriptorArray *colorAttachments; @property(copy) MTLRenderPassDepthAttachmentDescriptor *depthAttachment;
@property(copy) MTLRenderPassStencilAttachmentDescriptor *stencilAttachment;
@end
@interface MTLStencilDescriptor : NSObject <NSCopying>
@property NSUInteger stencilCompareFunction, stencilFailureOperation, depthFailureOperation, depthStencilPassOperation;
@property uint32_t readMask, writeMask;
@end
@interface MTLDepthStencilDescriptor : NSObject <NSCopying>
@property NSUInteger depthCompareFunction;
@property(getter=isDepthWriteEnabled) BOOL depthWriteEnabled;
@property(copy) MTLStencilDescriptor *frontFaceStencil, *backFaceStencil;
@end
@interface MTLCommandBufferDescriptor : NSObject <NSCopying> @end
@interface MTLHeapDescriptor : NSObject <NSCopying>
@property NSUInteger size; @property MTLStorageMode storageMode; @property MTLCPUCacheMode cpuCacheMode; @property MTLHazardTrackingMode hazardTrackingMode; @property MTLHeapType type;
@end
@interface MTLArgumentDescriptor : NSObject <NSCopying>
@property MTLDataType dataType; @property NSUInteger index, arrayLength, constantBlockAlignment; @property MTLBindingAccess access; @property MTLTextureType textureType;
@end
@interface MTLSharedEventListener : NSObject @property(readonly) dispatch_queue_t dispatchQueue; @end
@interface MTLSharedEventHandle : NSObject @end
@interface MTLCompileOptions : NSObject <NSCopying>
@property(copy) NSDictionary *preprocessorMacros; @property BOOL fastMathEnabled; @property NSInteger mathMode; @property NSUInteger languageVersion; @property NSInteger libraryType; @property(copy) NSString *installName; @property(copy) NSArray *libraries;
@end
@interface MTLComputePassDescriptor : NSObject <NSCopying> @end
@interface MTLBlitPassDescriptor : NSObject <NSCopying> @end
#endif
