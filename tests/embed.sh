#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 /path/to/otensix" >&2
    exit 2
fi

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 - "$1" "$test_dir/stub_worker.py" <<'PY'
import base64
from contextlib import contextmanager, suppress
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from uuid import uuid4


BINARY, STUB = (Path(path).resolve(strict=True) for path in sys.argv[1:])
OLLAMA = "/api/embed"
OPENAI = "/v1/embeddings"
MODEL = "hf.co/embed/text"
METADATA = dict(version=1, pooling="last_token", dimensions=2, min_dimensions=1, reduction="prefix")
PAIR = [(0.6, 0.8), (-0.0, 1.0)]
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def until(condition, message, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = condition()
        if value:
            return value
        time.sleep(0.025)
    raise TimeoutError(message)


@contextmanager
def deadline(seconds):
    def expired(_signum, _frame):
        raise TimeoutError("HTTP wall-clock deadline")

    previous = signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, seconds)
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def interrupt(signum, _frame):
    raise SystemExit(128 + signum)


@contextmanager
def defer_interrupts():
    pending = []
    previous = {number: signal.signal(number, lambda signum, _: pending.append(signum)) for number in SIGNALS}
    try:
        yield pending
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


def shutdown_group(pid, number):
    with suppress(ProcessLookupError, PermissionError):
        os.killpg(pid, number)


def groups_alive(groups):
    rows = subprocess.check_output(["ps", "-axo", "pgid=,stat="], text=True, timeout=3)
    return {int(group) for group, status in (line.split() for line in rows.splitlines())
            if int(group) in groups and not status.startswith("Z")}


class Fixture:
    def __init__(self, path, home, mode, keep_alive="-1"):
        path.mkdir()
        self.worker_log = path / "worker.log"
        self.worker_log.touch()
        self.server_log = path / "server.log"
        self.gate = path / "gate"
        self.script = path / "embedding-worker.py"
        self.script.symlink_to(STUB)
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
        self.env = dict(os.environ, OTENSIX_HOME=str(home),
                        OTENSIX_HOST=f"127.0.0.1:{self.port}", LOG_LEVEL="debug",
                        OTENSIX_KEEP_ALIVE=keep_alive, OTENSIX_START_TIMEOUT="5", OTENSIX_CANCEL_TIMEOUT="1",
                        OTENSIX_STUB_LOG=str(self.worker_log), OTENSIX_STUB_CHECK_LOG=str(self.worker_log),
                        OTENSIX_STUB_IGNORE_EXIT="0", OTENSIX_STUB_MODE=mode,
                        OTENSIX_STUB_GATE=str(self.gate), OTENSIX_STUB_ONCE=str(path / "once"),
                        OTENSIX_WORKER_COMMAND=f"{sys.executable} {self.script}")
        for name in ("OTENSIX_STUB_HELLO_DELAY", "OTENSIX_STUB_REQUEST"):
            self.env.pop(name, None)

    def events(self, kind):
        return [json.loads(line[len(kind) + 1:]) for line in self.worker_log.read_text().splitlines()
                if line.startswith(kind + " ")]

    def log_contains(self, value):
        return value in self.worker_log.read_text()

    def count(self, event):
        return self.worker_log.read_text().splitlines().count(event)

    def worker_groups(self, parent=None):
        groups = set()
        if parent is not None:
            rows = subprocess.check_output(["ps", "-axo", "pid=,ppid=,pgid="], text=True, timeout=3)
            children = {parent}
            processes = [tuple(map(int, line.split())) for line in rows.splitlines()]
            while True:
                descendants = {pid for pid, ppid, _ in processes if ppid in children} - children
                if not descendants:
                    break
                children.update(descendants)
            groups.update(group for pid, _, group in processes if pid in children and group > 1)
        for line in self.worker_log.read_text().splitlines():
            if line.startswith(("pid ", "check-pid ")):
                pid = int(line.split()[1])
                with suppress(ProcessLookupError, PermissionError):
                    if os.getpgid(pid) == pid:
                        groups.add(pid)
        for child in self.events("embed-descendant"):
            with suppress(ProcessLookupError, PermissionError):
                if os.getpgid(child["pid"]) == child["group"]:
                    groups.add(child["group"])
        # The unique script path identifies a child interrupted before its pid was logged.
        pids = subprocess.run(["pgrep", "-f", str(self.script)], capture_output=True, text=True, timeout=3)
        for value in pids.stdout.splitlines():
            pid = int(value)
            with suppress(ProcessLookupError, PermissionError):
                if os.getpgid(pid) == pid:
                    groups.add(pid)
        return groups

    @contextmanager
    def child(self, *arguments, output=subprocess.PIPE, errors=subprocess.PIPE):
        process = None
        try:
            with defer_interrupts() as pending:
                process = subprocess.Popen([BINARY, *arguments], env=self.env, start_new_session=True,
                                           stdout=output, stderr=errors)
            if pending:
                interrupt(pending[0], None)
            yield process
        finally:
            with defer_interrupts() as pending:
                if process is not None:
                    groups = {process.pid}
                    try:
                        if process.poll() is None:
                            shutdown_group(process.pid, signal.SIGSTOP)
                        if arguments[0] in ("serve", "embed"):
                            groups.update(self.worker_groups(process.pid))
                    finally:
                        for group in groups:
                            shutdown_group(group, signal.SIGKILL)
                        process.wait(timeout=5)
                        for stream in (process.stdout, process.stderr):
                            if stream is not None:
                                stream.close()
                    until(lambda: not groups_alive(groups), "test child processes survived cleanup", timeout=5)
            if pending:
                interrupt(pending[0], None)

    @contextmanager
    def serve(self, context=35):
        with self.server_log.open("wb") as output, self.child(
            "serve", "--context-length", str(context), output=output, errors=subprocess.STDOUT
        ) as process:
            def ready():
                require(process.poll() is None, "serve exited before listening")
                try:
                    return self.request("/api/version")[0] == 200
                except (OSError, http.client.HTTPException):
                    return False

            try:
                until(ready, "serve startup deadline")
                yield process
            except BaseException:
                print(self.server_log.read_text()[-6000:], file=sys.stderr)
                print(self.worker_log.read_text()[-6000:], file=sys.stderr)
                raise

    @contextmanager
    def connect(self, path, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=12)
        try:
            with deadline(12):
                if body is None:
                    connection.request("GET", path)
                else:
                    data = body if isinstance(body, bytes) else json.dumps(body).encode()
                    connection.request("POST", path, data, {"Content-Type": "application/json"})
            yield connection
        finally:
            connection.close()

    def request(self, path, body=None):
        with self.connect(path, body) as connection:
            return reply(connection)

    def cli(self, *arguments):
        with self.child(*arguments) as process:
            output, errors = process.communicate(timeout=12)
            return process.returncode, output, errors

    def state(self):
        status, data = self.request("/api/ps")
        require(status == 200 and set(data) == {"models", "released", "loading"}, data)
        return data


def reply(connection):
    with deadline(12):
        response = connection.getresponse()
        require(response.getheader("Content-Type") == "application/json", response.headers)
        return response.status, json.loads(response.read())


def silent(connection):
    require(not select.select([connection.sock], [], [], 0.15)[0], "HTTP replied before the terminal frame")


def wait_for_queued_embed(fixture):
    until(lambda: "Embedding queued on chip" in fixture.server_log.read_text(), "embed queue deadline")


def body(text="x", **fields):
    return dict(model=MODEL, input=text) | fields


def response(fixture, path, data, status=200, param=None):
    received, result = fixture.request(path, data)
    require(received == status, (path, str(data)[:256], received, str(result)[:256], status))
    if status >= 400:
        require(set(result) == {"error"}, result)
        error = result["error"]
        if path == OPENAI:
            require(set(error) == {"message", "type", "param", "code"} and error["param"] == param, error)
            require(error["type"] == ("server_error" if status >= 500 else "invalid_request_error"), error)
        else:
            require(isinstance(error, str) and error, error)
    return result


def install(home, name, metadata=None, context=57, model_type="qwen3", image=False, commit="0" * 40,
            install_id=None, weights=b"", **config_fields):
    export = home / f"models/embed/{name}/@root"
    export.mkdir(parents=True, exist_ok=True)
    config = dict(model_type=model_type, max_position_embeddings=context) | config_fields
    vocab = {"x": 0}
    tokenizer_config = {"tokenizer_class": "PreTrainedTokenizerFast", "chat_template": "x"}
    tokenizer = {"model": {"type": "BPE", "vocab": vocab, "merges": []}}
    if image:
        added = ["<|vision_start|>", "<|image_pad|>", "<|vision_end|>"]
        config.update(vision_start_token_id=1, image_token_id=2, vision_end_token_id=3)
        vocab.update({token: index for index, token in enumerate(added, 1)})
        tokenizer["added_tokens"] = [
            dict(id=vocab[token], content=token, special=True, single_word=False, lstrip=False,
                 rstrip=False, normalized=False) for token in added
        ]
        tokenizer_config["chat_template"] = "".join(added) + "x"
    files = {"config.json": config, "tokenizer.json": tokenizer, "tokenizer_config.json": tokenizer_config}
    if metadata is not None:
        config["hidden_size"] = config_fields.get("hidden_size", metadata["dimensions"])
        files.update({"embedding.json": metadata, "quant4.json": {}, "model.safetensors": weights})
    entries = []
    for filename, value in files.items():
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        (export / filename).write_bytes(data)
        entries.append(dict(path=filename, size=len(data), sha256=hashlib.sha256(data).hexdigest(),
                            git_oid=hashlib.sha1(data).hexdigest()))
    manifest = home / f"manifests/hf.co/embed/{name}/@root.json"
    manifest.parent.mkdir(parents=True, exist_ok=True)
    payload = dict(commit=commit, pulled_at="2026-12-08T00:00:00Z", files=entries)
    if install_id is not None:
        payload["install_id"] = str(install_id)
    manifest.write_text(json.dumps(payload))


def float_bytes(vector):
    return struct.pack(f"<{len(vector)}f", *vector)


def check_routes(fixture):
    with fixture.serve():
        texts = [" \t한글 ", "x"]
        result = response(fixture, OLLAMA, body(texts, model="stub", truncate=None, dimensions=None,
                                               options=None, keep_alive=None))
        tokens = sum(len(text.encode()) + 1 for text in texts)
        require(set(result) == {"model", "embeddings", "total_duration", "load_duration", "prompt_eval_count"}, result)
        require(result["model"] == "stub" and result["prompt_eval_count"] == tokens, result)
        require([float_bytes(row) for row in result["embeddings"]] == list(map(float_bytes, PAIR)), result)
        require(type(result["total_duration"]) is int and type(result["load_duration"]) is int
                and result["total_duration"] >= result["load_duration"] > 0, result)
        require(fixture.events("embed-frame")[0] == dict(
            type="embed", id=fixture.events("embed-frame")[0]["id"], inputs=texts, pooling="model", normalize=True,
            truncate=True, dimensions=None, max_tokens=35, dtype="f32"), "unexpected default embed frame")
        load = fixture.events("load-frame")[0]
        require((load["max_seq"], load["device_id"], load["trace"], load["trace_mb"], load["kernels"])
                == (64, 0, False, 0, False), load)
        floating = response(fixture, OPENAI, body(texts, model="stub", dimensions=None, encoding_format=None, user=None))
        require(set(floating) == {"object", "data", "model", "usage"} and floating["model"] == "stub"
                and floating["object"] == "list" and floating["usage"] == dict(prompt_tokens=tokens, total_tokens=tokens),
                floating)
        packed = response(fixture, OPENAI, body(texts, encoding_format="base64", user="é" * 512))
        require(len(floating["data"]) == len(packed["data"]) == len(PAIR), (floating, packed))
        for index, (row, encoded, vector) in enumerate(zip(floating["data"], packed["data"], PAIR)):
            require(row == dict(object="embedding", index=index, embedding=row["embedding"]), row)
            expected = float_bytes(vector)
            require(float_bytes(row["embedding"]) == expected
                    and encoded == dict(object="embedding", index=index,
                                        embedding=base64.b64encode(expected).decode()), (row, encoded))
        require(fixture.events("embed-frame")[-1]["truncate"] is False, "OpenAI must refuse truncation")
        reuse = response(fixture, OLLAMA, body("x" * 40, truncate=True, dimensions=1, options={}, keep_alive="-1s"))
        require(reuse["embeddings"] == [[1]] and reuse["prompt_eval_count"] == 35 and reuse["load_duration"] == 0, reuse)
        require(fixture.count("load") == 1 and fixture.state()["models"][0].get("expires_at") is None, fixture.state())
        for path, request in [(OLLAMA, body("x" * 40, truncate=False)), (OPENAI, body("x" * 40)),
                              (OPENAI, body(["x", "y" * 40])), (OPENAI, body("@empty-tokens"))]:
            response(fixture, path, request, 400, "input")
        for text, param in [("@backend-input", "input"), ("@internal-param", None), ("@wrong-model", "model")]:
            response(fixture, OPENAI, body(text), 400, param)
        response(fixture, "/api/generate", dict(model=MODEL, prompt="x", stream=False), 400)
        require(response(fixture, OLLAMA, body(" "))["load_duration"] == 0 and fixture.count("load") == 1,
                "recoverable validation errors evicted the model")
        response(fixture, OPENAI, body("@reply-too-large"), 500)
        require(response(fixture, OLLAMA, body())["load_duration"] == 0 and fixture.count("load") == 1,
                "recoverable oversize reply evicted the model")
        fixed = "hf.co/embed/fixed"
        response(fixture, OPENAI, body(model=fixed, dimensions=1), 400, "dimensions")
        response(fixture, OPENAI, body(model=fixed, dimensions=2, encoding_format="float"))
        require(fixture.events("embed-frame")[-1]["max_tokens"] == 33, "model context limit was ignored")
        shrunk = response(fixture, OLLAMA, body("x" * 40, model="hf.co/embed/small-allocation", keep_alive=0))
        require(shrunk["prompt_eval_count"] == 32 and not fixture.state()["models"], shrunk)
        response(fixture, OLLAMA, body(keep_alive="150ms"))
        until(lambda: not fixture.state()["models"], "keep-alive did not expire")
        require(not fixture.state()["released"], fixture.state())


def check_queued_install(fixture, home):
    install(home, "text", METADATA, install_id=uuid4())
    with fixture.serve(), fixture.connect(OLLAMA, body("@hold")) as first:
        until(lambda: fixture.events("embed-start"), "first embed start deadline")
        manifest = home / "manifests/hf.co/embed/text/@root.json"
        with fixture.connect(OLLAMA, body()) as queued:
            wait_for_queued_embed(fixture)
            with (home / "blobs/partial/.lock").open("r+b") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                manifest.write_text(json.dumps(json.loads(manifest.read_text()) | {"install_id": str(uuid4())}))
            fixture.gate.touch()
            require(reply(first)[0] == 200, "original install did not finish embedding")
            status, updated = reply(queued)
        require(status == 200, updated)
        require(updated["load_duration"] > 0 and fixture.count("load") == 2 and fixture.count("unload") == 1,
                "queued request did not load the new install of the same revision")
        require(response(fixture, OLLAMA, body())["load_duration"] == 0 and fixture.count("load") == 2,
                "resident worker was labeled with the wrong install")


def check_install_during_load(fixture, home, name, changes, *, fail_load=False):
    install(home, name, METADATA, install_id=uuid4())
    export = home / f"models/embed/{name}/@root"
    request = body(model=f"hf.co/embed/{name}")
    with fixture.serve(), fixture.connect(OLLAMA, request) as active:
        for attempt in range(1, min(changes + 1, 3) + 1):
            until(lambda: len(fixture.events("load-gated")) == attempt, "load gate deadline")
            require(fixture.request("/api/tags")[0] == 200, "store list blocked during worker load")
            if attempt <= changes:
                with (home / "blobs/partial/.lock").open("r+b") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    if fail_load:
                        export.rename(export.with_name(f".old-{attempt}"))
                        fixture.gate.touch()
                        until(lambda: len(fixture.events("load-missing")) == attempt, "load failure deadline")
                    metadata = METADATA | {"dimensions": METADATA["dimensions"] + attempt}
                    install(home, name, metadata, commit=f"{attempt:040x}", install_id=uuid4())
            if not fail_load or attempt > changes:
                fixture.gate.touch()
        status, result = reply(active)
        if not fail_load:
            require(fixture.count("unload") == changes, "each changed install must be unloaded")
        if changes > 2:
            require(status == 503 and "reload limit of 2" in result["error"], (status, result))
            require(fixture.count("load") == 3 and not fixture.events("embed-frame"),
                    "repeated installs exceeded the reload limit or dispatched an embed")
        else:
            require(status == 200 and len(result["embeddings"][0]) == METADATA["dimensions"] + changes,
                    (status, result))
            require(fixture.count("load") == changes + 1 and len(fixture.events("embed-frame")) == 1,
                    "only a verified install should run an embed")
            require(response(fixture, OLLAMA, request)["load_duration"] == 0,
                    "the verified install was not reused")


def check_rollback_during_load(fixture, home):
    name = "rollback"
    install(home, name, METADATA, install_id=uuid4(), weights=b"A")
    request = body(model=f"hf.co/embed/{name}")

    def replace(commit, weights):
        with (home / "blobs/partial/.lock").open("r+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            install(home, name, METADATA, commit=commit, install_id=uuid4(), weights=weights)

    with fixture.serve(), fixture.connect(OLLAMA, request) as active:
        until(lambda: len(fixture.events("load-gated")) == 1, "first load did not reach the gate")
        replace("1" * 40, b"B")
        fixture.gate.touch()
        until(lambda: fixture.events("load-weights") == ["B"], "worker did not read B")
        replace("0" * 40, b"A")
        fixture.gate.touch()
        until(lambda: len(fixture.events("load-gated")) == 2, "rollback did not trigger a fresh load")
        fixture.gate.touch()
        until(lambda: fixture.events("load-weights") == ["B", "A"], "worker did not read A")
        fixture.gate.touch()
        status, result = reply(active)
        require(status == 200 and fixture.count("unload") == 1 and len(fixture.events("embed-frame")) == 1,
                (status, result))
        require(response(fixture, OLLAMA, request)["load_duration"] == 0, "rolled-back install was not reused")


def check_refusals(fixture):
    with fixture.serve():
        response(fixture, "/api/embeddings", dict(model=MODEL, prompt="x"), 400)
        require("/api/embed" in fixture.request("/api/embeddings", {})[1]["error"], "legacy message lacks route")
        invalid = {
            "model": [None, "", " \t\n", 4, []],
            "input": [None, "", [], [""], [1, 2], [["x"]], ["x", 2], ["x", None],
                      {"text": "x", "image": "eA=="}, [{"text": "x"}], ["x"] * 65],
            "dimensions": [True, False, 0, -1, 3, 16385, 1.0, 1.5, "2", [], {}],
        }
        for path in (OLLAMA, OPENAI):
            response(fixture, path, {"model": MODEL}, 400, "input")
            response(fixture, path, {"input": "x"}, 400, "model")
            response(fixture, path, body(model="does-not-exist"), 404, "model")
            response(fixture, path, b"[1, 2]", 400)
            response(fixture, path, b'{"model":', 400)
            response(fixture, path, body(stream=None), 400, "stream")
            for field, cases in invalid.items():
                for value in cases:
                    response(fixture, path, body(**{field: value}), 400, field)
            for name in ("llm", "image", "bad-metadata", "bad-context", "bad-hidden", "bad-reduction", "bad-pooling",
                         "bad-version", "bad-flags"):
                response(fixture, path, body(model=f"hf.co/embed/{name}"), 400, "model")
            frame = json.dumps(body()).encode()
            at_limit = frame + b" " * (1024 * 1024 - len(frame))
            response(fixture, path, at_limit + b" ", 413)
            response(fixture, path, at_limit)
        for field, cases in {
            "truncate": [0, "false", []], "keep_alive": [True, [], {}, "eventually", 9e9],
            "options": [{"temperature": None}, [], False, "{}", 1], "user": [None], "encoding_format": [None],
        }.items():
            for value in cases:
                response(fixture, OLLAMA, body(**{field: value}), 400)
        for field, cases in {
            "truncate": [None, False], "keep_alive": [None], "options": [{}, None],
            "user": [False, [], "é" * 513], "encoding_format": [False, "BASE64", "int8", {}],
        }.items():
            for value in cases:
                response(fixture, OPENAI, body(**{field: value}), 400, field)

        for name in ("missing-loaded", "bad-loaded", "different-loaded"):
            response(fixture, OPENAI, body(model=f"hf.co/embed/{name}"), 400, "model")
        response(fixture, OPENAI, body(model="hf.co/embed/model-error"), 500)
        response(fixture, OLLAMA, body())


def check_cli(fixture):
    status, output, errors = fixture.cli("embed", "stub", "x", "한글")
    require(status == 0 and output.count(b"\n") == 1 and output.endswith(b"\n"), (status, output, errors))
    require([float_bytes(value) for value in json.loads(output)] == list(map(float_bytes, PAIR)), output)
    require(fixture.events("load-frame")[-1]["max_seq"] == 64 and fixture.events("embed-frame")[-1]["max_tokens"] == 57
            and fixture.events("embed-frame")[-1]["truncate"] is False, "wrong CLI defaults or model limit")
    status, output, errors = fixture.cli("embed", "hf.co/embed/large", "x", "--dimensions", "1")
    require(status == 0 and json.loads(output) == [[1]], (status, output, errors))
    require(fixture.events("load-frame")[-1]["max_seq"] == 4096
            and fixture.events("embed-frame")[-1]["max_tokens"] == 4096, "wrong CLI default context")
    status, output, errors = fixture.cli("embed", MODEL, "--device-id", "2", "--max-seq", "3",
                                         "--dimensions", "1", "--truncate", "--", "-begin")
    require(status == 0 and json.loads(output) == [[1]] and output.count(b"\n") == 1, (status, output, errors))
    frame = fixture.events("embed-frame")[-1]
    load = fixture.events("load-frame")[-1]
    require(frame["inputs"] == ["-begin"] and frame["max_tokens"] == 3 and frame["truncate"]
            and load["max_seq"] == 32 and load["device_id"] == 2, (frame, load))
    for arguments in [(MODEL,), (MODEL, ""), (MODEL, "x", "--dimensions", "3"), (MODEL, "x", "--max-seq", "0"),
                      ("missing", "x"), ("hf.co/embed/llm", "x"), (MODEL, "x" * 60), (MODEL, *(["x"] * 65))]:
        status, output, errors = fixture.cli("embed", *arguments)
        require(status != 0 and not output and errors, (arguments, status, output, errors))
    with fixture.child("embed", MODEL, "@hold") as process:
        until(lambda: fixture.events("embed-frame")[-1]["inputs"] == ["@hold"]
              and fixture.events("embed-start")[-1:] == [fixture.events("embed-frame")[-1]["id"]], "CLI start deadline")
        process.send_signal(signal.SIGINT)
        output, errors = process.communicate(timeout=10)
        require(process.returncode == 130 and not output, (process.returncode, output, errors))
        require(fixture.events("embed-terminal")[-1]["kind"] == "cancel", "CLI interrupt did not cancel")


def check_frames(fixture):
    with fixture.serve(context=5000):
        response(fixture, OPENAI, body(model="hf.co/embed/frame-limit"))
        response(fixture, OPENAI, body("@metadata-limit"))
        response(fixture, OPENAI, body("@within-tolerance"))
        response(fixture, OPENAI, body("@too-many-vectors"), 500)
        require("embed_result exceeds its wire limits" in fixture.server_log.read_text() and not fixture.state()["models"],
                "oversized vector list did not fail wire validation")
        response(fixture, OPENAI, body())
        for fault in (
            "too-large-frame", "truncated", "missing-start", "start-twice", "bad-start-id", "bad-result-id",
            "bad-error-id", "missing-param", "bad-encoding", "bad-dtype", "bad-width", "float-width", "wrong-bytes",
            "bad-vector-count", "bad-base64", "bad-padding", "escaped-vector", "nan", "infinity", "zero", "not-unit",
            "metadata-oversize", "bad-tokens", "bool-tokens", "negative-time", "nonfinite-time",
            "oom", "internal", "release-wrong-ack", "release-after-start", "exit-after-start",
        ):
            dispatches = len(fixture.events("embed-frame"))
            response(fixture, OPENAI, body("@" + fault), 500)
            require(len(fixture.events("embed-frame")) == dispatches + 1 and not fixture.state()["models"],
                    f"{fault} was replayed or the failed model stayed resident")
            response(fixture, OLLAMA, body())
        response(fixture, OLLAMA, body("@duplicate-terminal"))
        until(lambda: not fixture.state()["models"] and "unexpected embed_result" in fixture.server_log.read_text(),
              "duplicate terminal reply failed to evict the worker")
        response(fixture, OLLAMA, body())
        large = "hf.co/embed/large"
        response(fixture, OPENAI, body(["@too-many-tokens"] + ["x"] * 60, model=large, dimensions=1), 500)
        frame = fixture.events("embed-frame")[-1]
        require(frame["max_tokens"] == 5000 and len(frame["inputs"]) == 61 and not fixture.state()["models"],
                "oversized batch token count did not evict the worker")
        texts = ["x" * 4_999] * 60
        tokens_at_limit = response(fixture, OLLAMA, body(texts, model=large, dimensions=1))
        require(tokens_at_limit["prompt_eval_count"] == 300_000 and len(tokens_at_limit["embeddings"]) == 60,
                "300,000 tokens were refused")
        response(fixture, OPENAI, body(texts + ["x"], model=large, dimensions=1), 400, "input")
        result = response(fixture, OPENAI, body(["x"] * 64, model=large, encoding_format="base64"))
        rows = result["data"]
        require(len(rows) == 64 and result["usage"] == dict(prompt_tokens=128, total_tokens=128), "large reply shape")
        for index, row in enumerate(rows):
            vector = base64.b64decode(row["embedding"], validate=True)
            require(row["index"] == index and len(vector) == 16384 * 4
                    and vector == float_bytes(PAIR[index % 2]) + b"\0" * ((16384 - 2) * 4), index)


def check_release(fixture):
    with fixture.serve():
        with fixture.connect(OLLAMA, body("@release-first")) as connection:
            until(lambda: fixture.log_contains("released-before-embed-error"), "release notice deadline")
            empty = fixture.state()
            require(not empty["models"] and not empty["loading"] and len(empty["released"]) == 1, empty)
            status, output, errors = fixture.cli("ps")
            require(status == 0 and b"released" in output, (status, output, errors))
            silent(connection)
            require(fixture.count("load") == 1, "reload started before the terminal acknowledgment")
            fixture.gate.with_suffix(".ack").touch()
            def loading():
                entries = fixture.state()["loading"]
                return entries and entries[0].get("detail") == "waitingfor device" and entries[0]["reload"]
            until(loading, "reload status deadline")
            status, output, errors = fixture.cli("ps")
            require(status == 0 and b"reloading" in output and b"waitingfor device" in output, (status, output, errors))
            silent(connection)
            fixture.gate.touch()
            status, result = reply(connection)
        require(status == 200 and result["total_duration"] >= result["load_duration"] > 0, result)
        require(fixture.count("load") == 2 and fixture.count("embed") == 2, "request did not reload exactly once")
        terminal = fixture.events("embed-terminal")
        require([row["type"] for row in terminal] == ["error", "embed_result"]
                and len({row["id"] for row in terminal}) == 2, terminal)
        loaded = fixture.state()
        require(len(loaded["models"]) == 1 and not loaded["released"] and not loaded["loading"], loaded)


def check_release_cases(fixture, action, loads, dispatches, status=200):
    with fixture.serve():
        response(fixture, OLLAMA, body(action), status)
        require(fixture.count("load") == loads and fixture.count("embed") == dispatches,
                (action, fixture.count("load"), fixture.count("embed")))
        if action in ("@idle-release", "@idle-exit", "@release-repeat"):
            state = until(lambda: (value if (value := fixture.state())["released"] else None),
                          "released state deadline")
            reason = state["released"][0]["reason"]
            require(not state["models"] and len(state["released"]) == 1, state)
            if action == "@idle-exit":
                require(reason == "the worker exited with status 0", reason)
            if action == "@idle-release":
                stopped = dict(model=MODEL, keep_alive=0, stream=False)
                response(fixture, "/api/generate", stopped)
                require(not fixture.state()["released"], "explicit unload did not clear the release")
        response(fixture, OLLAMA, body())
        require(len(fixture.state()["models"]) == 1 and not fixture.state()["released"], fixture.state())


def check_fifo(fixture):
    with fixture.serve(), fixture.connect(OLLAMA, body("@hold")) as first:
        until(lambda: fixture.events("embed-start"), "first embed start deadline")
        llm = dict(model="hf.co/embed/llm", prompt="x", raw=True, stream=False)
        image = dict(model="hf.co/embed/image", prompt="x", stream=False, images=["eA=="])
        with fixture.connect("/api/generate", llm) as second:
            until(lambda: "Generation queued at position 1" in fixture.server_log.read_text(), "LLM queue deadline")
            with fixture.connect("/api/generate", image) as third:
                until(lambda: "Generation queued at position 2" in fixture.server_log.read_text(), "image queue deadline")
                with fixture.connect(OPENAI, body("last")) as fourth:
                    silent(first)
                    silent(fourth)
                    require(fixture.count("load") == 1 and fixture.count("embed") == 1
                            and fixture.count("generate") == 0, "overlapping jobs used one chip")
                    fixture.gate.touch()
                    require([reply(c)[0] for c in (first, second, third, fourth)] == [200] * 4, "FIFO job failed")
        require(fixture.events("generate-frame") == [dict(model="llm", image=False), dict(model="image", image=True)],
                "generation jobs reordered or image frame was lost")
        events = [line for line in fixture.worker_log.read_text().splitlines()
                  if line in ("load", "embed", "unload", "generate")]
        require(events == ["load", "embed", "unload", "load", "generate", "unload", "load", "generate",
                           "unload", "load", "embed"], events)


def check_disconnect(fixture, action, healthy):
    with fixture.serve():
        with fixture.connect(OLLAMA, body(action)) as active:
            until(lambda: fixture.events("embed-frame"), "active embed dispatch deadline")
            if action != "@hold-before":
                until(lambda: fixture.events("embed-start"), "active embed start deadline")
            if not healthy:
                descendant = until(lambda: fixture.events("embed-descendant"), "worker descendant deadline")[0]
            with fixture.connect(OPENAI, body("queued and disconnected")) as queued:
                wait_for_queued_embed(fixture)
                silent(queued)
            silent(active)
        until(lambda: fixture.events("embed-cancel"), "disconnect did not send cancel")
        if healthy:
            terminal = until(lambda: fixture.events("embed-terminal"), "cancel acknowledgment deadline")
            require(len(terminal) == 1 and terminal[0]["kind"] == "cancel", terminal)
        result = response(fixture, OLLAMA, body())
        if not healthy:
            require(not groups_alive({descendant["group"]}), "worker group survived cancellation watchdog")
        require((result["load_duration"] == 0) == healthy, "cancel reuse/eviction mismatch")
        require([event["inputs"] for event in fixture.events("embed-frame")] == [[action], ["x"]],
                "disconnected queued work was dispatched")
        require(fixture.count("load") == (1 if healthy else 2), "incorrect worker load count after cancellation")


def check_disconnect_during_load(fixture, escaped_helper=False):
    with fixture.serve(), fixture.connect(OLLAMA, body("disconnected during load")) as active:
        group = until(lambda: fixture.events("load-blocked"), "load deadline")[0]
        if escaped_helper:
            helper = until(lambda: fixture.events("embed-descendant"), "escaped helper deadline")[0]
        with fixture.connect(OPENAI, body("after canceled load")) as queued:
            wait_for_queued_embed(fixture)
            active.close()
            require(reply(queued)[0] == 200, "queued request did not recover from canceled load")
        require(not groups_alive({group}), "loading worker survived disconnect")
        if escaped_helper:
            require(groups_alive({helper["group"]}), "escaped helper did not hold the pipes")
            fixture.gate.touch()
            closed = until(lambda: fixture.events("closed-pipes"), "parent pipe closure deadline")
            require(closed == [[1, 2]], "parent readers remained open after forced shutdown")
        require(fixture.count("load") == 2
                and [event["inputs"] for event in fixture.events("embed-frame")] == [["after canceled load"]],
                "disconnected load dispatched work or prevented the next load")


def check_shutdown(fixture):
    with fixture.serve() as server, fixture.connect(OLLAMA, body("@hold")) as active:
        until(lambda: fixture.events("embed-start"), "shutdown embed start deadline")
        with fixture.connect(OPENAI, body("queued")) as queued:
            wait_for_queued_embed(fixture)
            silent(queued)
            server.send_signal(signal.SIGTERM)
            require(reply(active)[0] == 503 and reply(queued)[0] == 503, "shutdown did not return 503")
        require(server.wait(timeout=12) == 0, "serve failed to shut down")
        require(fixture.count("embed") == 1 and fixture.events("embed-terminal")[-1]["kind"] == "cancel",
                "shutdown did not cancel only active worker work")
        require(not groups_alive(fixture.worker_groups()), "worker survived serve shutdown")


for number in SIGNALS:
    signal.signal(number, interrupt)
with tempfile.TemporaryDirectory(prefix="embed-") as temporary:
    root = Path(temporary)
    home = root / "home"
    for name in ("text", "missing-loaded", "bad-loaded", "different-loaded", "frame-limit",
                 "model-error", "small-allocation"):
        install(home, name, METADATA)
    install(home, "fixed", METADATA | dict(min_dimensions=2, reduction="none"), context=33)
    install(home, "large", METADATA | dict(dimensions=16384), context=8192)
    install(home, "llm")
    install(home, "image", model_type="qwen3_vl", image=True)
    install(home, "bad-metadata", METADATA | dict(dimensions=True))
    install(home, "bad-context", METADATA, context=0)
    install(home, "bad-hidden", METADATA, hidden_size=3)
    install(home, "bad-reduction", METADATA | dict(reduction="none"))
    install(home, "bad-pooling", METADATA | dict(pooling="mean"))
    install(home, "bad-version", METADATA | dict(version=1.0))
    install(home, "bad-flags", METADATA, is_causal=False)
    (home / "aliases.json").write_text(json.dumps({"stub": {"repo": "embed/text"}}))

    def fixture(name, mode="embed", keep_alive="-1"):
        return Fixture(root / name, home, mode, keep_alive=keep_alive)

    check_routes(fixture("routes"))
    check_queued_install(fixture("queued-install"), home)
    check_rollback_during_load(fixture("rollback", "embed-load-rollback"), home)
    for name, changes, fail in [("install-load", 1, False), ("install-limit", 3, False),
                                ("install-failure", 1, True), ("install-failure-limit", 3, True)]:
        check_install_during_load(fixture(name, "embed-load-gate"), home, name, changes, fail_load=fail)
    check_refusals(fixture("refusals"))
    configured = fixture("configured", keep_alive="0")
    with configured.serve():
        response(configured, OPENAI, body())
        require(not configured.state()["models"] and configured.count("unload") == 1, "OpenAI keep-alive default ignored")
    old = fixture("old", "embed-old")
    with old.serve():
        response(old, OPENAI, body(), 400, "model")
        require(old.count("load") == 0, "worker without embed received load")
    check_cli(fixture("cli"))
    check_frames(fixture("frames"))
    check_release(fixture("release-ack", "embed-reloading"))
    for action, loads, dispatches, status in [
        ("@exit-first", 2, 2, 200), ("@release-exit", 2, 2, 200), ("@release-repeat", 3, 3, 503),
        ("@idle-release", 1, 1, 200), ("@idle-exit", 1, 1, 200),
    ]:
        check_release_cases(fixture(action[1:]), action, loads, dispatches, status)
    check_fifo(fixture("fifo"))
    for action, healthy in [("@hold-before", True), ("@hold", True), ("@cancel-hang", False)]:
        check_disconnect(fixture(action[1:]), action, healthy)
    check_disconnect_during_load(fixture("load-hang", "embed-load-hang"))
    check_disconnect_during_load(fixture("load-escaped-pipes", "embed-load-escaped-pipes"), escaped_helper=True)
    check_shutdown(fixture("shutdown"))

print("Embedding checks passed.")
PY
