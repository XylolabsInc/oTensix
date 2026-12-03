// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation
import Jinja
import Tokenizers

public enum PromptTemplateError: Error, LocalizedError, Sendable {
    case noDefaultTemplate

    public var errorDescription: String? {
        "Multiple chat templates are available, but none is named 'default'."
    }
}

struct PromptTemplate: Sendable {
    private struct SpecialTokens: Decodable {
        struct Token: Decodable {
            private struct AddedToken: Decodable {
                let content: String
            }

            let content: String

            init(from decoder: any Swift.Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let string = try? container.decode(String.self) {
                    content = string
                } else {
                    content = try container.decode(AddedToken.self).content
                }
            }
        }

        let bosToken: Token?
        let eosToken: Token?

        enum CodingKeys: String, CodingKey {
            case bosToken = "bos_token"
            case eosToken = "eos_token"
        }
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

    private let source: String?
    let bosToken: String
    private let eosToken: String

    init(directory: URL) throws {
        let data = try Data(contentsOf: directory.appendingPathComponent("tokenizer_config.json"))
        let decoder = JSONDecoder()
        let tokens = try decoder.decode(SpecialTokens.self, from: data)
        let template: String?
        do {
            template = try String(
                contentsOf: directory.appendingPathComponent("chat_template.jinja"),
                encoding: .utf8
            )
        } catch CocoaError.fileReadNoSuchFile {
            template = try decoder.decode(InlineTemplate.self, from: data).chatTemplate?.source
        }
        source = template.flatMap { $0.isEmpty ? nil : $0 }.map {
            $0.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        bosToken = tokens.bosToken?.content ?? ""
        eosToken = tokens.eosToken?.content ?? ""
    }

    func render(_ messages: [ChatMessage], thinking: Bool) throws -> String {
        guard let source else { throw TokenizerError.missingChatTemplate }
        let template = try Template(source, with: .init(lstripBlocks: true, trimBlocks: true))
        return try template.render([
            "messages": .array(messages.map { try Value(any: $0) }),
            "add_generation_prompt": .boolean(true),
            "enable_thinking": .boolean(thinking),
            "bos_token": .string(bosToken),
            "eos_token": .string(eosToken),
        ])
    }
}
