#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import json
import os
import select
import signal
import struct
import sys
import time


def send(**reply):
    frame = json.dumps(reply).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(frame)) + frame)
    sys.stdout.buffer.flush()


def send_together(*replies):
    frames = [json.dumps(reply).encode() for reply in replies]
    sys.stdout.buffer.write(b"".join(struct.pack("<I", len(frame)) + frame for frame in frames))
    sys.stdout.buffer.flush()


def wait_gate():
    deadline = time.monotonic() + 30
    while not os.path.exists(os.environ["OTENSIX_STUB_GATE"]):
        if time.monotonic() >= deadline:
            raise RuntimeError("stub gate timed out")
        time.sleep(0.02)


def main():
    if sys.argv[1:] == ["--check"]:
        if path := os.environ.get("OTENSIX_STUB_CHECK_LOG"):
            with open(path, "a", buffering=1) as log:
                print(f"check-pid {os.getpid()}", file=log)
        if os.environ.get("OTENSIX_STUB_MODE") == "check_hang":
            while True:
                signal.pause()
        print("shutdown test stub (protocol 1)")
        return

    ignore_exit = os.environ["OTENSIX_STUB_IGNORE_EXIT"] == "1"
    mode = os.environ.get("OTENSIX_STUB_MODE", "")
    loads = 0
    loaded = False
    model = None
    device_id = None
    device = {"arch": "stub", "grid": [1, 1], "dram_banks": 1, "l1_bytes": 0, "simulator": False}
    with open(os.environ["OTENSIX_STUB_LOG"], "a", buffering=1) as log:
        print(f"pid {os.getpid()}", file=log)
        while header := sys.stdin.buffer.read(4):
            size, = struct.unpack("<I", header)
            request = json.loads(sys.stdin.buffer.read(size))
            kind = request["type"]
            print(kind, file=log)
            if kind == "hello":
                if delay := os.environ.get("OTENSIX_STUB_HELLO_DELAY"):
                    time.sleep(float(delay))
                send(type="hello", proto=1, tensix_runner="stub", ttnn="stub", device=device,
                     features=["forecast"] if mode in ("release_always", "release_before_reply", "exit_before_result", "release_then_exit", "forecast_exit_wait", "reload_exit_wait") else [])
            elif kind == "load":
                loads += 1
                model = os.path.basename(os.path.dirname(request["dir"]))
                device_id = request["device_id"]
                if mode == "routing":
                    print(f"load-device {device_id} {model}", file=log)
                if mode == "failed_load_exit" and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    send(type="error", kind="load", msg="planned load failure")
                    return
                if mode == "release" and loads == 2:
                    send(type="status", detail="waiting\nfor device")
                    send(type="status", detail="waiting\x00 for device " + "x" * 210)
                    wait_gate()
                loaded_reply = dict(type="loaded", family="qwen3", max_seq=request["max_seq"], seconds=0, device=device)
                if mode == "release_always":
                    send_together(loaded_reply, dict(type="released", reason="released at load handoff"))
                    loaded = False
                elif mode == "release_exit_once" and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    send_together(loaded_reply, dict(type="released", reason="released before exit"))
                    return
                else:
                    send(**loaded_reply)
                    loaded = True
            elif kind == "unload":
                if mode == "unload_release_fail":
                    send(type="error", kind="unload", msg="planned unload failure")
                    continue
                send(type="unloaded")
                loaded = False
                if mode == "exit_on_unload":
                    return
            elif kind == "forecast":
                if mode in ("release_before_reply", "exit_before_result", "release_then_exit") and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    if mode == "exit_before_result":
                        return
                    send(type="released", reason="released before result")
                    if mode == "release_then_exit":
                        return
                    print("released-before-error", file=log)
                    wait_gate()
                    loaded = False
                    send(type="error", id=request["id"], kind="state", msg="model released")
                    continue
                if not loaded:
                    print("forecast-without-model", file=log)
                    send(type="error", id=request["id"], kind="state", msg="model not loaded")
                    continue
                count = len(request["series"])
                horizon = request["horizon"]
                send(type="forecast_result", id=request["id"], levels=[0.5],
                     quantiles=[[[0.0] * horizon] for _ in range(count)],
                     mean=[[0.0] * horizon for _ in range(count)], seconds=0)
                if mode in ("forecast_exit_wait", "reload_exit_wait") and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    if mode == "reload_exit_wait":
                        send(type="released", reason="released before closed pipe")
                    with open(os.devnull, "wb") as sink:
                        os.dup2(sink.fileno(), sys.stdout.fileno())
                    print("stdout-closed", file=log)
                    if not select.select([sys.stdin], [], [], 30)[0] or os.read(sys.stdin.fileno(), 1) != b"":
                        raise RuntimeError("engine did not close input after stdout closed")
                    print("input-closed", file=log)
                    wait_gate()
                    return
            elif kind == "generate":
                if mode in ("release_before_reply", "exit_before_result", "release_then_exit") and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    if mode == "exit_before_result":
                        return
                    send(type="released", reason="released before result")
                    if mode == "release_then_exit":
                        return
                    print("released-before-error", file=log)
                    wait_gate()
                    loaded = False
                    send(type="error", id=request["id"], kind="state", msg="model released")
                    continue
                if not loaded:
                    print("generate-without-model", file=log)
                    send(type="error", id=request["id"], kind="state", msg="model not loaded")
                    continue
                if mode == "routing":
                    print(f"generate-device {device_id} {model}", file=log)
                    if model != "stub":
                        wait_gate()
                if mode == "bad_release":
                    send(type="token", id=request["id"], t=0)
                    send(type="released", reason="busy")
                    continue
                if mode == "release_then_token":
                    send_together(dict(type="released", reason="busy"), dict(type="token", id=request["id"], t=0))
                    continue
                if mode == "exit_after_token":
                    send(type="token", id=request["id"], t=0)
                    return
                if mode == "error_then_release":
                    send_together(dict(type="token", id=request["id"], t=0),
                                  dict(type="error", id=request["id"], kind="generate", msg="planned error"),
                                  dict(type="released", reason="released after error"))
                    return
                if path := os.environ.get("OTENSIX_STUB_REQUEST"):
                    with open(path, "w") as request_file:
                        json.dump(request, request_file)
                send(type="token", id=request["id"], t=0)
                send(type="done", id=request["id"], reason="length", n_prompt=len(request["tokens"]),
                     n_new=1, prefill_s=0, decode_s=0, cpu_s=0)
                if mode in ("unload_release_fail", "unload_exit", "unload_release_exit", "unload_release_success") and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    print("before-unload-read", file=log)
                    if not select.select([sys.stdin], [], [], 30)[0]:
                        raise RuntimeError("unload was not sent before the deadline")
                    print("unload-buffered", file=log)
                    if mode == "unload_exit":
                        return
                    send(type="released", reason="released before unload")
                    loaded = False
                    if mode == "unload_release_exit":
                        return
                elif mode == "release" and loads == 1:
                    send(type="released", reason="idle\nshared\x00" + "r" * 210)
                    loaded = False
                elif mode == "routing" and device_id == 0 and model == "stub":
                    send(type="released", reason="routing test")
                    loaded = False
                elif mode == "exit" and not os.path.exists(os.environ["OTENSIX_STUB_ONCE"]):
                    with open(os.environ["OTENSIX_STUB_ONCE"], "w"):
                        pass
                    return
                elif mode == "bad_status":
                    send(type="status", detail="unexpected")
            elif kind == "exit":
                if not ignore_exit:
                    return
            else:
                raise RuntimeError(f"unexpected request {kind!r}")
        print("eof", file=log)

    if ignore_exit:
        # Simulate a worker that stays alive after its input is closed.
        while True:
            signal.pause()


if __name__ == "__main__":
    main()
