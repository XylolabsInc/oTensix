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
from datetime import datetime
import fcntl
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import runpy
import select
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from unittest.mock import patch
from urllib.parse import urlsplit
import zlib


BINARY = Path(sys.argv[1]).resolve(strict=True)
STUB = Path(sys.argv[2]).resolve(strict=True)
WORKER_FIXTURES = runpy.run_path(str(STUB))
PNG = WORKER_FIXTURES["image_png"]
PATH = "/v1/images/generations"
MODEL = "hf.co/image/z"
FLUX = "hf.co/image/flux"
LLM = "hf.co/image/text"
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def until(condition, message, seconds=12):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = condition()
        if value:
            return value
        time.sleep(0.025)
    raise TimeoutError(message)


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
        if pending:
            interrupt(pending[0], None)


@contextmanager
def deadline(seconds=18):
    def expired(_signum, _frame):
        raise TimeoutError("HTTP wall-clock deadline")

    old = signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, seconds)
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, old)


def kill_group(group, number):
    with suppress(ProcessLookupError, PermissionError):
        os.killpg(group, number)


def isolated_groups(pids):
    groups = set()
    for pid in pids:
        with suppress(ProcessLookupError):
            if os.getpgid(pid) == pid:
                groups.add(pid)
    return groups


class Fixture:
    def __init__(self, directory, name, mode="image", keep_alive="-1"):
        self.path = directory / name
        self.path.mkdir()
        self.worker_log = self.path / "worker.log"
        self.worker_log.touch()
        self.server_log = self.path / "server.log"
        self.gate = self.path / "gate"
        self.script = self.path / "stub.py"
        self.script.symlink_to(STUB)
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
        self.env = dict(os.environ, OTENSIX_HOME=str(directory / "home"), OTENSIX_HOST=f"127.0.0.1:{self.port}",
                        LOG_LEVEL="debug", OTENSIX_KEEP_ALIVE=keep_alive, OTENSIX_START_TIMEOUT="5",
                        OTENSIX_CANCEL_TIMEOUT="1", OTENSIX_STUB_LOG=str(self.worker_log),
                        OTENSIX_STUB_CHECK_LOG=str(self.worker_log), OTENSIX_STUB_IGNORE_EXIT="0",
                        OTENSIX_STUB_MODE=mode, OTENSIX_STUB_GATE=str(self.gate),
                        OTENSIX_STUB_ONCE=str(self.path / "once"),
                        OTENSIX_WORKER_COMMAND=shlex.join([sys.executable, str(self.script)]))
        for key in ("OTENSIX_STUB_HELLO_DELAY", "OTENSIX_STUB_REQUEST"):
            self.env.pop(key, None)

    def events(self, kind):
        return [json.loads(line[len(kind) + 1:]) for line in self.worker_log.read_text().splitlines()
                if line.startswith(kind + " ")]

    def actions(self):
        kept = {"load", "unload", "image_generate", "generate", "forecast"}
        return [line for line in self.worker_log.read_text().splitlines() if line in kept]

    def logged(self, message):
        return message in self.server_log.read_text()

    def logged_groups(self):
        return isolated_groups(int(line.split()[1]) for line in self.worker_log.read_text().splitlines()
                               if line.startswith(("pid ", "check-pid ")))

    def discover_groups(self):
        # The unique worker path also identifies a child interrupted before it logs its PID.
        command = subprocess.run(["pgrep", "-f", re.escape(str(self.script))], text=True, capture_output=True, timeout=3)
        return isolated_groups(map(int, command.stdout.splitlines()))

    @contextmanager
    def child(self, *args, program=BINARY, **settings):
        process = None
        try:
            with defer_interrupts():
                defaults = dict(env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
                process = subprocess.Popen([program, *args], **(defaults | settings))
            yield process
        finally:
            with defer_interrupts():
                if process is not None:
                    groups = {process.pid}
                    try:
                        if process.poll() is None:
                            kill_group(process.pid, signal.SIGSTOP)
                        if args and args[0] in ("serve", "image"):
                            groups.update(self.logged_groups())
                            with suppress(subprocess.TimeoutExpired, OSError):
                                groups.update(self.discover_groups())
                            groups.update(self.logged_groups())
                    finally:
                        try:
                            for group in groups:
                                kill_group(group, signal.SIGKILL)
                            process.wait(timeout=5)
                        finally:
                            for stream in (process.stdin, process.stdout, process.stderr):
                                if stream is not None:
                                    stream.close()

                    def stopped():
                        rows = subprocess.check_output(["ps", "-axo", "pgid=,stat="], text=True, timeout=3)
                        return all(int(group) not in groups or status.startswith("Z")
                                   for group, status in (line.split() for line in rows.splitlines()))

                    until(stopped, "test child processes survived cleanup", 5)

    @contextmanager
    def serve(self):
        with self.server_log.open("wb") as output, self.child("serve", "--context-length", "64",
                                                               stdout=output, stderr=subprocess.STDOUT) as process:
            def ready():
                assert process.poll() is None, "serve exited before startup"
                try:
                    return self.request("/api/version")[0] == 200
                except (OSError, http.client.HTTPException):
                    return False

            try:
                until(ready, "server startup deadline")
                yield process
            except BaseException:
                print(self.server_log.read_text()[-6000:], file=sys.stderr)
                print(self.worker_log.read_text()[-6000:], file=sys.stderr)
                raise

    @contextmanager
    def connect(self, path, body=None, *, slow_reader=False, chunked=False):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=12)
        try:
            with deadline():
                if slow_reader:
                    connection.connect()
                    connection.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                if body is None:
                    connection.request("GET", path)
                else:
                    data = body if isinstance(body, bytes) else json.dumps(body).encode()
                    if chunked:
                        data = iter((data[:5], data[5:]))
                    connection.request("POST", path, data, {"Content-Type": "application/json"}, encode_chunked=chunked)
            yield connection
        finally:
            connection.close()

    def request(self, path, body=None):
        with self.connect(path, body) as connection:
            return reply(connection)

    def image(self, data, status=200, param=None):
        code, value = self.request(PATH, data)
        assert code == status, (code, status, str(value)[:240])
        if code != 200:
            error = value["error"]
            assert set(error) == {"message", "type", "param", "code"} and error["message"], error
            assert error["type"] == ("server_error" if status >= 500 else "invalid_request_error"), error
            assert error["param"] == param, error
        return value

    def state(self):
        status, value = self.request("/api/ps")
        assert status == 200 and set(value) == {"models", "loading", "released"}, value
        return value

    def cli(self, *args, **settings):
        with self.child(*args, **settings) as process:
            output, errors = process.communicate(timeout=18)
            return process.returncode, output, errors


def reply(connection):
    with deadline():
        response = connection.getresponse()
        assert response.getheader("Content-Type") == "application/json", response.headers
        return response.status, json.loads(response.read())


def silent(connection):
    assert not select.select([connection.sock], [], [], 0.15)[0], "HTTP replied before the terminal frame"


def body(prompt="a red cube", **fields):
    return {"model": MODEL, "prompt": prompt} | fields


def install_manifest(home, repo, contents):
    files = [
        dict(path=path, size=len(data), sha256=hashlib.sha256(data).hexdigest(),
             git_oid=hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest())
        for path, data in contents.items()
    ]
    manifest = home / "manifests/hf.co" / repo / "@root.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps(dict(commit="0" * 40, pulled_at="2026-12-08T00:00:00Z", files=files)))


def install(home, repo, family):
    export = home / "models/image" / repo / "@root"
    export.mkdir(parents=True)
    contents = {"config.json": {"model_type": family, "max_position_embeddings": 64}}
    if family == "qwen3":
        contents.update({"tokenizer.json": {"model": {"type": "BPE", "vocab": {"x": 0}, "merges": []}},
                         "tokenizer_config.json": {"tokenizer_class": "PreTrainedTokenizerFast"}})
    files = {path: json.dumps(value).encode() for path, value in contents.items()}
    for path, data in files.items():
        (export / path).write_bytes(data)
    install_manifest(home, f"image/{repo}", files)


def check_image(result, width, height, seed, size=None):
    assert set(result) == {"created", "data", "seed"} and type(result["created"]) is int
    assert result["seed"] == seed and type(seed) is int and 0 <= seed <= 4294967295
    assert len(result["data"]) == 1 and set(result["data"][0]) == {"b64_json"}
    png = base64.b64decode(result["data"][0]["b64_json"], validate=True)
    assert struct.unpack(">2I", png[16:24]) == (width, height)
    assert png == PNG(width, height, size), "HTTP PNG differs from the stub output"
    return png


def check_http(directory):
    fixture = Fixture(directory, "http", keep_alive="40s")
    with fixture.serve(), fixture.connect(PATH, body("@gated", model="image-test")) as pending:
        until(lambda: fixture.events("image-gated"), "gated image start deadline")
        silent(pending)
        # Make the start and completion timestamps distinguishable to whole seconds.
        started = int(time.time())
        until(lambda: int(time.time()) > started, "clock did not advance", 3)
        before = int(time.time())
        fixture.gate.touch()
        status, result = reply(pending)
        assert status == 200 and before <= result["created"] <= int(time.time()), result["created"]
        frame, = fixture.events("image-frame")
        assert frame == dict(type="image_generate", id=frame["id"], prompt="@gated", negative_prompt=None,
                             width=1024, height=1024, steps=9, guidance=0, seed=result["seed"], n=1), frame
        check_image(result, 1024, 1024, frame["seed"])
        state = fixture.state()["models"][0]
        expires = datetime.fromisoformat(state["expires_at"].replace("Z", "+00:00")).timestamp()
        assert state["max_seq"] == 57 and state["trace"] is False and 35 <= expires - time.time() <= 41, state

        text = "  a\u0301 cube\nwith a cat ☀️  "
        result = fixture.image(body(text, size="1536x1024", steps=100, guidance=0.0, seed=4294967295,
                                    n=1, response_format="b64_json", output_format="png", stream=False,
                                    partial_images=0, negative_prompt=None, keep_alive=-1))
        check_image(result, 1536, 1024, 4294967295)
        explicit = fixture.events("image-frame")[-1]
        assert (explicit["prompt"], explicit["width"], explicit["height"], explicit["steps"], explicit["seed"]) == (
            text, 1536, 1024, 100, 4294967295), explicit
        assert fixture.actions().count("load") == 1 and fixture.state()["models"][0].get("expires_at") is None

        defaults = dict.fromkeys(("n", "steps", "guidance", "seed", "response_format", "output_format", "stream",
                                  "partial_images", "negative_prompt", "keep_alive"))
        result = fixture.image(body(model=FLUX, size="auto", **defaults))
        check_image(result, 1024, 1024, result["seed"])
        assert fixture.events("image-frame")[-1]["guidance"] == 1 and fixture.events("image-frame")[-1]["steps"] == 4
        longest = "a\u0301" * 16000
        check_image(fixture.image(body(longest, size=None, steps=2, seed=0, keep_alive="0")), 1024, 1024, 0)
        assert fixture.events("image-frame")[-1]["prompt"] == longest and not fixture.state()["models"]
        # The body limit includes whitespace framing the JSON object.
        raw = json.dumps(body(size="256x256", seed=7)).encode()
        fixture.image(raw + b" " * (1048576 - len(raw)))
        fixture.image(raw + b" " * (1048577 - len(raw)), 413)


def check_refusals(directory):
    fixture = Fixture(directory, "refusals")
    with fixture.serve():
        for bad in (b'{', b'[]', b'null', b'{"model":"x",}', b'{"prompt":"a","prompt":"b"}'):
            fixture.image(bad, 400)
        for missing in ("prompt", "model"):
            value = body()
            del value[missing]
            fixture.image(value, 400, missing)
        invalid = {
            "model": [None, "", " \t", 7, False, []], "prompt": [None, "", "\n \t", 1, False, ["one"], "☀" * 32001],
            "n": [0, 2, True, False, 1.0, "1", []], "size": [1, False, "", "256X256", "256 x256", "0x256", "224x256",
                "257x256", "1568x256", "1536x1056", "1536x1536", "256x1536x32"],
            "response_format": ["url", "", 1, False, []], "output_format": ["jpeg", "webp", False],
            "stream": [True, 0, 1, "false", []], "partial_images": [-1, 1, 0.0, False, True, "0"],
            "steps": [1, 101, False, True, 2.0, "2", []], "guidance": [1, -1, "0", True, False, []],
            "seed": [-1, 4294967296, 0.0, 4.5, False, True, "0", []], "negative_prompt": ["", "x", False, []],
            "keep_alive": [False, True, "soon", 9000000000, []],
        }
        for key, values in invalid.items():
            for value in values:
                fixture.image(body(**{key: value}) if key != "prompt" else body(value), 400, key)
        for key in ("quality", "background", "style", "moderation", "output_compression", "user", "safety_identifier", "extra"):
            fixture.image(body(**{key: None}), 400, key)
        fixture.image(body(model=FLUX, guidance=0), 400, "guidance")
        fixture.image(body(model="uninstalled"), 404, "model")
        fixture.image(body(model=LLM), 400, "model")
        assert fixture.request("/api/generate", body(raw=True, stream=False))[0] == 400
        assert fixture.request("/api/images/generations", body())[0] == 404
        assert not fixture.actions(), fixture.actions()

        fixture.image(body("@shape"), 400, "size")
        fixture.image(body("@prompt-limit"), 400, "prompt")
        fixture.image(body("@png-too-large"), 500)
        fixture.image(body(size="256x256"))
        assert fixture.actions().count("load") == 1 and fixture.state()["models"], fixture.actions()
        for action in ("@internal", "@oom"):
            fixture.image(body(action), 500)
            assert not fixture.state()["models"]
            fixture.image(body(size="256x256"))

    old = Fixture(directory, "old", "image-old")
    with old.serve():
        old.image(body(), 400, "model")
        assert "load" not in old.actions() and "image_generate" not in old.actions(), old.actions()
        assert old.request("/api/generate", dict(model=LLM, prompt="x", raw=True, stream=False))[0] == 200
    wrong = Fixture(directory, "wrong-loaded-family", "image-load-bad-family")
    with wrong.serve():
        wrong.image(body(), 500)
        assert wrong.actions() == ["load"], wrong.actions()


def check_frames(directory):
    caps = Fixture(directory, "frame-size-limits", "image-frame-limit")
    with caps.serve():
        check_image(caps.image(body("@png-limit", size="256x256", seed=42)), 256, 256, 42, 8388608)
        check_image(caps.image(body("@metadata-limit", size="256x256", seed=16)), 256, 256, 16)
    fixture = Fixture(directory, "protocol-frames")
    with fixture.serve():
        for action in ("@png-over", "@over-base64", "@metadata-over", "@over-frame", "@wrong-progress-id", "@wrong-result-id",
                       "@wrong-error-id", "@duplicate-id-field", "@result-first", "@duplicate-start", "@bool-progress",
                       "@denoise-first", "@bad-total", "@bad-order", "@bad-base64", "@escaped-base64", "@bad-crc",
                       "@noncanonical-base64", "@bad-deflate", "@truncated-png", "@png-wrong-size", "@wrong-width",
                       "@wrong-seed", "@bool-seed", "@bad-seconds", "@bad-format", "@status-outside"):
            before = len(fixture.events("image-frame"))
            fixture.image(body(action, size="256x256"), 500)
            assert len(fixture.events("image-frame")) == before + 1 and not fixture.state()["models"], action
        check_image(fixture.image(body("@duplicate-terminal", size="256x256", seed=3)), 256, 256, 3)
        until(lambda: fixture.logged("unexpected image_result"), "duplicate terminal was not refused")
        until(lambda: not fixture.state()["models"], "duplicate terminal worker eviction deadline")
        fixture.image(body(size="256x256"))
        ids = [frame["id"] for frame in fixture.events("image-frame")]
        assert len(ids) == len(set(ids)), ids


def check_hung_unload(directory):
    check_unload(directory, "hang")


def check_exit_during_unload(directory):
    check_unload(directory, "exit")


def check_unload(directory, action):
    fixture = Fixture(directory, f"{action}-unload", mode=f"image-{action}-unload")
    params = body(keep_alive=0, size="256x256", seed=42)
    with fixture.serve(), fixture.connect(PATH, params) as first:
        until(lambda: "unload-gated" in fixture.worker_log.read_text(), "unload never reached the worker")
        silent(first)
        with fixture.connect("/api/generate", {"model": LLM, "prompt": "x", "raw": True, "stream": False}) as queued:
            if action == "exit":
                fixture.gate.touch()
            code, result = reply(first)
            assert code == 200, (code, result)
            check_image(result, 256, 256, 42)
            code, result = reply(queued)
            assert code == 200 and result["done"], (code, result)
        exit_status = "signaled(9)" if action == "hang" else "exited(0)"
        assert fixture.logged(f"Worker exit status: {exit_status}."), fixture.server_log.read_text()
        if action == "hang":
            assert fixture.logged("did not reply to unload"), fixture.server_log.read_text()
        assert fixture.actions() == ["load", "image_generate", "unload", "load", "generate"], fixture.actions()


def check_released_during_unload(directory):
    fixture = Fixture(directory, "released-unload", mode="image-released-unload")
    with fixture.serve():
        check_image(fixture.image(body(keep_alive=0, size="256x256", seed=42)), 256, 256, 42)
        assert fixture.actions() == ["load", "image_generate", "unload"], fixture.actions()
        snapshot = fixture.state()
        assert not snapshot["models"] and snapshot["released"][0]["reason"] == "released before image unload", snapshot
        check_image(fixture.image(body(size="256x256", seed=43)), 256, 256, 43)
        assert sum(line.startswith("pid ") for line in fixture.worker_log.read_text().splitlines()) == 1


def check_unconfirmed_unload(directory):
    if sys.platform != "darwin":
        return
    fixture = Fixture(directory, "unconfirmed-unload", mode="image-hang-unload")
    marker = fixture.path / "fail-reap"
    fixture.env.update(DYLD_INSERT_LIBRARIES=str(macos_gates(directory)), OTENSIX_TEST_REAP_ERROR=str(marker))
    with fixture.serve(), fixture.connect(PATH, body(keep_alive=0, size="256x256")) as first:
        until(lambda: "unload-gated" in fixture.worker_log.read_text(), "unload never reached the worker")
        marker.touch()
        with fixture.connect(PATH, body(size="256x256")) as queued:
            for client in (first, queued):
                code, value = reply(client)
                assert code == 503 and "previous worker has not exited" in value["error"]["message"], (code, value)
        assert not marker.exists(), "reap error was not injected"
        fixture.image(body(size="256x256"), 503)
        assert fixture.actions() == ["load", "image_generate", "unload"], fixture.actions()


def check_worker_input(directory):
    fixture = Fixture(directory, "worker-input")
    source = STUB.parent.parent / "Sources/OTWorkerEngine/WorkerInput.swift"
    executable = fixture.path / "worker-input"
    commands = (
        ("swiftc", "-parse-as-library", "-module-cache-path", str(fixture.path / "module-cache"),
         str(source), str(STUB.with_name("image_worker_input.swift")), "-o", str(executable)),
        (str(executable),),
    )
    for program, *args in commands:
        with fixture.child(*args, program=program) as child:
            output, error = child.communicate(timeout=30)
            assert child.returncode == 0, (program, child.returncode, output, error)


def check_terminal_then_bad_frame(directory):
    fixture = Fixture(directory, "terminal-before-fatal")
    with fixture.serve(), fixture.connect(PATH, body("@result-bad-tail", size="256x256", seed=42)) as first:
        until(lambda: fixture.events("image-gated"), "first image did not start")
        with fixture.connect(PATH, body(size="256x256", seed=43)) as second:
            until(lambda: fixture.logged("Image generation queued"), "following image was not queued")
            fixture.gate.touch()
            code, result = reply(first)
            assert code == 200 and result["seed"] == 42, (code, result)
            expected = PNG(256, 256, compressed=zlib.compress(bytes((1 + 256 * 3) * 256)))
            assert base64.b64decode(result["data"][0]["b64_json"], validate=True) == expected
            code, result = reply(second)
            assert code == 200, (code, result)
            check_image(result, 256, 256, 43)
        assert fixture.logged("frame length 16777217 exceeds 16 MiB"), fixture.server_log.read_text()
        commands = fixture.worker_log.read_text().splitlines()
        workers = [i for i, line in enumerate(commands) if line.startswith("pid ")]
        assert len(workers) == 2, commands
        assert commands[:workers[1]].count("image_generate") == 1, commands


def check_release_ack(directory):
    fixture = Fixture(directory, "release-ack")
    with fixture.serve(), fixture.connect(PATH, body("@release-gated", size="256x256")) as first:
        until(lambda: fixture.events("image-release-gated"), "worker did not send released")
        current = until(lambda: fixture.state()["released"], "released model remained resident", seconds=2)
        assert current[0]["reason"] == "released before image start" and not fixture.state()["models"], current
        assert fixture.actions() == ["load", "image_generate"], fixture.actions()
        silent(first)
        fixture.gate.touch()
        code, result = reply(first)
        frames = fixture.events("image-frame")
        assert code == 200 and len(frames) == 2 and frames[0]["seed"] == frames[1]["seed"], (code, frames)
        check_image(result, 256, 256, frames[0]["seed"])


def check_ack_during_residency_update(directory):
    if sys.platform != "darwin":
        return
    fixture = Fixture(directory, "release-ack-concurrent")
    ready = fixture.path / "updating-residency"
    fixture.env.update(DYLD_INSERT_LIBRARIES=str(macos_gates(directory)), OTENSIX_TEST_RELEASE_READY=str(ready),
                       OTENSIX_TEST_RELEASE_GATE=str(fixture.gate))
    with fixture.serve(), fixture.connect(PATH, body("@release-burst", size="256x256", seed=44)) as client:
        until(ready.exists, "release did not reach the scheduler callback")
        until(lambda: fixture.events("image-release-burst"), "worker did not write the release and acknowledgment")
        # Hold the callback past the five-second acknowledgment deadline.
        time.sleep(5.5)
        silent(client)
        assert fixture.actions() == ["load", "image_generate"], fixture.actions()
        fixture.gate.touch()
        code, value = reply(client)
        assert code == 200, (code, value)
        check_image(value, 256, 256, 44)
        assert fixture.actions() == ["load", "image_generate", "load", "image_generate"], fixture.actions()
        assert sum(line.startswith("pid ") for line in fixture.worker_log.read_text().splitlines()) == 1
        assert not fixture.logged("did not send its terminal error"), fixture.server_log.read_text()


def check_release_ack_timeout(directory):
    fixture = Fixture(directory, "release-ack-timeout")
    with fixture.serve():
        fixture.image(body("@release-no-ack", size="256x256"), 500)
        assert fixture.logged("released request did not send its terminal error"), fixture.server_log.read_text()
        assert not fixture.state()["models"], fixture.state()
        assert len(fixture.events("image-frame")) == 1, fixture.actions()
        check_image(fixture.image(body(size="256x256", seed=6)), 256, 256, 6)


def check_oversize_discriminator(directory):
    fixture = Fixture(directory, "oversize-discriminator")
    with fixture.serve():
        fixture.image(body("@png-too-large", size="256x256"), 500)
        fixture.image(body(size="256x256"))
        assert fixture.actions().count("load") == 1, fixture.actions()
        for expected_loads, prompt in enumerate(("@oversize-unmarked", "@oversize-before-start"), 2):
            fixture.image(body(prompt, size="256x256"), 500)
            assert not fixture.state()["models"], fixture.state()
            fixture.image(body(size="256x256"))
            assert fixture.actions().count("load") == expected_loads, fixture.actions()


def check_indexed_png(directory):
    fixture = Fixture(directory, "indexed")
    with fixture.serve():
        good = fixture.image(body("@indexed-valid", size="256x256", seed=1))
        expected = WORKER_FIXTURES["indexed_png"](256, 256, interlaced=True, bad_index=False)
        assert base64.b64decode(good["data"][0]["b64_json"], validate=True) == expected
        for prompt in ("@indexed-bad-row", "@indexed-bad-pass"):
            fixture.image(body(prompt, size="256x256"), 500)


def check_image_response_ownership(directory):
    fixture = Fixture(directory, "image-response-ownership")
    with fixture.serve(), fixture.connect(PATH, body("@png-limit", size="256x256"), slow_reader=True) as first:
        until(lambda: fixture.events("image-terminal"), "large image did not finish")
        assert select.select([first.sock], [], [], 5)[0], "large image response did not start"
        # Text can run while the PNG writer is backpressured.
        text = {"model": LLM, "prompt": "x", "raw": True, "stream": False}
        code, value = fixture.request("/api/generate", text)
        assert code == 200 and value["done"], (code, value)
        with fixture.connect(PATH, body(size="256x256", seed=12)) as second:
            until(lambda: fixture.logged("Image generation queued"), "second image did not wait for output")
            silent(second)
            assert len(fixture.events("image-frame")) == 1, fixture.actions()
            first.close()
            code, value = reply(second)
            assert code == 200, (code, value)
            check_image(value, 256, 256, 12)
        check_image(fixture.image(body(size="256x256", seed=13)), 256, 256, 13)


def check_chunked_admission(directory):
    fixture = Fixture(directory, "chunked-inference")
    text = {"model": LLM, "prompt": "x", "raw": True, "stream": False}
    with fixture.serve(), fixture.connect(PATH, body("@gated", size="256x256")) as image:
        until(lambda: fixture.events("image-gated"), "image did not hold the chip")
        with fixture.connect("/api/generate", text, chunked=True) as first:
            silent(first)
            with fixture.connect("/api/generate", text, chunked=True) as second:
                silent(second)
                fixture.gate.touch()
                assert reply(image)[0] == 200
                for client in (first, second):
                    code, value = reply(client)
                    assert code == 200 and value["done"], (code, value)


def check_exact_guidance(directory):
    fixture = Fixture(directory, "exact-guidance")
    with fixture.serve():
        def raw(model, literal):
            prefix = json.dumps(body(model=model, size="256x256")).encode()[:-1]
            return prefix + b',"guidance":' + literal.encode() + b'}'

        for model, literal in ((FLUX, "1.00000000000000001"), (FLUX, "0.99999999999999999"),
                               (MODEL, "1e-9999"), (MODEL, "-1e-9999"), (MODEL, "+0"), (MODEL, "00")):
            fixture.image(raw(model, literal), 400, "guidance")
        for model, literal in ((FLUX, "10.00e-1"), (MODEL, "-0.0e9999")):
            fixture.image(raw(model, literal))
    output = fixture.path / "out.png"
    for model, literal in ((FLUX, "1.00000000000000001"), (MODEL, "-1e-9999")):
        code, _, errors = fixture.cli("image", model, "x", "--out", str(output), "--guidance", literal)
        assert code != 0 and b"guidance" in errors and not output.exists(), (code, errors)
    code, _, errors = fixture.cli("image", FLUX, "x", "--out", str(output), "--size", "256x256", "--guidance", "10e-1")
    assert code == 0 and output.read_bytes() == PNG(256, 256), (code, errors)


def check_fifo(directory):
    fixture = Fixture(directory, "fifo")
    with fixture.serve(), fixture.connect(PATH, body("@gated", size="256x256")) as first:
        until(lambda: fixture.events("image-gated"), "FIFO image start deadline")
        llm = dict(model=LLM, prompt="x", raw=True, stream=False, options={"num_predict": 1})
        forecast = {"model": "hf.co/image/forecast", "series": [[1, 2]], "horizon": 1}
        with fixture.connect("/api/generate", llm) as second:
            until(lambda: fixture.logged("Generation queued at position 1"), "LLM queue deadline")
            # Enqueue and disconnect an image while the first request still owns the chip.
            with fixture.connect(PATH, body("discarded")) as disconnected:
                until(lambda: fixture.logged("Image generation queued on chip"), "image queue deadline")
                silent(disconnected)
            with fixture.connect(PATH, body("last", size="256x256", keep_alive=0)) as third:
                until(lambda: fixture.server_log.read_text().count("Image generation queued on chip") == 2,
                      "last image queue deadline")
                silent(third)
                assert fixture.actions() == ["load", "image_generate"], fixture.actions()
                fixture.gate.touch()
                assert [reply(connection)[0] for connection in (first, second, third)] == [200, 200, 200]
        assert fixture.actions() == ["load", "image_generate", "unload", "load", "generate", "unload",
                                     "load", "image_generate", "unload"], fixture.actions()
        assert [frame["prompt"] for frame in fixture.events("image-frame")] == ["@gated", "last"]
        assert fixture.state()["models"] == []
        status, response = fixture.request("/api/forecast", forecast)
        assert status == 200, response
        fixture.image(body(size="256x256"))
        assert fixture.actions()[-5:] == ["load", "forecast", "unload", "load", "image_generate"]


def check_cancel(directory):
    fixture = Fixture(directory, "cancel")
    with fixture.serve():
        for mode, marker in (("@queued-cancel", "image-frame"), ("@cancel", "image-start"),
                             ("@committed-cancel", "image-committed"), ("@ignore-cancel", "image-start")):
            seen = len(fixture.events(marker))
            with fixture.connect(PATH, body(mode, size="256x256")) as pending:
                until(lambda: len(fixture.events(marker)) > seen, "cancel dispatch deadline")
                silent(pending)
            ident = fixture.events("image-frame")[-1]["id"]
            until(lambda: ident in fixture.events("image-cancel"), "worker cancel deadline")
            if mode == "@committed-cancel":
                until(lambda: fixture.logged("Worker delivered a committed image after cancellation"),
                      "late cancel discarded a committed result")
            if mode == "@ignore-cancel":
                until(lambda: not fixture.state()["models"], "cancellation timeout eviction deadline")
            fixture.image(body(size="256x256"))
        assert fixture.actions().count("load") == 2, fixture.actions()

    shutdown = Fixture(directory, "shutdown")
    with shutdown.serve() as process, shutdown.connect(PATH, body("@cancel")) as active:
        until(lambda: shutdown.events("image-start"), "shutdown start deadline")
        with shutdown.connect(PATH, body("queued during shutdown")) as queued:
            until(lambda: shutdown.logged("Image generation queued on chip"), "shutdown queue deadline")
            process.send_signal(signal.SIGTERM)
            assert reply(queued)[0] == 503 and reply(active)[0] == 503
            assert process.wait(timeout=12) == 0
        assert len(shutdown.events("image-frame")) == len(shutdown.events("image-cancel")) == 1


def check_release(directory):
    for action, expected in (("@idle-release", "stub idle image release"), ("@idle-exit", "the worker exited with status 0")):
        fixture = Fixture(directory, action[1:])
        with fixture.serve():
            fixture.image(body(action, size="256x256"))
            until(lambda: fixture.state()["released"], "idle release deadline")
            state = fixture.state()
            assert not state["models"] and len(state["released"]) == 1, state
            record = state["released"][0]
            assert record["reason"] == expected and record["chip"] == 0 and record["model"] == MODEL and record["released_at"]
            code, output, error = fixture.cli("ps")
            assert code == 0 and b"released" in output and expected.encode() in output, (output, error)
            fixture.image(body(size="256x256"))
            assert len(fixture.state()["models"]) == 1 and not fixture.state()["released"]

    fixture = Fixture(directory, "reloading", "image-reload-status")
    with fixture.serve(), fixture.connect(PATH, body("@release-once", size="256x256")) as pending:
        until(lambda: fixture.events("image-load-gated"), "reload status deadline")
        until(lambda: any(entry.get("detail") == "waiting for device" for entry in fixture.state()["loading"]),
              "reload detail deadline")
        silent(pending)
        state = fixture.state()
        assert not state["models"] and len(state["loading"]) == 1 and state["loading"][0]["reload"], state
        code, output, error = fixture.cli("ps")
        assert code == 0 and b"reloading" in output and b"waiting for device" in output, (output, error)
        fixture.gate.touch()
        status, value = reply(pending)
        assert status == 200
        check_image(value, 256, 256, value["seed"])
        assert [frame["seed"] for frame in fixture.events("image-frame")] == [value["seed"]] * 2

    cases = {"@exit-once": (200, 2), "@always-release": (503, 3), "@always-exit": (503, 3),
             "@exit-start": (500, 1), "@release-start": (500, 1), "@release-without-error": (500, 1),
             "@truncated-before-start": (500, 1)}
    for action, (status, attempts) in cases.items():
        fixture = Fixture(directory, action[1:])
        with fixture.serve():
            value = fixture.image(body(action, size="256x256"), status)
            frames = fixture.events("image-frame")
            assert len(frames) == attempts and len({frame["seed"] for frame in frames}) == 1, frames
            assert fixture.actions().count("load") == attempts, fixture.actions()
            if status == 503:
                assert value["error"]["code"] == "model_released", value
            elif status == 500:
                state = fixture.state()
                assert not state["models"], state
                if action == "@release-without-error":
                    assert [entry["reason"] for entry in state["released"]] == ["released before image start"], state
                else:
                    assert not state["released"], state
            fixture.image(body(size="256x256"))


def replace_manifest(home, name):
    manifest = home / "manifests/hf.co/image" / name / "@root.json"
    value = json.loads(manifest.read_text())
    value["commit"] = "f" * 40
    replacement = manifest.with_suffix(".new")
    replacement.write_text(json.dumps(value))
    replacement.replace(manifest)


def check_queued_install(directory):
    home = directory / "home"
    for removed in (False, True):
        name = "stale-removed" if removed else "stale-replaced"
        install(home, name, "z_image_turbo")
        model = f"hf.co/image/{name}"
        fixture = Fixture(directory, name)
        with fixture.serve(), fixture.connect(PATH, body("@gated", model=model, size="256x256")) as first:
            until(lambda: fixture.events("image-gated"), "active image did not start")
            with fixture.connect(PATH, body(model=model, size="256x256")) as queued:
                until(lambda: fixture.logged("Image generation queued"), "stale-image job did not queue")
                if removed:
                    (home / "manifests/hf.co/image" / name / "@root.json").unlink()
                    shutil.rmtree(home / "models/image" / name / "@root")
                else:
                    replace_manifest(home, name)
                fixture.gate.touch()
                assert reply(first)[0] == 200, fixture.actions()
                code, value = reply(queued)
                assert code == (404 if removed else 400) and value["error"]["param"] == "model", (code, value)
            assert fixture.actions().count("image_generate") == 1 and not fixture.state()["models"], fixture.actions()
            if not removed:
                fixture.image(body(model=model, size="256x256"))
                assert fixture.actions().count("load") == 2, fixture.actions()


def check_install_during_load(directory):
    home = directory / "home"
    for action, expected in (("changed", 400), ("replace", 400), ("delete", 404), ("failed", 500)):
        name = f"load-image-{action}"
        install(home, name, "z_image_turbo")
        model = f"hf.co/image/{name}"
        export = home / "models/image" / name / "@root"
        config = export / "config.json"
        old_config = json.loads(config.read_text()) | {"test_weights": "old-weights"}
        config.write_text(json.dumps(old_config))
        (export / "old-weights").touch()
        fixture = Fixture(directory, name, mode="image-gated-load")
        with fixture.serve(), fixture.connect(PATH, body(model=model, size="256x256")) as client:
            until(lambda: fixture.events("image-load-gated"), "test load did not start")
            if action == "changed":
                replace_manifest(home, name)
            elif action == "failed":
                (export / "old-weights").unlink()
            else:
                export.rename(fixture.path / "previous-export")
                if action == "replace":
                    export.mkdir()
                    config.write_text(json.dumps(old_config | {"test_weights": "new-weights"}))
                    (export / "new-weights").touch()
                    replace_manifest(home, name)
                else:
                    (home / "manifests/hf.co/image" / name / "@root.json").unlink()
            fixture.gate.touch()
            code, value = reply(client)
            assert code == expected, (code, value)
            assert value["error"]["param"] == ("model" if expected != 500 else None), value
            assert not fixture.state()["models"] and fixture.actions() == ["load", "unload"], fixture.actions()
            if action == "failed":
                assert fixture.logged("could not open test weights"), fixture.server_log.read_text()
            if action in ("replace", "changed"):
                fixture.image(body(model=model, size="256x256"))
                assert fixture.actions().count("load") == 2, fixture.actions()


def check_nonimage_during_load(directory):
    home = directory / "home"
    for name, family, endpoint, params in (
        ("load-text", "qwen3", "/api/generate", {"prompt": "x", "raw": True, "stream": False}),
        ("load-forecast", "chronos3", "/api/forecast", {"series": [[1.0]], "horizon": 1}),
    ):
        install(home, name, family)
        export = home / "models/image" / name / "@root"
        config = export / "config.json"
        config.write_text(json.dumps(json.loads(config.read_text()) | {"test_weights": "weights"}))
        (export / "weights").touch()
        fixture = Fixture(directory, name, mode="image-gated-load")
        request = params | {"model": f"hf.co/image/{name}"}
        with fixture.serve(), fixture.connect(endpoint, request) as client:
            until(lambda: fixture.events("image-load-gated"), "test load did not start")
            replace_manifest(home, name)
            fixture.gate.touch()
            code, value = reply(client)
            assert code == 200, (code, value)
            assert fixture.actions() == ["load", "generate" if family == "qwen3" else "forecast"], fixture.actions()


def check_install_lock(directory):
    fixture = Fixture(directory, "download-lock")
    lock_file = directory / "home/blobs/partial/.lock"
    lock_file.parent.mkdir(parents=True, exist_ok=True)
    with fixture.serve(), lock_file.open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        # A pull holds this lock for downloads. An image must still validate and run.
        with fixture.connect(PATH, body(size="256x256", seed=5)) as client:
            assert select.select([client.sock], [], [], 3)[0], "image lookup waited for the download lock"
            code, value = reply(client)
            assert code == 200, (code, value)
            check_image(value, 256, 256, 5)


def check_cancel_during_install_lookup(directory):
    if sys.platform != "darwin":
        return
    fixture = Fixture(directory, "canceled-lookup")
    waiting = fixture.path / "waiting"
    fixture.env.update(DYLD_INSERT_LIBRARIES=str(macos_gates(directory)), OTENSIX_TEST_INSTALL_WAIT=str(waiting))
    with fixture.serve(), fixture.connect(PATH, body("@gated", size="256x256")) as first:
        until(lambda: fixture.events("image-gated"), "first image did not start")
        with fixture.connect(PATH, body(model=FLUX, size="256x256")) as canceled:
            until(lambda: fixture.logged("Image generation queued"), "second image did not queue")
            with (directory / "home/blobs/partial/.installs.lock").open("r+b") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                fixture.gate.touch()
                assert reply(first)[0] == 200
                until(waiting.exists, "image did not wait for its install identity")
                canceled.close()
                # This unload names a different model and should leave the warm image alone.
                text = {"model": LLM, "keep_alive": 0, "stream": False}
                with fixture.connect("/api/generate", text) as later:
                    assert select.select([later.sock], [], [], 3)[0], "disconnected lookup held the FIFO"
                    code, value = reply(later)
                    assert code == 200 and value["done_reason"] == "unload", (code, value)
            assert fixture.state()["models"][0]["name"] == MODEL
        fixture.image(body(size="256x256"))
        assert fixture.actions() == ["load", "image_generate", "image_generate"], fixture.actions()


def check_reload_waiting_for_exit(directory):
    fixture = Fixture(directory, "image-reload-wait")
    with fixture.serve(), fixture.connect(PATH, body("@release-closed", size="256x256")) as client:
        until(lambda: fixture.events("image-before-release"), "image did not reach the release gate")
        with (directory / "home/blobs/partial/.installs.lock").open("r+") as lock, deadline(5):
            fcntl.flock(lock, fcntl.LOCK_EX)
            fixture.gate.touch()
            until(lambda: fixture.events("image-input-closed"), "worker input did not close", seconds=4)
        until(lambda: fixture.logged("Waiting for worker exit after its output closed."),
              "reload did not wait for the old worker")
        assert fixture.state()["loading"][0]["reload"] and fixture.actions() == ["load", "image_generate"]
        fixture.gate.with_suffix(".exit").touch()
        code, value = reply(client)
        first, replay = fixture.events("image-frame")
        assert code == 200 and first["seed"] == replay["seed"] == value["seed"], (code, first, replay)
        assert fixture.actions() == ["load", "image_generate", "load", "image_generate"], fixture.actions()
        assert fixture.server_log.read_text().count(f"Reloading {MODEL} on chip 0") == 2


def check_exit_during_reload_hello(directory):
    fixture = Fixture(directory, "image-reload-hello", mode="image-hello-exit")
    with fixture.serve():
        result = fixture.image(body("@exit-to-hello", size="256x256"))
        first, replay = fixture.events("image-frame")
        assert first["seed"] == replay["seed"] == result["seed"], (first, replay)
        assert first["id"] != replay["id"] and "hello-exited" in fixture.worker_log.read_text()
        assert fixture.actions() == ["load", "image_generate", "load", "image_generate"], fixture.actions()
        assert fixture.server_log.read_text().count(f"Reloading {MODEL} on chip 0") == 2


def check_late_wire_cancel(directory):
    fixture = Fixture(directory, "late-wire-cancel")
    reference = directory / "home/models/image/z/@root"
    with fixture.child(str(fixture.script), program=sys.executable, stdin=subprocess.PIPE) as child:
        def send(**request):
            data = json.dumps(request).encode()
            child.stdin.write(struct.pack("<I", len(data)) + data)
            child.stdin.flush()

        def receive():
            with deadline(5):
                size, = struct.unpack("<I", child.stdout.read(4))
                return json.loads(child.stdout.read(size))

        send(type="hello", protocol=1)
        assert receive()["type"] == "hello"
        send(type="load", dir=str(reference), max_seq=512, trace=False, trace_mb=0, device_id=0, kernels=False)
        assert receive()["type"] == "loaded"
        for ident in ("first", "second"):
            send(type="image_generate", id=ident, prompt="x", negative_prompt=None,
                 width=256, height=256, steps=2, guidance=0, seed=7, n=1)
            assert receive() == dict(type="image_progress", id=ident, stage="start", completed=0, total=1)
            result = receive()
            assert result["type"] == "image_result" and result["id"] == ident, result
            send(type="cancel", id=ident)
        send(type="exit")
        assert child.wait(timeout=5) == 0, child.stderr.read()


def check_cleanup_after_discovery_timeout(directory):
    fixture = Fixture(directory, "cleanup-after-discovery")
    run = subprocess.run

    def timed_discovery(args, *extra, **kwargs):
        if args[0] == "pgrep":
            raise subprocess.TimeoutExpired(args, kwargs["timeout"])
        return run(args, *extra, **kwargs)

    with patch.object(subprocess, "run", side_effect=timed_discovery), fixture.serve():
        fixture.image(body(size="256x256"))
        groups = fixture.logged_groups()
        assert len(groups) == 1, groups
    until(lambda: not fixture.logged_groups(), f"worker groups survived discovery error: {groups}", seconds=5)


def macos_gates(directory):
    library = directory / "image-test-gates.dylib"
    if not library.exists():
        fixture = Fixture(directory, "compile-gates")
        with fixture.child("-Wall", "-Wextra", "-Werror", "-dynamiclib", str(STUB.with_name("image_output_gate.c")),
                           "-o", str(library), program="cc") as child:
            output, error = child.communicate(timeout=20)
            assert child.returncode == 0, (child.returncode, output, error)
    return library


def check_interrupt_during_output(directory):
    if sys.platform != "darwin":
        return
    library = macos_gates(directory)
    for twice in (False, True):
        fixture = Fixture(directory, "interrupt-output-twice" if twice else "interrupt-output")
        destination = fixture.path / "output.png"
        destination.write_bytes(b"original")
        ready = fixture.path / "writing"
        env = fixture.env | {"DYLD_INSERT_LIBRARIES": str(library), "OTENSIX_TEST_OUTPUT_READY": str(ready),
                             "OTENSIX_TEST_OUTPUT_GATE": str(fixture.gate)}
        with fixture.child("image", MODEL, "@png-limit", "--size", "256x256", "--out", str(destination), env=env) as child:
            until(ready.exists, "image output write did not reach its gate", seconds=6)
            child.send_signal(signal.SIGINT)
            time.sleep(0.15)
            assert child.poll() is None and destination.read_bytes() == b"original"
            if twice:
                child.send_signal(signal.SIGINT)
            else:
                fixture.gate.touch()
            _, errors = child.communicate(timeout=5)
            assert child.returncode == 130, (child.returncode, errors)
        assert destination.read_bytes() == b"original"
        assert not any(path.name.startswith(".otensix-image-") for path in fixture.path.iterdir())


def check_interrupt_during_creation(directory):
    if sys.platform != "darwin":
        return
    fixture = Fixture(directory, "interrupt-create")
    destination = fixture.path / "output.png"
    destination.write_bytes(b"original")
    creating = fixture.path / "creating"
    writing = fixture.path / "writing"
    env = fixture.env | {"DYLD_INSERT_LIBRARIES": str(macos_gates(directory)),
                         "OTENSIX_TEST_CREATE_READY": str(creating), "OTENSIX_TEST_CREATE_GATE": str(fixture.gate),
                         "OTENSIX_TEST_OUTPUT_READY": str(writing), "OTENSIX_TEST_OUTPUT_GATE": str(fixture.path / "hold-write")}
    with fixture.child("image", MODEL, "@png-limit", "--size", "256x256", "--out", str(destination), env=env) as child:
        until(creating.exists, "staging file creation did not reach its gate", seconds=6)
        child.send_signal(signal.SIGINT)
        time.sleep(0.15)
        child.send_signal(signal.SIGINT)
        time.sleep(0.15)
        assert child.poll() is None and not list(fixture.path.glob(".otensix-image-*")), "signal cleanup ran before creation"
        fixture.gate.touch()
        _, error = child.communicate(timeout=5)
        assert child.returncode == 130, (child.returncode, error)
    assert destination.read_bytes() == b"original"
    assert not list(fixture.path.glob(".otensix-image-*")), "staging file survived interruption during creation"


def check_cli(directory):
    fixture = Fixture(directory, "cli")
    destination = fixture.path / "out.png"
    def run(prompt, *args, model=MODEL, out=destination):
        return fixture.cli("image", model, prompt, "--out", str(out), *args)

    code, output, error = run("a cat")
    frame = fixture.events("image-frame")[-1]
    assert code == 0 and output == b"" and f"Seed: {frame['seed']}".encode() in error, (output, error)
    assert (frame["steps"], frame["guidance"], frame["width"], frame["height"]) == (9, 0, 1024, 1024)
    assert destination.read_bytes() == PNG(1024, 1024)
    code, output, error = run("  a red cube  ", "--size", "256x384", "--steps", "2", "--seed", "42",
                              "--guidance", "1", "--device-id", "2", model=FLUX)
    assert code == 0 and output == b"" and b"Seed: 42" in error, (output, error)
    frame = fixture.events("image-frame")[-1]
    assert (frame["prompt"], frame["steps"], frame["guidance"], frame["seed"]) == ("  a red cube  ", 2, 1, 42)
    assert fixture.events("image-load")[-1]["device_id"] == 2
    assert destination.read_bytes() == PNG(256, 384)

    sentinel = b"keep the existing destination"
    destination.write_bytes(sentinel)
    old_files = set(fixture.path.iterdir())
    for args in (("--size", "256x250"), ("--steps", "101"), ("--seed", "-1"), ("--guidance", "1"),
                 ("--device-id", "-1")):
        assert run("cat", *args)[0] != 0, args
    assert run("cat", model=LLM)[0] != 0
    assert run("@bad-base64", "--size", "256x256")[0] != 0
    assert run("cat", "--size", "256x256", out=fixture.path / "missing-dir" / "out.png")[0] != 0
    assert run("cat", "--size", "256x256", out=fixture.path)[0] != 0
    assert destination.read_bytes() == sentinel and set(fixture.path.iterdir()) == old_files

    for mode in ("@queued-cancel", "@cancel", "@committed-cancel"):
        seen = len(fixture.events("image-frame"))
        with fixture.child("image", MODEL, mode, "--out", str(destination), "--size", "256x256") as process:
            until(lambda: len(fixture.events("image-frame")) > seen, "CLI cancel dispatch deadline")
            process.send_signal(signal.SIGINT)
            output, error = process.communicate(timeout=12)
            assert process.returncode == 130 and not output and b"Seed:" in error, (process.returncode, output, error)
        assert fixture.events("image-cancel")[-1] == fixture.events("image-frame")[-1]["id"]
        assert destination.read_bytes() == sentinel and set(fixture.path.iterdir()) == old_files


def check_cli_linked_image_bundle(directory):
    fixture = Fixture(directory, "cli-linked-image")
    home = fixture.path / "model-store"
    repo = "local/z-image-turbo-bfp8-reduced"
    bundle = fixture.path / "export"
    contents = {
        "tokenizer/tokenizer.json": b"{}",
        "scheduler/scheduler_config.json": b"{}",
        "text_encoder/model.safetensors": b"encoder",
        "transformer/model.safetensors": b"dit",
        "vae/model.safetensors": b"vae",
    }
    manifest = {path: dict(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
                for path, data in contents.items()}
    components = [path.split("/")[0] for path in contents]
    contents["manifest.json"] = json.dumps(dict(schema_version=1, files=manifest)).encode()
    contents["config.json"] = json.dumps(dict(
        model_type="z_image_turbo", schema_version=1, file_manifest="manifest.json",
        components={name: name for name in components},
    )).encode()
    for path, data in contents.items():
        file = bundle / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data)
    root = home / "models" / repo / "@root"
    root.parent.mkdir(parents=True)
    root.symlink_to(bundle, target_is_directory=True)
    install_manifest(home, repo, contents)

    destination = fixture.path / "out.png"
    code, output, error = fixture.cli(
        "image", f"hf.co/{repo}", "a red cube on a table", "--out", str(destination),
        "--size", "256x256", "--steps", "2", "--guidance", "0", "--seed", "42",
        env=fixture.env | {"OTENSIX_HOME": str(home)},
    )
    assert (code, output, error) == (0, b"", b"Seed: 42\n"), (code, output, error)
    load, = fixture.events("image-load")
    sent = Path(load["dir"])
    assert sent.name == root.name and sent.is_symlink() and sent.parent.samefile(root.parent), load
    assert sent.samefile(bundle) and all((sent / path).read_bytes() == data for path, data in contents.items())
    assert destination.read_bytes() == PNG(256, 256)


def check_pull(directory):
    def config(family, **fields):
        return json.dumps({"model_type": family, **fields}).encode()

    components = {"tokenizer/tokenizer.json": b"{}", "text_encoder/config.json": config("qwen3"),
                  "text_encoder/model.safetensors": b"encoder", "dit/model.safetensors": b"dit",
                  "vae/deep/model.safetensors": b"vae", "scheduler/settings.json": b"{}"}
    root = {"config.json": config("z_image_turbo")} | components
    variant = {"config.json": config("flux2_klein_4b")} | components
    repos = {"root": root, "variants": {f"bf16/{path}": data for path, data in variant.items()} |
             {"q4/config.json": config("qwen3"), "q4/quant4.json": b"{}", "q4/model.safetensors": b"legacy"}}
    legacy = {"q4/config.json": config("qwen3"), "q4/quant4.json": b"{}", "q4/model.safetensors": b"legacy"}
    oversized = 64 * 1024 * 1024 + 1
    for name in ("missing-root", "large-root", "missing-sibling", "large-variant"):
        repos[name] = legacy.copy()
    repos["missing-root"]["config.json"] = config("qwen3", fixture="missing root")
    repos["large-root"]["config.json"] = config("qwen3", fixture="oversized root")
    repos["missing-sibling"]["unused/config.json"] = config("qwen3", fixture="unused sibling")
    repos["unknown-bundle"] = root | {"config.json": config("z_image_turbo", fixture="unavailable image root")}
    text_root = {"config.json": config("qwen3"), "model.safetensors": b"text-root"}
    repos["mixed-root"] = text_root | {f"bf16/{path}": data for path, data in variant.items()}
    repos["large-variant"]["too-large/config.json"] = config("flux2_klein_4b")
    sizes = {("large-root", "config.json"): oversized, ("large-variant", "too-large/config.json"): oversized}
    missing = {("missing-root", "config.json"), ("missing-sibling", "unused/config.json"),
               ("unknown-bundle", "config.json")}
    downloads = []
    not_found = []
    commit = "1" * 40

    class Hub(http.server.BaseHTTPRequestHandler):
        def setup(self):
            super().setup()
            self.connection.settimeout(4)

        def log_message(self, _format, *_args):
            pass

        def do_GET(self):
            parts = urlsplit(self.path).path.split("/")
            if parts[1:4] == ["api", "models", "image"]:
                name = parts[4]
                files = repos[name]
                value = {"sha": commit}
                if parts[5:] == ["tree", commit]:
                    value = [{"type": "file", "path": path, "size": sizes.get((name, path), len(data)),
                              "oid": hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()}
                             for path, data in files.items()]
                data = json.dumps(value).encode()
            elif parts[1] == "image" and parts[3:5] == ["resolve", commit]:
                name = parts[2]
                path = "/".join(parts[5:])
                downloads.append((name, path))
                if (name, path) in missing:
                    not_found.append((name, path))
                    self.send_error(404)
                    return
                data = repos[name][path]
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    fixture = Fixture(directory, "pull")
    home = fixture.path / "home"
    with http.server.HTTPServer(("127.0.0.1", 0), Hub) as server:
        server.timeout = 0.2
        finished = threading.Event()

        def serve():
            while not finished.is_set():
                server.handle_request()

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        try:
            env = dict(PATH=os.defpath, HOME=str(fixture.path), OTENSIX_HOME=str(home),
                       HF_ENDPOINT=f"http://127.0.0.1:{server.server_port}")
            for name, args, files in (("root", (), root), ("variants", ("--variant", "bf16"), variant),
                                      ("mixed-root", (), text_root), ("mixed-root", ("--variant", "bf16"), variant)):
                code, output, error = fixture.cli("pull", f"hf.co/image/{name}", *args, env=env)
                assert code == 0, (code, output, error)
                folder = args[-1] if args else "@root"
                export = home / "models/image" / name / folder
                assert {str(path.relative_to(export)) for path in export.rglob("*") if path.is_file()} == files.keys()
                assert all((export / path).read_bytes() == data for path, data in files.items())
            code, _, error = fixture.cli("pull", "hf.co/image/root", "--variant", "text_encoder", env=env)
            assert code != 0 and b"Unknown variant" in error, error
            code, _, error = fixture.cli("pull", "hf.co/image/unknown-bundle", "--variant", "text_encoder", env=env)
            assert code != 0 and b"No export found" in error, error
            assert ("unknown-bundle", "config.json") in not_found, not_found
            assert ("unknown-bundle", "text_encoder/model.safetensors") not in downloads, downloads
            for name in ("missing-root", "large-root", "missing-sibling"):
                code, _, error = fixture.cli("pull", f"hf.co/image/{name}", "--variant", "q4", env=env)
                assert code == 0, (name, code, error)
                export = home / "models/image" / name / "q4"
                assert (export / "model.safetensors").read_bytes() == b"legacy"
            assert ("missing-root", "config.json") in not_found, not_found
            assert ("missing-sibling", "unused/config.json") not in downloads, downloads
            assert ("large-root", "config.json") not in downloads
            code, _, error = fixture.cli("pull", "hf.co/image/large-variant", "--variant", "too-large", env=env)
            assert code != 0 and b"64 MiB metadata limit" in error, error
            assert ("large-variant", "too-large/config.json") not in downloads
        finally:
            finished.set()
            thread.join(timeout=5)
            assert not thread.is_alive(), "test Hub stop deadline"


for number in SIGNALS:
    signal.signal(number, interrupt)
with tempfile.TemporaryDirectory(prefix="image-") as temporary:
    directory = Path(temporary)
    for repo, family in (("z", "z_image_turbo"), ("flux", "flux2_klein_4b"), ("text", "qwen3"), ("forecast", "chronos3")):
        install(directory / "home", repo, family)
    (directory / "home/aliases.json").write_text(json.dumps({"image-test": {"repo": "image/z"}}))
    checks = (
        check_http, check_refusals, check_cli, check_cli_linked_image_bundle, check_pull, check_frames,
        check_fifo, check_cancel, check_release,
        check_hung_unload, check_exit_during_unload, check_released_during_unload, check_unconfirmed_unload,
        check_worker_input, check_terminal_then_bad_frame, check_release_ack, check_ack_during_residency_update,
        check_release_ack_timeout, check_oversize_discriminator, check_queued_install, check_install_during_load,
        check_nonimage_during_load, check_install_lock, check_cancel_during_install_lookup,
        check_indexed_png, check_image_response_ownership, check_chunked_admission, check_exact_guidance,
        check_cleanup_after_discovery_timeout, check_interrupt_during_output, check_interrupt_during_creation,
        check_late_wire_cancel, check_reload_waiting_for_exit, check_exit_during_reload_hello,
    )
    for check in checks:
        check(directory)

print("Image checks passed.")
PY
