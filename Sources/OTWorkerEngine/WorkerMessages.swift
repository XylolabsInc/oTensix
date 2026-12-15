// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine

public struct ChatMessage: Sendable, Equatable, Codable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct WorkerHello: Sendable, Equatable {
    public let proto: Int
    public let tensixRunner: String
    public let ttnn: String
    public let device: DeviceInfo?
    public let features: [String]

    func requireImage() throws {
        guard features.contains("image") else {
            throw ImageFeatureUnavailable(installedVersion: tensixRunner)
        }
    }

    func requireImageGeneration() throws {
        guard features.contains("image_generation") else {
            throw ImageGenerationError.invalid(
                "The installed worker (\(tensixRunner)) does not support image generation.", param: "model"
            )
        }
    }

    func requireForecast() throws {
        guard features.contains("forecast") else {
            throw ForecastFeatureUnavailable(installedVersion: tensixRunner)
        }
    }

    func requireEmbedding() throws {
        guard features.contains("embed") else {
            throw EmbeddingError("The installed worker (\(tensixRunner)) does not support embeddings.", param: "model")
        }
    }

    func requireAudio(_ feature: AudioFeature) throws {
        guard features.contains(feature.rawValue) else {
            throw AudioFeatureUnavailable(feature, installedVersion: tensixRunner)
        }
    }
}

enum RequestType: String, Codable, Sendable {
    case hello, load, generate, forecast, transcribe, speak, cancel, encode, render, unload, exit
}

struct WorkerRequest: Codable, Sendable {
    var type: RequestType
    var proto: Int?
    var dir: String?
    var maxSeq: Int?
    var trace: Bool?
    var traceMB: Int?
    var deviceID: Int?
    var kernels: Bool?
    var id: String?
    var tokens: [UInt32]?
    var maxNew: Int?
    var stopIDs: [UInt32]?
    var image: String?
    var series: [[Double?]]?
    var horizon: Int?
    var audio: String?
    var notifyStart: Bool?
    var text: String?
    var out: String?
    var speaker: String?
    var language: String?
    var instruct: String?
    var refAudio: String?
    var refText: String?
    var xVectorOnly: Bool?
    var seed: Int?
    var greedy: Bool?
    var messages: [ChatMessage]?
    var think: Bool?

    private enum CodingKeys: String, CodingKey {
        case type, proto, dir, maxSeq = "max_seq", trace, traceMB = "trace_mb", deviceID = "device_id", kernels
        case id, tokens, maxNew = "max_new", stopIDs = "stop_ids", image, series, horizon, audio, text, out
        case notifyStart = "notify_start", speaker, language, instruct, refAudio = "ref_audio", refText = "ref_text"
        case xVectorOnly = "x_vector_only", seed, greedy, messages, think
    }
}

enum ReplyType: String, Decodable, Sendable {
    case hello, loaded, token, done, forecastResult = "forecast_result", error, encoded, rendered, unloaded
    case embedStart = "embed_start", embedResult = "embed_result"
    case imageProgress = "image_progress", imageResult = "image_result"
    case released, status
    case audioStart = "audio_start", transcript, speechResult = "speech_result"
}

enum WorkerReply: Decodable, Sendable {
    case hello(WorkerHello)
    case loaded(LoadInfo)
    case token(id: String, UInt32)
    case done(id: String, DoneInfo)
    case forecastResult(id: String, ForecastResult)
    case embedStart(id: String)
    case embedResult(WorkerEmbeddingReply)
    case imageProgress(WorkerImageProgress)
    case imageResult(WorkerImageReply)
    case audioStart(id: String)
    case transcript(id: String, TranscriptResult)
    case speechResult(id: String, SpeechResult)
    case error(id: String?, WorkerEngineError)
    case encoded([UInt32])
    case rendered(String)
    case unloaded
    case released(String)
    case status(String)

    var type: ReplyType {
        switch self {
        case .hello: .hello
        case .loaded: .loaded
        case .token: .token
        case .done: .done
        case .forecastResult: .forecastResult
        case .embedStart: .embedStart
        case .embedResult: .embedResult
        case .imageProgress: .imageProgress
        case .imageResult: .imageResult
        case .audioStart: .audioStart
        case .transcript: .transcript
        case .speechResult: .speechResult
        case .error: .error
        case .encoded: .encoded
        case .rendered: .rendered
        case .unloaded: .unloaded
        case .released: .released
        case .status: .status
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, proto, tensixRunner = "tensix_runner", ttnn, device, family, maxSeq = "max_seq", seconds
        case id, token = "t", kind, msg, param, ids, text, features, levels, quantiles, mean, reason, detail
        case segments, audioSeconds = "audio_seconds", samples, sampleRate = "sample_rate"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let type = try fields.decode(ReplyType.self, forKey: .type)
        switch type {
        case .hello:
            let proto = try fields.decode(Int.self, forKey: .proto)
            guard proto == 1 else {
                throw WorkerEngineError.protocolViolation("expected protocol 1, received \(proto)")
            }
            let device = try fields.decode(DeviceInfo?.self, forKey: .device)
            if let device, device.grid.count != 2 {
                throw WorkerEngineError.protocolViolation("hello has an invalid device grid")
            }
            self = .hello(WorkerHello(
                proto: proto, tensixRunner: try fields.decode(String.self, forKey: .tensixRunner),
                ttnn: try fields.decodeIfPresent(String.self, forKey: .ttnn) ?? "unknown", device: device,
                features: try fields.decodeIfPresent([String].self, forKey: .features) ?? []
            ))
        case .loaded:
            let device = try fields.decode(DeviceInfo.self, forKey: .device)
            let maxSeq = try fields.decode(Int.self, forKey: .maxSeq)
            let seconds = try fields.decode(Double.self, forKey: .seconds)
            guard device.grid.count == 2, maxSeq > 0, seconds.isFinite, seconds >= 0 else {
                throw WorkerEngineError.protocolViolation("loaded has an invalid device grid, max_seq, or seconds")
            }
            self = .loaded(LoadInfo(
                family: try fields.decode(String.self, forKey: .family),
                maxSeq: maxSeq, seconds: seconds, device: device
            ))
        case .token:
            self = .token(id: try fields.decode(String.self, forKey: .id), try fields.decode(UInt32.self, forKey: .token))
        case .done:
            self = .done(id: try fields.decode(String.self, forKey: .id), try DoneInfo(from: decoder))
        case .forecastResult:
            let id = try fields.decode(String.self, forKey: .id)
            let levels = try fields.decode([Double].self, forKey: .levels)
            let quantiles = try fields.decode([[[Double]]].self, forKey: .quantiles)
            let mean = try fields.decode([[Double]].self, forKey: .mean)
            let seconds = try fields.decode(Double.self, forKey: .seconds)
            let horizon = mean.first?.count ?? 0
            guard !levels.isEmpty, levels.allSatisfy(\.isFinite),
                  seconds.isFinite, seconds >= 0,
                  !quantiles.isEmpty, quantiles.count == mean.count, horizon > 0,
                  mean.allSatisfy({ $0.count == horizon && $0.allSatisfy(\.isFinite) }),
                  quantiles.allSatisfy({ series in
                      series.count == levels.count
                          && series.allSatisfy { $0.count == horizon && $0.allSatisfy(\.isFinite) }
                  }) else {
                throw WorkerEngineError.protocolViolation("forecast_result has invalid shape or non-finite values")
            }
            self = .forecastResult(
                id: id,
                ForecastResult(levels: levels, quantiles: quantiles, mean: mean, seconds: seconds)
            )
        case .audioStart:
            self = .audioStart(id: try fields.decode(String.self, forKey: .id))
        case .transcript:
            let segments = try fields.decode([String].self, forKey: .segments)
            let audioSeconds = try fields.decode(Double.self, forKey: .audioSeconds)
            let seconds = try fields.decode(Double.self, forKey: .seconds)
            guard audioSeconds.isFinite, audioSeconds >= 0, seconds.isFinite, seconds >= 0 else {
                throw WorkerEngineError.protocolViolation("transcript has invalid durations")
            }
            self = .transcript(id: try fields.decode(String.self, forKey: .id), TranscriptResult(
                segments: segments, audioSeconds: audioSeconds, seconds: seconds
            ))
        case .speechResult:
            let samples = try fields.decode(Int.self, forKey: .samples)
            let sampleRate = try fields.decode(Int.self, forKey: .sampleRate)
            let seconds = try fields.decode(Double.self, forKey: .seconds)
            guard samples >= 0, sampleRate == 24_000, seconds.isFinite, seconds >= 0 else {
                throw WorkerEngineError.protocolViolation("speech_result has invalid samples, sample_rate, or seconds")
            }
            self = .speechResult(id: try fields.decode(String.self, forKey: .id), SpeechResult(
                samples: samples, sampleRate: sampleRate, seconds: seconds
            ))
        case .error:
            let kind = try fields.decode(String.self, forKey: .kind)
            let id = try fields.decodeIfPresent(String.self, forKey: .id)
            let message = try fields.decode(String.self, forKey: .msg)
            if kind == "internal", try fields.decodeIfPresent(String.self, forKey: .reason) == "reply_too_large" {
                self = .error(id: id, .replyTooLarge(message))
                return
            }
            self = .error(id: id, .worker(
                kind: kind,
                message: message,
                param: kind == "embed" || kind == "image" ? try fields.decodeIfPresent(String.self, forKey: .param) : nil
            ))
        case .embedStart:
            self = .embedStart(id: try fields.decode(String.self, forKey: .id))
        case .imageProgress:
            self = .imageProgress(try WorkerImageProgress(from: decoder))
        case .embedResult, .imageResult:
            throw WorkerEngineError.protocolViolation("\(type.rawValue) must use bounded decoding")
        case .encoded:
            self = .encoded(try fields.decode([UInt32].self, forKey: .ids))
        case .rendered:
            self = .rendered(try fields.decode(String.self, forKey: .text))
        case .unloaded:
            self = .unloaded
        case .released:
            self = .released(Self.oneLine(try fields.decode(String.self, forKey: .reason)))
        case .status:
            self = .status(Self.oneLine(try fields.decode(String.self, forKey: .detail)))
        }
    }

    func validatePayload(_ bytes: [UInt8]) throws -> Self {
        switch self {
        case .loaded(var info):
            if ImageModelFamily(rawValue: info.family) != nil {
                let fields = try JSONFields(bytes[...])
                guard fields.integer("max_seq") == info.maxSeq else {
                    throw WorkerEngineError.protocolViolation("loaded has a non-integer image encoder max_seq")
                }
            } else if let fields = try? JSONFields(bytes[...]), let raw = fields["embedding"] {
                info.embedding = try? EmbeddingMetadata(raw)
                if info.embedding != nil, fields.integer("max_seq") != info.maxSeq {
                    throw WorkerEngineError.protocolViolation("loaded has a non-integer embedding max_seq")
                }
            }
            return .loaded(info)
        case .imageProgress(let progress):
            try progress.validateWire(bytes)
        case .embedStart, .error(id: .some, _):
            _ = try JSONFields(bytes[...])
        default:
            break
        }
        return self
    }

    private static func oneLine(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        return String(String.UnicodeScalarView(scalars)).prefix(200).description
    }
}
