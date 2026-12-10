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
import threading
import time


MODEL = "hf.co/release/stub"
OTHER_MODEL = "hf.co/release/other"
THIRD_MODEL = "hf.co/release/third"
FORECAST_MODEL = "hf.co/release/forecast"
REASON = ("idleshared" + "r" * 210)[:200]
DETAILS = ["waitingfor device", ("waiting for device " + "x" * 210)[:200]]
SIGNALS = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def install_stub_export(home, name):
    export = home / f"models/release/{name}/@root"
    export.mkdir(parents=True)
    files = {
        "config.json": {"model_type": "chronos3" if name == "forecast" else "stub"},
        "tokenizer_config.json": {
            "tokenizer_class": "PreTrainedTokenizerFast",
            "chat_template": "{% for message in messages %}{{ message['content'] }}{% endfor %}",
        },
        "tokenizer.json": {"model": {"type": "BPE", "vocab": {"x": 0}, "merges": []}},
    }
    entries = []
    for filename, value in files.items():
        data = json.dumps(value).encode()
        (export / filename).write_bytes(data)
        entries.append({"path": filename, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                        "git_oid": hashlib.sha1(data).hexdigest()})
    manifest = home / f"manifests/hf.co/release/{name}/@root.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({"commit": "0" * 40, "pulled_at": "2026-12-07T00:00:00Z", "files": entries}))


def request(port, path, body=None, timeout=5):
    deadline = time.monotonic() + timeout
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    timer = None
    expired = threading.Event()
    try:
        connection.connect()
        stream_socket = connection.sock

        def abort():
            expired.set()
            with suppress(OSError):
                stream_socket.shutdown(socket.SHUT_RDWR)

        timer = threading.Timer(max(0, deadline - time.monotonic()), abort)
        timer.daemon = True
        timer.start()
        if body is None:
            connection.request("GET", path)
        else:
            connection.request("POST", path, json.dumps(body), {"Content-Type": "application/json"})
        response = connection.getresponse()
        data = response.read()
        if expired.is_set():
            raise TimeoutError("HTTP response wall-clock deadline expired")
        return response.status, json.loads(data)
    finally:
        if timer is not None:
            timer.cancel()
        connection.close()


def wait_until(check, message, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(0.05)
    raise RuntimeError(message)


def before(deadline, action):
    remaining = deadline - time.monotonic()
    require(remaining > 0, "stream wall-clock deadline expired")
    previous_handler = signal.getsignal(signal.SIGALRM)
    def expired(_signum, _frame):
        raise TimeoutError("stream wall-clock deadline expired")

    signal.signal(signal.SIGALRM, expired)
    previous_timer = signal.setitimer(signal.ITIMER_REAL, remaining)
    try:
        return action()
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous_handler)
        if previous_timer[0] > 0:
            signal.setitimer(signal.ITIMER_REAL, *previous_timer)


@contextmanager
def defer_interrupts():
    pending = []
    previous = {number: signal.signal(number, lambda signum, _: pending.append(signum)) for number in SIGNALS}
    try:
        yield pending
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


def worker_groups(server, worker_log, worker_script):
    groups = set()
    if server is not None and server.poll() is None:
        with suppress(OSError, subprocess.SubprocessError, ValueError):
            rows = subprocess.check_output(["ps", "-axo", "pid=,ppid=,pgid="], text=True, timeout=3)
            processes = [tuple(map(int, row.split())) for row in rows.splitlines()]
            parents = {server.pid}
            while True:
                children = {pid for pid, parent, _ in processes if parent in parents} - parents
                if not children:
                    break
                parents.update(children)
            groups.update(group for pid, _, group in processes if pid in parents and group != server.pid and group > 1)
    if worker_log.exists():
        for line in worker_log.read_text().splitlines():
            if line.startswith(("pid ", "check-pid ")):
                with suppress(ValueError, ProcessLookupError, PermissionError):
                    pid = int(line.split()[1])
                    if os.getpgid(pid) == pid:
                        groups.add(pid)
    # The unique script path also identifies an orphaned startup check.
    with suppress(OSError, subprocess.SubprocessError, ValueError):
        result = subprocess.run(["pgrep", "-f", str(worker_script)], capture_output=True, text=True, timeout=3)
        for line in result.stdout.splitlines():
            with suppress(ProcessLookupError, PermissionError):
                pid = int(line)
                if os.getpgid(pid) == pid:
                    groups.add(pid)
    return groups


@contextmanager
def serve(directory, name, mode, devices=(), startup_timeout=15, expected_start_failure=False):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    worker_log = directory / f"worker-{name}.log"
    server_log = directory / f"server-{name}.log"
    gate = directory / f"gate-{name}"
    once = directory / f"once-{name}"
    worker_script = directory / f"worker-{name}.py"
    worker_script.symlink_to(stub)
    env = dict(os.environ, OTENSIX_HOME=str(directory / "home"), OTENSIX_STUB_LOG=str(worker_log),
               OTENSIX_STUB_CHECK_LOG=str(worker_log),
               OTENSIX_STUB_IGNORE_EXIT="0", OTENSIX_STUB_MODE=mode, OTENSIX_STUB_GATE=str(gate),
               OTENSIX_STUB_ONCE=str(once), OTENSIX_WORKER_COMMAND=f"{sys.executable} {worker_script}")
    for variable in ("OTENSIX_KEEP_ALIVE", "OTENSIX_START_TIMEOUT", "OTENSIX_STUB_HELLO_DELAY"):
        env.pop(variable, None)
    server = None
    try:
        with defer_interrupts() as interrupted:
            with server_log.open("wb") as output:
                args = [binary, "serve", "--host", f"127.0.0.1:{port}"]
                for device in devices:
                    args.extend(("--device-id", str(device)))
                server = subprocess.Popen(args,
                                          stdout=output, stderr=subprocess.STDOUT, env=env, start_new_session=True)
        if interrupted:
            interrupt(interrupted[0], None)

        def listening():
            require(server.poll() is None, f"serve exited before listening ({server.returncode})")
            try:
                return request(port, "/api/version", timeout=1)[0] == 200
            except (OSError, http.client.HTTPException):
                return False

        wait_until(listening, "serve did not start", timeout=startup_timeout)
        yield server, port, worker_log, server_log, gate
    except BaseException:
        if server_log.exists() and not expected_start_failure:
            print(f"{name}\n{server_log.read_text()}", file=sys.stderr)
        if worker_log.exists() and not expected_start_failure:
            print(worker_log.read_text(), file=sys.stderr)
        raise
    finally:
        with defer_interrupts() as interrupted:
            with suppress(OSError):
                gate.touch()
            groups = set()
            try:
                if server is not None:
                    if server.poll() is None:
                        with suppress(ProcessLookupError, PermissionError):
                            os.killpg(server.pid, signal.SIGSTOP)
                        groups.update(worker_groups(server, worker_log, worker_script))
                        with suppress(ProcessLookupError, PermissionError):
                            os.killpg(server.pid, signal.SIGCONT)
                        with suppress(ProcessLookupError, PermissionError):
                            os.killpg(server.pid, signal.SIGTERM)
                        try:
                            server.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            pass
                    with suppress(ProcessLookupError, PermissionError):
                        os.killpg(server.pid, signal.SIGKILL)
                    if server.poll() is None:
                        server.wait(timeout=5)
            finally:
                groups.update(worker_groups(server, worker_log, worker_script))
                for group in groups:
                    with suppress(ProcessLookupError, PermissionError):
                        os.killpg(group, signal.SIGKILL)
        if interrupted:
            interrupt(interrupted[0], None)


def state(port):
    status, result = request(port, "/api/ps")
    require(status == 200, f"/api/ps failed: {result}")
    return result


def wait_released(port, expected):
    def ready():
        result = state(port)
        if not result["released"]:
            return None
        require(result["models"] == [] and result["loading"] == [], f"unexpected state: {result}")
        require(len(result["released"]) == 1, f"unexpected releases: {result}")
        item = result["released"][0]
        require(item["name"] == item["model"] == MODEL and item["chip"] == 0 and item["reason"] == expected,
                f"unexpected release: {item}")
        datetime.fromisoformat(item["released_at"].replace("Z", "+00:00"))
        return item
    return wait_until(ready, "model was not released")


def generation(port):
    return request(port, "/api/generate", {
        "model": MODEL, "prompt": "x", "raw": True, "stream": False,
        "keep_alive": -1, "options": {"num_predict": 1},
    })


def cli_ps(port):
    env = dict(os.environ, OTENSIX_HOST=f"127.0.0.1:{port}")
    child = None
    try:
        with defer_interrupts() as interrupted:
            child = subprocess.Popen([binary, "ps"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        if interrupted:
            interrupt(interrupted[0], None)
        output, error = child.communicate(timeout=8)
        require(child.returncode == 0, f"ps failed: {error.decode()}")
        return output.decode()
    finally:
        with defer_interrupts() as interrupted:
            if child is not None and child.poll() is None:
                child.kill()
                child.wait(timeout=5)
        if interrupted:
            interrupt(interrupted[0], None)


def body_for(path):
    body = {"model": MODEL, "stream": True}
    if path.startswith("/api/"):
        body["keep_alive"] = -1
    if path == "/api/generate":
        body.update(prompt="x", raw=True, options={"num_predict": 1})
    elif path == "/api/chat":
        body.update(messages=[{"role": "user", "content": "x"}], options={"num_predict": 1})
    elif path == "/v1/completions":
        body.update(prompt="x", max_tokens=1)
    else:
        body.update(messages=[{"role": "user", "content": "x"}], max_tokens=1)
    return body


def check_stream(directory, path, index):
    with serve(directory, f"stream-{index}", "release") as (_, port, worker_log, server_log, gate):
        status, result = generation(port)
        require(status == 200 and result.get("done"), f"initial generation failed: {result}")
        wait_released(port, REASON)
        table = cli_ps(port)
        require("STATE" in table and "released" in table and REASON in table, f"released ps: {table}")

        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
        deadline = time.monotonic() + 30
        try:
            before(deadline, lambda: connection.request(
                "POST", path, json.dumps(body_for(path)), {"Content-Type": "application/json"}))
            response = before(deadline, connection.getresponse)
            if response.status != 200:
                raise RuntimeError(f"stream failed: {response.status}: {before(deadline, response.read)!r}")
            if path.startswith("/api/"):
                chunks = [json.loads(before(deadline, response.readline)) for _ in range(3)]
                require([item.get("status") for item in chunks] == ["reloading", *DETAILS],
                        f"unexpected stream notices: {chunks}")
                for item in chunks:
                    text = item["message"]["content"] if path == "/api/chat" else item["response"]
                    require(text == "" and item["done"] is False, f"notice has content: {item}")
            else:
                lines = []
                while len(lines) < 3:
                    require(time.monotonic() < deadline, "timed out waiting for SSE notices")
                    line = before(deadline, response.readline)
                    require(line, "stream ended before notices")
                    if line.strip():
                        lines.append(line.decode().rstrip("\r\n"))
                require(lines == [f": reloading {MODEL}", *(f": {detail}" for detail in DETAILS)],
                        f"unexpected SSE notices: {lines}")
            current = state(port)
            require(current["models"] == [] and current["released"] == [] and len(current["loading"]) == 1,
                    f"unexpected loading state: {current}")
            loading = current["loading"][0]
            require(loading["name"] == loading["model"] == MODEL and loading["chip"] == 0
                    and loading["reload"] is True and loading["detail"] == DETAILS[-1],
                    f"unexpected loading record: {loading}")
            datetime.fromisoformat(loading["since"].replace("Z", "+00:00"))
            table = cli_ps(port)
            require("reloading" in table and DETAILS[-1] in table, f"loading ps: {table}")
            gate.touch()
            tail = before(deadline, response.read)
            require(tail, "stream did not finish")
        finally:
            connection.close()
        current = state(port)
        require(len(current["models"]) == 1 and current["models"][0]["model"] == MODEL
                and current["loading"] == [] and current["released"] == [], f"unexpected loaded state: {current}")
        table = cli_ps(port)
        require("loaded" in table and MODEL in table, f"loaded ps: {table}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 2 and sum(line.startswith("pid ") for line in events) == 1,
                f"worker was not reused: {events}")
        logs = server_log.read_text()
        require(f"Released {MODEL} on chip 0: {REASON}." in logs
                and f"Reloading {MODEL} on chip 0 (released at " in logs, f"missing release logs: {logs}")


def check_exit(directory):
    with serve(directory, "exit", "exit") as (_, port, worker_log, _, _):
        status, result = generation(port)
        require(status == 200 and result.get("done"), f"initial generation failed: {result}")
        wait_released(port, "the worker exited with status 0")
        status, result = generation(port)
        require(status == 200 and result.get("done"), f"generation after exit failed: {result}")
        events = worker_log.read_text().splitlines()
        require(sum(line.startswith("pid ") for line in events) == 2 and events.count("load") == 2,
                f"worker did not restart: {events}")
        current = state(port)
        require(len(current["models"]) == 1 and current["released"] == [], f"unexpected state: {current}")


def check_clearing(directory):
    with serve(directory, "unload", "release") as (_, port, _, _, _):
        require(generation(port)[0] == 200, "initial generation failed")
        wait_released(port, REASON)
        status, result = request(port, "/api/generate", {"model": MODEL, "keep_alive": 0, "stream": False})
        require(status == 200 and result.get("done"), f"unload failed: {result}")
        require(state(port)["released"] == [], "unload did not clear release")

    with serve(directory, "other-model", "release") as (_, port, _, _, gate):
        require(generation(port)[0] == 200, "initial generation failed")
        wait_released(port, REASON)
        outcome = []

        def generate_other():
            try:
                outcome.append(request(port, "/api/generate", {
                    "model": OTHER_MODEL, "prompt": "x", "raw": True, "stream": False,
                    "keep_alive": -1, "options": {"num_predict": 1},
                }, timeout=15))
            except Exception as error:
                outcome.append(error)

        thread = threading.Thread(target=generate_other, daemon=True)
        thread.start()
        try:
            def loading_other():
                current = state(port)
                if not current["loading"] or current["loading"][0].get("detail") != DETAILS[-1]:
                    return None
                require(current["models"] == [] and current["released"] == [], f"unexpected state: {current}")
                item = current["loading"][0]
                require(item["model"] == OTHER_MODEL and item["reload"] is False, f"unexpected loading: {item}")
                return item

            wait_until(loading_other, "new model did not start loading")
            table = cli_ps(port)
            require("loading" in table and DETAILS[-1] in table, f"loading ps: {table}")
        finally:
            gate.touch()
            thread.join(timeout=20)
            require(not thread.is_alive(), "request thread did not finish")
        require(len(outcome) == 1 and isinstance(outcome[0], tuple) and outcome[0][0] == 200
                and "status" not in outcome[0][1], f"new model generation failed: {outcome}")
        current = state(port)
        require(current["released"] == [] and current["models"][0]["model"] == OTHER_MODEL,
                f"new load did not clear release: {current}")


def check_protocol_errors(directory):
    with serve(directory, "bad-release", "bad_release") as (_, port, _, server_log, _):
        status, _ = generation(port)
        require(status == 500, f"released during a request returned {status}")
        wait_until(lambda: "worker protocol error: unexpected released reply" in server_log.read_text(),
                   "missing released protocol error")
    with serve(directory, "token-after-release", "release_then_token") as (_, port, _, server_log, _):
        status, _ = generation(port)
        require(status == 500, f"token after release returned {status}")
        wait_until(lambda: "worker protocol error: token after released reply" in server_log.read_text(),
                   "missing token after release protocol error")
    with serve(directory, "bad-status", "bad_status") as (_, port, _, server_log, _):
        status, _ = generation(port)
        require(status == 200, f"initial generation returned {status}")
        wait_until(lambda: "worker protocol error: unexpected status reply" in server_log.read_text(),
                   "missing status protocol error")
        wait_until(lambda: bool(state(port)["released"]), "idle protocol failure did not release the model")


def check_reload_limit(directory):
    for forecast in (False, True):
        name = "limit-forecast" if forecast else "limit-generate"
        with serve(directory, name, "release_always") as (_, port, worker_log, _, _):
            if forecast:
                call = lambda: request(port, "/api/forecast", {
                    "model": FORECAST_MODEL, "series": [[1.0]], "horizon": 1, "keep_alive": -1,
                }, timeout=20)
            else:
                call = lambda: generation(port)
            status, result = before(time.monotonic() + 25, call)
            require(status == 503 and "reload limit of 2" in result.get("error", ""),
                    f"repeated release did not report its reload limit: {status} {result}")
            events = worker_log.read_text().splitlines()
            require(events.count("load") == 3, f"expected initial load and two reloads: {events}")


def check_committed_reload_limit(directory, path, index):
    with serve(directory, f"stream-limit-{index}", "release_always") as (_, port, worker_log, _, _):
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        deadline = time.monotonic() + 15
        try:
            before(deadline, lambda: connection.request(
                "POST", path, json.dumps(body_for(path)), {"Content-Type": "application/json"}))
            response = before(deadline, connection.getresponse)
            require(response.status == 200, f"reload notices did not commit the stream: {response.status}")
            lines = [line for line in before(deadline, response.read).splitlines() if line]
            if path.startswith("/api/"):
                chunks = [json.loads(line) for line in lines]
                require(len(chunks) == 3, f"expected two reload notices and one terminal error: {chunks}")
                require(all(chunk["status"] == "reloading" and chunk["done"] is False for chunk in chunks[:2]),
                        f"invalid reload notices: {chunks}")
                terminal = chunks[-1]
                require(set(terminal) == {"error"} and "reload limit of 2" in terminal["error"],
                        f"wrong NDJSON terminal: {terminal}")
            else:
                notice = f": reloading {MODEL}".encode()
                require(len(lines) == 4 and lines[:2] == [notice, notice] and lines[-1] == b"data: [DONE]",
                        f"expected two SSE notices, one error event, and [DONE]: {lines}")
                require(lines[2].startswith(b"data: "), f"wrong SSE terminal: {lines[2]}")
                error = json.loads(lines[2][6:])["error"]
                require(error["type"] == "server_error" and error["code"] == "model_released"
                        and "reload limit of 2" in error["message"], f"wrong SSE error: {error}")
        finally:
            connection.close()
        require(worker_log.read_text().splitlines().count("load") == 3, "stream exceeded its reload budget")


def check_before_first_result(directory, mode, forecast):
    name = f"{mode}-{'forecast' if forecast else 'generate'}"
    with serve(directory, name, mode) as (_, port, worker_log, server_log, gate):
        if forecast:
            path = "/api/forecast"
            body = {"model": FORECAST_MODEL, "series": [[1.0]], "horizon": 1, "keep_alive": -1}
            model = FORECAST_MODEL
            kind = "forecast"
        else:
            path = "/api/generate"
            body = {"model": MODEL, "prompt": "x", "raw": True, "stream": False,
                    "keep_alive": -1, "options": {"num_predict": 1}}
            model = MODEL
            kind = "generate"
        outcome = []

        def send_request():
            try:
                outcome.append(request(port, path, body, timeout=25))
            except Exception as error:
                outcome.append(error)

        thread = threading.Thread(target=send_request, daemon=True)
        thread.start()
        try:
            if mode == "release_before_reply":
                wait_until(lambda: worker_log.exists() and "released-before-error" in worker_log.read_text(),
                           "worker did not release before its reply")
                def notice_applied():
                    releases = state(port)["released"]
                    return releases and releases[0]["model"] == model and releases[0]["reason"] == "released before result"
                wait_until(notice_applied, "the in-flight release was not recorded")
                require(thread.is_alive() and not outcome, "request completed before its error reply")
                require(worker_log.read_text().splitlines().count("load") == 1, "reload began before the error reply")
        finally:
            gate.touch()
            thread.join(timeout=30)
            require(not thread.is_alive(), "request did not finish")
        require(len(outcome) == 1 and isinstance(outcome[0], tuple), f"request failed: {outcome}")
        status, result = outcome[0]
        if forecast:
            correct = result.get("forecasts", [{}])[0].get("mean") == [0.0]
        else:
            correct = result.get("done") and result.get("response") == "x"
        require(status == 200 and correct, f"reloaded request returned {status}: {result}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 2 and events.count(kind) == 2,
                f"expected one retry after the not-started request: {events}")
        if mode in ("exit_before_result", "release_then_exit"):
            require(sum(line.startswith("pid ") for line in events) == 2,
                    f"worker was not replaced after exit: {events}")
            reason = "the worker exited with status 0" if mode == "exit_before_result" else "released before result"
            require(f"Released {model} on chip 0: {reason}." in server_log.read_text(),
                    "exit before the first result did not record a release")
        else:
            require(sum(line.startswith("pid ") for line in events) == 1,
                    f"released worker was not reused: {events}")


def check_error_not_replayed(directory):
    with serve(directory, "error-then-release", "error_then_release") as (_, port, worker_log, server_log, _):
        status, result = request(port, "/api/generate", {
            "model": MODEL, "prompt": "x", "raw": True, "stream": False,
            "keep_alive": -1, "options": {"num_predict": 1},
        }, timeout=20)
        require(status == 500 and "worker error (generate): planned error" in server_log.read_text(),
                f"generation error was not returned: {status} {result}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 1 and events.count("generate") == 1,
                f"a generation that emitted a token was replayed: {events}")
    with serve(directory, "exit-after-token", "exit_after_token") as (_, port, worker_log, server_log, _):
        status, result = generation(port)
        require(status == 500 and "Request failed: worker exited" in server_log.read_text(),
                f"exit after a token was not an ordinary error: {status} {result}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 1 and events.count("generate") == 1,
                f"an exited generation that emitted a token was replayed: {events}")


def check_controlled_interleavings(directory):
    build = binary.parent
    objects = []
    modules = build if (build / "OTEngine.swiftmodule").exists() else build / "Modules"
    for target in ("OTEngine", "OTScheduler", "Logging"):
        product = build / f"{target}.o"
        parts = [product] if product.exists() else sorted((build / f"{target}.build").glob("*.o"))
        require(parts, f"missing {target} build objects in {build}")
        objects.extend(map(str, parts))
    executable = directory / "release-interleavings"
    package_identity = stub.parent.parent.name.lower()
    commands = [
        ["swiftc", "-parse-as-library", "-package-name", package_identity, "-I", str(modules),
         "-module-cache-path", str(directory / "swift-module-cache"),
         str(stub.parent / "release_interleavings.swift"), *objects, "-o", str(executable)],
        [str(executable)],
    ]
    for command in commands:
        child = None
        try:
            with defer_interrupts() as interrupted:
                child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                         start_new_session=True)
            if interrupted:
                interrupt(interrupted[0], None)
            output, _ = child.communicate(timeout=90)
            require(child.returncode == 0, f"controlled interleaving check failed:\n{output.decode()}")
        finally:
            with defer_interrupts() as interrupted:
                if child is not None and child.poll() is None:
                    with suppress(ProcessLookupError, PermissionError):
                        os.killpg(child.pid, signal.SIGKILL)
                    child.wait(timeout=5)
            if interrupted:
                interrupt(interrupted[0], None)


def check_failed_load_recovery(directory):
    with serve(directory, "failed-load", "failed_load_exit") as (_, port, worker_log, _, _):
        status, _ = generation(port)
        require(status == 500, f"planned load failure returned {status}")
        result = before(time.monotonic() + 25, lambda: wait_until(
            lambda: (value if (value := generation(port))[0] == 200 else None),
            "chip did not recover after the failed worker exited", timeout=20))
        require(result[1].get("done"), f"recovered request failed: {result}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 2, f"failed worker was not replaced: {events}")


def check_release_then_exit(directory):
    with serve(directory, "release-exit", "release_exit_once") as (_, port, worker_log, server_log, _):
        status, result = before(time.monotonic() + 25, lambda: generation(port))
        require(status == 200 and result.get("done"), f"release followed by exit did not reload: {result}")
        logs = server_log.read_text()
        require(f"Released {MODEL} on chip 0: released before exit." in logs,
                f"release reason was lost: {logs}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 2 and sum(line.startswith("pid ") for line in events) == 2,
                f"released worker was not replaced after exit: {events}")


def check_unload_exit(directory):
    with serve(directory, "unload-exit", "exit_on_unload") as (_, port, _, server_log, _):
        require(generation(port)[0] == 200, "initial generation failed")
        status, _ = request(port, "/api/generate", {"model": MODEL, "keep_alive": 0, "stream": False})
        require(status == 200, f"explicit unload returned {status}")
        wait_until(lambda: "Worker exit status:" in server_log.read_text(), "unloaded worker did not exit")
        require(state(port)["released"] == [], "explicit unload created a release record")
    with serve(directory, "expiry-exit", "exit_on_unload") as (_, port, _, server_log, _):
        status, result = request(port, "/api/generate", {
            "model": MODEL, "prompt": "x", "raw": True, "stream": False,
            "keep_alive": 0.1, "options": {"num_predict": 1},
        })
        require(status == 200 and result.get("done"), f"expiry setup failed: {result}")
        wait_until(lambda: "Worker exit status:" in server_log.read_text(), "expired worker did not exit")
        require(state(port)["released"] == [], "keep-alive expiry created a release record")


def check_forecast_waiting_for_exit(directory, mode):
    with serve(directory, mode, mode) as (_, port, worker_log, server_log, gate):
        body = {"model": FORECAST_MODEL, "series": [[1.0]], "horizon": 1, "keep_alive": -1}
        status, result = request(port, "/api/forecast", body, timeout=20)
        require(status == 200 and result["forecasts"][0]["mean"] == [0.0], f"forecast setup failed: {result}")
        wait_until(lambda: worker_log.exists() and "input-closed" in worker_log.read_text(),
                   "engine did not observe the worker's closed output")
        if mode == "reload_exit_wait":
            wait_until(lambda: any(item["reason"] == "released before closed pipe"
                                   for item in state(port)["released"]), "initial release was not recorded")
        outcome = []

        def send_forecast():
            try:
                outcome.append(request(port, "/api/forecast", body, timeout=25))
            except Exception as error:
                outcome.append(error)

        thread = threading.Thread(target=send_forecast, daemon=True)
        thread.start()
        try:
            wait_until(lambda: "Waiting for worker exit after its output closed." in server_log.read_text(),
                       "forecast or reload did not wait in start()")
            require(thread.is_alive() and not outcome, "forecast completed before worker exit")
            if mode == "reload_exit_wait":
                current = state(port)
                require(len(current["loading"]) == 1 and current["loading"][0]["reload"],
                        f"reload was not waiting in start(): {current}")
        finally:
            try:
                gate.touch()
            finally:
                thread.join(timeout=30)
            require(not thread.is_alive(), "forecast did not finish after worker exit")
        require(len(outcome) == 1 and isinstance(outcome[0], tuple), f"forecast failed: {outcome}")
        status, result = outcome[0]
        require(status == 200 and result["forecasts"][0]["mean"] == [0.0],
                f"forecast did not retry after worker exit: {status} {result}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 2 and events.count("forecast") == 2
                and sum(line.startswith("pid ") for line in events) == 2,
                f"forecast did not use a replacement worker: {events}")
        reason = "released before closed pipe" if mode == "reload_exit_wait" else "the worker exited with status 0"
        logs = server_log.read_text()
        require(f"Released {FORECAST_MODEL} on chip 0: {reason}." in logs
                and logs.count(f"Reloading {FORECAST_MODEL} on chip 0 (released at ")
                == (2 if mode == "reload_exit_wait" else 1), f"release record was not preserved: {logs}")


def check_unload_pending_notice(directory, mode):
    with serve(directory, mode, mode) as (_, port, worker_log, server_log, _):
        status, result = request(port, "/api/generate", {
            "model": MODEL, "prompt": "x", "raw": True, "stream": False,
            "keep_alive": 0.2, "options": {"num_predict": 1},
        })
        require(status == 200 and result.get("done"), f"expiry setup failed: {result}")
        wait_until(lambda: worker_log.exists() and "unload-buffered" in worker_log.read_text(),
                   "engine did not send unload while the worker was idle")
        reason = "the worker exited with status 0" if mode == "unload_exit" else "released before unload"
        wait_released(port, reason)
        events = worker_log.read_text().splitlines()
        if mode in ("unload_release_fail", "unload_release_success"):
            require(events.index("unload-buffered") < events.index("unload"),
                    f"worker read the unload before the notice: {events}")
        else:
            require("unload" not in events, f"worker read the unload before exiting: {events}")
        require("unexpected released reply" not in server_log.read_text(), "pending unload rejected a release")
        status, result = generation(port)
        require(status == 200 and result.get("done"), f"generation after expiry failed: {status} {result}")
        events = worker_log.read_text().splitlines()
        require(events.count("load") == 2 and f"Reloading {MODEL} on chip 0 (released at " in server_log.read_text(),
                f"expiry did not retain the release for reload: {events}")
        expected_workers = 1 if mode == "unload_release_fail" else 2
        require(sum(line.startswith("pid ") for line in events) == expected_workers,
                f"wrong worker reuse after expiry: {events}")


def check_sse_alias(directory):
    alias = "alias\ndata: injected"
    (directory / "home/aliases.json").write_text(json.dumps({alias: {"repo": "release/stub"}}))
    with serve(directory, "sse-alias", "release") as (_, port, _, _, gate):
        require(generation(port)[0] == 200, "initial generation failed")
        wait_released(port, REASON)
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
        deadline = time.monotonic() + 30
        try:
            body = body_for("/v1/completions")
            body["model"] = alias
            before(deadline, lambda: connection.request(
                "POST", "/v1/completions", json.dumps(body), {"Content-Type": "application/json"}))
            response = before(deadline, connection.getresponse)
            require(response.status == 200, f"alias stream returned {response.status}")
            first = before(deadline, response.readline)
            require(first == b": reloading aliasdata: injected\n", f"unsafe SSE comment: {first!r}")
            gate.touch()
            tail = before(deadline, response.read)
            require(b"\ndata: injected" not in first + tail, "alias produced an injected SSE event")
        finally:
            connection.close()


def check_routing(directory):
    with serve(directory, "routing", "routing", devices=(0, 1)) as (_, port, worker_log, _, gate):
        results = []

        def submit(model):
            try:
                results.append((model, request(port, "/api/generate", {
                    "model": model, "prompt": "x", "raw": True, "stream": False,
                    "keep_alive": -1, "options": {"num_predict": 1},
                }, timeout=25)))
            except Exception as error:
                results.append((model, error))

        threads = []
        try:
            for chip, model in enumerate((OTHER_MODEL, THIRD_MODEL)):
                thread = threading.Thread(target=submit, args=(model,), daemon=True)
                threads.append(thread)
                thread.start()
                marker = f"generate-device {chip} {model.rsplit('/', 1)[1]}"
                wait_until(lambda: worker_log.exists() and marker in worker_log.read_text(),
                           f"chip {chip} did not start its blocking request")
            for _ in range(2):
                thread = threading.Thread(target=submit, args=(MODEL,), daemon=True)
                threads.append(thread)
                thread.start()
                time.sleep(0.3)
                require(thread.is_alive(), "routing request did not queue")
        finally:
            gate.touch()
            for thread in threads:
                thread.join(timeout=30)
            require(all(not thread.is_alive() for thread in threads), "routing requests did not finish")
        require(len(results) == 4 and all(isinstance(value, tuple) and value[0] == 200 for _, value in results),
                f"routing setup failed: {results}")

        def ready():
            current = state(port)
            return (current if any(item["chip"] == 0 and item["model"] == MODEL for item in current["released"])
                    and any(item["chip"] == 1 and item["model"] == MODEL for item in current["models"]) else None)

        wait_until(ready, "did not obtain a released copy on chip 0 and a loaded copy on chip 1")
        events = worker_log.read_text().splitlines()
        loads = sum(line.startswith("load-device ") for line in events)
        chip_one_generations = events.count("generate-device 1 stub")
        status, result = generation(port)
        require(status == 200 and result.get("done"), f"routed generation failed: {result}")
        events = worker_log.read_text().splitlines()
        require(sum(line.startswith("load-device ") for line in events) == loads
                and events.count("generate-device 1 stub") == chip_one_generations + 1,
                f"loaded copy was not preferred to released copy: {events}")


def check_startup_cleanup(directory):
    log = directory / "worker-check-cleanup.log"
    try:
        with serve(directory, "check-cleanup", "check_hang", startup_timeout=1, expected_start_failure=True):
            raise RuntimeError("hanging worker check unexpectedly started the server")
    except RuntimeError as error:
        require(str(error) == "serve did not start", f"unexpected startup failure: {error}")
    lines = log.read_text().splitlines()
    pid = next(int(line.split()[1]) for line in lines if line.startswith("check-pid "))

    def stopped():
        rows = subprocess.check_output(["ps", "-axo", "pgid=,stat="], text=True, timeout=3)
        return not any(int(group) == pid and not status.startswith("Z")
                       for group, status in (line.split() for line in rows.splitlines()))

    wait_until(stopped, "worker-check process group survived cleanup", timeout=5)


def interrupt(signum, _frame):
    raise SystemExit(128 + signum)


binary = Path(sys.argv[1]).resolve(strict=True)
stub = Path(sys.argv[2]).resolve(strict=True)
for number in SIGNALS:
    signal.signal(number, interrupt)
with tempfile.TemporaryDirectory(prefix="release-") as temporary:
    directory = Path(temporary)
    for name in ("stub", "other", "third", "forecast"):
        install_stub_export(directory / "home", name)
    for index, path in enumerate(("/api/generate", "/api/chat", "/v1/completions", "/v1/chat/completions")):
        check_stream(directory, path, index)
        check_committed_reload_limit(directory, path, index)
    check_exit(directory)
    check_clearing(directory)
    check_protocol_errors(directory)
    check_reload_limit(directory)
    for mode in ("release_before_reply", "exit_before_result", "release_then_exit"):
        for forecast in (False, True):
            check_before_first_result(directory, mode, forecast)
    check_error_not_replayed(directory)
    check_controlled_interleavings(directory)
    check_failed_load_recovery(directory)
    check_release_then_exit(directory)
    check_unload_exit(directory)
    for mode in ("forecast_exit_wait", "reload_exit_wait"):
        check_forecast_waiting_for_exit(directory, mode)
    for mode in ("unload_release_fail", "unload_exit", "unload_release_exit", "unload_release_success"):
        check_unload_pending_notice(directory, mode)
    check_sse_alias(directory)
    check_routing(directory)
    check_startup_cleanup(directory)

print("Release checks passed.")
PY
