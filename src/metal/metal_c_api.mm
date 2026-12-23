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

Error make_error(ErrorCode code, const char* message) { return Error{code, message}; }

ColorSpace c_color_space(const framegen_image_t& image) {
    switch (image.color_space) {
    case FRAMEGEN_COLOR_SPACE_SRGB:
        return image.transfer_function == FRAMEGEN_TRANSFER_LINEAR ? ColorSpace::linear_srgb : ColorSpace::srgb;
    case FRAMEGEN_COLOR_SPACE_DISPLAY_P3: return ColorSpace::display_p3;
    case FRAMEGEN_COLOR_SPACE_REC2020:
        if (image.transfer_function == FRAMEGEN_TRANSFER_PQ) return ColorSpace::rec2020_pq;
        if (image.transfer_function == FRAMEGEN_TRANSFER_HLG) return ColorSpace::rec2020_hlg;
        return ColorSpace::rec2020;
    default: return ColorSpace::unknown;
    }
}

AlphaMode c_alpha_mode(const framegen_image_t& image) {
    constexpr std::array<AlphaMode, 4> kModes{AlphaMode::unknown, AlphaMode::opaque, AlphaMode::straight, AlphaMode::premultiplied};
    return image.alpha_mode < kModes.size() ? kModes[image.alpha_mode] : AlphaMode::unknown;
}

std::uint32_t c_pixel_format(PixelFormat format) {
    constexpr std::array<std::pair<PixelFormat, std::uint32_t>, 18> kTable{{
        {PixelFormat::r8_unorm, FRAMEGEN_PIXEL_FORMAT_R8_UNORM},
        {PixelFormat::rg8_unorm, FRAMEGEN_PIXEL_FORMAT_RG8_UNORM},
        {PixelFormat::rgba8_unorm, FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM},
        {PixelFormat::rgba8_unorm_srgb, FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM_SRGB},
        {PixelFormat::bgra8_unorm, FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM},
        {PixelFormat::bgra8_unorm_srgb, FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM_SRGB},
        {PixelFormat::rgb10a2_unorm, FRAMEGEN_PIXEL_FORMAT_RGB10A2_UNORM},
        {PixelFormat::bgr10a2_unorm, FRAMEGEN_PIXEL_FORMAT_BGR10A2_UNORM},
        {PixelFormat::rg11b10_float, FRAMEGEN_PIXEL_FORMAT_RG11B10_FLOAT},
        {PixelFormat::rgba16_float, FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT},
        {PixelFormat::rgba32_float, FRAMEGEN_PIXEL_FORMAT_RGBA32_FLOAT},
        {PixelFormat::r16_float, FRAMEGEN_PIXEL_FORMAT_R16_FLOAT},
        {PixelFormat::rg16_float, FRAMEGEN_PIXEL_FORMAT_RG16_FLOAT},
        {PixelFormat::rg32_float, FRAMEGEN_PIXEL_FORMAT_RG32_FLOAT},
        {PixelFormat::r32_float, FRAMEGEN_PIXEL_FORMAT_R32_FLOAT},
        {PixelFormat::d16_unorm, FRAMEGEN_PIXEL_FORMAT_D16_UNORM},
        {PixelFormat::d32_float, FRAMEGEN_PIXEL_FORMAT_D32_FLOAT},
        {PixelFormat::d24_unorm_s8_uint, FRAMEGEN_PIXEL_FORMAT_D24_UNORM_S8_UINT},
    }};
    for (const auto& [k, v] : kTable) if (k == format) return v;
    return FRAMEGEN_PIXEL_FORMAT_UNKNOWN;
}

class MetalBackendProvider final : public ::framegen::detail::BackendProvider {
public:
    [[nodiscard]] framegen_backend_info_t info() const override {
        framegen_backend_info_t result{};
        result.struct_size = sizeof(result);
        result.struct_version = FRAMEGEN_ABI_VERSION;
        std::strncpy(result.backend_id, kBackendId, sizeof(result.backend_id) - 1);
        result.backend_type = FRAMEGEN_GPU_BACKEND_METAL;
        const bool ffx_active = detail::ffx_metalfx_active();
        result.available = detail::rife_runtime_available() ? 1U : 0U;
        result.supported_capabilities = FRAMEGEN_CAP_COLOR_ONLY | FRAMEGEN_CAP_UI_PLANE |
            FRAMEGEN_CAP_AUTOMATIC_HUD_PROTECTION | FRAMEGEN_CAP_HUD_DEBUG_VISUALIZATION |
            FRAMEGEN_CAP_TEMPORAL_QUALITY_CONTROLLER | FRAMEGEN_CAP_ARBITRARY_INTERPOLATION_TIME;
        if (ffx_active) {
            result.supported_capabilities |= FRAMEGEN_CAP_MOTION_VECTORS | FRAMEGEN_CAP_DEPTH |
                FRAMEGEN_CAP_JITTER | FRAMEGEN_CAP_CAMERA_MATRICES | FRAMEGEN_CAP_HDR;
        }
        result.required_capabilities = FRAMEGEN_CAP_COLOR_ONLY;
        result.supported_pixel_formats = ffx_active
            ? (FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM) |
               FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_BGRA8_UNORM) |
               FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA16_FLOAT))
            : FRAMEGEN_PIXEL_FORMAT_BIT(FRAMEGEN_PIXEL_FORMAT_RGBA8_UNORM);
        result.max_width = 16384;
        result.max_height = 16384;
        result.max_in_flight_requests = 3;
        return result;
    }

    [[nodiscard]] Result<::framegen::detail::BackendInstance> create(const framegen_device_ref_t& device) const override {
        auto adapter_result = Device::create((__bridge id<MTLDevice>)device.native_handle);
        if (!adapter_result) return std::unexpected(adapter_result.error());
        auto adapter = std::make_shared<Device>(std::move(*adapter_result));
        ::framegen::detail::BackendInstance instance;
        instance.backend = adapter->backend();
        instance.import_image = [adapter](const framegen_image_t& image) {
            if (image.resource.backend_type != FRAMEGEN_GPU_BACKEND_METAL ||
                image.resource.device_id != adapter->device_id()) {
                return Result<Texture>{std::unexpected(make_error(ErrorCode::incompatible_resource, "image belongs to a different Metal device"))};
            }
            const void* resource_identity = image.resource.resource_identity == 0
                ? nullptr : reinterpret_cast<const void*>(static_cast<std::uintptr_t>(image.resource.resource_identity));
            return adapter->wrap_texture((__bridge id<MTLTexture>)image.resource.native_handle,
                                         c_color_space(image), c_alpha_mode(image), resource_identity);
        };
        instance.import_sync = [adapter](const framegen_sync_point_t& sync) {
            if (sync.backend_type != FRAMEGEN_GPU_BACKEND_METAL || sync.device_id != adapter->device_id() ||
                sync.sync_type != FRAMEGEN_SYNC_METAL_SHARED_EVENT || !sync.native_handle || sync.value == 0) {
                return Result<std::shared_ptr<const GpuSyncPoint>>{std::unexpected(
                    make_error(ErrorCode::invalid_argument, "synchronization point is not a valid Metal shared event"))};
            }
            return adapter->make_event_dependency(EventPoint{.event = (__bridge id<MTLSharedEvent>)sync.native_handle, .value = sync.value});
        };
        instance.export_image = [adapter](const Texture& texture) -> Result<framegen_image_t> {
            id<MTLTexture> native_texture = adapter->native_texture(texture);
            if (!native_texture) return std::unexpected(make_error(ErrorCode::backend_failure, "Metal backend returned a texture from another device"));
            const auto d = texture.descriptor();
            framegen_image_t out{};
            out.struct_size = sizeof(out);
            out.struct_version = FRAMEGEN_ABI_VERSION;
            out.resource = {.struct_size = sizeof(out.resource), .struct_version = FRAMEGEN_ABI_VERSION,
                            .backend_type = FRAMEGEN_GPU_BACKEND_METAL, .resource_type = FRAMEGEN_RESOURCE_TEXTURE_2D,
                            .device_id = adapter->device_id(),
                            .resource_identity = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(texture.resource_identity())),
                            .native_handle = (__bridge void*)native_texture};
            out.width = d.width;
            out.height = d.height;
            out.pixel_format = c_pixel_format(d.format);
            out.color_space = FRAMEGEN_COLOR_SPACE_SRGB;
            out.transfer_function = d.color_space == ColorSpace::linear_srgb ? FRAMEGEN_TRANSFER_LINEAR : FRAMEGEN_TRANSFER_SRGB;
            out.dynamic_range = FRAMEGEN_DYNAMIC_RANGE_SDR;
            out.alpha_mode = static_cast<std::uint32_t>(d.alpha_mode);
            return out;
        };
        instance.export_sync = [adapter](const GpuSyncPoint& sync) -> Result<framegen_sync_point_t> {
            auto point = adapter->event_point(sync);
            if (!point) return std::unexpected(point.error());
            return framegen_sync_point_t{
                .struct_size = sizeof(framegen_sync_point_t), .struct_version = FRAMEGEN_ABI_VERSION,
                .backend_type = FRAMEGEN_GPU_BACKEND_METAL, .sync_type = FRAMEGEN_SYNC_METAL_SHARED_EVENT,
                .device_id = adapter->device_id(), .value = point->value, .native_handle = (__bridge void*)point->event};
        };
        instance.invalidate = [](framegen_invalidation_reason_t) {};
        instance.notify_presentation = [](const framegen_presentation_event_t&) {};
        return instance;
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
