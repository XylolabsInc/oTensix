// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Foundation

public enum PromptTemplateError: Error, LocalizedError, Sendable {
    case noDefaultTemplate

    public var errorDescription: String? {
        "Multiple chat templates are available, but none is named 'default'."
    }
}

package func selectChatTemplate(jinja: String?, tokenizerConfig: Data?) throws -> String? {
    let template: String?
    if let jinja {
        template = jinja
    } else if let tokenizerConfig {
        template = try JSONDecoder().decode(InlineTemplate.self, from: tokenizerConfig).chatTemplate?.source
    } else {
        template = nil
    }
    return template.flatMap { $0.isEmpty ? nil : $0 }
}

private struct InlineTemplate: Decodable {
    struct ChatTemplate: Decodable {
        private struct Named: Decodable {
            let name: String
            let template: String
        }

        let source: String?

        init(from decoder: any Swift.Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                source = string
            } else if let list = try? container.decode([Named].self) {
                source = try Self.select(list.map { ($0.name, $0.template) })
            } else {
                let object = try container.decode([String: String].self)
                source = try Self.select(object.map { ($0.key, $0.value) })
            }
        }

        private static func select(_ templates: [(String, String)]) throws -> String? {
            if let selected = templates.first(where: { $0.0 == "default" }) {
                return selected.1
            }
            if templates.count == 1 { return templates[0].1 }
            if templates.isEmpty { return nil }
            throw PromptTemplateError.noDefaultTemplate
        }
    }

    let chatTemplate: ChatTemplate?

    enum CodingKeys: String, CodingKey {
        case chatTemplate = "chat_template"
    }
}
