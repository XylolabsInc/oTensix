#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import json
import os
import signal
import struct
import sys
import time


def send(**reply):
    frame = json.dumps(reply).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(frame)) + frame)
    sys.stdout.buffer.flush()


def main():
    if sys.argv[1:] == ["--check"]:
        print("shutdown test stub (protocol 1)")
        return

    ignore_exit = os.environ["OTENSIX_STUB_IGNORE_EXIT"] == "1"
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
                send(type="hello", proto=1, tensix_runner="stub", ttnn="stub", device=device, features=[])
            elif kind == "load":
                send(type="loaded", family="qwen3", max_seq=request["max_seq"], seconds=0, device=device)
            elif kind == "unload":
                send(type="unloaded")
            elif kind == "generate":
                if path := os.environ.get("OTENSIX_STUB_REQUEST"):
                    with open(path, "w") as request_file:
                        json.dump(request, request_file)
                send(type="token", id=request["id"], t=0)
                send(type="done", id=request["id"], reason="length", n_prompt=len(request["tokens"]),
                     n_new=1, prefill_s=0, decode_s=0, cpu_s=0)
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
