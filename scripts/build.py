#!/usr/bin/env python3
"""Assemble modular src/ files into a single self-contained setip.sh."""

from __future__ import annotations

import argparse
import ast
import os
import re
import stat
import sys
from pathlib import Path

EMBED_MARKER = "# @@EMBED_ENGINE_PY@@"
EXPECTED_PROVINCE_COUNT = 34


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


def parse_header_provinces(header_text: str) -> list[tuple[str, str, str]]:
    """Parse PROVINCE_LIST from src/header.sh into [(code, name, short), ...]."""
    match = re.search(
        r"(?m)^[ \t]*PROVINCE_LIST=\(\s*\n(.*?)\n[ \t]*\)",
        header_text,
        re.DOTALL,
    )
    if not match:
        raise ValueError("PROVINCE_LIST array not found in src/header.sh")

    provinces: list[tuple[str, str, str]] = []
    for raw_line in match.group(1).splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        item_match = re.fullmatch(r'["\']([^"\']+)["\']', line)
        if not item_match:
            raise ValueError(
                f"Malformed PROVINCE_LIST entry in src/header.sh: {line!r}"
            )
        parts = item_match.group(1).split("|")
        if len(parts) != 4:
            raise ValueError(
                f"Invalid PROVINCE_LIST entry in src/header.sh "
                f"(expected 4 '|'-separated fields): {item_match.group(1)!r}"
            )
        num, code, name, short = parts
        expected_num = str(len(provinces) + 1)
        if num != expected_num:
            raise ValueError(
                f"PROVINCE_LIST sequence mismatch in src/header.sh at entry {expected_num}: "
                f"got index {num!r} for {item_match.group(1)!r}"
            )
        provinces.append((code, name, short))

    return provinces


def parse_engine_provinces(engine_text: str) -> list[tuple[str, str, str]]:
    """Parse PROVINCES from src/engine.py into [(code, name, short), ...]."""
    try:
        tree = ast.parse(engine_text, filename="src/engine.py")
    except SyntaxError as exc:
        raise ValueError(f"Failed to parse src/engine.py: {exc}") from exc

    value_node = None
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id == "PROVINCES":
                    value_node = node.value
                    break
        elif isinstance(node, ast.AnnAssign):
            if isinstance(node.target, ast.Name) and node.target.id == "PROVINCES":
                value_node = node.value
        if value_node is not None:
            break

    if value_node is None:
        raise ValueError("PROVINCES constant not found in src/engine.py")

    try:
        raw_value = ast.literal_eval(value_node)
    except (ValueError, SyntaxError) as exc:
        raise ValueError(
            f"PROVINCES in src/engine.py is not a literal list/tuple: {exc}"
        ) from exc

    if not isinstance(raw_value, (list, tuple)):
        raise ValueError("PROVINCES in src/engine.py must be a list or tuple")

    provinces: list[tuple[str, str, str]] = []
    for idx, item in enumerate(raw_value, start=1):
        if (
            not isinstance(item, (tuple, list))
            or len(item) != 3
            or not all(isinstance(field, str) for field in item)
        ):
            raise ValueError(
                f"Invalid PROVINCES entry #{idx} in src/engine.py "
                f"(expected 3-tuple of str): {item!r}"
            )
        provinces.append((item[0], item[1], item[2]))

    return provinces


def verify_province_consistency(header_text: str, engine_text: str) -> None:
    """Assert that src/header.sh PROVINCE_LIST and src/engine.py PROVINCES match exactly."""
    header_provinces = parse_header_provinces(header_text)
    engine_provinces = parse_engine_provinces(engine_text)

    if len(header_provinces) != EXPECTED_PROVINCE_COUNT:
        raise ValueError(
            f"src/header.sh PROVINCE_LIST has {len(header_provinces)} entries "
            f"(expected {EXPECTED_PROVINCE_COUNT})"
        )
    if len(engine_provinces) != EXPECTED_PROVINCE_COUNT:
        raise ValueError(
            f"src/engine.py PROVINCES has {len(engine_provinces)} entries "
            f"(expected {EXPECTED_PROVINCE_COUNT})"
        )
    if header_provinces != engine_provinces:
        diffs: list[str] = []
        for idx, (h_item, e_item) in enumerate(
            zip(header_provinces, engine_provinces), start=1
        ):
            if h_item != e_item:
                diffs.append(
                    f"#{idx}: header.sh={h_item!r} != engine.py={e_item!r}"
                )
        raise ValueError(
            "Province table mismatch between src/header.sh and src/engine.py: "
            + "; ".join(diffs)
        )
    for field_idx, field_name in enumerate(("code", "name", "short")):
        values = [item[field_idx] for item in header_provinces]
        if len(set(values)) != EXPECTED_PROVINCE_COUNT:
            raise ValueError(
                f"Duplicate province {field_name} detected in PROVINCE_LIST/PROVINCES"
            )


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
    npm_text = strip_shebang(read_lf(src_dir / "npm.sh"))
    ui_text = strip_shebang(read_lf(src_dir / "ui.sh"))
    cli_text = strip_shebang(read_lf(src_dir / "cli.sh"))
    engine_text = read_lf(src_dir / "engine.py")

    verify_province_consistency(header_text, engine_text)
    fw_embedded = embed_engine(fw_text, engine_text)

    parts = [
        header_text.rstrip("\n"),
        fw_embedded.rstrip("\n"),
        npm_text.rstrip("\n"),
        ui_text.rstrip("\n"),
        cli_text.rstrip("\n"),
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
