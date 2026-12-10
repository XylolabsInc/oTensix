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
import re
import signal
import socket
import subprocess
import sys
import tempfile
import time


MODEL = "hf.co/serve-shutdown/stub"


def install_stub_export(home):
    # The worker does not load weights. The server still reads a real tokenizer and manifest.
    export = home / "models/serve-shutdown/stub/@root"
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
    manifest = home / "manifests/hf.co/serve-shutdown/stub/@root.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({"commit": "0" * 40, "pulled_at": "2026-12-07T00:00:00Z", "files": entries}))


def request(port, path, body=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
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


def run_case(binary, stub, directory, case):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]

    worker_log = directory / f"worker-{case}.log"
    server_log = directory / f"serve-{case}.log"
    worker = directory / f"stub-{case}.py"
    worker.symlink_to(stub)
    env = dict(os.environ, OTENSIX_HOME=str(directory / "home"), OTENSIX_STUB_LOG=str(worker_log),
               OTENSIX_STUB_IGNORE_EXIT="0" if case == "a" else "1",
               OTENSIX_WORKER_COMMAND=f"{sys.executable} {worker}")
    with server_log.open("wb") as output:
        server = subprocess.Popen([binary, "serve", "--host", f"127.0.0.1:{port}"],
                                  stdout=output, stderr=subprocess.STDOUT, env=env, start_new_session=True)

    passed = False
    try:
        deadline = time.monotonic() + 15
        while True:
            require(server.poll() is None, f"serve exited before listening ({server.returncode})")
            try:
                status, _ = request(port, "/api/version")
                if status == 200:
                    break
            except (OSError, http.client.HTTPException):
                pass
            require(time.monotonic() < deadline, "serve did not start listening")
            time.sleep(0.05)

        status, result = request(port, "/api/generate", {
            "model": MODEL, "prompt": "x", "raw": True, "stream": False, "options": {"num_predict": 1},
        })
        require(status == 200 and result.get("done") and result.get("eval_count") == 1,
                f"generation failed ({status}): {result}")
        events = worker_log.read_text().splitlines()
        pid = int(events[0].split()[1])
        require(events[1:] == ["hello", "load", "generate"] and os.getpgid(pid) == pid,
                f"worker is not loaded in its own process group: {events}")

        start = time.monotonic()
        server.send_signal(signal.SIGTERM)
        if case == "c":
            time.sleep(1)
            require(server.poll() is None, "serve exited before the second SIGTERM")
            start = time.monotonic()
            server.send_signal(signal.SIGTERM)
        status = server.wait(timeout=40 if case == "b" else 5)
        elapsed = time.monotonic() - start

        events = worker_log.read_text().splitlines()
        require("exit" in events, f"worker did not receive exit: {events}")
        if case != "a":
            require("eof" in events, "worker stdin was not closed")
        expected_server = 143 if case == "c" else 0
        require(status == expected_server, f"serve exited {status}, expected {expected_server}")
        expected_worker = {"a": "exited(0)", "b": "signaled(15)", "c": "signaled(9)"}[case]
        logs = server_log.read_text()
        require(logs.count(f"Worker exit status: {expected_worker}.") == 1,
                f"worker did not report {expected_worker}")
        require(logs.count("Server shutdown started.") == logs.count("Server shutdown complete.") == 1,
                "serve did not log shutdown start and completion")
        try:
            os.killpg(pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise RuntimeError(f"worker process group {pid} is still present")
        if case == "b":
            require(29 <= elapsed <= 36, f"shutdown took {elapsed:.2f}s, expected about 30s")

        print(f"case ({case}) PASS | stub recorded exit | worker {expected_worker} | serve exited {status} "
              f"in {elapsed:.2f}s", flush=True)
        passed = True
    except Exception:
        print(server_log.read_text(), file=sys.stderr)
        if worker_log.exists():
            print(worker_log.read_text(), file=sys.stderr)
        raise
    finally:
        blocked = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
        try:
            try:
                if server.poll() is None:
                    os.killpg(server.pid, signal.SIGKILL)
                server.wait(timeout=5)
            finally:
                if not passed:
                    pids = set()
                    if worker_log.exists():
                        pids.update(int(line.split()[1]) for line in worker_log.read_text().splitlines()
                                    if line.startswith("pid "))
                    try:
                        discovery = subprocess.run(["pgrep", "-f", re.escape(str(worker))], text=True,
                                                   capture_output=True, timeout=3)
                        pids.update(map(int, discovery.stdout.splitlines()))
                    except (OSError, subprocess.TimeoutExpired):
                        pass
                    for pid in pids:
                        with suppress(ProcessLookupError):
                            if os.getpgid(pid) == pid:
                                os.killpg(pid, signal.SIGKILL)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)


binary = Path(sys.argv[1]).resolve(strict=True)
stub = Path(sys.argv[2]).resolve(strict=True)
with tempfile.TemporaryDirectory(prefix="serve-shutdown-") as temporary:
    directory = Path(temporary)
    install_stub_export(directory / "home")
    for case in ("a", "b", "c"):
        run_case(binary, stub, directory, case)
PY
