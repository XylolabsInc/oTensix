// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation
import Jinja
import Tokenizers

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

    private let source: String?
    let bosToken: String
    private let eosToken: String

    init(directory: URL) throws {
        let data = try Data(contentsOf: directory.appendingPathComponent("tokenizer_config.json"))
        let tokens = try JSONDecoder().decode(SpecialTokens.self, from: data)
        let jinja: String?
        do {
            jinja = try String(
                contentsOf: directory.appendingPathComponent("chat_template.jinja"),
                encoding: .utf8
            )
        } catch CocoaError.fileReadNoSuchFile {
            jinja = nil
        }
        source = try selectChatTemplate(jinja: jinja, tokenizerConfig: data).map {
            $0.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        bosToken = tokens.bosToken?.content ?? ""
        eosToken = tokens.eosToken?.content ?? ""
    }

    func render(_ messages: [ChatMessage], thinking: Bool, detectReasoning: Bool = false) throws -> ChatPrompt {
        guard let source else { throw TokenizerError.missingChatTemplate }
        let template = try Template(source, with: .init(lstripBlocks: true, trimBlocks: true))
        var context: [String: Value] = [
            "messages": .array(try messages.map { try Value(any: $0) }),
            "add_generation_prompt": .boolean(true),
            "enable_thinking": .boolean(thinking),
            "bos_token": .string(bosToken),
            "eos_token": .string(eosToken),
        ]
        let text = try template.render(context)
        guard detectReasoning else { return ChatPrompt(text: text, startsInReasoning: false) }

        context["add_generation_prompt"] = .boolean(false)
        let history = try template.render(context)
        return ChatPrompt(text: text, startsInReasoning: Self.opensReasoning(in: text, after: history))
    }

    private static func opensReasoning(in text: String, after history: String) -> Bool {
        // A template that rewrites history has no reliable generation suffix.
        guard text.utf8.starts(with: history.utf8) else { return false }
        let suffix = String(decoding: text.utf8.dropFirst(history.utf8.count), as: UTF8.self)
        guard let open = suffix.range(of: "<think>", options: [.backwards, .literal]) else { return false }
        return suffix.range(of: "</think>", options: .literal, range: open.upperBound..<suffix.endIndex) == nil
    }
}
