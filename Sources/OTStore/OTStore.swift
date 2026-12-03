// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct ModelStore: Sendable {
    public let home: URL

    public init(home: URL? = nil) {
        let environment = ProcessInfo.processInfo.environment
        if let home {
            self.home = home
        } else if let configured = environment["OTENSIX_HOME"], !configured.isEmpty {
            self.home = URL(fileURLWithPath: (configured as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let userHome: URL
            if let path = environment["HOME"], !path.isEmpty {
                userHome = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                userHome = FileManager.default.homeDirectoryForCurrentUser
            }
            self.home = userHome.appendingPathComponent(".otensix", isDirectory: true)
        }
    }

    private var blobs: BlobStore { BlobStore(directory: home.appendingPathComponent("blobs", isDirectory: true)) }
    private var models: URL { home.appendingPathComponent("models", isDirectory: true) }
    private var manifests: URL { home.appendingPathComponent("manifests/hf.co", isDirectory: true) }
    private var aliases: URL { home.appendingPathComponent("aliases.json") }

    @discardableResult
    public func pull(
        _ name: String,
        variant: String? = nil,
        progress: @Sendable (PullProgress) -> Void = { _ in }
    ) async throws -> StoredModel {
        try await withStoreLock(in: blobs.partial, exclusive: true) {
            let requested = try resolve(name, variant: variant)
            var knownBlobs: [String: String] = [:]
            for (name, url) in try manifestEntries() {
                for file in try readManifest(name, at: url).manifest.files {
                    knownBlobs[file.gitOID] = file.sha256
                }
            }
            let hub = try HubClient()
            let selected: ModelName
            let commit: String
            var files: [Manifest.File] = []
            do {
                commit = try await hub.commit(for: requested.repo)
                let tree = try await hub.tree(repo: requested.repo, commit: commit)
                let layout = try ExportLayout(tree: tree, variant: requested.variant)
                if let folder = layout.folder, !isPathComponent(folder) {
                    throw StoreError("Invalid export folder '\(folder)'.")
                }
                selected = try ModelName(repo: requested.repo, variant: layout.folder)
                for file in layout.files {
                    let entry = try await blobs.fetch(
                        file, hub: hub, repo: selected.repo, commit: commit,
                        knownSHA256: knownBlobs[file.source.oid], progress: progress
                    )
                    files.append(entry)
                    knownBlobs[entry.gitOID] = entry.sha256
                }
            } catch {
                try? await hub.shutdown()
                throw error
            }
            try await hub.shutdown()
            return try install(Manifest(commit: commit, files: files, pulledAt: Date()), as: selected)
        }
    }

    public func list() async throws -> [StoredModel] {
        try await withStoreLock(in: blobs.partial, exclusive: false) {
            try manifestEntries().map { try readManifest($0, at: $1) }.sorted {
                if $0.manifest.pulledAt == $1.manifest.pulledAt { return $0.name < $1.name }
                return $0.manifest.pulledAt > $1.manifest.pulledAt
            }
        }
    }

    public func show(_ name: String) async throws -> ModelDetails {
        try await withStoreLock(in: blobs.partial, exclusive: false) {
            let stored = try installedName(for: name)
            let model = try readManifest(stored, at: manifestURL(stored))
            return try ModelDetails(model: model, blobs: blobs)
        }
    }

    public func model(_ name: String) async throws -> StoredModel {
        try await withStoreLock(in: blobs.partial, exclusive: false) {
            let stored = try installedName(for: name)
            return try readManifest(stored, at: manifestURL(stored))
        }
    }

    @discardableResult
    public func remove(_ name: String) async throws -> String {
        try await withStoreLock(in: blobs.partial, exclusive: true) {
            let removed = try installedName(for: name)
            var referenced: Set<String> = []
            for (name, url) in try manifestEntries() where name != removed {
                referenced.formUnion(try readManifest(name, at: url).manifest.files.map(\.sha256))
            }
            try replaceModelDirectory(modelURL(removed), with: nil) {
                try FileManager.default.removeItem(at: manifestURL(removed))
            }
            try collectGarbage(referenced: referenced)
            return removed.canonical
        }
    }

    private func resolve(_ name: String, variant: String? = nil) throws -> ModelName {
        if name.hasPrefix("hf.co/") {
            let parts = name.dropFirst("hf.co/".count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard !parts.isEmpty else { throw ModelLookupError.invalid("Expected hf.co/<org>/<repo>:<variant>.") }
            if let variant {
                guard parts.count == 1 else {
                    throw StoreError("Specify the variant in the name or with --variant.")
                }
                return try ModelName(repo: String(parts[0]), variant: variant)
            }
            return try ModelName(repo: String(parts[0]), variant: parts.count == 2 ? String(parts[1]) : nil)
        }

        guard variant == nil else {
            throw StoreError("Use --variant with an hf.co/<org>/<repo> name.")
        }
        if try attributesIfPresent(aliases) != nil {
            let entries = try decode([String: ModelAlias].self, at: aliases)
            if let alias = entries[name] {
                return try ModelName(repo: alias.repo, variant: alias.variant)
            }
        }
        throw ModelLookupError.notFound("Unknown model alias '\(name)'. Use hf.co/<org>/<repo>:<variant>.")
    }

    private func installedName(for name: String) throws -> ModelName {
        let requested = try resolve(name)
        let variant = normalizedVariant(requested.variant)
        if let variant, !isPathComponent(variant) {
            throw ModelLookupError.invalid("Invalid model variant '\(variant)'.")
        }
        let normalized = try ModelName(repo: requested.repo, variant: variant)
        if try attributesIfPresent(manifestURL(normalized)) != nil {
            return normalized
        }
        if variant == nil {
            let candidates = try manifestEntries(in: normalized.repo).map { $0.0 }
            if candidates.count == 1 {
                return candidates[0]
            }
            if candidates.count > 1 {
                let names = candidates.compactMap(\.variant).sorted().joined(separator: ", ")
                throw ModelLookupError.invalid("Specify a variant for \(normalized.canonical) (\(names)).")
            }
        }
        throw ModelLookupError.notFound("Model '\(normalized.canonical)' is not installed.")
    }

    private func manifestEntries(in repo: String? = nil) throws -> [(ModelName, URL)] {
        if let repo {
            let directory = manifests.appendingPathComponent(repo, isDirectory: true)
            return try children(of: directory).compactMap { url in
                guard url.pathExtension == "json",
                      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
                let name = try ModelName(repo: repo, diskVariant: url.deletingPathExtension().lastPathComponent)
                return (name, url)
            }
        }
        var entries: [(ModelName, URL)] = []
        for org in try children(of: manifests) where org.hasDirectoryPath {
            for repo in try children(of: org) where repo.hasDirectoryPath {
                entries += try manifestEntries(in: org.lastPathComponent + "/" + repo.lastPathComponent)
            }
        }
        return entries
    }

    private func modelURL(_ name: ModelName) -> URL {
        models.appendingPathComponent(name.repo, isDirectory: true)
            .appendingPathComponent(name.diskVariant, isDirectory: true)
    }

    private func manifestURL(_ name: ModelName) -> URL {
        manifests.appendingPathComponent(name.repo, isDirectory: true)
            .appendingPathComponent(name.diskVariant + ".json")
    }

    private func readManifest(_ name: ModelName, at url: URL) throws -> StoredModel {
        let data = try Data(contentsOf: url)
        let manifest = try decode(Manifest.self, at: url, data: data)
        return try StoredModel(name: name, directory: modelURL(name), manifest: manifest, data: data)
    }

    private func install(_ manifest: Manifest, as name: ModelName) throws -> StoredModel {
        let fm = FileManager.default
        let destination = modelURL(name)
        let manifestFile = manifestURL(name)
        let data = try manifest.encoded()
        let stored = try StoredModel(name: name, directory: destination, manifest: manifest, data: data)
        if try attributesIfPresent(aliases) == nil {
            try Data("{}\n".utf8).write(to: aliases, options: .atomic)
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: manifestFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".stage-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? removeIfPresent(staging) }

        for file in manifest.files {
            let link = staging.appendingPathComponent(file.path)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The model is four levels below the store, plus any subfolders in the export.
            let levels = 3 + file.path.split(separator: "/").count
            let target = String(repeating: "../", count: levels) + "blobs/" + blobs.url(for: file.sha256).lastPathComponent
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }
        try replaceModelDirectory(destination, with: staging) {
            try data.write(to: manifestFile, options: .atomic)
        }
        return stored
    }

    private func collectGarbage(referenced: Set<String>) throws {
        let fm = FileManager.default
        for url in try children(of: blobs.directory) where url.lastPathComponent.hasPrefix("sha256-") {
            let digest = String(url.lastPathComponent.dropFirst("sha256-".count))
            if isHexDigest(digest, length: 64), !referenced.contains(digest), !url.hasDirectoryPath {
                try fm.removeItem(at: url)
            }
        }
        let stale = Date().addingTimeInterval(-24 * 60 * 60)
        for url in try children(of: blobs.partial) where url.pathExtension == "part" && !url.hasDirectoryPath {
            let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let date, date < stale {
                try fm.removeItem(at: url)
            }
        }
    }
}

func decode<T: Decodable>(_ type: T.Type, at url: URL, data: Data? = nil) throws -> T {
    let bytes = try data ?? Data(contentsOf: url)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    do {
        return try decoder.decode(type, from: bytes)
    } catch {
        throw StoreError("Invalid \(url.lastPathComponent): \(error.localizedDescription)")
    }
}
