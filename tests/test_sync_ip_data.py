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

    def test_auto_mode_fuses_metowolf_and_ip2region_cellular_blocks(self) -> None:
        mw_ds = _make_synthetic_dataset()
        i2_ds = _make_synthetic_dataset()
        # Simulate China Mobile Guangdong 5G cellular block 223.104.79.0/24 missing in metowolf 440000.txt
        # (present only in metowolf china.txt) while properly attributed to Guangdong in ip2region:
        gd_cell_net = ipaddress.IPv4Network("223.104.79.0/24")
        gd_cell_span = (int(gd_cell_net.network_address), int(gd_cell_net.broadcast_address))
        i2_ds["cncity/440000.txt"] = sync_ip_data.sanitize_public_v4_spans(
            i2_ds["cncity/440000.txt"] + [gd_cell_span]
        )

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "fused_out"
            with (
                mock.patch.object(
                    sync_ip_data,
                    "build_from_metowolf",
                    return_value=(
                        mw_ds,
                        {"source": "metowolf", "primary_url": "mock://metowolf", "freshness": "fresh"},
                    ),
                ),
                mock.patch.object(
                    sync_ip_data,
                    "build_from_ip2region",
                    return_value=(
                        i2_ds,
                        {
                            "source": "ip2region+mayaxcn",
                            "primary_url": "mock://ip2region",
                            "apnic_enrichment": "mock://mayaxcn",
                        },
                    ),
                ),
            ):
                info, _, changed = sync_ip_data.sync_ip_data(out_dir=out_dir, source="auto")

            self.assertTrue(changed)
            self.assertEqual(info["source"], "metowolf+ip2region+mayaxcn")
            gd_text = (out_dir / "cncity" / "440000.txt").read_text(encoding="utf-8")
            self.assertIn("223.104.79.0/24", gd_text)

            # Verify engine custom group gx_gd allows Guangdong 5G client 223.104.79.7
            flat_cache = root / "flat_cache"
            flat_cache.mkdir()
            for code, _, _ in sync_ip_data.PROVINCES:
                (flat_cache / f"{code}.txt").write_bytes((out_dir / "cncity" / f"{code}.txt").read_bytes())
            (flat_cache / "china.txt").write_bytes((out_dir / "special" / "china.txt").read_bytes())
            (flat_cache / "cn.txt").write_bytes((out_dir / "country" / "CN.txt").read_bytes())

            gx_gd_nets = engine.load_and_collapse(flat_cache, ["gx", "gd"])
            client_ip = ipaddress.IPv4Address("223.104.79.7")
            self.assertTrue(any(client_ip in net for net in gx_gd_nets))

            # Verify graceful degradation to metowolf when ip2region fails
            deg_dir = root / "degraded_out"
            with (
                mock.patch.object(
                    sync_ip_data,
                    "build_from_metowolf",
                    return_value=(
                        mw_ds,
                        {"source": "metowolf", "primary_url": "mock://metowolf", "freshness": "fresh"},
                    ),
                ),
                mock.patch.object(
                    sync_ip_data,
                    "build_from_ip2region",
                    side_effect=RuntimeError("ip2region mirror timeout"),
                ),
            ):
                deg_info, _, _ = sync_ip_data.sync_ip_data(out_dir=deg_dir, source="auto")
            self.assertEqual(deg_info["source"], "metowolf")
            self.assertIn("ip2region mirror timeout", deg_info["degraded_reason"])

            # Once a fused hybrid baseline exists, degrading to metowolf-only must fail closed unless allow_shrink=True
            with (
                mock.patch.object(
                    sync_ip_data,
                    "build_from_metowolf",
                    return_value=(mw_ds, {"source": "metowolf", "primary_url": "mock://mw", "freshness": "fresh"}),
                ),
                mock.patch.object(
                    sync_ip_data,
                    "build_from_ip2region",
                    side_effect=RuntimeError("ip2region mirror timeout"),
                ),
            ):
                with self.assertRaises(RuntimeError):
                    sync_ip_data.sync_ip_data(out_dir=Path(tmp) / "deg_blocked", source="auto", prev_dir=out_dir)
                allowed_info, _, _ = sync_ip_data.sync_ip_data(
                    out_dir=Path(tmp) / "deg_allowed",
                    source="auto",
                    prev_dir=out_dir,
                    allow_shrink=True,
                )
                self.assertEqual(allowed_info["source"], "metowolf")

    def test_fuse_datasets_eliminates_cross_province_overlap_and_hk_leak(self) -> None:
        mw_ds = _make_synthetic_dataset()
        i2_ds = _make_synthetic_dataset()

        # 1) Conflict A: Tencent HK block 43.142.0.0/16 mis-tagged to Shanghai(310000) in metowolf,
        #    accurately tagged to Hong Kong(810000) in ip2region -> must be ONLY in 810000 & CN.txt, NEVER in 310000 or china.txt!
        hk_net = ipaddress.IPv4Network("43.142.0.0/16")
        hk_span = (int(hk_net.network_address), int(hk_net.broadcast_address))
        mw_ds["cncity/310000.txt"] = sync_ip_data.sanitize_public_v4_spans(mw_ds["cncity/310000.txt"] + [hk_span])
        mw_ds["special/china.txt"] = sync_ip_data.sanitize_public_v4_spans(mw_ds["special/china.txt"] + [hk_span])
        i2_ds["cncity/810000.txt"] = sync_ip_data.sanitize_public_v4_spans(i2_ds["cncity/810000.txt"] + [hk_span])

        # 2) Conflict B: Guangdong Telecom 14.197.0.0/17 mis-tagged to Beijing(110000) in metowolf,
        #    accurately tagged to Guangdong(440000) in ip2region -> must be ONLY in 440000, NOT 110000!
        gd_net = ipaddress.IPv4Network("14.197.0.0/17")
        gd_span = (int(gd_net.network_address), int(gd_net.broadcast_address))
        mw_ds["cncity/110000.txt"] = sync_ip_data.sanitize_public_v4_spans(mw_ds["cncity/110000.txt"] + [gd_span])
        i2_ds["cncity/440000.txt"] = sync_ip_data.sanitize_public_v4_spans(i2_ds["cncity/440000.txt"] + [gd_span])

        # 3) Gap-fill C: Guangxi block 171.36.0.0/16 present in metowolf(450000) but unattributed in ip2region -> must gap-fill into 450000!
        gx_net = ipaddress.IPv4Network("171.36.0.0/16")
        gx_span = (int(gx_net.network_address), int(gx_net.broadcast_address))
        mw_ds["cncity/450000.txt"] = sync_ip_data.sanitize_public_v4_spans(mw_ds["cncity/450000.txt"] + [gx_span])

        fused = sync_ip_data.fuse_datasets(mw_ds, i2_ds)

        def has_ip(spans: list[tuple[int, int]], ip_s: str) -> bool:
            v = int(ipaddress.IPv4Address(ip_s))
            return any(a <= v <= b for a, b in spans)

        self.assertTrue(has_ip(fused["cncity/810000.txt"], "43.142.1.1"))
        self.assertFalse(has_ip(fused["cncity/310000.txt"], "43.142.1.1"))
        self.assertFalse(has_ip(fused["special/china.txt"], "43.142.1.1"))
        self.assertTrue(has_ip(fused["country/CN.txt"], "43.142.1.1"))

        self.assertTrue(has_ip(fused["cncity/440000.txt"], "14.197.1.1"))
        self.assertFalse(has_ip(fused["cncity/110000.txt"], "14.197.1.1"))

        self.assertTrue(has_ip(fused["cncity/450000.txt"], "171.36.7.190"))

        # Assert strictly zero cross-province overlap across all 34 provinces
        codes = [c for c, _, _ in sync_ip_data.PROVINCES]
        for idx, c1 in enumerate(codes):
            s1 = fused[f"cncity/{c1}.txt"]
            for c2 in codes[idx + 1 :]:
                s2 = fused[f"cncity/{c2}.txt"]
                # If disjoint, subtracting s2 from s1 leaves IP count unchanged
                self.assertEqual(
                    sync_ip_data.count_span_ips(sync_ip_data.subtract_spans(s1, s2)),
                    sync_ip_data.count_span_ips(s1),
                    f"Overlap detected between {c1} and {c2}",
                )

    def test_download_security_bounds_and_ip2region_bad_line_budget(self) -> None:
        import io as _io
        import urllib.error as _urlerr
        import urllib.request as _urlreq

        # 1) Reject plain http:// URLs directly
        with self.assertRaises(ValueError):
            sync_ip_data.fetch_text("http://insecure.example.com/CN.txt")

        # 2) Reject https -> http downgrade redirect
        handler = sync_ip_data.HTTPSOnlyRedirectHandler()
        req = _urlreq.Request("https://secure.example.com/CN.txt")
        with self.assertRaises(_urlerr.URLError):
            handler.redirect_request(req, None, 302, "Found", {}, "http://downgrade.example.com/CN.txt")

        # 3) Reject oversized response exceeding max_bytes cap
        fake_stream = _io.BytesIO(b"1.1.1.0/24\n" * 200)
        with self.assertRaises(ValueError):
            sync_ip_data._read_bounded(fake_stream, max_bytes=512, label="mock://oversized")

        # 4) ip2region tolerates minor corrupt lines within budget, but fails when budget exceeded
        ok_lines = [
            "116.10.0.0|116.10.3.255|中国|广西壮族自治区|南宁市|电信|CN",
            "corrupt_single_bad_line",
            "999.1.1.1|1.1.1.1|中国|广东省|深圳市|电信|CN",
        ]
        prov_spans, _ = sync_ip_data.parse_ip2region_v4_to_spans(ok_lines, max_bad_lines=2)
        self.assertEqual(sync_ip_data.spans_to_cidrs(prov_spans["450000"]), ["116.10.0.0/22"])

        with self.assertRaises(ValueError):
            sync_ip_data.parse_ip2region_v4_to_spans(ok_lines, max_bad_lines=1)

        # 5) Strict freshness check fails closed when API errors
        with mock.patch.object(sync_ip_data, "_open_https_url", side_effect=OSError("API down")):
            ok_strict, _ = sync_ip_data.check_metowolf_freshness(30, strict=True)
            ok_lenient, _ = sync_ip_data.check_metowolf_freshness(30, strict=False)
        self.assertFalse(ok_strict)
        self.assertTrue(ok_lenient)

        # 6) Forged future commit timestamp (> 24h in future) must be rejected
        import contextlib, io, json as _json
        future_iso = (sync_ip_data.dt.datetime.now(sync_ip_data.dt.timezone.utc) + sync_ip_data.dt.timedelta(days=5)).isoformat()
        fake_resp = io.BytesIO(_json.dumps([{"commit": {"committer": {"date": future_iso}}}]).encode("utf-8"))
        with mock.patch.object(sync_ip_data, "_open_https_url", return_value=contextlib.nullcontext(fake_resp)):
            ok_future, msg_future = sync_ip_data.check_metowolf_freshness(30)
        self.assertFalse(ok_future)
        self.assertIn("future", msg_future)

    def test_validate_dataset_rejects_bogon_canary_and_subset_violations(self) -> None:
        # 1) Foreign DNS canary 8.8.8.0/24 injected into Guangxi must fail validate_dataset
        ds_canary = _make_synthetic_dataset()
        c_net = ipaddress.IPv4Network("8.8.8.0/24")
        ds_canary["cncity/450000.txt"] = ds_canary["cncity/450000.txt"] + [
            (int(c_net.network_address), int(c_net.broadcast_address))
        ]
        with self.assertRaises(ValueError):
            sync_ip_data.validate_dataset(ds_canary)

        # 2) Private / TEST-NET bogon injected into dataset must fail validate_dataset
        ds_bogon = _make_synthetic_dataset()
        b_net = ipaddress.IPv4Network("198.51.100.0/24")
        ds_bogon["cncity/440000.txt"] = ds_bogon["cncity/440000.txt"] + [
            (int(b_net.network_address), int(b_net.broadcast_address))
        ]
        with self.assertRaises(ValueError):
            sync_ip_data.validate_dataset(ds_bogon)

        # 3) Mainland province containing span outside special/china.txt must fail validate_dataset
        ds_subset = _make_synthetic_dataset()
        rogue_net = ipaddress.IPv4Network("91.198.174.0/24")
        rogue_span = (int(rogue_net.network_address), int(rogue_net.broadcast_address))
        ds_subset["cncity/450000.txt"] = ds_subset["cncity/450000.txt"] + [rogue_span]
        ds_subset["country/CN.txt"] = sync_ip_data.merge_spans(ds_subset["country/CN.txt"] + [rogue_span])
        with self.assertRaises(ValueError):
            sync_ip_data.validate_dataset(ds_subset)


if __name__ == "__main__":
    unittest.main()
