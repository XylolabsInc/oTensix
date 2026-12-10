// SPDX-License-Identifier: Apache-2.0
// Variant selection adapted from XylolabsInc/tensix-runner tensix_runner/cli.py
// at eca497a9c9c33d2f6214e31048bda6e2d76f4c30 (Apache-2.0).
// Safetensors-based variant selection follows the same file at 11b349c.
import Foundation

struct ExportLayout {
    struct File: Sendable {
        let path: String
        let source: HubFile
    }

    let folder: String?
    let files: [File]

    init(tree: [HubFile], variant: String?, isImageConfig: (HubFile) async throws -> Bool) async throws {
        let paths = Set(tree.map(\.path))
        let topLevel = Set(paths.compactMap { path -> String? in
            guard let slash = path.firstIndex(of: "/"), slash != path.startIndex else { return nil }
            return String(path[..<slash])
        })
        let declared = Set(topLevel.filter { paths.contains($0 + "/quant4.json") })
        var folders = declared.union(topLevel.filter { Self.hasWeights(in: paths, prefix: $0 + "/") })
        let rootDeclared = paths.contains("quant4.json")
        let rootWeights = Self.hasWeights(in: paths, prefix: "")
        let rootByDefault = rootDeclared || (declared.isEmpty && rootWeights)
        let requested = normalizedVariant(variant)

        enum ConfigKind { case image, other, unavailable }

        func probe(_ config: HubFile) async throws -> ConfigKind {
            do {
                return try await isImageConfig(config) ? .image : .other
            } catch {
                try Task.checkCancellation()
                return .unavailable
            }
        }

        let rootKind: ConfigKind
        if let config = tree.first(where: { $0.path == "config.json" }) {
            if requested == nil, rootByDefault {
                rootKind = try await isImageConfig(config) ? .image : .other
            } else {
                rootKind = try await probe(config)
            }
        } else {
            rootKind = .other
        }

        if rootKind == .image {
            // An image bundle owns its components, including those with their own weights.
            folders.removeAll()
        } else {
            if rootKind == .unavailable {
                // A config plus weights can also describe an image component.
                folders = declared
            }
            if let requested {
                if !folders.contains(requested), isPathComponent(requested),
                   let config = tree.first(where: { $0.path == requested + "/config.json" }),
                   try await isImageConfig(config) {
                    folders.insert(requested)
                }
            } else {
                // Discover nested image bundles even when the default is already the root.
                // Their component files must be excluded from the root export.
                for config in tree {
                    if !rootByDefault, folders.count > 1 { break }
                    let parts = config.path.split(separator: "/", omittingEmptySubsequences: false)
                    guard parts.count == 2, parts[1] == "config.json", isPathComponent(String(parts[0])),
                          !folders.contains(String(parts[0])) else { continue }
                    if try await probe(config) == .image { folders.insert(String(parts[0])) }
                }
            }
        }
        folder = try Self.selectFolder(
            variant: variant, folders: folders, rootExists: rootKind == .image || rootDeclared || rootWeights,
            rootByDefault: rootKind == .image || rootByDefault
        )
        let prefix = folder.map { $0 + "/" } ?? ""
        var selectedPaths: Set<String> = []
        var selected: [File] = []
        for source in tree where source.path.hasPrefix(prefix) {
            let parts = source.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            if folder == nil, parts.count == 2, folders.contains(String(parts[0])) { continue }
            let path = String(source.path.dropFirst(prefix.count))
            guard path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ isPathComponent(String($0)) }), !path.isEmpty else {
                throw StoreError("Invalid Hub file path '\(source.path)'.")
            }
            guard selectedPaths.insert(path).inserted else {
                throw StoreError("Duplicate Hub file path '\(source.path)'.")
            }
            try source.validate()
            selected.append(File(path: path, source: source))
        }
        files = selected.sorted { $0.path < $1.path }
    }

    private static func hasWeights(in paths: Set<String>, prefix: String) -> Bool {
        paths.contains(prefix + "config.json")
            && (paths.contains(prefix + "model.safetensors")
                || paths.contains(prefix + "model.safetensors.index.json"))
    }

    private static func selectFolder(
        variant: String?, folders: Set<String>, rootExists: Bool, rootByDefault: Bool
    ) throws -> String? {
        if variant == nil && rootByDefault {
            return nil
        }

        let available = folders.sorted().joined(separator: ", ")
        let variant = normalizedVariant(variant)
        if folders.isEmpty {
            if rootExists, let variant {
                throw ModelLookupError.notFound("Unknown variant \(quoted(variant)). This repo has one export at its root.")
            }
            throw ModelLookupError.notFound("No export found. Expected a manifest or a config with safetensors weights.")
        }

        if let variant {
            guard folders.contains(variant) else {
                throw ModelLookupError.notFound("Unknown variant \(quoted(variant)). Available export folders are \(available).")
            }
            return variant
        }
        guard folders.count == 1 else {
            throw ModelLookupError.invalid("Choose an export folder with --variant (\(available)).")
        }
        return folders.first
    }

    private static func quoted(_ value: String) -> String {
        let quote = value.contains("'") && !value.contains("\"") ? "\"" : "'"
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: quote, with: "\\" + quote)
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return quote + escaped + quote
    }
}
