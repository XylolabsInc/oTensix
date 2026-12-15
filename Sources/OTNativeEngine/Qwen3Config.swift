// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/models/qwen3.py at commit 110f707.

let tensorTile: UInt32 = 32

func paddedRows(_ rows: UInt32) -> UInt32 {
    (rows + tensorTile - 1) / tensorTile * tensorTile
}

struct Qwen3Config: Decodable {
    let hidden: UInt32
    let intermediate: UInt32
    let layers: Int
    let heads: UInt32
    let kvHeads: UInt32
    let headDim: UInt32
    let epsilon: Float
    let theta: Float
    let vocab: UInt32
    let attentionScale: Float

    var queryWidth: UInt32 { heads * headDim }
    var kvWidth: UInt32 { kvHeads * headDim }
    var qkvWidth: UInt32 { queryWidth + 2 * kvWidth }

    enum CodingKeys: String, CodingKey {
        case hidden = "hidden_size"
        case intermediate = "intermediate_size"
        case layers = "num_hidden_layers"
        case heads = "num_attention_heads"
        case kvHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case epsilon = "rms_norm_eps"
        case theta = "rope_theta"
        case ropeParameters = "rope_parameters"
        case vocab = "vocab_size"
    }

    private struct RopeParameters: Decodable {
        let theta: Float?

        enum CodingKeys: String, CodingKey { case theta = "rope_theta" }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        hidden = try fields.decode(UInt32.self, forKey: .hidden)
        intermediate = try fields.decode(UInt32.self, forKey: .intermediate)
        layers = try fields.decode(Int.self, forKey: .layers)
        heads = try fields.decode(UInt32.self, forKey: .heads)
        kvHeads = try fields.decode(UInt32.self, forKey: .kvHeads)
        epsilon = try fields.decode(Float.self, forKey: .epsilon)
        vocab = try fields.decode(UInt32.self, forKey: .vocab)
        guard heads > 0, kvHeads > 0, heads.isMultiple(of: kvHeads) else {
            throw ExportError("Qwen3 has invalid attention head counts")
        }

        let explicitDim = try fields.decodeIfPresent(UInt32.self, forKey: .headDim) ?? 0
        headDim = explicitDim == 0 ? hidden / heads : explicitDim
        let explicitTheta = try fields.decodeIfPresent(Float.self, forKey: .theta) ?? 0
        theta = explicitTheta == 0
            ? try fields.decodeIfPresent(RopeParameters.self, forKey: .ropeParameters)?.theta ?? 1_000_000
            : explicitTheta

        guard hidden > 0, hidden.isMultiple(of: tensorTile), intermediate > 0,
              headDim > 0, headDim.isMultiple(of: tensorTile), headDim <= 32_768 / tensorTile,
              (UInt64(heads) + 2 * UInt64(kvHeads)) * UInt64(headDim) <= UInt64(UInt32.max),
              layers > 0, vocab > 0, epsilon.isFinite, epsilon > 0, theta.isFinite, theta > 0
        else {
            throw ExportError("Qwen3 has invalid dimensions, RMSNorm epsilon, or RoPE theta")
        }
        attentionScale = Float(1 / Double(headDim).squareRoot())
    }
}

struct Qwen3DecodeLayouts {
    let heads: TensorMemoryConfig
    let attention: TensorMemoryConfig

    init(config: Qwen3Config) {
        let firstCore = TensorCoreRange(startX: 0, startY: 0, endX: 0, endY: 0)
        heads = .heightSharded(ranges: [firstCore], height: tensorTile, width: config.headDim)
        attention = .heightSharded(ranges: [firstCore], height: paddedRows(config.heads), width: config.headDim)
    }
}
