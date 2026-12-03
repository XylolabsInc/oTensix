// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation
import Tokenizers

public typealias ChatMessage = [String: any Sendable]

public struct ChatPrompt: Sendable {
    public let text: String
    public let startsInReasoning: Bool
}

public struct OTPrompt: Sendable {
    private let tokenizer: any Tokenizer
    private let template: PromptTemplate

    /// Prepend these IDs to a raw prompt to match the chat template's use of BOS.
    public let templateBOS: [UInt32]
    public let stopIDs: Set<UInt32>

    public init(exportDirectory: URL) async throws {
        let template = try PromptTemplate(directory: exportDirectory)
        let stopIDs = try StopConfiguration.load(from: exportDirectory)
        let tokenizer = try await AutoTokenizer.from(modelFolder: exportDirectory)

        self.tokenizer = tokenizer
        self.template = template
        self.stopIDs = stopIDs
        if !template.bosToken.isEmpty,
            let id = tokenizer.convertTokenToId(template.bosToken),
            let sample = try? template.render([["role": "user", "content": "x"]], thinking: false),
            sample.text.utf8.starts(with: template.bosToken.utf8)
        {
            templateBOS = [UInt32(id)]
        } else {
            templateBOS = []
        }
    }

    public func encode(_ text: String) throws -> [UInt32] {
        tokenizer.encode(text: text, addSpecialTokens: false).map { UInt32($0) }
    }

    public func chatPrompt(_ messages: [ChatMessage], thinking: Bool = false) throws -> String {
        try template.render(messages, thinking: thinking).text
    }

    public func renderChatPrompt(_ messages: [ChatMessage], thinking: Bool = false) throws -> ChatPrompt {
        try template.render(messages, thinking: thinking, detectReasoning: true)
    }

    public func makeDetokenizer() -> IncrementalDetokenizer {
        IncrementalDetokenizer(tokenizer: tokenizer, stopIDs: stopIDs)
    }
}
