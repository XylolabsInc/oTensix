// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Synchronization

final class WorkerInput: Sendable {
    final class Write: Sendable {
        fileprivate let started = Atomic(false)
        var mayHaveReachedWorker: Bool { started.load(ordering: .relaxed) }
    }

    struct Command: Sendable {
        let frame: [UInt8]
        let write = Write()
    }

    enum State { case open, finishing, aborted }

    private let state = Mutex(State.open)
    private let continuation: AsyncStream<Command>.Continuation
    let stream: AsyncStream<Command>

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    @discardableResult
    func enqueue(_ frame: [UInt8]) -> Write? {
        state.withLock { state in
            guard state == .open else { return nil }
            let command = Command(frame: frame)
            guard case .enqueued = continuation.yield(command) else { return nil }
            return command.write
        }
    }

    func beginWriting(_ command: Command) -> Bool {
        state.withLock { state in
            guard state != .aborted else { return false }
            // Once the writer claims a frame, the worker may receive bytes from it.
            command.write.started.store(true, ordering: .relaxed)
            return true
        }
    }

    func finish() {
        state.withLock { state in
            guard state == .open else { return }
            state = .finishing
            continuation.finish()
        }
    }

    func abort() {
        state.withLock { state in
            state = .aborted
            continuation.finish()
        }
    }
}
