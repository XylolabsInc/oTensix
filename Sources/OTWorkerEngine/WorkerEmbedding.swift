// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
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

struct WorkerEmbeddingReply: Decodable, Sendable {
    let id: String
    let dtype: String
    let encoding: String
    let dimensions: Int
    let embeddings: [String]
    let promptTokens: Int
    let seconds: Double

    private enum CodingKeys: String, CodingKey {
        case id, dtype, encoding, dimensions, embeddings, promptTokens = "prompt_tokens", seconds
    }

    func validateWire(_ payload: [UInt8]) throws {
        let fields = try JSONFields(payload[...])
        guard fields.integer("dimensions") == dimensions, fields.integer("prompt_tokens") == promptTokens,
              let packed = fields["embeddings"], !packed.contains(0x5c) else {
            throw WorkerEngineError.protocolViolation("embed_result has invalid numeric fields or escaped base64")
        }
        let vectorBytes = embeddings.reduce(0) { $0 + $1.utf8.count }
        guard payload.count - vectorBytes <= 2_048 else {
            throw WorkerEngineError.protocolViolation("embed_result metadata exceeds 2048 bytes")
        }
    }

    func result(for request: WorkerEmbedding) throws -> EmbeddingResult {
        guard dtype == "f32", encoding == "base64", dimensions == request.dimensions,
              embeddings.count == request.inputCount, seconds.isFinite, seconds >= 0,
              (request.inputCount...request.maxPromptTokens).contains(promptTokens) else {
            throw WorkerEngineError.protocolViolation("embed_result has invalid shape, format, timing, or token count")
        }
        let vectors = try embeddings.map { packed in
            let byteCount = dimensions * MemoryLayout<UInt32>.size
            guard packed.utf8.count == ((byteCount + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed), data.count == byteCount,
                  data.base64EncodedString() == packed else {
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
        return EmbeddingResult(vectors: vectors, base64: embeddings, promptTokens: promptTokens, seconds: seconds)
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
