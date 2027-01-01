/* smoke: pear-metal-gl through its socket, without a Mac program: a Metal library from source, a kernel over a shared buffer (the memory
 * both sides map) and a render pass into a texture, each checked.
 *   smoke SOCKET
 * SPDX-License-Identifier: BSD-2-Clause */
#include <sys/mman.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "../client/pmwc.h"

static const char *source = "#include <metal_stdlib>\nusing namespace metal;\n"
	"kernel void twice(device const float *in [[buffer(0)]], device float *out [[buffer(1)]], uint i [[thread_position_in_grid]]) { out[i] = in[i] * 2.0 + float(i); }\n"
	"struct V { float4 pos [[position]]; };\n"
	"vertex V quad(uint vid [[vertex_id]], constant float2 *pos [[buffer(0)]]) { V v; v.pos = float4(pos[vid], 0, 1); return v; }\n"
	"fragment float4 orange(V in [[stage_in]]) { return float4(1, 0.2, 0, 1); }\n";

static void die(const char *what, const uint8_t *a, uint32_t n) { printf("smoke: %s FAILED: %.*s\n", what, (int)n, a ? (const char *)a : ""); exit(1); }

/* a request whose answer starts with a handle */
static uint64_t ask(const char *what, uint32_t op, const void *body, uint32_t len)
{
	uint8_t *a; uint32_t n; uint64_t h = 0;
	if (pmwc_call(op, body, len, &a, &n) != 0 || n < 8) die(what, a, n);
	memcpy(&h, a, 8); free(a);
	return h;
}

int main(int argc, char **argv)
{
	if (argc < 2 || pmwc_connect(argv[1]) != 0) { printf("smoke: no server\n"); return 1; }

	size_t sl = strlen(source);
	uint8_t *q = calloc(1, 12 + sl);
	memcpy(q + 12, source, sl);
	uint64_t lib = ask("library from source", PMW_LIBRARY_SOURCE, q, (uint32_t)(12 + sl));
	free(q);
	uint64_t fk = pmwc_function(lib, "twice"), fv = pmwc_function(lib, "quad"), ff = pmwc_function(lib, "orange");
	if (!fk || !fv || !ff) die("functions", NULL, 0);

	/* compute over shared buffers */
	enum { N = 256 };
	uint64_t buf[2], cpso = ask("compute pipeline", PMW_COMPUTE_PSO_NEW, &fk, 8);
	float *mem[2];
	for (int i = 0; i < 2; i++) {
		struct { uint64_t len, options; char name[32]; } b = { N * 4, 0, "" };
		snprintf(b.name, sizeof b.name, "/pmw-smoke-%d-%d", (int)getpid(), i);
		int fd = shm_open(b.name, O_RDWR | O_CREAT, 0600);
		if (fd < 0 || ftruncate(fd, N * 4)) die("shm_open", NULL, 0);
		mem[i] = mmap(NULL, N * 4, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		buf[i] = ask("buffer", PMW_BUFFER_NEW, &b, 16 + (uint32_t)strlen(b.name) + 1);
		shm_unlink(b.name);
	}
	for (int i = 0; i < N; i++) mem[0][i] = (float)i;
	pmwc_list l = { 0 };
	pmwc_cmd(&l, PMWC_COMPUTE_BEGIN, NULL, 0);
	pmwc_cmd(&l, PMWC_SET_COMPUTE_PSO, &cpso, 8);
	for (uint32_t i = 0; i < 2; i++) {
		struct { uint32_t stage, index; uint64_t buffer, offset; } s = { 0, i, buf[i], 0 };
		pmwc_cmd(&l, PMWC_SET_BUFFER, &s, sizeof s);
	}
	uint64_t grid[6] = { N, 1, 1, 64, 1, 1 };
	pmwc_cmd(&l, PMWC_DISPATCH_THREADS, grid, sizeof grid);
	pmwc_cmd(&l, PMWC_END, NULL, 0);
	if (pmwc_commit_wait(&l) != 0) die("compute commit", NULL, 0);
	int bad = 0;
	for (int i = 0; i < N; i++) bad += mem[1][i] != 3.0f * i;
	printf("smoke: compute %s\n", bad ? "WRONG" : "ok");

	/* a quad over the top left quarter of a texture cleared to blue */
	uint8_t pd[sizeof(pmw_render_desc)] = { 0 };
	pmw_render_desc *rd = (pmw_render_desc *)pd;
	rd->vertex_fn = fv; rd->fragment_fn = ff; rd->samples = 1;
	rd->color[0] = (pmw_blend){ 70 /* RGBA8Unorm */, 0, 1, 0, 0, 1, 0, 0, 0xf };
	uint64_t rpso = ask("render pipeline", PMW_RENDER_PSO_NEW, pd, sizeof pd);
	pmw_texture_desc td = { 2, 70, 1 | 4, 0, 8, 8, 1, 1, 1, 1, 0 };
	uint64_t tex = pmwc_texture(&td);
	pmw_render_pass rp; memset(&rp, 0, sizeof rp);
	rp.color[0].tex = tex; rp.color[0].load = 2; rp.color[0].store = 1; rp.color[0].clear[2] = 1; rp.color[0].clear[3] = 1;
	struct { uint32_t stage, index; float pos[12]; } vb = { 1, 0, { -1, 1, 0, 1, -1, 0, 0, 1, 0, 0, -1, 0 } };
	struct { uint32_t primitive, pad; uint64_t start, count, instances, base; } dr = { 3, 0, 0, 6, 1, 0 };
	l.n = 0;
	pmwc_cmd(&l, PMWC_RENDER_BEGIN, &rp, sizeof rp);
	pmwc_cmd(&l, PMWC_SET_RENDER_PSO, &rpso, 8);
	pmwc_cmd(&l, PMWC_SET_BYTES, &vb, sizeof vb);
	pmwc_cmd(&l, PMWC_DRAW, &dr, sizeof dr);
	pmwc_cmd(&l, PMWC_END, NULL, 0);
	if (pmwc_commit_wait(&l) != 0) die("render commit", NULL, 0);
	uint8_t px[8 * 8 * 4];
	if (pmwc_texture_get(tex, 8, 8, px, 32) != 0) die("texture read", NULL, 0);
	int wrong = 0;
	for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++) {
		const uint8_t *p = px + (y * 8 + x) * 4; int in = x < 4 && y < 4;
		wrong += !(p[0] == (in ? 255 : 0) && p[1] == (in ? 51 : 0) && p[2] == (in ? 0 : 255) && p[3] == 255);
	}
	printf("smoke: render %s\n", wrong ? "WRONG" : "ok");
	return bad || wrong;
}
