// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/export.py at commit 110f707.

import Foundation

public struct ExportError: Error, CustomStringConvertible {
    public let description: String

    init(_ description: String) {
        self.description = description
    }
}

public struct ExportMatrix: Sendable {
    public let layer: Int
    public let projection: String
    public let format: FloatingPointFormat
    public let tensorName: String
}

public struct Export: Sendable {
    public let directory: URL
    public let modelType: String?
    public let tiesWordEmbeddings: Bool
    public let prefix: String
    public let matrices: [ExportMatrix]
    public let headFormat: FloatingPointFormat

    private let textConfig: Data
    private let declaredHead: String?
    private let tensors: [String: SafetensorsTensor]

    public init(directory: URL) throws {
        let config = try ExportConfiguration(at: directory.appendingPathComponent("config.json"))
        try self.init(directory: directory, config: config)
    }

    init(directory: URL, config: ExportConfiguration) throws {
        let manifest = try ExportManifest(at: directory.appendingPathComponent("quant4.json"))
        let tensors = try Self.readTensorIndex(in: directory)

        guard let first = manifest.projections.first else {
            throw ExportError("\(directory.path): quant4.json lists no layers")
        }
        let suffix = first.weightSuffix
        let matches = tensors.keys.filter { $0.hasSuffix(suffix) && !$0.contains("mtp.") }
        guard matches.count == 1 else {
            throw ExportError("\(directory.path): \(matches.count) tensors end in \(suffix)")
        }

        let prefix = String(matches[0].dropLast(suffix.count))
        self.directory = directory
        self.prefix = prefix
        self.tensors = tensors
        modelType = config.modelType
        tiesWordEmbeddings = config.tiesWordEmbeddings
        textConfig = config.text
        headFormat = manifest.headFormat
        declaredHead = manifest.headTensor
        matrices = manifest.projections.map {
            ExportMatrix(layer: $0.layer, projection: $0.name, format: $0.format, tensorName: prefix + $0.weightSuffix)
        }
    }

    public var embeddingName: String { prefix + "embed_tokens.weight" }

    public var headName: String {
        get throws {
            if let declaredHead {
                if tensors[declaredHead] != nil { return declaredHead }
                if declaredHead == "lm_head.weight" || declaredHead.hasSuffix(".lm_head.weight") {
                    throw ExportError("\(directory.path): lm_head_tensor names missing tensor \(declaredHead)")
                }
            }
            if tensors["lm_head.weight"] != nil { return "lm_head.weight" }
            if tiesWordEmbeddings { return embeddingName }
            throw ExportError(
                "\(directory.path): no LM head tensor and tie_word_embeddings is not true. "
                    + "Set lm_head_tensor in quant4.json to the head's tensor name."
            )
        }
    }

    public func decodeTextConfig<Config: Decodable>(_ type: Config.Type) throws -> Config {
        try JSONDecoder().decode(type, from: textConfig)
    }

    public func tensor(named name: String) throws -> SafetensorsTensor {
        guard let tensor = tensors[name] else {
            throw ExportError("\(directory.path): no tensor named \(name)")
        }
        return tensor
    }

    private struct TensorIndex: Decodable {
        let weightMap: [String: String]

        enum CodingKeys: String, CodingKey {
            case weightMap = "weight_map"
        }
    }

    private static func readTensorIndex(in directory: URL) throws -> [String: SafetensorsTensor] {
        let indexURL = directory.appendingPathComponent("model.safetensors.index.json")
        let index: TensorIndex
        do {
            index = try JSONDecoder().decode(TensorIndex.self, from: Data(contentsOf: indexURL))
        } catch CocoaError.fileReadNoSuchFile {
            return try SafetensorsFile(at: directory.appendingPathComponent("model.safetensors")).readHeader()
        }

        let shards = Dictionary(grouping: index.weightMap, by: \.value)
        var tensors: [String: SafetensorsTensor] = [:]
        for (shard, members) in shards {
            let parts = shard.split(separator: "/", omittingEmptySubsequences: false)
            guard !shard.utf8.contains(0),
                  !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
            else {
                throw ExportError("\(indexURL.path): invalid shard path \(shard)")
            }
            let records = try SafetensorsFile(at: directory.appendingPathComponent(shard)).readHeader()
            for (name, _) in members {
                guard let tensor = records[name] else {
                    throw ExportError("\(indexURL.path): \(shard) does not contain \(name)")
                }
                tensors[name] = tensor
            }
        }
        return tensors
    }
}
