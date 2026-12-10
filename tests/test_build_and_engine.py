#!/usr/bin/env python3
"""Unit tests for scripts/build.py and src/engine.py (v2.1.0)."""

from __future__ import annotations

import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
SRC_DIR = REPO_ROOT / "src"

if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import build  # noqa: E402
import engine  # noqa: E402


def _write_sample_ip_cache(cache_dir: Path) -> None:
    """Populate a minimal IP cache and Cloudflare CIDR fixture directory."""
    cache_dir.mkdir(parents=True, exist_ok=True)
    bj_lines = [f"114.{i}.0.0/24" for i in range(1, 7)]
    gd_lines = [f"59.36.{i}.0.0/24" if False else f"59.36.{i}.0/24" for i in range(1, 7)]
    gx_lines = [
        "116.10.0.0/24",
        "116.10.1.0/24",
        "116.10.2.0/24",
        "116.10.3.0/24",
        "116.20.0.0/24",
        "116.22.0.0/24",
        "116.24.0.0/24",
        "116.26.0.0/24",
        "116.28.0.0/24",
    ]
    (cache_dir / "110000.txt").write_text("\n".join(bj_lines) + "\n", encoding="utf-8", newline="\n")
    (cache_dir / "440000.txt").write_text("\n".join(gd_lines) + "\n", encoding="utf-8", newline="\n")
    (cache_dir / "450000.txt").write_text("\n".join(gx_lines) + "\n", encoding="utf-8", newline="\n")
    china_lines = bj_lines + gd_lines + gx_lines + [f"110.{i}.0.0/24" for i in range(1, 7)]
    cn_lines = china_lines + [f"111.{i}.0.0/24" for i in range(1, 7)]
    (cache_dir / "china.txt").write_text("\n".join(china_lines) + "\n", encoding="utf-8", newline="\n")
    (cache_dir / "cn.txt").write_text("\n".join(cn_lines) + "\n", encoding="utf-8", newline="\n")
    (cache_dir / "cf-ips-v4.txt").write_text(
        "\n".join(
            [
                "173.245.48.0/20",
                "103.21.244.0/22",
                "103.22.200.0/22",
                "103.31.4.0/22",
                "141.101.64.0/18",
            ]
        )
        + "\n",
        encoding="utf-8",
        newline="\n",
    )
    (cache_dir / "cf-ips-v6.txt").write_text(
        "\n".join(
            [
                "2400:cb00::/32",
                "2606:4700::/32",
                "2803:f800::/32",
                "2405:b500::/32",
            ]
        )
        + "\n",
        encoding="utf-8",
        newline="\n",
    )


def _run_engine_with_env(env_updates: dict[str, str]) -> tuple[str, str]:
    """Invoke engine.main() with isolated env vars and capture stdout/stderr."""
    stdout_buf = io.StringIO()
    stderr_buf = io.StringIO()
    allow_keys = {
        "PATH",
        "SYSTEMROOT",
        "PATHEXT",
        "COMSPEC",
        "TEMP",
        "TMP",
        "TMPDIR",
        "HOME",
        "USERPROFILE",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "PYTHONIOENCODING",
        "PYTHONUTF8",
        "SystemDrive",
        "WINDIR",
    }
    base_env = {k: v for k, v in os.environ.items() if k in allow_keys}
    base_env.update(env_updates)
    with mock.patch.dict(os.environ, base_env, clear=True):
        with contextlib.redirect_stdout(stdout_buf), contextlib.redirect_stderr(stderr_buf):
            engine.main()
    return stdout_buf.getvalue(), stderr_buf.getvalue()


class TestBuildScript(unittest.TestCase):
    """Tests for scripts/build.py."""

    def test_build_with_sourcemap_structure_and_encoding(self) -> None:
        built, segments = build.build_with_sourcemap(REPO_ROOT)
        self.assertNotIn(b"\r", built)
        self.assertFalse(built.startswith(b"\xef\xbb\xbf"))
        self.assertNotIn(build.EMBED_MARKER.encode("utf-8"), built)
        self.assertTrue(built.startswith(b"#!/bin/bash\n"))
        ver_match = build.VERSION_RE.search(build.read_lf(SRC_DIR / "header.sh"))
        self.assertIsNotNone(ver_match)
        assert ver_match is not None
        self.assertIn(f'SETIP_VERSION="{ver_match.group(1)}"\n'.encode("utf-8"), built)

        total_lines = built.count(b"\n")
        self.assertGreater(total_lines, 1000)

        src_files = [seg[2] for seg in segments]
        self.assertIn("src/header.sh", src_files)
        self.assertIn("src/fw_forward.sh", src_files)
        self.assertIn("src/engine.py", src_files)
        self.assertIn("src/npm.sh", src_files)
        self.assertIn("src/ui.sh", src_files)
        self.assertIn("src/cli.sh", src_files)

        # Ensure segments are monotonically increasing and non-overlapping
        prev_end = 0
        for out_start, out_end, _, src_start in segments:
            self.assertGreater(out_start, prev_end)
            self.assertGreaterEqual(out_end, out_start)
            self.assertGreaterEqual(src_start, 1)
            prev_end = out_end
        self.assertEqual(prev_end, total_lines)

    def test_verify_unique_bash_functions_rejects_duplicates(self) -> None:
        build.verify_unique_bash_functions(
            [
                ("src/a.sh", "alpha_fn() {\n  echo 1\n}\n"),
                ("src/b.sh", "beta_fn() {\n  echo 2\n}\n"),
            ]
        )
        with self.assertRaises(ValueError) as ctx:
            build.verify_unique_bash_functions(
                [
                    ("src/a.sh", "dup_fn() {\n  echo 1\n}\n"),
                    ("src/b.sh", "dup_fn() {\n  echo 2\n}\n"),
                ]
            )
        self.assertIn("dup_fn", str(ctx.exception))

    def test_verify_province_consistency(self) -> None:
        header_text = build.read_lf(SRC_DIR / "header.sh")
        engine_text = build.read_lf(SRC_DIR / "engine.py")
        build.verify_province_consistency(header_text, engine_text)

        bad_engine = engine_text.replace('("450000", "广西", "gx")', '("450000", "广西", "zz")', 1)
        with self.assertRaises(ValueError):
            build.verify_province_consistency(header_text, bad_engine)

    def test_map_source_mapping_cli_and_resolver(self) -> None:
        built, segments = build.build_with_sourcemap(REPO_ROOT)
        total_lines = built.count(b"\n")

        # Line 1 -> src/header.sh:1
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = build.main(["--map", "1"])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip(), "setip.sh:1 -> src/header.sh:1")

        # Embedded engine.py segment
        eng_seg = next(seg for seg in segments if seg[2] == "src/engine.py")
        mapped_eng = build.resolve_source_line(eng_seg[0], total_lines, segments)
        self.assertEqual(mapped_eng, f"setip.sh:{eng_seg[0]} -> src/engine.py:1")

        # cli.sh segment
        cli_seg = next(seg for seg in segments if seg[2] == "src/cli.sh")
        mapped_cli = build.resolve_source_line(cli_seg[0], total_lines, segments)
        self.assertEqual(mapped_cli, f"setip.sh:{cli_seg[0]} -> src/cli.sh:{cli_seg[3]}")

        # Separator blank line between header.sh and fw_forward.sh
        sep_line = segments[0][1] + 1
        mapped_sep = build.resolve_source_line(sep_line, total_lines, segments)
        self.assertIn("<module separator blank line", mapped_sep)

        # Out-of-range line fails cleanly
        err_buf = io.StringIO()
        with contextlib.redirect_stderr(err_buf):
            bad_rc = build.main(["--map", str(total_lines + 100)])
        self.assertEqual(bad_rc, 1)

    def test_embed_engine_marker_mismatch(self) -> None:
        with self.assertRaises(ValueError):
            build.embed_engine_with_info("echo hello\n", "print(1)\n")
        with self.assertRaises(ValueError):
            build.embed_engine_with_info(
                f"echo 1\n{build.EMBED_MARKER}\necho 2\n",
                "print(1)\n",
            )
        with self.assertRaises(ValueError):
            build.embed_engine_with_info(
                f"cat <<'PY'\n{build.EMBED_MARKER}\nPY\ncat <<'PY'\n{build.EMBED_MARKER}\nPY\n",
                "print(1)\n",
            )
        with self.assertRaises(ValueError):
            build.embed_engine_with_info(
                f"cat <<'PY'\n{build.EMBED_MARKER}\nPY\n",
                "PY\n",
            )

    def test_build_check_map_conflict_and_cr_rejection(self) -> None:
        err_buf = io.StringIO()
        with contextlib.redirect_stderr(err_buf):
            with self.assertRaises(SystemExit) as ctx:
                build.main(["--check", "--map", "1"])
        self.assertEqual(ctx.exception.code, 2)

        with tempfile.TemporaryDirectory() as tmp:
            src_dir = Path(tmp) / "src"
            src_dir.mkdir(parents=True, exist_ok=True)
            (src_dir / "header.sh").write_bytes(b"#!/bin/bash\r\necho ok\r\n")
            with self.assertRaises(ValueError) as cr_ctx:
                build.verify_src_hygiene(src_dir)
            self.assertIn("CR byte", str(cr_ctx.exception))

            (src_dir / "header.sh").write_bytes(b"\xef\xbb\xbf#!/bin/bash\n")
            with self.assertRaises(ValueError) as bom_ctx:
                build.verify_src_hygiene(src_dir)
            self.assertIn("BOM", str(bom_ctx.exception))


class TestEngineV140(unittest.TestCase):
    """Tests for src/engine.py v2.0.0 capabilities."""

    def setUp(self) -> None:
        engine._FILE_NETS_CACHE.clear()
        engine._FILE_INTERVALS_CACHE.clear()
        engine._FILE_WARNED_KEYS.clear()
        engine._COLLAPSED_CACHE.clear()

    def test_on_off_rules_and_conflict_skipping(self) -> None:
        # FW & NPM on/off coexistence
        fw_entries, npm_entries = engine.parse_rules_entries(
            "\n".join(
                [
                    "gx|55822|on",
                    "gd|55822|off",
                    "gx|grp1|on",
                    "gd|grp1|off",
                ]
            )
        )
        self.assertEqual(len(fw_entries), 1)
        self.assertEqual(fw_entries[0][1], ["55822"])
        self.assertEqual(fw_entries[0][2], ["gx"])
        self.assertEqual(len(npm_entries), 1)
        self.assertEqual(npm_entries[0], ("grp1", ["gx"]))

        # Active duplicate still fails
        with self.assertRaises(SystemExit):
            engine.parse_rules_entries("gx|55822|on\ngd|55822")

        # Invalid state / field count fails
        with self.assertRaises(SystemExit):
            engine.parse_rules_entries("gx|55822|paused")
        with self.assertRaises(SystemExit):
            engine.parse_rules_entries("gx|55822|on|extra")

        # PF primary on + backup off coexistence
        pf_rules, pf_dns = engine.parse_and_resolve_pf_rules(
            "\n".join(
                [
                    "8096|198.51.100.10|8096|tcp|primary|on",
                    "8096|198.51.100.20|8096|tcp|backup|off",
                    "8097|198.51.100.30|8097|udp",
                ]
            ),
            {},
            {},
            detected_ssh_ports={"22"},
            force=False,
        )
        self.assertEqual(pf_dns, {})
        self.assertEqual(len(pf_rules), 2)
        self.assertEqual(pf_rules[0]["name"], "primary")
        self.assertEqual(pf_rules[1]["lport"], "8097")

        # Off rule on SSH port does not trigger SSH block
        pf_ssh_off, _ = engine.parse_and_resolve_pf_rules(
            "22|198.51.100.10|22|tcp|ssh_bak|off",
            {},
            {},
            detected_ssh_ports={"22"},
            force=False,
        )
        self.assertEqual(pf_ssh_off, [])

        with self.assertRaises(SystemExit):
            engine.parse_and_resolve_pf_rules(
                "8096|198.51.100.10|8096|tcp|bad|disabled",
                {},
                {},
            )

    def test_ipv6_extra_allow_generate_test_ip_and_ssh(self) -> None:
        extra_v4, extra_v6 = engine.parse_extra_allow_v4_v6("1.2.3.4, 2001:db8::1, 240e::/32")
        self.assertEqual([str(n) for n in extra_v4], ["1.2.3.4/32"])
        self.assertEqual([str(n) for n in extra_v6], ["2001:db8::1/128", "240e::/32"])

        for bad_val in ("::/0", "::/1", "::/64", "::/128", "::", "ff02::1", "2001:db8::/129", "0.0.0.0/0"):
            with self.subTest(bad_val=bad_val):
                with self.assertRaises(SystemExit):
                    engine.parse_extra_allow_v4_v6(bad_val)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)
            gen_npm = root / "gen_npm"
            out_nft = root / "fw-rules.nft"
            out_meta = root / "meta.json"

            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "SRC_DIR": str(cache),
                    "GEN_NPM": str(gen_npm),
                    "OUT_NFT": str(out_nft),
                    "OUT_META": str(out_meta),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "yes",
                    "NPM_ALL_PROVINCES": "no",
                    "ENABLE_PF": "no",
                    "IPV6_MODE": "drop",
                    "LOCAL_ALLOW": "yes",
                    "EXTRA_ALLOW": "2001:db8::1,240e::/32",
                    "RULES_STR": "gx|55822\ngx|custom_grp",
                    "SSH_CONNECTION": "2001:db8::1 40000 ::1 55822",
                    "DETECTED_SSH_PORTS": "55822",
                }
            )

            nft_txt = out_nft.read_text(encoding="utf-8")
            self.assertIn("set extra6", nft_txt)
            self.assertIn("type ipv6_addr", nft_txt)
            self.assertIn("2001:db8::1/128", nft_txt)
            self.assertIn("240e::/32", nft_txt)
            self.assertIn("ip6 saddr @extra6 counter accept", nft_txt)
            self.assertLess(
                nft_txt.index("ip6 saddr @extra6 counter accept"),
                nft_txt.index("meta nfproto ipv6 tcp dport 55822 counter drop"),
            )

            npm_txt = (gen_npm / "custom_grp.conf").read_text(encoding="utf-8")
            self.assertIn("allow 2001:db8::1/128;", npm_txt)
            self.assertIn("allow 240e::/32;", npm_txt)
            self.assertTrue(npm_txt.strip().endswith("deny all;"))

            meta = json.loads(out_meta.read_text(encoding="utf-8"))
            self.assertTrue(meta["ssh_port_covered"])
            self.assertEqual(meta["ssh_risk"], "none")

            # Unset SSH_CONNECTION with DETECTED_SSH_PORTS still detects SSH coverage
            out_meta_nossh = root / "meta_nossh.json"
            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "SRC_DIR": str(cache),
                    "GEN_NPM": str(gen_npm),
                    "OUT_NFT": str(out_nft),
                    "OUT_META": str(out_meta_nossh),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "no",
                    "ENABLE_PF": "no",
                    "RULES_STR": "gx|55822",
                    "DETECTED_SSH_PORTS": "55822",
                }
            )
            meta_nossh = json.loads(out_meta_nossh.read_text(encoding="utf-8"))
            self.assertTrue(meta_nossh["ssh_port_covered"])
            self.assertTrue(meta_nossh["ssh_client_unknown"])
            self.assertTrue(meta_nossh["ssh_policy_hash"])

            # Unlisted IPv6 SSH client triggers ipv6_drop risk
            out_meta_bad = root / "meta_bad.json"
            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "SRC_DIR": str(cache),
                    "GEN_NPM": str(gen_npm),
                    "OUT_NFT": str(out_nft),
                    "OUT_META": str(out_meta_bad),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "no",
                    "ENABLE_PF": "no",
                    "IPV6_MODE": "drop",
                    "EXTRA_ALLOW": "2001:db8::1",
                    "RULES_STR": "gx|55822",
                    "SSH_CONNECTION": "2001:db8::99 40000 ::1 55822",
                }
            )
            meta_bad = json.loads(out_meta_bad.read_text(encoding="utf-8"))
            self.assertEqual(meta_bad["ssh_risk"], "ipv6_drop")

            # test_ip IPv6 allow vs drop
            out_allow, _ = _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "test_ip",
                    "SRC_DIR": str(cache),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "yes",
                    "NPM_ALL_PROVINCES": "no",
                    "IPV6_MODE": "drop",
                    "EXTRA_ALLOW": "2001:db8::1,240e::/32",
                    "RULES_STR": "gx|55822",
                    "TEST_IP": "2001:db8::1",
                    "TEST_PORT": "55822",
                }
            )
            self.assertIn("ALLOW", out_allow)

            out_drop, _ = _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "test_ip",
                    "SRC_DIR": str(cache),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "no",
                    "IPV6_MODE": "drop",
                    "EXTRA_ALLOW": "2001:db8::1",
                    "RULES_STR": "gx|55822",
                    "TEST_IP": "2001:db8::2",
                    "TEST_PORT": "55822",
                }
            )
            self.assertIn("DROP", out_drop)

    def test_pf_port_ranges_and_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_pf = root / "pf-rules.nft"
            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "PF_ONLY": "1",
                    "ENABLE_PF": "yes",
                    "OUT_PF_NFT": str(out_pf),
                    "PF_RULES_STR": "\n".join(
                        [
                            "50000-50010|198.51.100.10|same|both|range_same",
                            "51000-51002|198.51.100.20|52000-52002|tcp|range_offset",
                            "53000-53005|198.51.100.30|8080|tcp|range_m2o",
                        ]
                    ),
                }
            )
            pf_txt = out_pf.read_text(encoding="utf-8")

            # 1:1 range MUST emit dnat to <ip> WITHOUT :port
            self.assertIn(
                "fib daddr type local tcp dport 50000-50010 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.10\n",
                pf_txt,
            )
            self.assertIn(
                "fib daddr type local udp dport 50000-50010 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.10\n",
                pf_txt,
            )
            self.assertNotIn("198.51.100.10:50000", pf_txt)
            self.assertIn(
                "ct mark & 0xffff0000 == 0x5e710000 ip daddr 198.51.100.10 tcp dport 50000-50010 counter masquerade",
                pf_txt,
            )

            # Offset range emits dport map
            self.assertIn("dnat ip addr . port to tcp dport map", pf_txt)
            self.assertIn("51000 : 198.51.100.20 . 52000", pf_txt)
            self.assertIn("51002 : 198.51.100.20 . 52002", pf_txt)
            self.assertIn(
                "ct mark & 0xffff0000 == 0x5e710000 ip daddr 198.51.100.20 tcp dport 52000-52002 counter masquerade",
                pf_txt,
            )

            # Many-to-one range emits :8080
            self.assertIn("counter dnat to 198.51.100.30:8080", pf_txt)
            self.assertIn(
                "ct mark & 0xffff0000 == 0x5e710000 ip daddr 198.51.100.30 tcp dport 8080 counter masquerade",
                pf_txt,
            )

        # Reject >256 offset range
        with self.assertRaises(SystemExit):
            engine.parse_and_resolve_pf_rules(
                "50000-50300|198.51.100.10|51000-51300|tcp|too_big",
                {},
                {},
            )

        # Reject overlapping PF ranges on same proto
        with self.assertRaises(SystemExit):
            engine.parse_and_resolve_pf_rules(
                "50000-50010|198.51.100.10|same|tcp|r1\n50005-50015|198.51.100.20|same|tcp|r2",
                {},
                {},
            )

        # Reject asymmetric width or >65535
        with self.assertRaises(SystemExit):
            engine.parse_and_resolve_pf_rules(
                "50000-50010|198.51.100.10|51000-51005|tcp|asym",
                {},
                {},
            )
        with self.assertRaises(SystemExit):
            engine.parse_and_resolve_pf_rules(
                "65530-65540|198.51.100.10|same|tcp|overflow",
                {},
                {},
            )

    def test_fw_port_ranges_and_overlap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)
            out_nft = root / "fw-rules.nft"

            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "SRC_DIR": str(cache),
                    "OUT_NFT": str(out_nft),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "no",
                    "ENABLE_PF": "no",
                    "RULES_STR": "gx|50000-50010,8096",
                }
            )
            nft_txt = out_nft.read_text(encoding="utf-8")
            self.assertIn("tcp dport { 50000-50010, 8096 } ip saddr != @fw_1 counter drop", nft_txt)

            # test_ip matches port inside range
            out_test, _ = _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "test_ip",
                    "SRC_DIR": str(cache),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "no",
                    "RULES_STR": "gx|50000-50010",
                    "TEST_IP": "8.8.8.8",
                    "TEST_PORT": "50005",
                }
            )
            self.assertIn("DROP", out_test)

        # Overlapping FW port ranges rejected
        with self.assertRaises(SystemExit):
            engine.parse_rules_entries("gx|50000-50010\ngd|50005-50020")

    def test_validate_dataset_mode_and_size_line_caps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)

            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "validate_dataset",
                    "SRC_DIR": str(cache),
                    "REQ_FILES": "china.txt cn.txt 450000.txt",
                }
            )

            # Enforce byte cap (SETIP_MAX_IPLIST_BYTES)
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt",
                        "SETIP_MAX_IPLIST_BYTES": "10",
                    }
                )

            # Enforce line cap (SETIP_MAX_IPLIST_LINES)
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt",
                        "SETIP_MAX_IPLIST_LINES": "3",
                    }
                )

    def test_meta_tsv_14_columns_pf_dns_diff_and_stale_udp(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache_json = root / "pf-dns.json"
            cache_json.write_text('{"emby.example.com": "203.0.113.10"}\n', encoding="utf-8")
            out_tsv = root / "meta.tsv"
            out_pf = root / "pf-rules.nft"

            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "PF_ONLY": "1",
                    "ENABLE_PF": "yes",
                    "OUT_PF_NFT": str(out_pf),
                    "OUT_META_TSV": str(out_tsv),
                    "PF_DNS_CACHE_FILE": str(cache_json),
                    "PF_RULES_STR": "8096|emby.example.com|8096|both|emby",
                    "SETIP_NO_ROOT_CHECK": "1",
                    "SETIP_MOCK_DNS_MAP": '{"emby.example.com":"203.0.113.20"}',
                }
            )
            cols = out_tsv.read_text(encoding="utf-8").rstrip("\n").split("\t")
            self.assertEqual(len(cols), 14)
            self.assertIn("emby.example.com:203.0.113.10->203.0.113.20", cols[12])
            self.assertIn("8096|203.0.113.10", cols[13])

    def test_doctor_probe_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache_json = root / "pf-dns.json"
            cache_json.write_text('{"emby.example.com": "203.0.113.10"}\n', encoding="utf-8")
            with mock.patch.object(
                engine,
                "_getaddrinfo_ipv4_timeout",
                side_effect=OSError("NXDOMAIN"),
            ):
                stdout, _ = _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "doctor_probe",
                        "PF_DNS_CACHE_FILE": str(cache_json),
                        "PF_RULES_STR": "\n".join(
                            [
                                "8096|emby.example.com|8096|tcp|emby",
                                "8443|198.51.100.20|8443|both|media",
                                "9000|198.51.100.30|9000|udp|udp_only",
                                "9001|missing.invalid|9001|tcp|bad_dns",
                            ]
                        ),
                        "SETIP_NO_ROOT_CHECK": "1",
                        "SETIP_MOCK_DNS_MAP": '{"emby.example.com":"203.0.113.20"}',
                        "SETIP_MOCK_TCP_PROBE": "203.0.113.20:8096=28,198.51.100.20:8443=timeout",
                    }
                )
            rows = [line.split("\t") for line in stdout.strip().splitlines() if line.strip()]
            self.assertEqual(len(rows), 4)
            for row in rows:
                self.assertEqual(len(row), 9)
            self.assertEqual(rows[0][0], "8096")
            self.assertEqual(rows[0][3], "203.0.113.20")
            self.assertIn("203.0.113.10", rows[0][6])
            self.assertEqual(rows[0][7], "ok")
            self.assertEqual(rows[0][8], "28")

            self.assertEqual(rows[1][0], "8443")
            self.assertEqual(rows[1][7], "timeout")

            self.assertEqual(rows[2][0], "9000")
            self.assertEqual(rows[2][7], "udp_skip")

            self.assertEqual(rows[3][0], "9001")
            self.assertEqual(rows[3][7], "dns_fail")

    def test_non_utf8_cache_file_tolerance(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)
            raw_bytes = b"\xff\xfe# bad bytes\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n"
            (cache / "450000.txt").write_bytes(raw_bytes)
            nets = engine.load_file_nets(cache / "450000.txt", warn_invalid=False)
            self.assertEqual(sum(n.num_addresses for n in nets), 5 * 256)

            out_test, _ = _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "test_ip",
                    "SRC_DIR": str(cache),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "no",
                    "RULES_STR": "gx|55822",
                    "TEST_IP": "116.10.0.1",
                    "TEST_PORT": "55822",
                }
            )
            self.assertIn("ALLOW", out_test)

            out_lookup, _ = _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "lookup_ip_province",
                    "SRC_DIR": str(cache),
                    "TEST_IP": "116.10.0.1",
                }
            )
            self.assertEqual(out_lookup.strip(), "广西(gx)")

    def test_timeout_validation_nan_inf_huge(self) -> None:
        for bad_t in ("nan", "inf", "-inf", "1e20", "-5", "abc"):
            with self.subTest(bad_t=bad_t):
                with mock.patch.dict(os.environ, {"PF_DNS_TIMEOUT": bad_t}, clear=True):
                    val = engine._get_pf_dns_timeout()
                    self.assertEqual(val, 5.0)
                stdout, _ = _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "probe_dns",
                        "PROBE_HOST": "198.51.100.10",
                        "PROBE_TIMEOUT": bad_t,
                    }
                )
                self.assertEqual(stdout.strip(), "OK|198.51.100.10|1")
                stdout_doc, _ = _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "doctor_probe",
                        "PF_RULES_STR": "9000|198.51.100.30|9000|udp|udp_only",
                        "SETIP_DOCTOR_TIMEOUT": bad_t,
                    }
                )
                self.assertIn("udp_skip", stdout_doc)

    def test_doctor_probe_malformed_refused_off_and_cached_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache_json = root / "pf-dns.json"
            cache_json.write_text('{"stale.invalid": "203.0.113.77"}\n', encoding="utf-8")
            with mock.patch.object(
                engine,
                "_getaddrinfo_ipv4_timeout",
                side_effect=OSError("NXDOMAIN"),
            ):
                stdout, _ = _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "doctor_probe",
                        "PF_DNS_CACHE_FILE": str(cache_json),
                        "PF_RULES_STR": "\n".join(
                            [
                                "bad_row_missing_fields",
                                "8096|198.51.100.10|8096|tcp|refused_srv",
                                "8097|198.51.100.20|8097|tcp|off_srv|off",
                                "9001|stale.invalid|9001|tcp|cached_fail",
                            ]
                        ),
                        "SETIP_NO_ROOT_CHECK": "1",
                        "SETIP_MOCK_TCP_PROBE": "198.51.100.10:8096=refused",
                    }
                )
            rows = [line.split("\t") for line in stdout.strip().splitlines() if line.strip()]
            self.assertEqual(len(rows), 3)
            for row in rows:
                self.assertEqual(len(row), 9)
            self.assertEqual(rows[0][7], "invalid")
            self.assertEqual(rows[1][0], "8096")
            self.assertEqual(rows[1][7], "refused")
            self.assertEqual(rows[2][0], "9001")
            self.assertEqual(rows[2][6], "203.0.113.77->fail")
            self.assertEqual(rows[2][7], "dns_fail")

    def test_gen_npm_empty_aborts_when_npm_enabled(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "generate",
                        "SRC_DIR": str(cache),
                        "GEN_NPM": "",
                        "ENABLE_FW": "no",
                        "ENABLE_NPM": "yes",
                        "NPM_ALL_PROVINCES": "no",
                        "ENABLE_PF": "no",
                    }
                )

    def test_resolve_pf_host_cache_fallback_and_sticky_multi_ip(self) -> None:
        with mock.patch.object(engine, "_getaddrinfo_ipv4_timeout", side_effect=OSError("dns down")):
            err_buf = io.StringIO()
            with contextlib.redirect_stderr(err_buf):
                ip, is_dom, norm = engine.resolve_pf_host(
                    "Emby.Example.COM.",
                    {},
                    {"emby.example.com": "203.0.113.55"},
                )
            self.assertEqual(ip, "203.0.113.55")
            self.assertTrue(is_dom)
            self.assertEqual(norm, "emby.example.com")
            self.assertIn("回退使用缓存 IP: 203.0.113.55", err_buf.getvalue())

            with self.assertRaises(SystemExit):
                engine.resolve_pf_host("missing.example.com", {}, {})

        with mock.patch.object(
            engine,
            "_getaddrinfo_ipv4_timeout",
            return_value={"203.0.113.10", "203.0.113.20"},
        ):
            chosen, _, _ = engine.resolve_pf_host(
                "emby.example.com",
                {},
                {"emby.example.com": "203.0.113.20"},
            )
            self.assertEqual(chosen, "203.0.113.20")

    def test_few_cidrs_and_bad_cf_v6_aborts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            _write_sample_ip_cache(cache)
            (cache / "450000.txt").write_text("116.10.0.0/24\n116.10.1.0/24\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                engine.load_and_collapse(cache, ["gx"])

    def test_off_rules_in_generate_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)
            gen_npm = root / "gen_npm"
            out_nft = root / "fw-rules.nft"
            out_pf = root / "pf-rules.nft"
            out_meta = root / "meta.json"

            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "generate",
                    "SRC_DIR": str(cache),
                    "GEN_NPM": str(gen_npm),
                    "OUT_NFT": str(out_nft),
                    "OUT_PF_NFT": str(out_pf),
                    "OUT_META": str(out_meta),
                    "ENABLE_FW": "yes",
                    "ENABLE_NPM": "yes",
                    "NPM_ALL_PROVINCES": "no",
                    "ENABLE_PF": "yes",
                    "RULES_STR": "gx|55822|off\ngd|off_grp|off",
                    "PF_RULES_STR": "8096|198.51.100.10|8096|tcp|off_pf|off",
                }
            )
            meta = json.loads(out_meta.read_text(encoding="utf-8"))
            self.assertEqual(meta["fw_rule_count"], 0)
            self.assertEqual(meta["npm_rule_count"], 0)
            self.assertEqual(meta["pf_rule_count"], 0)
            self.assertFalse(out_nft.exists())
            self.assertFalse(out_pf.exists())
            self.assertFalse((gen_npm / "off_grp.conf").exists())
            self.assertTrue((gen_npm / "china.conf").exists())

    def test_validate_connmark_pair_mismatch(self) -> None:
        engine.validate_connmark_pair("0x5e710000", "0xffff0000")
        with self.assertRaises(SystemExit):
            engine.validate_connmark_pair("0x5e710001", "0xffff0000")

    def test_run_lookup_ip_province_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            _write_sample_ip_cache(cache)
            cases = [
                ("192.168.1.1", "内网"),
                ("224.0.0.1", "特殊/保留地址"),
                ("240e::1", "IPv6"),
                ("116.10.0.1", "广西(gx)"),
                ("110.1.0.1", "中国大陆"),
                ("111.1.0.1", "中国含港澳台"),
                ("8.8.8.8", "海外"),
            ]
            for ip_val, expected in cases:
                with self.subTest(ip_val=ip_val):
                    out, _ = _run_engine_with_env(
                        {
                            "SETIP_ENGINE_MODE": "lookup_ip_province",
                            "SRC_DIR": str(cache),
                            "TEST_IP": ip_val,
                        }
                    )
                    self.assertEqual(out.strip(), expected)

    def test_geoip_poisoning_private_supernet_subset_and_reserved_probe(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"

            # 1) Reject private, supernet (< /8), and foreign DNS canary (8.8.8.0/24) in GeoIP files
            bad_payloads = [
                # 6 lines including 8.8.8.0/24 foreign DNS poison
                "8.8.8.0/24\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n",
                # Private RFC1918
                "10.0.0.0/8\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n",
                # Oversized supernet /4
                "112.0.0.0/4\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n",
            ]
            for payload in bad_payloads:
                _write_sample_ip_cache(cache)
                (cache / "450000.txt").write_text(payload, encoding="utf-8", newline="\n")
                engine._FILE_NETS_CACHE.clear()
                engine._FILE_INTERVALS_CACHE.clear()
                engine._COLLAPSED_CACHE.clear()
                with self.assertRaises(SystemExit):
                    engine.load_and_collapse(cache, ["gx"])
                with self.assertRaises(SystemExit):
                    _run_engine_with_env(
                        {
                            "SETIP_ENGINE_MODE": "test_ip",
                            "SRC_DIR": str(cache),
                            "ENABLE_FW": "yes",
                            "ENABLE_NPM": "no",
                            "RULES_STR": "gx|55822",
                            "TEST_IP": "8.8.8.8",
                            "TEST_PORT": "55822",
                        }
                    )

            # 2) Reject subset invariant violation (province contains public CIDR absent from china.txt / cn.txt)
            _write_sample_ip_cache(cache)
            (cache / "450000.txt").write_text(
                "91.198.174.0/24\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n",
                encoding="utf-8",
                newline="\n",
            )
            engine._FILE_NETS_CACHE.clear()
            engine._FILE_INTERVALS_CACHE.clear()
            engine._COLLAPSED_CACHE.clear()
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "test_ip",
                        "SRC_DIR": str(cache),
                        "ENABLE_FW": "yes",
                        "ENABLE_NPM": "no",
                        "RULES_STR": "gx|55822",
                        "TEST_IP": "91.198.174.192",
                        "TEST_PORT": "55822",
                    }
                )

            # 3) Unmocked RFC 5737 documentation target in doctor_probe returns 'reserved' without socket connect
            with mock.patch("socket.create_connection", side_effect=AssertionError("must not connect to TEST-NET")):
                stdout, _ = _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "doctor_probe",
                        "PF_RULES_STR": "8096|198.51.100.10|8096|tcp|doc_target",
                    }
                )
            cols = stdout.strip().split("\t")
            self.assertEqual(cols[7], "reserved")
            self.assertEqual(cols[8], "-")

    def test_v250_manifest_ed25519_disjoint_anti_expansion_iana_and_rfc6761(self) -> None:
        import base64
        import hashlib

        def _clamp(seed: bytes) -> tuple[int, bytes]:
            h = hashlib.sha512(seed).digest()
            a = int.from_bytes(h[:32], "little")
            a &= (1 << 254) - 8
            a |= 1 << 254
            return a, h[32:]

        def _pub_from_seed(seed: bytes) -> bytes:
            a, _ = _clamp(seed)
            return engine._ed_point_compress(engine._ed_point_mul(a, engine._ED_B))

        def _sign(seed: bytes, msg: bytes) -> bytes:
            a, prefix = _clamp(seed)
            pub_b = engine._ed_point_compress(engine._ed_point_mul(a, engine._ED_B))
            r = int.from_bytes(hashlib.sha512(prefix + msg).digest(), "little") % engine._ED_L
            r_enc = engine._ed_point_compress(engine._ed_point_mul(r, engine._ED_B))
            k = int.from_bytes(hashlib.sha512(r_enc + pub_b + msg).digest(), "little") % engine._ED_L
            s = (r + k * a) % engine._ED_L
            return r_enc + s.to_bytes(32, "little")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            _write_sample_ip_cache(cache)

            # 1) Signed manifest.json + SHA-256 + disjoint_provinces passes
            seed = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
            pub = _pub_from_seed(seed)
            files_meta = {}
            for p_txt in sorted(cache.glob("*.txt")):
                rel_key = engine._local_name_to_manifest_rel(p_txt.name)
                if not rel_key:
                    continue
                b = p_txt.read_bytes()
                files_meta[rel_key] = {
                    "bytes": len(b),
                    "sha256": hashlib.sha256(b).hexdigest(),
                }
            import datetime as _dt
            now_dt = _dt.datetime.now(_dt.timezone.utc)
            now_iso = now_dt.strftime("%Y-%m-%dT%H:%M:%SZ")
            older_iso = (now_dt - _dt.timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
            newer_iso = (now_dt + _dt.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
            mf_bytes = (
                json.dumps(
                    {
                        "schema_version": 2,
                        "generated_at": now_iso,
                        "disjoint_provinces": True,
                        "files": files_meta,
                    },
                    sort_keys=True,
                )
                + "\n"
            ).encode("utf-8")
            mf_path = cache / "manifest.json"
            sig_path = cache / "manifest.json.sig"
            mf_path.write_bytes(mf_bytes)
            sig_raw = _sign(seed, mf_bytes)
            sig_path.write_text(base64.b64encode(sig_raw).decode("ascii") + "\n", encoding="ascii")

            _run_engine_with_env(
                {
                    "SETIP_ENGINE_MODE": "validate_dataset",
                    "SRC_DIR": str(cache),
                    "REQ_FILES": "china.txt cn.txt 450000.txt 440000.txt",
                    "MANIFEST_FILE": str(mf_path),
                    "MANIFEST_SIG_FILE": str(sig_path),
                    "DATA_PUBKEY": pub.hex(),
                    "REQUIRE_DATA_SIG": "1",
                }
            )

            # 2) Tampered signature fails
            bad_sig = bytearray(sig_raw)
            bad_sig[0] ^= 0x01
            bad_sig_path = cache / "bad.sig"
            bad_sig_path.write_text(base64.b64encode(bytes(bad_sig)).decode("ascii") + "\n", encoding="ascii")
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt",
                        "MANIFEST_FILE": str(mf_path),
                        "MANIFEST_SIG_FILE": str(bad_sig_path),
                        "DATA_PUBKEY": pub.hex(),
                        "REQUIRE_DATA_SIG": "1",
                    }
                )

            # 3) Tampered file SHA-256 fails
            (cache / "450000.txt").write_text(
                (cache / "450000.txt").read_text(encoding="utf-8") + "# tampered\n",
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt",
                        "MANIFEST_FILE": str(mf_path),
                        "MANIFEST_SIG_FILE": str(sig_path),
                        "DATA_PUBKEY": pub.hex(),
                    }
                )

            # 4) Disjoint province overlap fails when REQUIRE_DISJOINT_PROVINCES=1
            _write_sample_ip_cache(cache)
            (cache / "440000.txt").write_text(
                (cache / "440000.txt").read_text(encoding="utf-8") + "116.10.0.0/24\n",
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt 440000.txt",
                        "REQUIRE_DISJOINT_PROVINCES": "1",
                    }
                )

            # 5) IANA AS112/AMT special blocks rejected
            for bad_cidr in ("192.31.196.0/24", "192.52.193.0/24", "192.175.48.0/24"):
                _write_sample_ip_cache(cache)
                (cache / "450000.txt").write_text(
                    f"{bad_cidr}\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n",
                    encoding="utf-8",
                )
                with self.assertRaises(SystemExit):
                    _run_engine_with_env(
                        {
                            "SETIP_ENGINE_MODE": "validate_dataset",
                            "SRC_DIR": str(cache),
                            "REQ_FILES": "450000.txt",
                        }
                    )

            # 6) Anti-expansion guard rejects >60% IP surge vs prev cache
            prev_c = root / "prev_cache"
            new_c = root / "new_cache"
            prev_c.mkdir()
            new_c.mkdir()
            base_lines = [f"116.10.{i}.0/24" for i in range(20)]  # 5120 IPs
            surge_lines = base_lines + [f"116.11.{i}.0/24" for i in range(25)]  # +125%
            (prev_c / "450000.txt").write_text("\n".join(base_lines) + "\n", encoding="utf-8")
            (new_c / "450000.txt").write_text("\n".join(surge_lines) + "\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(new_c),
                        "REQ_FILES": "450000.txt",
                        "PREV_CACHE_DIR": str(prev_c),
                    }
                )

            # 7) RFC 6761 .invalid fails hermetically without touching socket.getaddrinfo
            with mock.patch("socket.getaddrinfo", side_effect=AssertionError("must not query DNS for .invalid")):
                with self.assertRaises(OSError):
                    engine._getaddrinfo_ipv4_timeout("emby.fallback.invalid", 2.0)

            # 8) SETIP_MOCK_DNS_MAP ignored when SETIP_NO_ROOT_CHECK != 1
            with mock.patch.dict(os.environ, {"SETIP_MOCK_DNS_MAP": '{"a.example":"203.0.113.1"}'}, clear=True):
                self.assertEqual(engine.load_mock_dns_map(), {})

            # 9) Manifest missing entry, type confusion, and generated_at rollback all fail cleanly with SystemExit
            _write_sample_ip_cache(cache)
            missing_mf = cache / "missing.json"
            missing_mf.write_text(
                json.dumps({"schema_version": 2, "generated_at": now_iso, "files": {"special/china.txt": files_meta["special/china.txt"]}}),
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt",
                        "MANIFEST_FILE": str(missing_mf),
                    }
                )

            badtype_mf = cache / "badtype.json"
            badtype_mf.write_text(
                json.dumps({"schema_version": 2, "generated_at": now_iso, "files": {"special/china.txt": ["not-a-dict"]}}),
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt",
                        "MANIFEST_FILE": str(badtype_mf),
                    }
                )

            # Rollback protection: new generated_at earlier than prev_cache manifest.json is rejected
            prev_mf_dir = root / "prev_mf_cache"
            prev_mf_dir.mkdir()
            (prev_mf_dir / "manifest.json").write_text(
                json.dumps({"schema_version": 2, "generated_at": newer_iso, "files": {}}),
                encoding="utf-8",
            )
            older_mf = cache / "older.json"
            older_mf.write_text(
                json.dumps({"schema_version": 2, "generated_at": older_iso, "files": files_meta}),
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt 440000.txt",
                        "MANIFEST_FILE": str(older_mf),
                        "PREV_CACHE_DIR": str(prev_mf_dir),
                    }
                )

            # 10) Corrupted PREV_MANIFEST_TS fails closed (must not skip anti-rollback)
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt 440000.txt",
                        "MANIFEST_FILE": str(mf_path),
                        "MANIFEST_SIG_FILE": str(sig_path),
                        "DATA_PUBKEY": pub.hex(),
                        "REQUIRE_DATA_SIG": "1",
                        "PREV_MANIFEST_TS": "not-a-valid-timestamp",
                    }
                )

            # 11) Deleting manifest.json from an existing strict-mode cache dir fails closed (must not bypass baseline)
            deleted_mf_cache = root / "deleted_mf_cache"
            _write_sample_ip_cache(deleted_mf_cache)
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(cache),
                        "REQ_FILES": "china.txt cn.txt 450000.txt 440000.txt",
                        "MANIFEST_FILE": str(mf_path),
                        "MANIFEST_SIG_FILE": str(sig_path),
                        "DATA_PUBKEY": pub.hex(),
                        "REQUIRE_DATA_SIG": "1",
                        "PREV_CACHE_DIR": str(deleted_mf_cache),
                    }
                )

            # 12) Client-side anti-shrink guard rejects >50% province IP drop vs prev cache
            shrink_prev = root / "shrink_prev"
            shrink_new = root / "shrink_new"
            shrink_prev.mkdir()
            shrink_new.mkdir()
            (shrink_prev / "450000.txt").write_text(
                "\n".join(f"116.10.{i}.0/24" for i in range(40)) + "\n", encoding="utf-8"
            )
            (shrink_new / "450000.txt").write_text(
                "\n".join(f"116.10.{i}.0/24" for i in range(6)) + "\n", encoding="utf-8"
            )
            with self.assertRaises(SystemExit):
                _run_engine_with_env(
                    {
                        "SETIP_ENGINE_MODE": "validate_dataset",
                        "SRC_DIR": str(shrink_new),
                        "REQ_FILES": "450000.txt",
                        "PREV_CACHE_DIR": str(shrink_prev),
                    }
                )


if __name__ == "__main__":
    unittest.main()
