// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Hummingbird
import NIOCore
import OTEngine
import OTScheduler
import OTStore

private struct ImageGenerationBody: Sendable {
    let model: String
    let options: ImageGenerationOptions
    let keepAlive: KeepAlive?

    init(_ bytes: [UInt8]) throws {
        guard let fields = try? JSONFields(bytes[...]) else {
            throw APIError.badRequest("Invalid JSON request.")
        }
        let allowed: Set<String> = ["model", "prompt", "n", "size", "response_format", "output_format", "stream",
                                    "partial_images", "steps", "guidance", "seed", "negative_prompt", "keep_alive"]
        if let key = fields.keys.filter({ !allowed.contains($0) }).min() { throw APIError.unsupported(key) }

        func decode<Value: Decodable>(_ type: Value.Type, _ key: String) throws -> Value? {
            do {
                return try fields.decode(type, key)
            } catch let error as SchedulerError {
                throw error
            } catch {
                throw APIError.badRequest("Invalid field '\(key)'.", param: key)
            }
        }

        func integer(_ key: String) throws -> Int? {
            guard let bytes = fields[key], !bytes.elementsEqual("null".utf8) else { return nil }
            guard let value = fields.integer(key) else {
                throw APIError.badRequest("Field '\(key)' must be an integer.", param: key)
            }
            return value
        }

        guard let model = try decode(String.self, "model"),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name an installed image model.", param: "model")
        }
        guard let prompt = try decode(String.self, "prompt") else {
            throw APIError.badRequest("Field 'prompt' must contain text.", param: "prompt")
        }
        guard try (integer("n") ?? 1) == 1 else { throw APIError.unsupported("n") }
        guard try (decode(String.self, "response_format") ?? "b64_json") == "b64_json" else {
            throw APIError.unsupported("response_format")
        }
        guard try (decode(String.self, "output_format") ?? "png") == "png" else {
            throw APIError.unsupported("output_format")
        }
        guard try decode(Bool.self, "stream") != true else { throw APIError.unsupported("stream") }
        guard try (integer("partial_images") ?? 0) == 0 else { throw APIError.unsupported("partial_images") }
        if let negative = fields["negative_prompt"], !negative.elementsEqual("null".utf8) {
            throw APIError.unsupported("negative_prompt")
        }
        let size = try decode(String.self, "size")
        let seed: UInt32?
        if let value = try integer("seed") {
            guard let valid = UInt32(exactly: value) else {
                throw APIError.badRequest("Field 'seed' must be an integer from 0 to 4294967295.", param: "seed")
            }
            seed = valid
        } else {
            seed = nil
        }
        self.model = model
        let guidance: Int? = try fields["guidance"].flatMap { raw in
            raw.elementsEqual("null".utf8) ? nil : try ImageGenerationOptions.exactGuidance(
                String(decoding: raw, as: UTF8.self), json: true
            )
        }
        options = try ImageGenerationOptions(
            prompt: prompt, size: size == "auto" ? nil : size, steps: integer("steps"),
            guidance: guidance, seed: seed
        )
        keepAlive = try decode(KeepAlive.self, "keep_alive")
    }
}

private func imageResponse(_ result: SchedulerImageResult) -> Response {
    let created = Int(Date().timeIntervalSince1970)
    let prefix = ByteBuffer(string: "{\"created\":\(created),\"data\":[{\"b64_json\":\"")
    let suffix = ByteBuffer(string: "\"}],\"seed\":\(result.image.seed)}")
    let length = prefix.readableBytes + 4 * ((result.image.png.count + 2) / 3) + suffix.readableBytes
    return Response(status: .ok, headers: [.contentType: "application/json"], body: .init(contentLength: length) { writer in
        let png = result.image.png
        defer { withExtendedLifetime(result) {} }
        try await writer.write(prefix)
        // Use multiples of three so only the last segment can produce base64 padding.
        let chunkSize = 48 * 1024
        for start in stride(from: png.startIndex, to: png.endIndex, by: chunkSize) {
            try Task.checkCancellation()
            let chunk = png[start..<min(start + chunkSize, png.endIndex)]
            try await writer.write(ByteBuffer(bytes: chunk.base64EncodedData()))
        }
        try await writer.write(suffix)
        try await writer.finish(nil)
    })
}

extension Server {
    func generateImage(_ request: Request, context: ServerContext) async throws -> Response {
        let body: ImageGenerationBody
        do {
            let buffer = try await request.body.collect(upTo: jsonRequestLimit)
            body = try ImageGenerationBody(Array(buffer.readableBytesView))
        } catch is NIOTooManyBytesError {
            throw HTTPError(.contentTooLarge)
        }
        return try await context.whileConnected {
            let (model, family) = try await store.withImageModel(body.model) { ($0, $0.imageFamily) }
            guard let family else {
                throw APIError.badRequest("Field 'model' must name an installed image model.", param: "model")
            }
            let reference = ModelRef(exportDir: model.directory.path, name: model.name)
            let installID = model.installID
            let scheduled = SchedulerImageRequest(
                model: SchedulerModel(reference, sizeBytes: UInt64(model.size)), family: family, installID: installID,
                params: try family.resolve(body.options), keepAlive: body.keepAlive ?? defaultKeepAlive
            ) {
                try await store.validateImageInstall(reference.name, installID: installID)
            }
            let result = try await scheduler.generateImage(scheduled)
            try Task.checkCancellation()
            return imageResponse(result)
        }
    }
}
