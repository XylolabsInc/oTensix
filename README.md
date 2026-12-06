<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.svg">
    <img src="assets/hero-light.svg" alt="oTensix" width="100%">
  </picture>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
  <a href="https://www.swift.org/install/linux/"><img alt="Swift 6.4" src="https://img.shields.io/badge/Swift-6.4-F05138"></a>
  <a href="https://github.com/tenstorrent/tt-metal/releases/tag/v0.81.1"><img alt="TT-NN 0.81.1" src="https://img.shields.io/badge/TT--NN-0.81.1-5B2C83"></a>
</p>

oTensix pulls, runs and serves LLMs on Tenstorrent Tensix chips or the ttsim simulator, with Ollama-style and
OpenAI-style HTTP APIs.

## Install

Linux x86_64 with Swift 6.4.3 and Python 3.12:

```sh
git clone https://github.com/XylolabsInc/oTensix.git && cd oTensix
swift build -c release && export PATH="$PWD/.build/release:$PATH"

# Worker engine (default): tensix-runner with ttnn 0.81.1.
# On a machine with a card, drop --ttsim bh.
git clone https://github.com/XylolabsInc/tensix-runner.git ~/tensix-runner
(cd ~/tensix-runner && scripts/install.sh --ttsim bh)
export OTENSIX_PYTHON=~/tensix-runner/.venv/bin/python

# Native engine (Qwen3 only, no Python): needs tt-metal v0.81.1 built from
# source with clang 20 and libstdc++. TT_METAL_SRC is its checkout and
# TT_METAL_PREFIX its install prefix.
cmake -S shim -B shim/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=clang-20 -DCMAKE_CXX_COMPILER=clang++-20 \
  -DCMAKE_LINKER_TYPE=LLD -DCMAKE_PREFIX_PATH="$TT_METAL_PREFIX" \
  -DOTX_TT_METAL_SOURCE="$TT_METAL_SRC"
cmake --build shim/build
export OTENSIX_TT_LIBRARY="$PWD/shim/build/libotensix_tt.so"
export TT_METAL_RUNTIME_ROOT="$TT_METAL_SRC"
```

## Quick start

```sh
source ~/tensix-runner/scripts/ttsim.sh bh    # ttsim only
otensix pull qwen3:1.7b
otensix run qwen3:1.7b "Why is the sky blue?" --max-new 4
otensix run qwen3:1.7b "Why is the sky blue?" --max-new 4 --engine native
otensix serve                                 # http://127.0.0.1:11435
```

## Models

Use `otensix pull hf.co/Xylolabs/<repo>:<folder>` to pull an export by its Hub folder. Use tensix-runner
`11b349c` with the worker for these exports. For Qwen3.5 MoE, pass `--kernels /path/to/tensix-kernels` to
`otensix run` or set `TENSIX_KERNELS` when running that command.

| Model | Short name | Engines | Chips | ttsim check |
|---|---|---|---|---|
| Qwen3-0.6B | `qwen3:0.6b` | worker | Wormhole, Blackhole | full model, Blackhole and Wormhole |
| Qwen3-1.7B | `qwen3:1.7b` | worker, native | Wormhole, Blackhole | full model, Blackhole and Wormhole |
| Qwen3-4B | `qwen3:4b` | worker, native | Wormhole, Blackhole | pcc, Blackhole and Wormhole |
| Qwen3-4B-Base | `qwen3-base:4b` | worker | Wormhole, Blackhole | shares Qwen3-4B's check |
| Qwen3-4B-SafeRL | `qwen3-saferl:4b` | worker | Wormhole, Blackhole | shares Qwen3-4B's check |
| Qwen3-4B-Instruct-2507 | `qwen3-instruct:4b` | worker | Blackhole | layers, Blackhole |
| Qwen3-4B-Thinking-2507 | `qwen3-thinking:4b` | worker | Blackhole | shares Qwen3-4B-Instruct-2507's layers check |
| Qwen3-8B | `qwen3:8b` | worker, native | Wormhole, Blackhole | pcc, Blackhole and Wormhole |
| Qwen3-8B-Base | `qwen3-base:8b` | worker | Wormhole, Blackhole | shares Qwen3-8B's check |
| Qwen3-14B | `qwen3:14b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| Qwen3-32B | `qwen3:32b` | worker | Blackhole | layers, Blackhole |
| Qwen3-VL | `qwen3-vl:4b`, `qwen3-vl:8b` | worker | Blackhole | layers, Blackhole |
| InternVL3.5-8B | `internvl3.5:8b` | worker | Wormhole, Blackhole | shares Qwen3-8B's check |
| Cosmos3-Nano | `cosmos3:nano` | worker | Blackhole | layers, Blackhole |
| Qwen3.5-0.8B | `qwen3.5:0.8b` | worker | Blackhole | full model, Blackhole |
| Qwen3.5-2B | `qwen3.5:2b` | worker | Blackhole | full model, Blackhole |
| Qwen3.5-4B | `qwen3.5:4b` | worker | Blackhole | full model, Blackhole |
| Qwen3.5-4B-Base | `qwen3.5-base:4b` | worker | Blackhole | shares Qwen3.5-4B's full model check |
| Qwen3.5-9B | `qwen3.5:9b` | worker | Blackhole | layers, Blackhole |
| Qwen3.5-9B-Base | `qwen3.5-base:9b` | worker | Blackhole | shares Qwen3.5-9B's layers check |
| Qwen3.5-27B | `qwen3.5:27b` | worker | Blackhole | layers, Blackhole |
| Qwen3.8-27B | `qwen3.8:27b` | worker | Blackhole | layers, Blackhole |
| Qwen3.6-27B | `qwen3.6:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| AREX-2 | `arex-2:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| Arete-27B | `arete:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| clef | `clef:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| Ornith-1.5-9B | `ornith1.5:9b` | worker | Blackhole | layers, Blackhole |
| clef-flash | `clef-flash:9b` | worker | Blackhole | shares Ornith-1.5-9B's layers check |
| DaisyRose-27B | `daisyrose:27b` | worker | Blackhole | shares Qwen3.5-27B's layers check |
| clairic | `clairic:27b` | worker | Blackhole | shares Qwen3.5-27B's layers check |
| clairic-flash | `clairic-flash:9b` | worker | Blackhole | shares Qwen3.5-9B's layers check |
| Qwen3.6-35B-A3B | `qwen3.6:35b-a3b` | worker | Blackhole | layers, Blackhole |
| Ornith-1.5-35B-A3B | `ornith1.5:35b-a3b` | worker | Blackhole | shares Qwen3.6-35B-A3B's layers check |
| gemma-4-E2B | `gemma4:e2b` | worker | Wormhole, Blackhole | full model, Blackhole and Wormhole |
| gemma-4-E2B-it | `gemma4-it:e2b` | worker | Wormhole, Blackhole | shares gemma-4-E2B's full model check |
| gemma-4-E2B-it-qat-q4_0-unquantized | `gemma4-it-qat:e2b` | worker | Wormhole, Blackhole | shares gemma-4-E2B's full model check |
| gemma-4-E4B | `gemma4:e4b` | worker | Wormhole, Blackhole | full model on Blackhole, layers on Wormhole |
| gemma-4-E4B-it | `gemma4-it:e4b` | worker | Wormhole, Blackhole | shares gemma-4-E4B's check |
| gemma-4-E4B-it-qat-q4_0-unquantized | `gemma4-it-qat:e4b` | worker | Wormhole, Blackhole | shares gemma-4-E4B's check |
| gemma-4-12B | `gemma4:12b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| gemma-4-12B-it | `gemma4-it:12b` | worker | Wormhole, Blackhole | shares gemma-4-12B's layers check |
| gemma-4-12B-it-qat-q4_0-unquantized | `gemma4-it-qat:12b` | worker | Wormhole, Blackhole | shares gemma-4-12B's layers check |
| gemma-4-26B-A4B | `gemma4:26b` | worker | Blackhole | layers, Blackhole |
| gemma-4-26B-A4B-it | `gemma4-it:26b` | worker | Blackhole | shares gemma-4-26B-A4B's layers check |
| gemma-4-26B-A4B-it-qat-q4_0-unquantized | `gemma4-it-qat:26b` | worker | Blackhole | shares gemma-4-26B-A4B's layers check |
| gemma-4-31B | `gemma4:31b` | worker | Blackhole | layers, Blackhole |
| gemma-4-31B-it | `gemma4-it:31b` | worker | Blackhole | shares gemma-4-31B's layers check |
| gemma-4-31B-it-qat-q4_0-unquantized | `gemma4-it-qat:31b` | worker | Blackhole | shares gemma-4-31B's layers check |
| Llama-3.1-8B-Instruct | `llama3.1:8b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| Llama-3.1-8B | `llama3.1-base:8b` | worker | Wormhole, Blackhole | shares Llama-3.1-8B-Instruct's layers check |
| Llama-3.2-3B-Instruct | `llama3.2:3b` | worker | Blackhole | layers, Blackhole |
| Llama-3.2-3B | `llama3.2-base:3b` | worker | Blackhole | shares Llama-3.2-3B-Instruct's layers check |
| Mistral-7B-Instruct-v0.3 | `mistral:7b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| Mistral-7B-v0.3 | `mistral-base:7b` | worker | Wormhole, Blackhole | shares Mistral-7B-Instruct-v0.3's layers check |
| Ministral-3-14B-Instruct-2512 | `ministral3:14b` | worker | Blackhole | layers, Blackhole |
| Nanbeige4.3-33B | `nanbeige4.3:33b` | worker | Blackhole | layers, Blackhole |
| phi-4 | `phi4:14b` | worker | Blackhole | layers, Blackhole |
| Phi-4-mini-instruct | `phi4-mini:3.8b` | worker | Blackhole | layers, Blackhole |
| Phi-4-reasoning | `phi4-reasoning:14b` | worker | Blackhole | layers, Blackhole |
| Phi-4-reasoning-plus | `phi4-reasoning-plus:14b` | worker | Blackhole | shares Phi-4-reasoning's layers check |
| Qwen2.5-7B-Instruct | `qwen2.5:7b` | worker | Blackhole | layers, Blackhole |
| Qwen2.5-7B | `qwen2.5-base:7b` | worker | Blackhole | shares Qwen2.5-7B-Instruct's layers check |
| Qwen2.5-14B-Instruct | `qwen2.5:14b` | worker | Blackhole | layers, Blackhole |
| Qwen2.5-14B | `qwen2.5-base:14b` | worker | Blackhole | shares Qwen2.5-14B-Instruct's layers check |
| granite-3.3-8b-instruct | `granite3.3:8b` | worker | Blackhole | layers, Blackhole |
| gpt-oss-20b | `gpt-oss:20b` | worker | Blackhole | layers, Blackhole |
| GLM-4.7-Flash | `glm4.7:flash` | worker | Blackhole | layers, Blackhole |
| Hy-MT3-7B | `hy-mt3:7b` | worker | Blackhole | layers, Blackhole |
| NVIDIA-Nemotron-3-Nano-30B-A3B | `nemotron3-nano:30b` | worker | Blackhole | layers, Blackhole |
| NVIDIA-Nemotron-3.5-Lightning-30B-A3B | `nemotron3.5-lightning:30b` | worker | Blackhole | shares NVIDIA-Nemotron-3-Nano-30B-A3B's layers check |

Aliases such as `qwen3:8b-bfp8` select BFP8 exports. [Alias list](Sources/OTStore/DefaultAliases.swift).

## HTTP API

`otensix serve` answers Ollama-style `/api` and OpenAI-style `/v1` requests. Decoding is greedy.

```sh
curl http://127.0.0.1:11435/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "qwen3:1.7b",
       "messages": [{"role": "user", "content": "Why is the sky blue?"}]}'
```

## License

[Apache-2.0](LICENSE). [ORIGINS.md](ORIGINS.md) lists each file's source.

oTensix has no affiliation with Tenstorrent Inc., which owns the Tenstorrent, Tensix, Wormhole, Blackhole,
TT-Metalium and TT-NN trademarks.
