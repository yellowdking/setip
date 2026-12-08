#!/usr/bin/env python3
"""Unit tests for scripts/sync_ip_data.py dual-upstream GeoIP sync & compiler."""

from __future__ import annotations

import ipaddress
import json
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
import sync_ip_data  # noqa: E402


def _make_synthetic_dataset(ip_blocks_per_prov: int = 24) -> dict[str, list[tuple[int, int]]]:
    """Generate a valid synthetic 36-file dataset meeting all national & province thresholds."""
    prov_spans: dict[str, list[tuple[int, int]]] = {}
    for idx, (code, _, _) in enumerate(sync_ip_data.PROVINCES):
        first_oct = 11 + idx  # 11..44 (avoids 10.0.0.0/8, 100.64/10, 127/8, 172.16/12, 192.168/16)
        spans: list[tuple[int, int]] = []
        # Add disjoint /24 blocks (non-adjacent so they remain >= 20 separate CIDRs)
        for b in range(ip_blocks_per_prov):
            net = ipaddress.IPv4Network(f"{first_oct}.{b * 2}.0.0/17")
            spans.append((int(net.network_address), int(net.broadcast_address)))
        prov_spans[code] = sync_ip_data.sanitize_public_v4_spans(spans)

    # Add extra non-adjacent /16 blocks to reach >= 1500 CIDRs and >= 200M IPs for China
    extra_mainland: list[tuple[int, int]] = []
    # Large contiguous carrier blocks for >= 200M IPs
    for first_oct in range(45, 62):
        net = ipaddress.IPv4Network(f"{first_oct}.0.0.0/8")
        extra_mainland.append((int(net.network_address), int(net.broadcast_address)))
    # Non-adjacent /22 blocks across octets 62..78 to exceed 1500 distinct CIDRs
    for first_oct in range(62, 76):
        for second_oct in range(0, 240, 2):
            net = ipaddress.IPv4Network(f"{first_oct}.{second_oct}.0.0/24")
            extra_mainland.append((int(net.network_address), int(net.broadcast_address)))

    china_spans, cn_spans = sync_ip_data.assemble_national_spans(prov_spans, extra_mainland)
    dataset: dict[str, list[tuple[int, int]]] = {
        "special/china.txt": china_spans,
        "country/CN.txt": cn_spans,
    }
    for code, _, _ in sync_ip_data.PROVINCES:
        dataset[f"cncity/{code}.txt"] = prov_spans[code]
    return dataset


class TestSyncIpData(unittest.TestCase):
    """Tests for dual-upstream GeoIP sync, range math, and anti-poisoning guards."""

    def test_province_table_matches_header_and_engine(self) -> None:
        header_provinces = build.parse_header_provinces(build.read_lf(SRC_DIR / "header.sh"))
        self.assertEqual(sync_ip_data.PROVINCES, header_provinces)
        self.assertEqual(sync_ip_data.PROVINCES, list(engine.PROVINCES))
        self.assertEqual(len(sync_ip_data.MAINLAND_CODES), 31)

    def test_span_math_and_private_carveout(self) -> None:
        # Superblock spanning 126.0.0.0 .. 128.255.255.255 must carve out 127.0.0.0/8
        s = sync_ip_data.parse_ipv4_int("126.0.0.0")
        e = sync_ip_data.parse_ipv4_int("128.255.255.255")
        cidrs = sync_ip_data.spans_to_cidrs([(s, e)])
        self.assertEqual(cidrs, ["126.0.0.0/8", "128.0.0.0/8"])

        # Reject HTML error pages & invalid CIDR masks
        with self.assertRaises(ValueError):
            sync_ip_data.parse_cidr_text_to_spans("<html>502 Bad Gateway</html>\n")
        with self.assertRaises(ValueError):
            sync_ip_data.parse_cidr_text_to_spans("1.2.3.0/0\n")
        with self.assertRaises(ValueError):
            sync_ip_data.parse_cidr_text_to_spans("1.2.3.0/33\n")

        # Accept UTF-8 BOM & inline comments
        spans = sync_ip_data.parse_cidr_text_to_spans("\ufeff116.10.0.0/24 # gx\n116.10.1.0/24\n")
        self.assertEqual(sync_ip_data.spans_to_cidrs(spans), ["116.10.0.0/23"])

    def test_ip2region_v3_and_legacy_v2_parsing(self) -> None:
        sample_lines = [
            "# header comment",
            "1.0.1.0|1.0.3.255|中国|福建省|福州市|中国电信|CN",
            "116.10.0.0|116.10.3.255|中国|0|广西壮族自治区|南宁市|电信",
            "203.80.0.0|203.80.1.255|中国|香港特别行政区|0|电讯盈科|CN",
            "202.175.0.0|202.175.0.255|中国|澳门特别行政区|0|CTM|CN",
            "210.59.0.0|210.59.0.255|中国|台湾省|台北市|中华电信|CN",
            "36.134.82.0|36.134.83.255|中国|0|0|移动|CN",
            "8.8.8.0|8.8.8.255|美国|加利福尼亚|0|Google|US",
        ]
        prov_spans, cn_other = sync_ip_data.parse_ip2region_v4_to_spans(sample_lines)
        self.assertEqual(sync_ip_data.spans_to_cidrs(prov_spans["350000"]), ["1.0.1.0/24", "1.0.2.0/23"])
        self.assertEqual(sync_ip_data.spans_to_cidrs(prov_spans["450000"]), ["116.10.0.0/22"])
        self.assertEqual(sync_ip_data.spans_to_cidrs(prov_spans["810000"]), ["203.80.0.0/23"])
        self.assertEqual(sync_ip_data.spans_to_cidrs(prov_spans["820000"]), ["202.175.0.0/24"])
        self.assertEqual(sync_ip_data.spans_to_cidrs(prov_spans["710000"]), ["210.59.0.0/24"])
        self.assertEqual(sync_ip_data.spans_to_cidrs(cn_other), ["36.134.82.0/23"])

    def test_national_assembly_excludes_pure_hkmotw_from_china_and_includes_in_cn(self) -> None:
        prov_spans = {code: [] for code, _, _ in sync_ip_data.PROVINCES}
        prov_spans["440000"] = sync_ip_data.parse_cidr_text_to_spans("59.36.0.0/16")
        prov_spans["810000"] = sync_ip_data.parse_cidr_text_to_spans("202.96.128.0/17")
        # Simulate overbroad extra superblock 202.96.0.0/16 overlapping HK's 202.96.128.0/17
        extra_mainland = sync_ip_data.parse_cidr_text_to_spans("202.96.0.0/16")

        china_spans, cn_spans = sync_ip_data.assemble_national_spans(prov_spans, extra_mainland)
        china_cidrs = sync_ip_data.spans_to_cidrs(china_spans)
        cn_cidrs = sync_ip_data.spans_to_cidrs(cn_spans)

        self.assertEqual(china_cidrs, ["59.36.0.0/16", "202.96.0.0/17"])
        self.assertEqual(cn_cidrs, ["59.36.0.0/16", "202.96.0.0/16"])

    def test_validation_anti_shrink_and_auto_failover(self) -> None:
        ds = _make_synthetic_dataset()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prev_dir = root / "prev"
            out_dir = root / "out"

            stats = sync_ip_data.validate_dataset(ds)
            sync_ip_data.write_dataset(prev_dir, ds, stats, {"source": "metowolf"})
            self.assertTrue((prev_dir / "manifest.json").is_file())

            # Shrinking Guangdong by > 50% triggers anti-shrink guard
            shrunk = dict(ds)
            shrunk["cncity/440000.txt"] = ds["cncity/440000.txt"][:5]
            shrunk_Small = False
            try:
                # Still >= 20 CIDRs if we slice 20 tiny /24s, so craft 22 /24s (5632 IPs vs >700k IPs)
                tiny_gd = [
                    (
                        int(ipaddress.IPv4Network(f"29.{i * 2}.0.0/24").network_address),
                        int(ipaddress.IPv4Network(f"29.{i * 2}.0.0/24").broadcast_address),
                    )
                    for i in range(22)
                ]
                shrunk["cncity/440000.txt"] = tiny_gd
                sync_ip_data.validate_dataset(shrunk, prev_dir=prev_dir, allow_shrink=False)
            except ValueError as exc:
                shrunk_Small = "Anti-shrink guard" in str(exc)
            self.assertTrue(shrunk_Small)

            # allow_shrink=True permits intentional rebuild
            sync_ip_data.validate_dataset(shrunk, prev_dir=prev_dir, allow_shrink=True)

            # Auto mode seamlessly falls back to ip2region when metowolf raises
            with (
                mock.patch.object(
                    sync_ip_data,
                    "build_from_metowolf",
                    side_effect=RuntimeError("metowolf stale or unreachable"),
                ),
                mock.patch.object(
                    sync_ip_data,
                    "build_from_ip2region",
                    return_value=(ds, {"source": "ip2region+mayaxcn", "primary_url": "mock://ip2region"}),
                ),
            ):
                info, _, changed = sync_ip_data.sync_ip_data(
                    out_dir=out_dir,
                    source="auto",
                    prev_dir=prev_dir,
                )
            self.assertEqual(info["source"], "ip2region+mayaxcn")
            self.assertIn("metowolf stale", info["fallback_reason"])
            self.assertFalse(changed)
            manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["total_files"], 36)


if __name__ == "__main__":
    unittest.main()
