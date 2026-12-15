// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation

public enum AudioFeature: String, Sendable, Equatable {
    case transcribe, speech

    package var modelType: String {
        switch self {
        case .transcribe: "whisper"
        case .speech: "qwen3_tts"
        }
    }

    package func loadOptions(deviceID: Int) -> LoadOptions {
        // The worker takes the position limit from the audio export.
        LoadOptions(maxSeq: 1024, deviceID: deviceID, requiresAudio: self)
    }
}

public struct TranscribeParams: Sendable, Equatable {
    public let audio: String
    public let language: String?

    public init(audio: String, language: String? = nil) {
        self.audio = audio
        self.language = language
    }
}

public struct TranscriptResult: Sendable, Equatable {
    public let segments: [String]
    public let audioSeconds: Double
    public let seconds: Double

    public init(segments: [String], audioSeconds: Double, seconds: Double) {
        self.segments = segments
        self.audioSeconds = audioSeconds
        self.seconds = seconds
    }
}

public struct SpeakParams: Sendable, Equatable {
    public let text: String
    public let out: String
    public let speaker: String?
    public let language: String?
    public let instruct: String?
    public let refAudio: String?
    public let refText: String?
    public let xVectorOnly: Bool?
    public let seed: Int?
    public let greedy: Bool?

    public init(
        text: String, out: String, speaker: String? = nil, language: String? = nil,
        instruct: String? = nil, refAudio: String? = nil, refText: String? = nil,
        xVectorOnly: Bool? = nil, seed: Int? = nil, greedy: Bool? = nil
    ) {
        self.text = text
        self.out = out
        self.speaker = speaker
        self.language = language
        self.instruct = instruct
        self.refAudio = refAudio
        self.refText = refText
        self.xVectorOnly = xVectorOnly
        self.seed = seed
        self.greedy = greedy
    }
}

public struct SpeechResult: Sendable, Equatable {
    public let samples: Int
    public let sampleRate: Int
    public let seconds: Double

    public init(samples: Int, sampleRate: Int, seconds: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.seconds = seconds
    }
}

package struct AudioFeatureUnavailable: LocalizedError {
    let feature: AudioFeature
    let installedVersion: String?

    package init(_ feature: AudioFeature, installedVersion: String? = nil) {
        self.feature = feature
        self.installedVersion = installedVersion
    }

    package var errorDescription: String? {
        if let installedVersion {
            return "Audio requires a version of tensix-runner whose hello.features includes '\(feature.rawValue)'. Installed version is \(installedVersion)."
        }
        return "Audio feature '\(feature.rawValue)' requires the worker engine."
    }
}

package struct AudioRequestError: LocalizedError {
    package enum Kind: String, Sendable {
        case audio, transcribe, speak, internalFailure = "internal"
    }

    package let kind: Kind
    let message: String

    package init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    package var errorDescription: String? { message }
}

package struct AudioWorkerExitUnconfirmed: Error, Sendable, CustomStringConvertible {
    package let exit: Task<Void, Never>
    package let description: String

    package init(exit: Task<Void, Never>, description: String) {
        self.exit = exit
        self.description = description
    }
}
