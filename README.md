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

Run and serve language models on Tenstorrent chips through Ollama-style or OpenAI-style APIs. After [installing the worker and pulling a model](#quickstart-for-agents), generate from the CLI.

```sh
otensix run qwen4:35b "What is the capital of South Korea?" --max-new 32
```

The [tensix-runner worker benchmark](https://github.com/XylolabsInc/npu-benchmarks/blob/main/docs/tenstorrent-blackhole.md) measured 74.38 tokens/s for BFP4 Qwen4-35B-A3B on one Blackhole chip with traced batch-1 decode, MTP off.

[Hugging Face collection](https://huggingface.co/collections/Xylolabs/tenstorrent-tensix-bfp4-bfp8-6b043e4d8a67f2e9f58155cb) · [Xylolabs](https://xylolabs.com)

## How to start with agents

Start Claude Code, Codex, Antigravity or another coding agent in an empty folder and paste this:

```text
Set up https://github.com/XylolabsInc/oTensix for me.
1. Read its README.md and AGENTS.md on GitHub first; the quickstart clones the repository itself.
2. Run the prerequisite checks and tell me what is missing before you install anything.
3. Follow "Quickstart (for agents)" in the README with the release it names.
4. Run the smoke test. It should end with:
   Settings checks passed.
5. Show me the real output, say whether it matches, and list what you installed and where.
Ask me before you use sudo, install or load a driver, or open a card.
```

Then ask for what you need, for example:

- "Install the worker with the Blackhole simulator and run one short prompt."
- "Serve a model and call it through the OpenAI-style API."

The smoke test uses a stub worker. `otensix setup` installs a Python environment in your home folder, and real runs need a Tenstorrent chip or ttsim; the agent asks before either. While cloning a release, git may warn that the tag "is not a commit"; that is harmless. [AGENTS.md](AGENTS.md) has the rules for working on the code.

## Quickstart (for agents)

Prerequisites:

```sh
uname -sm                                  # Linux x86_64
swift --version 2>&1 | head -1             # Swift version 6.4.3 (Package.swift needs tools 6.2 or newer)
python3.12 --version                       # Python 3.12.x, for the tensix-runner worker
test -f /usr/include/zlib.h && echo zlib-ok   # zlib-ok (zlib1g-dev; the CZlib target links -lz)
df -Pk . | awk 'NR==2 {print ($4 >= 4194304) ? "disk-ok" : "need 4 GiB"}'
lspci -d 1e52:b140                         # needs the device: one line per Blackhole chip
cat /sys/module/tenstorrent/version        # needs the device: tenstorrent driver version (2.12.0 on the test host)
```

Install the `v0.1.0` tag. `Package.swift` pins its nine direct dependencies exactly and `Package.resolved` pins all 31 packages.

```sh
git clone --depth 1 --branch v0.1.0 https://github.com/XylolabsInc/oTensix.git && cd oTensix
swift build -c release --force-resolved-versions
export PATH="$PWD/.build/release:$PATH"
```

Smoke test, no device (`tests/settings.sh` drives the binary against `tests/stub_worker.py` in a temporary `OTENSIX_HOME`):

```sh
otensix --help | head -1                   # OVERVIEW: Manage Tensix model exports.
sh tests/settings.sh "$PWD/.build/release/otensix"   # Settings checks passed.
```

Needs the device or ttsim. `otensix setup` clones tensix-runner into `~/tensix-runner` at a pinned commit, runs its `scripts/install.sh` (ttnn 0.83.0) and writes the worker Python to `~/.otensix/config.json`:

```sh
otensix setup --ttsim bh                   # drop --ttsim bh on hardware
source ~/tensix-runner/scripts/ttsim.sh bh # ttsim only
otensix pull qwen4:35b
otensix run qwen4:35b "What is the capital of South Korea?" --max-new 32
otensix serve                              # http://127.0.0.1:11435
```

Common failures:

- `otensix: no tensix-runner Python found; run "otensix setup" or set OTENSIX_PYTHON` → run `otensix setup`, or export `OTENSIX_PYTHON` to a Python with `tensix_runner` installed.
- `failed check: did not print tensix_runner version` → the configured worker Python lacks `tensix_runner`; rerun `otensix setup`.
- `exists and is not a git checkout; refusing to touch it` → move `~/tensix-runner` away or pass `otensix setup --dir DIR`.
- `pull it first: otensix pull <name>` → pull the model before `run`.

Outputs: the binary at `.build/release/otensix`; models, manifests and `config.json` under `~/.otensix` (override with `OTENSIX_HOME`); the worker checkout and its `.venv` under `~/tensix-runner` (override with `--dir`). Worker variables (`OTENSIX_PYTHON`, `OTENSIX_WORKER_COMMAND`, `OTENSIX_KEEP_ALIVE`, `OTENSIX_START_TIMEOUT`) and the protocol 1 frame rules are in [docs/worker-protocol.md](docs/worker-protocol.md).

### Slow start (for humans)

oTensix is a Swift command-line tool and HTTP server. It downloads model exports, then runs them on Tenstorrent chips through a Python worker from tensix-runner, or for Qwen3 through an optional native engine.

1. `swift build -c release` builds the `otensix` binary from pinned packages.
2. `otensix setup` installs the Python worker; `--ttsim bh` adds the Blackhole simulator for machines without a chip.
3. `otensix pull` fetches a model, `otensix run` generates text, and `otensix serve` starts the Ollama-style and OpenAI-style API.

The design and package layout are in [docs/design.md](docs/design.md), and [MODELS.md](MODELS.md) lists every model name.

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
