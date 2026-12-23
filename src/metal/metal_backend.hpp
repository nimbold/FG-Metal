#pragma once

#ifndef __OBJC__
#error "The Metal backend implementation must be compiled as Objective-C++"
#endif

#import <Metal/Metal.h>

#include "framegen/metal.hpp"
#include "../quality/temporal_quality_controller.hpp"

#include <array>
#include <atomic>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string_view>

namespace framegen::metal::detail {

class MetalRifeModel;
class FfxOpticalFlowPipeline;
struct FfxKernels;
enum class RifeMode : unsigned char;
enum class MetalEngineKind : unsigned char { rife, ffx_metalfx };
[[nodiscard]] std::filesystem::path rife_model_weights_path();
[[nodiscard]] bool rife_runtime_available() noexcept;
[[nodiscard]] bool ffx_metalfx_active() noexcept;

class MetalTextureResource final : public TextureResource {
public:
    MetalTextureResource(id<MTLDevice> device, id<MTLTexture> texture,
                         TextureDescriptor descriptor, std::uint64_t device_id,
                         const void* resource_identity = nullptr);

    [[nodiscard]] TextureDescriptor descriptor() const noexcept override;
    [[nodiscard]] std::string_view backend_id() const noexcept override;
    [[nodiscard]] std::uint64_t device_id() const noexcept override;
    [[nodiscard]] const void* resource_identity() const noexcept override;
    [[nodiscard]] id<MTLTexture> native_texture() const noexcept;
    [[nodiscard]] bool belongs_to(id<MTLDevice> device) const noexcept;

private:
    __strong id<MTLDevice> device_;
    __strong id<MTLTexture> texture_;
    TextureDescriptor descriptor_;
    std::uint64_t device_id_;
    const void* resource_identity_{};
};

struct AutomaticHudState final {
    std::array<std::shared_ptr<MetalTextureResource>, 3> mask_history;
    std::uint32_t width{};
    std::uint32_t height{};
    TextureDescriptor pair_descriptor{};
    FrameColorMetadata pair_prev_color{};
    FrameColorMetadata pair_curr_color{};
    std::uint32_t history_index{};
    bool history_valid{};
    bool pair_has_prior_history{};
    std::uint64_t pair_clock_domain{};
    std::uint64_t pair_prev_seq{};
    std::uint64_t pair_curr_seq{};
    std::int64_t pair_prev_ts_ns{unknown_timestamp_ns};
    std::int64_t pair_curr_ts_ns{unknown_timestamp_ns};
    float pair_engagement_alpha{1.0F};
    float pair_release_alpha{1.0F};
};

struct OutputPoolSlot final {
    __strong id<MTLTexture> texture;
    std::weak_ptr<MetalTextureResource> in_use;
    std::uint64_t signaled_value{0};
};

struct OutputTexturePool final {
    static constexpr std::size_t kCapacity = 4;
    __strong id<MTLHeap> heap;
    __strong id<MTLResidencySet> residency_set API_AVAILABLE(macos(26.0));
    std::array<OutputPoolSlot, kCapacity> slots{};
    std::uint32_t width{0};
    std::uint32_t height{0};
    MTLPixelFormat format{MTLPixelFormatInvalid};
    std::size_t cursor{0};
    std::uint64_t allocations{0};
    std::uint64_t reuses{0};
};

class MetalBackendStreamState final : public BackendStreamState {
public:
    std::uint64_t device_id{};
    std::shared_ptr<const std::uint8_t> backend_identity;
    std::mutex automatic_history_mutex;
    AutomaticHudState hud;
    HudMode last_hud_mode{HudMode::no_hud_knowledge};

    quality::TemporalQualityController temporal_controller;
    std::array<std::shared_ptr<MetalTextureResource>, 2> temporal_history;
    TextureDescriptor temporal_history_descriptor{};
    FrameColorMetadata temporal_history_color_metadata{};
    std::uint32_t temporal_history_width{};
    std::uint32_t temporal_history_height{};
    std::uint32_t temporal_history_index{};
    __strong id<MTLBuffer> temporal_history_valid_buffer;
    __strong id<MTLBuffer> temporal_cut_tile_buffer;
    __strong id<MTLBuffer> temporal_cut_summary_buffer;
    __strong id<MTLBuffer> dummy_cut_buffer;
    std::uint32_t temporal_cut_group_count_x{};
    std::uint32_t temporal_cut_group_count_y{};
    bool temporal_history_initialized{};
    std::atomic<std::uint64_t> temporal_async_reset_epoch{0};
    std::uint64_t temporal_handled_reset_epoch{0};

    __strong id<MTLTexture> pooled_rife_scene;
    __strong id<MTLTexture> pooled_temporal_scene;
    std::uint32_t pooled_scene_width{};
    std::uint32_t pooled_scene_height{};

    OutputTexturePool output_pool;

    std::unique_ptr<FfxOpticalFlowPipeline> ffx_of_pipeline;
    FrameTiming ffx_last_timing{};
    TextureDescriptor ffx_last_descriptor{};
    FrameColorMetadata ffx_last_color{};

    // Metal 4 fused postprocess scratch (stream-local).
    __strong id<MTL4ArgumentTable> mtl4_post_args API_AVAILABLE(macos(26.0));
    __strong id<MTLBuffer> mtl4_post_const;
    __strong id<MTLTexture> dummy_r8_texture;
    std::uint64_t mtl4_submissions{0};
};

class MetalBackend final : public FrameGenerationBackend {
public:
    MetalBackend(id<MTLDevice> device, id<MTLCommandQueue> queue,
                 id<MTLComputePipelineState> explicit_ui_pipeline,
                 id<MTLComputePipelineState> automatic_hud_pipeline,
                 id<MTLComputePipelineState> temporal_cut_tiles_pipeline,
                 id<MTLComputePipelineState> temporal_cut_reduce_pipeline,
                 id<MTLComputePipelineState> temporal_quality_pipeline,
                 id<MTLComputePipelineState> temporal_history_commit_pipeline,
                 id<MTLComputePipelineState> fused_postprocess_pipeline,
                 id<MTLSharedEvent> completion_event,
                 std::shared_ptr<MetalRifeModel> rife_model,
                 RifeMode rife_mode,
                 std::shared_ptr<const FfxKernels> ffx_kernels,
                 std::uint64_t device_id, FfxOptions options = {});

    [[nodiscard]] std::string_view backend_id() const noexcept override;
    [[nodiscard]] std::uint64_t device_id() const noexcept override;
    [[nodiscard]] id<MTLDevice> native_device() const noexcept;
    [[nodiscard]] bool uses_metal4_queue() const noexcept;
    [[nodiscard]] std::shared_ptr<BackendStreamState> create_stream_state() override;
    [[nodiscard]] Result<GeneratedFrame> submit(const FrameSubmission& submission) override;

private:
    static constexpr std::size_t kMtl4AllocatorSlots = 4;
    struct Mtl4Slot {
        __strong id<MTL4CommandAllocator> allocator API_AVAILABLE(macos(26.0));
        __strong id<MTL4CommandBuffer> command_buffer API_AVAILABLE(macos(26.0));
        std::uint64_t signaled_value{0};
    };

    __strong id<MTLDevice> device_;
    __strong id<MTLCommandQueue> queue_;
    __strong id<MTL4CommandQueue> mtl4_queue_ API_AVAILABLE(macos(26.0));
    std::array<Mtl4Slot, kMtl4AllocatorSlots> mtl4_slots_{};
    std::size_t mtl4_slot_cursor_{0};
    __strong id<MTLComputePipelineState> explicit_ui_pipeline_;
    __strong id<MTLComputePipelineState> automatic_hud_pipeline_;
    __strong id<MTLComputePipelineState> temporal_cut_tiles_pipeline_;
    __strong id<MTLComputePipelineState> temporal_cut_reduce_pipeline_;
    __strong id<MTLComputePipelineState> temporal_quality_pipeline_;
    __strong id<MTLComputePipelineState> temporal_history_commit_pipeline_;
    __strong id<MTLComputePipelineState> fused_postprocess_pipeline_;
    __strong id<MTLSharedEvent> completion_event_;
    std::shared_ptr<MetalRifeModel> rife_model_;
    RifeMode rife_mode_;
    std::shared_ptr<const FfxKernels> ffx_kernels_;
    const FfxOptions ffx_options_;
    std::uint64_t device_id_;
    std::shared_ptr<const std::uint8_t> backend_identity_;
    std::uint64_t next_event_value_{1};
    std::mutex submission_mutex_;
};

} // namespace framegen::metal::detail
