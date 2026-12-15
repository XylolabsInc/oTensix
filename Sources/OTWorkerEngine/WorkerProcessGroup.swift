// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class WorkerProcessGroup: @unchecked Sendable {
    private enum State { case idle, starting, running(pid_t) }
    private let condition = NSCondition()
    private let isolated: Bool
    private var state = State.idle
    private var killRequested = false
    private var forceRequested = false

    init(isolated: Bool) {
        self.isolated = isolated
    }

    func beginLaunch() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !killRequested else { return false }
        forceRequested = false
        state = .starting
        return true
    }

    func set(_ processID: pid_t) {
        condition.lock()
        state = .running(processID)
        if killRequested || forceRequested { signalKill(processID) }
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

    var isForceRequested: Bool {
        condition.lock()
        defer { condition.unlock() }
        return forceRequested
    }

    func forceKill() {
        condition.lock()
        defer { condition.unlock() }
        forceRequested = true
        if case .running(let processID) = state { signalKill(processID) }
    }

    func killGroup() {
        condition.lock()
        defer { condition.unlock() }
        killRequested = true
        if case .running(let processID) = state {
            signalKill(processID)
        } else {
            // A launch already in progress delivers the signal from set(_:).
            while case .starting = state { condition.wait() }
        }
    }

    private func signalKill(_ processID: pid_t) {
        if processID > 0 { _ = kill(isolated ? -processID : processID, SIGKILL) }
    }
}
