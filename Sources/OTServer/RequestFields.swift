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
    case repeatPenalty = "repeat_penalty", bestOf = "best_of"
    case presencePenalty = "presence_penalty", frequencyPenalty = "frequency_penalty"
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
        var nonGreedyField: String?
        for key in fields.allKeys.sorted(by: { $0.rawValue < $1.rawValue }) where try fields.isSupplied(key) {
            let nonGreedy: Bool
            switch key {
            case .temperature:
                let value = try fields.decode(Double.self, forKey: key)
                guard value.isFinite && value >= 0 else {
                    throw APIError.badRequest("Field 'temperature' must be a nonnegative number.", param: "temperature")
                }
                nonGreedy = value > 0
            case .topP:
                nonGreedy = try fields.decode(Double.self, forKey: key) < 1
            case .topK, .bestOf:
                nonGreedy = try fields.decode(Int.self, forKey: key) > 1
            case .presencePenalty, .frequencyPenalty:
                nonGreedy = try fields.decode(Double.self, forKey: key) != 0
            case .repeatPenalty:
                nonGreedy = try fields.decode(Double.self, forKey: key) != 1
            case .minP:
                nonGreedy = try fields.decode(Double.self, forKey: key) > 0
            case .seed:
                _ = try fields.decode(Int.self, forKey: key)
                nonGreedy = false
            }
            if nonGreedy && nonGreedyField == nil { nonGreedyField = key.rawValue }
        }
        return nonGreedyField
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
