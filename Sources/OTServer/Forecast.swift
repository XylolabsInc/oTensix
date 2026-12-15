// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import Hummingbird
import OTEngine
import OTScheduler
import OTStore

private let forecastRequestLimit = 16 * 1024 * 1024

private struct DynamicKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private struct FiniteNumber: Decodable {
    let value: Double

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if (try? container.decode(Bool.self)) != nil {
            throw APIError.badRequest("Field 'series' must contain finite numbers or null.", param: "series")
        }
        let number: Double
        do {
            number = try container.decode(Double.self)
        } catch {
            throw APIError.badRequest("Field 'series' must contain finite numbers or null.", param: "series")
        }
        guard number.isFinite, abs(number) <= ForecastLimits.maxFP32 else {
            throw APIError.badRequest("Field 'series' must contain finite FP32 numbers or null.", param: "series")
        }
        value = number
    }
}

private struct ForecastSeries: Decodable, Sendable {
    let ids: [String]
    let values: [[Double?]]

    init(from decoder: any Decoder) throws {
        let entries: [(String, [Double?])]
        if var outer = try? decoder.unkeyedContainer() {
            var rows: [(String, [Double?])] = []
            var index = 0
            while !outer.isAtEnd {
                guard index < ForecastLimits.maxSeries else {
                    throw APIError.badRequest(
                        "Field 'series' accepts at most \(ForecastLimits.maxSeries) series.",
                        param: "series"
                    )
                }
                let row: [FiniteNumber?]
                do {
                    row = try outer.decode([FiniteNumber?].self)
                } catch let error as APIError {
                    throw error
                } catch {
                    throw APIError.badRequest(
                        "Field 'series' must be an array of arrays of finite numbers or null, or an object mapping series IDs to arrays.",
                        param: "series"
                    )
                }
                rows.append((String(index), row.map { $0?.value }))
                index += 1
            }
            entries = rows
        } else if let object = try? decoder.container(keyedBy: DynamicKey.self) {
            let keys = object.allKeys.sorted { $0.stringValue < $1.stringValue }
            guard keys.count <= ForecastLimits.maxSeries else {
                throw APIError.badRequest(
                    "Field 'series' accepts at most \(ForecastLimits.maxSeries) series.",
                    param: "series"
                )
            }
            var rows: [(String, [Double?])] = []
            rows.reserveCapacity(keys.count)
            for key in keys {
                guard !key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw APIError.badRequest("Field 'series' cannot contain an empty series ID.", param: "series")
                }
                let row: [FiniteNumber?]
                do {
                    row = try object.decode([FiniteNumber?].self, forKey: key)
                } catch let error as APIError {
                    throw error
                } catch {
                    throw APIError.badRequest(
                        "Field 'series' must map series IDs to arrays of finite numbers or null.",
                        param: "series"
                    )
                }
                rows.append((key.stringValue, row.map { $0?.value }))
            }
            entries = rows
        } else {
            throw APIError.badRequest(
                "Field 'series' must be an array of arrays or an object mapping series IDs to arrays.",
                param: "series"
            )
        }
        guard !entries.isEmpty else {
            throw APIError.badRequest(
                "Field 'series' must contain between 1 and \(ForecastLimits.maxSeries) series.",
                param: "series"
            )
        }
        for (_, row) in entries {
            guard (1...ForecastLimits.maxSeriesLength).contains(row.count) else {
                throw APIError.badRequest(
                    "Each series in 'series' must contain between 1 and \(ForecastLimits.maxSeriesLength) values.",
                    param: "series"
                )
            }
            guard row.contains(where: { $0 != nil }) else {
                throw APIError.badRequest(
                    "Each series in 'series' must contain at least one non-null value.",
                    param: "series"
                )
            }
        }
        ids = entries.map(\.0)
        values = entries.map(\.1)
    }
}

private struct ForecastBody: Decodable, Sendable {
    let model: String
    let horizon: Int
    let series: ForecastSeries
    let keepAlive: KeepAlive?

    enum CodingKeys: String, CodingKey {
        case model, horizon, series
        case keepAlive = "keep_alive"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.requestFields(CodingKeys.self)

        guard fields.contains(.model), try !fields.decodeNil(forKey: .model) else {
            throw APIError.badRequest("Missing field 'model'.", param: "model")
        }
        let model: String
        do {
            model = try fields.decode(String.self, forKey: .model)
        } catch {
            throw APIError.badRequest("Field 'model' must be a string.", param: "model")
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badRequest("Field 'model' must name a model.", param: "model")
        }

        guard fields.contains(.horizon), try !fields.decodeNil(forKey: .horizon) else {
            throw APIError.badRequest("Missing field 'horizon'.", param: "horizon")
        }
        let horizonError = APIError.badRequest(
            "Field 'horizon' must be an integer between 1 and \(ForecastLimits.maxHorizon).",
            param: "horizon"
        )
        if (try? fields.decode(Bool.self, forKey: .horizon)) != nil {
            throw horizonError
        }
        let horizon: Int
        do {
            horizon = try fields.decode(Int.self, forKey: .horizon)
        } catch {
            throw horizonError
        }
        guard (1...ForecastLimits.maxHorizon).contains(horizon) else {
            throw horizonError
        }

        guard fields.contains(.series), try !fields.decodeNil(forKey: .series) else {
            throw APIError.badRequest("Missing field 'series'.", param: "series")
        }
        let series = try fields.decode(ForecastSeries.self, forKey: .series)

        let keepAlive: KeepAlive?
        if fields.contains(.keepAlive), try !fields.decodeNil(forKey: .keepAlive) {
            if (try? fields.decode(Bool.self, forKey: .keepAlive)) != nil {
                throw APIError.badRequest("Invalid field 'keep_alive'.", param: "keep_alive")
            }
            do {
                keepAlive = try fields.decode(KeepAlive.self, forKey: .keepAlive)
            } catch let error as APIError {
                throw error
            } catch let error as SchedulerError {
                throw error
            } catch {
                throw APIError.badRequest("Invalid field 'keep_alive'.", param: "keep_alive")
            }
        } else {
            keepAlive = nil
        }

        self.model = model
        self.horizon = horizon
        self.series = series
        self.keepAlive = keepAlive
    }
}

private struct OrderedQuantiles: Encodable {
    let levels: [String]
    let values: [[Double]]

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        for (level, row) in zip(levels, values) {
            try container.encode(row, forKey: DynamicKey(stringValue: level))
        }
    }
}

private struct ForecastResponse: Encodable {
    struct Entry: Encodable {
        let seriesId: String
        let quantiles: OrderedQuantiles
        let mean: [Double]

        enum CodingKeys: String, CodingKey {
            case seriesId = "series_id"
            case quantiles
            case mean
        }
    }

    let model: String
    let levels: [Double]
    let forecasts: [Entry]
    let totalDuration: Int64
}

private func seriesHasNonFiniteToken(in data: Data) -> Bool {
    let bytes = Array(data)
    var index = 0

    func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0a, 0x0d: index += 1
            default: return
            }
        }
    }

    func readString() -> String? {
        guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
        index += 1
        let start = index
        var hasEscape = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\\") {
                hasEscape = true
                index += 2
                continue
            }
            if byte == UInt8(ascii: "\"") {
                let end = index
                index += 1
                if hasEscape { return "" }
                return String(decoding: bytes[start..<end], as: UTF8.self)
            }
            index += 1
        }
        return nil
    }

    func skipValue() -> Bool {
        skipWhitespace()
        guard index < bytes.count else { return false }
        switch bytes[index] {
        case UInt8(ascii: "\""):
            return readString() != nil
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    guard readString() != nil else { return false }
                    continue
                }
                if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                    depth += 1
                } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                    depth -= 1
                    if depth == 0 {
                        index += 1
                        return true
                    }
                }
                index += 1
            }
            return false
        default:
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"),
                     0x20, 0x09, 0x0a, 0x0d:
                    return true
                default:
                    index += 1
                }
            }
            return true
        }
    }

    func isTokenChar(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
    }

    func scanSeriesValue() -> Bool {
        skipWhitespace()
        guard index < bytes.count else { return false }
        let isComposite = bytes[index] == UInt8(ascii: "[") || bytes[index] == UInt8(ascii: "{")
        var depth = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                guard readString() != nil else { return false }
                continue
            }
            if byte == UInt8(ascii: "[") || byte == UInt8(ascii: "{") {
                depth += 1
                index += 1
                continue
            }
            if byte == UInt8(ascii: "]") || byte == UInt8(ascii: "}") {
                if !isComposite { return false }
                depth -= 1
                index += 1
                if depth == 0 { return false }
                continue
            }
            if !isComposite && byte == UInt8(ascii: ",") {
                return false
            }
            if isTokenChar(byte) {
                let start = index
                while index < bytes.count, isTokenChar(bytes[index]) {
                    index += 1
                }
                var token = String(decoding: bytes[start..<index], as: UTF8.self)
                if token.hasPrefix("+") || token.hasPrefix("-") {
                    token.removeFirst()
                }
                let lower = token.lowercased()
                if lower == "infinity" || lower == "inf" || lower == "nan" {
                    return true
                }
                continue
            }
            index += 1
        }
        return false
    }

    skipWhitespace()
    guard index < bytes.count, bytes[index] == UInt8(ascii: "{") else { return false }
    index += 1
    while index < bytes.count {
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") { return false }
        guard let key = readString() else { return false }
        skipWhitespace()
        guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return false }
        index += 1
        if key == "series" {
            return scanSeriesValue()
        }
        guard skipValue() else { return false }
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: ",") {
            index += 1
            continue
        }
        return false
    }
    return false
}

extension Server {
    func forecast(_ request: Request, context: ServerContext) async throws -> Response {
        let buffer = try await request.body.collect(upTo: forecastRequestLimit)
        let body: ForecastBody
        do {
            body = try decodeJSON(ForecastBody.self, from: buffer, logger: context.logger)
        } catch let error as APIError where error.status == .badRequest && error.param == nil {
            if seriesHasNonFiniteToken(in: Data(buffer.readableBytesView)) {
                throw APIError.badRequest(
                    "Field 'series' must contain finite FP32 numbers or null.",
                    param: "series"
                )
            }
            throw error
        }
        return try await context.whileConnected {
            let clock = ContinuousClock()
            let start = clock.now
            let model = try await store.model(body.model)
            guard model.isChronos3 else {
                throw APIError.badRequest("Field 'model' must name a Chronos-3 model.", param: "model")
            }
            try Task.checkCancellation()
            let reference = ModelRef(exportDir: model.directory.path, name: model.name)
            let scheduled = SchedulerForecastRequest(
                model: SchedulerModel(reference, sizeBytes: UInt64(model.size)),
                params: ForecastParams(series: body.series.values, horizon: body.horizon),
                keepAlive: body.keepAlive ?? defaultKeepAlive
            )
            let result = try await scheduler.forecast(scheduled)
            try Task.checkCancellation()
            guard result.quantiles.count == body.series.ids.count,
                  result.mean.count == body.series.ids.count else {
                throw APIError(status: .internalServerError, message: "Engine returned unexpected forecast count.")
            }
            let levelKeys = result.levels.map(formatQuantileLevel)
            let entries = body.series.ids.indices.map { index in
                ForecastResponse.Entry(
                    seriesId: body.series.ids[index],
                    quantiles: OrderedQuantiles(levels: levelKeys, values: result.quantiles[index]),
                    mean: result.mean[index]
                )
            }
            return try jsonResponse(ForecastResponse(
                model: body.model,
                levels: result.levels,
                forecasts: entries,
                totalDuration: nanoseconds(start.duration(to: clock.now))
            ))
        }
    }
}
