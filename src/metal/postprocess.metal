#include <metal_stdlib>
using namespace metal;

struct ExplicitUiParameters {
    float interpolation;
    uint current_ui, alpha_mode, scene_is_srgb, ui_is_srgb, debug_visualization;
};

struct AutomaticHudParameters {
    float interpolation, engagement_alpha, release_alpha;
    uint current_ui, has_history, debug_visualization, reset_history, has_cut_summary;
    uint has_source_mask, has_ffx_cut, release_moving;
};

struct TemporalCutTileStats {
    uint histogram_a[16], histogram_b[16];
    float difference_sum, generated_residual_sum;
    uint changed_count, sample_count;
};

struct TemporalCutSummary {
    float histogram_difference, downsampled_difference, generated_residual, changed_fraction;
    uint scene_cut;
};

struct TemporalCutTileParameters { uint groups_x, width, height; float interpolation; };
struct TemporalCutReduceParameters { uint tile_count, force_reset; };
struct TemporalQualityParameters {
    float interpolation, history_time_scale;
    uint policy, debug_visualization, force_reset, force_real_fallback;
    uint advance_history, reuse_cached_output, current_source, scene_is_srgb, has_hud_mask, recover_motion;
};

inline float3 decode_srgb(float3 v) {
    return select(pow((v + 0.055f) / 1.055f, float3(2.4f)), v / 12.92f, v <= 0.04045f);
}
inline float3 encode_srgb(float3 v) {
    v = max(v, float3(0.0f));
    return select(1.055f * pow(v, float3(1.0f / 2.4f)) - 0.055f, v * 12.92f, v <= 0.0031308f);
}
inline float luminance(float3 v) { return dot(v, float3(0.2126f, 0.7152f, 0.0722f)); }
inline float rgb_dist(float3 a, float3 b) { return (abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b)) / 3.0f; }

inline void cross_coords(uint2 p, uint w, uint h, thread uint2& l, thread uint2& r, thread uint2& u, thread uint2& d) {
    l = uint2(p.x == 0 ? 0 : p.x - 1, p.y);
    r = uint2(min(p.x + 1, w - 1), p.y);
    u = uint2(p.x, p.y == 0 ? 0 : p.y - 1);
    d = uint2(p.x, min(p.y + 1, h - 1));
}

kernel void framegen_explicit_ui(
    texture2d<float, access::read> previous [[texture(0)]],
    texture2d<float, access::read> current [[texture(1)]],
    texture2d<float, access::read> previous_ui [[texture(2)]],
    texture2d<float, access::read> current_ui [[texture(3)]],
    texture2d<float, access::read> generated_scene [[texture(4)]],
    texture2d<float, access::write> output [[texture(5)]],
    constant ExplicitUiParameters& params [[buffer(0)]],
    uint2 pos [[thread_position_in_grid]]) {
    if (pos.x >= output.get_width() || pos.y >= output.get_height()) return;
    (void)previous; (void)current;
    const float4 ui_enc = params.current_ui != 0 ? current_ui.read(pos) : previous_ui.read(pos);
    const float alpha = params.alpha_mode == 1 ? 1.0f : clamp(ui_enc.a, 0.0f, 1.0f);
    const float3 enc_scene = generated_scene.read(pos).rgb;
    const float3 scene = params.scene_is_srgb != 0 ? decode_srgb(enc_scene) : enc_scene;
    const float3 ui_dec = params.ui_is_srgb != 0 ? decode_srgb(ui_enc.rgb) : ui_enc.rgb;
    float3 display = params.alpha_mode == 3 ? ui_dec + scene * (1.0f - alpha) : mix(scene, ui_dec, alpha);
    if (params.debug_visualization == 1 || params.debug_visualization == 2) display = float3(alpha);
    else if (params.debug_visualization == 3) display = mix(scene, float3(1.0f, 0.08f, 0.04f), alpha * 0.65f);
    else if (params.debug_visualization == 4) display = float3(1.0f - alpha);
    const bool mask_viz = params.debug_visualization == 1 || params.debug_visualization == 2 || params.debug_visualization == 4;
    if (params.scene_is_srgb != 0 && !mask_viz) display = encode_srgb(display);
    output.write(float4(clamp(display, 0.0f, 1.0f), 1.0f), pos);
}

inline float4 hud_result(float4 gen, float4 source, float raw, float confidence, uint debug) {
    if (debug == 1) return float4(raw, raw, raw, 1.0f);
    if (debug == 2) return float4(confidence, confidence, confidence, 1.0f);
    if (debug == 3) return float4(mix(gen.rgb, float3(0.05f, 1.0f, 0.1f), confidence * 0.7f), 1.0f);
    if (debug == 4) return float4(float3(1.0f - confidence), 1.0f);
    if (confidence == 0.0f) return gen;
    return confidence == 1.0f ? source : mix(gen, source, confidence);
}

kernel void framegen_automatic_hud(
    texture2d<float, access::read> previous [[texture(0)]],
    texture2d<float, access::read> current [[texture(1)]],
    texture2d<float, access::read> previous_mask [[texture(2)]],
    texture2d<float, access::read> generated_scene [[texture(3)]],
    texture2d<float, access::write> output [[texture(4)]],
    texture2d<float, access::write> stabilized_mask [[texture(5)]],
    texture2d<float, access::read> source_mask [[texture(6)]],
    device const uint* ffx_cut [[buffer(2)]],
    constant AutomaticHudParameters& params [[buffer(0)]],
    device const uint* cut_summary_words [[buffer(1)]],
    uint2 pos [[thread_position_in_grid]]) {
    const uint w = output.get_width(), h = output.get_height();
    if (pos.x >= w || pos.y >= h) return;
    const float4 gen = generated_scene.read(pos);
    if (params.has_source_mask) {
        const float coverage = source_mask.read(pos).r;
        const float4 source = params.current_ui ? current.read(pos) : previous.read(pos);
        // Leave inferred history intact for other requests for this pair.
        output.write(hud_result(gen, source, coverage, coverage, params.debug_visualization), pos);
        return;
    }
    const float4 a = previous.read(pos), b = current.read(pos);
    if (a.a != b.a) {
        // A fading layer is no longer a stationary opaque stroke.
        stabilized_mask.write(float4(0), pos);
        output.write(hud_result(gen, gen, 0.0f, 0.0f, params.debug_visualization), pos);
        return;
    }
    uint2 l, r, u, d;
    cross_coords(pos, w, h, l, r, u, d);
    const float3 al = previous.read(l).rgb, ar = previous.read(r).rgb, au = previous.read(u).rgb, ad = previous.read(d).rgb;
    const float3 bl = current.read(l).rgb, br = current.read(r).rgb, bu = current.read(u).rgb, bd = current.read(d).rgb;

    const float change = rgb_dist(a.rgb, b.rgb);
    const float4 drift = float4(rgb_dist(al, bl), rgb_dist(ar, br), rgb_dist(au, bu), rgb_dist(ad, bd));
    const float nb_motion = 0.25f * (drift.x + drift.y + drift.z + drift.w);
    // The HUD history must not paint an old endpoint over a moving actor.
    // Authored masks and unchanged strokes retain their existing paths.
    if (params.release_moving && change >= 0.105f && nb_motion >= 0.06f) {
        stabilized_mask.write(float4(0), pos);
        output.write(hud_result(gen, gen, 0.0f, 0.0f, params.debug_visualization), pos);
        return;
    }
    const float screen_stability = 1.0f - smoothstep(0.012f, 0.105f, change);

    const float c_luma = luminance(0.5f * (a.rgb + b.rgb));
    const float l_luma = luminance(0.5f * (al + bl)), r_luma = luminance(0.5f * (ar + br));
    const float u_luma = luminance(0.5f * (au + bu)), d_luma = luminance(0.5f * (ad + bd));
    const float edge = max(abs(l_luma - r_luma), abs(u_luma - d_luma));
    const float freq = max(abs(c_luma - 0.5f * (l_luma + r_luma)), abs(c_luma - 0.5f * (u_luma + d_luma)));
    const float text_struct = smoothstep(0.035f, 0.14f, freq) * smoothstep(0.06f, 0.20f, edge);
    const float motion_disagree = smoothstep(0.018f, 0.09f, nb_motion - change);
    const float sharp = smoothstep(0.045f, 0.19f, edge);

    const bool reset = params.reset_history != 0 || (params.has_cut_summary != 0 && cut_summary_words[4] != 0) ||
                       (params.has_ffx_cut != 0 && ffx_cut[3] != 0);
    const bool has_hist = params.has_history != 0 && !reset;
    const float prior = has_hist ? previous_mask.read(pos).r : 0.0f;
    // Center-to-neighbor contrast catches symmetric strokes and dots
    // whose opposite neighbors cancel. Require evidence in both frames.
    const float4 edges = min(
        float4(rgb_dist(a.rgb, al), rgb_dist(a.rgb, ar), rgb_dist(a.rgb, au), rgb_dist(a.rgb, ad)),
        float4(rgb_dist(b.rgb, bl), rgb_dist(b.rgb, br), rgb_dist(b.rgb, bu), rgb_dist(b.rgb, bd)));
    const bool stroke = any((edges < 0.04f) & (drift <= 0.012f)) && any(edges >= 0.20f);
    const bool anchor = change == 0.0f && (stroke || all(edges >= 0.20f));
    // Prior confidence may decay, but must never generate its own evidence.
    const float raw = anchor ? 1.0f : screen_stability * max(sharp * 0.16f,
        max(text_struct * 0.65f, motion_disagree * sharp * 0.25f));

    const float stabilized = reset ? raw : (raw >= prior ? mix(prior, raw, params.engagement_alpha) : mix(prior, raw, params.release_alpha));
    const float nb_prior = has_hist ? 0.25f * (previous_mask.read(l).r + previous_mask.read(r).r +
                                               previous_mask.read(u).r + previous_mask.read(d).r) : 0.0f;
    const float confidence = anchor ? 1.0f : clamp(smoothstep(0.12f, 0.72f, stabilized) * 0.84f + smoothstep(0.12f, 0.72f, nb_prior) * 0.16f, 0.0f, 1.0f);
    stabilized_mask.write(float4(stabilized, 0.0f, 0.0f, 1.0f), pos);

    output.write(hud_result(gen, params.current_ui ? b : a, raw, confidence, params.debug_visualization), pos);
}

kernel void framegen_temporal_cut_tiles(
    texture2d<float, access::read> previous [[texture(0)]],
    texture2d<float, access::read> current [[texture(1)]],
    texture2d<float, access::read> generated [[texture(2)]],
    device TemporalCutTileStats* tile_stats [[buffer(0)]],
    constant TemporalCutTileParameters& params [[buffer(1)]],
    uint2 group [[threadgroup_position_in_grid]],
    uint2 local [[thread_position_in_threadgroup]],
    uint simd_lane [[thread_index_in_simdgroup]],
    uint simd_id [[simdgroup_index_in_threadgroup]],
    uint simd_groups [[simdgroups_per_threadgroup]]) {
    threadgroup atomic_uint hist_a[16], hist_b[16];
    threadgroup float tg_diff[32], tg_res[32];
    threadgroup uint tg_chg[32], tg_cnt[32];
    const uint lane = local.y * 16 + local.x;
    if (lane < 16) {
        atomic_store_explicit(&hist_a[lane], 0u, memory_order_relaxed);
        atomic_store_explicit(&hist_b[lane], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float d = 0.0f, r = 0.0f;
    uint c = 0u, s = 0u;
    const uint bx = group.x * 64 + local.x * 4, by = group.y * 64 + local.y * 4;
    if (bx < params.width && by < params.height) {
        const uint2 p = uint2(min(bx + 2, params.width - 1), min(by + 2, params.height - 1));
        const float3 a = previous.read(p).rgb, b = current.read(p).rgb, g = generated.read(p).rgb;
        atomic_fetch_add_explicit(&hist_a[min(uint(luminance(a) * 16.0f), 15u)], 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&hist_b[min(uint(luminance(b) * 16.0f), 15u)], 1u, memory_order_relaxed);
        d = rgb_dist(a, b);
        r = rgb_dist(g, mix(a, b, params.interpolation));
        c = d > 0.22f ? 1u : 0u;
        s = 1u;
    }
    d = simd_sum(d); r = simd_sum(r); c = simd_sum(c); s = simd_sum(s);
    if (simd_lane == 0) { tg_diff[simd_id] = d; tg_res[simd_id] = r; tg_chg[simd_id] = c; tg_cnt[simd_id] = s; }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    device TemporalCutTileStats& tile = tile_stats[group.y * params.groups_x + group.x];
    if (lane < 16) {
        tile.histogram_a[lane] = atomic_load_explicit(&hist_a[lane], memory_order_relaxed);
        tile.histogram_b[lane] = atomic_load_explicit(&hist_b[lane], memory_order_relaxed);
    }
    if (lane == 0) {
        float td = 0.0f, tr = 0.0f; uint tc = 0u, ts = 0u;
        for (uint i = 0; i < simd_groups; ++i) { td += tg_diff[i]; tr += tg_res[i]; tc += tg_chg[i]; ts += tg_cnt[i]; }
        tile.difference_sum = td; tile.generated_residual_sum = tr; tile.changed_count = tc; tile.sample_count = ts;
    }
}

kernel void framegen_temporal_cut_reduce(
    device const TemporalCutTileStats* tile_stats [[buffer(0)]],
    device TemporalCutSummary* summary [[buffer(1)]],
    constant TemporalCutReduceParameters& params [[buffer(2)]],
    uint lane [[thread_index_in_threadgroup]],
    uint simd_lane [[thread_index_in_simdgroup]],
    uint simd_id [[simdgroup_index_in_threadgroup]],
    uint simd_groups [[simdgroups_per_threadgroup]]) {
    threadgroup atomic_uint hist_a[16], hist_b[16];
    threadgroup float tg_diff[32], tg_res[32], tg_chg[32], tg_cnt[32];
    if (lane < 16) {
        atomic_store_explicit(&hist_a[lane], 0u, memory_order_relaxed);
        atomic_store_explicit(&hist_b[lane], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float ld = 0.0f, lr = 0.0f, lc = 0.0f, ls = 0.0f;
    for (uint ti = lane; ti < params.tile_count; ti += 256) {
        const device TemporalCutTileStats& t = tile_stats[ti];
        ld += t.difference_sum; lr += t.generated_residual_sum; lc += float(t.changed_count); ls += float(t.sample_count);
        for (uint bin = 0; bin < 16; ++bin) {
            atomic_fetch_add_explicit(&hist_a[bin], t.histogram_a[bin], memory_order_relaxed);
            atomic_fetch_add_explicit(&hist_b[bin], t.histogram_b[bin], memory_order_relaxed);
        }
    }
    ld = simd_sum(ld); lr = simd_sum(lr); lc = simd_sum(lc); ls = simd_sum(ls);
    if (simd_lane == 0) { tg_diff[simd_id] = ld; tg_res[simd_id] = lr; tg_chg[simd_id] = lc; tg_cnt[simd_id] = ls; }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (lane == 0) {
        float td = 0.0f, tr = 0.0f, tc = 0.0f, ts = 0.0f, hd = 0.0f;
        for (uint i = 0; i < simd_groups; ++i) { td += tg_diff[i]; tr += tg_res[i]; tc += tg_chg[i]; ts += tg_cnt[i]; }
        for (uint i = 0; i < 16; ++i) {
            hd += abs(float(atomic_load_explicit(&hist_a[i], memory_order_relaxed)) -
                      float(atomic_load_explicit(&hist_b[i], memory_order_relaxed)));
        }
        const float count = max(ts, 1.0f);
        const float h_diff = hd / (2.0f * count), m_diff = td / count, g_res = tr / count, chg = tc / count;
        const bool cut = (h_diff > 0.42f && m_diff > 0.18f && chg > 0.55f) ||
                         (h_diff < 0.05f && m_diff > 0.30f && chg > 0.80f) ||
                         (m_diff > 0.50f && chg > 0.80f) ||
                         (h_diff > 0.30f && m_diff > 0.20f && chg > 0.60f && g_res > 0.42f);
        summary->histogram_difference = h_diff; summary->downsampled_difference = m_diff;
        summary->generated_residual = g_res; summary->changed_fraction = chg; summary->scene_cut = cut ? 1u : 0u;
        (void)params.force_reset;
    }
}

inline float2 edge_metrics(float c, float l, float r, float u, float d) {
    return float2(max(abs(l - r), abs(u - d)), abs(c - 0.25f * (l + r + u + d)));
}

kernel void framegen_temporal_quality(
    texture2d<float, access::read> previous [[texture(0)]],
    texture2d<float, access::read> current [[texture(1)]],
    texture2d<float, access::read> generated [[texture(2)]],
    texture2d<float, access::read> previous_generated [[texture(3)]],
    texture2d<float, access::write> output [[texture(4)]],
    texture2d<float, access::write> history_output [[texture(5)]],
    texture2d<float, access::read> hud_mask [[texture(6)]],
    texture2d<float, access::read> motion [[texture(7)]],
    device const TemporalCutSummary* cut_summary [[buffer(0)]],
    device uint* history_valid_state [[buffer(1)]],
    constant TemporalQualityParameters& params [[buffer(2)]],
    uint2 p [[thread_position_in_grid]]) {
    const uint w = output.get_width(), h = output.get_height();
    if (p.x >= w || p.y >= h) return;
    uint2 l, r, u, d;
    cross_coords(p, w, h, l, r, u, d);

    const float4 a = previous.read(p), b = current.read(p), g = generated.read(p);
    const float3 al = previous.read(l).rgb, ar = previous.read(r).rgb, au = previous.read(u).rgb, ad = previous.read(d).rgb;
    const float3 bl = current.read(l).rgb, br = current.read(r).rgb, bu = current.read(u).rgb, bd = current.read(d).rgb;

    const float4 nearest = params.current_source != 0 ? b : a;
    const bool scene_cut = cut_summary[0].scene_cut != 0;
    const uint hstate = params.force_reset != 0 ? 0u : history_valid_state[0];
    const bool has_history = params.force_reset == 0 && !scene_cut && hstate == 1;
    const bool hold_real = hstate == 2 || params.force_real_fallback != 0;

    const float la = luminance(a.rgb), lb = luminance(b.rgb);
    const float lal = luminance(al), lar = luminance(ar), lau = luminance(au), lad = luminance(ad);
    const float lbl = luminance(bl), lbr = luminance(br), lbu = luminance(bu), lbd = luminance(bd);
    const float nb_motion = max(abs(la - lb), max(abs(lal - lbl), max(abs(lar - lbr), max(abs(lau - lbu), abs(lad - lbd)))));

    float best_supp = min(1.0f, min(rgb_dist(g.rgb, a.rgb), rgb_dist(g.rgb, b.rgb)));
    best_supp = min(best_supp, min(min(rgb_dist(g.rgb, al), rgb_dist(g.rgb, ar)), min(rgb_dist(g.rgb, au), rgb_dist(g.rgb, ad))));
    best_supp = min(best_supp, min(min(rgb_dist(g.rgb, bl), rgb_dist(g.rgb, br)), min(rgb_dist(g.rgb, bu), rgb_dist(g.rgb, bd))));
    const float disocclusion = smoothstep(0.075f, 0.24f, nb_motion) * smoothstep(0.04f, 0.22f, best_supp);

    const float2 es = edge_metrics(la, lal, lar, lau, lad);
    const float2 ec = edge_metrics(lb, lbl, lbr, lbu, lbd);
    const float2 eg = edge_metrics(luminance(g.rgb), luminance(generated.read(l).rgb), luminance(generated.read(r).rgb),
                                   luminance(generated.read(u).rgb), luminance(generated.read(d).rgb));
    const float high_freq = smoothstep(0.025f, 0.11f, max(eg.y, max(es.y, ec.y)));
    const float thin = smoothstep(0.035f, 0.14f, max(eg.y, max(es.y, ec.y))) * smoothstep(0.06f, 0.22f, max(eg.x, max(es.x, ec.x)));
    const float particle = smoothstep(0.08f, 0.24f, max(la, lb) - 0.25f * (lal + lar + lau + lad)) *
                           smoothstep(0.04f, 0.18f, nb_motion) * high_freq;

    float t_excess = 0.0f;
    if (has_history) {
        const float g_chg = rgb_dist(g.rgb, previous_generated.read(p).rgb);
        const float exp_chg = rgb_dist(a.rgb, b.rgb) * params.history_time_scale;
        t_excess = smoothstep(0.025f, 0.15f, max(0.0f, g_chg - exp_chg - 0.012f)) * (1.0f - smoothstep(0.025f, 0.12f, nb_motion));
    }
    const float thin_instab = thin * t_excess;
    const float hf_instab = high_freq * max(t_excess, particle * 0.35f);
    float conf = 1.0f - clamp(max(disocclusion * 0.92f, max(t_excess * 0.86f, max(thin_instab * 0.95f, hf_instab * 0.78f))), 0.0f, 1.0f);
    const float t_agree = 1.0f - smoothstep(0.025f, 0.15f, t_excess);
    conf = max(conf, max(thin * t_agree, high_freq * t_agree * (1.0f - particle * 0.75f)) * 0.92f);
    if (params.has_hud_mask != 0 && hud_mask.read(p).r > 0.5f) conf = 1.0f;

    float4 src_blend = mix(a, b, params.interpolation);
    if (params.scene_is_srgb != 0) src_blend.rgb = encode_srgb(mix(decode_srgb(a.rgb), decode_srgb(b.rgb), params.interpolation));
    float4 res = g;
    if (scene_cut || hold_real) res = nearest;
    else if (!has_history) res = g;
    else if (params.reuse_cached_output != 0) res = previous_generated.read(p);
    else if (params.policy == 1) res = mix(nearest, g, smoothstep(0.20f, 0.76f, conf));
    else if (params.policy == 2) res = mix(src_blend, g, smoothstep(0.20f, 0.76f, conf));
    else if (params.policy == 3 && conf < 0.34f) res = nearest;
    // For live color-only input MetalFX can hold an endpoint even though
    // backward flow shows translation. Recover only where both projected
    // patches agree, including their neighbors, and flow remains coherent.
    if (params.recover_motion && has_history && !hold_real && !params.reuse_cached_output &&
        rgb_dist(a.rgb, b.rgb) > 0.06f &&
        min(rgb_dist(res.rgb, a.rgb), rgb_dist(res.rgb, b.rgb)) < 0.025f) {
        float2 v = motion.read(p).xy;
        float magnitude = length(v);
        if (magnitude >= 2.0f && magnitude <= 96.0f) {
            // Round the full displacement once so odd pixel translations
            // still compare the same feature in A and B.
            int2 delta = int2(round(v));
            int2 pb = int2(p) - delta / 2, pa = pb + delta;
            if (all(min(pa, pb) >= 1) && all(max(pa, pb) < int2(w, h) - 1) &&
                length(motion.read(uint2(pb)).xy - v) <= max(1.0f, 0.12f * magnitude)) {
                float3 wa = previous.read(uint2(pa)).rgb, wb = current.read(uint2(pb)).rgb;
                float residual = rgb_dist(wa, wb);
                for (int i = 0; i < 4; ++i) {
                    int2 q = i < 2 ? int2(i * 2 - 1, 0) : int2(0, i * 2 - 5);
                    residual += rgb_dist(previous.read(uint2(pa + q)).rgb, current.read(uint2(pb + q)).rgb);
                }
                float weight = 1.0f - smoothstep(0.04f, 0.20f, residual);
                res.rgb = mix(res.rgb, 0.5f * (wa + wb), weight);
            }
        }
    }
    res.a = 1.0f;
    history_output.write(res, p);

    float4 dbg = res;
    if (params.debug_visualization == 1) dbg = float4(conf, conf, conf, 1.0f);
    else if (params.debug_visualization == 2) dbg = float4(disocclusion, 0.08f, 1.0f - disocclusion, 1.0f);
    else if (params.debug_visualization == 3) dbg = float4(thin, 0.12f, thin_instab, 1.0f);
    else if (params.debug_visualization == 4) dbg = float4(high_freq, high_freq, high_freq, 1.0f);
    else if (params.debug_visualization == 5) dbg = float4(particle, particle * 0.38f, 0.02f, 1.0f);
    else if (params.debug_visualization == 6) dbg = scene_cut ? float4(1.0f, 0.02f, 0.02f, 1.0f) : float4(0.02f, 0.85f, 0.04f, 1.0f);
    else if (params.debug_visualization == 7) {
        float3 cat = conf > 0.76f ? float3(0.08f, 0.68f, 0.12f) : (conf > 0.42f ? float3(0.92f, 0.68f, 0.05f) : float3(0.92f, 0.16f, 0.04f));
        if (disocclusion > 0.45f) cat = float3(0.05f, 0.68f, 0.92f);
        if (thin_instab > 0.35f) cat = float3(0.82f, 0.12f, 0.86f);
        if (particle > 0.52f) cat = float3(1.0f, 0.32f, 0.03f);
        dbg = float4(cat, 1.0f);
    }
    output.write(dbg, p);
}

kernel void framegen_temporal_history_commit(
    device const TemporalCutSummary* cut_summary [[buffer(0)]],
    device uint* history_valid_state [[buffer(1)]],
    constant TemporalQualityParameters& params [[buffer(2)]],
    uint lane [[thread_position_in_grid]]) {
    if (lane == 0 && params.advance_history != 0) history_valid_state[0] = cut_summary[0].scene_cut != 0 ? 2u : 1u;
}
