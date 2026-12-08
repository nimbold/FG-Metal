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
// Metal Shading Language port of:
//   Kits/FidelityFX/framegeneration/fsr3/include/gpu/opticalflow/
//     ffx_opticalflow_prepare_luma.h
//     ffx_opticalflow_compute_luminance_pyramid.h
//     ffx_opticalflow_compute_optical_flow_v5.h
//     ffx_opticalflow_filter_optical_flow_v5.h
//     ffx_opticalflow_scale_optical_flow_advanced_v5.h

#include <metal_stdlib>
using namespace metal;

struct FfxOpticalFlowParams {
    uint level;
    uint numLevels;
    uint sceneChanged;
    uint reserved;
};

// -----------------------------------------------------------------------------
// 1. Prepare Luma (BGRA8Unorm -> R8Uint [0..255], 2x2 pixels per thread)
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

    for (uint dy = 0; dy < 2; dy++) {
        for (uint dx = 0; dx < 2; dx++) {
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
// 3. Compute Optical Flow v5 (8x8 blocks, 2x2 blocks per 64-thread threadgroup)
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

    if (params.sceneChanged != 0u) {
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

            // Load 24x24 search buffer (6 x 24 uint32 words)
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

            // Local search fallback at level 0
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
            // Ensure all threads finish reading sWaveSad/sWaveMin/sadMapBuffer before next block
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }
}

// -----------------------------------------------------------------------------
// 4. Filter Optical Flow v5 (3x3 vector median by L2 distance)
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
// 5. Scale Optical Flow Advanced v5 (coarse level L -> fine level L-1)
//    Threadgroup: (4, 4, 4) = 64 threads
// -----------------------------------------------------------------------------
kernel void ffx_of_scale_v5(
    texture2d<uint, access::read>  firstLuma  [[texture(0)]], // level L luma
    texture2d<uint, access::read>  secondLuma [[texture(1)]], // level L luma
    texture2d<int,  access::read>  inOF       [[texture(2)]], // level L OF
    texture2d<int,  access::write> outOF      [[texture(3)]], // level L-1 OF
    constant FfxOpticalFlowParams& params     [[buffer(0)]],
    uint3 gid [[thread_position_in_grid]],
    uint3 lid [[thread_position_in_threadgroup]])
{
    threadgroup int2 nearestVectors[4][4][4];
    threadgroup uint localRegion[4][4][4];
    threadgroup uint sads[4][4][4];

    const uint outW = outOF.get_width();
    const uint outH = outOF.get_height();

    if (params.sceneChanged != 0u) {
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
// 6. Export L0 RG16Sint -> RG16Float for MTLFXFrameInterpolator
// -----------------------------------------------------------------------------
kernel void ffx_of_export_rg16f(
    texture2d<int,   access::read>  inOF  [[texture(0)]],
    texture2d<half,  access::write> outMV [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outMV.get_width() || gid.y >= outMV.get_height()) return;
    int2 mv = inOF.read(gid).xy;
    outMV.write(half4(half(mv.x), half(mv.y), 0.0h, 1.0h), gid);
}
