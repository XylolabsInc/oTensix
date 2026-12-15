// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/export.py at commit 110f707.

import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

final class SafetensorsFile: Sendable {
    let url: URL
    let size: Int
    private let descriptor: Int32

    init(at url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw Self.fileError("open", at: url) }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw Self.fileError("fstat", at: url) }
            guard info.st_mode & S_IFMT == S_IFREG, let size = Int(exactly: info.st_size), size >= 0 else {
                throw ExportError("\(url.path): expected a regular safetensors file")
            }
            self.size = size
        } catch {
            _ = close(descriptor)
            throw error
        }
        self.descriptor = descriptor
        self.url = url
    }

    deinit {
        _ = close(descriptor)
    }

    func withMapping<Result>(
        _ range: Range<Int>, _ body: (UnsafeRawBufferPointer) throws -> Result
    ) throws -> Result {
        guard !range.isEmpty else { return try body(UnsafeRawBufferPointer(start: nil, count: 0)) }
        let page = Int(getpagesize())
        let leadingBytes = range.lowerBound % page
        let start = range.lowerBound - leadingBytes
        let length = range.upperBound - start
        guard let mapping = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, off_t(start)),
              mapping != MAP_FAILED
        else {
            throw Self.fileError("mmap", at: url)
        }
        defer { _ = munmap(mapping, length) }
        return try body(UnsafeRawBufferPointer(start: mapping + leadingBytes, count: range.count))
    }

    private static func fileError(_ operation: String, at url: URL) -> ExportError {
        let reason = String(cString: strerror(errno))
        return ExportError("\(url.path): \(operation) failed (\(reason))")
    }
}
