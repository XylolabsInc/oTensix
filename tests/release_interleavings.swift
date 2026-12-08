// SPDX-License-Identifier: Apache-2.0
import Foundation
import OTEngine
import OTScheduler
import Synchronization

private enum PlannedError: Error { case load, stopped, generation }
private enum Scenario: Sendable {
    case deferred, failedLoad, expiryExit, unloadSuccess, replay, interruptedReload
    case staleWorker, failedExplicitUnload, unconfirmedExit, switchUnconfirmedExit
    case unconfirmedAudioExit
}

private actor Barriers {
    private var reached = Set<String>()

    func signal(_ name: String) { reached.insert(name) }
    func hasReached(_ name: String) -> Bool { reached.contains(name) }

    func wait(_ name: String) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        while !reached.contains(name) {
            guard clock.now < deadline else { fatalError("barrier timed out: \(name)") }
            try? await clock.sleep(for: .milliseconds(5))
        }
    }
}

private final class Factory: Sendable {
    let count = Mutex(0)
    let barriers: Barriers
    let scenario: Scenario

    init(_ scenario: Scenario, _ barriers: Barriers) {
        self.scenario = scenario
        self.barriers = barriers
    }

    func make() -> ControlledEngine {
        let index = count.withLock { value in value += 1; return value }
        return ControlledEngine(index, scenario, barriers)
    }
}

private actor ControlledEngine: Engine {
    private let index: Int
    private let scenario: Scenario
    private let barriers: Barriers
    private var handler: (@Sendable (EngineNotice) async -> Void)?
    private var loads = 0
    private var unloads = 0

    init(_ index: Int, _ scenario: Scenario, _ barriers: Barriers) {
        self.index = index
        self.scenario = scenario
        self.barriers = barriers
    }

    func setNoticeHandler(_ handler: (@Sendable (EngineNotice) async -> Void)?) async {
        self.handler = handler
        if scenario == .deferred, index == 2 {
            await barriers.signal("replacement-attached")
            await barriers.wait("allow-replacement")
        }
    }

    func load(_ model: ModelRef, _ options: LoadOptions) async throws -> LoadInfo {
        loads += 1
        if scenario == .staleWorker {
            await barriers.signal("stale-load-\(index)-\(loads)")
            if index == 1, loads == 2 {
                await barriers.signal("reload-entered")
                await barriers.wait("deliver-old-exit")
                await handler?(.released("old release during load", workerProcess: 1))
                await handler?(.exited(0, workerProcess: 1))
                await barriers.signal("old-exit-deferred")
                await barriers.wait("allow-new-process")
            }
        }
        if scenario == .interruptedReload, index > 1 || loads > 1 {
            await barriers.signal("interrupted-reload-\(index)")
            await handler?(.exited(0))
            throw EngineModelReleased(.exited(0))
        }
        if index == 1, scenario == .failedLoad { throw PlannedError.load }
        if index == 1, scenario == .deferred {
            await handler?(.released("released before exit"))
            await handler?(.exited(0))
            await barriers.signal("notices-deferred")
            await barriers.wait("allow-load")
        }
        return LoadInfo(family: "stub", maxSeq: options.maxSeq, seconds: 0,
                        device: DeviceInfo(arch: "stub", grid: [1, 1], dramBanks: 1, l1Bytes: 0, simulator: false),
                        workerProcess: scenario == .staleWorker ? (loads == 1 ? 1 : 2) : nil)
    }

    nonisolated func generate(_ ids: [UInt32], _ params: GenerateParams) -> AsyncThrowingStream<TokenEvent, any Error> {
        AsyncThrowingStream { continuation in
            Task { await self.generate(continuation, promptCount: ids.count) }
        }
    }

    private func generate(_ continuation: AsyncThrowingStream<TokenEvent, any Error>.Continuation, promptCount: Int) async {
        if scenario == .staleWorker, index == 1, loads == 2 {
            await handler?(.released("late old release", workerProcess: 1))
            await handler?(.exited(0, workerProcess: 1))
            await barriers.signal("late-old-notices-delivered")
            await barriers.wait("release-current-process")
            let notice = EngineNotice.released("current process release", workerProcess: 2)
            await handler?(notice)
            continuation.finish(throwing: EngineModelReleased(notice))
            return
        }
        continuation.yield(.token(0))
        if scenario == .unconfirmedExit, index == 1 {
            await barriers.signal("broken-generation")
            await barriers.wait("fail-generation")
            continuation.finish(throwing: PlannedError.generation)
            return
        }
        if scenario == .replay, index == 1 {
            await barriers.signal("worker-error")
            await handler?(.released("released after error"))
            await handler?(.exited(0))
            await barriers.signal("error-engine-detached")
            await barriers.wait("deliver-error")
            continuation.finish(throwing: PlannedError.generation)
            return
        }
        continuation.yield(.done(DoneInfo(reason: .length, nPrompt: promptCount, nNew: 1,
                                          prefillS: 0, decodeS: 0, cpuS: 0)))
        continuation.finish()
        if scenario == .interruptedReload, index == 1 {
            await handler?(.released("before interrupted reloads"))
            await barriers.signal("initial-release-recorded")
        }
    }

    func forecast(_ params: ForecastParams) async throws -> ForecastResult { throw PlannedError.generation }

    func transcribe(_ params: TranscribeParams) async throws -> TranscriptResult {
        if index == 1, scenario == .unconfirmedAudioExit {
            await barriers.signal("audio-started")
            await barriers.wait("audio-exit-deadline")
            let exit = Task { await barriers.wait("allow-close") }
            throw AudioWorkerExitUnconfirmed(exit: exit, description: "planned worker exit deadline")
        }
        return TranscriptResult(segments: ["stub"], audioSeconds: 1, seconds: 0)
    }

    func unload() async throws {
        unloads += 1
        if index == 1, scenario == .unconfirmedExit {
            throw PlannedError.stopped
        } else if index == 1, scenario == .switchUnconfirmedExit {
            if unloads == 1 {
                await handler?(.released("release during model switch"))
                await barriers.signal("switch-release-deferred")
                await barriers.wait("fail-switch-unload")
            }
            throw PlannedError.stopped
        } else if index == 1, scenario == .staleWorker {
            await handler?(.released("expiry release", workerProcess: 1))
            await barriers.signal("expiry-release-deferred")
            throw PlannedError.stopped
        } else if index == 1, scenario == .failedExplicitUnload {
            if unloads == 1 {
                await handler?(.released("release during explicit unload"))
                await barriers.signal("explicit-release-deferred")
                await barriers.wait("fail-first-unload")
            } else {
                await barriers.signal("explicit-unload-retried")
                await barriers.wait("fail-second-unload")
            }
            throw PlannedError.stopped
        } else if index == 1, scenario == .failedLoad {
            await handler?(.exited(0))
            await barriers.signal("cleanup-detached")
            await barriers.wait("allow-cleanup")
        } else if index == 1, scenario == .expiryExit {
            await handler?(.exited(0))
            await barriers.signal("expiry-exit-deferred")
            throw PlannedError.stopped
        } else if index == 1, scenario == .unloadSuccess {
            await handler?(.released("during unload"))
            await handler?(.exited(0))
            await barriers.signal("unload-notices-deferred")
        }
    }

    func shutdown() async {
        if index == 1 {
            await barriers.signal("first-closing")
            if scenario == .failedLoad || scenario == .unconfirmedExit || scenario == .switchUnconfirmedExit
                || scenario == .unconfirmedAudioExit {
                await barriers.wait("allow-close")
            }
            await barriers.signal("first-closed")
        }
    }

    func forceShutdown() async -> Bool {
        if index == 1, scenario == .unconfirmedExit || scenario == .switchUnconfirmedExit { return false }
        await shutdown()
        return true
    }
}

private let model = SchedulerModel(ModelRef(exportDir: "/stub", name: "stub"), sizeBytes: 0)

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

private func submit(
    _ scheduler: Scheduler, keepAlive: KeepAlive = .seconds(-1), for target: SchedulerModel = model
) async -> (Int, String?, Int) {
    let request = SchedulerRequest(model: target, ids: [0], params: GenerateParams(maxNew: 1),
                                   numCtx: 128, keepAlive: keepAlive)
    let stream = await scheduler.submit(request)
    var tokens = 0
    var reloads = 0
    do {
        for try await event in stream {
            if case .engine(.token) = event { tokens += 1 }
            if case .reloading = event { reloads += 1 }
        }
        return (tokens, nil, reloads)
    } catch {
        return (tokens, String(describing: error), reloads)
    }
}

private func setup(_ scenario: Scenario) throws -> (Scheduler, Factory, Barriers) {
    let barriers = Barriers()
    let factory = Factory(scenario, barriers)
    let scheduler = try Scheduler(deviceIDs: [0], engineFactory: { _, _ in factory.make() })
    return (scheduler, factory, barriers)
}

private func checkDeferred() async throws {
    let (scheduler, factory, barriers) = try setup(.deferred)
    let work = Task { await submit(scheduler) }
    await barriers.wait("notices-deferred")
    let during = await scheduler.snapshot()
    require(during.loading.count == 1 && during.released.isEmpty, "notices were not deferred during load")
    await barriers.signal("allow-load")
    await barriers.wait("replacement-attached")
    await barriers.wait("first-closed")
    let after = await scheduler.snapshot()
    require(after.released.count == 1 && after.released[0].reason == "released before exit",
            "the first deferred notice's reason was lost")
    await barriers.signal("allow-replacement")
    let result = await work.value
    require(result.0 == 1 && result.1 == nil && factory.count.withLock { $0 } == 2,
            "the exited engine was not replaced after deferred notices")
    await scheduler.shutdown()
}

private func checkFailedLoad() async throws {
    let (scheduler, factory, barriers) = try setup(.failedLoad)
    let failed = Task { await submit(scheduler) }
    await barriers.wait("cleanup-detached")
    await barriers.wait("first-closing")
    await barriers.signal("allow-cleanup")
    let failedResult = await failed.value
    require(failedResult.1 != nil, "the planned load failure was not returned")
    let blocked = await submit(scheduler)
    require(blocked.1 != nil && factory.count.withLock { $0 } == 1,
            "the chip accepted work before its detached engine stopped")
    await barriers.signal("allow-close")
    await barriers.wait("first-closed")
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(12))
    while true {
        let result = await submit(scheduler)
        if result.1 == nil { require(result.0 == 1, "recovered request had no token"); break }
        guard clock.now < deadline else { fatalError("failed-load cleanup did not recover") }
        try await clock.sleep(for: .milliseconds(10))
    }
    require(factory.count.withLock { $0 } == 2, "failed-load recovery did not replace the engine")
    await scheduler.shutdown()
}

private func checkUnload(_ scenario: Scenario) async throws {
    let (scheduler, _, barriers) = try setup(scenario)
    let result = await submit(scheduler, keepAlive: scenario == .expiryExit ? .seconds(0.05) : .seconds(-1))
    require(result.1 == nil, "unload setup failed")
    if scenario == .unloadSuccess {
        try await scheduler.unload(model.reference.name)
        await barriers.wait("unload-notices-deferred")
        await barriers.wait("first-closed")
        let state = await scheduler.snapshot()
        require(state.models.isEmpty && state.released.isEmpty, "successful unload retained a notice")
    } else {
        await barriers.wait("expiry-exit-deferred")
        await barriers.wait("first-closed")
        let state = await scheduler.snapshot()
        require(state.models.isEmpty && state.released.count == 1
                && state.released[0].reason == "the worker exited with status 0",
                "failed expiry discarded the idle exit")
    }
    await scheduler.shutdown()
}

private func checkReplay() async throws {
    let (scheduler, factory, barriers) = try setup(.replay)
    let work = Task { await submit(scheduler) }
    await barriers.wait("worker-error")
    await barriers.wait("error-engine-detached")
    await barriers.wait("first-closed")
    let state = await scheduler.snapshot()
    require(state.released.count == 1, "release did not precede error delivery")
    await barriers.signal("deliver-error")
    let result = await work.value
    require(result.0 == 1 && result.1 != nil && factory.count.withLock { $0 } == 1,
            "a failed request with a token was replayed")
    await scheduler.shutdown()
}

private func checkInterruptedReloadLimit() async throws {
    let (scheduler, _, barriers) = try setup(.interruptedReload)
    let initial = await submit(scheduler)
    require(initial.1 == nil, "interrupted reload setup failed")
    await barriers.wait("initial-release-recorded")
    let result = await submit(scheduler)
    await barriers.wait("interrupted-reload-1")
    await barriers.wait("interrupted-reload-2")
    let thirdAttempt = await barriers.hasReached("interrupted-reload-3")
    let state = await scheduler.snapshot()
    require(result.1?.contains("reload limit of 2") == true && !thirdAttempt,
            "interrupted reloads were not limited to two")
    require(state.models.isEmpty && state.released.count == 1
            && state.released[0].reason == "before interrupted reloads",
            "interrupted reloads lost the original release record")
    await scheduler.shutdown()
}

private func checkStaleWorkerNotices() async throws {
    let (scheduler, factory, barriers) = try setup(.staleWorker)
    let initial = await submit(scheduler, keepAlive: .seconds(0.05))
    require(initial.1 == nil, "stale worker setup failed")
    await barriers.wait("expiry-release-deferred")

    let work = Task { await submit(scheduler) }
    await barriers.wait("reload-entered")
    await barriers.signal("deliver-old-exit")
    await barriers.wait("old-exit-deferred")
    let loading = await scheduler.snapshot()
    require(loading.loading.count == 1, "old exit was not deferred during the reload")
    await barriers.signal("allow-new-process")
    await barriers.wait("late-old-notices-delivered")
    let resident = await scheduler.snapshot()
    require(resident.models.count == 1 && resident.released.isEmpty && factory.count.withLock { $0 } == 1,
            "a stale release or exit affected the replacement worker")

    await barriers.signal("release-current-process")
    let result = await work.value
    let thirdLoad = await barriers.hasReached("stale-load-1-3")
    let fourthLoad = await barriers.hasReached("stale-load-1-4")
    let final = await scheduler.snapshot()
    require(result.0 == 1 && result.1 == nil && result.2 == 2 && thirdLoad && !fourthLoad,
            "the stale exit consumed a reload or the current release was ignored")
    require(final.models.count == 1 && final.released.isEmpty && factory.count.withLock { $0 } == 1,
            "the current worker did not remain resident after the second reload")
    await scheduler.shutdown()
}

private func checkFailedExplicitUnload() async throws {
    let (scheduler, factory, barriers) = try setup(.failedExplicitUnload)
    let initial = await submit(scheduler)
    require(initial.1 == nil, "explicit unload setup failed")
    let unload = Task {
        do { try await scheduler.unload(model.reference.name); return false }
        catch { return true }
    }
    await barriers.wait("explicit-release-deferred")
    let during = await scheduler.snapshot()
    require(during.models.count == 1 && during.released.isEmpty, "release was not deferred by explicit unload")
    await barriers.signal("fail-first-unload")
    await barriers.wait("explicit-unload-retried")
    await barriers.signal("fail-second-unload")
    let unloadFailed = await unload.value
    require(unloadFailed, "the planned explicit unload failure was not returned")
    let after = await scheduler.snapshot()
    require(after.models.isEmpty && after.released.isEmpty, "failed explicit unload retained a release record")
    let next = await submit(scheduler)
    require(next.0 == 1 && next.1 == nil && next.2 == 0 && factory.count.withLock { $0 } == 2,
            "the next request was treated as a reload after explicit unload")
    await scheduler.shutdown()
}

private func checkUnconfirmedExit() async throws {
    let (scheduler, factory, barriers) = try setup(.unconfirmedExit)
    let active = Task { await submit(scheduler) }
    await barriers.wait("broken-generation")
    let request = SchedulerRequest(model: model, ids: [0], params: GenerateParams(maxNew: 1), numCtx: 128)
    let queued = await scheduler.submit(request)
    var iterator = queued.makeAsyncIterator()
    let position = try await iterator.next()
    require(position == .queued(position: 1), "second request did not enter the FIFO")
    await barriers.signal("fail-generation")
    let unavailable = SchedulerError.workerExitUnconfirmed(0)
    do {
        _ = try await iterator.next()
        fatalError("queued request returned before worker exit without an error")
    } catch let error as SchedulerError {
        require(error == unavailable, "queued request failed with the wrong error")
    }
    let failure = await active.value
    require(failure.1 != nil, "broken generation did not finish")
    let blocked = await submit(scheduler)
    require(blocked.1 == unavailable.description && factory.count.withLock { $0 } == 1,
            "chip reused before forced exit was confirmed")
    try await scheduler.unload("unrelated")
    do {
        try await scheduler.unload(model.reference.name)
        fatalError("unload succeeded before the worker holding the model exited")
    } catch let error as SchedulerError {
        require(error == unavailable, "unload failed with the wrong error")
    }

    await barriers.signal("allow-close")
    await barriers.wait("first-closed")
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(12))
    while true {
        let result = await submit(scheduler)
        if result.1 == nil {
            require(result.0 == 1 && factory.count.withLock { $0 } == 2, "chip did not start a new worker")
            break
        }
        guard clock.now < deadline else { fatalError("chip remained unavailable after worker exit") }
        try await clock.sleep(for: .milliseconds(10))
    }
    await scheduler.shutdown()
}

private func checkUnconfirmedExitDuringSwitch() async throws {
    let (scheduler, factory, barriers) = try setup(.switchUnconfirmedExit)
    let initial = await submit(scheduler)
    require(initial.1 == nil, "model switch setup failed")
    let next = SchedulerModel(ModelRef(exportDir: "/other", name: "other"), sizeBytes: 0)
    let switching = Task { await submit(scheduler, for: next) }
    await barriers.wait("switch-release-deferred")
    let deleting = Task {
        await barriers.signal("switch-delete-started")
        try await scheduler.unload(next.reference.name)
    }
    await barriers.wait("switch-delete-started")
    await barriers.signal("fail-switch-unload")
    let failed = await switching.value
    require(failed.1 != nil && failed.0 == 0 && factory.count.withLock { $0 } == 1,
            "the next load was sent before the previous worker exited")
    try await deleting.value
    try await scheduler.unload(next.reference.name)
    do {
        try await scheduler.unload(model.reference.name)
        fatalError("unload succeeded before the previous worker exited")
    } catch let error as SchedulerError {
        require(error == .workerExitUnconfirmed(0), "unload of the previous model failed with the wrong error")
    }
    await barriers.signal("allow-close")
    await scheduler.shutdown()
}

private func checkUnconfirmedAudioExit() async throws {
    let (scheduler, factory, barriers) = try setup(.unconfirmedAudioExit)
    let retainedUntil = Mutex<Task<Void, Never>?>(nil)
    let audio = SchedulerAudioRequest(
        model: model.reference, keepAlive: .seconds(-1),
        resolve: { SchedulerAudioJob(model: model, installID: "first", operation: .transcribe(.init(audio: "/clip.wav"))) },
        isCurrent: { _, _ in true },
        retainFiles: { exit in retainedUntil.withLock { $0 = exit } }
    )
    let active = Task { try await scheduler.audio(audio) }
    await barriers.wait("audio-started")
    let queued = await scheduler.submit(SchedulerRequest(
        model: model, ids: [0], params: GenerateParams(maxNew: 1), numCtx: 128
    ))
    var iterator = queued.makeAsyncIterator()
    let position = try await iterator.next()
    require(position == .queued(position: 1), "generation did not queue behind audio")
    await barriers.signal("audio-exit-deadline")
    let unavailable = SchedulerError.workerExitUnconfirmed(0)
    do {
        _ = try await active.value
        fatalError("audio succeeded with a worker still using its files")
    } catch let error as SchedulerError {
        require(error == unavailable, "audio did not report that the chip is unavailable")
    }
    do {
        _ = try await iterator.next()
        fatalError("queued generation did not fail at the audio exit deadline")
    } catch let error as SchedulerError {
        require(error == unavailable, "queued generation failed with the wrong error")
    }
    guard let exit = retainedUntil.withLock({ $0 }) else { fatalError("audio files were not retained") }
    let blocked = await submit(scheduler)
    require(blocked.1 == unavailable.description && factory.count.withLock { $0 } == 1,
            "another worker started before the audio worker exited")
    await barriers.signal("allow-close")
    await exit.value
    await scheduler.shutdown()
}

@main
private enum ReleaseInterleavings {
    static func main() async throws {
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            fatalError("release interleavings timed out")
        }
        defer { watchdog.cancel() }
        try await checkDeferred()
        try await checkFailedLoad()
        try await checkUnload(.expiryExit)
        try await checkUnload(.unloadSuccess)
        try await checkReplay()
        try await checkInterruptedReloadLimit()
        try await checkStaleWorkerNotices()
        try await checkFailedExplicitUnload()
        try await checkUnconfirmedExit()
        try await checkUnconfirmedExitDuringSwitch()
        try await checkUnconfirmedAudioExit()
        print("Release interleaving checks passed.")
    }
}
