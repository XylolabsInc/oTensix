// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

func withStoreLock<T>(
    in folder: URL, exclusive: Bool, named name: String = ".lock", _ body: () async throws -> T
) async throws -> T {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lock = folder.appendingPathComponent(name)
    let fd = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o666)
    guard fd >= 0 else { throw fileError("open store lock", lock) }
    defer { _ = close(fd) }

    // Sustained shared reads can delay a pull waiting for the exclusive lock.
    let mode = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
    while flock(fd, mode) == -1 {
        switch errno {
        case EINTR:
            continue
        case EWOULDBLOCK:
            try await Task.sleep(for: .milliseconds(100))
        default:
            throw fileError("lock store", lock)
        }
    }
    try Task.checkCancellation()
    return try await body()
}

func atomicRename(_ source: URL, to destination: URL) throws {
    guard rename(source.path, destination.path) == 0 else {
        throw fileError("rename \(source.path) to", destination)
    }
}

func syncFile(_ url: URL) throws {
    try syncPath(url, flags: O_RDONLY)
}

func syncDirectory(_ url: URL) throws {
    try syncPath(url, flags: O_RDONLY | O_DIRECTORY)
}

private func syncPath(_ url: URL, flags: Int32) throws {
    let fd = open(url.path, flags | O_CLOEXEC)
    guard fd >= 0 else { throw fileError("open for sync", url) }
    defer { _ = close(fd) }
    try syncDescriptor(fd, at: url)
}

private func syncDescriptor(_ fd: Int32, at url: URL) throws {
    while fsync(fd) == -1 {
        if errno != EINTR { throw fileError("sync", url) }
    }
}

func writeSynced(_ data: Data, to url: URL) throws {
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
    guard fd >= 0 else { throw fileError("create", url) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    try handle.write(contentsOf: data)
    try syncDescriptor(fd, at: url)
    try handle.close()
}

func syncDirectories(from directory: URL, through root: URL) throws {
    var current = directory.standardizedFileURL
    let root = root.standardizedFileURL
    let prefix = root.path == "/" ? "/" : root.path + "/"
    guard current.path == root.path || current.path.hasPrefix(prefix) else {
        throw StoreError("Directory is outside the store: \(directory.path).")
    }
    while true {
        try syncDirectory(current)
        if current.path == root.path { return }
        let parent = current.deletingLastPathComponent()
        guard parent != current else { throw StoreError("Directory is outside the store: \(directory.path).") }
        current = parent
    }
}

func syncDirectoryTree(_ directory: URL) throws {
    for child in try children(of: directory) {
        if let attributes = try attributesIfPresent(child),
           (attributes[.type] as? FileAttributeType) == .typeDirectory {
            try syncDirectoryTree(child)
        }
    }
    try syncDirectory(directory)
}

func checkMetadataSize(_ size: Int64, label: String) throws {
    let limit: Int64 = 64 * 1024 * 1024
    guard size >= 0, size <= limit else {
        throw StoreError("\(label) exceeds the 64 MiB metadata limit.")
    }
}

func readBoundedData(at url: URL, size: Int64, label: String) throws -> Data {
    try checkMetadataSize(size, label: label)
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var data = Data()
    while data.count < Int(size) {
        let count = min(1024 * 1024, Int(size) - data.count)
        guard let bytes = try handle.read(upToCount: count), !bytes.isEmpty else { break }
        data.append(bytes)
    }
    let extra = try handle.read(upToCount: 1)
    guard Int64(data.count) == size, extra?.isEmpty != false else {
        throw StoreError("\(label) does not match its expected size.")
    }
    return data
}

private func fileError(_ action: String, _ url: URL) -> StoreError {
    let reason = String(cString: strerror(errno))
    return StoreError("Could not \(action) \(url.path): \(reason).")
}

func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
    do {
        return try FileManager.default.attributesOfItem(atPath: url.path)
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        return nil
    }
}

func removeIfPresent(_ url: URL) throws {
    do {
        try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        return
    }
}

func children(of directory: URL) throws -> [URL] {
    do {
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]
        )
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        return []
    }
}

func replaceModelDirectory(_ directory: URL, with replacement: URL?, commit: () throws -> Void) throws {
    let fm = FileManager.default
    let backup = directory.deletingLastPathComponent()
        .appendingPathComponent(".backup-" + UUID().uuidString, isDirectory: true)
    let hadDirectory = try attributesIfPresent(directory) != nil
    if hadDirectory {
        try atomicRename(directory, to: backup)
    }
    var installed: URL?
    do {
        if let replacement {
            try atomicRename(replacement, to: directory)
            installed = replacement
        }
        try commit()
    } catch {
        if let installed {
            try atomicRename(directory, to: installed)
        }
        if hadDirectory {
            try atomicRename(backup, to: directory)
        }
        throw error
    }
    if hadDirectory {
        try? fm.removeItem(at: backup)
    }
}
