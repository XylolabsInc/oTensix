// SPDX-License-Identifier: Apache-2.0
import ArgumentParser

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a running model.")

    @Argument(parsing: .captureForPassthrough, help: .hidden) var arguments: [String] = []

    func run() throws {
        print("not implemented yet")
        throw ExitCode.failure
    }
}
