/* pear-metal-gl: the other end of PearMetalDriver's socket (driver/pmw.h) over OpenGL, for a machine whose GPU gives OpenGL only
 * (the virtio GPU of a virtual machine without Venus: virgl, OpenGL 4.3).  A FreeBSD program: it owns the GL context; a Mac program's
 * Metal calls arrive as requests; each Metal function is translated to GLSL by upstream/reef-metal-translator (reef-src, BSD-3).
 * Probe: a subset of the protocol (libraries, functions, buffers, textures, IOSurface textures, samplers, render and compute
 * pipelines, draws, dispatches, copies).  GL cannot adopt the program's memory, so shared buffers and surfaces are copied in before a
 * command buffer runs and copied out after it.  One thread; a command buffer runs at commit.
 *
 *   pear-metal-gl [SOCKET]                         serve (default /var/run/pear-metal.sock)
 *   pear-metal-gl --coverage LIB.metallib [-v]     translate and GL-compile every function of a library, count the results
 *
 * PEAR_GL_TRACE=1 prints errors and translations; PEAR_GL_STATS=1 prints the time of every command buffer.
 * SPDX-License-Identifier: BSD-2-Clause */
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <err.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>
#include <condition_variable>
#include <mutex>
#include <thread>

#include <gbm.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#define GL_GLEXT_PROTOTYPES
#include <GL/glcorearb.h>

#include "iosurface_dev.h"
#include "../driver/pmw.h"
#include "translator.h"

#ifndef GL_BGRA
#define GL_BGRA 0x80E1
#endif

typedef std::vector<uint8_t> Bytes;
struct Fail { std::string why; };
static int trace, stats;

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }

/* ---- waiting for the GPU ---- */
/* QEMU looks at virgl's fences from a 10 ms timer, so a wait takes about 11 ms however little there is to draw (gl/README.md).  It also looks whenever
 * the guest queues a command.  So while the GPU is waited for a second context on a thread of its own queues a tiny one every PEAR_GL_KICK_US (200)
 * microseconds.  PEAR_GL_KICK=0 turns it off; no other renderer needs it. */
static std::mutex kick_lock;
static std::condition_variable kick_wake;
static bool kick_wanted;

static void kicker(EGLDisplay d, EGLContext ctx, int us)
{
	eglBindAPI(EGL_OPENGL_API);
	if (!eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) return;
	GLuint t, f;
	glGenTextures(1, &t); glBindTexture(GL_TEXTURE_2D, t); glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, 1, 1);
	glGenFramebuffers(1, &f); glBindFramebuffer(GL_FRAMEBUFFER, f); glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
	for (;;) {
		{ std::unique_lock<std::mutex> l(kick_lock); kick_wake.wait(l, [] { return kick_wanted; }); }
		usleep(us);
		glClear(GL_COLOR_BUFFER_BIT); glFlush();
	}
}
static void kick(bool on)
{
	{ std::lock_guard<std::mutex> l(kick_lock); kick_wanted = on; }
	if (on) kick_wake.notify_one();
}
struct Waiting { Waiting() { kick(true); } ~Waiting() { kick(false); } };

/* ---- the context ---- */
/* the GPU of the render node; without one (CI) Mesa's surfaceless platform, that is software */
static void gl_open(const char *node)
{
	PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
	if (!gpd) errx(1, "no EGL");
	int fd = open(node, O_RDWR | O_CLOEXEC);
	struct gbm_device *g = fd < 0 ? NULL : gbm_create_device(fd);
	EGLDisplay d = g ? gpd(EGL_PLATFORM_GBM_KHR, g, NULL) : gpd(0x31DD /* EGL_PLATFORM_SURFACELESS_MESA */, EGL_DEFAULT_DISPLAY, NULL);
	if (!eglInitialize(d, NULL, NULL)) errx(1, "no EGL");
	eglBindAPI(EGL_OPENGL_API);
	EGLint a[] = { EGL_CONTEXT_MAJOR_VERSION, 4, EGL_CONTEXT_MINOR_VERSION, 3, EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, EGL_NONE };
	EGLContext c = eglCreateContext(d, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, a);
	if (c == EGL_NO_CONTEXT || !eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, c)) errx(1, "no OpenGL 4.3 context");
	const char *k = getenv("PEAR_GL_KICK"), *us = getenv("PEAR_GL_KICK_US");
	if ((!k || atoi(k)) && !strncmp((const char *)glGetString(GL_RENDERER), "virgl", 5)) {
		EGLContext second = eglCreateContext(d, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, a);
		if (second != EGL_NO_CONTEXT) std::thread(kicker, d, second, us ? atoi(us) : 200).detach();
	}
	/* Metal's clip space and framebuffer: depth 0..1, row 0 of a target is its top */
	glClipControl(GL_UPPER_LEFT, GL_ZERO_TO_ONE);
	glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
	glPixelStorei(GL_PACK_ALIGNMENT, 1);
	glEnable(GL_PROGRAM_POINT_SIZE);
}

/* ---- Metal's values ---- */
struct Format { GLenum internal, format, type; int bytes; };
static Format format_of(uint32_t mtl)
{
	switch (mtl) {
	case 1: case 10: return { GL_R8, GL_RED, GL_UNSIGNED_BYTE, 1 };
	case 25: return { GL_R16F, GL_RED, GL_HALF_FLOAT, 2 };
	case 30: return { GL_RG8, GL_RG, GL_UNSIGNED_BYTE, 2 };
	case 53: return { GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, 4 };
	case 55: return { GL_R32F, GL_RED, GL_FLOAT, 4 };
	case 65: return { GL_RG16F, GL_RG, GL_HALF_FLOAT, 4 };
	case 70: return { GL_RGBA8, GL_RGBA, GL_UNSIGNED_BYTE, 4 };
	case 71: return { GL_SRGB8_ALPHA8, GL_RGBA, GL_UNSIGNED_BYTE, 4 };
	case 80: return { GL_RGBA8, GL_BGRA, GL_UNSIGNED_BYTE, 4 };
	case 81: return { GL_SRGB8_ALPHA8, GL_BGRA, GL_UNSIGNED_BYTE, 4 };
	case 90: return { GL_RGB10_A2, GL_RGBA, GL_UNSIGNED_INT_2_10_10_10_REV, 4 };
	case 105: return { GL_RG32F, GL_RG, GL_FLOAT, 8 };
	case 115: return { GL_RGBA16F, GL_RGBA, GL_HALF_FLOAT, 8 };
	case 125: return { GL_RGBA32F, GL_RGBA, GL_FLOAT, 16 };
	case 252: return { GL_DEPTH_COMPONENT32F, GL_DEPTH_COMPONENT, GL_FLOAT, 4 };
	case 253: return { GL_STENCIL_INDEX8, GL_STENCIL_INDEX, GL_UNSIGNED_BYTE, 1 };
	case 260: return { GL_DEPTH32F_STENCIL8, GL_DEPTH_STENCIL, GL_FLOAT_32_UNSIGNED_INT_24_8_REV, 8 };
	}
	throw Fail{ "pixel format " + std::to_string(mtl) + " is not supported" };
}

static bool vertex_format(uint32_t f, GLint *n, GLenum *type, GLboolean *norm, bool *integer)
{
	*norm = GL_FALSE; *integer = false;
	if (f >= 28 && f <= 31) { *n = f - 27; *type = GL_FLOAT; return true; }
	if (f >= 25 && f <= 27) { *n = f - 23; *type = GL_HALF_FLOAT; return true; }
	if (f >= 32 && f <= 35) { *n = f - 31; *type = GL_INT; *integer = true; return true; }
	if (f >= 36 && f <= 39) { *n = f - 35; *type = GL_UNSIGNED_INT; *integer = true; return true; }
	if (f == 3) { *n = 4; *type = GL_UNSIGNED_BYTE; *integer = true; return true; }
	if (f == 9) { *n = 4; *type = GL_UNSIGNED_BYTE; *norm = GL_TRUE; return true; }
	return false;
}

static GLenum blend_factor(uint32_t f)
{
	static const GLenum t[] = { GL_ZERO, GL_ONE, GL_SRC_COLOR, GL_ONE_MINUS_SRC_COLOR, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_DST_COLOR,
	    GL_ONE_MINUS_DST_COLOR, GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA, GL_SRC_ALPHA_SATURATE, GL_CONSTANT_COLOR, GL_ONE_MINUS_CONSTANT_COLOR,
	    GL_CONSTANT_ALPHA, GL_ONE_MINUS_CONSTANT_ALPHA };
	return f < 15 ? t[f] : GL_ONE;
}
static GLenum blend_op(uint32_t o)
{
	static const GLenum t[] = { GL_FUNC_ADD, GL_FUNC_SUBTRACT, GL_FUNC_REVERSE_SUBTRACT, GL_MIN, GL_MAX };
	return o < 5 ? t[o] : GL_FUNC_ADD;
}
static const GLenum primitives[] = { GL_POINTS, GL_LINES, GL_LINE_STRIP, GL_TRIANGLES, GL_TRIANGLE_STRIP };
static GLenum address_mode(uint32_t m)
{
	static const GLenum t[] = { GL_CLAMP_TO_EDGE, GL_MIRROR_CLAMP_TO_EDGE, GL_REPEAT, GL_MIRRORED_REPEAT, GL_CLAMP_TO_BORDER, GL_CLAMP_TO_BORDER };
	return m < 6 ? t[m] : GL_CLAMP_TO_EDGE;
}

static GLuint make_sampler(int s, int t, int r, int min, int mag, int mip)
{
	GLuint id; glGenSamplers(1, &id);
	glSamplerParameteri(id, GL_TEXTURE_WRAP_S, address_mode(s));
	glSamplerParameteri(id, GL_TEXTURE_WRAP_T, address_mode(t));
	glSamplerParameteri(id, GL_TEXTURE_WRAP_R, address_mode(r));
	GLenum m = mip == 0 ? (min ? GL_LINEAR : GL_NEAREST)
	    : mip == 1 ? (min ? GL_LINEAR_MIPMAP_NEAREST : GL_NEAREST_MIPMAP_NEAREST) : (min ? GL_LINEAR_MIPMAP_LINEAR : GL_NEAREST_MIPMAP_LINEAR);
	glSamplerParameteri(id, GL_TEXTURE_MIN_FILTER, m);
	glSamplerParameteri(id, GL_TEXTURE_MAG_FILTER, mag ? GL_LINEAR : GL_NEAREST);
	return id;
}

/* ---- objects ---- */
struct Map { uint8_t *p = NULL; size_t len = 0; ~Map() { if (p) munmap(p, len); } };
struct Object { virtual ~Object() {} };
struct Buffer : Object {
	GLuint gl = 0; size_t len = 0; std::unique_ptr<Map> shm;
	~Buffer() { glDeleteBuffers(1, &gl); }
};
struct Texture : Object {
	GLuint gl = 0; Format f; uint32_t w = 0, h = 0, levels = 1;
	std::unique_ptr<Map> shm; size_t offset = 0, bpr = 0;	/* a texture over memory of the program (IOSurface) */
	~Texture() { glDeleteTextures(1, &gl); }
};
struct Library : Object { reef_mtl_library *l = NULL; ~Library() { if (l) reef_mtl_library_release(l); } };
struct Function : Object { reef_mtl_function *f = NULL; ~Function() { if (f) reef_mtl_function_release(f); } };
struct Sampler : Object { GLuint gl = 0; ~Sampler() { glDeleteSamplers(1, &gl); } };

struct DepthStencil : Object { pmw_depth_stencil_desc d; };

/* a translated function: the shader, and the samplers it declares itself */
struct Stage {
	reef_mtl_shader *s = NULL; std::map<int, GLuint> samplers;
	~Stage() { for (auto &i : samplers) glDeleteSamplers(1, &i.second); if (s) reef_mtl_shader_release(s); }
	int count(int kind) const { int n = 0; for (int i = 0; i < reef_mtl_shader_binding_count(s); i++) n += reef_mtl_shader_binding(s, i)->kind == kind; return n; }
};

static std::string glsl430(const char *g)
{
	std::string s = g;
	size_t at = s.find("#version 450 core");
	if (at != std::string::npos) s.replace(at, 17, "#version 430 core");
	return s;
}

static std::unique_ptr<Stage> translate(const reef_mtl_function *f, const reef_mtl_translate_options &o)
{
	char e[4096] = "";
	std::unique_ptr<Stage> st(new Stage);
	st->s = reef_mtl_function_translate(f, &o, e, sizeof e);
	if (!st->s) throw Fail{ std::string("translate: ") + e };
	for (int i = 0; i < reef_mtl_shader_constant_sampler_count(st->s); i++) {
		const reef_mtl_constant_sampler *c = reef_mtl_shader_constant_sampler(st->s, i);
		if (trace) fprintf(stderr, "constant sampler %d: address %d %d %d min %d mag %d mip %d normalized %d compare %d lod %g..%g\n", i, c->sAddress, c->tAddress, c->rAddress, c->minFilter, c->magFilter, c->mipFilter, c->normalized, c->compare, c->lodMinClamp, c->lodMaxClamp);
		st->samplers[i] = make_sampler(c->sAddress, c->tAddress, c->rAddress, c->minFilter, c->magFilter, c->mipFilter);
	}
	return st;
}

static GLuint compile(GLenum type, const Stage &st)
{
	std::string src = glsl430(reef_mtl_shader_glsl(st.s));
	const char *p = src.c_str();
	GLuint s = glCreateShader(type); GLint ok = 0;
	glShaderSource(s, 1, &p, NULL); glCompileShader(s); glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
	if (!ok) {
		char log[2048] = ""; glGetShaderInfoLog(s, sizeof log, NULL, log); glDeleteShader(s);
		if (trace) fprintf(stderr, "%s\n%s\n", src.c_str(), log);
		throw Fail{ std::string("GLSL: ") + log };
	}
	if (getenv("PEAR_GL_DUMP")) fprintf(stderr, "----- GLSL\n%s\n", src.c_str());
	return s;
}

static GLuint link_program(std::vector<GLuint> shaders)
{
	GLuint p = glCreateProgram(); GLint ok = 0;
	for (GLuint s : shaders) glAttachShader(p, s);
	glLinkProgram(p); glGetProgramiv(p, GL_LINK_STATUS, &ok);
	for (GLuint s : shaders) glDeleteShader(s);
	if (!ok) { char log[2048] = ""; glGetProgramInfoLog(p, sizeof log, NULL, log); glDeleteProgram(p); throw Fail{ std::string("GL link: ") + log }; }
	return p;
}

struct Attribute { uint32_t index, format, offset, buffer; };
struct Layout { uint32_t buffer, stride, step, rate; };
struct RenderPso : Object {
	std::unique_ptr<Stage> v, f; GLuint program = 0, vao = 0;
	pmw_blend color[8]; std::vector<Attribute> attributes; std::vector<Layout> layouts;
	~RenderPso() { glDeleteProgram(program); glDeleteVertexArrays(1, &vao); }
};
struct ComputePso : Object {
	std::shared_ptr<Object> fn;		/* translated at dispatch: GLSL fixes the threadgroup size in the shader */
	std::map<std::vector<int>, std::pair<std::shared_ptr<Stage>, GLuint>> programs;
	~ComputePso() { for (auto &i : programs) glDeleteProgram(i.second.second); }
};

struct Client {
	int fd;
	Bytes in;
	std::map<uint64_t, std::shared_ptr<Object>> objects;
	template <class T> std::shared_ptr<T> get(uint64_t h)
	{
		auto i = objects.find(h);
		std::shared_ptr<T> p = i == objects.end() ? nullptr : std::dynamic_pointer_cast<T>(i->second);
		if (!p) throw Fail{ "bad handle " + std::to_string(h) };
		return p;
	}
};
static uint64_t next_handle = 1;

static void put(Bytes &b, const void *p, size_t n) { b.insert(b.end(), (const uint8_t *)p, (const uint8_t *)p + n); }
template <class T> static void put(Bytes &b, T v) { put(b, &v, sizeof v); }

struct Reader {
	const uint8_t *p; size_t n, at = 0;
	const uint8_t *take(size_t k) { if (k > n - at) throw Fail{ "short request" }; const uint8_t *r = p + at; at += k; return r; }
	template <class T> T get() { T v; memcpy(&v, take(sizeof v), sizeof v); return v; }
	std::string str() { const char *s = (const char *)p + at; size_t k = strnlen(s, n - at); take(k + 1); return std::string(s, k); }
	bool more() const { return at + 4 <= n; }
};

static std::unique_ptr<Map> map_shm(const std::string &name, size_t len)
{
	int fd = shm_open(name.c_str(), O_RDWR, 0);
	if (fd < 0) throw Fail{ "shm_open " + name };
	std::unique_ptr<Map> m(new Map);
	m->len = len;
	m->p = (uint8_t *)mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	close(fd);
	if (m->p == MAP_FAILED) { m->p = NULL; throw Fail{ "mmap " + name }; }
	return m;
}

static std::shared_ptr<Texture> new_texture(const pmw_texture_desc &d)
{
	auto t = std::make_shared<Texture>();
	if (d.type != 2 || d.samples > 1) throw Fail{ "only 2D textures without multisampling" };
	t->f = format_of(d.format);
	t->w = d.width; t->h = d.height; t->levels = d.mipmaps ? d.mipmaps : 1;
	glGenTextures(1, &t->gl); glBindTexture(GL_TEXTURE_2D, t->gl);
	glTexStorage2D(GL_TEXTURE_2D, t->levels, t->f.internal, t->w, t->h);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, t->levels - 1);
	return t;
}

/* the program's memory into the texture, and back */
static void surface_in(Texture &t)
{
	glBindTexture(GL_TEXTURE_2D, t.gl);
	glPixelStorei(GL_UNPACK_ROW_LENGTH, t.bpr / t.f.bytes);
	glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, t.w, t.h, t.f.format, t.f.type, t.shm->p + t.offset);
	glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
}

static GLuint read_fbo;
static void read_pixels(const Texture &t, int level, int x, int y, int w, int h, size_t bpr, void *out)
{
	if (!read_fbo) glGenFramebuffers(1, &read_fbo);
	glBindFramebuffer(GL_READ_FRAMEBUFFER, read_fbo);
	glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t.gl, level);
	glPixelStorei(GL_PACK_ROW_LENGTH, bpr / t.f.bytes);
	glReadPixels(x, y, w, h, t.f.format, t.f.type, out);
	glPixelStorei(GL_PACK_ROW_LENGTH, 0);
}

/* ---- the command list ---- */
struct Slot { std::shared_ptr<Buffer> buffer; uint64_t offset = 0; Bytes bytes; };
struct StageState {
	std::map<uint32_t, Slot> buffers;
	std::map<uint32_t, std::shared_ptr<Texture>> textures;
	std::map<uint32_t, std::shared_ptr<Sampler>> samplers;
};

struct Run {
	Client &c;
	StageState stage[3];		/* 0 compute, 1 vertex, 2 fragment */
	std::map<uint32_t, uint32_t> tg_memory;
	std::shared_ptr<RenderPso> rpso;
	std::shared_ptr<ComputePso> cpso;
	std::set<std::shared_ptr<Buffer>> in, out;
	std::set<std::shared_ptr<Texture>> tin, tout;
	/* buffers a blit wrote without reading: only those ranges go back to the program (a compositor reads back its damaged rectangle into a buffer of screen size) */
	std::map<std::shared_ptr<Buffer>, std::vector<std::pair<size_t, size_t>>> wrote;
	GLuint fbo = 0, transient[64] = { 0 }; int ntransient = 0;
	std::shared_ptr<Texture> targets[8];
	std::shared_ptr<DepthStencil> ds; uint32_t ref[2] = { 0, 0 };
	double upload_ms = 0, download_ms = 0;
	Run(Client &cl) : c(cl) {}
	~Run() { if (fbo) glDeleteFramebuffers(1, &fbo); glDeleteBuffers(64, transient); }

	void flush_wrote(const std::shared_ptr<Buffer> &b)
	{
		auto i = wrote.find(b);
		if (i == wrote.end()) return;
		glBindBuffer(GL_COPY_READ_BUFFER, b->gl);
		for (auto &r : i->second) glGetBufferSubData(GL_COPY_READ_BUFFER, r.first, r.second, b->shm->p + r.first);
		wrote.erase(i);
	}
	void sync_in(const std::shared_ptr<Buffer> &b)
	{
		if (!b->shm || !in.insert(b).second) return;
		flush_wrote(b);
		double t = now_ms();
		glBindBuffer(GL_COPY_WRITE_BUFFER, b->gl); glBufferSubData(GL_COPY_WRITE_BUFFER, 0, b->len, b->shm->p);
		upload_ms += now_ms() - t;
	}
	void sync_in(const std::shared_ptr<Texture> &t)
	{
		if (!t->shm || !tin.insert(t).second) return;
		double t0 = now_ms(); surface_in(*t); upload_ms += now_ms() - t0;
	}

	GLuint bytes_buffer(const Bytes &b)
	{
		GLuint &g = transient[ntransient++ % 64];
		if (!g) glGenBuffers(1, &g);
		size_t n = (b.size() + 15) & ~(size_t)15;
		glBindBuffer(GL_COPY_WRITE_BUFFER, g);
		glBufferData(GL_COPY_WRITE_BUFFER, n, NULL, GL_STREAM_DRAW);
		glBufferSubData(GL_COPY_WRITE_BUFFER, 0, b.size(), b.data());
		return g;
	}

	/* what one translated function reads and writes, from the slots of its stage */
	void bind(const Stage &st, int which, GLuint program)
	{
		StageState &s = stage[which];
		for (int i = 0; i < reef_mtl_shader_binding_count(st.s); i++) {
			const reef_mtl_binding *b = reef_mtl_shader_binding(st.s, i);
			if (b->indirect) throw Fail{ "argument buffers are not supported" };
			if (b->kind == 1) {
				auto it = s.buffers.find(b->index);
				if (it == s.buffers.end()) throw Fail{ "buffer " + std::to_string(b->index) + " (" + b->name + ") is not bound" };
				Slot &sl = it->second;
				if (b->location >= 0) throw Fail{ "device pointers are not supported" };
				if (!sl.buffer) glBindBufferBase(GL_SHADER_STORAGE_BUFFER, b->binding, bytes_buffer(sl.bytes));
				else {
					sync_in(sl.buffer);
					if (b->access & 2) out.insert(sl.buffer);
					glBindBufferRange(GL_SHADER_STORAGE_BUFFER, b->binding, sl.buffer->gl, sl.offset, (sl.buffer->len - sl.offset + 3) & ~(size_t)3);
				}
			} else if (b->kind == 2) {
				auto t = s.textures.find(b->index);
				if (t == s.textures.end()) throw Fail{ "texture " + std::to_string(b->index) + " is not bound" };
				sync_in(t->second);
				glActiveTexture(GL_TEXTURE0 + b->binding); glBindTexture(GL_TEXTURE_2D, t->second->gl);
				GLuint smp = 0;
				if (b->constantSampler >= 0) smp = st.samplers.at(b->constantSampler);
				else if (b->sampler >= 0 && s.samplers.count(b->sampler)) smp = s.samplers[b->sampler]->gl;
				if (!smp) {	/* read by pixel: any complete sampler */
					static GLuint nearest; if (!nearest) nearest = make_sampler(0, 0, 0, 0, 0, 0);
					smp = nearest;
				}
				glBindSampler(b->binding, smp);
				if (b->location >= 0) glUniform1ui(b->location, 0);
			} else if (b->kind == 3) {
				auto t = s.textures.find(b->index);
				if (t == s.textures.end()) throw Fail{ "image " + std::to_string(b->index) + " is not bound" };
				sync_in(t->second);
				if (b->access & 2) tout.insert(t->second);
				glBindImageTexture(b->binding, t->second->gl, 0, GL_FALSE, 0, GL_READ_WRITE, t->second->f.internal);
			} else if (b->kind == 5) {	/* programmable blending: read the attachment */
				if (b->index > 7 || !targets[b->index]) throw Fail{ "no colour attachment to read" };
				glActiveTexture(GL_TEXTURE0 + b->binding); glBindTexture(GL_TEXTURE_2D, targets[b->index]->gl);
				glBindSampler(b->binding, 0);
				glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
				glTextureBarrier();
			}
		}
		(void)program;
	}

	/* MTLCompareFunction is in GL's order from GL_NEVER; MTLStencilOperation: */
	void depth_stencil()
	{
		static const GLenum ops[] = { GL_KEEP, GL_ZERO, GL_REPLACE, GL_INCR, GL_DECR, GL_INVERT, GL_INCR_WRAP, GL_DECR_WRAP };
		if (!ds) { glDisable(GL_DEPTH_TEST); glDisable(GL_STENCIL_TEST); glDepthMask(GL_FALSE); return; }
		const pmw_depth_stencil_desc &d = ds->d;
		glEnable(GL_DEPTH_TEST); glDepthFunc(GL_NEVER + (d.depth_compare & 7)); glDepthMask(d.depth_write != 0);
		glEnable(GL_STENCIL_TEST);
		for (int i = 0; i < 2; i++) {
			const pmw_stencil &f = i ? d.back : d.front;
			GLenum face = i ? GL_BACK : GL_FRONT;
			glStencilFuncSeparate(face, GL_NEVER + (f.compare & 7), ref[i], f.read_mask);
			glStencilOpSeparate(face, ops[f.stencil_fail & 7], ops[f.depth_fail & 7], ops[f.pass & 7]);
			glStencilMaskSeparate(face, f.write_mask);
		}
	}

	void draw_setup()
	{
		if (!rpso) throw Fail{ "draw without a pipeline" };
		glUseProgram(rpso->program);
		depth_stencil();
		bind(*rpso->v, 1, rpso->program);
		if (rpso->f) bind(*rpso->f, 2, rpso->program);
		glBindVertexArray(rpso->vao);
		for (const Layout &l : rpso->layouts) {
			Slot &sl = stage[1].buffers[l.buffer];
			GLuint b; uint64_t off = 0;
			if (sl.buffer) { sync_in(sl.buffer); b = sl.buffer->gl; off = sl.offset; }
			else b = bytes_buffer(sl.bytes);
			glBindVertexBuffer(l.buffer, b, off, l.stride);
		}
	}

	void render_begin(const pmw_render_pass &rp)
	{
		if (!fbo) glGenFramebuffers(1, &fbo);
		glBindFramebuffer(GL_DRAW_FRAMEBUFFER, fbo);
		GLenum bufs[8]; int w = 0, h = 0;
		for (int i = 0; i < 8; i++) {
			targets[i].reset();
			const pmw_color_att &a = rp.color[i];
			bufs[i] = GL_NONE;
			if (a.tex) {
				targets[i] = c.get<Texture>(a.tex);
				if (a.load == 1) sync_in(targets[i]); else tin.insert(targets[i]);
				if (targets[i]->shm) tout.insert(targets[i]);
				bufs[i] = GL_COLOR_ATTACHMENT0 + i;
				w = targets[i]->w; h = targets[i]->h;
			}
			glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0 + i, GL_TEXTURE_2D, targets[i] ? targets[i]->gl : 0, a.level);
		}
		GLuint depth = rp.depth_tex ? c.get<Texture>(rp.depth_tex)->gl : 0, stencil = rp.stencil_tex ? c.get<Texture>(rp.stencil_tex)->gl : 0;
		glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D, depth, 0);
		glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_STENCIL_ATTACHMENT, GL_TEXTURE_2D, stencil, 0);
		glDisable(GL_POLYGON_OFFSET_FILL); glDisable(GL_DEPTH_CLAMP); glPolygonMode(GL_FRONT_AND_BACK, GL_FILL);
		glFrontFace(GL_CW); ds.reset(); ref[0] = ref[1] = 0;
		glDrawBuffers(8, bufs);
		glDisable(GL_SCISSOR_TEST); glDisable(GL_CULL_FACE);
		glViewport(0, 0, w, h);
		for (int i = 0; i < 8; i++) if (rp.color[i].tex && rp.color[i].load == 2) {
			float v[4] = { (float)rp.color[i].clear[0], (float)rp.color[i].clear[1], (float)rp.color[i].clear[2], (float)rp.color[i].clear[3] };
			glColorMaski(i, 1, 1, 1, 1);
			glClearBufferfv(GL_COLOR, i, v);
		}
		if (depth && rp.depth_load == 2) { float v = rp.depth_clear; glDepthMask(GL_TRUE); glClearBufferfv(GL_DEPTH, 0, &v); }
		if (stencil && rp.stencil_load == 2) { GLint v = rp.stencil_clear; glStencilMask(0xff); glClearBufferiv(GL_STENCIL, 0, &v); }
		stage[1] = StageState(); stage[2] = StageState(); rpso.reset();
	}

	void set_render_pso(uint64_t h)
	{
		rpso = c.get<RenderPso>(h);
		for (int i = 0; i < 8; i++) {
			const pmw_blend &b = rpso->color[i];
			if (!b.format) continue;
			if (b.blending) {
				glEnablei(GL_BLEND, i);
				glBlendFuncSeparatei(i, blend_factor(b.src_rgb), blend_factor(b.dst_rgb), blend_factor(b.src_a), blend_factor(b.dst_a));
				glBlendEquationSeparatei(i, blend_op(b.rgb_op), blend_op(b.a_op));
			} else glDisablei(GL_BLEND, i);
			/* MTLColorWriteMask: 8 red, 4 green, 2 blue, 1 alpha */
			glColorMaski(i, !!(b.write_mask & 8), !!(b.write_mask & 4), !!(b.write_mask & 2), !!(b.write_mask & 1));
		}
	}

	void dispatch(const uint64_t n[3], const uint64_t size[3], bool threads)
	{
		if (!cpso) throw Fail{ "dispatch without a pipeline" };
		std::vector<int> key = { (int)size[0], (int)size[1], (int)size[2] };
		for (auto &m : tg_memory) { key.push_back(m.first); key.push_back(m.second); }
		auto &e = cpso->programs[key];
		if (!e.second) {
			std::vector<reef_mtl_threadgroup_length> len;
			for (auto &m : tg_memory) len.push_back({ (int)m.first, (int)m.second });
			reef_mtl_translate_options o = {};
			o.threadgroupSize[0] = key[0]; o.threadgroupSize[1] = key[1]; o.threadgroupSize[2] = key[2];
			o.lengthCount = len.size(); o.lengths = len.data();
			e.first = translate(std::static_pointer_cast<Function>(cpso->fn)->f, o);
			e.second = link_program({ compile(GL_COMPUTE_SHADER, *e.first) });
		}
		glUseProgram(e.second);
		bind(*e.first, 0, e.second);
		GLuint groups[3], grid[3];
		for (int i = 0; i < 3; i++) {
			grid[i] = threads ? n[i] : n[i] * size[i];
			groups[i] = threads ? (n[i] + size[i] - 1) / size[i] : n[i];
		}
		int loc = reef_mtl_shader_uniform_location(e.first->s, 0);
		if (loc >= 0) glUniform3ui(loc, grid[0], grid[1], grid[2]);
		glDispatchCompute(groups[0], groups[1], groups[2]);
		glMemoryBarrier(GL_ALL_BARRIER_BITS);
	}

	void execute(Reader &r)
	{
		while (r.at + 4 <= r.n) {
			uint16_t code = r.get<uint16_t>(), size = r.get<uint16_t>();
			if (size < 4) throw Fail{ "bad record" };
			Reader a{ r.take(size - 4), (size_t)size - 4 };
			switch (code) {
			case PMWC_COMPUTE_BEGIN: stage[0] = StageState(); tg_memory.clear(); cpso.reset(); break;
			case PMWC_BLIT_BEGIN: case PMWC_END: case PMWC_USE_RESOURCE: break;
			case PMWC_RENDER_BEGIN: render_begin(a.get<pmw_render_pass>()); break;
			case PMWC_SET_COMPUTE_PSO: cpso = c.get<ComputePso>(a.get<uint64_t>()); break;
			case PMWC_SET_RENDER_PSO: set_render_pso(a.get<uint64_t>()); break;
			case PMWC_SET_BUFFER: {
				uint32_t s = a.get<uint32_t>(), i = a.get<uint32_t>(); uint64_t h = a.get<uint64_t>(), off = a.get<uint64_t>();
				Slot &sl = stage[s % 3].buffers[i]; sl = Slot();
				if (h) { sl.buffer = c.get<Buffer>(h); sl.offset = off; }
				break;
			}
			case PMWC_SET_BYTES: {
				uint32_t s = a.get<uint32_t>(), i = a.get<uint32_t>();
				Slot &sl = stage[s % 3].buffers[i]; sl = Slot();
				sl.bytes.assign(a.p + a.at, a.p + a.n);
				break;
			}
			case PMWC_SET_TEXTURE: {
				uint32_t s = a.get<uint32_t>(), i = a.get<uint32_t>(); uint64_t h = a.get<uint64_t>();
				if (h) stage[s % 3].textures[i] = c.get<Texture>(h); else stage[s % 3].textures.erase(i);
				break;
			}
			case PMWC_SET_SAMPLER: {
				uint32_t s = a.get<uint32_t>(), i = a.get<uint32_t>(); uint64_t h = a.get<uint64_t>();
				if (h) stage[s % 3].samplers[i] = c.get<Sampler>(h); else stage[s % 3].samplers.erase(i);
				break;
			}
			case PMWC_SET_TG_MEMORY: { uint32_t i = a.get<uint32_t>(); tg_memory[i] = a.get<uint32_t>(); break; }
			case PMWC_DISPATCH_THREADS: case PMWC_DISPATCH_TGROUPS: {
				uint64_t n[3], s[3];
				for (auto &v : n) v = a.get<uint64_t>();
				for (auto &v : s) v = a.get<uint64_t>();
				dispatch(n, s, code == PMWC_DISPATCH_THREADS);
				break;
			}
			case PMWC_SET_VIEWPORT: {
				double v[6]; for (auto &d : v) d = a.get<double>();
				glViewportIndexedf(0, v[0], v[1], v[2], v[3]); glDepthRange(v[4], v[5]);
				break;
			}
			case PMWC_SET_SCISSOR: {
				uint64_t v[4]; for (auto &d : v) d = a.get<uint64_t>();
				glEnable(GL_SCISSOR_TEST); glScissor(v[0], v[1], v[2], v[3]);
				break;
			}
			case PMWC_SET_CULL: {
				uint32_t mode = a.get<uint32_t>(), winding = a.get<uint32_t>();
				glFrontFace(winding == 0 ? GL_CW : GL_CCW);
				if (mode) { glEnable(GL_CULL_FACE); glCullFace(mode == 1 ? GL_FRONT : GL_BACK); } else glDisable(GL_CULL_FACE);
				break;
			}
			case PMWC_SET_DEPTH_STENCIL: { uint64_t h = a.get<uint64_t>(); ds = h ? c.get<DepthStencil>(h) : nullptr; break; }
			case PMWC_SET_STENCIL_REF: ref[0] = a.get<uint32_t>(); ref[1] = a.get<uint32_t>(); break;
			case PMWC_SET_DEPTH_BIAS: { float bias = a.get<float>(), slope = a.get<float>(); glEnable(GL_POLYGON_OFFSET_FILL); glPolygonOffset(slope, bias); break; }
			case PMWC_SET_DEPTH_CLIP: if (a.get<uint32_t>()) glEnable(GL_DEPTH_CLAMP); else glDisable(GL_DEPTH_CLAMP); break;
			case PMWC_SET_FILL_MODE: glPolygonMode(GL_FRONT_AND_BACK, a.get<uint32_t>() ? GL_LINE : GL_FILL); break;
			case PMWC_SET_BLEND_COLOR: { float f[4]; for (auto &v : f) v = a.get<float>(); glBlendColor(f[0], f[1], f[2], f[3]); break; }
			case PMWC_DRAW: {
				uint32_t prim = a.get<uint32_t>(); a.get<uint32_t>();
				uint64_t start = a.get<uint64_t>(), count = a.get<uint64_t>(), inst = a.get<uint64_t>(), base = a.get<uint64_t>();
				draw_setup();
				glDrawArraysInstancedBaseInstance(primitives[prim % 5], start, count, inst, base);
				break;
			}
			case PMWC_DRAW_INDEXED: {
				uint32_t prim = a.get<uint32_t>(), type = a.get<uint32_t>();
				uint64_t count = a.get<uint64_t>(), h = a.get<uint64_t>(), off = a.get<uint64_t>(), inst = a.get<uint64_t>();
				int64_t basev = a.get<int64_t>(); uint64_t base = a.get<uint64_t>();
				auto ib = c.get<Buffer>(h);
				draw_setup(); sync_in(ib);
				glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ib->gl);
				glDrawElementsInstancedBaseVertexBaseInstance(primitives[prim % 5], count, type ? GL_UNSIGNED_INT : GL_UNSIGNED_SHORT, (void *)off, inst, basev, base);
				break;
			}
			case PMWC_COPY_BUF: {
				auto src = c.get<Buffer>(a.get<uint64_t>()); uint64_t so = a.get<uint64_t>();
				auto dst = c.get<Buffer>(a.get<uint64_t>()); uint64_t dof = a.get<uint64_t>(), n = a.get<uint64_t>();
				sync_in(src); sync_in(dst); out.insert(dst);
				glBindBuffer(GL_COPY_READ_BUFFER, src->gl); glBindBuffer(GL_COPY_WRITE_BUFFER, dst->gl);
				glCopyBufferSubData(GL_COPY_READ_BUFFER, GL_COPY_WRITE_BUFFER, so, dof, n);
				break;
			}
			case PMWC_FILL_BUF: {
				auto b = c.get<Buffer>(a.get<uint64_t>()); uint64_t off = a.get<uint64_t>(), n = a.get<uint64_t>();
				uint8_t v = a.get<uint32_t>();
				sync_in(b); out.insert(b);
				Bytes fill(n, v);
				glBindBuffer(GL_COPY_WRITE_BUFFER, b->gl); glBufferSubData(GL_COPY_WRITE_BUFFER, off, n, fill.data());
				break;
			}
			case PMWC_GEN_MIPMAPS: { auto t = c.get<Texture>(a.get<uint64_t>()); sync_in(t); glBindTexture(GL_TEXTURE_2D, t->gl); glGenerateMipmap(GL_TEXTURE_2D); break; }
			case PMWC_COPY_TEX_TEX: {
				auto src = c.get<Texture>(a.get<uint64_t>()); a.get<uint64_t>(); uint64_t sl = a.get<uint64_t>(), so[3], n[3], d_o[3];
				for (auto &v : so) v = a.get<uint64_t>();
				for (auto &v : n) v = a.get<uint64_t>();
				auto dst = c.get<Texture>(a.get<uint64_t>()); a.get<uint64_t>(); uint64_t dl = a.get<uint64_t>();
				for (auto &v : d_o) v = a.get<uint64_t>();
				sync_in(src); sync_in(dst); if (dst->shm) tout.insert(dst);
				glCopyImageSubData(src->gl, GL_TEXTURE_2D, sl, so[0], so[1], 0, dst->gl, GL_TEXTURE_2D, dl, d_o[0], d_o[1], 0, n[0], n[1], 1);
				break;
			}
			case PMWC_COPY_TEXTURE: {
				auto src = c.get<Texture>(a.get<uint64_t>()); auto dst = c.get<Texture>(a.get<uint64_t>());
				sync_in(src); if (dst->shm) tout.insert(dst);
				for (uint32_t l = 0; l < std::min(src->levels, dst->levels); l++)
					glCopyImageSubData(src->gl, GL_TEXTURE_2D, l, 0, 0, 0, dst->gl, GL_TEXTURE_2D, l, 0, 0, 0, std::max(1u, std::min(src->w, dst->w) >> l), std::max(1u, std::min(src->h, dst->h) >> l), 1);
				break;
			}
			case PMWC_COPY_BUF_TEX: {
				auto b = c.get<Buffer>(a.get<uint64_t>()); uint64_t off = a.get<uint64_t>(), bpr = a.get<uint64_t>(); a.get<uint64_t>();
				uint64_t n[3], o[3];
				for (auto &v : n) v = a.get<uint64_t>();
				auto t = c.get<Texture>(a.get<uint64_t>()); a.get<uint64_t>(); uint64_t level = a.get<uint64_t>();
				for (auto &v : o) v = a.get<uint64_t>();
				sync_in(b); sync_in(t); if (t->shm) tout.insert(t);
				glBindBuffer(GL_PIXEL_UNPACK_BUFFER, b->gl); glBindTexture(GL_TEXTURE_2D, t->gl);
				glPixelStorei(GL_UNPACK_ROW_LENGTH, bpr / t->f.bytes);
				glTexSubImage2D(GL_TEXTURE_2D, level, o[0], o[1], n[0], n[1], t->f.format, t->f.type, (void *)off);
				glPixelStorei(GL_UNPACK_ROW_LENGTH, 0); glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
				break;
			}
			case PMWC_COPY_TEX_BUF: {
				auto t = c.get<Texture>(a.get<uint64_t>()); a.get<uint64_t>(); uint64_t level = a.get<uint64_t>(), o[3], n[3];
				for (auto &v : o) v = a.get<uint64_t>();
				for (auto &v : n) v = a.get<uint64_t>();
				auto b = c.get<Buffer>(a.get<uint64_t>()); uint64_t off = a.get<uint64_t>(), bpr = a.get<uint64_t>();
				sync_in(t);
				if (b->shm && !in.count(b)) {
					size_t row = n[0] * t->f.bytes, rows = n[1];
					if (bpr == row) { row *= rows; rows = 1; }
					for (size_t y = 0; y < rows && row; y++) wrote[b].push_back({ off + y * bpr, row });
				} else if (b->shm) out.insert(b);
				glBindBuffer(GL_PIXEL_PACK_BUFFER, b->gl);
				read_pixels(*t, level, o[0], o[1], n[0], n[1], bpr, (void *)off);
				glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
				break;
			}
			default: throw Fail{ "command " + std::to_string(code) + " is not supported" };
			}
		}
	}

	void finish()
	{
		Waiting waiting;		/* only while waiting: kicks between the draws make the host switch contexts */
		glFinish();
		double t = now_ms();
		for (auto &b : out) if (b->shm) { glBindBuffer(GL_COPY_READ_BUFFER, b->gl); glGetBufferSubData(GL_COPY_READ_BUFFER, 0, b->len, b->shm->p); }
		while (!wrote.empty()) { auto b = wrote.begin()->first; flush_wrote(b); }
		for (auto &tx : tout) if (tx->shm) read_pixels(*tx, 0, 0, 0, tx->w, tx->h, tx->bpr, tx->shm->p + tx->offset);
		download_ms = now_ms() - t;
	}
};

/* A library file: one metallib, or a fat file of them (a slice per GPU).  The translator needs AIR bitcode: the AIR64 slices carry
 * it (GPU-native slices carry machine code); of those the one with the most functions is taken. */
static reef_mtl_library *load_library(const uint8_t *d, size_t n, char *e, size_t en)
{
	auto be = [&](size_t at) { return (uint32_t)d[at] << 24 | d[at + 1] << 16 | d[at + 2] << 8 | d[at + 3]; };
	if (n < 8 || be(0) != 0xcafebabe) return reef_mtl_library_create_from_data(d, n, e, en);
	reef_mtl_library *best = NULL;
	for (uint32_t i = 0; i < be(4) && 28 + i * 20 <= n; i++) {
		uint32_t cpu = be(8 + i * 20), off = be(16 + i * 20), size = be(20 + i * 20);
		if (cpu != 0x01000017 || (uint64_t)off + size > n) continue;
		reef_mtl_library *l = reef_mtl_library_create_from_data(d + off, size, e, en);
		if (l && (!best || reef_mtl_library_function_count(l) > reef_mtl_library_function_count(best))) { if (best) reef_mtl_library_release(best); best = l; }
		else if (l) reef_mtl_library_release(l);
	}
	if (!best && en) snprintf(e, en, "a fat library without an AIR slice");
	return best;
}

/* ---- requests ---- */
static std::map<uint64_t, std::string> results;		/* submission id -> error text ("" done) */

static void request(Client &c, uint32_t op, Reader &r, Bytes &a)
{
	std::unique_ptr<Waiting> waiting;
	if (op == PMW_TEXTURE_GET) waiting.reset(new Waiting);
	auto add = [&](std::shared_ptr<Object> o) { uint64_t h = next_handle++; c.objects[h] = o; put(a, h); return h; };
	switch (op) {
	case PMW_HELLO: {
		put<uint32_t>(a, PMW_VERSION); put<uint64_t>(a, 0); put<uint32_t>(a, 0);
		const char *n = (const char *)glGetString(GL_RENDERER);
		put(a, n, strlen(n) + 1);
		break;
	}
	case PMW_RELEASE: c.objects.erase(r.get<uint64_t>()); break;
	case PMW_LIMITS: put<uint64_t>(a, 128u << 20); break;
	case PMW_BUFFER_NEW: {
		auto b = std::make_shared<Buffer>();
		b->len = r.get<uint64_t>(); r.get<uint64_t>();
		std::string name = r.str();
		if (!name.empty()) b->shm = map_shm(name, b->len);
		glGenBuffers(1, &b->gl); glBindBuffer(GL_COPY_WRITE_BUFFER, b->gl);
		glBufferData(GL_COPY_WRITE_BUFFER, (b->len + 15) & ~(size_t)15, NULL, GL_DYNAMIC_COPY);
		add(b); put<uint64_t>(a, 0);
		break;
	}
	case PMW_TEXTURE_NEW: {
		auto d = r.get<pmw_texture_desc>();
		if (r.at < r.n && !r.str().empty()) throw Fail{ "linear textures over shared memory are not supported" };
		uint64_t h = add(new_texture(d)); put(a, h);
		break;
	}
	case PMW_TEXTURE_VIEW: {
		auto src = c.get<Texture>(r.get<uint64_t>()); uint32_t format = r.get<uint32_t>();
		auto t = std::make_shared<Texture>();
		t->f = format_of(format); t->w = src->w; t->h = src->h; t->levels = src->levels;
		glGenTextures(1, &t->gl);
		glTextureView(t->gl, GL_TEXTURE_2D, src->gl, t->f.internal, 0, t->levels, 0, 1);
		uint64_t h = add(t); put(a, h); put(a, h);
		break;
	}
	case PMW_TEXTURE_IOSURFACE: {
		auto d = r.get<pmw_texture_desc>(); auto p = r.get<pmw_iosurface_plane>();
		auto t = new_texture(d);
		static int dev = -1;
		struct iosurf_open o = {}; o.id = p.surface;
		if (dev < 0) dev = open("/dev/iosurface", O_RDWR | O_CLOEXEC);
		if (dev < 0 || ioctl(dev, IOSURF_IOC_OPEN, &o)) throw Fail{ "IOSurface " + std::to_string(p.surface) };
		t->shm.reset(new Map);
		t->shm->len = (o.alloc_size + getpagesize() - 1) & ~(size_t)(getpagesize() - 1);
		t->shm->p = (uint8_t *)mmap(NULL, t->shm->len, PROT_READ | PROT_WRITE, MAP_SHARED, o.fd, 0);
		close(o.fd);
		if (t->shm->p == MAP_FAILED) { t->shm->p = NULL; throw Fail{ "IOSurface mmap" }; }
		t->offset = p.offset; t->bpr = p.bytes_per_row;
		uint64_t h = add(t); put(a, h);
		break;
	}
	case PMW_TEXTURE_REPLACE: case PMW_TEXTURE_GET: {
		auto t = c.get<Texture>(r.get<uint64_t>());
		auto g = r.get<pmw_region>(); uint32_t level = r.get<uint32_t>(); r.get<uint32_t>();
		uint64_t bpr = r.get<uint64_t>(); r.get<uint64_t>();
		if (op == PMW_TEXTURE_REPLACE) {
			const uint8_t *bytes = r.take(bpr * (g.h - 1) + g.w * t->f.bytes);
			glBindTexture(GL_TEXTURE_2D, t->gl);
			glPixelStorei(GL_UNPACK_ROW_LENGTH, bpr / t->f.bytes);
			glTexSubImage2D(GL_TEXTURE_2D, level, g.x, g.y, g.w, g.h, t->f.format, t->f.type, bytes);
			glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
		} else {
			a.resize(bpr * g.h);
			read_pixels(*t, level, g.x, g.y, g.w, g.h, bpr, a.data());
		}
		break;
	}
	case PMW_LIBRARY_NEW: case PMW_LIBRARY_FILE: {
		Bytes file; const uint8_t *data = r.p; size_t n = r.n;
		if (op == PMW_LIBRARY_FILE) {
			std::string path = r.str();
			FILE *f = fopen(path.c_str(), "rb");
			if (!f) throw Fail{ path + ": cannot open" };
			uint8_t buf[65536]; size_t k;
			while ((k = fread(buf, 1, sizeof buf, f))) put(file, buf, k);
			fclose(f); data = file.data(); n = file.size();
		}
		auto l = std::make_shared<Library>();
		char e[1024] = "";
		l->l = load_library(data, n, e, sizeof e);
		if (!l->l) throw Fail{ std::string("library: ") + e };
		add(l);
		for (int i = 0; i < reef_mtl_library_function_count(l->l); i++) { const char *s = reef_mtl_library_function_name(l->l, i); put(a, s, strlen(s) + 1); }
		break;
	}
	case PMW_LIBRARY_SOURCE: {	/* newLibraryWithSource:, by libreef-metal-msl.so (upstream/reef-msl) next to this program */
		uint32_t version = r.get<uint32_t>(), flags = r.get<uint32_t>(), n = r.get<uint32_t>();
		if (flags & 6) throw Fail{ "dynamic libraries are not supported" };
		if (n > 1024) throw Fail{ "too many macros" };
		std::vector<std::string> names(n), values(n);
		std::vector<const char *> np(n), vp(n);
		for (uint32_t i = 0; i < n; i++) {
			std::string m = r.str(); size_t eq = m.find('=');
			names[i] = m.substr(0, eq); values[i] = eq == std::string::npos ? "1" : m.substr(eq + 1);
			np[i] = names[i].c_str(); vp[i] = values[i].c_str();
		}
		reef_mtl_source_options o = {};
		o.languageVersion = version; o.fastMath = !(flags & 1); o.macroCount = n; o.names = np.data(); o.values = vp.data();
		auto l = std::make_shared<Library>();
		char e[8192] = "";
		l->l = reef_mtl_library_create_from_source((const char *)r.p + r.at, r.n - r.at, &o, e, sizeof e);
		if (!l->l) throw Fail{ e };
		add(l); put<uint32_t>(a, strlen(e)); put(a, e, strlen(e));
		for (int i = 0; i < reef_mtl_library_function_count(l->l); i++) { const char *s = reef_mtl_library_function_name(l->l, i); put(a, s, strlen(s) + 1); }
		break;
	}
	case PMW_FUNCTION_NEW: {
		auto l = c.get<Library>(r.get<uint64_t>());
		std::string name = r.str();
		if (r.at < r.n) throw Fail{ "function constants are not supported yet" };
		auto f = std::make_shared<Function>();
		char e[1024] = "";
		f->f = reef_mtl_function_create(l->l, name.c_str(), e, sizeof e);
		if (!f->f) throw Fail{ std::string("function: ") + e };
		add(f); put<uint32_t>(a, reef_mtl_function_stage(f->f));
		break;
	}
	case PMW_SAMPLER_NEW: {
		auto d = r.get<pmw_sampler_desc>();
		auto s = std::make_shared<Sampler>();
		s->gl = make_sampler(d.s, d.t, d.r, d.min, d.mag, d.mip);
		uint64_t h = add(s); put(a, h);
		break;
	}
	case PMW_DEPTH_STENCIL_NEW: {
		auto d = std::make_shared<DepthStencil>(); d->d = r.get<pmw_depth_stencil_desc>();
		uint64_t h = add(d); put(a, h);
		break;
	}
	case PMW_COMPUTE_PSO_NEW: {
		auto p = std::make_shared<ComputePso>();
		p->fn = c.get<Function>(r.get<uint64_t>());
		add(p);
		put<uint32_t>(a, 1024); put<uint32_t>(a, 32); put<uint32_t>(a, 0);
		break;
	}
	case PMW_RENDER_PSO_NEW: {
		auto d = r.get<pmw_render_desc>();
		auto p = std::make_shared<RenderPso>();
		memcpy(p->color, d.color, sizeof p->color);
		if (r.more()) {
			for (uint32_t n = r.get<uint32_t>(); n; n--) p->attributes.push_back(r.get<Attribute>());
			for (uint32_t n = r.get<uint32_t>(); n; n--) p->layouts.push_back(r.get<Layout>());
		}
		reef_mtl_translate_options o = {};
		p->v = translate(c.get<Function>(d.vertex_fn)->f, o);
		std::vector<GLuint> shaders = { compile(GL_VERTEX_SHADER, *p->v) };
		if (d.fragment_fn) {
			o.firstBuffer = p->v->count(1); o.firstTexture = p->v->count(2) + p->v->count(5); o.firstImage = p->v->count(3); o.firstLocation = 64;
			p->f = translate(c.get<Function>(d.fragment_fn)->f, o);
			shaders.push_back(compile(GL_FRAGMENT_SHADER, *p->f));
		}
		p->program = link_program(shaders);
		glGenVertexArrays(1, &p->vao); glBindVertexArray(p->vao);
		for (const Attribute &at : p->attributes) {
			GLint n; GLenum type; GLboolean norm; bool integer;
			if (!vertex_format(at.format, &n, &type, &norm, &integer)) throw Fail{ "vertex format " + std::to_string(at.format) };
			glEnableVertexAttribArray(at.index);
			if (integer) glVertexAttribIFormat(at.index, n, type, at.offset); else glVertexAttribFormat(at.index, n, type, norm, at.offset);
			glVertexAttribBinding(at.index, at.buffer);
		}
		for (const Layout &l : p->layouts) glVertexBindingDivisor(l.buffer, l.step == 2 ? l.rate : 0);
		add(p);
		break;
	}
	case PMW_COMMIT: {
		r.get<uint64_t>();
		double t0 = now_ms();
		std::string error;
		Run run(c);
		static GLuint query;
		if (stats) { if (!query) glGenQueries(1, &query); glBeginQuery(GL_TIME_ELAPSED, query); }
		try { run.execute(r); } catch (const Fail &f) { error = f.why; }
		double t1 = now_ms();
		if (stats) glEndQuery(GL_TIME_ELAPSED);
		run.finish();
		GLuint64 gpu = 0;
		if (stats) glGetQueryObjectui64v(query, GL_QUERY_RESULT, &gpu);
		GLenum e = glGetError();
		if (e && error.empty()) error = "GL error " + std::to_string(e);
		if (!error.empty()) fprintf(stderr, "pear-metal-gl: command buffer: %s\n", error.c_str());
		if (stats) fprintf(stderr, "commit: %.2f ms (GPU %.2f, encode %.2f with upload %.2f, download %.2f)\n", now_ms() - t0, gpu / 1e6, t1 - t0, run.upload_ms, run.download_ms);
		uint64_t sid = next_handle++;
		results[sid] = error;
		put(a, sid);
		break;
	}
	case PMW_WAIT: {
		uint64_t sid = r.get<uint64_t>();
		std::string e = results[sid]; results.erase(sid);
		put<uint32_t>(a, e.empty() ? 4 : 5);		/* MTLCommandBufferStatusCompleted, Error */
		put(a, e.c_str(), e.size());
		break;
	}
	default: throw Fail{ "request " + std::to_string(op) + " is not supported" };
	}
}

static bool write_all(int fd, const void *p, size_t n)
{
	const uint8_t *b = (const uint8_t *)p;
	while (n) { ssize_t w = write(fd, b, n); if (w <= 0) return false; b += w; n -= w; }
	return true;
}

/* one read of a client; every complete request in it is answered.  False: the client is gone */
static bool serve(Client &c)
{
	static uint8_t chunk[1 << 20];
	ssize_t k = read(c.fd, chunk, sizeof chunk);
	if (k <= 0) return false;
	put(c.in, chunk, k);
	while (c.in.size() >= sizeof(pmw_hdr)) {
		pmw_hdr h; memcpy(&h, c.in.data(), sizeof h);
		if (h.len > (256u << 20)) return false;
		if (c.in.size() < sizeof h + h.len) break;
		Reader r{ c.in.data() + sizeof h, h.len };
		Bytes a; uint32_t status = 0;
		try { request(c, h.op, r, a); }
		catch (const Fail &f) {
			status = 1; a.clear(); put(a, f.why.c_str(), f.why.size());
			fprintf(stderr, "pear-metal-gl: request %u: %s\n", h.op, f.why.c_str());
		}
		pmw_rep rep = { status, (uint32_t)a.size(), h.seq };
		if (!write_all(c.fd, &rep, sizeof rep) || !write_all(c.fd, a.data(), a.size())) return false;
		c.in.erase(c.in.begin(), c.in.begin() + sizeof h + h.len);
	}
	return true;
}

static int coverage(const char *path, bool verbose)
{
	FILE *f = fopen(path, "rb");
	if (!f) err(1, "%s", path);
	Bytes d; uint8_t buf[65536]; size_t k;
	while ((k = fread(buf, 1, sizeof buf, f))) put(d, buf, k);
	fclose(f);
	char e[4096] = "";
	reef_mtl_library *l = load_library(d.data(), d.size(), e, sizeof e);
	if (!l) errx(1, "%s", e);
	int n = reef_mtl_library_function_count(l), ok = 0, constants = 0;
	std::map<std::string, int> why;
	for (int i = 0; i < n; i++) {
		const char *name = reef_mtl_library_function_name(l, i);
		reef_mtl_function *fn = reef_mtl_function_create(l, name, e, sizeof e);
		std::string error;
		if (!fn) error = e;
		else {
			int stage = reef_mtl_function_stage(fn), required = 0;
			for (int j = 0; j < reef_mtl_function_constant_count(fn); j++) required |= reef_mtl_function_constant_at(fn, j)->required;
			if (required) constants++;
			else try {
				reef_mtl_translate_options o = {};
				auto st = translate(fn, o);
				glDeleteShader(compile(stage == 1 ? GL_VERTEX_SHADER : stage == 2 ? GL_FRAGMENT_SHADER : GL_COMPUTE_SHADER, *st));
				ok++;
			} catch (const Fail &x) { error = x.why; }
			reef_mtl_function_release(fn);
		}
		if (!error.empty()) {
			std::string s = error.substr(0, error.find('\n'));
			if (verbose) printf("%s: %s\n", name, s.c_str());
			size_t at = s.find(": ", s.find(": ") == std::string::npos ? 0 : s.find(": ") + 2);
			why[s.substr(at == std::string::npos ? 0 : at + 2, 90)]++;
		}
	}
	printf("functions %d: translated and compiled %d, need function constants %d, failed %d\n", n, ok, constants, n - ok - constants);
	for (auto &w : why) printf("  %4d  %s\n", w.second, w.first.c_str());
	return 0;
}

int main(int argc, char **argv)
{
	trace = getenv("PEAR_GL_TRACE") != NULL;
	stats = getenv("PEAR_GL_STATS") != NULL;
	signal(SIGPIPE, SIG_IGN);
	gl_open("/dev/dri/renderD128");
	if (argc > 2 && !strcmp(argv[1], "--coverage")) return coverage(argv[2], argc > 3);
	const char *path = argc > 1 ? argv[1] : PMW_SOCKET;
	int ls = socket(AF_UNIX, SOCK_STREAM, 0);
	struct sockaddr_un sa = {};
	sa.sun_family = AF_UNIX;
	strlcpy(sa.sun_path, path, sizeof sa.sun_path);
	unlink(path);
	if (ls < 0 || bind(ls, (struct sockaddr *)&sa, sizeof sa) || listen(ls, 16)) err(1, "%s", path);
	chmod(path, 0666);		/* as pear-metal-helper: every program of the session draws with it */
	fprintf(stderr, "pear-metal-gl: %s, %s, socket %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION), path);
	std::vector<std::unique_ptr<Client>> clients;
	for (;;) {
		std::vector<struct pollfd> p = { { ls, POLLIN, 0 } };
		for (auto &c : clients) p.push_back({ c->fd, POLLIN, 0 });
		if (poll(p.data(), p.size(), -1) <= 0) continue;
		for (size_t i = clients.size(); i > 0; i--)
			if (p[i].revents && !serve(*clients[i - 1])) { close(clients[i - 1]->fd); clients.erase(clients.begin() + i - 1); }
		if (p[0].revents) {
			int fd = accept(ls, NULL, NULL);
			if (fd >= 0) { clients.emplace_back(new Client); clients.back()->fd = fd; }
		}
	}
}
