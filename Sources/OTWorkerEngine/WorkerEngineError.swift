// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
public enum WorkerEngineError: Error, Sendable, CustomStringConvertible {
    case worker(kind: String, message: String, param: String?)
    case replyTooLarge(String)
    case protocolViolation(String)
    case alreadyGenerating
    case helloTimedOut(Duration)
    case shutdownTimedOut(Duration)
    case cancellationTimedOut(Duration)
    case closed
    case launchFailed(String)
    case exited(status: String, stderr: [String], detail: String?)

    var isCancellationTimeout: Bool {
        if case .cancellationTimedOut = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .worker(let kind, let message, _): "worker error (\(kind)): \(message)"
        case .replyTooLarge(let message): "worker error (internal): \(message)"
        case .protocolViolation(let message): "worker protocol error: \(message)"
        case .alreadyGenerating: "the worker is already generating"
        case .helloTimedOut(let timeout): "worker did not reply to hello within \(timeout)"
        case .shutdownTimedOut(let timeout): "worker did not exit within \(timeout) after exit or EOF"
        case .cancellationTimedOut(let timeout): "worker did not finish cancellation within \(timeout)"
        case .closed: "the worker is closed"
        case .launchFailed(let message): "could not run worker: \(message)"
        case .exited(let status, let stderr, let detail):
            "worker exited (\(status))" + (detail.map { ": \($0)" } ?? "")
                + (stderr.isEmpty ? "" : "\nlast stderr lines:\n" + stderr.joined(separator: "\n"))
        }
    }
}
