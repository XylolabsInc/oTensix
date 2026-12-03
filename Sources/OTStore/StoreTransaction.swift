// SPDX-License-Identifier: Apache-2.0
import Foundation

func transactionURL(in home: URL, for name: ModelName) -> URL {
    home.appendingPathComponent("transactions/hf.co", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant, isDirectory: true)
}

func recoverInstalls(in home: URL) throws {
    let root = home.appendingPathComponent("transactions/hf.co", isDirectory: true)
    for org in try children(of: root) where org.hasDirectoryPath {
        for repo in try children(of: org) where repo.hasDirectoryPath {
            for transaction in try children(of: repo) where transaction.hasDirectoryPath {
                let name = try ModelName(
                    repo: org.lastPathComponent + "/" + repo.lastPathComponent,
                    diskVariant: transaction.lastPathComponent
                )
                try finishInstall(in: home, name: name)
            }
        }
    }
}

func finishInstall(in home: URL, name: ModelName) throws {
    let fm = FileManager.default
    let transaction = transactionURL(in: home, for: name)
    let ready = transaction.appendingPathComponent("ready")
    guard try attributesIfPresent(ready) != nil else {
        try removeIfPresent(transaction)
        return
    }
    let stagedModel = transaction.appendingPathComponent("new-model", isDirectory: true)
    let stagedManifest = transaction.appendingPathComponent("new-manifest")
    let backup = transaction.appendingPathComponent("old-model", isDirectory: true)
    let destination = home.appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant, isDirectory: true)
    let manifest = home.appendingPathComponent("manifests/hf.co", isDirectory: true)
        .appendingPathComponent(name.repo, isDirectory: true)
        .appendingPathComponent(name.diskVariant + ".json")
    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)

    // Once ready, move the old links aside, install the new links, then publish the manifest;
    // recovery repeats the unfinished steps under the store lock before any reader proceeds.
    if try attributesIfPresent(stagedModel) != nil {
        if try attributesIfPresent(destination) != nil {
            guard try attributesIfPresent(backup) == nil else {
                throw StoreError("Conflicting model directories in transaction \(transaction.path).")
            }
            try atomicRename(destination, to: backup)
        }
        try atomicRename(stagedModel, to: destination)
    }
    guard try attributesIfPresent(destination) != nil else {
        throw StoreError("Missing model directory in transaction \(transaction.path).")
    }
    if try attributesIfPresent(stagedManifest) != nil {
        try atomicRename(stagedManifest, to: manifest)
    }
    guard try attributesIfPresent(manifest) != nil else {
        throw StoreError("Missing manifest in transaction \(transaction.path).")
    }
    try removeIfPresent(transaction)
}
