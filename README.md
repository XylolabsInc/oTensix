<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.svg">
    <img src="assets/hero-light.svg" alt="oTensix" width="100%">
  </picture>
</p>

<h1 align="center">oTensix</h1>

<p align="center"><b>An Ollama-style LLM runner for Tenstorrent chips</b></p>

<p align="center">
  <img alt="Worker engine: default" src="https://img.shields.io/badge/worker%20engine-default-41B9B9">
  <img alt="Native engine: Qwen3 only" src="https://img.shields.io/badge/native%20engine-Qwen3%20only-D9A441">
  <img alt="Ollama-style API: /api" src="https://img.shields.io/badge/Ollama--style%20API-%2Fapi-41B9B9">
  <img alt="OpenAI-style API: /v1" src="https://img.shields.io/badge/OpenAI--style%20API-%2Fv1-41B9B9">
  <br>
  <img alt="Tenstorrent Wormhole / Blackhole" src="https://img.shields.io/badge/Tenstorrent-Wormhole%20%2F%20Blackhole-6C3BAA">
  <img alt="Swift 6.4" src="https://img.shields.io/badge/Swift-6.4-F05138?logo=swift&amp;logoColor=white">
  <img alt="Python 3.12" src="https://img.shields.io/badge/Python-3.12-3776AB?logo=python&amp;logoColor=white">
  <img alt="TT-NN 0.83.0" src="https://img.shields.io/badge/TT--NN-0.83.0-6C3BAA">
  <img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-555555">
</p>

oTensix pulls, runs and serves LLMs on Tenstorrent Tensix chips or the ttsim simulator, with Ollama-style and
OpenAI-style HTTP APIs.

## Install

Linux x86_64 with Swift 6.4.3 and Python 3.12:

```sh
git clone https://github.com/XylolabsInc/oTensix.git && cd oTensix
swift build -c release && export PATH="$PWD/.build/release:$PATH"

# Worker engine (default): tensix-runner with ttnn 0.83.0.
# On a machine with a card, drop --ttsim bh.
otensix setup --ttsim bh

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

Set `OTENSIX_PYTHON` or `OTENSIX_WORKER_COMMAND` to override the configured worker Python or worker command.
`OTENSIX_KEEP_ALIVE` defaults to 5 minutes and `OTENSIX_START_TIMEOUT` to 2 minutes.

Worker protocol 1 allows `{"type":"released","reason":"..."}` when idle or before a request's first token
or result (followed by its `error` reply). For audio requests with `notify_start: true`, `released` must
precede `audio_start`. The worker can send `{"type":"status","detail":"..."}` between `load` and `loaded`.
The worker remains available for another `load` after a release. Both values are single lines of at most 200 characters;
control characters are removed. The server sends no reply to either frame.
An image request that exceeds the PNG output limit after `start` uses a terminal `internal` error
with `reason: "reply_too_large"` to tell oTensix the model can stay loaded.

## Quick start

```sh
source ~/tensix-runner/scripts/ttsim.sh bh    # ttsim only
otensix pull qwen4:35b
otensix run qwen4:35b "What is the capital of South Korea?" --max-new 32
otensix forecast chronos-3:tiny --input holdout.csv --horizon 8
otensix transcribe whisper:large-v3-turbo input.wav
otensix speak qwen3-tts:0.6b-customvoice "Hello" --out output.wav
otensix serve                                 # http://127.0.0.1:11435

# Native engine (Qwen3 only, no Python):
otensix pull qwen3:1.7b
otensix run qwen3:1.7b "Why is the sky blue?" --max-new 4 --engine native
```

## Models

| Family | Short names | Chips |
|---|---|---|
| Qwen4 | `qwen4:35b`, `qwen4:35b-a3b` | Blackhole |
| Qwen3.8 | `qwen3.8:27b` | Blackhole |
| Qwen3.6 | `qwen3.6:27b`, `qwen3.6:35b-a3b` | Blackhole |
| Qwen3.5 | `qwen3.5:0.8b` to `qwen3.5:27b` | Blackhole |
| Qwen3 | `qwen3:0.6b` to `qwen3:32b` | Blackhole; Wormhole up to 14B |
| Gemma 4 | `gemma4:e2b` to `gemma4:31b` | Blackhole; Wormhole up to 12B |
| MedGemma 2 | `medgemma2:e4b`, `medgemma2:26b` | Blackhole; Wormhole up to E4B |
| Sico-GUI | `sico-gui:0.8b` to `sico-gui:9b` | Blackhole |
| Granite 4.2 | `granite4.2:8b`, `granite4.2:30b` | Blackhole |
| Llama 3.1 | `llama3.1:8b` | Wormhole, Blackhole |
| Mistral | `mistral:7b` | Wormhole, Blackhole |
| Qwen3-VL (text and image) | `qwen3-vl:4b`, `qwen3-vl:8b` | Blackhole |

[MODELS.md](MODELS.md) lists every model with its short names, chips and checks, and the
`--kernels` setting Qwen3.6-35B-A3B needs.

Measured prefill and decode speeds and power for six of these models on a TT-QuietBox 2 (Blackhole) are in
[tensix-runner's README](https://github.com/XylolabsInc/tensix-runner/tree/a574b7361bde49b8ee5d209ab1d97915225459f8#results-on-a-tt-quietbox-2-blackhole),
the default worker engine oTensix runs them with.

## HTTP API

`otensix serve` answers Ollama-style `/api` and OpenAI-style `/v1` requests. Decoding is greedy.

Use `otensix embed MODEL TEXT...`, `POST /api/embed`, or `POST /v1/embeddings` with a text embedding export.
Use `otensix image MODEL PROMPT --out FILE.png` or `POST /v1/images/generations` with an image generation export.

```sh
curl http://127.0.0.1:11435/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "qwen4:35b",
       "messages": [{"role": "user", "content": "What is the capital of South Korea?"}]}'
```

## License

[Apache-2.0](LICENSE). [ORIGINS.md](ORIGINS.md) lists each file's source.

## Trademarks

Independent community project; not affiliated with, endorsed by, or sponsored by Tenstorrent Inc. Tenstorrent, Tensix, Blackhole, and Wormhole are trademarks or registered trademarks of Tenstorrent Inc.
