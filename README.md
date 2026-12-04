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

| Model | Short name | Engines | Chips |
|---|---|---|---|
| Qwen3-0.6B | `qwen3:0.6b` | worker | Wormhole, Blackhole |
| Qwen3-1.7B | `qwen3:1.7b` | worker, native | Wormhole, Blackhole |
| Qwen3-4B | `qwen3:4b` | worker, native | Wormhole, Blackhole |
| Qwen3-8B | `qwen3:8b` | worker, native | Wormhole, Blackhole |
| Qwen3-14B | `qwen3:14b` | worker | Blackhole |
| Qwen3.5-0.8B | `qwen3.5:0.8b` | worker | Blackhole |
| Qwen3.5-2B | `qwen3.5:2b` | worker | Blackhole |
| Qwen3.5-4B | `qwen3.5:4b` | worker | Blackhole |
| Qwen3.5-9B | `qwen3.5:9b` | worker | Blackhole |
| gemma-4-E2B | `gemma4:e2b` | worker | Wormhole, Blackhole |
| gemma-4-E4B | `gemma4:e4b` | worker | Wormhole, Blackhole |
| gemma-4-12B | `gemma4:12b` | worker | Wormhole, Blackhole |

Short names such as `qwen3:8b` and `gemma4:e4b` pull Xylolabs' BFP4 exports, and `qwen3:8b-bfp8` the BFP8 one
([all names](Sources/OTStore/DefaultAliases.swift)). `hf.co/<org>/<repo>:<variant>` pulls any export with a
`quant4.json`.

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
