import ipaddress
import json
import os
import re
import socket
import sys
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
    {"china", "cn", "allow"}
    | set(SHORT_TO_CODE.keys())
    | set(CODE_TO_SHORT.keys())
)

ASCII_DIGITS_RE = re.compile(r"[0-9]+", re.ASCII)
STRICT_PORT_RE = re.compile(r"[1-9][0-9]{0,4}", re.ASCII)
PROVINCE_NUM_RE = re.compile(r"0*([1-9]|[12][0-9]|3[0-4])", re.ASCII)
NFT_IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,63}", re.ASCII)
HEX_MARK_RE = re.compile(r"0[xX][0-9a-fA-F]{1,8}", re.ASCII)
NPM_GROUP_RE = re.compile(r"[A-Za-z0-9_-]+", re.ASCII)
LIST_SPLIT_RE = re.compile(r"[\s,，、;；]+")

LOCAL_V4_NETS = [
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
]
LOCAL_V6_NETS = [
    ipaddress.ip_network("::1/128"),
    ipaddress.ip_network("fe80::/10"),
    ipaddress.ip_network("fc00::/7"),
]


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


def parse_port(tok: str, label: str = "端口") -> str:
    t = tok.strip()
    if not STRICT_PORT_RE.fullmatch(t):
        raise SystemExit(f"无效的{label}（须为无前导零的 1-65535 纯数字）: {tok}")
    val = int(t)
    if val < 1 or val > 65535:
        raise SystemExit(f"{label}超出范围 (1-65535): {tok}")
    return str(val)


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


def load_and_collapse(src: Path, shorts):
    nets = []
    for s in shorts:
        file_key = SHORT_TO_CODE[s]
        p = src / f"{file_key}.txt"
        if not p.exists():
            raise SystemExit(f"缺少名单文件：{p}")
        region_nets = []
        with open(p, encoding="utf-8-sig") as f:
            for lineno, line in enumerate(f, start=1):
                v = line.split("#", 1)[0].strip()
                if not v:
                    continue
                try:
                    n = ipaddress.ip_network(v, strict=False)
                except ValueError:
                    print(
                        f"[WARN] 名单文件 {p.name} 第 {lineno} 行存在无效网段，已跳过: {v}",
                        file=sys.stderr,
                    )
                    continue
                if n.version == 4:
                    region_nets.append(n)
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
    return collapsed


def parse_extra_allow(extra_str: str):
    extra_v4 = []
    raw = extra_str.strip()
    if not raw:
        return extra_v4
    for tok in LIST_SPLIT_RE.split(raw):
        if not tok:
            continue
        try:
            net = ipaddress.ip_network(tok, strict=False)
        except ValueError:
            raise SystemExit(f"EXTRA_ALLOW 包含无效地址: {tok}")
        if net.version != 4:
            raise SystemExit(f"EXTRA_ALLOW 仅支持 IPv4 地址/CIDR，不支持 IPv6: {tok}")
        extra_v4.append(net)
    return list(ipaddress.collapse_addresses(extra_v4))


def write_nginx_conf(gen_npm: Path, name: str, nets, extra_v4, desc: str = ""):
    with open(gen_npm / f"{name}.conf", "w", encoding="utf-8", newline="\n") as f:
        f.write(f"# GeoIP: {name} {desc} (collapsed: {len(nets)} CIDRs)\n")
        for n in extra_v4:
            f.write(f"allow {n};\n")
        for n in nets:
            f.write(f"allow {n};\n")
        f.write("deny all;\n")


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
):
    out_nft.parent.mkdir(parents=True, exist_ok=True)
    with open(out_nft, "w", encoding="utf-8", newline="\n") as f:
        f.write(f"table inet {nft_table} {{\n")
        for set_name, nets, _, _ in fw_rules:
            if not nets:
                continue
            f.write(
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
            f.write(
                f"    set extra {{\n"
                f"        type ipv4_addr\n"
                f"        flags interval\n"
                f"        auto-merge\n"
                f"        elements = {{\n"
                f"            {fmt_elements(extra_v4)}\n"
                f"        }}\n"
                f"    }}\n"
            )
        f.write("    chain prerouting {\n")
        f.write("        type filter hook prerouting priority -150; policy accept;\n")
        f.write("        ct state established,related accept\n")
        f.write('        iifname "lo" accept\n')
        f.write("        fib daddr type != local accept\n")
        if local_allow:
            f.write(
                "        ip saddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept\n"
            )
            if ipv6_drop:
                f.write("        ip6 saddr { ::1/128, fe80::/10, fc00::/7 } accept\n")
        if extra_v4:
            f.write("        ip saddr @extra accept\n")
        for proto in ("tcp", "udp"):
            for set_name, nets, ports, _ in fw_rules:
                if not nets:
                    continue
                f.write(
                    f"        {proto} dport {port_expr(ports)} ip saddr != @{set_name} drop\n"
                )
            if ipv6_drop and all_ports:
                f.write(
                    f"        meta nfproto ipv6 {proto} dport {port_expr(all_ports)} drop\n"
                )
        f.write("    }\n")
        f.write("}\n")


def normalize_domain(host: str) -> str:
    return host.strip().rstrip(".").lower()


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
                nk = normalize_domain(str(k))
                if nk:
                    result[nk] = str(v).strip()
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
        nk = normalize_domain(str(k))
        if nk:
            result[nk] = str(v).strip()
    return result


def validate_ipv4_str(ip_str: str, context: str) -> str:
    try:
        addr = ipaddress.ip_address(ip_str)
    except ValueError:
        raise SystemExit(f"{context} 解析结果不是有效 IP 地址: {ip_str}")
    if addr.version != 4:
        raise SystemExit(f"{context} 仅支持 IPv4 地址，不支持 IPv6: {ip_str}")
    if addr.is_loopback:
        raise SystemExit(
            f"{context} 不允许使用回环地址 127.0.0.0/8 ({addr})：内核 route_localnet=0 时 DNAT 会被静默丢弃"
        )
    return str(addr)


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
        if addr.is_loopback:
            raise SystemExit(
                f"端口转发目标不允许使用回环地址 127.0.0.0/8 ({addr})：内核 route_localnet=0 时 DNAT 会被静默丢弃"
            )
        return str(addr), False, str(addr)

    # Domain name normalization and resolution
    norm = normalize_domain(host)
    if not norm:
        raise SystemExit(f"无效的端口转发目标域名: {host!r}")

    if run_dns_cache is not None and norm in run_dns_cache:
        return run_dns_cache[norm], True, norm

    if norm in mock_dns_map:
        resolved = validate_ipv4_str(mock_dns_map[norm], f"Mock DNS ({host})")
        return resolved, True, norm

    try:
        infos = socket.getaddrinfo(norm, None, socket.AF_INET)
        ips = sorted({info[4][0] for info in infos if info and info[4]})
        if ips:
            resolved = validate_ipv4_str(ips[0], f"域名 {host}")
            return resolved, True, norm
        raise OSError("未返回任何 IPv4 A 记录")
    except OSError as exc:
        cached = cached_dns_map.get(norm)
        if cached:
            resolved = validate_ipv4_str(cached, f"缓存 DNS ({host})")
            print(
                f"[WARN] 域名 {host} DNS 解析失败 ({exc})，回退使用缓存 IP: {resolved}",
                file=sys.stderr,
            )
            return resolved, True, norm
        raise SystemExit(f"端口转发目标域名 {host} DNS 解析失败且无可用缓存: {exc}")


def parse_and_resolve_pf_rules(
    pf_rules_str: str,
    mock_dns_map,
    cached_dns_map,
    detected_ssh_ports=None,
    force: bool = False,
):
    pf_rules = []
    pf_dns_map = {}
    used_lport_proto = {}
    ssh_ports = set(detected_ssh_ports or ())

    for line in pf_rules_str.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) == 4:
            parts.append("")
        if len(parts) != 5:
            raise SystemExit(
                f"端口转发规则格式错误（应为 '监听端口|目标主机|目标端口|协议|备注'）：{line}"
            )

        lport = parse_port(parts[0], "转发监听端口")
        thost = parts[1]
        tport = parse_port(parts[2], "转发目标端口")
        proto = parts[3].lower()
        name = parts[4] or f"pf_{lport}"

        if proto not in ("tcp", "udp", "both"):
            raise SystemExit(
                f"无效的端口转发协议 '{parts[3]}'（仅支持 tcp/udp/both）：{line}"
            )

        if not force and proto in ("tcp", "both") and lport in ssh_ports:
            raise SystemExit(
                f"端口转发安全拦截：监听端口 {lport}/{proto} 为当前 SSH 服务端口，禁止转发以免锁死！（如确需强制执行请加 --force）"
            )

        protos = ["tcp", "udp"] if proto == "both" else [proto]
        for p in protos:
            key = (lport, p)
            if key in used_lport_proto:
                raise SystemExit(
                    f"端口转发冲突：监听端口 {lport}/{p} 被重复配置！"
                )
            used_lport_proto[key] = line

        resolved_ip, is_domain, domain_key = resolve_pf_host(
            thost, mock_dns_map, cached_dns_map, pf_dns_map
        )
        if is_domain:
            pf_dns_map[domain_key] = resolved_ip

        pf_rules.append(
            {
                "lport": lport,
                "thost": thost,
                "resolved_ip": resolved_ip,
                "tport": tport,
                "proto": proto,
                "protos": protos,
                "name": name,
                "is_domain": is_domain,
            }
        )

    return pf_rules, pf_dns_map


def write_pf_nft(
    out_pf_nft: Path,
    pf_nft_table: str,
    pf_rules,
    pf_connmark: str = "0x5e710000",
    pf_connmark_mask: str = "0xffff0000",
):
    out_pf_nft.parent.mkdir(parents=True, exist_ok=True)
    # Deduplicate target tuples for postrouting while preserving order
    seen_targets = set()
    unique_targets = []
    for r in pf_rules:
        for p in r["protos"]:
            key = (r["resolved_ip"], p, r["tport"])
            if key not in seen_targets:
                seen_targets.add(key)
                unique_targets.append(key)

    with open(out_pf_nft, "w", encoding="utf-8", newline="\n") as f:
        f.write(f"table ip {pf_nft_table} {{\n")
        f.write("    chain prerouting {\n")
        f.write("        type nat hook prerouting priority -110; policy accept;\n")
        for r in pf_rules:
            for p in r["protos"]:
                f.write(
                    f"        fib daddr type local {p} dport {r['lport']} "
                    f"ct mark set ct mark | {pf_connmark} "
                    f"dnat to {r['resolved_ip']}:{r['tport']}\n"
                )
        f.write("    }\n")
        f.write("    chain postrouting {\n")
        f.write("        type nat hook postrouting priority 110; policy accept;\n")
        for resolved_ip, p, tport in unique_targets:
            f.write(
                f"        ct mark & {pf_connmark_mask} == {pf_connmark} "
                f"ip daddr {resolved_ip} {p} dport {tport} masquerade\n"
            )
        f.write("    }\n")
        f.write("}\n")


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
            ssh_client_ip, ssh_server_port = sp[0], str(int(sp[3]))
    if not (ssh_client_ip and ssh_server_port) and ssh_cli:
        sp = ssh_cli.split()
        if (
            len(sp) >= 3
            and ASCII_DIGITS_RE.fullmatch(sp[2])
            and 1 <= int(sp[2]) <= 65535
        ):
            ssh_client_ip, ssh_server_port = sp[0], str(int(sp[2]))

    if ssh_client_ip:
        try:
            cip = ipaddress.ip_address(ssh_client_ip)
            if cip.version == 6 and cip.ipv4_mapped is not None:
                ssh_client_ip = str(cip.ipv4_mapped)
        except ValueError:
            pass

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


def analyze_ssh_lockout(
    fw_enabled: bool,
    fw_rules,
    all_fw_ports,
    extra_v4,
    local_allow: bool,
    ipv6_drop: bool,
):
    ssh_risk = "none"
    ssh_client_ip, ssh_server_port = parse_ssh_env()
    detected_ports = get_detected_ssh_ports(ssh_server_port)

    all_fw_port_set = set(all_fw_ports)
    ssh_port_covered = bool(
        fw_enabled and fw_rules and (detected_ports & all_fw_port_set)
    )

    if fw_enabled and fw_rules and ssh_client_ip and ssh_server_port:
        matching_rule = None
        for rule_item in fw_rules:
            if ssh_server_port in rule_item[2]:
                matching_rule = rule_item
                break
        if matching_rule is not None:
            try:
                cip = ipaddress.ip_address(ssh_client_ip)
            except ValueError:
                cip = None
            if cip is not None:
                if cip.version == 6 and cip.ipv4_mapped is not None:
                    cip = cip.ipv4_mapped
                    ssh_client_ip = str(cip)
                if cip.version == 6:
                    if ipv6_drop and not (
                        local_allow and any(cip in n for n in LOCAL_V6_NETS)
                    ):
                        ssh_risk = "ipv6_drop"
                else:
                    allowed = False
                    if local_allow and any(cip in n for n in LOCAL_V4_NETS):
                        allowed = True
                    if any(cip in n for n in extra_v4):
                        allowed = True
                    if any(cip in n for n in matching_rule[1]):
                        allowed = True
                    if not allowed:
                        ssh_risk = "ipv4_blocked"

    return ssh_port_covered, ssh_risk, ssh_client_ip, ssh_server_port


def main():
    pf_only = os.environ.get("PF_ONLY", "0").strip() == "1"
    force = os.environ.get("SETIP_FORCE", "0").strip() == "1"
    fw_enabled = os.environ.get("ENABLE_FW", "yes").strip().lower() == "yes"
    npm_enabled = os.environ.get("ENABLE_NPM", "no").strip().lower() == "yes"
    npm_all_provinces = (
        os.environ.get("NPM_ALL_PROVINCES", "yes").strip().lower() == "yes"
    )
    pf_enabled = os.environ.get("ENABLE_PF", "yes").strip().lower() == "yes"
    local_allow = os.environ.get("LOCAL_ALLOW", "yes").strip().lower() == "yes"
    ipv6_drop = os.environ.get("IPV6_MODE", "drop").strip().lower() == "drop"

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

    out_meta_str = os.environ.get("OUT_META", "").strip()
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

    # 1. GeoIP Firewall + NPM Generation (skipped in PF_ONLY mode)
    if not pf_only:
        src = Path(os.environ.get("SRC_DIR", ""))
        gen_npm_str = os.environ.get("GEN_NPM", "").strip()
        gen_npm = Path(gen_npm_str) if gen_npm_str else Path(".")

        extra_v4 = parse_extra_allow(os.environ.get("EXTRA_ALLOW", ""))
        used_ports = {}
        used_npm_groups = {}

        for idx, line in enumerate(
            os.environ.get("RULES_STR", "").splitlines(), start=1
        ):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = [p.strip() for p in line.split("|")]
            if len(parts) != 2 or not parts[0] or not parts[1]:
                raise SystemExit(
                    f"规则格式错误（应为 '地区|端口或文件名'）：{line}"
                )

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

            if tokens and all(ASCII_DIGITS_RE.fullmatch(t) for t in tokens):
                norm_ports = []
                for t in tokens:
                    p = parse_port(t, "防火墙端口")
                    if p in used_ports:
                        raise SystemExit(f"端口冲突：端口 {p} 被重复配置！")
                    used_ports[p] = line
                    norm_ports.append(p)
                if fw_enabled:
                    nets = load_and_collapse(src, shorts)
                    fw_rules.append((f"fw_{idx}", nets, norm_ports, shorts))
            else:
                if not NPM_GROUP_RE.fullmatch(target):
                    raise SystemExit(
                        f"无效的 NPM 组名 '{target}'（仅支持字母、数字、下划线、横杠）"
                    )
                target_key = target.lower()
                if target_key in RESERVED_NPM_NAMES:
                    raise SystemExit(
                        f"NPM 组名 '{target}' 为内置保留名称（china/cn/allow/省简码/6位代码），禁止覆盖！"
                    )
                if target_key in used_npm_groups:
                    raise SystemExit(
                        f"NPM 组名冲突：'{target}' 被重复配置（不区分大小写）！"
                    )
                used_npm_groups[target_key] = line
                if npm_enabled:
                    nets = load_and_collapse(src, shorts)
                    npm_rules.append((target, nets, shorts))

        # Generate NPM .conf files
        if npm_enabled:
            gen_npm.mkdir(parents=True, exist_ok=True)
            generated_set = set()

            def record_npm(conf_name: str, nets, desc: str):
                write_nginx_conf(gen_npm, conf_name, nets, extra_v4, desc)
                fname = f"{conf_name}.conf"
                if fname not in generated_set:
                    generated_set.add(fname)
                    npm_generated.append(fname)

            record_npm("china", load_and_collapse(src, ["china"]), "[中国大陆]")
            record_npm("cn", load_and_collapse(src, ["cn"]), "[中国含港澳台]")
            if npm_all_provinces:
                for code, name, short in PROVINCES:
                    if (src / f"{code}.txt").exists():
                        record_npm(
                            short, load_and_collapse(src, [short]), f"[{name}]"
                        )
            for conf_name, nets, shorts in npm_rules:
                label = "+".join(f"{SHORT_TO_NAME[s]}({s})" for s in shorts)
                record_npm(conf_name, nets, f"[组合: {label}]")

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
            )

        # SSH lockout risk analysis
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
        )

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

    if out_pf_dns_state_str:
        out_pf_dns_path = Path(out_pf_dns_state_str)
        out_pf_dns_path.parent.mkdir(parents=True, exist_ok=True)
        with open(out_pf_dns_path, "w", encoding="utf-8", newline="\n") as f:
            json.dump(pf_dns_map, f, ensure_ascii=False, indent=2, sort_keys=True)
            f.write("\n")

    # 3. Metadata JSON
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
    }
    if out_meta_str:
        out_meta_path = Path(out_meta_str)
        out_meta_path.parent.mkdir(parents=True, exist_ok=True)
        with open(out_meta_path, "w", encoding="utf-8", newline="\n") as f:
            json.dump(meta, f, ensure_ascii=False)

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


if __name__ == "__main__":
    main()
