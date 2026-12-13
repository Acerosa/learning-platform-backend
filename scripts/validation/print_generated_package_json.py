#!/usr/bin/env python3
"""Print a generated curriculum package as one base64 line (stdout).

Used by pgTAP `\\copy FROM PROGRAM` so CI can load repo packages that seed
does not publish (Gateway L2E). Base64 avoids CSV/COPY quoting of JSON.
Finds the repo root by walking from cwd or this script.
"""

from __future__ import annotations

import base64
import json
import sys
from pathlib import Path


def repo_root() -> Path:
    starts = [Path.cwd().resolve(), Path(__file__).resolve().parent]
    seen: set[Path] = set()
    for start in starts:
        for candidate in [start, *start.parents]:
            if candidate in seen:
                continue
            seen.add(candidate)
            if (candidate / "supabase" / "config.toml").is_file():
                return candidate
    raise SystemExit("could not find supabase/config.toml from cwd or script path")


def main() -> None:
    name = sys.argv[1] if len(sys.argv) > 1 else "l2e-week-12-0.3.42.package.json"
    path = repo_root() / "supabase" / "data" / "generated" / name
    if not path.is_file():
        raise SystemExit(f"missing generated package: {path}")
    package = json.loads(path.read_text())
    compact = json.dumps(package, separators=(",", ":")).encode("utf-8")
    sys.stdout.write(base64.b64encode(compact).decode("ascii"))


if __name__ == "__main__":
    main()
