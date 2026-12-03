// SPDX-License-Identifier: Apache-2.0
import Hummingbird

enum StreamFormat: Sendable {
    case ndjson, sse

    var contentType: String {
        switch self {
        case .ndjson: "application/x-ndjson"
        case .sse: "text/event-stream"
        }
    }

    func record(_ value: some Encodable) throws -> ByteBuffer {
        var buffer = ByteBuffer()
        if self == .sse { buffer.writeString("data: ") }
        buffer.writeBytes(try encodeJSON(value))
        buffer.writeString(self == .sse ? "\n\n" : "\n")
        return buffer
    }
}

struct StreamOutput: Sendable {
    let format: StreamFormat
    fileprivate let ready: AsyncThrowingStream<Void, any Error>.Continuation
    fileprivate let bytes: AsyncStream<ByteBuffer>.Continuation

    func write(_ value: some Encodable) throws {
        try Task.checkCancellation()
        bytes.yield(try format.record(value))
        ready.finish()
    }

    func endEvents() {
        bytes.yield(ByteBuffer(string: "data: [DONE]\n\n"))
    }
}

func streamingResponse(
    _ format: StreamFormat, context: ServerContext,
    produce: @Sendable @escaping (StreamOutput) async throws -> Void
) async throws -> Response {
    let (readiness, ready) = AsyncThrowingStream<Void, any Error>.makeStream()
    let (body, bytes) = AsyncStream<ByteBuffer>.makeStream()
    let output = StreamOutput(format: format, ready: ready, bytes: bytes)
    let producer = Task {
        defer { bytes.finish() }
        do {
            try await context.whileConnected { try await produce(output) }
            ready.finish()
        } catch {
            // Until the first record, an error can still set the HTTP status.
            ready.finish(throwing: error)
            if !(error is CancellationError), let record = try? format.record(APIError(error).body) {
                bytes.yield(record)
                if format == .sse { output.endEvents() }
            }
        }
    }
    bytes.onTermination = { @Sendable termination in
        if case .cancelled = termination { producer.cancel() }
    }
    try await withTaskCancellationHandler {
        var iterator = readiness.makeAsyncIterator()
        _ = try await iterator.next()
        try Task.checkCancellation()
    } onCancel: {
        producer.cancel()
    }
    return Response(status: .ok, headers: [.contentType: format.contentType, .cacheControl: "no-cache"],
                    body: .init { writer in
        defer { producer.cancel() }
        try await writer.write(body)
        try await writer.finish(nil)
    })
}
