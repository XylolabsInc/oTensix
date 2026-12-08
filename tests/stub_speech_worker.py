#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import json
import os
from pathlib import Path
import struct
import sys
import time


BOUNDARY = "otensix-audio-test"
SEGMENTS = ["First window.", "둘째 창."]
PCM = struct.pack("<4h", -32768, -123, 124, 32767)


def chunk(tag, content):
    return tag + struct.pack("<I", len(content)) + content + b"\0" * (len(content) % 2)


fmt = struct.pack("<HHIIHH", 1, 1, 24000, 48000, 2, 16)
junk = f"\r\n--{BOUNDARY}-prefix\r\n".encode()
wav_content = b"WAVE" + chunk(b"fmt ", fmt) + chunk(b"JUNK", junk) + chunk(b"data", PCM)
WAV = chunk(b"RIFF", wav_content)
INVALID_WAV = b"RIFF\x04\x00\x00\x00WAVE"


def send(**reply):
    frame = json.dumps(reply).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(frame)) + frame)
    sys.stdout.buffer.flush()


def audio_paths(frame):
    return [Path(frame[field]) for field in ("audio", "out", "ref_audio") if field in frame]


def main():
    if sys.argv[1:] == ["--check"]:
        print("audio test stub (protocol 1)")
        return

    device = {"arch": "stub", "grid": [1, 1], "dram_banks": 1, "l1_bytes": 0, "simulator": False}
    features = os.environ["OTENSIX_AUDIO_STUB_FEATURES"].split()
    active = None
    family = None
    log_path = Path(os.environ["OTENSIX_AUDIO_STUB_LOG"])
    with log_path.open("a", buffering=1) as log:
        def record(**event):
            print(json.dumps(event), file=log)

        record(type="process", pid=os.getpid())
        while header := sys.stdin.buffer.read(4):
            size, = struct.unpack("<I", header)
            frame = json.loads(sys.stdin.buffer.read(size))
            record(**frame)
            kind = frame["type"]
            if kind == "hello":
                send(type="hello", proto=1, tensix_runner="audio-stub", ttnn="stub", device=device, features=features)
            elif kind == "load":
                assert not frame["trace"] and not frame["kernels"], frame
                if gate := os.environ.get("OTENSIX_AUDIO_STUB_LOAD_GATE"):
                    deadline = time.monotonic() + 5
                    while not Path(gate).exists():
                        if time.monotonic() >= deadline:
                            raise TimeoutError("audio load gate")
                        time.sleep(0.01)
                config = json.loads((Path(frame["dir"]) / "config.json").read_text())
                family = config["model_type"]
                send(type="loaded", family=family, max_seq=448, seconds=0, device=device)
            elif kind == "unload":
                assert active is None
                family = None
                send(type="unloaded")
            elif kind == "exit":
                assert active is None
                return
            elif kind in ("transcribe", "speak"):
                assert active is None, (active, frame)
                assert family == ("whisper" if kind == "transcribe" else "qwen3_tts"), frame
                assert all(path.is_absolute() for path in audio_paths(frame)), frame
                action = frame.get("text", frame.get("language"))
                id = frame["id"]
                reports_start = "audio_start" in features
                assert frame.get("notify_start") is (True if reports_start else None), frame
                if action in ("release first", "release always", "exit first"):
                    once = log_path.with_suffix(".once")
                    if action == "release always" or not once.exists():
                        once.touch()
                        if action == "exit first":
                            return
                        family = None
                        send(type="released", reason="audio released before start")
                        send(type="error", id=id, kind="state", msg="No model is loaded.")
                        continue
                if action == "exit mid-frame":
                    sys.stdout.buffer.write(struct.pack("<I", 35) + b'{')
                    sys.stdout.buffer.flush()
                    return
                if reports_start:
                    send(type="audio_start", id=id)
                if action == "release after start":
                    send(type="released", reason="invalid audio release")
                    continue
                if action == "exit after start":
                    Path(frame["out"]).write_bytes(WAV)
                    return
                paths = [Path(frame[field]) for field in ("audio", "ref_audio") if field in frame]
                if any(path.read_bytes() != WAV for path in paths):
                    send(type="error", id=frame["id"], kind="audio", msg="Unreadable or unsupported WAV.")
                elif frame.get("language") == "unsupported":
                    send(type="error", id=frame["id"], kind=kind, msg="Unsupported language.")
                elif frame.get("text") == "refused":
                    send(type="error", id=frame["id"], kind="speak", msg="Refused input.")
                elif action == "write failed":
                    send(type="error", id=id, kind="internal", msg="Could not write output file.")
                elif action in ("wait for cancel", "wait for shutdown", "ignore cancel") or frame.get("language") == "ko":
                    active = frame
                elif kind == "transcribe":
                    send(type="transcript", id=frame["id"], segments=SEGMENTS, audio_seconds=1.25, seconds=0.1)
                else:
                    Path(frame["out"]).write_bytes(WAV)
                    send(type="speech_result", id=id, samples=len(PCM) // 2, sample_rate=24000, seconds=0.1)
                    if action == "release idle":
                        family = None
                        send(type="released", reason="audio released while idle")
            elif kind == "cancel":
                if active is not None and frame["id"] == active["id"]:
                    if active.get("text") == "ignore cancel":
                        record(type="cancel_ignored", id=active["id"],
                               files_exist=all(path.exists() for path in audio_paths(active)))
                        continue
                    # Check file ownership at a worker boundary after receiving the cancel.
                    time.sleep(0.1)
                    record(type="canceled", id=active["id"], files_exist=all(path.exists() for path in audio_paths(active)))
                    send(type="error", id=active["id"], kind="cancel", msg="Request canceled.")
                    active = None
            else:
                raise RuntimeError(f"unexpected request {kind!r}")


if __name__ == "__main__":
    main()
