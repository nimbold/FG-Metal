// Deterministic policy simulation for the live R133/R135/R137 path.
//
// This is intentionally not a Metal test: it uses no MTLCommandBuffer,
// MTLSharedEvent, CAMetalLayer, GPU, or title process. It models only the
// source-visible state transitions and the documented shared-event value
// comparison so the failure ordering is reproducible on a host compiler.
// INTERNAL frame generation, MetalFX scheduling, and midpoint production are
// outside this model.

#include "../experiments/metalfx_frame_interpolator_R93/r127-alpha-runtime/R127SourceOwnership.h"

#include <array>
#include <cstdint>
#include <exception>
#include <iostream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace {

constexpr std::uint64_t kRingSize = 64;
constexpr std::uint64_t kCpuWaitNs = 3'000'000'000;
constexpr std::size_t kDrawablePoolSize = 3;

enum class ProducerState { uncommitted, committed, completed_success, completed_error };
enum class SignalState { not_encoded, pending, signaled, failed };
enum class ConsumerState { uncommitted, committed_blocked, committed_unsynchronized, completed };
enum class DrawableState { available, acquired, retained, presented, released };
enum class ReservationState { reserved, admitted, title_direct, cancelled, requeued, consumed };

struct CheckFailure final : std::runtime_error {
    using std::runtime_error::runtime_error;
};

void require(bool value, std::string_view message) {
    if (!value) throw CheckFailure(std::string(message));
}

class ManualClock {
public:
    [[nodiscard]] std::uint64_t now() const { return nowNs_; }
    void advance(std::uint64_t durationNs) { nowNs_ += durationNs; }

private:
    std::uint64_t nowNs_{};
};

struct EventKey {
    std::uint64_t slot{};
    std::uint64_t generation{};
};

EventKey event_key(std::uint64_t sequence) {
    return EventKey{sequence % kRingSize, sequence / kRingSize + 1};
}

struct ConsumerAttempt {
    std::uint64_t sequence{};
    EventKey key{};
    ConsumerState consumer{ConsumerState::uncommitted};
    DrawableState drawable{DrawableState::available};
    std::size_t drawableIndex{kDrawablePoolSize};
    bool cpuWaitAborted{};
    bool payloadSafe{true};
    bool completionReleaseObserved{};
    bool waitEncoded{};
    bool payloadReadBeforeProducerComplete{};
    std::uint64_t cpuDeadlineNs{};
};

// Models MTLSharedEvent's monotone threshold behavior: a wait for value N is
// unblocked when the current value is >= N. R135 source: runtime lines 5537-55,
// 5581-5604, and 5610-5630. This is a value model, not an event implementation.
class SharedEventRingModel {
public:
    bool arm_sequence(std::uint64_t sequence, bool allocationSucceeds = true) {
        const auto key = event_key(sequence);
        if (!events_[key.slot]) {
            if (!allocationSucceeds) return false;
            events_[key.slot] = true;
        }
        return true;
    }

    void encode_wait(ConsumerAttempt& waiter) {
        if (!events_[waiter.key.slot]) {
            waiter.consumer = ConsumerState::committed_unsynchronized;
            waiter.waitEncoded = false;
            return;
        }
        waiter.waitEncoded = true;
        waiter.consumer = ConsumerState::committed_blocked;
        const auto current = values_[waiter.key.slot];
        if (current >= waiter.key.generation)
            waiter.consumer = ConsumerState::completed;
    }

    void signal_sequence(std::uint64_t sequence) {
        const auto key = event_key(sequence);
        if (!events_[key.slot]) return;
        auto& current = values_[key.slot];
        if (key.generation > current) current = key.generation;
        for (auto* waiter : waiters_) {
            if (waiter->key.slot == key.slot && current >= waiter->key.generation)
                waiter->consumer = ConsumerState::completed;
        }
    }

    void track(ConsumerAttempt& waiter) { waiters_.push_back(&waiter); }
    [[nodiscard]] std::uint64_t value(std::uint64_t slot) const { return values_[slot]; }

private:
    std::array<bool, kRingSize> events_{};
    std::array<std::uint64_t, kRingSize> values_{};
    std::vector<ConsumerAttempt*> waiters_;
};

struct Attempt {
    std::uint64_t sourceSequence{};
    std::uint64_t epoch{};
    std::uint64_t callbackEpoch{};
    ProducerState producer{ProducerState::uncommitted};
    SignalState signal{SignalState::not_encoded};
    ReservationState reservation{ReservationState::reserved};
    bool signalEncoded{};
    bool callbackAccepted{};
    bool sourcePayloadUnsafe{};
    bool sourceRequeued{};
    std::array<ConsumerAttempt, kDrawablePoolSize + 1> consumers{};
    std::size_t consumerCount{};
};

// Three drawable identities make exhaustion explicit; an acquired drawable is
// retained by the modeled completion closure until the consumer eventually
// completes. Source mapping: observer runtime lines 2261-2264 and 3049-3080.
class DrawablePool {
public:
    bool acquire(ConsumerAttempt& waiter) {
        for (std::size_t index = 0; index < states_.size(); ++index) {
            auto& state = states_[index];
            if (state == DrawableState::available || state == DrawableState::released) {
                state = DrawableState::retained;
                waiter.drawable = DrawableState::retained;
                waiter.drawableIndex = index;
                return true;
            }
        }
        return false;
    }

    void consumer_completed(ConsumerAttempt& waiter) {
        if (waiter.consumer != ConsumerState::completed ||
            waiter.drawable != DrawableState::retained ||
            waiter.drawableIndex >= states_.size()) return;
        waiter.drawable = DrawableState::released;
        waiter.completionReleaseObserved = true;
        states_[waiter.drawableIndex] = DrawableState::released;
    }

    [[nodiscard]] std::size_t retained_count() const {
        std::size_t retained = 0;
        for (auto state : states_) retained += state == DrawableState::retained;
        return retained;
    }

private:
    std::array<DrawableState, kDrawablePoolSize> states_{};
};

class RecoverySimulation {
public:
    [[nodiscard]] std::uint64_t epoch() const { return epoch_; }
    [[nodiscard]] ManualClock& clock() { return clock_; }
    [[nodiscard]] SharedEventRingModel& ring() { return ring_; }
    [[nodiscard]] DrawablePool& pool() { return pool_; }
    [[nodiscard]] std::uint64_t pending_dispatches() const { return pendingDispatches_; }
    [[nodiscard]] bool native_source_can_advance() const { return pendingDispatches_ == 0; }
    [[nodiscard]] std::uint64_t native_source_presentations() const {
        return nativeSourcePresentations_;
    }
    [[nodiscard]] std::uint64_t blocked_native_source_arrivals() const {
        return blockedNativeSourceArrivals_;
    }
    [[nodiscard]] std::uint64_t wsi_present_count() const { return wsiPresentCount_; }

    // Pre-admission error means the capture copy failed preflight/allocation or
    // could not be encoded (runtime lines 5415-5481); R133's presentation
    // decision requires CAPTURE_COPY_COMMITTED (lines 8843-8882). The title
    // remains the SOURCE presenter.
    void producer_error_before_admission(Attempt& attempt) {
        attempt.producer = ProducerState::completed_error;
        attempt.signal = SignalState::not_encoded;
        attempt.reservation = ReservationState::title_direct;
    }

    // R133 admits on the encoded/committed capture-copy prerequisite, while the
    // later command-buffer completion decides whether that producer succeeded
    // (runtime lines 5482-5533). The signal is encoded after the blit (R135
    // lines 5576-5604).
    void admit_and_commit_producer(Attempt& attempt, bool acquireDrawable = true,
                                   bool sharedEventAllocationSucceeds = true) {
        attempt.producer = ProducerState::committed;
        attempt.signalEncoded = ring_.arm_sequence(attempt.sourceSequence,
                                                   sharedEventAllocationSucceeds);
        attempt.signal = attempt.signalEncoded ? SignalState::pending
                                               : SignalState::not_encoded;
        attempt.reservation = ReservationState::admitted;
        ++pendingDispatches_;
        if (acquireDrawable) (void)begin_consumer_attempt(attempt);
    }

    void producer_completion(Attempt& attempt, bool success,
                             bool callbackBelongsToCurrentEpoch = true) {
        attempt.producer = success ? ProducerState::completed_success
                                   : ProducerState::completed_error;
        attempt.signal = !attempt.signalEncoded ? SignalState::not_encoded
            : (success ? SignalState::signaled : SignalState::failed);
        // The event signal is GPU-encoded work. A successful old command buffer
        // may still advance its event after a reset, while its CPU completion
        // callback must be fenced by epoch and cannot mutate the new reservation.
        if (success && attempt.signalEncoded) ring_.signal_sequence(attempt.sourceSequence);
        attempt.callbackAccepted = callbackBelongsToCurrentEpoch &&
            attempt.callbackEpoch == epoch_;
        if (!attempt.callbackAccepted) return;
        if (!success) attempt.sourcePayloadUnsafe = true;
    }

    bool begin_consumer_attempt(Attempt& attempt) {
        if (attempt.consumerCount >= attempt.consumers.size()) return false;
        auto& waiter = attempt.consumers[attempt.consumerCount];
        waiter.sequence = attempt.sourceSequence;
        waiter.key = event_key(attempt.sourceSequence);
        if (!pool_.acquire(waiter)) return false;
        ++attempt.consumerCount;
        ring_.track(waiter);
        ring_.encode_wait(waiter);
        waiter.cpuDeadlineNs = clock_.now() + kCpuWaitNs;
        return true;
    }

    bool cpu_wait_until_abort(Attempt& attempt, ConsumerAttempt& waiter) {
        if (waiter.drawable != DrawableState::retained ||
            waiter.consumer != ConsumerState::committed_blocked) return false;
        const auto remaining = waiter.cpuDeadlineNs > clock_.now()
            ? waiter.cpuDeadlineNs - clock_.now() : 0;
        clock_.advance(remaining);
        waiter.cpuWaitAborted = true;
        reject_undispatched_source(attempt);
        // The caller's three-second semaphore wait has returned, but the
        // already-committed consumer command buffer is still blocked on its
        // event and its completion closure still retains the drawable.
        return true;
    }

    void reject_undispatched_source(Attempt& attempt) {
        if (attempt.reservation != ReservationState::admitted) return;
        // R123's rejectUndispatchedItem retries the same committed SOURCE at
        // queue head and retains the one reservation; it does not create a new
        // admission or advance the runtime epoch.
        attempt.sourceRequeued = true;
        attempt.reservation = ReservationState::requeued;
    }

    void cancel_and_reset(Attempt& attempt, bool source) {
        ++epoch_;
        attempt.reservation = source ? ReservationState::requeued
                                     : ReservationState::cancelled;
        // The callback captured the old epoch; resetting cannot erase its GPU
        // wait, but the host callback must be ignored after it eventually runs.
        attempt.callbackAccepted = false;
    }

    void consumer_completion(ConsumerAttempt& waiter) { pool_.consumer_completed(waiter); }

    void consume_without_wait(Attempt& attempt) {
        if (attempt.consumerCount == 0) return;
        auto& waiter = attempt.consumers[0];
        if (waiter.consumer != ConsumerState::committed_unsynchronized) return;
        waiter.payloadReadBeforeProducerComplete =
            attempt.producer == ProducerState::committed;
        attempt.sourcePayloadUnsafe = waiter.payloadReadBeforeProducerComplete;
        waiter.consumer = ConsumerState::completed;
        pool_.consumer_completed(waiter);
    }

    void note_wsi_dispatch(Attempt& attempt) {
        if (pendingDispatches_ == 0 || attempt.reservation == ReservationState::consumed)
            return;
        --pendingDispatches_;
        attempt.reservation = ReservationState::consumed;
        ++wsiPresentCount_;
    }

    bool present_native_source(std::uint64_t sequence) {
        (void)sequence;
        if (!native_source_can_advance()) {
            ++blockedNativeSourceArrivals_;
            return false;
        }
        ++nativeSourcePresentations_;
        return true;
    }

private:
    ManualClock clock_;
    SharedEventRingModel ring_;
    DrawablePool pool_;
    std::uint64_t epoch_{1};
    std::uint64_t pendingDispatches_{};
    std::uint64_t nativeSourcePresentations_{};
    std::uint64_t blockedNativeSourceArrivals_{};
    std::uint64_t wsiPresentCount_{};
};

void test_success_releases_once() {
    RecoverySimulation sim;
    Attempt attempt{.sourceSequence = 10, .epoch = sim.epoch(),
                    .callbackEpoch = sim.epoch()};
    sim.admit_and_commit_producer(attempt);
    auto& consumer = attempt.consumers[0];
    sim.producer_completion(attempt, true);
    sim.consumer_completion(consumer);
    require(attempt.producer == ProducerState::completed_success,
            "producer success was not recorded");
    require(consumer.completionReleaseObserved &&
                consumer.drawable == DrawableState::released &&
                sim.pool().retained_count() == 0,
            "successful consumer completion did not release drawable");
    sim.consumer_completion(consumer);
    require(sim.pool().retained_count() == 0 &&
                consumer.completionReleaseObserved,
            "duplicate completion released more than once");
    sim.note_wsi_dispatch(attempt);
    require(sim.pending_dispatches() == 0 && sim.native_source_can_advance(),
            "successful WSI dispatch did not retire the single pending SOURCE");
    require(sim.wsi_present_count() == 1 &&
                attempt.reservation == ReservationState::consumed,
            "successful SOURCE was not counted exactly once at modeled WSI dispatch");
    sim.note_wsi_dispatch(attempt);
    require(sim.wsi_present_count() == 1 && sim.pending_dispatches() == 0 &&
                attempt.reservation == ReservationState::consumed,
            "duplicate dispatch incremented WSI presents or retired pending state twice");
    std::cout << "PASS (model check): success releases drawable once\n";
}

void test_producer_error_before_admission_is_title_direct() {
    RecoverySimulation sim;
    Attempt attempt{.sourceSequence = 11, .epoch = sim.epoch(),
                    .callbackEpoch = sim.epoch()};
    sim.producer_error_before_admission(attempt);
    require(attempt.reservation == ReservationState::title_direct &&
                attempt.signal == SignalState::not_encoded &&
                attempt.consumerCount == 0 &&
                sim.pending_dispatches() == 0 && sim.native_source_can_advance() &&
                sim.pool().retained_count() == 0,
            "pre-admission producer failure did not preserve title-direct SOURCE");
    std::cout << "PASS (model check): producer error before admission selects title-direct\n";
}

void test_shared_event_allocation_failure_keeps_admission_without_ordering() {
    RecoverySimulation sim;
    Attempt attempt{.sourceSequence = 13, .epoch = sim.epoch(),
                    .callbackEpoch = sim.epoch()};
    sim.admit_and_commit_producer(attempt, true, false);
    auto& consumer = attempt.consumers[0];
    require(attempt.reservation == ReservationState::admitted &&
                attempt.producer == ProducerState::committed &&
                attempt.signal == SignalState::not_encoded &&
                !attempt.signalEncoded &&
                !consumer.waitEncoded &&
                consumer.consumer == ConsumerState::committed_unsynchronized &&
                sim.pending_dispatches() == 1 && !sim.native_source_can_advance(),
            "event-allocation failure did not model admitted SOURCE with skipped wait");
    sim.consume_without_wait(attempt);
    require(consumer.payloadReadBeforeProducerComplete &&
                attempt.sourcePayloadUnsafe &&
                attempt.producer == ProducerState::committed,
            "missing event dependency was not classified as an unsafe read-before-ready race");
    sim.producer_completion(attempt, true);
    require(attempt.producer == ProducerState::completed_success &&
                attempt.sourcePayloadUnsafe &&
                attempt.signal == SignalState::not_encoded &&
                sim.pending_dispatches() == 1 && !sim.native_source_can_advance(),
            "allocation failure was incorrectly conflated with producer-device failure");
    std::cout << "PASS-AS-MODEL-OBSERVATION (hazard reproduced): shared-event allocation "
                 "failure skips the wait while SOURCE remains admitted; consumer may read "
                 "before producer copy completion (not producer-device-failure evidence)\n";
}

void test_admitted_failure_and_missing_signal_reproduce_retained_wait() {
    RecoverySimulation sim;
    Attempt attempt{.sourceSequence = 12, .epoch = sim.epoch(),
                    .callbackEpoch = sim.epoch()};
    sim.admit_and_commit_producer(attempt);
    auto& consumer = attempt.consumers[0];
    sim.producer_completion(attempt, false);
    require(sim.cpu_wait_until_abort(attempt, consumer),
            "three-second CPU wait did not abort");
    require(sim.clock().now() == kCpuWaitNs && consumer.cpuWaitAborted &&
                consumer.consumer == ConsumerState::committed_blocked &&
                consumer.drawable == DrawableState::retained &&
                attempt.reservation == ReservationState::requeued &&
                attempt.sourceRequeued &&
                sim.pending_dispatches() == 1 && !sim.native_source_can_advance() &&
                sim.pool().retained_count() == 1,
            "modeled failed producer did not leave committed wait and drawable retained");
    std::cout << "PASS-AS-MODEL-OBSERVATION (hazard reproduced): producer failure/missing signal "
                 "times out at 3 s on CPU; committed consumer remains blocked, retains drawable, "
                 "and keeps the sole pending SOURCE dispatch blocking native progress\n";
}

void test_retries_exhaust_three_drawables_and_requeue_same_source() {
    // Each 3 s timeout reaches r127AbandonPumpItem and then rejects the
    // undispatched committed SOURCE, which R123 retries at queue head while
    // keeping the existing reservation (runtime lines 3075-3080, 3126-3220,
    // and R123DisplayPump.h lines 245-250). The model creates neither multiple
    // SOURCE admissions nor epoch changes.
    RecoverySimulation sim;
    constexpr std::uint64_t sameSource = 20;
    Attempt source{.sourceSequence = sameSource, .epoch = sim.epoch(),
                   .callbackEpoch = sim.epoch()};
    sim.admit_and_commit_producer(source);
    sim.producer_completion(source, false);
    for (std::size_t i = 0; i < kDrawablePoolSize; ++i) {
        require(source.consumerCount == i + 1,
                "consumer retry unexpectedly created a new SOURCE reservation");
        auto& consumer = source.consumers[i];
        require(sim.cpu_wait_until_abort(source, consumer),
                "retry did not reach the bounded CPU timeout");
        require(source.reservation == ReservationState::requeued &&
                    source.sourceRequeued && source.sourceSequence == sameSource &&
                    sim.pending_dispatches() == 1 && sim.epoch() == source.epoch,
                "SOURCE identity was not preserved across modeled requeue");
        if (i + 1 < kDrawablePoolSize)
            require(sim.begin_consumer_attempt(source),
                    "same committed SOURCE did not retry at queue head");
    }
    require(!sim.begin_consumer_attempt(source) &&
                sim.pool().retained_count() == kDrawablePoolSize &&
                source.consumerCount == kDrawablePoolSize &&
                source.reservation == ReservationState::requeued &&
                sim.pending_dispatches() == 1 && !sim.native_source_can_advance(),
            "model exceeded three drawables or lost its one pending SOURCE reservation");
    const bool freshHealthySourceDispatched = sim.present_native_source(sameSource + 1);
    require(!freshHealthySourceDispatched &&
                sim.blocked_native_source_arrivals() == 1 &&
                sim.native_source_presentations() == 0 &&
                sim.pending_dispatches() == 1,
            "fresh healthy SOURCE was not blocked behind the unresolved admitted SOURCE");
    std::cout << "PASS-AS-MODEL-OBSERVATION (hazard reproduced): one committed SOURCE reservation "
                 "retries consumer work and retains three drawables; no fourth acquisition or "
                 "native SOURCE progress is possible while pending dispatch remains 1\n";
    std::cout << "FAIL-AS-MODEL-OBSERVATION (recovery not achieved): fresh healthy SOURCE arrival "
                 "is blocked before native WSI while the failed admitted SOURCE remains pending\n";
}

void test_late_completion_after_cancel_is_epoch_fenced() {
    RecoverySimulation sim;
    Attempt stale{.sourceSequence = 31, .epoch = sim.epoch(),
                  .callbackEpoch = sim.epoch()};
    sim.admit_and_commit_producer(stale);
    const auto oldEpoch = sim.epoch();
    sim.cancel_and_reset(stale, true);
    const auto newEpoch = sim.epoch();
    require(newEpoch == oldEpoch + 1 && stale.reservation == ReservationState::requeued,
            "cancel/reset did not advance epoch and requeue SOURCE");

    Attempt currentTuple{.sourceSequence = 32, .epoch = newEpoch,
                         .callbackEpoch = newEpoch};
    sim.producer_completion(stale, true);
    require(!stale.callbackAccepted && stale.reservation == ReservationState::requeued &&
                currentTuple.producer == ProducerState::uncommitted &&
                currentTuple.reservation == ReservationState::reserved &&
                sim.epoch() == newEpoch,
            "late old-epoch callback mutated the current epoch's reservation state");
    std::cout << "PASS (model check): late completion after cancel/reset is stale to new epoch\n";
}

void test_ring_wrap_unblocks_older_wait_and_marks_payload_unsafe() {
    RecoverySimulation sim;
    Attempt old{.sourceSequence = 1, .epoch = sim.epoch(),
                .callbackEpoch = sim.epoch()};
    sim.admit_and_commit_producer(old);
    require(event_key(1).slot == event_key(65).slot &&
                event_key(1).generation == 1 && event_key(65).generation == 2,
            "test sequences do not exercise same-slot generation wrap");
    sim.producer_completion(old, false);
    auto& oldConsumer = old.consumers[0];
    require(sim.cpu_wait_until_abort(old, oldConsumer),
            "old consumer did not reach its CPU timeout");
    old.sourcePayloadUnsafe = true;
    require(oldConsumer.consumer == ConsumerState::committed_blocked &&
                sim.ring().value(event_key(1).slot) == 0,
            "old missing signal was not retained before ring reuse");

    // Model a later successful signal only. This shared-event threshold
    // observation is not a safe terminal for the old SOURCE reservation.
    require(sim.ring().arm_sequence(65),
            "later generation could not reuse the modeled ring event");
    sim.ring().signal_sequence(65);
    require(sim.ring().value(event_key(1).slot) == 2 &&
                oldConsumer.consumer == ConsumerState::completed &&
                old.sourcePayloadUnsafe &&
                sim.pending_dispatches() == 1 && !sim.native_source_can_advance(),
            "later generation did not release old wait or unsafe payload was not tracked");
    sim.consumer_completion(oldConsumer);
    require(oldConsumer.drawable == DrawableState::released &&
                sim.pending_dispatches() == 1 && !sim.native_source_can_advance(),
            "released old wait did not retire its retained drawable");
    std::cout << "PASS-AS-MODEL-OBSERVATION (hazard reproduced): sequence 65 generation 2 "
                 "releases sequence 1 generation 1 wait, but old payload is unsafe and the "
                 "SOURCE reservation still blocks native progress\n";
}

void test_native_source_progress_after_pre_admission_failure() {
    RecoverySimulation sim;
    Attempt failedBeforeAdmission{.sourceSequence = 40, .epoch = sim.epoch(),
                                  .callbackEpoch = sim.epoch()};
    sim.producer_error_before_admission(failedBeforeAdmission);
    require(sim.pending_dispatches() == 0 && sim.native_source_can_advance(),
            "pre-admission failure unexpectedly left a pending FG dispatch");
    require(sim.present_native_source(41) && sim.native_source_presentations() == 1 &&
                sim.pending_dispatches() == 0,
            "healthy native SOURCE did not advance after pre-admission failure");
    std::cout << "PASS (model check): healthy native SOURCE advances after pre-admission failure\n";
}

void test_source_ownership_terminal_transitions() {
    // Cover zero, current, older/newer colliding, and independent sequence
    // keys. Also exercise keys at the top of the sequence space.
    constexpr auto stride = R127_SOURCE_OWNERSHIP_CAPACITY;
    constexpr std::array keys{std::uint64_t{stride + 1}, UINT64_MAX - stride};
    for (auto key : keys) {
        for (auto owner : {R127SourceOwnerDirect, R127SourceOwnerSuppressed,
                           R127SourceOwnerDispatched, R127SourceOwnerTitleDispatched,
                           R127SourceOwnerLost}) {
            for (auto ordinal : {std::uint64_t{0}, std::uint64_t{1}, UINT64_MAX}) {
                R127SourceOwnershipTable initial{};
                require(R127SourceOwnershipSetIfUnknown(&initial, key, owner) == owner,
                        "empty ownership slot refused a valid sequence");
                if (ordinal)
                    require(R127SourceOwnershipSetPresentOrdinal(&initial, key, ordinal),
                            "ownership slot refused its first present ordinal");
                for (auto sequence : {std::uint64_t{0}, key, key - stride, key + stride, key - 1}) {
                    for (auto reportedOrdinal : {std::uint64_t{0}, std::uint64_t{1}, UINT64_MAX}) {
                        auto table = initial;
                        const bool expected = sequence == key && ordinal != 0 &&
                            reportedOrdinal == ordinal && owner == R127SourceOwnerSuppressed;
                        require((R127SourceOwnershipMarkLost(&table, sequence, reportedOrdinal) != 0)
                                    == expected,
                                "SOURCE loss did not require a matching suppressed sequence and ordinal");
                        auto finalOwner = expected ? R127SourceOwnerLost : owner;
                        require(R127SourceOwnershipRead(&table, key) == finalOwner &&
                                    R127SourceOwnershipPresentOrdinal(&table, key) == ordinal,
                                "SOURCE loss changed an unrelated owner or ordinal");
                        require(!R127SourceOwnershipMarkLost(&table, sequence, reportedOrdinal),
                                "SOURCE loss succeeded twice");
                        if (expected) {
                            require(!R127SourceOwnershipMarkDispatched(&table, key) &&
                                        !R127SourceOwnershipMarkTitleDispatched(&table, key) &&
                                        !R127SourceOwnershipUndoProvisional(&table, key),
                                    "lost SOURCE could still dispatch or roll back");
                        }
                        const bool outstanding = finalOwner == R127SourceOwnerDirect ||
                            finalOwner == R127SourceOwnerSuppressed;
                        require(R127SourceOwnershipSetIfUnknown(
                                    &table, key - stride, R127SourceOwnerDirect) == R127SourceOwnerUnknown,
                                "stale sequence took ownership of a newer slot");
                        require(R127SourceOwnershipSetIfUnknown(
                                    &table, key, R127SourceOwnerDirect) == finalOwner,
                                "a second ownership decision replaced the first");
                        require(R127SourceOwnershipSetIfUnknown(
                                    &table, key + stride, R127SourceOwnerSuppressed) ==
                                    (outstanding ? R127SourceOwnerUnknown : R127SourceOwnerSuppressed),
                                "ledger reuse disagreed with the preceding obligation state");
                        require(R127SourceOwnershipRead(&table, key) ==
                                    (outstanding ? finalOwner : R127SourceOwnerUnknown),
                                "ledger aliased distinct sequences that share a slot");
                    }
                }
            }
        }
    }
}

} // namespace

int main() {
    try {
        test_success_releases_once();
        test_producer_error_before_admission_is_title_direct();
        test_shared_event_allocation_failure_keeps_admission_without_ordering();
        test_admitted_failure_and_missing_signal_reproduce_retained_wait();
        test_retries_exhaust_three_drawables_and_requeue_same_source();
        test_late_completion_after_cancel_is_epoch_fenced();
        test_ring_wrap_unblocks_older_wait_and_marks_payload_unsafe();
        test_native_source_progress_after_pre_admission_failure();
        test_source_ownership_terminal_transitions();
    } catch (const std::exception& error) {
        std::cerr << "FAIL (simulation assertion): " << error.what() << '\n';
        return 1;
    }
    std::cout << "NOTE: deterministic policy-model observations only; no Metal GPU fault, "
                 "INTERNAL/MetalFX generation, or recovery behavior was exercised\n";
    return 0;
}
