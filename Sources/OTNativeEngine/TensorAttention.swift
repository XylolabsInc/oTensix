// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import CTTNN

public struct QKVHeads: ~Copyable, Sendable {
    public var query: Tensor
    public var key: Tensor
    public var value: Tensor
}

public struct SDPAProgramConfig: Sendable {
    public var qChunkSize: UInt32
    public var kChunkSize: UInt32
    public var expApproxMode: Bool

    public init(qChunkSize: UInt32 = 32, kChunkSize: UInt32 = 32, expApproxMode: Bool = false) {
        self.qChunkSize = qChunkSize
        self.kChunkSize = kChunkSize
        self.expApproxMode = expApproxMode
    }

    var cValue: otx_sdpa_program_config {
        otx_sdpa_program_config(q_chunk_size: qChunkSize, k_chunk_size: kChunkSize, exp_approx_mode: expApproxMode)
    }
}

extension Device {
    public func createQKVHeads(
        _ fused: borrowing Tensor, numHeads: UInt32, numKVHeads: UInt32, transposeKHeads: Bool = false
    ) throws -> QKVHeads {
        try makeQKVHeads(fused) { fused, q, k, v in
            otx_nlp_create_qkv_heads(fused, numHeads, numKVHeads, transposeKHeads, &q, &k, &v)
        }
    }

    public func createQKVHeadsDecode(
        _ fused: borrowing Tensor, numHeads: UInt32, numKVHeads: UInt32, memory: TensorMemoryConfig
    ) throws -> QKVHeads {
        try makeQKVHeads(fused) { fused, q, k, v in
            memory.withCValue { otx_nlp_create_qkv_heads_decode(fused, numHeads, numKVHeads, $0, &q, &k, &v) }
        }
    }

    public func concatHeads(_ input: borrowing Tensor) throws -> Tensor {
        try applyTensor(input) { otx_nlp_concat_heads($0, &$1) }
    }

    public func concatHeadsDecode(_ input: borrowing Tensor, numHeads: UInt32) throws -> Tensor {
        try applyTensor(input) { otx_nlp_concat_heads_decode($0, numHeads, &$1) }
    }

    public func rotaryEmbeddingHF(
        _ input: borrowing Tensor, cos: borrowing Tensor, sin: borrowing Tensor, isDecodeMode: Bool = false
    ) throws -> Tensor {
        let cosTable = try localTensorHandle(cos)
        let sinTable = try localTensorHandle(sin)
        return try applyTensor(input) { input, out in
            otx_rotary_embedding_hf(input, cosTable.pointer, sinTable.pointer, isDecodeMode, &out)
        }
    }

    public func pagedFillCache(
        _ cache: borrowing Tensor, input: borrowing Tensor, pageTable: borrowing Tensor, batchIndex: UInt32 = 0
    ) throws {
        let cache = try localTensorHandle(cache)
        let input = try localTensorHandle(input)
        let table = try localTensorHandle(pageTable)
        try call { _ in
            try checkStatus(otx_paged_fill_cache(cache.pointer, input.pointer, table.pointer, batchIndex))
        }
    }

    public func pagedUpdateCache(
        _ cache: borrowing Tensor, input: borrowing Tensor, positions: borrowing Tensor, pageTable: borrowing Tensor
    ) throws {
        let cache = try localTensorHandle(cache)
        let input = try localTensorHandle(input)
        let positions = try localTensorHandle(positions)
        let table = try localTensorHandle(pageTable)
        try call { _ in
            try checkStatus(otx_paged_update_cache(cache.pointer, input.pointer, positions.pointer, table.pointer))
        }
    }

    public func scaledDotProductAttention(
        _ query: borrowing Tensor, keys: borrowing Tensor, values: borrowing Tensor,
        isCausal: Bool = true, scale: Float, compute: ComputeConfig = .init(), program: SDPAProgramConfig = .init()
    ) throws -> Tensor {
        let keys = try localTensorHandle(keys)
        let values = try localTensorHandle(values)
        return try applyTensor(query) { query, out in
            otx_scaled_dot_product_attention(
                query, keys.pointer, values.pointer, isCausal, scale, compute.cValue, program.cValue, &out
            )
        }
    }

    public func pagedScaledDotProductAttentionDecode(
        _ query: borrowing Tensor, keys: borrowing Tensor, values: borrowing Tensor,
        pageTable: borrowing Tensor, positions: borrowing Tensor, scale: Float, slidingWindowSize: UInt32? = nil,
        compute: ComputeConfig = .init(), program: SDPAProgramConfig = .init()
    ) throws -> Tensor {
        let keys = try localTensorHandle(keys)
        let values = try localTensorHandle(values)
        let table = try localTensorHandle(pageTable)
        let positions = try localTensorHandle(positions)
        return try applyTensor(query) { query, out in
            otx_paged_scaled_dot_product_attention_decode(
                query, keys.pointer, values.pointer, table.pointer, positions.pointer, scale,
                slidingWindowSize ?? 0, compute.cValue, program.cValue, &out
            )
        }
    }

    /// Capture and replay require a physical device with a trace region.
    public func beginTraceCapture(queueID: UInt8 = 0) throws -> UInt32 {
        try call { device in
            var trace: otx_trace_id = 0
            try checkStatus(otx_begin_trace_capture(device, queueID, &trace))
            return trace
        }
    }

    public func endTraceCapture(_ trace: UInt32, queueID: UInt8 = 0) throws {
        try call { try checkStatus(otx_end_trace_capture($0, trace, queueID)) }
    }

    public func executeTrace(_ trace: UInt32, queueID: UInt8 = 0, blocking: Bool = false) throws {
        try call { try checkStatus(otx_execute_trace($0, trace, queueID, blocking)) }
    }

    public func releaseTrace(_ trace: UInt32) throws {
        try call { try checkStatus(otx_release_trace($0, trace)) }
    }

    private func makeQKVHeads(
        _ fused: borrowing Tensor,
        _ body: @escaping @Sendable (OpaquePointer, inout OpaquePointer?, inout OpaquePointer?, inout OpaquePointer?) -> Int32
    ) throws -> QKVHeads {
        let fused = try localTensorHandle(fused)
        let (query, key, value) = try call { _ in
            var q: OpaquePointer?
            var k: OpaquePointer?
            var v: OpaquePointer?
            try checkStatus(body(fused.pointer, &q, &k, &v))
            guard let q, let k, let v else { throw NativeEngineError.missingHandle }
            return (TensorHandle(pointer: q), TensorHandle(pointer: k), TensorHandle(pointer: v))
        }
        return QKVHeads(
            query: Tensor(device: self, handle: query),
            key: Tensor(device: self, handle: key),
            value: Tensor(device: self, handle: value)
        )
    }
}
