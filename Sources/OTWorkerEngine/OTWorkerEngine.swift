// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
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
    }

    private enum WorkerExit {
        case waiting(Task<Void, Never>)
        case timedOut
    }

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
    private var outgoing: AsyncStream<[UInt8]>.Continuation? { process?.input }
    private var startupHello: WorkerHello?
    private var resolvedStartupTimeout = WorkerConfiguration.defaultStartupTimeout
    package private(set) var dispatchedModel: ModelRef?
    private var loadedOnSimulator = false
    private var loadedEmbedding: EmbeddingMetadata?
    private var stdoutDrained = false
    private var helloTimer: Task<Void, Never>?
    private var shutdownTimer: Task<Void, Never>?
    private var pending: Pending?
    private var generation: WorkerGeneration?
    private var activeForecast: WorkerForecast?
    private var activeEmbedding: WorkerEmbedding?
    private var activeAudio: WorkerAudio?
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
    private var releaseNoticeInProgress: UInt64?
    private var exitNoticeInProgress: UInt64?
    private var noticeHandler: (@Sendable (EngineNotice) async -> Void)?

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
            if exitNoticeInProgress != nil {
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
        defer { releaseTurn() }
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
        loadedOnSimulator = info.device.simulator
        return LoadInfo(family: info.family, maxSeq: info.maxSeq, seconds: info.seconds,
                        device: info.device, workerProcess: workerProcess, embedding: info.embedding)
    }

    public func encode(_ text: String) async throws -> [UInt32] {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .encode, text: text), expecting: .encoded)
        guard case .encoded(let ids) = reply else { throw unexpectedReply(reply.type) }
        return ids
    }

    public func render(_ messages: [ChatMessage], think: Bool) async throws -> String {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .render, messages: messages, think: think), expecting: .rendered)
        guard case .rendered(let text) = reply else { throw unexpectedReply(reply.type) }
        return text
    }

    public func unload() async throws {
        try await acquireTurn()
        defer { releaseTurn() }
        if let terminalError {
            try await waitForWorkerExit(after: terminalError)
            throw terminalError
        }
        _ = try await start()
        _ = try await request(WorkerRequest(type: .unload), expecting: .unloaded)
        loadedOnSimulator = false
    }

    private func waitForWorkerExit(after error: WorkerEngineError) async throws {
        while let exitingWorker {
            guard case .waiting = exitingWorker else { throw error }
            try await waitForChange()
        }
    }

    private func acquireTurn(forGeneration: Bool = false) async throws {
        while operationInProgress || pending != nil || generation != nil || activeForecast != nil
                || activeEmbedding != nil || activeAudio != nil {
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
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending = Pending(expected: expecting, receiver: .caller(id, continuation))
                if expecting == .hello { watchHello(after: resolvedStartupTimeout) }
                let sent = outgoing.yield(frame)
                if let model, case .enqueued = sent { dispatchedModel = model }
            }
        } onCancel: {
            Task { await self.abandonRequest(id) }
        }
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
        if pending.expected == .hello {
            helloTimer?.cancel()
            helloTimer = nil
        }
        self.pending = nil
        if case .success(.loaded(let info)) = result {
            releaseNotice = nil
            loadedEmbedding = info.embedding
        } else if case .success(.unloaded) = result {
            dispatchedModel = nil
            loadedEmbedding = nil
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
                self.pending = Pending(expected: .unloaded, receiver: .loadCleanup)
                outgoing.yield(frame)
                return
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
        try await refuseReleasedModel()
        let hello = try await start()
        try Task.checkCancellation()
        try await refuseReleasedModel()
        guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
        try hello.requireForecast()
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        let id = "r\(number)"
        let frame = try FrameCodec.encode(WorkerRequest(
            type: .forecast, id: id, series: params.series, horizon: params.horizon
        ))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                activeForecast = WorkerForecast(
                    number: number, seriesCount: params.series.count, horizon: params.horizon,
                    receiver: .caller(continuation)
                )
                outgoing.yield(frame)
            }
        } onCancel: {
            Task { await self.cancelForecast(number: number) }
        }
    }

    public func embed(_ params: EmbeddingParams) async throws -> EmbeddingResult {
        try EmbeddingLimits.validateInputs(params.inputs)
        try await acquireTurn()
        defer { releaseTurn() }
        try await refuseReleasedModel()
        let hello = try await start()
        try Task.checkCancellation()
        try await refuseReleasedModel()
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
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                activeEmbedding = WorkerEmbedding(
                    number: number, inputCount: params.inputs.count, dimensions: width,
                    maxPromptTokens: min(EmbeddingLimits.promptTokens, maxPromptTokens),
                    continuation: continuation
                )
                outgoing.yield(frame)
            }
        } onCancel: {
            Task { await self.cancelEmbedding(number: number) }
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
        try await refuseReleasedModel()
        let hello = try await start()
        try await refuseReleasedModel()
        try Task.checkCancellation()
        guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
        try hello.requireAudio(feature)
        let reportsStart = hello.features.contains("audio_start")
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        var request = request
        request.id = "r\(number)"
        request.notifyStart = reportsStart ? true : nil
        let frame = try FrameCodec.encode(request)
        do {
            let reply: WorkerReply = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    activeAudio = WorkerAudio(number: number, expected: expected, reportsStart: reportsStart,
                                              continuation: continuation)
                    outgoing.yield(frame)
                }
            } onCancel: {
                Task { await self.cancelAudio(number: number) }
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
            try await refuseReleasedModel()
            let hello = try await start()
            try Task.checkCancellation()
            try await refuseReleasedModel()
            guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
            if params.image != nil { try hello.requireImage() }
            let frame = try FrameCodec.encode(WorkerRequest(
                type: .generate, id: request.id, tokens: ids, maxNew: params.maxNew, stopIDs: params.stopIDs,
                image: params.image
            ))
            guard removePreparing(request.number) != nil else { return }
            generation = request
            outgoing.yield(frame)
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

    private func refuseReleasedModel() async throws {
        while releaseNoticeInProgress != nil || exitNoticeInProgress != nil { try await waitForChange() }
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
        cancellationTimer?.cancel()
        let timeout = cancellationTimeoutOverride ?? .seconds(loadedOnSimulator ? 7_200 : 30)
        logger.debug("Waiting up to \(timeout) for worker cancellation.")
        cancellationTimer = watchdog(after: timeout, error: .cancellationTimedOut(timeout))
    }

    private func sendCancel(id: String) {
        if let frame = try? FrameCodec.encode(WorkerRequest(type: .cancel, id: id)) {
            outgoing?.yield(frame)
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
        generation = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        resumeWaiters()
    }

    private func finishForecast() {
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
        let active = activeAudio
        activeAudio = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        active?.continuation.resume(with: result)
        resumeWaiters()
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
                  activeAudio?.started != true, releasedRequestID == nil else {
                fail(.protocolViolation("unexpected released reply"))
                return
            }
            releasedRequestID = generation?.id ?? activeForecast?.id ?? activeEmbedding?.id ?? activeAudio?.id
            loadedEmbedding = nil
            let notice = EngineNotice.released(reason, workerProcess: workerProcess)
            releaseNotice = notice
            releaseNoticeInProgress = workerProcess
            await noticeHandler?(notice)
            if releaseNoticeInProgress == workerProcess { releaseNoticeInProgress = nil }
            guard workerProcessNumber == workerProcess else { return }
            resumeWaiters()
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
        case .reply(.error(let id?, let error)):
            let requestError: any Error = if releasedRequestID == id, let releaseNotice {
                EngineModelReleased(releaseNotice)
            } else {
                error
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
            helloTimer?.cancel()
            helloTimer = nil
            cancellationTimer?.cancel()
            cancellationTimer = nil
            if let active = generation, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeForecast, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeEmbedding, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeAudio, !active.cancelSent { sendCancel(id: active.id) }
            if let frame = try? FrameCodec.encode(WorkerRequest(type: .exit)) { outgoing?.yield(frame) }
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
                return process == nil
            }
        }
        if process != nil { logger.warning("Worker exit was not confirmed within \(timeout) of forced shutdown.") }
        return process == nil
    }

    private func launch() throws {
        let resolved = try configuration ?? WorkerConfiguration.resolve()
        resolvedStartupTimeout = startupTimeout ?? resolved.startupTimeout
        let hello = try FrameCodec.encode(WorkerRequest(type: .hello, proto: 1))
        startupHello = nil
        loadedOnSimulator = false
        loadedEmbedding = nil
        stdoutDrained = false
        stderrLines.removeAll()
        issue = nil
        failedWhileIdle = false
        pending = Pending(expected: .hello, receiver: .startup)
        guard processGroup.beginLaunch() else { throw WorkerEngineError.closed }
        workerProcessNumber += 1
        let workerProcess = workerProcessNumber
        releaseNoticeInProgress = nil
        exitNoticeInProgress = nil
        process = WorkerProcess(target: resolved.target, isolateProcessGroup: isolateProcessGroup, processGroup: processGroup) {
            [weak self] event in
            await self?.receive(event, from: workerProcess)
        }
        outgoing?.yield(hello)
        watchHello(after: resolvedStartupTimeout)
    }

    private func watchHello(after timeout: Duration) {
        helloTimer = watchdog(after: timeout, error: .helloTimedOut(timeout))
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
        if case .shutdownTimedOut = error { logger.warning("\(error)") }
        fail(error)
    }

    private func receive(_ event: WorkerProcess.Event, from workerProcess: UInt64) async {
        guard workerProcessNumber == workerProcess else { return }
        switch event {
        case .frame(let frame): await receive(frame, from: workerProcess)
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
        case .protocolError(let error): fail(error)
        case .exited(let result): await processExited(result, from: workerProcess)
        }
    }

    private func processExited(_ result: Result<WorkerProcess.ExitStatus, any Error>, from workerProcess: UInt64) async {
        if case .success(let status) = result { logger.info("Worker exit status: \(status.description).") }
        let canReplayEmbedding = activeEmbedding.map { !$0.started && stdoutDrained } ?? true
        let canReplayAudio = activeAudio.map { $0.reportsStart && !$0.started && stdoutDrained } ?? true
        // An active forecast has not returned a result yet; a completed one is removed immediately.
        let canReportRelease = !closing && (terminalError == nil
            ? (pending == nil || pending?.expected == .unloaded) && generation?.receivedToken != true
                && canReplayEmbedding && canReplayAudio
            : failedWhileIdle)
        process = nil
        dispatchedModel = nil
        shutdownTimer?.cancel()
        shutdownTimer = nil
        if case .waiting(let timer) = exitingWorker { timer.cancel() }
        exitingWorker = nil
        if terminalError != nil {
            if canReportRelease, case .success(let status) = result {
                await noticeHandler?(.exited(status.code, workerProcess: workerProcess))
            }
            guard workerProcessNumber == workerProcess else { return }
            resumeWaiters()
            return
        }
        switch result {
        case .success(let status):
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
            } else if pending?.expected == .loaded {
                EngineLoadExited(error.description)
            } else {
                nil
            }
            fail(error, reportAs: reported)
            // fail() may have already run while the exit notice was being delivered.
            resumeWaiters()
        case .failure(let cause): fail(.launchFailed(String(describing: cause)))
        }
    }

    private func fail(_ error: WorkerEngineError, reportAs reported: (any Error)? = nil) {
        guard terminalError == nil else { return }
        let requestError = reported ?? error
        failedWhileIdle = !closing && (pending == nil || pending?.expected == .unloaded)
            && generation == nil && activeForecast == nil && activeEmbedding == nil && activeAudio == nil
        if case .protocolViolation = error { logger.warning("\(error)") }
        terminalError = error
        process?.closeInput()
        helloTimer?.cancel()
        helloTimer = nil
        shutdownTimer?.cancel()
        shutdownTimer = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        if case .caller(_, let continuation) = pending?.receiver { continuation.resume(throwing: requestError) }
        pending = nil
        let queued = preparing.withLock { requests in
            let queued = requests
            requests.removeAll()
            return queued
        }
        for request in queued { request.continuation.finish(throwing: requestError) }
        generation?.continuation.finish(throwing: requestError)
        generation = nil
        if case .caller(let continuation) = activeForecast?.receiver {
            continuation.resume(throwing: requestError)
        }
        activeForecast = nil
        activeEmbedding?.continuation.resume(throwing: requestError)
        activeEmbedding = nil
        activeAudio?.continuation.resume(throwing: requestError)
        activeAudio = nil
        loadedEmbedding = nil
        releasedRequestID = nil
        resumeWaiters(throwing: requestError)

        if let process {
            let timeout = shutdownTimeout
            exitingWorker = .waiting(Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                await self?.workerExitTimedOut()
            })
            process.terminate(immediately: error.isCancellationTimeout)
        }
    }

    private func workerExitTimedOut() {
        guard !Task.isCancelled, case .waiting = exitingWorker, let terminalError else { return }
        exitingWorker = .timedOut
        resumeWaiters(throwing: terminalError)
    }
}
