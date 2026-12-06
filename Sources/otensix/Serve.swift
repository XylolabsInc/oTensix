// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Foundation
import Logging
import OTScheduler
import OTServer
import OTStore
import OTWorkerEngine

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve models over HTTP.")

    @Flag(help: "Reject requests that ask for non-greedy sampling.") var strictSampling = false
    @Option(help: "Listen address (host or host:port).") var host: String?
    @Option(help: "Default context length, rounded up to a multiple of 32 (minimum: 32).")
    var contextLength: Int?
    @Option(name: .customLong("device-id"), help: "Chip ID. Repeat to serve multiple chips (default: 0).")
    var deviceIDs: [Int] = []
    @Flag(help: .hidden) var fakeEngine = false

    func run() async throws {
        let address = try ServerAddress(host)
        guard deviceIDs.allSatisfy({ $0 >= 0 }) else {
            throw ValidationError("Device IDs must be nonnegative.")
        }
        let configuredContext: Int
        if let contextLength {
            configuredContext = contextLength
        } else if let value = ProcessInfo.processInfo.environment["OTENSIX_CONTEXT_LENGTH"] {
            guard let parsed = Int(value) else {
                throw ValidationError("OTENSIX_CONTEXT_LENGTH must be an integer of at least 32.")
            }
            configuredContext = parsed
        } else {
            configuredContext = 4096
        }
        guard configuredContext >= 32, configuredContext <= Int.max - 31 else {
            throw ValidationError("Context length must be at least 32 and small enough to round up.")
        }
        let roundedContext = ((configuredContext + 31) / 32) * 32
        let store = ModelStore()
        let workerConfiguration: WorkerConfiguration?
        if fakeEngine {
            workerConfiguration = nil
        } else {
            let configuration = try WorkerConfiguration.resolve(home: store.home)
            let check = try await WorkerCheck.run(configuration: configuration)
            let logger = Logger(label: "otensix.serve")
            logger.info("\(check.logMessage)")
            workerConfiguration = configuration
        }
        let fake = fakeEngine
        let scheduler = try Scheduler(deviceIDs: deviceIDs.isEmpty ? [0] : deviceIDs) { _, _ in
            if fake { return ServeFakeEngine() }
            return OTWorkerEngine(configuration: workerConfiguration)
        }
        try await Server(
            store: store, scheduler: scheduler, strictSampling: strictSampling, contextLength: roundedContext
        ).run(on: address)
    }
}
