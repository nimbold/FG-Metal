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
//     ffx_opticalflow_generate_scd_histogram.h
//     ffx_opticalflow_compute_scd_divergence.h

#include <metal_stdlib>
using namespace metal;

struct FfxScdParams {
    float threshold; // default ~0.45f (AMD FFX_OPTICALFLOW_SCENE_CHANGE_THRESHOLD)
    uint  reserved0;
    uint  reserved1;
    uint  reserved2;
};

constant uint kScdLBase = 4u;

// -----------------------------------------------------------------------------
// 1. Generate 3x3 Spatial Luma Histograms
//    Threadgroup: (16, 16, 1) = 256 threads
//    Grid: (ceil(divX/4 / 16), 1, 9)
// -----------------------------------------------------------------------------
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
// 2. Compute Gaussian-Smoothed Symmetric KL Divergence Across 3 Brightness Shifts
//    Threadgroup: (256, 1, 1)
//    Grid: (9, 3, 1) -> groupId.x = tile (0..8), groupId.y = shift (0..2)
//    scdTemp:   [3] atomic_uint
//    scdOutput: [4] atomic_uint ([0]=divBits, [1]=historyBits, [2]=completedWG, [3]=sceneChanged)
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

            // Ensure scdTemp add is visible before the last workgroup reads scdTemp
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
        atomic_store_explicit(&globalHist[histIdx], 0u, memory_order_relaxed);
    }
}
