// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Dispatch
import Foundation
import OTEngine
import OTWorkerEngine
import Synchronization
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class RunInterrupts: @unchecked Sendable {
    private let engine: OTWorkerEngine
    private let source: DispatchSourceSignal
    private let lock = NSLock()
    private let exiting = Atomic<Bool>(false)
    private var active = false
    private var interrupted = false
    private var cancellation: Task<Void, Never>?

    init(engine: OTWorkerEngine) {
        self.engine = engine
        signal(SIGINT, SIG_IGN)
        source = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "otensix.sigint"))
        source.setEventHandler { [weak self] in self?.receive() }
        source.resume()
    }

    deinit { source.cancel() }

    var isTerminating: Bool { exiting.load(ordering: .relaxed) }

    func park() async -> Never {
        await withUnsafeContinuation { (_: UnsafeContinuation<Never, Never>) in }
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

    func end() async -> Bool {
        let (wasInterrupted, pending) = lock.withLock {
            active = false
            let pending = cancellation
            cancellation = nil
            return (interrupted, pending)
        }
        await pending?.value
        return wasInterrupted
    }

    private func receive() {
        let shouldTerminate = lock.withLock {
            if active {
                if !interrupted {
                    interrupted = true
                    cancellation = Task { [engine] in await engine.cancel() }
                }
                return false
            }
            return !exiting.exchange(true, ordering: .relaxed)
        }
        if shouldTerminate {
            Task { [engine] in
                await engine.shutdown()
                exit(130)
            }
        }
    }
}
