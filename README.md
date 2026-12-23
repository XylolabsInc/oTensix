<!-- SPDX-License-Identifier: Apache-2.0
     Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc. -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.svg">
    <img src="assets/hero-light.svg" alt="oTensix" width="100%">
  </picture>
</p>

<h1 align="center">oTensix</h1>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-555555" alt="Apache-2.0 license"></a>
  <img src="https://img.shields.io/badge/language-Swift-007ec6" alt="Language Swift">
  <a href="https://huggingface.co/collections/Xylolabs/tenstorrent-tensix-bfp4-bfp8-6b043e4d8a67f2e9f58155cb"><img src="https://img.shields.io/badge/Hugging%20Face-collection-ffbf00" alt="Hugging Face collection"></a>
  <a href="docs/"><img src="https://img.shields.io/badge/docs-read-007ec6" alt="Documentation"></a>
</p>

Run and serve language models on Tenstorrent chips through Ollama-style or OpenAI-style APIs. After [installing the worker and pulling a model](#quickstart), generate from the CLI.

```sh
otensix run qwen4:35b "What is the capital of South Korea?" --max-new 32
```

The [tensix-runner worker benchmark](https://github.com/XylolabsInc/npu-benchmarks/blob/main/docs/tenstorrent-blackhole.md) measured 74.38 tokens/s for BFP4 Qwen4-35B-A3B on one Blackhole chip with traced batch-1 decode, MTP off.

[Hugging Face collection](https://huggingface.co/collections/Xylolabs/tenstorrent-tensix-bfp4-bfp8-6b043e4d8a67f2e9f58155cb) · [Xylolabs](https://xylolabs.com)

## Quickstart

oTensix is a Swift command-line tool and HTTP server. It downloads model exports, then runs them on Tenstorrent chips through a Python worker from tensix-runner, or for Qwen3 through an optional native engine.

```sh
git clone --branch v0.1.0 --depth 1 https://github.com/XylolabsInc/oTensix.git
cd oTensix
swift build -c release --force-resolved-versions
export PATH="$PWD/.build/release:$PATH"
```

The build uses pinned packages and writes the `otensix` binary to `.build/release/`.

1. `otensix setup` installs the Python worker; `--ttsim bh` adds the Blackhole simulator for machines without a chip.
2. `otensix pull` fetches a model, `otensix run` generates text, and `otensix serve` starts the Ollama-style and OpenAI-style API.

The design and package layout are in [docs/design.md](docs/design.md), and [MODELS.md](MODELS.md) lists every model name.

[docs/agent-quickstart.md](docs/agent-quickstart.md) has a prompt for coding agents, the host checks and the common failures.

## Other commands

```sh
otensix forecast chronos-3:tiny --input holdout.csv --horizon 8
otensix transcribe whisper:large-v3-turbo input.wav
otensix speak qwen3-tts:0.6b-customvoice "Hello" --out output.wav
```

The optional native engine runs Qwen3 without Python. It needs tt-metal v0.81.1 built with clang-20 and libstdc++:

```sh
cmake -S shim -B shim/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=clang-20 -DCMAKE_CXX_COMPILER=clang++-20 -DCMAKE_LINKER_TYPE=LLD \
  -DCMAKE_PREFIX_PATH="$TT_METAL_PREFIX" -DOTX_TT_METAL_SOURCE="$TT_METAL_SRC"
cmake --build shim/build
export OTENSIX_TT_LIBRARY="$PWD/shim/build/libotensix_tt.so" TT_METAL_RUNTIME_ROOT="$TT_METAL_SRC"
otensix pull qwen3:1.7b
otensix run qwen3:1.7b "Why is the sky blue?" --max-new 4 --engine native
```

## Models and HTTP API

Supports Qwen4 (`qwen4:35b`, `qwen4:35b-a3b`), Qwen3.8 (`qwen3.8:27b`), Qwen3.6 (`27b`, `35b-a3b`), Qwen3.5 (`0.8b` to `27b`), Qwen3 (`0.6b` to `32b`), Qwen3-VL (`4b`, `8b`), Gemma 4 (`e2b` to `31b`), MedGemma 2 (`e4b`, `26b`), Sico-GUI (`0.8b` to `9b`), Granite 4.2 (`8b`, `30b`), Llama 3.1 (`8b`), Mistral (`7b`), plus Chronos-3, Whisper, Qwen3-TTS, text embeddings, and image generation. See [MODELS.md](MODELS.md) for the full short-name table, chip limits, and `--kernels` flags.

`otensix serve` exposes `/api` (Ollama-style) and `/v1` (OpenAI-style) with greedy decoding, plus `otensix embed` / `POST /api/embed` / `POST /v1/embeddings` and `otensix image` / `POST /v1/images/generations`:

```sh
curl http://127.0.0.1:11435/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "qwen4:35b", "messages": [{"role": "user", "content": "What is the capital of South Korea?"}]}'
```

## License

[Apache-2.0](LICENSE) ([NOTICE](NOTICE)). Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

## Trademarks

Independent community project; not affiliated with, endorsed by, or sponsored by Tenstorrent Inc. Tenstorrent, Tensix, Blackhole, and Wormhole are trademarks or registered trademarks of Tenstorrent Inc.
