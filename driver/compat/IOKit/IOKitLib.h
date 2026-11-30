/* compat/IOKit/IOKitLib.h: the IOKit calls PearMetalDriver.m makes (public C API; bound at run time). pearOS, BSD-2-Clause. */
#ifndef PEAR_COMPAT_IOKITLIB_H
#define PEAR_COMPAT_IOKITLIB_H
#include <mach/mach.h>
typedef mach_port_t io_object_t; typedef io_object_t io_registry_entry_t;
extern kern_return_t IORegistryEntryGetRegistryEntryID(io_registry_entry_t entry, uint64_t *entryID);
#endif
