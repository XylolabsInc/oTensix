// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Tokenizers

public struct IncrementalDetokenizer: Sendable {
    private let tokenizer: any Tokenizer
    private let stopIDs: Set<UInt32>
    private var ids: [Int] = []
    // Keep the tokens from the last emission as left context for the next decode.
    private var read = 0
    private var stopped = false

    init(tokenizer: any Tokenizer, stopIDs: Set<UInt32>) {
        self.tokenizer = tokenizer
        self.stopIDs = stopIDs
    }

    public mutating func append(_ id: UInt32) throws -> String {
        guard !stopped else { return "" }
        if stopIDs.contains(id) {
            stopped = true
            return ""
        }
        ids.append(Int(id))
        return readText(finishing: false)
    }

    public mutating func reset() {
        ids.removeAll()
        read = 0
        stopped = false
    }

    /// Flush a terminal replacement character even if it came from incomplete UTF-8.
    public mutating func finish() throws -> String {
        readText(finishing: true)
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
