// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Foundation
import Logging
import OTEngine
import Synchronization

public actor OTWorkerEngine: Engine {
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
    private let processGroup = WorkerProcessGroup()

    private var process: WorkerProcess?
    private var exitingWorker: WorkerExit?
    private var outgoing: AsyncStream<[UInt8]>.Continuation? { process?.input }
    private var startupHello: WorkerHello?
    private var resolvedStartupTimeout = WorkerConfiguration.defaultStartupTimeout
    private var loadedOnSimulator = false
    private var helloTimer: Task<Void, Never>?
    private var shutdownTimer: Task<Void, Never>?
    private var pending: Pending?
    private var generation: WorkerGeneration?
    private var activeForecast: WorkerForecast?
    private var cancellationTimer: Task<Void, Never>?
    private var operationInProgress = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var stderrLines = [String]()
    private var issue: String?
    private var terminalError: WorkerEngineError?
    private var closing = false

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
        processGroup.killGroup()
    }

    @discardableResult
    public func start() async throws -> WorkerHello {
        while true {
            try Task.checkCancellation()
            if let terminalError { throw terminalError }
            guard !closing else { throw WorkerEngineError.closed }
            if process == nil { try launch() }
            if let startupHello, outgoing != nil { return startupHello }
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
        if options.requiresImage { try hello.requireImage() }
        if options.requiresForecast { try hello.requireForecast() }
        let reply = try await request(WorkerRequest(
            type: .load, dir: model.exportDir, maxSeq: options.maxSeq, trace: options.trace,
            traceMB: options.traceMB, deviceID: options.deviceID, kernels: options.kernels
        ), expecting: .loaded)
        guard case .loaded(let info) = reply else { throw unexpectedReply(reply.type) }
        loadedOnSimulator = info.device.simulator
        return info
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
            return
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
        while operationInProgress || pending != nil || generation != nil || activeForecast != nil {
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

    private func waitForChange() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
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

    private func request(_ request: WorkerRequest, expecting: ReplyType) async throws -> WorkerReply {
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
                outgoing.yield(frame)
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
        let hello = try await start()
        try Task.checkCancellation()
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

    /// Cancel the active generation or forecast, or a submitted generation waiting to start.
    public func cancel() {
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
            let hello = try await start()
            try Task.checkCancellation()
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

    private func receive(_ frame: IncomingFrame) {
        guard terminalError == nil else { return }
        switch frame {
        case .token(let number, let token):
            guard let active = generation, active.number == number else {
                fail(.protocolViolation("token has an unknown generation id"))
                return
            }
            emitToken(token, to: active)
        case .reply(.token(let id, let token)):
            guard let active = generation, active.id == id else {
                fail(.protocolViolation("token has an unknown generation id"))
                return
            }
            emitToken(token, to: active)
        case .reply(.done(let id, let done)):
            guard let active = generation, active.id == id else {
                fail(.protocolViolation("done has an unknown generation id"))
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
            guard result.quantiles.count == active.seriesCount,
                  result.mean.allSatisfy({ $0.count == active.horizon }) else {
                fail(.protocolViolation("forecast_result does not match requested series or horizon"))
                return
            }
            finishForecast()
            if case .caller(let continuation) = active.receiver {
                continuation.resume(returning: result)
            }
        case .reply(.error(let id?, let error)):
            if let active = generation, active.id == id {
                finishGeneration()
                active.continuation.finish(throwing: error)
            } else if let active = activeForecast, active.id == id {
                finishForecast()
                if case .caller(let continuation) = active.receiver {
                    if case .worker(kind: "cancel", _) = error {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: error)
                    }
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

    public func shutdown() async {
        if !closing {
            closing = true
            helloTimer?.cancel()
            helloTimer = nil
            cancellationTimer?.cancel()
            cancellationTimer = nil
            if let active = generation, !active.cancelSent { sendCancel(id: active.id) }
            if let active = activeForecast, !active.cancelSent { sendCancel(id: active.id) }
            if let frame = try? FrameCodec.encode(WorkerRequest(type: .exit)) { outgoing?.yield(frame) }
            process?.closeInput()
            watchExit()
        }
        await process?.task.value
    }

    public func forceShutdown() async {
        closing = true
        if isolateProcessGroup {
            processGroup.killGroup(waitForLaunch: false)
        } else {
            process?.terminate(immediately: true)
        }
        process?.closeInput()
        await process?.task.value
    }

    private func launch() throws {
        let resolved = try configuration ?? WorkerConfiguration.resolve()
        resolvedStartupTimeout = startupTimeout ?? resolved.startupTimeout
        let hello = try FrameCodec.encode(WorkerRequest(type: .hello, proto: 1))
        startupHello = nil
        loadedOnSimulator = false
        stderrLines.removeAll()
        issue = nil
        pending = Pending(expected: .hello, receiver: .startup)
        if isolateProcessGroup && !processGroup.beginLaunch() { throw WorkerEngineError.closed }
        process = WorkerProcess(target: resolved.target, isolateProcessGroup: isolateProcessGroup, processGroup: processGroup) {
            [weak self] event in
            await self?.receive(event)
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

    private func receive(_ event: WorkerProcess.Event) {
        switch event {
        case .frame(let frame): receive(frame)
        case .stderr(let line):
            logger.warning("worker: \(line)")
            stderrLines.append(line)
            if stderrLines.count > 20 { stderrLines.removeFirst() }
        case .pipeClosed(let detail):
            if issue == nil { issue = detail }
            process?.closeInput()
            watchExit()
        case .protocolError(let error): fail(error)
        case .exited(let result): processExited(result)
        }
    }

    private func processExited(_ result: Result<String, any Error>) {
        if case .success(let status) = result { logger.info("Worker exit status: \(status).") }
        process = nil
        if case .waiting(let timer) = exitingWorker { timer.cancel() }
        exitingWorker = nil
        if terminalError != nil {
            resumeWaiters()
            return
        }
        switch result {
        case .success(let status): fail(.exited(status: status, stderr: stderrLines, detail: issue))
        case .failure(let cause): fail(.launchFailed(String(describing: cause)))
        }
    }

    private func fail(_ error: WorkerEngineError) {
        guard terminalError == nil else { return }
        terminalError = error
        process?.closeInput()
        helloTimer?.cancel()
        helloTimer = nil
        shutdownTimer?.cancel()
        shutdownTimer = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        if case .caller(_, let continuation) = pending?.receiver { continuation.resume(throwing: error) }
        pending = nil
        let queued = preparing.withLock { requests in
            let queued = requests
            requests.removeAll()
            return queued
        }
        for request in queued { request.continuation.finish(throwing: error) }
        generation?.continuation.finish(throwing: error)
        generation = nil
        if case .caller(let continuation) = activeForecast?.receiver {
            continuation.resume(throwing: error)
        }
        activeForecast = nil
        resumeWaiters(throwing: error)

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
