// SPDX-License-Identifier: Apache-2.0
// Variant selection adapted from XylolabsInc/tensix-runner tensix_runner/cli.py
// at eca497a9c9c33d2f6214e31048bda6e2d76f4c30 (Apache-2.0).
import Foundation

struct ExportLayout {
    struct File: Sendable {
        let path: String
        let source: HubFile
    }

    let folder: String?
    let files: [File]

    init(tree: [HubFile], variant: String?) throws {
        folder = try Self.selectFolder(in: tree.map(\.path), variant: variant)
        let prefix = folder.map { $0 + "/" } ?? ""
        let otherExports: Set<String> = folder == nil ? Set(tree.compactMap { file in
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count == 2 && parts[1] == "quant4.json" ? String(parts[0]) : nil
        }) : []
        var paths: Set<String> = []
        var selected: [File] = []
        for source in tree where source.path.hasPrefix(prefix) {
            let parts = source.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            if folder == nil, parts.count == 2, otherExports.contains(String(parts[0])) { continue }
            let path = String(source.path.dropFirst(prefix.count))
            guard path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ isPathComponent(String($0)) }), !path.isEmpty else {
                throw StoreError("Invalid Hub file path '\(source.path)'.")
            }
            guard paths.insert(path).inserted else {
                throw StoreError("Duplicate Hub file path '\(source.path)'.")
            }
            try source.validate()
            selected.append(File(path: path, source: source))
        }
        files = selected.sorted { $0.path < $1.path }
    }

    private static func selectFolder(in paths: [String], variant: String?) throws -> String? {
        let rootExport = paths.contains("quant4.json")
        if variant == nil && rootExport {
            return nil
        }

        var folders: Set<String> = []
        for path in paths {
            let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 && !parts[0].isEmpty && parts[1] == "quant4.json" {
                folders.insert(String(parts[0]))
            }
        }
        let available = folders.sorted().joined(separator: ", ")
        let variant = normalizedVariant(variant)
        if folders.isEmpty {
            if rootExport, let variant {
                throw ModelLookupError.notFound("Unknown variant \(quoted(variant)). This repo has one export at its root.")
            }
            throw ModelLookupError.notFound("No export found. Expected quant4.json at the root or in a top-level folder.")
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
