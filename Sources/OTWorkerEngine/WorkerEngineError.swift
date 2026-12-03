public enum WorkerEngineError: Error, Sendable, CustomStringConvertible {
    case worker(kind: String, message: String)
    case protocolViolation(String)
    case alreadyGenerating
    case cancellationTimedOut(Duration)
    case closed
    case launchFailed(String)
    case exited(status: String, stderr: [String], detail: String?)

    public var description: String {
        switch self {
        case .worker(let kind, let message): "worker error (\(kind)): \(message)"
        case .protocolViolation(let message): "worker protocol error: \(message)"
        case .alreadyGenerating: "the worker is already generating"
        case .cancellationTimedOut(let timeout): "worker did not finish cancellation within \(timeout); worker killed"
        case .closed: "the worker is closed"
        case .launchFailed(let message): "could not run worker: \(message)"
        case .exited(let status, let stderr, let detail):
            "worker exited (\(status))" + (detail.map { ": \($0)" } ?? "")
                + (stderr.isEmpty ? "" : "\nlast stderr lines:\n" + stderr.joined(separator: "\n"))
        }
    }
}
