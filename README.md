<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.svg">
    <img src="assets/hero-light.svg" alt="oTensix: pull, run and serve LLMs on Tenstorrent Tensix chips" width="100%">
  </picture>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
  <a href="https://www.swift.org/install/linux/"><img alt="Swift 6.4" src="https://img.shields.io/badge/Swift-6.4-F05138"></a>
  <a href="https://github.com/tenstorrent/tt-metal/releases/tag/v0.81.1"><img alt="TT-NN 0.81.1" src="https://img.shields.io/badge/TT--NN-0.81.1-5B2C83"></a>
  <img alt="Platform: Linux x86_64" src="https://img.shields.io/badge/platform-Linux%20x86__64-555">
</p>

oTensix downloads, runs and serves large language models on Tenstorrent Tensix chips (Wormhole and Blackhole) or on
[ttsim](https://github.com/tenstorrent/ttsim), Tenstorrent's simulator. It pulls BFP4 and BFP8 model exports from
Hugging Face into a local store, runs them from the command line, and serves them over Ollama-style (`/api`) and
OpenAI-style (`/v1`) HTTP APIs. oTensix is written in Swift. The model itself runs in a
[tensix-runner](https://github.com/XylolabsInc/tensix-runner) worker process, or, for Qwen3, in a native Swift engine
that calls TT-NN through a small C library.

oTensix is developed from Tenstorrent's open software stack only ([DEVELOPMENT.md](DEVELOPMENT.md)).
[ORIGINS.md](ORIGINS.md) records where each file comes from.

## Quick start

You need Linux x86_64, Swift 6.4.3 and Python 3.12. These commands use the Blackhole simulator. On a machine with a
Tensix card, leave out `--ttsim bh` and the `source .../ttsim.sh` line.

```sh
git clone https://github.com/XylolabsInc/oTensix.git
cd oTensix
swift build -c release
export PATH="$PWD/.build/release:$PATH"

git clone https://github.com/XylolabsInc/tensix-runner.git ~/tensix-runner
(cd ~/tensix-runner && scripts/install.sh --ttsim bh)
export OTENSIX_PYTHON=~/tensix-runner/.venv/bin/python
source ~/tensix-runner/scripts/ttsim.sh bh

otensix pull qwen3:1.7b
otensix run qwen3:1.7b "Why is the sky blue?" --max-new 4
```

The simulator is slow: a 1.7B model takes tens of minutes for four tokens, so keep `--max-new` small there.

## Hardware and models

oTensix runs where TT-NN 0.81.1 runs: a Linux x86_64 host with a Tenstorrent Wormhole or Blackhole card, or ttsim
v1.16.0 in place of the card. There are two engines:

| Engine | Selected by | Model families | Requires |
|---|---|---|---|
| Worker (default) | `otensix run`, `otensix serve` | the families tensix-runner runs: Qwen3, Qwen3.5 (Blackhole only), Gemma 4 | tensix-runner with Python 3.12 and ttnn 0.81.1 |
| Native | `otensix run --engine native` | Qwen3 | `libotensix_tt.so`, built from `shim/` against TT-NN 0.81.1 |

`otensix pull` accepts any Hugging Face export that has a `quant4.json` manifest, named
`hf.co/<org>/<repo>:<variant>`. Short names point to Xylolabs' exports:

| Family | Short names |
|---|---|
| Qwen3 | `qwen3:1.7b`, `qwen3:4b`, `qwen3:8b`, `qwen3-base:4b`, `qwen3-base:8b`, `qwen3-instruct:4b`, `qwen3-thinking:4b`, `qwen3-saferl:4b` |
| Qwen3.5 | `qwen3.5:2b`, `qwen3.5:4b`, `qwen3.5:9b`, `qwen3.5:27b`, `qwen3.5-base:4b`, `qwen3.5-base:9b` |
| Gemma 4 | `gemma4:e2b`, `gemma4:e4b`, `gemma4:12b`, `gemma4:26b`, `gemma4:31b`, `gemma4-it:e4b`, `gemma4-it:12b`, `gemma4-it:26b` |

A short name selects the BFP4 export. Add `-bfp8` (for example `qwen3:8b-bfp8`) for the BFP8 export where the
repository has one. `qwen3:1.7b` resolves to `hf.co/Xylolabs/Qwen3-1.7B-Tenstorrent-Tensix:bfp4`; the full table is
in [`Sources/OTStore/DefaultAliases.swift`](Sources/OTStore/DefaultAliases.swift). To add a name or override one, put
an `aliases.json` in `OTENSIX_HOME`:

```json
{
  "my-qwen": { "repo": "Xylolabs/Qwen3-1.7B-Tenstorrent-Tensix", "variant": "bfp4" }
}
```

## Install

### oTensix

Install Swift 6.4.3 with [swiftly](https://www.swift.org/install/linux/) or a
[Swift.org tarball](https://www.swift.org/install/linux/tarball/), then build in the checkout:

```sh
swiftly install 6.4.3 && swiftly use 6.4.3
swift build -c release
export PATH="$PWD/.build/release:$PATH"
```

The binary is `.build/release/otensix`. SwiftPM fetches the dependencies at the exact versions pinned in
`Package.swift`.

### Worker engine

The worker engine starts `python -m tensix_runner.serve_worker` from a tensix-runner installation. Install
tensix-runner from its `main` branch as its [README](https://github.com/XylolabsInc/tensix-runner#install) describes
(`scripts/install.sh` creates a virtual environment with ttnn 0.81.1; `--ttsim bh` or `--ttsim wh` adds the
simulator). Then point oTensix at that environment's Python and check the import:

```sh
export OTENSIX_PYTHON=~/tensix-runner/.venv/bin/python
"$OTENSIX_PYTHON" -c 'import tensix_runner.serve_worker'
```

To use ttsim, source tensix-runner's `scripts/ttsim.sh` in the shell that starts `otensix run` or `otensix serve`:

```sh
source ~/tensix-runner/scripts/ttsim.sh bh    # or wh for Wormhole
```

### Native engine

The native engine loads `libotensix_tt.so` at run time; the `otensix` binary does not link it, and runs without it
when you use the worker engine. Build tt-metal v0.81.1 from source with clang 20 and libstdc++ (install its build
dependencies with its `install_dependencies.sh` first), then build the library against it:

```sh
export TT_METAL_SRC=~/tt-metal TT_METAL_PREFIX=~/tt-metal-install
git clone --branch v0.81.1 --recurse-submodules https://github.com/tenstorrent/tt-metal.git "$TT_METAL_SRC"
cmake -S "$TT_METAL_SRC" -B "$TT_METAL_SRC/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$TT_METAL_PREFIX" -DCMAKE_C_COMPILER=clang-20 -DCMAKE_CXX_COMPILER=clang++-20 \
  -DCMAKE_LINKER_TYPE=LLD -DENABLE_LIBCXX=OFF -DWITH_PYTHON_BINDINGS=OFF -DENABLE_DISTRIBUTED=OFF
cmake --build "$TT_METAL_SRC/build"
cmake --install "$TT_METAL_SRC/build"

cmake -S shim -B shim/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=clang-20 -DCMAKE_CXX_COMPILER=clang++-20 -DCMAKE_LINKER_TYPE=LLD \
  -DCMAKE_PREFIX_PATH="$TT_METAL_PREFIX" -DOTX_TT_METAL_SOURCE="$TT_METAL_SRC"
cmake --build shim/build
```

`OTX_TT_METAL_SOURCE` supplies a few experimental TT-NN headers that the v0.81.1 install tree leaves out. To run:

```sh
export OTENSIX_TT_LIBRARY="$PWD/shim/build/libotensix_tt.so" TT_METAL_RUNTIME_ROOT="$TT_METAL_SRC"
otensix run qwen3:1.7b "Why is the sky blue?" --engine native
```

## Usage

### Manage models

```sh
otensix pull qwen3:1.7b        # download and verify every file
otensix list                   # installed models
otensix show qwen3:1.7b        # family, formats, files, chat template
otensix rm qwen3:1.7b          # remove the model and blobs no other model uses
```

`pull` pins the repository's commit, resumes interrupted downloads, and checks each file against the Hub's SHA-256
(large files) or git blob hash (small files) before it records the model. Set `HF_TOKEN` for gated repositories.

### Run a prompt or chat

```sh
otensix run qwen3:1.7b "Why is the sky blue?"
echo "Why is the sky blue?" | otensix run qwen3:1.7b
otensix run qwen3:1.7b                                  # chat; enter /bye to leave
otensix run qwen3:1.7b "Why is the sky blue?" --ids     # also print prompt and generated token ids
```

`run` renders the model's own chat template; `--think` turns on its thinking mode, and `--raw` sends the text as is.
`--max-new` (default 256) limits the answer and `--max-seq` (default 1024, a multiple of 32) sets the KV cache length.
`otensix run --help` lists the rest.

### Serve over HTTP

```sh
otensix serve                  # listens on 127.0.0.1:11435
```

Start the server in a shell with the same `OTENSIX_HOME`, `OTENSIX_PYTHON` and, for ttsim, the simulator environment.
From another shell:

```sh
curl http://127.0.0.1:11435/api/chat -H 'Content-Type: application/json' -d '{
  "model": "qwen3:1.7b",
  "messages": [{"role": "user", "content": "Why is the sky blue?"}],
  "stream": false
}'

curl http://127.0.0.1:11435/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model": "qwen3:1.7b",
  "messages": [{"role": "user", "content": "Why is the sky blue?"}]
}'
```

OpenAI client libraries work with the `/v1` base URL:

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:11435/v1", api_key="unused")
reply = client.chat.completions.create(
    model="qwen3:1.7b", messages=[{"role": "user", "content": "Why is the sky blue?"}]
)
print(reply.choices[0].message.content)
```

The server loads a model on its first request and unloads it after `keep_alive` (default 5 minutes). Each chip holds
one model and answers its requests in arrival order. `otensix ps` lists loaded models and `otensix stop NAME` unloads
one; both talk to the running server. `serve --device-id` can be repeated to serve several chips.

### Commands

| Command | Description |
|---|---|
| `pull NAME` | Download and verify an export into the store. |
| `list`, `show NAME` | List installed models, or show one export's details. |
| `run NAME [PROMPT]` | Answer one prompt, read a prompt from standard input, or chat. |
| `serve` | Start the HTTP server. |
| `ps`, `stop NAME` | List or unload the models a running server holds. |
| `rm NAME` | Remove a model and the blobs no other model uses. |

### Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `OTENSIX_HOME` | `~/.otensix` | Model store, `aliases.json` and logs. |
| `OTENSIX_HOST` | `127.0.0.1:11435` | Address of `serve`, and the server that `ps` and `stop` contact. `serve --host` overrides it. |
| `OTENSIX_CONTEXT_LENGTH` | `4096` | The server's default context length in tokens, at least 32, rounded up to a multiple of 32. `serve --context-length` overrides it. |
| `OTENSIX_PYTHON` | `python3` | The Python that starts the worker; it must import `tensix_runner.serve_worker`. |
| `OTENSIX_CANCEL_TIMEOUT` | 30 s on a card, 7200 s on ttsim | How long a canceled generation may take to stop before the worker counts as failed. |
| `OTENSIX_TT_LIBRARY` | `libotensix_tt.so` | The library the native engine loads. |
| `HF_TOKEN` | unset | Hugging Face access token. |
| `HF_ENDPOINT` | `https://huggingface.co` | Hugging Face endpoint. Over plain HTTP the token is sent only to a loopback address. |

## HTTP API

| Route | Description |
|---|---|
| `GET /api/version`, `/api/tags`, `/api/ps` | Version, installed models, loaded models. |
| `POST /api/show`, `/api/pull`; `DELETE /api/delete` | Show, pull or remove a model. |
| `POST /api/generate`, `/api/chat` | Generate or chat; streams newline-delimited JSON by default. |
| `GET /v1/models`, `/v1/models/{id}` | List or show installed models. |
| `POST /v1/completions`, `/v1/chat/completions` | Generate or chat; streams server-sent events when `stream` is true. |

- Generation limits: `options.num_predict` on `/api`, `max_tokens` or `max_completion_tokens` on `/v1`.
  `options.num_ctx` overrides the default context length for a request.
- Decoding is greedy. A request that asks for sampling (for example `temperature` above 0) is answered greedily
  and its response carries `"sampling": "greedy"`; `serve --strict-sampling` rejects it with HTTP 400 instead.
- Unknown fields are ignored. Fields that would change the output but are not supported (`tools`, `images`,
  `format`, `response_format`, `logprobs`, `n` above 1) get HTTP 400 naming the field, and so do the embedding
  routes (`/api/embed`, `/api/embeddings`, `/v1/embeddings`).

## How it works

```mermaid
flowchart LR
    cli["otensix run"] --> engine
    http["otensix serve<br/>/api and /v1"] --> sched["scheduler<br/>one queue per chip"] --> engine{{"Engine"}}
    engine -- "token ids as JSON frames<br/>on stdin and stdout" --> worker["tensix-runner worker<br/>Python, ttnn"]
    engine -- "C calls" --> native["native engine<br/>Swift, libotensix_tt, TT-NN"]
    worker --> chip["Tensix chip or ttsim"]
    native --> chip
```

Swift handles everything around the model: the CLI, the model store and Hugging Face client, the tokenizer and
chat template (swift-transformers and swift-jinja), the scheduler and the HTTP server (Hummingbird). It gives an
engine the prompt's token ids and receives the generated ids one at a time.

- The **worker engine** starts a tensix-runner process per chip and exchanges length-prefixed JSON frames with it
  over standard input and output ([protocol](https://github.com/XylolabsInc/tensix-runner/blob/main/docs/worker-protocol.md)).
- The **native engine** builds the Qwen3 graph in Swift from calls into `libotensix_tt`, a C library over TT-NN's
  C++ API. Every call catches TT-NN's exceptions and returns a status code, so a failed operation becomes a Swift
  error instead of ending the process.

In both engines the embedding lookup, the LM head and the argmax run on the device. The host sends token ids and
reads back one id per step. The design notes are in [docs/design.md](docs/design.md).

| Path | Contents |
|---|---|
| `Sources/otensix` | The command-line interface. |
| `Sources/OTStore` | Model store, manifests, short names and the Hugging Face client. |
| `Sources/OTPrompt` | Tokenizer, chat templates, stop ids, thinking split and incremental detokenizer. |
| `Sources/OTEngine` | The `Engine` protocol both engines implement. |
| `Sources/OTWorkerEngine` | The worker engine: process, framing, cancellation. |
| `Sources/OTNativeEngine`, `Sources/CTTNN` | The native engine: device and tensor wrappers, export loading, Qwen3, paged KV cache. |
| `Sources/OTScheduler`, `Sources/OTServer` | Per-chip scheduling, keep-alive and the HTTP routes. |
| `shim/` | `libotensix_tt`, the C library over TT-NN (CMake), and `otensix_tt_check`, its self-check. |

## Status

All runs so far are on ttsim v1.16.0:

- `otensix run` with the worker engine produces the same token ids as `tensix-runner run` for Qwen3-1.7B BFP4 on
  Blackhole and Wormhole, and for Qwen3-8B BFP4 on Blackhole.
- `otensix run --engine native` produces the worker engine's token ids for Qwen3-1.7B BFP4 on Blackhole and Wormhole.
- `otensix serve` answers `/api/generate`, `/api/chat`, `/v1/completions` and `/v1/chat/completions` (including
  the OpenAI Python client), streaming and not. It cancels a generation when the client disconnects, keeps the model
  loaded between requests, and queues concurrent requests in order.

Not yet done: runs on a physical card, including traced decoding (`--trace`), which ttsim cannot run; sampling; the
native engine for `serve` and for families other than Qwen3; batching several requests on one chip.

## Updates

- **2026-12-04**: `otensix run --engine native` runs Qwen3 without Python, through `libotensix_tt` and TT-NN 0.81.1.
- **2026-12-03**: `pull`, `list`, `show`, `rm`, `run` and `serve`, with the Ollama-style and OpenAI-style APIs, on the
  tensix-runner worker.

## License

oTensix is licensed under the [Apache License 2.0](LICENSE).
