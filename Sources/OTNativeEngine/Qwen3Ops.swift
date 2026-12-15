// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/ops.py and tensix_runner/models/qwen3.py at commit 110f707.

import CTTNN

extension Device {
    func zerosBF16(_ shape: Shape4D) throws -> Tensor {
        try makeTensor { device, out in
            otx_zeros_bf16(device, otx_shape4(d0: shape.0, d1: shape.1, d2: shape.2, d3: shape.3), &out)
        }
    }

    func linearL1(_ input: borrowing Tensor, _ weight: borrowing Tensor, fp32: Bool) throws -> Tensor {
        let weight = try localTensorHandle(weight)
        return try applyTensor(input) { input, out in otx_linear_l1(input, weight.pointer, fp32, &out) }
    }

    func rmsNormL1(_ input: borrowing Tensor, epsilon: Float, weight: borrowing Tensor) throws -> Tensor {
        let weight = try localTensorHandle(weight)
        return try applyTensor(input) { input, out in otx_rms_norm_l1(input, epsilon, weight.pointer, &out) }
    }

    // Some tiled ops expose the padding rows as logical rows.
    func qwenRows(_ input: borrowing Tensor, count: UInt32, width: UInt32) throws -> Tensor {
        try reshape(input, shape: [1, 1, count, width], paddedShape: [1, 1, paddedRows(count), width])
    }
}

extension Tensor {
    borrowing func readTokenID() throws -> UInt32 {
        try device.call { [handle] _ in
            var token: UInt32 = 0
            var count = 0
            try checkStatus(otx_to_host(handle.pointer, otx_dtype(OTX_UINT32), &token, 1, &count))
            guard count == 1 else { throw ExportError("Qwen3 argmax did not return one token ID") }
            return token
        }
    }
}

struct SwiGLU: ~Copyable {
    let gate: Tensor
    let up: Tensor
    let down: Tensor

    borrowing func apply(_ input: borrowing Tensor, config: ComputeConfig) throws -> Tensor {
        let device = input.device
        let gated = try device.linear(input, gate, config: config)
        let expanded = try device.linear(input, up, config: config)
        let product = try device.multiply(gated, expanded, siluLHS: true)
        return try device.linear(product, down, config: config)
    }
}
