import Foundation
import Logging
import OTEngine
import Synchronization

public actor OTWorkerEngine: Engine {
    private static let ids = Atomic<UInt64>(0)

    private final class ConsumerState: Sendable {
        private let terminated = Atomic<Bool>(false)

        func terminate() { terminated.store(true, ordering: .relaxed) }
        var isTerminated: Bool { terminated.load(ordering: .relaxed) }
    }

    private struct Pending {
        let expected: ReplyType
        let continuation: CheckedContinuation<WorkerReply, any Error>
    }

    private struct Generation {
        let number: UInt64
        let id: String
        let continuation: AsyncThrowingStream<TokenEvent, any Error>.Continuation
        let consumer: ConsumerState
        var cancelSent = false
    }

    private struct TurnWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let python: String
    private let logger: Logger
    private let cancellationTimeout: Duration
    private var outgoing: AsyncStream<[UInt8]>.Continuation?
    private var killWorker: AsyncStream<Void>.Continuation?
    private var processTask: Task<Void, Never>?
    private var startupTask: Task<WorkerHello, any Error>?
    private var pending = [Pending]()
    private var generation: Generation?
    private var cancellationTimer: Task<Void, Never>?
    private var operationInProgress = false
    private var turnWaiters: [TurnWaiter] = []
    private var stderrLines = [String]()
    private var issue: String?
    private var terminalError: WorkerEngineError?
    private var closing = false

    /// Cancellation drains the worker's `done` or `error` frame. If the timeout
    /// expires first, the worker is killed and waiting calls fail; the next load
    /// starts a new worker.
    public init(logger: Logger = Logger(label: "otensix.worker"), cancellationTimeout: Duration = .seconds(30)) {
        precondition(cancellationTimeout > .zero, "cancellationTimeout must be positive")
        self.python = ProcessInfo.processInfo.environment["OTENSIX_PYTHON"] ?? "python3"
        self.logger = logger
        self.cancellationTimeout = cancellationTimeout
    }

    deinit {
        outgoing?.finish()
        killWorker?.finish()
    }

    @discardableResult
    public func start() async throws -> WorkerHello {
        if let terminalError { throw terminalError }
        guard !closing else { throw WorkerEngineError.closed }
        if startupTask == nil {
            let (input, continuation) = AsyncStream<[UInt8]>.makeStream()
            let (kill, killContinuation) = AsyncStream<Void>.makeStream()
            outgoing = continuation
            killWorker = killContinuation
            let python = self.python
            processTask = Task.detached { [weak self] in
                await WorkerProcess.run(
                    python: python,
                    input: input,
                    inputContinuation: continuation,
                    kill: kill,
                    killContinuation: killContinuation,
                    receive: { [weak self] frame in try await self?.receive(frame) },
                    stderr: { [weak self] line in await self?.recordStderr(line) },
                    issue: { [weak self] message in await self?.recordIssue(message) },
                    exited: { [weak self] result in await self?.processExited(result) }
                )
            }
            startupTask = Task {
                do {
                    return try await self.requestHello()
                } catch {
                    self.outgoing?.finish()
                    throw error
                }
            }
        }
        let hello = try await startupTask!.value
        if let terminalError { throw terminalError }
        guard !closing else { throw WorkerEngineError.closed }
        return hello
    }

    public func hello() async throws -> WorkerHello {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        return try await requestHello()
    }

    public func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        try await acquireTurn()
        defer { releaseTurn() }
        if case .cancellationTimedOut = terminalError {
            terminalError = nil
            startupTask = nil
            processTask = nil
            outgoing = nil
            killWorker = nil
            stderrLines.removeAll()
            issue = nil
        }
        _ = try await start()
        let reply = try await request(WorkerRequest(
            type: .load, dir: model.exportDir, maxSeq: options.maxSeq, trace: options.trace,
            traceMB: options.traceMB, deviceID: options.deviceID, kernels: options.kernels
        ), expecting: .loaded)
        guard let family = reply.family, let maxSeq = reply.maxSeq, let seconds = reply.seconds,
              let device = reply.device, device.grid.count == 2 else {
            throw WorkerEngineError.protocolViolation("loaded reply is missing required fields")
        }
        return LoadInfo(family: family, maxSeq: maxSeq, seconds: seconds, device: device)
    }

    nonisolated public func generate(
        _ ids: [UInt32], _ params: GenerateParams
    ) -> AsyncThrowingStream<TokenEvent, any Error> {
        let number = Self.ids.add(1, ordering: .relaxed).newValue
        let (stream, continuation) = AsyncThrowingStream<TokenEvent, any Error>.makeStream()
        let consumer = ConsumerState()
        let task = Task {
            await self.beginGeneration(
                number: number, ids: ids, params: params, consumer: consumer, continuation: continuation
            )
        }
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination {
                consumer.terminate()
                task.cancel()
                Task { await self.cancelGeneration(number: number) }
            }
        }
        return stream
    }

    public func cancel() {
        guard let number = generation?.number else { return }
        cancelGeneration(number: number)
    }

    public func encode(_ text: String) async throws -> [UInt32] {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .encode, text: text), expecting: .encoded)
        guard let ids = reply.ids else { throw WorkerEngineError.protocolViolation("encoded reply has no ids") }
        return ids
    }

    public func render(_ messages: [ChatMessage], think: Bool) async throws -> String {
        try await acquireTurn()
        defer { releaseTurn() }
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .render, messages: messages, think: think), expecting: .rendered)
        guard let text = reply.text else { throw WorkerEngineError.protocolViolation("rendered reply has no text") }
        return text
    }

    public func unload() async throws {
        try await acquireTurn()
        defer { releaseTurn() }
        if terminalError != nil { return }
        _ = try await start()
        _ = try await request(WorkerRequest(type: .unload), expecting: .unloaded)
    }

    public func shutdown() async {
        guard !closing else {
            await processTask?.value
            return
        }
        closing = true
        if let number = generation?.number { cancelGeneration(number: number) }
        if let outgoing, let frame = try? FrameCodec.encode(WorkerRequest(type: .exit)) {
            outgoing.yield(frame)
            outgoing.finish()
        }
        await processTask?.value
    }

    private func requestHello() async throws -> WorkerHello {
        let reply = try await request(WorkerRequest(type: .hello, proto: 1), expecting: .hello)
        guard let proto = reply.proto, let runner = reply.tensixRunner, let ttnn = reply.ttnn,
              reply.device.map({ $0.grid.count == 2 }) ?? true else {
            throw WorkerEngineError.protocolViolation("hello reply is missing required fields")
        }
        guard proto == 1 else {
            throw WorkerEngineError.protocolViolation("expected protocol 1, received \(proto)")
        }
        return WorkerHello(proto: proto, tensixRunner: runner, ttnn: ttnn, device: reply.device)
    }

    private func acquireTurn(forGeneration: Bool = false) async throws {
        while operationInProgress || generation != nil {
            try Task.checkCancellation()
            if let active = generation {
                if active.consumer.isTerminated {
                    cancelGeneration(number: active.number)
                } else if forGeneration {
                    throw WorkerEngineError.alreadyGenerating
                }
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        turnWaiters.append(TurnWaiter(id: id, continuation: continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelTurnWaiter(id) }
            }
        }
        try Task.checkCancellation()
        operationInProgress = true
    }

    private func releaseTurn() {
        operationInProgress = false
        resumeTurnWaiters()
    }

    private func cancelTurnWaiter(_ id: UUID) {
        guard let index = turnWaiters.firstIndex(where: { $0.id == id }) else { return }
        turnWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func resumeTurnWaiters(throwing error: (any Error)? = nil) {
        let waiters = turnWaiters
        turnWaiters.removeAll()
        for waiter in waiters {
            if let error { waiter.continuation.resume(throwing: error) } else { waiter.continuation.resume() }
        }
    }

    private func request(_ request: WorkerRequest, expecting: ReplyType) async throws -> WorkerReply {
        if let terminalError { throw terminalError }
        guard !closing, let outgoing else { throw WorkerEngineError.closed }
        let frame = try FrameCodec.encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            pending.append(Pending(expected: expecting, continuation: continuation))
            if case .terminated = outgoing.yield(frame) {
                pending.removeLast()
                Task {
                    await processTask?.value
                    continuation.resume(throwing: terminalError ?? WorkerEngineError.closed)
                }
            }
        }
    }

    private func beginGeneration(
        number: UInt64, ids: [UInt32], params: GenerateParams,
        consumer: ConsumerState,
        continuation: AsyncThrowingStream<TokenEvent, any Error>.Continuation
    ) async {
        do {
            try await acquireTurn(forGeneration: true)
            defer { releaseTurn() }
            _ = try await start()
            try Task.checkCancellation()
            guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
            let id = "r\(number)"
            let frame = try FrameCodec.encode(WorkerRequest(
                type: .generate, id: id, tokens: ids, maxNew: params.maxNew, stopIDs: params.stopIDs
            ))
            generation = Generation(number: number, id: id, continuation: continuation, consumer: consumer)
            if case .terminated = outgoing.yield(frame) {
                generation = nil
                await processTask?.value
                throw terminalError ?? WorkerEngineError.closed
            }
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private func cancelGeneration(number: UInt64) {
        guard var active = generation, active.number == number, !active.cancelSent,
              let outgoing, let frame = try? FrameCodec.encode(WorkerRequest(type: .cancel, id: active.id)) else { return }
        active.cancelSent = true
        generation = active
        outgoing.yield(frame)
        let timeout = cancellationTimeout
        cancellationTimer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.cancellationExpired(number: number)
        }
    }

    private func cancellationExpired(number: UInt64) {
        guard generation?.number == number, generation?.cancelSent == true else { return }
        terminalError = .cancellationTimedOut(cancellationTimeout)
        killWorker?.yield(())
    }

    private func finishGeneration() {
        generation = nil
        cancellationTimer?.cancel()
        cancellationTimer = nil
        resumeTurnWaiters()
    }

    private func receive(_ frame: IncomingFrame) throws {
        if case .cancellationTimedOut = terminalError { return }
        switch frame {
        case .token(let number, let token):
            guard let active = generation, active.number == number else {
                throw WorkerEngineError.protocolViolation("token has an unknown generation id")
            }
            active.continuation.yield(.token(token))
        case .reply(let reply):
            try receive(reply)
        }
    }

    private func receive(_ reply: WorkerReply) throws {
        switch reply.type {
        case .token:
            guard let active = generation, reply.id == active.id, let token = reply.token else {
                throw WorkerEngineError.protocolViolation("token has an invalid generation id or value")
            }
            active.continuation.yield(.token(token))
        case .done:
            guard let active = generation, reply.id == active.id, let reason = reply.reason,
                  let nPrompt = reply.nPrompt, let nNew = reply.nNew, let prefill = reply.prefillS,
                  let decode = reply.decodeS, let cpu = reply.cpuS else {
                throw WorkerEngineError.protocolViolation("done has invalid fields or generation id")
            }
            finishGeneration()
            active.continuation.yield(.done(DoneInfo(
                reason: reason, nPrompt: nPrompt, nNew: nNew, prefillS: prefill, decodeS: decode, cpuS: cpu
            )))
            active.continuation.finish()
        case .error:
            guard let kind = reply.kind, let message = reply.msg else {
                throw WorkerEngineError.protocolViolation("error reply is missing kind or msg")
            }
            let error = WorkerEngineError.worker(kind: kind, message: message)
            if let id = reply.id {
                guard let active = generation, active.id == id else {
                    throw WorkerEngineError.protocolViolation("error has an unknown generation id")
                }
                finishGeneration()
                active.continuation.finish(throwing: error)
            } else {
                guard !pending.isEmpty else { throw WorkerEngineError.protocolViolation("unexpected error reply") }
                pending.removeFirst().continuation.resume(throwing: error)
            }
        default:
            guard let first = pending.first, first.expected == reply.type else {
                throw WorkerEngineError.protocolViolation("unexpected \(reply.type.rawValue) reply")
            }
            pending.removeFirst().continuation.resume(returning: reply)
        }
    }

    private func recordStderr(_ line: String) {
        logger.warning("worker: \(line)")
        stderrLines.append(line)
        if stderrLines.count > 20 { stderrLines.removeFirst() }
    }

    private func recordIssue(_ message: String) {
        if issue == nil { issue = message }
    }

    private func processExited(_ result: Result<String, any Error>) {
        let error: WorkerEngineError
        switch result {
        case .success(let status): error = .exited(status: status, stderr: stderrLines, detail: issue)
        case .failure(let cause): error = .launchFailed(String(describing: cause))
        }
        let failure = terminalError ?? error
        terminalError = failure
        outgoing?.finish()
        killWorker?.finish()
        cancellationTimer?.cancel()
        cancellationTimer = nil
        for request in pending { request.continuation.resume(throwing: failure) }
        pending.removeAll()
        generation?.continuation.finish(throwing: failure)
        generation = nil
        resumeTurnWaiters(throwing: failure)
    }
}
