// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class WorkerProcessGroup: @unchecked Sendable {
    private enum State { case idle, starting, running(pid_t) }
    private let condition = NSCondition()
    private var state = State.idle
    private var killRequested = false

    func beginLaunch() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !killRequested else { return false }
        state = .starting
        return true
    }

    func set(_ processID: pid_t) {
        condition.lock()
        state = .running(processID)
        if killRequested, processID > 0 { _ = kill(-processID, SIGKILL) }
        condition.broadcast()
        condition.unlock()
    }

    func clear() {
        condition.lock()
        state = .idle
        condition.broadcast()
        condition.unlock()
    }

    func finishLaunch() {
        condition.lock()
        if case .starting = state { state = .idle }
        condition.broadcast()
        condition.unlock()
    }

    func killGroup(waitForLaunch: Bool = true) {
        condition.lock()
        defer { condition.unlock() }
        killRequested = true
        if case .running(let processID) = state, processID > 0 {
            _ = kill(-processID, SIGKILL)
        } else if waitForLaunch {
            // A launch already in progress delivers the signal from set(_:).
            while case .starting = state { condition.wait() }
        }
    }
}
