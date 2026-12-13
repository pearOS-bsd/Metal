/* apisurface: measuring tool (BSD-2-Clause), not part of Metal.  Runs on pearOS with the real Metal.framework and PearMetalDriver: it loads the given Mach-O
 * images (frameworks of the dyld cache, an app's executable), reads the selectors each one references (__objc_selrefs) and, for those that belong to a Metal
 * protocol, says whether the PearMTL* class of that protocol implements them.  States: ours = our class; apple = inherited from a class of Apple's Metal
 * (made for an accelerator, may not work here); MISSING = nobody answers.  A selector reference is not a call: it is the upper bound of what an image can send.
 * Build: sh build-bsd.sh OUTDIR (on a Mac: clang -framework Metal apisurface.c -o apisurface).
 * Run: apisurface IMAGE...   or   apisurface --queries (what the device answers to its limit and feature queries). */
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdint.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/wait.h>

extern id MTLCreateSystemDefaultDevice(void);
/* <mach-o/dyld.h> and <mach-o/getsect.h> of the open header tree do not compile alone: the three functions used here */
struct mach_header_64;
extern uint32_t _dyld_image_count(void);
extern const char *_dyld_get_image_name(uint32_t);
extern const struct mach_header_64 *_dyld_get_image_header(uint32_t);
extern uint8_t *getsectiondata(const struct mach_header_64 *, const char *, const char *, unsigned long *);

/* protocol -> class of ours that plays it (NULL: we have no class at all) */
static const struct { const char *proto, *cls; } map[] = {
	{ "MTLDevice", "PearMTLDevice" }, { "MTLDeviceSPI", "PearMTLDevice" },
	{ "MTLCommandQueue", "PearMTLCommandQueue" }, { "MTLCommandQueueSPI", "PearMTLCommandQueue" },
	{ "MTLCommandBuffer", "PearMTLCommandBuffer" }, { "MTLCommandBufferSPI", "PearMTLCommandBuffer" },
	{ "MTLRenderCommandEncoder", "PearMTLRenderCommandEncoder" }, { "MTLRenderCommandEncoderSPI", "PearMTLRenderCommandEncoder" },
	{ "MTLComputeCommandEncoder", "PearMTLComputeCommandEncoder" }, { "MTLComputeCommandEncoderSPI", "PearMTLComputeCommandEncoder" },
	{ "MTLBlitCommandEncoder", "PearMTLBlitCommandEncoder" }, { "MTLBlitCommandEncoderSPI", "PearMTLBlitCommandEncoder" },
	{ "MTLBuffer", "PearMTLBuffer" }, { "MTLBufferSPI", "PearMTLBuffer" },
	{ "MTLTexture", "PearMTLTexture" }, { "MTLTextureSPI", "PearMTLTexture" },
	{ "MTLLibrary", "PearMTLLibrary" }, { "MTLLibrarySPI", "PearMTLLibrary" },
	{ "MTLFunction", "PearMTLFunction" }, { "MTLFunctionSPI", "PearMTLFunction" },
	{ "MTLRenderPipelineState", "PearMTLRenderPipelineState" }, { "MTLComputePipelineState", "PearMTLComputePipelineState" },
	{ "MTLSamplerState", "PearMTLSamplerState" }, { "MTLDepthStencilState", "PearMTLDepthStencilState" },
	{ "MTLHeap", "PearMTLHeap" }, { "MTLFence", "PearMTLFence" }, { "MTLEvent", "PearMTLEvent" }, { "MTLSharedEvent", "PearMTLSharedEvent" },
	{ "MTLArgumentEncoder", "PearMTLArgumentEncoder" }, { "MTLParallelRenderCommandEncoder", "PearMTLParallelRenderCommandEncoder" },
	{ "MTLIndirectCommandBuffer", "PearMTLIndirectCommandBuffer" }, { "MTLDynamicLibrary", "PearMTLDynamicLibrary" },
	{ "MTLBinaryArchive", "PearMTLBinaryArchive" }, { "MTLVisibleFunctionTable", "PearMTLVisibleFunctionTable" },
};
#define NMAP (sizeof map / sizeof *map)

struct meth { const char *name; unsigned map; int required; };
static struct meth meths[4000]; static unsigned nmeths;

static void collect(Protocol *p, unsigned m, int depth)
{
	const char *pn = protocol_getName(p);
	if (depth > 4 || !strcmp(pn, "NSObject")) return;
	for (int req = 1; req >= 0; req--) {
		unsigned n = 0; struct objc_method_description *d = protocol_copyMethodDescriptionList(p, req, YES, &n);
		for (unsigned k = 0; k < n && nmeths < 4000; k++) meths[nmeths++] = (struct meth){ sel_getName(d[k].name), m, req };
		free(d);
	}
	unsigned n = 0; Protocol * __unsafe_unretained *up = protocol_copyProtocolList(p, &n);
	for (unsigned k = 0; k < n; k++) collect(up[k], m, depth + 1);
	free(up);
}

static const char *state(unsigned m, SEL sel)
{
	Class c = objc_getClass(map[m].cls);
	if (!c) return "MISSING(no class)";
	for (Class k = c; k; k = class_getSuperclass(k)) {
		unsigned n = 0; Method *ml = class_copyMethodList(k, &n); int found = 0;
		for (unsigned i = 0; i < n; i++) if (sel_isEqual(method_getName(ml[i]), sel)) found = 1;
		free(ml);
		if (found) return !strncmp(class_getName(k), "PearMTL", 7) ? "ours" : !strcmp(class_getName(k), "NSObject") ? "ours" : "apple";
	}
	return "MISSING";
}

/* --queries: every MTLDevice method without arguments that returns a number or a BOOL, with the device's answer (compare a Mac with pearOS) */
static void queries(id dev)
{
	for (unsigned i = 0; i < nmeths; i++) {
		if (strncmp(map[meths[i].map].proto, "MTLDevice", 9) || strchr(meths[i].name, ':')) continue;
		SEL sel = sel_registerName(meths[i].name); Method mm = class_getInstanceMethod(object_getClass(dev), sel);
		if (!mm) continue;
		char rt[16]; method_getReturnType(mm, rt, sizeof rt);
		if (strncmp(meths[i].name, "max", 3) && strncmp(meths[i].name, "min", 3) && strncmp(meths[i].name, "supports", 8) && !strstr(meths[i].name, "Alignment") && !strstr(meths[i].name, "Size") && !strstr(meths[i].name, "Support")) continue;
		if (!rt[0] || !strchr("cBiIsSlLqQ", rt[0])) continue;
		/* in a child: a query of Apple's base class may read the accelerator that is not there and crash */
		int fds[2]; unsigned long long v = 0; if (pipe(fds)) return;
		fflush(stdout); pid_t pid = fork();
		if (pid == 0) { v = ((unsigned long long (*)(id, SEL))objc_msgSend)(dev, sel); write(fds[1], &v, sizeof v); _exit(0); }
		close(fds[1]); ssize_t got = read(fds[0], &v, sizeof v); close(fds[0]); waitpid(pid, NULL, 0);
		if (got != sizeof v) { printf("query\t%s\tCRASH\n", meths[i].name); continue; }
		if (strchr("cB", rt[0])) v &= 0xff; else if (strchr("iI", rt[0])) v &= 0xffffffffu; else if (strchr("sS", rt[0])) v &= 0xffff;
		printf("query\t%s\t%llu\n", meths[i].name, v);
	}
}

int main(int argc, char **argv)
{
	id dev = MTLCreateSystemDefaultDevice();
	fprintf(stderr, "apisurface: device %s\n", dev ? object_getClassName(dev) : "(none)");
	for (unsigned m = 0; m < NMAP; m++) { Protocol *p = objc_getProtocol(map[m].proto); if (p) collect(p, m, 0); else printf("noproto\t%s\n", map[m].proto); }
	printf("protocol methods\t%u\n", nmeths);
	if (argc > 1 && !strcmp(argv[1], "--queries")) { queries(dev); return 0; }
	/* the whole protocol, independent of who uses it */
	for (unsigned i = 0; i < nmeths; i++) printf("all\t%s\t%s\t%s\t%d\n", map[meths[i].map].proto, meths[i].name, state(meths[i].map, sel_registerName(meths[i].name)), meths[i].required);
	for (int a = 1; a < argc; a++) {
		if (!dlopen(argv[a], RTLD_LAZY) && !strstr(argv[a], "/MacOS/")) { printf("nodlopen\t%s\t%s\n", argv[a], dlerror()); continue; }
		const struct mach_header_64 *h = NULL;
		for (uint32_t i = 0; i < _dyld_image_count(); i++) if (!strcmp(_dyld_get_image_name(i), argv[a])) h = (const void *)_dyld_get_image_header(i);
		if (!h) { printf("noimage\t%s\n", argv[a]); continue; }
		const char *base = strrchr(argv[a], '/') + 1;
		static const char *segs[] = { "__DATA", "__DATA_CONST", "__DATA_DIRTY", "__AUTH_CONST", "__AUTH" };
		unsigned long total = 0;
		for (unsigned s = 0; s < 5; s++) {
			unsigned long size = 0; SEL *refs = (SEL *)getsectiondata(h, segs[s], "__objc_selrefs", &size);
			if (!refs) continue;
			total += size / sizeof(SEL);
			for (unsigned long r = 0; r < size / sizeof(SEL); r++) {
				const char *name = sel_getName(refs[r]);
				for (unsigned i = 0; i < nmeths; i++) if (!strcmp(meths[i].name, name))
					printf("ref\t%s\t%s\t%s\t%s\n", base, map[meths[i].map].proto, name, state(meths[i].map, refs[r]));
			}
		}
		printf("image\t%s\t%lu selrefs\n", base, total);
		fflush(stdout);
	}
	return 0;
}
