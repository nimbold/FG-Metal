// Exercise the production postprocess kernel with a deliberately held
// endpoint. Control the flow independently from MetalFX to test the guards.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"motion test failed at %d: %s\n",__LINE__,#x); return 1; } } while (0)

static int sample(id<MTLComputePipelineState> pipeline, id<MTLCommandQueue> queue,
                  int shift, BOOL enabled, BOOL cut, BOOL mismatch, BOOL reset) {
    enum { W = 64, H = 16 };
    float pixels[H][W][4] = {0};
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pipeline];
    id<MTLTexture> textures[8];
    for (int i = 0; i < 8; ++i) {
        textures[i] = [queue.device newTextureWithDescriptor:desc];
        CHECK(textures[i]);
        for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
            int sx = i == 1 ? x - shift : x;
            float color = 0.5f + (sx - W / 2) * 0.025f;
            if (i == 1 && mismatch) color += 0.25f;
            for (int c = 0; c < 3; ++c) pixels[y][x][c] = i == 7 ? (c ? 0 : -shift) : color;
            pixels[y][x][3] = 1;
        }
        [textures[i] replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0
                         withBytes:pixels bytesPerRow:sizeof(pixels[0])];
        [enc setTexture:textures[i] atIndex:i];
    }
    uint32_t summary[] = {0,0,0,0,cut}, history = 1;
    struct { float interpolation, scale; uint32_t flags[10]; } params =
        {0.5f, 1, {2,0,reset,reset,1,0,0,0,0,enabled}};
    [enc setBytes:summary length:sizeof(summary) atIndex:0];
    [enc setBytes:&history length:sizeof(history) atIndex:1];
    [enc setBytes:&params length:sizeof(params) atIndex:2];
    [enc dispatchThreads:MTLSizeMake(W,H,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    CHECK(cb.status == MTLCommandBufferStatusCompleted);
    [textures[4] getBytes:pixels bytesPerRow:sizeof(pixels[0]) fromRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0];
    float expected = 0.5f;
    if (enabled && !cut && !mismatch && !reset) expected -= (shift - shift/2) * 0.025f;
    CHECK(fabsf(pixels[H/2][W/2][0] - expected) < 0.001f);
    CHECK(fabsf(pixels[H/2][0][0] + 0.3f) < 0.001f);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        CHECK(argc == 2);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSString *src = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:NULL];
        CHECK(device && src);
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&error];
        if (!lib) NSLog(@"%@", error);
        CHECK(lib);
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:
            [lib newFunctionWithName:@"framegen_temporal_quality"] error:&error];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        CHECK(pipeline && queue);
        CHECK(!sample(pipeline, queue, 8, YES, NO, NO, NO));
        CHECK(!sample(pipeline, queue, -9, YES, NO, NO, NO));
        CHECK(!sample(pipeline, queue, 8, NO, NO, NO, NO));
        CHECK(!sample(pipeline, queue, 8, YES, YES, NO, NO));
        CHECK(!sample(pipeline, queue, 8, YES, NO, YES, NO));
        CHECK(!sample(pipeline, queue, 8, YES, NO, NO, YES));
        puts("PASS motion recovery, bounds, disabled, cut, mismatched flow and reset");
    }
}
