// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Greedy loop adapted from tensix-runner's tensix_runner/generate.py at commit 110f707.

import Dispatch
import Foundation
import OTEngine
import Synchronization
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

public final class NativeEngine: Engine {
    private typealias Stream = AsyncThrowingStream<TokenEvent, any Error>

    // Only the serial engine queue accesses the model. The Device owns a
    // separate thread for TT-NN calls, including tensor and device destruction.
    private final class ModelSlot: @unchecked Sendable {
        var model: Qwen3?
        var closed = false
    }

    private final class Generation: Sendable {
        enum Phase { case active, cancelled, terminated }
        let phase = Mutex(Phase.active)
        var isCancelled: Bool { phase.withLock { $0 != .active } }

        func cancel() {
            phase.withLock { phase in
                if phase == .active { phase = .cancelled }
            }
        }
    }

    private struct Admission {
        var closed = false
        var generation: Generation?
    }

    private let queue = DispatchQueue(label: "otensix.native")
    private let slot = ModelSlot()
    private let admission = Mutex(Admission())

    public init() {}

    public func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        if let feature = options.requiresAudio { throw AudioFeatureUnavailable(feature) }
        if options.imageFamily != nil {
            throw ImageGenerationError.invalid("Image generation requires the worker engine.", param: "model")
        }
        let cancelled = Atomic(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [slot] in
                    continuation.resume(with: Result {
                        func checkCancellation() throws {
                            if cancelled.load(ordering: .relaxed) { throw CancellationError() }
                        }

                        try checkCancellation()
                        guard !slot.closed else { throw ExportError("native engine is shut down") }
                        try OtensixConfigFile.checkNativeHostPolicy()
                        guard let deviceID = Int32(exactly: options.deviceID), deviceID >= 0 else {
                            throw ExportError("native device ID must be a nonnegative 32-bit integer")
                        }
                        guard let maxSeq = Int32(exactly: options.maxSeq), maxSeq > 0,
                              maxSeq.isMultiple(of: Int32(tensorTile))
                        else {
                            throw ExportError("native max sequence must be a positive 32-bit multiple of 32")
                        }
                        guard !options.trace, !options.kernels else {
                            throw ExportError("native Qwen3 supports eager execution without tensix-kernels")
                        }
                        guard !options.requiresForecast else {
                            throw ExportError("Chronos-3 forecasts require the worker engine. Use --engine worker.")
                        }
                        let start = DispatchTime.now()
                        let directory = URL(fileURLWithPath: model.exportDir, isDirectory: true)
                        guard !options.requiresEmbedding, !EmbeddingExport.hasMetadata(in: directory) else {
                            throw EmbeddingError("Embeddings require the worker engine.", param: "model")
                        }
                        let config = try ExportConfiguration(at: directory.appendingPathComponent("config.json"))
                        guard !config.isImageGeneration else {
                            throw ImageGenerationError.invalid("Image generation requires the worker engine.", param: "model")
                        }
                        guard !config.isQwen3VL else {
                            throw ExportError("Qwen3-VL requires the worker engine. Use --engine worker.")
                        }
                        guard !config.isChronos3 else {
                            throw ExportError("Chronos-3 requires the worker engine. Use --engine worker.")
                        }
                        let export = try Export(directory: directory, config: config)
                        guard export.modelType == "qwen3" else {
                            throw ExportError("native engine requires a Qwen3 export, found \(export.modelType ?? "unknown")")
                        }
                        try checkCancellation()
                        slot.model = nil
                        let device = try Device(id: deviceID)
                        let info = try device.info()
                        let loaded = try Qwen3(
                            export: export, device: device, maxSeq: UInt32(maxSeq), info: info,
                            checkCancellation: checkCancellation
                        )
                        try checkCancellation()
                        slot.model = loaded
                        return LoadInfo(
                            family: "qwen3", maxSeq: options.maxSeq, seconds: Self.seconds(since: start),
                            device: OTEngine.DeviceInfo(
                                arch: info.arch, grid: [Int(info.gridX), Int(info.gridY)],
                                dramBanks: Int(info.dramBanks), l1Bytes: Int(info.l1Bytes), simulator: info.simulator
                            )
                        )
                    })
                }
            }
        } onCancel: {
            cancelled.store(true, ordering: .relaxed)
        }
    }

    public func generate(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, any Error> {
        let (stream, events) = Stream.makeStream()
        guard params.image == nil else {
            events.finish(throwing: ExportError("Image prompts require the worker engine."))
            return stream
        }
        let request = Generation()
        events.onTermination = { termination in
            if case .cancelled = termination {
                request.phase.withLock { $0 = .terminated }
            }
        }
        let rejected: ExportError? = admission.withLock { state in
            guard !state.closed else { return ExportError("native engine is shut down") }
            if let active = state.generation, active.phase.withLock({ $0 != .terminated }) {
                return ExportError("native engine is already generating")
            }
            state.generation = request
            queue.async { [self] in
                let result = Result { try runGeneration(ids, params, request: request, events: events) }
                admission.withLock {
                    if $0.generation === request { $0.generation = nil }
                }
                switch result {
                case .success(let done):
                    events.yield(.done(done))
                    events.finish()
                case .failure(let error):
                    events.finish(throwing: error)
                }
            }
            return nil
        }
        if let rejected { events.finish(throwing: rejected) }
        return stream
    }

    public func forecast(_ params: ForecastParams) async throws -> ForecastResult {
        throw ExportError("Chronos-3 forecasts require the worker engine.")
    }

    public func cancel() {
        admission.withLock { $0.generation?.cancel() }
    }

    public func unload() async throws {
        await withCheckedContinuation { continuation in
            queue.async { [slot] in
                slot.model = nil
                continuation.resume()
            }
        }
    }

    public func shutdown() async {
        await withCheckedContinuation { continuation in
            admission.withLock { state in
                state.closed = true
                state.generation?.cancel()
                queue.async { [slot] in
                    slot.closed = true
                    slot.model = nil
                    continuation.resume()
                }
            }
        }
    }

    private func runGeneration(
        _ ids: [UInt32], _ params: GenerateParams, request: Generation, events: Stream.Continuation
    ) throws -> DoneInfo {
        guard let model = slot.model else { throw ExportError("no native model is loaded") }
        guard params.maxNew >= 0 else { throw ExportError("max new tokens must be nonnegative") }
        let stops = Set(params.stopIDs)
        let vocab = model.config.vocab
        guard ids.allSatisfy({ $0 < vocab }), stops.allSatisfy({ $0 < vocab }) else {
            throw ExportError("prompt and stop token IDs must be below vocabulary size \(vocab)")
        }

        if params.maxNew == 0 || request.isCancelled {
            return DoneInfo(
                reason: request.isCancelled ? .cancel : .length, nPrompt: ids.count, nNew: 0,
                prefillS: 0, decodeS: 0, cpuS: 0
            )
        }
        guard !ids.isEmpty, ids.count <= Int(model.maxSeq) else {
            throw ExportError("prompt length must be in 1...\(model.maxSeq)")
        }
        let maxNew = min(params.maxNew, Int(model.maxSeq) - ids.count + 1)
        let cpuStart = clock()
        let start = DispatchTime.now()
        let prefill: Double
        let decodeStart: DispatchTime
        var nNew = 0
        var stopped = false
        do {
            var token = try model.prefill(ids)
            decodeStart = .now()
            prefill = Self.seconds(since: start, until: decodeStart)
            while !request.isCancelled {
                if case .terminated = events.yield(.token(token)) { break }
                nNew += 1
                stopped = stops.contains(token)
                if stopped || nNew == maxNew || request.isCancelled { break }
                token = try model.decode(token, at: UInt32(ids.count + nNew - 1))
            }
        } catch {
            slot.model = nil
            throw error
        }
        return DoneInfo(
            reason: request.isCancelled ? .cancel : (stopped ? .stop : .length),
            nPrompt: ids.count, nNew: nNew, prefillS: prefill, decodeS: Self.seconds(since: decodeStart),
            cpuS: Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
        )
    }

    private static func seconds(since start: DispatchTime, until end: DispatchTime = .now()) -> Double {
        Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }
}
