// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Foundation

package enum ImagePromptError: LocalizedError {
    case unsupportedModel
    case invalidSpan

    package var errorDescription: String? {
        switch self {
        case .unsupportedModel: "This model does not support image prompts."
        case .invalidSpan: "The prompt must contain exactly one <|vision_start|><|image_pad|><|vision_end|> span."
        }
    }
}

package struct ImagePrompt {
    private struct Fields: Decodable {
        let modelType: String?
        let pad: UInt32?
        let start: UInt32?
        let end: UInt32?

        enum CodingKeys: String, CodingKey {
            case modelType = "model_type", pad = "image_token_id"
            case start = "vision_start_token_id", end = "vision_end_token_id"
        }
    }

    private struct Config: Decodable {
        let root: Fields
        let text: Fields?

        enum CodingKeys: String, CodingKey { case text = "text_config" }

        init(from decoder: any Decoder) throws {
            root = try Fields(from: decoder)
            text = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Fields.self, forKey: .text)
        }
    }

    private let pad: UInt32
    private let start: UInt32
    private let end: UInt32

    package init(exportDirectory: URL) throws {
        let data = try Data(contentsOf: exportDirectory.appendingPathComponent("config.json"))
        let config = try JSONDecoder().decode(Config.self, from: data)
        let types = ["qwen3_vl", "qwen3_vl_text"]
        guard [config.root.modelType, config.text?.modelType].compactMap({ $0 }).contains(where: types.contains),
              let pad = config.text?.pad ?? config.root.pad,
              let start = config.text?.start ?? config.root.start,
              let end = config.text?.end ?? config.root.end else {
            throw ImagePromptError.unsupportedModel
        }
        self.pad = pad
        self.start = start
        self.end = end
    }

    package static func userMessage(_ text: String) -> ChatMessage {
        let parts = [["type": "image"], ["type": "text", "text": text]]
        return ["role": "user", "content": parts]
    }

    @discardableResult
    package func validate(_ ids: [UInt32]) throws -> Int {
        let vision = ids.indices.filter { ids[$0] == start || ids[$0] == pad || ids[$0] == end }
        guard vision.count == 3, let first = vision.first, first + 2 < ids.count,
              ids[first] == start, ids[first + 1] == pad, ids[first + 2] == end else {
            throw ImagePromptError.invalidSpan
        }
        return first + 1
    }
}
