// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation

public struct EmbeddingError: LocalizedError, Sendable {
    public let message: String
    public let param: String?
    public var errorDescription: String? { message }

    public init(_ message: String, param: String?) {
        self.message = message
        self.param = param
    }
}

package struct EmbeddingReplyTooLarge: LocalizedError {
    let message: String
    package var errorDescription: String? { message }

    package init(_ message: String) { self.message = message }
}

package enum EmbeddingLimits {
    package static let inputs = 64
    package static let inputBytes = 1024 * 1024
    package static let promptTokens = 300_000
    package static let dimensions = 16_384

    package static func validateInputs(_ values: [String]) throws {
        guard (1...inputs).contains(values.count), values.allSatisfy({ !$0.isEmpty }) else {
            throw EmbeddingError("Expected 1 to \(inputs) nonempty texts.", param: "input")
        }
        guard values.reduce(0, { $0 + $1.utf8.count }) <= inputBytes else {
            throw EmbeddingError("Texts exceed 1 MiB of UTF-8.", param: "input")
        }
    }

    package static func allocation(for limit: Int) throws -> Int {
        guard limit > 0, limit <= Int.max - 31 else {
            throw EmbeddingError("The context length cannot be allocated.", param: nil)
        }
        return ((limit + 31) / 32) * 32
    }
}

public struct EmbeddingMetadata: Sendable, Equatable {
    public let dimensions: Int
    private let minimumDimensions: Int
    private let object: [String: JSONValue]

    package init(_ bytes: ArraySlice<UInt8>) throws {
        let fields = try JSONFields(bytes)
        guard fields.integer("version") == 1,
              try fields.decode(String.self, "pooling") == "last_token",
              let width = fields.integer("dimensions"), (1...EmbeddingLimits.dimensions).contains(width),
              let minimum = fields.integer("min_dimensions"), (1...width).contains(minimum),
              let reduction = try fields.decode(String.self, "reduction"),
              reduction == "prefix" || (reduction == "none" && minimum == width) else {
            throw EmbeddingError("Invalid embedding metadata.", param: "model")
        }
        dimensions = width
        minimumDimensions = minimum
        object = try JSONDecoder().decode([String: JSONValue].self, from: Data(bytes))
    }

    package func width(for requested: Int?) throws -> Int {
        let width = requested ?? dimensions
        guard (minimumDimensions...dimensions).contains(width) else {
            throw EmbeddingError("Field 'dimensions' must be from \(minimumDimensions) to \(dimensions).",
                                 param: "dimensions")
        }
        return width
    }
}

package struct EmbeddingExport: Sendable {
    package let metadata: EmbeddingMetadata
    package let contextLimit: Int

    package static func hasMetadata(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("embedding.json").path)
    }

    package init(at directory: URL) throws {
        func exists(_ name: String) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path,
                                                  isDirectory: &isDirectory) && !isDirectory.boolValue
        }

        func read(_ name: String) throws -> [UInt8] {
            Array(try Data(contentsOf: directory.appendingPathComponent(name), options: .mappedIfSafe))
        }

        do {
            let metadata = try EmbeddingMetadata(read("embedding.json")[...])
            let root = try JSONFields(read("config.json")[...])
            let config = try root["text_config"].map(JSONFields.init) ?? root
            let textType = try config.decode(JSONValue.self, "model_type")
            guard try root.decode(String.self, "model_type") == "qwen3",
                  textType?.isTruthy != true || textType == .string("qwen3"),
                  config.integer("hidden_size") == metadata.dimensions,
                  let limit = config.integer("max_position_embeddings"), limit > 0,
                  exists("quant4.json"), exists("tokenizer.json"),
                  exists("model.safetensors") || exists("model.safetensors.index.json") else {
                throw EmbeddingError("Invalid Qwen3 embedding export.", param: "model")
            }
            let causal = try config.decode(Bool.self, "is_causal") ?? (config["is_causal"] == nil)
            let attentionBias = try config.decode(JSONValue.self, "attention_bias")
            let slidingWindow = try config.decode(JSONValue.self, "use_sliding_window")
            let layerTypes = try config.decode([String].self, "layer_types") ?? []
            let activation = try config.decode(String.self, "hidden_act")
            let parameters = try config.decode(JSONValue.self, "rope_parameters")
            let scaling = try config.decode(JSONValue.self, "rope_scaling")
            let rope = [parameters, scaling].compactMap { $0 }.first(where: \.isTruthy) ?? .object([:])
            guard causal, attentionBias?.isTruthy != true, slidingWindow?.isTruthy != true,
                  activation == "silu" || config["hidden_act"] == nil,
                  layerTypes.allSatisfy({ $0 == "full_attention" }),
                  case .object(let ropeFields) = rope,
                  (ropeFields["rope_type"] ?? ropeFields["type"] ?? .string("default")) == .string("default") else {
                throw EmbeddingError("Unsupported Qwen3 embedding configuration.", param: "model")
            }
            self.metadata = metadata
            contextLimit = limit
        } catch {
            throw EmbeddingError("Field 'model' must name a supported text embedding export.", param: "model")
        }
    }
}

private extension JSONValue {
    var isTruthy: Bool {
        switch self {
        case .null: false
        case .bool(let value): value
        case .int(let value): value != 0
        case .uint(let value): value != 0
        case .double(let value): value != 0
        case .string(let value): !value.isEmpty
        case .array(let value): !value.isEmpty
        case .object(let value): !value.isEmpty
        }
    }
}

public struct EmbeddingParams: Sendable {
    public let inputs: [String]
    public let truncate: Bool
    public let dimensions: Int?
    public let maxTokens: Int

    public init(inputs: [String], truncate: Bool, dimensions: Int?, maxTokens: Int) {
        self.inputs = inputs
        self.truncate = truncate
        self.dimensions = dimensions
        self.maxTokens = maxTokens
    }
}

public struct EmbeddingResult: Sendable {
    public let vectors: [[Float]]
    public let promptTokens: Int
    public let seconds: Double
    private let encodedVectors: [String]?

    public var base64: [String] {
        if let encodedVectors { return encodedVectors }
        return vectors.map { vector in
            let bits = vector.map { $0.bitPattern.littleEndian }
            return bits.withUnsafeBytes { Data($0).base64EncodedString() }
        }
    }

    public init(vectors: [[Float]], base64: [String], promptTokens: Int, seconds: Double) {
        self.vectors = vectors
        self.encodedVectors = base64
        self.promptTokens = promptTokens
        self.seconds = seconds
    }

    package init(vectors: [[Float]], promptTokens: Int, seconds: Double) {
        self.vectors = vectors
        self.encodedVectors = nil
        self.promptTokens = promptTokens
        self.seconds = seconds
    }
}

package enum EmbeddingJSON {
    package static func vector(_ values: [Float]) -> String {
        // Float's decimal representation round-trips, including -0.0.
        "[" + values.map { String($0) }.joined(separator: ",") + "]"
    }

    package static func batch(_ values: [[Float]]) -> String {
        "[" + values.map(vector).joined(separator: ",") + "]"
    }
}
