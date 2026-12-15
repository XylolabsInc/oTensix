// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt_internal.hpp"

#include <array>
#include <optional>

#include <ttnn/operations/eltwise/binary/binary.hpp>
#include <ttnn/operations/eltwise/unary/unary.hpp>
#include <ttnn/operations/embedding/embedding.hpp>
#include <ttnn/operations/matmul/matmul.hpp>
#include <ttnn/operations/normalization/rmsnorm/rmsnorm.hpp>
#include <ttnn/operations/reduction/argmax/argmax.hpp>

namespace {

using tt::tt_metal::MathFidelity;
using ttnn::operations::unary::EltwiseUnaryWithParam;
using ttnn::operations::unary::UnaryOpType;

MathFidelity fidelity(otx_math_fidelity value) {
    switch (value) {
        case OTX_LOFI: return MathFidelity::LoFi;
        case OTX_HIFI2: return MathFidelity::HiFi2;
        case OTX_HIFI3: return MathFidelity::HiFi3;
        case OTX_HIFI4: return MathFidelity::HiFi4;
        default: throw std::invalid_argument("unsupported math fidelity");
    }
}

ttnn::ComputeKernelConfig compute_config(otx_compute_config config) {
    return {
        .math_fidelity = fidelity(config.math_fidelity),
        .math_approx_mode = config.math_approx_mode,
        .fp32_dest_acc_en = config.fp32_dest_acc_en,
        .packer_l1_acc = config.packer_l1_acc,
    };
}

const ttnn::Tensor& on_device(const otx_tensor& input, const otx_tensor* other) {
    otx::require(other != nullptr, "tensor handle is null");
    otx::require(&input.owner == &other->owner, "tensor inputs must be on the same device");
    return other->value;
}

std::optional<const ttnn::Tensor> optional_input(const otx_tensor& input, const otx_tensor* other) {
    if (other == nullptr) {
        return std::nullopt;
    }
    return on_device(input, other);
}

template <typename F>
int32_t apply(const char* name, const otx_tensor* input, otx_tensor** out, F&& operation) noexcept {
    return otx::call(name, [&] {
        auto& result = otx::output_handle(out);
        otx::require(input != nullptr, "tensor handle is null");
        result = otx::own_tensor(input->owner, operation(*input));
    });
}

}  // namespace

int32_t otx_linear(
    const otx_tensor* a, const otx_tensor* b, const otx_tensor* bias, otx_compute_config config, otx_tensor** out) {
    return apply("otx_linear", a, out, [&](const otx_tensor& input) {
        return ttnn::linear(
            input.value, on_device(input, b), optional_input(input, bias), false, false, ttnn::DRAM_MEMORY_CONFIG,
            std::nullopt, std::nullopt, std::nullopt, compute_config(config));
    });
}

int32_t otx_rms_norm(const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out) {
    return apply("otx_rms_norm", input, out, [&](const otx_tensor& source) {
        const auto config = compute_config({OTX_HIFI4, false, true, true});
        return ttnn::rms_norm(
            source.value, epsilon, optional_input(source, weight), std::nullopt, std::nullopt,
            ttnn::DRAM_MEMORY_CONFIG, std::nullopt, config);
    });
}

int32_t otx_add(const otx_tensor* a, const otx_tensor* b, otx_tensor** out) {
    return apply("otx_add", a, out, [&](const otx_tensor& input) {
        return ttnn::add(input.value, on_device(input, b), std::nullopt, ttnn::DRAM_MEMORY_CONFIG);
    });
}

int32_t otx_multiply(const otx_tensor* a, const otx_tensor* b, bool silu_lhs, otx_tensor** out) {
    return apply("otx_multiply", a, out, [&](const otx_tensor& input) {
        const std::array activations{EltwiseUnaryWithParam{UnaryOpType::SILU}};
        const ttsl::Span<const EltwiseUnaryWithParam> lhs =
            silu_lhs ? ttsl::Span<const EltwiseUnaryWithParam>{activations} : ttsl::Span<const EltwiseUnaryWithParam>{};
        return ttnn::multiply(
            input.value, on_device(input, b), std::nullopt, ttnn::DRAM_MEMORY_CONFIG, std::nullopt, {}, lhs);
    });
}

int32_t otx_silu(const otx_tensor* input, otx_tensor** out) {
    return apply("otx_silu", input, out, [](const otx_tensor& source) {
        return ttnn::silu(source.value, ttnn::DRAM_MEMORY_CONFIG);
    });
}

int32_t otx_embedding(const otx_tensor* indices, const otx_tensor* weight, otx_layout layout, otx_tensor** out) {
    return apply("otx_embedding", indices, out, [&](const otx_tensor& input) {
        return ttnn::embedding(
            input.value, on_device(input, weight), std::nullopt, otx::layout(layout), ttnn::prim::EmbeddingsType::GENERIC,
            std::nullopt, ttnn::DRAM_MEMORY_CONFIG);
    });
}

int32_t otx_argmax(const otx_tensor* input, bool keepdim, otx_tensor** out) {
    return apply("otx_argmax", input, out, [&](const otx_tensor& source) {
        return ttnn::argmax(source.value, -1, keepdim, std::nullopt, ttnn::DRAM_MEMORY_CONFIG);
    });
}
