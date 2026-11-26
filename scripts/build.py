#!/usr/bin/env python3
"""Assemble modular src/ files into a single self-contained setip.sh."""

from __future__ import annotations

import argparse
import os
import stat
import sys
from pathlib import Path

EMBED_MARKER = "# @@EMBED_ENGINE_PY@@"


def read_lf(path: Path) -> str:
    """Read a UTF-8 file and normalize line endings to Unix LF."""
    if not path.is_file():
        raise FileNotFoundError(f"Missing required source file: {path}")
    raw = path.read_bytes()
    text = raw.decode("utf-8")
    return text.replace("\r\n", "\n").replace("\r", "\n")


def strip_shebang(text: str) -> str:
    """Strip a leading #!/bin/bash (or any #!) shebang line if present."""
    lines = text.splitlines(keepends=True)
    if lines and lines[0].startswith("#!"):
        lines = lines[1:]
        while lines and lines[0] == "\n":
            lines = lines[1:]
    return "".join(lines)


def embed_engine(fw_text: str, engine_text: str) -> str:
    """Replace the exact # @@EMBED_ENGINE_PY@@ marker line with src/engine.py."""
    engine_body = engine_text.rstrip("\n") + "\n"
    out_lines: list[str] = []
    found = 0
    for line in fw_text.splitlines(keepends=True):
        if line.strip() == EMBED_MARKER:
            found += 1
            out_lines.append(engine_body)
        else:
            out_lines.append(line)
    if found == 0:
        raise ValueError(
            f"Marker line '{EMBED_MARKER}' not found in src/fw_forward.sh"
        )
    if found > 1:
        raise ValueError(
            f"Marker line '{EMBED_MARKER}' appeared {found} times in src/fw_forward.sh (expected 1)"
        )
    return "".join(out_lines)


def assemble(repo_root: Path) -> bytes:
    """Build the full setip.sh content as UTF-8 bytes with strict LF endings."""
    src_dir = repo_root / "src"
    header_text = read_lf(src_dir / "header.sh")
    fw_text = strip_shebang(read_lf(src_dir / "fw_forward.sh"))
    npm_ui_text = strip_shebang(read_lf(src_dir / "npm_ui.sh"))
    engine_text = read_lf(src_dir / "engine.py")

    fw_embedded = embed_engine(fw_text, engine_text)

    parts = [
        header_text.rstrip("\n"),
        fw_embedded.rstrip("\n"),
        npm_ui_text.rstrip("\n"),
    ]
    assembled = "\n\n".join(parts) + "\n"
    if "\r" in assembled:
        raise ValueError("CR byte detected in assembled output")
    return assembled.encode("utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Build or verify setip.sh from modular src/ files."
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify that existing setip.sh matches freshly assembled output.",
    )
    args = parser.parse_args(argv)

    repo_root = Path(__file__).resolve().parent.parent
    out_path = repo_root / "setip.sh"

    try:
        built = assemble(repo_root)
    except (FileNotFoundError, ValueError) as exc:
        sys.stderr.write(f"Error: {exc}\n")
        return 1

    if args.check:
        if not out_path.is_file():
            sys.stderr.write(
                f"Out of sync: {out_path} does not exist. Run: python3 scripts/build.py\n"
            )
            return 1
        existing = out_path.read_bytes()
        if existing != built:
            sys.stderr.write(
                f"Out of sync: {out_path} differs from src/. Run: python3 scripts/build.py\n"
            )
            return 1
        print(f"OK: {out_path.name} is up to date ({len(built)} bytes).")
        return 0

    out_path.write_bytes(built)
    try:
        os.chmod(
            out_path,
            stat.S_IRWXU
            | stat.S_IRGRP
            | stat.S_IXGRP
            | stat.S_IROTH
            | stat.S_IXOTH,
        )
    except OSError:
        pass

    line_count = built.count(b"\n")
    print(f"Built {out_path.name}: {line_count} lines, {len(built)} bytes (LF, 0755).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
