#include <metal_stdlib>
using namespace metal;

struct PreprocessParameters {
    uint input_width, input_height, model_width, model_height;
    uint valid_model_width, valid_model_height, input_is_linear;
};

struct PackParameters {
    uint width, height;
    float interpolation;
};

struct FinishParameters {
    uint output_width, output_height, model_width, model_height;
    float interpolation;
    uint output_is_linear;
};

inline float3 encode_srgb(float3 v) {
    v = max(v, float3(0.0f));
    return select(1.055f * pow(v, float3(1.0f / 2.4f)) - 0.055f, v * 12.92f, v <= 0.0031308f);
}

inline float3 decode_srgb(float3 v) {
    return select(pow((v + 0.055f) / 1.055f, float3(2.4f)), v / 12.92f, v <= 0.04045f);
}

template <typename T>
inline float3 sample_rgb(device const T* values, uint width, uint height, float x, float y) {
    x = clamp(x, 0.0f, float(width - 1));
    y = clamp(y, 0.0f, float(height - 1));
    const uint x0 = uint(floor(x)), y0 = uint(floor(y));
    const uint x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1);
    const float fx = x - float(x0), fy = y - float(y0);
    const uint i00 = (y0 * width + x0) * 3, i10 = (y0 * width + x1) * 3;
    const uint i01 = (y1 * width + x0) * 3, i11 = (y1 * width + x1) * 3;
    const float3 a = float3(float(values[i00]), float(values[i00 + 1]), float(values[i00 + 2]));
    const float3 b = float3(float(values[i10]), float(values[i10 + 1]), float(values[i10 + 2]));
    const float3 c = float3(float(values[i01]), float(values[i01 + 1]), float(values[i01 + 2]));
    const float3 d = float3(float(values[i11]), float(values[i11 + 1]), float(values[i11 + 2]));
    return mix(mix(a, b, fx), mix(c, d, fx), fy);
}

template <typename T>
inline float4 sample_rgba(device const T* values, uint width, uint height, float x, float y) {
    x = clamp(x, 0.0f, float(width - 1));
    y = clamp(y, 0.0f, float(height - 1));
    const uint x0 = uint(floor(x)), y0 = uint(floor(y));
    const uint x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1);
    const float fx = x - float(x0), fy = y - float(y0);
    const uint i00 = (y0 * width + x0) * 4, i10 = (y0 * width + x1) * 4;
    const uint i01 = (y1 * width + x0) * 4, i11 = (y1 * width + x1) * 4;
    const float4 a = float4(float(values[i00]), float(values[i00 + 1]), float(values[i00 + 2]), float(values[i00 + 3]));
    const float4 b = float4(float(values[i10]), float(values[i10 + 1]), float(values[i10 + 2]), float(values[i10 + 3]));
    const float4 c = float4(float(values[i01]), float(values[i01 + 1]), float(values[i01 + 2]), float(values[i01 + 3]));
    const float4 d = float4(float(values[i11]), float(values[i11 + 1]), float(values[i11 + 2]), float(values[i11 + 3]));
    return mix(mix(a, b, fx), mix(c, d, fx), fy);
}

#define DECLARE_RIFE_KERNELS(T, SUFFIX) \
kernel void rife_preprocess_##SUFFIX( \
    texture2d<float, access::sample> source [[texture(0)]], \
    device T* output [[buffer(0)]], \
    constant PreprocessParameters& p [[buffer(1)]], \
    uint2 pos [[thread_position_in_grid]]) { \
    if (pos.x >= p.model_width || pos.y >= p.model_height) return; \
    constexpr sampler linear_clamp(coord::pixel, address::clamp_to_edge, filter::linear); \
    const uint2 vp = min(pos, uint2(p.valid_model_width - 1, p.valid_model_height - 1)); \
    const float2 sp = (float2(vp) + 0.5f) * float2(float(p.input_width) / float(p.valid_model_width), \
                                                    float(p.input_height) / float(p.valid_model_height)); \
    float3 rgb = source.sample(linear_clamp, sp).rgb; \
    if (p.input_is_linear != 0) rgb = encode_srgb(rgb); \
    const uint base = (pos.y * p.model_width + pos.x) * 3; \
    output[base + 0] = T(rgb.r); output[base + 1] = T(rgb.g); output[base + 2] = T(rgb.b); \
} \
kernel void rife_pack_initial_##SUFFIX( \
    device const T* prev [[buffer(0)]], device const T* curr [[buffer(1)]], \
    device const T* prev_f [[buffer(2)]], device const T* curr_f [[buffer(3)]], \
    device T* output [[buffer(4)]], constant PackParameters& p [[buffer(5)]], \
    uint2 pos [[thread_position_in_grid]]) { \
    if (pos.x >= p.width || pos.y >= p.height) return; \
    const uint pixel = pos.y * p.width + pos.x, dst = pixel * 15; \
    for (uint c = 0; c < 3; ++c) { output[dst + c] = prev[pixel * 3 + c]; output[dst + 3 + c] = curr[pixel * 3 + c]; } \
    for (uint c = 0; c < 4; ++c) { output[dst + 6 + c] = prev_f[pixel * 4 + c]; output[dst + 10 + c] = curr_f[pixel * 4 + c]; } \
    output[dst + 14] = T(p.interpolation); \
} \
kernel void rife_warp_pack_##SUFFIX( \
    device const T* prev [[buffer(0)]], device const T* curr [[buffer(1)]], \
    device const T* prev_f [[buffer(2)]], device const T* curr_f [[buffer(3)]], \
    device const T* net [[buffer(4)]], device T* output [[buffer(5)]], \
    constant PackParameters& p [[buffer(6)]], uint2 pos [[thread_position_in_grid]]) { \
    if (pos.x >= p.width || pos.y >= p.height) return; \
    const uint pixel = pos.y * p.width + pos.x, dst = pixel * 24, nbase = pixel * 13; \
    const float sx0 = float(pos.x) + float(net[nbase + 0]), sy0 = float(pos.y) + float(net[nbase + 1]); \
    const float sx1 = float(pos.x) + float(net[nbase + 2]), sy1 = float(pos.y) + float(net[nbase + 3]); \
    const float3 w0 = sample_rgb(prev, p.width, p.height, sx0, sy0); \
    const float3 w1 = sample_rgb(curr, p.width, p.height, sx1, sy1); \
    const float4 f0 = sample_rgba(prev_f, p.width, p.height, sx0, sy0); \
    const float4 f1 = sample_rgba(curr_f, p.width, p.height, sx1, sy1); \
    for (uint c = 0; c < 3; ++c) { output[dst + c] = T(w0[c]); output[dst + 3 + c] = T(w1[c]); } \
    for (uint c = 0; c < 4; ++c) { output[dst + 6 + c] = T(f0[c]); output[dst + 10 + c] = T(f1[c]); } \
    output[dst + 14] = T(p.interpolation); \
    for (uint c = 0; c < 9; ++c) output[dst + 15 + c] = net[nbase + 4 + c]; \
} \
kernel void rife_warp_and_postprocess_##SUFFIX( \
    texture2d<float, access::read> prev_tex [[texture(0)]], \
    texture2d<float, access::read> curr_tex [[texture(1)]], \
    texture2d<float, access::write> out_tex [[texture(2)]], \
    device const T* prev_buf [[buffer(0)]], device const T* curr_buf [[buffer(1)]], \
    device const T* net [[buffer(2)]], constant FinishParameters& p [[buffer(3)]], \
    uint2 pos [[thread_position_in_grid]]) { \
    if (pos.x >= p.output_width || pos.y >= p.output_height) return; \
    const uint pixel = pos.y * p.model_width + pos.x, nbase = pixel * 13; \
    const float sx0 = float(pos.x) + float(net[nbase + 0]), sy0 = float(pos.y) + float(net[nbase + 1]); \
    const float sx1 = float(pos.x) + float(net[nbase + 2]), sy1 = float(pos.y) + float(net[nbase + 3]); \
    const float3 w0 = sample_rgb(prev_buf, p.model_width, p.model_height, sx0, sy0); \
    const float3 w1 = sample_rgb(curr_buf, p.model_width, p.model_height, sx1, sy1); \
    const float mask = 1.0f / (1.0f + exp(-float(net[nbase + 4]))); \
    const float3 rgb = w0 * mask + w1 * (1.0f - mask); \
    const float3 out_rgb = p.output_is_linear != 0 ? decode_srgb(rgb) : rgb; \
    const float a = mix(prev_tex.read(pos).a, curr_tex.read(pos).a, p.interpolation); \
    out_tex.write(float4(clamp(out_rgb, 0.0f, 1.0f), a), pos); \
}

DECLARE_RIFE_KERNELS(float, f32)
DECLARE_RIFE_KERNELS(half, f16)

#undef DECLARE_RIFE_KERNELS
