// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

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

// Math inputs stay owned by the caller. Pass NULL for optional bias or norm weight.
int32_t otx_linear(
    const otx_tensor* a, const otx_tensor* b, const otx_tensor* bias, otx_compute_config config, otx_tensor** out);
int32_t otx_rms_norm(const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out);
int32_t otx_add(const otx_tensor* a, const otx_tensor* b, otx_tensor** out);
int32_t otx_multiply(const otx_tensor* a, const otx_tensor* b, bool silu_lhs, otx_tensor** out);
int32_t otx_silu(const otx_tensor* input, otx_tensor** out);
int32_t otx_embedding(const otx_tensor* indices, const otx_tensor* weight, otx_layout layout, otx_tensor** out);
int32_t otx_argmax(const otx_tensor* input, bool keepdim, otx_tensor** out);

#ifdef __cplusplus
}
#endif

#endif
