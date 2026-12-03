// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import OTScheduler
import OTServer
import OTWorkerEngine

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve models over HTTP.")

    @Flag(help: "Reject requests that ask for non-greedy sampling.") var strictSampling = false
    @Option(help: "Listen address (host or host:port).") var host: String?
    @Option(name: .customLong("device-id"), help: "Chip ID. Repeat to serve multiple chips (default: 0).")
    var deviceIDs: [Int] = []
    @Flag(help: .hidden) var fakeEngine = false

    func run() async throws {
        let address = try ServerAddress(host)
        guard deviceIDs.allSatisfy({ $0 >= 0 }) else {
            throw ValidationError("Device IDs must be nonnegative.")
        }
        let fake = fakeEngine
        let scheduler = try Scheduler(deviceIDs: deviceIDs.isEmpty ? [0] : deviceIDs) { _, _ in
            if fake { return ServeFakeEngine() }
            return OTWorkerEngine()
        }
        try await Server(scheduler: scheduler, strictSampling: strictSampling).run(on: address)
    }
}
