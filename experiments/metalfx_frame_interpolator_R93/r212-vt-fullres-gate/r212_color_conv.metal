// r212_color_conv.metal
// Strictly verified BT.709 video-range BGRA8 <-> 420v conversion kernels.
// Chroma siting: centered (2x2 box average on encode; bilinear at (gid + 0.5) / (padW, padH) on decode).
#include <metal_stdlib>
using namespace metal;

struct R212ConvParams {
    uint srcW;
    uint srcH;
    uint padW;
    uint padH;
};

static inline float3 rgbToYCbCr709Video(float3 rgb) {
    float y_full  = 0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
    float cb_full = (rgb.b - y_full) / 1.8556f;
    float cr_full = (rgb.r - y_full) / 1.5748f;
    float y_vid   = (16.0f + 219.0f * y_full) / 255.0f;
    float cb_vid  = (128.0f + 224.0f * cb_full) / 255.0f;
    float cr_vid  = (128.0f + 224.0f * cr_full) / 255.0f;
    return float3(clamp(y_vid,  16.0f / 255.0f, 235.0f / 255.0f),
                  clamp(cb_vid, 16.0f / 255.0f, 240.0f / 255.0f),
                  clamp(cr_vid, 16.0f / 255.0f, 240.0f / 255.0f));
}

static inline float3 yCbCr709VideoToRgb(float3 ycc) {
    float y  = (ycc.x * 255.0f - 16.0f) / 219.0f;
    float cb = (ycc.y * 255.0f - 128.0f) / 224.0f;
    float cr = (ycc.z * 255.0f - 128.0f) / 224.0f;
    float r = y + 1.5748f * cr;
    float g = y - 0.18732427f * cb - 0.46812427f * cr;
    float b = y + 1.8556f * cb;
    return clamp(float3(r, g, b), 0.0f, 1.0f);
}

// 1 thread per 2x2 block in padded 420v target (padW x padH, must be even).
kernel void bgra8To420v(texture2d<float, access::read>  srcBGRA [[texture(0)]],
                        texture2d<float, access::write> dstY    [[texture(1)]],
                        texture2d<float, access::write> dstUV   [[texture(2)]],
                        constant R212ConvParams &p      [[buffer(0)]],
                        uint2 gid                       [[thread_position_in_grid]]) {
    uint x0 = gid.x * 2u;
    uint y0 = gid.y * 2u;
    if (x0 >= p.padW || y0 >= p.padH) return;

    float2 cbcrSum = float2(0.0f);
    for (uint dy = 0u; dy < 2u; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            uint px = x0 + dx;
            uint py = y0 + dy;
            uint sx = min(px, p.srcW - 1u);
            uint sy = min(py, p.srcH - 1u);
            float3 rgb = srcBGRA.read(uint2(sx, sy)).rgb;
            float3 ycc = rgbToYCbCr709Video(rgb);
            if (px < p.padW && py < p.padH) {
                dstY.write(float4(ycc.x, 0.0f, 0.0f, 1.0f), uint2(px, py));
            }
            cbcrSum += ycc.yz;
        }
    }
    dstUV.write(float4(cbcrSum * 0.25f, 0.0f, 1.0f), gid);
}

// 1 thread per pixel in cropped BGRA8 target (srcW x srcH).
kernel void ycbcr420vToBgra8(texture2d<float, access::read>   srcY    [[texture(0)]],
                             texture2d<float, access::sample> srcUV   [[texture(1)]],
                             texture2d<float, access::write>  dstBGRA [[texture(2)]],
                             constant R212ConvParams &p       [[buffer(0)]],
                             uint2 gid                        [[thread_position_in_grid]]) {
    if (gid.x >= p.srcW || gid.y >= p.srcH) return;
    constexpr sampler uvSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    float y = srcY.read(gid).r;
    float2 uvCoord = (float2(gid) + 0.5f) / float2((float)p.padW, (float)p.padH);
    float2 cbcr = srcUV.sample(uvSamp, uvCoord).rg;
    float3 rgb = yCbCr709VideoToRgb(float3(y, cbcr.x, cbcr.y));
    dstBGRA.write(float4(rgb, 1.0f), gid);
}
