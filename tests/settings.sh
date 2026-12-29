#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 /path/to/otensix" >&2
    exit 2
fi

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 - "$1" "$test_dir/stub_worker.py" <<'PY'
from contextlib import contextmanager, suppress
from datetime import datetime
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


MODEL = "hf.co/settings/stub"


def install_stub_export(home):
    export = home / "models/settings/stub/@root"
    export.mkdir(parents=True)
    files = {
        "config.json": {"model_type": "qwen3"},
        "tokenizer_config.json": {"tokenizer_class": "PreTrainedTokenizerFast"},
        "tokenizer.json": {"model": {"type": "BPE", "vocab": {"x": 0}, "merges": []}},
    }
    entries = []
    for name, value in files.items():
        data = json.dumps(value).encode()
        (export / name).write_bytes(data)
        entries.append({"path": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                        "git_oid": hashlib.sha1(data).hexdigest()})
    manifest = home / "manifests/hf.co/settings/stub/@root.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({"commit": "0" * 40, "pulled_at": "2026-12-07T00:00:00Z", "files": entries}))


def request(port, path, body=None, timeout=12):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        if body is None:
            connection.request("GET", path)
        else:
            connection.request("POST", path, json.dumps(body), {"Content-Type": "application/json"})
        response = connection.getresponse()
        return response.status, json.loads(response.read())
    finally:
        connection.close()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


@contextmanager
def serve(directory, name, config=None, arguments=(), **environment):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]

    home = directory / "home"
    config_path = home / "config.json"
    if config is None:
        config_path.unlink(missing_ok=True)
    else:
        config_path.write_text(json.dumps(config))

    worker_log = directory / f"worker-{name}.log"
    server_log = directory / f"serve-{name}.log"
    env = dict(os.environ, OTENSIX_HOME=str(home), OTENSIX_STUB_LOG=str(worker_log),
               OTENSIX_STUB_IGNORE_EXIT="0", OTENSIX_WORKER_COMMAND=f"{sys.executable} {stub}")
    for variable in ("OTENSIX_KEEP_ALIVE", "OTENSIX_START_TIMEOUT", "OTENSIX_STUB_HELLO_DELAY",
                     "TENSIX_KERNELS"):
        env.pop(variable, None)
    env.update(environment)
    with server_log.open("wb") as output:
        server = subprocess.Popen([binary, "serve", "--host", f"127.0.0.1:{port}", *arguments],
                                  stdout=output, stderr=subprocess.STDOUT, env=env, start_new_session=True)

    try:
        yield server, port, server_log, worker_log
    except Exception:
        print(f"{name}\n{server_log.read_text()}", file=sys.stderr)
        if worker_log.exists():
            print(worker_log.read_text(), file=sys.stderr)
        raise
    finally:
        try:
            for _ in range(2):
                if server.poll() is not None:
                    break
                with suppress(ProcessLookupError, PermissionError):
                    os.killpg(server.pid, signal.SIGTERM)
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
        finally:
            with suppress(ProcessLookupError, PermissionError):
                os.killpg(server.pid, signal.SIGKILL)
            try:
                server.wait(timeout=5)
            finally:
                if worker_log.exists():
                    for line in worker_log.read_text().splitlines():
                        if line.startswith("pid "):
                            with suppress(ProcessLookupError, PermissionError):
                                os.killpg(int(line.split()[1]), signal.SIGKILL)


def wait_for_server(server, port):
    deadline = time.monotonic() + 15
    while True:
        require(server.poll() is None, f"serve exited before listening ({server.returncode})")
        remaining = deadline - time.monotonic()
        require(remaining > 0, "serve did not start listening")
        try:
            status, _ = request(port, "/api/version", timeout=min(1, remaining))
            if status == 200:
                return
        except (OSError, http.client.HTTPException):
            pass
        time.sleep(0.05)


def generate(port, path="/api/generate", **fields):
    body = {"model": MODEL, "prompt": "x", "stream": False}
    if path == "/api/generate":
        body.update(raw=True, options={"num_predict": 1})
    else:
        body["max_tokens"] = 1
    return request(port, path, dict(body, **fields))


def check_keep_alive(port, seconds, path="/api/generate", **fields):
    before = time.time()
    status, result = generate(port, path, **fields)
    after = time.time()
    expected_result = result.get("eval_count") == 1 if path == "/api/generate" else bool(result.get("choices"))
    require(status == 200 and expected_result, f"{path} failed ({status}): {result}")
    status, result = request(port, "/api/ps")
    require(status == 200, f"/api/ps failed ({status}): {result}")
    models = result["models"]
    if seconds == 0:
        require(models == [], f"keep-alive 0 left a model loaded: {models}")
        return
    require(len(models) == 1 and models[0]["model"] == MODEL, f"unexpected running models: {models}")
    expires_at = models[0].get("expires_at")
    if seconds < 0:
        require(expires_at is None, f"negative keep-alive reported a deadline: {expires_at}")
    else:
        require(expires_at is not None, "the running model is missing its keep-alive deadline")
        expiry = datetime.fromisoformat(expires_at.replace("Z", "+00:00")).timestamp()
        require(before + seconds - 1 <= expiry <= after + seconds + 1,
                f"expected a {seconds}s keep-alive deadline, got {expires_at}")


def check_rejected(server, port, server_log, worker_log, setting, expected):
    deadline = time.monotonic() + 10
    while server.poll() is None:
        require(time.monotonic() < deadline, "serve did not exit with an invalid setting")
        with socket.socket() as probe:
            probe.settimeout(0.1)
            require(probe.connect_ex(("127.0.0.1", port)) != 0, "serve listened with an invalid setting")
        time.sleep(0.05)
    logs = server_log.read_text()
    require(server.returncode > 0 and setting in logs and expected in logs,
            f"serve exited {server.returncode} without the expected error for {setting}")
    require(not worker_log.exists() and "listening" not in logs.lower(), "serve started with an invalid setting")


def interrupt(signum, _frame):
    raise SystemExit(128 + signum)


binary = Path(sys.argv[1]).resolve(strict=True)
stub = Path(sys.argv[2]).resolve(strict=True)
signal.signal(signal.SIGTERM, interrupt)
signal.signal(signal.SIGHUP, interrupt)
with tempfile.TemporaryDirectory(prefix="settings-") as temporary:
    directory = Path(temporary)
    install_stub_export(directory / "home")

    with serve(directory, "default") as (server, port, _, worker_log):
        wait_for_server(server, port)
        check_keep_alive(port, 5 * 60)
        require("kernels" not in worker_log.read_text(), "the worker got kernels nobody asked for")
    for name, arguments, environment in (
        ("option", ("--kernels", "/kernels"), {}),
        ("variable", (), {"TENSIX_KERNELS": "/kernels"}),
    ):
        with serve(directory, f"kernels-{name}", None, arguments, **environment) as (server, port, _, worker_log):
            wait_for_server(server, port)
            check_keep_alive(port, 5 * 60)
            require("kernels /kernels" in worker_log.read_text().splitlines(), "the worker did not get the kernels")
    with serve(directory, "null", {"keep_alive": None, "start_timeout": None}) as (server, port, _, worker_log):
        wait_for_server(server, port)
        check_keep_alive(port, 5 * 60)
        require("hello" in worker_log.read_text().splitlines(), "the worker did not start with null settings")
    with serve(directory, "config", {"keep_alive": "15m"}, OTENSIX_KEEP_ALIVE="") as (server, port, _, _):
        wait_for_server(server, port)
        check_keep_alive(port, 15 * 60)
    with serve(directory, "environment", {"keep_alive": 60}, OTENSIX_KEEP_ALIVE="2m") as (server, port, _, _):
        wait_for_server(server, port)
        check_keep_alive(port, 2 * 60)
        check_keep_alive(port, 42, keep_alive=42)
        check_keep_alive(port, 2 * 60, path="/v1/completions")
    with serve(directory, "zero", {"keep_alive": 0}) as (server, port, _, worker_log):
        wait_for_server(server, port)
        check_keep_alive(port, 0)
        require("unload" in worker_log.read_text().splitlines(), "the worker did not unload at keep-alive 0")
    with serve(directory, "negative", OTENSIX_KEEP_ALIVE="-1") as (server, port, _, _):
        wait_for_server(server, port)
        check_keep_alive(port, -1)

    for value, success in ((1, False), (8, True)):
        cases = (
            ("config", {"start_timeout": value}, ""),
            ("environment", {"start_timeout": 1 if success else 8}, str(value)),
        )
        for source, config, override in cases:
            with serve(directory, f"timeout-{source}-{value}", config, OTENSIX_START_TIMEOUT=override,
                       OTENSIX_STUB_HELLO_DELAY="2") as (server, port, server_log, worker_log):
                wait_for_server(server, port)
                status, result = generate(port)
                if success:
                    require(status == 200 and result.get("eval_count") == 1, f"generation failed ({status}): {result}")
                else:
                    events = worker_log.read_text().splitlines()
                    require(status == 500 and "worker did not reply to hello within" in server_log.read_text(),
                            f"expected a worker hello timeout ({status}): {result}")
                    require("hello" in events and "load" not in events, f"unexpected worker events: {events}")

    for config, environment, setting, expected in (
        (None, {"OTENSIX_KEEP_ALIVE": "soon"}, "OTENSIX_KEEP_ALIVE", "duration"),
        ({"keep_alive": True}, {}, "keep_alive", "duration"),
        (None, {"OTENSIX_START_TIMEOUT": "0"}, "OTENSIX_START_TIMEOUT", "positive number"),
        ({"start_timeout": "8"}, {}, "start_timeout", "positive number"),
    ):
        with serve(directory, f"bad-{setting}", config, **environment) as child:
            check_rejected(*child, setting, expected)

print("Settings checks passed.")
PY
