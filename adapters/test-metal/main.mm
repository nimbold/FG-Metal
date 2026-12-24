#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>

#include "framegen/frame_generator.hpp"
#include "framegen/metal.hpp"

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <string>

namespace {

constexpr std::uint32_t kImageWidth = 320, kImageHeight = 180;

constexpr const char* kShaders = R"metal(
#include <metal_stdlib>
using namespace metal;
kernel void make_test_pattern(texture2d<float, access::write> output [[texture(0)]],
                              constant uint& frame_index [[buffer(0)]],
                              uint2 pos [[thread_position_in_grid]]) {
    if (pos.x >= output.get_width() || pos.y >= output.get_height()) return;
    const float2 uv = (float2(pos) + 0.5) / float2(output.get_width(), output.get_height());
    const float bar = 1.0 - smoothstep(0.035, 0.055, abs(uv.x - (frame_index == 0 ? 0.31 : 0.69)));
    const float3 bg = float3(0.025 + uv.y * 0.08, 0.045 + uv.x * 0.11, 0.12 + uv.y * 0.13);
    const float3 acc = frame_index == 0 ? float3(0.12, 0.78, 0.96) : float3(1.0, 0.34, 0.12);
    output.write(float4(mix(bg, acc, bar), 1.0), pos);
}
struct VOut { float4 position [[position]]; float2 uv; };
vertex VOut display_vertex(uint vid [[vertex_id]]) {
    const float2 p[4] = {{-1, 1}, {1, 1}, {-1, -1}, {1, -1}};
    const float2 u[4] = {{0, 0}, {1, 0}, {0, 1}, {1, 1}};
    return {float4(p[vid], 0, 1), u[vid]};
}
fragment float4 display_fragment(VOut in [[stage_in]], texture2d<float> img [[texture(0)]],
                                 sampler s [[sampler(0)]]) { return img.sample(s, in.uv); }
)metal";

std::string err_text(NSError* e, const char* fb) {
    return (e && e.localizedDescription && e.localizedDescription.UTF8String)
        ? std::string(e.localizedDescription.UTF8String) : std::string(fb);
}

bool encode_test_patterns(id<MTLDevice> dev, id<MTLLibrary> lib, id<MTLCommandQueue> q,
                          id<MTLSharedEvent> ev, id<MTLTexture> prev, id<MTLTexture> curr, std::string& err_out) {
    NSError* err = nil;
    id<MTLFunction> fn = [lib newFunctionWithName:@"make_test_pattern"];
    id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
    id<MTLCommandBuffer> cb = pso ? [q commandBuffer] : nil;
    id<MTLComputeCommandEncoder> enc = cb ? [cb computeCommandEncoder] : nil;
    if (!enc) { err_out = err_text(err, "test pattern dispatch failed"); return false; }
    [enc setComputePipelineState:pso];
    const NSUInteger tx = pso.threadExecutionWidth;
    const MTLSize tpg = MTLSizeMake(tx, std::clamp<NSUInteger>(pso.maxTotalThreadsPerThreadgroup / tx, 1, 8), 1);
    const MTLSize grid = MTLSizeMake(prev.width, prev.height, 1);
    for (std::uint32_t idx = 0; idx < 2; ++idx) {
        [enc setTexture:(idx == 0 ? prev : curr) atIndex:0];
        [enc setBytes:&idx length:sizeof(idx) atIndex:0];
        [enc dispatchThreads:grid threadsPerThreadgroup:tpg];
    }
    [enc endEncoding];
    [cb encodeSignalEvent:ev value:1];
    [cb commit];
    return true;
}

} // namespace

@interface OutputViewDelegate : NSObject <CAMetalDisplayLinkDelegate> {
@private
    framegen::metal::Device _adapter;
    framegen::Texture _output;
    std::shared_ptr<framegen::GpuCompletion> _completion;
    framegen::metal::EventPoint _ready;
    __strong id<MTLCommandQueue> _queue;
    __strong id<MTLRenderPipelineState> _pso;
    __strong id<MTLSamplerState> _sampler;
    __strong CAMetalDisplayLink* _link;
    std::atomic_uint64_t _presented;
    std::atomic_uint64_t _dropped;
    std::atomic_uint64_t _late;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device library:(id<MTLLibrary>)lib
                       adapter:(const framegen::metal::Device*)adapter frame:(const framegen::Texture*)frame
                    completion:(const std::shared_ptr<framegen::GpuCompletion>*)completion
                         event:(const framegen::metal::EventPoint*)event view:(MTKView*)view error:(std::string&)errOut;
@end

@implementation OutputViewDelegate
- (instancetype)initWithDevice:(id<MTLDevice>)device library:(id<MTLLibrary>)lib
                       adapter:(const framegen::metal::Device*)adapter frame:(const framegen::Texture*)frame
                    completion:(const std::shared_ptr<framegen::GpuCompletion>*)completion
                         event:(const framegen::metal::EventPoint*)event view:(MTKView*)view error:(std::string&)errOut {
    if (!(self = [super init])) return nil;
    _presented.store(0, std::memory_order_relaxed);
    _dropped.store(0, std::memory_order_relaxed);
    _late.store(0, std::memory_order_relaxed);
    NSError* err = nil;
    _queue = [device newCommandQueue];
    MTLRenderPipelineDescriptor* rpd = [[MTLRenderPipelineDescriptor alloc] init];
    rpd.vertexFunction = [lib newFunctionWithName:@"display_vertex"];
    rpd.fragmentFunction = [lib newFunctionWithName:@"display_fragment"];
    rpd.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    _pso = (_queue && rpd.vertexFunction && rpd.fragmentFunction)
        ? [device newRenderPipelineStateWithDescriptor:rpd error:&err] : nil;
    MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    _sampler = [device newSamplerStateWithDescriptor:sd];
    if (!_pso || !_sampler || !adapter || !frame || !completion || !event || !*frame || !*completion || !event->event || event->value == 0) {
        errOut = err_text(err, "display pipeline initialization failed");
        return nil;
    }
    _adapter = *adapter; _output = *frame; _completion = *completion; _ready = *event;
    view.paused = YES; view.enableSetNeedsDisplay = NO; view.framebufferOnly = YES;
    CAMetalLayer* layer = (CAMetalLayer*)view.layer;
    layer.device = device; layer.pixelFormat = view.colorPixelFormat;
    layer.framebufferOnly = YES; layer.displaySyncEnabled = YES;
    if (@available(macOS 14.0, *)) {
        _link = [[CAMetalDisplayLink alloc] initWithMetalLayer:layer];
        if (!_link) { errOut = "CAMetalDisplayLink initialization failed"; return nil; }
        _link.delegate = self; _link.preferredFrameLatency = 1.0F;
        [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        return self;
    }
    errOut = "CAMetalDisplayLink requires macOS 14 or later";
    return nil;
}
- (void)dealloc { [_link invalidate]; }

- (void)metalDisplayLink:(CAMetalDisplayLink*)link needsUpdate:(CAMetalDisplayLinkUpdate*)update {
    (void)link; (void)_completion;
    id<CAMetalDrawable> drawable = update.drawable;
    id<MTLTexture> image = _adapter.native_texture(_output);
    id<MTLCommandBuffer> cb = (drawable && image && _ready.event) ? [_queue commandBuffer] : nil;
    if (!cb) { _dropped.fetch_add(1, std::memory_order_relaxed); return; }
    if (CACurrentMediaTime() > update.targetTimestamp) _late.fetch_add(1, std::memory_order_relaxed);

    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    [cb encodeWaitForEvent:_ready.event value:_ready.value];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
    if (!enc) { _dropped.fetch_add(1, std::memory_order_relaxed); return; }
    [enc setRenderPipelineState:_pso];
    [enc setFragmentTexture:image atIndex:0];
    [enc setFragmentSamplerState:_sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    const NSTimeInterval target = update.targetPresentationTimestamp;
    __weak OutputViewDelegate* weak_self = self;
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
        OutputViewDelegate* s = weak_self;
        if (!s) return;
        if (d.presentedTime <= 0.0) { s->_dropped.fetch_add(1, std::memory_order_relaxed); return; }
        if ((s->_presented.fetch_add(1, std::memory_order_relaxed) + 1) % 120 == 0) {
            NSLog(@"FrameGen presentation timing: target %.6f s, actual %.6f s, late %llu, dropped %llu",
                  target, d.presentedTime,
                  static_cast<unsigned long long>(s->_late.load(std::memory_order_relaxed)),
                  static_cast<unsigned long long>(s->_dropped.load(std::memory_order_relaxed)));
        }
    }];
    [cb presentDrawable:drawable];
    [cb commit];
}
@end

@interface FrameGenAppDelegate : NSObject <NSApplicationDelegate>
@end
@implementation FrameGenAppDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender { (void)sender; return YES; }
@end

int main() {
    @autoreleasepool {
        auto fail_msg = [](const std::string& m) { std::fprintf(stderr, "FrameGen Metal test: %s\n", m.c_str()); return 1; };
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return fail_msg("no Metal device is available.");

        NSError* lib_err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:kShaders] options:nil error:&lib_err];
        if (!lib) return fail_msg(err_text(lib_err, "shader compilation failed"));

        auto adapter_res = framegen::metal::Device::create(dev);
        if (!adapter_res) return fail_msg(adapter_res.error().message);
        framegen::metal::Device adapter = std::move(*adapter_res);

        const framegen::TextureDescriptor desc{kImageWidth, kImageHeight, framegen::PixelFormat::rgba8_unorm,
                                               framegen::ColorSpace::linear_srgb, framegen::AlphaMode::opaque};
        auto prev_res = adapter.create_texture(desc), curr_res = adapter.create_texture(desc);
        if (!prev_res || !curr_res) return fail_msg((!prev_res ? prev_res.error() : curr_res.error()).message);

        id<MTLCommandQueue> prod_q = [dev newCommandQueue];
        id<MTLSharedEvent> ready_ev = [dev newSharedEvent];
        std::string err;
        if (!prod_q || !ready_ev ||
            !encode_test_patterns(dev, lib, prod_q, ready_ev, adapter.native_texture(*prev_res),
                                  adapter.native_texture(*curr_res), err)) {
            return fail_msg(err.empty() ? "could not create GPU input resources." : err);
        }

        auto dep_res = adapter.make_event_dependency({ready_ev, 1});
        auto gen_res = framegen::FrameGenerator::create(adapter.backend());
        if (!dep_res || !gen_res) return fail_msg((!dep_res ? dep_res.error() : gen_res.error()).message);

        framegen::FrameSubmission sub{};
        sub.previous = {*prev_res, {1, 0, 1}, {}, {}};
        sub.current = {*curr_res, {2, 16'666'667, 1}, {}, {}};
        sub.interpolation = 0.5F; sub.reset_history = true;
        sub.gpu_dependencies = {*dep_res};
        auto frame_res = gen_res->submit(sub);
        if (!frame_res) return fail_msg(frame_res.error().message);
        auto out_ev = adapter.event_point(*frame_res->completion);
        if (!out_ev) return fail_msg(out_ev.error().message);

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) FrameGenAppDelegate* app_del = [[FrameGenAppDelegate alloc] init];
        NSApp.delegate = app_del;

        NSRect rect = NSMakeRect(0, 0, 960, 540);
        NSWindow* win = [[NSWindow alloc] initWithContentRect:rect
            styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
            backing:NSBackingStoreBuffered defer:NO];
        win.title = @"FG-Metal preview"; [win center];

        MTKView* view = [[MTKView alloc] initWithFrame:rect device:dev];
        view.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        __attribute__((objc_precise_lifetime)) OutputViewDelegate* view_del = [[OutputViewDelegate alloc]
            initWithDevice:dev library:lib adapter:&adapter frame:&frame_res->texture
            completion:&frame_res->completion event:&*out_ev view:view error:err];
        if (!view_del) return fail_msg(err);
        win.contentView = view;
        [win makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp run];
    }
    return 0;
}
