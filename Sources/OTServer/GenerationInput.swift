// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTPrompt
import OTScheduler

enum GenerationRoute: Sendable {
    case generate, chat, completions, chatCompletions

    var isChat: Bool { self == .chat || self == .chatCompletions }
    var isOpenAI: Bool { self == .completions || self == .chatCompletions }
}

struct GenerationInput: Sendable {
    let route: GenerationRoute
    let model: String
    let prompt: String
    let messages: [ChatMessage]
    let raw: Bool
    let think: Bool
    let stream: Bool
    let includeUsage: Bool
    let greedyFallback: Bool
    let maxNew: Int
    let numCtx: Int
    let keepAlive: KeepAlive
    let stops: [String]

    var maxSeq: Int { ((numCtx + 31) / 32) * 32 }
    var hasInput: Bool { route.isChat ? !messages.isEmpty : !prompt.isEmpty || !messages.isEmpty }

    init(_ body: GenerationBody, route: GenerationRoute, strictSampling: Bool, defaultContextLength: Int) throws {
        try body.validate(for: route)
        self.route = route
        guard !body.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name a model.", param: "model")
        }
        model = body.model
        prompt = body.prompt?.text ?? ""
        raw = route == .completions || (route == .generate && body.raw == true)
        think = !route.isOpenAI && body.think == true
        stream = body.stream ?? !route.isOpenAI
        includeUsage = body.streamOptions?.includeUsage == true
        keepAlive = route.isOpenAI ? .seconds(300) : body.keepAlive ?? .seconds(300)
        stops = (route.isOpenAI ? body.stop : body.options?.stop)?.values ?? []
        numCtx = body.options?.numCtx ?? defaultContextLength
        guard numCtx > 0, numCtx <= Int.max - 31 else {
            throw APIError.badRequest("Field 'num_ctx' must be a positive context size.", param: "num_ctx")
        }

        let temperatures = [body.temperature, body.options?.temperature].compactMap { $0 }
        guard temperatures.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw APIError.badRequest("Field 'temperature' must be a nonnegative number.", param: "temperature")
        }
        let positiveTemperature = temperatures.contains { $0 > 0 }
        let control = body.samplingControl ?? body.options?.samplingControl
        if strictSampling {
            if let control {
                throw APIError.badRequest("Field '\(control)' is unsupported with --strict-sampling.", param: control)
            }
            if positiveTemperature {
                throw APIError.badRequest("Field 'temperature' must be 0 with --strict-sampling.", param: "temperature")
            }
        }
        greedyFallback = positiveTemperature || control != nil

        let limit = route.isOpenAI ? body.maxCompletionTokens ?? body.maxTokens : body.options?.numPredict
        if !route.isOpenAI, limit == -1 || limit == -2 {
            maxNew = Int.max
        } else {
            let field = route.isOpenAI ? "max_tokens" : "num_predict"
            guard (limit ?? 0) >= 0 else {
                throw APIError.badRequest("Field '\(field)' must be nonnegative.", param: field)
            }
            maxNew = limit ?? 256
        }

        if route.isChat {
            messages = body.messages?.map(\.templateMessage) ?? []
        } else if let system = body.system, !system.isEmpty {
            guard !raw else { throw APIError.badRequest("Field 'system' cannot be used with 'raw'.", param: "system") }
            messages = [["role": "system", "content": system]]
        } else {
            messages = []
        }
        if route.isOpenAI {
            if route.isChat && messages.isEmpty {
                throw APIError.badRequest("Field 'messages' must contain a message.", param: "messages")
            }
            if !route.isChat && body.prompt == nil {
                throw APIError.badRequest("Missing field 'prompt'.", param: "prompt")
            }
        }
    }
}

extension KeepAlive {
    var isImmediate: Bool {
        switch self {
        case .seconds(let value):
            value == 0
        case .duration(let value):
            Double(value) == 0
                || value.wholeMatch(of: /[+-]?(?:(?:0+(?:\.0*)?|\.0+)(?:ns|us|µs|μs|ms|s|m|h))+/) != nil
        }
    }
}
