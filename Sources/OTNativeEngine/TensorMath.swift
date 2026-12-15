// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import CTTNN

public enum MathFidelity: Sendable {
    case loFi
    case hiFi2
    case hiFi3
    case hiFi4

    var cValue: otx_math_fidelity {
        switch self {
        case .loFi: otx_math_fidelity(OTX_LOFI)
        case .hiFi2: otx_math_fidelity(OTX_HIFI2)
        case .hiFi3: otx_math_fidelity(OTX_HIFI3)
        case .hiFi4: otx_math_fidelity(OTX_HIFI4)
        }
    }
}

public struct ComputeConfig: Sendable {
    public var fidelity: MathFidelity
    public var mathApproxMode: Bool
    public var fp32DestAccEnabled: Bool
    public var packerL1Acc: Bool

    public init(
        fidelity: MathFidelity = .hiFi4, mathApproxMode: Bool = false,
        fp32DestAccEnabled: Bool = true, packerL1Acc: Bool = true
    ) {
        self.fidelity = fidelity
        self.mathApproxMode = mathApproxMode
        self.fp32DestAccEnabled = fp32DestAccEnabled
        self.packerL1Acc = packerL1Acc
    }

    var cValue: otx_compute_config {
        otx_compute_config(
            math_fidelity: fidelity.cValue, math_approx_mode: mathApproxMode,
            fp32_dest_acc_en: fp32DestAccEnabled, packer_l1_acc: packerL1Acc
        )
    }
}

extension Device {
    public func linear(
        _ a: borrowing Tensor, _ b: borrowing Tensor, config: ComputeConfig = .init()
    ) throws -> Tensor {
        try linear(a, b, biasHandle: nil, config: config)
    }

    public func linear(
        _ a: borrowing Tensor, _ b: borrowing Tensor, bias: borrowing Tensor, config: ComputeConfig = .init()
    ) throws -> Tensor {
        try linear(a, b, biasHandle: localHandle(bias), config: config)
    }

    private func linear(
        _ a: borrowing Tensor, _ b: borrowing Tensor, biasHandle: TensorHandle?, config: ComputeConfig
    ) throws -> Tensor {
        let lhs = try localHandle(a)
        let rhs = try localHandle(b)
        return try makeTensor { _, out in
            otx_linear(lhs.pointer, rhs.pointer, biasHandle?.pointer, config.cValue, &out)
        }
    }

    public func rmsNorm(_ input: borrowing Tensor, epsilon: Float) throws -> Tensor {
        try rmsNorm(input, epsilon: epsilon, weightHandle: nil)
    }

    public func rmsNorm(_ input: borrowing Tensor, epsilon: Float, weight: borrowing Tensor) throws -> Tensor {
        try rmsNorm(input, epsilon: epsilon, weightHandle: localHandle(weight))
    }

    private func rmsNorm(_ input: borrowing Tensor, epsilon: Float, weightHandle: TensorHandle?) throws -> Tensor {
        let x = try localHandle(input)
        return try makeTensor { _, out in
            otx_rms_norm(x.pointer, epsilon, weightHandle?.pointer, &out)
        }
    }

    public func add(_ a: consuming Tensor, _ b: consuming Tensor) throws -> Tensor {
        try binary(a, b) { a, b, out in otx_add(a, b, &out) }
    }

    public func multiply(_ a: consuming Tensor, _ b: consuming Tensor, siluLHS: Bool = false) throws -> Tensor {
        try binary(a, b) { a, b, out in otx_multiply(a, b, siluLHS, &out) }
    }

    public func silu(_ input: consuming Tensor) throws -> Tensor {
        defer { withExtendedLifetime(input) {} }
        let x = try localHandle(input)
        return try makeTensor { _, out in otx_silu(x.pointer, &out) }
    }

    public func embedding(
        _ indices: borrowing Tensor, weight: borrowing Tensor, layout: TensorLayout = .tile
    ) throws -> Tensor {
        try binary(indices, weight) { ids, table, out in otx_embedding(ids, table, layout.cValue, &out) }
    }

    public func argmax(_ input: consuming Tensor, keepDim: Bool = false) throws -> Tensor {
        defer { withExtendedLifetime(input) {} }
        let x = try localHandle(input)
        return try makeTensor { _, out in otx_argmax(x.pointer, keepDim, &out) }
    }

    private func localHandle(_ tensor: borrowing Tensor) throws -> TensorHandle {
        guard tensor.device === self else { throw NativeEngineError.wrongDevice }
        return tensor.handle
    }

    private func binary(
        _ a: borrowing Tensor, _ b: borrowing Tensor,
        _ body: @escaping @Sendable (OpaquePointer, OpaquePointer, inout OpaquePointer?) -> Int32
    ) throws -> Tensor {
        let lhs = try localHandle(a)
        let rhs = try localHandle(b)
        return try makeTensor { _, out in body(lhs.pointer, rhs.pointer, &out) }
    }
}
