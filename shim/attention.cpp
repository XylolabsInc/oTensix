// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt_internal.hpp"

#include <array>
#include <optional>
#include <tuple>

#include <tt-metalium/mesh_device.hpp>
#include <ttnn/operations/experimental/paged_cache/paged_cache.hpp>
#include <ttnn/operations/experimental/transformer/nlp_concat_heads/nlp_concat_heads.hpp>
#include <ttnn/operations/experimental/transformer/nlp_concat_heads_decode/nlp_concat_heads_decode.hpp>
#include <ttnn/operations/experimental/transformer/nlp_create_qkv_heads/nlp_create_qkv_heads.hpp>
#include <ttnn/operations/experimental/transformer/nlp_create_qkv_heads_decode/nlp_create_qkv_heads_decode.hpp>
#include <ttnn/operations/experimental/transformer/rotary_embedding_hf/rotary_embedding_hf.hpp>
#include <ttnn/operations/transformer/sdpa/sdpa.hpp>
#include <ttnn/operations/transformer/sdpa_decode/sdpa_decode.hpp>

namespace otx {
ttnn::MemoryConfig memory_config(otx_memory_config memory);
}

namespace {

const ttnn::Tensor& on_device(const otx_tensor& input, const otx_tensor* other) {
    otx::require(other != nullptr, "tensor handle is null");
    otx::require(&input.owner == &other->owner, "tensor inputs must be on the same device");
    return other->value;
}

template <typename F>
int32_t apply(const char* name, const otx_tensor* input, otx_tensor** out, F&& operation) noexcept {
    return otx::call(name, [&] {
        auto& result = otx::output_handle(out);
        otx::require(input != nullptr, "tensor handle is null");
        result = otx::own_tensor(input->owner, operation(*input));
    });
}

template <typename F>
int32_t split_heads(
    const char* name, const otx_tensor* fused, uint32_t num_heads, uint32_t num_kv_heads,
    otx_tensor** q, otx_tensor** k, otx_tensor** v, F&& operation) noexcept {
    return otx::call(name, [&] {
        for (auto** out : {q, k, v}) {
            if (out != nullptr) {
                *out = nullptr;
            }
        }
        otx::require(q && k && v && q != k && q != v && k != v, "three distinct output pointers are required");
        otx::require(fused != nullptr, "tensor handle is null");
        const auto& shape = fused->value.padded_shape();
        otx::require(shape.rank() == 4, "QKV input must have rank 4");
        const uint64_t heads = uint64_t{num_heads} + 2 * uint64_t{num_kv_heads};
        otx::require(num_heads > 0 && num_kv_heads > 0 && heads <= shape[3], "invalid QKV head counts");

        auto [query, key, value] = operation(fused->value);
        auto query_handle = std::make_unique<otx_tensor>(fused->owner, std::move(query));
        auto key_handle = std::make_unique<otx_tensor>(fused->owner, std::move(key));
        auto value_handle = std::make_unique<otx_tensor>(fused->owner, std::move(value));
        fused->owner.live_tensors += 3;
        *q = query_handle.release();
        *k = key_handle.release();
        *v = value_handle.release();
    });
}

ttnn::DeviceComputeKernelConfig compute_config(otx_compute_config config) {
    using tt::tt_metal::MathFidelity;
    static_assert(
        OTX_LOFI == static_cast<int>(MathFidelity::LoFi) && OTX_HIFI2 == static_cast<int>(MathFidelity::HiFi2) &&
        OTX_HIFI3 == static_cast<int>(MathFidelity::HiFi3) && OTX_HIFI4 == static_cast<int>(MathFidelity::HiFi4));
    otx::require(
        config.math_fidelity == OTX_LOFI || (config.math_fidelity >= OTX_HIFI2 && config.math_fidelity <= OTX_HIFI4),
        "unsupported math fidelity");
    return {
        .math_fidelity = static_cast<MathFidelity>(config.math_fidelity),
        .math_approx_mode = config.math_approx_mode,
        .fp32_dest_acc_en = config.fp32_dest_acc_en,
        .packer_l1_acc = config.packer_l1_acc,
    };
}

ttnn::operations::transformer::SDPAProgramConfig program_config(
    const otx_dev& device, otx_sdpa_program_config config) {
    otx::require(config.q_chunk_size > 0 && config.k_chunk_size > 0, "SDPA chunk sizes must be nonzero");
    return {
        .compute_with_storage_grid_size = device.device->compute_with_storage_grid_size(),
        .sub_core_grids = std::nullopt,
        .q_chunk_size = config.q_chunk_size,
        .k_chunk_size = config.k_chunk_size,
        .exp_approx_mode = config.exp_approx_mode,
        .matmul_math_fidelity = std::nullopt,
    };
}

}  // namespace

int32_t otx_nlp_create_qkv_heads(
    const otx_tensor* fused, uint32_t num_heads, uint32_t num_kv_heads, bool transpose_k_heads,
    otx_tensor** q, otx_tensor** k, otx_tensor** v) {
    return split_heads("otx_nlp_create_qkv_heads", fused, num_heads, num_kv_heads, q, k, v, [&](const ttnn::Tensor& input) {
        return ttnn::experimental::nlp_create_qkv_heads(
            input, std::nullopt, num_heads, num_kv_heads, transpose_k_heads, false, ttnn::DRAM_MEMORY_CONFIG);
    });
}

int32_t otx_nlp_create_qkv_heads_decode(
    const otx_tensor* fused, uint32_t num_heads, uint32_t num_kv_heads, otx_memory_config memory,
    otx_tensor** q, otx_tensor** k, otx_tensor** v) {
    return split_heads(
        "otx_nlp_create_qkv_heads_decode", fused, num_heads, num_kv_heads, q, k, v, [&](const ttnn::Tensor& input) {
            otx::require(memory.kind == OTX_L1_HEIGHT_SHARDED, "decode heads must be height sharded");
            std::optional<std::array<ttnn::Tensor, 3>> outputs;
            return ttnn::experimental::nlp_create_qkv_heads_decode(
                input, num_heads, num_kv_heads, outputs, true, std::nullopt, std::nullopt, otx::memory_config(memory));
        });
}

int32_t otx_nlp_concat_heads(const otx_tensor* input, otx_tensor** out) {
    return apply("otx_nlp_concat_heads", input, out, [](const otx_tensor& source) {
        return ttnn::experimental::nlp_concat_heads(source.value, ttnn::DRAM_MEMORY_CONFIG);
    });
}

int32_t otx_nlp_concat_heads_decode(const otx_tensor* input, uint32_t num_heads, otx_tensor** out) {
    return apply("otx_nlp_concat_heads_decode", input, out, [&](const otx_tensor& source) {
        otx::require(num_heads > 0, "head count must be nonzero");
        return ttnn::experimental::nlp_concat_heads_decode(source.value, num_heads);
    });
}

int32_t otx_rotary_embedding_hf(
    const otx_tensor* input, const otx_tensor* cos, const otx_tensor* sin, bool is_decode_mode, otx_tensor** out) {
    return apply("otx_rotary_embedding_hf", input, out, [&](const otx_tensor& source) {
        return ttnn::experimental::rotary_embedding_hf(source.value, on_device(source, cos), on_device(source, sin), is_decode_mode);
    });
}

int32_t otx_paged_fill_cache(
    otx_tensor* cache, const otx_tensor* input, const otx_tensor* page_table, uint32_t batch_idx) {
    return otx::call("otx_paged_fill_cache", [&] {
        otx::require(cache != nullptr, "cache handle is null");
        ttnn::experimental::paged_fill_cache(
            cache->value, on_device(*cache, input), on_device(*cache, page_table),
            std::nullopt, batch_idx, std::nullopt, std::nullopt);
    });
}

int32_t otx_paged_update_cache(
    otx_tensor* cache, const otx_tensor* input, const otx_tensor* update_idxs, const otx_tensor* page_table) {
    return otx::call("otx_paged_update_cache", [&] {
        otx::require(cache != nullptr, "cache handle is null");
        ttnn::experimental::paged_update_cache(
            cache->value, on_device(*cache, input), {}, on_device(*cache, update_idxs), std::nullopt,
            on_device(*cache, page_table), 0, std::nullopt, std::nullopt);
    });
}

int32_t otx_scaled_dot_product_attention(
    const otx_tensor* q, const otx_tensor* k, const otx_tensor* v, bool is_causal, float scale,
    otx_compute_config compute, otx_sdpa_program_config program, otx_tensor** out) {
    return apply("otx_scaled_dot_product_attention", q, out, [&](const otx_tensor& query) {
        return ttnn::transformer::scaled_dot_product_attention(
            query.value, on_device(query, k), on_device(query, v), std::nullopt, is_causal, scale, std::nullopt,
            std::nullopt, program_config(query.owner, program), compute_config(compute));
    });
}

int32_t otx_paged_scaled_dot_product_attention_decode(
    const otx_tensor* q, const otx_tensor* k, const otx_tensor* v, const otx_tensor* page_table,
    const otx_tensor* cur_pos, float scale, uint32_t sliding_window_size,
    otx_compute_config compute, otx_sdpa_program_config program, otx_tensor** out) {
    return apply("otx_paged_scaled_dot_product_attention_decode", q, out, [&](const otx_tensor& query) {
        const auto window = sliding_window_size == 0 ? std::nullopt : std::optional{sliding_window_size};
        return ttnn::transformer::paged_scaled_dot_product_attention_decode(
            query.value, on_device(query, k), on_device(query, v), on_device(query, page_table), true,
            std::nullopt, on_device(query, cur_pos), std::nullopt, scale, window, ttnn::DRAM_MEMORY_CONFIG,
            program_config(query.owner, program), compute_config(compute));
    });
}
