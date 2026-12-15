// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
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
    @Option(name: .customLong("image"), parsing: .singleValue, help: "Attach one still image from FILE.")
    var images: [String] = []
    @Option(help: "Inference engine.") var engine: Backend = .worker
    @Option(name: .customLong("max-new"), help: "Maximum number of new tokens.") var maxNew = 256
    @Option(name: .customLong("max-seq"), help: "KV cache length, a positive multiple of 32.") var maxSeq = 1024
    @Flag(help: "Enable the chat template's thinking mode.") var think = false
    @Flag(help: "Use raw text and the model's BOS; in chat, join turns with newlines.") var raw = false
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
        guard images.count <= 1 else { throw ValidationError("--image accepts one file") }
        guard images.first != "" else { throw ValidationError("--image requires a nonempty path") }
        guard !raw || images.isEmpty else { throw ValidationError("--raw cannot be used with --image") }
    }

    func run() async throws {
        let store = ModelStore()
        let model = try await installedRunModel(name, in: store)
        let modelType = model.exportModelType
        if modelType.flatMap(ImageModelFamily.init(rawValue:)) != nil {
            throw RunError("\(escapeControls(name)) is an image generation model; use `otensix image`")
        }
        switch modelType ?? "" {
        case "whisper":
            throw RunError("\(escapeControls(name)) is a Whisper model; use `otensix transcribe`")
        case "qwen3_tts":
            throw RunError("\(escapeControls(name)) is a Qwen3-TTS model; use `otensix speak`")
        case "chronos3":
            throw RunError("\(escapeControls(name)) is a Chronos-3 model; use `otensix forecast`")
        default:
            break
        }

        let workerConfiguration: WorkerConfiguration?
        switch self.engine {
        case .worker:
            if let kernels, setenv("TENSIX_KERNELS", kernels, 1) != 0 {
                throw RunError("could not set TENSIX_KERNELS")
            }
            let configuration = try WorkerConfiguration.resolve(home: store.home)
            _ = try await WorkerCheck.run(configuration: configuration)
            workerConfiguration = configuration
        case .native:
            try OtensixConfigFile.checkNativeHostPolicy(home: store.home)
            workerConfiguration = nil
        }

        if EmbeddingExport.hasMetadata(in: model.directory) {
            throw RunError("\(escapeControls(name)) is an embedding model; use `otensix embed`")
        }

        let image = try images.first.map { try RunImage($0, exportDirectory: model.directory) }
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
            useKernels = kernels != nil || !(ProcessInfo.processInfo.environment["TENSIX_KERNELS"] ?? "").isEmpty
            let worker = OTWorkerEngine(
                configuration: workerConfiguration, logger: workerLog.logger, isolateProcessGroup: true
            )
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
                LoadOptions(
                    maxSeq: maxSeq, trace: trace, traceMB: traceMB, deviceID: deviceID, kernels: useKernels,
                    requiresImage: image != nil
                )
            )
            if interrupts.isTerminating { await interrupts.park() }
            writeError("loaded \(model.name) in \(formatSeconds(loaded.seconds)) s\n")
            if let input {
                let result = try await answer(
                    input, messages: [], image: image, tokenizer: tokenizer, interrupts: interrupts
                )
                await engine.shutdown()
                if result.interrupted { throw ExitCode(130) }
            } else {
                try await chat(
                    initialImage: image, exportDirectory: model.directory, tokenizer: tokenizer, interrupts: interrupts
                )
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

    private func chat(
        initialImage: RunImage?, exportDirectory: URL, tokenizer: OTPrompt, interrupts: RunInterrupts
    ) async throws {
        var messages: [[String: any Sendable]] = []
        var pendingImage = initialImage
        while true {
            writeOutput("> ")
            guard let line = readLine() else {
                writeOutput("\n")
                break
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "/bye" { break }
            if trimmed.isEmpty { continue }
            let command = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if command.first == "/image" {
                do {
                    guard command.count == 2 else { throw RunError("Usage: /image FILE") }
                    guard !raw else { throw RunError("--raw cannot be used with /image") }
                    pendingImage = try RunImage(String(command[1]), exportDirectory: exportDirectory)
                } catch {
                    writeError(oneLine(error) + "\n")
                }
                continue
            }
            messages.append(["role": "user", "content": line])
            let image = pendingImage
            pendingImage = nil
            do {
                let result = try await answer(
                    line, messages: messages, image: image, tokenizer: tokenizer, interrupts: interrupts
                )
                if result.interrupted && result.text.isEmpty {
                    messages.removeLast()
                } else {
                    messages.append(["role": "assistant", "content": result.text])
                }
            } catch where image != nil {
                messages.removeLast()
                writeError(oneLine(error) + "\n")
            }
        }
    }

    private func answer(
        _ input: String, messages: [[String: any Sendable]], image: RunImage?, tokenizer: OTPrompt,
        interrupts: RunInterrupts
    ) async throws -> (text: String, interrupted: Bool) {
        var chatMessages = messages.isEmpty ? [["role": "user", "content": input]] : messages
        if image != nil { chatMessages[chatMessages.count - 1] = ImagePrompt.userMessage(input) }
        let rendered = raw ? nil : try tokenizer.renderChatPrompt(chatMessages, thinking: think)
        let text = rendered?.text
            ?? (messages.isEmpty ? input : messages.compactMap { $0["content"] as? String }.joined(separator: "\n"))
        let promptIDs = (raw ? tokenizer.templateBOS : []) + (try tokenizer.encode(text))
        guard !promptIDs.isEmpty else { throw RunError("prompt is empty (no token IDs)") }
        let pad = try image?.prompt.validate(promptIDs)
        guard image != nil || promptIDs.count <= maxSeq else {
            throw RunError("prompt has \(promptIDs.count) tokens, exceeding --max-seq \(maxSeq)")
        }
        var output = RunOutput(
            tokenizer: tokenizer, splitThinking: !raw, showThinking: think,
            startsInReasoning: rendered?.startsInReasoning ?? false
        )
        var newIDs: [UInt32] = []
        var done: DoneInfo?
        let params = GenerateParams(maxNew: maxNew, stopIDs: tokenizer.stopIDs.sorted(), image: image?.path)
        guard let stream = interrupts.begin(promptIDs, params) else {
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
                var displayed = promptIDs
                // The worker expands the single pad before prefill and returns the expanded length.
                if let pad, done.nPrompt > promptIDs.count, done.nPrompt <= maxSeq {
                    displayed.insert(contentsOf: repeatElement(promptIDs[pad], count: done.nPrompt - promptIDs.count), at: pad)
                }
                writeOutput("prompt ids: \(displayed)\nnew ids: \(newIDs)\n")
            }
            writeError(summary(done, trace: trace) + "\n")
            return (output.text, interrupted || done.reason == .cancel)
        } catch {
            _ = await interrupts.end()
            throw error
        }
    }
}

private struct RunImage {
    let path: String
    let prompt: ImagePrompt

    init(_ file: String, exportDirectory: URL) throws {
        path = URL(fileURLWithPath: (file as NSString).expandingTildeInPath).standardizedFileURL.path
        prompt = try ImagePrompt(exportDirectory: exportDirectory)
    }
}

func installedRunModel(_ name: String, in store: ModelStore) async throws -> StoredModel {
    do {
        return try await store.model(name)
    } catch ModelLookupError.notFound(let message) {
        if message.hasPrefix("Unknown model alias '") {
            throw RunError("no model or alias named \(escapeControls(name)); use hf.co/<org>/<repo>:<variant>")
        }
        throw RunError("pull it first: otensix pull \(escapeControls(name))")
    }
}

struct RunError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
