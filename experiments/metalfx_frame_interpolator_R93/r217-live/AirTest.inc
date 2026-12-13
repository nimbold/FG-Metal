// Paired measurements use the same private input, alternating order and
// excluding initialization, readback and the first eight warmup passes.
static int airTest(id<MTLDevice> device) {
    id<MTLCommandQueue> queue = [device newCommandQueue];
    CHECK(queue);
    R164HudProtectContext *hud = [[R164HudProtectContext alloc] initWithEnabled:YES
        letterboxEnabled:YES soulsEnabled:YES logger:nil];
    CHECK([hud ensurePipelinesForDevice:device error:NULL]);
    id<MTLTexture> a = sourceImage(device, 0), b = sourceImage(device, 4);
    MTLTextureDescriptor *d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:a.width height:a.height mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> scratch = [device newTextureWithDescriptor:d];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> dst[2] = {[device newTextureWithDescriptor:d], [device newTextureWithDescriptor:d]};
    NSUInteger bytes = a.width * a.height * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:bytes];
    memset(pixels.mutableBytes, 0x99, bytes);
    id<MTLBuffer> seed = [device newBufferWithBytes:pixels.bytes length:bytes options:MTLResourceStorageModeShared];
    CHECK(a && b && seed && dst[0] && dst[1] && scratch);
    // A shared read-only source can never become a writable output, even
    // if an adapter passes it through as the generated texture.
    id<MTLCommandBuffer> fallback = [queue commandBuffer];
    id<MTLTexture> separate = [hud encodeOwnedOutputOnCommandBuffer:fallback
        sourceA:a sourceB:b internalM:a error:NULL];
    CHECK(separate && separate != a && separate != b);
    [fallback commit];
    [fallback waitUntilCompleted];
    CHECK(fallback.status == MTLCommandBufferStatusCompleted);
    [hud recordCompletedWithoutPumpOffer];
    enum { N = 64 };
    uint64_t gpu[2][N] = {0};
    for (int pair = -8; pair < N; ++pair) {
        for (int j = 0; j < 2; ++j) @autoreleasepool {
            int opt = (pair & 1) ^ j;
            id<MTLCommandBuffer> init = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [init blitCommandEncoder];
            [blit copyFromBuffer:seed sourceOffset:0 sourceBytesPerRow:a.width * 4
             sourceBytesPerImage:bytes sourceSize:MTLSizeMake(a.width,a.height,1)
                     toTexture:scratch destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
            [init commit];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLTexture> out = opt ?
                [hud encodeOwnedOutputOnCommandBuffer:cb sourceA:a sourceB:b internalM:scratch error:NULL] :
                [hud encodeProtectOnCommandBuffer:cb sourceA:a sourceB:b internalM:scratch error:NULL];
            CHECK(out && (opt ? (out == scratch || device.readWriteTextureSupport < MTLReadWriteTextureTier2) : out != scratch));
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(cb.status == MTLCommandBufferStatusCompleted && init.status == MTLCommandBufferStatusCompleted);
            [hud recordCompletedWithoutPumpOffer];
            if (pair >= 0) gpu[opt][pair] = fgmetalMediaToNs(cb.GPUEndTime - cb.GPUStartTime);
            if (pair == N - 1) {
                id<MTLCommandBuffer> readback = [queue commandBuffer];
                id<MTLBlitCommandEncoder> copy = [readback blitCommandEncoder];
                [copy copyFromTexture:out toTexture:dst[opt]];
                [copy endEncoding];
                [readback commit];
                [readback waitUntilCompleted];
                CHECK(readback.status == MTLCommandBufferStatusCompleted);
            }
        }
    }
    NSMutableData *reference = [NSMutableData dataWithLength:bytes];
    MTLRegion region = MTLRegionMake2D(0,0,a.width,a.height);
    [dst[0] getBytes:reference.mutableBytes bytesPerRow:a.width * 4 fromRegion:region mipmapLevel:0];
    [dst[1] getBytes:pixels.mutableBytes bytesPerRow:a.width * 4 fromRegion:region mipmapLevel:0];
    CHECK([pixels isEqualToData:reference]);
    const uint32_t *data = pixels.bytes;
    CHECK(data[0] == 0xff000000 && data[500 * a.width + 500] == 0x99999999);
    CHECK(data[90 * a.width + 110] != 0x99999999 && data[850 * a.width + 1300] != 0x99999999);
    for (int opt = 0; opt < 2; ++opt) {
        uint64_t *samples = gpu[opt];
        qsort(samples, N, sizeof(uint64_t), r127CompareLatencyNs);
        printf("hud optimized=%d gpuMedianNs=%llu gpuP95Ns=%llu samples=%d\n",
            opt, r127MedianNs(samples,N), r127NearestRankNs(samples,N,95), N);
    }
    puts("PASS HUD pixel parity");
    return 0;
}
