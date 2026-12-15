// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import ArgumentParser
import Foundation
import OTEngine
import OTStore
import OTWorkerEngine

struct Image: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Generate a PNG from a text prompt.")

    @Argument(help: "An installed image model name or alias.") var model: String
    @Argument(help: "Text to render as an image.") var prompt: String
    @Option(help: "Destination PNG path.") var out: String
    @Option(help: "Image size as WIDTHxHEIGHT (default: 1024x1024).") var size: String?
    @Option(help: "Inference steps, 2 to 100.") var steps: Int?
    @Option(help: "Unsigned 32-bit seed.") var seed: UInt32?
    @Option(parsing: .unconditional, help: "Model guidance value.") var guidance: String?
    @Option(name: .customLong("device-id"), help: "Device index.") var deviceID = 0

    func validate() throws {
        guard !out.isEmpty else { throw ValidationError("--out requires a nonempty path") }
        guard deviceID >= 0 else { throw ValidationError("--device-id must be nonnegative") }
    }

    func run() async throws {
        let options = try ImageGenerationOptions(
            prompt: prompt, size: size, steps: steps, guidance: guidance.map { try ImageGenerationOptions.exactGuidance($0) },
            seed: seed
        )
        let store = ModelStore()
        let installed = try await installedRunModel(model, in: store)
        guard let family = installed.imageFamily else {
            throw ImageGenerationError.invalid("Field 'model' must name an installed image model.", param: "model")
        }
        let params = try family.resolve(options)
        writeError("Seed: \(params.seed)\n")
        let reference = ModelRef(exportDir: installed.directory.path, name: installed.name)
        let loadOptions = family.loadOptions(deviceID: deviceID)
        let config = try WorkerConfiguration.resolve(home: store.home)
        let log = try WorkerLog(home: store.home, verbose: false)
        let worker = OTWorkerEngine(configuration: config, logger: log.logger, isolateProcessGroup: true)
        let interrupts = RunInterrupts(
            engine: worker, exitAfterGeneration: true,
            cancel: { await worker.cancel() }, kill: { worker.killProcessGroup() }
        )
        guard let task = interrupts.beginTask({ engine in
            _ = try await engine.load(reference, loadOptions)
            return try await engine.generateImage(params)
        }) else { await interrupts.park() }

        let result = await task.result
        await worker.shutdown()
        do {
            let image = try result.get()
            let destination = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
            try interrupts.commit(image.png, to: destination)
        } catch {
            if await interrupts.end() { throw ExitCode(130) }
            writeError(oneLine(error) + "\n")
            log.printTail()
            throw ExitCode.failure
        }
    }
}
