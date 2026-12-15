// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#ifndef OTENSIX_TT_H
#define OTENSIX_TT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct otx_dev otx_dev;
typedef struct otx_tensor otx_tensor;

typedef int32_t otx_dtype;
enum {
    OTX_FLOAT32 = 0,
    OTX_BF16 = 1,
    OTX_BFP8_B = 2,
    OTX_BFP4_B = 3,
    OTX_UINT32 = 4,
};

typedef int32_t otx_layout;
enum { OTX_TILE = 0, OTX_ROW_MAJOR = 1 };

typedef int32_t otx_math_fidelity;
enum { OTX_LOFI = 0, OTX_HIFI2 = 2, OTX_HIFI3 = 3, OTX_HIFI4 = 4 };

typedef struct {
    otx_math_fidelity math_fidelity;
    bool math_approx_mode;
    bool fp32_dest_acc_en;
    bool packer_l1_acc;
} otx_compute_config;

typedef struct {
    uint32_t d0, d1, d2, d3;
} otx_shape4;

typedef struct {
    char arch[32];
    uint32_t grid_x, grid_y, dram_banks, l1_bytes;
    bool simulator;
} otx_device_properties;

// Calls return zero on success. Read the error on the calling thread before its next shim call.
const char* otx_last_error(void);

// Serialize all calls for a device on one thread. Free its tensors before closing it.
// A successful open, upload, or math call transfers ownership of a new handle to the caller.
int32_t otx_open(int32_t device_id, size_t l1_small_size, size_t trace_region_size, otx_dev** out);
int32_t otx_close(otx_dev* device);
int32_t otx_device_info(const otx_dev* device, otx_device_properties* out);

// Input is contiguous row-major data. BF16 input is an array of uint16_t bit patterns.
// Float32 and BF16 inputs may target BF16 or either tiled block-float format.
// UINT32 input targets UINT32. Transfers use interleaved DRAM.
int32_t otx_from_host(
    otx_dev* device, const void* data, size_t count, otx_dtype host_dtype, otx_shape4 shape,
    otx_dtype dtype, otx_layout layout, otx_tensor** out);

// Read logical elements in row-major order as float32 for floating tensors or uint32 for UINT32.
// Pass NULL and zero capacity to query the element count without transferring data.
int32_t otx_to_host(const otx_tensor* tensor, otx_dtype dtype, void* data, size_t capacity, size_t* count);
int32_t otx_free(otx_tensor* tensor);
// For teardown only: provide every remaining tensor. Once validated, all handles are consumed even if close fails.
int32_t otx_force_close(otx_dev* device, otx_tensor* const* tensors, size_t count);

// Math inputs stay owned by the caller. Pass NULL for optional bias or norm weight.
int32_t otx_linear(
    const otx_tensor* a, const otx_tensor* b, const otx_tensor* bias, otx_compute_config config, otx_tensor** out);
int32_t otx_rms_norm(const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out);
int32_t otx_add(const otx_tensor* a, const otx_tensor* b, otx_tensor** out);
int32_t otx_multiply(const otx_tensor* a, const otx_tensor* b, bool silu_lhs, otx_tensor** out);
int32_t otx_silu(const otx_tensor* input, otx_tensor** out);
int32_t otx_embedding(const otx_tensor* indices, const otx_tensor* weight, otx_layout layout, otx_tensor** out);
int32_t otx_argmax(const otx_tensor* input, bool keepdim, otx_tensor** out);

// Qwen3 decode uses interleaved L1 for the fused projection and head norms.
int32_t otx_linear_l1(const otx_tensor* a, const otx_tensor* b, bool fp32_dest_acc_en, otx_tensor** out);
int32_t otx_rms_norm_l1(const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out);
int32_t otx_zeros_bf16(otx_dev* device, otx_shape4 shape, otx_tensor** out);

// Qwen3 layout, attention and trace

// Each successful tensor output transfers ownership of a handle, even for a view.
enum { OTX_INT32 = 5 };

typedef struct {
    const uint32_t* dims;
    size_t rank;
} otx_dims;

typedef struct {
    uint32_t start_x, start_y, end_x, end_y;
} otx_core_range;

typedef int32_t otx_memory_kind;
enum { OTX_DRAM_INTERLEAVED = 0, OTX_L1_INTERLEAVED = 1, OTX_L1_HEIGHT_SHARDED = 2 };

// Height sharding uses the supplied per-core shape and row-major core order.
typedef struct {
    otx_memory_kind kind;
    uint32_t shard_height, shard_width;
    const otx_core_range* ranges;
    size_t range_count;
} otx_memory_config;

// Integer uploads preserve rank (positions are [users], page tables are [users, blocks]).
// Indices and page tables use row-major layout in interleaved DRAM.
int32_t otx_from_host_int32(otx_dev* device, const int32_t* data, size_t count, otx_dims shape, otx_tensor** out);
int32_t otx_from_host_uint32(otx_dev* device, const uint32_t* data, size_t count, otx_dims shape, otx_tensor** out);
// Pass NULL and zero capacity to query the element count, as in otx_to_host.
int32_t otx_to_host_int32(const otx_tensor* tensor, int32_t* data, size_t capacity, size_t* count);

// Shapes and index vectors have rank 1 through 4. Use {NULL, 0} to infer the padded
// shape. Slice end indices are exclusive, with unit stride. All arrays are borrowed.
int32_t otx_reshape(const otx_tensor* input, otx_dims logical, otx_dims padded, otx_tensor** out);
int32_t otx_slice(const otx_tensor* input, otx_dims begins, otx_dims ends, otx_tensor** out);
int32_t otx_concat(const otx_tensor* const* inputs, size_t count, int32_t dim, otx_tensor** out);
int32_t otx_transpose(const otx_tensor* input, int32_t dim1, int32_t dim2, otx_tensor** out);
int32_t otx_unsqueeze_to_4d(const otx_tensor* input, otx_tensor** out);
int32_t otx_to_layout(const otx_tensor* input, otx_layout layout, otx_tensor** out);
int32_t otx_to_memory_config(const otx_tensor* input, otx_memory_config memory, otx_tensor** out);
int32_t otx_typecast(const otx_tensor* input, otx_dtype dtype, otx_tensor** out);
// Writes into an existing destination. Both handles remain owned by the caller.
int32_t otx_copy(const otx_tensor* source, otx_tensor* destination);
int32_t otx_interleaved_to_sharded(const otx_tensor* input, otx_memory_config memory, otx_tensor** out);
int32_t otx_sharded_to_interleaved(const otx_tensor* input, otx_memory_kind memory, otx_tensor** out);

typedef struct {
    uint32_t q_chunk_size, k_chunk_size;  // Uses the input device's compute grid.
    bool exp_approx_mode;
} otx_sdpa_program_config;

int32_t otx_nlp_create_qkv_heads(
    const otx_tensor* fused, uint32_t num_heads, uint32_t num_kv_heads, bool transpose_k_heads,
    otx_tensor** q, otx_tensor** k, otx_tensor** v);
int32_t otx_nlp_create_qkv_heads_decode(
    const otx_tensor* fused, uint32_t num_heads, uint32_t num_kv_heads, otx_memory_config memory,
    otx_tensor** q, otx_tensor** k, otx_tensor** v);
int32_t otx_nlp_concat_heads(const otx_tensor* input, otx_tensor** out);
int32_t otx_nlp_concat_heads_decode(const otx_tensor* input, uint32_t num_heads, otx_tensor** out);
int32_t otx_rotary_embedding_hf(
    const otx_tensor* input, const otx_tensor* cos, const otx_tensor* sin, bool is_decode_mode, otx_tensor** out);
// Both cache ops update the supplied cache in place.
int32_t otx_paged_fill_cache(
    otx_tensor* cache, const otx_tensor* input, const otx_tensor* page_table, uint32_t batch_idx);
int32_t otx_paged_update_cache(
    otx_tensor* cache, const otx_tensor* input, const otx_tensor* update_idxs, const otx_tensor* page_table);
int32_t otx_scaled_dot_product_attention(
    const otx_tensor* q, const otx_tensor* k, const otx_tensor* v, bool is_causal, float scale,
    otx_compute_config compute, otx_sdpa_program_config program, otx_tensor** out);
// Pass zero for sliding_window_size to attend over the full prefix.
int32_t otx_paged_scaled_dot_product_attention_decode(
    const otx_tensor* q, const otx_tensor* k, const otx_tensor* v, const otx_tensor* page_table,
    const otx_tensor* cur_pos, float scale, uint32_t sliding_window_size,
    otx_compute_config compute, otx_sdpa_program_config program, otx_tensor** out);

// Release traces before closing their device. Trace capture and replay require a card.
typedef uint32_t otx_trace_id;
int32_t otx_begin_trace_capture(otx_dev* device, uint8_t cq_id, otx_trace_id* out);
int32_t otx_end_trace_capture(otx_dev* device, otx_trace_id trace, uint8_t cq_id);
int32_t otx_execute_trace(otx_dev* device, otx_trace_id trace, uint8_t cq_id, bool blocking);
int32_t otx_release_trace(otx_dev* device, otx_trace_id trace);

#ifdef __cplusplus
}
#endif

#endif
