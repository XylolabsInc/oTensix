// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation
import OTEngine
import OTStore

enum ForecastCSV {
    struct Input: Sendable {
        let ids: [String]
        let series: [[Double?]]
    }

    static func read(at path: String) throws -> Input {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw RunError("\(path): \(error.localizedDescription)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw RunError("\(path): input is not valid UTF-8")
        }
        let rows = try parseRows(text, path: path)
        guard let first = rows.first, first.fields == ["value"] || first.fields == ["series_id", "value"] else {
            throw RunError("\(path): expected value or series_id,value CSV header")
        }
        let hasSeriesID = first.fields.count == 2
        var ids: [String] = []
        var indices: [String: Int] = [:]
        var series: [[Double?]] = []
        for row in rows.dropFirst() {
            if row.fields.count != first.fields.count
                || (hasSeriesID && row.fields[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                throw RunError("\(path):\(row.line): invalid series row")
            }
            let field = row.fields[row.fields.count - 1].trimmingCharacters(in: .whitespacesAndNewlines)
            let value: Double?
            if field == "NaN" {
                value = nil
            } else {
                guard isDecimalLiteral(field), let number = Double(field),
                      number.isFinite, abs(number) <= ForecastLimits.maxFP32 else {
                    throw RunError("\(path):\(row.line): expected a finite FP32 decimal or NaN")
                }
                value = number
            }
            let key = hasSeriesID ? row.fields[0] : "0"
            let index: Int
            if let existing = indices[key] {
                index = existing
            } else {
                guard ids.count < ForecastLimits.maxSeries else {
                    throw RunError("\(path):\(row.line): exceeds maximum of \(ForecastLimits.maxSeries) series")
                }
                index = ids.count
                indices[key] = index
                ids.append(key)
                series.append([])
            }
            guard series[index].count < ForecastLimits.maxSeriesLength else {
                throw RunError("\(path):\(row.line): series '\(escapeControls(key))' exceeds \(ForecastLimits.maxSeriesLength) values")
            }
            series[index].append(value)
        }
        guard !ids.isEmpty else {
            throw RunError("\(path): no series values")
        }
        for (id, values) in zip(ids, series) {
            guard values.contains(where: { $0 != nil }) else {
                throw RunError("\(path): series '\(escapeControls(id))' has no non-NaN values")
            }
        }
        return Input(ids: ids, series: series)
    }

    static func format(seriesIDs: [String], result: ForecastResult) -> String {
        var lines: [String] = []
        let header = ["series_id", "step"] + result.levels.map { "q" + formatQuantileLevel($0) } + ["mean"]
        lines.append(header.joined(separator: ","))
        for (seriesIndex, seriesID) in seriesIDs.enumerated() {
            let escapedID = escapeField(seriesID)
            let seriesQuantiles = result.quantiles[seriesIndex]
            let seriesMean = result.mean[seriesIndex]
            for step in 0..<seriesMean.count {
                var columns: [String] = []
                columns.reserveCapacity(result.levels.count + 3)
                columns.append(escapedID)
                columns.append(String(step + 1))
                for levelIndex in 0..<result.levels.count {
                    columns.append(formatPythonFloat(seriesQuantiles[levelIndex][step]))
                }
                columns.append(formatPythonFloat(seriesMean[step]))
                lines.append(columns.joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private struct Row {
        let line: Int
        let fields: [String]
    }

    private enum State {
        case startRecord, startField, inField, inQuotedField, quoteInQuotedField
    }

    private static func parseRows(_ text: String, path: String) throws -> [Row] {
        let scalars = Array(text.unicodeScalars)
        var rows: [Row] = []
        var fields: [String] = []
        var field = String.UnicodeScalarView()
        var state = State.startRecord
        var line = 1
        var index = 0

        func finishField() {
            fields.append(String(field))
            field.removeAll(keepingCapacity: true)
        }

        func finishRow() {
            rows.append(Row(line: line, fields: fields))
            fields.removeAll(keepingCapacity: true)
        }

        while index < scalars.count {
            let scalar = scalars[index]
            switch state {
            case .startRecord:
                if scalar == "\r" || scalar == "\n" {
                    if scalar == "\r", index + 1 < scalars.count, scalars[index + 1] == "\n" {
                        index += 1
                    }
                    finishRow()
                    line += 1
                    index += 1
                } else {
                    state = .startField
                }
            case .startField:
                if scalar == "," {
                    finishField()
                    index += 1
                } else if scalar == "\r" || scalar == "\n" {
                    if scalar == "\r", index + 1 < scalars.count, scalars[index + 1] == "\n" {
                        index += 1
                    }
                    finishField()
                    finishRow()
                    line += 1
                    state = .startRecord
                    index += 1
                } else if scalar == "\"" {
                    state = .inQuotedField
                    index += 1
                } else {
                    field.append(scalar)
                    state = .inField
                    index += 1
                }
            case .inField:
                if scalar == "," {
                    finishField()
                    state = .startField
                    index += 1
                } else if scalar == "\r" || scalar == "\n" {
                    if scalar == "\r", index + 1 < scalars.count, scalars[index + 1] == "\n" {
                        index += 1
                    }
                    finishField()
                    finishRow()
                    line += 1
                    state = .startRecord
                    index += 1
                } else {
                    field.append(scalar)
                    index += 1
                }
            case .inQuotedField:
                if scalar == "\"" {
                    state = .quoteInQuotedField
                    index += 1
                } else {
                    if scalar == "\r" {
                        if index + 1 < scalars.count, scalars[index + 1] == "\n" {
                            field.append(scalar)
                            index += 1
                            field.append(scalars[index])
                        } else {
                            field.append(scalar)
                        }
                        line += 1
                    } else {
                        if scalar == "\n" { line += 1 }
                        field.append(scalar)
                    }
                    index += 1
                }
            case .quoteInQuotedField:
                if scalar == "\"" {
                    field.append("\"")
                    state = .inQuotedField
                    index += 1
                } else if scalar == "," {
                    finishField()
                    state = .startField
                    index += 1
                } else if scalar == "\r" || scalar == "\n" {
                    if scalar == "\r", index + 1 < scalars.count, scalars[index + 1] == "\n" {
                        index += 1
                    }
                    finishField()
                    finishRow()
                    line += 1
                    state = .startRecord
                    index += 1
                } else {
                    throw RunError("\(path):\(line): ',' expected after '\"'")
                }
            }
        }

        switch state {
        case .startRecord:
            break
        case .startField, .inField, .quoteInQuotedField:
            finishField()
            finishRow()
        case .inQuotedField:
            throw RunError("\(path):\(line): unexpected end of data")
        }
        return rows
    }

    private static func isDecimalLiteral(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var index = 0
        guard index < bytes.count else { return false }
        if bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
            index += 1
        }
        var intDigits = 0
        while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
            intDigits += 1
            index += 1
        }
        var fracDigits = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                fracDigits += 1
                index += 1
            }
        }
        guard intDigits > 0 || fracDigits > 0 else { return false }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                index += 1
            }
            var expDigits = 0
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                expDigits += 1
                index += 1
            }
            guard expDigits > 0 else { return false }
        }
        return index == bytes.count
    }

    private static func escapeField(_ value: String) -> String {
        let needsQuotes = value.unicodeScalars.contains {
            $0 == "," || $0 == "\"" || $0 == "\r" || $0 == "\n"
        }
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Match Python 3's `str(float)` formatting (fixed for 1e-4 <= |x| < 1e16, scientific otherwise).
    private static func formatPythonFloat(_ value: Double) -> String {
        guard value != 0 else {
            return value.sign == .minus ? "-0.0" : "0.0"
        }
        let sign = value < 0 ? "-" : ""
        let raw = String(abs(value))
        let parts = raw.split(maxSplits: 1, whereSeparator: { $0 == "e" || $0 == "E" })
        let mantissa = parts[0]
        let explicitExp = parts.count == 2 ? (Int(parts[1]) ?? 0) : 0
        let dot = mantissa.firstIndex(of: ".")
        let intLen = dot.map { mantissa.distance(from: mantissa.startIndex, to: $0) } ?? mantissa.count
        let digits = mantissa.filter { $0 != "." }
        let trimmedLeading = digits.drop(while: { $0 == "0" })
        let leadingZeros = digits.count - trimmedLeading.count
        var sig = String(trimmedLeading)
        while sig.last == "0" { sig.removeLast() }
        let exp = explicitExp + intLen - leadingZeros - 1

        if exp < -4 || exp >= 16 {
            let first = sig.prefix(1)
            let rest = sig.dropFirst()
            let body = rest.isEmpty ? String(first) : "\(first).\(rest)"
            let expSign = exp >= 0 ? "+" : "-"
            let absExp = abs(exp)
            let expText = absExp < 10 ? "0\(absExp)" : "\(absExp)"
            return "\(sign)\(body)e\(expSign)\(expText)"
        }
        if exp < 0 {
            return "\(sign)0.\(String(repeating: "0", count: -exp - 1))\(sig)"
        }
        let intCount = exp + 1
        if intCount >= sig.count {
            return "\(sign)\(sig)\(String(repeating: "0", count: intCount - sig.count)).0"
        }
        let split = sig.index(sig.startIndex, offsetBy: intCount)
        return "\(sign)\(sig[..<split]).\(sig[split...])"
    }
}
