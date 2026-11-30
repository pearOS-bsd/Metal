/* compat/IOSurface/IOSurface.h: the IOSurface functions PearMetalDriver.m calls (public C API; bound at run time to the real IOSurface.framework). pearOS, BSD-2-Clause. */
#ifndef PEAR_COMPAT_IOSURFACE_H
#define PEAR_COMPAT_IOSURFACE_H
#include <CoreFoundation/CoreFoundation.h>
typedef uint32_t IOSurfaceID;
extern IOSurfaceID IOSurfaceGetID(IOSurfaceRef);
extern void *IOSurfaceGetBaseAddress(IOSurfaceRef);
extern void *IOSurfaceGetBaseAddressOfPlane(IOSurfaceRef, size_t);
extern size_t IOSurfaceGetAllocSize(IOSurfaceRef);
extern size_t IOSurfaceGetBytesPerRow(IOSurfaceRef);
extern size_t IOSurfaceGetBytesPerRowOfPlane(IOSurfaceRef, size_t);
extern size_t IOSurfaceGetPlaneCount(IOSurfaceRef);
#endif
