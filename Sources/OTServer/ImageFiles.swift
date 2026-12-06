// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation
import Logging
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct ImageFiles {
    struct Upload {
        let path: String
        fileprivate let handle: FileHandle

        func remove(logger: Logger) {
            if unlink(path) == -1 && errno != ENOENT {
                logger.warning("Could not remove temporary image \(path). \(imageFileError())")
            }
            try? handle.close()
        }
    }

    private let directory: URL

    init(home: URL) {
        directory = home.appendingPathComponent("tmp", isDirectory: true).standardizedFileURL
    }

    func removeLeftovers() throws {
        try withDirectoryLock {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "img" {
                let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                if fd == -1 && (errno == ENOENT || errno == ELOOP) { continue }
                guard fd >= 0 else { throw imageFileError() }
                defer { _ = close(fd) }
                var metadata = stat()
                guard fstat(fd, &metadata) == 0 else { throw imageFileError() }
                guard metadata.st_mode & S_IFMT == S_IFREG, try lock(fd, LOCK_EX | LOCK_NB) else { continue }
                if unlink(file.path) == -1 && errno != ENOENT { throw imageFileError() }
            }
        }
    }

    func write(_ data: Data, logger: Logger) throws -> Upload {
        let upload = try withDirectoryLock {
            let path = directory.appendingPathComponent(UUID().uuidString + ".img").path
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw imageFileError() }
            let upload = Upload(path: path, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            do {
                guard fchmod(fd, 0o600) == 0 else { throw imageFileError() }
                _ = try lock(fd, LOCK_EX)
                return upload
            } catch {
                upload.remove(logger: logger)
                throw error
            }
        }
        do {
            try upload.handle.write(contentsOf: data)
            return upload
        } catch {
            upload.remove(logger: logger)
            throw error
        }
    }

    private func withDirectoryLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw imageFileError() }
        defer { _ = close(fd) }
        guard fchmod(fd, 0o700) == 0 else { throw imageFileError() }
        // Publish the file and acquire its lock before a second server can sweep the directory.
        _ = try lock(fd, LOCK_EX)
        return try operation()
    }

    private func lock(_ fd: Int32, _ flags: Int32) throws -> Bool {
        while flock(fd, flags) == -1 {
            if errno == EINTR { continue }
            if flags & LOCK_NB != 0 && errno == EWOULDBLOCK { return false }
            throw imageFileError()
        }
        return true
    }
}

private func imageFileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
