#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 /path/to/otensix" >&2
    exit 2
fi

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 - "$1" "$test_dir/stub_worker.py" <<'PY'
from contextlib import suppress
import hashlib
import http.client
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time


def install_export(home, name, tokenizer_config, model_config, generation_config=None):
    export = home / f"models/stops/{name}/@root"
    export.mkdir(parents=True)
    files = {
        "config.json": {"model_type": "qwen3", **model_config},
        "tokenizer_config.json": {"tokenizer_class": "PreTrainedTokenizerFast", "unk_token": "<unk>",
                                  **tokenizer_config},
        "tokenizer.json": {
            "added_tokens": [{"id": 2, "content": "<|im_end|>", "special": True,
                              "single_word": False, "lstrip": False, "rstrip": False, "normalized": False}],
            "model": {"type": "BPE", "vocab": {"x": 0, "<|endoftext|>": 1, "<unk>": 3, "": 4},
                      "unk_token": "<unk>", "merges": []},
        },
    }
    if generation_config is not None:
        files["generation_config.json"] = generation_config
    entries = []
    for filename, value in files.items():
        data = json.dumps(value).encode()
        (export / filename).write_bytes(data)
        entries.append({"path": filename, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                        "git_oid": hashlib.sha1(data).hexdigest()})
    manifest = home / f"manifests/hf.co/stops/{name}/@root.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({"commit": "0" * 40, "pulled_at": "2026-12-07T00:00:00Z", "files": entries}))


def request(port, path, body=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        if body is None:
            connection.request("GET", path)
        else:
            connection.request("POST", path, json.dumps(body), {"Content-Type": "application/json"})
        response = connection.getresponse()
        return response.status, json.loads(response.read())
    finally:
        connection.close()


binary = Path(sys.argv[1]).resolve(strict=True)
stub = Path(sys.argv[2]).resolve(strict=True)
cases = [
    ("string", {"eos_token": "<|im_end|>"}, {}, None, [2]),
    ("added-token", {"eos_token": {"content": "<|im_end|>", "special": True}}, {}, None, [2]),
    ("model-config", {"eos_token": "<|im_end|>"}, {"text_config": {"eos_token_id": 1}}, None, [1, 2]),
    ("generation-add", {"eos_token": "<|im_end|>"}, {"eos_token_id": 3}, {"eos_token_id": 1}, [1, 2]),
    ("generation-config", {"eos_token": "<|im_end|>"}, {"eos_token_id": 3},
     {"eos_token_id": [2, 1, 2]}, [1, 2]),
    ("no-eos", {}, {"eos_token_id": 1}, None, [1]),
    ("missing-id", {"eos_token": "<missing>"}, {"eos_token_id": 1}, None, [1]),
    ("zero-id", {"eos_token": "x"}, {}, None, [0]),
    ("empty-eos", {"eos_token": ""}, {}, None, [4]),
]

with tempfile.TemporaryDirectory(prefix="stop-configuration-") as temporary:
    directory = Path(temporary)
    home = directory / "home"
    for name, token_config, model_config, generation_config, _ in cases:
        install_export(home, name, token_config, model_config, generation_config)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]

    request_file = directory / "request.json"
    server_log = directory / "server.log"
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(directory),
           "TMPDIR": str(directory), "OTENSIX_HOME": str(home),
           "OTENSIX_STUB_LOG": str(directory / "worker.log"), "OTENSIX_STUB_IGNORE_EXIT": "0",
           "OTENSIX_STUB_REQUEST": str(request_file), "OTENSIX_WORKER_COMMAND": f"{sys.executable} {stub}"}
    with server_log.open("wb") as output:
        server = subprocess.Popen([binary, "serve", "--host", f"127.0.0.1:{port}"],
                                  stdout=output, stderr=subprocess.STDOUT, env=env, start_new_session=True)
    passed = False
    try:
        deadline = time.monotonic() + 15
        while True:
            if server.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("server did not start")
            try:
                if request(port, "/api/version")[0] == 200:
                    break
            except (OSError, http.client.HTTPException):
                time.sleep(0.05)
        for name, _, _, _, expected in cases:
            request_file.unlink(missing_ok=True)
            status, response = request(port, "/api/generate", {
                "model": f"hf.co/stops/{name}", "prompt": "x", "raw": True, "stream": False,
                "keep_alive": 0, "options": {"num_predict": 1},
            })
            if status != 200:
                raise RuntimeError(f"{name}: generation failed ({status}): {response}")
            actual = json.loads(request_file.read_text())["stop_ids"]
            if actual != expected:
                raise RuntimeError(f"{name}: expected stop IDs {expected}, got {actual}")
            print(f"{name}: {actual}", flush=True)
        passed = True
    finally:
        if not passed:
            print(server_log.read_text(), file=sys.stderr)
        if server.poll() is None:
            with suppress(ProcessLookupError):
                os.killpg(server.pid, signal.SIGTERM)
            try:
                server.wait(timeout=15)
            except subprocess.TimeoutExpired:
                with suppress(ProcessLookupError):
                    os.killpg(server.pid, signal.SIGKILL)
                server.wait(timeout=5)

print("Stop configuration checks passed.")
PY
