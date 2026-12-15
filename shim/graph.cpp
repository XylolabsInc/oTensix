// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt_internal.hpp"

#include <array>
#include <functional>
#include <optional>

#include <tt-metalium/mesh_device.hpp>
#include <ttnn/operations/creation/creation.hpp>
#include <ttnn/operations/matmul/matmul.hpp>
#include <ttnn/operations/normalization/rmsnorm/rmsnorm.hpp>

namespace {

ttnn::DeviceComputeKernelConfig compute_config(bool fp32) {
    return {
        .math_fidelity = tt::tt_metal::MathFidelity::HiFi4,
        .math_approx_mode = false,
        .fp32_dest_acc_en = fp32,
        .packer_l1_acc = true,
    };
}

}  // namespace

int32_t otx_linear_l1(const otx_tensor* a, const otx_tensor* b, bool fp32_dest_acc_en, otx_tensor** out) {
    return otx::call("otx_linear_l1", [&] {
        auto& result = otx::output_handle(out);
        otx::require(a && b && &a->owner == &b->owner, "two tensors on the same device are required");
        result = otx::own_tensor(a->owner, ttnn::linear(
            a->value, b->value, std::nullopt, false, false, ttnn::L1_MEMORY_CONFIG,
            std::nullopt, std::nullopt, std::nullopt, compute_config(fp32_dest_acc_en)));
    });
}

int32_t otx_rms_norm_l1(const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out) {
    return otx::call("otx_rms_norm_l1", [&] {
        auto& result = otx::output_handle(out);
        otx::require(input && weight && &input->owner == &weight->owner, "two tensors on the same device are required");
        result = otx::own_tensor(input->owner, ttnn::rms_norm(
            input->value, epsilon, weight->value, std::nullopt, std::nullopt,
            ttnn::L1_MEMORY_CONFIG, std::nullopt, compute_config(true)));
    });
}

int32_t otx_zeros_bf16(otx_dev* device, otx_shape4 shape, otx_tensor** out) {
    return otx::call("otx_zeros_bf16", [&] {
        auto& result = otx::output_handle(out);
        otx::require(device != nullptr, "device handle is null");
        result = otx::own_tensor(*device, ttnn::zeros(
            ttnn::Shape(std::array{shape.d0, shape.d1, shape.d2, shape.d3}), ttnn::DataType::BFLOAT16,
            ttnn::TILE_LAYOUT, std::ref(*device->device), ttnn::DRAM_MEMORY_CONFIG));
    });
}
