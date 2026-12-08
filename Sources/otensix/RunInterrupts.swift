// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Dispatch
import Foundation
import OTEngine
import Synchronization
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class RunInterrupts: @unchecked Sendable {
    private let engine: any Engine
    private let cancelGeneration: @Sendable () async -> Void
    private let killWorker: @Sendable () -> Void
    private let exitAfterGeneration: Bool
    private let source: DispatchSourceSignal
    private let lock = NSLock()
    private let exiting = Atomic<Bool>(false)
    private var active = false
    private var interrupted = false
    private var stoppingAfterInterrupt = false
    private var cancellation: Task<Void, Never>?
    private var cancelTask: (@Sendable () -> Void)?

    init(
        engine: any Engine, exitAfterGeneration: Bool,
        cancel: @escaping @Sendable () async -> Void, kill: @escaping @Sendable () -> Void = {}
    ) {
        self.engine = engine
        self.exitAfterGeneration = exitAfterGeneration
        cancelGeneration = cancel
        killWorker = kill
        signal(SIGINT, SIG_IGN)
        source = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "otensix.sigint"))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            for _ in 0..<self.source.data { self.receive() }
        }
        source.resume()
    }

    deinit { source.cancel() }

    var isTerminating: Bool { exiting.load(ordering: .relaxed) }

    func park() async -> Never {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        fatalError("The interrupt wait was resumed.")
    }

    func begin(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, any Error>? {
        lock.withLock {
            guard !isTerminating else { return nil }
            let stream = engine.generate(ids, params)
            active = true
            interrupted = false
            return stream
        }
    }

    func beginForecast(_ params: ForecastParams) -> Task<ForecastResult, any Error>? {
        beginTask { try await $0.forecast(params) }
    }

    func beginTask<Value: Sendable>(
        _ operation: @escaping @Sendable (any Engine) async throws -> Value
    ) -> Task<Value, any Error>? {
        lock.withLock {
            guard !isTerminating else { return nil }
            let task = Task { [engine] in try await operation(engine) }
            active = true
            interrupted = false
            cancelTask = { task.cancel() }
            return task
        }
    }

    func end() async -> Bool {
        let (wasInterrupted, pending) = lock.withLock {
            active = false
            cancelTask = nil
            if exitAfterGeneration && interrupted { stoppingAfterInterrupt = true }
            let pending = cancellation
            cancellation = nil
            cancelTask = nil
            return (interrupted, pending)
        }
        await pending?.value
        return wasInterrupted
    }

    private func receive() {
        enum Action { case none, shutdown, kill }
        let action: Action = lock.withLock {
            if isTerminating || stoppingAfterInterrupt { return .kill }
            if active {
                if interrupted { return .kill }
                interrupted = true
                if let cancelTask {
                    cancelTask()
                } else {
                    cancellation = Task { [cancelGeneration] in await cancelGeneration() }
                }
                return .none
            }
            exiting.store(true, ordering: .relaxed)
            return .shutdown
        }
        switch action {
        case .none:
            break
        case .shutdown:
            Task { [engine] in
                await engine.shutdown()
                // Interactive readLine can hold a stdio lock while exit tries to flush it.
                _exit(130)
            }
        case .kill:
            killWorker()
            _exit(130)
        }
    }
}
