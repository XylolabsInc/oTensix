// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

public enum WorkerTarget: Sendable, Equatable {
    case python(String)
    case command([String])

    public static let pythonCheckScript =
        "import tensix_runner.serve_worker, tensix_runner; print(tensix_runner.__version__)"

    public var displayName: String {
        switch self {
        case .python(let python): python
        case .command(let parts): parts.joined(separator: " ")
        }
    }

    public var launchExecutable: String {
        switch self {
        case .python(let python): python
        case .command(let parts): parts.first ?? ""
        }
    }

    public var launchArguments: [String] {
        switch self {
        case .python: ["-m", "tensix_runner.serve_worker"]
        case .command(let parts): Array(parts.dropFirst())
        }
    }

    public var checkExecutable: String { launchExecutable }

    public var checkArguments: [String] {
        switch self {
        case .python: ["-c", Self.pythonCheckScript]
        case .command(let parts): Array(parts.dropFirst()) + ["--check"]
        }
    }
}

public enum WorkerConfigurationError: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
    case noPythonFound

    public var description: String {
        switch self {
        case .noPythonFound:
            "otensix: no tensix-runner Python found; run \"otensix setup\" or set OTENSIX_PYTHON"
        }
    }

    public var errorDescription: String? { description }
}

public struct WorkerConfiguration: Sendable, Equatable {
    public static let defaultStartupTimeout: Duration = .seconds(120)
    static let timeoutExpectation = "a positive number of seconds below 9e9"

    public let target: WorkerTarget
    public let configURL: URL
    public let requireWorkerCommand: Bool
    public let startupTimeout: Duration

    public init(
        target: WorkerTarget, configURL: URL, requireWorkerCommand: Bool = false,
        startupTimeout: Duration = defaultStartupTimeout
    ) {
        precondition(startupTimeout > .zero)
        self.target = target
        self.configURL = configURL
        self.requireWorkerCommand = requireWorkerCommand
        self.startupTimeout = startupTimeout
    }

    public static func configURL(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        OtensixConfigFile.configURL(home: home, environment: environment)
    }

    public static func defaultCheckoutDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        OtensixConfigFile.userHomeDirectory(environment: environment)
            .appendingPathComponent("tensix-runner", isDirectory: true)
    }

    public static func writeWorkerPython(
        _ python: String,
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        try OtensixConfigFile.writeWorkerPython(python, home: home, environment: environment)
    }

    public static func resolve(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> WorkerConfiguration {
        let config = try OtensixConfigFile.load(home: home, environment: environment)
        return try resolve(config: config, environment: environment)
    }

    package static func resolve(config: OtensixConfigFile, environment: [String: String]) throws -> WorkerConfiguration {
        let startupTimeout = try config.resolveSetting(
            .startTimeout, environment: environment, defaultValue: defaultStartupTimeout, expected: timeoutExpectation
        ) { value in
            guard case .number(let seconds) = value else { return nil }
            return positiveTimeout(seconds)
        }
        return WorkerConfiguration(
            target: try resolveTarget(config: config, environment: environment),
            configURL: config.url,
            requireWorkerCommand: config.requireWorkerCommand,
            startupTimeout: startupTimeout
        )
    }

    static func positiveTimeout(_ seconds: Double) -> Duration? {
        guard seconds > 0, seconds < 9_000_000_000 else { return nil }
        let timeout = Duration.seconds(seconds)
        return timeout > .zero ? timeout : nil
    }

    private static func resolveTarget(config: OtensixConfigFile, environment: [String: String]) throws -> WorkerTarget {
        if let command = resolveWorkerCommand(config: config, environment: environment) {
            return .command(command)
        }

        if config.requireWorkerCommand && !OtensixConfigFile.isSimulatorEnabled(environment: environment) {
            throw HostConfigurationError.workerCommandRequired
        }

        if let envPython = environment["OTENSIX_PYTHON"], !envPython.isEmpty {
            return .python(OtensixConfigFile.expandTilde(envPython, environment: environment))
        }

        if let configuredPython = config.workerPython, !configuredPython.isEmpty {
            return .python(OtensixConfigFile.expandTilde(configuredPython, environment: environment))
        }

        let defaultPython = defaultCheckoutDirectory(environment: environment)
            .appendingPathComponent(".venv/bin/python").path
        if isExecutableFile(at: defaultPython) {
            return .python(defaultPython)
        }

        throw WorkerConfigurationError.noPythonFound
    }

    private static func resolveWorkerCommand(
        config: OtensixConfigFile,
        environment: [String: String]
    ) -> [String]? {
        if let raw = environment["OTENSIX_WORKER_COMMAND"] {
            var parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
            if !parts.isEmpty {
                parts[0] = OtensixConfigFile.expandTilde(parts[0], environment: environment)
                return parts
            }
        }
        if var parts = config.workerCommand, !parts.isEmpty {
            parts[0] = OtensixConfigFile.expandTilde(parts[0], environment: environment)
            return parts
        }
        return nil
    }

    private static func isExecutableFile(at path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return false }
        return access(path, X_OK) == 0
    }
}
