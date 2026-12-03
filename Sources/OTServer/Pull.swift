// SPDX-License-Identifier: Apache-2.0
import Hummingbird
import OTStore

private struct PullStatus: Encodable {
    let status: String
    var digest: String?
    var total: Int64?
    var completed: Int64?

    init(status: String) {
        self.status = status
    }

    init(_ progress: PullProgress) {
        status = switch progress.status {
        case .checking: "checking"
        case .downloading: "downloading"
        case .retrying: "verification failed, retrying"
        case .cached: "cached"
        case .downloaded: "downloaded"
        case .repaired: "repaired"
        }
        digest = progress.digest
        total = progress.total
        completed = progress.completed
    }
}

extension Server {
    func pull(_ request: Request, context: ServerContext) async throws -> Response {
        let body = try await decodeJSON(ModelBody.self, from: request, logger: context.logger)
        let name = try body.requestedModel(allowsStream: true)
        let success = PullStatus(status: "success")
        if body.stream ?? true {
            return try await streamingResponse(.ndjson, context: context) { output in
                try await store.pull(name) { progress in
                    try? output.write(PullStatus(progress))
                }
                try output.write(success)
            }
        }
        return try await context.whileConnected {
            try await store.pull(name)
            return try jsonResponse(success)
        }
    }
}
