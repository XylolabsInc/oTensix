// SPDX-License-Identifier: Apache-2.0
import ArgumentParser

struct Serve: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve models over HTTP.")

    @Argument(parsing: .captureForPassthrough, help: .hidden) var arguments: [String] = []

    func run() throws {
        print("not implemented yet")
        throw ExitCode.failure
    }
}
