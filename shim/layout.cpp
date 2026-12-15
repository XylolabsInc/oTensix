// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt_internal.hpp"

#include <algorithm>
#include <array>
#include <limits>
#include <vector>

#include <tt-metalium/tensor/spec/tensor_spec.hpp>
#include <ttnn/operations/copy/typecast/typecast.hpp>
#include <ttnn/operations/core/core.hpp>
#include <ttnn/operations/data_movement/concat/concat.hpp>
#include <ttnn/operations/data_movement/copy/copy.hpp>
#include <ttnn/operations/data_movement/sharded/interleaved_to_sharded/interleaved_to_sharded.hpp>
#include <ttnn/operations/data_movement/sharded/sharded_to_interleaved/sharded_to_interleaved.hpp>
#include <ttnn/operations/data_movement/slice/slice.hpp>
#include <ttnn/operations/data_movement/transpose/transpose.hpp>

namespace metal = tt::tt_metal;

namespace {

ttsl::Span<const uint32_t> dimensions(otx_dims dims) {
    otx::require(dims.rank >= 1 && dims.rank <= 4, "rank must be between 1 and 4");
    otx::require(dims.dims != nullptr, "dimension pointer is null");
    return {dims.dims, dims.rank};
}

const ttnn::MemoryConfig& interleaved_memory(otx_memory_kind kind) {
    switch (kind) {
        case OTX_DRAM_INTERLEAVED: return ttnn::DRAM_MEMORY_CONFIG;
        case OTX_L1_INTERLEAVED: return ttnn::L1_MEMORY_CONFIG;
        default: throw std::invalid_argument("expected interleaved DRAM or L1 memory");
    }
}

metal::DataType data_type(otx_dtype dtype) {
    switch (dtype) {
        case OTX_FLOAT32: return metal::DataType::FLOAT32;
        case OTX_BF16: return metal::DataType::BFLOAT16;
        case OTX_BFP8_B: return metal::DataType::BFLOAT8_B;
        case OTX_BFP4_B: return metal::DataType::BFLOAT4_B;
        case OTX_UINT32: return metal::DataType::UINT32;
        case OTX_INT32: return metal::DataType::INT32;
        default: throw std::invalid_argument("unsupported data type");
    }
}

template <typename F>
int32_t apply(const char* name, const otx_tensor* input, otx_tensor** out, F&& operation) noexcept {
    return otx::call(name, [&] {
        auto& result = otx::output_handle(out);
        otx::require(input != nullptr, "tensor handle is null");
        result = otx::own_tensor(input->owner, operation(input->value));
    });
}

template <typename T>
int32_t upload_integer(
    const char* name, otx_dev* device, const T* data, size_t count,
    otx_dims shape, metal::DataType dtype, otx_tensor** out) noexcept {
    return otx::call(name, [&] {
        auto& result = otx::output_handle(out);
        otx::require(device != nullptr, "device handle is null");
        const auto dims = dimensions(shape);
        size_t volume = 0;
        if (std::ranges::find(dims, 0u) == dims.end()) {
            volume = 1;
            for (uint32_t dim : dims) {
                otx::require(volume <= std::numeric_limits<size_t>::max() / sizeof(T) / dim, "tensor shape is too large");
                volume *= dim;
            }
        }
        otx::require(count == volume, "host element count does not match the shape");
        otx::require(data != nullptr || count == 0, "host data pointer is null");
        const metal::TensorSpec spec(
            metal::Shape(dims), metal::TensorLayout(dtype, metal::Layout::ROW_MAJOR, ttnn::DRAM_MEMORY_CONFIG));
        result = otx::own_tensor(*device, ttnn::Tensor::from_span<T>({data, count}, spec, device->device.get()));
    });
}

}  // namespace

namespace otx {

ttnn::MemoryConfig memory_config(otx_memory_config memory) {
    if (memory.kind != OTX_L1_HEIGHT_SHARDED) {
        return interleaved_memory(memory.kind);
    }
    require(memory.ranges != nullptr && memory.range_count > 0, "height sharding requires core ranges");
    require(memory.shard_height > 0 && memory.shard_width > 0, "shard dimensions must be nonzero");
    std::vector<metal::CoreRange> ranges;
    ranges.reserve(memory.range_count);
    for (size_t i = 0; i < memory.range_count; ++i) {
        const auto& range = memory.ranges[i];
        ranges.emplace_back(metal::CoreCoord{range.start_x, range.start_y}, metal::CoreCoord{range.end_x, range.end_y});
    }
    return ttnn::MemoryConfig{
        metal::TensorMemoryLayout::HEIGHT_SHARDED, metal::BufferType::L1,
        metal::ShardSpec{metal::CoreRangeSet(std::move(ranges)), {memory.shard_height, memory.shard_width}}};
}

}  // namespace otx

int32_t otx_from_host_int32(otx_dev* device, const int32_t* data, size_t count, otx_dims shape, otx_tensor** out) {
    return upload_integer("otx_from_host_int32", device, data, count, shape, metal::DataType::INT32, out);
}

int32_t otx_from_host_uint32(otx_dev* device, const uint32_t* data, size_t count, otx_dims shape, otx_tensor** out) {
    return upload_integer("otx_from_host_uint32", device, data, count, shape, metal::DataType::UINT32, out);
}

int32_t otx_to_host_int32(const otx_tensor* tensor, int32_t* data, size_t capacity, size_t* count) {
    return otx::call("otx_to_host_int32", [&] {
        otx::require(tensor != nullptr, "tensor handle is null");
        otx::require(count != nullptr, "element count pointer is null");
        otx::require(tensor->value.dtype() == metal::DataType::INT32, "INT32 tensor required");
        const auto size = tensor->value.logical_volume();
        if (data != nullptr) {
            otx::require(capacity >= size, "host output buffer is too small");
            std::ranges::copy(tensor->value.to_vector<int32_t>(), data);
        } else {
            otx::require(capacity == 0, "host output pointer is null");
        }
        *count = size;
    });
}

int32_t otx_reshape(const otx_tensor* input, otx_dims logical, otx_dims padded, otx_tensor** out) {
    return apply("otx_reshape", input, out, [&](const ttnn::Tensor& source) {
        const ttnn::Shape shape(dimensions(logical));
        if (padded.rank == 0 && padded.dims == nullptr) {
            return ttnn::reshape(source, shape);
        }
        otx::require(logical.rank == padded.rank, "logical and padded ranks must match");
        return ttnn::reshape(source, shape, ttnn::Shape(dimensions(padded)));
    });
}

int32_t otx_slice(const otx_tensor* input, otx_dims begins, otx_dims ends, otx_tensor** out) {
    return apply("otx_slice", input, out, [&](const ttnn::Tensor& source) {
        const auto rank = source.logical_shape().rank();
        otx::require(begins.rank == rank && ends.rank == rank, "slice index ranks must match the input rank");
        constexpr std::array<uint32_t, 4> step{1, 1, 1, 1};
        return ttnn::slice<uint32_t>(source, dimensions(begins), dimensions(ends), {step.data(), rank});
    });
}

int32_t otx_concat(const otx_tensor* const* inputs, size_t count, int32_t dim, otx_tensor** out) {
    return otx::call("otx_concat", [&] {
        auto& result = otx::output_handle(out);
        otx::require(inputs != nullptr && count > 0 && inputs[0] != nullptr, "at least one input tensor is required");
        auto& device = inputs[0]->owner;
        std::vector<ttnn::Tensor> values;
        values.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            otx::require(inputs[i] != nullptr, "tensor handle is null");
            otx::require(&inputs[i]->owner == &device, "tensor inputs must be on the same device");
            values.push_back(inputs[i]->value);
        }
        result = otx::own_tensor(device, ttnn::concat(values, dim));
    });
}

int32_t otx_transpose(const otx_tensor* input, int32_t dim1, int32_t dim2, otx_tensor** out) {
    return apply("otx_transpose", input, out, [&](const ttnn::Tensor& source) {
        return ttnn::transpose(source, dim1, dim2);
    });
}

int32_t otx_unsqueeze_to_4d(const otx_tensor* input, otx_tensor** out) {
    return apply("otx_unsqueeze_to_4d", input, out, ttnn::unsqueeze_to_4D);
}

int32_t otx_to_layout(const otx_tensor* input, otx_layout layout, otx_tensor** out) {
    return apply("otx_to_layout", input, out, [&](const ttnn::Tensor& source) {
        return ttnn::to_layout(source, otx::layout(layout));
    });
}

int32_t otx_to_memory_config(const otx_tensor* input, otx_memory_config memory, otx_tensor** out) {
    return apply("otx_to_memory_config", input, out, [&](const ttnn::Tensor& source) {
        return ttnn::to_memory_config(source, otx::memory_config(memory));
    });
}

int32_t otx_typecast(const otx_tensor* input, otx_dtype dtype, otx_tensor** out) {
    return apply("otx_typecast", input, out, [&](const ttnn::Tensor& source) {
        return ttnn::typecast(source, data_type(dtype));
    });
}

int32_t otx_copy(const otx_tensor* source, otx_tensor* destination) {
    return otx::call("otx_copy", [&] {
        otx::require(source != nullptr && destination != nullptr, "tensor handle is null");
        otx::require(&source->owner == &destination->owner, "tensor inputs must be on the same device");
        ttnn::copy(source->value, destination->value);
    });
}

int32_t otx_interleaved_to_sharded(const otx_tensor* input, otx_memory_config memory, otx_tensor** out) {
    return apply("otx_interleaved_to_sharded", input, out, [&](const ttnn::Tensor& source) {
        otx::require(memory.kind == OTX_L1_HEIGHT_SHARDED, "destination must be height sharded");
        return ttnn::interleaved_to_sharded(source, otx::memory_config(memory));
    });
}

int32_t otx_sharded_to_interleaved(const otx_tensor* input, otx_memory_kind memory, otx_tensor** out) {
    return apply("otx_sharded_to_interleaved", input, out, [&](const ttnn::Tensor& source) {
        return ttnn::sharded_to_interleaved(source, interleaved_memory(memory));
    });
}
