// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/models/qwen3.py and tensix_runner/ops.py at commit 110f707.

final class Qwen3 {
    let config: Qwen3Config
    let maxSeq: UInt32
    private let device: Device
    private let matmul: ComputeConfig
    private let layouts: Qwen3DecodeLayouts
    private let rope: Rope
    private let pages: Tensor
    private let layers: [Qwen3Layer]
    private let embedding: Tensor
    private let finalNorm: Tensor
    private let head: Tensor
    private var decodeIDs = [UInt32](repeating: 0, count: Int(tensorTile))

    init(export: Export, device: Device, maxSeq: UInt32, info: DeviceInfo, checkCancellation: () throws -> Void) throws {
        let config = try export.decodeTextConfig(Qwen3Config.self)
        self.config = config
        self.device = device
        self.maxSeq = maxSeq
        // The Wormhole simulator cannot reload FP32 partial sums in matmul.
        let matmul = ComputeConfig(fp32DestAccEnabled: !(info.simulator && info.arch.hasPrefix("wormhole")))
        self.matmul = matmul
        layouts = Qwen3DecodeLayouts(config: config)
        rope = try Rope(device: device, headDim: config.headDim, maxSeq: maxSeq, theta: config.theta)
        pages = try PagedKV.pageTable(device: device, maxSeq: maxSeq)

        let weights = Qwen3Weights(export: export, device: device)
        layers = try (0..<config.layers).map { index in
            try checkCancellation()
            return try Qwen3Layer(weights: weights, index: index, config: config, maxSeq: maxSeq, matmul: matmul)
        }
        try checkCancellation()
        embedding = try device.uploadEmbedding(weights.matrix(export.embeddingName, rows: config.vocab, columns: config.hidden))
        finalNorm = try weights.norm("norm.weight", width: config.hidden)
        try checkCancellation()
        head = try device.packMatrix(
            weights.matrix(export.headName, rows: config.vocab, columns: config.hidden), format: export.headFormat
        )
    }

    func prefill(_ tokens: [UInt32]) throws -> UInt32 {
        let count = UInt32(tokens.count)
        let padded = paddedRows(count)
        let ids = try device.fromHost(
            uint32: tokens + [UInt32](repeating: 0, count: Int(padded - count)), shape: [1, padded]
        )
        var hidden = try embed(ids, count: padded)
        let rows = try rope.prefill(count: padded)
        for layer in layers {
            hidden = try layer.prefill(consume hidden, count: padded, rope: rows, pages: pages)
        }
        let last = try device.slice(hidden, begins: [0, 0, count - 1, 0], ends: [1, 1, count, config.hidden])
        return try topToken(last)
    }

    func decode(_ token: UInt32, at position: UInt32) throws -> UInt32 {
        decodeIDs[0] = token
        let ids = try device.fromHost(uint32: decodeIDs, shape: [1, tensorTile])
        let current = try device.fromHost(int32: [Int32(position)], shape: [1])
        let index = try device.fromHost(uint32: [position], shape: [1, 1])
        var hidden = try embed(ids, count: 1)
        let rows = try rope.decode(index: index, layout: layouts.heads)
        for layer in layers {
            hidden = try layer.decode(consume hidden, rope: rows, position: current, pages: pages, layouts: layouts)
        }
        return try topToken(hidden)
    }

    private func embed(_ ids: borrowing Tensor, count: UInt32) throws -> Tensor {
        let result = try device.embedding(ids, weight: embedding)
        return try device.qwenRows(result, count: count, width: config.hidden)
    }

    private func topToken(_ hidden: borrowing Tensor) throws -> UInt32 {
        let norm = try device.rmsNorm(hidden, epsilon: config.epsilon, weight: finalNorm)
        let logits = try device.linear(norm, head, config: matmul)
        let rowMajor = try device.toLayout(logits, .rowMajor)
        let best = try device.argmax(rowMajor)
        return try best.readTokenID()
    }
}
