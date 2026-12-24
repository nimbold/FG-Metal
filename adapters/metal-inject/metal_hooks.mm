// SPDX-License-Identifier: Apache-2.0
// Universal Metal 3 + Metal 4 Objective-C interposer for FG-Metal.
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
    Class cls; SEL sel;
    bool operator==(const MethodKey& o) const noexcept { return cls == o.cls && sel == o.sel; }
};
struct MethodKeyHash {
    std::size_t operator()(const MethodKey& k) const noexcept {
        return std::hash<const void*>{}((__bridge const void*)k.cls) ^ (std::hash<const void*>{}(k.sel) << 1);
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
struct WeakDrawableEntry { __weak id<CAMetalDrawable> drawable{nil}; std::uint64_t created_seq{0}; };

struct HookState {
    std::mutex mutex;
    std::unordered_set<MethodKey, MethodKeyHash> hooked_methods;
    IMP layer_orig_next_drawable{nullptr};
    std::unordered_set<const void*> hooked_drawable_classes, hooked_device_classes, hooked_cb_classes, hooked_mtl4_queue_classes;
    std::unordered_map<const void*, Metal3PresentState> cb_presents;
    std::unordered_map<const void*, WeakDrawableEntry> cb_rendered_drawables, tex_to_drawable;
    std::uint64_t tracking_seq{0};
    IpcControlServer ipc_server;
    __strong id hotkey_monitor{nil};
    std::atomic<bool> active{false}, hotkey_installed{false}, has_tracked_textures{false};

    void prune_stale_locked() {
        std::erase_if(cb_presents, [&](const auto& kv) {
            return kv.second.layer == nil || (tracking_seq > 128 && kv.second.created_seq + 128 < tracking_seq);
        });
        std::erase_if(cb_rendered_drawables, [&](const auto& kv) {
            return kv.second.drawable == nil || (tracking_seq > 128 && kv.second.created_seq + 128 < tracking_seq);
        });
        std::erase_if(tex_to_drawable, [&](const auto& kv) {
            return kv.second.drawable == nil || (tracking_seq > 256 && kv.second.created_seq + 256 < tracking_seq);
        });
    }
};

// Immortal singleton prevents __cxa_atexit static-destruction UAF while swizzled ObjC IMPs remain live.
HookState& hooks() { static auto* state = new HookState(); return *state; }

Class find_defining_class(Class cls, SEL sel) {
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        unsigned int count = 0;
        Method* list = class_copyMethodList(c, &count);
        bool defines = false;
        if (list) {
            for (unsigned int i = 0; i < count; ++i) if (method_getName(list[i]) == sel) { defines = true; break; }
            free(list);
        }
        if (defines) return c;
    }
    return cls;
}

template <typename MakeBlockFn>
IMP install_block_swizzle_locked(Class cls, SEL sel, MakeBlockFn&& make_block) {
    if (!cls || !sel) return nullptr;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return nullptr;
    Class target_cls = find_defining_class(cls, sel);
    if (!hooks().hooked_methods.insert({target_cls, sel}).second) return nullptr;
    auto orig_cell = std::make_shared<std::atomic<IMP>>(method_getImplementation(m));
    IMP actual_orig = method_setImplementation(m, imp_implementationWithBlock(make_block(orig_cell)));
    orig_cell->store(actual_orig, std::memory_order_release);
    return actual_orig;
}

id<CAMetalDrawable> call_orig_next_drawable(CAMetalLayer* layer) {
    IMP orig = hooks().layer_orig_next_drawable;
    return orig ? reinterpret_cast<id<CAMetalDrawable>(*)(id, SEL)>(orig)(layer, @selector(nextDrawable)) : nil;
}

template <typename CallOrigFn>
void handle_drawable_present(id<CAMetalDrawable> self, PresentMode mode, double val, CallOrigFn&& call_orig) {
    if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) { call_orig(); return; }
    auto& rt = InjectRuntime::shared();
    CAMetalLayer* layer = nil;
    CapturedDrawableInfo info{};
    if (!rt.take_pending_drawable_capture(self, &layer, &info) || !layer || !info.valid) { call_orig(); return; }
    const bool should_fg = info.is_metal4 ? info.suppressed_signal_drawable : rt.should_intercept_present(layer, self);
    if (!should_fg) {
        rt.drain_pending_before_passthrough(layer);
        call_orig();
        rt.commit_passthrough_frame(layer, self, info);
        rt.on_frame_present_complete(layer, false);
        return;
    }
    const bool presented_fg = rt.submit_and_present_async(layer, self, info,
        ^id<CAMetalDrawable>(CAMetalLayer* l) { return call_orig_next_drawable(l); }, mode, val);
    rt.on_frame_present_complete(layer, presented_fg);
}

void hook_drawable_present_method_locked(Class dcls, SEL sel, PresentMode mode) {
    if (mode == PresentMode::immediate) {
        install_block_swizzle_locked(dcls, sel, [=](auto orig_cell) -> id {
            const SEL target_sel = sel;
            return ^void(id<CAMetalDrawable> self) {
                handle_drawable_present(self, PresentMode::immediate, 0.0, [&] {
                    if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                        InternalHookGuard g; reinterpret_cast<void(*)(id, SEL)>(orig)(self, target_sel);
                    }
                });
            };
        });
    } else {
        install_block_swizzle_locked(dcls, sel, [=](auto orig_cell) -> id {
            const SEL target_sel = sel;
            const PresentMode target_mode = mode;
            return ^void(id<CAMetalDrawable> self, CFTimeInterval val) {
                handle_drawable_present(self, target_mode, val, [&] {
                    if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                        InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, CFTimeInterval)>(orig)(self, target_sel, val);
                    }
                });
            };
        });
    }
}

bool record_cb_present(id<MTLCommandBuffer> self, id<MTLDrawable> drawable, PresentMode mode, double val, bool& out_intercept) {
    out_intercept = false;
    if (!drawable || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return false;
    id<CAMetalDrawable> md = static_cast<id<CAMetalDrawable>>(drawable);
    auto& rt = InjectRuntime::shared();
    CAMetalLayer* layer = rt.layer_for_drawable(md);
    if (!layer && md.texture) layer = rt.layer_for_texture(md.texture);
    if (!layer) return false;
    out_intercept = rt.should_intercept_present(layer, md);
    auto& h = hooks();
    std::lock_guard<std::mutex> lock(h.mutex);
    // Do not clobber an earlier pending present on the same command buffer (multi-drawable CB).
    if (h.cb_presents.find((__bridge const void*)self) != h.cb_presents.end()) {
        out_intercept = false;
        return false;
    }
    const std::uint64_t seq = ++h.tracking_seq;
    if (h.cb_presents.size() > 128) h.prune_stale_locked();
    h.cb_presents[(__bridge const void*)self] = {layer, md, mode, val, out_intercept, seq};
    return true;
}

void hook_cb_class_locked(Class cb_cls) {
    install_block_swizzle_locked(cb_cls, @selector(renderCommandEncoderWithDescriptor:), [](auto orig_cell) -> id {
        return ^id<MTLRenderCommandEncoder>(id<MTLCommandBuffer> self, MTLRenderPassDescriptor* desc) {
            id<MTLRenderCommandEncoder> enc = nil;
            if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                InternalHookGuard g;
                enc = reinterpret_cast<id<MTLRenderCommandEncoder>(*)(id, SEL, MTLRenderPassDescriptor*)>(orig)(
                    self, @selector(renderCommandEncoderWithDescriptor:), desc);
            }
            if (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire) &&
                hooks().has_tracked_textures.load(std::memory_order_acquire) && desc) {
                id<MTLTexture> ctex[8]{nil, nil, nil, nil, nil, nil, nil, nil};
                std::size_t ccount = 0;
                MTLRenderPassColorAttachmentDescriptorArray* colors = desc.colorAttachments;
                for (NSUInteger idx = 0; idx < 8; ++idx) {
                    if (id<MTLTexture> tex = colors[idx].texture) ctex[ccount++] = tex;
                }
                if (ccount > 0) {
                    auto& h = hooks();
                    std::lock_guard<std::mutex> lock(h.mutex);
                    for (std::size_t i = 0; i < ccount; ++i) {
                        id<MTLTexture> tex = ctex[i];
                        auto it = h.tex_to_drawable.find((__bridge const void*)tex);
                        if (it == h.tex_to_drawable.end() && tex.parentTexture) {
                            it = h.tex_to_drawable.find((__bridge const void*)tex.parentTexture);
                        }
                        if (it != h.tex_to_drawable.end()) {
                            if (id<CAMetalDrawable> d = it->second.drawable) {
                                const std::uint64_t seq = ++h.tracking_seq;
                                if (h.cb_rendered_drawables.size() > 128) h.prune_stale_locked();
                                h.cb_rendered_drawables[(__bridge const void*)self] = {d, seq};
                                break;
                            }
                        }
                    }
                }
            }
            return enc;
        };
    });

    install_block_swizzle_locked(cb_cls, @selector(presentDrawable:), [](auto orig_cell) -> id {
        return ^void(id<MTLCommandBuffer> self, id<MTLDrawable> drawable) {
            auto call_orig = [&] {
                if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                    InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, id<MTLDrawable>)>(orig)(self, @selector(presentDrawable:), drawable);
                }
            };
            if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) { call_orig(); return; }
            bool intercept = false;
            record_cb_present(self, drawable, PresentMode::immediate, 0.0, intercept);
            if (!intercept) call_orig();
        };
    });

    for (const auto& entry : std::initializer_list<std::pair<SEL, PresentMode>>{
             {@selector(presentDrawable:atTime:), PresentMode::at_time},
             {@selector(presentDrawable:afterMinimumDuration:), PresentMode::after_minimum_duration}}) {
        const SEL target_sel = entry.first;
        const PresentMode target_mode = entry.second;
        install_block_swizzle_locked(cb_cls, target_sel, [=](auto orig_cell) -> id {
            const SEL s = target_sel;
            const PresentMode m = target_mode;
            return ^void(id<MTLCommandBuffer> self, id<MTLDrawable> drawable, CFTimeInterval val) {
                auto call_orig = [&] {
                    if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                        InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, id<MTLDrawable>, CFTimeInterval)>(orig)(self, s, drawable, val);
                    }
                };
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) { call_orig(); return; }
                bool intercept = false;
                record_cb_present(self, drawable, m, val, intercept);
                if (!intercept) call_orig();
            };
        });
    }

    install_block_swizzle_locked(cb_cls, @selector(commit), [](auto orig_cell) -> id {
        return ^void(id<MTLCommandBuffer> self) {
            auto call_orig = [&] {
                if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                    InternalHookGuard g; reinterpret_cast<void(*)(id, SEL)>(orig)(self, @selector(commit));
                }
            };
            if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) { call_orig(); return; }

            Metal3PresentState pstate{};
            CAMetalLayer* pstate_layer = nil;
            bool has_present = false;
            id<CAMetalDrawable> rendered_drawable = nil;
            {
                auto& h = hooks();
                std::lock_guard<std::mutex> lock(h.mutex);
                const void* key = (__bridge const void*)self;
                if (auto pit = h.cb_presents.find(key); pit != h.cb_presents.end()) {
                    pstate = std::move(pit->second);
                    pstate_layer = pstate.layer;
                    h.cb_presents.erase(pit);
                    has_present = (pstate_layer != nil && pstate.drawable != nil);
                }
                if (auto rit = h.cb_rendered_drawables.find(key); rit != h.cb_rendered_drawables.end()) {
                    rendered_drawable = rit->second.drawable;
                    h.cb_rendered_drawables.erase(rit);
                }
            }

            auto& rt = InjectRuntime::shared();
            if (has_present) {
                CapturedDrawableInfo info = rt.capture_on_metal3_commit(pstate_layer, self, pstate.drawable);
                if (pstate.intercepted && !info.valid) {
                    // Restore synchronized present on the game's command buffer if capture failed.
                    InternalHookGuard g;
                    if (pstate.mode == PresentMode::at_time && pstate.time_or_duration > 0.0) {
                        [self presentDrawable:pstate.drawable atTime:pstate.time_or_duration];
                    } else if (pstate.mode == PresentMode::after_minimum_duration && pstate.time_or_duration > 0.0) {
                        [self presentDrawable:pstate.drawable afterMinimumDuration:pstate.time_or_duration];
                    } else {
                        [self presentDrawable:pstate.drawable];
                    }
                    call_orig();
                    return;
                }
                if (!pstate.intercepted) {
                    rt.drain_pending_before_passthrough(pstate_layer);
                }
                call_orig();
                if (pstate.intercepted) {
                    const bool presented_fg = rt.submit_and_present_async(pstate_layer, pstate.drawable, info,
                        ^id<CAMetalDrawable>(CAMetalLayer* l) { return call_orig_next_drawable(l); },
                        pstate.mode, pstate.time_or_duration);
                    // Release drawable_B before post-present pacing sleep so CAMetalLayer can recycle it immediately.
                    pstate.drawable = nil;
                    rt.on_frame_present_complete(pstate_layer, presented_fg);
                } else {
                    rt.commit_passthrough_frame(pstate_layer, pstate.drawable, info);
                    pstate.drawable = nil;
                    rt.on_frame_present_complete(pstate_layer, false);
                }
                return;
            }
            if (rendered_drawable) {
                CAMetalLayer* layer = rt.layer_for_drawable(rendered_drawable);
                if (!layer && rendered_drawable.texture) layer = rt.layer_for_texture(rendered_drawable.texture);
                if (layer) {
                    CapturedDrawableInfo info = rt.capture_on_metal3_commit(layer, self, rendered_drawable);
                    call_orig();
                    if (info.valid) rt.store_pending_drawable_capture(rendered_drawable, layer, info);
                    return;
                }
            }
            call_orig();
        };
    });
}

void hook_mtl4_queue_class_locked(Class q4_cls) API_AVAILABLE(macos(26.0)) {
    install_block_swizzle_locked(q4_cls, @selector(signalDrawable:), [](auto orig_cell) -> id {
        return ^void(id<MTL4CommandQueue> self, id<MTLDrawable> drawable) {
            auto call_orig = [&] {
                if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                    InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, id<MTLDrawable>)>(orig)(self, @selector(signalDrawable:), drawable);
                }
            };
            if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire) ||
                !drawable || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) { call_orig(); return; }
            id<CAMetalDrawable> md = static_cast<id<CAMetalDrawable>>(drawable);
            auto& rt = InjectRuntime::shared();
            CAMetalLayer* layer = rt.layer_for_drawable(md);
            if (!layer && md.texture) layer = rt.layer_for_texture(md.texture);
            if (!layer) { call_orig(); return; }
            CapturedDrawableInfo info = rt.capture_on_metal4_signal_drawable(layer, self, md);
            if (info.valid) rt.store_pending_drawable_capture(md, layer, info);
            if (!info.suppressed_signal_drawable) call_orig();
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
            hook_drawable_present_method_locked(dcls, @selector(presentAfterMinimumDuration:), PresentMode::after_minimum_duration);
        }
    }
    if (dev && h.hooked_device_classes.insert((__bridge const void*)object_getClass(dev)).second) {
        InternalHookGuard guard;
        @autoreleasepool {
            if (id<MTLCommandQueue> q3 = [dev newCommandQueue]) {
                MTLCommandBufferDescriptor* cb_desc = [[MTLCommandBufferDescriptor alloc] init];
                for (id<MTLCommandBuffer> cb : {[q3 commandBuffer],
                                                [q3 commandBufferWithUnretainedReferences],
                                                [q3 commandBufferWithDescriptor:cb_desc]}) {
                    if (cb && h.hooked_cb_classes.insert((__bridge const void*)object_getClass(cb)).second)
                        hook_cb_class_locked(object_getClass(cb));
                }
            }
            for (const char* extra_cb_name : {"MTL3On4CommandBuffer", "MTLToolsCommandBuffer"}) {
                if (Class extra_cls = objc_getClass(extra_cb_name)) {
                    if (class_conformsToProtocol(extra_cls, @protocol(MTLCommandBuffer)) &&
                        h.hooked_cb_classes.insert((__bridge const void*)extra_cls).second) {
                        hook_cb_class_locked(extra_cls);
                    }
                }
            }
            if (@available(macOS 26.0, *)) {
                if ([dev respondsToSelector:@selector(newMTL4CommandQueue)]) {
                    if (id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue]) {
                        if (h.hooked_mtl4_queue_classes.insert((__bridge const void*)object_getClass(q4)).second)
                            hook_mtl4_queue_class_locked(object_getClass(q4));
                    }
                }
            }
        }
    }
}

void maybe_install_appkit_hotkeys() {
    if (hooks().hotkey_installed.exchange(true, std::memory_order_acq_rel)) return;
    Class nsEventCls = objc_getClass("NSEvent");
    SEL addSel = sel_registerName("addLocalMonitorForEventsMatchingMask:handler:");
    if (!nsEventCls || !objc_getClass("NSApplication") || ![nsEventCls respondsToSelector:addSel]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!hooks().active.load(std::memory_order_acquire)) return;
        id (^handler)(id) = ^id(id event) {
            if (!event || !hooks().active.load(std::memory_order_acquire)) return event;
            const auto flags = ((unsigned long long(*)(id, SEL))objc_msgSend)(event, sel_registerName("modifierFlags"));
            // Require Shift without Command/Control/Option so Cmd+Shift+F10 doesn't misfire.
            constexpr unsigned long long kShift = (1ULL << 17);
            constexpr unsigned long long kOtherMods = (1ULL << 18) | (1ULL << 19) | (1ULL << 20);
            const auto kc = ((unsigned short(*)(id, SEL))objc_msgSend)(event, sel_registerName("keyCode"));
            if ((flags & kShift) && !(flags & kOtherMods) && (kc == 109 || kc == 103)) {
                auto& rt = InjectRuntime::shared();
                if (kc == 109) { const bool n = !rt.config().enabled; rt.set_enabled(n); log_message("Hotkey Shift+F10 -> FG %s", n ? "ON" : "OFF"); }
                else           { const bool n = !rt.config().hud_overlay; rt.set_hud_overlay(n); log_message("Hotkey Shift+F11 -> HUD Overlay %s", n ? "ON" : "OFF"); }
            }
            return event;
        };
        id mon = ((id(*)(id, SEL, unsigned long long, id(^)(id)))objc_msgSend)(nsEventCls, addSel, (1ULL << 10), handler);
        auto& h = hooks();
        std::lock_guard<std::mutex> lock(h.mutex);
        if (h.active.load(std::memory_order_acquire)) {
            h.hotkey_monitor = mon;
        } else if (mon && [nsEventCls respondsToSelector:sel_registerName("removeMonitor:")]) {
            ((void(*)(id, SEL, id))objc_msgSend)(nsEventCls, sel_registerName("removeMonitor:"), mon);
        }
    });
}

__attribute__((constructor))
void fgmetal_inject_init() {
    RuntimeConfig cfg = load_runtime_config();
    if (!should_attach_current_process(cfg)) return;
    open_log_file(cfg.log_path);
    InjectRuntime::shared().initialize(cfg);

    auto& h = hooks();
    {
        std::lock_guard<std::mutex> lock(h.mutex);
        Class layer_cls = [CAMetalLayer class];
        h.layer_orig_next_drawable = install_block_swizzle_locked(layer_cls, @selector(nextDrawable), [](auto orig_cell) -> id {
            return ^id<CAMetalDrawable>(CAMetalLayer* self) {
                IMP orig = orig_cell->load(std::memory_order_acquire);
                if (!orig) return nil;
                if (InternalHookGuard::active() || !hooks().active.load(std::memory_order_acquire)) {
                    InternalHookGuard g; return reinterpret_cast<id<CAMetalDrawable>(*)(id, SEL)>(orig)(self, @selector(nextDrawable));
                }
                auto& rt = InjectRuntime::shared();
                rt.on_next_drawable_enter(self);
                id<CAMetalDrawable> drawable = nil;
                { InternalHookGuard g; drawable = reinterpret_cast<id<CAMetalDrawable>(*)(id, SEL)>(orig)(self, @selector(nextDrawable)); }
                if (drawable) {
                    ensure_runtime_classes_hooked(self.device ? self.device : drawable.texture.device, drawable);
                    maybe_install_appkit_hotkeys();
                    rt.on_next_drawable_exit(self, drawable);
                    if (drawable.texture) {
                        auto& hs = hooks();
                        std::lock_guard<std::mutex> l(hs.mutex);
                        const std::uint64_t seq = ++hs.tracking_seq;
                        if (hs.tex_to_drawable.size() > 256) hs.prune_stale_locked();
                        hs.tex_to_drawable[(__bridge const void*)drawable.texture] = {drawable, seq};
                        hs.has_tracked_textures.store(true, std::memory_order_release);
                    }
                }
                return drawable;
            };
        });

        install_block_swizzle_locked(layer_cls, @selector(setFramebufferOnly:), [](auto orig_cell) -> id {
            return ^void(CAMetalLayer* self, BOOL flag) {
                if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                    BOOL eff = (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire)) ? NO : flag;
                    InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, BOOL)>(orig)(self, @selector(setFramebufferOnly:), eff);
                }
            };
        });

        install_block_swizzle_locked(layer_cls, @selector(setMaximumDrawableCount:), [](auto orig_cell) -> id {
            return ^void(CAMetalLayer* self, NSUInteger count) {
                if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                    NSUInteger eff = (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire) && count < 3) ? 3 : count;
                    InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, NSUInteger)>(orig)(self, @selector(setMaximumDrawableCount:), eff);
                }
            };
        });

        install_block_swizzle_locked(layer_cls, @selector(setDrawableSize:), [](auto orig_cell) -> id {
            return ^void(CAMetalLayer* self, CGSize size) {
                if (IMP orig = orig_cell->load(std::memory_order_acquire)) {
                    InternalHookGuard g; reinterpret_cast<void(*)(id, SEL, CGSize)>(orig)(self, @selector(setDrawableSize:), size);
                }
                if (!InternalHookGuard::active() && hooks().active.load(std::memory_order_acquire)) {
                    InjectRuntime::shared().on_drawable_size_changed(self, size);
                }
            };
        });
    }

    h.ipc_server.start([](const std::string& cmd) { return InjectRuntime::shared().handle_ipc_command(cmd); });
    h.active.store(true, std::memory_order_release);
    log_message("Initialized in '%s' (pid=%d, enabled=%d, metal4=%d, low_latency=%u, ipc=%s)",
                current_process_name().c_str(), static_cast<int>(getpid()),
                cfg.enabled ? 1 : 0, cfg.use_metal4 ? 1 : 0, static_cast<unsigned>(cfg.low_latency),
                h.ipc_server.socket_path().c_str());
}

__attribute__((destructor))
void fgmetal_inject_fini() {
    auto& h = hooks();
    if (!h.active.exchange(false, std::memory_order_acq_rel)) return;
    id mon = nil;
    {
        std::lock_guard<std::mutex> lock(h.mutex);
        mon = h.hotkey_monitor;
        h.hotkey_monitor = nil;
    }
    if (mon) {
        if (Class nsEventCls = objc_getClass("NSEvent")) {
            SEL rmSel = sel_registerName("removeMonitor:");
            if ([nsEventCls respondsToSelector:rmSel]) {
                ((void(*)(id, SEL, id))objc_msgSend)(nsEventCls, rmSel, mon);
            }
        }
    }
    h.ipc_server.stop();
    InjectRuntime::shared().shutdown();
}

} // namespace
} // namespace framegen::inject
