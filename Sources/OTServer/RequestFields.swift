// SPDX-License-Identifier: Apache-2.0
import Foundation
import Logging

extension CodingUserInfoKey {
    static let requestLogger = CodingUserInfoKey(rawValue: "otensix.requestLogger")!
}

private struct RequestKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private enum SamplingControl: String, CodingKey {
    case temperature, topP = "top_p", topK = "top_k", minP = "min_p", seed
    case repeatPenalty = "repeat_penalty", repeatLastN = "repeat_last_n", bestOf = "best_of"
    case presencePenalty = "presence_penalty", frequencyPenalty = "frequency_penalty"
    case typicalP = "typical_p", tfsZ = "tfs_z", penalizeNewline = "penalize_newline"
    case mirostat, mirostatEta = "mirostat_eta", mirostatTau = "mirostat_tau"
}

extension Decoder {
    func requestFields<Key: CodingKey>(
        _ type: Key.Type, allowsSampling: Bool = false
    ) throws -> KeyedDecodingContainer<Key> {
        if let logger = userInfo[.requestLogger] as? Logger, logger.logLevel <= .debug {
            let fields = try container(keyedBy: RequestKey.self)
            for key in fields.allKeys {
                let name = key.stringValue
                if Key(stringValue: name) != nil || (allowsSampling && SamplingControl(rawValue: name) != nil) {
                    continue
                }
                if try fields.isSupplied(key) {
                    let path = (codingPath.map(\.stringValue) + [name]).joined(separator: ".")
                    logger.debug("Ignoring unknown request field '\(path)'.")
                }
            }
        }
        return try container(keyedBy: type)
    }

    func nonGreedySamplingField() throws -> String? {
        let fields = try container(keyedBy: SamplingControl.self)
        var controls: [(key: SamplingControl, active: Bool)] = []
        for key in fields.allKeys.sorted(by: { $0.rawValue < $1.rawValue }) where try !fields.decodeNil(forKey: key) {
            let nonGreedy: Bool
            switch key {
            case .temperature:
                nonGreedy = try fields.number(key, range: "a nonnegative number") { $0 >= 0 } > 0
            case .topP, .typicalP, .tfsZ:
                nonGreedy = try fields.number(key, range: "greater than 0 and at most 1") { $0 > 0 && $0 <= 1 } < 1
            case .topK:
                nonGreedy = try fields.integer(key, range: "a nonnegative integer") { $0 >= 0 } > 1
            case .bestOf:
                nonGreedy = try fields.integer(key, range: "an integer between 1 and 20") { (1...20).contains($0) } > 1
            case .presencePenalty, .frequencyPenalty:
                nonGreedy = try fields.number(key, range: "between -2 and 2") { (-2...2).contains($0) } != 0
            case .repeatPenalty:
                nonGreedy = try fields.number(key, range: "a positive number") { $0 > 0 } != 1
            case .repeatLastN:
                nonGreedy = try fields.integer(key, range: "an integer of at least -1") { $0 >= -1 } != 0
            case .minP:
                nonGreedy = try fields.number(key, range: "between 0 and 1") { (0...1).contains($0) } > 0
            case .mirostat:
                nonGreedy = try fields.integer(key, range: "0, 1, or 2") { (0...2).contains($0) } != 0
            case .mirostatEta, .mirostatTau:
                nonGreedy = try fields.number(key, range: "a nonnegative number") { $0 >= 0 } != 0
            case .penalizeNewline:
                nonGreedy = try fields.boolean(key)
            case .seed:
                _ = try fields.integer(key, range: "an integer") { _ in true }
                nonGreedy = false
            }
            controls.append((key, nonGreedy))
        }
        let repeatPenalty = controls.contains { $0.key == .repeatPenalty && $0.active }
        let mirostat = controls.contains { $0.key == .mirostat && $0.active }
        return controls.first { control in
            guard control.active else { return false }
            switch control.key {
            case .repeatLastN: return repeatPenalty
            case .mirostatEta, .mirostatTau: return mirostat
            default: return true
            }
        }?.key.rawValue
    }
}

private extension KeyedDecodingContainer where Key == SamplingControl {
    func number(_ key: Key, range: String, valid: (Double) -> Bool) throws -> Double {
        guard let value = try? decode(Double.self, forKey: key), value.isFinite, valid(value) else {
            throw APIError.badRequest("Field '\(key.rawValue)' must be \(range).", param: key.rawValue)
        }
        return value
    }

    func integer(_ key: Key, range: String, valid: (Int) -> Bool) throws -> Int {
        guard let value = try? decode(Int.self, forKey: key), valid(value) else {
            throw APIError.badRequest("Field '\(key.rawValue)' must be \(range).", param: key.rawValue)
        }
        return value
    }

    func boolean(_ key: Key) throws -> Bool {
        guard let value = try? decode(Bool.self, forKey: key) else {
            throw APIError.badRequest("Field '\(key.rawValue)' must be a boolean.", param: key.rawValue)
        }
        return value
    }
}

extension KeyedDecodingContainer {
    func isSupplied(_ key: Key, includingFalse: Bool = false) throws -> Bool {
        guard contains(key), try !decodeNil(forKey: key) else { return false }
        if !includingFalse, (try? decode(Bool.self, forKey: key)) == false { return false }
        return (try? nestedUnkeyedContainer(forKey: key).isAtEnd) != true
    }

    func decodeRequestValue<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value? {
        // A supported Boolean flag can explicitly override a true default, such as stream.
        guard try isSupplied(key, includingFalse: type == Bool.self) else { return nil }
        return try decode(type, forKey: key)
    }

    func requireRequestValue<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value {
        guard let value = try decodeRequestValue(type, forKey: key) else {
            throw APIError.badRequest("Missing field '\(key.stringValue)'.", param: key.stringValue)
        }
        return value
    }

    func reject(_ fields: [Key]) throws {
        for field in fields where try isSupplied(field) {
            throw APIError.unsupported(field.stringValue)
        }
    }
}
