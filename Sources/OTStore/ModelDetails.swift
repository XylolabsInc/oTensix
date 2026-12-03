// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct ModelDetails: Sendable {
    public let model: StoredModel
    public let modelType: String?
    public let formats: [String: Int]
    public let hasChatTemplate: Bool

    init(model: StoredModel, blobs: BlobStore) throws {
        self.model = model
        let files = model.manifest.files

        func read<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
            guard let file = files.first(where: { $0.path == path }) else {
                throw StoreError("\(model.name) has no \(path).")
            }
            let url = blobs.url(for: file.sha256)
            let data = try Data(contentsOf: url)
            return try decode(type, at: model.directory.appendingPathComponent(path), data: data)
        }

        let config = try read(Config.self, "config.json")
        modelType = config.modelType ?? config.textConfig?.modelType
        let quantization = try read(Quantization.self, "quant4.json")
        var counts: [String: Int] = [:]
        for layer in quantization.layers.values {
            for matrix in layer.values {
                counts[matrix.format, default: 0] += 1
            }
        }
        if let head = quantization.head {
            counts[head, default: 0] += 1
        }
        formats = counts
        if files.contains(where: { $0.path == "chat_template.jinja" }) {
            hasChatTemplate = true
        } else if files.contains(where: { $0.path == "tokenizer_config.json" }) {
            hasChatTemplate = try read(TokenizerConfig.self, "tokenizer_config.json").hasChatTemplate
        } else {
            hasChatTemplate = false
        }
    }
}

private struct Config: Decodable {
    struct Text: Decodable {
        let modelType: String?
        enum CodingKeys: String, CodingKey { case modelType = "model_type" }
    }

    let modelType: String?
    let textConfig: Text?

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case textConfig = "text_config"
    }
}

private struct Quantization: Decodable {
    struct Matrix: Decodable {
        let format: String

        enum CodingKeys: String, CodingKey { case format }

        init(from decoder: any Decoder) throws {
            if let format = try? decoder.singleValueContainer().decode(String.self) {
                self.format = format
            } else {
                format = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .format)
            }
        }
    }

    let layers: [String: [String: Matrix]]
    let head: String?

    enum CodingKeys: String, CodingKey {
        case layers
        case head = "lm_head"
    }
}

private struct TokenizerConfig: Decodable {
    let hasChatTemplate: Bool

    enum CodingKeys: String, CodingKey { case chatTemplate = "chat_template" }

    init(from decoder: any Decoder) throws {
        let config = try decoder.container(keyedBy: CodingKeys.self)
        if let string = try? config.decode(String.self, forKey: .chatTemplate) {
            hasChatTemplate = !string.isEmpty
        } else if let list = try? config.nestedUnkeyedContainer(forKey: .chatTemplate) {
            hasChatTemplate = !list.isAtEnd
        } else if let object = try? config.decode([String: String].self, forKey: .chatTemplate) {
            hasChatTemplate = !object.isEmpty
        } else {
            hasChatTemplate = false
        }
    }
}
