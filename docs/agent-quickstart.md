<!-- SPDX-License-Identifier: Apache-2.0
     Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc. -->

# Set up oTensix with a coding agent

```sh
claude "Set up https://github.com/XylolabsInc/oTensix by following its docs/agent-quickstart.md"
```

Start it in an empty folder. Codex and other coding agents take the same text.

## For the agent

- Ask the user before you use sudo, install or load a driver, or open a card, and before you run `otensix setup`.
- Read [README.md](../README.md) and [AGENTS.md](../AGENTS.md) first. The steps below clone the repository themselves; git may warn that the release tag "is not a commit", which is harmless.
- Run the prerequisite checks. If something is missing, tell the user and ask before you install it. If not, carry on without asking. Skip everything marked "needs the device" unless the user wants to use a card.
- Follow [Steps](#steps) with the release they name, as far as the smoke test. Stop there; the rest of the page is for later requests. The last output line should be:

  ```text
  Settings checks passed.
  ```

- Show the user the real output, say whether it matches, and list what you installed and where.

## What to ask for next

- "Install the worker with the Blackhole simulator and run one short prompt."
- "Serve a model and call it through the OpenAI-style API."

The smoke test uses a stub worker. `otensix setup` installs a Python environment in the home folder, and real runs need a Tenstorrent chip or ttsim.

## Steps

Prerequisites:

```sh
uname -sm                                  # Linux x86_64
swift --version 2>&1 | head -1             # Swift version 6.4.3 (Package.swift needs tools 6.2 or newer)
python3 --version                          # any Python 3, for the smoke test
uv --version                               # only for otensix setup; it fetches Python 3.12 for the worker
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

Outputs: the binary at `.build/release/otensix`; models, manifests and `config.json` under `~/.otensix` (override with `OTENSIX_HOME`); the worker checkout and its `.venv` under `~/tensix-runner` (override with `--dir`). Worker variables (`OTENSIX_PYTHON`, `OTENSIX_WORKER_COMMAND`, `OTENSIX_KEEP_ALIVE`, `OTENSIX_START_TIMEOUT`) and the protocol 1 frame rules are in [docs/worker-protocol.md](worker-protocol.md).
