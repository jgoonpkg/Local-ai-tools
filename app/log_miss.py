"""Append one local-model miss to a private log outside every git repo. Records only."""

import argparse
import json
import os
import sys
import time
from pathlib import Path

LOG = Path.home() / ".local" / "share" / "local-ai" / "eval_misses.jsonl"
FIELDS = ("kind", "question", "expected", "actual", "excerpt", "model")


def log_miss(entry: dict, path: Path = LOG) -> None:
    path = path.expanduser().resolve()
    if any((d / ".git").exists() for d in path.parents):
        raise ValueError(f"refusing to write inside a git repository: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    line = json.dumps({**{f: entry.get(f, "") for f in FIELDS}, "ts": time.strftime("%Y-%m-%dT%H:%M:%S%z")})
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as f:
        f.write(line + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for field in FIELDS:
        parser.add_argument(f"--{field}", default="", required=field in ("kind", "question"))
    try:
        log_miss(vars(parser.parse_args()))
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))
