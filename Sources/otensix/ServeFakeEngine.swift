// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTEngine
import OTPrompt
import Synchronization

actor ServeFakeEngine: Engine {
    private enum GenerationError: Error, CustomStringConvertible {
        case alreadyGenerating
        case unreadableImage

        var description: String {
            switch self {
            case .alreadyGenerating: "the fake engine is already generating"
            case .unreadableImage: "the fake engine could not read the input image"
            }
        }
    }

    private let generation = Mutex<(id: UUID, task: Task<Void, Never>)?>(nil)
    private var loadTask: Task<LoadInfo, any Error>?
    private var forecastTask: Task<ForecastResult, any Error>?
    private var plain: [UInt32] = []
    private var thinking: [UInt32] = []
    private var thinkingSuffix: [UInt32] = []

    func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        try await waitForWork()
        let task = Task { try await loadScript(model, options) }
        loadTask = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func loadScript(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        defer { loadTask = nil }
        if let feature = options.requiresAudio { throw AudioFeatureUnavailable(feature) }
        let device = DeviceInfo(arch: "fake", grid: [], dramBanks: 0, l1Bytes: 0, simulator: false)
        if options.requiresForecast {
            try Task.checkCancellation()
            return LoadInfo(family: "chronos3", maxSeq: ForecastLimits.maxSeriesLength, seconds: 0, device: device)
        }
        let tokenizer = try await OTPrompt(exportDirectory: URL(fileURLWithPath: model.exportDir))
        let script = "Hello across the stop boundary." + String(repeating: " more", count: 256)
        let plain = try tokenizer.encode(script)
        let thinking = try tokenizer.encode("<think>Check the answer.</think>" + script)
        let rendered = try tokenizer.chatPrompt([["role": "user", "content": "Hello"]], thinking: true)
        let thinkingSuffix = Array(try tokenizer.encode(rendered).suffix(3))
        try Task.checkCancellation()
        self.plain = plain
        self.thinking = thinking
        self.thinkingSuffix = thinkingSuffix
        return LoadInfo(family: "fake", maxSeq: options.maxSeq, seconds: 0, device: device)
    }

    nonisolated func generate(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, any Error> {
        let (stream, output) = AsyncThrowingStream<TokenEvent, any Error>.makeStream()
        let id = UUID()
        let task = generation.withLock { active -> Task<Void, Never>? in
            if let active, !active.task.isCancelled { return nil }
            let previous = active?.task
            let task = Task {
                await previous?.value
                await self.runGeneration(id, ids, params, output)
            }
            active = (id, task)
            return task
        }
        guard let task else {
            output.finish(throwing: GenerationError.alreadyGenerating)
            return stream
        }
        output.onTermination = { @Sendable termination in
            if case .cancelled = termination { task.cancel() }
        }
        return stream
    }

    private func runGeneration(
        _ id: UUID, _ ids: [UInt32], _ params: GenerateParams,
        _ output: AsyncThrowingStream<TokenEvent, any Error>.Continuation
    ) async {
        if let loadTask { _ = await loadTask.result }
        let script = scriptedTokens(for: ids)
        let count = min(script.count, params.maxNew)
        let failure: (any Error)?
        print("fake start \(Date.now.timeIntervalSince1970) max_new=\(params.maxNew)")
        do {
            try Task.checkCancellation()
            if let path = params.image {
                let readable = FileManager.default.isReadableFile(atPath: path)
                print("fake image \(path) readable=\(readable)")
                guard readable else { throw GenerationError.unreadableImage }
            }
            for token in script.prefix(count) {
                try await Task.sleep(for: .milliseconds(35))
                output.yield(.token(token))
            }
            print("fake finish \(Date.now.timeIntervalSince1970) max_new=\(params.maxNew)")
            failure = nil
        } catch {
            print("fake cancel \(Date.now.timeIntervalSince1970) max_new=\(params.maxNew)")
            failure = error
        }
        generation.withLock { active in
            if active?.id == id { active = nil }
        }
        if failure == nil {
            output.yield(.done(.init(reason: .length, nPrompt: ids.count, nNew: count,
                                     prefillS: 0.01, decodeS: Double(count) * 0.035, cpuS: 0)))
        }
        output.finish(throwing: failure)
    }

    func forecast(_ params: ForecastParams) async throws -> ForecastResult {
        try await waitForWork()
        let task = Task<ForecastResult, any Error> {
            try await Task.sleep(for: .milliseconds(35))
            try Task.checkCancellation()
            let levels = [0.001, 0.005] + (1...99).map { Double($0) / 100.0 } + [0.995, 0.999]
            let quantiles = params.series.map { row in
                let base = row.compactMap { $0 }.last ?? 0.0
                return levels.map { level in
                    Array(repeating: base + level, count: params.horizon)
                }
            }
            let mean = params.series.map { row in
                let base = row.compactMap { $0 }.last ?? 0.0
                return Array(repeating: base + 0.5, count: params.horizon)
            }
            return ForecastResult(levels: levels, quantiles: quantiles, mean: mean, seconds: 0.035)
        }
        forecastTask = task
        defer { forecastTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func unload() async throws {
        try await waitForWork()
        plain.removeAll()
        thinking.removeAll()
        thinkingSuffix.removeAll()
    }

    func shutdown() async {
        loadTask?.cancel()
        forecastTask?.cancel()
        generation.withLock { $0?.task.cancel() }
        // Finish unloading even if the caller is canceled.
        _ = await Task { try await unload() }.result
    }

    private func waitForWork() async throws {
        while true {
            try Task.checkCancellation()
            if let loadTask {
                _ = await loadTask.result
            } else if let forecastTask {
                _ = await forecastTask.result
            } else if let active = generation.withLock({ $0 }) {
                await active.task.value
            } else {
                return
            }
        }
    }

    private func scriptedTokens(for ids: [UInt32]) -> [UInt32] {
        ids.suffix(thinkingSuffix.count).elementsEqual(thinkingSuffix) ? thinking : plain
    }
}
