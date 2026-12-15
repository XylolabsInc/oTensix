// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/rope.py at commit 110f707.

import Foundation

struct RopeRows: ~Copyable {
    let cosine: Tensor
    let sine: Tensor
}

final class Rope {
    private let device: Device
    private let width: UInt32
    private let tiled: RopeRows
    private let rowMajor: RopeRows

    init(device: Device, headDim: UInt32, maxSeq: UInt32, theta: Float) throws {
        self.device = device
        width = headDim
        let half = Int(headDim / 2)
        let frequencies = (0..<half).map { 1 / powf(theta, Float(2 * $0) / Float(headDim)) }
        var cosine = [Float](repeating: 0, count: Int(maxSeq) * Int(headDim))
        var sine = cosine
        for position in 0..<Int(maxSeq) {
            let first = position * Int(headDim)
            for (pair, frequency) in frequencies.enumerated() {
                let angle = Float(position) * frequency
                let c = cosf(angle)
                let s = sinf(angle)
                cosine[first + pair] = c
                cosine[first + pair + half] = c
                sine[first + pair] = s
                sine[first + pair + half] = s
            }
        }
        let shape: Shape4D = (1, 1, maxSeq, headDim)
        tiled = try RopeRows(
            cosine: device.fromHost(cosine, shape: shape),
            sine: device.fromHost(sine, shape: shape)
        )
        rowMajor = try RopeRows(
            cosine: device.fromHost(cosine, shape: shape, layout: .rowMajor),
            sine: device.fromHost(sine, shape: shape, layout: .rowMajor)
        )
    }

    func prefill(count: UInt32) throws -> RopeRows {
        let begins: [UInt32] = [0, 0, 0, 0]
        let ends: [UInt32] = [1, 1, count, width]
        return try RopeRows(
            cosine: device.slice(tiled.cosine, begins: begins, ends: ends),
            sine: device.slice(tiled.sine, begins: begins, ends: ends)
        )
    }

    func decode(index: borrowing Tensor, layout: TensorMemoryConfig) throws -> RopeRows {
        try RopeRows(
            cosine: gather(index, table: rowMajor.cosine, layout: layout),
            sine: gather(index, table: rowMajor.sine, layout: layout)
        )
    }

    private func gather(
        _ index: borrowing Tensor, table: borrowing Tensor, layout: TensorMemoryConfig
    ) throws -> Tensor {
        let row = try device.embedding(index, weight: table)
        let rank4 = try device.unsqueezeTo4D(row)
        let headOrder = try device.transpose(rank4, 1, 2)
        return try device.interleavedToSharded(headOrder, layout)
    }
}
