// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
struct WorkerAudio: Sendable {
    let number: UInt64
    let expected: ReplyType
    let reportsStart: Bool
    let continuation: CheckedContinuation<WorkerReply, any Error>
    var started = false
    var cancelSent = false

    var id: String { "r\(number)" }
}
