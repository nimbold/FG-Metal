// Identical capture and completion traces for the legacy and live schedulers.
// A busy game frame is followed by a short one every two seconds. A second
// trace injects a long presentation-worker stall to test recovery.
#import "R123DisplayPump.h"
#include <stdio.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "cadence failed line %d: %s\n", __LINE__, #x); return 1; } } while (0)

static int replay(unsigned jitterMs, BOOL stall, uint64_t period, uint64_t wakeDelay, unsigned variableGpu) {
    const uint64_t h = 17241379, start = 1000000000, frames = 8700;
    R123DisplayPump *pump = [[R123DisplayPump alloc] initWithMaxDepth:8 halfPeriodNs:h];
    [pump setRuntimeEnabled:YES epoch:2];
    uint64_t ageSum = 0, maxAge = 0, sampleCount = 0;
    uint64_t seq = 1, ready = 2, prev = 0, longest = 0, shortest = UINT64_MAX;
    uint64_t now = 0, gaps = 0, bursts = 0, wsi = 0, lastSource = 0;
    BOOL stalled = NO;
    uint64_t lastComplete = 0;
    // Fixed workload for a thermally constrained renderer. Every 120 frames
    // cycle a spike from 40 to 60 ms. Include the following queue backlog.
    uint64_t lateSources = 0;
    for (unsigned step = 0; step < 6 * frames; ++step) {
        if (seq > frames && !pump.depth) break;
        const uint64_t capture = seq <= frames ? start + (seq - 1) * period +
            (seq % 58 == 0 ? jitterMs * 1000000ULL : 0) : UINT64_MAX;
        // A 38 ms spike followed by work above the old 17.24 ms guard.
        // Model serial GPU completion, including the delay to the next pair.
        const uint64_t cost = variableGpu == 3 ?
            (ready % 120 == 0 ? (40 + (ready / 120) % 21) * 1000000ULL : 20000000) :
            variableGpu == 4 ? 11000000 : !variableGpu ? 16000000 :
            ready % 1740 == 176 ? 38000000 : (variableGpu == 2 || ready % 290 < 220) ? 20000000 : 13000000;
        const uint64_t arrival = start + (ready - 1) * period +
            (ready % 58 == 0 ? jitterMs * 1000000ULL : 0);
        const uint64_t complete = ready < seq ? MAX(lastComplete, arrival) + cost : UINT64_MAX;
        uint64_t tick = pump.nextSlotNs ? MAX(now, pump.nextSlotNs + wakeDelay) : UINT64_MAX;
        if (stall && !stalled && tick != UINT64_MAX && tick >= start + 500 * h)
            tick = start + 506 * h;
        now = MIN(tick, MIN(capture, complete));
        if (capture <= tick && capture <= complete) {
            CHECK([pump enqueueSource:seq appFrameId:seq payload:@1 atNs:capture]);
            if (seq == 1) [pump primeAtNs:capture];
#if defined(FGMETAL_R217) && !defined(OLD_PUMP)
            else CHECK([pump beginGenerationForA:seq-1 b:seq runtimeEpoch:2 nowNs:capture]);
#endif
            ++seq;
        } else if (complete <= tick) {
            [pump resolveInternalForA:ready - 1 b:ready internalPresentId:ready
                              payload:@2 atNs:complete runtimeEpoch:2];
            lastComplete = complete;
            ++ready;
        } else {
            if (stall && tick >= start + 506 * h) stalled = YES;
            R123DisplayItem *item = nil, *miss = nil;
            [pump takeForSlotAtNs:tick outItem:&item outMissed:&miss];
            if (!item) continue;
            if (item.kind == R123ItemKindSource) {
                CHECK(item.seqB == ++lastSource);
                if (lastSource > 30) {
                    const uint64_t age = tick - item.enqueueNs;
                    lateSources += age >= 70000000;
                    ageSum += age;
                    maxAge = MAX(maxAge, age);
                    ++sampleCount;
                }
            }
            CHECK([pump markItemDispatched:item wsiIdentity:++wsi]);
            if (prev && tick > start + 50 * h) {
                uint64_t gap = tick > prev ? tick - prev : 0;
                longest = MAX(longest, gap);
                shortest = MIN(shortest, gap);
                gaps += gap >= 50000000;
                bursts += gap < h / 2;
            }
            prev = tick;
        }
    }
    CHECK(sampleCount);
    printf("variableGpu=%u missed=%llu lateSources=%llu ", variableGpu, pump.deadlineMisses, lateSources);
    printf("wakeMs=%.1f meanAgeMs=%.2f maxAgeMs=%.2f ", wakeDelay / 1e6,
           ageSum / (1e6 * sampleCount), maxAge / 1e6);
    printf("periodMs=%.3f jitterMs=%u stall=%d sources=%llu internal=%llu minMs=%.3f maxMs=%.3f gaps50ms=%llu bursts=%llu\n",
        period / 1e6, jitterMs, stall, lastSource, pump.presentedInternal, shortest / 1e6, longest / 1e6, gaps, bursts);
    CHECK(lastSource == frames && !pump.activeSourceReservations && !pump.droppedSource);
#if defined(FGMETAL_R217) && !defined(BENCH_BASELINE)
    if (variableGpu == 3) {
        // Baseline lost 66 midpoints. Keep at least half of those without
        // sacrificing sources, creating bursts or a 50 ms presentation gap.
        CHECK(pump.deadlineMisses <= 33 && pump.presentedInternal + pump.deadlineMisses == frames - 1);
        CHECK(!bursts && !gaps && !lateSources && maxAge <= 70000000 && longest <= 45000000);
        return 0;
    }
    if (!stall && !jitterMs) {
        CHECK(maxAge <= 55000000);
        if (variableGpu == 4) CHECK(ageSum / sampleCount <= 33000000);
        if (!variableGpu) CHECK(ageSum / sampleCount <= 39000000);
    }
    CHECK(!bursts && gaps == (unsigned)stall);
    if (!stall) {
        CHECK(pump.presentedInternal == frames - 1);
        CHECK(longest <= (jitterMs || variableGpu ? 2 * h : period / 2 + h / 8));
    }
#endif
    return 0;
}

#if defined(FGMETAL_R217) && !defined(BENCH_BASELINE)
static uint64_t monotonicNs(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ULL + t.tv_nsec;
}

typedef enum { BeforeWait, DuringWait, Disable, Expire, ClaimedExpire } WaitCase;
static int checkWait(WaitCase scenario) {
    // Stretch the wait budget in threaded cases so the test can distinguish
    // a real signal from sleeping all the way to the fallback deadline.
    const BOOL expires = scenario == Expire || scenario == ClaimedExpire;
    const BOOL claimed = scenario == DuringWait || scenario == Disable || scenario == ClaimedExpire;
    const uint64_t h = expires ? 10000000 : 200000000;
    R123DisplayPump *pump = [[R123DisplayPump alloc] initWithMaxDepth:8 halfPeriodNs:h];
    [pump setRuntimeEnabled:YES epoch:2];
    uint64_t t = monotonicNs();
    CHECK([pump enqueueSource:1 appFrameId:1 payload:@1 atNs:t - 3 * h - h / 2]);
    CHECK([pump enqueueSource:2 appFrameId:2 payload:@2 atNs:t - h - h / 2]);
    [pump primeAtNs:t - 3 * h - h / 2];
    R123DisplayItem *item = nil, *miss = nil;
    CHECK([pump takeForSlotAtNs:t - h outItem:&item outMissed:&miss] == R123TickPresented);
    CHECK([pump markItemDispatched:item wsiIdentity:1]);
    CHECK(![pump beginGenerationForA:1 b:2 runtimeEpoch:1 nowNs:t]);
    CHECK(![pump beginGenerationForA:1 b:3 runtimeEpoch:2 nowNs:t]);
    if (claimed) {
        CHECK([pump beginGenerationForA:1 b:2 runtimeEpoch:2 nowNs:t]);
        CHECK(![pump beginGenerationForA:1 b:2 runtimeEpoch:2 nowNs:t]);
    }
    CHECK([pump takeForSlotAtNs:t outItem:&item outMissed:&miss] == R123TickIdle);
    uint64_t deadline = pump.nextSlotNs;
    if (claimed) {
        CHECK(deadline == t + h + h / 2);
    } else {
        CHECK(deadline == t + h);
    }
    CHECK([pump hasPendingPlaceholderForA:1 b:2 runtimeEpoch:2 nowNs:deadline - 1]);
    CHECK(![pump hasPendingPlaceholderForA:1 b:2 runtimeEpoch:2 nowNs:deadline]);
    if (expires) {
        // A late completion can win the mutex before the sleeping worker.
        CHECK(![pump resolveInternalForA:1 b:2 internalPresentId:1 payload:@3
                                    atNs:deadline runtimeEpoch:2]);
    }
    if (scenario == BeforeWait) {
        CHECK([pump resolveInternalForA:1 b:2 internalPresentId:1 payload:@3 atNs:t + 1 runtimeEpoch:2]);
        CHECK(![pump waitForDeferredMidpoint] && pump.nextSlotNs == t + 1);
    } else if (expires) {
        CHECK([pump waitForDeferredMidpoint] && monotonicNs() >= deadline);
    } else {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5000000),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (scenario == Disable) [pump beginSourceOnlyEpoch:3];
            else [pump resolveInternalForA:1 b:2 internalPresentId:1 payload:@3
                                     atNs:monotonicNs() runtimeEpoch:2];
            dispatch_semaphore_signal(done);
        });
        [pump waitForDeferredMidpoint];
        CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 100000000)) == 0);
        CHECK(monotonicNs() < deadline && pump.nextSlotNs < deadline);
    }
    R123TickOutcome out = [pump takeForSlotAtNs:MAX(pump.nextSlotNs,monotonicNs())
                                      outItem:&item outMissed:&miss];
    CHECK(out == (expires ? R123TickMissedInternal : R123TickPresented));
    CHECK((miss != nil) == expires);
    CHECK(![pump resolveInternalForA:1 b:2 internalPresentId:1 payload:@3 atNs:t runtimeEpoch:2]);
    if (scenario == BeforeWait || scenario == DuringWait) {
        CHECK(item.kind == R123ItemKindInternal && [pump markItemDispatched:item wsiIdentity:2]);
        CHECK([pump takeForSlotAtNs:pump.nextSlotNs outItem:&item outMissed:&miss] == R123TickPresented);
    }
    CHECK(item.kind == R123ItemKindSource && item.seqB == 2);
    CHECK([pump markItemDispatched:item wsiIdentity:3]);
    CHECK(!pump.activeSourceReservations && pump.presentedSource == 2 && !pump.droppedSource);
    return 0;
}
#endif

int main(void) {
    @autoreleasepool {
#if defined(FGMETAL_R217) && !defined(BENCH_BASELINE)
        CHECK(!checkWait(BeforeWait) && !checkWait(DuringWait) &&
              !checkWait(Disable) && !checkWait(Expire) && !checkWait(ClaimedExpire));
#endif
        const uint64_t nominal = 2 * 17241379ULL;
        return replay(0, NO, nominal, 0, NO) || replay(19, NO, nominal, 0, NO) ||
               replay(19, YES, nominal, 0, NO) || replay(0, NO, 40000000, 0, NO) ||
               replay(0, NO, nominal, 3000000, NO) || replay(0, NO, nominal, 8000000, NO) ||
               replay(0, NO, nominal, 0, YES) || replay(0, NO, nominal, 3000000, YES) ||
               replay(0, NO, nominal, 0, 2) || replay(0, NO, nominal, 0, 4) ||
               replay(0, NO, nominal, 0, 3) || replay(0, NO, nominal, 3000000, 3) ||
               replay(0, NO, nominal, 8000000, 3);
    }
}
