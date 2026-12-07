// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs
import ArgumentParser
import Foundation
import OTEngine
import OTStore
import OTWorkerEngine

struct Forecast: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Forecast independent time series from CSV with Chronos-3."
    )

    @Argument(help: "An installed Chronos-3 model name or alias.") var name: String
    @Option(name: .customLong("input"), help: "CSV with value or series_id,value columns.") var input: String
    @Option(name: .customLong("horizon"), help: "Number of future steps, 1 to 1024.") var horizon: Int
    @Option(name: .customLong("device-id"), help: "Device index.") var deviceID = 0
    @Flag(help: "Show the worker's standard error.") var verbose = false

    func validate() throws {
        guard !input.isEmpty else { throw ValidationError("--input requires a nonempty path") }
        guard (1...ForecastLimits.maxHorizon).contains(horizon) else {
            throw ValidationError("--horizon must be between 1 and \(ForecastLimits.maxHorizon)")
        }
        guard deviceID >= 0 else { throw ValidationError("--device-id must be nonnegative") }
    }

    func run() async throws {
        let store = ModelStore()
        let workerConfiguration = try WorkerConfiguration.resolve(home: store.home)
        let model: StoredModel
        do {
            model = try await store.model(name)
        } catch ModelLookupError.notFound(let message) {
            if message.hasPrefix("Unknown model alias '") {
                throw RunError("no model or alias named \(escapeControls(name)); use hf.co/<org>/<repo>:<variant>")
            }
            throw RunError("pull it first: otensix pull \(escapeControls(name))")
        }
        guard model.isChronos3 else {
            throw RunError("\(escapeControls(name)) is not a Chronos-3 model")
        }
        let csv = try ForecastCSV.read(at: input)
        let log = try WorkerLog(home: store.home, verbose: verbose)
        let worker = OTWorkerEngine(configuration: workerConfiguration, logger: log.logger, isolateProcessGroup: true)
        let interrupts = RunInterrupts(
            engine: worker, exitAfterGeneration: true,
            cancel: { await worker.cancel() }, kill: { worker.killProcessGroup() }
        )
        do {
            _ = try await worker.load(
                ModelRef(exportDir: model.directory.path, name: model.name),
                LoadOptions(
                    maxSeq: ForecastLimits.maxSeriesLength, trace: false, traceMB: 0,
                    deviceID: deviceID, kernels: false, requiresForecast: true
                )
            )
            if interrupts.isTerminating { await interrupts.park() }
            guard let task = interrupts.beginForecast(ForecastParams(series: csv.series, horizon: horizon)) else {
                await interrupts.park()
            }
            let result: ForecastResult
            let interrupted: Bool
            do {
                result = try await task.value
                interrupted = await interrupts.end()
            } catch {
                let wasInterrupted = await interrupts.end()
                if wasInterrupted {
                    await worker.shutdown()
                    throw ExitCode(130)
                }
                throw error
            }
            await worker.shutdown()
            if interrupts.isTerminating { await interrupts.park() }
            if interrupted { throw ExitCode(130) }
            writeOutput(ForecastCSV.format(seriesIDs: csv.ids, result: result))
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
