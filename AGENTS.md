<!-- SPDX-License-Identifier: Apache-2.0
     Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc. -->

# AGENTS.md

Guide for automated agents working in `oTensix`. To install and try it, follow the quickstart in [README.md](README.md#quickstart-for-agents).

## Repository map

- `Sources`: the `otensix` command, the server and the native engine. `shim`: the C layer under it.
- `tests`: shell checks against stub workers.
- [docs/design.md](docs/design.md): design and package layout. [docs/worker-protocol.md](docs/worker-protocol.md): the worker protocol. [MODELS.md](MODELS.md): model names.

## Standard commands

```sh
swift build -c release --force-resolved-versions
sh tests/settings.sh "$PWD/.build/release/otensix"
```

## Rules

- Ask the user before you run `otensix setup` (it installs a Python environment in the home folder), `otensix pull` (large downloads) or anything that opens a chip.
- For tests, set `OTENSIX_HOME` to a temporary folder so the user's models and settings stay untouched.
- Keep `Package.resolved` committed, and build with `--force-resolved-versions`.
