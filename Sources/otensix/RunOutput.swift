// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine
import OTPrompt
import OTWorkerEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct RunOutput {
    private var detokenizer: IncrementalDetokenizer
    private var splitter: ThinkSplitter
    private let splitThinking: Bool
    private let showThinking: Bool
    private let color: Bool
    private var showedThinking = false
    private(set) var text = ""

    init(tokenizer: OTPrompt, splitThinking: Bool, showThinking: Bool, startsInReasoning: Bool) {
        detokenizer = tokenizer.makeDetokenizer()
        splitter = ThinkSplitter(startsInReasoning: startsInReasoning)
        self.splitThinking = splitThinking
        self.showThinking = showThinking
        color = isatty(STDOUT_FILENO) == 1
    }

    mutating func append(_ id: UInt32) throws {
        emit(try detokenizer.append(id))
    }

    mutating func finish() throws {
        emit(try detokenizer.finish())
        if splitThinking { display(splitter.finish()) }
    }

    private mutating func emit(_ chunk: String) {
        text += chunk
        if splitThinking {
            var rest = chunk[...]
            while let end = rest.firstIndex(of: ">") {
                let next = rest.index(after: end)
                display(splitter.append(String(rest[..<next])))
                rest = rest[next...]
            }
            display(splitter.append(String(rest)))
        } else {
            writeOutput(chunk)
        }
    }

    private mutating func display(_ delta: ThinkSplitter.Delta) {
        if showThinking && !delta.reasoning.isEmpty {
            writeOutput(color ? "\u{1B}[2m\(delta.reasoning)\u{1B}[0m" : delta.reasoning)
            showedThinking = true
        }
        guard !delta.content.isEmpty else { return }
        if showedThinking && !delta.content.hasPrefix("\n") { writeOutput("\n\n") }
        showedThinking = false
        writeOutput(delta.content)
    }
}

func writeOutput(_ text: String) {
    FileHandle.standardOutput.write(Data(text.utf8))
}

func writeError(_ text: String) {
    FileHandle.standardError.write(Data(text.utf8))
}

func formatSeconds(_ value: Double) -> String {
    String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
}

func summary(_ done: DoneInfo, trace: Bool) -> String {
    let decoded = max(done.nNew - 1, 0)
    let rate = decoded > 0 && done.decodeS > 0 ? ", decode \(formatSeconds(Double(decoded) / done.decodeS)) tok/s" : ""
    let mode = trace ? "traced decode" : "eager, no trace"
    return "[\(done.nPrompt) prompt tokens in \(formatSeconds(done.prefillS)) s, \(done.nNew) new\(rate); \(mode)]"
}

func oneLine(_ error: any Error) -> String {
    let message: String
    if case WorkerEngineError.exited(let status, _, let detail) = error {
        message = "worker exited (\(status))" + (detail.map { ": \($0)" } ?? "")
    } else if let localized = error as? any LocalizedError, let description = localized.errorDescription {
        message = description
    } else {
        message = String(describing: error)
    }
    return message.split(whereSeparator: \.isNewline).joined(separator: " ")
}
