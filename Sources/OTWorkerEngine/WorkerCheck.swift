// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation

public struct WorkerCheckResult: Sendable, Equatable {
    public let target: WorkerTarget
    public let version: String?

    public init(target: WorkerTarget, version: String?) {
        self.target = target
        self.version = version
    }

    public var logMessage: String {
        switch target {
        case .python(let python):
            if let version {
                "Worker Python: \(python) (tensix-runner \(version))"
            } else {
                "Worker Python: \(python)"
            }
        case .command:
            if let version {
                "Worker command: \(target.displayName) (\(version))"
            } else {
                "Worker command: \(target.displayName)"
            }
        }
    }
}

public struct WorkerCheckError: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
    public let message: String
    public let exitCode: Int32?
    public let tailLines: [String]

    public init(message: String, exitCode: Int32? = nil, tailLines: [String] = []) {
        self.message = message
        self.exitCode = exitCode
        self.tailLines = tailLines
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

public enum WorkerCheck {
    public static let defaultTimeout: Duration = .seconds(30)

    public static func run(
        configuration: WorkerConfiguration,
        timeout: Duration = defaultTimeout
    ) async throws -> WorkerCheckResult {
        try await check(target: configuration.target, timeout: timeout)
    }

    public static func checkPython(
        _ python: String,
        timeout: Duration = defaultTimeout
    ) async throws -> String {
        let result = try await check(target: .python(python), timeout: timeout)
        guard let version = result.version, !version.isEmpty else {
            throw failure(target: .python(python), detail: "did not print tensix_runner version", exitCode: 1, tailLines: [])
        }
        return version
    }

    public static func check(
        target: WorkerTarget,
        timeout: Duration = defaultTimeout
    ) async throws -> WorkerCheckResult {
        let result: CommandResult
        do {
            result = try await CommandRunner.run(
                executable: target.checkExecutable,
                arguments: target.checkArguments,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw failure(target: target, detail: errorLine(error), exitCode: nil, tailLines: [])
        }

        if result.timedOut {
            throw failure(
                target: target,
                detail: "timed out after \(formatDuration(timeout))",
                exitCode: nil,
                tailLines: result.tailLines
            )
        }

        guard let status = result.status, status.isSuccess else {
            let detail = result.lastStderrLine
                ?? result.lastStdoutLine
                ?? result.status?.summary
                ?? "check failed"
            throw failure(
                target: target,
                detail: sanitizeOneLine(detail),
                exitCode: result.status?.exitCode,
                tailLines: result.tailLines
            )
        }

        switch target {
        case .python:
            guard let rawVersion = result.lastStdoutLine else {
                throw failure(
                    target: target,
                    detail: "did not print tensix_runner version",
                    exitCode: 1,
                    tailLines: result.tailLines
                )
            }
            let version = sanitizeOneLine(rawVersion)
            guard !version.isEmpty else {
                throw failure(
                    target: target,
                    detail: "did not print tensix_runner version",
                    exitCode: 1,
                    tailLines: result.tailLines
                )
            }
            return WorkerCheckResult(target: target, version: version)
        case .command:
            let version = result.lastStdoutLine.map { sanitizeOneLine($0) }.flatMap { $0.isEmpty ? nil : $0 }
            return WorkerCheckResult(target: target, version: version)
        }
    }

    private static func failure(
        target: WorkerTarget,
        detail: String,
        exitCode: Int32?,
        tailLines: [String]
    ) -> WorkerCheckError {
        let message: String
        switch target {
        case .python(let python):
            message = "otensix: worker Python \(python) failed check: \(detail); "
                + "run \"otensix setup\" or set OTENSIX_PYTHON"
        case .command:
            message = "otensix: worker command \"\(target.displayName)\" failed --check: \(detail); "
                + "check OTENSIX_WORKER_COMMAND or config.json"
        }
        return WorkerCheckError(message: message, exitCode: exitCode, tailLines: tailLines)
    }

    private static func formatDuration(_ duration: Duration) -> String {
        if duration.components.attoseconds == 0 {
            return "\(duration.components.seconds)s"
        }
        return "\(duration)"
    }

    private static func errorLine(_ error: any Error) -> String {
        let text: String
        if let localized = error as? any LocalizedError, let description = localized.errorDescription {
            text = description
        } else {
            text = String(describing: error)
        }
        return sanitizeOneLine(text)
    }

    private static func sanitizeOneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
