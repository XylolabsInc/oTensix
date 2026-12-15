// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

@main
struct WorkerInputChecks {
    static func main() async {
        let input = WorkerInput()
        var reader = input.stream.makeAsyncIterator()
        guard let first = input.enqueue([1]), let buffered = input.enqueue([2]),
              let writing = await reader.next(), let unsent = await reader.next() else {
            fatalError("Expected both commands in the writer queue")
        }
        precondition(input.beginWriting(writing))
        // The reader has detected a fatal frame. The engine has yet to see the error.
        input.abort()
        precondition(input.enqueue([3]) == nil, "A dispatch was accepted after the fatal error")
        precondition(!input.beginWriting(unsent), "A queued dispatch reached the writer after the fatal error")
        precondition(first.mayHaveReachedWorker && !buffered.mayHaveReachedWorker, "The discarded command is safe to retry")

        let graceful = WorkerInput()
        var draining = graceful.stream.makeAsyncIterator()
        graceful.enqueue([4])
        graceful.finish()
        guard let exit = await draining.next() else { fatalError("Expected the graceful exit command") }
        precondition(graceful.beginWriting(exit), "Graceful close must send its buffered command")
    }
}
