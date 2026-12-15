// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation

/// Keeps the original JSON field bytes for contracts that distinguish integer
/// literals from other numbers or limit the size of parts of a message.
package struct JSONFields {
    private enum InvalidObject: Error { case syntax }
    private let fields: [String: ArraySlice<UInt8>]

    package init(_ bytes: ArraySlice<UInt8>) throws {
        try self.init(bytes, selecting: nil)
    }

    package init(_ bytes: ArraySlice<UInt8>, selecting keys: Set<String>?) throws {
        var scanner = Scanner(bytes)
        // Selected protocol keys are ASCII. Even a Unicode escape uses at most six bytes per character.
        let maxKeyBytes = keys.map { 2 + 6 * ($0.map(\.utf8.count).max() ?? 0) }
        let decoder = JSONDecoder()
        guard scanner.consume(0x7b) else { throw InvalidObject.syntax }
        var fields: [String: ArraySlice<UInt8>] = [:]
        if !scanner.consume(0x7d) {
            repeat {
                let rawKey = try scanner.string()
                guard scanner.consume(0x3a) else { throw InvalidObject.syntax }
                let value = try scanner.value()
                if let maxKeyBytes, rawKey.count > maxKeyBytes { continue }
                let key = try decoder.decode(String.self, from: Data(rawKey))
                if let keys, !keys.contains(key) { continue }
                guard fields.updateValue(value, forKey: key) == nil else { throw InvalidObject.syntax }
            } while scanner.consume(0x2c)
            guard scanner.consume(0x7d) else { throw InvalidObject.syntax }
        }
        scanner.skipWhitespace()
        guard scanner.byte == nil else { throw InvalidObject.syntax }
        self.fields = fields
    }

    package var keys: Dictionary<String, ArraySlice<UInt8>>.Keys { fields.keys }
    package subscript(key: String) -> ArraySlice<UInt8>? { fields[key] }

    package func decode<Value: Decodable>(_ type: Value.Type, _ key: String) throws -> Value? {
        guard let bytes = self[key], !bytes.elementsEqual("null".utf8) else { return nil }
        return try JSONDecoder().decode(type, from: Data(bytes))
    }

    package func integer(_ key: String) -> Int? {
        guard let bytes = self[key] else { return nil }
        let digits = bytes.first == 0x2d ? bytes.dropFirst() : bytes
        guard !digits.isEmpty, digits.count == 1 || digits.first != 0x30,
              digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return Int(String(decoding: bytes, as: UTF8.self))
    }

    package func strings(_ key: String, limit: Int) throws -> [ArraySlice<UInt8>] {
        guard let bytes = self[key] else { throw InvalidObject.syntax }
        var scanner = Scanner(bytes)
        guard scanner.consume(0x5b) else { throw InvalidObject.syntax }
        var values: [ArraySlice<UInt8>] = []
        if !scanner.consume(0x5d) {
            repeat {
                guard values.count < limit else { throw InvalidObject.syntax }
                values.append(try scanner.string().dropFirst().dropLast())
            } while scanner.consume(0x2c)
            guard scanner.consume(0x5d) else { throw InvalidObject.syntax }
        }
        guard scanner.byte == nil else { throw InvalidObject.syntax }
        return values
    }

    private struct Scanner {
        let bytes: ArraySlice<UInt8>
        var index: Int
        var byte: UInt8? { index < bytes.endIndex ? bytes[index] : nil }

        init(_ bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
            index = bytes.startIndex
        }

        mutating func skipWhitespace() {
            while let byte, Self.whitespace(byte) { index += 1 }
        }

        mutating func consume(_ expected: UInt8) -> Bool {
            skipWhitespace()
            guard byte == expected else { return false }
            index += 1
            return true
        }

        mutating func string() throws -> ArraySlice<UInt8> {
            skipWhitespace()
            let start = index
            guard consume(0x22) else { throw InvalidObject.syntax }
            while let byte {
                index += 1
                if byte == 0x22 { return bytes[start..<index] }
                if byte == 0x5c, index < bytes.endIndex { index += 1 }
            }
            throw InvalidObject.syntax
        }

        mutating func value() throws -> ArraySlice<UInt8> {
            skipWhitespace()
            let start = index
            if byte == 0x22 { return try string() }
            if byte == 0x5b || byte == 0x7b {
                var depth = 0
                repeat {
                    guard let byte else { throw InvalidObject.syntax }
                    switch byte {
                    case 0x5b, 0x7b: depth += 1
                    case 0x5d, 0x7d: depth -= 1
                    case 0x22:
                        _ = try string()
                        continue
                    default: break
                    }
                    index += 1
                } while depth > 0
            } else {
                while let byte, !Self.whitespace(byte), byte != 0x2c, byte != 0x7d { index += 1 }
            }
            guard index > start else { throw InvalidObject.syntax }
            return bytes[start..<index]
        }

        static func whitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d
        }
    }
}
