#import "R164HudProtect.h"
#include <math.h>

// R157 reference geometry only. No image capture or file output in this build.
static const NSUInteger kR157ReferenceWidth = 1470;
static const NSUInteger kR157ReferenceHeight = 956;
typedef struct { NSUInteger x, y, width, height; } R157HudCaptureLayout;
static BOOL R157HudCaptureMapReferenceROI(NSUInteger actualWidth, NSUInteger actualHeight,
                                   NSUInteger referenceX, NSUInteger referenceY,
                                   NSUInteger referenceWidth, NSUInteger referenceHeight,
                                   R157HudCaptureLayout *outLayout) {
    if (!outLayout || actualWidth == 0 || actualHeight == 0 ||
        referenceWidth == 0 || referenceHeight == 0 ||
        referenceX > kR157ReferenceWidth ||
        referenceY > kR157ReferenceHeight ||
        referenceWidth > kR157ReferenceWidth - referenceX ||
        referenceHeight > kR157ReferenceHeight - referenceY)
        return NO;
    const long double expectedAspect = (long double)kR157ReferenceWidth /
                                       (long double)kR157ReferenceHeight;
    const long double actualAspect = (long double)actualWidth /
                                     (long double)actualHeight;
    const long double relativeDelta = fabsl(actualAspect - expectedAspect) /
                                      expectedAspect;
    if (!isfinite((double)relativeDelta) || relativeDelta > 0.005L) return NO;
    const long double sx = (long double)actualWidth / kR157ReferenceWidth;
    const long double sy = (long double)actualHeight / kR157ReferenceHeight;
    const NSUInteger x0 = (NSUInteger)floorl(referenceX * sx);
    const NSUInteger y0 = (NSUInteger)floorl(referenceY * sy);
    const NSUInteger x1 = (NSUInteger)ceill((referenceX + referenceWidth) * sx);
    const NSUInteger y1 = (NSUInteger)ceill((referenceY + referenceHeight) * sy);
    if (x0 >= x1 || y0 >= y1 || x1 > actualWidth || y1 > actualHeight) return NO;
    outLayout->x = x0;
    outLayout->y = y0;
    outLayout->width = x1 - x0;
    outLayout->height = y1 - y0;
    return YES;
}

#include <stdlib.h>
#include <string.h>

static NSString * const kR164ErrorDomain = @"FGMetalR164HudProtect";
static const NSUInteger kR164BarsRefX = 85;
static const NSUInteger kR164BarsRefY = 80;
static const NSUInteger kR164BarsRefW = 310;
static const NSUInteger kR164BarsRefH = 65;
static const uint32_t kR164BarsFeatherPx = 4;
static const NSUInteger kR184SoulsExactWidth = 1470;
static const NSUInteger kR184SoulsExactHeight = 956;
static const uint32_t kR184SoulsRoiX = 1273;
static const uint32_t kR184SoulsRoiY = 838;
static const uint32_t kR184SoulsRoiW = 164;
static const uint32_t kR184SoulsRoiH = 38;
static const uint32_t kR184SoulsFeatherPx = 4;
static const uint64_t kR164MaxWarningLogs = 8;

static const NSUInteger kR169ExactWidth1472 = 1472;
static const NSUInteger kR169ExactWidth1470 = 1470;
static const NSUInteger kR169ExactHeight = 956;
static const NSUInteger kR169BorderRows = 64;
static const NSUInteger kR169BotStart = 892; // 956 - 64
static const float kR169BlackEps = 0.002f;
static const NSUInteger kR169BandSlotCount = 16;
static const NSUInteger kR169BandSlotStride = sizeof(uint32_t) * 2;

typedef struct {
    uint32_t roiX;
    uint32_t roiY;
    uint32_t roiW;
    uint32_t roiH;
    uint32_t featherPx;
} R164HudBarsParams;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t borderRows;
    uint32_t botStart;
    float blackEps;
} R169LetterboxParams;

static NSString * const kR164HudBarsKernelSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct R164HudBarsParams {\n"
"    uint roiX;\n"
"    uint roiY;\n"
"    uint roiW;\n"
"    uint roiH;\n"
"    uint featherPx;\n"
"};\n"
"\n"
"struct R169LetterboxParams {\n"
"    uint width;\n"
"    uint height;\n"
"    uint borderRows;\n"
"    uint botStart;\n"
"    float blackEps;\n"
"};\n"
"\n"
"inline half4 r217HudPixel(float4 a, float4 b, float4 m, constant R164HudBarsParams &p, uint2 gid) {\n"
"    float dx = float(min(gid.x + 1u, p.roiW - gid.x));\n"
"    float dy = float(min(gid.y + 1u, p.roiH - gid.y));\n"
"    float wx = (p.featherPx > 0u) ? min(1.0f, dx / float(p.featherPx)) : 1.0f;\n"
"    float wy = (p.featherPx > 0u) ? min(1.0f, dy / float(p.featherPx)) : 1.0f;\n"
"    float w_rect = min(wx, wy);\n"
"\n"
"    float4 ref = 0.5f * (a + b);\n"
"\n"
"    if (!all(isfinite(m))) {\n"
"        return half4(ref);\n"
"    }\n"
"\n"
"    float max_ab = max3(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b));\n"
"    float w_static = clamp((0.05f - max_ab) / 0.03f, 0.0f, 1.0f);\n"
"\n"
"    float ovR = max(0.0f, max(m.r - max(a.r, b.r), min(a.r, b.r) - m.r));\n"
"    float ovG = max(0.0f, max(m.g - max(a.g, b.g), min(a.g, b.g) - m.g));\n"
"    float ovB = max(0.0f, max(m.b - max(a.b, b.b), min(a.b, b.b) - m.b));\n"
"    float ov = max3(ovR, ovG, ovB);\n"
"    float w_ghost = clamp((ov - 0.015f) / 0.03f, 0.0f, 1.0f);\n"
"\n"
"    float w = w_rect * max(w_static, w_ghost);\n"
"    float4 outPx = mix(m, ref, w);\n"
"    return half4(outPx);\n"
"}\n"
"kernel void r164ProtectHudBars(\n"
"    texture2d<float, access::read> srcA [[texture(0)]],\n"
"    texture2d<float, access::read> srcB [[texture(1)]],\n"
"    texture2d<float, access::read> srcM [[texture(2)]],\n"
"    texture2d<half, access::write> dstM [[texture(3)]],\n"
"    constant R164HudBarsParams &p [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    if (gid.x >= p.roiW || gid.y >= p.roiH) return;\n"
"    uint2 pos = uint2(p.roiX + gid.x, p.roiY + gid.y);\n"
"\n"
"    dstM.write(r217HudPixel(srcA.read(pos), srcB.read(pos), srcM.read(pos), p, gid), pos);\n"
"}\n"
"kernel void r217ProtectOwned(\n"
"    texture2d<float, access::read> srcA [[texture(0)]],\n"
"    texture2d<float, access::read> srcB [[texture(1)]],\n"
"    texture2d<float, access::read_write> output [[texture(2)]],\n"
"    constant R164HudBarsParams &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= p.roiW || gid.y >= p.roiH) return;\n"
"    uint2 pos = uint2(p.roiX, p.roiY) + gid;\n"
"    float4 m = output.read(pos);\n"
"    output.write(float4(r217HudPixel(srcA.read(pos), srcB.read(pos), m, p, gid)), pos);\n"
"}\n"
"kernel void r169ValidateLetterboxBands(\n"
"    texture2d<float, access::read> srcA [[texture(0)]],\n"
"    texture2d<float, access::read> srcB [[texture(1)]],\n"
"    device atomic_uint *bandInvalid [[buffer(0)]],\n"
"    constant R169LetterboxParams &p [[buffer(1)]],\n"
"    uint tid [[thread_index_in_threadgroup]],\n"
"    uint2 tgid [[threadgroup_position_in_grid]])\n"
"{\n"
"    uint gy = tgid.y;\n"
"    if (gy >= p.borderRows * 2u) return;\n"
"    uint band = (gy < p.borderRows) ? 0u : 1u;\n"
"    uint y = (band == 0u) ? gy : (p.botStart + (gy - p.borderRows));\n"
"    if (y >= p.height) return;\n"
"\n"
"    threadgroup atomic_uint rowNonBlack;\n"
"    if (tid == 0u) {\n"
"        atomic_store_explicit(&rowNonBlack, 0u, memory_order_relaxed);\n"
"    }\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"\n"
"    bool localNonBlack = false;\n"
"    for (uint x = tid; x < p.width; x += 256u) {\n"
"        float4 a = srcA.read(uint2(x, y));\n"
"        float4 b = srcB.read(uint2(x, y));\n"
"        float m = max(max3(a.r, a.g, a.b), max3(b.r, b.g, b.b));\n"
"        if (!(m <= p.blackEps)) {\n"
"            localNonBlack = true;\n"
"            break;\n"
"        }\n"
"    }\n"
"    if (localNonBlack) {\n"
"        atomic_store_explicit(&rowNonBlack, 1u, memory_order_relaxed);\n"
"    }\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"\n"
"    if (tid == 0u && atomic_load_explicit(&rowNonBlack, memory_order_relaxed) != 0u) {\n"
"        atomic_store_explicit(&bandInvalid[band], 1u, memory_order_relaxed);\n"
"    }\n"
"}\n"
"\n"
"// R169 whole-band clear: runs in the same serial compute encoder after validation.\n"
"// Preserves alpha as 0.5 * (srcA.a + srcB.a).\n"
"kernel void r169ClearValidatedLetterboxBands(\n"
"    texture2d<float, access::read> srcA [[texture(0)]],\n"
"    texture2d<float, access::read> srcB [[texture(1)]],\n"
"    texture2d<half, access::write> dstM [[texture(2)]],\n"
"    device const uint *bandInvalid [[buffer(0)]],\n"
"    constant R169LetterboxParams &p [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    if (gid.x >= p.width || gid.y >= p.borderRows * 2u) return;\n"
"    uint band = (gid.y < p.borderRows) ? 0u : 1u;\n"
"    if (bandInvalid[band] != 0u) return;\n"
"    uint y = (band == 0u) ? gid.y : (p.botStart + (gid.y - p.borderRows));\n"
"    if (y >= p.height) return;\n"
"    uint2 pos = uint2(gid.x, y);\n"
"    float alpha = 0.5f * (srcA.read(pos).a + srcB.read(pos).a);\n"
"    dstM.write(half4(0.0h, 0.0h, 0.0h, half(alpha)), pos);\n"
"}\n";

BOOL R164HudProtectEnabledFromEnv(void) {
    const char *raw = getenv("FGMETAL_R164_HUD_BARS_PROTECT");
    return raw && strcmp(raw, "1") == 0;
}

BOOL R169LetterboxProtectEnabledFromEnv(void) {
    const char *raw = getenv("FGMETAL_R169_LETTERBOX_PROTECT");
    return raw && strcmp(raw, "1") == 0;
}

BOOL R184SoulsProtectEnabledFromEnv(void) {
    const char *raw = getenv("FGMETAL_R184_SOULS_PROTECT");
    return raw && strcmp(raw, "1") == 0;
}

static BOOL R164IsSupportedSourceFormat(MTLPixelFormat format) {
    return format == MTLPixelFormatBGRA8Unorm ||
           format == MTLPixelFormatRGBA8Unorm;
}

static BOOL R169IsSupportedLetterboxGeometry(NSUInteger width, NSUInteger height) {
    return height == kR169ExactHeight &&
           (width == kR169ExactWidth1472 || width == kR169ExactWidth1470);
}

static BOOL R184IsSupportedSoulsGeometry(NSUInteger width, NSUInteger height) {
    return width == kR184SoulsExactWidth && height == kR184SoulsExactHeight;
}

@implementation R164HudProtectContext {
    R164HudProtectLogHandler _logger;
    id<MTLDevice> _device;
    id<MTLComputePipelineState> _pipeline, _ownedPipeline;
    id<MTLComputePipelineState> _r169ValidatePipeline;
    id<MTLComputePipelineState> _r169ClearPipeline;
    id<MTLBuffer> _r169BandInvalidBuffer;
    NSUInteger _r169BandSlotCursor;
    NSUInteger _lastEncodeR169SlotOffset;
    BOOL _lastEncodeR164;
    BOOL _lastEncodeR169;
    BOOL _lastEncodeR184Souls;
    BOOL _lastEncodeR169BandCounted;
    uint64_t _warningLogCount;
    uint64_t _r169WarningLogCount;
    uint64_t _r184SoulsWarningLogCount;
    uint64_t _considered;
    uint64_t _eligible;
    uint64_t _encoded;
    uint64_t _completed;
    uint64_t _offeredToPump;
    uint64_t _pumpAccepted;
    uint64_t _pumpRejected;
    uint64_t _safeBypass;
    uint64_t _skippedDisabled;
    uint64_t _skippedInvalidInput;
    uint64_t _skippedDeadlineOrEpoch;
    uint64_t _encodeOrCompletionErrors;
    uint64_t _bypassNil;
    uint64_t _bypassDevice;
    uint64_t _bypassDim;
    uint64_t _bypassFormat;
    uint64_t _bypassUsage;
    uint64_t _bypassRoi;
    uint64_t _bypassPipeline;
    uint64_t _bypassAlloc;
    uint64_t _bypassEncoder;
    // R169/R170 counters
    uint64_t _r169Considered;
    uint64_t _r169Eligible;
    uint64_t _r169Eligible1472;
    uint64_t _r169Eligible1470;
    uint64_t _r169Encoded;
    uint64_t _r169Completed;
    uint64_t _r169BandsEligible;
    uint64_t _r169BandsCleared;
    uint64_t _r169TopCleared;
    uint64_t _r169BotCleared;
    uint64_t _r169BandsRefusedNonBlack;
    uint64_t _r169TopRefused;
    uint64_t _r169BotRefused;
    uint64_t _r169SafeBypass;
    uint64_t _r169SkippedDisabled;
    uint64_t _r169SkippedDeadlineOrEpoch;
    uint64_t _r169EncodeOrCompletionErrors;
    uint64_t _r169BypassDim;
    uint64_t _r169BypassFormat;
    uint64_t _r169BypassUsage;
    uint64_t _r169BypassPipeline;
    uint64_t _r169BypassBuffer;
    uint64_t _r169BypassEncoder;
    // R184/R185 Souls-counter counters
    uint64_t _r184SoulsConsidered;
    uint64_t _r184SoulsEligible;
    uint64_t _r184SoulsEncoded;
    uint64_t _r184SoulsCompleted;
    uint64_t _r184SoulsSafeBypass;
    uint64_t _r184SoulsSkippedDisabled;
    uint64_t _r184SoulsSkippedDeadlineOrEpoch;
    uint64_t _r184SoulsEncodeOrCompletionErrors;
    uint64_t _r184SoulsBypassDim;
    uint64_t _r184SoulsBypassFormat;
    uint64_t _r184SoulsBypassUsage;
    uint64_t _r184SoulsBypassPipeline;
    uint64_t _r184SoulsBypassAlloc;
    uint64_t _r184SoulsBypassEncoder;
}

- (instancetype)initWithEnabled:(BOOL)enabled
               letterboxEnabled:(BOOL)letterboxEnabled
                   soulsEnabled:(BOOL)soulsEnabled
                         logger:(nullable R164HudProtectLogHandler)logger {
    self = [super init];
    if (self) {
        _enabled = enabled;
        _letterboxEnabled = letterboxEnabled;
        _soulsEnabled = soulsEnabled;
        _logger = [logger copy];
    }
    return self;
}

- (instancetype)initWithEnabled:(BOOL)enabled
               letterboxEnabled:(BOOL)letterboxEnabled
                         logger:(nullable R164HudProtectLogHandler)logger {
    return [self initWithEnabled:enabled
                letterboxEnabled:letterboxEnabled
                    soulsEnabled:NO
                          logger:logger];
}

- (instancetype)initWithEnabled:(BOOL)enabled
                         logger:(nullable R164HudProtectLogHandler)logger {
    return [self initWithEnabled:enabled
                letterboxEnabled:NO
                    soulsEnabled:NO
                          logger:logger];
}

- (BOOL)anyEnabled {
    return _enabled || _letterboxEnabled || _soulsEnabled;
}

- (void)logBoundedWarning:(NSString *)message {
    if (!_logger) return;
    uint64_t idx = __atomic_fetch_add(&_warningLogCount, 1, __ATOMIC_RELAXED);
    if (idx < kR164MaxWarningLogs) {
        _logger(message);
    }
}

- (void)logR169BoundedWarning:(NSString *)message {
    if (!_logger) return;
    uint64_t idx = __atomic_fetch_add(&_r169WarningLogCount, 1, __ATOMIC_RELAXED);
    if (idx < kR164MaxWarningLogs) {
        _logger(message);
    }
}

- (void)logR184SoulsBoundedWarning:(NSString *)message {
    if (!_logger) return;
    uint64_t idx = __atomic_fetch_add(&_r184SoulsWarningLogCount, 1, __ATOMIC_RELAXED);
    if (idx < kR164MaxWarningLogs) {
        _logger(message);
    }
}

- (BOOL)ensurePipelinesForDevice:(id<MTLDevice>)device
                           error:(NSError * _Nullable * _Nullable)error {
    if (_pipeline && _r169ValidatePipeline && _r169ClearPipeline &&
        _r169BandInvalidBuffer && _device && _device.registryID == device.registryID) {
        return YES;
    }
    NSError *compileError = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:kR164HudBarsKernelSource
                                              options:nil
                                                error:&compileError];
    if (!lib) {
        if (error) *error = compileError;
        return NO;
    }
    id<MTLFunction> fn164 = [lib newFunctionWithName:@"r164ProtectHudBars"];
    id<MTLFunction> fn169Val = [lib newFunctionWithName:@"r169ValidateLetterboxBands"];
    id<MTLFunction> fn169Clr = [lib newFunctionWithName:@"r169ClearValidatedLetterboxBands"];
    if (!fn164 || !fn169Val || !fn169Clr) {
        if (error) {
            *error = [NSError errorWithDomain:kR164ErrorDomain
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"protect kernel function missing"}];
        }
        return NO;
    }
    NSError *psoError = nil;
    id<MTLComputePipelineState> pso164 = [device newComputePipelineStateWithFunction:fn164 error:&psoError];
    if (!pso164) { if (error) *error = psoError; return NO; }
    id<MTLComputePipelineState> pso169Val = [device newComputePipelineStateWithFunction:fn169Val error:&psoError];
    if (!pso169Val) { if (error) *error = psoError; return NO; }
    id<MTLComputePipelineState> pso169Clr = [device newComputePipelineStateWithFunction:fn169Clr error:&psoError];
    if (!pso169Clr) { if (error) *error = psoError; return NO; }

    id<MTLBuffer> bandBuf = [device newBufferWithLength:kR169BandSlotStride * kR169BandSlotCount
                                                options:MTLResourceStorageModeShared];
    if (!bandBuf) {
        if (error) {
            *error = [NSError errorWithDomain:kR164ErrorDomain
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"r169 bandInvalid buffer alloc failed"}];
        }
        return NO;
    }
    _device = device;
    _pipeline = pso164;
    _ownedPipeline = nil;
    if (device.readWriteTextureSupport >= MTLReadWriteTextureTier2) {
        id<MTLFunction> owned = [lib newFunctionWithName:@"r217ProtectOwned"];
        if (owned) _ownedPipeline = [device newComputePipelineStateWithFunction:owned error:NULL];
    }
    _r169ValidatePipeline = pso169Val;
    _r169ClearPipeline = pso169Clr;
    _r169BandInvalidBuffer = bandBuf;
    return YES;
}

- (nullable id<MTLTexture>)encodeProtectOnCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
                                                sourceA:(nullable id<MTLTexture>)srcA
                                                sourceB:(nullable id<MTLTexture>)srcB
                                              internalM:(nullable id<MTLTexture>)srcM
                                                  error:(NSError * _Nullable * _Nullable)error {
    return [self encodeProtectOnCommandBuffer:commandBuffer sourceA:srcA sourceB:srcB
                                   internalM:srcM owned:NO error:error];
}

- (nullable id<MTLTexture>)encodeOwnedOutputOnCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
                                                sourceA:(nullable id<MTLTexture>)srcA
                                                sourceB:(nullable id<MTLTexture>)srcB
                                              internalM:(nullable id<MTLTexture>)srcM
                                                  error:(NSError * _Nullable * _Nullable)error {
    return [self encodeProtectOnCommandBuffer:commandBuffer sourceA:srcA sourceB:srcB
                                   internalM:srcM owned:YES error:error];
}

- (nullable id<MTLTexture>)encodeProtectOnCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
                                                sourceA:(nullable id<MTLTexture>)srcA
                                                sourceB:(nullable id<MTLTexture>)srcB
                                              internalM:(nullable id<MTLTexture>)srcM
                                                  owned:(BOOL)owned
                                                  error:(NSError * _Nullable * _Nullable)error {
    _lastEncodeR164 = NO;
    _lastEncodeR169 = NO;
    _lastEncodeR184Souls = NO;
    _lastEncodeR169BandCounted = NO;
    _lastEncodeR169SlotOffset = 0;

    if (!_enabled && !_letterboxEnabled && !_soulsEnabled) {
        __atomic_add_fetch(&_skippedDisabled, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169SkippedDisabled, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r184SoulsSkippedDisabled, 1, __ATOMIC_RELAXED);
        return nil;
    }
    if (_enabled) {
        __atomic_add_fetch(&_considered, 1, __ATOMIC_RELAXED);
    } else {
        __atomic_add_fetch(&_skippedDisabled, 1, __ATOMIC_RELAXED);
    }
    if (_letterboxEnabled) {
        __atomic_add_fetch(&_r169Considered, 1, __ATOMIC_RELAXED);
    } else {
        __atomic_add_fetch(&_r169SkippedDisabled, 1, __ATOMIC_RELAXED);
    }
    if (_soulsEnabled) {
        __atomic_add_fetch(&_r184SoulsConsidered, 1, __ATOMIC_RELAXED);
    } else {
        __atomic_add_fetch(&_r184SoulsSkippedDisabled, 1, __ATOMIC_RELAXED);
    }

    if (!commandBuffer || !srcA || !srcB || !srcM) {
        if (_enabled) {
            __atomic_add_fetch(&_skippedInvalidInput, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassNil, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:@"R164_HUD_PROTECT=BYPASS reason=nil-command-buffer-or-texture"];
        }
        if (_letterboxEnabled) {
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:@"R169_LETTERBOX_PROTECT=BYPASS reason=nil-command-buffer-or-texture"];
        }
        if (_soulsEnabled) {
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:@"R184_SOULS_PROTECT=BYPASS reason=nil-command-buffer-or-texture"];
        }
        return nil;
    }

    id<MTLDevice> device = commandBuffer.device;
    if (!device ||
        srcA.device.registryID != device.registryID ||
        srcB.device.registryID != device.registryID ||
        srcM.device.registryID != device.registryID) {
        if (_enabled) {
            __atomic_add_fetch(&_skippedInvalidInput, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassDevice, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:@"R164_HUD_PROTECT=BYPASS reason=device-mismatch"];
        }
        if (_letterboxEnabled) {
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:@"R169_LETTERBOX_PROTECT=BYPASS reason=device-mismatch"];
        }
        if (_soulsEnabled) {
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:@"R184_SOULS_PROTECT=BYPASS reason=device-mismatch"];
        }
        return nil;
    }

    const NSUInteger width = srcM.width;
    const NSUInteger height = srcM.height;
    if (width == 0 || height == 0 ||
        srcA.width != width || srcA.height != height ||
        srcB.width != width || srcB.height != height) {
        if (_enabled) {
            __atomic_add_fetch(&_skippedInvalidInput, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassDim, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:[NSString stringWithFormat:
                @"R164_HUD_PROTECT=BYPASS reason=dimension-mismatch a=%lux%lu b=%lux%lu m=%lux%lu",
                (unsigned long)srcA.width, (unsigned long)srcA.height,
                (unsigned long)srcB.width, (unsigned long)srcB.height,
                (unsigned long)width, (unsigned long)height]];
        }
        if (_letterboxEnabled) {
            __atomic_add_fetch(&_r169BypassDim, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:[NSString stringWithFormat:
                @"R169_LETTERBOX_PROTECT=BYPASS reason=dimension-mismatch a=%lux%lu b=%lux%lu m=%lux%lu",
                (unsigned long)srcA.width, (unsigned long)srcA.height,
                (unsigned long)srcB.width, (unsigned long)srcB.height,
                (unsigned long)width, (unsigned long)height]];
        }
        if (_soulsEnabled) {
            __atomic_add_fetch(&_r184SoulsBypassDim, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:[NSString stringWithFormat:
                @"R184_SOULS_PROTECT=BYPASS reason=dimension-mismatch a=%lux%lu b=%lux%lu m=%lux%lu",
                (unsigned long)srcA.width, (unsigned long)srcA.height,
                (unsigned long)srcB.width, (unsigned long)srcB.height,
                (unsigned long)width, (unsigned long)height]];
        }
        return nil;
    }

    if (!R164IsSupportedSourceFormat(srcA.pixelFormat) ||
        srcA.pixelFormat != srcB.pixelFormat ||
        srcM.pixelFormat != srcA.pixelFormat) {
        if (_enabled) {
            __atomic_add_fetch(&_skippedInvalidInput, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassFormat, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:[NSString stringWithFormat:
                @"R164_HUD_PROTECT=BYPASS reason=unsupported-pixel-format a=%lu b=%lu m=%lu",
                (unsigned long)srcA.pixelFormat,
                (unsigned long)srcB.pixelFormat,
                (unsigned long)srcM.pixelFormat]];
        }
        if (_letterboxEnabled) {
            __atomic_add_fetch(&_r169BypassFormat, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:[NSString stringWithFormat:
                @"R169_LETTERBOX_PROTECT=BYPASS reason=unsupported-pixel-format a=%lu b=%lu m=%lu",
                (unsigned long)srcA.pixelFormat,
                (unsigned long)srcB.pixelFormat,
                (unsigned long)srcM.pixelFormat]];
        }
        if (_soulsEnabled) {
            __atomic_add_fetch(&_r184SoulsBypassFormat, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:[NSString stringWithFormat:
                @"R184_SOULS_PROTECT=BYPASS reason=unsupported-pixel-format a=%lu b=%lu m=%lu",
                (unsigned long)srcA.pixelFormat,
                (unsigned long)srcB.pixelFormat,
                (unsigned long)srcM.pixelFormat]];
        }
        return nil;
    }

    if ((srcA.usage & MTLTextureUsageShaderRead) == 0 ||
        (srcB.usage & MTLTextureUsageShaderRead) == 0 ||
        (srcM.usage & MTLTextureUsageShaderRead) == 0) {
        if (_enabled) {
            __atomic_add_fetch(&_skippedInvalidInput, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassUsage, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:@"R164_HUD_PROTECT=BYPASS reason=missing-shader-read-usage"];
        }
        if (_letterboxEnabled) {
            __atomic_add_fetch(&_r169BypassUsage, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:@"R169_LETTERBOX_PROTECT=BYPASS reason=missing-shader-read-usage"];
        }
        if (_soulsEnabled) {
            __atomic_add_fetch(&_r184SoulsBypassUsage, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:@"R184_SOULS_PROTECT=BYPASS reason=missing-shader-read-usage"];
        }
        return nil;
    }

    R157HudCaptureLayout roiLayout = {0};
    BOOL r164Active = NO;
    if (_enabled) {
        if (R157HudCaptureMapReferenceROI(width, height,
                                          kR164BarsRefX, kR164BarsRefY,
                                          kR164BarsRefW, kR164BarsRefH,
                                          &roiLayout)) {
            r164Active = YES;
            __atomic_add_fetch(&_eligible, 1, __ATOMIC_RELAXED);
        } else {
            __atomic_add_fetch(&_skippedInvalidInput, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassRoi, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:[NSString stringWithFormat:
                @"R164_HUD_PROTECT=BYPASS reason=roi-unsupported-geometry size=%lux%lu",
                (unsigned long)width, (unsigned long)height]];
        }
    }

    BOOL r169Active = NO;
    if (_letterboxEnabled) {
        if (R169IsSupportedLetterboxGeometry(width, height)) {
            r169Active = YES;
            __atomic_add_fetch(&_r169Eligible, 1, __ATOMIC_RELAXED);
            if (width == kR169ExactWidth1472) {
                __atomic_add_fetch(&_r169Eligible1472, 1, __ATOMIC_RELAXED);
            } else {
                __atomic_add_fetch(&_r169Eligible1470, 1, __ATOMIC_RELAXED);
            }
        } else {
            __atomic_add_fetch(&_r169BypassDim, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:[NSString stringWithFormat:
                @"R169_LETTERBOX_PROTECT=BYPASS reason=unsupported-geometry size=%lux%lu expected=1472x956|1470x956",
                (unsigned long)width, (unsigned long)height]];
        }
    }

    // R184/R185 strict geometry gate: Souls protection activates ONLY at exact 1470x956.
    BOOL r184SoulsActive = NO;
    if (_soulsEnabled) {
        if (R184IsSupportedSoulsGeometry(width, height)) {
            r184SoulsActive = YES;
            __atomic_add_fetch(&_r184SoulsEligible, 1, __ATOMIC_RELAXED);
        } else {
            __atomic_add_fetch(&_r184SoulsBypassDim, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:[NSString stringWithFormat:
                @"R184_SOULS_PROTECT=BYPASS reason=unsupported-geometry size=%lux%lu expected=1470x956",
                (unsigned long)width, (unsigned long)height]];
        }
    }

    if (!r164Active && !r169Active && !r184SoulsActive) {
        return nil;
    }

    NSError *psoError = nil;
    if (![self ensurePipelinesForDevice:device error:&psoError]) {
        if (error) *error = psoError;
        if (r164Active) {
            __atomic_add_fetch(&_encodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassPipeline, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:[NSString stringWithFormat:
                @"R164_HUD_PROTECT=BYPASS reason=pipeline-compile-failed err=%s",
                psoError.localizedDescription.UTF8String ?: "unknown"]];
        }
        if (r169Active) {
            __atomic_add_fetch(&_r169EncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169BypassPipeline, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:[NSString stringWithFormat:
                @"R169_LETTERBOX_PROTECT=BYPASS reason=pipeline-compile-failed err=%s",
                psoError.localizedDescription.UTF8String ?: "unknown"]];
        }
        if (r184SoulsActive) {
            __atomic_add_fetch(&_r184SoulsEncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsBypassPipeline, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:[NSString stringWithFormat:
                @"R184_SOULS_PROTECT=BYPASS reason=pipeline-compile-failed err=%s",
                psoError.localizedDescription.UTF8String ?: "unknown"]];
        }
        return nil;
    }

    // No thread samples a neighboring output pixel. Only the final SDK
    // texture is mutable here. Source and temporal history stay immutable.
    BOOL inPlace = owned && _ownedPipeline && srcM != srcA && srcM != srcB &&
        srcM.storageMode == MTLStorageModePrivate && !srcM.framebufferOnly &&
        (srcM.usage & MTLTextureUsageShaderWrite);
    id<MTLTexture> protectedOutput = srcM;
    if (!inPlace) {
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:srcM.pixelFormat
                                                               width:width
                                                              height:height
                                                           mipmapped:NO];
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        protectedOutput = [device newTextureWithDescriptor:desc];
    }
    if (!protectedOutput) {
        if (r164Active) {
            __atomic_add_fetch(&_encodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassAlloc, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:@"R164_HUD_PROTECT=BYPASS reason=protected-texture-allocation-failed"];
        }
        if (r169Active) {
            __atomic_add_fetch(&_r169EncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169BypassBuffer, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:@"R169_LETTERBOX_PROTECT=BYPASS reason=protected-texture-allocation-failed"];
        }
        if (r184SoulsActive) {
            __atomic_add_fetch(&_r184SoulsEncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsBypassAlloc, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:@"R184_SOULS_PROTECT=BYPASS reason=protected-texture-allocation-failed"];
        }
        return nil;
    }

    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    if (!blit) {
        if (r164Active) {
            __atomic_add_fetch(&_encodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassEncoder, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:@"R164_HUD_PROTECT=BYPASS reason=blit-encoder-nil"];
        }
        if (r169Active) {
            __atomic_add_fetch(&_r169EncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169BypassEncoder, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:@"R169_LETTERBOX_PROTECT=BYPASS reason=blit-encoder-nil"];
        }
        if (r184SoulsActive) {
            __atomic_add_fetch(&_r184SoulsEncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsBypassEncoder, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:@"R184_SOULS_PROTECT=BYPASS reason=blit-encoder-nil"];
        }
        return nil;
    }
    if (!inPlace) [blit copyFromTexture:srcM
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(width, height, 1)
                toTexture:protectedOutput
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    const NSUInteger r169SlotOffset =
        r169Active ? ((_r169BandSlotCursor % kR169BandSlotCount) * kR169BandSlotStride) : 0;
    if (r169Active) {
        _r169BandSlotCursor++;
        [blit fillBuffer:_r169BandInvalidBuffer
                   range:NSMakeRange(r169SlotOffset, kR169BandSlotStride)
                   value:0];
    }
    [blit endEncoding];

    id<MTLComputeCommandEncoder> compute = [commandBuffer computeCommandEncoder];
    if (!compute) {
        if (r164Active) {
            __atomic_add_fetch(&_encodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_bypassEncoder, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
            [self logBoundedWarning:@"R164_HUD_PROTECT=BYPASS reason=compute-encoder-nil"];
        }
        if (r169Active) {
            __atomic_add_fetch(&_r169EncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169BypassEncoder, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
            [self logR169BoundedWarning:@"R169_LETTERBOX_PROTECT=BYPASS reason=compute-encoder-nil"];
        }
        if (r184SoulsActive) {
            __atomic_add_fetch(&_r184SoulsEncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsBypassEncoder, 1, __ATOMIC_RELAXED);
            __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
            [self logR184SoulsBoundedWarning:@"R184_SOULS_PROTECT=BYPASS reason=compute-encoder-nil"];
        }
        return nil;
    }

    if (r164Active || r184SoulsActive) {
        [compute setComputePipelineState:inPlace ? _ownedPipeline : _pipeline];
        [compute setTexture:srcA atIndex:0];
        [compute setTexture:srcB atIndex:1];
        [compute setTexture:srcM atIndex:2];
        if (!inPlace) [compute setTexture:protectedOutput atIndex:3];
    }

    const MTLSize threadsPerGroup = MTLSizeMake(16, 16, 1);
    if (r164Active) {
        R164HudBarsParams params = {
            .roiX = (uint32_t)roiLayout.x,
            .roiY = (uint32_t)roiLayout.y,
            .roiW = (uint32_t)roiLayout.width,
            .roiH = (uint32_t)roiLayout.height,
            .featherPx = kR164BarsFeatherPx,
        };
        [compute setBytes:&params length:sizeof(params) atIndex:0];

        const MTLSize threadgroups = MTLSizeMake((roiLayout.width + 15) / 16,
                                                 (roiLayout.height + 15) / 16,
                                                 1);
        [compute dispatchThreadgroups:threadgroups threadsPerThreadgroup:threadsPerGroup];
        __atomic_add_fetch(&_encoded, 1, __ATOMIC_RELAXED);
        _lastEncodeR164 = YES;
    }

    if (r184SoulsActive) {
        R164HudBarsParams soulsParams = {
            .roiX = kR184SoulsRoiX,
            .roiY = kR184SoulsRoiY,
            .roiW = kR184SoulsRoiW,
            .roiH = kR184SoulsRoiH,
            .featherPx = kR184SoulsFeatherPx,
        };
        [compute setBytes:&soulsParams length:sizeof(soulsParams) atIndex:0];

        const MTLSize soulsGroups = MTLSizeMake((kR184SoulsRoiW + 15) / 16,
                                                (kR184SoulsRoiH + 15) / 16,
                                                1);
        [compute dispatchThreadgroups:soulsGroups threadsPerThreadgroup:threadsPerGroup];
        __atomic_add_fetch(&_r184SoulsEncoded, 1, __ATOMIC_RELAXED);
        _lastEncodeR184Souls = YES;
    }

    if (r169Active) {
        R169LetterboxParams lparams = {
            .width = (uint32_t)width,
            .height = (uint32_t)height,
            .borderRows = (uint32_t)kR169BorderRows,
            .botStart = (uint32_t)kR169BotStart,
            .blackEps = kR169BlackEps,
        };
        [compute setComputePipelineState:_r169ValidatePipeline];
        [compute setTexture:srcA atIndex:0];
        [compute setTexture:srcB atIndex:1];
        [compute setBuffer:_r169BandInvalidBuffer offset:r169SlotOffset atIndex:0];
        [compute setBytes:&lparams length:sizeof(lparams) atIndex:1];
        [compute dispatchThreadgroups:MTLSizeMake(1, kR169BorderRows * 2, 1)
                threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];

        [compute setComputePipelineState:_r169ClearPipeline];
        [compute setTexture:srcA atIndex:0];
        [compute setTexture:srcB atIndex:1];
        [compute setTexture:protectedOutput atIndex:2];
        [compute setBuffer:_r169BandInvalidBuffer offset:r169SlotOffset atIndex:0];
        [compute setBytes:&lparams length:sizeof(lparams) atIndex:1];
        [compute dispatchThreadgroups:MTLSizeMake((width + 15) / 16,
                                                (kR169BorderRows * 2 + 15) / 16,
                                                1)
                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        __atomic_add_fetch(&_r169Encoded, 1, __ATOMIC_RELAXED);
        _lastEncodeR169 = YES;
        _lastEncodeR169SlotOffset = r169SlotOffset;
    }

    [compute endEncoding];
    return protectedOutput;
}

- (void)recordSkippedDisabled {
    if (!_enabled) {
        __atomic_add_fetch(&_skippedDisabled, 1, __ATOMIC_RELAXED);
    }
    if (!_letterboxEnabled) {
        __atomic_add_fetch(&_r169SkippedDisabled, 1, __ATOMIC_RELAXED);
    }
    if (!_soulsEnabled) {
        __atomic_add_fetch(&_r184SoulsSkippedDisabled, 1, __ATOMIC_RELAXED);
    }
}

- (void)recordDeadlineOrEpochSkip {
    if (_enabled) {
        __atomic_add_fetch(&_considered, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_skippedDeadlineOrEpoch, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
    }
    if (_letterboxEnabled) {
        __atomic_add_fetch(&_r169Considered, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169SkippedDeadlineOrEpoch, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
    }
    if (_soulsEnabled) {
        __atomic_add_fetch(&_r184SoulsConsidered, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r184SoulsSkippedDeadlineOrEpoch, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
    }
}

- (void)recordPostEncodeDeadlineOrEpochRefusal {
    if (_lastEncodeR164) {
        __atomic_add_fetch(&_skippedDeadlineOrEpoch, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
    }
    if (_lastEncodeR169) {
        __atomic_add_fetch(&_r169SkippedDeadlineOrEpoch, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
    }
    if (_lastEncodeR184Souls) {
        __atomic_add_fetch(&_r184SoulsSkippedDeadlineOrEpoch, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
    }
}

- (void)recordEncodeOrCompletionError {
    if (_lastEncodeR164) {
        __atomic_add_fetch(&_encodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_safeBypass, 1, __ATOMIC_RELAXED);
    }
    if (_lastEncodeR169) {
        __atomic_add_fetch(&_r169EncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169SafeBypass, 1, __ATOMIC_RELAXED);
    }
    if (_lastEncodeR184Souls) {
        __atomic_add_fetch(&_r184SoulsEncodeOrCompletionErrors, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r184SoulsSafeBypass, 1, __ATOMIC_RELAXED);
    }
}

- (void)recordR169CompletedBandTelemetry {
    if (!_lastEncodeR169 || _lastEncodeR169BandCounted || !_r169BandInvalidBuffer) {
        return;
    }
    _lastEncodeR169BandCounted = YES;
    const uint32_t *flags = (const uint32_t *)((const uint8_t *)_r169BandInvalidBuffer.contents + _lastEncodeR169SlotOffset);
    const BOOL topInvalid = (flags[0] != 0u);
    const BOOL botInvalid = (flags[1] != 0u);
    __atomic_add_fetch(&_r169BandsEligible, 2, __ATOMIC_RELAXED);
    if (topInvalid) {
        __atomic_add_fetch(&_r169TopRefused, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169BandsRefusedNonBlack, 1, __ATOMIC_RELAXED);
    } else {
        __atomic_add_fetch(&_r169TopCleared, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169BandsCleared, 1, __ATOMIC_RELAXED);
    }
    if (botInvalid) {
        __atomic_add_fetch(&_r169BotRefused, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169BandsRefusedNonBlack, 1, __ATOMIC_RELAXED);
    } else {
        __atomic_add_fetch(&_r169BotCleared, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_r169BandsCleared, 1, __ATOMIC_RELAXED);
    }
}

- (void)recordCompletedWithoutPumpOffer {
    if (_lastEncodeR164) {
        __atomic_add_fetch(&_completed, 1, __ATOMIC_RELAXED);
    }
    if (_lastEncodeR169) {
        __atomic_add_fetch(&_r169Completed, 1, __ATOMIC_RELAXED);
        [self recordR169CompletedBandTelemetry];
    }
    if (_lastEncodeR184Souls) {
        __atomic_add_fetch(&_r184SoulsCompleted, 1, __ATOMIC_RELAXED);
    }
}

- (void)recordCompletedAndOfferedToPumpAccepted:(BOOL)accepted {
    if (_lastEncodeR164) {
        __atomic_add_fetch(&_completed, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&_offeredToPump, 1, __ATOMIC_RELAXED);
        if (accepted) {
            __atomic_add_fetch(&_pumpAccepted, 1, __ATOMIC_RELAXED);
        } else {
            __atomic_add_fetch(&_pumpRejected, 1, __ATOMIC_RELAXED);
        }
    }
    if (_lastEncodeR169) {
        __atomic_add_fetch(&_r169Completed, 1, __ATOMIC_RELAXED);
        [self recordR169CompletedBandTelemetry];
    }
    if (_lastEncodeR184Souls) {
        __atomic_add_fetch(&_r184SoulsCompleted, 1, __ATOMIC_RELAXED);
    }
}

- (R164HudProtectStats)snapshotStats {
    R164HudProtectStats s = {0};
    s.enabled = _enabled ? 1 : 0;
    s.considered = __atomic_load_n(&_considered, __ATOMIC_RELAXED);
    s.eligible = __atomic_load_n(&_eligible, __ATOMIC_RELAXED);
    s.encoded = __atomic_load_n(&_encoded, __ATOMIC_RELAXED);
    s.completed = __atomic_load_n(&_completed, __ATOMIC_RELAXED);
    s.offeredToPump = __atomic_load_n(&_offeredToPump, __ATOMIC_RELAXED);
    s.pumpAccepted = __atomic_load_n(&_pumpAccepted, __ATOMIC_RELAXED);
    s.pumpRejected = __atomic_load_n(&_pumpRejected, __ATOMIC_RELAXED);
    s.safeBypass = __atomic_load_n(&_safeBypass, __ATOMIC_RELAXED);
    s.skippedDisabled = __atomic_load_n(&_skippedDisabled, __ATOMIC_RELAXED);
    s.skippedInvalidInput = __atomic_load_n(&_skippedInvalidInput, __ATOMIC_RELAXED);
    s.skippedDeadlineOrEpoch = __atomic_load_n(&_skippedDeadlineOrEpoch, __ATOMIC_RELAXED);
    s.encodeOrCompletionErrors = __atomic_load_n(&_encodeOrCompletionErrors, __ATOMIC_RELAXED);
    s.bypassNil = __atomic_load_n(&_bypassNil, __ATOMIC_RELAXED);
    s.bypassDevice = __atomic_load_n(&_bypassDevice, __ATOMIC_RELAXED);
    s.bypassDim = __atomic_load_n(&_bypassDim, __ATOMIC_RELAXED);
    s.bypassFormat = __atomic_load_n(&_bypassFormat, __ATOMIC_RELAXED);
    s.bypassUsage = __atomic_load_n(&_bypassUsage, __ATOMIC_RELAXED);
    s.bypassRoi = __atomic_load_n(&_bypassRoi, __ATOMIC_RELAXED);
    s.bypassPipeline = __atomic_load_n(&_bypassPipeline, __ATOMIC_RELAXED);
    s.bypassAlloc = __atomic_load_n(&_bypassAlloc, __ATOMIC_RELAXED);
    s.bypassEncoder = __atomic_load_n(&_bypassEncoder, __ATOMIC_RELAXED);

    s.r169Enabled = _letterboxEnabled ? 1 : 0;
    s.r169Considered = __atomic_load_n(&_r169Considered, __ATOMIC_RELAXED);
    s.r169Eligible = __atomic_load_n(&_r169Eligible, __ATOMIC_RELAXED);
    s.r169Eligible1472 = __atomic_load_n(&_r169Eligible1472, __ATOMIC_RELAXED);
    s.r169Eligible1470 = __atomic_load_n(&_r169Eligible1470, __ATOMIC_RELAXED);
    s.r169Encoded = __atomic_load_n(&_r169Encoded, __ATOMIC_RELAXED);
    s.r169Completed = __atomic_load_n(&_r169Completed, __ATOMIC_RELAXED);
    s.r169BandsEligible = __atomic_load_n(&_r169BandsEligible, __ATOMIC_RELAXED);
    s.r169BandsCleared = __atomic_load_n(&_r169BandsCleared, __ATOMIC_RELAXED);
    s.r169TopCleared = __atomic_load_n(&_r169TopCleared, __ATOMIC_RELAXED);
    s.r169BotCleared = __atomic_load_n(&_r169BotCleared, __ATOMIC_RELAXED);
    s.r169BandsRefusedNonBlack = __atomic_load_n(&_r169BandsRefusedNonBlack, __ATOMIC_RELAXED);
    s.r169TopRefused = __atomic_load_n(&_r169TopRefused, __ATOMIC_RELAXED);
    s.r169BotRefused = __atomic_load_n(&_r169BotRefused, __ATOMIC_RELAXED);
    s.r169SafeBypass = __atomic_load_n(&_r169SafeBypass, __ATOMIC_RELAXED);
    s.r169SkippedDisabled = __atomic_load_n(&_r169SkippedDisabled, __ATOMIC_RELAXED);
    s.r169SkippedDeadlineOrEpoch = __atomic_load_n(&_r169SkippedDeadlineOrEpoch, __ATOMIC_RELAXED);
    s.r169EncodeOrCompletionErrors = __atomic_load_n(&_r169EncodeOrCompletionErrors, __ATOMIC_RELAXED);
    s.r169BypassDim = __atomic_load_n(&_r169BypassDim, __ATOMIC_RELAXED);
    s.r169BypassFormat = __atomic_load_n(&_r169BypassFormat, __ATOMIC_RELAXED);
    s.r169BypassUsage = __atomic_load_n(&_r169BypassUsage, __ATOMIC_RELAXED);
    s.r169BypassPipeline = __atomic_load_n(&_r169BypassPipeline, __ATOMIC_RELAXED);
    s.r169BypassBuffer = __atomic_load_n(&_r169BypassBuffer, __ATOMIC_RELAXED);
    s.r169BypassEncoder = __atomic_load_n(&_r169BypassEncoder, __ATOMIC_RELAXED);

    s.r184SoulsEnabled = _soulsEnabled ? 1 : 0;
    s.r184SoulsConsidered = __atomic_load_n(&_r184SoulsConsidered, __ATOMIC_RELAXED);
    s.r184SoulsEligible = __atomic_load_n(&_r184SoulsEligible, __ATOMIC_RELAXED);
    s.r184SoulsEncoded = __atomic_load_n(&_r184SoulsEncoded, __ATOMIC_RELAXED);
    s.r184SoulsCompleted = __atomic_load_n(&_r184SoulsCompleted, __ATOMIC_RELAXED);
    s.r184SoulsSafeBypass = __atomic_load_n(&_r184SoulsSafeBypass, __ATOMIC_RELAXED);
    s.r184SoulsSkippedDisabled = __atomic_load_n(&_r184SoulsSkippedDisabled, __ATOMIC_RELAXED);
    s.r184SoulsSkippedDeadlineOrEpoch = __atomic_load_n(&_r184SoulsSkippedDeadlineOrEpoch, __ATOMIC_RELAXED);
    s.r184SoulsEncodeOrCompletionErrors = __atomic_load_n(&_r184SoulsEncodeOrCompletionErrors, __ATOMIC_RELAXED);
    s.r184SoulsBypassDim = __atomic_load_n(&_r184SoulsBypassDim, __ATOMIC_RELAXED);
    s.r184SoulsBypassFormat = __atomic_load_n(&_r184SoulsBypassFormat, __ATOMIC_RELAXED);
    s.r184SoulsBypassUsage = __atomic_load_n(&_r184SoulsBypassUsage, __ATOMIC_RELAXED);
    s.r184SoulsBypassPipeline = __atomic_load_n(&_r184SoulsBypassPipeline, __ATOMIC_RELAXED);
    s.r184SoulsBypassAlloc = __atomic_load_n(&_r184SoulsBypassAlloc, __ATOMIC_RELAXED);
    s.r184SoulsBypassEncoder = __atomic_load_n(&_r184SoulsBypassEncoder, __ATOMIC_RELAXED);
    return s;
}

- (NSString *)summaryLine {
    R164HudProtectStats s = [self snapshotStats];
    return [NSString stringWithFormat:
        @"R164_HUD_PROTECT=SUMMARY enabled=%llu considered=%llu eligible=%llu "
        @"encoded=%llu completed=%llu offeredToPump=%llu pumpAccepted=%llu pumpRejected=%llu "
        @"safeBypass=%llu skippedDisabled=%llu skippedInvalidInput=%llu "
        @"skippedDeadlineOrEpoch=%llu encodeOrCompletionErrors=%llu "
        @"bypassNil=%llu bypassDevice=%llu bypassDim=%llu bypassFormat=%llu "
        @"bypassUsage=%llu bypassRoi=%llu bypassPipeline=%llu bypassAlloc=%llu bypassEncoder=%llu",
        (unsigned long long)s.enabled,
        (unsigned long long)s.considered,
        (unsigned long long)s.eligible,
        (unsigned long long)s.encoded,
        (unsigned long long)s.completed,
        (unsigned long long)s.offeredToPump,
        (unsigned long long)s.pumpAccepted,
        (unsigned long long)s.pumpRejected,
        (unsigned long long)s.safeBypass,
        (unsigned long long)s.skippedDisabled,
        (unsigned long long)s.skippedInvalidInput,
        (unsigned long long)s.skippedDeadlineOrEpoch,
        (unsigned long long)s.encodeOrCompletionErrors,
        (unsigned long long)s.bypassNil,
        (unsigned long long)s.bypassDevice,
        (unsigned long long)s.bypassDim,
        (unsigned long long)s.bypassFormat,
        (unsigned long long)s.bypassUsage,
        (unsigned long long)s.bypassRoi,
        (unsigned long long)s.bypassPipeline,
        (unsigned long long)s.bypassAlloc,
        (unsigned long long)s.bypassEncoder];
}

- (NSString *)r169SummaryLine {
    R164HudProtectStats s = [self snapshotStats];
    return [NSString stringWithFormat:
        @"R169_LETTERBOX_PROTECT=SUMMARY enabled=%llu considered=%llu eligible=%llu "
        @"eligible1472=%llu eligible1470=%llu encoded=%llu completed=%llu "
        @"bandsEligible=%llu bandsCleared=%llu topCleared=%llu botCleared=%llu "
        @"bandsRefusedNonBlack=%llu topRefused=%llu botRefused=%llu "
        @"safeBypass=%llu skippedDisabled=%llu "
        @"skippedDeadlineOrEpoch=%llu encodeOrCompletionErrors=%llu "
        @"bypassDim=%llu bypassFormat=%llu bypassUsage=%llu "
        @"bypassPipeline=%llu bypassBuffer=%llu bypassEncoder=%llu",
        (unsigned long long)s.r169Enabled,
        (unsigned long long)s.r169Considered,
        (unsigned long long)s.r169Eligible,
        (unsigned long long)s.r169Eligible1472,
        (unsigned long long)s.r169Eligible1470,
        (unsigned long long)s.r169Encoded,
        (unsigned long long)s.r169Completed,
        (unsigned long long)s.r169BandsEligible,
        (unsigned long long)s.r169BandsCleared,
        (unsigned long long)s.r169TopCleared,
        (unsigned long long)s.r169BotCleared,
        (unsigned long long)s.r169BandsRefusedNonBlack,
        (unsigned long long)s.r169TopRefused,
        (unsigned long long)s.r169BotRefused,
        (unsigned long long)s.r169SafeBypass,
        (unsigned long long)s.r169SkippedDisabled,
        (unsigned long long)s.r169SkippedDeadlineOrEpoch,
        (unsigned long long)s.r169EncodeOrCompletionErrors,
        (unsigned long long)s.r169BypassDim,
        (unsigned long long)s.r169BypassFormat,
        (unsigned long long)s.r169BypassUsage,
        (unsigned long long)s.r169BypassPipeline,
        (unsigned long long)s.r169BypassBuffer,
        (unsigned long long)s.r169BypassEncoder];
}

- (NSString *)r184SoulsSummaryLine {
    R164HudProtectStats s = [self snapshotStats];
    return [NSString stringWithFormat:
        @"R184_SOULS_PROTECT=SUMMARY enabled=%llu considered=%llu eligible=%llu "
        @"encoded=%llu completed=%llu safeBypass=%llu skippedDisabled=%llu "
        @"skippedDeadlineOrEpoch=%llu encodeOrCompletionErrors=%llu "
        @"bypassDim=%llu bypassFormat=%llu bypassUsage=%llu "
        @"bypassPipeline=%llu bypassAlloc=%llu bypassEncoder=%llu",
        (unsigned long long)s.r184SoulsEnabled,
        (unsigned long long)s.r184SoulsConsidered,
        (unsigned long long)s.r184SoulsEligible,
        (unsigned long long)s.r184SoulsEncoded,
        (unsigned long long)s.r184SoulsCompleted,
        (unsigned long long)s.r184SoulsSafeBypass,
        (unsigned long long)s.r184SoulsSkippedDisabled,
        (unsigned long long)s.r184SoulsSkippedDeadlineOrEpoch,
        (unsigned long long)s.r184SoulsEncodeOrCompletionErrors,
        (unsigned long long)s.r184SoulsBypassDim,
        (unsigned long long)s.r184SoulsBypassFormat,
        (unsigned long long)s.r184SoulsBypassUsage,
        (unsigned long long)s.r184SoulsBypassPipeline,
        (unsigned long long)s.r184SoulsBypassAlloc,
        (unsigned long long)s.r184SoulsBypassEncoder];
}

@end
