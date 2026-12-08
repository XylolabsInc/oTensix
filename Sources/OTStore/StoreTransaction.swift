// SPDX-License-Identifier: Apache-2.0
import Foundation

struct InstallRecord: Codable {
    let id: UUID
    let legacy: Bool

    init(legacy: Bool = false) {
        id = UUID()
        self.legacy = legacy
    }

    func stagedModel(beside destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".staging-" + id.uuidString, isDirectory: true)
    }

    func backup(beside destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".backup-" + id.uuidString, isDirectory: true)
    }

    func stagedManifest(beside manifest: URL) -> URL {
        manifest.deletingLastPathComponent().appendingPathComponent(".staging-" + id.uuidString)
    }
}

func transactionURL(in home: URL, for name: ModelName) -> URL {
    home.appendingPathComponent("transactions/hf.co", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant, isDirectory: true)
}

func writeInstallRecord(_ record: InstallRecord, in transaction: URL, home: URL) throws {
    let url = transaction.appendingPathComponent("record.json")
    let temporary = transaction.appendingPathComponent(".record-" + record.id.uuidString)
    try writeSynced(JSONEncoder().encode(record), to: temporary)
    try atomicRename(temporary, to: url)
    try syncDirectories(from: transaction, through: home)
}

private func readInstallRecord(in transaction: URL) throws -> InstallRecord? {
    let url = transaction.appendingPathComponent("record.json")
    guard let attributes = try attributesIfPresent(url) else { return nil }
    guard (attributes[.type] as? FileAttributeType) == .typeRegular,
          let size = (attributes[.size] as? NSNumber)?.int64Value, size <= 4096 else {
        throw StoreError("Invalid transaction record \(url.path).")
    }
    return try JSONDecoder().decode(InstallRecord.self, from: readBoundedData(at: url, size: size, label: url.path))
}

func pendingInstalls(in home: URL) throws -> [URL] {
    let root = home.appendingPathComponent("transactions/hf.co", isDirectory: true)
    var pending: [URL] = []
    for org in try children(of: root) where org.hasDirectoryPath {
        for repo in try children(of: org) where repo.hasDirectoryPath {
            pending += try children(of: repo).filter(\.hasDirectoryPath)
        }
    }
    return pending
}

func recoverInstalls(in home: URL) throws {
    for transaction in try pendingInstalls(in: home) {
        let repo = transaction.deletingLastPathComponent()
        let name = try ModelName(
            repo: repo.deletingLastPathComponent().lastPathComponent + "/" + repo.lastPathComponent,
            diskVariant: transaction.lastPathComponent
        )
        try finishInstall(in: home, name: name)
    }
}

func discardInstall(in home: URL, name: ModelName, record: InstallRecord?) throws {
    let transaction = transactionURL(in: home, for: name)
    let destination = home.appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant, isDirectory: true)
    let manifest = home.appendingPathComponent("manifests/hf.co", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant + ".json")
    if let record {
        try removeIfPresent(record.stagedModel(beside: destination))
        try removeIfPresent(record.stagedManifest(beside: manifest))
        try syncDirectories(from: destination.deletingLastPathComponent(), through: home)
        try syncDirectories(from: manifest.deletingLastPathComponent(), through: home)
    }
    try removeIfPresent(transaction)
    try syncDirectories(from: transaction.deletingLastPathComponent(), through: home)
}

func finishInstall(in home: URL, name: ModelName) throws {
    let fm = FileManager.default
    let transaction = transactionURL(in: home, for: name)
    let ready = transaction.appendingPathComponent("ready")
    let existingRecord = try readInstallRecord(in: transaction)
    guard try attributesIfPresent(ready) != nil else {
        try discardInstall(in: home, name: name, record: existingRecord)
        return
    }
    let destination = home.appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant, isDirectory: true)
    let manifest = home.appendingPathComponent("manifests/hf.co", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant + ".json")
    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
    let record: InstallRecord
    if let existingRecord {
        record = existingRecord
    } else {
        record = InstallRecord(legacy: true)
        try writeInstallRecord(record, in: transaction, home: home)
    }
    let stagedModel = record.stagedModel(beside: destination)
    let stagedManifest = record.stagedManifest(beside: manifest)
    let backup = record.backup(beside: destination)
    let oldBackup = transaction.appendingPathComponent("old-model", isDirectory: true)
    if record.legacy {
        try prepareLegacyInstall(in: transaction, home: home, stagedModel: stagedModel, stagedManifest: stagedManifest)
    }

    // Sync each rename before advancing so recovery can distinguish the old and new directories.
    if try attributesIfPresent(stagedModel) != nil {
        if try attributesIfPresent(destination) != nil {
            guard try attributesIfPresent(backup) == nil, try attributesIfPresent(oldBackup) == nil else {
                throw StoreError("Conflicting model directories in transaction \(transaction.path).")
            }
            try atomicRename(destination, to: backup)
            try syncDirectory(destination.deletingLastPathComponent())
        }
        try atomicRename(stagedModel, to: destination)
        try syncDirectory(destination.deletingLastPathComponent())
    }
    guard try attributesIfPresent(destination) != nil else {
        throw StoreError("Missing model directory in transaction \(transaction.path).")
    }
    if try attributesIfPresent(stagedManifest) != nil {
        try atomicRename(stagedManifest, to: manifest)
        try syncDirectory(manifest.deletingLastPathComponent())
    }
    guard try attributesIfPresent(manifest) != nil else {
        throw StoreError("Missing manifest in transaction \(transaction.path).")
    }
    try syncDirectory(destination)
    try syncDirectories(from: destination.deletingLastPathComponent(), through: home)
    try syncDirectories(from: manifest.deletingLastPathComponent(), through: home)
    try removeIfPresent(backup)
    try syncDirectory(destination.deletingLastPathComponent())
    try removeIfPresent(transaction)
    try syncDirectories(from: transaction.deletingLastPathComponent(), through: home)
}

private func prepareLegacyInstall(in transaction: URL, home: URL, stagedModel: URL, stagedManifest: URL) throws {
    let prepared = transaction.appendingPathComponent("prepared")
    guard try attributesIfPresent(prepared) == nil else { return }
    let fm = FileManager.default
    let oldModel = transaction.appendingPathComponent("new-model", isDirectory: true)
    let oldManifest = transaction.appendingPathComponent("new-manifest")
    if try attributesIfPresent(oldModel) != nil {
        try removeIfPresent(stagedModel)
        try fm.copyItem(at: oldModel, to: stagedModel)
        try syncDirectoryTree(stagedModel)
    }
    if try attributesIfPresent(oldManifest) != nil {
        try removeIfPresent(stagedManifest)
        guard let attributes = try attributesIfPresent(oldManifest),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw StoreError("Invalid staged manifest \(oldManifest.path).")
        }
        let data = try readBoundedData(at: oldManifest, size: size, label: oldManifest.path)
        try writeSynced(data, to: stagedManifest)
    }
    try syncDirectories(from: stagedModel.deletingLastPathComponent(), through: home)
    try syncDirectories(from: stagedManifest.deletingLastPathComponent(), through: home)
    try writeSynced(Data(), to: prepared)
    try syncDirectory(transaction)
}
