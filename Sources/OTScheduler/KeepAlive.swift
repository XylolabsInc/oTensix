// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine

public enum KeepAlive: Sendable, Equatable, ExpressibleByStringLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, Codable
{
    case duration(String)
    case seconds(Double)

    public static let defaultValue: KeepAlive = .seconds(300)

    package static func resolveDefault(config: OtensixConfigFile, environment: [String: String]) throws -> KeepAlive {
        try config.resolveSetting(
            .keepAlive, environment: environment, defaultValue: defaultValue,
            expected: "a number of seconds or a duration such as 15m, with a finite value below 9e9 seconds "
                + "(0 to unload, negative to keep loaded)"
        ) { value in
            let keepAlive: KeepAlive
            switch value {
            case .number(let seconds): keepAlive = .seconds(seconds)
            case .string(let duration): keepAlive = .duration(duration)
            }
            guard (try? keepAlive.parse()) != nil else { return nil }
            return keepAlive
        }
    }

    public init(stringLiteral value: String) { self = .duration(value) }
    public init(integerLiteral value: Int) { self = .seconds(Double(value)) }
    public init(floatLiteral value: Double) { self = .seconds(value) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            self = .duration(value)
            _ = try parse()
        } else {
            self = .seconds(try container.decode(Double.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .duration(let value): try container.encode(value)
        case .seconds(let value): try container.encode(value)
        }
    }

    func parse() throws -> Lifetime {
        let value: String
        let seconds: Double?
        switch self {
        case .seconds(let number):
            value = String(number)
            seconds = number
        case .duration(let string):
            value = string
            seconds = Self.durationSeconds(string)
        }
        guard let seconds, seconds.isFinite else { throw SchedulerError.invalidKeepAlive(value) }
        if seconds < 0 { return .forever }
        // The limit also keeps clock deadlines inside a signed nanosecond range.
        guard seconds < 9_000_000_000 else { throw SchedulerError.invalidKeepAlive(value) }
        return .seconds(seconds)
    }

    private static func durationSeconds(_ value: String) -> Double? {
        var text = value[...]
        var sign = 1.0
        if text.first == "-" || text.first == "+" {
            if text.first == "-" { sign = -1 }
            text.removeFirst()
        }
        if text == "0" { return 0 }
        guard !text.isEmpty else { return nil }
        var total = 0.0
        while !text.isEmpty {
            let start = text.startIndex
            var digits = false
            var dot = false
            while let character = text.first {
                if character >= "0" && character <= "9" {
                    digits = true
                } else if character == "." && !dot {
                    dot = true
                } else {
                    break
                }
                text.removeFirst()
            }
            guard digits, let number = Double(value[start..<text.startIndex]) else { return nil }
            let units: [(String, Double)] = [
                ("ns", 1e-9), ("us", 1e-6), ("µs", 1e-6), ("μs", 1e-6),
                ("ms", 1e-3), ("s", 1), ("m", 60), ("h", 3600),
            ]
            guard let (unit, multiplier) = units.first(where: { text.hasPrefix($0.0) }) else { return nil }
            text.removeFirst(unit.count)
            total += number * multiplier
        }
        return sign * total
    }
}

enum Lifetime: Sendable {
    case forever
    case seconds(Double)
}
