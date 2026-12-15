// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Hummingbird
import NIOCore
import OTEngine
import OTScheduler
import OTStore

private let transcriptionLimit = 64 * 1024 * 1024
// Leave room for base64 expansion and the surrounding JSON when supplying a reference WAV.
private let speechLimit = 4 * ((transcriptionLimit + 2) / 3) + jsonRequestLimit

private struct TranscriptionResponse: Encodable {
    struct Usage: Encodable {
        let type = "duration"
        let seconds: Double
    }

    let text: String
    let usage: Usage
}

private struct SpeechBody: Decodable, Sendable {
    enum Format: String, Sendable {
        case wav, pcm
    }

    let model: String
    let input: String
    let voice: String?
    let instructions: String?
    let format: Format
    let language: String?
    let seed: Int?
    let greedy: Bool?
    let referenceAudio: String?
    let referenceText: String?
    let xVectorOnly: Bool?

    enum CodingKeys: String, CodingKey {
        case model, input, voice, instructions, language, seed, greedy, speed
        case responseFormat = "response_format", streamFormat = "stream_format"
        case referenceAudio = "reference_audio", referenceText = "reference_text", xVectorOnly = "x_vector_only"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self)
        func optional<Value: Decodable>(_ type: Value.Type, _ key: CodingKeys) throws -> Value? {
            guard fields.contains(key) else { return nil }
            return try fields.decode(type, forKey: key)
        }

        model = try fields.requireRequestValue(String.self, forKey: .model)
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name a model.", param: "model")
        }
        input = try fields.decode(String.self, forKey: .input)
        try validateWorkerAudioText(input, field: "input")
        guard (1...4096).contains(input.count) else {
            throw APIError.badRequest("Field 'input' must contain 1 to 4096 characters.", param: "input")
        }
        voice = try optional(String.self, .voice)?.lowercased()
        try validateWorkerAudioText(voice, field: "voice")
        instructions = try optional(String.self, .instructions)
        try validateWorkerAudioText(instructions, field: "instructions")
        guard (instructions?.count ?? 0) <= 4096 else {
            throw APIError.badRequest("Field 'instructions' accepts up to 4096 characters.", param: "instructions")
        }
        let responseFormat = try optional(String.self, .responseFormat) ?? "wav"
        guard let format = Format(rawValue: responseFormat) else {
            throw APIError.badRequest("Field 'response_format' must be 'wav' or 'pcm'.", param: "response_format")
        }
        self.format = format
        guard (try optional(Double.self, .speed) ?? 1) == 1 else {
            throw APIError.badRequest("Field 'speed' must be 1.", param: "speed")
        }
        guard (try optional(String.self, .streamFormat) ?? "audio") == "audio" else {
            throw APIError.badRequest("Field 'stream_format' must be 'audio'.", param: "stream_format")
        }
        language = try optional(String.self, .language)
        try validateWorkerAudioText(language, field: "language")
        seed = try optional(Int.self, .seed)
        greedy = try optional(Bool.self, .greedy)
        referenceAudio = try optional(String.self, .referenceAudio)
        referenceText = try optional(String.self, .referenceText)
        try validateWorkerAudioText(referenceText, field: "reference_text")
        xVectorOnly = try optional(Bool.self, .xVectorOnly)
    }
}

private struct SpeechModel: Decodable {
    enum Kind: String, Decodable {
        case base, customVoice = "custom_voice", voiceDesign = "voice_design"
    }

    struct Talker: Decodable {
        let speakers: [String: Int]?
        let languages: [String: Int]?

        enum CodingKeys: String, CodingKey {
            case speakers = "spk_id", languages = "codec_language_id"
        }
    }

    let kind: Kind
    let size: String
    let talker: Talker?

    enum CodingKeys: String, CodingKey {
        case kind = "tts_model_type", size = "tts_model_size", talker = "talker_config"
    }

    func validate(_ body: SpeechBody) throws -> String? {
        var speaker: String?
        if kind == .customVoice {
            let name = body.voice ?? "ryan"
            let speakers = talker?.speakers ?? [:]
            guard speakers[name] != nil else {
                let names = speakers.keys.sorted().joined(separator: ", ")
                throw APIError.badRequest("Field 'voice' must name one of these speakers (\(names)).", param: "voice")
            }
            speaker = name
        } else if body.voice != nil {
            throw APIError.badRequest("Field 'voice' requires a CustomVoice model.", param: "voice")
        }
        if let instructions = body.instructions, !instructions.isEmpty,
           kind == .base || (kind == .customVoice && size == "0b6") {
            throw APIError.badRequest("Field 'instructions' requires VoiceDesign or 1.7B CustomVoice.", param: "instructions")
        }
        if kind == .base {
            guard body.referenceAudio != nil else {
                throw APIError.badRequest("Field 'reference_audio' is required for Base models.", param: "reference_audio")
            }
            if body.xVectorOnly != true,
               body.referenceText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                throw APIError.badRequest(
                    "Field 'reference_text' is required for Base unless x_vector_only is true.", param: "reference_text"
                )
            }
        } else {
            if body.referenceAudio != nil { throw Self.requiresBase("reference_audio") }
            if body.referenceText != nil { throw Self.requiresBase("reference_text") }
            if body.xVectorOnly == true { throw Self.requiresBase("x_vector_only") }
        }
        if let language = body.language?.lowercased(), language != "auto", let languages = talker?.languages,
           languages[language] == nil {
            throw APIError.badRequest("Field 'language' must name a language supported by the model.", param: "language")
        }
        return speaker
    }

    private static func requiresBase(_ field: String) -> APIError {
        .badRequest("Field '\(field)' requires a Base model.", param: field)
    }
}

extension Server {
    func transcription(_ request: Request, context: ServerContext) async throws -> Response {
        let buffer = try await collectAudioBody(request, limit: transcriptionLimit)
        let form = try TranscriptionForm(Data(buffer.readableBytesView), contentType: request.headers[.contentType])
        guard let audio = form.data(.file), WaveFile.isRIFF(audio) else {
            throw APIError.badRequest("Field 'file' must contain a RIFF WAV.", param: "file")
        }
        guard let name = try form.string(.model), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name a model.", param: "model")
        }
        let language = try form.string(.language)
        try validateWorkerAudioText(language, field: "language")
        let format = try form.string(.responseFormat) ?? "json"
        guard format == "json" || format == "text" else {
            throw APIError.badRequest("Field 'response_format' must be 'json' or 'text'.", param: "response_format")
        }
        if let temperature = try form.string(.temperature), Double(temperature) != 0 {
            throw APIError.badRequest("Field 'temperature' must be 0.", param: "temperature")
        }
        if form.data(.prompt) != nil { throw APIError.unsupported("prompt") }

        return try await context.whileConnected {
            let model = try await store.withModel(name) { model in
                try requireAudioModel(model, feature: .transcribe)
                return model
            }
            try Task.checkCancellation()
            let file = try RequestFiles(home: store.home).write(audio, as: .wav, logger: context.logger)
            let retention = RequestFiles.ExitRetention()
            defer { retention.remove(file, logger: context.logger) }

            let result: TranscriptResult
            do {
                let params = TranscribeParams(audio: file.path, language: language)
                let work = scheduledAudioRequest(model, name: name, retention: retention) { current in
                    try requireAudioModel(current, feature: .transcribe)
                    return .transcribe(params)
                }
                guard case .transcript(let transcript) = try await scheduler.audio(work) else {
                    throw HTTPError(.internalServerError)
                }
                result = transcript
            } catch let error as AudioRequestError where error.kind != .internalFailure {
                let field = error.kind == .audio ? "file" : (language == nil ? "model" : "language")
                throw APIError.badRequest("The worker rejected field '\(field)'. \(error.localizedDescription)", param: field)
            }
            try Task.checkCancellation()

            let text = result.segments.joined(separator: " ")
            if format == "text" {
                return Response(status: .ok, headers: [.contentType: "text/plain"],
                                body: .init(byteBuffer: ByteBuffer(string: text + "\n")))
            }
            return try jsonResponse(TranscriptionResponse(text: text, usage: .init(seconds: result.audioSeconds)))
        }
    }

    func speech(_ request: Request, context: ServerContext) async throws -> Response {
        let buffer = try await collectAudioBody(request, limit: speechLimit)
        let body = try decodeJSON(SpeechBody.self, from: buffer, logger: context.logger)
        return try await context.whileConnected {
            let model = try await store.withModel(body.model) { model in
                _ = try speechSpeaker(body, model: model)
                return model
            }
            try Task.checkCancellation()

            let files = RequestFiles(home: store.home)
            let retention = RequestFiles.ExitRetention()
            let reference = try body.referenceAudio.map { base64 in
                guard let wav = Data(base64Encoded: base64), WaveFile.isRIFF(wav) else {
                    throw APIError.badRequest("Field 'reference_audio' must contain a base64 RIFF WAV.", param: "reference_audio")
                }
                return try files.write(wav, as: .wav, logger: context.logger)
            }
            defer { if let reference { retention.remove(reference, logger: context.logger) } }
            let output = try files.create(.wav, logger: context.logger)
            defer { retention.remove(output, logger: context.logger) }

            let out = output.path
            let refAudio = reference?.path
            let work = scheduledAudioRequest(model, name: body.model, retention: retention) { current in
                let speaker = try speechSpeaker(body, model: current)
                return .speak(SpeakParams(
                    text: body.input, out: out, speaker: speaker, language: body.language,
                    instruct: body.instructions, refAudio: refAudio, refText: body.referenceText,
                    xVectorOnly: body.xVectorOnly, seed: body.seed, greedy: body.greedy
                ))
            }
            let result: SpeechResult
            do {
                guard case .speech(let speech) = try await scheduler.audio(work) else {
                    throw HTTPError(.internalServerError)
                }
                result = speech
            } catch let error as AudioRequestError where error.kind != .internalFailure {
                let field = error.kind == .audio ? "reference_audio" : "input"
                throw APIError.badRequest("The worker rejected field '\(field)'. \(error.localizedDescription)", param: field)
            }
            try Task.checkCancellation()
            let wav = try Data(contentsOf: URL(fileURLWithPath: output.path))
            let pcm = try WaveFile.pcm16(in: wav, sampleCount: result.samples)
            let bytes = body.format == .pcm ? pcm : wav
            return Response(status: .ok, headers: [.contentType: "audio/\(body.format.rawValue)"],
                            body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
        }
    }

    private func scheduledAudioRequest(
        _ model: StoredModel, name: String, retention: RequestFiles.ExitRetention,
        operation: @escaping @Sendable (StoredModel) throws -> SchedulerAudioOperation
    ) -> SchedulerAudioRequest {
        SchedulerAudioRequest(
            model: ModelRef(exportDir: model.directory.path, name: model.name), keepAlive: defaultKeepAlive,
            resolve: {
                try await store.withModel(name) { current in
                    let reference = ModelRef(exportDir: current.directory.path, name: current.name)
                    let scheduled = SchedulerModel(reference, sizeBytes: UInt64(current.size))
                    return try SchedulerAudioJob(model: scheduled, installID: current.installID, operation: operation(current))
                }
            },
            isCurrent: { reference, installID in
                let current = try await store.model(name)
                return current.name == reference.name && current.directory.path == reference.exportDir
                    && current.installID == installID
            },
            retainFiles: { retention.retain(until: $0) }
        )
    }
}

private func validateWorkerAudioText(_ value: String?, field: String) throws {
    // Five speech fields at six JSON bytes per UTF-8 byte use at most 15 MiB of the 16 MiB frame.
    let limit = 512 * 1024
    guard (value?.utf8.count ?? 0) <= limit else {
        throw APIError.badRequest("Field '\(field)' accepts up to \(limit) UTF-8 bytes.", param: field)
    }
}

private func collectAudioBody(_ request: Request, limit: Int) async throws -> ByteBuffer {
    if let length = request.headers[.contentLength].flatMap({ Int($0) }), length > limit {
        throw HTTPError(.contentTooLarge)
    }
    do {
        return try await request.body.collect(upTo: limit)
    } catch is NIOTooManyBytesError {
        throw HTTPError(.contentTooLarge)
    }
}

private func requireAudioModel(_ model: StoredModel, feature: AudioFeature) throws {
    guard model.exportModelType == feature.modelType else {
        let family = feature == .transcribe ? "Whisper" : "Qwen3-TTS"
        throw APIError.badRequest("Field 'model' must name a \(family) model.", param: "model")
    }
}

private func speechSpeaker(_ body: SpeechBody, model: StoredModel) throws -> String? {
    try requireAudioModel(model, feature: .speech)
    let url = model.directory.appendingPathComponent("config.json")
    guard let config = try? JSONDecoder().decode(SpeechModel.self, from: Data(contentsOf: url)) else {
        throw APIError.badRequest("Field 'model' must name a supported Qwen3-TTS export.", param: "model")
    }
    return try config.validate(body)
}

private enum WaveFile {
    static func isRIFF(_ data: Data) -> Bool {
        data.count >= 12 && data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WAVE".utf8)
    }

    static func pcm16(in data: Data, sampleCount: Int) throws -> Data {
        let invalid = APIError(status: .internalServerError, message: "Worker returned an invalid PCM16 WAV.")
        guard isRIFF(data) else { throw invalid }
        let samples: Range<Int> = try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func read16(_ offset: Int) -> UInt16 {
                UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            }
            func read32(_ offset: Int) -> Int {
                Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            let end = read32(4) + 8
            guard (12...bytes.count).contains(end) else { throw invalid }
            var offset = 12
            var pcm16 = false
            var samples: Range<Int>?
            while offset + 8 <= end {
                let tag = bytes[offset..<(offset + 4)]
                let length = read32(offset + 4)
                let start = offset + 8
                guard length <= end - start else { throw invalid }
                if tag.elementsEqual("fmt ".utf8), length >= 16 {
                    pcm16 = read16(start) == 1 && read16(start + 2) == 1 && read32(start + 4) == 24_000
                        && read32(start + 8) == 48_000 && read16(start + 12) == 2 && read16(start + 14) == 16
                } else if tag.elementsEqual("data".utf8) {
                    samples = start..<(start + length)
                }
                offset = start + length + length % 2
            }
            guard offset == end, pcm16, let samples, samples.count.isMultiple(of: 2),
                  samples.count / 2 == sampleCount else {
                throw invalid
            }
            return samples
        }
        return data[(data.startIndex + samples.lowerBound)..<(data.startIndex + samples.upperBound)]
    }
}
