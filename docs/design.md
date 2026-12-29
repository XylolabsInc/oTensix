# oTensix design

oTensix is a Swift program for Linux. It gives users `otensix pull`, `run`, `serve`, `list`, `ps`, `rm` and `show` for Xylolabs' `*-Tenstorrent-Tensix` exports (Hugging Face checkpoints whose matrices are GPTQ-quantized to BFP4 or BFP8, with a `quant4.json` manifest).

Two engines sit behind one `Engine` protocol:

| Engine | Used by | Runs |
|---|---|---|
| Worker (default) | `otensix serve` and `otensix run` | every supported model, through a Python process from tensix-runner |
| Native (`--engine native`) | `otensix run` | Qwen3 without trace or tensix-kernels, through a C shim over ttnn, with no Python |

## 1. Worker engine

- Swift does the CLI, the model store, Hugging Face pulls, the HTTP server, the scheduler, the tokenizer, chat-template rendering and incremental detokenizing.
- Python runs one `tensix_runner.serve_worker` process per chip, with tensix-runner's own model code (`models.load`, `Model.prefill` and `Model.decode`, argmax on the device).
- They talk in frames on the worker's stdin and stdout. Each frame is a 4-byte little-endian length followed by UTF-8 JSON. These are the frames for text generation; [worker-protocol.md](worker-protocol.md) has the details.

| Swift sends | Worker replies |
|---|---|
| `hello {proto:1}` | `hello {proto, tensix_runner, ttnn, device:{arch, grid, dram_banks, l1_bytes, simulator}}` |
| `load {dir, max_seq, trace, trace_mb, device_id, kernels}` | `loaded {family, max_seq, seconds}` or `error {kind, msg}` |
| `generate {id, tokens:[u32], max_new, stop_ids:[u32]}` | `token {id, t}` for each token, then `done {id, reason: stop\|length\|cancel, n_prompt, n_new, prefill_s, decode_s, cpu_s}` |
| `cancel {id}` | The `on_token` callback sees the flag between tokens and ends with `reason: cancel` |
| `encode {text}`, `render {messages, think}` | `{ids}`, `{text}`: tensix-runner's own tokenizer and Jinja2, used only as the reference for parity checks |
| `unload` | `unloaded` |

The host needs Python 3.12, torch and the ttnn wheel, which exists for Linux x86_64 only. The worker uses the ttnn version tensix-runner pins.

With `--trace`, tensix-runner's per-token host work is small: it copies a token id and a position to the device, replays the trace and reads back one id (`models/qwen3.py`, `decode_traced`).

## 2. Native engine

A C shim is used rather than Swift's direct C++ interop because Swift's C++ interop has these limits (https://swift.org/documentation/cxx-interop/status):
- No function templates with dependent types or variadic templates.
- No r-value reference parameters.
- `std::variant` and `std::tuple` are only partly supported.
- Swift cannot catch C++ exceptions: "the running program terminates with a fatal error".

ttnn reports errors by throwing. Through direct interop, one bad shape would end the program. ttnn's headers are also C++20 (`CMAKE_CXX_STANDARD 20`, clang-20 toolchain files at v0.81.1). The shim confines that C++ to one library, `libotensix_tt.so`:
- It is built with clang-20 against tt-metal v0.81.1 via `find_package(TT-NN)` and `TTNN::TTNN`, as in `ttnn/examples/add/CMakeLists.txt` at that tag.
- Every function wraps its body in `try/catch(...)`, returns an `int32_t` status (0 means OK), and puts the message in `otx_last_error()`.

Handles are opaque: `otx_dev*` wraps a `MeshDevice` and `otx_tensor*` wraps a heap `ttnn::Tensor`. There is one C function per ttnn call the Qwen3 graph needs, all declared in `Sources/CTTNN/include/otensix_tt.h`.

In Swift:

- Export loading maps the safetensors into memory, reads the formats in `quant4.json` and takes one tensor at a time, never the whole model.
- Packing transposes each `[out, in]` matrix to `[in, out]`. Only matrices that become BFP are widened to f32; embeddings and bf16 heads stay bf16.
- `Tensor` is noncopyable and frees its device memory in `deinit`.
- All ttnn calls for a device run on one dedicated thread.
- Decoding is an eager loop: send the token id and position, run the graph, read back one id.

Device kernels, dispatch and the allocator stay in tt-metal's C++. tt-metal compiles the kernels at first use with SFPI's RISC-V gcc.

## 3. Package layout, store and server

SwiftPM targets (`swift-tools-version: 6.2`, strict concurrency); `Package.swift` pins every dependency exactly:

| Target | Content |
|---|---|
| `otensix` (executable) | The CLI: `setup`, `pull`, `run`, `serve`, `list`, `ps`, `rm`, `show`, `stop`, `embed`, `image`, `forecast`, `transcribe`, `speak` |
| `OTStore` | Store, manifests, name resolution, Hugging Face client, SHA-256 and SHA-1 |
| `OTPrompt` | Tokenizer, chat template, stop ids, `<think>` split, GPT-OSS channels, incremental detokenizer |
| `OTEngine` | The `Engine` protocol and the request types |
| `OTWorkerEngine` | Worker process, framing, cancel, health |
| `CTTNN`, `OTNativeEngine` | The module map for `otensix_tt.h`; Swift `Device` and `Tensor`, the Qwen3 graph, `PagedKV`, RoPE |
| `OTScheduler` | One actor per chip: FIFO queue, keep-alive timers, state for `ps` |
| `OTServer` | Hummingbird routes, NDJSON and SSE encoders |
| `shim/` (CMake, not SwiftPM) | The C++ side, built with clang-20 and libstdc++ against `TTNN::TTNN` |

The model store lives in `$OTENSIX_HOME` (default `~/.otensix`):

```text
blobs/sha256-<hex>                          content-addressed files; partial/ for resumable .part files
manifests/hf.co/<org>/<repo>/<variant>.json {commit, files:[{path, sha256, size, git_oid}], pulled_at}
models/<org>/<repo>/<variant>/              symlinks into blobs: an export dir tensix-runner's Export() loads as is
aliases.json                                "qwen3:4b" -> {repo: Xylolabs/Qwen3-4B-Tenstorrent-Tensix, variant: bfp4-packed}
```

### Pull steps

1. Resolve the name: an alias, or `hf.co/<org>/<repo>:<variant>`.
2. Pin the commit with `GET /api/models/{repo}`, using its `sha` field.
3. List the tree at that commit and pick the folder that holds `quant4.json`, following tensix-runner's `_download_layout` rules.
4. Download each file with HTTP Range resume, hashing as it streams.
5. Check each file: an LFS file's SHA-256 against `lfs.oid` and its size. A small file's git blob SHA-1 (`"blob <size>\0"` + bytes) against `oid`.
6. Rename each finished file atomically. Write the manifest last.
7. `HF_TOKEN` handles gated repos. `/api/pull` streams `{status, digest, total, completed}`.
8. `rm` deletes the manifest and the `models/` links, then garbage-collects blobs no other manifest uses.

### Endpoints

The default address is `127.0.0.1:11435`, so oTensix can run beside Ollama; `OTENSIX_HOST` changes it.

| Endpoint | Behavior |
|---|---|
| `GET /api/version`, `/api/tags`, `/api/ps`; `POST /api/show`, `/api/pull`; `DELETE /api/delete` | As in Ollama. `ps` adds `chip`, `max_seq` and `trace`. |
| `POST /api/chat`, `/api/generate` | NDJSON streams. `options.num_predict` maps to `max_new`, `num_ctx` to `max_seq` (rounded up to a multiple of 32, which reloads the model). Also `think` and `keep_alive`. |
| `GET /v1/models`, `/v1/models/{id}`; `POST /v1/chat/completions`, `/v1/completions` | SSE ending with `data: [DONE]`. `stream_options.include_usage`, `max_tokens`, `stop` (string stops matched on the detokenized text). |
| `POST /api/embed`, `/api/embeddings`, `/v1/embeddings` | Text embeddings |
| `POST /v1/images/generations`, `/v1/audio/transcriptions`, `/v1/audio/speech`, `/api/forecast` | Images, speech and time series |

Text generation answers 400 and names the field for tools, functions, `response_format`, `format`, `logprobs`, `logit_bias` and `n` above 1.

### Sampling

Decoding is greedy. A request with `temperature > 0` is served greedily, with `"sampling":"greedy"` in the response, or refused when `--strict-sampling` is set.

### Concurrency

- One model per chip, one engine per `device_id`. A request waits in its chip's FIFO queue; there is no batching.
- Client disconnects send `cancel`. After `keep_alive` the model unloads.

### Work on the host

Per token the host sends ids and positions to the device, starts the step, reads back one `u32`, detokenizes and handles I/O. The prompt is tokenized once. Embedding, RoPE rows, the head and argmax run on the device.

## 4. Limits

- The shim must use the same compiler and C++ standard library (clang-20, libstdc++) as the tt-metal build, so the native engine needs tt-metal v0.81.1 built from source.
- ttsim has slow dispatch only and no traces, and needs `TT_METAL_DISABLE_SFPLOADMACRO=1`. The Wormhole simulator also needs bf16 matmul accumulation (`ops.bf16_matmul`), and Qwen3.5's ops stop on it. A full 8B model may be too slow on ttsim.
- swift-transformers declares only Apple platforms in its `Package.swift`; its Tokenizers target builds on Linux.
