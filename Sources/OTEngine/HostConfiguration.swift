// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

public enum HostConfigurationError: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
    case invalidConfig(path: String, reason: String)
    case invalidEnvironment(variable: String, reason: String)
    case workerCommandRequired
    case ioError(path: String, action: String, reason: String)

    public var description: String {
        switch self {
        case .invalidConfig(let path, let reason):
            "otensix: invalid config file \(path): \(reason)"
        case .invalidEnvironment(let variable, let reason):
            "otensix: \(variable) \(reason)"
        case .workerCommandRequired:
            "otensix: this host opens devices only through its worker command; "
                + "set OTENSIX_WORKER_COMMAND, or use ttsim (source tensix-runner's scripts/ttsim.sh)"
        case .ioError(let path, let action, let reason):
            "otensix: could not \(action) \(path): \(reason)"
        }
    }

    public var errorDescription: String? { description }
}

public struct OtensixConfigFile: Sendable, Equatable {
    package enum Setting: String {
        case keepAlive = "keep_alive"
        case startTimeout = "start_timeout"

        fileprivate var variable: String {
            switch self {
            case .keepAlive: "OTENSIX_KEEP_ALIVE"
            case .startTimeout: "OTENSIX_START_TIMEOUT"
            }
        }
    }

    package enum SettingValue {
        case number(Double)
        case string(String)

        fileprivate init?(_ value: JSONValue) {
            switch value {
            case .int(let number): self = .number(Double(number))
            case .uint(let number): self = .number(Double(number))
            case .double(let number): self = .number(number)
            case .string(let string): self = .string(string)
            default: return nil
            }
        }
    }

    public let url: URL
    public let workerPython: String?
    public let workerCommand: [String]?
    public let requireWorkerCommand: Bool
    private let settings: [String: JSONValue]

    public static func userHomeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let path = environment["HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func expandTilde(
        _ path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if path == "~" {
            return userHomeDirectory(environment: environment).path
        }
        if path.hasPrefix("~/") {
            let home = userHomeDirectory(environment: environment).path
            let base = home.hasSuffix("/") ? String(home.dropLast()) : home
            return base + String(path.dropFirst())
        }
        return (path as NSString).expandingTildeInPath
    }

    public static func homeDirectory(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let home { return home }
        if let configured = environment["OTENSIX_HOME"], !configured.isEmpty {
            return URL(fileURLWithPath: expandTilde(configured, environment: environment), isDirectory: true)
        }
        return userHomeDirectory(environment: environment).appendingPathComponent(".otensix", isDirectory: true)
    }

    public static func configURL(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(home: home, environment: environment).appendingPathComponent("config.json")
    }

    public static func isSimulatorEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !(environment["TT_METAL_SIMULATOR"] ?? "").isEmpty
    }

    public static func load(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> OtensixConfigFile {
        let url = configURL(home: home, environment: environment)
        let object = try readObject(at: url)

        let workerPython: String?
        switch object["worker_python"] {
        case nil, .null:
            workerPython = nil
        case .string(let value):
            workerPython = value.isEmpty ? nil : value
        default:
            throw HostConfigurationError.invalidConfig(path: url.path, reason: "worker_python must be a string")
        }

        let workerCommand: [String]?
        switch object["worker_command"] {
        case nil, .null:
            workerCommand = nil
        case .array(let items):
            var strings: [String] = []
            strings.reserveCapacity(items.count)
            for item in items {
                guard case .string(let value) = item else {
                    throw HostConfigurationError.invalidConfig(
                        path: url.path, reason: "worker_command must be an array of strings"
                    )
                }
                strings.append(value)
            }
            if strings.isEmpty {
                workerCommand = nil
            } else {
                guard !strings[0].isEmpty else {
                    throw HostConfigurationError.invalidConfig(
                        path: url.path, reason: "worker_command executable must not be empty"
                    )
                }
                workerCommand = strings
            }
        default:
            throw HostConfigurationError.invalidConfig(
                path: url.path, reason: "worker_command must be an array of strings"
            )
        }

        let requireWorkerCommand: Bool
        switch object["require_worker_command"] {
        case nil, .null:
            requireWorkerCommand = false
        case .bool(let flag):
            requireWorkerCommand = flag
        default:
            throw HostConfigurationError.invalidConfig(
                path: url.path, reason: "require_worker_command must be a boolean"
            )
        }

        return OtensixConfigFile(
            url: url,
            workerPython: workerPython,
            workerCommand: workerCommand,
            requireWorkerCommand: requireWorkerCommand,
            settings: object.filter { Setting(rawValue: $0.key) != nil }
        )
    }

    package func resolveSetting<Value>(
        _ setting: Setting, environment: [String: String], defaultValue: Value, expected: String,
        parse: (SettingValue) -> Value?
    ) throws -> Value {
        let variable = setting.variable
        if let raw = environment[variable], !raw.isEmpty {
            let value = Double(raw).map(SettingValue.number) ?? .string(raw)
            guard let parsed = parse(value) else {
                throw HostConfigurationError.invalidEnvironment(variable: variable, reason: "must be \(expected)")
            }
            return parsed
        }
        guard let raw = settings[setting.rawValue], raw != .null else { return defaultValue }
        guard let value = SettingValue(raw), let parsed = parse(value) else {
            throw HostConfigurationError.invalidConfig(path: url.path, reason: "\(setting.rawValue) must be \(expected)")
        }
        return parsed
    }

    public static func writeWorkerPython(
        _ python: String,
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let homeDir = homeDirectory(home: home, environment: environment)
        let url = homeDir.appendingPathComponent("config.json")
        var object = try readObject(at: url)
        object["worker_python"] = .string(python)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(object)
        data.append(contentsOf: "\n".utf8)

        do {
            try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        } catch {
            throw HostConfigurationError.ioError(
                path: homeDir.path, action: "create directory", reason: sanitizeOneLine(error.localizedDescription)
            )
        }

        let temporary = homeDir.appendingPathComponent(".config.json.\(UUID().uuidString).tmp")
        var committed = false
        defer {
            if !committed { _ = unlink(temporary.path) }
        }
        try writeSynced(data, to: temporary)
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            throw HostConfigurationError.ioError(
                path: url.path, action: "write", reason: String(cString: strerror(code))
            )
        }
        committed = true
        try syncDirectory(homeDir)
    }

    public static func checkNativeHostPolicy(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let config = try load(home: home, environment: environment)
        if config.requireWorkerCommand && !isSimulatorEnabled(environment: environment) {
            throw HostConfigurationError.workerCommandRequired
        }
    }

    private static let maxConfigBytes = 1024 * 1024

    private static func readObject(at url: URL) throws -> [String: JSONValue] {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return [:] }
            throw HostConfigurationError.ioError(
                path: url.path, action: "read", reason: String(cString: strerror(code))
            )
        }
        var info = stat()
        if fstat(fd, &info) != 0 {
            let code = errno
            _ = close(fd)
            throw HostConfigurationError.ioError(
                path: url.path, action: "inspect", reason: String(cString: strerror(code))
            )
        }
        if (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
            _ = close(fd)
            throw HostConfigurationError.invalidConfig(path: url.path, reason: "path is a directory")
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var data = Data()
        do {
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                guard data.count + chunk.count <= maxConfigBytes else {
                    throw HostConfigurationError.invalidConfig(
                        path: url.path, reason: "exceeds 1 MiB size limit"
                    )
                }
                data.append(chunk)
            }
        } catch let error as HostConfigurationError {
            throw error
        } catch {
            throw HostConfigurationError.ioError(
                path: url.path, action: "read", reason: sanitizeOneLine(error.localizedDescription)
            )
        }

        guard !data.isEmpty else {
            throw HostConfigurationError.invalidConfig(path: url.path, reason: "file is empty; expected a JSON object")
        }
        do {
            return try JSONDecoder().decode([String: JSONValue].self, from: data)
        } catch {
            throw HostConfigurationError.invalidConfig(path: url.path, reason: decodingReason(error))
        }
    }

    private static func writeSynced(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard fd >= 0 else {
            let code = errno
            throw HostConfigurationError.ioError(
                path: url.path, action: "create", reason: String(cString: strerror(code))
            )
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
            try syncDescriptor(fd, at: url)
            try handle.close()
        } catch let error as HostConfigurationError {
            throw error
        } catch {
            throw HostConfigurationError.ioError(
                path: url.path, action: "write", reason: sanitizeOneLine(error.localizedDescription)
            )
        }
    }

    private static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            throw HostConfigurationError.ioError(
                path: url.path, action: "open for sync", reason: String(cString: strerror(code))
            )
        }
        defer { _ = close(fd) }
        try syncDescriptor(fd, at: url)
    }

    private static func syncDescriptor(_ fd: Int32, at url: URL) throws {
        while fsync(fd) == -1 {
            let code = errno
            if code != EINTR {
                throw HostConfigurationError.ioError(
                    path: url.path, action: "sync", reason: String(cString: strerror(code))
                )
            }
        }
    }

    private static func decodingReason(_ error: any Error) -> String {
        guard let decoding = error as? DecodingError else {
            return sanitizeOneLine(error.localizedDescription)
        }
        switch decoding {
        case .typeMismatch(_, let context) where context.codingPath.isEmpty:
            return "expected a JSON object"
        case .valueNotFound(_, let context) where context.codingPath.isEmpty:
            return "expected a JSON object"
        case .dataCorrupted(let context):
            return sanitizeOneLine(context.debugDescription)
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context):
            return sanitizeOneLine(context.debugDescription)
        @unknown default:
            return sanitizeOneLine(error.localizedDescription)
        }
    }

    private static func sanitizeOneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}

enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .uint(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .uint(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
