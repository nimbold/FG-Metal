// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <algorithm>
#include <cstdint>
#include <limits>
#include <vector>

namespace framegen::adapters::dxvk {

struct SourceSlot {
    std::uint64_t app_frame_id{}, allocation_id{}, sequence{}, clock_domain{};
    std::int64_t timestamp_ns{};
};

struct LedgerConfig {
    std::uint32_t max_in_flight{2};
    bool require_distinct_allocations{true};
};

struct AbJobTicket {
    std::uint64_t job_id{}, generation{};
    SourceSlot prev_a{}, curr_b{};
    std::uint64_t output_allocation_id{};
};

enum class SubmitOutcome : std::uint8_t {
    seeded_first = 0,
    job_created,
    rejected_same_allocation,
    rejected_output_alias,
    rejected_discontinuity,
    rejected_in_flight_limit,
};

struct LedgerStats {
    std::uint64_t total_jobs_created{}, total_jobs_retired{}, rejected_stale_generation{}, double_release_attempts{};
    std::uint32_t active_jobs{}, active_source_pins{}, active_output_pins{}, high_water_jobs{};
};

/// Step 11E swapchain A/B ownership and closed release-ledger state machine.
class SwapchainAbLedger final {
public:
    explicit SwapchainAbLedger(LedgerConfig config = {}) : config_(config) {
        jobs_.reserve(std::min<std::uint32_t>(config_.max_in_flight, 64u));
    }

    [[nodiscard]] SubmitOutcome on_present(
        const SourceSlot& slot, std::uint64_t output_alloc_id, AbJobTicket& out_ticket) {
        if (!has_prev_) {
            prev_ = slot;
            has_prev_ = true;
            return SubmitOutcome::seeded_first;
        }
        if (slot.clock_domain != prev_.clock_domain ||
            slot.sequence <= prev_.sequence ||
            slot.timestamp_ns <= prev_.timestamp_ns) {
            return SubmitOutcome::rejected_discontinuity;
        }
        if (config_.require_distinct_allocations) {
            if (slot.allocation_id == prev_.allocation_id) return SubmitOutcome::rejected_same_allocation;
            if (output_alloc_id == slot.allocation_id || output_alloc_id == prev_.allocation_id ||
                std::any_of(jobs_.begin(), jobs_.end(), [&](const JobEntry& e) {
                    const bool out_conflict =
                        e.ticket.output_allocation_id == output_alloc_id ||
                        e.ticket.output_allocation_id == slot.allocation_id ||
                        e.ticket.output_allocation_id == prev_.allocation_id;
                    const bool src_conflict = !e.metal_completed &&
                        (e.ticket.prev_a.allocation_id == output_alloc_id ||
                         e.ticket.curr_b.allocation_id == output_alloc_id);
                    return out_conflict || src_conflict;
                })) {
                return SubmitOutcome::rejected_output_alias;
            }
        }
        const std::uint32_t max_safe_jobs = std::min<std::uint32_t>(
            config_.max_in_flight, std::numeric_limits<std::uint32_t>::max() / 2u);
        if (jobs_.size() >= max_safe_jobs ||
            next_job_id_ == std::numeric_limits<std::uint64_t>::max() ||
            generation_ == std::numeric_limits<std::uint64_t>::max()) {
            return SubmitOutcome::rejected_in_flight_limit;
        }

        const AbJobTicket ticket{next_job_id_++, generation_, prev_, slot, output_alloc_id};
        jobs_.push_back(JobEntry{ticket, 2u, 1u, false});
        active_source_pins_ += 2u;
        active_output_pins_ += 1u;
        ++total_jobs_created_;
        high_water_jobs_ = std::max(high_water_jobs_, static_cast<std::uint32_t>(jobs_.size()));
        prev_ = slot;
        out_ticket = ticket;
        return SubmitOutcome::job_created;
    }

    [[nodiscard]] bool mark_metal_complete(std::uint64_t job_id, std::uint64_t generation) noexcept {
        auto it = find_job(job_id);
        if (it == jobs_.end()) {
            ++double_release_attempts_;
            return false;
        }
        if (it->ticket.generation != generation) {
            ++rejected_stale_generation_;
            return false;
        }
        if (it->metal_completed) {
            ++double_release_attempts_;
            return false;
        }
        it->metal_completed = true;
        active_source_pins_ -= it->source_pins;
        it->source_pins = 0u;
        return true;
    }

    [[nodiscard]] bool mark_vulkan_consumed(std::uint64_t job_id, std::uint64_t generation) noexcept {
        auto it = find_job(job_id);
        if (it == jobs_.end()) {
            ++double_release_attempts_;
            return false;
        }
        if (generation != generation_ || it->ticket.generation != generation) {
            ++rejected_stale_generation_;
            return false;
        }
        if (!it->metal_completed) return false;
        active_output_pins_ -= it->output_pins;
        if (it + 1 != jobs_.end()) *it = jobs_.back();
        jobs_.pop_back();
        ++total_jobs_retired_;
        return true;
    }

    [[nodiscard]] bool retire_abandoned_output(std::uint64_t job_id) noexcept {
        auto it = find_job(job_id);
        if (it == jobs_.end()) {
            ++double_release_attempts_;
            return false;
        }
        active_source_pins_ -= it->source_pins;
        active_output_pins_ -= it->output_pins;
        if (it + 1 != jobs_.end()) *it = jobs_.back();
        jobs_.pop_back();
        ++total_jobs_retired_;
        return true;
    }

    std::uint64_t trigger_reset() noexcept {
        if (generation_ < std::numeric_limits<std::uint64_t>::max()) ++generation_;
        has_prev_ = false;
        prev_ = {};
        return generation_;
    }

    [[nodiscard]] std::uint64_t current_generation() const noexcept { return generation_; }
    [[nodiscard]] bool is_drained() const noexcept {
        return jobs_.empty() && active_source_pins_ == 0u && active_output_pins_ == 0u;
    }
    [[nodiscard]] LedgerStats stats() const noexcept {
        return {total_jobs_created_, total_jobs_retired_, rejected_stale_generation_,
                double_release_attempts_, static_cast<std::uint32_t>(jobs_.size()),
                active_source_pins_, active_output_pins_, high_water_jobs_};
    }

private:
    struct JobEntry {
        AbJobTicket ticket{};
        std::uint32_t source_pins{}, output_pins{};
        bool metal_completed{false};
    };

    std::vector<JobEntry>::iterator find_job(std::uint64_t job_id) noexcept {
        return std::find_if(jobs_.begin(), jobs_.end(),
                            [job_id](const JobEntry& e) { return e.ticket.job_id == job_id; });
    }

    LedgerConfig config_{};
    std::uint64_t generation_{1}, next_job_id_{1};
    bool has_prev_{false};
    SourceSlot prev_{};
    std::vector<JobEntry> jobs_;
    std::uint64_t total_jobs_created_{0}, total_jobs_retired_{0};
    std::uint64_t rejected_stale_generation_{0}, double_release_attempts_{0};
    std::uint32_t active_source_pins_{0}, active_output_pins_{0}, high_water_jobs_{0};
};

} // namespace framegen::adapters::dxvk
