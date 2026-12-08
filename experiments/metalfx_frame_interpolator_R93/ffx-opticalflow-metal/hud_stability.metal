// SPDX-License-Identifier: Apache-2.0
// Clean-room stateless static HUD & thin-stroke protection pass for FG-Metal.

#include <metal_stdlib>
using namespace metal;

struct HudStabilityParams {
    float thinDeltaMax;   // e.g. 1.5f / 255.0f
    float thinEdgeMin;    // e.g. 0.08f
    float contrastFloor;  // e.g. 0.02f
    float ratioLow;       // e.g. 0.08f
    float ratioHigh;      // e.g. 0.25f
    float absDeltaMax;    // e.g. 0.03f
    uint  reserved0;
    uint  reserved1;
};

constant int kTileW = 16;
constant int kTileH = 16;
constant int kHalo  = 3;
constant int kPadW  = kTileW + 2 * kHalo; // 22
constant int kPadH  = kTileH + 2 * kHalo; // 22
constant int kWinW  = kTileW + 4;         // 20
constant int kWinH  = kTileH + 4;         // 20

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
    threadgroup uint  tileA[kPadW * kPadH];
    threadgroup uint  tileB[kPadW * kPadH];
    threadgroup half2 dcTile[kWinW * kWinH];
    threadgroup half4 horiz[kTileW * kWinH];

    const int w = int(outColor.get_width());
    const int h = int(outColor.get_height());
    const int2 origin = int2(tgid) * int2(kTileW, kTileH) - int2(kHalo, kHalo);
    const uint threads = uint(kTileW * kTileH);
    const uint linear = lid.y * uint(kTileW) + lid.x;

    // 1. Load 22x22 tile into threadgroup memory
    for (uint i = linear; i < uint(kPadW * kPadH); i += threads) {
        int tx = int(i) % kPadW;
        int ty = int(i) / kPadW;
        int2 p = clamp(origin + int2(tx, ty), int2(0), int2(w - 1, h - 1));
        half4 ca = clamp(prevColor.read(uint2(p)), half4(0.0h), half4(1.0h));
        half4 cb = clamp(currColor.read(uint2(p)), half4(0.0h), half4(1.0h));
        tileA[i] = pack_half_to_unorm4x8(ca);
        tileB[i] = pack_half_to_unorm4x8(cb);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 2. Compute per-pixel (delta, contrast) over the 20x20 interior window
    const int offsets[4] = { 1, -1, kPadW, -kPadW };
    for (uint i = linear; i < uint(kWinW * kWinH); i += threads) {
        int wx = int(i) % kWinW;
        int wy = int(i) / kWinW;
        int pIdx = (wy + 1) * kPadW + (wx + 1);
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

    // 3. Horizontal 1x5 pass over 16x20 elements
    for (uint i = linear; i < uint(kTileW * kWinH); i += threads) {
        int hx = int(i) % kTileW;
        int hy = int(i) / kTileW;
        int base = hy * kWinW + (hx + 2);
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

    // 4. Thin persistent stroke guard
    const int cx = int(lid.x) + kHalo;
    const int cy = int(lid.y) + kHalo;
    const int selfIdx = cy * kPadW + cx;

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

    // 5. Vertical 5x1 pass
    half sumD = 0.0h;
    half maxD = 0.0h;
    half maxC = 0.0h;
    for (int dy = -2; dy <= 2; dy++) {
        half4 hval = horiz[(int(lid.y) + 2 + dy) * kTileW + int(lid.x)];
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
