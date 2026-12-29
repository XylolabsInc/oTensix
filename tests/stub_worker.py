#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import base64
import json
import os
from pathlib import Path
import select
import signal
import struct
import sys
import time
import zlib


def send_bytes(frame):
    sys.stdout.buffer.write(struct.pack("<I", len(frame)) + frame)
    sys.stdout.buffer.flush()


def send(**reply):
    send_bytes(json.dumps(reply).encode())


def send_together(*replies):
    frames = [json.dumps(reply).encode() for reply in replies]
    sys.stdout.buffer.write(b"".join(struct.pack("<I", len(frame)) + frame for frame in frames))
    sys.stdout.buffer.flush()


def wait_gate(suffix=""):
    deadline = time.monotonic() + 30
    while not os.path.exists(os.environ["OTENSIX_STUB_GATE"] + suffix):
        if time.monotonic() >= deadline:
            raise RuntimeError("stub gate timed out")
        time.sleep(0.02)


FRAME_LIMIT = 16 * 1024 * 1024


def read_request(deadline):
    def read_exact(size):
        data = bytearray()
        while len(data) < size:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([0], [], [], remaining)[0]:
                raise TimeoutError("stub worker request deadline")
            chunk = os.read(0, size - len(data))
            if not chunk:
                if not data:
                    return None
                raise EOFError("partial request frame")
            data.extend(chunk)
        return data

    header = read_exact(4)
    if header is None:
        return None
    size, = struct.unpack("<I", header)
    assert size <= FRAME_LIMIT
    return json.loads(read_exact(size))


class EmbedStub:
    def __init__(self, log):
        self.log = log
        self.gate = Path(os.environ["OTENSIX_STUB_GATE"])
        self.once = Path(os.environ["OTENSIX_STUB_ONCE"])
        self.metadata = None
        self.limit = None

    def note(self, name, value):
        print(name, json.dumps(value, separators=(",", ":")), file=self.log)

    def load(self, request, reply, model):
        self.note("load-frame", request)
        mode = os.environ["OTENSIX_STUB_MODE"]
        if mode in ("embed-load-gate", "embed-load-rollback"):
            self.note("load-gated", os.getpgrp())
            wait_gate()
            self.gate.unlink()
        if mode in ("embed-load-hang", "embed-load-escaped-pipes") and not self.once.exists():
            self.once.touch()
            if mode == "embed-load-escaped-pipes" and os.fork() == 0:
                try:
                    os.setsid()
                    self.note("embed-descendant", dict(pid=os.getpid(), group=os.getpgrp()))
                    wait_gate()
                    closed = []
                    for fd in (1, 2):
                        try:
                            os.write(fd, b"x")
                        except BrokenPipeError:
                            closed.append(fd)
                    self.note("closed-pipes", closed)
                finally:
                    os._exit(0)
            self.note("load-blocked", os.getpgrp())
            time.sleep(60)
        directory = Path(request["dir"])
        self.metadata = None
        if mode == "embed-load-gate" and not directory.is_dir():
            self.note("load-missing", model)
            send(type="error", kind="load", msg="export directory is missing")
            return
        if (directory / "embedding.json").is_file():
            self.metadata = json.loads((directory / "embedding.json").read_text())
            config = json.loads((directory / "config.json").read_text())
            self.limit = config.get("text_config", config)["max_position_embeddings"]
            assert request["max_seq"] > 0 and request["max_seq"] % 32 == 0
            assert request["trace"] is False and request["trace_mb"] == 0 and request["kernels"] is False
            if model == "small-allocation":
                reply["max_seq"] = 32
            self.limit = min(self.limit, reply["max_seq"])
            if model != "missing-loaded":
                reply["embedding"] = dict(self.metadata)
            if model == "bad-loaded":
                reply["embedding"]["dimensions"] = True
            if model == "different-loaded":
                reply["embedding"]["extra"] = {"mismatch": True}
            if model == "frame-limit":
                frame = json.dumps(reply).encode()
                send_bytes(frame + b" " * (FRAME_LIMIT - len(frame)))
                return
            if model == "model-error":
                send(type="error", kind="load", msg="planned load failure")
                return
        if mode == "embed-load-rollback":
            self.note("load-weights", (directory / "model.safetensors").read_text())
            wait_gate()
            self.gate.unlink()
        if os.environ["OTENSIX_STUB_MODE"] == "embed-reloading" and self.once.exists():
            send(type="status", detail="waiting\nfor device")
            wait_gate()
        send(**reply)

    def error(self, ident, kind, message, param=None, *, reason=None):
        reply = dict(type="error", id=ident, kind=kind, msg=message)
        if param is not None:
            reply["param"] = param
        if reason is not None:
            reply["reason"] = reason
        self.note("embed-terminal", reply)
        send(**reply)

    def hold(self, ident, action):
        deadline = time.monotonic() + 15
        while not self.gate.exists():
            if time.monotonic() >= deadline:
                raise TimeoutError("embedding gate deadline")
            if select.select([0], [], [], 0.02)[0]:
                command = read_request(deadline)
                assert command == {"type": "cancel", "id": ident}, command
                self.note("embed-cancel", command)
                if action != "@cancel-hang":
                    self.error(ident, "cancel", "canceled")
                    return False
        return True

    def run(self, request):
        assert set(request) == {"type", "id", "inputs", "pooling", "normalize",
                                "truncate", "dimensions", "max_tokens", "dtype"}
        assert request["pooling"] == "model" and request["normalize"] is True and request["dtype"] == "f32"
        ident, inputs, limit = request["id"], request["inputs"], request["max_tokens"]
        assert 1 <= len(ident.encode()) <= 128
        assert 1 <= len(inputs) <= 64 and all(inputs)
        assert sum(map(len, (text.encode() for text in inputs))) <= 1024 * 1024
        self.note("embed-frame", request)
        if self.metadata is None:
            self.error(ident, "embed", "wrong model", "model")
            return False
        assert 1 <= limit <= self.limit
        width = request["dimensions"] or self.metadata["dimensions"]
        assert self.metadata["min_dimensions"] <= width <= self.metadata["dimensions"]
        action = inputs[0]
        if action == "@release-wrong-ack":
            send(type="released", reason="stub release")
            self.error(ident + "x", "state", "no model is loaded")
            return False
        if action in ("@release-first", "@exit-first", "@release-exit", "@release-repeat"):
            if action == "@release-repeat" or not self.once.exists():
                self.once.touch()
                if action == "@exit-first":
                    return True
                send(type="released", reason="stub released before start")
                print("released-before-embed-error", file=self.log)
                if action == "@release-exit":
                    return True
                if os.environ["OTENSIX_STUB_MODE"] == "embed-reloading":
                    deadline = time.monotonic() + 15
                    while not self.gate.with_suffix(".ack").exists():
                        if time.monotonic() >= deadline:
                            raise TimeoutError("embedding release acknowledgment gate deadline")
                        time.sleep(0.02)
                self.error(ident, "state", "no model is loaded")
                return False
        if action == "@truncated":
            sys.stdout.buffer.write(b"\x10\0\0\0{")
            sys.stdout.buffer.flush()
            return True
        if action == "@too-large-frame":
            sys.stdout.buffer.write(struct.pack("<I", FRAME_LIMIT + 1))
            sys.stdout.buffer.flush()
            return True
        counts = [len(text.encode()) + 1 for text in inputs]  # one special token
        tokens = sum(min(count, limit) for count in counts)
        if action == "@backend-input" or not request["truncate"] and max(counts) > limit:
            self.error(ident, "embed", "input exceeds max_tokens", "inputs")
            return False
        if action == "@empty-tokens" or tokens > 300_000:
            self.error(ident, "embed", "input token count outside limits", "inputs")
            return False
        if action == "@internal-param":
            self.error(ident, "embed", "invalid max_tokens", "max_tokens")
            return False
        if action == "@wrong-model":
            self.error(ident, "embed", "wrong model", "model")
            return False
        if action == "@missing-param":
            self.error(ident, "embed", "missing param")
            return False
        if action == "@bad-error-id":
            self.error(ident + "x", "embed", "bad id", "inputs")
            return False
        if action == "@hold-before" and not self.hold(ident, action):
            return False
        if action != "@missing-start":
            send(type="embed_start", id=ident + "x" if action == "@bad-start-id" else ident)
            self.note("embed-start", ident)
        if action == "@start-twice":
            send(type="embed_start", id=ident)
        if action == "@cancel-hang":
            # Keep the worker's output pipes open if only the worker PID is killed.
            child = os.fork()
            if child == 0:
                time.sleep(60)
                os._exit(0)
            self.note("embed-descendant", dict(pid=child, group=os.getpgrp()))
        if action in ("@hold", "@cancel-hang"):
            if not self.hold(ident, action):
                return False
        if action == "@release-after-start":
            send(type="released", reason="invalid release")
            return False
        if action == "@exit-after-start":
            return True
        if action in ("@oom", "@internal"):
            self.error(ident, action[1:], "planned execution failure")
            return False
        if action == "@reply-too-large":
            self.error(ident, "internal", "planned oversize reply", reason="reply_too_large")
            return False

        pairs = [(0.6, 0.8), (-0.0, 1.0)]
        vectors = [[*pairs[index % 2], *([0.0] * max(0, width - 2))]
                   if width > 1 else [1.0] for index in range(len(inputs))]
        bad_values = {"@nan": float("nan"), "@infinity": float("inf"), "@not-unit": 0.1}
        if action in bad_values:
            vectors[0][0] = bad_values[action]
        if action == "@zero":
            vectors[0] = [0.0] * width
        if action == "@within-tolerance":
            vectors[0] = [0.9995] + [0.0] * (width - 1)
        if action == "@wrong-bytes":
            vectors[0].pop()
        packed = [base64.b64encode(struct.pack(f"<{len(vector)}f", *vector)).decode() for vector in vectors]
        if action == "@bad-base64":
            packed[0] = "!" + packed[0][1:]
        if action == "@bad-padding":
            alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
            packed[0] = packed[0][:-2] + alphabet[alphabet.index(packed[0][-2]) + 1] + "="
        if action == "@bad-vector-count":
            packed.pop()
        if action == "@too-many-vectors":
            packed *= 65
        reply = dict(type="embed_result", id=ident, dtype="f32", encoding="base64", dimensions=width,
                     embeddings=packed, prompt_tokens=tokens, seconds=0)
        faults = {"@bad-result-id": ("id", "r" * 129), "@bad-dtype": ("dtype", "float"),
                  "@bad-encoding": ("encoding", "utf8"), "@bad-width": ("dimensions", width + 1),
                  "@float-width": ("dimensions", float(width)), "@negative-time": ("seconds", -1),
                  "@nonfinite-time": ("seconds", float("inf")), "@bad-tokens": ("prompt_tokens", 0),
                  "@too-many-tokens": ("prompt_tokens", 300_001), "@bool-tokens": ("prompt_tokens", True)}
        if action in faults:
            key, value = faults[action]
            reply[key] = value
        if action == "@escaped-vector":
            frame = json.dumps(reply).replace(packed[0], "\\u%04x" % ord(packed[0][0]) + packed[0][1:])
            send_bytes(frame.encode())
        elif action in ("@metadata-limit", "@metadata-oversize"):
            frame = json.dumps(reply).encode()
            metadata_bytes = len(frame) - sum(map(len, packed))
            cap = 2048 + (action == "@metadata-oversize")
            send_bytes(frame + b" " * (cap - metadata_bytes))
        elif action == "@duplicate-terminal":
            send_together(reply, reply)
        else:
            send(**reply)
        self.note("embed-terminal", {"id": ident, "type": "embed_result"})
        if action == "@idle-release":
            send(type="released", reason="stub idle release")
            self.metadata = None
        return action == "@idle-exit"


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def image_png(width, height, size=None, *, compressed=None):
    header = struct.pack(">2I5B", width, height, 8, 2, 0, 0, 0)
    pixels = zlib.compress((b"\x00" + b"\xff\x00\x00" * width) * height) if compressed is None else compressed
    prefix = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", header) + png_chunk(b"IDAT", pixels)
    end = png_chunk(b"IEND", b"")
    if size is not None:
        prefix += png_chunk(b"npAd", bytes(size - len(prefix) - len(end) - 12))
    return prefix + end


def indexed_png(width, height, *, interlaced, bad_index):
    passes = ((0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
              (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)) if interlaced else ((0, 0, 1, 1),)
    filtered = bytearray()
    for x, y, dx, dy in passes:
        stride = (len(range(x, width, dx)) + 3) // 4
        previous = bytes(stride)
        for row, _ in enumerate(range(y, height, dy)):
            pixels = bytearray([0xAA]) * stride  # Four palette indices of 2 per byte.
            if bad_index and row == 4:
                pixels[1] = 0xAB
            filter_type = row % 5
            filtered.append(filter_type)
            for i, pixel in enumerate(pixels):
                a = pixels[i - 1] if i else 0
                b = previous[i]
                c = previous[i - 1] if i else 0
                p = a + b - c
                predictor = [0, a, b, (a + b) // 2, min((a, b, c), key=lambda value: abs(p - value))]
                filtered.append((pixel - predictor[filter_type]) % 256)
            previous = pixels
    header = struct.pack(">IIBBBBB", width, height, 2, 3, 0, 0, int(interlaced))
    return (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", header) + png_chunk(b"PLTE", bytes(range(9)))
            + png_chunk(b"IDAT", zlib.compress(filtered)) + png_chunk(b"IEND", b""))


class ImageStub:
    families = {"z_image_turbo": 0, "flux2_klein_4b": 1}

    def __init__(self, log, mode):
        self.log = log
        self.mode = mode
        self.once = Path(os.environ["OTENSIX_STUB_ONCE"])
        self.family = None

    def note(self, name, value):
        print(name, json.dumps(value, separators=(",", ":")), file=self.log)

    def load(self, request, reply):
        self.note("image-load", request)
        directory = Path(request["dir"])
        config = json.loads((directory / "config.json").read_text())
        self.family = config["model_type"]
        if self.family in self.families:
            assert request["max_seq"] == 512 and request["trace"] is False and request["kernels"] is False, request
            reply.update(family=self.family, max_seq=57)
        if self.mode == "image-reload-status" and self.once.exists():
            send(type="status", detail="waiting\x00 for device\n")
            self.note("image-load-gated", None)
            wait_gate()
        if self.mode == "image-gated-load":
            self.note("image-load-gated", None)
            wait_gate()
            try:
                (directory / config["test_weights"]).read_bytes()
            except FileNotFoundError:
                send(type="error", kind="load", msg="could not open test weights")
                self.family = None
                return False
        if self.mode == "image-frame-limit":
            frame = json.dumps(reply).encode()
            send_bytes(frame + b" " * (FRAME_LIMIT - len(frame)))
        elif self.mode == "image-load-bad-family":
            send(**(reply | {"family": "qwen3"}))
        else:
            send(**reply)
        return True

    def cancel(self, ident):
        cancel = read_request(time.monotonic() + 20)
        assert cancel == {"type": "cancel", "id": ident}, cancel
        self.note("image-cancel", ident)

    def run(self, request):
        self.note("image-frame", request)
        assert set(request) == {"type", "id", "prompt", "negative_prompt", "width", "height", "steps", "guidance", "seed", "n"}
        ident = request["id"]
        assert type(ident) is str and 1 <= len(ident.encode()) <= 128
        prompt = request["prompt"]
        assert type(prompt) is str and prompt.strip() and len(prompt) <= 32000
        width, height, steps, seed, n = (request[key] for key in ("width", "height", "steps", "seed", "n"))
        assert all(type(value) is int for value in (width, height, steps, seed, n))
        assert all(256 <= side <= 1536 and side % 32 == 0 for side in (width, height))
        assert width * height <= 1572864 and 2 <= steps <= 100 and 0 <= seed <= 4294967295 and n == 1
        assert self.family in self.families and type(request["guidance"]) in (int, float)
        assert request["negative_prompt"] is None and request["guidance"] == self.families[self.family]

        def error(kind, msg, **fields):
            send(type="error", id=ident, kind=kind, msg=msg, **fields)
            self.note("image-terminal", {"id": ident, "kind": kind})

        if prompt in ("@shape", "@prompt-limit"):
            param = "size" if prompt == "@shape" else "prompt"
            error("image", "export rejected " + param, param=param)
            return False
        if prompt == "@wrong-error-id":
            send(type="error", id=ident + "-unknown", kind="image", msg="wrong id", param="size")
            return False
        if prompt == "@oversize-before-start":
            error("internal", "PNG exceeds 8 MiB", reason="reply_too_large")
            return False
        if prompt == "@exit-to-hello" and not self.once.exists():
            self.once.touch()
            return True
        if prompt == "@release-burst" and not self.once.exists():
            self.once.touch()
            self.family = None
            send_together(dict(type="released", reason="released before image start"),
                          dict(type="error", id=ident, kind="state", msg="model released"))
            self.note("image-release-burst", ident)
            return False
        if prompt in ("@release-gated", "@release-no-ack", "@release-closed") and not self.once.exists():
            self.once.touch()
            if prompt == "@release-closed":
                self.note("image-before-release", ident)
                wait_gate()
            send(type="released", reason="released before image start")
            self.family = None
            self.note("image-release-gated", ident)
            if prompt == "@release-closed":
                error("state", "model released")
                with open(os.devnull, "wb") as sink:
                    os.dup2(sink.fileno(), sys.stdout.fileno())
                if not select.select([sys.stdin], [], [], 15)[0] or os.read(sys.stdin.fileno(), 1) != b"":
                    raise RuntimeError("engine did not close input after stdout closed")
                self.note("image-input-closed", ident)
                wait_gate(".exit")
                return True
            wait_gate()
            if prompt == "@release-gated":
                error("state", "model released")
            return False
        if prompt in ("@release-once", "@exit-once", "@always-release", "@always-exit", "@release-without-error"):
            if prompt.startswith("@always-") or not self.once.exists():
                self.once.touch()
                if prompt in ("@exit-once", "@always-exit"):
                    return True
                send(type="released", reason="released before image start")
                self.family = None
                if prompt == "@release-without-error":
                    return True
                error("state", "model released")
                return False
        if prompt == "@truncated-before-start":
            sys.stdout.buffer.write(struct.pack("<I", 90) + b'{"type":"image_pro')
            sys.stdout.buffer.flush()
            return True
        if prompt == "@queued-cancel":
            self.cancel(ident)
            error("cancel", "canceled before start")
            return False
        if prompt == "@over-frame":
            sys.stdout.buffer.write(struct.pack("<I", FRAME_LIMIT + 1))
            sys.stdout.buffer.flush()
            return False

        start = dict(type="image_progress", id=ident, stage="start", completed=0, total=steps - 1)
        denoise = start | {"stage": "denoise", "completed": 1}
        if prompt == "@wrong-progress-id":
            send(**(start | {"id": ident + "-unknown"}))
            return False
        if prompt == "@denoise-first":
            send(**denoise)
            return False
        if prompt == "@bool-progress":
            send(**(start | {"completed": False}))
            return False
        if prompt != "@result-first":
            send(**start)
            self.note("image-start", ident)
        if prompt == "@exit-start":
            return True
        if prompt == "@release-start":
            send(type="released", reason="released after image start")
            return False
        if prompt == "@status-outside":
            send(type="status", detail="not loading")
            return False
        if prompt == "@duplicate-start":
            send(**start)
            return False
        if prompt == "@bad-total":
            send(**(denoise | {"total": steps + 1}))
            return False
        if prompt == "@bad-order":
            send_together(denoise | {"completed": 2}, denoise)
            return False
        if prompt in ("@cancel", "@ignore-cancel"):
            self.cancel(ident)
            if prompt == "@ignore-cancel":
                wait_gate()
            error("cancel", "canceled after start")
            return False
        if prompt == "@png-too-large":
            error("internal", "PNG exceeds 8 MiB", reason="reply_too_large")
            return False
        if prompt == "@oversize-unmarked":
            self.family = None
            error("internal", "PNG exceeds 8 MiB")
            return False
        if prompt in ("@internal", "@oom"):
            self.family = None
            error(prompt[1:], "planned execution failure")
            return False
        if prompt in ("@gated", "@gated-png-limit", "@result-bad-tail"):
            send(**denoise)
            self.note("image-gated", ident)
            wait_gate()

        size = {"@png-limit": 8388608, "@gated-png-limit": 8388608, "@png-over": 8388609}.get(prompt)
        png = image_png(width, height, size, compressed=b"not a zlib stream" if prompt == "@bad-deflate" else None)
        if prompt == "@result-bad-tail":
            png = image_png(width, height, compressed=zlib.compress(bytes((1 + width * 3) * height)))
        if prompt.startswith("@indexed-"):
            png = indexed_png(width, height, interlaced=prompt != "@indexed-bad-row", bad_index=prompt != "@indexed-valid")
        if prompt == "@png-wrong-size":
            png = image_png(width + 32, height)
        if prompt == "@truncated-png":
            png = png[:-12]
        if prompt == "@bad-crc":
            png = png[:-1] + bytes([png[-1] ^ 1])
        result = dict(type="image_result", id=ident, format="png", width=width, height=height, seed=seed,
                      png_b64=base64.b64encode(png).decode(), seconds=0)
        changes = {"@bad-base64": {"png_b64": "%%%%"}, "@wrong-width": {"width": width + 32},
                   "@wrong-seed": {"seed": seed ^ 1}, "@bool-seed": {"seed": True}, "@bad-seconds": {"seconds": -1},
                   "@wrong-result-id": {"id": ident + "-unknown"}, "@bad-format": {"format": "jpeg"}}
        result.update(changes.get(prompt, {}))
        if prompt == "@noncanonical-base64":
            # The PNG limit has one padding byte. Set an unused low bit of the final base64 symbol.
            packed = base64.b64encode(image_png(width, height, 4097)).decode()
            alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
            assert packed.endswith("=") and not packed.endswith("==")
            result["png_b64"] = packed[:-2] + alphabet[alphabet.index(packed[-2]) ^ 1] + "="
        if prompt == "@over-base64":
            result["png_b64"] = "A" * 11_184_816
        if prompt == "@committed-cancel":
            self.note("image-committed", ident)
            self.cancel(ident)
        if prompt in ("@metadata-limit", "@metadata-over", "@escaped-base64", "@duplicate-id-field"):
            frame = json.dumps(result).encode()
            if prompt.startswith("@metadata-"):
                cap = 2048 if prompt == "@metadata-limit" else 2049
                frame += b" " * (cap - (len(frame) - len(result["png_b64"])))
            elif prompt == "@escaped-base64":
                frame = frame.replace(b'"iVBOR', b'"\\u0069VBOR', 1)
            else:
                frame = frame[:-1] + b',"id":' + json.dumps(ident).encode() + b'}'
            send_bytes(frame)
        elif prompt == "@duplicate-terminal":
            send_together(result, result)
        elif prompt == "@result-bad-tail":
            encoded = json.dumps(result, separators=(",", ":")).encode()
            burst = struct.pack("<I", len(encoded)) + encoded + struct.pack("<I", FRAME_LIMIT + 1)
            assert len(burst) <= os.fpathconf(sys.stdout.fileno(), "PC_PIPE_BUF")
            written = os.write(sys.stdout.fileno(), burst)
            assert written == len(burst)
        else:
            send(**result)
        self.note("image-terminal", {"id": ident, "kind": "result"})
        if prompt == "@idle-release":
            send(type="released", reason="stub idle image release")
            self.family = None
        return prompt == "@idle-exit"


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
    embedding_tests = mode.startswith("embed")
    device = {"arch": "stub", "grid": [1, 1], "dram_banks": 1, "l1_bytes": 0, "simulator": False}
    with open(os.environ["OTENSIX_STUB_LOG"], "a", buffering=1) as log:
        print(f"pid {os.getpid()}", file=log)
        embed = EmbedStub(log) if embedding_tests else None
        image = ImageStub(log, mode) if mode.startswith("image") else None
        while True:
            if embed or image:
                request = read_request(time.monotonic() + 90)
                if request is None:
                    break
            else:
                header = sys.stdin.buffer.read(4)
                if not header:
                    break
                size, = struct.unpack("<I", header)
                request = json.loads(sys.stdin.buffer.read(size))
            kind = request["type"]
            print(kind, file=log)
            if kind == "hello":
                if image and mode == "image-hello-exit" and image.once.exists():
                    marker = image.once.with_name("hello-exited")
                    if not marker.exists():
                        marker.touch()
                        print("hello-exited", file=log)
                        return
                if delay := os.environ.get("OTENSIX_STUB_HELLO_DELAY"):
                    time.sleep(float(delay))
                features = (["forecast"] if mode in ("release_always", "release_before_reply", "exit_before_result",
                                                    "release_then_exit", "forecast_exit_wait", "reload_exit_wait") else [])
                if embed:
                    features = ["forecast", "image"] if mode == "embed-old" else ["forecast", "image", "embed"]
                if image:
                    features = ["forecast", "image"] if mode == "image-old" else ["forecast", "image", "image_generation"]
                send(type="hello", proto=1, tensix_runner="stub", ttnn="stub", device=device, features=features)
            elif kind == "load":
                loads += 1
                model = os.path.basename(os.path.dirname(request["dir"]))
                device_id = request["device_id"]
                answer = [0]
                if (scripted := Path(request["dir"]) / "stub-tokens.json").is_file():
                    answer = json.loads(scripted.read_text())
                if request["kernels"]:
                    print(f"kernels {os.environ['TENSIX_KERNELS']}", file=log)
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
                if embed:
                    embed.load(request, loaded_reply, model)
                    loaded = True
                elif image:
                    loaded = image.load(request, loaded_reply)
                elif mode == "release_always":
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
                if image and mode in ("image-hang-unload", "image-exit-unload") and not image.once.exists():
                    image.once.touch()
                    print("unload-gated", file=log)
                    wait_gate()
                    return
                if mode == "image-released-unload":
                    if loaded:
                        send_together(dict(type="released", reason="released before image unload"),
                                      dict(type="error", kind="state", msg="model not loaded"))
                    else:
                        send(type="error", kind="state", msg="model not loaded")
                    loaded = False
                    image.family = None
                    continue
                if mode == "unload_release_fail":
                    send(type="error", kind="unload", msg="planned unload failure")
                    continue
                send(type="unloaded")
                loaded = False
                if embed:
                    embed.metadata = None
                if image:
                    image.family = None
                if mode == "exit_on_unload":
                    return
            elif kind == "embed" and embed:
                if embed.run(request):
                    return
            elif kind == "image_generate" and image:
                if image.run(request):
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
                if embed:
                    embed.note("generate-frame", {"model": model, "image": "image" in request})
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
                for token in answer:
                    send(type="token", id=request["id"], t=token)
                send(type="done", id=request["id"], reason="length", n_prompt=len(request["tokens"]),
                     n_new=len(answer), prefill_s=0, decode_s=0, cpu_s=0)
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
            elif kind == "cancel":
                # In-flight operations read their own cancel. An idle cancel has an unknown or finished ID.
                continue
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
