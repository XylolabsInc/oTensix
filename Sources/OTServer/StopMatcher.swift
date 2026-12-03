// SPDX-License-Identifier: Apache-2.0
import Foundation

struct StopMatcher {
    let stops: [String]
    private var pending = ""
    private(set) var didStop = false

    init(stops: [String]) {
        self.stops = stops
    }

    mutating func append(_ text: String) -> String {
        guard !didStop else { return "" }
        guard !stops.isEmpty else { return text }
        pending += text
        if let match = stops.compactMap({ pending.range(of: $0, options: .literal)?.lowerBound }).min() {
            let before = String(decoding: pending.utf8[..<match], as: UTF8.self)
            didStop = true
            pending = ""
            return before
        }

        // A stop can begin in one detokenized chunk and end in another.
        let bytes = pending.utf8
        var held = 0
        for stop in stops {
            let marker = stop.utf8
            var length = min(bytes.count, marker.count - 1)
            while length > held && !bytes.suffix(length).elementsEqual(marker.prefix(length)) {
                length -= 1
            }
            held = max(held, length)
        }
        let ready = String(decoding: bytes.dropLast(held), as: UTF8.self)
        pending = String(decoding: bytes.suffix(held), as: UTF8.self)
        return ready
    }

    mutating func finish() -> String {
        defer { pending = "" }
        return pending
    }
}
