// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird

struct OllamaChunk: Encodable {
    struct Message: Encodable {
        let role = "assistant"
        let content: String
        let thinking: String?
    }

    let model: String
    let createdAt = Date.now
    let response: String?
    let thinking: String?
    let message: Message?
    let sampling: String?
    let done: Bool
    let status: String?
    let doneReason: String?
    let totalDuration: Int64?
    let loadDuration: Int64?
    let promptEvalCount: Int?
    let promptEvalDuration: Int64?
    let evalCount: Int?
    let evalDuration: Int64?

    init(input: GenerationInput, text: GenerationText = .init(), final: GenerationResult? = nil, status: String? = nil) {
        let thinking = text.thinking.isEmpty ? nil : text.thinking
        model = input.model
        response = input.route.isChat ? nil : text.content
        self.thinking = input.route.isChat ? nil : thinking
        message = input.route.isChat ? Message(content: text.content, thinking: thinking) : nil
        sampling = input.greedyFallback ? "greedy" : nil
        done = final != nil
        self.status = status
        doneReason = final?.reason
        totalDuration = final?.totalDuration
        loadDuration = final?.loadDuration
        promptEvalCount = final?.promptEvalCount
        promptEvalDuration = final?.promptEvalDuration
        evalCount = final?.evalCount
        evalDuration = final?.evalDuration
    }
}

extension Server {
    func ollamaGeneration(_ input: GenerationInput, context: ServerContext) async throws -> Response {
        if input.stream {
            return try await streamingResponse(.ndjson, context: context) { output in
                let result = try await generate(input, logger: context.logger, onNotice: { notice in
                    let status: String
                    switch notice {
                    case .reloading: status = "reloading"
                    case .status(let detail): status = detail
                    }
                    try output.write(OllamaChunk(input: input, status: status))
                }) { delta in
                    try output.write(OllamaChunk(input: input, text: delta))
                }
                try output.write(OllamaChunk(input: input, final: result))
            }
        }
        return try await context.whileConnected {
            let result = try await generate(input, logger: context.logger)
            return try jsonResponse(OllamaChunk(input: input, text: result.text, final: result))
        }
    }
}
