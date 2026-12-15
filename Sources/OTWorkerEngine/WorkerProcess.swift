// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Subprocess
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct WorkerProcess: Sendable {
    struct ExitStatus: Sendable {
        let description: String
        let code: Int
    }

    enum Exit: Sendable {
        case reaped(ExitStatus)
        case notSpawned(String)
        case unconfirmed(String)
    }

    enum Event: Sendable {
        case frames([IncomingFrame], followedBy: WorkerEngineError?)
        case stderr(String)
        case stdoutDrained
        case pipeClosed(String?)
        case protocolError(WorkerEngineError)
        case exited(Exit)
    }

    private(set) var input: WorkerInput?
    let task: Task<Void, Never>
    private let processGroup: WorkerProcessGroup

    init(
        target: WorkerTarget, isolateProcessGroup: Bool, processGroup: WorkerProcessGroup,
        event: @escaping @Sendable (Event) async -> Void
    ) {
        let input = WorkerInput()
        self.input = input
        self.processGroup = processGroup
        task = Task.detached {
            await Self.run(
                target: target, isolateProcessGroup: isolateProcessGroup,
                input: input, processGroup: processGroup, event: event
            )
        }
    }

    mutating func closeInput(abort: Bool = false) {
        if abort { input?.abort() } else { input?.finish() }
        input = nil
    }

    func terminate(immediately: Bool) {
        if immediately { processGroup.forceKill() }
        // Cancel the pipe readers so Subprocess closes its descriptors when the body returns.
        task.cancel()
    }

    // The process may outlive the engine after deinit closes its input.
    func reapAfterEOF(within timeout: Duration) {
        let task = self.task
        let watchdog = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            task.cancel()
        }
        Task {
            await task.value
            watchdog.cancel()
        }
    }

    private static func run(
        target: WorkerTarget,
        isolateProcessGroup: Bool,
        input: WorkerInput,
        processGroup: WorkerProcessGroup,
        event: @escaping @Sendable (Event) async -> Void
    ) async {
        let launchExecutable = target.launchExecutable
        let executable: Executable = launchExecutable.contains("/") ? .path(.init(launchExecutable)) : .name(launchExecutable)
        var options = PlatformOptions()
        if isolateProcessGroup { options.processGroupID = 0 }
        let teardown: [TeardownStep] = [.gracefulShutDown(allowedDurationToNextStep: .seconds(5))]
        options.teardownSequence = teardown
        let exit: Exit
        do {
            let result = try await Subprocess.run(
                executable,
                arguments: Arguments(target.launchArguments),
                environment: .inherit,
                platformOptions: options,
                input: .inputWriter,
                output: .sequence,
                error: .sequence
            ) { execution in
                let processID = execution.processIdentifier.value
                processGroup.set(processID)
                defer { processGroup.clear() }
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        var decoder = FrameDecoder()
                        do {
                            for try await buffer in execution.standardOutput {
                                try Task.checkCancellation()
                                do {
                                    try buffer.withUnsafeBytes { try decoder.append($0) }
                                } catch {
                                    // A terminal result in this read still belongs to the caller. Close
                                    // writes first so it cannot start another operation on this process.
                                    input.abort()
                                    let failure = error as? WorkerEngineError ?? .protocolViolation(String(describing: error))
                                    await event(.frames(decoder.frames, followedBy: failure))
                                    return
                                }
                                if !decoder.frames.isEmpty {
                                    await event(.frames(decoder.frames, followedBy: nil))
                                    decoder.clearFrames()
                                }
                            }
                            try Task.checkCancellation()
                            try decoder.finish()
                            await event(.stdoutDrained)
                        } catch let error as FrameError {
                            input.abort()
                            await event(.protocolError(.protocolViolation(error.description)))
                        } catch {
                            await event(.pipeClosed(Task.isCancelled ? nil : "failed to read worker stdout: \(error)"))
                        }
                    }
                    group.addTask {
                        var lines = StderrLines()
                        do {
                            for try await buffer in execution.standardError {
                                try Task.checkCancellation()
                                buffer.withUnsafeBytes { lines.append($0) }
                                for line in lines.completed {
                                    await event(.stderr(line))
                                }
                                lines.clearCompleted()
                            }
                        } catch {
                            // Process exit can cancel a pending pipe read.
                        }
                        if let last = lines.finish() { await event(.stderr(last)) }
                    }
                    group.addTask {
                        do {
                            for await command in input.stream {
                                try Task.checkCancellation()
                                guard input.beginWriting(command) else { break }
                                _ = try await execution.standardInputWriter.write(command.frame)
                            }
                        } catch {
                            if !Task.isCancelled { await event(.pipeClosed("failed to write to worker: \(error)")) }
                        }
                        try? await execution.standardInputWriter.finish()
                    }
                    await group.waitForAll()
                }
                // Keep the PID available for a signal after EOF. Forced teardown has already signaled it.
                await Task.detached { await waitForExit(processID, processGroup: processGroup) }.value
            }
            let code: Int
            switch result.terminationStatus {
            case .exited(let status): code = Int(status)
            case .signaled(let signal): code = 128 + Int(signal)
            }
            exit = .reaped(ExitStatus(description: String(describing: result.terminationStatus), code: code))
        } catch let error as SubprocessError where error.code == .executableNotFound || error.code == .failedToChangeWorkingDirectory {
            exit = .notSpawned(String(describing: error))
        } catch {
            // Subprocess can throw after spawning, even before entering its body.
            exit = .unconfirmed(String(describing: error))
        }
        input.abort()
        processGroup.finishLaunch()
        await event(.exited(exit))
    }

    private static func waitForExit(_ processID: pid_t, processGroup: WorkerProcessGroup) async {
        while !processGroup.isForceRequested {
            var info = siginfo_t()
            // Subprocess still owns reaping the child.
            let result = waitid(P_PID, id_t(processID), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 && info.si_signo != 0 { return }
            if result == -1 && errno != EINTR { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

private struct StderrLines {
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
        String(decoding: partial, as: UTF8.self) + (truncated ? "… [truncated]" : "")
    }
}
