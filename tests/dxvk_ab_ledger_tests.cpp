// SPDX-License-Identifier: Apache-2.0
#include "../adapters/dxvk/swapchain_ab_ledger.hpp"

#include <cstdio>

namespace {

using framegen::adapters::dxvk::AbJobTicket;
using framegen::adapters::dxvk::LedgerConfig;
using framegen::adapters::dxvk::SourceSlot;
using framegen::adapters::dxvk::SubmitOutcome;
using framegen::adapters::dxvk::SwapchainAbLedger;

} // namespace

int main() {
    // Test 1: Startup seed + FLIP_SEQUENTIAL 2-slot rotation (alloc 10 -> 20 -> 10)
    {
        SwapchainAbLedger ledger(LedgerConfig{2, true});
        AbJobTicket t1{}, t2{};

        if (ledger.on_present(SourceSlot{1, 10, 1, 1, 100}, 100, t1) != SubmitOutcome::seeded_first) {
            std::fprintf(stderr, "FAIL: Test 1 expected seeded_first\n");
            return 1;
        }
        if (ledger.on_present(SourceSlot{2, 20, 2, 1, 200}, 101, t1) != SubmitOutcome::job_created) {
            std::fprintf(stderr, "FAIL: Test 1 expected job_created for t1\n");
            return 1;
        }
        if (t1.prev_a.allocation_id != 10 || t1.curr_b.allocation_id != 20 || t1.output_allocation_id != 101) {
            std::fprintf(stderr, "FAIL: Test 1 t1 A/B/output mismatch\n");
            return 1;
        }
        if (ledger.on_present(SourceSlot{3, 10, 3, 1, 300}, 102, t2) != SubmitOutcome::job_created) {
            std::fprintf(stderr, "FAIL: Test 1 expected job_created for t2\n");
            return 1;
        }

        auto st = ledger.stats();
        if (st.active_jobs != 2 || st.active_source_pins != 4 || st.active_output_pins != 2) {
            std::fprintf(stderr, "FAIL: Test 1 active pins mismatch\n");
            return 1;
        }

        // Metal complete releases sources, keeps output pinned until Vulkan consume
        if (!ledger.mark_metal_complete(t1.job_id, t1.generation)) return 1;
        st = ledger.stats();
        if (st.active_source_pins != 2 || st.active_output_pins != 2) {
            std::fprintf(stderr, "FAIL: Test 1 source pin release mismatch\n");
            return 1;
        }
        if (!ledger.mark_vulkan_consumed(t1.job_id, t1.generation)) return 1;
        if (!ledger.mark_metal_complete(t2.job_id, t2.generation)) return 1;
        if (!ledger.mark_vulkan_consumed(t2.job_id, t2.generation)) return 1;
        if (!ledger.is_drained()) {
            std::fprintf(stderr, "FAIL: Test 1 expected drained ledger\n");
            return 1;
        }
    }
    std::printf("PASS: Test 1 (FLIP_SEQUENTIAL A/B rotation & pin lifecycle)\n");

    // Test 2: Non-rotating same-allocation & discontinuity rejection
    {
        SwapchainAbLedger ledger(LedgerConfig{2, true});
        AbJobTicket t{};
        (void)ledger.on_present(SourceSlot{1, 10, 10, 1, 1000}, 100, t);
        if (ledger.on_present(SourceSlot{2, 10, 11, 1, 2000}, 101, t) != SubmitOutcome::rejected_same_allocation) {
            std::fprintf(stderr, "FAIL: Test 2 expected rejected_same_allocation\n");
            return 1;
        }
        if (ledger.on_present(SourceSlot{2, 20, 11, 1, 2000}, 10, t) != SubmitOutcome::rejected_output_alias ||
            ledger.on_present(SourceSlot{2, 20, 11, 1, 2000}, 20, t) != SubmitOutcome::rejected_output_alias) {
            std::fprintf(stderr, "FAIL: Test 2 expected rejected_output_alias\n");
            return 1;
        }
        if (ledger.on_present(SourceSlot{3, 20, 10, 1, 2000}, 101, t) != SubmitOutcome::rejected_discontinuity) {
            std::fprintf(stderr, "FAIL: Test 2 expected rejected_discontinuity on sequence\n");
            return 1;
        }
        if (ledger.on_present(SourceSlot{3, 20, 12, 2, 2000}, 101, t) != SubmitOutcome::rejected_discontinuity) {
            std::fprintf(stderr, "FAIL: Test 2 expected rejected_discontinuity on clock_domain\n");
            return 1;
        }
    }
    std::printf("PASS: Test 2 (same-allocation & discontinuity rejection)\n");

    // Test 3: Bounded max_in_flight enforcement
    {
        SwapchainAbLedger ledger(LedgerConfig{2, true});
        AbJobTicket t1{}, t2{}, t3{};
        (void)ledger.on_present(SourceSlot{1, 10, 1, 1, 100}, 100, t1);
        (void)ledger.on_present(SourceSlot{2, 20, 2, 1, 200}, 101, t1);
        (void)ledger.on_present(SourceSlot{3, 10, 3, 1, 300}, 102, t2);
        if (ledger.on_present(SourceSlot{4, 20, 4, 1, 400}, 103, t3) != SubmitOutcome::rejected_in_flight_limit) {
            std::fprintf(stderr, "FAIL: Test 3 expected rejected_in_flight_limit\n");
            return 1;
        }
        if (!ledger.mark_metal_complete(t1.job_id, t1.generation) ||
            !ledger.mark_vulkan_consumed(t1.job_id, t1.generation)) {
            return 1;
        }
        if (ledger.on_present(SourceSlot{4, 20, 4, 1, 400}, 103, t3) != SubmitOutcome::job_created) {
            std::fprintf(stderr, "FAIL: Test 3 expected job_created after retirement\n");
            return 1;
        }
        (void)ledger.retire_abandoned_output(t2.job_id);
        (void)ledger.retire_abandoned_output(t3.job_id);
        if (!ledger.is_drained()) return 1;
    }
    std::printf("PASS: Test 3 (bounded in-flight limit & recovery)\n");

    // Test 4: Forced reset with in-flight work -> stale consume rejected & clean drain
    {
        SwapchainAbLedger ledger(LedgerConfig{2, true});
        AbJobTicket t1{}, t2{}, t3{};
        (void)ledger.on_present(SourceSlot{1, 10, 1, 1, 100}, 100, t1);
        (void)ledger.on_present(SourceSlot{2, 20, 2, 1, 200}, 101, t1);
        (void)ledger.on_present(SourceSlot{3, 10, 3, 1, 300}, 102, t2);

        const std::uint64_t gen2 = ledger.trigger_reset();
        if (gen2 != 2) return 1;

        // Pre-reset Metal completion still succeeds at t1.generation,
        // but Vulkan consume at old generation must be rejected!
        if (!ledger.mark_metal_complete(t1.job_id, t1.generation)) return 1;
        if (ledger.mark_vulkan_consumed(t1.job_id, t1.generation)) {
            std::fprintf(stderr, "FAIL: Test 4 stale-generation Vulkan consume should fail\n");
            return 1;
        }
        if (!ledger.retire_abandoned_output(t1.job_id) ||
            !ledger.retire_abandoned_output(t2.job_id)) {
            return 1;
        }

        // Next present after reset must re-seed first, then create job at gen 2
        if (ledger.on_present(SourceSlot{4, 30, 4, 1, 400}, 103, t3) != SubmitOutcome::seeded_first) {
            std::fprintf(stderr, "FAIL: Test 4 expected re-seed after reset\n");
            return 1;
        }
        if (ledger.on_present(SourceSlot{5, 40, 5, 1, 500}, 104, t3) != SubmitOutcome::job_created ||
            t3.generation != 2) {
            std::fprintf(stderr, "FAIL: Test 4 expected gen 2 job\n");
            return 1;
        }
        if (!ledger.mark_metal_complete(t3.job_id, t3.generation) ||
            !ledger.mark_vulkan_consumed(t3.job_id, t3.generation)) {
            return 1;
        }
        const auto st = ledger.stats();
        if (!ledger.is_drained() || st.rejected_stale_generation != 1 || st.double_release_attempts != 0) {
            std::fprintf(stderr, "FAIL: Test 4 final ledger check failed\n");
            return 1;
        }
    }
    std::printf("PASS: Test 4 (reset stale-generation rejection & clean drain)\n");

    // Test 5: Double-release guard
    {
        SwapchainAbLedger ledger(LedgerConfig{2, true});
        AbJobTicket t{};
        (void)ledger.on_present(SourceSlot{1, 10, 1, 1, 100}, 100, t);
        (void)ledger.on_present(SourceSlot{2, 20, 2, 1, 200}, 101, t);
        if (!ledger.mark_metal_complete(t.job_id, t.generation)) return 1;
        if (ledger.mark_metal_complete(t.job_id, t.generation)) return 1; // duplicate
        if (!ledger.mark_vulkan_consumed(t.job_id, t.generation)) return 1;
        if (ledger.mark_vulkan_consumed(t.job_id, t.generation)) return 1; // duplicate
        if (!ledger.is_drained() || ledger.stats().double_release_attempts != 2) {
            std::fprintf(stderr, "FAIL: Test 5 double_release_attempts mismatch\n");
            return 1;
        }
    }
    std::printf("PASS: Test 5 (exactly-once double-release guard)\n");

    return 0;
}
