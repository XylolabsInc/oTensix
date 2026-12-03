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

oTensix pulls, serves and chats with LLMs on Tenstorrent Tensix chips, the way Ollama does on CPUs and GPUs. It runs Xylolabs' `*-Tenstorrent-Tensix` exports from Hugging Face: checkpoints whose matrices are GPTQ-quantized to BFP4 or BFP8, with a `quant4.json` manifest.

```sh
otensix pull hf.co/Xylolabs/Qwen3-8B-Tenstorrent-Tensix:bfp4
otensix run  hf.co/Xylolabs/Qwen3-8B-Tenstorrent-Tensix:bfp4 "Why is the sky blue?"
otensix serve                     # Ollama API on :11434, OpenAI API under /v1
```

## Commands

| Command | Does |
|---|---|
| `pull` | Downloads an export into the content-addressed store, resumable, with SHA-256 per file |
| `run` | Loads a model onto a chip and chats, or answers one prompt |
| `serve` | Starts the HTTP server: `/api/generate`, `/api/chat`, `/api/tags`, `/api/ps` and the OpenAI `/v1` routes |
| `list`, `show` | Lists stored models; shows one model's files, formats and template |
| `ps`, `stop` | Lists loaded models per chip; unloads one |
| `rm` | Removes a model and any blobs no other model uses |

## How it works

Two engines sit behind one `Engine` protocol, so either can serve a model family:

- **Worker engine (first).** Swift runs the CLI, store, server, scheduler, tokenizer and chat template. One `tensix-runner` Python worker per chip runs the model, talking length-prefixed JSON frames over stdin and stdout.
- **Native engine (next).** Swift drives ttnn through `libotensix_tt`, a thin `extern "C"` shim of about 45 calls, so the host needs no Python or torch.

Decoding stays on the chip: each token is one trace replay that sends a token id and a position and reads back one id.

## Layout

| Path | Content |
|---|---|
| `Sources/otensix` | The CLI |
| `Sources/OTStore` | Model store, manifests, Hugging Face client |
| `Sources/OTPrompt` | Tokenizer, chat template, stop ids, detokenizer |
| `Sources/OTEngine` | The `Engine` protocol |
| `Sources/OTWorkerEngine` | The worker engine |
| `Sources/OTNativeEngine`, `shim/` | The native engine and its C shim |
| `Sources/OTScheduler`, `Sources/OTServer` | Per-chip scheduling; HTTP routes and streaming |
| `docs/design.md` | The design |

## Requirements

- Linux x86_64 with a Tensix device, or the `ttsim` simulator
- Swift 6.4
- Worker engine: Python 3.12 with `tensix-runner` and `ttnn`
- Native engine: tt-metal built with clang-20

## Status

Pre-alpha. The design is in [docs/design.md](docs/design.md); the worker engine comes first, starting with Qwen3.
