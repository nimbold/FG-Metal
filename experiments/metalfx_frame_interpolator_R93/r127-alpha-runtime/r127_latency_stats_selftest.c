#include "R127LatencyStats.h"

#include <assert.h>
#include <stdio.h>

int main(void) {
    const uint64_t empty[] = {0};
    const uint64_t one[] = {42000};
    const uint64_t even[] = {10000, 20000, 30000, 40000};
    const uint64_t odd[] = {10000, 20000, 30000, 40000, 50000};

    assert(r127MedianNs(NULL, 0) == 0);
    assert(r127NearestRankNs(NULL, 0, 90) == 0);
    assert(r127MedianNs(empty, 0) == 0);
    assert(r127MedianNs(one, 1) == 42000);
    assert(r127NearestRankNs(one, 1, 99) == 42000);

    assert(r127MedianNs(even, 4) == 25000);
    assert(r127NearestRankNs(even, 4, 50) == 20000);
    assert(r127NearestRankNs(even, 4, 90) == 40000);
    assert(r127NearestRankNs(even, 4, 99) == 40000);
    assert(r127NearestRankNs(even, 4, 0) == 10000);
    assert(r127NearestRankNs(even, 4, 101) == 40000);

    assert(r127MedianNs(odd, 5) == 30000);
    assert(r127NearestRankNs(odd, 5, 90) == 50000);
    assert(r127NearestRankNs(odd, 5, 99) == 50000);

    assert(r127ClassifyLogLine("R101_WSI_DISPLAYED origin=SOURCE wsiPresentId=7") ==
           R127LogHealthyFrame);
    assert(r127ClassifyLogLine("R123_SOURCE_PRESENT=SUPPRESSED seq=42") ==
           R127LogHealthyFrame);
    assert(r127ClassifyLogLine("DRAWABLE_COMMAND_CORRELATED pid=1 seq=9") ==
           R127LogHealthyFrame);
    assert(r127ClassifyLogLine("R108_TITLE_CRITICAL_PATH_ASSERTION=PASS source=valid") ==
           R127LogHealthyFrame);
    assert(r127ClassifyLogLine("R123_SLOT_MISSED pair=3->4") == R127LogResidual);
    assert(r127ClassifyLogLine("R123_SLOT_IDLE slotNs=12") == R127LogResidual);
    assert(r127ClassifyLogLine("R123_SLOT_ABORTED reason=copy-failed") ==
           R127LogAnomaly);
    assert(r127ClassifyLogLine("R101_WSI_DISPLAYED origin=SOURCE error=timeout") ==
           R127LogAnomaly);
    assert(r127ClassifyLogLine("R127_RUNTIME_TRANSITION requestId=9 epoch=4 from=OFF to=ON") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R130_RUNTIME_DISABLE=COMPLETE requestId=9 epoch=4 boundary=12") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R127_RUNTIME_STATE=FINAL requestId=9 mode=0 epoch=4") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE_CONTROL=READY pid=99 session=token defaultArmed=0") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE_CONTROL=DISABLED reason=configuration-unavailable") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE_ARM=ACCEPTED epoch=4 maxGroups=3") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE=ABORT reason=source-producer-failed") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE=DISARMED reason=group-limit-reached") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE=SUMMARY eligible=3 admitted=1 skippedBusy=2 completed=1 exported=1 invalidated=0 readbackFailures=0 timeouts=0 capacityRefusals=0") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE_GROUP=WRITTEN index=1 rawRegions=6") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R157_CAPTURE_ARM=REJECTED reason=request-invalid") ==
           R127LogAnomaly);
    assert(r127ClassifyLogLine("R157_CAPTURE_ARM=IGNORED reason=one-shot-arm-already-consumed") ==
           R127LogUnclassifiedEvent);
    assert(r127ClassifyLogLine("R108_METALFX_TRANSITION previousSourceSequence=5 currentSourceSequence=6 result=SUCCESS") ==
           R127LogHealthyFrame);
    assert(r127ClassifyLogLine("NEW_FRAME_EVENT seq=12 status=ok") ==
           R127LogUnclassifiedEvent);
    assert(r127ClassifyLogLine("R127_STALE_CALLBACK_REJECTED epoch=3") ==
           R127LogAnomaly);
    assert(r127ClassifyLogLine("R108_SOURCE_SEQUENCE_GAP previous=4 current=8") ==
           R127LogAnomaly);
    assert(r127ClassifyLogLine("NEW_FRAME_EVENT seq=13 result=INVALID") ==
           R127LogAnomaly);
    assert(r127ClassifyLogLine("R126_SELF_PRESENT_GATE=ARMED") == R127LogAlways);
    assert(r127ClassifyLogLine("R115_TUPLE_STATE generation=2 pair=8->9") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R127_RUNTIME_EPOCH_READY epoch=4") == R127LogAlways);
    assert(r127ClassifyLogLine("R127_PUMP_THREAD_QOS configured=UNSPECIFIED actual=DEFAULT") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R127_GENERATION_RECOVERED pair=9->10") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R137_TRACE outage=1 index=0 event=PUMP_TICK") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R137_OUTAGE_SUMMARY reason=runtime-off") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R123_PUMP_SUMMARY=COMPLETE sourceEnqueued=10") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R127_LATENCY_SUMMARY kind=source count=10") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R127_LATENCY_CLOCK_CHECK sourceCallbacks=10") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R124_TEST_SUMMARY=COMPLETE mode=0") ==
           R127LogHealthyFrame);

    assert(r127ClassifyLogLine("R127_UNKNOWN_DIAGNOSTIC no-frame-id=1") ==
           R127LogUnclassifiedEvent);

    // R164 bounded lifecycle, terminal summary, bounded bypass, and log-failure
    // records must survive exhausted unclassified-event budgets, while
    // hypothetical per-frame R164 records must NOT be promoted to R127LogAlways.
    assert(r127ClassifyLogLine("R164_HUD_PROTECT=STATE enabled=1 mode=bars-only roiRef=85,80,310,65@1470x956 featherPx=4 control=startup-env-only") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R164_HUD_PROTECT=SUMMARY enabled=1 considered=10 eligible=10 encoded=10 completed=10 offeredToPump=10 pumpAccepted=9 pumpRejected=1 safeBypass=0 skippedDisabled=0 skippedInvalidInput=0 skippedDeadlineOrEpoch=0 encodeOrCompletionErrors=0") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R164_HUD_PROTECT=BYPASS reason=nil-command-buffer-or-texture") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R164_HUD_PROTECT=SUMMARY_ENCODE_FAILED") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R164_HUD_PROTECT_LOG_FAILED") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R164_HUD_PROTECT=FRAME seq=12 status=ok") ==
           R127LogUnclassifiedEvent);
    assert(r127ClassifyLogLine("R169_LETTERBOX_PROTECT=STATE enabled=1 mode=validated-1472x956-1470x956-whole-band topRows=64 botRows=64 blackEps=0.0020 alpha=avg-ab control=startup-env-only") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R169_LETTERBOX_PROTECT=SUMMARY enabled=1 considered=10 eligible=10 eligible1472=1 eligible1470=9 encoded=10 completed=10 bandsEligible=20 bandsCleared=19 topCleared=10 botCleared=9 bandsRefusedNonBlack=1 topRefused=0 botRefused=1 safeBypass=0 skippedDisabled=0 skippedDeadlineOrEpoch=0 encodeOrCompletionErrors=0 bypassDim=0 bypassFormat=0 bypassUsage=0 bypassPipeline=0 bypassBuffer=0 bypassEncoder=0") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R169_LETTERBOX_PROTECT=BYPASS reason=unsupported-geometry size=1280x720 expected=1472x956|1470x956") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R169_LETTERBOX_PROTECT=SUMMARY_ENCODE_FAILED") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R169_LETTERBOX_PROTECT_LOG_FAILED") ==
           R127LogAlways);
    assert(r127ClassifyLogLine("R169_LETTERBOX_PROTECT=FRAME seq=12 status=ok") ==
           R127LogUnclassifiedEvent);
    assert(r127ClassifyLogLine("R171_STAGE_BREADCRUMBS reason=periodic nextDrawableEnter=10 nextDrawableInFlight=0 nextDrawableNil=0 commitEnter=10 commitInFlight=0 presentEnter=10") ==
           R127LogAlways);

    puts("R127_DIAGNOSTICS_SELFTEST=PASS cases=56 percentile=nearest-rank median=even-safe log-policy=bounded-default-errors-preserved r137=always r164=bounded-always r171=breadcrumbs-always");
    return 0;
}
