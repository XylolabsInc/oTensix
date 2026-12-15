// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Logging
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class WorkerLog: @unchecked Sendable {
    private let lock = NSLock()
    private let file: FileHandle?
    private let verbose: Bool
    private var lines: [String] = []

    init(home: URL, verbose: Bool) throws {
        self.verbose = verbose
        if verbose {
            file = nil
        } else {
            let directory = home.appendingPathComponent("logs", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("worker-\(UUID().uuidString).log")
            let fd = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                throw RunError("could not create worker log \(path.path): \(String(cString: strerror(errno)))")
            }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
    }

    var logger: Logger {
        Logger(label: "otensix.worker") { _ in WorkerLogHandler(log: self) }
    }

    func record(_ message: String) {
        let line = message.hasPrefix("worker: ") ? String(message.dropFirst("worker: ".count)) : message
        lock.withLock {
            if verbose {
                writeError(line + "\n")
            } else {
                try? file?.write(contentsOf: Data((line + "\n").utf8))
                lines.append(line)
                if lines.count > 20 { lines.removeFirst() }
            }
        }
    }

    func printTail() {
        lock.withLock {
            if !lines.isEmpty { writeError("last worker stderr lines:\n" + lines.joined(separator: "\n") + "\n") }
        }
    }
}

private struct WorkerLogHandler: LogHandler {
    let log: WorkerLog
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .warning

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        log.record(event.message.description)
    }
}
