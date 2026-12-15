// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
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
        var workerResultModel: WorkerResultModel?
        var embedding: (metadata: EmbeddingMetadata, installID: String)?
        var audioInstallID: String?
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

    private struct PendingAudio {
        let id: UUID
        let request: PreparedAudio
        let continuation: CheckedContinuation<SchedulerAudioResult, any Error>
        let cancellation: CancellationFlag
    }

    private struct PendingResult<Request: Sendable, Value: Sendable> {
        let id: UUID
        let request: Request
        let continuation: AsyncThrowingStream<Value, any Error>.Continuation
        let cancellation: CancellationFlag
    }

    private typealias PendingForecast = PendingResult<PreparedForecast, ForecastResult>
    private typealias PendingEmbedding = PendingResult<PreparedEmbedding, SchedulerEmbeddingResult>
    private typealias PendingImage = PendingResult<PreparedImage, SchedulerImageResult>
    private typealias EmbeddingPreparation = (model: ModelRef, contextLimit: Int, reloads: Int, loadDuration: Duration)

    private enum WorkerResultModel: Equatable {
        case forecast
        case image(ImageModelFamily, installID: String)

        func loadOptions(deviceID: Int) -> LoadOptions {
            switch self {
            case .forecast: LoadOptions(maxSeq: ForecastLimits.maxSeriesLength, deviceID: deviceID, requiresForecast: true)
            case .image(let family, _): family.loadOptions(deviceID: deviceID)
            }
        }
    }

    private enum Work {
        case request(Pending)
        case forecast(PendingForecast)
        case embed(PendingEmbedding)
        case image(PendingImage)
        case audio(PendingAudio)
        case unload(String, CheckedContinuation<Void, any Error>)
    }

    private struct Active {
        let id: UUID
        var model: ModelRef?
        var canceled = false
        var task: Task<Void, Never>?
        var generation: Task<Void, any Error>?
        var forecast: Task<ForecastResult, any Error>?
        var embedding: Task<EmbeddingResult, any Error>?
        var embeddingPreparation: Task<EmbeddingPreparation, any Error>?
        var audio: Task<SchedulerAudioResult, any Error>?
        var image: Task<ImageGenerationResult, any Error>?
        var imageDispatched = false
        var audioDispatched = false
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
    private var dispatchedModel: ModelRef?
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
    private var unconfirmedWorkerExit: (id: UUID, model: ModelRef?)?
    private var queue: [Work] = []
    private var active: Active?
    private var timer: Task<Void, Never>?
    private var timerID: UUID?
    private var expiryRetry: (index: Int, deadline: ContinuousClock.Instant)?

    private var imageResultInFlight = false

    private enum EngineClose { case graceful, forced, exitUnconfirmed }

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
        let broken = failedLoad != nil || closingBrokenResident || unconfirmedWorkerExit != nil
        return RoutingState(
            model: resident?.model.reference,
            releasedModel: released?.reference,
            requestedModel: active?.model,
            idle: active == nil && queue.isEmpty && !broken,
            broken: broken,
            queued: queue.reduce(0) { count, work in
                switch work {
                case .request, .forecast, .embed, .audio, .image: return count + 1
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

    private var queueError: SchedulerError? {
        if shutdownRequested.isCanceled { return .shuttingDown }
        if unconfirmedWorkerExit != nil { return .workerExitUnconfirmed(id) }
        return nil
    }

    func enqueue(_ request: PreparedRequest) -> AsyncThrowingStream<SchedulerEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<SchedulerEvent, any Error>.makeStream()
        if let queueError {
            continuation.finish(throwing: queueError)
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
        if active != nil || queue.count > 1 { updatePositions() }
        startNext()
        return stream
    }

    func enqueueForecast(_ request: PreparedForecast) -> AsyncThrowingStream<ForecastResult, any Error> {
        enqueueResult(request, as: Work.forecast)
    }

    func enqueueEmbedding(_ request: PreparedEmbedding) -> AsyncThrowingStream<SchedulerEmbeddingResult, any Error> {
        enqueueResult(request, as: Work.embed)
    }

    func enqueueImage(_ request: PreparedImage) -> AsyncThrowingStream<SchedulerImageResult, any Error> {
        enqueueResult(request, as: Work.image)
    }

    func enqueueAudio(
        _ request: PreparedAudio, id: UUID, cancellation: CancellationFlag,
        continuation: CheckedContinuation<SchedulerAudioResult, any Error>
    ) {
        if let queueError {
            continuation.resume(throwing: queueError)
            return
        }
        if cancellation.isCanceled {
            continuation.resume(throwing: CancellationError())
            return
        }
        cancelTimer()
        queue.append(.audio(PendingAudio(id: id, request: request, continuation: continuation,
                                         cancellation: cancellation)))
        if active != nil {
            logger.info("Audio queued on chip \(self.id).")
            updatePositions()
        }
        startNext()
    }

    private func enqueueResult<Request: Sendable, Value: Sendable>(
        _ request: Request, as work: (PendingResult<Request, Value>) -> Work
    ) -> AsyncThrowingStream<Value, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Value, any Error>.makeStream()
        if let queueError {
            continuation.finish(throwing: queueError)
            return stream
        }
        guard !Task.isCancelled else {
            continuation.finish(throwing: CancellationError())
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
        let entry = work(PendingResult(id: requestID, request: request, continuation: continuation,
                                       cancellation: cancellation))
        queue.append(entry)
        startNext()
        if active?.id != requestID {
            if case .embed = entry { logger.info("Embedding queued on chip \(id).") }
            if case .image = entry { logger.info("Image generation queued on chip \(id).") }
            updatePositions()
        }
        return stream
    }

    func unload(_ model: String) async throws {
        if let queueError {
            if let error = unloadError(model, on: queueError) { throw error }
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            cancelTimer()
            queue.append(.unload(model, continuation))
            startNext()
        }
    }

    private func unloadError(_ model: String, on error: SchedulerError) -> SchedulerError? {
        guard error == .workerExitUnconfirmed(id), let unconfirmedWorkerExit,
              unconfirmedWorkerExit.model?.name != model else { return error }
        if released?.reference.name == model { released = nil }
        return nil
    }

    private func failQueuedWork(_ error: SchedulerError) {
        let queued = queue
        queue.removeAll()
        for work in queued {
            switch work {
            case .request(let pending): pending.continuation.finish(throwing: error)
            case .forecast(let pending): pending.continuation.finish(throwing: error)
            case .embed(let pending): pending.continuation.finish(throwing: error)
            case .image(let pending): pending.continuation.finish(throwing: error)
            case .audio(let pending): pending.continuation.resume(throwing: error)
            case .unload(let model, let continuation):
                if let error = unloadError(model, on: error) {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func shutdown() async {
        cancelTimer()
        released = nil
        loading = nil
        loadContinuation = nil
        failQueuedWork(.shuttingDown)
        let running = active?.task
        cancelActiveWork()
        closeEngine()
        let closing = closingEngines.values.map(\.task)
        await running?.value
        for task in closing { await task.value }
    }

    private func cancelActiveWork() {
        active?.canceled = true
        active?.task?.cancel()
        active?.generation?.cancel()
        active?.forecast?.cancel()
        active?.embeddingPreparation?.cancel()
        active?.embedding?.cancel()
        active?.audio?.cancel()
        active?.image?.cancel()
    }

    func forceShutdown() async {
        cancelActiveWork()
        var engines = closingEngines.values.map(\.engine)
        if let engine { engines.append(engine) }
        let confirmed = await withTaskGroup(of: Bool.self) { group in
            for engine in engines { group.addTask { await engine.forceShutdown() } }
            var allExited = true
            for await exited in group where !exited { allExited = false }
            return allExited
        }
        failQueuedWork(confirmed ? .shuttingDown : .workerExitUnconfirmed(id))
    }

    func cancel(_ requestID: UUID) {
        if let index = queue.firstIndex(where: {
            switch $0 {
            case .request(let pending): return pending.id == requestID
            case .forecast(let pending): return pending.id == requestID
            case .embed(let pending): return pending.id == requestID
            case .image(let pending): return pending.id == requestID
            case .audio(let pending): return pending.id == requestID
            case .unload: return false
            }
        }) {
            let removed = queue.remove(at: index)
            if case .forecast(let pending) = removed {
                pending.continuation.finish(throwing: CancellationError())
            }
            if case .embed(let pending) = removed {
                pending.continuation.finish(throwing: CancellationError())
            }
            if case .image(let pending) = removed {
                pending.continuation.finish(throwing: CancellationError())
            }
            if case .audio(let pending) = removed {
                pending.continuation.resume(throwing: CancellationError())
            }
            updatePositions()
            startNext()
            return
        }
        guard active?.id == requestID else { return }
        active?.canceled = true
        active?.generation?.cancel()
        active?.forecast?.cancel()
        active?.embeddingPreparation?.cancel()
        active?.embedding?.cancel()
        active?.audio?.cancel()
        active?.image?.cancel()
    }

    private func startNext() {
        guard active == nil, queueError == nil else { return }
        while let first = queue.first {
            if imageResultInFlight, case .image = first { return }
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
            case .embed(let pending):
                if pending.cancellation.isCanceled {
                    pending.continuation.finish(throwing: CancellationError())
                    continue
                }
                active = Active(id: pending.id, model: pending.request.request.model)
            case .image(let pending):
                if pending.cancellation.isCanceled {
                    pending.continuation.finish(throwing: CancellationError())
                    continue
                }
                active = Active(id: pending.id, model: pending.request.request.model.reference)
            case .audio(let pending):
                if pending.cancellation.isCanceled {
                    pending.continuation.resume(throwing: CancellationError())
                    continue
                }
                active = Active(id: pending.id, model: pending.request.request.model)
            case .unload:
                active = Active(id: UUID())
            }
            updatePositions()
            switch work {
            case .request(let pending):
                active?.task = Task { await run(pending) }
            case .forecast(let pending):
                active?.task = Task { await runForecast(pending) }
            case .embed(let pending):
                active?.task = Task { await runEmbedding(pending) }
            case .image(let pending):
                active?.task = Task { await runImage(pending) }
            case .audio(let pending):
                active?.task = Task { await runAudio(pending) }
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
            case .forecast, .embed, .audio, .image:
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
                try await prepareWorkerResult(
                    pending.request.request.model, kind: .forecast, lifetime: pending.request.lifetime,
                    cancellation: pending.cancellation, reloads: &reloads
                )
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

    private func runImage(_ pending: PendingImage) async {
        defer {
            active = nil
            startNext()
        }
        let request = pending.request.request
        let kind = WorkerResultModel.image(request.family, installID: request.installID)
        let work = Task { try await executeImage(pending, kind: kind) }
        active?.image = work
        var result = await work.result
        active?.image = nil

        if !shutdownRequested.isCanceled, active?.imageDispatched == true,
           resident?.model.reference == request.model.reference, resident?.workerResultModel == kind {
            let lifetime = pending.request.lifetime
            setLifetime(lifetime)
            if case .failure(let error) = result, !(error is CancellationError), !(error is ImageGenerationError) {
                await shutDownBrokenResident()
            } else if case .seconds(0) = lifetime {
                do { try await unloadResident(acceptRelease: true) } catch {
                    delayExpiry()
                    if case .success = result { result = .failure(error) }
                }
            }
        }
        if shutdownRequested.isCanceled {
            pending.continuation.finish(throwing: SchedulerError.cancelledByShutdown)
        } else {
            switch result {
            case .success(let image):
                imageResultInFlight = true
                pending.continuation.yield(SchedulerImageResult(image) { [weak self] in
                    Task { await self?.releaseImageResult() }
                })
                pending.continuation.finish()
            case .failure(let error):
                pending.continuation.finish(throwing: error)
            }
        }
    }

    private func releaseImageResult() {
        imageResultInFlight = false
        startNext()
    }

    private func executeImage(_ pending: PendingImage, kind: WorkerResultModel) async throws -> ImageGenerationResult {
        let request = pending.request.request
        var reloads = 0
        while true {
            guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else {
                throw CancellationError()
            }
            try await prepareWorkerResult(
                request.model, kind: kind, lifetime: pending.request.lifetime,
                cancellation: pending.cancellation, validateInstall: request.validateInstall, reloads: &reloads
            )
            try Task.checkCancellation()
            guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else {
                throw CancellationError()
            }
            guard let engine else {
                if released?.reference == request.model.reference { continue }
                throw CancellationError()
            }
            active?.imageDispatched = true
            do {
                return try await engine.generateImage(request.params)
            } catch {
                if !pending.cancellation.isCanceled, retryAfterRelease(error, model: request.model.reference) { continue }
                throw error
            }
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

    private func runAudio(_ pending: PendingAudio) async {
        defer {
            active = nil
            startNext()
        }
        let work = Task { try await executeAudio(pending) }
        active?.audio = work
        var result = await work.result
        active?.audio = nil
        if case .failure(let error as AudioWorkerExitUnconfirmed) = result {
            pending.request.request.retainFiles(error.exit)
            closeEngine(.exitUnconfirmed)
        } else if !shutdownRequested.isCanceled, active?.audioDispatched == true {
            if case .failure(let error) = result, !(error is CancellationError),
               !(error is AudioRequestError), !(error is AudioFeatureUnavailable) {
                await shutDownBrokenResident()
            } else if let resident, resident.model.reference == active?.model {
                setLifetime(pending.request.lifetime)
                if case .seconds(0) = pending.request.lifetime {
                    do { try await unloadResident() } catch {
                        delayExpiry()
                        if case .success = result { result = .failure(error) }
                    }
                }
            }
        }
        if shutdownRequested.isCanceled {
            pending.continuation.resume(throwing: SchedulerError.cancelledByShutdown)
        } else if pending.cancellation.isCanceled {
            pending.continuation.resume(throwing: CancellationError())
        } else if let queueError {
            pending.continuation.resume(throwing: queueError)
        } else {
            pending.continuation.resume(with: result)
        }
    }

    private func executeAudio(_ pending: PendingAudio) async throws -> SchedulerAudioResult {
        var reloads = 0
        while true {
            let job = try await prepareAudio(pending, reloads: &reloads)
            let model = job.model.reference
            let current = try await pending.request.request.isCurrent(model, job.installID)
            try checkAudioCancellation(pending)
            if !current {
                try await unloadIncompatibleResident()
                try countReload(model, reloads: &reloads)
                continue
            }
            guard let engine, resident != nil else {
                if released?.reference == model { continue }
                throw CancellationError()
            }
            active?.audioDispatched = true
            do {
                return try await job.operation.run(on: engine)
            } catch {
                if (try? checkAudioCancellation(pending)) != nil, retryAfterRelease(error, model: model) {
                    active?.audioDispatched = false
                    continue
                }
                throw error
            }
        }
    }

    private func checkAudioCancellation(_ pending: PendingAudio) throws {
        if let queueError { throw queueError }
        try Task.checkCancellation()
        guard active?.canceled == false, !pending.cancellation.isCanceled else { throw CancellationError() }
    }

    private func prepareAudio(_ pending: PendingAudio, reloads: inout Int) async throws -> SchedulerAudioJob {
        let request = pending.request.request
        while true {
            try checkAudioCancellation(pending)
            if let failedLoad { throw failedLoad.error }
            let job = try await request.resolve()
            let model = job.model.reference
            try checkAudioCancellation(pending)
            active?.model = model
            if let resident, resident.model.reference != model || resident.audioInstallID != job.installID {
                try await unloadIncompatibleResident()
            }
            try checkAudioCancellation(pending)
            if resident != nil {
                resident?.model = job.model
                setLifetime(pending.request.lifetime)
                return job
            }

            let previousRelease = released
            try beginLoad(model, continuation: nil, reloads: &reloads)
            let engine = await engineForLoad(model)
            do {
                try checkAudioCancellation(pending)
            } catch {
                endLoad()
                if !shutdownRequested.isCanceled { released = previousRelease }
                throw error
            }
            let loadEngineID = engineID
            let info: LoadInfo
            let current: Bool
            var loaded = false
            do {
                info = try await load(model, options: job.operation.feature.loadOptions(deviceID: id), on: engine)
                loaded = true
                try checkAudioCancellation(pending)
                current = try await request.isCurrent(model, job.installID)
                try checkAudioCancellation(pending)
            } catch {
                let installChanged = if !loaded, (try? checkAudioCancellation(pending)) != nil {
                    (try? await request.isCurrent(model, job.installID)) == false
                } else {
                    false
                }
                endLoad()
                if error is CancellationError || (try? checkAudioCancellation(pending)) == nil {
                    await shutDownBrokenResident()
                    try checkAudioCancellation(pending)
                    throw error
                }
                if installChanged {
                    await shutDownBrokenResident()
                    try checkAudioCancellation(pending)
                    try countReload(model, reloads: &reloads)
                    continue
                }
                if retryInterruptedReload(error, previous: previousRelease, model: model) { continue }
                await cleanUpFailedLoad(model, engine: engine, engineID: loadEngineID, loadError: error)
                throw error
            }
            endLoad()
            if !current {
                await shutDownBrokenResident()
                try checkAudioCancellation(pending)
                try countReload(model, reloads: &reloads)
                continue
            }
            workerProcess = info.workerProcess
            resident = Resident(model: job.model, maxSeq: info.maxSeq, trace: false, traceMB: 0, kernels: false,
                                audioInstallID: job.installID)
            applyDeferredNotice()
            if resident != nil {
                setLifetime(pending.request.lifetime)
                return job
            }
        }
    }

    private func runEmbedding(_ pending: PendingEmbedding) async {
        defer {
            active = nil
            startNext()
        }
        let prepared = pending.request
        let request = prepared.request
        var resolvedModel: ModelRef?
        var result: EmbeddingResult?
        var failure: (any Error)?
        var reloads = 0
        var loadDuration = Duration.zero
        do {
            while true {
                try checkEmbeddingCancellation(pending)
                let preparation = Task { [reloads] in
                    try await prepareEmbedding(pending, reloads: reloads)
                }
                active?.embeddingPreparation = preparation
                let preparedLoad = try await preparation.value
                active?.embeddingPreparation = nil
                let model = preparedLoad.model
                resolvedModel = model
                reloads = preparedLoad.reloads
                loadDuration += preparedLoad.loadDuration
                try checkEmbeddingCancellation(pending)
                guard let engine, let resident else {
                    if released?.reference == model { continue }
                    throw CancellationError()
                }
                let params = EmbeddingParams(
                    inputs: request.inputs, truncate: request.truncate, dimensions: request.dimensions,
                    maxTokens: min(preparedLoad.contextLimit, resident.maxSeq)
                )
                let work = Task { try await engine.embed(params) }
                active?.embedding = work
                do {
                    result = try await work.value
                    active?.embedding = nil
                    break
                } catch {
                    active?.embedding = nil
                    if error is EngineModelReleased {
                        if retryAfterRelease(error, model: model) { continue }
                    } else if !(error is CancellationError), !(error is EmbeddingError),
                              !(error is EmbeddingReplyTooLarge) {
                        await shutDownBrokenResident()
                    }
                    throw error
                }
            }
        } catch {
            active?.embeddingPreparation = nil
            failure = error
        }

        if let resolvedModel, !shutdownRequested.isCanceled, resident?.model.reference == resolvedModel {
            setLifetime(prepared.lifetime)
            if case .seconds(0) = prepared.lifetime {
                do { try await unloadResident(explicit: true) } catch {
                    await shutDownBrokenResident()
                    if failure == nil { failure = error }
                }
            }
        }
        if shutdownRequested.isCanceled {
            pending.continuation.finish(throwing: SchedulerError.cancelledByShutdown)
        } else if let failure {
            pending.continuation.finish(throwing: failure)
        } else if let result {
            pending.continuation.yield(SchedulerEmbeddingResult(value: result, loadDuration: loadDuration))
            pending.continuation.finish()
        } else {
            pending.continuation.finish(throwing: CancellationError())
        }
    }

    private func checkEmbeddingCancellation(_ pending: PendingEmbedding) throws {
        try Task.checkCancellation()
        guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else {
            throw CancellationError()
        }
    }

    private func prepareEmbedding(_ pending: PendingEmbedding, reloads: Int) async throws -> EmbeddingPreparation {
        var reloads = reloads
        var loadDuration = Duration.zero
        let prepared = pending.request
        let source = prepared.request.source
        while true {
            try checkEmbeddingCancellation(pending)
            if let failedLoad { throw failedLoad.error }
            let (model, installID, export) = try await source.resolve()
            try checkEmbeddingCancellation(pending)
            let metadata = export.metadata
            _ = try metadata.width(for: prepared.request.dimensions)
            let contextLimit = min(prepared.request.contextLength, export.contextLimit)
            let allocation = try EmbeddingLimits.allocation(for: contextLimit)
            active?.model = model.reference
            if let resident, resident.model.reference != model.reference || resident.embedding?.metadata != metadata
                || resident.embedding?.installID != installID || resident.maxSeq < contextLimit {
                try await unloadIncompatibleResident()
            }
            if resident != nil {
                resident?.model = model
                setLifetime(prepared.lifetime)
                return (model.reference, contextLimit, reloads, loadDuration)
            }

            try checkEmbeddingCancellation(pending)
            let previousRelease = released
            try beginLoad(model.reference, continuation: nil, reloads: &reloads)
            let started = clock.now
            let engine = await engineForLoad(model.reference)
            guard !shutdownRequested.isCanceled, active?.canceled == false, !pending.cancellation.isCanceled else {
                endLoad()
                if !shutdownRequested.isCanceled { released = previousRelease }
                throw CancellationError()
            }
            let loadEngineID = engineID
            let info: LoadInfo
            let current: Bool
            var loadCompleted = false
            do {
                do {
                    defer { loadDuration += started.duration(to: clock.now) }
                    info = try await load(
                        model.reference, options: LoadOptions(maxSeq: allocation, deviceID: id, requiresEmbedding: true),
                        on: engine
                    )
                    loadCompleted = true
                }
                try checkEmbeddingCancellation(pending)
                current = try await source.isCurrent(model.reference, installID: installID)
                try checkEmbeddingCancellation(pending)
                guard !current || info.embedding == metadata else {
                    throw EmbeddingError("The worker's embedding metadata does not match the export.", param: "model")
                }
            } catch {
                let installChanged = if !loadCompleted, !(error is CancellationError),
                                        (try? checkEmbeddingCancellation(pending)) != nil {
                    (try? await source.isCurrent(model.reference, installID: installID)) == false
                } else {
                    false
                }
                endLoad()
                if error is CancellationError || (try? checkEmbeddingCancellation(pending)) == nil {
                    await shutDownBrokenResident()
                    throw CancellationError()
                }
                if installChanged {
                    await shutDownBrokenResident()
                    try checkEmbeddingCancellation(pending)
                    if let queueError { throw queueError }
                    try countReload(model.reference, reloads: &reloads)
                    continue
                }
                if retryInterruptedReload(error, previous: previousRelease, model: model.reference) { continue }
                await cleanUpFailedLoad(model.reference, engine: engine, engineID: loadEngineID, loadError: error)
                throw error
            }
            guard !shutdownRequested.isCanceled else { throw CancellationError() }
            workerProcess = info.workerProcess
            resident = Resident(model: model, maxSeq: info.maxSeq, trace: false, traceMB: 0, kernels: false,
                                embedding: current ? (metadata, installID) : nil)
            endLoad()
            applyDeferredNotice()
            if !current {
                try await unloadIncompatibleResident(explicit: true)
                released = nil
                try countReload(model.reference, reloads: &reloads)
                continue
            }
            if resident != nil {
                setLifetime(prepared.lifetime)
                return (model.reference, contextLimit, reloads, loadDuration)
            }
        }
    }

    private func unloadIncompatibleResident(explicit: Bool = false) async throws {
        do {
            try await unloadResident(explicit: explicit)
        } catch {
            await shutDownBrokenResident()
            throw error
        }
    }

    private func prepare(_ pending: Pending, reloads: inout Int) async throws {
        let prepared = pending.request
        let request = prepared.request
        if let failedLoad { throw failedLoad.error }
        if let resident,
           resident.model.reference != request.model.reference || resident.maxSeq < prepared.maxSeq
            || resident.trace != request.trace || resident.traceMB != request.traceMB
            || resident.kernels != request.kernels || resident.workerResultModel != nil || resident.embedding != nil
            || resident.audioInstallID != nil {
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
                info = try await load(request.model.reference, options: options, on: engine)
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
                traceMB: request.traceMB, kernels: request.kernels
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

    private func prepareWorkerResult(
        _ model: SchedulerModel, kind: WorkerResultModel, lifetime: Lifetime,
        cancellation: CancellationFlag, validateInstall: (@Sendable () async throws -> Void)? = nil,
        reloads: inout Int
    ) async throws {
        if let failedLoad { throw failedLoad.error }
        if let validateInstall {
            do {
                try await validateInstall()
            } catch {
                try checkImagePreparationCancellation(cancellation)
                if resident?.model.reference == model.reference, resident?.workerResultModel == kind {
                    await shutDownBrokenResident()
                }
                throw error
            }
            try checkImagePreparationCancellation(cancellation)
        }
        if let resident, resident.model.reference != model.reference || resident.workerResultModel != kind {
            try await unloadIncompatibleResident()
        }
        if shutdownRequested.isCanceled || active?.canceled == true || cancellation.isCanceled { return }
        while resident == nil {
            let engine = await engineForLoad(model.reference)
            guard !shutdownRequested.isCanceled, active?.canceled == false, !cancellation.isCanceled else { return }
            if let validateInstall {
                try await validateInstall()
                try checkImagePreparationCancellation(cancellation)
            }
            let options = kind.loadOptions(deviceID: id)
            let info: LoadInfo
            let loadEngineID = engineID
            let previousRelease = released
            try beginLoad(model.reference, continuation: nil, reloads: &reloads)
            do {
                info = try await loadWorkerResult(model.reference, options: options, on: engine, validateInstall: validateInstall)
            } catch {
                endLoad()
                if retryInterruptedReload(error, previous: previousRelease, model: model.reference) { continue }
                await cleanUpFailedLoad(model.reference, engine: engine, engineID: loadEngineID, loadError: error)
                throw error
            }
            guard !shutdownRequested.isCanceled else { return }
            workerProcess = info.workerProcess
            resident = Resident(
                model: model, maxSeq: info.maxSeq, trace: false,
                traceMB: 0, kernels: false, workerResultModel: kind
            )
            endLoad()
            applyDeferredNotice()
            if resident == nil { continue }
            setLifetime(lifetime)
        }
        resident?.model = model
        setLifetime(lifetime)
    }

    private func checkImagePreparationCancellation(_ cancellation: CancellationFlag) throws {
        try Task.checkCancellation()
        guard !shutdownRequested.isCanceled, active?.canceled == false, !cancellation.isCanceled else {
            throw CancellationError()
        }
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
            if error is EngineUnloadExitUnconfirmed {
                closeEngine(.exitUnconfirmed)
                failedLoad = nil
                return
            }
            if Task.isCancelled {
                await shutDownBrokenResident()
                failedLoad = nil
                return
            }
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

    private func unloadResident(
        retryImmediately: Bool = true, explicit: Bool = false, acceptRelease: Bool = false
    ) async throws {
        guard !shutdownRequested.isCanceled else { throw SchedulerError.cancelledByShutdown }
        guard resident != nil, let engine else { return }
        unloading = resident?.model.reference
        var unloaded = false
        defer {
            unloading = nil
            if unloaded {
                // A released frame can precede the unload acknowledgment.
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
            // The exit notice proves the device is free. The defer applies the release record.
            if try unloadConfirmed(after: error, acceptRelease: acceptRelease) { return }
            guard !shutdownRequested.isCanceled, retryImmediately else { throw error }
            do {
                try await engine.unload()
            } catch let retryError {
                if try unloadConfirmed(after: retryError, acceptRelease: acceptRelease) { return }
                throw error
            }
        }
        unloaded = true
    }

    private func unloadConfirmed(after error: any Error, acceptRelease: Bool) throws -> Bool {
        if error is EngineUnloadExitUnconfirmed {
            closeEngine(.exitUnconfirmed)
            throw SchedulerError.workerExitUnconfirmed(id)
        }
        return deferredNotices.contains { notice in
            guard notice.workerProcess == workerProcess else { return false }
            switch notice {
            case .exited: return true
            case .released: return acceptRelease
            case .status: return false
            }
        }
    }

    private func shutDownBrokenResident() async {
        guard !shutdownRequested.isCanceled else { return }
        closingBrokenResident = true
        await closeEngine(.forced)?.value
        closingBrokenResident = false
    }

    @discardableResult
    private func closeEngine(_ mode: EngineClose = .graceful) -> Task<Void, Never>? {
        guard let engine else { return nil }
        // A release notice can clear the resident while its unload is still pending.
        let dispatchedModel = self.dispatchedModel
        self.engine = nil
        self.dispatchedModel = nil
        workerProcess = nil
        let closingID = engineID ?? UUID()
        engineID = nil
        deferredNotices.removeAll()
        resident = nil
        expiryRetry = nil
        if mode == .exitUnconfirmed {
            return waitForUnconfirmedWorker(engine, closingID: closingID, model: dispatchedModel)
        }
        // Keep the engine reachable for a forced shutdown until its process or device is gone.
        let task = Task { [weak self] in
            if mode == .forced {
                guard await engine.forceShutdown() else {
                    let heldModel = if let worker = engine as? any WorkerLoadIdentity {
                        await worker.dispatchedModel
                    } else {
                        dispatchedModel
                    }
                    await self?.waitForUnconfirmedWorker(engine, closingID: closingID, model: heldModel)
                    return
                }
            } else {
                await engine.shutdown()
            }
            await self?.didCloseEngine(closingID)
        }
        closingEngines[closingID] = (engine, task)
        return task
    }

    @discardableResult
    private func waitForUnconfirmedWorker(_ engine: any Engine, closingID: UUID, model: ModelRef?) -> Task<Void, Never> {
        unconfirmedWorkerExit = (closingID, model)
        failQueuedWork(.workerExitUnconfirmed(id))
        let task = Task { [weak self] in
            await engine.shutdown()
            if let worker = engine as? any WorkerLoadIdentity, await !worker.hasConfirmedExit { return }
            await self?.didCloseEngine(closingID)
        }
        closingEngines[closingID] = (engine, task)
        return task
    }

    private func didCloseEngine(_ closingID: UUID) {
        closingEngines.removeValue(forKey: closingID)
        if unconfirmedWorkerExit?.id == closingID { unconfirmedWorkerExit = nil }
    }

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

    private func load(_ model: ModelRef, options: LoadOptions, on engine: any Engine) async throws -> LoadInfo {
        dispatchedModel = model
        return try await engine.load(model, options)
    }

    private func loadWorkerResult(
        _ model: ModelRef, options: LoadOptions, on engine: any Engine,
        validateInstall: (@Sendable () async throws -> Void)?
    ) async throws -> LoadInfo {
        let info: LoadInfo
        do {
            info = try await load(model, options: options, on: engine)
        } catch {
            if let validateInstall {
                try Task.checkCancellation()
                try await validateInstall()
            }
            throw error
        }
        if let validateInstall {
            try Task.checkCancellation()
            try await validateInstall()
        }
        return info
    }

    private func beginLoad(
        _ model: ModelRef, continuation: AsyncThrowingStream<SchedulerEvent, any Error>.Continuation?, reloads: inout Int
    ) throws {
        let previous = released
        let reload = previous?.reference == model
        if reload { try countReload(model, reloads: &reloads) }
        released = nil
        loading = LoadingSnapshot(model: model.name, chip: id, since: Date(), reload: reload, detail: nil)
        loadContinuation = continuation
        if reload, let previous {
            logger.info("Reloading \(model.name) on chip \(id) (released at \(previous.snapshot.releasedAt.ISO8601Format()): \(previous.snapshot.reason)).")
            continuation?.yield(.reloading)
        }
    }

    private func countReload(_ model: ModelRef, reloads: inout Int) throws {
        guard reloads < 2 else { throw SchedulerError.tooManyReleases(model.name) }
        reloads += 1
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
