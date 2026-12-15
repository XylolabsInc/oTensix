// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Hummingbird
import NIOCore
import OTEngine
import OTScheduler
import OTStore

private struct StoredEmbeddingSource: SchedulerEmbeddingSource {
    let store: ModelStore
    let name: String

    func resolve() async throws -> (model: SchedulerModel, installID: String, export: EmbeddingExport) {
        try await store.withModel(name) { stored in
            let reference = ModelRef(exportDir: stored.directory.path, name: stored.name)
            let model = SchedulerModel(reference, sizeBytes: UInt64(stored.size))
            return try (model, stored.installID, EmbeddingExport(at: stored.directory))
        }
    }

    func isCurrent(_ model: ModelRef, installID: String) async throws -> Bool {
        let stored = try await store.model(name)
        return stored.name == model.name && stored.directory.path == model.exportDir && stored.installID == installID
    }
}

private struct EmbeddingBody: Sendable {
    enum Format: String, Decodable, Sendable { case float, base64 }

    let model: String
    let inputs: [String]
    let dimensions: Int?
    let truncate: Bool
    let keepAlive: KeepAlive?
    let format: Format

    init(_ bytes: [UInt8], openAI: Bool) throws {
        guard let fields = try? JSONFields(bytes[...]) else {
            throw APIError.badRequest("Invalid JSON request.")
        }
        let common: Set<String> = ["model", "input", "dimensions"]
        let allowed = common.union(openAI ? ["encoding_format", "user"] : ["truncate", "keep_alive", "options"])
        if let field = fields.keys.filter({ !allowed.contains($0) }).min() {
            throw APIError.unsupported(field)
        }

        func decode<Value: Decodable>(_ type: Value.Type, _ key: String) throws -> Value? {
            do {
                return try fields.decode(type, key)
            } catch let error as SchedulerError {
                throw error
            } catch {
                throw APIError.badRequest("Invalid field '\(key)'.", param: key)
            }
        }

        guard let model = try decode(String.self, "model"),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name a model.", param: "model")
        }
        self.model = model
        if let text = try? fields.decode(String.self, "input") {
            inputs = [text]
        } else if let texts = try decode([String].self, "input") {
            inputs = texts
        } else {
            throw APIError.badRequest("Missing field 'input'.", param: "input")
        }
        try EmbeddingLimits.validateInputs(inputs)

        if let raw = fields["dimensions"], !raw.elementsEqual("null".utf8) {
            guard let width = fields.integer("dimensions"), (1...EmbeddingLimits.dimensions).contains(width) else {
                throw APIError.badRequest("Invalid field 'dimensions'.", param: "dimensions")
            }
            dimensions = width
        } else {
            dimensions = nil
        }

        if openAI {
            format = try decode(Format.self, "encoding_format") ?? .float
            if let user = try decode(String.self, "user"), user.utf8.count > 1024 {
                throw APIError.badRequest("Field 'user' exceeds 1024 UTF-8 bytes.", param: "user")
            }
            truncate = false
            keepAlive = nil
        } else {
            if let options = fields["options"], !options.elementsEqual("null".utf8) {
                guard let object = try? JSONFields(options), object.keys.isEmpty else {
                    throw APIError.badRequest("Field 'options' must be an empty object.", param: "options")
                }
            }
            truncate = try decode(Bool.self, "truncate") ?? true
            keepAlive = try decode(KeepAlive.self, "keep_alive")
            format = .float
        }
    }
}

extension Server {
    func embed(_ request: Request, context: ServerContext, openAI: Bool) async throws -> Response {
        let start = ContinuousClock.now
        let body: EmbeddingBody
        do {
            let buffer = try await request.body.collect(upTo: jsonRequestLimit)
            body = try EmbeddingBody(Array(buffer.readableBytesView), openAI: openAI)
        } catch is NIOTooManyBytesError {
            throw HTTPError(.contentTooLarge)
        }
        return try await context.whileConnected {
            try Task.checkCancellation()
            let model = try await store.model(body.model)
            let reference = ModelRef(exportDir: model.directory.path, name: model.name)
            let result = try await scheduler.embed(SchedulerEmbeddingRequest(
                source: StoredEmbeddingSource(store: store, name: body.model), model: reference,
                inputs: body.inputs, dimensions: body.dimensions, truncate: body.truncate,
                contextLength: contextLength, keepAlive: body.keepAlive ?? defaultKeepAlive
            ))
            try Task.checkCancellation()
            let modelJSON = String(decoding: try encodeJSON(body.model), as: UTF8.self)
            let tokens = result.value.promptTokens
            if openAI {
                let vectors = switch body.format {
                case .float:
                    result.value.vectors.map(EmbeddingJSON.vector)
                case .base64:
                    try result.value.base64.map { String(decoding: try encodeJSON($0), as: UTF8.self) }
                }
                let entries = vectors.enumerated().map { index, vector in
                    #"{"object":"embedding","index":\#(index),"embedding":\#(vector)}"#
                }.joined(separator: ",")
                return jsonResponse(bytes: Data("""
                    {"object":"list","data":[\(entries)],"model":\(modelJSON),
                    "usage":{"prompt_tokens":\(tokens),"total_tokens":\(tokens)}}
                    """.utf8))
            }
            let vectors = EmbeddingJSON.batch(result.value.vectors)
            let total = nanoseconds(start.duration(to: .now))
            let load = nanoseconds(result.loadDuration)
            return jsonResponse(bytes: Data("""
                {"model":\(modelJSON),"embeddings":\(vectors),"total_duration":\(total),
                "load_duration":\(load),"prompt_eval_count":\(tokens)}
                """.utf8))
        }
    }
}
