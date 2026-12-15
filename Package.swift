// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// oTensix: an Ollama-style LLM runner for Tenstorrent Tensix chips. The targets follow docs/design.md §3.
// Every dependency is pinned exactly; the versions were checked on GitHub on 2026-12-03.
import PackageDescription

let package = Package(
    name: "oTensix",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "otensix", targets: ["otensix"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
        // 4.x, not 5.x: swift-transformers 1.4.0 accepts swift-crypto 3.0.0 up to (not including) 5.0.0.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.29.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.13.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.2"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.17.2"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-jinja.git", exact: "3.2.1"),
    ],
    targets: [
        .executableTarget(
            name: "otensix",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "OTStore", "OTPrompt", "OTEngine", "OTWorkerEngine", "OTNativeEngine", "OTScheduler", "OTServer",
            ]
        ),
        // Store, manifests, name resolution, Hugging Face client, SHA-256 and SHA-1.
        .target(
            name: "OTStore",
            dependencies: [
                "OTEngine",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        // Tokenizer, chat template, stop ids, <think> split, incremental detokenizer.
        .target(
            name: "OTPrompt",
            dependencies: [
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "Jinja", package: "swift-jinja"),
            ]
        ),
        // The Engine protocol both engines implement.
        .target(name: "OTEngine"),
        .systemLibrary(name: "CZlib"),
        // Path A: the tensix-runner worker process, framing, cancel, health.
        .target(
            name: "OTWorkerEngine",
            dependencies: [
                "OTEngine", "CZlib",
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        // Path B (phase 2): the C shim's module map, and the native engine over it.
        .target(name: "CTTNN", linkerSettings: [.linkedLibrary("dl", .when(platforms: [.linux]))]),
        .target(name: "OTNativeEngine", dependencies: ["OTEngine", "CTTNN"]),
        // One actor per chip: FIFO queue, keep-alive timers, state for ps.
        .target(name: "OTScheduler", dependencies: ["OTEngine", .product(name: "Logging", package: "swift-log")]),
        // Hummingbird routes, NDJSON and SSE encoders.
        .target(
            name: "OTServer",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                "OTStore", "OTPrompt", "OTEngine", "OTScheduler",
            ]
        ),
    ]
)
