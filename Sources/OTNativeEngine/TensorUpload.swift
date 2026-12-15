// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import CTTNN

public typealias Shape4D = (UInt32, UInt32, UInt32, UInt32)

public enum TensorLayout: Sendable {
    case tile
    case rowMajor

    var cValue: otx_layout {
        switch self {
        case .tile: otx_layout(OTX_TILE)
        case .rowMajor: otx_layout(OTX_ROW_MAJOR)
        }
    }
}

public enum FloatingPointFormat: Sendable {
    case bf16
    case bfp8B
    case bfp4B

    var cValue: otx_dtype {
        switch self {
        case .bf16: otx_dtype(OTX_BF16)
        case .bfp8B: otx_dtype(OTX_BFP8_B)
        case .bfp4B: otx_dtype(OTX_BFP4_B)
        }
    }
}

extension Device {
    public func fromHost(
        _ values: [Float], shape: Shape4D, dtype: FloatingPointFormat = .bf16, layout: TensorLayout = .tile
    ) throws -> Tensor {
        try upload(values, shape: shape, hostType: otx_dtype(OTX_FLOAT32), dtype: dtype.cValue, layout: layout)
    }

    /// Each UInt16 contains the raw bits of a BF16 value.
    public func fromHost(
        bf16 values: [UInt16], shape: Shape4D, dtype: FloatingPointFormat = .bf16, layout: TensorLayout = .tile
    ) throws -> Tensor {
        try upload(values, shape: shape, hostType: otx_dtype(OTX_BF16), dtype: dtype.cValue, layout: layout)
    }

    public func fromHost(uint32 values: [UInt32], shape: Shape4D, layout: TensorLayout = .rowMajor) throws -> Tensor {
        try upload(values, shape: shape, hostType: otx_dtype(OTX_UINT32), dtype: otx_dtype(OTX_UINT32), layout: layout)
    }

    private func upload<Element: Sendable>(
        _ values: [Element], shape: Shape4D, hostType: otx_dtype, dtype: otx_dtype, layout: TensorLayout
    ) throws -> Tensor {
        try makeTensor { device, out in
            values.withUnsafeBufferPointer { buffer in
                let dimensions = otx_shape4(d0: shape.0, d1: shape.1, d2: shape.2, d3: shape.3)
                return otx_from_host(device, buffer.baseAddress, buffer.count, hostType, dimensions, dtype, layout.cValue, &out)
            }
        }
    }
}
