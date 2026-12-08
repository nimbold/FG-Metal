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
    uint  reserved0;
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
    device float*          prevHist   [[buffer(1)]],
    device atomic_uint*    scdTemp    [[buffer(2)]],
    device atomic_uint*    scdOutput  [[buffer(3)]],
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
    float prevProb = max(prevHist[histIdx], 1e-7f);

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
            atomic_fetch_add_explicit(&scdTemp[groupId.y], resUInt, memory_order_relaxed);

            atomic_thread_fence(mem_flags::mem_device, memory_order_seq_cst, thread_scope_device);
            uint oldFinished = atomic_fetch_add_explicit(&scdOutput[2], 1u, memory_order_relaxed);
            if (oldFinished == 26u) {
                atomic_thread_fence(mem_flags::mem_device, memory_order_seq_cst, thread_scope_device);
                uint r0 = atomic_load_explicit(&scdTemp[0], memory_order_relaxed);
                uint r1 = atomic_load_explicit(&scdTemp[1], memory_order_relaxed);
                uint r2 = atomic_load_explicit(&scdTemp[2], memory_order_relaxed);
                float sceneChangeValue = float(min(r0, min(r1, r2))) / 1000000.0f;

                uint history = atomic_load_explicit(&scdOutput[1], memory_order_relaxed) << 1u;
                uint isCut = (sceneChangeValue >= params.threshold) ? 1u : 0u;
                if (isCut != 0u) history |= 1u;

                atomic_store_explicit(&scdOutput[0], as_type<uint>(sceneChangeValue), memory_order_relaxed);
                atomic_store_explicit(&scdOutput[1], history, memory_order_relaxed);
                atomic_store_explicit(&scdOutput[2], 0u, memory_order_relaxed);
                atomic_store_explicit(&scdOutput[3], isCut, memory_order_relaxed);

                atomic_store_explicit(&scdTemp[0], 0u, memory_order_relaxed);
                atomic_store_explicit(&scdTemp[1], 0u, memory_order_relaxed);
                atomic_store_explicit(&scdTemp[2], 0u, memory_order_relaxed);
            }
        }
    }

    if (groupId.y == 1u) {
        prevHist[histIdx] = currProb;
    }
}

kernel void ffx_of_scd_reset_prev_hist(
    device float* prevHist [[buffer(0)]],
    uint gid [[thread_position_in_grid]])
{
    if (gid < 9u * 256u) {
        prevHist[gid] = 1.0f / 256.0f;
    }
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

inline uint4 qsad4(uint a0, uint a1, uint ref4) {
    uint w0 = a0;
    uint w1 = (a0 >> 8u)  | (a1 << 24u);
    uint w2 = (a0 >> 16u) | (a1 << 16u);
    uint w3 = (a0 >> 24u) | (a1 << 8u);
    return uint4(sad4(w0, ref4), sad4(w1, ref4), sad4(w2, ref4), sad4(w3, ref4));
}

// -----------------------------------------------------------------------------
// 5. Compute Optical Flow v5 (8x8 blocks, 2x2 blocks per 64-thread threadgroup)
// -----------------------------------------------------------------------------
constant int kCompareSize = 8;
constant int kThreadCount = 64;
constant int kSearchRadiusX = 8;
constant int kSearchRadiusY = 8;
constant int kBlockCount = 2;
constant int kSearchBufferSizeX = (kCompareSize + kSearchRadiusX * 2) / 4; // 6
constant int kSearchBufferSizeY = (kCompareSize + kSearchRadiusY * 2);     // 24
constant int kBankBreaker = 1;

inline uint encodeSearchCoord(int2 coord) {
    uint2 absCoord = uint2(abs(coord - 8));
    return (absCoord.y << 12u) | (absCoord.x << 8u) | (uint(coord.y) << 4u) | uint(coord.x);
}

inline int2 decodeSearchCoord(uint bits) {
    int dx = int(bits & 0xFu) - kSearchRadiusX;
    int dy = int((bits >> 4u) & 0xFu) - kSearchRadiusY;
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
    threadgroup uint pixels[kCompareSize][kCompareSize / 4];
    threadgroup uint searchBuffer[kSearchBufferSizeY * kSearchBufferSizeX];
    threadgroup uint sadMapBuffer[4][kSearchRadiusY * 2][(kSearchRadiusX * 2) / 4 + kBankBreaker];
    threadgroup uint sWaveSad[2];
    threadgroup uint sWaveMin[2];

    const int2 iSearchId = int2(int(localIdx & 0x3u), int((localIdx >> 2u) & 0xFu));
    const int iLaneToBlockId = int(((localIdx >> 1u) & 1u) | (((localIdx >> 5u) & 1u) << 1u));
    const int2 iPxPos = int2(groupId << 4u) + iSearchId * int2(4, 1);

    const int ofW = int(outOF.get_width());
    const int ofH = int(outOF.get_height());

    const bool isCut = (params.sceneChanged != 0u) || (params.useGpuScd != 0u && scdOutput[3] != 0u);
    if (isCut) {
        if ((iSearchId.y & 0x7) == 0 && (iSearchId.x & 0x1) == 0) {
            int2 ofPos = iPxPos >> 3;
            if (ofPos.x < ofW && ofPos.y < ofH) {
                outOF.write(int4(0, 0, 0, 0), uint2(ofPos));
            }
        }
        return;
    }

    const bool bUsePrediction = (params.level != params.numLevels - 1u);
    const uint packedLuma_4blocks = loadPackedLuma4(firstLuma, iPxPos);
    const uint prevPackedLuma_4blocks = loadPackedLuma4(secondLuma, iPxPos);
    const uint sad_4blocks = sad4(packedLuma_4blocks, prevPackedLuma_4blocks);

    const int2 ofGroupOffset = int2(groupId << 1u);
    const int2 pixelGroupOffset = int2(groupId << 4u);
    const int inOfW = int(inOF.get_width());
    const int inOfH = int(inOF.get_height());

    for (int by = 0; by < kBlockCount; by++) {
        for (int bx = 0; bx < kBlockCount; bx++) {
            int2 blockId = int2(bx, by);
            int2 ofPos = ofGroupOffset + blockId;

            int2 currentVector = int2(0, 0);
            if (bUsePrediction) {
                int2 cOfPos = clamp(ofPos, int2(0), int2(inOfW - 1, inOfH - 1));
                currentVector = inOF.read(uint2(cOfPos)).xy;
            }

            if (iLaneToBlockId == by * 2 + bx) {
                pixels[iSearchId.y & 0x7][iSearchId.x & 0x1] = packedLuma_4blocks;
            }

            int2 shiftedBase = pixelGroupOffset + blockId * 8 + currentVector - int2(kSearchRadiusX, kSearchRadiusY);
            for (int id = int(localIdx); id < kSearchBufferSizeX * kSearchBufferSizeY; id += kThreadCount) {
                int sx = id % kSearchBufferSizeX;
                int sy = id / kSearchBufferSizeX;
                searchBuffer[id] = loadPackedLuma4(secondLuma, shiftedBase + int2(sx * 4, sy));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint4 qsad = uint4(0u);
            for (int dy = 0; dy < kCompareSize; dy++) {
                int rowOffset = (iSearchId.y + dy) * kSearchBufferSizeX + iSearchId.x;
                uint a0 = searchBuffer[rowOffset + 0];
                uint a1 = searchBuffer[rowOffset + 1];
                uint a2 = searchBuffer[rowOffset + 2];
                qsad += qsad4(a0, a1, pixels[dy][0]);
                qsad += qsad4(a1, a2, pixels[dy][1]);
            }

            sadMapBuffer[0][iSearchId.y][iSearchId.x] = (qsad.x << 16u) | encodeSearchCoord(int2(iSearchId.x * 4 + 0, iSearchId.y));
            sadMapBuffer[1][iSearchId.y][iSearchId.x] = (qsad.y << 16u) | encodeSearchCoord(int2(iSearchId.x * 4 + 1, iSearchId.y));
            sadMapBuffer[2][iSearchId.y][iSearchId.x] = (qsad.z << 16u) | encodeSearchCoord(int2(iSearchId.x * 4 + 2, iSearchId.y));
            sadMapBuffer[3][iSearchId.y][iSearchId.x] = (qsad.w << 16u) | encodeSearchCoord(int2(iSearchId.x * 4 + 3, iSearchId.y));
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint min01 = min(sadMapBuffer[0][iSearchId.y][iSearchId.x], sadMapBuffer[1][iSearchId.y][iSearchId.x]);
            uint min23 = min(sadMapBuffer[2][iSearchId.y][iSearchId.x], sadMapBuffer[3][iSearchId.y][iSearchId.x]);
            uint min0123 = simd_min(min(min01, min23));
            uint waveId = localIdx >> 5u;
            if (simd_is_first()) {
                sWaveMin[waveId] = min0123;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            min0123 = min(min0123, sWaveMin[waveId ^ 1u]);

            int2 minSadCoord = decodeSearchCoord(min0123);
            int2 newVector = currentVector + minSadCoord;

            uint blockSadSum = (iLaneToBlockId == (bx + by * 2)) ? sad_4blocks : 0u;
            blockSadSum = simd_sum(blockSadSum);
            if (simd_is_first()) {
                sWaveSad[waveId] = blockSadSum;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            blockSadSum += sWaveSad[waveId ^ 1u];

            if (params.level == 0u && blockSadSum <= (min0123 >> 16u)) {
                newVector = int2(0, 0);
            }

            if (ofPos.x < ofW && ofPos.y < ofH && localIdx == 0u) {
                outOF.write(int4(newVector.x, newVector.y, 0, 0), uint2(ofPos));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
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

    uint ret = 0xFFFFFFFFu;
    for (int i = 0; i < 9; i++) {
        uint tmp = 0u;
        for (int j = 0; j < 9; j++) {
            int2 delta = tmpMV[i] - tmpMV[j];
            tmp += uint(delta.x * delta.x + delta.y * delta.y);
        }
        ret = min((tmp << 4u) | uint(i), ret);
    }

    uint minIdx = ret & 0xFu;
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
    threadgroup uint  tileA[kHudPadW * kHudPadH];
    threadgroup uint  tileB[kHudPadW * kHudPadH];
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
        half4 ca = clamp(prevColor.read(uint2(p)), half4(0.0h), half4(1.0h));
        half4 cb = clamp(currColor.read(uint2(p)), half4(0.0h), half4(1.0h));
        tileA[i] = pack_half_to_unorm4x8(ca);
        tileB[i] = pack_half_to_unorm4x8(cb);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int offsets[4] = { 1, -1, kHudPadW, -kHudPadW };
    for (uint i = linear; i < uint(kHudWinW * kHudWinH); i += threads) {
        int wx = int(i) % kHudWinW;
        int wy = int(i) / kHudWinW;
        int pIdx = (wy + 1) * kHudPadW + (wx + 1);
        half3 pa = unpack_unorm4x8_to_half(tileA[pIdx]).rgb;
        half3 pb = unpack_unorm4x8_to_half(tileB[pIdx]).rgb;
        half d = max3h(abs(pb - pa));
        half c = 0.0h;
        for (int k = 0; k < 4; k++) {
            half3 na = unpack_unorm4x8_to_half(tileA[pIdx + offsets[k]]).rgb;
            half3 nb = unpack_unorm4x8_to_half(tileB[pIdx + offsets[k]]).rgb;
            c = max(c, max(max3h(abs(na - pa)), max3h(abs(nb - pb))));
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

    const half3 selfA = unpack_unorm4x8_to_half(tileA[selfIdx]).rgb;
    const half3 selfB = unpack_unorm4x8_to_half(tileB[selfIdx]).rgb;
    const half4 interpSample = interpColor.read(gid);
    const half3 interpRGB = interpSample.rgb;

    const half thinDeltaMax = half(params.thinDeltaMax);
    const half thinEdgeMin  = half(params.thinEdgeMin);

    bool isThinHUD = false;
    const half selfDelta = max3h(abs(selfB - selfA));
    if (selfDelta <= thinDeltaMax) {
        bool hasStaticNeighbor = false;
        half sharedEdge = 0.0h;
        for (int k = 0; k < 4; k++) {
            const half3 na = unpack_unorm4x8_to_half(tileA[selfIdx + offsets[k]]).rgb;
            const half3 nb = unpack_unorm4x8_to_half(tileB[selfIdx + offsets[k]]).rgb;
            const half nd = max3h(abs(nb - na));
            hasStaticNeighbor = hasStaticNeighbor || (nd <= thinDeltaMax);
            const half ea = max3h(abs(na - selfA));
            const half eb = max3h(abs(nb - selfB));
            sharedEdge = max(sharedEdge, min(ea, eb));
        }
        isThinHUD = hasStaticNeighbor && (sharedEdge >= thinEdgeMin);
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

    half wFinal = isThinHUD ? 1.0h : wRegion;
    half3 stableRGB = isThinHUD ? selfB : 0.5h * (selfA + selfB);
    half3 outRGB = mix(interpRGB, stableRGB, wFinal);
    outColor.write(half4(outRGB, interpSample.a), gid);
}
