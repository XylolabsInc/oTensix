import Subprocess

struct WorkerProcess {
    static func run(
        python: String,
        input: AsyncStream<[UInt8]>,
        inputContinuation: AsyncStream<[UInt8]>.Continuation,
        kill: AsyncStream<Void>,
        killContinuation: AsyncStream<Void>.Continuation,
        receive: @escaping @Sendable (IncomingFrame) async throws -> Void,
        stderr: @escaping @Sendable (String) async -> Void,
        issue: @escaping @Sendable (String) async -> Void,
        exited: @escaping @Sendable (Result<String, any Error>) async -> Void
    ) async {
        let executable: Executable = python.contains("/") ? .path(.init(python)) : .name(python)
        do {
            let result = try await Subprocess.run(
                executable,
                arguments: ["-m", "tensix_runner.serve_worker"],
                environment: .inherit,
                input: .inputWriter,
                output: .sequence,
                error: .sequence
            ) { execution in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        var decoder = FrameDecoder()
                        do {
                            for try await buffer in execution.standardOutput {
                                try buffer.withUnsafeBytes { try decoder.append($0) }
                                for frame in decoder.frames {
                                    try await receive(frame)
                                }
                                decoder.clearFrames()
                            }
                            try decoder.finish()
                        } catch {
                            await issue(String(describing: error))
                        }
                        // A worker without stdout cannot finish the protocol.
                        try? execution.send(signal: .kill)
                        inputContinuation.finish()
                        killContinuation.finish()
                    }
                    group.addTask {
                        var lines = StderrLines()
                        do {
                            for try await buffer in execution.standardError {
                                buffer.withUnsafeBytes { lines.append($0) }
                                for line in lines.completed {
                                    await stderr(line)
                                }
                                lines.clearCompleted()
                            }
                        } catch {
                            // Process exit can cancel a pending pipe read.
                        }
                        if let last = lines.finish() { await stderr(last) }
                    }
                    group.addTask {
                        do {
                            for await frame in input {
                                _ = try await execution.standardInputWriter.write(frame)
                            }
                            try await execution.standardInputWriter.finish()
                        } catch {
                            await issue("failed to write to worker: \(error)")
                            try? execution.send(signal: .kill)
                        }
                    }
                    group.addTask {
                        for await _ in kill {
                            try? execution.send(signal: .kill)
                            break
                        }
                    }
                    await group.waitForAll()
                }
            }
            await exited(.success(String(describing: result.terminationStatus)))
        } catch {
            inputContinuation.finish()
            killContinuation.finish()
            await exited(.failure(error))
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
