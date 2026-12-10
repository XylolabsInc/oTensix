// SPDX-License-Identifier: Apache-2.0
import Crypto
import Foundation
import OTEngine

public struct Manifest: Codable, Sendable {
    public struct File: Codable, Sendable {
        public let path: String
        public let sha256: String
        public let size: Int64
        public let gitOID: String

        private enum CodingKeys: String, CodingKey {
            case path, sha256, size
            case gitOID = "git_oid"
        }
    }

    public let commit: String
    public let files: [File]
    public let pulledAt: Date
    public let installID: UUID?

    private enum CodingKeys: String, CodingKey {
        case commit, files
        case pulledAt = "pulled_at"
        case installID = "install_id"
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

public struct StoredModel: Sendable {
    public let name: String
    public let digest: String
    public var id: String { String(digest.prefix(12)) }
    public let directory: URL
    public let manifest: Manifest
    public let size: Int64

    // Use the manifest digest for installs from older versions.
    package var installID: String { manifest.installID?.uuidString ?? digest }

    init(name: ModelName, directory: URL, manifest: Manifest, data: Data) throws {
        var size: Int64 = 0
        for file in manifest.files {
            let (total, overflow) = size.addingReportingOverflow(file.size)
            guard !overflow, file.size >= 0, isHexDigest(file.sha256, length: 64) else {
                throw StoreError("Invalid manifest for \(name.canonical).")
            }
            size = total
        }
        self.name = name.canonical
        self.digest = hex(SHA256.hash(data: data))
        self.directory = directory
        self.manifest = manifest
        self.size = size
    }

    public var isChronos3: Bool {
        exportModelType == "chronos3"
    }

    package var exportModelType: String? {
        let url = directory.appendingPathComponent("config.json")
        return (try? Data(contentsOf: url)).flatMap(Self.exportModelType(in:))
    }

    package var imageFamily: ImageModelFamily? {
        exportModelType.flatMap(ImageModelFamily.init(rawValue:))
    }

    static func exportModelType(in data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["model_type"] as? String
    }
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0xf)]] }, as: UTF8.self)
}

func isHexDigest(_ value: String, length: Int) -> Bool {
    value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}
