#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
"""Check that every short model name leads to an export on Hugging Face that otensix can select."""

import json
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ALIASES = Path(__file__).resolve().parent.parent / "Sources/OTStore/DefaultAliases.swift"
ROW = re.compile(r'^\s*\("([^"]+)", "([^"]+)", "([^"]+)", (?:nil|"([^"]+)")\),$', re.M)


def files(repo):
    """The repository's file names, or None if it is not public."""
    request = urllib.request.Request(
        f"https://huggingface.co/api/models/{repo}", headers={"User-Agent": "otensix-names"}
    )
    for attempt in range(5):
        try:
            with urllib.request.urlopen(request, timeout=60) as reply:
                return {entry["rfilename"] for entry in json.load(reply)["siblings"]}
        except urllib.error.HTTPError as error:
            if error.code in (401, 403, 404):
                return None
            if error.code != 429 and error.code < 500:
                raise
        except (urllib.error.URLError, TimeoutError):
            pass
        time.sleep(30 * (attempt + 1))
    sys.exit(f"{repo}: Hugging Face did not answer")


def is_export(names, folder):
    """The same rule as ExportLayout: a manifest, or a config with safetensors weights."""
    weights = ("model.safetensors", "model.safetensors.index.json")
    return f"{folder}/quant4.json" in names or (
        f"{folder}/config.json" in names and any(f"{folder}/{w}" in names for w in weights)
    )


def main():
    source = ALIASES.read_text()
    rows = ROW.findall(source)
    if not rows or len(rows) != len(re.findall(r'^\s*\("', source, re.M)):
        sys.exit("Could not read every row of DefaultAliases.swift.")
    repos, checked, bad = {}, 0, []
    for name, model, folder, bfp8 in rows:
        repo = f"Xylolabs/{model}-Tenstorrent-Tensix"
        if repo not in repos:
            repos[repo] = files(repo)
        for alias, variant in ((name, folder), (f"{name}-bfp8", bfp8)):
            if not variant:
                continue
            checked += 1
            if repos[repo] is None:
                bad.append(f"{alias}: {repo} is not public")
            elif not is_export(repos[repo], variant):
                bad.append(f"{alias}: {repo} has no export folder {variant}")
    print("\n".join(bad + [f"{checked - len(bad)} of {checked} short names lead to an export."]))
    return bool(bad)


if __name__ == "__main__":
    sys.exit(main())
