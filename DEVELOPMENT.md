# How oTensix is developed

oTensix is written for Tenstorrent Tensix NPUs from Tenstorrent's open software stack and public documentation only.

## What is used

- **Upstream code and tools:** tt-metal and TT-NN at the version this repository pins (v0.81.1; the native engine's
  C library is built against it from source), the ttsim simulator (v1.16.0), and Tenstorrent's public documentation
  and community answers.
- **tensix-runner** ([XylolabsInc/tensix-runner](https://github.com/XylolabsInc/tensix-runner), Apache-2.0): the
  worker engine runs it unchanged, and the native engine's export loader and Qwen3 code are ports of its Python code.
  Each ported file names its source file and commit in its header and is listed as adapted in
  [ORIGINS.md](ORIGINS.md).
- **Swift packages:** the packages pinned in `Package.swift` (swift-argument-parser, AsyncHTTPClient, swift-crypto,
  Hummingbird, swift-subprocess, swift-log, swift-transformers and swift-jinja), used as dependencies, not copied.
- **API documentation:** the public documentation of the Ollama, OpenAI and Hugging Face Hub APIs, for the shapes of
  requests and responses. No code from these projects is included.

## What is not used

While code for this repository is developed, nothing is used from any hardware vendor other than Tenstorrent's open
releases: no other vendor's SDK, source code, documentation, test facility or hardware. Values that depend on a device
(the compute grid, DRAM banks, L1 size) are read from the device at run time; other defaults are generic or chosen on
ttsim.

## How a change is made

1. A written specification of the change: the design, data layout, API and the checks that must pass. The overall
   plan is [docs/design.md](docs/design.md).
2. The change is implemented in a checkout of this repository, with the pinned upstream release, tensix-runner and
   ttsim beside it.
3. The change runs on ttsim through the checks its specification names. For model code, the check is that the native
   engine generates the same token ids as the worker engine, and the worker engine the same ids as
   `tensix-runner run`, for the same export and prompt.
4. Every file carries an SPDX license header, and its origin is recorded in [ORIGINS.md](ORIGINS.md).
5. Each commit is reviewed for third-party content before it is published, including a token comparison against code
   we may not use. Commits are signed.

## Before the first public release

oTensix was developed in a private repository from 2026-12-03. Every commit in its history was reviewed for
third-party content before the repository was published, and the complete tree was compared token by token against
code we may not use.
