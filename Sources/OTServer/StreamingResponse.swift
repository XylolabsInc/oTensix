// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import Logging
import Synchronization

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

final class StreamOutput: Sendable {
    private let format: StreamFormat
    private let ready: AsyncThrowingStream<Void, any Error>.Continuation
    private let bytes: AsyncStream<ByteBuffer>.Continuation
    private let started = Mutex(false)

    fileprivate init(
        format: StreamFormat, ready: AsyncThrowingStream<Void, any Error>.Continuation,
        bytes: AsyncStream<ByteBuffer>.Continuation
    ) {
        self.format = format
        self.ready = ready
        self.bytes = bytes
    }

    func write(_ value: some Encodable) throws {
        try writeBuffer(format.record(value))
    }

    func comment(_ text: String) throws {
        let scalars = text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        let line = String(String.UnicodeScalarView(scalars))
        try writeBuffer(ByteBuffer(string: ": \(line)\n\n"))
    }

    private func writeBuffer(_ buffer: ByteBuffer) throws {
        try Task.checkCancellation()
        bytes.yield(buffer)
        let first = started.withLock { started in
            defer { started = true }
            return !started
        }
        if first { ready.finish() }
    }

    func endEvents() {
        bytes.yield(ByteBuffer(string: "data: [DONE]\n\n"))
    }

    fileprivate func fail(_ error: any Error, logger: Logger) {
        // Until the first record, send the error through the HTTP middleware.
        ready.finish(throwing: error)
        guard !(error is CancellationError), started.withLock({ $0 }) else { return }
        let body = APIError(error, logger: logger).body(openAI: format == .sse)
        if let record = try? format.record(body) {
            bytes.yield(record)
            if format == .sse { endEvents() }
        }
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
            output.fail(error, logger: context.logger)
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
