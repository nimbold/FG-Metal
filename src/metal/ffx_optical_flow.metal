// This file is part of the FidelityFX SDK (Metal port for FG-Metal).
//
// Copyright (C) 2026 Advanced Micro Devices, Inc.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files(the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and /or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions :
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
//
// Metal Shading Language port of AMD FidelityFX SDK Optical Flow v5 & SCD:
//   Kits/FidelityFX/framegeneration/fsr3/include/gpu/opticalflow/
//     ffx_opticalflow_prepare_luma.h
//     ffx_opticalflow_compute_luminance_pyramid.h
//     ffx_opticalflow_generate_scd_histogram.h
//     ffx_opticalflow_compute_scd_divergence.h
//     ffx_opticalflow_compute_optical_flow_v5.h
//     ffx_opticalflow_filter_optical_flow_v5.h
//     ffx_opticalflow_scale_optical_flow_advanced_v5.h
//
// Note: `fg_hud_stability_blend` at the bottom is original FG-Metal code
// licensed under Apache-2.0.

#include <metal_stdlib>
using namespace metal;

struct FfxOpticalFlowParams {
    uint level;
    uint numLevels;
    uint sceneChanged;
    uint useGpuScd;
};

struct FfxScdParams {
    float threshold;
    uint  resetHistory;
    uint  reserved1;
    uint  reserved2;
};

struct HudStabilityParams {
    float thinDeltaMax;
    float thinEdgeMin;
    float contrastFloor;
    float ratioLow;
    float ratioHigh;
    float absDeltaMax;
    uint  reserved0;
    uint  reserved1;
};

// -----------------------------------------------------------------------------
// 1. Prepare Luma (Color -> R8Uint [0..255], 2x2 pixels per thread)
// -----------------------------------------------------------------------------
kernel void ffx_of_prepare_luma(
    texture2d<half, access::read>  inColor [[texture(0)]],
    texture2d<uint, access::write> outLuma [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint w = outLuma.get_width();
    const uint h = outLuma.get_height();
    const uint inW = inColor.get_width();
    const uint inH = inColor.get_height();

    for (uint dy = 0u; dy < 2u; dy++) {
        for (uint dx = 0u; dx < 2u; dx++) {
            uint2 pos = gid * 2u + uint2(dx, dy);
            if (pos.x < w && pos.y < h) {
                uint2 cpos = min(pos, uint2(inW - 1u, inH - 1u));
                half3 rgb = inColor.read(cpos).rgb;
                half y = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
                uint y8 = uint(clamp(y * 255.0h + 0.5h, 0.0h, 255.0h));
                outLuma.write(uint4(y8, 0u, 0u, 0u), pos);
            }
        }
    }
}

// -----------------------------------------------------------------------------
// 2. Downsample Luma 2x (R8Uint level L -> R8Uint level L+1)
// -----------------------------------------------------------------------------
kernel void ffx_of_downsample_luma_2x(
    texture2d<uint, access::read>  inLuma  [[texture(0)]],
    texture2d<uint, access::write> outLuma [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint outW = outLuma.get_width();
    const uint outH = outLuma.get_height();
    if (gid.x >= outW || gid.y >= outH) return;

    const uint inW = inLuma.get_width();
    const uint inH = inLuma.get_height();
    uint2 p0 = min(gid * 2u, uint2(inW - 1u, inH - 1u));
    uint2 p1 = min(p0 + uint2(1u, 0u), uint2(inW - 1u, inH - 1u));
    uint2 p2 = min(p0 + uint2(0u, 1u), uint2(inW - 1u, inH - 1u));
    uint2 p3 = min(p0 + uint2(1u, 1u), uint2(inW - 1u, inH - 1u));

    uint sum = inLuma.read(p0).r + inLuma.read(p1).r +
               inLuma.read(p2).r + inLuma.read(p3).r;
    uint avg = (sum + 2u) >> 2u;
    outLuma.write(uint4(avg, 0u, 0u, 0u), gid);
}

// -----------------------------------------------------------------------------
// 3. Scene Change Detection (SCD): 3x3 Spatial Luma Histograms
// -----------------------------------------------------------------------------
constant uint kScdLBase = 4u;

kernel void ffx_of_scd_histogram(
    texture2d<uint, access::read> inLuma     [[texture(0)]],
    device atomic_uint*           globalHist [[buffer(0)]],
    uint3 gid      [[thread_position_in_grid]],
    uint3 lid      [[thread_position_in_threadgroup]],
    uint  localIdx [[thread_index_in_threadgroup]])
{
    threadgroup atomic_uint scdBuffer[256 * kScdLBase];

    const uint w = inLuma.get_width();
    const uint h = inLuma.get_height();
    const uint divX = w / 3u;
    const uint divY = h / 3u;

    const uint nx = gid.z % 3u;
    const uint ny = gid.z / 3u;
    const uint startX = divX * nx;
    const uint startY = divY * ny;
    const uint stopX  = (nx == 2u) ? w : (startX + divX);
    const uint stopY  = (ny == 2u) ? h : (startY + divY);

    const uint bufferOffset = localIdx * kScdLBase;
    for (uint i = 0u; i < kScdLBase; i++) {
        atomic_store_explicit(&scdBuffer[bufferOffset + i], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint xBase = startX + 4u * gid.x;
    const uint scrambling = localIdx % kScdLBase;

    if (xBase < stopX) {
        for (uint y = startY + lid.y; y < stopY; y += 16u) {
            for (uint dx = 0u; dx < 4u; dx++) {
                uint x = xBase + dx;
                if (x < stopX) {
                    uint bin = inLuma.read(uint2(x, y)).r & 0xFFu;
                    atomic_fetch_add_explicit(&scdBuffer[bin * kScdLBase + scrambling], 1u, memory_order_relaxed);
                }
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint value = 0u;
    for (uint i = 0u; i < kScdLBase; i++) {
        value += atomic_load_explicit(&scdBuffer[bufferOffset + i], memory_order_relaxed);
    }

    if (value > 0u) {
        uint histStart = 256u * gid.z;
        atomic_fetch_add_explicit(&globalHist[histStart + localIdx], value, memory_order_relaxed);
    }
}

// -----------------------------------------------------------------------------
// 4. Scene Change Detection (SCD): Symmetric KL Divergence
// -----------------------------------------------------------------------------
kernel void ffx_of_scd_divergence(
    device atomic_uint*    globalHist [[buffer(0)]],
    device const float*    prevHist   [[buffer(1)]],
    device float*          nextHist   [[buffer(2)]],
    device uint*           scores     [[buffer(3)]],
    constant FfxScdParams& params     [[buffer(4)]],
    uint2 groupId  [[threadgroup_position_in_grid]],
    uint  localIdx [[thread_index_in_threadgroup]])
{
    threadgroup float  sourceHistogram[256];
    threadgroup float  filteredHistogram[256];
    threadgroup float  tempBuffer[256];
    threadgroup float2 tempBuffer2[256];

    const float kKernel[6] = {
        0.0088122291f, 0.027143577f, 0.065114059f, 0.12164907f, 0.17699835f, 0.20056541f
    };

    const uint histIdx = groupId.x * 256u + localIdx;
    sourceHistogram[localIdx] = float(atomic_load_explicit(&globalHist[histIdx], memory_order_relaxed));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int indexToRead = int(localIdx) - 5;
    float val = 0.0f;
    val += kKernel[0] * sourceHistogram[clamp(indexToRead + 0,  0, 255)];
    val += kKernel[1] * sourceHistogram[clamp(indexToRead + 1,  0, 255)];
    val += kKernel[2] * sourceHistogram[clamp(indexToRead + 2,  0, 255)];
    val += kKernel[3] * sourceHistogram[clamp(indexToRead + 3,  0, 255)];
    val += kKernel[4] * sourceHistogram[clamp(indexToRead + 4,  0, 255)];
    val += kKernel[5] * sourceHistogram[clamp(indexToRead + 5,  0, 255)];
    val += kKernel[4] * sourceHistogram[clamp(indexToRead + 6,  0, 255)];
    val += kKernel[3] * sourceHistogram[clamp(indexToRead + 7,  0, 255)];
    val += kKernel[2] * sourceHistogram[clamp(indexToRead + 8,  0, 255)];
    val += kKernel[1] * sourceHistogram[clamp(indexToRead + 9,  0, 255)];
    val += kKernel[0] * sourceHistogram[clamp(indexToRead + 10, 0, 255)];
    val += 1.0f;

    if (groupId.y == 0u) {
        if (localIdx == 0u) filteredHistogram[255] = 1.0f;
        else                filteredHistogram[localIdx - 1u] = val;
    } else if (groupId.y == 1u) {
        filteredHistogram[localIdx] = val;
    } else {
        if (localIdx == 255u) filteredHistogram[0] = 1.0f;
        else                  filteredHistogram[localIdx + 1u] = val;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    tempBuffer[localIdx] = filteredHistogram[localIdx];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx < 128u) tempBuffer[localIdx] += tempBuffer[localIdx + 128u];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx < 64u)  tempBuffer[localIdx] += tempBuffer[localIdx + 64u];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx < 32u)  tempBuffer[localIdx] += tempBuffer[localIdx + 32u];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx < 32u) {
        float s = simd_sum(tempBuffer[localIdx]);
        if (localIdx == 0u) tempBuffer[0] = s;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float currProb = filteredHistogram[localIdx] / tempBuffer[0];
    float prevProb = params.resetHistory ? 1.0f / 256.0f : max(prevHist[histIdx], 1e-7f);

    tempBuffer2[localIdx] = float2(
        currProb * log(currProb / prevProb),
        prevProb * log(prevProb / currProb)
    );
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (localIdx < 128u) tempBuffer2[localIdx] += tempBuffer2[localIdx + 128u];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx < 64u)  tempBuffer2[localIdx] += tempBuffer2[localIdx + 64u];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx < 32u)  tempBuffer2[localIdx] += tempBuffer2[localIdx + 32u];
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (localIdx < 32u) {
        float2 s2 = float2(simd_sum(tempBuffer2[localIdx].x), simd_sum(tempBuffer2[localIdx].y));
        if (localIdx == 0u) {
            float resFloat = 1.0f - exp(-(abs(s2.x) + abs(s2.y)));
            uint resUInt = uint((resFloat / 9.0f) * 1000000.0f);
            scores[groupId.y * 9u + groupId.x] = resUInt;
        }
    }
    if (groupId.y == 1u) nextHist[histIdx] = currProb;
}

// All three shifts must see the same previous histogram. Publish the new
// history only after the entire divergence dispatch has finished.
kernel void ffx_of_scd_commit(
    device float*          prevHist  [[buffer(0)]],
    device const float*    nextHist  [[buffer(1)]],
    device const uint*     scores    [[buffer(2)]],
    device uint*           output    [[buffer(3)]],
    constant FfxScdParams& params    [[buffer(4)]],
    uint gid [[thread_position_in_grid]])
{
    if (gid < 9u * 256u) prevHist[gid] = nextHist[gid];
    if (gid != 0u) return;

    uint3 total = 0u;
    for (uint i = 0; i < 9u; ++i)
        total += uint3(scores[i], scores[i + 9u], scores[i + 18u]);
    float value = float(min(total.x, min(total.y, total.z))) / 1000000.0f;
    uint cut = value >= params.threshold ? 1u : 0u;
    output[0] = as_type<uint>(value);
    output[1] = (params.resetHistory ? 0u : output[1] << 1u) | cut;
    output[2] = 0u;
    output[3] = cut;
}

kernel void ffx_of_fill_depth(
    texture2d<float, access::write> outDepth [[texture(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x < outDepth.get_width() && gid.y < outDepth.get_height()) {
        outDepth.write(float4(0.5f, 0.0f, 0.0f, 1.0f), gid);
    }
}

// -----------------------------------------------------------------------------
// Helpers for packed 4x uint8 luma & SAD
// -----------------------------------------------------------------------------
inline uint loadPackedLuma4(texture2d<uint, access::read> tex, int2 pos) {
    const int w = int(tex.get_width());
    const int h = int(tex.get_height());
    int y = clamp(pos.y, 0, h - 1);
    uint p0 = tex.read(uint2(clamp(pos.x + 0, 0, w - 1), y)).r & 0xFFu;
    uint p1 = tex.read(uint2(clamp(pos.x + 1, 0, w - 1), y)).r & 0xFFu;
    uint p2 = tex.read(uint2(clamp(pos.x + 2, 0, w - 1), y)).r & 0xFFu;
    uint p3 = tex.read(uint2(clamp(pos.x + 3, 0, w - 1), y)).r & 0xFFu;
    return p0 | (p1 << 8u) | (p2 << 16u) | (p3 << 24u);
}

inline uint sad4(uint a, uint b) {
    uchar4 va = as_type<uchar4>(a);
    uchar4 vb = as_type<uchar4>(b);
    uchar4 d = absdiff(va, vb);
    return uint(d.x) + uint(d.y) + uint(d.z) + uint(d.w);
}

// Each half-word collects at most 32 byte differences (8160).
// Accumulate both partial sums in one register without cross-lane carry.
inline uint packedSad4(uint a, uint b) {
    uint d = as_type<uint>(absdiff(as_type<uchar4>(a), as_type<uchar4>(b)));
    return (d & 0x00ff00ffu) + ((d >> 8u) & 0x00ff00ffu);
}

inline uint4 qsad4(uint a0, uint a1, uint ref4) {
    uint w0 = a0;
    uint w1 = (a0 >> 8u)  | (a1 << 24u);
    uint w2 = (a0 >> 16u) | (a1 << 16u);
    uint w3 = (a0 >> 24u) | (a1 << 8u);
    return uint4(packedSad4(w0, ref4), packedSad4(w1, ref4), packedSad4(w2, ref4), packedSad4(w3, ref4));
}

// -----------------------------------------------------------------------------
// 5. One SIMD group per 8x8 block, 16x16 search around the prediction.
// -----------------------------------------------------------------------------
inline uint encodeSearchCoord(int2 coord) {
    uint2 absCoord = uint2(abs(coord - 8));
    return (absCoord.y << 12u) | (absCoord.x << 8u) | (uint(coord.y) << 4u) | uint(coord.x);
}

inline int2 decodeSearchCoord(uint bits) {
    int dx = int(bits & 0xFu) - 8;
    int dy = int((bits >> 4u) & 0xFu) - 8;
    return int2(dx, dy);
}

kernel void ffx_of_compute_v5(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]],
    texture2d<uint, access::read>  secondLuma [[texture(1)]],
    texture2d<int,  access::read>  inOF       [[texture(2)]],
    texture2d<int,  access::write> outOF      [[texture(3)]],
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    device const uint*             scdOutput  [[buffer(1)]],
    uint2 groupId  [[threadgroup_position_in_grid]],
    uint  localIdx [[thread_index_in_threadgroup]])
{
    // The first 16 lanes each hold four reference pixels. All 32 lanes
    // test four horizontal offsets in each of two bands of eight rows.
    const int2 base = int2(groupId) * 8;
    const bool cut = params.sceneChanged || (params.useGpuScd && scdOutput[3]);
    if (cut) {
        if (localIdx == 0u) outOF.write(int4(0), groupId);
        return;
    }
    const int2 source = base + int2((localIdx & 1u) * 4u, localIdx >> 1u);
    const uint reference = localIdx < 16u ? loadPackedLuma4(firstLuma, source) : 0u;
    const int2 prediction = params.level + 1u == params.numLevels ? int2(0) : inOF.read(groupId).xy;
    // Zero displacement wins ties at full resolution. At coarser levels
    // the prediction has the lowest possible coordinate rank.
    const int2 first = params.level == 0u ? int2(0) : prediction;
    const uint zeroSad = simd_sum(localIdx < 16u ?
        sad4(reference, loadPackedLuma4(secondLuma, source + first)) : 0u);
    if (zeroSad == 0u) {
        if (localIdx == 0u) outOF.write(int4(first, 0, 0), groupId);
        return;
    }
    const int2 origin = base + prediction - 8;
    threadgroup uint search[24 * 6];
    for (uint i = localIdx; i < 24u * 6u; i += 32u)
        search[i] = loadPackedLuma4(secondLuma, origin + int2((i % 6u) * 4u, i / 6u));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Pure pans and correctly predicted blocks often match exactly on
    // the center row. Its rank beats every other row for equal SAD.
    const uint dx = localIdx & 15u;
    uint center = 0u;
    for (uint row = 0; row < 8; ++row) {
        uint idx = (8u + row) * 6u + (dx >> 2u) + (localIdx >> 4u);
        uint shift = (dx & 3u) * 8u;
        uint window = search[idx] >> shift;
        if (shift) window |= search[idx + 1] << (32u - shift);
        center += sad4(window, simd_shuffle(reference, ushort(2 * row + (localIdx >> 4u))));
    }
    center += simd_shuffle_xor(center, 16u);
    uint best = simd_min((center << 16u) | encodeSearchCoord(int2(dx, 8)));
    if ((best >> 16u) == 0u) {
        if (localIdx == 0u) outOF.write(int4(prediction + decodeSearchCoord(best), 0, 0), groupId);
        return;
    }
    for (int band = 0; band < 16; band += 8) {
        int x = int(localIdx & 3u);
        int y = int(localIdx >> 2u) + band;
        uint4 costs = 0u;
        for (int row = 0; row < 8; ++row) {
            int idx = (y + row) * 6 + x;
            costs += qsad4(search[idx], search[idx + 1], simd_broadcast(reference, ushort(2 * row)));
            costs += qsad4(search[idx + 1], search[idx + 2], simd_broadcast(reference, ushort(2 * row + 1)));
        }
        costs = (costs & 0xffffu) + (costs >> 16u);
        for (int k = 0; k < 4; ++k)
            best = min(best, (costs[k] << 16u) | encodeSearchCoord(int2(x * 4 + k, y)));
    }
    best = simd_min(best);
    if (localIdx == 0u) {
        int2 result = params.level == 0u && zeroSad <= (best >> 16u)
            ? int2(0) : prediction + decodeSearchCoord(best);
        outOF.write(int4(result, 0, 0), groupId);
    }
}

// -----------------------------------------------------------------------------
// 5b. Illumination-invariant Zero-Mean SAD (ZSAD) variant (Apache-2.0,
//     inspired by MIT dnullptr/MetalFG SMFG ZSAD illumination invariance).
//     Subtracts per-block mean luma before matching so weapon flashes,
//     torchlight flicker, and exposure changes do not collapse dark/thin
//     foreground motion vectors to zero or background vectors.
// -----------------------------------------------------------------------------
inline uint zsad4(uint a, uint b, int meanDiff) {
    uchar4 va = as_type<uchar4>(a);
    uchar4 vb = as_type<uchar4>(b);
    int4 da = int4(va) - int4(vb) - int4(meanDiff);
    uint4 ad = uint4(abs(da));
    return ad.x + ad.y + ad.z + ad.w;
}

inline uint sum4Bytes(uint packed) {
    uchar4 v = as_type<uchar4>(packed);
    return uint(v.x) + uint(v.y) + uint(v.z) + uint(v.w);
}

kernel void ffx_of_compute_v5_zsad(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]],
    texture2d<uint, access::read>  secondLuma [[texture(1)]],
    texture2d<int,  access::read>  inOF       [[texture(2)]],
    texture2d<int,  access::write> outOF      [[texture(3)]],
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    device const uint*             scdOutput  [[buffer(1)]],
    uint2 groupId  [[threadgroup_position_in_grid]],
    uint  localIdx [[thread_index_in_threadgroup]])
{
    const int2 base = int2(groupId) * 8;
    const bool cut = params.sceneChanged || (params.useGpuScd && scdOutput[3]);
    if (cut) {
        if (localIdx == 0u) outOF.write(int4(0), groupId);
        return;
    }
    const int2 source = base + int2((localIdx & 1u) * 4u, localIdx >> 1u);
    const uint reference = localIdx < 16u ? loadPackedLuma4(firstLuma, source) : 0u;
    const int2 prediction = params.level + 1u == params.numLevels ? int2(0) : inOF.read(groupId).xy;

    const int2 first = params.level == 0u ? int2(0) : prediction;
    const uint firstSample = localIdx < 16u ? loadPackedLuma4(secondLuma, source + first) : 0u;
    const uint zeroSad = simd_sum(localIdx < 16u ? sad4(reference, firstSample) : 0u);
    if (zeroSad == 0u) {
        if (localIdx == 0u) outOF.write(int4(first, 0, 0), groupId);
        return;
    }

    const int refMean = int(simd_sum(localIdx < 16u ? sum4Bytes(reference) : 0u) >> 6u);
    const int firstMean = int(simd_sum(localIdx < 16u ? sum4Bytes(firstSample) : 0u) >> 6u);
    // Clamp mean shift to +/-32 so ZSAD compensates illumination changes
    // without falsely matching completely different flat brightness surfaces.
    const int zeroMeanDiff = clamp(refMean - firstMean, -32, 32);
    const uint zeroZsad = simd_sum(localIdx < 16u ? zsad4(reference, firstSample, zeroMeanDiff) : 0u);

    const int2 origin = base + prediction - 8;
    threadgroup uint search[24 * 6];
    for (uint i = localIdx; i < 24u * 6u; i += 32u)
        search[i] = loadPackedLuma4(secondLuma, origin + int2((i % 6u) * 4u, i / 6u));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint best = 0xffffffffu;
    for (int band = 0; band < 16; band += 8) {
        const int x = int(localIdx & 3u);
        const int y = int(localIdx >> 2u) + band;
        uint4 sums = 0u;
        for (int row = 0; row < 8; ++row) {
            int idx = (y + row) * 6 + x;
            uint a0 = search[idx], a1 = search[idx + 1], a2 = search[idx + 2];
            uint w0_l = a0, w1_l = (a0 >> 8u) | (a1 << 24u), w2_l = (a0 >> 16u) | (a1 << 16u), w3_l = (a0 >> 24u) | (a1 << 8u);
            uint w0_r = a1, w1_r = (a1 >> 8u) | (a2 << 24u), w2_r = (a1 >> 16u) | (a2 << 16u), w3_r = (a1 >> 24u) | (a2 << 8u);
            sums.x += sum4Bytes(w0_l) + sum4Bytes(w0_r);
            sums.y += sum4Bytes(w1_l) + sum4Bytes(w1_r);
            sums.z += sum4Bytes(w2_l) + sum4Bytes(w2_r);
            sums.w += sum4Bytes(w3_l) + sum4Bytes(w3_r);
        }
        int4 mdiff = clamp(int4(refMean) - int4(sums >> 6u), int4(-32), int4(32));
        uint4 costs = 0u;
        for (int row = 0; row < 8; ++row) {
            int idx = (y + row) * 6 + x;
            uint a0 = search[idx], a1 = search[idx + 1], a2 = search[idx + 2];
            uint r0 = simd_broadcast(reference, ushort(2 * row));
            uint r1 = simd_broadcast(reference, ushort(2 * row + 1));
            uint w0_l = a0, w1_l = (a0 >> 8u) | (a1 << 24u), w2_l = (a0 >> 16u) | (a1 << 16u), w3_l = (a0 >> 24u) | (a1 << 8u);
            uint w0_r = a1, w1_r = (a1 >> 8u) | (a2 << 24u), w2_r = (a1 >> 16u) | (a2 << 16u), w3_r = (a1 >> 24u) | (a2 << 8u);
            costs.x += zsad4(r0, w0_l, mdiff.x) + zsad4(r1, w0_r, mdiff.x);
            costs.y += zsad4(r0, w1_l, mdiff.y) + zsad4(r1, w1_r, mdiff.y);
            costs.z += zsad4(r0, w2_l, mdiff.z) + zsad4(r1, w2_r, mdiff.z);
            costs.w += zsad4(r0, w3_l, mdiff.w) + zsad4(r1, w3_r, mdiff.w);
        }
        for (int k = 0; k < 4; ++k) {
            // Mild DC penalty (2x |meanDiff|) keeps exact-luminance matches
            // preferred on equal gradient energy while handling lighting shifts.
            uint c = min(costs[k] + uint(abs(mdiff[k]) * 2), 0xffffu);
            best = min(best, (c << 16u) | encodeSearchCoord(int2(x * 4 + k, y)));
        }
    }
    best = simd_min(best);
    if (localIdx == 0u) {
        uint zc = min(zeroZsad + uint(abs(zeroMeanDiff) * 2), 0xffffu);
        int2 result = params.level == 0u && zc <= (best >> 16u)
            ? int2(0) : prediction + decodeSearchCoord(best);
        outOF.write(int4(result, 0, 0), groupId);
    }
}

// -----------------------------------------------------------------------------
// 6. Filter Optical Flow v5 (3x3 vector median by L2 distance)
// -----------------------------------------------------------------------------
kernel void ffx_of_filter_v5(
    texture2d<int, access::read>  inOF  [[texture(0)]],
    texture2d<int, access::write> outOF [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    const int w = int(outOF.get_width());
    const int h = int(outOF.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    const int inW = int(inOF.get_width());
    const int inH = int(inOF.get_height());

    int2 tmpMV[9];
    int idx = 0;
    for (int xx = -1; xx <= 1; xx++) {
        for (int yy = -1; yy <= 1; yy++) {
            int2 p = clamp(int2(gid) + int2(xx, yy), int2(0), int2(inW - 1, inH - 1));
            tmpMV[idx++] = inOF.read(uint2(p)).xy;
        }
    }

    // Minimizing sum_j |v_i - v_j|^2 is equivalent to minimizing
    // |9*v_i - sum_j v_j|^2. Keep the original first-index tie break.
    int2 total = int2(0);
    for (int i = 0; i < 9; ++i) total += tmpMV[i];
    uint best = 0xffffffffu;
    uint minIdx = 0;
    for (uint i = 0; i < 9; ++i) {
        int2 d = 9 * tmpMV[i] - total;
        uint score = uint(d.x * d.x + d.y * d.y);
        if (score < best) {
            best = score;
            minIdx = i;
        }
    }
    outOF.write(int4(tmpMV[minIdx].x, tmpMV[minIdx].y, 0, 0), gid);
}

// -----------------------------------------------------------------------------
// 7. Scale Optical Flow Advanced v5 (coarse level L -> fine level L-1)
// -----------------------------------------------------------------------------
kernel void ffx_of_scale_v5(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]],
    texture2d<uint, access::read>  secondLuma [[texture(1)]],
    texture2d<int,  access::read>  inOF       [[texture(2)]],
    texture2d<int,  access::write> outOF      [[texture(3)]],
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    device const uint*             scdOutput  [[buffer(1)]],
    uint3 gid [[thread_position_in_grid]],
    uint3 lid [[thread_position_in_threadgroup]])
{
    threadgroup int2 nearestVectors[4][4][4];
    threadgroup uint localRegion[4][4][4];
    threadgroup uint sads[4][4][4];

    const uint outW = outOF.get_width();
    const uint outH = outOF.get_height();

    const bool isCut = (params.sceneChanged != 0u) || (params.useGpuScd != 0u && scdOutput[3] != 0u);
    if (isCut) {
        if (lid.z == 0u && gid.x < outW && gid.y < outH) {
            outOF.write(int4(0, 0, 0, 0), gid.xy);
        }
        return;
    }

    const int inW = int(inOF.get_width());
    const int inH = int(inOF.get_height());

    int xOffset = int(lid.z % 2u) - 1 + int(gid.x % 2u);
    int yOffset = int(lid.z / 2u) - 1 + int(gid.y % 2u);

    int2 srcOFPos = clamp(int2(int(gid.x / 2u) + xOffset, int(gid.y / 2u) + yOffset),
                          int2(0), int2(inW - 1, inH - 1));
    int2 nearestVector = inOF.read(uint2(srcOFPos)).xy;
    nearestVectors[lid.z][lid.y][lid.x] = nearestVector * 2;

    int2 lumaPos = int2(int(gid.x) * 4, int(gid.y) * 4 + int(lid.z));
    localRegion[lid.z][lid.y][lid.x] = loadPackedLuma4(firstLuma, lumaPos);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint sad = 0u;
    for (int n = 0; n < 4; n++) {
        int2 secPos = int2(int(gid.x) * 4, int(gid.y) * 4 + n) + nearestVector;
        uint secPacked = loadPackedLuma4(secondLuma, secPos);
        sad += sad4(localRegion[n][lid.y][lid.x], secPacked);
    }
    sads[lid.z][lid.y][lid.x] = sad;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (lid.z == 0u && gid.x < outW && gid.y < outH) {
        uint bestSad = 0xFFFFFFFFu;
        int bestId = 0;
        for (int n = 0; n < 4; n++) {
            uint s = sads[n][lid.y][lid.x];
            if (s < bestSad) {
                bestSad = s;
                bestId = n;
            }
        }
        int2 outputVector = nearestVectors[bestId][lid.y][lid.x];
        outOF.write(int4(outputVector.x, outputVector.y, 0, 0), gid.xy);
    }
}

// -----------------------------------------------------------------------------
// 8. Export & Upsample Motion Vectors (RG16Sint -> RG16Float -> Fullres)
// -----------------------------------------------------------------------------
kernel void ffx_of_export_rg16f(
    texture2d<int,  access::read>  inOF  [[texture(0)]],
    texture2d<half, access::write> outMV [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outMV.get_width() || gid.y >= outMV.get_height()) return;
    int2 mv = inOF.read(gid).xy;
    outMV.write(half4(half(mv.x), half(mv.y), 0.0h, 1.0h), gid);
}

kernel void ffx_of_upsample_mv_bilinear(
    texture2d<half, access::sample> inMV  [[texture(0)]],
    texture2d<half, access::write>  outMV [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outMV.get_width() || gid.y >= outMV.get_height()) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(outMV.get_width(), outMV.get_height());
    half2 v = inMV.sample(s, uv).xy;
    outMV.write(half4(v.x, v.y, 0.0h, 1.0h), gid);
}

// -----------------------------------------------------------------------------
// 9. Clean-Room Separable HUD Stability Blend (Apache-2.0, FG-Metal Original)
// -----------------------------------------------------------------------------
constant int kHudTileW = 16;
constant int kHudTileH = 16;
constant int kHudHalo  = 3;
constant int kHudPadW  = kHudTileW + 2 * kHudHalo; // 22
constant int kHudPadH  = kHudTileH + 2 * kHudHalo; // 22
constant int kHudWinW  = kHudTileW + 4;            // 20
constant int kHudWinH  = kHudTileH + 4;            // 20

inline half max3h(half3 v) {
    return max(v.r, max(v.g, v.b));
}

kernel void fg_hud_stability_blend(
    texture2d<half, access::read>  prevColor   [[texture(0)]],
    texture2d<half, access::read>  currColor   [[texture(1)]],
    texture2d<half, access::read>  interpColor [[texture(2)]],
    texture2d<half, access::write> outColor    [[texture(3)]],
    constant HudStabilityParams&   params      [[buffer(0)]],
    uint2 gid  [[thread_position_in_grid]],
    uint2 lid  [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]])
{
    threadgroup half4 tileA[kHudPadW * kHudPadH];
    threadgroup half4 tileB[kHudPadW * kHudPadH];
    threadgroup half2 dcTile[kHudWinW * kHudWinH];
    threadgroup half4 horiz[kHudTileW * kHudWinH];

    const int w = int(outColor.get_width());
    const int h = int(outColor.get_height());
    const int2 origin = int2(tgid) * int2(kHudTileW, kHudTileH) - int2(kHudHalo, kHudHalo);
    const uint threads = uint(kHudTileW * kHudTileH);
    const uint linear = lid.y * uint(kHudTileW) + lid.x;

    for (uint i = linear; i < uint(kHudPadW * kHudPadH); i += threads) {
        int tx = int(i) % kHudPadW;
        int ty = int(i) / kHudPadW;
        int2 p = clamp(origin + int2(tx, ty), int2(0), int2(w - 1, h - 1));
        tileA[i] = prevColor.read(uint2(p));
        tileB[i] = currColor.read(uint2(p));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int offsets[4] = { 1, -1, kHudPadW, -kHudPadW };
    for (uint i = linear; i < uint(kHudWinW * kHudWinH); i += threads) {
        int wx = int(i) % kHudWinW;
        int wy = int(i) / kHudWinW;
        int pIdx = (wy + 1) * kHudPadW + (wx + 1);
        half3 pa = tileA[pIdx].rgb;
        half3 pb = tileB[pIdx].rgb;
        half d = max3h(abs(pb - pa));
        half c = 0.0h;
        for (int k = 0; k < 4; k++) {
            half3 na = tileA[pIdx + offsets[k]].rgb;
            half3 nb = tileB[pIdx + offsets[k]].rgb;
            c = max(c, min(max3h(abs(na - pa)), max3h(abs(nb - pb))));
        }
        dcTile[i] = half2(d, c);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint i = linear; i < uint(kHudTileW * kHudWinH); i += threads) {
        int hx = int(i) % kHudTileW;
        int hy = int(i) / kHudTileW;
        int base = hy * kHudWinW + (hx + 2);
        half sumD_h = 0.0h;
        half maxD_h = 0.0h;
        half maxC_h = 0.0h;
        for (int dx = -2; dx <= 2; dx++) {
            half2 dc = dcTile[base + dx];
            sumD_h += dc.x;
            maxD_h = max(maxD_h, dc.x);
            maxC_h = max(maxC_h, dc.y);
        }
        horiz[i] = half4(sumD_h, maxD_h, maxC_h, 0.0h);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (int(gid.x) >= w || int(gid.y) >= h) return;

    const int cx = int(lid.x) + kHudHalo;
    const int cy = int(lid.y) + kHudHalo;
    const int selfIdx = cy * kHudPadW + cx;

    const half3 selfA = tileA[selfIdx].rgb;
    const half3 selfB = tileB[selfIdx].rgb;
    const half4 interpSample = interpColor.read(gid);
    const half3 interpRGB = interpSample.rgb;

    const half thinDeltaMax = half(params.thinDeltaMax);
    const half thinEdgeMin  = half(params.thinEdgeMin);

    bool isThinHUD = false;
    uint matching = 0u;
    const half selfDelta = max3h(abs(selfB - selfA));
    // Outside both stability thresholds neither branch can contribute.
    // An opacity fade can keep RGB constant for the entire transition.
    if (tileA[selfIdx].a != tileB[selfIdx].a ||
        selfDelta > max(thinDeltaMax, half(params.absDeltaMax))) {
        outColor.write(interpSample, gid);
        return;
    }
    if (selfDelta <= thinDeltaMax) {
        bool hasStaticNeighbor = false;
        half weakestEdge = 1.0h;
        half sharedEdge = 0.0h;
        for (int k = 0; k < 4; k++) {
            const half3 na = tileA[selfIdx + offsets[k]].rgb;
            const half3 nb = tileB[selfIdx + offsets[k]].rgb;
            const half nd = max3h(abs(nb - na));
            hasStaticNeighbor = hasStaticNeighbor || (nd <= thinDeltaMax);
            const half ea = max3h(abs(na - selfA));
            const half eb = max3h(abs(nb - selfB));
            matching += uint(max(ea, eb) == 0.0h);
            weakestEdge = min(weakestEdge, min(ea, eb));
            sharedEdge = max(sharedEdge, min(ea, eb));
        }
        isThinHUD = (hasStaticNeighbor && sharedEdge >= thinEdgeMin) ||
                    (selfDelta == 0.0h && weakestEdge >= thinEdgeMin);
    }

    half sumD = 0.0h;
    half maxD = 0.0h;
    half maxC = 0.0h;
    for (int dy = -2; dy <= 2; dy++) {
        half4 hval = horiz[(int(lid.y) + 2 + dy) * kHudTileW + int(lid.x)];
        sumD += hval.x;
        maxD = max(maxD, hval.y);
        maxC = max(maxC, hval.z);
    }

    half meanD = sumD * (1.0h / 25.0h);
    half D = mix(meanD, maxD, 0.5h);
    half wRegion = 0.0h;
    if (maxD <= half(params.absDeltaMax)) {
        half C = max(maxC, half(params.contrastFloor));
        half ratio = D / C;
        wRegion = 1.0h - smoothstep(half(params.ratioLow), half(params.ratioHigh), ratio);
    }

    // A junction or the inside rim of a solid glyph can have no
    // direct contrast. Require persistent edge evidence in the 5x5 window.
    if (isThinHUD || (selfDelta == 0.0h && matching >= 2u && maxC >= half(params.contrastFloor))) {
        outColor.write(tileB[selfIdx], gid);
    } else {
        half3 stableRGB = 0.5h * selfA + 0.5h * selfB;
        outColor.write(half4(mix(interpRGB, stableRGB, wRegion), interpSample.a), gid);
    }
}
