// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Dispatch
import Foundation
import OTEngine
import OTWorkerEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class RunInterrupts: @unchecked Sendable {
    private let engine: OTWorkerEngine
    private let source: DispatchSourceSignal
    private let lock = NSLock()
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

    func begin(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, any Error> {
        lock.withLock {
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
        let wasActive = lock.withLock {
            guard active else { return false }
            if !interrupted {
                interrupted = true
                cancellation = Task { [engine] in await engine.cancel() }
            }
            return true
        }
        if !wasActive { _exit(130) }
    }
}
