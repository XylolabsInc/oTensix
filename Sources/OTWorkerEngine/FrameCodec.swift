// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine

enum FrameError: Error, CustomStringConvertible {
    case tooLarge(Int)
    case truncated
    case invalidJSON(String)

    var description: String {
        switch self {
        case .tooLarge(let size): "frame length \(size) exceeds 16 MiB"
        case .truncated: "worker closed stdout in the middle of a frame"
        case .invalidJSON(let message): "invalid worker reply: \(message)"
        }
    }
}

enum IncomingFrame: Sendable {
    case token(UInt64, UInt32)
    case reply(WorkerReply)
}

enum FrameCodec {
    static let limit = 16 * 1024 * 1024

    static func encode(_ request: some Encodable) throws -> [UInt8] {
        let json = try JSONEncoder().encode(request)
        guard json.count <= limit else { throw FrameError.tooLarge(json.count) }
        let count = UInt32(json.count)
        var result = [UInt8]()
        result.reserveCapacity(4 + json.count)
        result.append(UInt8(truncatingIfNeeded: count))
        result.append(UInt8(truncatingIfNeeded: count >> 8))
        result.append(UInt8(truncatingIfNeeded: count >> 16))
        result.append(UInt8(truncatingIfNeeded: count >> 24))
        result.append(contentsOf: json)
        return result
    }

    static func decodeBase64(_ bytes: ArraySlice<UInt8>, upTo limit: Int) -> Data? {
        guard bytes.count >= 4, bytes.count.isMultiple(of: 4) else { return nil }
        let padding = bytes.suffix(2).reversed().prefix { $0 == 0x3d }.count
        let byteCount = bytes.count / 4 * 3 - padding
        guard byteCount <= limit else { return nil }
        if padding > 0 {
            let last = bytes[bytes.endIndex - padding - 1]
            guard let value = sextet(last), value.isMultiple(of: 1 << (2 * padding)) else { return nil }
        }
        return bytes.withUnsafeBufferPointer { buffer in
            guard let start = buffer.baseAddress else { return nil }
            let encoded = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: start), count: buffer.count,
                               deallocator: .none)
            guard let data = Data(base64Encoded: encoded), data.count == byteCount else { return nil }
            return data
        }
    }

    private static func sextet(_ byte: UInt8) -> Int? {
        switch byte {
        case 65...90: Int(byte - 65)
        case 97...122: Int(byte - 97) + 26
        case 48...57: Int(byte - 48) + 52
        case 43: 62
        case 47: 63
        default: nil
        }
    }
}

struct FrameDecoder {
    private var header: UInt32 = 0
    private var headerBytes = 0
    private var length: Int?
    private var payload = [UInt8]()
    private(set) var frames = [IncomingFrame]()
    private let jsonDecoder = JSONDecoder()

    init() {
        payload.reserveCapacity(4096)
        frames.reserveCapacity(32)
    }

    mutating func append(_ bytes: UnsafeRawBufferPointer) throws {
        let input = bytes.bindMemory(to: UInt8.self)
        var offset = 0
        while offset < input.count {
            if length == nil {
                while headerBytes < 4 && offset < input.count {
                    header |= UInt32(input[offset]) << (headerBytes * 8)
                    headerBytes += 1
                    offset += 1
                }
                guard headerBytes == 4 else { break }
                let size = Int(header)
                guard size <= FrameCodec.limit else { throw FrameError.tooLarge(size) }
                length = size
                header = 0
                headerBytes = 0
            }
            guard let length else { continue }
            let count = min(length - payload.count, input.count - offset)
            if count > 0 {
                payload.append(contentsOf: input[offset..<(offset + count)])
                offset += count
            }
            if payload.count == length {
                if let token = payload.withUnsafeBufferPointer({ bytes in
                    var parser = TokenParser(bytes)
                    return parser.parse()
                }) {
                    frames.append(.token(token.0, token.1))
                } else {
                    do {
                        let fields = try JSONFields(payload[...], selecting: ["type", "png_b64", "embeddings"])
                        let type = if let rawType = fields["type"], rawType.count <= 2 + 6 * "image_result".count {
                            try fields.decode(String.self, "type")
                        } else {
                            nil as String?
                        }
                        switch type {
                        case "image_result":
                            frames.append(.reply(.imageResult(try WorkerImageReply(fields["png_b64"], in: payload))))
                        case "embed_result":
                            frames.append(.reply(.embedResult(try WorkerEmbeddingReply(fields, in: payload))))
                        default:
                            let data = Data(payload)
                            guard String(data: data, encoding: .utf8) != nil else {
                                throw FrameError.invalidJSON("reply is not UTF-8")
                            }
                            let reply = try jsonDecoder.decode(WorkerReply.self, from: data)
                            frames.append(.reply(try reply.validatePayload(payload)))
                        }
                    } catch let error as DecodingError {
                        switch error {
                        case .keyNotFound(let key, _):
                            throw FrameError.invalidJSON("missing field '\(key.stringValue)'")
                        case .valueNotFound(_, let context), .typeMismatch(_, let context), .dataCorrupted(let context):
                            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
                            let detail = path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
                            throw FrameError.invalidJSON(detail)
                        @unknown default:
                            throw FrameError.invalidJSON(String(describing: error))
                        }
                    } catch let error as WorkerEngineError {
                        throw error
                    } catch let error as FrameError {
                        throw error
                    } catch {
                        throw FrameError.invalidJSON("invalid reply fields")
                    }
                }
                payload.removeAll(keepingCapacity: length <= 4096)
                self.length = nil
            }
        }
    }

    mutating func clearFrames() {
        frames.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        guard headerBytes == 0, length == nil else { throw FrameError.truncated }
    }
}

// The common token frame is parsed in place; other valid JSON goes through Codable.
private struct TokenParser {
    let bytes: UnsafeBufferPointer<UInt8>
    var index = 0

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    mutating func parse() -> (UInt64, UInt32)? {
        guard match("{") else { return nil }
        var isToken = false
        var id: UInt64?
        var token: UInt32?
        while true {
            if match("\"type\"") {
                guard !isToken, match(":"), match("\"token\"") else { return nil }
                isToken = true
            } else if match("\"id\"") {
                guard id == nil, match(":"), match("\"r"), let value = number(), endString() else { return nil }
                id = value
            } else if match("\"t\"") {
                guard token == nil, match(":"), let value = jsonNumber() else { return nil }
                token = UInt32(exactly: value)
                guard token != nil else { return nil }
            } else {
                return nil
            }
            if match("}") { break }
            guard match(",") else { return nil }
        }
        whitespace()
        guard index == bytes.count, isToken, let id, let token else { return nil }
        return (id, token)
    }

    mutating func endString() -> Bool {
        guard index < bytes.count, bytes[index] == 34 else { return false }
        index += 1
        return true
    }

    mutating func jsonNumber() -> UInt64? {
        whitespace()
        return number()
    }

    mutating func match(_ literal: StaticString) -> Bool {
        whitespace()
        guard index + literal.utf8CodeUnitCount <= bytes.count else { return false }
        for i in 0..<literal.utf8CodeUnitCount where bytes[index + i] != literal.utf8Start[i] {
            return false
        }
        index += literal.utf8CodeUnitCount
        return true
    }

    mutating func number() -> UInt64? {
        guard index < bytes.count, (48...57).contains(bytes[index]) else { return nil }
        let start = index
        var value: UInt64 = 0
        while index < bytes.count, (48...57).contains(bytes[index]) {
            let (timesTen, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (next, overflow2) = timesTen.addingReportingOverflow(UInt64(bytes[index] - 48))
            guard !overflow1, !overflow2 else { return nil }
            value = next
            index += 1
        }
        guard index - start == 1 || bytes[start] != 48 else { return nil }
        return value
    }

    mutating func whitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0a, 0x0d: index += 1
            default: return
            }
        }
    }
}
