// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import OTEngine

package enum SchedulerAudioOperation: Sendable {
    case transcribe(TranscribeParams)
    case speak(SpeakParams)

    var feature: AudioFeature {
        switch self {
        case .transcribe: .transcribe
        case .speak: .speech
        }
    }

    func run(on engine: any Engine) async throws -> SchedulerAudioResult {
        switch self {
        case .transcribe(let params): .transcript(try await engine.transcribe(params))
        case .speak(let params): .speech(try await engine.speak(params))
        }
    }
}

package enum SchedulerAudioResult: Sendable {
    case transcript(TranscriptResult)
    case speech(SpeechResult)
}

package struct SchedulerAudioJob: Sendable {
    let model: SchedulerModel
    let installID: String
    let operation: SchedulerAudioOperation

    package init(model: SchedulerModel, installID: String, operation: SchedulerAudioOperation) {
        self.model = model
        self.installID = installID
        self.operation = operation
    }
}

package struct SchedulerAudioRequest: Sendable {
    let model: ModelRef
    let keepAlive: KeepAlive
    let resolve: @Sendable () async throws -> SchedulerAudioJob
    let isCurrent: @Sendable (ModelRef, String) async throws -> Bool
    let retainFiles: @Sendable (Task<Void, Never>) -> Void

    package init(
        model: ModelRef, keepAlive: KeepAlive,
        resolve: @escaping @Sendable () async throws -> SchedulerAudioJob,
        isCurrent: @escaping @Sendable (ModelRef, String) async throws -> Bool,
        retainFiles: @escaping @Sendable (Task<Void, Never>) -> Void
    ) {
        self.model = model
        self.keepAlive = keepAlive
        self.resolve = resolve
        self.isCurrent = isCurrent
        self.retainFiles = retainFiles
    }
}

struct PreparedAudio: Sendable {
    let request: SchedulerAudioRequest
    let lifetime: Lifetime
}
