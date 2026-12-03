// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Foundation
import OTStore

struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List installed models.")

    func run() async throws {
        let models = try await ModelStore().list()
        let sizes = ByteCountFormatter()
        let rows = models.map { model in
            [escapeControls(model.name), model.id, sizes.string(fromByteCount: model.size),
             model.manifest.pulledAt.formatted(.relative(presentation: .named))]
        }
        printTable(["NAME", "ID", "SIZE", "MODIFIED"], rows: rows)
    }
}
