import Subprocess

struct WorkerProcess: Sendable {
    enum Event: Sendable {
        case frame(IncomingFrame)
        case stderr(String)
        case pipeClosed(String?)
        case protocolError(WorkerEngineError)
        case exited(Result<String, any Error>)
    }

    private(set) var input: AsyncStream<[UInt8]>.Continuation?
    let task: Task<Void, Never>
    private let kill: AsyncStream<Void>.Continuation

    init(python: String, isolateProcessGroup: Bool, event: @escaping @Sendable (Event) async -> Void) {
        let (input, inputContinuation) = AsyncStream<[UInt8]>.makeStream()
        let (kill, killContinuation) = AsyncStream<Void>.makeStream()
        self.input = inputContinuation
        self.kill = killContinuation
        task = Task.detached {
            await Self.run(
                python: python, isolateProcessGroup: isolateProcessGroup, input: input,
                kill: kill, killContinuation: killContinuation, event: event
            )
        }
    }

    mutating func closeInput() {
        input?.finish()
        input = nil
    }

    func terminate(immediately: Bool) {
        if immediately, case .enqueued = kill.yield(()) {
            kill.finish()
        } else {
            task.cancel()
        }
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
        python: String,
        isolateProcessGroup: Bool,
        input: AsyncStream<[UInt8]>,
        kill: AsyncStream<Void>,
        killContinuation: AsyncStream<Void>.Continuation,
        event: @escaping @Sendable (Event) async -> Void
    ) async {
        defer { killContinuation.finish() }
        let executable: Executable = python.contains("/") ? .path(.init(python)) : .name(python)
        var options = PlatformOptions()
        if isolateProcessGroup { options.processGroupID = 0 }
        let teardown: [TeardownStep] = [.gracefulShutDown(allowedDurationToNextStep: .seconds(5))]
        options.teardownSequence = teardown
        do {
            let result = try await Subprocess.run(
                executable,
                arguments: ["-m", "tensix_runner.serve_worker"],
                environment: .inherit,
                platformOptions: options,
                input: .inputWriter,
                output: .sequence,
                error: .sequence
            ) { execution in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        defer { killContinuation.finish() }
                        var decoder = FrameDecoder()
                        do {
                            for try await buffer in execution.standardOutput {
                                try buffer.withUnsafeBytes { try decoder.append($0) }
                                for frame in decoder.frames {
                                    await event(.frame(frame))
                                }
                                decoder.clearFrames()
                            }
                            try decoder.finish()
                            await event(.pipeClosed(nil))
                        } catch let error as WorkerEngineError {
                            await event(.protocolError(error))
                        } catch let error as FrameError {
                            await event(.protocolError(.protocolViolation(error.description)))
                        } catch {
                            await event(.pipeClosed(Task.isCancelled ? nil : "failed to read worker stdout: \(error)"))
                        }
                    }
                    group.addTask {
                        var lines = StderrLines()
                        do {
                            for try await buffer in execution.standardError {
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
                            for await frame in input {
                                try Task.checkCancellation()
                                _ = try await execution.standardInputWriter.write(frame)
                            }
                        } catch {
                            if !Task.isCancelled { await event(.pipeClosed("failed to write to worker: \(error)")) }
                        }
                        try? await execution.standardInputWriter.finish()
                    }
                    group.addTask {
                        for await _ in kill {
                            do { try execution.send(signal: .kill) }
                            catch { await execution.teardown(using: teardown) }
                            break
                        }
                    }
                    await group.waitForAll()
                }
            }
            await event(.exited(.success(String(describing: result.terminationStatus))))
        } catch {
            await event(.exited(.failure(error)))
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
