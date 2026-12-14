// Operations whose AIR declarations must be the ones Apple's compiler writes: compiled by pear-msl and (in CI) by Apple's metal, and every kernel here must make a
// compute pipeline on pearOS (tests/msl/probe.py).
#include <metal_stdlib>
using namespace metal;

kernel void tex_read(texture2d<float, access::read> a [[texture(0)]], texture2d<float, access::write> b [[texture(1)]], uint2 p [[thread_position_in_grid]])
{ b.write(a.read(p), p); }
kernel void tex_read_sample(texture2d<float> a [[texture(0)]], device float4 *o [[buffer(0)]], uint2 p [[thread_position_in_grid]])
{ o[p.x] = a.read(p, 0); }
kernel void tex_rw(texture2d<uint, access::read_write> a [[texture(0)]], uint2 p [[thread_position_in_grid]])
{ a.write(a.read(p) + 1, p); }
kernel void tex_kinds(texture1d<float, access::read> a [[texture(0)]], texture1d_array<float, access::read> b [[texture(1)]], texture2d_array<float, access::read> c [[texture(2)]],
                      texture3d<float, access::read> d [[texture(3)]], texturecube<float> e [[texture(4)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]])
{ o[i] = a.read(i) + b.read(i, 0) + c.read(uint2(i, 0), 0) + d.read(uint3(i, 0, 0)) + e.read(uint2(i, 0), 0); }
kernel void tex_more(texture2d_ms<float> a [[texture(0)]], texture_buffer<float, access::read> b [[texture(1)]], texture_buffer<float, access::write> c [[texture(2)]],
                     texturecube_array<float> e [[texture(3)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]])
{ o[i] = a.read(uint2(i, 0), 1) + b.read(i) + e.read(uint2(i, 0), 0, 0); c.write(o[i], i); }
kernel void tex_write_kinds(texture1d<float, access::write> a [[texture(0)]], texture1d_array<float, access::write> b [[texture(1)]], texture2d_array<float, access::write> c [[texture(2)]],
                            texture3d<float, access::write> d [[texture(3)]], uint i [[thread_position_in_grid]])
{ a.write(float4(1), i); b.write(float4(1), i, 0); c.write(float4(1), uint2(i, 0), 0); d.write(float4(1), uint3(i, 0, 0)); }
kernel void tex_sample(texture2d<float> a [[texture(0)]], sampler s [[sampler(0)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]])
{ o[i] = a.sample(s, float2(0.5), level(0)) + a.gather(s, float2(0.5)) + float4(a.get_width() + a.get_height()); }
kernel void depth_read(depth2d<float> a [[texture(0)]], sampler s [[sampler(0)]], device float *o [[buffer(0)]], uint i [[thread_position_in_grid]])
{ o[i] = a.read(uint2(i, 0)) + a.sample(s, float2(0.5), level(0)) + a.sample_compare(s, float2(0.5), 0.5, level(0)); }
kernel void simd_reduce(device float *o [[buffer(0)]], device uint *u [[buffer(1)]], device int *n [[buffer(2)]], uint i [[thread_position_in_grid]])
{ o[i] = simd_sum(o[i]) + simd_product(o[i]) + simd_min(o[i]) + simd_max(o[i]) + simd_prefix_inclusive_sum(o[i]) + simd_prefix_exclusive_sum(o[i]);
  u[i] = simd_and(u[i]) + simd_or(u[i]) + simd_xor(u[i]) + simd_sum(u[i]) + simd_max(u[i]); n[i] = simd_sum(n[i]) + simd_min(n[i]); }
kernel void simd_lanes(device float4 *o [[buffer(0)]], device uint *u [[buffer(1)]], uint i [[thread_position_in_grid]], uint k [[thread_index_in_simdgroup]])
{ o[i] = simd_broadcast(o[i], ushort(0)) + simd_broadcast_first(o[i]) + simd_shuffle(o[i], ushort(k)) + simd_shuffle_up(o[i], ushort(1)) + simd_shuffle_down(o[i], ushort(1)) + simd_shuffle_xor(o[i], ushort(1));
  u[i] = uint(simd_all(u[i] > 0)) + uint(simd_any(u[i] > 1)) + uint(simd_is_first()); }
kernel void atomics(device atomic_uint *a [[buffer(0)]], device atomic_int *b [[buffer(1)]], threadgroup atomic_uint *g [[threadgroup(0)]], uint i [[thread_position_in_grid]])
{ uint e = 0; atomic_fetch_add_explicit(a, 1, memory_order_relaxed); atomic_fetch_min_explicit(b, int(i), memory_order_relaxed); atomic_exchange_explicit(a, i, memory_order_relaxed);
  atomic_compare_exchange_weak_explicit(a, &e, i, memory_order_relaxed, memory_order_relaxed); atomic_store_explicit(g, atomic_load_explicit(a, memory_order_relaxed), memory_order_relaxed);
  atomic_fetch_or_explicit(g, 1, memory_order_relaxed); threadgroup_barrier(mem_flags::mem_threadgroup); simdgroup_barrier(mem_flags::mem_none); }
kernel void math_float(device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]])
{ float4 x = o[i]; o[i] = sin(x) + cos(x) + tan(x) + exp(x) + exp2(x) + log(x) + log2(x) + log10(x) + pow(x, x) + powr(x, x) + sqrt(x) + rsqrt(x) + fabs(x) + floor(x) + ceil(x) + round(x) + trunc(x) + rint(x) + fract(x)
  + atan2(x, x) + atan(x) + asin(x) + acos(x) + sinh(x) + cosh(x) + tanh(x) + fmod(x, x) + step(x, x) + smoothstep(x, x + 1, x) + sign(x) + saturate(x) + fmin3(x, x, x) + fmax3(x, x, x) + median3(x, x, x) + fdim(x, x) + exp10(x) + copysign(x, x);
  o[i] += float4(length(x) + distance(x, x) + dot(x, x) + length_squared(x)) + reflect(x, normalize(x)) + refract(x, x, 0.5f) + faceforward(x, x, x) + float4(cross(x.xyz, x.yzw), 1) + float4(all(x > 0) || any(x < 0)) + select(x, x + 1, isnan(x) || isinf(x)); }
kernel void math_int(device uint4 *u [[buffer(0)]], device int4 *n [[buffer(1)]], device half4 *h [[buffer(2)]], uint i [[thread_position_in_grid]])
{ u[i] = popcount(u[i]) + clz(u[i]) + ctz(u[i]) + reverse_bits(u[i]) + min(u[i], 7u) + max(u[i], 1u) + mulhi(u[i], u[i]) + rotate(u[i], u[i]) + extract_bits(u[i], 1, 3) + insert_bits(u[i], u[i], 1, 3);
  n[i] = abs(n[i]) + clamp(n[i], -1, 1) + as_type<int4>(u[i]) + int4(h[i]) + addsat(n[i], n[i]) + hadd(n[i], n[i]); h[i] = sin(h[i]) + sqrt(h[i]) + half4(u[i]); }
kernel void pack(device uint *o [[buffer(0)]], device float4 *f [[buffer(1)]], uint i [[thread_position_in_grid]])
{ o[i] = pack_float_to_unorm4x8(f[i]) + pack_float_to_snorm2x16(f[i].xy); f[i] = unpack_unorm4x8_to_float(o[i]) + float4(unpack_snorm2x16_to_float(o[i]), 0, 0); }
