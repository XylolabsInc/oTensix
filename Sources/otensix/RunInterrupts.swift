// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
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
    private var committed = false
    private var stagingPath: String?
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

    func commit(_ data: Data, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".otensix-image-\(UUID())")
        let path = staging.path
        let output = try lock.withLock {
            guard !interrupted, !isTerminating else { throw CancellationError() }
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
            }
            stagingPath = path
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        defer {
            _ = unlink(path)
            lock.withLock { stagingPath = nil }
        }
        try output.write(contentsOf: data)
        try output.close()
        try lock.withLock {
            guard !interrupted, !isTerminating else { throw CancellationError() }
            guard rename(path, destination.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
            }
            committed = true
        }
    }

    private func receive() {
        enum Action { case none, shutdown, kill(stagingPath: String?) }
        let action: Action = lock.withLock {
            if committed { return .none }
            if isTerminating || stoppingAfterInterrupt { return .kill(stagingPath: stagingPath) }
            if active {
                if interrupted { return .kill(stagingPath: stagingPath) }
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
        case .kill(let stagingPath):
            if let stagingPath { _ = unlink(stagingPath) }
            killWorker()
            _exit(130)
        }
    }
}
