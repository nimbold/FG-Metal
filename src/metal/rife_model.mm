#import "rife_model.hpp"

#import <Foundation/Foundation.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <functional>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include <stdexcept>
#include <string_view>
#include <utility>
#include <vector>

// Architecture transcription reference: Practical-RIFE v4.26, IFNet_HDv3.py
// and RIFE_HDv3.py, MIT license, Copyright (c) 2021 hzwer.
// https://github.com/hzwer/Practical-RIFE

namespace framegen::metal::detail {
namespace {

constexpr std::array<std::uint8_t, 8> kWeightsMagic{'F', 'G', 'R', 'W', 'G', 'T', '1', '\0'};
constexpr std::uint64_t kMaxWeightsBytes = 512ULL * 1024ULL * 1024ULL;
constexpr std::uint32_t kMaxWeightCount = 4096;
constexpr std::uint32_t kMaxDimension = 32768;
constexpr std::uint32_t kPadMultiple = 64;
constexpr std::uint32_t kModelChannels = 13;
constexpr std::size_t kMaxCachedPlans = 4;
constexpr std::size_t kMaxCachedScratchSets = 3;
constexpr std::size_t kMaxScratchSetBytes = 1'280ULL * 1024ULL * 1024ULL;
constexpr std::size_t kMaxCachedScratchBytes = 2ULL * 1024ULL * 1024ULL * 1024ULL;
// RGB endpoints (6), features (8), shared initial/recurrent pack (24), ping-pong state (26).
constexpr std::size_t kScratchScalarsPerPixel = 3 + 3 + 4 + 4 + 24 + 2 * kModelChannels;

static_assert(kPadMultiple % 64 == 0, "RIFE padding must be a multiple of 64 for 16x4x2x2 reshape");
static_assert(kMaxScratchSetBytes <= kMaxCachedScratchBytes);

struct PreprocessParameters final {
    std::uint32_t input_width, input_height, model_width, model_height;
    std::uint32_t valid_model_width, valid_model_height, input_is_linear;
};
struct PackParameters final {
    std::uint32_t width, height;
    float interpolation;
};
struct FinishParameters final {
    std::uint32_t output_width, output_height, model_width, model_height;
    float interpolation;
    std::uint32_t output_is_linear;
};

enum class Precision : std::uint8_t { f32, f16 };
MPSDataType mps_type(Precision p) { return p == Precision::f16 ? MPSDataTypeFloat16 : MPSDataTypeFloat32; }

std::string metal_error(NSError* error, const char* fallback) {
    const char* desc = error && error.localizedDescription ? error.localizedDescription.UTF8String : nullptr;
    return desc ? desc : fallback;
}

std::size_t checked_product(const std::vector<std::uint32_t>& dims) {
    std::size_t elements = 1;
    for (std::uint32_t dim : dims) {
        if (dim == 0 || elements > std::numeric_limits<std::size_t>::max() / dim) {
            throw std::runtime_error("invalid or overflowing RIFE tensor shape");
        }
        elements *= dim;
    }
    return elements;
}

MPSShape* mps_shape(const std::vector<std::uint32_t>& dims) {
    NSMutableArray<NSNumber*>* shape = [NSMutableArray arrayWithCapacity:dims.size()];
    for (std::uint32_t d : dims) [shape addObject:@(d)];
    return shape;
}

class BinaryReader final {
public:
    explicit BinaryReader(const std::filesystem::path& path) : stream_(path, std::ios::binary) {
        if (!stream_) throw std::runtime_error("cannot open converted RIFE weights file");
        stream_.seekg(0, std::ios::end);
        const auto len = stream_.tellg();
        if (len < 0 || static_cast<std::uint64_t>(len) > kMaxWeightsBytes) {
            throw std::runtime_error("converted RIFE weights file has an invalid size");
        }
        size_ = static_cast<std::uint64_t>(len);
        stream_.seekg(0, std::ios::beg);
    }
    std::uint8_t u8() { return read<std::uint8_t>(); }
    std::uint16_t u16() { return read<std::uint16_t>(); }
    std::uint32_t u32() { return read<std::uint32_t>(); }
    void bytes(void* out, std::size_t len) {
        if (len > size_ - offset_) throw std::runtime_error("truncated RIFE weights file");
        stream_.read(static_cast<char*>(out), static_cast<std::streamsize>(len));
        if (!stream_) throw std::runtime_error("cannot read converted RIFE weights file");
        offset_ += len;
    }
    [[nodiscard]] std::uint64_t remaining() const noexcept { return size_ - offset_; }
private:
    template <typename T>
    T read() {
        T value{};
        bytes(&value, sizeof(T));
        return value;
    }
    std::ifstream stream_;
    std::uint64_t size_{};
    std::uint64_t offset_{};
};

struct WeightTensor final {
    std::vector<std::uint32_t> dims;
    std::vector<float> values;
    __strong id<MTLBuffer> buffer_f32;
    __strong id<MTLBuffer> buffer_f16;
    std::map<std::pair<Precision, std::vector<std::uint32_t>>, __strong MPSGraphTensorData*> tensor_data;

    id<MTLBuffer> buffer(id<MTLDevice> device, Precision precision) {
        auto& buf = precision == Precision::f16 ? buffer_f16 : buffer_f32;
        if (buf != nil) return buf;
        if (precision == Precision::f32) {
            buf = [device newBufferWithBytes:values.data() length:values.size() * sizeof(float)
                                     options:MTLResourceStorageModeShared];
        } else {
            std::vector<__fp16> packed(values.size());
            std::transform(values.begin(), values.end(), packed.begin(),
                           [](float v) { return static_cast<__fp16>(v); });
            buf = [device newBufferWithBytes:packed.data() length:packed.size() * sizeof(__fp16)
                                     options:MTLResourceStorageModeShared];
        }
        if (buf == nil) throw std::runtime_error("Metal failed to allocate RIFE weights");
        return buf;
    }

    MPSGraphTensorData* graph_data(id<MTLDevice> device, Precision precision,
                                   const std::vector<std::uint32_t>& graph_dims) {
        const auto key = std::make_pair(precision, graph_dims);
        if (auto it = tensor_data.find(key); it != tensor_data.end()) return it->second;
        MPSGraphTensorData* data = [[MPSGraphTensorData alloc]
            initWithMTLBuffer:buffer(device, precision) shape:mps_shape(graph_dims) dataType:mps_type(precision)];
        if (data == nil) throw std::runtime_error("MPSGraph could not wrap a RIFE weight buffer");
        tensor_data.emplace(key, data);
        return data;
    }
};

using WeightMap = std::map<std::string, WeightTensor, std::less<>>;

WeightMap read_weights(const std::filesystem::path& path) {
    BinaryReader reader(path);
    std::array<std::uint8_t, kWeightsMagic.size()> magic{};
    reader.bytes(magic.data(), magic.size());
    if (magic != kWeightsMagic) throw std::runtime_error("RIFE weights file has an invalid FGRWGT1 header");
    const std::uint32_t tensor_count = reader.u32();
    if (tensor_count == 0 || tensor_count > kMaxWeightCount) {
        throw std::runtime_error("RIFE weights file has an invalid tensor count");
    }

    WeightMap result;
    for (std::uint32_t i = 0; i < tensor_count; ++i) {
        const std::uint16_t name_length = reader.u16();
        const std::uint8_t rank = reader.u8();
        const std::uint8_t dtype = reader.u8();
        if (name_length == 0 || name_length > 4096 || rank == 0 || rank > 8 || dtype != 1) {
            throw std::runtime_error("RIFE weights file contains an unsupported tensor record");
        }
        WeightTensor tensor;
        tensor.dims.reserve(rank);
        for (std::uint8_t axis = 0; axis < rank; ++axis) {
            const std::uint32_t dim = reader.u32();
            if (dim == 0 || dim > kMaxDimension) throw std::runtime_error("RIFE weights file contains an invalid tensor dimension");
            tensor.dims.push_back(dim);
        }
        std::string name(name_length, '\0');
        reader.bytes(name.data(), name.size());
        const std::size_t elements = checked_product(tensor.dims);
        if (elements > reader.remaining() / sizeof(float)) throw std::runtime_error("RIFE weights file contains a truncated tensor");
        tensor.values.resize(elements);
        reader.bytes(tensor.values.data(), elements * sizeof(float));
        if (std::any_of(tensor.values.begin(), tensor.values.end(), [](float v) { return !std::isfinite(v); })) {
            throw std::runtime_error("RIFE weights file contains a non-finite weight");
        }
        if (!result.emplace(std::move(name), std::move(tensor)).second) {
            throw std::runtime_error("RIFE weights file contains a duplicate tensor name");
        }
    }
    if (reader.remaining() != 0) throw std::runtime_error("RIFE weights file has trailing data");
    return result;
}

MPSGraphConvolution2DOpDescriptor* conv_desc(std::uint32_t stride, std::uint32_t padding) {
    return [MPSGraphConvolution2DOpDescriptor
        descriptorWithStrideInX:stride strideInY:stride dilationRateInX:1 dilationRateInY:1 groups:1
        paddingLeft:padding paddingRight:padding paddingTop:padding paddingBottom:padding
        paddingStyle:MPSGraphPaddingStyleExplicit
        dataLayout:MPSGraphTensorNamedDataLayoutNHWC
        weightsLayout:MPSGraphTensorNamedDataLayoutOIHW];
}

struct GraphProgram final {
    __strong MPSGraph* graph;
    __strong MPSGraphExecutable* executable;
    __strong MPSGraphTensor* input;
    __strong MPSGraphTensor* flow;
    __strong MPSGraphTensor* output;
    __strong NSMutableDictionary<MPSGraphTensor*, MPSGraphTensorData*>* static_feeds;
    __strong NSMutableDictionary<MPSGraphTensor*, MPSGraphShapedType*>* compile_feeds;
    std::vector<__strong MPSGraphTensorData*> feed_template;
    std::size_t input_slot{std::numeric_limits<std::size_t>::max()};
    std::size_t flow_slot{std::numeric_limits<std::size_t>::max()};
    std::vector<std::string>* required_weight_names{};
    WeightMap* weight_map{};
    id<MTLDevice> device;
    Precision precision{Precision::f32};

    MPSGraphTensor* add_placeholder(MPSShape* shape, NSString* name) {
        MPSGraphTensor* t = [graph placeholderWithShape:shape dataType:mps_type(precision) name:name];
        compile_feeds[t] = [[MPSGraphShapedType alloc] initWithShape:shape dataType:mps_type(precision)];
        return t;
    }

    MPSGraphTensor* add_weight(const std::string& name, const std::vector<std::uint32_t>& src_dims,
                               const std::vector<std::uint32_t>& graph_dims) {
        auto found = weight_map->find(name);
        if (found == weight_map->end()) throw std::runtime_error("missing RIFE weight: " + name);
        if (found->second.dims != src_dims) throw std::runtime_error("RIFE weight has unexpected dimensions: " + name);
        MPSGraphTensor* t = add_placeholder(mps_shape(graph_dims), [NSString stringWithUTF8String:name.c_str()]);
        static_feeds[t] = found->second.graph_data(device, precision, graph_dims);
        required_weight_names->push_back(name);
        return t;
    }

    MPSGraphTensor* conv2d(MPSGraphTensor* src, const std::string& prefix,
                           std::uint32_t in_ch, std::uint32_t out_ch, std::uint32_t stride) {
        auto* w = add_weight(prefix + ".weight", {out_ch, in_ch, 3, 3}, {out_ch, in_ch, 3, 3});
        auto* b = add_weight(prefix + ".bias", {out_ch}, {out_ch});
        auto* r = [graph convolution2DWithSourceTensor:src weightsTensor:w descriptor:conv_desc(stride, 1) name:nil];
        return [graph leakyReLUWithTensor:[graph additionWithPrimaryTensor:r secondaryTensor:b name:nil] alpha:0.2 name:nil];
    }

    MPSGraphTensor* conv_transpose(MPSGraphTensor* src, const std::string& prefix,
                                   std::uint32_t in_ch, std::uint32_t out_ch,
                                   std::uint32_t in_h, std::uint32_t in_w, bool with_relu = false) {
        auto* w = add_weight(prefix + ".weight", {in_ch, out_ch, 4, 4}, {in_ch, out_ch, 4, 4});
        auto* b = add_weight(prefix + ".bias", {out_ch}, {out_ch});
        auto* r = [graph convolutionTranspose2DWithSourceTensor:src weightsTensor:w
                    outputShape:@[@1, @(in_h * 2), @(in_w * 2), @(out_ch)] descriptor:conv_desc(2, 1) name:nil];
        r = [graph additionWithPrimaryTensor:r secondaryTensor:b name:nil];
        return with_relu ? [graph leakyReLUWithTensor:r alpha:0.2 name:nil] : r;
    }

    MPSGraphTensor* resconv(MPSGraphTensor* src, const std::string& prefix, std::uint32_t ch) {
        auto* w = add_weight(prefix + ".conv.weight", {ch, ch, 3, 3}, {ch, ch, 3, 3});
        auto* b = add_weight(prefix + ".conv.bias", {ch}, {ch});
        auto* beta = add_weight(prefix + ".beta", {1, ch, 1, 1}, {1, 1, 1, ch});
        auto* c = [graph convolution2DWithSourceTensor:src weightsTensor:w descriptor:conv_desc(1, 1) name:nil];
        c = [graph additionWithPrimaryTensor:c secondaryTensor:b name:nil];
        c = [graph multiplicationWithPrimaryTensor:c secondaryTensor:beta name:nil];
        c = [graph additionWithPrimaryTensor:c secondaryTensor:src name:nil];
        return [graph leakyReLUWithTensor:c alpha:0.2 name:nil];
    }

    MPSGraphTensor* resize(MPSGraphTensor* src, std::uint32_t h, std::uint32_t w) {
        return [graph resizeTensor:src size:@[@(h), @(w)] mode:MPSGraphResizeBilinear
                      centerResult:YES alignCorners:NO layout:MPSGraphTensorNamedDataLayoutNHWC name:nil];
    }
};

GraphProgram init_program(WeightMap& weights, std::vector<std::string>& required,
                          id<MTLDevice> device, Precision precision) {
    GraphProgram p;
    p.graph = [MPSGraph new];
    p.static_feeds = [NSMutableDictionary new];
    p.compile_feeds = [NSMutableDictionary new];
    p.required_weight_names = &required;
    p.weight_map = &weights;
    p.device = device;
    p.precision = precision;
    return p;
}

GraphProgram make_head_program(WeightMap& weights, std::vector<std::string>& required,
                               id<MTLDevice> device, Precision precision,
                               std::uint32_t width, std::uint32_t height) {
    auto p = init_program(weights, required, device, precision);
    p.input = p.add_placeholder(@[@1, @(height), @(width), @3], @"head.input");
    auto* x = p.conv2d(p.input, "encode.cnn0", 3, 16, 2);
    x = p.conv2d(x, "encode.cnn1", 16, 16, 1);
    x = p.conv2d(x, "encode.cnn2", 16, 16, 1);
    p.output = p.conv_transpose(x, "encode.cnn3", 16, 4, height / 2, width / 2);
    return p;
}

GraphProgram make_block_program(WeightMap& weights, std::vector<std::string>& required,
                                id<MTLDevice> device, Precision precision,
                                std::uint32_t width, std::uint32_t height,
                                std::uint32_t block_index, std::uint32_t scale) {
    constexpr std::array<std::uint32_t, 5> kChannels{192, 128, 96, 64, 32};
    constexpr std::array<std::uint32_t, 5> kBlockInputs{15, 24, 24, 24, 24};
    auto p = init_program(weights, required, device, precision);
    const std::uint32_t in_ch = kBlockInputs[block_index];
    const bool has_flow = block_index != 0;
    const auto dtype = mps_type(precision);

    p.input = p.add_placeholder(@[@1, @(height), @(width), @(in_ch)], @"ifblock.input");
    MPSGraphTensor* scaled_x = scale == 1 ? p.input : p.resize(p.input, height / scale, width / scale);
    MPSGraphTensor* block_input = scaled_x;
    if (has_flow) {
        p.flow = p.add_placeholder(@[@1, @(height), @(width), @13], @"ifblock.flow");
        auto* prev_flow = [p.graph sliceTensor:p.flow dimension:3 start:0 length:4 name:nil];
        if (scale != 1) {
            prev_flow = p.resize(prev_flow, height / scale, width / scale);
            auto* s = [p.graph constantWithScalar:(1.0 / double(scale)) dataType:dtype];
            prev_flow = [p.graph multiplicationWithPrimaryTensor:prev_flow secondaryTensor:s name:nil];
        }
        block_input = [p.graph concatTensors:@[scaled_x, prev_flow] dimension:3 name:nil];
    }

    const std::string prefix = "block" + std::to_string(block_index);
    const std::uint32_t ch = kChannels[block_index];
    auto* feat = p.conv2d(block_input, prefix + ".conv0.0.0", in_ch + (has_flow ? 4U : 0U), ch / 2, 2);
    feat = p.conv2d(feat, prefix + ".conv0.1.0", ch / 2, ch, 2);
    for (std::uint32_t l = 0; l < 8; ++l) feat = p.resconv(feat, prefix + ".convblock." + std::to_string(l), ch);

    const std::uint32_t conv_h = height / scale / 4, conv_w = width / scale / 4;
    auto* shuffled = p.conv_transpose(feat, prefix + ".lastconv.0", ch, 52, conv_h, conv_w);
    shuffled = [p.graph reshapeTensor:shuffled withShape:@[@1, @(conv_h * 2), @(conv_w * 2), @13, @2, @2] name:nil];
    shuffled = [p.graph transposeTensor:shuffled permutation:@[@0, @1, @4, @2, @5, @3] name:nil];
    shuffled = [p.graph reshapeTensor:shuffled withShape:@[@1, @(height / scale), @(width / scale), @13] name:nil];
    auto* full_res = scale == 1 ? shuffled : p.resize(shuffled, height, width);

    auto* flow_delta = [p.graph sliceTensor:full_res dimension:3 start:0 length:4 name:nil];
    if (scale != 1) {
        auto* s = [p.graph constantWithScalar:double(scale) dataType:dtype];
        flow_delta = [p.graph multiplicationWithPrimaryTensor:flow_delta secondaryTensor:s name:nil];
    }
    if (has_flow) {
        auto* prev_flow = [p.graph sliceTensor:p.flow dimension:3 start:0 length:4 name:nil];
        flow_delta = [p.graph additionWithPrimaryTensor:prev_flow secondaryTensor:flow_delta name:nil];
    }
    auto* mask = [p.graph sliceTensor:full_res dimension:3 start:4 length:1 name:nil];
    auto* f_out = [p.graph sliceTensor:full_res dimension:3 start:5 length:8 name:nil];
    p.output = [p.graph concatTensors:@[flow_delta, mask, f_out] dimension:3 name:@"ifblock.output"];
    return p;
}

void compile_program(GraphProgram& p, MPSGraphDevice* graph_device) {
    p.executable = [p.graph compileWithDevice:graph_device feeds:p.compile_feeds
                                targetTensors:@[p.output] targetOperations:nil compilationDescriptor:nil];
    if (p.executable == nil) throw std::runtime_error("MPSGraph failed to compile a RIFE graph");
    p.feed_template.reserve(p.executable.feedTensors.count);
    for (MPSGraphTensor* tensor in p.executable.feedTensors) {
        if (tensor == p.input) {
            p.input_slot = p.feed_template.size();
            p.feed_template.push_back(nil);
        } else if (tensor == p.flow) {
            p.flow_slot = p.feed_template.size();
            p.feed_template.push_back(nil);
        } else {
            MPSGraphTensorData* data = p.static_feeds[tensor];
            if (data == nil) throw std::runtime_error("RIFE graph has an unbound weight input");
            p.feed_template.push_back(data);
        }
    }
}

struct InferencePlan final {
    GraphProgram head;
    std::array<GraphProgram, 5> blocks;
    std::uint32_t model_width{};
    std::uint32_t model_height{};
    Precision precision{Precision::f32};
    RifeMode mode{RifeMode::quality};
    std::vector<std::string> required_weight_names;
};

struct PlanKey final {
    std::uint32_t model_width{};
    std::uint32_t model_height{};
    RifeMode mode{};
    Precision precision{};
    auto operator<=>(const PlanKey&) const noexcept = default;
};

struct ScratchSet final {
    __strong id<MTLBuffer> previous_pixels, current_pixels, previous_features, current_features, pack_buffer;
    std::array<__strong id<MTLBuffer>, 2> network_buffers;
    __strong MPSGraphTensorData* previous_data;
    __strong MPSGraphTensorData* current_data;
    __strong MPSGraphTensorData* previous_features_data;
    __strong MPSGraphTensorData* current_features_data;
    __strong MPSGraphTensorData* initial_input_data;
    __strong MPSGraphTensorData* recurrent_input_data;
    std::array<__strong MPSGraphTensorData*, 2> network_data;
    std::size_t size_bytes{};
    bool in_use{};
};

struct PipelineSet final {
    __strong id<MTLComputePipelineState> preprocess, initial_pack, warp_pack, warp_and_postprocess;
};

id<MTLComputePipelineState> make_pipeline(id<MTLDevice> device, id<MTLLibrary> library, const std::string& name) {
    NSError* error = nil;
    id<MTLFunction> fn = [library newFunctionWithName:[NSString stringWithUTF8String:name.c_str()]];
    if (fn == nil) throw std::runtime_error("Metal library is missing RIFE kernel " + name);
    id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&error];
    if (pso == nil) throw std::runtime_error(metal_error(error, "could not create RIFE Metal pipeline"));
    return pso;
}

PipelineSet make_pipelines(id<MTLDevice> device, id<MTLLibrary> library, Precision precision) {
    const std::string suffix = precision == Precision::f16 ? "f16" : "f32";
    return {
        make_pipeline(device, library, "rife_preprocess_" + suffix),
        make_pipeline(device, library, "rife_pack_initial_" + suffix),
        make_pipeline(device, library, "rife_warp_pack_" + suffix),
        make_pipeline(device, library, "rife_warp_and_postprocess_" + suffix),
    };
}

std::uint32_t align_up(std::uint32_t value, std::uint32_t alignment) {
    if (value > std::numeric_limits<std::uint32_t>::max() - alignment + 1) {
        throw std::runtime_error("RIFE padded resolution overflows");
    }
    return (value + alignment - 1) / alignment * alignment;
}

std::size_t scratch_set_size_bytes(std::uint32_t width, std::uint32_t height, Precision precision) {
    const std::size_t elem_size = precision == Precision::f16 ? sizeof(__fp16) : sizeof(float);
    if (width == 0 || height == 0 || static_cast<std::size_t>(width) > std::numeric_limits<std::size_t>::max() / height) {
        throw std::runtime_error("invalid or overflowing RIFE scratch resolution");
    }
    const std::size_t pixels = static_cast<std::size_t>(width) * height;
    if (pixels > std::numeric_limits<std::size_t>::max() / kScratchScalarsPerPixel / elem_size) {
        throw std::runtime_error("RIFE scratch buffer size overflow");
    }
    return pixels * kScratchScalarsPerPixel * elem_size;
}

void encode_graph(const GraphProgram& p, MPSCommandBuffer* cb, MPSGraphTensorData* input,
                  MPSGraphTensorData* output, MPSGraphTensorData* flow = nil) {
    NSMutableArray<MPSGraphTensorData*>* inputs = [NSMutableArray arrayWithCapacity:p.feed_template.size()];
    for (std::size_t i = 0; i < p.feed_template.size(); ++i) {
        if (i == p.input_slot) {
            [inputs addObject:input];
        } else if (i == p.flow_slot) {
            if (flow == nil) throw std::runtime_error("RIFE graph is missing its flow input");
            [inputs addObject:flow];
        } else {
            [inputs addObject:p.feed_template[i]];
        }
    }
    [p.executable encodeToCommandBuffer:cb inputsArray:inputs resultsArray:@[output] executionDescriptor:nil];
}

void dispatch_2d(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pso,
                 std::uint32_t width, std::uint32_t height) {
    [enc setComputePipelineState:pso];
    const NSUInteger tw = std::max<NSUInteger>(1, std::min<NSUInteger>(pso.threadExecutionWidth, width));
    const NSUInteger th = std::max<NSUInteger>(1, std::min<NSUInteger>(8, pso.maxTotalThreadsPerThreadgroup / tw));
    [enc dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}

template <typename Fn>
void encode_compute(MPSCommandBuffer* cb, const char* label, Fn&& fn) {
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (enc == nil) throw std::runtime_error(std::string("Metal could not create ") + label);
    fn(enc);
    [enc endEncoding];
}

struct ScratchLease final {
    std::shared_ptr<MetalRifeModel::Impl> model;
    std::shared_ptr<ScratchSet> scratch;
    ~ScratchLease();
};

} // namespace

struct MetalRifeInvocation::Impl final {
    std::shared_ptr<const void> plan;
    std::unique_ptr<ScratchLease> scratch_lease;
};

struct MetalRifeModel::Impl final {
    __strong id<MTLDevice> device;
    __strong id<MTLLibrary> kernel_library;
    __strong MPSGraphDevice* graph_device;
    WeightMap weights;
    std::map<PlanKey, std::shared_ptr<InferencePlan>> plans;
    std::deque<PlanKey> plan_order;
    std::map<PlanKey, std::vector<std::shared_ptr<ScratchSet>>> scratch_sets;
    std::map<Precision, PipelineSet> pipelines;
    std::mutex mutex;
    std::condition_variable scratch_available;
};

namespace {

ScratchLease::~ScratchLease() {
    if (model && scratch) {
        std::lock_guard lock(model->mutex);
        scratch->in_use = false;
        model->scratch_available.notify_all();
    }
}

std::shared_ptr<InferencePlan> make_plan(MetalRifeModel::Impl& model, const PlanKey& key) {
    auto plan = std::make_shared<InferencePlan>();
    plan->model_width = key.model_width;
    plan->model_height = key.model_height;
    plan->precision = key.precision;
    plan->mode = key.mode;
    plan->head = make_head_program(model.weights, plan->required_weight_names, model.device,
                                   key.precision, key.model_width, key.model_height);
    constexpr std::array<std::uint32_t, 5> scales{16, 8, 4, 2, 1};
    for (std::uint32_t b = 0; b < 5; ++b) {
        plan->blocks[b] = make_block_program(model.weights, plan->required_weight_names, model.device,
                                             key.precision, key.model_width, key.model_height, b, scales[b]);
    }
    compile_program(plan->head, model.graph_device);
    for (auto& block : plan->blocks) compile_program(block, model.graph_device);

    std::set<std::string> required(plan->required_weight_names.begin(), plan->required_weight_names.end());
    if (required.size() != model.weights.size()) {
        throw std::runtime_error("RIFE checkpoint tensor set does not match the v4.26 inference architecture");
    }
    return plan;
}

std::shared_ptr<ScratchSet> make_scratch_set(id<MTLDevice> device, const InferencePlan& plan) {
    const std::size_t pixels = static_cast<std::size_t>(plan.model_width) * plan.model_height;
    const std::size_t elem_size = plan.precision == Precision::f16 ? sizeof(__fp16) : sizeof(float);
    auto make_buf = [&](std::size_t ch) {
        id<MTLBuffer> b = [device newBufferWithLength:pixels * ch * elem_size options:MTLResourceStorageModePrivate];
        if (b == nil) throw std::runtime_error("Metal failed to allocate RIFE inference scratch memory");
        return b;
    };
    auto make_td = [&](id<MTLBuffer> buf, std::uint32_t ch) {
        MPSGraphTensorData* td = [[MPSGraphTensorData alloc] initWithMTLBuffer:buf
            shape:@[@1, @(plan.model_height), @(plan.model_width), @(ch)] dataType:mps_type(plan.precision)];
        if (td == nil) throw std::runtime_error("MPSGraph could not wrap a RIFE scratch buffer");
        return td;
    };
    auto s = std::make_shared<ScratchSet>();
    s->size_bytes = scratch_set_size_bytes(plan.model_width, plan.model_height, plan.precision);
    s->previous_pixels = make_buf(3);
    s->current_pixels = make_buf(3);
    s->previous_features = make_buf(4);
    s->current_features = make_buf(4);
    s->pack_buffer = make_buf(24);
    s->network_buffers = {make_buf(kModelChannels), make_buf(kModelChannels)};
    s->previous_data = make_td(s->previous_pixels, 3);
    s->current_data = make_td(s->current_pixels, 3);
    s->previous_features_data = make_td(s->previous_features, 4);
    s->current_features_data = make_td(s->current_features, 4);
    s->initial_input_data = make_td(s->pack_buffer, 15);
    s->recurrent_input_data = make_td(s->pack_buffer, 24);
    for (std::size_t i = 0; i < 2; ++i) s->network_data[i] = make_td(s->network_buffers[i], kModelChannels);
    return s;
}

std::unique_ptr<ScratchLease> acquire_scratch(const std::shared_ptr<MetalRifeModel::Impl>& model,
    const InferencePlan& plan, const PlanKey& key, std::size_t requested_bytes) {
    std::unique_lock lock(model->mutex);
    auto find_available = [&]() -> std::shared_ptr<ScratchSet> {
        if (auto it = model->scratch_sets.find(key); it != model->scratch_sets.end()) {
            for (const auto& s : it->second) if (!s->in_use) return s;
        }
        return {};
    };
    std::shared_ptr<ScratchSet> scratch = find_available();
    while (!scratch) {
        std::size_t count = 0, bytes = 0;
        for (const auto& [k, sets] : model->scratch_sets) {
            (void)k;
            count += sets.size();
            for (const auto& s : sets) bytes += s->size_bytes;
        }
        if (count < kMaxCachedScratchSets && bytes <= kMaxCachedScratchBytes - requested_bytes) {
            scratch = make_scratch_set(model->device, plan);
            model->scratch_sets[key].push_back(scratch);
            break;
        }
        bool evicted = false;
        for (auto it = model->scratch_sets.begin(); it != model->scratch_sets.end(); ++it) {
            if (it->first == key) continue;
            auto idle = std::find_if(it->second.begin(), it->second.end(), [](const auto& s) { return !s->in_use; });
            if (idle != it->second.end()) {
                it->second.erase(idle);
                if (it->second.empty()) model->scratch_sets.erase(it);
                evicted = true;
                break;
            }
        }
        if (evicted) continue;
        model->scratch_available.wait(lock);
        scratch = find_available();
    }
    scratch->in_use = true;
    auto lease = std::make_unique<ScratchLease>();
    lease->model = model;
    lease->scratch = std::move(scratch);
    return lease;
}

} // namespace

MetalRifeInvocation::MetalRifeInvocation() = default;
MetalRifeInvocation::~MetalRifeInvocation() = default;
MetalRifeInvocation::MetalRifeInvocation(MetalRifeInvocation&&) noexcept = default;
MetalRifeInvocation& MetalRifeInvocation::operator=(MetalRifeInvocation&&) noexcept = default;

MetalRifeModel::MetalRifeModel() : impl_(std::make_shared<Impl>()) {}
MetalRifeModel::~MetalRifeModel() = default;

std::shared_ptr<MetalRifeModel> MetalRifeModel::load(
    id<MTLDevice> device, id<MTLLibrary> kernel_library,
    const std::filesystem::path& weights_path, std::string& error) {
    try {
        if (device == nil || kernel_library == nil) {
            throw std::runtime_error("Metal device and RIFE kernel library are required");
        }
        auto model = std::shared_ptr<MetalRifeModel>(new MetalRifeModel());
        model->impl_->device = device;
        model->impl_->kernel_library = kernel_library;
        model->impl_->graph_device = [MPSGraphDevice deviceWithMTLDevice:device];
        if (model->impl_->graph_device == nil) {
            throw std::runtime_error("MPSGraph could not create a Metal graph device");
        }
        model->impl_->weights = read_weights(weights_path);
        error.clear();
        return model;
    } catch (const std::exception& e) {
        error = e.what();
    } catch (...) {
        error = "unknown error loading RIFE model";
    }
    return {};
}

Result<void> MetalRifeModel::validate_dimensions(std::uint32_t width, std::uint32_t height, RifeMode mode) {
    if (width == 0 || height == 0 || width > kMaxDimension || height > kMaxDimension) {
        return std::unexpected(Error{ErrorCode::unsupported_format,
            "RIFE requires matching, non-empty texture dimensions within the supported limit"});
    }
    const Precision precision = mode == RifeMode::balanced ? Precision::f16 : Precision::f32;
    const auto bytes = scratch_set_size_bytes(align_up(width, kPadMultiple), align_up(height, kPadMultiple), precision);
    if (bytes > kMaxScratchSetBytes) {
        return std::unexpected(Error{ErrorCode::allocation_failure,
            "RIFE padded resolution requires " + std::to_string(bytes / (1024ULL * 1024ULL)) +
            " MiB of scratch buffers, above the 1280 MiB per-request limit"});
    }
    return {};
}

MPSCommandBuffer* MetalRifeModel::encode(
    id<MTLCommandBuffer> command_buffer, id<MTLTexture> previous,
    id<MTLTexture> current, id<MTLTexture> output, float interpolation,
    RifeMode mode, bool input_is_linear, bool output_is_linear,
    std::shared_ptr<MetalRifeInvocation>& retained, std::string& error) {
    retained.reset();
    MPSCommandBuffer* graph_cb = nil;
    try {
        if (command_buffer == nil || previous == nil || current == nil || output == nil) {
            throw std::runtime_error("RIFE encode requires a command buffer and three textures");
        }
        const auto w = static_cast<std::uint32_t>(previous.width);
        const auto h = static_cast<std::uint32_t>(previous.height);
        if (previous.width != current.width || previous.height != current.height ||
            output.width != previous.width || output.height != previous.height) {
            throw std::runtime_error("RIFE requires matching, non-empty texture dimensions");
        }
        if (!std::isfinite(interpolation) || interpolation < 0.0F || interpolation > 1.0F) {
            throw std::runtime_error("RIFE interpolation fraction must be finite and in [0, 1]");
        }
        if (auto v = validate_dimensions(w, h, mode); !v) throw std::runtime_error(v.error().message);

        const Precision precision = mode == RifeMode::balanced ? Precision::f16 : Precision::f32;
        const std::uint32_t mw = align_up(w, kPadMultiple), mh = align_up(h, kPadMultiple);
        const PlanKey key{mw, mh, mode, precision};

        std::shared_ptr<InferencePlan> plan;
        const PipelineSet* gpu_pipelines = nullptr;
        {
            std::lock_guard lock(impl_->mutex);
            if (auto pit = impl_->pipelines.find(precision); pit != impl_->pipelines.end()) {
                gpu_pipelines = &pit->second;
            } else {
                gpu_pipelines = &impl_->pipelines.emplace(precision,
                    make_pipelines(impl_->device, impl_->kernel_library, precision)).first->second;
            }
            if (auto it = impl_->plans.find(key); it != impl_->plans.end()) {
                plan = it->second;
            } else {
                plan = make_plan(*impl_, key);
                if (impl_->plans.size() >= kMaxCachedPlans) {
                    const PlanKey evicted = impl_->plan_order.front();
                    impl_->plans.erase(evicted);
                    if (auto sit = impl_->scratch_sets.find(evicted); sit != impl_->scratch_sets.end()) {
                        std::erase_if(sit->second, [](const auto& s) { return !s->in_use; });
                        if (sit->second.empty()) impl_->scratch_sets.erase(sit);
                    }
                    impl_->plan_order.pop_front();
                }
                impl_->plans.emplace(key, plan);
                impl_->plan_order.push_back(key);
            }
        }

        auto scratch_lease = acquire_scratch(impl_, *plan, key, scratch_set_size_bytes(mw, mh, precision));
        ScratchSet& scratch = *scratch_lease->scratch;
        graph_cb = [MPSCommandBuffer commandBufferWithCommandBuffer:command_buffer];
        if (graph_cb == nil) throw std::runtime_error("MPS could not wrap the RIFE command buffer");

        auto invocation = std::make_shared<MetalRifeInvocation>();
        invocation->impl_ = std::make_unique<MetalRifeInvocation::Impl>();
        invocation->impl_->plan = plan;
        invocation->impl_->scratch_lease = std::move(scratch_lease);
        retained = invocation;

        encode_compute(graph_cb, "the RIFE preprocessing encoder", [&](id<MTLComputeCommandEncoder> enc) {
            const PreprocessParameters params{w, h, mw, mh, w, h, input_is_linear ? 1U : 0U};
            [enc setBytes:&params length:sizeof(params) atIndex:1];
            [enc setTexture:previous atIndex:0];
            [enc setBuffer:scratch.previous_pixels offset:0 atIndex:0];
            dispatch_2d(enc, gpu_pipelines->preprocess, mw, mh);
            [enc setTexture:current atIndex:0];
            [enc setBuffer:scratch.current_pixels offset:0 atIndex:0];
            dispatch_2d(enc, gpu_pipelines->preprocess, mw, mh);
        });

        encode_graph(plan->head, graph_cb, scratch.previous_data, scratch.previous_features_data);
        encode_graph(plan->head, graph_cb, scratch.current_data, scratch.current_features_data);

        const PackParameters pack_params{mw, mh, interpolation};
        encode_compute(graph_cb, "the RIFE input packing encoder", [&](id<MTLComputeCommandEncoder> enc) {
            [enc setBuffer:scratch.previous_pixels offset:0 atIndex:0];
            [enc setBuffer:scratch.current_pixels offset:0 atIndex:1];
            [enc setBuffer:scratch.previous_features offset:0 atIndex:2];
            [enc setBuffer:scratch.current_features offset:0 atIndex:3];
            [enc setBuffer:scratch.pack_buffer offset:0 atIndex:4];
            [enc setBytes:&pack_params length:sizeof(pack_params) atIndex:5];
            dispatch_2d(enc, gpu_pipelines->initial_pack, mw, mh);
        });
        encode_graph(plan->blocks[0], graph_cb, scratch.initial_input_data, scratch.network_data[0]);

        for (std::uint32_t b = 1; b < 5; ++b) {
            const std::uint32_t prev_slot = (b - 1) & 1U, out_slot = b & 1U;
            encode_compute(graph_cb, "the RIFE recurrent packing encoder", [&](id<MTLComputeCommandEncoder> enc) {
                [enc setBuffer:scratch.previous_pixels offset:0 atIndex:0];
                [enc setBuffer:scratch.current_pixels offset:0 atIndex:1];
                [enc setBuffer:scratch.previous_features offset:0 atIndex:2];
                [enc setBuffer:scratch.current_features offset:0 atIndex:3];
                [enc setBuffer:scratch.network_buffers[prev_slot] offset:0 atIndex:4];
                [enc setBuffer:scratch.pack_buffer offset:0 atIndex:5];
                [enc setBytes:&pack_params length:sizeof(pack_params) atIndex:6];
                dispatch_2d(enc, gpu_pipelines->warp_pack, mw, mh);
            });
            encode_graph(plan->blocks[b], graph_cb, scratch.recurrent_input_data,
                         scratch.network_data[out_slot], scratch.network_data[prev_slot]);
        }

        encode_compute(graph_cb, "the RIFE output encoder", [&](id<MTLComputeCommandEncoder> enc) {
            const FinishParameters finish_params{w, h, mw, mh, interpolation, output_is_linear ? 1U : 0U};
            [enc setTexture:previous atIndex:0];
            [enc setTexture:current atIndex:1];
            [enc setTexture:output atIndex:2];
            [enc setBuffer:scratch.previous_pixels offset:0 atIndex:0];
            [enc setBuffer:scratch.current_pixels offset:0 atIndex:1];
            [enc setBuffer:scratch.network_buffers[0] offset:0 atIndex:2];
            [enc setBytes:&finish_params length:sizeof(finish_params) atIndex:3];
            dispatch_2d(enc, gpu_pipelines->warp_and_postprocess, w, h);
        });

        error.clear();
        return graph_cb;
    } catch (const std::exception& e) {
        error = e.what();
    } catch (...) {
        error = "unknown error encoding RIFE inference";
    }
    return retained ? graph_cb : nil;
}

} // namespace framegen::metal::detail
