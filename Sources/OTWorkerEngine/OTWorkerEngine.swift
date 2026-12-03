import Foundation
import Logging
import OTEngine
import Synchronization

public enum WorkerEngineError: Error, Sendable, CustomStringConvertible {
    case worker(kind: String, message: String)
    case protocolViolation(String)
    case alreadyGenerating
    case closed
    case launchFailed(String)
    case exited(status: String, stderr: [String], detail: String?)

    public var description: String {
        switch self {
        case .worker(let kind, let message): "worker error (\(kind)): \(message)"
        case .protocolViolation(let message): "worker protocol error: \(message)"
        case .alreadyGenerating: "the worker is already generating"
        case .closed: "the worker is closed"
        case .launchFailed(let message): "could not run worker: \(message)"
        case .exited(let status, let stderr, let detail):
            "worker exited (\(status))" + (detail.map { ": \($0)" } ?? "")
                + (stderr.isEmpty ? "" : "\nlast stderr lines:\n" + stderr.joined(separator: "\n"))
        }
    }
}

public actor OTWorkerEngine: Engine {
    private static let ids = Atomic<UInt64>(0)

    private struct Pending {
        let expected: ReplyType
        let continuation: CheckedContinuation<WorkerReply, any Error>
    }

    private struct Generation {
        let number: UInt64
        let id: String
        let continuation: AsyncThrowingStream<TokenEvent, any Error>.Continuation
        var cancelSent = false
    }

    private let python: String
    private let logger: Logger
    private var outgoing: AsyncStream<[UInt8]>.Continuation?
    private var processTask: Task<Void, Never>?
    private var startupTask: Task<WorkerHello, any Error>?
    private var pending = [Pending]()
    private var generation: Generation?
    private var stderrLines = [String]()
    private var issue: String?
    private var terminalError: WorkerEngineError?
    private var closing = false

    public init(logger: Logger = Logger(label: "otensix.worker")) {
        self.python = ProcessInfo.processInfo.environment["OTENSIX_PYTHON"] ?? "python3"
        self.logger = logger
    }

    deinit {
        outgoing?.finish()
    }

    @discardableResult
    public func start() async throws -> WorkerHello {
        if let terminalError { throw terminalError }
        guard !closing else { throw WorkerEngineError.closed }
        if startupTask == nil {
            let (input, continuation) = AsyncStream<[UInt8]>.makeStream()
            outgoing = continuation
            let python = self.python
            processTask = Task.detached { [weak self] in
                await WorkerProcess.run(
                    python: python,
                    input: input,
                    inputContinuation: continuation,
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
        _ = try await start()
        return try await requestHello()
    }

    public func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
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
        let task = Task {
            await self.beginGeneration(number: number, ids: ids, params: params, continuation: continuation)
        }
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination {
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
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .encode, text: text), expecting: .encoded)
        guard let ids = reply.ids else { throw WorkerEngineError.protocolViolation("encoded reply has no ids") }
        return ids
    }

    public func render(_ messages: [ChatMessage], think: Bool) async throws -> String {
        _ = try await start()
        let reply = try await request(WorkerRequest(type: .render, messages: messages, think: think), expecting: .rendered)
        guard let text = reply.text else { throw WorkerEngineError.protocolViolation("rendered reply has no text") }
        return text
    }

    public func unload() async throws {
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
        continuation: AsyncThrowingStream<TokenEvent, any Error>.Continuation
    ) async {
        do {
            try Task.checkCancellation()
            _ = try await start()
            try Task.checkCancellation()
            guard generation == nil else { throw WorkerEngineError.alreadyGenerating }
            guard !closing, let outgoing else { throw terminalError ?? WorkerEngineError.closed }
            let id = "r\(number)"
            let frame = try FrameCodec.encode(WorkerRequest(
                type: .generate, id: id, tokens: ids, maxNew: params.maxNew, stopIDs: params.stopIDs
            ))
            generation = Generation(number: number, id: id, continuation: continuation)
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
    }

    private func receive(_ frame: IncomingFrame) throws {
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
            generation = nil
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
                generation = nil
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
        terminalError = error
        outgoing?.finish()
        for request in pending { request.continuation.resume(throwing: error) }
        pending.removeAll()
        generation?.continuation.finish(throwing: error)
        generation = nil
    }
}
