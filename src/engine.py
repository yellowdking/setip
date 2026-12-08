import bisect
import errno
import hashlib
import ipaddress
import json
import math
import os
import re
import socket
import sys
import tempfile
import threading
import time
from pathlib import Path

PROVINCES = [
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

NUM_TO_SHORT = {
    str(idx): short for idx, (_, _, short) in enumerate(PROVINCES, start=1)
}
CODE_TO_SHORT = {code: short for code, _, short in PROVINCES}
SHORT_TO_CODE = {short: code for code, _, short in PROVINCES}
SHORT_TO_NAME = {short: name for _, name, short in PROVINCES}
NAME_TO_SHORT = {name: short for _, name, short in PROVINCES}

SHORT_TO_CODE["china"] = "china"
SHORT_TO_NAME["china"] = "中国大陆"
SHORT_TO_CODE["cn"] = "cn"
SHORT_TO_NAME["cn"] = "中国含港澳台"
NAME_TO_SHORT["中国大陆"] = "china"
NAME_TO_SHORT["中国内地"] = "china"
NAME_TO_SHORT["内地"] = "china"
NAME_TO_SHORT["大陆"] = "china"
NAME_TO_SHORT["全国"] = "china"
NAME_TO_SHORT["中国含港澳台"] = "cn"
NAME_TO_SHORT["全中国"] = "cn"
NAME_TO_SHORT["中国"] = "cn"

PROVINCE_SUFFIXES = (
    "维吾尔自治区",
    "壮族自治区",
    "回族自治区",
    "特别行政区",
    "自治区",
    "省",
    "市",
)

RESERVED_NPM_NAMES = (
    {"china", "cn", "allow", "cloudflare-realip"}
    | set(SHORT_TO_CODE.keys())
    | set(CODE_TO_SHORT.keys())
)

ASCII_DIGITS_RE = re.compile(r"[0-9]+", re.ASCII)
ASCII_LETTER_RE = re.compile(r"[A-Za-z]", re.ASCII)
PORT_RANGE_RE = re.compile(r"[0-9]+-[0-9]+", re.ASCII)
STRICT_PORT_RE = re.compile(r"[1-9][0-9]{0,4}", re.ASCII)
PROVINCE_NUM_RE = re.compile(r"0*([1-9]|[12][0-9]|3[0-4])", re.ASCII)
NFT_IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,63}", re.ASCII)
HEX_MARK_RE = re.compile(r"0[xX][0-9a-fA-F]{1,8}", re.ASCII)
NPM_GROUP_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_-]*", re.ASCII)
DOMAIN_LABEL_RE = re.compile(r"[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?", re.ASCII)
LIST_SPLIT_RE = re.compile(r"[\s,，、;；]+")
CTRL_CHARS_RE = re.compile(r"[\x00-\x1f\x7f]+")

V4_MIN_VALID_NET_INT = 0x01000000  # 1.0.0.0 (excludes 0.0.0.0/8)
V4_MULTICAST_START_INT = 0xE0000000  # 224.0.0.0 (excludes 224.0.0.0/4 & 240.0.0.0/4)
V6_MULTICAST_NET = ipaddress.IPv6Network("ff00::/8")
V6_UNSPECIFIED_NET = ipaddress.IPv6Network("::/128")

LOCAL_V4_NETS = [
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("100.64.0.0/10"),
    ipaddress.ip_network("169.254.0.0/16"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
]
DOC_AND_BENCH_V4_NETS = [
    ipaddress.ip_network("192.0.0.0/24"),
    ipaddress.ip_network("192.0.2.0/24"),
    ipaddress.ip_network("192.88.99.0/24"),
    ipaddress.ip_network("198.18.0.0/15"),
    ipaddress.ip_network("198.51.100.0/24"),
    ipaddress.ip_network("203.0.113.0/24"),
]
FOREIGN_CANARY_V4_NETS = [
    ipaddress.ip_network("1.0.0.0/24"),
    ipaddress.ip_network("1.1.1.0/24"),
    ipaddress.ip_network("8.8.4.0/24"),
    ipaddress.ip_network("8.8.8.0/24"),
    ipaddress.ip_network("9.9.9.0/24"),
    ipaddress.ip_network("149.112.112.0/24"),
    ipaddress.ip_network("208.67.220.0/24"),
    ipaddress.ip_network("208.67.222.0/24"),
]
GEOIP_BOGON_V4_NETS = LOCAL_V4_NETS + DOC_AND_BENCH_V4_NETS
HKMOTW_CODES = {"710000", "810000", "820000"}
LOCAL_V6_NETS = [
    ipaddress.ip_network("::1/128"),
    ipaddress.ip_network("fe80::/10"),
    ipaddress.ip_network("fc00::/7"),
]

META_TSV_FIELDS = (
    "fw_rule_count",
    "npm_rule_count",
    "npm_file_count",
    "pf_rule_count",
    "pf_domain_count",
    "pf_dns_changed",
    "ssh_port_covered",
    "ssh_risk",
    "ssh_client_ip",
    "ssh_server_port",
    "ssh_client_unknown",
    "ssh_policy_hash",
    "pf_dns_diff",
    "pf_stale_udp",
)

_FILE_NETS_CACHE = {}
_FILE_INTERVALS_CACHE = {}
_FILE_WARNED_KEYS = set()
_COLLAPSED_CACHE = {}


def _build_ip_intervals(nets, version: int):
    if not nets:
        return (), ()
    spans = sorted(
        (int(n.network_address), int(n.broadcast_address))
        for n in nets
        if n.version == version
    )
    if not spans:
        return (), ()
    merged_starts = [spans[0][0]]
    merged_ends = [spans[0][1]]
    for s, e in spans[1:]:
        if s <= merged_ends[-1] + 1:
            if e > merged_ends[-1]:
                merged_ends[-1] = e
        else:
            merged_starts.append(s)
            merged_ends.append(e)
    return tuple(merged_starts), tuple(merged_ends)


def _build_v4_intervals(nets):
    return _build_ip_intervals(nets, 4)


def _ip_in_intervals(addr, starts, ends, version: int = 4) -> bool:
    if addr.version != version or not starts:
        return False
    ip_int = int(addr)
    idx = bisect.bisect_right(starts, ip_int) - 1
    return idx >= 0 and ip_int <= ends[idx]


def _ip_in_v4_nets(addr, nets) -> bool:
    if addr.version != 4 or not nets:
        return False
    starts, ends = _build_ip_intervals(nets, 4)
    return _ip_in_intervals(addr, starts, ends, version=4)


def _ip_in_v6_nets(addr, nets) -> bool:
    if addr.version != 6 or not nets:
        return False
    starts, ends = _build_ip_intervals(nets, 6)
    return _ip_in_intervals(addr, starts, ends, version=6)


LOCAL_V4_INTERVALS = _build_v4_intervals(LOCAL_V4_NETS)


def _is_prohibited_acl_v4_net(net) -> str:
    if net.prefixlen == 0:
        return "禁止使用 /0 全网放行网段"
    if net.prefixlen < 8:
        return "禁止使用掩码小于 /8 的超大网段"
    start_int = int(net.network_address)
    end_int = int(net.broadcast_address)
    if start_int < V4_MIN_VALID_NET_INT:
        return "不允许使用未指定/本网络保留段 0.0.0.0/8"
    if end_int >= V4_MULTICAST_START_INT:
        return "不允许使用多播/广播/保留地址段 (224.0.0.0/4, 240.0.0.0/4)"
    return ""


def _is_prohibited_geoip_v4_net(net, check_foreign_canary: bool = True) -> str:
    base_err = _is_prohibited_acl_v4_net(net)
    if base_err:
        return base_err
    if (
        net.is_private
        or net.is_loopback
        or net.is_link_local
        or net.is_multicast
        or net.is_reserved
        or net.is_unspecified
        or any(net.overlaps(b) for b in GEOIP_BOGON_V4_NETS)
    ):
        return "GeoIP 名单禁止包含私网/回环/CGNAT/文档保留网段"
    if check_foreign_canary and any(net.overlaps(c) for c in FOREIGN_CANARY_V4_NETS):
        return "检测到境外公共 DNS 保留网段投毒"
    return ""


def _is_prohibited_acl_v6_net(net) -> str:
    if net.prefixlen == 0:
        return "禁止使用 /0 全网放行网段"
    if net.overlaps(V6_UNSPECIFIED_NET):
        return "不允许使用包含未指定地址 ::/128 的网段"
    if net.is_multicast or net.overlaps(V6_MULTICAST_NET):
        return "不允许使用多播地址段 (ff00::/8)"
    return ""


def parse_yes_no_env(env_key: str, default: str) -> bool:
    raw = os.environ.get(env_key, default).strip()
    val = (raw or default).lower()
    if val == "yes":
        return True
    if val == "no":
        return False
    raise SystemExit(f"无效的配置项 {env_key}={raw!r}（仅支持 yes 或 no）")


def parse_ipv6_mode_env(default: str = "drop") -> bool:
    raw = os.environ.get("IPV6_MODE", default).strip()
    val = (raw or default).lower()
    if val == "drop":
        return True
    if val == "ignore":
        return False
    raise SystemExit(f"无效的配置项 IPV6_MODE={raw!r}（仅支持 drop 或 ignore）")


def validate_nft_table_name(name: str, env_key: str) -> str:
    val = name.strip()
    if not NFT_IDENT_RE.fullmatch(val):
        raise SystemExit(
            f"无效的 {env_key} 表名 '{name}'（仅支持字母或下划线开头，含字母/数字/下划线，最长 64 字符）"
        )
    return val


def validate_hex_mark(val: str, env_key: str) -> str:
    s = val.strip()
    if not HEX_MARK_RE.fullmatch(s) or int(s, 16) == 0:
        raise SystemExit(
            f"无效的 {env_key} 标记值 '{val}'（须为非零 32 位十六进制，如 0x5e710000）"
        )
    return s


def validate_connmark_pair(pf_connmark: str, pf_connmark_mask: str) -> None:
    mark_int = int(pf_connmark, 16)
    mask_int = int(pf_connmark_mask, 16)
    if (mark_int & mask_int) != mark_int:
        raise SystemExit(
            f"无效的端口转发标记配置：PF_CONNMARK ({pf_connmark}) 包含超出 "
            f"PF_CONNMARK_MASK ({pf_connmark_mask}) 掩码范围的位，将导致转发规则无法匹配"
        )


def parse_port(tok: str, label: str = "端口") -> str:
    t = tok.strip()
    if not STRICT_PORT_RE.fullmatch(t):
        raise SystemExit(f"无效的{label}（须为无前导零的 1-65535 纯数字）: {tok}")
    val = int(t)
    if val < 1 or val > 65535:
        raise SystemExit(f"{label}超出范围 (1-65535): {tok}")
    return str(val)


def parse_port_spec(tok: str, label: str = "端口"):
    t = tok.strip()
    if "-" in t:
        if not PORT_RANGE_RE.fullmatch(t):
            raise SystemExit(f"无效的{label}范围（须为 START-END 格式）: {tok}")
        s_tok, e_tok = t.split("-", 1)
        s_val = int(parse_port(s_tok, label))
        e_val = int(parse_port(e_tok, label))
        if s_val > e_val:
            raise SystemExit(f"无效的{label}范围（起始端口不能大于结束端口）: {tok}")
        spec = str(s_val) if s_val == e_val else f"{s_val}-{e_val}"
        return spec, s_val, e_val
    val = int(parse_port(t, label))
    return str(val), val, val


def _port_spec_bounds(spec: str):
    s = str(spec).strip()
    if "-" in s:
        a, b = s.split("-", 1)
        return int(a), int(b)
    v = int(s)
    return v, v


def _ports_overlap(a_start: int, a_end: int, b_start: int, b_end: int) -> bool:
    return a_start <= b_end and b_start <= a_end


def _port_in_specs(port_or_spec: str, specs) -> bool:
    a_start, a_end = _port_spec_bounds(port_or_spec)
    for sp in specs:
        b_start, b_end = _port_spec_bounds(sp)
        if _ports_overlap(a_start, a_end, b_start, b_end):
            return True
    return False


def normalize_region(tok: str) -> str:
    t = tok.strip()
    if not t:
        raise SystemExit(f"未知的地区代码: {tok}")
    tl = t.lower()
    if tl in SHORT_TO_CODE:
        return tl
    m = PROVINCE_NUM_RE.fullmatch(tl)
    if m:
        num = m.group(1)
        if num in NUM_TO_SHORT:
            return NUM_TO_SHORT[num]
    if tl in CODE_TO_SHORT:
        return CODE_TO_SHORT[tl]
    if t in NAME_TO_SHORT:
        return NAME_TO_SHORT[t]
    stripped = t
    for suf in PROVINCE_SUFFIXES:
        if stripped.endswith(suf):
            stripped = stripped[: -len(suf)]
            break
    if stripped and stripped in NAME_TO_SHORT:
        return NAME_TO_SHORT[stripped]
    raise SystemExit(f"未知的地区代码: {tok}")


def _intervals_is_subset(sub_iv, sup_iv) -> bool:
    sub_starts, sub_ends = sub_iv
    sup_starts, sup_ends = sup_iv
    if not sub_starts:
        return True
    if not sup_starts:
        return False
    for s, e in zip(sub_starts, sub_ends):
        idx = bisect.bisect_right(sup_starts, s) - 1
        if idx < 0 or e > sup_ends[idx]:
            return False
    return True


def _validate_src_geoip_invariants(src: Path) -> None:
    if not src.is_dir():
        return
    p_china = src / "china.txt"
    p_cn = src / "cn.txt"
    china_iv = None
    cn_iv = None
    if p_china.is_file():
        _, china_iv = _load_file_cached(p_china, warn_invalid=False)
    if p_cn.is_file():
        _, cn_iv = _load_file_cached(p_cn, warn_invalid=False)
    if china_iv is not None and cn_iv is not None:
        if not _intervals_is_subset(china_iv, cn_iv):
            raise SystemExit(
                "GeoIP 名单不变量校验失败：china.txt 存在超出 cn.txt 的异常网段（疑似名单损坏或投毒）"
            )
    for code, name, short in PROVINCES:
        p_prov = src / f"{code}.txt"
        if not p_prov.is_file():
            continue
        _, prov_iv = _load_file_cached(p_prov, warn_invalid=False)
        if cn_iv is not None and not _intervals_is_subset(prov_iv, cn_iv):
            raise SystemExit(
                f"GeoIP 名单不变量校验失败：{code}.txt ({name}/{short}) 存在超出 cn.txt 的异常网段（疑似名单投毒）"
            )
        if code not in HKMOTW_CODES and china_iv is not None:
            if not _intervals_is_subset(prov_iv, china_iv):
                raise SystemExit(
                    f"GeoIP 名单不变量校验失败：{code}.txt ({name}/{short}) 存在超出 china.txt 的异常网段（疑似名单投毒）"
                )


def _load_file_cached(p: Path, warn_invalid: bool = True):
    stat_res = p.stat()
    cache_key = (str(p.resolve()), stat_res.st_mtime_ns, stat_res.st_size)
    cached = _FILE_NETS_CACHE.get(cache_key)
    if cached is not None:
        nets, warnings = cached
        if warn_invalid and warnings and cache_key not in _FILE_WARNED_KEYS:
            _FILE_WARNED_KEYS.add(cache_key)
            for w in warnings:
                print(w, file=sys.stderr)
        return nets, _FILE_INTERVALS_CACHE[cache_key]

    region_nets = []
    warnings = []
    is_cn_geoip = (
        p.name in ("china.txt", "cn.txt", "CN.txt")
        or (len(p.name) == 10 and p.name[:6].isdigit() and p.name.endswith(".txt"))
    )
    with open(p, encoding="utf-8-sig", errors="replace") as f:
        for lineno, line in enumerate(f, start=1):
            cleaned_line = line.lstrip("\ufffd").strip()
            if not cleaned_line or cleaned_line.startswith("#"):
                continue
            v = cleaned_line.split("#", 1)[0].strip()
            if not v:
                continue
            try:
                n = ipaddress.ip_network(v, strict=False)
            except ValueError:
                raise SystemExit(
                    f"名单文件 {p.name} 第 {lineno} 行存在无效 CIDR 网段: {v}"
                )
            if n.version != 4:
                raise SystemExit(
                    f"名单文件 {p.name} 第 {lineno} 行仅允许公网 IPv4 网段: {v}"
                )
            bad_reason = _is_prohibited_geoip_v4_net(
                n, check_foreign_canary=is_cn_geoip
            )
            if bad_reason:
                raise SystemExit(
                    f"名单文件 {p.name} 第 {lineno} 行包含非法网段（{bad_reason}）: {v}"
                )
            region_nets.append(n)

    if len(region_nets) < 5:
        raise SystemExit(
            f"名单文件 {p.name} 有效公网 IPv4 网段数异常（仅 {len(region_nets)} 条，小于安全阈值 5）"
        )
    nets_tuple = tuple(region_nets)
    warnings_tuple = tuple(warnings)
    intervals = _build_v4_intervals(nets_tuple)
    _FILE_NETS_CACHE[cache_key] = (nets_tuple, warnings_tuple)
    _FILE_INTERVALS_CACHE[cache_key] = intervals
    return nets_tuple, intervals


def load_file_nets(p: Path, warn_invalid: bool = True):
    nets, _ = _load_file_cached(p, warn_invalid=warn_invalid)
    return nets


def ip_in_file_nets(addr, p: Path, warn_invalid: bool = False) -> bool:
    if addr.version != 4:
        return False
    _, (starts, ends) = _load_file_cached(p, warn_invalid=warn_invalid)
    return _ip_in_intervals(addr, starts, ends)


def load_and_collapse(src: Path, shorts):
    file_sigs = []
    for s in shorts:
        file_key = SHORT_TO_CODE[s]
        p = src / f"{file_key}.txt"
        if not p.exists():
            raise SystemExit(f"缺少名单文件：{p}")
        st = p.stat()
        file_sigs.append((s, st.st_mtime_ns, st.st_size))

    collapse_key = (
        str(src.resolve()),
        tuple(sorted(set(file_sigs))),
    )
    cached_collapsed = _COLLAPSED_CACHE.get(collapse_key)
    if cached_collapsed is not None:
        return list(cached_collapsed)

    nets = []
    for s in shorts:
        file_key = SHORT_TO_CODE[s]
        p = src / f"{file_key}.txt"
        region_nets = load_file_nets(p, warn_invalid=True)
        if len(region_nets) < 5:
            raise SystemExit(
                f"地区 {s} ({p.name}) 有效 IPv4 网段数异常（仅 {len(region_nets)} 条，小于安全阈值 5），中止更新"
            )
        nets.extend(region_nets)
    collapsed = list(ipaddress.collapse_addresses(nets))
    if len(collapsed) < 5:
        raise SystemExit(
            f"地区 {shorts} 网段数异常（仅 {len(collapsed)} 条，小于安全阈值 5），中止更新"
        )
    _COLLAPSED_CACHE[collapse_key] = tuple(collapsed)
    return collapsed


def _load_cf_ip_file(p: Path, version: int, min_count: int):
    if not p.exists():
        raise SystemExit(f"缺少 Cloudflare IP 名单文件：{p}")
    nets = []
    local_nets = LOCAL_V4_NETS if version == 4 else LOCAL_V6_NETS
    with open(p, encoding="utf-8-sig", errors="replace") as f:
        for lineno, line in enumerate(f, start=1):
            v = line.split("#", 1)[0].strip()
            if not v:
                continue
            try:
                net = ipaddress.ip_network(v, strict=False)
            except ValueError:
                raise SystemExit(
                    f"Cloudflare 名单文件 {p.name} 第 {lineno} 行存在无效 CIDR: {v}"
                )
            if net.version != version:
                raise SystemExit(
                    f"Cloudflare 名单文件 {p.name} 第 {lineno} 行 IP 版本不匹配: {v}"
                )
            bad_reason = (
                _is_prohibited_acl_v4_net(net)
                if version == 4
                else _is_prohibited_acl_v6_net(net)
            )
            if bad_reason:
                raise SystemExit(
                    f"Cloudflare 名单文件 {p.name} 第 {lineno} 行包含非法网段（{bad_reason}）: {v}"
                )
            if (
                net.is_loopback
                or net.is_link_local
                or net.is_multicast
                or net.is_unspecified
                or net.is_reserved
                or any(net.overlaps(ln) for ln in local_nets)
            ):
                raise SystemExit(
                    f"Cloudflare 名单文件 {p.name} 第 {lineno} 行包含非公网保留网段: {v}"
                )
            nets.append(net)
    collapsed = list(ipaddress.collapse_addresses(nets))
    if len(collapsed) < min_count:
        raise SystemExit(
            f"Cloudflare 名单文件 {p.name} 有效 IPv{version} 网段数异常（仅 {len(collapsed)} 条，小于安全阈值 {min_count}），中止更新"
        )
    return collapsed


def load_and_collapse_cf_ips(src: Path):
    cf_v4 = _load_cf_ip_file(src / "cf-ips-v4.txt", 4, 5)
    cf_v6 = _load_cf_ip_file(src / "cf-ips-v6.txt", 6, 3)
    return cf_v4 + cf_v6


def _atomic_write_text(path: Path, text: str) -> None:
    """Atomically write UTF-8 LF text to path using a temp file in the target directory."""
    target = Path(path)
    tmp_path = None
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            newline="\n",
            dir=target.parent,
            prefix=f".{target.name}.tmp.",
            delete=False,
        ) as f:
            tmp_path = f.name
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        try:
            os.chmod(tmp_path, 0o644)
        except OSError:
            pass
        os.replace(tmp_path, target)
        tmp_path = None
    except OSError as exc:
        raise SystemExit(f"写入文件失败 ({target}): {exc}")
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def write_cloudflare_realip_conf(gen_npm: Path, all_cf_nets):
    lines = [
        f"# GeoIP: cloudflare-realip [Cloudflare Real-IP] (collapsed: {len(all_cf_nets)} CIDRs)"
    ]
    lines.extend(f"set_real_ip_from {n};" for n in all_cf_nets)
    lines.append("real_ip_header CF-Connecting-IP;")
    _atomic_write_text(gen_npm / "cloudflare-realip.conf", "\n".join(lines) + "\n")


def parse_extra_allow_v4_v6(extra_str: str):
    extra_v4 = []
    extra_v6 = []
    raw = extra_str.strip()
    if not raw:
        return extra_v4, extra_v6
    for tok in LIST_SPLIT_RE.split(raw):
        if not tok:
            continue
        try:
            net = ipaddress.ip_network(tok, strict=False)
        except ValueError:
            raise SystemExit(f"EXTRA_ALLOW 包含无效地址: {tok}")
        if net.version == 4:
            bad_reason = _is_prohibited_acl_v4_net(net)
            if bad_reason:
                raise SystemExit(f"EXTRA_ALLOW {bad_reason}: {tok}")
            extra_v4.append(net)
        else:
            bad_reason = _is_prohibited_acl_v6_net(net)
            if bad_reason:
                raise SystemExit(f"EXTRA_ALLOW {bad_reason}: {tok}")
            extra_v6.append(net)
    return (
        list(ipaddress.collapse_addresses(extra_v4)),
        list(ipaddress.collapse_addresses(extra_v6)),
    )


def parse_extra_allow(extra_str: str):
    return parse_extra_allow_v4_v6(extra_str)


def parse_rules_entries(rules_str: str):
    parsed_fw_entries = []
    parsed_npm_entries = []
    used_ports = []
    used_npm_groups = {}

    for idx, line in enumerate(rules_str.splitlines(), start=1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) < 2 or len(parts) > 3 or not parts[0] or not parts[1]:
            raise SystemExit(
                f"规则格式错误（应为 '地区|端口或文件名' 或 '地区|端口或文件名|on/off'）：{line}"
            )
        if len(parts) == 3:
            state = parts[2].lower()
            if state not in ("on", "off"):
                raise SystemExit(
                    f"无效的规则状态 '{parts[2]}'（仅支持 on 或 off）：{line}"
                )
        else:
            state = "on"

        raw_codes = [c for c in LIST_SPLIT_RE.split(parts[0]) if c]
        shorts = []
        for rc in raw_codes:
            s = normalize_region(rc)
            if s not in shorts:
                shorts.append(s)
        if not shorts:
            raise SystemExit(f"规则缺少有效地区：{line}")

        target = parts[1]
        tokens = [t for t in LIST_SPLIT_RE.split(target) if t]

        if tokens and all(
            ASCII_DIGITS_RE.fullmatch(t) or PORT_RANGE_RE.fullmatch(t)
            for t in tokens
        ):
            norm_items = [parse_port_spec(t, "防火墙端口") for t in tokens]
            if state == "on":
                norm_ports = []
                for p_spec, p_start, p_end in norm_items:
                    for prev_start, prev_end, prev_spec, _ in used_ports:
                        if _ports_overlap(p_start, p_end, prev_start, prev_end):
                            if p_spec == prev_spec and "-" not in p_spec:
                                raise SystemExit(
                                    f"端口冲突：端口 {p_spec} 被重复配置！"
                                )
                            raise SystemExit(
                                f"端口冲突：端口 {p_spec} 与已配置端口 {prev_spec} 存在重叠！"
                            )
                    used_ports.append((p_start, p_end, p_spec, line))
                    norm_ports.append(p_spec)
                parsed_fw_entries.append((idx, norm_ports, shorts))
        else:
            if (
                not NPM_GROUP_RE.fullmatch(target)
                or not ASCII_LETTER_RE.search(target)
            ):
                raise SystemExit(
                    f"无效的 NPM 组名 '{target}'（须包含至少一个字母，仅支持字母、数字、下划线、横杠，且不能以横杠开头）"
                )
            target_key = target.lower()
            if target_key in RESERVED_NPM_NAMES:
                raise SystemExit(
                    f"NPM 组名 '{target}' 为内置保留名称（china/cn/allow/cloudflare-realip/省简码/6位代码），禁止覆盖！"
                )
            if state == "on":
                if target_key in used_npm_groups:
                    raise SystemExit(
                        f"NPM 组名冲突：'{target}' 被重复配置（不区分大小写）！"
                    )
                used_npm_groups[target_key] = line
                parsed_npm_entries.append((target, shorts))

    return parsed_fw_entries, parsed_npm_entries


def write_nginx_conf(
    gen_npm: Path, name: str, nets, extra_v4, desc: str = "", extra_v6=None
):
    lines = [f"# GeoIP: {name} {desc} (collapsed: {len(nets)} CIDRs)"]
    lines.extend(f"allow {n};" for n in extra_v4)
    if extra_v6:
        lines.extend(f"allow {n};" for n in extra_v6)
    lines.extend(f"allow {n};" for n in nets)
    lines.append("deny all;")
    _atomic_write_text(gen_npm / f"{name}.conf", "\n".join(lines) + "\n")


def fmt_elements(nets) -> str:
    items = [str(n) for n in nets]
    return ",\n            ".join(
        ", ".join(items[i : i + 4]) for i in range(0, len(items), 4)
    )


def port_expr(ports) -> str:
    return ports[0] if len(ports) == 1 else "{ " + ", ".join(ports) + " }"


def write_geoip_nft(
    out_nft: Path,
    nft_table: str,
    fw_rules,
    extra_v4,
    local_allow: bool,
    ipv6_drop: bool,
    all_ports,
    extra_v6=None,
):
    local_v4_expr = ", ".join(str(n) for n in LOCAL_V4_NETS)
    local_v6_expr = ", ".join(str(n) for n in LOCAL_V6_NETS)
    emitted_sets = set()
    chunks = [f"table inet {nft_table} {{\n"]
    for set_name, nets, _, _ in fw_rules:
        if not nets or set_name in emitted_sets:
            continue
        emitted_sets.add(set_name)
        chunks.append(
            f"    set {set_name} {{\n"
            f"        type ipv4_addr\n"
            f"        flags interval\n"
            f"        auto-merge\n"
            f"        elements = {{\n"
            f"            {fmt_elements(nets)}\n"
            f"        }}\n"
            f"    }}\n"
        )
    if extra_v4:
        chunks.append(
            f"    set extra {{\n"
            f"        type ipv4_addr\n"
            f"        flags interval\n"
            f"        auto-merge\n"
            f"        elements = {{\n"
            f"            {fmt_elements(extra_v4)}\n"
            f"        }}\n"
            f"    }}\n"
        )
    if extra_v6:
        chunks.append(
            f"    set extra6 {{\n"
            f"        type ipv6_addr\n"
            f"        flags interval\n"
            f"        auto-merge\n"
            f"        elements = {{\n"
            f"            {fmt_elements(extra_v6)}\n"
            f"        }}\n"
            f"    }}\n"
        )
    chunks.append("    chain prerouting {\n")
    chunks.append("        type filter hook prerouting priority -150; policy accept;\n")
    chunks.append("        ct state established,related accept\n")
    chunks.append('        iifname "lo" accept\n')
    chunks.append("        fib daddr type != local accept\n")
    if local_allow:
        chunks.append(f"        ip saddr {{ {local_v4_expr} }} accept\n")
        chunks.append(f"        ip6 saddr {{ {local_v6_expr} }} accept\n")
    if extra_v4:
        chunks.append("        ip saddr @extra counter accept\n")
    if extra_v6:
        chunks.append("        ip6 saddr @extra6 counter accept\n")
    for proto in ("tcp", "udp"):
        for set_name, nets, ports, _ in fw_rules:
            if not nets:
                continue
            chunks.append(
                f"        {proto} dport {port_expr(ports)} ip saddr != @{set_name} counter drop\n"
            )
        if ipv6_drop and all_ports:
            chunks.append(
                f"        meta nfproto ipv6 {proto} dport {port_expr(all_ports)} counter drop\n"
            )
    chunks.append("    }\n")
    chunks.append("}\n")
    _atomic_write_text(out_nft, "".join(chunks))


def normalize_domain(host: str, strict: bool = False) -> str:
    s = host.strip()
    if not s:
        if strict:
            raise ValueError("域名不能为空")
        return ""
    if s.endswith(".."):
        if strict:
            raise ValueError("域名包含连续点号空标签")
        return ""
    if s.endswith("."):
        s = s[:-1]
    if not s or s.startswith(".") or ".." in s:
        if strict:
            raise ValueError("域名包含前导点或连续点号空标签")
        return ""
    if any(c.isspace() or ord(c) < 0x21 or ord(c) == 0x7F for c in s):
        if strict:
            raise ValueError("域名包含空白或控制字符")
        return ""
    try:
        ascii_dom = s.encode("idna").decode("ascii").lower()
    except UnicodeError as exc:
        if strict:
            raise ValueError(f"IDN 域名编码无效: {exc}") from exc
        return ""
    if len(ascii_dom) > 253:
        if strict:
            raise ValueError("域名总长度超过 253 字符")
        return ""
    labels = ascii_dom.split(".")
    for lbl in labels:
        if not lbl or len(lbl) > 63:
            if strict:
                raise ValueError("域名单级标签长度须为 1-63 字符")
            return ""
        if not DOMAIN_LABEL_RE.fullmatch(lbl):
            if strict:
                raise ValueError(f"域名标签包含非法字符或首尾横杠: {lbl}")
            return ""
    if ASCII_DIGITS_RE.fullmatch(labels[-1]):
        if strict:
            raise ValueError("域名顶级标签不能为纯数字")
        return ""
    return ascii_dom


def load_json_dict(path_str: str):
    if not path_str:
        return {}
    p = Path(path_str)
    if not p.exists():
        return {}
    try:
        with open(p, encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            result = {}
            for k, v in data.items():
                nk = normalize_domain(str(k), strict=False)
                if nk and isinstance(v, (str, int, float)):
                    sv = str(v).strip()
                    if sv:
                        result[nk] = sv
            return result
    except Exception as exc:
        print(f"[WARN] 读取 DNS 缓存文件失败 ({p}): {exc}", file=sys.stderr)
    return {}


def load_mock_dns_map():
    raw = os.environ.get("SETIP_MOCK_DNS_MAP", "").strip()
    if not raw:
        return {}
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise SystemExit(f"SETIP_MOCK_DNS_MAP JSON 格式错误: {exc}")
    if not isinstance(data, dict):
        raise SystemExit("SETIP_MOCK_DNS_MAP 必须为 JSON 对象")
    result = {}
    for k, v in data.items():
        try:
            nk = normalize_domain(str(k), strict=True)
        except ValueError as exc:
            raise SystemExit(f"SETIP_MOCK_DNS_MAP 包含无效域名键 {k!r}: {exc}")
        if isinstance(v, list):
            items = [str(item).strip() for item in v if str(item).strip()]
        else:
            sv = str(v).strip()
            items = [tok for tok in LIST_SPLIT_RE.split(sv) if tok] if sv else []
        result[nk] = items
    return result


def _validate_pf_ipv4(addr, context: str) -> str:
    if addr.version != 4:
        raise SystemExit(f"{context} 仅支持 IPv4 地址，不支持 IPv6: {addr}")
    if addr.is_loopback:
        raise SystemExit(
            f"{context} 不允许使用回环地址 127.0.0.0/8 ({addr})：内核 route_localnet=0 时 DNAT 会被静默丢弃"
        )
    if addr.is_unspecified or (int(addr) >> 24) == 0:
        raise SystemExit(
            f"{context} 不允许使用未指定/本网络地址 0.0.0.0/8 ({addr})：无法作为有效的端口转发目标"
        )
    if addr.is_link_local:
        raise SystemExit(
            f"{context} 不允许使用链路本地地址 169.254.0.0/16 ({addr})：防止云实例元数据暴露及不可路由丢包"
        )
    if addr.is_multicast:
        raise SystemExit(
            f"{context} 不允许使用多播地址 224.0.0.0/4 ({addr})：无法作为单播端口转发目标"
        )
    if addr.is_reserved:
        raise SystemExit(
            f"{context} 不允许使用广播或保留地址 240.0.0.0/4 ({addr})：无法作为有效的端口转发目标"
        )
    return str(addr)


def validate_ipv4_str(ip_str: str, context: str) -> str:
    try:
        addr = ipaddress.ip_address(ip_str.strip())
    except ValueError:
        raise SystemExit(f"{context} 解析结果不是有效 IP 地址: {ip_str}")
    return _validate_pf_ipv4(addr, context)


def _filter_valid_pf_ipv4s(raw_ips, context: str):
    valid_addrs = set()
    rejected = []
    for raw_ip in raw_ips:
        s = str(raw_ip).strip()
        if not s:
            continue
        try:
            addr = ipaddress.ip_address(s)
        except ValueError:
            rejected.append(f"{s} (格式无效)")
            continue
        try:
            _validate_pf_ipv4(addr, context)
        except SystemExit as exc:
            rejected.append(str(exc))
            continue
        valid_addrs.add(addr)
    sorted_ips = [str(a) for a in sorted(valid_addrs)]
    return sorted_ips, rejected


def _getaddrinfo_ipv4_timeout(norm: str, timeout: float):
    result_box = {"ips": None, "err": None}

    def _resolve():
        try:
            infos = socket.getaddrinfo(norm, None, socket.AF_INET)
            result_box["ips"] = {
                info[4][0] for info in infos if info and info[4]
            }
        except BaseException as exc:
            result_box["err"] = exc

    worker = threading.Thread(target=_resolve, daemon=True)
    worker.start()
    worker.join(timeout=timeout)
    if worker.is_alive():
        raise TimeoutError(f"DNS 解析超时（>{timeout:g}s）")
    if result_box["err"] is not None:
        err = result_box["err"]
        if isinstance(err, (OSError, UnicodeError, ValueError)):
            raise OSError(str(err)) from err
        raise err
    return result_box["ips"] or set()


def _parse_positive_timeout(env_key: str, default: float) -> float:
    raw = os.environ.get(env_key, "").strip()
    if not raw:
        return default
    try:
        val = float(raw)
        if math.isfinite(val) and 0 < val <= threading.TIMEOUT_MAX:
            return val
    except ValueError:
        pass
    return default


def _get_pf_dns_timeout() -> float:
    return _parse_positive_timeout("PF_DNS_TIMEOUT", 5.0)


def _select_sticky_pf_ip(valid_ips, cached_ip_raw: str) -> str:
    if cached_ip_raw:
        try:
            norm_cached = str(ipaddress.ip_address(cached_ip_raw.strip()))
            if norm_cached in valid_ips:
                return norm_cached
        except ValueError:
            pass
    return valid_ips[0]


def resolve_pf_host(host: str, mock_dns_map, cached_dns_map, run_dns_cache=None):
    host = host.strip()
    if not host or any(c.isspace() for c in host):
        raise SystemExit(f"无效的端口转发目标主机: {host!r}")

    # Direct IP address?
    try:
        addr = ipaddress.ip_address(host)
    except ValueError:
        addr = None

    if addr is not None:
        if addr.version != 4:
            raise SystemExit(
                f"端口转发目标仅支持 IPv4 或可解析为 IPv4 的域名，不支持 IPv6: {host}"
            )
        return _validate_pf_ipv4(addr, "端口转发目标"), False, str(addr)

    # Domain name normalization and resolution
    try:
        norm = normalize_domain(host, strict=True)
    except ValueError as exc:
        raise SystemExit(f"无效的端口转发目标域名 {host!r}: {exc}")

    if run_dns_cache is not None and norm in run_dns_cache:
        return run_dns_cache[norm], True, norm

    cached_raw = cached_dns_map.get(norm, "") if cached_dns_map else ""

    try:
        if norm in mock_dns_map:
            raw_ips = mock_dns_map[norm]
            ctx = f"Mock DNS ({host})"
        else:
            raw_ips = _getaddrinfo_ipv4_timeout(norm, _get_pf_dns_timeout())
            ctx = f"域名 {host}"

        if not raw_ips:
            raise OSError("未返回任何 IPv4 A 记录")

        valid_ips, rejected = _filter_valid_pf_ipv4s(raw_ips, ctx)
        if not valid_ips:
            detail = "; ".join(rejected) if rejected else "未返回有效单播 IPv4 A 记录"
            raise OSError(f"解析结果无有效转发目标 IP ({detail})")

        chosen = _select_sticky_pf_ip(valid_ips, cached_raw)
        return chosen, True, norm
    except OSError as exc:
        if cached_raw:
            try:
                resolved = validate_ipv4_str(cached_raw, f"缓存 DNS ({host})")
            except SystemExit as cache_exc:
                raise SystemExit(
                    f"端口转发目标域名 {host} DNS 解析失败 ({exc})，且缓存 IP 无效 ({cache_exc})"
                )
            print(
                f"[WARN] 域名 {host} DNS 解析失败 ({exc})，回退使用缓存 IP: {resolved}",
                file=sys.stderr,
            )
            return resolved, True, norm
        raise SystemExit(f"端口转发目标域名 {host} DNS 解析失败且无可用缓存: {exc}")


def _parse_pf_rule_entry(line: str):
    parts = [p.strip() for p in line.split("|")]
    if len(parts) == 4:
        label = ""
        state = "on"
    elif len(parts) == 5:
        label = parts[4]
        state = "on"
    elif len(parts) == 6:
        label = parts[4]
        state = parts[5].lower()
        if state not in ("on", "off"):
            raise SystemExit(
                f"无效的端口转发规则状态 '{parts[5]}'（仅支持 on 或 off）：{line}"
            )
    else:
        raise SystemExit(
            f"端口转发规则格式错误（应为 '监听端口|目标主机|目标端口|协议|备注[|on/off]'）：{line}"
        )

    lport_spec, l_start, l_end = parse_port_spec(parts[0], "转发监听端口")
    thost = parts[1]
    tport_raw = parts[2].strip()
    if tport_raw.lower() == "same":
        tport_spec, t_start, t_end = lport_spec, l_start, l_end
    else:
        tport_spec, t_start, t_end = parse_port_spec(tport_raw, "转发目标端口")

    l_width = l_end - l_start + 1
    t_width = t_end - t_start + 1
    if l_width == 1 and t_width > 1:
        raise SystemExit(
            f"端口转发目标端口范围 '{parts[2]}' 宽度大于监听端口 '{parts[0]}'：{line}"
        )
    if l_width > 1 and t_width > 1:
        if l_width != t_width:
            raise SystemExit(
                f"端口转发范围宽度不匹配（监听 {parts[0]} 为 {l_width} 个端口，目标 {parts[2]} 为 {t_width} 个端口）：{line}"
            )
        if l_start != t_start and l_width > 256:
            raise SystemExit(
                f"端口偏移范围过大（{l_width} 个端口，最多支持 256 个端口的偏移映射）：{line}"
            )

    proto = parts[3].lower()
    if proto not in ("tcp", "udp", "both"):
        raise SystemExit(
            f"无效的端口转发协议 '{parts[3]}'（仅支持 tcp/udp/both）：{line}"
        )

    if not thost or any(c.isspace() for c in thost):
        raise SystemExit(f"无效的端口转发目标主机: {thost!r}")

    try:
        addr = ipaddress.ip_address(thost)
    except ValueError:
        addr = None

    if addr is not None:
        if addr.version != 4:
            raise SystemExit(
                f"端口转发目标仅支持 IPv4 或可解析为 IPv4 的域名，不支持 IPv6: {thost}"
            )
        literal_ip = _validate_pf_ipv4(addr, "端口转发目标")
        is_domain = False
        domain_key = ""
    else:
        try:
            domain_key = normalize_domain(thost, strict=True)
        except ValueError as exc:
            raise SystemExit(f"无效的端口转发目标域名 {thost!r}: {exc}")
        literal_ip = ""
        is_domain = True

    protos = ["tcp", "udp"] if proto == "both" else [proto]
    name = label or f"pf_{lport_spec}"
    return {
        "lport": lport_spec,
        "l_start": l_start,
        "l_end": l_end,
        "thost": thost,
        "literal_ip": literal_ip,
        "is_domain": is_domain,
        "domain_key": domain_key,
        "tport": tport_spec,
        "t_start": t_start,
        "t_end": t_end,
        "proto": proto,
        "protos": protos,
        "name": name,
        "state": state,
    }


def parse_and_resolve_pf_rules(
    pf_rules_str: str,
    mock_dns_map,
    cached_dns_map,
    detected_ssh_ports=None,
    force: bool = False,
):
    pf_rules = []
    pf_dns_map = {}
    used_lport_proto = {"tcp": [], "udp": []}
    ssh_ports = set(detected_ssh_ports or ())

    for line in pf_rules_str.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parsed = _parse_pf_rule_entry(line)
        if parsed["state"] == "off":
            continue

        lport_spec = parsed["lport"]
        l_start = parsed["l_start"]
        l_end = parsed["l_end"]
        proto = parsed["proto"]
        protos = parsed["protos"]

        if not force and proto in ("tcp", "both"):
            for sp in sorted(ssh_ports, key=int):
                sp_int = int(sp)
                if l_start <= sp_int <= l_end:
                    raise SystemExit(
                        f"端口转发安全拦截：监听端口 {lport_spec}/{proto} 为当前 SSH 服务端口 ({sp})，禁止转发以免锁死！（如确需强制执行请加 --force）"
                    )

        for p in protos:
            for prev_start, prev_end, prev_spec in used_lport_proto[p]:
                if _ports_overlap(l_start, l_end, prev_start, prev_end):
                    if lport_spec == prev_spec and "-" not in lport_spec:
                        raise SystemExit(
                            f"端口转发冲突：监听端口 {lport_spec}/{p} 被重复配置！"
                        )
                    raise SystemExit(
                        f"端口转发冲突：监听端口 {lport_spec}/{p} 与已配置端口 {prev_spec}/{p} 存在重叠！"
                    )
            used_lport_proto[p].append((l_start, l_end, lport_spec))

        if parsed["is_domain"]:
            resolved_ip, is_domain, domain_key = resolve_pf_host(
                parsed["thost"], mock_dns_map, cached_dns_map, pf_dns_map
            )
            pf_dns_map[domain_key] = resolved_ip
        else:
            resolved_ip = parsed["literal_ip"]
            is_domain = False
            domain_key = ""

        pf_rules.append(
            {
                "lport": lport_spec,
                "l_start": l_start,
                "l_end": l_end,
                "thost": parsed["thost"],
                "resolved_ip": resolved_ip,
                "tport": parsed["tport"],
                "t_start": parsed["t_start"],
                "t_end": parsed["t_end"],
                "proto": proto,
                "protos": protos,
                "name": parsed["name"],
                "is_domain": is_domain,
                "domain_key": domain_key,
            }
        )

    return pf_rules, pf_dns_map


def _format_pf_dnat_action(lport_spec: str, tport_raw: str, ip: str, proto: str):
    l_start, l_end = _port_spec_bounds(lport_spec)
    if tport_raw.strip().lower() == "same":
        t_start, t_end = l_start, l_end
        tport_spec = lport_spec
    else:
        t_start, t_end = _port_spec_bounds(tport_raw)
        tport_spec = str(t_start) if t_start == t_end else f"{t_start}-{t_end}"

    l_width = l_end - l_start + 1
    t_width = t_end - t_start + 1
    if l_width == 1 and t_width > 1:
        raise SystemExit(
            f"端口转发目标端口范围 '{tport_raw}' 宽度大于监听端口 '{lport_spec}'"
        )
    if l_width > 1 and t_width > 1 and l_width != t_width:
        raise SystemExit(
            f"端口转发范围宽度不匹配（监听 {lport_spec} vs 目标 {tport_raw}）"
        )

    if l_width == 1:
        return f"dnat to {ip}:{t_start}", str(t_start)
    if t_width == 1:
        return f"dnat to {ip}:{t_start}", str(t_start)
    if l_start == t_start:
        # 1:1 range MUST omit :port in dnat to avoid netfilter random port hashing
        return f"dnat to {ip}", tport_spec
    if l_width > 256:
        raise SystemExit(
            f"端口偏移范围过大（{l_width} 个端口，最多支持 256 个端口的偏移映射）"
        )
    pairs = ", ".join(f"{l_start + i} : {ip} . {t_start + i}" for i in range(l_width))
    return f"dnat ip addr . port to {proto} dport map {{ {pairs} }}", tport_spec


def write_pf_nft(
    out_pf_nft: Path,
    pf_nft_table: str,
    pf_rules,
    pf_connmark: str = "0x5e710000",
    pf_connmark_mask: str = "0xffff0000",
):
    validate_connmark_pair(pf_connmark, pf_connmark_mask)
    mark_int = int(pf_connmark, 16)
    mask_int = int(pf_connmark_mask, 16)
    inv_mask = (~mask_int) & 0xFFFFFFFF
    mark_hex = f"0x{mark_int:08x}"
    mask_hex = f"0x{mask_int:08x}"
    inv_mask_hex = f"0x{inv_mask:08x}"

    # Deduplicate target tuples for postrouting while preserving order
    seen_targets = set()
    unique_targets = []
    prerouting_lines = []
    for r in pf_rules:
        ip = r["resolved_ip"]
        lport_spec = r["lport"]
        tport_raw = r["tport"]
        for p in r["protos"]:
            dnat_action, post_tport = _format_pf_dnat_action(
                lport_spec, tport_raw, ip, p
            )
            prerouting_lines.append(
                f"        fib daddr type local {p} dport {lport_spec} "
                f"ct mark set ct mark & {inv_mask_hex} | {mark_hex} "
                f"counter {dnat_action}\n"
            )
            key = (ip, p, post_tport)
            if key not in seen_targets:
                seen_targets.add(key)
                unique_targets.append(key)

    chunks = [
        f"table ip {pf_nft_table} {{\n",
        "    chain prerouting {\n",
        "        type nat hook prerouting priority -110; policy accept;\n",
    ]
    chunks.extend(prerouting_lines)
    chunks.append("    }\n")
    chunks.append("    chain postrouting {\n")
    chunks.append("        type nat hook postrouting priority 110; policy accept;\n")
    for resolved_ip, p, tport in unique_targets:
        chunks.append(
            f"        ct mark & {mask_hex} == {mark_hex} "
            f"ip daddr {resolved_ip} {p} dport {tport} counter masquerade\n"
        )
    chunks.append("    }\n")
    chunks.append("}\n")
    _atomic_write_text(out_pf_nft, "".join(chunks))


def _strip_ipv6_zone(ip_str: str) -> str:
    s = ip_str.strip()
    if ":" in s and "%" in s:
        idx = s.find("%")
        if idx > 0 and s[idx + 1 :]:
            return s[:idx]
    return s


def _parse_ssh_endpoint_ip(raw_ip: str) -> str:
    if not raw_ip:
        return ""
    try:
        cip = ipaddress.ip_address(_strip_ipv6_zone(raw_ip))
    except ValueError:
        return ""
    if cip.version == 6 and cip.ipv4_mapped is not None:
        return str(cip.ipv4_mapped)
    return str(cip)


def parse_ssh_env():
    ssh_client_ip = ""
    ssh_server_port = ""
    ssh_conn = os.environ.get("SSH_CONNECTION", "").strip()
    ssh_cli = os.environ.get("SSH_CLIENT", "").strip()
    if ssh_conn:
        sp = ssh_conn.split()
        if (
            len(sp) >= 4
            and ASCII_DIGITS_RE.fullmatch(sp[3])
            and 1 <= int(sp[3]) <= 65535
        ):
            ssh_server_port = str(int(sp[3]))
            ssh_client_ip = _parse_ssh_endpoint_ip(sp[0])
    if not (ssh_client_ip and ssh_server_port) and ssh_cli:
        sp = ssh_cli.split()
        if (
            len(sp) >= 3
            and ASCII_DIGITS_RE.fullmatch(sp[2])
            and 1 <= int(sp[2]) <= 65535
        ):
            if not ssh_server_port:
                ssh_server_port = str(int(sp[2]))
            if not ssh_client_ip:
                ssh_client_ip = _parse_ssh_endpoint_ip(sp[0])

    return ssh_client_ip, ssh_server_port


def get_detected_ssh_ports(ssh_server_port: str = ""):
    detected_ports = set()
    for tok in os.environ.get("DETECTED_SSH_PORTS", "").split():
        if ASCII_DIGITS_RE.fullmatch(tok):
            val = int(tok)
            if 1 <= val <= 65535:
                detected_ports.add(str(val))
    if (
        ssh_server_port
        and ASCII_DIGITS_RE.fullmatch(ssh_server_port)
        and 1 <= int(ssh_server_port) <= 65535
    ):
        detected_ports.add(str(int(ssh_server_port)))
    return detected_ports


def is_local_ip(addr) -> bool:
    if addr.version == 4:
        return _ip_in_intervals(addr, LOCAL_V4_INTERVALS[0], LOCAL_V4_INTERVALS[1])
    return any(addr in n for n in LOCAL_V6_NETS)


def is_special_ip(addr) -> bool:
    if is_local_ip(addr):
        return False
    if addr.version == 4:
        return (
            addr.is_unspecified
            or (int(addr) >> 24) == 0
            or addr.is_multicast
            or addr.is_reserved
        )
    return bool(addr.is_unspecified or addr.is_multicast)


def analyze_ssh_lockout(
    fw_enabled: bool,
    fw_rules,
    all_fw_ports,
    extra_v4,
    local_allow: bool,
    ipv6_drop: bool,
    extra_v6=None,
):
    ssh_risk = "none"
    ssh_client_ip, ssh_server_port = parse_ssh_env()
    detected_ports = get_detected_ssh_ports(ssh_server_port)

    ssh_port_covered = bool(
        fw_enabled
        and fw_rules
        and any(_port_in_specs(p, all_fw_ports) for p in detected_ports)
    )

    if fw_enabled and fw_rules and ssh_client_ip and ssh_server_port:
        matching_rule = None
        for rule_item in fw_rules:
            if _port_in_specs(ssh_server_port, rule_item[2]):
                matching_rule = rule_item
                break
        if matching_rule is not None:
            try:
                cip = ipaddress.ip_address(_strip_ipv6_zone(ssh_client_ip))
            except ValueError:
                cip = None
            if cip is not None:
                if cip.version == 6 and cip.ipv4_mapped is not None:
                    cip = cip.ipv4_mapped
                    ssh_client_ip = str(cip)
                if cip.version == 6:
                    allowed = False
                    if local_allow and is_local_ip(cip):
                        allowed = True
                    elif extra_v6 and _ip_in_v6_nets(cip, extra_v6):
                        allowed = True
                    if ipv6_drop and not allowed:
                        ssh_risk = "ipv6_drop"
                else:
                    allowed = False
                    if local_allow and is_local_ip(cip):
                        allowed = True
                    elif _ip_in_v4_nets(cip, extra_v4):
                        allowed = True
                    elif _ip_in_v4_nets(cip, matching_rule[1]):
                        allowed = True
                    if not allowed:
                        ssh_risk = "ipv4_blocked"

    return ssh_port_covered, ssh_risk, ssh_client_ip, ssh_server_port


def compute_ssh_policy_hash(
    fw_enabled: bool,
    fw_rules,
    detected_ports,
    extra_v4,
    local_allow: bool,
    ipv6_drop: bool,
    nft_table: str = "setip_geoip",
    already_collapsed: bool = False,
    extra_v6=None,
) -> str:
    if not fw_enabled or not fw_rules or not detected_ports:
        return ""

    covered_rules = []
    for _, nets, ports, _ in fw_rules:
        ssh_ports_in_rule = sorted(
            (p for p in detected_ports if _port_in_specs(p, ports)),
            key=int,
        )
        if ssh_ports_in_rule:
            if already_collapsed:
                collapsed_cidrs = [str(n) for n in nets]
            else:
                collapsed_cidrs = [str(n) for n in ipaddress.collapse_addresses(nets)]
            covered_rules.append(
                {
                    "ports": ssh_ports_in_rule,
                    "cidrs": collapsed_cidrs,
                }
            )

    if not covered_rules:
        return ""

    covered_rules.sort(
        key=lambda item: ([int(p) for p in item["ports"]], item["cidrs"])
    )
    if already_collapsed:
        norm_extra_v4 = list(extra_v4)
        norm_extra_v6 = list(extra_v6 or ())
    else:
        norm_extra_v4 = list(ipaddress.collapse_addresses(extra_v4))
        norm_extra_v6 = list(ipaddress.collapse_addresses(extra_v6 or ()))

    payload = {
        "nft_table": nft_table,
        "fw_enabled": bool(fw_enabled),
        "local_allow": bool(local_allow),
        "local_v4": [str(n) for n in LOCAL_V4_NETS] if local_allow else [],
        "local_v6": [str(n) for n in LOCAL_V6_NETS] if local_allow else [],
        "ipv6_drop": bool(ipv6_drop),
        "extra_v4": sorted(str(n) for n in norm_extra_v4),
        "rules": covered_rules,
    }
    if norm_extra_v6:
        payload["extra_v6"] = sorted(str(n) for n in norm_extra_v6)
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def write_meta_tsv(out_meta_tsv: Path, meta: dict):
    cols = []
    for key in META_TSV_FIELDS:
        val = meta.get(key, "")
        text = "" if val is None else str(val)
        text = CTRL_CHARS_RE.sub(" ", text)
        cols.append(text)
    _atomic_write_text(out_meta_tsv, "\t".join(cols) + "\n")


def parse_ip_unwrap(raw_ip: str):
    cleaned = _strip_ipv6_zone(raw_ip)
    addr = ipaddress.ip_address(cleaned)
    mapped_from = ""
    if addr.version == 6 and addr.ipv4_mapped is not None:
        mapped_from = str(addr)
        addr = addr.ipv4_mapped
    return addr, mapped_from


def check_ip_in_shorts(addr, src: Path, shorts, short_status_map=None):
    if addr.version != 4:
        return False, [], []
    matched_shorts = []
    missing_files = []
    for s in shorts:
        file_key = SHORT_TO_CODE[s]
        if short_status_map is not None and s in short_status_map:
            hit, is_missing = short_status_map[s]
            if is_missing:
                missing_files.append(f"{file_key}.txt")
            elif hit:
                matched_shorts.append(s)
            continue
        p = src / f"{file_key}.txt"
        if not p.is_file():
            missing_files.append(f"{file_key}.txt")
            continue
        try:
            hit = ip_in_file_nets(addr, p, warn_invalid=False)
        except (OSError, UnicodeDecodeError) as exc:
            raise SystemExit(f"读取本地 IP 缓存文件失败 ({p}): {exc}")
        if hit:
            matched_shorts.append(s)
    return bool(matched_shorts), matched_shorts, missing_files


def run_lookup_ip_province_mode():
    raw_ip = os.environ.get("TEST_IP", "").strip()
    if not raw_ip:
        return
    try:
        addr, _ = parse_ip_unwrap(raw_ip)
    except ValueError:
        return

    if is_local_ip(addr):
        print("内网")
        return

    if is_special_ip(addr):
        print("特殊/保留地址")
        return

    if addr.version == 6:
        print("IPv6")
        return

    src_str = os.environ.get("SRC_DIR", "").strip()
    if not src_str:
        return
    src = Path(src_str)
    if not src.is_dir():
        return
    _validate_src_geoip_invariants(src)

    scanned_prov_codes = set()
    for code, name, short in PROVINCES:
        p = src / f"{code}.txt"
        if not p.is_file():
            continue
        try:
            hit = ip_in_file_nets(addr, p, warn_invalid=False)
        except (OSError, UnicodeDecodeError):
            continue
        scanned_prov_codes.add(code)
        if hit:
            print(f"{name}({short})")
            return

    has_china = False
    p_china = src / "china.txt"
    if p_china.is_file():
        try:
            hit_china = ip_in_file_nets(addr, p_china, warn_invalid=False)
            has_china = True
            if hit_china:
                print("中国大陆")
                return
        except (OSError, UnicodeDecodeError):
            pass

    has_cn = False
    p_cn = src / "cn.txt"
    if p_cn.is_file():
        try:
            hit_cn = ip_in_file_nets(addr, p_cn, warn_invalid=False)
            has_cn = True
            if hit_cn:
                print("中国含港澳台")
                return
        except (OSError, UnicodeDecodeError):
            pass

    if has_cn or (
        has_china and {"710000", "810000", "820000"}.issubset(scanned_prov_codes)
    ):
        print("海外")


def run_test_ip_mode():
    raw_ip = os.environ.get("TEST_IP", "").strip()
    if not raw_ip:
        raise SystemExit("请提供要测试的 IP 地址 (TEST_IP)")
    try:
        addr, mapped_from = parse_ip_unwrap(raw_ip)
    except ValueError:
        raise SystemExit(f"无效的 IP 地址: {raw_ip}")

    raw_port = os.environ.get("TEST_PORT", "").strip()
    test_port = parse_port(raw_port, "测试端口") if raw_port else ""

    src_str = os.environ.get("SRC_DIR", "").strip()
    src = Path(src_str) if src_str else Path(".")
    fw_enabled = parse_yes_no_env("ENABLE_FW", "yes")
    npm_enabled = parse_yes_no_env("ENABLE_NPM", "no")
    npm_all_provinces = parse_yes_no_env("NPM_ALL_PROVINCES", "yes")
    local_allow = parse_yes_no_env("LOCAL_ALLOW", "yes")
    ipv6_drop = parse_ipv6_mode_env("drop")

    extra_v4, extra_v6 = parse_extra_allow_v4_v6(os.environ.get("EXTRA_ALLOW", ""))
    parsed_fw_entries, parsed_npm_entries = parse_rules_entries(
        os.environ.get("RULES_STR", "")
    )
    detected_ssh_ports = get_detected_ssh_ports(parse_ssh_env()[1])

    in_local = is_local_ip(addr)
    in_special = is_special_ip(addr)
    in_extra = (
        ((addr.version == 4) and _ip_in_v4_nets(addr, extra_v4))
        or ((addr.version == 6) and _ip_in_v6_nets(addr, extra_v6))
    )

    total_provs = len(PROVINCES)
    matched_provinces = []
    cached_prov_count = 0
    scanned_prov_codes = set()
    in_china = False
    in_cn = False
    has_china = False
    has_cn = False
    short_status_map = {}

    if addr.version == 4 and src.is_dir():
        _validate_src_geoip_invariants(src)
        for code, name, short in PROVINCES:
            p = src / f"{code}.txt"
            if not p.is_file():
                short_status_map[short] = (False, True)
                continue
            try:
                hit = ip_in_file_nets(addr, p, warn_invalid=False)
            except (OSError, UnicodeDecodeError) as exc:
                raise SystemExit(f"读取本地 IP 缓存文件失败 ({p}): {exc}")
            cached_prov_count += 1
            scanned_prov_codes.add(code)
            short_status_map[short] = (hit, False)
            if hit:
                matched_provinces.append((name, short))

        p_china = src / "china.txt"
        if p_china.is_file():
            try:
                in_china = ip_in_file_nets(addr, p_china, warn_invalid=False)
            except (OSError, UnicodeDecodeError) as exc:
                raise SystemExit(f"读取本地 IP 缓存文件失败 ({p_china}): {exc}")
            has_china = True
            short_status_map["china"] = (in_china, False)
        else:
            short_status_map["china"] = (False, True)

        p_cn = src / "cn.txt"
        if p_cn.is_file():
            try:
                in_cn = ip_in_file_nets(addr, p_cn, warn_invalid=False)
            except (OSError, UnicodeDecodeError) as exc:
                raise SystemExit(f"读取本地 IP 缓存文件失败 ({p_cn}): {exc}")
            has_cn = True
            short_status_map["cn"] = (in_cn, False)
        else:
            short_status_map["cn"] = (False, True)

    if in_local:
        geo_label = "内网/本地地址"
    elif in_special:
        geo_label = "特殊/保留地址"
    elif addr.version == 6:
        geo_label = "公网 IPv6（GeoIP 名单仅含 IPv4）"
    else:
        geo_parts = []
        if matched_provinces:
            geo_parts.append(
                " / ".join(f"{name}({short})" for name, short in matched_provinces)
            )
        if in_china:
            geo_parts.append("中国大陆(china)")
        elif in_cn:
            geo_parts.append("中国含港澳台(cn)")

        if geo_parts:
            geo_label = "，".join(geo_parts)
            if (
                not matched_provinces
                and (in_china or in_cn)
                and cached_prov_count < total_provs
            ):
                geo_label += (
                    f"（本地已缓存 {cached_prov_count}/{total_provs} 省，未缓存省份未细分）"
                )
        elif has_cn or (
            has_china
            and {"710000", "810000", "820000"}.issubset(scanned_prov_codes)
        ):
            geo_label = "海外"
        elif has_china:
            geo_label = (
                f"非中国大陆（缺少 cn.txt，已缓存 {cached_prov_count}/{total_provs} 省，"
                f"无法区分港澳台与海外）"
            )
        elif cached_prov_count > 0:
            geo_label = (
                f"未知（仅缓存 {cached_prov_count}/{total_provs} 省，缺少 china.txt / cn.txt）"
            )
        else:
            geo_label = "未知（未在本地缓存目录找到 IP 名单文件）"

    def find_fw_rule_for_port(port_or_spec: str):
        for _, norm_ports, shorts in parsed_fw_entries:
            if _port_in_specs(port_or_spec, norm_ports):
                return shorts
        return None

    def eval_fw_port(port: str):
        if not fw_enabled:
            return "ALLOW", "防火墙已关闭"
        shorts = find_fw_rule_for_port(port)
        if shorts is None:
            return "ALLOW", "端口未配置防火墙地区限制（默认放行）"
        if local_allow and in_local:
            return "ALLOW", "命中内网放行规则"
        if in_extra:
            return "ALLOW", "命中额外白名单"
        if addr.version == 6:
            if ipv6_drop:
                return "DROP", "IPv6 已拦截"
            return "ALLOW", "IPv6 未拦截"
        region_desc = "+".join(f"{SHORT_TO_NAME[s]}({s})" for s in shorts)
        matched, matched_shorts, missing_files = check_ip_in_shorts(
            addr,
            src,
            shorts,
            short_status_map=short_status_map if short_status_map else None,
        )
        if matched:
            hit_desc = "+".join(f"{SHORT_TO_NAME[s]}({s})" for s in matched_shorts)
            return "ALLOW", f"命中允许地区 {hit_desc}（规则: {region_desc}）"
        if missing_files:
            return (
                "UNKNOWN",
                f"无法确定允许地区 {region_desc}（本地缺少名单文件: {', '.join(missing_files)}，请先执行 setip apply 同步缓存）",
            )
        return "DROP", f"不在允许地区 {region_desc} 内"

    def eval_npm_group(shorts):
        if in_extra:
            return "ALLOW", "命中额外白名单"
        if addr.version == 6:
            return "DROP", "仅放行 IPv4"
        region_desc = "+".join(f"{SHORT_TO_NAME[s]}({s})" for s in shorts)
        matched, matched_shorts, missing_files = check_ip_in_shorts(
            addr,
            src,
            shorts,
            short_status_map=short_status_map if short_status_map else None,
        )
        if matched:
            hit_desc = "+".join(f"{SHORT_TO_NAME[s]}({s})" for s in matched_shorts)
            return "ALLOW", f"命中 {hit_desc}（规则: {region_desc}）"
        if missing_files:
            return (
                "UNKNOWN",
                f"无法确定 {region_desc}（本地缺少名单文件: {', '.join(missing_files)}，请先执行 setip apply --npm 同步缓存）",
            )
        return "DROP", f"未命中 {region_desc}"

    ip_display = f"{addr} (由 {mapped_from} 解包)" if mapped_from else str(addr)
    print(f"测试 IP    : {ip_display}")
    print(f"归属地区   : {geo_label}")
    print(f"内网/本地  : {'是' if in_local else '否'}（{'放行' if local_allow else '不放行'}）")
    print(f"额外白名单 : {'命中' if in_extra else '未命中'}")

    print("\n[防火墙端口判定]")
    if test_port:
        verdict, reason = eval_fw_port(test_port)
        ssh_tag = " [SSH]" if _port_in_specs(test_port, detected_ssh_ports) else ""
        print(f"  端口 {test_port}{ssh_tag}: {verdict} — {reason}")
    else:
        if not fw_enabled:
            print("  防火墙已关闭，所有端口默认 ALLOW")
        elif not parsed_fw_entries:
            print("  未配置防火墙端口规则，所有端口默认 ALLOW")
        else:
            for _, norm_ports, _ in parsed_fw_entries:
                for p in norm_ports:
                    verdict, reason = eval_fw_port(p)
                    ssh_tag = (
                        " [SSH]"
                        if any(_port_in_specs(sp, [p]) for sp in detected_ssh_ports)
                        else ""
                    )
                    print(f"  端口 {p}{ssh_tag}: {verdict} — {reason}")
            print("  其余未配置端口: ALLOW — 默认放行")

    print("\n[NPM 地区规则判定]")
    if not npm_enabled:
        if parsed_npm_entries:
            print(f"  NPM 规则未启用（已配置 {len(parsed_npm_entries)} 个自定义组）")
        else:
            print("  NPM 规则未启用")
    else:
        for builtin_name, builtin_shorts in (("china", ["china"]), ("cn", ["cn"])):
            verdict, reason = eval_npm_group(builtin_shorts)
            print(f"  {builtin_name}.conf: {verdict} — {reason}")
        for conf_name, shorts in parsed_npm_entries:
            verdict, reason = eval_npm_group(shorts)
            print(f"  {conf_name}.conf: {verdict} — {reason}")
        if npm_all_provinces:
            missing_prov_count = total_provs - cached_prov_count
            if in_extra:
                print("  单省规则 (34省): 全部 ALLOW — 命中额外白名单")
            elif addr.version == 6:
                print("  单省规则 (34省): 全部 DROP — 仅放行 IPv4")
            elif matched_provinces:
                hits = ", ".join(
                    f"{short}.conf({name})" for name, short in matched_provinces
                )
                if missing_prov_count > 0:
                    print(
                        f"  单省规则 (34省): {hits} 为 ALLOW（另有 {missing_prov_count}/{total_provs} 省缺少缓存为 UNKNOWN，其余已缓存单省为 DROP）"
                    )
                else:
                    print(f"  单省规则 (34省): {hits} 为 ALLOW，其余单省为 DROP")
            elif missing_prov_count > 0:
                print(
                    f"  单省规则 (34省): UNKNOWN — 本地已缓存 {cached_prov_count}/{total_provs} 省（缺少 {missing_prov_count} 个省级名单文件，请先执行 setip apply --npm 同步缓存）"
                )
            else:
                print("  单省规则 (34省): 全部 DROP — 未命中任何省级名单")


def _probe_err(msg: str):
    clean = str(msg).replace("\r", " ").replace("\n", " ").strip()
    print(f"ERR|{clean}", flush=True)
    raise SystemExit(1)


def run_probe_dns_mode():
    host = os.environ.get("PROBE_HOST", "").strip()
    if not host or any(c.isspace() for c in host):
        _probe_err(f"无效的目标主机: {host!r}")

    timeout = _parse_positive_timeout("PROBE_TIMEOUT", 3.0)

    # Direct IP literal check
    try:
        addr = ipaddress.ip_address(host)
    except ValueError:
        addr = None

    if addr is not None:
        if addr.version != 4:
            _probe_err(
                f"仅支持 IPv4 地址或可解析为 IPv4 的域名，不支持 IPv6: {host}"
            )
        try:
            valid_ip = _validate_pf_ipv4(addr, "端口转发目标")
        except SystemExit as exc:
            _probe_err(exc)
        print(f"OK|{valid_ip}|1", flush=True)
        return

    try:
        norm = normalize_domain(host, strict=True)
    except ValueError as exc:
        _probe_err(f"无效的目标域名 {host!r}: {exc}")

    try:
        mock_dns_map = load_mock_dns_map()
    except SystemExit as exc:
        _probe_err(exc)

    if norm in mock_dns_map:
        raw_ips = mock_dns_map[norm]
        if not raw_ips:
            _probe_err(f"Mock DNS ({host}) 未返回任何 IPv4 A 记录")
        valid_ips, rejected = _filter_valid_pf_ipv4s(raw_ips, f"Mock DNS ({host})")
        if not valid_ips:
            _probe_err("; ".join(rejected) if rejected else f"Mock DNS ({host}) 无有效转发 IP")
        print(f"OK|{valid_ips[0]}|{len(valid_ips)}", flush=True)
        return

    try:
        raw_ips = _getaddrinfo_ipv4_timeout(norm, timeout)
    except TimeoutError:
        _probe_err(f"域名 {host} DNS 解析超时（>{timeout:g}s）")
    except (OSError, ValueError) as exc:
        _probe_err(f"域名 {host} DNS 解析失败: {exc}")

    if not raw_ips:
        _probe_err(f"域名 {host} 未返回任何 IPv4 A 记录")

    valid_ips, rejected = _filter_valid_pf_ipv4s(raw_ips, f"域名 {host}")
    if not valid_ips:
        detail = "; ".join(rejected) if rejected else "未返回有效单播 IPv4 A 记录"
        _probe_err(detail)

    print(f"OK|{valid_ips[0]}|{len(valid_ips)}", flush=True)


def _load_mock_tcp_probe_map():
    raw = os.environ.get("SETIP_MOCK_TCP_PROBE", "").strip()
    result = {}
    if not raw:
        return result
    for item in raw.split(","):
        entry = item.strip()
        if not entry or "=" not in entry:
            continue
        k, v = entry.split("=", 1)
        k = k.strip()
        v = v.strip().lower()
        if k and v:
            result[k] = v
    return result


def _probe_tcp_endpoint(ip_str: str, port: int, timeout: float, mock_tcp_map):
    key = f"{ip_str}:{port}"
    if key in mock_tcp_map:
        val = mock_tcp_map[key]
        if val == "timeout":
            return "timeout", "-"
        if val == "refused":
            return "refused", "-"
        if val == "reserved":
            return "reserved", "-"
        if val == "ok":
            return "ok", "1"
        cleaned = val[:-2].strip() if val.endswith("ms") else val
        try:
            ms_val = max(0, int(round(float(cleaned))))
            return "ok", str(ms_val)
        except ValueError:
            return "timeout", "-"

    try:
        probe_addr = ipaddress.ip_address(ip_str)
        if probe_addr.version == 4 and (
            probe_addr.is_reserved
            or any(probe_addr in dn for dn in DOC_AND_BENCH_V4_NETS)
        ):
            return "reserved", "-"
    except ValueError:
        return "invalid", "-"

    t0 = time.monotonic()
    try:
        with socket.create_connection((ip_str, port), timeout=timeout):
            elapsed_ms = max(0, int(round((time.monotonic() - t0) * 1000)))
            return "ok", str(elapsed_ms)
    except (socket.timeout, TimeoutError):
        return "timeout", "-"
    except ConnectionRefusedError:
        return "refused", "-"
    except OSError as exc:
        if getattr(exc, "errno", None) == errno.ECONNREFUSED:
            return "refused", "-"
        return "timeout", "-"


def run_doctor_probe_mode():
    pf_rules_str = os.environ.get("PF_RULES_STR", "")
    pf_dns_cache_file = os.environ.get("PF_DNS_CACHE_FILE", "").strip()
    cached_dns_map = load_json_dict(pf_dns_cache_file)
    mock_dns_map = load_mock_dns_map()
    mock_tcp_map = _load_mock_tcp_probe_map()

    timeout = _parse_positive_timeout("SETIP_DOCTOR_TIMEOUT", 2.0)

    run_dns_cache = {}
    for line in pf_rules_str.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        try:
            parsed = _parse_pf_rule_entry(line)
        except SystemExit as exc:
            parts = [CTRL_CHARS_RE.sub(" ", p).strip() for p in line.split("|")]
            raw_lp = (parts[0] if len(parts) > 0 else "") or "-"
            raw_th = (parts[1] if len(parts) > 1 else "") or "-"
            raw_tp = (parts[2] if len(parts) > 2 else "") or "-"
            raw_pr = (parts[3].lower() if len(parts) > 3 else "") or "-"
            raw_lb = (
                (parts[4] if len(parts) > 4 else "")
                or CTRL_CHARS_RE.sub(" ", str(exc)).strip()
                or "-"
            )
            print(
                f"{raw_lp}\t{raw_pr}\t{raw_th}\t-\t{raw_tp}\t{raw_lb}\t-\tinvalid\t-",
                flush=True,
            )
            continue
        if parsed["state"] == "off":
            continue

        lport_spec = parsed["lport"]
        proto = parsed["proto"]
        thost = parsed["thost"]
        tport_spec = parsed["tport"]
        label = CTRL_CHARS_RE.sub(" ", parsed["name"]).strip() or f"pf_{lport_spec}"

        if not parsed["is_domain"]:
            dns_ok = True
            resolved_ip = parsed["literal_ip"]
            drift_str = "-"
        else:
            dom = parsed["domain_key"]
            cached_raw = cached_dns_map.get(dom, "").strip()
            if dom not in run_dns_cache:
                try:
                    if dom in mock_dns_map:
                        raw_ips = mock_dns_map[dom]
                        ctx = f"Mock DNS ({thost})"
                    else:
                        raw_ips = _getaddrinfo_ipv4_timeout(dom, timeout)
                        ctx = f"域名 {thost}"
                    if not raw_ips:
                        raise OSError("未返回任何 IPv4 A 记录")
                    valid_ips, _ = _filter_valid_pf_ipv4s(raw_ips, ctx)
                    if not valid_ips:
                        raise OSError("未返回有效单播 IPv4 A 记录")
                    chosen = _select_sticky_pf_ip(valid_ips, cached_raw)
                    run_dns_cache[dom] = (True, chosen)
                except (OSError, TimeoutError, ValueError):
                    run_dns_cache[dom] = (False, "")

            dns_ok, resolved_ip = run_dns_cache[dom]
            if not dns_ok:
                resolved_ip = "-"
                drift_str = f"{cached_raw}->fail" if cached_raw else "-"
            elif cached_raw and cached_raw != resolved_ip:
                drift_str = f"{cached_raw}->{resolved_ip}"
            else:
                drift_str = "-"

        if not dns_ok:
            status = "dns_fail"
            latency_ms = "-"
        elif proto == "udp":
            status = "udp_skip"
            latency_ms = "-"
        else:
            status, latency_ms = _probe_tcp_endpoint(
                resolved_ip, parsed["t_start"], timeout, mock_tcp_map
            )

        print(
            f"{lport_spec}\t{proto}\t{thost}\t{resolved_ip}\t{tport_spec}\t{label}\t{drift_str}\t{status}\t{latency_ms}",
            flush=True,
        )


def run_generate_mode():
    pf_only = os.environ.get("PF_ONLY", "0").strip() == "1"
    validate_rules_syntax = (
        os.environ.get("VALIDATE_RULES_SYNTAX", "0").strip() == "1"
    )
    force = os.environ.get("SETIP_FORCE", "0").strip() == "1"
    fw_enabled = parse_yes_no_env("ENABLE_FW", "yes")
    npm_enabled = parse_yes_no_env("ENABLE_NPM", "no")
    npm_all_provinces = parse_yes_no_env("NPM_ALL_PROVINCES", "yes")
    npm_cf_realip = parse_yes_no_env("NPM_CF_REALIP", "no")
    pf_enabled = parse_yes_no_env("ENABLE_PF", "yes")
    local_allow = parse_yes_no_env("LOCAL_ALLOW", "yes")
    ipv6_drop = parse_ipv6_mode_env("drop")

    nft_table = validate_nft_table_name(
        os.environ.get("NFT_TABLE", "setip_geoip").strip() or "setip_geoip",
        "NFT_TABLE",
    )
    pf_nft_table = validate_nft_table_name(
        os.environ.get("PF_NFT_TABLE", "setip_forward").strip() or "setip_forward",
        "PF_NFT_TABLE",
    )
    pf_connmark = validate_hex_mark(
        os.environ.get("PF_CONNMARK", "0x5e710000").strip() or "0x5e710000",
        "PF_CONNMARK",
    )
    pf_connmark_mask = validate_hex_mark(
        os.environ.get("PF_CONNMARK_MASK", "0xffff0000").strip() or "0xffff0000",
        "PF_CONNMARK_MASK",
    )
    validate_connmark_pair(pf_connmark, pf_connmark_mask)

    out_meta_str = os.environ.get("OUT_META", "").strip()
    out_meta_tsv_str = os.environ.get("OUT_META_TSV", "").strip()
    out_nft_str = os.environ.get("OUT_NFT", "").strip()
    out_pf_nft_str = os.environ.get("OUT_PF_NFT", "").strip()
    out_pf_dns_state_str = os.environ.get("OUT_PF_DNS_STATE", "").strip()
    pf_dns_cache_file = os.environ.get("PF_DNS_CACHE_FILE", "").strip()

    fw_rules = []
    npm_rules = []
    npm_generated = []
    all_fw_ports = []
    ssh_port_covered = False
    ssh_risk = "none"
    ssh_client_ip = ""
    ssh_server_port = ""
    ssh_policy_hash = ""

    # 1. GeoIP Firewall + NPM Generation (skipped in PF_ONLY mode; optional syntax check)
    if not pf_only:
        src = Path(os.environ.get("SRC_DIR", ""))
        if (fw_enabled or npm_enabled) and src.is_dir():
            _validate_src_geoip_invariants(src)
        gen_npm_str = os.environ.get("GEN_NPM", "").strip()
        if npm_enabled and not gen_npm_str:
            raise SystemExit("ENABLE_NPM=yes 时必须提供 GEN_NPM 输出目录")
        gen_npm = Path(gen_npm_str) if gen_npm_str else None

        extra_v4, extra_v6 = parse_extra_allow_v4_v6(
            os.environ.get("EXTRA_ALLOW", "")
        )
        parsed_fw_entries, parsed_npm_entries = parse_rules_entries(
            os.environ.get("RULES_STR", "")
        )

        region_to_set_name = {}
        for idx, norm_ports, shorts in parsed_fw_entries:
            if fw_enabled:
                nets = load_and_collapse(src, shorts)
                region_key = tuple(sorted(shorts))
                set_name = region_to_set_name.get(region_key)
                if set_name is None:
                    set_name = f"fw_{idx}"
                    region_to_set_name[region_key] = set_name
                fw_rules.append((set_name, nets, norm_ports, shorts))

        for target, shorts in parsed_npm_entries:
            if npm_enabled:
                nets = load_and_collapse(src, shorts)
                npm_rules.append((target, nets, shorts))

        # Pre-load/validate all GeoIP and Cloudflare nets before writing any .conf file
        if npm_enabled:
            npm_tasks = [
                ("china", load_and_collapse(src, ["china"]), "[中国大陆]"),
                ("cn", load_and_collapse(src, ["cn"]), "[中国含港澳台]"),
            ]
            if npm_all_provinces:
                for code, name, short in PROVINCES:
                    prov_file = src / f"{code}.txt"
                    if not prov_file.exists():
                        raise SystemExit(
                            f"NPM_ALL_PROVINCES=yes 模式下缺少省份名单文件：{prov_file}（{name}/{short}），中止生成以防止误删已有规则"
                        )
                    npm_tasks.append(
                        (short, load_and_collapse(src, [short]), f"[{name}]")
                    )
            for conf_name, nets, shorts in npm_rules:
                label = "+".join(f"{SHORT_TO_NAME[s]}({s})" for s in shorts)
                npm_tasks.append((conf_name, nets, f"[组合: {label}]"))

            all_cf_nets = load_and_collapse_cf_ips(src) if npm_cf_realip else None

            gen_npm.mkdir(parents=True, exist_ok=True)
            generated_set = set()
            for conf_name, nets, desc in npm_tasks:
                write_nginx_conf(
                    gen_npm, conf_name, nets, extra_v4, desc, extra_v6=extra_v6
                )
                fname = f"{conf_name}.conf"
                if fname not in generated_set:
                    generated_set.add(fname)
                    npm_generated.append(fname)
            if all_cf_nets is not None:
                write_cloudflare_realip_conf(gen_npm, all_cf_nets)
                if "cloudflare-realip.conf" not in generated_set:
                    generated_set.add("cloudflare-realip.conf")
                    npm_generated.append("cloudflare-realip.conf")

        # Generate GeoIP nftables table body
        all_fw_ports = [p for _, _, ps, _ in fw_rules for p in ps]
        if fw_enabled and fw_rules and out_nft_str:
            write_geoip_nft(
                Path(out_nft_str),
                nft_table,
                fw_rules,
                extra_v4,
                local_allow,
                ipv6_drop,
                all_fw_ports,
                extra_v6=extra_v6,
            )

        # SSH lockout risk analysis & policy hash
        (
            ssh_port_covered,
            ssh_risk,
            ssh_client_ip,
            ssh_server_port,
        ) = analyze_ssh_lockout(
            fw_enabled,
            fw_rules,
            all_fw_ports,
            extra_v4,
            local_allow,
            ipv6_drop,
            extra_v6=extra_v6,
        )
        if ssh_port_covered:
            detected_ssh_ports = get_detected_ssh_ports(ssh_server_port)
            ssh_policy_hash = compute_ssh_policy_hash(
                fw_enabled,
                fw_rules,
                detected_ssh_ports,
                extra_v4,
                local_allow,
                ipv6_drop,
                nft_table=nft_table,
                already_collapsed=True,
                extra_v6=extra_v6,
            )
    elif validate_rules_syntax:
        parse_extra_allow_v4_v6(os.environ.get("EXTRA_ALLOW", ""))
        parse_rules_entries(os.environ.get("RULES_STR", ""))

    # 2. Port Forwarding (always runs when ENABLE_PF == "yes")
    cached_dns_map = load_json_dict(pf_dns_cache_file)
    mock_dns_map = load_mock_dns_map()
    pf_rules = []
    pf_dns_map = {}

    if pf_enabled:
        detected_ssh_ports = get_detected_ssh_ports(
            ssh_server_port or parse_ssh_env()[1]
        )
        pf_rules, pf_dns_map = parse_and_resolve_pf_rules(
            os.environ.get("PF_RULES_STR", ""),
            mock_dns_map,
            cached_dns_map,
            detected_ssh_ports=detected_ssh_ports,
            force=force,
        )
        if pf_rules and out_pf_nft_str:
            write_pf_nft(
                Path(out_pf_nft_str),
                pf_nft_table,
                pf_rules,
                pf_connmark=pf_connmark,
                pf_connmark_mask=pf_connmark_mask,
            )

    pf_dns_changed = pf_dns_map != cached_dns_map
    diff_items = []
    for k in sorted(set(cached_dns_map.keys()) | set(pf_dns_map.keys())):
        ov = cached_dns_map.get(k, "").strip()
        nv = pf_dns_map.get(k, "").strip()
        if ov != nv:
            if ov and nv:
                diff_items.append(f"{k}:{ov}->{nv}")
            elif nv:
                diff_items.append(f"{k}:new={nv}")
            else:
                diff_items.append(f"{k}:removed")
    pf_dns_diff = " ".join(diff_items)

    stale_udp_items = []
    for r in pf_rules:
        if not r["is_domain"] or "udp" not in r["protos"]:
            continue
        old_ip = cached_dns_map.get(r["domain_key"], "").strip()
        if old_ip and old_ip != r["resolved_ip"]:
            stale_udp_items.append(f"{r['lport']}|{old_ip}")
    pf_stale_udp = " ".join(stale_udp_items)

    if out_pf_dns_state_str:
        out_pf_dns_path = Path(out_pf_dns_state_str)
        _atomic_write_text(
            out_pf_dns_path,
            json.dumps(pf_dns_map, ensure_ascii=False, indent=2, sort_keys=True)
            + "\n",
        )

    # 3. Metadata JSON & optional TSV
    meta = {
        "fw_rule_count": len(fw_rules),
        "npm_rule_count": len(npm_rules),
        "npm_file_count": len(npm_generated),
        "pf_rule_count": len(pf_rules),
        "pf_domain_count": len(pf_dns_map),
        "pf_dns_changed": pf_dns_changed,
        "all_fw_ports": all_fw_ports,
        "ssh_port_covered": ssh_port_covered,
        "ssh_risk": ssh_risk,
        "ssh_client_ip": ssh_client_ip,
        "ssh_server_port": ssh_server_port,
        "ssh_client_unknown": bool(ssh_port_covered and not ssh_client_ip),
        "ssh_policy_hash": ssh_policy_hash,
        "pf_dns_diff": pf_dns_diff,
        "pf_stale_udp": pf_stale_udp,
    }
    if out_meta_str:
        out_meta_path = Path(out_meta_str)
        _atomic_write_text(out_meta_path, json.dumps(meta, ensure_ascii=False))
    if out_meta_tsv_str:
        write_meta_tsv(Path(out_meta_tsv_str), meta)

    if pf_only:
        if pf_dns_changed:
            print(
                f"[OK] 端口转发域名解析已更新：转发规则 {len(pf_rules)} 条，域名目标 {len(pf_dns_map)} 个"
            )
    else:
        print(
            f"[OK] 解析完成：防火墙规则 {len(fw_rules)} 条，端口转发规则 {len(pf_rules)} 条，"
            f"NPM 自定义组合 {len(npm_rules)} 个，生成 NPM 文件 {len(npm_generated)} 个"
        )


def main():
    mode = (
        os.environ.get("SETIP_ENGINE_MODE", "generate").strip().lower()
        or "generate"
    )
    if mode == "generate":
        run_generate_mode()
    elif mode == "test_ip":
        run_test_ip_mode()
    elif mode == "lookup_ip_province":
        run_lookup_ip_province_mode()
    elif mode == "probe_dns":
        run_probe_dns_mode()
    elif mode == "doctor_probe":
        run_doctor_probe_mode()
    else:
        raise SystemExit(f"未知的 SETIP_ENGINE_MODE: {mode}")


if __name__ == "__main__":
    main()
