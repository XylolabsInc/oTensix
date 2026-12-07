// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import OTScheduler
import OTPrompt
import OTStore

private struct OllamaModelDetails: Encodable {
    let format = "safetensors"
    let family: String?
    let families: [String]?
    let quantizationLevel: String?

    init(_ model: StoredModel, family: String? = nil) {
        self.family = family
        families = family.map { [$0] }
        let parts = model.name.split(separator: ":", maxSplits: 1)
        quantizationLevel = parts.count == 2 ? String(parts[1]) : nil
    }
}

private struct Tag: Encodable {
    let name: String
    let model: String
    let modifiedAt: Date
    let size: Int64
    let digest: String
    let details: OllamaModelDetails

    init(_ stored: StoredModel) {
        name = stored.name
        model = stored.name
        modifiedAt = stored.manifest.pulledAt
        size = stored.size
        digest = stored.digest
        details = OllamaModelDetails(stored)
    }
}

public struct RunningModels: Codable, Sendable {
    public struct Model: Codable, Sendable {
        public let name: String
        public let model: String
        public let size: UInt64
        public let digest: String?
        public let expiresAt: Date?
        public let chip: Int
        public let maxSeq: Int
        public let contextLength: Int
        public let trace: Bool

        init(_ snapshot: ModelSnapshot, digest: String?) {
            name = snapshot.model
            model = snapshot.model
            size = snapshot.sizeBytes
            self.digest = digest
            expiresAt = snapshot.expiresAt
            chip = snapshot.chip
            maxSeq = snapshot.maxSeq
            contextLength = snapshot.maxSeq
            trace = snapshot.trace
        }
    }

    public struct Loading: Codable, Sendable {
        public let name: String
        public let model: String
        public let chip: Int
        public let since: Date
        public let reload: Bool
        public let detail: String?

        init(_ snapshot: LoadingSnapshot) {
            name = snapshot.model
            model = snapshot.model
            chip = snapshot.chip
            since = snapshot.since
            reload = snapshot.reload
            detail = snapshot.detail
        }
    }

    public struct Released: Codable, Sendable {
        public let name: String
        public let model: String
        public let chip: Int
        public let releasedAt: Date
        public let reason: String

        init(_ snapshot: ReleasedSnapshot) {
            name = snapshot.model
            model = snapshot.model
            chip = snapshot.chip
            releasedAt = snapshot.releasedAt
            reason = snapshot.reason
        }
    }

    public let models: [Model]
    public let loading: [Loading]
    public let released: [Released]
}

private struct ShowResponse: Encodable {
    let modifiedAt: Date
    let details: OllamaModelDetails
    let template: String
    let chatTemplateStatus: String
    let chatTemplateError: String?
    let capabilities: [String]
    let modelInfo: [String: String]
    let formats: [String: Int]
    let files: [Manifest.File]

    init(_ export: ModelDetails) {
        modifiedAt = export.model.manifest.pulledAt
        details = OllamaModelDetails(export.model, family: export.modelType)
        template = export.chatTemplate ?? ""
        chatTemplateStatus = export.chatTemplateError != nil ? "invalid" : (export.hasChatTemplate ? "present" : "missing")
        chatTemplateError = export.chatTemplateError
        capabilities = template.contains("enable_thinking") ? ["completion", "thinking"] : ["completion"]
        var info = ["otensix.commit": export.model.manifest.commit]
        info["general.architecture"] = export.modelType
        modelInfo = info
        formats = export.formats
        files = export.model.manifest.files
    }
}

private struct OpenAIModel: Encodable {
    let id: String
    let object = "model"
    let created: Int64
    let ownedBy: String

    init(_ model: StoredModel) {
        id = model.name
        created = Int64(model.manifest.pulledAt.timeIntervalSince1970)
        ownedBy = model.name.split(separator: "/").dropFirst().first.map(String.init) ?? "otensix"
    }
}

private struct OpenAIModelList: Encodable {
    let object = "list"
    let data: [OpenAIModel]
}

extension Server {
    func tags() async throws -> Response {
        do {
            return try await jsonResponse(["models": store.list().map(Tag.init)])
        } catch let error as ManifestError {
            return try jsonResponse(["error": error.localizedDescription], status: .internalServerError)
        }
    }

    func processes() async throws -> Response {
        let running = await scheduler.snapshot()
        let stored = running.models.isEmpty ? [] : try await store.list()
        let digests = Dictionary(uniqueKeysWithValues: stored.map { ($0.name, $0.digest) })
        return try jsonResponse(RunningModels(
            models: running.models.map { .init($0, digest: digests[$0.model]) },
            loading: running.loading.map { .init($0) }, released: running.released.map { .init($0) }
        ))
    }

    func show(_ request: Request, context: ServerContext) async throws -> Response {
        let body = try await decodeJSON(ModelBody.self, from: request, logger: context.logger)
        let details = try await store.show(body.requestedModel(), selectTemplate: selectChatTemplate)
        return try jsonResponse(ShowResponse(details))
    }

    func delete(_ request: Request, context: ServerContext) async throws -> Response {
        let body = try await decodeJSON(ModelBody.self, from: request, logger: context.logger)
        let model = try await store.remove(body.requestedModel())
        try await scheduler.unload(model)
        return Response(status: .ok)
    }

    func openAIModels() async throws -> Response {
        try await jsonResponse(OpenAIModelList(data: store.list().map(OpenAIModel.init)))
    }

    func openAIModel(_ request: Request) async throws -> Response {
        // Canonical IDs contain slashes and can also arrive as one percent-encoded path component.
        let path = request.uri.path.dropFirst("/v1/models/".count)
        guard let id = path.removingPercentEncoding, !id.isEmpty else {
            throw APIError.badRequest("Invalid model ID.")
        }
        return try await jsonResponse(OpenAIModel(store.model(id)))
    }
}
