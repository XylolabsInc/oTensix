// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import OTPrompt
import OTStore

struct Show: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show an installed model's export details.")

    @Argument(help: "A model name or alias.") var name: String

    func run() async throws {
        let details = try await ModelStore().show(name, selectTemplate: selectChatTemplate)
        let manifest = details.model.manifest
        print("Commit \(escapeControls(manifest.commit))")
        print("Model type \(escapeControls(details.modelType ?? "unknown"))")
        if let error = details.chatTemplateError {
            print("Chat template invalid: \(escapeControls(error))")
        } else {
            print("Chat template \(details.hasChatTemplate ? "present" : "missing")")
        }
        print()
        printTable(["FORMAT", "MATRICES"], rows: details.formats.sorted { $0.key < $1.key }.map {
            [escapeControls($0.key), String($0.value)]
        })
        print()
        printTable(["PATH", "BYTES", "SHA256", "GIT OID"], rows: manifest.files.map {
            [escapeControls($0.path), String($0.size), escapeControls($0.sha256), escapeControls($0.gitOID)]
        })
    }
}
