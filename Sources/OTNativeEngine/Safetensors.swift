// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/export.py at commit 110f707.

import Foundation

public struct SafetensorsTensor: Sendable {
    public let name: String
    public let dtype: String
    public let shape: [Int]
    public let elementCount: Int
    /// Absolute file offsets, including the header.
    public let byteRange: Range<Int>

    fileprivate let file: SafetensorsFile

    /// Maps just this tensor. The bytes are valid only during the closure.
    public func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) throws -> Result {
        try file.withMapping(byteRange, body)
    }

    /// Returns the stored BF16 bit patterns in row-major order.
    public func readBF16() throws -> [UInt16] {
        try requireBF16()
        return try withUnsafeBytes { bytes in
            (0..<elementCount).map { index in
                UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self))
            }
        }
    }

    func requireBF16() throws {
        guard dtype == "BF16" else {
            throw ExportError("\(name): expected BF16, found \(dtype)")
        }
    }
}

extension SafetensorsFile {
    func readHeader() throws -> [String: SafetensorsTensor] {
        let prefixSize = MemoryLayout<UInt64>.size
        let maxHeaderSize = 100_000_000
        guard size >= prefixSize else { throw ExportError("\(url.path): missing safetensors header length") }
        let headerSize = try withMapping(0..<prefixSize) {
            UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))
        }
        guard headerSize > 0, headerSize <= maxHeaderSize, headerSize <= size - prefixSize else {
            throw ExportError("\(url.path): invalid safetensors header length \(headerSize)")
        }

        let dataStart = prefixSize + Int(headerSize)
        let header = try withMapping(prefixSize..<dataStart) { bytes in
            guard bytes.first == 0x7B else { throw ExportError("\(url.path): expected a JSON object in the header") }
            return try JSONDecoder().decode([String: HeaderValue].self, from: Data(bytes))
        }

        var tensors: [String: SafetensorsTensor] = [:]
        for (name, value) in header {
            guard case .tensor(let entry) = value else { continue }
            let offsets = entry.offsets
            guard offsets.count == 2, offsets[0] >= 0, offsets[0] <= offsets[1],
                  offsets[1] <= size - dataStart
            else {
                throw ExportError("\(url.path): invalid byte range for \(name)")
            }
            let range = (dataStart + offsets[0])..<(dataStart + offsets[1])
            let count = try entry.elementCount(name: name, url: url, byteCount: range.count)
            tensors[name] = SafetensorsTensor(
                name: name, dtype: entry.dtype, shape: entry.shape, elementCount: count, byteRange: range, file: self
            )
        }

        var end = dataStart
        for range in tensors.values.map(\.byteRange).sorted(by: {
            ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound)
        }) {
            guard range.lowerBound == end else {
                throw ExportError("\(url.path): overlapping or noncontiguous tensor byte ranges")
            }
            end = range.upperBound
        }
        guard end == size else { throw ExportError("\(url.path): tensor byte ranges do not cover the payload") }
        return tensors
    }
}

private enum HeaderValue: Decodable {
    case metadata
    case tensor(HeaderEntry)

    init(from decoder: any Decoder) throws {
        if decoder.codingPath.last?.stringValue == "__metadata__" {
            _ = try [String: String](from: decoder)
            self = .metadata
        } else {
            self = .tensor(try HeaderEntry(from: decoder))
        }
    }
}

private struct HeaderEntry: Decodable {
    let dtype: String
    let shape: [Int]
    let offsets: [Int]

    enum CodingKeys: String, CodingKey {
        case dtype, shape
        case offsets = "data_offsets"
    }

    func elementCount(name: String, url: URL, byteCount: Int) throws -> Int {
        guard let bits = Self.bitsByDtype[dtype] else {
            throw ExportError("\(url.path): unknown safetensors dtype \(dtype) for \(name)")
        }
        var count = 1
        for dimension in shape where dimension != 0 {
            let (product, overflow) = count.multipliedReportingOverflow(by: dimension)
            guard dimension > 0, !overflow else { throw ExportError("\(url.path): invalid shape for \(name)") }
            count = product
        }
        if shape.contains(0) { count = 0 }
        let (bitCount, overflow) = count.multipliedReportingOverflow(by: bits)
        guard !overflow, bitCount % 8 == 0, bitCount / 8 == byteCount else {
            throw ExportError("\(url.path): byte range does not match the shape and dtype of \(name)")
        }
        return count
    }

    private static let bitsByDtype: [String: Int] = [
        "F4": 4, "F6_E2M3": 6, "F6_E3M2": 6,
        "BOOL": 8, "U8": 8, "I8": 8, "F8_E5M2": 8, "F8_E4M3": 8, "F8_E8M0": 8,
        "F8_E4M3FNUZ": 8, "F8_E5M2FNUZ": 8,
        "BF16": 16, "F16": 16, "I16": 16, "U16": 16,
        "F32": 32, "I32": 32, "U32": 32,
        "F64": 64, "I64": 64, "U64": 64, "C64": 64,
    ]
}
