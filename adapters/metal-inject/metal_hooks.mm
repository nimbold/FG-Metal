// SPDX-License-Identifier: Apache-2.0
// Universal Metal 3 + Metal 4 Objective-C interposer for FG-Metal.
//
// Loaded via `DYLD_INSERT_LIBRARIES=/path/to/libfgmetal_inject.dylib` on macOS
// (arm64 + x86_64 universal). Uses per-method `imp_implementationWithBlock`
// trampolines so subclass `[super ...]` calls never double-hook or recurse,
// weak references so layer destruction never dangles, and age-bounded maps so
// abandoned command buffers never leak.
#import "async_presenter.hpp"
#import "config.hpp"
#import "ipc_control.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <dispatch/dispatch.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <atomic>
#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <utility>

namespace framegen::inject {
namespace {

struct MethodKey {
    Class cls;
    SEL sel;
    bool operator==(const MethodKey& o) const noexcept {
        return cls == o.cls && sel == o.sel;
    }
};

struct MethodKeyHash {
    std::size_t operator()(const MethodKey& k) const noexcept {
        return std::hash<const void*>{}((__bridge const void*)k.cls) ^
               (std::hash<const void*>{}(k.sel) << 1);
    }
};

struct Metal3PresentState {
    __weak CAMetalLayer* layer{nil};
    __strong id<CAMetalDrawable> drawable{nil};
    PresentMode mode{PresentMode::immediate};
    double time_or_duration{0.0};
    bool intercepted{false};
    std::uint64_t created_seq{0};
};

struct WeakDrawableEntry {
    __weak id<CAMetalDrawable> drawable{nil};
    std::uint64_t created_seq{0};
};

struct HookState {
    std::mutex mutex;
    std::unordered_set<MethodKey, MethodKeyHash> hooked_methods;
    IMP layer_orig_next_drawable{nullptr};

    std::unordered_set<const void*> hooked_drawable_classes;
    std::unordered_set<const void*> hooked_device_classes;
    std::unordered_set<const void*> hooked_cb_classes;
    std::unordered_set<const void*> hooked_mtl4_queue_classes;

    std::unordered_map<const void*, Metal3PresentState> cb_presents;
    std::unordered_map<const void*, WeakDrawableEntry> cb_rendered_drawables;
    std::unordered_map<const void*, WeakDrawableEntry> tex_to_drawable;
    std::uint64_t tracking_seq{0};

    IpcControlServer ipc_server;
    std::atomic<bool> active{false};
    std::atomic<bool> hotkey_installed{false};

    void prune_stale_locked() {
        for (auto it = cb_presents.begin(); it != cb_presents.end();) {
            if (it->second.layer == nil || (tracking_seq > 128 && it->second.created_seq + 128 < tracking_seq)) {
                it = cb_presents.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = cb_rendered_drawables.begin(); it != cb_rendered_drawables.end();) {
            if (it->second.drawable == nil || (tracking_seq > 128 && it->second.created_seq + 128 < tracking_seq)) {
                it = cb_rendered_drawables.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = tex_to_drawable.begin(); it != tex_to_drawable.end();) {
            if (it->second.drawable == nil || (tracking_seq > 256 && it->second.created_seq + 256 < tracking_seq)) {
                it = tex_to_drawable.erase(it);
            } else {
                ++it;
            }
        }
    }
};

HookState& hooks() {
    static HookState state;
    return state;
}

Class find_defining_class(Class cls, SEL sel) {
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        unsigned int count = 0;
        Method* list = class_copyMethodList(c, &count);
        bool defines = false;
        if (list) {
            for (unsigned int i = 0; i < count; ++i) {
                if (method_getName(list[i]) == sel) {
                    defines = true;
                    break;
                }
            }
            free(list);
        }
        if (defines) return c;
    }
    return cls;
}

// Installs a block-backed IMP that captures the exact original IMP in its closure,
// completely preventing subclass `[super ...]` recursion loops.
template <typename MakeBlockFn>
IMP install_block_swizzle_locked(Class cls, SEL sel, MakeBlockFn&& make_block) {
    if (!cls || !sel) return nullptr;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return nullptr;
    Class target_cls = find_defining_class(cls, sel);
    auto& h = hooks();
    MethodKey key{target_cls, sel};
    if (!h.hooked_methods.insert(key).second) {
        return nullptr;
    }

    // Reserve a shared storage cell so the block can read `orig` safely even if
    // another thread invokes the method right as `method_setImplementation` swaps.
    auto orig_cell = std::make_shared<std::atomic<IMP>>(method_getImplementation(m));
    id block = make_block(orig_cell);
    IMP new_imp = imp_implementationWithBlock(block);
    IMP actual_orig = method_setImplementation(m, new_imp);
    orig_cell->store(actual_orig, std::memory_order_release);
    return actual_orig;
}

id<CAMetalDrawable> call_orig_next_drawable(CAMetalLayer* layer) {
    IMP orig = hooks().layer_orig_next_drawable;
    if (!orig) return nil;
    using Fn = id<CAMetalDrawable> (*)(id, SEL);
    return reinterpret_cast<Fn>(orig)(layer, @selector(nextDrawable));
}

// ---------------------------------------------------------------------------
// CAMetalDrawable hook installer
// ---------------------------------------------------------------------------

void hook_drawable_present_method_locked(Class dcls, SEL sel, PresentMode mode) {
    if (mode == PresentMode::immediate) {
        install_block_swizzle_locked(dcls, sel, [sel](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
            return ^void(id<CAMetalDrawable> self) {
                using Fn = void (*)(id, SEL);
                auto call_orig = [&]() {
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (orig) {
                        InternalHookGuard g;
                        reinterpret_cast<Fn>(orig)(self, sel);
                    }
                };
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                    call_orig();
                    return;
                }
                auto& rt = InjectRuntime::shared();
                CAMetalLayer* layer = nil;
                CapturedDrawableInfo info{};
                if (!rt.take_pending_drawable_capture(self, &layer, &info) || !layer || !info.valid) {
                    call_orig();
                    return;
                }
                const bool should_fg = info.is_metal4
                                           ? info.suppressed_signal_drawable
                                           : rt.should_intercept_present(layer, self);
                if (!should_fg) {
                    call_orig();
                    rt.commit_passthrough_frame(layer, self, info);
                    return;
                }
                rt.submit_and_present_async(
                    layer, self, info,
                    ^id<CAMetalDrawable>(CAMetalLayer* l) { return call_orig_next_drawable(l); },
                    PresentMode::immediate, 0.0);
            };
        });
    } else {
        install_block_swizzle_locked(dcls, sel, [sel, mode](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
            return ^void(id<CAMetalDrawable> self, CFTimeInterval val) {
                using Fn = void (*)(id, SEL, CFTimeInterval);
                auto call_orig = [&]() {
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (orig) {
                        InternalHookGuard g;
                        reinterpret_cast<Fn>(orig)(self, sel, val);
                    }
                };
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                    call_orig();
                    return;
                }
                auto& rt = InjectRuntime::shared();
                CAMetalLayer* layer = nil;
                CapturedDrawableInfo info{};
                if (!rt.take_pending_drawable_capture(self, &layer, &info) || !layer || !info.valid) {
                    call_orig();
                    return;
                }
                const bool should_fg = info.is_metal4
                                           ? info.suppressed_signal_drawable
                                           : rt.should_intercept_present(layer, self);
                if (!should_fg) {
                    call_orig();
                    rt.commit_passthrough_frame(layer, self, info);
                    return;
                }
                rt.submit_and_present_async(
                    layer, self, info,
                    ^id<CAMetalDrawable>(CAMetalLayer* l) { return call_orig_next_drawable(l); },
                    mode, val);
            };
        });
    }
}

// ---------------------------------------------------------------------------
// Metal 3 MTLCommandBuffer hook installer
// ---------------------------------------------------------------------------

void hook_cb_class_locked(Class cb_cls) {
    // 1. renderCommandEncoderWithDescriptor:
    install_block_swizzle_locked(cb_cls, @selector(renderCommandEncoderWithDescriptor:),
        [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
            return ^id<MTLRenderCommandEncoder>(id<MTLCommandBuffer> self, MTLRenderPassDescriptor* desc) {
                using Fn = id<MTLRenderCommandEncoder> (*)(id, SEL, MTLRenderPassDescriptor*);
                IMP orig = orig_cell->load(std::memory_order_acquire);
                id<MTLRenderCommandEncoder> enc = nil;
                if (orig) {
                    InternalHookGuard g;
                    enc = reinterpret_cast<Fn>(orig)(self, @selector(renderCommandEncoderWithDescriptor:), desc);
                }
                if (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire) && desc) {
                    id<MTLTexture> tex = desc.colorAttachments[0].texture;
                    if (tex) {
                        auto& h = hooks();
                        std::lock_guard<std::mutex> lock(h.mutex);
                        auto it = h.tex_to_drawable.find((__bridge const void*)tex);
                        if (it != h.tex_to_drawable.end()) {
                            id<CAMetalDrawable> d = it->second.drawable;
                            if (d) {
                                const std::uint64_t seq = ++h.tracking_seq;
                                if (h.cb_rendered_drawables.size() > 128) h.prune_stale_locked();
                                h.cb_rendered_drawables[(__bridge const void*)self] = WeakDrawableEntry{d, seq};
                            }
                        }
                    }
                }
                return enc;
            };
        });

    // 2. presentDrawable:
    auto record_cb_present = [](id<MTLCommandBuffer> self, id<MTLDrawable> drawable,
                                PresentMode mode, double val, bool& out_intercept) -> bool {
        out_intercept = false;
        if (!drawable || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return false;
        id<CAMetalDrawable> metal_drawable = static_cast<id<CAMetalDrawable>>(drawable);
        auto& rt = InjectRuntime::shared();
        CAMetalLayer* layer = rt.layer_for_drawable(metal_drawable);
        if (!layer && metal_drawable.texture) {
            layer = rt.layer_for_texture(metal_drawable.texture);
        }
        if (!layer) return false;
        out_intercept = rt.should_intercept_present(layer, metal_drawable);
        auto& h = hooks();
        std::lock_guard<std::mutex> lock(h.mutex);
        const std::uint64_t seq = ++h.tracking_seq;
        if (h.cb_presents.size() > 128) h.prune_stale_locked();
        h.cb_presents[(__bridge const void*)self] =
            Metal3PresentState{layer, metal_drawable, mode, val, out_intercept, seq};
        return true;
    };

    install_block_swizzle_locked(cb_cls, @selector(presentDrawable:),
        [record_cb_present](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
            return ^void(id<MTLCommandBuffer> self, id<MTLDrawable> drawable) {
                using Fn = void (*)(id, SEL, id<MTLDrawable>);
                auto call_orig = [&]() {
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (orig) {
                        InternalHookGuard g;
                        reinterpret_cast<Fn>(orig)(self, @selector(presentDrawable:), drawable);
                    }
                };
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                    call_orig();
                    return;
                }
                bool intercept = false;
                record_cb_present(self, drawable, PresentMode::immediate, 0.0, intercept);
                if (!intercept) call_orig();
            };
        });

    for (const auto& entry : std::initializer_list<std::pair<SEL, PresentMode>>{
             {@selector(presentDrawable:atTime:), PresentMode::at_time},
             {@selector(presentDrawable:afterMinimumDuration:), PresentMode::after_minimum_duration}}) {
        const SEL sel = entry.first;
        const PresentMode mode = entry.second;
        install_block_swizzle_locked(cb_cls, sel,
            [record_cb_present, sel, mode](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
                return ^void(id<MTLCommandBuffer> self, id<MTLDrawable> drawable, CFTimeInterval val) {
                    using Fn = void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval);
                    auto call_orig = [&]() {
                        IMP orig = orig_cell->load(std::memory_order_acquire);
                        if (orig) {
                            InternalHookGuard g;
                            reinterpret_cast<Fn>(orig)(self, sel, drawable, val);
                        }
                    };
                    if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                        call_orig();
                        return;
                    }
                    bool intercept = false;
                    record_cb_present(self, drawable, mode, val, intercept);
                    if (!intercept) call_orig();
                };
            });
    }

    // 3. commit
    install_block_swizzle_locked(cb_cls, @selector(commit),
        [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
            return ^void(id<MTLCommandBuffer> self) {
                using Fn = void (*)(id, SEL);
                auto call_orig = [&]() {
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (orig) {
                        InternalHookGuard g;
                        reinterpret_cast<Fn>(orig)(self, @selector(commit));
                    }
                };
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                    call_orig();
                    return;
                }

                Metal3PresentState pstate{};
                CAMetalLayer* pstate_layer = nil;
                bool has_present = false;
                id<CAMetalDrawable> rendered_drawable = nil;

                {
                    auto& h = hooks();
                    std::lock_guard<std::mutex> lock(h.mutex);
                    const void* cb_key = (__bridge const void*)self;
                    auto pit = h.cb_presents.find(cb_key);
                    if (pit != h.cb_presents.end()) {
                        pstate = std::move(pit->second);
                        pstate_layer = pstate.layer;
                        h.cb_presents.erase(pit);
                        has_present = (pstate_layer != nil && pstate.drawable != nil);
                    }
                    auto rit = h.cb_rendered_drawables.find(cb_key);
                    if (rit != h.cb_rendered_drawables.end()) {
                        rendered_drawable = rit->second.drawable;
                        h.cb_rendered_drawables.erase(rit);
                    }
                }

                auto& rt = InjectRuntime::shared();
                if (has_present) {
                    CapturedDrawableInfo info = rt.capture_on_metal3_commit(pstate_layer, self, pstate.drawable);
                    call_orig();
                    if (pstate.intercepted) {
                        rt.submit_and_present_async(
                            pstate_layer, pstate.drawable, info,
                            ^id<CAMetalDrawable>(CAMetalLayer* l) { return call_orig_next_drawable(l); },
                            pstate.mode, pstate.time_or_duration);
                    } else {
                        rt.commit_passthrough_frame(pstate_layer, pstate.drawable, info);
                    }
                    return;
                }

                if (rendered_drawable) {
                    CAMetalLayer* layer = rt.layer_for_drawable(rendered_drawable);
                    if (!layer && rendered_drawable.texture) {
                        layer = rt.layer_for_texture(rendered_drawable.texture);
                    }
                    if (layer) {
                        CapturedDrawableInfo info = rt.capture_on_metal3_commit(layer, self, rendered_drawable);
                        call_orig();
                        if (info.valid) {
                            rt.store_pending_drawable_capture(rendered_drawable, layer, info);
                        }
                        return;
                    }
                }

                call_orig();
            };
        });
}

// ---------------------------------------------------------------------------
// Metal 4 MTL4CommandQueue hook installer
// ---------------------------------------------------------------------------

void hook_mtl4_queue_class_locked(Class q4_cls) API_AVAILABLE(macos(26.0)) {
    install_block_swizzle_locked(q4_cls, @selector(signalDrawable:),
        [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
            return ^void(id<MTL4CommandQueue> self, id<MTLDrawable> drawable) {
                using Fn = void (*)(id, SEL, id<MTLDrawable>);
                auto call_orig = [&]() {
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (orig) {
                        InternalHookGuard g;
                        reinterpret_cast<Fn>(orig)(self, @selector(signalDrawable:), drawable);
                    }
                };
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire) ||
                    !drawable || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
                    call_orig();
                    return;
                }
                id<CAMetalDrawable> metal_drawable = static_cast<id<CAMetalDrawable>>(drawable);
                auto& rt = InjectRuntime::shared();
                CAMetalLayer* layer = rt.layer_for_drawable(metal_drawable);
                if (!layer && metal_drawable.texture) {
                    layer = rt.layer_for_texture(metal_drawable.texture);
                }
                if (!layer) {
                    call_orig();
                    return;
                }
                CapturedDrawableInfo info = rt.capture_on_metal4_signal_drawable(layer, self, metal_drawable);
                if (info.valid) {
                    rt.store_pending_drawable_capture(metal_drawable, layer, info);
                }
                if (!info.suppressed_signal_drawable) {
                    call_orig();
                }
            };
        });
}

void ensure_runtime_classes_hooked(id<MTLDevice> dev, id<CAMetalDrawable> drawable) {
    auto& h = hooks();
    std::lock_guard<std::mutex> lock(h.mutex);

    if (drawable) {
        Class dcls = object_getClass(drawable);
        if (h.hooked_drawable_classes.insert((__bridge const void*)dcls).second) {
            hook_drawable_present_method_locked(dcls, @selector(present), PresentMode::immediate);
            hook_drawable_present_method_locked(dcls, @selector(presentAtTime:), PresentMode::at_time);
            hook_drawable_present_method_locked(dcls, @selector(presentAfterMinimumDuration:),
                                                PresentMode::after_minimum_duration);
        }
    }

    if (dev) {
        Class dev_cls = object_getClass(dev);
        if (h.hooked_device_classes.insert((__bridge const void*)dev_cls).second) {
            InternalHookGuard guard;
            @autoreleasepool {
                id<MTLCommandQueue> q3 = [dev newCommandQueue];
                if (q3) {
                    id<MTLCommandBuffer> cb1 = [q3 commandBuffer];
                    id<MTLCommandBuffer> cb2 = [q3 commandBufferWithUnretainedReferences];
                    for (id<MTLCommandBuffer> cb : {cb1, cb2}) {
                        if (!cb) continue;
                        Class cb_cls = object_getClass(cb);
                        if (h.hooked_cb_classes.insert((__bridge const void*)cb_cls).second) {
                            hook_cb_class_locked(cb_cls);
                        }
                    }
                }
                if (@available(macOS 26.0, *)) {
                    if ([dev respondsToSelector:@selector(newMTL4CommandQueue)]) {
                        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue];
                        if (q4) {
                            Class q4_cls = object_getClass(q4);
                            if (h.hooked_mtl4_queue_classes.insert((__bridge const void*)q4_cls).second) {
                                hook_mtl4_queue_class_locked(q4_cls);
                            }
                        }
                    }
                }
            }
        }
    }
}

void maybe_install_appkit_hotkeys() {
    auto& h = hooks();
    if (h.hotkey_installed.exchange(true, std::memory_order_acq_rel)) return;

    Class nsEventCls = objc_getClass("NSEvent");
    Class nsAppCls = objc_getClass("NSApplication");
    if (!nsEventCls || !nsAppCls) return;

    SEL addMonitorSel = sel_registerName("addLocalMonitorForEventsMatchingMask:handler:");
    if (![nsEventCls respondsToSelector:addMonitorSel]) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        id (^handler)(id) = ^id(id event) {
            if (!event) return event;
            unsigned long long flags = ((unsigned long long (*)(id, SEL))objc_msgSend)(
                event, sel_registerName("modifierFlags"));
            unsigned short keyCode = ((unsigned short (*)(id, SEL))objc_msgSend)(
                event, sel_registerName("keyCode"));
            const bool shift_held = (flags & (1ULL << 17)) != 0;
            if (shift_held && keyCode == 109) {
                auto& rt = InjectRuntime::shared();
                const bool next = !rt.config().enabled;
                rt.set_enabled(next);
                log_message("Hotkey Shift+F10 -> FG %s", next ? "ON" : "OFF");
            } else if (shift_held && keyCode == 103) {
                auto& rt = InjectRuntime::shared();
                const bool next = !rt.config().hud_overlay;
                rt.set_hud_overlay(next);
                log_message("Hotkey Shift+F11 -> HUD Overlay %s", next ? "ON" : "OFF");
            }
            return event;
        };
        ((id(*)(id, SEL, unsigned long long, id (^)(id)))objc_msgSend)(
            nsEventCls, addMonitorSel, (1ULL << 10), handler);
    });
}

__attribute__((constructor))
void fgmetal_inject_init() {
    RuntimeConfig cfg = load_runtime_config();
    if (!should_attach_current_process(cfg)) {
        return;
    }

    auto& rt = InjectRuntime::shared();
    rt.initialize(cfg);

    auto& h = hooks();
    {
        std::lock_guard<std::mutex> lock(h.mutex);
        Class layer_cls = [CAMetalLayer class];

        h.layer_orig_next_drawable = install_block_swizzle_locked(
            layer_cls, @selector(nextDrawable),
            [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
                return ^id<CAMetalDrawable>(CAMetalLayer* self) {
                    using Fn = id<CAMetalDrawable> (*)(id, SEL);
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (!orig) return nil;
                    if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                        InternalHookGuard g;
                        return reinterpret_cast<Fn>(orig)(self, @selector(nextDrawable));
                    }
                    auto& runtime = InjectRuntime::shared();
                    runtime.on_next_drawable_enter(self);
                    id<CAMetalDrawable> drawable = nil;
                    {
                        InternalHookGuard g;
                        drawable = reinterpret_cast<Fn>(orig)(self, @selector(nextDrawable));
                    }
                    if (drawable) {
                        id<MTLDevice> dev = self.device ? self.device : drawable.texture.device;
                        ensure_runtime_classes_hooked(dev, drawable);
                        maybe_install_appkit_hotkeys();
                        runtime.on_next_drawable_exit(self, drawable);
                        if (drawable.texture) {
                            auto& hs = hooks();
                            std::lock_guard<std::mutex> l(hs.mutex);
                            const std::uint64_t seq = ++hs.tracking_seq;
                            if (hs.tex_to_drawable.size() > 256) hs.prune_stale_locked();
                            hs.tex_to_drawable[(__bridge const void*)drawable.texture] =
                                WeakDrawableEntry{drawable, seq};
                        }
                    }
                    return drawable;
                };
            });

        install_block_swizzle_locked(
            layer_cls, @selector(setFramebufferOnly:),
            [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
                return ^void(CAMetalLayer* self, BOOL flag) {
                    using Fn = void (*)(id, SEL, BOOL);
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (!orig) return;
                    BOOL effective = (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire))
                                         ? NO
                                         : flag;
                    InternalHookGuard g;
                    reinterpret_cast<Fn>(orig)(self, @selector(setFramebufferOnly:), effective);
                };
            });

        install_block_swizzle_locked(
            layer_cls, @selector(setMaximumDrawableCount:),
            [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
                return ^void(CAMetalLayer* self, NSUInteger count) {
                    using Fn = void (*)(id, SEL, NSUInteger);
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (!orig) return;
                    NSUInteger effective = (!InternalHookGuard::active() &&
                                            hooks().active.load(std::memory_order_acquire) && count < 3)
                                               ? 3
                                               : count;
                    InternalHookGuard g;
                    reinterpret_cast<Fn>(orig)(self, @selector(setMaximumDrawableCount:), effective);
                };
            });

        install_block_swizzle_locked(
            layer_cls, @selector(setDrawableSize:),
            [](std::shared_ptr<std::atomic<IMP>> orig_cell) -> id {
                return ^void(CAMetalLayer* self, CGSize size) {
                    using Fn = void (*)(id, SEL, CGSize);
                    IMP orig = orig_cell->load(std::memory_order_acquire);
                    if (orig) {
                        InternalHookGuard g;
                        reinterpret_cast<Fn>(orig)(self, @selector(setDrawableSize:), size);
                    }
                    if (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire)) {
                        InjectRuntime::shared().on_drawable_size_changed(self, size);
                    }
                };
            });
    }

    h.ipc_server.start([](const std::string& cmd) {
        return InjectRuntime::shared().handle_ipc_command(cmd);
    });
    h.active.store(true, std::memory_order_release);

    log_message("Initialized in '%s' (pid=%d, enabled=%d, metal4=%d, low_latency=%u, ipc=%s)",
                current_process_name().c_str(),
                static_cast<int>(getpid()),
                cfg.enabled ? 1 : 0,
                cfg.use_metal4 ? 1 : 0,
                static_cast<unsigned>(cfg.low_latency),
                h.ipc_server.socket_path().c_str());
}

__attribute__((destructor))
void fgmetal_inject_fini() {
    auto& h = hooks();
    if (!h.active.exchange(false, std::memory_order_acq_rel)) {
        return;
    }
    h.ipc_server.stop();
    InjectRuntime::shared().shutdown();
}

} // namespace
} // namespace framegen::inject
