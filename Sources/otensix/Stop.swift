// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Foundation

struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a running model.")

    @Argument(help: "A running model name or alias.") var name: String

    func run() async throws {
        struct Unload: Encodable {
            let model: String
            let keepAlive = 0
            let stream = false
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        _ = try await requestServer("api/generate", body: encoder.encode(Unload(model: name)))
    }
}
