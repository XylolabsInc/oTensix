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

    var hasChatTemplate: Bool { source != nil }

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
        guard let history = try? template.render(context) else {
            return ChatPrompt(text: text, startsInReasoning: false)
        }
        return ChatPrompt(text: text, startsInReasoning: Self.opensReasoning(in: text, after: history))
    }

    private static func opensReasoning(in text: String, after history: String) -> Bool {
        let commonLength = zip(text.utf8, history.utf8).prefix { $0.0 == $0.1 }.count
        guard let open = text.range(of: "<think>", options: [.backwards, .literal]),
              text.utf8.distance(from: text.utf8.startIndex, to: open.upperBound) > commonLength else {
            return false
        }
        return text.range(of: "</think>", options: .literal, range: open.upperBound..<text.endIndex) == nil
    }
}
