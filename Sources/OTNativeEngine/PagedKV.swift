// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/kv.py at commit 110f707.

final class PagedKV {
    private let device: Device
    private let keys: Tensor
    private let values: Tensor
    private let program: SDPAProgramConfig

    init(device: Device, kvHeads: UInt32, headDim: UInt32, maxSeq: UInt32) throws {
        self.device = device
        let shape: Shape4D = (maxSeq / tensorTile, kvHeads, tensorTile, headDim)
        keys = try device.zerosBF16(shape)
        values = try device.zerosBF16(shape)
        let sequenceDivisor = UInt32(1) << maxSeq.trailingZeroBitCount
        program = SDPAProgramConfig(kChunkSize: min(512, sequenceDivisor, 32_768 / headDim))
    }

    static func pageTable(device: Device, maxSeq: UInt32) throws -> Tensor {
        let pages = maxSeq / tensorTile
        return try device.fromHost(int32: (0..<pages).map(Int32.init), shape: [1, pages])
    }

    func fill(keys k: borrowing Tensor, values v: borrowing Tensor, table: borrowing Tensor) throws {
        try device.pagedFillCache(keys, input: k, pageTable: table)
        try device.pagedFillCache(values, input: v, pageTable: table)
    }

    func update(
        keys k: borrowing Tensor, values v: borrowing Tensor, position: borrowing Tensor, table: borrowing Tensor
    ) throws {
        try device.pagedUpdateCache(keys, input: k, positions: position, pageTable: table)
        try device.pagedUpdateCache(values, input: v, positions: position, pageTable: table)
    }

    func attend(
        _ query: borrowing Tensor, position: borrowing Tensor, table: borrowing Tensor, scale: Float
    ) throws -> Tensor {
        try device.pagedScaledDotProductAttentionDecode(
            query, keys: keys, values: values, pageTable: table, positions: position, scale: scale, program: program
        )
    }
}
