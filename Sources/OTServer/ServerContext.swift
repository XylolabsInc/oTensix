// SPDX-License-Identifier: Apache-2.0
import Hummingbird
import NIOCore
import Synchronization

struct ServerContext: RequestContext {
    let channel: any Channel
    var coreContext: CoreRequestContextStorage

    init(source: ApplicationRequestContextSource) {
        channel = source.channel
        coreContext = .init(source: source)
    }

    func whileConnected<T: Sendable>(_ operation: @Sendable @escaping () async throws -> T) async throws -> T {
        let handler = try await channel.pipeline.handler(type: DisconnectHandler.self).get()
        let task = Task(operation: operation)
        handler.onDisconnect { task.cancel() }
        defer { handler.onDisconnect(nil) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

final class DisconnectHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = Never

    private struct State {
        var disconnected = false
        var cancel: (@Sendable () -> Void)?
    }
    private let state = Mutex(State())

    func onDisconnect(_ cancel: (@Sendable () -> Void)?) {
        let disconnected = state.withLock { state in
            if !state.disconnected { state.cancel = cancel }
            return state.disconnected
        }
        if disconnected { cancel?() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        disconnect()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // HTTP/1 allows the read half to close while the response is still pending.
        if case .inputClosed? = event as? ChannelEvent { disconnect() }
        context.fireUserInboundEventTriggered(event)
    }

    private func disconnect() {
        let cancel = state.withLock { state in
            state.disconnected = true
            defer { state.cancel = nil }
            return state.cancel
        }
        cancel?()
    }
}
