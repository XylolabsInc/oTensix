// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Dispatch
import Foundation
import Logging
import OTEngine
import OTScheduler
import OTServer
import OTStore
import OTWorkerEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve models over HTTP.")

    @Flag(help: "Reject requests that ask for non-greedy sampling.") var strictSampling = false
    @Option(help: "Listen address (host or host:port).") var host: String?
    @Option(help: "Default context length, rounded up to a multiple of 32 (minimum: 32).")
    var contextLength: Int?
    @Option(name: .customLong("device-id"), help: "Chip ID. Repeat to serve multiple chips (default: 0).")
    var deviceIDs: [Int] = []
    @Option(help: "Path to a tensix-kernels checkout, used for text generation.") var kernels: String?
    @Flag(help: .hidden) var fakeEngine = false

    func run() async throws {
        let address = try ServerAddress(host)
        guard deviceIDs.allSatisfy({ $0 >= 0 }) else {
            throw ValidationError("Device IDs must be nonnegative.")
        }
        guard kernels != "" else { throw ValidationError("--kernels requires a nonempty path") }
        if let kernels, setenv("TENSIX_KERNELS", kernels, 1) != 0 {
            throw RunError("could not set TENSIX_KERNELS")
        }
        let environment = ProcessInfo.processInfo.environment
        let configuredContext: Int
        if let contextLength {
            configuredContext = contextLength
        } else if let value = environment["OTENSIX_CONTEXT_LENGTH"] {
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
        let store = ModelStore()
        let config = try OtensixConfigFile.load(home: store.home, environment: environment)
        let defaultKeepAlive = try KeepAlive.resolveDefault(config: config, environment: environment)
        let logger = Logger(label: "otensix.serve")
        let workerConfiguration: WorkerConfiguration?
        if fakeEngine {
            workerConfiguration = nil
        } else {
            let configuration = try WorkerConfiguration.resolve(config: config, environment: environment)
            let check = try await WorkerCheck.run(configuration: configuration)
            logger.info("\(check.logMessage)")
            workerConfiguration = configuration
        }
        let fake = fakeEngine
        let scheduler = try Scheduler(deviceIDs: deviceIDs.isEmpty ? [0] : deviceIDs) { chip, _ in
            if fake { return ServeFakeEngine() }
            var workerLogger = Logger(label: "otensix.worker")
            workerLogger[metadataKey: "chip"] = "\(chip)"
            return OTWorkerEngine(configuration: workerConfiguration, logger: workerLogger, isolateProcessGroup: true)
        }
        let interrupts = ServeInterrupts(scheduler: scheduler, logger: logger)
        let server = Server(
            store: store, scheduler: scheduler, strictSampling: strictSampling, contextLength: configuredContext,
            defaultKeepAlive: defaultKeepAlive, kernels: !(environment["TENSIX_KERNELS"] ?? "").isEmpty
        )
        do {
            try await server.run(on: address, shutdown: interrupts.shutdown)
        } catch {
            await interrupts.finish()
            throw error
        }
        await interrupts.finish()
    }
}

private final class ServeInterrupts: @unchecked Sendable {
    private enum State {
        case listening, shuttingDown, forcing(Task<Void, Never>), finished
    }

    let shutdown: AsyncStream<Void>
    private let requestShutdown: AsyncStream<Void>.Continuation
    private let scheduler: Scheduler
    private let logger: Logger
    private let queue: DispatchQueue
    private let sources: [any DispatchSourceSignal]
    // Only accessed on queue.
    private var state = State.listening

    init(scheduler: Scheduler, logger: Logger) {
        self.scheduler = scheduler
        self.logger = logger
        (shutdown, requestShutdown) = AsyncStream.makeStream()
        let queue = DispatchQueue(label: "otensix.serve.signals")
        self.queue = queue
        let signals = [SIGTERM, SIGINT]
        sources = signals.map { number in
            signal(number, SIG_IGN)
            return DispatchSource.makeSignalSource(signal: number, queue: queue)
        }
        for (index, number) in signals.enumerated() {
            sources[index].setEventHandler { [weak self] in
                guard let self else { return }
                for _ in 0..<self.sources[index].data { self.receive(number) }
            }
            sources[index].resume()
        }
    }

    deinit { for source in sources { source.cancel() } }

    private func receive(_ number: Int32) {
        switch state {
        case .listening:
            scheduler.stopAcceptingRequests()
            state = .shuttingDown
            logger.info("Server shutdown started.")
            requestShutdown.yield()
            requestShutdown.finish()
        case .shuttingDown:
            state = .forcing(Task { [scheduler, logger] in
                await scheduler.forceShutdown()
                logger.info("Server shutdown complete.")
                _exit(128 + number)
            })
        case .forcing, .finished:
            break
        }
    }

    func finish() async {
        let force = queue.sync { () -> Task<Void, Never>? in
            if case .forcing(let task) = state { return task }
            if case .shuttingDown = state { logger.info("Server shutdown complete.") }
            state = .finished
            return nil
        }
        await force?.value
    }
}
