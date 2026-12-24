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
// Metal Shading Language port of AMD FidelityFX SDK Optical Flow v5 & SCD.
// `ffx_of_compute_v5_zsad` and `fg_hud_stability_blend` are FG-Metal
// extensions licensed under Apache-2.0.

#include <metal_stdlib>
using namespace metal;

struct FfxOpticalFlowParams {
    uint level, numLevels, sceneChanged, useGpuScd;
};
struct FfxScdParams {
    float threshold;
    uint resetHistory, reserved1, reserved2;
};
struct FfxPyramidParams {
    uint writeNext;
    uint r0, r1, r2;
};
struct HudStabilityParams {
    float thinDeltaMax, thinEdgeMin, contrastFloor, ratioLow, ratioHigh, absDeltaMax;
    uint reserved0, reserved1;
};

// -----------------------------------------------------------------------------
// 1. Prepare Luma (Color -> R8Uint level 0 + optional fused level 1)
// -----------------------------------------------------------------------------
kernel void ffx_of_prepare_luma(
    texture2d<half, access::read>  inColor  [[texture(0)]],
    texture2d<uint, access::write> outLuma0 [[texture(1)]],
    texture2d<uint, access::write> outLuma1 [[texture(2)]],
    constant FfxPyramidParams&     params   [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint w = outLuma0.get_width(), h = outLuma0.get_height();
    const uint inW = inColor.get_width(), inH = inColor.get_height();
    const uint2 base = gid * 2u;
    if (base.x >= w || base.y >= h) return;

    const uint limW = min(w, inW) - 1u, limH = min(h, inH) - 1u;
    uint sum = 0u;
    for (uint dy = 0u; dy < 2u; dy++) {
        for (uint dx = 0u; dx < 2u; dx++) {
            uint2 pos = base + uint2(dx, dy);
            uint2 cpos = min(pos, uint2(limW, limH));
            half y = dot(inColor.read(cpos).rgb, half3(0.2126h, 0.7152h, 0.0722h));
            y = isfinite(y) ? clamp(y, 0.0h, 1.0h) : 0.0h;
            uint y8 = uint(clamp(y * 255.0h + 0.5h, 0.0h, 255.0h));
            if (pos.x < w && pos.y < h) outLuma0.write(uint4(y8, 0u, 0u, 0u), pos);
            sum += y8;
        }
    }
    if (params.writeNext != 0u && gid.x < outLuma1.get_width() && gid.y < outLuma1.get_height()) {
        outLuma1.write(uint4((sum + 2u) >> 2u, 0u, 0u, 0u), gid);
    }
}

// -----------------------------------------------------------------------------
// 2. Downsample Luma 2x (level L -> level L+1 + optional fused level L+2)
// -----------------------------------------------------------------------------
inline uint downsample2xAt(texture2d<uint, access::read> inLuma, uint2 pos, uint inW, uint inH) {
    uint2 lim = uint2(inW - 1u, inH - 1u);
    uint2 p0 = min(pos * 2u, lim);
    uint2 p1 = min(p0 + uint2(1u, 0u), lim);
    uint2 p2 = min(p0 + uint2(0u, 1u), lim);
    uint2 p3 = min(p0 + uint2(1u, 1u), lim);
    return (inLuma.read(p0).r + inLuma.read(p1).r + inLuma.read(p2).r + inLuma.read(p3).r + 2u) >> 2u;
}

kernel void ffx_of_downsample_luma_2x(
    texture2d<uint, access::read>  inLuma   [[texture(0)]],
    texture2d<uint, access::write> outLuma1 [[texture(1)]],
    texture2d<uint, access::write> outLuma2 [[texture(2)]],
    constant FfxPyramidParams&     params   [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint inW = inLuma.get_width(), inH = inLuma.get_height();
    const uint w1 = outLuma1.get_width(), h1 = outLuma1.get_height();
    if (params.writeNext == 0u) {
        if (gid.x >= w1 || gid.y >= h1) return;
        outLuma1.write(uint4(downsample2xAt(inLuma, gid, inW, inH), 0u, 0u, 0u), gid);
        return;
    }
    const uint w2 = outLuma2.get_width(), h2 = outLuma2.get_height();
    if (gid.x >= w2 || gid.y >= h2) return;
    uint sum = 0u;
    for (uint dy = 0u; dy < 2u; dy++) {
        for (uint dx = 0u; dx < 2u; dx++) {
            uint2 pos = gid * 2u + uint2(dx, dy);
            uint2 cpos = min(pos, uint2(w1 - 1u, h1 - 1u));
            uint v = downsample2xAt(inLuma, cpos, inW, inH);
            if (pos.x < w1 && pos.y < h1) outLuma1.write(uint4(v, 0u, 0u, 0u), pos);
            sum += v;
        }
    }
    outLuma2.write(uint4((sum + 2u) >> 2u, 0u, 0u, 0u), gid);
}

// -----------------------------------------------------------------------------
// 3. Scene Change Detection (SCD): 3x3 Spatial Luma Histograms & KL Divergence
// -----------------------------------------------------------------------------
constant uint kScdLBase = 4u;

kernel void ffx_of_scd_histogram(
    texture2d<uint, access::read> inLuma     [[texture(0)]],
    device atomic_uint*           globalHist [[buffer(0)]],
    uint3 gid [[thread_position_in_grid]], uint3 lid [[thread_position_in_threadgroup]],
    uint localIdx [[thread_index_in_threadgroup]])
{
    threadgroup atomic_uint scdBuffer[256 * kScdLBase];
    const uint w = inLuma.get_width(), h = inLuma.get_height();
    const uint divX = w / 3u, divY = h / 3u;
    const uint nx = gid.z % 3u, ny = gid.z / 3u;
    const uint startX = divX * nx, startY = divY * ny;
    const uint stopX = (nx == 2u) ? w : (startX + divX);
    const uint stopY = (ny == 2u) ? h : (startY + divY);

    const uint bufOff = localIdx * kScdLBase;
    for (uint i = 0u; i < kScdLBase; i++) atomic_store_explicit(&scdBuffer[bufOff + i], 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint xBase = startX + 4u * gid.x;
    const uint scram = localIdx % kScdLBase;
    if (xBase < stopX) {
        for (uint y = startY + lid.y; y < stopY; y += 16u) {
            for (uint dx = 0u; dx < 4u; dx++) {
                uint x = xBase + dx;
                if (x < stopX) {
                    uint bin = inLuma.read(uint2(x, y)).r & 0xFFu;
                    atomic_fetch_add_explicit(&scdBuffer[bin * kScdLBase + scram], 1u, memory_order_relaxed);
                }
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint value = 0u;
    for (uint i = 0u; i < kScdLBase; i++) value += atomic_load_explicit(&scdBuffer[bufOff + i], memory_order_relaxed);
    if (value > 0u) atomic_fetch_add_explicit(&globalHist[256u * gid.z + localIdx], value, memory_order_relaxed);
}

kernel void ffx_of_scd_divergence(
    device atomic_uint*    globalHist [[buffer(0)]],
    device const float*    prevHist   [[buffer(1)]],
    device float*          nextHist   [[buffer(2)]],
    device uint*           scores     [[buffer(3)]],
    constant FfxScdParams& params     [[buffer(4)]],
    uint2 groupId [[threadgroup_position_in_grid]], uint localIdx [[thread_index_in_threadgroup]],
    uint simdLane [[thread_index_in_simdgroup]], uint simdId [[simdgroup_index_in_threadgroup]],
    uint simdGroups [[simdgroups_per_threadgroup]])
{
    threadgroup float srcH[256], filtH[256], tgSum[32];
    threadgroup float2 tgKl[32];
    const float kK[6] = {0.0088122291f, 0.027143577f, 0.065114059f, 0.12164907f, 0.17699835f, 0.20056541f};

    const uint histIdx = groupId.x * 256u + localIdx;
    srcH[localIdx] = float(atomic_load_explicit(&globalHist[histIdx], memory_order_relaxed));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int base = int(localIdx) - 5;
    float val = 1.0f;
    for (int k = 0; k < 5; ++k) {
        val += kK[k] * (srcH[clamp(base + k, 0, 255)] + srcH[clamp(base + 10 - k, 0, 255)]);
    }
    val += kK[5] * srcH[clamp(base + 5, 0, 255)];

    if (groupId.y == 0u) filtH[localIdx == 0u ? 255u : localIdx - 1u] = localIdx == 0u ? 1.0f : val;
    else if (groupId.y == 1u) filtH[localIdx] = val;
    else filtH[localIdx == 255u ? 0u : localIdx + 1u] = localIdx == 255u ? 1.0f : val;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // SIMD-width-agnostic two-stage reduction (works on 32-wide and 64-wide GPUs).
    float partSum = simd_sum(filtH[localIdx]);
    if (simdLane == 0u) tgSum[simdId] = partSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx == 0u) {
        float tot = 0.0f;
        for (uint i = 0u; i < simdGroups; ++i) tot += tgSum[i];
        tgSum[0] = tot;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float currProb = filtH[localIdx] / tgSum[0];
    float prevProb = params.resetHistory ? (1.0f / 256.0f) : max(prevHist[histIdx], 1e-7f);
    float klA = simd_sum(currProb * log(currProb / prevProb));
    float klB = simd_sum(prevProb * log(prevProb / currProb));
    if (simdLane == 0u) tgKl[simdId] = float2(klA, klB);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (localIdx == 0u) {
        float2 s2 = float2(0.0f);
        for (uint i = 0u; i < simdGroups; ++i) s2 += tgKl[i];
        float r = 1.0f - exp(-(abs(s2.x) + abs(s2.y)));
        scores[groupId.y * 9u + groupId.x] = uint((r / 9.0f) * 1000000.0f);
    }
    if (groupId.y == 1u) nextHist[histIdx] = currProb;
}

kernel void ffx_of_scd_commit(
    device float* prevHist [[buffer(0)]], device const float* nextHist [[buffer(1)]],
    device const uint* scores [[buffer(2)]], device uint* output [[buffer(3)]],
    constant FfxScdParams& params [[buffer(4)]], uint gid [[thread_position_in_grid]])
{
    if (gid < 9u * 256u) prevHist[gid] = nextHist[gid];
    if (gid != 0u) return;
    uint3 total = 0u;
    for (uint i = 0; i < 9u; ++i) total += uint3(scores[i], scores[i + 9u], scores[i + 18u]);
    float value = float(min(total.x, min(total.y, total.z))) / 1000000.0f;
    uint cut = value >= params.threshold ? 1u : 0u;
    output[0] = as_type<uint>(value);
    output[1] = (params.resetHistory ? 0u : output[1] << 1u) | cut;
    output[2] = 0u;
    output[3] = cut;
}

kernel void ffx_of_fill_depth(texture2d<float, access::write> outDepth [[texture(0)]],
                              uint2 gid [[thread_position_in_grid]])
{
    if (gid.x < outDepth.get_width() && gid.y < outDepth.get_height()) {
        outDepth.write(float4(0.5f, 0.0f, 0.0f, 1.0f), gid);
    }
}

// -----------------------------------------------------------------------------
// Packed 4x uint8 Luma & SAD / ZSAD Helpers
// -----------------------------------------------------------------------------
inline uint loadPackedLuma4(texture2d<uint, access::read> tex, int2 pos) {
    const int w = int(tex.get_width()), h = int(tex.get_height());
    int y = clamp(pos.y, 0, h - 1);
    uint p0 = tex.read(uint2(clamp(pos.x + 0, 0, w - 1), y)).r & 0xFFu;
    uint p1 = tex.read(uint2(clamp(pos.x + 1, 0, w - 1), y)).r & 0xFFu;
    uint p2 = tex.read(uint2(clamp(pos.x + 2, 0, w - 1), y)).r & 0xFFu;
    uint p3 = tex.read(uint2(clamp(pos.x + 3, 0, w - 1), y)).r & 0xFFu;
    return p0 | (p1 << 8u) | (p2 << 16u) | (p3 << 24u);
}

inline uint sad4(uint a, uint b) {
    uchar4 d = absdiff(as_type<uchar4>(a), as_type<uchar4>(b));
    return uint(d.x) + uint(d.y) + uint(d.z) + uint(d.w);
}

inline uint packedSad4(uint a, uint b) {
    uint d = as_type<uint>(absdiff(as_type<uchar4>(a), as_type<uchar4>(b)));
    return (d & 0x00ff00ffu) + ((d >> 8u) & 0x00ff00ffu);
}

inline uint4 qsad4(uint a0, uint a1, uint ref4) {
    return uint4(
        packedSad4(a0, ref4),
        packedSad4((a0 >> 8u)  | (a1 << 24u), ref4),
        packedSad4((a0 >> 16u) | (a1 << 16u), ref4),
        packedSad4((a0 >> 24u) | (a1 << 8u),  ref4));
}

inline uint zsad4(uint a, uint b, int meanDiff) {
    uint4 ad = uint4(abs(int4(as_type<uchar4>(a)) - int4(as_type<uchar4>(b)) - int4(meanDiff)));
    return ad.x + ad.y + ad.z + ad.w;
}

inline uint sum4Bytes(uint packed) {
    uchar4 v = as_type<uchar4>(packed);
    return uint(v.x) + uint(v.y) + uint(v.z) + uint(v.w);
}

inline uint encodeSearchCoord(int2 coord) {
    uint2 a = uint2(abs(coord - 8));
    return (a.y << 12u) | (a.x << 8u) | (uint(coord.y) << 4u) | uint(coord.x);
}

inline int2 decodeSearchCoord(uint bits) {
    return int2(int(bits & 0xFu) - 8, int((bits >> 4u) & 0xFu) - 8);
}

// -----------------------------------------------------------------------------
// 5a. Optical Flow v5 SAD (1 SIMD group / 8x8 block, 16x16 search)
// -----------------------------------------------------------------------------
kernel void ffx_of_compute_v5(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]],
    texture2d<uint, access::read>  secondLuma [[texture(1)]],
    texture2d<int,  access::read>  inOF       [[texture(2)]],
    texture2d<int,  access::write> outOF      [[texture(3)]],
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    device const uint*             scdOutput  [[buffer(1)]],
    uint2 groupId [[threadgroup_position_in_grid]], uint localIdx [[thread_index_in_threadgroup]])
{
    if (params.sceneChanged || (params.useGpuScd && scdOutput[3])) {
        if (localIdx == 0u) outOF.write(int4(0), groupId);
        return;
    }
    const int2 base = int2(groupId) * 8;
    const int2 source = base + int2((localIdx & 1u) * 4u, localIdx >> 1u);
    const uint reference = localIdx < 16u ? loadPackedLuma4(firstLuma, source) : 0u;
    const int2 prediction = params.level + 1u == params.numLevels ? int2(0) : inOF.read(groupId).xy;
    const int2 first = params.level == 0u ? int2(0) : prediction;
    const uint zeroSad = simd_sum(localIdx < 16u ? sad4(reference, loadPackedLuma4(secondLuma, source + first)) : 0u);
    if (zeroSad == 0u) {
        if (localIdx == 0u) outOF.write(int4(first, 0, 0), groupId);
        return;
    }
    const int2 origin = base + prediction - 8;
    threadgroup uint search[24 * 6];
    for (uint i = localIdx; i < 24u * 6u; i += 32u)
        search[i] = loadPackedLuma4(secondLuma, origin + int2((i % 6u) * 4u, i / 6u));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint dx = localIdx & 15u;
    uint center = 0u;
    for (uint row = 0; row < 8; ++row) {
        uint idx = (8u + row) * 6u + (dx >> 2u) + (localIdx >> 4u);
        uint shift = (dx & 3u) * 8u;
        uint win = search[idx] >> shift;
        if (shift) win |= search[idx + 1] << (32u - shift);
        center += sad4(win, simd_shuffle(reference, ushort(2 * row + (localIdx >> 4u))));
    }
    center += simd_shuffle_xor(center, 16u);
    uint best = simd_min((center << 16u) | encodeSearchCoord(int2(dx, 8)));
    if ((best >> 16u) == 0u) {
        if (localIdx == 0u) outOF.write(int4(prediction + decodeSearchCoord(best), 0, 0), groupId);
        return;
    }
    for (int band = 0; band < 16; band += 8) {
        int x = int(localIdx & 3u), y = int(localIdx >> 2u) + band;
        uint4 costs = 0u;
        for (int row = 0; row < 8; ++row) {
            int idx = (y + row) * 6 + x;
            costs += qsad4(search[idx], search[idx + 1], simd_broadcast(reference, ushort(2 * row)));
            costs += qsad4(search[idx + 1], search[idx + 2], simd_broadcast(reference, ushort(2 * row + 1)));
        }
        costs = (costs & 0xffffu) + (costs >> 16u);
        for (int k = 0; k < 4; ++k) best = min(best, (costs[k] << 16u) | encodeSearchCoord(int2(x * 4 + k, y)));
    }
    best = simd_min(best);
    if (localIdx == 0u) {
        int2 res = params.level == 0u && zeroSad <= (best >> 16u) ? int2(0) : prediction + decodeSearchCoord(best);
        outOF.write(int4(res, 0, 0), groupId);
    }
}

// -----------------------------------------------------------------------------
// 5b. Illumination-Invariant ZSAD Optical Flow (Apache-2.0, sliding row sums)
// -----------------------------------------------------------------------------
kernel void ffx_of_compute_v5_zsad(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]],
    texture2d<uint, access::read>  secondLuma [[texture(1)]],
    texture2d<int,  access::read>  inOF       [[texture(2)]],
    texture2d<int,  access::write> outOF      [[texture(3)]],
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    device const uint*             scdOutput  [[buffer(1)]],
    uint2 groupId [[threadgroup_position_in_grid]], uint localIdx [[thread_index_in_threadgroup]])
{
    if (params.sceneChanged || (params.useGpuScd && scdOutput[3])) {
        if (localIdx == 0u) outOF.write(int4(0), groupId);
        return;
    }
    const int2 base = int2(groupId) * 8;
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
    const int zeroMeanDiff = clamp(refMean - firstMean, -32, 32);
    const uint zeroZsad = simd_sum(localIdx < 16u ? zsad4(reference, firstSample, zeroMeanDiff) : 0u);

    const int2 origin = base + prediction - 8;
    threadgroup uint search[24 * 6];
    threadgroup ushort rowSum8[24 * 16];
    for (uint i = localIdx; i < 24u * 6u; i += 32u)
        search[i] = loadPackedLuma4(secondLuma, origin + int2((i % 6u) * 4u, i / 6u));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Precompute sliding 8-pixel horizontal row sums once for all 24 rows (24 lanes active).
    if (localIdx < 24u) {
        const uint rbase = localIdx * 6u;
        const uint obase = localIdx * 16u;
        uchar px[24];
        for (uint c = 0u; c < 6u; ++c) {
            uchar4 v = as_type<uchar4>(search[rbase + c]);
            px[c * 4u + 0u] = v.x; px[c * 4u + 1u] = v.y;
            px[c * 4u + 2u] = v.z; px[c * 4u + 3u] = v.w;
        }
        ushort acc = 0u;
        for (uint k = 0u; k < 8u; ++k) acc += ushort(px[k]);
        rowSum8[obase] = acc;
        for (uint k = 1u; k < 16u; ++k) {
            acc = ushort(acc + ushort(px[k + 7u]) - ushort(px[k - 1u]));
            rowSum8[obase + k] = acc;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Center-row ZSAD fast check: early-out on pure pan with uniform lighting shift.
    uint best = 0xffffffffu;
    {
        const uint dx = localIdx & 15u;
        uint csum = 0u;
        for (uint row = 0u; row < 8u; ++row) csum += rowSum8[(8u + row) * 16u + dx];
        const int cmd = clamp(refMean - int(csum >> 6u), -32, 32);
        uint cz = 0u;
        for (uint row = 0u; row < 8u; ++row) {
            uint idx = (8u + row) * 6u + (dx >> 2u) + (localIdx >> 4u);
            uint shift = (dx & 3u) * 8u;
            uint win = search[idx] >> shift;
            if (shift) win |= search[idx + 1] << (32u - shift);
            cz += zsad4(simd_shuffle(reference, ushort(2 * row + (localIdx >> 4u))), win, cmd);
        }
        cz += simd_shuffle_xor(cz, 16u);
        uint cc = min(cz + uint(abs(cmd) * 2), 0xffffu);
        best = simd_min((cc << 16u) | encodeSearchCoord(int2(dx, 8)));
        // SIMD-uniform early-out: (best >> 16) == 0 iff some lane had cz == 0 && cmd == 0.
        if ((best >> 16u) == 0u) {
            if (localIdx == 0u) outOF.write(int4(prediction + decodeSearchCoord(best), 0, 0), groupId);
            return;
        }
    }

    for (int band = 0; band < 16; band += 8) {
        const int x = int(localIdx & 3u), y = int(localIdx >> 2u) + band;
        uint4 sums = 0u;
        for (int row = 0; row < 8; ++row) {
            uint rb = uint(y + row) * 16u + uint(x * 4);
            sums += uint4(rowSum8[rb], rowSum8[rb + 1u], rowSum8[rb + 2u], rowSum8[rb + 3u]);
        }
        int4 mdiff = clamp(int4(refMean) - int4(sums >> 6u), int4(-32), int4(32));
        uint4 costs = 0u;
        for (int row = 0; row < 8; ++row) {
            int idx = (y + row) * 6 + x;
            uint a0 = search[idx], a1 = search[idx + 1], a2 = search[idx + 2];
            uint r0 = simd_broadcast(reference, ushort(2 * row));
            uint r1 = simd_broadcast(reference, ushort(2 * row + 1));
            costs.x += zsad4(r0, a0, mdiff.x) + zsad4(r1, a1, mdiff.x);
            costs.y += zsad4(r0, (a0 >> 8u)  | (a1 << 24u), mdiff.y) + zsad4(r1, (a1 >> 8u)  | (a2 << 24u), mdiff.y);
            costs.z += zsad4(r0, (a0 >> 16u) | (a1 << 16u), mdiff.z) + zsad4(r1, (a1 >> 16u) | (a2 << 16u), mdiff.z);
            costs.w += zsad4(r0, (a0 >> 24u) | (a1 << 8u),  mdiff.w) + zsad4(r1, (a1 >> 24u) | (a2 << 8u),  mdiff.w);
        }
        for (int k = 0; k < 4; ++k) {
            uint c = min(costs[k] + uint(abs(mdiff[k]) * 2), 0xffffu);
            best = min(best, (c << 16u) | encodeSearchCoord(int2(x * 4 + k, y)));
        }
    }
    best = simd_min(best);
    if (localIdx == 0u) {
        uint zc = min(zeroZsad + uint(abs(zeroMeanDiff) * 2), 0xffffu);
        int2 res = params.level == 0u && zc <= (best >> 16u) ? int2(0) : prediction + decodeSearchCoord(best);
        outOF.write(int4(res, 0, 0), groupId);
    }
}

// -----------------------------------------------------------------------------
// 6. Filter (3x3 L2 vector median) & 7. Scale Advanced v5
// -----------------------------------------------------------------------------
kernel void ffx_of_filter_v5(
    texture2d<int, access::read> inOF [[texture(0)]], texture2d<int, access::write> outOF [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    const int w = int(outOF.get_width()), h = int(outOF.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    const int inW = int(inOF.get_width()), inH = int(inOF.get_height());
    int2 tmpMV[9];
    int2 total = 0;
    int idx = 0;
    for (int xx = -1; xx <= 1; xx++) {
        for (int yy = -1; yy <= 1; yy++) {
            int2 p = clamp(int2(gid) + int2(xx, yy), int2(0), int2(inW - 1, inH - 1));
            tmpMV[idx] = inOF.read(uint2(p)).xy;
            total += tmpMV[idx++];
        }
    }
    uint best = 0xffffffffu, minIdx = 0;
    for (uint i = 0; i < 9; ++i) {
        int2 d = 9 * tmpMV[i] - total;
        uint score = uint(d.x * d.x + d.y * d.y);
        if (score < best) { best = score; minIdx = i; }
    }
    outOF.write(int4(tmpMV[minIdx], 0, 0), gid);
}

kernel void ffx_of_scale_v5(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]],
    texture2d<uint, access::read>  secondLuma [[texture(1)]],
    texture2d<int,  access::read>  inOF       [[texture(2)]],
    texture2d<int,  access::write> outOF      [[texture(3)]],
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    device const uint*             scdOutput  [[buffer(1)]],
    uint3 gid [[thread_position_in_grid]], uint3 lid [[thread_position_in_threadgroup]])
{
    threadgroup int2 nearestVectors[4][4][4];
    threadgroup uint localRegion[4][4][4], sads[4][4][4];
    const uint outW = outOF.get_width(), outH = outOF.get_height();
    if (params.sceneChanged != 0u || (params.useGpuScd != 0u && scdOutput[3] != 0u)) {
        if (lid.z == 0u && gid.x < outW && gid.y < outH) outOF.write(int4(0), gid.xy);
        return;
    }
    const int inW = int(inOF.get_width()), inH = int(inOF.get_height());
    int2 srcOFPos = clamp(int2(int(gid.x / 2u) + int(lid.z % 2u) - 1 + int(gid.x % 2u),
                               int(gid.y / 2u) + int(lid.z / 2u) - 1 + int(gid.y % 2u)),
                          int2(0), int2(inW - 1, inH - 1));
    int2 nearestVector = inOF.read(uint2(srcOFPos)).xy;
    nearestVectors[lid.z][lid.y][lid.x] = nearestVector * 2;
    localRegion[lid.z][lid.y][lid.x] = loadPackedLuma4(firstLuma, int2(int(gid.x) * 4, int(gid.y) * 4 + int(lid.z)));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint sad = 0u;
    for (int n = 0; n < 4; n++) {
        sad += sad4(localRegion[n][lid.y][lid.x],
                    loadPackedLuma4(secondLuma, int2(int(gid.x) * 4, int(gid.y) * 4 + n) + nearestVector));
    }
    sads[lid.z][lid.y][lid.x] = sad;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (lid.z == 0u && gid.x < outW && gid.y < outH) {
        uint bestSad = 0xFFFFFFFFu;
        int bestId = 0;
        for (int n = 0; n < 4; n++) {
            if (sads[n][lid.y][lid.x] < bestSad) { bestSad = sads[n][lid.y][lid.x]; bestId = n; }
        }
        outOF.write(int4(nearestVectors[bestId][lid.y][lid.x], 0, 0), gid.xy);
    }
}

// -----------------------------------------------------------------------------
// 8. Export & Upsample Motion Vectors
// -----------------------------------------------------------------------------
kernel void ffx_of_export_rg16f(
    texture2d<int, access::read> inOF [[texture(0)]], texture2d<half, access::write> outMV [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outMV.get_width() || gid.y >= outMV.get_height()) return;
    int2 mv = inOF.read(gid).xy;
    outMV.write(half4(half(mv.x), half(mv.y), 0.0h, 1.0h), gid);
}

kernel void ffx_of_upsample_mv_bilinear(
    texture2d<half, access::sample> inMV [[texture(0)]], texture2d<half, access::write> outMV [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outMV.get_width() || gid.y >= outMV.get_height()) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 denom = float2(float(inMV.get_width() * 8u), float(inMV.get_height() * 8u));
    half2 v = inMV.sample(s, (float2(gid) + 0.5f) / denom).xy;
    outMV.write(half4(v.x, v.y, 0.0h, 1.0h), gid);
}

// -----------------------------------------------------------------------------
// 9. Clean-Room Separable HUD Stability Blend (Apache-2.0, FG-Metal Original)
// -----------------------------------------------------------------------------
constant int kHudTileW = 16, kHudTileH = 16, kHudHalo = 3;
constant int kHudPadW = 22, kHudPadH = 22, kHudWinW = 20, kHudWinH = 20;

inline half max3h(half3 v) { return max(v.r, max(v.g, v.b)); }

kernel void fg_hud_stability_blend(
    texture2d<half, access::read>  prevColor   [[texture(0)]],
    texture2d<half, access::read>  currColor   [[texture(1)]],
    texture2d<half, access::read>  interpColor [[texture(2)]],
    texture2d<half, access::write> outColor    [[texture(3)]],
    constant HudStabilityParams&   params      [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]], uint2 lid [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]])
{
    threadgroup half4 tileA[kHudPadW * kHudPadH], tileB[kHudPadW * kHudPadH], horiz[kHudTileW * kHudWinH];
    threadgroup half2 dcTile[kHudWinW * kHudWinH];

    const int w = int(outColor.get_width()), h = int(outColor.get_height());
    const int2 origin = int2(tgid) * int2(kHudTileW, kHudTileH) - int2(kHudHalo, kHudHalo);
    const uint linear = lid.y * uint(kHudTileW) + lid.x;

    for (uint i = linear; i < uint(kHudPadW * kHudPadH); i += 256u) {
        int2 p = clamp(origin + int2(int(i) % kHudPadW, int(i) / kHudPadW), int2(0), int2(w - 1, h - 1));
        tileA[i] = prevColor.read(uint2(p));
        tileB[i] = currColor.read(uint2(p));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int offsets[4] = {1, -1, kHudPadW, -kHudPadW};
    for (uint i = linear; i < uint(kHudWinW * kHudWinH); i += 256u) {
        int pIdx = (int(i) / kHudWinW + 1) * kHudPadW + (int(i) % kHudWinW + 1);
        half3 pa = tileA[pIdx].rgb, pb = tileB[pIdx].rgb;
        half c = 0.0h;
        for (int k = 0; k < 4; k++) {
            c = max(c, min(max3h(abs(tileA[pIdx + offsets[k]].rgb - pa)),
                           max3h(abs(tileB[pIdx + offsets[k]].rgb - pb))));
        }
        dcTile[i] = half2(max3h(abs(pb - pa)), c);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint i = linear; i < uint(kHudTileW * kHudWinH); i += 256u) {
        int base = (int(i) / kHudTileW) * kHudWinW + (int(i) % kHudTileW) + 2;
        half sumD = 0.0h, maxD = 0.0h, maxC = 0.0h;
        for (int dx = -2; dx <= 2; dx++) {
            half2 dc = dcTile[base + dx];
            sumD += dc.x; maxD = max(maxD, dc.x); maxC = max(maxC, dc.y);
        }
        horiz[i] = half4(sumD, maxD, maxC, 0.0h);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    const int selfIdx = (int(lid.y) + kHudHalo) * kHudPadW + int(lid.x) + kHudHalo;
    const half4 a = tileA[selfIdx], b = tileB[selfIdx], interpSample = interpColor.read(gid);
    const half thinDeltaMax = half(params.thinDeltaMax), thinEdgeMin = half(params.thinEdgeMin);
    const half selfDelta = max3h(abs(b.rgb - a.rgb));
    if (a.a != b.a || selfDelta > max(thinDeltaMax, half(params.absDeltaMax))) {
        outColor.write(interpSample, gid);
        return;
    }

    bool isThinHUD = false;
    uint matching = 0u;
    if (selfDelta <= thinDeltaMax) {
        bool hasStaticNb = false;
        half weakestEdge = 1.0h, sharedEdge = 0.0h;
        for (int k = 0; k < 4; k++) {
            half3 na = tileA[selfIdx + offsets[k]].rgb, nb = tileB[selfIdx + offsets[k]].rgb;
            hasStaticNb = hasStaticNb || (max3h(abs(nb - na)) <= thinDeltaMax);
            half ea = max3h(abs(na - a.rgb)), eb = max3h(abs(nb - b.rgb));
            matching += uint(max(ea, eb) == 0.0h);
            weakestEdge = min(weakestEdge, min(ea, eb));
            sharedEdge = max(sharedEdge, min(ea, eb));
        }
        isThinHUD = (hasStaticNb && sharedEdge >= thinEdgeMin) || (selfDelta == 0.0h && weakestEdge >= thinEdgeMin);
    }

    half sumD = 0.0h, maxD = 0.0h, maxC = 0.0h;
    for (int dy = -2; dy <= 2; dy++) {
        half4 hv = horiz[(int(lid.y) + 2 + dy) * kHudTileW + int(lid.x)];
        sumD += hv.x; maxD = max(maxD, hv.y); maxC = max(maxC, hv.z);
    }
    half wRegion = 0.0h;
    if (maxD <= half(params.absDeltaMax)) {
        half ratio = mix(sumD * (1.0h / 25.0h), maxD, 0.5h) / max(maxC, half(params.contrastFloor));
        wRegion = 1.0h - smoothstep(half(params.ratioLow), half(params.ratioHigh), ratio);
    }
    if (isThinHUD || (selfDelta == 0.0h && matching >= 2u && maxC >= half(params.contrastFloor))) {
        outColor.write(b, gid);
    } else if (wRegion > 0.0h) {
        outColor.write(half4(mix(interpSample.rgb, 0.5h * (a.rgb + b.rgb), wRegion), interpSample.a), gid);
    } else {
        outColor.write(interpSample, gid);
    }
}
