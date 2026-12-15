// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Foundation
import Logging
import Synchronization
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct RequestFiles {
    enum Kind: String {
        case image = "img"
        case wav

        fileprivate var prefix: String { self == .wav ? "otensix-audio-" : "" }
    }

    struct File: Sendable {
        let path: String
        fileprivate let handle: FileHandle

        func remove(logger: Logger) {
            if unlink(path) == -1 && errno != ENOENT {
                logger.warning("Could not remove request file \(path). \(requestFileError())")
            }
            try? handle.close()
        }
    }

    final class ExitRetention: Sendable {
        private let workerExit = Mutex<Task<Void, Never>?>(nil)

        func retain(until exit: Task<Void, Never>) {
            workerExit.withLock { $0 = exit }
        }

        func remove(_ file: File, logger: Logger) {
            if let exit = workerExit.withLock({ $0 }) {
                Task {
                    await exit.value
                    file.remove(logger: logger)
                }
            } else {
                file.remove(logger: logger)
            }
        }
    }

    private let directory: URL

    init(home: URL) {
        directory = home.appendingPathComponent("tmp", isDirectory: true).standardizedFileURL
    }

    func removeLeftovers() throws {
        try withDirectoryLock {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where Self.isRequestFile(file) {
                let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                if fd == -1 && (errno == ENOENT || errno == ELOOP) { continue }
                guard fd >= 0 else { throw requestFileError() }
                defer { _ = close(fd) }
                var metadata = stat()
                guard fstat(fd, &metadata) == 0 else { throw requestFileError() }
                guard metadata.st_mode & S_IFMT == S_IFREG, try lock(fd, LOCK_EX | LOCK_NB) else { continue }
                if unlink(file.path) == -1 && errno != ENOENT { throw requestFileError() }
            }
        }
    }

    private static func isRequestFile(_ file: URL) -> Bool {
        guard let kind = Kind(rawValue: file.pathExtension) else { return false }
        if kind == .image { return true }
        let name = file.deletingPathExtension().lastPathComponent
        guard name.hasPrefix(kind.prefix) else { return false }
        return UUID(uuidString: String(name.dropFirst(kind.prefix.count))) != nil
    }

    func create(_ kind: Kind, logger: Logger) throws -> File {
        try withDirectoryLock {
            let name = kind.prefix + UUID().uuidString + "." + kind.rawValue
            let path = directory.appendingPathComponent(name).path
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw requestFileError() }
            let file = File(path: path, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            do {
                guard fchmod(fd, 0o600) == 0 else { throw requestFileError() }
                _ = try lock(fd, LOCK_EX)
                return file
            } catch {
                file.remove(logger: logger)
                throw error
            }
        }
    }

    func write(_ data: Data, as kind: Kind, logger: Logger) throws -> File {
        let file = try create(kind, logger: logger)
        do {
            try file.handle.write(contentsOf: data)
            return file
        } catch {
            file.remove(logger: logger)
            throw error
        }
    }

    private func withDirectoryLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw requestFileError() }
        defer { _ = close(fd) }
        guard fchmod(fd, 0o700) == 0 else { throw requestFileError() }
        // Publish the file and acquire its lock before a second server can sweep the directory.
        _ = try lock(fd, LOCK_EX)
        return try operation()
    }

    private func lock(_ fd: Int32, _ flags: Int32) throws -> Bool {
        while flock(fd, flags) == -1 {
            if errno == EINTR { continue }
            if flags & LOCK_NB != 0 && errno == EWOULDBLOCK { return false }
            throw requestFileError()
        }
        return true
    }
}

private func requestFileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
