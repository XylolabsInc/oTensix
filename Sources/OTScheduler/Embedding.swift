// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import OTEngine

package protocol SchedulerEmbeddingSource: Sendable {
    func resolve() async throws -> (model: SchedulerModel, installID: String, export: EmbeddingExport)
    func isCurrent(_ model: ModelRef, installID: String) async throws -> Bool
}

package struct SchedulerEmbeddingRequest: Sendable {
    let source: any SchedulerEmbeddingSource
    let model: ModelRef
    let inputs: [String]
    let dimensions: Int?
    let truncate: Bool
    let contextLength: Int
    let keepAlive: KeepAlive

    package init(
        source: any SchedulerEmbeddingSource, model: ModelRef, inputs: [String], dimensions: Int?,
        truncate: Bool, contextLength: Int, keepAlive: KeepAlive
    ) {
        self.source = source
        self.model = model
        self.inputs = inputs
        self.dimensions = dimensions
        self.truncate = truncate
        self.contextLength = contextLength
        self.keepAlive = keepAlive
    }
}

package struct SchedulerEmbeddingResult: Sendable {
    package let value: EmbeddingResult
    package let loadDuration: Duration
}

struct PreparedEmbedding: Sendable {
    let request: SchedulerEmbeddingRequest
    let lifetime: Lifetime

    init(_ request: SchedulerEmbeddingRequest) throws {
        lifetime = try request.keepAlive.parse()
        self.request = request
    }
}
