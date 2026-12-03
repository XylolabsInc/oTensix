// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Foundation
import OTStore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct Pull: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Download and verify a model export.")

    @Argument(help: "A model name or alias.") var name: String
    @Option(help: "The export folder for an unqualified Hub name.") var variant: String?

    func run() async throws {
        let tty = isatty(STDOUT_FILENO) == 1
        do {
            try await ModelStore().pull(name, variant: variant) { progress in
                render(progress, tty: tty)
            }
        } catch {
            if tty {
                FileHandle.standardOutput.write(Data("\r\u{001B}[2K".utf8))
            }
            throw error
        }
        print("success")
    }
}

private func render(_ progress: PullProgress, tty: Bool) {
    let status: String
    let finished: Bool
    switch progress.status {
    case .checking:
        status = "checking"
        finished = false
    case .downloading:
        let percent = progress.total == 0 ? 100 : Int(100 * Double(progress.completed) / Double(progress.total))
        status = "downloading \(percent)%"
        finished = false
    case .retrying:
        status = "verification failed, retrying"
        finished = false
    case .cached:
        status = "cached"
        finished = true
    case .downloaded:
        status = "downloaded"
        finished = true
    case .repaired:
        status = "corrupt blob detected and re-fetched"
        finished = true
    }
    guard tty || finished else { return }
    let prefix = tty ? "\r\u{001B}[2K" : ""
    let suffix = finished ? "\n" : ""
    let line = "\(prefix)\(escapeControls(progress.path))  \(progress.total) B  \(status)\(suffix)"
    FileHandle.standardOutput.write(Data(line.utf8))
}
