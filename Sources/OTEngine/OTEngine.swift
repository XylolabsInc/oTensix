// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
public protocol Engine: Sendable {
    /// Receives load progress and unsolicited changes to an idle engine.
    func setNoticeHandler(_ handler: (@Sendable (EngineNotice) async -> Void)?) async
    /// Canceling a load can leave cleanup in progress. Later engine calls wait
    /// for the engine to reach a consistent state before using it again.
    func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo
    /// Canceling or terminating the consumer stops the generation. Later `load`,
    /// `unload`, and `generate` calls wait for it to stop; if that fails, they
    /// fail without overlapping it. A second generation while the first consumer
    /// is still active is an error.
    /// The worker engine allows 30 seconds on hardware or two hours when
    /// `LoadInfo.device.simulator` is true. `OTENSIX_CANCEL_TIMEOUT` overrides
    /// either default with a positive value below 9e9 seconds. The timeout
    /// restarts at the first token if cancellation was sent before it.
    func generate(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, Error>
    /// Runs an independent Chronos-3 forecast on the loaded export. Canceling the task cancels the
    /// in-flight request in the engine; later engine calls wait for cancellation cleanup to finish.
    func forecast(_ params: ForecastParams) async throws -> ForecastResult
    /// Canceling the task sends cancel and waits for the worker's terminal reply.
    func embed(_ params: EmbeddingParams) async throws -> EmbeddingResult
    /// Canceling the task sends cancel and waits for the terminal reply. A committed result still succeeds.
    func generateImage(_ params: ImageGenerationParams) async throws -> ImageGenerationResult
    /// Transcribes the WAV at an absolute path. The caller owns the file.
    func transcribe(_ params: TranscribeParams) async throws -> TranscriptResult
    /// Writes the synthesized WAV. The caller owns the output and any reference WAV.
    /// Both audio operations wait until the engine is done using the files or the exit deadline passes.
    func speak(_ params: SpeakParams) async throws -> SpeechResult
    func unload() async throws
    /// Stops the engine and waits for it to release the device.
    func shutdown() async
    /// Stops the engine immediately when possible. Returns whether device release was confirmed.
    func forceShutdown() async -> Bool
}

package protocol WorkerLoadIdentity: Engine {
    /// The model whose load was dispatched to the current worker and may still be held.
    var dispatchedModel: ModelRef? { get async }
    var hasConfirmedExit: Bool { get async }
}

package struct EngineUnloadExitUnconfirmed: Error, Sendable {
    package init() {}
}

extension Engine {
    public func setNoticeHandler(_ handler: (@Sendable (EngineNotice) async -> Void)?) async { }
    public func forceShutdown() async -> Bool {
        await shutdown()
        return true
    }
    public func embed(_ params: EmbeddingParams) async throws -> EmbeddingResult {
        throw EmbeddingError("Embeddings require the worker engine.", param: "model")
    }
    public func generateImage(_ params: ImageGenerationParams) async throws -> ImageGenerationResult {
        throw ImageGenerationError.invalid("Image generation requires the worker engine.", param: "model")
    }
    public func transcribe(_ params: TranscribeParams) async throws -> TranscriptResult {
        throw AudioFeatureUnavailable(.transcribe)
    }
    public func speak(_ params: SpeakParams) async throws -> SpeechResult {
        throw AudioFeatureUnavailable(.speech)
    }
}

public enum EngineNotice: Sendable {
    case released(String, workerProcess: UInt64? = nil)
    case status(String)
    case exited(Int, workerProcess: UInt64? = nil)

    /// Identifies the worker within its engine, or nil for an engine without worker processes.
    public var workerProcess: UInt64? {
        switch self {
        case .released(_, let workerProcess), .exited(_, let workerProcess): workerProcess
        case .status: nil
        }
    }
}

/// The worker released or exited before the request produced a token or result.
public struct EngineModelReleased: Error, Sendable, CustomStringConvertible {
    public let notice: EngineNotice

    public init(_ notice: EngineNotice) { self.notice = notice }
    public var description: String { "the worker released its model before the request started" }
}

/// A worker exited before replying to a load.
public struct EngineLoadExited: Error, Sendable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

public struct ModelRef: Sendable, Hashable {
    public let exportDir: String
    public let name: String

    public init(exportDir: String, name: String) {
        self.exportDir = exportDir
        self.name = name
    }
}

public struct LoadOptions: Sendable, Equatable {
    public let maxSeq: Int
    public let trace: Bool
    public let traceMB: Int
    public let deviceID: Int
    public let kernels: Bool
    public let requiresImage: Bool
    public let requiresForecast: Bool
    public let requiresEmbedding: Bool
    public let requiresAudio: AudioFeature?
    public let imageFamily: ImageModelFamily?

    public init(
        maxSeq: Int, trace: Bool = false, traceMB: Int = 0, deviceID: Int = 0, kernels: Bool = false,
        requiresImage: Bool = false, requiresForecast: Bool = false, requiresEmbedding: Bool = false,
        requiresAudio: AudioFeature? = nil, imageFamily: ImageModelFamily? = nil
    ) {
        self.maxSeq = maxSeq
        self.trace = trace
        self.traceMB = traceMB
        self.deviceID = deviceID
        self.kernels = kernels
        self.requiresImage = requiresImage
        self.requiresForecast = requiresForecast
        self.requiresEmbedding = requiresEmbedding
        self.requiresAudio = requiresAudio
        self.imageFamily = imageFamily
    }
}

public struct GenerateParams: Sendable, Equatable {
    public let maxNew: Int
    public let stopIDs: [UInt32]
    public let image: String?

    public init(maxNew: Int, stopIDs: [UInt32] = [], image: String? = nil) {
        self.maxNew = maxNew
        self.stopIDs = stopIDs
        self.image = image
    }
}

public enum TokenEvent: Sendable, Equatable {
    case token(UInt32)
    case done(DoneInfo)
}

public struct DoneInfo: Sendable, Equatable, Codable {
    public enum Reason: String, Sendable, Codable {
        case stop, length, cancel
    }

    public let reason: Reason
    public let nPrompt: Int
    public let nNew: Int
    public let prefillS: Double
    public let decodeS: Double
    public let cpuS: Double

    public init(reason: Reason, nPrompt: Int, nNew: Int, prefillS: Double, decodeS: Double, cpuS: Double) {
        self.reason = reason
        self.nPrompt = nPrompt
        self.nNew = nNew
        self.prefillS = prefillS
        self.decodeS = decodeS
        self.cpuS = cpuS
    }

    private enum CodingKeys: String, CodingKey {
        case reason, nPrompt = "n_prompt", nNew = "n_new", prefillS = "prefill_s", decodeS = "decode_s", cpuS = "cpu_s"
    }
}

public struct DeviceInfo: Sendable, Equatable, Codable {
    public let arch: String
    public let grid: [Int]
    public let dramBanks: Int
    public let l1Bytes: Int
    public let simulator: Bool

    public init(arch: String, grid: [Int], dramBanks: Int, l1Bytes: Int, simulator: Bool) {
        self.arch = arch
        self.grid = grid
        self.dramBanks = dramBanks
        self.l1Bytes = l1Bytes
        self.simulator = simulator
    }

    private enum CodingKeys: String, CodingKey {
        case arch, grid, dramBanks = "dram_banks", l1Bytes = "l1_bytes", simulator
    }
}

public struct LoadInfo: Sendable, Equatable {
    public let family: String
    public let maxSeq: Int
    public let seconds: Double
    public let device: DeviceInfo
    /// Identifies the worker that loaded the model within its engine, when applicable.
    public let workerProcess: UInt64?
    public package(set) var embedding: EmbeddingMetadata?

    public init(
        family: String, maxSeq: Int, seconds: Double, device: DeviceInfo, workerProcess: UInt64? = nil,
        embedding: EmbeddingMetadata? = nil
    ) {
        self.family = family
        self.maxSeq = maxSeq
        self.seconds = seconds
        self.device = device
        self.workerProcess = workerProcess
        self.embedding = embedding
    }
}
