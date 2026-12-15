// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import ArgumentParser
import Foundation
import OTEngine
import OTWorkerEngine
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Install tensix-runner and configure the worker Python."
    )

    static let repositoryURL = "https://github.com/XylolabsInc/tensix-runner.git"
    static let pinnedCommit = "fdbc926883217b76851e319e0247910a9cfffa16"

    enum SimulatorArch: String, ExpressibleByArgument {
        case bh, wh
    }

    @Option(help: "Directory for the tensix-runner checkout (default: ~/tensix-runner).")
    var dir: String?

    @Option(help: "Install the ttsim simulator for Blackhole (bh) or Wormhole (wh).")
    var ttsim: SimulatorArch?

    func validate() throws {
        guard dir != "" else { throw ValidationError("--dir requires a nonempty path") }
    }

    func run() async throws {
        let checkout = resolveCheckoutDirectory()
        let needsClone = try await inspectCheckout(checkout)

        if needsClone {
            writeOutput("1/5 cloning tensix-runner into \(checkout.path)\n")
            _ = try await runCommand("git", ["clone", Self.repositoryURL, checkout.path])
        } else {
            writeOutput("1/5 fetching tensix-runner in \(checkout.path)\n")
            _ = try await runCommand("git", ["-C", checkout.path, "fetch"])
        }

        writeOutput("2/5 checking out \(Self.pinnedCommit)\n")
        _ = try await runCommand("git", ["-C", checkout.path, "checkout", "--detach", Self.pinnedCommit])

        let installScript = checkout.appendingPathComponent("scripts/install.sh").path
        let installArgs = ttsim.map { ["--ttsim", $0.rawValue] } ?? []
        let ttsimNote = ttsim.map { " --ttsim \($0.rawValue)" } ?? ""
        writeOutput("3/5 running \(installScript)\(ttsimNote)\n")
        _ = try await runCommand(installScript, installArgs)

        let pythonPath = checkout.appendingPathComponent(".venv/bin/python").path
        let configURL = WorkerConfiguration.configURL()
        writeOutput("4/5 writing worker_python to \(configURL.path)\n")
        do {
            try WorkerConfiguration.writeWorkerPython(pythonPath)
        } catch {
            writeError(oneLine(error) + "\n")
            throw ExitCode.failure
        }

        do {
            let version = try await WorkerCheck.checkPython(pythonPath)
            writeOutput("5/5 ready: \(pythonPath) (tensix-runner \(version))\n")
        } catch let error as WorkerCheckError {
            writeError(error.message + "\n")
            if error.tailLines.count > 1 {
                for line in error.tailLines {
                    writeError(line + "\n")
                }
            }
            let code = error.exitCode ?? 1
            throw ExitCode(code == 0 ? 1 : code)
        }
    }

    private func resolveCheckoutDirectory() -> URL {
        if let dir {
            let expanded = OtensixConfigFile.expandTilde(dir)
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        return WorkerConfiguration.defaultCheckoutDirectory().standardizedFileURL
    }

    private func inspectCheckout(_ checkout: URL) async throws -> Bool {
        var linkInfo = stat()
        if lstat(checkout.path, &linkInfo) != 0 {
            let code = errno
            if code == ENOENT { return true }
            writeError("otensix: could not inspect \(checkout.path): \(String(cString: strerror(code)))\n")
            throw ExitCode.failure
        }

        var targetInfo = stat()
        if stat(checkout.path, &targetInfo) != 0 {
            let code = errno
            writeError("otensix: could not inspect \(checkout.path): \(String(cString: strerror(code)))\n")
            throw ExitCode.failure
        }
        guard (targetInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            writeError("otensix: \(checkout.path) exists and is not a directory\n")
            throw ExitCode.failure
        }

        let gitMarker = checkout.appendingPathComponent(".git").path
        var gitInfo = stat()
        if lstat(gitMarker, &gitInfo) == 0 {
            try await verifyCleanCheckout(checkout)
            return false
        }
        let gitError = errno
        if gitError != ENOENT {
            writeError("otensix: could not inspect \(gitMarker): \(String(cString: strerror(gitError)))\n")
            throw ExitCode.failure
        }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: checkout.path)
        } catch {
            writeError("otensix: could not inspect \(checkout.path): \(oneLine(error))\n")
            throw ExitCode.failure
        }
        guard entries.isEmpty else {
            writeError("otensix: \(checkout.path) exists and is not a git checkout; refusing to touch it\n")
            throw ExitCode.failure
        }
        return true
    }

    private func verifyCleanCheckout(_ checkout: URL) async throws {
        let result = try await runCommand("git", ["-C", checkout.path, "status", "--porcelain"])
        if result.stdoutWasNonEmpty {
            writeError("otensix: \(checkout.path) has local changes; refusing to touch it\n")
            for line in result.tailLines {
                writeError(line + "\n")
            }
            throw ExitCode.failure
        }
    }

    private func runCommand(_ executable: String, _ arguments: [String]) async throws -> CommandResult {
        let command = ([executable] + arguments).joined(separator: " ")
        let result: CommandResult
        do {
            result = try await CommandRunner.run(executable: executable, arguments: arguments)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            writeError("otensix: setup failed to run \(command): \(oneLine(error))\n")
            throw ExitCode.failure
        }
        guard let status = result.status, status.isSuccess else {
            let reason = result.status?.summary ?? "timed out"
            writeError("otensix: setup failed (\(reason)): \(command)\n")
            for line in result.tailLines {
                writeError(line + "\n")
            }
            let code = result.status?.exitCode ?? 1
            throw ExitCode(code == 0 ? 1 : code)
        }
        return result
    }
}
