// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import OTEngine
import Synchronization

struct WorkerGeneration: Sendable {
    final class Consumer: Sendable {
        private let terminated = Atomic<Bool>(false)

        func terminate() { terminated.store(true, ordering: .relaxed) }
        var isTerminated: Bool { terminated.load(ordering: .relaxed) }
    }

    let number: UInt64
    let promptCount: Int
    let continuation: AsyncThrowingStream<TokenEvent, any Error>.Continuation
    let consumer = Consumer()
    var cancelSent = false
    var receivedToken = false

    var id: String { "r\(number)" }

    func finishBeforeSending() {
        continuation.yield(.done(DoneInfo(
            reason: .cancel, nPrompt: promptCount, nNew: 0, prefillS: 0, decodeS: 0, cpuS: 0
        )))
        continuation.finish()
    }
}
