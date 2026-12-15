// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine
import Synchronization

public struct SchedulerModel: Sendable, Equatable {
    public let reference: ModelRef
    public let sizeBytes: UInt64

    public init(_ reference: ModelRef, sizeBytes: UInt64) {
        self.reference = reference
        self.sizeBytes = sizeBytes
    }
}

public struct SchedulerRequest: Sendable {
    public let model: SchedulerModel
    public let ids: [UInt32]
    public let params: GenerateParams
    public let numCtx: Int
    public let trace: Bool
    public let traceMB: Int
    public let kernels: Bool
    public let keepAlive: KeepAlive

    public init(
        model: SchedulerModel, ids: [UInt32], params: GenerateParams, numCtx: Int,
        trace: Bool = false, traceMB: Int = 0, kernels: Bool = false,
        keepAlive: KeepAlive = .defaultValue
    ) {
        self.model = model
        self.ids = ids
        self.params = params
        self.numCtx = numCtx
        self.trace = trace
        self.traceMB = traceMB
        self.kernels = kernels
        self.keepAlive = keepAlive
    }
}

public struct SchedulerForecastRequest: Sendable {
    public let model: SchedulerModel
    public let params: ForecastParams
    public let keepAlive: KeepAlive

    public init(
        model: SchedulerModel, params: ForecastParams, keepAlive: KeepAlive = .defaultValue
    ) {
        self.model = model
        self.params = params
        self.keepAlive = keepAlive
    }
}

package struct SchedulerImageRequest: Sendable {
    let model: SchedulerModel
    let family: ImageModelFamily
    let installID: String
    let params: ImageGenerationParams
    let keepAlive: KeepAlive
    let validateInstall: @Sendable () async throws -> Void

    package init(
        model: SchedulerModel, family: ImageModelFamily, installID: String,
        params: ImageGenerationParams, keepAlive: KeepAlive,
        validateInstall: @escaping @Sendable () async throws -> Void
    ) {
        self.model = model
        self.family = family
        self.installID = installID
        self.params = params
        self.keepAlive = keepAlive
        self.validateInstall = validateInstall
    }
}

package final class SchedulerImageResult: Sendable {
    package let image: ImageGenerationResult
    private let didRelease: @Sendable () -> Void

    init(_ image: ImageGenerationResult, didRelease: @escaping @Sendable () -> Void) {
        self.image = image
        self.didRelease = didRelease
    }

    deinit { didRelease() }
}

public enum SchedulerEvent: Sendable, Equatable {
    /// Positions start at one and can change when another queued request is canceled.
    case queued(position: Int)
    case reloading
    case loadStatus(String)
    case loaded(LoadInfo, seconds: Double)
    case engine(TokenEvent)
}

public struct ModelSnapshot: Sendable, Equatable {
    public let model: String
    public let chip: Int
    public let maxSeq: Int
    public let trace: Bool
    public let sizeBytes: UInt64
    public let expiresAt: Date?
}

public struct LoadingSnapshot: Sendable, Equatable {
    public let model: String
    public let chip: Int
    public let since: Date
    public let reload: Bool
    public var detail: String?
}

public struct ReleasedSnapshot: Sendable, Equatable {
    public let model: String
    public let chip: Int
    public let releasedAt: Date
    public let reason: String
}

public struct SchedulerSnapshot: Sendable {
    public var models: [ModelSnapshot] = []
    public var loading: [LoadingSnapshot] = []
    public var released: [ReleasedSnapshot] = []
}

public enum SchedulerError: Error, Sendable, Equatable, CustomStringConvertible {
    case noDevices
    case duplicateDevice(Int)
    case invalidNumCtx(Int)
    case invalidKeepAlive(String)
    case insufficientMaxSeq(requested: Int, actual: Int)
    case tooManyReleases(String)
    case workerExitUnconfirmed(Int)
    case shuttingDown
    case cancelledByShutdown

    public var description: String {
        switch self {
        case .noDevices: "no devices were supplied"
        case .duplicateDevice(let chip): "duplicate device id: \(chip)"
        case .invalidNumCtx(let value): "invalid num_ctx: \(value)"
        case .invalidKeepAlive(let value): "invalid keep_alive: \(value)"
        case .insufficientMaxSeq(let requested, let actual):
            "engine loaded max_seq \(actual), requested at least \(requested)"
        case .tooManyReleases(let model): "model \(model) was released repeatedly; reload limit of 2 reached"
        case .workerExitUnconfirmed(let chip): "chip \(chip) is unavailable because the previous worker has not exited"
        case .shuttingDown: "server is shutting down"
        case .cancelledByShutdown: "request canceled"
        }
    }
}

final class CancellationFlag: Sendable {
    private let state = Mutex(false)

    func cancel() { state.withLock { $0 = true } }
    var isCanceled: Bool { state.withLock { $0 } }
}

public actor Scheduler {
    public typealias EngineFactory = @Sendable (Int, ModelRef) -> any Engine

    private let chips: [Chip]
    private let shutdownRequested: CancellationFlag
    private var routing = false
    private var routingWaiters: [CheckedContinuation<Void, Never>] = []

    public init(deviceIDs: [Int], engineFactory: @escaping EngineFactory) throws {
        guard !deviceIDs.isEmpty else { throw SchedulerError.noDevices }
        var seen = Set<Int>()
        for id in deviceIDs where !seen.insert(id).inserted {
            throw SchedulerError.duplicateDevice(id)
        }
        let contextLimits = ModelContextLimits()
        let shutdownRequested = CancellationFlag()
        self.shutdownRequested = shutdownRequested
        self.chips = deviceIDs.map {
            Chip(id: $0, factory: engineFactory, contextLimits: contextLimits, shutdownRequested: shutdownRequested)
        }
    }

    public nonisolated var isShuttingDown: Bool { shutdownRequested.isCanceled }

    public nonisolated func stopAcceptingRequests() { shutdownRequested.cancel() }

    public func shutdown() async {
        stopAcceptingRequests()
        await withTaskGroup(of: Void.self) { group in
            for chip in chips { group.addTask { await chip.shutdown() } }
        }
    }

    public func forceShutdown() async {
        stopAcceptingRequests()
        await withTaskGroup(of: Void.self) { group in
            for chip in chips { group.addTask { await chip.forceShutdown() } }
        }
    }

    public func submit(_ request: SchedulerRequest) async -> AsyncThrowingStream<SchedulerEvent, any Error> {
        let prepared: PreparedRequest
        do {
            guard !isShuttingDown else { throw SchedulerError.shuttingDown }
            prepared = try PreparedRequest(request)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }

        await acquireRouting()
        defer { releaseRouting() }
        guard !isShuttingDown else {
            return AsyncThrowingStream { $0.finish(throwing: SchedulerError.shuttingDown) }
        }
        guard let chip = await pickChip(for: request.model.reference) else {
            return AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
        }
        return await chip.enqueue(prepared)
    }

    public func forecast(_ request: SchedulerForecastRequest) async throws -> ForecastResult {
        guard !isShuttingDown else { throw SchedulerError.shuttingDown }
        let prepared = try PreparedForecast(request)
        let stream: AsyncThrowingStream<ForecastResult, any Error>
        await acquireRouting()
        do {
            defer { releaseRouting() }
            guard !isShuttingDown else { throw SchedulerError.shuttingDown }
            guard let chip = await pickChip(for: request.model.reference) else {
                throw CancellationError()
            }
            stream = await chip.enqueueForecast(prepared)
        }
        var iterator = stream.makeAsyncIterator()
        guard let result = try await iterator.next() else {
            throw CancellationError()
        }
        return result
    }

    package func generateImage(_ request: SchedulerImageRequest) async throws -> SchedulerImageResult {
        guard !isShuttingDown else { throw SchedulerError.shuttingDown }
        let prepared = PreparedImage(request: request, lifetime: try request.keepAlive.parse())
        let stream: AsyncThrowingStream<SchedulerImageResult, any Error>
        await acquireRouting()
        do {
            defer { releaseRouting() }
            guard !isShuttingDown else { throw SchedulerError.shuttingDown }
            guard let chip = await pickChip(for: request.model.reference) else { throw CancellationError() }
            stream = await chip.enqueueImage(prepared)
        }
        var iterator = stream.makeAsyncIterator()
        guard let result = try await iterator.next() else { throw CancellationError() }
        return result
    }

    package func audio(_ request: SchedulerAudioRequest) async throws -> SchedulerAudioResult {
        guard !isShuttingDown else { throw SchedulerError.shuttingDown }
        let prepared = PreparedAudio(request: request, lifetime: try request.keepAlive.parse())
        await acquireRouting()
        guard !isShuttingDown else {
            releaseRouting()
            throw SchedulerError.shuttingDown
        }
        guard let chip = await pickChip(for: request.model) else {
            releaseRouting()
            throw CancellationError()
        }
        let id = UUID()
        let cancellation = CancellationFlag()
        // Keep the caller's WAV files alive until queued work is removed or the worker stops using them.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task {
                    await chip.enqueueAudio(prepared, id: id, cancellation: cancellation, continuation: continuation)
                    releaseRouting()
                }
            }
        } onCancel: {
            cancellation.cancel()
            Task { await chip.cancel(id) }
        }
    }

    package func embed(_ request: SchedulerEmbeddingRequest) async throws -> SchedulerEmbeddingResult {
        guard !isShuttingDown else { throw SchedulerError.shuttingDown }
        let prepared = try PreparedEmbedding(request)
        let stream: AsyncThrowingStream<SchedulerEmbeddingResult, any Error>
        await acquireRouting()
        do {
            defer { releaseRouting() }
            guard !isShuttingDown else { throw SchedulerError.shuttingDown }
            guard let chip = await pickChip(for: request.model) else {
                throw CancellationError()
            }
            stream = await chip.enqueueEmbedding(prepared)
        }
        var iterator = stream.makeAsyncIterator()
        guard let result = try await iterator.next() else {
            throw CancellationError()
        }
        return result
    }

    private func pickChip(for model: ModelRef) async -> Chip? {
        if Task.isCancelled { return nil }
        var states: [Chip.RoutingState] = []
        for chip in chips { states.append(await chip.routingState()) }
        if Task.isCancelled { return nil }
        let healthy = states.indices.filter { !states[$0].broken }
        let indices = healthy.isEmpty ? Array(states.indices) : healthy
        let index = indices.first(where: { states[$0].model == model })
            ?? indices.first(where: { states[$0].releasedModel == model })
            ?? indices.first(where: { states[$0].requestedModel == model })
            ?? indices.first(where: { states[$0].idle })
            ?? indices.min(by: { states[$0].queued < states[$1].queued })!
        return chips[index]
    }

    /// Waits for earlier requests on each chip before unloading the named model.
    public func unload(_ model: String) async throws {
        guard !isShuttingDown else { throw SchedulerError.shuttingDown }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for chip in chips {
                group.addTask { try await chip.unload(model) }
            }
            try await group.waitForAll()
        }
    }

    public func ps() async -> [ModelSnapshot] {
        await snapshot().models
    }

    public func snapshot() async -> SchedulerSnapshot {
        var result = SchedulerSnapshot()
        for chip in chips {
            let state = await chip.snapshot()
            if let model = state.model { result.models.append(model) }
            if let loading = state.loading { result.loading.append(loading) }
            if let released = state.released { result.released.append(released) }
        }
        return result
    }

    private func acquireRouting() async {
        if !routing {
            routing = true
            return
        }
        await withCheckedContinuation { routingWaiters.append($0) }
    }

    private func releaseRouting() {
        if routingWaiters.isEmpty {
            routing = false
        } else {
            routingWaiters.removeFirst().resume()
        }
    }
}

final class ModelContextLimits: Sendable {
    private let limits = Mutex<[ModelRef: Int]>([:])

    func maximum(for model: ModelRef) -> Int? {
        limits.withLock { $0[model] }
    }

    func record(_ maximum: Int, for model: ModelRef) {
        limits.withLock { $0[model] = min($0[model] ?? maximum, maximum) }
    }
}

struct PreparedRequest: Sendable {
    let request: SchedulerRequest
    let maxSeq: Int
    let lifetime: Lifetime

    init(_ request: SchedulerRequest) throws {
        guard request.numCtx > 0, request.numCtx <= Int.max - 31 else {
            throw SchedulerError.invalidNumCtx(request.numCtx)
        }
        self.request = request
        self.maxSeq = ((request.numCtx + 31) / 32) * 32
        self.lifetime = try request.keepAlive.parse()
    }
}

struct PreparedForecast: Sendable {
    let request: SchedulerForecastRequest
    let lifetime: Lifetime

    init(_ request: SchedulerForecastRequest) throws {
        self.request = request
        self.lifetime = try request.keepAlive.parse()
    }
}

struct PreparedImage: Sendable {
    let request: SchedulerImageRequest
    let lifetime: Lifetime
}
