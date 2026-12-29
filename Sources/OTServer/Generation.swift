// SPDX-License-Identifier: Apache-2.0
import Foundation
import Logging
import OTEngine
import OTPrompt
import OTScheduler
import OTStore

struct GenerationText {
    var content = ""
    var thinking = ""

    var isEmpty: Bool { content.isEmpty && thinking.isEmpty }
}

struct GenerationResult {
    var text = GenerationText()
    var reason = "length"
    var totalDuration: Int64 = 0
    var loadDuration: Int64 = 0
    var promptEvalCount = 0
    var promptEvalDuration: Int64 = 0
    var evalCount = 0
    var evalDuration: Int64 = 0
}

enum GenerationNotice {
    case reloading
    case status(String)
}

extension Server {
    func generate(
        _ input: GenerationInput, logger: Logger, onNotice: ((GenerationNotice) throws -> Void)? = nil,
        onText: ((GenerationText) throws -> Void)? = nil
    ) async throws -> GenerationResult {
        let clock = ContinuousClock()
        let start = clock.now
        let model = try await store.model(input.model)
        var result = GenerationResult()
        if !input.route.isOpenAI && !input.hasInput && input.keepAlive.isImmediate {
            try await scheduler.unload(model.name)
            result.reason = "unload"
            result.totalDuration = nanoseconds(start.duration(to: clock.now))
            return result
        }
        let modelType = model.exportModelType
        if modelType.flatMap(ImageModelFamily.init(rawValue:)) != nil {
            throw APIError.badRequest("Use POST /v1/images/generations with this model.", param: "model")
        }
        if modelType == "whisper" || modelType == "qwen3_tts" {
            let route = modelType == "whisper" ? "transcriptions" : "speech"
            throw APIError.badRequest("Model '\(input.model)' requires POST /v1/audio/\(route).", param: "model")
        }
        guard modelType != "chronos3" else {
            throw APIError.badRequest(
                "Model '\(input.model)' is a Chronos-3 model; use POST /api/forecast.",
                param: "model"
            )
        }
        guard !EmbeddingExport.hasMetadata(in: model.directory) else {
            throw APIError.badRequest("Model '\(input.model)' is an embedding model; use POST /api/embed.", param: "model")
        }

        try Task.checkCancellation()
        let imagePrompt: ImagePrompt?
        do {
            imagePrompt = try input.image.map { _ in try ImagePrompt(exportDirectory: model.directory) }
        } catch ImagePromptError.unsupportedModel {
            throw APIError.unsupported("images")
        }
        let prompt = try await OTPrompt(exportDirectory: model.directory)
        let (ids, startsInReasoning) = try preparePrompt(input, using: prompt)
        do {
            try imagePrompt?.validate(ids)
        } catch let error as ImagePromptError {
            throw APIError.badRequest(error.localizedDescription, param: "images")
        }
        guard imagePrompt != nil || ids.count <= input.maxSeq else {
            throw APIError.badRequest(
                "Prompt uses \(ids.count) tokens, exceeding num_ctx (\(input.maxSeq) rounded).", param: "num_ctx"
            )
        }
        let loadingOnly = !input.route.isOpenAI && !input.hasInput
        let limit = if loadingOnly { 0 } else if imagePrompt != nil {
            input.maxNew
        } else {
            min(input.maxNew, input.maxSeq - ids.count)
        }
        try Task.checkCancellation()
        let upload = try input.image.map { try RequestFiles(home: store.home).write($0, as: .image, logger: logger) }
        defer { upload?.remove(logger: logger) }
        let reference = ModelRef(exportDir: model.directory.path, name: model.name)
        let scheduled = SchedulerRequest(
            model: SchedulerModel(reference, sizeBytes: UInt64(model.size)),
            ids: ids, params: GenerateParams(maxNew: limit, stopIDs: prompt.stopIDs.sorted(), image: upload?.path),
            numCtx: input.numCtx, kernels: kernels, keepAlive: input.keepAlive
        )

        var detokenizer = prompt.makeDetokenizer()
        var stop = StopMatcher(stops: input.stops)
        var think = ThinkSplitter(startsInReasoning: startsInReasoning)
        let splitThinking = input.think || prompt.hasChannels
        var done: DoneInfo?
        var firstToken: ContinuousClock.Instant?
        var stoppedAt: ContinuousClock.Instant?
        var generatedCount = 0
        func emit(_ delta: GenerationText) throws {
            guard !delta.isEmpty else { return }
            if let onText {
                try onText(delta)
            } else {
                result.text.content += delta.content
                result.text.thinking += delta.thinking
            }
        }
        func emitText(_ text: String) throws {
            if splitThinking {
                let delta = think.append(text)
                try emit(GenerationText(content: delta.content, thinking: input.think ? delta.reasoning : ""))
            } else {
                try emit(GenerationText(content: text))
            }
        }
        func emitDecoded(_ text: String) throws {
            let ready = stop.append(text)
            if stop.didStop { stoppedAt = clock.now }
            try emitText(ready)
        }

        do {
            generation: for try await event in await scheduler.submit(scheduled) {
                try Task.checkCancellation()
                switch event {
                case .queued(let position): logger.debug("Generation queued at position \(position).")
                case .reloading: try onNotice?(.reloading)
                case .loadStatus(let detail): try onNotice?(.status(detail))
                case .loaded(_, let seconds): result.loadDuration = nanoseconds(seconds)
                case .engine(.token(let id)):
                    if firstToken == nil { firstToken = clock.now }
                    generatedCount += 1
                    try emitDecoded(detokenizer.append(id))
                    // Releasing the scheduler stream cancels this request. The engine drains its own reply.
                    if stop.didStop { break generation }
                case .engine(.done(let info)): done = info
                }
            }
        } catch SchedulerError.insufficientMaxSeq(let requested, let actual) {
            let size = input.numCtx == requested ? "\(requested)" : "\(input.numCtx) (rounded to \(requested))"
            throw APIError.badRequest("Requested num_ctx \(size) exceeds model maximum \(actual).", param: "num_ctx")
        }
        try Task.checkCancellation()
        guard done != nil || stop.didStop else {
            throw APIError(status: .internalServerError, message: "Engine ended generation without a done event.")
        }
        if !stop.didStop { try emitDecoded(detokenizer.finish()) }
        try emitText(stop.finish())
        if splitThinking {
            let tail = think.finish()
            try emit(GenerationText(content: tail.content, thinking: input.think ? tail.reasoning : ""))
        }

        result.totalDuration = nanoseconds(start.duration(to: clock.now))
        if let stoppedAt, let firstToken {
            result.reason = "stop"
            result.promptEvalCount = ids.count
            result.promptEvalDuration = max(1, nanoseconds(start.duration(to: firstToken)))
            result.evalCount = generatedCount
            result.evalDuration = max(1, nanoseconds(firstToken.duration(to: stoppedAt)))
        } else if let done {
            result.reason = loadingOnly ? "load" : done.reason.rawValue
            result.promptEvalCount = done.nPrompt
            result.promptEvalDuration = nanoseconds(done.prefillS)
            result.evalCount = done.nNew
            result.evalDuration = nanoseconds(done.decodeS)
        }
        return result
    }

    private func preparePrompt(_ input: GenerationInput, using tokenizer: OTPrompt) throws -> ([UInt32], Bool) {
        if !input.hasInput && !input.route.isOpenAI { return ([], false) }
        if input.raw {
            let ids = tokenizer.templateBOS + (try tokenizer.encode(input.prompt))
            guard !ids.isEmpty else {
                throw APIError.badRequest("Field 'prompt' must produce at least one token.", param: "prompt")
            }
            guard input.think, let open = input.prompt.range(of: "<think>", options: [.backwards, .literal]) else {
                return (ids, false)
            }
            let closed = input.prompt.range(
                of: "</think>", options: .literal, range: open.upperBound..<input.prompt.endIndex
            ) != nil
            return (ids, !closed)
        }
        var messages = input.messages
        if !input.route.isChat {
            messages.append(input.image == nil ? ["role": "user", "content": input.prompt]
                : ImagePrompt.userMessage(input.prompt))
        }
        let rendered = try tokenizer.renderChatPrompt(messages, thinking: input.think)
        return (try tokenizer.encode(rendered.text), rendered.startsInReasoning)
    }
}

private func nanoseconds(_ seconds: Double) -> Int64 {
    guard seconds.isFinite, seconds > 0 else { return 0 }
    let value = (seconds * 1e9).rounded()
    return value < Double(Int64.max) ? Int64(value) : Int64.max
}

func nanoseconds(_ duration: Duration) -> Int64 {
    let parts = duration.components
    return nanoseconds(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
}
