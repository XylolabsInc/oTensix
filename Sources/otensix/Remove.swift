// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import OTStore

struct Remove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rm", abstract: "Remove an installed model.")

    @Argument(help: "A model name or alias.") var name: String

    func run() async throws {
        let removed = try await ModelStore().remove(name)
        print("deleted \(escapeControls(removed))")
    }
}
