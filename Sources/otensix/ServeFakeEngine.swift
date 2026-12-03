// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTEngine
import OTPrompt

actor ServeFakeEngine: Engine {
    private var plain: [UInt32] = []
    private var thinking: [UInt32] = []
    private var thinkingSuffix: [UInt32] = []

    func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        let tokenizer = try await OTPrompt(exportDirectory: URL(fileURLWithPath: model.exportDir))
        let script = "Hello across the stop boundary." + String(repeating: " more", count: 256)
        plain = try tokenizer.encode(script)
        thinking = try tokenizer.encode("<think>Check the answer.</think>" + script)
        let rendered = try tokenizer.chatPrompt([["role": "user", "content": "Hello"]], thinking: true)
        thinkingSuffix = Array(try tokenizer.encode(rendered).suffix(3))
        let device = DeviceInfo(arch: "fake", grid: [], dramBanks: 0, l1Bytes: 0, simulator: false)
        return LoadInfo(family: "fake", maxSeq: options.maxSeq, seconds: 0, device: device)
    }

    nonisolated func generate(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, any Error> {
        let (stream, output) = AsyncThrowingStream<TokenEvent, any Error>.makeStream()
        let task = Task {
            let script = await scriptedTokens(for: ids)
            let count = min(script.count, params.maxNew)
            print("fake start \(Date.now.timeIntervalSince1970) max_new=\(params.maxNew)")
            do {
                for token in script.prefix(count) {
                    try await Task.sleep(for: .milliseconds(35))
                    output.yield(.token(token))
                }
                output.yield(.done(.init(reason: .length, nPrompt: ids.count, nNew: count,
                                         prefillS: 0.01, decodeS: Double(count) * 0.035, cpuS: 0)))
                print("fake finish \(Date.now.timeIntervalSince1970) max_new=\(params.maxNew)")
                output.finish()
            } catch {
                print("fake cancel \(Date.now.timeIntervalSince1970) max_new=\(params.maxNew)")
                output.finish(throwing: error)
            }
        }
        output.onTermination = { @Sendable termination in
            if case .cancelled = termination { task.cancel() }
        }
        return stream
    }

    func unload() async throws {}

    private func scriptedTokens(for ids: [UInt32]) -> [UInt32] {
        ids.suffix(thinkingSuffix.count).elementsEqual(thinkingSuffix) ? thinking : plain
    }
}
