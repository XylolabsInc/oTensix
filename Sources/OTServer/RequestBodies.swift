// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTPrompt
import OTScheduler

struct ModelBody: Decodable {
    let model: String?
    let name: String?
    let stream: Bool?

    enum CodingKeys: String, CodingKey { case model, name, stream }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self)
        model = try fields.decodeRequestValue(String.self, forKey: .model)
        name = try fields.decodeRequestValue(String.self, forKey: .name)
        stream = try fields.decodeRequestValue(Bool.self, forKey: .stream)
    }

    func requestedModel(allowsStream: Bool = false) throws -> String {
        if stream == true && !allowsStream { throw APIError.unsupported("stream") }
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
    let images: [String]
    let system: String?
    let raw: Bool?
    let think: Bool?
    let stream: Bool?
    let keepAlive: KeepAlive?
    let options: Options?
    let maxTokens: Int?
    let maxCompletionTokens: Int?
    let stop: Stops?
    let streamOptions: StreamOptions?
    let nonGreedySamplingField: String?
    private let supplied: Set<CodingKeys>

    var hasImages: Bool { !images.isEmpty || messages?.contains { !$0.images.isEmpty } == true }

    struct Options: Decodable {
        let numPredict: Int?
        let numCtx: Int?
        let stop: Stops?
        let nonGreedySamplingField: String?
        private let supplied: Set<CodingKeys>

        enum CodingKeys: String, CodingKey {
            case numPredict = "num_predict", numCtx = "num_ctx", stop
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.requestFields(CodingKeys.self, allowsSampling: true)
            supplied = try Set(fields.allKeys.filter { try fields.isSupplied($0) })
            numPredict = try fields.decodeRequestValue(Int.self, forKey: .numPredict)
            numCtx = try fields.decodeRequestValue(Int.self, forKey: .numCtx)
            stop = try fields.decodeRequestValue(Stops.self, forKey: .stop)
            nonGreedySamplingField = try decoder.nonGreedySamplingField()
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
            includeUsage = try fields.decodeRequestValue(Bool.self, forKey: .includeUsage)
        }
    }

    enum CodingKeys: String, CodingKey {
        case model, prompt, messages, system, raw, think, stream, options, stop, n
        case keepAlive = "keep_alive", maxTokens = "max_tokens", maxCompletionTokens = "max_completion_tokens"
        case streamOptions = "stream_options", responseFormat = "response_format", toolChoice = "tool_choice"
        case tools, images, format, logprobs, topLogprobs = "top_logprobs", logitBias = "logit_bias"
        case functions, functionCall = "function_call"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self, allowsSampling: true)
        try fields.reject([.tools, .toolChoice, .functions, .functionCall, .format,
                           .responseFormat, .logprobs, .topLogprobs, .logitBias])
        if let n = try fields.decodeRequestValue(Int.self, forKey: .n), n > 1 {
            throw APIError.unsupported("n")
        }
        supplied = try Set(fields.allKeys.filter { try fields.isSupplied($0) })
        model = try fields.requireRequestValue(String.self, forKey: .model)
        prompt = try fields.decodeRequestValue(TextPrompt.self, forKey: .prompt)
        messages = try fields.decodeRequestValue([InputMessage].self, forKey: .messages)
        images = try fields.decodeRequestValue([String].self, forKey: .images) ?? []
        system = try fields.decodeRequestValue(String.self, forKey: .system)
        raw = try fields.decodeRequestValue(Bool.self, forKey: .raw)
        think = try fields.decodeRequestValue(Bool.self, forKey: .think)
        stream = try fields.decodeRequestValue(Bool.self, forKey: .stream)
        keepAlive = try fields.decodeRequestValue(KeepAlive.self, forKey: .keepAlive)
        options = try fields.decodeRequestValue(Options.self, forKey: .options)
        maxTokens = try fields.decodeRequestValue(Int.self, forKey: .maxTokens)
        maxCompletionTokens = try fields.decodeRequestValue(Int.self, forKey: .maxCompletionTokens)
        stop = try fields.decodeRequestValue(Stops.self, forKey: .stop)
        streamOptions = try fields.decodeRequestValue(StreamOptions.self, forKey: .streamOptions)
        nonGreedySamplingField = try decoder.nonGreedySamplingField()
    }

    func validate(for route: GenerationRoute) throws {
        var unsupported: [CodingKeys] = route.isChat ? [.prompt, .system] : [.messages]
        if route != .generate { unsupported += [.raw, .images] }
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
    let images: [ImageInput]

    var templateMessage: ChatMessage {
        images.isEmpty ? ["role": role, "content": content] : ImagePrompt.userMessage(content)
    }

    enum CodingKeys: String, CodingKey {
        case role, content, images, toolCalls = "tool_calls", toolCallID = "tool_call_id", functionCall = "function_call"
    }

    private enum Part: Decodable {
        case text(String)
        case image(ImageInput)

        enum CodingKeys: String, CodingKey { case type, text, imageURL = "image_url" }

        private struct ImageURL: Decodable {
            let url: String
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.requestFields(CodingKeys.self)
            let type = try fields.requireRequestValue(String.self, forKey: .type)
            if type != "image_url" { try fields.reject([.imageURL]) }
            switch type {
            case "text": self = .text(try fields.requireRequestValue(String.self, forKey: .text))
            case "image_url":
                self = .image(.url(try fields.requireRequestValue(ImageURL.self, forKey: .imageURL).url))
            case "input_image", "image": throw APIError.unsupported("images (\(type))")
            default: throw APIError.unsupported("content type '\(type)'")
            }
        }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self)
        try fields.reject([.toolCalls, .toolCallID, .functionCall])
        role = try fields.requireRequestValue(String.self, forKey: .role)
        if role == "tool" || role == "function" { throw APIError.unsupported("tools") }
        var images = (try fields.decodeRequestValue([String].self, forKey: .images) ?? []).map(ImageInput.base64)
        if let text = try? fields.decode(String.self, forKey: .content) {
            content = text
        } else {
            var text = ""
            if let parts = try fields.decodeRequestValue([Part].self, forKey: .content) {
                for part in parts {
                    switch part {
                    case .text(let value): text += value
                    case .image(let image): images.append(image)
                    }
                }
            } else if images.isEmpty {
                throw APIError.badRequest("Missing field 'content'.", param: "content")
            }
            content = text
        }
        guard images.isEmpty || role == "user" else {
            throw APIError.badRequest("Attach images to a user message.", param: "images")
        }
        self.images = images
    }
}
