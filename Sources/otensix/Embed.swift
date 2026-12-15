// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import ArgumentParser
import Foundation
import OTEngine
import OTStore
import OTWorkerEngine

struct Embed: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Embed texts with an installed text embedding export.")

    @Argument(help: "An installed text embedding model name or alias.") var model: String
    @Argument(help: "One to 64 texts. Use -- before a text beginning with a hyphen.") var texts: [String]
    @Option(name: .customLong("device-id"), help: "Device index.") var deviceID = 0
    @Option(name: .customLong("max-seq"), help: "Maximum tokens per text, including special tokens.") var maxSeq = 4096
    @Option(help: "Width of each embedding. Defaults to the model's native width.") var dimensions: Int?
    @Flag(help: "Truncate overlong texts.") var truncate = false

    func validate() throws {
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("MODEL must name a model.")
        }
        guard deviceID >= 0 else { throw ValidationError("--device-id must be nonnegative.") }
        guard maxSeq > 0 else { throw ValidationError("--max-seq must be positive.") }
        try EmbeddingLimits.validateInputs(texts)
    }

    func run() async throws {
        let store = ModelStore()
        let installed = try await store.model(model)
        let export = try EmbeddingExport(at: installed.directory)
        _ = try export.metadata.width(for: dimensions)
        let limit = min(maxSeq, export.contextLimit)
        let allocation = try EmbeddingLimits.allocation(for: limit)
        let configuration = try WorkerConfiguration.resolve(home: store.home)
        let log = try WorkerLog(home: store.home, verbose: false)
        let worker = OTWorkerEngine(configuration: configuration, logger: log.logger, isolateProcessGroup: true)
        let interrupts = RunInterrupts(
            engine: worker, exitAfterGeneration: true,
            cancel: { await worker.cancel() }, kill: { worker.killProcessGroup() }
        )
        do {
            let loaded = try await worker.load(
                ModelRef(exportDir: installed.directory.path, name: installed.name),
                LoadOptions(maxSeq: allocation, deviceID: deviceID, requiresEmbedding: true)
            )
            guard loaded.embedding == export.metadata else {
                throw EmbeddingError("The worker's embedding metadata does not match the export.", param: "model")
            }
            let params = EmbeddingParams(inputs: texts, truncate: truncate, dimensions: dimensions,
                                         maxTokens: min(limit, loaded.maxSeq))
            guard let task = interrupts.beginTask({ try await $0.embed(params) }) else { await interrupts.park() }
            let result = await task.result
            let interrupted = await interrupts.end()
            await worker.shutdown()
            if interrupts.isTerminating { await interrupts.park() }
            if interrupted { throw ExitCode(130) }
            writeOutput(EmbeddingJSON.batch(try result.get().vectors) + "\n")
        } catch {
            await worker.shutdown()
            if interrupts.isTerminating { await interrupts.park() }
            if error is ExitCode { throw error }
            writeError(oneLine(error) + "\n")
            log.printTail()
            throw ExitCode.failure
        }
    }
}
