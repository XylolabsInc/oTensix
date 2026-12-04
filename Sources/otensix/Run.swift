// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import ArgumentParser
import Foundation
import OTEngine
import OTNativeEngine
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

    enum Backend: String, ExpressibleByArgument {
        case worker, native
    }

    @Argument(help: "An installed model name or alias.") var name: String
    @Argument(help: "A prompt; omit to chat or read from standard input.") var prompt: String?
    @Option(help: "Inference engine.") var engine: Backend = .worker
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
            model = try await store.model(name)
        } catch ModelLookupError.notFound(let message) {
            if message.hasPrefix("Unknown model alias '") {
                throw RunError("no model or alias named \(escapeControls(name)); use hf.co/<org>/<repo>:<variant>")
            }
            throw RunError("pull it first: otensix pull \(escapeControls(name))")
        }

        let interactive = prompt == nil && isatty(STDIN_FILENO) == 1
        let input = interactive ? nil : (prompt ?? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self))
        let tokenizer = try await OTPrompt(exportDirectory: model.directory)
        let engine: any Engine
        let log: WorkerLog?
        let useKernels: Bool
        let interrupts: RunInterrupts
        switch self.engine {
        case .worker:
            let workerLog = try WorkerLog(home: store.home, verbose: verbose)
            log = workerLog
            if let kernels, setenv("TENSIX_KERNELS", kernels, 1) != 0 {
                throw RunError("could not set TENSIX_KERNELS")
            }
            useKernels = kernels != nil || !(ProcessInfo.processInfo.environment["TENSIX_KERNELS"] ?? "").isEmpty
            let worker = OTWorkerEngine(logger: workerLog.logger, isolateProcessGroup: true)
            engine = worker
            interrupts = RunInterrupts(
                engine: worker, exitAfterGeneration: !interactive,
                cancel: { await worker.cancel() }, kill: { worker.killProcessGroup() }
            )
        case .native:
            log = nil
            useKernels = kernels != nil
            let native = NativeEngine()
            engine = native
            interrupts = RunInterrupts(engine: native, exitAfterGeneration: !interactive, cancel: { native.cancel() })
        }
        do {
            writeError("loading \(model.name)...\n")
            let loaded = try await engine.load(
                ModelRef(exportDir: model.directory.path, name: model.name),
                LoadOptions(maxSeq: maxSeq, trace: trace, traceMB: traceMB, deviceID: deviceID, kernels: useKernels)
            )
            if interrupts.isTerminating { await interrupts.park() }
            writeError("loaded \(model.name) in \(formatSeconds(loaded.seconds)) s\n")
            if let input {
                let result = try await answer(input, messages: [], tokenizer: tokenizer, interrupts: interrupts)
                await engine.shutdown()
                if result.interrupted { throw ExitCode(130) }
            } else {
                try await chat(tokenizer: tokenizer, interrupts: interrupts)
                await engine.shutdown()
            }
            if interrupts.isTerminating { await interrupts.park() }
        } catch {
            await engine.shutdown()
            if interrupts.isTerminating { await interrupts.park() }
            if error is ExitCode { throw error }
            writeError(oneLine(error) + "\n")
            log?.printTail()
            throw ExitCode.failure
        }
    }

    private func chat(tokenizer: OTPrompt, interrupts: RunInterrupts) async throws {
        var messages: [[String: any Sendable]] = []
        while true {
            writeOutput("> ")
            guard let line = readLine() else {
                writeOutput("\n")
                break
            }
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == "/bye" { break }
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            messages.append(["role": "user", "content": line])
            let result = try await answer(line, messages: messages, tokenizer: tokenizer, interrupts: interrupts)
            if result.interrupted && result.text.isEmpty {
                messages.removeLast()
            } else {
                messages.append(["role": "assistant", "content": result.text])
            }
        }
    }

    private func answer(
        _ input: String, messages: [[String: any Sendable]], tokenizer: OTPrompt,
        interrupts: RunInterrupts
    ) async throws -> (text: String, interrupted: Bool) {
        let chatMessages: [[String: any Sendable]] = messages.isEmpty ? [["role": "user", "content": input]] : messages
        let rendered = raw ? nil : try tokenizer.renderChatPrompt(chatMessages, thinking: think)
        let text = rendered?.text
            ?? (messages.isEmpty ? input : messages.compactMap { $0["content"] as? String }.joined(separator: "\n"))
        let promptIDs = (raw ? tokenizer.templateBOS : []) + (try tokenizer.encode(text))
        guard !promptIDs.isEmpty else { throw RunError("prompt is empty (no token IDs)") }
        guard promptIDs.count <= maxSeq else {
            throw RunError("prompt has \(promptIDs.count) tokens, exceeding --max-seq \(maxSeq)")
        }
        var output = RunOutput(
            tokenizer: tokenizer, splitThinking: !raw, showThinking: think,
            startsInReasoning: rendered?.startsInReasoning ?? false
        )
        var newIDs: [UInt32] = []
        var done: DoneInfo?
        guard let stream = interrupts.begin(promptIDs, GenerateParams(maxNew: maxNew, stopIDs: tokenizer.stopIDs.sorted())) else {
            await interrupts.park()
        }
        do {
            for try await event in stream {
                switch event {
                case .token(let id):
                    newIDs.append(id)
                    try output.append(id)
                case .done(let info):
                    done = info
                }
            }
            let interrupted = await interrupts.end()
            guard let done else { throw RunError("engine ended generation without a result") }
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
