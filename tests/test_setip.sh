#!/bin/bash
# =====================================================================
# setip 自动化测试套件（无 root 隔离测试，适用于 Ubuntu GitHub Actions）
# =====================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SETIP_SH="${REPO_ROOT}/setip.sh"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '[PASS] %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    local msg="${1//$'\r'/}"
    printf '[FAIL] %s\n' "$msg" >&2
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        printf '::error::[FAIL] %s\n' "${msg//$'\n'/ }"
    fi
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [ "$expected" = "$actual" ]; then
        pass "$msg"
    else
        fail "${msg} (expected='${expected}', actual='${actual}')"
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        pass "$msg"
    else
        fail "${msg} (missing '${needle}')"
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        fail "${msg} (unexpected '${needle}')"
    else
        pass "$msg"
    fi
}

assert_file_exists() {
    local path="$1"
    local msg="$2"
    if [ -f "$path" ]; then
        pass "$msg"
    else
        fail "${msg} (file missing: ${path})"
    fi
}

assert_file_not_exists() {
    local path="$1"
    local msg="$2"
    if [ ! -e "$path" ]; then
        pass "$msg"
    else
        fail "${msg} (file should not exist: ${path})"
    fi
}

TEST_ROOT="$(mktemp -d)"
cleanup() {
    rm -rf "$TEST_ROOT"
}
trap 'cleanup' EXIT

MOCK_BIN="${TEST_ROOT}/mock_bin"
MOCK_STATE="${TEST_ROOT}/mock_state"
FIXTURE_DIR="${TEST_ROOT}/fixtures"
MOCK_NPM_DATA="${TEST_ROOT}/opt_npm_data"
MOCK_SETIP_DIR="${TEST_ROOT}/opt_geoip"
MOCK_SYSTEMD_DIR="${TEST_ROOT}/systemd"
MOCK_SYSCTL_DIR="${TEST_ROOT}/sysctl_d"
MOCK_LEGACY_ROOT="${TEST_ROOT}/root_geoip"
MOCK_SETIP_BIN="${TEST_ROOT}/usr_local_bin/setip"

mkdir -p "$MOCK_BIN" "${MOCK_STATE}/nft_tables" "$FIXTURE_DIR" \
    "${MOCK_NPM_DATA}/geoip" "${MOCK_NPM_DATA}/nginx/proxy_host" \
    "$MOCK_SETIP_DIR" "$MOCK_SYSTEMD_DIR" "$MOCK_SYSCTL_DIR" "$(dirname "$MOCK_SETIP_BIN")"

# -------------------- 1. 语法与基础 CLI 检查 --------------------
printf '\n=== 1. Bash 语法与基础 CLI 检查 ===\n'
if bash -n "$SETIP_SH"; then
    pass "bash -n setip.sh 通过"
else
    fail "bash -n setip.sh 失败"
fi

expected_ver="$(grep -m1 '^SETIP_VERSION=' "$SETIP_SH" | cut -d'"' -f2)"
ver_out="$(NO_COLOR=1 "$SETIP_SH" --version 2>&1)"
assert_contains "$ver_out" "$expected_ver" "--version 返回版本号 ${expected_ver}"
help_out="$(NO_COLOR=1 "$SETIP_SH" --help 2>&1)"
assert_contains "$help_out" "pf-refresh" "--help 包含 pf-refresh 子命令说明"
assert_contains "$help_out" "--force" "--help 包含 --force 参数说明（同时验证 - 开头匹配安全）"
assert_contains "$help_out" "self-update" "--help 包含 self-update 子命令说明"
assert_contains "$help_out" "--fw" "--help 包含 --fw 局部应用参数说明"
assert_contains "$help_out" "--refresh" "--help 包含 --refresh 强制联网刷新参数说明"
assert_contains "$help_out" "npm-list" "--help 包含 npm-list 子命令说明"
assert_contains "$help_out" "test" "--help 包含 test 离线 IP 测试子命令说明"

# -------------------- 2. 省份与地区解析器及输入规范化测试 --------------------
printf '\n=== 2. 省份与地区解析器、公共校验函数与输入规范化测试 ===\n'
export SETIP_DIR="$MOCK_SETIP_DIR"
export SETIP_BIN_PATH="$MOCK_SETIP_BIN"
export SETIP_SYSTEMD_DIR="$MOCK_SYSTEMD_DIR"
export SETIP_SYSCTL_DIR="$MOCK_SYSCTL_DIR"
export SETIP_LEGACY_ROOT_DIR="$MOCK_LEGACY_ROOT"
export SETIP_NO_ROOT_CHECK=1
export SETIP_ALLOW_UNSIGNED_DATA=1
export SETIP_SKIP_DEPS=1
export SETIP_SKIP_SYSCTL=1
export SETIP_BASE_URL="https://mock.local/iplist/data"
export SETIP_SKIP_PROC_SSH=1
printf 'Port 22\n' > "${TEST_ROOT}/mock_sshd_config"
export SETIP_SSHD_CONFIG="${TEST_ROOT}/mock_sshd_config"
export NO_COLOR=1
unset SSH_CONNECTION SSH_CLIENT PROXY SETIP_PROXY SETIP_FORCE SETIP_CONF_FILE SETIP_SKIP_SYSTEMD
# shellcheck disable=SC2034
SETIP_LIB_ONLY=1
# shellcheck source=/dev/null
source "$SETIP_SH"
unset SETIP_LIB_ONLY

assert_eq "gx,hb,gd" "$(parse_regions_input "20,17,19")" "纯序号解析 20,17,19 -> gx,hb,gd"
assert_eq "gx,hb,gd" "$(parse_regions_input "gx,hb,gd")" "简码解析 gx,hb,gd -> gx,hb,gd"
assert_eq "gx,hb,gd" "$(parse_regions_input "广西,湖北,广东")" "中文省名解析 广西,湖北,广东 -> gx,hb,gd"
assert_eq "gx,hb,gd" "$(parse_regions_input "广西壮族自治区，湖北省、广东省")" "带后缀及中文标点解析"
assert_eq "gx" "$(parse_regions_input "450000")" "6位 GB/T 2260 代码解析 450000 -> gx"
assert_eq "china" "$(parse_regions_input "china")" "china 解析"
assert_eq "china" "$(parse_regions_input "中国大陆")" "中国大陆解析"
assert_eq "china" "$(parse_regions_input "全国")" "全国解析"
assert_eq "cn" "$(parse_regions_input "cn")" "cn 解析"
assert_eq "cn" "$(parse_regions_input "中国含港澳台")" "中国含港澳台解析"
assert_eq "gx,hb,gd" "$(parse_regions_input "20 gx 广西 450000 17 湖北 gd")" "混合输入自动去重保序"
assert_eq "gx_hb_gd" "$(suggest_group_name "gx,hb,gd")" "多省默认合并名称 gx_hb_gd"
assert_eq "广西(gx)+湖北(hb)+广东(gd)" "$(format_regions_display "gx,hb,gd")" "中文+简码格式化展示"

if parse_regions_input "99" >/dev/null 2>&1; then
    fail "非法序号 99 应被拒绝"
else
    pass "非法序号 99 已拒绝"
fi
if parse_regions_input "invalid_region" >/dev/null 2>&1; then
    fail "非法地区名应被拒绝"
else
    pass "非法地区名已拒绝"
fi
if parse_regions_input "000000" >/dev/null 2>&1; then
    fail "非法 6 位代码 000000 应被拒绝"
else
    pass "非法 6 位代码 000000 已拒绝"
fi

# 回归测试：空下标防护（纯后缀 "省" / "市" / "自治区" 不应触发 bad array subscript 崩溃）
err_suffix="$( (resolve_region_token "省") 2>&1 || true )"
if (resolve_region_token "省") >/dev/null 2>&1; then
    fail 'resolve_region_token "省" 应返回非零'
elif [[ "$err_suffix" == *"bad array subscript"* ]]; then
    fail 'resolve_region_token "省" 不应触发 bad array subscript 崩溃'
else
    pass 'resolve_region_token "省" 安全返回非零且无空下标崩溃'
fi

# 回归测试：逗号分隔端口与 EXTRA_ALLOW 规范化
if is_port_target "55822,8096"; then
    pass "is_port_target 接受逗号分隔端口 55822,8096"
else
    fail "is_port_target 应接受逗号分隔端口 55822,8096"
fi
assert_eq "55822 8096" "$(normalize_port_list "55822,8096")" "normalize_port_list 规范化 55822,8096 -> '55822 8096'"
if validate_extra_allow "1.2.3.4,203.0.113.0/24"; then
    pass "validate_extra_allow 接受逗号分隔白名单 1.2.3.4,203.0.113.0/24"
else
    fail "validate_extra_allow 应接受逗号分隔白名单 1.2.3.4,203.0.113.0/24"
fi

# v1.3.0 P0/P1 辅助校验函数单元测试
if is_valid_npm_group_name "70000"; then
    fail "is_valid_npm_group_name 应拒绝纯数字组名 70000"
else
    pass "is_valid_npm_group_name 已拒绝纯数字组名 70000"
fi
if is_valid_npm_group_name "022"; then
    fail "is_valid_npm_group_name 应拒绝纯数字组名 022"
else
    pass "is_valid_npm_group_name 已拒绝纯数字组名 022"
fi
if is_valid_npm_group_name "gx_hb_gd"; then
    pass "is_valid_npm_group_name 接受合法组名 gx_hb_gd"
else
    fail "is_valid_npm_group_name 应接受合法组名 gx_hb_gd"
fi

if is_valid_pf_host "0.0.0.0"; then
    fail "is_valid_pf_host 应拒绝 0.0.0.0"
else
    pass "is_valid_pf_host 已拒绝 0.0.0.0"
fi
if is_valid_pf_host "127.0.0.1"; then
    fail "is_valid_pf_host 应拒绝回环地址 127.0.0.1"
else
    pass "is_valid_pf_host 已拒绝回环地址 127.0.0.1"
fi
if is_valid_pf_host "198.51.100.10" && is_valid_pf_host "emby.example.com"; then
    pass "is_valid_pf_host 接受合法 IPv4 与域名"
else
    fail "is_valid_pf_host 应接受合法 IPv4 与域名"
fi

if validate_include_prefix "/data/geoip"; then
    pass "validate_include_prefix 接受 /data/geoip"
else
    fail "validate_include_prefix 应接受 /data/geoip"
fi
if validate_include_prefix "data/geoip" || validate_include_prefix "/data/geoip;bad" || validate_include_prefix "/data/../etc"; then
    fail "validate_include_prefix 应拒绝非法前缀"
else
    pass "validate_include_prefix 已拒绝无前导斜杠/分号/路径穿越前缀"
fi

# 同端口分协议判重测试
# shellcheck disable=SC2034
PF_RULES=("8443|198.51.100.10|8443|tcp|web")
if pf_port_proto_exists 8443 udp; then
    fail "pf_port_proto_exists 应允许 8443/udp 与 8443/tcp 共存"
else
    pass "pf_port_proto_exists 允许 8443/udp 与 8443/tcp 共存"
fi
if pf_port_proto_exists 8443 tcp; then
    pass "pf_port_proto_exists 检测到 8443/tcp 重复冲突"
else
    fail "pf_port_proto_exists 应检测到 8443/tcp 冲突"
fi
if pf_port_proto_exists 8443 both; then
    pass "pf_port_proto_exists 检测到 8443/both 与 8443/tcp 冲突"
else
    fail "pf_port_proto_exists 应检测到 8443/both 冲突"
fi
if pf_port_proto_exists 8443 tcp 0; then
    fail "pf_port_proto_exists skip_idx=0 应跳过自身"
else
    pass "pf_port_proto_exists skip_idx=0 正确跳过自身"
fi
# shellcheck disable=SC2034
PF_RULES=()

# trim_str 与 prompt_confirm 防 "n " / "n\r" 反转误判为 Yes
assert_eq "n" "$(trim_str $'  n \r')" 'trim_str 正确清洗 "  n \r" -> "n"'
assert_eq "" "$(trim_str $'  \t \r')" 'trim_str 将纯空白与 CR 清洗为空串'
if printf 'n \n' | prompt_confirm "测试确认? [Y/n]: " y >/dev/null 2>&1; then
    fail 'prompt_confirm 对 "n " 不应误判为 Yes'
else
    pass 'prompt_confirm 对 "n " 安全返回 1（绝不误判为 Yes）'
fi
if printf 'n\r\n' | prompt_confirm "测试确认? [Y/n]: " y >/dev/null 2>&1; then
    fail 'prompt_confirm 对 "n\r" 不应误判为 Yes'
else
    pass 'prompt_confirm 对 "n\r" 安全返回 1（绝不误判为 Yes）'
fi
if printf '\n' | prompt_confirm "测试确认? [Y/n]: " y >/dev/null 2>&1; then
    pass 'prompt_confirm default=y 空回车正确返回 0'
else
    fail 'prompt_confirm default=y 空回车应返回 0'
fi

# -------------------- 3. 准备 Fixture IP 列表与 Mock 工具 --------------------
FIXTURE_DIR="$FIXTURE_DIR" python3 - <<'PY'
import os
from pathlib import Path

d = Path(os.environ["FIXTURE_DIR"])
codes = [
    "110000", "120000", "130000", "140000", "150000", "210000", "220000", "230000",
    "310000", "320000", "330000", "340000", "350000", "360000", "370000", "410000",
    "420000", "430000", "440000", "450000", "460000", "500000", "510000", "520000",
    "530000", "540000", "610000", "620000", "630000", "640000", "650000", "710000",
    "810000", "820000",
]

# 450000 (广西): 前 4 条相邻 /24 应折叠为 116.10.0.0/22
gx_lines = [
    "116.10.0.0/24",
    "116.10.1.0/24",
    "116.10.2.0/24",
    "116.10.3.0/24",
]
for i in range(158):
    gx_lines.append(f"116.{20 + (i // 100)}.{(i % 100) * 2}.0/24")
(d / "450000.txt").write_text("\n".join(gx_lines) + "\n", encoding="utf-8")

mainland_all = list(gx_lines)
hkmotw_all = []
for idx, c in enumerate(codes, start=1):
    if c == "450000":
        continue
    lines = [f"{40 + idx}.{j * 2}.0.0/24" for j in range(10)]
    (d / f"{c}.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    if c in ("710000", "810000", "820000"):
        hkmotw_all.extend(lines)
    else:
        mainland_all.extend(lines)

china_lines = mainland_all + [f"110.{j * 2}.0.0/24" for j in range(12)]
cn_lines = china_lines + hkmotw_all + [f"111.{j * 2}.0.0/24" for j in range(14)]
(d / "china.txt").write_text("\n".join(china_lines) + "\n", encoding="utf-8")
(d / "cn.txt").write_text("\n".join(cn_lines) + "\n", encoding="utf-8")
(d / "cf-ips-v4.txt").write_text(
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
)
(d / "cf-ips-v6.txt").write_text(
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
)
PY

cat > "${MOCK_BIN}/curl" <<EOF
#!/bin/bash
set -Eeuo pipefail
FIXTURE_DIR="${FIXTURE_DIR}"
MOCK_STATE="${MOCK_STATE}"
CURL_LOG="${MOCK_STATE}/curl_calls.log"
EOF
cat >> "${MOCK_BIN}/curl" <<'EOF'
for _a in "$@"; do
    if [ "$_a" = "--help" ] || [ "$_a" = "-h" ]; then
        printf ' --parallel      Perform transfers in parallel\n'
        printf ' --parallel-max  Maximum concurrency for parallel transfers\n'
        exit 0
    elif [ "$_a" = "--version" ] || [ "$_a" = "-V" ]; then
        printf 'curl 8.5.0 (mock)\n'
        exit 0
    fi
done
printf '%s\n' "$*" >> "$CURL_LOG"

_serve_curl_item() {
    local target_hint="$1"
    local dst_file="${2:-}"
    local url_hint="${3:-}"
    local clean_hint="${target_hint%%.tmp*}"
    local url_base=""
    if [ -n "$url_hint" ]; then
        url_base="${url_hint##*/}"
        url_base="${url_base%%\?*}"
    fi
    if [ -n "${SETIP_MOCK_MIRROR_FAIL_HOST:-}" ] && [ -n "$url_hint" ] && [[ "$url_hint" == *"${SETIP_MOCK_MIRROR_FAIL_HOST}"* ]]; then
        return 22
    fi
    if [ "$clean_hint" = "ips-v4" ] || [ "$url_base" = "ips-v4" ]; then
        clean_hint="cf-ips-v4.txt"
    elif [ "$clean_hint" = "ips-v6" ] || [ "$url_base" = "ips-v6" ]; then
        clean_hint="cf-ips-v6.txt"
    fi
    if [ "$clean_hint" = "setip.sh.sha256" ] || [ "$url_base" = "setip.sh.sha256" ]; then
        if [ "${SETIP_MOCK_SHA256_FAIL:-0}" = "1" ]; then
            return 22
        elif [ -n "${SETIP_MOCK_SHA256_FILE:-}" ] && [ -f "${SETIP_MOCK_SHA256_FILE}" ]; then
            if [ -n "$dst_file" ]; then
                cp "${SETIP_MOCK_SHA256_FILE}" "$dst_file"
            else
                cat "${SETIP_MOCK_SHA256_FILE}"
            fi
            return 0
        elif [ -n "${SETIP_MOCK_UPDATE_FILE:-}" ] && [ -f "${SETIP_MOCK_UPDATE_FILE}" ]; then
            local sum
            sum="$(sha256sum "${SETIP_MOCK_UPDATE_FILE}" | awk '{print $1}')"
            if [ -n "$dst_file" ]; then
                printf '%s  setip.sh\n' "$sum" > "$dst_file"
            else
                printf '%s  setip.sh\n' "$sum"
            fi
            return 0
        elif [ -f "${FIXTURE_DIR}/setip.sh.sha256" ]; then
            if [ -n "$dst_file" ]; then
                cp "${FIXTURE_DIR}/setip.sh.sha256" "$dst_file"
            else
                cat "${FIXTURE_DIR}/setip.sh.sha256"
            fi
            return 0
        fi
        return 22
    fi
    if { [ "$target_hint" = "setip.sh" ] || [ "$clean_hint" = "setip.sh" ] || [ "$url_base" = "setip.sh" ]; } && [ -n "${SETIP_MOCK_UPDATE_FILE:-}" ] && [ -f "${SETIP_MOCK_UPDATE_FILE}" ]; then
        if [ -n "$dst_file" ]; then
            cp "${SETIP_MOCK_UPDATE_FILE}" "$dst_file"
        else
            cat "${SETIP_MOCK_UPDATE_FILE}"
        fi
        return 0
    fi
    if [ -f "${MOCK_STATE}/curl_fail_partial" ] && { [ "$target_hint" = "440000.txt" ] || [ "$clean_hint" = "440000.txt" ]; }; then
        if [ -n "$dst_file" ]; then
            printf 'partial_corrupt_line\n' > "$dst_file"
        fi
        return 22
    fi
    if [ -f "${MOCK_STATE}/curl_fail_6lines" ] && { [ "$target_hint" = "440000.txt" ] || [ "$clean_hint" = "440000.txt" ]; }; then
        if [ -n "$dst_file" ]; then
            printf '59.99.1.0/24\n59.99.2.0/24\n59.99.3.0/24\n59.99.4.0/24\n59.99.5.0/24\n59.99.6.0/24\n' > "$dst_file"
        fi
        return 22
    fi
    if [ -f "${MOCK_STATE}/curl_html_200" ] && { [ "$target_hint" = "440000.txt" ] || [ "$clean_hint" = "440000.txt" ]; }; then
        if [ -n "$dst_file" ]; then
            printf '<html><body>502 Bad Gateway</body></html>\n' > "$dst_file"
        fi
        return 0
    fi
    local src_f=""
    if [ -f "${FIXTURE_DIR}/${target_hint}" ]; then
        src_f="${FIXTURE_DIR}/${target_hint}"
    elif [ -f "${FIXTURE_DIR}/${clean_hint}" ]; then
        src_f="${FIXTURE_DIR}/${clean_hint}"
    elif [ -n "$url_base" ] && [ -f "${FIXTURE_DIR}/${url_base}" ]; then
        src_f="${FIXTURE_DIR}/${url_base}"
    fi
    if [ -n "$src_f" ]; then
        if [ -n "$dst_file" ]; then
            cp "$src_f" "$dst_file"
        else
            cat "$src_f"
        fi
        return 0
    fi
    return 22
}

args=("$@")
i=0
saw_out=0
last_url=""
while [ "$i" -lt "${#args[@]}" ]; do
    a="${args[$i]}"
    if [ "$a" = "-H" ] || [ "$a" = "--header" ] || [ "$a" = "-x" ] || [ "$a" = "--proto" ] || [ "$a" = "--max-filesize" ] || [ "$a" = "--connect-timeout" ] || [ "$a" = "--max-time" ] || [ "$a" = "--parallel-max" ] || [ "$a" = "--retry" ] || [ "$a" = "--retry-delay" ]; then
        i=$((i + 2))
    elif [ "$a" = "-o" ]; then
        saw_out=1
        out="${args[$((i + 1))]}"
        base="$(basename "$out")"
        next_arg=""
        if [ $((i + 2)) -lt "${#args[@]}" ]; then
            next_arg="${args[$((i + 2))]}"
        fi
        url_arg="$last_url"
        if [[ "$next_arg" == http://* ]] || [[ "$next_arg" == https://* ]]; then
            url_arg="$next_arg"
        fi
        if ! _serve_curl_item "$base" "$out" "$url_arg"; then
            exit 22
        fi
        i=$((i + 2))
    elif [[ "$a" == http://* ]] || [[ "$a" == https://* ]]; then
        last_url="$a"
        i=$((i + 1))
    else
        i=$((i + 1))
    fi
done
if [ "$saw_out" -eq 0 ] && [ -n "$last_url" ]; then
    if ! _serve_curl_item "${last_url##*/}" "" "$last_url"; then
        exit 22
    fi
fi
EOF

cat > "${MOCK_BIN}/nft" <<EOF
#!/bin/bash
set -Eeuo pipefail
TBL_DIR="${MOCK_STATE}/nft_tables"
APPLY_LOG="${MOCK_STATE}/nft_apply.log"
EOF
cat >> "${MOCK_BIN}/nft" <<'EOF'
mkdir -p "$TBL_DIR"
if [ "${1:-}" = "-c" ] && [ "${2:-}" = "-f" ]; then
    f="${3:-}"
    grep -qE '^table (inet|ip) ' "$f"
    grep -q 'chain prerouting' "$f"
    exit 0
elif [ "${1:-}" = "-f" ]; then
    f="${2:-}"
    read -r fam tbl < <(awk '/^table (inet|ip) /{gsub(/\{.*/, "", $3); print $2, $3; exit}' "$f")
    if [ -z "${fam:-}" ] || [ -z "${tbl:-}" ]; then
        exit 1
    fi
    cp "$f" "${TBL_DIR}/${fam}_${tbl}"
    printf '%s_%s\n' "$fam" "$tbl" >> "$APPLY_LOG"
    exit 0
elif [ "${1:-}" = "list" ] && [ "${2:-}" = "table" ]; then
    fam="${3:-}"
    tbl="${4:-}"
    if [ "${SETIP_MOCK_FIREWALLD:-0}" = "1" ] && [ "$fam" = "inet" ] && [ "$tbl" = "firewalld" ]; then
        cat <<'FWD_EOF'
table inet firewalld {
    chain filter_FORWARD {
        type filter hook forward priority filter + 10; policy drop;
    }
}
FWD_EOF
        exit 0
    fi
    if [ -f "${TBL_DIR}/${fam}_${tbl}" ]; then
        cat "${TBL_DIR}/${fam}_${tbl}"
        exit 0
    fi
    exit 1
elif [ "${1:-}" = "list" ] && [ "${2:-}" = "chain" ]; then
    fam="${3:-}"
    tbl="${4:-}"
    chn="${5:-}"
    if [ "${SETIP_MOCK_FIREWALLD:-0}" = "1" ] && [ "$fam" = "inet" ] && [ "$tbl" = "firewalld" ] && [ "$chn" = "filter_FORWARD" ]; then
        cat <<'FWD_CHN_EOF'
chain filter_FORWARD {
    type filter hook forward priority filter + 10; policy drop;
}
FWD_CHN_EOF
        exit 0
    fi
    exit 1
elif [ "${1:-}" = "delete" ] && [ "${2:-}" = "table" ]; then
    fam="${3:-}"
    tbl="${4:-}"
    if [ -f "${TBL_DIR}/${fam}_${tbl}" ]; then
        rm -f "${TBL_DIR}/${fam}_${tbl}"
        exit 0
    fi
    exit 1
elif [ "${1:-}" = "list" ] && [ "${2:-}" = "tables" ]; then
    if [ "${SETIP_MOCK_FIREWALLD:-0}" = "1" ]; then
        printf 'table inet firewalld\n'
    fi
    shopt -s nullglob
    for p in "$TBL_DIR"/*; do
        b="$(basename "$p")"
        printf 'table %s %s\n' "${b%%_*}" "${b#*_}"
    done
    exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/iptables" <<EOF
#!/bin/bash
set -Eeuo pipefail
MOCK_STATE="${MOCK_STATE}"
IPT_BACKEND_NAME="iptables"
EOF
cat >> "${MOCK_BIN}/iptables" <<'EOF'
if [ "${SETIP_MOCK_LOG_IPT_BACKEND:-0}" = "1" ]; then
    printf '%s %s\n' "$IPT_BACKEND_NAME" "$*" >> "${MOCK_STATE}/iptables_backend.log"
fi
for _arg in "$@"; do
    if [ "$_arg" = "--help" ] || [ "$_arg" = "-h" ]; then
        printf '  --wait -w [seconds]  maximum wait to acquire xtables lock\n'
        exit 0
    elif [ "$_arg" = "--version" ] || [ "$_arg" = "-V" ]; then
        printf '%s v1.8.10 (mock)\n' "$IPT_BACKEND_NAME"
        exit 0
    fi
done
while [ "$#" -gt 0 ] && { [ "$1" = "-w" ] || [ "$1" = "--wait" ]; }; do
    shift
    if [ "$#" -gt 0 ] && [[ "$1" =~ ^[0-9]+$ ]]; then
        shift
    fi
done
cmd="${1:-}"
if { [ "$cmd" = "-n" ] && [ "${2:-}" = "-L" ]; } || { [ "$cmd" = "-L" ] && [ "${2:-}" = "-n" ]; }; then
    cmd="-nL"
    shift
fi
chain="${2:-}"
_state_for_chain() {
    case "$1" in
        DOCKER-USER) printf '%s/iptables_docker_user.txt\n' "$MOCK_STATE" ;;
        FORWARD) printf '%s/iptables_forward.txt\n' "$MOCK_STATE" ;;
        ufw-before-forward) printf '%s/iptables_ufw_forward.txt\n' "$MOCK_STATE" ;;
        *) printf '%s/iptables_other_%s.txt\n' "$MOCK_STATE" "$1" ;;
    esac
}
_chain_exists() {
    case "$1" in
        FORWARD) return 0 ;;
        DOCKER-USER) [ "${SETIP_MOCK_IPT_NO_DOCKER_USER:-0}" != "1" ] ;;
        ufw-before-forward) [ "${SETIP_MOCK_UFW:-0}" = "1" ] ;;
        *) return 1 ;;
    esac
}
case "$cmd" in
    -nL|-L)
        if [ -z "$chain" ] || [ "$chain" = "FORWARD" ]; then
            printf 'Chain FORWARD (policy DROP)\n'
            sf="$(_state_for_chain FORWARD)"
            [ -f "$sf" ] && cat "$sf"
            exit 0
        elif _chain_exists "$chain"; then
            printf 'Chain %s (1 references)\n' "$chain"
            sf="$(_state_for_chain "$chain")"
            [ -f "$sf" ] && cat "$sf"
            exit 0
        fi
        exit 1
        ;;
    -S)
        if [ -z "$chain" ] || [ "$chain" = "FORWARD" ]; then
            printf '%s\n' '-P FORWARD DROP'
            sf="$(_state_for_chain FORWARD)"
            [ -f "$sf" ] && cat "$sf"
            exit 0
        elif _chain_exists "$chain"; then
            printf '%s\n' "-N ${chain}"
            sf="$(_state_for_chain "$chain")"
            [ -f "$sf" ] && cat "$sf"
            exit 0
        fi
        exit 1
        ;;
    -C)
        shift 2
        rule="${chain} $*"
        sf="$(_state_for_chain "$chain")"
        if [ -f "$sf" ] && grep -qxF -- "$rule" "$sf"; then
            exit 0
        fi
        exit 1
        ;;
    -I)
        shift 2
        if [ "$#" -gt 0 ] && [[ "$1" =~ ^[0-9]+$ ]]; then
            shift
        fi
        rule="${chain} $*"
        sf="$(_state_for_chain "$chain")"
        touch "$sf"
        printf '%s\n' "$rule" >> "$sf"
        exit 0
        ;;
    -D)
        shift 2
        rule="${chain} $*"
        sf="$(_state_for_chain "$chain")"
        if [ -f "$sf" ] && grep -qxF -- "$rule" "$sf"; then
            tmp="${sf}.tmp"
            grep -vxF -- "$rule" "$sf" > "$tmp" || true
            mv "$tmp" "$sf"
            exit 0
        fi
        exit 1
        ;;
esac
exit 0
EOF

cat > "${MOCK_BIN}/iptables-nft" <<EOF
#!/bin/bash
set -Eeuo pipefail
MOCK_STATE="${MOCK_STATE}"
IPT_BACKEND_NAME="iptables-nft"
EOF
tail -n +5 "${MOCK_BIN}/iptables" >> "${MOCK_BIN}/iptables-nft"

cat > "${MOCK_BIN}/ufw" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "status" ]; then
    if [ "${SETIP_MOCK_UFW:-0}" = "1" ]; then
        printf 'Status: active\n'
    else
        printf 'Status: inactive\n'
    fi
    exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/firewall-cmd" <<EOF
#!/bin/bash
set -Eeuo pipefail
MOCK_STATE="${MOCK_STATE}"
EOF
cat >> "${MOCK_BIN}/firewall-cmd" <<'EOF'
printf '%s\n' "$*" >> "${MOCK_STATE}/firewalld.log"
if [ "${1:-}" = "--state" ]; then
    if [ "${SETIP_MOCK_FIREWALLD:-0}" = "1" ]; then
        printf 'running\n'
        exit 0
    fi
    exit 1
fi
if [ "${SETIP_MOCK_FIREWALLD:-0}" != "1" ]; then
    exit 1
fi
if [ "${1:-}" = "--direct" ]; then
    shift
    op="${1:-}"
    shift || true
    rule="$*"
    sf="${MOCK_STATE}/firewalld_direct.txt"
    case "$op" in
        --query-rule)
            if [ -f "$sf" ] && grep -qxF -- "$rule" "$sf"; then
                exit 0
            fi
            exit 1
            ;;
        --add-rule)
            touch "$sf"
            if ! grep -qxF -- "$rule" "$sf"; then
                printf '%s\n' "$rule" >> "$sf"
            fi
            exit 0
            ;;
        --remove-rule)
            if [ -f "$sf" ] && grep -qxF -- "$rule" "$sf"; then
                tmp="${sf}.tmp"
                grep -vxF -- "$rule" "$sf" > "$tmp" || true
                mv "$tmp" "$sf"
            fi
            exit 0
            ;;
    esac
fi
exit 0
EOF

cat > "${MOCK_BIN}/conntrack" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "${MOCK_STATE}/conntrack.log"
exit 0
EOF

cat > "${MOCK_BIN}/sysctl" <<'EOF'
#!/bin/bash
printf 'net.ipv4.ip_forward = 1\n'
exit 0
EOF

cat > "${MOCK_BIN}/docker" <<EOF
#!/bin/bash
set -Eeuo pipefail
MOCK_NPM_DATA="${MOCK_NPM_DATA}"
MOCK_STATE="${MOCK_STATE}"
EOF
cat >> "${MOCK_BIN}/docker" <<'EOF'
if [ "${1:-}" = "ps" ]; then
    [ "${SETIP_MOCK_NO_DOCKER:-0}" = "1" ] && exit 0
    if [ "${SETIP_MOCK_DOCKER_BROKEN_MOUNT:-0}" = "1" ]; then
        printf 'npm-stale|jc21/nginx-proxy-manager:latest|Up 1 hour\n'
        exit 0
    fi
    # 伴生数据库容器 npm-db 故意排在 npm 之前，验证 detect-npm 不会误选数据库容器
    printf 'npm-db|jc21/mariadb-aria:latest|Up 3 days\n'
    printf 'npm|jc21/nginx-proxy-manager:latest|Up 3 days\n'
    exit 0
elif [ "${1:-}" = "inspect" ]; then
    ct="${!#}"
    if [[ "$*" == *".State.Running"* ]]; then
        if [ "${SETIP_MOCK_NO_DOCKER:-0}" = "1" ]; then
            printf 'false\n'
            exit 1
        fi
        if [ "$ct" = "npm" ] || { [ "${SETIP_MOCK_DOCKER_BROKEN_MOUNT:-0}" = "1" ] && [ "$ct" = "npm-stale" ]; }; then
            printf 'true\n'
            exit 0
        fi
        printf 'false\n'
        exit 1
    elif [[ "$*" == *".Mounts"* ]]; then
        if [ "$ct" = "npm-stale" ]; then
            printf '/data|/nonexistent_host_mount_setip_test|bind\n'
            exit 0
        fi
        if [ "$ct" != "npm" ]; then
            exit 0
        fi
        if [[ "$*" == *'eq .Destination "/data/geoip"'* ]] && [[ "$*" != *'eq .Destination "/data"'* ]]; then
            exit 0
        fi
        if [[ "$*" == *'{{.Destination}}'* ]]; then
            if [[ "$*" == *'{{.Source}}'*'{{.Type}}'* ]]; then
                printf '/data|%s|bind\n' "$MOCK_NPM_DATA"
            elif [[ "$*" == *'{{.Type}}'*'{{.Source}}'* ]]; then
                printf '/data|bind|%s\n' "$MOCK_NPM_DATA"
            else
                printf '/data|%s\n' "$MOCK_NPM_DATA"
            fi
        elif [[ "$*" == *'{{.Source}}'*'{{.Type}}'* ]]; then
            printf '%s|bind\n' "$MOCK_NPM_DATA"
        elif [[ "$*" == *'{{.Type}}'*'{{.Source}}'* ]]; then
            printf 'bind|%s\n' "$MOCK_NPM_DATA"
        elif [[ "$*" == *'{{.Type}}'* ]]; then
            printf 'bind\n'
        else
            printf '%s\n' "$MOCK_NPM_DATA"
        fi
        exit 0
    fi
elif [ "${1:-}" = "exec" ]; then
    ct="${2:-}"
    [ "$ct" = "npm" ] || exit 1
    shift 2
    if [ "${1:-}" = "nginx" ] && [ "${2:-}" = "-t" ]; then
        if [ -f "${MOCK_STATE}/nginx_fail" ]; then
            printf 'nginx: configuration file test failed\n' >&2
            exit 1
        fi
        printf 'nginx: configuration file test is successful\n'
        exit 0
    elif [ "${1:-}" = "nginx" ] && [ "${2:-}" = "-s" ] && [ "${3:-}" = "reload" ]; then
        if [ -f "${MOCK_STATE}/nginx_reload_fail" ]; then
            printf 'nginx: reload failed\n' >&2
            exit 1
        fi
        printf 'reloaded\n' >> "${MOCK_STATE}/nginx_reloaded"
        exit 0
    elif [ "${1:-}" = "test" ] && [ "${2:-}" = "-f" ]; then
        target_f="${3:-}"
        if [[ "$target_f" == /data/* ]]; then
            [ -f "${MOCK_NPM_DATA}/${target_f#/data/}" ]
            exit $?
        fi
        [ -f "$target_f" ]
        exit $?
    fi
fi
exit 0
EOF

cat > "${MOCK_BIN}/podman" <<EOF
#!/bin/bash
set -Eeuo pipefail
MOCK_NPM_DATA="${MOCK_NPM_DATA}"
MOCK_STATE="${MOCK_STATE}"
EOF
cat >> "${MOCK_BIN}/podman" <<'EOF'
if [ "${1:-}" = "ps" ]; then
    [ "${SETIP_MOCK_PODMAN:-0}" = "1" ] || exit 0
    printf 'npm-pod|jc21/nginx-proxy-manager:latest|Up 2 days\n'
    exit 0
elif [ "${1:-}" = "inspect" ]; then
    ct="${!#}"
    if [[ "$*" == *".State.Running"* ]]; then
        if [ "${SETIP_MOCK_PODMAN:-0}" = "1" ] && [ "$ct" = "npm-pod" ]; then
            printf 'true\n'
            exit 0
        fi
        printf 'false\n'
        exit 1
    elif [[ "$*" == *".Mounts"* ]]; then
        [ "$ct" = "npm-pod" ] || exit 0
        if [[ "$*" == *'eq .Destination "/data/geoip"'* ]] && [[ "$*" != *'eq .Destination "/data"'* ]]; then
            exit 0
        fi
        printf '/data|%s|bind\n' "$MOCK_NPM_DATA"
        exit 0
    fi
elif [ "${1:-}" = "exec" ]; then
    ct="${2:-}"
    [ "${SETIP_MOCK_PODMAN:-0}" = "1" ] && [ "$ct" = "npm-pod" ] || exit 1
    shift 2
    if [ "${1:-}" = "nginx" ] && [ "${2:-}" = "-t" ]; then
        if [ -f "${MOCK_STATE}/nginx_fail" ]; then
            printf 'nginx: configuration file test failed\n' >&2
            exit 1
        fi
        printf 'nginx: configuration file test is successful\n'
        exit 0
    elif [ "${1:-}" = "nginx" ] && [ "${2:-}" = "-s" ] && [ "${3:-}" = "reload" ]; then
        if [ -f "${MOCK_STATE}/nginx_reload_fail" ]; then
            printf 'nginx: reload failed\n' >&2
            exit 1
        fi
        printf 'podman_reloaded\n' >> "${MOCK_STATE}/podman_nginx_reloaded"
        exit 0
    elif [ "${1:-}" = "test" ] && [ "${2:-}" = "-f" ]; then
        target_f="${3:-}"
        if [[ "$target_f" == /data/* ]]; then
            [ -f "${MOCK_NPM_DATA}/${target_f#/data/}" ]
            exit $?
        fi
        [ -f "$target_f" ]
        exit $?
    fi
fi
exit 0
EOF

cat > "${MOCK_BIN}/systemctl" <<EOF
#!/bin/bash
MOCK_STATE="${MOCK_STATE}"
EOF
cat >> "${MOCK_BIN}/systemctl" <<'EOF'
printf '%s\n' "$*" >> "${MOCK_STATE}/systemctl.log"
enabled_file="${MOCK_STATE}/enabled_units.txt"
active_file="${MOCK_STATE}/active_units.txt"
has_now=0
prop_name=""
for _flg in "$@"; do
    case "$_flg" in
        --now) has_now=1 ;;
        --property=*) prop_name="${_flg#--property=}" ;;
    esac
done
_add_unit_to() {
    local f="$1" u="$2"
    touch "$f"
    grep -qxF -- "$u" "$f" 2>/dev/null || printf '%s\n' "$u" >> "$f"
}
_del_unit_from() {
    local f="$1" u="$2" tmp=""
    if [ -f "$f" ]; then
        tmp="${f}.tmp"
        grep -vxF -- "$u" "$f" > "$tmp" || true
        mv "$tmp" "$f"
    fi
}
while [ "$#" -gt 0 ] && [[ "$1" == -* ]]; do
    if [ "$1" = "-p" ] && [ "$#" -ge 2 ]; then
        prop_name="$2"
        shift 2
        continue
    fi
    shift
done
case "${1:-}" in
    enable)
        shift
        for u in "$@"; do
            [[ "$u" == -* ]] && continue
            _add_unit_to "$enabled_file" "$u"
            [ "$has_now" -eq 1 ] && _add_unit_to "$active_file" "$u"
        done
        exit 0
        ;;
    disable)
        shift
        for u in "$@"; do
            [[ "$u" == -* ]] && continue
            _del_unit_from "$enabled_file" "$u"
            [ "$has_now" -eq 1 ] && _del_unit_from "$active_file" "$u"
        done
        exit 0
        ;;
    start|restart|reload-or-restart)
        shift
        for u in "$@"; do
            [[ "$u" == -* ]] && continue
            _add_unit_to "$active_file" "$u"
        done
        exit 0
        ;;
    stop)
        shift
        for u in "$@"; do
            [[ "$u" == -* ]] && continue
            _del_unit_from "$active_file" "$u"
        done
        exit 0
        ;;
    is-enabled)
        unit=""
        for _u in "$@"; do
            [[ "$_u" == -* ]] || unit="$_u"
        done
        if [ -n "$unit" ] && [ -f "$enabled_file" ] && grep -qxF -- "$unit" "$enabled_file"; then
            exit 0
        fi
        exit 1
        ;;
    is-active)
        unit=""
        for _u in "$@"; do
            [[ "$_u" == -* ]] || unit="$_u"
        done
        if [ "$unit" = "firewalld" ] || [ "$unit" = "firewalld.service" ]; then
            if [ "${SETIP_MOCK_FIREWALLD:-0}" = "1" ]; then
                exit 0
            fi
        fi
        if [ -n "$unit" ] && [ -f "$active_file" ] && grep -qxF -- "$unit" "$active_file"; then
            exit 0
        fi
        exit 1
        ;;
    show)
        unit=""
        for _u in "$@"; do
            [[ "$_u" == -* ]] || unit="$_u"
        done
        case "$prop_name" in
            Listen)
                if [ -n "${SETIP_MOCK_SSH_SOCKET_LISTEN:-}" ] && { [ "$unit" = "ssh.socket" ] || [ "$unit" = "sshd.socket" ]; }; then
                    printf '%s\n' "$SETIP_MOCK_SSH_SOCKET_LISTEN"
                fi
                ;;
            ActiveState)
                if [ -n "$unit" ] && [ -f "$active_file" ] && grep -qxF -- "$unit" "$active_file"; then
                    printf 'active\n'
                else
                    printf 'inactive\n'
                fi
                ;;
            UnitFileState)
                if [ -n "$unit" ] && [ -f "$enabled_file" ] && grep -qxF -- "$unit" "$enabled_file"; then
                    printf 'enabled\n'
                else
                    printf 'disabled\n'
                fi
                ;;
        esac
        exit 0
        ;;
esac
exit 0
EOF

cat > "${MOCK_BIN}/crontab" <<EOF
#!/bin/bash
set -Eeuo pipefail
CRON_FILE="${MOCK_STATE}/crontab.txt"
if [ "\${1:-}" = "-l" ]; then
    if [ -f "\$CRON_FILE" ]; then
        cat "\$CRON_FILE"
        exit 0
    fi
    exit 1
elif [ "\${1:-}" = "-r" ]; then
    rm -f "\$CRON_FILE"
    exit 0
elif [ "\${1:-}" = "-" ]; then
    cat > "\$CRON_FILE"
    exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/ss" <<'EOF'
#!/bin/bash
printf 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port\n'
exit 0
EOF

chmod +x "${MOCK_BIN}/curl" "${MOCK_BIN}/nft" "${MOCK_BIN}/iptables" "${MOCK_BIN}/iptables-nft" \
    "${MOCK_BIN}/ufw" "${MOCK_BIN}/firewall-cmd" "${MOCK_BIN}/conntrack" "${MOCK_BIN}/sysctl" \
    "${MOCK_BIN}/docker" "${MOCK_BIN}/podman" "${MOCK_BIN}/systemctl" "${MOCK_BIN}/crontab" "${MOCK_BIN}/ss"

for _mb in "${MOCK_BIN}"/*; do
    if bash -n "$_mb"; then
        pass "Mock 脚本语法校验通过: $(basename "$_mb")"
    else
        fail "Mock 脚本语法校验失败: $(basename "$_mb")"
    fi
done

MOCK_BIN_PODMAN="${TEST_ROOT}/mock_bin_podman"
MOCK_BIN_NOCRON="${TEST_ROOT}/mock_bin_nocron"
mkdir -p "$MOCK_BIN_PODMAN" "$MOCK_BIN_NOCRON"
for _mb in "${MOCK_BIN}"/*; do
    _bn="$(basename "$_mb")"
    if [ "$_bn" != "docker" ]; then
        ln -sf "$_mb" "${MOCK_BIN_PODMAN}/${_bn}"
    fi
    if [ "$_bn" != "crontab" ]; then
        ln -sf "$_mb" "${MOCK_BIN_NOCRON}/${_bn}"
    fi
done

ORIG_SYS_PATH="$PATH"
export PATH="${MOCK_BIN}:${PATH}"
export SETIP_DIR="$MOCK_SETIP_DIR"
export SETIP_BIN_PATH="$MOCK_SETIP_BIN"
export SETIP_SYSTEMD_DIR="$MOCK_SYSTEMD_DIR"
export SETIP_SYSCTL_DIR="$MOCK_SYSCTL_DIR"
export SETIP_LEGACY_ROOT_DIR="$MOCK_LEGACY_ROOT"
export SETIP_NO_ROOT_CHECK=1
export SETIP_ALLOW_UNSIGNED_DATA=1
export SETIP_SKIP_DEPS=1
export SETIP_SKIP_SYSCTL=1
export SETIP_BASE_URL="https://mock.local/iplist/data"
export SETIP_SKIP_PROC_SSH=1
printf 'Port 22\n' > "${TEST_ROOT}/mock_sshd_config"
export SETIP_SSHD_CONFIG="${TEST_ROOT}/mock_sshd_config"
export NO_COLOR=1
unset SSH_CONNECTION SSH_CLIENT

write_conf() {
    local enable_npm="$1"
    local enable_fw="$2"
    local enable_pf="$3"
    local extra_allow="$4"
    local rules_block="$5"
    local pf_rules_block="$6"
    cat > "${MOCK_SETIP_DIR}/geoip.conf" <<EOF
PROXY=""
BASE_URL="https://mock.local/iplist/data"
ENABLE_NPM="${enable_npm}"
NPM_RUNTIME="docker"
NPM_CONTAINER="npm"
NPM_OUT_DIR="${MOCK_NPM_DATA}/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="no"
ENABLE_FW="${enable_fw}"
LOCAL_ALLOW="yes"
IPV6_MODE="drop"
EXTRA_ALLOW="${extra_allow}"
ENABLE_SSH_ROLLBACK="yes"
SSH_ROLLBACK_TIMEOUT="60"
ENABLE_PF="${enable_pf}"
PF_DNS_CRON="yes"
ENABLE_CRON="yes"
CRON_SCHEDULE="30 4 * * 2"
RULES=(
${rules_block}
)
PF_RULES=(
${pf_rules_block}
)
EOF
}

# -------------------- 4. NPM 自动检测测试 --------------------
printf '\n=== 3. NPM 自动检测测试 ===\n'
det_out="$("$SETIP_SH" detect-npm)"
assert_contains "$det_out" "docker" "detect-npm 识别 Docker 运行方式"
assert_contains "$det_out" "npm" "detect-npm 识别容器名 npm"
assert_not_contains "$det_out" "npm-db" "detect-npm 排除伴生数据库容器 npm-db"
assert_contains "$det_out" "${MOCK_NPM_DATA}/geoip" "detect-npm 解析宿主机 /data 挂载路径"

# -------------------- 5. GeoIP 防火墙 + 端口转发 + DOCKER-USER + NPM 生成与 pf-refresh 测试 --------------------
printf '\n=== 4. GeoIP 防火墙、端口转发加速、DOCKER-USER 兼容、pf-refresh 与 NPM 生成测试 ===\n'
cat > "${MOCK_SETIP_DIR}/geoip.conf" <<EOF
PROXY=""
BASE_URL="https://mock.local/iplist/data"
ENABLE_NPM="yes"
NPM_RUNTIME="docker"
NPM_CONTAINER="npm"
NPM_OUT_DIR="${MOCK_NPM_DATA}/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="yes"
ENABLE_FW="yes"
LOCAL_ALLOW="yes"
IPV6_MODE="drop"
EXTRA_ALLOW="1.2.3.4,203.0.113.0/24"
ENABLE_SSH_ROLLBACK="yes"
SSH_ROLLBACK_TIMEOUT="60"
ENABLE_PF="yes"
PF_DNS_CRON="yes"
ENABLE_CRON="yes"
CRON_SCHEDULE="30 4 * * 2"
RULES=(
    "gx|55822"
    "gx,hb,gd|gx_hb_gd"
)
PF_RULES=(
    "8096|Emby.Example.COM.|8096|tcp|emby"
    "9000|198.51.100.10|9000|both|game"
)
EOF

# 预先放置一个被引用旧文件 (450000.conf) 与一个孤立旧文件 (999999.conf)
printf 'allow 1.1.1.1/32;\ndeny all;\n' > "${MOCK_NPM_DATA}/geoip/450000.conf"
printf 'allow 2.2.2.2/32;\ndeny all;\n' > "${MOCK_NPM_DATA}/geoip/999999.conf"
printf 'server {\n    include /data/geoip/450000.conf;\n}\n' > "${MOCK_NPM_DATA}/nginx/proxy_host/1.conf"

apply_out="$(SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null 2>&1)"
assert_contains "$apply_out" "setip_geoip" "setip apply 成功应用 GeoIP nftables"
assert_contains "$apply_out" "setip_forward" "setip apply 成功应用端口转发 nftables"
assert_contains "$apply_out" "450000.conf" "被引用旧文件 450000.conf 发出强警告并保留"

assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "table inet setip_geoip 已加载"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "table ip setip_forward 已加载"
assert_file_exists "${MOCK_SETIP_DIR}/fw-rules.nft" "fw-rules.nft 已生成"
assert_file_exists "${MOCK_SETIP_DIR}/pf-rules.nft" "pf-rules.nft 已生成"
assert_file_exists "${MOCK_SYSTEMD_DIR}/setip-geoip.service" "setip-geoip.service 已生成"

systemd_content="$(< "${MOCK_SYSTEMD_DIR}/setip-geoip.service")"
assert_contains "$systemd_content" "nftables.service" "setip-geoip.service 在 After= 中包含 nftables.service"
assert_contains "$systemd_content" "DOCKER-USER" "setip-geoip.service 开机加载时同步 DOCKER-USER 兼容规则"
systemd_exec_line="$(grep -m1 '^ExecStart=' "${MOCK_SYSTEMD_DIR}/setip-geoip.service" || true)"
assert_not_contains "$systemd_exec_line" "/bin/sh -ec" "setip-geoip.service ExecStart 不再使用 -ec 串行阻断"
assert_contains "$systemd_exec_line" "/bin/sh -c" "setip-geoip.service ExecStart 使用独立加载子 shell"
assert_contains "$systemd_exec_line" "fw-rules.nft" "setip-geoip.service ExecStart 包含 fw-rules.nft"
assert_contains "$systemd_exec_line" "pf-rules.nft" "setip-geoip.service ExecStart 包含 pf-rules.nft"
assert_contains "$systemd_exec_line" "||" "setip-geoip.service ExecStart 对 FW/PF 独立容错不串行阻断"

# 验证 GeoIP nftables 内容与规则顺序（含 counter + 零误伤未配置端口 + 不影响 Docker 容器出站）
nft_content="$(< "${MOCK_SETIP_DIR}/fw-rules.nft")"
assert_contains "$nft_content" "table inet setip_geoip" "GeoIP nft 表名正确"
assert_contains "$nft_content" "policy accept;" "GeoIP chain 使用 policy accept 不干扰未配置端口"
assert_contains "$nft_content" "ct state established,related accept" "GeoIP 首条放行 established,related"
assert_contains "$nft_content" 'iifname "lo" accept' "GeoIP 放行 loopback"
assert_contains "$nft_content" "fib daddr type != local accept" "GeoIP 放行非本机目标流量（零干扰 Docker 容器出站）"
assert_contains "$nft_content" "116.10.0.0/22" "广西 4 个相邻 /24 网段折叠为 116.10.0.0/22"
assert_contains "$nft_content" "set extra" "逗号分隔 EXTRA_ALLOW 生成 set extra"
assert_contains "$nft_content" "1.2.3.4" "逗号分隔 EXTRA_ALLOW 包含 1.2.3.4"
assert_contains "$nft_content" "203.0.113.0/24" "逗号分隔 EXTRA_ALLOW 包含 203.0.113.0/24"
assert_contains "$nft_content" "ip saddr @extra counter accept" "GeoIP chain 引用 @extra 并带 counter"
assert_contains "$nft_content" "tcp dport 55822 ip saddr != @fw_1 counter drop" "TCP 55822 规则带 counter 正确"
assert_contains "$nft_content" "udp dport 55822 ip saddr != @fw_1 counter drop" "UDP 55822 规则带 counter 正确"
assert_contains "$nft_content" "meta nfproto ipv6 tcp dport 55822 counter drop" "IPv6 TCP 55822 拦截规则带 counter 正确"
assert_contains "$nft_content" "meta nfproto ipv6 udp dport 55822 counter drop" "IPv6 UDP 55822 拦截规则带 counter 正确"
assert_not_contains "$nft_content" "dport 80" "未配置端口 80 未被拦截"
assert_not_contains "$nft_content" "dport 443" "未配置端口 443 未被拦截"

line_ct="$(grep -m1 -nF -- 'ct state established,related accept' "${MOCK_SETIP_DIR}/fw-rules.nft" | cut -d: -f1 || true)"
line_lo="$(grep -m1 -nF -- 'iifname "lo" accept' "${MOCK_SETIP_DIR}/fw-rules.nft" | cut -d: -f1 || true)"
line_nonlocal="$(grep -m1 -nF -- 'fib daddr type != local accept' "${MOCK_SETIP_DIR}/fw-rules.nft" | cut -d: -f1 || true)"
line_drop="$(grep -m1 -nF -- ' drop' "${MOCK_SETIP_DIR}/fw-rules.nft" | cut -d: -f1 || true)"
if [ -n "$line_ct" ] && [ -n "$line_lo" ] && [ -n "$line_nonlocal" ] && [ -n "$line_drop" ] \
    && [ "$line_ct" -lt "$line_lo" ] && [ "$line_lo" -lt "$line_nonlocal" ] && [ "$line_nonlocal" -lt "$line_drop" ]; then
    pass "GeoIP 规则顺序正确: established,related -> lo -> fib daddr type != local -> drop"
else
    fail "GeoIP 规则顺序异常 (ct=${line_ct}, lo=${line_lo}, nonlocal=${line_nonlocal}, drop=${line_drop})"
fi

# 验证 Port Forwarding nftables 内容（fib daddr type local + ct mark + counter + 无无效 chain forward）
pf_content="$(< "${MOCK_SETIP_DIR}/pf-rules.nft")"
assert_contains "$pf_content" "table ip setip_forward" "端口转发 nft 表名正确"
assert_contains "$pf_content" "priority -110" "端口转发 prerouting 优先级为 -110"
assert_contains "$pf_content" "priority 110" "端口转发 postrouting 优先级为 110"
assert_not_contains "$pf_content" "chain forward" "pf-rules.nft 不再包含无效的 chain forward"
assert_contains "$pf_content" "fib daddr type local tcp dport 8096 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 203.0.113.50:8096" "Emby TCP 8096 fib+ct-mark+counter DNAT 规则正确"
assert_contains "$pf_content" "ct mark & 0xffff0000 == 0x5e710000 ip daddr 203.0.113.50 tcp dport 8096 counter masquerade" "Emby ct-mark+counter 定向 masquerade 规则正确"
assert_contains "$pf_content" "fib daddr type local tcp dport 9000 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.10:9000" "both 协议 TCP fib+ct-mark+counter DNAT 规则正确"
assert_contains "$pf_content" "fib daddr type local udp dport 9000 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.10:9000" "both 协议 UDP fib+ct-mark+counter DNAT 规则正确"
assert_contains "$pf_content" "ct mark & 0xffff0000 == 0x5e710000 ip daddr 198.51.100.10 tcp dport 9000 counter masquerade" "both 协议 TCP ct-mark+counter masquerade 规则正确"
assert_contains "$pf_content" "ct mark & 0xffff0000 == 0x5e710000 ip daddr 198.51.100.10 udp dport 9000 counter masquerade" "both 协议 UDP ct-mark+counter masquerade 规则正确"

# 验证域名大小写与末尾点号已规范化写入 pf-dns.json
assert_file_exists "${MOCK_SETIP_DIR}/pf-dns.json" "pf-dns.json 已写入"
pf_dns_json="$(< "${MOCK_SETIP_DIR}/pf-dns.json")"
assert_contains "$pf_dns_json" '"emby.example.com"' "域名 Emby.Example.COM. 规范化为小写无尾点 emby.example.com"
assert_not_contains "$pf_dns_json" 'Emby.Example.COM.' "pf-dns.json 不保留未规范化域名"

# 验证 mock iptables DOCKER-USER 兼容规则已写入
assert_file_exists "${MOCK_STATE}/iptables_docker_user.txt" "iptables DOCKER-USER 状态文件已创建"
ipt_state="$(< "${MOCK_STATE}/iptables_docker_user.txt")"
assert_contains "$ipt_state" "DOCKER-USER" "iptables 已向 DOCKER-USER 链插入规则"
assert_contains "$ipt_state" "0x5e710000/0xffff0000" "DOCKER-USER 规则匹配 connmark 0x5e710000/0xffff0000"
assert_contains "$ipt_state" "setip-forward" "DOCKER-USER 规则包含 setip-forward 注释标记"
assert_contains "$ipt_state" "ACCEPT" "DOCKER-USER 规则动作为 ACCEPT"

# 验证 crontab 同时包含自动更新与域名转发刷新
assert_file_exists "${MOCK_STATE}/crontab.txt" "crontab 已写入"
cron_content="$(< "${MOCK_STATE}/crontab.txt")"
assert_contains "$cron_content" "# setip-geoip-auto-update" "crontab 包含 GeoIP 自动更新任务"
assert_contains "$cron_content" "# setip-pf-dns-refresh" "存在域名转发规则时 crontab 包含 pf-refresh 任务"

# 验证 pf-refresh（IP 未变不重复重载，IP 变化自动更新）
apply_count_before="$(wc -l < "${MOCK_STATE}/nft_apply.log" | tr -d '[:space:]')"
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" pf-refresh </dev/null >/dev/null
apply_count_same="$(wc -l < "${MOCK_STATE}/nft_apply.log" | tr -d '[:space:]')"
assert_eq "$apply_count_before" "$apply_count_same" "pf-refresh 在域名 IP 未变化时不触发多余重载"

SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" pf-refresh </dev/null >/dev/null
apply_count_changed="$(wc -l < "${MOCK_STATE}/nft_apply.log" | tr -d '[:space:]')"
if [ "$apply_count_changed" -gt "$apply_count_same" ]; then
    pass "pf-refresh 在域名 IP 变化时触发 nft 重载"
else
    fail "pf-refresh 在域名 IP 变化时未触发 nft 重载"
fi
pf_updated="$(< "${MOCK_STATE}/nft_tables/ip_setip_forward")"
assert_contains "$pf_updated" "fib daddr type local tcp dport 8096 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 203.0.113.99:8096" "pf-refresh 已将 DNAT 目标更新为 203.0.113.99"
assert_contains "$pf_updated" "ct mark & 0xffff0000 == 0x5e710000 ip daddr 203.0.113.99 tcp dport 8096 counter masquerade" "pf-refresh 已将 ct-mark masquerade 更新为 203.0.113.99"

status_active_out="$("$SETIP_SH" status </dev/null 2>&1)"
assert_contains "$status_active_out" "203.0.113.99" "setip status 展示域名转发当前解析 IP 203.0.113.99"

# -------------------- 6. NPM 规则文件、回滚与空 proxy_host 不阻塞测试 --------------------
printf '\n=== 5. NPM .conf 生成、残留保护、回滚与空 proxy_host 非阻塞测试 ===\n'
for f in china.conf cn.conf gx.conf hb.conf gd.conf bj.conf mo.conf gx_hb_gd.conf; do
    assert_file_exists "${MOCK_NPM_DATA}/geoip/${f}" "NPM 规则文件 ${f} 已生成"
done
gx_conf="$(< "${MOCK_NPM_DATA}/geoip/gx.conf")"
assert_contains "$gx_conf" "allow 1.2.3.4/32;" "gx.conf 包含 EXTRA_ALLOW"
assert_contains "$gx_conf" "allow 116.10.0.0/22;" "gx.conf 包含折叠后的广西网段"
assert_contains "$gx_conf" "deny all;" "gx.conf 以 deny all; 结尾"

combo_conf="$(< "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf")"
assert_contains "$combo_conf" "广西(gx)+湖北(hb)+广东(gd)" "gx_hb_gd.conf 注释含多省信息"
assert_contains "$combo_conf" "deny all;" "gx_hb_gd.conf 以 deny all; 结尾"

assert_file_exists "${MOCK_NPM_DATA}/geoip/450000.conf" "仍被引用的 450000.conf 未被误删"
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/999999.conf" "未被引用的 999999.conf 已自动清理"
assert_file_exists "${MOCK_STATE}/nginx_reloaded" "Nginx 已触发 reload"

# nginx -t 失败自动回滚
printf '# SENTINEL_BEFORE_ROLLBACK\nallow 9.9.9.9/32;\ndeny all;\n' > "${MOCK_NPM_DATA}/geoip/gx.conf"
touch "${MOCK_STATE}/nginx_fail"
if SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "nginx -t 失败时 apply 应返回非零"
else
    pass "nginx -t 失败时 apply 正确报错"
fi
rm -f "${MOCK_STATE}/nginx_fail"
gx_after_rb="$(< "${MOCK_NPM_DATA}/geoip/gx.conf")"
assert_contains "$gx_after_rb" "SENTINEL_BEFORE_ROLLBACK" "nginx -t 失败后 gx.conf 已自动回滚"

# 回归测试：空 proxy_host/ 目录 + 启用 nullglob + 开放 stdin（无 </dev/null）时 find_proxy_host_refs 不得挂起
empty_npm_dir="${TEST_ROOT}/empty_npm_test"
mkdir -p "${empty_npm_dir}/geoip" "${empty_npm_dir}/nginx/proxy_host"
fphr_fifo="${TEST_ROOT}/fphr_stdin.fifo"
mkfifo "$fphr_fifo"
exec 3<>"$fphr_fifo"
set +e
timeout 3 bash -c '
    SETIP_LIB_ONLY=1
    source "$1"
    unset SETIP_NPM_PROXY_HOST_DIR
    NPM_OUT_DIR="$2"
    NPM_RUNTIME="docker"
    shopt -s nullglob
    find_proxy_host_refs "450000.conf"
' _ "$SETIP_SH" "${empty_npm_dir}/geoip" <&3 >/dev/null 2>&1
fphr_rc=$?
set -e
exec 3>&-
rm -f "$fphr_fifo"
if [ "$fphr_rc" -eq 124 ]; then
    fail "空 proxy_host/ 目录调用 find_proxy_host_refs 发生 stdin 阻塞超时"
elif [ "$fphr_rc" -eq 1 ]; then
    pass "空 proxy_host/ 目录（无 </dev/null）调用 find_proxy_host_refs 立即返回 1 且不阻塞"
else
    fail "空 proxy_host/ 目录调用 find_proxy_host_refs 返回异常状态码 (${fphr_rc})"
fi

# -------------------- 6.5 v1.3.0 离线 IP 测试、缓存优先局部应用与 npm-list 测试 --------------------
printf '\n=== 6. v1.3.0 离线 IP 测试、缓存优先局部应用与 npm-list 测试 ===\n'

# setip test <IP> [端口]
set +e
test_gx_out="$("$SETIP_SH" test 116.10.0.1 55822 </dev/null 2>&1)"
test_gx_rc=$?
set -e
assert_eq "0" "$test_gx_rc" "setip test 116.10.0.1 55822 返回 0"
assert_contains "$test_gx_out" "ALLOW" "setip test 116.10.0.1 55822 输出 ALLOW"
assert_contains "$test_gx_out" "广西" "setip test 116.10.0.1 55822 识别命中广西"

set +e
test_drop_out="$("$SETIP_SH" test 8.8.8.8 55822 </dev/null 2>&1)"
test_drop_rc=$?
set -e
assert_eq "0" "$test_drop_rc" "setip test 8.8.8.8 55822 返回 0"
assert_contains "$test_drop_out" "DROP" "setip test 8.8.8.8 55822 输出 DROP"

set +e
test_open_out="$("$SETIP_SH" test 8.8.8.8 80 </dev/null 2>&1)"
test_open_rc=$?
set -e
assert_eq "0" "$test_open_rc" "setip test 8.8.8.8 80 返回 0"
assert_contains "$test_open_out" "ALLOW" "setip test 8.8.8.8 80 未限制端口输出 ALLOW"

set +e
test_overview_out="$("$SETIP_SH" test 116.10.0.1 </dev/null 2>&1)"
test_overview_rc=$?
set -e
assert_eq "0" "$test_overview_rc" "setip test 116.10.0.1 无端口总览返回 0"
assert_contains "$test_overview_out" "116.10.0.1" "setip test 116.10.0.1 总览包含目标 IP"
assert_contains "$test_overview_out" "55822" "setip test 116.10.0.1 总览包含受限端口 55822"
assert_contains "$test_overview_out" "ALLOW" "setip test 116.10.0.1 总览输出 ALLOW"

if "$SETIP_SH" test invalid_ip </dev/null >/dev/null 2>&1; then
    fail "setip test invalid_ip 应返回非零"
else
    pass "setip test invalid_ip 正确返回非零"
fi
if "$SETIP_SH" test </dev/null >/dev/null 2>&1; then
    fail "setip test 缺 IP 参数应返回非零"
else
    pass "setip test 缺 IP 参数正确返回非零"
fi

# 局部应用（缓存齐全时 0 次调用 curl）与 --refresh 强制联网刷新
rm -f "${MOCK_STATE}/nft_tables/inet_setip_geoip" \
    "${MOCK_STATE}/nft_tables/ip_setip_forward" \
    "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" \
    "${MOCK_STATE}/nginx_reloaded" \
    "${MOCK_STATE}/curl_calls.log"

SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" apply --pf </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "setip apply --pf 仅加载 table ip setip_forward"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "setip apply --pf 不加载 table inet setip_geoip"
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" "setip apply --pf 不触碰 NPM 文件"
if [ -s "${MOCK_STATE}/curl_calls.log" ]; then
    fail "setip apply --pf 不应调用 curl"
else
    pass "setip apply --pf 0 次调用 curl"
fi

"$SETIP_SH" apply --fw </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "setip apply --fw 在缓存齐全时即刻加载 table inet setip_geoip"
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" "setip apply --fw 不触碰 NPM 文件"
if [ -s "${MOCK_STATE}/curl_calls.log" ]; then
    fail "缓存齐全时 setip apply --fw 不应调用 curl"
else
    pass "缓存齐全时 setip apply --fw 0 次调用 curl"
fi

"$SETIP_SH" apply --npm </dev/null >/dev/null
assert_file_exists "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" "setip apply --npm 在缓存齐全时生成 gx_hb_gd.conf"
assert_file_exists "${MOCK_STATE}/nginx_reloaded" "setip apply --npm 触发 Nginx reload"
if [ -s "${MOCK_STATE}/curl_calls.log" ]; then
    fail "缓存齐全时 setip apply --npm 不应调用 curl"
else
    pass "缓存齐全时 setip apply --npm 0 次调用 curl"
fi

rm -f "${MOCK_STATE}/curl_calls.log"
"$SETIP_SH" apply --npm --refresh </dev/null >/dev/null
if [ -s "${MOCK_STATE}/curl_calls.log" ]; then
    pass "setip apply --npm --refresh 强制调用 curl 刷新缓存"
else
    fail "setip apply --npm --refresh 应强制调用 curl 刷新缓存"
fi

# setip npm-list
npm_list_out="$("$SETIP_SH" npm-list </dev/null 2>&1)"
assert_contains "$npm_list_out" "include /data/geoip/china.conf;" "setip npm-list 输出 china.conf 引用"
assert_contains "$npm_list_out" "include /data/geoip/gx.conf;" "setip npm-list 输出 gx.conf 引用"
assert_contains "$npm_list_out" "include /data/geoip/gx_hb_gd.conf;" "setip npm-list 输出自定义组 gx_hb_gd.conf 引用"

# -------------------- 7. 安全护栏与 P0/P1 回归测试 --------------------
printf '\n=== 7. 安全校验护栏与 P0/P1 回归测试 ===\n'

# v1.4.0 EXTRA_ALLOW 支持合法 IPv6 地址/CIDR，同时拒绝 ::/0 与组播地址
sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW="2001:db8::1,240e::\/32"/' "${MOCK_SETIP_DIR}/geoip.conf"
if SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" apply --fw --npm </dev/null >/dev/null 2>&1; then
    pass "EXTRA_ALLOW 支持 IPv6 (2001:db8::1,240e::/32) 并成功应用"
else
    fail "EXTRA_ALLOW 应接受合法 IPv6 地址/CIDR (2001:db8::1,240e::/32)"
fi
fw_v6_nft="$(< "${MOCK_SETIP_DIR}/fw-rules.nft")"
assert_contains "$fw_v6_nft" "set extra6" "IPv6 EXTRA_ALLOW 生成 set extra6"
assert_contains "$fw_v6_nft" "ip6 saddr @extra6 counter accept" "IPv6 EXTRA_ALLOW 生成 ip6 saddr @extra6 counter accept"
gx_v6_conf="$(< "${MOCK_NPM_DATA}/geoip/gx.conf")"
assert_contains "$gx_v6_conf" "allow 2001:db8::1/128;" "NPM gx.conf 包含 IPv6 EXTRA_ALLOW 2001:db8::1/128"
assert_contains "$gx_v6_conf" "allow 240e::/32;" "NPM gx.conf 包含 IPv6 EXTRA_ALLOW 240e::/32"
v6_allow_out="$("$SETIP_SH" test 2001:db8::1 55822 </dev/null 2>&1)"
assert_contains "$v6_allow_out" "ALLOW" "setip test 2001:db8::1 55822 命中 IPv6 EXTRA_ALLOW 返回 ALLOW"
v6_drop_out="$("$SETIP_SH" test 2001:db8::2 55822 </dev/null 2>&1)"
assert_contains "$v6_drop_out" "DROP" "setip test 2001:db8::2 55822 未命中白名单返回 DROP"

sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW="::\/0"/' "${MOCK_SETIP_DIR}/geoip.conf"
if SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "EXTRA_ALLOW 包含 ::/0 应被拒绝"
else
    pass "EXTRA_ALLOW 拒绝 ::/0 生效"
fi

sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW="ff02::1"/' "${MOCK_SETIP_DIR}/geoip.conf"
if SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "EXTRA_ALLOW 包含 IPv6 组播 ff02::1 应被拒绝"
else
    pass "EXTRA_ALLOW 拒绝 IPv6 组播 ff02::1 生效"
fi

# 重复端口拒绝
write_conf "no" "yes" "no" "" '    "gx|55822"
    "gd|55822 8080"' ""
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "重复端口配置应被拒绝"
else
    pass "重复端口冲突已拒绝"
fi

# 保留 NPM 组名 (gd|china) 拒绝
write_conf "yes" "no" "no" "" '    "gd|china"' ""
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "保留 NPM 组名 gd|china 应被拒绝"
else
    pass "保留 NPM 组名 gd|china 已拒绝"
fi

# 重复 NPM 组名拒绝
write_conf "yes" "no" "no" "" '    "gx|dupgrp"
    "gd|dupgrp"' ""
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "重复 NPM 组名应被拒绝"
else
    pass "重复 NPM 组名已拒绝"
fi

# 纯数字 NPM 组名（70000 / 022）被引擎拒绝
write_conf "yes" "no" "no" "" '    "gx|70000"' ""
if "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "纯数字 NPM 组名 gx|70000 应被引擎拒绝"
else
    pass "纯数字 NPM 组名 gx|70000 已被引擎拒绝"
fi
write_conf "yes" "no" "no" "" '    "gx|022"' ""
if "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "纯数字 NPM 组名 gx|022 应被引擎拒绝"
else
    pass "纯数字 NPM 组名 gx|022 已被引擎拒绝"
fi

# 前导零端口 (gx|08096) 拒绝
write_conf "no" "yes" "no" "" '    "gx|08096"' ""
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "前导零端口 gx|08096 应被拒绝"
else
    pass "前导零端口 gx|08096 已拒绝"
fi

# 越界端口 (gx|99999) 拒绝
write_conf "no" "yes" "no" "" '    "gx|99999"' ""
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "越界端口 gx|99999 应被拒绝"
else
    pass "越界端口 gx|99999 已拒绝"
fi

# 回环地址与 0.0.0.0 PF 目标拒绝
write_conf "no" "no" "yes" "" "" '    "8097|127.0.0.1|8097|tcp|bad"'
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "回环地址 PF 目标 8097|127.0.0.1|8097|tcp|bad 应被拒绝"
else
    pass "回环地址 PF 目标 127.0.0.1 已拒绝"
fi

write_conf "no" "no" "yes" "" "" '    "8097|0.0.0.0|8097|tcp|bad"'
if "$SETIP_SH" apply --pf </dev/null >/dev/null 2>&1; then
    fail "未指定地址 PF 目标 8097|0.0.0.0|8097|tcp|bad 应被引擎拒绝"
else
    pass "未指定地址 PF 目标 0.0.0.0 已被引擎拒绝"
fi

# 同端口分协议转发 (8443/tcp + 8443/udp) 合法共存，冲突 (8443/both) 拒绝
write_conf "no" "no" "yes" "" "" '    "8443|198.51.100.10|8443|tcp|web_tcp"
    "8443|198.51.100.11|8443|udp|web_udp"'
if "$SETIP_SH" apply --pf </dev/null >/dev/null 2>&1; then
    pass "同端口分协议转发 8443/tcp + 8443/udp 合法共存"
else
    fail "同端口分协议转发 8443/tcp + 8443/udp 应允许共存"
fi
pf_split_content="$(< "${MOCK_SETIP_DIR}/pf-rules.nft")"
assert_contains "$pf_split_content" "tcp dport 8443 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.10:8443" "8443/tcp 分协议 DNAT 规则正确"
assert_contains "$pf_split_content" "udp dport 8443 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.11:8443" "8443/udp 分协议 DNAT 规则正确"

write_conf "no" "no" "yes" "" "" '    "8443|198.51.100.10|8443|tcp|web_tcp"
    "8443|198.51.100.11|8443|both|web_both"'
if "$SETIP_SH" apply --pf </dev/null >/dev/null 2>&1; then
    fail "同端口冲突转发 8443/tcp + 8443/both 应被拒绝"
else
    pass "同端口冲突转发 8443/tcp + 8443/both 已拒绝"
fi

# SSH 端口 PF 转发 (55822) 拒绝
write_conf "no" "no" "yes" "" "" '    "55822|198.51.100.10|55822|tcp|bad"'
if SSH_CONNECTION="116.10.0.1 54321 1.1.1.1 55822" "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "转发 SSH 端口 55822 应被拒绝"
else
    pass "转发 SSH 端口 55822 已拒绝"
fi

# P1 回归：SETIP_BASE_URL 临时覆盖后执行 save_config 不污染 geoip.conf 的 BASE_URL
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
sed -i 's|^BASE_URL=.*|BASE_URL="https://orig.example.com/iplist/data"|' "${MOCK_SETIP_DIR}/geoip.conf"
rt_base_url="$(
    SETIP_BASE_URL="https://temp-override.example.com/data" bash -c '
        SETIP_LIB_ONLY=1
        source "$1"
        load_config
        save_config
        printf "%s\n" "${RUNTIME_BASE_URL:-}"
    ' _ "$SETIP_SH"
)"
assert_eq "https://temp-override.example.com/data" "$rt_base_url" "SETIP_BASE_URL 临时覆盖写入 RUNTIME_BASE_URL"
conf_after_override="$(< "${MOCK_SETIP_DIR}/geoip.conf")"
assert_contains "$conf_after_override" 'BASE_URL="https://orig.example.com/iplist/data"' "save_config 保留 geoip.conf 原始 BASE_URL"
assert_not_contains "$conf_after_override" "temp-override.example.com" "SETIP_BASE_URL 临时覆盖未污染 geoip.conf"

sed -i 's|^BASE_URL=.*|BASE_URL="https://metowolf.github.io/iplist/data"|' "${MOCK_SETIP_DIR}/geoip.conf"
migrated_base_url="$(
    SETIP_BASE_URL="" bash -c '
        SETIP_LIB_ONLY=1
        source "$1"
        load_config
        printf "%s\n" "${BASE_URL:-}"
    ' _ "$SETIP_SH"
)"
assert_eq "https://raw.githubusercontent.com/yellowdking/setip/ip-data" "$migrated_base_url" "旧版默认 metowolf BASE_URL 自动平滑迁移至自托管 ip-data 分支"

# P0 回归：.fw_unconfirmed 阻止非交互 setip update 重载 FW（不破坏 PF/NPM），且 restore_fw_last_good 仅还原 FW 字段
write_conf "yes" "yes" "yes" "1.2.3.4" '    "gx|55822"
    "gx,hb,gd|gx_hb_gd"' '    "8096|emby.example.com|8096|tcp|emby"'
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_SETIP_DIR}/.fw_last_good.json" "FW 确认生效后生成 .fw_last_good.json 快照"
assert_contains "$(< "${MOCK_STATE}/nft_tables/inet_setip_geoip")" "116.10.0.0/22" "基线 FW 表已加载广西网段"

# 模拟后续修改了 FW(bj|55822) 且被回滚未确认，同时新增了 NPM 组与 PF 备注改动
write_conf "yes" "yes" "yes" "1.2.3.4" '    "bj|55822"
    "gx,hb,gd|gx_hb_gd"
    "gd,gx|south_cn"' '    "8096|emby.example.com|8096|tcp|emby_new"'
unconf_fw_hash="$(
    bash -c '
        SETIP_LIB_ONLY=1
        source "$1"
        load_config_readonly
        compute_module_hash fw
    ' _ "$SETIP_SH"
)"
printf '%s\n' "$unconf_fw_hash" > "${MOCK_SETIP_DIR}/.fw_unconfirmed"

set +e
unconf_upd_out="$(SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.88"}' "$SETIP_SH" update </dev/null 2>&1)"
unconf_upd_rc=$?
set -e
assert_eq "0" "$unconf_upd_rc" ".fw_unconfirmed 匹配当前 FW hash 时非交互 setip update 安全完成"
assert_contains "$unconf_upd_out" "[WARN]" ".fw_unconfirmed 命中时 setip update 输出 [WARN] 跳过 FW 告警"
fw_after_unconf="$(< "${MOCK_STATE}/nft_tables/inet_setip_geoip")"
assert_contains "$fw_after_unconf" "116.10.0.0/22" ".fw_unconfirmed 命中时保留原线上广西 FW 表未重载"
assert_not_contains "$fw_after_unconf" "41.0.0.0/24" ".fw_unconfirmed 命中时未将未确认北京规则写入线上 FW 表"
assert_contains "$(< "${MOCK_STATE}/nft_tables/ip_setip_forward")" "203.0.113.88:8096" ".fw_unconfirmed 跳过 FW 时 PF 仍正常更新为 203.0.113.88"
assert_file_exists "${MOCK_NPM_DATA}/geoip/south_cn.conf" ".fw_unconfirmed 跳过 FW 时 NPM 仍正常生成 south_cn.conf"

set +e
bash -c '
    SETIP_LIB_ONLY=1
    source "$1"
    load_config
    restore_fw_last_good
' _ "$SETIP_SH" </dev/null >/dev/null 2>&1
restore_rc=$?
set -e
assert_eq "0" "$restore_rc" "restore_fw_last_good 执行成功"
restored_conf="$(< "${MOCK_SETIP_DIR}/geoip.conf")"
assert_contains "$restored_conf" '"gx|55822"' "restore_fw_last_good 还原上次确认的 FW 规则 gx|55822"
assert_not_contains "$restored_conf" '"bj|55822"' "restore_fw_last_good 移除未确认的 FW 规则 bj|55822"
assert_contains "$restored_conf" '"gd,gx|south_cn"' "restore_fw_last_good 保留同会话新增的 NPM 组 south_cn"
assert_contains "$restored_conf" '"8096|emby.example.com|8096|tcp|emby_new"' "restore_fw_last_good 保留同会话修改的 PF 规则"
assert_file_not_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "restore_fw_last_good 清除 .fw_unconfirmed"
rm -f "${MOCK_SETIP_DIR}/.fw_unconfirmed" "${MOCK_NPM_DATA}/geoip/south_cn.conf"

# 容忍 .txt 中的 UTF-8 BOM + 行内 # 注释 + 单条畸形 CIDR（告警但不崩溃）
cp "${FIXTURE_DIR}/450000.txt" "${TEST_ROOT}/450000.txt.bak"
FIXTURE_DIR="$FIXTURE_DIR" python3 - <<'PY'
import os
from pathlib import Path

p = Path(os.environ["FIXTURE_DIR"]) / "450000.txt"
orig = p.read_text(encoding="utf-8").splitlines()
orig[0] = orig[0] + " # inline comment"
content = "\ufeff" + "\n".join([orig[0], "not-a-valid-cidr", *orig[1:]]) + "\n"
p.write_text(content, encoding="utf-8")
PY
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
set +e
bom_out="$("$SETIP_SH" apply </dev/null 2>&1)"
bom_rc=$?
set -e
mv "${TEST_ROOT}/450000.txt.bak" "${FIXTURE_DIR}/450000.txt"
assert_eq "0" "$bom_rc" "含 BOM / 行内 # 注释 / 畸形 CIDR 的 .txt 容错 apply 成功"
assert_contains "$bom_out" "[WARN]" "畸形 CIDR 行输出 [WARN] 告警"
bom_nft="$(< "${MOCK_SETIP_DIR}/fw-rules.nft")"
assert_contains "$bom_nft" "116.10.0.0/22" "含 BOM 与行内注释的 450000.txt 仍正确折叠 116.10.0.0/22"

# 部分 curl 失败自动回退 $CACHE_DIR（需先确保缓存包含 440000.txt）
write_conf "no" "yes" "no" "" '    "gx,gd|55822"' ""
"$SETIP_SH" apply </dev/null >/dev/null
touch "${MOCK_STATE}/curl_fail_partial"
set +e
cache_fb_out="$("$SETIP_SH" apply </dev/null 2>&1)"
cache_fb_rc=$?
set -e
rm -f "${MOCK_STATE}/curl_fail_partial"
assert_eq "0" "$cache_fb_rc" "部分 curl 下载失败时成功回退本地缓存"
assert_contains "$cache_fb_out" "回退使用本地缓存" "部分 curl 失败回退缓存时输出告警提示"

# 域名大小写/尾点规范化 + DNS 解析失败回退 pf-dns.json 缓存
write_conf "no" "no" "yes" "" "" '    "8096|Emby.Fallback.INVALID.|8096|tcp|emby"'
SETIP_MOCK_DNS_MAP='{"emby.fallback.invalid":"203.0.113.55"}' "$SETIP_SH" apply </dev/null >/dev/null
set +e
dns_fb_out="$(env -u SETIP_MOCK_DNS_MAP "$SETIP_SH" apply </dev/null 2>&1)"
dns_fb_rc=$?
set -e
assert_eq "0" "$dns_fb_rc" "DNS 解析失败时成功回退 pf-dns.json 缓存 IP"
assert_contains "$dns_fb_out" "203.0.113.55" "DNS 解析失败回退日志包含缓存 IP 203.0.113.55"
pf_fb_content="$(< "${MOCK_SETIP_DIR}/pf-rules.nft")"
assert_contains "$pf_fb_content" "counter dnat to 203.0.113.55:8096" "DNS 缓存回退后 pf-rules.nft 保持 counter dnat to 203.0.113.55:8096"

# SSH 防锁死拦截（标准 IPv4 与 IPv4-mapped IPv6 ::ffff:8.8.8.8）
write_conf "no" "yes" "yes" "" '    "gx|55822"' '    "8096|emby.example.com|8096|tcp|emby"'
if SSH_CONNECTION="8.8.8.8 54321 1.1.1.1 55822" SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "非白名单 SSH 客户端访问受限端口应触发防锁死中止"
else
    pass "SSH 防锁死在非交互模式下成功拦截"
fi

set +e
mapped_ssh_out="$(env -u SSH_CONNECTION SSH_CLIENT="::ffff:8.8.8.8 54321 55822" SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null 2>&1)"
mapped_ssh_rc=$?
set -e
if [ "$mapped_ssh_rc" -ne 0 ]; then
    pass "SSH_CLIENT=::ffff:8.8.8.8 触发防锁死中止"
else
    fail "SSH_CLIENT=::ffff:8.8.8.8 应触发防锁死中止"
fi
assert_contains "$mapped_ssh_out" "IPv4 (8.8.8.8)" "IPv4-mapped IPv6 识别为 ipv4_blocked 并解包为 8.8.8.8"
assert_not_contains "$mapped_ssh_out" "::ffff:8.8.8.8" "防锁死输出不再残留 ::ffff:8.8.8.8"

# 回归测试：交互/条件上下文 (apply_all || rc=$?) 中发生错误时绝不删除线上已生效表
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "条件上下文故障测试前 inet_setip_geoip 存在"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "条件上下文故障测试前 ip_setip_forward 存在"
sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW="::\/0"/' "${MOCK_SETIP_DIR}/geoip.conf"
set +e
(
    # shellcheck disable=SC2034
    SETIP_LIB_ONLY=1
    # shellcheck source=/dev/null
    source "$SETIP_SH"
    load_config
    rc=0
    apply_all || rc=$?
    exit "$rc"
) </dev/null >/dev/null 2>&1
cond_apply_rc=$?
set -e
if [ "$cond_apply_rc" -ne 0 ]; then
    pass "apply_all || rc=\$? 在配置非法时显式返回非零"
else
    fail "apply_all || rc=\$? 在配置非法时应返回非零"
fi
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "apply_all 失败后未误删线上 table inet setip_geoip"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "apply_all 失败后未误删线上 table ip setip_forward"
sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW=""/' "${MOCK_SETIP_DIR}/geoip.conf"

# -------------------- 8. 及时清理与旧版残留清理测试 --------------------
printf '\n=== 8. 关闭/清空规则及时删除 nft 表、DOCKER-USER 规则与旧版残留清理测试 ===\n'

# 先同时开启 FW 与 PF，确认两张表及 DOCKER-USER 规则存在
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "应用后 table inet setip_geoip 存在"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "应用后 table ip setip_forward 存在"
assert_contains "$(< "${MOCK_STATE}/iptables_docker_user.txt")" "setip-forward" "应用后 DOCKER-USER 包含 setip-forward 规则"

# 关闭 ENABLE_FW -> 删除 inet setip_geoip，不影响 ip setip_forward 与 DOCKER-USER
sed -i 's/^ENABLE_FW=.*/ENABLE_FW="no"/' "${MOCK_SETIP_DIR}/geoip.conf"
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "ENABLE_FW=no 时立即删除 table inet setip_geoip"
assert_file_not_exists "${MOCK_SETIP_DIR}/fw-rules.nft" "ENABLE_FW=no 时立即移除 fw-rules.nft"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "仅关闭 FW 时 table ip setip_forward 仍保持生效"
assert_contains "$(< "${MOCK_STATE}/iptables_docker_user.txt")" "setip-forward" "仅关闭 FW 时 DOCKER-USER setip-forward 规则仍保留"

# 关闭 ENABLE_PF -> 删除 ip setip_forward 与 DOCKER-USER 规则
sed -i 's/^ENABLE_PF=.*/ENABLE_PF="no"/' "${MOCK_SETIP_DIR}/geoip.conf"
"$SETIP_SH" apply </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "ENABLE_PF=no 时立即删除 table ip setip_forward"
assert_file_not_exists "${MOCK_SETIP_DIR}/pf-rules.nft" "ENABLE_PF=no 时立即移除 pf-rules.nft"
ipt_after_pf_off=""
if [ -f "${MOCK_STATE}/iptables_docker_user.txt" ]; then
    ipt_after_pf_off="$(< "${MOCK_STATE}/iptables_docker_user.txt")"
fi
assert_not_contains "$ipt_after_pf_off" "setip-forward" "ENABLE_PF=no 时立即清理 DOCKER-USER setip-forward 规则"

# 重新开启并应用，再将 RULES=() 和 PF_RULES=() 清空
sed -i 's/^ENABLE_FW=.*/ENABLE_FW="yes"/' "${MOCK_SETIP_DIR}/geoip.conf"
sed -i 's/^ENABLE_PF=.*/ENABLE_PF="yes"/' "${MOCK_SETIP_DIR}/geoip.conf"
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "重新开启后 table inet setip_geoip 存在"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "重新开启后 table ip setip_forward 存在"

write_conf "no" "yes" "yes" "" "" ""
"$SETIP_SH" apply </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "空 RULES=() 时立即删除 table inet setip_geoip"
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "空 PF_RULES=() 时立即删除 table ip setip_forward"
ipt_after_empty=""
if [ -f "${MOCK_STATE}/iptables_docker_user.txt" ]; then
    ipt_after_empty="$(< "${MOCK_STATE}/iptables_docker_user.txt")"
fi
assert_not_contains "$ipt_after_empty" "setip-forward" "空 PF_RULES=() 时立即清理 DOCKER-USER setip-forward 规则"

# cleanup-legacy 测试
printf 'table inet geoip_region {}\n' > "${MOCK_STATE}/nft_tables/inet_geoip_region"
printf 'table inet geoip_all {}\n' > "${MOCK_STATE}/nft_tables/inet_geoip_all"
touch "${MOCK_SYSTEMD_DIR}/geoip-region.service" "${MOCK_SYSTEMD_DIR}/geoip-all.service"
mkdir -p "$MOCK_LEGACY_ROOT"
touch "${MOCK_SETIP_DIR}/update.sh"
printf '30 4 * * 2 %s/update.sh >> %s/update.log 2>&1\n0 3 * * 1 /root/geoip/update.sh\n' "$MOCK_SETIP_DIR" "$MOCK_SETIP_DIR" > "${MOCK_STATE}/crontab.txt"

"$SETIP_SH" cleanup-legacy </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_geoip_region" "cleanup-legacy 删除旧表 geoip_region"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_geoip_all" "cleanup-legacy 删除旧表 geoip_all"
assert_file_not_exists "${MOCK_SYSTEMD_DIR}/geoip-region.service" "cleanup-legacy 删除旧服务 geoip-region.service"
assert_file_not_exists "${MOCK_SYSTEMD_DIR}/geoip-all.service" "cleanup-legacy 删除旧服务 geoip-all.service"
assert_file_not_exists "$MOCK_LEGACY_ROOT" "cleanup-legacy 删除旧目录 /root/geoip"
assert_file_not_exists "${MOCK_SETIP_DIR}/update.sh" "cleanup-legacy 删除旧脚本 update.sh"
if [ -f "${MOCK_STATE}/crontab.txt" ] && grep -q '/update\.sh' "${MOCK_STATE}/crontab.txt"; then
    fail "cleanup-legacy 应移除旧版 crontab 任务"
else
    pass "cleanup-legacy 已移除旧版 crontab 任务"
fi

# 回归测试：allow.conf 存在时应正常检出并清理；不存在时（即使 NPM_OUT_DIR 存在）不应误报残留
rm -f "${MOCK_NPM_DATA}/geoip/450000.conf" "${MOCK_NPM_DATA}/nginx/proxy_host/1.conf"
printf 'allow 1.2.3.4/32;\ndeny all;\n' > "${MOCK_NPM_DATA}/geoip/allow.conf"
status_legacy_out="$("$SETIP_SH" status </dev/null 2>&1)"
assert_contains "$status_legacy_out" "allow.conf" "allow.conf 真实存在时 status 正确检出"
clean_allow_out="$("$SETIP_SH" cleanup-legacy </dev/null 2>&1)"
assert_contains "$clean_allow_out" "allow.conf" "allow.conf 真实存在时 cleanup-legacy 正确清理"
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/allow.conf" "allow.conf 清理后已删除"

second_clean_out="$("$SETIP_SH" cleanup-legacy </dev/null 2>&1)"
assert_contains "$second_clean_out" "未发现需要清理的旧版残留" "无旧版残留时 cleanup-legacy 提示未发现残留"
assert_not_contains "$second_clean_out" "allow.conf" "allow.conf 不存在时 cleanup-legacy 不误报清理 allow.conf"
status_clean_out="$("$SETIP_SH" status </dev/null 2>&1)"
assert_not_contains "$status_clean_out" "检测到旧版残留" "无旧版残留时 status 不提示检测到旧版残留"
assert_not_contains "$status_clean_out" "allow.conf" "allow.conf 不存在时 status 不误报 allow.conf"

# -------------------- 9. 交互式 6 项菜单冒烟测试、统一 [Y/n] 缓存秒生效与权限校验 --------------------
printf '\n=== 9. 交互式 6 项菜单冒烟测试、统一 [Y/n] 缓存秒生效与 geoip.conf 权限检查 ===\n'
rm -f "${MOCK_SETIP_DIR}/geoip.conf" \
    "${MOCK_SETIP_DIR}/.applied_state" \
    "${MOCK_SETIP_DIR}/.fw_unconfirmed" \
    "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" \
    "${MOCK_STATE}/nginx_reloaded" \
    "${MOCK_STATE}/curl_calls.log" \
    "${MOCK_STATE}/nft_tables/inet_setip_geoip" \
    "${MOCK_STATE}/nft_tables/ip_setip_forward"

# 新 6 项菜单按键序列：
# 1 -> 1 -> 55822 -> 广西 -> n（暂存不加载 FW）
# 1 -> 443 -> china -> n（443 护栏拒绝）-> 0（返回主菜单）
# 2 -> 1 -> 8096 -> emby.example.com（试解析 OK）-> 8096 -> 1 -> emby -> y -> gx -> n（暂存不加载 PF+FW）-> 0（返回主菜单）
# 3 -> 4 -> 20,17,19 -> ''（默认组名 gx_hb_gd）-> ''（默认 y 立即生效至 NPM）
# 6（查看 NPM 引用清单，原主菜单 4）-> 0（返回主菜单）-> 0（退出）
menu_input="$(printf '%s\n' \
    1 1 55822 '广西' n \
    1 443 china n \
    0 \
    2 1 8096 'emby.example.com' 8096 1 emby y gx n \
    0 \
    3 4 '20,17,19' '' '' \
    6 \
    0 \
    0)"
menu_out="$(printf '%s\n' "$menu_input" | SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" 2>&1)"
conf_after_menu="$(< "${MOCK_SETIP_DIR}/geoip.conf")"

assert_contains "$conf_after_menu" '"gx|55822"' "菜单 1->1 成功写入防火墙规则 gx|55822"
assert_not_contains "$conf_after_menu" '|443"' "NPM 护栏取消确认后未写入 443 防火墙规则"
assert_contains "$conf_after_menu" '"8096|emby.example.com|8096|tcp|emby"' "菜单 2->1 成功写入 Emby 端口转发规则"
assert_contains "$conf_after_menu" '"gx|8096"' "菜单 2->1 联动写入转发端口 8096 的 GeoIP 规则"
assert_contains "$conf_after_menu" '"gx,hb,gd|gx_hb_gd"' "菜单 3->4 成功写入多省合并组 gx,hb,gd|gx_hb_gd"
assert_contains "$menu_out" "include /data/geoip/gx.conf;" "主菜单 6 正确打印单省简码引用清单"
assert_contains "$menu_out" "include /data/geoip/gx_hb_gd.conf;" "主菜单 6 正确打印自定义组引用清单"

# 验证统一 [Y/n] 缓存优先秒生效（1->1 与 2->1 选 n 暂存；3->4 默认回车立即生效 NPM 且 0 次 curl、不加载 nftables）
assert_file_exists "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" "菜单 3->4 回车确认后立即生成 gx_hb_gd.conf"
menu_combo_conf=""
if [ -f "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf" ]; then
    menu_combo_conf="$(< "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf")"
fi
assert_contains "$menu_combo_conf" "广西(gx)+湖北(hb)+广东(gd)" "菜单 3->4 生成的 gx_hb_gd.conf 包含多省注释"
assert_contains "$menu_combo_conf" "deny all;" "菜单 3->4 生成的 gx_hb_gd.conf 包含 deny all;"
assert_file_exists "${MOCK_STATE}/nginx_reloaded" "菜单 3->4 秒生效 NPM 后立即触发 Nginx reload"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "1->1/2->1 暂存且 3->4 仅应用 NPM，未提前加载 inet_setip_geoip"
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "2->1 暂存且 3->4 仅应用 NPM，未提前加载 ip_setip_forward"
if [ -s "${MOCK_STATE}/curl_calls.log" ]; then
    fail "缓存齐全时菜单 3->4 秒生效不应调用 curl"
else
    pass "缓存齐全时菜单 3->4 回车秒生效 0 次调用 curl"
fi

conf_perm="$(stat -c '%a' "${MOCK_SETIP_DIR}/geoip.conf")"
assert_eq "600" "$conf_perm" "save_config 写入的 geoip.conf 权限为 600"
assert_file_exists "${MOCK_SETIP_DIR}/.applied_state" "局部生效后已落盘 .applied_state 状态文件"

# -------------------- 10. 菜单 6->5 自更新热重载与同版本防死循环测试 --------------------
printf '\n=== 10. 菜单 6->5 自更新自动热重载与同版本防死循环测试 ===\n'
MOCK_V999_SH="${TEST_ROOT}/mock_v999.sh"
python3 - "$SETIP_SH" "$MOCK_V999_SH" <<'PY'
import re
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
dst = re.sub(r'^SETIP_VERSION="[^"]*"', 'SETIP_VERSION="9.9.9"', src, count=1, flags=re.M)
Path(sys.argv[2]).write_text(dst, encoding="utf-8", newline="\n")
PY
chmod +x "$MOCK_V999_SH"
if bash -n "$MOCK_V999_SH"; then
    pass "模拟新版脚本 mock_v999.sh 语法校验通过"
else
    fail "模拟新版脚本 mock_v999.sh 语法校验失败"
fi

cp "$SETIP_SH" "$MOCK_SETIP_BIN"
chmod +x "$MOCK_SETIP_BIN"

set +e
reload_out="$(printf '6\n5\n0\n' | timeout 15 env SETIP_UPDATE_URL="https://mock.local/setip.sh" SETIP_MOCK_UPDATE_FILE="$MOCK_V999_SH" "$MOCK_SETIP_BIN" 2>&1)"
reload_rc=$?
set -e
assert_eq "0" "$reload_rc" "菜单 6->5 升级脚本并自动热重载执行成功"
assert_contains "$reload_out" "已自动热重载至最新版本 v9.9.9" "菜单 6->5 同一次运行内输出热重载提示"
assert_contains "$reload_out" "setip v9.9.9" "菜单 6->5 同一次运行内自动刷新主面板标题为 setip v9.9.9"
updated_bin_ver="$(grep -m1 '^SETIP_VERSION=' "$MOCK_SETIP_BIN" | cut -d'"' -f2 || true)"
assert_eq "9.9.9" "$updated_bin_ver" "菜单 6->5 升级后目标脚本版本号已更新为 9.9.9"

set +e
same_ver_out="$(printf '6\n5\n0\n0\n' | timeout 15 env SETIP_UPDATE_URL="https://mock.local/setip.sh" SETIP_MOCK_UPDATE_FILE="$MOCK_SETIP_BIN" "$MOCK_SETIP_BIN" 2>&1)"
same_ver_rc=$?
set -e
assert_eq "0" "$same_ver_rc" "已是最新版本时菜单 6->5 正常退出且无死循环"
assert_contains "$same_ver_out" "当前已是最新版本" "已是最新版本时菜单 6->5 输出当前已是最新版本提示"
assert_not_contains "$same_ver_out" "已自动热重载至最新版本" "已是最新版本时菜单 6->5 不触发多余热重载"

# -------------------- 10.5 v1.3.1 深度安全加固与高危路径回归套件 --------------------
printf '\n=== 10.5 v1.3.1 深度安全加固与高危路径回归测试 ===\n'

# 1) detect-npm 跳过挂载路径不存在的废弃容器并继续回退探测原生目录
mkdir -p "${TEST_ROOT}/native_npm_fb/data"
det_fb_out="$(SETIP_MOCK_DOCKER_BROKEN_MOUNT=1 SETIP_NATIVE_NPM_DIRS="${TEST_ROOT}/native_npm_fb/data" "$SETIP_SH" detect-npm 2>&1)"
assert_contains "$det_fb_out" "npm-stale" "detect-npm 对无有效宿主机挂载容器 npm-stale 输出告警"
assert_contains "$det_fb_out" "native" "detect-npm 跳过废弃容器后成功回退至 native 模式"
assert_contains "$det_fb_out" "${TEST_ROOT}/native_npm_fb/data/geoip" "detect-npm 回退识别原生规则输出目录"

# 2) 原生 Nginx include * 通配符不触发 bad array subscript + 单行块 include 检测 + 非受管用户站点配置保护
if bash -c '
    SETIP_LIB_ONLY=1
    source "$1"
    if validate_npm_out_dir "/etc/nginx/conf.d" || validate_npm_out_dir "/etc/nginx/sites-enabled" || validate_npm_out_dir "$2/nginx/proxy_host" || validate_npm_out_dir "$3"; then
        exit 1
    fi
    validate_npm_out_dir "$2/geoip"
' _ "$SETIP_SH" "$MOCK_NPM_DATA" "$MOCK_SETIP_DIR"; then
    pass "validate_npm_out_dir 拦截共享 Nginx 站点目录与 SETIP_DIR 并放行专用 geoip 目录"
else
    fail "validate_npm_out_dir 目录边界拦截测试未通过"
fi

printf 'include /etc/nginx/sites-enabled/*;\nserver {\n    location / { include /data/geoip/450000.conf; }\n}\n' > "${MOCK_NPM_DATA}/nginx/proxy_host/wildcard_site.conf"
printf 'allow 1.1.1.1/32;\ndeny all;\n' > "${MOCK_NPM_DATA}/geoip/450000.conf"
printf 'server {\n    listen 80;\n    server_name user-app.example.com;\n    location / { proxy_pass http://127.0.0.1:3000; }\n}\n' > "${MOCK_NPM_DATA}/geoip/user_vhost.conf"

write_conf "yes" "no" "no" "" '    "gx,hb|gx_hb"' ""
set +e
wc_npmlist_out="$("$SETIP_SH" npm-list </dev/null 2>&1)"
wc_npmlist_rc=$?
wc_apply_out="$("$SETIP_SH" apply --npm </dev/null 2>&1)"
wc_apply_rc=$?
set -e
assert_eq "0" "$wc_npmlist_rc" "含 sites-enabled/* 通配符时 setip npm-list 零崩溃返回 0"
assert_not_contains "$wc_npmlist_out" "bad array subscript" "npm-list 无关联数组非法下标报错"
assert_contains "$wc_npmlist_out" "450000.conf" "单行块 location { include /data/geoip/450000.conf; } 被正确检出引用"
assert_eq "0" "$wc_apply_rc" "含 sites-enabled/* 与用户站点配置时 apply --npm 成功返回 0"
assert_not_contains "$wc_apply_out" "bad array subscript" "apply --npm 无关联数组非法下标报错"
assert_file_exists "${MOCK_NPM_DATA}/geoip/450000.conf" "单行块引用的 450000.conf 被安全保留"
assert_file_exists "${MOCK_NPM_DATA}/geoip/user_vhost.conf" "非 setip 管理的 user_vhost.conf 生产站点配置未被误删"
rm -f "${MOCK_NPM_DATA}/nginx/proxy_host/wildcard_site.conf" \
    "${MOCK_NPM_DATA}/geoip/450000.conf" \
    "${MOCK_NPM_DATA}/geoip/user_vhost.conf"

# 3) PROXY_HOST_DIR_FOUND=0 防误删保护（站点配置目录不存在时保守保留旧 .conf）
UNMOUNTED_NPM_OUT="${TEST_ROOT}/unmounted_npm_only/geoip"
mkdir -p "$UNMOUNTED_NPM_OUT"
printf 'allow 1.1.1.1/32;\ndeny all;\n' > "${UNMOUNTED_NPM_OUT}/450000.conf"
printf 'allow 2.2.2.2/32;\ndeny all;\n' > "${UNMOUNTED_NPM_OUT}/999999.conf"
write_conf "yes" "no" "no" "" "" ""
sed -i "s|^NPM_OUT_DIR=.*|NPM_OUT_DIR=\"${UNMOUNTED_NPM_OUT}\"|" "${MOCK_SETIP_DIR}/geoip.conf"
noph_apply_out="$("$SETIP_SH" apply --npm </dev/null 2>&1)"
noph_clean_out="$("$SETIP_SH" cleanup-legacy </dev/null 2>&1)"
assert_contains "$noph_apply_out" "[WARN]" "PROXY_HOST_DIR_FOUND=0 时 apply --npm 输出保留告警"
assert_contains "$noph_clean_out" "[WARN]" "PROXY_HOST_DIR_FOUND=0 时 cleanup-legacy 输出保留告警"
assert_file_exists "${UNMOUNTED_NPM_OUT}/450000.conf" "PROXY_HOST_DIR_FOUND=0 时 cleanup-legacy 保守保留 450000.conf"
assert_file_exists "${UNMOUNTED_NPM_OUT}/999999.conf" "PROXY_HOST_DIR_FOUND=0 时 apply --npm 保守保留 999999.conf"

# 4) 多 A 记录 Sticky IP 防抖、DNS 污染 0.0.0.0 回退与含下划线 _ 主机名状态展示
PY_DNS_MOCK_DIR="${TEST_ROOT}/py_dns_mock"
mkdir -p "$PY_DNS_MOCK_DIR"
cat > "${PY_DNS_MOCK_DIR}/sitecustomize.py" <<'PY'
import os
import socket

_orig_getaddrinfo = socket.getaddrinfo


def _patched_getaddrinfo(host, port, family=0, type=0, proto=0, flags=0):
    raw = os.environ.get("SETIP_TEST_ADDRINFO_IPS", "").strip()
    if raw:
        return [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", (ip.strip(), port or 0))
            for ip in raw.split(",")
            if ip.strip()
        ]
    return _orig_getaddrinfo(host, port, family, type, proto, flags)


socket.getaddrinfo = _patched_getaddrinfo
PY

write_conf "no" "no" "yes" "" "" '    "8096|emby_backend.internal|8096|tcp|emby_internal"'
PYTHONPATH="$PY_DNS_MOCK_DIR" SETIP_TEST_ADDRINFO_IPS="203.0.113.20" "$SETIP_SH" apply --pf </dev/null >/dev/null
sticky_status_out="$("$SETIP_SH" status </dev/null 2>&1)"
assert_contains "$sticky_status_out" "203.0.113.20" "setip status 支持展示含下划线域名 emby_backend.internal 的解析 IP"

sticky_cnt_before="$(wc -l < "${MOCK_STATE}/nft_apply.log" | tr -d '[:space:]')"
PYTHONPATH="$PY_DNS_MOCK_DIR" SETIP_TEST_ADDRINFO_IPS="203.0.113.10,203.0.113.20" "$SETIP_SH" pf-refresh </dev/null >/dev/null
sticky_cnt_after="$(wc -l < "${MOCK_STATE}/nft_apply.log" | tr -d '[:space:]')"
assert_eq "$sticky_cnt_before" "$sticky_cnt_after" "多 A 记录轮询且原缓存 IP 仍有效时 Sticky IP 保持不变不触发重载"

set +e
poison_out="$(PYTHONPATH="$PY_DNS_MOCK_DIR" SETIP_TEST_ADDRINFO_IPS="0.0.0.0" "$SETIP_SH" pf-refresh </dev/null 2>&1)"
poison_rc=$?
set -e
assert_eq "0" "$poison_rc" "DNS 污染返回 0.0.0.0 时安全过滤并回退缓存不崩溃"
assert_contains "$poison_out" "203.0.113.20" "DNS 污染返回 0.0.0.0 时回退日志保留原缓存 IP 203.0.113.20"

# 5) 暂存新省缺缓存判 UNKNOWN、不可读配置拦截、无参子命令拒未知参数、组合局部应用与自更新截断防护
rm -f "${MOCK_SETIP_DIR}/cache/530000.txt"
write_conf "no" "yes" "yes" "" '    "yn|9090"' '    "8096|198.51.100.10|8096|tcp|emby"'
set +e
unk_out="$("$SETIP_SH" test 65.0.0.1 9090 </dev/null 2>&1)"
unk_rc=$?
set -e
assert_eq "0" "$unk_rc" "暂存省份缺少 530000.txt 缓存时 setip test 正常返回诊断结果"
assert_contains "$unk_out" "UNKNOWN" "暂存省份缺少 530000.txt 缓存时输出 UNKNOWN 而非误判 DROP"
assert_contains "$unk_out" "530000.txt" "setip test 明确提示缺失的省份缓存文件 530000.txt"

chmod 0000 "${MOCK_SETIP_DIR}/geoip.conf"
if [ ! -r "${MOCK_SETIP_DIR}/geoip.conf" ]; then
    if "$SETIP_SH" test 8.8.8.8 9090 </dev/null >/dev/null 2>&1; then
        fail "geoip.conf 不可读时 setip test 应报错返回非零而非误判 ALLOW"
    else
        pass "geoip.conf 不可读时 setip test 拒绝空规则误判并返回非零"
    fi
    if "$SETIP_SH" npm-list </dev/null >/dev/null 2>&1; then
        fail "geoip.conf 不可读时 setip npm-list 应报错返回非零"
    else
        pass "geoip.conf 不可读时 setip npm-list 正确返回非零"
    fi
fi
chmod 0600 "${MOCK_SETIP_DIR}/geoip.conf"

touch "${MOCK_SETIP_DIR}/update.sh"
if "$SETIP_SH" cleanup-legacy --dry-run </dev/null >/dev/null 2>&1; then
    fail "cleanup-legacy 传入未知参数 --dry-run 应被拒绝"
else
    pass "cleanup-legacy 拒绝未知参数 --dry-run 且未误执行清理"
fi
assert_file_exists "${MOCK_SETIP_DIR}/update.sh" "cleanup-legacy 拒未知参数后未删除 update.sh"
rm -f "${MOCK_SETIP_DIR}/update.sh"

TRUNC_SH="${TEST_ROOT}/truncated_update.sh"
printf '#!/bin/bash\nSETIP_VERSION="9.9.9"\nhelper_fn() { return 0; }\n' > "$TRUNC_SH"
cp "$SETIP_SH" "$MOCK_SETIP_BIN"
chmod +x "$MOCK_SETIP_BIN"
if SETIP_UPDATE_URL="https://mock.local/setip.sh" SETIP_MOCK_UPDATE_FILE="$TRUNC_SH" "$MOCK_SETIP_BIN" self-update </dev/null >/dev/null 2>&1; then
    fail "self-update 应拦截被截断的不完整脚本"
else
    pass "self-update 成功拦截缺少入口/体积异常的截断脚本"
fi

write_conf "no" "yes" "yes" "" '    "gx|55822"' '    "8096|198.51.100.10|8096|tcp|emby"'
rm -f "${MOCK_STATE}/nft_tables/inet_setip_geoip" "${MOCK_STATE}/nft_tables/ip_setip_forward" "${MOCK_STATE}/curl_calls.log"
"$SETIP_SH" apply --fw --pf </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "setip apply --fw --pf 组合调用成功加载防火墙表"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "setip apply --fw --pf 组合调用成功加载端口转发表"
if [ -s "${MOCK_STATE}/curl_calls.log" ]; then
    fail "缓存齐全时 setip apply --fw --pf 不应调用 curl"
else
    pass "缓存齐全时 setip apply --fw --pf 0 次调用 curl"
fi

# 6) Python pty 伪终端 60s SSH 回滚端到端测试（未确认前不覆写 fw-rules.nft、ok 确认、ssh_policy_hash 短路、超时自动回滚）
PTY_DRIVER="${TEST_ROOT}/pty_driver.py"
cat > "$PTY_DRIVER" <<'PY'
import errno
import os
import pty
import select
import subprocess
import sys
import time
from pathlib import Path

mode = sys.argv[1]
setip_sh = sys.argv[2]
rules_nft = Path(sys.argv[3])
kernel_nft = Path(sys.argv[4])
unconf_file = Path(sys.argv[5])

env = os.environ.copy()
env["SSH_CONNECTION"] = "116.10.0.1 54321 1.1.1.1 55822"

master_fd, slave_fd = pty.openpty()
proc = subprocess.Popen(
    [setip_sh, "apply", "--fw"],
    stdin=slave_fd,
    stdout=slave_fd,
    stderr=slave_fd,
    env=env,
    close_fds=True,
)
os.close(slave_fd)

buf = ""
prompt_seen = False
pre_ok_disk_absent = False
pre_ok_kernel_present = False
pre_ok_unconf_present = False
pre_to_disk_clean = False
pre_to_kernel_has_new = False

deadline = time.monotonic() + (16.0 if mode in ("timeout_rollback", "confirm_ok") else 10.0)
while time.monotonic() < deadline:
    rlist, _, _ = select.select([master_fd], [], [], 0.1)
    if rlist:
        try:
            chunk = os.read(master_fd, 4096)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
        if (not prompt_seen) and ("输入 ok 并回车" in buf):
            prompt_seen = True
            if mode == "confirm_ok":
                pre_ok_disk_absent = not rules_nft.exists()
                pre_ok_kernel_present = kernel_nft.exists()
                pre_ok_unconf_present = unconf_file.exists()
                os.write(master_fd, b"ok\n")
            elif mode == "timeout_rollback":
                disk_txt = rules_nft.read_text(encoding="utf-8") if rules_nft.exists() else ""
                kern_txt = kernel_nft.read_text(encoding="utf-8") if kernel_nft.exists() else ""
                pre_to_disk_clean = "59.0.0.0/24" not in disk_txt
                pre_to_kernel_has_new = "59.0.0.0/24" in kern_txt
    if proc.poll() is not None and not rlist:
        break

os.close(master_fd)
try:
    rc = proc.wait(timeout=5.0)
except subprocess.TimeoutExpired:
    proc.kill()
    rc = proc.wait()

if mode == "confirm_ok":
    if not prompt_seen:
        sys.exit("prompt_not_seen")
    if not pre_ok_kernel_present:
        sys.exit("kernel_not_loaded_before_ok")
    if not pre_ok_disk_absent:
        sys.exit("rules_nft_written_before_ok")
    if not pre_ok_unconf_present:
        sys.exit("unconfirmed_missing_before_ok")
    if rc != 0:
        sys.exit(f"unexpected_rc_{rc}")
elif mode == "short_circuit":
    if prompt_seen or ("自动回滚保护" in buf):
        sys.exit("unexpected_rollback_prompt")
    if rc != 0:
        sys.exit(f"unexpected_rc_{rc}")
elif mode == "timeout_rollback":
    if not prompt_seen:
        sys.exit("prompt_not_seen")
    if not pre_to_kernel_has_new:
        sys.exit("new_rule_not_in_kernel_during_window")
    if not pre_to_disk_clean:
        sys.exit("rules_nft_overwritten_before_timeout")
    if rc == 0:
        sys.exit("expected_nonzero_rc_on_timeout")
PY

rm -f "${MOCK_STATE}/nft_tables/inet_setip_geoip" \
    "${MOCK_SETIP_DIR}/fw-rules.nft" \
    "${MOCK_SETIP_DIR}/.applied_state" \
    "${MOCK_SETIP_DIR}/.fw_unconfirmed" \
    "${MOCK_SETIP_DIR}/.fw_last_good.json"

write_conf "no" "yes" "no" "" '    "gx|55822"' ""
sed -i 's/^SSH_ROLLBACK_TIMEOUT=.*/SSH_ROLLBACK_TIMEOUT="10"/' "${MOCK_SETIP_DIR}/geoip.conf"

set +e
pty_ok_err="$(python3 "$PTY_DRIVER" confirm_ok "$SETIP_SH" "${MOCK_SETIP_DIR}/fw-rules.nft" "${MOCK_STATE}/nft_tables/inet_setip_geoip" "${MOCK_SETIP_DIR}/.fw_unconfirmed" 2>&1)"
pty_ok_rc=$?
set -e
assert_eq "0" "$pty_ok_rc" "伪终端首次覆盖 SSH 端口: 确认前不落盘 fw-rules.nft，输入 ok 后生效 (${pty_ok_err})"
assert_file_exists "${MOCK_SETIP_DIR}/fw-rules.nft" "输入 ok 确认后 fw-rules.nft 已正式落盘"
assert_file_not_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "输入 ok 确认后 .fw_unconfirmed 已清除"

# 仅新增非 SSH 端口 8096，SSH 端口 55822 放行策略不变 -> ssh_policy_hash 短路免弹确认
write_conf "no" "yes" "no" "" '    "gx|55822"
    "bj|8096"' ""
sed -i 's/^SSH_ROLLBACK_TIMEOUT=.*/SSH_ROLLBACK_TIMEOUT="5"/' "${MOCK_SETIP_DIR}/geoip.conf"
set +e
pty_sc_err="$(python3 "$PTY_DRIVER" short_circuit "$SETIP_SH" "${MOCK_SETIP_DIR}/fw-rules.nft" "${MOCK_STATE}/nft_tables/inet_setip_geoip" "${MOCK_SETIP_DIR}/.fw_unconfirmed" 2>&1)"
pty_sc_rc=$?
set -e
assert_eq "0" "$pty_sc_rc" "修改非 SSH 端口且 ssh_policy_hash 未变时免回滚确认短路 (${pty_sc_err})"
assert_contains "$(< "${MOCK_SETIP_DIR}/fw-rules.nft")" "8096" "免回滚短路后 8096 规则已写入 fw-rules.nft"

# 修改 SSH 端口 55822 地区（新增广东 gd -> 59.0.0.0/24）且超时不输 ok -> 看门狗自动回滚
write_conf "no" "yes" "no" "" '    "gx,gd|55822"
    "bj|8096"' ""
sed -i 's/^SSH_ROLLBACK_TIMEOUT=.*/SSH_ROLLBACK_TIMEOUT="5"/' "${MOCK_SETIP_DIR}/geoip.conf"
set +e
pty_to_err="$(python3 "$PTY_DRIVER" timeout_rollback "$SETIP_SH" "${MOCK_SETIP_DIR}/fw-rules.nft" "${MOCK_STATE}/nft_tables/inet_setip_geoip" "${MOCK_SETIP_DIR}/.fw_unconfirmed" 2>&1)"
pty_to_rc=$?
set -e
assert_eq "0" "$pty_to_rc" "SSH 策略变更超时未确认时触发自动回滚且期间未污染 fw-rules.nft (${pty_to_err})"
assert_not_contains "$(< "${MOCK_STATE}/nft_tables/inet_setip_geoip")" "59.0.0.0/24" "超时自动回滚后内核表已恢复为旧规则（不含未确认广东网段）"
assert_contains "$(< "${MOCK_STATE}/nft_tables/inet_setip_geoip")" "116.10.0.0/22" "超时自动回滚后内核表保留原已确认广西网段"
assert_file_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "超时自动回滚后保留 .fw_unconfirmed 未确认标记"

# 7) 交互主菜单 r（有快照 & 首次无快照降级）、c 一键清理与 4->2 交互式 IP 测试
menu_r_out="$(printf 'r\n0\n' | "$SETIP_SH" 2>&1)"
assert_contains "$menu_r_out" "还原" "主菜单按 r 成功还原上次确认的防火墙配置"
assert_file_not_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "主菜单按 r 后已清除 .fw_unconfirmed"
assert_not_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" "gx,gd|55822" "主菜单按 r 后已移除未确认的 gx,gd|55822"

rm -f "${MOCK_SETIP_DIR}/.fw_last_good.json" \
    "${MOCK_STATE}/nft_tables/inet_setip_geoip" \
    "${MOCK_SETIP_DIR}/fw-rules.nft"
write_conf "yes" "yes" "yes" "" '    "bj|55822"
    "gx,hb|keep_npm_grp"' '    "8096|198.51.100.10|8096|tcp|keep_pf"'
printf 'first_run_unconfirmed_hash\n' > "${MOCK_SETIP_DIR}/.fw_unconfirmed"
menu_r_nosnap_out="$(printf 'r\n0\n' | "$SETIP_SH" 2>&1)"
assert_file_not_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "无 .fw_last_good.json 时主菜单按 r 安全降级并清除 .fw_unconfirmed"
nosnap_conf="$(< "${MOCK_SETIP_DIR}/geoip.conf")"
assert_not_contains "$nosnap_conf" "bj|55822" "无快照按 r 降级清空未确认防火墙端口规则 bj|55822"
assert_contains "$nosnap_conf" "keep_npm_grp" "无快照按 r 降级保留 NPM 自定义组 keep_npm_grp"
assert_contains "$nosnap_conf" "keep_pf" "无快照按 r 降级保留端口转发规则 keep_pf"
assert_not_contains "$menu_r_nosnap_out" "还原上次确认的防火墙配置失败" "无快照按 r 不报错死循环"

touch "${MOCK_SETIP_DIR}/update.sh"
menu_c_out="$(printf 'c\ny\n0\n' | "$SETIP_SH" 2>&1)"
assert_file_not_exists "${MOCK_SETIP_DIR}/update.sh" "主菜单按 c 一键清理旧版残留 update.sh"
assert_contains "$menu_c_out" "旧版残留清理完成" "主菜单按 c 输出清理完成提示"

write_conf "yes" "yes" "yes" "" '    "gx|55822"
    "gx,hb,gd|gx_hb_gd"' '    "8096|emby.example.com|8096|tcp|emby"'
menu_ip_out="$(printf '4\n2\n116.10.0.1\n55822\n0\n0\n' | "$SETIP_SH" 2>&1)"
assert_contains "$menu_ip_out" "广西(gx)" "菜单 4->2 交互式 IP 测试识别广西归属"
assert_contains "$menu_ip_out" "ALLOW" "菜单 4->2 交互式 IP 测试输出端口 55822 ALLOW"

# -------------------- 10.6 v1.4.0 CLI CRUD 与 on/off 主备共存测试 --------------------
printf '\n=== 10.6 v1.4.0 CLI CRUD (fw/pf/npm) 与规则启停/主备共存测试 ===\n'
rm -f "${MOCK_STATE}/nft_tables/inet_setip_geoip" \
    "${MOCK_STATE}/nft_tables/ip_setip_forward" \
    "${MOCK_SETIP_DIR}/fw-rules.nft" \
    "${MOCK_SETIP_DIR}/pf-rules.nft" \
    "${MOCK_SETIP_DIR}/.fw_unconfirmed" \
    "${MOCK_SETIP_DIR}/.pause_fw" \
    "${MOCK_SETIP_DIR}/.pause_pf"
write_conf "yes" "yes" "yes" "" "" ""

"$SETIP_SH" fw add 50000-50010 gx --apply </dev/null >/dev/null
assert_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" '"gx|50000-50010"' "setip fw add 范围规则成功写入 geoip.conf"
assert_contains "$(< "${MOCK_SETIP_DIR}/fw-rules.nft")" "50000-50010" "setip fw add --apply 生成含 50000-50010 的 fw-rules.nft"

"$SETIP_SH" fw add 50000-50010 gx </dev/null >/dev/null
fw_dup_cnt="$(grep -cF '"gx|50000-50010"' "${MOCK_SETIP_DIR}/geoip.conf" || true)"
assert_eq "1" "$fw_dup_cnt" "setip fw add 幂等重复添加不产生重复条目"

"$SETIP_SH" fw toggle 50000-50010 off --apply </dev/null >/dev/null
assert_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" '"gx|50000-50010|off"' "setip fw toggle off 标记规则为 |off"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "全部 FW 规则 off 时立即卸载 inet_setip_geoip"

fw_json_out="$("$SETIP_SH" fw list --json </dev/null 2>"${TEST_ROOT}/fw_json.err")"
if printf '%s' "$fw_json_out" | python3 -c 'import json,sys; raw=sys.stdin.read(); data=json.loads(raw); assert "50000-50010" in raw and "off" in raw'; then
    pass "setip fw list --json 输出合法 JSON 且包含范围与 off 状态"
else
    fail "setip fw list --json 输出异常: ${fw_json_out} (stderr: $(cat "${TEST_ROOT}/fw_json.err" 2>/dev/null || true))"
fi

"$SETIP_SH" fw toggle 50000-50010 on --apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "setip fw toggle on --apply 重新加载 inet_setip_geoip"
"$SETIP_SH" fw del 50000-50010 --apply </dev/null >/dev/null
assert_not_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" "50000-50010" "setip fw del 成功删除范围规则"

"$SETIP_SH" pf add 8443 198.51.100.10 8443 --proto tcp --label p_tcp --no-probe --apply </dev/null >/dev/null
"$SETIP_SH" pf add 8443 198.51.100.11 8443 --proto udp --label p_udp --no-probe --apply </dev/null >/dev/null
"$SETIP_SH" pf toggle 8443/tcp off --apply </dev/null >/dev/null
assert_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" '|off"' "setip pf toggle 8443/tcp off 保留停用状态"
assert_not_contains "$(< "${MOCK_SETIP_DIR}/pf-rules.nft")" "198.51.100.10" "8443/tcp 停用后不写入 pf-rules.nft"

"$SETIP_SH" pf add 8443 198.51.100.12 8443 --proto tcp --label p_tcp_bak --no-probe --apply </dev/null >/dev/null
pf_coexist="$(< "${MOCK_SETIP_DIR}/pf-rules.nft")"
assert_contains "$pf_coexist" "198.51.100.12:8443" "停用旧规则后同端口同协议备用 PF 规则合法共存"
assert_contains "$pf_coexist" "198.51.100.11:8443" "8443/udp 规则不受同端口 tcp 变更影响"

"$SETIP_SH" pf del 8443/udp --apply </dev/null >/dev/null
assert_not_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" "198.51.100.11" "setip pf del 8443/udp 精确删除 UDP 规则"
assert_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" "198.51.100.12" "setip pf del 8443/udp 保留 8443/tcp 规则"

"$SETIP_SH" pf add 50000-50010 198.51.100.50 same --proto both --label range_same --no-probe --apply </dev/null >/dev/null
pf_range_nft="$(< "${MOCK_SETIP_DIR}/pf-rules.nft")"
assert_contains "$pf_range_nft" "tcp dport 50000-50010 ct mark set ct mark & 0x0000ffff | 0x5e710000 counter dnat to 198.51.100.50" "1:1 端口范围 PF 生成省略 :port 的 dnat to <ip>"
assert_not_contains "$pf_range_nft" "198.51.100.50:50000" "1:1 端口范围 PF 不附加 :50000-50010"

pf_json_out="$("$SETIP_SH" pf list --json </dev/null 2>"${TEST_ROOT}/pf_json.err")"
if printf '%s' "$pf_json_out" | python3 -c 'import json,sys; raw=sys.stdin.read(); json.loads(raw); assert "50000-50010" in raw'; then
    pass "setip pf list --json 输出合法 JSON 且包含范围规则"
else
    fail "setip pf list --json 输出异常: ${pf_json_out} (stderr: $(cat "${TEST_ROOT}/pf_json.err" 2>/dev/null || true))"
fi

"$SETIP_SH" npm add gx,hb my_cli_grp --apply </dev/null >/dev/null
assert_file_exists "${MOCK_NPM_DATA}/geoip/my_cli_grp.conf" "setip npm add --apply 生成 my_cli_grp.conf"
"$SETIP_SH" npm toggle my_cli_grp off --apply </dev/null >/dev/null
assert_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" '"gx,hb|my_cli_grp|off"' "setip npm toggle off 写入 |off"
assert_contains "$("$SETIP_SH" npm-list </dev/null 2>&1)" "[停用]" "setip npm-list 展示停用组 [停用] 徽章"
"$SETIP_SH" npm del my_cli_grp --apply </dev/null >/dev/null
assert_not_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" "my_cli_grp" "setip npm del 成功移除自定义组"

# 验证交互菜单 3->8 (启停自定义组) 与 3->5 (删除自定义组) 提示输出至 stdout（无 stderr 子 shell 阻塞）且即时同步磁盘 .conf
"$SETIP_SH" npm add gx,gd menu_del_grp --apply </dev/null >/dev/null
assert_file_exists "${MOCK_NPM_DATA}/geoip/menu_del_grp.conf" "预置 menu_del_grp.conf 成功生成"
menu_npm_err_file="${TEST_ROOT}/menu_npm_del.err"
menu_npm_stdout="$(printf '%s\n' 3 8 1 5 1 y 0 0 | "$SETIP_SH" 2>"$menu_npm_err_file")"
assert_contains "$menu_npm_stdout" "启停自定义组编号" "菜单 3->8 多选提示直接输出至 stdout"
assert_contains "$menu_npm_stdout" "删除自定义组编号" "菜单 3->5 多选提示直接输出至 stdout"
assert_not_contains "$(< "$menu_npm_err_file")" "删除自定义组编号" "菜单 3->5 多选提示不再重定向至 stderr"
assert_not_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" "menu_del_grp" "菜单 3->5 确认后立即更新 geoip.conf 列表"
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/menu_del_grp.conf" "菜单 3->5 确认后立即同步清理磁盘 menu_del_grp.conf"

# -------------------- 10.7 应急暂停/恢复、Systemd 守卫与 doctor 体检 --------------------
printf '\n=== 10.7 应急暂停/恢复、Cron/Systemd 跳过与 setip doctor [--json] 测试 ===\n'
write_conf "no" "yes" "yes" "" '    "gx|55822"' '    "8096|198.51.100.10|8096|tcp|emby"'
"$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "pause 前 inet_setip_geoip 已就绪"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "pause 前 ip_setip_forward 已就绪"

"$SETIP_SH" pause fw --minutes 15 </dev/null >/dev/null
assert_file_exists "${MOCK_SETIP_DIR}/.pause_fw" "setip pause fw 创建 .pause_fw"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "pause fw 立即卸载 inet_setip_geoip"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "pause fw 不影响 ip_setip_forward"

pause_status_out="$("$SETIP_SH" status </dev/null 2>&1)"
assert_contains "$pause_status_out" "⏸ 已暂停" "setip status 显示 ⏸ 已暂停 徽章"

"$SETIP_SH" update </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "FW 暂停期间 setip update 跳过重载 inet_setip_geoip"

svc_pause_line="$(grep -m1 '^ExecStart=' "${MOCK_SYSTEMD_DIR}/setip-geoip.service" || true)"
assert_contains "$svc_pause_line" ".pause_fw" "setip-geoip.service ExecStart 包含 .pause_fw 启动守卫"
assert_contains "$svc_pause_line" ".pause_pf" "setip-geoip.service ExecStart 包含 .pause_pf 启动守卫"

"$SETIP_SH" resume fw </dev/null >/dev/null
assert_file_not_exists "${MOCK_SETIP_DIR}/.pause_fw" "setip resume fw 清除 .pause_fw"
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "setip resume fw 立即恢复 inet_setip_geoip"

set +e
doctor_ok_out="$(SETIP_MOCK_TCP_PROBE="198.51.100.10:8096=28" "$SETIP_SH" doctor </dev/null 2>&1)"
doctor_ok_rc=$?
doctor_json_out="$(SETIP_MOCK_TCP_PROBE="198.51.100.10:8096=28" "$SETIP_SH" doctor --json </dev/null 2>"${TEST_ROOT}/doctor_json.err")"
doctor_json_rc=$?
set -e
if [ -r /proc/sys/net/ipv4/ip_forward ] && [ "$(tr -d '[:space:]' < /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)" = "1" ]; then
    assert_eq "0" "$doctor_ok_rc" "ip_forward=1 时 setip doctor 返回 0"
    assert_eq "0" "$doctor_json_rc" "ip_forward=1 时 setip doctor --json 返回 0"
else
    pass "非 root 环境 ip_forward!=1 时 setip doctor 正常输出诊断 (rc=${doctor_ok_rc})"
fi
assert_contains "$doctor_ok_out" "28ms" "setip doctor 展示 TCP 探测延迟 28ms"
if printf '%s' "$doctor_json_out" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); assert isinstance(d.get("ok"), bool) and "checks" in d and "probes" in d and any(p.get("latency_ms") == 28 for p in d["probes"])'; then
    pass "setip doctor --json 输出合法 JSON 且包含 probes latency_ms=28"
else
    fail "setip doctor --json 输出异常: ${doctor_json_out}"
fi

# 严重错误场景 (如 nginx -t 失败) 下 doctor 应返回非零退出码
write_conf "yes" "yes" "no" "" '    "gx|55822"' ""
"$SETIP_SH" apply </dev/null >/dev/null
touch "${MOCK_STATE}/nginx_fail"
set +e
"$SETIP_SH" doctor </dev/null >/dev/null 2>&1
doctor_err_rc=$?
set -e
rm -f "${MOCK_STATE}/nginx_fail"
if [ "$doctor_err_rc" -ne 0 ]; then
    pass "存在严重错误时 setip doctor 返回非零退出码 (${doctor_err_rc})"
else
    fail "存在严重错误时 setip doctor 应返回非零退出码"
fi

# -------------------- 10.8 NPM 零重载短路与极简 npm-list 测试 --------------------
printf '\n=== 10.8 零重载短路、废弃配置项兼容与极简 npm-list 测试 ===\n'
write_conf "yes" "no" "no" "" '    "gx|55822"' ""
printf 'NPM_CF_REALIP="no"\n' >> "${MOCK_SETIP_DIR}/geoip.conf"
"$SETIP_SH" apply --npm </dev/null >/dev/null
npmlist_out="$("$SETIP_SH" npm-list </dev/null 2>&1)"
assert_contains "$npmlist_out" "include /data/geoip/china.conf;" "npm-list 输出内置 china.conf 引用"
assert_not_contains "$npmlist_out" "cloudflare-realip.conf" "npm-list 已移除 Cloudflare 真实 IP 段落"

rm -f "${MOCK_STATE}/nginx_reloaded"
noop_npm_out="$("$SETIP_SH" apply --npm </dev/null 2>&1)"
assert_contains "$noop_npm_out" "NPM 规则无变更，跳过重载" "NPM 内容未变化时触发 cmp -s 零重载短路"
assert_file_not_exists "${MOCK_STATE}/nginx_reloaded" "NPM 零重载短路后未调用 nginx -s reload"

# -------------------- 10.9 Sysctl 99-zzz-setip-forward.conf 与旧配置清理 --------------------
printf '\n=== 10.9 99-zzz-setip-forward.conf 持久化与旧 99-setip-forward.conf 清理 ===\n'
touch "${MOCK_SYSCTL_DIR}/99-setip-forward.conf"
write_conf "no" "no" "yes" "" "" '    "8096|198.51.100.10|8096|tcp|emby"'
SETIP_SKIP_SYSCTL=0 "$SETIP_SH" apply --pf </dev/null >/dev/null
assert_file_exists "${MOCK_SYSCTL_DIR}/99-zzz-setip-forward.conf" "SETIP_SKIP_SYSCTL=0 生成 99-zzz-setip-forward.conf"
assert_contains "$(< "${MOCK_SYSCTL_DIR}/99-zzz-setip-forward.conf")" "net.ipv4.ip_forward = 1" "99-zzz-setip-forward.conf 包含 net.ipv4.ip_forward = 1"
assert_file_not_exists "${MOCK_SYSCTL_DIR}/99-setip-forward.conf" "自动清理旧版 99-setip-forward.conf"

# -------------------- 10.10 FORWARD DROP / UFW / firewalld / iptables-nft / Podman / Systemd Timer --------------------
printf '\n=== 10.10 FORWARD DROP / UFW / firewalld / iptables-nft / Podman / Systemd Timer 回退测试 ===\n'
rm -f "${MOCK_STATE}/iptables_forward.txt"
SETIP_MOCK_IPT_NO_DOCKER_USER=1 "$SETIP_SH" apply --pf </dev/null >/dev/null
assert_contains "$(< "${MOCK_STATE}/iptables_forward.txt")" "setip-forward" "无 DOCKER-USER 且 FORWARD DROP 时自动写入 FORWARD 链"

rm -f "${MOCK_STATE}/iptables_forward.txt"
SETIP_MOCK_IPT_NO_DOCKER_USER=1 SETIP_MOCK_UFW=1 "$SETIP_SH" apply --pf </dev/null >/dev/null
assert_contains "$(< "${MOCK_STATE}/iptables_forward.txt")" "setip-forward" "UFW 激活且无 DOCKER-USER 时自动写入 FORWARD 放行规则"

rm -f "${MOCK_STATE}/firewalld_direct.txt"
SETIP_MOCK_FIREWALLD=1 "$SETIP_SH" apply --pf </dev/null >/dev/null
assert_contains "$(< "${MOCK_STATE}/firewalld_direct.txt")" "setip-forward" "firewalld drop 模式下自动配置 direct 放行规则"
rm -f "${MOCK_STATE}/iptables_forward.txt" "${MOCK_STATE}/firewalld_direct.txt"

rm -f "${MOCK_STATE}/iptables_backend.log"
SETIP_MOCK_LOG_IPT_BACKEND=1 "$SETIP_SH" apply --pf </dev/null >/dev/null
assert_contains "$(< "${MOCK_STATE}/iptables_backend.log")" "iptables" "iptables 后端兼容调用正常记录"

SYS_BIN_NODOCKER="${TEST_ROOT}/sys_bin_nodocker"
mkdir -p "$SYS_BIN_NODOCKER"
IFS=':' read -ra _sys_dirs <<< "$ORIG_SYS_PATH"
for _sd in "${_sys_dirs[@]}"; do
    [ -d "$_sd" ] || continue
    for _sb in "$_sd"/*; do
        [ -x "$_sb" ] || continue
        _sbn="$(basename "$_sb")"
        [ "$_sbn" = "docker" ] && continue
        [ -e "${SYS_BIN_NODOCKER}/${_sbn}" ] || ln -sf "$_sb" "${SYS_BIN_NODOCKER}/${_sbn}" 2>/dev/null || true
    done
done
pod_det_out="$(PATH="${MOCK_BIN_PODMAN}:${SYS_BIN_NODOCKER}" SETIP_PRESERVE_PATH=1 SETIP_MOCK_NO_DOCKER=1 SETIP_MOCK_PODMAN=1 "$SETIP_SH" detect-npm 2>&1)"
assert_contains "$pod_det_out" "podman" "无 docker 仅有 podman 时 detect-npm 识别 podman"
assert_contains "$pod_det_out" "npm-pod" "podman detect-npm 识别容器 npm-pod"
write_conf "yes" "no" "no" "" '    "gx|55822"' ""
sed -i 's/^NPM_RUNTIME=.*/NPM_RUNTIME="podman"/' "${MOCK_SETIP_DIR}/geoip.conf"
sed -i 's/^NPM_CONTAINER=.*/NPM_CONTAINER="npm-pod"/' "${MOCK_SETIP_DIR}/geoip.conf"
rm -f "${MOCK_STATE}/podman_nginx_reloaded" "${MOCK_NPM_DATA}/geoip/china.conf"
PATH="${MOCK_BIN_PODMAN}:${SYS_BIN_NODOCKER}" SETIP_PRESERVE_PATH=1 SETIP_MOCK_PODMAN=1 "$SETIP_SH" apply --npm </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/podman_nginx_reloaded" "podman 运行时成功触发 podman exec nginx -s reload"

rm -f "${MOCK_SYSTEMD_DIR}/setip-update.service" "${MOCK_SYSTEMD_DIR}/setip-update.timer" \
    "${MOCK_SYSTEMD_DIR}/setip-pf-refresh.service" "${MOCK_SYSTEMD_DIR}/setip-pf-refresh.timer" \
    "${MOCK_STATE}/enabled_units.txt"
write_conf "no" "yes" "yes" "" '    "gx|55822"' '    "8096|emby.example.com|8096|tcp|emby"'
PATH="${MOCK_BIN_NOCRON}:${ORIG_SYS_PATH}" SETIP_MOCK_SYSTEMD_TIMERS=1 SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_SYSTEMD_DIR}/setip-update.timer" "缺少 crontab 时自动生成 setip-update.timer"
assert_file_exists "${MOCK_SYSTEMD_DIR}/setip-pf-refresh.timer" "缺少 crontab 时自动生成 setip-pf-refresh.timer"
assert_contains "$(< "${MOCK_STATE}/enabled_units.txt")" "setip-update.timer" "systemd timer 回退已启用 setip-update.timer"
assert_contains "$(< "${MOCK_STATE}/enabled_units.txt")" "setip-pf-refresh.timer" "systemd timer 回退已启用 setip-pf-refresh.timer"

# -------------------- 10.11 IPV6_MODE=ignore / LOCAL_ALLOW=no / conntrack / PTY SIGINT+SIGHUP / self-update 校验与回退 --------------------
printf '\n=== 10.11 策略组合、conntrack UDP 清理、PTY 信号回滚与 self-update 校验/回退测试 ===\n'
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
sed -i 's/^IPV6_MODE=.*/IPV6_MODE="ignore"/' "${MOCK_SETIP_DIR}/geoip.conf"
sed -i 's/^LOCAL_ALLOW=.*/LOCAL_ALLOW="no"/' "${MOCK_SETIP_DIR}/geoip.conf"
"$SETIP_SH" apply --fw </dev/null >/dev/null
fw_ign_nft="$(< "${MOCK_SETIP_DIR}/fw-rules.nft")"
assert_not_contains "$fw_ign_nft" "meta nfproto ipv6" "IPV6_MODE=ignore 时不生成 IPv6 drop 规则"
assert_not_contains "$fw_ign_nft" "192.168.0.0/16" "LOCAL_ALLOW=no 时不生成内网放行规则"

# conntrack UDP 清理（域名 IP 变化时 pf-refresh 清理旧连接跟踪）
rm -f "${MOCK_STATE}/conntrack.log"
write_conf "no" "no" "yes" "" "" '    "8096|emby.example.com|8096|both|emby"'
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply --pf </dev/null >/dev/null
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.66"}' "$SETIP_SH" pf-refresh </dev/null >/dev/null
assert_contains "$(< "${MOCK_STATE}/conntrack.log")" "-D -p udp" "UDP 转发域名 IP 变更时调用 conntrack 清理旧跟踪"

# PTY SIGINT / SIGHUP 回滚测试
PTY_SIG_DRIVER="${TEST_ROOT}/pty_sig_driver.py"
cat > "$PTY_SIG_DRIVER" <<'PY'
import errno
import os
import pty
import select
import signal
import subprocess
import sys
import time

sig_name = sys.argv[1]
setip_sh = sys.argv[2]

env = os.environ.copy()
env["SSH_CONNECTION"] = "116.10.0.1 54321 1.1.1.1 55822"

master_fd, slave_fd = pty.openpty()
proc = subprocess.Popen(
    [setip_sh, "apply", "--fw"],
    stdin=slave_fd,
    stdout=slave_fd,
    stderr=slave_fd,
    env=env,
    start_new_session=True,
    close_fds=True,
)
os.close(slave_fd)

buf = ""
sig_sent = False
deadline = time.monotonic() + 12.0
while time.monotonic() < deadline:
    rlist, _, _ = select.select([master_fd], [], [], 0.1)
    if rlist:
        try:
            chunk = os.read(master_fd, 4096)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
        if (not sig_sent) and ("输入 ok 并回车" in buf):
            sig_sent = True
            if sig_name == "SIGINT":
                os.kill(proc.pid, signal.SIGINT)
            else:
                os.kill(proc.pid, signal.SIGHUP)
    if proc.poll() is not None and not rlist:
        break

os.close(master_fd)
rc = proc.wait(timeout=5.0)
if not sig_sent:
    sys.exit("prompt_not_seen")
if rc == 0:
    sys.exit("expected_nonzero_on_signal")
PY

rm -f "${MOCK_STATE}/nft_tables/inet_setip_geoip" "${MOCK_SETIP_DIR}/fw-rules.nft" "${MOCK_SETIP_DIR}/.applied_state" "${MOCK_SETIP_DIR}/.fw_unconfirmed"
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
SSH_CONNECTION="116.10.0.1 54321 1.1.1.1 55822" "$SETIP_SH" apply --fw --force </dev/null >/dev/null
sed -i 's/^SSH_ROLLBACK_TIMEOUT=.*/SSH_ROLLBACK_TIMEOUT="10"/' "${MOCK_SETIP_DIR}/geoip.conf"

for sig_kind in SIGINT SIGHUP; do
    write_conf "no" "yes" "no" "" '    "gx,gd|55822"' ""
    sed -i 's/^SSH_ROLLBACK_TIMEOUT=.*/SSH_ROLLBACK_TIMEOUT="10"/' "${MOCK_SETIP_DIR}/geoip.conf"
    rm -f "${MOCK_SETIP_DIR}/.fw_unconfirmed"
    set +e
    sig_err="$(python3 "$PTY_SIG_DRIVER" "$sig_kind" "$SETIP_SH" 2>&1)"
    sig_rc=$?
    set -e
    assert_eq "0" "$sig_rc" "PTY ${sig_kind} 中断确认时安全触发回滚 (${sig_err})"
    assert_not_contains "$(< "${MOCK_STATE}/nft_tables/inet_setip_geoip")" "59.0.0.0/24" "${sig_kind} 回滚后内核表恢复为旧规则"
    assert_file_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "${sig_kind} 回滚后生成 .fw_unconfirmed"
    rm -f "${MOCK_SETIP_DIR}/.fw_unconfirmed"
done

# self-update .sha256 不匹配拦截、降级拦截与 --rollback
cp "$SETIP_SH" "$MOCK_SETIP_BIN"
chmod +x "$MOCK_SETIP_BIN"
BAD_SHA_FILE="${TEST_ROOT}/bad.sha256"
printf '0000000000000000000000000000000000000000000000000000000000000000  setip.sh\n' > "$BAD_SHA_FILE"
if SETIP_UPDATE_URL="https://mock.local/setip.sh" SETIP_MOCK_UPDATE_FILE="$MOCK_V999_SH" SETIP_MOCK_SHA256_FILE="$BAD_SHA_FILE" "$MOCK_SETIP_BIN" self-update </dev/null >/dev/null 2>&1; then
    fail "self-update .sha256 校验失败时应拒绝覆盖"
else
    pass "self-update .sha256 校验不匹配已拦截"
fi
assert_eq "$expected_ver" "$(grep -m1 '^SETIP_VERSION=' "$MOCK_SETIP_BIN" | cut -d'"' -f2 || true)" ".sha256 拦截后保留原版本 ${expected_ver}"

MOCK_V100_SH="${TEST_ROOT}/mock_v100.sh"
python3 - "$SETIP_SH" "$MOCK_V100_SH" <<'PY'
import re
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_text(encoding="utf-8")
dst = re.sub(r'^SETIP_VERSION="[^"]*"', 'SETIP_VERSION="1.0.0"', src, count=1, flags=re.M)
Path(sys.argv[2]).write_text(dst, encoding="utf-8", newline="\n")
PY
chmod +x "$MOCK_V100_SH"

if SETIP_UPDATE_URL="https://mock.local/setip.sh" SETIP_MOCK_UPDATE_FILE="$MOCK_V100_SH" "$MOCK_SETIP_BIN" self-update </dev/null >/dev/null 2>&1; then
    fail "self-update 未传 --allow-downgrade 时应阻止降级到 1.0.0"
else
    pass "self-update 默认阻止版本降级 (1.0.0 < ${expected_ver})"
fi

if SETIP_UPDATE_URL="https://mock.local/setip.sh" SETIP_MOCK_UPDATE_FILE="$MOCK_V999_SH" "$MOCK_SETIP_BIN" self-update </dev/null >/dev/null 2>&1; then
    pass "self-update 正常升级到 v9.9.9 并保留回退备份"
else
    fail "self-update 升级到 v9.9.9 失败"
fi
assert_eq "9.9.9" "$(grep -m1 '^SETIP_VERSION=' "$MOCK_SETIP_BIN" | cut -d'"' -f2 || true)" "升级后版本为 9.9.9"
assert_file_exists "${MOCK_SETIP_DIR}/.setip.prev" "self-update 备份旧版本到 .setip.prev"

"$MOCK_SETIP_BIN" self-update --rollback </dev/null >/dev/null
assert_eq "$expected_ver" "$(grep -m1 '^SETIP_VERSION=' "$MOCK_SETIP_BIN" | cut -d'"' -f2 || true)" "self-update --rollback 成功回退至原版本 ${expected_ver}"

# -------------------- 10.12 v1.4.1 P0/P1 深度稳定性与边界回归测试 --------------------
printf '\n=== 10.12 v1.4.1 P0/P1 深度稳定性与边界回归测试 ===\n'

# 1) _is_managed_geoip_conf 对混合 allow + server { 用户配置保护（apply --npm 与回滚均不得误删）
printf 'allow 1.2.3.4/32;\ndeny all;\nserver {\n    listen 80;\n    location / { return 200 "ok"; }\n}\n' > "${MOCK_NPM_DATA}/geoip/mixed_user.conf"
printf 'set_real_ip_from 173.245.48.0/20;\nserver {\n    listen 80;\n}\n' > "${MOCK_NPM_DATA}/geoip/cloudflare-realip.conf"
if bash -c 'SETIP_LIB_ONLY=1; source "$1"; ! _is_managed_geoip_conf "$2" && ! _is_managed_geoip_conf "$3"' _ "$SETIP_SH" "${MOCK_NPM_DATA}/geoip/mixed_user.conf" "${MOCK_NPM_DATA}/geoip/cloudflare-realip.conf"; then
    pass "_is_managed_geoip_conf 拒绝将混合 server {} 用户配置识别为受管文件"
else
    fail "_is_managed_geoip_conf 误判混合 allow/realip + server {} 用户配置"
fi
write_conf "yes" "no" "no" "" '    "gx|55822"' ""
"$SETIP_SH" apply --npm </dev/null >/dev/null
assert_file_exists "${MOCK_NPM_DATA}/geoip/mixed_user.conf" "apply --npm 保留混合 allow + server {} 的 mixed_user.conf"
assert_file_exists "${MOCK_NPM_DATA}/geoip/cloudflare-realip.conf" "apply --npm (CF Real-IP关闭) 保留混合 server {} 的 cloudflare-realip.conf"
touch "${MOCK_STATE}/nginx_fail"
"$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1 || true
rm -f "${MOCK_STATE}/nginx_fail"
assert_file_exists "${MOCK_NPM_DATA}/geoip/mixed_user.conf" "nginx -t 回滚后仍保留 mixed_user.conf"
rm -f "${MOCK_NPM_DATA}/geoip/mixed_user.conf" "${MOCK_NPM_DATA}/geoip/cloudflare-realip.conf"

# 2) 主源失效自动切换镜像源时 stdout 不得混入 [INFO] 日志
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
set +e
mirror_out="$(SETIP_BASE_URL="https://primary-down.mock.local/iplist/data" SETIP_BASE_URL_MIRRORS="https://mock.local/iplist/data" SETIP_MOCK_MIRROR_FAIL_HOST="primary-down.mock.local" "$SETIP_SH" apply --fw --refresh </dev/null 2>&1)"
mirror_rc=$?
set -e
assert_eq "0" "$mirror_rc" "主数据源不可用时镜像切换 clean apply 成功"
assert_contains "$mirror_out" "切换镜像源" "镜像切换正常输出切换提示"
assert_contains "$(< "${MOCK_SETIP_DIR}/fw-rules.nft")" "116.10.0.0/22" "镜像切换后成功生成 fw-rules.nft"

# 3) curl -Z 返回非零但写入 6 条合法 CIDR + HTTP 200 HTML 假包均不污染现有缓存
write_conf "no" "yes" "no" "" '    "gx,gd|55822"' ""
"$SETIP_SH" apply --fw --refresh </dev/null >/dev/null
touch "${MOCK_STATE}/curl_fail_6lines"
set +e
trunc6_out="$("$SETIP_SH" apply --fw --refresh </dev/null 2>&1)"
trunc6_rc=$?
set -e
rm -f "${MOCK_STATE}/curl_fail_6lines"
assert_eq "0" "$trunc6_rc" "curl -Z 截断6行非零退出时安全回退缓存"
assert_contains "$trunc6_out" "回退使用本地缓存" "curl -Z 非零退出时触发缓存回退告警"
assert_not_contains "$(< "${MOCK_SETIP_DIR}/cache/440000.txt")" "59.99.1.0/24" "截断6行非零下载未覆盖 440000.txt 缓存"
assert_contains "$(< "${MOCK_SETIP_DIR}/cache/440000.txt")" "59.0.0.0/24" "440000.txt 缓存完整保留原有网段"

touch "${MOCK_STATE}/curl_html_200"
set +e
html200_out="$("$SETIP_SH" apply --fw --refresh </dev/null 2>&1)"
html200_rc=$?
set -e
rm -f "${MOCK_STATE}/curl_html_200"
assert_eq "0" "$html200_rc" "HTTP 200 HTML 污染包被拒绝并安全回退缓存"
assert_contains "$html200_out" "回退使用本地缓存" "HTML 污染包触发缓存回退告警"
assert_not_contains "$(< "${MOCK_SETIP_DIR}/cache/440000.txt")" "<html>" "HTML 污染内容未写入 440000.txt 缓存"

# 4) setip fw del 1 整条删除 vs setip fw del 80 部分删除 + remove_port_from_fw_rules 范围拆分 (440-445 去 443)
write_conf "no" "yes" "no" "" '    "gx|80 443"' ""
"$SETIP_SH" fw del 80 </dev/null >/dev/null
fw_del80_conf="$(< "${MOCK_SETIP_DIR}/geoip.conf")"
assert_contains "$fw_del80_conf" '"gx|443"' "setip fw del 80 仅移除 80 并保留 443"
assert_not_contains "$fw_del80_conf" '"gx|80 443"' "setip fw del 80 已更新规则行"

write_conf "no" "yes" "no" "" '    "gx|80 443"' ""
"$SETIP_SH" fw del 1 </dev/null >/dev/null
fw_del1_conf="$(< "${MOCK_SETIP_DIR}/geoip.conf")"
assert_not_contains "$fw_del1_conf" "443" "setip fw del 1 整条删除 gx|80 443（未误当端口号 1）"

split_res="$(
    bash -c '
        SETIP_LIB_ONLY=1
        source "$1"
        # shellcheck disable=SC2034
        RULES=("gx|440-445")
        remove_port_from_fw_rules "443"
        printf "%s\n" "${RULES[*]:-}"
    ' _ "$SETIP_SH"
)"
assert_eq "gx|440-442 444-445" "$split_res" "remove_port_from_fw_rules 从 440-445 剔除 443 拆分为 440-442 444-445"

# 5) 危险 IPv6 超网与含 ::/128 网段拒绝 (8000::/1, fe00::/7, ::/64)
for bad_v6_cidr in "8000::/1" "fe00::/7" "::/64"; do
    if bash -c 'SETIP_LIB_ONLY=1; source "$1"; validate_extra_allow "$2"' _ "$SETIP_SH" "$bad_v6_cidr" </dev/null >/dev/null 2>&1; then
        fail "validate_extra_allow 应拒绝危险 IPv6 网段 ${bad_v6_cidr}"
    else
        pass "validate_extra_allow 已拒绝 ${bad_v6_cidr}"
    fi
    write_conf "no" "yes" "no" "$bad_v6_cidr" '    "gx|55822"' ""
    if "$SETIP_SH" apply --fw </dev/null >/dev/null 2>&1; then
        fail "apply 应拒绝 EXTRA_ALLOW=${bad_v6_cidr}"
    else
        pass "apply 已拒绝 EXTRA_ALLOW=${bad_v6_cidr}"
    fi
done

# 6) CRLF geoip.conf 正常纯数据解析 + 非白名单语句/标量 RULES 严格拦截
python3 - "${MOCK_SETIP_DIR}/geoip.conf" <<'PY'
import sys
from pathlib import Path

content = (
    'BASE_URL="https://mock.local/iplist/data"\r\n'
    'ENABLE_FW="yes"\r\n'
    'ENABLE_NPM="no"\r\n'
    'ENABLE_PF="no"\r\n'
    'PROXY=""\r\n'
    'RULES=(\r\n'
    '    "gx|55822"\r\n'
    ')\r\n'
)
Path(sys.argv[1]).write_bytes(content.encode("utf-8"))
PY
crlf_res="$(
    bash -c '
        SETIP_LIB_ONLY=1
        source "$1"
        load_config
        save_config
        printf "PROXY=%s|IS_ARR=%s\n" "${PROXY:-}" "$(declare -p RULES 2>/dev/null || true)"
    ' _ "$SETIP_SH" </dev/null 2>&1
)"
assert_contains "$crlf_res" "declare -a RULES" "CRLF geoip.conf 纯数据解析后 RULES 保持数组类型"
assert_contains "$(< "${MOCK_SETIP_DIR}/geoip.conf")" 'PROXY=""' "CRLF geoip.conf 解析后 save_config 正常落盘"

python3 - "${MOCK_SETIP_DIR}/geoip.conf" "${TEST_ROOT}/poison_probe" <<'PY'
import sys
from pathlib import Path

content = (
    f'tmp_clean="{sys.argv[2]}"\r\n'
    f'_scf_tmp_clean="{sys.argv[2]}_scf"\r\n'
    'unset PROXY\r\n'
    'RULES=""\r\n'
)
Path(sys.argv[1]).write_bytes(content.encode("utf-8"))
PY
if bash -c 'SETIP_LIB_ONLY=1; source "$1"; load_config' _ "$SETIP_SH" </dev/null >/dev/null 2>&1; then
    fail "含未知变量/unset/标量 RULES 的 CRLF geoip.conf 应被纯数据解析器拒绝"
else
    pass "含未知变量/unset/标量 RULES 的 CRLF geoip.conf 被纯数据解析器拒绝"
fi
assert_file_not_exists "${TEST_ROOT}/poison_probe" "CRLF geoip.conf 未触发局部变量污染"

# 7) 08/09 前导零分钟数/时间戳 pause 处理与 resume --if-expired
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
"$SETIP_SH" apply --fw </dev/null >/dev/null
"$SETIP_SH" pause fw --minutes 08 </dev/null >/dev/null
assert_file_exists "${MOCK_SETIP_DIR}/.pause_fw" "setip pause fw --minutes 08 正常创建 .pause_fw（无八进制报错）"
"$SETIP_SH" pause fw --minutes 09 </dev/null >/dev/null
assert_contains "$("$SETIP_SH" status </dev/null 2>&1)" "已暂停" "setip pause fw --minutes 09 正常生效"

printf 'until=%s\n' "$(( $(date +%s) + 600 ))" > "${MOCK_SETIP_DIR}/.pause_fw"
"$SETIP_SH" resume fw --if-expired </dev/null >/dev/null
assert_file_exists "${MOCK_SETIP_DIR}/.pause_fw" "未过期时 resume fw --if-expired 不提前解除暂停"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "未过期时 resume fw --if-expired 不加载防火墙表"

printf 'until=%s\n' "$(( $(date +%s) - 60 ))" > "${MOCK_SETIP_DIR}/.pause_fw"
"$SETIP_SH" resume fw --if-expired </dev/null >/dev/null
assert_file_not_exists "${MOCK_SETIP_DIR}/.pause_fw" "已过期时 resume fw --if-expired 自动清理 .pause_fw"
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "已过期时 resume fw --if-expired 自动恢复防火墙表"

# 8) umask 0077 权限 0644、nginx -s reload 失败自动回滚与 npm-rollback-backup.* 最多保留 3 份并自清理
write_conf "yes" "no" "no" "" '    "gx|55822"' ""
sed -i 's/^NPM_ALL_PROVINCES=.*/NPM_ALL_PROVINCES="yes"/' "${MOCK_SETIP_DIR}/geoip.conf"
(umask 0077; "$SETIP_SH" apply --npm </dev/null >/dev/null)
assert_eq "644" "$(stat -c '%a' "${MOCK_NPM_DATA}/geoip/gx.conf")" "umask 0077 下原子部署 gx.conf 权限为 0644"

rm -rf "${MOCK_SETIP_DIR}"/npm-rollback-backup.*
printf '# SENTINEL_RELOAD_RB\nallow 9.9.9.9/32;\ndeny all;\n' > "${MOCK_NPM_DATA}/geoip/gx.conf"
touch "${MOCK_STATE}/nginx_reload_fail"
if "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "nginx -s reload 失败时 apply --npm 应返回非零"
else
    pass "nginx -s reload 失败时 apply --npm 返回非零"
fi
rm -f "${MOCK_STATE}/nginx_reload_fail"
assert_contains "$(< "${MOCK_NPM_DATA}/geoip/gx.conf")" "SENTINEL_RELOAD_RB" "nginx -s reload 失败后 gx.conf 已自动回滚"

TMP_NPM_PERSIST_BAK="${TEST_ROOT}/npm_persist_bak"
mkdir -p "$TMP_NPM_PERSIST_BAK"
printf '# GeoIP: china [test]\ndeny all;\n' > "${TMP_NPM_PERSIST_BAK}/china.conf"
bash -c '
    SETIP_LIB_ONLY=1
    source "$1"
    for _i in 1 2 3 4; do
        _rollback_npm_with_persist "/etc/nginx/conf.d" "$2" "rollback test" "ok" >/dev/null 2>&1 || true
    done
' _ "$SETIP_SH" "$TMP_NPM_PERSIST_BAK"
rm -rf -- "$TMP_NPM_PERSIST_BAK"
bak_cnt="$(find "$MOCK_SETIP_DIR" -maxdepth 1 -type d -name 'npm-rollback-backup.*' | wc -l | tr -d '[:space:]')"
if [ "$bak_cnt" -ge 1 ] && [ "$bak_cnt" -le 3 ]; then
    pass "4 次回滚持久化后 npm-rollback-backup.* 数量裁剪为 ${bak_cnt} (<=3)"
else
    fail "npm-rollback-backup.* 数量异常: ${bak_cnt} (期望 1..3)"
fi
"$SETIP_SH" apply --npm </dev/null >/dev/null
bak_cnt_after="$(find "$MOCK_SETIP_DIR" -maxdepth 1 -type d -name 'npm-rollback-backup.*' | wc -l | tr -d '[:space:]')"
assert_eq "$bak_cnt" "$bak_cnt_after" "deploy_npm_confs 成功后保留失败回滚备份 npm-rollback-backup.*（最多保留 3 份）"
rm -rf "${MOCK_SETIP_DIR}"/npm-rollback-backup.*
sed -i 's/^NPM_ALL_PROVINCES=.*/NPM_ALL_PROVINCES="no"/' "${MOCK_SETIP_DIR}/geoip.conf"

# 9) PTY SIGKILL 强杀前台后，脱离会话的看门狗自动回滚内核表并保留 .fw_unconfirmed
PTY_KILL_DRIVER="${TEST_ROOT}/pty_sigkill_driver.py"
cat > "$PTY_KILL_DRIVER" <<'PY'
import errno
import os
import pty
import select
import signal
import subprocess
import sys
import time
from pathlib import Path

setip_sh = sys.argv[1]
kernel_nft = Path(sys.argv[2])

env = os.environ.copy()
env["SSH_CONNECTION"] = "116.10.0.1 54321 1.1.1.1 55822"

master_fd, slave_fd = pty.openpty()
proc = subprocess.Popen(
    [setip_sh, "apply", "--fw"],
    stdin=slave_fd,
    stdout=slave_fd,
    stderr=slave_fd,
    env=env,
    start_new_session=True,
    close_fds=True,
)
os.close(slave_fd)

buf = ""
killed = False
deadline = time.monotonic() + 12.0
while time.monotonic() < deadline:
    rlist, _, _ = select.select([master_fd], [], [], 0.1)
    if rlist:
        try:
            chunk = os.read(master_fd, 4096)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
        if (not killed) and ("输入 ok 并回车" in buf):
            if "59.0.0.0/24" not in kernel_nft.read_text(encoding="utf-8"):
                sys.exit("new_rule_not_loaded_before_sigkill")
            os.kill(proc.pid, signal.SIGKILL)
            killed = True
            break
    if proc.poll() is not None and not rlist:
        break

os.close(master_fd)
proc.wait(timeout=5.0)
if not killed:
    sys.exit("prompt_not_seen")

rb_deadline = time.monotonic() + 12.0
while time.monotonic() < rb_deadline:
    txt = kernel_nft.read_text(encoding="utf-8") if kernel_nft.exists() else ""
    if "59.0.0.0/24" not in txt and "116.10.0.0/22" in txt:
        sys.exit(0)
    time.sleep(0.2)
sys.exit("watchdog_did_not_rollback_after_sigkill")
PY

rm -f "${MOCK_STATE}/nft_tables/inet_setip_geoip" "${MOCK_SETIP_DIR}/fw-rules.nft" "${MOCK_SETIP_DIR}/.applied_state" "${MOCK_SETIP_DIR}/.fw_unconfirmed"
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
SSH_CONNECTION="116.10.0.1 54321 1.1.1.1 55822" "$SETIP_SH" apply --fw --force </dev/null >/dev/null
write_conf "no" "yes" "no" "" '    "gx,gd|55822"' ""
sed -i 's/^SSH_ROLLBACK_TIMEOUT=.*/SSH_ROLLBACK_TIMEOUT="2"/' "${MOCK_SETIP_DIR}/geoip.conf"
set +e
sigkill_err="$(python3 "$PTY_KILL_DRIVER" "$SETIP_SH" "${MOCK_STATE}/nft_tables/inet_setip_geoip" 2>&1)"
sigkill_rc=$?
set -e
assert_eq "0" "$sigkill_rc" "前台被 SIGKILL 强杀后看门狗独立完成超时自动回滚 (${sigkill_err})"
assert_file_exists "${MOCK_SETIP_DIR}/.fw_unconfirmed" "SIGKILL 看门狗回滚后保留 .fw_unconfirmed"
rm -f "${MOCK_SETIP_DIR}/.fw_unconfirmed"

# 10) _truncate_log_file 截断与原地保留尾部内容
TRUNC_LOG="${TEST_ROOT}/truncate_test.log"
python3 - "$TRUNC_LOG" <<'PY'
import sys
from pathlib import Path
Path(sys.argv[1]).write_text("".join(f"line_{i}\n" for i in range(1, 601)), encoding="utf-8")
PY
bash -c 'SETIP_LIB_ONLY=1; source "$1"; _truncate_log_file "$2" 500' _ "$SETIP_SH" "$TRUNC_LOG"
assert_eq "500" "$(wc -l < "$TRUNC_LOG" | tr -d '[:space:]')" "_truncate_log_file 将 600 行日志安全截断至 500 行"
assert_eq "line_101" "$(head -n 1 "$TRUNC_LOG")" "_truncate_log_file 截断后保留最新尾部起始行 line_101"
assert_eq "line_600" "$(tail -n 1 "$TRUNC_LOG")" "_truncate_log_file 截断后保留最新末尾行 line_600"

# 11) 并发锁竞争非阻塞跳过与 _run_no_lock_fd 不泄漏锁 FD
LOCK_READY="${TEST_ROOT}/lock_ready"
LOCK_HOLDER_PID=""
python3 - "${MOCK_SETIP_DIR}/.setip.lock" "$LOCK_READY" <<'PY' &
import fcntl
import os
import sys
import time
from pathlib import Path

lock_path = Path(sys.argv[1])
ready_path = Path(sys.argv[2])
lock_path.parent.mkdir(parents=True, exist_ok=True)
fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
ready_path.write_text("locked\n", encoding="utf-8")
time.sleep(20)
PY
LOCK_HOLDER_PID=$!
_wait_i=0
while [ ! -f "$LOCK_READY" ] && [ "$_wait_i" -lt 40 ]; do
    sleep 0.05
    _wait_i=$((_wait_i + 1))
done
set +e
lock_nb_rc=0
bash -c 'SETIP_LIB_ONLY=1; source "$1"; _acquire_setip_lock 1' _ "$SETIP_SH" </dev/null >/dev/null 2>&1 || lock_nb_rc=$?
lock_upd_out="$("$SETIP_SH" update </dev/null 2>&1)"
lock_upd_rc=$?
set -e
kill "$LOCK_HOLDER_PID" 2>/dev/null || true
wait "$LOCK_HOLDER_PID" 2>/dev/null || true
rm -f "$LOCK_READY"
assert_eq "2" "$lock_nb_rc" "_acquire_setip_lock 1 在持锁竞争时立即返回 2"
assert_eq "0" "$lock_upd_rc" "非交互 setip update 在持锁竞争时安全跳过返回 0"
assert_contains "$lock_upd_out" "另一 setip 进程正在运行" "锁竞争时输出并发跳过提示"

if bash -c '
    SETIP_LIB_ONLY=1
    source "$1"
    _acquire_setip_lock 0
    [ -n "${_SETIP_LOCK_FD:-}" ] || exit 1
    if _run_no_lock_fd python3 -c "import os,sys; os.fstat(int(sys.argv[1]))" "$_SETIP_LOCK_FD" 2>/dev/null; then
        _release_setip_lock
        exit 1
    fi
    _release_setip_lock
    exit 0
' _ "$SETIP_SH"; then
    pass "_run_no_lock_fd 关闭动态锁 FD 后子进程不继承锁句柄"
else
    fail "_run_no_lock_fd 未能关闭子进程中的动态锁 FD"
fi

# 12) SETIP_MOCK_SHA256_FAIL=1 时拒绝无校验更新
cp "$SETIP_SH" "$MOCK_SETIP_BIN"
chmod +x "$MOCK_SETIP_BIN"
if env -u SETIP_UPDATE_URL SETIP_MOCK_UPDATE_FILE="$MOCK_V999_SH" SETIP_MOCK_SHA256_FAIL=1 "$MOCK_SETIP_BIN" self-update </dev/null >/dev/null 2>&1; then
    fail "SETIP_MOCK_SHA256_FAIL=1 时 self-update 应拒绝未通过校验的更新"
else
    pass "SETIP_MOCK_SHA256_FAIL=1 时 self-update 安全中止"
fi
assert_eq "$expected_ver" "$(grep -m1 '^SETIP_VERSION=' "$MOCK_SETIP_BIN" | cut -d'"' -f2 || true)" "SHA256 获取失败中止后保留原版本 ${expected_ver}"

# 13) --json 错误路径均输出合法结构化 JSON {"ok":false,"error":...} 且不污染 stdout
write_conf "yes" "yes" "yes" "" '    "gx|55822"' '    "8096|198.51.100.10|8096|tcp|emby"'
_json_err_cases=(
    "fw add bad_port gx --json"
    "fw del 999 --json"
    "pf del nonexistent --json"
    "npm add invalid_region --json"
    "fw list --unknown-flag --json"
)
for _jcase in "${_json_err_cases[@]}"; do
    read -ra _jargs <<< "$_jcase"
    set +e
    _jout="$("$SETIP_SH" "${_jargs[@]}" </dev/null 2>"${TEST_ROOT}/json_err.stderr")"
    _jrc=$?
    set -e
    if [ "$_jrc" -ne 0 ] && printf '%s' "$_jout" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); assert d.get("ok") is False and isinstance(d.get("error"), str) and len(d["error"]) > 0'; then
        pass "--json 错误路径输出合法 JSON error: setip ${_jcase}"
    else
        fail "--json 错误路径输出异常: setip ${_jcase} (rc=${_jrc}, stdout='${_jout}')"
    fi
done

# 14) 安全加固与契约一致性回归：零 source 配置防注入、Cron 5 段值域、敏感子路径拦截、非受管纯 ACL 保护、PID 复用防误杀、mkdir 锁兜底、JSON 类型与 --label --json 消歧
PWN_MARKER="${TEST_ROOT}/pwn_executed"
rm -f "$PWN_MARKER"
cat > "${MOCK_SETIP_DIR}/geoip.conf" <<EOF
ENABLE_FW="\$(touch ${PWN_MARKER})"
touch "${PWN_MARKER}"
foo() { touch "${PWN_MARKER}"; }
EOF
chmod 0600 "${MOCK_SETIP_DIR}/geoip.conf"
if bash -c 'SETIP_LIB_ONLY=1; source "$1"; load_config' _ "$SETIP_SH" >/dev/null 2>&1; then
    fail "包含命令注入或未知语句的 geoip.conf 应被纯数据解析器拒绝"
else
    pass "纯数据解析器拒绝含命令替换与非法语句的 geoip.conf"
fi
assert_file_not_exists "$PWN_MARKER" "解析恶意 geoip.conf 零代码执行（未触发 touch）"

ln -sf "/etc/passwd" "${MOCK_SETIP_DIR}/geoip.conf.symlink"
mv -f "${MOCK_SETIP_DIR}/geoip.conf.symlink" "${MOCK_SETIP_DIR}/geoip.conf"
if bash -c 'SETIP_LIB_ONLY=1; source "$1"; load_config' _ "$SETIP_SH" >/dev/null 2>&1; then
    fail "符号链接 geoip.conf 应被拒绝加载"
else
    pass "符号链接 geoip.conf 已拒绝加载"
fi
rm -f "${MOCK_SETIP_DIR}/geoip.conf"
write_conf "yes" "yes" "yes" "" '    "gx|55822"' '    "8096|198.51.100.10|8096|tcp|emby"'

if bash -c '
    SETIP_LIB_ONLY=1; source "$1"
    validate_cron_schedule "30 4 * * 2" || exit 1
    validate_cron_schedule "*/15 0-6 1,15 1-12 0-7" || exit 1
    ! validate_cron_schedule "99 99 99 99 99" || exit 1
    ! validate_cron_schedule "*/0 * * * *" || exit 1
    ! validate_cron_schedule "30-10 * * * *" || exit 1
    ! validate_safe_path "/root/.ssh" || exit 1
    ! validate_safe_path "/etc/cron.d" || exit 1
    ! validate_npm_out_dir "/usr/local/share/geoip" || exit 1
    ! validate_npm_out_dir "/root/.ssh/keys" || exit 1
' _ "$SETIP_SH"; then
    pass "Cron 5 段范围校验与敏感路径子树拦截全部符合预期"
else
    fail "Cron 5 段范围校验或敏感路径子树拦截异常"
fi

USER_ACL_CONF="${MOCK_NPM_DATA}/geoip/user_office_acl.conf"
printf '# Handwritten office ACL\nallow 10.10.0.0/16;\ndeny all;\n' > "$USER_ACL_CONF"
"$SETIP_SH" apply --npm </dev/null >/dev/null
assert_file_exists "$USER_ACL_CONF" "无 # GeoIP: 头标的用户手写纯 ACL .conf 未被误删"
rm -f "$USER_ACL_CONF"

sleep 30 >/dev/null 2>&1 &
INNOCENT_PID=$!
printf '%s\n' "$INNOCENT_PID" > "${MOCK_SETIP_DIR}/.pause_resume_fw.pid"
bash -c 'SETIP_LIB_ONLY=1; source "$1"; _cancel_pause_resume_timers fw' _ "$SETIP_SH"
if kill -0 "$INNOCENT_PID" 2>/dev/null; then
    pass "_cancel_pause_resume_timers 校验 cmdline 后拒绝误杀非 setip 进程"
    kill "$INNOCENT_PID" 2>/dev/null || true
    wait "$INNOCENT_PID" 2>/dev/null || true
else
    fail "_cancel_pause_resume_timers 误杀了非 setip 进程"
fi

# 验证无 flock 时 mkdir 目录锁兜底与 --label --json / --help --json / list ok=true 契约
"$SETIP_SH" pf add 19090 198.51.100.10 19090 --label --json </dev/null >/dev/null
pf_list_j="$("$SETIP_SH" pf list --json </dev/null)"
fw_list_j="$("$SETIP_SH" fw list --json </dev/null)"
npm_list_j="$("$SETIP_SH" npm list --json </dev/null)"
help_j="$("$SETIP_SH" fw --help --json </dev/null)"
if python3 - "$pf_list_j" "$fw_list_j" "$npm_list_j" "$help_j" <<'PY'; then
import json, sys
pf, fw, npm, hp = [json.loads(x) for x in sys.argv[1:5]]
assert pf["ok"] is True and isinstance(pf["enable_pf"], bool)
assert any(r["lport"] == "19090" and r["label"] == "--json" and isinstance(r["enabled"], bool) for r in pf["rules"])
assert fw["ok"] is True and isinstance(fw["enable_fw"], bool)
assert npm["ok"] is True and isinstance(npm["enable_npm"], bool) and "cf_realip" not in npm
assert hp["ok"] is True and "setip" in hp["help"]
PY
    pass "JSON 契约统一包含 ok/布尔类型，且 --label --json 与 --help --json 处理正确"
else
    fail "JSON 契约或 --label --json / --help --json 校验失败"
fi
"$SETIP_SH" pf del 19090 </dev/null >/dev/null

# 15) v2.3.0 深度回归：HTTP 源与投毒拦截、NPM 关闭真实状态与自动移除站点/SQLite include、保留地址探测、status --json、损坏配置只读失败、npm add 默认启用
if SETIP_BASE_URL="http://127.0.0.1:18080/iplist" "$SETIP_SH" apply --fw --refresh </dev/null >/dev/null 2>&1; then
    fail "明文 http:// SETIP_BASE_URL 应被拒绝"
else
    pass "明文 http:// SETIP_BASE_URL 已被拒绝"
fi

cp -a "${MOCK_SETIP_DIR}/cache/450000.txt" "${TEST_ROOT}/450000.txt.bak"
printf '8.8.8.0/24\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n' > "${MOCK_SETIP_DIR}/cache/450000.txt"
if "$SETIP_SH" test 8.8.8.8 55822 </dev/null >/dev/null 2>&1; then
    fail "含 8.8.8.0/24 投毒网段的缓存文件应被 setip test 拒绝"
else
    pass "setip test 拒绝含 8.8.8.0/24 投毒网段的缓存文件"
fi
mv -f "${TEST_ROOT}/450000.txt.bak" "${MOCK_SETIP_DIR}/cache/450000.txt"

# 验证配置损坏/未知键时只读命令返回非零且输出 ok:false（绝不伪装为空规则 ok:true）
cp -a "${MOCK_SETIP_DIR}/geoip.conf" "${TEST_ROOT}/geoip.conf.good"
printf 'UNKNOWN_ROGUE_KEY="1"\n' >> "${MOCK_SETIP_DIR}/geoip.conf"
for _ro_cmd in "fw list --json" "pf list --json" "npm list --json" "status --json" "doctor --json"; do
    read -ra _ro_args <<< "$_ro_cmd"
    set +e
    _ro_out="$("$SETIP_SH" "${_ro_args[@]}" </dev/null 2>/dev/null)"
    _ro_rc=$?
    set -e
    if [ "$_ro_rc" -ne 0 ] && printf '%s' "$_ro_out" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); assert d.get("ok") is False'; then
        pass "配置含未知键时 setip ${_ro_cmd} 返回非零且 ok=false"
    else
        fail "配置含未知键时 setip ${_ro_cmd} 未按预期报错 (rc=${_ro_rc}, out='${_ro_out}')"
    fi
done
mv -f "${TEST_ROOT}/geoip.conf.good" "${MOCK_SETIP_DIR}/geoip.conf"

# 验证 doctor 对未 mock 的 RFC 5737 文档保留地址返回 reserved 而非已连通，且 status --json 与 status -v nft 错误语义准确
write_conf "yes" "yes" "yes" "" '    "gx|55822"' '    "8096|198.51.100.10|8096|tcp|doc_srv"'
"$SETIP_SH" apply </dev/null >/dev/null
doc_res_json="$("$SETIP_SH" doctor --json </dev/null 2>/dev/null || true)"
st_json="$("$SETIP_SH" status --json </dev/null 2>/dev/null)"
if python3 - "$doc_res_json" "$st_json" "$expected_ver" <<'PY'; then
import json, sys
doc = json.loads(sys.argv[1])
st = json.loads(sys.argv[2])
expected_ver = sys.argv[3]
assert any(p["resolved_ip"] == "198.51.100.10" and p["status"] == "reserved" and p["latency_ms"] is None for p in doc["probes"])
assert st["ok"] is True and st["version"] == expected_ver and st["modules"]["fw"]["state"] == "active" and "cf_realip" not in st["modules"]["npm"]
PY
    pass "doctor 识别 RFC 5737 保留地址 (status=reserved) 且 setip status --json 结构完整"
else
    fail "doctor 保留地址识别或 status --json 异常 (doc=${doc_res_json}, st=${st_json})"
fi

# 验证无本机 nginx 时 native 模式 apply --npm 失败且 status 不报“已生效”
write_conf "yes" "no" "no" "" "" ""
sed -i 's/^NPM_RUNTIME=.*/NPM_RUNTIME="native"/' "${MOCK_SETIP_DIR}/geoip.conf"
NO_NGX_BIN="${TEST_ROOT}/no_ngx_bin"
mkdir -p "$NO_NGX_BIN"
for _tool in bash sh awk sed grep cut tr wc head tail sort uniq cat cp mv rm mkdir mktemp chmod stat date id realpath readlink dirname basename find cmp sha256sum python3 flock; do
    _tp="$(command -v "$_tool" 2>/dev/null || true)"
    [ -n "$_tp" ] && ln -sf "$_tp" "${NO_NGX_BIN}/${_tool}" 2>/dev/null || true
done
if PATH="$NO_NGX_BIN" SETIP_PRESERVE_PATH=1 "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "无 nginx 二进制时 native 模式 apply --npm 应返回非零"
else
    pass "无 nginx 二进制时 native 模式 apply --npm 返回非零"
fi
no_ngx_st="$(PATH="$NO_NGX_BIN" SETIP_PRESERVE_PATH=1 "$SETIP_SH" status </dev/null 2>&1)"
assert_not_contains "$no_ngx_st" "NPM: ● 已生效" "无 nginx 时 status 不显示 NPM 已生效"

# 验证 npm add 默认自动开启 ENABLE_NPM=yes（--no-enable 可保持关闭），以及站点/SQLite 引用时 off/del 假成功拦截与 --clean-includes 自动摘除 include
write_conf "no" "no" "no" "" "" ""
add_j1="$("$SETIP_SH" npm add gx,gd ref_grp --no-enable --json </dev/null)"
add_j2="$("$SETIP_SH" npm add gx,gd ref_grp --replace --apply --json </dev/null)"
REF_SITE_CONF="${MOCK_NPM_DATA}/nginx/proxy_host/99.conf"
REF_SQLITE="${MOCK_NPM_DATA}/database.sqlite"
cat > "$REF_SITE_CONF" <<'EOF'
server {
    listen 443 ssl;
    include "/data/geoip/ref_grp.conf"; # custom group
    location / { return 200 "ok"; }
}
EOF
python3 - "$REF_SQLITE" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("CREATE TABLE IF NOT EXISTS proxy_host (id INTEGER PRIMARY KEY, advanced_config TEXT)")
conn.execute("DELETE FROM proxy_host")
conn.execute(
    "INSERT INTO proxy_host (id, advanced_config) VALUES (99, ?)",
    ('include "/data/geoip/ref_grp.conf";\nadd_header X-Test 1;\n',),
)
conn.commit()
conn.close()
PY

set +e
ret_grp_j="$("$SETIP_SH" npm toggle ref_grp off --apply --json </dev/null 2>/dev/null)"
ret_grp_rc=$?
set -e
if [ "$ret_grp_rc" -ne 0 ] && python3 - "$add_j1" "$add_j2" "$ret_grp_j" <<'PY'; then
import json, sys
a1, a2, rg = [json.loads(x) for x in sys.argv[1:4]]
assert a1["ok"] is True and a1["enable_npm"] is False and a1["applied"] is False
assert a2["ok"] is True and a2["enable_npm"] is True and a2["applied"] is True
assert rg["ok"] is False and rg["applied"] is False and "ref_grp.conf" in rg["retained"]
PY
    pass "npm add 默认开启总开关，且被站点引用时 off --apply 诚实返回 ok=false 与 retained 列表"
else
    fail "npm add 或被引用 off --apply JSON 契约不符合预期 (a1=${add_j1}, a2=${add_j2}, rg=${ret_grp_j})"
fi

clean_del_j="$("$SETIP_SH" npm del ref_grp --clean-includes --apply --json </dev/null)"
if python3 - "$clean_del_j" "$REF_SITE_CONF" "$REF_SQLITE" <<'PY'; then
import json, sqlite3, sys
from pathlib import Path
dj = json.loads(sys.argv[1])
site_txt = Path(sys.argv[2]).read_text(encoding="utf-8")
conn = sqlite3.connect(sys.argv[3])
adv_txt = conn.execute("SELECT advanced_config FROM proxy_host WHERE id = 99").fetchone()[0]
conn.close()
assert dj["ok"] is True and dj["applied"] is True and dj["includes_cleaned"] == 1 and "ref_grp.conf" in dj["removed"] and "ref_grp.conf" not in dj["retained"]
assert "ref_grp.conf" not in site_txt and 'return 200 "ok";' in site_txt
assert "ref_grp.conf" not in adv_txt and "add_header X-Test 1;" in adv_txt
PY
    pass "--clean-includes 自动移除 NPM 站点 .conf 与 database.sqlite 中的 include 引用并清理规则文件"
else
    fail "--clean-includes 清理站点与 SQLite include 引用失败 (dj=${clean_del_j})"
fi
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/ref_grp.conf" "--clean-includes 删除后磁盘不再残留 ref_grp.conf"
rm -f "$REF_SITE_CONF" "$REF_SQLITE"

# 16) v2.3.1 回归：SQLite WAL 在线备份与回滚、仅 DB 含 include 时精确计数与触发 reload、SQLite 异常禁止吞错并回滚已改站点 .conf
python3 - "$REF_SQLITE" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("CREATE TABLE IF NOT EXISTS proxy_host (id INTEGER PRIMARY KEY, advanced_config TEXT)")
conn.execute("DELETE FROM proxy_host")
conn.execute(
    "INSERT INTO proxy_host (id, advanced_config) VALUES (101, ?)",
    ("include /data/geoip/db_only_grp.conf;\nadd_header X-DB-Only 1;\n",),
)
conn.execute(
    "INSERT INTO proxy_host (id, advanced_config) VALUES (102, ?)",
    ("include /data/geoip/rb_grp.conf;\nadd_header X-Rollback 1;\n",),
)
conn.commit()
conn.close()
PY

# 16a: 仅 DB 有 include（无对应站点 .conf）时，clean-includes --apply 精确计入 cleaned=1 / db_includes_cleaned=1 并触发 Nginx reload
rm -f "${MOCK_STATE}/nginx_reloaded"
db_only_j="$("$SETIP_SH" npm clean-includes db_only_grp --apply --json </dev/null)"
if [ -f "${MOCK_STATE}/nginx_reloaded" ] && python3 - "$db_only_j" "$REF_SQLITE" <<'PY'; then
import json, sqlite3, sys
j = json.loads(sys.argv[1])
assert j["ok"] is True and j["applied"] is True and j["reloaded"] is True
assert j["includes_cleaned"] == 1 and j["host_includes_cleaned"] == 0 and j["db_includes_cleaned"] == 1
conn = sqlite3.connect(sys.argv[2])
adv101 = conn.execute("SELECT advanced_config FROM proxy_host WHERE id = 101").fetchone()[0]
integ = conn.execute("PRAGMA integrity_check").fetchone()[0]
conn.close()
assert "db_only_grp.conf" not in adv101 and "add_header X-DB-Only 1;" in adv101
assert integ == "ok"
PY
    pass "仅 database.sqlite 含 include 时精确计数 (includes_cleaned=1, db=1) 且触发 Nginx reload"
else
    fail "仅 database.sqlite 含 include 清理计数或 reload 异常 (j=${db_only_j})"
fi

# 16b: 仅 DB 修改后若 Nginx 校验失败 (nginx -t fail)，同样触发 SQLite 事务/在线备份回滚，保持 WAL 库完整性
touch "${MOCK_STATE}/nginx_fail"
set +e
rb_db_j="$("$SETIP_SH" npm clean-includes rb_grp --apply --json </dev/null 2>/dev/null)"
rb_db_rc=$?
set -e
rm -f "${MOCK_STATE}/nginx_fail"
if [ "$rb_db_rc" -ne 0 ] && python3 - "$rb_db_j" "$REF_SQLITE" <<'PY'; then
import json, sqlite3, sys
j = json.loads(sys.argv[1])
assert j["ok"] is False and j["includes_cleaned"] == 0
conn = sqlite3.connect(sys.argv[2])
adv102 = conn.execute("SELECT advanced_config FROM proxy_host WHERE id = 102").fetchone()[0]
integ = conn.execute("PRAGMA integrity_check").fetchone()[0]
conn.close()
assert "include /data/geoip/rb_grp.conf;" in adv102 and "add_header X-Rollback 1;" in adv102
assert integ == "ok"
PY
    pass "仅 DB 修改后 nginx -t 失败时完整回滚 WAL 模式 database.sqlite 且 integrity_check=ok"
else
    fail "仅 DB 修改后 nginx -t 失败未正确回滚 SQLite (rc=${rb_db_rc}, j=${rb_db_j})"
fi

# 16c: database.sqlite 损坏/报错时绝不吞错 (no except: pass)，且自动回滚已先行修改的站点 .conf
cat > "$REF_SITE_CONF" <<'EOF'
server {
    listen 443 ssl;
    include /data/geoip/err_grp.conf;
    location / { return 200 "ok"; }
}
EOF
rm -f "${REF_SQLITE}" "${REF_SQLITE}-wal" "${REF_SQLITE}-shm"
printf 'CORRUPT_NOT_SQLITE_BINARY_DATA\n' > "$REF_SQLITE"
set +e
err_db_j="$("$SETIP_SH" npm clean-includes err_grp --json </dev/null 2>/dev/null)"
err_db_rc=$?
set -e
if [ "$err_db_rc" -ne 0 ] && python3 - "$err_db_j" "$REF_SITE_CONF" <<'PY'; then
import json, sys
from pathlib import Path
j = json.loads(sys.argv[1])
site_txt = Path(sys.argv[2]).read_text(encoding="utf-8")
assert j["ok"] is False
assert "include /data/geoip/err_grp.conf;" in site_txt
PY
    pass "SQLite 读写异常不静默吞错，并原子回滚已修改的站点 .conf"
else
    fail "SQLite 异常未报错或未回滚已修改的站点 .conf (rc=${err_db_rc}, j=${err_db_j})"
fi
rm -f "$REF_SITE_CONF" "$REF_SQLITE" "${REF_SQLITE}-wal" "${REF_SQLITE}-shm"

# 17) v2.4.0 深度回归：
#   - P1-1: SQLite 行级增量合并回滚（不整库覆盖、不丢并发新建主机与并发字段编辑，支持 locations JSON）
#   - P1-2: 无运行中容器/Nginx 时 deploy_npm_confs 绝不提前改写磁盘
#   - P1-3: awk 与 engine.py 校验严格对齐（全 8 个 canary、跨界 bogon 172.0.0.0/11、前导零），以及缓存不一致自动重拉自愈
#   - P2-1: native 假 nginx 二进制或进程未运行时零重载短路不报 reloaded=1
#   - P2-2: 词法级 include 清理（不破坏引号内字符串、支持跨行 include、保持符号链接不退化为普通文件）
#   - P2-3: fw/pf 暂停状态下 --apply --json 返回非零与 ok=false, applied=false
#   - P2-4: pf add --label 'int:abc' / 'true' 类型不混淆
#   - 低危: 拒绝符号链接锁文件与日志截断

# 17a: P1-1 行级增量回滚（模拟 reload 期间并发新增主机 id=205 且并发修改 id=102，回滚后均不丢失）+ locations JSON 清理
python3 - "$REF_SQLITE" <<'PY'
import json, sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("CREATE TABLE proxy_host (id INTEGER PRIMARY KEY, advanced_config TEXT, locations TEXT)")
locs = [{"path": "/api", "advanced_config": "include /data/geoip/loc_grp.conf;\nproxy_set_header X-Loc 1;\n"}]
conn.execute(
    "INSERT INTO proxy_host (id, advanced_config, locations) VALUES (102, ?, ?)",
    ("include /data/geoip/loc_grp.conf;\nadd_header X-Orig 1;\n", json.dumps(locs)),
)
conn.commit()
conn.close()
PY
loc_clean_j="$("$SETIP_SH" npm clean-includes loc_grp --apply --json </dev/null)"
if python3 - "$loc_clean_j" "$REF_SQLITE" <<'PY'; then
import json, sqlite3, sys
j = json.loads(sys.argv[1])
assert j["ok"] is True and j["db_includes_cleaned"] == 2
conn = sqlite3.connect(sys.argv[2])
adv, locs_s = conn.execute("SELECT advanced_config, locations FROM proxy_host WHERE id = 102").fetchone()
conn.close()
assert "loc_grp.conf" not in adv and "loc_grp.conf" not in locs_s and "X-Loc 1" in locs_s
PY
    pass "SQLite proxy_host.locations JSON 内的 advanced_config include 也被精确清理并计数"
else
    fail "SQLite locations JSON include 清理异常 (j=${loc_clean_j})"
fi

# 验证并发新建/编辑主机在行级回滚下零数据丢失（直接模拟 manifest 已生成后并发插入 id=205 + 并发编辑 id=102，再触发 _rollback_npm_include_manifest）
RB_MANIFEST_DIR="${TEST_ROOT}/rb_merge_bak"
mkdir -p "$RB_MANIFEST_DIR"
python3 - "$REF_SQLITE" "$RB_MANIFEST_DIR" <<'PY'
import json, sqlite3, sys
from pathlib import Path
db_p, bak_p = sys.argv[1], Path(sys.argv[2])
conn = sqlite3.connect(db_p)
conn.execute("UPDATE proxy_host SET advanced_config = ? WHERE id = 102", ("add_header X-Orig 1;\nadd_header X-Concurrent-Edit 2;\n",))
conn.execute("INSERT INTO proxy_host (id, advanced_config, locations) VALUES (205, 'add_header X-NewHost 1;', '[]')")
conn.commit()
conn.close()
mf = [{
    "kind": "sqlite",
    "dst": db_p,
    "rows": [{
        "table": "proxy_host",
        "id": 102,
        "adv_changed": True,
        "old": "include /data/geoip/loc_grp.conf;\nadd_header X-Orig 1;\n",
        "new": "add_header X-Orig 1;\n",
        "removed_snippets": ["include /data/geoip/loc_grp.conf;"],
        "loc_changed": False,
    }],
}]
(bak_p / "manifest.json").write_text(json.dumps(mf), encoding="utf-8")
PY
if bash -c 'SETIP_LIB_ONLY=1; source "$1"; _rollback_npm_include_manifest "$2"' _ "$SETIP_SH" "$RB_MANIFEST_DIR" \
    && python3 - "$REF_SQLITE" <<'PY'; then
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
adv102 = conn.execute("SELECT advanced_config FROM proxy_host WHERE id = 102").fetchone()[0]
row205 = conn.execute("SELECT advanced_config FROM proxy_host WHERE id = 205").fetchone()
conn.close()
assert "include /data/geoip/loc_grp.conf;" in adv102 and "X-Concurrent-Edit 2" in adv102
assert row205 is not None and "X-NewHost 1" in row205[0]
PY
    pass "SQLite 行级增量合并回滚保留并发新增主机与并发字段编辑（零整库覆盖丢数据）"
else
    fail "SQLite 行级增量合并回滚丢失了并发新增主机或并发修改"
fi
rm -rf "$RB_MANIFEST_DIR" "$REF_SQLITE" "${REF_SQLITE}-wal" "${REF_SQLITE}-shm"

# 17b: P1-2 容器未运行时 apply --npm 不提前改写磁盘上的已有 .conf
write_conf "yes" "no" "no" "" '    "gx|keep_grp"' ""
"$SETIP_SH" apply --npm </dev/null >/dev/null
assert_file_exists "${MOCK_NPM_DATA}/geoip/keep_grp.conf" "容器在线时已生成 keep_grp.conf"
write_conf "yes" "no" "no" "" '    "gd|new_unapplied_grp"' ""
if SETIP_MOCK_NO_DOCKER=1 "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "容器停机时 apply --npm 应返回非零"
else
    pass "容器停机时 apply --npm 返回非零"
fi
assert_file_exists "${MOCK_NPM_DATA}/geoip/keep_grp.conf" "容器停机中止部署时未误删磁盘原有 keep_grp.conf"
assert_file_not_exists "${MOCK_NPM_DATA}/geoip/new_unapplied_grp.conf" "容器停机中止部署时未提前写入未生效的 new_unapplied_grp.conf"

# 17c: P1-3 _is_valid_ip_list_file 拦截全 8 个 canary、跨界 bogon (172.0.0.0/11)、前导零，且缓存跨文件失配自动重拉自愈
BAD_CIDR_F="${TEST_ROOT}/bad_cidr_test.txt"
for _bad_line in "149.112.112.0/24" "208.67.220.0/24" "208.67.222.0/24" "172.0.0.0/11" "01.02.03.0/24" "1.2.3.0/08"; do
    printf '%s\n116.10.0.0/24\n116.10.1.0/24\n116.10.2.0/24\n116.10.3.0/24\n116.20.0.0/24\n' "$_bad_line" > "$BAD_CIDR_F"
    if bash -c 'SETIP_LIB_ONLY=1; source "$1"; _is_valid_ip_list_file "$2"' _ "$SETIP_SH" "$BAD_CIDR_F"; then
        fail "_is_valid_ip_list_file 应拒绝非法/投毒网段: ${_bad_line}"
    else
        pass "_is_valid_ip_list_file 严格拒绝非法/投毒网段: ${_bad_line}"
    fi
done
rm -f "$BAD_CIDR_F"

# 往本地缓存 450000.txt 注入一条不在 china.txt 内的合法公网网段（模拟混合版本/投毒），验证 prefer_cache 自动自愈重拉而非卡死
printf '91.198.174.0/24\n' >> "${MOCK_SETIP_DIR}/cache/450000.txt"
write_conf "no" "yes" "no" "" '    "gx|55822"' ""
if "$SETIP_SH" apply --fw --cache </dev/null >/dev/null 2>&1 && ! grep -q '91.198.174.0/24' "${MOCK_SETIP_DIR}/cache/450000.txt"; then
    pass "本地缓存跨文件不变量失配时 prefer_cache 自动全量重拉自愈"
else
    fail "本地缓存跨文件不变量失配时 prefer_cache 未能自动重拉恢复"
fi

# 17d: P2-1 native 模式下恒失败假 nginx 二进制或进程未运行时，零变更 deploy 不得假报成功/reloaded=1
FAKE_NGX_BIN="${TEST_ROOT}/fake_ngx_bin"
mkdir -p "$FAKE_NGX_BIN"
cat > "${FAKE_NGX_BIN}/nginx" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "${FAKE_NGX_BIN}/nginx"
write_conf "yes" "no" "no" "" "" ""
"$SETIP_SH" apply --npm </dev/null >/dev/null
sed -i 's/^NPM_RUNTIME=.*/NPM_RUNTIME="native"/' "${MOCK_SETIP_DIR}/geoip.conf"
if PATH="${FAKE_NGX_BIN}:${PATH}" SETIP_MOCK_NATIVE_NGINX_RUNNING=1 "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "假 nginx (nginx -t 恒失败) 下零变更 apply --npm 不应报成功"
else
    pass "假 nginx (nginx -t 恒失败) 下零变更 apply --npm 诚实返回失败"
fi
if PATH="${FAKE_NGX_BIN}:${PATH}" SETIP_MOCK_NATIVE_NGINX_RUNNING=0 "$SETIP_SH" apply --npm </dev/null >/dev/null 2>&1; then
    fail "本机 Nginx 进程未运行时 native apply --npm 不应报成功"
else
    pass "本机 Nginx 进程未运行时 native apply --npm 诚实返回失败"
fi

# 17e: P2-2 词法级 include 清理（保留引号内文本、移除跨行 include、保持符号链接不拆断）
write_conf "yes" "no" "no" "" '    "gx|lex_grp"' ""
"$SETIP_SH" apply --npm </dev/null >/dev/null
REAL_VHOST="${TEST_ROOT}/real_site_vhost.conf"
LINK_VHOST="${MOCK_NPM_DATA}/nginx/proxy_host/188.conf"
cat > "$REAL_VHOST" <<'EOF'
server {
    listen 443 ssl;
    include
        "/data/geoip/lex_grp.conf"
        ; # multiline include
    location / {
        add_header X-Hint 'include /data/geoip/lex_grp.conf;';
        return 200 "include /data/geoip/lex_grp.conf;";
    }
}
EOF
ln -sf "$REAL_VHOST" "$LINK_VHOST"
lex_j="$("$SETIP_SH" npm clean-includes lex_grp --json </dev/null)"
if [ -L "$LINK_VHOST" ] && python3 - "$lex_j" "$REAL_VHOST" <<'PY'; then
import json, sys
from pathlib import Path
j = json.loads(sys.argv[1])
txt = Path(sys.argv[2]).read_text(encoding="utf-8")
assert j["ok"] is True and j["includes_cleaned"] == 1
assert "# multiline include" not in txt
assert "add_header X-Hint 'include /data/geoip/lex_grp.conf;';" in txt
assert 'return 200 "include /data/geoip/lex_grp.conf;";' in txt
PY
    pass "词法级 include 清理完整保留字符串字面量、正确清理跨行 include 且保持符号链接结构"
else
    fail "词法级 include 清理或符号链接保护异常 (is_link=$(test -L "$LINK_VHOST" && echo 1 || echo 0), j=${lex_j})"
fi
rm -f "$LINK_VHOST" "$REAL_VHOST"

# 17f: P2-3 & P2-4 fw/pf 暂停状态下 --apply --json 返回 ok=false/applied=false，且 pf --label 'int:abc' / 'true' 类型安全
write_conf "no" "yes" "yes" "" '    "gx|55822"' ""
"$SETIP_SH" apply </dev/null >/dev/null
lbl_j1="$("$SETIP_SH" pf add 19191 198.51.100.10 80 --label 'int:abc' --json </dev/null)"
lbl_j2="$("$SETIP_SH" pf add 19192 198.51.100.10 80 --label 'true' --json </dev/null)"
"$SETIP_SH" pause all </dev/null >/dev/null
set +e
p_fw_j="$("$SETIP_SH" fw add 19193 gx --apply --json </dev/null 2>/dev/null)"
p_fw_rc=$?
p_pf_j="$("$SETIP_SH" pf add 19194 198.51.100.10 80 --apply --json </dev/null 2>/dev/null)"
p_pf_rc=$?
set -e
"$SETIP_SH" resume all </dev/null >/dev/null
if [ "$p_fw_rc" -ne 0 ] && [ "$p_pf_rc" -ne 0 ] && python3 - "$lbl_j1" "$lbl_j2" "$p_fw_j" "$p_pf_j" <<'PY'; then
import json, sys
l1, l2, fwj, pfj = [json.loads(x) for x in sys.argv[1:5]]
assert l1["ok"] is True and l1["label"] == "int:abc" and l1["applied"] is False
assert l2["ok"] is True and l2["label"] == "true" and isinstance(l2["label"], str)
assert fwj["ok"] is False and fwj["applied"] is False
assert pfj["ok"] is False and pfj["applied"] is False
PY
    pass "pf --label 'int:abc'/'true' 无类型混淆，且 fw/pf 暂停时 --apply --json 诚实返回 ok=false, applied=false"
else
    fail "pf label 类型或暂停状态 --apply --json 校验异常 (l1=${lbl_j1}, l2=${lbl_j2}, fw=${p_fw_j}, pf=${p_pf_j})"
fi

# 17g: 低危项：拒绝符号链接锁文件与符号链接日志截断
VICTIM_F="${TEST_ROOT}/victim_keep.txt"
printf 'IMPORTANT_DATA_DO_NOT_TRUNCATE\n' > "$VICTIM_F"
rm -f "${MOCK_SETIP_DIR}/update.log"
ln -sf "$VICTIM_F" "${MOCK_SETIP_DIR}/update.log"
bash -c 'SETIP_LIB_ONLY=1; source "$1"; _truncate_log_file "$2" 1' _ "$SETIP_SH" "${MOCK_SETIP_DIR}/update.log"
rm -f "${MOCK_SETIP_DIR}/update.log"
assert_contains "$(< "$VICTIM_F")" "IMPORTANT_DATA_DO_NOT_TRUNCATE" "_truncate_log_file 拒绝跟随符号链接截断目标文件"

rm -f "${MOCK_SETIP_DIR}/.setip.lock"
ln -sf "$VICTIM_F" "${MOCK_SETIP_DIR}/.setip.lock"
if "$SETIP_SH" fw add 19199 gx --json </dev/null >/dev/null 2>&1; then
    rm -f "${MOCK_SETIP_DIR}/.setip.lock"
    fail "并发锁为符号链接时应拒绝加锁"
else
    rm -f "${MOCK_SETIP_DIR}/.setip.lock"
    pass "并发锁为符号链接时已安全拒绝加锁"
fi
rm -f "$VICTIM_F"

# -------------------- 10.13 可选 CI 真实 nft / nginx 校验 --------------------
if [ "${SETIP_REAL_NFT_CHECK:-0}" = "1" ] || [ "${SETIP_REAL_NGINX_CHECK:-0}" = "1" ]; then
    printf '\n=== 10.13 CI 真实 nftables 与 nginx -t 校验 ===\n'
    write_conf "yes" "yes" "yes" "1.2.3.4,2001:db8::1" '    "gx|55822,50000-50010"' '    "50000-50010|198.51.100.10|same|both|range_same"
    "51000-51002|198.51.100.20|52000-52002|tcp|range_off"'
    sed -i 's/^NPM_ALL_PROVINCES=.*/NPM_ALL_PROVINCES="yes"/' "${MOCK_SETIP_DIR}/geoip.conf"
    "$SETIP_SH" apply </dev/null >/dev/null

    real_prefix=()
    if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        real_prefix=(sudo -n)
    fi
    real_sys_path="${PATH#"${MOCK_BIN}":}"
    real_nft="$(PATH="$real_sys_path" command -v nft 2>/dev/null || true)"
    real_nginx="$(PATH="$real_sys_path" command -v nginx 2>/dev/null || true)"

    if [ "${SETIP_REAL_NFT_CHECK:-0}" = "1" ] && [ -n "$real_nft" ]; then
        if err_out="$("${real_prefix[@]+"${real_prefix[@]}"}" "$real_nft" -c -f "${MOCK_SETIP_DIR}/fw-rules.nft" 2>&1)"; then
            pass "真实 nft -c -f 校验 fw-rules.nft（含 IPv6 extra6 与端口范围）通过"
        else
            fail "真实 nft -c -f 校验 fw-rules.nft 失败 (${err_out})"
        fi
        if err_out="$("${real_prefix[@]+"${real_prefix[@]}"}" "$real_nft" -c -f "${MOCK_SETIP_DIR}/pf-rules.nft" 2>&1)"; then
            pass "真实 nft -c -f 校验 pf-rules.nft（含 1:1 范围与 dport map）通过"
        else
            fail "真实 nft -c -f 校验 pf-rules.nft 失败 (${err_out})"
        fi
        if command -v unshare >/dev/null 2>&1; then
            if err_out="$("${real_prefix[@]+"${real_prefix[@]}"}" unshare -n "$real_nft" -f "${MOCK_SETIP_DIR}/fw-rules.nft" 2>&1)"; then
                pass "真实 unshare -n nft -f 加载 fw-rules.nft 通过"
                if err_out="$("${real_prefix[@]+"${real_prefix[@]}"}" unshare -n "$real_nft" -f "${MOCK_SETIP_DIR}/pf-rules.nft" 2>&1)"; then
                    pass "真实 unshare -n nft -f 加载 pf-rules.nft 通过"
                else
                    fail "真实 unshare -n nft -f 加载 pf-rules.nft 失败 (${err_out})"
                fi
            else
                pass "跳过 unshare -n nft -f 实态加载 (${err_out%%$'\n'*})"
            fi
        fi
    fi

    if [ "${SETIP_REAL_NGINX_CHECK:-0}" = "1" ] && [ -n "$real_nginx" ]; then
        REAL_NGX_DIR="${TEST_ROOT}/real_nginx_test"
        mkdir -p "$REAL_NGX_DIR"
        cat > "${REAL_NGX_DIR}/nginx.conf" <<EOF
worker_processes 1;
pid ${REAL_NGX_DIR}/nginx.pid;
error_log ${REAL_NGX_DIR}/error.log;
events { worker_connections 64; }
http {
    access_log ${REAL_NGX_DIR}/access.log;
    client_body_temp_path ${REAL_NGX_DIR}/body;
    proxy_temp_path ${REAL_NGX_DIR}/proxy;
    fastcgi_temp_path ${REAL_NGX_DIR}/fastcgi;
    uwsgi_temp_path ${REAL_NGX_DIR}/uwsgi;
    scgi_temp_path ${REAL_NGX_DIR}/scgi;
    server {
        listen 18080;
        include ${MOCK_NPM_DATA}/geoip/gx.conf;
        location / { return 200 "ok"; }
    }
}
EOF
        if err_out="$("${real_prefix[@]+"${real_prefix[@]}"}" "$real_nginx" -t -c "${REAL_NGX_DIR}/nginx.conf" -p "$REAL_NGX_DIR" 2>&1)"; then
            pass "真实 nginx -t 校验 gx.conf 通过"
        else
            fail "真实 nginx -t 校验失败 (${err_out})"
        fi
        "${real_prefix[@]+"${real_prefix[@]}"}" rm -rf -- "$REAL_NGX_DIR"
    fi
fi

# -------------------- 10f. v2.5.0 上限变量防崩、BOM 首行清理、原子缓存切换与 JSON 契约测试 --------------------
printf '\n=== 10f. v2.5.0 安全加固与原子缓存回归测试 ===\n'

# 1) 非法数字上限环境变量（abc）不得引发算术报错崩溃
write_conf "no" "yes" "no" "" '    "gx|55822"' ''
set +e
SETIP_MAX_IPLIST_BYTES="abc" SETIP_MAX_IPLIST_LINES="xyz" "$SETIP_SH" apply --refresh </dev/null >/dev/null 2>&1
bad_env_rc=$?
set -e
assert_eq "0" "$bad_env_rc" "SETIP_MAX_IPLIST_BYTES/LINES 非数字时自动回退默认安全上限不崩溃"

# 2) 缓存目录已整集原子切换为符号链接快照
if [ -L "${MOCK_SETIP_DIR}/cache" ] && [ -d "${MOCK_SETIP_DIR}/cache" ]; then
    pass "IP 缓存目录采用整集原子符号链接切换"
else
    fail "IP 缓存目录应为指向版本快照目录的符号链接"
fi

# 3) UTF-8 BOM 开头首行 include 清理 + total_include_edits 字段校验
write_conf "yes" "no" "no" "" '    "gx|gx_bom"' ''
"$SETIP_SH" apply --npm </dev/null >/dev/null
mkdir -p "${MOCK_NPM_DATA}/nginx/proxy_host"
python3 - "${MOCK_NPM_DATA}/nginx/proxy_host/88.conf" <<'PY'
import sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(b"\xef\xbb\xbfinclude /data/geoip/gx_bom.conf;\nserver {\n    listen 80;\n}\n")
PY
bom_json="$(SETIP_NPM_PROXY_HOST_DIR="${MOCK_NPM_DATA}/nginx/proxy_host" "$SETIP_SH" npm del gx_bom --clean-includes --apply --json </dev/null 2>/dev/null)"
assert_contains "$bom_json" '"ok": true' "删除 gx_bom 并清理 BOM 首行 include 返回 ok: true"
assert_contains "$bom_json" '"includes_cleaned": 1' "BOM 首行 include 已被准确计入清理计数"
assert_contains "$bom_json" '"total_include_edits": 1' "NPM JSON 输出包含 total_include_edits 明确编辑总数"
bom_after="$(< "${MOCK_NPM_DATA}/nginx/proxy_host/88.conf")"
assert_not_contains "$bom_after" "gx_bom.conf" "BOM 开头首行 include /data/geoip/gx_bom.conf; 已被彻底移除"
assert_contains "$bom_after" "listen 80;" "BOM 文件清理后保留正常站点配置"
rm -f "${MOCK_NPM_DATA}/nginx/proxy_host/88.conf"

# 4) 错误 JSON 包含 changed: false
set +e
err_json_out="$("$SETIP_SH" fw add bad_region 55822 --json </dev/null 2>/dev/null)"
err_json_rc=$?
set -e
if [ "$err_json_rc" -ne 0 ]; then
    pass "非法地区 fw add 返回非零"
else
    fail "非法地区 fw add 应返回非零"
fi
assert_contains "$err_json_out" '"changed": false' "错误 JSON 包含 changed: false"

# 5) 默认严格验签模式 (SETIP_ALLOW_UNSIGNED_DATA=0) 拒绝无签名镜像，--allow-unsigned 显式放行
set +e
SETIP_ALLOW_UNSIGNED_DATA=0 SETIP_REQUIRE_DATA_SIG=1 "$SETIP_SH" apply --refresh </dev/null >/dev/null 2>&1
unsigned_rc=$?
set -e
if [ "$unsigned_rc" -ne 0 ]; then
    pass "默认严格验签模式拒绝无 manifest.json.sig 的未签名镜像"
else
    fail "默认严格验签模式不应放行无签名的镜像"
fi
if SETIP_ALLOW_UNSIGNED_DATA=0 "$SETIP_SH" apply --refresh --allow-unsigned </dev/null >/dev/null 2>&1; then
    pass "显式传递 --allow-unsigned 时允许从无签名镜像更新"
else
    fail "显式传递 --allow-unsigned 应允许更新"
fi

# -------------------- 11. 完全卸载与非交互保护测试 --------------------
printf '\n=== 11. 非交互卸载保护与完全卸载（含双引号路径 crontab 清理）测试 ===\n'
write_conf "yes" "yes" "yes" "" '    "gx|55822"' '    "8096|emby.example.com|8096|tcp|emby"'
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
cp "$SETIP_SH" "$MOCK_SETIP_BIN"
chmod +x "$MOCK_SETIP_BIN"

assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "卸载前 table inet setip_geoip 已就绪"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "卸载前 table ip setip_forward 已就绪"
assert_contains "$(< "${MOCK_STATE}/iptables_docker_user.txt")" "setip-forward" "卸载前 DOCKER-USER setip-forward 规则已就绪"

# 额外注入无注释标记的双引号路径 setip crontab 与一条无关用户任务，验证彻底清理且不误伤其他任务
{
    printf '15 3 * * 1 "%s" update >> "%s/update.log" 2>&1\n' "$MOCK_SETIP_BIN" "$MOCK_SETIP_DIR"
    printf '*/5 * * * * "%s" pf-refresh >/dev/null 2>&1\n' "$MOCK_SETIP_BIN"
    printf '0 1 * * * /usr/local/bin/unrelated-backup-job\n'
} >> "${MOCK_STATE}/crontab.txt"

# 回归测试：非交互模式未传 --yes 执行 uninstall 应拒绝且不删除任何内容
if "$SETIP_SH" uninstall </dev/null >/dev/null 2>&1; then
    fail "非交互模式未传 --yes 执行 uninstall 应返回非零"
else
    pass "非交互模式未传 --yes 执行 uninstall 已安全中止"
fi
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "非交互 uninstall 中止后未删除 table inet setip_geoip"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "非交互 uninstall 中止后未删除 table ip setip_forward"
assert_file_exists "${MOCK_SETIP_DIR}/geoip.conf" "非交互 uninstall 中止后未删除 geoip.conf"
assert_contains "$(< "${MOCK_STATE}/iptables_docker_user.txt")" "setip-forward" "非交互 uninstall 中止后未删除 DOCKER-USER 规则"

# 额外测试：geoip.conf 含未绑定变量与语法损坏，且当前工作目录位于 $MOCK_SETIP_DIR 内时，uninstall --yes 仍能彻底卸载且无 getcwd 报错
printf '\nNPM_OUT_DIR="%s/geoip"\nBROKEN_UNBOUND=$UNDEFINED_VAR_IN_BROKEN_CONF\nif [ unclosed_syntax\n' "$MOCK_NPM_DATA" >> "${MOCK_SETIP_DIR}/geoip.conf"
uninst_cwd_out="$(cd "$MOCK_SETIP_DIR" && "$SETIP_SH" uninstall --yes </dev/null 2>&1)"
assert_not_contains "$uninst_cwd_out" "getcwd" "在配置目录内执行损坏配置 uninstall --yes 无 getcwd 报错"
assert_contains "$uninst_cwd_out" "setip 已完全卸载" "损坏配置下 uninstall --yes 仍顺利完成完全卸载"
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "卸载后删除 table inet setip_geoip"
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "卸载后删除 table ip setip_forward"
ipt_after_uninst=""
if [ -f "${MOCK_STATE}/iptables_docker_user.txt" ]; then
    ipt_after_uninst="$(< "${MOCK_STATE}/iptables_docker_user.txt")"
fi
assert_not_contains "$ipt_after_uninst" "setip-forward" "卸载后清理 DOCKER-USER setip-forward 规则"
assert_file_not_exists "${MOCK_SYSTEMD_DIR}/setip-geoip.service" "卸载后删除 systemd 服务"
assert_file_not_exists "$MOCK_SETIP_DIR" "卸载后删除配置目录"
assert_file_not_exists "$MOCK_SETIP_BIN" "卸载后删除命令文件"
if [ -f "${MOCK_STATE}/crontab.txt" ] && grep -qE 'setip-geoip-auto-update|setip-pf-dns-refresh' "${MOCK_STATE}/crontab.txt"; then
    fail "卸载后应移除全部带注释标记的 setip crontab 任务"
elif [ -f "${MOCK_STATE}/crontab.txt" ] && grep -qF -- "$MOCK_SETIP_BIN" "${MOCK_STATE}/crontab.txt"; then
    fail "卸载后应彻底移除带双引号路径的 setip crontab 任务"
else
    pass "卸载后已彻底移除 GeoIP、PF 及双引号路径 crontab 任务"
fi
if [ -f "${MOCK_STATE}/crontab.txt" ] && grep -qF -- "unrelated-backup-job" "${MOCK_STATE}/crontab.txt"; then
    pass "卸载未误删用户其他无关 crontab 任务"
else
    fail "卸载不应误删用户其他无关 crontab 任务"
fi

printf '\n=========================================\n'
printf '测试完成: %d 通过, %d 失败\n' "$PASS_COUNT" "$FAIL_COUNT"
printf '=========================================\n'

[ "$FAIL_COUNT" -eq 0 ]
