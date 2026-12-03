// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

#include "otensix_tt.h"

#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { ROWS = 32, INNER = 64, COLS = 96 };

#define CHECK(call) do { \
    if ((call) != 0) { \
        fprintf(stderr, "%s\n", otx_last_error()); \
        goto cleanup; \
    } \
} while (0)

static double pcc(const float* actual, const double* expected, size_t count) {
    double a = 0, b = 0, aa = 0, bb = 0, ab = 0;
    for (size_t i = 0; i < count; ++i) {
        double x = actual[i], y = expected[i];
        a += x;
        b += y;
        aa += x * x;
        bb += y * y;
        ab += x * y;
    }
    return (count * ab - a * b) / sqrt((count * aa - a * a) * (count * bb - b * b));
}

static int free_tensors(otx_tensor* const* tensors, size_t count) {
    int result = 0;
    for (size_t i = 0; i < count; ++i) {
        if (tensors[i] && otx_free(tensors[i]) != 0) {
            fprintf(stderr, "%s\n", otx_last_error());
            result = 1;
        }
    }
    return result;
}

static int check_linear_and_reductions(otx_dev* device) {
    const otx_compute_config config = {OTX_HIFI4, false, true, true};
    const float epsilon = 1e-5f;
    otx_tensor *x = NULL, *w = NULL, *y = NULL, *scale = NULL, *norm = NULL, *indices = NULL, *bad = NULL;
    float x_host[ROWS * INNER], w_host[INNER * COLS], packed[INNER * COLS];
    float y_host[ROWS * COLS], norm_host[ROWS * COLS], scales[COLS];
    double linear_ref[ROWS * COLS], norm_ref[ROWS * COLS];
    uint32_t top[ROWS];
    size_t count = 0;
    int result = 1;

    for (int i = 0; i < ROWS * INNER; ++i) {
        x_host[i] = ((i * 73 + 3) % 251 - 125) / 128.0f;
    }
    for (int i = 0; i < INNER * COLS; ++i) {
        w_host[i] = ((i * 37 + 11) % 257 - 128) / 256.0f;
    }
    CHECK(otx_from_host(device, x_host, ROWS * INNER, OTX_FLOAT32, (otx_shape4){1, 1, ROWS, INNER}, OTX_BF16, OTX_TILE, &x));
    CHECK(otx_from_host(device, w_host, INNER * COLS, OTX_FLOAT32, (otx_shape4){1, 1, INNER, COLS}, OTX_BFP8_B, OTX_TILE, &w));
    CHECK(otx_to_host(w, OTX_FLOAT32, packed, INNER * COLS, &count));
    double bfp8_error = 0;
    for (size_t i = 0; i < count; ++i) {
        bfp8_error = fmax(bfp8_error, isfinite(packed[i]) ? fabs(packed[i] - w_host[i]) : INFINITY);
    }
    printf("BFP8_B 64x96 round-trip max abs vs unrounded float32 input %.8f\n", bfp8_error);
    if (count != INNER * COLS || bfp8_error > 0.0078125) {
        goto cleanup;
    }

    CHECK(otx_linear(x, w, NULL, config, &y));
    CHECK(otx_to_host(y, OTX_FLOAT32, y_host, ROWS * COLS, &count));
    if (count != ROWS * COLS) {
        goto cleanup;
    }
    for (int row = 0; row < ROWS; ++row) {
        for (int col = 0; col < COLS; ++col) {
            double sum = 0;
            for (int k = 0; k < INNER; ++k) {
                sum += (double)x_host[row * INNER + k] * w_host[k * COLS + col];
            }
            linear_ref[row * COLS + col] = sum;
        }
    }
    double linear_pcc = pcc(y_host, linear_ref, ROWS * COLS);
    printf("linear 32x64 x 64x96 BF16/BFP8_B vs float64 host PCC %.8f\n", linear_pcc);
    if (!(linear_pcc >= 0.99)) {
        goto cleanup;
    }

    for (int col = 0; col < COLS; ++col) {
        scales[col] = 0.75f + (col % 9) / 16.0f;
    }
    CHECK(otx_from_host(device, scales, COLS, OTX_FLOAT32, (otx_shape4){1, 1, COLS / 32, 32},
                        OTX_BF16, OTX_ROW_MAJOR, &scale));
    CHECK(otx_rms_norm(y, epsilon, scale, &norm));
    CHECK(otx_to_host(norm, OTX_FLOAT32, norm_host, ROWS * COLS, &count));
    if (count != ROWS * COLS) {
        goto cleanup;
    }
    double norm_error = 0;
    for (int row = 0; row < ROWS; ++row) {
        double squares = 0;
        for (int col = 0; col < COLS; ++col) {
            double value = y_host[row * COLS + col];
            squares += value * value;
        }
        double rms = sqrt(squares / COLS + epsilon);
        for (int col = 0; col < COLS; ++col) {
            int i = row * COLS + col;
            norm_ref[i] = y_host[i] / rms * scales[col];
            norm_error = fmax(norm_error, fabs(norm_host[i] - norm_ref[i]));
        }
    }
    double norm_pcc = pcc(norm_host, norm_ref, ROWS * COLS);
    printf("weighted RMSNorm vs float64 host PCC %.8f, max abs %.8f\n", norm_pcc, norm_error);
    if (!(norm_pcc >= 0.999) || norm_error > 0.05) {
        goto cleanup;
    }

    CHECK(otx_argmax(norm, true, &indices));
    CHECK(otx_to_host(indices, OTX_UINT32, top, ROWS, &count));
    size_t correct = 0;
    for (size_t row = 0; row < count; ++row) {
        uint32_t best = 0;
        for (uint32_t col = 1; col < COLS; ++col) {
            if (norm_host[row * COLS + col] > norm_host[row * COLS + best]) {
                best = col;
            }
        }
        correct += top[row] == best;
    }
    printf("last-dimension argmax (keepdim) vs host scan %zu/%d rows\n", correct, ROWS);
    if (count != ROWS || correct != ROWS) {
        goto cleanup;
    }

    int32_t status = otx_linear(x, x, NULL, config, &bad);
    const char* message = otx_last_error();
    if (status == 0 || bad != NULL || *message == '\0') {
        fprintf(stderr, "expected a linear shape error with no output handle\n");
        goto cleanup;
    }
    const char* backtrace = strstr(message, "\nbacktrace");
    int length = backtrace ? (int)(backtrace - message) : (int)strlen(message);
    printf("linear shape mismatch returned %" PRId32 "\n%.*s\n", status, length, message);
    CHECK(otx_to_host(y, OTX_FLOAT32, y_host, ROWS * COLS, &count));
    printf("readback after error succeeded (%zu elements)\n", count);
    result = count != ROWS * COLS;

cleanup: {
    otx_tensor* tensors[] = {bad, indices, norm, scale, y, w, x};
    return free_tensors(tensors, sizeof(tensors) / sizeof(tensors[0])) | result;
}
}

static int check_embedding_and_elementwise(otx_dev* device) {
    otx_tensor *ids = NULL, *table = NULL, *embedded = NULL, *sum = NULL, *silu = NULL, *product = NULL, *fused = NULL;
    const uint16_t bf16[] = {0x3f00, 0x3f80, 0x3fc0, 0x4000};
    uint16_t table_host[4 * 32];
    uint32_t ids_host[32];
    float unfused_host[32 * 32], fused_host[32 * 32];
    size_t count = 0;
    int result = 1;

    for (int i = 0; i < 4 * 32; ++i) {
        table_host[i] = bf16[i / 32];
    }
    for (uint32_t i = 0; i < 32; ++i) {
        ids_host[i] = i % 4;
    }
    CHECK(otx_from_host(device, ids_host, 32, OTX_UINT32, (otx_shape4){1, 1, 1, 32}, OTX_UINT32, OTX_ROW_MAJOR, &ids));
    CHECK(otx_from_host(device, table_host, 4 * 32, OTX_BF16, (otx_shape4){1, 1, 4, 32}, OTX_BF16, OTX_ROW_MAJOR, &table));
    CHECK(otx_embedding(ids, table, OTX_TILE, &embedded));
    CHECK(otx_add(embedded, embedded, &sum));
    CHECK(otx_silu(embedded, &silu));
    CHECK(otx_multiply(silu, sum, false, &product));
    CHECK(otx_multiply(embedded, sum, true, &fused));
    CHECK(otx_to_host(product, OTX_FLOAT32, unfused_host, 32 * 32, &count));
    if (count != 32 * 32) {
        goto cleanup;
    }
    CHECK(otx_to_host(fused, OTX_FLOAT32, fused_host, 32 * 32, &count));
    if (count != 32 * 32) {
        goto cleanup;
    }
    double max_error = 0;
    for (size_t i = 0; i < count; ++i) {
        double x = (ids_host[i / 32] + 1) / 2.0;
        double expected = 2 * x * x / (1 + exp(-x));
        if (!isfinite(fused_host[i]) || !isfinite(unfused_host[i])) {
            goto cleanup;
        }
        max_error = fmax(max_error, fabs(fused_host[i] - expected));
        max_error = fmax(max_error, fabs(unfused_host[i] - expected));
    }
    printf("embedding, add, SiLU, multiply (with and without fused SiLU) max abs vs host %.8f\n", max_error);
    result = max_error > 0.05;

cleanup: {
    otx_tensor* tensors[] = {fused, product, silu, sum, embedded, table, ids};
    return free_tensors(tensors, sizeof(tensors) / sizeof(tensors[0])) | result;
}
}

int main(void) {
    otx_dev* device = NULL;
    otx_device_properties info;
    int result = 1;

    CHECK(otx_open(0, 24576, 0, &device));
    CHECK(otx_device_info(device, &info));
    printf("%s%s, grid %" PRIu32 "x%" PRIu32 ", %" PRIu32 " DRAM banks, %" PRIu32 " bytes unreserved L1 per core\n",
           info.arch, info.simulator ? " (simulator)" : "", info.grid_x, info.grid_y, info.dram_banks, info.l1_bytes);

    result = check_linear_and_reductions(device) || check_embedding_and_elementwise(device);

cleanup:
    if (device && otx_close(device) != 0) {
        fprintf(stderr, "%s\n", otx_last_error());
        result = 1;
    }
    puts(result == 0 ? "C shim checks passed; device closed" : "C shim check failed");
    return result;
}
