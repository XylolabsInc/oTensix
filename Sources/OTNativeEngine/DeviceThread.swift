// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Dispatch
import Foundation
import Synchronization

final class DeviceThread: Sendable {
    private final class WorkQueue: @unchecked Sendable {
        typealias Job = @Sendable () -> Void

        // The condition lock protects the jobs and the stop flag.
        private let condition = NSCondition()
        private var jobs: [Job] = []
        private var stopping = false

        func submit(_ job: @escaping Job) {
            condition.lock()
            jobs.append(job)
            condition.signal()
            condition.unlock()
        }

        func stop() {
            condition.lock()
            stopping = true
            condition.signal()
            condition.unlock()
        }

        func next() -> Job? {
            condition.lock()
            defer { condition.unlock() }
            while jobs.isEmpty && !stopping {
                condition.wait()
            }
            return jobs.isEmpty ? nil : jobs.removeFirst()
        }
    }

    private final class Completion<Value: Sendable>: Sendable {
        let result = Mutex<Result<Value, any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
    }

    private let queue = WorkQueue()

    init() {
        let thread = Thread { [queue] in
            while let job = queue.next() {
                job()
            }
        }
        thread.name = "oTensix device"
        thread.start()
    }

    deinit {
        queue.stop()
    }

    func call<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) throws -> Value {
        let completion = Completion<Value>()
        queue.submit {
            let result = Result(catching: body)
            completion.result.withLock { $0 = result }
            completion.done.signal()
        }
        completion.done.wait()
        return try completion.result.withLock { $0! }.get()
    }
}
