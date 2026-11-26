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
    printf '[FAIL] %s\n' "$1" >&2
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
    if printf '%s' "$haystack" | grep -qF "$needle"; then
        pass "$msg"
    else
        fail "${msg} (missing '${needle}')"
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if printf '%s' "$haystack" | grep -qF "$needle"; then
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

# -------------------- 2. 省份与地区解析器测试 --------------------
printf '\n=== 2. 省份与地区解析器测试 ===\n'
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

for idx, c in enumerate(codes, start=1):
    if c == "450000":
        continue
    lines = [f"{40 + idx}.{j * 2}.0.0/24" for j in range(10)]
    (d / f"{c}.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")

(d / "china.txt").write_text("\n".join(f"110.{j * 2}.0.0/24" for j in range(12)) + "\n", encoding="utf-8")
(d / "cn.txt").write_text("\n".join(f"111.{j * 2}.0.0/24" for j in range(14)) + "\n", encoding="utf-8")
PY

cat > "${MOCK_BIN}/curl" <<EOF
#!/bin/bash
set -Eeuo pipefail
FIXTURE_DIR="${FIXTURE_DIR}"
args=("\$@")
i=0
while [ "\$i" -lt "\${#args[@]}" ]; do
    a="\${args[\$i]}"
    if [ "\$a" = "-o" ]; then
        out="\${args[\$((i + 1))]}"
        base="\$(basename "\$out")"
        if [ -f "\${FIXTURE_DIR}/\${base}" ]; then
            cp "\${FIXTURE_DIR}/\${base}" "\$out"
        else
            exit 22
        fi
        i=\$((i + 2))
    else
        i=\$((i + 1))
    fi
done
EOF

cat > "${MOCK_BIN}/nft" <<EOF
#!/bin/bash
set -Eeuo pipefail
TBL_DIR="${MOCK_STATE}/nft_tables"
APPLY_LOG="${MOCK_STATE}/nft_apply.log"
mkdir -p "\$TBL_DIR"
if [ "\${1:-}" = "-c" ] && [ "\${2:-}" = "-f" ]; then
    f="\${3:-}"
    grep -qE '^table (inet|ip) ' "\$f"
    grep -q 'chain prerouting' "\$f"
    exit 0
elif [ "\${1:-}" = "-f" ]; then
    f="\${2:-}"
    read -r fam tbl < <(awk '/^table (inet|ip) /{gsub(/\{.*/, "", \$3); print \$2, \$3; exit}' "\$f")
    if [ -z "\${fam:-}" ] || [ -z "\${tbl:-}" ]; then
        exit 1
    fi
    cp "\$f" "\${TBL_DIR}/\${fam}_\${tbl}"
    printf '%s_%s\n' "\$fam" "\$tbl" >> "\$APPLY_LOG"
    exit 0
elif [ "\${1:-}" = "list" ] && [ "\${2:-}" = "table" ]; then
    fam="\${3:-}"
    tbl="\${4:-}"
    if [ -f "\${TBL_DIR}/\${fam}_\${tbl}" ]; then
        cat "\${TBL_DIR}/\${fam}_\${tbl}"
        exit 0
    fi
    exit 1
elif [ "\${1:-}" = "delete" ] && [ "\${2:-}" = "table" ]; then
    fam="\${3:-}"
    tbl="\${4:-}"
    if [ -f "\${TBL_DIR}/\${fam}_\${tbl}" ]; then
        rm -f "\${TBL_DIR}/\${fam}_\${tbl}"
        exit 0
    fi
    exit 1
elif [ "\${1:-}" = "list" ] && [ "\${2:-}" = "tables" ]; then
    shopt -s nullglob
    for p in "\$TBL_DIR"/*; do
        b="\$(basename "\$p")"
        printf 'table %s %s\n' "\${b%%_*}" "\${b#*_}"
    done
    exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/docker" <<EOF
#!/bin/bash
set -Eeuo pipefail
MOCK_NPM_DATA="${MOCK_NPM_DATA}"
MOCK_STATE="${MOCK_STATE}"
if [ "\${1:-}" = "ps" ]; then
    printf 'npm|jc21/nginx-proxy-manager:latest|Up 3 days\n'
    exit 0
elif [ "\${1:-}" = "inspect" ]; then
    if [[ "\$*" == *".State.Running"* ]]; then
        printf 'true\n'
        exit 0
    elif [[ "\$*" == *".Mounts"* ]]; then
        printf '%s\n' "\$MOCK_NPM_DATA"
        exit 0
    fi
elif [ "\${1:-}" = "exec" ]; then
    shift 2
    if [ "\${1:-}" = "nginx" ] && [ "\${2:-}" = "-t" ]; then
        if [ -f "\${MOCK_STATE}/nginx_fail" ]; then
            printf 'nginx: configuration file test failed\n' >&2
            exit 1
        fi
        printf 'nginx: configuration file test is successful\n'
        exit 0
    elif [ "\${1:-}" = "nginx" ] && [ "\${2:-}" = "-s" ] && [ "\${3:-}" = "reload" ]; then
        printf 'reloaded\n' >> "\${MOCK_STATE}/nginx_reloaded"
        exit 0
    fi
fi
exit 0
EOF

cat > "${MOCK_BIN}/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "${MOCK_STATE}/systemctl.log"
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

chmod +x "${MOCK_BIN}/curl" "${MOCK_BIN}/nft" "${MOCK_BIN}/docker" \
    "${MOCK_BIN}/systemctl" "${MOCK_BIN}/crontab" "${MOCK_BIN}/ss"

export PATH="${MOCK_BIN}:${PATH}"
export SETIP_DIR="$MOCK_SETIP_DIR"
export SETIP_BIN_PATH="$MOCK_SETIP_BIN"
export SETIP_SYSTEMD_DIR="$MOCK_SYSTEMD_DIR"
export SETIP_SYSCTL_DIR="$MOCK_SYSCTL_DIR"
export SETIP_LEGACY_ROOT_DIR="$MOCK_LEGACY_ROOT"
export SETIP_NO_ROOT_CHECK=1
export SETIP_SKIP_DEPS=1
export SETIP_SKIP_SYSCTL=1
export SETIP_BASE_URL="https://mock.local/iplist/data"
export NO_COLOR=1
unset SSH_CONNECTION SSH_CLIENT

# -------------------- 4. NPM 自动检测测试 --------------------
printf '\n=== 3. NPM 自动检测测试 ===\n'
det_out="$("$SETIP_SH" detect-npm)"
assert_contains "$det_out" "docker" "detect-npm 识别 Docker 运行方式"
assert_contains "$det_out" "npm" "detect-npm 识别容器名 npm"
assert_contains "$det_out" "${MOCK_NPM_DATA}/geoip" "detect-npm 解析宿主机 /data 挂载路径"

# -------------------- 5. GeoIP 防火墙 + 端口转发 + NPM 生成与 pf-refresh 测试 --------------------
printf '\n=== 4. GeoIP 防火墙、端口转发加速、pf-refresh 与 NPM 生成测试 ===\n'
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
EXTRA_ALLOW="1.2.3.4 203.0.113.0/24"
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
    "8096|emby.example.com|8096|tcp|emby"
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

# 验证 GeoIP nftables 内容与规则顺序（零误伤未配置端口 + 防断连）
nft_content="$(cat "${MOCK_SETIP_DIR}/fw-rules.nft")"
assert_contains "$nft_content" "table inet setip_geoip" "GeoIP nft 表名正确"
assert_contains "$nft_content" "policy accept;" "GeoIP chain 使用 policy accept 不干扰未配置端口"
assert_contains "$nft_content" "ct state established,related accept" "GeoIP 首条放行 established,related"
assert_contains "$nft_content" 'iifname "lo" accept' "GeoIP 放行 loopback"
assert_contains "$nft_content" "116.10.0.0/22" "广西 4 个相邻 /24 网段折叠为 116.10.0.0/22"
assert_contains "$nft_content" "set extra" "EXTRA_ALLOW 生成 set extra"
assert_contains "$nft_content" "ip saddr @extra accept" "GeoIP chain 引用 @extra"
assert_contains "$nft_content" "tcp dport 55822 ip saddr != @fw_1 drop" "TCP 55822 规则正确"
assert_contains "$nft_content" "udp dport 55822 ip saddr != @fw_1 drop" "UDP 55822 规则正确"
assert_contains "$nft_content" "meta nfproto ipv6 tcp dport 55822 drop" "IPv6 TCP 55822 拦截规则正确"
assert_contains "$nft_content" "meta nfproto ipv6 udp dport 55822 drop" "IPv6 UDP 55822 拦截规则正确"
assert_not_contains "$nft_content" "dport 80" "未配置端口 80 未被拦截"
assert_not_contains "$nft_content" "dport 443" "未配置端口 443 未被拦截"

line_ct="$(grep -nF 'ct state established,related accept' "${MOCK_SETIP_DIR}/fw-rules.nft" | head -n1 | cut -d: -f1)"
line_lo="$(grep -nF 'iifname "lo" accept' "${MOCK_SETIP_DIR}/fw-rules.nft" | head -n1 | cut -d: -f1)"
line_drop="$(grep -nF 'drop' "${MOCK_SETIP_DIR}/fw-rules.nft" | head -n1 | cut -d: -f1)"
if [ -n "$line_ct" ] && [ -n "$line_lo" ] && [ -n "$line_drop" ] && [ "$line_ct" -lt "$line_lo" ] && [ "$line_lo" -lt "$line_drop" ]; then
    pass "GeoIP 规则顺序正确: established,related -> lo -> drop"
else
    fail "GeoIP 规则顺序异常 (ct=${line_ct}, lo=${line_lo}, drop=${line_drop})"
fi

# 验证 Port Forwarding nftables 内容
pf_content="$(cat "${MOCK_SETIP_DIR}/pf-rules.nft")"
assert_contains "$pf_content" "table ip setip_forward" "端口转发 nft 表名正确"
assert_contains "$pf_content" "priority -110" "端口转发 prerouting 优先级为 -110"
assert_contains "$pf_content" "priority 110" "端口转发 postrouting 优先级为 110"
assert_contains "$pf_content" "priority -10" "端口转发 forward 优先级为 -10"
assert_contains "$pf_content" "tcp dport 8096 dnat to 203.0.113.50:8096" "Emby TCP 8096 DNAT 规则正确"
assert_contains "$pf_content" "ip daddr 203.0.113.50 tcp dport 8096 masquerade" "Emby 定向 masquerade 规则正确"
assert_contains "$pf_content" "ct state established,related accept" "端口转发 forward 链放行 established,related"
assert_contains "$pf_content" "ip daddr 203.0.113.50 tcp dport 8096 accept" "Emby forward 链定向 accept 规则正确"
assert_contains "$pf_content" "tcp dport 9000 dnat to 198.51.100.10:9000" "both 协议 TCP DNAT 规则正确"
assert_contains "$pf_content" "udp dport 9000 dnat to 198.51.100.10:9000" "both 协议 UDP DNAT 规则正确"
assert_contains "$pf_content" "ip daddr 198.51.100.10 tcp dport 9000 masquerade" "both 协议 TCP masquerade 规则正确"
assert_contains "$pf_content" "ip daddr 198.51.100.10 udp dport 9000 masquerade" "both 协议 UDP masquerade 规则正确"
assert_contains "$pf_content" "ip daddr 198.51.100.10 tcp dport 9000 accept" "both 协议 TCP forward accept 规则正确"
assert_contains "$pf_content" "ip daddr 198.51.100.10 udp dport 9000 accept" "both 协议 UDP forward accept 规则正确"

# 验证 crontab 同时包含自动更新与域名转发刷新
assert_file_exists "${MOCK_STATE}/crontab.txt" "crontab 已写入"
cron_content="$(cat "${MOCK_STATE}/crontab.txt")"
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
pf_updated="$(cat "${MOCK_STATE}/nft_tables/ip_setip_forward")"
assert_contains "$pf_updated" "tcp dport 8096 dnat to 203.0.113.99:8096" "pf-refresh 已将 DNAT 目标更新为 203.0.113.99"
assert_contains "$pf_updated" "ip daddr 203.0.113.99 tcp dport 8096 masquerade" "pf-refresh 已将 masquerade 更新为 203.0.113.99"
assert_contains "$pf_updated" "ip daddr 203.0.113.99 tcp dport 8096 accept" "pf-refresh 已将 forward accept 更新为 203.0.113.99"

# -------------------- 6. NPM 规则文件与回滚测试 --------------------
printf '\n=== 5. NPM .conf 生成、残留保护与 nginx -t 失败回滚测试 ===\n'
for f in china.conf cn.conf gx.conf hb.conf gd.conf bj.conf mo.conf gx_hb_gd.conf; do
    assert_file_exists "${MOCK_NPM_DATA}/geoip/${f}" "NPM 规则文件 ${f} 已生成"
done
gx_conf="$(cat "${MOCK_NPM_DATA}/geoip/gx.conf")"
assert_contains "$gx_conf" "allow 1.2.3.4/32;" "gx.conf 包含 EXTRA_ALLOW"
assert_contains "$gx_conf" "allow 116.10.0.0/22;" "gx.conf 包含折叠后的广西网段"
assert_contains "$gx_conf" "deny all;" "gx.conf 以 deny all; 结尾"

combo_conf="$(cat "${MOCK_NPM_DATA}/geoip/gx_hb_gd.conf")"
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
gx_after_rb="$(cat "${MOCK_NPM_DATA}/geoip/gx.conf")"
assert_contains "$gx_after_rb" "SENTINEL_BEFORE_ROLLBACK" "nginx -t 失败后 gx.conf 已自动回滚"

# -------------------- 7. 安全护栏测试 --------------------
printf '\n=== 6. 安全校验护栏测试（IPv6 白名单 / 重复端口 / SSH 防锁死） ===\n'

# EXTRA_ALLOW 拒绝 IPv6
sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW="2001:db8::1"/' "${MOCK_SETIP_DIR}/geoip.conf"
if SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.99"}' "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "EXTRA_ALLOW 包含 IPv6 应被拒绝"
else
    pass "EXTRA_ALLOW 拒绝 IPv6 生效"
fi
sed -i 's/^EXTRA_ALLOW=.*/EXTRA_ALLOW="1.2.3.4"/' "${MOCK_SETIP_DIR}/geoip.conf"

# 重复端口拒绝
cat > "${MOCK_SETIP_DIR}/geoip.conf" <<EOF
PROXY=""
BASE_URL="https://mock.local/iplist/data"
ENABLE_NPM="no"
NPM_RUNTIME="docker"
NPM_CONTAINER="npm"
NPM_OUT_DIR="${MOCK_NPM_DATA}/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="no"
ENABLE_FW="yes"
LOCAL_ALLOW="yes"
IPV6_MODE="drop"
EXTRA_ALLOW=""
ENABLE_SSH_ROLLBACK="yes"
SSH_ROLLBACK_TIMEOUT="60"
ENABLE_PF="no"
PF_DNS_CRON="yes"
ENABLE_CRON="yes"
CRON_SCHEDULE="30 4 * * 2"
RULES=(
    "gx|55822"
    "gd|55822 8080"
)
PF_RULES=()
EOF
if "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "重复端口配置应被拒绝"
else
    pass "重复端口冲突已拒绝"
fi

# SSH 防锁死拦截
cat > "${MOCK_SETIP_DIR}/geoip.conf" <<EOF
PROXY=""
BASE_URL="https://mock.local/iplist/data"
ENABLE_NPM="no"
NPM_RUNTIME="docker"
NPM_CONTAINER="npm"
NPM_OUT_DIR="${MOCK_NPM_DATA}/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="no"
ENABLE_FW="yes"
LOCAL_ALLOW="yes"
IPV6_MODE="drop"
EXTRA_ALLOW=""
ENABLE_SSH_ROLLBACK="yes"
SSH_ROLLBACK_TIMEOUT="60"
ENABLE_PF="yes"
PF_DNS_CRON="yes"
ENABLE_CRON="yes"
CRON_SCHEDULE="30 4 * * 2"
RULES=(
    "gx|55822"
)
PF_RULES=(
    "8096|emby.example.com|8096|tcp|emby"
)
EOF
if SSH_CONNECTION="8.8.8.8 54321 1.1.1.1 55822" SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null 2>&1; then
    fail "非白名单 SSH 客户端访问受限端口应触发防锁死中止"
else
    pass "SSH 防锁死在非交互模式下成功拦截"
fi

# -------------------- 8. 及时清理与旧版残留清理测试 --------------------
printf '\n=== 7. 关闭/清空规则及时删除 nft 表与旧版残留清理测试 ===\n'

# 先同时开启 FW 与 PF，确认两张表存在
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "应用后 table inet setip_geoip 存在"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "应用后 table ip setip_forward 存在"

# 关闭 ENABLE_FW -> 删除 inet setip_geoip，不影响 ip setip_forward
sed -i 's/^ENABLE_FW=.*/ENABLE_FW="no"/' "${MOCK_SETIP_DIR}/geoip.conf"
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "ENABLE_FW=no 时立即删除 table inet setip_geoip"
assert_file_not_exists "${MOCK_SETIP_DIR}/fw-rules.nft" "ENABLE_FW=no 时立即移除 fw-rules.nft"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "仅关闭 FW 时 table ip setip_forward 仍保持生效"

# 关闭 ENABLE_PF -> 删除 ip setip_forward
sed -i 's/^ENABLE_PF=.*/ENABLE_PF="no"/' "${MOCK_SETIP_DIR}/geoip.conf"
"$SETIP_SH" apply </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "ENABLE_PF=no 时立即删除 table ip setip_forward"
assert_file_not_exists "${MOCK_SETIP_DIR}/pf-rules.nft" "ENABLE_PF=no 时立即移除 pf-rules.nft"

# 重新开启并应用，再将 RULES=() 和 PF_RULES=() 清空
sed -i 's/^ENABLE_FW=.*/ENABLE_FW="yes"/' "${MOCK_SETIP_DIR}/geoip.conf"
sed -i 's/^ENABLE_PF=.*/ENABLE_PF="yes"/' "${MOCK_SETIP_DIR}/geoip.conf"
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "重新开启后 table inet setip_geoip 存在"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "重新开启后 table ip setip_forward 存在"

cat > "${MOCK_SETIP_DIR}/geoip.conf" <<EOF
PROXY=""
BASE_URL="https://mock.local/iplist/data"
ENABLE_NPM="no"
NPM_RUNTIME="docker"
NPM_CONTAINER="npm"
NPM_OUT_DIR="${MOCK_NPM_DATA}/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="no"
ENABLE_FW="yes"
LOCAL_ALLOW="yes"
IPV6_MODE="drop"
EXTRA_ALLOW=""
ENABLE_SSH_ROLLBACK="yes"
SSH_ROLLBACK_TIMEOUT="60"
ENABLE_PF="yes"
PF_DNS_CRON="yes"
ENABLE_CRON="yes"
CRON_SCHEDULE="30 4 * * 2"
RULES=()
PF_RULES=()
EOF
"$SETIP_SH" apply </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "空 RULES=() 时立即删除 table inet setip_geoip"
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "空 PF_RULES=() 时立即删除 table ip setip_forward"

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

# -------------------- 9. 交互式菜单冒烟测试 --------------------
printf '\n=== 8. 交互式菜单冒烟测试 ===\n'
rm -f "${MOCK_SETIP_DIR}/geoip.conf"
menu_input="$(printf '%s\n' \
    1 1 55822 '广西' \
    1 443 china n \
    0 \
    2 1 8096 'emby.example.com' 8096 1 emby y gx \
    0 \
    3 4 '20,17,19' '' \
    0 \
    4 \
    0)"
menu_out="$(printf '%s\n' "$menu_input" | "$SETIP_SH" 2>&1)"
conf_after_menu="$(cat "${MOCK_SETIP_DIR}/geoip.conf")"

assert_contains "$conf_after_menu" '"gx|55822"' "菜单 1->1 成功写入防火墙规则 gx|55822"
if printf '%s' "$conf_after_menu" | grep -qF '|443"'; then
    fail "NPM 护栏取消确认后不应保存 443 防火墙规则"
else
    pass "NPM 护栏取消确认后未写入 443 防火墙规则"
fi
assert_contains "$conf_after_menu" '"8096|emby.example.com|8096|tcp|emby"' "菜单 2->1 成功写入 Emby 端口转发规则"
assert_contains "$conf_after_menu" '"gx|8096"' "菜单 2->1 联动写入转发端口 8096 的 GeoIP 规则"
assert_contains "$conf_after_menu" '"gx,hb,gd|gx_hb_gd"' "菜单 3->4 成功写入多省合并组 gx,hb,gd|gx_hb_gd"
assert_contains "$menu_out" "include /data/geoip/gx.conf;" "菜单 4 正确打印单省简码引用清单"
assert_contains "$menu_out" "include /data/geoip/gx_hb_gd.conf;" "菜单 4 正确打印自定义组引用清单"

# -------------------- 10. 完全卸载测试 --------------------
printf '\n=== 9. 完全卸载测试 ===\n'
SETIP_MOCK_DNS_MAP='{"emby.example.com":"203.0.113.50"}' "$SETIP_SH" apply </dev/null >/dev/null
cp "$SETIP_SH" "$MOCK_SETIP_BIN"
chmod +x "$MOCK_SETIP_BIN"

assert_file_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "卸载前 table inet setip_geoip 已就绪"
assert_file_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "卸载前 table ip setip_forward 已就绪"

"$SETIP_SH" uninstall --yes </dev/null >/dev/null
assert_file_not_exists "${MOCK_STATE}/nft_tables/inet_setip_geoip" "卸载后删除 table inet setip_geoip"
assert_file_not_exists "${MOCK_STATE}/nft_tables/ip_setip_forward" "卸载后删除 table ip setip_forward"
assert_file_not_exists "${MOCK_SYSTEMD_DIR}/setip-geoip.service" "卸载后删除 systemd 服务"
assert_file_not_exists "$MOCK_SETIP_DIR" "卸载后删除配置目录"
assert_file_not_exists "$MOCK_SETIP_BIN" "卸载后删除命令文件"
if [ -f "${MOCK_STATE}/crontab.txt" ] && grep -qE 'setip-geoip-auto-update|setip-pf-dns-refresh' "${MOCK_STATE}/crontab.txt"; then
    fail "卸载后应移除全部 setip crontab 任务"
else
    pass "卸载后已移除 GeoIP 与 PF 两条 crontab 任务"
fi

printf '\n=========================================\n'
printf '测试完成: %d 通过, %d 失败\n' "$PASS_COUNT" "$FAIL_COUNT"
printf '=========================================\n'

[ "$FAIL_COUNT" -eq 0 ]
