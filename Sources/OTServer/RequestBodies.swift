// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTPrompt
import OTScheduler

struct ModelBody: Decodable {
    let model: String?
    let name: String?
    let stream: Bool?
    private let hasStream: Bool

    enum CodingKeys: String, CodingKey { case model, name, stream }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self)
        model = try fields.decodeIfPresent(String.self, forKey: .model)
        name = try fields.decodeIfPresent(String.self, forKey: .name)
        stream = try fields.decodeIfPresent(Bool.self, forKey: .stream)
        hasStream = fields.contains(.stream)
    }

    func requestedModel(allowsStream: Bool = false) throws -> String {
        if hasStream && !allowsStream { throw APIError.unsupported("stream") }
        guard let model = model ?? name, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name a model.", param: "model")
        }
        return model
    }
}

struct GenerationBody: Decodable {
    let model: String
    let prompt: TextPrompt?
    let messages: [InputMessage]?
    let system: String?
    let raw: Bool?
    let think: Bool?
    let stream: Bool?
    let keepAlive: KeepAlive?
    let options: Options?
    let temperature: Double?
    let maxTokens: Int?
    let maxCompletionTokens: Int?
    let stop: Stops?
    let streamOptions: StreamOptions?
    let samplingControl: String?
    private let supplied: Set<CodingKeys>

    struct Options: Decodable {
        let numPredict: Int?
        let numCtx: Int?
        let temperature: Double?
        let stop: Stops?
        let samplingControl: String?
        private let supplied: Set<CodingKeys>

        enum CodingKeys: String, CodingKey {
            case numPredict = "num_predict", numCtx = "num_ctx", temperature, stop
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.requestFields(CodingKeys.self, allowsSampling: true)
            supplied = Set(fields.allKeys)
            numPredict = try fields.decodeIfPresent(Int.self, forKey: .numPredict)
            numCtx = try fields.decodeIfPresent(Int.self, forKey: .numCtx)
            temperature = try fields.decodeIfPresent(Double.self, forKey: .temperature)
            stop = try fields.decodeIfPresent(Stops.self, forKey: .stop)
            samplingControl = try decoder.samplingControl()
        }

        func validateOpenAI() throws {
            let unsupported: [CodingKeys] = [.numPredict, .stop]
            for key in unsupported where supplied.contains(key) {
                throw APIError.unsupported(key.stringValue)
            }
        }
    }

    struct StreamOptions: Decodable {
        let includeUsage: Bool?
        enum CodingKeys: String, CodingKey { case includeUsage = "include_usage" }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.requestFields(CodingKeys.self)
            includeUsage = try fields.decodeIfPresent(Bool.self, forKey: .includeUsage)
        }
    }

    enum CodingKeys: String, CodingKey {
        case model, prompt, messages, system, raw, think, stream, options, temperature, stop, n
        case keepAlive = "keep_alive", maxTokens = "max_tokens", maxCompletionTokens = "max_completion_tokens"
        case streamOptions = "stream_options", responseFormat = "response_format", toolChoice = "tool_choice"
        case tools, images, format, logprobs, topLogprobs = "top_logprobs", logitBias = "logit_bias"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self, allowsSampling: true)
        try fields.reject([.tools, .toolChoice, .images, .format, .responseFormat, .logprobs, .topLogprobs, .logitBias])
        if let n = try fields.decodeIfPresent(Int.self, forKey: .n), n != 1 {
            throw APIError.badRequest("Field 'n' must be 1.", param: "n")
        }
        supplied = Set(fields.allKeys)
        model = try fields.decode(String.self, forKey: .model)
        prompt = try fields.decodeIfPresent(TextPrompt.self, forKey: .prompt)
        messages = try fields.decodeIfPresent([InputMessage].self, forKey: .messages)
        system = try fields.decodeIfPresent(String.self, forKey: .system)
        raw = try fields.decodeIfPresent(Bool.self, forKey: .raw)
        think = try fields.decodeIfPresent(Bool.self, forKey: .think)
        stream = try fields.decodeIfPresent(Bool.self, forKey: .stream)
        keepAlive = try fields.decodeIfPresent(KeepAlive.self, forKey: .keepAlive)
        options = try fields.decodeIfPresent(Options.self, forKey: .options)
        temperature = try fields.decodeIfPresent(Double.self, forKey: .temperature)
        maxTokens = try fields.decodeIfPresent(Int.self, forKey: .maxTokens)
        maxCompletionTokens = try fields.decodeIfPresent(Int.self, forKey: .maxCompletionTokens)
        stop = try fields.decodeIfPresent(Stops.self, forKey: .stop)
        streamOptions = try fields.decodeIfPresent(StreamOptions.self, forKey: .streamOptions)
        samplingControl = try decoder.samplingControl()
    }

    func validate(for route: GenerationRoute) throws {
        var unsupported: [CodingKeys] = route.isChat ? [.prompt, .system] : [.messages]
        if route != .generate { unsupported.append(.raw) }
        if route.isOpenAI {
            unsupported += [.think, .keepAlive]
            try options?.validateOpenAI()
        } else {
            unsupported += [.stop, .maxTokens, .maxCompletionTokens, .streamOptions]
        }
        for key in unsupported where supplied.contains(key) {
            throw APIError.unsupported(key.stringValue)
        }
    }
}

struct TextPrompt: Decodable {
    let text: String

    init(from decoder: any Decoder) throws {
        let field = try decoder.singleValueContainer()
        if let value = try? field.decode(String.self) {
            text = value
        } else if let values = try? field.decode([String].self), values.count == 1 {
            text = values[0]
        } else {
            throw APIError.badRequest("Field 'prompt' must contain one text prompt.", param: "prompt")
        }
    }
}

struct Stops: Decodable {
    let values: [String]

    init(from decoder: any Decoder) throws {
        let field = try decoder.singleValueContainer()
        if let value = try? field.decode(String.self) {
            values = [value]
        } else {
            values = try field.decode([String].self)
        }
        guard !values.contains(where: \.isEmpty) else {
            throw APIError.badRequest("Field 'stop' cannot contain an empty string.", param: "stop")
        }
    }
}

struct InputMessage: Decodable {
    let role: String
    let content: String

    var templateMessage: ChatMessage { ["role": role, "content": content] }

    enum CodingKeys: String, CodingKey {
        case role, content, images, toolCalls = "tool_calls", toolCallID = "tool_call_id"
    }

    private struct Part: Decodable {
        let text: String
        enum CodingKeys: String, CodingKey { case type, text, imageURL = "image_url" }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.requestFields(CodingKeys.self)
            try fields.reject([.imageURL])
            let type = try fields.decode(String.self, forKey: .type)
            switch type {
            case "text": text = try fields.decode(String.self, forKey: .text)
            case "image_url", "input_image", "image": throw APIError.unsupported("images (\(type))")
            default: throw APIError.unsupported("content type '\(type)'")
            }
        }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self)
        try fields.reject([.images, .toolCalls, .toolCallID])
        role = try fields.decode(String.self, forKey: .role)
        if role == "tool" || role == "function" { throw APIError.unsupported("tools") }
        if let text = try? fields.decode(String.self, forKey: .content) {
            content = text
        } else {
            content = try fields.decode([Part].self, forKey: .content).map(\.text).joined()
        }
    }
}
