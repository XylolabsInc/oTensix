// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine

struct WorkerEmbeddingRequest: Encodable {
    let id: String
    let params: EmbeddingParams

    private enum CodingKeys: String, CodingKey {
        case type, id, inputs, pooling, normalize, truncate, dimensions, maxTokens = "max_tokens", dtype
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode("embed", forKey: .type)
        try fields.encode(id, forKey: .id)
        try fields.encode(params.inputs, forKey: .inputs)
        try fields.encode("model", forKey: .pooling)
        try fields.encode(true, forKey: .normalize)
        try fields.encode(params.truncate, forKey: .truncate)
        try fields.encode(params.dimensions, forKey: .dimensions)
        try fields.encode(params.maxTokens, forKey: .maxTokens)
        try fields.encode("f32", forKey: .dtype)
    }
}

struct WorkerEmbeddingReply: Sendable {
    private struct Metadata: Decodable, Sendable {
        let id: String
        let dtype: String
        let encoding: String
        let dimensions: Int
        let promptTokens: Int
        let seconds: Double

        private enum CodingKeys: String, CodingKey {
            case id, dtype, encoding, dimensions, promptTokens = "prompt_tokens", seconds
        }
    }

    private let metadata: Metadata
    private let embeddings: [ArraySlice<UInt8>]
    var id: String { metadata.id }

    init(_ fields: JSONFields, in payload: [UInt8]) throws {
        guard let raw = fields["embeddings"],
              let embeddings = try? fields.strings("embeddings", limit: EmbeddingLimits.inputs),
              !embeddings.isEmpty else {
            throw WorkerEngineError.protocolViolation("embed_result exceeds its wire limits or has invalid vectors")
        }
        let vectorBytes = embeddings.reduce(0) { $0 + $1.count }
        guard payload.count - vectorBytes <= 2_048 else {
            throw WorkerEngineError.protocolViolation("embed_result metadata exceeds 2048 bytes")
        }
        var header = Array(payload[..<raw.startIndex])
        header += [0x5b, 0x5d]
        header.append(contentsOf: payload[raw.endIndex...])
        let metadataFields = try JSONFields(header[...])
        guard String(bytes: header, encoding: .utf8) != nil else {
            throw WorkerEngineError.protocolViolation("embed_result metadata is not UTF-8")
        }
        metadata = try JSONDecoder().decode(Metadata.self, from: Data(header))
        guard metadataFields.integer("dimensions") == metadata.dimensions,
              metadataFields.integer("prompt_tokens") == metadata.promptTokens else {
            throw WorkerEngineError.protocolViolation("embed_result has invalid numeric fields")
        }
        self.embeddings = embeddings
    }

    func result(for request: WorkerEmbedding) throws -> EmbeddingResult {
        let (dimensions, promptTokens, seconds) = (metadata.dimensions, metadata.promptTokens, metadata.seconds)
        guard metadata.dtype == "f32", metadata.encoding == "base64", dimensions == request.dimensions,
              embeddings.count == request.inputCount, seconds.isFinite, seconds >= 0,
              (request.inputCount...request.maxPromptTokens).contains(promptTokens) else {
            throw WorkerEngineError.protocolViolation("embed_result has invalid shape, format, timing, or token count")
        }
        let vectors = try embeddings.map { packed in
            let byteCount = dimensions * MemoryLayout<UInt32>.size
            guard packed.count == ((byteCount + 2) / 3) * 4,
                  let data = FrameCodec.decodeBase64(packed, upTo: byteCount), data.count == byteCount else {
                throw WorkerEngineError.protocolViolation("embed_result has invalid base64 vector data")
            }
            return try data.withUnsafeBytes { bytes in
                var vector: [Float] = []
                vector.reserveCapacity(dimensions)
                var squaredNorm = 0.0
                for offset in stride(from: 0, to: byteCount, by: MemoryLayout<UInt32>.size) {
                    let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    let value = Float(bitPattern: UInt32(littleEndian: bits))
                    guard value.isFinite else {
                        throw WorkerEngineError.protocolViolation("embed_result contains a non-finite value")
                    }
                    vector.append(value)
                    squaredNorm += Double(value) * Double(value)
                }
                guard abs(squaredNorm.squareRoot() - 1) <= 0.001 else {
                    throw WorkerEngineError.protocolViolation("embed_result is not unit normalized")
                }
                return vector
            }
        }
        return EmbeddingResult(vectors: vectors, promptTokens: promptTokens, seconds: seconds)
    }
}

struct WorkerEmbedding: Sendable {
    let number: UInt64
    let inputCount: Int
    let dimensions: Int
    let maxPromptTokens: Int
    let continuation: CheckedContinuation<EmbeddingResult, any Error>
    var started = false
    var cancelSent = false

    var id: String { "r\(number)" }
}
