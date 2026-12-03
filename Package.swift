// swift-tools-version: 6.2
// oTensix: an Ollama-style LLM runner for Tenstorrent Tensix chips. The targets follow docs/design.md §3.
// Every dependency is pinned exactly; the versions were checked on GitHub on 2026-12-03.
import PackageDescription

let package = Package(
    name: "oTensix",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "otensix", targets: ["otensix"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.29.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.2"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.17.2"),
    ],
    targets: [
        .executableTarget(
            name: "otensix",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "OTStore", "OTPrompt", "OTEngine", "OTWorkerEngine", "OTScheduler", "OTServer",
            ]
        ),
        // Store, manifests, name resolution, Hugging Face client, SHA-256 and SHA-1.
        .target(
            name: "OTStore",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        // Tokenizer, chat template, stop ids, <think> split, incremental detokenizer.
        .target(name: "OTPrompt"),
        // The Engine protocol both engines implement.
        .target(name: "OTEngine"),
        // Path A: the tensix-runner worker process, framing, cancel, health.
        .target(
            name: "OTWorkerEngine",
            dependencies: [
                "OTEngine",
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        // Path B (phase 2): the C shim's module map, and the native engine over it.
        .target(name: "CTTNN"),
        .target(name: "OTNativeEngine", dependencies: ["OTEngine", "CTTNN"]),
        // One actor per chip: FIFO queue, keep-alive timers, state for ps.
        .target(name: "OTScheduler", dependencies: ["OTEngine"]),
        // Hummingbird routes, NDJSON and SSE encoders.
        .target(
            name: "OTServer",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                "OTStore", "OTPrompt", "OTEngine", "OTScheduler",
            ]
        ),
    ]
)
