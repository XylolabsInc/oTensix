// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import Logging
import OTEngine
import OTScheduler
import OTStore

struct APIError: LocalizedError {
    struct Body: Encodable {
        let error: APIError
        let openAI: Bool

        enum CodingKeys: String, CodingKey { case error }
        enum DetailKeys: String, CodingKey { case message, type, param, code }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            if openAI {
                var details = fields.nestedContainer(keyedBy: DetailKeys.self, forKey: .error)
                try details.encode(error.message, forKey: .message)
                try details.encode(error.status.code >= 500 ? "server_error" : "invalid_request_error", forKey: .type)
                try details.encode(error.param, forKey: .param)
                try details.encode(error.code, forKey: .code)
            } else {
                try fields.encode(error.message, forKey: .error)
            }
        }
    }

    let status: HTTPResponse.Status
    let message: String
    let param: String?
    let code: String?
    var errorDescription: String? { message }
    func body(openAI: Bool) -> Body { .init(error: self, openAI: openAI) }

    static func badRequest(_ message: String, param: String? = nil) -> Self {
        .init(status: .badRequest, message: message, param: param)
    }

    static func unsupported(_ field: String) -> Self { .badRequest("Unsupported field '\(field)'.", param: field) }

    init(status: HTTPResponse.Status, message: String, param: String? = nil, code: String? = nil) {
        self.status = status
        self.message = message
        self.param = param
        self.code = code
    }

    init(_ error: any Error, logger: Logger) {
        switch error {
        case SchedulerError.shuttingDown, SchedulerError.cancelledByShutdown, SchedulerError.workerExitUnconfirmed:
            self.init(status: .serviceUnavailable, message: String(describing: error))
            return
        case SchedulerError.tooManyReleases:
            self.init(status: .serviceUnavailable, message: String(describing: error), code: "model_released")
            return
        default:
            break
        }
        let mapped = Self(error)
        if mapped.status.code >= 500 {
            logger.error("Request failed: \(String(reflecting: error))")
            self.init(status: mapped.status, message: "Internal server error.", code: "internal_server_error")
        } else {
            self = mapped
        }
    }

    private init(_ error: any Error) {
        switch error {
        case let error as APIError:
            self = error
        case let error as ImageFeatureUnavailable:
            self = .badRequest(error.localizedDescription, param: "images")
        case ImageGenerationError.invalid(let message, let param):
            self = .badRequest(message, param: param)
        case let error as ForecastFeatureUnavailable:
            self = .badRequest(error.localizedDescription, param: "model")
        case let error as EmbeddingError:
            self = .badRequest(error.message, param: error.param)
        case let error as AudioFeatureUnavailable:
            self = .badRequest(error.localizedDescription, param: "model")
        case ModelLookupError.notFound(let message):
            self.init(status: .notFound, message: message, param: "model", code: "model_not_found")
        case ModelLookupError.invalid(let message):
            self = .badRequest(message, param: "model")
        case SchedulerError.invalidKeepAlive:
            self = .badRequest(String(describing: error), param: "keep_alive")
        case SchedulerError.invalidNumCtx:
            self = .badRequest(String(describing: error), param: "num_ctx")
        case let error as HTTPError:
            self.init(status: error.status, message: error.body ?? error.status.reasonPhrase)
        default:
            self.init(status: .internalServerError, message: "Internal server error.")
        }
    }
}

struct JSONErrors: RouterMiddleware {
    let scheduler: Scheduler

    func handle(
        _ request: Request, context: ServerContext, next: (Request, ServerContext) async throws -> Response
    ) async throws -> Response {
        do {
            guard !scheduler.isShuttingDown else { throw SchedulerError.shuttingDown }
            return try await next(request, context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let error = APIError(error, logger: context.logger)
            let path = request.uri.path
            let openAI = path == "/v1" || path.hasPrefix("/v1/")
            return try jsonResponse(error.body(openAI: openAI), status: error.status)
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
    try jsonResponse(bytes: encodeJSON(value), status: status)
}

func jsonResponse(bytes: Data, status: HTTPResponse.Status = .ok) -> Response {
    Response(status: status, headers: [.contentType: "application/json"],
             body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
}

let jsonRequestLimit = 1024 * 1024

func decodeJSON<T: Decodable>(_ type: T.Type, from request: Request, logger: Logger) async throws -> T {
    try decodeJSON(type, from: await request.body.collect(upTo: jsonRequestLimit), logger: logger)
}

func decodeJSON<T: Decodable>(_ type: T.Type, from buffer: ByteBuffer, logger: Logger) throws -> T {
    let decoder = JSONDecoder()
    decoder.userInfo[.requestLogger] = logger
    do {
        return try decoder.decode(type, from: Data(buffer.readableBytesView))
    } catch let error as DecodingError {
        switch error {
        case .keyNotFound(let key, _):
            throw APIError.badRequest("Missing field '\(key.stringValue)'.", param: key.stringValue)
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            if let key = context.codingPath.last {
                throw APIError.badRequest("Invalid field '\(key.stringValue)'.", param: key.stringValue)
            }
            throw APIError.badRequest("Invalid JSON request.")
        @unknown default:
            throw APIError.badRequest("Invalid JSON request.")
        }
    }
}
