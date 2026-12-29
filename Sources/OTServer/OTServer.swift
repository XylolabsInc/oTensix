// SPDX-License-Identifier: Apache-2.0
import Hummingbird
import OTScheduler
import OTStore
import ServiceLifecycle

public struct Server: Sendable {
    let store: ModelStore
    let scheduler: Scheduler
    let strictSampling: Bool
    let contextLength: Int
    let defaultKeepAlive: KeepAlive
    let kernels: Bool

    public init(
        store: ModelStore = ModelStore(), scheduler: Scheduler,
        strictSampling: Bool = false, contextLength: Int = 4096, defaultKeepAlive: KeepAlive = .defaultValue,
        kernels: Bool = false
    ) {
        self.store = store
        self.scheduler = scheduler
        self.strictSampling = strictSampling
        self.contextLength = contextLength
        self.defaultKeepAlive = defaultKeepAlive
        self.kernels = kernels
    }

    public func run(on address: ServerAddress, shutdown: AsyncStream<Void>) async throws {
        try RequestFiles(home: store.home).removeLeftovers()
        let router = Router(context: ServerContext.self)
        router.add(middleware: JSONErrors(scheduler: scheduler))
        router.get("/api/version") { _, _ in try jsonResponse(["version": "0.1.2"]) }
        router.get("/api/tags") { _, _ in try await tags() }
        router.get("/api/ps") { _, _ in try await processes() }
        router.post("/api/show") { request, context in try await show(request, context: context) }
        router.post("/api/pull") { request, context in try await pull(request, context: context) }
        router.delete("/api/delete") { request, context in try await delete(request, context: context) }
        router.post("/api/generate") { request, context in try await generation(.generate, request, context) }
        router.post("/api/chat") { request, context in try await generation(.chat, request, context) }
        router.post("/api/forecast") { request, context in try await forecast(request, context: context) }
        router.post("/api/embed") { request, context in try await embed(request, context: context, openAI: false) }
        router.post("/api/embeddings") { _, _ -> Response in
            throw APIError.badRequest("Use POST /api/embed for text embeddings.")
        }

        router.get("/v1/models") { _, _ in try await openAIModels() }
        router.get("/v1/models/**") { request, _ in try await openAIModel(request) }
        router.post("/v1/completions") { request, context in try await generation(.completions, request, context) }
        router.post("/v1/chat/completions") { request, context in try await generation(.chatCompletions, request, context) }
        router.post("/v1/images/generations") { request, context in try await generateImage(request, context: context) }
        router.post("/v1/audio/transcriptions") { request, context in try await transcription(request, context: context) }
        router.post("/v1/audio/speech") { request, context in try await speech(request, context: context) }

        router.post("/v1/embeddings") { request, context in try await embed(request, context: context, openAI: true) }

        let app = Application(
            router: router,
            server: .http1(configuration: .init(additionalChannelHandlers: [DisconnectHandler()])),
            configuration: .init(address: .hostname(address.host, port: address.port), serverName: "otensix")
        )
        let services = ServiceGroup(services: [app], logger: app.logger)
        let shutdownTask = Task {
            var signals = shutdown.makeAsyncIterator()
            if await signals.next() != nil {
                await services.triggerGracefulShutdown()
                await scheduler.shutdown()
            }
        }
        defer { shutdownTask.cancel() }
        do {
            try await services.run()
        } catch {
            await scheduler.shutdown()
            throw error
        }
        await scheduler.shutdown()
    }

    private func generation(
        _ route: GenerationRoute, _ request: Request, _ context: ServerContext
    ) async throws -> Response {
        let limit = route == .completions ? jsonRequestLimit : ImageInput.requestLimit
        let buffer = try await request.body.collect(upTo: limit)
        let body = try decodeJSON(GenerationBody.self, from: buffer, logger: context.logger)
        if buffer.readableBytes > jsonRequestLimit && !body.hasImages {
            throw HTTPError(.contentTooLarge)
        }
        let input = try GenerationInput(
            body, route: route, strictSampling: strictSampling, defaultContextLength: contextLength,
            defaultKeepAlive: defaultKeepAlive
        )
        if route.isOpenAI { return try await openAIGeneration(input, context: context) }
        return try await ollamaGeneration(input, context: context)
    }
}
