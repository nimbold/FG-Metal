#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^R164HudProtectLogHandler)(NSString *line);

typedef struct {
    uint64_t enabled;
    uint64_t considered;
    uint64_t eligible;
    uint64_t encoded;
    uint64_t completed;
    uint64_t offeredToPump;
    uint64_t pumpAccepted;
    uint64_t pumpRejected;
    uint64_t safeBypass;
    uint64_t skippedDisabled;
    uint64_t skippedInvalidInput;
    uint64_t skippedDeadlineOrEpoch;
    uint64_t encodeOrCompletionErrors;
    uint64_t bypassNil;
    uint64_t bypassDevice;
    uint64_t bypassDim;
    uint64_t bypassFormat;
    uint64_t bypassUsage;
    uint64_t bypassRoi;
    uint64_t bypassPipeline;
    uint64_t bypassAlloc;
    uint64_t bypassEncoder;
    // R169/R170 validated 1472x956 and 1470x956 whole-band letterbox border protection telemetry
    uint64_t r169Enabled;
    uint64_t r169Considered;
    uint64_t r169Eligible;
    uint64_t r169Eligible1472;
    uint64_t r169Eligible1470;
    uint64_t r169Encoded;
    uint64_t r169Completed;
    uint64_t r169BandsEligible;
    uint64_t r169BandsCleared;
    uint64_t r169TopCleared;
    uint64_t r169BotCleared;
    uint64_t r169BandsRefusedNonBlack;
    uint64_t r169TopRefused;
    uint64_t r169BotRefused;
    uint64_t r169SafeBypass;
    uint64_t r169SkippedDisabled;
    uint64_t r169SkippedDeadlineOrEpoch;
    uint64_t r169EncodeOrCompletionErrors;
    uint64_t r169BypassDim;
    uint64_t r169BypassFormat;
    uint64_t r169BypassUsage;
    uint64_t r169BypassPipeline;
    uint64_t r169BypassBuffer;
    uint64_t r169BypassEncoder;
    // R184/R185 strict 1470x956 Souls-counter ROI protection telemetry
    uint64_t r184SoulsEnabled;
    uint64_t r184SoulsConsidered;
    uint64_t r184SoulsEligible;
    uint64_t r184SoulsEncoded;
    uint64_t r184SoulsCompleted;
    uint64_t r184SoulsSafeBypass;
    uint64_t r184SoulsSkippedDisabled;
    uint64_t r184SoulsSkippedDeadlineOrEpoch;
    uint64_t r184SoulsEncodeOrCompletionErrors;
    uint64_t r184SoulsBypassDim;
    uint64_t r184SoulsBypassFormat;
    uint64_t r184SoulsBypassUsage;
    uint64_t r184SoulsBypassPipeline;
    uint64_t r184SoulsBypassAlloc;
    uint64_t r184SoulsBypassEncoder;
} R164HudProtectStats;

/// Startup-only opt-in check: returns YES iff FGMETAL_R164_HUD_BARS_PROTECT=1.
FOUNDATION_EXPORT BOOL R164HudProtectEnabledFromEnv(void);

/// Startup-only opt-in check: returns YES iff FGMETAL_R169_LETTERBOX_PROTECT=1.
FOUNDATION_EXPORT BOOL R169LetterboxProtectEnabledFromEnv(void);

/// Startup-only opt-in check: returns YES iff FGMETAL_R184_SOULS_PROTECT=1.
FOUNDATION_EXPORT BOOL R184SoulsProtectEnabledFromEnv(void);

/// GPU HUD-protection pass for the health/stamina bars
/// ROI (85, 80, 310, 65 in 1470x956 reference coordinates, 4 px feather),
/// optional R169/R170 validated 1472x956 / 1470x956 whole-band letterbox border
/// protection (top [0, 64), bottom [892, 956)), and optional R184/R185 strict
/// 1470x956 Souls-counter ROI (1273, 838, 164, 38, 4 px feather), sharing a
/// single serial compute encoder. Only the copy path blits the full frame.
/// Thread-safe for use from the serial captureProcessingQueue and unit tests.
@interface R164HudProtectContext : NSObject

@property(nonatomic, readonly) BOOL enabled;
@property(nonatomic, readonly) BOOL letterboxEnabled;
@property(nonatomic, readonly) BOOL soulsEnabled;
@property(nonatomic, readonly) BOOL anyEnabled;

- (instancetype)initWithEnabled:(BOOL)enabled
               letterboxEnabled:(BOOL)letterboxEnabled
                   soulsEnabled:(BOOL)soulsEnabled
                         logger:(nullable R164HudProtectLogHandler)logger
    NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithEnabled:(BOOL)enabled
               letterboxEnabled:(BOOL)letterboxEnabled
                         logger:(nullable R164HudProtectLogHandler)logger;
- (instancetype)initWithEnabled:(BOOL)enabled
                         logger:(nullable R164HudProtectLogHandler)logger;
- (instancetype)init NS_UNAVAILABLE;

- (BOOL)ensurePipelinesForDevice:(id<MTLDevice>)device error:(NSError * _Nullable * _Nullable)error;

/// Validates inputs fail-closed, allocates a per-frame private source-format
/// `protectedOutput`, encodes a single full-frame Blit from `srcM` followed by
/// the enabled compute passes (`r164ProtectHudBars` and/or R169 whole-band
/// letterbox validation + clear) in a single compute encoder, and returns
/// `protectedOutput`. Returns nil on any skip or failure (caller falls back to
/// unmodified `srcM`).
- (nullable id<MTLTexture>)encodeProtectOnCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
                                                sourceA:(nullable id<MTLTexture>)srcA
                                                sourceB:(nullable id<MTLTexture>)srcB
                                              internalM:(nullable id<MTLTexture>)srcM
                                                  error:(NSError * _Nullable * _Nullable)error;

/// Only for a fresh, exclusively owned backend output before publication.
/// May update it in place. Otherwise returns a distinct protected texture.
- (nullable id<MTLTexture>)encodeOwnedOutputOnCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
                                                sourceA:(nullable id<MTLTexture>)srcA
                                                sourceB:(nullable id<MTLTexture>)srcB
                                              internalM:(nullable id<MTLTexture>)srcM
                                                  error:(NSError * _Nullable * _Nullable)error;

- (void)recordSkippedDisabled;
- (void)recordDeadlineOrEpochSkip;
- (void)recordPostEncodeDeadlineOrEpochRefusal;
- (void)recordEncodeOrCompletionError;
- (void)recordCompletedWithoutPumpOffer;
- (void)recordCompletedAndOfferedToPumpAccepted:(BOOL)accepted;

- (R164HudProtectStats)snapshotStats;
- (NSString *)summaryLine;
- (NSString *)r169SummaryLine;
- (NSString *)r184SoulsSummaryLine;

@end

NS_ASSUME_NONNULL_END
