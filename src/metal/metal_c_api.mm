// SPDX-License-Identifier: Apache-2.0
#import <Metal/Metal.h>

#include "framegen/metal_api.h"
#include "framegen/metal.hpp"
#include "metal_backend.hpp"
#include "../core/backend_registry.hpp"

#include <array>
#include <cstring>
#include <memory>
#include <utility>

namespace framegen::metal {
namespace {

constexpr const char* kBackendId = "org.framegen.metal";
Error make_error(ErrorCode code, const char* msg) { return Error{code, msg}; }

ColorSpace c_color_space(const framegen_image_t& img) {
    if (img.color_space == FRAMEGEN_COLOR_SPACE_SRGB)
        return img.transfer_function == FRAMEGEN_TRANSFER_LINEAR ? ColorSpace::linear_srgb : ColorSpace::srgb;
    if (img.color_space == FRAMEGEN_COLOR_SPACE_DISPLAY_P3) return ColorSpace::display_p3;
    if (img.color_space == FRAMEGEN_COLOR_SPACE_REC2020) {
        if (img.transfer_function == FRAMEGEN_TRANSFER_PQ) return ColorSpace::rec2020_pq;
        if (img.transfer_function == FRAMEGEN_TRANSFER_HLG) return ColorSpace::rec2020_hlg;
        return ColorSpace::rec2020;
    }
    return ColorSpace::unknown;
}

std::uint32_t c_pixel_format(PixelFormat format) {
    constexpr std::array<std::pair<PixelFormat, std::uint32_t>, 18> kTable{{
        {PixelFormat::r8_unorm, FRAMEGEN_PIXEL_FORMAT_R8_UNORM}, {PixelFormat::rg8_unorm, FRAMEGEN_PIXEL_FORMAT_RG8_UNORM},
        {PixelFormat::rgba8_unorm, FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM}, {PixelFormat::rgba8_unorm_srgb, FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM_SRGB},
        {PixelFormat::bgra8_unorm, FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM}, {PixelFormat::bgra8_unorm_srgb, FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM_SRGB},
        {PixelFormat::rgb10a2_unorm, FRAMEGEN_PIXEL_FORMAT_RGB10A2_UNORM}, {PixelFormat::bgr10a2_unorm, FRAMEGEN_PIXEL_FORMAT_BGR10A2_UNORM},
        {PixelFormat::rg11b10_float, FRAMEGEN_PIXEL_FORMAT_RG11B10_FLOAT}, {PixelFormat::rgba16_float, FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT},
        {PixelFormat::rgba32_float, FRAMEGEN_PIXEL_FORMAT_RGBA32_FLOAT}, {PixelFormat::r16_float, FRAMEGEN_PIXEL_FORMAT_R16_FLOAT},
        {PixelFormat::rg16_float, FRAMEGEN_PIXEL_FORMAT_RG16_FLOAT}, {PixelFormat::rg32_float, FRAMEGEN_PIXEL_FORMAT_RG32_FLOAT},
        {PixelFormat::r32_float, FRAMEGEN_PIXEL_FORMAT_R32_FLOAT}, {PixelFormat::d16_unorm, FRAMEGEN_PIXEL_FORMAT_D16_UNORM},
        {PixelFormat::d32_float, FRAMEGEN_PIXEL_FORMAT_D32_FLOAT}, {PixelFormat::d24_unorm_s8_uint, FRAMEGEN_PIXEL_FORMAT_D24_UNORM_S8_UINT},
    }};
    for (const auto& [k, v] : kTable) if (k == format) return v;
    return FRAMEGEN_PIXEL_FORMAT_UNKNOWN;
}

class MetalBackendProvider final : public ::framegen::detail::BackendProvider {
public:
    [[nodiscard]] framegen_backend_info_t info() const override {
        framegen_backend_info_t r{};
        r.struct_size = sizeof(r);
        r.struct_version = FRAMEGEN_ABI_VERSION;
        std::strncpy(r.backend_id, kBackendId, sizeof(r.backend_id) - 1);
        r.backend_type = FRAMEGEN_GPU_BACKEND_METAL;
        const bool ffx = detail::ffx_metalfx_active();
        r.available = detail::rife_runtime_available() ? 1U : 0U;
        r.supported_capabilities = FRAMEGEN_CAP_COLOR_ONLY | FRAMEGEN_CAP_UI_PLANE |
            FRAMEGEN_CAP_UI_MASK | FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION |
            FRAMEGEN_CAP_HUD_DEBUG_VISUALIZATION | FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER |
            FRAMEGEN_CAP_ARBITRARY_INTERPOLATION_TIME;
        if (ffx) {
            r.supported_capabilities |= FRAMEGEN_CAP_MOTION_VECTORS | FRAMEGEN_CAP_DEPTH |
                FRAMEGEN_CAP_JITTER | FRAMEGEN_CAP_CAMERA_MATRICES | FRAMEGEN_CAP_HDR;
        }
        r.required_capabilities = FRAMEGEN_CAP_COLOR_ONLY;
        r.supported_pixel_formats = FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM) |
            FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_R8_UNORM);
        if (ffx) {
            r.supported_pixel_formats |=
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM_SRGB) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM_SRGB) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGB10A2_UNORM) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_BGR10A2_UNORM) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RG16_FLOAT) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RG32_FLOAT) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_R16_FLOAT) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_R32_FLOAT) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_D16_UNORM) |
                FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_D32_FLOAT);
        }
        r.max_width = 16384; r.max_height = 16384; r.max_in_flight_requests = 3;
        return r;
    }

    [[nodiscard]] Result<::framegen::detail::BackendInstance> create(const framegen_device_ref_t& device) const override {
        auto adapter_res = Device::create((__bridge id<MTLDevice>)device.native_handle);
        if (!adapter_res) return std::unexpected(adapter_res.error());
        auto adapter = std::make_shared<Device>(std::move(*adapter_res));
        ::framegen::detail::BackendInstance inst;
        inst.backend = adapter->backend();
        inst.import_image = [adapter](const framegen_image_t& img) {
            if (img.resource.backend_type != FRAMEGEN_GPU_BACKEND_METAL || img.resource.device_id != adapter->device_id()) {
                return Result<Texture>{std::unexpected(make_error(ErrorCode::incompatible_resource, "image belongs to a different Metal device"))};
            }
            const void* id_ptr = img.resource.resource_identity ? reinterpret_cast<const void*>(static_cast<std::uintptr_t>(img.resource.resource_identity)) : nullptr;
            constexpr std::array<AlphaMode, 4> kAlpha{AlphaMode::unknown, AlphaMode::opaque, AlphaMode::straight, AlphaMode::premultiplied};
            return adapter->wrap_texture((__bridge id<MTLTexture>)img.resource.native_handle, c_color_space(img),
                                         img.alpha_mode < kAlpha.size() ? kAlpha[img.alpha_mode] : AlphaMode::unknown, id_ptr);
        };
        inst.import_sync = [adapter](const framegen_sync_point_t& s) {
            if (s.backend_type != FRAMEGEN_GPU_BACKEND_METAL || s.device_id != adapter->device_id() ||
                s.sync_type != FRAMEGEN_SYNC_METAL_SHARED_EVENT || !s.native_handle || s.value == 0) {
                return Result<std::shared_ptr<const GpuSyncPoint>>{std::unexpected(make_error(ErrorCode::invalid_argument, "synchronization point is not a valid Metal shared event"))};
            }
            return adapter->make_event_dependency(EventPoint{(__bridge id<MTLSharedEvent>)s.native_handle, s.value});
        };
        inst.export_image = [adapter](const Texture& tex) -> Result<framegen_image_t> {
            id<MTLTexture> native = adapter->native_texture(tex);
            if (!native) return std::unexpected(make_error(ErrorCode::backend_failure, "Metal backend returned a texture from another device"));
            const auto d = tex.descriptor();
            framegen_image_t out{};
            out.struct_size = sizeof(out); out.struct_version = FRAMEGEN_ABI_VERSION;
            out.resource = {sizeof(out.resource), FRAMEGEN_ABI_VERSION, FRAMEGEN_GPU_BACKEND_METAL, FRAMEGEN_RESOURCE_TEXTURE_2D,
                            adapter->device_id(), static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(tex.resource_identity())),
                            (__bridge void*)native, nullptr, nullptr, nullptr, {}};
            out.width = d.width; out.height = d.height; out.pixel_format = c_pixel_format(d.format);
            out.color_space = d.color_space == ColorSpace::display_p3 ? FRAMEGEN_COLOR_SPACE_DISPLAY_P3
                : (d.color_space == ColorSpace::rec2020 || d.color_space == ColorSpace::rec2020_pq || d.color_space == ColorSpace::rec2020_hlg)
                    ? FRAMEGEN_COLOR_SPACE_REC2020 : FRAMEGEN_COLOR_SPACE_SRGB;
            out.transfer_function = d.color_space == ColorSpace::rec2020_pq ? FRAMEGEN_TRANSFER_PQ
                : d.color_space == ColorSpace::rec2020_hlg ? FRAMEGEN_TRANSFER_HLG
                : d.color_space == ColorSpace::linear_srgb ? FRAMEGEN_TRANSFER_LINEAR : FRAMEGEN_TRANSFER_SRGB;
            out.dynamic_range = (d.color_space == ColorSpace::rec2020_pq || d.color_space == ColorSpace::rec2020_hlg ||
                                 d.format == PixelFormat::rgba16_float || d.format == PixelFormat::rgb10a2_unorm || d.format == PixelFormat::bgr10a2_unorm)
                ? FRAMEGEN_DYNAMIC_RANGE_HDR : FRAMEGEN_DYNAMIC_RANGE_SDR;
            out.alpha_mode = static_cast<std::uint32_t>(d.alpha_mode);
            return out;
        };
        inst.export_sync = [adapter](const GpuSyncPoint& sync) -> Result<framegen_sync_point_t> {
            auto pt = adapter->event_point(sync);
            if (!pt) return std::unexpected(pt.error());
            return framegen_sync_point_t{sizeof(framegen_sync_point_t), FRAMEGEN_ABI_VERSION,
                FRAMEGEN_GPU_BACKEND_METAL, FRAMEGEN_SYNC_METAL_SHARED_EVENT, adapter->device_id(), pt->value,
                (__bridge void*)pt->event, nullptr, nullptr, nullptr, {}};
        };
        inst.invalidate = [](framegen_invalidation_reason_t) {};
        inst.notify_presentation = [](const framegen_presentation_event_t&) {};
        return inst;
    }
};

} // namespace
} // namespace framegen::metal

extern "C" framegen_status_t framegen_metal_register_backend(void) {
    try {
        ::framegen::detail::register_backend_provider(std::make_shared<framegen::metal::MetalBackendProvider>());
        return FRAMEGEN_STATUS_OK;
    } catch (...) {
        return FRAMEGEN_STATUS_INTERNAL_ERROR;
    }
}
