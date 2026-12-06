// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Foundation
import OTEngine

actor Chip {
    struct RoutingState: Sendable {
        let model: ModelRef?
        let requestedModel: ModelRef?
        let idle: Bool
        let broken: Bool
        let queued: Int
    }

    private struct Resident {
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
        var task: Task<Void, Never>?
        var generation: Task<Void, any Error>?
        var forecast: Task<ForecastResult, any Error>?
    }

    private static let expiryBackoff: [Duration] = [.seconds(1), .seconds(5), .seconds(30), .seconds(60)]

    private let id: Int
    private let factory: Scheduler.EngineFactory
    private let contextLimits: ModelContextLimits
    private let shutdownRequested: CancellationFlag
    private let clock = ContinuousClock()
    private var engine: (any Engine)?
    private var closingEngines: [UUID: (engine: any Engine, task: Task<Void, Never>)] = [:]
    private var resident: Resident?
    private var failedLoad: (model: ModelRef, error: any Error)?
    private var closingBrokenResident = false
    private var queue: [Work] = []
    private var active: Active?
    private var timer: Task<Void, Never>?
    private var timerID: UUID?
    private var expiryRetry: (index: Int, deadline: ContinuousClock.Instant)?

    init(
        id: Int, factory: @escaping Scheduler.EngineFactory, contextLimits: ModelContextLimits,
        shutdownRequested: CancellationFlag
    ) {
        self.id = id
        self.factory = factory
        self.contextLimits = contextLimits
        self.shutdownRequested = shutdownRequested
    }

    deinit { timer?.cancel() }

    func routingState() -> RoutingState {
        RoutingState(
            model: resident?.model.reference,
            requestedModel: active?.model,
            idle: active == nil && queue.isEmpty && failedLoad == nil && !closingBrokenResident,
            broken: failedLoad != nil || closingBrokenResident,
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
        guard !shutdownRequested.isCanceled else {
            continuation.finish(throwing: SchedulerError.shuttingDown)
            return stream
        }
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
        guard !shutdownRequested.isCanceled else {
            continuation.finish(throwing: SchedulerError.shuttingDown)
            return stream
        }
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
        guard !shutdownRequested.isCanceled else { throw SchedulerError.shuttingDown }
        try await withCheckedThrowingContinuation { continuation in
            cancelTimer()
            queue.append(.unload(model, continuation))
            startNext()
        }
    }

    func shutdown() async {
        cancelTimer()
        let queued = queue
        queue.removeAll()
        for work in queued {
            let error = SchedulerError.shuttingDown
            switch work {
            case .request(let pending): pending.continuation.finish(throwing: error)
            case .forecast(let pending): pending.continuation.finish(throwing: error)
            case .unload(_, let continuation): continuation.resume(throwing: error)
            }
        }
        let running = active?.task
        active?.canceled = true
        running?.cancel()
        active?.generation?.cancel()
        active?.forecast?.cancel()
        closeEngine()
        let closing = closingEngines.values.map(\.task)
        await running?.value
        for task in closing { await task.value }
    }

    func forceShutdown() async {
        var engines = closingEngines.values.map(\.engine)
        if let engine { engines.append(engine) }
        await withTaskGroup(of: Void.self) { group in
            for engine in engines { group.addTask { await engine.forceShutdown() } }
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
        guard active == nil, !shutdownRequested.isCanceled else { return }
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
                active?.task = Task { await run(pending) }
            case .forecast(let pending):
                active?.task = Task { await runForecast(pending) }
            case .unload(let model, let continuation):
                active?.task = Task { await runUnload(model, continuation) }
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
        guard !shutdownRequested.isCanceled else {
            pending.continuation.finish(throwing: SchedulerError.cancelledByShutdown)
            return
        }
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
            if !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled,
               let engine {
                let request = pending.request.request
                let generation = Task {
                    try Task.checkCancellation()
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

        if !shutdownRequested.isCanceled, resident?.model.reference == model {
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
        if shutdownRequested.isCanceled {
            pending.continuation.finish(throwing: SchedulerError.cancelledByShutdown)
        } else if let failure {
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
        guard !shutdownRequested.isCanceled else {
            pending.continuation.finish(throwing: SchedulerError.cancelledByShutdown)
            return
        }
        let model = pending.request.request.model.reference
        var result: ForecastResult?
        var failure: (any Error)?
        do {
            try await prepareForecast(pending)
            if !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled,
               let engine {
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

        if !shutdownRequested.isCanceled, resident?.model.reference == model {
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
        if shutdownRequested.isCanceled {
            pending.continuation.finish(throwing: SchedulerError.cancelledByShutdown)
        } else if let failure {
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
        if shutdownRequested.isCanceled || active?.canceled == true || pending.cancellation.isCanceled { return }
        if resident == nil {
            let engine = factory(id, request.model.reference)
            self.engine = engine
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
            guard !shutdownRequested.isCanceled else { return }
            let elapsed = started.duration(to: clock.now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            resident = Resident(
                model: request.model, maxSeq: info.maxSeq, trace: request.trace,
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
        if shutdownRequested.isCanceled || active?.canceled == true || pending.cancellation.isCanceled { return }
        if resident == nil {
            let engine = factory(id, request.model.reference)
            self.engine = engine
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
            guard !shutdownRequested.isCanceled else { return }
            resident = Resident(
                model: request.model, maxSeq: info.maxSeq, trace: false,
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
            guard !shutdownRequested.isCanceled else { throw SchedulerError.cancelledByShutdown }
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
        guard !shutdownRequested.isCanceled else { return }
        failedLoad = (model, loadError)
        do {
            try await engine.unload()
            closeEngine()
            failedLoad = nil
        } catch {
            guard !shutdownRequested.isCanceled else { return }
            failedLoad = (model, error)
            // Keep the chip unavailable until shutdown confirms the old engine has stopped.
            if let closing = closeEngine() {
                Task { [weak self] in
                    await closing.value
                    await self?.finishFailedLoad()
                }
            }
        }
    }

    private func finishFailedLoad() {
        failedLoad = nil
    }

    private func unloadResident(retryImmediately: Bool = true) async throws {
        guard !shutdownRequested.isCanceled else { throw SchedulerError.cancelledByShutdown }
        guard resident != nil, let engine else { return }
        do {
            try await engine.unload()
        } catch {
            // A timeout may have killed the worker while this unload was waiting.
            guard !shutdownRequested.isCanceled, retryImmediately, (try? await engine.unload()) != nil else {
                throw error
            }
        }
        closeEngine()
    }

    private func shutDownBrokenResident() async {
        guard !shutdownRequested.isCanceled else { return }
        closingBrokenResident = true
        await closeEngine()?.value
        closingBrokenResident = false
    }

    @discardableResult
    private func closeEngine() -> Task<Void, Never>? {
        guard let engine else { return nil }
        self.engine = nil
        resident = nil
        expiryRetry = nil
        // Keep the engine reachable for a forced shutdown until its process or device is gone.
        let closingID = UUID()
        let task = Task { [weak self] in
            await engine.shutdown()
            await self?.didCloseEngine(closingID)
        }
        closingEngines[closingID] = (engine, task)
        return task
    }

    private func didCloseEngine(_ closingID: UUID) { closingEngines.removeValue(forKey: closingID) }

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
        guard timerID == token, active == nil, queue.isEmpty, !shutdownRequested.isCanceled else { return }
        timer = nil
        timerID = nil
        active = Active(id: UUID())
        active?.task = Task {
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
