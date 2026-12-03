// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation

public struct ThinkSplitter: Sendable {
    public struct Delta: Equatable, Sendable {
        public fileprivate(set) var reasoning = ""
        public fileprivate(set) var content = ""

        fileprivate mutating func append(_ text: String, isReasoning: Bool) {
            if isReasoning {
                reasoning += text
            } else {
                content += text
            }
        }
    }

    private var isReasoning = false
    private var pending = ""
    private var delimiter: String { isReasoning ? "</think>" : "<think>" }

    public init() {}

    public init(renderedPrompt: String) {
        if let open = renderedPrompt.range(of: "<think>", options: [.backwards, .literal]) {
            isReasoning = renderedPrompt.range(
                of: "</think>", options: .literal, range: open.upperBound..<renderedPrompt.endIndex
            ) == nil
        }
    }

    public mutating func append(_ text: String) -> Delta {
        pending += text
        var delta = Delta()
        var start = pending.startIndex
        while let tag = pending.range(of: delimiter, options: .literal, range: start..<pending.endIndex) {
            let before = pending.utf8[start..<tag.lowerBound]
            delta.append(String(decoding: before, as: UTF8.self), isReasoning: isReasoning)
            isReasoning.toggle()
            start = tag.upperBound
        }

        let rest = pending.utf8[start...]
        // A possible tag prefix may be completed by the next chunk.
        let marker = delimiter.utf8
        var held = min(rest.count, marker.count - 1)
        while held > 0 && !rest.suffix(held).elementsEqual(marker.prefix(held)) {
            held -= 1
        }
        delta.append(String(decoding: rest.dropLast(held), as: UTF8.self), isReasoning: isReasoning)
        pending = String(decoding: rest.suffix(held), as: UTF8.self)
        return delta
    }

    public mutating func finish() -> Delta {
        var delta = Delta()
        delta.append(pending, isReasoning: isReasoning)
        pending = ""
        return delta
    }
}
