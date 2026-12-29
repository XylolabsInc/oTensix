// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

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
    private let channels: ChannelTokens?

    /// Prepend these IDs to a raw prompt to match the chat template's use of BOS. Without a chat
    /// template (a base model), the tokenizer's post-processor decides, as transformers' encode does.
    public let templateBOS: [UInt32]
    public let stopIDs: Set<UInt32>

    /// The model thinks in a channel of its own, whether or not the request asks for thinking.
    public var hasChannels: Bool { channels != nil }

    public init(exportDirectory: URL) async throws {
        let template = try PromptTemplate(directory: exportDirectory)
        var stopIDs = try StopConfiguration.load(from: exportDirectory)
        let tokenizer = try await AutoTokenizer.from(modelFolder: exportDirectory)
        // A missing token can resolve to the tokenizer's unknown-token ID.
        if let eosToken = template.eosToken, let id = tokenizer.convertTokenToId(eosToken),
           tokenizer.convertIdToToken(id) == eosToken {
            stopIDs.insert(UInt32(id))
        }

        self.tokenizer = tokenizer
        self.template = template
        channels = ChannelTokens(tokenizer: tokenizer)
        self.stopIDs = stopIDs
        templateBOS = Self.rawPromptBOS(template: template, tokenizer: tokenizer)
    }

    private static func rawPromptBOS(template: PromptTemplate, tokenizer: any Tokenizer) -> [UInt32] {
        guard !template.bosToken.isEmpty, let id = tokenizer.convertTokenToId(template.bosToken) else {
            return []
        }
        guard template.hasChatTemplate else {
            let added = tokenizer.encode(text: "x", addSpecialTokens: true)
            let plain = tokenizer.encode(text: "x", addSpecialTokens: false)
            return added.first == id && plain.first != id ? [UInt32(id)] : []
        }
        guard let sample = try? template.render([["role": "user", "content": "x"]], thinking: false),
            sample.text.utf8.starts(with: template.bosToken.utf8)
        else { return [] }
        return [UInt32(id)]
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
        IncrementalDetokenizer(tokenizer: tokenizer, stopIDs: stopIDs, channels: channels)
    }
}
