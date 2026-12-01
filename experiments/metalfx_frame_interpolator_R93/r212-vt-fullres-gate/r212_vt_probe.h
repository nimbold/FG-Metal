// r212_vt_probe.h
// Clean-room arm64 probe definitions for FG-Metal R212 VT Full-Res Gate.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t srcW;
    uint32_t srcH;
    uint32_t padW;
    uint32_t padH;
} R212ConvParams;

typedef struct {
    double psnrRgbDb;
    double psnrYDb;
    double maeRgb;       // 0..255 scale
    double maxAbsRgb;    // 0..255 scale
    double letterboxMae; // 0..255 scale (top/bottom 60px pure-black rows)
    double hudMae;       // 0..255 scale (high-contrast HUD bar region)
    double hudMaxAbs;    // 0..255 scale
    double elapsedMs;
} R212QualityMetrics;

#ifdef __cplusplus
}
#endif
