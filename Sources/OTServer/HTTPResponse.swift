// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import OTScheduler
import OTStore

struct APIError: LocalizedError {
    struct Body: Encodable { let error: String }

    let status: HTTPResponse.Status
    let message: String
    var errorDescription: String? { message }
    var body: Body { .init(error: message) }

    static func badRequest(_ message: String) -> Self { .init(status: .badRequest, message: message) }
    static func unsupported(_ field: String) -> Self { .badRequest("Unsupported field '\(field)'.") }

    init(status: HTTPResponse.Status, message: String) {
        self.status = status
        self.message = message
    }

    init(_ error: any Error) {
        switch error {
        case let error as APIError:
            self = error
        case ModelLookupError.notFound(let message):
            self.init(status: .notFound, message: message)
        case ModelLookupError.invalid(let message):
            self = .badRequest(message)
        case SchedulerError.invalidKeepAlive, SchedulerError.invalidNumCtx:
            self = .badRequest(String(describing: error))
        case let error as HTTPError:
            self.init(status: error.status, message: error.body ?? error.status.reasonPhrase)
        default:
            self.init(status: .internalServerError, message: String(describing: error))
        }
    }
}

struct JSONErrors: RouterMiddleware {
    func handle(
        _ request: Request, context: ServerContext, next: (Request, ServerContext) async throws -> Response
    ) async throws -> Response {
        do {
            return try await next(request, context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let error = APIError(error)
            return try jsonResponse(error.body, status: error.status)
        }
    }
}

func encodeJSON(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return try encoder.encode(value)
}

func jsonResponse(_ value: some Encodable, status: HTTPResponse.Status = .ok) throws -> Response {
    let bytes = try encodeJSON(value)
    return Response(status: status, headers: [.contentType: "application/json"],
                    body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
}

func decodeJSON<T: Decodable>(_ type: T.Type, from request: Request) async throws -> T {
    let buffer = try await request.body.collect(upTo: 1024 * 1024)
    do {
        return try JSONDecoder().decode(type, from: Data(buffer.readableBytesView))
    } catch let error as DecodingError {
        switch error {
        case .keyNotFound(let key, _):
            throw APIError.badRequest("Missing field '\(key.stringValue)'.")
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            if let key = context.codingPath.last {
                throw APIError.badRequest("Invalid field '\(key.stringValue)'.")
            }
            throw APIError.badRequest("Invalid JSON request.")
        @unknown default:
            throw APIError.badRequest("Invalid JSON request.")
        }
    }
}
