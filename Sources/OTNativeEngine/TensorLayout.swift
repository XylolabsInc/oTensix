// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import CTTNN

public struct TensorCoreRange: Sendable {
    public var startX: UInt32
    public var startY: UInt32
    public var endX: UInt32
    public var endY: UInt32

    public init(startX: UInt32, startY: UInt32, endX: UInt32, endY: UInt32) {
        self.startX = startX
        self.startY = startY
        self.endX = endX
        self.endY = endY
    }

    var cValue: otx_core_range {
        otx_core_range(start_x: startX, start_y: startY, end_x: endX, end_y: endY)
    }
}

public enum InterleavedMemory: Sendable {
    case dram
    case l1

    var cValue: otx_memory_kind {
        switch self {
        case .dram: otx_memory_kind(OTX_DRAM_INTERLEAVED)
        case .l1: otx_memory_kind(OTX_L1_INTERLEAVED)
        }
    }
}

public enum TensorMemoryConfig: Sendable {
    case interleaved(InterleavedMemory)
    case heightSharded(ranges: [TensorCoreRange], height: UInt32, width: UInt32)

    public static let dram = Self.interleaved(.dram)
    public static let l1 = Self.interleaved(.l1)

    func withCValue<Result>(_ body: (otx_memory_config) -> Result) -> Result {
        switch self {
        case .interleaved(let memory):
            body(otx_memory_config(kind: memory.cValue, shard_height: 0, shard_width: 0, ranges: nil, range_count: 0))
        case .heightSharded(let ranges, let height, let width):
            ranges.map(\.cValue).withUnsafeBufferPointer { buffer in
                body(otx_memory_config(
                    kind: otx_memory_kind(OTX_L1_HEIGHT_SHARDED), shard_height: height, shard_width: width,
                    ranges: buffer.baseAddress, range_count: buffer.count
                ))
            }
        }
    }
}

public enum TensorDataType: Sendable {
    case float32
    case floatingPoint(FloatingPointFormat)
    case int32
    case uint32

    var cValue: otx_dtype {
        switch self {
        case .float32: otx_dtype(OTX_FLOAT32)
        case .floatingPoint(let format): format.cValue
        case .int32: otx_dtype(OTX_INT32)
        case .uint32: otx_dtype(OTX_UINT32)
        }
    }
}

extension Device {
    public func fromHost(int32 values: [Int32], shape: [UInt32]) throws -> Tensor {
        try makeTensor { device, out in
            values.withUnsafeBufferPointer { buffer in
                shape.withDimensions { otx_from_host_int32(device, buffer.baseAddress, buffer.count, $0, &out) }
            }
        }
    }

    public func fromHost(uint32 values: [UInt32], shape: [UInt32]) throws -> Tensor {
        try makeTensor { device, out in
            values.withUnsafeBufferPointer { buffer in
                shape.withDimensions { otx_from_host_uint32(device, buffer.baseAddress, buffer.count, $0, &out) }
            }
        }
    }

    public func reshape(
        _ input: borrowing Tensor, shape: [UInt32], paddedShape: [UInt32]? = nil
    ) throws -> Tensor {
        try applyTensor(input) { input, out in
            shape.withDimensions { logical in
                if let paddedShape {
                    return paddedShape.withDimensions { otx_reshape(input, logical, $0, &out) }
                }
                return otx_reshape(input, logical, otx_dims(), &out)
            }
        }
    }

    public func slice(_ input: borrowing Tensor, begins: [UInt32], ends: [UInt32]) throws -> Tensor {
        try applyTensor(input) { input, out in
            begins.withDimensions { first in
                ends.withDimensions { otx_slice(input, first, $0, &out) }
            }
        }
    }

    public func concat(_ inputs: borrowing Span<Tensor>, dim: Int32) throws -> Tensor {
        var handles: [TensorHandle] = []
        handles.reserveCapacity(inputs.count)
        for index in 0..<inputs.count {
            handles.append(try localTensorHandle(inputs[index]))
        }
        return try concat(handles, dim: dim)
    }

    public func concat(_ a: borrowing Tensor, _ b: borrowing Tensor, dim: Int32) throws -> Tensor {
        try concat([localTensorHandle(a), localTensorHandle(b)], dim: dim)
    }

    private func concat(_ handles: [TensorHandle], dim: Int32) throws -> Tensor {
        try makeTensor { _, out in
            handles.map { Optional($0.pointer) }.withUnsafeBufferPointer { inputs in
                otx_concat(inputs.baseAddress, inputs.count, dim, &out)
            }
        }
    }

    public func transpose(_ input: borrowing Tensor, _ dim1: Int32, _ dim2: Int32) throws -> Tensor {
        try applyTensor(input) { otx_transpose($0, dim1, dim2, &$1) }
    }

    public func unsqueezeTo4D(_ input: borrowing Tensor) throws -> Tensor {
        try applyTensor(input) { otx_unsqueeze_to_4d($0, &$1) }
    }

    public func toLayout(_ input: borrowing Tensor, _ layout: TensorLayout) throws -> Tensor {
        try applyTensor(input) { otx_to_layout($0, layout.cValue, &$1) }
    }

    public func toMemoryConfig(_ input: borrowing Tensor, _ memory: TensorMemoryConfig) throws -> Tensor {
        try applyTensor(input) { input, out in
            memory.withCValue { otx_to_memory_config(input, $0, &out) }
        }
    }

    public func typecast(_ input: borrowing Tensor, to dtype: TensorDataType) throws -> Tensor {
        try applyTensor(input) { otx_typecast($0, dtype.cValue, &$1) }
    }

    public func copy(_ source: borrowing Tensor, to destination: borrowing Tensor) throws {
        let input = try localTensorHandle(source)
        let output = try localTensorHandle(destination)
        try call { _ in
            try checkStatus(otx_copy(input.pointer, output.pointer))
        }
    }

    public func interleavedToSharded(_ input: borrowing Tensor, _ memory: TensorMemoryConfig) throws -> Tensor {
        try applyTensor(input) { input, out in
            memory.withCValue { otx_interleaved_to_sharded(input, $0, &out) }
        }
    }

    public func shardedToInterleaved(_ input: borrowing Tensor, _ memory: InterleavedMemory = .dram) throws -> Tensor {
        try applyTensor(input) { otx_sharded_to_interleaved($0, memory.cValue, &$1) }
    }

    func localTensorHandle(_ tensor: borrowing Tensor) throws -> TensorHandle {
        guard tensor.device === self else { throw NativeEngineError.wrongDevice }
        return tensor.handle
    }

    func applyTensor(
        _ tensor: borrowing Tensor,
        _ body: @escaping @Sendable (OpaquePointer, inout OpaquePointer?) -> Int32
    ) throws -> Tensor {
        let input = try localTensorHandle(tensor)
        return try makeTensor { _, out in body(input.pointer, &out) }
    }
}

extension Tensor {
    public borrowing func toInt32() throws -> [Int32] {
        try device.call { [handle] _ in
            var count = 0
            try checkStatus(otx_to_host_int32(handle.pointer, nil, 0, &count))
            return try Array(unsafeUninitializedCapacity: count) { buffer, initialized in
                try checkStatus(otx_to_host_int32(handle.pointer, buffer.baseAddress, buffer.count, &initialized))
            }
        }
    }
}

private extension Array where Element == UInt32 {
    func withDimensions<Result>(_ body: (otx_dims) -> Result) -> Result {
        withUnsafeBufferPointer { body(otx_dims(dims: $0.baseAddress, rank: $0.count)) }
    }
}
