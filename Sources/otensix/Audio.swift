// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import ArgumentParser
import Foundation
import OTEngine
import OTStore
import OTWorkerEngine

struct Transcribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Transcribe a WAV file with Whisper.")

    @Argument(help: "An installed Whisper model name or alias.") var name: String
    @Argument(help: "WAV file to transcribe.") var file: String
    @Option(help: "Whisper language code.") var language: String?
    @Option(name: .customLong("device-id"), help: "Device index.") var deviceID = 0

    func validate() throws {
        guard !file.isEmpty else { throw ValidationError("FILE.wav must be a nonempty path") }
        guard deviceID >= 0 else { throw ValidationError("--device-id must be nonnegative") }
    }

    func run() async throws {
        let params = TranscribeParams(audio: absoluteAudioPath(file), language: language)
        let result = try await runAudio(name, feature: .transcribe, deviceID: deviceID) {
            try await $0.transcribe(params)
        }
        for segment in result.segments { writeOutput(segment + "\n") }
    }
}

struct Speak: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Synthesize a WAV file with Qwen3-TTS.")

    @Argument(help: "An installed Qwen3-TTS model name or alias.") var name: String
    @Argument(help: "Text to speak.") var text: String
    @Option(help: "Output WAV file.") var out: String
    @Option(help: "CustomVoice speaker (default Ryan).") var speaker: String?
    @Option(help: "Auto or a language in the export configuration.") var language: String?
    @Option(help: "VoiceDesign description or 1.7B CustomVoice style.") var instruct: String?
    @Option(name: .customLong("ref-audio"), help: "Base model reference WAV.") var refAudio: String?
    @Option(name: .customLong("ref-text"), help: "Base model reference transcript.") var refText: String?
    @Flag(name: .customLong("x-vector-only"), help: "Use only the reference speaker vector.") var xVectorOnly = false
    @Option(help: "Sampler seed.") var seed: Int?
    @Flag(help: "Use greedy speech synthesis.") var greedy = false
    @Option(name: .customLong("device-id"), help: "Device index.") var deviceID = 0

    func validate() throws {
        guard !text.isEmpty else { throw ValidationError("TEXT must be nonempty") }
        guard !out.isEmpty else { throw ValidationError("--out requires a nonempty path") }
        guard refAudio != "" else { throw ValidationError("--ref-audio requires a nonempty path") }
        guard deviceID >= 0 else { throw ValidationError("--device-id must be nonnegative") }
    }

    func run() async throws {
        let params = SpeakParams(
            text: text, out: absoluteAudioPath(out), speaker: speaker, language: language,
            instruct: instruct, refAudio: refAudio.map(absoluteAudioPath), refText: refText,
            xVectorOnly: xVectorOnly ? true : nil, seed: seed, greedy: greedy ? true : nil
        )
        _ = try await runAudio(name, feature: .speech, deviceID: deviceID) { try await $0.speak(params) }
    }
}

private func absoluteAudioPath(_ path: String) -> String {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
}

private func runAudio<Value: Sendable>(
    _ name: String, feature: AudioFeature, deviceID: Int,
    operation: @escaping @Sendable (any Engine) async throws -> Value
) async throws -> Value {
    let store = ModelStore()
    let model = try await installedRunModel(name, in: store)
    guard model.exportModelType == feature.modelType else {
        let expected = feature == .transcribe ? "Whisper" : "Qwen3-TTS"
        let command = feature == .transcribe ? "transcribe" : "speak"
        throw RunError("otensix \(command) requires a \(expected) model (got \(escapeControls(name)))")
    }
    let configuration = try WorkerConfiguration.resolve(home: store.home)
    let log = try WorkerLog(home: store.home, verbose: false)
    let worker = OTWorkerEngine(configuration: configuration, logger: log.logger, isolateProcessGroup: true)
    let interrupts = RunInterrupts(
        engine: worker, exitAfterGeneration: true,
        cancel: { await worker.cancel() }, kill: { worker.killProcessGroup() }
    )
    var interrupted = false
    do {
        _ = try await worker.load(
            ModelRef(exportDir: model.directory.path, name: model.name), feature.loadOptions(deviceID: deviceID)
        )
        let current = try await store.model(name)
        guard current.name == model.name, current.directory == model.directory, current.installID == model.installID else {
            throw RunError("The installation of \(escapeControls(name)) changed during load.")
        }
        guard let task = interrupts.beginTask(operation) else { await interrupts.park() }
        let result = await task.result
        interrupted = await interrupts.end()
        let value = try result.get()
        if interrupted { throw ExitCode(130) }
        await worker.shutdown()
        if interrupts.isTerminating { await interrupts.park() }
        return value
    } catch {
        if !(error is AudioWorkerExitUnconfirmed) { await worker.shutdown() }
        if interrupts.isTerminating { await interrupts.park() }
        if interrupted { throw ExitCode(130) }
        if error is ExitCode { throw error }
        writeError(oneLine(error) + "\n")
        log.printTail()
        throw ExitCode.failure
    }
}
