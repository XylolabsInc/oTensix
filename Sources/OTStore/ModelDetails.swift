// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct ModelDetails: Sendable {
    public let model: StoredModel
    public let modelType: String?
    public let formats: [String: Int]
    public let chatTemplate: String?
    public let chatTemplateError: String?
    public var hasChatTemplate: Bool { chatTemplate != nil }

    init(model: StoredModel, blobs: BlobStore, selectTemplate: (String?, Data?) throws -> String?) throws {
        self.model = model
        let files = model.manifest.files

        func readData(_ path: String) throws -> Data {
            guard let file = files.first(where: { $0.path == path }) else {
                throw StoreError("\(model.name) has no \(path).")
            }
            let url = blobs.url(for: file.sha256)
            return try readBoundedData(at: url, size: file.size, label: "\(model.name): \(path)")
        }

        func read<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
            let data = try readData(path)
            return try decode(type, at: model.directory.appendingPathComponent(path), data: data)
        }

        let config = try read(Config.self, "config.json")
        modelType = config.modelType ?? config.textConfig?.modelType
        var counts: [String: Int] = [:]
        if files.contains(where: { $0.path == "quant4.json" }) {
            let quantization = try read(Quantization.self, "quant4.json")
            for layer in quantization.layers.values {
                for matrix in layer.values {
                    if let format = matrix.format {
                        counts[format, default: 0] += 1
                    }
                }
            }
            if let head = quantization.head {
                counts[head, default: 0] += 1
            }
        }
        formats = counts
        var selectedTemplate: String?
        var templateError: String?
        if files.contains(where: { $0.path == "chat_template.jinja" }) {
            let data = try readData("chat_template.jinja")
            if let template = String(data: data, encoding: .utf8) {
                do {
                    selectedTemplate = try selectTemplate(template, nil)
                } catch {
                    templateError = "chat_template.jinja: \(templateErrorDescription(error))"
                }
            } else {
                templateError = "chat_template.jinja is not valid UTF-8."
            }
        } else if files.contains(where: { $0.path == "tokenizer_config.json" }) {
            let data = try readData("tokenizer_config.json")
            do {
                selectedTemplate = try selectTemplate(nil, data)
            } catch {
                templateError = "tokenizer_config.json: \(templateErrorDescription(error))"
            }
        }
        chatTemplate = selectedTemplate
        chatTemplateError = templateError
    }
}

private func templateErrorDescription(_ error: any Error) -> String {
    switch error {
    case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
         DecodingError.keyNotFound(_, let context), DecodingError.dataCorrupted(let context):
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
    default:
        return error.localizedDescription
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
        let format: String?

        enum CodingKeys: String, CodingKey { case format }

        init(from decoder: any Decoder) throws {
            if decoder.codingPath.last?.stringValue == "mlp.experts.routed_tokens" {
                format = nil
            } else if let format = try? decoder.singleValueContainer().decode(String.self) {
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
