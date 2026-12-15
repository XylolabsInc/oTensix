// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/export.py at commit 110f707.

import CoreFoundation
import Foundation
import OTEngine

struct ExportConfiguration {
    let modelType: String?
    let isQwen3VL: Bool
    let isChronos3: Bool
    let isImageGeneration: Bool
    let tiesWordEmbeddings: Bool
    let text: Data

    init(at url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExportError("\(url.path): expected a JSON object")
        }
        let textFields: [String: Any]
        if let nested = root["text_config"], !(nested is NSNull) {
            guard let fields = nested as? [String: Any] else {
                throw ExportError("\(url.path): text_config must be a JSON object")
            }
            textFields = fields
            text = try JSONSerialization.data(withJSONObject: fields)
        } else {
            textFields = root
            text = data
        }
        let textModelType = textFields["model_type"] as? String
        let rootModelType = root["model_type"] as? String
        modelType = textModelType.flatMap { $0.isEmpty ? nil : $0 } ?? rootModelType
        isQwen3VL = rootModelType == "qwen3_vl" || modelType == "qwen3_vl" || modelType == "qwen3_vl_text"
        isChronos3 = rootModelType == "chronos3" || modelType == "chronos3"
        isImageGeneration = rootModelType.flatMap(ImageModelFamily.init(rawValue:)) != nil

        let topLevelTie = root["tie_word_embeddings"]
        let tie = (topLevelTie is NSNull ? nil : topLevelTie) ?? textFields["tie_word_embeddings"]
        if let flag = tie as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
            tiesWordEmbeddings = flag.boolValue
        } else {
            tiesWordEmbeddings = false
        }
    }
}

struct ExportManifest {
    struct Projection {
        let layer: Int
        let name: String
        let format: FloatingPointFormat

        var weightSuffix: String { "layers.\(layer).\(name).weight" }
    }

    let projections: [Projection]
    let headFormat: FloatingPointFormat
    let headTensor: String?

    init(at url: URL) throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        var projections: [Projection] = []
        var layers: Set<Int> = []
        for (layerKey, entries) in manifest.layers {
            guard let layer = Int(layerKey), layer >= 0, layers.insert(layer).inserted else {
                throw ExportError("\(url.path): invalid or duplicate layer number \(layerKey)")
            }
            for (name, entry) in entries {
                let field = "layer \(layer) \(name)"
                guard !entry.online else {
                    throw ExportError("\(url.path): \(field) requires an online rotation")
                }
                let format = try Self.format(entry.format, field: field, at: url)
                projections.append(Projection(layer: layer, name: name, format: format))
            }
        }
        self.projections = projections.sorted { ($0.layer, $0.name) < ($1.layer, $1.name) }
        headFormat = try Self.format(manifest.headFormat, field: "lm_head", at: url)
        headTensor = manifest.headTensor
    }

    private static func format(_ value: String, field: String, at url: URL) throws -> FloatingPointFormat {
        switch value {
        case "bf16": .bf16
        case "bfp8": .bfp8B
        case "bfp4": .bfp4B
        default: throw ExportError("\(url.path): \(field) has format \(value). Expected bf16, bfp8, or bfp4.")
        }
    }

    private struct Manifest: Decodable {
        struct Entry: Decodable {
            let format: String
            let online: Bool

            enum CodingKeys: String, CodingKey { case format, online }

            init(from decoder: any Decoder) throws {
                if let value = try? decoder.singleValueContainer().decode(String.self) {
                    format = value
                    online = false
                } else {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    format = try fields.decode(String.self, forKey: .format)
                    online = try fields.decodeIfPresent(Bool.self, forKey: .online) ?? false
                }
            }
        }

        let layers: [String: [String: Entry]]
        let headFormat: String
        let headTensor: String?

        enum CodingKeys: String, CodingKey {
            case layers
            case headFormat = "lm_head"
            case headTensor = "lm_head_tensor"
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            layers = try fields.decodeIfPresent([String: [String: Entry]].self, forKey: .layers) ?? [:]
            headFormat = fields.contains(.headFormat) ? try fields.decode(String.self, forKey: .headFormat) : "bf16"
            headTensor = try fields.decodeIfPresent(String.self, forKey: .headTensor)
        }
    }
}
