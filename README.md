<p align="center">
  <img src="assets/hero.svg" alt="oTensix" width="100%">
</p>

<p align="center">
  <img alt="Swift 6.4" src="https://img.shields.io/badge/Swift-6.4-F05138?logo=swift&logoColor=white">
  <img alt="Linux x86_64" src="https://img.shields.io/badge/platform-Linux%20x86__64-0d1117?logo=linux&logoColor=white">
  <img alt="Tenstorrent Tensix" src="https://img.shields.io/badge/hardware-Tenstorrent%20Tensix-1f6feb">
  <img alt="Ollama-compatible API" src="https://img.shields.io/badge/API-Ollama%20%7C%20OpenAI-2ea44f">
  <img alt="BFP4 and BFP8 weights" src="https://img.shields.io/badge/weights-BFP4%20%7C%20BFP8-8957e5">
  <img alt="Status: pre-alpha" src="https://img.shields.io/badge/status-pre--alpha-d29922">
</p>

oTensix pulls and runs Hugging Face model exports with a `quant4.json` manifest. It uses tensix-runner to run models on Tenstorrent Tensix devices or ttsim. It also serves Ollama-style and OpenAI-style HTTP APIs.

## Install

On Linux x86_64, install Swift 6.4.3 with [swiftly](https://www.swift.org/install/linux/) or a [Swift.org tarball](https://www.swift.org/install/linux/tarball/). If you use swiftly, select the toolchain:

```sh
swiftly install 6.4.3
swiftly use 6.4.3
```

From this checkout, build oTensix and add it to your shell's path:

```sh
swift build -c release
export PATH="$PWD/.build/release:$PATH"
```

The binary is `.build/release/otensix`.

Install tensix-runner with Python 3.12 and ttnn 0.81.1. Follow the [tensix-runner README](https://github.com/XylolabsInc/tensix-runner#install) for its installation and for ttsim setup. oTensix needs a tensix-runner checkout that includes `tensix_runner/serve_worker.py`, added on 2026-12-03.

Set `OTENSIX_PYTHON` to the runner environment's Python and check the import. Change the path if your checkout is elsewhere.

```sh
export OTENSIX_PYTHON="$HOME/tensix-runner/.venv/bin/python"
"$OTENSIX_PYTHON" -c 'import tensix_runner.serve_worker'
```

For ttsim, install it as described in the runner README. Source the runner's `scripts/ttsim.sh` in the shell that starts `otensix run` or `otensix serve`, for example:

```sh
source "$HOME/tensix-runner/scripts/ttsim.sh" bh  # use wh for Wormhole
```

## Environment variables

| Variable | Purpose and default |
|---|---|
| `OTENSIX_HOME` | Model store and logs. Default: `~/.otensix`. |
| `OTENSIX_HOST` | Server address for `serve`, `ps`, and `stop`. Default: `127.0.0.1:11435`. `serve --host` overrides it for the server. |
| `OTENSIX_CONTEXT_LENGTH` | Default server context length in tokens. Default: 4096. Values must be at least 32 and are rounded up to a multiple of 32. `serve --context-length` overrides it. |
| `OTENSIX_PYTHON` | Python executable used to start the worker. Default: `python3`. It must import `tensix_runner.serve_worker`. |
| `OTENSIX_CANCEL_TIMEOUT` | Worker cancellation timeout in seconds. Default: 30 on a device, 7200 on ttsim. Values must be positive and below 9e9 seconds. |
| `HF_TOKEN` | Hugging Face access token. Default: unset. |
| `HF_ENDPOINT` | Hugging Face endpoint. Default: `https://huggingface.co`. A token is sent over HTTP only to a loopback address. |

## Examples

oTensix has built-in model names. `qwen3:1.7b` points to `hf.co/Xylolabs/Qwen3-1.7B-Tenstorrent-Tensix:bfp4`. Add names or override built-in names in `aliases.json` under `OTENSIX_HOME`, for example:

```json
{
  "my-qwen": {
    "repo": "Xylolabs/Qwen3-1.7B-Tenstorrent-Tensix",
    "variant": "bfp4"
  }
}
```

Pull an export, list installed models, and show its details:

```sh
otensix pull qwen3:1.7b
otensix list
otensix show qwen3:1.7b
```

Run one prompt and print its prompt and generated token IDs:

```sh
otensix run qwen3:1.7b "Why is the sky blue?" --max-new 16 --ids
```

Omit the prompt to chat in a terminal. Enter `/bye` to exit.

```sh
otensix run qwen3:1.7b
```

Start the server in another terminal. Add the binary to `PATH` there too. Use the same `OTENSIX_HOME`, `OTENSIX_PYTHON`, and, if using ttsim, simulator environment.

```sh
otensix serve
```

Send requests from the first terminal:

```sh
curl http://127.0.0.1:11435/api/chat \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen3:1.7b","messages":[{"role":"user","content":"Hello"}],"stream":false}'

curl http://127.0.0.1:11435/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen3:1.7b","messages":[{"role":"user","content":"Hello"}],"stream":false}'
```

List and unload models held by the server, then remove the export:

```sh
otensix ps
otensix stop qwen3:1.7b
otensix rm qwen3:1.7b
```

`ps` and `stop` require the server. A separate `otensix run` owns its own worker and does not appear in `ps`.

## Commands

| Command | What it does |
|---|---|
| `pull` | Downloads and verifies an export in the model store. |
| `list`, `show` | Lists installed models or shows an export's details. |
| `run` | Runs one prompt, reads a prompt from standard input, or starts a chat. |
| `serve` | Starts the HTTP server. |
| `ps`, `stop` | Lists or unloads models held by the server. |
| `rm` | Removes an export and unreferenced blobs. |

Run `otensix <command> --help` for options. `run --ids` prints token IDs; `serve --device-id` can be repeated to serve multiple devices.

## API

| Method and route | Behavior |
|---|---|
| `GET /api/version`, `/api/tags`, `/api/ps` | Version, installed models, and loaded models. |
| `POST /api/show`, `/api/pull` | Show or pull a model. |
| `DELETE /api/delete` | Remove a model. |
| `POST /api/generate`, `/api/chat` | Generate text or chat. Streaming uses newline-delimited JSON. |
| `GET /v1/models`, `/v1/models/{id}` | List or show installed models. |
| `POST /v1/completions`, `/v1/chat/completions` | Generate text or chat. Streaming uses server-sent events. |
| `POST /api/embed`, `/api/embeddings`, `/v1/embeddings` | Refused with HTTP 400 naming `embeddings`. |

Unknown request fields are ignored. Generation requests return HTTP 400 for unsupported fields such as `tools`, `images`, `format`, `response_format`, and `logprobs`, and for `n` greater than 1. Null, false, and empty arrays are treated as absent for these checks. Recognized fields used on the wrong route can also return HTTP 400.

Ollama-style generation and pull stream by default; OpenAI-style generation does not. Set `stream` to change this. Use `options.num_predict` for the generation limit on `/api`, or `max_tokens` or `max_completion_tokens` on `/v1`. Set `options.num_ctx` to override the server's default context length for a request.

Sampling is greedy only. By default, requests with non-neutral sampling values run greedily and include `"sampling":"greedy"` in the response. With `--strict-sampling`, these requests return HTTP 400. Neutral values such as `temperature: 0` and `top_p: 1` are accepted, as is an integer `seed`.

## How it works

Swift handles the CLI, model store, tokenizer, chat template, scheduler, and HTTP server. The worker engine starts a tensix-runner Python process and exchanges length-prefixed JSON frames over standard input and output. The server schedules requests per device. A direct `run` starts its own worker.

## Layout

| Path | Content |
|---|---|
| `Sources/otensix` | CLI commands. |
| `Sources/OTStore` | Model store, manifests, and Hugging Face client. |
| `Sources/OTPrompt` | Tokenizer, chat template, stop IDs, and detokenizer. |
| `Sources/OTEngine`, `Sources/OTWorkerEngine` | Engine protocol and Python worker engine. |
| `Sources/OTScheduler`, `Sources/OTServer` | Device scheduling and HTTP routes. |
| `Sources/OTNativeEngine`, `Sources/CTTNN` | Native engine placeholders. |
| `docs/design.md` | Design and plans. |

## Status

Pre-alpha.

- On ttsim, Tenstorrent's simulator, Qwen3-1.7B BFP4 produces the same token IDs with `otensix run` and `tensix-runner run` on Blackhole and Wormhole.
- Qwen3-8B BFP4 also matches on Blackhole in ttsim.
- On ttsim Blackhole, `otensix serve` answered `/api/generate`, `/api/chat`, `/v1/completions`, and the OpenAI Python client's chat completions, with and without streaming. It canceled on client disconnect, reused the loaded model, and queued concurrent requests in order.
- No Tensix card run yet. `--trace` is untested.

## License

Apache-2.0.
