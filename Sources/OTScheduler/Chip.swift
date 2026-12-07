// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Foundation
import Logging
import OTEngine

actor Chip {
    struct RoutingState: Sendable {
        let model: ModelRef?
        let releasedModel: ModelRef?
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
    private let logger = Logger(label: "scheduler")
    private var engine: (any Engine)?
    private var engineID: UUID?
    private var workerProcess: UInt64?
    private var closingEngines: [UUID: (engine: any Engine, task: Task<Void, Never>)] = [:]
    private var resident: Resident?
    private var released: (reference: ModelRef, snapshot: ReleasedSnapshot)?
    private var loading: LoadingSnapshot?
    private var loadContinuation: AsyncThrowingStream<SchedulerEvent, any Error>.Continuation?
    private var deferredNotices: [EngineNotice] = []
    private var unloading: ModelRef?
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
            releasedModel: released?.reference,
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

    func snapshot() -> (model: ModelSnapshot?, loading: LoadingSnapshot?, released: ReleasedSnapshot?) {
        let model = resident.map {
            ModelSnapshot(model: $0.model.reference.name, chip: id, maxSeq: $0.maxSeq,
                          trace: $0.trace, sizeBytes: $0.model.sizeBytes, expiresAt: $0.expiresAt)
        }
        return (model, loading, released?.snapshot)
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
        released = nil
        loading = nil
        loadContinuation = nil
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
        var reloads = 0
        do {
            while true {
                try await prepare(pending, reloads: &reloads)
                guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else { break }
                guard let engine else {
                    if released?.reference == model { continue }
                    break
                }
                let request = pending.request.request
                let generation = Task {
                    try Task.checkCancellation()
                    for try await event in engine.generate(request.ids, request.params) {
                        if Task.isCancelled { break }
                        pending.continuation.yield(.engine(event))
                    }
                }
                active?.generation = generation
                do {
                    try await generation.value
                    active?.generation = nil
                    break
                } catch {
                    active?.generation = nil
                    if retryAfterRelease(error, model: model) { continue }
                    throw error
                }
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
        var reloads = 0
        do {
            while true {
                try await prepareForecast(pending, reloads: &reloads)
                guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else {
                    throw CancellationError()
                }
                guard let engine else {
                    if released?.reference == model { continue }
                    throw CancellationError()
                }
                let request = pending.request.request
                let work = Task { try await engine.forecast(request.params) }
                active?.forecast = work
                do {
                    result = try await work.value
                    active?.forecast = nil
                    break
                } catch {
                    active?.forecast = nil
                    if retryAfterRelease(error, model: model) { continue }
                    throw error
                }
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

    private func retryAfterRelease(_ error: any Error, model: ModelRef) -> Bool {
        guard !shutdownRequested.isCanceled, active?.canceled == false else { return false }
        guard let error = error as? EngineModelReleased else { return false }
        if error.notice.workerProcess != workerProcess {
            // An exit notice may already have closed the engine before the request wakes.
            return engine == nil && resident == nil && released?.reference == model
        }
        if resident?.model.reference == model {
            recordRelease(error.notice)
        } else if case .exited = error.notice {
            closeEngine()
        }
        return released?.reference == model
    }

    private func prepare(_ pending: Pending, reloads: inout Int) async throws {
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
        while resident == nil {
            let engine = await engineForLoad(request.model.reference)
            guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else { return }
            let options = LoadOptions(
                maxSeq: prepared.maxSeq, trace: request.trace, traceMB: request.traceMB,
                deviceID: id, kernels: request.kernels, requiresImage: request.params.image != nil
            )
            let started = clock.now
            let info: LoadInfo
            let loadEngineID = engineID
            let previousRelease = released
            try beginLoad(request.model.reference, continuation: pending.continuation, reloads: &reloads)
            do {
                info = try await engine.load(request.model.reference, options)
                guard info.maxSeq >= prepared.maxSeq else {
                    contextLimits.record(info.maxSeq, for: request.model.reference)
                    throw SchedulerError.insufficientMaxSeq(requested: prepared.maxSeq, actual: info.maxSeq)
                }
            } catch {
                endLoad()
                if retryInterruptedReload(error, previous: previousRelease, model: request.model.reference) { continue }
                await cleanUpFailedLoad(request.model.reference, engine: engine, engineID: loadEngineID, loadError: error)
                throw error
            }
            guard !shutdownRequested.isCanceled else { return }
            let elapsed = started.duration(to: clock.now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            workerProcess = info.workerProcess
            resident = Resident(
                model: request.model, maxSeq: info.maxSeq, trace: request.trace,
                traceMB: request.traceMB, kernels: request.kernels, isForecast: false
            )
            endLoad()
            applyDeferredNotice()
            if resident == nil { continue }
            setLifetime(prepared.lifetime)
            pending.continuation.yield(.loaded(info, seconds: seconds))
        }
        resident?.model = request.model
        setLifetime(prepared.lifetime)
    }

    private func prepareForecast(_ pending: PendingForecast, reloads: inout Int) async throws {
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
        while resident == nil {
            let engine = await engineForLoad(request.model.reference)
            guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else { return }
            let options = LoadOptions(
                maxSeq: ForecastLimits.maxSeriesLength, trace: false, traceMB: 0,
                deviceID: id, kernels: false, requiresForecast: true
            )
            let info: LoadInfo
            let loadEngineID = engineID
            let previousRelease = released
            try beginLoad(request.model.reference, continuation: nil, reloads: &reloads)
            do {
                info = try await engine.load(request.model.reference, options)
            } catch {
                endLoad()
                if retryInterruptedReload(error, previous: previousRelease, model: request.model.reference) { continue }
                await cleanUpFailedLoad(request.model.reference, engine: engine, engineID: loadEngineID, loadError: error)
                throw error
            }
            guard !shutdownRequested.isCanceled else { return }
            workerProcess = info.workerProcess
            resident = Resident(
                model: request.model, maxSeq: info.maxSeq, trace: false,
                traceMB: 0, kernels: false, isForecast: true
            )
            endLoad()
            applyDeferredNotice()
            if resident == nil { continue }
            setLifetime(prepared.lifetime)
        }
        resident?.model = request.model
        setLifetime(prepared.lifetime)
    }

    private func retryInterruptedReload(
        _ error: any Error, previous: (reference: ModelRef, snapshot: ReleasedSnapshot)?, model: ModelRef
    ) -> Bool {
        let exitedBeforeSend = if let releasedError = error as? EngineModelReleased {
            deferredNotices.contains {
                if case .exited = $0 { return $0.workerProcess == releasedError.notice.workerProcess }
                return false
            }
        } else {
            false
        }
        guard (error is EngineLoadExited || exitedBeforeSend), previous?.reference == model,
              !shutdownRequested.isCanceled, active?.canceled == false else { return false }
        released = previous
        closeEngine()
        return true
    }

    private func runUnload(_ model: String, _ continuation: CheckedContinuation<Void, any Error>) async {
        var failure: (any Error)?
        do {
            guard !shutdownRequested.isCanceled else { throw SchedulerError.cancelledByShutdown }
            if released?.reference.name == model { released = nil }
            if resident?.model.reference.name == model {
                do {
                    try await unloadResident(explicit: true)
                } catch {
                    await shutDownBrokenResident()
                    throw error
                }
            }
            if let failedLoad, failedLoad.model.name == model {
                throw failedLoad.error
            }
        } catch {
            failure = error
        }
        // A notice deferred by the unload may have recreated this record, even on failure.
        if released?.reference.name == model { released = nil }
        if let failure { continuation.resume(throwing: failure) } else { continuation.resume() }
        active = nil
        startNext()
    }

    private func cleanUpFailedLoad(
        _ model: ModelRef, engine: any Engine, engineID loadEngineID: UUID?, loadError: any Error
    ) async {
        guard !shutdownRequested.isCanceled else { return }
        failedLoad = (model, loadError)
        do {
            try await engine.unload()
            if engineID == loadEngineID, engineID != nil {
                closeEngine()
                failedLoad = nil
            } else {
                finishFailedLoadAfterClose(loadEngineID)
            }
        } catch {
            guard !shutdownRequested.isCanceled else { return }
            failedLoad = (model, error)
            // Keep the chip unavailable until shutdown confirms the old engine has stopped.
            finishFailedLoadAfterClose(loadEngineID)
        }
    }

    private func finishFailedLoadAfterClose(_ loadEngineID: UUID?) {
        let closing = if engineID == loadEngineID, engineID != nil {
            closeEngine()
        } else if let loadEngineID {
            closingEngines[loadEngineID]?.task
        } else {
            nil as Task<Void, Never>?
        }
        guard let closing else {
            failedLoad = nil
            return
        }
        Task { [weak self] in
            await closing.value
            await self?.finishFailedLoad()
        }
    }

    private func finishFailedLoad() {
        failedLoad = nil
    }

    private func unloadResident(retryImmediately: Bool = true, explicit: Bool = false) async throws {
        guard !shutdownRequested.isCanceled else { throw SchedulerError.cancelledByShutdown }
        guard resident != nil, let engine else { return }
        unloading = resident?.model.reference
        var unloaded = false
        defer {
            unloading = nil
            if unloaded {
                // A released frame precedes the unload acknowledgement; a normal exit after
                // that acknowledgement does not mean the resident was released.
                if !explicit, let release = deferredNotices.first(where: {
                    if case .released = $0 { return $0.workerProcess == workerProcess }
                    return false
                }) {
                    recordRelease(release)
                }
                closeEngine()
            } else {
                applyDeferredNotice()
            }
        }
        do {
            try await engine.unload()
        } catch {
            // A timeout may have killed the worker while this unload was waiting.
            guard !shutdownRequested.isCanceled, retryImmediately, (try? await engine.unload()) != nil else {
                throw error
            }
        }
        unloaded = true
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
        workerProcess = nil
        let closingID = engineID ?? UUID()
        engineID = nil
        deferredNotices.removeAll()
        resident = nil
        expiryRetry = nil
        // Keep the engine reachable for a forced shutdown until its process or device is gone.
        let task = Task { [weak self] in
            await engine.shutdown()
            await self?.didCloseEngine(closingID)
        }
        closingEngines[closingID] = (engine, task)
        return task
    }

    private func didCloseEngine(_ closingID: UUID) { closingEngines.removeValue(forKey: closingID) }

    private func engineForLoad(_ model: ModelRef) async -> any Engine {
        if let engine { return engine }
        let engine = factory(id, model)
        let token = UUID()
        self.engine = engine
        engineID = token
        await engine.setNoticeHandler { [weak self] notice in
            await self?.receive(notice, from: token)
        }
        return engine
    }

    private func beginLoad(
        _ model: ModelRef, continuation: AsyncThrowingStream<SchedulerEvent, any Error>.Continuation?, reloads: inout Int
    ) throws {
        let previous = released
        let reload = previous?.reference == model
        if reload {
            guard reloads < 2 else { throw SchedulerError.tooManyReleases(model.name) }
            reloads += 1
        }
        released = nil
        loading = LoadingSnapshot(model: model.name, chip: id, since: Date(), reload: reload, detail: nil)
        loadContinuation = continuation
        if reload, let previous {
            logger.info("Reloading \(model.name) on chip \(id) (released at \(previous.snapshot.releasedAt.ISO8601Format()): \(previous.snapshot.reason)).")
            continuation?.yield(.reloading)
        }
    }

    private func endLoad() {
        loading = nil
        loadContinuation = nil
    }

    private func receive(_ notice: EngineNotice, from token: UUID) {
        guard engineID == token, !shutdownRequested.isCanceled else { return }
        switch notice {
        case .status(let detail):
            guard loading != nil else { return }
            loading?.detail = detail
            if loading?.reload == true { loadContinuation?.yield(.loadStatus(detail)) }
        case .released, .exited:
            if resident == nil, loading != nil {
                deferredNotices.append(notice)
                return
            }
            guard notice.workerProcess == workerProcess else { return }
            if let unloading, resident?.model.reference == unloading {
                deferredNotices.append(notice)
                return
            }
            if resident != nil {
                recordRelease(notice)
            } else if case .exited = notice {
                closeEngine()
            }
        }
    }

    private func applyDeferredNotice() {
        let notices = deferredNotices
        deferredNotices.removeAll()
        for notice in notices {
            guard notice.workerProcess == workerProcess else { continue }
            if resident != nil {
                recordRelease(notice)
            } else if case .exited = notice {
                closeEngine()
            }
        }
    }

    private func recordRelease(_ notice: EngineNotice) {
        guard let resident else { return }
        let reason: String
        switch notice {
        case .released(let value, _): reason = value
        case .exited(let code, _): reason = "the worker exited with status \(code)"
        case .status: return
        }
        let model = resident.model.reference
        let snapshot = ReleasedSnapshot(model: model.name, chip: id, releasedAt: Date(), reason: reason)
        released = (model, snapshot)
        self.resident = nil
        expiryRetry = nil
        cancelTimer()
        logger.info("Released \(model.name) on chip \(id): \(reason).")
        if case .exited = notice { closeEngine() }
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
        guard resident != nil else {
            expiryRetry = nil
            return
        }
        let index = min((expiryRetry?.index ?? -1) + 1, Self.expiryBackoff.count - 1)
        expiryRetry = (index, clock.now.advanced(by: Self.expiryBackoff[index]))
    }
}
