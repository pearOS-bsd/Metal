/* counters: what a program can ask of the device about counters, timestamps and occlusion queries (same lines on a Mac and on pearOS).
 * Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/counters.m -o counters */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("counters: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSArray *sets = dev.counterSets;
		printf("counters: counter sets: %lu\n", (unsigned long)sets.count);
		for (id<MTLCounterSet> s in sets) printf("counters: set %s with %lu counters\n", s.name.UTF8String, (unsigned long)s.counters.count);
		for (int p = 0; p <= 4; p++) printf("counters: sampling at point %d: %s\n", p, [dev supportsCounterSampling:(MTLCounterSamplingPoint)p] ? "yes" : "no");
		MTLTimestamp cpu0 = 0, gpu0 = 0, cpu1 = 0, gpu1 = 0;
		[dev sampleTimestamps:&cpu0 gpuTimestamp:&gpu0]; usleep(20000); [dev sampleTimestamps:&cpu1 gpuTimestamp:&gpu1];
		printf("counters: timestamps move forward: cpu %s, gpu %s\n", cpu1 > cpu0 ? "yes" : "no", gpu1 > gpu0 ? "yes" : "no");
		id<MTLCommandQueue> q = [dev newCommandQueue]; id<MTLCommandBuffer> cb = [q commandBuffer]; [cb commit]; [cb waitUntilCompleted];
		printf("counters: an empty command buffer: status %ld, GPU time ordered: %s, kernel time ordered: %s\n", (long)cb.status,
			cb.GPUEndTime >= cb.GPUStartTime ? "yes" : "no", cb.kernelEndTime >= cb.kernelStartTime ? "yes" : "no");
		printf("counters: GPUStartTime is %s\n", cb.GPUStartTime > 0 ? "set" : "zero");
	}
	return 0;
}
