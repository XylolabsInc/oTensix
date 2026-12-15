// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Subprocess
import Synchronization
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

public enum CommandStatus: Sendable, Equatable {
    case exited(Int32)
    case signaled(Int32)

    public var isSuccess: Bool {
        if case .exited(0) = self { return true }
        return false
    }

    public var exitCode: Int32 {
        switch self {
        case .exited(let code): code
        case .signaled(let signal): signal > 0 && signal < 128 ? 128 + signal : 1
        }
    }

    public var summary: String {
        switch self {
        case .exited(let code): "exit status \(code)"
        case .signaled(let signal): "terminated by signal \(signal)"
        }
    }
}

public struct CommandResult: Sendable, Equatable {
    public let status: CommandStatus?
    public let timedOut: Bool
    public let lastStdoutLine: String?
    public let lastStderrLine: String?
    public let stdoutWasNonEmpty: Bool
    public let tailLines: [String]
}

public enum CommandRunner {
    public static func run(
        executable executablePath: String,
        arguments: [String],
        timeout: Duration? = nil,
        maxTailLines: Int = 20
    ) async throws -> CommandResult {
        let isolateGroup = timeout != nil
        let state = RunState(maxTailLines: max(1, maxTailLines))

        let runTask = Task<TerminationStatus, any Error> {
            let executable: Executable = executablePath.contains("/")
                ? .path(.init(executablePath))
                : .name(executablePath)
            var options = PlatformOptions()
            options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(2))]
            if isolateGroup { options.processGroupID = 0 }

            let result = try await Subprocess.run(
                executable,
                arguments: Arguments(arguments),
                environment: .inherit,
                platformOptions: options,
                input: .none,
                output: .sequence,
                error: .sequence
            ) { execution in
                if isolateGroup {
                    state.storage.withLock { $0.activeProcessGroup = execution.processIdentifier.value }
                }
                defer {
                    if isolateGroup {
                        state.storage.withLock { $0.activeProcessGroup = nil }
                    }
                }
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        var lines = LineBuffer()
                        do {
                            for try await buffer in execution.standardOutput {
                                buffer.withUnsafeBytes { lines.append($0) }
                                if !lines.completed.isEmpty {
                                    let completed = lines.completed
                                    state.storage.withLock { $0.captured.recordStdout(completed) }
                                    lines.clearCompleted()
                                }
                            }
                        } catch {
                            // Process exit or teardown can cancel a pending pipe read.
                        }
                        if let last = lines.finish() {
                            state.storage.withLock { $0.captured.recordStdout([last]) }
                        }
                    }
                    group.addTask {
                        var lines = LineBuffer()
                        do {
                            for try await buffer in execution.standardError {
                                buffer.withUnsafeBytes { lines.append($0) }
                                if !lines.completed.isEmpty {
                                    let completed = lines.completed
                                    state.storage.withLock { $0.captured.recordStderr(completed) }
                                    lines.clearCompleted()
                                }
                            }
                        } catch {
                            // Process exit or teardown can cancel a pending pipe read.
                        }
                        if let last = lines.finish() {
                            state.storage.withLock { $0.captured.recordStderr([last]) }
                        }
                    }
                    await group.waitForAll()
                }
            }
            return result.terminationStatus
        }

        let timer: Task<Void, Never>? = timeout.map { limit in
            Task {
                do { try await Task.sleep(for: limit) } catch { return }
                let shouldCancel = state.storage.withLock { data -> Bool in
                    guard !data.finished else { return false }
                    data.finished = true
                    data.timedOut = true
                    return true
                }
                guard shouldCancel else { return }
                runTask.cancel()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if let pid = state.storage.withLock({ $0.activeProcessGroup }), pid > 0 {
                    _ = kill(-pid, SIGKILL)
                }
            }
        }

        do {
            let terminationStatus = try await withTaskCancellationHandler {
                try await runTask.value
            } onCancel: {
                runTask.cancel()
            }
            state.storage.withLock { $0.finished = true }
            timer?.cancel()
            await timer?.value
            let (timedOut, captured) = state.storage.withLock { ($0.timedOut, $0.captured) }
            if timedOut {
                return CommandResult(
                    status: nil,
                    timedOut: true,
                    lastStdoutLine: captured.lastStdoutLine,
                    lastStderrLine: captured.lastStderrLine,
                    stdoutWasNonEmpty: captured.stdoutWasNonEmpty,
                    tailLines: captured.tailLines
                )
            }
            let status: CommandStatus
            switch terminationStatus {
            case .exited(let code): status = .exited(Int32(code))
            case .signaled(let code): status = .signaled(Int32(code))
            }
            return CommandResult(
                status: status,
                timedOut: false,
                lastStdoutLine: captured.lastStdoutLine,
                lastStderrLine: captured.lastStderrLine,
                stdoutWasNonEmpty: captured.stdoutWasNonEmpty,
                tailLines: captured.tailLines
            )
        } catch {
            state.storage.withLock { $0.finished = true }
            timer?.cancel()
            await timer?.value
            let (timedOut, captured) = state.storage.withLock { ($0.timedOut, $0.captured) }
            if timedOut {
                return CommandResult(
                    status: nil,
                    timedOut: true,
                    lastStdoutLine: captured.lastStdoutLine,
                    lastStderrLine: captured.lastStderrLine,
                    stdoutWasNonEmpty: captured.stdoutWasNonEmpty,
                    tailLines: captured.tailLines
                )
            }
            throw error
        }
    }
}

private final class RunState: Sendable {
    struct State: Sendable {
        var captured: CapturedOutput
        var activeProcessGroup: pid_t?
        var finished = false
        var timedOut = false
    }

    let storage: Mutex<State>

    init(maxTailLines: Int) {
        storage = Mutex(State(captured: CapturedOutput(maxTailLines: maxTailLines)))
    }
}

private struct CapturedOutput: Sendable {
    let maxTailLines: Int
    var lastStdoutLine: String?
    var lastStderrLine: String?
    var stdoutWasNonEmpty = false
    var tailLines: [String] = []

    mutating func recordStdout(_ lines: [String]) {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                stdoutWasNonEmpty = true
                lastStdoutLine = trimmed
                appendTail(line)
            }
        }
    }

    mutating func recordStderr(_ lines: [String]) {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lastStderrLine = trimmed
                appendTail(line)
            }
        }
    }

    private mutating func appendTail(_ line: String) {
        tailLines.append(line)
        if tailLines.count > maxTailLines {
            tailLines.removeFirst(tailLines.count - maxTailLines)
        }
    }
}

private struct LineBuffer {
    private let maxLineBytes = 8192
    private var partial = [UInt8]()
    private var truncated = false
    private(set) var completed = [String]()

    mutating func append(_ raw: UnsafeRawBufferPointer) {
        for byte in raw {
            if byte == 10 {
                completed.append(line())
                partial.removeAll(keepingCapacity: true)
                truncated = false
            } else if partial.count < maxLineBytes {
                partial.append(byte)
            } else {
                truncated = true
            }
        }
    }

    mutating func clearCompleted() {
        completed.removeAll(keepingCapacity: true)
    }

    func finish() -> String? {
        partial.isEmpty && !truncated ? nil : line()
    }

    private func line() -> String {
        let bytes = partial.last == 13 ? Array(partial.dropLast()) : partial
        return String(decoding: bytes, as: UTF8.self) + (truncated ? "… [truncated]" : "")
    }
}
