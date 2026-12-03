# oTensix: an Ollama-style LLM runner for Tensix chips, in Swift

## Summary
oTensix is a Swift program for Linux. It gives users `otensix pull`, `run`, `serve`, `list`, `ps`, `rm` and `show` for Xylolabs' `*-Tenstorrent-Tensix` exports (Hugging Face checkpoints whose matrices are GPTQ-quantized to BFP4 or BFP8, with a `quant4.json` manifest).

**Recommendation:** build path A first, and design an `Engine` protocol so path B can replace it one model family at a time.
- **Path A:** Swift front end, with tensix-runner as a Python worker process.
- **Path B:** native Swift engine calling a C shim over ttnn.

With `--trace`, tensix-runner's per-token host work is already small: it copies a token id and a position to the device, replays the trace and reads back one id (`models/qwen3.py`, `decode_traced`). So path B's gains come from four places: no Python or torch on the host, faster loads, a smaller process, and eager or prefill dispatch costs. Those gains have to be measured on a card before path B replaces path A.

## 1. Two build paths

### Path A: Swift front end plus the Python tensix-runner worker
- **Swift does:** the CLI, the model store, Hugging Face pulls, the HTTP server, the scheduler, the tokenizer, chat-template rendering and incremental detokenizing.
- **Python does:** one `tensix_runner.serve_worker` process per chip, running the tested model code unchanged (`models.load`, `Model.prefill` and `Model.decode`, with argmax on the device).
- **IPC:** frames on the worker's stdin and stdout. Each frame is a 4-byte little-endian length followed by UTF-8 JSON. Swift 6.4 ships Subprocess 1.0 for launching the worker.

| Swift sends | Worker replies |
|---|---|
| `hello {proto:1}` | `hello {proto, tensix_runner, ttnn, device:{arch, grid, dram_banks, l1_bytes, simulator}}` |
| `load {dir, max_seq, trace, trace_mb, device_id, kernels}` | `loaded {family, max_seq, seconds}` or `error {kind, msg}` |
| `generate {id, tokens:[u32], max_new, stop_ids:[u32]}` | `token {id, t}` for each token, then `done {id, reason: stop\|length\|cancel, n_prompt, n_new, prefill_s, decode_s, cpu_s}` |
| `cancel {id}` | The `on_token` callback sees the flag between tokens and ends with `reason: cancel` |
| `encode {text}`, `render {messages, think}` | `{ids}`, `{text}`: tensix-runner's own tokenizer and Jinja2, used only as the reference for parity checks |
| `unload` | `unloaded` |

- **What path A needs from tensix-runner:** one new file, `serve_worker.py`. It is our own code (class "ours" in ORIGINS.md) and goes through tensix-runner's DEVELOPMENT.md process as its own spec.
- **Cost of path A:** the host needs Python 3.12, the ttnn wheel and torch. The ttnn wheel exists for Linux x86_64 only (`ttnn-0.83.0-cp312-...manylinux_2_34_x86_64.whl` on PyPI; tensix-runner pins 0.81.1).

### Path B: a native Swift engine over a thin `extern "C"` shim
**Why a C shim rather than Swift's direct C++ interop.** Swift's C++ interop is supported on every Swift platform, with libstdc++ as the default on Ubuntu. But it has limits that matter here (https://swift.org/documentation/cxx-interop/status):
- No function templates with dependent types or variadic templates.
- No r-value reference parameters.
- `std::variant` and `std::tuple` are only partly supported.
- Swift cannot catch C++ exceptions: "the running program terminates with a fatal error".

ttnn reports errors by throwing. Through direct interop, one bad shape would kill the HTTP server. ttnn's headers are also C++20 (`CMAKE_CXX_STANDARD 20`, clang-20 toolchain files at v0.81.1). The shim confines that C++ to one library, `libotensix_tt.so`:
- It is built with clang-20 against tt-metal v0.81.1 via `find_package(TT-NN)` and `TTNN::TTNN`, as in `ttnn/examples/add/CMakeLists.txt` at that tag.
- Every function wraps its body in `try/catch(...)`, returns an `int32_t` status (0 means OK), and puts the message in `otx_last_error()`.

**Shim API.** Handles are opaque: `otx_dev*` wraps a `MeshDevice` and `otx_tensor*` wraps a heap `ttnn::Tensor`. There is one C function for each ttnn call tensix-runner makes, taken from a grep of `tensix_runner/`. At v0.81.1 these are plain C++ free functions, for example `ttnn::argmax(...)`, `ttnn::generic_op(io, ProgramDescriptor)` and `ttnn::operations::trace::begin_trace_capture(MeshDevice*, cq)`.

| Group | ttnn calls the shim wraps |
|---|---|
| Device | `open_mesh_device(id, l1_small, trace_region)`, `close_device`, `arch`, `compute_with_storage_grid_size`, `dram_grid_size`, `get_max_worker_l1_unreserved_size` |
| Tensors | `Tensor::from_span` (replaces `as_tensor`, `from_torch` and `to_device`; BFP4_B and BFP8_B need `float` input), `zeros`, `zeros_like`, `to_vector` (replaces `to_torch` and `from_device`), `copy_host_to_device_tensor`, `deallocate`, `dump_tensor_flatbuffer` and `load_tensor_flatbuffer` (packed-weight cache) |
| Layout and memory | `reshape` (logical and padded shape), `slice`, `concat`, `transpose`, `unsqueeze_to_4D`, `to_layout`, `to_memory_config`, `typecast`, `copy`, `interleaved_to_sharded`, `sharded_to_interleaved`, height-sharded `MemoryConfig` over a `CoreRangeSet` |
| Math | `linear` (compute config: fidelity, `math_approx_mode`, `fp32_dest_acc_en`, `packer_l1_acc`), `multiply` (SILU on input A), `add`, `rms_norm`, `gelu` (tanh), `silu`, `sigmoid`, `softplus`, `embedding`, `argmax`; later `topk` and `sampling` |
| Attention | `experimental::nlp_create_qkv_heads(_decode)`, `nlp_concat_heads(_decode)`, `rotary_embedding_hf`, `paged_fill_cache`, `paged_update_cache`, `transformer::scaled_dot_product_attention` (`SDPAProgramConfig`), `paged_scaled_dot_product_attention_decode` (sliding window) |
| Qwen3.5 only | `transformer::chunk_gated_delta_rule`, `fused_recurrent_gated_delta_rule` |
| Trace | `begin_trace_capture`, `end_trace_capture`, `execute_trace(blocking)`, `release_trace` |
| tensix-kernels (phase 3) | `generic_op(io, ProgramDescriptor)` with `KernelDescriptor::SourceType::SOURCE_CODE` and `CBDescriptor` |

That is about 45 functions. Qwen3 needs everything except the Qwen3.5-only group and gelu.

**What stays C++:**
- **Device kernels.** This covers ttnn's own ops and tensix-kernels' `.cpp` compute and dataflow kernels. tt-metal's JIT compiles them at first use with SFPI's "TT-enhanced RISC-V gcc" (https://github.com/tenstorrent/sfpi).
- **Why Swift can't replace them.** Embedded Swift targets plain bare-metal RISC-V (`riscv32-none-none-eabi`) through LLVM (https://swift.org/get-started/embedded/). LLVM has no SFPU instructions, and the kernels also depend on tt-metal's C++ compute and dataflow headers and firmware ABI. So no kernel moves to Swift.
- **The runtime.** Dispatch, the allocator and trace all stay in tt-metal, plus the shim itself.

**What moves to Swift in path B:**
- **Export loading.** Port `export.py`: mmap the safetensors and parse their JSON headers, read `quant4.json` formats, apply the `lm_head_tensor` and tie rules, and read one tensor at a time, never the whole model.
- **Packing.** Transpose each `[out, in]` matrix to `[in, out]`. Widen to f32 only the matrices that will be packed as BFP; embeddings and bf16 heads pass as bf16. Then call `otx_from_host`. After the first load, cache the packed tensors with `dump_tensor_flatbuffer`, so later loads are plain copies.
- **Tokenizer and chat template.** Use swift-transformers' Tokenizers, whose README says "Tokenization and Hub APIs support macOS, iOS, and Linux", with `applyChatTemplate` rendering through swift-jinja. Also port tensix-runner's stop-id rules, BOS rule and `Stream` hold-back logic (it waits on U+FFFD for incomplete characters).
- **Model code.** Port the Qwen3 graph, `PagedKV` and the RoPE tables (computed once at load) as sequences of shim calls.
- **Decode loop.** Run the first step eagerly, capture it, then each token is `copy_host_to_device` (id, position) → `execute_trace` → read one `u32`.
- **Sampling stays on the device.** Argmax first. Later, `ttnn::topk` + `ttnn::sampling(values, indices, k, p, temp, seed)`, which exists at v0.81.1.
- **Swift handles.** `struct Tensor: ~Copyable` frees in `deinit`, mirroring `ttnn.deallocate`. Ops take their inputs as `consuming` where tensix-runner frees them.
- **Threading.** All calls for one device run on one dedicated thread, through an actor with a custom `SerialExecutor`.

## 2. Facts checked on the web
- **Swift.**
  - 6.4 was released 2026-09-15, and 6.4.3 is the current toolchain. It installs on Linux x86_64 and aarch64 with swiftly (https://swift.org/blog/, https://www.swift.org/install/linux/).
  - 6.4 bridges C++20 `std::span` with Swift's `Span`, makes SwiftPM use Swift Build by default, and ships Subprocess 1.0 (https://swift.org/blog/swift-6.4-released/).
  - C++ interop status and limits are as quoted in §1 (https://swift.org/documentation/cxx-interop/status).
- **swift-transformers.**
  - 1.4.0 was released 2026-11-02 under Apache-2.0. Its README says Tokenizers and Hub support Linux.
  - Its `Package.swift` declares only iOS and macOS platforms and pulls in swift-jinja, swift-huggingface, swift-crypto and yyjson (https://github.com/huggingface/swift-transformers).
  - Fallback: DePasqualeOrg/swift-tokenizers lists Linux x86_64 and aarch64.
- **HTTP server.**
  - Hummingbird 2.29.0 was released 2026-11-19 under Apache-2.0. It is built on SwiftNIO's `NIOAsyncChannel` and structured concurrency (https://github.com/hummingbird-project/hummingbird/releases).
  - Vapor's newest GitHub release is 5.0.0-beta.5 (2026-12-01), still a beta.
  - Choice: Hummingbird.
- **Ollama's API.**
  - Native endpoints: `/api/generate`, `/api/chat`, `/api/tags`, `/api/show`, `/api/copy`, `/api/delete`, `/api/pull`, `/api/push`, `/api/embed`, `/api/ps`, `/api/version`, all on port 11434. Streams are one JSON object after another. `keep_alive` defaults to 5m, and `0` unloads (https://github.com/ollama/ollama/blob/main/docs/api.md).
  - OpenAI-compatible endpoints: `/v1/chat/completions`, `/v1/completions`, `/v1/models`, `/v1/models/{model}`, `/v1/embeddings`, `/v1/responses`. They do not support `n`, `logprobs`, `logit_bias` or `tool_choice` (https://docs.ollama.com/api/openai-compatibility).
  - Hugging Face names Ollama models as `hf.co/{user}/{repo}:{quant}` (https://huggingface.co/docs/hub/ollama).
  - Ollama is MIT-licensed. oTensix copies the API shapes, not its code.
- **Hugging Face Hub.** Checked on the public repo `Qwen/Qwen3-4B`:
  - `GET /api/models/{repo}/tree/{rev}` returns, for each file, `oid` (git blob SHA-1) and `size`. LFS files also get `lfs.oid` (SHA-256) and `xetHash`.
  - `GET /{repo}/resolve/{rev}/{path}` answers 302 with `x-repo-commit`, `x-linked-size` and `x-linked-etag`, which equals `lfs.oid` (https://huggingface.co/.well-known/openapi.md).
- **tt-metal churn.**
  - ttnn on PyPI: 0.81.1 (2026-10-24), 0.82.0 (2026-11-17), 0.83.0 (2026-11-25).
  - v0.83.0's release notes remove "past-due deprecated device, buffer, and profiler APIs", deprecate `CreateProgram()` and `TensorLayout::with_memory_config`, and move Metal 2.0 program APIs from experimental to stable (https://github.com/tenstorrent/tt-metal/releases).
  - I found no written C++ API stability policy.
  - At v0.81.1, `MeshProgramDescriptor` is still `experimental::`.
  - tensix-runner's installer already handles a layout change (the soc descriptor beside ttsim "before v0.83").

## 3. Package layout, store and server

**SwiftPM targets** (`swift-tools-version: 6.2`, strict concurrency):

| Target | Content |
|---|---|
| `otensix` (executable) | The CLI, with swift-argument-parser: `pull`, `run`, `serve`, `list`, `ps`, `rm`, `show`, `stop` |
| `OTStore` | Store, manifests, name resolution, Hugging Face client (AsyncHTTPClient 1.37.1), SHA-256 and SHA-1 (swift-crypto) |
| `OTPrompt` | Tokenizer, chat template, stop ids, `<think>` split, incremental detokenizer |
| `OTEngine` | `protocol Engine { load(ModelRef, Options); generate(ids, Params) -> AsyncThrowingStream<TokenEvent>; unload() }` |
| `OTWorkerEngine` | Path A: worker process, framing, cancel, health |
| `CTTNN` + `OTNativeEngine` | Path B: the module map for `otensix_tt.h`; Swift `Device` and `Tensor`, the Qwen3 graph, `PagedKV`, RoPE, trace |
| `OTScheduler` | One actor per chip: FIFO queue, keep-alive timers, state for `ps` |
| `OTServer` | Hummingbird routes, NDJSON and SSE encoders |
| `shim/` (CMake, not SwiftPM) | `otensix_tt.cpp`, built with clang-20 and libstdc++ against `TTNN::TTNN` |

**Model store** (`$OTENSIX_HOME`, default `~/.otensix`):
```
blobs/sha256-<hex>                          content-addressed files; partial/ for resumable .part files
manifests/hf.co/<org>/<repo>/<variant>.json {commit, files:[{path, sha256, size, git_oid}], pulled_at}
models/<org>/<repo>/<variant>/              symlinks into blobs: an export dir tensix-runner's Export() loads as is
cache/<manifest-sha256>/<arch>/             packed tensors (path B), dropped when ttnn's version changes
aliases.json                                "qwen3:4b" -> {repo: Xylolabs/Qwen3-4B-Tenstorrent-Tensix, variant: bfp4}
```

**Pull steps:**
1. Resolve the name: an alias, or `hf.co/<org>/<repo>:<variant>`.
2. Pin the commit with `GET /api/models/{repo}`, using its `sha` field.
3. List the tree at that commit and pick the folder that holds `quant4.json`, following tensix-runner's `_download_layout` rules.
4. Download each file with HTTP Range resume, hashing as it streams.
5. Check each file: an LFS file's SHA-256 against `lfs.oid` and its size. A small file's git blob SHA-1 (`"blob <size>\0"` + bytes) against `oid`.
6. Rename each finished file atomically. Write the manifest last.
7. `HF_TOKEN` handles gated repos. `/api/pull` streams `{status, digest, total, completed}`.
8. `rm` deletes the manifest and the `models/` links, then garbage-collects blobs no other manifest uses.

**Endpoints.** The default address is `127.0.0.1:11435`, so oTensix can run beside Ollama; `OTENSIX_HOST` changes it.

| Endpoint | Behavior |
|---|---|
| `GET /api/version`, `/api/tags`, `/api/ps`; `POST /api/show`, `/api/pull`; `DELETE /api/delete` | As in Ollama. `ps` adds `chip`, `max_seq` and `trace`. |
| `POST /api/chat`, `/api/generate` | NDJSON streams. `options.num_predict` maps to `max_new`, `num_ctx` to `max_seq` (rounded up to a multiple of 32, which reloads the model). Also `think` and `keep_alive`. |
| `GET /v1/models`, `/v1/models/{id}`; `POST /v1/chat/completions`, `/v1/completions` | SSE ending with `data: [DONE]`. `stream_options.include_usage`, `max_tokens`, `stop` (string stops matched on the detokenized text). |
| Not supported at first | Embeddings, tools, images, `response_format`, `n>1`, logprobs. These return a 400 that names the field. |

**Sampling.**
- Phase 1 is greedy only, because that is what tensix-runner does.
- A request with `temperature > 0` is either served greedily, with `"sampling":"greedy"` in the response, or refused when `--strict-sampling` is set.

**Concurrency:**
- One model per chip. Each `device_id` gets its own worker or native engine. A request waits in its chip's FIFO queue.
- Client disconnects send `cancel`. After `keep_alive` the model unloads.
- Batching (phase 3): decode rows already fill a 32-row tile, and tensix-runner's verify runs T rows as T users of one page table. Batching builds on that:
  - Give each request its own blocks in a shared `PagedKV` pool, with page table `[users, blocks]` and a per-user `cur_pos`.
  - Prefill one request at a time, and decode up to 32 users per step.
  - Use one trace at a fixed user count, with idle users pointed at a scratch block.

**Keeping the host minimal:**
- Per token, the host does only these things: tokenize the prompt once; send ids and positions to the device; replay the trace; read back one `u32` per user; detokenize; handle I/O.
- Embedding, RoPE rows, the head, argmax and later sampling all run on the device, as in tensix-runner's AGENTS.md rule.
- Path B adds three more limits: no Python or torch; host memory bounded by the largest single matrix during load; and no per-token allocation in the Swift loop.
- Path B could also run on aarch64 hosts, since tt-metal v0.81.1 ships an aarch64 clang-20 toolchain file. This has not been tried.

## 4. Phased plan

**Phase 1: path A CLI and server with Qwen3-4B and Qwen3-8B (about 3 to 4 engineer-weeks)**
- Store and pull: 1 week. Worker and IPC: 1 week. Server and streaming: 1 week. CLI and checks: 0.5 to 1 week.
- **Check 1, pull:** pull both exports and verify every hash. A corrupted byte must be detected and re-fetched.
- **Check 2, tokenizer parity:** Swift's rendered prompts and token ids must equal the worker's `render` and `encode` over a fixed corpus (multilingual text, emoji, `think` on and off).
- **Check 3, token ids:** on ttsim (`TT_METAL_SIMULATOR`, slow dispatch, Blackhole and Wormhole), `otensix run` must give the same ids as `tensix-runner run`. Use short runs of 4 to 8 tokens because the simulator is slow.
- **Check 4, server:** `curl` and the OpenAI Python client against both API styles, streaming and not. Cancel on disconnect. Two concurrent requests queue.
- **On a card, when one is available:** repeat check 3 with `--trace`, which needs a card.

**Phase 2: C shim and Swift decode loop for Qwen3 (about 6 to 8 weeks)**
- Shim and build: 2 weeks. Swift wrappers, loader and packed cache: 2 weeks. Qwen3 graph, `PagedKV`, RoPE and trace: 2 weeks. Parity runs: 1 to 2 weeks.
- **Check 1, token ids:** the native engine's ids must equal path A's ids on ttsim Blackhole and Wormhole (eager) for N prompts.
- **Check 2, packed weights:** every packed matrix must read back bit-exact, the same check as tensix-runner's `check --device`.
- **Check 3, host CPU:** compare process CPU per generated token (`getrusage`) and the number of ttnn calls per token, Swift against Python, same prompt. **This has to run on a card.** ttsim runs inside the host process, so its CPU time is mostly the simulator's, and traces do not run on it at all.

**Phase 3: more models and batching (about 8 to 12 weeks)**
- **Models:**
  - Gemma 4 E2B and E4B: 2 to 3 weeks.
  - Qwen3.5 with its gated-delta ops: 3 weeks. Blackhole only, as in tensix-runner.
  - Each new model must pass `tensix-runner pcc` before it is ported, and must match path A's ids after.
- **Sampling:** on-device top-k and top-p via `ttnn::topk` and `ttnn::sampling`, with the seed passed through. 1 week, with the op's limits checked on ttsim first.
- **Batching:** as in §3, 3 to 4 weeks. Check: each user's ids equal a solo run.
- **Optional:** port tensix-kernels' `ProgramDescriptor` builders (Python, for example `dense_reader/linear.py`) to Swift over `generic_op`. The kernel `.cpp` sources stay as they are.

## 5. Risks
- **No card yet.** tensix-runner and tensix-kernels have run on ttsim v1.16.0 only, and `--trace` has never run. Path B's main per-token path (trace replay) and every host-CPU comparison wait for a card. Until then, `--trace` is labeled experimental.
- **ttnn churn.** 0.81.1 → 0.83.0 removed and deprecated host APIs within about a month, and I found no C++ stability policy.
  - Mitigation: pin v0.81.1, matching tensix-runner. Keep every ttnn call inside the shim, so the Swift side does not change.
  - CI builds the shim against both the pinned tag and the newest tag, so breaks show up early.
  - The shim must use the same compiler and C++ standard library (clang-20, libstdc++) as the tt-metal build.
  - Whether the ttnn wheel ships C++ headers and a CMake config is unchecked. Plan to build tt-metal from source.
- **Swift C++ interop gaps.** No exception catching, partial `std::variant`, limited templates. The C shim avoids all of these.
  - swift-transformers declares only Apple platforms in `Package.swift`, and its Linux claim comes from the README and Swift Package Index builds.
  - Fallbacks: the parity check in phase 1 gates releases, then swift-tokenizers, then HF's Rust tokenizers behind a C ABI.
- **ttsim limits.** Slow dispatch only, no traces, no SFPLOADMACRO (`TT_METAL_DISABLE_SFPLOADMACRO=1`). The Wormhole simulator also needs bf16 matmul accumulation (`ops.bf16_matmul`), and Qwen3.5's ops stop on it. Full 8B runs on ttsim may be too slow, so run it on a layer subset or on a card.
- **Python worker footprint (path A).** It needs Python 3.12, the x86_64-only ttnn wheel and torch. This is accepted for phase 1 and removed in path B.
- **Licensing and process.**
  - oTensix is Apache-2.0. Its dependencies (swift-transformers, swift-jinja, Hummingbird, SwiftNIO, AsyncHTTPClient, swift-argument-parser, swift-crypto) are all Apache-2.0, checked on GitHub. Ollama is MIT, and only its API shapes are copied, without implying any affiliation.
  - Follow tensix-runner's DEVELOPMENT.md and ORIGINS.md:
    - a reviewed spec per change, and a clean checkout with only the pinned upstream and ttsim;
    - one ORIGINS row per file. Swift ports of tensix-runner files are "adapted" (Xylolabs, Apache-2.0, at a named commit). A shim that follows a tt-metal file is "ours, follows tt-metal", keeps Tenstorrent's SPDX lines and is named in NOTICE;
    - a line and token comparison against upstream before each push;
    - signed commits.

**Sources:** swift.org/blog/swift-6.4-released, swift.org/documentation/cxx-interop/status, swift.org/install/linux, swift.org/get-started/embedded, github.com/huggingface/swift-transformers, github.com/hummingbird-project/hummingbird/releases, github.com/ollama/ollama/blob/main/docs/api.md, docs.ollama.com/api/openai-compatibility, huggingface.co/docs/hub/ollama, huggingface.co/.well-known/openapi.md, github.com/tenstorrent/tt-metal/releases (v0.83.0), tt-metal v0.81.1 (`ttnn/examples/add`, `ttnn/cpp/ttnn/operations/{trace,generic/generic_op,reduction/sampling/sampling}.hpp`, `ttnn/api/ttnn/tensor/{tensor,serialization}.hpp`, `cmake/*clang-20*`), github.com/tenstorrent/sfpi, pypi.org/pypi/ttnn/json.
