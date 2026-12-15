// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
public enum WorkerEngineError: Error, Sendable, CustomStringConvertible {
    case worker(kind: String, message: String, param: String?)
    case replyTooLarge(String)
    case protocolViolation(String)
    case alreadyGenerating
    case helloTimedOut(Duration)
    case shutdownTimedOut(Duration)
    case cancellationTimedOut(Duration)
    case unloadTimedOut(Duration)
    case releaseAcknowledgmentTimedOut(Duration)
    case closed
    case launchFailed(String)
    case exitUnconfirmed(String)
    case exited(status: String, stderr: [String], detail: String?)

    var requiresImmediateTermination: Bool {
        switch self {
        case .cancellationTimedOut, .unloadTimedOut, .releaseAcknowledgmentTimedOut: true
        default: false
        }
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
        case .unloadTimedOut(let timeout): "worker did not reply to unload within \(timeout)"
        case .releaseAcknowledgmentTimedOut(let timeout): "released request did not send its terminal error within \(timeout)"
        case .closed: "the worker is closed"
        case .launchFailed(let message): "could not run worker: \(message)"
        case .exitUnconfirmed(let message): "could not confirm worker exit: \(message)"
        case .exited(let status, let stderr, let detail):
            "worker exited (\(status))" + (detail.map { ": \($0)" } ?? "")
                + (stderr.isEmpty ? "" : "\nlast stderr lines:\n" + stderr.joined(separator: "\n"))
        }
    }
}
