// Use the shipped generation, epoch, HUD and display pump code without installing
// process hooks, touching the runtime command file, or starting a game.
#define FGMETAL_OBSERVER_UNIT_TEST 1
#import "observer-title-inprocess-r127.m"
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "failed line %d: %s\n", __LINE__, #x); return 1; } } while (0)

static id<MTLTexture> sourceImage(id<MTLDevice> device, int shift) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:1470 height:956 mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    NSMutableData *data = [NSMutableData dataWithLength:1470 * 956 * 4];
    uint32_t *p = data.mutableBytes;
    for (int y = 0; y < 956; ++y)
        for (int x = 0; x < 1470; ++x)
            *p++ = y < 64 || y >= 892 ? 0xff000000 :
                0xff000000 | (((x + shift) ^ y) & 255) * 0x010101;
    [texture replaceRegion:MTLRegionMake2D(0, 0, 1470, 956) mipmapLevel:0
                 withBytes:data.bytes bytesPerRow:1470 * 4];
    return texture;
}

static int checkControl(void) {
    char command[24], contents[96], dir[] = "/tmp/r217-control.XXXXXX";
    uint64_t rid = 0;
    CHECK(r127ParseControl("ON 123\n", command, &rid) && rid == 123);
    CHECK(r127ParseControl("OFF 124", command, &rid) && rid == 124);
    for (NSString *bad in @[@"ON -1", @"ON +1", @"ON 0", @"ON 18446744073709551616",
                             @"ON 1 OFF", @"ON1", @"UNKNOWN 1"])
        CHECK(!r127ParseControl(bad.UTF8String, command, &rid));
    CHECK(mkdtemp(dir));
    char path[128];
    snprintf(path, sizeof(path), "%s/control", dir);
    CHECK(mkfifo(path, 0600) == 0);
    CHECK(!r127TakeControlFile(path, contents, sizeof(contents)));
    CHECK(symlink("/dev/null", path) == 0);
    CHECK(!r127TakeControlFile(path, contents, sizeof(contents)));
    char data[128] = "ON 1\0OFF 2";
    const size_t sizes[] = {sizeof(data), 10, 4};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
        const size_t n = sizes[i];
        int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
        CHECK(fd >= 0 && write(fd, data, n) == (ssize_t)n);
        close(fd);
        CHECK(r127TakeControlFile(path, contents, sizeof(contents)) == (n == 4));
    }
    CHECK(rmdir(dir) == 0);
    pthread_mutex_lock(&r127ControlLock);
    r127PollRuntimeRequestsFromThread(0, NO);
    pthread_mutex_unlock(&r127ControlLock);
    return 0;
}

#include "AirTest.inc"

int main(int argc, char **argv) {
    @autoreleasepool {
        CHECK(r127RuntimeModeSnapshot() == R127RuntimeModeOff);
        CHECK(r127ClassifyLogLine("R217_COVERAGE epoch=2") == R127LogAlways);
        r217TrackDispatch(1, NO, 1, 1);
        r217TrackDispatch(1, NO, 2, 2);
        r217TrackDispatch(1, NO, 3, 3);
        r217TrackDispatch(1, YES, 3, 4);
        r217TrackDispatch(1, NO, 4, 4);
        CHECK(r217Coverage.pairs == 3 && r217Coverage.covered == 1 &&
              r217Coverage.longest == 2 && !r217Coverage.run);
        CHECK(r127ClassifyLogLine("R217_INTERVAL stage=displayGap") == R127LogAlways);
        r217Measure(R217Display, 2, 1, 100000000);
        r217Measure(R217Display, 2, 2, 150000000);
        r217Measure(R217Display, 2, 1, 110000000);
        r217Measure(R217Display, 5, 3, 900000000);
        r217Measure(R217Display, 2, 4, 920000000);
        r217Measure(R217Display, 5, 5, 1000000000);
        R217Interval timing = r217Intervals[R217Display];
        CHECK(timing.samples == 2 && timing.over50 == 2 && timing.over100 == 1 &&
              timing.maxSequence == 5 && timing.late == 2);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (argc == 2 && !strcmp(argv[1], "--air")) return airTest(device);
        CHECK(device && r123PumpEnabled() && !checkControl());
        captureProcessingQueue = dispatch_queue_create("test.r217", DISPATCH_QUEUE_SERIAL);
        r217Prepare(device, 1470, 956, MTLPixelFormatBGRA8Unorm);
        dispatch_sync(captureProcessingQueue, ^{});
        if (!R184SoulsProtectEnabledFromEnv()) {
            CHECK(!r217Ready && !r217Generated);
            puts("PASS R217 incomplete profile refused");
            return 0;
        }
        __block BOOL internal = NO;
        dispatch_sync(captureProcessingQueue, ^{ internal = r217InternalMetalCall(); });
        CHECK(internal && !r217InternalMetalCall());
        CHECK(r217Ready && r217Provider.outputCap > 0 && !r217Provider.historyValid && !r217Generated);
        CHECK(r123HalfPeriodNs() == (uint64_t)llround(1e9 / r217Provider.outputCap));
        CHECK(r217Hud.enabled && r217Hud.soulsEnabled && r217Hud.letterboxEnabled);
        id<MTLTexture> a = sourceImage(device, 0), b = sourceImage(device, 4);
        CHECK(a && b);
        r127EnableBoundaryResolved = YES;
        r127MinimumSourceSequence = 1;
        r123WorkerReady = YES;
        r127RuntimeMode = R127RuntimeModeGenerating;
        r127RuntimeEpoch = 2;
        r123Pump = [[R123DisplayPump alloc] initWithMaxDepth:8 halfPeriodNs:r123HalfPeriodNs()];
        [r123Pump setRuntimeEnabled:YES epoch:2];
        for (uint64_t i = 1; i <= 4; ++i) {
            id<MTLTexture> texture = (i & 1) ? a : b;
            const uint64_t t = r105NowNs();
            CHECK([r123Pump enqueueSource:i appFrameId:i payload:texture atNs:t]);
            processCapturedFrame(i, 0, texture.pixelFormat, texture, device,
                @"test", YES, 2, i, i * 34482759);
        }
        r217Summary();
        R164HudProtectStats hud = r217Hud.snapshotStats;
        printf("generated=%llu accepted=%llu failed=%llu hud=%llu bands=%llu souls=%llu gpuNs=%llu\n",
            r217Generated, r217Accepted, r217Failed, hud.completed, hud.r169Completed,
            hud.r184SoulsCompleted, r217GpuTotalNs);
        CHECK(r217Generated == 3 && r217Accepted == 3 && r217Failed == 0);
        CHECK(hud.completed && hud.r169Completed && hud.r184SoulsCompleted);
        CHECK(!hud.encodeOrCompletionErrors && !hud.r169EncodeOrCompletionErrors &&
              !hud.r184SoulsEncodeOrCompletionErrors);
        CHECK(!realFrameProvider && !r108ComputeQueue);
        uint64_t t = r105NowNs();
        [r123Pump primeAtNs:t];
        t = MAX(t, r123Pump.nextSlotNs);
        for (uint64_t i = 1; i <= 7; ++i) {
            R123DisplayItem *item = nil, *miss = nil;
            CHECK([r123Pump takeForSlotAtNs:t outItem:&item outMissed:&miss] == R123TickPresented);
            CHECK(item && !miss && item.kind == ((i & 1) ? R123ItemKindSource : R123ItemKindInternal));
            CHECK([r123Pump markItemDispatched:item wsiIdentity:i]);
            r217TrackDispatch(2, item.kind == R123ItemKindInternal, item.seqA, item.seqB);
            t = MAX(t + 16666667, r123Pump.nextSlotNs);
        }
        r217TrackDispatch(1, NO, 5, 5);
        CHECK(r217Coverage.pairs == 3 && r217Coverage.covered == 3 && !r217Coverage.longest);
        CHECK(r123Pump.presentedInternal == 3 && r123Pump.presentedSource == 4);
        // Late and duplicate completions cannot publish or rewind the stream.
        processCapturedFrame(5, 0, a.pixelFormat, a, device, @"test", YES, 1, 5, t);
        processCapturedFrame(4, 0, a.pixelFormat, a, device, @"test", YES, 2, 4, t);
        CHECK(r217Generated == 3 && previousCaptureSequence == 4);
        processCapturedFrame(6, 0, a.pixelFormat, a, device, @"test", YES, 2, 6, t);
        CHECK(r217Generated == 3 && previousCaptureSequence == 6 && !r217Provider.historyValid);
        pthread_mutex_lock(&r127RuntimeLock);
        r127DisableRequestId = 77;
        r127AdvanceRuntimeEpochLocked(R127RuntimeModeSourceOnlyDrain);
        pthread_mutex_unlock(&r127RuntimeLock);
        r127TryCompleteDisable(7);
        dispatch_sync(captureProcessingQueue, ^{});
        CHECK(r127RuntimeModeSnapshot() == R127RuntimeModeOff && r127RuntimeEpochSnapshot() == 4);
        CHECK(!previousCaptureSource && !r217Provider.historyValid);
        processCapturedFrame(7, 0, a.pixelFormat, a, device, @"test", YES, 4, 7, t);
        CHECK(previousCaptureSource == nil && !r217HasHistory);
        pthread_mutex_lock(&r127RuntimeLock);
        r127AdvanceRuntimeEpochLocked(R127RuntimeModeGenerating);
        pthread_mutex_unlock(&r127RuntimeLock);
        r127EnableBoundaryResolved = YES;
        CHECK([r123Pump enqueueSource:8 appFrameId:8 payload:a atNs:r105NowNs()]);
        processCapturedFrame(8, 0, a.pixelFormat, a, device, @"test", YES, 5, 8, t);
        CHECK(r217Generated == 3 && !r217Provider.historyValid);
        CHECK([r123Pump enqueueSource:9 appFrameId:9 payload:b atNs:r105NowNs()]);
        processCapturedFrame(9, 0, b.pixelFormat, b, device, @"test", YES, 5, 9, t + 34482759);
        CHECK(r217Generated == 4 && r217Accepted == 4 && r217Provider.historyValid);
        // A missing placeholder must cost no GPU work but still seed the next pair.
        processCapturedFrame(10, 0, a.pixelFormat, a, device, @"test", YES, 5, 10, t + 68965518);
        CHECK(r217Skipped == 1 && r217Generated == 4 && previousCaptureSequence == 10);
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        dispatch_async(captureProcessingQueue, ^{ dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); });
        r133PendingGraceCached = 2;
        for (uint64_t i = 11; i <= 13; ++i) {
            id<MTLTexture> texture = i == 12 ? b : a;
            CHECK(r133StageCommittedCapture(i, i, texture.pixelFormat, texture, device,
                @"test", 5, YES, i, r105NowNs(), NULL));
            if (i != 11) r133CaptureDidCompleteWithTerminalFlag(i, i, YES, r105NowNs(), NO);
            CHECK([r123Pump enqueueSource:i appFrameId:i payload:texture atNs:r105NowNs()]);
            R133ActionList actions = {0};
            BOOL sink = NO;
            r132PublishPresentation(i, i, R127SourceOwnerSuppressed, &actions, &sink);
            if (i == 12) {
                CHECK(!r122GenerationSlot && r133PendingCount == 2);
                r133CaptureDidCompleteWithTerminalFlag(11, 11, YES, r105NowNs(), NO);
            }
            CHECK(!actions.count && !sink);
        }
        CHECK(r122GenerationSlot == 2 && r122PairsSkippedBusy == 1);
        dispatch_semaphore_signal(gate);
        dispatch_sync(captureProcessingQueue, ^{});
        CHECK(!r122GenerationSlot && previousCaptureSequence == 12);
        CHECK(r217Generated == 5 && r217Accepted == 5);
        r127ApplyTransition("OFF", UINT64_MAX, 0, NO, 2);
        CHECK(r127RuntimeModeSnapshot() == R127RuntimeModeGenerating);
        // Force an old completion to run only after the epoch has changed.
        dispatch_async(captureProcessingQueue, ^{ dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); });
        CHECK(r133StageCommittedCapture(14, 14, a.pixelFormat, a, device,
            @"test", 5, YES, 14, r105NowNs(), NULL));
        r133CaptureDidCompleteWithTerminalFlag(14, 14, YES, r105NowNs(), NO);
        R133ActionList delayed = {0};
        BOOL sink = NO;
        r132PublishPresentation(14, 14, R127SourceOwnerDirect, &delayed, &sink);
        CHECK(r122GenerationSlot == 1);
        uint64_t stale = r127StaleCallbackRejections;
        r127ApplyTransition("OFF", UINT64_MAX, 0, NO, 5);
        dispatch_semaphore_signal(gate);
        dispatch_sync(captureProcessingQueue, ^{});
        CHECK(!r122GenerationSlot && stale + 1 == r127StaleCallbackRejections);
        CHECK(previousCaptureSequence == 12 && r217Generated == 5);
        CHECK(r127RuntimeModeSnapshot() == R127RuntimeModeSourceOnlyDrain);
        [r123Pump primeAtNs:t];
        t = MAX(t, r123Pump.nextSlotNs);
        for (uint64_t seq = 8; seq <= 13; ++seq) {
            if (seq == 10) continue;
            R123DisplayItem *item = nil, *miss = nil;
            t = MAX(t + 16666667, r123Pump.nextSlotNs);
            CHECK([r123Pump takeForSlotAtNs:t outItem:&item outMissed:&miss] == R123TickPresented);
            CHECK(item.kind == R123ItemKindSource && item.seqA == seq);
            CHECK([r123Pump markItemDispatched:item wsiIdentity:seq]);
            r127TryCompleteDisable(seq);
        }
        dispatch_sync(captureProcessingQueue, ^{});
        CHECK(r127RuntimeModeSnapshot() == R127RuntimeModeOff && !previousCaptureSource);
        puts("PASS R217 observer → FFX → MetalFX → HUD → ordered pump");
    }
    return 0;
}
