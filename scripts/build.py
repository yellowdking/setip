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
HEREDOC_DELIM = "PY"
EXPECTED_PROVINCE_COUNT = 34
TOP_FUNC_RE = re.compile(
    r"^[ \t]*([A-Za-z_][A-Za-z0-9_]*)[ \t]*\([ \t]*\)[ \t]*(?:\{|[ \t]*$)"
)
TOP_FUNC_KW_RE = re.compile(
    r"^[ \t]*function[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*(?:\([ \t]*\))?[ \t]*(?:\{|[ \t]*$)"
)
TOP_BRACE_RE = re.compile(r"^[ \t]*\{[ \t]*$")
VERSION_RE = re.compile(r'(?m)^SETIP_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"[ \t]*$')


def read_lf(path: Path) -> str:
    """Read a UTF-8 file (rejecting BOM) and normalize line endings to Unix LF."""
    if not path.is_file():
        raise FileNotFoundError(f"Missing required source file: {path}")
    raw = path.read_bytes()
    text = raw.decode("utf-8")
    if "\ufeff" in text:
        raise ValueError(f"UTF-8 BOM (U+FEFF) detected in source file: {path}")
    return text.replace("\r\n", "\n").replace("\r", "\n")


def strip_shebang_with_offset(text: str) -> tuple[str, int]:
    """Strip a leading #! shebang (and immediately following blank lines), returning (stripped,start_line)."""
    lines = text.splitlines(keepends=True)
    skipped = 0
    if lines and lines[0].startswith("#!"):
        lines = lines[1:]
        skipped += 1
        while lines and lines[0] == "\n":
            lines = lines[1:]
            skipped += 1
    return "".join(lines), skipped + 1


def strip_shebang(text: str) -> str:
    """Strip a leading #!/bin/bash (or any #!) shebang line if present."""
    stripped, _ = strip_shebang_with_offset(text)
    return stripped


def verify_header_metadata(header_text: str) -> None:
    """Ensure src/header.sh begins with #!/bin/bash and defines a valid SETIP_VERSION."""
    if not header_text.startswith("#!/bin/bash\n"):
        raise ValueError("src/header.sh must start with '#!/bin/bash'")
    if not VERSION_RE.search(header_text):
        raise ValueError(
            'Valid SETIP_VERSION="X.Y.Z" assignment not found in src/header.sh'
        )


def verify_unique_bash_functions(modules: list[tuple[str, str]]) -> None:
    """Ensure top-level Bash function definitions do not silently collide across src/*.sh.

    Covers `name() {`, `function name() {`, `function name {`, indented definitions, and
    `{` on the following line — all legal and equivalent in Bash.
    """
    seen: dict[str, tuple[str, int]] = {}
    for rel_name, text in modules:
        lines = text.splitlines()
        for idx, line in enumerate(lines, start=1):
            match = TOP_FUNC_RE.match(line) or TOP_FUNC_KW_RE.match(line)
            if not match:
                continue
            # 行内没有 `{` 时，要求下一行（可能缩进）以 `{` 开头，避免把普通单词行误判为函数定义
            if "{" not in line:
                if idx >= len(lines) or not TOP_BRACE_RE.match(lines[idx]):
                    continue
            fn_name = match.group(1)
            if fn_name in seen:
                prev_file, prev_line = seen[fn_name]
                raise ValueError(
                    f"Duplicate top-level Bash function '{fn_name}' in "
                    f"{rel_name}:{idx} (already defined in {prev_file}:{prev_line})"
                )
            seen[fn_name] = (rel_name, idx)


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


def embed_engine_with_info(fw_text: str, engine_text: str) -> tuple[str, int, int]:
    """Replace # @@EMBED_ENGINE_PY@@ with src/engine.py and return (embedded_text, marker_idx_0based, engine_line_count)."""
    for lineno, raw_line in enumerate(engine_text.splitlines(), start=1):
        if raw_line == HEREDOC_DELIM:
            raise ValueError(
                f"src/engine.py:{lineno} contains standalone heredoc delimiter '{HEREDOC_DELIM}'"
            )

    engine_body = engine_text.rstrip("\n") + "\n"
    engine_line_count = engine_body.count("\n")
    out_lines: list[str] = []
    found = 0
    marker_idx = -1
    fw_lines = fw_text.splitlines(keepends=True)
    heredoc_open_re = re.compile(rf"<<-?\s*'{re.escape(HEREDOC_DELIM)}'[ \t]*$")
    for idx, line in enumerate(fw_lines):
        if line.strip() == EMBED_MARKER:
            if (
                idx == 0
                or not heredoc_open_re.search(fw_lines[idx - 1].rstrip("\n"))
                or idx + 1 >= len(fw_lines)
                or fw_lines[idx + 1].rstrip("\n") != HEREDOC_DELIM
            ):
                raise ValueError(
                    f"Marker line '{EMBED_MARKER}' in src/fw_forward.sh must be "
                    f"immediately surrounded by <<'{HEREDOC_DELIM}' and '{HEREDOC_DELIM}'"
                )
            found += 1
            marker_idx = idx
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
    return "".join(out_lines), marker_idx, engine_line_count


def embed_engine(fw_text: str, engine_text: str) -> str:
    """Replace the exact # @@EMBED_ENGINE_PY@@ marker line with src/engine.py."""
    embedded, _, _ = embed_engine_with_info(fw_text, engine_text)
    return embedded


def build_with_sourcemap(
    repo_root: Path,
) -> tuple[bytes, list[tuple[int, int, str, int]]]:
    """Build setip.sh bytes and a 1-based line mapping table [(out_start, out_end, src_file, src_start), ...]."""
    src_dir = repo_root / "src"
    raw_header = read_lf(src_dir / "header.sh")
    raw_fw = read_lf(src_dir / "fw_forward.sh")
    raw_npm = read_lf(src_dir / "npm.sh")
    raw_ui = read_lf(src_dir / "ui.sh")
    raw_cli = read_lf(src_dir / "cli.sh")
    engine_text = read_lf(src_dir / "engine.py")

    verify_header_metadata(raw_header)
    verify_unique_bash_functions(
        [
            ("src/header.sh", raw_header),
            ("src/fw_forward.sh", raw_fw),
            ("src/npm.sh", raw_npm),
            ("src/ui.sh", raw_ui),
            ("src/cli.sh", raw_cli),
        ]
    )
    verify_province_consistency(raw_header, engine_text)

    fw_text, fw_start = strip_shebang_with_offset(raw_fw)
    npm_text, npm_start = strip_shebang_with_offset(raw_npm)
    ui_text, ui_start = strip_shebang_with_offset(raw_ui)
    cli_text, cli_start = strip_shebang_with_offset(raw_cli)

    fw_embedded, marker_idx, engine_lines = embed_engine_with_info(fw_text, engine_text)

    header_clean = raw_header.rstrip("\n")
    fw_clean = fw_embedded.rstrip("\n")
    npm_clean = npm_text.rstrip("\n")
    ui_clean = ui_text.rstrip("\n")
    cli_clean = cli_text.rstrip("\n")

    if not engine_text.strip():
        raise ValueError("Empty module block: src/engine.py")
    for rel_name, block in (
        ("src/header.sh", header_clean),
        ("src/fw_forward.sh", fw_clean),
        ("src/npm.sh", npm_clean),
        ("src/ui.sh", ui_clean),
        ("src/cli.sh", cli_clean),
    ):
        if not block.strip():
            raise ValueError(f"Empty module block: {rel_name}")

    parts = [header_clean, fw_clean, npm_clean, ui_clean, cli_clean]
    assembled = "\n\n".join(parts) + "\n"
    if "\r" in assembled:
        raise ValueError("CR byte detected in assembled output")
    if EMBED_MARKER in assembled:
        raise ValueError(f"Unexpanded marker '{EMBED_MARKER}' detected in assembled output")

    segments: list[tuple[int, int, str, int]] = []
    cur_line = 1

    def _count_lines(block: str) -> int:
        return block.count("\n") + 1 if block else 0

    h_cnt = _count_lines(header_clean)
    segments.append((cur_line, cur_line + h_cnt - 1, "src/header.sh", 1))
    cur_line += h_cnt + 1  # +1 for blank separator line

    fw_total_cnt = _count_lines(fw_clean)
    if marker_idx > 0:
        segments.append(
            (cur_line, cur_line + marker_idx - 1, "src/fw_forward.sh", fw_start)
        )
    eng_out_start = cur_line + marker_idx
    eng_out_end = eng_out_start + engine_lines - 1
    segments.append((eng_out_start, eng_out_end, "src/engine.py", 1))
    fw_after_cnt = fw_total_cnt - marker_idx - engine_lines
    if fw_after_cnt > 0:
        after_out_start = eng_out_end + 1
        segments.append(
            (
                after_out_start,
                after_out_start + fw_after_cnt - 1,
                "src/fw_forward.sh",
                fw_start + marker_idx + 1,
            )
        )
    cur_line += fw_total_cnt + 1

    for rel_name, block, src_offset in (
        ("src/npm.sh", npm_clean, npm_start),
        ("src/ui.sh", ui_clean, ui_start),
        ("src/cli.sh", cli_clean, cli_start),
    ):
        cnt = _count_lines(block)
        segments.append((cur_line, cur_line + cnt - 1, rel_name, src_offset))
        cur_line += cnt + 1

    return assembled.encode("utf-8"), segments


def assemble(repo_root: Path) -> bytes:
    """Build the full setip.sh content as UTF-8 bytes with strict LF endings."""
    built, _ = build_with_sourcemap(repo_root)
    return built


def resolve_source_line(
    target_line: int,
    total_lines: int,
    segments: list[tuple[int, int, str, int]],
) -> str:
    """Map a 1-based setip.sh line number back to src/<file>:<line>."""
    if target_line < 1 or target_line > total_lines:
        raise ValueError(
            f"Line {target_line} out of range (assembled setip.sh has 1..{total_lines} lines)"
        )
    for idx, (out_start, out_end, src_file, src_start) in enumerate(segments):
        if out_start <= target_line <= out_end:
            src_line = src_start + (target_line - out_start)
            return f"setip.sh:{target_line} -> {src_file}:{src_line}"
        if idx + 1 < len(segments):
            next_start, _, next_file, _ = segments[idx + 1]
            if out_end < target_line < next_start:
                return (
                    f"setip.sh:{target_line} -> <module separator blank line between "
                    f"{src_file} and {next_file}>"
                )
    raise ValueError(f"Unable to map setip.sh line {target_line}")


def write_executable_atomic(out_path: Path, content: bytes) -> None:
    """Atomically write bytes to out_path with 0755 permissions."""
    tmp_path = out_path.with_name(f".{out_path.name}.tmp.{os.getpid()}")
    try:
        tmp_path.write_bytes(content)
        try:
            os.chmod(
                tmp_path,
                stat.S_IRWXU
                | stat.S_IRGRP
                | stat.S_IXGRP
                | stat.S_IROTH
                | stat.S_IXOTH,
            )
        except OSError:
            pass
        os.replace(tmp_path, out_path)
    except BaseException:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def verify_src_hygiene(src_dir: Path) -> None:
    """Ensure every file in src/ uses pure LF line endings and has no UTF-8 BOM."""
    if not src_dir.is_dir():
        raise FileNotFoundError(f"Missing required source directory: {src_dir}")
    for path in sorted(src_dir.iterdir()):
        if not path.is_file():
            continue
        raw = path.read_bytes()
        if raw.startswith(b"\xef\xbb\xbf") or b"\xef\xbb\xbf" in raw:
            raise ValueError(f"UTF-8 BOM detected in source file: {path}")
        if b"\r" in raw:
            raise ValueError(f"CR byte (\\r) detected in source file: {path}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Build, verify, or map lines for setip.sh from modular src/ files."
    )
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument(
        "--check",
        action="store_true",
        help="Verify that existing setip.sh matches freshly assembled output.",
    )
    mode_group.add_argument(
        "--map",
        type=int,
        metavar="LINE",
        help="Map a 1-based setip.sh line number back to exact src/<file>:<line>.",
    )
    args = parser.parse_args(argv)

    repo_root = Path(__file__).resolve().parent.parent
    out_path = repo_root / "setip.sh"

    if args.check:
        try:
            verify_src_hygiene(repo_root / "src")
        except (FileNotFoundError, ValueError) as exc:
            sys.stderr.write(f"Error: {exc}\n")
            return 1

    try:
        built, segments = build_with_sourcemap(repo_root)
    except (FileNotFoundError, ValueError) as exc:
        sys.stderr.write(f"Error: {exc}\n")
        return 1

    line_count = built.count(b"\n")

    if args.map is not None:
        try:
            mapped = resolve_source_line(args.map, line_count, segments)
        except ValueError as exc:
            sys.stderr.write(f"Error: {exc}\n")
            return 1
        print(mapped)
        return 0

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

    write_executable_atomic(out_path, built)
    print(f"Built {out_path.name}: {line_count} lines, {len(built)} bytes (LF, 0755).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
