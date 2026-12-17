<!-- SPDX-License-Identifier: Apache-2.0
     Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc. -->

# Worker protocol 1 notes

Environment overrides:

- `OTENSIX_PYTHON` or `OTENSIX_WORKER_COMMAND`: override the configured worker Python interpreter or worker command.
- `OTENSIX_KEEP_ALIVE`: idle unload timeout (default 5 minutes).
- `OTENSIX_START_TIMEOUT`: worker startup timeout (default 2 minutes).

Frame handling details:

- `{"type":"released","reason":"..."}`: permitted when idle or before a request's first token or result (followed by its `error` reply). For audio requests with `notify_start: true`, `released` must precede `audio_start`. The worker stays available for another `load` after release.
- `{"type":"status","detail":"..."}`: permitted between `load` and `loaded`.
- Both `reason` and `detail` are single lines of at most 200 characters with control characters stripped. The server sends no reply to either frame.
- An image request that exceeds the PNG output limit after `start` returns a terminal `internal` error with `reason: "reply_too_large"`, telling `oTensix` the model can stay loaded.
