// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Foundation
import OTEngine
import Synchronization

private final class CancellationFlag: Sendable {
    private let state = Mutex(false)

    func cancel() { state.withLock { $0 = true } }
    var isCanceled: Bool { state.withLock { $0 } }
}

actor Chip {
    struct RoutingState: Sendable {
        let model: ModelRef?
        let requestedModel: ModelRef?
        let idle: Bool
        let broken: Bool
        let queued: Int
    }

    private struct Resident {
        let engine: any Engine
        var model: SchedulerModel
        let maxSeq: Int
        let trace: Bool
        let traceMB: Int
        let kernels: Bool
        var expiresAt: Date?
        var deadline: ContinuousClock.Instant?
    }

    private struct Pending {
        let id: UUID
        let request: PreparedRequest
        let continuation: AsyncThrowingStream<SchedulerEvent, any Error>.Continuation
        let cancellation: CancellationFlag
        var position: Int?
    }

    private enum Work {
        case request(Pending)
        case unload(String, CheckedContinuation<Void, any Error>)
    }

    private struct Active {
        let id: UUID
        var model: ModelRef?
        var canceled = false
        var generation: Task<Void, any Error>?
    }

    private static let expiryBackoff: [Duration] = [.seconds(1), .seconds(5), .seconds(30), .seconds(60)]

    private let id: Int
    private let factory: Scheduler.EngineFactory
    private let contextLimits: ModelContextLimits
    private let clock = ContinuousClock()
    private var resident: Resident?
    private var failedLoad: (model: ModelRef, error: any Error)?
    private var shuttingDown = false
    private var queue: [Work] = []
    private var active: Active?
    private var timer: Task<Void, Never>?
    private var timerID: UUID?
    private var expiryRetry: (index: Int, deadline: ContinuousClock.Instant)?

    init(id: Int, factory: @escaping Scheduler.EngineFactory, contextLimits: ModelContextLimits) {
        self.id = id
        self.factory = factory
        self.contextLimits = contextLimits
    }

    deinit { timer?.cancel() }

    func routingState() -> RoutingState {
        RoutingState(
            model: resident?.model.reference,
            requestedModel: active?.model,
            idle: active == nil && queue.isEmpty && failedLoad == nil && !shuttingDown,
            broken: failedLoad != nil || shuttingDown,
            queued: queue.reduce(0) { count, work in
                if case .request = work { return count + 1 }
                return count
            }
        )
    }

    func snapshot() -> ModelSnapshot? {
        guard let resident else { return nil }
        return ModelSnapshot(
            model: resident.model.reference.name, chip: id, maxSeq: resident.maxSeq,
            trace: resident.trace, sizeBytes: resident.model.sizeBytes, expiresAt: resident.expiresAt
        )
    }

    func enqueue(_ request: PreparedRequest) -> AsyncThrowingStream<SchedulerEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<SchedulerEvent, any Error>.makeStream()
        let requestID = UUID()
        let cancellation = CancellationFlag()
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination {
                cancellation.cancel()
                Task { await self?.cancel(requestID) }
            }
        }
        cancelTimer()
        queue.append(.request(Pending(
            id: requestID, request: request, continuation: continuation, cancellation: cancellation
        )))
        if active != nil { updatePositions() }
        startNext()
        return stream
    }

    func unload(_ model: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            cancelTimer()
            queue.append(.unload(model, continuation))
            startNext()
        }
    }

    private func cancel(_ requestID: UUID) {
        if let index = queue.firstIndex(where: {
            if case .request(let pending) = $0 { return pending.id == requestID }
            return false
        }) {
            queue.remove(at: index)
            updatePositions()
            return
        }
        guard active?.id == requestID else { return }
        active?.canceled = true
        active?.generation?.cancel()
    }

    private func startNext() {
        guard active == nil else { return }
        while !queue.isEmpty {
            cancelTimer()
            let work = queue.removeFirst()
            switch work {
            case .request(let pending):
                if pending.cancellation.isCanceled { continue }
                active = Active(id: pending.id, model: pending.request.request.model.reference)
            case .unload:
                active = Active(id: UUID())
            }
            updatePositions()
            switch work {
            case .request(let pending):
                Task { await run(pending) }
            case .unload(let model, let continuation):
                Task { await runUnload(model, continuation) }
            }
            return
        }
        scheduleExpiry()
    }

    private func updatePositions() {
        var position = 0
        for index in queue.indices {
            guard case .request(var pending) = queue[index] else { continue }
            position += 1
            if pending.position != position {
                pending.position = position
                pending.continuation.yield(.queued(position: position))
                queue[index] = .request(pending)
            }
        }
    }

    private func run(_ pending: Pending) async {
        defer {
            active = nil
            startNext()
        }
        guard !pending.cancellation.isCanceled else { return }
        let model = pending.request.request.model.reference
        if let maximum = contextLimits.maximum(for: model), pending.request.maxSeq > maximum {
            pending.continuation.finish(throwing: SchedulerError.insufficientMaxSeq(
                requested: pending.request.maxSeq, actual: maximum
            ))
            return
        }
        var failure: (any Error)?
        do {
            try await prepare(pending)
            if active?.canceled == false, !pending.cancellation.isCanceled, let engine = resident?.engine {
                let request = pending.request.request
                let generation = Task {
                    for try await event in engine.generate(request.ids, request.params) {
                        if Task.isCancelled { break }
                        pending.continuation.yield(.engine(event))
                    }
                }
                active?.generation = generation
                do { try await generation.value } catch { failure = error }
                active?.generation = nil
            }
        } catch {
            failure = error
        }

        if resident?.model.reference == model {
            setLifetime(pending.request.lifetime)
            if let failure, !(failure is ImageFeatureUnavailable) {
                do { try await unloadResident() } catch { await shutDownBrokenResident() }
            } else if case .seconds(0) = pending.request.lifetime {
                do { try await unloadResident() } catch {
                    delayExpiry()
                    failure = error
                }
            }
        }
        if let failure {
            pending.continuation.finish(throwing: failure)
        } else {
            pending.continuation.finish()
        }
    }

    private func prepare(_ pending: Pending) async throws {
        let prepared = pending.request
        let request = prepared.request
        if let failedLoad { throw failedLoad.error }
        if let resident,
           resident.model.reference != request.model.reference || resident.maxSeq < prepared.maxSeq
            || resident.trace != request.trace || resident.traceMB != request.traceMB
            || resident.kernels != request.kernels {
            do {
                try await unloadResident()
            } catch {
                await shutDownBrokenResident()
                throw error
            }
        }
        if active?.canceled == true || pending.cancellation.isCanceled { return }
        if resident == nil {
            let engine = factory(id, request.model.reference)
            let options = LoadOptions(
                maxSeq: prepared.maxSeq, trace: request.trace, traceMB: request.traceMB,
                deviceID: id, kernels: request.kernels, requiresImage: request.params.image != nil
            )
            let started = clock.now
            let info: LoadInfo
            do {
                info = try await engine.load(request.model.reference, options)
                guard info.maxSeq >= prepared.maxSeq else {
                    contextLimits.record(info.maxSeq, for: request.model.reference)
                    throw SchedulerError.insufficientMaxSeq(requested: prepared.maxSeq, actual: info.maxSeq)
                }
            } catch {
                await cleanUpFailedLoad(request.model.reference, engine: engine, loadError: error)
                throw error
            }
            let elapsed = started.duration(to: clock.now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            resident = Resident(
                engine: engine, model: request.model, maxSeq: info.maxSeq, trace: request.trace,
                traceMB: request.traceMB, kernels: request.kernels
            )
            setLifetime(prepared.lifetime)
            pending.continuation.yield(.loaded(info, seconds: seconds))
        } else {
            resident?.model = request.model
            setLifetime(prepared.lifetime)
        }
    }

    private func runUnload(_ model: String, _ continuation: CheckedContinuation<Void, any Error>) async {
        do {
            if resident?.model.reference.name == model {
                do {
                    try await unloadResident()
                } catch {
                    await shutDownBrokenResident()
                    throw error
                }
            }
            if let failedLoad, failedLoad.model.name == model {
                throw failedLoad.error
            }
            continuation.resume()
        } catch {
            continuation.resume(throwing: error)
        }
        active = nil
        startNext()
    }

    private func cleanUpFailedLoad(_ model: ModelRef, engine: any Engine, loadError: any Error) async {
        failedLoad = (model, loadError)
        do {
            try await engine.unload()
            failedLoad = nil
        } catch {
            failedLoad = (model, error)
            // Keep the chip unavailable until shutdown confirms the old engine has stopped.
            Task { [weak self] in
                await engine.shutdown()
                await self?.finishFailedLoad()
            }
        }
    }

    private func finishFailedLoad() {
        failedLoad = nil
    }

    private func unloadResident(retryImmediately: Bool = true) async throws {
        guard let resident else { return }
        do {
            try await resident.engine.unload()
        } catch {
            // A timeout may have killed the worker while this unload was waiting.
            guard retryImmediately, (try? await resident.engine.unload()) != nil else { throw error }
        }
        self.resident = nil
        expiryRetry = nil
    }

    private func shutDownBrokenResident() async {
        guard let resident else { return }
        shuttingDown = true
        self.resident = nil
        expiryRetry = nil
        await resident.engine.shutdown()
        shuttingDown = false
    }

    private func setLifetime(_ lifetime: Lifetime) {
        expiryRetry = nil
        switch lifetime {
        case .forever:
            resident?.expiresAt = nil
            resident?.deadline = nil
        case .seconds(let seconds):
            resident?.expiresAt = Date().addingTimeInterval(seconds)
            resident?.deadline = clock.now.advanced(by: .seconds(seconds))
        }
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        timerID = nil
    }

    private func scheduleExpiry() {
        guard timer == nil, let deadline = expiryRetry?.deadline ?? resident?.deadline else { return }
        let token = UUID()
        timerID = token
        let clock = self.clock
        timer = Task { [weak self] in
            do {
                try await clock.sleep(until: deadline)
                await self?.expire(token)
            } catch { }
        }
    }

    private func expire(_ token: UUID) {
        guard timerID == token, active == nil, queue.isEmpty else { return }
        timer = nil
        timerID = nil
        active = Active(id: UUID())
        Task {
            do { try await unloadResident(retryImmediately: false) } catch { delayExpiry() }
            active = nil
            startNext()
        }
    }

    private func delayExpiry() {
        let index = min((expiryRetry?.index ?? -1) + 1, Self.expiryBackoff.count - 1)
        expiryRetry = (index, clock.now.advanced(by: Self.expiryBackoff[index]))
    }
}
