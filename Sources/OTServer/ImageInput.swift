// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Foundation

enum ImageInput {
    case base64(String)
    case url(String)

    private static let maxBytes = 32 * 1024 * 1024
    private static let maxBase64Bytes = 4 * ((maxBytes + 2) / 3)
    // Leave room for a second attachment so validation can report the image count.
    static let requestLimit = 2 * maxBase64Bytes + jsonRequestLimit

    static func decodeOne(_ images: [Self], for route: GenerationRoute, raw: Bool) throws -> Data? {
        guard images.count <= 1 else {
            throw APIError.badRequest("Field 'images' accepts at most one image per request.", param: "images")
        }
        guard let image = images.first else { return nil }
        guard !raw else {
            throw APIError.badRequest("Field 'raw' cannot be used with an image.", param: "raw")
        }

        let payload: String
        let field: String
        switch image {
        case .base64(let encoded):
            guard route == .generate || route == .chat else { throw APIError.unsupported("images") }
            payload = encoded
            field = "images"
        case .url(let url):
            guard route == .chatCompletions else { throw APIError.unsupported("image_url") }
            payload = try dataURLPayload(url)
            field = "image_url"
        }

        func sizeError() -> APIError {
            .badRequest("Field '\(field)' exceeds the 32 MiB decoded image limit.", param: field)
        }
        guard payload.utf8.count <= maxBase64Bytes else { throw sizeError() }
        guard let data = Data(base64Encoded: payload), !data.isEmpty else {
            throw APIError.badRequest("Field '\(field)' must contain a base64-encoded image.", param: field)
        }
        guard data.count <= maxBytes else { throw sizeError() }
        return data
    }

    private static func dataURLPayload(_ url: String) throws -> String {
        let scheme = url.prefix(6).lowercased()
        if scheme.hasPrefix("http:") || scheme.hasPrefix("https:") {
            throw APIError.badRequest("Field 'image_url' does not accept remote URLs.", param: "image_url")
        }
        let prefix = "data:image/"
        let suffix = ";base64"
        guard let comma = url.firstIndex(of: ",") else { throw invalidDataURL }
        let header = url[..<comma].lowercased()
        guard header.hasPrefix(prefix), header.hasSuffix(suffix), header.count > prefix.count + suffix.count else {
            throw invalidDataURL
        }
        return String(url[url.index(after: comma)...])
    }

    private static var invalidDataURL: APIError {
        .badRequest("Field 'image_url' requires a data:image/...;base64,... URL.", param: "image_url")
    }
}
