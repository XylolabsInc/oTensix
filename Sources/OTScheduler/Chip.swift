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
        let isForecast: Bool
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

    private struct PendingForecast {
        let id: UUID
        let request: PreparedForecast
        let continuation: AsyncThrowingStream<ForecastResult, any Error>.Continuation
        let cancellation: CancellationFlag
    }

    private enum Work {
        case request(Pending)
        case forecast(PendingForecast)
        case unload(String, CheckedContinuation<Void, any Error>)
    }

    private struct Active {
        let id: UUID
        var model: ModelRef?
        var canceled = false
        var generation: Task<Void, any Error>?
        var forecast: Task<ForecastResult, any Error>?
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
                switch work {
                case .request, .forecast: return count + 1
                case .unload: return count
                }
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

    func enqueueForecast(_ request: PreparedForecast) -> AsyncThrowingStream<ForecastResult, any Error> {
        let (stream, continuation) = AsyncThrowingStream<ForecastResult, any Error>.makeStream()
        let requestID = UUID()
        let cancellation = CancellationFlag()
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination {
                cancellation.cancel()
                Task { await self?.cancel(requestID) }
            }
        }
        cancelTimer()
        queue.append(.forecast(PendingForecast(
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
            switch $0 {
            case .request(let pending): return pending.id == requestID
            case .forecast(let pending): return pending.id == requestID
            case .unload: return false
            }
        }) {
            let removed = queue.remove(at: index)
            if case .forecast(let pending) = removed {
                pending.continuation.finish(throwing: CancellationError())
            }
            updatePositions()
            return
        }
        guard active?.id == requestID else { return }
        active?.canceled = true
        active?.generation?.cancel()
        active?.forecast?.cancel()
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
            case .forecast(let pending):
                if pending.cancellation.isCanceled {
                    pending.continuation.finish(throwing: CancellationError())
                    continue
                }
                active = Active(id: pending.id, model: pending.request.request.model.reference)
            case .unload:
                active = Active(id: UUID())
            }
            updatePositions()
            switch work {
            case .request(let pending):
                Task { await run(pending) }
            case .forecast(let pending):
                Task { await runForecast(pending) }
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
            switch queue[index] {
            case .request(var pending):
                position += 1
                if pending.position != position {
                    pending.position = position
                    pending.continuation.yield(.queued(position: position))
                    queue[index] = .request(pending)
                }
            case .forecast:
                position += 1
            case .unload:
                continue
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

    private func runForecast(_ pending: PendingForecast) async {
        defer {
            active = nil
            startNext()
        }
        guard !pending.cancellation.isCanceled else {
            pending.continuation.finish(throwing: CancellationError())
            return
        }
        let model = pending.request.request.model.reference
        var result: ForecastResult?
        var failure: (any Error)?
        do {
            try await prepareForecast(pending)
            if active?.canceled == false, !pending.cancellation.isCanceled, let engine = resident?.engine {
                let request = pending.request.request
                let work = Task { try await engine.forecast(request.params) }
                active?.forecast = work
                do { result = try await work.value } catch { failure = error }
                active?.forecast = nil
            } else {
                failure = CancellationError()
            }
        } catch {
            failure = error
        }

        if resident?.model.reference == model {
            setLifetime(pending.request.lifetime)
            if let failure, !(failure is CancellationError), !(failure is ForecastFeatureUnavailable) {
                do { try await unloadResident() } catch { await shutDownBrokenResident() }
            } else if case .seconds(0) = pending.request.lifetime {
                do { try await unloadResident() } catch {
                    delayExpiry()
                    if failure == nil { failure = error }
                }
            }
        }
        if let failure {
            pending.continuation.finish(throwing: failure)
        } else if let result {
            pending.continuation.yield(result)
            pending.continuation.finish()
        } else {
            pending.continuation.finish(throwing: CancellationError())
        }
    }

    private func prepare(_ pending: Pending) async throws {
        let prepared = pending.request
        let request = prepared.request
        if let failedLoad { throw failedLoad.error }
        if let resident,
           resident.model.reference != request.model.reference || resident.maxSeq < prepared.maxSeq
            || resident.trace != request.trace || resident.traceMB != request.traceMB
            || resident.kernels != request.kernels || resident.isForecast {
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
                traceMB: request.traceMB, kernels: request.kernels, isForecast: false
            )
            setLifetime(prepared.lifetime)
            pending.continuation.yield(.loaded(info, seconds: seconds))
        } else {
            resident?.model = request.model
            setLifetime(prepared.lifetime)
        }
    }

    private func prepareForecast(_ pending: PendingForecast) async throws {
        let prepared = pending.request
        let request = prepared.request
        if let failedLoad { throw failedLoad.error }
        if let resident, resident.model.reference != request.model.reference || !resident.isForecast {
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
                maxSeq: ForecastLimits.maxSeriesLength, trace: false, traceMB: 0,
                deviceID: id, kernels: false, requiresForecast: true
            )
            let info: LoadInfo
            do {
                info = try await engine.load(request.model.reference, options)
            } catch {
                await cleanUpFailedLoad(request.model.reference, engine: engine, loadError: error)
                throw error
            }
            resident = Resident(
                engine: engine, model: request.model, maxSeq: info.maxSeq, trace: false,
                traceMB: 0, kernels: false, isForecast: true
            )
            setLifetime(prepared.lifetime)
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
