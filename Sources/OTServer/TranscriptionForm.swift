// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation

struct TranscriptionForm {
    enum Field: String {
        case file, model, language, responseFormat = "response_format", temperature, prompt
    }

    private let bytes: Data
    private let parts: [Field: Range<Data.Index>]

    init(_ bytes: Data, contentType: String?) throws {
        let malformed = APIError.badRequest(
            "Field 'file' requires a valid multipart/form-data request with a boundary.", param: "file"
        )
        let boundaryCharacters = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'()+_,-./:=? ".utf8
        guard let contentType, let header = FormHeader(contentType), header.value == "multipart/form-data",
              let boundary = header.parameters["boundary"], (1...70).contains(boundary.utf8.count),
              !boundary.hasSuffix(" "), boundary.utf8.allSatisfy(boundaryCharacters.contains) else {
            throw malformed
        }

        let marker = Data("--\(boundary)".utf8)
        let delimiter = Data("\r\n--\(boundary)".utf8)
        let headerSeparator = Data("\r\n\r\n".utf8)

        func boundaryEnd(after markerEnd: Int) -> (next: Int, final: Bool)? {
            var end = markerEnd
            let final = bytes[end...].starts(with: [45, 45])
            if final { end += 2 }
            while end < bytes.endIndex && (bytes[end] == 32 || bytes[end] == 9) { end += 1 }
            if final && end == bytes.endIndex { return (end, true) }
            guard bytes[end...].starts(with: [13, 10]) else { return nil }
            return (end + 2, final)
        }

        func nextBoundary(from start: Int) -> (start: Int, next: Int, final: Bool)? {
            var search = start
            while let match = bytes.range(of: delimiter, in: search..<bytes.endIndex) {
                if let end = boundaryEnd(after: match.upperBound) {
                    return (match.lowerBound, end.next, end.final)
                }
                // A delimiter prefix can appear in a WAV without ending its part.
                search = match.upperBound
            }
            return nil
        }

        var boundaryLine: (next: Int, final: Bool)
        if bytes.starts(with: marker), let end = boundaryEnd(after: bytes.startIndex + marker.count) {
            boundaryLine = end
        } else if let first = nextBoundary(from: bytes.startIndex) {
            boundaryLine = (first.next, first.final)
        } else {
            throw malformed
        }

        var parts: [Field: Range<Data.Index>] = [:]
        while !boundaryLine.final {
            let start = boundaryLine.next
            guard let next = nextBoundary(from: start),
                  let separator = bytes.range(of: headerSeparator, in: start..<next.start),
                  let name = Self.partName(in: bytes[start..<separator.lowerBound]) else {
                throw malformed
            }
            if let field = Field(rawValue: name) {
                guard parts[field] == nil else {
                    throw APIError.badRequest("Field '\(name)' must appear once.", param: name)
                }
                parts[field] = separator.upperBound..<next.start
            }
            boundaryLine = (next.next, next.final)
        }
        self.bytes = bytes
        self.parts = parts
    }

    func data(_ field: Field) -> Data? { parts[field].map { bytes[$0] } }

    func string(_ field: Field) throws -> String? {
        guard let data = data(field) else { return nil }
        guard let value = String(bytes: data, encoding: .utf8) else {
            throw APIError.badRequest("Field '\(field.rawValue)' must be UTF-8.", param: field.rawValue)
        }
        return value
    }

    private static func partName(in bytes: Data) -> String? {
        var headers: [String] = []
        for line in String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n") {
            if line.utf8.first == 32 || line.utf8.first == 9 {
                guard !headers.isEmpty else { return nil }
                headers[headers.count - 1] += line
            } else {
                headers.append(line)
            }
        }
        var name: String?
        for line in headers {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            guard pair[0].lowercased() == "content-disposition" else { continue }
            guard name == nil, let header = FormHeader(String(pair[1])), header.value == "form-data",
                  let field = header.parameters["name"], !field.isEmpty else {
                return nil
            }
            name = field
        }
        return name
    }
}

private struct FormHeader {
    let value: String
    let parameters: [String: String]

    init?(_ text: String) {
        let start = text.firstIndex(of: ";") ?? text.endIndex
        let value = text[..<start].trimmingCharacters(in: .whitespaces).lowercased()
        guard !value.isEmpty else { return nil }
        var rest = text[start...]
        var parameters: [String: String] = [:]
        // Values can be quoted, with escapes and embedded semicolons in filenames.
        let parameter = #/;[ \t]*([^;=\s]+)[ \t]*=[ \t]*(?:"((?:[^"\\]|\\.)*)"|([^;\s"]+))[ \t]*/#
        while !rest.isEmpty {
            guard let match = rest.prefixMatch(of: parameter) else { return nil }
            let (_, key, quoted, plain) = match.output
            let name = key.lowercased()
            guard parameters[name] == nil else { return nil }
            if let quoted {
                parameters[name] = quoted.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            } else if let plain {
                parameters[name] = String(plain)
            }
            rest = rest[match.range.upperBound...]
        }
        self.value = value
        self.parameters = parameters
    }
}
