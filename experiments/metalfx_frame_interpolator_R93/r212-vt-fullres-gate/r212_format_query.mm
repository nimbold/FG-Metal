// r212_format_query.mm
// Clean-room arm64 VideoToolbox VTLowLatencyFrameInterpolationConfiguration pixel format probe.
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdint.h>

static NSString* fourCCString(OSType fmt) {
    char s[5] = {
        (char)((fmt >> 24) & 0xFF),
        (char)((fmt >> 16) & 0xFF),
        (char)((fmt >> 8) & 0xFF),
        (char)(fmt & 0xFF),
        0
    };
    for (int i = 0; i < 4; ++i) {
        if ((unsigned char)s[i] < 0x20 || (unsigned char)s[i] > 0x7E) {
            return [NSString stringWithFormat:@"0x%08x", (unsigned int)fmt];
        }
    }
    return [NSString stringWithFormat:@"'%s' (0x%08x / %u)", s, (unsigned int)fmt, (unsigned int)fmt];
}

static CVPixelBufferRef makeTestPixelBuffer(OSType fmt, size_t w, size_t h, NSDictionary<NSString*, id>* reqAttrs, CVReturn* outRc) {
    NSDictionary* base = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (id)kCVPixelBufferWidthKey: @(w),
        (id)kCVPixelBufferHeightKey: @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CFDictionaryRef resolved = NULL;
    if (reqAttrs) {
        // Merge without letting reqAttrs override our probed pixel format if reqAttrs has a different format list
        NSMutableDictionary* merged = [reqAttrs mutableCopy];
        merged[(id)kCVPixelBufferPixelFormatTypeKey] = @(fmt);
        merged[(id)kCVPixelBufferWidthKey] = @(w);
        merged[(id)kCVPixelBufferHeightKey] = @(h);
        merged[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
        merged[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
        resolved = (__bridge_retained CFDictionaryRef)merged;
    }
    CVPixelBufferRef pb = NULL;
    CVReturn rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt,
                                      resolved ? resolved : (__bridge CFDictionaryRef)base, &pb);
    if (resolved) CFRelease(resolved);
    if (outRc) *outRc = rc;
    if (rc == kCVReturnSuccess && pb) {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }
    return pb;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        printf("DEVICE=%s\n", dev.name.UTF8String);
        printf("VT_LLFI_SUPPORTED=%d\n", [VTLowLatencyFrameInterpolationConfiguration isSupported] ? 1 : 0);
        printf("MAX_DIM_1X=%ld MAX_PIXELS_1X=%ld\n",
               (long)[VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1],
               (long)[VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1]);

        struct { int w; int h; const char* label; } dims[] = {
            {1472, 960, "1472x960"},
            {1470, 956, "1470x956"},
            {512,  512, "512x512"},
        };

        VTLowLatencyFrameInterpolationConfiguration* cfg1472 = nil;
        for (int i = 0; i < 3; ++i) {
            VTLowLatencyFrameInterpolationConfiguration* cfg =
                [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:dims[i].w
                                                                            frameHeight:dims[i].h
                                                             numberOfInterpolatedFrames:1];
            printf("\n=== CONFIG %s: %s ===\n", dims[i].label, cfg ? "OK" : "NULL");
            if (cfg) {
                if (i == 0) cfg1472 = cfg;
                NSArray<NSNumber*>* fmts = cfg.frameSupportedPixelFormats;
                printf("frameSupportedPixelFormats (count=%lu):\n", (unsigned long)fmts.count);
                for (NSNumber* n in fmts) {
                    printf("  - %s\n", fourCCString((OSType)n.unsignedIntValue).UTF8String);
                }
                printf("sourcePixelBufferAttributes:\n%s\n", cfg.sourcePixelBufferAttributes.description.UTF8String);
                printf("destinationPixelBufferAttributes:\n%s\n", cfg.destinationPixelBufferAttributes.description.UTF8String);
            }
        }

        if (!cfg1472) {
            printf("ERROR: cfg1472 is NULL\n");
            return 1;
        }

        struct Candidate {
            const char* name;
            OSType fmt;
        } candidates[] = {
            {"420v (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange},
            {"420f (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)",  kCVPixelFormatType_420YpCbCr8BiPlanarFullRange},
            {"BGRA (kCVPixelFormatType_32BGRA)",                       kCVPixelFormatType_32BGRA},
            {"ARGB (kCVPixelFormatType_32ARGB)",                       kCVPixelFormatType_32ARGB},
            {"v308 (kCVPixelFormatType_444YpCbCr8)",                   kCVPixelFormatType_444YpCbCr8},
            {"v408 (kCVPixelFormatType_4444YpCbCrA8)",                 kCVPixelFormatType_4444YpCbCrA8},
            {"r408 (kCVPixelFormatType_4444YpCbCrA8R)",                kCVPixelFormatType_4444YpCbCrA8R},
            {"444v (kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)", kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange},
            {"444f (kCVPixelFormatType_444YpCbCr8BiPlanarFullRange)",  kCVPixelFormatType_444YpCbCr8BiPlanarFullRange},
            {"x420 (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)",kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange},
            {"xf20 (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)", kCVPixelFormatType_420YpCbCr10BiPlanarFullRange},
            {"x422 (kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)",kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange},
            {"x444 (kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)",kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange},
            {"RGhA (kCVPixelFormatType_64RGBAHalf)",                   kCVPixelFormatType_64RGBAHalf},
        };

        NSArray<NSNumber*>* supported = cfg1472.frameSupportedPixelFormats;
        id srcFmtObj = cfg1472.sourcePixelBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey];
        id dstFmtObj = cfg1472.destinationPixelBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey];

        VTFrameProcessor* proc = [VTFrameProcessor new];
        NSError* sessErr = nil;
        BOOL sessOK = [proc startSessionWithConfiguration:cfg1472 error:&sessErr];
        printf("\n=== SESSION_START_1472x960 ok=%d err=%s ===\n",
               sessOK ? 1 : 0, sessErr ? sessErr.localizedDescription.UTF8String : "none");

        printf("\n=== CANDIDATE FORMAT PROBE (1472x960) ===\n");
        int acceptedCount = 0;
        NSMutableArray<NSString*>* acceptedList = [NSMutableArray array];

        for (size_t i = 0; i < sizeof(candidates)/sizeof(candidates[0]); ++i) {
            OSType fmt = candidates[i].fmt;
            BOOL inSupported = [supported containsObject:@(fmt)];
            BOOL inSrcAttr = ([srcFmtObj isKindOfClass:[NSArray class]] && [(NSArray*)srcFmtObj containsObject:@(fmt)]) ||
                             ([srcFmtObj isKindOfClass:[NSNumber class]] && [(NSNumber*)srcFmtObj unsignedIntValue] == fmt);
            BOOL inDstAttr = ([dstFmtObj isKindOfClass:[NSArray class]] && [(NSArray*)dstFmtObj containsObject:@(fmt)]) ||
                             ([dstFmtObj isKindOfClass:[NSNumber class]] && [(NSNumber*)dstFmtObj unsignedIntValue] == fmt);

            CVReturn rcPrev = kCVReturnSuccess, rcCurr = kCVReturnSuccess, rcOut = kCVReturnSuccess;
            CVPixelBufferRef pbPrev = makeTestPixelBuffer(fmt, 1472, 960, cfg1472.sourcePixelBufferAttributes, &rcPrev);
            CVPixelBufferRef pbCurr = makeTestPixelBuffer(fmt, 1472, 960, cfg1472.sourcePixelBufferAttributes, &rcCurr);
            CVPixelBufferRef pbOut  = makeTestPixelBuffer(fmt, 1472, 960, cfg1472.destinationPixelBufferAttributes, &rcOut);

            BOOL procOK = NO;
            NSString* procErrStr = @"pb_create_failed";
            if (sessOK && pbPrev && pbCurr && pbOut) {
                VTFrameProcessorFrame* fPrev = [[VTFrameProcessorFrame alloc] initWithBuffer:pbPrev presentationTimeStamp:CMTimeMake(0, 60)];
                VTFrameProcessorFrame* fCurr = [[VTFrameProcessorFrame alloc] initWithBuffer:pbCurr presentationTimeStamp:CMTimeMake(1, 60)];
                VTFrameProcessorFrame* fOut  = [[VTFrameProcessorFrame alloc] initWithBuffer:pbOut  presentationTimeStamp:CMTimeMake(1, 120)];
                VTLowLatencyFrameInterpolationParameters* pr =
                    [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fCurr
                                                                            previousFrame:fPrev
                                                                       interpolationPhase:@[@0.5f]
                                                                        destinationFrames:@[fOut]];
                NSError* pErr = nil;
                procOK = [proc processWithParameters:pr error:&pErr];
                procErrStr = pErr ? [NSString stringWithFormat:@"domain=%@ code=%ld desc=%@", pErr.domain, (long)pErr.code, pErr.localizedDescription] : @"none";
            } else if (!pbPrev || !pbCurr || !pbOut) {
                procErrStr = [NSString stringWithFormat:@"CVPixelBufferCreate rc=(%d,%d,%d)", rcPrev, rcCurr, rcOut];
            }

            if (pbPrev) CFRelease(pbPrev);
            if (pbCurr) CFRelease(pbCurr);
            if (pbOut)  CFRelease(pbOut);

            if (procOK) {
                acceptedCount++;
                [acceptedList addObject:fourCCString(fmt)];
            }
            printf("%-58s | inSupported=%d inSrc=%d inDst=%d | processOK=%d | err=%s\n",
                   candidates[i].name, inSupported?1:0, inSrcAttr?1:0, inDstAttr?1:0, procOK?1:0, procErrStr.UTF8String);
        }

        if (sessOK) [proc endSession];

        printf("\nACCEPTED_COUNT=%d\n", acceptedCount);
        if (acceptedCount == 1 && [acceptedList[0] containsString:@"'420v'"]) {
            printf("VERDICT=ONLY_420V_SUPPORTED\n");
        } else {
            printf("VERDICT=MULTIPLE_OR_OTHER_SUPPORTED: %s\n", [acceptedList componentsJoinedByString:@", "].UTF8String);
        }
    }
    return 0;
}
