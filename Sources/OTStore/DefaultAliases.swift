// SPDX-License-Identifier: Apache-2.0

let defaultAliases: [String: ModelAlias] = {
    let exports: [(name: String, repo: String, folder: String, bfp8Folder: String?)] = [
        ("qwen3:0.6b", "Qwen3-0.6B", "bfp4", nil),
        ("qwen3:1.7b", "Qwen3-1.7B", "bfp4", "bfp8"),
        ("qwen3:4b", "Qwen3-4B", "bfp4", "bfp8"),
        ("qwen3:8b", "Qwen3-8B", "bfp4", "bfp8"),
        ("qwen3:14b", "Qwen3-14B", "bfp4", nil),
        ("qwen3:32b", "Qwen3-32B", "bfp4", nil),
        ("qwen3-base:4b", "Qwen3-4B-Base", "bfp4", "bfp8"),
        ("qwen3-base:8b", "Qwen3-8B-Base", "bfp4", "bfp8"),
        ("qwen3-instruct:4b", "Qwen3-4B-Instruct-2507", "bfp4", "bfp8"),
        ("qwen3-saferl:4b", "Qwen3-4B-SafeRL", "bfp4", "bfp8"),
        ("qwen3-thinking:4b", "Qwen3-4B-Thinking-2507", "bfp4", "bfp8"),
        ("internvl3.5:8b", "InternVL3.5-8B", "text-bfp4", nil),
        ("cosmos3:nano", "Cosmos3-Nano", "text-bfp4", "text-bfp8"),
        ("qwen3.5:0.8b", "Qwen3.5-0.8B", "bfp4", nil),
        ("qwen3.5:2b", "Qwen3.5-2B", "bfp4", nil),
        ("qwen3.5:4b", "Qwen3.5-4B", "bfp4", "bfp8"),
        ("qwen3.5:9b", "Qwen3.5-9B", "bfp4", "bfp8"),
        ("qwen3.5:27b", "Qwen3.5-27B", "bfp4", nil),
        ("qwen3.5-base:4b", "Qwen3.5-4B-Base", "bfp4", "bfp8"),
        ("qwen3.5-base:9b", "Qwen3.5-9B-Base", "bfp4", "bfp8"),
        ("qwen3.6:27b", "Qwen3.6-27B", "bfp4", "bfp8"),
        ("qwen3.8:27b", "Qwen3.8-27B", "bfp4", "bfp8"),
        ("arex-2:27b", "AREX-2", "bfp4", "bfp8"),
        ("arete:27b", "Arete-27B", "bfp4", "bfp8"),
        ("clef:27b", "clef", "bfp4", nil),
        ("ornith1.5:9b", "Ornith-1.5-9B", "bfp4", nil),
        ("clef-flash:9b", "clef-flash", "bfp4", nil),
        ("gemma4:e2b", "gemma-4-E2B", "bfp4", "bfp8"),
        ("gemma4:e4b", "gemma-4-E4B", "bfp4", "bfp8"),
        ("gemma4:12b", "gemma-4-12B", "bfp4", "bfp8"),
        ("gemma4:26b", "gemma-4-26B-A4B", "bfp4", "bfp8"),
        ("gemma4:31b", "gemma-4-31B", "bfp4", "bfp8"),
        ("gemma4-it:e2b", "gemma-4-E2B-it", "bfp4-mlp", "bfp8"),
        ("gemma4-it:e4b", "gemma-4-E4B-it", "bfp4", "bfp8"),
        ("gemma4-it:12b", "gemma-4-12B-it", "bfp4", "bfp8"),
        ("gemma4-it:26b", "gemma-4-26B-A4B-it", "bfp4", "bfp8"),
        ("gemma4-it-qat:e2b", "gemma-4-E2B-it-qat-q4_0-unquantized", "bfp4-mlp", "bfp8"),
        ("gemma4-it-qat:e4b", "gemma-4-E4B-it-qat-q4_0-unquantized", "bfp8", "bfp8"),
        ("gemma4-it-qat:12b", "gemma-4-12B-it-qat-q4_0-unquantized", "bfp4-gateup", "bfp8"),
        ("llama3.1:8b", "Llama-3.1-8B-Instruct", "bfp4", "bfp8"),
        ("llama3.1-base:8b", "Llama-3.1-8B", "bfp4", "bfp8"),
        ("llama3.2:3b", "Llama-3.2-3B-Instruct", "bfp4", "bfp8"),
        ("llama3.2-base:3b", "Llama-3.2-3B", "bfp4", "bfp8"),
        ("mistral:7b", "Mistral-7B-Instruct-v0.3", "bfp4", "bfp8"),
        ("mistral-base:7b", "Mistral-7B-v0.3", "bfp4", "bfp8"),
        ("phi4:14b", "phi-4", "bfp4", "bfp8"),
        ("qwen2.5:7b", "Qwen2.5-7B-Instruct", "bfp4", "bfp8"),
        ("qwen2.5-base:7b", "Qwen2.5-7B", "bfp4", "bfp8"),
        ("qwen2.5:14b", "Qwen2.5-14B-Instruct", "bfp4", "bfp8"),
        ("qwen2.5-base:14b", "Qwen2.5-14B", "bfp4", "bfp8"),
    ]
    var aliases: [String: ModelAlias] = [:]
    for export in exports {
        let repo = "Xylolabs/\(export.repo)-Tenstorrent-Tensix"
        aliases[export.name] = ModelAlias(repo: repo, variant: export.folder)
        if let bfp8Folder = export.bfp8Folder {
            aliases[export.name + "-bfp8"] = ModelAlias(repo: repo, variant: bfp8Folder)
        }
    }
    return aliases
}()
