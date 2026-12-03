// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Dispatch
import Foundation
import OTWorkerEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class RunInterrupts: @unchecked Sendable {
    private let engine: OTWorkerEngine
    private let launcher: WorkerPython
    private let source: DispatchSourceSignal
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var active = false
    private var interrupted = false
    private var cancellation: Task<Void, Never>?

    init(engine: OTWorkerEngine, launcher: WorkerPython) {
        self.engine = engine
        self.launcher = launcher
        signal(SIGINT, SIG_IGN)
        source = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "otensix.sigint"))
        source.setEventHandler { [weak self] in self?.receive() }
        source.resume()
    }

    deinit { source.cancel() }

    func begin() {
        lock.withLock {
            generation &+= 1
            active = true
            interrupted = false
        }
    }

    func end() async -> Bool {
        let (wasInterrupted, pending) = lock.withLock {
            active = false
            let pending = cancellation
            cancellation = nil
            return (interrupted, pending)
        }
        pending?.cancel()
        await pending?.value
        return wasInterrupted
    }

    private func receive() {
        let wasActive = lock.withLock {
            guard active else { return false }
            if !interrupted {
                interrupted = true
                let number = generation
                cancellation = Task {
                    // A signal can arrive before the engine has registered the new generation.
                    while shouldCancel(number) {
                        await engine.cancel()
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
            }
            return true
        }
        guard wasActive else {
            launcher.remove()
            _exit(130)
        }
    }

    private func shouldCancel(_ number: UInt64) -> Bool {
        lock.withLock { active && interrupted && generation == number }
    }
}
