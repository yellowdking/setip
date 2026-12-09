#!/usr/bin/env bash
# shellcheck disable=SC2034  # 本文件通过 source setip.sh 后调用其函数，变量由被 source 的代码消费
# setip 回归测试：覆盖 fail-open 回滚、未确认标记、镜像探活、备注名与参数解析
# 用法: bash tests/test_regressions.sh
# 说明: 本套件不联网、不需要 nft/nginx，只加载函数并用 stub 替换外部依赖

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SETIP_SH="${REPO_ROOT}/setip.sh"
if [ ! -f "$SETIP_SH" ]; then
    echo "缺少构建产物: ${SETIP_SH}" >&2
    exit 1
fi

PASS_CNT=0
FAIL_CNT=0
pass() { PASS_CNT=$((PASS_CNT + 1)); printf '[PASS] %s\n' "$1"; }
fail() { FAIL_CNT=$((FAIL_CNT + 1)); printf '[FAIL] %s\n' "$1" >&2; }
assert_eq() { [ "$2" = "$3" ] && pass "$1" || fail "$1 (want=[$3] got=[$2])"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/setip-regress.XXXXXX")" || exit 1
trap 'rm -rf -- "$WORK"' EXIT

SETIP_LIB_ONLY=1
# shellcheck disable=SC2034
# shellcheck source=/dev/null
. "$SETIP_SH"
set +e

# ==================== 1. 失败回滚不得删除仍在生效的表 ====================
_rollback_calls=""
_nft_table_exists() { return 0; }
_run_no_lock_fd() { _rollback_calls="${_rollback_calls}$*"; }

_rollback_calls=""
_rollback_nft_before_watchdog 0 /nonexistent 1
if printf '%s' "${_rollback_calls}" | grep -q 'delete'; then
    fail "回滚: 表原本存在时不应删除内核表"
else
    pass "回滚: 表原本存在时保留内核表（fail-open 已修复）"
fi

_rollback_calls=""
_rollback_nft_before_watchdog 0 /nonexistent 0
if printf '%s' "${_rollback_calls}" | grep -q 'delete table'; then
    pass "回滚: 表原本不存在时允许清理残留表"
else
    fail "回滚: 表原本不存在时应清理残留表"
fi

# ==================== 2. 清表失败不得删除离线规则文件 ====================
_rules_file="${WORK}/fw-rules.nft"
printf 'table inet setip_geoip {}\n' > "$_rules_file"
RULES_NFT="$_rules_file"
_nft_query_table_state() { return 0; }
_run_no_lock_fd() { return 1; }   # 模拟 nft delete 失败
clear_firewall_table >/dev/null 2>&1
if [ -f "$_rules_file" ]; then
    pass "清表失败时保留离线规则文件"
else
    fail "清表失败却删除了离线规则文件（会引发 fail-open 回滚）"
fi
_run_no_lock_fd() { return 0; }   # 模拟删除成功
clear_firewall_table >/dev/null 2>&1
[ ! -f "$_rules_file" ] && pass "清表成功后清理离线规则文件" || fail "清表成功后应清理离线规则文件"

# ==================== 3. 未确认回滚标记的阻断语义 ====================
FW_UNCONFIRMED_FILE="${WORK}/.fw_unconfirmed"
printf 'deadbeef\n' > "$FW_UNCONFIRMED_FILE"
RULES=("80|gd")
SETIP_FORCE=0
_is_fw_blocked_by_unconfirmed && pass "非交互+标记存在 -> 阻断" || fail "非交互+标记存在应阻断"
# 模拟用户修改规则导致 hash 变化：标记仍须生效
RULES=("81|gd")
_is_fw_blocked_by_unconfirmed && pass "配置变更后标记仍阻断" || fail "配置变更后标记不应失效"
SETIP_FORCE=1
_is_fw_blocked_by_unconfirmed && fail "--force 应越过未确认阻断" || pass "--force 越过未确认阻断"
SETIP_FORCE=0
rm -f "$FW_UNCONFIRMED_FILE"
_is_fw_blocked_by_unconfirmed && fail "无标记时不应阻断" || pass "无标记时放行"

# ==================== 4. 镜像探活必须携带 manifest ====================
FIX="${WORK}/fix"
mkdir -p "$FIX"
i=0
while [ "$i" -lt 6 ]; do
    printf '45.0.%d.0/24\n' "$i"
    i=$((i + 1))
done > "${FIX}/china.txt"
cp "${FIX}/china.txt" "${FIX}/cn.txt"
cp "${FIX}/china.txt" "${FIX}/450000.txt"
cp "${FIX}/china.txt" "${FIX}/CN.txt"
printf '{"files":{}}\n' > "${FIX}/manifest.json"
printf 'c2ln\n' > "${FIX}/manifest.json.sig"

# stub: 除坏主源外都成功；按 URL 末尾文件名投放 fixture
_run_curl_no_lock() {
    local url="" out=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -o) out="$2"; shift 2 ;;
            http*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    [ -n "$out" ] || return 1
    case "$url" in
        *broken.invalid*) return 1 ;;
    esac
    local base="${url##*/}"
    [ -f "${FIX}/${base}" ] || return 1
    cp "${FIX}/${base}" "$out"
}
# stub: 严格模式语义——目录里没有 manifest 则判失败
_validate_ip_dataset_dir() {
    local d="$1"
    shift
    [ -f "${d}/manifest.json" ] || return 1
    [ -f "${d}/manifest.json.sig" ] || return 1
    return 0
}

PROBE_DIR="${WORK}/probe"
mkdir -p "$PROBE_DIR"
SETIP_ALLOW_UNSIGNED_DATA=0
SETIP_REQUIRE_DATA_SIG=1
SETIP_GH_MIRROR=""
SETIP_BASE_URL_MIRRORS="https://mirror.invalid/data"
RUNTIME_BASE_URL=""
_probe_out="$(_probe_base_url_mirror "https://broken.invalid/x" "$PROBE_DIR" 2>/dev/null)"
assert_eq "主源不可用时切换到带 manifest 的镜像" "$_probe_out" "https://mirror.invalid/data"

# ==================== 5. 备注名校验 ====================
for bad in 'x$(id)' 'a`id`' 'a|b' 'a;b' 'a"b' "a'b" 'a{b}' 'a&b'; do
    if _is_valid_pf_label "$bad"; then
        fail "备注名应拒绝: ${bad}"
    else
        pass "备注名拒绝: ${bad}"
    fi
done
for good in 'my-label' 'hk_01' 'a.b:c+d@e' '中文备注'; do
    if _is_valid_pf_label "$good"; then
        pass "备注名接受: ${good}"
    else
        fail "备注名应接受: ${good}"
    fi
done

# ==================== 6. 构建契约：generate 与 validate 使用同一行数上限 ====================
if grep -q 'SETIP_MAX_IPLIST_LINES="${SETIP_MAX_IPLIST_LINES:-25000}" \\' "$SETIP_SH"; then
    pass "generate 路径传入 SETIP_MAX_IPLIST_LINES"
else
    fail "generate 路径缺少 SETIP_MAX_IPLIST_LINES（validate/generate 上限将不一致）"
fi

echo
echo "回归测试: ${PASS_CNT} 通过, ${FAIL_CNT} 失败"
[ "$FAIL_CNT" -eq 0 ]
