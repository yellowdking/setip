#!/usr/bin/env python3
"""Sync and compile setip GeoIP CIDR datasets with multi-upstream fusion & failover.

Default auto/hybrid pipeline fuses both independent upstreams on every sync:
  - Upstream A: metowolf/iplist (OpenIPDB + IPinfo + BGP), checked for freshness & integrity.
  - Upstream B: lionsoul2014/ip2region (ip2region_v4.txt, 34 provincial divisions including
    mobile/cellular carrier allocations omitted by OpenIPDB) + mayaxcn/china-ip-list (APNIC).

If either upstream is temporarily unreachable or stale, seamlessly degrades/fails over to
the healthy upstream while enforcing completeness, CIDR/IP thresholds, and anti-shrink guards.

Outputs 36 pure-LF CIDR files matching setip's URL layout:
  - special/china.txt          (Mainland China, excluding HK/MO/TW)
  - country/CN.txt             (China including HK/MO/TW)
  - cncity/<6-digit-code>.txt  (34 provincial divisions)
  - manifest.json              (Build provenance & counts)
"""

from __future__ import annotations

import argparse
import datetime as dt
import ipaddress
import json
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

PROVINCES: list[tuple[str, str, str]] = [
    ("110000", "北京", "bj"),
    ("120000", "天津", "tj"),
    ("130000", "河北", "he"),
    ("140000", "山西", "sx"),
    ("150000", "内蒙古", "nm"),
    ("210000", "辽宁", "ln"),
    ("220000", "吉林", "jl"),
    ("230000", "黑龙江", "hl"),
    ("310000", "上海", "sh"),
    ("320000", "江苏", "js"),
    ("330000", "浙江", "zj"),
    ("340000", "安徽", "ah"),
    ("350000", "福建", "fj"),
    ("360000", "江西", "jx"),
    ("370000", "山东", "sd"),
    ("410000", "河南", "ha"),
    ("420000", "湖北", "hb"),
    ("430000", "湖南", "hn"),
    ("440000", "广东", "gd"),
    ("450000", "广西", "gx"),
    ("460000", "海南", "hi"),
    ("500000", "重庆", "cq"),
    ("510000", "四川", "sc"),
    ("520000", "贵州", "gz"),
    ("530000", "云南", "yn"),
    ("540000", "西藏", "xz"),
    ("610000", "陕西", "sn"),
    ("620000", "甘肃", "gs"),
    ("630000", "青海", "qh"),
    ("640000", "宁夏", "nx"),
    ("650000", "新疆", "xj"),
    ("710000", "台湾", "tw"),
    ("810000", "香港", "hk"),
    ("820000", "澳门", "mo"),
]

HK_MO_TW_CODES = frozenset({"710000", "810000", "820000"})
MAINLAND_CODES = tuple(code for code, _, _ in PROVINCES if code not in HK_MO_TW_CODES)
NAME_TO_CODE = {name: code for code, name, _ in PROVINCES}

PROVINCE_SUFFIXES = (
    "维吾尔自治区",
    "壮族自治区",
    "回族自治区",
    "特别行政区",
    "自治区",
    "省",
    "市",
)

V4_MIN_VALID_INT = 0x01000000  # 1.0.0.0
V4_MAX_VALID_INT = 0xDFFFFFFF  # 223.255.255.255 (excludes 224.0.0.0/4 & 240.0.0.0/4)

EXCLUDED_V4_SPANS: tuple[tuple[int, int], ...] = tuple(
    sorted(
        (int(net.network_address), int(net.broadcast_address))
        for net in (
            ipaddress.IPv4Network("10.0.0.0/8"),
            ipaddress.IPv4Network("100.64.0.0/10"),
            ipaddress.IPv4Network("127.0.0.0/8"),
            ipaddress.IPv4Network("169.254.0.0/16"),
            ipaddress.IPv4Network("172.16.0.0/12"),
            ipaddress.IPv4Network("192.0.0.0/24"),
            ipaddress.IPv4Network("192.0.2.0/24"),
            ipaddress.IPv4Network("192.88.99.0/24"),
            ipaddress.IPv4Network("192.168.0.0/16"),
            ipaddress.IPv4Network("198.18.0.0/15"),
            ipaddress.IPv4Network("198.51.100.0/24"),
            ipaddress.IPv4Network("203.0.113.0/24"),
        )
    )
)

FOREIGN_CANARY_V4_SPANS: tuple[tuple[int, int], ...] = tuple(
    sorted(
        (int(net.network_address), int(net.broadcast_address))
        for net in (
            ipaddress.IPv4Network("1.0.0.0/24"),
            ipaddress.IPv4Network("1.1.1.0/24"),
            ipaddress.IPv4Network("8.8.4.0/24"),
            ipaddress.IPv4Network("8.8.8.0/24"),
            ipaddress.IPv4Network("9.9.9.0/24"),
            ipaddress.IPv4Network("149.112.112.0/24"),
            ipaddress.IPv4Network("208.67.220.0/24"),
            ipaddress.IPv4Network("208.67.222.0/24"),
        )
    )
)

METOWOLF_BASES = (
    "https://metowolf.github.io/iplist/data",
    "https://raw.githubusercontent.com/metowolf/iplist/master/data",
    "https://cdn.jsdelivr.net/gh/metowolf/iplist@master/data",
    "https://fastly.jsdelivr.net/gh/metowolf/iplist@master/data",
)
METOWOLF_COMMITS_API = "https://api.github.com/repos/metowolf/iplist/commits?per_page=1"

IP2REGION_URLS = (
    "https://raw.githubusercontent.com/lionsoul2014/ip2region/master/data/ipv4_source.txt",
    "https://cdn.jsdelivr.net/gh/lionsoul2014/ip2region@master/data/ipv4_source.txt",
    "https://fastly.jsdelivr.net/gh/lionsoul2014/ip2region@master/data/ipv4_source.txt",
)

MAYAXCN_URLS = (
    "https://raw.githubusercontent.com/mayaxcn/china-ip-list/master/chnroute.txt",
    "https://cdn.jsdelivr.net/gh/mayaxcn/china-ip-list@master/chnroute.txt",
    "https://fastly.jsdelivr.net/gh/mayaxcn/china-ip-list@master/chnroute.txt",
)

MIN_PROVINCE_CIDRS = 20
MIN_PROVINCE_IPS = 4096
MAX_PROVINCE_IPS = 160_000_000
MIN_CHINA_CIDRS = 1500
MIN_CHINA_IPS = 200_000_000
MAX_CHINA_IPS = 680_000_000
MAX_NATIONAL_SHRINK_RATIO = 0.30
MAX_PROVINCE_SHRINK_RATIO = 0.50

USER_AGENT = "setip-ipdata-sync/2.1"

Span = tuple[int, int]


def merge_spans(spans: list[Span]) -> list[Span]:
    """Sort and merge overlapping or adjacent inclusive integer IPv4 intervals."""
    if not spans:
        return []
    ordered = sorted(spans)
    merged: list[Span] = [ordered[0]]
    for start, end in ordered[1:]:
        prev_start, prev_end = merged[-1]
        if start <= prev_end + 1:
            if end > prev_end:
                merged[-1] = (prev_start, end)
        else:
            merged.append((start, end))
    return merged


def subtract_spans(base: list[Span], remove: list[Span] | tuple[Span, ...]) -> list[Span]:
    """Return merged(base) minus merged(remove) in O(N + M) time."""
    a = merge_spans(base)
    b = merge_spans(list(remove))
    if not a or not b:
        return a

    result: list[Span] = []
    j = 0
    m = len(b)
    for start, end in a:
        cur = start
        while j < m and b[j][1] < cur:
            j += 1
        k = j
        while k < m and b[k][0] <= end:
            r_start, r_end = b[k]
            if r_start > cur:
                result.append((cur, min(end, r_start - 1)))
            cur = r_end + 1
            if cur > end:
                break
            k += 1
        if cur <= end:
            result.append((cur, end))
    return result


def sanitize_public_v4_spans(spans: list[Span]) -> list[Span]:
    """Clamp intervals to global unicast IPv4 space and carve out local/private blocks."""
    clamped: list[Span] = []
    for s, e in spans:
        if s > e:
            continue
        cs = max(s, V4_MIN_VALID_INT)
        ce = min(e, V4_MAX_VALID_INT)
        if cs <= ce:
            clamped.append((cs, ce))
    if not clamped:
        return []
    return subtract_spans(clamped, EXCLUDED_V4_SPANS)


def spans_to_cidrs(spans: list[Span]) -> list[str]:
    """Convert sanitized merged IPv4 spans into canonical minimal CIDR strings."""
    clean = sanitize_public_v4_spans(spans)
    cidrs: list[str] = []
    for s, e in clean:
        for net in ipaddress.summarize_address_range(
            ipaddress.IPv4Address(s),
            ipaddress.IPv4Address(e),
        ):
            cidrs.append(str(net))
    return cidrs


def count_span_ips(spans: list[Span]) -> int:
    """Count total unique IPv4 addresses across sanitized spans."""
    return sum(e - s + 1 for s, e in sanitize_public_v4_spans(spans))


def parse_ipv4_int(dotted: str) -> int:
    """Fast strict dotted-quad IPv4 parser returning 32-bit integer."""
    parts = dotted.split(".")
    if len(parts) != 4:
        raise ValueError(f"Invalid IPv4 address: {dotted!r}")
    acc = 0
    for p in parts:
        if not p or not p.isascii() or not p.isdigit() or (len(p) > 1 and p.startswith("0")):
            raise ValueError(f"Invalid IPv4 octet in {dotted!r}")
        val = int(p)
        if val < 0 or val > 255:
            raise ValueError(f"IPv4 octet out of range in {dotted!r}")
        acc = (acc << 8) | val
    return acc


def parse_cidr_text_to_spans(text: str, source_label: str = "<text>") -> list[Span]:
    """Parse a CIDR text document into sanitized IPv4 spans, rejecting HTML/garbage."""
    if text.startswith("\ufeff"):
        text = text[1:]
    spans: list[Span] = []
    for lineno, raw in enumerate(text.splitlines(), start=1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if "<" in line or ">" in line:
            raise ValueError(f"HTML/XML marker detected in {source_label}:{lineno}")
        if "/" in line:
            ip_str, pfx_str = line.split("/", 1)
            if not pfx_str.isascii() or not pfx_str.isdigit():
                raise ValueError(f"Invalid prefix in {source_label}:{lineno}: {line!r}")
            pfx = int(pfx_str)
            if pfx < 1 or pfx > 32:
                raise ValueError(f"Prefix out of bounds in {source_label}:{lineno}: {line!r}")
        else:
            ip_str = line
            pfx = 32
        ip_int = parse_ipv4_int(ip_str)
        mask = (0xFFFFFFFF << (32 - pfx)) & 0xFFFFFFFF
        net_int = ip_int & mask
        bcast_int = net_int | (~mask & 0xFFFFFFFF)
        spans.append((net_int, bcast_int))
    return sanitize_public_v4_spans(spans)


def normalize_province_code(raw_prov: str, raw_country: str = "") -> str | None:
    """Resolve a Chinese province label (e.g. '广西', '广西壮族自治区', '香港特别行政区') to 6-digit code."""
    cand = raw_prov.strip()
    if cand in ("", "0"):
        cand = raw_country.strip()
    if not cand or cand in ("0", "中国", "CN"):
        return None
    if cand.startswith("中国") and len(cand) > 2:
        cand = cand[2:]
    for suffix in PROVINCE_SUFFIXES:
        if cand.endswith(suffix) and len(cand) > len(suffix):
            cand = cand[: -len(suffix)]
            break
    return NAME_TO_CODE.get(cand)


MAX_LIST_DOWNLOAD_BYTES = 16 * 1024 * 1024       # 16 MiB max for CIDR text / GitHub API JSON
MAX_IP2REGION_DOWNLOAD_BYTES = 96 * 1024 * 1024  # 96 MiB max for full ip2region ipv4_source.txt (~35 MiB)
MAX_IP2REGION_BAD_LINES = 25


class HTTPSOnlyRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Reject any HTTP redirect that downgrades away from https://."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not str(newurl).lower().startswith("https://"):
            raise urllib.error.URLError(
                f"Refusing insecure non-HTTPS redirect target: {newurl!r}"
            )
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open_https_url(req: urllib.request.Request, timeout: float):
    if not req.full_url.lower().startswith("https://"):
        raise ValueError(f"Only https:// URLs are permitted, got {req.full_url!r}")
    opener = urllib.request.build_opener(HTTPSOnlyRedirectHandler)
    return opener.open(req, timeout=timeout)


def _read_bounded(resp, max_bytes: int, label: str) -> bytes:
    chunks: list[bytes] = []
    total = 0
    while True:
        chunk = resp.read(min(65536, max_bytes - total + 1))
        if not chunk:
            break
        total += len(chunk)
        if total > max_bytes:
            raise ValueError(
                f"Response from {label} exceeded size limit ({max_bytes} bytes)"
            )
        chunks.append(chunk)
    return b"".join(chunks)


def parse_ip2region_v4_to_spans(
    lines_iter,
    max_bad_lines: int = MAX_IP2REGION_BAD_LINES,
) -> tuple[dict[str, list[Span]], list[Span]]:
    """Compile ip2region ipv4_source.txt lines into (per_province_spans, unattributed_cn_spans).

    Supports both ip2region v3 7-field format:
      start_ip|end_ip|country|province|city|isp|country_code
    and legacy v2 7-field format:
      start_ip|end_ip|country|region(0)|province|city|isp
    """
    prov_spans: dict[str, list[Span]] = {code: [] for code, _, _ in PROVINCES}
    cn_other_spans: list[Span] = []
    bad_lines = 0
    first_bad_msg = ""

    for lineno, raw in enumerate(lines_iter, start=1):
        if isinstance(raw, bytes):
            line = raw.decode("utf-8", errors="replace").strip()
        else:
            line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("|")
        if len(parts) < 5:
            bad_lines += 1
            if not first_bad_msg:
                first_bad_msg = f"too few columns at line {lineno}: {line!r}"
            if bad_lines > max_bad_lines:
                raise ValueError(
                    f"ip2region malformed line count exceeded budget ({bad_lines} > {max_bad_lines}; first: {first_bad_msg})"
                )
            continue

        country = parts[2].strip()
        cc = parts[6].strip().upper() if len(parts) >= 7 else ""
        is_iso2_cc = len(cc) == 2 and cc.isascii() and cc.isalpha()

        # Detect legacy v2 where parts[3] is region ("0") and parts[4] is province
        if len(parts) >= 7 and parts[3].strip() == "0" and not is_iso2_cc:
            prov_field = parts[4].strip()
        else:
            prov_field = parts[3].strip()

        try:
            start_int = parse_ipv4_int(parts[0].strip())
            end_int = parse_ipv4_int(parts[1].strip())
            if start_int > end_int:
                raise ValueError(f"inverted range {parts[0]}..{parts[1]}")
        except ValueError as exc:
            bad_lines += 1
            if not first_bad_msg:
                first_bad_msg = f"line {lineno}: {exc}"
            if bad_lines > max_bad_lines:
                raise ValueError(
                    f"ip2region malformed line count exceeded budget ({bad_lines} > {max_bad_lines}; first: {first_bad_msg})"
                ) from exc
            continue

        is_china_family = (
            country in ("中国", "香港", "澳门", "台湾", "中国香港", "中国澳门", "中国台湾")
            or cc in ("CN", "HK", "MO", "TW")
        )
        if not is_china_family:
            continue

        code = normalize_province_code(prov_field, country)
        if code is None:
            if cc == "HK":
                code = "810000"
            elif cc == "MO":
                code = "820000"
            elif cc == "TW":
                code = "710000"

        if code is not None:
            prov_spans[code].append((start_int, end_int))
        else:
            cn_other_spans.append((start_int, end_int))

    if bad_lines > 0:
        print(
            f"[WARN] Skipped {bad_lines} malformed ip2region line(s) (<= {max_bad_lines}): {first_bad_msg}",
            file=sys.stderr,
        )
    for code in prov_spans:
        prov_spans[code] = sanitize_public_v4_spans(prov_spans[code])
    return prov_spans, sanitize_public_v4_spans(cn_other_spans)


def fetch_text(
    url: str,
    timeout: float = 30.0,
    max_bytes: int = MAX_LIST_DOWNLOAD_BYTES,
) -> str:
    """Download bounded UTF-8 text strictly over HTTPS (blocking HTTP downgrade redirects)."""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with _open_https_url(req, timeout=timeout) as resp:
        raw = _read_bounded(resp, max_bytes=max_bytes, label=url)
    return raw.decode("utf-8")


def fetch_first_available(
    urls: tuple[str, ...] | list[str],
    timeout: float = 30.0,
    max_bytes: int = MAX_LIST_DOWNLOAD_BYTES,
) -> tuple[str, str]:
    """Try candidate URLs in order and return (winning_url, text)."""
    errors: list[str] = []
    for url in urls:
        try:
            return url, fetch_text(url, timeout=timeout, max_bytes=max_bytes)
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{url}: {exc}")
    raise RuntimeError("All candidate URLs failed:\n  " + "\n  ".join(errors))


def check_metowolf_freshness(
    max_stale_days: int,
    timeout: float = 15.0,
    strict: bool = False,
) -> tuple[bool, str]:
    """Check whether metowolf/iplist has committed within max_stale_days."""
    if max_stale_days <= 0:
        return True, "freshness check disabled"
    req = urllib.request.Request(
        METOWOLF_COMMITS_API,
        headers={
            "User-Agent": USER_AGENT,
            "Accept": "application/vnd.github+json",
        },
    )
    try:
        with _open_https_url(req, timeout=timeout) as resp:
            raw = _read_bounded(resp, max_bytes=MAX_LIST_DOWNLOAD_BYTES, label=METOWOLF_COMMITS_API)
            payload = json.loads(raw.decode("utf-8"))
        if not isinstance(payload, list) or not payload:
            return (False, "empty commits response") if strict else (True, "empty commits response")
        date_str = payload[0]["commit"]["committer"]["date"]
        commit_dt = dt.datetime.fromisoformat(date_str.replace("Z", "+00:00"))
        now_dt = dt.datetime.now(dt.timezone.utc)
        age_days = (now_dt - commit_dt).total_seconds() / 86400.0
        if age_days < -1.0:
            return False, f"invalid future commit timestamp ({age_days:.1f} days; last commit {date_str})"
        if age_days > max_stale_days:
            return False, f"stale ({age_days:.1f} days > {max_stale_days} days; last commit {date_str})"
        return True, f"fresh ({age_days:.1f} days old; last commit {date_str})"
    except Exception as exc:  # noqa: BLE001
        if strict:
            return False, f"commits API failed in strict mode ({exc})"
        return True, f"commits API skipped ({exc})"


def assemble_national_spans(
    prov_spans: dict[str, list[Span]],
    extra_mainland_spans: list[Span],
) -> tuple[list[Span], list[Span]]:
    """Build consistent (china_mainland_spans, cn_all_spans) from provincial + mainland spans.

    Guarantees:
      1. Every mainland province IP (31 provinces) is in china_mainland_spans.
      2. Pure HK/MO/TW IPs (not shared with any mainland province) do not leak into china_mainland_spans.
      3. cn_all_spans == china_mainland_spans U TW(710000) U HK(810000) U MO(820000).
    """
    mainland_prov_union: list[Span] = []
    for code in MAINLAND_CODES:
        mainland_prov_union.extend(prov_spans.get(code, ()))
    mainland_prov_union = sanitize_public_v4_spans(mainland_prov_union)

    hkmotw_union: list[Span] = []
    for code in sorted(HK_MO_TW_CODES):
        hkmotw_union.extend(prov_spans.get(code, ()))
    hkmotw_union = sanitize_public_v4_spans(hkmotw_union)

    pure_hkmotw = subtract_spans(hkmotw_union, mainland_prov_union)
    cleaned_extra = subtract_spans(sanitize_public_v4_spans(extra_mainland_spans), pure_hkmotw)

    china_spans = sanitize_public_v4_spans(mainland_prov_union + cleaned_extra)
    cn_spans = sanitize_public_v4_spans(china_spans + hkmotw_union)
    return china_spans, cn_spans


def build_from_metowolf(
    bases: tuple[str, ...] = METOWOLF_BASES,
    max_stale_days: int = 30,
    timeout: float = 30.0,
) -> tuple[dict[str, list[Span]], dict[str, str]]:
    """Fetch and normalize all 36 region span sets from metowolf/iplist."""
    is_fresh, fresh_note = check_metowolf_freshness(max_stale_days=max_stale_days, timeout=min(timeout, 15.0))
    if not is_fresh:
        raise RuntimeError(f"metowolf/iplist upstream is {fresh_note}")

    winning_base = ""
    cn_text = ""
    base_errors: list[str] = []
    for cand_base in bases:
        b = cand_base.rstrip("/")
        try:
            cn_text = fetch_text(f"{b}/country/CN.txt", timeout=timeout)
            probe_spans = parse_cidr_text_to_spans(cn_text, f"{b}/country/CN.txt")
            if len(probe_spans) >= 500:
                winning_base = b
                break
        except Exception as exc:  # noqa: BLE001
            base_errors.append(f"{b}: {exc}")

    if not winning_base:
        raise RuntimeError("No usable metowolf mirror:\n  " + "\n  ".join(base_errors))

    special_china_text = fetch_text(f"{winning_base}/special/china.txt", timeout=timeout)
    raw_cn_spans = parse_cidr_text_to_spans(cn_text, f"{winning_base}/country/CN.txt")
    raw_china_spans = parse_cidr_text_to_spans(special_china_text, f"{winning_base}/special/china.txt")

    prov_spans: dict[str, list[Span]] = {}
    for code, _, _ in PROVINCES:
        ptxt = fetch_text(f"{winning_base}/cncity/{code}.txt", timeout=timeout)
        prov_spans[code] = parse_cidr_text_to_spans(ptxt, f"{winning_base}/cncity/{code}.txt")

    china_spans, cn_spans = assemble_national_spans(
        prov_spans,
        raw_cn_spans + raw_china_spans,
    )

    dataset: dict[str, list[Span]] = {
        "special/china.txt": china_spans,
        "country/CN.txt": cn_spans,
    }
    for code, _, _ in PROVINCES:
        dataset[f"cncity/{code}.txt"] = prov_spans[code]

    info = {
        "source": "metowolf",
        "primary_url": winning_base,
        "freshness": fresh_note,
    }
    return dataset, info


def build_from_ip2region(
    ip2region_urls: tuple[str, ...] = IP2REGION_URLS,
    mayaxcn_urls: tuple[str, ...] = MAYAXCN_URLS,
    timeout: float = 60.0,
) -> tuple[dict[str, list[Span]], dict[str, str]]:
    """Compile all 36 region span sets directly from open-source ip2region + mayaxcn APNIC."""
    ip2_url, ip2_text = fetch_first_available(
        ip2region_urls,
        timeout=timeout,
        max_bytes=MAX_IP2REGION_DOWNLOAD_BYTES,
    )
    prov_spans, cn_other_spans = parse_ip2region_v4_to_spans(ip2_text.splitlines())

    mayax_note = "not_used"
    apnic_spans: list[Span] = []
    if mayaxcn_urls:
        try:
            mayax_url, mayax_text = fetch_first_available(mayaxcn_urls, timeout=min(timeout, 30.0))
            apnic_spans = parse_cidr_text_to_spans(mayax_text, mayax_url)
            mayax_note = mayax_url
        except Exception as exc:  # noqa: BLE001
            mayax_note = f"skipped ({exc})"

    china_spans, cn_spans = assemble_national_spans(
        prov_spans,
        cn_other_spans + apnic_spans,
    )

    dataset: dict[str, list[Span]] = {
        "special/china.txt": china_spans,
        "country/CN.txt": cn_spans,
    }
    for code, _, _ in PROVINCES:
        dataset[f"cncity/{code}.txt"] = prov_spans[code]

    info = {
        "source": "ip2region+mayaxcn",
        "primary_url": ip2_url,
        "apnic_enrichment": mayax_note,
    }
    return dataset, info


def fuse_datasets(
    metowolf_ds: dict[str, list[Span]],
    ip2region_ds: dict[str, list[Span]],
) -> dict[str, list[Span]]:
    """Fuse ip2region + metowolf into a strictly disjoint 34-province GeoIP dataset.

    Why ip2region-primary + metowolf gap-fill instead of blind per-province union:
      1. Both ip2region and metowolf are internally disjoint across all 34 provinces,
         whereas a naive per-province union creates ~19.6M cross-province duplicate IPs
         where WHOIS/corporate-HQ records in metowolf disagree with physical deployment
         city in ip2region (e.g. Tencent Cloud HK 43.137.0.0/16 & 43.142.0.0/16 tagged
         to Shanghai/Beijing HQ, or China Telecom Guangdong 14.197.0.0/17 tagged to
         Beijing HQ) — leaking ~1.38M HK cloud IPs into special/china.txt and causing
         banner/test province lookup to mislabel millions of users as Beijing(110000).
      2. Using ip2region's 34-province partition (405.5M IPs, including cellular 4G/5G
         blocks like 223.104.79.0/24) as primary and filling only unattributed gaps from
         metowolf (+12.5M IPs) achieves 418M+ provincial coverage with ZERO cross-province
         overlap and ZERO HK/MO/TW leakage into mainland china.txt.
    """
    i2_provs: dict[str, list[Span]] = {}
    i2_all_prov_raw: list[Span] = []
    for code, _, _ in PROVINCES:
        spans = sanitize_public_v4_spans(ip2region_ds.get(f"cncity/{code}.txt", ()))
        i2_provs[code] = spans
        i2_all_prov_raw.extend(spans)
    i2_all_prov = sanitize_public_v4_spans(i2_all_prov_raw)

    prov_spans: dict[str, list[Span]] = {}
    claimed_so_far = list(i2_all_prov)
    for code, _, _ in PROVINCES:
        mw_raw = sanitize_public_v4_spans(metowolf_ds.get(f"cncity/{code}.txt", ()))
        mw_gap = subtract_spans(mw_raw, claimed_so_far)
        if mw_gap:
            prov_spans[code] = sanitize_public_v4_spans(i2_provs[code] + mw_gap)
            claimed_so_far = sanitize_public_v4_spans(claimed_so_far + mw_gap)
        else:
            prov_spans[code] = i2_provs[code]

    extra_mainland = (
        list(metowolf_ds.get("special/china.txt", ()))
        + list(ip2region_ds.get("special/china.txt", ()))
    )
    china_spans, cn_spans = assemble_national_spans(prov_spans, extra_mainland)

    fused: dict[str, list[Span]] = {
        "special/china.txt": china_spans,
        "country/CN.txt": cn_spans,
    }
    for code, _, _ in PROVINCES:
        fused[f"cncity/{code}.txt"] = prov_spans[code]
    return fused


def validate_dataset(
    dataset: dict[str, list[Span]],
    prev_dir: Path | None = None,
    allow_shrink: bool = False,
) -> dict[str, dict[str, int]]:
    """Enforce completeness, minimum CIDR/IP thresholds, and anti-shrink guards."""
    expected_keys = {"special/china.txt", "country/CN.txt"} | {
        f"cncity/{code}.txt" for code, _, _ in PROVINCES
    }
    missing = sorted(expected_keys - set(dataset.keys()))
    if missing:
        raise ValueError(f"Dataset missing required files: {missing}")

    stats: dict[str, dict[str, int]] = {}
    sanitized_map: dict[str, list[Span]] = {}
    canary_list = list(FOREIGN_CANARY_V4_SPANS)
    for rel_path in sorted(expected_keys):
        raw_merged = merge_spans(dataset[rel_path])
        for rs, re_ in raw_merged:
            if rs < V4_MIN_VALID_INT or re_ > V4_MAX_VALID_INT:
                raise ValueError(f"{rel_path} contains reserved/multicast span ({rs}..{re_})")
        if subtract_spans(raw_merged, list(EXCLUDED_V4_SPANS)) != raw_merged:
            raise ValueError(f"{rel_path} contains private/reserved/bogon IPv4 ranges")
        if subtract_spans(raw_merged, canary_list) != raw_merged:
            raise ValueError(f"{rel_path} poisoned with foreign public DNS canary IPv4 range")

        spans = sanitize_public_v4_spans(raw_merged)
        sanitized_map[rel_path] = spans
        cidrs = spans_to_cidrs(spans)
        ips = count_span_ips(spans)
        stats[rel_path] = {"cidrs": len(cidrs), "ips": ips}

        if rel_path in ("special/china.txt", "country/CN.txt"):
            if len(cidrs) < MIN_CHINA_CIDRS or ips < MIN_CHINA_IPS:
                raise ValueError(
                    f"{rel_path} below national threshold: cidrs={len(cidrs)} (min {MIN_CHINA_CIDRS}), "
                    f"ips={ips} (min {MIN_CHINA_IPS})"
                )
            if ips > MAX_CHINA_IPS:
                raise ValueError(
                    f"{rel_path} exceeds national ceiling: ips={ips} (max {MAX_CHINA_IPS})"
                )
        else:
            if len(cidrs) < MIN_PROVINCE_CIDRS or ips < MIN_PROVINCE_IPS:
                raise ValueError(
                    f"{rel_path} below province threshold: cidrs={len(cidrs)} (min {MIN_PROVINCE_CIDRS}), "
                    f"ips={ips} (min {MIN_PROVINCE_IPS})"
                )
            if ips > MAX_PROVINCE_IPS:
                raise ValueError(
                    f"{rel_path} exceeds province ceiling: ips={ips} (max {MAX_PROVINCE_IPS})"
                )

    china_spans = sanitized_map["special/china.txt"]
    cn_spans = sanitized_map["country/CN.txt"]
    if subtract_spans(china_spans, cn_spans):
        raise ValueError("Dataset invariant violated: special/china.txt must be a subset of country/CN.txt")

    for code, _, _ in PROVINCES:
        p_key = f"cncity/{code}.txt"
        p_spans = sanitized_map[p_key]
        if subtract_spans(p_spans, cn_spans):
            raise ValueError(f"Dataset invariant violated: {p_key} must be a subset of country/CN.txt")
        if code in MAINLAND_CODES:
            if subtract_spans(p_spans, china_spans):
                raise ValueError(f"Dataset invariant violated: {p_key} must be a subset of special/china.txt")

    if stats["country/CN.txt"]["ips"] <= stats["special/china.txt"]["ips"]:
        raise ValueError(
            "country/CN.txt must contain strictly more IPs than special/china.txt "
            "(Mainland + HK/MO/TW)"
        )

    if prev_dir is not None and prev_dir.is_dir() and not allow_shrink:
        for rel_path in sorted(expected_keys):
            prev_file = prev_dir / rel_path
            if not prev_file.is_file():
                continue
            prev_spans = parse_cidr_text_to_spans(
                prev_file.read_text(encoding="utf-8", errors="replace"),
                str(prev_file),
            )
            prev_ips = count_span_ips(prev_spans)
            if prev_ips <= 0:
                continue
            new_ips = stats[rel_path]["ips"]
            max_drop = (
                MAX_NATIONAL_SHRINK_RATIO
                if rel_path in ("special/china.txt", "country/CN.txt")
                else MAX_PROVINCE_SHRINK_RATIO
            )
            if new_ips < prev_ips * (1.0 - max_drop):
                drop_pct = (1.0 - (new_ips / prev_ips)) * 100.0
                raise ValueError(
                    f"Anti-shrink guard triggered on {rel_path}: "
                    f"prev_ips={prev_ips}, new_ips={new_ips} (-{drop_pct:.1f}% > {max_drop * 100:.0f}%)"
                )

    return stats


def write_dataset(
    out_dir: Path,
    dataset: dict[str, list[Span]],
    stats: dict[str, dict[str, int]],
    upstream_info: dict[str, str],
) -> None:
    """Atomically write all 36 CIDR text files (pure LF, no BOM) and manifest.json."""
    out_dir.mkdir(parents=True, exist_ok=True)
    for rel_path in sorted(stats.keys()):
        target = out_dir / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        cidrs = spans_to_cidrs(dataset[rel_path])
        payload = ("\n".join(cidrs) + "\n").encode("ascii")
        with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tf:
            tf.write(payload)
            tmp_name = tf.name
        Path(tmp_name).replace(target)

    manifest = {
        "schema_version": 1,
        "generated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "upstream": upstream_info,
        "total_files": len(stats),
        "files": stats,
    }
    manifest_bytes = (json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
    manifest_target = out_dir / "manifest.json"
    with tempfile.NamedTemporaryFile(dir=out_dir, delete=False) as tf:
        tf.write(manifest_bytes)
        tmp_manifest = tf.name
    Path(tmp_manifest).replace(manifest_target)


def datasets_txt_equal(dir_a: Path, dir_b: Path) -> bool:
    """Return True if all 36 CIDR .txt files in dir_a and dir_b are byte-for-byte identical."""
    if not dir_a.is_dir() or not dir_b.is_dir():
        return False
    expected_keys = ["special/china.txt", "country/CN.txt"] + [
        f"cncity/{code}.txt" for code, _, _ in PROVINCES
    ]
    for rel in expected_keys:
        fa = dir_a / rel
        fb = dir_b / rel
        if not fa.is_file() or not fb.is_file():
            return False
        if fa.read_bytes() != fb.read_bytes():
            return False
    return True


def sync_ip_data(
    out_dir: Path,
    source: str = "auto",
    prev_dir: Path | None = None,
    max_stale_days: int = 30,
    allow_shrink: bool = False,
    timeout: float = 45.0,
) -> tuple[dict[str, str], dict[str, dict[str, int]], bool]:
    """Run sync/compile pipeline, returning (upstream_info, stats, changed_vs_prev)."""
    if source == "metowolf":
        dataset, info = build_from_metowolf(max_stale_days=max_stale_days, timeout=timeout)
        stats = validate_dataset(dataset, prev_dir=prev_dir, allow_shrink=allow_shrink)
    elif source == "ip2region":
        dataset, info = build_from_ip2region(timeout=max(timeout, 60.0))
        stats = validate_dataset(dataset, prev_dir=prev_dir, allow_shrink=allow_shrink)
    elif source in ("auto", "hybrid"):
        mw_ds: dict[str, list[Span]] | None = None
        mw_info: dict[str, str] = {}
        mw_exc: Exception | None = None
        try:
            mw_ds, mw_info = build_from_metowolf(max_stale_days=max_stale_days, timeout=timeout)
        except Exception as exc:  # noqa: BLE001
            mw_exc = exc
            print(
                f"[WARN] Upstream A (metowolf) failed or stale ({exc}); continuing with Upstream B...",
                file=sys.stderr,
            )

        i2_ds: dict[str, list[Span]] | None = None
        i2_info: dict[str, str] = {}
        i2_exc: Exception | None = None
        try:
            i2_ds, i2_info = build_from_ip2region(timeout=max(timeout, 60.0))
        except Exception as exc:  # noqa: BLE001
            i2_exc = exc
            print(
                f"[WARN] Upstream B (ip2region+mayaxcn) failed ({exc}); continuing with Upstream A...",
                file=sys.stderr,
            )

        if mw_ds is not None and i2_ds is not None:
            dataset = fuse_datasets(mw_ds, i2_ds)
            info = {
                "source": "metowolf+ip2region+mayaxcn",
                "primary_url": mw_info.get("primary_url", ""),
                "freshness": mw_info.get("freshness", ""),
                "ip2region_url": i2_info.get("primary_url", ""),
                "apnic_enrichment": i2_info.get("apnic_enrichment", ""),
            }
            stats = validate_dataset(dataset, prev_dir=prev_dir, allow_shrink=allow_shrink)
        elif i2_ds is not None:
            dataset = i2_ds
            info = dict(i2_info)
            if mw_exc is not None:
                info["fallback_reason"] = str(mw_exc)
            stats = validate_dataset(dataset, prev_dir=prev_dir, allow_shrink=allow_shrink)
        elif mw_ds is not None:
            if prev_dir is not None and not allow_shrink:
                prev_manifest = prev_dir / "manifest.json"
                if prev_manifest.is_file():
                    try:
                        prev_meta = json.loads(prev_manifest.read_text(encoding="utf-8"))
                        prev_src = str(prev_meta.get("upstream", {}).get("source", ""))
                    except (OSError, ValueError, TypeError):
                        prev_src = ""
                    if prev_src == "metowolf+ip2region+mayaxcn":
                        raise RuntimeError(
                            "Refusing to downgrade existing fused dataset "
                            "(metowolf+ip2region+mayaxcn) to metowolf-only without --allow-shrink "
                            f"(ip2region error: {i2_exc})"
                        )
            dataset = mw_ds
            info = dict(mw_info)
            if i2_exc is not None:
                info["degraded_reason"] = str(i2_exc)
            stats = validate_dataset(dataset, prev_dir=prev_dir, allow_shrink=allow_shrink)
        else:
            raise RuntimeError(
                f"Both GeoIP upstreams failed: metowolf=({mw_exc}); ip2region=({i2_exc})"
            )
    else:
        raise ValueError(f"Unsupported source mode: {source!r}")

    write_dataset(out_dir, dataset, stats, info)
    changed = True if prev_dir is None else not datasets_txt_equal(prev_dir, out_dir)
    return info, stats, changed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Sync or compile setip's 36-file GeoIP CIDR dataset."
    )
    parser.add_argument(
        "--out-dir",
        required=True,
        help="Destination directory for special/, country/, cncity/, and manifest.json.",
    )
    parser.add_argument(
        "--prev-dir",
        default="",
        help="Optional previous ip-data directory for anti-shrink validation and diff detection.",
    )
    parser.add_argument(
        "--source",
        choices=("auto", "hybrid", "metowolf", "ip2region"),
        default="auto",
        help="Upstream strategy (default: auto/hybrid = fuse metowolf + ip2region + mayaxcn with failover).",
    )
    parser.add_argument(
        "--max-stale-days",
        type=int,
        default=30,
        help="Maximum allowed age in days of metowolf upstream before auto-switching (default: 30).",
    )
    parser.add_argument(
        "--allow-shrink",
        action="store_true",
        help="Bypass anti-shrink comparison against --prev-dir.",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=45.0,
        help="Per-request HTTP timeout in seconds (default: 45).",
    )
    args = parser.parse_args(argv)

    out_dir = Path(args.out_dir).resolve()
    prev_dir = Path(args.prev_dir).resolve() if args.prev_dir else None

    try:
        info, stats, changed = sync_ip_data(
            out_dir=out_dir,
            source=args.source,
            prev_dir=prev_dir,
            max_stale_days=args.max_stale_days,
            allow_shrink=args.allow_shrink,
            timeout=args.timeout,
        )
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    china_s = stats["special/china.txt"]
    cn_s = stats["country/CN.txt"]
    print(
        f"OK: source={info['source']} changed={str(changed).lower()} "
        f"files={len(stats)} china={china_s['cidrs']}cidrs/{china_s['ips']}ips "
        f"CN={cn_s['cidrs']}cidrs/{cn_s['ips']}ips"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
