// SPDX-License-Identifier: Apache-2.0
import Foundation

struct ModelName: Equatable, Sendable {
    let repo: String
    let variant: String?

    init(repo: String, variant: String?) throws {
        let components = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components.allSatisfy({ isPathComponent(String($0)) }),
              !repo.contains(":") else {
            throw ModelLookupError.invalid("Invalid Hub repository '\(repo)'. Expected <org>/<repo>.")
        }
        self.repo = repo
        self.variant = variant
    }

    var canonical: String {
        "hf.co/\(repo)" + (variant.map { ":\($0)" } ?? "")
    }

    // Reserve @root for exports at the repository root, escaping actual folders that start with @.
    var diskVariant: String {
        variant.map { $0.hasPrefix("@") ? "@" + $0 : $0 } ?? "@root"
    }

    init(repo: String, diskVariant: String) throws {
        var variant: String? = diskVariant
        if diskVariant == "@root" {
            variant = nil
        } else if diskVariant.hasPrefix("@@") {
            variant = String(diskVariant.dropFirst())
        }
        try self.init(repo: repo, variant: variant)
    }
}

struct ModelAlias: Decodable, Sendable {
    let repo: String
    let variant: String?
}

func normalizedVariant(_ value: String?) -> String? {
    guard var value else { return nil }
    while value.last == "/" {
        value.removeLast()
    }
    return value
}

func isPathComponent(_ value: String) -> Bool {
    !value.isEmpty && value != "." && value != ".." && !value.contains("/")
        && value.rangeOfCharacter(from: .controlCharacters) == nil
}

public func escapeControls(_ value: String, multiline: Bool = false) -> String {
    var result = ""
    for scalar in value.unicodeScalars {
        let code = scalar.value
        if multiline && (code == 9 || code == 10) {
            result.unicodeScalars.append(scalar)
        } else if code < 32 || (127...159).contains(code) {
            switch code {
            case 9: result += "\\t"
            case 10: result += "\\n"
            case 13: result += "\\r"
            default: result += String(format: "\\u%04X", code)
            }
        } else {
            result.unicodeScalars.append(scalar)
        }
    }
    return result
}

func storeWarning(_ message: String) {
    FileHandle.standardError.write(Data(("Warning: " + escapeControls(message) + "\n").utf8))
}

struct StoreError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { escapeControls(message) }
}

public struct ManifestError: LocalizedError {
    private let message: String

    init(_ message: String) { self.message = message }

    public var errorDescription: String? { escapeControls(message) }
}

public enum ModelLookupError: LocalizedError {
    case invalid(String)
    case notFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message), .notFound(let message): escapeControls(message)
        }
    }
}
