// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTEngine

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
            try await withInstallLock {}
            let requested = try resolve(name, variant: variant)
            var knownBlobs: [String: String] = [:]
            var referenced: Set<String> = []
            let unreadable = try visitManifests { manifest in
                for file in manifest.files {
                    knownBlobs[file.gitOID] = file.sha256
                    referenced.insert(file.sha256)
                }
            }
            if !unreadable { collectGarbageWarning(referenced: referenced) }
            let hub = try HubClient()
            let selected: ModelName
            let commit: String
            var files: [Manifest.File] = []
            do {
                commit = try await hub.commit(for: requested.repo)
                let tree = try await hub.tree(repo: requested.repo, commit: commit)
                let layout = try await ExportLayout(tree: tree, variant: requested.variant) { config in
                    try config.validate()
                    try checkMetadataSize(config.contentSize, label: config.path)
                    let file = try await blobs.fetch(
                        .init(path: config.path, source: config), hub: hub, repo: requested.repo, commit: commit,
                        knownSHA256: knownBlobs[config.oid], progress: { _ in }
                    )
                    knownBlobs[file.gitOID] = file.sha256
                    let data = try readBoundedData(at: blobs.url(for: file.sha256), size: file.size, label: config.path)
                    return StoredModel.exportModelType(in: data).flatMap(ImageModelFamily.init(rawValue:)) != nil
                }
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
            return try await withInstallLock {
                try install(commit: commit, files: files, as: selected)
            }
        }
    }

    public func list() async throws -> [StoredModel] {
        try await withStoreLock(in: blobs.partial, exclusive: true) {
            try await withInstallLock {}
            return try manifestEntries().map { try readManifest($0, at: $1) }.sorted {
                if $0.manifest.pulledAt == $1.manifest.pulledAt { return $0.name < $1.name }
                return $0.manifest.pulledAt > $1.manifest.pulledAt
            }
        }
    }

    public func show(
        _ name: String, selectTemplate: @Sendable (String?, Data?) throws -> String?
    ) async throws -> ModelDetails {
        try await withStoreLock(in: blobs.partial, exclusive: true) {
            try await withInstallLock {}
            let stored = try installedName(for: name)
            let model = try readManifest(stored, at: manifestURL(stored))
            return try ModelDetails(model: model, blobs: blobs, selectTemplate: selectTemplate)
        }
    }

    public func model(_ name: String) async throws -> StoredModel {
        try await withModel(name) { $0 }
    }

    /// Read the manifest and any associated metadata under the same store lock.
    package func withModel<T: Sendable>(
        _ name: String, _ body: @Sendable (StoredModel) throws -> T
    ) async throws -> T {
        while true {
            let result: T? = try await withStoreLock(in: blobs.partial, exclusive: false) {
                guard try pendingInstalls(in: home).isEmpty else { return nil }
                let stored = try installedName(for: name)
                return .some(try body(readManifest(stored, at: manifestURL(stored))))
            }
            if let result { return result }
            try await withStoreLock(in: blobs.partial, exclusive: true) {
                try await withInstallLock {}
            }
        }
    }

    package func withImageModel<T: Sendable>(
        _ name: String, _ body: @Sendable (StoredModel) throws -> T
    ) async throws -> T {
        try await withInstallLock {
            let installed = try installedName(for: name)
            return try body(readManifest(installed, at: manifestURL(installed)))
        }
    }

    package func validateImageInstall(_ name: String, installID: String) async throws {
        try await withInstallLock {
            // The scheduler has a canonical name. A missing root must not resolve to a sibling.
            let installed = try resolve(name)
            let manifest = manifestURL(installed)
            guard try attributesIfPresent(manifest) != nil,
                  try attributesIfPresent(modelURL(installed)) != nil else {
                throw ModelLookupError.notFound("Model '\(name)' is not installed.")
            }
            let current = try readManifest(installed, at: manifest)
            guard current.installID == installID else {
                throw ModelLookupError.invalid("Model '\(name)' changed during the request. Submit the request again.")
            }
        }
    }

    // Pulls serialize blob downloads with the store lock. Only local install changes and
    // recovery take this lock, so image identity reads can run during those downloads.
    private func withInstallLock<T>(_ body: () throws -> T) async throws -> T {
        try await withStoreLock(in: blobs.partial, exclusive: true, named: ".installs.lock") {
            try recoverInstalls(in: home)
            return try body()
        }
    }

    @discardableResult
    public func remove(_ name: String) async throws -> String {
        try await withStoreLock(in: blobs.partial, exclusive: true) {
            try await withInstallLock {}
            let removed = try installedName(for: name, onInvalid: { _, _ in })
            var referenced: Set<String> = []
            let unreadable = try visitManifests(excluding: removed) { manifest in
                referenced.formUnion(manifest.files.map(\.sha256))
            }
            try await withInstallLock {
                try replaceModelDirectory(modelURL(removed), with: nil) {
                    try FileManager.default.removeItem(at: manifestURL(removed))
                }
            }
            if !unreadable { collectGarbageWarning(referenced: referenced) }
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
        if let alias = defaultAliases[name] {
            return try ModelName(repo: alias.repo, variant: alias.variant)
        }
        throw ModelLookupError.notFound("Unknown model alias '\(name)'. Use hf.co/<org>/<repo>:<variant>.")
    }

    private func installedName(
        for name: String, onInvalid: ((URL, any Error) -> Void)? = nil
    ) throws -> ModelName {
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
            let candidates = try manifestEntries(in: normalized.repo, onInvalid: onInvalid).map { $0.0 }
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

    private func manifestEntries(
        in repo: String? = nil, onInvalid: ((URL, any Error) -> Void)? = nil
    ) throws -> [(ModelName, URL)] {
        if let repo {
            let directory = manifests.appendingPathComponent(repo, isDirectory: true)
            var entries: [(ModelName, URL)] = []
            for url in try children(of: directory) where url.pathExtension == "json" {
                do {
                    let diskVariant = url.deletingPathExtension().lastPathComponent
                    let name = try ModelName(repo: repo, diskVariant: diskVariant)
                    guard isPathComponent(diskVariant), name.diskVariant == diskVariant else {
                        throw StoreError("Invalid manifest name \(url.lastPathComponent).")
                    }
                    entries.append((name, url))
                } catch {
                    let reason = ManifestError("Invalid manifest name \(url.path): \(error.localizedDescription)")
                    guard let onInvalid else { throw reason }
                    onInvalid(url, reason)
                }
            }
            return entries
        }
        var entries: [(ModelName, URL)] = []
        for org in try children(of: manifests) where org.hasDirectoryPath {
            for repo in try children(of: org) where repo.hasDirectoryPath {
                entries += try manifestEntries(
                    in: org.lastPathComponent + "/" + repo.lastPathComponent, onInvalid: onInvalid
                )
            }
        }
        return entries
    }

    private func visitManifests(
        excluding excluded: ModelName? = nil, _ visit: (Manifest) -> Void
    ) throws -> Bool {
        var unreadable = false
        func warn(_ error: any Error) {
            unreadable = true
            storeWarning("Garbage collection skipped: \(error.localizedDescription)")
        }
        let entries = try manifestEntries { _, error in warn(error) }
        for (name, url) in entries where name != excluded {
            do {
                visit(try readManifest(name, at: url).manifest)
            } catch {
                warn(error)
            }
        }
        return unreadable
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
        do {
            guard let attributes = try attributesIfPresent(url),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value else {
                throw StoreError("Manifest is not a regular file.")
            }
            let data = try readBoundedData(at: url, size: size, label: url.path)
            let manifest = try decode(Manifest.self, at: url, data: data)
            return try StoredModel(name: name, directory: modelURL(name), manifest: manifest, data: data)
        } catch {
            throw ManifestError("Could not read manifest \(url.path): \(error.localizedDescription)")
        }
    }

    private func install(commit: String, files: [Manifest.File], as name: ModelName) throws -> StoredModel {
        let fm = FileManager.default
        let destination = modelURL(name)
        let manifestFile = manifestURL(name)
        let record = InstallRecord()
        let manifest = Manifest(commit: commit, files: files, pulledAt: Date(), installID: record.id)
        let data = try manifest.encoded()
        let stored = try StoredModel(name: name, directory: destination, manifest: manifest, data: data)
        if try attributesIfPresent(aliases) == nil {
            try Data("{}\n".utf8).write(to: aliases, options: .atomic)
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: manifestFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let transaction = transactionURL(in: home, for: name)
        try fm.createDirectory(at: transaction.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: transaction, withIntermediateDirectories: false)
        var ready = false
        defer { if !ready { try? discardInstall(in: home, name: name, record: record) } }
        try writeInstallRecord(record, in: transaction, home: home)
        let staging = record.stagedModel(beside: destination)
        let stagedManifest = record.stagedManifest(beside: manifestFile)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)

        for file in manifest.files {
            let link = staging.appendingPathComponent(file.path)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The model is four levels below the store, plus any subfolders in the export.
            let levels = 3 + file.path.split(separator: "/").count
            let target = String(repeating: "../", count: levels) + "blobs/" + blobs.url(for: file.sha256).lastPathComponent
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }
        try writeSynced(data, to: stagedManifest)
        try syncDirectoryTree(staging)
        for digest in Set(manifest.files.map(\.sha256)) {
            try syncFile(blobs.url(for: digest))
        }
        try syncDirectories(from: blobs.partial, through: home)
        try syncDirectories(from: staging.deletingLastPathComponent(), through: home)
        try syncDirectories(from: stagedManifest.deletingLastPathComponent(), through: home)
        let marker = transaction.appendingPathComponent("ready")
        ready = true
        try writeSynced(Data(), to: marker)
        try syncDirectory(transaction)
        try finishInstall(in: home, name: name)
        return stored
    }

    private func collectGarbageWarning(referenced: Set<String>) {
        do {
            try collectGarbage(referenced: referenced)
        } catch {
            storeWarning("Garbage collection incomplete; unreferenced blobs or partial downloads were left: \(error.localizedDescription)")
        }
    }

    private func collectGarbage(referenced: Set<String>) throws {
        let fm = FileManager.default
        func entries(in directory: URL) throws -> [URL] {
            do { return try children(of: directory) }
            catch { throw StoreError("Could not inspect \(directory.path): \(error.localizedDescription)") }
        }
        func remove(_ url: URL) throws {
            do { try fm.removeItem(at: url) }
            catch { throw StoreError("Could not remove \(url.path): \(error.localizedDescription)") }
        }
        for url in try entries(in: blobs.directory) where url.lastPathComponent.hasPrefix("sha256-") {
            let digest = String(url.lastPathComponent.dropFirst("sha256-".count))
            if isHexDigest(digest, length: 64), !referenced.contains(digest), !url.hasDirectoryPath {
                try remove(url)
            }
        }
        let stale = Date().addingTimeInterval(-24 * 60 * 60)
        for url in try entries(in: blobs.partial) where url.pathExtension == "part" && !url.hasDirectoryPath {
            let date: Date?
            do { date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            catch { throw StoreError("Could not inspect \(url.path): \(error.localizedDescription)") }
            if let date, date < stale {
                try remove(url)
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
