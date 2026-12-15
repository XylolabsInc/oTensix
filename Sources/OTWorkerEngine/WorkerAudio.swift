// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
struct WorkerAudio: Sendable {
    let number: UInt64
    let expected: ReplyType
    let reportsStart: Bool
    let continuation: CheckedContinuation<WorkerReply, any Error>
    var started = false
    var cancelSent = false

    var id: String { "r\(number)" }
}
