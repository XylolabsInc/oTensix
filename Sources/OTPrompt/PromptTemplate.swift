// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation
import Jinja
import Tokenizers

struct PromptTemplate: Sendable {
    private struct SpecialTokens: Decodable {
        let bosToken: String?
        let eosToken: String?

        enum CodingKeys: String, CodingKey {
            case bosToken = "bos_token"
            case eosToken = "eos_token"
        }
    }

    private struct InlineTemplate: Decodable {
        let chatTemplate: String?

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
            let inline = try decoder.decode(InlineTemplate.self, from: data).chatTemplate
            template = inline.flatMap { $0.isEmpty ? nil : $0 }
        }
        source = template.map {
            $0.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        bosToken = tokens.bosToken ?? ""
        eosToken = tokens.eosToken ?? ""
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
