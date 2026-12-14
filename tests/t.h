/* t.h: what tests/features.m and tests/objects.m share.  A test compiles its shaders from source on a Mac; pearOS has no Metal compiler, so
 *   TEST --air DIR        (on a Mac with a Metal that has -bitcodeData) writes the AIR of every function to DIR/NAME.bc
 *   TEST DIR              (anywhere) loads DIR/NAME.bc instead of compiling
 * One function per library: that is what -bitcodeData of the Mac's Metal holds. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

struct fn { const char *name, *body; };
static const char *t_dir, *t_name;
static int bad;
#define SAY(ok, ...) do { int ok_ = (ok); printf("%s: ", t_name); printf(__VA_ARGS__); printf(": %s\n", ok_ ? "ok" : "WRONG"); bad += !ok_; } while (0)

static NSString *t_source(const struct fn *f, int n, const char *preamble, const char *only)
{
	NSMutableString *s = [NSMutableString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%s", preamble];
	for (int i = 0; i < n; i++) if (!only || !strcmp(only, f[i].name)) [s appendFormat:@"%s\n", f[i].body];
	return s;
}
/* 1: the AIR files were written, the program ends */
static int t_air(id<MTLDevice> dev, int argc, char **argv, const struct fn *f, int n, const char *preamble)
{
	if (argc < 3 || strcmp(argv[1], "--air")) { if (argc > 1) t_dir = argv[1]; return 0; }
	for (int i = 0; i < n; i++) {
		NSError *e = nil; id lib = [dev newLibraryWithSource:t_source(f, n, preamble, f[i].name) options:nil error:&e];
		NSData *d = lib && [lib respondsToSelector:NSSelectorFromString(@"bitcodeData")] ? [lib valueForKey:@"bitcodeData"] : nil;
		if (d && ![d isKindOfClass:[NSData class]]) { const void *b; size_t len; dispatch_data_t m = dispatch_data_create_map((dispatch_data_t)d, &b, &len); d = [NSData dataWithBytes:b length:len]; (void)m; }
		BOOL ok = d && [d writeToFile:[NSString stringWithFormat:@"%s/%s.bc", argv[2], f[i].name] atomically:YES];
		printf("air %s: %s\n", f[i].name, ok ? "written" : e ? e.localizedDescription.UTF8String : "no bitcodeData");
	}
	return 1;
}
static id<MTLFunction> t_fn(id<MTLDevice> dev, const struct fn *f, int n, const char *preamble, const char *name)
{
	NSError *e = nil; id<MTLLibrary> lib;
	if (t_dir) lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/%s.bc", t_dir, name]] error:&e];
	else lib = [dev newLibraryWithSource:t_source(f, n, preamble, name) options:nil error:&e];
	id<MTLFunction> r = [lib newFunctionWithName:@(name)];
	if (!r) printf("%s: function %s: %s\n", t_name, name, e ? e.localizedDescription.UTF8String : "none");
	return r;
}
