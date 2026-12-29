/* What a program sees when there is no usable GPU, or when it goes away under it: MTLCreateSystemDefaultDevice answers nil (no helper, or no Vulkan device),
 * and a command buffer committed after the helper died ends with an error instead of hanging or killing the program (SIGPIPE).
 * helpergone [SECONDS]: with SECONDS the program waits that long between two command buffers (kill the helper meanwhile).  On a Mac both succeed.
 * clang -fobjc-arc -framework Metal -framework Foundation -o helpergone helpergone.m */
#import <Metal/Metal.h>
#include <unistd.h>
#include <stdio.h>

static void run(id<MTLDevice> dev, id<MTLCommandQueue> q, const char *what)
{
	id<MTLBuffer> b = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	[e fillBuffer:b range:NSMakeRange(0, 64) value:7];
	[e endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	printf("helpergone: %s: status %lu error %s byte %d\n", what, (unsigned long)cb.status, cb.error ? "yes" : "no", b ? ((const unsigned char *)b.contents)[0] : -1);
	fflush(stdout);
}

int main(int argc, char **argv)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("helpergone: device %s, all devices %lu\n", dev ? "yes" : "nil", (unsigned long)MTLCopyAllDevices().count);
		fflush(stdout);
		if (!dev) return 0;
		id<MTLCommandQueue> q = [dev newCommandQueue];
		run(dev, q, "first");
		if (argc > 1) { sleep((unsigned)atoi(argv[1])); run(dev, q, "second"); run(dev, q, "third"); }
		printf("helpergone: done\n");
	}
	return 0;
}
