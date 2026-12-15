// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/models/qwen3.py and tensix_runner/ops.py at commit 110f707.

final class Qwen3Layer {
    private let device: Device
    private let config: Qwen3Config
    private let matmul: ComputeConfig
    private let qkv: Tensor
    private let output: Tensor
    private let attentionNorm: Tensor
    private let mlpNorm: Tensor
    private let queryNorm: Tensor
    private let keyNorm: Tensor
    private let mlp: SwiGLU
    private let cache: PagedKV

    init(weights: Qwen3Weights, index: Int, config: Qwen3Config, maxSeq: UInt32, matmul: ComputeConfig) throws {
        let device = weights.device
        self.device = device
        self.config = config
        self.matmul = matmul
        let prefix = "layers.\(index)."
        qkv = try weights.fusedQKV(layer: index, config: config)
        output = try weights.projection("self_attn.o_proj", layer: index, rows: config.hidden, columns: config.queryWidth)
        attentionNorm = try weights.norm(prefix + "input_layernorm.weight", width: config.hidden)
        mlpNorm = try weights.norm(prefix + "post_attention_layernorm.weight", width: config.hidden)
        queryNorm = try weights.norm(prefix + "self_attn.q_norm.weight", width: config.headDim)
        keyNorm = try weights.norm(prefix + "self_attn.k_norm.weight", width: config.headDim)
        mlp = try SwiGLU(
            gate: weights.projection("mlp.gate_proj", layer: index, rows: config.intermediate, columns: config.hidden),
            up: weights.projection("mlp.up_proj", layer: index, rows: config.intermediate, columns: config.hidden),
            down: weights.projection("mlp.down_proj", layer: index, rows: config.hidden, columns: config.intermediate)
        )
        cache = try PagedKV(device: device, kvHeads: config.kvHeads, headDim: config.headDim, maxSeq: maxSeq)
    }

    func prefill(
        _ input: consuming Tensor, count: UInt32, rope: borrowing RopeRows, pages: borrowing Tensor
    ) throws -> Tensor {
        let attention: Tensor
        do {
            let heads = try projectPrefill(input)
            let query = try device.rmsNorm(heads.query, epsilon: config.epsilon, weight: queryNorm)
            let key = try device.rmsNorm(heads.key, epsilon: config.epsilon, weight: keyNorm)
            let q = try device.rotaryEmbeddingHF(query, cos: rope.cosine, sin: rope.sine)
            let k = try device.rotaryEmbeddingHF(key, cos: rope.cosine, sin: rope.sine)
            try cache.fill(keys: k, values: heads.value, table: pages)
            attention = try device.scaledDotProductAttention(
                q, keys: k, values: heads.value, scale: config.attentionScale
            )
        }
        let joined = try device.concatHeads(attention)
        return try finish(input, attention: joined, count: count)
    }

    func decode(
        _ input: consuming Tensor, rope: borrowing RopeRows, position: borrowing Tensor,
        pages: borrowing Tensor, layouts: Qwen3DecodeLayouts
    ) throws -> Tensor {
        let attention: Tensor
        do {
            let heads = try projectDecode(input, memory: layouts.heads)
            let query = try normalizeDecodeHead(heads.query, weight: queryNorm, memory: layouts.heads)
            let key = try normalizeDecodeHead(heads.key, weight: keyNorm, memory: layouts.heads)
            let q = try device.rotaryEmbeddingHF(query, cos: rope.cosine, sin: rope.sine, isDecodeMode: true)
            let k = try device.rotaryEmbeddingHF(key, cos: rope.cosine, sin: rope.sine, isDecodeMode: true)
            try cache.update(keys: k, values: heads.value, position: position, table: pages)
            attention = try cache.attend(q, position: position, table: pages, scale: config.attentionScale)
        }
        let sharded = try device.toMemoryConfig(attention, layouts.attention)
        let joined = try device.concatHeadsDecode(sharded, numHeads: config.heads)
        let interleaved = try device.toMemoryConfig(joined, .dram)
        let row = try device.qwenRows(interleaved, count: 1, width: config.queryWidth)
        return try finish(input, attention: row, count: 1)
    }

    private func projectPrefill(_ input: borrowing Tensor) throws -> QKVHeads {
        let norm = try device.rmsNorm(input, epsilon: config.epsilon, weight: attentionNorm)
        let fused = try device.linear(norm, qkv, config: matmul)
        return try device.createQKVHeads(fused, numHeads: config.heads, numKVHeads: config.kvHeads)
    }

    private func projectDecode(_ input: borrowing Tensor, memory: TensorMemoryConfig) throws -> QKVHeads {
        let norm = try device.rmsNorm(input, epsilon: config.epsilon, weight: attentionNorm)
        let inputRow = try device.qwenRows(norm, count: 1, width: config.hidden)
        let fused = try device.linearL1(inputRow, qkv, fp32: matmul.fp32DestAccEnabled)
        let fusedRow = try device.qwenRows(fused, count: 1, width: config.qkvWidth)
        return try device.createQKVHeadsDecode(fusedRow, numHeads: config.heads, numKVHeads: config.kvHeads, memory: memory)
    }

    private func normalizeDecodeHead(
        _ head: borrowing Tensor, weight: borrowing Tensor, memory: TensorMemoryConfig
    ) throws -> Tensor {
        let interleaved = try device.toMemoryConfig(head, .l1)
        let norm = try device.rmsNormL1(interleaved, epsilon: config.epsilon, weight: weight)
        return try device.toMemoryConfig(norm, memory)
    }

    private func finish(_ input: consuming Tensor, attention: consuming Tensor, count: UInt32) throws -> Tensor {
        let projected = try device.linear(attention, output, config: matmul)
        let outputRows = try device.qwenRows(projected, count: count, width: config.hidden)
        let residual = try device.add(input, outputRows)
        let norm = try device.rmsNorm(residual, epsilon: config.epsilon, weight: mlpNorm)
        let activated = try mlp.apply(norm, config: matmul)
        let mlpRows = try device.qwenRows(activated, count: count, width: config.hidden)
        return try device.add(residual, mlpRows)
    }
}
