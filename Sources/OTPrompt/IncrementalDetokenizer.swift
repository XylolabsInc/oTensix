// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Tokenizers

/// GPT-OSS writes messages as `<|channel|>NAME<|message|>TEXT<|end|>`.
struct ChannelTokens: Sendable {
    let start: Int
    let channel: Int
    let message: Int
    let end: Int

    init?(tokenizer: any Tokenizer) {
        // A missing token can resolve to the tokenizer's unknown-token ID.
        func id(_ token: String) -> Int? {
            tokenizer.convertTokenToId(token).flatMap { tokenizer.convertIdToToken($0) == token ? $0 : nil }
        }
        guard let start = id("<|start|>"), let channel = id("<|channel|>"),
              let message = id("<|message|>"), let end = id("<|end|>") else { return nil }
        (self.start, self.channel, self.message, self.end) = (start, channel, message, end)
    }
}

/// With channel tokens, the headers are left out and the analysis comes between `<think>` and `</think>`.
public struct IncrementalDetokenizer: Sendable {
    private let tokenizer: any Tokenizer
    private let stopIDs: Set<UInt32>
    private let channels: ChannelTokens?
    // The tokens of a message header, nil inside a message.
    private var header: [Int]?
    private var isThinking = false
    private var ids: [Int] = []
    // Keep the tokens from the last emission as left context for the next decode.
    private var read = 0
    private var stopped = false

    init(tokenizer: any Tokenizer, stopIDs: Set<UInt32>, channels: ChannelTokens?) {
        self.tokenizer = tokenizer
        self.stopIDs = stopIDs
        self.channels = channels
    }

    public mutating func append(_ id: UInt32) throws -> String {
        guard !stopped else { return "" }
        if stopIDs.contains(id) {
            stopped = true
            return ""
        }
        if let channels, let text = readHeader(Int(id), channels: channels) { return text }
        ids.append(Int(id))
        return readText(finishing: false)
    }

    public mutating func reset() {
        ids.removeAll()
        read = 0
        stopped = false
        header = nil
        isThinking = false
    }

    /// Flush a terminal replacement character even if it came from incomplete UTF-8.
    public mutating func finish() throws -> String {
        let text = readText(finishing: true)
        guard isThinking else { return text }
        isThinking = false
        return text + "</think>"
    }

    /// The text for a token that belongs to a message header, or nil for a token of the message itself.
    private mutating func readHeader(_ id: Int, channels: ChannelTokens) -> String? {
        if id == channels.start || id == channels.channel || id == channels.end {
            let text = readText(finishing: true)
            ids.removeAll()
            read = 0
            header = []
            return text
        }
        guard let tokens = header else { return nil }
        guard id == channels.message else {
            header = tokens + [id]
            return ""
        }
        header = nil
        let name = tokenizer.decode(tokens: tokens, skipSpecialTokens: true)
        let wasThinking = isThinking
        isThinking = name.drop(while: \.isWhitespace).hasPrefix("analysis")
        return isThinking == wasThinking ? "" : isThinking ? "<think>" : "</think>"
    }

    private mutating func readText(finishing: Bool) -> String {
        guard read < ids.count else { return "" }
        let before = tokenizer.decode(tokens: Array(ids.prefix(read)), skipSpecialTokens: true)
        let text = tokenizer.decode(tokens: ids, skipSpecialTokens: true)
        guard finishing || text.unicodeScalars.last != "\u{FFFD}" else { return "" }
        let tail = text.unicodeScalars.dropFirst(before.unicodeScalars.count)
        guard finishing || !tail.isEmpty else { return "" }
        ids.removeFirst(read)
        read = ids.count
        return String(tail)
    }
}
