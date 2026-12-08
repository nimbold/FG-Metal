// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <algorithm>
#include <cstdint>
#include <unordered_map>

namespace framegen::adapters::dxvk {

struct SourceSlot {
    std::uint64_t app_frame_id{};
    std::uint64_t allocation_id{};
    std::uint64_t sequence{};
    std::uint64_t clock_domain{};
    std::int64_t timestamp_ns{};
};

struct LedgerConfig {
    std::uint32_t max_in_flight{2};
    bool require_distinct_allocations{true};
};

struct AbJobTicket {
    std::uint64_t job_id{};
    std::uint64_t generation{};
    SourceSlot prev_a{};
    SourceSlot curr_b{};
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
    std::uint64_t total_jobs_created{};
    std::uint64_t total_jobs_retired{};
    std::uint64_t rejected_stale_generation{};
    std::uint64_t double_release_attempts{};
    std::uint32_t active_jobs{};
    std::uint32_t active_source_pins{};
    std::uint32_t active_output_pins{};
    std::uint32_t high_water_jobs{};
};

/// Step 11E swapchain A/B ownership and closed release-ledger state machine.
/// Enforces AppFrame-to-backbuffer rotation, immutable A/B retention through
/// Metal completion, output retention through Vulkan consume, stale-generation
/// rejection on reset, bounded in-flight resources, and exactly-once retirement.
class SwapchainAbLedger final {
public:
    explicit SwapchainAbLedger(LedgerConfig config = {}) noexcept
        : config_(config) {}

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

        if (config_.require_distinct_allocations &&
            slot.allocation_id == prev_.allocation_id) {
            return SubmitOutcome::rejected_same_allocation;
        }
        if (config_.require_distinct_allocations &&
            (output_alloc_id == slot.allocation_id || output_alloc_id == prev_.allocation_id)) {
            return SubmitOutcome::rejected_output_alias;
        }

        if (jobs_.size() >= config_.max_in_flight) {
            return SubmitOutcome::rejected_in_flight_limit;
        }

        const std::uint64_t jid = next_job_id_++;
        AbJobTicket ticket{jid, generation_, prev_, slot, output_alloc_id};
        JobEntry entry{};
        entry.ticket = ticket;
        entry.source_pins = 2u;
        entry.output_pins = 1u;
        jobs_.emplace(jid, entry);

        active_source_pins_ += 2u;
        active_output_pins_ += 1u;
        ++total_jobs_created_;
        high_water_jobs_ = std::max(high_water_jobs_, static_cast<std::uint32_t>(jobs_.size()));

        prev_ = slot;
        out_ticket = ticket;
        return SubmitOutcome::job_created;
    }

    /// Marks Metal completion for `job_id`, releasing both A/B source pins
    /// exactly once while keeping the output pin alive for Vulkan consumption.
    [[nodiscard]] bool mark_metal_complete(std::uint64_t job_id, std::uint64_t generation) {
        auto it = jobs_.find(job_id);
        if (it == jobs_.end()) {
            ++double_release_attempts_;
            return false;
        }
        if (it->second.ticket.generation != generation) {
            ++rejected_stale_generation_;
            return false;
        }
        if (it->second.metal_completed) {
            ++double_release_attempts_;
            return false;
        }
        it->second.metal_completed = true;
        active_source_pins_ -= it->second.source_pins;
        it->second.source_pins = 0u;
        return true;
    }

    /// Marks Vulkan consumption for `job_id`. Rejects stale-generation
    /// consumes after a reset so old outputs are never presented.
    [[nodiscard]] bool mark_vulkan_consumed(std::uint64_t job_id, std::uint64_t generation) {
        auto it = jobs_.find(job_id);
        if (it == jobs_.end()) {
            ++double_release_attempts_;
            return false;
        }
        if (generation != generation_ || it->second.ticket.generation != generation) {
            ++rejected_stale_generation_;
            return false;
        }
        if (!it->second.metal_completed) {
            return false;
        }
        if (it->second.vulkan_consumed) {
            ++double_release_attempts_;
            return false;
        }
        it->second.vulkan_consumed = true;
        active_output_pins_ -= it->second.output_pins;
        it->second.output_pins = 0u;
        jobs_.erase(it);
        ++total_jobs_retired_;
        return true;
    }

    /// Retires an abandoned (e.g. pre-reset) job at drain, releasing any
    /// remaining source/output pins exactly once.
    [[nodiscard]] bool retire_abandoned_output(std::uint64_t job_id) {
        auto it = jobs_.find(job_id);
        if (it == jobs_.end()) {
            ++double_release_attempts_;
            return false;
        }
        active_source_pins_ -= it->second.source_pins;
        active_output_pins_ -= it->second.output_pins;
        it->second.source_pins = 0u;
        it->second.output_pins = 0u;
        jobs_.erase(it);
        ++total_jobs_retired_;
        return true;
    }

    /// Increments generation and clears A/B history so the next present re-seeds.
    std::uint64_t trigger_reset() noexcept {
        ++generation_;
        has_prev_ = false;
        prev_ = SourceSlot{};
        return generation_;
    }

    [[nodiscard]] std::uint64_t current_generation() const noexcept { return generation_; }

    [[nodiscard]] bool is_drained() const noexcept {
        return jobs_.empty() && active_source_pins_ == 0u && active_output_pins_ == 0u;
    }

    [[nodiscard]] LedgerStats stats() const noexcept {
        return LedgerStats{
            total_jobs_created_,
            total_jobs_retired_,
            rejected_stale_generation_,
            double_release_attempts_,
            static_cast<std::uint32_t>(jobs_.size()),
            active_source_pins_,
            active_output_pins_,
            high_water_jobs_,
        };
    }

private:
    struct JobEntry {
        AbJobTicket ticket{};
        std::uint32_t source_pins{};
        std::uint32_t output_pins{};
        bool metal_completed{false};
        bool vulkan_consumed{false};
    };

    LedgerConfig config_{};
    std::uint64_t generation_{1};
    std::uint64_t next_job_id_{1};
    bool has_prev_{false};
    SourceSlot prev_{};
    std::unordered_map<std::uint64_t, JobEntry> jobs_;

    std::uint64_t total_jobs_created_{0};
    std::uint64_t total_jobs_retired_{0};
    std::uint64_t rejected_stale_generation_{0};
    std::uint64_t double_release_attempts_{0};
    std::uint32_t active_source_pins_{0};
    std::uint32_t active_output_pins_{0};
    std::uint32_t high_water_jobs_{0};
};

} // namespace framegen::adapters::dxvk
