// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
// Adapted from tensix-runner's tensix_runner/ops.py and tensix_runner/models/qwen3.py at commit 110f707.

struct Qwen3Weights {
    let export: Export
    let device: Device
    private let projections: [Int: [String: ExportMatrix]]

    init(export: Export, device: Device) {
        self.export = export
        self.device = device
        projections = Dictionary(grouping: export.matrices, by: \.layer).mapValues { layer in
            Dictionary(uniqueKeysWithValues: layer.map { ($0.projection, $0) })
        }
    }

    func matrix(_ name: String, rows: UInt32, columns: UInt32) throws -> SafetensorsTensor {
        let tensor = try export.tensor(named: name)
        guard tensor.shape == [Int(rows), Int(columns)] else {
            throw ExportError("\(name): expected shape [\(rows), \(columns)], found \(tensor.shape)")
        }
        return tensor
    }

    func norm(_ suffix: String, width: UInt32) throws -> Tensor {
        let tensor = try export.tensor(named: export.prefix + suffix)
        guard tensor.shape == [Int(width)] else {
            throw ExportError("\(tensor.name): expected an RMSNorm weight of width \(width)")
        }
        return try device.fromHost(bf16: tensor.readBF16(), shape: (1, 1, width / tensorTile, tensorTile), layout: .rowMajor)
    }

    func projection(_ name: String, layer: Int, rows: UInt32, columns: UInt32) throws -> Tensor {
        let entry = try projectionEntry(name, layer: layer)
        return try device.packMatrix(matrix(entry.tensorName, rows: rows, columns: columns), format: entry.format)
    }

    func fusedQKV(layer: Int, config: Qwen3Config) throws -> Tensor {
        let formats = try ["q", "k", "v"].map { try projectionEntry("self_attn.\($0)_proj", layer: layer).format }
        guard formats.allSatisfy({ $0 == formats[0] }) else {
            throw ExportError("Qwen3 layer \(layer): Q, K, and V must use the same format")
        }

        // Tile-aligned widths let concat join the packed tiles without rounding
        // again. Each source matrix is mapped and uploaded separately.
        let tensors: InlineArray<3, Tensor> = [
            try projection("self_attn.q_proj", layer: layer, rows: config.queryWidth, columns: config.hidden),
            try projection("self_attn.k_proj", layer: layer, rows: config.kvWidth, columns: config.hidden),
            try projection("self_attn.v_proj", layer: layer, rows: config.kvWidth, columns: config.hidden),
        ]
        return try device.concat(tensors.span, dim: 3)
    }

    private func projectionEntry(_ name: String, layer: Int) throws -> ExportMatrix {
        guard let entry = projections[layer]?[name] else {
            throw ExportError("Qwen3 layer \(layer): missing projection \(name)")
        }
        return entry
    }
}
