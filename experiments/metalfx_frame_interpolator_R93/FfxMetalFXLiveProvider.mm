// SPDX-License-Identifier: Apache-2.0
#import "FfxMetalFXLiveProvider.h"

#import <MetalFX/MetalFX.h>

#include "framegen/metal.hpp"
#include "framegen/frame_generator.hpp"
#include <cmath>
#include <optional>
#include "metal_display_pacer.hpp"

#include <memory>
#include <mutex>

namespace {

NSError *make_ns_error(NSInteger code, const char *msg) {
    NSString *desc = msg ? [NSString stringWithUTF8String:msg] : @"Unknown error";
    return [NSError errorWithDomain:@"org.framegen.ffx_live_provider"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: desc}];
}

} // namespace

@implementation FfxMetalFXLiveProvider {
    framegen::metal::Device _adapter;
    std::optional<framegen::FrameGenerator> _generator;
    std::mutex _streamMutex;
    FGMetalOutputPass _outputPass;
    std::shared_ptr<framegen::GpuCompletion> _quarantined;
    FGMetalSourceTime _last;
    BOOL _historyValid;
    BOOL _lastWasTimed;
    framegen::metal::MetalDisplayPacer _displayPacer;
}

+ (BOOL)supportsDevice:(id<MTLDevice>)device {
    if (!device) return NO;
    if (@available(macOS 26.0, *)) {
        if ([MTLFXFrameInterpolatorDescriptor class] == nil) return NO;
        return [MTLFXFrameInterpolatorDescriptor supportsDevice:device];
    }
    return NO;
}

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height
                                  error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) return nil;

    if (![FfxMetalFXLiveProvider supportsDevice:device]) {
        if (error) *error = make_ns_error(1, "MTLFXFrameInterpolator is not supported on this device/OS");
        return nil;
    }
    if (width < 64 || height < 64 || width > 16384 || height > 16384) {
        if (error) *error = make_ns_error(2, "Dimensions must be between 64 and 16384");
        return nil;
    }

    // Pin the backend even in a host process configured for a different SDK
    // engine. A single device owns compiled kernels across OFF/ON epochs.
    __weak FfxMetalFXLiveProvider *weakSelf = self;
    framegen::metal::FfxOptions opts{};
    opts.stabilize_before_automatic_hud = true;
    opts.recover_moving_midpoints = true;
    opts.encode_output = ^(id<MTLCommandBuffer> cb, id<MTLTexture> texture) {
        FfxMetalFXLiveProvider *owner = weakSelf;
        if (owner && owner->_outputPass) owner->_outputPass(cb, texture);
    };
    auto adapter = framegen::metal::Device::create_ffx(device, opts);
    if (!adapter) {
        if (error) *error = make_ns_error(3, adapter.error().message.c_str());
        return nil;
    }
    _adapter = std::move(*adapter);
    auto generator = framegen::FrameGenerator::create(_adapter.backend());
    if (!generator) {
        if (error) *error = make_ns_error(4, generator.error().message.c_str());
        return nil;
    }
    _generator.emplace(std::move(*generator));
    return self;
}

- (id<MTLTexture>)interpolatePreviousColor:(id<MTLTexture>)previous
                             currentColor:(id<MTLTexture>)current
                                deltaTime:(float)delta
                                    error:(NSError **)error {
    // Untimed callers cannot prove continuity. Use an isolated submission.
    if (!std::isfinite(delta) || delta <= 0 || delta > 60) {
        if (error) *error = make_ns_error(5, "Invalid frame interval");
        return nil;
    }
    const FGMetalSourceTime a{1, 1, 1}, b{2, 1 + (uint64_t)llround(delta * 1e9), 1};
    return [self submitPrevious:previous to:current startTime:a endTime:b timed:NO
                 encodeOutput:nil gpuNs:nullptr error:error];
}

- (id<MTLTexture>)generateFrom:(id<MTLTexture>)previous
                           to:(id<MTLTexture>)current
                    startTime:(FGMetalSourceTime)a
                      endTime:(FGMetalSourceTime)b
                 encodeOutput:(FGMetalOutputPass)encodeOutput
                        gpuNs:(uint64_t *)gpuNs
                        error:(NSError **)error {
    return [self submitPrevious:previous to:current startTime:a endTime:b timed:YES
                 encodeOutput:encodeOutput gpuNs:gpuNs error:error];
}

- (id<MTLTexture>)submitPrevious:(id<MTLTexture>)previous
                           to:(id<MTLTexture>)current
                    startTime:(FGMetalSourceTime)a
                      endTime:(FGMetalSourceTime)b
                         timed:(BOOL)timed
                 encodeOutput:(FGMetalOutputPass)encodeOutput
                        gpuNs:(uint64_t *)gpuNs
                        error:(NSError **)error {
    std::scoped_lock lock(_streamMutex);
    if (gpuNs) *gpuNs = 0;
    if (_quarantined) {
        if (!_quarantined->is_complete()) {
            if (error) *error = make_ns_error(FGMetalLiveGpuTimeout, "Previous Metal submission is still pending");
            return nil;
        }
        _quarantined.reset();
    }
    if (!a.ordinal || !b.ordinal || b.ordinal != a.ordinal + 1 || !a.epoch ||
        a.epoch != b.epoch || b.timestampNs <= a.timestampNs || b.timestampNs > INT64_MAX ||
        (timed && _lastWasTimed && _historyValid && (a.epoch < _last.epoch ||
         (a.epoch == _last.epoch && b.ordinal <= _last.ordinal)))) {
        if (error) *error = make_ns_error(6, "Stale or unordered live frame pair");
        return nil;
    }
    auto wrap = [&](id<MTLTexture> tex) {
        return _adapter.wrap_texture(tex, tex.pixelFormat == MTLPixelFormatRGBA16Float
            ? framegen::ColorSpace::linear_srgb : framegen::ColorSpace::srgb,
            framegen::AlphaMode::opaque);
    };
    auto prev = wrap(previous), curr = wrap(current);
    if (!prev || !curr) {
        if (error) *error = make_ns_error(7, (!prev ? prev.error() : curr.error()).message.c_str());
        return nil;
    }
    framegen::FrameSubmission pair{};
    pair.previous.texture = *prev;
    pair.current.texture = *curr;
    pair.previous.timing = {a.ordinal, (int64_t)a.timestampNs, a.epoch};
    pair.current.timing = {b.ordinal, (int64_t)b.timestampNs, b.epoch};
    pair.reset_history = !timed || !_lastWasTimed || !_historyValid || a.epoch != _last.epoch ||
        a.ordinal != _last.ordinal || a.timestampNs != _last.timestampNs;
    // A reset with temporal quality enabled forces an endpoint fallback.
    // Untimed isolated callers must still get an interpolated frame.
    if (timed) pair.temporal_quality.policy = framegen::TemporalQualityPolicy::continuous_source_blend;
    pair.hud_options.mode = framegen::HudMode::automatic_protection;
    _historyValid = NO;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    _outputPass = ^(id<MTLCommandBuffer> cb, id<MTLTexture> output) {
        if (encodeOutput) encodeOutput(cb, output);
        [cb addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(finished); }];
    };
    auto result = _generator->submit(pair);
    _outputPass = nil;
    if (!result) {
        if (error) *error = make_ns_error(8, result.error().message.c_str());
        return nil;
    }
    // The FFX path uses one command buffer. Keep its resources alive on a
    // timeout and prohibit reuse until Metal reports a terminal state.
    if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC))) {
        _quarantined = result->completion;
        if (error) *error = make_ns_error(FGMetalLiveGpuTimeout, "Metal completion exceeded 500 ms");
        return nil;
    }
    if (result->completion->poll_status() != framegen::GpuCompletionStatus::complete) {
        if (error) *error = make_ns_error(9, "Metal frame generation failed");
        return nil;
    }
    if (gpuNs) *gpuNs = result->completion->gpu_execution_time_ns().value_or(0);
    _lastWasTimed = timed;
    _last = b;
    _historyValid = YES;
    return _adapter.native_texture(result->texture);
}

- (void)invalidateHistory {
    std::scoped_lock lock(_streamMutex);
    _historyValid = NO;
}

- (BOOL)historyValid {
    std::scoped_lock lock(_streamMutex);
    return _historyValid;
}

- (void)configureAutoVrrPacing:(BOOL)enabled {
    framegen::pacing::VrrPacerConfig cfg{};
    if (enabled) {
        cfg.vsync = framegen::pacing::VSyncPolicy::passthrough;
        cfg.cap_mode = framegen::pacing::FpsCapMode::auto_vrr;
    }
    _displayPacer.set_config(cfg);
}

- (void)paceBeforeNextDrawable:(CAMetalLayer *)layer {
    _displayPacer.apply_sync_policy(layer, YES);
    _displayPacer.pace_before_next_drawable(layer, 1.0);
}

- (void)paceSourceBeforeNextDrawable:(CAMetalLayer *)layer {
    // The display pump owns displaySyncEnabled. Reserve
    // two output intervals per game frame without a second display-side wait.
    _displayPacer.pace_before_next_drawable(layer, 2.0);
}

- (double)outputCap {
    return framegen::pacing::effective_fps_cap(_displayPacer.config(), _displayPacer.display_refresh_hz());
}

- (double)measuredOutputFps {
    return _displayPacer.measured_fps();
}

@end
