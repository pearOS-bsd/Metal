/* archive: binary archives (MTLBinaryArchive) as a program sees them: made empty, filled with a pipeline, written to a file, read back, and what a pipeline
 * does with FailOnBinaryArchiveMiss.  Each line says what the API answered (the same on a Mac and on pearOS: a Mac's archive holds machine code, ours holds the
 * names, the file is opaque to a program either way).  Build on a Mac: clang -fobjc-arc -framework Foundation -framework Metal tests/archive.m -o archive */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static int bad;
static void say(const char *what, BOOL ok, NSError *e)
{
	printf("archive: %s: %s%s%s\n", what, ok ? "yes" : "no", e ? ", error " : "", e ? [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code].UTF8String : "");
}

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		printf("archive: device %s\n", dev ? dev.name.UTF8String : "(none)");
		if (!dev) return 1;
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void k1(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = 1; }\n"
			"kernel void k2(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = 2; }\n" options:nil error:&e];
		MTLComputePipelineDescriptor *d1 = [MTLComputePipelineDescriptor new], *d2 = [MTLComputePipelineDescriptor new];
		d1.computeFunction = [lib newFunctionWithName:@"k1"]; d2.computeFunction = [lib newFunctionWithName:@"k2"];
		NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"archive-test-%d.bin", getpid()]];
		NSURL *url = [NSURL fileURLWithPath:path];
		[[NSFileManager defaultManager] removeItemAtURL:url error:nil];

		MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
		e = nil; id<MTLBinaryArchive> a = [dev newBinaryArchiveWithDescriptor:ad error:&e];
		say("an empty archive is made", a != nil, e); bad += !a;
		if (!a) return 1;
		printf("archive: its device is the device: %s\n", a.device == dev ? "yes" : "no");
		a.label = @"mine"; printf("archive: label: %s\n", a.label.UTF8String);

		e = nil; BOOL r = [a addComputePipelineFunctionsWithDescriptor:d1 error:&e]; say("a compute pipeline is added", r, e);
		e = nil; r = [a addComputePipelineFunctionsWithDescriptor:d1 error:&e]; say("the same one again", r, e);
		e = nil; r = [a serializeToURL:url error:&e]; say("serialized", r, e);
		NSDictionary *at = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
		printf("archive: the file has bytes: %s\n", [at fileSize] > 0 ? "yes" : "no");

		e = nil; ad.url = url; id<MTLBinaryArchive> b = [dev newBinaryArchiveWithDescriptor:ad error:&e]; say("the file is read back", b != nil, e);
		ad.url = [NSURL fileURLWithPath:[path stringByAppendingString:@".missing"]];
		e = nil; id<MTLBinaryArchive> c = [dev newBinaryArchiveWithDescriptor:ad error:&e]; say("a file that is not there", c != nil, e);
		NSString *junk = [path stringByAppendingString:@".junk"]; [@"not an archive" writeToFile:junk atomically:YES encoding:NSUTF8StringEncoding error:nil];
		ad.url = [NSURL fileURLWithPath:junk];
		e = nil; id<MTLBinaryArchive> j = [dev newBinaryArchiveWithDescriptor:ad error:&e]; say("a file that is not an archive", j != nil, e);

		/* what a pipeline does with an archive */
		MTLComputePipelineDescriptor *p1 = [MTLComputePipelineDescriptor new]; p1.computeFunction = d1.computeFunction; p1.binaryArchives = @[ a ];
		e = nil; id p = [dev newComputePipelineStateWithDescriptor:p1 options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e];
		say("pipeline k1 from an archive that has it, fail on miss", p != nil, e); bad += !p;
		MTLComputePipelineDescriptor *p2 = [MTLComputePipelineDescriptor new]; p2.computeFunction = d2.computeFunction; p2.binaryArchives = @[ a ];
		e = nil; p = [dev newComputePipelineStateWithDescriptor:p2 options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e];
		say("pipeline k2 from an archive that lacks it, fail on miss", p != nil, e);
		e = nil; p = [dev newComputePipelineStateWithDescriptor:p2 options:MTLPipelineOptionNone reflection:nil error:&e];
		say("pipeline k2 from an archive that lacks it, no option", p != nil, e); bad += !p;
		e = nil; r = [a addComputePipelineFunctionsWithDescriptor:d2 error:&e]; say("k2 is added", r, e);
		e = nil; p = [dev newComputePipelineStateWithDescriptor:p2 options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e];
		say("pipeline k2 now, fail on miss", p != nil, e);
		[[NSFileManager defaultManager] removeItemAtURL:url error:nil]; [[NSFileManager defaultManager] removeItemAtPath:junk error:nil];
	}
	return bad != 0;
}
