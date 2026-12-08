// SPDX-License-Identifier: Apache-2.0
#import "FfxMetalFXLiveProvider.h"

#import <MetalFX/MetalFX.h>

#include "ffx_optical_flow.hpp"
#include "metal_display_pacer.hpp"

#include <memory>

namespace {

NSError *make_ns_error(NSInteger code, const char *msg) {
    NSString *desc = msg ? [NSString stringWithUTF8String:msg] : @"Unknown error";
    return [NSError errorWithDomain:@"org.framegen.ffx_live_provider"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: desc}];
}

} // namespace

@implementation FfxMetalFXLiveProvider {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLTexture> _outputTexture;
    NSUInteger _width;
    NSUInteger _height;
    BOOL _historyValid;
    std::unique_ptr<framegen::metal::detail::FfxOpticalFlowPipeline> _pipeline;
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
    if (width < 64 || height < 64) {
        if (error) *error = make_ns_error(2, "Dimensions must be at least 64x64");
        return nil;
    }

    auto pipe_res = framegen::metal::detail::FfxOpticalFlowPipeline::create(device);
    if (!pipe_res) {
        if (error) *error = make_ns_error(3, pipe_res.error().message.c_str());
        return nil;
    }
    if (auto r = (*pipe_res)->ensure_resources(
            static_cast<std::uint32_t>(width),
            static_cast<std::uint32_t>(height),
            MTLPixelFormatBGRA8Unorm);
        !r) {
        if (error) *error = make_ns_error(4, r.error().message.c_str());
        return nil;
    }

    _queue = [device newCommandQueue];
    if (!_queue) {
        if (error) *error = make_ns_error(5, "Failed to create MTLCommandQueue");
        return nil;
    }

    MTLTextureDescriptor *outDesc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:width
                                                          height:height
                                                       mipmapped:NO];
    outDesc.storageMode = MTLStorageModePrivate;
    outDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    _outputTexture = [device newTextureWithDescriptor:outDesc];
    if (!_outputTexture) {
        if (error) *error = make_ns_error(6, "Failed to allocate output texture");
        return nil;
    }

    _device = device;
    _width = width;
    _height = height;
    _historyValid = NO;
    _pipeline = std::move(*pipe_res);
    return self;
}

- (nullable id<MTLTexture>)interpolatePreviousColor:(id<MTLTexture>)previousColor
                                       currentColor:(id<MTLTexture>)currentColor
                                          deltaTime:(float)deltaTime
                                              error:(NSError * _Nullable * _Nullable)error {
    if (!previousColor || !currentColor || !_pipeline) {
        if (error) *error = make_ns_error(7, "Invalid textures or uninitialized provider");
        return nil;
    }

    const NSUInteger w = currentColor.width;
    const NSUInteger h = currentColor.height;
    if (w != _width || h != _height || currentColor.pixelFormat != _outputTexture.pixelFormat) {
        _width = w;
        _height = h;
        _historyValid = NO;
        MTLTextureDescriptor *outDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:currentColor.pixelFormat
                                                               width:w
                                                              height:h
                                                           mipmapped:NO];
        outDesc.storageMode = MTLStorageModePrivate;
        outDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        _outputTexture = [_device newTextureWithDescriptor:outDesc];
        if (!_outputTexture) {
            if (error) *error = make_ns_error(8, "Failed to reallocate output texture on resize");
            return nil;
        }
    }

    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    if (!cb) {
        if (error) *error = make_ns_error(9, "Failed to allocate MTLCommandBuffer");
        return nil;
    }

    framegen::metal::detail::FfxOpticalFlowPipeline::Options opts{};
    opts.enable_scd = true;
    opts.enable_hud_stability = true;

    const bool reset = (_historyValid == NO);
    if (auto r = _pipeline->encode_interpolate(
            cb, previousColor, currentColor, _outputTexture, deltaTime, reset, opts);
        !r) {
        if (error) *error = make_ns_error(10, r.error().message.c_str());
        return nil;
    }

    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        if (error) *error = cb.error ? cb.error : make_ns_error(11, "Metal command buffer execution failed");
        return nil;
    }

    _historyValid = YES;
    return _outputTexture;
}

- (void)invalidateHistory {
    _historyValid = NO;
}

- (BOOL)historyValid {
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

- (double)measuredOutputFps {
    return _displayPacer.measured_fps();
}

@end
