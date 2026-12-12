# Origins

## Classes

- **ours**: written for this repository.
- **adapted**: ported from a public repository under its declared license; the "Source" column names the file and
  commit, and the file's header says the same.

14 files are adapted, all from Xylolabs' own [tensix-runner](https://github.com/XylolabsInc/tensix-runner)
(Apache-2.0): Swift ports of its export loader, weight packing, paged KV cache, RoPE tables, Qwen3 model code and
greedy loop, and of its rule for choosing an export folder. No file follows or copies a tt-metal file. The code calls
the public C++ API of TT-NN and tt-metalium (in `shim/`) and the public APIs of the Swift packages in `Package.swift`.

## Files

One row per tracked file, except `LICENSE` (the text of the Apache License, Version 2.0), `NOTICE` and this file.
"Lines compared" counts the lines of 30 or more characters (whitespace-normalized), every line
counted, duplicates included; "Lines in tt-metal" counts those also found in the tt-metal tree described below.

| File | Class | Source | Lines compared | Lines in tt-metal | Notes |
|---|---|---|---|---|---|
| `.gitignore` | ours |  | 0 | 0 | ignore patterns |
| `MODELS.md` | ours |  | 95 | 0 | the full list of models with short names, chips and checks |
| `Package.resolved` | ours |  | 113 | 0 | dependency versions, written by SwiftPM |
| `Package.swift` | ours |  | 37 | 1 | package manifest |
| `README.md` | ours |  | 64 | 0 | documentation |
| `Sources/CTTNN/include/module.modulemap` | ours |  | 1 | 1 | module map of the C library's header |
| `Sources/CTTNN/include/otensix_tt.h` | ours |  | 94 | 1 | the C library's API |
| `Sources/CTTNN/runtime.c` | ours |  | 88 | 1 | loads `libotensix_tt` with `dlopen` |
| `Sources/CZlib/module.modulemap` | ours |  | 1 | 1 | system zlib module |
| `Sources/CZlib/shim.h` | ours |  | 1 | 1 | system zlib header import |
| `Sources/OTEngine/Audio.swift` | ours |  | 35 | 1 | audio requests, results and errors |
| `Sources/OTEngine/Embedding.swift` | ours |  | 98 | 1 | text embedding types and export validation |
| `Sources/OTEngine/Forecast.swift` | ours |  | 13 | 1 | forecast request and result types of the Engine protocol |
| `Sources/OTEngine/ForecastFeatureUnavailable.swift` | ours |  | 7 | 1 | error for a worker without the forecast feature |
| `Sources/OTEngine/HostConfiguration.swift` | ours |  | 184 | 1 | config.json reading and writing and the host's worker-command rule |
| `Sources/OTEngine/ImageFeatureUnavailable.swift` | ours |  | 7 | 1 | worker image feature error |
| `Sources/OTEngine/ImageGeneration.swift` | ours |  | 58 | 1 | image generation types and validation |
| `Sources/OTEngine/JSONFields.swift` | ours |  | 58 | 1 | raw JSON field validation |
| `Sources/OTEngine/OTEngine.swift` | ours |  | 96 | 1 |  |
| `Sources/OTNativeEngine/Device.swift` | ours |  | 49 | 1 |  |
| `Sources/OTNativeEngine/DeviceThread.swift` | ours |  | 21 | 1 |  |
| `Sources/OTNativeEngine/Export.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/export.py` at `110f707`, Apache-2.0 | 62 | 1 |  |
| `Sources/OTNativeEngine/ExportMetadata.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/export.py` at `110f707`, Apache-2.0 | 52 | 1 |  |
| `Sources/OTNativeEngine/NativeEngine.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/generate.py` (the greedy loop) at `110f707`, Apache-2.0 | 103 | 1 |  |
| `Sources/OTNativeEngine/NativeEngineError.swift` | ours |  | 11 | 1 |  |
| `Sources/OTNativeEngine/Packing.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/weights.py`, `tensix_runner/models/qwen3.py` at `110f707`, Apache-2.0 | 34 | 1 |  |
| `Sources/OTNativeEngine/PagedKV.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/kv.py` at `110f707`, Apache-2.0 | 21 | 1 |  |
| `Sources/OTNativeEngine/Qwen3.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/models/qwen3.py`, `tensix_runner/ops.py` at `110f707`, Apache-2.0 | 43 | 1 |  |
| `Sources/OTNativeEngine/Qwen3Config.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/models/qwen3.py` at `110f707`, Apache-2.0 | 41 | 1 |  |
| `Sources/OTNativeEngine/Qwen3Layer.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/models/qwen3.py`, `tensix_runner/ops.py` at `110f707`, Apache-2.0 | 65 | 1 |  |
| `Sources/OTNativeEngine/Qwen3Ops.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/ops.py`, `tensix_runner/models/qwen3.py` at `110f707`, Apache-2.0 | 23 | 1 |  |
| `Sources/OTNativeEngine/Qwen3Weights.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/ops.py`, `tensix_runner/models/qwen3.py` at `110f707`, Apache-2.0 | 32 | 1 |  |
| `Sources/OTNativeEngine/Rope.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/rope.py` at `110f707`, Apache-2.0 | 29 | 1 |  |
| `Sources/OTNativeEngine/Safetensors.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/export.py` at `110f707`, Apache-2.0 | 65 | 1 |  |
| `Sources/OTNativeEngine/SafetensorsMapping.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/export.py` at `110f707`, Apache-2.0 | 20 | 1 |  |
| `Sources/OTNativeEngine/Tensor.swift` | ours |  | 17 | 1 |  |
| `Sources/OTNativeEngine/TensorAttention.swift` | ours |  | 74 | 1 |  |
| `Sources/OTNativeEngine/TensorLayout.swift` | ours |  | 86 | 1 |  |
| `Sources/OTNativeEngine/TensorMath.swift` | ours |  | 53 | 1 |  |
| `Sources/OTNativeEngine/TensorUpload.swift` | ours |  | 22 | 1 |  |
| `Sources/OTPrompt/ChatTemplateSource.swift` | ours |  | 26 | 1 |  |
| `Sources/OTPrompt/ImagePrompt.swift` | ours |  | 31 | 1 | image chat template parts and token validation |
| `Sources/OTPrompt/IncrementalDetokenizer.swift` | ours |  | 19 | 1 | behaves as tensix-runner's text stream (holds back incomplete UTF-8) |
| `Sources/OTPrompt/OTPrompt.swift` | ours |  | 35 | 1 |  |
| `Sources/OTPrompt/PromptTemplate.swift` | ours |  | 86 | 1 | behaves as tensix-runner's chat template and BOS rules |
| `Sources/OTPrompt/StopConfiguration.swift` | ours |  | 22 | 1 | behaves as tensix-runner's stop-id rules |
| `Sources/OTPrompt/ThinkSplitter.swift` | ours |  | 22 | 1 |  |
| `Sources/OTScheduler/Audio.swift` | ours |  | 22 | 1 | audio scheduler requests and install identity |
| `Sources/OTScheduler/Chip.swift` | ours |  | 624 | 1 |  |
| `Sources/OTScheduler/Embedding.swift` | ours |  | 16 | 1 | embedding scheduling and context limits |
| `Sources/OTScheduler/KeepAlive.swift` | ours |  | 40 | 1 |  |
| `Sources/OTScheduler/OTScheduler.swift` | ours |  | 165 | 1 |  |
| `Sources/OTServer/Audio.swift` | ours |  | 192 | 1 | OpenAI-style audio routes |
| `Sources/OTServer/Embedding.swift` | ours |  | 70 | 1 | Ollama and OpenAI text embeddings routes |
| `Sources/OTServer/Forecast.swift` | ours |  | 141 | 1 | POST /api/forecast |
| `Sources/OTServer/Generation.swift` | ours |  | 101 | 1 |  |
| `Sources/OTServer/GenerationInput.swift` | ours |  | 42 | 1 |  |
| `Sources/OTServer/HTTPResponse.swift` | ours |  | 80 | 1 |  |
| `Sources/OTServer/ImageGeneration.swift` | ours |  | 70 | 1 | OpenAI image generation route |
| `Sources/OTServer/ImageInput.swift` | ours |  | 29 | 1 | request image decoding |
| `Sources/OTServer/Models.swift` | ours |  | 68 | 1 |  |
| `Sources/OTServer/OTServer.swift` | ours |  | 50 | 1 |  |
| `Sources/OTServer/OllamaGeneration.swift` | ours |  | 25 | 1 |  |
| `Sources/OTServer/OpenAIGeneration.swift` | ours |  | 58 | 1 |  |
| `Sources/OTServer/Pull.swift` | ours |  | 17 | 1 |  |
| `Sources/OTServer/RequestBodies.swift` | ours |  | 112 | 1 |  |
| `Sources/OTServer/RequestFields.swift` | ours |  | 71 | 1 |  |
| `Sources/OTServer/RequestFiles.swift` | ours |  | 50 | 1 | temporary image and audio storage |
| `Sources/OTServer/ServerAddress.swift` | ours |  | 20 | 1 |  |
| `Sources/OTServer/ServerContext.swift` | ours |  | 28 | 1 |  |
| `Sources/OTServer/StopMatcher.swift` | ours |  | 13 | 1 |  |
| `Sources/OTServer/StreamingResponse.swift` | ours |  | 42 | 1 |  |
| `Sources/OTServer/TranscriptionForm.swift` | ours |  | 64 | 1 | multipart transcription request parsing |
| `Sources/OTStore/BlobStore.swift` | ours |  | 80 | 1 |  |
| `Sources/OTStore/DefaultAliases.swift` | ours |  | 109 | 1 |  |
| `Sources/OTStore/ExportLayout.swift` | adapted | Xylolabs' tensix-runner, `tensix_runner/cli.py` (variant selection) at `eca497a` and `11b349c`, Apache-2.0 | 72 | 1 |  |
| `Sources/OTStore/HubClient.swift` | ours |  | 106 | 1 |  |
| `Sources/OTStore/Manifest.swift` | ours |  | 31 | 1 |  |
| `Sources/OTStore/ModelDetails.swift` | ours |  | 54 | 1 |  |
| `Sources/OTStore/ModelName.swift` | ours |  | 37 | 1 |  |
| `Sources/OTStore/OTStore.swift` | ours |  | 212 | 1 |  |
| `Sources/OTStore/StoreFiles.swift` | ours |  | 77 | 1 |  |
| `Sources/OTStore/StoreTransaction.swift` | ours |  | 114 | 1 |  |
| `Sources/OTWorkerEngine/CommandRunner.swift` | ours |  | 88 | 1 | child process runner with a time limit and an output tail |
| `Sources/OTWorkerEngine/FrameCodec.swift` | ours |  | 97 | 1 |  |
| `Sources/OTWorkerEngine/ImagePNG.swift` | ours |  | 83 | 1 | PNG validation |
| `Sources/OTWorkerEngine/OTWorkerEngine.swift` | ours |  | 627 | 2 |  |
| `Sources/OTWorkerEngine/WorkerAudio.swift` | ours |  | 4 | 1 | audio request state in the worker engine |
| `Sources/OTWorkerEngine/WorkerCheck.swift` | ours |  | 56 | 1 | the worker start-up check |
| `Sources/OTWorkerEngine/WorkerConfiguration.swift` | ours |  | 79 | 1 | worker Python and worker command resolution |
| `Sources/OTWorkerEngine/WorkerEmbedding.swift` | ours |  | 62 | 1 | worker embedding frames and FP32 validation |
| `Sources/OTWorkerEngine/WorkerEngineError.swift` | ours |  | 26 | 1 |  |
| `Sources/OTWorkerEngine/WorkerForecast.swift` | ours |  | 4 | 1 | forecast frames of the worker engine |
| `Sources/OTWorkerEngine/WorkerGeneration.swift` | ours |  | 10 | 1 |  |
| `Sources/OTWorkerEngine/WorkerImage.swift` | ours |  | 69 | 1 | image generation frames and progress |
| `Sources/OTWorkerEngine/WorkerInput.swift` | ours |  | 18 | 1 | worker command queue and fatal input latch |
| `Sources/OTWorkerEngine/WorkerMessages.swift` | ours |  | 134 | 1 |  |
| `Sources/OTWorkerEngine/WorkerProcess.swift` | ours |  | 79 | 1 |  |
| `Sources/OTWorkerEngine/WorkerProcessGroup.swift` | ours |  | 17 | 1 |  |
| `Sources/otensix/Audio.swift` | ours |  | 65 | 1 | otensix transcribe and speak |
| `Sources/otensix/Embed.swift` | ours |  | 41 | 1 | otensix embed |
| `Sources/otensix/Forecast.swift` | ours |  | 35 | 1 | otensix forecast |
| `Sources/otensix/ForecastCSV.swift` | ours |  | 103 | 1 | forecast CSV input and output |
| `Sources/otensix/Image.swift` | ours |  | 37 | 1 | otensix image |
| `Sources/otensix/List.swift` | ours |  | 9 | 1 |  |
| `Sources/otensix/Otensix.swift` | ours |  | 12 | 1 |  |
| `Sources/otensix/PS.swift` | ours |  | 31 | 1 |  |
| `Sources/otensix/Pull.swift` | ours |  | 18 | 1 |  |
| `Sources/otensix/Remove.swift` | ours |  | 6 | 1 |  |
| `Sources/otensix/Run.swift` | ours |  | 122 | 1 |  |
| `Sources/otensix/RunInterrupts.swift` | ours |  | 56 | 1 |  |
| `Sources/otensix/RunOutput.swift` | ours |  | 41 | 1 |  |
| `Sources/otensix/Serve.swift` | ours |  | 63 | 1 |  |
| `Sources/otensix/ServeFakeEngine.swift` | ours |  | 71 | 1 | an engine without a device, for server checks |
| `Sources/otensix/Setup.swift` | ours |  | 69 | 1 | otensix setup: installs the pinned tensix-runner and saves its Python |
| `Sources/otensix/Show.swift` | ours |  | 15 | 1 |  |
| `Sources/otensix/Stop.swift` | ours |  | 6 | 1 |  |
| `Sources/otensix/Table.swift` | ours |  | 7 | 1 |  |
| `Sources/otensix/WorkerLog.swift` | ours |  | 22 | 1 |  |
| `assets/hero-dark.svg` | ours |  | 30 | 0 | banner, dark theme |
| `assets/hero-light.svg` | ours |  | 30 | 0 | banner, light theme |
| `docs/design.md` | ours |  | 140 | 0 | design and plan |
| `shim/CMakeLists.txt` | ours |  | 15 | 2 | builds `libotensix_tt` against `TTNN::TTNN` |
| `shim/attention.cpp` | ours |  | 106 | 6 |  |
| `shim/check.c` | ours |  | 333 | 8 | self-check of the C library on a device or ttsim |
| `shim/graph.cpp` | ours |  | 29 | 4 |  |
| `shim/layout.cpp` | ours |  | 118 | 9 |  |
| `shim/math.cpp` | ours |  | 59 | 8 |  |
| `shim/otensix_tt.cpp` | ours |  | 33 | 4 |  |
| `shim/otensix_tt_internal.hpp` | ours |  | 14 | 4 |  |
| `shim/tensor.cpp` | ours |  | 83 | 10 |  |
| `shim/trace.cpp` | ours |  | 19 | 1 |  |
| `tests/audio.sh` | ours |  | 338 | 4 | CLI and HTTP audio checks |
| `tests/embed.sh` | ours |  | 464 | 4 | embedding route, CLI, protocol and scheduler checks |
| `tests/image.sh` | ours |  | 772 | 5 | image route, CLI, protocol and scheduler checks |
| `tests/image_output_gate.c` | ours |  | 47 | 1 | macOS gates for CLI output and worker lifecycle checks |
| `tests/image_worker_input.swift` | ours |  | 13 | 1 | worker write acceptance and discard checks |
| `tests/release.sh` | ours |  | 496 | 9 | release and reload checks |
| `tests/release_interleavings.swift` | ours |  | 334 | 1 | scheduler release and reload races driven by a controlled engine |
| `tests/serve-shutdown.sh` | ours |  | 90 | 4 | serve signal and worker shutdown checks |
| `tests/settings.sh` | ours |  | 126 | 5 | keep-alive and worker start timeout checks |
| `tests/stop-configuration.sh` | ours |  | 77 | 4 | tokenizer EOS stop-ID checks |
| `tests/stub_speech_worker.py` | ours |  | 74 | 2 | protocol 1 worker for audio checks |
| `tests/stub_worker.py` | ours |  | 436 | 7 | protocol 1 worker for shutdown, settings, stop-ID and release checks |

## Method

The audio change updates the normalized line counts for its files. The tt-metal overlap
column records the earlier comparison runs.


All counts are from a run on 2026-12-04 over the files of this tree, against tt-metal v0.81.1 (the version this
repository pins: the 24,536 text files git tracks in its source checkout at tag `v0.81.1`)
and tensix-runner at `110f707` (50 text files).
`README.md` and `Sources/OTStore/DefaultAliases.swift` were counted again on 2026-12-05 after each change to the
Models table and the short names, the same way.
`Sources/OTPrompt/OTPrompt.swift`, `Sources/OTPrompt/PromptTemplate.swift` and `Sources/otensix/Run.swift` were
counted again on 2026-12-05 after the raw-prompt BOS fix, the same way.
`README.md` and `Sources/OTStore/DefaultAliases.swift` were counted again on 2026-12-05 after expanding the Models table and aliases.
`README.md`, `Sources/OTStore/DefaultAliases.swift`, `Sources/OTStore/ExportLayout.swift` and
`Sources/OTStore/ModelDetails.swift` were counted again on 2026-12-05 after the second Models table expansion
and the changes for exports without a quantization manifest.
`README.md`, `MODELS.md`, `Sources/OTPrompt/PromptTemplate.swift` and `Sources/OTStore/DefaultAliases.swift`
were counted again on 2026-12-06 after adding Qwen4-35B-A3B and the latest model aliases and handling
Jinja `for call in` loop variables in `PromptTemplate.swift`.
`Package.swift`, the eight `Sources/` files changed for the serve shutdown fix and the two files in `tests/` were
counted on 2026-12-07, the same way.
`README.md`, the nine `Sources/` files changed for the keep-alive and worker start timeout settings,
`tests/settings.sh` and `tests/stub_worker.py` were counted on 2026-12-07, the same way.
`Sources/OTPrompt/OTPrompt.swift`, `Sources/OTPrompt/PromptTemplate.swift`, `tests/stop-configuration.sh` and
`tests/stub_worker.py` were counted again on 2026-12-07 after the tokenizer end-token fix, the same way.
`README.md` was counted again on 2026-12-12 after the pointer to the TT-QuietBox 2 results, the same way.
`README.md`, `Package.swift`, the thirteen `Sources/` files changed for released and reloading models, `tests/release.sh`,
`tests/release_interleavings.swift` and `tests/stub_worker.py` were counted on 2026-12-08, the same way.
`README.md`, the files changed or added for embeddings in `Sources/` and `tests/` were counted on 2026-12-08
after that change, the same way.
The files changed or added for audio (transcription and speech) were counted on 2026-12-08 after that change, the
same way.
The files changed or added for image generation (`otensix image` and `POST /v1/images/generations`) were counted on
2026-12-11 after that change, the same way.

1. **Line comparison.** Of 10,093 lines compared, 202 are found in tt-metal's tree and 1 in
   tensix-runner's. The lines found are SPDX license lines, `#include` lines of TT-NN and tt-metalium headers, calls
   of public APIs, fields of TT-NN's compute configuration and loop headers.
2. **Tokens.** Each of the 90 `.swift`, `.c`, `.h`, `.cpp`, `.hpp`, module map and CMake files was
   compared with every Python, C, C++, CUDA, CMake, shell and Swift file of the same trees
   (20,854 in tt-metal, 39 in tensix-runner) as a set of distinct
   10-token sequences, comments dropped. At most 6.37 % of a file's distinct sequences occur in any one
   tt-metal file (`shim/math.cpp`, closest to `tt-train/sources/ttml/core/ttnn_all_includes.hpp`, through `#include` lines and TT-NN names); 6 files
   reach 2.5 % or more, all in `shim/`. Among the Swift files with 50 or more lines compared, the highest is
   0.27 % (`Sources/OTNativeEngine/Qwen3Layer.swift`). No file shares a 10-token sequence with tensix-runner's
   Python files (0.00 %); the adapted files name their sources in their headers.

Apart from the files adapted from tensix-runner, no code of another project is included. The model weights are
downloaded at run time from Hugging Face under the licenses their model cards declare.
