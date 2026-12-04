// R146 focused regression: R136 miss-capture readback gating.
//
// This translation unit includes the production observer, so the real
// r136WriteEventFiles / r136EncodeCopy / R136CopyStatus code is under test.
// Fakes replace only the Metal objects at the API boundary; they do not
// reproduce the writer's decisions.
//
// Build and run with build_r136_capture_readback_test.sh.
#import "observer-title-inprocess-r127.m"

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------

@interface R136FakeDevice : NSObject
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor;
@end

@interface R136FakeTexture : NSObject
@property (nonatomic) NSUInteger width;
@property (nonatomic) NSUInteger height;
@property (nonatomic) NSUInteger pixelFormat;
@property (nonatomic, strong) id device;
@property (nonatomic) NSUInteger getBytesCount;
@end

@implementation R136FakeDevice
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor {
    R136FakeTexture *texture = [R136FakeTexture new];
    texture.device = self;
    texture.width = descriptor.width;
    texture.height = descriptor.height;
    texture.pixelFormat = descriptor.pixelFormat;
    return (id<MTLTexture>)texture;
}
@end

static NSUInteger r136LiveTextures;

@implementation R136FakeTexture
- (instancetype)init {
    if ((self = [super init])) ++r136LiveTextures;
    return self;
}
- (void)dealloc { --r136LiveTextures; }
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)bytesPerRow
      fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level {
    ++self.getBytesCount;
    (void)level;
    for (NSUInteger y = 0; y < region.size.height; ++y) {
        uint8_t *row = (uint8_t *)bytes + y * bytesPerRow;
        for (NSUInteger x = 0; x < region.size.width; ++x) {
            // BGRA with distinct channels: the PNG conversion is observable.
            row[x * 4 + 0] = (uint8_t)(0x20 + x);
            row[x * 4 + 1] = (uint8_t)(0x40 + y);
            row[x * 4 + 2] = 0x80;
            row[x * 4 + 3] = 0xFF;
        }
    }
}
@end

typedef NS_ENUM(uint8_t, R136FakeCommitMode) {
    R136FakeCommitComplete = 0,
    R136FakeCommitError = 1,
    R136FakeCommitHang = 2,
    R136FakeCommitNotSubmitted = 3,
    R136FakeCommitNoEncoder = 4,
};

@interface R136FakeBlitEncoder : NSObject
@end
@implementation R136FakeBlitEncoder
- (void)copyFromTexture:(id<MTLTexture>)source toTexture:(id<MTLTexture>)destination {
    (void)source;
    (void)destination;
}
- (void)endEncoding {}
@end

@interface R136FakeCommandBuffer : NSObject
@property (nonatomic) MTLCommandBufferStatus status;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, copy) MTLCommandBufferHandler completionHandler;
@property (nonatomic) R136FakeCommitMode mode;
@end

// Hang-mode command buffers are retained here so a pending blit keeps the
// status (and through it the destination texture) alive exactly as a real
// in-flight MTLCommandBuffer would.
static NSMutableArray *r136OutstandingCommandBuffers(void) {
    static NSMutableArray *buffers;
    if (!buffers) buffers = [NSMutableArray array];
    return buffers;
}

@implementation R136FakeCommandBuffer
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    return (id<MTLBlitCommandEncoder>)[R136FakeBlitEncoder new];
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    self.completionHandler = handler;
}
- (void)commit {
    if (self.mode == R136FakeCommitHang) {
        self.status = MTLCommandBufferStatusCommitted;
        [r136OutstandingCommandBuffers() addObject:self];
        return;
    }
    if (self.mode == R136FakeCommitError) {
        self.status = MTLCommandBufferStatusError;
        self.error = [NSError errorWithDomain:@"r146.fake-copy" code:7 userInfo:@{
            NSLocalizedDescriptionKey: @"fake blit failure"}];
    } else {
        self.status = MTLCommandBufferStatusCompleted;
        self.error = nil;
    }
    if (self.completionHandler) self.completionHandler((id<MTLCommandBuffer>)self);
}
@end

static void r136CompleteOutstandingCopies(void) {
    for (R136FakeCommandBuffer *buffer in r136OutstandingCommandBuffers()) {
        buffer.mode = R136FakeCommitComplete;
        [buffer commit];
    }
}

@interface R136FakeCommandQueue : NSObject
@property (nonatomic, strong) id device;
@property (nonatomic) R136FakeCommitMode mode;
@end
@implementation R136FakeCommandQueue
- (id<MTLCommandBuffer>)commandBuffer {
    if (self.mode == R136FakeCommitNoEncoder) return nil;
    R136FakeCommandBuffer *commandBuffer = [R136FakeCommandBuffer new];
    commandBuffer.mode = self.mode;
    return (id<MTLCommandBuffer>)commandBuffer;
}
@end

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static R136FakeTexture *r136MakeTexture(R136FakeDevice *device, NSUInteger width,
                                        NSUInteger height, MTLPixelFormat format) {
    R136FakeTexture *texture = [R136FakeTexture new];
    texture.device = device;
    texture.width = width;
    texture.height = height;
    texture.pixelFormat = format;
    return texture;
}

static R136MissEvent *r136MakeEvent(uint64_t index) {
    R136MissEvent *event = [R136MissEvent new];
    event.index = index;
    event.captureArmed = YES;
    event.missClass = 'A';
    event.subReason = @"r146-readback-test";
    event.images = [NSMutableArray array];
    return event;
}

static R136MissImage *r136MakeImage(NSString *role, uint64_t seq, NSUInteger width,
                                    NSUInteger height, MTLPixelFormat format,
                                    id<MTLTexture> texture, dispatch_group_t group,
                                    R136CopyStatus *status) {
    R136MissImage *image = [R136MissImage new];
    image.role = role;
    image.seq = seq;
    image.pairA = seq + 1;
    image.presentNs = 1000 + seq;
    image.width = width;
    image.height = height;
    image.pixelFormat = format;
    image.tex = texture;
    image.inflight = group;
    image.status = status;
    return image;
}

// Runs one copy through the production encoder with a fake queue whose commit
// behaviour is chosen by the case.
static void r136RunCopy(R136FakeDevice *device, R136FakeCommitMode mode,
                        R136FakeTexture *destination, dispatch_group_t group,
                        R136CopyStatus *status) {
    R136FakeTexture *payload = r136MakeTexture(device, destination.width,
                                               destination.height,
                                               destination.pixelFormat);
    R136FakeCommandQueue *queue = [R136FakeCommandQueue new];
    queue.device = device;
    queue.mode = mode;
    r136CaptureQueue = (id<MTLCommandQueue>)queue;
    dispatch_group_enter(group);
    r136EncodeCopy((id<MTLTexture>)payload, (id<MTLTexture>)destination, group, status);
}

static NSString *r136EvidencePath(uint64_t index, NSString *role) {
    char path[768] = {0};
    if (!fgmetalEvidencePath(path, sizeof(path), "miss-captures/miss-%d-%02llu-%s.png",
                             getpid(), (unsigned long long)index, role.UTF8String))
        return nil;
    return [NSString stringWithUTF8String:path];
}

static NSDictionary *r136ReadMeta(uint64_t index) {
    char path[768] = {0};
    if (!fgmetalEvidencePath(path, sizeof(path), "miss-captures/miss-%d-%02llu-meta.json",
                             getpid(), (unsigned long long)index))
        return nil;
    NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (!data) return nil;
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

static NSDictionary *r136FirstImage(NSDictionary *meta) {
    NSArray *images = meta[@"images"];
    return [images isKindOfClass:[NSArray class]] && images.count ? images[0] : nil;
}

// NSHashTable's `count` does not reap cleared weak slots; allObjects does, but
// the array it returns retains the live objects, so it must die in its own pool
// before liveness is judged.
static NSUInteger r136LiveStatuses(NSHashTable *statuses) {
    @autoreleasepool {
        return [[statuses allObjects] count];
    }
}

static NSUInteger r136CountLogRows(const char *needle) {
    char path[256];
    snprintf(path, sizeof(path), "/tmp/fgmetal-r108-unattended/observer.%d.log", getpid());
    FILE *file = fopen(path, "r");
    if (!file) return 0;
    NSUInteger count = 0;
    char line[2048];
    while (fgets(line, sizeof(line), file))
        if (strstr(line, needle)) ++count;
    fclose(file);
    return count;
}

// Successful completion is the only copy outcome that permits readback.
static BOOL r136CheckCopyOutcomes(void) {
    const NSUInteger widths[] = {1, 8, 17};
    const NSUInteger heights[] = {9, 8, 1};
    uint64_t index = 950;
    for (size_t shape = 0; shape < sizeof(widths) / sizeof(widths[0]); ++shape) {
        for (R136FakeCommitMode mode = R136FakeCommitComplete;
             mode <= R136FakeCommitNoEncoder; ++mode) {
            @autoreleasepool {
                R136FakeDevice *device = [R136FakeDevice new];
                const NSUInteger width = widths[shape], height = heights[shape];
                R136FakeTexture *destination = r136MakeTexture(device, width, height, MTLPixelFormatBGRA8Unorm);
                dispatch_group_t group = dispatch_group_create();
                R136CopyStatus *status = [R136CopyStatus new];
                if (mode != R136FakeCommitNotSubmitted) {
                    r136RunCopy(device, mode, destination, group, status);
                }
                R136MissEvent *event = r136MakeEvent(++index);
                [event.images addObject:r136MakeImage(@"A", index, width, height,
                    MTLPixelFormatBGRA8Unorm, (id<MTLTexture>)destination, group, status)];
                r136WriteEventFiles(event);

                NSDictionary *image = r136FirstImage(r136ReadMeta(index));
                NSString *png = r136EvidencePath(index, @"A");
                const BOOL saved = [[NSFileManager defaultManager] fileExistsAtPath:png];
                const BOOL shouldRead = mode == R136FakeCommitComplete;
                NSString *reason = mode == R136FakeCommitHang ? @"wait-timeout" :
                    mode == R136FakeCommitNotSubmitted ? @"status-pending" : @"copy-error";
                const BOOL correctMetadata = shouldRead
                    ? image[@"skipped"] == nil
                    : [image[@"skipped"] boolValue] && [image[@"skipReason"] isEqualToString:reason];
                BOOL correctError = YES;
                if (mode == R136FakeCommitError) {
                    correctError = [image[@"commandBufferStatus"] isEqual:@(MTLCommandBufferStatusError)] &&
                        [image[@"error"] isEqualToString:@"fake blit failure"];
                } else if (mode == R136FakeCommitNoEncoder) {
                    correctError = [image[@"error"] isEqualToString:@"encoder-unavailable"];
                }
                if (!image || destination.getBytesCount != (NSUInteger)shouldRead ||
                    saved != shouldRead || [image[@"saved"] boolValue] != shouldRead ||
                    !correctMetadata || !correctError) {
                    fprintf(stderr, "R136 copy outcome failed: width=%lu height=%lu mode=%u\n",
                            (unsigned long)width, (unsigned long)height, (unsigned)mode);
                    return NO;
                }
            }
        }
    }
    return YES;
}

// ---------------------------------------------------------------------------
// Event closed (shutdown) while a copy is in flight
// ---------------------------------------------------------------------------
static BOOL r136CaseShutdownInFlight(void) {
    @autoreleasepool {
        R136FakeDevice *device = [R136FakeDevice new];
        id<MTLTexture> payload =
            (id<MTLTexture>)r136MakeTexture(device, 8, 8, MTLPixelFormatBGRA8Unorm);
        R136MissEvent *event = r136MakeEvent(904);
        R136MissImage *pending = [R136MissImage new];
        pending.role = @"C_next";
        pending.seq = 14;
        // Close between reservation and submission. The writer must wait on
        // this reservation even though the encoder has not started yet.
        pthread_mutex_lock(&r136Lock);
        r136OpenEvent = event;
        const BOOL reserved = r136ReserveEventImageLocked(event, pending, payload, r105NowNs());
        r136CloseEventLocked(event, "shutdown", r105NowNs());
        r136CloseEventLocked(event, "duplicate", r105NowNs());
        pthread_mutex_unlock(&r136Lock);
        dispatch_sync(r136EncodeQueue, ^{});
        if (!reserved) return NO;

        NSDictionary *image = r136FirstImage(r136ReadMeta(904));
        R136FakeTexture *destination = (R136FakeTexture *)pending.tex;
        const BOOL writerRan =
            r136CountLogRows("R136_EVENT_FILES idx=904 ") == 1 &&
            r136CountLogRows("R136_MISS_RECOVERY idx=904 reason=shutdown") == 1;
        const BOOL passed = writerRan && destination.getBytesCount == 0 &&
            [image[@"skipReason"] isEqualToString:@"wait-timeout"];
        R136FakeCommandQueue *queue = [R136FakeCommandQueue new];
        queue.device = device;
        r136CaptureQueue = (id<MTLCommandQueue>)queue;
        r136EncodeCopy(payload, pending.tex, pending.inflight, pending.status);
        printf("R136_CAPTURE_READBACK_CASE=shutdown-inflight %s getBytes=%lu writer=%d\n",
            passed ? "PASS" : "FAIL", (unsigned long)destination.getBytesCount,
            writerRan ? 1 : 0);
        return passed;
    }
}

static BOOL r136CheckFullRingDoesNotReuseInFlightTextures(void) {
    R136FakeDevice *device = [R136FakeDevice new];
    id<MTLTexture> payload =
        (id<MTLTexture>)r136MakeTexture(device, 8, 8, MTLPixelFormatBGRA8Unorm);
    R123DisplayItem *item = [R123DisplayItem new];
    item.kind = R123ItemKindSource;

    pthread_mutex_lock(&r136Lock);
    item.seqB = 1;
    const R136RingSlot first = r136ReserveRingCopyLocked(item, payload, 1);
    item.seqB = 2;
    const R136RingSlot second = r136ReserveRingCopyLocked(item, payload, 2);
    item.seqB = 3;
    const R136RingSlot refused = r136ReserveRingCopyLocked(item, payload, 3);
    pthread_mutex_unlock(&r136Lock);

    if (!first.valid || !second.valid || refused.valid || first.tex == second.tex ||
        first.inflight == second.inflight ||
        dispatch_group_wait(first.inflight, DISPATCH_TIME_NOW) == 0 ||
        dispatch_group_wait(second.inflight, DISPATCH_TIME_NOW) == 0) {
        return NO;
    }

    // Complete out of order. The next reservation may reuse only the second
    // destination, and its wait must refer to its own copy.
    R136FakeCommandQueue *queue = [R136FakeCommandQueue new];
    queue.device = device;
    r136CaptureQueue = (id<MTLCommandQueue>)queue;
    r136EncodeCopy(payload, second.tex, second.inflight, second.status);
    pthread_mutex_lock(&r136Lock);
    const R136RingSlot next = r136ReserveRingCopyLocked(item, payload, 3);
    pthread_mutex_unlock(&r136Lock);
    r136EncodeCopy(payload, first.tex, first.inflight, first.status);
    if (!next.valid) return NO;
    const BOOL correct = next.seq == 3 && next.tex == second.tex &&
        next.inflight != second.inflight &&
        dispatch_group_wait(next.inflight, DISPATCH_TIME_NOW) != 0 &&
        dispatch_group_wait(second.inflight, DISPATCH_TIME_NOW) == 0;
    r136EncodeCopy(payload, next.tex, next.inflight, next.status);
    return correct;
}

// ---------------------------------------------------------------------------
// Repeated timeouts cap log output and release state as copies complete.
// ---------------------------------------------------------------------------
static BOOL r136CaseBoundedCleanup(void) {
    @autoreleasepool {
        r136CompleteOutstandingCopies();
        [r136OutstandingCommandBuffers() removeAllObjects];
        const NSUInteger textureBaseline = r136LiveTextures;
        NSHashTable *statuses = [NSHashTable weakObjectsHashTable];
        const NSUInteger pendingEvents = 12;
        for (NSUInteger i = 0; i < pendingEvents; ++i) {
            @autoreleasepool {
                R136FakeDevice *device = [R136FakeDevice new];
                R136FakeTexture *destination =
                    r136MakeTexture(device, 8, 8, MTLPixelFormatBGRA8Unorm);
                dispatch_group_t group = dispatch_group_create();
                R136CopyStatus *status = [R136CopyStatus new];
                [statuses addObject:status];
                r136RunCopy(device, R136FakeCommitHang, destination, group, status);
                R136MissEvent *event = r136MakeEvent(910 + i);
                [event.images addObject:r136MakeImage(@"A", 20 + i, 8, 8,
                    MTLPixelFormatBGRA8Unorm, (id<MTLTexture>)destination, group, status)];
                r136WriteEventFiles(event);
            }
        }
        const NSUInteger pendingTextures = r136LiveTextures;
        const NSUInteger pendingStatuses = r136LiveStatuses(statuses);
        // Keep the command buffers alive through their callbacks to exercise
        // the completion handler's explicit release of each destination.
        r136CompleteOutstandingCopies();
        const BOOL texturesReleasedByCallbacks = r136LiveTextures == textureBaseline;
        [r136OutstandingCommandBuffers() removeAllObjects];
        const NSUInteger releasedTextures = r136LiveTextures;
        const NSUInteger releasedStatuses = r136LiveStatuses(statuses);
        const NSUInteger timeoutRows =
            r136CountLogRows("R136_CAPTURE_READBACK=SKIPPED reason=wait-timeout");

        // Completed copies must release the status as soon as the event is
        // gone; check after each pool drains, not while the event is alive.
        NSUInteger completedStatuses = 0;
        for (NSUInteger i = 0; i < 8; ++i) {
            @autoreleasepool {
                R136FakeDevice *device = [R136FakeDevice new];
                R136FakeTexture *destination =
                    r136MakeTexture(device, 8, 8, MTLPixelFormatBGRA8Unorm);
                dispatch_group_t group = dispatch_group_create();
                R136CopyStatus *status = [R136CopyStatus new];
                [statuses addObject:status];
                r136RunCopy(device, R136FakeCommitComplete, destination, group, status);
                R136MissEvent *event = r136MakeEvent(930 + i);
                [event.images addObject:r136MakeImage(@"A", 40 + i, 8, 8,
                    MTLPixelFormatBGRA8Unorm, (id<MTLTexture>)destination, group, status)];
                r136WriteEventFiles(event);
            }
            if (r136LiveStatuses(statuses) != 0) ++completedStatuses;
        }

        const BOOL retainedWhilePending = pendingTextures == textureBaseline + pendingEvents;
        const BOOL boundedRows = timeoutRows == 8;
        const BOOL completedReleased = completedStatuses == 0 && r136LiveStatuses(statuses) == 0;
        const BOOL releasedAfterCompletion = releasedTextures == textureBaseline &&
            releasedStatuses == 0;
        const BOOL statusesRetainedWhilePending = pendingStatuses == pendingEvents;
        const BOOL passed = statusesRetainedWhilePending && retainedWhilePending &&
            texturesReleasedByCallbacks && releasedAfterCompletion && boundedRows && completedReleased;
        printf("R136_CAPTURE_READBACK_CASE=bounded-cleanup %s pendingTextures=%lu "
               "retained=%d released=%lu rows=%lu completedLeaks=%lu\n",
            passed ? "PASS" : "FAIL", (unsigned long)pendingTextures,
            retainedWhilePending ? 1 : 0, (unsigned long)releasedTextures,
            (unsigned long)timeoutRows, (unsigned long)completedStatuses);
        return passed;
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        (void)argc;
        (void)argv;
        if (!fgmetalEvidenceDiagnosticsAllowed()) {
            printf("R136_CAPTURE_READBACK_SELFTEST=FAIL reason=evidence-directory-refused "
                   "hint=set FGMETAL_EVIDENCE_DIR before launch\n");
            return 1;
        }
        r136CaptureStateInit();
        // The focused test must not spend the production 4 s budget per image.
        r136ReadbackWaitNs = 50 * NSEC_PER_MSEC;
        const BOOL outcomes = r136CheckCopyOutcomes();
        const BOOL shutdown = r136CaseShutdownInFlight();
        const BOOL cleanup = r136CaseBoundedCleanup();
        const BOOL fullRing = r136CheckFullRingDoesNotReuseInFlightTextures();
        const BOOL passed = outcomes && shutdown && cleanup && fullRing;
        printf("R136_CAPTURE_READBACK_SELFTEST=%s copy-outcomes=%d shutdown=%d bounded-cleanup=%d full-ring=%d\n",
            passed ? "PASS" : "FAIL", outcomes, shutdown, cleanup, fullRing);
        return passed ? 0 : 1;
    }
}
