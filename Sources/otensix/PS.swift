// SPDX-License-Identifier: Apache-2.0
import ArgumentParser
import Foundation
import OTServer
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PS: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ps", abstract: "List running models.")

    func run() async throws {
        let data = try await requestServer("api/ps")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let running = try decoder.decode(RunningModels.self, from: data)
        let sizes = ByteCountFormatter()
        let loaded = running.models.map { model in
            let size = sizes.string(fromByteCount: Int64(clamping: model.size))
            let until = model.expiresAt?.formatted(.relative(presentation: .named)) ?? "forever"
            return [model.name, "loaded", String(model.digest?.prefix(12) ?? ""), size, String(model.chip),
                    String(model.maxSeq), model.trace ? "on" : "off", until, ""]
        }
        let loading = running.loading.map { model in
            [model.name, model.reload ? "reloading" : "loading", "", "", String(model.chip), "", "", "", model.detail ?? ""]
        }
        let released = running.released.map { model in
            [model.name, "released", "", "", String(model.chip), "", "", "", model.reason]
        }
        printTable(["NAME", "STATE", "ID", "SIZE", "CHIP", "MAX_SEQ", "TRACE", "UNTIL", "DETAIL"],
                   rows: loaded + loading + released)
    }
}

func requestServer(_ path: String, body: Data? = nil) async throws -> Data {
    let address = try ServerAddress()
    var request = URLRequest(url: address.clientURL.appendingPathComponent(path))
    if let body {
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let response = response as? HTTPURLResponse else {
        throw ValidationError("The server did not return an HTTP response.")
    }
    guard (200..<300).contains(response.statusCode) else {
        struct Failure: Decodable { let error: String }
        let error = try? JSONDecoder().decode(Failure.self, from: data)
        throw ValidationError(error?.error ?? "Server returned HTTP \(response.statusCode).")
    }
    return data
}
