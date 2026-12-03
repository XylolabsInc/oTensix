// SPDX-License-Identifier: Apache-2.0
import ArgumentParser

struct PS: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ps", abstract: "List running models.")

    @Argument(parsing: .captureForPassthrough, help: .hidden) var arguments: [String] = []

    func run() throws {
        print("not implemented yet")
        throw ExitCode.failure
    }
}
