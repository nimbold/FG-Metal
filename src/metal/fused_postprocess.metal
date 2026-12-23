// SPDX-License-Identifier: Apache-2.0
// Single-pass tile-cached post-processing kernel for FFX_METALFX.
// Consolidates:
//   1. Separable 1x5 + 5x1 thin-stroke & static-region HUD stability
//   2. Temporally stabilized automatic HUD protection with fast motion release
//   3. FFX GPU scene-cut fallback (eliminating duplicate scene-cut passes)
//   4. Coarse-motion-guided midpoint recovery when MetalFX holds an endpoint
//
// Reads prev/curr into a single 22x22 threadgroup half4 tile per 16x16 block
// and writes final output + updated HUD mask in one memory pass.

#include <metal_stdlib>
using namespace metal;

struct FusedPostprocessParams {
    uint  enableHudStability;
    uint  enableAutoHud;
    uint  recoverMotion;
    uint  hasMaskHistory;
    uint  hasSourceMask;
    uint  useCurrentUi;
    uint  resetHistory;
    uint  hasFfxCut;
    uint  hasCoarseMv;
    uint  coarseMvIsFullres;
    float engageAlpha;
    float releaseAlpha;
    float thinDeltaMax;
    float thinEdgeMin;
    float contrastFloor;
    float ratioLow;
    float ratioHigh;
    float absDeltaMax;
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

inline half rgbDistH(half3 a, half3 b) {
    half3 d = abs(a - b);
    return (d.r + d.g + d.b) * half(1.0 / 3.0);
}

inline half lumaH(half3 v) {
    return dot(v, half3(0.2126h, 0.7152h, 0.0722h));
}

kernel void fg_fused_postprocess(
    texture2d<half, access::read>   prevColor     [[texture(0)]],
    texture2d<half, access::read>   currColor     [[texture(1)]],
    texture2d<half, access::read>   mfxInterp     [[texture(2)]],
    texture2d<half, access::read>   prevHudMask   [[texture(3)]],
    texture2d<half, access::sample> motionTex     [[texture(4)]],
    texture2d<half, access::read>   sourceHudMask [[texture(5)]],
    texture2d<half, access::write>  outColor      [[texture(6)]],
    texture2d<half, access::write>  nextHudMask   [[texture(7)]],
    constant FusedPostprocessParams& params       [[buffer(0)]],
    device const uint*              ffxScdOutput  [[buffer(1)]],
    uint2 gid  [[thread_position_in_grid]],
    uint2 lid  [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]])
{
    threadgroup half4 tileA[kPadW * kPadH];
    threadgroup half4 tileB[kPadW * kPadH];
    threadgroup half2 dcTile[kWinW * kWinH];
    threadgroup half4 horiz[kTileW * kWinH];

    const int w = int(outColor.get_width());
    const int h = int(outColor.get_height());
    const int2 origin = int2(tgid) * int2(kTileW, kTileH) - int2(kHalo, kHalo);
    const uint threads = uint(kTileW * kTileH);
    const uint linear = lid.y * uint(kTileW) + lid.x;

    for (uint i = linear; i < uint(kPadW * kPadH); i += threads) {
        int tx = int(i) % kPadW;
        int ty = int(i) / kPadW;
        int2 p = clamp(origin + int2(tx, ty), int2(0), int2(w - 1, h - 1));
        tileA[i] = prevColor.read(uint2(p));
        tileB[i] = currColor.read(uint2(p));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int offsets[4] = { 1, -1, kPadW, -kPadW };

    if (params.enableHudStability != 0u) {
        for (uint i = linear; i < uint(kWinW * kWinH); i += threads) {
            int wx = int(i) % kWinW;
            int wy = int(i) / kWinW;
            int pIdx = (wy + 1) * kPadW + (wx + 1);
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
    }

    if (int(gid.x) >= w || int(gid.y) >= h) return;

    const int cx = int(lid.x) + kHalo;
    const int cy = int(lid.y) + kHalo;
    const int selfIdx = cy * kPadW + cx;

    const half4 a = tileA[selfIdx];
    const half4 b = tileB[selfIdx];
    const half4 endpoint = (params.useCurrentUi != 0u) ? b : a;
    const bool isCut = (params.hasFfxCut != 0u && ffxScdOutput[3] != 0u);
    const bool reset = (params.resetHistory != 0u) || isCut;

    half4 cur = isCut ? endpoint : mfxInterp.read(gid);

    // 1. Authored source HUD mask fast path (preserves inferred history untouched).
    if (params.hasSourceMask != 0u) {
        const half cov = sourceHudMask.read(gid).r;
        half4 outPx = (cov == 0.0h) ? cur : (cov == 1.0h ? endpoint : mix(cur, endpoint, cov));
        outColor.write(outPx, gid);
        return;
    }

    // 2. Motion-guided midpoint recovery when MetalFX holds an endpoint on moving pixels.
    if (!reset && params.recoverMotion != 0u && params.hasCoarseMv != 0u) {
        const half abDist = rgbDistH(a.rgb, b.rgb);
        const half endDist = min(rgbDistH(cur.rgb, a.rgb), rgbDistH(cur.rgb, b.rgb));
        if (abDist > 0.06h && endDist < 0.025h) {
            constexpr sampler mvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
            const float2 uv = (float2(gid) + 0.5f) / float2(w, h);
            const float2 v = float2(motionTex.sample(mvSampler, uv).xy);
            const float mag = length(v);
            if (mag >= 2.0f && mag <= 96.0f) {
                const int2 delta = int2(round(v));
                const int2 pb = int2(gid) - delta / 2;
                const int2 pa = pb + delta;
                if (all(min(pa, pb) >= 1) && all(max(pa, pb) < int2(w, h) - 1)) {
                    const float2 uvb = (float2(pb) + 0.5f) / float2(w, h);
                    const float2 vb = float2(motionTex.sample(mvSampler, uvb).xy);
                    if (length(vb - v) <= max(1.0f, 0.12f * mag)) {
                        const half3 wa = prevColor.read(uint2(pa)).rgb;
                        const half3 wb = currColor.read(uint2(pb)).rgb;
                        half residual = rgbDistH(wa, wb);
                        for (int i = 0; i < 4; ++i) {
                            int2 q = (i < 2) ? int2(i * 2 - 1, 0) : int2(0, i * 2 - 5);
                            residual += rgbDistH(prevColor.read(uint2(pa + q)).rgb,
                                                 currColor.read(uint2(pb + q)).rgb);
                        }
                        const half weight = 1.0h - smoothstep(0.04h, 0.20h, residual);
                        cur.rgb = mix(cur.rgb, 0.5h * (wa + wb), weight);
                    }
                }
            }
        }
    }

    // 3. Separable thin-stroke & static-region HUD stability (zero extra texture reads).
    if (!isCut && params.enableHudStability != 0u) {
        const half thinDeltaMax = half(params.thinDeltaMax);
        const half thinEdgeMin  = half(params.thinEdgeMin);
        const half selfDelta = max3h(abs(b.rgb - a.rgb));

        if (a.a == b.a && selfDelta <= max(thinDeltaMax, half(params.absDeltaMax))) {
            bool isThinHud = false;
            uint matching = 0u;
            if (selfDelta <= thinDeltaMax) {
                bool hasStaticNeighbor = false;
                half weakestEdge = 1.0h;
                half sharedEdge = 0.0h;
                for (int k = 0; k < 4; k++) {
                    const half3 na = tileA[selfIdx + offsets[k]].rgb;
                    const half3 nb = tileB[selfIdx + offsets[k]].rgb;
                    const half nd = max3h(abs(nb - na));
                    hasStaticNeighbor = hasStaticNeighbor || (nd <= thinDeltaMax);
                    const half ea = max3h(abs(na - a.rgb));
                    const half eb = max3h(abs(nb - b.rgb));
                    matching += uint(max(ea, eb) == 0.0h);
                    weakestEdge = min(weakestEdge, min(ea, eb));
                    sharedEdge = max(sharedEdge, min(ea, eb));
                }
                isThinHud = (hasStaticNeighbor && sharedEdge >= thinEdgeMin) ||
                            (selfDelta == 0.0h && weakestEdge >= thinEdgeMin);
            }

            half sumD = 0.0h;
            half maxD = 0.0h;
            half maxC = 0.0h;
            for (int dy = -2; dy <= 2; dy++) {
                half4 hval = horiz[(int(lid.y) + 2 + dy) * kTileW + int(lid.x)];
                sumD += hval.x;
                maxD = max(maxD, hval.y);
                maxC = max(maxC, hval.z);
            }

            const half meanD = sumD * half(1.0 / 25.0);
            const half D = mix(meanD, maxD, 0.5h);
            half wRegion = 0.0h;
            if (maxD <= half(params.absDeltaMax)) {
                const half C = max(maxC, half(params.contrastFloor));
                const half ratio = D / C;
                wRegion = 1.0h - smoothstep(half(params.ratioLow), half(params.ratioHigh), ratio);
            }

            if (isThinHud || (selfDelta == 0.0h && matching >= 2u && maxC >= half(params.contrastFloor))) {
                cur = b;
            } else if (wRegion > 0.0h) {
                const half3 stableRGB = 0.5h * (a.rgb + b.rgb);
                cur = half4(mix(cur.rgb, stableRGB, wRegion), cur.a);
            }
        }
    }

    // 4. Temporally stabilized automatic HUD protection (reuses threadgroup tileA/tileB).
    if (params.enableAutoHud != 0u) {
        if (a.a != b.a) {
            nextHudMask.write(half4(0.0h), gid);
            outColor.write(cur, gid);
            return;
        }

        const half3 al = tileA[selfIdx - 1].rgb, ar = tileA[selfIdx + 1].rgb;
        const half3 au = tileA[selfIdx - kPadW].rgb, ad = tileA[selfIdx + kPadW].rgb;
        const half3 bl = tileB[selfIdx - 1].rgb, br = tileB[selfIdx + 1].rgb;
        const half3 bu = tileB[selfIdx - kPadW].rgb, bd = tileB[selfIdx + kPadW].rgb;

        const half change = rgbDistH(a.rgb, b.rgb);
        const half4 drift = half4(rgbDistH(al, bl), rgbDistH(ar, br), rgbDistH(au, bu), rgbDistH(ad, bd));
        const half nbMotion = 0.25h * (drift.x + drift.y + drift.z + drift.w);

        if (params.recoverMotion != 0u && change >= 0.105h && nbMotion >= 0.06h) {
            nextHudMask.write(half4(0.0h), gid);
            outColor.write(cur, gid);
            return;
        }

        const half screenStability = 1.0h - smoothstep(0.012h, 0.105h, change);
        const half cLuma = lumaH(0.5h * (a.rgb + b.rgb));
        const half lLuma = lumaH(0.5h * (al + bl)), rLuma = lumaH(0.5h * (ar + br));
        const half uLuma = lumaH(0.5h * (au + bu)), dLuma = lumaH(0.5h * (ad + bd));
        const half edge = max(abs(lLuma - rLuma), abs(uLuma - dLuma));
        const half freq = max(abs(cLuma - 0.5h * (lLuma + rLuma)), abs(cLuma - 0.5h * (uLuma + dLuma)));
        const half textStruct = smoothstep(0.035h, 0.14h, freq) * smoothstep(0.06h, 0.20h, edge);
        const half motionDisagree = smoothstep(0.018h, 0.09h, nbMotion - change);
        const half sharp = smoothstep(0.045h, 0.19h, edge);

        const bool hasHist = (params.hasMaskHistory != 0u) && !reset;
        const half prior = hasHist ? prevHudMask.read(gid).r : 0.0h;

        const half4 edges = min(
            half4(rgbDistH(a.rgb, al), rgbDistH(a.rgb, ar), rgbDistH(a.rgb, au), rgbDistH(a.rgb, ad)),
            half4(rgbDistH(b.rgb, bl), rgbDistH(b.rgb, br), rgbDistH(b.rgb, bu), rgbDistH(b.rgb, bd)));
        const bool stroke = any((edges < 0.04h) & (drift <= 0.012h)) && any(edges >= 0.20h);
        const bool anchor = (change == 0.0h) && (stroke || all(edges >= 0.20h));

        const half raw = anchor ? 1.0h : screenStability * max(sharp * 0.16h,
            max(textStruct * 0.65h, motionDisagree * sharp * 0.25h));

        const half stabilized = reset ? raw
            : (raw >= prior ? mix(prior, raw, half(params.engageAlpha))
                            : mix(prior, raw, half(params.releaseAlpha)));

        half nbPrior = 0.0h;
        if (hasHist) {
            const uint2 pl = uint2(gid.x == 0u ? 0u : gid.x - 1u, gid.y);
            const uint2 pr = uint2(min(gid.x + 1u, uint(w - 1)), gid.y);
            const uint2 pu = uint2(gid.x, gid.y == 0u ? 0u : gid.y - 1u);
            const uint2 pd = uint2(gid.x, min(gid.y + 1u, uint(h - 1)));
            nbPrior = 0.25h * (prevHudMask.read(pl).r + prevHudMask.read(pr).r +
                               prevHudMask.read(pu).r + prevHudMask.read(pd).r);
        }
        const half conf = anchor ? 1.0h : clamp(
            smoothstep(0.12h, 0.72h, stabilized) * 0.84h +
            smoothstep(0.12h, 0.72h, nbPrior) * 0.16h, 0.0h, 1.0h);

        nextHudMask.write(half4(stabilized, 0.0h, 0.0h, 1.0h), gid);
        if (conf > 0.0h) {
            cur = (conf == 1.0h) ? endpoint : mix(cur, endpoint, conf);
        }
    }

    outColor.write(cur, gid);
}
