// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Logging
import OTEngine
import Synchronization

public actor OTWorkerEngine: WorkerLoadIdentity {
    private static let ids = Atomic<UInt64>(0)
    private static let warnedInvalidCancellationTimeout = Atomic(false)

    private enum ReplyReceiver {
        case startup
        case caller(UUID, CheckedContinuation<WorkerReply, any Error>)
        case abandoned
        case loadCleanup
    }

    private struct Pending {
        let expected: ReplyType
        var receiver: ReplyReceiver
        var write: WorkerInput.Write? = nil
    }

    private enum WorkerExit {
        case waiting(Task<Void, Never>)
        case timedOut
        case unconfirmed
    }

    private struct WriteRejected: Error {}

    private let configuration: WorkerConfiguration?
    private let logger: Logger
    private let isolateProcessGroup: Bool
    private let startupTimeout: Duration?
    private let shutdownTimeout: Duration
    private let cancellationTimeoutOverride: Duration?
    private let preparing = Mutex<[WorkerGeneration]>([])
    private let processGroup: WorkerProcessGroup

    private var process: WorkerProcess?
    private var workerProcessNumber: UInt64 = 0
    private var exitingWorker: WorkerExit?
    private var outgoing: WorkerInput? { process?.input }
    package var hasConfirmedExit: Bool {
        if case .unconfirmed = exitingWorker { return false }
        return process == nil
    }
    private var startupHello: WorkerHello?
    private var resolvedStartupTimeout = WorkerConfiguration.defaultStartupTimeout
    package private(set) var dispatchedModel: ModelRef?
    private var loadedOnSimulator = false
    private var loadedEmbedding: EmbeddingMetadata?
    private var loadedImageFamily: ImageModelFamily?
    private var stdoutDrained = false
    private var replyTimer: Task<Void, Never>?
    private var shutdownTimer: Task<Void, Never>?
    private var pending: Pending?
    private var generation: WorkerGeneration?
    private var activeForecast: WorkerForecast?
    private var activeEmbedding: WorkerEmbedding?
    private var activeAudio: WorkerAudio?
    private var activeImage: WorkerImage?
    private var inferenceWrite: WorkerInput.Write?
    private var waitingToReplayUnsentInference = false
    private var startingImageLoad = false
    private var cancellationTimer: Task<Void, Never>?
    private var operationInProgress = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var stderrLines = [String]()
    private var issue: String?
    private var terminalError: WorkerEngineError?
    private var failedWhileIdle = false
    private var closing = false
    private var releaseNotice: EngineNotice?
    private var releasedRequestID: String?
    private var releasedRequestTimer: Task<Void, Never>?
    private var releaseUpdate: Task<Void, Never>?
    private var releaseUpdateNumber: UInt64 = 0
    private var exitNoticeInProgress: UInt64?
    private var drainingFailedBatch = false
    private var noticeHandler: (@Sendable (EngineNotice) async -> Void)?

    private var controlReplyTimeout: Duration { min(shutdownTimeout, .seconds(5)) }

    /// Use `isolateProcessGroup` when the parent handles terminal interrupts itself.
    public init(
        configuration: WorkerConfiguration? = nil,
        logger: Logger = Logger(label: "otensix.worker"),
        cancellationTimeout: Duration? = nil,
        startupTimeout: Duration? = nil,
        shutdownTimeout: Duration = .seconds(30),
        isolateProcessGroup: Bool = false
    ) {
        precondition(shutdownTimeout > .zero)
        if let startupTimeout { precondition(startupTimeout > .zero) }
        if let cancellationTimeout { precondition(cancellationTimeout > .zero) }
        let environment = ProcessInfo.processInfo.environment
        self.configuration = configuration
        self.logger = logger
        self.isolateProcessGroup = isolateProcessGroup
        self.processGroup = WorkerProcessGroup(isolated: isolateProcessGroup)
        self.startupTimeout = startupTimeout
        self.shutdownTimeout = shutdownTimeout
        self.cancellationTimeoutOverride = Self.timeout(from: environment["OTENSIX_CANCEL_TIMEOUT"], logger: logger)
            ?? cancellationTimeout
    }

    private static func timeout(from value: String?, logger: Logger) -> Duration? {
        guard let value else { return nil }
        if let seconds = Double(value), let timeout = WorkerConfiguration.positiveTimeout(seconds) {
            return timeout
        }
        if !warnedInvalidCancellationTimeout.exchange(true, ordering: .relaxed) {
            logger.warning("Ignoring invalid OTENSIX_CANCEL_TIMEOUT. Expected \(WorkerConfiguration.timeoutExpectation).")
        }
        return nil
    }

    deinit {
        if case .waiting(let timer) = exitingWorker { timer.cancel() }
        process?.closeInput()
        process?.reapAfterEOF(within: shutdownTimeout)
    }

    /// Kill the worker's isolated process group without waiting for shutdown.
    nonisolated public func killProcessGroup() {
        if isolateProcessGroup { processGroup.killGroup() }
    }

    @discardableResult
    public func start() async throws -> WorkerHello {
        while true {
            try Task.checkCancellation()
            if releaseUpdate != nil || exitNoticeInProgress != nil || drainingFailedBatch {
                try await waitForChange()
                continue
            }
            if let terminalError { throw terminalError }
            guard !closing else { throw WorkerEngineError.closed }
            if process == nil { try launch() }
            if let startupHello, outgoing != nil { return startupHello }
            if startupHello != nil { logger.info("Waiting for worker exit after its output closed.") }
            try await waitForChange()
        }
    }

    public func hello() async throws -> WorkerHello {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .hello, proto: 1), expecting: .hello)
        guard case .hello(let hello) = reply else { throw unexpectedReply(reply.type) }
        return hello
    }

    public func setNoticeHandler(_ handler: (@Sendable (EngineNotice) async -> Void)?) {
        noticeHandler = handler
    }

    /// If a canceled load succeeds, the worker unloads it before later requests.
    public func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        try await acquireTurn()
        defer {
            startingImageLoad = false
            releaseTurn()
        }
        startingImageLoad = options.imageFamily != nil
        if let terminalError {
            try await waitForWorkerExit(after: terminalError)
            try Task.checkCancellation()
            guard !closing else { throw WorkerEngineError.closed }
            self.terminalError = nil
        }
        let hello = try await start()
        let workerProcess = workerProcessNumber
        if options.requiresImage { try hello.requireImage() }
        if options.requiresForecast { try hello.requireForecast() }
        if options.requiresEmbedding { try hello.requireEmbedding() }
        if let feature = options.requiresAudio { try hello.requireAudio(feature) }
        if options.imageFamily != nil { try hello.requireImageGeneration() }
        let reply = try await request(WorkerRequest(
            type: .load, dir: model.exportDir, maxSeq: options.maxSeq, trace: options.trace,
            traceMB: options.traceMB, deviceID: options.deviceID, kernels: options.kernels
        ), expecting: .loaded, loading: model)
        guard case .loaded(let info) = reply else { throw unexpectedReply(reply.type) }
        if options.requiresEmbedding, info.embedding == nil {
            throw EmbeddingError("The worker did not load a supported text embedding model.", param: "model")
        }
        if let feature = options.requiresAudio, info.family != feature.modelType || info.embedding != nil {
            throw WorkerEngineError.protocolViolation("the worker loaded \(info.family) for \(feature.rawValue)")
        }
        if let family = options.imageFamily, info.family != family.rawValue {
            let error = WorkerEngineError.protocolViolation("the worker loaded \(info.family) for \(family.rawValue)")
            fail(error)
            throw error
        }
        loadedOnSimulator = info.device.simulator
        return LoadInfo(family: info.family, maxSeq: info.maxSeq, seconds: info.seconds,
                        device: info.device, workerProcess: workerProcess, embedding: info.embedding)
    }

    public func encode(_ text: String) async throws -> [UInt32] {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        try requireTextModel()
        let reply = try await request(WorkerRequest(type: .encode, text: text), expecting: .encoded)
        guard case .encoded(let ids) = reply else { throw unexpectedReply(reply.type) }
        return ids
    }

    public func render(_ messages: [ChatMessage], think: Bool) async throws -> String {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        try requireTextModel()
        let reply = try await request(WorkerRequest(type: .render, messages: messages, think: think), expecting: .rendered)
        guard case .rendered(let text) = reply else { throw unexpectedReply(reply.type) }
        return text
    }

    public func unload() async throws {
        try await acquireTurn()
        defer { releaseTurn() }
        do {
            _ = try await start()
            _ = try await request(WorkerRequest(type: .unload), expecting: .unloaded)
            await releaseUpdate?.value
        } catch {
            await releaseUpdate?.value
            if let terminalError {
                do {
                    try await waitForWorkerExit(after: terminalError, cancellable: false)
                } catch {
                    throw EngineUnloadExitUnconfirmed()
                }
                // A terminated worker has released the device even when it never replied to unload.
                if case .unloadTimedOut = terminalError { return }
            }
            throw error
        }
        loadedOnSimulator = false
    }

    private func waitForWorkerExit(after error: WorkerEngineError, cancellable: Bool = true) async throws {
        while exitingWorker != nil || exitNoticeInProgress != nil {
            switch exitingWorker {
            case .timedOut, .unconfirmed: throw error
            default: break
            }
            try await waitForChange(cancellable: cancellable)
        }
    }

    private func acquireTurn(forGeneration: Bool = false) async throws {
        while operationInProgress || pending != nil || generation != nil || activeForecast != nil
                || activeEmbedding != nil || activeAudio != nil || activeImage != nil {
            try Task.checkCancellation()
            if let active = generation {
                if active.consumer.isTerminated {
                    cancelGeneration(number: active.number)
                } else if forGeneration {
                    throw WorkerEngineError.alreadyGenerating
                }
            }
            try await waitForChange()
        }
        try Task.checkCancellation()
        operationInProgress = true
    }

    private func releaseTurn() {
        operationInProgress = false
        resumeWaiters()
    }

    private func waitForChange(cancellable: Bool = true) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancellable && Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            if cancellable { Task { await self.cancelWaiter(id) } }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func resumeWaiters(throwing error: (any Error)? = nil) {
        let ready = waiters
        waiters.removeAll()
        for waiter in ready.values {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }

    private func request(
        _ request: WorkerRequest, expecting: ReplyType, loading model: ModelRef? = nil
    ) async throws -> WorkerReply {
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        guard !closing, let outgoing else { throw WorkerEngineError.closed }
        let frame = try FrameCodec.encode(request)
        let id = UUID()
        return try await send(frame, to: outgoing, onCancel: {
            Task { await self.abandonRequest(id) }
        }) { write, continuation in
            pending = Pending(expected: expecting, receiver: .caller(id, continuation), write: write)
            if let model { dispatchedModel = model }
            watchReply(expecting)
        }
    }

    private func send<Value: Sendable>(
        _ frame: [UInt8], to outgoing: WorkerInput, onCancel: @Sendable () -> Void,
        register: (WorkerInput.Write, CheckedContinuation<Value, any Error>) -> Void
    ) async throws -> Value {
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard let write = outgoing.enqueue(frame) else {
                        continuation.resume(throwing: WriteRejected())
                        return
                    }
                    register(write, continuation)
                }
            } onCancel: {
                onCancel()
            }
        } catch is WriteRejected {
            try await waitForRejectedWrite()
        }
    }

    private func waitForRejectedWrite() async throws -> Never {
        // The stdout reader can latch a fatal frame before this actor has received the batch.
        while terminalError == nil, process != nil, !closing {
            do { try await waitForChange() } catch { try Task.checkCancellation() }
        }
        try await refuseReleasedModel()
        throw terminalError ?? WorkerEngineError.closed
    }

    private func abandonRequest(_ id: UUID) {
        guard case .caller(let caller, let continuation) = pending?.receiver, caller == id else { return }
        // Keep the request's place in the protocol until its reply is consumed.
        pending?.receiver = .abandoned
        continuation.resume(throwing: CancellationError())
    }

    private func completeRequest(_ result: Result<WorkerReply, WorkerEngineError>) {
        let type = (try? result.get())?.type ?? .error
        guard let pending, type == .error || type == pending.expected else {
            _ = unexpectedReply(type)
            return
        }
        replyTimer?.cancel()
        replyTimer = nil
        self.pending = nil
        if case .success(.loaded(let info)) = result {
            releaseNotice = nil
            loadedEmbedding = info.embedding
            loadedImageFamily = ImageModelFamily(rawValue: info.family)
        } else if case .success(.unloaded) = result {
            dispatchedModel = nil
            loadedEmbedding = nil
            loadedImageFamily = nil
        }
        switch pending.receiver {
        case .startup:
            switch result {
            case .success(.hello(let hello)): startupHello = hello
            case .success(let reply): _ = unexpectedReply(reply.type)
            case .failure(let error): fail(error)
            }
        case .caller(_, let continuation):
            continuation.resume(with: result)
        case .abandoned:
            if case .success(.loaded) = result, !closing, let outgoing {
                guard let frame = try? FrameCodec.encode(WorkerRequest(type: .unload)) else {
                    fail(.protocolViolation("could not send unload after a canceled load"))
                    return
                }
                if outgoing.enqueue(frame) != nil {
                    self.pending = Pending(expected: .unloaded, receiver: .loadCleanup)
                    watchReply(.unloaded)
                    return
                }
            }
        case .loadCleanup:
            if case .failure(let error) = result { fail(error) }
        }
        resumeWaiters()
    }

    private func unexpectedReply(_ type: ReplyType) -> WorkerEngineError {
        let error = WorkerEngineError.protocolViolation("unexpected \(type.rawValue) reply")
        fail(error)
        return error
    }

    nonisolated public func generate(
        _ ids: [UInt32], _ params: GenerateParams
    ) -> AsyncThrowingStream<TokenEvent, any Error> {
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        let (stream, continuation) = AsyncThrowingStream<TokenEvent, any Error>.makeStream()
        let request = WorkerGeneration(number: number, promptCount: ids.count, continuation: continuation)
        let consumer = request.consumer
        preparing.withLock { $0.append(request) }
        let task = Task { await self.beginGeneration(request, ids: ids, params: params) }
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination {
                consumer.terminate()
                Task { await self.cancelGeneration(number: number) }
            }
            task.cancel()
        }
        return stream
    }

    public func forecast(_ params: ForecastParams) async throws -> ForecastResult {
        try await acquireTurn()
        defer { releaseTurn() }
        let hello = try await readyForInference()
        guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
        try hello.requireForecast()
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        let id = "r\(number)"
        let frame = try FrameCodec.encode(WorkerRequest(
            type: .forecast, id: id, series: params.series, horizon: params.horizon
        ))
        return try await send(frame, to: outgoing, onCancel: {
            Task { await self.cancelForecast(number: number) }
        }) { write, continuation in
            inferenceWrite = write
            activeForecast = WorkerForecast(
                number: number, seriesCount: params.series.count, horizon: params.horizon,
                receiver: .caller(continuation)
            )
        }
    }

    public func generateImage(_ params: ImageGenerationParams) async throws -> ImageGenerationResult {
        try await acquireTurn()
        defer { releaseTurn() }
        let hello = try await readyForInference()
        guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
        try hello.requireImageGeneration()
        guard loadedImageFamily != nil else {
            throw ImageGenerationError.invalid("The loaded model does not support image generation.", param: "model")
        }
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        let frame = try FrameCodec.encode(WorkerImageRequest(id: "r\(number)", params: params))
        return try await send(frame, to: outgoing, onCancel: {
            Task { await self.cancelImage(number: number) }
        }) { write, continuation in
            inferenceWrite = write
            activeImage = WorkerImage(number: number, params: params, continuation: continuation)
        }
    }

    private func requireTextModel() throws {
        if loadedImageFamily != nil {
            throw ImageGenerationError.invalid("Use image generation with the loaded model.", param: "model")
        }
    }

    public func embed(_ params: EmbeddingParams) async throws -> EmbeddingResult {
        try EmbeddingLimits.validateInputs(params.inputs)
        try await acquireTurn()
        defer { releaseTurn() }
        let hello = try await readyForInference()
        guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
        try hello.requireEmbedding()
        guard let loadedEmbedding else {
            throw EmbeddingError("The loaded model does not support embeddings.", param: "model")
        }
        guard params.maxTokens > 0 else {
            throw EmbeddingError("max_tokens must be positive.", param: nil)
        }
        let width = try loadedEmbedding.width(for: params.dimensions)
        let maxPromptTokens = min(params.maxTokens, EmbeddingLimits.promptTokens) * params.inputs.count
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        let frame = try FrameCodec.encode(WorkerEmbeddingRequest(id: "r\(number)", params: params))
        return try await send(frame, to: outgoing, onCancel: {
            Task { await self.cancelEmbedding(number: number) }
        }) { write, continuation in
            inferenceWrite = write
            activeEmbedding = WorkerEmbedding(
                number: number, inputCount: params.inputs.count, dimensions: width,
                maxPromptTokens: min(EmbeddingLimits.promptTokens, maxPromptTokens),
                continuation: continuation
            )
        }
    }

    public func transcribe(_ params: TranscribeParams) async throws -> TranscriptResult {
        let reply = try await runAudio(
            WorkerRequest(type: .transcribe, audio: params.audio, language: params.language),
            expecting: .transcript, feature: .transcribe
        )
        guard case .transcript(_, let result) = reply else { throw unexpectedReply(reply.type) }
        return result
    }

    public func speak(_ params: SpeakParams) async throws -> SpeechResult {
        let reply = try await runAudio(
            WorkerRequest(
                type: .speak, text: params.text, out: params.out, speaker: params.speaker,
                language: params.language, instruct: params.instruct, refAudio: params.refAudio,
                refText: params.refText, xVectorOnly: params.xVectorOnly, seed: params.seed, greedy: params.greedy
            ), expecting: .speechResult, feature: .speech
        )
        guard case .speechResult(_, let result) = reply else { throw unexpectedReply(reply.type) }
        return result
    }

    private func runAudio(_ request: WorkerRequest, expecting expected: ReplyType, feature: AudioFeature)
        async throws -> WorkerReply
    {
        try await acquireTurn()
        defer { releaseTurn() }
        let hello = try await readyForInference()
        guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
        try hello.requireAudio(feature)
        let reportsStart = hello.features.contains("audio_start")
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        var request = request
        request.id = "r\(number)"
        request.notifyStart = reportsStart ? true : nil
        let frame = try FrameCodec.encode(request)
        do {
            let reply: WorkerReply = try await send(frame, to: outgoing, onCancel: {
                Task { await self.cancelAudio(number: number) }
            }) { write, continuation in
                inferenceWrite = write
                activeAudio = WorkerAudio(number: number, expected: expected, reportsStart: reportsStart,
                                          continuation: continuation)
            }
            try Task.checkCancellation()
            return reply
        } catch {
            // A protocol failure does not tell the caller when the worker stopped using its WAV files.
            if let terminalError {
                while case .waiting = exitingWorker { try? await waitForChange(cancellable: false) }
                if case .timedOut = exitingWorker, let process {
                    process.terminate(immediately: true)
                    throw AudioWorkerExitUnconfirmed(exit: process.task, description: terminalError.description)
                }
            }
            throw error
        }
    }

    /// Cancel active work or a submitted generation waiting to start.
    public func cancel() {
        if let active = activeImage {
            cancelImage(number: active.number)
            return
        }
        if let active = activeAudio {
            cancelAudio(number: active.number)
            return
        }
        if let active = activeEmbedding {
            cancelEmbedding(number: active.number)
            return
        }
        if let active = activeForecast {
            cancelForecast(number: active.number)
            return
        }
        if let active = generation {
            cancelGeneration(number: active.number)
            return
        }
        let request = preparing.withLock { requests -> WorkerGeneration? in
            guard let index = requests.firstIndex(where: { !$0.consumer.isTerminated }) else { return nil }
            return requests.remove(at: index)
        }
        request?.finishBeforeSending()
    }

    private func beginGeneration(_ request: WorkerGeneration, ids: [UInt32], params: GenerateParams) async {
        guard preparing.withLock({ $0.contains { $0.number == request.number } }) else { return }
        do {
            try await acquireTurn(forGeneration: true)
            defer { releaseTurn() }
            let hello = try await readyForInference()
            guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
            try requireTextModel()
            if params.image != nil { try hello.requireImage() }
            let frame = try FrameCodec.encode(WorkerRequest(
                type: .generate, id: request.id, tokens: ids, maxNew: params.maxNew, stopIDs: params.stopIDs,
                image: params.image
            ))
            guard removePreparing(request.number) != nil else { return }
            guard let write = outgoing.enqueue(frame) else {
                do { try await waitForRejectedWrite() } catch { request.continuation.finish(throwing: error) }
                return
            }
            inferenceWrite = write
            generation = request
        } catch {
            removePreparing(request.number)?.continuation.finish(throwing: error)
        }
    }

    private func removePreparing(_ number: UInt64) -> WorkerGeneration? {
        preparing.withLock { requests in
            guard let index = requests.firstIndex(where: { $0.number == number }) else { return nil }
            return requests.remove(at: index)
        }
    }

    private func readyForInference() async throws -> WorkerHello {
        try await refuseReleasedModel()
        let hello: WorkerHello
        do {
            hello = try await start()
        } catch {
            try Task.checkCancellation()
            try await refuseReleasedModel()
            throw error
        }
        try Task.checkCancellation()
        try await refuseReleasedModel()
        return hello
    }

    private func refuseReleasedModel() async throws {
        while releaseUpdate != nil || exitNoticeInProgress != nil || drainingFailedBatch {
            try await waitForChange()
        }
        if failedWhileIdle, let terminalError { try await waitForWorkerExit(after: terminalError) }
        if let releaseNotice { throw EngineModelReleased(releaseNotice) }
    }

    private func cancelGeneration(number: UInt64) {
        guard !closing, outgoing != nil,
              var active = generation, active.number == number, !active.cancelSent else { return }
        active.cancelSent = true
        generation = active
        sendCancel(id: active.id)
        watchCancellation()
    }

    private func watchCancellation() {
        guard releasedRequestID == nil else { return }
        cancellationTimer?.cancel()
        let timeout = cancellationTimeoutOverride ?? .seconds(loadedOnSimulator ? 7_200 : 30)
        logger.debug("Waiting up to \(timeout) for worker cancellation.")
        cancellationTimer = watchdog(after: timeout, error: .cancellationTimedOut(timeout))
    }

    private func sendCancel(id: String) {
        if let frame = try? FrameCodec.encode(WorkerRequest(type: .cancel, id: id)) {
            outgoing?.enqueue(frame)
        }
    }

    private func emitToken(_ token: UInt32, to active: WorkerGeneration) {
        if !active.receivedToken {
            generation?.receivedToken = true
            // The worker can ignore a cancel it reads before starting this request.
            if active.cancelSent, !closing {
                sendCancel(id: active.id)
                watchCancellation()
            }
        }
        active.continuation.yield(.token(token))
    }

    private func cancelForecast(number: UInt64) {
        guard var active = activeForecast, active.number == number else { return }
        if case .caller(let continuation) = active.receiver {
            active.receiver = .canceled
            continuation.resume(throwing: CancellationError())
        }
        if !active.cancelSent, !closing, outgoing != nil {
            active.cancelSent = true
            activeForecast = active
            sendCancel(id: active.id)
            watchCancellation()
        } else {
            activeForecast = active
        }
    }

    private func finishGeneration() {
        inferenceWrite = nil
        generation = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        resumeWaiters()
    }

    private func finishForecast() {
        inferenceWrite = nil
        activeForecast = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        resumeWaiters()
    }

    private func cancelEmbedding(number: UInt64) {
        guard !closing, outgoing != nil, let active = activeEmbedding,
              active.number == number, !active.cancelSent else { return }
        activeEmbedding?.cancelSent = true
        sendCancel(id: active.id)
        watchCancellation()
    }

    private func finishEmbedding(_ result: Result<EmbeddingResult, any Error>) {
        inferenceWrite = nil
        let active = activeEmbedding
        activeEmbedding = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        active?.continuation.resume(with: result)
        resumeWaiters()
    }

    private func cancelAudio(number: UInt64) {
        guard !closing, outgoing != nil, let active = activeAudio,
              active.number == number, !active.cancelSent else { return }
        activeAudio?.cancelSent = true
        sendCancel(id: active.id)
        watchCancellation()
    }

    private func finishAudio(_ result: Result<WorkerReply, any Error>) {
        inferenceWrite = nil
        let active = activeAudio
        activeAudio = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        active?.continuation.resume(with: result)
        resumeWaiters()
    }

    private func cancelImage(number: UInt64) {
        guard !closing, outgoing != nil, let active = activeImage,
              active.number == number, !active.cancelSent else { return }
        activeImage?.cancelSent = true
        sendCancel(id: active.id)
        watchCancellation()
    }

    private func finishImage(_ result: Result<ImageGenerationResult, any Error>) {
        inferenceWrite = nil
        let active = activeImage
        activeImage = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        active?.continuation.resume(with: result)
        resumeWaiters()
    }

    private func finishImageError(_ error: WorkerEngineError, active: WorkerImage) {
        switch error {
        case .worker(kind: "cancel", _, _) where active.cancelSent || closing:
            finishImage(.failure(CancellationError()))
        case .replyTooLarge(let message) where active.started:
            finishImage(.failure(ImageGenerationError.outputTooLarge(message)))
        case .worker(kind: "image", let message, let param?):
            let publicFields: Set<String> = ["model", "prompt", "negative_prompt", "size", "steps", "guidance", "seed", "n"]
            guard publicFields.contains(param) else {
                fail(.protocolViolation("image error has an invalid param"))
                return
            }
            finishImage(.failure(ImageGenerationError.invalid(message, param: param)))
        case .worker(kind: "image", _, nil):
            fail(.protocolViolation("image error is missing param"))
        default:
            finishImage(.failure(error))
        }
    }

    private func receiveAudio(_ reply: WorkerReply, id: String) {
        guard let active = activeAudio, active.id == id, active.expected == reply.type,
              releasedRequestID == nil, !active.reportsStart || active.started else {
            fail(.protocolViolation("unexpected \(reply.type.rawValue) or unknown audio id"))
            return
        }
        finishAudio(active.cancelSent ? .failure(CancellationError()) : .success(reply))
    }

    private func receive(_ frame: IncomingFrame, from workerProcess: UInt64) async {
        guard terminalError == nil else { return }
        switch frame {
        case .reply(.released(let reason)):
            guard (pending == nil || pending?.expected == .unloaded),
                  generation?.receivedToken != true, activeEmbedding?.started != true,
                  activeAudio?.started != true, activeImage?.started != true, releasedRequestID == nil else {
                fail(.protocolViolation("unexpected released reply"))
                return
            }
            releasedRequestID = activeImage?.id ?? generation?.id ?? activeForecast?.id ?? activeEmbedding?.id ?? activeAudio?.id
            loadedEmbedding = nil
            loadedImageFamily = nil
            let notice = EngineNotice.released(reason, workerProcess: workerProcess)
            releaseNotice = notice
            if releasedRequestID != nil {
                cancellationTimer?.cancel()
                cancellationTimer = nil
                let timeout = controlReplyTimeout
                releasedRequestTimer = watchdog(after: timeout, error: .releaseAcknowledgmentTimedOut(timeout))
            }
            notifyRelease(notice, from: workerProcess)
        case .reply(.status(let detail)):
            guard pending?.expected == .loaded else {
                fail(.protocolViolation("unexpected status reply"))
                return
            }
            await noticeHandler?(.status(detail))
        case .token(let number, let token):
            guard let active = generation, active.number == number else {
                fail(.protocolViolation("token has an unknown generation id"))
                return
            }
            guard releasedRequestID == nil else {
                fail(.protocolViolation("token after released reply"))
                return
            }
            emitToken(token, to: active)
        case .reply(.token(let id, let token)):
            guard let active = generation, active.id == id else {
                fail(.protocolViolation("token has an unknown generation id"))
                return
            }
            guard releasedRequestID == nil else {
                fail(.protocolViolation("token after released reply"))
                return
            }
            emitToken(token, to: active)
        case .reply(.done(let id, let done)):
            guard let active = generation, active.id == id else {
                fail(.protocolViolation("done has an unknown generation id"))
                return
            }
            guard releasedRequestID == nil else {
                fail(.protocolViolation("done after released reply"))
                return
            }
            finishGeneration()
            active.continuation.yield(.done(done))
            active.continuation.finish()
        case .reply(.forecastResult(let id, let result)):
            guard let active = activeForecast, active.id == id else {
                fail(.protocolViolation("forecast_result has an unknown forecast id"))
                return
            }
            guard releasedRequestID == nil else {
                fail(.protocolViolation("forecast_result after released reply"))
                return
            }
            guard result.quantiles.count == active.seriesCount,
                  result.mean.allSatisfy({ $0.count == active.horizon }) else {
                fail(.protocolViolation("forecast_result does not match requested series or horizon"))
                return
            }
            finishForecast()
            if case .caller(let continuation) = active.receiver {
                continuation.resume(returning: result)
            }
        case .reply(.audioStart(let id)):
            guard let active = activeAudio, active.id == id, active.reportsStart, !active.started,
                  releasedRequestID == nil else {
                fail(.protocolViolation("unexpected audio_start or unknown audio id"))
                return
            }
            activeAudio?.started = true
        case .reply(.transcript(let id, let result)):
            receiveAudio(.transcript(id: id, result), id: id)
        case .reply(.speechResult(let id, let result)):
            receiveAudio(.speechResult(id: id, result), id: id)
        case .reply(.embedStart(let id)):
            guard let active = activeEmbedding, active.id == id, !active.started, releasedRequestID == nil else {
                fail(.protocolViolation("unexpected embed_start or unknown embedding id"))
                return
            }
            activeEmbedding?.started = true
        case .reply(.embedResult(let reply)):
            guard let active = activeEmbedding, active.id == reply.id, active.started, releasedRequestID == nil else {
                fail(.protocolViolation("unexpected embed_result or unknown embedding id"))
                return
            }
            do {
                finishEmbedding(.success(try reply.result(for: active)))
            } catch let error as WorkerEngineError {
                fail(error)
            } catch {
                fail(.protocolViolation("invalid embed_result"))
            }
        case .reply(.imageProgress(let progress)):
            guard activeImage?.id == progress.id, releasedRequestID == nil else {
                fail(.protocolViolation("unexpected image_progress or unknown image id"))
                return
            }
            do { try activeImage?.receive(progress) } catch let error as WorkerEngineError {
                fail(error)
            } catch {
                fail(.protocolViolation("invalid image_progress"))
            }
        case .reply(.imageResult(let reply)):
            guard let active = activeImage, active.id == reply.id, active.started, releasedRequestID == nil else {
                fail(.protocolViolation("unexpected image_result or unknown image id"))
                return
            }
            do {
                // The worker's result is terminal even when a cancel was sent while it was being written.
                let result = try reply.result(for: active.params)
                if active.cancelSent { logger.info("Worker delivered a committed image after cancellation.") }
                finishImage(.success(result))
            } catch let error as WorkerEngineError {
                fail(error)
            } catch {
                fail(.protocolViolation("invalid image_result"))
            }
        case .reply(.error(let id?, let error)):
            let requestError: any Error
            if releasedRequestID == id, let releaseNotice {
                releasedRequestTimer?.cancel()
                releasedRequestTimer = nil
                await releaseUpdate?.value
                guard terminalError == nil else { return }
                requestError = EngineModelReleased(releaseNotice)
            } else {
                requestError = error
            }
            if let active = generation, active.id == id {
                releasedRequestID = nil
                finishGeneration()
                active.continuation.finish(throwing: requestError)
            } else if let active = activeForecast, active.id == id {
                releasedRequestID = nil
                finishForecast()
                if case .caller(let continuation) = active.receiver {
                    if requestError is EngineModelReleased {
                        continuation.resume(throwing: requestError)
                    } else if case .worker(kind: "cancel", _, _) = error {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: requestError)
                    }
                }
            } else if let active = activeEmbedding, active.id == id {
                releasedRequestID = nil
                finishEmbeddingError(error, release: requestError as? EngineModelReleased, cancelSent: active.cancelSent)
            } else if let active = activeImage, active.id == id {
                releasedRequestID = nil
                if let release = requestError as? EngineModelReleased {
                    finishImage(.failure(release))
                } else {
                    finishImageError(error, active: active)
                }
            } else if let active = activeAudio, active.id == id {
                releasedRequestID = nil
                if active.cancelSent {
                    finishAudio(.failure(CancellationError()))
                } else if requestError is EngineModelReleased {
                    finishAudio(.failure(requestError))
                } else if case .worker(let kind, let message, _) = error {
                    if kind == "cancel" {
                        finishAudio(.failure(CancellationError()))
                    } else if let kind = AudioRequestError.Kind(rawValue: kind) {
                        finishAudio(.failure(AudioRequestError(kind: kind, message: message)))
                    } else {
                        finishAudio(.failure(error))
                    }
                } else {
                    finishAudio(.failure(error))
                }
            } else {
                fail(.protocolViolation("error has an unknown request id"))
                return
            }
        case .reply(.error(nil, let error)):
            completeRequest(.failure(error))
        case .reply(let reply):
            completeRequest(.success(reply))
        }
    }

    private func notifyRelease(_ notice: EngineNotice, from workerProcess: UInt64) {
        let handler = noticeHandler
        let previousUpdate = releaseUpdate
        releaseUpdateNumber += 1
        let update = releaseUpdateNumber
        releaseUpdate = Task { [weak self] in
            await previousUpdate?.value
            await handler?(notice)
            await self?.releaseUpdated(update, from: workerProcess)
        }
    }

    private func releaseUpdated(_ update: UInt64, from workerProcess: UInt64) {
        guard workerProcessNumber == workerProcess, releaseUpdateNumber == update else { return }
        releaseUpdate = nil
        resumeWaiters()
    }

    private func finishEmbeddingError(_ error: WorkerEngineError, release: EngineModelReleased?, cancelSent: Bool) {
        if case .worker(kind: "embed", _, let param) = error, param?.isEmpty != false {
            fail(.protocolViolation("embed error is missing param"))
            return
        }
        if let release {
            finishEmbedding(.failure(release))
            return
        }
        switch error {
        case .worker(kind: "cancel", _, _) where cancelSent || closing:
            finishEmbedding(.failure(CancellationError()))
        case .replyTooLarge(let message):
            finishEmbedding(.failure(EmbeddingReplyTooLarge(message)))
        case .worker(kind: "embed", let message, let param?):
            let publicParam: String? = switch param {
            case "inputs": "input"
            case "model", "dimensions", "truncate": param
            default: nil
            }
            finishEmbedding(.failure(EmbeddingError(message, param: publicParam)))
        default:
            finishEmbedding(.failure(error))
        }
    }

    public func shutdown() async {
        if !closing {
            closing = true
            replyTimer?.cancel()
            replyTimer = nil
            releasedRequestTimer?.cancel()
            releasedRequestTimer = nil
            cancellationTimer?.cancel()
            cancellationTimer = nil
            if let active = generation, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeForecast, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeEmbedding, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeAudio, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeImage, !active.cancelSent { sendCancel(id: active.id) }
            if let frame = try? FrameCodec.encode(WorkerRequest(type: .exit)) { outgoing?.enqueue(frame) }
            process?.closeInput()
            watchExit()
        }
        await process?.task.value
    }

    public func forceShutdown() async -> Bool {
        closing = true
        process?.terminate(immediately: true)
        fail(.closed)

        let timeout = min(shutdownTimeout, .seconds(5))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while process != nil, clock.now < deadline {
            do {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(50))))
            } catch {
                return hasConfirmedExit
            }
        }
        if process != nil { logger.warning("Worker exit was not confirmed within \(timeout) of forced shutdown.") }
        return hasConfirmedExit
    }

    private func launch() throws {
        let resolved = try configuration ?? WorkerConfiguration.resolve()
        resolvedStartupTimeout = startupTimeout ?? resolved.startupTimeout
        let hello = try FrameCodec.encode(WorkerRequest(type: .hello, proto: 1))
        startupHello = nil
        loadedOnSimulator = false
        loadedEmbedding = nil
        loadedImageFamily = nil
        stdoutDrained = false
        stderrLines.removeAll()
        issue = nil
        failedWhileIdle = false
        pending = Pending(expected: .hello, receiver: .startup)
        guard processGroup.beginLaunch() else { throw WorkerEngineError.closed }
        workerProcessNumber += 1
        let workerProcess = workerProcessNumber
        exitNoticeInProgress = nil
        process = WorkerProcess(target: resolved.target, isolateProcessGroup: isolateProcessGroup, processGroup: processGroup) {
            [weak self] event in
            await self?.receive(event, from: workerProcess)
        }
        outgoing?.enqueue(hello)
        watchReply(.hello)
    }

    private func watchReply(_ expected: ReplyType) {
        switch expected {
        case .hello:
            replyTimer = watchdog(after: resolvedStartupTimeout, error: .helloTimedOut(resolvedStartupTimeout))
        case .unloaded:
            replyTimer = watchdog(after: controlReplyTimeout, error: .unloadTimedOut(controlReplyTimeout))
        default:
            break
        }
    }

    private func watchExit() {
        guard process != nil, terminalError == nil, shutdownTimer == nil else { return }
        shutdownTimer = watchdog(after: shutdownTimeout, error: .shutdownTimedOut(shutdownTimeout))
    }

    private func watchdog(after timeout: Duration, error: WorkerEngineError) -> Task<Void, Never> {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        return Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            await self?.watchdogExpired(error)
        }
    }

    private func watchdogExpired(_ error: WorkerEngineError) {
        guard !Task.isCancelled, terminalError == nil else { return }
        switch error {
        case .shutdownTimedOut, .unloadTimedOut, .releaseAcknowledgmentTimedOut: logger.warning("\(error)")
        default: break
        }
        fail(error)
    }

    private func receive(_ event: WorkerProcess.Event, from workerProcess: UInt64) async {
        guard workerProcessNumber == workerProcess else { return }
        switch event {
        case .frames(let frames, let failure):
            drainingFailedBatch = failure != nil
            for frame in frames { await receive(frame, from: workerProcess) }
            drainingFailedBatch = false
            if let failure { fail(failure, discardingWrites: true) }
        case .stderr(let line):
            logger.warning("worker: \(line)")
            stderrLines.append(line)
            if stderrLines.count > 20 { stderrLines.removeFirst() }
        case .stdoutDrained:
            stdoutDrained = true
            process?.closeInput()
            watchExit()
        case .pipeClosed(let detail):
            if issue == nil { issue = detail }
            process?.closeInput()
            watchExit()
        case .protocolError(let error): fail(error, discardingWrites: true)
        case .exited(let result): await processExited(result, from: workerProcess)
        }
    }

    private func processExited(_ result: WorkerProcess.Exit, from workerProcess: UInt64) async {
        if case .reaped(let status) = result { logger.info("Worker exit status: \(status.description).") }
        await releaseUpdate?.value
        guard workerProcessNumber == workerProcess else { return }
        let canReplayEmbedding = activeEmbedding.map { !$0.started && stdoutDrained } ?? true
        let canReplayAudio = activeAudio.map { $0.reportsStart && !$0.started && stdoutDrained } ?? true
        let canReplayImage = activeImage.map { !$0.started && stdoutDrained && releasedRequestID == nil } ?? true
        // An active forecast has not returned a result yet; a completed one is removed immediately.
        let canReportRelease = !closing && (terminalError == nil
            ? (pending == nil || pending?.expected == .unloaded) && generation?.receivedToken != true
                && canReplayEmbedding && canReplayAudio && canReplayImage
            : failedWhileIdle)
        process = nil
        shutdownTimer?.cancel()
        shutdownTimer = nil
        if case .waiting(let timer) = exitingWorker { timer.cancel() }
        if case .unconfirmed(let cause) = result {
            exitingWorker = .unconfirmed
            let error = terminalError ?? .exitUnconfirmed(cause)
            fail(error)
            failPendingRequest(throwing: error)
            finishUnsentInference(throwing: error)
            resumeWaiters()
            return
        }
        dispatchedModel = nil
        exitingWorker = nil
        if let terminalError {
            if pending?.expected == .loaded, case .reaped = result {
                failPendingRequest(throwing: EngineLoadExited(terminalError.description))
            } else {
                failPendingRequest(throwing: terminalError)
            }
            if canReportRelease, case .reaped(let status) = result {
                let notice = EngineNotice.exited(status.code, workerProcess: workerProcess)
                if releaseNotice?.workerProcess != workerProcess { releaseNotice = notice }
                exitNoticeInProgress = workerProcess
                await noticeHandler?(notice)
                if exitNoticeInProgress == workerProcess { exitNoticeInProgress = nil }
            }
            guard workerProcessNumber == workerProcess else { return }
            if let releaseNotice, canReportRelease {
                finishUnsentInference(throwing: EngineModelReleased(releaseNotice))
            } else {
                finishUnsentInference(throwing: terminalError)
            }
            resumeWaiters()
            return
        }
        if activeImage != nil, releasedRequestID != nil {
            fail(.protocolViolation("released image request is missing its terminal error"))
            return
        }
        switch result {
        case .reaped(let status):
            if canReportRelease {
                let notice = EngineNotice.exited(status.code, workerProcess: workerProcess)
                if releaseNotice?.workerProcess != workerProcess { releaseNotice = notice }
                exitNoticeInProgress = workerProcess
                await noticeHandler?(notice)
                if exitNoticeInProgress == workerProcess { exitNoticeInProgress = nil }
                guard workerProcessNumber == workerProcess else { return }
            }
            let error = WorkerEngineError.exited(status: status.description, stderr: stderrLines, detail: issue)
            let reported: (any Error)? = if canReportRelease, let releaseNotice {
                EngineModelReleased(releaseNotice)
            } else if stdoutDrained, pending?.expected == .loaded
                        || (startingImageLoad && pending?.expected == .hello) {
                EngineLoadExited(error.description)
            } else {
                nil
            }
            fail(error, reportAs: reported)
            // fail() may have already run while the exit notice was being delivered.
            resumeWaiters()
        case .notSpawned(let cause): fail(.launchFailed(cause))
        case .unconfirmed: break // Handled before clearing the worker's exit state.
        }
    }

    private func fail(
        _ error: WorkerEngineError, reportAs reported: (any Error)? = nil, discardingWrites: Bool = false
    ) {
        guard terminalError == nil else { return }
        let requestError = reported ?? error
        waitingToReplayUnsentInference = !closing && discardingWrites && inferenceWrite?.mayHaveReachedWorker == false
        failedWhileIdle = !closing && (pending == nil || pending?.expected == .unloaded)
            && (inferenceWrite == nil || waitingToReplayUnsentInference)
        if case .protocolViolation = error { logger.warning("\(error)") }
        terminalError = error
        process?.closeInput(abort: true)
        replyTimer?.cancel()
        replyTimer = nil
        releasedRequestTimer?.cancel()
        releasedRequestTimer = nil
        shutdownTimer?.cancel()
        shutdownTimer = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        // A load dropped by the writer can restart on a replacement once this worker is reaped.
        if !(discardingWrites && pending?.expected == .loaded && pending?.write?.mayHaveReachedWorker == false) {
            failPendingRequest(throwing: requestError)
        }
        if !discardingWrites || !failedWhileIdle {
            let queued = preparing.withLock { requests in
                let queued = requests
                requests.removeAll()
                return queued
            }
            for request in queued { request.continuation.finish(throwing: requestError) }
        }
        if !waitingToReplayUnsentInference { finishInference(throwing: requestError) }
        loadedEmbedding = nil
        loadedImageFamily = nil
        releasedRequestID = nil
        resumeWaiters(throwing: discardingWrites && failedWhileIdle ? nil : requestError)

        if let process {
            let timeout = shutdownTimeout
            exitingWorker = .waiting(Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                await self?.workerExitTimedOut()
            })
            process.terminate(immediately: error.requiresImmediateTermination)
        }
    }

    private func failPendingRequest(throwing error: any Error) {
        if case .caller(_, let continuation) = pending?.receiver { continuation.resume(throwing: error) }
        pending = nil
    }

    private func finishUnsentInference(throwing error: any Error) {
        guard waitingToReplayUnsentInference else { return }
        waitingToReplayUnsentInference = false
        finishInference(throwing: error)
    }

    private func finishInference(throwing error: any Error) {
        inferenceWrite = nil
        generation?.continuation.finish(throwing: error)
        generation = nil
        if case .caller(let continuation) = activeForecast?.receiver {
            continuation.resume(throwing: error)
        }
        activeForecast = nil
        activeEmbedding?.continuation.resume(throwing: error)
        activeEmbedding = nil
        activeAudio?.continuation.resume(throwing: error)
        activeAudio = nil
        activeImage?.continuation.resume(throwing: error)
        activeImage = nil
    }

    private func workerExitTimedOut() {
        guard !Task.isCancelled, case .waiting = exitingWorker, let terminalError else { return }
        exitingWorker = .timedOut
        failPendingRequest(throwing: terminalError)
        finishUnsentInference(throwing: terminalError)
        resumeWaiters(throwing: terminalError)
    }
}
