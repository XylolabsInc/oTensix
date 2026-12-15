// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Foundation

enum StopConfiguration {
    private struct IDs: Decodable {
        let values: Set<UInt32>

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let id = try? container.decode(UInt32.self) {
                values = [id]
            } else {
                values = Set(try container.decode([UInt32].self))
            }
        }
    }

    private struct TextConfig: Decodable {
        let eosTokenID: IDs?

        enum CodingKeys: String, CodingKey {
            case eosTokenID = "eos_token_id"
        }
    }

    private struct ModelConfig: Decodable {
        let eosTokenID: IDs?
        let textConfig: TextConfig?

        enum CodingKeys: String, CodingKey {
            case eosTokenID = "eos_token_id"
            case textConfig = "text_config"
        }
    }

    static func load(from directory: URL) throws -> Set<UInt32> {
        let decoder = JSONDecoder()
        let generationURL = directory.appendingPathComponent("generation_config.json")
        do {
            let generation = try decoder.decode(TextConfig.self, from: Data(contentsOf: generationURL))
            if let ids = generation.eosTokenID { return ids.values }
        } catch CocoaError.fileReadNoSuchFile {
            // Some exports only declare EOS in config.json.
        }

        let config = try decoder.decode(
            ModelConfig.self,
            from: Data(contentsOf: directory.appendingPathComponent("config.json"))
        )
        return config.textConfig?.eosTokenID?.values ?? config.eosTokenID?.values ?? []
    }
}
