// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import Foundation

struct WorkerPython {
    private let directory: URL
    let path: String

    init(python: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("otensix-worker-" + UUID().uuidString, isDirectory: true)
        path = directory.appendingPathComponent("python").path
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        do {
            let quoted = "'" + python.replacingOccurrences(of: "'", with: "'\\''") + "'"
            // The terminal sends SIGINT to the whole process group; cancellation uses the protocol instead.
            let script = "#!/bin/sh\ntrap '' INT\nexec \(quoted) \"$@\"\n"
            try script.write(toFile: path, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
