// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import ArgumentParser
import Foundation
import OTEngine
import OTPrompt
import OTStore
import OTWorkerEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run an installed model or chat with it.")

    @Argument(help: "An installed model name or alias.") var name: String
    @Argument(help: "A prompt; omit to chat or read from standard input.") var prompt: String?
    @Option(name: .customLong("max-new"), help: "Maximum number of new tokens.") var maxNew = 256
    @Option(name: .customLong("max-seq"), help: "KV cache length, a positive multiple of 32.") var maxSeq = 1024
    @Flag(help: "Enable the chat template's thinking mode.") var think = false
    @Flag(help: "Use raw text and the template's BOS; in chat, join turns with newlines.") var raw = false
    @Flag(help: "Replay decode steps from a device trace.") var trace = false
    @Option(name: .customLong("trace-mb"), help: "Trace region size in MiB.") var traceMB = 64
    @Option(name: .customLong("device-id"), help: "Device index.") var deviceID = 0
    @Option(help: "Path to a tensix-kernels checkout.") var kernels: String?
    @Flag(help: "Print the prompt and generated token IDs.") var ids = false
    @Flag(help: "Show the worker's standard error.") var verbose = false

    func validate() throws {
        guard maxNew >= 0 else { throw ValidationError("--max-new must be nonnegative") }
        guard maxSeq > 0, maxSeq.isMultiple(of: 32) else {
            throw ValidationError("--max-seq must be a positive multiple of 32")
        }
        guard traceMB >= 0 else { throw ValidationError("--trace-mb must be nonnegative") }
        guard deviceID >= 0 else { throw ValidationError("--device-id must be nonnegative") }
        guard kernels != "" else { throw ValidationError("--kernels requires a nonempty path") }
    }

    func run() async throws {
        let store = ModelStore()
        let model: StoredModel
        do {
            model = try await store.show(name).model
        } catch {
            // The store does not expose a typed not-installed error or a separate lookup.
            let message = error.localizedDescription
            if (message.hasPrefix("Model '") && message.hasSuffix("' is not installed."))
                || message.hasPrefix("Unknown model alias '") {
                throw RunError("pull it first: otensix pull \(name)")
            }
            throw error
        }

        let interactive = prompt == nil && isatty(STDIN_FILENO) == 1
        let input = interactive ? nil : (prompt ?? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self))
        let tokenizer = try await OTPrompt(exportDirectory: model.directory)
        let log = try WorkerLog(home: store.home, verbose: verbose)
        if let kernels, setenv("TENSIX_KERNELS", kernels, 1) != 0 {
            throw RunError("could not set TENSIX_KERNELS")
        }
        let useKernels = kernels != nil || !(ProcessInfo.processInfo.environment["TENSIX_KERNELS"] ?? "").isEmpty
        let python = ProcessInfo.processInfo.environment["OTENSIX_PYTHON"]
        let launcher = try WorkerPython(python: python ?? "python3")
        defer { launcher.remove() }
        guard setenv("OTENSIX_PYTHON", launcher.path, 1) == 0 else {
            throw RunError("could not configure the worker launcher")
        }
        let engine = OTWorkerEngine(logger: log.logger)
        let restored = python.map { setenv("OTENSIX_PYTHON", $0, 1) } ?? unsetenv("OTENSIX_PYTHON")
        guard restored == 0 else { throw RunError("could not restore OTENSIX_PYTHON") }
        let interrupts = RunInterrupts(engine: engine, launcher: launcher)
        do {
            writeError("loading \(model.name)...\n")
            let loaded = try await engine.load(
                ModelRef(exportDir: model.directory.path, name: model.name),
                LoadOptions(maxSeq: maxSeq, trace: trace, traceMB: traceMB, deviceID: deviceID, kernels: useKernels)
            )
            launcher.remove()
            writeError("loaded \(model.name) in \(formatSeconds(loaded.seconds)) s\n")
            if let input {
                let result = try await answer(input, messages: [], tokenizer: tokenizer, engine: engine, interrupts: interrupts)
                await engine.shutdown()
                if result.interrupted { throw ExitCode(130) }
            } else {
                try await chat(tokenizer: tokenizer, engine: engine, interrupts: interrupts)
                await engine.shutdown()
            }
        } catch {
            await engine.shutdown()
            if error is ExitCode { throw error }
            writeError(oneLine(error) + "\n")
            log.printTail()
            throw ExitCode.failure
        }
    }

    private func chat(tokenizer: OTPrompt, engine: OTWorkerEngine, interrupts: RunInterrupts) async throws {
        var messages: [[String: any Sendable]] = []
        while true {
            writeOutput("> ")
            guard let line = readLine() else { break }
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == "/bye" { break }
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            messages.append(["role": "user", "content": line])
            let result = try await answer(line, messages: messages, tokenizer: tokenizer, engine: engine, interrupts: interrupts)
            if result.interrupted && result.text.isEmpty {
                messages.removeLast()
            } else {
                messages.append(["role": "assistant", "content": result.text])
            }
        }
    }

    private func answer(
        _ input: String, messages: [[String: any Sendable]], tokenizer: OTPrompt,
        engine: OTWorkerEngine, interrupts: RunInterrupts
    ) async throws -> (text: String, interrupted: Bool) {
        let chatMessages: [[String: any Sendable]] = messages.isEmpty ? [["role": "user", "content": input]] : messages
        let rendered = raw
            ? (messages.isEmpty ? input : messages.compactMap { $0["content"] as? String }.joined(separator: "\n"))
            : try tokenizer.chatPrompt(chatMessages, thinking: think)
        let promptIDs = (raw ? tokenizer.templateBOS : []) + (try tokenizer.encode(rendered))
        let chat = !messages.isEmpty
        var output = RunOutput(tokenizer: tokenizer, chat: chat, showThinking: think, rendered: rendered)
        var newIDs: [UInt32] = []
        var done: DoneInfo?
        interrupts.begin()
        do {
            for try await event in engine.generate(promptIDs, GenerateParams(maxNew: maxNew, stopIDs: tokenizer.stopIDs.sorted())) {
                switch event {
                case .token(let id):
                    newIDs.append(id)
                    try output.append(id)
                case .done(let info):
                    done = info
                }
            }
            let interrupted = await interrupts.end()
            guard let done else { throw RunError("worker ended generation without a result") }
            try output.finish()
            writeOutput("\n")
            if ids {
                writeOutput("prompt ids: \(promptIDs)\nnew ids: \(newIDs)\n")
            }
            writeError(summary(done, trace: trace) + "\n")
            return (output.text, interrupted || done.reason == .cancel)
        } catch {
            _ = await interrupts.end()
            throw error
        }
    }
}

struct RunError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
