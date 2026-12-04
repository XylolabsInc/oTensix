// SPDX-License-Identifier: Apache-2.0

let defaultAliases: [String: ModelAlias] = {
    let exports: [(name: String, repo: String, bfp8: Bool)] = [
        ("qwen3:0.6b", "Qwen3-0.6B", false),
        ("qwen3:1.7b", "Qwen3-1.7B", true),
        ("qwen3:4b", "Qwen3-4B", true),
        ("qwen3:8b", "Qwen3-8B", true),
        ("qwen3:14b", "Qwen3-14B", false),
        ("qwen3-base:4b", "Qwen3-4B-Base", true),
        ("qwen3-base:8b", "Qwen3-8B-Base", true),
        ("qwen3-instruct:4b", "Qwen3-4B-Instruct-2507", true),
        ("qwen3-saferl:4b", "Qwen3-4B-SafeRL", true),
        ("qwen3-thinking:4b", "Qwen3-4B-Thinking-2507", true),
        ("qwen3.5:0.8b", "Qwen3.5-0.8B", false),
        ("qwen3.5:2b", "Qwen3.5-2B", false),
        ("qwen3.5:4b", "Qwen3.5-4B", true),
        ("qwen3.5:9b", "Qwen3.5-9B", true),
        ("qwen3.5:27b", "Qwen3.5-27B", false),
        ("qwen3.5-base:4b", "Qwen3.5-4B-Base", true),
        ("qwen3.5-base:9b", "Qwen3.5-9B-Base", true),
        ("gemma4:e2b", "gemma-4-E2B", true),
        ("gemma4:e4b", "gemma-4-E4B", true),
        ("gemma4:12b", "gemma-4-12B", true),
        ("gemma4:26b", "gemma-4-26B-A4B", true),
        ("gemma4:31b", "gemma-4-31B", true),
        ("gemma4-it:e4b", "gemma-4-E4B-it", true),
        ("gemma4-it:12b", "gemma-4-12B-it", true),
        ("gemma4-it:26b", "gemma-4-26B-A4B-it", true),
    ]
    var aliases: [String: ModelAlias] = [:]
    for export in exports {
        let repo = "Xylolabs/\(export.repo)-Tenstorrent-Tensix"
        aliases[export.name] = ModelAlias(repo: repo, variant: "bfp4")
        if export.bfp8 {
            aliases[export.name + "-bfp8"] = ModelAlias(repo: repo, variant: "bfp8")
        }
    }
    return aliases
}()
