// SPDX-License-Identifier: Apache-2.0
import ArgumentParser

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run a model.")

    @Argument(parsing: .captureForPassthrough, help: .hidden) var arguments: [String] = []

    func run() throws {
        print("not implemented yet")
        throw ExitCode.failure
    }
}
