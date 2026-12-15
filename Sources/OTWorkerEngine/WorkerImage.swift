// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine

struct WorkerImageRequest: Encodable {
    let id: String
    let params: ImageGenerationParams

    private enum CodingKeys: String, CodingKey {
        case type, id, prompt, negativePrompt = "negative_prompt", width, height, steps, guidance, seed, n
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode("image_generate", forKey: .type)
        try fields.encode(id, forKey: .id)
        try fields.encode(params.prompt, forKey: .prompt)
        try fields.encodeNil(forKey: .negativePrompt)
        try fields.encode(params.width, forKey: .width)
        try fields.encode(params.height, forKey: .height)
        try fields.encode(params.steps, forKey: .steps)
        try fields.encode(params.guidance, forKey: .guidance)
        try fields.encode(params.seed, forKey: .seed)
        try fields.encode(1, forKey: .n)
    }
}

struct WorkerImageProgress: Decodable, Sendable {
    enum Stage: String, Decodable, Sendable { case start, denoise }

    let id: String
    let stage: Stage
    let completed: Int
    let total: Int

    func validateWire(_ payload: [UInt8]) throws {
        let fields = try JSONFields(payload[...])
        guard Set(fields.keys) == ["type", "id", "stage", "completed", "total"],
              fields.integer("completed") == completed, fields.integer("total") == total else {
            throw WorkerEngineError.protocolViolation("image_progress has invalid fields")
        }
    }
}

struct WorkerImageReply: Sendable {
    private static let base64Limit = 4 * ((ImageGenerationResult.maxPNGBytes + 2) / 3)
    private static let metadataLimit = 2_048

    private struct Metadata: Decodable, Sendable {
        let id: String
        let format: String
        let width: Int
        let height: Int
        let seed: UInt32
        let seconds: Double
    }
    private let metadata: Metadata
    private let base64: ArraySlice<UInt8>

    var id: String { metadata.id }

    init(_ encoded: ArraySlice<UInt8>?, in payload: [UInt8]) throws {
        guard let encoded, encoded.count >= 2, encoded.first == 0x22, encoded.last == 0x22 else {
            throw WorkerEngineError.protocolViolation("image_result must contain a png_b64 string")
        }
        let packed = encoded.dropFirst().dropLast()
        guard packed.count <= Self.base64Limit, payload.count - packed.count <= Self.metadataLimit else {
            throw WorkerEngineError.protocolViolation("image_result exceeds the base64 or metadata limit")
        }
        // Decode only the metadata, leaving the validated wire string in the frame buffer until it is needed.
        var header = Array(payload[..<packed.startIndex])
        header.append(contentsOf: payload[packed.endIndex...])
        let fields = try JSONFields(header[...])
        guard String(bytes: header, encoding: .utf8) != nil else {
            throw WorkerEngineError.protocolViolation("image_result metadata is not UTF-8")
        }
        metadata = try JSONDecoder().decode(Metadata.self, from: Data(header))
        guard fields.integer("width") == metadata.width, fields.integer("height") == metadata.height,
              fields.integer("seed") == Int(metadata.seed) else {
            throw WorkerEngineError.protocolViolation("image_result has invalid numeric fields")
        }
        base64 = packed
    }

    func result(for params: ImageGenerationParams) throws -> ImageGenerationResult {
        let (width, height) = (metadata.width, metadata.height)
        guard metadata.format == "png", width == params.width, height == params.height, metadata.seed == params.seed,
              metadata.seconds.isFinite, metadata.seconds >= 0 else {
            throw WorkerEngineError.protocolViolation("image_result has invalid format, dimensions, seed or duration")
        }
        guard let png = FrameCodec.decodeBase64(base64, upTo: ImageGenerationResult.maxPNGBytes) else {
            throw WorkerEngineError.protocolViolation("image_result has invalid or oversized base64 PNG data")
        }
        guard ImagePNG.isValid(png, width: width, height: height) else {
            throw WorkerEngineError.protocolViolation("image_result has invalid PNG data or dimensions")
        }
        return ImageGenerationResult(png: png, seed: metadata.seed)
    }
}

struct WorkerImage: Sendable {
    let number: UInt64
    let params: ImageGenerationParams
    let continuation: CheckedContinuation<ImageGenerationResult, any Error>
    private(set) var total: Int?
    private var completed = 0
    var cancelSent = false

    var id: String { "r\(number)" }
    var started: Bool { total != nil }

    init(number: UInt64, params: ImageGenerationParams, continuation: CheckedContinuation<ImageGenerationResult, any Error>) {
        self.number = number
        self.params = params
        self.continuation = continuation
    }

    mutating func receive(_ progress: WorkerImageProgress) throws {
        switch progress.stage {
        case .start where !started && progress.completed == 0 && progress.total > 0:
            total = progress.total
        case .denoise where total == progress.total && progress.completed > completed && progress.completed <= progress.total:
            completed = progress.completed
        default:
            throw WorkerEngineError.protocolViolation("invalid image_progress sequence")
        }
    }
}
