// Included by the observer after the pump, capture and epoch helpers.
// The capture queue owns source history. Publication to the pump is still
// serialized with OFF and source loss by r123ResolveInternal.
static FGMetalSourceTime r217PreviousTime;
static uint64_t r217Generated, r217Accepted, r217Failed, r217Seeded, r217Skipped;
static uint64_t r217FailureEpoch, r217FailureStreak;
static uint64_t r217GpuSamples, r217GpuTotalNs;

static void r217Prepare(id<MTLDevice> device, NSUInteger width, NSUInteger height, MTLPixelFormat format) {
    if (!device || width < 64 || height < 64 ||
        (format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatRGBA8Unorm)) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_set_specific(captureProcessingQueue, &r217QueueKey, &r217QueueKey, NULL);
        dispatch_async(captureProcessingQueue, ^{
            @autoreleasepool {
                NSError *error = nil;
                r217Provider = [[FfxMetalFXLiveProvider alloc] initWithDevice:device
                    width:width height:height error:&error];
                if (!r217Provider) {
                    logLine("R217_BACKEND=FAILED reason=%s", error.localizedDescription.UTF8String);
                    return;
                }
                [r217Provider configureAutoVrrPacing:YES];
                r217Hud = [[R164HudProtectContext alloc]
                    initWithEnabled:R164HudProtectEnabledFromEnv()
                    letterboxEnabled:R169LetterboxProtectEnabledFromEnv()
                    soulsEnabled:R184SoulsProtectEnabledFromEnv()
                    logger:^(NSString *line) { logLine("%s", line.UTF8String); }];
                if (!r217Hud.enabled || !r217Hud.letterboxEnabled || !r217Hud.soulsEnabled ||
                    ![r217Hud ensurePipelinesForDevice:device error:&error]) {
                    logLine("R217_BACKEND=FAILED reason=%s", error.localizedDescription.UTF8String ?:
                        "missing-required-HUD-configuration");
                    return;
                }
                // MetalFX allocates stream state lazily on first submit. Pay
                // that cost off the game thread before admitting live pairs.
                // Separate handles avoid the repeated-texture shortcut.
                @autoreleasepool {
                    MTLTextureDescriptor *desc = [MTLTextureDescriptor
                        texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
                    desc.storageMode = MTLStorageModeShared;
                    desc.usage = MTLTextureUsageShaderRead;
                    id<MTLTexture> a = [device newTextureWithDescriptor:desc];
                    id<MTLTexture> b = [device newTextureWithDescriptor:desc];
                    if (!a || !b) {
                        logLine("R217_BACKEND=FAILED reason=warmup-allocation");
                        return;
                    }
                    NSMutableData *row = [NSMutableData dataWithLength:width * 4];
                    for (NSUInteger y = 0; y < height; ++y) {
                        MTLRegion region = MTLRegionMake2D(0, y, width, 1);
                        [a replaceRegion:region mipmapLevel:0 withBytes:row.bytes bytesPerRow:width * 4];
                        [b replaceRegion:region mipmapLevel:0 withBytes:row.bytes bytesPerRow:width * 4];
                    }
                    const FGMetalSourceTime start = {1, 1, 1}, end = {2, 34482760, 1};
                    id<MTLTexture> warm = [r217Provider generateFrom:a to:b startTime:start
                        endTime:end encodeOutput:nil gpuNs:NULL error:&error];
                    [r217Provider invalidateHistory];
                    if (!warm) {
                        logLine("R217_BACKEND=FAILED reason=warmup detail=%s",
                            error.localizedDescription.UTF8String ?: "no-output");
                        return;
                    }
                }
                logLine("R217_BACKEND=READY engine=FFX_METALFX flow=v5 scd=GPU "
                        "hud=separable+automatic temporal=continuous-source-blend motionRecovery=1 initialLeadSlots=2.5 adaptiveLead=1 midpointWake=completion "
                        "bars=%d letterbox=%d souls=%d pacing=auto-vrr outputCap=%.2f "
                        "sourceCap=%.2f size=%lux%lu",
                    r217Hud.enabled, r217Hud.letterboxEnabled, r217Hud.soulsEnabled,
                    r217Provider.outputCap, r217Provider.outputCap / 2,
                    (unsigned long)width, (unsigned long)height);
                __atomic_store_n(&r217Ready, YES, __ATOMIC_RELEASE);
            }
        });
    });
}

static void r217Summary(void) {
    if (!__atomic_load_n(&r217Ready, __ATOMIC_ACQUIRE)) return;
    const R123DiagnosticSnapshot pump = [r123Pump diagnosticSnapshotAtNs:r105NowNs()];
    logLine("R217_SUMMARY engine=FFX_METALFX generated=%llu pumpAccepted=%llu "
            "failed=%llu skippedExpiredOrMissing=%llu skippedBusy=%llu seeds=%llu gpuSamples=%llu combinedGpuTotalNs=%llu "
            "sourcePresented=%llu internalPresented=%llu droppedSource=%llu "
            "droppedInternal=%llu deadlineMisses=%llu outputCap=%.2f",
        (unsigned long long)__atomic_load_n(&r217Generated, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r217Accepted, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r217Failed, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r217Skipped, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r122PairsSkippedBusy, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r217Seeded, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r217GpuSamples, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&r217GpuTotalNs, __ATOMIC_RELAXED),
        (unsigned long long)pump.presentedSource, (unsigned long long)pump.presentedInternal,
        (unsigned long long)pump.sourceDropped, (unsigned long long)pump.internalDropped,
        (unsigned long long)pump.deadlineMisses, r217Provider.outputCap);
    r217ReportIntervals();
    logLine("%s", r217Hud.summaryLine.UTF8String);
    logLine("%s", r217Hud.r169SummaryLine.UTF8String);
    logLine("%s", r217Hud.r184SoulsSummaryLine.UTF8String);
}

static BOOL r217Current(uint64_t epoch) {
    return r127RuntimeCanGenerate() && r127RuntimeEpochSnapshot() == epoch;
}

static void r217Generate(id<MTLTexture> source, uint64_t sequence, uint64_t ordinal,
                         uint64_t presentNs, uint64_t epoch, uint64_t entryNs) {
    if (!r217Current(epoch) || !ordinal || !presentNs ||
        !__atomic_load_n(&r217Ready, __ATOMIC_ACQUIRE)) return;
    const FGMetalSourceTime now = {ordinal, presentNs, epoch};
    const FGMetalSourceTime prior = r217PreviousTime;
    const uint64_t a = previousCaptureSequence;
    id<MTLTexture> previous = previousCaptureSource;
    if (prior.epoch == epoch && ordinal <= prior.ordinal) return;
    const BOOL adjacent = previous && a != sequence && prior.epoch == epoch &&
        r132OrdinalIsAdjacent(prior.ordinal, ordinal) && presentNs > prior.timestampNs &&
        previous.device == source.device && previous.width == source.width &&
        previous.height == source.height && previous.pixelFormat == source.pixelFormat;
    BOOL hasHistory = NO;
    if (!adjacent || ![r123Pump beginGenerationForA:a b:sequence
                            runtimeEpoch:epoch nowNs:entryNs]) {
        if (adjacent) __atomic_add_fetch(&r217Skipped, 1, __ATOMIC_RELAXED);
        [r217Provider invalidateHistory];
        __atomic_store_n(&r217HasHistory, NO, __ATOMIC_RELEASE);
        __atomic_add_fetch(&r217Seeded, 1, __ATOMIC_RELAXED);
    } else {
        r134NoteGenerationStart(a, sequence, entryNs);
        NSError *error = nil;
        uint64_t gpuNs = 0;
        __block id<MTLTexture> protected = nil;
        id<MTLTexture> result = [r217Provider generateFrom:previous to:source
            startTime:prior endTime:now
            encodeOutput:^(id<MTLCommandBuffer> cb, id<MTLTexture> output) {
                if (!r217Current(epoch) || ![r123Pump hasPendingPlaceholderForA:a
                        b:sequence runtimeEpoch:epoch nowNs:r105NowNs()]) {
                    [r217Hud recordDeadlineOrEpochSkip];
                    return;
                }
                protected = [r217Hud encodeOwnedOutputOnCommandBuffer:cb sourceA:previous
                    sourceB:source internalM:output error:NULL];
            } gpuNs:&gpuNs error:&error];
        if (!result) {
            if (protected) [r217Hud recordEncodeOrCompletionError];
            if (epoch != r217FailureEpoch) {
                r217FailureEpoch = epoch;
                r217FailureStreak = 0;
            }
            if (++r217FailureStreak >= 3 || error.code == FGMetalLiveGpuTimeout) {
                logLine("R217_BACKEND=FAILSAFE_OFF epoch=%llu reason=%s",
                    (unsigned long long)epoch, error.localizedDescription.UTF8String ?: "no-output");
                r127ApplyTransition("OFF", UINT64_MAX, 0, NO, epoch);
            }
            if (__atomic_add_fetch(&r217Failed, 1, __ATOMIC_RELAXED) <= 8)
                logLine("R217_BACKEND=PAIR_FAILED b=%llu reason=%s",
                    (unsigned long long)sequence, error.localizedDescription.UTF8String ?: "no-output");
            [r217Provider invalidateHistory];
            __atomic_store_n(&r217HasHistory, NO, __ATOMIC_RELEASE);
        } else {
            r217FailureStreak = 0;
            if (gpuNs) {
                r217Measure(R217GenerationGpu, epoch, sequence, gpuNs);
                __atomic_add_fetch(&r217GpuTotalNs, gpuNs, __ATOMIC_RELAXED);
                __atomic_add_fetch(&r217GpuSamples, 1, __ATOMIC_RELAXED);
            }
            const uint64_t iid = __atomic_add_fetch(&r217Generated, 1, __ATOMIC_RELAXED);
            const BOOL offer = r217Current(epoch) &&
                !r127ConsumeFaultForGeneratedFrame(epoch, a, sequence, iid);
            const BOOL accepted = offer &&
                r123ResolveInternal(a, sequence, protected ?: result, iid, epoch);
            if (accepted) __atomic_add_fetch(&r217Accepted, 1, __ATOMIC_RELAXED);
            if (protected) {
                if (offer) [r217Hud recordCompletedAndOfferedToPumpAccepted:accepted];
                else [r217Hud recordCompletedWithoutPumpOffer];
            }
            if (iid <= 8)
                logLine("R217_BACKEND=PAIR a=%llu b=%llu combinedGpuNs=%llu protected=%d accepted=%d",
                    (unsigned long long)a, (unsigned long long)sequence,
                    (unsigned long long)gpuNs, protected != nil, accepted);
            hasHistory = YES;
        }
    }
    pthread_mutex_lock(&r127RuntimeLock);
    const BOOL current = r217Current(epoch);
    if (current) {
        previousCaptureSource = source;
        previousCaptureSequence = sequence;
        previousCapturePresentOrdinal = ordinal;
        r217PreviousTime = now;
    }
    __atomic_store_n(&r217HasHistory, current && hasHistory, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&r127RuntimeLock);
    if (!current) [r217Provider invalidateHistory];
}
