// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird

private struct Completion: Encodable {
    struct ChatText: Encodable {
        var role: String?
        var content: String?
    }

    struct Choice: Encodable {
        let index = 0
        var text: String?
        var message: ChatText?
        var delta: ChatText?
        var finishReason: String?

        enum CodingKeys: String, CodingKey { case index, text, message, delta, finishReason, logprobs }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(index, forKey: .index)
            try fields.encodeIfPresent(text, forKey: .text)
            try fields.encodeIfPresent(message, forKey: .message)
            try fields.encodeIfPresent(delta, forKey: .delta)
            try fields.encode(finishReason, forKey: .finishReason)
            try fields.encodeNil(forKey: .logprobs)
        }
    }

    struct Usage: Encodable {
        let promptTokens: Int
        let completionTokens: Int
        var totalTokens: Int { promptTokens + completionTokens }

        func encode(to encoder: any Encoder) throws {
            enum CodingKeys: String, CodingKey { case promptTokens, completionTokens, totalTokens }
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(promptTokens, forKey: .promptTokens)
            try fields.encode(completionTokens, forKey: .completionTokens)
            try fields.encode(totalTokens, forKey: .totalTokens)
        }
    }

    let id: String
    let object: String
    let created = Int64(Date.now.timeIntervalSince1970)
    let model: String
    let sampling: String?
    var choices: [Choice] = []
    var usage: Usage?
    let includeUsage: Bool

    init(_ input: GenerationInput) {
        id = (input.route.isChat ? "chatcmpl-" : "cmpl-") + UUID().uuidString.lowercased()
        object = input.route.isChat ? (input.stream ? "chat.completion.chunk" : "chat.completion") : "text_completion"
        model = input.model
        sampling = input.greedyFallback ? "greedy" : nil
        includeUsage = !input.stream || input.includeUsage
    }

    enum CodingKeys: String, CodingKey { case id, object, created, model, sampling, choices, usage }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(object, forKey: .object)
        try fields.encode(created, forKey: .created)
        try fields.encode(model, forKey: .model)
        try fields.encodeIfPresent(sampling, forKey: .sampling)
        try fields.encode(choices, forKey: .choices)
        if includeUsage { try fields.encode(usage, forKey: .usage) }
    }

    func withChoice(_ choice: Choice) -> Self {
        var chunk = self
        chunk.choices = [choice]
        return chunk
    }

    func withUsage(_ result: GenerationResult) -> Self {
        var chunk = self
        chunk.usage = Usage(promptTokens: result.promptEvalCount, completionTokens: result.evalCount)
        return chunk
    }
}

extension Server {
    func openAIGeneration(_ input: GenerationInput, context: ServerContext) async throws -> Response {
        let base = Completion(input)
        let chat = input.route.isChat
        if input.stream {
            return try await streamingResponse(.sse, context: context) { output in
                var sentRole = false
                func sendRole() throws {
                    if chat && !sentRole {
                        try output.write(base.withChoice(.init(delta: .init(role: "assistant", content: ""))))
                        sentRole = true
                    }
                }

                let result = try await generate(input, logger: context.logger, onNotice: { notice in
                    switch notice {
                    case .reloading: try output.comment("reloading \(input.model)")
                    case .status(let detail): try output.comment(detail)
                    }
                }) { delta in
                    try sendRole()
                    let choice = chat ? Completion.Choice(delta: .init(content: delta.content))
                        : Completion.Choice(text: delta.content)
                    try output.write(base.withChoice(choice))
                }
                try sendRole()
                let reason = result.reason == "length" ? "length" : "stop"
                let final = chat ? Completion.Choice(delta: .init(), finishReason: reason)
                    : Completion.Choice(text: "", finishReason: reason)
                try output.write(base.withChoice(final))
                if input.includeUsage { try output.write(base.withUsage(result)) }
                output.endEvents()
            }
        }
        return try await context.whileConnected {
            let result = try await generate(input, logger: context.logger)
            let reason = result.reason == "length" ? "length" : "stop"
            let text = result.text.content
            let choice = chat ? Completion.Choice(message: .init(role: "assistant", content: text), finishReason: reason)
                : Completion.Choice(text: text, finishReason: reason)
            return try jsonResponse(base.withChoice(choice).withUsage(result))
        }
    }
}
