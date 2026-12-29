# Models

Use `otensix pull hf.co/Xylolabs/<repo>:<folder>` to pull an export by its Hub folder. `otensix setup` installs the
tensix-runner commit that serves these exports. For Qwen4-35B-A3B, Qwen3.6-35B-A3B and Qwen-AgentWorld-35B-A3B, pass
`--kernels /path/to/tensix-kernels` to `otensix run` or `otensix serve`. Qwen4-35B-A3B takes about ten minutes to load at
every start, the other two less than two minutes.

| Model | Short name | Engines | Chips | Check |
|---|---|---|---|---|
| Qwen4-35B-A3B | `qwen4:35b`, `qwen4:35b-a3b` | worker | Blackhole | works on hardware |
| Qwen3-0.6B | `qwen3:0.6b` | worker | Wormhole, Blackhole | full model, Blackhole and Wormhole |
| Qwen3-1.7B | `qwen3:1.7b` | worker | Wormhole, Blackhole | full model, Blackhole and Wormhole |
| Qwen3-4B | `qwen3:4b` | worker | Wormhole, Blackhole | pcc, Blackhole and Wormhole |
| Qwen3-4B-Base | `qwen3-base:4b` | worker | Wormhole, Blackhole | shares Qwen3-4B's check |
| Qwen3-4B-SafeRL | `qwen3-saferl:4b` | worker | Wormhole, Blackhole | shares Qwen3-4B's check |
| Qwen3-4B-Instruct-2507 | `qwen3-instruct:4b` | worker | Blackhole | layers, Blackhole |
| Qwen3-4B-Thinking-2507 | `qwen3-thinking:4b` | worker | Blackhole | shares Qwen3-4B-Instruct-2507's layers check |
| Qwen3-8B | `qwen3:8b` | worker | Wormhole, Blackhole | pcc, Blackhole and Wormhole |
| Qwen3-8B-Base | `qwen3-base:8b` | worker | Wormhole, Blackhole | shares Qwen3-8B's check |
| Qwen3-14B | `qwen3:14b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| Qwen3-32B | `qwen3:32b` | worker | Blackhole | layers, Blackhole |
| Qwen3-VL | `qwen3-vl:4b`, `qwen3-vl:8b` | worker | Blackhole | layers, Blackhole |
| InternVL3.5-8B | `internvl3.5:8b` | worker | Wormhole, Blackhole | shares Qwen3-8B's check |
| Sophon-Realtime-4B-Flash | `sophon-realtime:4b` | worker | Blackhole | layers, Blackhole |
| Cosmos3-Nano | `cosmos3:nano` | worker | Blackhole | layers, Blackhole |
| Qwen3.5-0.8B | `qwen3.5:0.8b` | worker | Blackhole | full model, Blackhole |
| Qwen3.5-2B | `qwen3.5:2b` | worker | Blackhole | full model, Blackhole |
| Qwen3.5-4B | `qwen3.5:4b` | worker | Blackhole | full model, Blackhole |
| Qwen3.5-4B-Base | `qwen3.5-base:4b` | worker | Blackhole | shares Qwen3.5-4B's full model check |
| Qwen3.5-9B | `qwen3.5:9b` | worker | Blackhole | layers, Blackhole |
| Qwen3.5-9B-Base | `qwen3.5-base:9b` | worker | Blackhole | shares Qwen3.5-9B's layers check |
| Sico-GUI-0.8B | `sico-gui:0.8b` | worker | Blackhole | layers, Blackhole |
| Sico-GUI-2B | `sico-gui:2b` | worker | Blackhole | layers, Blackhole |
| Sico-GUI-4B | `sico-gui:4b` | worker | Blackhole | layers, Blackhole |
| Sico-GUI-9B | `sico-gui:9b` | worker | Blackhole | shares Ornith-1.5-9B's layers check |
| Qwen3.5-27B | `qwen3.5:27b` | worker | Blackhole | layers, Blackhole |
| Qwen3.8-27B | `qwen3.8:27b` | worker | Blackhole | layers, Blackhole |
| Qwen3.6-27B | `qwen3.6:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| AREX-2 | `arex-2:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| Arete-27B | `arete:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| clef | `clef:27b` | worker | Blackhole | shares Qwen3.8-27B's layers check |
| Ornith-1.5-9B | `ornith1.5:9b` | worker | Blackhole | layers, Blackhole |
| clef-flash | `clef-flash:9b` | worker | Blackhole | shares Ornith-1.5-9B's layers check |
| DaisyRose-27B | `daisyrose:27b` | worker | Blackhole | shares Qwen3.5-27B's layers check |
| clairic | `clairic:27b` | worker | Blackhole | shares Qwen3.5-27B's layers check |
| clairic-flash | `clairic-flash:9b` | worker | Blackhole | shares Qwen3.5-9B's layers check |
| Qwen3.6-35B-A3B | `qwen3.6:35b-a3b` | worker | Blackhole | works on hardware |
| Surogate3.7-35B-A3B | `surogate3.7:35b-a3b` | worker | Blackhole | shares Qwen3.6-35B-A3B's layers check |
| Ornith-1.5-35B-A3B | `ornith1.5:35b-a3b` | worker | Blackhole | shares Qwen3.6-35B-A3B's layers check |
| gemma-4-E2B | `gemma4:e2b` | worker | Wormhole, Blackhole | full model, Blackhole and Wormhole |
| gemma-4-E2B-it | `gemma4-it:e2b` | worker | Wormhole, Blackhole | shares gemma-4-E2B's full model check |
| gemma-4-E2B-it-qat-q4_0-unquantized | `gemma4-it-qat:e2b` | worker | Wormhole, Blackhole | shares gemma-4-E2B's full model check |
| gemma-4-E4B | `gemma4:e4b` | worker | Wormhole, Blackhole | full model on Blackhole, layers on Wormhole |
| gemma-4-E4B-it | `gemma4-it:e4b` | worker | Wormhole, Blackhole | shares gemma-4-E4B's check |
| gemma-4-E4B-it-qat-q4_0-unquantized | `gemma4-it-qat:e4b` | worker | Wormhole, Blackhole | shares gemma-4-E4B's check |
| gemma-4-12B | `gemma4:12b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| gemma-4-12B-it | `gemma4-it:12b` | worker | Wormhole, Blackhole | shares gemma-4-12B's layers check |
| gemma-4-12B-it-qat-q4_0-unquantized | `gemma4-it-qat:12b` | worker | Wormhole, Blackhole | shares gemma-4-12B's layers check |
| gemma-4-26B-A4B | `gemma4:26b` | worker | Blackhole | layers, Blackhole |
| gemma-4-26B-A4B-it | `gemma4-it:26b` | worker | Blackhole | shares gemma-4-26B-A4B's layers check |
| gemma-4-26B-A4B-it-qat-q4_0-unquantized | `gemma4-it-qat:26b` | worker | Blackhole | shares gemma-4-26B-A4B's layers check |
| medgemma-2-E4B-it | `medgemma2:e4b` | worker | Blackhole | layers, Blackhole |
| medgemma-2-26B-A4B-it | `medgemma2:26b`, `medgemma2:26b-a4b` | worker | Blackhole | shares gemma-4-26B-A4B's layers check |
| gemma-4-31B | `gemma4:31b` | worker | Blackhole | layers, Blackhole |
| gemma-4-31B-it | `gemma4-it:31b` | worker | Blackhole | shares gemma-4-31B's layers check |
| gemma-4-31B-it-qat-q4_0-unquantized | `gemma4-it-qat:31b` | worker | Blackhole | shares gemma-4-31B's layers check |
| Llama-3.1-8B-Instruct | `llama3.1:8b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| Llama-3.1-8B | `llama3.1-base:8b` | worker | Wormhole, Blackhole | shares Llama-3.1-8B-Instruct's layers check |
| Llama-3.2-3B-Instruct | `llama3.2:3b` | worker | Blackhole | layers, Blackhole |
| Llama-3.2-3B | `llama3.2-base:3b` | worker | Blackhole | shares Llama-3.2-3B-Instruct's layers check |
| Mistral-7B-Instruct-v0.3 | `mistral:7b` | worker | Wormhole, Blackhole | layers, Blackhole and Wormhole |
| Mistral-7B-v0.3 | `mistral-base:7b` | worker | Wormhole, Blackhole | shares Mistral-7B-Instruct-v0.3's layers check |
| Ministral-3-14B-Instruct-2512 | `ministral3:14b` | worker | Blackhole | layers, Blackhole |
| Nanbeige4.3-33B | `nanbeige4.3:33b` | worker | Blackhole | layers, Blackhole |
| phi-4 | `phi4:14b` | worker | Blackhole | layers, Blackhole |
| Phi-4-mini-instruct | `phi4-mini:3.8b` | worker | Blackhole | layers, Blackhole |
| Phi-4-mini-reasoning | `phi4-mini-reasoning:3.8b` | worker | Blackhole | layers, Blackhole |
| Phi-4-reasoning | `phi4-reasoning:14b` | worker | Blackhole | layers, Blackhole |
| Phi-4-reasoning-plus | `phi4-reasoning-plus:14b` | worker | Blackhole | shares Phi-4-reasoning's layers check |
| Qwen2.5-7B-Instruct | `qwen2.5:7b` | worker | Blackhole | layers, Blackhole |
| Qwen2.5-7B | `qwen2.5-base:7b` | worker | Blackhole | shares Qwen2.5-7B-Instruct's layers check |
| Qwen2.5-14B-Instruct | `qwen2.5:14b` | worker | Blackhole | layers, Blackhole |
| Qwen2.5-14B | `qwen2.5-base:14b` | worker | Blackhole | shares Qwen2.5-14B-Instruct's layers check |
| granite-3.0-8b-base | `granite3.0-base:8b` | worker | Blackhole | layers, Blackhole |
| granite-3.0-8b-instruct | `granite3.0:8b` | worker | Blackhole | layers, Blackhole |
| granite-4.2-8b | `granite4.2:8b` | worker | Blackhole | works on hardware |
| granite-4.2-30b | `granite4.2:30b` | worker | Blackhole | layers, Blackhole |
| gpt-oss-20b | `gpt-oss:20b` | worker | Blackhole | works on hardware |
| GLM-4.7-Flash | `glm4.7:flash` | worker | Blackhole | layers, Blackhole |
| Hy-MT3-1.8B | `hy-mt3:1.8b` | worker | Blackhole | works on hardware |
| Hy-MT3-7B | `hy-mt3:7b` | worker | Blackhole | layers, Blackhole |
| NVIDIA-Nemotron-3-Nano-30B-A3B | `nemotron3-nano:30b` | worker | Blackhole | layers, Blackhole |
| NVIDIA-Nemotron-3.5-Lightning-30B-A3B | `nemotron3.5-lightning:30b` | worker | Blackhole | shares NVIDIA-Nemotron-3-Nano-30B-A3B's layers check |
| Chronos-3 | `chronos-3:tiny`, `chronos-3:mini`, `chronos-3:small`, `chronos-3:base`, `chronos-3:large` | worker | Blackhole | layers, Blackhole |
| Whisper | `whisper:large-v3`, `whisper:large-v3-turbo` | worker | Blackhole | |
| Qwen3-TTS | `qwen3-tts:0.6b-customvoice`, `qwen3-tts:0.6b-base`, `qwen3-tts:1.7b-customvoice`, `qwen3-tts:1.7b-base`, `qwen3-tts:1.7b-voicedesign` | worker | Blackhole | |
| Aion-1.0-Instruct-2.3B | `aion1.0:2.3b` | worker | Blackhole | |
| ETA0-27B | `eta0:27b` | worker | Blackhole | |
| flung-8b | `flung:8b` | worker | Blackhole | |
| GigaChat4-37B-A4B | `gigachat4:37b` | worker | Blackhole | |
| GLM-4.6V-Flash | `glm4.6v:flash` | worker | Blackhole | |
| granite-vision-5.0-4b | `granite-vision5.0:4b` | worker | Blackhole | |
| Hy-MT3-30B-A3B | `hy-mt3:30b` | worker | Blackhole | |
| KORMo-Web-11B | `kormo-web:11b` | worker | Blackhole | |
| KV1-1.2B | `kv1:1.2b` | worker | Blackhole | |
| LFM3-1.7B | `lfm3:1.7b` | worker | Blackhole | |
| LFM3-Omni-2B | `lfm3-omni:2b` | worker | Blackhole | |
| Ling-3.0-tiny | `ling3.0:tiny` | worker | Blackhole | |
| Llama-3.2-1B-Instruct | `llama3.2:1b` | worker | Blackhole | works on hardware |
| loyal-6gb | `loyal:6gb` | worker | Blackhole | |
| MiniCPM5-15B-A2.5B | `minicpm5:15b` | worker | Blackhole | |
| MiniCPM5-1B | `minicpm5:1b` | worker | Blackhole | |
| MiniCPM5-2B | `minicpm5:2b` | worker | Blackhole | |
| MobileLLM-R2-2.5B | `mobilellm-r2:2.5b` | worker | Blackhole | |
| MobileLLM-R2-2.5B-base | `mobilellm-r2-base:2.5b` | worker | Blackhole | |
| Muse-Glimmer-1.5-30B | `muse-glimmer1.5:30b` | worker | Blackhole | |
| Muse-Glimmer-30B | `muse-glimmer:30b` | worker | Blackhole | |
| Nanbeige4.3-3B | `nanbeige4.3:3b` | worker | Blackhole | |
| Nemotron-Labs-Cascade-3-30B-A3B | `nemotron-cascade3:30b` | worker | Blackhole | |
| NVIDIA-Nemotron-3-Nano-4B | `nemotron3-nano:4b` | worker | Blackhole | |
| Ora-BF16 | `ora:latest` | worker | Blackhole | |
| Qwen-AgentWorld-35B-A3B | `qwen-agentworld:35b-a3b` | worker | Blackhole | works on hardware |
| Qwen2.5-14B-Instruct-1M | `qwen2.5-1m:14b` | worker | Blackhole | |
| Qwen2.5-3B-Instruct | `qwen2.5:3b` | worker | Blackhole | |
| Qwen2.5-7B-Instruct-1M | `qwen2.5-1m:7b` | worker | Blackhole | |
| Qwen3-VL-2B-Instruct | `qwen3-vl:2b` | worker | Blackhole | |
| Sophon-Realtime-32B-Flash | `sophon-realtime:32b` | worker | Blackhole | |
| Spark-X2.6-4B | `spark-x2.6:4b` | worker | Blackhole | |
| Spark-X2.6-4B-Base | `spark-x2.6-base:4b` | worker | Blackhole | |
| Speed-2-Decider | `speed2-decider:latest` | worker | Blackhole | |
| Speed-2-Decider-Pro | `speed2-decider:pro` | worker | Blackhole | |
| whisper-medium | `whisper:medium` | worker | Blackhole | works on hardware |

Aliases such as `qwen3:8b-bfp8` select BFP8 exports. [Alias list](Sources/OTStore/DefaultAliases.swift).
