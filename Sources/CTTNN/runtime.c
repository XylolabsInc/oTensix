// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static pthread_mutex_t library_lock = PTHREAD_MUTEX_INITIALIZER;
// Device threads and tensor handles can outlive an individual engine.
static void* library;
static _Thread_local char loader_error[2048];

static void* resolve(const char* symbol) {
    pthread_mutex_lock(&library_lock);
    if (!library) {
        const char* path = getenv("OTENSIX_TT_LIBRARY");
        if (!path || !*path) {
            path = "libotensix_tt.so";
        }
        library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (!library) {
            snprintf(loader_error, sizeof(loader_error), "Could not load %s: %s", path, dlerror());
        }
    }
    void* handle = library;
    pthread_mutex_unlock(&library_lock);

    if (!handle) {
        return NULL;
    }
    dlerror();
    void* function = dlsym(handle, symbol);
    const char* error = dlerror();
    if (error) {
        snprintf(loader_error, sizeof(loader_error), "The native shim is missing %s: %s", symbol, error);
    }
    return function;
}

// The bridge and the shared library have the same C signatures. Hide the bridge
// symbols so the shared library resolves calls to its own implementation. On macOS
// two-level namespaces do that, and SwiftPM's link cannot see hidden symbols.
#ifdef __APPLE__
#define BRIDGE
#else
#define BRIDGE __attribute__((visibility("hidden")))
#endif

#define LOAD_TARGET(name) \
    typedef __typeof__(&otx_##name) function_type; \
    static _Atomic(function_type) cached; \
    function_type target = atomic_load_explicit(&cached, memory_order_acquire); \
    if (!target) { \
        target = (function_type)resolve("otx_" #name); \
        if (target) { \
            atomic_store_explicit(&cached, target, memory_order_release); \
        } \
    }

#define FORWARD(name, parameters, ...) \
    BRIDGE int32_t otx_##name parameters { \
        loader_error[0] = '\0'; \
        LOAD_TARGET(name) \
        return target ? target(__VA_ARGS__) : 1; \
    }

BRIDGE const char* otx_last_error(void) {
    if (loader_error[0]) {
        return loader_error;
    }
    LOAD_TARGET(last_error)
    return target ? target() : loader_error;
}

FORWARD(open, (int32_t id, size_t l1, size_t trace, otx_dev** out), id, l1, trace, out)
FORWARD(close, (otx_dev* device), device)
FORWARD(force_close, (otx_dev* device, otx_tensor* const* tensors, size_t count), device, tensors, count)
FORWARD(device_info, (const otx_dev* device, otx_device_properties* out), device, out)
FORWARD(from_host,
    (otx_dev* device, const void* data, size_t count, otx_dtype host_dtype, otx_shape4 shape,
     otx_dtype dtype, otx_layout layout, otx_tensor** out),
    device, data, count, host_dtype, shape, dtype, layout, out)
FORWARD(to_host, (const otx_tensor* t, otx_dtype dtype, void* data, size_t capacity, size_t* count),
    t, dtype, data, capacity, count)
FORWARD(free, (otx_tensor* t), t)
FORWARD(linear,
    (const otx_tensor* a, const otx_tensor* b, const otx_tensor* bias, otx_compute_config config, otx_tensor** out),
    a, b, bias, config, out)
FORWARD(rms_norm, (const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out),
    input, epsilon, weight, out)
FORWARD(add, (const otx_tensor* a, const otx_tensor* b, otx_tensor** out), a, b, out)
FORWARD(multiply, (const otx_tensor* a, const otx_tensor* b, bool silu_lhs, otx_tensor** out), a, b, silu_lhs, out)
FORWARD(silu, (const otx_tensor* input, otx_tensor** out), input, out)
FORWARD(embedding, (const otx_tensor* ids, const otx_tensor* weight, otx_layout layout, otx_tensor** out),
    ids, weight, layout, out)
FORWARD(argmax, (const otx_tensor* input, bool keepdim, otx_tensor** out), input, keepdim, out)
FORWARD(linear_l1, (const otx_tensor* a, const otx_tensor* b, bool fp32, otx_tensor** out), a, b, fp32, out)
FORWARD(rms_norm_l1, (const otx_tensor* input, float epsilon, const otx_tensor* weight, otx_tensor** out),
    input, epsilon, weight, out)
FORWARD(zeros_bf16, (otx_dev* device, otx_shape4 shape, otx_tensor** out), device, shape, out)

FORWARD(from_host_int32, (otx_dev* device, const int32_t* data, size_t count, otx_dims shape, otx_tensor** out),
    device, data, count, shape, out)
FORWARD(from_host_uint32, (otx_dev* device, const uint32_t* data, size_t count, otx_dims shape, otx_tensor** out),
    device, data, count, shape, out)
FORWARD(to_host_int32, (const otx_tensor* t, int32_t* data, size_t capacity, size_t* count), t, data, capacity, count)
FORWARD(reshape, (const otx_tensor* input, otx_dims logical, otx_dims padded, otx_tensor** out),
    input, logical, padded, out)
FORWARD(slice, (const otx_tensor* input, otx_dims begins, otx_dims ends, otx_tensor** out), input, begins, ends, out)
FORWARD(concat, (const otx_tensor* const* inputs, size_t count, int32_t dim, otx_tensor** out), inputs, count, dim, out)
FORWARD(transpose, (const otx_tensor* input, int32_t dim1, int32_t dim2, otx_tensor** out), input, dim1, dim2, out)
FORWARD(unsqueeze_to_4d, (const otx_tensor* input, otx_tensor** out), input, out)
FORWARD(to_layout, (const otx_tensor* input, otx_layout layout, otx_tensor** out), input, layout, out)
FORWARD(to_memory_config, (const otx_tensor* input, otx_memory_config memory, otx_tensor** out), input, memory, out)
FORWARD(typecast, (const otx_tensor* input, otx_dtype dtype, otx_tensor** out), input, dtype, out)
FORWARD(copy, (const otx_tensor* source, otx_tensor* destination), source, destination)
FORWARD(interleaved_to_sharded, (const otx_tensor* input, otx_memory_config memory, otx_tensor** out), input, memory, out)
FORWARD(sharded_to_interleaved, (const otx_tensor* input, otx_memory_kind memory, otx_tensor** out), input, memory, out)

FORWARD(nlp_create_qkv_heads,
    (const otx_tensor* fused, uint32_t heads, uint32_t kv_heads, bool transpose_k,
     otx_tensor** q, otx_tensor** k, otx_tensor** v),
    fused, heads, kv_heads, transpose_k, q, k, v)
FORWARD(nlp_create_qkv_heads_decode,
    (const otx_tensor* fused, uint32_t heads, uint32_t kv_heads, otx_memory_config memory,
     otx_tensor** q, otx_tensor** k, otx_tensor** v),
    fused, heads, kv_heads, memory, q, k, v)
FORWARD(nlp_concat_heads, (const otx_tensor* input, otx_tensor** out), input, out)
FORWARD(nlp_concat_heads_decode, (const otx_tensor* input, uint32_t heads, otx_tensor** out), input, heads, out)
FORWARD(rotary_embedding_hf,
    (const otx_tensor* input, const otx_tensor* cos, const otx_tensor* sin, bool decode, otx_tensor** out),
    input, cos, sin, decode, out)
FORWARD(paged_fill_cache, (otx_tensor* cache, const otx_tensor* input, const otx_tensor* table, uint32_t batch),
    cache, input, table, batch)
FORWARD(paged_update_cache,
    (otx_tensor* cache, const otx_tensor* input, const otx_tensor* positions, const otx_tensor* table),
    cache, input, positions, table)
FORWARD(scaled_dot_product_attention,
    (const otx_tensor* q, const otx_tensor* k, const otx_tensor* v, bool causal, float scale,
     otx_compute_config compute, otx_sdpa_program_config program, otx_tensor** out),
    q, k, v, causal, scale, compute, program, out)
FORWARD(paged_scaled_dot_product_attention_decode,
    (const otx_tensor* q, const otx_tensor* k, const otx_tensor* v, const otx_tensor* table, const otx_tensor* position,
     float scale, uint32_t window, otx_compute_config compute, otx_sdpa_program_config program, otx_tensor** out),
    q, k, v, table, position, scale, window, compute, program, out)

FORWARD(begin_trace_capture, (otx_dev* device, uint8_t cq, otx_trace_id* out), device, cq, out)
FORWARD(end_trace_capture, (otx_dev* device, otx_trace_id trace, uint8_t cq), device, trace, cq)
FORWARD(execute_trace, (otx_dev* device, otx_trace_id trace, uint8_t cq, bool blocking), device, trace, cq, blocking)
FORWARD(release_trace, (otx_dev* device, otx_trace_id trace), device, trace)
