// SPDX-License-Identifier: Apache-2.0
import Crypto
import Foundation

public struct PullProgress: Sendable {
    public enum Status: Sendable {
        case checking, downloading, retrying, cached, downloaded, repaired
    }

    public let path: String
    public let digest: String
    public let total: Int64
    public let completed: Int64
    public let status: Status
}

struct BlobStore: Sendable {
    let directory: URL

    var partial: URL { directory.appendingPathComponent("partial", isDirectory: true) }

    func url(for sha256: String) -> URL {
        directory.appendingPathComponent("sha256-" + sha256, isDirectory: false)
    }

    func fetch(
        _ file: ExportLayout.File,
        hub: HubClient,
        repo: String,
        commit: String,
        knownSHA256: String?,
        progress: @Sendable (PullProgress) -> Void
    ) async throws -> Manifest.File {
        let source = file.source
        let size = source.contentSize
        let expectedSHA256 = source.lfs?.oid ?? knownSHA256
        func report(_ status: PullProgress.Status, _ completed: Int64) {
            let digest = expectedSHA256.map { "sha256:\($0)" } ?? "sha1:\(source.oid)"
            progress(PullProgress(path: file.path, digest: digest, total: size, completed: completed, status: status))
        }
        func manifestFile(_ sha256: String) -> Manifest.File {
            Manifest.File(path: file.path, sha256: sha256, size: size, gitOID: source.oid)
        }

        report(.checking, 0)
        var corrupt = false
        if let sha256 = expectedSHA256 {
            let blob = url(for: sha256)
            if let attributes = try attributesIfPresent(blob) {
                if (attributes[.type] as? FileAttributeType) == .typeRegular,
                   (attributes[.size] as? NSNumber)?.int64Value == size {
                    let digest = try FileDigest.read(blob, source: source)
                    if digest.matches(source, sha256: sha256) {
                        report(.cached, size)
                        return manifestFile(sha256)
                    }
                }
                corrupt = true
            }
        }

        let key = source.lfs.map { "sha256-\($0.oid)" } ?? "git-\(source.oid)"
        let part = partial.appendingPathComponent(key + ".part")
        var retried = false
        while true {
            do {
                let sha256 = try await transfer(part, source: source, hub: hub, repo: repo, commit: commit) {
                    report(.downloading, $0)
                }
                let destination = url(for: sha256)
                if let attributes = try attributesIfPresent(destination),
                   (attributes[.type] as? FileAttributeType) != .typeRegular {
                    try removeIfPresent(destination)
                }
                try atomicRename(part, to: destination)
                report(corrupt ? .repaired : .downloaded, size)
                return manifestFile(sha256)
            } catch let mismatch as IntegrityMismatch {
                try removeIfPresent(part)
                guard !retried else {
                    throw StoreError("\(file.path): \(mismatch.reason) after retry.")
                }
                retried = true
                report(.retrying, 0)
            }
        }
    }

    private func transfer(
        _ part: URL,
        source: HubFile,
        hub: HubClient,
        repo: String,
        commit: String,
        progress: (Int64) -> Void
    ) async throws -> String {
        let size = source.contentSize
        let existing = try attributesIfPresent(part)
        var digest = FileDigest(source: source)
        if let existing {
            guard (existing[.type] as? FileAttributeType) == .typeRegular,
                  let length = (existing[.size] as? NSNumber)?.int64Value, length <= size else {
                throw IntegrityMismatch(reason: "invalid partial file")
            }
            digest = try FileDigest.read(part, source: source)
            if digest.count == size {
                return try digest.verifiedSHA256(for: source)
            }
        }

        progress(digest.count)
        let response = try await hub.download(repo: repo, commit: commit, path: source.path, offset: digest.count)
        switch response.status.code {
        case 200:
            // A server may ignore Range and send the complete object.
            digest = FileDigest(source: source)
        case 206:
            let requiredRange = "bytes \(digest.count)-\(size - 1)/\(size)"
            guard digest.count > 0, response.headers.first(name: "Content-Range") == requiredRange else {
                throw IntegrityMismatch(reason: "unexpected Content-Range")
            }
        case 416 where digest.count > 0:
            throw IntegrityMismatch(reason: "server rejected the resume range")
        default:
            throw StoreError("Could not download \(source.path): HTTP \(response.status.code).")
        }

        if existing == nil, !FileManager.default.createFile(atPath: part.path, contents: nil) {
            throw StoreError("Could not create \(part.path).")
        }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(digest.count))
        try handle.seek(toOffset: UInt64(digest.count))

        let clock = ContinuousClock()
        var nextUpdate = clock.now
        for try await chunk in response.body {
            guard chunk.readableBytes <= size - digest.count else {
                throw IntegrityMismatch(reason: "size mismatch")
            }
            let bytes = Data(chunk.readableBytesView)
            try handle.write(contentsOf: bytes)
            digest.update(bytes)
            if clock.now >= nextUpdate {
                progress(digest.count)
                nextUpdate = clock.now + .milliseconds(100)
            }
        }
        let sha256 = try digest.verifiedSHA256(for: source)
        try handle.synchronize()
        try handle.close()
        return sha256
    }
}

private struct IntegrityMismatch: Error {
    let reason: String
}

private struct FileDigest {
    private(set) var count: Int64 = 0
    private var sha256 = SHA256()
    private var gitSHA1: Insecure.SHA1?

    init(source: HubFile) {
        if source.lfs == nil {
            var gitHash = Insecure.SHA1()
            gitHash.update(data: Data("blob \(source.contentSize)\0".utf8))
            gitSHA1 = gitHash
        }
    }

    mutating func update(_ bytes: Data) {
        count += Int64(bytes.count)
        sha256.update(data: bytes)
        gitSHA1?.update(data: bytes)
    }

    func matches(_ source: HubFile, sha256 expected: String) -> Bool {
        count == source.contentSize && hex(sha256.finalize()) == expected
            && (gitSHA1.map { hex($0.finalize()) } ?? source.oid) == source.oid
    }

    func verifiedSHA256(for source: HubFile) throws -> String {
        guard count == source.contentSize else {
            throw IntegrityMismatch(reason: "size mismatch (expected \(source.contentSize) bytes, got \(count))")
        }
        let digest = hex(sha256.finalize())
        if let expected = source.lfs?.oid, digest != expected {
            throw IntegrityMismatch(reason: "SHA-256 mismatch")
        }
        if let gitSHA1, hex(gitSHA1.finalize()) != source.oid {
            throw IntegrityMismatch(reason: "git blob SHA-1 mismatch")
        }
        return digest
    }

    static func read(_ url: URL, source: HubFile) throws -> Self {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = Self(source: source)
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            digest.update(bytes)
        }
        return digest
    }
}
