// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt.h"

#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { ROWS = 32, INNER = 64, COLS = 96 };

#define DIMS(...) ((otx_dims){(const uint32_t[]){__VA_ARGS__}, sizeof((uint32_t[]){__VA_ARGS__}) / sizeof(uint32_t)})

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

static int check_padded_tile(otx_dev* device, uint32_t side) {
    const size_t size = (size_t)side * side;
    const otx_shape4 shape = {1, 1, side, side};
    const otx_dtype formats[] = {OTX_BF16, OTX_BFP8_B, OTX_BFP4_B, OTX_UINT32};
    float* input = malloc(size * sizeof(*input));
    float* output = malloc(size * sizeof(*output));
    uint32_t* integers = malloc(size * sizeof(*integers));
    uint32_t* integer_output = malloc(size * sizeof(*integer_output));
    otx_tensor* tensor = NULL;
    size_t count = 0;
    int result = 1;
    if (!input || !output || !integers || !integer_output) {
        fprintf(stderr, "padded tile allocation failed\n");
        goto cleanup;
    }
    for (size_t i = 0; i < size; ++i) {
        input[i] = (float)((int)(i * 17 % 7) - 3);
        integers[i] = (uint32_t)(i * 17 + 3);
    }
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); ++i) {
        const bool integer = formats[i] == OTX_UINT32;
        CHECK(otx_from_host(device, integer ? (const void*)integers : input, size,
                            integer ? OTX_UINT32 : OTX_FLOAT32, shape, formats[i], OTX_TILE, &tensor));
        CHECK(otx_to_host(tensor, integer ? OTX_UINT32 : OTX_FLOAT32, NULL, 0, &count));
        if (count != size) goto cleanup;
        output[0] = 123;
        integer_output[0] = 123;
        if (otx_to_host(tensor, integer ? OTX_UINT32 : OTX_FLOAT32,
                        integer ? (void*)integer_output : output, size - 1, &count) == 0 ||
            output[0] != 123 || integer_output[0] != 123) {
            fprintf(stderr, "undersized tiled readback was not rejected\n");
            goto cleanup;
        }
        CHECK(otx_to_host(tensor, integer ? OTX_UINT32 : OTX_FLOAT32,
                          integer ? (void*)integer_output : output, size, &count));
        if (count != size) goto cleanup;
        for (size_t j = 0; j < size; ++j) {
            if (integer ? integer_output[j] != integers[j] : output[j] != input[j]) {
                fprintf(stderr, "tiled %ux%u readback differs at %zu (format %d)\n", side, side, j, formats[i]);
                goto cleanup;
            }
        }
        CHECK(otx_free(tensor));
        tensor = NULL;
    }
    printf("PASS tiled %ux%u exact-size readback and capacity (BF16, BFP8, BFP4, UINT32)\n", side, side);
    result = 0;

cleanup:
    if (tensor && otx_free(tensor) != 0) result = 1;
    free(integer_output);
    free(integers);
    free(output);
    free(input);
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

enum { HEADS = 2, HEAD_DIM = 64, HEAD_WIDTH = HEADS * HEAD_DIM, HEAD_ELEMENTS = HEAD_WIDTH * ROWS };

static const otx_memory_config dram = {OTX_DRAM_INTERLEAVED, 0, 0, NULL, 0};
static const otx_memory_config l1 = {OTX_L1_INTERLEAVED, 0, 0, NULL, 0};
static const otx_core_range first_core = {0, 0, 0, 0};
static const otx_memory_config one_user = {OTX_L1_HEIGHT_SHARDED, ROWS, HEAD_DIM, &first_core, 1};

static bool matches_reference(
    const char* label, const otx_tensor* tensor, const double* expected, size_t expected_count, double tolerance) {
    float actual[HEAD_ELEMENTS];
    size_t count = 0;
    if (otx_to_host(tensor, OTX_FLOAT32, actual, HEAD_ELEMENTS, &count) != 0) {
        fprintf(stderr, "%s\n", otx_last_error());
        return false;
    }
    if (count != expected_count) {
        fprintf(stderr, "%s returned %zu elements, expected %zu\n", label, count, expected_count);
        return false;
    }
    double max_error = 0;
    for (size_t i = 0; i < count; ++i) {
        max_error = fmax(max_error, isfinite(actual[i]) ? fabs(actual[i] - expected[i]) : INFINITY);
    }
    const double correlation = pcc(actual, expected, count);
    printf("%s vs float64 host PCC %.8f, max abs %.8f\n", label, correlation, max_error);
    return correlation >= 0.99 && max_error <= tolerance;
}

static int check_layout(otx_dev* device) {
    const otx_core_range ranges[] = {{0, 0, 0, 0}, {1, 1, 1, 1}};
    const otx_memory_config shards = {OTX_L1_HEIGHT_SHARDED, ROWS, HEAD_DIM, ranges, 2};
    otx_tensor *x = NULL, *rank3 = NULL, *rank4 = NULL, *small = NULL, *transposed = NULL, *in_l1 = NULL;
    otx_tensor *sharded = NULL, *flat = NULL, *resharded = NULL, *in_dram = NULL, *second = NULL, *joined = NULL;
    otx_tensor *row_major = NULL, *copied = NULL, *cast = NULL, *positions = NULL, *position_slice = NULL, *bad = NULL;
    const int32_t position_data[] = {17, -1};
    float host[ROWS * HEAD_DIM], zeros[3 * HEAD_DIM] = {0};
    double expected[3 * HEAD_DIM];
    int32_t position = 0;
    size_t count = 0;
    int result = 1;

    for (int i = 0; i < ROWS * HEAD_DIM; ++i) {
        host[i] = ((i * 13) % 247 - 123) / 64.0f;
    }
    CHECK(otx_from_host(device, host, ROWS * HEAD_DIM, OTX_FLOAT32,
                        (otx_shape4){1, 1, ROWS, HEAD_DIM}, OTX_BF16, OTX_TILE, &x));
    CHECK(otx_reshape(x, DIMS(1, ROWS, HEAD_DIM), (otx_dims){0}, &rank3));
    CHECK(otx_unsqueeze_to_4d(rank3, &rank4));
    CHECK(otx_reshape(rank4, DIMS(1, 1, 2, HEAD_DIM), DIMS(1, 1, ROWS, HEAD_DIM), &small));
    CHECK(otx_free(x));
    x = NULL;
    CHECK(otx_transpose(small, 1, 2, &transposed));
    CHECK(otx_to_memory_config(transposed, l1, &in_l1));
    CHECK(otx_interleaved_to_sharded(in_l1, shards, &sharded));
    CHECK(otx_sharded_to_interleaved(sharded, OTX_L1_INTERLEAVED, &flat));
    CHECK(otx_to_memory_config(flat, shards, &resharded));
    CHECK(otx_to_memory_config(resharded, dram, &in_dram));
    CHECK(otx_slice(in_dram, DIMS(0, 1, 0, 0), DIMS(1, 2, 1, HEAD_DIM), &second));
    CHECK(otx_concat((const otx_tensor*[]){second, in_dram}, 2, 1, &joined));
    CHECK(otx_to_layout(joined, OTX_ROW_MAJOR, &row_major));
    CHECK(otx_from_host(device, zeros, 3 * HEAD_DIM, OTX_FLOAT32,
                        (otx_shape4){1, 3, 1, HEAD_DIM}, OTX_BF16, OTX_ROW_MAJOR, &copied));
    CHECK(otx_copy(row_major, copied));
    CHECK(otx_typecast(copied, OTX_FLOAT32, &cast));

    CHECK(otx_from_host_int32(device, position_data, 2, DIMS(2), &positions));
    CHECK(otx_slice(positions, DIMS(1), DIMS(2), &position_slice));
    CHECK(otx_to_host_int32(position_slice, &position, 1, &count));
    if (count != 1 || position != -1) {
        fprintf(stderr, "rank-1 INT32 slice did not preserve the signed position\n");
        goto cleanup;
    }
    puts("rank-1 INT32 position slice returned -1");

    const int32_t status = otx_reshape(rank4, DIMS(2, HEAD_DIM), DIMS(1, 2, HEAD_DIM), &bad);
    if (status == 0 || bad != NULL || *otx_last_error() == '\0') {
        fprintf(stderr, "expected a reshape error with no output handle\n");
        goto cleanup;
    }
    printf("reshape rank mismatch returned %" PRId32 " (%s)\n", status, otx_last_error());
    for (int i = 0; i < 3 * HEAD_DIM; ++i) {
        expected[i] = host[(i + HEAD_DIM) % (2 * HEAD_DIM)];
    }
    result = !matches_reference("layout, sharding, copy and typecast", cast, expected, 3 * HEAD_DIM, 0);

cleanup: {
    otx_tensor* tensors[] = {
        bad, position_slice, positions, cast, copied, row_major, joined, second, in_dram, resharded, flat,
        sharded, in_l1, transposed, small, rank4, rank3, x,
    };
    return free_tensors(tensors, sizeof(tensors) / sizeof(tensors[0])) | result;
}
}

static int check_rope(otx_dev* device) {
    const uint32_t selected = 23;
    const otx_shape4 table_shape = {1, 1, ROWS, HEAD_DIM};
    const otx_shape4 prefill_shape = {1, HEADS, ROWS, HEAD_DIM};
    otx_tensor *input = NULL, *prefill = NULL, *idx = NULL, *decode_rows = NULL, *decode_heads = NULL, *decode = NULL;
    otx_tensor *tables[2] = {0}, *row_major[2] = {0}, *gathered[2] = {0};
    otx_tensor *expanded[2] = {0}, *transposed[2] = {0}, *sharded[2] = {0};
    float table_data[2][ROWS * HEAD_DIM], host[HEAD_ELEMENTS], decode_host[HEAD_WIDTH];
    double expected[HEAD_ELEMENTS], expected_decode[HEAD_WIDTH];
    int result = 1;

    for (int i = 0; i < HEAD_ELEMENTS; ++i) {
        host[i] = ((i * 67) % 127 - 63) / 32.0f;
    }
    for (int row = 0; row < ROWS; ++row) {
        for (int col = 0; col < HEAD_DIM; ++col) {
            const double angle = row * pow(1e6, -2.0 * (col % (HEAD_DIM / 2)) / HEAD_DIM);
            table_data[0][row * HEAD_DIM + col] = (float)cos(angle);
            table_data[1][row * HEAD_DIM + col] = (float)sin(angle);
            for (int head = 0; head < HEADS; ++head) {
                const int base = (head * ROWS + row) * HEAD_DIM;
                const int partner = (col + HEAD_DIM / 2) % HEAD_DIM;
                const double rotated = col < HEAD_DIM / 2 ? -host[base + partner] : host[base + partner];
                expected[base + col] = host[base + col] * cos(angle) + rotated * sin(angle);
            }
        }
    }
    for (int head = 0; head < HEADS; ++head) {
        const int base = (head * ROWS + selected) * HEAD_DIM;
        memcpy(decode_host + head * HEAD_DIM, host + base, HEAD_DIM * sizeof(float));
        memcpy(expected_decode + head * HEAD_DIM, expected + base, HEAD_DIM * sizeof(double));
    }

    CHECK(otx_from_host(device, host, HEAD_ELEMENTS, OTX_FLOAT32, prefill_shape, OTX_BF16, OTX_TILE, &input));
    CHECK(otx_from_host_uint32(device, &selected, 1, DIMS(1, 1), &idx));
    for (int i = 0; i < 2; ++i) {
        CHECK(otx_from_host(device, table_data[i], ROWS * HEAD_DIM, OTX_FLOAT32, table_shape, OTX_BF16, OTX_TILE, &tables[i]));
        CHECK(otx_to_layout(tables[i], OTX_ROW_MAJOR, &row_major[i]));
        CHECK(otx_embedding(idx, row_major[i], OTX_TILE, &gathered[i]));
        CHECK(otx_unsqueeze_to_4d(gathered[i], &expanded[i]));
        CHECK(otx_transpose(expanded[i], 1, 2, &transposed[i]));
        CHECK(otx_interleaved_to_sharded(transposed[i], one_user, &sharded[i]));
    }
    CHECK(otx_rotary_embedding_hf(input, tables[0], tables[1], false, &prefill));
    CHECK(otx_from_host(device, decode_host, HEAD_WIDTH, OTX_FLOAT32,
                        (otx_shape4){1, 1, HEADS, HEAD_DIM}, OTX_BF16, OTX_TILE, &decode_rows));
    CHECK(otx_to_memory_config(decode_rows, one_user, &decode_heads));
    CHECK(otx_rotary_embedding_hf(decode_heads, sharded[0], sharded[1], true, &decode));
    result = !(matches_reference("prefill RoPE rotate_half", prefill, expected, HEAD_ELEMENTS, 0.03) &&
               matches_reference("decode RoPE with UINT32 gather", decode, expected_decode, HEAD_WIDTH, 0.03));

cleanup: {
    otx_tensor* tensors[] = {decode, decode_heads, decode_rows, idx, prefill, input};
    for (int i = 0; i < 2; ++i) {
        otx_tensor* rope_tables[] = {sharded[i], transposed[i], expanded[i], gathered[i], row_major[i], tables[i]};
        result |= free_tensors(rope_tables, sizeof(rope_tables) / sizeof(rope_tables[0]));
    }
    return free_tensors(tensors, sizeof(tensors) / sizeof(tensors[0])) | result;
}
}

static void host_attention(
    const float* q, const float* k, const float* v, int first, int last, double scale, double* out) {
    double weights[ROWS], max_logit = -INFINITY, sum = 0;
    for (int row = first; row <= last; ++row) {
        double dot = 0;
        for (int col = 0; col < HEAD_DIM; ++col) {
            dot += (double)q[col] * k[row * HEAD_DIM + col];
        }
        weights[row] = dot * scale;
        max_logit = fmax(max_logit, weights[row]);
    }
    for (int row = first; row <= last; ++row) {
        weights[row] = exp(weights[row] - max_logit);
        sum += weights[row];
    }
    for (int col = 0; col < HEAD_DIM; ++col) {
        double weighted = 0;
        for (int row = first; row <= last; ++row) {
            weighted += weights[row] * v[row * HEAD_DIM + col];
        }
        out[col] = weighted / sum;
    }
}

static int check_attention(otx_dev* device) {
    enum { QUERY, KEY, VALUE, GROUPS, FUSED_WIDTH = GROUPS * HEAD_WIDTH };
    const otx_compute_config compute = {OTX_HIFI4, false, true, true};
    const otx_sdpa_program_config program = {32, 32, false};
    const otx_shape4 fused_shape = {1, 1, ROWS, FUSED_WIDTH};
    const float scale = 1.0f / sqrtf(HEAD_DIM);
    const int32_t page = 1, pos = ROWS - 1;
    const uint32_t window = 16;
    otx_tensor *input = NULL, *heads[GROUPS] = {0}, *joined = NULL, *prefill = NULL;
    otx_tensor *pages = NULL, *positions = NULL, *k_cache = NULL, *v_cache = NULL;
    otx_tensor *decode_input = NULL, *decode_l1 = NULL, *decode_view = NULL, *decode_heads[GROUPS] = {0};
    otx_tensor *joined_decode = NULL, *joined_dram = NULL, *joined_row = NULL, *attended[2] = {0};
    float fused[ROWS * FUSED_WIDTH], host[GROUPS][HEAD_ELEMENTS], zeros[2 * HEAD_ELEMENTS] = {0};
    float decode_data[ROWS * FUSED_WIDTH] = {0};
    double expected[HEAD_ELEMENTS], expected_decode[HEAD_WIDTH];
    int result = 1;

    for (int row = 0; row < ROWS; ++row) {
        for (int group = 0; group < GROUPS; ++group) {
            for (int head = 0; head < HEADS; ++head) {
                for (int col = 0; col < HEAD_DIM; ++col) {
                    const float value = ((row * (41 + 2 * group) + head * 19 + col * (23 + 4 * group)) % 127 - 63) / 64.0f;
                    fused[row * FUSED_WIDTH + group * HEAD_WIDTH + head * HEAD_DIM + col] = value;
                    host[group][(head * ROWS + row) * HEAD_DIM + col] = value;
                }
            }
        }
    }
    CHECK(otx_from_host(device, fused, ROWS * FUSED_WIDTH, OTX_FLOAT32, fused_shape, OTX_BF16, OTX_TILE, &input));
    CHECK(otx_nlp_create_qkv_heads(input, HEADS, HEADS, false, &heads[QUERY], &heads[KEY], &heads[VALUE]));
    const char* const split_labels[] = {"prefill Q split", "prefill K split", "prefill V split"};
    for (int group = 0; group < GROUPS; ++group) {
        for (int i = 0; i < HEAD_ELEMENTS; ++i) {
            expected[i] = host[group][i];
        }
        if (!matches_reference(split_labels[group], heads[group], expected, HEAD_ELEMENTS, 0)) {
            goto cleanup;
        }
    }
    CHECK(otx_nlp_concat_heads(heads[QUERY], &joined));
    for (int i = 0; i < HEAD_ELEMENTS; ++i) {
        expected[i] = fused[i / HEAD_WIDTH * FUSED_WIDTH + i % HEAD_WIDTH];
    }
    if (!matches_reference("prefill head concat round trip", joined, expected, HEAD_ELEMENTS, 0)) {
        goto cleanup;
    }
    CHECK(otx_scaled_dot_product_attention(heads[QUERY], heads[KEY], heads[VALUE], true, scale, compute, program, &prefill));
    for (int head = 0; head < HEADS; ++head) {
        const int base = head * ROWS * HEAD_DIM;
        for (int row = 0; row < ROWS; ++row) {
            const int offset = base + row * HEAD_DIM;
            host_attention(host[QUERY] + offset, host[KEY] + base, host[VALUE] + base, 0, row, scale, expected + offset);
        }
    }
    if (!matches_reference("prefill causal SDPA", prefill, expected, HEAD_ELEMENTS, 0.03)) {
        goto cleanup;
    }

    CHECK(otx_from_host_int32(device, &page, 1, DIMS(1, 1), &pages));
    CHECK(otx_from_host_int32(device, &pos, 1, DIMS(1), &positions));
    CHECK(otx_from_host(device, zeros, 2 * HEAD_ELEMENTS, OTX_FLOAT32,
                        (otx_shape4){2, HEADS, ROWS, HEAD_DIM}, OTX_BF16, OTX_TILE, &k_cache));
    CHECK(otx_from_host(device, zeros, 2 * HEAD_ELEMENTS, OTX_FLOAT32,
                        (otx_shape4){2, HEADS, ROWS, HEAD_DIM}, OTX_BF16, OTX_TILE, &v_cache));
    CHECK(otx_paged_fill_cache(k_cache, heads[KEY], pages, 0));
    CHECK(otx_paged_fill_cache(v_cache, heads[VALUE], pages, 0));

    for (int i = 0; i < FUSED_WIDTH; ++i) {
        decode_data[i] = ((i * 97 + 53) % 127 - 63) / 32.0f;
    }
    CHECK(otx_from_host(device, decode_data, ROWS * FUSED_WIDTH, OTX_FLOAT32, fused_shape, OTX_BF16, OTX_TILE, &decode_input));
    CHECK(otx_to_memory_config(decode_input, l1, &decode_l1));
    CHECK(otx_reshape(decode_l1, DIMS(1, 1, 1, FUSED_WIDTH), DIMS(1, 1, ROWS, FUSED_WIDTH), &decode_view));
    CHECK(otx_nlp_create_qkv_heads_decode(
        decode_view, HEADS, HEADS, one_user, &decode_heads[QUERY], &decode_heads[KEY], &decode_heads[VALUE]));
    CHECK(otx_nlp_concat_heads_decode(decode_heads[QUERY], HEADS, &joined_decode));
    CHECK(otx_to_memory_config(joined_decode, dram, &joined_dram));
    CHECK(otx_reshape(joined_dram, DIMS(1, 1, 1, HEAD_WIDTH), DIMS(1, 1, ROWS, HEAD_WIDTH), &joined_row));
    for (int i = 0; i < HEAD_WIDTH; ++i) {
        expected_decode[i] = decode_data[i];
    }
    if (!matches_reference("decode head split and concat round trip", joined_row, expected_decode, HEAD_WIDTH, 0)) {
        goto cleanup;
    }

    CHECK(otx_paged_update_cache(k_cache, decode_heads[KEY], positions, pages));
    CHECK(otx_paged_update_cache(v_cache, decode_heads[VALUE], positions, pages));
    for (int group = KEY; group <= VALUE; ++group) {
        for (int head = 0; head < HEADS; ++head) {
            memcpy(host[group] + (head * ROWS + pos) * HEAD_DIM,
                   decode_data + group * HEAD_WIDTH + head * HEAD_DIM, HEAD_DIM * sizeof(float));
        }
    }
    for (int i = 0; i < 2; ++i) {
        const uint32_t sliding_window = i == 0 ? 0 : window;
        const int first = i == 0 ? 0 : pos + 1 - (int)window;
        CHECK(otx_paged_scaled_dot_product_attention_decode(
            decode_heads[QUERY], k_cache, v_cache, pages, positions, scale, sliding_window, compute, program, &attended[i]));
        for (int head = 0; head < HEADS; ++head) {
            const int base = head * ROWS * HEAD_DIM;
            host_attention(decode_data + head * HEAD_DIM, host[KEY] + base, host[VALUE] + base,
                           first, pos, scale, expected_decode + head * HEAD_DIM);
        }
        const char* label = i == 0 ? "paged fill/update and SDPA decode (2x32x64)" : "paged SDPA decode (window 16)";
        if (!matches_reference(label, attended[i], expected_decode, HEAD_WIDTH, 0.03)) {
            goto cleanup;
        }
    }
    result = 0;

cleanup: {
    otx_tensor* tensors[] = {
        attended[1], attended[0], joined_row, joined_dram, joined_decode, decode_heads[VALUE], decode_heads[KEY],
        decode_heads[QUERY], decode_view, decode_l1, decode_input, v_cache, k_cache, positions, pages,
        prefill, joined, heads[VALUE], heads[KEY], heads[QUERY], input,
    };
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

    result = check_padded_tile(device, 1) || check_padded_tile(device, 33) ||
             check_linear_and_reductions(device) || check_embedding_and_elementwise(device) ||
             check_layout(device) || check_rope(device) || check_attention(device);

cleanup:
    if (device && otx_close(device) != 0) {
        fprintf(stderr, "%s\n", otx_last_error());
        result = 1;
    }
    puts(result == 0 ? "C shim checks passed; device closed" : "C shim check failed");
    return result;
}
