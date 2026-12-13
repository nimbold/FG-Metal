// SPDX-License-Identifier: Apache-2.0
#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

NS_ASSUME_NONNULL_BEGIN

enum { FGMetalLiveGpuTimeout = 10 };

typedef void (^FGMetalOutputPass)(id<MTLCommandBuffer>, id<MTLTexture>);
typedef struct {
    uint64_t ordinal;
    uint64_t timestampNs;
    uint64_t epoch;
} FGMetalSourceTime;

/// Drop-in live-runtime candidate backed by MIT FidelityFX Optical Flow v5,
/// GPU Scene Change Detection, clean-room separable HUD stability, MetalFX
/// frame interpolation, and Auto-VRR display pacing.
@interface FfxMetalFXLiveProvider : NSObject

+ (BOOL)supportsDevice:(id<MTLDevice>)device;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height
                                  error:(NSError * _Nullable * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (nullable id<MTLTexture>)interpolatePreviousColor:(id<MTLTexture>)previousColor
                                       currentColor:(id<MTLTexture>)currentColor
                                          deltaTime:(float)deltaTime
                                              error:(NSError * _Nullable * _Nullable)error;

// Use title presentation order, not drawable acquisition IDs. encodeOutput
// runs on the submitting thread before commit and must not reenter the stream.
- (nullable id<MTLTexture>)generateFrom:(id<MTLTexture>)previous
                                    to:(id<MTLTexture>)current
                             startTime:(FGMetalSourceTime)start
                               endTime:(FGMetalSourceTime)end
                          encodeOutput:(nullable FGMetalOutputPass)encodeOutput
                                 gpuNs:(nullable uint64_t *)gpuNs
                                 error:(NSError * _Nullable * _Nullable)error;
- (void)invalidateHistory;
- (BOOL)historyValid;

- (void)configureAutoVrrPacing:(BOOL)enabled;
- (void)paceBeforeNextDrawable:(CAMetalLayer *)layer;
- (void)paceSourceBeforeNextDrawable:(CAMetalLayer *)layer;
- (double)outputCap;
- (double)measuredOutputFps;

@end

NS_ASSUME_NONNULL_END
