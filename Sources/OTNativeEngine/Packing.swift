// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/weights.py and tensix_runner/models/qwen3.py at commit 110f707.

extension Device {
    /// Uploads a stored [out, in] linear weight as [1, 1, in, out] in tiled DRAM.
    /// TT-NN's BFP packing converts negative zero to positive zero.
    public func packMatrix(_ tensor: SafetensorsTensor, format: FloatingPointFormat) throws -> Tensor {
        let (rows, columns) = try matrixDimensions(tensor)
        let shape: Shape4D = (1, 1, columns, rows)
        switch format {
        case .bf16:
            let values = try hostTransposed(tensor, rows: Int(rows), columns: Int(columns)) { $0 }
            return try fromHost(bf16: values, shape: shape)
        case .bfp4B, .bfp8B:
            let values = try hostTransposed(tensor, rows: Int(rows), columns: Int(columns)) {
                Float(bitPattern: UInt32($0) << 16)
            }
            return try fromHost(values, shape: shape, dtype: format)
        }
    }

    /// Embedding lookup indexes the stored [vocab, hidden] table by row.
    public func uploadEmbedding(_ tensor: SafetensorsTensor) throws -> Tensor {
        let (rows, columns) = try matrixDimensions(tensor)
        return try fromHost(bf16: tensor.readBF16(), shape: (1, 1, rows, columns), layout: .rowMajor)
    }
}

private func matrixDimensions(_ tensor: SafetensorsTensor) throws -> (rows: UInt32, columns: UInt32) {
    guard tensor.shape.count == 2,
          let rows = UInt32(exactly: tensor.shape[0]), rows > 0,
          let columns = UInt32(exactly: tensor.shape[1]), columns > 0
    else {
        throw ExportError("\(tensor.name): expected a nonempty matrix with 32-bit dimensions, found \(tensor.shape)")
    }
    return (rows, columns)
}

private func hostTransposed<Element>(
    _ tensor: SafetensorsTensor, rows: Int, columns: Int, convert: (UInt16) -> Element
) throws -> [Element] {
    try tensor.requireBF16()
    return try tensor.withUnsafeBytes { source in
        Array(unsafeUninitializedCapacity: tensor.elementCount) { buffer, initialized in
            let destination = buffer.baseAddress!
            // Keep both input and output cache lines in use while transposing.
            let block = 32
            for firstRow in stride(from: 0, to: rows, by: block) {
                for firstColumn in stride(from: 0, to: columns, by: block) {
                    for row in firstRow..<min(firstRow + block, rows) {
                        for column in firstColumn..<min(firstColumn + block, columns) {
                            let offset = (row * columns + column) * 2
                            let bits = UInt16(littleEndian: source.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                            destination.advanced(by: column * rows + row).initialize(to: convert(bits))
                        }
                    }
                }
            }
            initialized = buffer.count
        }
    }
}
