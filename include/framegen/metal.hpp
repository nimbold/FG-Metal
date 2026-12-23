#pragma once

// This adapter header is for Objective-C++ translation units. It is kept
// separate from framegen.hpp so the renderer-neutral core never imports Metal.
#ifndef __OBJC__
#error "framegen/metal.hpp must be included from Objective-C++"
#endif

#import <Metal/Metal.h>

#include "framegen/backend.hpp"

#include <cstdint>
#include <memory>
#include <utility>

namespace framegen::metal {

// A Metal GPU synchronization point. This value strongly retains the shared
// event; event values are ordered in that MTLSharedEvent's signal domain.
struct EventPoint {
    __strong id<MTLSharedEvent> event;
    std::uint64_t value{};
};

// Optional final GPU pass for a live adapter. Encode synchronously before
// the completion signal. The pass must not commit, wait or reenter submit.
struct FfxOptions {
    bool stabilize_before_automatic_hud{false};
    void (^encode_output)(id<MTLCommandBuffer>, id<MTLTexture>){nil};
    // Validate displaced samples before replacing an endpoint-like midpoint.
    bool recover_moving_midpoints{false};
    // Consolidate HUD stability, automatic HUD, SCD fallback, and motion
    // recovery into a single tile-cached compute pass when no debug view or
    // explicit UI plane is active.
    bool use_fused_postprocess{true};
    // Prefer Metal 4 (MTL4CommandQueue + MTL4FXFrameInterpolator +
    // MTLResidencySet) when supported and no Metal 3 encode_output hook is set.
    bool use_metal4{true};
    // Use illumination-invariant zero-mean SAD (ZSAD) optical flow matching.
    bool use_zsad{false};
    // Optional sub-rectangle (macOS 27+) to exclude letterbox bars natively.
    std::uint32_t content_offset_x{0};
    std::uint32_t content_offset_y{0};
    std::uint32_t content_width{0};
    std::uint32_t content_height{0};
};

// Owns the adapter state for one MTLDevice. Textures created or imported by
// this object are retained by their TextureResource wrappers. The wrapper can
// be copied; copies refer to the same device/backend identity.
class Device final {
public:
    Device() = default;

    [[nodiscard]] static Result<Device> create(id<MTLDevice> native_device);

    // Pin FFX without mutating the host process environment.
    [[nodiscard]] static Result<Device> create_ffx(id<MTLDevice> native_device, FfxOptions options = {});

    [[nodiscard]] bool valid() const noexcept {
        return static_cast<bool>(state_);
    }
    [[nodiscard]] std::uint64_t device_id() const noexcept;

    [[nodiscard]] Result<Texture> create_texture(
        const TextureDescriptor& descriptor) const;

    // Imports a native texture without copying pixels. Metal texture objects
    // do not carry the renderer's color-space or alpha interpretation, so the
    // adapter supplies those semantics explicitly when known. Wrapping does
    // not synchronize producer writes: pass their shared-event dependency in
    // FrameSubmission, or ensure the texture is ready before submit(). The
    // resource wrapper retains the MTLTexture and rejects other-device textures.
    [[nodiscard]] Result<Texture> wrap_texture(
        id<MTLTexture> native_texture,
        ColorSpace color_space = ColorSpace::unknown,
        AlphaMode alpha_mode = AlphaMode::unknown,
        const void* resource_identity = nullptr) const;

    // Wraps a producer event/value pair as an input dependency. The framegen
    // backend will encode a GPU wait before reading submitted textures.
    // MTLSharedEvent.device is expected to be nil; the caller must supply an
    // event usable by this Metal device. A non-nil device must match this one.
    [[nodiscard]] Result<std::shared_ptr<const GpuSyncPoint>> make_event_dependency(
        const EventPoint& point) const;

    // Returns a borrowed native handle for adapter-side encoding/display. It
    // is nil for an invalid texture or one from a different Metal device, and
    // remains valid while the supplied Texture keeps its resource alive.
    [[nodiscard]] id<MTLTexture> native_texture(const Texture& texture) const noexcept;

    // Extracts the event/value pair from a dependency or returned completion,
    // allowing a renderer to encode a GPU wait for generated output. The event
    // is borrowed from the sync point, which must remain alive through use.
    [[nodiscard]] Result<EventPoint> event_point(const GpuSyncPoint& point) const;

    [[nodiscard]] std::shared_ptr<FrameGenerationBackend> backend() const noexcept;

private:
    [[nodiscard]] static Result<Device> create_impl(id<MTLDevice> native_device, const FfxOptions* options);
    struct State;
    explicit Device(std::shared_ptr<State> state) : state_(std::move(state)) {}

    std::shared_ptr<State> state_;
};

} // namespace framegen::metal
