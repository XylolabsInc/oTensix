// SPDX-License-Identifier: Apache-2.0

private struct RequestKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private enum SamplingControl: String, CodingKey {
    case topP = "top_p", topK = "top_k", minP = "min_p", seed
    case repeatPenalty = "repeat_penalty", repeatLastN = "repeat_last_n"
    case presencePenalty = "presence_penalty", frequencyPenalty = "frequency_penalty"
    case typicalP = "typical_p", tfsZ = "tfs_z", bestOf = "best_of"
    case mirostat, mirostatTau = "mirostat_tau", mirostatEta = "mirostat_eta"
}

extension Decoder {
    func requestFields<Key: CodingKey>(
        _ type: Key.Type, allowsSampling: Bool = false
    ) throws -> KeyedDecodingContainer<Key> {
        let keys = try container(keyedBy: RequestKey.self).allKeys.map(\.stringValue)
        let unknown = keys.sorted().first { key in
            Key(stringValue: key) == nil && !(allowsSampling && SamplingControl(rawValue: key) != nil)
        }
        if let unknown {
            throw APIError.badRequest("Unknown field '\(unknown)'.", param: unknown)
        }
        return try container(keyedBy: type)
    }

    func samplingControl() throws -> String? {
        try container(keyedBy: SamplingControl.self).allKeys.map(\.stringValue).min()
    }
}

extension KeyedDecodingContainer {
    func reject(_ fields: [Key]) throws {
        for field in fields where contains(field) {
            throw APIError.unsupported(field.stringValue)
        }
    }
}
