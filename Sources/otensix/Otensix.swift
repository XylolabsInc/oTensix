// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Foundation

@main
struct Otensix: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "otensix",
        abstract: "Manage Tensix model exports.",
        subcommands: [
            Setup.self, Pull.self, List.self, Show.self, Remove.self, Run.self, Forecast.self, Embed.self,
            Image.self, Transcribe.self, Speak.self, Serve.self, PS.self, Stop.self,
        ]
    )

    static func main() async {
        do {
            var command = try await asyncParseAsRoot()
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            let code = exitCode(for: error)
            if code == .success || error is ExitCode {
                exit(withError: error)
            }
            let message = Self.message(for: error).split(whereSeparator: \.isNewline).joined(separator: " ")
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(withError: code)
        }
    }
}
