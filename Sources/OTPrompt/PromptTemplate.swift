// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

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
    let eosToken: String?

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
            Self.rewriteCallLoopVariable(
                $0.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
            )
        }
        bosToken = tokens.bosToken?.content ?? ""
        eosToken = tokens.eosToken?.content
    }

    func render(_ messages: [ChatMessage], thinking: Bool, detectReasoning: Bool = false) throws -> ChatPrompt {
        guard let source else { throw TokenizerError.missingChatTemplate }
        let template = try Template(source, with: .init(lstripBlocks: true, trimBlocks: true))
        var context: [String: Value] = [
            "messages": .array(try messages.map { try Value(any: $0) }),
            "add_generation_prompt": .boolean(true),
            "enable_thinking": .boolean(thinking),
            "bos_token": .string(bosToken),
            "eos_token": .string(eosToken ?? ""),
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

    /// swift-jinja lexes `call` as a keyword token, so `{% for call in ... %}` fails to parse.
    /// Rename the loop variable to `_call` inside any `for call in ... endfor` block.
    static func rewriteCallLoopVariable(_ template: String) -> String {
        guard template.contains("for call in") else { return template }
        var out = ""
        out.reserveCapacity(template.count + 32)
        var i = template.startIndex
        var callLoopDepths: [Int] = []
        var forDepth = 0

        while i < template.endIndex {
            let nextStmt = template.range(of: "{%", range: i..<template.endIndex)
            let nextExpr = template.range(of: "{{", range: i..<template.endIndex)
            let tagStart: Range<String.Index>?
            let isStatement: Bool
            switch (nextStmt, nextExpr) {
            case (let s?, let e?):
                if s.lowerBound <= e.lowerBound {
                    tagStart = s; isStatement = true
                } else {
                    tagStart = e; isStatement = false
                }
            case (let s?, nil):
                tagStart = s; isStatement = true
            case (nil, let e?):
                tagStart = e; isStatement = false
            case (nil, nil):
                tagStart = nil; isStatement = false
            }

            guard let start = tagStart else {
                out.append(contentsOf: template[i...])
                break
            }
            out.append(contentsOf: template[i..<start.lowerBound])
            let closeDelim = isStatement ? "%}" : "}}"
            guard let end = template.range(of: closeDelim, range: start.upperBound..<template.endIndex) else {
                out.append(contentsOf: template[start.lowerBound...])
                break
            }

            var tag = String(template[start.lowerBound..<end.upperBound])
            if isStatement {
                let inner = trimmedTagInner(tag)
                if inner.hasPrefix("for ") {
                    forDepth += 1
                    if inner.hasPrefix("for call in ") || inner.hasPrefix("for call in\t") || inner.hasPrefix("for call in\n") {
                        callLoopDepths.append(forDepth)
                    }
                }
                if !callLoopDepths.isEmpty {
                    tag = replaceIdentifier(in: tag, from: "call", to: "_call")
                }
                if inner == "endfor" || inner.hasPrefix("endfor ") {
                    if callLoopDepths.last == forDepth {
                        callLoopDepths.removeLast()
                    }
                    forDepth = max(0, forDepth - 1)
                }
            } else if !callLoopDepths.isEmpty {
                tag = replaceIdentifier(in: tag, from: "call", to: "_call")
            }
            out.append(contentsOf: tag)
            i = end.upperBound
        }
        return out
    }

    private static func trimmedTagInner(_ tag: String) -> String {
        var s = tag.dropFirst(2).dropLast(2)
        if s.first == "-" || s.first == "+" { s = s.dropFirst() }
        if s.last == "-" || s.last == "+" { s = s.dropLast() }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceIdentifier(in tag: String, from target: String, to replacement: String) -> String {
        let chars = Array(tag)
        let targetChars = Array(target)
        var out = ""
        out.reserveCapacity(tag.count + 8)
        var idx = 0
        var quote: Character? = nil

        while idx < chars.count {
            let c = chars[idx]
            if let q = quote {
                out.append(c)
                if c == "\\" && idx + 1 < chars.count {
                    idx += 1
                    out.append(chars[idx])
                } else if c == q {
                    quote = nil
                }
                idx += 1
                continue
            }
            if c == "'" || c == "\"" {
                quote = c
                out.append(c)
                idx += 1
                continue
            }
            if idx + targetChars.count <= chars.count && Array(chars[idx..<(idx + targetChars.count)]) == targetChars {
                let prev = idx > 0 ? chars[idx - 1] : nil
                let next = idx + targetChars.count < chars.count ? chars[idx + targetChars.count] : nil
                let prevIsIdentOrDot = prev.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." } ?? false
                let nextIsIdent = next.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
                if !prevIsIdentOrDot && !nextIsIdent {
                    out.append(contentsOf: replacement)
                    idx += targetChars.count
                    continue
                }
            }
            out.append(c)
            idx += 1
        }
        return out
    }
}
