// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

#include "otensix_tt_internal.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <limits>
#include <vector>

#include <tt-metalium/bfloat16.hpp>
#include <tt-metalium/tensor/spec/tensor_spec.hpp>
#include <ttnn/types.hpp>

namespace metal = tt::tt_metal;

namespace {

metal::DataType device_dtype(otx_dtype dtype) {
    switch (dtype) {
        case OTX_BF16: return metal::DataType::BFLOAT16;
        case OTX_BFP8_B: return metal::DataType::BFLOAT8_B;
        case OTX_BFP4_B: return metal::DataType::BFLOAT4_B;
        case OTX_UINT32: return metal::DataType::UINT32;
        default: throw std::invalid_argument("unsupported device data type");
    }
}

size_t element_count(const std::array<uint32_t, 4>& dims) {
    if (std::ranges::find(dims, 0u) != dims.end()) {
        return 0;
    }
    size_t count = 1;
    constexpr size_t max_count = std::numeric_limits<size_t>::max() / sizeof(float);
    for (uint32_t dim : dims) {
        otx::require(count <= max_count / dim, "tensor shape is too large");
        count *= dim;
    }
    return count;
}

ttnn::Tensor upload(
    otx_dev& device, const void* data, size_t count, otx_dtype host_dtype, const metal::TensorSpec& spec) {
    auto* mesh = device.device.get();
    switch (host_dtype) {
        case OTX_FLOAT32:
            return ttnn::Tensor::from_span<float>({static_cast<const float*>(data), count}, spec, mesh);
        case OTX_UINT32:
            return ttnn::Tensor::from_span<uint32_t>({static_cast<const uint32_t*>(data), count}, spec, mesh);
        case OTX_BF16: {
            const ttsl::Span<const uint16_t> bits(static_cast<const uint16_t*>(data), count);
            if (spec.data_type() == metal::DataType::BFLOAT16) {
                std::vector<bfloat16> values(count);
                std::ranges::transform(bits, values.begin(), [](uint16_t value) {
                    return std::bit_cast<bfloat16>(value);
                });
                return ttnn::Tensor::from_vector(std::move(values), spec, mesh);
            }
            std::vector<float> values(count);
            std::ranges::transform(bits, values.begin(), [](uint16_t value) {
                return static_cast<float>(std::bit_cast<bfloat16>(value));
            });
            return ttnn::Tensor::from_span<float>(values, spec, mesh);
        }
        default: throw std::invalid_argument("unsupported host input data type");
    }
}

}  // namespace

metal::Layout otx::layout(otx_layout value) {
    switch (value) {
        case OTX_TILE: return metal::Layout::TILE;
        case OTX_ROW_MAJOR: return metal::Layout::ROW_MAJOR;
        default: throw std::invalid_argument("unsupported layout");
    }
}

int32_t otx_from_host(
    otx_dev* device, const void* data, size_t count, otx_dtype host_dtype, otx_shape4 shape,
    otx_dtype dtype, otx_layout layout, otx_tensor** out) {
    return otx::call("otx_from_host", [&] {
        auto& result = otx::output_handle(out);
        otx::require(device != nullptr, "device handle is null");
        const std::array dims{shape.d0, shape.d1, shape.d2, shape.d3};
        otx::require(count == element_count(dims), "host element count does not match the shape");
        otx::require(data != nullptr || count == 0, "host data pointer is null");
        otx::require((host_dtype == OTX_UINT32) == (dtype == OTX_UINT32), "UINT32 requires UINT32 input and output");
        const metal::TensorSpec spec(
            metal::Shape(dims), metal::TensorLayout(device_dtype(dtype), otx::layout(layout), ttnn::DRAM_MEMORY_CONFIG));
        result = otx::own_tensor(*device, upload(*device, data, count, host_dtype, spec));
    });
}

int32_t otx_to_host(const otx_tensor* tensor, otx_dtype dtype, void* data, size_t capacity, size_t* count) {
    return otx::call("otx_to_host", [&] {
        otx::require(tensor != nullptr, "tensor handle is null");
        otx::require(count != nullptr, "element count pointer is null");
        otx::require(dtype == OTX_FLOAT32 || dtype == OTX_UINT32, "unsupported host output data type");
        const auto& value = tensor->value;
        otx::require(
            (dtype == OTX_UINT32) == (value.dtype() == metal::DataType::UINT32),
            "UINT32 requires a UINT32 host output, and floating tensors require float32");
        const auto size = value.logical_volume();
        if (data != nullptr) {
            otx::require(capacity >= size, "host output buffer is too small");
            if (dtype == OTX_UINT32) {
                std::ranges::copy(value.to_vector<uint32_t>(), static_cast<uint32_t*>(data));
            } else if (value.dtype() == metal::DataType::BFLOAT16) {
                std::ranges::copy(value.to_vector<bfloat16>(), static_cast<float*>(data));
            } else {
                std::ranges::copy(value.to_vector<float>(), static_cast<float*>(data));
            }
        } else {
            otx::require(capacity == 0, "host output pointer is null");
        }
        *count = size;
    });
}

int32_t otx_free(otx_tensor* tensor) {
    return otx::call("otx_free", [&] {
        otx::require(tensor != nullptr, "tensor handle is null");
        tensor->value.deallocate();
        --tensor->owner.live_tensors;
        delete tensor;
    });
}
