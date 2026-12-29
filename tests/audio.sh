#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 /path/to/otensix" >&2
    exit 2
fi

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 - "$1" "$test_dir/stub_speech_worker.py" <<'PY'
import base64
from contextlib import contextmanager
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
from uuid import uuid4


BINARY = Path(sys.argv[1]).resolve(strict=True)
STUB = Path(sys.argv[2]).resolve(strict=True)
sys.dont_write_bytecode = True
sys.path.insert(0, str(STUB.parent))
from stub_speech_worker import BOUNDARY, INVALID_WAV, PCM, SEGMENTS, WAV

WHISPER = "whisper:large-v3-turbo"
CUSTOM = "qwen3-tts:0.6b-customvoice"
CUSTOM_LARGE = "qwen3-tts:1.7b-customvoice"
BASE = "qwen3-tts:0.6b-base-bfp8"
DESIGN = "qwen3-tts:1.7b-voicedesign"
TEXT = "hf.co/audio-test/text"
TRANSCRIPT = "/v1/audio/transcriptions"
SPEECH = "/v1/audio/speech"
REFERENCE = base64.b64encode(WAV).decode()
TRANSCRIPT_TYPE = f'multipart/form-data; boundary="{BOUNDARY}"'
TIMEOUT = 8


def install(home, repo, config, variant="@root"):
    directory = home / "models" / repo / variant
    directory.mkdir(parents=True)
    data = json.dumps(config).encode()
    (directory / "config.json").write_bytes(data)
    manifest = home / "manifests/hf.co" / repo / f"{variant}.json"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({
        "commit": "0" * 40, "pulled_at": "2026-12-07T00:00:00Z",
        "files": [{"path": "config.json", "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                   "git_oid": hashlib.sha1(data).hexdigest()}],
    }))


def install_exports(home):
    def tts(kind, size):
        return {
            "model_type": "qwen3_tts", "tts_model_type": kind, "tts_model_size": size,
            "talker_config": {"spk_id": {"ryan": 0, "vivian": 1}, "codec_language_id": {"english": 2}},
        }

    install(home, "Xylolabs/whisper-large-v3-turbo-Tenstorrent-Tensix", {"model_type": "whisper"}, "bfp4-packed")
    install(home, "Xylolabs/Qwen3-TTS-12Hz-0.6B-CustomVoice-Tenstorrent-Tensix", tts("custom_voice", "0b6"), "bfp4-packed")
    install(home, "Xylolabs/Qwen3-TTS-12Hz-1.7B-CustomVoice-Tenstorrent-Tensix", tts("custom_voice", "1b7"), "bfp4-packed")
    install(home, "Xylolabs/Qwen3-TTS-12Hz-0.6B-Base-Tenstorrent-Tensix", tts("base", "0b6"), "bfp8-packed")
    install(home, "Xylolabs/Qwen3-TTS-12Hz-1.7B-VoiceDesign-Tenstorrent-Tensix", tts("voice_design", "1b7"), "bfp4-packed")
    install(home, "audio-test/text", {"model_type": "qwen3"})
    (home / "config.json").write_text(json.dumps({"worker_command": [sys.executable, str(STUB)]}))


def frames(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_bytes().split(b"\n")[:-1]]


def find_frame(log, kind, **fields):
    return next((frame for frame in frames(log)
                 if frame["type"] == kind and all(frame.get(key) == value for key, value in fields.items())), None)


def kill_group(pid):
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


@contextmanager
def child(root, label, args, features="transcribe speech audio_start", *, load_gate=None):
    log = root / f"{label}.frames"
    output = root / f"{label}.stdout"
    errors = root / f"{label}.stderr"
    env = dict(os.environ, OTENSIX_HOME=str(root / "home"), OTENSIX_AUDIO_STUB_LOG=str(log),
               OTENSIX_AUDIO_STUB_FEATURES=features, OTENSIX_CANCEL_TIMEOUT="3")
    env.pop("OTENSIX_WORKER_COMMAND", None)
    env.pop("OTENSIX_KEEP_ALIVE", None)
    if load_gate is not None:
        env["OTENSIX_AUDIO_STUB_LOAD_GATE"] = str(load_gate)
    with output.open("wb") as stdout, errors.open("wb") as stderr:
        process = subprocess.Popen([BINARY, *args], cwd=root, env=env, stdout=stdout, stderr=stderr,
                                   start_new_session=True)
    try:
        yield process, log, output, errors
    except Exception:
        print(output.read_text(errors="replace"), errors.read_text(errors="replace"), file=sys.stderr)
        if log.exists():
            print(log.read_text(errors="replace"), file=sys.stderr)
        raise
    finally:
        kill_group(process.pid)
        try:
            process.wait(timeout=TIMEOUT)
        finally:
            for frame in frames(log):
                if frame["type"] == "process":
                    kill_group(frame["pid"])


def cli(root, label, args, success=True):
    with child(root, label, args) as (process, log, output, errors):
        status = process.wait(timeout=TIMEOUT)
        stderr = errors.read_bytes()
        assert (status == 0) == success, (status, stderr)
        return output.read_bytes(), stderr, frames(log)


@contextmanager
def connect(port):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)
    try:
        yield connection
    finally:
        connection.close()


def call(port, path, body=None, content_type="application/json"):
    with connect(port) as connection:
        if body is None:
            connection.request("GET", path)
        else:
            connection.request("POST", path, body, {"Content-Type": content_type})
        response = connection.getresponse()
        return response.status, response.getheader("Content-Type"), response.read()


def json_body(model=CUSTOM, **fields):
    return json.dumps({"model": model, "input": "Hello", **fields}).encode()


def form(*, fold_headers=False, **overrides):
    fields = {"model": WHISPER, "file": WAV, **overrides}
    parts = []
    for name, value in fields.items():
        if value is None:
            continue
        separator = "\r\n\t" if fold_headers else " "
        headers = f'Content-Disposition: form-data;{separator}name="{name}"'
        if name == "file":
            headers += '; filename="ignored;name.wav"\r\nContent-Type: audio/wav'
        data = value if isinstance(value, bytes) else value.encode()
        parts.append(f"--{BOUNDARY}\r\n{headers}\r\n\r\n".encode() + data + b"\r\n")
    return b"".join(parts) + f"--{BOUNDARY}--\r\n".encode()


def invalid(response, field):
    status, media, data = response
    assert status == 400 and media == "application/json", response
    error = json.loads(data)["error"]
    assert error["param"] == field, error
    return error["message"]


def wait_for(check, message):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(0.025)
    raise AssertionError(message)


def server_address():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    return port, ["serve", "--host", f"127.0.0.1:{port}"]


def listening(server, port):
    def ready():
        assert server.poll() is None, server.returncode
        try:
            return call(port, "/api/version")[0] == 200
        except (OSError, http.client.HTTPException):
            return False

    wait_for(ready, "serve did not start")


def assert_clean(root):
    leftovers = list((root / "home/tmp").iterdir())
    assert not leftovers, leftovers


def cli_checks(root):
    (root / "input.wav").write_bytes(WAV)
    stdout, _, log = cli(root, "transcribe", ["transcribe", WHISPER, "input.wav", "--language", "en", "--device-id", "2"])
    assert stdout == "".join(f"{text}\n" for text in SEGMENTS).encode(), stdout
    hello, load, transcribe, exit_frame = [frame for frame in log if frame["type"] != "process"]
    assert hello == {"type": "hello", "proto": 1} and exit_frame == {"type": "exit"}, log
    assert load["type"] == "load" and load["device_id"] == 2 and Path(load["dir"]).name == "bfp4-packed", load
    assert Path(transcribe["audio"]).resolve() == root / "input.wav", transcribe
    assert transcribe == {"type": "transcribe", "id": transcribe["id"], "audio": transcribe["audio"],
                          "language": "en", "notify_start": True}, transcribe

    _, _, log = cli(root, "base-cli", ["speak", BASE, "Hello", "--out", "base.wav", "--ref-audio", "input.wav",
                                      "--ref-text", "example", "--x-vector-only", "--seed", "13", "--greedy",
                                      "--language", "Auto", "--device-id", "4"])
    assert (root / "base.wav").read_bytes() == WAV
    load = next(frame for frame in log if frame["type"] == "load")
    assert load["device_id"] == 4 and Path(load["dir"]).name == "bfp8-packed", load
    speak = next(frame for frame in log if frame["type"] == "speak")
    assert Path(speak["out"]).resolve() == root / "base.wav", speak
    assert Path(speak["ref_audio"]).resolve() == root / "input.wav", speak
    assert speak == {"type": "speak", "id": speak["id"], "text": "Hello", "out": speak["out"],
                     "ref_audio": speak["ref_audio"], "ref_text": "example", "x_vector_only": True,
                     "seed": 13, "greedy": True, "language": "Auto", "notify_start": True}, speak

    _, _, log = cli(root, "voice-cli", ["speak", CUSTOM_LARGE, "Hello", "--out", "voice.wav",
                                       "--speaker", "ViViAn", "--instruct", "soft"])
    assert (root / "voice.wav").read_bytes() == WAV
    speak = next(frame for frame in log if frame["type"] == "speak")
    assert speak["speaker"] == "ViViAn" and speak["instruct"] == "soft", speak
    assert b"otensix transcribe" in cli(root, "run-whisper", ["run", WHISPER, "x"], success=False)[1]
    assert b"otensix speak" in cli(root, "run-tts", ["run", CUSTOM, "x"], success=False)[1]
    cli(root, "wrong-transcribe", ["transcribe", TEXT, "input.wav"], success=False)
    cli(root, "wrong-speak", ["speak", WHISPER, "x", "--out", "unused.wav"], success=False)
    assert not (root / "unused.wav").exists()


def oversized(port):
    with socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT) as sock:
        sock.sendall((f"POST {TRANSCRIPT} HTTP/1.1\r\nHost: localhost\r\nContent-Type: {TRANSCRIPT_TYPE}\r\n"
                      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n").encode())
        chunk = b"800000\r\n" + bytes(8 * 1024 * 1024) + b"\r\n"
        deadline = time.monotonic() + TIMEOUT
        for _ in range(8):
            remaining = deadline - time.monotonic()
            assert remaining > 0, "sending oversized upload timed out"
            sock.settimeout(remaining)
            sock.sendall(chunk)
        sock.sendall(b"1\r\nx\r\n0\r\n\r\n")
        sock.settimeout(TIMEOUT)
        with http.client.HTTPResponse(sock) as response:
            response.begin()
            assert response.status == 413, response.status


def disconnect_checks(root, port, log, server_logs):
    with connect(port) as connection:
        connection.request("POST", TRANSCRIPT, form(language="ko"), {"Content-Type": TRANSCRIPT_TYPE})
        active = wait_for(lambda: find_frame(log, "transcribe", language="ko"), "transcription did not start")
        assert Path(active["audio"]).is_file(), active
    canceled = wait_for(lambda: find_frame(log, "canceled", id=active["id"]), "transcription did not cancel")
    assert canceled["files_exist"], canceled
    wait_for(lambda: not Path(active["audio"]).exists(), "canceled transcription upload was not removed")

    tmp = root / "home/tmp"
    headers = {"Content-Type": "application/json"}
    reference = {"reference_audio": REFERENCE, "x_vector_only": True}

    def enqueues():
        return sum(path.read_text().count("Audio queued on chip") for path in server_logs)

    with connect(port) as running:
        running.request("POST", SPEECH, json_body(BASE, input="wait for cancel", **reference), headers)
        active = wait_for(lambda: find_frame(log, "speak", text="wait for cancel"), "speech did not start")
        assert Path(active["out"]).is_file() and Path(active["ref_audio"]).is_file(), active
        before = enqueues()
        with connect(port) as queued:
            queued.request("POST", SPEECH, json_body(BASE, input="queued", **reference), headers)
            wait_for(lambda: enqueues() > before, "second request did not queue")
        wait_for(lambda: len(list(tmp.glob("*.wav"))) == 2, "queued audio files were not removed")
    canceled = wait_for(lambda: find_frame(log, "canceled", id=active["id"]), "speech did not cancel")
    assert canceled["files_exist"], canceled
    wait_for(lambda: not list(tmp.iterdir()), "canceled speech files were not removed")
    assert not find_frame(log, "speak", text="queued"), frames(log)


def cancellation_timeout_check(root, port, log):
    loads = sum(frame["type"] == "load" for frame in frames(log))
    with connect(port) as connection:
        connection.request("POST", SPEECH, json_body(input="ignore cancel"), {"Content-Type": "application/json"})
        active = wait_for(lambda: find_frame(log, "speak", text="ignore cancel"), "speech did not start")
        assert json.loads(call(port, "/api/ps")[2])["models"]
    ignored = wait_for(lambda: find_frame(log, "cancel_ignored", id=active["id"]), "worker did not see cancel")
    assert ignored["files_exist"], ignored
    wait_for(lambda: not json.loads(call(port, "/api/ps")[2])["models"] and not Path(active["out"]).exists(),
             "cancellation timeout did not evict the resident and remove the output")
    assert call(port, SPEECH, json_body()) == (200, "audio/wav", WAV)
    assert sum(frame["type"] == "load" for frame in frames(log)) == loads + 2, frames(log)
    assert_clean(root)


def transcription_checks(root, port, log):
    response = call(port, TRANSCRIPT, form(language="en"), TRANSCRIPT_TYPE)
    assert response[:2] == (200, "application/json"), response
    assert json.loads(response[2]) == {"text": " ".join(SEGMENTS), "usage": {"type": "duration", "seconds": 1.25}}, response
    assert call(port, TRANSCRIPT, form(response_format="text", temperature="0"), TRANSCRIPT_TYPE) == (
        200, "text/plain", (" ".join(SEGMENTS) + "\n").encode()
    )
    folded = call(port, TRANSCRIPT, form(fold_headers=True, language="en"), TRANSCRIPT_TYPE)
    assert folded[:2] == response[:2] and json.loads(folded[2]) == json.loads(response[2]), folded
    transcribe = find_frame(log, "transcribe", language="en")
    assert Path(transcribe["audio"]).parent.resolve() == root / "home/tmp" and not Path(transcribe["audio"]).exists(), transcribe

    for overrides, field in (
        ({"file": None}, "file"), ({"file": b"fLaC"}, "file"), ({"model": None}, "model"),
        ({"model": TEXT}, "model"), ({"response_format": "srt"}, "response_format"),
        ({"response_format": "vtt"}, "response_format"), ({"response_format": "verbose_json"}, "response_format"),
        ({"temperature": "0.1"}, "temperature"), ({"temperature": "NaN"}, "temperature"), ({"prompt": ""}, "prompt"),
    ):
        invalid(call(port, TRANSCRIPT, form(**overrides), TRANSCRIPT_TYPE), field)
    invalid(call(port, TRANSCRIPT, b"not multipart", TRANSCRIPT_TYPE), "file")
    invalid(call(port, TRANSCRIPT, form(), "application/json"), "file")
    invalid(call(port, TRANSCRIPT, form(file=INVALID_WAV), TRANSCRIPT_TYPE), "file")
    invalid(call(port, TRANSCRIPT, form(language="unsupported"), TRANSCRIPT_TYPE), "language")
    count = len(frames(log))
    invalid(call(port, TRANSCRIPT, form(language="\0" * (3 * 1024 * 1024)), TRANSCRIPT_TYPE), "language")
    assert len(frames(log)) == count, frames(log)
    assert call(port, TRANSCRIPT, form(), TRANSCRIPT_TYPE)[0] == 200
    assert sum(frame["type"] == "load" for frame in frames(log)) == 1, frames(log)
    assert_clean(root)
    oversized(port)


def speech_checks(root, port, log):
    assert call(port, SPEECH, json_body()) == (200, "audio/wav", WAV)
    default_voice = find_frame(log, "speak", speaker="ryan")
    assert default_voice and Path(default_voice["out"]).parent.resolve() == root / "home/tmp", default_voice
    assert_clean(root)
    invalid(call(port, SPEECH, json_body(input="refused")), "input")
    loads = sum(frame["type"] == "load" for frame in frames(log))
    status, _, data = call(port, SPEECH, json_body(input="write failed"))
    assert status == 500 and json.loads(data)["error"]["param"] is None, (status, data)
    assert call(port, SPEECH, json_body()) == (200, "audio/wav", WAV)
    assert sum(frame["type"] == "load" for frame in frames(log)) == loads, frames(log)
    assert call(port, SPEECH, json_body(CUSTOM_LARGE, voice="ViViAn", instructions="calm", language="English",
                                       speed=1, stream_format="audio")) == (200, "audio/wav", WAV)
    assert find_frame(log, "speak", speaker="vivian", instruct="calm", language="English"), frames(log)
    assert call(port, SPEECH, json_body(BASE, reference_audio=REFERENCE, reference_text="Hello",
                                       x_vector_only=False, seed=7, greedy=True,
                                       response_format="pcm")) == (200, "audio/pcm", PCM)
    base = find_frame(log, "speak", ref_text="Hello", x_vector_only=False, seed=7, greedy=True)
    assert set(base) == {"type", "id", "text", "out", "ref_audio", "ref_text",
                         "x_vector_only", "seed", "greedy", "notify_start"}, base
    assert base["notify_start"] is True, base
    assert Path(base["ref_audio"]).parent.resolve() == root / "home/tmp", base
    assert_clean(root)
    invalid(call(port, SPEECH, json_body(BASE, reference_audio=base64.b64encode(INVALID_WAV).decode(),
                                         x_vector_only=True)), "reference_audio")
    assert_clean(root)
    assert call(port, SPEECH, json_body(DESIGN, input="é" * 4096, instructions="a" * 4096)) == (200, "audio/wav", WAV)
    for model, values, field in (
        (CUSTOM, {"input": ""}, "input"), (CUSTOM, {"input": "a" * 4097}, "input"),
        (WHISPER, {}, "model"), (TEXT, {}, "model"), (CUSTOM, {"instructions": "soft"}, "instructions"),
        (DESIGN, {"instructions": "a" * 4097}, "instructions"), (CUSTOM, {"response_format": "mp3"}, "response_format"),
        (CUSTOM, {"speed": 0.99}, "speed"), (CUSTOM, {"stream_format": "sse"}, "stream_format"),
        (CUSTOM, {"language": "unknown"}, "language"),
        (CUSTOM, {"reference_audio": REFERENCE}, "reference_audio"), (CUSTOM, {"reference_text": "x"}, "reference_text"),
        (CUSTOM, {"x_vector_only": True}, "x_vector_only"),
        (BASE, {"voice": "Ryan"}, "voice"), (DESIGN, {"voice": "Ryan"}, "voice"),
        (BASE, {"instructions": "soft"}, "instructions"), (BASE, {}, "reference_audio"),
        (BASE, {"reference_audio": REFERENCE, "reference_text": " "}, "reference_text"),
        (BASE, {"reference_audio": "?", "x_vector_only": True}, "reference_audio"),
        (BASE, {"reference_audio": base64.b64encode(b"OggS").decode(), "x_vector_only": True}, "reference_audio"),
    ):
        invalid(call(port, SPEECH, json_body(model, **values)), field)
    invalid(call(port, SPEECH, b'{"input":"hello"}'), "model")
    invalid(call(port, SPEECH, json.dumps({"model": CUSTOM})), "input")
    invalid(call(port, SPEECH, json_body(greedy="true")), "greedy")
    count = len(frames(log))
    invalid(call(port, SPEECH, json_body(BASE, reference_audio=REFERENCE,
                                         reference_text="\0" * (3 * 1024 * 1024))), "reference_text")
    oversized_grapheme = "a" + "\u0301" * (256 * 1024)
    invalid(call(port, SPEECH, json_body(input=oversized_grapheme)), "input")
    invalid(call(port, SPEECH, json_body(DESIGN, instructions=oversized_grapheme)), "instructions")
    assert len(frames(log)) == count, frames(log)
    message = invalid(call(port, SPEECH, json_body(voice="unknown")), "voice")
    assert "ryan" in message and "vivian" in message, message
    assert_clean(root)


def generation_checks(port):
    invalid(call(port, "/v1/completions", json.dumps({"model": WHISPER, "prompt": "hi", "stream": True})), "model")
    invalid(call(port, "/v1/chat/completions", json.dumps({
        "model": CUSTOM, "stream": True, "messages": [{"role": "user", "content": "hi"}]
    })), "model")
    status, _, data = call(port, "/api/generate", json.dumps({"model": WHISPER, "prompt": "hi"}))
    assert status == 400 and TRANSCRIPT in json.loads(data)["error"], (status, data)
    status, _, data = call(port, "/api/chat", json.dumps({
        "model": CUSTOM, "messages": [{"role": "user", "content": "hi"}]
    }))
    assert status == 400 and SPEECH in json.loads(data)["error"], (status, data)


def shutdown_check(root, server, port, log):
    with connect(port) as connection:
        connection.request("POST", SPEECH, json_body(input="wait for shutdown"), {"Content-Type": "application/json"})
        active = wait_for(lambda: find_frame(log, "speak", text="wait for shutdown"), "shutdown request did not start")
        server.send_signal(signal.SIGTERM)
        assert server.wait(timeout=TIMEOUT) == 0
    canceled = find_frame(log, "canceled", id=active["id"])
    assert canceled and canceled["files_exist"], frames(log)
    assert_clean(root)


def release_checks(root):
    cases = (
        ("release first", 200, 2, True),
        ("exit first", 200, 2, True),
        ("release always", 503, 3, True),
        ("exit after start", 500, 1, True),
        ("exit mid-frame", 500, 1, True),
        ("release after start", 500, 1, True),
        ("exit first", 500, 1, False),
    )
    for index, (action, status, attempts, reports_start) in enumerate(cases):
        port, args = server_address()
        features = "transcribe speech audio_start" if reports_start else "transcribe speech"
        with child(root, f"release-{index}", args, features=features) as (server, log, _, _):
            listening(server, port)
            response = call(port, SPEECH, json_body(input=action))
            assert response[0] == status, (action, response)
            requests = [frame for frame in frames(log) if frame["type"] == "speak"]
            assert len(requests) == attempts and len({frame["out"] for frame in requests}) == 1, frames(log)
            assert sum(frame["type"] == "load" for frame in frames(log)) == attempts, frames(log)
            assert_clean(root)
            server.send_signal(signal.SIGTERM)
            assert server.wait(timeout=TIMEOUT) == 0

    port, args = server_address()
    with child(root, "release-idle", args) as (server, log, _, _):
        listening(server, port)
        assert call(port, SPEECH, json_body(input="release idle")) == (200, "audio/wav", WAV)
        released = wait_for(lambda: json.loads(call(port, "/api/ps")[2])["released"], "missing audio release")
        assert len(released) == 1 and not json.loads(call(port, "/api/ps")[2])["models"], released
        assert call(port, "/api/generate", json.dumps({"model": CUSTOM, "keep_alive": 0}))[0] == 200
        assert not json.loads(call(port, "/api/ps")[2])["released"]
        assert call(port, SPEECH, json_body())[0] == 200
        assert sum(frame["type"] == "load" for frame in frames(log)) == 2, frames(log)
        server.send_signal(signal.SIGTERM)
        assert server.wait(timeout=TIMEOUT) == 0


def install_checks(root):
    manifest = root / "home/manifests/hf.co/Xylolabs/Qwen3-TTS-12Hz-0.6B-CustomVoice-Tenstorrent-Tensix/bfp4-packed.json"

    def repull():
        current = json.loads(manifest.read_text())
        staged = manifest.with_suffix(".new")
        staged.write_text(json.dumps({**current, "install_id": str(uuid4())}))
        staged.replace(manifest)

    repull()
    gate = root / "finish-audio-load"
    port, args = server_address()
    with child(root, "install-identity", args, load_gate=gate) as (server, log, _, _):
        listening(server, port)
        with connect(port) as connection:
            connection.request("POST", SPEECH, json_body(), {"Content-Type": "application/json"})
            wait_for(lambda: find_frame(log, "load"), "initial audio load did not start")
            repull()
            gate.touch()
            response = connection.getresponse()
            assert (response.status, response.read()) == (200, WAV)
        assert sum(frame["type"] == "load" for frame in frames(log)) == 2, frames(log)
        assert sum(frame["type"] == "speak" for frame in frames(log)) == 1, frames(log)

        repull()
        assert call(port, SPEECH, json_body()) == (200, "audio/wav", WAV)
        assert sum(frame["type"] == "load" for frame in frames(log)) == 3, frames(log)
        assert_clean(root)
        server.send_signal(signal.SIGTERM)
        assert server.wait(timeout=TIMEOUT) == 0

    cli_gate = root / "finish-cli-audio-load"
    output = root / "stale-install.wav"
    with child(root, "cli-install-identity", ["speak", CUSTOM, "Hello", "--out", str(output)],
               load_gate=cli_gate) as (process, log, _, errors):
        wait_for(lambda: find_frame(log, "load"), "CLI audio load did not start")
        repull()
        cli_gate.touch()
        assert process.wait(timeout=TIMEOUT) != 0
        assert "changed during load" in errors.read_text(), errors.read_text()
        assert not find_frame(log, "speak") and not output.exists(), frames(log)


def suite(root):
    home = root / "home"
    install_exports(home)
    cli_checks(root)
    tmp = home / "tmp"
    tmp.mkdir(exist_ok=True)
    user_wavs = [tmp / "saved.wav", tmp / "otensix-audio-saved.wav"]
    for path in user_wavs:
        path.write_bytes(WAV)
    (tmp / f"otensix-audio-{uuid4()}.wav").write_bytes(WAV)
    (tmp / "leftover.img").write_bytes(b"leftover")

    port, args = server_address()
    with child(root, "server", args) as (server, log, stdout, stderr):
        listening(server, port)
        assert set(tmp.iterdir()) == set(user_wavs)
        for path in user_wavs:
            assert path.read_bytes() == WAV
            path.unlink()
        assert_clean(root)
        transcription_checks(root, port, log)
        speech_checks(root, port, log)
        generation_checks(port)
        disconnect_checks(root, port, log, (stdout, stderr))
        cancellation_timeout_check(root, port, log)
        shutdown_check(root, server, port, log)

    port, args = server_address()
    with child(root, "old-worker", args, features="") as (server, log, _, _):
        listening(server, port)
        assert "transcribe" in invalid(call(port, TRANSCRIPT, form(), TRANSCRIPT_TYPE), "model")
        assert "speech" in invalid(call(port, SPEECH, json_body()), "model")
        assert not any(frame["type"] == "load" for frame in frames(log)), frames(log)
        assert_clean(root)
        server.send_signal(signal.SIGTERM)
        assert server.wait(timeout=TIMEOUT) == 0

    release_checks(root)
    install_checks(root)

    config_path = home / "config.json"
    config = json.loads(config_path.read_text())
    config_path.write_text(json.dumps({**config, "keep_alive": 0}))
    port, args = server_address()
    with child(root, "zero-keep-alive", args) as (server, log, _, _):
        listening(server, port)
        assert call(port, TRANSCRIPT, form(), TRANSCRIPT_TYPE)[0] == 200
        assert find_frame(log, "unload"), frames(log)
        assert call(port, SPEECH, json_body()) == (200, "audio/wav", WAV)
        assert sum(frame["type"] == "unload" for frame in frames(log)) == 2, frames(log)
        assert_clean(root)
        server.send_signal(signal.SIGTERM)
        assert server.wait(timeout=TIMEOUT) == 0


with tempfile.TemporaryDirectory(prefix="otensix-audio-") as directory:
    suite(Path(directory).resolve())
print("audio checks passed")
PY
