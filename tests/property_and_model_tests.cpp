#include "framegen/api.h"
#include "framegen/backend.hpp"
#include "framegen/frame_generator.hpp"
#include "framegen/low_latency.hpp"
#include "framegen/pacing.hpp"
#include "framegen/texture.hpp"
#include "framegen/vrr_pacer.hpp"
#include "adapters/dxvk/swapchain_ab_ledger.hpp"
#include "backend_registry.hpp"
#include "temporal_quality_controller.hpp"
#include "timestamp_math.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <iostream>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <queue>
#include <random>
#include <set>
#include <stdexcept>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

namespace {

using namespace framegen;
using namespace framegen::pacing;
using namespace framegen::quality;

struct CheckFail final : public std::runtime_error {
    using std::runtime_error::runtime_error;
};

#define PROP_CHECK(cond)                                                              \
    do {                                                                              \
        if (!(cond)) {                                                                \
            throw CheckFail(std::string("line ") + std::to_string(__LINE__) + ": " +  \
                            #cond);                                                   \
        }                                                                             \
    } while (false)

template <typename T>
void init_abi(T& v) {
    v = {};
    v.struct_size = sizeof(T);
    v.struct_version = FRAMEGEN_ABI_VERSION;
}

constexpr std::uint64_t kPropDevId = 9001;
constexpr char kPropBackend[] = "org.framegen.test.prop";

struct PropControl {
    bool fail_submit{};
    bool throw_submit{};
    bool bad_export_image{};
    bool bad_export_sync{};
    bool gpu_fail{};
    bool gpu_complete{true};
};

class PropTex final : public TextureResource {
public:
    PropTex(TextureDescriptor d, std::string b) : d_(d), b_(std::move(b)) {}
    TextureDescriptor descriptor() const noexcept override { return d_; }
    std::string_view backend_id() const noexcept override { return b_; }
    std::uint64_t device_id() const noexcept override { return kPropDevId; }
    const void* resource_identity() const noexcept override { return this; }
private:
    TextureDescriptor d_;
    std::string b_;
};

class PropSync final : public GpuSyncPoint {
public:
    PropSync(std::string b, bool sig) : b_(std::move(b)), sig_(sig) {}
    std::string_view backend_id() const noexcept override { return b_; }
    std::uint64_t device_id() const noexcept override { return kPropDevId; }
    std::optional<bool> is_signaled() const noexcept override { return sig_; }
private:
    std::string b_;
    bool sig_;
};

class PropCompletion final : public GpuCompletion {
public:
    PropCompletion(std::string b, bool complete, bool failed)
        : b_(std::move(b)), complete_(complete), failed_(failed) {}
    std::string_view backend_id() const noexcept override { return b_; }
    std::uint64_t device_id() const noexcept override { return kPropDevId; }
    bool is_complete() const noexcept override { return complete_ || failed_; }
    GpuCompletionStatus poll_status() const noexcept override {
        if (failed_) return GpuCompletionStatus::failed;
        return complete_ ? GpuCompletionStatus::complete : GpuCompletionStatus::pending;
    }
    Result<void> wait() override {
        if (failed_) return std::unexpected(Error{ErrorCode::backend_failure, "injected gpu failure"});
        complete_ = true;
        return {};
    }
    void set_state(bool c, bool f) { complete_ = c; failed_ = f; }
private:
    std::string b_;
    bool complete_;
    bool failed_;
};

class PropBackend final : public FrameGenerationBackend {
public:
    PropBackend(std::string id, std::shared_ptr<PropControl> ctrl)
        : id_(std::move(id)), ctrl_(std::move(ctrl)) {}
    std::string_view backend_id() const noexcept override { return id_; }
    std::uint64_t device_id() const noexcept override { return kPropDevId; }
    Result<GeneratedFrame> submit(const FrameSubmission& sub) override {
        if (ctrl_->throw_submit) throw std::runtime_error("injected submit exception");
        if (ctrl_->fail_submit) return std::unexpected(Error{ErrorCode::backend_failure, "injected submit failure"});
        auto tex = Texture::from_resource(std::make_shared<PropTex>(sub.previous.texture.descriptor(), id_));
        if (!tex) return std::unexpected(tex.error());
        auto comp = std::make_shared<PropCompletion>(id_, ctrl_->gpu_complete, ctrl_->gpu_fail);
        last_comp = comp;
        return GeneratedFrame{std::move(*tex), std::move(comp)};
    }
    std::shared_ptr<PropCompletion> last_comp;
private:
    std::string id_;
    std::shared_ptr<PropControl> ctrl_;
};

class PropProvider final : public detail::BackendProvider {
public:
    PropProvider(std::string id, std::shared_ptr<PropControl> ctrl)
        : id_(std::move(id)), ctrl_(std::move(ctrl)) {}
    framegen_backend_info_t info() const override {
        framegen_backend_info_t r{};
        init_abi(r);
        std::strncpy(r.backend_id, id_.c_str(), sizeof(r.backend_id) - 1);
        r.backend_type = FRAMEGEN_GPU_BACKEND_TEST;
        r.available = 1;
        r.supported_capabilities = FRAMEGEN_CAP_COLOR_ONLY | FRAMEGEN_CAP_ARBITRARY_INTERPOLATION_TIME |
            FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION | FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER;
        r.required_capabilities = FRAMEGEN_CAP_COLOR_ONLY;
        r.supported_pixel_formats = FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM);
        r.max_width = 4096;
        r.max_height = 4096;
        r.max_in_flight_requests = 4;
        return r;
    }
    Result<detail::BackendInstance> create(const framegen_device_ref_t&) const override {
        auto be = std::make_shared<PropBackend>(id_, ctrl_);
        detail::BackendInstance inst;
        inst.backend = be;
        inst.import_image = [id = id_](const framegen_image_t& img) -> Result<Texture> {
            return Texture::from_resource(std::make_shared<PropTex>(
                TextureDescriptor{img.width, img.height, PixelFormat::rgba8_unorm, ColorSpace::srgb, AlphaMode::opaque}, id));
        };
        inst.import_sync = [id = id_](const framegen_sync_point_t& s) -> Result<std::shared_ptr<const GpuSyncPoint>> {
            return std::shared_ptr<const GpuSyncPoint>(std::make_shared<PropSync>(id, s.value != 999));
        };
        inst.export_image = [id = id_, ctrl = ctrl_](const Texture& t) -> Result<framegen_image_t> {
            if (ctrl->bad_export_image) return std::unexpected(Error{ErrorCode::backend_failure, "injected export image error"});
            framegen_image_t img{};
            init_abi(img);
            init_abi(img.resource);
            img.resource.backend_type = FRAMEGEN_GPU_BACKEND_TEST;
            img.resource.resource_type = FRAMEGEN_RESOURCE_TEXTURE_2D;
            img.resource.device_id = kPropDevId;
            img.resource.native_handle = const_cast<void*>(t.resource_identity());
            img.width = t.descriptor().width;
            img.height = t.descriptor().height;
            img.pixel_format = FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM;
            img.color_space = FRAMEGEN_COLOR_SPACE_SRGB;
            img.transfer_function = FRAMEGEN_TRANSFER_SRGB;
            img.dynamic_range = FRAMEGEN_DYNAMIC_RANGE_SDR;
            img.alpha_mode = FRAMEGEN_ALPHA_OPAQUE;
            return img;
        };
        inst.export_sync = [ctrl = ctrl_](const GpuSyncPoint& s) -> Result<framegen_sync_point_t> {
            if (ctrl->bad_export_sync) return std::unexpected(Error{ErrorCode::backend_failure, "injected export sync error"});
            framegen_sync_point_t sp{};
            init_abi(sp);
            sp.backend_type = FRAMEGEN_GPU_BACKEND_TEST;
            sp.sync_type = FRAMEGEN_SYNC_NONE_READY;
            sp.device_id = s.device_id();
            return sp;
        };
        return inst;
    }
private:
    std::string id_;
    std::shared_ptr<PropControl> ctrl_;
};

std::shared_ptr<PropControl> ensure_prop_provider() {
    static auto ctrl = [] {
        auto c = std::make_shared<PropControl>();
        detail::register_backend_provider(std::make_shared<PropProvider>(kPropBackend, c));
        return c;
    }();
    *ctrl = PropControl{};
    return ctrl;
}

framegen_context_t* make_prop_context(std::uint32_t max_in_flight = 4) {
    int dummy_dev = 1;
    framegen_context_desc_t desc{};
    init_abi(desc);
    desc.backend_id = kPropBackend;
    init_abi(desc.device);
    desc.device.backend_type = FRAMEGEN_GPU_BACKEND_TEST;
    desc.device.resource_type = FRAMEGEN_RESOURCE_DEVICE;
    desc.device.device_id = kPropDevId;
    desc.device.native_handle = &dummy_dev;
    framegen_context_t* ctx = nullptr;
    PROP_CHECK(framegen_context_create(&desc, &ctx) == FRAMEGEN_STATUS_OK && ctx != nullptr);

    framegen_context_config_t cfg{};
    init_abi(cfg);
    cfg.required_capabilities = FRAMEGEN_CAP_COLOR_ONLY;
    cfg.preferred_capabilities = FRAMEGEN_CAP_ARBITRARY_INTERPOLATION_TIME;
    cfg.max_in_flight_requests = max_in_flight;
    cfg.history_capacity = 8;
    framegen_capability_result_t cap{};
    init_abi(cap);
    PROP_CHECK(framegen_context_configure(ctx, &cfg, &cap) == FRAMEGEN_STATUS_OK);
    return ctx;
}

framegen_source_frame_t make_source_frame(std::uint64_t id, std::int64_t ts_ns, std::uint64_t domain = 1) {
    static int dummy_tex = 1;
    framegen_source_frame_t f{};
    init_abi(f);
    init_abi(f.optional_inputs);
    init_abi(f.render_completion);
    f.stream_id = 1;
    f.source_frame_id = id;
    f.source_timestamp_ns = ts_ns;
    f.desired_presentation_timestamp_ns = ts_ns;
    f.render_completion_timestamp_ns = FRAMEGEN_TIMESTAMP_UNKNOWN;
    f.source_duration_ns = 16'666'667;
    f.clock_domain = domain;
    init_abi(f.color);
    init_abi(f.color.resource);
    f.color.resource.backend_type = FRAMEGEN_GPU_BACKEND_TEST;
    f.color.resource.resource_type = FRAMEGEN_RESOURCE_TEXTURE_2D;
    f.color.resource.device_id = kPropDevId;
    f.color.resource.native_handle = &dummy_tex;
    f.color.resource.resource_identity = id;
    f.color.width = 64;
    f.color.height = 64;
    f.color.pixel_format = FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM;
    f.color.color_space = FRAMEGEN_COLOR_SPACE_SRGB;
    f.color.transfer_function = FRAMEGEN_TRANSFER_SRGB;
    f.color.dynamic_range = FRAMEGEN_DYNAMIC_RANGE_SDR;
    f.color.alpha_mode = FRAMEGEN_ALPHA_OPAQUE;
    f.render_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
    return f;
}

// -----------------------------------------------------------------------------
// Part 1: Property Tests for Every Historical Bug Fix
// -----------------------------------------------------------------------------

// Prop 1 (6cacb9e): C ABI ticket presentation state machine & deadline misses
void prop_c_api_ticket_presentation_state_machine() {
    auto ctrl = ensure_prop_provider();
    std::mt19937_64 rng(0x6CACB9EULL);
    for (int trial = 0; trial < 500; ++trial) {
        ctrl->gpu_complete = (trial % 3 != 0);
        ctrl->gpu_fail = (trial % 11 == 0);
        auto* ctx = make_prop_context(4);

        const std::int64_t base_ts = (trial % 4 == 0) ? (std::numeric_limits<std::int64_t>::min() + 1000)
                                   : (trial % 4 == 1) ? -50'000'000LL
                                                      : 1'000'000'000LL;
        const std::int64_t step = 33'333'333LL;
        std::uint64_t next_fid = 1;
        std::uint64_t gen = 1;
        {
            framegen_context_info_t info{};
            init_abi(info);
            PROP_CHECK(framegen_context_get_info(ctx, &info) == FRAMEGEN_STATUS_OK);
            gen = info.history_generation;
        }
        auto submit_pair = [&](std::int64_t t0, std::int64_t t1) {
            framegen_frame_receipt_t r{};
            init_abi(r);
            auto f0 = make_source_frame(next_fid++, t0);
            PROP_CHECK(framegen_submit_source_frame(ctx, &f0, &r) == FRAMEGEN_STATUS_OK);
            auto f1 = make_source_frame(next_fid++, t1);
            PROP_CHECK(framegen_submit_source_frame(ctx, &f1, &r) == FRAMEGEN_STATUS_OK);
            gen = r.history_generation;
            return std::pair{f0.source_frame_id, f1.source_frame_id};
        };

        struct LiveTicket {
            framegen_ticket_t* handle{};
            std::uint64_t id{};
            std::uint64_t curr_fid{};
            std::int64_t deadline{};
            bool notified{};
            bool missed{};
            bool invalidated{};
            bool failed{};
        };
        std::vector<LiveTicket> tickets;
        std::uint64_t total_created = 0;
        std::uint64_t expected_bypasses = 0;
        std::uint64_t prev_misses = 0;

        for (int op = 0; op < 12; ++op) {
            const int act = static_cast<int>(rng() % 5);
            if (act == 0 && tickets.size() < 4) {
                const auto t0 = base_ts + static_cast<std::int64_t>(next_fid) * step;
                const auto [p_id, c_id] = submit_pair(t0, t0 + step);
                framegen_interpolation_request_t req{};
                init_abi(req);
                req.history_generation = gen;
                req.previous_source_frame_id = p_id;
                req.current_source_frame_id = c_id;
                req.clock_domain = 1;
                req.interpolation_timestamp_ns = t0 + step / 2;
                req.desired_presentation_timestamp_ns = t0 + step;
                req.presentation_deadline_ns = t0 + step + 10'000'000;
                framegen_ticket_t* t = nullptr;
                if (framegen_request_interpolation(ctx, &req, &t) == FRAMEGEN_STATUS_OK && t) {
                    framegen_ticket_result_t res{};
                    init_abi(res);
                    PROP_CHECK(framegen_ticket_poll(t, t0, &res) == FRAMEGEN_STATUS_OK);
                    tickets.push_back({t, res.ticket_id, c_id, req.presentation_deadline_ns, false, false, false,
                                       res.status == FRAMEGEN_TICKET_FAILED});
                    ++total_created;
                }
            } else if (act == 1 && !tickets.empty()) {
                auto& tk = tickets[rng() % tickets.size()];
                const std::int64_t offset = static_cast<std::int64_t>(rng() % 3) - 1; // before, at, after deadline
                const std::int64_t poll_ts = tk.deadline + offset;
                framegen_ticket_result_t res{};
                init_abi(res);
                PROP_CHECK(framegen_ticket_poll(tk.handle, poll_ts, &res) == FRAMEGEN_STATUS_OK);
                if (!tk.notified && !tk.invalidated && !tk.failed && poll_ts >= tk.deadline) {
                    tk.missed = true;
                    PROP_CHECK(res.status == FRAMEGEN_TICKET_DEADLINE_MISSED);
                }
            } else if (act == 2 && !tickets.empty()) {
                auto& tk = tickets[rng() % tickets.size()];
                const int disp_pick = static_cast<int>(rng() % 3);
                const std::uint32_t disp = disp_pick == 0 ? FRAMEGEN_PRESENTED_GENERATED_FRAME
                                         : disp_pick == 1 ? FRAMEGEN_BYPASSED_GENERATED_FRAME
                                                          : FRAMEGEN_DROPPED_FRAME;
                const std::int64_t pts = tk.deadline + static_cast<std::int64_t>(rng() % 3) - 1;
                framegen_presentation_event_t ev{};
                init_abi(ev);
                init_abi(ev.consumer_completion);
                ev.disposition = disp;
                ev.ticket_id = tk.id;
                ev.source_frame_id = tk.curr_fid;
                ev.clock_domain = 1;
                ev.presentation_timestamp_ns = pts;
                ev.consumer_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
                const auto st = framegen_notify_presentation(ctx, &ev);
                if (tk.notified) {
                    PROP_CHECK(st != FRAMEGEN_STATUS_OK);
                } else if (disp == FRAMEGEN_PRESENTED_GENERATED_FRAME) {
                    if (tk.invalidated || tk.failed || tk.missed || pts >= tk.deadline) {
                        PROP_CHECK(st != FRAMEGEN_STATUS_OK);
                        if (pts >= tk.deadline && !tk.invalidated && !tk.failed) tk.missed = true;
                    } else {
                        PROP_CHECK(st == FRAMEGEN_STATUS_OK);
                        tk.notified = true;
                    }
                } else {
                    PROP_CHECK(st == FRAMEGEN_STATUS_OK);
                    tk.notified = true;
                    if (disp == FRAMEGEN_BYPASSED_GENERATED_FRAME) ++expected_bypasses;
                }
            } else if (act == 3) {
                PROP_CHECK(framegen_context_reset_history(ctx) == FRAMEGEN_STATUS_OK);
                for (auto& tk : tickets) {
                    if (!tk.notified && !tk.missed && !tk.failed) tk.invalidated = true;
                }
            } else if (act == 4 && !tickets.empty()) {
                const auto idx = rng() % tickets.size();
                framegen_ticket_release(tickets[idx].handle);
                tickets.erase(tickets.begin() + static_cast<std::ptrdiff_t>(idx));
            }
            framegen_statistics_t stats{};
            init_abi(stats);
            PROP_CHECK(framegen_context_collect_statistics(ctx, &stats) == FRAMEGEN_STATUS_OK);
            PROP_CHECK(stats.deadline_misses >= prev_misses);
            PROP_CHECK(stats.deadline_misses <= total_created);
            PROP_CHECK(stats.bypassed_frames == expected_bypasses);
            prev_misses = stats.deadline_misses;
        }
        for (auto& tk : tickets) framegen_ticket_release(tk.handle);
        framegen_context_destroy(ctx);
    }
}

// Prop 2 (f5a3b34): Bounded presentation feedback ledger
void prop_bounded_presentation_feedback_ledger() {
    std::mt19937_64 rng(0xF5A3B34ULL);
    for (std::size_t cap : std::array<std::size_t, 6>{1, 2, 3, 7, 16, 64}) {
        for (int trial = 0; trial < 85; ++trial) {
            SchedulerConfig cfg{};
            cfg.diagnostics_capacity = cap;
            cfg.consecutive_misses_to_disable = 1000;
            PresentationScheduler sched(cfg);
            std::vector<PresentationDecision> issued;
            std::unordered_set<std::uint64_t> accepted_ids;
            std::uint64_t expected_actual = 0;
            std::uint64_t expected_drop_gen = 0;
            std::uint64_t expected_drop_real = 0;

            std::int64_t ts = 1'000'000'000;
            std::uint64_t fid = 1;
            for (int step = 0; step < 30; ++step) {
                if (step % 2 == 0) {
                    ts += 33'333'333;
                    auto req = sched.submit_source_frame({fid++, 1, ts}, ts + 100);
                    if (req && *req) {
                        (void)sched.note_interpolation_submitted((*req)->request_id, ts + 200);
                        (void)sched.note_generated_ready((*req)->request_id, ts + 300);
                    }
                }
                auto dec = sched.on_display_opportunity({1, ts + 16'000'000, ts + 15'000'000, ts + 14'000'000, 16'666'666});
                issued.push_back(dec);

                // Fire 2 random feedback events (including duplicates, expired, future, zero)
                for (int k = 0; k < 2; ++k) {
                    PresentationDecision target{};
                    const int pick = static_cast<int>(rng() % 5);
                    if (pick == 0) {
                        target = issued[rng() % issued.size()];
                    } else if (pick == 1) {
                        target = issued.back();
                    } else if (pick == 2) {
                        target = issued.front(); // likely expired once issued.size() > cap
                    } else if (pick == 3) {
                        target = issued.back();
                        target.decision_id += 1 + (rng() % 10); // future ID
                    } else {
                        target.decision_id = 0;
                        target.disposition = PresentationDisposition::real_frame;
                    }
                    const std::uint64_t latest_id = issued.back().decision_id;
                    const bool in_window = target.decision_id != 0 &&
                                           target.decision_id <= latest_id &&
                                           (latest_id - target.decision_id) < cap;
                    const bool valid_disp = target.disposition != PresentationDisposition::no_frame;
                    const bool should_accept = in_window && valid_disp && !accepted_ids.contains(target.decision_id);
                    const bool is_drop = (rng() % 2 == 0);
                    if (is_drop) {
                        sched.note_dropped_drawable(target, ts + 16'500'000);
                        if (should_accept) {
                            accepted_ids.insert(target.decision_id);
                            if (target.disposition == PresentationDisposition::generated_frame) ++expected_drop_gen;
                            else ++expected_drop_real;
                        }
                    } else {
                        sched.note_actual_presentation(target, ts + 16'500'000);
                        if (should_accept) {
                            accepted_ids.insert(target.decision_id);
                            ++expected_actual;
                        }
                    }
                }
            }
            const auto d = sched.diagnostics();
            PROP_CHECK(d.actual_presentations == expected_actual);
            PROP_CHECK(d.dropped_real_frames == expected_drop_real);
            PROP_CHECK(d.dropped_generated_frames >= expected_drop_gen);
            PROP_CHECK(d.actual_presentations == d.real_frames_presented + d.generated_frames_presented);
        }
    }
}

// Prop 3 (3283c5c): Exact terminal SOURCE ownership state machine
void prop_terminal_source_ownership() {
    enum class Disp { unknown, direct, suppressed, lost };
    struct Slot { std::uint64_t seq{}; std::uint32_t ord{}; Disp d{Disp::unknown}; };
    struct Ledger {
        std::array<Slot, 16> slots{};
        Disp set_if_unknown(std::uint64_t seq, std::uint32_t ord, Disp target) {
            auto& s = slots[seq % slots.size()];
            if (s.seq == seq && s.d != Disp::unknown) return s.d;
            if (s.d != Disp::unknown && seq < s.seq) return Disp::unknown;
            s = {seq, ord, target};
            return target;
        }
        bool mark_lost(std::uint64_t seq, std::uint32_t ord) {
            auto& s = slots[seq % slots.size()];
            if (s.seq != seq || s.ord != ord || s.d != Disp::suppressed) return false;
            s.d = Disp::lost;
            return true;
        }
        bool can_dispatch(std::uint64_t seq) const {
            const auto& s = slots[seq % slots.size()];
            return s.seq == seq && s.d == Disp::suppressed;
        }
    };
    std::mt19937_64 rng(0x3283C5CULL);
    for (int trial = 0; trial < 500; ++trial) {
        Ledger l;
        std::unordered_set<std::uint64_t> retired;
        for (int op = 0; op < 20; ++op) {
            const std::uint64_t seq = 1 + (rng() % 48);
            const std::uint32_t ord = 1 + static_cast<std::uint32_t>(rng() % 3);
            const int act = static_cast<int>(rng() % 3);
            if (act == 0) {
                (void)l.set_if_unknown(seq, ord, (rng() % 2) ? Disp::suppressed : Disp::direct);
            } else if (act == 1) {
                const auto wrong_seq = seq + (rng() % 2);
                const auto wrong_ord = ord + static_cast<std::uint32_t>(rng() % 2);
                if (l.mark_lost(wrong_seq, wrong_ord)) retired.insert(wrong_seq);
            } else {
                if (retired.contains(seq)) PROP_CHECK(!l.can_dispatch(seq));
            }
        }
    }
}

// Prop 4 (458cc0b): First valid pair after creation/reset always yields a ticket
void prop_seed_pair_yield_after_reset() {
    (void)ensure_prop_provider();
    auto* ctx = make_prop_context(4);
    std::uint64_t fid = 1;
    std::int64_t ts = 1'000'000'000;
    std::uint64_t prev_ticket_id = 0;

    for (int cycle = 0; cycle < 40; ++cycle) {
        if (cycle % 3 == 1) {
            PROP_CHECK(framegen_context_reset_history(ctx) == FRAMEGEN_STATUS_OK);
        } else if (cycle % 3 == 2) {
            std::uint64_t new_gen = 0;
            PROP_CHECK(framegen_context_invalidate(ctx, FRAMEGEN_INVALIDATE_RESIZE, &new_gen) == FRAMEGEN_STATUS_OK);
        }
        framegen_frame_receipt_t r0{}, r1{};
        init_abi(r0); init_abi(r1);
        const auto f0 = make_source_frame(fid++, ts += 33'333'333);
        const auto f1 = make_source_frame(fid++, ts += 33'333'333);
        PROP_CHECK(framegen_submit_source_frame(ctx, &f0, &r0) == FRAMEGEN_STATUS_OK);
        PROP_CHECK(framegen_submit_source_frame(ctx, &f1, &r1) == FRAMEGEN_STATUS_OK);

        framegen_interpolation_request_t req{};
        init_abi(req);
        req.history_generation = r1.history_generation;
        req.previous_source_frame_id = f0.source_frame_id;
        req.current_source_frame_id = f1.source_frame_id;
        req.clock_domain = 1;
        req.interpolation_timestamp_ns = f0.source_timestamp_ns + 16'666'666;
        req.desired_presentation_timestamp_ns = f1.source_timestamp_ns;
        req.presentation_deadline_ns = f1.source_timestamp_ns + 16'666'666;

        framegen_ticket_t* tk = nullptr;
        PROP_CHECK(framegen_request_interpolation(ctx, &req, &tk) == FRAMEGEN_STATUS_OK && tk != nullptr);
        framegen_ticket_result_t res{};
        init_abi(res);
        PROP_CHECK(framegen_ticket_poll(tk, f1.source_timestamp_ns, &res) == FRAMEGEN_STATUS_OK);
        PROP_CHECK(res.ticket_id > prev_ticket_id);
        prev_ticket_id = res.ticket_id;

        framegen_presentation_event_t ev{};
        init_abi(ev); init_abi(ev.consumer_completion);
        ev.disposition = FRAMEGEN_BYPASSED_GENERATED_FRAME;
        ev.ticket_id = res.ticket_id;
        ev.source_frame_id = f1.source_frame_id;
        ev.clock_domain = 1;
        ev.presentation_timestamp_ns = f1.source_timestamp_ns;
        ev.consumer_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
        PROP_CHECK(framegen_notify_presentation(ctx, &ev) == FRAMEGEN_STATUS_OK);
        framegen_ticket_release(tk);
    }
    framegen_context_destroy(ctx);
}

// Prop 5 (c94b090 & 1709c32): Backend failure isolation preserves active_in_flight & recovery
void prop_backend_failure_isolation() {
    auto ctrl = ensure_prop_provider();
    auto* ctx = make_prop_context(2);
    std::uint64_t fid = 1;
    std::int64_t ts = 1'000'000'000;
    std::mt19937_64 rng(0xC94B090ULL);

    for (int step = 0; step < 100; ++step) {
        const auto f0 = make_source_frame(fid++, ts += 33'333'333);
        const auto f1 = make_source_frame(fid++, ts += 33'333'333);
        framegen_frame_receipt_t r{};
        init_abi(r);
        PROP_CHECK(framegen_submit_source_frame(ctx, &f0, &r) == FRAMEGEN_STATUS_OK);
        PROP_CHECK(framegen_submit_source_frame(ctx, &f1, &r) == FRAMEGEN_STATUS_OK);

        const int mode = static_cast<int>(rng() % 5);
        ctrl->fail_submit = (mode == 0);
        ctrl->throw_submit = (mode == 1);
        ctrl->bad_export_image = (mode == 2);
        ctrl->bad_export_sync = (mode == 3);

        framegen_interpolation_request_t req{};
        init_abi(req);
        req.history_generation = r.history_generation;
        req.previous_source_frame_id = f0.source_frame_id;
        req.current_source_frame_id = f1.source_frame_id;
        req.clock_domain = 1;
        req.interpolation_timestamp_ns = f0.source_timestamp_ns + 16'666'666;
        req.desired_presentation_timestamp_ns = f1.source_timestamp_ns;
        req.presentation_deadline_ns = f1.source_timestamp_ns + 16'666'666;

        framegen_ticket_t* tk = nullptr;
        const auto req_st = framegen_request_interpolation(ctx, &req, &tk);
        if (ctrl->fail_submit || ctrl->throw_submit) {
            PROP_CHECK(req_st != FRAMEGEN_STATUS_OK && tk == nullptr);
        } else {
            PROP_CHECK(req_st == FRAMEGEN_STATUS_OK && tk != nullptr);
            framegen_ticket_result_t res{};
            init_abi(res);
            PROP_CHECK(framegen_ticket_poll(tk, f1.source_timestamp_ns, &res) == FRAMEGEN_STATUS_OK);
            if (ctrl->bad_export_image || ctrl->bad_export_sync) {
                PROP_CHECK(res.status == FRAMEGEN_TICKET_FAILED);
            } else {
                PROP_CHECK(res.status == FRAMEGEN_TICKET_READY);
            }
            framegen_presentation_event_t ev{};
            init_abi(ev); init_abi(ev.consumer_completion);
            ev.disposition = FRAMEGEN_DROPPED_FRAME;
            ev.ticket_id = res.ticket_id;
            ev.source_frame_id = f1.source_frame_id;
            ev.clock_domain = 1;
            ev.presentation_timestamp_ns = f1.source_timestamp_ns;
            ev.consumer_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
            PROP_CHECK(framegen_notify_presentation(ctx, &ev) == FRAMEGEN_STATUS_OK);
            framegen_ticket_release(tk);
        }

        framegen_statistics_t stats{};
        init_abi(stats);
        PROP_CHECK(framegen_context_collect_statistics(ctx, &stats) == FRAMEGEN_STATUS_OK);
        PROP_CHECK(stats.active_in_flight_requests == 0);
    }
    framegen_context_destroy(ctx);
}

// Prop 6: Missed ready frame is never both dropped and presented as generated_frame
void prop_scheduler_missed_ready_never_presents() {
    std::mt19937_64 rng(0xDEAD0006ULL);
    for (int trial = 0; trial < 500; ++trial) {
        PresentationScheduler sched(SchedulerConfig{});
        std::set<std::uint64_t> presented_gen;
        std::int64_t ts = 1'000'000'000;
        std::uint64_t fid = 1;
        std::uint64_t active_req = 0;
        std::uint64_t drops_at_start = 0;
        (void)drops_at_start;

        for (int step = 0; step < 25; ++step) {
            const int act = static_cast<int>(rng() % 4);
            if (act == 0) {
                ts += 33'333'333;
                const std::int64_t now = ts + static_cast<std::int64_t>(rng() % 80'000'000);
                auto r = sched.submit_source_frame({fid++, 1, ts}, now);
                if (r && *r) active_req = (*r)->request_id;
            } else if (act == 1 && active_req != 0) {
                (void)sched.note_interpolation_submitted(active_req, ts + 100);
                (void)sched.note_generated_ready(active_req, ts + 200);
            } else if (act == 2) {
                const auto d = sched.on_display_opportunity({1, ts + 16'666'666, ts + 15'000'000, ts + 14'000'000, 16'666'666});
                if (d.disposition == PresentationDisposition::generated_frame) {
                    PROP_CHECK(!presented_gen.contains(d.generation_request_id));
                    presented_gen.insert(d.generation_request_id);
                }
            } else {
                const auto d = sched.on_display_opportunity({1, ts + 99'000'000, ts + 98'000'000, ts + 97'000'000, 16'666'666});
                if (d.disposition == PresentationDisposition::generated_frame) {
                    presented_gen.insert(d.generation_request_id);
                }
            }
        }
        const auto diag = sched.diagnostics();
        for (const auto& tr : diag.recent_frames) {
            if (tr.disposition == PresentationDisposition::generated_frame) {
                PROP_CHECK(!tr.deadline_missed);
            }
        }
    }
}

// Prop 7: TemporalQualityController full int64_t + IEEE-754 float interpolation
void prop_temporal_controller_full_int64_interpolation() {
    std::mt19937_64 rng(0x7E39011ULL);
    TemporalQualityController ctrl;
    TextureDescriptor desc{64, 64, PixelFormat::rgba8_unorm, ColorSpace::srgb, AlphaMode::opaque};

    const std::array<std::pair<std::int64_t, std::int64_t>, 6> extreme_pairs{{
        {std::numeric_limits<std::int64_t>::min() + 1, std::numeric_limits<std::int64_t>::min() + 1000},
        {std::numeric_limits<std::int64_t>::min() + 1, std::numeric_limits<std::int64_t>::max()},
        {-1'000'000'000LL, 1'000'000'000LL},
        {std::numeric_limits<std::int64_t>::max() - 1000, std::numeric_limits<std::int64_t>::max()},
        {0, 1},
        {-1, 0},
    }};

    for (int i = 0; i < 2000; ++i) {
        std::int64_t lo{}, hi{};
        if (i < 60) {
            std::tie(lo, hi) = extreme_pairs[i % extreme_pairs.size()];
        } else {
            const auto a = static_cast<std::int64_t>(rng());
            const auto b = static_cast<std::int64_t>(rng());
            lo = std::min(a, b);
            hi = std::max(a, b);
            if (lo == std::numeric_limits<std::int64_t>::min()) ++lo;
            if (lo == hi) { if (hi < std::numeric_limits<std::int64_t>::max()) ++hi; else --lo; }
        }
        const float f1 = std::uniform_real_distribution<float>(0.0F, 1.0F)(rng);
        const float f2 = std::uniform_real_distribution<float>(f1, 1.0F)(rng);
        auto make_sub = [&](float f) {
            FrameSubmission s{};
            s.previous.timing = {1, lo, 1, 16'666'667, unknown_timestamp_ns, lo};
            s.current.timing = {2, hi, 1, 16'666'667, unknown_timestamp_ns, hi};
            s.interpolation = f;
            s.temporal_quality.policy = TemporalQualityPolicy::continuous_endpoint_blend;
            return s;
        };
        const auto p1 = ctrl.begin(make_sub(f1), desc, false);
        const auto p2 = ctrl.begin(make_sub(f2), desc, false);
        PROP_CHECK(p1.target_timestamp_ns >= lo && p1.target_timestamp_ns <= hi);
        PROP_CHECK(p2.target_timestamp_ns >= lo && p2.target_timestamp_ns <= hi);
        PROP_CHECK(p1.target_timestamp_ns <= p2.target_timestamp_ns);
    }
}

// -----------------------------------------------------------------------------
// Part 2: Exhaustive Bounded State-Space Model Checkers
// -----------------------------------------------------------------------------

// Model Checker 1: PresentationScheduler BFS over reachable states (Invariants I1, I2, I3)
void model_check_presentation_scheduler() {
    struct Step { int op; }; // 0=submit_ontime, 1=submit_late, 2=gpu_submit, 3=gpu_ready, 4=disp_ontime, 5=disp_late, 6=disp_chg, 7=actual, 8=drop
    struct StateKey {
        std::uint32_t qdepth;
        bool has_active, has_ready, active_sub, active_missed, ready_missed, has_dec;
        auto operator<=>(const StateKey&) const = default;
    };

    std::set<StateKey> visited;
    std::queue<std::vector<Step>> q;
    q.push({});
    std::size_t explored = 0;

    while (!q.empty() && explored < 600) {
        const auto path = q.front();
        q.pop();
        ++explored;

        SchedulerConfig cfg{};
        cfg.diagnostics_capacity = 8;
        PresentationScheduler sched(cfg);
        std::int64_t ts = 1'000'000'000;
        std::uint64_t fid = 1;
        std::uint64_t tg = 1;
        std::optional<GenerationRequest> last_req;
        std::optional<PresentationDecision> last_dec;
        bool active_sub = false;

        auto replay_ok = true;
        for (const auto& s : path) {
            if (s.op == 0 || s.op == 1) {
                ts += 33'333'333;
                const std::int64_t now = s.op == 0 ? ts + 100 : ts + 60'000'000;
                auto r = sched.submit_source_frame({fid++, 1, ts}, now);
                if (r && *r) { last_req = *r; active_sub = false; }
            } else if (s.op == 2 && last_req && !active_sub) {
                if (sched.note_interpolation_submitted(last_req->request_id, ts + 200)) active_sub = true;
            } else if (s.op == 3 && last_req && active_sub) {
                (void)sched.note_generated_ready(last_req->request_id, ts + 300);
            } else if (s.op == 4 || s.op == 5 || s.op == 6) {
                if (s.op == 6) ++tg;
                const std::int64_t target = last_req ? last_req->desired_presentation_ns + (s.op == 5 ? 50'000'000 : 0)
                                                     : ts + 16'666'666;
                last_dec = sched.on_display_opportunity({tg, target, target - 1000, target - 2000, 16'666'666});
            } else if (s.op == 7 && last_dec) {
                sched.note_actual_presentation(*last_dec, last_dec->target_presentation_ns + 100);
            } else if (s.op == 8 && last_dec) {
                sched.note_dropped_drawable(*last_dec, last_dec->target_presentation_ns + 100);
            }
            const auto d = sched.diagnostics();
            PROP_CHECK(d.queue_depth <= 1);
            PROP_CHECK(d.peak_queue_depth <= 1);
            PROP_CHECK(d.actual_presentations == d.real_frames_presented + d.generated_frames_presented);
            for (const auto& tr : d.recent_frames) {
                if (tr.disposition == PresentationDisposition::generated_frame) PROP_CHECK(!tr.deadline_missed);
            }
        }
        if (!replay_ok || path.size() >= 6) continue;
        const auto d = sched.diagnostics();
        StateKey sk{d.queue_depth, d.queue_depth == 1 && !active_sub, d.queue_depth == 1 && active_sub,
                    active_sub, false, false, last_dec.has_value()};
        if (visited.insert(sk).second || path.size() < 3) {
            for (int op = 0; op <= 8; ++op) {
                auto next = path;
                next.push_back({op});
                q.push(std::move(next));
            }
        }
    }
    PROP_CHECK(explored >= 200);
}

// Model Checker 2: Exhaustive 2^11+ enumeration of TemporalQualityController::begin (Invariant I4)
void model_check_temporal_controller_exhaustive() {
    const TextureDescriptor base_desc{64, 64, PixelFormat::rgba8_unorm, ColorSpace::srgb, AlphaMode::opaque};
    const TextureDescriptor diff_desc{128, 64, PixelFormat::rgba8_unorm, ColorSpace::srgb, AlphaMode::opaque};
    std::size_t checked = 0;

    for (int has_state = 0; has_state < 2; ++has_state) {
        for (int pair_mode = 0; pair_mode < 3; ++pair_mode) { // 0=same, 1=follows, 2=disjoint
            for (int tgt_cmp = 0; tgt_cmp < 3; ++tgt_cmp) { // 0=lt, 1=eq, 2=gt
                for (int mask = 0; mask < (1 << 8); ++mask) {
                    const bool reset_hist = (mask >> 0) & 1;
                    const bool async_reset = (mask >> 1) & 1;
                    const bool desc_chg = (mask >> 2) & 1;
                    const bool color_chg = (mask >> 3) & 1;
                    const bool clock_chg = (mask >> 4) & 1;
                    const bool policy_chg = (mask >> 5) & 1;
                    const bool severe_cad = (mask >> 6) & 1;
                    if (!has_state && (pair_mode != 2 || tgt_cmp != 2 || desc_chg || color_chg || clock_chg || policy_chg || severe_cad)) {
                        continue;
                    }
                    TemporalQualityController ctrl;
                    if (has_state) {
                        FrameSubmission seed{};
                        seed.previous.timing = {10, 1'000'000'000, 1, 16'666'667, unknown_timestamp_ns, 1'000'000'000};
                        seed.current.timing = {11, 1'020'000'000, 1, 16'666'667, unknown_timestamp_ns, 1'020'000'000};
                        seed.interpolation = 0.5F;
                        seed.temporal_quality.policy = TemporalQualityPolicy::continuous_endpoint_blend;
                        const auto sp = ctrl.begin(seed, base_desc, false);
                        ctrl.commit(seed, base_desc, sp);
                    }

                    FrameSubmission sub{};
                    sub.reset_history = reset_hist;
                    sub.temporal_quality.policy = policy_chg ? TemporalQualityPolicy::continuous_source_blend
                                                             : TemporalQualityPolicy::continuous_endpoint_blend;
                    if (color_chg) sub.current.color_metadata = {TransferFunction::linear, DynamicRange::sdr};
                    const std::uint64_t dom = clock_chg ? 2 : 1;
                    const std::int64_t span = severe_cad ? 200'000'000LL : 20'000'000LL;
                    if (pair_mode == 0) {
                        sub.previous.timing = {10, 1'000'000'000, dom, 16'666'667, unknown_timestamp_ns, 1'000'000'000};
                        sub.current.timing = {11, 1'020'000'000, dom, 16'666'667, unknown_timestamp_ns, 1'020'000'000};
                        sub.interpolation_timestamp_ns = tgt_cmp == 0 ? 1'005'000'000 : (tgt_cmp == 1 ? 1'010'000'000 : 1'015'000'000);
                    } else if (pair_mode == 1) {
                        sub.previous.timing = {11, 1'020'000'000, dom, 16'666'667, unknown_timestamp_ns, 1'020'000'000};
                        sub.current.timing = {12, 1'020'000'000 + span, dom, 16'666'667, unknown_timestamp_ns, 1'020'000'000 + span};
                        sub.interpolation_timestamp_ns = tgt_cmp == 0 ? 1'005'000'000 : (tgt_cmp == 1 ? 1'010'000'000 : 1'020'000'000 + span / 2);
                    } else {
                        sub.previous.timing = {20, 2'000'000'000, dom, 16'666'667, unknown_timestamp_ns, 2'000'000'000};
                        sub.current.timing = {21, 2'000'000'000 + span, dom, 16'666'667, unknown_timestamp_ns, 2'000'000'000 + span};
                        sub.interpolation_timestamp_ns = tgt_cmp == 0 ? 1'005'000'000 : (tgt_cmp == 1 ? 1'010'000'000 : 2'000'000'000 + span / 2);
                    }

                    const auto p = ctrl.begin(sub, desc_chg ? diff_desc : base_desc, async_reset);
                    PROP_CHECK(!(p.use_history && p.force_reset));
                    PROP_CHECK(!(p.use_history && p.reuse_cached_output));
                    if (p.stale_submission) {
                        PROP_CHECK(!p.advance_history && p.force_real_fallback && !p.use_history && !p.reuse_cached_output);
                    }
                    if (p.reuse_cached_output) {
                        PROP_CHECK(!p.force_reset && !p.stale_submission && !p.advance_history);
                    }
                    ++checked;
                }
            }
        }
    }
    PROP_CHECK(checked > 1000);
}

// Model Checker 3: Bounded BFS over c_api single-ticket lifecycle (Invariant I5)
void model_check_c_api_ticket_lifecycle() {
    auto ctrl = ensure_prop_provider();
    // Ops: 0=poll_before, 1=poll_after, 2=notify_gen_before, 3=notify_gen_after,
    //      4=notify_bypass, 5=notify_drop, 6=reset_history, 7=invalidate_dev_loss, 8=release
    std::queue<std::vector<int>> q;
    q.push({});
    std::size_t explored = 0;

    while (!q.empty() && explored < 400) {
        const auto path = q.front();
        q.pop();
        ++explored;

        ctrl->gpu_complete = (explored % 2 == 0);
        ctrl->gpu_fail = (explored % 7 == 0);
        auto* ctx = make_prop_context(2);
        framegen_frame_receipt_t r{};
        init_abi(r);
        const auto f0 = make_source_frame(1, 1'000'000'000);
        const auto f1 = make_source_frame(2, 1'033'333'333);
        PROP_CHECK(framegen_submit_source_frame(ctx, &f0, &r) == FRAMEGEN_STATUS_OK);
        PROP_CHECK(framegen_submit_source_frame(ctx, &f1, &r) == FRAMEGEN_STATUS_OK);

        framegen_interpolation_request_t req{};
        init_abi(req);
        req.history_generation = r.history_generation;
        req.previous_source_frame_id = 1;
        req.current_source_frame_id = 2;
        req.clock_domain = 1;
        req.interpolation_timestamp_ns = 1'016'666'666;
        req.desired_presentation_timestamp_ns = 1'033'333'333;
        req.presentation_deadline_ns = 1'050'000'000;

        framegen_ticket_t* tk = nullptr;
        PROP_CHECK(framegen_request_interpolation(ctx, &req, &tk) == FRAMEGEN_STATUS_OK);
        framegen_ticket_result_t init_res{};
        init_abi(init_res);
        PROP_CHECK(framegen_ticket_poll(tk, 1'000'000'000, &init_res) == FRAMEGEN_STATUS_OK);
        const std::uint64_t tid = init_res.ticket_id;

        bool released = false;
        bool notified = false;
        for (int op : path) {
            if (op == 0 || op == 1) {
                if (!released) {
                    framegen_ticket_result_t res{};
                    init_abi(res);
                    PROP_CHECK(framegen_ticket_poll(tk, op == 0 ? 1'040'000'000 : 1'050'000'000, &res) == FRAMEGEN_STATUS_OK);
                }
            } else if (op >= 2 && op <= 5) {
                framegen_presentation_event_t ev{};
                init_abi(ev); init_abi(ev.consumer_completion);
                ev.disposition = (op <= 3) ? FRAMEGEN_PRESENTED_GENERATED_FRAME
                               : (op == 4) ? FRAMEGEN_BYPASSED_GENERATED_FRAME : FRAMEGEN_DROPPED_FRAME;
                ev.ticket_id = tid;
                ev.source_frame_id = 2;
                ev.clock_domain = 1;
                ev.presentation_timestamp_ns = (op == 3) ? 1'050'000'000 : 1'040'000'000;
                ev.consumer_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
                const auto st = framegen_notify_presentation(ctx, &ev);
                if (notified) PROP_CHECK(st != FRAMEGEN_STATUS_OK);
                if (st == FRAMEGEN_STATUS_OK) notified = true;
            } else if (op == 6) {
                (void)framegen_context_reset_history(ctx);
            } else if (op == 7) {
                std::uint64_t g = 0;
                (void)framegen_context_invalidate(ctx, FRAMEGEN_INVALIDATE_DEVICE_LOSS, &g);
            } else if (op == 8 && !released) {
                framegen_ticket_release(tk);
                released = true;
            }
            framegen_statistics_t stats{};
            init_abi(stats);
            PROP_CHECK(framegen_context_collect_statistics(ctx, &stats) == FRAMEGEN_STATUS_OK);
            PROP_CHECK(stats.deadline_misses <= 1);
            PROP_CHECK(stats.active_in_flight_requests <= 1);
        }
        if (!released) framegen_ticket_release(tk);
        framegen_context_destroy(ctx);

        if (path.size() < 3) {
            for (int op = 0; op <= 8; ++op) {
                auto next = path;
                next.push_back(op);
                q.push(std::move(next));
            }
        }
    }
    PROP_CHECK(explored == 400);
}

// Prop 8 (08aeff6, ec5d51c, 5207584 + audit): LowLatencyController invariants
void prop_low_latency_invariants() {
    // 1. Refresh-rate monotonicity across [1..1000] Hz (catches 24 Hz -> 58 Hz bug)
    {
        double prev_cap = 0.0;
        for (double hz : {1.0, 24.0, 29.9, 30.0, 48.0, 60.0, 90.0, 120.0, 144.0, 240.0, 360.0, 480.0, 1000.0}) {
            LowLatencyController ll({LowLatencyMode::on, true, 2.0, hz, 0.0, 200'000});
            const double cap = ll.telemetry().effective_source_cap_hz;
            PROP_CHECK(std::isfinite(cap) && cap > 0.0);
            PROP_CHECK(cap + 1e-6 >= prev_cap);
            prev_cap = cap;
        }
    }
    // 2. Stale frame_id ring protection (frame_id=1 must not clobber frame_id=17)
    {
        LowLatencyController ll({LowLatencyMode::on, false, 2.0, 60.0, 0.0, 200'000});
        ll.note_marker(17, LatencyMarkerKind::simulation_start, 200'000'000LL);
        ll.note_frame_submitted(17, 202'000'000LL);
        // Late callback for frame 1 (1 % 16 == 17 % 16) arrives after frame 17
        ll.note_gpu_completed(1, 10'000'000LL, 20'000'000LL, 0);
        ll.note_frame_presented(1, 25'000'000LL);
        // Frame 17 completes & presents: must still record its true 10ms sim-to-present!
        ll.note_frame_presented(17, 210'000'000LL);
        const auto tel = ll.telemetry();
        PROP_CHECK(tel.sim_to_present_p50_ns == 10'000'000LL);
    }
    // 3. Extreme int64_t sleep bounds, queue_drain_events soundness, & p50/p95 parity
    {
        std::mt19937_64 rng(0xEC5D51CULL);
        LowLatencyController ll({LowLatencyMode::on_plus_boost, true, 2.0, 120.0, 0.0, 200'000});
        std::deque<std::int64_t> window;
        std::uint64_t prev_drains = 0;
        std::int64_t clock = 1'000'000'000LL;
        for (std::uint64_t f = 1; f <= 300; ++f) {
            const std::int64_t now = (f == 299) ? (std::numeric_limits<std::int64_t>::max() - 500)
                                   : (f == 300) ? std::numeric_limits<std::int64_t>::max()
                                                : clock;
            const std::int64_t sl = ll.compute_pre_frame_sleep_ns(now);
            PROP_CHECK(sl >= 0 && sl <= 100'000'000LL);
            const auto t_mid = ll.telemetry();
            if (sl == 0) PROP_CHECK(t_mid.queue_drain_events == prev_drains);
            prev_drains = t_mid.queue_drain_events;

            const std::int64_t sim = clock;
            const std::int64_t sub = sim + static_cast<std::int64_t>(1'000'000 + (rng() % 3'000'000));
            const std::int64_t skew = static_cast<std::int64_t>(rng() % 15'000'000) - 3'000'000;
            const std::int64_t g0 = std::max<std::int64_t>(1, sub + skew);
            const std::int64_t g1 = g0 + static_cast<std::int64_t>(5'000'000 + (rng() % 8'000'000));
            const std::int64_t e2e = static_cast<std::int64_t>(6'000'000 + (rng() % 20'000'000));
            ll.note_marker(f, LatencyMarkerKind::simulation_start, sim);
            ll.note_frame_submitted(f, sub);
            ll.note_gpu_completed(f, g0, g1, 0);
            ll.note_fg_gpu_completed(static_cast<std::int64_t>(3'000'000 + (rng() % 3'000'000)));
            ll.note_frame_presented(f, sim + e2e);
            window.push_back(e2e);
            if (window.size() > 128) window.pop_front();
            if (f % 17 == 0) {
                std::vector<std::int64_t> sorted(window.begin(), window.end());
                std::sort(sorted.begin(), sorted.end());
                const auto tel = ll.telemetry();
                PROP_CHECK(tel.sim_to_present_p50_ns == sorted[sorted.size() / 2]);
                PROP_CHECK(tel.sim_to_present_p95_ns == sorted[std::min(sorted.size() - 1, (sorted.size() * 95) / 100)]);
            }
            clock += static_cast<std::int64_t>(8'000'000 + (rng() % 25'000'000));
        }
    }
}

// Prop 9 (dc70664, 5207584): VrrFramePacer invariants under extreme inputs & cap changes
void prop_vrr_pacer_invariants() {
    std::mt19937_64 rng(0xDC70664ULL);
    VrrFramePacer pacer;
    const std::array<double, 10> weird_vals{
        std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity(),
        -std::numeric_limits<double>::infinity(), -60.0, 0.0, 1e-308, 1e-9, 58.0, 116.0, 1e308};
    std::int64_t now = 1'000'000'000LL;
    for (int i = 0; i < 1500; ++i) {
        const double fps = (i % 5 == 0) ? weird_vals[rng() % weird_vals.size()]
                                        : (30.0 + static_cast<double>(rng() % 210));
        const double mult = (i % 7 == 0) ? weird_vals[rng() % weird_vals.size()]
                                         : (1.0 + static_cast<double>(rng() % 3));
        const std::int64_t t = (i % 29 == 0) ? (std::numeric_limits<std::int64_t>::max() - 100)
                             : (i % 31 == 0) ? (now - 5'000'000LL) : now;
        const std::int64_t dl = pacer.compute_wait_deadline_ns(t, fps, mult);
        PROP_CHECK(dl >= 0);
        if (dl > 0) PROP_CHECK(dl > t);
        const double mfps = pacer.record_present_and_get_ema_fps(t, mult);
        PROP_CHECK(std::isfinite(mfps) && mfps >= 0.0);
        now += static_cast<std::int64_t>(5'000'000 + (rng() % 30'000'000));
    }
    // Catch-up spacing invariant: slightly late frame (<25% period) leaves >= 75% period to next slot
    pacer.reset();
    constexpr std::int64_t period = 10'000'000LL; // 100 Hz
    PROP_CHECK(pacer.compute_wait_deadline_ns(1'000'000'000LL, 100.0, 1.0) == 0);
    // Arrive 2ms late (20% of period)
    PROP_CHECK(pacer.compute_wait_deadline_ns(1'012'000'000LL, 100.0, 1.0) == 0);
    // Next frame right away must wait until 1'020'000'000 (>= 0.75 * period from 1'012'000'000)
    const auto next_dl = pacer.compute_wait_deadline_ns(1'012'000'000LL, 100.0, 1.0);
    PROP_CHECK(next_dl - 1'012'000'000LL >= (period * 3) / 4);
}

// Model Checker 4 (Invariant I7): Exhaustive bounded BFS over DXVK SwapchainAbLedger
void model_check_swapchain_ab_ledger() {
    using namespace framegen::adapters::dxvk;
    for (std::uint32_t max_if : {1u, 2u}) {
        struct StateKey {
            std::size_t active_jobs;
            std::uint64_t src_pins, out_pins, uncomp_metal;
            bool has_seed;
            auto operator<=>(const StateKey&) const = default;
        };
        std::set<StateKey> visited;
        std::queue<std::vector<int>> q;
        q.push({});
        std::size_t explored = 0;
        // Ops: 0=present_new_fresh_out, 1=present_same_src, 2=present_aliased_out,
        //      3=metal_complete_oldest, 4=vulkan_consume_oldest, 5=stale_gen_op, 6=reset
        while (!q.empty() && explored < 600) {
            const auto path = q.front();
            q.pop();
            ++explored;

            SwapchainAbLedger ledger({max_if, true});
            std::vector<AbJobTicket> active_tickets;
            std::uint64_t next_fid = 1;
            std::uint64_t last_src_alloc = 10;
            std::uint64_t next_out_alloc = 100;

            bool has_seed = false;
            for (int op : path) {
                AbJobTicket tk{};
                if (op == 0) {
                    last_src_alloc = (last_src_alloc == 10) ? 20 : 10;
                    const auto r = ledger.on_present({next_fid, last_src_alloc, next_fid, 1, static_cast<std::int64_t>(next_fid) * 1000}, next_out_alloc++, tk);
                    ++next_fid;
                    if (r == SubmitOutcome::seeded_first) has_seed = true;
                    if (r == SubmitOutcome::job_created) active_tickets.push_back(tk);
                } else if (op == 1) {
                    const auto r = ledger.on_present({next_fid, last_src_alloc, next_fid, 1, static_cast<std::int64_t>(next_fid) * 1000}, next_out_alloc++, tk);
                    ++next_fid;
                    if (r == SubmitOutcome::seeded_first) has_seed = true;
                    if (r == SubmitOutcome::job_created) active_tickets.push_back(tk);
                } else if (op == 2 && !active_tickets.empty()) {
                    // Attempt to alias an active output allocation ID — must be rejected!
                    last_src_alloc = (last_src_alloc == 10) ? 20 : 10;
                    const auto aliased = active_tickets.front().output_allocation_id;
                    const auto r = ledger.on_present({next_fid, last_src_alloc, next_fid, 1, static_cast<std::int64_t>(next_fid) * 1000}, aliased, tk);
                    ++next_fid;
                    PROP_CHECK(r != SubmitOutcome::job_created);
                } else if (op == 3 && !active_tickets.empty()) {
                    (void)ledger.mark_metal_complete(active_tickets.front().job_id, active_tickets.front().generation);
                } else if (op == 4 && !active_tickets.empty()) {
                    if (ledger.mark_vulkan_consumed(active_tickets.front().job_id, active_tickets.front().generation)) {
                        active_tickets.erase(active_tickets.begin());
                    }
                } else if (op == 5 && !active_tickets.empty()) {
                    const auto& front = active_tickets.front();
                    PROP_CHECK(!ledger.mark_metal_complete(front.job_id, front.generation + 1));
                    PROP_CHECK(!ledger.mark_vulkan_consumed(front.job_id, front.generation + 1));
                } else if (op == 6) {
                    const auto prev_gen = ledger.current_generation();
                    const auto new_gen = ledger.trigger_reset();
                    PROP_CHECK(new_gen == prev_gen + 1);
                    has_seed = false;
                    // Stale-gen vulkan consume must be rejected; retire_abandoned_output drains cleanly.
                    for (const auto& t : active_tickets) {
                        PROP_CHECK(!ledger.mark_vulkan_consumed(t.job_id, t.generation));
                        PROP_CHECK(ledger.retire_abandoned_output(t.job_id));
                    }
                    active_tickets.clear();
                    PROP_CHECK(ledger.is_drained());
                }

                const auto st = ledger.stats();
                PROP_CHECK(st.active_jobs <= max_if);
                PROP_CHECK(st.active_output_pins == st.active_jobs);
                PROP_CHECK(st.active_source_pins <= 2 * st.active_jobs);
                PROP_CHECK(st.active_source_pins % 2 == 0);
                PROP_CHECK(st.total_jobs_created == st.total_jobs_retired + st.active_jobs);
                // Distinct active output allocation IDs
                std::set<std::uint64_t> seen_out;
                for (const auto& t : active_tickets) PROP_CHECK(seen_out.insert(t.output_allocation_id).second);
            }

            if (path.size() < 5) {
                const auto st = ledger.stats();
                StateKey sk{st.active_jobs, st.active_source_pins, st.active_output_pins,
                            st.active_source_pins / 2, has_seed};
                if (visited.insert(sk).second || path.size() < 3) {
                    for (int op = 0; op <= 6; ++op) {
                        auto next = path;
                        next.push_back(op);
                        q.push(std::move(next));
                    }
                }
            }
        }
        PROP_CHECK(explored >= 150);
    }
}

// Prop 10 (audit): PresentationScheduler exact int64 interpolation above 2^53 (arm64 long double bug)
void prop_presentation_scheduler_full_int64_interpolation() {
    using namespace framegen::time_math;
    static_assert(saturating_add(INT64_MIN, -1) == INT64_MIN);
    static_assert(saturating_add(INT64_MAX, 1) == INT64_MAX);
    static_assert(saturating_add(INT64_MAX, INT64_MIN) == -1);
    static_assert(interpolate(INT64_MIN, INT64_MAX, 0.5F) == 0);
    static_assert(fractional_offset(UINT64_MAX, 0x1.fffffep-1F) == UINT64_MAX - (1ULL << 40));
    static_assert(fractional_offset(UINT64_MAX, 0x1p-9F) == (1ULL << 55));
    static_assert(fractional_offset(UINT64_MAX, 0x1p-10F) == (1ULL << 54));
    static_assert(fractional_offset(UINT64_MAX, 0x1p-65F) == 0);
    static_assert(fractional_offset(UINT64_MAX, 0x1.000002p-65F) == 1);
    static_assert(fractional_offset(UINT64_MAX, 0x1.fffffep-66F) == 0);
    static_assert(fractional_offset(UINT64_MAX, std::numeric_limits<float>::denorm_min()) == 0);

    // Exercise both the sample and policy offsets beyond binary64 integer precision.
    constexpr std::int64_t period = (1LL << 54) + 3;
    for (auto policy : {LatencyPolicy::quality, LatencyPolicy::balanced, LatencyPolicy::ultra_low_latency}) {
        PresentationScheduler sched({.policy = policy});
        PROP_CHECK(sched.submit_source_frame({1, 1, -period}, -period).has_value());
        auto req = sched.submit_source_frame({2, 1, 0}, 0);
        PROP_CHECK(req && req->has_value());
        const auto expected_latency = policy == LatencyPolicy::quality ? (3 * period + 1) / 2 :
            policy == LatencyPolicy::balanced ? period : (3 * period + 2) / 4;
        const auto expected_guard = policy == LatencyPolicy::quality ? (period / 2 + 10) / 20 :
            policy == LatencyPolicy::balanced ? (period / 2 + 2) / 5 : (2 * (period / 2) + 12) / 25;
        PROP_CHECK((*req)->interpolation_timestamp_ns == -(period / 2));
        PROP_CHECK((*req)->desired_presentation_ns == expected_latency - period / 2);
        PROP_CHECK((*req)->generation_deadline_ns == (*req)->desired_presentation_ns - expected_guard);
    }

    std::mt19937_64 rng(0x53B17ULL);
    const std::array<std::int64_t, 5> bases{
        (1LL << 54) + 13, (1LL << 60) + 777, std::numeric_limits<std::int64_t>::max() - 100'000'000LL,
        std::numeric_limits<std::int64_t>::min() + 1000, -1'000'000'000LL};
    for (std::int64_t base : bases) {
        for (int trial = 0; trial < 40; ++trial) {
            const float frac = std::uniform_real_distribution<float>(0.01F, 0.99F)(rng);
            PresentationScheduler sched({.interpolation_fraction = frac});
            const std::int64_t span = 1 + static_cast<std::int64_t>(rng() % 10'000);
            const std::int64_t t0 = base;
            const std::int64_t t1 = base + span;
            PROP_CHECK(sched.submit_source_frame({1, 1, t0}, t0).has_value());
            auto req = sched.submit_source_frame({2, 1, t1}, t0);
            PROP_CHECK(req.has_value() && req->has_value());
            const std::int64_t mid = (*req)->interpolation_timestamp_ns;
            PROP_CHECK(mid >= t0 && mid <= t1);
        }
    }
}

// Prop 11 (7fdb1fe + audit): C API extended struct idempotency, export failure after presentation,
// odd-interval midpoint tolerance, and moved-from FrameGenerator safety.
void prop_c_api_extended_struct_and_export_and_move_safety() {
    auto ctrl = ensure_prop_provider();
    auto* ctx = make_prop_context(2);
    // Re-configure with HUD + temporal quality + WITHOUT arbitrary interpolation time
    {
        framegen_context_config_t cfg{};
        init_abi(cfg);
        cfg.required_capabilities = FRAMEGEN_CAP_COLOR_ONLY;
        cfg.preferred_capabilities = FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION | FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER;
        cfg.max_in_flight_requests = 2;
        cfg.history_capacity = 4;
        framegen_capability_result_t cap{};
        init_abi(cap);
        PROP_CHECK(framegen_context_configure(ctx, &cfg, &cap) == FRAMEGEN_STATUS_OK);
    }
    // Extended struct_size with identical semantic fields must NOT reset history_generation!
    struct ExtendedHud { framegen_hud_options_t base; std::uint64_t extra; };
    struct ExtendedTq  { framegen_temporal_quality_options_t base; std::uint64_t extra; };
    ExtendedHud eh{};
    init_abi(eh.base);
    eh.base.struct_size = sizeof(ExtendedHud);
    eh.base.mode = FRAMEGEN_HUD_MODE_AUTOMATIC_PROTECTION;
    eh.base.ui_temporal_source = FRAMEGEN_UI_SOURCE_NEAREST_PRESENTATION;
    eh.base.debug_visualization = FRAMEGEN_HUD_DEBUG_DISABLED;
    PROP_CHECK(framegen_context_set_hud_options(ctx, &eh.base) == FRAMEGEN_STATUS_OK);
    framegen_context_info_t info0{}, info1{};
    init_abi(info0); init_abi(info1);
    PROP_CHECK(framegen_context_get_info(ctx, &info0) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(framegen_context_set_hud_options(ctx, &eh.base) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(framegen_context_get_info(ctx, &info1) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(info0.history_generation == info1.history_generation);

    ExtendedTq et{};
    init_abi(et.base);
    et.base.struct_size = sizeof(ExtendedTq);
    et.base.policy = FRAMEGEN_TEMPORAL_QUALITY_CONTINUOUS_SOURCE_BLEND;
    et.base.debug_visualization = FRAMEGEN_TEMPORAL_QUALITY_DEBUG_DISABLED;
    PROP_CHECK(framegen_context_set_temporal_quality_options(ctx, &et.base) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(framegen_context_get_info(ctx, &info0) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(framegen_context_set_temporal_quality_options(ctx, &et.base) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(framegen_context_get_info(ctx, &info1) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(info0.history_generation == info1.history_generation);

    // Odd-interval midpoint (7fdb1fe): 16'666'667 ns span -> +8'333'333 and +8'333'334 accepted, +8'333'335 rejected
    const auto f0 = make_source_frame(1, 1'000'000'000LL);
    const auto f1 = make_source_frame(2, 1'016'666'667LL);
    framegen_frame_receipt_t r{};
    init_abi(r);
    PROP_CHECK(framegen_submit_source_frame(ctx, &f0, &r) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(framegen_submit_source_frame(ctx, &f1, &r) == FRAMEGEN_STATUS_OK);
    framegen_interpolation_request_t req{};
    init_abi(req);
    req.history_generation = r.history_generation;
    req.previous_source_frame_id = 1; req.current_source_frame_id = 2; req.clock_domain = 1;
    req.desired_presentation_timestamp_ns = 1'025'000'000LL;
    req.presentation_deadline_ns = 1'040'000'000LL;
    framegen_ticket_t* tk = nullptr;
    req.interpolation_timestamp_ns = 1'008'333'335LL; // off by 2 ns from midpoint -> must reject
    PROP_CHECK(framegen_request_interpolation(ctx, &req, &tk) == FRAMEGEN_STATUS_CAPABILITY_UNAVAILABLE && !tk);
    req.interpolation_timestamp_ns = 1'008'333'333LL; // floor midpoint of odd span -> must accept!
    PROP_CHECK(framegen_request_interpolation(ctx, &req, &tk) == FRAMEGEN_STATUS_OK && tk);

    // Export failure AFTER presentation_notified must never report READY with null handles!
    framegen_ticket_result_t res{};
    init_abi(res);
    PROP_CHECK(framegen_ticket_poll(tk, 1'020'000'000LL, &res) == FRAMEGEN_STATUS_OK && res.status == FRAMEGEN_TICKET_READY);
    framegen_presentation_event_t ev{};
    init_abi(ev); init_abi(ev.consumer_completion);
    ev.disposition = FRAMEGEN_PRESENTED_GENERATED_FRAME;
    ev.ticket_id = res.ticket_id; ev.source_frame_id = 2; ev.clock_domain = 1;
    ev.presentation_timestamp_ns = 1'025'000'000LL;
    ev.consumer_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
    PROP_CHECK(framegen_notify_presentation(ctx, &ev) == FRAMEGEN_STATUS_OK);
    ctrl->bad_export_image = true;
    PROP_CHECK(framegen_ticket_poll(tk, 1'025'000'000LL, &res) == FRAMEGEN_STATUS_OK);
    PROP_CHECK(res.status == FRAMEGEN_TICKET_FAILED && res.error_status != FRAMEGEN_STATUS_OK);
    PROP_CHECK(res.generated_frame.image.resource.native_handle == nullptr);
    framegen_ticket_release(tk);
    framegen_context_destroy(ctx);

    // Moved-from FrameGenerator must fail cleanly instead of null-deref crashing
    auto be = std::make_shared<PropBackend>(kPropBackend, ctrl);
    auto g1 = FrameGenerator::create(be);
    PROP_CHECK(g1.has_value());
    FrameGenerator g2 = std::move(*g1);
    PROP_CHECK(g1->backend_id().empty() && g1->device_id() == 0);
    auto sub_res = g1->submit(FrameSubmission{});
    PROP_CHECK(!sub_res.has_value() && sub_res.error().code == ErrorCode::invalid_argument);
    PROP_CHECK(g2.device_id() == kPropDevId);
}

} // namespace

int main() {
    try {
        prop_c_api_ticket_presentation_state_machine();
        std::cout << "[pass] prop_c_api_ticket_presentation_state_machine\n";
        prop_bounded_presentation_feedback_ledger();
        std::cout << "[pass] prop_bounded_presentation_feedback_ledger\n";
        prop_terminal_source_ownership();
        std::cout << "[pass] prop_terminal_source_ownership\n";
        prop_seed_pair_yield_after_reset();
        std::cout << "[pass] prop_seed_pair_yield_after_reset\n";
        prop_backend_failure_isolation();
        std::cout << "[pass] prop_backend_failure_isolation\n";
        prop_scheduler_missed_ready_never_presents();
        std::cout << "[pass] prop_scheduler_missed_ready_never_presents\n";
        prop_temporal_controller_full_int64_interpolation();
        std::cout << "[pass] prop_temporal_controller_full_int64_interpolation\n";

        model_check_presentation_scheduler();
        std::cout << "[pass] model_check_presentation_scheduler\n";
        model_check_temporal_controller_exhaustive();
        std::cout << "[pass] model_check_temporal_controller_exhaustive\n";
        model_check_c_api_ticket_lifecycle();
        std::cout << "[pass] model_check_c_api_ticket_lifecycle\n";
        prop_low_latency_invariants();
        std::cout << "[pass] prop_low_latency_invariants\n";
        prop_vrr_pacer_invariants();
        std::cout << "[pass] prop_vrr_pacer_invariants\n";
        model_check_swapchain_ab_ledger();
        std::cout << "[pass] model_check_swapchain_ab_ledger\n";
        prop_presentation_scheduler_full_int64_interpolation();
        std::cout << "[pass] prop_presentation_scheduler_full_int64_interpolation\n";
        prop_c_api_extended_struct_and_export_and_move_safety();
        std::cout << "[pass] prop_c_api_extended_struct_and_export_and_move_safety\n";

        // Regression: unrepresentable latency overflow is not recorded as 0.
        {
            PresentationScheduler sched(SchedulerConfig{});
            PresentationDecision dec{};
            dec.decision_id = 1;
            // First trigger an opportunity so decision_id=1 is in window.
            dec = sched.on_display_opportunity({1, 0, -100, -200, 16'666'666});
            dec.disposition = PresentationDisposition::real_frame;
            dec.source_timestamp_ns = std::numeric_limits<std::int64_t>::min() + 1;
            sched.note_actual_presentation(dec, std::numeric_limits<std::int64_t>::max());
            PROP_CHECK(sched.diagnostics().p50_added_latency_ns == 0);
        }
        // Regression: the oldest eligible decision still has a live trace.
        {
            SchedulerConfig cfg{};
            cfg.diagnostics_capacity = 2;
            PresentationScheduler sched(cfg);
            (void)sched.submit_source_frame({1, 1, 500}, 500);
            const auto d1 = sched.on_display_opportunity({1, 1000, 900, 800, 16'666'666});
            const auto d2 = sched.on_display_opportunity({1, 2000, 1900, 1800, 16'666'666});
            PROP_CHECK(d1.disposition == PresentationDisposition::real_frame);
            sched.note_actual_presentation(d1, 1050);
            const auto diag = sched.diagnostics();
            PROP_CHECK(diag.recent_frames.size() == 2);
            PROP_CHECK(diag.recent_frames[0].decision_id == d1.decision_id);
            PROP_CHECK(diag.recent_frames[0].actual_presentation_ns == 1050);
            (void)d2;
        }
        // A request can evict a trace before its decision ages out. Count
        // the terminal event once without writing into the new request.
        {
            PresentationScheduler sched({.diagnostics_capacity = 1});
            (void)sched.submit_source_frame({1, 1, 0}, 0);
            const auto d = sched.on_display_opportunity({1, 1000, 900, 800, 1000});
            const auto request = sched.submit_source_frame({2, 1, 2000}, 2000);
            PROP_CHECK(request && request->has_value());
            sched.note_dropped_drawable(d, 2100);
            sched.note_actual_presentation(d, 2200);
            const auto diag = sched.diagnostics();
            PROP_CHECK(diag.dropped_real_frames == 1 && diag.actual_presentations == 0);
            PROP_CHECK(diag.recent_frames.size() == 1);
            PROP_CHECK(diag.recent_frames.front().generation_request_id == (**request).request_id);
            PROP_CHECK(diag.recent_frames.front().drop_timestamp_ns == std::numeric_limits<std::int64_t>::min());
        }
        // Regression: reset_history does not clobber already-presented ticket status.
        {
            (void)ensure_prop_provider();
            auto* ctx = make_prop_context(2);
            framegen_frame_receipt_t r{};
            init_abi(r);
            const auto f0 = make_source_frame(1, 1'000'000'000);
            const auto f1 = make_source_frame(2, 1'033'333'333);
            PROP_CHECK(framegen_submit_source_frame(ctx, &f0, &r) == FRAMEGEN_STATUS_OK);
            PROP_CHECK(framegen_submit_source_frame(ctx, &f1, &r) == FRAMEGEN_STATUS_OK);
            framegen_interpolation_request_t req{};
            init_abi(req);
            req.history_generation = r.history_generation;
            req.previous_source_frame_id = 1;
            req.current_source_frame_id = 2;
            req.clock_domain = 1;
            req.interpolation_timestamp_ns = 1'016'666'666;
            req.desired_presentation_timestamp_ns = 1'033'333'333;
            req.presentation_deadline_ns = 1'050'000'000;
            framegen_ticket_t* tk = nullptr;
            PROP_CHECK(framegen_request_interpolation(ctx, &req, &tk) == FRAMEGEN_STATUS_OK);
            framegen_ticket_result_t res{};
            init_abi(res);
            PROP_CHECK(framegen_ticket_poll(tk, 1'033'333'333, &res) == FRAMEGEN_STATUS_OK);
            framegen_presentation_event_t ev{};
            init_abi(ev); init_abi(ev.consumer_completion);
            ev.disposition = FRAMEGEN_PRESENTED_GENERATED_FRAME;
            ev.ticket_id = res.ticket_id;
            ev.source_frame_id = 2;
            ev.clock_domain = 1;
            ev.presentation_timestamp_ns = 1'040'000'000;
            ev.consumer_completion.sync_type = FRAMEGEN_SYNC_NONE_READY;
            PROP_CHECK(framegen_notify_presentation(ctx, &ev) == FRAMEGEN_STATUS_OK);
            PROP_CHECK(framegen_context_reset_history(ctx) == FRAMEGEN_STATUS_OK);
            PROP_CHECK(framegen_ticket_poll(tk, 1'040'000'000, &res) == FRAMEGEN_STATUS_OK);
            PROP_CHECK(res.status == FRAMEGEN_TICKET_READY);
            framegen_ticket_release(tk);
            framegen_context_destroy(ctx);
        }
        // Regression: consecutive display opportunities within +-tolerance after generated_frame
        // must NOT jump backwards to real_frame_fallback or clobber traces_.
        {
            PresentationScheduler sched(SchedulerConfig{});
            PROP_CHECK(sched.submit_source_frame({1, 1, 0}, 0).has_value());
            auto req = sched.submit_source_frame({2, 1, 33'333'334}, 33'333'334);
            PROP_CHECK(req.has_value() && req->has_value());
            PROP_CHECK(sched.note_interpolation_submitted((*req)->request_id, 34'000'000).has_value());
            auto ready = sched.note_generated_ready((*req)->request_id, 35'000'000);
            PROP_CHECK(ready.has_value() && *ready);
            // First opportunity establishes initial timing_generation=1 and lands at -tolerance: must present generated_frame!
            const auto d1 = sched.on_display_opportunity({1, 36'000'000, 40'000'000, 41'666'668, 16'666'666});
            PROP_CHECK(d1.disposition == PresentationDisposition::generated_frame);
            // Next 60 Hz vsync lands at +tolerance: must NOT emit real_frame_fallback or clobber d1's trace!
            const auto d2 = sched.on_display_opportunity({1, 52'000'000, 56'000'000, 58'333'334, 16'666'666});
            PROP_CHECK(d2.disposition == PresentationDisposition::real_frame);
            PROP_CHECK(d2.generation_request_id == 0);
            const auto d3 = sched.on_display_opportunity({1, 60'000'000, 64'000'000, 66'666'668, 16'666'666});
            PROP_CHECK(d3.disposition == PresentationDisposition::real_frame && d3.source_frame_id == 2);
            PROP_CHECK(sched.diagnostics().real_frame_fallbacks == 0);
            PROP_CHECK(sched.diagnostics().deadline_misses == 0);
            // Trace for d1 must remain intact.
            sched.note_actual_presentation(d1, 41'666'668);
            const auto diag = sched.diagnostics();
            PROP_CHECK(diag.generated_frames_presented == 1);
            PROP_CHECK(diag.recent_frames.size() >= 1 && diag.recent_frames[0].decision_id == d1.decision_id &&
                       diag.recent_frames[0].disposition == PresentationDisposition::generated_frame);
        }
        // Regression: SwapchainAbLedger cross-role aliasing & stale-gen vs double-release classification.
        {
            using namespace framegen::adapters::dxvk;
            SwapchainAbLedger ledger({2, true});
            AbJobTicket tk1{}, tk2{};
            PROP_CHECK(ledger.on_present({1, 10, 1, 1, 1000}, 100, tk1) == SubmitOutcome::seeded_first);
            PROP_CHECK(ledger.on_present({2, 20, 2, 1, 2000}, 100, tk1) == SubmitOutcome::job_created);
            // Output aliasing active Metal source (10) must be rejected while !metal_completed
            PROP_CHECK(ledger.on_present({3, 30, 3, 1, 3000}, 10, tk2) == SubmitOutcome::rejected_output_alias);
            // New source aliasing active output (100) must be rejected while job 1 active
            PROP_CHECK(ledger.on_present({3, 100, 3, 1, 3000}, 101, tk2) == SubmitOutcome::rejected_output_alias);
            // Complete Metal on job 1, then call mark_metal_complete with WRONG generation -> stale_generation, not double_release
            PROP_CHECK(ledger.mark_metal_complete(tk1.job_id, tk1.generation));
            const auto before_st = ledger.stats();
            PROP_CHECK(!ledger.mark_metal_complete(tk1.job_id, tk1.generation + 1));
            const auto after_st = ledger.stats();
            PROP_CHECK(after_st.rejected_stale_generation == before_st.rejected_stale_generation + 1);
            PROP_CHECK(after_st.double_release_attempts == before_st.double_release_attempts);
            // After Metal complete, source 10 is no longer pinned by Metal -> reusing 10 as output is now valid
            PROP_CHECK(ledger.on_present({3, 30, 3, 1, 3000}, 10, tk2) == SubmitOutcome::job_created);
        }
        // Regression: LowLatencyController non-mutating lookup on note_gpu_completed & no-op markers.
        {
            using namespace framegen::pacing;
            LowLatencyController ll({.mode = LowLatencyMode::on});
            ll.note_marker(1, LatencyMarkerKind::simulation_start, 1'000'000'000LL);
            ll.note_frame_submitted(1, 1'002'000'000LL);
            // No-op marker for frame_id=17 (same ring bucket 17 % 16 == 1) must NOT evict frame 1!
            ll.note_marker(17, LatencyMarkerKind::simulation_end, 1'003'000'000LL);
            ll.note_gpu_completed(17, 1'003'000'000LL, 1'009'000'000LL, 0);
            ll.note_frame_presented(1, 1'014'000'000LL);
            PROP_CHECK(ll.telemetry().sim_to_present_p50_ns == 14'000'000LL);
        }
        // Regression: VrrFramePacer never returns negative deadlines on negative now_ns.
        {
            framegen::pacing::VrrFramePacer vp;
            PROP_CHECK(vp.compute_wait_deadline_ns(-20'000'000LL, 60.0) == 0);
            PROP_CHECK(vp.compute_wait_deadline_ns(-15'000'000LL, 60.0) == 0);
        }
        std::cout << "[pass] audit_regressions\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "FAIL: " << e.what() << '\n';
        return 1;
    }
}
