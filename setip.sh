#!/bin/bash
# =====================================================================
# setip - Linux GeoIP 地区访问限制与端口转发工具
# 项目地址: https://github.com/yellowdking/setip
# =====================================================================
set -Eeuo pipefail

if [ "${SETIP_PRESERVE_PATH:-0}" != "1" ]; then
    if [ "${SETIP_NO_ROOT_CHECK:-0}" = "1" ]; then
        export PATH="${PATH:+${PATH}:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    else
        export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:${PATH}}"
    fi
fi

SETIP_VERSION="2.5.7"
SETIP_REPO="${SETIP_REPO:-yellowdking/setip}"
_SETIP_CUSTOM_UPDATE_URL="${SETIP_UPDATE_URL:-}"
SETIP_UPDATE_URL="${SETIP_UPDATE_URL:-https://raw.githubusercontent.com/${SETIP_REPO}/main/setip.sh}"
SETIP_BASE_URL_MIRRORS="${SETIP_BASE_URL_MIRRORS:-}"
SETIP_GH_MIRROR="${SETIP_GH_MIRROR:-}"
SETIP_UPDATE_SHA256_URL="${SETIP_UPDATE_SHA256_URL:-}"
_SETIP_BUILTIN_DATA_PUBKEY="4f71fe53510731f4ff8efb9ab40c843b3fa25c1aea6d756f57f7e211f8d47863"
SETIP_NO_ROOT_CHECK="${SETIP_NO_ROOT_CHECK:-0}"
if [ "$SETIP_NO_ROOT_CHECK" = "1" ]; then
    SETIP_DATA_PUBKEY="${SETIP_DATA_PUBKEY:-$_SETIP_BUILTIN_DATA_PUBKEY}"
else
    # 生产模式下锁死仓库内置公钥，防止环境变量替换验签公钥
    SETIP_DATA_PUBKEY="$_SETIP_BUILTIN_DATA_PUBKEY"
    unset SETIP_MOCK_NATIVE_NGINX_RUNNING SETIP_MOCK_DNS_MAP SETIP_MOCK_TCP_PROBE SETIP_MOCK_SYSTEMD_TIMERS 2>/dev/null || true
fi
SETIP_ALLOW_UNSIGNED_DATA="${SETIP_ALLOW_UNSIGNED_DATA:-0}"
if [ "$SETIP_ALLOW_UNSIGNED_DATA" = "1" ]; then
    SETIP_REQUIRE_DATA_SIG="0"
else
    # 验签开关收敛为单一入口：只认 SETIP_ALLOW_UNSIGNED_DATA / --allow-unsigned。
    # 直接用 SETIP_REQUIRE_DATA_SIG=0 关闭验签不再生效，避免环境变量静默绕过签名校验。
    if [ "${SETIP_REQUIRE_DATA_SIG:-1}" = "0" ]; then
        printf '%s[WARN]%s 环境变量 SETIP_REQUIRE_DATA_SIG=0 已被忽略：关闭验签请显式使用 --allow-unsigned 或 SETIP_ALLOW_UNSIGNED_DATA=1\n' \
            "${C_YELLOW:-}" "${C_RESET:-}" >&2
    fi
    SETIP_REQUIRE_DATA_SIG="1"
fi
SETIP_MAX_IPLIST_BYTES="${SETIP_MAX_IPLIST_BYTES:-1048576}"
[[ "$SETIP_MAX_IPLIST_BYTES" =~ ^[1-9][0-9]*$ ]] || SETIP_MAX_IPLIST_BYTES="1048576"
SETIP_MAX_IPLIST_LINES="${SETIP_MAX_IPLIST_LINES:-25000}"
[[ "$SETIP_MAX_IPLIST_LINES" =~ ^[1-9][0-9]*$ ]] || SETIP_MAX_IPLIST_LINES="25000"

# 可通过环境变量覆盖，便于无 root 隔离测试
SETIP_DIR="${SETIP_DIR:-/opt/geoip}"
SETIP_BIN_PATH="${SETIP_BIN_PATH:-/usr/local/bin/setip}"
SETIP_SYSTEMD_DIR="${SETIP_SYSTEMD_DIR:-/etc/systemd/system}"
SETIP_SYSCTL_DIR="${SETIP_SYSCTL_DIR:-/etc/sysctl.d}"
SETIP_LEGACY_ROOT_DIR="${SETIP_LEGACY_ROOT_DIR:-/root/geoip}"
SETIP_SKIP_DEPS="${SETIP_SKIP_DEPS:-0}"
SETIP_SKIP_CRON="${SETIP_SKIP_CRON:-0}"
SETIP_SKIP_SYSTEMD="${SETIP_SKIP_SYSTEMD:-0}"
SETIP_SKIP_SYSCTL="${SETIP_SKIP_SYSCTL:-0}"
SETIP_SKIP_IPTABLES="${SETIP_SKIP_IPTABLES:-0}"
SETIP_FORCE="${SETIP_FORCE:-0}"

CONF_FILE="${SETIP_DIR}/geoip.conf"
CACHE_DIR="${SETIP_DIR}/cache"
RULES_NFT="${SETIP_DIR}/fw-rules.nft"
PF_NFT="${SETIP_DIR}/pf-rules.nft"
PF_DNS_STATE="${SETIP_DIR}/pf-dns.json"
LOG_FILE="${SETIP_DIR}/update.log"
PF_LOG_FILE="${SETIP_DIR}/pf-dns.log"
APPLIED_STATE_FILE="${SETIP_DIR}/.applied_state"
FW_UNCONFIRMED_FILE="${SETIP_DIR}/.fw_unconfirmed"
FW_LAST_GOOD_FILE="${SETIP_DIR}/.fw_last_good.json"
PAUSE_FW_FILE="${SETIP_DIR}/.pause_fw"
PAUSE_PF_FILE="${SETIP_DIR}/.pause_pf"
PREV_BIN_FILE="${SETIP_DIR}/.setip.prev"
LOCK_FILE="${SETIP_DIR}/.setip.lock"
IP_CACHE_TTL="${SETIP_IP_CACHE_TTL:-604800}"

NFT_TABLE="setip_geoip"
PF_NFT_TABLE="setip_forward"
PF_CONNMARK="0x5e710000"
PF_CONNMARK_MASK="0xffff0000"
SYSTEMD_UNIT="setip-geoip.service"
SYSTEMD_UPDATE_SERVICE="setip-update.service"
SYSTEMD_UPDATE_TIMER="setip-update.timer"
SYSTEMD_PF_SERVICE="setip-pf-refresh.service"
SYSTEMD_PF_TIMER="setip-pf-refresh.timer"
SYSCTL_PF_FILE="${SETIP_SYSCTL_DIR}/99-zzz-setip-forward.conf"
LEGACY_SYSCTL_PF_FILE="${SETIP_SYSCTL_DIR}/99-setip-forward.conf"
CRON_TAG="# setip-geoip-auto-update"
PF_CRON_TAG="# setip-pf-dns-refresh"

# 运行时配置默认值（加载 geoip.conf 前初始化，避免 set -u 与 ShellCheck 告警）
PROXY=""
DEFAULT_IP_BASE_URL="https://raw.githubusercontent.com/${SETIP_REPO}/ip-data"
LEGACY_METOWOLF_BASE_URL="https://metowolf.github.io/iplist/data"
BASE_URL="$DEFAULT_IP_BASE_URL"
RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
ENABLE_NPM="no"
NPM_RUNTIME="auto"
NPM_CONTAINER="npm"
NPM_OUT_DIR="/opt/npm/data/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="yes"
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
CONFIG_DIRTY=0
SELF_UPDATE_CHANGED=0
SELF_UPDATE_NEW_VER=""
LAST_NOTICE=""
LAST_NOTICE_LEVEL=""
CACHED_SSH_PORTS=""
CACHED_LEGACY_CHECKED=0
CACHED_LEGACY_OUT=""
PROXY_HOST_DIR_FOUND=1

# 已生效模块状态缓存（由 read_applied_state 加载）
APPLIED_FW_HASH=""
APPLIED_PF_HASH=""
APPLIED_NPM_HASH=""
APPLIED_SSH_POLICY_HASH=""
APPLIED_FW_CACHE_HASH=""
APPLIED_NPM_CACHE_HASH=""
APPLIED_DATA_TS=""
APPLIED_AT=""
PENDING_DATA_TS=""

# NPM 检测结果变量
DETECTED_NPM_FOUND="no"
DETECTED_NPM_RUNTIME="none"
DETECTED_NPM_CONTAINER=""
DETECTED_NPM_DATA_DIR=""
DETECTED_NPM_OUT_DIR=""
DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
DETECTED_NPM_STATUS=""
DETECTED_NPM_MOUNT_TYPE=""

# 临时目录清理列表与异常退出锁回收
CLEANUP_DIRS=()
_SETIP_LOCK_DEPTH=0
_SETIP_LOCK_FD=""
cleanup_temp() {
    local d
    for d in ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}; do
        if [ -n "$d" ]; then
            rm -rf -- "$d" || true
        fi
    done
    CLEANUP_DIRS=()
    if [ "${_SETIP_LOCK_DEPTH:-0}" -gt 0 ]; then
        _SETIP_LOCK_DEPTH=0
        local lock_fd="${_SETIP_LOCK_FD:-9}"
        if [[ "$lock_fd" =~ ^[0-9]+$ ]]; then
            if command -v flock >/dev/null 2>&1; then
                flock -u "$lock_fd" 2>/dev/null || true
            fi
            if [ "$lock_fd" -eq 9 ]; then
                exec 9>&- 2>/dev/null || true
            else
                exec {lock_fd}>&- 2>/dev/null || true
            fi
        fi
        _SETIP_LOCK_FD=""
    fi
}
_cleanup_on_signal() {
    local sig="$1"
    local code="$2"
    trap - EXIT HUP INT TERM
    cleanup_temp
    kill -s "$sig" "$$" 2>/dev/null || exit "$code"
}
if [ "${SETIP_LIB_ONLY:-0}" != "1" ]; then
    trap 'cleanup_temp' EXIT
    trap '_cleanup_on_signal HUP 129' HUP
    trap '_cleanup_on_signal INT 130' INT
    trap '_cleanup_on_signal TERM 143' TERM
fi

# ==================== 终端颜色与日志 ====================
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
else
    C_RESET=""
    C_RED=""
    C_GREEN=""
    C_YELLOW=""
    C_BLUE=""
    C_CYAN=""
    C_BOLD=""
    C_DIM=""
fi

log_info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "${1:-}"; }
log_ok()   { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "${1:-}"; }
log_warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "${1:-}" >&2; }
log_err()  { printf '%s[ERR]%s %s\n' "$C_RED" "$C_RESET" "${1:-}" >&2; }

# ==================== 34 省 GB/T 2260 + ISO 3166-2:CN 映射表 ====================
PROVINCE_LIST=(
    "1|110000|北京|bj"
    "2|120000|天津|tj"
    "3|130000|河北|he"
    "4|140000|山西|sx"
    "5|150000|内蒙古|nm"
    "6|210000|辽宁|ln"
    "7|220000|吉林|jl"
    "8|230000|黑龙江|hl"
    "9|310000|上海|sh"
    "10|320000|江苏|js"
    "11|330000|浙江|zj"
    "12|340000|安徽|ah"
    "13|350000|福建|fj"
    "14|360000|江西|jx"
    "15|370000|山东|sd"
    "16|410000|河南|ha"
    "17|420000|湖北|hb"
    "18|430000|湖南|hn"
    "19|440000|广东|gd"
    "20|450000|广西|gx"
    "21|460000|海南|hi"
    "22|500000|重庆|cq"
    "23|510000|四川|sc"
    "24|520000|贵州|gz"
    "25|530000|云南|yn"
    "26|540000|西藏|xz"
    "27|610000|陕西|sn"
    "28|620000|甘肃|gs"
    "29|630000|青海|qh"
    "30|640000|宁夏|nx"
    "31|650000|新疆|xj"
    "32|710000|台湾|tw"
    "33|810000|香港|hk"
    "34|820000|澳门|mo"
)

declare -A PROV_NUM_TO_SHORT=()
declare -A PROV_CODE_TO_SHORT=()
declare -A PROV_SHORT_TO_CODE=()
declare -A PROV_SHORT_TO_NAME=()
declare -A PROV_NAME_TO_SHORT=()

init_provinces() {
    local item num code name short
    for item in "${PROVINCE_LIST[@]}"; do
        IFS='|' read -r num code name short <<< "$item"
        PROV_NUM_TO_SHORT[$num]="$short"
        PROV_CODE_TO_SHORT[$code]="$short"
        PROV_SHORT_TO_CODE[$short]="$code"
        PROV_SHORT_TO_NAME[$short]="$name"
        PROV_NAME_TO_SHORT[$name]="$short"
    done
    PROV_SHORT_TO_CODE[china]="china"
    PROV_SHORT_TO_NAME[china]="中国大陆"
    PROV_SHORT_TO_CODE[cn]="cn"
    PROV_SHORT_TO_NAME[cn]="中国含港澳台"
}

init_provinces

# 将单个输入项（序号/简码/中文名/6位代码/china/cn）解析为规范简码
resolve_region_token() {
    local raw="${1:-}"
    local tok lower stripped
    tok="${raw#"${raw%%[![:space:]]*}"}"
    tok="${tok%"${tok##*[![:space:]]}"}"
    [ -z "$tok" ] && return 1

    lower="${tok,,}"

    case "$lower" in
        china|中国大陆|中国内地|内地|大陆|全国)
            printf '%s' "china"
            return 0
            ;;
        cn|中国含港澳台|全中国|中国)
            printf '%s' "cn"
            return 0
            ;;
    esac

    # 1-34 纯数字序号（去掉前导零）
    if [[ "$lower" =~ ^0*([1-9]|[12][0-9]|3[0-4])$ ]]; then
        local num="${BASH_REMATCH[1]}"
        if [ -n "${PROV_NUM_TO_SHORT[$num]:-}" ]; then
            printf '%s' "${PROV_NUM_TO_SHORT[$num]}"
            return 0
        fi
    fi

    # 6位 GB/T 2260 代码
    if [ -n "${PROV_CODE_TO_SHORT[$lower]:-}" ]; then
        printf '%s' "${PROV_CODE_TO_SHORT[$lower]}"
        return 0
    fi

    # 2位字母简码
    if [ -n "${PROV_SHORT_TO_CODE[$lower]:-}" ]; then
        printf '%s' "$lower"
        return 0
    fi

    # 中文省名（兼容常见后缀：省/市/自治区/特别行政区）
    stripped="$tok"
    stripped="${stripped%维吾尔自治区}"
    stripped="${stripped%壮族自治区}"
    stripped="${stripped%回族自治区}"
    stripped="${stripped%特别行政区}"
    stripped="${stripped%自治区}"
    stripped="${stripped%省}"
    stripped="${stripped%市}"
    if [ -n "$stripped" ] && [ -n "${PROV_NAME_TO_SHORT[$stripped]:-}" ]; then
        printf '%s' "${PROV_NAME_TO_SHORT[$stripped]}"
        return 0
    fi

    return 1
}

# 解析逗号/空格/中文标点分隔的混合地区输入，去重保序输出逗号分隔简码
parse_regions_input() {
    local input="${1:-}"
    local normalized tok resolved
    normalized="${input//，/,}"
    normalized="${normalized//、/,}"
    normalized="${normalized//；/,}"
    normalized="${normalized//;/,}"
    normalized="${normalized//$'\t'/,}"
    normalized="${normalized//$'\r'/,}"
    normalized="${normalized//$'\n'/,}"
    normalized="${normalized// /,}"

    local -a raw_tokens=()
    local -a out_tokens=()
    local -A seen=()
    IFS=',' read -ra raw_tokens <<< "$normalized"

    for tok in ${raw_tokens[@]+"${raw_tokens[@]}"}; do
        [ -z "$tok" ] && continue
        if ! resolved="$(resolve_region_token "$tok")"; then
            log_err "无法识别的地区输入: '${tok}'（支持序号 1-34、简码如 gx、中文省名、6位代码如 450000、china、cn）"
            return 1
        fi
        if [ -z "${seen[$resolved]:-}" ]; then
            seen[$resolved]=1
            out_tokens+=("$resolved")
        fi
    done

    if [ "${#out_tokens[@]}" -eq 0 ]; then
        log_err "地区输入不能为空"
        return 1
    fi

    local IFS=','
    printf '%s' "${out_tokens[*]}"
}

# 为多个地区生成默认组合名（如 gx,hb,gd -> gx_hb_gd）
suggest_group_name() {
    local csv="${1:-}"
    printf '%s' "${csv//,/_}"
}

# 将逗号分隔简码格式化为中文+简码显示（如 gx,hb -> 广西(gx)+湖北(hb)）
format_regions_display() {
    local csv="${1:-}"
    local -a parts=()
    local -a formatted=()
    local tok resolved name
    IFS=',' read -ra parts <<< "$csv"
    for tok in ${parts[@]+"${parts[@]}"}; do
        [ -z "$tok" ] && continue
        if resolved="$(resolve_region_token "$tok" 2>/dev/null)"; then
            name="${PROV_SHORT_TO_NAME[$resolved]:-$resolved}"
            formatted+=("${name}(${resolved})")
        else
            formatted+=("$tok")
        fi
    done
    local out="" i
    for ((i = 0; i < ${#formatted[@]}; i++)); do
        if [ "$i" -gt 0 ]; then
            out="${out}+${formatted[$i]}"
        else
            out="${formatted[$i]}"
        fi
    done
    printf '%s' "$out"
}

# 显示多列中文 34 省菜单（支持 compact 与 full 列表）
print_province_table() {
    local mode="${1:-full}"
    if [ "$mode" = "compact" ]; then
        printf '\n%s常用地区:%s\n' "$C_CYAN" "$C_RESET"
        printf '  %schina%s(中国大陆)  %scn%s(含港澳台)  %sbj%s(北京)  %ssh%s(上海)  %sgd%s(广东)  %szj%s(浙江)  %sjs%s(江苏)\n' \
            "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
        printf '  %ssc%s(四川)  %shb%s(湖北)  %sgx%s(广西)  %sfj%s(福建)  %ssd%s(山东)  %shk%s(香港)  %stw%s(台湾)\n' \
            "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
        printf '  %s? 全表 | q 取消%s\n\n' "$C_DIM" "$C_RESET"
        return 0
    fi
    printf '\n%s=== 34 省列表 ===%s\n' "$C_CYAN" "$C_RESET"
    local rows=9 r c idx item num name short cell pad
    for ((r = 0; r < rows; r++)); do
        for ((c = 0; c < 4; c++)); do
            idx=$((c * rows + r))
            if [ "$idx" -lt "${#PROVINCE_LIST[@]}" ]; then
                item="${PROVINCE_LIST[$idx]}"
                IFS='|' read -r num _ name short <<< "$item"
                cell="$(printf '%2s) %s(%s)' "$num" "$name" "$short")"
                if [ "$short" = "nm" ] || [ "$short" = "hl" ]; then
                    pad="   "
                else
                    pad="     "
                fi
                printf '%s%s' "$cell" "$pad"
            fi
        done
        printf '\n'
    done
    printf '%s--------------------------------------------------------------------------%s\n' "$C_DIM" "$C_RESET"
    printf '  %schina%s) 中国大陆      %scn%s) 中国含港澳台\n\n' "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
}

# ==================== 权限与依赖检查 ====================
require_root() {
    if [ "$SETIP_NO_ROOT_CHECK" = "1" ]; then
        return 0
    fi
    if [ "$(id -u)" -ne 0 ]; then
        log_err "请使用 root 用户运行 setip（例如: sudo setip）"
        exit 1
    fi
}

ensure_dependencies() {
    if [ "$SETIP_SKIP_DEPS" = "1" ]; then
        return 0
    fi
    local -a missing_cmds=()
    local -a required_cmds=(curl python3 nft flock)
    if ! { [ "$SETIP_SKIP_SYSTEMD" != "1" ] && [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; }; then
        required_cmds+=(crontab)
    fi
    local cmd
    for cmd in "${required_cmds[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_cmds+=("$cmd")
        fi
    done

    if [ "${#missing_cmds[@]}" -eq 0 ]; then
        return 0
    fi

    local pkg_mgr=""
    if command -v apt-get >/dev/null 2>&1; then
        pkg_mgr="apt"
    elif command -v dnf >/dev/null 2>&1; then
        pkg_mgr="dnf"
    elif command -v yum >/dev/null 2>&1; then
        pkg_mgr="yum"
    fi

    local -a need_pkgs=()
    for cmd in "${missing_cmds[@]}"; do
        case "$cmd" in
            nft) need_pkgs+=(nftables) ;;
            flock) need_pkgs+=(util-linux) ;;
            crontab)
                if [ "$pkg_mgr" = "dnf" ] || [ "$pkg_mgr" = "yum" ]; then
                    need_pkgs+=(cronie)
                else
                    need_pkgs+=(cron)
                fi
                ;;
            *) need_pkgs+=("$cmd") ;;
        esac
    done

    if [ -z "$pkg_mgr" ]; then
        log_err "未找到支持的包管理器，请手动安装: ${need_pkgs[*]}"
        return 1
    fi

    if [ -t 0 ] && [ "${SETIP_AUTO_INSTALL_DEPS:-0}" != "1" ] && [ "${SETIP_FORCE:-0}" != "1" ]; then
        if ! prompt_confirm "检测到缺失依赖 (${need_pkgs[*]})，是否立即通过 ${pkg_mgr} 安装？ [Y/n]: " y; then
            log_err "已取消自动安装依赖，请手动安装: ${need_pkgs[*]}"
            return 1
        fi
    fi

    log_info "检测到缺失依赖，准备自动安装: ${need_pkgs[*]}"
    if [ "$pkg_mgr" = "apt" ]; then
        if ! apt-get update -qq; then
            log_warn "apt-get update 返回非零状态，继续尝试安装依赖..."
        fi
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_pkgs[@]}"; then
            log_err "依赖自动安装失败: ${need_pkgs[*]}"
            return 1
        fi
    elif [ "$pkg_mgr" = "dnf" ]; then
        if ! dnf install -y -q "${need_pkgs[@]}"; then
            log_err "依赖自动安装失败: ${need_pkgs[*]}"
            return 1
        fi
    elif [ "$pkg_mgr" = "yum" ]; then
        if ! yum install -y -q "${need_pkgs[@]}"; then
            log_err "依赖自动安装失败: ${need_pkgs[*]}"
            return 1
        fi
    fi

    local -a still_missing=()
    for cmd in "${missing_cmds[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            still_missing+=("$cmd")
        fi
    done
    if [ "${#still_missing[@]}" -gt 0 ]; then
        log_err "依赖安装后仍缺少必要命令: ${still_missing[*]}"
        return 1
    fi
    log_ok "依赖安装完成"
    return 0
}

# ==================== 配置文件读写 ====================
escape_conf_val() {
    local v="${1:-}"
    local bt='`'
    v="${v//$'\r'/}"
    v="${v//$'\n'/}"
    # 清理除制表符外的非打印控制字符，避免 save_config 写出加载器拒载的值
    local _ec_no_tab="${v//$'\t'/}"
    if [[ "$_ec_no_tab" == *[[:cntrl:]]* ]]; then
        v="$(printf '%s' "$v" | tr -d '\000-\010\013-\037\177')"
    fi
    if [[ "$v" != *\\* && "$v" != *\"* && "$v" != *\$* && "$v" != *"$bt"* && "$v" != *$'\t'* ]]; then
        printf '%s' "$v"
        return 0
    fi
    local out="" i ch len="${#v}"
    for ((i = 0; i < len; i++)); do
        ch="${v:i:1}"
        case "$ch" in
            \\|\"|\$|"$bt") out+="\\${ch}" ;;
            $'\t') out+='\t' ;;
            *) out+="$ch" ;;
        esac
    done
    printf '%s' "$out"
}

# 判断两个地区码串是否等价（忽略顺序与重复），用于 add 子命令的幂等判定
_codes_equal() {
    local _ce_a="" _ce_b=""
    _ce_a="$(printf '%s' "${1:-}" | tr ',' '\n' | sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u | tr '\n' ',')"
    _ce_b="$(printf '%s' "${2:-}" | tr ',' '\n' | sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u | tr '\n' ',')"
    [ -n "$_ce_a" ] && [ "$_ce_a" = "$_ce_b" ]
}

# 原子写文件：内容走 stdin，先写同目录临时文件再 rename，避免写到一半留下截断文件
_write_file_atomic() {
    local _wfa_target="${1:-}"
    local _wfa_mode="${2:-0644}"
    [ -n "$_wfa_target" ] || return 1
    local _wfa_dir=""
    _wfa_dir="$(dirname "$_wfa_target")"
    mkdir -p "$_wfa_dir" || return 1
    local _wfa_tmp=""
    _wfa_tmp="$(mktemp "${_wfa_target}.tmp.XXXXXX")" || return 1
    if ! cat > "$_wfa_tmp"; then
        rm -f -- "$_wfa_tmp" 2>/dev/null || true
        return 1
    fi
    if ! chmod "$_wfa_mode" "$_wfa_tmp"; then
        rm -f -- "$_wfa_tmp" 2>/dev/null || true
        return 1
    fi
    if ! mv -f -- "$_wfa_tmp" "$_wfa_target"; then
        rm -f -- "$_wfa_tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

# 判断路径是否属于「禁止作为删除/覆盖目标」的系统位置，返回原因文本（0=禁止，1=允许）
# 用于 uninstall 的 rm -rf 与 self-update 的覆盖写入；validate_safe_path 的黑名单不含 /etc 全树，
# 单靠它时 SETIP_DIR=/etc/nginx 这类环境变量误设会直接删掉系统配置目录
_destructive_target_reason() {
    local _dtr_raw="${1:-}"
    [ -n "$_dtr_raw" ] || return 1
    # 归一化：折叠重复斜杠与尾部斜杠，并对已存在的符号链接取真实路径，
    # 否则 //etc/nginx 或指向 /etc 的链接可以绕过下面的前缀匹配
    local _dtr_p=""
    _dtr_p="$(printf '%s' "$_dtr_raw" | sed -e 's://*:/:g')"
    while [ "${#_dtr_p}" -gt 1 ] && [ "${_dtr_p%/}" != "$_dtr_p" ]; do
        _dtr_p="${_dtr_p%/}"
    done
    local _dtr_real=""
    if command -v realpath >/dev/null 2>&1; then
        _dtr_real="$(realpath -m -- "$_dtr_p" 2>/dev/null || true)"
    fi
    [ -n "$_dtr_real" ] || _dtr_real="$_dtr_p"
    local _dtr_check=""
    for _dtr_check in "$_dtr_p" "$_dtr_real"; do
        if [ "$_dtr_check" = "/root/geoip" ]; then
            continue
        fi
        case "$_dtr_check" in
            /|/etc|/usr|/var|/bin|/sbin|/lib|/lib64|/boot|/root|/home|/opt|/tmp|/proc|/sys|/dev|/run)
                printf '受保护的系统根目录'; return 0 ;;
            /etc/*) printf '/etc 下的系统配置'; return 0 ;;
            /boot/*|/proc/*|/sys/*|/dev/*|/run/*) printf '内核或运行时目录'; return 0 ;;
            /usr/lib*|/usr/share*|/usr/include*|/usr/local/lib*) printf '系统库或共享目录'; return 0 ;;
            /var/lib/*|/var/log/*|/var/spool/*|/var/run/*|/var/www|/var/www/*) printf '系统数据目录'; return 0 ;;
            /root/*) printf '/root 下的敏感路径'; return 0 ;;
        esac
    done
    return 1
}

_reset_config_defaults() {
    PROXY=""
    BASE_URL="$DEFAULT_IP_BASE_URL"
    ENABLE_NPM="no"
    NPM_RUNTIME="auto"
    NPM_CONTAINER="npm"
    NPM_OUT_DIR="/opt/npm/data/geoip"
    NPM_INCLUDE_PREFIX="/data/geoip"
    NPM_ALL_PROVINCES="yes"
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
}

LOADED_CONF_DIGEST=""

_file_sha256_or_empty() {
    local f="${1:-}"
    if [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ]; then
        _hash_stdin_sha256 < "$f" 2>/dev/null || true
    fi
}

_verify_secure_state_dir() {
    local d="${1:-$SETIP_DIR}"
    [ -n "$d" ] || return 1
    if [ -L "$d" ]; then
        log_err "安全校验失败：状态目录不能为符号链接: ${d}"
        return 1
    fi
    if [ -d "$d" ] && [ "${SETIP_NO_ROOT_CHECK:-0}" != "1" ] && [ "$(id -u)" -eq 0 ]; then
        if [ ! -O "$d" ]; then
            log_err "安全校验失败：状态目录属主不是 root: ${d}"
            return 1
        fi
        local dperm=""
        dperm="$(stat -c '%a' "$d" 2>/dev/null || printf '700')"
        if [[ "$dperm" =~ ^[0-7]{3,4}$ ]] && [ $(( 8#$dperm & 8#022 )) -ne 0 ]; then
            log_err "安全校验失败：状态目录允许组或其他用户写入 (${dperm}): ${d}"
            return 1
        fi
    fi
    return 0
}

_verify_secure_conf_file() {
    local f="${1:-$CONF_FILE}"
    [ -n "$f" ] || return 1
    if [ -L "$f" ]; then
        log_err "安全校验失败：配置文件不能为符号链接: ${f}"
        return 1
    fi
    if [ -e "$f" ] && [ ! -f "$f" ]; then
        log_err "安全校验失败：配置路径不是普通文件: ${f}"
        return 1
    fi
    if [ -f "$f" ] && [ "${SETIP_NO_ROOT_CHECK:-0}" != "1" ] && [ "$(id -u)" -eq 0 ]; then
        if [ ! -O "$f" ]; then
            log_err "安全校验失败：配置文件属主不是 root: ${f}"
            return 1
        fi
        local fperm=""
        fperm="$(stat -c '%a' "$f" 2>/dev/null || printf '600')"
        if [[ "$fperm" =~ ^[0-7]{3,4}$ ]] && [ $(( 8#$fperm & 8#022 )) -ne 0 ]; then
            log_err "安全校验失败：配置文件允许组或其他用户写入 (${fperm}): ${f}"
            return 1
        fi
    fi
    return 0
}

_is_allowed_conf_scalar_key() {
    case "${1:-}" in
        PROXY|BASE_URL|ENABLE_NPM|NPM_RUNTIME|NPM_CONTAINER|NPM_OUT_DIR|NPM_INCLUDE_PREFIX|\
        NPM_ALL_PROVINCES|NPM_CF_REALIP|ENABLE_FW|LOCAL_ALLOW|IPV6_MODE|EXTRA_ALLOW|\
        ENABLE_SSH_ROLLBACK|SSH_ROLLBACK_TIMEOUT|ENABLE_PF|PF_DNS_CRON|ENABLE_CRON|CRON_SCHEDULE)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# 从字符串头部解析一个纯字面量 token（双引号/单引号，严禁任何命令替换/变量展开），成功写入 out_val 与剩余串 out_rem
_parse_quoted_conf_token() {
    local _pq_in="$1"
    local _pq_val_var="$2"
    local _pq_rem_var="$3"
    local _pq_len="${#_pq_in}"
    [ "$_pq_len" -ge 2 ] || return 1
    local _pq_q="${_pq_in:0:1}"
    local _pq_out="" _pq_i=1 _pq_ch="" _pq_next="" _pq_closed=0
    local _pq_bt='`'

    if [ "$_pq_q" = '"' ]; then
        while [ "$_pq_i" -lt "$_pq_len" ]; do
            _pq_ch="${_pq_in:_pq_i:1}"
            if [ "$_pq_ch" = '\' ]; then
                _pq_i=$((_pq_i + 1))
                [ "$_pq_i" -lt "$_pq_len" ] || return 1
                _pq_next="${_pq_in:_pq_i:1}"
                case "$_pq_next" in
                    \\|\"|\$|"$_pq_bt") _pq_out+="$_pq_next" ;;
                    t) _pq_out+=$'\t' ;;
                    *) _pq_out+="\\${_pq_next}" ;;
                esac
            elif [ "$_pq_ch" = '"' ]; then
                _pq_closed=1
                _pq_i=$((_pq_i + 1))
                break
            elif [ "$_pq_ch" = "$_pq_bt" ]; then
                # 拒绝未转义的反引号命令替换
                return 1
            elif [ "$_pq_ch" = '$' ] && [ $((_pq_i + 1)) -lt "$_pq_len" ] && [ "${_pq_in:_pq_i+1:1}" = '(' ]; then
                # 拒绝未转义的 $(...) 命令替换（save_config 会将其转义为 \$(，可安全往返）
                return 1
            else
                _pq_out+="$_pq_ch"
            fi
            _pq_i=$((_pq_i + 1))
        done
        [ "$_pq_closed" -eq 1 ] || return 1
    elif [ "$_pq_q" = "'" ]; then
        while [ "$_pq_i" -lt "$_pq_len" ]; do
            _pq_ch="${_pq_in:_pq_i:1}"
            if [ "$_pq_ch" = "'" ]; then
                _pq_closed=1
                _pq_i=$((_pq_i + 1))
                break
            fi
            _pq_out+="$_pq_ch"
            _pq_i=$((_pq_i + 1))
        done
        [ "$_pq_closed" -eq 1 ] || return 1
    else
        return 1
    fi

    # 拒绝包含未转义命令替换特征 $( 或反引号（仅当未由 save_config 转义直接手工注入时，也不作为代码执行；此处作为纯字符串保留）
    printf -v "$_pq_val_var" '%s' "$_pq_out"
    printf -v "$_pq_rem_var" '%s' "${_pq_in:_pq_i}"
    return 0
}

validate_https_url() {
    local u="${1:-}"
    [ -n "$u" ] || return 1
    case "$u" in
        *[[:cntrl:]]*|*[[:space:]]*|*$'\r'*|*$'\n'*|*'"'*|*"'"*)
            return 1
            ;;
    esac
    [[ "$u" =~ ^https://[A-Za-z0-9._-]+(:[0-9]{1,5})?(/.*)?$ ]]
}

# 纯数据配置文件解析器（零 source / 零 eval，彻底杜绝配置文件任意代码执行）
_source_conf_file_safe() {
    local _scf_conf_path="${1:-}"
    [ -n "$_scf_conf_path" ] || return 1
    if ! _verify_secure_conf_file "$_scf_conf_path"; then
        _reset_config_defaults
        return 1
    fi

    _reset_config_defaults

    local _scf_raw=""
    _scf_raw="$(< "$_scf_conf_path")" || {
        _reset_config_defaults
        return 1
    }
    _scf_raw="${_scf_raw#$'\xef\xbb\xbf'}"

    local _scf_in_arr="" _scf_line="" _scf_s="" _scf_key="" _scf_rhs="" _scf_val="" _scf_rem=""
    local -a _scf_rules=() _scf_pf_rules=()
    local _scf_parse_err=0

    while IFS= read -r _scf_line || [ -n "$_scf_line" ]; do
        _scf_s="${_scf_line%$'\r'}"
        _scf_s="${_scf_s#"${_scf_s%%[![:space:]]*}"}"
        _scf_s="${_scf_s%"${_scf_s##*[![:space:]]}"}"
        [ -z "$_scf_s" ] && continue
        [[ "$_scf_s" == \#* ]] && continue

        if [ -z "$_scf_in_arr" ]; then
            if [[ "$_scf_s" =~ ^(RULES|PF_RULES)=\((.*)$ ]]; then
                _scf_in_arr="${BASH_REMATCH[1]}"
                _scf_rem="${BASH_REMATCH[2]}"
            elif [[ "$_scf_s" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
                _scf_key="${BASH_REMATCH[1]}"
                _scf_rhs="${BASH_REMATCH[2]}"
                if ! _is_allowed_conf_scalar_key "$_scf_key"; then
                    _scf_parse_err=1
                    break
                fi
                if [ -z "$_scf_rhs" ] || [[ "$_scf_rhs" =~ ^#.*$ ]]; then
                    _scf_val=""
                elif [[ "$_scf_rhs" == \"* || "$_scf_rhs" == \'* ]]; then
                    if ! _parse_quoted_conf_token "$_scf_rhs" _scf_val _scf_rem; then
                        _scf_parse_err=1
                        break
                    fi
                    _scf_rem="${_scf_rem#"${_scf_rem%%[![:space:]]*}"}"
                    if [ -n "$_scf_rem" ] && [[ "$_scf_rem" != \#* ]]; then
                        _scf_parse_err=1
                        break
                    fi
                elif [[ "$_scf_rhs" =~ ^([A-Za-z0-9_./:@+,-]+)([[:space:]]+#.*)?$ ]]; then
                    _scf_val="${BASH_REMATCH[1]}"
                else
                    _scf_parse_err=1
                    break
                fi
                # 拦截恶意命令替换或控制字符字面量污染关键标量字段
                # 拦截非法控制字符（允许已转义的 \t 制表符与字面 \$( / \` 往返）
                local _scf_no_tab="${_scf_val//$'\t'/}"
                if [[ "$_scf_no_tab" == *[[:cntrl:]]* ]]; then
                    _scf_parse_err=1
                    break
                fi
                if [ "$_scf_key" != "NPM_CF_REALIP" ]; then
                    printf -v "$_scf_key" '%s' "$_scf_val"
                fi
                continue
            else
                _scf_parse_err=1
                break
            fi
        else
            _scf_rem="$_scf_s"
        fi

        # 处理数组内容直到遇到闭合 ')'
        while [ -n "$_scf_in_arr" ]; do
            _scf_rem="${_scf_rem#"${_scf_rem%%[![:space:]]*}"}"
            if [ -z "$_scf_rem" ] || [[ "$_scf_rem" == \#* ]]; then
                break
            fi
            if [[ "$_scf_rem" == \)* ]]; then
                _scf_rem="${_scf_rem#\)}"
                _scf_rem="${_scf_rem#"${_scf_rem%%[![:space:]]*}"}"
                if [ -n "$_scf_rem" ] && [[ "$_scf_rem" != \#* ]]; then
                    _scf_parse_err=1
                fi
                _scf_in_arr=""
                break
            elif [[ "$_scf_rem" == \"* || "$_scf_rem" == \'* ]]; then
                if ! _parse_quoted_conf_token "$_scf_rem" _scf_val _scf_rem; then
                    _scf_parse_err=1
                    break
                fi
                # 拦截非法控制字符（允许已转义的 \t 制表符与字面 \$( / \` 往返）
                local _scf_no_tab="${_scf_val//$'\t'/}"
                if [[ "$_scf_no_tab" == *[[:cntrl:]]* ]]; then
                    _scf_parse_err=1
                    break
                fi
                if [ "$_scf_in_arr" = "RULES" ]; then
                    _scf_rules+=("$_scf_val")
                else
                    _scf_pf_rules+=("$_scf_val")
                fi
            else
                _scf_parse_err=1
                break
            fi
        done
        [ "$_scf_parse_err" -ne 0 ] && break
    done <<< "$_scf_raw"

    if [ "$_scf_parse_err" -ne 0 ] || [ -n "$_scf_in_arr" ]; then
        _reset_config_defaults
        return 1
    fi

    RULES=()
    if [ "${#_scf_rules[@]}" -gt 0 ]; then
        RULES=("${_scf_rules[@]}")
    fi
    PF_RULES=()
    if [ "${#_scf_pf_rules[@]}" -gt 0 ]; then
        PF_RULES=("${_scf_pf_rules[@]}")
    fi

    PROXY="${PROXY-}"
    if [ -z "${BASE_URL:-}" ] || [ "${BASE_URL%/}" = "$LEGACY_METOWOLF_BASE_URL" ]; then
        BASE_URL="$DEFAULT_IP_BASE_URL"
    elif ! validate_https_url "$BASE_URL"; then
        _reset_config_defaults
        return 1
    fi
    ENABLE_NPM="${ENABLE_NPM-no}"
    NPM_RUNTIME="${NPM_RUNTIME-auto}"
    NPM_CONTAINER="${NPM_CONTAINER-npm}"
    NPM_OUT_DIR="${NPM_OUT_DIR-/opt/npm/data/geoip}"
    NPM_INCLUDE_PREFIX="${NPM_INCLUDE_PREFIX-/data/geoip}"
    NPM_ALL_PROVINCES="${NPM_ALL_PROVINCES-yes}"
    ENABLE_FW="${ENABLE_FW-yes}"
    LOCAL_ALLOW="${LOCAL_ALLOW-yes}"
    IPV6_MODE="${IPV6_MODE-drop}"
    EXTRA_ALLOW="${EXTRA_ALLOW-}"
    ENABLE_SSH_ROLLBACK="${ENABLE_SSH_ROLLBACK-yes}"
    SSH_ROLLBACK_TIMEOUT="${SSH_ROLLBACK_TIMEOUT-60}"
    ENABLE_PF="${ENABLE_PF-yes}"
    PF_DNS_CRON="${PF_DNS_CRON-yes}"
    ENABLE_CRON="${ENABLE_CRON-yes}"

    # 标量值域语义校验：拒绝拼写错误（如 ENABLE_FW="maybe"）静默退化为关闭防火墙，并输出明确出错键名
    local _chk_k="" _chk_v=""
    for _chk_k in ENABLE_NPM NPM_ALL_PROVINCES ENABLE_FW LOCAL_ALLOW ENABLE_SSH_ROLLBACK ENABLE_PF PF_DNS_CRON ENABLE_CRON; do
        _chk_v="${!_chk_k:-}"
        case "$_chk_v" in
            yes|no) ;;
            *)
                CONFIG_LOAD_ERR="配置项 ${_chk_k} 值无效（仅允许 yes/no）: '${_chk_v}'"
                _reset_config_defaults
                return 1
                ;;
        esac
    done
    case "$NPM_RUNTIME" in
        auto|docker|podman|native) ;;
        *)
            CONFIG_LOAD_ERR="配置项 NPM_RUNTIME 值无效（仅允许 auto/docker/podman/native）: '${NPM_RUNTIME}'"
            _reset_config_defaults
            return 1
            ;;
    esac
    case "$IPV6_MODE" in
        drop|ignore|allow) ;;
        *)
            CONFIG_LOAD_ERR="配置项 IPV6_MODE 值无效（仅允许 drop/ignore/allow）: '${IPV6_MODE}'"
            _reset_config_defaults
            return 1
            ;;
    esac
    if ! [[ "$SSH_ROLLBACK_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
        CONFIG_LOAD_ERR="配置项 SSH_ROLLBACK_TIMEOUT 值无效（必须为正整数）: '${SSH_ROLLBACK_TIMEOUT}'"
        _reset_config_defaults
        return 1
    fi
    if [ -n "${EXTRA_ALLOW:-}" ] && declare -F validate_extra_allow >/dev/null 2>&1; then
        if ! validate_extra_allow "$EXTRA_ALLOW"; then
            CONFIG_LOAD_ERR="配置项 EXTRA_ALLOW 包含无效 IP/CIDR: '${EXTRA_ALLOW}'"
            _reset_config_defaults
            return 1
        fi
    fi
    if [ "${ENABLE_CRON:-no}" = "yes" ] && declare -F validate_cron_schedule >/dev/null 2>&1; then
        if ! validate_cron_schedule "${CRON_SCHEDULE:-}"; then
            CONFIG_LOAD_ERR="配置项 CRON_SCHEDULE 表达式无效: '${CRON_SCHEDULE:-}'"
            _reset_config_defaults
            return 1
        fi
    fi
    CRON_SCHEDULE="${CRON_SCHEDULE-30 4 * * 2}"
    return 0
}

save_config() {
    _verify_secure_state_dir "$SETIP_DIR" || return 1
    _verify_secure_conf_file "$CONF_FILE" || return 1
    if [ ! -d "$SETIP_DIR" ]; then
        mkdir -p "$SETIP_DIR" && chmod 0700 "$SETIP_DIR" 2>/dev/null || return 1
    fi
    mkdir -p "$CACHE_DIR" || return 1
    local tmp_conf=""
    tmp_conf="$(mktemp "${CONF_FILE}.tmp.XXXXXX")" || return 1
    if ! {
        printf '# =====================================================================\n'
        printf '# setip 配置文件（由 setip 自动生成，也可手动编辑）\n'
        printf '# =====================================================================\n'
        printf 'PROXY="%s"\n' "$(escape_conf_val "${PROXY:-}")"
        printf 'BASE_URL="%s"\n' "$(escape_conf_val "${BASE_URL:-}")"
        printf '\n'
        printf '# NPM 地区规则配置\n'
        printf 'ENABLE_NPM="%s"\n' "$(escape_conf_val "${ENABLE_NPM:-}")"
        printf 'NPM_RUNTIME="%s"\n' "$(escape_conf_val "${NPM_RUNTIME:-}")"
        printf 'NPM_CONTAINER="%s"\n' "$(escape_conf_val "${NPM_CONTAINER:-}")"
        printf 'NPM_OUT_DIR="%s"\n' "$(escape_conf_val "${NPM_OUT_DIR:-}")"
        printf 'NPM_INCLUDE_PREFIX="%s"\n' "$(escape_conf_val "${NPM_INCLUDE_PREFIX:-}")"
        printf 'NPM_ALL_PROVINCES="%s"\n' "$(escape_conf_val "${NPM_ALL_PROVINCES:-}")"
        printf '\n'
        printf '# 防火墙配置\n'
        printf 'ENABLE_FW="%s"\n' "$(escape_conf_val "${ENABLE_FW:-}")"
        printf 'LOCAL_ALLOW="%s"\n' "$(escape_conf_val "${LOCAL_ALLOW:-}")"
        printf 'IPV6_MODE="%s"\n' "$(escape_conf_val "${IPV6_MODE:-}")"
        printf 'EXTRA_ALLOW="%s"\n' "$(escape_conf_val "${EXTRA_ALLOW:-}")"
        printf 'ENABLE_SSH_ROLLBACK="%s"\n' "$(escape_conf_val "${ENABLE_SSH_ROLLBACK:-}")"
        printf 'SSH_ROLLBACK_TIMEOUT="%s"\n' "$(escape_conf_val "${SSH_ROLLBACK_TIMEOUT:-}")"
        printf '\n'
        printf '# 端口转发配置\n'
        printf 'ENABLE_PF="%s"\n' "$(escape_conf_val "${ENABLE_PF:-}")"
        printf 'PF_DNS_CRON="%s"\n' "$(escape_conf_val "${PF_DNS_CRON:-}")"
        printf '\n'
        printf '# 定时自动更新\n'
        printf 'ENABLE_CRON="%s"\n' "$(escape_conf_val "${ENABLE_CRON:-}")"
        printf 'CRON_SCHEDULE="%s"\n' "$(escape_conf_val "${CRON_SCHEDULE:-}")"
        printf '\n'
        printf '# GeoIP 规则列表: "地区简码或6位代码(逗号分隔)|端口/范围(空格分隔) 或 NPM自定义组名[|on/off]"\n'
        printf 'RULES=(\n'
        local r
        for r in ${RULES[@]+"${RULES[@]}"}; do
            printf '    "%s"\n' "$(escape_conf_val "$r")"
        done
        printf ')\n'
        printf '\n'
        printf '# 端口转发列表: "监听端口/范围|目标地址(IPv4或域名)|目标端口或same|协议(tcp/udp/both)|备注名[|on/off]"\n'
        printf 'PF_RULES=(\n'
        for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
            printf '    "%s"\n' "$(escape_conf_val "$r")"
        done
        printf ')\n'
    } > "$tmp_conf"; then
        rm -f -- "$tmp_conf"
        return 1
    fi
    if ! chmod 0600 "$tmp_conf" || ! mv -f -- "$tmp_conf" "$CONF_FILE"; then
        rm -f -- "$tmp_conf"
        return 1
    fi
    LOADED_CONF_DIGEST="$(_file_sha256_or_empty "$CONF_FILE")"
}

load_config() {
    _verify_secure_state_dir "$SETIP_DIR" || return 1
    if [ ! -d "$SETIP_DIR" ]; then
        mkdir -p "$SETIP_DIR" && chmod 0700 "$SETIP_DIR" 2>/dev/null || return 1
    fi
    mkdir -p "$CACHE_DIR" || return 1
    if [ -e "$CONF_FILE" ] || [ -L "$CONF_FILE" ]; then
        if ! _source_conf_file_safe "$CONF_FILE"; then
            RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
            log_err "配置文件语法或安全校验异常，加载失败: ${CONF_FILE}"
            return 1
        fi
        LOADED_CONF_DIGEST="$(_file_sha256_or_empty "$CONF_FILE")"
    else
        _reset_config_defaults
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
            ENABLE_NPM="yes"
            NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
            NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
            NPM_OUT_DIR="$DETECTED_NPM_OUT_DIR"
            NPM_INCLUDE_PREFIX="$DETECTED_NPM_INCLUDE_PREFIX"
        else
            ENABLE_NPM="no"
            NPM_RUNTIME="auto"
            NPM_CONTAINER="npm"
            NPM_OUT_DIR="/opt/npm/data/geoip"
            NPM_INCLUDE_PREFIX="/data/geoip"
        fi
        save_config || return 1
    fi

    RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
}

CONFIG_LOAD_ERR=""

load_config_readonly() {
    CONFIG_LOAD_ERR=""
    if [ -L "$CONF_FILE" ]; then
        _reset_config_defaults
        CONFIG_LOAD_ERR="配置文件 ${CONF_FILE} 为符号链接，已拒绝加载"
        RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
        return 1
    elif [ -e "$CONF_FILE" ]; then
        if [ ! -f "$CONF_FILE" ] || [ ! -r "$CONF_FILE" ]; then
            _reset_config_defaults
            CONFIG_LOAD_ERR="配置文件 ${CONF_FILE} 不可读（可能需要 root 权限）"
            RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
            return 1
        fi
        if ! _source_conf_file_safe "$CONF_FILE"; then
            _reset_config_defaults
            [ -n "${CONFIG_LOAD_ERR:-}" ] || CONFIG_LOAD_ERR="配置文件 ${CONF_FILE} 存在未知配置项、语法错误或权限异常"
            RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
            return 1
        fi
        LOADED_CONF_DIGEST="$(_file_sha256_or_empty "$CONF_FILE")"
    else
        _reset_config_defaults
    fi

    RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
    if [ -n "$RUNTIME_BASE_URL" ] && ! validate_https_url "$RUNTIME_BASE_URL"; then
        CONFIG_LOAD_ERR="SETIP_BASE_URL 必须使用 https:// 加密地址: ${RUNTIME_BASE_URL}"
        return 1
    fi
    return 0
}

# ==================== 公共输入、提示与会话状态辅助 ====================
_trim_var() {
    local __tv_name="${1:-}"
    [[ "$__tv_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    local __tv_val="${!__tv_name-}"
    __tv_val="${__tv_val//$'\r'/}"
    __tv_val="${__tv_val#"${__tv_val%%[![:space:]]*}"}"
    __tv_val="${__tv_val%"${__tv_val##*[![:space:]]}"}"
    printf -v "$__tv_name" '%s' "$__tv_val"
}

trim_str() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

set_last_notice() {
    local level="${1:-info}"
    local msg="${2:-}"
    if [ -z "$msg" ]; then
        LAST_NOTICE_LEVEL=""
        LAST_NOTICE=""
        return 0
    fi
    case "$level" in
        ok|warn|err|info) ;;
        *) level="info" ;;
    esac
    LAST_NOTICE_LEVEL="$level"
    LAST_NOTICE="$msg"
}

invalidate_session_caches() {
    CACHED_SSH_PORTS=""
    # shellcheck disable=SC2034
    CACHED_LEGACY_CHECKED=0
    # shellcheck disable=SC2034
    CACHED_LEGACY_OUT=""
    # shellcheck disable=SC2034
    _BANNER_CACHED_CLIENT_IP=""
    # shellcheck disable=SC2034
    _BANNER_CACHED_CLIENT_PROV=""
    # shellcheck disable=SC2034
    _BANNER_CLIENT_IP_CHECKED=0
    # shellcheck disable=SC2034
    _BANNER_CLIENT_PROV_KEY=""
    # shellcheck disable=SC2034
    _BANNER_DIRTY_MODS=""
    # shellcheck disable=SC2034
    _BANNER_DIRTY_VALID=0
}

# 读取一行并做 trim_str；EOF 返回 2，allow_cancel=1 且输入 q/Q 返回 1，否则写入 $var_name 返回 0
prompt_read() {
    local _pr_var="$1"
    local _pr_prompt="${2:-}"
    local _pr_default="${3:-}"
    local _pr_allow_cancel="${4:-1}"
    [[ "$_pr_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    if [ -n "$_pr_prompt" ]; then
        printf '%s' "$_pr_prompt"
    fi
    local _pr_raw=""
    if ! IFS= read -r _pr_raw; then
        [ -n "$_pr_raw" ] || return 2
    fi
    local _pr_val
    _pr_val="$(trim_str "$_pr_raw")"
    if [ "$_pr_allow_cancel" = "1" ]; then
        case "${_pr_val,,}" in
            q) return 1 ;;
        esac
    fi
    if [ -z "$_pr_val" ]; then
        _pr_val="$_pr_default"
    fi
    printf -v "$_pr_var" '%s' "$_pr_val"
    return 0
}

# 二次确认读取并做 trim_str；default_yn=y 仅空回车或 y/yes 返回 0，其余（含 n/no/q 等）返回 1；default_yn=n 仅 y/yes 返回 0；EOF 返回 1
prompt_confirm() {
    local _pc_prompt="${1:-}"
    local _pc_def="${2:-n}"
    if [ -n "$_pc_prompt" ]; then
        printf '%s' "$_pc_prompt"
    fi
    local _pc_raw=""
    if ! IFS= read -r _pc_raw; then
        [ -n "$_pc_raw" ] || return 1
    fi
    local _pc_ans=""
    _pc_ans="$(trim_str "$_pc_raw")"
    _pc_ans="${_pc_ans,,}"
    if [ "${_pc_def,,}" = "y" ] || [ "${_pc_def,,}" = "yes" ]; then
        case "$_pc_ans" in
            ""|y|yes) return 0 ;;
            *) return 1 ;;
        esac
    else
        case "$_pc_ans" in
            y|yes) return 0 ;;
            *) return 1 ;;
        esac
    fi
}

# 校验 1..max 序号输入；支持 q 取消（返回 1）、EOF 返回 2，合法时输出十进制编号到 $var_name 返回 0
prompt_select_index() {
    local _psi_var="$1"
    local _psi_prompt="${2:-}"
    local _psi_max="${3:-0}"
    [[ "$_psi_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$_psi_max" =~ ^[1-9][0-9]*$ ]] || return 1

    local _psi_raw="" _psi_rc=0 _psi_num=0 _psi_clean=""
    while true; do
        _psi_rc=0
        prompt_read _psi_raw "$_psi_prompt" "" 1 || _psi_rc=$?
        if [ "$_psi_rc" -eq 2 ]; then
            return 2
        elif [ "$_psi_rc" -eq 1 ]; then
            return 1
        fi
        if [[ "$_psi_raw" =~ ^0*([1-9][0-9]*)$ ]]; then
            _psi_clean="${BASH_REMATCH[1]}"
            if [ "${#_psi_clean}" -le 9 ]; then
                _psi_num=$((10#$_psi_clean))
                if [ "$_psi_num" -ge 1 ] && [ "$_psi_num" -le "$_psi_max" ]; then
                    printf -v "$_psi_var" '%d' "$_psi_num"
                    return 0
                fi
            fi
        fi
        log_err "编号无效 [1-${_psi_max}]"
    done
}

# 多选 1..max 序号（支持 1, 1,3, 1-4, all, q）；合法时将排序去重 1-based 编号空格分隔写入 $var_name 返回 0，q 取消返回 1，EOF 返回 2
prompt_select_indices() {
    local _psi_var="$1"
    local _psi_prompt="${2:-}"
    local _psi_max="${3:-0}"
    [[ "$_psi_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$_psi_max" =~ ^[1-9][0-9]*$ ]] || return 1

    local _psi_raw="" _psi_rc=0 _psi_norm="" _psi_tok=""
    local _psi_s=0 _psi_e=0 _psi_k=0 _psi_sc="" _psi_ec="" _psi_num=0
    local -a _psi_toks=() _psi_out=()
    local -A _psi_seen=()
    while true; do
        _psi_rc=0
        prompt_read _psi_raw "$_psi_prompt" "" 1 || _psi_rc=$?
        if [ "$_psi_rc" -eq 2 ]; then
            return 2
        elif [ "$_psi_rc" -eq 1 ]; then
            return 1
        fi
        _psi_norm="${_psi_raw//，/,}"
        _psi_norm="${_psi_norm//、/,}"
        _psi_norm="${_psi_norm//；/,}"
        _psi_norm="${_psi_norm//;/,}"
        _psi_norm="${_psi_norm//$'\t'/ }"
        _psi_norm="${_psi_norm//,/ }"
        _psi_toks=()
        read -ra _psi_toks <<< "$_psi_norm" || true
        if [ "${#_psi_toks[@]}" -eq 0 ]; then
            log_err "编号无效 [1-${_psi_max}]"
            continue
        fi
        _psi_seen=()
        local _psi_valid=1
        for _psi_tok in "${_psi_toks[@]}"; do
            if [ "${_psi_tok,,}" = "all" ] || [ "$_psi_tok" = "*" ]; then
                for ((_psi_k = 1; _psi_k <= _psi_max; _psi_k++)); do
                    _psi_seen[$_psi_k]=1
                done
            elif [[ "$_psi_tok" =~ ^0*([1-9][0-9]*)$ ]]; then
                _psi_sc="${BASH_REMATCH[1]}"
                if [ "${#_psi_sc}" -gt 9 ]; then
                    _psi_valid=0
                    break
                fi
                _psi_num=$((10#$_psi_sc))
                if [ "$_psi_num" -lt 1 ] || [ "$_psi_num" -gt "$_psi_max" ]; then
                    _psi_valid=0
                    break
                fi
                _psi_seen[$_psi_num]=1
            elif [[ "$_psi_tok" =~ ^0*([1-9][0-9]*)-0*([1-9][0-9]*)$ ]]; then
                _psi_sc="${BASH_REMATCH[1]}"
                _psi_ec="${BASH_REMATCH[2]}"
                if [ "${#_psi_sc}" -gt 9 ] || [ "${#_psi_ec}" -gt 9 ]; then
                    _psi_valid=0
                    break
                fi
                _psi_s=$((10#$_psi_sc))
                _psi_e=$((10#$_psi_ec))
                if [ "$_psi_s" -lt 1 ] || [ "$_psi_e" -gt "$_psi_max" ] || [ "$_psi_s" -gt "$_psi_e" ]; then
                    _psi_valid=0
                    break
                fi
                for ((_psi_k = _psi_s; _psi_k <= _psi_e; _psi_k++)); do
                    _psi_seen[$_psi_k]=1
                done
            else
                _psi_valid=0
                break
            fi
        done
        if [ "$_psi_valid" -eq 1 ] && [ "${#_psi_seen[@]}" -gt 0 ]; then
            _psi_out=()
            for ((_psi_k = 1; _psi_k <= _psi_max; _psi_k++)); do
                if [ -n "${_psi_seen[$_psi_k]:-}" ]; then
                    _psi_out+=("$_psi_k")
                fi
            done
            printf -v "$_psi_var" '%s' "${_psi_out[*]}"
            return 0
        fi
        log_err "编号无效 [1-${_psi_max}]"
    done
}

# ==================== 规则分类、端口与地址校验辅助 ====================
escape_ere() {
    local s="${1:-}"
    case "$s" in
        *\\*|*.*|*\^*|*\$*|*\**|*+*|*\?*|*\(*|*\)*|*\[*|*\]*|*\{*|*\}*|*\|*) ;;
        *) printf '%s' "$s"; return 0 ;;
    esac
    local out="" i ch len="${#s}"
    for ((i = 0; i < len; i++)); do
        ch="${s:i:1}"
        case "$ch" in
            \\|.|\^|\$|\*|\+|\?|\(|\)|\[|\]|\{|\}|\|) out+="\\${ch}" ;;
            *) out+="$ch" ;;
        esac
    done
    printf '%s' "$out"
}

_semver_cmp() {
    local v1="${1:-0}" v2="${2:-0}"
    v1="${v1#[vV]}"
    v2="${v2#[vV]}"
    local -a a1=() a2=()
    IFS='.' read -ra a1 <<< "$v1" || true
    IFS='.' read -ra a2 <<< "$v2" || true
    local max="${#a1[@]}"
    if [ "${#a2[@]}" -gt "$max" ]; then
        max="${#a2[@]}"
    fi
    local i p1 p2 n1 n2
    for ((i = 0; i < max; i++)); do
        p1="${a1[$i]:-0}"
        p2="${a2[$i]:-0}"
        p1="${p1%%[^0-9]*}"
        p2="${p2%%[^0-9]*}"
        [ -n "$p1" ] || p1="0"
        [ -n "$p2" ] || p2="0"
        n1=$((10#$p1))
        n2=$((10#$p2))
        if [ "$n1" -lt "$n2" ]; then
            printf '%s' "-1"
            return 0
        elif [ "$n1" -gt "$n2" ]; then
            printf '%s' "1"
            return 0
        fi
    done
    printf '%s' "0"
    return 0
}

strip_trailing_slash() {
    local p="${1:-}"
    while [ "${#p}" -gt 1 ] && [[ "$p" == */ ]]; do
        p="${p%/}"
    done
    printf '%s' "$p"
}

normalize_list_input() {
    local val="${1:-}"
    val="${val//,/ }"
    val="${val//，/ }"
    val="${val//、/ }"
    val="${val//;/ }"
    val="${val//；/ }"
    val="${val//$'\t'/ }"
    val="${val//$'\r'/ }"
    val="${val//$'\n'/ }"
    local IFS=$' \t\n'
    local -a toks=()
    read -ra toks <<< "$val" || true
    printf '%s' "${toks[*]:-}"
}

_validate_cron_field() {
    local field="${1:-}"
    local min_v="$2"
    local max_v="$3"
    [ -n "$field" ] || return 1
    [[ "$field" != ,* && "$field" != *, && "$field" != *,,* ]] || return 1

    local -a parts=()
    local part="" base="" step="" a="" b=""
    IFS=',' read -ra parts <<< "$field"
    [ "${#parts[@]}" -gt 0 ] || return 1
    for part in "${parts[@]}"; do
        [ -n "$part" ] || return 1
        step=""
        if [[ "$part" == */* ]]; then
            base="${part%%/*}"
            step="${part#*/}"
            [[ "$step" != */* ]] || return 1
            [[ "$step" =~ ^[1-9][0-9]{0,2}$ ]] || return 1
            [ "$((10#$step))" -le "$max_v" ] || [ "$max_v" -eq 0 ] || return 1
            [ -n "$base" ] || return 1
        else
            base="$part"
        fi

        if [ "$base" = "*" ]; then
            continue
        elif [[ "$base" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]]; then
            a=$((10#${BASH_REMATCH[1]}))
            b=$((10#${BASH_REMATCH[2]}))
            [ "$a" -ge "$min_v" ] && [ "$b" -le "$max_v" ] && [ "$a" -le "$b" ] || return 1
        elif [[ "$base" =~ ^([0-9]{1,2})$ ]]; then
            [ -z "$step" ] || {
                # Vixie cron allows N/step meaning N..max/step
                a=$((10#${BASH_REMATCH[1]}))
                [ "$a" -ge "$min_v" ] && [ "$a" -le "$max_v" ] || return 1
                continue
            }
            a=$((10#${BASH_REMATCH[1]}))
            [ "$a" -ge "$min_v" ] && [ "$a" -le "$max_v" ] || return 1
        else
            return 1
        fi
    done
    return 0
}

validate_cron_schedule() {
    local sched="${1:-}"
    case "$sched" in
        *$'\n'*|*$'\r'*|*[[:cntrl:]]*) return 1 ;;
    esac
    sched="${sched#"${sched%%[![:space:]]*}"}"
    sched="${sched%"${sched##*[![:space:]]}"}"
    [ -n "$sched" ] || return 1
    local -a fields=()
    read -ra fields <<< "$sched"
    [ "${#fields[@]}" -eq 5 ] || return 1
    _validate_cron_field "${fields[0]}" 0 59 || return 1
    _validate_cron_field "${fields[1]}" 0 23 || return 1
    _validate_cron_field "${fields[2]}" 1 31 || return 1
    _validate_cron_field "${fields[3]}" 1 12 || return 1
    _validate_cron_field "${fields[4]}" 0 7  || return 1
    return 0
}

validate_npm_runtime() {
    case "${1:-}" in
        auto|docker|podman|native) return 0 ;;
        *) return 1 ;;
    esac
}

validate_npm_container() {
    local name="${1:-}"
    local runtime="${2:-${NPM_RUNTIME:-}}"
    if [ -z "$name" ]; then
        [ "$runtime" = "native" ] && return 0
        return 1
    fi
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]
}

_normalize_check_path() {
    local raw="${1:-}"
    local p=""
    p="$(strip_trailing_slash "$raw")"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\//\/}"
    done
    p="$(strip_trailing_slash "$p")"
    printf '%s' "$p"
}

_canonicalize_check_path() {
    local norm="$1"
    local resolved=""
    if command -v realpath >/dev/null 2>&1; then
        resolved="$(realpath -m -- "$norm" 2>/dev/null || true)"
    fi
    if [ -z "$resolved" ] && command -v readlink >/dev/null 2>&1; then
        resolved="$(readlink -m -- "$norm" 2>/dev/null || true)"
    fi
    if [ -n "$resolved" ]; then
        _normalize_check_path "$resolved"
    else
        printf '%s' "$norm"
    fi
}

_is_forbidden_system_path() {
    local p="$1"
    case "$p" in
        /|/etc|/usr|/var|/bin|/sbin|/lib|/lib64|/boot|/root|/home|/opt|/tmp|/proc|/sys|/dev|/run|\
        /usr/local|/usr/local/bin|/usr/local/sbin|/usr/local/lib*|/usr/local/share*|/usr/local/include*|\
        /usr/bin|/usr/bin/*|/usr/sbin|/usr/sbin/*|/usr/lib*|/usr/share*|/usr/include*|\
        /bin/*|/sbin/*|/lib/*|/lib64/*|/boot/*|/proc/*|/sys/*|/dev/*|\
        /var/lib|/var/log|/var/log/*|/var/run|/var/run/*|/var/tmp|/var/spool|/var/spool/*|/run/*|\
        /etc/systemd|/etc/systemd/*|/etc/sysctl.d|/etc/sysctl.d/*|/etc/sysctl.conf|\
        /etc/ssh|/etc/ssh/*|/etc/pam.d|/etc/pam.d/*|/etc/pam.conf|\
        /etc/cron*|/etc/sudoers*|/etc/security*|/etc/shadow*|/etc/passwd*|/etc/group*|/etc/gshadow*|\
        /etc/init*|/etc/profile*|/etc/bash*|/etc/ld.so*)
            return 0
            ;;
    esac
    # 拦截 /root 下除默认旧版迁移目录 /root/geoip 之外的所有敏感子路径（如 /root/.ssh、/root/.bashrc 等）
    if [[ "$p" == /root/* ]] && [ "$p" != "/root/geoip" ]; then
        return 0
    fi
    return 1
}

validate_safe_path() {
    local raw="${1:-}"
    [ -n "$raw" ] || return 1
    case "$raw" in
        *$'\n'*|*$'\r'*|*[[:cntrl:]]*) return 1 ;;
    esac
    [[ "$raw" == /* ]] || return 1
    local p="" real_p=""
    p="$(_normalize_check_path "$raw")"
    case "$p" in
        */..|*/../*|*/.|*/./*) return 1 ;;
    esac
    [[ "$p" =~ ^/.+ ]] || return 1
    _is_forbidden_system_path "$p" && return 1
    real_p="$(_canonicalize_check_path "$p")"
    [[ "$real_p" =~ ^/.+ ]] || return 1
    _is_forbidden_system_path "$real_p" && return 1
    return 0
}

validate_npm_out_dir() {
    local raw="${1:-}"
    validate_safe_path "$raw" || return 1
    local p="" real_p="" setip_clean="" cache_clean=""
    p="$(_normalize_check_path "$raw")"
    real_p="$(_canonicalize_check_path "$p")"
    setip_clean="$(_canonicalize_check_path "$(_normalize_check_path "${SETIP_DIR:-/opt/geoip}")")"
    cache_clean="$(_canonicalize_check_path "$(_normalize_check_path "${CACHE_DIR:-/opt/geoip/cache}")")"
    local check_p=""
    for check_p in "$p" "$real_p"; do
        if [ "$check_p" = "$setip_clean" ] || [ "$check_p" = "$cache_clean" ]; then
            return 1
        fi
        case "$check_p" in
            /root/*|/usr/*|/etc/nginx|/etc/nginx/conf.d|/etc/nginx/sites-enabled|/etc/nginx/sites-available|/etc/nginx/modules-enabled|\
            */nginx/proxy_host|*/nginx/proxy_host/*|*/nginx/redirection_host|*/nginx/dead_host|*/nginx/stream|*/nginx/custom|\
            */custom_nginx|*/openresty/conf/conf.d|*/nginx/conf/conf.d|\
            /www/server/panel/vhost/nginx|/www/server/nginx/conf)
                return 1
                ;;
        esac
    done
    return 0
}

validate_include_prefix() {
    local raw="${1:-}"
    [ -n "$raw" ] || return 1
    [[ "$raw" == /* ]] || return 1
    case "$raw" in
        *[[:cntrl:]]*|*[[:space:]]*|*$'\r'*|*$'\n'*|*'"'*|*"'"*|*";"*|*"#"*|*"{"*|*"}"*|*\$*|*\\*|*"*"*|*"?"*|*..*)
            return 1
            ;;
    esac
    local p=""
    p="$(_normalize_check_path "$raw")"
    if [ -z "$p" ] || [ "$p" = "/" ]; then
        return 1
    fi
    case "$p" in
        */.|*/./*) return 1 ;;
    esac
    return 0
}

is_valid_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

is_valid_port_or_range() {
    local tok="${1:-}"
    if is_valid_port "$tok"; then
        return 0
    fi
    if [[ "$tok" =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]]; then
        local s="${BASH_REMATCH[1]}"
        local e="${BASH_REMATCH[2]}"
        if [ "$s" -ge 1 ] && [ "$e" -le 65535 ] && [ "$s" -le "$e" ]; then
            return 0
        fi
    fi
    return 1
}

_parse_port_spec_bounds() {
    local _ppsb_spec="${1:-}"
    local _ppsb_svar="${2:-}"
    local _ppsb_evar="${3:-}"
    [[ "$_ppsb_svar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$_ppsb_evar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    local _ppsb_s=0 _ppsb_e=0
    if is_valid_port "$_ppsb_spec"; then
        _ppsb_s="$_ppsb_spec"
        _ppsb_e="$_ppsb_spec"
    elif [[ "$_ppsb_spec" =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]]; then
        _ppsb_s="${BASH_REMATCH[1]}"
        _ppsb_e="${BASH_REMATCH[2]}"
        if [ "$_ppsb_s" -lt 1 ] || [ "$_ppsb_e" -gt 65535 ] || [ "$_ppsb_s" -gt "$_ppsb_e" ]; then
            return 1
        fi
    else
        return 1
    fi
    printf -v "$_ppsb_svar" '%d' "$_ppsb_s"
    printf -v "$_ppsb_evar" '%d' "$_ppsb_e"
    return 0
}

_ports_overlap() {
    local _po_a1=0 _po_a2=0 _po_b1=0 _po_b2=0
    _parse_port_spec_bounds "${1:-}" _po_a1 _po_a2 || return 1
    _parse_port_spec_bounds "${2:-}" _po_b1 _po_b2 || return 1
    [ "$_po_a1" -le "$_po_b2" ] && [ "$_po_b1" -le "$_po_a2" ]
}

is_port_target() {
    local target
    target="$(normalize_list_input "${1:-}")"
    local -a toks=()
    local t
    IFS=' ' read -ra toks <<< "$target" || true
    [ "${#toks[@]}" -eq 0 ] && return 1
    for t in "${toks[@]}"; do
        if ! is_valid_port_or_range "$t"; then
            return 1
        fi
    done
    return 0
}

normalize_port_list() {
    local norm
    norm="$(normalize_list_input "${1:-}")"
    is_port_target "$norm" || return 1
    printf '%s' "$norm"
}

is_valid_npm_group_name() {
    local name="${1:-}"
    [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || return 1
    [[ "$name" =~ [A-Za-z] ]] || return 1
    if is_port_target "$name"; then
        return 1
    fi
    case "${name,,}" in
        china|cn|allow|cloudflare-realip)
            return 1
            ;;
    esac
    if [ -n "${PROV_SHORT_TO_CODE[${name,,}]:-}" ] || [ -n "${PROV_CODE_TO_SHORT[${name,,}]:-}" ]; then
        return 1
    fi
    return 0
}

_validate_extra_allow_v6() {
    local tok="${1:-}"
    local ip_part="" prefix_part="128"
    if [[ "$tok" == */* ]]; then
        if [[ "$tok" == */*/* ]]; then
            log_err "无效的 IP/CIDR: ${tok}"
            return 1
        fi
        ip_part="${tok%%/*}"
        prefix_part="${tok#*/}"
        if [ "$prefix_part" = "0" ]; then
            log_err "EXTRA_ALLOW 禁止配置 /0 全网放行网段: ${tok}"
            return 1
        fi
        if ! [[ "$prefix_part" =~ ^[1-9][0-9]*$ ]] || [ "$prefix_part" -gt 128 ]; then
            log_err "无效的 IPv6 CIDR 掩码长度 (须为 1-128): ${tok}"
            return 1
        fi
    else
        ip_part="$tok"
    fi

    if [ -z "$ip_part" ] || ! [[ "$ip_part" =~ ^[0-9A-Fa-f:.]+$ ]] || [[ "$ip_part" == *:::* ]]; then
        log_err "无效的 IPv6 地址/网段: ${tok}"
        return 1
    fi
    if [[ "$ip_part" == :* && "$ip_part" != ::* ]] || [[ "$ip_part" == *: && "$ip_part" != *:: ]]; then
        log_err "无效的 IPv6 地址/网段: ${tok}"
        return 1
    fi

    local left="" right="" has_dcolon=0
    if [[ "$ip_part" == *::* ]]; then
        has_dcolon=1
        left="${ip_part%%::*}"
        right="${ip_part#*::}"
        if [[ "$right" == *::* ]]; then
            log_err "无效的 IPv6 地址/网段: ${tok}"
            return 1
        fi
    else
        left="$ip_part"
    fi

    local -a lparts=() rparts=()
    if [ -n "$left" ]; then
        IFS=':' read -ra lparts <<< "${left}:_END_" || { log_err "无效的 IPv6 地址/网段: ${tok}"; return 1; }
        unset 'lparts[${#lparts[@]}-1]'
    fi
    if [ -n "$right" ]; then
        IFS=':' read -ra rparts <<< "${right}:_END_" || { log_err "无效的 IPv6 地址/网段: ${tok}"; return 1; }
        unset 'rparts[${#rparts[@]}-1]'
    fi

    local -a lhex=() rhex=()
    local i tval o1=0 o2=0 o3=0 o4=0
    local lcount="${#lparts[@]}" rcount="${#rparts[@]}"
    for ((i = 0; i < lcount; i++)); do
        tval="${lparts[$i]}"
        if [ -z "$tval" ]; then
            log_err "无效的 IPv6 地址/网段: ${tok}"
            return 1
        fi
        if [[ "$tval" == *.* ]]; then
            if [ "$has_dcolon" -ne 0 ] || [ "$i" -ne $((lcount - 1)) ] || ! is_ipv4_addr "$tval"; then
                log_err "无效的 IPv6 地址/网段: ${tok}"
                return 1
            fi
            IFS='.' read -r o1 o2 o3 o4 <<< "$tval"
            lhex+=($(( (10#$o1 << 8) | 10#$o2 )) $(( (10#$o3 << 8) | 10#$o4 )))
        elif [[ "$tval" =~ ^[0-9A-Fa-f]{1,4}$ ]]; then
            lhex+=($((16#$tval)))
        else
            log_err "无效的 IPv6 地址/网段: ${tok}"
            return 1
        fi
    done
    for ((i = 0; i < rcount; i++)); do
        tval="${rparts[$i]}"
        if [ -z "$tval" ]; then
            log_err "无效的 IPv6 地址/网段: ${tok}"
            return 1
        fi
        if [[ "$tval" == *.* ]]; then
            if [ "$i" -ne $((rcount - 1)) ] || ! is_ipv4_addr "$tval"; then
                log_err "无效的 IPv6 地址/网段: ${tok}"
                return 1
            fi
            IFS='.' read -r o1 o2 o3 o4 <<< "$tval"
            rhex+=($(( (10#$o1 << 8) | 10#$o2 )) $(( (10#$o3 << 8) | 10#$o4 )))
        elif [[ "$tval" =~ ^[0-9A-Fa-f]{1,4}$ ]]; then
            rhex+=($((16#$tval)))
        else
            log_err "无效的 IPv6 地址/网段: ${tok}"
            return 1
        fi
    done

    local total=$(( ${#lhex[@]} + ${#rhex[@]} ))
    if [ "$has_dcolon" -eq 1 ]; then
        if [ "$total" -gt 7 ]; then
            log_err "无效的 IPv6 地址/网段: ${tok}"
            return 1
        fi
    elif [ "$total" -ne 8 ]; then
        log_err "无效的 IPv6 地址/网段: ${tok}"
        return 1
    fi

    local zeros=$(( 8 - total ))
    local -a full=()
    for tval in ${lhex[@]+"${lhex[@]}"}; do full+=("$tval"); done
    for ((i = 0; i < zeros; i++)); do full+=(0); done
    for tval in ${rhex[@]+"${rhex[@]}"}; do full+=("$tval"); done

    local -a net_full=()
    local rem="$prefix_part" bits mask all_zero=1
    for ((i = 0; i < 8; i++)); do
        if [ "$rem" -ge 16 ]; then
            bits=16
            rem=$((rem - 16))
        elif [ "$rem" -gt 0 ]; then
            bits="$rem"
            rem=0
        else
            bits=0
        fi
        if [ "$bits" -eq 0 ]; then
            mask=0
        else
            mask=$(( (0xFFFF << (16 - bits)) & 0xFFFF ))
        fi
        tval=$(( full[i] & mask ))
        net_full+=("$tval")
        if [ "$tval" -ne 0 ]; then
            all_zero=0
        fi
    done

    if [ "$all_zero" -eq 1 ]; then
        log_err "EXTRA_ALLOW 不支持未指定 IPv6 地址段: ${tok}"
        return 1
    fi
    local end0="${net_full[0]}"
    if [ "$prefix_part" -lt 16 ]; then
        end0=$(( net_full[0] | ((1 << (16 - prefix_part)) - 1) ))
    fi
    if [ "$end0" -ge 65280 ]; then
        log_err "EXTRA_ALLOW 不支持 IPv6 多播地址段 ff00::/8: ${tok}"
        return 1
    fi
    return 0
}

validate_extra_allow() {
    local val=""
    val="$(normalize_list_input "${1:-}")"
    [ -z "$val" ] && return 0
    local -a toks=()
    local tok="" ip_part="" prefix_part=""
    IFS=' ' read -ra toks <<< "$val" || true
    for tok in ${toks[@]+"${toks[@]}"}; do
        [ -z "$tok" ] && continue
        if [[ "$tok" == *:* ]]; then
            _validate_extra_allow_v6 "$tok" || return 1
            continue
        fi
        if [[ "$tok" == */* ]]; then
            if [[ "$tok" == */*/* ]]; then
                log_err "无效的 IP/CIDR: ${tok}"
                return 1
            fi
            ip_part="${tok%%/*}"
            prefix_part="${tok#*/}"
            if ! is_ipv4_addr "$ip_part"; then
                log_err "无效的 IP/CIDR: ${tok}"
                return 1
            fi
            if [ "$prefix_part" = "0" ]; then
                log_err "EXTRA_ALLOW 禁止配置 /0 全网放行网段: ${tok}"
                return 1
            fi
            if ! [[ "$prefix_part" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; then
                log_err "无效的 CIDR 掩码长度 (须为 1-32): ${tok}"
                return 1
            fi
            if [ "$prefix_part" -lt 8 ]; then
                log_err "EXTRA_ALLOW 禁止配置掩码小于 /8 的超大网段: ${tok}"
                return 1
            fi
        else
            ip_part="$tok"
            prefix_part="32"
            if ! is_ipv4_addr "$ip_part"; then
                log_err "无效的 IP/CIDR: ${tok}"
                return 1
            fi
        fi

        local o1=0 o2=0 o3=0 o4=0
        IFS='.' read -r o1 o2 o3 o4 <<< "$ip_part"
        local ip_int=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
        local mask_int=$(( (0xFFFFFFFF << (32 - prefix_part)) & 0xFFFFFFFF ))
        local net_int=$(( ip_int & mask_int ))
        local bcast_int=$(( net_int | ((~mask_int) & 0xFFFFFFFF) ))
        local net_first=$(( (net_int >> 24) & 0xFF ))
        local bcast_first=$(( (bcast_int >> 24) & 0xFF ))
        if [ "$net_first" -eq 0 ] || [ "$net_first" -ge 224 ] || [ "$bcast_first" -ge 224 ]; then
            log_err "EXTRA_ALLOW 不支持未指定/保留/多播/广播地址段: ${tok}"
            return 1
        fi
    done
    return 0
}

is_ipv4_addr() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets=()
    local o
    read -ra octets <<< "$ip"
    [ "${#octets[@]}" -eq 4 ] || return 1
    for o in "${octets[@]}"; do
        if [ "${#o}" -gt 1 ] && [[ "$o" == 0* ]]; then
            return 1
        fi
        if [ "$o" -lt 0 ] || [ "$o" -gt 255 ]; then
            return 1
        fi
    done
    return 0
}

is_valid_pf_host() {
    local host="${1:-}"
    [ -n "$host" ] || return 1
    if is_ipv4_addr "$host"; then
        local o1=0 o2=0
        IFS='.' read -r o1 o2 _ <<< "$host"
        if [ "$o1" -eq 0 ] || [ "$o1" -eq 127 ] || [ "$o1" -ge 224 ]; then
            return 1
        fi
        if [ "$o1" -eq 169 ] && [ "$o2" -eq 254 ]; then
            return 1
        fi
        return 0
    fi
    if [[ "$host" != *.. ]] && [[ "$host" == *. ]]; then
        host="${host%.}"
    fi
    [ -n "$host" ] || return 1
    [ "${#host}" -le 253 ] || return 1
    [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    [[ "$host" == .* || "$host" == *. || "$host" == *..* ]] && return 1
    local IFS='.'
    local -a labels=()
    local lbl
    read -ra labels <<< "$host"
    [ "${#labels[@]}" -ge 1 ] || return 1
    for lbl in "${labels[@]}"; do
        [ "${#lbl}" -ge 1 ] && [ "${#lbl}" -le 63 ] || return 1
        [[ "$lbl" =~ ^[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?$ ]] || return 1
    done
    local last_lbl="${labels[${#labels[@]}-1]}"
    [[ "$last_lbl" =~ [A-Za-z] ]] || return 1
    return 0
}

_parse_fw_rule() {
    local __pfr_raw="${1:-}"
    local __pfr_cvar="${2:-}"
    local __pfr_tvar="${3:-}"
    local __pfr_svar="${4:-}"
    [[ "$__pfr_cvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__pfr_tvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__pfr_svar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    _trim_var __pfr_raw
    [ -n "$__pfr_raw" ] || return 1
    [[ "$__pfr_raw" != \#* ]] || return 1

    local -a __pfr_parts=()
    IFS='|' read -ra __pfr_parts <<< "${__pfr_raw}|_SETIP_END_" || return 1
    local __pfr_n=$(( ${#__pfr_parts[@]} - 1 ))
    if [ "$__pfr_n" -ne 2 ] && [ "$__pfr_n" -ne 3 ]; then
        return 1
    fi
    local __pfr_codes="${__pfr_parts[0]}"
    local __pfr_target="${__pfr_parts[1]}"
    local __pfr_state="on"
    _trim_var __pfr_codes
    _trim_var __pfr_target
    [ -n "$__pfr_codes" ] && [ -n "$__pfr_target" ] || return 1
    if [ "$__pfr_n" -eq 3 ]; then
        __pfr_state="${__pfr_parts[2]}"
        _trim_var __pfr_state
        __pfr_state="${__pfr_state,,}"
        case "$__pfr_state" in
            on|off) ;;
            *) return 1 ;;
        esac
    fi
    printf -v "$__pfr_cvar" '%s' "$__pfr_codes"
    printf -v "$__pfr_tvar" '%s' "$__pfr_target"
    printf -v "$__pfr_svar" '%s' "$__pfr_state"
    return 0
}

_format_fw_rule() {
    local codes="${1:-}"
    local target="${2:-}"
    local state="${3:-on}"
    state="${state,,}"
    if [ "$state" = "off" ]; then
        printf '%s|%s|off' "$codes" "$target"
    else
        printf '%s|%s' "$codes" "$target"
    fi
}

_parse_pf_rule() {
    local __ppr_raw="${1:-}"
    local __ppr_lvar="${2:-}"
    local __ppr_hvar="${3:-}"
    local __ppr_tvar="${4:-}"
    local __ppr_pvar="${5:-}"
    local __ppr_nvar="${6:-}"
    local __ppr_svar="${7:-}"
    [[ "$__ppr_lvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__ppr_hvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__ppr_tvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__ppr_pvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__ppr_nvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$__ppr_svar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    _trim_var __ppr_raw
    [ -n "$__ppr_raw" ] || return 1
    [[ "$__ppr_raw" != \#* ]] || return 1

    local -a __ppr_parts=()
    IFS='|' read -ra __ppr_parts <<< "${__ppr_raw}|_SETIP_END_" || return 1
    local __ppr_n=$(( ${#__ppr_parts[@]} - 1 ))
    if [ "$__ppr_n" -lt 4 ] || [ "$__ppr_n" -gt 6 ]; then
        return 1
    fi
    local __ppr_lport="${__ppr_parts[0]}"
    local __ppr_thost="${__ppr_parts[1]}"
    local __ppr_tport="${__ppr_parts[2]}"
    local __ppr_proto="${__ppr_parts[3]}"
    local __ppr_label=""
    local __ppr_state="on"
    _trim_var __ppr_lport
    _trim_var __ppr_thost
    _trim_var __ppr_tport
    _trim_var __ppr_proto
    __ppr_proto="${__ppr_proto,,}"
    [ -n "$__ppr_lport" ] && [ -n "$__ppr_thost" ] && [ -n "$__ppr_tport" ] && [ -n "$__ppr_proto" ] || return 1
    if [ "$__ppr_n" -ge 5 ]; then
        __ppr_label="${__ppr_parts[4]}"
        _trim_var __ppr_label
    fi
    if [ "$__ppr_n" -eq 6 ]; then
        __ppr_state="${__ppr_parts[5]}"
        _trim_var __ppr_state
        __ppr_state="${__ppr_state,,}"
        case "$__ppr_state" in
            on|off) ;;
            *) return 1 ;;
        esac
    fi
    printf -v "$__ppr_lvar" '%s' "$__ppr_lport"
    printf -v "$__ppr_hvar" '%s' "$__ppr_thost"
    printf -v "$__ppr_tvar" '%s' "$__ppr_tport"
    printf -v "$__ppr_pvar" '%s' "$__ppr_proto"
    printf -v "$__ppr_nvar" '%s' "$__ppr_label"
    printf -v "$__ppr_svar" '%s' "$__ppr_state"
    return 0
}

_format_pf_rule() {
    local lport="${1:-}"
    local thost="${2:-}"
    local tport="${3:-}"
    local proto="${4:-}"
    local label="${5:-}"
    local state="${6:-on}"
    state="${state,,}"
    if [ "$state" = "off" ]; then
        printf '%s|%s|%s|%s|%s|off' "$lport" "$thost" "$tport" "$proto" "$label"
    else
        printf '%s|%s|%s|%s|%s' "$lport" "$thost" "$tport" "$proto" "$label"
    fi
}

# 检查某端口是否已在现有活跃防火墙规则中存在（可选跳过索引 skip_idx）
port_exists_in_rules() {
    local check_port="$1"
    local skip_idx="${2:--1}"
    local norm_check="" cp=""
    norm_check="$(normalize_list_input "$check_port")"
    local -a check_toks=()
    IFS=' ' read -ra check_toks <<< "$norm_check" || true
    [ "${#check_toks[@]}" -gt 0 ] || return 1

    local i r _codes="" target="" state="" norm_target="" t=""
    local -a toks=()
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        [ "$i" -eq "$skip_idx" ] && continue
        r="${RULES[$i]}"
        _parse_fw_rule "$r" _codes target state || continue
        [ "$state" = "off" ] && continue
        if is_port_target "$target"; then
            norm_target="$(normalize_list_input "$target")"
            IFS=' ' read -ra toks <<< "$norm_target" || true
            for t in ${toks[@]+"${toks[@]}"}; do
                for cp in "${check_toks[@]}"; do
                    if _ports_overlap "$t" "$cp" || [ "$t" = "$cp" ]; then
                        return 0
                    fi
                done
            done
        fi
    done
    return 1
}

# 从所有防火墙规则中移除指定端口（如 443 切换为 NPM 模式，或联动删除转发端口限制；保留规则状态）
remove_port_from_fw_rules() {
    local rm_port="${1:-}"
    local norm_rm=""
    norm_rm="$(normalize_list_input "$rm_port")"
    local -a rm_toks=()
    local IFS=' '
    read -ra rm_toks <<< "$norm_rm" || true
    [ "${#rm_toks[@]}" -gt 0 ] || return 0

    local -a new_rules=()
    local r codes="" target="" state="" norm_target="" t="" rp="" piece=""
    local -a toks=() kept=() pieces=() next_pieces=()
    local t1=0 t2=0 r1=0 r2=0 l_end=0 r_start=0
    for r in ${RULES[@]+"${RULES[@]}"}; do
        if _parse_fw_rule "$r" codes target state; then
            if is_port_target "$target"; then
                norm_target="$(normalize_list_input "$target")"
                IFS=' ' read -ra toks <<< "$norm_target" || true
                kept=()
                for t in ${toks[@]+"${toks[@]}"}; do
                    pieces=("$t")
                    for rp in "${rm_toks[@]}"; do
                        next_pieces=()
                        for piece in ${pieces[@]+"${pieces[@]}"}; do
                            if _ports_overlap "$piece" "$rp"; then
                                if _parse_port_spec_bounds "$piece" t1 t2 && _parse_port_spec_bounds "$rp" r1 r2; then
                                    if [ "$t1" -lt "$r1" ]; then
                                        l_end=$((r1 - 1))
                                        if [ "$t1" -eq "$l_end" ]; then
                                            next_pieces+=("$t1")
                                        else
                                            next_pieces+=("${t1}-${l_end}")
                                        fi
                                    fi
                                    if [ "$r2" -lt "$t2" ]; then
                                        r_start=$((r2 + 1))
                                        if [ "$r_start" -eq "$t2" ]; then
                                            next_pieces+=("$r_start")
                                        else
                                            next_pieces+=("${r_start}-${t2}")
                                        fi
                                    fi
                                fi
                            elif [ "$piece" != "$rp" ]; then
                                next_pieces+=("$piece")
                            fi
                        done
                        pieces=()
                        if [ "${#next_pieces[@]}" -gt 0 ]; then
                            pieces=("${next_pieces[@]}")
                        fi
                        [ "${#pieces[@]}" -eq 0 ] && break
                    done
                    if [ "${#pieces[@]}" -gt 0 ]; then
                        kept+=("${pieces[@]}")
                    fi
                done
                if [ "${#kept[@]}" -gt 0 ]; then
                    local IFS=' '
                    new_rules+=("$(_format_fw_rule "$codes" "${kept[*]}" "$state")")
                fi
            else
                new_rules+=("$(_format_fw_rule "$codes" "$target" "$state")")
            fi
        else
            new_rules+=("$r")
        fi
    done
    RULES=()
    if [ "${#new_rules[@]}" -gt 0 ]; then
        RULES=("${new_rules[@]}")
    fi
    return 0
}

# 按监听端口与协议检查活跃端口转发规则冲突（可选跳过索引 skip_idx）
# tcp 与 tcp/both 冲突；udp 与 udp/both 冲突；both 与任意重叠端口规则冲突
pf_port_proto_exists() {
    local check_port="${1:-}"
    local check_proto="${2:-both}"
    local skip_idx="${3:--1}"
    check_proto="${check_proto,,}"
    local i r lport="" _thost="" _tport="" proto="" _label="" state=""
    for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
        [ "$i" -eq "$skip_idx" ] && continue
        r="${PF_RULES[$i]}"
        [ -z "$r" ] && continue
        _parse_pf_rule "$r" lport _thost _tport proto _label state || continue
        [ "$state" = "off" ] && continue
        proto="${proto:-both}"
        proto="${proto,,}"
        if ! _ports_overlap "$lport" "$check_port"; then
            continue
        fi
        case "$check_proto" in
            tcp)
                if [ "$proto" = "tcp" ] || [ "$proto" = "both" ]; then
                    return 0
                fi
                ;;
            udp)
                if [ "$proto" = "udp" ] || [ "$proto" = "both" ]; then
                    return 0
                fi
                ;;
            both|*)
                return 0
                ;;
        esac
    done
    return 1
}

# 检查监听端口是否已在现有端口转发规则中存在（可选跳过索引 skip_idx，兼容保留）
pf_port_exists() {
    pf_port_proto_exists "${1:-}" "both" "${2:--1}"
}

# 检测 SSH 客户端环境变量（当 sudo/su 清除 SSH_CONNECTION/SSH_CLIENT 时从祖先进程只读回溯）
# 若找到则输出 "SSH_CONNECTION=<val>" 或 "SSH_CLIENT=<val>" 并返回 0，否则返回 1
detect_ssh_client_env() {
    if [ -n "${SSH_CONNECTION:-}" ]; then
        printf 'SSH_CONNECTION=%s\n' "$SSH_CONNECTION"
        return 0
    fi
    if [ -n "${SSH_CLIENT:-}" ]; then
        printf 'SSH_CLIENT=%s\n' "$SSH_CLIENT"
        return 0
    fi
    if [ "${SETIP_SKIP_PROC_SSH:-0}" = "1" ]; then
        return 1
    fi

    local p="${PPID:-}" depth=0 line ppid found_conn="" found_cli=""
    while [ -n "$p" ] && [[ "$p" =~ ^[1-9][0-9]*$ ]] && [ "$p" -gt 1 ] && [ "$depth" -lt 16 ]; do
        depth=$((depth + 1))
        if [ -r "/proc/${p}/environ" ]; then
            while IFS= read -r -d '' line || [ -n "$line" ]; do
                case "$line" in
                    SSH_CONNECTION=*)
                        if [ -z "$found_conn" ] && [ -n "${line#SSH_CONNECTION=}" ]; then
                            found_conn="${line//$'\r'/}"
                            found_conn="${found_conn%%$'\n'*}"
                        fi
                        ;;
                    SSH_CLIENT=*)
                        if [ -z "$found_cli" ] && [ -n "${line#SSH_CLIENT=}" ]; then
                            found_cli="${line//$'\r'/}"
                            found_cli="${found_cli%%$'\n'*}"
                        fi
                        ;;
                esac
            done 2>/dev/null < "/proc/${p}/environ" || true
            if [ -n "$found_conn" ]; then
                printf '%s\n' "$found_conn"
                return 0
            fi
            if [ -n "$found_cli" ]; then
                printf '%s\n' "$found_cli"
                return 0
            fi
        fi
        ppid=""
        if [ -r "/proc/${p}/status" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                case "$line" in
                    PPid:*)
                        ppid="${line#PPid:}"
                        ppid="${ppid//[[:space:]]/}"
                        break
                        ;;
                esac
            done 2>/dev/null < "/proc/${p}/status" || true
        fi
        if [ -z "$ppid" ] || [ "$ppid" = "$p" ]; then
            break
        fi
        p="$ppid"
    done
    return 1
}

_parse_sshd_directive_port() {
    local raw_line="${1:-}"
    raw_line="${raw_line%$'\r'}"
    raw_line="${raw_line%%#*}"
    raw_line="${raw_line#"${raw_line%%[![:space:]]*}"}"
    [ -n "$raw_line" ] || return 1

    local kw="" rest="" addr_tok="" port_cand=""
    if [[ "$raw_line" =~ ^([A-Za-z]+)[[:space:]=]+(.+)$ ]]; then
        kw="${BASH_REMATCH[1],,}"
        rest="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    rest="${rest#"${rest%%[![:space:]]*}"}"
    addr_tok="${rest%%[[:space:]]*}"
    addr_tok="${addr_tok#\"}"
    addr_tok="${addr_tok%\"}"

    case "$kw" in
        port)
            if [[ "$addr_tok" =~ ^([0-9]+)$ ]]; then
                port_cand="${BASH_REMATCH[1]}"
            fi
            ;;
        listenaddress)
            if [[ "$addr_tok" =~ ^\[[^]]+\]:([0-9]+)$ ]]; then
                port_cand="${BASH_REMATCH[1]}"
            elif [[ "$addr_tok" =~ ^[^:]+:([0-9]+)$ ]]; then
                port_cand="${BASH_REMATCH[1]}"
            fi
            ;;
        *)
            return 1
            ;;
    esac

    if [ -n "$port_cand" ] && is_valid_port "$port_cand"; then
        printf '%s' "$port_cand"
        return 0
    fi
    return 1
}

# 检测当前活跃/配置的 SSH 端口（空格分隔输出，默认回退 22）
detect_ssh_ports() {
    local -a ports=()
    local -A seen=()
    local p line cfg
    local ssh_conn="${SSH_CONNECTION:-}"
    local ssh_cli="${SSH_CLIENT:-}"

    if [ -z "$ssh_conn" ] && [ -z "$ssh_cli" ]; then
        local env_line=""
        env_line="$(detect_ssh_client_env 2>/dev/null || true)"
        case "$env_line" in
            SSH_CONNECTION=*) ssh_conn="${env_line#SSH_CONNECTION=}" ;;
            SSH_CLIENT=*) ssh_cli="${env_line#SSH_CLIENT=}" ;;
        esac
    fi

    if [ -n "$ssh_conn" ]; then
        local -a conn_parts=()
        read -ra conn_parts <<< "$ssh_conn" || true
        if [ "${#conn_parts[@]}" -ge 4 ]; then
            p="${conn_parts[3]}"
            if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                seen[$p]=1
                ports+=("$p")
            fi
        fi
    fi

    if [ -n "$ssh_cli" ]; then
        local -a client_parts=()
        read -ra client_parts <<< "$ssh_cli" || true
        if [ "${#client_parts[@]}" -ge 3 ]; then
            p="${client_parts[2]}"
            if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                seen[$p]=1
                ports+=("$p")
            fi
        fi
    fi

    # 检查 systemd socket 激活模式（Ubuntu 22.10+/Debian ssh.socket，兼容同行多 ListenStream）
    if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        local sock_unit sock_out sock_line sock_tok
        local -a sock_toks=()
        for sock_unit in ssh.socket sshd.socket; do
            if systemctl is-active -q "$sock_unit" 2>/dev/null; then
                sock_out="$(systemctl show -p Listen --value "$sock_unit" 2>/dev/null || true)"
                if [ -n "$sock_out" ]; then
                    while IFS= read -r sock_line || [ -n "$sock_line" ]; do
                        sock_line="${sock_line#Listen=}"
                        sock_toks=()
                        read -ra sock_toks <<< "$sock_line" || true
                        for sock_tok in ${sock_toks[@]+"${sock_toks[@]}"}; do
                            p=""
                            if [[ "$sock_tok" =~ ^([0-9]+)$ ]]; then
                                p="${BASH_REMATCH[1]}"
                            elif [[ "$sock_tok" =~ ^\[[^]]+\]:([0-9]+)$ ]]; then
                                p="${BASH_REMATCH[1]}"
                            elif [[ "$sock_tok" =~ ^[^:()]+:([0-9]+)$ ]]; then
                                p="${BASH_REMATCH[1]}"
                            fi
                            if [ -n "$p" ] && is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                                seen[$p]=1
                                ports+=("$p")
                            fi
                        done
                    done <<< "$sock_out"
                fi
            fi
        done
    fi

    # 检查当前活跃监听的 sshd 套接字（ss -tlnp）
    if command -v ss >/dev/null 2>&1; then
        local ss_out ss_line addr
        ss_out="$(ss -tlnp 2>/dev/null || true)"
        if [ -n "$ss_out" ]; then
            while IFS= read -r ss_line || [ -n "$ss_line" ]; do
                if [[ "$ss_line" == *'"sshd"'* ]] || [[ "$ss_line" == *'"sshd-session"'* ]]; then
                    local -a ss_cols=()
                    read -ra ss_cols <<< "$ss_line" || true
                    case "${ss_cols[0]:-}" in
                        LISTEN) addr="${ss_cols[3]:-}" ;;
                        tcp|tcp6) addr="${ss_cols[4]:-}" ;;
                        *) addr="" ;;
                    esac
                    if [[ "$addr" =~ :([0-9]+)$ ]]; then
                        p="${BASH_REMATCH[1]}"
                        if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                            seen[$p]=1
                            ports+=("$p")
                        fi
                    fi
                fi
            done <<< "$ss_out"
        fi
    fi

    local sshd_out=""
    if [ -z "${SETIP_SSHD_CONFIG:-}" ] && command -v sshd >/dev/null 2>&1; then
        sshd_out="$(sshd -T 2>/dev/null || true)"
        if [ -n "$sshd_out" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                if p="$(_parse_sshd_directive_port "$line")" && [ -z "${seen[$p]:-}" ]; then
                    seen[$p]=1
                    ports+=("$p")
                fi
            done <<< "$sshd_out"
        fi
    fi

    if [ -z "$sshd_out" ]; then
        local sshd_cfg="${SETIP_SSHD_CONFIG:-/etc/ssh/sshd_config}"
        local -a cfg_files=()
        if [ -f "$sshd_cfg" ] && [ -r "$sshd_cfg" ]; then
            cfg_files+=("$sshd_cfg")
        fi
        if [ -d "${sshd_cfg}.d" ]; then
            local subcfg ng_was_set=0
            if shopt -q nullglob; then
                ng_was_set=1
            fi
            shopt -s nullglob
            for subcfg in "${sshd_cfg}.d"/*.conf; do
                [ -f "$subcfg" ] && [ -r "$subcfg" ] && cfg_files+=("$subcfg")
            done
            if [ "$ng_was_set" -eq 0 ]; then
                shopt -u nullglob
            fi
        fi
        for cfg in ${cfg_files[@]+"${cfg_files[@]}"}; do
            while IFS= read -r line || [ -n "$line" ]; do
                if p="$(_parse_sshd_directive_port "$line")" && [ -z "${seen[$p]:-}" ]; then
                    seen[$p]=1
                    ports+=("$p")
                fi
            done < "$cfg"
        done
    fi

    if [ "${#ports[@]}" -eq 0 ]; then
        ports=("22")
    fi

    printf '%s\n' "${ports[*]}"
}

# 在当前 Shell 预热 SSH 端口会话缓存（无参调用，禁止引用位置参数以免触发 SC2119/SC2120）
ensure_ssh_ports_cached() {
    if [ -z "${CACHED_SSH_PORTS:-}" ]; then
        CACHED_SSH_PORTS="$(detect_ssh_ports 2>/dev/null || printf '22')"
        [ -n "$CACHED_SSH_PORTS" ] || CACHED_SSH_PORTS="22"
    fi
}

# 会话级缓存 SSH 端口检测结果（可通过 invalidate_session_caches 清空）
detect_ssh_ports_cached() {
    ensure_ssh_ports_cached
    printf '%s\n' "$CACHED_SSH_PORTS"
}

# ==================== 模块配置指纹与跨会话生效状态 ====================
_hash_stdin_sha256() {
    local out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum)" || return 1
        printf '%s\n' "${out%% *}"
    elif command -v shasum >/dev/null 2>&1; then
        out="$(shasum -a 256)" || return 1
        printf '%s\n' "${out%% *}"
    else
        python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
    fi
}

# 查询 nftables 表状态：返回 0=存在，1=确认不存在，2=nft 缺失或执行失败（如无权限/内核不支持）
_nft_query_table_state() {
    local fam="${1:-}"
    local tbl="${2:-}"
    if [ -z "$fam" ] || [ -z "$tbl" ]; then
        return 1
    fi
    if [ "${_SETIP_NFT_SNAPSHOT_SET:-0}" = "1" ]; then
        if [ "${_SETIP_NFT_SNAPSHOT_ERR:-0}" = "1" ]; then
            return 2
        fi
        [ -n "${_SETIP_NFT_TABLES_SNAPSHOT:-}" ] || return 1
        if grep -qxF -- "table ${fam} ${tbl}" <<< "$_SETIP_NFT_TABLES_SNAPSHOT"; then
            return 0
        fi
        return 1
    fi
    command -v nft >/dev/null 2>&1 || return 2
    local tables_out="" nft_rc=0
    tables_out="$(nft list tables 2>/dev/null)" || nft_rc=$?
    if [ "$nft_rc" -ne 0 ]; then
        return 2
    fi
    [ -n "$tables_out" ] || return 1
    if grep -qxF -- "table ${fam} ${tbl}" <<< "$tables_out"; then
        return 0
    fi
    return 1
}

_nft_table_exists() {
    local rc=0
    _nft_query_table_state "${1:-}" "${2:-}" || rc=$?
    [ "$rc" -eq 0 ]
}

_header_nft_table_exists() {
    _nft_table_exists "${1:-}" "${2:-}"
}

_pause_file_for_module() {
    case "${1:-}" in
        fw) printf '%s' "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" ;;
        pf) printf '%s' "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" ;;
        *) return 1 ;;
    esac
}

_read_pause_until() {
    local pfile="${1:-}"
    [ -f "$pfile" ] && [ -r "$pfile" ] || return 1
    local line="" val=""
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            until=*)
                val="${line#until=}"
                _trim_var val
                break
                ;;
        esac
    done < "$pfile"
    if [ "$val" = "-1" ] || [[ "$val" =~ ^(0|[1-9][0-9]{0,17})$ ]]; then
        printf '%s' "$val"
        return 0
    fi
    return 1
}

_is_module_paused() {
    local pfile="" until=""
    pfile="$(_pause_file_for_module "${1:-}")" || return 1
    [ -f "$pfile" ] || return 1
    if ! until="$(_read_pause_until "$pfile")"; then
        rm -f -- "$pfile" 2>/dev/null || true
        return 1
    fi
    if [ "$until" = "-1" ]; then
        return 0
    fi
    local now=0
    if ! printf -v now '%(%s)T' -1 2>/dev/null || ! [[ "$now" =~ ^[0-9]+$ ]]; then
        now="$(date +%s 2>/dev/null || printf '0')"
    fi
    if [[ "$now" =~ ^[0-9]+$ ]] && [ "$((10#$now))" -ge "$((10#$until))" ]; then
        rm -f -- "$pfile" 2>/dev/null || true
        return 1
    fi
    return 0
}

_get_pause_remaining_str() {
    local mod="${1:-}"
    _is_module_paused "$mod" || return 1
    local pfile="" until=""
    pfile="$(_pause_file_for_module "$mod")" || return 1
    until="$(_read_pause_until "$pfile")" || return 1
    if [ "$until" = "-1" ]; then
        printf '%s' "手动恢复"
        return 0
    fi
    local now=0
    if ! printf -v now '%(%s)T' -1 2>/dev/null || ! [[ "$now" =~ ^[0-9]+$ ]]; then
        now="$(date +%s 2>/dev/null || printf '0')"
    fi
    local rem=$(( 10#$until - 10#$now ))
    [ "$rem" -gt 0 ] || rem=1
    local mins=$(( (rem + 59) / 60 ))
    printf '剩余 %dm' "$mins"
    return 0
}

read_pf_dns_tsv() {
    local with_mtime="${1:-0}"
    [ -s "$PF_DNS_STATE" ] || return 0

    if [ "$with_mtime" = "1" ]; then
        local ts="" mtime_str=""
        ts="$(stat -c '%Y' "$PF_DNS_STATE" 2>/dev/null || stat -f '%m' "$PF_DNS_STATE" 2>/dev/null || true)"
        if [[ "$ts" =~ ^[0-9]+$ ]]; then
            if ! printf -v mtime_str '%(%Y-%m-%d %H:%M:%S)T' "$ts" 2>/dev/null; then
                mtime_str="$ts"
            fi
            printf '__MTIME__\t%s\n' "$mtime_str"
        fi
    fi

    local awk_rc=0
    LC_ALL=C awk '
    BEGIN { state = 0; n = 0; bad = 0; need_end = 0 }
    {
        line = $0
        gsub(/\r/, "", line)
        sub(/^[[:space:]]+/, "", line)
        sub(/[[:space:]]+$/, "", line)
        if (line == "") next
        if (state == 0) {
            if (line == "{}") { state = 2; next }
            if (line == "{") { state = 1; next }
            bad = 1; exit 42
        }
        if (state == 1) {
            if (line == "}") {
                if (need_end == 1) { bad = 1; exit 42 }
                state = 2; next
            }
            if (need_end == 2) { bad = 1; exit 42 }
            if (line ~ /^"[^"\\]*"[[:space:]]*:[[:space:]]*"[^"\\]*"[[:space:]]*,?$/) {
                has_comma = (line ~ /,$/) ? 1 : 0
                need_end = has_comma ? 1 : 2
                sub(/^"/, "", line)
                idx = index(line, "\"")
                k = substr(line, 1, idx - 1)
                rest = substr(line, idx + 1)
                sub(/^[[:space:]]*:[[:space:]]*"/, "", rest)
                sub(/"[[:space:]]*,?$/, "", rest)
                v = rest
                k = tolower(k)
                sub(/\.+$/, "", k)
                gsub(/\t/, " ", v)
                sub(/^[[:space:]]+/, "", v)
                sub(/[[:space:]]+$/, "", v)
                if (k ~ /^[a-z0-9_.-]+$/ && v != "") {
                    out[++n] = k "\t" v
                    next
                }
            }
            bad = 1; exit 42
        }
        bad = 1; exit 42
    }
    END {
        if (bad || state != 2) exit 42
        for (i = 1; i <= n; i++) print out[i]
    }
    ' "$PF_DNS_STATE" 2>/dev/null || awk_rc=$?

    if [ "$awk_rc" -eq 0 ]; then
        return 0
    fi

    PF_DNS_FILE="$PF_DNS_STATE" python3 - <<'PY' 2>/dev/null || true
import json, os, re
p = os.environ["PF_DNS_FILE"]
key_re = re.compile(r"^[a-z0-9_.-]+$")
try:
    with open(p, encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        for k, v in data.items():
            if isinstance(k, str) and isinstance(v, str):
                nk = k.strip().rstrip(".").lower()
                nv = v.replace("\t", " ").replace("\r", "").replace("\n", "").strip()
                if nk and nv and key_re.fullmatch(nk):
                    print(f"{nk}\t{nv}")
except Exception:
    pass
PY
}

declare -gA NFT_FW_PORT_COUNTERS=()
declare -gA NFT_PF_RULE_COUNTERS=()

refresh_nft_rule_counters() {
    NFT_FW_PORT_COUNTERS=()
    NFT_PF_RULE_COUNTERS=()
    command -v nft >/dev/null 2>&1 || return 0

    local k="" v=""
    if _nft_table_exists inet "$NFT_TABLE"; then
        while IFS=$'\t' read -r k v || [ -n "$k" ]; do
            [ -n "$k" ] && NFT_FW_PORT_COUNTERS["$k"]="$v"
        done < <(
            nft list table inet "$NFT_TABLE" 2>/dev/null | LC_ALL=C awk '
            function fmt_pkts(p) {
                if (p >= 1000000) return sprintf("%.1fM", p / 1000000.0)
                if (p >= 1000) return sprintf("%.1fK", p / 1000.0)
                return sprintf("%d", p)
            }
            function fmt_bytes(b) {
                if (b >= 1073741824) return sprintf("%.2f GB", b / 1073741824.0)
                if (b >= 1048576) return sprintf("%.1f MB", b / 1048576.0)
                if (b >= 1024) return sprintf("%.1f KB", b / 1024.0)
                return sprintf("%d B", b)
            }
            /counter packets [0-9]+ bytes [0-9]+/ && /dport / && !/meta nfproto ipv6/ && /(tcp|udp) dport / {
                line = $0
                if (!match(line, /counter packets [0-9]+ bytes [0-9]+/)) next
                cpart = substr(line, RSTART, RLENGTH)
                split(cpart, ca, " ")
                pkts = ca[3] + 0
                bytes = ca[5] + 0
                pos = index(line, " dport ")
                if (pos <= 0) next
                rest = substr(line, pos + 7)
                if (substr(rest, 1, 1) == "{") {
                    endb = index(rest, "}")
                    if (endb <= 1) next
                    dpart = substr(rest, 2, endb - 2)
                } else {
                    sp = index(rest, " ")
                    dpart = (sp > 0 ? substr(rest, 1, sp - 1) : rest)
                }
                gsub(/[ \t]/, "", dpart)
                n = split(dpart, pts, ",")
                for (i = 1; i <= n; i++) {
                    p = pts[i]
                    if (p ~ /^[0-9]+(-[0-9]+)?$/) {
                        pkts_map[p] += pkts
                        bytes_map[p] += bytes
                        ports[p] = 1
                    }
                }
            }
            END {
                for (p in ports) {
                    printf "%s\t%s pkts / %s\n", p, fmt_pkts(pkts_map[p]), fmt_bytes(bytes_map[p])
                }
            }
            ' || true
        )
    fi

    if _nft_table_exists ip "$PF_NFT_TABLE"; then
        while IFS=$'\t' read -r k v || [ -n "$k" ]; do
            [ -n "$k" ] && NFT_PF_RULE_COUNTERS["$k"]="$v"
        done < <(
            nft list table ip "$PF_NFT_TABLE" 2>/dev/null | LC_ALL=C awk '
            function fmt_pkts(p) {
                if (p >= 1000000) return sprintf("%.1fM", p / 1000000.0)
                if (p >= 1000) return sprintf("%.1fK", p / 1000.0)
                return sprintf("%d", p)
            }
            function fmt_bytes(b) {
                if (b >= 1073741824) return sprintf("%.2f GB", b / 1073741824.0)
                if (b >= 1048576) return sprintf("%.1f MB", b / 1048576.0)
                if (b >= 1024) return sprintf("%.1f KB", b / 1024.0)
                return sprintf("%d B", b)
            }
            /counter packets [0-9]+ bytes [0-9]+/ && /dnat / && /(tcp|udp) dport / {
                line = $0
                if (!match(line, /counter packets [0-9]+ bytes [0-9]+/)) next
                cpart = substr(line, RSTART, RLENGTH)
                split(cpart, ca, " ")
                pkts = ca[3] + 0
                bytes = ca[5] + 0
                proto = ""
                if (line ~ /tcp dport /) proto = "tcp"
                else if (line ~ /udp dport /) proto = "udp"
                if (proto == "") next
                pos = index(line, proto " dport ")
                if (pos <= 0) next
                rest = substr(line, pos + length(proto) + 7)
                sp = index(rest, " ")
                lport = (sp > 0 ? substr(rest, 1, sp - 1) : rest)
                if (lport ~ /^[0-9]+(-[0-9]+)?$/) {
                    pkts_map[lport, proto] += pkts
                    bytes_map[lport, proto] += bytes
                    lports[lport] = 1
                }
            }
            END {
                for (lp in lports) {
                    has_tcp = ((lp, "tcp") in pkts_map)
                    has_udp = ((lp, "udp") in pkts_map)
                    if (has_tcp) {
                        printf "%s/tcp\t%s pkts / %s\n", lp, fmt_pkts(pkts_map[lp, "tcp"]), fmt_bytes(bytes_map[lp, "tcp"])
                    }
                    if (has_udp) {
                        printf "%s/udp\t%s pkts / %s\n", lp, fmt_pkts(pkts_map[lp, "udp"]), fmt_bytes(bytes_map[lp, "udp"])
                    }
                    if (has_tcp && has_udp) {
                        tp = pkts_map[lp, "tcp"] + pkts_map[lp, "udp"]
                        tb = bytes_map[lp, "tcp"] + bytes_map[lp, "udp"]
                        printf "%s/both\t%s pkts / %s\n", lp, fmt_pkts(tp), fmt_bytes(tb)
                    }
                }
            }
            ' || true
        )
    fi
    return 0
}

_has_fw_port_rules() {
    local r="" _codes="" target="" state=""
    for r in ${RULES[@]+"${RULES[@]}"}; do
        _parse_fw_rule "$r" _codes target state || continue
        [ "$state" = "off" ] && continue
        if is_port_target "$target"; then
            return 0
        fi
    done
    return 1
}

_has_pf_rules() {
    local r="" _lport="" _thost="" _tport="" _proto="" _label="" state=""
    for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        _parse_pf_rule "$r" _lport _thost _tport _proto _label state || continue
        [ "$state" = "off" ] && continue
        return 0
    done
    return 1
}

compute_module_hash() {
    local mod="${1:-}"
    local payload="" r codes="" target="" state="" norm_extra
    local lport="" thost="" tport="" proto="" label=""
    norm_extra="$(normalize_list_input "${EXTRA_ALLOW:-}")"
    case "$mod" in
        fw)
            payload="$(
                printf 'v1|fw\n'
                printf 'ENABLE_FW=%s\n' "${ENABLE_FW:-}"
                printf 'LOCAL_ALLOW=%s\n' "${LOCAL_ALLOW:-}"
                printf 'IPV6_MODE=%s\n' "${IPV6_MODE:-}"
                printf 'EXTRA_ALLOW=%s\n' "$norm_extra"
                for r in ${RULES[@]+"${RULES[@]}"}; do
                    _parse_fw_rule "$r" codes target state || continue
                    [ "$state" = "off" ] && continue
                    if is_port_target "$target"; then
                        printf 'RULE=%s|%s\n' "$codes" "$(normalize_list_input "$target")"
                    fi
                done
            )"
            ;;
        pf)
            payload="$(
                printf 'v1|pf\n'
                printf 'ENABLE_PF=%s\n' "${ENABLE_PF:-}"
                for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
                    _parse_pf_rule "$r" lport thost tport proto label state || continue
                    [ "$state" = "off" ] && continue
                    printf 'PF=%s\n' "$(_format_pf_rule "$lport" "$thost" "$tport" "$proto" "$label" "$state")"
                done
            )"
            ;;
        npm)
            payload="$(
                printf 'v1|npm\n'
                printf 'ENABLE_NPM=%s\n' "${ENABLE_NPM:-}"
                printf 'NPM_RUNTIME=%s\n' "${NPM_RUNTIME:-}"
                printf 'NPM_CONTAINER=%s\n' "${NPM_CONTAINER:-}"
                printf 'NPM_OUT_DIR=%s\n' "$(strip_trailing_slash "${NPM_OUT_DIR:-}")"
                printf 'NPM_INCLUDE_PREFIX=%s\n' "$(strip_trailing_slash "${NPM_INCLUDE_PREFIX:-}")"
                printf 'NPM_ALL_PROVINCES=%s\n' "${NPM_ALL_PROVINCES:-}"
                printf 'EXTRA_ALLOW=%s\n' "$norm_extra"
                for r in ${RULES[@]+"${RULES[@]}"}; do
                    _parse_fw_rule "$r" codes target state || continue
                    [ "$state" = "off" ] && continue
                    if ! is_port_target "$target"; then
                        printf 'NPM=%s|%s\n' "$codes" "$target"
                    fi
                done
            )"
            ;;
        *)
            return 1
            ;;
    esac
    printf '%s\n' "$payload" | _hash_stdin_sha256
}

_manifest_generated_at() {
    local _mga_file="${1:-}"
    [ -f "$_mga_file" ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "$_mga_file" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(1)
ts = data.get("generated_at")
if not isinstance(ts, str) or not ts.strip():
    sys.exit(1)
print(ts.strip())
PY
}

compute_cache_fingerprint() {
    local eff_url="${RUNTIME_BASE_URL:-${BASE_URL:-}}"
    eff_url="${eff_url%/}"
    if [ ! -d "$CACHE_DIR" ]; then
        printf 'empty|%s\n' "$eff_url" | _hash_stdin_sha256
        return 0
    fi
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a cfiles=("${CACHE_DIR%/}"/*.txt)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    if [ "${#cfiles[@]}" -eq 0 ]; then
        printf 'empty|%s\n' "$eff_url" | _hash_stdin_sha256
        return 0
    fi
    {
        printf 'url=%s\n' "$eff_url"
        if command -v sha256sum >/dev/null 2>&1; then
            LC_ALL=C sha256sum "${cfiles[@]}" 2>/dev/null | sed 's|  .*/|  |' | LC_ALL=C sort
        else
            python3 - "${cfiles[@]}" <<'PY'
import hashlib, os, sys
rows = []
for p in sys.argv[1:]:
    try:
        with open(p, "rb") as f:
            h = hashlib.sha256(f.read()).hexdigest()
        rows.append(f"{h}  {os.path.basename(p)}")
    except OSError:
        pass
for r in sorted(rows):
    print(r)
PY
        fi
    } | _hash_stdin_sha256
}

read_applied_state() {
    APPLIED_FW_HASH=""
    APPLIED_PF_HASH=""
    APPLIED_NPM_HASH=""
    APPLIED_SSH_POLICY_HASH=""
    APPLIED_FW_CACHE_HASH=""
    APPLIED_NPM_CACHE_HASH=""
    APPLIED_DATA_TS=""
    APPLIED_AT=""
    if [ ! -f "$APPLIED_STATE_FILE" ] || [ ! -r "$APPLIED_STATE_FILE" ] || [ -L "$APPLIED_STATE_FILE" ]; then
        return 0
    fi
    local line="" key="" val=""
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            ""|\#*) continue ;;
            *=*)
                key="${line%%=*}"
                val="${line#*=}"
                key="${key#"${key%%[![:space:]]*}"}"
                key="${key%"${key##*[![:space:]]}"}"
                val="${val#"${val%%[![:space:]]*}"}"
                val="${val%"${val##*[![:space:]]}"}"
                if [[ "$val" == \"*\" ]] && [ "${#val}" -ge 2 ]; then
                    val="${val#\"}"
                    val="${val%\"}"
                fi
                case "$key" in
                    APPLIED_FW_HASH) APPLIED_FW_HASH="$val" ;;
                    APPLIED_PF_HASH) APPLIED_PF_HASH="$val" ;;
                    APPLIED_NPM_HASH) APPLIED_NPM_HASH="$val" ;;
                    APPLIED_SSH_POLICY_HASH) APPLIED_SSH_POLICY_HASH="$val" ;;
                    APPLIED_FW_CACHE_HASH) APPLIED_FW_CACHE_HASH="$val" ;;
                    APPLIED_NPM_CACHE_HASH) APPLIED_NPM_CACHE_HASH="$val" ;;
                    APPLIED_AT) APPLIED_AT="$val" ;;
                    APPLIED_DATA_TS) APPLIED_DATA_TS="$val" ;;
                esac
                ;;
        esac
    done < "$APPLIED_STATE_FILE"
    return 0
}

write_applied_state_field() {
    if [ "$#" -lt 2 ] || [ $(( $# % 2 )) -ne 0 ]; then
        return 1
    fi
    read_applied_state
    local key="" val="" explicit_at=0
    while [ "$#" -ge 2 ]; do
        key="$1"
        val="$2"
        shift 2
        case "$key" in
            APPLIED_FW_HASH|fw) APPLIED_FW_HASH="$val" ;;
            APPLIED_PF_HASH|pf) APPLIED_PF_HASH="$val" ;;
            APPLIED_NPM_HASH|npm) APPLIED_NPM_HASH="$val" ;;
            APPLIED_SSH_POLICY_HASH|ssh_policy_hash) APPLIED_SSH_POLICY_HASH="$val" ;;
            APPLIED_FW_CACHE_HASH|fw_cache) APPLIED_FW_CACHE_HASH="$val" ;;
            APPLIED_NPM_CACHE_HASH|npm_cache) APPLIED_NPM_CACHE_HASH="$val" ;;
            APPLIED_AT|applied_at)
                APPLIED_AT="$val"
                explicit_at=1
                ;;
            APPLIED_DATA_TS|data_ts)
                APPLIED_DATA_TS="$val"
                ;;
            *) return 1 ;;
        esac
    done
    if [ "$explicit_at" -eq 0 ]; then
        if ! printf -v APPLIED_AT '%(%Y-%m-%d %H:%M:%S)T' -1 2>/dev/null; then
            APPLIED_AT="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
        fi
    fi

    mkdir -p "$SETIP_DIR" || return 1
    local tmp_state=""
    tmp_state="$(mktemp "${APPLIED_STATE_FILE}.tmp.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$tmp_state")
    if ! {
        printf 'APPLIED_FW_HASH="%s"\n' "$(escape_conf_val "$APPLIED_FW_HASH")"
        printf 'APPLIED_PF_HASH="%s"\n' "$(escape_conf_val "$APPLIED_PF_HASH")"
        printf 'APPLIED_NPM_HASH="%s"\n' "$(escape_conf_val "$APPLIED_NPM_HASH")"
        printf 'APPLIED_SSH_POLICY_HASH="%s"\n' "$(escape_conf_val "$APPLIED_SSH_POLICY_HASH")"
        printf 'APPLIED_FW_CACHE_HASH="%s"\n' "$(escape_conf_val "$APPLIED_FW_CACHE_HASH")"
        printf 'APPLIED_NPM_CACHE_HASH="%s"\n' "$(escape_conf_val "$APPLIED_NPM_CACHE_HASH")"
        printf 'APPLIED_DATA_TS="%s"\n' "$(escape_conf_val "${APPLIED_DATA_TS:-}")"
        printf 'APPLIED_AT="%s"\n' "$(escape_conf_val "$APPLIED_AT")"
    } > "$tmp_state"; then
        rm -f -- "$tmp_state"
        if [ "${#CLEANUP_DIRS[@]}" -gt 0 ] && [ "${CLEANUP_DIRS[${#CLEANUP_DIRS[@]}-1]:-}" = "$tmp_state" ]; then
            unset 'CLEANUP_DIRS[${#CLEANUP_DIRS[@]}-1]'
        fi
        return 1
    fi
    if ! chmod 0600 "$tmp_state" || ! mv -f -- "$tmp_state" "$APPLIED_STATE_FILE"; then
        rm -f -- "$tmp_state"
        if [ "${#CLEANUP_DIRS[@]}" -gt 0 ] && [ "${CLEANUP_DIRS[${#CLEANUP_DIRS[@]}-1]:-}" = "$tmp_state" ]; then
            unset 'CLEANUP_DIRS[${#CLEANUP_DIRS[@]}-1]'
        fi
        return 1
    fi
    if [ "${#CLEANUP_DIRS[@]}" -gt 0 ] && [ "${CLEANUP_DIRS[${#CLEANUP_DIRS[@]}-1]:-}" = "$tmp_state" ]; then
        unset 'CLEANUP_DIRS[${#CLEANUP_DIRS[@]}-1]'
    fi
    return 0
}

# 对比当前模块配置与已生效状态，返回 0=有待应用改动，1=已同步（暂停中的 fw/pf 视为未待应用）
module_is_dirty() {
    local mod="${1:-}"
    if [ "${_SETIP_PRELOADED_STATE:-0}" != "1" ]; then
        read_applied_state
    fi
    local cur_hash=""
    case "$mod" in
        fw)
            if _is_module_paused fw; then
                return 1
            fi
            local table_loaded=0 has_rules=0
            if _header_nft_table_exists inet "$NFT_TABLE"; then
                table_loaded=1
            fi
            if _has_fw_port_rules; then
                has_rules=1
            fi
            if [ "$ENABLE_FW" != "yes" ] || [ "$has_rules" -eq 0 ]; then
                if [ "$table_loaded" -eq 1 ] || [ -f "$RULES_NFT" ]; then
                    return 0
                fi
                return 1
            fi
            if [ -f "$FW_UNCONFIRMED_FILE" ] || [ "$table_loaded" -eq 0 ] || [ ! -s "$RULES_NFT" ]; then
                return 0
            fi
            cur_hash="$(compute_module_hash fw)" || return 0
            if [ -n "$APPLIED_FW_HASH" ] && [ "$cur_hash" = "$APPLIED_FW_HASH" ]; then
                if [ -n "${APPLIED_FW_CACHE_HASH:-}" ]; then
                    local cur_fw_cache="${_PRECOMPUTED_CACHE_FP:-}"
                    [ -n "$cur_fw_cache" ] || cur_fw_cache="$(compute_cache_fingerprint 2>/dev/null || true)"
                    [ "$cur_fw_cache" = "$APPLIED_FW_CACHE_HASH" ] || return 0
                fi
                return 1
            fi
            return 0
            ;;
        pf)
            if _is_module_paused pf; then
                return 1
            fi
            local table_loaded=0 has_rules=0
            if _header_nft_table_exists ip "$PF_NFT_TABLE"; then
                table_loaded=1
            fi
            if _has_pf_rules; then
                has_rules=1
            fi
            if [ "$ENABLE_PF" != "yes" ] || [ "$has_rules" -eq 0 ]; then
                if [ "$table_loaded" -eq 1 ] || [ -f "$PF_NFT" ]; then
                    return 0
                fi
                return 1
            fi
            if [ "$table_loaded" -eq 0 ] || [ ! -s "$PF_NFT" ]; then
                return 0
            fi
            cur_hash="$(compute_module_hash pf)" || return 0
            if [ -n "$APPLIED_PF_HASH" ] && [ "$cur_hash" = "$APPLIED_PF_HASH" ]; then
                return 1
            fi
            return 0
            ;;
        npm)
            if [ "$ENABLE_NPM" != "yes" ]; then
                return 1
            fi
            if declare -F _has_live_npm_or_nginx_runtime >/dev/null 2>&1 && ! _has_live_npm_or_nginx_runtime; then
                return 0
            fi
            local out_dir=""
            out_dir="$(strip_trailing_slash "${NPM_OUT_DIR:-}")"
            if [ -z "$out_dir" ] || [ ! -s "${out_dir}/china.conf" ] || [ ! -s "${out_dir}/cn.conf" ]; then
                return 0
            fi
            if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
                local _sh=""
                for _sh in "${!PROV_SHORT_TO_CODE[@]}"; do
                    [ -s "${out_dir}/${_sh}.conf" ] || return 0
                done
            fi
            local _r="" _codes="" _target="" _state=""
            for _r in ${RULES[@]+"${RULES[@]}"}; do
                _parse_fw_rule "$_r" _codes _target _state || continue
                [ "$_state" = "off" ] && continue
                if ! is_port_target "$_target"; then
                    [ -s "${out_dir}/${_target}.conf" ] || return 0
                fi
            done
            cur_hash="$(compute_module_hash npm)" || return 0
            if [ -n "$APPLIED_NPM_HASH" ] && [ "$cur_hash" = "$APPLIED_NPM_HASH" ]; then
                if [ -n "${APPLIED_NPM_CACHE_HASH:-}" ]; then
                    local cur_npm_cache="${_PRECOMPUTED_CACHE_FP:-}"
                    [ -n "$cur_npm_cache" ] || cur_npm_cache="$(compute_cache_fingerprint 2>/dev/null || true)"
                    [ "$cur_npm_cache" = "$APPLIED_NPM_CACHE_HASH" ] || return 0
                fi
                return 1
            fi
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

get_dirty_modules() {
    read_applied_state
    # shellcheck disable=SC2034
    local _SETIP_PRELOADED_STATE=1
    # shellcheck disable=SC2034
    local _SETIP_NFT_TABLES_SNAPSHOT=""
    # shellcheck disable=SC2034
    local _SETIP_NFT_SNAPSHOT_SET=0
    # shellcheck disable=SC2034
    local _SETIP_NFT_SNAPSHOT_ERR=0
    if command -v nft >/dev/null 2>&1; then
        local _gdm_nft_rc=0
        # shellcheck disable=SC2034
        _SETIP_NFT_TABLES_SNAPSHOT="$(nft list tables 2>/dev/null)" || _gdm_nft_rc=$?
        if [ "$_gdm_nft_rc" -ne 0 ]; then
            # shellcheck disable=SC2034
            _SETIP_NFT_SNAPSHOT_ERR=1
        fi
        # shellcheck disable=SC2034
        _SETIP_NFT_SNAPSHOT_SET=1
    fi
    # shellcheck disable=SC2034
    local _PRECOMPUTED_CACHE_FP=""
    _PRECOMPUTED_CACHE_FP="$(compute_cache_fingerprint 2>/dev/null || true)"

    local -a dirty=()
    if module_is_dirty fw; then
        dirty+=("FW")
    fi
    if module_is_dirty pf; then
        dirty+=("PF")
    fi
    if module_is_dirty npm; then
        dirty+=("NPM")
    fi
    local IFS=' '
    printf '%s' "${dirty[*]:-}"
}

# ==================== 防火墙、端口转发、回滚、Systemd/Cron 与旧版清理 ====================

# 关闭动态锁 FD 后执行外部命令，防止子进程或后台守护进程长期持有 flock 句柄
_run_no_lock_fd() {
    if [ -n "${_SETIP_LOCK_FD:-}" ]; then
        (
            exec {_SETIP_LOCK_FD}>&- 2>/dev/null || true
            "$@"
        )
    else
        "$@"
    fi
}

_run_curl_no_lock() {
    if [ -n "${PROXY:-}" ]; then
        _run_no_lock_fd env \
            http_proxy="$PROXY" \
            https_proxy="$PROXY" \
            ALL_PROXY="$PROXY" \
            HTTP_PROXY="$PROXY" \
            HTTPS_PROXY="$PROXY" \
            curl "$@"
    else
        _run_no_lock_fd curl "$@"
    fi
}

# 并发操作锁（优先 flock，无 flock 时自动启用原子 mkdir 目录锁 + 死锁 PID 回收兜底）
_acquire_setip_lock() {
    local nonblock="${1:-0}"
    if [ "${_SETIP_LOCK_DEPTH:-0}" -gt 0 ]; then
        _SETIP_LOCK_DEPTH=$((_SETIP_LOCK_DEPTH + 1))
        return 0
    fi
    local lock_file="${LOCK_FILE:-${SETIP_DIR}/.setip.lock}"
    local lock_dir=""
    lock_dir="$(dirname "$lock_file")"
    if [ -L "$lock_dir" ]; then
        log_err "安全校验失败：并发锁目录不能为符号链接: ${lock_dir}"
        return 1
    fi
    local lock_dir_created=0
    if [ ! -d "$lock_dir" ]; then
        mkdir -p "$lock_dir" || {
            log_err "创建并发锁目录失败: ${lock_dir}"
            return 1
        }
        lock_dir_created=1
    fi
    # 仅在本次创建状态目录时收紧权限；已存在的目录尊重管理员现有配置，不被取锁动作悄悄改权限
    if [ "$lock_dir_created" -eq 1 ] && [ "$lock_dir" = "${SETIP_DIR:-}" ]; then
        chmod 0700 "$lock_dir" 2>/dev/null || true
    fi
    if [ -L "$lock_file" ] || [ -L "${lock_file}.mkdirlock" ]; then
        log_err "安全校验失败：并发锁文件不能为符号链接: ${lock_file}"
        return 1
    fi

    if command -v flock >/dev/null 2>&1; then
        local new_fd=""
        if ! exec {new_fd}>"$lock_file"; then
            log_err "无法打开并发锁文件: ${lock_file}"
            return 1
        fi
        if [ "$nonblock" = "1" ]; then
            if ! flock -n "$new_fd"; then
                exec {new_fd}>&- 2>/dev/null || true
                return 2
            fi
        else
            if ! flock -w 30 "$new_fd"; then
                exec {new_fd}>&- 2>/dev/null || true
                log_err "等待 setip 并发锁超时 (30s): ${lock_file}（可能有其他 setip 进程正在运行）"
                return 1
            fi
        fi
        _SETIP_LOCK_FD="$new_fd"
        _SETIP_LOCK_MKDIR=""
        _SETIP_LOCK_DEPTH=1
        return 0
    fi

    # 无 flock 环境原子 mkdir 目录锁兜底
    local mlock="${lock_file}.mkdirlock"
    local waited=0 holder_pid=""
    while true; do
        if mkdir "$mlock" 2>/dev/null; then
            if ! printf '%s\n' "$$" > "${mlock}/pid" 2>/dev/null; then
                # pid 写入失败必须回滚目录，否则该锁永远不会被判定为陈旧，后续所有调用都会等满超时
                rmdir "$mlock" 2>/dev/null || true
                log_err "创建并发锁 pid 文件失败: ${mlock}/pid"
                return 1
            fi
            _SETIP_LOCK_FD=""
            _SETIP_LOCK_MKDIR="$mlock"
            _SETIP_LOCK_DEPTH=1
            return 0
        fi
        holder_pid=""
        if [ -r "${mlock}/pid" ]; then
            IFS= read -r holder_pid < "${mlock}/pid" 2>/dev/null || true
            _trim_var holder_pid
            if [[ "$holder_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
                rm -rf -- "$mlock" 2>/dev/null || true
                continue
            fi
        else
            # pid 文件缺失（写盘被强杀等）：目录超过 60 秒未更新即视为陈旧锁
            local lock_now="" lock_mt=""
            lock_now="$(date +%s 2>/dev/null || printf '0')"
            lock_mt="$(stat -c '%Y' "$mlock" 2>/dev/null || printf '0')"
            if [[ "$lock_now" =~ ^[0-9]+$ ]] && [[ "$lock_mt" =~ ^[0-9]+$ ]] \
                && [ "$lock_now" -gt 0 ] && [ $((lock_now - lock_mt)) -gt 60 ]; then
                rm -rf -- "$mlock" 2>/dev/null || true
                continue
            fi
        fi
        if [ "$nonblock" = "1" ]; then
            return 2
        fi
        if [ "$waited" -ge 300 ]; then
            log_err "等待 setip 目录锁超时 (30s): ${mlock}"
            return 1
        fi
        sleep 0.1 2>/dev/null || { sleep 1; waited=$((waited + 9)); }
        waited=$((waited + 1))
    done
}

_release_setip_lock() {
    if [ "${_SETIP_LOCK_DEPTH:-0}" -le 0 ]; then
        _SETIP_LOCK_DEPTH=0
        return 0
    fi
    _SETIP_LOCK_DEPTH=$((_SETIP_LOCK_DEPTH - 1))
    if [ "$_SETIP_LOCK_DEPTH" -eq 0 ]; then
        if [ -n "${_SETIP_LOCK_FD:-}" ]; then
            flock -u "$_SETIP_LOCK_FD" 2>/dev/null || true
            exec {_SETIP_LOCK_FD}>&- 2>/dev/null || true
            _SETIP_LOCK_FD=""
        fi
        if [ -n "${_SETIP_LOCK_MKDIR:-}" ]; then
            rm -rf -- "$_SETIP_LOCK_MKDIR" 2>/dev/null || true
            _SETIP_LOCK_MKDIR=""
        fi
    fi
    return 0
}

# 只读共享锁（供 setip test / lookup_ip_province 等只读查询避免与缓存整集切换竞争；超时时 fail-closed 返回非零）
_acquire_setip_shared_lock() {
    if [ "${_SETIP_LOCK_DEPTH:-0}" -gt 0 ] || [ -n "${_SETIP_SHARED_LOCK_FD:-}" ]; then
        return 0
    fi
    command -v flock >/dev/null 2>&1 || return 0
    local lock_file="${LOCK_FILE:-${SETIP_DIR}/.setip.lock}"
    local lock_dir=""
    lock_dir="$(dirname "$lock_file")"
    if [ -L "$lock_dir" ] || [ -L "$lock_file" ]; then
        log_err "安全校验失败：并发锁路径不能为符号链接: ${lock_file}"
        return 1
    fi
    [ -d "$lock_dir" ] || return 0
    if [ ! -e "$lock_file" ]; then
        if [ -w "$lock_dir" ]; then
            : >> "$lock_file" 2>/dev/null || true
        fi
    fi
    [ -r "$lock_file" ] || return 0
    local new_fd=""
    if exec {new_fd}<"$lock_file" 2>/dev/null; then
        if flock -s -w 10 "$new_fd" 2>/dev/null; then
            _SETIP_SHARED_LOCK_FD="$new_fd"
            return 0
        else
            exec {new_fd}<&- 2>/dev/null || true
            log_err "等待只读共享锁超时 (10s): ${lock_file}"
            return 1
        fi
    fi
    return 1
}

_release_setip_shared_lock() {
    if [ -n "${_SETIP_SHARED_LOCK_FD:-}" ]; then
        flock -u "$_SETIP_SHARED_LOCK_FD" 2>/dev/null || true
        exec {_SETIP_SHARED_LOCK_FD}<&- 2>/dev/null || true
        _SETIP_SHARED_LOCK_FD=""
    fi
    return 0
}

# 回收指定起始下标之后注册的临时工作目录（确保早退 return 1 路径也不残留 /tmp 目录）
_cleanup_work_from_index() {
    local start_idx="${1:-0}"
    local total="${#CLEANUP_DIRS[@]}"
    if ! [[ "$start_idx" =~ ^[0-9]+$ ]] || [ "$start_idx" -ge "$total" ]; then
        return 0
    fi
    local i d
    local -a kept=()
    for ((i = 0; i < total; i++)); do
        d="${CLEANUP_DIRS[$i]:-}"
        if [ "$i" -ge "$start_idx" ]; then
            if [ -n "$d" ]; then
                rm -rf -- "$d" 2>/dev/null || true
            fi
        elif [ -n "$d" ]; then
            kept+=("$d")
        fi
    done
    CLEANUP_DIRS=()
    if [ "${#kept[@]}" -gt 0 ]; then
        CLEANUP_DIRS=("${kept[@]}")
    fi
    return 0
}

# 统一加锁执行包装：_run_locked_op <need_deps_0_1> <nonblock_0_1> <fn> [args...]
_run_locked_op() {
    local need_deps="${1:-0}"
    local nonblock="${2:-0}"
    local fn="$3"
    shift 3
    if [ "${SETIP_NONBLOCK_LOCK:-0}" = "1" ]; then
        nonblock=1
    fi
    require_root || return 1
    if [ "$need_deps" = "1" ]; then
        ensure_dependencies || return 1
    fi
    local lock_rc=0
    _acquire_setip_lock "$nonblock" || lock_rc=$?
    if [ "$nonblock" = "1" ] && [ "$lock_rc" -eq 2 ]; then
        log_info "另一 setip 进程正在运行，已跳过本次操作"
        return 0
    elif [ "$lock_rc" -ne 0 ]; then
        return 1
    fi
    local clean_mark="${#CLEANUP_DIRS[@]}"
    local rc=0
    "$fn" "$@" || rc=$?
    _cleanup_work_from_index "$clean_mark"
    _release_setip_lock
    return "$rc"
}

# 初始化引擎临时工作目录与标准子路径变量（依赖调用方声明的局部变量）
_prepare_engine_workdir() {
    work="$(mktemp -d)" || {
        log_err "创建临时工作目录失败"
        return 1
    }
    CLEANUP_DIRS+=("$work")
    src_dir="${work}/src"
    gen_npm="${work}/npm"
    out_nft="${work}/body.nft"
    out_pf_nft="${work}/pf_body.nft"
    out_meta="${work}/meta.json"
    out_meta_tsv="${work}/meta.tsv"
    out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1
    return 0
}

_wrap_nft_atomic_table() {
    local family="$1"
    local table_name="$2"
    local body_file="$3"
    local out_file="$4"
    {
        printf 'table %s %s\n' "$family" "$table_name"
        printf 'delete table %s %s\n' "$family" "$table_name"
        cat "$body_file"
    } > "$out_file"
}

# 日志行数安全截断（拒绝符号链接，防止覆盖任意目标文件）
_truncate_log_file() {
    local log_path="${1:-}"
    local max_lines="${2:-500}"
    if [ -z "$log_path" ] || [ -L "$log_path" ] || [ ! -f "$log_path" ]; then
        return 0
    fi
    local line_count=""
    line_count="$(wc -l < "$log_path" 2>/dev/null || printf '0')"
    line_count="${line_count//[[:space:]]/}"
    if [[ "$line_count" =~ ^[0-9]+$ ]] && [ "$line_count" -gt "$max_lines" ]; then
        # 保留原 inode 与原权限：用 mv 换新文件会让仍在 >> 追加的进程写丢内容，并把 0644 改成 0600
        local tmp_log="" orig_mode="0644"
        [ -L "$log_path" ] && return 0
        orig_mode="$(stat -c '%a' "$log_path" 2>/dev/null || stat -f '%Lp' "$log_path" 2>/dev/null || printf '0644')"
        [[ "$orig_mode" =~ ^[0-7]{3,4}$ ]] || orig_mode="0644"
        tmp_log="$(mktemp "${log_path}.tmp.XXXXXX" 2>/dev/null)" || return 0
        if tail -n "$max_lines" "$log_path" > "$tmp_log" 2>/dev/null; then
            if cat "$tmp_log" > "$log_path" 2>/dev/null; then
                chmod "$orig_mode" "$log_path" 2>/dev/null || true
            fi
        fi
        rm -f -- "$tmp_log" 2>/dev/null || true
    fi
}

clear_firewall_table() {
    local rc=0 q_rc=0
    _nft_query_table_state inet "$NFT_TABLE" || q_rc=$?
    if [ "$q_rc" -eq 0 ]; then
        if _run_no_lock_fd nft delete table inet "$NFT_TABLE"; then
            log_ok "已清空 nftables 表: table inet ${NFT_TABLE}"
        else
            log_err "清空 nftables 表失败: table inet ${NFT_TABLE}"
            rc=1
        fi
    elif [ "$q_rc" -eq 2 ]; then
        if command -v nft >/dev/null 2>&1; then
            log_err "查询 nftables 表状态失败（权限不足或内核不支持），无法确认清空 table inet ${NFT_TABLE}"
        else
            log_err "未找到 nft 命令，无法确认清空 table inet ${NFT_TABLE}（已保留离线规则文件）"
        fi
        rc=1
    fi
    # 仅在确认内核表已不存在（或删除成功）时才移除离线文件：删除失败仍删文件会制造
    # “内核有表、磁盘无备份”的状态，随后的失败回滚分支会因此删除仍在生效的规则（fail-open）
    if [ "$rc" -eq 0 ] && [ -f "$RULES_NFT" ]; then
        if rm -f -- "$RULES_NFT"; then
            log_info "已移除离线规则文件: ${RULES_NFT}"
        else
            rc=1
        fi
    fi
    return "$rc"
}

sync_forward_sysctl() {
    local enable="${1:-0}"
    if [ "$SETIP_SKIP_SYSCTL" = "1" ]; then
        return 0
    fi

    if [ -n "${LEGACY_SYSCTL_PF_FILE:-}" ] && [ -f "$LEGACY_SYSCTL_PF_FILE" ] && [ "$LEGACY_SYSCTL_PF_FILE" != "$SYSCTL_PF_FILE" ]; then
        rm -f -- "$LEGACY_SYSCTL_PF_FILE" || true
        log_info "已清理旧版转发内核配置文件: ${LEGACY_SYSCTL_PF_FILE}"
    fi

    if [ "$enable" = "1" ]; then
        mkdir -p "$SETIP_SYSCTL_DIR" || return 1
        cat > "$SYSCTL_PF_FILE" <<'EOF' || return 1
# Managed by setip - enable IPv4 forwarding for port forwarding rules
net.ipv4.ip_forward = 1
EOF
        chmod 0644 "$SYSCTL_PF_FILE" || return 1
        if command -v sysctl >/dev/null 2>&1; then
            if ! _run_no_lock_fd sysctl -p "$SYSCTL_PF_FILE" >/dev/null 2>&1 && ! _run_no_lock_fd sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
                log_warn "执行 sysctl 启用 net.ipv4.ip_forward=1 失败，正在核验内核转发状态..."
            fi
        fi
        local ip_fwd_file="/proc/sys/net/ipv4/ip_forward"
        if [ -r "$ip_fwd_file" ]; then
            local fwd_val=""
            IFS= read -r fwd_val < "$ip_fwd_file" || true
            _trim_var fwd_val
            if [ "$fwd_val" != "1" ]; then
                if [ -w "$ip_fwd_file" ]; then
                    printf '1\n' > "$ip_fwd_file" 2>/dev/null || true
                    IFS= read -r fwd_val < "$ip_fwd_file" || true
                    _trim_var fwd_val
                fi
                if [ "$fwd_val" != "1" ]; then
                    if [ "${SETIP_NO_ROOT_CHECK:-0}" = "1" ]; then
                        log_warn "非 root 测试模式无权限修改 ${ip_fwd_file}（当前=${fwd_val:-unknown}），已跳过内核转发拦截"
                        return 0
                    fi
                    log_err "内核 IPv4 转发未启用（${ip_fwd_file}=${fwd_val:-unknown}），端口转发无法正常工作！请检查宿主机或容器内核参数 net.ipv4.ip_forward=1"
                    return 1
                fi
            fi
        else
            log_warn "无法读取 ${ip_fwd_file}，请手动确认系统已开启 net.ipv4.ip_forward=1"
        fi
    else
        if [ -f "$SYSCTL_PF_FILE" ]; then
            rm -f -- "$SYSCTL_PF_FILE" || return 1
            log_info "已移除转发内核配置文件: ${SYSCTL_PF_FILE}"
        fi
    fi
}

declare -A _IPT_WAIT_MODES=()

# 带分后端缓存探测的 iptables -w 5 锁等待包装（自动关闭动态锁 FD 防止锁泄漏）
_ipt_bin() {
    local bin="$1"
    shift
    local mode="${_IPT_WAIT_MODES[$bin]:-}"
    if [ -z "$mode" ]; then
        local ipt_help=""
        ipt_help="$(_run_no_lock_fd "$bin" --help 2>&1 || true)"
        if [[ "$ipt_help" == *"--wait"* ]] || [[ "$ipt_help" == *"-w "* ]] || [[ "$ipt_help" == *"-w["* ]]; then
            mode="wait"
        elif _run_no_lock_fd "$bin" -w 5 -nL DOCKER-USER >/dev/null 2>&1 \
            || _run_no_lock_fd "$bin" -w 5 -S FORWARD >/dev/null 2>&1 \
            || _run_no_lock_fd "$bin" -w 5 -nL INPUT >/dev/null 2>&1; then
            mode="wait"
        else
            mode="nowait"
        fi
        _IPT_WAIT_MODES[$bin]="$mode"
    fi
    if [ "$mode" = "wait" ]; then
        _run_no_lock_fd "$bin" -w 5 "$@"
    else
        _run_no_lock_fd "$bin" "$@"
    fi
}

_ipt() {
    _ipt_bin iptables "$@"
}

_sync_firewalld_pf_compat() {
    local enable="${1:-0}"
    local mark_spec="$2"
    if [ "$enable" = "1" ]; then
        _nft_table_exists inet firewalld || return 0
        local fwd_chain_out=""
        fwd_chain_out="$(_run_no_lock_fd nft list chain inet firewalld filter_FORWARD 2>/dev/null || true)"
        [[ "$fwd_chain_out" == *"policy drop"* ]] || return 0
        if command -v firewall-cmd >/dev/null 2>&1 && _run_no_lock_fd firewall-cmd --state >/dev/null 2>&1; then
            if ! _run_no_lock_fd firewall-cmd --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
                if _run_no_lock_fd firewall-cmd --direct --add-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
                    log_ok "已添加 firewalld direct 端口转发放行规则"
                else
                    log_warn "检测到 firewalld filter_FORWARD 为 policy drop，且自动添加 direct 规则失败，请手动放行 connmark ${mark_spec}"
                fi
            fi
            if ! _run_no_lock_fd firewall-cmd --permanent --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
                _run_no_lock_fd firewall-cmd --permanent --direct --add-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || true
            fi
        else
            log_warn "检测到 firewalld filter_FORWARD 为 policy drop，请确认已放行端口转发流量"
        fi
    else
        if command -v firewall-cmd >/dev/null 2>&1; then
            if _run_no_lock_fd firewall-cmd --state >/dev/null 2>&1; then
                if _run_no_lock_fd firewall-cmd --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
                    _run_no_lock_fd firewall-cmd --direct --remove-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || true
                    log_info "已移除 firewalld direct 端口转发放行规则"
                fi
            fi
            if _run_no_lock_fd firewall-cmd --permanent --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
                _run_no_lock_fd firewall-cmd --permanent --direct --remove-rule ipv4 filter FORWARD 0 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || true
            fi
        fi
    fi
    return 0
}

sync_pf_forward_compat() {
    local enable="${1:-0}"
    if [ "${SETIP_SKIP_IPTABLES:-0}" = "1" ]; then
        return 0
    fi

    local mark="${PF_CONNMARK:-0x5e710000}"
    local mask="${PF_CONNMARK_MASK:-0xffff0000}"
    local mark_spec="${mark}/${mask}"

    local -a cand_bins=()
    local -A seen_real_bins=()
    local b="" bin_path="" real_bin=""
    for b in iptables iptables-nft iptables-legacy; do
        bin_path="$(command -v "$b" 2>/dev/null || true)"
        [ -n "$bin_path" ] || continue
        real_bin="$bin_path"
        if command -v readlink >/dev/null 2>&1; then
            real_bin="$(readlink -f "$bin_path" 2>/dev/null || printf '%s' "$bin_path")"
        fi
        if [ -z "${seen_real_bins[$real_bin]:-}" ]; then
            seen_real_bins[$real_bin]=1
            cand_bins+=("$b")
        fi
    done

    if [ "$enable" = "1" ]; then
        local ipt_bin="" chain="" fwd_rules="" du_rc=0 fwd_rc=0 chk_rc=0
        for ipt_bin in ${cand_bins[@]+"${cand_bins[@]}"}; do
            chain=""
            du_rc=0
            _ipt_bin "$ipt_bin" -nL DOCKER-USER >/dev/null 2>&1 || du_rc=$?
            if [ "$du_rc" -eq 0 ]; then
                chain="DOCKER-USER"
            else
                fwd_rc=0
                fwd_rules="$(_ipt_bin "$ipt_bin" -S FORWARD 2>/dev/null)" || fwd_rc=$?
                if [ "$fwd_rc" -ne 0 ]; then
                    if [ "$du_rc" -eq 3 ] || [ "$fwd_rc" -eq 3 ]; then
                        continue
                    fi
                    if [ "$ipt_bin" = "iptables" ] && { [ "$du_rc" -ge 2 ] || [ "$fwd_rc" -ge 2 ]; }; then
                        log_err "检查 ${ipt_bin} DOCKER-USER/FORWARD 链失败（退出码 ${du_rc}/${fwd_rc}，可能存在 xtables 锁争用或权限异常）"
                        return 1
                    fi
                    continue
                fi
                if { [ -n "$fwd_rules" ] && grep -qE -- '(-P FORWARD (DROP|REJECT)|ufw-before-forward|ufw-reject-forward)' <<< "$fwd_rules"; } \
                    || _ipt_bin "$ipt_bin" -nL ufw-before-forward >/dev/null 2>&1 \
                    || _ipt_bin "$ipt_bin" -nL ufw-reject-forward >/dev/null 2>&1; then
                    chain="FORWARD"
                fi
            fi

            [ -n "$chain" ] || continue

            chk_rc=0
            _ipt_bin "$ipt_bin" -C "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || chk_rc=$?
            if [ "$chk_rc" -eq 1 ]; then
                _ipt_bin "$ipt_bin" -I "$chain" 1 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT || {
                    log_err "无法向 ${ipt_bin} ${chain} 链添加端口转发兼容放行规则"
                    return 1
                }
                log_ok "已添加 ${ipt_bin} ${chain} 链端口转发放行规则"
            elif [ "$chk_rc" -ge 2 ]; then
                log_err "校验 ${ipt_bin} ${chain} 链规则失败（退出码 ${chk_rc}），已中止以避免重复插入规则"
                return 1
            fi
        done
        _sync_firewalld_pf_compat 1 "$mark_spec"
    else
        local ipt_bin="" chain="" removed=0
        for ipt_bin in ${cand_bins[@]+"${cand_bins[@]}"}; do
            for chain in DOCKER-USER FORWARD ufw-before-forward ufw-reject-forward; do
                if [ "$chain" != "FORWARD" ] && ! _ipt_bin "$ipt_bin" -nL "$chain" >/dev/null 2>&1; then
                    continue
                fi
                while _ipt_bin "$ipt_bin" -C "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; do
                    _ipt_bin "$ipt_bin" -D "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || break
                    removed=$((removed + 1))
                done
            done
        done
        if [ "$removed" -gt 0 ]; then
            log_info "已移除 iptables 端口转发兼容放行规则（共 ${removed} 条）"
        fi
        _sync_firewalld_pf_compat 0 "$mark_spec"
    fi
}

_atomic_install_file() {
    local src="$1"
    local dst="$2"
    local mode="${3:-0644}"
    if [ -d "$dst" ] && [ ! -L "$dst" ]; then
        log_err "原子写入失败：目标路径为目录: ${dst}"
        return 1
    fi
    local dst_dir="" dst_base="" tmp_f=""
    dst_dir="$(dirname "$dst")"
    dst_base="$(basename "$dst")"
    [ -d "$dst_dir" ] || mkdir -p "$dst_dir" || return 1
    tmp_f="$(mktemp "${dst_dir}/.${dst_base}.tmp.XXXXXX")" || return 1
    if ! cp -f -- "$src" "$tmp_f" || ! chmod "$mode" "$tmp_f" || ! mv -Tf -- "$tmp_f" "$dst"; then
        rm -f -- "$tmp_f" 2>/dev/null || true
        return 1
    fi
    return 0
}

_apply_pf_nft_payload() {
    local work_dir="$1"
    local out_pf_nft="$2"
    local out_pf_dns_state="$3"
    local sync_systemd_flag="${4:-1}"

    local final_pf_nft="${work_dir}/final_pf.nft"
    _wrap_nft_atomic_table ip "$PF_NFT_TABLE" "$out_pf_nft" "$final_pf_nft" || return 1

    _run_no_lock_fd nft -c -f "$final_pf_nft" || {
        log_err "端口转发 nftables 规则语法预检失败，已中止应用"
        return 1
    }
    local prev_pf_existed=0 prev_pf_bak="${work_dir}/prev_pf.nft" prev_pf_live_raw="${work_dir}/prev_pf_live.nft"
    if _nft_table_exists ip "$PF_NFT_TABLE"; then
        prev_pf_existed=1
        # 优先从内核实时导出正在生效的转发表，避免磁盘 $PF_NFT 缺失/陈旧导致误删生效表或回滚旧规则
        if _run_no_lock_fd nft list table ip "$PF_NFT_TABLE" > "$prev_pf_live_raw" 2>/dev/null && [ -s "$prev_pf_live_raw" ]; then
            if ! _wrap_nft_atomic_table ip "$PF_NFT_TABLE" "$prev_pf_live_raw" "$prev_pf_bak"; then
                log_err "封装现有端口转发内核表快照失败，已中止应用"
                return 1
            fi
        elif [ -s "$PF_NFT" ]; then
            if ! cp -a "$PF_NFT" "$prev_pf_bak"; then
                log_err "备份现有端口转发内核规则失败，已中止应用"
                return 1
            fi
        else
            log_err "内核表 table ip ${PF_NFT_TABLE} 正在生效，但无法导出快照且无有效磁盘规则备份，已中止应用"
            return 1
        fi
    fi
    # 同步备份已落盘的规则与 DNS 状态：备份失败立即中止，绝不把备份失败误判为“文件原本不存在”
    local prev_pf_file_bak="${work_dir}/prev_pf_file.nft"
    local prev_pf_state_bak="${work_dir}/prev_pf_state.json"
    local had_pf_file=0 had_pf_state=0
    if [ -e "$PF_NFT" ]; then
        if [ -d "$PF_NFT" ] && [ ! -L "$PF_NFT" ]; then
            log_err "端口转发规则路径异常（为目录）: ${PF_NFT}"
            return 1
        fi
        if ! cp -a "$PF_NFT" "$prev_pf_file_bak"; then
            log_err "备份现有端口转发规则文件失败 (${PF_NFT})，已中止应用"
            return 1
        fi
        had_pf_file=1
    fi
    if [ -e "$PF_DNS_STATE" ]; then
        if [ -d "$PF_DNS_STATE" ] && [ ! -L "$PF_DNS_STATE" ]; then
            log_err "端口转发 DNS 状态路径异常（为目录）: ${PF_DNS_STATE}"
            return 1
        fi
        if ! cp -a "$PF_DNS_STATE" "$prev_pf_state_bak"; then
            log_err "备份现有端口转发 DNS 状态失败 (${PF_DNS_STATE})，已中止应用"
            return 1
        fi
        had_pf_state=1
    fi
    local prev_ip_fwd="" prev_sysctl_file_existed=0 prev_compat_existed=0
    if [ -r /proc/sys/net/ipv4/ip_forward ]; then
        prev_ip_fwd="$(tr -d '[:space:]' < /proc/sys/net/ipv4/ip_forward 2>/dev/null || true)"
    fi
    [ -f "$SYSCTL_PF_FILE" ] && prev_sysctl_file_existed=1
    if [ "${SETIP_SKIP_IPTABLES:-0}" != "1" ] && command -v iptables >/dev/null 2>&1; then
        if _run_no_lock_fd iptables -C DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 \
            || _run_no_lock_fd iptables -C DOCKER-USER -m connmark --mark "${PF_CONNMARK}/${PF_CONNMARK_MASK}" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 \
            || _run_no_lock_fd iptables -C FORWARD -m connmark --mark "${PF_CONNMARK}/${PF_CONNMARK_MASK}" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
            prev_compat_existed=1
        fi
    fi
    if [ "$prev_compat_existed" -eq 0 ] && command -v firewall-cmd >/dev/null 2>&1 && _run_no_lock_fd firewall-cmd --state >/dev/null 2>&1; then
        if _run_no_lock_fd firewall-cmd --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "${PF_CONNMARK}/${PF_CONNMARK_MASK}" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 \
            || _run_no_lock_fd firewall-cmd --permanent --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "${PF_CONNMARK}/${PF_CONNMARK_MASK}" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; then
            prev_compat_existed=1
        fi
    fi
    local sysctl_applied=0 compat_applied=0
    _run_no_lock_fd nft -f "$final_pf_nft" || {
        log_err "加载端口转发 nftables 规则失败"
        return 1
    }
    local post_err=0
    _atomic_install_file "$final_pf_nft" "$PF_NFT" 0644 || post_err=1
    if [ "$post_err" -eq 0 ] && [ -f "$out_pf_dns_state" ]; then
        _atomic_install_file "$out_pf_dns_state" "$PF_DNS_STATE" 0644 || post_err=1
    fi
    if [ "$post_err" -eq 0 ]; then
        if sync_forward_sysctl 1; then
            sysctl_applied=1
        else
            post_err=1
        fi
    fi
    if [ "$post_err" -eq 0 ]; then
        if sync_pf_forward_compat 1; then
            compat_applied=1
        else
            post_err=1
        fi
    fi
    if [ "$post_err" -eq 0 ] && [ "$sync_systemd_flag" = "1" ]; then
        sync_systemd || post_err=1
    fi
    if [ "$post_err" -ne 0 ]; then
        log_err "端口转发规则配套持久化或内核转发配置失败，正在回滚 table ip ${PF_NFT_TABLE}、磁盘文件与网络副作用"
        if [ "$prev_pf_existed" -eq 1 ]; then
            if [ -s "$prev_pf_bak" ]; then
                if ! _run_no_lock_fd nft -f "$prev_pf_bak" >/dev/null 2>&1; then
                    log_err "回滚内核端口转发表失败 (table ip ${PF_NFT_TABLE})"
                fi
            else
                log_err "缺少有效内核转发表快照，已保留当前 table ip ${PF_NFT_TABLE} 不予删除"
            fi
        else
            if ! _run_no_lock_fd nft delete table ip "$PF_NFT_TABLE" >/dev/null 2>&1; then
                log_err "回滚清理内核端口转发表失败 (table ip ${PF_NFT_TABLE})"
            fi
        fi
        if [ "$compat_applied" -eq 1 ] && [ "$prev_compat_existed" -eq 0 ]; then
            if ! sync_pf_forward_compat 0; then
                log_err "回滚清理转发兼容规则 (DOCKER-USER/firewalld) 失败"
            fi
        fi
        if [ "$sysctl_applied" -eq 1 ] && { [ "$prev_sysctl_file_existed" -eq 0 ] || [ "$prev_ip_fwd" = "0" ]; }; then
            if [ "$prev_sysctl_file_existed" -eq 0 ]; then
                if ! sync_forward_sysctl 0; then
                    log_err "回滚清理转发 sysctl 配置失败"
                fi
            fi
            if [ "$prev_ip_fwd" = "0" ] && [ "${SETIP_SKIP_SYSCTL:-0}" != "1" ] && [ -w /proc/sys/net/ipv4/ip_forward ]; then
                printf '0\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null || log_err "回滚恢复 ip_forward=0 失败"
            fi
        fi
        if [ "$had_pf_file" -eq 1 ]; then
            if ! _atomic_install_file "$prev_pf_file_bak" "$PF_NFT" 0644; then
                log_err "回滚恢复端口转发规则文件失败 (${PF_NFT})"
            fi
        else
            if ! rm -f -- "$PF_NFT"; then
                log_err "回滚清理临时端口转发规则文件失败 (${PF_NFT})"
            fi
        fi
        if [ "$had_pf_state" -eq 1 ]; then
            if ! _atomic_install_file "$prev_pf_state_bak" "$PF_DNS_STATE" 0644; then
                log_err "回滚恢复端口转发 DNS 状态文件失败 (${PF_DNS_STATE})"
            fi
        else
            if ! rm -f -- "$PF_DNS_STATE"; then
                log_err "回滚清理临时端口转发 DNS 状态文件失败 (${PF_DNS_STATE})"
            fi
        fi
        return 1
    fi
    return 0
}

clear_forward_table() {
    local rc=0 q_rc=0
    _nft_query_table_state ip "$PF_NFT_TABLE" || q_rc=$?
    if [ "$q_rc" -eq 0 ]; then
        if _run_no_lock_fd nft delete table ip "$PF_NFT_TABLE"; then
            log_ok "已清空 nftables 端口转发表: table ip ${PF_NFT_TABLE}"
        else
            log_err "清空 nftables 端口转发表失败: table ip ${PF_NFT_TABLE}"
            rc=1
        fi
    elif [ "$q_rc" -eq 2 ]; then
        if command -v nft >/dev/null 2>&1; then
            log_err "查询 nftables 表状态失败（权限不足或内核不支持），无法确认清空 table ip ${PF_NFT_TABLE}"
        else
            log_err "未找到 nft 命令，无法确认清空 table ip ${PF_NFT_TABLE}（已保留离线规则文件）"
        fi
        rc=1
    fi
    if [ "$rc" -eq 0 ] && [ -f "$PF_NFT" ]; then
        if rm -f -- "$PF_NFT"; then
            log_info "已移除离线端口转发规则文件: ${PF_NFT}"
        else
            rc=1
        fi
    fi
    if [ "$rc" -eq 0 ] && [ -f "$PF_DNS_STATE" ]; then
        rm -f -- "$PF_DNS_STATE" || rc=1
    fi
    if ! sync_pf_forward_compat 0; then
        log_warn "清理 iptables/firewalld 转发兼容规则时出现异常"
    fi
    if ! sync_forward_sysctl 0; then
        log_warn "清理转发 sysctl 持久化文件时出现异常"
    fi
    return "$rc"
}

# ==================== 应急暂停与恢复 ====================

_write_pause_file() {
    local pause_file="$1"
    local until_val="$2"
    mkdir -p "$(dirname "$pause_file")" || return 1
    local tmp_p=""
    tmp_p="$(mktemp "${pause_file}.tmp.XXXXXX")" || return 1
    if ! printf 'until=%s\n' "$until_val" > "$tmp_p" || ! chmod 0600 "$tmp_p" || ! mv -f -- "$tmp_p" "$pause_file"; then
        rm -f -- "$tmp_p" 2>/dev/null || true
        return 1
    fi
    return 0
}

_is_setip_resume_watcher_pid() {
    local pid="${1:-}"
    [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] && [ "$pid" -ne "$$" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -d /proc ]; then
        [ -r "/proc/${pid}/cmdline" ] || return 1
        local cmdline=""
        cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
        [[ "$cmdline" == *"resume"* && "$cmdline" == *"--if-expired"* ]] || return 1
    fi
    return 0
}

_cancel_pause_resume_timers() {
    local target="${1:-all}"
    local -a sfx_list=()
    case "$target" in
        all) sfx_list=(fw pf all) ;;
        fw|pf) sfx_list=("$target" all) ;;
        *) sfx_list=(fw pf all) ;;
    esac
    local self_cgroup=""
    if [ -r /proc/self/cgroup ]; then
        self_cgroup="$(< /proc/self/cgroup)"
    fi
    local u_sfx="" pid_file="" rpid=""
    for u_sfx in "${sfx_list[@]}"; do
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            _run_no_lock_fd systemctl --no-ask-password stop "setip-resume-${u_sfx}.timer" >/dev/null 2>&1 || true
            if [[ "$self_cgroup" != *"setip-resume-${u_sfx}.service"* ]]; then
                _run_no_lock_fd systemctl --no-ask-password stop "setip-resume-${u_sfx}.service" >/dev/null 2>&1 || true
                _run_no_lock_fd systemctl --no-ask-password reset-failed "setip-resume-${u_sfx}.timer" "setip-resume-${u_sfx}.service" >/dev/null 2>&1 || true
            else
                _run_no_lock_fd systemctl --no-ask-password reset-failed "setip-resume-${u_sfx}.timer" >/dev/null 2>&1 || true
            fi
        fi
        pid_file="${SETIP_DIR}/.pause_resume_${u_sfx}.pid"
        if [ -f "$pid_file" ] && [ ! -L "$pid_file" ]; then
            rpid=""
            IFS= read -r rpid < "$pid_file" || true
            _trim_var rpid
            if _is_setip_resume_watcher_pid "$rpid"; then
                kill "$rpid" 2>/dev/null || true
            fi
            rm -f -- "$pid_file" 2>/dev/null || true
        fi
    done
    return 0
}

_is_pause_file_expired() {
    local mod="$1"
    local pfile="" until=""
    pfile="$(_pause_file_for_module "$mod")" || return 1
    [ -f "$pfile" ] || return 1
    if ! until="$(_read_pause_until "$pfile")"; then
        return 0
    fi
    if [ "$until" = "-1" ]; then
        return 1
    fi
    local now_ts=0
    if ! printf -v now_ts '%(%s)T' -1 2>/dev/null || ! [[ "$now_ts" =~ ^[1-9][0-9]*$ ]]; then
        now_ts="$(date +%s 2>/dev/null || printf '0')"
    fi
    if [[ "$now_ts" =~ ^[1-9][0-9]*$ ]] && [ "$now_ts" -ge "$until" ]; then
        return 0
    fi
    return 1
}

_pause_modules_locked() {
    local target="$1"
    local minutes="$2"
    local until_val="$3"

    if [ "$target" = "fw" ] || [ "$target" = "all" ]; then
        local fw_q=0
        _nft_query_table_state inet "$NFT_TABLE" || fw_q=$?
        if [ "$fw_q" -eq 2 ] && command -v nft >/dev/null 2>&1; then
            log_err "暂停防火墙失败：无法查询 nftables 状态"
            return 1
        fi
        _write_pause_file "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" "$until_val" || return 1
        if [ "$fw_q" -eq 0 ]; then
            _run_no_lock_fd nft delete table inet "$NFT_TABLE" || {
                rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
                log_err "暂停防火墙失败：无法清空 table inet ${NFT_TABLE}"
                return 1
            }
        fi
    fi

    if [ "$target" = "pf" ] || [ "$target" = "all" ]; then
        local pf_q=0
        _nft_query_table_state ip "$PF_NFT_TABLE" || pf_q=$?
        if [ "$pf_q" -eq 2 ] && command -v nft >/dev/null 2>&1; then
            log_err "暂停端口转发失败：无法查询 nftables 状态"
            return 1
        fi
        _write_pause_file "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" "$until_val" || return 1
        if [ "$pf_q" -eq 0 ]; then
            _run_no_lock_fd nft delete table ip "$PF_NFT_TABLE" || {
                rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
                log_err "暂停端口转发失败：无法清空 table ip ${PF_NFT_TABLE}"
                return 1
            }
        fi
    fi

    _cancel_pause_resume_timers "$target"

    if [ "$minutes" -gt 0 ]; then
        local scheduled_systemd=0
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemd-run >/dev/null 2>&1 \
            && { [ -d /run/systemd/system ] || [ "${SETIP_MOCK_SYSTEMD_TIMERS:-0}" = "1" ]; }; then
            if command -v systemctl >/dev/null 2>&1; then
                _run_no_lock_fd systemctl --no-ask-password reset-failed "setip-resume-${target}.timer" "setip-resume-${target}.service" >/dev/null 2>&1 || true
            fi
            if _run_no_lock_fd systemd-run --no-ask-password --unit="setip-resume-${target}" --on-active="${minutes}m" "$SETIP_BIN_PATH" resume "$target" --if-expired >/dev/null 2>&1; then
                scheduled_systemd=1
            fi
        fi
        if [ "$scheduled_systemd" -eq 0 ] && [ "${SETIP_NO_ROOT_CHECK:-0}" != "1" ] && [ -x "$SETIP_BIN_PATH" ]; then
            local delay_sec=$((minutes * 60))
            local pid_file="${SETIP_DIR}/.pause_resume_${target}.pid"
            (
                [ -n "${_SETIP_LOCK_FD:-}" ] && exec {_SETIP_LOCK_FD}>&- 2>/dev/null || true
                if command -v setsid >/dev/null 2>&1; then
                    setsid bash -c 'spid=""; trap '\''[ -n "${spid:-}" ] && kill "$spid" 2>/dev/null || true; exit 0'\'' HUP INT TERM; sleep "$1" & spid=$!; wait "$spid" || exit 0; exec "$2" resume "$3" --if-expired' _ "$delay_sec" "$SETIP_BIN_PATH" "$target" </dev/null >/dev/null 2>&1 &
                else
                    nohup bash -c 'spid=""; trap '\''[ -n "${spid:-}" ] && kill "$spid" 2>/dev/null || true; exit 0'\'' HUP INT TERM; sleep "$1" & spid=$!; wait "$spid" || exit 0; exec "$2" resume "$3" --if-expired' _ "$delay_sec" "$SETIP_BIN_PATH" "$target" </dev/null >/dev/null 2>&1 &
                fi
                printf '%s\n' "$!" > "$pid_file" 2>/dev/null || true
            )
        fi
    fi

    invalidate_session_caches || true
    local desc="全部规则"
    case "$target" in
        fw) desc="防火墙" ;;
        pf) desc="端口转发" ;;
    esac
    if [ "$minutes" -gt 0 ]; then
        log_ok "已暂停 ${desc}（${minutes} 分钟后自动恢复）"
    else
        log_ok "已暂停 ${desc}（手动恢复: setip resume ${target}）"
    fi
    return 0
}

pause_modules() {
    local target="${1:-all}"
    local minutes="${2:-0}"
    case "$target" in
        fw|pf|all) ;;
        *)
            log_err "无效的暂停目标: '${target}'（支持 fw / pf / all）"
            return 1
            ;;
    esac
    if ! [[ "$minutes" =~ ^[0-9]{1,6}$ ]]; then
        log_err "无效的暂停分钟数: '${minutes}'（须为 0-999999 的整数）"
        return 1
    fi
    minutes="$((10#$minutes))"
    local until_val="-1"
    if [ "$minutes" -gt 0 ]; then
        local now_ts=""
        now_ts="$(date +%s 2>/dev/null || printf '0')"
        if ! [[ "$now_ts" =~ ^[1-9][0-9]*$ ]]; then
            log_err "无法获取当前时间戳，无法设置定时自动恢复"
            return 1
        fi
        until_val=$((now_ts + minutes * 60))
    fi
    _run_locked_op 0 0 _pause_modules_locked "$target" "$minutes" "$until_val"
}

_resume_modules_locked() {
    local target="${1:-all}"
    local if_expired="${2:-0}"
    load_config || return 1

    local do_fw=0 do_pf=0
    if [ "$target" = "fw" ] || [ "$target" = "all" ]; then
        if [ "$if_expired" -eq 1 ]; then
            if _is_pause_file_expired fw; then
                do_fw=1
            fi
        else
            do_fw=1
        fi
    fi
    if [ "$target" = "pf" ] || [ "$target" = "all" ]; then
        if [ "$if_expired" -eq 1 ]; then
            if _is_pause_file_expired pf; then
                do_pf=1
            fi
        else
            do_pf=1
        fi
    fi

    if [ "$if_expired" -eq 1 ] && [ "$do_fw" -eq 0 ] && [ "$do_pf" -eq 0 ]; then
        return 0
    fi

    if [ "$if_expired" -eq 1 ]; then
        [ "$do_fw" -eq 1 ] && _cancel_pause_resume_timers fw
        [ "$do_pf" -eq 1 ] && _cancel_pause_resume_timers pf
    else
        _cancel_pause_resume_timers "$target"
    fi

    local pause_fw_file="${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}"
    local pause_pf_file="${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}"

    if [ "$do_fw" -eq 1 ]; then
        if [ "$ENABLE_FW" = "yes" ] && _fw_rules_need_generation; then
            if _is_fw_blocked_by_unconfirmed; then
                rm -f -- "$pause_fw_file" 2>/dev/null || true
                log_warn "防火墙存在未确认回滚标记，已取消暂停但未自动加载，请先确认或按 r 还原"
            elif [ -s "$RULES_NFT" ]; then
                _run_no_lock_fd nft -f "$RULES_NFT" || {
                    log_err "恢复防火墙规则失败: ${RULES_NFT}"
                    return 1
                }
                rm -f -- "$pause_fw_file" 2>/dev/null || true
                log_ok "已恢复防火墙规则（表: table inet ${NFT_TABLE}）"
            else
                _SETIP_RESUMING_PAUSE=1 _apply_fw_only_locked prefer_cache || return 1
                rm -f -- "$pause_fw_file" 2>/dev/null || true
            fi
        else
            rm -f -- "$pause_fw_file" 2>/dev/null || true
            log_ok "已取消防火墙暂停"
        fi
    fi

    if [ "$do_pf" -eq 1 ]; then
        if [ "$ENABLE_PF" = "yes" ] && _has_pf_rules; then
            if [ -s "$PF_NFT" ]; then
                _run_no_lock_fd nft -f "$PF_NFT" || {
                    log_err "恢复端口转发规则失败: ${PF_NFT}"
                    return 1
                }
                rm -f -- "$pause_pf_file" 2>/dev/null || true
                sync_forward_sysctl 1 || return 1
                sync_pf_forward_compat 1 || return 1
                log_ok "已恢复端口转发规则（表: table ip ${PF_NFT_TABLE}）"
            else
                _SETIP_RESUMING_PAUSE=1 _apply_pf_only_locked || return 1
                rm -f -- "$pause_pf_file" 2>/dev/null || true
            fi
        else
            rm -f -- "$pause_pf_file" 2>/dev/null || true
            log_ok "已取消端口转发暂停"
        fi
    fi

    invalidate_session_caches || true
    return 0
}

resume_modules() {
    local target="${1:-all}"
    local mode="${2:-}"
    local if_expired=0
    case "$target" in
        fw|pf|all) ;;
        *)
            log_err "无效的恢复目标: '${target}'（支持 fw / pf / all）"
            return 1
            ;;
    esac
    case "$mode" in
        "") ;;
        --if-expired) if_expired=1 ;;
        *)
            log_err "无效的恢复选项: '${mode}'"
            return 1
            ;;
    esac
    _run_locked_op 0 0 _resume_modules_locked "$target" "$if_expired"
}

_has_docker_systemd_unit() {
    local sys_dir="${1:-${SETIP_SYSTEMD_DIR:-/etc/systemd/system}}"
    local d=""
    for d in "$sys_dir" /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
        [ -n "$d" ] || continue
        if [ -f "${d}/docker.service" ] || [ -L "${d}/docker.service" ]; then
            return 0
        fi
    done
    return 1
}

sync_systemd() {
    if [ "$SETIP_SKIP_SYSTEMD" = "1" ]; then
        return 0
    fi
    local unit_path="${SETIP_SYSTEMD_DIR}/${SYSTEMD_UNIT}"
    local docker_dropin_dir="${SETIP_SYSTEMD_DIR}/docker.service.d"
    local docker_dropin="${docker_dropin_dir}/setip-forward.conf"
    if [ ! -f "$RULES_NFT" ] && [ ! -f "$PF_NFT" ]; then
        local need_reload=0
        if [ -f "$unit_path" ]; then
            if command -v systemctl >/dev/null 2>&1; then
                _run_no_lock_fd systemctl --no-ask-password disable --now "$SYSTEMD_UNIT" >/dev/null 2>&1 || true
            fi
            rm -f -- "$unit_path" || return 1
            need_reload=1
            log_info "已清理闲置的 systemd 服务: ${SYSTEMD_UNIT}"
        fi
        if [ -f "$docker_dropin" ]; then
            rm -f -- "$docker_dropin" || return 1
            rmdir "$docker_dropin_dir" 2>/dev/null || true
            need_reload=1
        fi
        if [ "$need_reload" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
            _run_no_lock_fd systemctl --no-ask-password daemon-reload >/dev/null 2>&1 || true
        fi
        return 0
    fi

    mkdir -p "$SETIP_SYSTEMD_DIR" || return 1
    local nft_bin=""
    nft_bin="$(command -v nft 2>/dev/null || printf '/usr/sbin/nft')"
    local pause_fw="${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}"
    local pause_pf="${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}"

    case "${RULES_NFT}${PF_NFT}${pause_fw}${pause_pf}${nft_bin}" in
        *\'*|*\"*|*\\*|*$'\n'*|*$'\r'*|*\$*)
            log_err "systemd 单元规则路径包含不安全特殊字符，拒绝生成 ${unit_path}"
            return 1
            ;;
    esac

    local esc_rules="${RULES_NFT//%/%%}"
    local esc_pf="${PF_NFT//%/%%}"
    local esc_pause_fw="${pause_fw//%/%%}"
    local esc_pause_pf="${pause_pf//%/%%}"
    local esc_nft="${nft_bin//%/%%}"
    local mark_spec="${PF_CONNMARK:-0x5e710000}/${PF_CONNMARK_MASK:-0xffff0000}"

    _write_file_atomic "$unit_path" 0644 <<EOF || return 1
[Unit]
Description=Load setip GeoIP & Port Forwarding nftables rules (offline)
Wants=network-pre.target
After=network-pre.target nftables.service ufw.service netfilter-persistent.service firewalld.service
Before=network-online.target
ConditionPathExists=|${esc_rules}
ConditionPathExists=|${esc_pf}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'rc=0; now_ts=\$\$(date +%%s 2>/dev/null || printf "0"); for pf in "${esc_pause_fw}" "${esc_pause_pf}"; do if [ -f "\$\$pf" ]; then u=\$\$(sed -n "s/^until=//p" "\$\$pf" 2>/dev/null | head -n 1 | tr -d " \t\r\n"); case "\$\$u" in -1) ;; ""|*[!0-9]*) rm -f -- "\$\$pf" 2>/dev/null || true ;; *) case "\$\$now_ts" in ""|0|*[!0-9]*) ;; *) [ "\$\$now_ts" -ge "\$\$u" ] && rm -f -- "\$\$pf" 2>/dev/null || true ;; esac ;; esac; fi; done; if [ ! -f "${esc_pause_fw}" ] && [ -f "${esc_rules}" ]; then "${esc_nft}" -f "${esc_rules}" || rc=1; fi; if [ ! -f "${esc_pause_pf}" ] && [ -f "${esc_pf}" ]; then if "${esc_nft}" -f "${esc_pf}"; then sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || printf "1\n" > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true; for ipt in iptables iptables-nft iptables-legacy; do command -v "\$\$ipt" >/dev/null 2>&1 || continue; iw=""; "\$\$ipt" -w 5 -S FORWARD >/dev/null 2>&1 && iw="-w 5"; if "\$\$ipt" \$\$iw -nL DOCKER-USER >/dev/null 2>&1; then "\$\$ipt" \$\$iw -C DOCKER-USER -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || "\$\$ipt" \$\$iw -I DOCKER-USER 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT || rc=1; elif "\$\$ipt" \$\$iw -S FORWARD 2>/dev/null | grep -qE -- "(-P FORWARD (DROP|REJECT)|ufw-before-forward|ufw-reject-forward)"; then "\$\$ipt" \$\$iw -C FORWARD -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || "\$\$ipt" \$\$iw -I FORWARD 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT || rc=1; fi; done; if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then if "${esc_nft}" list chain inet firewalld filter_FORWARD 2>/dev/null | grep -q "policy drop"; then firewall-cmd --direct --query-rule ipv4 filter FORWARD 0 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || firewall-cmd --direct --add-rule ipv4 filter FORWARD 0 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || true; fi; fi; else rc=1; fi; fi; exit \$\$rc'

[Install]
WantedBy=multi-user.target
EOF

    local has_docker_unit=0
    if [ -f "${SETIP_SYSTEMD_DIR}/docker.service" ] || [ -L "${SETIP_SYSTEMD_DIR}/docker.service" ]; then
        has_docker_unit=1
    elif [ -d /run/systemd/system ] || [ "${SETIP_MOCK_SYSTEMD_TIMERS:-0}" = "1" ]; then
        if _has_docker_systemd_unit "$SETIP_SYSTEMD_DIR"; then
            has_docker_unit=1
        fi
    fi

    if [ -f "$PF_NFT" ] && [ "$has_docker_unit" -eq 1 ]; then
        mkdir -p "$docker_dropin_dir" || return 1
        _write_file_atomic "$docker_dropin" 0644 <<EOF || return 1
[Service]
ExecStartPost=-/bin/sh -c 'if [ -f "${esc_pf}" ]; then if [ -f "${esc_pause_pf}" ]; then now_ts=\$\$(date +%%s 2>/dev/null || printf "0"); u=\$\$(sed -n "s/^until=//p" "${esc_pause_pf}" 2>/dev/null | head -n 1 | tr -d " \t\r\n"); case "\$\$u" in -1) exit 0 ;; ""|*[!0-9]*) ;; *) case "\$\$now_ts" in ""|0|*[!0-9]*) exit 0 ;; *) [ "\$\$now_ts" -ge "\$\$u" ] || exit 0 ;; esac ;; esac; fi; for ipt in iptables iptables-nft iptables-legacy; do command -v "\$\$ipt" >/dev/null 2>&1 || continue; iw=""; "\$\$ipt" -w 5 -S FORWARD >/dev/null 2>&1 && iw="-w 5"; if "\$\$ipt" \$\$iw -nL DOCKER-USER >/dev/null 2>&1; then "\$\$ipt" \$\$iw -C DOCKER-USER -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || "\$\$ipt" \$\$iw -I DOCKER-USER 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT || true; fi; done; fi'
EOF
    elif [ -f "$docker_dropin" ]; then
        rm -f -- "$docker_dropin" || return 1
        rmdir "$docker_dropin_dir" 2>/dev/null || true
    fi

    if command -v systemctl >/dev/null 2>&1; then
        _run_no_lock_fd systemctl --no-ask-password daemon-reload >/dev/null 2>&1 \
            || log_warn "systemctl daemon-reload 失败，开机持久化可能不生效"
        if [ -d /run/systemd/system ]; then
            if ! _run_no_lock_fd systemctl --no-ask-password enable "$SYSTEMD_UNIT" >/dev/null 2>&1; then
                log_err "systemctl enable ${SYSTEMD_UNIT} 失败：重启后不会自动加载规则（请手动执行 systemctl enable ${SYSTEMD_UNIT} 检查）"
                return 1
            fi
        else
            log_warn "未检测到运行中的 systemd（可能为容器环境），已跳过 enable；重启持久化需在宿主机确认"
        fi
    fi
}

has_pf_domain_rules() {
    [ "$ENABLE_PF" = "yes" ] || return 1
    local r="" _lp="" thost="" _tp="" _pr="" _lb="" state=""
    for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        [ -z "$r" ] && continue
        if ! _parse_pf_rule "$r" _lp thost _tp _pr _lb state; then
            continue
        fi
        [ "$state" = "off" ] && continue
        [ -z "$thost" ] && continue
        if ! is_ipv4_addr "$thost"; then
            return 0
        fi
    done
    return 1
}

# 安全过滤 crontab 文本行：区分 rc=1（全部被过滤为空）与 rc>=2（正则/命令异常，严禁清空 crontab）
_grep_filter_out() {
    local mode="$1"
    local pattern="$2"
    local input="$3"
    [ -z "$input" ] && return 0
    local out="" rc=0
    out="$(grep "$mode" -- "$pattern" <<< "$input")" || rc=$?
    if [ "$rc" -gt 1 ]; then
        log_err "crontab 过滤异常（grep 退出码 ${rc}），已中止修改以保护现有定时任务"
        return 1
    fi
    if [ "$rc" -eq 0 ]; then
        printf '%s' "$out"
    fi
    return 0
}

# 安全读取当前用户 crontab：无定时任务返回 0 且输出空；真实权限/IO 异常报错并返回 1（防止误清空现有任务）
_read_current_crontab() {
    local out="" err_file="" rc=0
    err_file="$(mktemp "${TMPDIR:-/tmp}/setip-cron-err.XXXXXX" 2>/dev/null)" || err_file=""
    if [ -n "$err_file" ]; then
        out="$(_run_no_lock_fd env LC_ALL=C crontab -l 2>"$err_file")" || rc=$?
    else
        out="$(_run_no_lock_fd env LC_ALL=C crontab -l 2>/dev/null)" || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        if [ -n "$err_file" ]; then
            rm -f -- "$err_file" 2>/dev/null || true
        fi
        printf '%s' "$out"
        return 0
    fi
    local err_msg=""
    if [ -n "$err_file" ] && [ -f "$err_file" ]; then
        err_msg="$(< "$err_file")"
        rm -f -- "$err_file" 2>/dev/null || true
    fi
    _trim_var err_msg
    if [ "$rc" -eq 1 ] && { [ -z "$err_msg" ] || [[ "${err_msg,,}" == *"no crontab"* ]] || [[ "${err_msg,,}" == *"no such file"* ]]; }; then
        return 0
    fi
    log_err "读取当前 crontab 失败（退出码 ${rc}${err_msg:+: ${err_msg}}），已中止修改以保护现有定时任务"
    return 1
}

_filter_setip_cron_lines() {
    local bin_path="${1:-}"
    local raw_crontab="${2:-}"
    [ -n "$raw_crontab" ] || return 0
    local filtered="$raw_crontab"
    filtered="$(_grep_filter_out -vF "$CRON_TAG" "$filtered")" || return 1
    filtered="$(_grep_filter_out -vF "$PF_CRON_TAG" "$filtered")" || return 1
    local bin_clean="${bin_path%/}"
    if [ -n "$bin_clean" ]; then
        local escaped_bin=""
        escaped_bin="$(escape_ere "$bin_clean")"
        local bin_re="['\"]?${escaped_bin}['\"]?[[:space:]]+(update|pf-refresh)"
        filtered="$(_grep_filter_out -vE "$bin_re" "$filtered")" || return 1
    fi
    printf '%s' "$filtered"
    return 0
}

_write_crontab_or_clear() {
    local new_tab="${1:-}"
    local had_prev="${2:-0}"
    if [ -n "${new_tab//[[:space:]]/}" ]; then
        if ! printf '%s\n' "$new_tab" | _run_no_lock_fd crontab -; then
            log_err "写入 crontab 失败，请检查 Cron 表达式或系统权限"
            return 1
        fi
    elif [ -n "$had_prev" ] && [ "$had_prev" != "0" ]; then
        _run_no_lock_fd crontab -r >/dev/null 2>&1 || true
    fi
    return 0
}

_cron_field_to_cal() {
    local val="$1"
    local kind="$2"
    if [ "$val" = "*" ]; then
        printf '*'
        return 0
    fi
    if [[ "$val" =~ ^\*/([1-9][0-9]*)$ ]]; then
        local step="${BASH_REMATCH[1]}"
        if [ "$kind" = "min" ] || [ "$kind" = "hour" ]; then
            printf '0/%s' "$step"
        else
            printf '1/%s' "$step"
        fi
        return 0
    fi
    if [[ "$val" =~ ^[0-9]+$ ]]; then
        local n=$((10#$val))
        if [ "$kind" = "min" ] && [ "$n" -ge 0 ] && [ "$n" -le 59 ]; then
            printf '%02d' "$n"
            return 0
        elif [ "$kind" = "hour" ] && [ "$n" -ge 0 ] && [ "$n" -le 23 ]; then
            printf '%02d' "$n"
            return 0
        elif [ "$kind" = "dom" ] && [ "$n" -ge 1 ] && [ "$n" -le 31 ]; then
            printf '%02d' "$n"
            return 0
        elif [ "$kind" = "mon" ] && [ "$n" -ge 1 ] && [ "$n" -le 12 ]; then
            printf '%02d' "$n"
            return 0
        fi
        return 1
    fi
    local conv="${val//-/..}"
    if [[ "$conv" =~ ^[0-9.,/]+$ ]]; then
        printf '%s' "$conv"
        return 0
    fi
    return 1
}

_cron_to_systemd_calendar() {
    local sched="${1:-}"
    local m="" h="" dom="" mon="" dow=""
    read -r m h dom mon dow <<< "$sched" || {
        printf 'weekly'
        return 0
    }
    local cm="" ch="" cdom="" cmon="" cdow=""
    cm="$(_cron_field_to_cal "$m" min)" || { printf 'weekly'; return 0; }
    ch="$(_cron_field_to_cal "$h" hour)" || { printf 'weekly'; return 0; }
    cdom="$(_cron_field_to_cal "$dom" dom)" || { printf 'weekly'; return 0; }
    cmon="$(_cron_field_to_cal "$mon" mon)" || { printf 'weekly'; return 0; }

    if [ "$dow" != "*" ]; then
        local -a dow_names=("Sun" "Mon" "Tue" "Wed" "Thu" "Fri" "Sat" "Sun")
        local -a dow_parts=()
        local -a out_dow=()
        local dp d_start d_end
        IFS=',' read -ra dow_parts <<< "$dow"
        for dp in ${dow_parts[@]+"${dow_parts[@]}"}; do
            if [[ "$dp" =~ ^([0-7])$ ]]; then
                out_dow+=("${dow_names[${BASH_REMATCH[1]}]}")
            elif [[ "$dp" =~ ^([0-7])-([0-7])$ ]]; then
                d_start="${BASH_REMATCH[1]}"
                d_end="${BASH_REMATCH[2]}"
                out_dow+=("${dow_names[$d_start]}..${dow_names[$d_end]}")
            else
                printf 'weekly'
                return 0
            fi
        done
        local IFS=','
        cdow="${out_dow[*]} "
    fi

    local cand="${cdow}*-${cmon}-${cdom} ${ch}:${cm}:00"
    if [ "${SETIP_MOCK_SYSTEMD_TIMERS:-0}" != "1" ] && command -v systemd-analyze >/dev/null 2>&1; then
        if ! systemd-analyze calendar "$cand" >/dev/null 2>&1; then
            printf 'weekly'
            return 0
        fi
    fi
    printf '%s' "$cand"
    return 0
}

# shellcheck disable=SC2120
cleanup_systemd_timers() {
    local sys_dir="${1:-${SETIP_SYSTEMD_DIR:-/etc/systemd/system}}"
    local unit_name="" unit_path="" removed=0
    local -a timer_units=(
        "${SYSTEMD_UPDATE_TIMER:-setip-update.timer}"
        "${SYSTEMD_PF_TIMER:-setip-pf-refresh.timer}"
        "setip-resume-fw.timer"
        "setip-resume-pf.timer"
        "setip-resume-all.timer"
    )
    local -a all_units=(
        "${SYSTEMD_UPDATE_TIMER:-setip-update.timer}"
        "${SYSTEMD_UPDATE_SERVICE:-setip-update.service}"
        "${SYSTEMD_PF_TIMER:-setip-pf-refresh.timer}"
        "${SYSTEMD_PF_SERVICE:-setip-pf-refresh.service}"
        "setip-resume-fw.timer"
        "setip-resume-fw.service"
        "setip-resume-pf.timer"
        "setip-resume-pf.service"
        "setip-resume-all.timer"
        "setip-resume-all.service"
    )
    if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        for unit_name in "${timer_units[@]}"; do
            if [ -f "${sys_dir}/${unit_name}" ]; then
                _run_no_lock_fd systemctl --no-ask-password disable --now "$unit_name" >/dev/null 2>&1 || true
            fi
        done
        for unit_name in setip-resume-fw.timer setip-resume-fw.service setip-resume-pf.timer setip-resume-pf.service setip-resume-all.timer setip-resume-all.service; do
            _run_no_lock_fd systemctl --no-ask-password stop "$unit_name" >/dev/null 2>&1 || true
            _run_no_lock_fd systemctl --no-ask-password reset-failed "$unit_name" >/dev/null 2>&1 || true
        done
    fi
    for unit_name in "${all_units[@]}"; do
        unit_path="${sys_dir}/${unit_name}"
        if [ -f "$unit_path" ]; then
            rm -f -- "$unit_path" || true
            removed=$((removed + 1))
        fi
    done
    local docker_dropin="${sys_dir}/docker.service.d/setip-forward.conf"
    if [ -f "$docker_dropin" ]; then
        rm -f -- "$docker_dropin" || true
        rmdir "${sys_dir}/docker.service.d" 2>/dev/null || true
        removed=$((removed + 1))
    fi
    if [ "$removed" -gt 0 ] && [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        _run_no_lock_fd systemctl --no-ask-password daemon-reload >/dev/null 2>&1 || true
    fi
    return 0
}

has_active_systemd_timers() {
    local sys_dir="${SETIP_SYSTEMD_DIR:-/etc/systemd/system}"
    local u_timer="${SYSTEMD_UPDATE_TIMER:-setip-update.timer}"
    local p_timer="${SYSTEMD_PF_TIMER:-setip-pf-refresh.timer}"
    [ -f "${sys_dir}/${u_timer}" ] || [ -f "${sys_dir}/${p_timer}" ] || return 1
    if [ "${SETIP_MOCK_SYSTEMD_TIMERS:-0}" = "1" ]; then
        return 0
    fi
    if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        if [ -f "${sys_dir}/${u_timer}" ] && { systemctl is-enabled -q "$u_timer" 2>/dev/null || systemctl is-active -q "$u_timer" 2>/dev/null; }; then
            return 0
        fi
        if [ -f "${sys_dir}/${p_timer}" ] && { systemctl is-enabled -q "$p_timer" 2>/dev/null || systemctl is-active -q "$p_timer" 2>/dev/null; }; then
            return 0
        fi
    fi
    return 1
}

_sync_systemd_timers() {
    local need_geoip="$1"
    local need_pf="$2"
    local sys_dir="${SETIP_SYSTEMD_DIR:-/etc/systemd/system}"
    local u_svc="${SYSTEMD_UPDATE_SERVICE:-setip-update.service}"
    local u_timer="${SYSTEMD_UPDATE_TIMER:-setip-update.timer}"
    local p_svc="${SYSTEMD_PF_SERVICE:-setip-pf-refresh.service}"
    local p_timer="${SYSTEMD_PF_TIMER:-setip-pf-refresh.timer}"

    case "${SETIP_BIN_PATH}${LOG_FILE}${PF_LOG_FILE}" in
        *\'*|*\"*|*\\*|*$'\n'*|*$'\r'*|*\$*)
            log_err "systemd timer 路径包含不安全特殊字符，拒绝生成定时单元"
            return 1
            ;;
    esac
    if [ -L "${LOG_FILE:-}" ] || [ -L "${PF_LOG_FILE:-}" ]; then
        log_err "安全校验失败：日志路径不能为符号链接"
        return 1
    fi

    mkdir -p "$sys_dir" || return 1
    local changed=0

    if [ "$need_geoip" -eq 1 ]; then
        local on_cal=""
        on_cal="$(_cron_to_systemd_calendar "$CRON_SCHEDULE")"
        cat > "${sys_dir}/${u_svc}" <<EOF || return 1
[Unit]
Description=setip GeoIP auto update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ ! -L "${LOG_FILE}" ] && "${SETIP_BIN_PATH}" update >> "${LOG_FILE}" 2>&1'
EOF
        cat > "${sys_dir}/${u_timer}" <<EOF || return 1
[Unit]
Description=setip GeoIP auto update timer

[Timer]
OnCalendar=${on_cal}
RandomizedDelaySec=120
Persistent=true

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "${sys_dir}/${u_svc}" "${sys_dir}/${u_timer}" || true
        changed=1
    else
        if [ -f "${sys_dir}/${u_timer}" ] && command -v systemctl >/dev/null 2>&1; then
            _run_no_lock_fd systemctl --no-ask-password disable --now "$u_timer" >/dev/null 2>&1 || true
            changed=1
        fi
        rm -f -- "${sys_dir}/${u_timer}" "${sys_dir}/${u_svc}" 2>/dev/null || true
    fi

    if [ "$need_pf" -eq 1 ]; then
        cat > "${sys_dir}/${p_svc}" <<EOF || return 1
[Unit]
Description=setip port forwarding DNS refresh

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ ! -L "${PF_LOG_FILE}" ] && "${SETIP_BIN_PATH}" pf-refresh >> "${PF_LOG_FILE}" 2>&1'
EOF
        cat > "${sys_dir}/${p_timer}" <<EOF || return 1
[Unit]
Description=setip port forwarding DNS refresh timer

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "${sys_dir}/${p_svc}" "${sys_dir}/${p_timer}" || true
        changed=1
    else
        if [ -f "${sys_dir}/${p_timer}" ] && command -v systemctl >/dev/null 2>&1; then
            _run_no_lock_fd systemctl --no-ask-password disable --now "$p_timer" >/dev/null 2>&1 || true
            changed=1
        fi
        rm -f -- "${sys_dir}/${p_timer}" "${sys_dir}/${p_svc}" 2>/dev/null || true
    fi

    if [ "$changed" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
        if ! _run_no_lock_fd systemctl --no-ask-password daemon-reload >/dev/null 2>&1; then
            log_err "systemd daemon-reload 失败，无法同步定时任务"
            return 1
        fi
        if [ "$need_geoip" -eq 1 ]; then
            if ! _run_no_lock_fd systemctl --no-ask-password enable --now "$u_timer" >/dev/null 2>&1; then
                log_err "启用 systemd 定时器失败: ${u_timer}"
                return 1
            fi
        fi
        if [ "$need_pf" -eq 1 ]; then
            if ! _run_no_lock_fd systemctl --no-ask-password enable --now "$p_timer" >/dev/null 2>&1; then
                log_err "启用 systemd 定时器失败: ${p_timer}"
                return 1
            fi
        fi
    fi
    return 0
}

sync_cron() {
    if [ "$SETIP_SKIP_CRON" = "1" ]; then
        return 0
    fi

    local need_geoip_cron=0
    local need_pf_cron=0
    if [ "$ENABLE_CRON" = "yes" ]; then
        if ! validate_cron_schedule "$CRON_SCHEDULE"; then
            log_err "无效的定时任务 Cron 表达式: '${CRON_SCHEDULE}'（应为标准 5 段格式，如 '30 4 * * 2'）"
            return 1
        fi
        need_geoip_cron=1
    fi
    if [ "$ENABLE_PF" = "yes" ] && [ "$PF_DNS_CRON" = "yes" ] && has_pf_domain_rules; then
        need_pf_cron=1
    fi

    local use_systemd_timers=0
    if [ "${SETIP_NO_ROOT_CHECK:-0}" = "1" ] && [ "${SETIP_MOCK_SYSTEMD_TIMERS:-0}" = "1" ]; then
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ]; then
            use_systemd_timers=1
        fi
    elif ! command -v crontab >/dev/null 2>&1; then
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
            use_systemd_timers=1
        elif [ "$need_geoip_cron" -eq 1 ] || [ "$need_pf_cron" -eq 1 ]; then
            log_err "系统未安装 crontab 且无可用 systemd，无法启用定时自动更新"
            return 1
        else
            return 0
        fi
    fi

    if [ "$need_geoip_cron" -eq 1 ] || [ "$need_pf_cron" -eq 1 ]; then
        if [ ! -x "$SETIP_BIN_PATH" ]; then
            local self_src="${BASH_SOURCE[0]:-}"
            local bin_dir=""
            bin_dir="$(dirname "$SETIP_BIN_PATH")"
            if [ "$SETIP_NO_ROOT_CHECK" = "1" ]; then
                if [ -d "$bin_dir" ] && [ -w "$bin_dir" ] && [ -n "$self_src" ] && [ -f "$self_src" ]; then
                    if [ -e "$SETIP_BIN_PATH" ] && [ "$self_src" -ef "$SETIP_BIN_PATH" ]; then
                        chmod 0755 "$SETIP_BIN_PATH" 2>/dev/null || true
                    elif install -m 0755 "$self_src" "$SETIP_BIN_PATH" 2>/dev/null; then
                        log_ok "已自动安装可执行命令至 ${SETIP_BIN_PATH}（供定时任务调用）"
                    else
                        log_warn "未检测到可执行命令 ${SETIP_BIN_PATH}，定时任务可能无法正常触发！"
                    fi
                else
                    log_warn "未检测到可执行命令 ${SETIP_BIN_PATH}，定时任务可能无法正常触发（请先安装至 ${SETIP_BIN_PATH}）"
                fi
            elif [ "$(id -u)" -eq 0 ] && [ -n "$self_src" ] && [ -f "$self_src" ]; then
                if [ -e "$SETIP_BIN_PATH" ] && [ "$self_src" -ef "$SETIP_BIN_PATH" ]; then
                    chmod 0755 "$SETIP_BIN_PATH" || log_warn "设置 ${SETIP_BIN_PATH} 可执行权限失败！"
                elif mkdir -p "$bin_dir" && install -m 0755 "$self_src" "$SETIP_BIN_PATH"; then
                    log_ok "已自动安装可执行命令至 ${SETIP_BIN_PATH}（供定时任务调用）"
                else
                    log_warn "自动安装 ${SETIP_BIN_PATH} 失败，定时任务可能无法正常触发！"
                fi
            else
                log_warn "未检测到可执行命令 ${SETIP_BIN_PATH}，定时任务可能无法正常触发（请手动安装至 ${SETIP_BIN_PATH}）"
            fi
        fi
    fi

    if [ "$use_systemd_timers" -eq 1 ]; then
        _sync_systemd_timers "$need_geoip_cron" "$need_pf_cron"
        return $?
    fi

    if [ -f "${SETIP_SYSTEMD_DIR}/${SYSTEMD_UPDATE_TIMER:-setip-update.timer}" ] \
        || [ -f "${SETIP_SYSTEMD_DIR}/${SYSTEMD_PF_TIMER:-setip-pf-refresh.timer}" ]; then
        cleanup_systemd_timers || true
    fi

    if [ -L "${LOG_FILE:-}" ] || [ -L "${PF_LOG_FILE:-}" ]; then
        log_err "安全校验失败：日志路径不能为符号链接"
        return 1
    fi
    local current="" filtered="" had_prev=0
    current="$(_read_current_crontab)" || return 1
    if [ -n "$current" ]; then
        had_prev=1
        filtered="$(_filter_setip_cron_lines "$SETIP_BIN_PATH" "$current")" || return 1
    fi

    local new_tab="$filtered"

    if [ "$need_geoip_cron" -eq 1 ]; then
        local geoip_line="${CRON_SCHEDULE} [ ! -L \"${LOG_FILE}\" ] && \"${SETIP_BIN_PATH}\" update >> \"${LOG_FILE}\" 2>&1 ${CRON_TAG}"
        if [ -n "$new_tab" ]; then
            new_tab="${new_tab}"$'\n'"${geoip_line}"
        else
            new_tab="$geoip_line"
        fi
    fi

    if [ "$need_pf_cron" -eq 1 ]; then
        local pf_line="*/5 * * * * [ ! -L \"${PF_LOG_FILE}\" ] && \"${SETIP_BIN_PATH}\" pf-refresh >> \"${PF_LOG_FILE}\" 2>&1 ${PF_CRON_TAG}"
        if [ -n "$new_tab" ]; then
            new_tab="${new_tab}"$'\n'"${pf_line}"
        else
            new_tab="$pf_line"
        fi
    fi

    _write_crontab_or_clear "$new_tab" "$had_prev"
}

# ==================== 旧版残留检测、单次引用全扫与清理 ====================

_is_geoip_include_dir() {
    local clean_dir="$1"
    local inc_prefix="$2"
    local out_dir="$3"
    { [ -n "$inc_prefix" ] && [ "$clean_dir" = "$inc_prefix" ]; } \
        || { [ -n "$out_dir" ] && [ "$clean_dir" = "$out_dir" ]; } \
        || [ "$clean_dir" = "geoip" ] \
        || [[ "$clean_dir" == */geoip ]]
}

# 针对 Docker/Podman 分离子挂载场景：仅当容器真实挂载当前 out_dir 时，反查其 /data 宿主机源目录
_inspect_container_npm_data() {
    local out_dir="$1"
    local rt="" cname="${NPM_CONTAINER:-}"
    [ -n "$cname" ] || return 1

    local -a rts=()
    case "${NPM_RUNTIME:-auto}" in
        docker|podman) rts=("$NPM_RUNTIME") ;;
        *) rts=(docker podman) ;;
    esac

    local mount_fmt=$'{{range .Mounts}}{{.Destination}}|{{.Source}}|{{.Type}}\n{{end}}'
    local mounts_out="" m_line="" m_dest="" m_src=""
    local data_src="" owns_out_dir=0

    for rt in "${rts[@]}"; do
        command -v "$rt" >/dev/null 2>&1 || continue
        mounts_out="$(_run_no_lock_fd "$rt" inspect --format "$mount_fmt" "$cname" 2>/dev/null || true)"
        [ -n "$mounts_out" ] || continue
        data_src=""
        owns_out_dir=0
        while IFS= read -r m_line; do
            [ -z "$m_line" ] && continue
            if [[ "$m_line" == *"|"* ]]; then
                IFS='|' read -r m_dest m_src _ <<< "$m_line"
                m_dest="$(strip_trailing_slash "$m_dest")"
                m_src="$(strip_trailing_slash "$m_src")"
                if [ -n "$m_src" ] && [ "$m_src" = "$out_dir" ]; then
                    owns_out_dir=1
                fi
                if [ "$m_dest" = "/data" ] && [ -n "$m_src" ]; then
                    data_src="$m_src"
                    if [ "${m_src}/geoip" = "$out_dir" ] || [[ "$out_dir" == "${m_src}/"* ]]; then
                        owns_out_dir=1
                    fi
                fi
            fi
        done <<< "$mounts_out"

        if [ "$owns_out_dir" -eq 1 ]; then
            printf '%s\t%s\n' "$rt" "$data_src"
            return 0
        fi
    done
    return 1
}

# 单次全扫 NPM/Nginx 站点配置目录，每行严格输出 2 列 TSV "<basename>\t<filepath>"（basename 必满足 ^[A-Za-z0-9_.-]+\.conf$），并设置 PROXY_HOST_DIR_FOUND=1|0
collect_proxy_host_ref_map() {
    PROXY_HOST_DIR_FOUND=0

    local -a ph_files=()
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob

    local f="" d="" container_exec_rt="" container_exec_name=""
    local out_dir=""
    out_dir="$(strip_trailing_slash "${NPM_OUT_DIR:-/opt/npm/data/geoip}")"
    if [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
        if [ -d "$SETIP_NPM_PROXY_HOST_DIR" ]; then
            PROXY_HOST_DIR_FOUND=1
            for f in "${SETIP_NPM_PROXY_HOST_DIR%/}"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi
    else
        local data_dir=""
        data_dir="$(dirname "$out_dir")"
        for d in proxy_host redirection_host dead_host stream custom; do
            if [ -d "${data_dir}/nginx/${d}" ]; then
                PROXY_HOST_DIR_FOUND=1
                for f in "${data_dir}/nginx/${d}"/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        done
        if [ -d "${data_dir}/custom_nginx" ]; then
            PROXY_HOST_DIR_FOUND=1
            for f in "${data_dir}/custom_nginx"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi

        # Docker/Podman 分离子挂载回溯：当 $(dirname "$out_dir")/nginx 不存在时，反查容器 /data 宿主机目录或只读 exec 扫描
        if [ "$PROXY_HOST_DIR_FOUND" -eq 0 ] && [ "${NPM_RUNTIME:-auto}" != "native" ]; then
            local insp_out="" insp_rt="" insp_data=""
            if insp_out="$(_inspect_container_npm_data "$out_dir" 2>/dev/null)"; then
                IFS=$'\t' read -r insp_rt insp_data <<< "$insp_out"
                if [ -n "$insp_data" ]; then
                    for d in proxy_host redirection_host dead_host stream custom; do
                        if [ -d "${insp_data}/nginx/${d}" ]; then
                            PROXY_HOST_DIR_FOUND=1
                            for f in "${insp_data}/nginx/${d}"/*.conf; do
                                [ -f "$f" ] && ph_files+=("$f")
                            done
                        fi
                    done
                    if [ -d "${insp_data}/custom_nginx" ]; then
                        PROXY_HOST_DIR_FOUND=1
                        for f in "${insp_data}/custom_nginx"/*.conf; do
                            [ -f "$f" ] && ph_files+=("$f")
                        done
                    fi
                fi
                if [ "$PROXY_HOST_DIR_FOUND" -eq 0 ] && [ -n "$insp_rt" ] && [ -n "${NPM_CONTAINER:-}" ]; then
                    if _run_no_lock_fd "$insp_rt" inspect -f '{{.State.Running}}' "$NPM_CONTAINER" 2>/dev/null | grep -qx true; then
                        container_exec_rt="$insp_rt"
                        container_exec_name="$NPM_CONTAINER"
                    fi
                fi
            fi
        fi

        if [[ "$out_dir" == /opt/1panel/* ]]; then
            if [ -d "/opt/1panel/apps/openresty/openresty/conf/conf.d" ]; then
                PROXY_HOST_DIR_FOUND=1
                for f in /opt/1panel/apps/openresty/openresty/conf/conf.d/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
            for f in /opt/1panel/www/sites/*/proxy/*.conf; do
                if [ -f "$f" ]; then
                    PROXY_HOST_DIR_FOUND=1
                    ph_files+=("$f")
                fi
            done
        elif [[ "$out_dir" == /www/server/* ]]; then
            if [ -f "/www/server/nginx/conf/nginx.conf" ]; then
                PROXY_HOST_DIR_FOUND=1
                ph_files+=("/www/server/nginx/conf/nginx.conf")
            fi
            if [ -d "/www/server/panel/vhost/nginx" ]; then
                PROXY_HOST_DIR_FOUND=1
                for f in /www/server/panel/vhost/nginx/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        elif [[ "$out_dir" == /etc/nginx || "$out_dir" == /etc/nginx/* ]] || { [ "${NPM_RUNTIME:-auto}" = "native" ] && [ "$PROXY_HOST_DIR_FOUND" -eq 0 ]; }; then
            if [ -f "/etc/nginx/nginx.conf" ]; then
                PROXY_HOST_DIR_FOUND=1
                ph_files+=("/etc/nginx/nginx.conf")
            fi
            if [ -d "/etc/nginx/conf.d" ]; then
                PROXY_HOST_DIR_FOUND=1
                for f in /etc/nginx/conf.d/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
            if [ -d "/etc/nginx/snippets" ]; then
                PROXY_HOST_DIR_FOUND=1
                for f in /etc/nginx/snippets/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
            if [ -d "/etc/nginx/sites-enabled" ]; then
                PROXY_HOST_DIR_FOUND=1
                for f in /etc/nginx/sites-enabled/*; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        fi
    fi

    # 预先收集候选 GeoIP .conf 基名（用于展开指向 GeoIP 目录的 include 通配符，如 include /data/geoip/*.conf;）
    local -A cand_seen=()
    local -a cand_confs=()
    local c_base="" item="" short="" r="" _codes="" _target="" _state=""
    for c_base in china.conf cn.conf allow.conf cloudflare-realip.conf; do
        cand_seen[$c_base]=1
        cand_confs+=("$c_base")
    done
    for item in "${PROVINCE_LIST[@]}"; do
        IFS='|' read -r _ _ _ short <<< "$item"
        c_base="${short}.conf"
        if [[ "$c_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] && [ -z "${cand_seen[$c_base]:-}" ]; then
            cand_seen[$c_base]=1
            cand_confs+=("$c_base")
        fi
    done
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        if ! _parse_fw_rule "$r" _codes _target _state; then
            continue
        fi
        if [ -n "$_target" ] && ! is_port_target "$_target"; then
            c_base="${_target}.conf"
            if [[ "$c_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] && [ -z "${cand_seen[$c_base]:-}" ]; then
                cand_seen[$c_base]=1
                cand_confs+=("$c_base")
            fi
        fi
    done
    if [ -n "$out_dir" ] && [ -d "$out_dir" ]; then
        for f in "$out_dir"/*.conf; do
            [ -f "$f" ] || continue
            c_base="$(basename "$f")"
            if [[ "$c_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] && [ -z "${cand_seen[$c_base]:-}" ]; then
                cand_seen[$c_base]=1
                cand_confs+=("$c_base")
            fi
        done
    fi

    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi

    local awk_prog='
    /^===SETIP_FILE===/ && use_marker { cur_file = substr($0, 17); buf = ""; q = ""; next }
    /^===SETIP_DIR_FOUND===$/ && use_marker { next }
    function emit_stmt(raw, fpath,    s, c_after, val, c1, c2, n, parts, base, dir, i) {
        s = raw
        sub(/^[ \t]+/, "", s)
        sub(/[ \t]+$/, "", s)
        if (length(s) < 8 || substr(s, 1, 7) != "include") return
        c_after = substr(s, 8, 1)
        if (c_after != " " && c_after != "\t" && c_after != "\"" && c_after != sq) return
        val = substr(s, 8)
        sub(/^[ \t]+/, "", val)
        sub(/[ \t]+$/, "", val)
        if (length(val) >= 2) {
            c1 = substr(val, 1, 1)
            c2 = substr(val, length(val), 1)
            if ((c1 == "\"" && c2 == "\"") || (c1 == sq && c2 == sq)) {
                val = substr(val, 2, length(val) - 2)
            }
        }
        sub(/^[ \t]+/, "", val)
        sub(/[ \t]+$/, "", val)
        if (val == "") return
        n = split(val, parts, "/")
        base = parts[n]
        dir = ""
        if (n > 1) {
            for (i = 1; i < n; i++) {
                dir = (i == 1 ? parts[i] : dir "/" parts[i])
            }
            if (dir == "") dir = "/"
        }
        if (base != "" && !seen[dir "\t" base "\t" fpath]++) {
            printf "%s\t%s\t%s\n", dir, base, fpath
        }
    }
    {
        fpath = (use_marker ? cur_file : FILENAME)
        if (fpath == "") next
        # 语句缓冲区跨行累积：Nginx 把换行当空白，include 与路径分行书写是合法配置，
        # 旧实现每行重置 buf 会漏掉这类引用，进而把仍在使用的 .conf 误判为“无人引用”
        if (FNR == 1) { q = ""; buf = "" }
        line = $0
        sub(/\r$/, "", line)
        len = length(line)
        for (pos = 1; pos <= len; pos++) {
            ch = substr(line, pos, 1)
            if (q != "") {
                if (ch == "\\" && pos < len) {
                    buf = buf ch substr(line, pos + 1, 1)
                    pos++
                    continue
                }
                if (ch == q) {
                    q = ""
                }
                buf = buf ch
            } else {
                if (ch == "#") {
                    break
                } else if (ch == "\"" || ch == sq) {
                    q = ch
                    buf = buf ch
                } else if (ch == ";") {
                    emit_stmt(buf, fpath)
                    buf = ""
                } else if (ch == "{" || ch == "}") {
                    buf = ""
                } else {
                    buf = buf ch
                }
            }
        }
    }
    '

    local raw_refs=""
    if [ "${#ph_files[@]}" -gt 0 ]; then
        raw_refs="$(awk -v sq="'" -v use_marker=0 "$awk_prog" "${ph_files[@]}" </dev/null 2>/dev/null || true)"
    elif [ -n "$container_exec_rt" ] && [ -n "$container_exec_name" ]; then
        local c_dump=""
        c_dump="$(_run_no_lock_fd "$container_exec_rt" exec "$container_exec_name" sh -c '
            found=0
            for d in /data/nginx/proxy_host /data/nginx/redirection_host /data/nginx/dead_host /data/nginx/stream /data/nginx/custom /data/custom_nginx; do
                [ -d "$d" ] || continue
                found=1
                for f in "$d"/*.conf; do
                    [ -f "$f" ] || continue
                    printf "===SETIP_FILE===%s\n" "$f"
                    cat "$f" 2>/dev/null || true
                    printf "\n"
                done
            done
            [ "$found" -eq 1 ] && printf "===SETIP_DIR_FOUND===\n"
        ' </dev/null 2>/dev/null || true)"
        if [ -n "$c_dump" ]; then
            if grep -qxF -- '===SETIP_DIR_FOUND===' <<< "$c_dump"; then
                PROXY_HOST_DIR_FOUND=1
            fi
            raw_refs="$(awk -v sq="'" -v use_marker=1 "$awk_prog" <<< "$c_dump" 2>/dev/null || true)"
        fi
    fi

    [ -n "$raw_refs" ] || return 0

    local inc_prefix=""
    inc_prefix="$(strip_trailing_slash "${NPM_INCLUDE_PREFIX:-/data/geoip}")"
    # 仅以合法 *.conf 基名作关联数组下标（绝不将任意路径放入下标，彻底杜绝 bad array subscript）
    local -A emitted_for_base=()
    local inc_dir="" inc_base="" inc_file="" clean_dir="" cand=""
    while IFS=$'\t' read -r inc_dir inc_base inc_file || [ -n "${inc_base:-}" ]; do
        [ -n "${inc_base:-}" ] || continue
        [ -n "${inc_file:-}" ] || continue
        clean_dir="$(strip_trailing_slash "$inc_dir")"
        if [[ "$inc_base" == *[\*\?\[]* ]]; then
            if _is_geoip_include_dir "$clean_dir" "$inc_prefix" "$out_dir"; then
                for cand in ${cand_confs[@]+"${cand_confs[@]}"}; do
                    # shellcheck disable=SC2053
                    if [[ "$cand" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] && [[ "$cand" == $inc_base ]]; then
                        if [[ "${emitted_for_base[$cand]:-}" != *$'\n'"${inc_file}"$'\n'* ]]; then
                            emitted_for_base[$cand]="${emitted_for_base[$cand]:-}"$'\n'"${inc_file}"$'\n'
                            printf '%s\t%s\n' "$cand" "$inc_file"
                        fi
                    fi
                done
            fi
        elif [[ "$inc_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
            if _is_geoip_include_dir "$clean_dir" "$inc_prefix" "$out_dir" \
                || { [ -n "$out_dir" ] && declare -F _is_managed_geoip_conf >/dev/null 2>&1 && _is_managed_geoip_conf "${out_dir}/${inc_base}"; }; then
                if [[ "${emitted_for_base[$inc_base]:-}" != *$'\n'"${inc_file}"$'\n'* ]]; then
                    emitted_for_base[$inc_base]="${emitted_for_base[$inc_base]:-}"$'\n'"${inc_file}"$'\n'
                    printf '%s\t%s\n' "$inc_base" "$inc_file"
                fi
            fi
        fi
    done <<< "$raw_refs"
    return 0
}

# 在当前 shell 中执行单次引用全扫并将结果写入指定关联数组（确保 PROXY_HOST_DIR_FOUND 状态完整回传）
_collect_ref_map_into() {
    local -n _target_ref_map="$1"
    local mode="${2:-paths}"
    local ref_tmp=""
    if ! ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-refs-map.XXXXXX" 2>/dev/null)"; then
        return 1
    fi
    collect_proxy_host_ref_map > "$ref_tmp" || true
    local -A _seen_paths_nl=()
    local rb="" rp=""
    while IFS=$'\t' read -r rb rp || [ -n "${rb:-}" ]; do
        [[ "${rb:-}" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
        [ -n "${rp:-}" ] || continue
        if [ "$mode" = "presence" ]; then
            _target_ref_map[$rb]=1
        elif [[ "${_seen_paths_nl[$rb]:-}" != *$'\n'"${rp}"$'\n'* ]]; then
            _seen_paths_nl[$rb]="${_seen_paths_nl[$rb]:-}"$'\n'"${rp}"$'\n'
            if [ -n "${_target_ref_map[$rb]:-}" ]; then
                _target_ref_map[$rb]="${_target_ref_map[$rb]}, ${rp}"
            else
                _target_ref_map[$rb]="$rp"
            fi
        fi
    done < "$ref_tmp"
    rm -f -- "$ref_tmp" 2>/dev/null || true
    return 0
}

find_proxy_host_refs() {
    local fname="${1:-}"
    [ -n "$fname" ] || return 1

    local ref_tmp=""
    ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-refs.XXXXXX" 2>/dev/null)" || return 1
    collect_proxy_host_ref_map > "$ref_tmp" || true

    local -a matches=()
    local ref_base="" ref_path=""
    while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
        [[ "${ref_base:-}" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
        if [ "$ref_base" = "$fname" ] && [ -n "${ref_path:-}" ]; then
            matches+=("$ref_path")
        fi
    done < "$ref_tmp"
    rm -f -- "$ref_tmp" 2>/dev/null || true

    if [ "${#matches[@]}" -gt 0 ]; then
        printf '%s\n' "${matches[@]}"
        return 0
    fi
    return 1
}

_is_distinct_legacy_root_dir() {
    [ -n "${SETIP_LEGACY_ROOT_DIR:-}" ] || return 1
    local leg_clean="" cur_clean=""
    leg_clean="$(strip_trailing_slash "$SETIP_LEGACY_ROOT_DIR")"
    cur_clean="$(strip_trailing_slash "${SETIP_DIR:-/opt/geoip}")"
    [ -n "$leg_clean" ] || return 1
    [ "$leg_clean" != "$cur_clean" ] || return 1
    if [ -e "$leg_clean" ] && [ -e "$cur_clean" ] && [ "$leg_clean" -ef "$cur_clean" ]; then
        return 1
    fi
    return 0
}

_build_legacy_cron_re() {
    local legacy_clean="" dir_clean=""
    legacy_clean="$(strip_trailing_slash "${SETIP_LEGACY_ROOT_DIR:-}")"
    dir_clean="$(strip_trailing_slash "${SETIP_DIR:-}")"
    local -a parts=()

    if [ "$dir_clean" != "/root/geoip" ]; then
        parts+=('/root/geoip(/|$|[[:space:]])')
    fi
    if [ -n "$legacy_clean" ] && [ "$legacy_clean" != "/root/geoip" ] && [ "$legacy_clean" != "$dir_clean" ] && validate_safe_path "$legacy_clean"; then
        local escaped_legacy=""
        escaped_legacy="$(escape_ere "$legacy_clean")"
        parts+=("${escaped_legacy}(/|\$|[[:space:]])")
    fi
    if [ -n "$dir_clean" ] && validate_safe_path "$dir_clean"; then
        local escaped_dir=""
        escaped_dir="$(escape_ere "$dir_clean")"
        parts+=("${escaped_dir}/update\.sh([[:space:]]|\$)")
    fi
    parts+=('(^|[[:space:];&|"'\''/])(geoip-region|geoip-all)([[:space:];&|"'\''. ]|$)')
    local IFS='|'
    printf '(%s)' "${parts[*]}"
}

detect_legacy_items() {
    local -a items=()
    if _nft_table_exists inet geoip_region; then
        items+=("nftables 旧表: table inet geoip_region")
    fi
    if _nft_table_exists inet geoip_all; then
        items+=("nftables 旧表: table inet geoip_all")
    fi
    if [ -f "${SETIP_SYSTEMD_DIR}/geoip-region.service" ]; then
        items+=("systemd 旧服务: ${SETIP_SYSTEMD_DIR}/geoip-region.service")
    fi
    if [ -f "${SETIP_SYSTEMD_DIR}/geoip-all.service" ]; then
        items+=("systemd 旧服务: ${SETIP_SYSTEMD_DIR}/geoip-all.service")
    fi
    if _is_distinct_legacy_root_dir && [ -d "$SETIP_LEGACY_ROOT_DIR" ]; then
        items+=("旧版目录: ${SETIP_LEGACY_ROOT_DIR}")
    fi
    if [ -f "${SETIP_DIR}/update.sh" ]; then
        items+=("旧版更新脚本: ${SETIP_DIR}/update.sh")
    fi
    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local ctab="" legacy_cron_re="" cline=""
        ctab="$(_run_no_lock_fd crontab -l 2>/dev/null || true)"
        legacy_cron_re="$(_build_legacy_cron_re)"
        if [ -n "$ctab" ]; then
            while IFS= read -r cline || [ -n "$cline" ]; do
                [ -z "$cline" ] && continue
                if [[ "$cline" == *"$CRON_TAG"* ]] || [[ "$cline" == *"$PF_CRON_TAG"* ]]; then
                    continue
                fi
                if grep -qE -- "$legacy_cron_re" <<< "$cline"; then
                    items+=("旧版 crontab 定时任务")
                    break
                fi
            done <<< "$ctab"
        fi
    fi
    if [ -d "$NPM_OUT_DIR" ]; then
        local ng_was_set=0 f base
        shopt -q nullglob && ng_was_set=1
        shopt -s nullglob
        for f in "${NPM_OUT_DIR%/}"/[0-9][0-9][0-9][0-9][0-9][0-9].conf "${NPM_OUT_DIR%/}"/allow.conf; do
            [ -f "$f" ] || continue
            base="$(basename "$f")"
            items+=("旧版 NPM 规则文件: ${NPM_OUT_DIR%/}/${base}")
        done
        if [ "$ng_was_set" -eq 0 ]; then
            shopt -u nullglob
        fi
    fi

    if [ "${#items[@]}" -gt 0 ]; then
        printf '%s\n' "${items[@]}"
        return 0
    fi
    return 1
}

_cleanup_legacy_locked() {
    local cleaned=0
    local tbl=""
    for tbl in geoip_region geoip_all; do
        if _nft_table_exists inet "$tbl"; then
            _run_no_lock_fd nft delete table inet "$tbl" || {
                log_err "删除旧 nftables 表失败: table inet ${tbl}"
                return 1
            }
            log_ok "已删除旧 nftables 表: table inet ${tbl}"
            cleaned=$((cleaned + 1))
        fi
    done

    local svc="" svc_path=""
    for svc in geoip-region.service geoip-all.service; do
        svc_path="${SETIP_SYSTEMD_DIR}/${svc}"
        if [ -f "$svc_path" ]; then
            if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
                _run_no_lock_fd systemctl --no-ask-password disable --now "$svc" >/dev/null 2>&1 || true
            fi
            rm -f -- "$svc_path"
            log_ok "已移除旧 systemd 服务: ${svc}"
            cleaned=$((cleaned + 1))
        fi
    done
    if [ "$cleaned" -gt 0 ] && [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        _run_no_lock_fd systemctl --no-ask-password daemon-reload >/dev/null 2>&1 || true
    fi

    if _is_distinct_legacy_root_dir && [ -d "$SETIP_LEGACY_ROOT_DIR" ]; then
        if validate_safe_path "$SETIP_LEGACY_ROOT_DIR"; then
            rm -rf -- "$SETIP_LEGACY_ROOT_DIR"
            log_ok "已删除旧版目录: ${SETIP_LEGACY_ROOT_DIR}"
            cleaned=$((cleaned + 1))
        else
            log_warn "跳过删除不安全的旧版目录路径: ${SETIP_LEGACY_ROOT_DIR}"
        fi
    fi

    if [ -f "${SETIP_DIR}/update.sh" ]; then
        rm -f -- "${SETIP_DIR}/update.sh"
        log_ok "已删除旧版更新脚本: ${SETIP_DIR}/update.sh"
        cleaned=$((cleaned + 1))
    fi

    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local ctab="" legacy_cron_re="" cline="" had_legacy_cron=0 line_rc=0
        local -a kept_cron_lines=()
        ctab="$(_read_current_crontab)" || return 1
        legacy_cron_re="$(_build_legacy_cron_re)"
        if [ -n "$ctab" ]; then
            while IFS= read -r cline || [ -n "$cline" ]; do
                if [ -z "$cline" ]; then
                    kept_cron_lines+=("")
                    continue
                fi
                if [[ "$cline" == *"$CRON_TAG"* ]] || [[ "$cline" == *"$PF_CRON_TAG"* ]]; then
                    kept_cron_lines+=("$cline")
                    continue
                fi
                line_rc=0
                grep -qE -- "$legacy_cron_re" <<< "$cline" || line_rc=$?
                if [ "$line_rc" -gt 1 ]; then
                    log_err "crontab 过滤异常（grep 退出码 ${line_rc}），已中止修改以保护现有定时任务"
                    return 1
                elif [ "$line_rc" -eq 0 ]; then
                    had_legacy_cron=1
                else
                    kept_cron_lines+=("$cline")
                fi
            done <<< "$ctab"

            if [ "$had_legacy_cron" -eq 1 ]; then
                local filtered=""
                if [ "${#kept_cron_lines[@]}" -gt 0 ]; then
                    local IFS=$'\n'
                    filtered="${kept_cron_lines[*]}"
                fi
                _write_crontab_or_clear "$filtered" 1 || return 1
                log_ok "已清理旧版 crontab 定时任务"
                cleaned=$((cleaned + 1))
            fi
        fi
    fi

    if [ -d "$NPM_OUT_DIR" ]; then
        local -a legacy_confs=()
        local ng_was_set=0 f="" base=""
        shopt -q nullglob && ng_was_set=1
        shopt -s nullglob
        for f in "${NPM_OUT_DIR%/}"/[0-9][0-9][0-9][0-9][0-9][0-9].conf "${NPM_OUT_DIR%/}"/allow.conf; do
            [ -f "$f" ] && legacy_confs+=("$f")
        done
        if [ "$ng_was_set" -eq 0 ]; then
            shopt -u nullglob
        fi

        if [ "${#legacy_confs[@]}" -gt 0 ]; then
            local -A ref_map=()
            if ! _collect_ref_map_into ref_map paths; then
                log_err "创建站点引用扫描临时文件失败"
                return 1
            fi

            if [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
                local -a kept_names=()
                for f in "${legacy_confs[@]}"; do
                    kept_names+=("$(basename "$f")")
                done
                log_warn "未检测到 NPM/Nginx 站点配置目录，为防误删已保守跳过删除旧版 NPM 规则文件: ${kept_names[*]}（请确认宿主机挂载完整 /data 目录或显式设置 SETIP_NPM_PROXY_HOST_DIR 后再清理）"
            else
                local refs=""
                for f in "${legacy_confs[@]}"; do
                    base="$(basename "$f")"
                    refs="${ref_map[$base]:-}"
                    if [ -n "$refs" ]; then
                        log_warn "跳过删除旧文件 ${base}：仍被 NPM 站点配置引用 (${refs})，请先在 NPM 面板修改为简码文件名！"
                    else
                        rm -f -- "$f"
                        log_ok "已清理未被引用的旧版 NPM 规则文件: ${base}"
                        cleaned=$((cleaned + 1))
                    fi
                done
            fi
        fi
    fi

    if [ "$cleaned" -eq 0 ]; then
        log_info "未发现需要清理的旧版残留"
    else
        invalidate_session_caches || true
        log_ok "旧版残留清理完成（共处理 ${cleaned} 项）"
    fi
}

cleanup_legacy() {
    _run_locked_op 0 0 _cleanup_legacy_locked
}

# ==================== 缓存优先 IP 同步、统一引擎入口与元数据解析 ====================

_file_mtime_epoch() {
    local f="${1:-}"
    [ -e "$f" ] || return 1
    local mt=""
    mt="$(stat -c '%Y' "$f" 2>/dev/null || stat -f '%m' "$f" 2>/dev/null || true)"
    if [[ "$mt" =~ ^[0-9]+$ ]]; then
        printf '%s' "$mt"
        return 0
    fi
    return 1
}

_curl_supports_parallel() {
    local help_out=""
    help_out="$(curl --help 2>/dev/null || true)"
    if [[ "$help_out" == *"--parallel"* ]]; then
        return 0
    fi
    help_out="$(curl --help all 2>/dev/null || true)"
    [[ "$help_out" == *"--parallel"* ]]
}

_ip_list_url_for_file() {
    local base_url="${1%/}"
    local fname="$2"
    case "$fname" in
        china.txt) printf '%s/special/china.txt' "$base_url" ;;
        cn.txt)    printf '%s/country/CN.txt' "$base_url" ;;
        *)         printf '%s/cncity/%s' "$base_url" "$fname" ;;
    esac
}

_warn_if_cache_stale() {
    local ttl="${IP_CACHE_TTL:-604800}"
    if ! [[ "$ttl" =~ ^[0-9]+$ ]]; then
        ttl=604800
    fi
    local now_ts="" oldest_ts="" mt="" rf=""
    now_ts="$(date +%s 2>/dev/null || printf '0')"
    if ! [[ "$now_ts" =~ ^[0-9]+$ ]] || [ "$now_ts" -le 0 ]; then
        return 0
    fi
    for rf in "$@"; do
        if mt="$(_file_mtime_epoch "${CACHE_DIR}/${rf}")"; then
            if [ -z "$oldest_ts" ] || [ "$mt" -lt "$oldest_ts" ]; then
                oldest_ts="$mt"
            fi
        fi
    done
    if [ -n "$oldest_ts" ]; then
        local age=$((now_ts - oldest_ts))
        if [ "$age" -gt "$ttl" ]; then
            local age_days=$((age / 86400))
            local ttl_days=$((ttl / 86400))
            log_warn "本地 IP 缓存已超过 ${age_days} 天（TTL ${ttl_days} 天），本次已优先复用旧缓存以保障秒级生效；建议稍后在主菜单选 5 或执行 'setip apply --refresh' 更新 IP 库"
        fi
    fi
}

# 严格校验 IP 名单文件（与 engine.py 完全一致）：限制体积与行数，拒绝前导零、畸形行、< /8 超大网段、全部 15 组私网/保留/CGNAT/文档/IANA特殊段跨界覆盖及全部 8 组境外公共 DNS 投毒段
_is_valid_ip_list_file() {
    local f="${1:-}"
    local check_canary="${2:-1}"
    [ -f "$f" ] && [ ! -L "$f" ] && [ -s "$f" ] || return 1
    local max_bytes="${SETIP_MAX_IPLIST_BYTES:-1048576}"
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes="1048576"
    local max_lines="${SETIP_MAX_IPLIST_LINES:-25000}"
    [[ "$max_lines" =~ ^[1-9][0-9]*$ ]] || max_lines="25000"
    local fsize=""
    fsize="$(stat -c '%s' "$f" 2>/dev/null || wc -c < "$f" 2>/dev/null || printf '0')"
    fsize="${fsize//[[:space:]]/}"
    if [[ "$fsize" =~ ^[0-9]+$ ]] && [ "$((10#$fsize))" -gt "$((10#$max_bytes))" ]; then
        return 1
    fi
    awk -v bom=$'\xef\xbb\xbf' -v chk_canary="$check_canary" -v max_ln="$max_lines" '
    BEGIN {
        valid = 0; bad = 0
        max_ln = max_ln + 0
        if (max_ln <= 0) max_ln = 25000
        # 15 组私网/回环/CGNAT/链路本地/文档测试/基准测试/IANA 特殊段闭区间 [start, end]
        bs[1]  = 167772160;  be[1]  = 184549375   # 10.0.0.0/8
        bs[2]  = 1681915904; be[2]  = 1686110207  # 100.64.0.0/10
        bs[3]  = 2130706432; be[3]  = 2147483647  # 127.0.0.0/8
        bs[4]  = 2851995648; be[4]  = 2852061183  # 169.254.0.0/16
        bs[5]  = 2886729728; be[5]  = 2887778303  # 172.16.0.0/12
        bs[6]  = 3221225472; be[6]  = 3221225727  # 192.0.0.0/24
        bs[7]  = 3221225984; be[7]  = 3221226239  # 192.0.2.0/24
        bs[8]  = 3223307264; be[8]  = 3223307519  # 192.31.196.0/24 (AS112-v4)
        bs[9]  = 3224682752; be[9]  = 3224683007  # 192.52.193.0/24 (AMT)
        bs[10] = 3227017984; be[10] = 3227018239  # 192.88.99.0/24
        bs[11] = 3232235520; be[11] = 3232301055  # 192.168.0.0/16
        bs[12] = 3232706560; be[12] = 3232706815  # 192.175.48.0/24 (Direct Delegation AS112)
        bs[13] = 3323068416; be[13] = 3323199487  # 198.18.0.0/15
        bs[14] = 3325256704; be[14] = 3325256959  # 198.51.100.0/24
        bs[15] = 3405803776; be[15] = 3405804031  # 203.0.113.0/24
        # 8 组境外公共 DNS 金丝雀 /24 根段
        cs[1] = 16777216;   # 1.0.0.0/24
        cs[2] = 16843008;   # 1.1.1.0/24
        cs[3] = 134743040;  # 8.8.4.0/24
        cs[4] = 134744064;  # 8.8.8.0/24
        cs[5] = 151587072;  # 9.9.9.0/24
        cs[6] = 2507173888; # 149.112.112.0/24
        cs[7] = 3494108160; # 208.67.220.0/24
        cs[8] = 3494108672; # 208.67.222.0/24
    }
    NR == 1 {
        if (index($0, bom) == 1) {
            $0 = substr($0, length(bom) + 1)
        }
    }
    {
        if (NR > max_ln) { bad = 1; exit 1 }
        line = $0
        sub(/\r$/, "", line)
        sub(/^[ \t]+/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") next
        if (line ~ /<|>/) { bad = 1; exit 1 }
        sub(/#.*/, "", line)
        sub(/^[ \t]+/, "", line)
        sub(/[ \t]+$/, "", line)
        if (line == "") next
        n = split(line, slash_parts, "/")
        if (n > 2) { bad = 1; exit 1 }
        ip = slash_parts[1]
        pfx = 32
        if (n == 2) {
            if (slash_parts[2] !~ /^(0|[1-9][0-9]*)$/) { bad = 1; exit 1 }
            pfx = slash_parts[2] + 0
            if (pfx < 8 || pfx > 32) { bad = 1; exit 1 }
        }
        if (split(ip, octs, ".") != 4) { bad = 1; exit 1 }
        for (i = 1; i <= 4; i++) {
            if (octs[i] !~ /^(0|[1-9][0-9]*)$/ || octs[i] + 0 < 0 || octs[i] + 0 > 255) {
                bad = 1
                exit 1
            }
        }
        o1 = octs[1] + 0; o2 = octs[2] + 0; o3 = octs[3] + 0; o4 = octs[4] + 0
        ip_num = ((o1 * 256 + o2) * 256 + o3) * 256 + o4
        span = 2 ^ (32 - pfx)
        net_start = int(ip_num / span) * span
        net_end = net_start + span - 1
        # 排除 0.0.0.0/8 (< 1.0.0.0) 与 224.0.0.0/3 多播/保留段 (>= 224.0.0.0)
        if (net_start < 16777216 || net_end >= 3758096384) { bad = 1; exit 1 }
        for (bi = 1; bi <= 15; bi++) {
            if (net_start <= be[bi] && net_end >= bs[bi]) {
                bad = 1
                exit 1
            }
        }
        if (chk_canary == 1) {
            for (ci = 1; ci <= 8; ci++) {
                if (net_start <= cs[ci] + 255 && net_end >= cs[ci]) {
                    bad = 1
                    exit 1
                }
            }
        }
        valid++
    }
    END { exit((!bad && valid >= 5) ? 0 : 1) }
    ' "$f" 2>/dev/null
}

_validate_ip_dataset_dir() {
    local d="${1:-}"
    shift || true
    [ -n "$d" ] && [ -d "$d" ] || return 1
    local max_bytes="${SETIP_MAX_IPLIST_BYTES:-1048576}"
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes="1048576"
    local max_lines="${SETIP_MAX_IPLIST_LINES:-25000}"
    [[ "$max_lines" =~ ^[1-9][0-9]*$ ]] || max_lines="25000"
    local mf_path="" mf_sig_path=""
    [ -f "${d}/manifest.json" ] && mf_path="${d}/manifest.json"
    [ -f "${d}/manifest.json.sig" ] && mf_sig_path="${d}/manifest.json.sig"
    SRC_DIR="$d" \
    REQ_FILES="$*" \
    MANIFEST_FILE="$mf_path" \
    MANIFEST_SIG_FILE="$mf_sig_path" \
    DATA_PUBKEY="${SETIP_DATA_PUBKEY:-}" \
    REQUIRE_DATA_SIG="${SETIP_REQUIRE_DATA_SIG:-1}" \
    REQUIRE_DISJOINT_PROVINCES="${SETIP_REQUIRE_DISJOINT_PROVINCES:-0}" \
    PREV_CACHE_DIR="${_VALIDATE_PREV_CACHE_DIR:-}" \
    PREV_MANIFEST_TS="${_VALIDATE_PREV_MANIFEST_TS:-}" \
    ALLOW_EXPANSION="${SETIP_ALLOW_EXPANSION:-0}" \
    ALLOW_SHRINK="${SETIP_ALLOW_SHRINK:-0}" \
    ALLOW_STALE_MANIFEST="${_VALIDATE_ALLOW_STALE_MANIFEST:-${SETIP_ALLOW_STALE_MANIFEST:-0}}" \
    SETIP_MAX_IPLIST_BYTES="$max_bytes" \
    SETIP_MAX_IPLIST_LINES="$max_lines" \
    run_engine_mode "validate_dataset" >/dev/null 2>&1
}

_probe_base_url_mirror() {
    local eff_base_url="$1"
    local probe_dir="$2"

    # 若显式指定 SETIP_BASE_URL 且未提供 SETIP_BASE_URL_MIRRORS，则严格使用固定源不做镜像切换
    if [ -n "${RUNTIME_BASE_URL:-}" ] && [ -z "${SETIP_BASE_URL_MIRRORS:-}" ]; then
        printf '%s' "$eff_base_url"
        return 0
    fi

    local -a candidates=()
    local -A seen_urls=()
    if [ -n "${SETIP_GH_MIRROR:-}" ] && [ "$eff_base_url" = "${DEFAULT_IP_BASE_URL%/}" ]; then
        local gh_m="${SETIP_GH_MIRROR%/}"
        local gh_cand="${gh_m}/${DEFAULT_IP_BASE_URL%/}"
        if validate_https_url "$gh_cand"; then
            candidates+=("$gh_cand")
            seen_urls[$gh_cand]=1
        fi
    fi
    if [ -z "${seen_urls[$eff_base_url]:-}" ]; then
        candidates+=("$eff_base_url")
        seen_urls[$eff_base_url]=1
    fi

    local m_raw=""
    local -a raw_list=()
    if [ -n "${SETIP_BASE_URL_MIRRORS:-}" ]; then
        m_raw="$(normalize_list_input "$SETIP_BASE_URL_MIRRORS")"
        IFS=' ' read -ra raw_list <<< "$m_raw" || true
    elif [ "${SETIP_REQUIRE_DATA_SIG:-1}" = "1" ] && [ "${SETIP_ALLOW_UNSIGNED_DATA:-0}" != "1" ]; then
        # 默认严格验签模式：仅在已签名的自托管 ip-data 镜像间切换，绝不静默降级至无签名的上游源
        raw_list=(
            "${DEFAULT_IP_BASE_URL%/}"
            "https://cdn.jsdelivr.net/gh/${SETIP_REPO}@ip-data"
            "https://fastly.jsdelivr.net/gh/${SETIP_REPO}@ip-data"
        )
    else
        raw_list=(
            "${DEFAULT_IP_BASE_URL%/}"
            "https://cdn.jsdelivr.net/gh/${SETIP_REPO}@ip-data"
            "https://fastly.jsdelivr.net/gh/${SETIP_REPO}@ip-data"
            "https://metowolf.github.io/iplist/data"
            "https://cdn.jsdelivr.net/gh/metowolf/iplist@master/data"
            "https://fastly.jsdelivr.net/gh/metowolf/iplist@master/data"
            "https://raw.githubusercontent.com/metowolf/iplist/master/data"
        )
    fi
    local cand=""
    for cand in ${raw_list[@]+"${raw_list[@]}"}; do
        cand="${cand%/}"
        [ -n "$cand" ] || continue
        validate_https_url "$cand" || continue
        if [ -z "${seen_urls[$cand]:-}" ]; then
            seen_urls[$cand]=1
            candidates+=("$cand")
        fi
    done

    if [ "${#candidates[@]}" -le 1 ]; then
        printf '%s' "$eff_base_url"
        return 0
    fi

    mkdir -p "$probe_dir" || {
        printf '%s' "$eff_base_url"
        return 0
    }
    local max_b="${SETIP_MAX_IPLIST_BYTES:-4194304}"
    local pf="" probe_url="" probe_ok=0
    local -a probe_files=("china.txt" "cn.txt" "450000.txt")
    for cand in "${candidates[@]}"; do
        rm -f -- "${probe_dir}/china.txt" "${probe_dir}/cn.txt" "${probe_dir}/450000.txt" \
            "${probe_dir}/manifest.json" "${probe_dir}/manifest.json.sig" 2>/dev/null || true
        probe_ok=1
        for pf in "${probe_files[@]}"; do
            probe_url="$(_ip_list_url_for_file "$cand" "$pf")"
            local -a p_args=(-fsSL --proto '=https' --tlsv1.2 --max-filesize "$max_b" --retry 1 --connect-timeout 5 --max-time 15)
            if ! _run_curl_no_lock "${p_args[@]}" "$probe_url" -o "${probe_dir}/${pf}" 2>/dev/null || ! _is_valid_ip_list_file "${probe_dir}/${pf}"; then
                probe_ok=0
                break
            fi
        done
        # 严格验签模式下必须连 manifest 一起探活：_validate_ip_dataset_dir 在 REQUIRE_DATA_SIG=1 时
        # 发现缺少 manifest.json(.sig) 会直接判失败，导致每个候选都不可用、镜像切换永远不生效
        if [ "$probe_ok" -eq 1 ]; then
            if _run_curl_no_lock -fsSL --proto '=https' --tlsv1.2 --max-filesize 524288 --retry 1 --connect-timeout 5 --max-time 15 \
                "${cand%/}/manifest.json" -o "${probe_dir}/manifest.json" 2>/dev/null && [ -s "${probe_dir}/manifest.json" ]; then
                _run_curl_no_lock -fsSL --proto '=https' --tlsv1.2 --max-filesize 4096 --retry 1 --connect-timeout 5 --max-time 15 \
                    "${cand%/}/manifest.json.sig" -o "${probe_dir}/manifest.json.sig" 2>/dev/null || rm -f -- "${probe_dir}/manifest.json.sig" 2>/dev/null || true
            else
                rm -f -- "${probe_dir}/manifest.json" 2>/dev/null || true
            fi
        fi
        if [ "$probe_ok" -eq 1 ] && _VALIDATE_PREV_CACHE_DIR="" _VALIDATE_PREV_MANIFEST_TS="" _validate_ip_dataset_dir "$probe_dir" "${probe_files[@]}"; then
            rm -f -- "${probe_dir}/china.txt" "${probe_dir}/cn.txt" "${probe_dir}/450000.txt" \
                "${probe_dir}/manifest.json" "${probe_dir}/manifest.json.sig" 2>/dev/null || true
            if [ "$cand" != "$eff_base_url" ]; then
                if [[ "$cand" == *metowolf* ]]; then
                    log_warn "自托管融合数据源不可用，本次临时降级使用单上游镜像: ${cand}" >&2
                else
                    log_info "主数据源不可用，已切换镜像源: ${cand}" >&2
                fi
            fi
            printf '%s' "$cand"
            return 0
        fi
    done
    rm -f -- "${probe_dir}/china.txt" "${probe_dir}/cn.txt" "${probe_dir}/450000.txt" \
        "${probe_dir}/manifest.json" "${probe_dir}/manifest.json.sig" 2>/dev/null || true
    printf '%s' "$eff_base_url"
    return 0
}

# 缓存优先同步 IP 名单：sync_ip_lists <src_dir> [prefer_cache|force_refresh]
sync_ip_lists() {
    local src_dir="$1"
    local mode="${2:-prefer_cache}"
    PENDING_DATA_TS=""
    read_applied_state
    local eff_base_url="${RUNTIME_BASE_URL:-$BASE_URL}"
    eff_base_url="${eff_base_url%/}"
    if ! validate_https_url "$eff_base_url"; then
        log_err "安全校验失败：IP 数据源必须使用 https:// 加密地址: ${eff_base_url}"
        return 1
    fi
    if [ -n "${SETIP_GH_MIRROR:-}" ] && ! validate_https_url "${SETIP_GH_MIRROR%/}"; then
        log_err "安全校验失败：SETIP_GH_MIRROR 必须使用 https:// 加密地址: ${SETIP_GH_MIRROR}"
        return 1
    fi

    local -A need_codes=()
    local item="" code=""

    if [ "$ENABLE_NPM" = "yes" ] && [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ code _ _ <<< "$item"
            need_codes[$code]=1
        done
    fi

    local r="" codes_str="" target="" r_state="" norm_codes="" tok="" resolved="" mapped=""
    local -a carr=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        if ! _parse_fw_rule "$r" codes_str target r_state; then
            continue
        fi
        [ "$r_state" = "off" ] && continue
        if is_port_target "$target"; then
            [ "$ENABLE_FW" = "yes" ] || continue
        else
            [ "$ENABLE_NPM" = "yes" ] || continue
        fi
        norm_codes="$(normalize_list_input "$codes_str")"
        IFS=' ' read -ra carr <<< "$norm_codes" || true
        for tok in ${carr[@]+"${carr[@]}"}; do
            _trim_var tok
            [ -z "$tok" ] && continue
            if resolved="$(resolve_region_token "$tok" 2>/dev/null)"; then
                mapped="${PROV_SHORT_TO_CODE[$resolved]:-}"
                if [[ "$mapped" =~ ^[0-9]{6}$ ]]; then
                    need_codes[$mapped]=1
                fi
            fi
        done
    done

    local -a req_files=("china.txt" "cn.txt")
    local c=""
    if [ "${#need_codes[@]}" -gt 0 ]; then
        local -a sorted_codes=()
        mapfile -t sorted_codes < <(printf '%s\n' "${!need_codes[@]}" | LC_ALL=C sort)
        for c in "${sorted_codes[@]}"; do
            [ -n "$c" ] && req_files+=("${c}.txt")
        done
    fi

    local -a missing_in_cache=()
    local rf=""
    for rf in "${req_files[@]}"; do
        if ! _is_valid_ip_list_file "${CACHE_DIR}/${rf}"; then
            missing_in_cache+=("$rf")
        fi
    done

    # 缓存优先模式：全部所需文件均合法命中本地缓存且通过引擎签名/哈希与跨文件一致性校验时，零网络等待直接复用
    if [ "$mode" != "force_refresh" ] && [ "${#missing_in_cache[@]}" -eq 0 ]; then
        local cache_cp_ok=1
        for rf in "${req_files[@]}"; do
            if ! cp -a "${CACHE_DIR}/${rf}" "${src_dir}/${rf}"; then
                cache_cp_ok=0
                break
            fi
        done
        [ -f "${CACHE_DIR}/manifest.json" ] && cp -a "${CACHE_DIR}/manifest.json" "${src_dir}/manifest.json" 2>/dev/null || true
        [ -f "${CACHE_DIR}/manifest.json.sig" ] && cp -a "${CACHE_DIR}/manifest.json.sig" "${src_dir}/manifest.json.sig" 2>/dev/null || true
        if [ "$cache_cp_ok" -eq 1 ] && _VALIDATE_ALLOW_STALE_MANIFEST=1 _VALIDATE_PREV_MANIFEST_TS="${APPLIED_DATA_TS:-}" _validate_ip_dataset_dir "$src_dir" "${req_files[@]}"; then
            local _cached_ts=""
            if [ -f "${src_dir}/manifest.json" ] && _cached_ts="$(_manifest_generated_at "${src_dir}/manifest.json")"; then
                PENDING_DATA_TS="$_cached_ts"
            fi
            _warn_if_cache_stale "${req_files[@]}"
            log_info "已复用本地 IP 缓存（${#req_files[@]} 个名单文件，零网络等待）"
            return 0
        fi
        rm -f -- "${src_dir}"/*.txt "${src_dir}/manifest.json" "${src_dir}/manifest.json.sig" 2>/dev/null || true
        log_warn "本地 IP 缓存未通过签名或跨文件一致性校验，正在全量重新下载..."
        missing_in_cache=("${req_files[@]}")
    fi

    local -a download_files=()
    if [ "$mode" != "force_refresh" ] && [ "${#missing_in_cache[@]}" -gt 0 ]; then
        download_files=("${missing_in_cache[@]}")
    else
        download_files=("${req_files[@]}")
    fi

    local dl_dir="${src_dir}/.dl_staging"
    rm -rf -- "$dl_dir" 2>/dev/null || true
    mkdir -p "$dl_dir" || return 1

    if [ "${#download_files[@]}" -gt 0 ]; then
        eff_base_url="$(_probe_base_url_mirror "$eff_base_url" "${dl_dir}/.probe")"
    fi

    if [ "$mode" != "force_refresh" ] && [ "${#download_files[@]}" -lt "${#req_files[@]}" ]; then
        log_info "本地缓存缺少 ${#download_files[@]} 个必需 IP 名单，正在按需补拉（数据源: ${eff_base_url}）..."
    else
        log_info "正在联网下载 IP 名单（共 ${#download_files[@]} 个，数据源: ${eff_base_url}）..."
    fi

    local dl_ok=1
    local max_dl_bytes="${SETIP_MAX_IPLIST_BYTES:-1048576}"
    [[ "$max_dl_bytes" =~ ^[1-9][0-9]*$ ]] || max_dl_bytes="1048576"
    # shellcheck disable=SC2034
    SETIP_USED_STALE_CACHE_FALLBACK=0
    local -a seq_curl_args=(-fsSL --proto '=https' --tlsv1.2 --max-filesize "$max_dl_bytes" --retry 2 --connect-timeout 10 --max-time 60)

    _download_ip_manifest_meta() {
        rm -f -- "${dl_dir}/manifest.json" "${dl_dir}/manifest.json.sig" 2>/dev/null || true
        if _run_curl_no_lock -fsSL --proto '=https' --tlsv1.2 --max-filesize 524288 --retry 1 --connect-timeout 8 --max-time 20 \
            "${eff_base_url%/}/manifest.json" -o "${dl_dir}/manifest.json" 2>/dev/null; then
            if [ -s "${dl_dir}/manifest.json" ]; then
                _run_curl_no_lock -fsSL --proto '=https' --tlsv1.2 --max-filesize 4096 --retry 1 --connect-timeout 8 --max-time 15 \
                    "${eff_base_url%/}/manifest.json.sig" -o "${dl_dir}/manifest.json.sig" 2>/dev/null || rm -f -- "${dl_dir}/manifest.json.sig" 2>/dev/null || true
            else
                rm -f -- "${dl_dir}/manifest.json" 2>/dev/null || true
            fi
        else
            rm -f -- "${dl_dir}/manifest.json" 2>/dev/null || true
        fi
    }

    _download_ip_file_batch() {
        local _batch_ok=1 _rf="" _u=""
        if [ "$#" -gt 1 ] && _curl_supports_parallel; then
            local -a par_curl_args=(-fsSL -Z --parallel-max 8 --proto '=https' --tlsv1.2 --max-filesize "$max_dl_bytes" --retry 2 --connect-timeout 10 --max-time 180)
            local -a dl_args=()
            for _rf in "$@"; do
                _u="$(_ip_list_url_for_file "$eff_base_url" "$_rf")"
                dl_args+=("$_u" -o "${dl_dir}/${_rf}")
            done
            local par_rc=0
            _run_curl_no_lock "${par_curl_args[@]}" "${dl_args[@]}" || par_rc=$?
            local -a retry_files=()
            if [ "$par_rc" -ne 0 ]; then
                retry_files=("$@")
            else
                for _rf in "$@"; do
                    if ! _is_valid_ip_list_file "${dl_dir}/${_rf}"; then
                        retry_files+=("$_rf")
                    fi
                done
            fi
            if [ "${#retry_files[@]}" -gt 0 ]; then
                for _rf in "${retry_files[@]}"; do
                    rm -f -- "${dl_dir}/${_rf}" 2>/dev/null || true
                    _u="$(_ip_list_url_for_file "$eff_base_url" "$_rf")"
                    if ! _run_curl_no_lock "${seq_curl_args[@]}" "$_u" -o "${dl_dir}/${_rf}" || ! _is_valid_ip_list_file "${dl_dir}/${_rf}"; then
                        _batch_ok=0
                        break
                    fi
                done
            fi
        else
            for _rf in "$@"; do
                _u="$(_ip_list_url_for_file "$eff_base_url" "$_rf")"
                if ! _run_curl_no_lock "${seq_curl_args[@]}" "$_u" -o "${dl_dir}/${_rf}" || ! _is_valid_ip_list_file "${dl_dir}/${_rf}"; then
                    _batch_ok=0
                    break
                fi
            done
        fi
        [ "$_batch_ok" -eq 1 ]
    }

    if ! _download_ip_file_batch "${download_files[@]}"; then
        dl_ok=0
    else
        _download_ip_manifest_meta
    fi

    # 整集一致性预检：先将完整候选集放入独立验证目录交由 engine.py 做清单验签、SHA-256、全量不变量与防暴增校验
    local cand_set_dir="${src_dir}/.cand_set"
    if [ "$dl_ok" -eq 1 ]; then
        rm -rf -- "$cand_set_dir" 2>/dev/null || true
        mkdir -p "$cand_set_dir" || dl_ok=0
        if [ "$dl_ok" -eq 1 ]; then
            for rf in "${req_files[@]}"; do
                if [ -f "${dl_dir}/${rf}" ]; then
                    cp -a "${dl_dir}/${rf}" "${cand_set_dir}/${rf}" || { dl_ok=0; break; }
                elif [ -f "${CACHE_DIR}/${rf}" ]; then
                    cp -a "${CACHE_DIR}/${rf}" "${cand_set_dir}/${rf}" || { dl_ok=0; break; }
                else
                    dl_ok=0
                    break
                fi
            done
            [ -f "${dl_dir}/manifest.json" ] && cp -a "${dl_dir}/manifest.json" "${cand_set_dir}/manifest.json" 2>/dev/null || true
            [ -f "${dl_dir}/manifest.json.sig" ] && cp -a "${dl_dir}/manifest.json.sig" "${cand_set_dir}/manifest.json.sig" 2>/dev/null || true
        fi
        if [ "$dl_ok" -eq 1 ] && ! _VALIDATE_PREV_CACHE_DIR="$CACHE_DIR" _VALIDATE_PREV_MANIFEST_TS="${APPLIED_DATA_TS:-}" _validate_ip_dataset_dir "$cand_set_dir" "${req_files[@]}"; then
            if [ "${#download_files[@]}" -lt "${#req_files[@]}" ]; then
                log_warn "增量补拉名单与旧缓存存在版本跨度，正在全量同步整套名单..."
                rm -rf -- "$dl_dir" "$cand_set_dir" 2>/dev/null || true
                mkdir -p "$dl_dir" "$cand_set_dir" || dl_ok=0
                download_files=("${req_files[@]}")
                if [ "$dl_ok" -eq 1 ] && _download_ip_file_batch "${download_files[@]}"; then
                    _download_ip_manifest_meta
                    for rf in "${req_files[@]}"; do
                        cp -a "${dl_dir}/${rf}" "${cand_set_dir}/${rf}" || { dl_ok=0; break; }
                    done
                    [ -f "${dl_dir}/manifest.json" ] && cp -a "${dl_dir}/manifest.json" "${cand_set_dir}/manifest.json" 2>/dev/null || true
                    [ -f "${dl_dir}/manifest.json.sig" ] && cp -a "${dl_dir}/manifest.json.sig" "${cand_set_dir}/manifest.json.sig" 2>/dev/null || true
                    if [ "$dl_ok" -eq 1 ] && ! _VALIDATE_PREV_CACHE_DIR="$CACHE_DIR" _VALIDATE_PREV_MANIFEST_TS="${APPLIED_DATA_TS:-}" _validate_ip_dataset_dir "$cand_set_dir" "${req_files[@]}"; then
                        dl_ok=0
                    fi
                else
                    dl_ok=0
                fi
            else
                dl_ok=0
            fi
        fi
    fi

    if [ "$dl_ok" -eq 1 ]; then
        local cache_parent=""
        cache_parent="$(dirname "$CACHE_DIR")"
        mkdir -p "$cache_parent" || {
            rm -rf -- "$dl_dir" "$cand_set_dir"
            return 1
        }
        # 整集目录级原子切换：构造完整新快照目录后以单次符号链接 rename(2) 替换 CACHE_DIR，彻底避免新旧混合半套缓存
        local new_gen_dir="" tmp_link="" old_target="" old_real_dir="" stage_ok=1
        new_gen_dir="$(mktemp -d "${cache_parent}/.cache_gen.XXXXXX")" || stage_ok=0
        if [ "$stage_ok" -eq 1 ]; then
            chmod 0755 "$new_gen_dir" 2>/dev/null || true
            if [ -d "$CACHE_DIR" ]; then
                local existing_f="" existing_base=""
                local ng_was_cache=0
                shopt -q nullglob && ng_was_cache=1
                shopt -s nullglob
                for existing_f in "${CACHE_DIR%/}"/*.txt; do
                    if [ -f "$existing_f" ] && [ ! -L "$existing_f" ]; then
                        existing_base="$(basename "$existing_f")"
                        if [ ! -f "${cand_set_dir}/${existing_base}" ]; then
                            cp -a "$existing_f" "${new_gen_dir}/${existing_base}" || { stage_ok=0; break; }
                        fi
                    fi
                done
                [ "$ng_was_cache" -eq 0 ] && shopt -u nullglob
            fi
        fi
        if [ "$stage_ok" -eq 1 ]; then
            for rf in "${req_files[@]}"; do
                cp -a "${cand_set_dir}/${rf}" "${new_gen_dir}/${rf}" || { stage_ok=0; break; }
            done
            [ -f "${cand_set_dir}/manifest.json" ] && cp -a "${cand_set_dir}/manifest.json" "${new_gen_dir}/manifest.json" 2>/dev/null || true
            [ -f "${cand_set_dir}/manifest.json.sig" ] && cp -a "${cand_set_dir}/manifest.json.sig" "${new_gen_dir}/manifest.json.sig" 2>/dev/null || true
        fi
        if [ "$stage_ok" -eq 1 ]; then
            tmp_link="${cache_parent}/.cache_link.$$.${RANDOM}"
            rm -f -- "$tmp_link" 2>/dev/null || true
            if ln -s "$(basename "$new_gen_dir")" "$tmp_link"; then
                if [ -L "$CACHE_DIR" ]; then
                    old_target="$(readlink "$CACHE_DIR" 2>/dev/null || true)"
                    if mv -Tf -- "$tmp_link" "$CACHE_DIR"; then
                        if [ -n "$old_target" ] && [[ "$old_target" == .cache_gen.* ]] && [ -d "${cache_parent}/${old_target}" ]; then
                            rm -rf -- "${cache_parent:?}/${old_target:?}" 2>/dev/null || true
                        fi
                    else
                        stage_ok=0
                    fi
                elif [ -d "$CACHE_DIR" ]; then
                    old_real_dir="${cache_parent}/.cache_old.$$.${RANDOM}"
                    if mv -- "$CACHE_DIR" "$old_real_dir"; then
                        if mv -Tf -- "$tmp_link" "$CACHE_DIR"; then
                            rm -rf -- "$old_real_dir" 2>/dev/null || true
                        else
                            mv -- "$old_real_dir" "$CACHE_DIR" 2>/dev/null || true
                            stage_ok=0
                        fi
                    else
                        stage_ok=0
                    fi
                else
                    mv -Tf -- "$tmp_link" "$CACHE_DIR" || stage_ok=0
                fi
            else
                stage_ok=0
            fi
        fi
        if [ "$stage_ok" -ne 1 ]; then
            rm -f -- "${tmp_link:-}" 2>/dev/null || true
            [ -n "$new_gen_dir" ] && rm -rf -- "$new_gen_dir" 2>/dev/null || true
            rm -rf -- "$dl_dir" "$cand_set_dir" 2>/dev/null || true
            log_err "原子更新 IP 缓存目录失败"
            return 1
        fi
        for rf in "${req_files[@]}"; do
            cp -a "${cand_set_dir}/${rf}" "${src_dir}/${rf}" || {
                rm -rf -- "$dl_dir" "$cand_set_dir" 2>/dev/null || true
                log_err "复制 IP 名单失败: ${rf}"
                return 1
            }
        done
        local _new_data_ts=""
        if _new_data_ts="$(_manifest_generated_at "${cand_set_dir}/manifest.json")"; then
            # 暂存新基线时间戳，待防火墙/NPM 规则实际应用成功后再持久化至 .applied_state
            PENDING_DATA_TS="$_new_data_ts"
        fi
        rm -rf -- "$dl_dir" "$cand_set_dir" 2>/dev/null || true
        if [ "$mode" != "force_refresh" ]; then
            _warn_if_cache_stale "${req_files[@]}"
        fi
        log_ok "IP 名单下载成功并已原子更新缓存"
        return 0
    fi

    rm -rf -- "$dl_dir" "$cand_set_dir" 2>/dev/null || true
    rm -f -- "${src_dir}"/*.txt
    log_warn "IP 名单下载不完整或校验未过，已保护现有缓存并尝试回退复用本地缓存: ${CACHE_DIR}"

    if [ "$mode" = "force_refresh" ] && [ "${SETIP_STRICT_REFRESH:-0}" = "1" ]; then
        log_err "严格刷新模式 (--strict-refresh) 下禁止回退使用过期缓存，已中止"
        return 1
    fi
    local -a fallback_missing=()
    for rf in "${req_files[@]}"; do
        if ! _is_valid_ip_list_file "${CACHE_DIR}/${rf}"; then
            fallback_missing+=("$rf")
        fi
    done
    if [ "${#fallback_missing[@]}" -gt 0 ]; then
        log_err "本地缓存缺少可用名单文件，无法回退继续: ${fallback_missing[*]}"
        return 1
    fi
    for rf in "${req_files[@]}"; do
        cp -a "${CACHE_DIR}/${rf}" "${src_dir}/${rf}" || {
            log_err "从本地缓存复制 IP 名单失败: ${rf}"
            return 1
        }
    done
    [ -f "${CACHE_DIR}/manifest.json" ] && cp -a "${CACHE_DIR}/manifest.json" "${src_dir}/manifest.json" 2>/dev/null || true
    [ -f "${CACHE_DIR}/manifest.json.sig" ] && cp -a "${CACHE_DIR}/manifest.json.sig" "${src_dir}/manifest.json.sig" 2>/dev/null || true
    if ! _VALIDATE_ALLOW_STALE_MANIFEST=1 _VALIDATE_PREV_MANIFEST_TS="${APPLIED_DATA_TS:-}" _validate_ip_dataset_dir "$src_dir" "${req_files[@]}"; then
        rm -f -- "${src_dir}"/*.txt "${src_dir}/manifest.json" "${src_dir}/manifest.json.sig" 2>/dev/null || true
        log_err "本地缓存未通过签名或跨文件一致性校验，无法降级回退"
        return 1
    fi
    # shellcheck disable=SC2034
    SETIP_USED_STALE_CACHE_FALLBACK=1
    _warn_if_cache_stale "${req_files[@]}"
    log_warn "已降级回退使用本地缓存中的 ${#req_files[@]} 个 IP 名单文件（本次未成功拉取最新远端数据）"
    return 0
}

# 唯一嵌入式 Python 引擎入口（@@EMBED_ENGINE_PY@@ 仅允许出现一次）
run_engine_mode() {
    local mode="${1:-generate}"
    SETIP_ENGINE_MODE="$mode" python3 - <<'PY'
import base64
import bisect
import datetime as dt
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
    ipaddress.ip_network("192.31.196.0/24"),
    ipaddress.ip_network("192.52.193.0/24"),
    ipaddress.ip_network("192.88.99.0/24"),
    ipaddress.ip_network("192.175.48.0/24"),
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

MAX_IPLIST_FILE_BYTES = 1 * 1024 * 1024
MAX_IPLIST_LINES = 25_000
MAX_PROVINCE_IPLIST_LINES = 20_000
MAX_DATASET_TOTAL_LINES = 160_000
MAX_NATIONAL_EXPAND_RATIO = 0.45
MAX_PROVINCE_EXPAND_RATIO = 0.60
MAX_NATIONAL_SHRINK_RATIO = 0.30
MAX_PROVINCE_SHRINK_RATIO = 0.50
MAX_MANIFEST_AGE_DAYS = 90

_GEOIP_BOGON_SPANS = tuple(
    sorted((int(n.network_address), int(n.broadcast_address)) for n in GEOIP_BOGON_V4_NETS)
)
_FOREIGN_CANARY_SPANS = tuple(
    sorted((int(n.network_address), int(n.broadcast_address)) for n in FOREIGN_CANARY_V4_NETS)
)

_FILE_NETS_CACHE = {}
_FILE_INTERVALS_CACHE = {}
_FILE_META_CACHE = {}
_FILE_WARNED_KEYS = set()
_COLLAPSED_CACHE = {}


def _merge_raw_intervals(spans):
    if not spans:
        return (), ()
    spans.sort()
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


def _intervals_to_v4_networks(starts, ends):
    nets = []
    for s, e in zip(starts, ends):
        nets.extend(
            ipaddress.summarize_address_range(
                ipaddress.IPv4Address(s), ipaddress.IPv4Address(e)
            )
        )
    return tuple(nets)


def _intervals_ip_count(iv) -> int:
    starts, ends = iv
    return sum(e - s + 1 for s, e in zip(starts, ends))


def _intervals_overlap(iv_a, iv_b) -> bool:
    sa, ea = iv_a
    sb, eb = iv_b
    i = j = 0
    na, nb = len(sa), len(sb)
    while i < na and j < nb:
        if ea[i] < sb[j]:
            i += 1
        elif eb[j] < sa[i]:
            j += 1
        else:
            return True
    return False


def _span_overlaps_sorted(s: int, e: int, sorted_spans) -> bool:
    for bs, be in sorted_spans:
        if be < s:
            continue
        if bs > e:
            return False
        return True
    return False


def _parse_v4_cidr_fast(v: str):
    """Fast strict IPv4 CIDR parser returning (start_int, end_int, prefixlen)."""
    if "/" in v:
        ip_s, pfx_s = v.split("/", 1)
        if not pfx_s or not pfx_s.isascii() or not pfx_s.isdigit():
            raise ValueError(f"invalid prefix: {v}")
        if len(pfx_s) > 1 and pfx_s[0] == "0":
            raise ValueError(f"leading zero prefix: {v}")
        pfx = int(pfx_s)
        if pfx < 0 or pfx > 32:
            raise ValueError(f"prefix out of range: {v}")
    else:
        ip_s = v
        pfx = 32
    parts = ip_s.split(".")
    if len(parts) != 4:
        raise ValueError(f"invalid ipv4: {v}")
    ip_int = 0
    for oct_s in parts:
        if (
            not oct_s
            or not oct_s.isascii()
            or not oct_s.isdigit()
            or (len(oct_s) > 1 and oct_s[0] == "0")
        ):
            raise ValueError(f"invalid octet: {v}")
        val = int(oct_s)
        if val > 255:
            raise ValueError(f"octet out of range: {v}")
        ip_int = (ip_int << 8) | val
    if pfx == 0:
        return 0, 0xFFFFFFFF, 0
    host_mask = (1 << (32 - pfx)) - 1
    net_int = ip_int & ~host_mask
    return net_int, net_int | host_mask, pfx


def _is_prohibited_geoip_v4_span(
    start_int: int, end_int: int, prefixlen: int, check_foreign_canary: bool = True
) -> str:
    if prefixlen == 0:
        return "禁止使用 /0 全网放行网段"
    if prefixlen < 8:
        return "禁止使用掩码小于 /8 的超大网段"
    if start_int < V4_MIN_VALID_NET_INT:
        return "不允许使用未指定/本网络保留段 0.0.0.0/8"
    if end_int >= V4_MULTICAST_START_INT:
        return "不允许使用多播/广播/保留地址段 (224.0.0.0/4, 240.0.0.0/4)"
    if _span_overlaps_sorted(start_int, end_int, _GEOIP_BOGON_SPANS):
        return "GeoIP 名单禁止包含私网/回环/CGNAT/文档保留网段"
    if check_foreign_canary and _span_overlaps_sorted(
        start_int, end_int, _FOREIGN_CANARY_SPANS
    ):
        return "检测到境外公共 DNS 保留网段投毒"
    return ""


# Pure-Python RFC 8032 Ed25519 verifier (zero external dependencies)
_ED_P = (1 << 255) - 19
_ED_L = (1 << 252) + 27742317777372353535851937790883648493
_ED_D = (-121665 * pow(121666, _ED_P - 2, _ED_P)) % _ED_P
_ED_I = pow(2, (_ED_P - 1) // 4, _ED_P)


def _ed_recover_x(y: int, sign: int):
    if y >= _ED_P:
        return None
    x2 = (y * y - 1) * pow(_ED_D * y * y + 1, _ED_P - 2, _ED_P) % _ED_P
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (_ED_P + 3) // 8, _ED_P)
    if (x * x - x2) % _ED_P != 0:
        x = (x * _ED_I) % _ED_P
    if (x * x - x2) % _ED_P != 0:
        return None
    if (x & 1) != sign:
        x = _ED_P - x
    return x


_ED_BY = (4 * pow(5, _ED_P - 2, _ED_P)) % _ED_P
_ED_BX = _ed_recover_x(_ED_BY, 0)
_ED_B = (_ED_BX, _ED_BY, 1, (_ED_BX * _ED_BY) % _ED_P)


def _ed_point_add(p1, p2):
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = ((y1 - x1) * (y2 - x2)) % _ED_P
    b = ((y1 + x1) * (y2 + x2)) % _ED_P
    c = (2 * _ED_D * t1 * t2) % _ED_P
    d = (2 * z1 * z2) % _ED_P
    e = (b - a) % _ED_P
    f = (d - c) % _ED_P
    g = (d + c) % _ED_P
    h = (b + a) % _ED_P
    return ((e * f) % _ED_P, (g * h) % _ED_P, (f * g) % _ED_P, (e * h) % _ED_P)


def _ed_point_mul(s: int, p):
    q = (0, 1, 1, 0)
    r = p
    while s > 0:
        if s & 1:
            q = _ed_point_add(q, r)
        r = _ed_point_add(r, r)
        s >>= 1
    return q


def _ed_point_compress(p) -> bytes:
    x, y, z, _ = p
    zinv = pow(z, _ED_P - 2, _ED_P)
    x = (x * zinv) % _ED_P
    y = (y * zinv) % _ED_P
    return (y | ((x & 1) << 255)).to_bytes(32, "little")


def _ed_point_decompress(b: bytes):
    if len(b) != 32:
        return None
    y = int.from_bytes(b, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    x = _ed_recover_x(y, sign)
    if x is None:
        return None
    return (x, y, 1, (x * y) % _ED_P)


def _parse_ed25519_bytes(raw: str, expected_len: int) -> bytes:
    s = raw.strip()
    if not s:
        raise ValueError("empty key/signature")
    if len(s) == expected_len * 2:
        try:
            data = bytes.fromhex(s)
            if len(data) == expected_len:
                return data
        except ValueError:
            pass
    data = base64.b64decode(s, validate=True)
    if len(data) != expected_len:
        raise ValueError(f"expected {expected_len} bytes, got {len(data)}")
    return data


_ED_IDENTITY = (0, 1, 1, 0)


def _ed_is_small_order(pt) -> bool:
    """[8]P == 单位元 表示 P 属于小阶子群（含单位元本身）。"""
    try:
        return _ed_point_compress(_ed_point_mul(8, pt)) == _ed_point_compress(_ED_IDENTITY)
    except Exception:
        return True


def ed25519_verify(pub: bytes, message: bytes, sig: bytes) -> bool:
    if len(pub) != 32 or len(sig) != 64:
        return False
    a_pt = _ed_point_decompress(pub)
    r_pt = _ed_point_decompress(sig[:32])
    if a_pt is None or r_pt is None:
        return False
    # 拒绝小阶公钥 / 小阶 R：否则 identity 公钥可对任意消息伪造有效签名
    if _ed_is_small_order(a_pt) or _ed_is_small_order(r_pt):
        return False
    s = int.from_bytes(sig[32:], "little")
    if s >= _ED_L:
        return False
    k = int.from_bytes(hashlib.sha512(sig[:32] + pub + message).digest(), "little") % _ED_L
    lhs = _ed_point_mul(s, _ED_B)
    rhs = _ed_point_add(r_pt, _ed_point_mul(k, a_pt))
    return _ed_point_compress(lhs) == _ed_point_compress(rhs)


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


def _validate_src_geoip_invariants(src: Path, require_disjoint: bool = False) -> None:
    if not src.is_dir():
        return
    p_china = src / "china.txt"
    p_cn = src / "cn.txt"
    china_iv = None
    cn_iv = None
    if p_china.is_file():
        china_iv, _ = _load_file_intervals_cached(p_china)
    if p_cn.is_file():
        cn_iv, _ = _load_file_intervals_cached(p_cn)
    if china_iv is not None and cn_iv is not None:
        if not _intervals_is_subset(china_iv, cn_iv):
            raise SystemExit(
                "GeoIP 名单不变量校验失败：china.txt 存在超出 cn.txt 的异常网段（疑似名单损坏或投毒）"
            )
    seen_prov_spans = []
    seen_prov_iv = ((), ())
    for code, name, short in PROVINCES:
        p_prov = src / f"{code}.txt"
        if not p_prov.is_file():
            continue
        prov_iv, _ = _load_file_intervals_cached(p_prov)
        if cn_iv is not None and not _intervals_is_subset(prov_iv, cn_iv):
            raise SystemExit(
                f"GeoIP 名单不变量校验失败：{code}.txt ({name}/{short}) 存在超出 cn.txt 的异常网段（疑似名单投毒）"
            )
        if code not in HKMOTW_CODES and china_iv is not None:
            if not _intervals_is_subset(prov_iv, china_iv):
                raise SystemExit(
                    f"GeoIP 名单不变量校验失败：{code}.txt ({name}/{short}) 存在超出 china.txt 的异常网段（疑似名单投毒）"
                )
        if require_disjoint:
            if seen_prov_iv[0] and _intervals_overlap(prov_iv, seen_prov_iv):
                raise SystemExit(
                    f"GeoIP 名单不变量校验失败：{code}.txt ({name}/{short}) 与其他省份存在网段重叠"
                )
            seen_prov_spans.extend(zip(prov_iv[0], prov_iv[1]))
            seen_prov_iv = _merge_raw_intervals(seen_prov_spans)


def _load_file_intervals_cached(p: Path):
    stat_res = p.stat()
    max_bytes = MAX_IPLIST_FILE_BYTES
    env_mb = os.environ.get("SETIP_MAX_IPLIST_BYTES", "").strip()
    if env_mb.isdigit() and int(env_mb) > 0:
        max_bytes = int(env_mb)
    is_prov_file = len(p.name) == 10 and p.name[:6].isdigit() and p.name.endswith(".txt")
    max_lines = MAX_PROVINCE_IPLIST_LINES if is_prov_file else MAX_IPLIST_LINES
    env_ml = os.environ.get("SETIP_MAX_IPLIST_LINES", "").strip()
    if env_ml.isdigit() and int(env_ml) > 0:
        max_lines = int(env_ml)
    if stat_res.st_size > max_bytes:
        raise SystemExit(
            f"名单文件 {p.name} 体积超出安全上限 ({stat_res.st_size} > {max_bytes} bytes)"
        )
    cache_key = (str(p.resolve()), stat_res.st_mtime_ns, stat_res.st_size, max_lines)
    cached_iv = _FILE_INTERVALS_CACHE.get(cache_key)
    if cached_iv is not None:
        return cached_iv, _FILE_META_CACHE[cache_key]

    raw_spans = []
    is_cn_geoip = p.name in ("china.txt", "cn.txt", "CN.txt") or is_prov_file
    with open(p, encoding="utf-8-sig", errors="replace") as f:
        for lineno, line in enumerate(f, start=1):
            if lineno > max_lines:
                raise SystemExit(
                    f"名单文件 {p.name} 行数超出安全上限 (>{max_lines} 行)"
                )
            cleaned_line = line.lstrip("\ufffd").strip()
            if not cleaned_line or cleaned_line.startswith("#"):
                continue
            v = cleaned_line.split("#", 1)[0].strip()
            if not v:
                continue
            if ":" in v:
                raise SystemExit(
                    f"名单文件 {p.name} 第 {lineno} 行仅允许公网 IPv4 网段: {v}"
                )
            try:
                s_int, e_int, pfx = _parse_v4_cidr_fast(v)
            except ValueError:
                raise SystemExit(
                    f"名单文件 {p.name} 第 {lineno} 行存在无效 CIDR 网段: {v}"
                )
            bad_reason = _is_prohibited_geoip_v4_span(
                s_int, e_int, pfx, check_foreign_canary=is_cn_geoip
            )
            if bad_reason:
                raise SystemExit(
                    f"名单文件 {p.name} 第 {lineno} 行包含非法网段（{bad_reason}）: {v}"
                )
            raw_spans.append((s_int, e_int))

    valid_count = len(raw_spans)
    if valid_count < 5:
        raise SystemExit(
            f"名单文件 {p.name} 有效公网 IPv4 网段数异常（仅 {valid_count} 条，小于安全阈值 5）"
        )
    intervals = _merge_raw_intervals(raw_spans)
    _FILE_INTERVALS_CACHE[cache_key] = intervals
    _FILE_META_CACHE[cache_key] = valid_count
    return intervals, valid_count


def _load_file_cached(p: Path, warn_invalid: bool = True):
    intervals, _ = _load_file_intervals_cached(p)
    stat_res = p.stat()
    is_prov_file = len(p.name) == 10 and p.name[:6].isdigit() and p.name.endswith(".txt")
    max_lines = MAX_PROVINCE_IPLIST_LINES if is_prov_file else MAX_IPLIST_LINES
    env_ml = os.environ.get("SETIP_MAX_IPLIST_LINES", "").strip()
    if env_ml.isdigit() and int(env_ml) > 0:
        max_lines = int(env_ml)
    cache_key = (str(p.resolve()), stat_res.st_mtime_ns, stat_res.st_size, max_lines)
    cached = _FILE_NETS_CACHE.get(cache_key)
    if cached is not None:
        return cached[0], intervals
    nets_tuple = _intervals_to_v4_networks(intervals[0], intervals[1])
    _FILE_NETS_CACHE[cache_key] = (nets_tuple, ())
    return nets_tuple, intervals


def load_file_nets(p: Path, warn_invalid: bool = True):
    nets, _ = _load_file_cached(p, warn_invalid=warn_invalid)
    return nets


def ip_in_file_nets(addr, p: Path, warn_invalid: bool = False) -> bool:
    if addr.version != 4:
        return False
    (starts, ends), _ = _load_file_intervals_cached(p)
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

    combined_spans = []
    for s in shorts:
        file_key = SHORT_TO_CODE[s]
        p = src / f"{file_key}.txt"
        (starts, ends), valid_count = _load_file_intervals_cached(p)
        if valid_count < 5:
            raise SystemExit(
                f"地区 {s} ({p.name}) 有效 IPv4 网段数异常（仅 {valid_count} 条，小于安全阈值 5），中止更新"
            )
        combined_spans.extend(zip(starts, ends))
    m_starts, m_ends = _merge_raw_intervals(combined_spans)
    collapsed = list(_intervals_to_v4_networks(m_starts, m_ends))
    if len(collapsed) < 5:
        raise SystemExit(
            f"地区 {shorts} 网段数异常（仅 {len(collapsed)} 条，小于安全阈值 5），中止更新"
        )
    _COLLAPSED_CACHE[collapse_key] = tuple(collapsed)
    return collapsed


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
    if os.environ.get("SETIP_NO_ROOT_CHECK", "0") != "1":
        return {}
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
        if v is None:
            items = []
        elif isinstance(v, list):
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
    # RFC 6761 Section 6.4: .invalid MUST never resolve (prevents Fake-IP proxy hijacking)
    if norm == "invalid" or norm.endswith(".invalid"):
        raise OSError("RFC 6761 保留域名 .invalid 不可解析 (NXDOMAIN)")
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
    if os.environ.get("SETIP_NO_ROOT_CHECK", "0") != "1":
        return {}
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


def _local_name_to_manifest_rel(fname: str) -> str:
    if fname == "china.txt":
        return "special/china.txt"
    if fname in ("cn.txt", "CN.txt"):
        return "country/CN.txt"
    if len(fname) == 10 and fname[:6].isdigit() and fname.endswith(".txt"):
        return f"cncity/{fname}"
    return ""


def _parse_iso_utc_ts(raw_val) -> float:
    if not isinstance(raw_val, str) or not raw_val.strip():
        raise ValueError("missing or non-string timestamp")
    s = raw_val.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(s)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.timestamp()


def run_validate_dataset_mode():
    src = Path(os.environ.get("SRC_DIR", "").strip())
    if not src.is_dir():
        raise SystemExit(f"名单目录不存在: {src}")
    req_raw = os.environ.get("REQ_FILES", "").strip()
    req_files = [x for x in LIST_SPLIT_RE.split(req_raw) if x] if req_raw else []
    manifest_file = os.environ.get("MANIFEST_FILE", "").strip()
    manifest_sig_file = os.environ.get("MANIFEST_SIG_FILE", "").strip()
    data_pubkey = os.environ.get("DATA_PUBKEY", "").strip()
    require_sig = os.environ.get("REQUIRE_DATA_SIG", "0").strip() == "1"
    require_disjoint = os.environ.get("REQUIRE_DISJOINT_PROVINCES", "0").strip() == "1"
    prev_cache_str = os.environ.get("PREV_CACHE_DIR", "").strip()
    allow_expansion = os.environ.get("ALLOW_EXPANSION", "0").strip() == "1"
    allow_shrink = os.environ.get("ALLOW_SHRINK", "0").strip() == "1"
    allow_stale_manifest = os.environ.get("ALLOW_STALE_MANIFEST", "0").strip() == "1"

    manifest_files_meta = None
    manifest_ts = None
    if manifest_file and Path(manifest_file).is_file():
        try:
            mf_bytes = Path(manifest_file).read_bytes()
        except OSError as exc:
            raise SystemExit(f"读取 manifest.json 失败: {exc}")
        if len(mf_bytes) > 512 * 1024:
            raise SystemExit("manifest.json 体积超出安全上限")
        has_sig = bool(manifest_sig_file and Path(manifest_sig_file).is_file())
        if has_sig or require_sig:
            if not has_sig:
                raise SystemExit("缺少 manifest.json.sig 签名文件")
            if not data_pubkey:
                raise SystemExit("未配置数据验签公钥 (DATA_PUBKEY)")
            try:
                pub_bytes = _parse_ed25519_bytes(data_pubkey, 32)
                sig_bytes = _parse_ed25519_bytes(
                    Path(manifest_sig_file).read_text(encoding="ascii", errors="strict"),
                    64,
                )
            except Exception as exc:
                raise SystemExit(f"GeoIP 清单签名格式无效: {exc}")
            if not ed25519_verify(pub_bytes, mf_bytes, sig_bytes):
                raise SystemExit("GeoIP 清单签名校验失败（疑似数据源被篡改）")
        try:
            mf_obj = json.loads(mf_bytes.decode("utf-8"))
        except Exception as exc:
            raise SystemExit(f"manifest.json 解析失败: {exc}")
        if not isinstance(mf_obj, dict) or not isinstance(mf_obj.get("files"), dict):
            raise SystemExit("manifest.json 结构无效")
        manifest_files_meta = mf_obj["files"]
        if mf_obj.get("disjoint_provinces") is True:
            require_disjoint = True
        if "generated_at" in mf_obj or require_sig:
            try:
                manifest_ts = _parse_iso_utc_ts(mf_obj.get("generated_at"))
            except Exception as exc:
                raise SystemExit(f"manifest.json generated_at 字段无效: {exc}")
            now_ts = time.time()
            if manifest_ts > now_ts + 86400:
                raise SystemExit("manifest.json generated_at 指向未来时间，已拒绝")
            if not allow_stale_manifest and (now_ts - manifest_ts) > MAX_MANIFEST_AGE_DAYS * 86400:
                raise SystemExit(
                    f"manifest.json 已过期超过 {MAX_MANIFEST_AGE_DAYS} 天，疑似重放旧快照"
                )
    elif require_sig:
        raise SystemExit("严格验签模式要求提供 manifest.json 与 manifest.json.sig")

    prev_ts_raw = os.environ.get("PREV_MANIFEST_TS", "").strip()
    prev_baseline_ts = None
    if manifest_ts is not None and prev_ts_raw:
        # 首选基线：上次“已通过验签并应用”的 manifest 时间戳（由 .applied_state 持久化），
        # 格式损坏时 fail-closed 拒绝，绝不静默跳过防回滚检查
        try:
            prev_baseline_ts = _parse_iso_utc_ts(prev_ts_raw)
        except Exception as exc:
            raise SystemExit(
                f"本地防回滚基线 APPLIED_DATA_TS 格式无效 ({prev_ts_raw!r}): {exc}"
            )
    elif manifest_ts is not None and prev_cache_str:
        # 兜底（首次升级、尚无 APPLIED_DATA_TS 时）：读缓存内旧 manifest，但仍要求文件存在且签名有效；
        # 缓存内已有旧名单或旧签名却缺少 manifest.json 时同样 fail-closed 拒绝，杜绝“删 manifest 绕过基线”
        prev_dir_p = Path(prev_cache_str)
        prev_mf = prev_dir_p / "manifest.json"
        if prev_mf.is_file():
            baseline_ok = False
            prev_bytes = None
            try:
                prev_bytes = prev_mf.read_bytes()
            except OSError:
                prev_bytes = None
            if prev_bytes is not None:
                if require_sig and data_pubkey:
                    try:
                        prev_sig_path = prev_dir_p / "manifest.json.sig"
                        prev_sig = _parse_ed25519_bytes(
                            prev_sig_path.read_text(encoding="ascii", errors="strict"), 64
                        )
                        baseline_ok = ed25519_verify(
                            _parse_ed25519_bytes(data_pubkey, 32), prev_bytes, prev_sig
                        )
                    except Exception:
                        baseline_ok = False
                    if not baseline_ok:
                        raise SystemExit(
                            "本地缓存 manifest.json 签名无效或缺失，无法建立防回滚基线"
                            "（如确认可丢弃缓存，请删除缓存目录后重试）"
                        )
                else:
                    baseline_ok = True
            if baseline_ok:
                try:
                    prev_obj = json.loads(prev_bytes.decode("utf-8"))
                    if not isinstance(prev_obj, dict) or "generated_at" not in prev_obj:
                        raise ValueError("missing generated_at")
                    prev_baseline_ts = _parse_iso_utc_ts(prev_obj.get("generated_at"))
                except Exception as exc:
                    if require_sig:
                        raise SystemExit(
                            f"本地缓存 manifest.json 时间戳无效，无法建立防回滚基线: {exc}"
                        )
                    prev_baseline_ts = None
        elif require_sig and prev_dir_p.is_dir():
            has_existing_cache = (
                (prev_dir_p / "manifest.json.sig").is_file()
                or (prev_dir_p / "china.txt").is_file()
                or (prev_dir_p / "cn.txt").is_file()
            )
            if has_existing_cache:
                raise SystemExit(
                    "本地缓存缺少 manifest.json，无法建立防回滚基线"
                    "（如确认可丢弃缓存，请删除缓存目录后重试）"
                )

    if prev_baseline_ts is not None and manifest_ts is not None and manifest_ts < prev_baseline_ts:
        raise SystemExit("manifest.json generated_at 早于本地已应用版本，拒绝重放回滚")

    loaded_names = set()
    total_lines = 0
    target_files = []
    for rf in req_files:
        p = src / rf
        if not p.is_file():
            raise SystemExit(f"缺少必需名单文件: {rf}")
        if rf not in loaded_names:
            loaded_names.add(rf)
            target_files.append(p)
    for p in sorted(src.glob("*.txt")):
        if not p.is_file() or p.name in loaded_names:
            continue
        if p.name in ("china.txt", "cn.txt", "CN.txt") or (
            len(p.name) == 10 and p.name[:6].isdigit() and p.name.endswith(".txt")
        ):
            loaded_names.add(p.name)
            target_files.append(p)

    custom_ml = os.environ.get("SETIP_MAX_IPLIST_LINES", "").strip()
    total_ceiling = (
        max(MAX_DATASET_TOTAL_LINES, int(custom_ml) * 4)
        if (custom_ml.isdigit() and int(custom_ml) > 0)
        else MAX_DATASET_TOTAL_LINES
    )

    loaded_ivs = {}
    for p in target_files:
        if manifest_files_meta is not None:
            rel_key = _local_name_to_manifest_rel(p.name)
            if rel_key:
                if rel_key not in manifest_files_meta:
                    raise SystemExit(
                        f"manifest.json 缺少必需文件条目: {rel_key}"
                    )
                meta = manifest_files_meta[rel_key]
                if not isinstance(meta, dict):
                    raise SystemExit(
                        f"manifest.json 条目格式无效 ({rel_key}): 必须为对象"
                    )
                expected_sha = meta.get("sha256")
                if (
                    not isinstance(expected_sha, str)
                    or len(expected_sha.strip()) != 64
                    or not all(c in "0123456789abcdefABCDEF" for c in expected_sha.strip())
                ):
                    raise SystemExit(
                        f"manifest.json 缺少有效的 sha256 哈希 ({rel_key})"
                    )
                expected_sha = expected_sha.strip().lower()
                raw_b = p.read_bytes()
                actual_sha = hashlib.sha256(raw_b).hexdigest()
                if actual_sha != expected_sha:
                    raise SystemExit(
                        f"名单文件 {p.name} SHA-256 与 manifest.json 不一致（疑似传输损坏或投毒）"
                    )
                if "bytes" in meta:
                    exp_bytes = meta["bytes"]
                    if isinstance(exp_bytes, bool) or not isinstance(exp_bytes, int) or exp_bytes != len(raw_b):
                        raise SystemExit(
                            f"名单文件 {p.name} 字节数与 manifest.json 不一致"
                        )
        iv, cnt = _load_file_intervals_cached(p)
        loaded_ivs[p.name] = iv
        total_lines += cnt
        if total_lines > total_ceiling:
            raise SystemExit(
                f"GeoIP 名单总行数超出安全上限 ({total_lines} > {total_ceiling})"
            )

    _validate_src_geoip_invariants(src, require_disjoint=require_disjoint)

    if prev_cache_str and (not allow_expansion or not allow_shrink):
        prev_dir = Path(prev_cache_str)
        if prev_dir.is_dir():
            for fname, new_iv in loaded_ivs.items():
                prev_p = prev_dir / fname
                if not prev_p.is_file():
                    continue
                try:
                    prev_iv, _ = _load_file_intervals_cached(prev_p)
                except SystemExit:
                    continue
                prev_ips = _intervals_ip_count(prev_iv)
                if prev_ips < 4096:
                    continue
                new_ips = _intervals_ip_count(new_iv)
                is_national = fname in ("china.txt", "cn.txt", "CN.txt")
                if not allow_expansion:
                    max_expand = (
                        MAX_NATIONAL_EXPAND_RATIO if is_national else MAX_PROVINCE_EXPAND_RATIO
                    )
                    if new_ips > prev_ips * (1.0 + max_expand):
                        grow_pct = ((new_ips / prev_ips) - 1.0) * 100.0
                        raise SystemExit(
                            f"名单文件 {fname} IP 总量异常暴增 (+{grow_pct:.1f}% > {max_expand * 100:.0f}%)，已中止更新"
                        )
                if not allow_shrink:
                    max_drop = (
                        MAX_NATIONAL_SHRINK_RATIO if is_national else MAX_PROVINCE_SHRINK_RATIO
                    )
                    if new_ips < prev_ips * (1.0 - max_drop):
                        drop_pct = (1.0 - (new_ips / prev_ips)) * 100.0
                        raise SystemExit(
                            f"名单文件 {fname} IP 总量异常骤降 (-{drop_pct:.1f}% > {max_drop * 100:.0f}%)，已中止更新"
                        )


def main():
    mode = (
        os.environ.get("SETIP_ENGINE_MODE", "generate").strip().lower()
        or "generate"
    )
    if mode == "generate":
        run_generate_mode()
    elif mode == "validate_dataset":
        run_validate_dataset_mode()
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
PY
}

probe_pf_host_dns() {
    local host="${1:-}"
    local timeout="${2:-3}"
    _trim_var host
    if [ -z "$host" ]; then
        printf 'ERR|目标主机不能为空\n'
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        printf 'ERR|未安装 python3\n'
        return 1
    fi
    PROBE_HOST="$host" \
    PROBE_TIMEOUT="$timeout" \
    SETIP_MOCK_DNS_MAP="${SETIP_MOCK_DNS_MAP:-}" \
    run_engine_mode "probe_dns"
}

lookup_ip_province() {
    local ip="${1:-}"
    _trim_var ip
    [ -n "$ip" ] || return 0
    [ -d "${CACHE_DIR:-}" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    _acquire_setip_shared_lock || return 0
    TEST_IP="$ip" \
    SRC_DIR="$CACHE_DIR" \
    run_engine_mode "lookup_ip_province" 2>/dev/null || true
    _release_setip_shared_lock
}

run_python_generator() {
    local src_dir="$1"
    local gen_npm="$2"
    local out_nft="$3"
    local out_pf_nft="$4"
    local out_meta="$5"
    local out_pf_dns_state="$6"
    local pf_only="${7:-0}"
    local out_meta_tsv="${8:-}"
    local rules_str=""
    local pf_rules_str=""
    local detected_ssh_ports=""
    local eff_ssh_conn="${SSH_CONNECTION:-}"
    local eff_ssh_client="${SSH_CLIENT:-}"

    if [ "${#RULES[@]}" -gt 0 ]; then
        rules_str="$(printf '%s\n' "${RULES[@]}")"
    fi
    if [ "${#PF_RULES[@]}" -gt 0 ]; then
        pf_rules_str="$(printf '%s\n' "${PF_RULES[@]}")"
    fi
    detected_ssh_ports="$(detect_ssh_ports 2>/dev/null || true)"

    if [ -z "$eff_ssh_conn" ] && [ -z "$eff_ssh_client" ]; then
        local detected_ssh_env=""
        if detected_ssh_env="$(detect_ssh_client_env 2>/dev/null || true)" && [ -n "$detected_ssh_env" ]; then
            local sline=""
            local -a ssh_toks=()
            while IFS= read -r sline || [ -n "$sline" ]; do
                case "$sline" in
                    SSH_CONNECTION=*)
                        eff_ssh_conn="${sline#SSH_CONNECTION=}"
                        ;;
                    SSH_CLIENT=*)
                        eff_ssh_client="${sline#SSH_CLIENT=}"
                        ;;
                    *)
                        ssh_toks=()
                        read -ra ssh_toks <<< "$sline"
                        if [ "${#ssh_toks[@]}" -ge 4 ] && [ -z "$eff_ssh_conn" ]; then
                            eff_ssh_conn="$sline"
                        elif [ "${#ssh_toks[@]}" -ge 3 ] && [ -z "$eff_ssh_client" ]; then
                            eff_ssh_client="$sline"
                        fi
                        ;;
                esac
            done <<< "$detected_ssh_env"
        fi
    fi

    RULES_STR="$rules_str" \
    PF_RULES_STR="$pf_rules_str" \
    SRC_DIR="$src_dir" \
    GEN_NPM="$gen_npm" \
    OUT_NFT="$out_nft" \
    OUT_PF_NFT="$out_pf_nft" \
    OUT_META="$out_meta" \
    OUT_META_TSV="$out_meta_tsv" \
    OUT_PF_DNS_STATE="$out_pf_dns_state" \
    PF_DNS_CACHE_FILE="$PF_DNS_STATE" \
    EXTRA_ALLOW="$EXTRA_ALLOW" \
    LOCAL_ALLOW="$LOCAL_ALLOW" \
    IPV6_MODE="$IPV6_MODE" \
    ENABLE_NPM="$ENABLE_NPM" \
    NPM_ALL_PROVINCES="$NPM_ALL_PROVINCES" \
    ENABLE_FW="$ENABLE_FW" \
    ENABLE_PF="$ENABLE_PF" \
    NFT_TABLE="$NFT_TABLE" \
    PF_NFT_TABLE="$PF_NFT_TABLE" \
    PF_CONNMARK="${PF_CONNMARK:-0x5e710000}" \
    PF_CONNMARK_MASK="${PF_CONNMARK_MASK:-0xffff0000}" \
    SETIP_FORCE="${SETIP_FORCE:-0}" \
    SSH_CONNECTION="$eff_ssh_conn" \
    SSH_CLIENT="$eff_ssh_client" \
    DETECTED_SSH_PORTS="$detected_ssh_ports" \
    PF_ONLY="$pf_only" \
    VALIDATE_RULES_SYNTAX="${VALIDATE_RULES_SYNTAX:-0}" \
    SETIP_MOCK_DNS_MAP="${SETIP_MOCK_DNS_MAP:-}" \
    SETIP_MAX_IPLIST_BYTES="${SETIP_MAX_IPLIST_BYTES:-1048576}" \
    SETIP_MAX_IPLIST_LINES="${SETIP_MAX_IPLIST_LINES:-25000}" \
    run_engine_mode "generate"
}

# 单次纯 Bash 读取 14 列 meta.tsv（使用非空白分隔符 \x1f 避免连续空 Tab 列折叠错位）
_read_meta_tsv() {
    local tsv_file="${1:-}"
    local fallback_json="${2:-}"

    # shellcheck disable=SC2034
    META_FW_RULE_COUNT="0"
    # shellcheck disable=SC2034
    META_NPM_RULE_COUNT="0"
    # shellcheck disable=SC2034
    META_NPM_FILE_COUNT="0"
    # shellcheck disable=SC2034
    META_PF_RULE_COUNT="0"
    # shellcheck disable=SC2034
    META_PF_DOMAIN_COUNT="0"
    # shellcheck disable=SC2034
    META_PF_DNS_CHANGED="False"
    # shellcheck disable=SC2034
    META_SSH_PORT_COVERED="False"
    # shellcheck disable=SC2034
    META_SSH_RISK="none"
    # shellcheck disable=SC2034
    META_SSH_CLIENT_IP=""
    # shellcheck disable=SC2034
    META_SSH_SERVER_PORT=""
    # shellcheck disable=SC2034
    META_SSH_CLIENT_UNKNOWN="False"
    # shellcheck disable=SC2034
    META_SSH_POLICY_HASH=""
    # shellcheck disable=SC2034
    META_PF_DNS_DIFF=""
    # shellcheck disable=SC2034
    META_PF_STALE_UDP=""

    local line=""
    if [ -n "$tsv_file" ] && [ -s "$tsv_file" ]; then
        IFS= read -r line < "$tsv_file" || [ -n "$line" ] || return 1
    elif [ -n "$fallback_json" ] && [ -s "$fallback_json" ]; then
        line="$(META_FILE="$fallback_json" python3 - <<'PY'
import json, os
with open(os.environ["META_FILE"], encoding="utf-8") as f:
    d = json.load(f)
keys = [
    "fw_rule_count", "npm_rule_count", "npm_file_count",
    "pf_rule_count", "pf_domain_count", "pf_dns_changed",
    "ssh_port_covered", "ssh_risk", "ssh_client_ip",
    "ssh_server_port", "ssh_client_unknown", "ssh_policy_hash",
    "pf_dns_diff", "pf_stale_udp",
]
print("\t".join("" if d.get(k) is None else str(d.get(k)) for k in keys))
PY
        )" || return 1
    else
        log_err "未找到引擎元数据输出文件: ${tsv_file:-$fallback_json}"
        return 1
    fi

    line="${line%$'\r'}"
    local sep=$'\x1f'
    local safe_line="${line//$'\t'/$sep}"

    # shellcheck disable=SC2034
    IFS="$sep" read -r \
        META_FW_RULE_COUNT \
        META_NPM_RULE_COUNT \
        META_NPM_FILE_COUNT \
        META_PF_RULE_COUNT \
        META_PF_DOMAIN_COUNT \
        META_PF_DNS_CHANGED \
        META_SSH_PORT_COVERED \
        META_SSH_RISK \
        META_SSH_CLIENT_IP \
        META_SSH_SERVER_PORT \
        META_SSH_CLIENT_UNKNOWN \
        META_SSH_POLICY_HASH \
        META_PF_DNS_DIFF \
        META_PF_STALE_UDP \
        _ <<< "${safe_line}${sep}"

    META_FW_RULE_COUNT="${META_FW_RULE_COUNT:-0}"
    # shellcheck disable=SC2034
    META_NPM_RULE_COUNT="${META_NPM_RULE_COUNT:-0}"
    # shellcheck disable=SC2034
    META_NPM_FILE_COUNT="${META_NPM_FILE_COUNT:-0}"
    META_PF_RULE_COUNT="${META_PF_RULE_COUNT:-0}"
    META_PF_DOMAIN_COUNT="${META_PF_DOMAIN_COUNT:-0}"
    META_PF_DNS_CHANGED="${META_PF_DNS_CHANGED:-False}"
    META_SSH_PORT_COVERED="${META_SSH_PORT_COVERED:-False}"
    META_SSH_RISK="${META_SSH_RISK:-none}"
    META_SSH_CLIENT_UNKNOWN="${META_SSH_CLIENT_UNKNOWN:-False}"
    return 0
}

# ==================== FW 快照、未确认回滚标记与双层精准 SSH 回滚 ====================

_write_fw_unconfirmed() {
    local fw_hash="${1:-}"
    local target="${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}"
    mkdir -p "$(dirname "$target")" 2>/dev/null || return 1
    local tmp_f=""
    tmp_f="$(mktemp "${target}.tmp.XXXXXX" 2>/dev/null)" || return 1
    if printf '%s\n' "$fw_hash" > "$tmp_f" 2>/dev/null && chmod 0600 "$tmp_f" 2>/dev/null && mv -f -- "$tmp_f" "$target" 2>/dev/null; then
        return 0
    fi
    rm -f -- "$tmp_f" 2>/dev/null || true
    return 1
}

_is_fw_blocked_by_unconfirmed() {
    if [ -t 0 ] || [ "${SETIP_FORCE:-0}" = "1" ]; then
        return 1
    fi
    local unconfirmed_file="${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}"
    # 非交互模式：只要存在未确认回滚标记就阻断，不因配置 hash 变化而解除。
    # 否则用户在回滚后修改规则（最常见的是补 EXTRA_ALLOW 修 SSH）会让标记立即失效，
    # 定时任务会在没有任何回滚看门狗的情况下重载规则并覆盖开机持久化文件。
    [ -f "$unconfirmed_file" ] || return 1
    local _u_hash=""
    IFS= read -r _u_hash < "$unconfirmed_file" || true
    _trim_var _u_hash
    if [ -z "$_u_hash" ]; then
        # 空标记只可能来自写入失败或外部截断，留着会让非交互 apply 永久跳过防火墙
        log_warn "检测到空的未确认回滚标记，已自动清理: ${unconfirmed_file}"
        rm -f -- "$unconfirmed_file" 2>/dev/null || true
        return 1
    fi
    return 0
}

# 识别防火墙端口类目标（含合法端口/端口段及手改畸形纯数字/端口段，防止误归类为 NPM 组）
_is_fw_port_like_target() {
    local t="${1:-}"
    if is_port_target "$t"; then
        return 0
    fi
    [[ "$t" =~ ^[[:space:]]*[0-9]+([[:space:],，、;；-]+[0-9]+)*[[:space:]]*$ ]]
}

_json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\n'/\\n}"
    printf '%s' "$s"
}

_json_unescape() {
    local s="${1:-}"
    if [[ "$s" != *\\* ]] && [[ "$s" != *\"* ]]; then
        printf '%s' "$s"
        return 0
    fi
    local out="" i=0 len="${#s}" ch="" nxt=""
    while [ "$i" -lt "$len" ]; do
        ch="${s:i:1}"
        if [ "$ch" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
            nxt="${s:i+1:1}"
            case "$nxt" in
                \"|\\|/) out+="$nxt"; i=$((i + 2)) ;;
                n) out+=$'\n'; i=$((i + 2)) ;;
                r) out+=$'\r'; i=$((i + 2)) ;;
                t) out+=$'\t'; i=$((i + 2)) ;;
                *) return 2 ;;
            esac
        elif [ "$ch" = "\\" ] || [ "$ch" = "\"" ]; then
            return 2
        else
            out+="$ch"
            i=$((i + 1))
        fi
    done
    printf '%s' "$out"
    return 0
}

# 纯 Bash 解析标准多行 .fw_last_good.json；非标准/单行/\uXXXX/畸形 JSON 返回 2 以交由 Python 兜底解析或报错
_parse_fw_last_good_json() {
    local target="$1"
    [ -r "$target" ] || return 1
    local -a out_lines=()
    local line="" phase="start" in_rules=0 key="" raw_val="" val=""
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        _trim_var line
        [ -z "$line" ] && continue

        if [ "$phase" = "start" ]; then
            [ "$line" = "{" ] || return 2
            phase="body"
            continue
        fi
        if [ "$phase" = "done" ]; then
            return 2
        fi

        if [ "$in_rules" -eq 1 ]; then
            if [ "$line" = "]" ] || [ "$line" = "]," ]; then
                in_rules=0
                continue
            fi
            line="${line%,}"
            _trim_var line
            if [[ "$line" =~ ^\"(.*)\"$ ]]; then
                raw_val="${BASH_REMATCH[1]}"
                val="$(_json_unescape "$raw_val")" || return 2
                val="${val//$'\r'/}"
                val="${val//$'\n'/}"
                _trim_var val
                [ -n "$val" ] && out_lines+=("FW_RULE=${val}")
            else
                return 2
            fi
            continue
        fi

        if [ "$line" = "}" ]; then
            phase="done"
            continue
        fi

        line="${line%,}"
        _trim_var line
        if [[ "$line" =~ ^\"FW_RULES\"[[:space:]]*:[[:space:]]*\[\]$ ]]; then
            continue
        elif [[ "$line" =~ ^\"FW_RULES\"[[:space:]]*:[[:space:]]*\[$ ]]; then
            in_rules=1
            continue
        elif [[ "$line" =~ ^\"(ENABLE_FW|LOCAL_ALLOW|IPV6_MODE|EXTRA_ALLOW)\"[[:space:]]*:[[:space:]]*\"(.*)\"$ ]]; then
            key="${BASH_REMATCH[1]}"
            raw_val="${BASH_REMATCH[2]}"
            val="$(_json_unescape "$raw_val")" || return 2
            val="${val//$'\r'/ }"
            val="${val//$'\n'/ }"
            out_lines+=("${key}=${val}")
        else
            return 2
        fi
    done < "$target"

    if [ "$phase" != "done" ] || [ "$in_rules" -eq 1 ]; then
        return 2
    fi
    if [ "${#out_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${out_lines[@]}"
    fi
    return 0
}

# 仅快照防火墙相关字段及 RULES 中的合法端口规则（不触及 NPM 组与 PF_RULES，纯 Bash 输出 JSON）
save_fw_last_good() {
    local target="${FW_LAST_GOOD_FILE:-${SETIP_DIR}/.fw_last_good.json}"
    mkdir -p "$(dirname "$target")" || return 1

    local -a fw_only_rules=()
    local r="" _codes="" _target="" _state=""
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        if _parse_fw_rule "$r" _codes _target _state && is_port_target "$_target"; then
            fw_only_rules+=("$r")
        fi
    done

    local tmp_json=""
    tmp_json="$(mktemp "${target}.tmp.XXXXXX")" || return 1
    if ! {
        printf '{\n'
        printf '  "ENABLE_FW": "%s",\n' "$(_json_escape "${ENABLE_FW:-yes}")"
        printf '  "LOCAL_ALLOW": "%s",\n' "$(_json_escape "${LOCAL_ALLOW:-yes}")"
        printf '  "IPV6_MODE": "%s",\n' "$(_json_escape "${IPV6_MODE:-drop}")"
        printf '  "EXTRA_ALLOW": "%s",\n' "$(_json_escape "${EXTRA_ALLOW:-}")"
        if [ "${#fw_only_rules[@]}" -eq 0 ]; then
            printf '  "FW_RULES": []\n'
        else
            printf '  "FW_RULES": [\n'
            local idx=0 last=$(( ${#fw_only_rules[@]} - 1 ))
            for ((idx = 0; idx <= last; idx++)); do
                if [ "$idx" -lt "$last" ]; then
                    printf '    "%s",\n' "$(_json_escape "${fw_only_rules[$idx]}")"
                else
                    printf '    "%s"\n' "$(_json_escape "${fw_only_rules[$idx]}")"
                fi
            done
            printf '  ]\n'
        fi
        printf '}\n'
    } > "$tmp_json"; then
        rm -f -- "$tmp_json"
        log_err "写入防火墙配置快照失败: ${target}"
        return 1
    fi

    if ! chmod 0600 "$tmp_json" || ! mv -f -- "$tmp_json" "$target"; then
        rm -f -- "$tmp_json"
        log_err "原子保存防火墙配置快照失败: ${target}"
        return 1
    fi
    return 0
}

# 仅恢复防火墙相关字段与端口规则，保留现有 NPM 组与 PF_RULES（兼容首次无快照降级与损坏配置自愈）
restore_fw_last_good() {
    local target="${FW_LAST_GOOD_FILE:-${SETIP_DIR}/.fw_last_good.json}"
    local unconfirmed_file="${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}"

    if [ ! -f "$target" ] && [ ! -f "$unconfirmed_file" ]; then
        log_err "未找到上次确认成功的防火墙配置快照: ${target}"
        return 1
    fi

    if [ -f "$CONF_FILE" ]; then
        if ! load_config; then
            log_warn "当前配置文件 ${CONF_FILE} 存在加载异常，将基于安全默认值恢复防火墙配置"
        fi
    fi

    local -a kept_npm_rules=()
    local r="" _codes="" _target="" _state=""
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        if _parse_fw_rule "$r" _codes _target _state; then
            if ! _is_fw_port_like_target "$_target"; then
                kept_npm_rules+=("$r")
            fi
        else
            IFS='|' read -r _ _target _ <<< "$r"
            if ! _is_fw_port_like_target "$_target"; then
                kept_npm_rules+=("$r")
            fi
        fi
    done

    # 首次配置即触发回滚（尚无 .fw_last_good.json 但存在 .fw_unconfirmed）：安全降级清空端口规则
    if [ ! -f "$target" ]; then
        ENABLE_FW="yes"
        LOCAL_ALLOW="yes"
        IPV6_MODE="drop"
        if ! validate_extra_allow "${EXTRA_ALLOW:-}" >/dev/null 2>&1; then
            EXTRA_ALLOW=""
        fi
        RULES=()
        for r in ${kept_npm_rules[@]+"${kept_npm_rules[@]}"}; do
            RULES+=("$r")
        done
        save_config || return 1
        rm -f -- "$unconfirmed_file" 2>/dev/null || true
        invalidate_session_caches || true
        log_ok "未找到历史确认快照（首次配置），已清空未确认的防火墙端口规则（端口转发与 NPM 配置保持不变）"
        return 0
    fi

    local snap_out="" bash_parse_rc=0
    snap_out="$(_parse_fw_last_good_json "$target")" || bash_parse_rc=$?
    if [ "$bash_parse_rc" -ne 0 ]; then
        if ! command -v python3 >/dev/null 2>&1 || ! snap_out="$(SNAP_FILE="$target" python3 - <<'PY'
import json, os, sys
with open(os.environ["SNAP_FILE"], encoding="utf-8") as f:
    data = json.load(f)
if not isinstance(data, dict):
    sys.exit(1)
for key, default in (
    ("ENABLE_FW", "yes"),
    ("LOCAL_ALLOW", "yes"),
    ("IPV6_MODE", "drop"),
    ("EXTRA_ALLOW", ""),
):
    val = str(data.get(key, default)).replace("\r", " ").replace("\n", " ")
    print(f"{key}={val}")
rules = data.get("FW_RULES", [])
if isinstance(rules, list):
    for item in rules:
        s = str(item).replace("\r", "").replace("\n", "").strip()
        if s:
            print(f"FW_RULE={s}")
PY
        )"; then
            log_err "解析防火墙配置快照失败: ${target}"
            return 1
        fi
    fi

    local snap_enable_fw="$ENABLE_FW"
    local snap_local_allow="$LOCAL_ALLOW"
    local snap_ipv6_mode="$IPV6_MODE"
    local snap_extra_allow="$EXTRA_ALLOW"
    local -a snap_fw_rules=()
    local line=""
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            ENABLE_FW=*) snap_enable_fw="${line#ENABLE_FW=}" ;;
            LOCAL_ALLOW=*) snap_local_allow="${line#LOCAL_ALLOW=}" ;;
            IPV6_MODE=*) snap_ipv6_mode="${line#IPV6_MODE=}" ;;
            EXTRA_ALLOW=*) snap_extra_allow="${line#EXTRA_ALLOW=}" ;;
            FW_RULE=*) snap_fw_rules+=("${line#FW_RULE=}") ;;
        esac
    done <<< "$snap_out"

    ENABLE_FW="$snap_enable_fw"
    LOCAL_ALLOW="$snap_local_allow"
    IPV6_MODE="$snap_ipv6_mode"
    EXTRA_ALLOW="$snap_extra_allow"
    RULES=()
    for r in ${snap_fw_rules[@]+"${snap_fw_rules[@]}"}; do
        RULES+=("$r")
    done
    for r in ${kept_npm_rules[@]+"${kept_npm_rules[@]}"}; do
        RULES+=("$r")
    done

    save_config || return 1
    rm -f -- "$unconfirmed_file" 2>/dev/null || true
    invalidate_session_caches || true
    log_ok "已还原上次确认成功的防火墙配置（端口转发与 NPM 配置保持不变）"
    return 0
}

# 等待脱离会话的后台看门狗进程退出（上限约 5s）
_wait_pid_exit() {
    local pid="${1:-}"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 0
    local i=0
    while [ "$i" -lt 50 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    return 0
}

_restore_rb_traps() {
    local old_hup="${1:-}" old_int="${2:-}" old_term="${3:-}"
    if [ -n "$old_hup" ]; then
        eval "$old_hup"
    else
        trap - HUP
    fi
    if [ -n "$old_int" ]; then
        eval "$old_int"
    else
        trap - INT
    fi
    if [ -n "$old_term" ]; then
        eval "$old_term"
    else
        trap - TERM
    fi
}

_rollback_nft_before_watchdog() {
    local has_prev="${1:-0}" prev_backup="${2:-}" existed_before="${3:-0}"
    if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
        _run_no_lock_fd nft -f "$prev_backup" >/dev/null 2>&1 || true
    elif [ "$existed_before" -eq 0 ] && _nft_table_exists inet "$NFT_TABLE"; then
        # 仅当本次加载前内核本无表时才清表；表原本存在说明 nft -f 事务已自行回滚，旧表仍生效，禁止删除
        _run_no_lock_fd nft delete table inet "$NFT_TABLE" >/dev/null 2>&1 || true
    fi
}

apply_nft_with_rollback() {
    local final_nft="$1"
    local ssh_port_covered="${2:-False}"
    local ssh_policy_hash="${3:-}"
    local unconfirmed_file="${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}"

    # 短路 1：无未确认回滚标记、内核表已存在且新规则与已确认落盘规则完全一致时，直接跳过重载与回滚
    if [ ! -f "$unconfirmed_file" ] && _nft_table_exists inet "$NFT_TABLE" && [ -f "$RULES_NFT" ] && cmp -s "$final_nft" "$RULES_NFT"; then
        log_ok "防火墙规则无变化，已跳过重复重载（表: table inet ${NFT_TABLE}）"
        return 0
    fi

    if ! _run_no_lock_fd nft -c -f "$final_nft"; then
        log_err "nftables 规则语法预检失败，已中止应用"
        return 1
    fi

    # 在加载新表前记录历史状态，用于双层精准回滚判定
    local table_existed_before=0
    if _nft_table_exists inet "$NFT_TABLE"; then
        table_existed_before=1
    fi
    local unconfirmed_before=0
    if [ -f "$unconfirmed_file" ]; then
        unconfirmed_before=1
    fi
    read_applied_state
    local prev_ssh_policy_hash="${APPLIED_SSH_POLICY_HASH:-}"

    local rb_dir=""
    rb_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-rb.XXXXXX")" || {
        log_err "创建防火墙回滚临时目录失败"
        return 1
    }
    local prev_backup="${rb_dir}/prev.nft"
    local prev_live_raw="${rb_dir}/prev_live.nft"
    local rb_lock="${rb_dir}/lock"
    local wd_pid_file="${rb_dir}/wd.pid"
    local wd_script="${rb_dir}/watchdog.sh"
    local has_prev=0
    if [ "$table_existed_before" -eq 1 ]; then
        # 优先从内核实时导出正在生效的防火墙表，避免磁盘 $RULES_NFT 缺失时回滚 fail-open 清空防护表
        if _run_no_lock_fd nft list table inet "$NFT_TABLE" > "$prev_live_raw" 2>/dev/null && [ -s "$prev_live_raw" ]; then
            if ! _wrap_nft_atomic_table inet "$NFT_TABLE" "$prev_live_raw" "$prev_backup"; then
                log_err "封装当前防火墙内核表快照失败"
                rm -rf -- "$rb_dir"
                return 1
            fi
            has_prev=1
        elif [ -s "$RULES_NFT" ]; then
            if ! cp -a "$RULES_NFT" "$prev_backup"; then
                log_err "备份当前防火墙规则失败"
                rm -rf -- "$rb_dir"
                return 1
            fi
            has_prev=1
        fi
    fi

    local old_hup_trap="" old_int_trap="" old_term_trap=""
    old_hup_trap="$(trap -p HUP || true)"
    old_int_trap="$(trap -p INT || true)"
    old_term_trap="$(trap -p TERM || true)"
    local rb_interrupted=0
    # 同时捕获 HUP/INT/TERM：确保加载期间或看门狗就绪前中断/断线也能确定性回滚并清理临时目录
    trap 'rb_interrupted=1' HUP INT TERM

    # 先仅将新规则加载至内核内存，严禁在确认 ok 前提前覆盖开机持久化文件 $RULES_NFT（防止硬重启永久锁死 SSH）
    if ! _run_no_lock_fd nft -f "$final_nft"; then
        log_err "加载 nftables 规则失败，正在恢复之前的规则..."
        _rollback_nft_before_watchdog "$has_prev" "$prev_backup" "$table_existed_before"
        _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"
        rm -rf -- "$rb_dir"
        return 1
    fi

    if [ "$rb_interrupted" -ne 0 ]; then
        log_warn "收到中断/断线信号，已立即回滚防火墙规则！"
        _rollback_nft_before_watchdog "$has_prev" "$prev_backup" "$table_existed_before"
        _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"
        rm -rf -- "$rb_dir"
        return 1
    fi

    # 精准判定：仅当覆盖 SSH 且满足策略变更/首次建表/上次未确认时才触发 60 秒回滚
    local need_rollback=0
    if { [ "$ssh_port_covered" = "True" ] || [ "$ssh_port_covered" = "true" ]; } \
        && [ "$ENABLE_SSH_ROLLBACK" = "yes" ] \
        && [ -t 0 ] \
        && [ "$SETIP_FORCE" != "1" ]; then
        if [ "$table_existed_before" -eq 0 ] \
            || [ -z "$ssh_policy_hash" ] \
            || [ "$ssh_policy_hash" != "$prev_ssh_policy_hash" ] \
            || [ "$unconfirmed_before" -eq 1 ]; then
            need_rollback=1
        fi
    fi

    if [ "$need_rollback" -eq 0 ]; then
        if [ "$rb_interrupted" -ne 0 ] || ! install -m 0644 "$final_nft" "$RULES_NFT"; then
            if [ "$rb_interrupted" -ne 0 ]; then
                log_warn "收到中断/断线信号，已立即回滚防火墙规则！"
            else
                log_err "写入离线防火墙规则文件失败: ${RULES_NFT}"
            fi
            if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
                _run_no_lock_fd nft -f "$prev_backup" >/dev/null 2>&1 || true
            elif [ "$table_existed_before" -eq 0 ]; then
                clear_firewall_table >/dev/null 2>&1 || true
            else
                log_err "缺少有效旧防火墙表快照，已保留当前 table inet ${NFT_TABLE} 不予 fail-open 清空"
            fi
            _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"
            rm -rf -- "$rb_dir"
            return 1
        fi
        rm -f -- "$unconfirmed_file" 2>/dev/null || true
        rm -rf -- "$rb_dir"
        _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"
        log_ok "nftables 规则已原子替换并生效（表: table inet ${NFT_TABLE}）"
        return 0
    fi

    # 若此前内核无活跃表但磁盘残留旧 $RULES_NFT，先清理残留文件确保确认期间硬重启不会误加载
    if [ "$has_prev" -eq 0 ] && [ -f "$RULES_NFT" ]; then
        rm -f -- "$RULES_NFT" 2>/dev/null || true
    fi

    local cur_fw_hash=""
    cur_fw_hash="$(compute_module_hash fw 2>/dev/null || true)"
    # 进入确认窗口前先写入未确认标记，防止确认期间异常掉电/强杀导致定时任务静默重载坏规则
    _write_fw_unconfirmed "$cur_fw_hash" || true

    if [ "$rb_interrupted" -ne 0 ]; then
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            install -m 0644 "$prev_backup" "$RULES_NFT" || true
            _run_no_lock_fd nft -f "$RULES_NFT" >/dev/null 2>&1 || true
        elif [ "$table_existed_before" -eq 0 ]; then
            clear_firewall_table >/dev/null 2>&1 || true
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
        else
            log_err "缺少有效旧防火墙表快照，已保留当前 table inet ${NFT_TABLE} 不予 fail-open 清空"
        fi
        log_warn "收到中断/断线信号，已立即回滚防火墙规则！"
        _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"
        rm -rf -- "$rb_dir"
        return 1
    fi

    local rb_timeout="${SSH_ROLLBACK_TIMEOUT:-60}"
    if ! [[ "$rb_timeout" =~ ^[0-9]+$ ]] || [ "$rb_timeout" -lt 1 ]; then
        rb_timeout=60
    fi
    local bg_wait=$((rb_timeout + 3))
    if [ "$rb_timeout" -le 3 ]; then
        bg_wait=$((rb_timeout + 1))
    fi

    if ! cat > "$wd_script" <<'EOF'
#!/bin/bash
trap '' HUP INT TERM
spid=""
trap '[ -n "${spid:-}" ] && kill -KILL "$spid" 2>/dev/null || true; exit 0' USR1
bg_wait="$1"
rb_lock="$2"
has_prev="$3"
prev_backup="$4"
rules_nft="$5"
nft_table="$6"
rb_dir="$7"
unconfirmed_file="$8"
cur_fw_hash="$9"
wd_pid_file="${10}"
existed_before="${11:-0}"

( trap - HUP INT TERM; exec sleep "$bg_wait" ) </dev/null >/dev/null 2>&1 3>&- &
spid=$!
tmp_pid="$(mktemp "${wd_pid_file}.tmp.XXXXXX" 2>/dev/null)" || tmp_pid=""
if [ -n "$tmp_pid" ]; then
    printf '%s\n' "$$" > "$tmp_pid" 2>/dev/null && mv -f -- "$tmp_pid" "$wd_pid_file" 2>/dev/null || rm -f -- "$tmp_pid" 2>/dev/null || true
fi
printf '%s\n' "$$" >&3 2>/dev/null || true
exec 3>&-
wait "$spid" || true

if mkdir "$rb_lock" 2>/dev/null; then
    if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
        install -m 0644 "$prev_backup" "$rules_nft" >/dev/null 2>&1 || true
        nft -f "$rules_nft" >/dev/null 2>&1 || true
    elif [ "$existed_before" -eq 0 ]; then
        if command -v nft >/dev/null 2>&1; then
            tbls="$(nft list tables 2>/dev/null || true)"
            if [ -n "$tbls" ] && printf '%s\n' "$tbls" | grep -qxF -- "table inet ${nft_table}"; then
                nft delete table inet "$nft_table" >/dev/null 2>&1 || true
            fi
        fi
        rm -f -- "$rules_nft" >/dev/null 2>&1 || true
    fi
    if [ -n "$unconfirmed_file" ]; then
        tmp_u="$(mktemp "${unconfirmed_file}.tmp.XXXXXX" 2>/dev/null)" || tmp_u=""
        if [ -n "$tmp_u" ]; then
            if printf '%s\n' "$cur_fw_hash" > "$tmp_u" 2>/dev/null; then
                chmod 0600 "$tmp_u" 2>/dev/null || true
                mv -f -- "$tmp_u" "$unconfirmed_file" 2>/dev/null || rm -f -- "$tmp_u" 2>/dev/null || true
            else
                rm -f -- "$tmp_u" 2>/dev/null || true
            fi
        fi
    fi
    rm -rf -- "$rb_dir" >/dev/null 2>&1 || true
fi
EOF
    then
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            install -m 0644 "$prev_backup" "$RULES_NFT" || true
            _run_no_lock_fd nft -f "$RULES_NFT" >/dev/null 2>&1 || true
        elif [ "$table_existed_before" -eq 0 ]; then
            clear_firewall_table >/dev/null 2>&1 || true
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
        else
            log_err "缺少有效旧防火墙表快照，已保留当前 table inet ${NFT_TABLE} 不予 fail-open 清空"
        fi
        _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"
        rm -rf -- "$rb_dir"
        return 1
    fi
    chmod 0700 "$wd_script" 2>/dev/null || true

    # 使用 setsid 脱离当前会话（防 KillUserProcesses=yes），关闭动态锁 FD 并通过 fd 3 管道同步握手获取真实看门狗 PID
    local wd_pid=""
    IFS= read -r -t 2 wd_pid < <(
        trap - HUP INT TERM
        if [ -n "${_SETIP_LOCK_FD:-}" ]; then
            exec {_SETIP_LOCK_FD}>&- 2>/dev/null || true
        fi
        if command -v setsid >/dev/null 2>&1; then
            setsid bash "$wd_script" \
                "$bg_wait" "$rb_lock" "$has_prev" "$prev_backup" "$RULES_NFT" \
                "$NFT_TABLE" "$rb_dir" "$unconfirmed_file" "$cur_fw_hash" "$wd_pid_file" "$table_existed_before" \
                </dev/null 3>&1 >/dev/null 2>&1 &
        else
            bash "$wd_script" \
                "$bg_wait" "$rb_lock" "$has_prev" "$prev_backup" "$RULES_NFT" \
                "$NFT_TABLE" "$rb_dir" "$unconfirmed_file" "$cur_fw_hash" "$wd_pid_file" "$table_existed_before" \
                </dev/null 3>&1 >/dev/null 2>&1 &
        fi
    ) || true
    _trim_var wd_pid
    if ! [[ "$wd_pid" =~ ^[0-9]+$ ]] && [ -f "$wd_pid_file" ]; then
        IFS= read -r wd_pid < "$wd_pid_file" || true
        _trim_var wd_pid
    fi

    local confirmed=0
    local deadline=$((SECONDS + rb_timeout))
    local rem confirm="" read_rc=0

    if [ "$rb_interrupted" -eq 0 ]; then
        log_warn "已启动 ${rb_timeout} 秒自动回滚保护"
        printf '请新开 SSH 测试后输入 ok 并回车确认（超时或中断将自动回滚）: '
    fi

    while [ "$rb_interrupted" -eq 0 ]; do
        rem=$((deadline - SECONDS))
        if [ "$rem" -le 0 ]; then
            break
        fi
        confirm=""
        read_rc=0
        read -r -t "$rem" confirm || read_rc=$?
        if [ "$rb_interrupted" -ne 0 ]; then
            break
        fi
        if [ "$read_rc" -eq 0 ]; then
            _trim_var confirm
            if [[ "${confirm,,}" =~ ^(ok|y|yes)$ ]]; then
                confirmed=1
                break
            fi
            rem=$((deadline - SECONDS))
            if [ "$rem" -le 0 ]; then
                break
            fi
            printf '输入无效，请确认 SSH 正常后输入 ok 并回车（剩余 %s 秒）: ' "$rem" || true
        else
            break
        fi
    done

    _restore_rb_traps "$old_hup_trap" "$old_int_trap" "$old_term_trap"

    if [ ! -f "$wd_pid_file" ] || ! [[ "$wd_pid" =~ ^[0-9]+$ ]]; then
        if [ -f "$wd_pid_file" ]; then
            IFS= read -r wd_pid < "$wd_pid_file" || true
            _trim_var wd_pid
        fi
    fi

    if [ "$confirmed" -eq 1 ]; then
        if mkdir "$rb_lock" 2>/dev/null; then
            if [[ "$wd_pid" =~ ^[0-9]+$ ]]; then
                kill -USR1 "$wd_pid" 2>/dev/null || true
                _wait_pid_exit "$wd_pid"
            fi
            if ! install -m 0644 "$final_nft" "$RULES_NFT"; then
                log_err "写入离线防火墙规则文件失败: ${RULES_NFT}，正在回滚..."
                if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
                    _run_no_lock_fd nft -f "$prev_backup" >/dev/null 2>&1 || true
                elif [ "$table_existed_before" -eq 0 ]; then
                    clear_firewall_table >/dev/null 2>&1 || true
                    write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
                else
                    log_err "缺少有效旧防火墙表快照，已保留当前 table inet ${NFT_TABLE} 不予 fail-open 清空"
                fi
                rm -rf -- "$rb_dir" 2>/dev/null || true
                return 1
            fi
            rm -f -- "$unconfirmed_file" 2>/dev/null || true
            rm -rf -- "$rb_dir" 2>/dev/null || true
            log_ok "已确认 SSH 连通性正常，保留当前防火墙规则（表: table inet ${NFT_TABLE}）"
            return 0
        fi
        _wait_pid_exit "$wd_pid"
        if [ "$has_prev" -eq 0 ] && ! _nft_table_exists inet "$NFT_TABLE"; then
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
        fi
        [ -f "$unconfirmed_file" ] || _write_fw_unconfirmed "$cur_fw_hash" || true
        log_warn "确认超时，后台保护已自动回滚防火墙规则，请检查规则后重新应用！" || true
        return 1
    fi

    printf '\n' 2>/dev/null || true
    if mkdir "$rb_lock" 2>/dev/null; then
        if [[ "$wd_pid" =~ ^[0-9]+$ ]]; then
            kill -USR1 "$wd_pid" 2>/dev/null || true
            _wait_pid_exit "$wd_pid"
        fi
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            install -m 0644 "$prev_backup" "$RULES_NFT" || true
            _run_no_lock_fd nft -f "$RULES_NFT" || true
            if [ "$rb_interrupted" -ne 0 ]; then
                log_warn "收到中断/断线信号，已立即自动回滚至修改前的防火墙规则！" || true
            else
                log_warn "未确认 SSH 连通性，已自动回滚至修改前的防火墙规则！" || true
            fi
        elif [ "$table_existed_before" -eq 0 ]; then
            clear_firewall_table >/dev/null 2>&1 || true
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
            if [ "$rb_interrupted" -ne 0 ]; then
                log_warn "收到中断/断线信号，已立即自动清空 table inet ${NFT_TABLE} 防止锁死！" || true
            else
                log_warn "未确认 SSH 连通性，已自动清空 table inet ${NFT_TABLE} 防止锁死！" || true
            fi
        else
            log_err "缺少有效旧防火墙表快照，已保留当前 table inet ${NFT_TABLE} 不予 fail-open 清空"
        fi
        _write_fw_unconfirmed "$cur_fw_hash" || true
        log_warn "已写入未确认回滚标记（${unconfirmed_file}），geoip.conf 保持原样未改动；非交互定时更新将跳过重载防火墙表，可在主菜单按 r 还原上次确认配置。" || true
        rm -rf -- "$rb_dir" 2>/dev/null || true
    else
        _wait_pid_exit "$wd_pid"
        if [ "$has_prev" -eq 0 ] && ! _nft_table_exists inet "$NFT_TABLE"; then
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
        fi
        [ -f "$unconfirmed_file" ] || _write_fw_unconfirmed "$cur_fw_hash" || true
        log_warn "未确认 SSH 连通性，后台保护已自动回滚防火墙规则！" || true
    fi
    return 1
}

# ==================== 局部作用域生成器包装与 SSH 锁死预检 ====================

_fw_rules_need_generation() {
    local r="" _codes="" _target="" _state=""
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        if ! _parse_fw_rule "$r" _codes _target _state; then
            return 0
        fi
        [ "$_state" = "off" ] && continue
        if _is_fw_port_like_target "$_target"; then
            return 0
        fi
    done
    return 1
}

_run_fw_only_sync() {
    # shellcheck disable=SC2034
    local ENABLE_PF="no" ENABLE_NPM="no"
    sync_ip_lists "$@"
}

_run_fw_only_generator() {
    # shellcheck disable=SC2034
    local ENABLE_PF="no" ENABLE_NPM="no"
    run_python_generator "$@"
}

_run_pf_only_generator() {
    # shellcheck disable=SC2034
    local ENABLE_FW="no" ENABLE_NPM="no"
    run_python_generator "$@"
}

_run_npm_only_sync() {
    # shellcheck disable=SC2034
    local ENABLE_FW="no" ENABLE_PF="no" ENABLE_NPM="yes"
    sync_ip_lists "$@"
}

_run_npm_only_generator() {
    # shellcheck disable=SC2034
    local ENABLE_FW="no" ENABLE_PF="no" ENABLE_NPM="yes"
    run_python_generator "$@"
}

_handle_ssh_lockout_preflight() {
    local gen_fn="$1"
    local src_dir="$2"
    local gen_npm="$3"
    local out_nft="$4"
    local out_pf_nft="$5"
    local out_meta="$6"
    local out_pf_dns_state="$7"
    local out_meta_tsv="$8"

    if [ "$ENABLE_FW" = "yes" ] && [ "$META_FW_RULE_COUNT" -gt 0 ] && [ -n "$META_SSH_RISK" ] && [ "$META_SSH_RISK" != "none" ]; then
        log_warn "============================================================"
        log_warn "SSH 防锁死警告！当前 SSH 连接端口 ${META_SSH_SERVER_PORT} 在防火墙限制范围内！"
        if [ "$META_SSH_RISK" = "ipv6_drop" ]; then
            log_warn "您当前正通过 IPv6 (${META_SSH_CLIENT_IP}) 连接，而 IPV6_MODE=drop 将拦截新的 IPv6 SSH 登录连接！"
        else
            log_warn "您当前客户端 IPv4 (${META_SSH_CLIENT_IP}) 不在端口 ${META_SSH_SERVER_PORT} 的允许地区或 EXTRA_ALLOW 白名单中！"
        fi
        log_warn "============================================================"

        if [ "$SETIP_FORCE" = "1" ]; then
            log_warn "已启用 --force，跳过 SSH 防锁死拦截继续应用"
        elif [ -t 0 ]; then
            local choice=""
            if [ "$META_SSH_RISK" = "ipv4_blocked" ]; then
                printf '请选择处理方式:\n'
                printf '  1) 自动将当前 IP (%s) 加入 EXTRA_ALLOW 白名单并继续（推荐）\n' "$META_SSH_CLIENT_IP"
                printf '  2) 取消本次应用\n'
                printf '  3) 强制继续应用（可能导致当前 SSH 断线）\n'
                printf '请输入 [1/2/3] (默认 1): '
                read -r choice || true
                _trim_var choice
                choice="${choice:-1}"
            else
                printf '请选择处理方式:\n'
                printf '  2) 取消本次应用（推荐，请先修改 IPV6_MODE=ignore 或改用 IPv4 登录）\n'
                printf '  3) 强制继续应用（将拦截后续 IPv6 SSH 连接）\n'
                printf '请输入 [2/3] (默认 2): '
                read -r choice || true
                _trim_var choice
                choice="${choice:-2}"
            fi

            case "$choice" in
                1)
                    if [ "$META_SSH_RISK" = "ipv4_blocked" ]; then
                        if [ -n "$EXTRA_ALLOW" ]; then
                            EXTRA_ALLOW="${EXTRA_ALLOW} ${META_SSH_CLIENT_IP}"
                        else
                            EXTRA_ALLOW="$META_SSH_CLIENT_IP"
                        fi
                        save_config || return 1
                        log_ok "已将 ${META_SSH_CLIENT_IP} 加入 EXTRA_ALLOW，重新生成规则..."
                        "$gen_fn" "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 "$out_meta_tsv" || return 1
                        _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1
                    else
                        log_err "IPv6 地址无法加入 IPv4 白名单，已中止应用"
                        return 1
                    fi
                    ;;
                3)
                    log_warn "用户选择强制应用..."
                    ;;
                *)
                    log_info "已取消应用规则，避免 SSH 锁死"
                    return 1
                    ;;
            esac
        else
            log_err "非交互模式下检测到 SSH 锁死风险，已中止应用！（如确认无误可加 --force 参数）"
            return 1
        fi
    elif [ -t 0 ] && [ "$ENABLE_FW" = "yes" ] && [ "$META_FW_RULE_COUNT" -gt 0 ] \
        && { [ "$META_SSH_CLIENT_UNKNOWN" = "True" ] || [ "$META_SSH_CLIENT_UNKNOWN" = "true" ]; } \
        && { [ -z "$META_SSH_RISK" ] || [ "$META_SSH_RISK" = "none" ]; }; then
        log_warn "当前防火墙规则覆盖 SSH 端口，但未能检测到客户端 IP（可能被 sudo/su/tmux 清除），无法预检当前连接是否命中白名单！"
        log_warn "交互模式下已启用 ${SSH_ROLLBACK_TIMEOUT:-60} 秒自动回滚保护；请确认当前 IP 位于允许地区或 EXTRA_ALLOW 中。"
    fi
    return 0
}

# ==================== 三大解耦局部应用函数 + 全量应用 + 域名 DNS 刷新 ====================

FW_LAST_APPLY_SKIPPED_REASON=""
PF_LAST_APPLY_SKIPPED_REASON=""

_apply_fw_only_locked() {
    local cache_mode="${1:-prefer_cache}"
    FW_LAST_APPLY_SKIPPED_REASON=""
    load_config || return 1

    if [ "${_SETIP_RESUMING_PAUSE:-0}" != "1" ] && [ ! -t 0 ] && [ "${SETIP_FORCE:-0}" != "1" ] && _is_module_paused fw; then
        # shellcheck disable=SC2034
        FW_LAST_APPLY_SKIPPED_REASON="paused"
        log_err "防火墙当前处于暂停状态，未重载防火墙表（请先执行 setip resume fw 或加 --force）"
        return 1
    fi

    if _is_fw_blocked_by_unconfirmed; then
        # shellcheck disable=SC2034
        FW_LAST_APPLY_SKIPPED_REASON="unconfirmed"
        log_err "检测到当前防火墙配置上次未确认已回滚（${FW_UNCONFIRMED_FILE}），非交互模式下未重载防火墙表（请交互执行 setip apply 确认，或加 --force 强制应用；确认成功后标记会自动清除）"
        return 1
    fi

    local applied_ssh_hash=""
    if [ "$ENABLE_FW" != "yes" ] || ! _fw_rules_need_generation; then
        clear_firewall_table || return 1
        rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
        rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
        if [ "$ENABLE_FW" = "yes" ]; then
            log_info "当前无端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
        else
            log_info "防火墙开关已关闭，已清空 table inet ${NFT_TABLE}"
        fi
        sync_systemd || return 1
        sync_cron || return 1
        local fw_hash=""
        fw_hash="$(compute_module_hash fw)" || return 1
        write_applied_state_field "APPLIED_FW_HASH" "$fw_hash" "APPLIED_SSH_POLICY_HASH" "" || return 1
        save_fw_last_good || return 1
        invalidate_session_caches || true
        if [ -z "$(get_dirty_modules)" ]; then
            CONFIG_DIRTY=0
        fi
        return 0
    fi

    local work="" src_dir="" gen_npm="" out_nft="" out_pf_nft="" out_meta="" out_meta_tsv="" out_pf_dns_state=""
    _prepare_engine_workdir || return 1

    _run_fw_only_sync "$src_dir" "$cache_mode" || return 1
    _run_fw_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    _handle_ssh_lockout_preflight "_run_fw_only_generator" "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$out_meta_tsv" || return 1

    local fw_only_applied=0
    if [ "$META_FW_RULE_COUNT" -gt 0 ] && [ -s "$out_nft" ]; then
        local final_nft="${work}/final.nft"
        _wrap_nft_atomic_table inet "$NFT_TABLE" "$out_nft" "$final_nft" || return 1

        apply_nft_with_rollback "$final_nft" "$META_SSH_PORT_COVERED" "$META_SSH_POLICY_HASH" || return 1
        rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
        applied_ssh_hash="${META_SSH_POLICY_HASH:-}"
        fw_only_applied=1
    else
        clear_firewall_table || return 1
        rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
        rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
        log_info "当前无有效端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
    fi

    sync_systemd || return 1
    sync_cron || return 1
    local fw_hash="" fw_cache_fp=""
    fw_hash="$(compute_module_hash fw)" || return 1
    fw_cache_fp="$(compute_cache_fingerprint 2>/dev/null || true)"
    local -a fw_state_kv=("APPLIED_FW_HASH" "$fw_hash" "APPLIED_SSH_POLICY_HASH" "$applied_ssh_hash" "APPLIED_FW_CACHE_HASH" "$fw_cache_fp")
    if [ "$fw_only_applied" -eq 1 ] && [ -n "${PENDING_DATA_TS:-}" ]; then
        fw_state_kv+=("APPLIED_DATA_TS" "$PENDING_DATA_TS")
    fi
    write_applied_state_field "${fw_state_kv[@]}" || return 1
    PENDING_DATA_TS=""
    save_fw_last_good || return 1
    invalidate_session_caches || true
    if [ -z "$(get_dirty_modules)" ]; then
        CONFIG_DIRTY=0
    fi
    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

apply_fw_only() {
    _run_locked_op 1 0 _apply_fw_only_locked "$@"
}

_apply_pf_only_locked() {
    PF_LAST_APPLY_SKIPPED_REASON=""
    load_config || return 1

    if [ "${_SETIP_RESUMING_PAUSE:-0}" != "1" ] && [ ! -t 0 ] && [ "${SETIP_FORCE:-0}" != "1" ] && _is_module_paused pf; then
        # shellcheck disable=SC2034
        PF_LAST_APPLY_SKIPPED_REASON="paused"
        log_err "端口转发当前处于暂停状态，未重载转发表（请先执行 setip resume pf 或加 --force）"
        return 1
    fi

    if [ "$ENABLE_PF" != "yes" ] || [ "${#PF_RULES[@]}" -eq 0 ]; then
        clear_forward_table || return 1
        rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
        if [ "$ENABLE_PF" = "yes" ]; then
            log_info "当前无端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
        else
            log_info "端口转发开关已关闭，已清空 table ip ${PF_NFT_TABLE}"
        fi
        sync_systemd || return 1
        sync_cron || return 1
        local pf_hash=""
        pf_hash="$(compute_module_hash pf)" || return 1
        write_applied_state_field "APPLIED_PF_HASH" "$pf_hash" || return 1
        invalidate_session_caches || true
        if [ -z "$(get_dirty_modules)" ]; then
            CONFIG_DIRTY=0
        fi
        return 0
    fi

    local work="" src_dir="" gen_npm="" out_nft="" out_pf_nft="" out_meta="" out_meta_tsv="" out_pf_dns_state=""
    _prepare_engine_workdir || return 1

    # PF 局部应用：PF_ONLY=1，零 IP 下载、零 SSH 回滚
    _run_pf_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 1 "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    if [ "$META_PF_RULE_COUNT" -gt 0 ] && [ -s "$out_pf_nft" ]; then
        _apply_pf_nft_payload "$work" "$out_pf_nft" "$out_pf_dns_state" 1 || return 1
        rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
        _cleanup_stale_udp_conntrack "${META_PF_STALE_UDP:-}"
        log_ok "端口转发规则已原子替换并生效（表: table ip ${PF_NFT_TABLE}，共 ${META_PF_RULE_COUNT} 条）"
    else
        clear_forward_table || return 1
        rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
        log_info "当前无有效端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
        sync_systemd || return 1
    fi

    sync_cron || return 1
    local pf_hash=""
    pf_hash="$(compute_module_hash pf)" || return 1
    write_applied_state_field "APPLIED_PF_HASH" "$pf_hash" || return 1
    invalidate_session_caches || true
    if [ -z "$(get_dirty_modules)" ]; then
        CONFIG_DIRTY=0
    fi
    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

apply_pf_only() {
    _run_locked_op 1 0 _apply_pf_only_locked
}

_apply_npm_only_locked() {
    local cache_mode="${1:-prefer_cache}"
    load_config || return 1

    if [ "$ENABLE_NPM" != "yes" ]; then
        log_err "当前未开启 NPM 规则同步（ENABLE_NPM=${ENABLE_NPM}），无法应用 NPM 规则"
        return 1
    fi

    local work="" src_dir="" gen_npm="" out_nft="" out_pf_nft="" out_meta="" out_meta_tsv="" out_pf_dns_state=""
    _prepare_engine_workdir || return 1

    _run_npm_only_sync "$src_dir" "$cache_mode" || return 1
    _run_npm_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 "$out_meta_tsv" || return 1
    deploy_npm_confs "$gen_npm" "${work}/npm_bak" || return 1

    local npm_hash="" npm_cache_fp=""
    if [ "${NPM_LAST_DEPLOY_RELOADED:-1}" -eq 1 ]; then
        npm_hash="$(compute_module_hash npm)" || return 1
        npm_cache_fp="$(compute_cache_fingerprint 2>/dev/null || true)"
        local -a npm_state_kv=("APPLIED_NPM_HASH" "$npm_hash" "APPLIED_NPM_CACHE_HASH" "$npm_cache_fp")
        [ -n "${PENDING_DATA_TS:-}" ] && npm_state_kv+=("APPLIED_DATA_TS" "$PENDING_DATA_TS")
        write_applied_state_field "${npm_state_kv[@]}" || return 1
        PENDING_DATA_TS=""
    else
        write_applied_state_field "APPLIED_NPM_HASH" "" "APPLIED_NPM_CACHE_HASH" "" || return 1
    fi
    invalidate_session_caches || true
    if [ -z "$(get_dirty_modules)" ]; then
        CONFIG_DIRTY=0
    fi
    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

apply_npm_only() {
    _run_locked_op 1 0 _apply_npm_only_locked "$@"
}

_apply_all_locked_impl() {
    local cache_mode="${1:-force_refresh}"
    load_config || return 1

    local fw_skip_paused=0 pf_skip_paused=0
    if [ ! -t 0 ] && [ "${SETIP_FORCE:-0}" != "1" ]; then
        if _is_module_paused fw; then
            fw_skip_paused=1
            log_info "防火墙当前处于暂停状态，非交互模式下已跳过重载防火墙表；其余模块将照常更新"
        fi
        if _is_module_paused pf; then
            pf_skip_paused=1
            log_info "端口转发当前处于暂停状态，非交互模式下已跳过重载转发表；其余模块将照常更新"
        fi
    fi

    local fw_skip_unconfirmed=0
    if [ "$fw_skip_paused" -eq 0 ] && _is_fw_blocked_by_unconfirmed; then
        fw_skip_unconfirmed=1
        log_warn "检测到当前防火墙配置上次未确认已回滚（${FW_UNCONFIRMED_FILE}），非交互模式下已跳过重载防火墙表；端口转发、NPM 与 IP 缓存将照常更新（如需强制应用请加 --force）"
    fi

    # 若防火墙、NPM 与端口转发均关闭，无需下载，直接清空未暂停的表并同步 systemd/cron
    if [ "$ENABLE_FW" != "yes" ] && [ "$ENABLE_NPM" != "yes" ] && [ "$ENABLE_PF" != "yes" ]; then
        local fw_h="" pf_h="" npm_h=""
        local -a state_updates=()
        if [ "$fw_skip_paused" -eq 0 ] && [ "$fw_skip_unconfirmed" -eq 0 ]; then
            clear_firewall_table || return 1
            rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
            rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
            fw_h="$(compute_module_hash fw)" || return 1
            state_updates+=("APPLIED_FW_HASH" "$fw_h" "APPLIED_SSH_POLICY_HASH" "")
            save_fw_last_good || return 1
        fi
        if [ "$pf_skip_paused" -eq 0 ]; then
            clear_forward_table || return 1
            rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
            pf_h="$(compute_module_hash pf)" || return 1
            state_updates+=("APPLIED_PF_HASH" "$pf_h")
        fi
        npm_h="$(compute_module_hash npm)" || return 1
        state_updates+=("APPLIED_NPM_HASH" "$npm_h")

        sync_systemd || return 1
        sync_cron || return 1
        write_applied_state_field "${state_updates[@]}" || return 1
        invalidate_session_caches || true
        if [ -z "$(get_dirty_modules)" ]; then
            CONFIG_DIRTY=0
        fi
        log_ok "防火墙、端口转发与 NPM 均已关闭，已清空所有规则"
        return 0
    fi

    local work="" src_dir="" gen_npm="" out_nft="" out_pf_nft="" out_meta="" out_meta_tsv="" out_pf_dns_state=""
    _prepare_engine_workdir || return 1

    local has_fw_rules=0
    if _fw_rules_need_generation; then
        has_fw_rules=1
    fi

    local need_ip_lists=0
    if [ "$ENABLE_NPM" = "yes" ]; then
        need_ip_lists=1
    elif [ "$ENABLE_FW" = "yes" ] && [ "$has_fw_rules" -eq 1 ]; then
        need_ip_lists=1
    fi

    local pf_only=0
    if [ "$need_ip_lists" -eq 1 ]; then
        sync_ip_lists "$src_dir" "$cache_mode" || return 1
    else
        pf_only=1
    fi

    # 即使 pf_only=1 也开启 VALIDATE_RULES_SYNTAX=1，防止跳过损坏的 RULES/EXTRA_ALLOW
    VALIDATE_RULES_SYNTAX="1" \
    run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$pf_only" "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    # SSH 防锁死检查（当因未确认回滚或暂停跳过重载 FW 时不阻断 PF/NPM 更新）
    if [ "$fw_skip_paused" -eq 0 ] && [ "$fw_skip_unconfirmed" -eq 0 ]; then
        _handle_ssh_lockout_preflight "run_python_generator" "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$out_meta_tsv" || return 1
    fi

    # 1) 应用或清空 GeoIP 防火墙表 (table inet setip_geoip)
    local applied_ssh_hash="" fw_applied_lists=0
    if [ "$fw_skip_paused" -eq 0 ] && [ "$fw_skip_unconfirmed" -eq 0 ]; then
        if [ "$ENABLE_FW" = "yes" ] && [ "$META_FW_RULE_COUNT" -gt 0 ] && [ -s "$out_nft" ]; then
            local final_nft="${work}/final.nft"
            _wrap_nft_atomic_table inet "$NFT_TABLE" "$out_nft" "$final_nft" || return 1

            apply_nft_with_rollback "$final_nft" "$META_SSH_PORT_COVERED" "$META_SSH_POLICY_HASH" || return 1
            rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
            applied_ssh_hash="${META_SSH_POLICY_HASH:-}"
            fw_applied_lists=1
        else
            clear_firewall_table || return 1
            rm -f -- "${PAUSE_FW_FILE:-${SETIP_DIR}/.pause_fw}" 2>/dev/null || true
            rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
            if [ "$ENABLE_FW" = "yes" ]; then
                log_info "当前无端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
            else
                log_info "防火墙开关已关闭，已清空 table inet ${NFT_TABLE}"
            fi
        fi

        local fw_hash="" fw_cache_fp=""
        fw_hash="$(compute_module_hash fw)" || return 1
        fw_cache_fp="$(compute_cache_fingerprint 2>/dev/null || true)"
        local -a fw_state_kv=("APPLIED_FW_HASH" "$fw_hash" "APPLIED_SSH_POLICY_HASH" "$applied_ssh_hash" "APPLIED_FW_CACHE_HASH" "$fw_cache_fp")
        if [ "$fw_applied_lists" -eq 1 ] && [ -n "${PENDING_DATA_TS:-}" ]; then
            fw_state_kv+=("APPLIED_DATA_TS" "$PENDING_DATA_TS")
        fi
        write_applied_state_field "${fw_state_kv[@]}" || return 1
        [ "$fw_applied_lists" -eq 1 ] && PENDING_DATA_TS=""
        save_fw_last_good || return 1
    fi

    # 2) 应用或清空端口转发表 (table ip setip_forward)
    local pf_failed=0
    if [ "$pf_skip_paused" -eq 0 ]; then
        if [ "$ENABLE_PF" = "yes" ] && [ "$META_PF_RULE_COUNT" -gt 0 ] && [ -s "$out_pf_nft" ]; then
            if _apply_pf_nft_payload "$work" "$out_pf_nft" "$out_pf_dns_state" 0; then
                rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
                _cleanup_stale_udp_conntrack "${META_PF_STALE_UDP:-}"
                log_ok "端口转发规则已原子替换并生效（表: table ip ${PF_NFT_TABLE}，共 ${META_PF_RULE_COUNT} 条）"
            else
                pf_failed=1
            fi
        else
            if clear_forward_table; then
                rm -f -- "${PAUSE_PF_FILE:-${SETIP_DIR}/.pause_pf}" 2>/dev/null || true
                if [ "$ENABLE_PF" = "yes" ]; then
                    log_info "当前无端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
                else
                    log_info "端口转发开关已关闭，已清空 table ip ${PF_NFT_TABLE}"
                fi
            else
                pf_failed=1
            fi
        fi
    fi

    # 统一同步 systemd（当 FW 与 PF 均无效时同步清理闲置 unit）
    local sys_failed=0
    sync_systemd || sys_failed=1

    if [ "$pf_skip_paused" -eq 0 ] && [ "$pf_failed" -eq 0 ]; then
        local pf_hash=""
        pf_hash="$(compute_module_hash pf)" || pf_failed=1
        if [ "$pf_failed" -eq 0 ]; then
            write_applied_state_field "APPLIED_PF_HASH" "$pf_hash" || pf_failed=1
        fi
    fi

    # 3) 规则生效后即时检查旧版残留（仅剩被引用旧 .conf 时仅打 WARN，不再反复弹窗打断）
    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        local has_actionable_legacy=0
        local -A legacy_ref_map=()
        _collect_ref_map_into legacy_ref_map presence || true

        local legacy_line="" legacy_path="" legacy_base=""
        while IFS= read -r legacy_line || [ -n "$legacy_line" ]; do
            [ -z "$legacy_line" ] && continue
            case "$legacy_line" in
                "旧版 NPM 规则文件: "*)
                    legacy_path="${legacy_line#旧版 NPM 规则文件: }"
                    legacy_base="$(basename "$legacy_path")"
                    if [[ "$legacy_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] && [ -z "${legacy_ref_map[$legacy_base]:-}" ]; then
                        if [ "${PROXY_HOST_DIR_FOUND:-1}" -ne 0 ] || [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
                            has_actionable_legacy=1
                        fi
                    fi
                    ;;
                *)
                    has_actionable_legacy=1
                    ;;
            esac
        done <<< "$legacy_out"

        if [ "$has_actionable_legacy" -eq 0 ]; then
            log_warn "检测到仍被 NPM 站点引用（或无法核验引用）的旧版规则文件，已跳过交互提示（请先在 NPM 面板修改为简码文件名）:"
            printf '%s\n' "$legacy_out" | sed 's/^/  - /' >&2
        else
            log_warn "检测到旧版 GeoIP 残留规则，可能与当前 setip 规则产生冲突:"
            printf '%s\n' "$legacy_out" | sed 's/^/  - /' >&2
            if [ -t 0 ]; then
                if prompt_confirm "检测到旧版残留规则，是否立即清理以避免新旧规则冲突？ [Y/n]: " y; then
                    cleanup_legacy || true
                    invalidate_session_caches || true
                else
                    log_info "已跳过清理（可随时运行 setip cleanup-legacy 清理）"
                fi
            else
                log_warn "非交互模式已跳过自动清理，建议运行 'setip cleanup-legacy' 清理旧版残留"
            fi
        fi
    fi

    # 4) 同步 NPM 规则
    local npm_failed=0
    if [ "$ENABLE_NPM" = "yes" ]; then
        if ! deploy_npm_confs "$gen_npm" "${work}/npm_bak"; then
            npm_failed=1
        fi
    elif [ -d "$NPM_OUT_DIR" ]; then
        local -a preserved_confs=()
        local ng_was_set=0 pf_conf=""
        shopt -q nullglob && ng_was_set=1
        shopt -s nullglob
        for pf_conf in "${NPM_OUT_DIR%/}"/*.conf; do
            [ -f "$pf_conf" ] && preserved_confs+=("$pf_conf")
        done
        if [ "$ng_was_set" -eq 0 ]; then
            shopt -u nullglob
        fi
        if [ "${#preserved_confs[@]}" -gt 0 ]; then
            log_info "NPM 同步当前已关闭，已保留 ${NPM_OUT_DIR} 下原有 ${#preserved_confs[@]} 个 .conf 文件（不再自动更新）"
        fi
    fi

    if [ "$npm_failed" -eq 0 ]; then
        local npm_hash="" npm_cache_fp=""
        if [ "$ENABLE_NPM" != "yes" ] || [ "${NPM_LAST_DEPLOY_RELOADED:-1}" -eq 1 ]; then
            npm_hash="$(compute_module_hash npm)" || npm_failed=1
            npm_cache_fp="$(compute_cache_fingerprint 2>/dev/null || true)"
            if [ "$npm_failed" -eq 0 ]; then
                local -a npm_all_kv=("APPLIED_NPM_HASH" "$npm_hash" "APPLIED_NPM_CACHE_HASH" "$npm_cache_fp")
                # 仅当 NPM 实际开启并成功重载时才推进 APPLIED_DATA_TS；避免 FW 被跳过且 NPM 关闭时错误推进基线
                if [ "$ENABLE_NPM" = "yes" ] && [ "${NPM_LAST_DEPLOY_RELOADED:-0}" -eq 1 ] && [ -n "${PENDING_DATA_TS:-}" ]; then
                    npm_all_kv+=("APPLIED_DATA_TS" "$PENDING_DATA_TS")
                fi
                write_applied_state_field "${npm_all_kv[@]}" || npm_failed=1
                if [ "$npm_failed" -eq 0 ] && [ "$ENABLE_NPM" = "yes" ] && [ "${NPM_LAST_DEPLOY_RELOADED:-0}" -eq 1 ]; then
                    PENDING_DATA_TS=""
                fi
            fi
        else
            write_applied_state_field "APPLIED_NPM_HASH" "" "APPLIED_NPM_CACHE_HASH" "" || npm_failed=1
        fi
    fi

    local cron_failed=0
    sync_cron || cron_failed=1
    invalidate_session_caches || true
    rm -rf -- "$work" 2>/dev/null || true

    if [ "$pf_failed" -ne 0 ] || [ "$npm_failed" -ne 0 ] || [ "$sys_failed" -ne 0 ] || [ "$cron_failed" -ne 0 ]; then
        return 1
    fi
    if [ "$fw_skip_paused" -eq 0 ] && [ "$pf_skip_paused" -eq 0 ] && [ "$fw_skip_unconfirmed" -eq 0 ]; then
        # shellcheck disable=SC2034
        CONFIG_DIRTY=0
    fi
    log_ok "全部配置已同步完成！"
    return 0
}

_apply_all_locked() {
    PENDING_DATA_TS=""
    local rc=0
    _apply_all_locked_impl "$@" || rc=$?
    PENDING_DATA_TS=""
    _truncate_log_file "${LOG_FILE:-}" 500
    return "$rc"
}

apply_all() {
    local rc=0
    _run_locked_op 1 0 _apply_all_locked "$@" || rc=$?
    _truncate_log_file "${LOG_FILE:-}" 500
    return "$rc"
}

_cleanup_stale_udp_conntrack() {
    local stale_spec="${1:-}"
    [ -n "$stale_spec" ] || return 0
    command -v conntrack >/dev/null 2>&1 || return 0

    local -a items=()
    read -ra items <<< "$stale_spec" || true
    local item="" u_port="" u_old_ip="" p_start=0 p_end=0 p=0
    for item in ${items[@]+"${items[@]}"}; do
        [ -n "$item" ] || continue
        IFS='|' read -r u_port u_old_ip <<< "$item"
        is_ipv4_addr "$u_old_ip" || continue
        if [[ "$u_port" =~ ^[1-9][0-9]*$ ]]; then
            _run_no_lock_fd conntrack -D -p udp --orig-port-dst "$u_port" -r "$u_old_ip" >/dev/null 2>&1 || true
        elif [[ "$u_port" =~ ^([1-9][0-9]*)-([1-9][0-9]*)$ ]]; then
            p_start="${BASH_REMATCH[1]}"
            p_end="${BASH_REMATCH[2]}"
            if [ "$((p_end - p_start))" -le 64 ]; then
                for ((p = p_start; p <= p_end; p++)); do
                    _run_no_lock_fd conntrack -D -p udp --orig-port-dst "$p" -r "$u_old_ip" >/dev/null 2>&1 || true
                done
            else
                _run_no_lock_fd conntrack -D -p udp -r "$u_old_ip" >/dev/null 2>&1 || true
            fi
        fi
    done
    return 0
}

_refresh_pf_dns_locked_impl() {
    load_config || return 1

    if [ "${SETIP_FORCE:-0}" != "1" ] && _is_module_paused pf; then
        log_info "端口转发当前处于暂停状态，已跳过域名解析刷新"
        return 0
    fi

    if [ "$ENABLE_PF" != "yes" ] || ! _has_pf_rules; then
        if [ -t 1 ]; then
            log_info "当前未启用端口转发或无有效端口转发规则，无需刷新域名解析"
        fi
        return 0
    fi

    local work="" src_dir="" gen_npm="" out_nft="" out_pf_nft="" out_meta="" out_meta_tsv="" out_pf_dns_state=""
    _prepare_engine_workdir || return 1

    _run_pf_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 1 "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    if [ "$META_PF_RULE_COUNT" -eq 0 ] || [ ! -s "$out_pf_nft" ]; then
        if [ -t 1 ]; then
            log_info "当前无有效的端口转发规则"
        fi
        rm -rf -- "$work" 2>/dev/null || true
        return 0
    fi

    local table_loaded=0
    if _nft_table_exists ip "$PF_NFT_TABLE"; then
        table_loaded=1
    fi

    local dns_changed=0
    if [ "$META_PF_DNS_CHANGED" = "True" ] || [ "$META_PF_DNS_CHANGED" = "true" ]; then
        dns_changed=1
    fi

    if [ "$dns_changed" -eq 1 ] || [ "$table_loaded" -eq 0 ]; then
        _apply_pf_nft_payload "$work" "$out_pf_nft" "$out_pf_dns_state" 1 || return 1

        if [ "$dns_changed" -eq 1 ] && [ -n "${META_PF_STALE_UDP:-}" ]; then
            _cleanup_stale_udp_conntrack "$META_PF_STALE_UDP"
        fi

        local pf_hash=""
        if pf_hash="$(compute_module_hash pf 2>/dev/null)" && [ -n "$pf_hash" ]; then
            write_applied_state_field "APPLIED_PF_HASH" "$pf_hash" || true
        fi
        invalidate_session_caches || true

        if [ "$dns_changed" -eq 1 ]; then
            if [ -n "${META_PF_DNS_DIFF:-}" ]; then
                log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发目标域名解析变更 (${META_PF_DNS_DIFF})，已刷新 table ip ${PF_NFT_TABLE}"
            else
                log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发目标域名解析变更，已刷新 table ip ${PF_NFT_TABLE}"
            fi
        else
            log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发表未加载，已自动重建并恢复 table ip ${PF_NFT_TABLE}"
        fi
    else
        # 无论 DNS 是否变化均执行 ip_forward 与宿主机防火墙放行规则自愈
        if [ "$SETIP_SKIP_SYSCTL" != "1" ] && [ -r /proc/sys/net/ipv4/ip_forward ]; then
            local cur_fwd=""
            IFS= read -r cur_fwd < /proc/sys/net/ipv4/ip_forward || true
            _trim_var cur_fwd
            if [ "$cur_fwd" != "1" ]; then
                sync_forward_sysctl 1 || true
            fi
        fi
        sync_pf_forward_compat 1 || true
        if [ -t 1 ]; then
            if [ "$META_PF_DOMAIN_COUNT" -eq 0 ]; then
                log_info "当前端口转发规则均为固定 IPv4 目标，无域名需要刷新"
            else
                log_info "端口转发目标域名解析未发生变化（共 ${META_PF_DOMAIN_COUNT} 个域名，table ip ${PF_NFT_TABLE} 已就绪）"
            fi
        fi
    fi

    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

_refresh_pf_dns_locked() {
    local rc=0
    _refresh_pf_dns_locked_impl "$@" || rc=$?
    _truncate_log_file "${PF_LOG_FILE:-}" 500
    _truncate_log_file "${LOG_FILE:-}" 500
    return "$rc"
}

refresh_pf_dns() {
    local rc=0
    _run_locked_op 0 1 _refresh_pf_dns_locked || rc=$?
    _truncate_log_file "${PF_LOG_FILE:-}" 500
    _truncate_log_file "${LOG_FILE:-}" 500
    return "$rc"
}

# ==================== NPM 自动检测与部署 ====================
_reset_detected_npm() {
    DETECTED_NPM_FOUND="no"
    DETECTED_NPM_RUNTIME="none"
    DETECTED_NPM_CONTAINER=""
    # shellcheck disable=SC2034
    DETECTED_NPM_DATA_DIR=""
    DETECTED_NPM_OUT_DIR=""
    DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
    DETECTED_NPM_STATUS=""
    # shellcheck disable=SC2034
    DETECTED_NPM_MOUNT_TYPE=""
}

detect_npm() {
    _reset_detected_npm

    local rt cname cimage cstatus ps_out
    local lower_img lower_name
    local mount_fmt=$'{{range .Mounts}}{{.Destination}}|{{.Source}}|{{.Type}}\n{{end}}'
    local fb_score=0 fb_rt="" fb_name="" fb_status="" fb_data_dir="" fb_out_dir="" fb_include_prefix="/data/geoip" fb_mount_type=""

    for rt in docker podman; do
        if ! command -v "$rt" >/dev/null 2>&1; then
            continue
        fi
        ps_out="$(_run_no_lock_fd "$rt" ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null || true)"
        [ -z "$ps_out" ] && continue

        local best_score=0 best_name="" best_status="" best_data_dir="" best_out_dir="" best_include_prefix="/data/geoip" best_mount_type="" best_has_mount=0
        local -a matched_candidates=()

        while IFS='|' read -r cname cimage cstatus; do
            [ -z "$cname" ] && continue
            lower_img="${cimage,,}"
            lower_name="${cname,,}"

            # 明确排除伴生数据库/缓存容器（如 npm-db / mariadb / mysql / postgres / redis）
            case "$lower_img" in
                *mariadb*|*mysql*|*postgres*|*redis*|*memcached*)
                    continue
                    ;;
            esac
            case "$lower_name" in
                *[-_]db|[-_]db[-_]*|*[-_]db[-_]*|*[-_]redis*|*[-_]mysql*|*[-_]mariadb*|*[-_]postgres*)
                    if [[ "$lower_img" != *nginx-proxy-manager* ]] && [[ "$lower_img" != *npmplus* ]]; then
                        continue
                    fi
                    ;;
            esac

            local img_match=0 name_match=0 or_img_match=0 or_name_match=0
            if [[ "$lower_img" == *nginx-proxy-manager* ]] || [[ "$lower_img" == *npmplus* ]]; then
                img_match=1
            elif [[ "$lower_img" == *1panel/openresty* ]] || [[ "$lower_img" == *1panel-openresty* ]]; then
                or_img_match=1
            fi
            if [[ "$lower_name" == "npm" ]] \
                || [[ "$lower_name" == *nginx-proxy-manager* ]] \
                || [[ "$lower_name" == *nginxproxymanager* ]] \
                || [[ "$lower_name" == *npmplus* ]] \
                || [[ "$lower_name" == npm[-_]* ]] \
                || [[ "$lower_name" == *[-_]npm ]] \
                || [[ "$lower_name" == *[-_]npm[-_]* ]]; then
                name_match=1
            elif [[ "$lower_name" == *1panel-openresty* ]] || [[ "$lower_name" == *1panel_openresty* ]]; then
                or_name_match=1
            fi
            if [ "$img_match" -eq 0 ] && [ "$name_match" -eq 0 ] && [ "$or_img_match" -eq 0 ] && [ "$or_name_match" -eq 0 ]; then
                continue
            fi

            local score=0 c_state="stopped"
            [ "$img_match" -eq 1 ] && score=$((score + 200))
            [ "$name_match" -eq 1 ] && score=$((score + 100))
            [ "$or_img_match" -eq 1 ] && score=$((score + 20))
            [ "$or_name_match" -eq 1 ] && score=$((score + 10))
            if [[ "${cstatus,,}" == up* ]]; then
                c_state="running"
                score=$((score + 10))
            fi

            local mounts_out m_line m_dest m_src m_type
            local geoip_src="" geoip_dest="" geoip_type=""
            local data_src="" data_type=""
            local conf_src="" conf_dest="" conf_type=""
            mounts_out="$(_run_no_lock_fd "$rt" inspect --format "$mount_fmt" "$cname" 2>/dev/null || true)"
            while IFS= read -r m_line; do
                [ -z "$m_line" ] && continue
                if [[ "$m_line" == *"|"* ]]; then
                    IFS='|' read -r m_dest m_src m_type <<< "$m_line"
                    m_dest="$(strip_trailing_slash "$m_dest")"
                    m_src="$(strip_trailing_slash "$m_src")"
                    [ -z "$m_src" ] && continue
                    case "$m_dest" in
                        /data/geoip|/etc/nginx/geoip|/usr/local/openresty/nginx/conf/geoip|*/geoip)
                            if [ -z "$geoip_src" ] || [ "$m_dest" = "/data/geoip" ] || [ "$m_dest" = "/usr/local/openresty/nginx/conf/geoip" ]; then
                                geoip_src="$m_src"
                                geoip_dest="$m_dest"
                                geoip_type="${m_type:-bind}"
                            fi
                            ;;
                        /data)
                            data_src="$m_src"
                            data_type="${m_type:-bind}"
                            ;;
                        /usr/local/openresty/nginx/conf|/etc/nginx)
                            if [ -z "$conf_src" ] || [ "$m_dest" = "/usr/local/openresty/nginx/conf" ]; then
                                conf_src="$m_src"
                                conf_dest="$m_dest"
                                conf_type="${m_type:-bind}"
                            fi
                            ;;
                    esac
                elif [ -z "$data_src" ] && [[ "$m_line" == /* ]]; then
                    # 兼容仅返回单个宿主机 /data 路径的精简 inspect 输出
                    data_src="$(strip_trailing_slash "$m_line")"
                    data_type="bind"
                fi
            done <<< "$mounts_out"

            local cand_data="" cand_out="" cand_prefix="/data/geoip" cand_mtype="" cand_has_mount=0
            if [ -n "$geoip_src" ]; then
                cand_out="$geoip_src"
                cand_prefix="${geoip_dest:-/data/geoip}"
                cand_data="${data_src:-${conf_src:-$(dirname "$geoip_src")}}"
                cand_mtype="$geoip_type"
                if [ -d "$geoip_src" ] || [ -d "$(dirname "$geoip_src")" ]; then
                    cand_has_mount=1
                    score=$((score + 540))
                fi
            elif [ -n "$data_src" ]; then
                cand_data="$data_src"
                cand_out="${data_src}/geoip"
                cand_prefix="/data/geoip"
                cand_mtype="$data_type"
                if [ -d "$data_src" ]; then
                    cand_has_mount=1
                    score=$((score + 530))
                fi
            elif [ -n "$conf_src" ]; then
                cand_data="$conf_src"
                cand_out="${conf_src}/geoip"
                cand_prefix="${conf_dest}/geoip"
                cand_mtype="$conf_type"
                if [ -d "$conf_src" ]; then
                    cand_has_mount=1
                    score=$((score + 530))
                fi
            elif [ "$or_img_match" -eq 1 ] || [ "$or_name_match" -eq 1 ]; then
                cand_prefix="/usr/local/openresty/nginx/conf/geoip"
            fi

            if [ "$c_state" = "running" ] && [ "$cand_has_mount" -eq 1 ]; then
                score=$((score + 1000))
            fi

            matched_candidates+=("${cname}(${cimage}, ${c_state})")
            if [ "$score" -gt "$best_score" ]; then
                best_score="$score"
                best_name="$cname"
                best_status="$c_state"
                best_data_dir="$cand_data"
                best_out_dir="$cand_out"
                best_include_prefix="$cand_prefix"
                best_mount_type="$cand_mtype"
                best_has_mount="$cand_has_mount"
            fi
        done <<< "$ps_out"

        if [ -n "$best_name" ]; then
            if [ "${#matched_candidates[@]}" -gt 1 ]; then
                log_warn "检测到多个反代容器 (${matched_candidates[*]})，优先选择: ${best_name}"
            fi
            if [ "$best_has_mount" -eq 1 ]; then
                if [ "$best_status" = "running" ]; then
                    DETECTED_NPM_FOUND="yes"
                    DETECTED_NPM_RUNTIME="$rt"
                    DETECTED_NPM_CONTAINER="$best_name"
                    # shellcheck disable=SC2034
                    DETECTED_NPM_DATA_DIR="$best_data_dir"
                    DETECTED_NPM_OUT_DIR="$best_out_dir"
                    DETECTED_NPM_INCLUDE_PREFIX="${best_include_prefix:-/data/geoip}"
                    DETECTED_NPM_STATUS="$best_status"
                    # shellcheck disable=SC2034
                    DETECTED_NPM_MOUNT_TYPE="$best_mount_type"
                    return 0
                elif [ "$best_score" -gt "$fb_score" ]; then
                    fb_score="$best_score"
                    fb_rt="$rt"
                    fb_name="$best_name"
                    fb_status="$best_status"
                    fb_data_dir="$best_data_dir"
                    fb_out_dir="$best_out_dir"
                    fb_include_prefix="${best_include_prefix:-/data/geoip}"
                    fb_mount_type="$best_mount_type"
                fi
            else
                _reset_detected_npm
                if [ -n "$best_data_dir" ] || [ -n "$best_out_dir" ]; then
                    log_warn "${rt} 容器 '${best_name}' (${best_status}) 挂载路径 '${best_data_dir:-$best_out_dir}' 不可访问，跳过并继续探测"
                else
                    log_warn "${rt} 容器 '${best_name}' (${best_status}) 未挂载 geoip 目录，跳过并继续探测"
                fi
            fi
        fi
    done

    if [ "$fb_score" -gt 0 ]; then
        DETECTED_NPM_FOUND="yes"
        DETECTED_NPM_RUNTIME="$fb_rt"
        DETECTED_NPM_CONTAINER="$fb_name"
        # shellcheck disable=SC2034
        DETECTED_NPM_DATA_DIR="$fb_data_dir"
        DETECTED_NPM_OUT_DIR="$fb_out_dir"
        DETECTED_NPM_INCLUDE_PREFIX="${fb_include_prefix:-/data/geoip}"
        DETECTED_NPM_STATUS="$fb_status"
        # shellcheck disable=SC2034
        DETECTED_NPM_MOUNT_TYPE="$fb_mount_type"
        return 0
    fi

    # 原生目录回退检测
    local native_dirs_str="${SETIP_NATIVE_NPM_DIRS:-/opt/npm/data:/etc/nginx/geoip:/etc/nginx:/opt/1panel/apps/openresty/openresty/conf:/usr/local/openresty/nginx/conf:/www/server/nginx/conf}"
    local -a native_dirs=()
    local ndir clean_ndir
    IFS=':' read -ra native_dirs <<< "$native_dirs_str"
    for ndir in ${native_dirs[@]+"${native_dirs[@]}"}; do
        [ -z "$ndir" ] && continue
        clean_ndir="$(strip_trailing_slash "$ndir")"
        if [ -d "$clean_ndir" ]; then
            DETECTED_NPM_FOUND="yes"
            DETECTED_NPM_RUNTIME="native"
            DETECTED_NPM_CONTAINER=""
            DETECTED_NPM_STATUS="native"
            # shellcheck disable=SC2034
            DETECTED_NPM_MOUNT_TYPE="local"
            if [[ "$clean_ndir" == */geoip ]]; then
                # shellcheck disable=SC2034
                DETECTED_NPM_DATA_DIR="$(dirname "$clean_ndir")"
                DETECTED_NPM_OUT_DIR="$clean_ndir"
                DETECTED_NPM_INCLUDE_PREFIX="$clean_ndir"
            else
                # shellcheck disable=SC2034
                DETECTED_NPM_DATA_DIR="$clean_ndir"
                DETECTED_NPM_OUT_DIR="${clean_ndir}/geoip"
                DETECTED_NPM_INCLUDE_PREFIX="${clean_ndir}/geoip"
            fi
            return 0
        fi
    done

    return 0
}

print_npm_detection() {
    detect_npm
    if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
        local container_disp="-"
        if [ -n "$DETECTED_NPM_CONTAINER" ]; then
            container_disp="${DETECTED_NPM_CONTAINER} (${DETECTED_NPM_STATUS:-unknown})"
        fi
        log_ok "环境: ${DETECTED_NPM_RUNTIME}"
        printf '容器: %s\n' "$container_disp"
        printf '规则目录: %s\n' "$DETECTED_NPM_OUT_DIR"
        printf '映射前缀: %s\n' "$DETECTED_NPM_INCLUDE_PREFIX"
    else
        log_warn "未检测到 NPM / Nginx 环境"
    fi
}

# 判断目标 .conf 文件是否为 setip 管理的 GeoIP/Real-IP 规则文件（防误删/误覆盖用户自建站点 .conf）
_is_managed_geoip_conf() {
    local f="${1:-}"
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then
        return 1
    fi
    local first_line=""
    IFS= read -r first_line < "$f" || [ -n "$first_line" ] || true
    first_line="${first_line%$'\r'}"
    first_line="${first_line#$'\xef\xbb\xbf'}"
    if [[ "$first_line" == "# GeoIP:"* ]]; then
        return 0
    fi
    local base=""
    base="$(basename "$f")"
    if [ "$base" = "cloudflare-realip.conf" ]; then
        awk '
            BEGIN { has_realip = 0; bad = 0 }
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^[ \t]+/, "", line)
                if (line == "" || substr(line, 1, 1) == "#") next
                if (line ~ /^(set_real_ip_from|real_ip_header|real_ip_recursive)[ \t]+[^;{}]+[ \t]*;[ \t]*(#.*)?$/) {
                    has_realip = 1
                    next
                }
                bad = 1
                exit 1
            }
            END { exit((!bad && has_realip) ? 0 : 1) }
        ' "$f" 2>/dev/null
        return $?
    fi
    local stem="${base%.conf}"
    if [[ "$base" =~ ^([0-9]{6}|allow|china|cn)\.conf$ ]] \
        || { [[ "${stem,,}" =~ ^[a-z]{2}$ ]] && [ -n "${PROV_SHORT_TO_CODE[${stem,,}]:-}" ]; }; then
        if awk '
            BEGIN { has_acl = 0 }
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^[ \t]+/, "", line)
                if (line == "" || substr(line, 1, 1) == "#") next
                if (line ~ /^(allow|deny)[ \t]+[^;{}]+[ \t]*;[ \t]*(#.*)?$/) {
                    has_acl = 1
                    next
                }
                exit 1
            }
            END { exit(has_acl ? 0 : 1) }
        ' "$f" 2>/dev/null; then
            return 0
        fi
        return 1
    fi
    return 1
}

_cleanup_stale_npm_backups() {
    local setip_dir="${SETIP_DIR%/}"
    [ -n "$setip_dir" ] && [ -d "$setip_dir" ] || return 0
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a stale_baks=("${setip_dir}/npm-rollback-backup."*)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    local d
    for d in ${stale_baks[@]+"${stale_baks[@]}"}; do
        [ -d "$d" ] && rm -rf -- "$d" 2>/dev/null || true
    done
    return 0
}

_persist_failed_npm_backup() {
    local backup_dir="$1"
    local setip_dir="${SETIP_DIR%/}"
    local ts=""
    printf -v ts '%(%Y%m%d%H%M%S)T' -1 2>/dev/null || ts="$(date +%Y%m%d%H%M%S 2>/dev/null || printf '0')"
    local persist_dir=""
    if [ -n "$setip_dir" ] && [ -d "$backup_dir" ] && mkdir -p "$setip_dir" 2>/dev/null; then
        if persist_dir="$(mktemp -d "${setip_dir}/npm-rollback-backup.${ts}.XXXXXX" 2>/dev/null)"; then
            if cp -a "${backup_dir}/." "$persist_dir/" 2>/dev/null; then
                local ng_was_set=0
                shopt -q nullglob && ng_was_set=1
                shopt -s nullglob
                local -a all_baks=("${setip_dir}/npm-rollback-backup."*)
                if [ "$ng_was_set" -eq 0 ]; then
                    shopt -u nullglob
                fi
                local -a other_baks=()
                local d mtime
                for d in ${all_baks[@]+"${all_baks[@]}"}; do
                    if [ -d "$d" ] && [ "$d" != "$persist_dir" ]; then
                        other_baks+=("$d")
                    fi
                done
                if [ "${#other_baks[@]}" -gt 2 ]; then
                    local -a sorted_others=()
                    mapfile -t sorted_others < <(
                        for d in "${other_baks[@]}"; do
                            mtime="$(stat -c '%Y' "$d" 2>/dev/null || stat -f '%m' "$d" 2>/dev/null || printf '0')"
                            printf '%s\t%s\n' "$mtime" "$d"
                        done | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2r
                    )
                    local idx
                    for ((idx = 2; idx < ${#sorted_others[@]}; idx++)); do
                        d="${sorted_others[$idx]#*$'\t'}"
                        [ -n "$d" ] && rm -rf -- "$d" 2>/dev/null || true
                    done
                fi
                printf '%s' "$persist_dir"
                return 0
            fi
            rm -rf -- "$persist_dir" 2>/dev/null || true
        fi
    fi
    printf '%s' ""
    return 1
}

_restore_npm_backup() {
    local target_out_dir="$1"
    local backup_dir="$2"
    if ! validate_npm_out_dir "$target_out_dir"; then
        return 1
    fi
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a all_cur_files=("$target_out_dir"/*.conf)
    local -a bak_files=("$backup_dir"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    local -a managed_cur_files=()
    local cf
    for cf in ${all_cur_files[@]+"${all_cur_files[@]}"}; do
        if _is_managed_geoip_conf "$cf"; then
            managed_cur_files+=("$cf")
        fi
    done
    # 先复制备份、再删除多余文件。旧实现“先删后拷”，一旦拷贝失败或进程被中断，
    # 站点配置里的 include 会整体悬空，下一次 Nginx 重启直接起不来
    local -A _rb_keep=()
    local _rb_src="" _rb_base="" _rb_tmp="" _rb_name=""
    for _rb_src in ${bak_files[@]+"${bak_files[@]}"}; do
        _rb_keep["$(basename "$_rb_src")"]=1
    done
    for _rb_src in ${bak_files[@]+"${bak_files[@]}"}; do
        _rb_base="$(basename "$_rb_src")"
        if [ -L "${target_out_dir}/${_rb_base}" ] || [ -d "${target_out_dir}/${_rb_base}" ]; then
            log_err "安全校验失败：NPM 回滚目标为符号链接或目录: ${target_out_dir}/${_rb_base}"
            return 1
        fi
        _rb_tmp="$(mktemp "${target_out_dir}/.${_rb_base}.restore.XXXXXX")" || return 1
        if ! cp -P -p -- "$_rb_src" "$_rb_tmp" || ! mv -Tf -- "$_rb_tmp" "${target_out_dir}/${_rb_base}"; then
            rm -f -- "$_rb_tmp" 2>/dev/null || true
            return 1
        fi
    done
    for cf in ${managed_cur_files[@]+"${managed_cur_files[@]}"}; do
        _rb_name="$(basename "$cf")"
        if [ -z "${_rb_keep[$_rb_name]:-}" ]; then
            rm -f -- "$cf" || true
        fi
    done
    return 0
}

_rollback_npm_with_persist() {
    local target_out_dir="$1"
    local backup_dir="$2"
    local err_msg="$3"
    local ok_warn_msg="$4"
    log_err "$err_msg"
    if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
        log_warn "$ok_warn_msg"
    else
        local saved_bak=""
        saved_bak="$(_persist_failed_npm_backup "$backup_dir" || true)"
        if [ -n "$saved_bak" ]; then
            log_err "自动回滚 NPM 规则文件失败，备份已转存保留于 ${saved_bak}"
        else
            log_err "自动回滚 NPM 规则文件失败，且备份持久化转存失败"
        fi
    fi
}

_resolve_npm_effective_vars() {
    _EFF_NPM_RUNTIME="${NPM_RUNTIME:-auto}"
    _EFF_NPM_CONTAINER="${NPM_CONTAINER-}"
    _EFF_NPM_OUT_DIR="$(strip_trailing_slash "${NPM_OUT_DIR-}")"
    _EFF_NPM_INCLUDE_PREFIX="$(strip_trailing_slash "${NPM_INCLUDE_PREFIX-}")"
    _EFF_NPM_AUTO_CHANGED=0
    _EFF_NPM_NEW_OUT_DIR=""
    _EFF_NPM_NEW_INCLUDE_PREFIX=""

    if [ "$_EFF_NPM_RUNTIME" = "auto" ]; then
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
            _EFF_NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
            if [ -n "$DETECTED_NPM_CONTAINER" ]; then
                _EFF_NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
            elif [ "$_EFF_NPM_RUNTIME" = "native" ]; then
                _EFF_NPM_CONTAINER=""
            fi
            if [ "$_EFF_NPM_OUT_DIR" = "/opt/npm/data/geoip" ]; then
                if [ -n "$DETECTED_NPM_OUT_DIR" ]; then
                    local clean_detected_out=""
                    clean_detected_out="$(strip_trailing_slash "$DETECTED_NPM_OUT_DIR")"
                    if [ -n "$clean_detected_out" ] && [ "$clean_detected_out" != "$_EFF_NPM_OUT_DIR" ]; then
                        _EFF_NPM_OUT_DIR="$clean_detected_out"
                        _EFF_NPM_NEW_OUT_DIR="$_EFF_NPM_OUT_DIR"
                        _EFF_NPM_AUTO_CHANGED=1
                    fi
                fi
                if [ -n "$DETECTED_NPM_INCLUDE_PREFIX" ]; then
                    local clean_detected_pre=""
                    clean_detected_pre="$(strip_trailing_slash "$DETECTED_NPM_INCLUDE_PREFIX")"
                    if [ -n "$clean_detected_pre" ] && [ "$clean_detected_pre" != "$_EFF_NPM_INCLUDE_PREFIX" ]; then
                        _EFF_NPM_INCLUDE_PREFIX="$clean_detected_pre"
                        _EFF_NPM_NEW_INCLUDE_PREFIX="$_EFF_NPM_INCLUDE_PREFIX"
                        _EFF_NPM_AUTO_CHANGED=1
                    fi
                fi
            fi
        fi
    fi
}

_collect_proxy_host_refs_to_file() {
    local ref_tmp="$1"
    local target_out_dir="$2"
    local runtime="$3"
    local container="$4"
    local eff_include_prefix="$5"
    # 在当前 shell 中执行采集，确保 PROXY_HOST_DIR_FOUND 状态完整回传
    local saved_npm_out_dir="${NPM_OUT_DIR-}"
    local saved_npm_runtime="${NPM_RUNTIME-}"
    local saved_npm_container="${NPM_CONTAINER-}"
    local saved_npm_include_prefix="${NPM_INCLUDE_PREFIX-}"
    NPM_OUT_DIR="$target_out_dir"
    NPM_RUNTIME="$runtime"
    NPM_CONTAINER="$container"
    NPM_INCLUDE_PREFIX="$eff_include_prefix"
    collect_proxy_host_ref_map > "$ref_tmp" || true
    NPM_OUT_DIR="$saved_npm_out_dir"
    NPM_RUNTIME="$saved_npm_runtime"
    NPM_CONTAINER="$saved_npm_container"
    NPM_INCLUDE_PREFIX="$saved_npm_include_prefix"
}

declare -ga NPM_LAST_REMOVED_CONFS=()
declare -ga NPM_LAST_RETAINED_CONFS=()
declare -ga NPM_LAST_CLEANED_HOST_FILES=()
NPM_LAST_CLEANED_INCLUDES_COUNT=0
NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
NPM_LAST_DEPLOY_RELOADED=0

# shellcheck disable=SC2120
_find_native_nginx_bin() {
    local hint_dir="${1:-${NPM_OUT_DIR:-}}"
    # 按输出目录归属优先匹配对应面板的 nginx/openresty 二进制，避免多实例并存时重载错实例
    if [[ "$hint_dir" == /www/server/* ]] && [ -x "/www/server/nginx/sbin/nginx" ]; then
        printf '%s' "/www/server/nginx/sbin/nginx"
        return 0
    fi
    if [[ "$hint_dir" == /opt/1panel/* ]] && [ -x "/usr/local/openresty/nginx/sbin/nginx" ]; then
        printf '%s' "/usr/local/openresty/nginx/sbin/nginx"
        return 0
    fi
    if command -v nginx >/dev/null 2>&1; then
        command -v nginx
        return 0
    fi
    local cand_ngx=""
    for cand_ngx in /www/server/nginx/sbin/nginx /usr/local/openresty/nginx/sbin/nginx; do
        if [ -x "$cand_ngx" ]; then
            printf '%s' "$cand_ngx"
            return 0
        fi
    done
    return 1
}

_is_native_nginx_process_running() {
    if [ "${SETIP_NO_ROOT_CHECK:-0}" = "1" ] && [ -n "${SETIP_MOCK_NATIVE_NGINX_RUNNING:-}" ]; then
        [ "$SETIP_MOCK_NATIVE_NGINX_RUNNING" = "1" ]
        return $?
    fi
    if command -v pgrep >/dev/null 2>&1; then
        if pgrep -x 'nginx|openresty' >/dev/null 2>&1 || pgrep -x nginx >/dev/null 2>&1 || pgrep -x openresty >/dev/null 2>&1; then
            return 0
        fi
    fi
    local pf="" pid="" comm_f="" comm_v=""
    for pf in /run/nginx.pid /var/run/nginx.pid /www/server/nginx/logs/nginx.pid /usr/local/openresty/nginx/logs/nginx.pid /opt/1panel/apps/openresty/openresty/logs/nginx.pid; do
        if [ -r "$pf" ] && [ ! -L "$pf" ]; then
            IFS= read -r pid < "$pf" 2>/dev/null || true
            pid="${pid//[[:space:]]/}"
            if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
                return 0
            fi
        fi
    done
    local ng_was=0
    shopt -q nullglob && ng_was=1
    shopt -s nullglob
    for comm_f in /proc/[0-9]*/comm; do
        if [ -r "$comm_f" ]; then
            IFS= read -r comm_v < "$comm_f" 2>/dev/null || true
            comm_v="${comm_v%$'\r'}"
            if [ "$comm_v" = "nginx" ] || [ "$comm_v" = "openresty" ]; then
                [ "$ng_was" -eq 0 ] && shopt -u nullglob
                return 0
            fi
        fi
    done
    [ "$ng_was" -eq 0 ] && shopt -u nullglob
    return 1
}

_has_live_npm_or_nginx_runtime_for() {
    local rt="${1:-}"
    local ct="${2:-}"
    if [ "$rt" = "docker" ] || [ "$rt" = "podman" ]; then
        [ -n "$ct" ] \
            && validate_npm_container "$ct" "$rt" \
            && command -v "$rt" >/dev/null 2>&1 \
            && _run_no_lock_fd "$rt" inspect -f '{{.State.Running}}' "$ct" 2>/dev/null | grep -qx true
        return $?
    elif [ "$rt" = "native" ]; then
        _find_native_nginx_bin >/dev/null 2>&1 && _is_native_nginx_process_running
        return $?
    fi
    return 1
}

_has_live_npm_or_nginx_runtime() {
    _resolve_npm_effective_vars
    _has_live_npm_or_nginx_runtime_for "$_EFF_NPM_RUNTIME" "$_EFF_NPM_CONTAINER"
}

_reload_effective_npm_nginx() {
    local rt="$1"
    local ct="$2"
    local out_dir="$3"
    local inc_prefix="$4"
    local check_probe="${5:-0}"

    if [ "$rt" = "docker" ] || [ "$rt" = "podman" ]; then
        if [ -n "$ct" ] && validate_npm_container "$ct" "$rt" && command -v "$rt" >/dev/null 2>&1 && _run_no_lock_fd "$rt" inspect -f '{{.State.Running}}' "$ct" 2>/dev/null | grep -qx true; then
            if ! _run_no_lock_fd "$rt" exec "$ct" nginx -t; then
                return 2
            fi
            if ! _run_no_lock_fd "$rt" exec "$ct" nginx -s reload; then
                return 3
            fi
            log_ok "NPM (${rt}:${ct}) 配置校验通过并已重载"
            if [ "$check_probe" -eq 1 ]; then
                local probe_prefix="${inc_prefix:-/data/geoip}"
                local probe_file="${probe_prefix%/}/china.conf"
                if [ -f "${out_dir%/}/china.conf" ] && ! _run_no_lock_fd "$rt" exec "$ct" test -f "$probe_file" >/dev/null 2>&1; then
                    log_err "容器 '${ct}' 内未找到 ${probe_file}，目录映射不一致 (${out_dir} -> ${probe_prefix})，规则实际未生效"
                    return 5
                fi
            fi
            return 0
        fi
        log_err "未检测到运行中的 ${rt} 容器 '${ct}'，NPM 规则尚未重载生效"
        return 4
    elif [ "$rt" = "native" ]; then
        local nginx_bin=""
        if ! nginx_bin="$(_find_native_nginx_bin)"; then
            log_err "未检测到本机 nginx 可执行程序，NPM 规则无法生效"
            return 4
        fi
        if ! _is_native_nginx_process_running; then
            log_err "未检测到运行中的本机 Nginx 进程，NPM 规则尚未重载生效"
            return 4
        fi
        if ! _run_no_lock_fd "$nginx_bin" -t; then
            return 2
        fi
        if ! _run_no_lock_fd "$nginx_bin" -s reload 2>/dev/null; then
            return 3
        fi
        log_ok "原生 Nginx 配置校验通过并已重载"
        return 0
    fi
    log_err "未检测到运行中的 NPM 容器或本机 Nginx 环境，NPM 规则无法生效"
    return 4
}

deploy_npm_confs() {
    local gen_npm="$1"
    local backup_dir="$2"

    # 先确定 NPM 运行方式与目标目录（NPM_RUNTIME=auto 时仅存局部变量，待校验与部署全部成功后再回写持久化）
    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local target_out_dir="$_EFF_NPM_OUT_DIR"
    local eff_include_prefix="$_EFF_NPM_INCLUDE_PREFIX"
    local auto_detected_cfg_changed="$_EFF_NPM_AUTO_CHANGED"
    local detected_new_out_dir="$_EFF_NPM_NEW_OUT_DIR"
    local detected_new_include_prefix="$_EFF_NPM_NEW_INCLUDE_PREFIX"
    if [ -n "$detected_new_out_dir" ]; then
        log_info "NPM_RUNTIME=auto 自动检测到规则输出目录: ${target_out_dir}"
    fi

    if ! validate_npm_out_dir "$target_out_dir"; then
        log_err "NPM_OUT_DIR 无效或为受保护目录: '${target_out_dir}'"
        return 1
    fi

    # shellcheck disable=SC2034
    NPM_LAST_DEPLOY_RELOADED=0
    NPM_LAST_REMOVED_CONFS=()
    NPM_LAST_RETAINED_CONFS=()

    # 改盘前先确认存在运行中的 NPM 容器或本机 Nginx 进程，防止无运行时先改写磁盘却报告失败
    if ! _has_live_npm_or_nginx_runtime_for "$runtime" "$container"; then
        if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
            log_err "未检测到运行中的 ${runtime} 容器 '${container}'，已中止部署以保持磁盘状态一致"
        elif [ "$runtime" = "native" ]; then
            log_err "未检测到运行中的本机 Nginx 进程或可执行文件，已中止部署以保持磁盘状态一致"
        else
            log_err "未检测到运行中的 NPM 容器或本机 Nginx 环境，已中止部署"
        fi
        return 1
    fi

    local target_dir_created=0
    if [ ! -d "$target_out_dir" ]; then
        target_dir_created=1
    fi
    mkdir -p "$backup_dir" "$target_out_dir" || return 1
    if [ "$target_dir_created" -eq 1 ]; then
        chmod 0755 "$target_out_dir" 2>/dev/null || true
    fi

    # 收集当前已有文件与待部署文件（调用其他函数前先恢复 nullglob 状态）
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a raw_existing_files=("$target_out_dir"/*.conf)
    local -a new_files=("$gen_npm"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    if [ "${#new_files[@]}" -eq 0 ] && [ "${_ALLOW_EMPTY_NPM_GEN:-0}" != "1" ]; then
        log_err "待部署的 NPM 规则目录为空 (${gen_npm})，拒绝清空现有规则"
        return 1
    fi

    # 预检：拒绝覆盖目标目录中已有的非 setip 管理的同名站点配置文件
    local nf nf_base
    for nf in ${new_files[@]+"${new_files[@]}"}; do
        nf_base="$(basename "$nf")"
        if [ -e "${target_out_dir}/${nf_base}" ] && ! _is_managed_geoip_conf "${target_out_dir}/${nf_base}"; then
            log_err "目标目录存在非受管同名文件: ${target_out_dir}/${nf_base}，已中止"
            return 1
        fi
    done

    # 仅将受 setip 管理的 GeoIP/Real-IP 文件纳入备份与陈旧清理范围，绝不触碰用户自建站点 .conf
    local -a existing_files=()
    local f base
    for f in ${raw_existing_files[@]+"${raw_existing_files[@]}"}; do
        if _is_managed_geoip_conf "$f"; then
            existing_files+=("$f")
        fi
    done

    local -a stale_files=()
    for f in ${existing_files[@]+"${existing_files[@]}"}; do
        base="$(basename "$f")"
        if [ ! -f "${gen_npm}/${base}" ]; then
            stale_files+=("$f")
        fi
    done

    # 零重载短路：无陈旧文件且所有生成文件与目标目录字节一致时直接返回
    if [ "${#stale_files[@]}" -eq 0 ] && [ "${#new_files[@]}" -gt 0 ]; then
        local all_unchanged=1
        for nf in "${new_files[@]}"; do
            nf_base="$(basename "$nf")"
            if [ ! -f "${target_out_dir}/${nf_base}" ] || ! cmp -s -- "$nf" "${target_out_dir}/${nf_base}"; then
                all_unchanged=0
                break
            fi
        done
        if [ "$all_unchanged" -eq 1 ]; then
            if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
                if ! _run_no_lock_fd "$runtime" exec "$container" nginx -t >/dev/null 2>&1; then
                    log_err "NPM (${runtime}:${container}) 当前 Nginx 配置校验未通过"
                    return 1
                fi
            elif [ "$runtime" = "native" ]; then
                local _unchg_ngx=""
                if ! _unchg_ngx="$(_find_native_nginx_bin)" || ! _is_native_nginx_process_running || ! _run_no_lock_fd "$_unchg_ngx" -t >/dev/null 2>&1; then
                    log_err "本机 Nginx 未运行或当前配置校验未通过"
                    return 1
                fi
            else
                log_err "未检测到运行中的 NPM 容器或本机 Nginx 环境，NPM 规则无法生效"
                return 1
            fi
            # shellcheck disable=SC2034
            NPM_LAST_DEPLOY_RELOADED=1
            if [ "$auto_detected_cfg_changed" -eq 1 ]; then
                [ -n "$detected_new_out_dir" ] && NPM_OUT_DIR="$detected_new_out_dir"
                [ -n "$detected_new_include_prefix" ] && NPM_INCLUDE_PREFIX="$detected_new_include_prefix"
                save_config || true
            fi
            log_ok "NPM 规则无变更，跳过重载"
            return 0
        fi
    fi

    if [ "${#existing_files[@]}" -gt 0 ]; then
        cp -a "${existing_files[@]}" "$backup_dir/" || return 1
    fi

    # 检查并清理陈旧/已删除的受管 .conf 文件（单次扫描全量引用映射表，循环内 O(1) 查表）
    if [ "${#stale_files[@]}" -gt 0 ]; then
        local -A ref_map=()
        local ref_tmp=""
        if ! ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX")"; then
            log_err "创建站点引用扫描临时文件失败"
            return 1
        fi
        CLEANUP_DIRS+=("$ref_tmp")
        _collect_proxy_host_refs_to_file "$ref_tmp" "$target_out_dir" "$runtime" "$container" "$eff_include_prefix"

        local ref_base ref_path
        while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
            [ -z "${ref_base:-}" ] && continue
            [ -z "${ref_path:-}" ] && continue
            [[ "$ref_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
            if [ -n "${ref_map[$ref_base]:-}" ]; then
                case ", ${ref_map[$ref_base]}, " in
                    *", ${ref_path}, "*) ;;
                    *) ref_map[$ref_base]="${ref_map[$ref_base]}, ${ref_path}" ;;
                esac
            else
                ref_map[$ref_base]="$ref_path"
            fi
        done < "$ref_tmp"
        rm -f -- "$ref_tmp"

        if [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
            local -a kept_stale_names=()
            local _kb=""
            for f in "${stale_files[@]}"; do
                _kb="$(basename "$f")"
                kept_stale_names+=("$_kb")
                NPM_LAST_RETAINED_CONFS+=("$_kb")
            done
            log_warn "未检测到站点配置目录，保留旧规则文件: ${kept_stale_names[*]}"
        else
            local stem refs
            for f in "${stale_files[@]}"; do
                base="$(basename "$f")"
                [[ "$base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
                refs="${ref_map[$base]:-}"
                if [ -n "$refs" ]; then
                    NPM_LAST_RETAINED_CONFS+=("$base")
                    stem="${base%.conf}"
                    if [ "$NPM_ALL_PROVINCES" != "yes" ] && [[ "${stem,,}" =~ ^[a-z]{2}$ ]] && [ -n "${PROV_SHORT_TO_CODE[${stem,,}]:-}" ]; then
                        log_warn "保留 ${base}（站点引用中: ${refs}，已关闭全 34 省将停止更新）"
                    else
                        log_warn "保留旧规则 ${base}（站点引用中: ${refs}）"
                    fi
                else
                    if ! rm -f -- "$f"; then
                        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
                            "删除旧 NPM 规则文件失败: ${base}，正在自动回滚 ${target_out_dir} ..." \
                            "已回滚到之前的 NPM 规则文件，请检查目录权限"
                        return 1
                    fi
                    NPM_LAST_REMOVED_CONFS+=("$base")
                    log_info "已清理未被引用的旧 NPM 文件: ${base}"
                fi
            done
        fi
    fi

    if [ "${#new_files[@]}" -gt 0 ]; then
        local stage_err=0 tmp_stage=""
        local -a staged_tmps=()
        local -a staged_dests=()
        for nf in "${new_files[@]}"; do
            nf_base="$(basename "$nf")"
            if [ -L "${target_out_dir}/${nf_base}" ] || [ -d "${target_out_dir}/${nf_base}" ]; then
                log_err "安全校验失败：NPM 部署目标为符号链接或目录: ${target_out_dir}/${nf_base}"
                stage_err=1
                break
            fi
            tmp_stage="$(mktemp "${target_out_dir}/.${nf_base}.tmp.XXXXXX")" || { stage_err=1; break; }
            staged_tmps+=("$tmp_stage")
            staged_dests+=("${target_out_dir}/${nf_base}")
            if ! cp -f -- "$nf" "$tmp_stage" || ! chmod 0644 "$tmp_stage"; then
                stage_err=1
                break
            fi
        done
        if [ "$stage_err" -eq 0 ]; then
            local idx
            for ((idx = 0; idx < ${#staged_tmps[@]}; idx++)); do
                if ! mv -Tf -- "${staged_tmps[$idx]}" "${staged_dests[$idx]}"; then
                    stage_err=1
                    break
                fi
            done
        fi
        if [ "$stage_err" -ne 0 ]; then
            rm -f -- "${staged_tmps[@]}" "${target_out_dir}"/.*.tmp.$$ 2>/dev/null || true
            _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
                "部署新 NPM 规则文件至 ${target_out_dir} 失败，正在自动回滚..." \
                "已回滚到之前的 NPM 规则文件，请检查磁盘空间与目录权限"
            return 1
        fi
    fi

    local reload_rc=0
    _reload_effective_npm_nginx "$runtime" "$container" "$target_out_dir" "$eff_include_prefix" 1 || reload_rc=$?
    if [ "$reload_rc" -eq 0 ]; then
        # shellcheck disable=SC2034
        NPM_LAST_DEPLOY_RELOADED=1
    elif [ "$reload_rc" -eq 2 ]; then
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "Nginx 配置校验失败，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM 配置"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        return 1
    elif [ "$reload_rc" -eq 3 ]; then
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "Nginx 重载失败，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM/Nginx 进程状态"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        return 1
    elif [ "$reload_rc" -eq 5 ]; then
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "容器内未找到规则文件（目录映射与 NPM_INCLUDE_PREFIX 不一致），正在回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请核对 NPM_OUT_DIR / NPM_INCLUDE_PREFIX 与容器挂载"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        return 1
    else
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "NPM/Nginx 运行环境异常或重载中断 (rc=${reload_rc})，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM/Nginx 运行状态"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        # shellcheck disable=SC2034
        NPM_LAST_DEPLOY_RELOADED=0
        return 1
    fi

    # 仅在路径校验、文件部署与 Nginx 校验全部成功后回写自动检测目录并持久化配置
    if [ "$auto_detected_cfg_changed" -eq 1 ]; then
        if [ -n "$detected_new_out_dir" ]; then
            NPM_OUT_DIR="$detected_new_out_dir"
        fi
        if [ -n "$detected_new_include_prefix" ]; then
            NPM_INCLUDE_PREFIX="$detected_new_include_prefix"
        fi
        save_config || true
    fi

    return 0
}

# 清理目标目录中未被任何 NPM 站点引用的受管 .conf 文件并按需重载 Nginx（供 npm toggle off --apply / uninstall --purge-npm 调用）
cleanup_unreferenced_npm_confs() {
    local work_bak=""
    work_bak="$(mktemp -d "${TMPDIR:-/tmp}/setip-npm-clean.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$work_bak")
    local empty_gen="${work_bak}/empty_gen"
    mkdir -p "$empty_gen" "${work_bak}/bak" || {
        rm -rf -- "$work_bak" 2>/dev/null || true
        return 1
    }
    local rc=0
    _ALLOW_EMPTY_NPM_GEN=1 deploy_npm_confs "$empty_gen" "${work_bak}/bak" || rc=$?
    rm -rf -- "$work_bak" 2>/dev/null || true
    return "$rc"
}

# 按指定文件名清理未被引用的受管 NPM .conf（供 ENABLE_NPM=no 时单组 off/del/cf-realip off --apply 使用）
remove_specific_npm_confs() {
    NPM_LAST_DEPLOY_RELOADED=0
    NPM_LAST_REMOVED_CONFS=()
    NPM_LAST_RETAINED_CONFS=()

    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local target_out_dir="$_EFF_NPM_OUT_DIR"
    local eff_include_prefix="$_EFF_NPM_INCLUDE_PREFIX"

    if ! validate_npm_out_dir "$target_out_dir"; then
        log_err "NPM_OUT_DIR 无效或为受保护目录: '${target_out_dir}'"
        return 1
    fi
    if ! _has_live_npm_or_nginx_runtime_for "$runtime" "$container"; then
        log_err "未检测到运行中的 NPM 容器或本机 Nginx 进程"
        return 1
    fi
    if [ ! -d "$target_out_dir" ]; then
        NPM_LAST_DEPLOY_RELOADED=1
        return 0
    fi

    local -A ref_map=()
    local ref_tmp=""
    ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-srefs.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$ref_tmp")
    _collect_proxy_host_refs_to_file "$ref_tmp" "$target_out_dir" "$runtime" "$container" "$eff_include_prefix"
    local rb="" rp=""
    while IFS=$'\t' read -r rb rp || [ -n "${rb:-}" ]; do
        [[ "${rb:-}" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
        [ -n "${rp:-}" ] || continue
        ref_map[$rb]="${ref_map[$rb]:+${ref_map[$rb]}, }${rp}"
    done < "$ref_tmp"
    rm -f -- "$ref_tmp"

    local bak_dir=""
    bak_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-npm-sbak.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$bak_dir")

    local fname="" fpath=""
    for fname in "$@"; do
        [[ "$fname" == *.conf ]] || fname="${fname}.conf"
        fpath="${target_out_dir}/${fname}"
        [ -f "$fpath" ] || continue
        _is_managed_geoip_conf "$fpath" || continue
        if { [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; } || [ -n "${ref_map[$fname]:-}" ]; then
            NPM_LAST_RETAINED_CONFS+=("$fname")
            if [ -n "${ref_map[$fname]:-}" ]; then
                log_warn "保留旧规则 ${fname}（站点引用中: ${ref_map[$fname]}）"
            else
                log_warn "未检测到站点配置目录，保留旧规则文件: ${fname}"
            fi
        else
            cp -a "$fpath" "${bak_dir}/${fname}" || { rm -rf -- "$bak_dir"; return 1; }
            if ! rm -f -- "$fpath"; then
                cp -a "${bak_dir}/${fname}" "$fpath" 2>/dev/null || true
                rm -rf -- "$bak_dir"
                return 1
            fi
            NPM_LAST_REMOVED_CONFS+=("$fname")
        fi
    done

    local reload_rc=0
    _reload_effective_npm_nginx "$runtime" "$container" "$target_out_dir" "$eff_include_prefix" 0 || reload_rc=$?
    if [ "$reload_rc" -ne 0 ]; then
        if [ "${#NPM_LAST_REMOVED_CONFS[@]}" -gt 0 ]; then
            cp -a "${bak_dir}"/*.conf "$target_out_dir/" 2>/dev/null || true
            NPM_LAST_REMOVED_CONFS=()
        fi
        rm -rf -- "$bak_dir"
        return 1
    fi
    NPM_LAST_DEPLOY_RELOADED=1
    rm -rf -- "$bak_dir"
    return 0
}

_rollback_npm_include_manifest() {
    local bak_dir="${1:-}"
    [ -n "$bak_dir" ] && [ -f "${bak_dir}/manifest.json" ] || return 0
    SETIP_INC_BAK_DIR="$bak_dir" python3 - <<'PY'
import json
import os
import shutil
import sqlite3
import sys
import tempfile
from pathlib import Path

mf = Path(os.environ["SETIP_INC_BAK_DIR"]) / "manifest.json"
if not mf.is_file():
    sys.exit(0)

entries = json.loads(mf.read_text(encoding="utf-8"))
errs = []

def _merge_restore_text(cur_val: str, old_val: str, new_val: str, removed_Snippets) -> str:
    if cur_val == new_val:
        return old_val
    # 并发修改保护：绝不覆盖用户并发编辑的内容，仅将缺失的原 include 语句重新补回
    cur_s = cur_val if isinstance(cur_val, str) else ""
    missing = []
    for snip in (removed_Snippets or []):
        s = snip.strip()
        if s and s not in cur_s:
            missing.append(s)
    if not missing:
        return cur_s
    prefix = "\n".join(missing) + "\n"
    return prefix + cur_s

for item in reversed(entries):
    if isinstance(item, list) and len(item) == 2:
        item = {"kind": "file", "bak": item[0], "dst": item[1]}
    kind = item.get("kind", "file")
    src_s = item.get("bak", "")
    dst_s = item.get("dst", "")
    if kind == "sqlite":
        # 严格行级增量回滚：绝不整库覆盖，彻底杜绝并发新建/修改的站点数据丢失
        rows = item.get("rows") or []
        dst_p = Path(dst_s)
        if not rows or not dst_p.is_file() or dst_p.is_symlink():
            continue
        conn = None
        in_tx = False
        try:
            conn = sqlite3.connect(dst_s, timeout=15.0, isolation_level=None)
            conn.execute("BEGIN IMMEDIATE")
            in_tx = True
            for r in reversed(rows):
                tbl = r.get("table", "")
                if tbl not in ("proxy_host", "redirection_host", "dead_host", "stream"):
                    continue
                row_id = r["id"]
                has_loc = bool(r.get("loc_changed"))
                if has_loc:
                    cur_row = conn.execute(
                        f"SELECT advanced_config, locations FROM {tbl} WHERE id = ?",
                        (row_id,),
                    ).fetchone()
                else:
                    cur_row = conn.execute(
                        f"SELECT advanced_config FROM {tbl} WHERE id = ?",
                        (row_id,),
                    ).fetchone()
                if cur_row is None:
                    # 该主机已被用户并发删除，尊重删除操作，绝不复活
                    continue
                cur_adv = cur_row[0] if isinstance(cur_row[0], str) else ""
                if r.get("adv_changed", True):
                    restored_adv = _merge_restore_text(
                        cur_adv,
                        r.get("old", ""),
                        r.get("new", ""),
                        r.get("removed_snippets", []),
                    )
                else:
                    restored_adv = cur_adv

                if has_loc:
                    cur_loc_raw = cur_row[1] if len(cur_row) > 1 and isinstance(cur_row[1], str) else ""
                    if cur_loc_raw == r.get("new_loc", ""):
                        restored_loc = r.get("old_loc", cur_loc_raw)
                    else:
                        restored_loc = cur_loc_raw
                        try:
                            loc_arr = json.loads(cur_loc_raw)
                            loc_map = r.get("loc_removed") or {}
                            if isinstance(loc_arr, list):
                                loc_mod = False
                                for k_idx, snips in loc_map.items():
                                    ii = int(k_idx)
                                    if 0 <= ii < len(loc_arr) and isinstance(loc_arr[ii], dict):
                                        ca = loc_arr[ii].get("advanced_config")
                                        if isinstance(ca, str):
                                            na = _merge_restore_text(ca, "", "", snips)
                                            if na != ca:
                                                loc_arr[ii]["advanced_config"] = na
                                                loc_mod = True
                                if loc_mod:
                                    restored_loc = json.dumps(loc_arr, ensure_ascii=False)
                        except Exception:
                            pass
                    conn.execute(
                        f"UPDATE {tbl} SET advanced_config = ?, locations = ? WHERE id = ?",
                        (restored_adv, restored_loc, row_id),
                    )
                else:
                    conn.execute(
                        f"UPDATE {tbl} SET advanced_config = ? WHERE id = ?",
                        (restored_adv, row_id),
                    )
            conn.execute("COMMIT")
            in_tx = False
        except Exception as exc:
            if in_tx and conn is not None:
                try:
                    conn.execute("ROLLBACK")
                except Exception:
                    pass
            errs.append(f"sqlite row rollback {dst_s}: {exc}")
        finally:
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass
    else:
        import hashlib
        src_p = Path(src_s)
        dst_p = Path(dst_s)
        expected_new_sha = item.get("new_sha256", "")
        removed_snippets = item.get("removed_snippets") or []
        orig_uid = item.get("uid", -1)
        orig_gid = item.get("gid", -1)
        orig_mode = item.get("mode", -1)
        tmp_name = ""
        try:
            cur_st = dst_p.stat() if dst_p.is_file() else None
            use_uid = orig_uid if isinstance(orig_uid, int) and orig_uid >= 0 else (cur_st.st_uid if cur_st else -1)
            use_gid = orig_gid if isinstance(orig_gid, int) and orig_gid >= 0 else (cur_st.st_gid if cur_st else -1)
            use_mode = orig_mode if isinstance(orig_mode, int) and orig_mode >= 0 else ((cur_st.st_mode & 0o7777) if cur_st else 0o644)

            cur_bytes = dst_p.read_bytes() if dst_p.is_file() else b""
            cur_sha = hashlib.sha256(cur_bytes).hexdigest() if dst_p.is_file() else ""
            removed_entries = item.get("removed_entries") or []
            if expected_new_sha and cur_sha and cur_sha != expected_new_sha and (removed_entries or removed_snippets):
                # 并发编辑保护：词法级忽略注释与引号检测缺失的 include，并按原行号位置精准补回
                cur_text = cur_bytes.decode("utf-8", errors="surrogateescape")

                def _active_includes(txt: str):
                    found = set()
                    t = txt[1:] if txt.startswith("\ufeff") else txt
                    n_t = len(t)
                    pos = 0
                    stmt_ok = True
                    while pos < n_t:
                        c = t[pos]
                        if c in " \t\r\n":
                            pos += 1
                            continue
                        if c == "#":
                            nl = t.find("\n", pos)
                            pos = n_t if nl < 0 else nl + 1
                            continue
                        if c in ";{}":
                            stmt_ok = True
                            pos += 1
                            continue
                        if c in ('"', "'"):
                            q = c
                            j = pos + 1
                            while j < n_t:
                                if t[j] == "\\" and j + 1 < n_t:
                                    j += 2
                                    continue
                                if t[j] == q:
                                    j += 1
                                    break
                                j += 1
                            pos = j
                            stmt_ok = False
                            continue
                        j = pos
                        while j < n_t and t[j] not in " \t\r\n;{}#":
                            j += 1
                        tok = t[pos:j]
                        if stmt_ok and tok == "include":
                            k = j
                            while k < n_t and t[k] in " \t\r\n":
                                k += 1
                            if k < n_t and t[k] not in ";{}#":
                                a_s = k
                                if t[k] in ('"', "'"):
                                    q = t[k]
                                    k += 1
                                    while k < n_t and t[k] != q:
                                        k += 2 if (t[k] == "\\" and k + 1 < n_t) else 1
                                    k = min(n_t, k + 1)
                                else:
                                    while k < n_t and t[k] not in " \t\r\n;{}#":
                                        k += 1
                                arg = t[a_s:k]
                                s_p = k
                                while s_p < n_t and t[s_p] in " \t\r\n":
                                    s_p += 1
                                if arg and s_p < n_t and t[s_p] == ";":
                                    found.add(f"include {arg};")
                                    pos = s_p + 1
                                    stmt_ok = True
                                    continue
                        pos = j if j > pos else pos + 1
                        stmt_ok = False
                    return found

                active_set = _active_includes(cur_text)
                entries_to_use = removed_entries if removed_entries else [{"snippet": s, "line": -1} for s in removed_snippets]
                missing_entries = [e for e in entries_to_use if e.get("snippet") and e["snippet"] not in active_set]
                if missing_entries:
                    cur_lines = cur_text.splitlines(keepends=True)
                    for ent in sorted(missing_entries, key=lambda x: int(x.get("line", -1)), reverse=True):
                        snip = ent["snippet"] + "\n"
                        lno = int(ent.get("line", -1))
                        if 0 <= lno <= len(cur_lines):
                            cur_lines.insert(lno, snip)
                        else:
                            cur_lines.append(snip)
                    merged = "".join(cur_lines)
                    with tempfile.NamedTemporaryFile(
                        "w",
                        encoding="utf-8",
                        errors="surrogateescape",
                        dir=str(dst_p.parent),
                        prefix=f".{dst_p.name}.rb.",
                        delete=False,
                    ) as tf:
                        tf.write(merged)
                        tmp_name = tf.name
                    os.chmod(tmp_name, use_mode)
                    if use_uid >= 0 and use_gid >= 0:
                        try:
                            os.chown(tmp_name, use_uid, use_gid)
                        except PermissionError:
                            pass
                    os.replace(tmp_name, dst_p)
            else:
                if not src_p.is_file():
                    errs.append(f"missing file backup: {src_s}")
                    continue
                with tempfile.NamedTemporaryFile(dir=str(dst_p.parent), prefix=f".{dst_p.name}.rb.", delete=False) as tf:
                    tmp_name = tf.name
                shutil.copy2(src_p, tmp_name)
                os.chmod(tmp_name, use_mode)
                if use_uid >= 0 and use_gid >= 0:
                    try:
                        os.chown(tmp_name, use_uid, use_gid)
                    except PermissionError:
                        pass
                os.replace(tmp_name, dst_p)
        except Exception as exc:
            if tmp_name:
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
            errs.append(f"file restore {dst_s}: {exc}")

if errs:
    sys.stderr.write("; ".join(errs) + "\n")
    sys.exit(1)
PY
}

# 自动移除 NPM / Nginx 站点配置及 NPM database.sqlite 中的 GeoIP include 引用
# 用法: clean_npm_geoip_includes [--reload] <组名|文件名.conf|--all> [...]
clean_npm_geoip_includes() {
    local do_reload=0
    if [ "${1:-}" = "--reload" ]; then
        do_reload=1
        shift
    fi
    NPM_LAST_CLEANED_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_HOST_FILES=()
    [ "$#" -gt 0 ] || return 0

    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local out_dir="$_EFF_NPM_OUT_DIR"
    local inc_prefix="${_EFF_NPM_INCLUDE_PREFIX:-/data/geoip}"

    local clean_all=0
    local -A _inc_target_map=()
    local arg="" norm_name="" item="" short="" r="" _c="" _t="" _s="" f=""
    for arg in "$@"; do
        if [ "$arg" = "--all" ] || [ "$arg" = "all" ]; then
            clean_all=1
        else
            norm_name="$arg"
            if [ "${norm_name,,}" = "cf-realip" ]; then
                norm_name="cloudflare-realip.conf"
            elif [[ "$norm_name" != *.conf ]]; then
                norm_name="${norm_name}.conf"
            fi
            if [[ "$norm_name" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                _inc_target_map["$norm_name"]=1
            else
                log_err "无效的 include 清理目标名称: ${arg}"
                return 1
            fi
        fi
    done

    if [ "$clean_all" -eq 1 ]; then
        for norm_name in china.conf cn.conf allow.conf cloudflare-realip.conf; do
            _inc_target_map["$norm_name"]=1
        done
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ _ _ short <<< "$item"
            _inc_target_map["${short}.conf"]=1
        done
        for r in ${RULES[@]+"${RULES[@]}"}; do
            [ -z "${r//[[:space:]]/}" ] && continue
            _parse_fw_rule "$r" _c _t _s || continue
            if ! is_port_target "$_t" && [[ "${_t}.conf" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                _inc_target_map["${_t}.conf"]=1
            fi
        done
        if [ -n "$out_dir" ] && [ -d "$out_dir" ]; then
            local ng_was=0
            shopt -q nullglob && ng_was=1
            shopt -s nullglob
            for f in "$out_dir"/*.conf; do
                if [ -f "$f" ] && _is_managed_geoip_conf "$f"; then
                    _inc_target_map["$(basename "$f")"]=1
                fi
            done
            [ "$ng_was" -eq 0 ] && shopt -u nullglob
        fi
    fi

    [ "${#_inc_target_map[@]}" -gt 0 ] || return 0

    local -a ph_files=()
    local -a db_files=()
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local d="" data_dir=""
    if [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
        if [ -d "$SETIP_NPM_PROXY_HOST_DIR" ]; then
            for f in "${SETIP_NPM_PROXY_HOST_DIR%/}"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
            data_dir="$(dirname "$(dirname "${SETIP_NPM_PROXY_HOST_DIR%/}")")"
            [ -f "${data_dir}/database.sqlite" ] && db_files+=("${data_dir}/database.sqlite")
        fi
    else
        data_dir="$(dirname "$out_dir")"
        local has_npm_layout=0
        for d in proxy_host redirection_host dead_host stream custom; do
            if [ -d "${data_dir}/nginx/${d}" ]; then
                has_npm_layout=1
                for f in "${data_dir}/nginx/${d}"/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        done
        if [ -d "${data_dir}/custom_nginx" ]; then
            has_npm_layout=1
            for f in "${data_dir}/custom_nginx"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi
        if [ "$has_npm_layout" -eq 1 ] && [ -f "${data_dir}/database.sqlite" ] && [ ! -L "${data_dir}/database.sqlite" ]; then
            db_files+=("${data_dir}/database.sqlite")
        fi

        if [ "${#ph_files[@]}" -eq 0 ] && [ "$runtime" != "native" ]; then
            local insp_out="" insp_rt="" insp_data="" insp_has_layout=0
            if insp_out="$(_inspect_container_npm_data "$out_dir" 2>/dev/null)"; then
                IFS=$'\t' read -r insp_rt insp_data <<< "$insp_out"
                if [ -n "$insp_data" ]; then
                    for d in proxy_host redirection_host dead_host stream custom; do
                        if [ -d "${insp_data}/nginx/${d}" ]; then
                            insp_has_layout=1
                            for f in "${insp_data}/nginx/${d}"/*.conf; do
                                [ -f "$f" ] && ph_files+=("$f")
                            done
                        fi
                    done
                    if [ -d "${insp_data}/custom_nginx" ]; then
                        insp_has_layout=1
                        for f in "${insp_data}/custom_nginx"/*.conf; do
                            [ -f "$f" ] && ph_files+=("$f")
                        done
                    fi
                    if [ "$insp_has_layout" -eq 1 ] && [ -f "${insp_data}/database.sqlite" ] && [ ! -L "${insp_data}/database.sqlite" ]; then
                        db_files+=("${insp_data}/database.sqlite")
                    fi
                fi
            fi
        fi

        if [[ "$out_dir" == /opt/1panel/* ]]; then
            for f in /opt/1panel/apps/openresty/openresty/conf/conf.d/*.conf /opt/1panel/www/sites/*/proxy/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        elif [[ "$out_dir" == /www/server/* ]]; then
            [ -f "/www/server/nginx/conf/nginx.conf" ] && ph_files+=("/www/server/nginx/conf/nginx.conf")
            for f in /www/server/panel/vhost/nginx/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        elif [[ "$out_dir" == /etc/nginx || "$out_dir" == /etc/nginx/* ]] || { [ "$runtime" = "native" ] && [ "$has_npm_layout" -eq 0 ]; }; then
            [ -f "/etc/nginx/nginx.conf" ] && ph_files+=("/etc/nginx/nginx.conf")
            for f in /etc/nginx/conf.d/*.conf /etc/nginx/snippets/*.conf /etc/nginx/sites-enabled/*; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi
    fi
    [ "$ng_was_set" -eq 0 ] && shopt -u nullglob

    if [ "${#ph_files[@]}" -eq 0 ] && [ "${#db_files[@]}" -eq 0 ]; then
        return 0
    fi

    local bak_dir=""
    bak_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-inc-bak.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$bak_dir")

    local targets_nl=""
    targets_nl="$(printf '%s\n' "${!_inc_target_map[@]}")"
    local py_out="" py_rc=0
    py_out="$(
        SETIP_INC_TARGETS="$targets_nl" \
        SETIP_INC_CLEAN_ALL="$clean_all" \
        SETIP_INC_PREFIX="$inc_prefix" \
        SETIP_INC_OUT_DIR="$out_dir" \
        SETIP_INC_BAK_DIR="$bak_dir" \
        SETIP_INC_PH_DIR="${SETIP_NPM_PROXY_HOST_DIR:-}" \
        SETIP_INC_DB_FILES="$(printf '%s\n' "${db_files[@]+"${db_files[@]}"}")" \
        python3 - "${ph_files[@]+"${ph_files[@]}"}" <<'PY'
import fnmatch
import hashlib
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
from pathlib import Path

targets = {x.strip() for x in os.environ.get("SETIP_INC_TARGETS", "").splitlines() if x.strip()}
clean_all = os.environ.get("SETIP_INC_CLEAN_ALL", "0") == "1"
inc_prefix = os.environ.get("SETIP_INC_PREFIX", "/data/geoip").rstrip("/") or "/data/geoip"
out_dir = os.environ.get("SETIP_INC_OUT_DIR", "").rstrip("/")
bak_dir = Path(os.environ["SETIP_INC_BAK_DIR"])
env_ph_dir = os.environ.get("SETIP_INC_PH_DIR", "").strip()
raw_db_files = [x.strip() for x in os.environ.get("SETIP_INC_DB_FILES", "").splitlines() if x.strip()]
raw_host_files = [x for x in sys.argv[1:] if x]

def _is_forbidden_target_file(p: Path) -> bool:
    s = str(p)
    forbidden_prefixes = (
        "/etc/ssh/", "/etc/pam.d/", "/etc/cron", "/etc/sudoers",
        "/etc/security/", "/etc/systemd/", "/etc/sysctl", "/root/",
        "/proc/", "/sys/", "/dev/", "/boot/", "/usr/bin/", "/usr/sbin/",
        "/bin/", "/sbin/",
    )
    forbidden_exact = {"/etc/shadow", "/etc/gshadow", "/etc/passwd", "/etc/group", "/etc/sudoers"}
    if s in forbidden_exact:
        return True
    return any(s.startswith(pfx) for pfx in forbidden_prefixes)

def _resolve_host_files(items):
    seen = set()
    out = []
    for p in items:
        rp = os.path.realpath(p)
        if rp in seen:
            continue
        rp_path = Path(rp)
        if not rp_path.is_file() or _is_forbidden_target_file(rp_path):
            continue
        seen.add(rp)
        out.append(rp)
    return out

def _dedup_db_files(items):
    seen = set()
    out = []
    for p in items:
        pp = Path(p)
        if pp.is_symlink() or not pp.is_file():
            continue
        rp = os.path.realpath(p)
        if rp not in seen:
            seen.add(rp)
            out.append(p)
    return out

host_files = _resolve_host_files(raw_host_files)
db_files = _dedup_db_files(raw_db_files)

valid_dirs = {inc_prefix}
if out_dir:
    valid_dirs.add(out_dir)

def is_target_include(raw_arg: str) -> bool:
    val = raw_arg.strip()
    if len(val) >= 2 and ((val[0] == '"' and val[-1] == '"') or (val[0] == "'" and val[-1] == "'")):
        val = val[1:-1].strip()
    if "/" not in val:
        return False
    dpart, base = val.rsplit("/", 1)
    dpart = dpart.rstrip("/") or "/"
    if dpart not in valid_dirs:
        return False
    if clean_all and any(ch in base for ch in "*?["):
        return any(fnmatch.fnmatchcase(t, base) for t in targets) or base == "*.conf"
    if clean_all and re.fullmatch(r"[0-9]{6}\.conf", base):
        return True
    return base in targets

def _skip_ws_and_comments(text: str, pos: int) -> int:
    n = len(text)
    while pos < n:
        ch = text[pos]
        if ch in " \t\r\n":
            pos += 1
        elif ch == "#":
            nl = text.find("\n", pos)
            pos = n if nl < 0 else nl + 1
        else:
            break
    return pos

def _read_nginx_token(text: str, pos: int):
    n = len(text)
    if pos >= n:
        return "", pos
    ch = text[pos]
    if ch in ('"', "'"):
        q = ch
        j = pos + 1
        while j < n:
            c = text[j]
            if c == "\\" and j + 1 < n:
                j += 2
                continue
            if c == q:
                return text[pos : j + 1], j + 1
            j += 1
        return text[pos:], n
    j = pos
    while j < n and text[j] not in " \t\r\n;{}#":
        if text[j] == "\\" and j + 1 < n:
            j += 2
            continue
        j += 1
    return text[pos:j], j

# 字符级 Nginx 词法扫描器：严格区分引号字符串、注释与跨行语句边界，绝不误删字符串字面量内的 include 文本，完整支持跨行 include
def strip_includes_from_text(content: str):
    bom_prefix = ""
    if content.startswith("\ufeff"):
        bom_prefix = "\ufeff"
        content = content[1:]
    n = len(content)
    spans_to_remove = []
    removed_snippets = []
    i = 0
    stmt_ready = True

    while i < n:
        ch = content[i]
        if ch in " \t\r\n":
            i += 1
            continue
        if ch == "#":
            nl = content.find("\n", i)
            i = n if nl < 0 else nl + 1
            continue
        if ch in ";{}":
            stmt_ready = True
            i += 1
            continue
        if ch in ('"', "'"):
            _, i = _read_nginx_token(content, i)
            stmt_ready = False
            continue

        tok_start = i
        tok, tok_end = _read_nginx_token(content, i)
        if stmt_ready and tok == "include" and tok_end < n and content[tok_end] in " \t\r\n\"'#":
            arg_pos = _skip_ws_and_comments(content, tok_end)
            if arg_pos < n and content[arg_pos] not in ";{}":
                arg_tok, after_arg = _read_nginx_token(content, arg_pos)
                semi_pos = _skip_ws_and_comments(content, after_arg)
                if arg_tok and semi_pos < n and content[semi_pos] == ";":
                    semi_end = semi_pos + 1
                    if is_target_include(arg_tok):
                        snippet = f"include {arg_tok};"
                        # 若该语句独占一行（或跨多行但首尾无其他指令，仅跟可选行内注释），整行连同缩进与换行一并移除
                        ls = content.rfind("\n", 0, tok_start)
                        line_head = 0 if ls < 0 else ls + 1
                        only_indent_before = all(c in " \t" for c in content[line_head:tok_start])
                        k = semi_end
                        while k < n and content[k] in " \t":
                            k += 1
                        if k < n and content[k] == "#":
                            nl2 = content.find("\n", k)
                            k = n if nl2 < 0 else nl2
                        eol_end = k
                        if eol_end < n and content[eol_end] == "\r":
                            eol_end += 1
                        if eol_end < n and content[eol_end] == "\n":
                            eol_end += 1
                        only_comment_or_eol_after = (k == n) or (k < n and content[k] in "\r\n")
                        if only_indent_before and only_comment_or_eol_after:
                            spans_to_remove.append((line_head, eol_end))
                        else:
                            end_trim = semi_end
                            while end_trim < n and content[end_trim] in " \t":
                                end_trim += 1
                            spans_to_remove.append((tok_start, end_trim))
                        removed_snippets.append(snippet)
                    i = semi_end
                    stmt_ready = True
                    continue
        i = tok_end if tok_end > tok_start else tok_start + 1
        stmt_ready = False

    if not spans_to_remove:
        return bom_prefix + content, 0, []

    pieces = []
    prev = 0
    for s, e in spans_to_remove:
        if s < prev:
            s = prev
        if s > prev:
            pieces.append(content[prev:s])
        prev = max(prev, e)
    if prev < n:
        pieces.append(content[prev:])
    return bom_prefix + "".join(pieces), len(spans_to_remove), removed_snippets

manifest_path = bak_dir / "manifest.json"
manifest = []

def flush_manifest():
    tmp_mf = bak_dir / "manifest.json.tmp"
    tmp_mf.write_text(json.dumps(manifest, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp_mf, manifest_path)

total_cleaned = 0
host_cleaned = 0
db_cleaned = 0
modified_files = []
file_counts = {}

ALLOWED_TABLES = ("proxy_host", "redirection_host", "dead_host", "stream")

try:
    for idx, fpath_s in enumerate(host_files):
        fpath = Path(fpath_s)
        if not fpath.is_file():
            continue
        raw_text = fpath.read_text(encoding="utf-8", errors="surrogateescape")
        new_text, cnt, removed_snips = strip_includes_from_text(raw_text)
        if cnt <= 0 or new_text == raw_text:
            continue
        removed_entries = []
        raw_lines_list = raw_text.splitlines()
        search_from = 0
        for rs in removed_snips:
            found_lno = -1
            for li in range(search_from, len(raw_lines_list)):
                if rs.rstrip(";") in raw_lines_list[li]:
                    found_lno = li
                    search_from = li + 1
                    break
            removed_entries.append({"snippet": rs, "line": found_lno})
        st = fpath.stat()
        st_mode = st.st_mode & 0o7777
        st_uid = st.st_uid
        st_gid = st.st_gid
        bak_path = bak_dir / f"host_{idx}.bak"
        shutil.copy2(fpath, bak_path)
        new_bytes = new_text.encode("utf-8", errors="surrogateescape")
        manifest.append({
            "kind": "file",
            "bak": str(bak_path),
            "dst": str(fpath),
            "new_sha256": hashlib.sha256(new_bytes).hexdigest(),
            "removed_snippets": removed_snips,
            "removed_entries": removed_entries,
            "uid": st_uid,
            "gid": st_gid,
            "mode": st_mode,
        })
        flush_manifest()
        tmp_name = ""
        try:
            with tempfile.NamedTemporaryFile(
                "wb",
                dir=str(fpath.parent),
                prefix=f".{fpath.name}.tmp.",
                delete=False,
            ) as tf:
                tf.write(new_bytes)
                tmp_name = tf.name
            os.chmod(tmp_name, st_mode)
            try:
                os.chown(tmp_name, st_uid, st_gid)
            except PermissionError:
                pass
            os.replace(tmp_name, fpath)
        except Exception:
            if tmp_name:
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
            raise
        host_cleaned += cnt
        total_cleaned += cnt
        file_counts[os.path.realpath(fpath)] = cnt
        modified_files.append(str(fpath))

    for d_idx, dpath_s in enumerate(db_files):
        dpath = Path(dpath_s)
        if dpath.is_symlink() or not dpath.is_file():
            continue
        conn = sqlite3.connect(str(dpath), timeout=15.0, isolation_level=None)
        try:
            cur = conn.cursor()
            existing_tables = {
                r[0]
                for r in cur.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('proxy_host','redirection_host','dead_host','stream')"
                ).fetchall()
            }
            # 校验数据库确实为 NPM 数据库（必须含带 id 与 advanced_config 列的 proxy_host 表）
            if "proxy_host" not in existing_tables:
                continue
            ph_cols = {r[1] for r in cur.execute("PRAGMA table_info(proxy_host)").fetchall()}
            if "id" not in ph_cols or "advanced_config" not in ph_cols:
                continue

            table_meta = {}
            need_write = False
            for tbl in ALLOWED_TABLES:
                if tbl not in existing_tables:
                    continue
                cols = {r[1] for r in cur.execute(f"PRAGMA table_info({tbl})").fetchall()}
                if "id" not in cols or "advanced_config" not in cols:
                    continue
                has_loc_col = ("locations" in cols)
                table_meta[tbl] = has_loc_col
                if not need_write:
                    if has_loc_col:
                        rows = cur.execute(
                            f"SELECT id, advanced_config, locations FROM {tbl} WHERE (advanced_config IS NOT NULL AND advanced_config LIKE '%include%') OR (locations IS NOT NULL AND locations LIKE '%include%')"
                        ).fetchall()
                    else:
                        rows = cur.execute(
                            f"SELECT id, advanced_config FROM {tbl} WHERE advanced_config IS NOT NULL AND advanced_config LIKE '%include%'"
                        ).fetchall()
                    for row in rows:
                        adv = row[1]
                        if isinstance(adv, str):
                            new_adv, c, _ = strip_includes_from_text(adv)
                            if c > 0 and new_adv != adv:
                                need_write = True
                                break
                        if has_loc_col and len(row) > 2 and isinstance(row[2], str) and "include" in row[2]:
                            try:
                                locs = json.loads(row[2])
                                if isinstance(locs, list):
                                    for loc in locs:
                                        if isinstance(loc, dict) and isinstance(loc.get("advanced_config"), str):
                                            na, lc, _ = strip_includes_from_text(loc["advanced_config"])
                                            if lc > 0 and na != loc["advanced_config"]:
                                                need_write = True
                                                break
                                if need_write:
                                    break
                            except Exception:
                                pass

            if not need_write:
                continue

            in_tx = False
            changed_rows = []
            try:
                conn.execute("BEGIN IMMEDIATE")
                in_tx = True
                for tbl, has_loc_col in table_meta.items():
                    if has_loc_col:
                        rows = cur.execute(
                            f"SELECT id, advanced_config, locations FROM {tbl} WHERE (advanced_config IS NOT NULL AND advanced_config LIKE '%include%') OR (locations IS NOT NULL AND locations LIKE '%include%')"
                        ).fetchall()
                    else:
                        rows = cur.execute(
                            f"SELECT id, advanced_config FROM {tbl} WHERE advanced_config IS NOT NULL AND advanced_config LIKE '%include%'"
                        ).fetchall()
                    for row in rows:
                        row_id = row[0]
                        adv = row[1] if isinstance(row[1], str) else ""
                        new_adv, c_adv, snips_adv = strip_includes_from_text(adv) if adv else ("", 0, [])
                        adv_changed = (c_adv > 0 and new_adv != adv)

                        loc_changed = False
                        c_loc_total = 0
                        old_loc_str = ""
                        new_loc_str = ""
                        loc_removed_map = {}
                        if has_loc_col and len(row) > 2 and isinstance(row[2], str) and "include" in row[2]:
                            old_loc_str = row[2]
                            try:
                                locs = json.loads(old_loc_str)
                                if isinstance(locs, list):
                                    for l_idx, loc in enumerate(locs):
                                        if isinstance(loc, dict) and isinstance(loc.get("advanced_config"), str):
                                            na, lc, l_snips = strip_includes_from_text(loc["advanced_config"])
                                            if lc > 0 and na != loc["advanced_config"]:
                                                loc["advanced_config"] = na
                                                c_loc_total += lc
                                                loc_removed_map[str(l_idx)] = l_snips
                                                loc_changed = True
                                    if loc_changed:
                                        new_loc_str = json.dumps(locs, ensure_ascii=False)
                            except Exception:
                                loc_changed = False

                        if adv_changed or loc_changed:
                            if loc_changed:
                                cur.execute(
                                    f"UPDATE {tbl} SET advanced_config = ?, locations = ? WHERE id = ?",
                                    (new_adv if adv_changed else adv, new_loc_str, row_id),
                                )
                            else:
                                cur.execute(
                                    f"UPDATE {tbl} SET advanced_config = ? WHERE id = ?",
                                    (new_adv, row_id),
                                )
                            changed_rows.append({
                                "table": tbl,
                                "id": row_id,
                                "adv_changed": adv_changed,
                                "old": adv,
                                "new": new_adv if adv_changed else adv,
                                "removed_snippets": snips_adv,
                                "loc_changed": loc_changed,
                                "old_loc": old_loc_str,
                                "new_loc": new_loc_str,
                                "loc_removed": loc_removed_map,
                                "count": (c_adv if adv_changed else 0) + c_loc_total,
                            })
                if changed_rows:
                    manifest.append({
                        "kind": "sqlite",
                        "dst": str(dpath),
                        "rows": changed_rows,
                    })
                    flush_manifest()
                    conn.execute("COMMIT")
                    in_tx = False
                else:
                    conn.execute("ROLLBACK")
                    in_tx = False
            except Exception:
                if in_tx:
                    try:
                        conn.execute("ROLLBACK")
                    except Exception:
                        pass
                raise

            if changed_rows:
                for r in changed_rows:
                    c = r["count"]
                    tbl = r["table"]
                    row_id = r["id"]
                    db_cleaned += c
                    cands = [os.path.realpath(dpath.parent / "nginx" / tbl / f"{row_id}.conf")]
                    if tbl == "proxy_host" and env_ph_dir:
                        cands.append(os.path.realpath(Path(env_ph_dir) / f"{row_id}.conf"))
                    already = max((file_counts.get(cp, 0) for cp in cands), default=0)
                    if c > already:
                        total_cleaned += (c - already)
                modified_files.append(str(dpath))
        finally:
            conn.close()

    flush_manifest()
    print(json.dumps({
        "ok": True,
        "cleaned": total_cleaned,
        "host_cleaned": host_cleaned,
        "db_cleaned": db_cleaned,
        "any_changed": len(manifest) > 0,
        "files": modified_files,
    }, ensure_ascii=False))
except Exception as exc:
    flush_manifest()
    print(json.dumps({
        "ok": False,
        "error": f"{type(exc).__name__}: {exc}",
    }, ensure_ascii=False))
    sys.exit(1)
PY
    )" || py_rc=$?

    if [ "$py_rc" -ne 0 ]; then
        local py_err=""
        py_err="$(printf '%s' "$py_out" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("error",""))' 2>/dev/null || true)"
        if ! _rollback_npm_include_manifest "$bak_dir" 2>/dev/null; then
            local saved_inc_bak=""
            saved_inc_bak="$(_persist_failed_npm_backup "$bak_dir" || true)"
            [ -n "$saved_inc_bak" ] && log_err "回滚站点配置异常，备份已保留于 ${saved_inc_bak}"
        fi
        rm -rf -- "$bak_dir" 2>/dev/null || true
        log_err "清理站点 include 引用失败${py_err:+ (${py_err})}"
        return 1
    fi

    local parsed_meta="" cleaned_cnt="0" host_cnt="0" db_cnt="0" any_changed="0"
    parsed_meta="$(
        SETIP_PY_OUT="$py_out" python3 - <<'PY' 2>/dev/null || printf '0\t0\t0\t0\n'
import json, os
d = json.loads(os.environ.get("SETIP_PY_OUT", "{}"))
print("%d\t%d\t%d\t%d" % (
    int(d.get("cleaned", 0)),
    int(d.get("host_cleaned", 0)),
    int(d.get("db_cleaned", 0)),
    1 if d.get("any_changed") else 0,
))
for f in d.get("files", []):
    print(f)
PY
    )"
    local first_meta_line="${parsed_meta%%$'\n'*}"
    IFS=$'\t' read -r cleaned_cnt host_cnt db_cnt any_changed <<< "$first_meta_line"
    [ -n "$cleaned_cnt" ] || cleaned_cnt="0"
    [ -n "$host_cnt" ] || host_cnt="0"
    [ -n "$db_cnt" ] || db_cnt="0"
    [ -n "$any_changed" ] || any_changed="0"
    NPM_LAST_CLEANED_INCLUDES_COUNT="$cleaned_cnt"
    # shellcheck disable=SC2034
    NPM_LAST_CLEANED_HOST_INCLUDES_COUNT="$host_cnt"
    # shellcheck disable=SC2034
    NPM_LAST_CLEANED_DB_INCLUDES_COUNT="$db_cnt"
    if [[ "$parsed_meta" == *$'\n'* ]]; then
        mapfile -t NPM_LAST_CLEANED_HOST_FILES <<< "${parsed_meta#*$'\n'}"
    else
        NPM_LAST_CLEANED_HOST_FILES=()
    fi

    if [ "$any_changed" -eq 1 ] || [ "$cleaned_cnt" -gt 0 ]; then
        log_ok "已从 ${#NPM_LAST_CLEANED_HOST_FILES[@]} 处站点配置/数据库自动移除 ${cleaned_cnt} 处 GeoIP include 引用"
        if [ "$do_reload" -eq 1 ]; then
            local rel_rc=0
            _reload_effective_npm_nginx "$runtime" "$container" "$out_dir" "$inc_prefix" 0 || rel_rc=$?
            if [ "$rel_rc" -eq 0 ]; then
                # shellcheck disable=SC2034
                NPM_LAST_DEPLOY_RELOADED=1
            else
                if ! _rollback_npm_include_manifest "$bak_dir" 2>/dev/null; then
                    local saved_rel_bak=""
                    saved_rel_bak="$(_persist_failed_npm_backup "$bak_dir" || true)"
                    [ -n "$saved_rel_bak" ] && log_err "回滚站点配置异常，备份已保留于 ${saved_rel_bak}"
                fi
                NPM_LAST_CLEANED_INCLUDES_COUNT=0
                # shellcheck disable=SC2034
                NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
                # shellcheck disable=SC2034
                NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
                NPM_LAST_CLEANED_HOST_FILES=()
                rm -rf -- "$bak_dir" 2>/dev/null || true
                log_err "移除 include 后 Nginx 校验或重载失败，已自动回滚站点配置与数据库"
                return 1
            fi
        fi
    fi

    rm -rf -- "$bak_dir" 2>/dev/null || true
    return 0
}

# ==================== NPM 引用清单 ====================
show_npm_cheatsheet() {
    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local out_dir="$_EFF_NPM_OUT_DIR"
    local inc_prefix="$_EFF_NPM_INCLUDE_PREFIX"

    # 单次扫描全部 NPM/Nginx 站点配置，获取每个 .conf 被引用的站点数量与配置文件名
    local -A ref_counts=()
    local -A ref_files=()
    local -A ref_paths_raw=()
    local -A known_geoip_confs=()
    known_geoip_confs[china.conf]=1
    known_geoip_confs[cn.conf]=1
    known_geoip_confs[allow.conf]=1
    known_geoip_confs[cloudflare-realip.conf]=1
    local p_item p_short
    for p_item in "${PROVINCE_LIST[@]}"; do
        IFS='|' read -r _ _ _ p_short <<< "$p_item"
        known_geoip_confs["${p_short}.conf"]=1
    done

    local ref_tmp=""
    if ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX" 2>/dev/null)"; then
        CLEANUP_DIRS+=("$ref_tmp")
        _collect_proxy_host_refs_to_file "$ref_tmp" "$out_dir" "$runtime" "$container" "$inc_prefix"
        local ref_base ref_path ref_file_name ref_cur
        while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
            [ -z "${ref_base:-}" ] && continue
            [ -z "${ref_path:-}" ] && continue
            [[ "$ref_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
            case $'\n'"${ref_paths_raw[$ref_base]:-}"$'\n' in
                *$'\n'"${ref_path}"$'\n'*) continue ;;
            esac
            if [ -n "${ref_paths_raw[$ref_base]:-}" ]; then
                ref_paths_raw[$ref_base]="${ref_paths_raw[$ref_base]}"$'\n'"${ref_path}"
            else
                ref_paths_raw[$ref_base]="$ref_path"
            fi
            ref_cur="${ref_counts[$ref_base]:-0}"
            ref_counts[$ref_base]=$((ref_cur + 1))
            ref_file_name="$(basename "$ref_path")"
            if [ -n "${ref_files[$ref_base]:-}" ]; then
                ref_files[$ref_base]="${ref_files[$ref_base]}, ${ref_file_name}"
            else
                ref_files[$ref_base]="$ref_file_name"
            fi
        done < "$ref_tmp"
        rm -f -- "$ref_tmp"
    fi

    local has_pending=0
    local fname suffix ref_n

    printf '\n%s--- NPM 引用清单 ---%s\n' "$C_CYAN" "$C_RESET"
    if [ "$ENABLE_NPM" != "yes" ]; then
        printf '%sNPM: 已关闭（预览）%s\n' "$C_YELLOW" "$C_RESET"
    elif module_is_dirty npm; then
        printf '%s状态: 待应用%s\n' "$C_YELLOW" "$C_RESET"
    fi

    printf '%s[内置规则]%s\n' "$C_BOLD" "$C_RESET"
    local builtin_item builtin_name builtin_desc builtin_pad
    for builtin_item in "china|   |中国大陆" "cn|      |中国含港澳台"; do
        IFS='|' read -r builtin_name builtin_pad builtin_desc <<< "$builtin_item"
        fname="${builtin_name}.conf"
        suffix=""
        if [ ! -f "${out_dir%/}/${fname}" ]; then
            suffix="${suffix} [待生成]"
            has_pending=1
        fi
        ref_n="${ref_counts[$fname]:-0}"
        if [ "$ref_n" -gt 0 ]; then
            suffix="${suffix} (${ref_n} 个站点)"
        fi
        printf '  include %s/%s;%s # %s%s\n' "${inc_prefix%/}" "$fname" "$builtin_pad" "$builtin_desc" "$suffix"
    done
    printf '\n'

    local r codes target r_state has_custom=0 max_custom_len=10
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target r_state || continue
        if ! is_port_target "$target"; then
            fname="${target}.conf"
            if [ "${#fname}" -gt "$max_custom_len" ]; then
                max_custom_len="${#fname}"
            fi
        fi
    done

    local custom_pad_len custom_pad
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target r_state || continue
        if ! is_port_target "$target"; then
            if [ "$has_custom" -eq 0 ]; then
                printf '%s[自定义组]%s\n' "$C_BOLD" "$C_RESET"
                has_custom=1
            fi
            fname="${target}.conf"
            if [[ "$fname" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                known_geoip_confs[$fname]=1
            fi
            suffix=""
            if [ "$r_state" = "off" ]; then
                suffix=" [停用]"
            elif [ ! -f "${out_dir%/}/${fname}" ]; then
                suffix=" [待生成]"
                has_pending=1
            fi
            ref_n=0
            if [[ "$fname" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                ref_n="${ref_counts[$fname]:-0}"
            fi
            if [ "$ref_n" -gt 0 ]; then
                suffix="${suffix} (${ref_n} 个站点)"
            fi
            custom_pad_len=$((max_custom_len - ${#fname} + 3))
            printf -v custom_pad '%*s' "$custom_pad_len" ''
            printf '  include %s/%s;%s # %s%s\n' "${inc_prefix%/}" "$fname" "$custom_pad" "$(format_regions_display "$codes")" "$suffix"
        fi
    done
    if [ "$has_custom" -eq 1 ]; then
        printf '\n'
    fi

    if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        printf '%s[单省规则]%s\n' "$C_BOLD" "$C_RESET"
        local item name short
        local prov_has_extra=0
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ _ _ short <<< "$item"
            fname="${short}.conf"
            if [ ! -f "${out_dir%/}/${fname}" ] || [ "${ref_counts[$fname]:-0}" -gt 0 ]; then
                prov_has_extra=1
            fi
        done

        if [ "$prov_has_extra" -eq 0 ]; then
            local count=0
            for item in "${PROVINCE_LIST[@]}"; do
                IFS='|' read -r _ _ name short <<< "$item"
                printf '  include %s/%s.conf; # %s' "${inc_prefix%/}" "$short" "$name"
                count=$((count + 1))
                if [ $((count % 2)) -eq 0 ]; then
                    printf '\n'
                else
                    if [ "$short" = "nm" ] || [ "$short" = "hl" ]; then
                        printf '   '
                    else
                        printf '     '
                    fi
                fi
            done
            if [ $((count % 2)) -ne 0 ]; then
                printf '\n'
            fi
        else
            for item in "${PROVINCE_LIST[@]}"; do
                IFS='|' read -r _ _ name short <<< "$item"
                fname="${short}.conf"
                suffix=""
                if [ ! -f "${out_dir%/}/${fname}" ]; then
                    suffix="${suffix} [待生成]"
                    has_pending=1
                fi
                ref_n="${ref_counts[$fname]:-0}"
                if [ "$ref_n" -gt 0 ]; then
                    suffix="${suffix} (${ref_n} 个站点)"
                fi
                printf '  include %s/%s;    # %s%s\n' "${inc_prefix%/}" "$fname" "$name" "$suffix"
            done
        fi
        printf '\n'
    else
        printf '单省规则: 已关闭\n\n'
    fi

    # 汇总当前被站点引用的 GeoIP .conf（过滤非 GeoIP 的 Nginx 公共 include）
    if [ "${#ref_counts[@]}" -gt 0 ]; then
        local -a matched_ref_keys=()
        local k
        for k in "${!ref_counts[@]}"; do
            if [ -n "${known_geoip_confs[$k]:-}" ] || [[ "$k" =~ ^[0-9]{6}\.conf$ ]] || _is_managed_geoip_conf "${out_dir%/}/${k}"; then
                matched_ref_keys+=("$k")
            fi
        done
        if [ "${#matched_ref_keys[@]}" -gt 0 ]; then
            local -a sorted_ref_keys=()
            mapfile -t sorted_ref_keys < <(printf '%s\n' "${matched_ref_keys[@]}" | LC_ALL=C sort)
            printf '%s[站点引用]%s\n' "$C_BOLD" "$C_RESET"
            for k in "${sorted_ref_keys[@]}"; do
                printf '  %s <- %s (%d 个站点)\n' "$k" "${ref_files[$k]:-}" "${ref_counts[$k]:-0}"
            done
            printf '\n'
        fi
    fi

    printf '规则目录: %s（映射: %s）\n' "$out_dir" "$inc_prefix"
    if [ "$has_pending" -eq 1 ]; then
        printf '%s待生成规则需应用后写入磁盘%s\n' "$C_YELLOW" "$C_RESET"
    fi
}

# ==================== 内部展示、缓存与检测辅助 ====================
_BANNER_CLIENT_IP_CHECKED=0
_BANNER_CACHED_CLIENT_IP=""
_BANNER_CACHED_CLIENT_PROV=""
_BANNER_CLIENT_PROV_KEY=""
_BANNER_DIRTY_MODS=""
_BANNER_DIRTY_VALID=0

_reset_ui_banner_caches() {
    _BANNER_CLIENT_IP_CHECKED=0
    _BANNER_CACHED_CLIENT_IP=""
    _BANNER_CACHED_CLIENT_PROV=""
    _BANNER_CLIENT_PROV_KEY=""
    _BANNER_DIRTY_MODS=""
    _BANNER_DIRTY_VALID=0
}

_ui_warm_ssh_ports() {
    if declare -F ensure_ssh_ports_cached >/dev/null 2>&1; then
        ensure_ssh_ports_cached
    elif [ -z "${CACHED_SSH_PORTS:-}" ]; then
        CACHED_SSH_PORTS="$(detect_ssh_ports 2>/dev/null || printf '22')"
        [ -n "$CACHED_SSH_PORTS" ] || CACHED_SSH_PORTS="22"
    fi
}

_ui_save_config() {
    if ! _acquire_setip_lock; then
        set_last_notice err "获取配置锁超时，保存已取消"
        return 1
    fi
    if [ -f "$CONF_FILE" ] && [ -n "${LOADED_CONF_DIGEST:-}" ]; then
        local disk_digest=""
        disk_digest="$(_file_sha256_or_empty "$CONF_FILE")"
        if [ -n "$disk_digest" ] && [ "$disk_digest" != "$LOADED_CONF_DIGEST" ]; then
            load_config || true
            _release_setip_lock
            _BANNER_DIRTY_VALID=0
            set_last_notice warn "配置文件已被外部进程更新，已重新加载最新配置，请确认后重试刚才的操作"
            return 1
        fi
    fi
    if save_config; then
        _release_setip_lock
        _BANNER_DIRTY_VALID=0
        return 0
    fi
    _release_setip_lock
    set_last_notice err "保存配置失败: ${CONF_FILE}"
    return 1
}

pause_if_tty() {
    if [ -t 0 ]; then
        printf '\n按回车键继续... '
        read -r _ || true
    fi
}

_flush_last_notice() {
    if [ -n "${LAST_NOTICE:-}" ]; then
        case "${LAST_NOTICE_LEVEL:-info}" in
            ok)   log_ok "$LAST_NOTICE" ;;
            warn) log_warn "$LAST_NOTICE" ;;
            err)  log_err "$LAST_NOTICE" ;;
            *)    log_info "$LAST_NOTICE" ;;
        esac
        LAST_NOTICE=""
        LAST_NOTICE_LEVEL=""
    fi
}

_ensure_cached_legacy_out() {
    if [ "${CACHED_LEGACY_CHECKED:-0}" -eq 0 ]; then
        CACHED_LEGACY_OUT="$(detect_legacy_items 2>/dev/null || true)"
        CACHED_LEGACY_CHECKED=1
    fi
}

_detect_client_ip_for_banner() {
    local ssh_conn="${SSH_CONNECTION:-}"
    local ssh_cli="${SSH_CLIENT:-}"
    local env_line="" ip=""
    local -a parts=()
    if [ -z "$ssh_conn" ] && [ -z "$ssh_cli" ]; then
        env_line="$(detect_ssh_client_env 2>/dev/null || true)"
        case "$env_line" in
            SSH_CONNECTION=*) ssh_conn="${env_line#SSH_CONNECTION=}" ;;
            SSH_CLIENT=*) ssh_cli="${env_line#SSH_CLIENT=}" ;;
        esac
    fi
    if [ -n "$ssh_conn" ]; then
        read -ra parts <<< "$ssh_conn" || true
        ip="${parts[0]:-}"
    elif [ -n "$ssh_cli" ]; then
        read -ra parts <<< "$ssh_cli" || true
        ip="${parts[0]:-}"
    fi
    if [[ "${ip,,}" == ::ffff:* ]]; then
        ip="${ip:7}"
    fi
    printf '%s' "$ip"
}

_is_ssh_port() {
    local check_port="$1"
    _ui_warm_ssh_ports
    local ssh_ports="${CACHED_SSH_PORTS:-22}" sp
    local -a ssh_arr=()
    read -ra ssh_arr <<< "$ssh_ports"
    for sp in ${ssh_arr[@]+"${ssh_arr[@]}"}; do
        if _ports_overlap "$check_port" "$sp"; then
            return 0
        fi
    done
    return 1
}

_format_ports_with_ssh_tag() {
    local ports_str="$1"
    local ssh_ports="$2"
    local norm_ports=""
    norm_ports="$(normalize_list_input "$ports_str")"
    local -a pts=() ssh_arr=() out=()
    local p sp is_ssh
    read -ra pts <<< "$norm_ports"
    read -ra ssh_arr <<< "$ssh_ports"
    for p in ${pts[@]+"${pts[@]}"}; do
        is_ssh=0
        for sp in ${ssh_arr[@]+"${ssh_arr[@]}"}; do
            if _ports_overlap "$p" "$sp"; then
                is_ssh=1
                break
            fi
        done
        if [ "$is_ssh" -eq 1 ]; then
            out+=("${p}[SSH]")
        else
            out+=("$p")
        fi
    done
    printf '%s' "${out[*]:-}"
}

_get_port_geoip_codes() {
    local check_port="$1"
    local r codes target state norm_target t
    local -a toks=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target state || continue
        [ "$state" = "off" ] && continue
        if is_port_target "$target"; then
            norm_target="$(normalize_list_input "$target")"
            read -ra toks <<< "$norm_target"
            for t in ${toks[@]+"${toks[@]}"}; do
                if _ports_overlap "$t" "$check_port"; then
                    printf '%s' "$codes"
                    return 0
                fi
            done
        fi
    done
    return 1
}

_get_port_geoip_display() {
    local check_port="$1"
    local codes=""
    if codes="$(_get_port_geoip_codes "$check_port")"; then
        format_regions_display "$codes"
        return 0
    fi
    return 1
}

_replace_port_in_fw_rules() {
    local old_port="$1"
    local new_port="$2"
    local i r codes target state norm_target t changed
    local -a toks=() next_toks=()
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        r="${RULES[$i]}"
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target state || continue
        if is_port_target "$target"; then
            norm_target="$(normalize_list_input "$target")"
            read -ra toks <<< "$norm_target"
            next_toks=()
            changed=0
            for t in ${toks[@]+"${toks[@]}"}; do
                if [ "$t" = "$old_port" ]; then
                    next_toks+=("$new_port")
                    changed=1
                else
                    next_toks+=("$t")
                fi
            done
            if [ "$changed" -eq 1 ]; then
                RULES[$i]="$(_format_fw_rule "$codes" "${next_toks[*]}" "$state")"
            fi
        fi
    done
}

_is_local_port_listening() {
    local check_port="$1"
    is_valid_port "$check_port" || return 1
    if ! command -v ss >/dev/null 2>&1; then
        return 1
    fi
    ss -tulnH 2>/dev/null | awk -v p=":${check_port}" '$5 ~ (p "$") { found=1 } END { exit(found ? 0 : 1) }'
}

_is_valid_pf_label() {
    local label="${1:-}"
    [ -n "$label" ] || return 1
    # 拒绝 Shell 元字符：备注名会被写入 geoip.conf，而配置加载器在反转义后会拒绝含 "$(" 或反引号的值，
    # 一旦写入这类字符，之后所有命令都会因“配置文件语法异常”拒绝加载（自锁）
    case "$label" in
        *'|'*|*'$'*|*'`'*|*'"'*|*"'"*|*'\'*|*'{'*|*'}'*|*';'*|*'#'*|*'&'*|*'<'*|*'>'*) return 1 ;;
        *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
        # 显式 ASCII 控制字符范围：不用 [[:cntrl:]]，因为 C locale 下该字符类会匹配 UTF-8 高位字节，
        # 导致中文备注名被误拒（原实现的这个判定依赖运行环境 locale）
        *[$'\001'-$'\037']*|*$'\177'*) return 1 ;;
    esac
    if [[ "$label" =~ ^[[:space:]] ]] || [[ "$label" =~ [[:space:]]$ ]]; then
        return 1
    fi
    return 0
}

_is_valid_proxy_url() {
    local val="${1:-}"
    [ -n "$val" ] || return 0
    if [[ "$val" == -* ]] || [[ "$val" =~ [[:space:][:cntrl:]] ]]; then
        return 1
    fi
    local has_scheme=0 rest="$val"
    if [[ "$val" == *://* ]]; then
        local scheme="${val%%://*}"
        rest="${val#*://}"
        [[ "$scheme" =~ ^[A-Za-z][A-Za-z0-9+.-]*$ ]] || return 1
        has_scheme=1
    fi
    rest="${rest%/}"
    [ -n "$rest" ] || return 1
    local hostport="$rest"
    if [[ "$rest" == *@* ]]; then
        local auth="${rest%@*}"
        hostport="${rest##*@}"
        [ -n "$auth" ] || return 1
        [[ "$auth" == */* ]] && return 1
    fi
    [ -n "$hostport" ] || return 1
    [[ "$hostport" == */* ]] && return 1
    local host="" port=""
    if [[ "$hostport" =~ ^\[([0-9A-Fa-f:.]+)\](:([0-9]+))?$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[3]}"
        [ -n "$host" ] || return 1
        if [ "$has_scheme" -eq 0 ] && [ -z "$port" ]; then
            return 1
        fi
        if [ -n "$port" ]; then
            is_valid_port "$port" || return 1
        fi
        return 0
    fi
    if [[ "$hostport" == *:* ]]; then
        host="${hostport%:*}"
        port="${hostport##*:}"
        [ -n "$host" ] || return 1
        [[ "$host" == *:* ]] && return 1
        [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]] || return 1
        is_valid_port "$port" || return 1
        return 0
    fi
    [ "$has_scheme" -eq 1 ] || return 1
    [[ "$hostport" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]] || return 1
    return 0
}

_validate_pf_tport_for_lport() {
    local lport="$1"
    local tport="$2"
    local l_start=0 l_end=0 t_start=0 t_end=0
    _parse_port_spec_bounds "$lport" l_start l_end || return 1
    if [ "${tport,,}" = "same" ]; then
        return 0
    fi
    if ! is_valid_port_or_range "$tport"; then
        log_err "目标端口无效: ${tport}"
        return 1
    fi
    if [ "$l_start" -eq "$l_end" ]; then
        if ! is_valid_port "$tport"; then
            _parse_port_spec_bounds "$tport" t_start t_end || { log_err "目标端口无效: ${tport}"; return 1; }
            if [ "$t_start" -ne "$t_end" ]; then
                log_err "单端口监听不支持范围目标端口: ${tport}"
                return 1
            fi
        fi
        return 0
    fi
    if is_valid_port "$tport"; then
        return 0
    fi
    _parse_port_spec_bounds "$tport" t_start t_end || { log_err "目标端口无效: ${tport}"; return 1; }
    local l_width=$((l_end - l_start))
    local t_width=$((t_end - t_start))
    if [ "$l_width" -ne "$t_width" ]; then
        log_err "目标端口段宽度 (${tport}) 须与监听端口段 (${lport}) 一致"
        return 1
    fi
    if [ "$l_start" -ne "$t_start" ] && [ "$((l_width + 1))" -gt 256 ]; then
        log_err "偏移端口段跨度不能超过 256 个端口"
        return 1
    fi
    return 0
}

_format_pf_counter_inline() {
    local lport="$1"
    local proto="$2"
    local ctr=""
    if [ -n "${NFT_PF_RULE_COUNTERS["${lport}/${proto}"]:-}" ]; then
        ctr="${NFT_PF_RULE_COUNTERS["${lport}/${proto}"]}"
    elif [ "$proto" = "both" ]; then
        local c_tcp="${NFT_PF_RULE_COUNTERS["${lport}/tcp"]:-}"
        local c_udp="${NFT_PF_RULE_COUNTERS["${lport}/udp"]:-}"
        if [ -n "$c_tcp" ] && [ -n "$c_udp" ]; then
            ctr="TCP ${c_tcp} | UDP ${c_udp}"
        elif [ -n "$c_tcp" ]; then
            ctr="TCP ${c_tcp}"
        elif [ -n "$c_udp" ]; then
            ctr="UDP ${c_udp}"
        fi
    fi
    printf '%s' "$ctr"
}

_format_fw_counter_inline() {
    local target="$1"
    local norm_t="" t="" ctr=""
    norm_t="$(normalize_list_input "$target")"
    local -a toks=() parts=()
    read -ra toks <<< "$norm_t"
    for t in ${toks[@]+"${toks[@]}"}; do
        ctr="${NFT_FW_PORT_COUNTERS[$t]:-}"
        if [ -n "$ctr" ]; then
            if [ "${#toks[@]}" -gt 1 ]; then
                parts+=("${t}:${ctr}")
            else
                parts+=("$ctr")
            fi
        fi
    done
    if [ "${#parts[@]}" -gt 0 ]; then
        local out_str="${parts[0]}" i
        for ((i = 1; i < ${#parts[@]}; i++)); do
            out_str="${out_str}, ${parts[$i]}"
        done
        printf '%s' "$out_str"
    fi
}

# 紧凑省表 + ? 展开全表 + 字段级重试 + q 取消
# 返回码: 0=成功写入 $out_var, 1=用户取消, 2=EOF
_prompt_regions_input() {
    local _pri_out_var="$1"
    local _pri_prompt="$2"
    local _pri_default="${3:-}"
    local _pri_raw="" _pri_parsed="" _pri_rc=0

    print_province_table compact
    while true; do
        _pri_rc=0
        prompt_read _pri_raw "$_pri_prompt" "" 1 || _pri_rc=$?
        if [ "$_pri_rc" -eq 2 ]; then
            return 2
        elif [ "$_pri_rc" -eq 1 ]; then
            return 1
        fi
        if [ "$_pri_raw" = "?" ] || [ "$_pri_raw" = "？" ]; then
            print_province_table full
            continue
        fi
        if [ -z "$_pri_raw" ]; then
            if [ -n "$_pri_default" ]; then
                printf -v "$_pri_out_var" '%s' "$_pri_default"
                return 0
            fi
            log_err "地区不能为空（? 全表，q 取消）"
            continue
        fi
        if _pri_parsed="$(parse_regions_input "$_pri_raw")"; then
            printf -v "$_pri_out_var" '%s' "$_pri_parsed"
            return 0
        fi
    done
}

# 统一原地局部生效助手（返回 0=已生效, 1=生效失败, 2=用户选择暂存）
prompt_apply_modules() {
    local scope="${1:-fw}"
    local label=""
    case "$scope" in
        fw)     label="端口限制" ;;
        pf)     label="端口转发" ;;
        npm)    label="NPM" ;;
        fw+npm) label="端口限制 + NPM" ;;
        pf+fw)  label="端口转发 + 端口限制" ;;
        fw+pf)  label="端口限制 + 端口转发" ;;
        all)    label="全部模块" ;;
        *)      label="$scope" ;;
    esac

    if ! prompt_confirm "立即应用至 ${label}？ [Y/n]: " y; then
        CONFIG_DIRTY=1
        set_last_notice info "配置已保存（待应用）"
        return 2
    fi

    local ok=1
    case "$scope" in
        fw)
            apply_fw_only prefer_cache || ok=0
            ;;
        pf)
            apply_pf_only || ok=0
            ;;
        npm)
            apply_npm_only prefer_cache || ok=0
            ;;
        fw+npm)
            apply_fw_only prefer_cache || ok=0
            if [ "$ENABLE_NPM" = "yes" ]; then
                apply_npm_only prefer_cache || ok=0
            fi
            ;;
        pf+fw)
            apply_pf_only || ok=0
            apply_fw_only prefer_cache || ok=0
            ;;
        fw+pf)
            apply_fw_only prefer_cache || ok=0
            apply_pf_only || ok=0
            ;;
        all)
            apply_all prefer_cache || ok=0
            ;;
        *)
            apply_all prefer_cache || ok=0
            ;;
    esac

    _BANNER_DIRTY_VALID=0
    local rem_dirty=""
    rem_dirty="$(get_dirty_modules 2>/dev/null || true)"
    if [ -z "$rem_dirty" ]; then
        CONFIG_DIRTY=0
    else
        CONFIG_DIRTY=1
    fi

    if [ "$ok" -eq 1 ]; then
        set_last_notice ok "已应用至 ${label}"
        return 0
    fi
    set_last_notice warn "配置已保存，但应用至 ${label} 失败，请在主菜单选 5 重试"
    return 1
}

# ==================== 状态面板与护栏 ====================
print_status_banner() {
    _flush_last_notice

    _ui_warm_ssh_ports
    local ssh_ports="${CACHED_SSH_PORTS:-22}" client_ip="" client_prov="" client_disp=""
    if [ "${_BANNER_CLIENT_IP_CHECKED:-0}" -eq 0 ]; then
        _BANNER_CACHED_CLIENT_IP="$(_detect_client_ip_for_banner)"
        _BANNER_CLIENT_IP_CHECKED=1
    fi
    client_ip="${_BANNER_CACHED_CLIENT_IP:-}"
    if [ -n "$client_ip" ]; then
        local cache_ready=0
        if [ -s "${CACHE_DIR}/china.txt" ]; then
            cache_ready=1
        fi
        local prov_key="${client_ip}|${cache_ready}"
        if [ "$prov_key" != "${_BANNER_CLIENT_PROV_KEY:-}" ]; then
            _BANNER_CLIENT_PROV_KEY="$prov_key"
            _BANNER_CACHED_CLIENT_PROV="$(lookup_ip_province "$client_ip" 2>/dev/null || true)"
        fi
        client_prov="${_BANNER_CACHED_CLIENT_PROV:-}"
        if [ -n "$client_prov" ]; then
            client_disp=" | 来访 IP: ${client_ip} (${client_prov})"
        else
            client_disp=" | 来访 IP: ${client_ip}"
        fi
    fi

    # 单次 nft list tables 快照，供本轮渲染全部状态查询复用
    # shellcheck disable=SC2034
    local _SETIP_NFT_TABLES_SNAPSHOT=""
    # shellcheck disable=SC2034
    local _SETIP_NFT_SNAPSHOT_SET=0
    if command -v nft >/dev/null 2>&1; then
        # shellcheck disable=SC2034
        _SETIP_NFT_TABLES_SNAPSHOT="$(nft list tables 2>/dev/null || true)"
        # shellcheck disable=SC2034
        _SETIP_NFT_SNAPSHOT_SET=1
    fi

    local fw_tbl_loaded=0 pf_tbl_loaded=0
    if _nft_table_exists inet "$NFT_TABLE"; then
        fw_tbl_loaded=1
    fi
    if _nft_table_exists ip "$PF_NFT_TABLE"; then
        pf_tbl_loaded=1
    fi

    local r codes target state labeled_ports active_fw_cnt=0 active_pf_cnt=0
    local -a fw_items=() npm_items=() pf_items=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target state || continue
        if is_port_target "$target"; then
            labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
            if [ "$state" = "off" ]; then
                fw_items+=("${labeled_ports} -> $(format_regions_display "$codes") ${C_DIM}[停用]${C_RESET}")
            else
                active_fw_cnt=$((active_fw_cnt + 1))
                fw_items+=("${labeled_ports} -> $(format_regions_display "$codes")")
            fi
        else
            if [ "$state" = "off" ]; then
                npm_items+=("${target} -> $(format_regions_display "$codes") ${C_DIM}[停用]${C_RESET}")
            else
                npm_items+=("${target} -> $(format_regions_display "$codes")")
            fi
        fi
    done

    local pfr lport thost tport proto label
    for pfr in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        [ -z "${pfr//[[:space:]]/}" ] && continue
        _parse_pf_rule "$pfr" lport thost tport proto label state || continue
        if [ "$state" = "off" ]; then
            pf_items+=("${lport}/${proto} -> ${thost}:${tport} [${label:-pf_${lport}}] ${C_DIM}[停用]${C_RESET}")
        else
            active_pf_cnt=$((active_pf_cnt + 1))
            pf_items+=("${lport}/${proto} -> ${thost}:${tport} [${label:-pf_${lport}}]")
        fi
    done

    local fw_dirty=0 pf_dirty=0 npm_dirty=0
    local -a dirty_list=()
    if module_is_dirty fw; then
        fw_dirty=1
        dirty_list+=("FW")
    fi
    if module_is_dirty pf; then
        pf_dirty=1
        dirty_list+=("PF")
    fi
    if module_is_dirty npm; then
        npm_dirty=1
        dirty_list+=("NPM")
    fi
    _BANNER_DIRTY_MODS="${dirty_list[*]:-}"
    _BANNER_DIRTY_VALID=1

    local fw_badge pf_badge npm_badge fw_pause_rem="" pf_pause_rem=""
    if _is_module_paused fw; then
        fw_pause_rem="$(_get_pause_remaining_str fw 2>/dev/null || true)"
        fw_badge="${C_YELLOW}⏸ 已暂停${C_RESET}${fw_pause_rem:+ (${fw_pause_rem})}"
    elif [ "$ENABLE_FW" != "yes" ]; then
        if [ "$fw_tbl_loaded" -eq 1 ] || [ -f "$RULES_NFT" ]; then
            fw_badge="${C_YELLOW}◐ 待应用${C_RESET}"
        else
            fw_badge="${C_DIM}○ 关闭${C_RESET}"
        fi
    elif [ "$active_fw_cnt" -eq 0 ]; then
        if [ "$fw_tbl_loaded" -eq 1 ] || [ -f "$RULES_NFT" ]; then
            fw_badge="${C_YELLOW}◐ 待应用${C_RESET}"
        else
            fw_badge="${C_DIM}○ 无规则${C_RESET}"
        fi
    elif [ -f "$FW_UNCONFIRMED_FILE" ]; then
        fw_badge="${C_RED}◐ 待应用${C_RESET}"
    elif [ "$fw_tbl_loaded" -eq 1 ] && [ "$fw_dirty" -eq 0 ]; then
        fw_badge="${C_GREEN}● 已生效${C_RESET}"
    else
        fw_badge="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    if _is_module_paused pf; then
        pf_pause_rem="$(_get_pause_remaining_str pf 2>/dev/null || true)"
        pf_badge="${C_YELLOW}⏸ 已暂停${C_RESET}${pf_pause_rem:+ (${pf_pause_rem})}"
    elif [ "$ENABLE_PF" != "yes" ]; then
        if [ "$pf_tbl_loaded" -eq 1 ] || [ -f "$PF_NFT" ]; then
            pf_badge="${C_YELLOW}◐ 待应用${C_RESET}"
        else
            pf_badge="${C_DIM}○ 关闭${C_RESET}"
        fi
    elif [ "$active_pf_cnt" -eq 0 ]; then
        if [ "$pf_tbl_loaded" -eq 1 ] || [ -f "$PF_NFT" ]; then
            pf_badge="${C_YELLOW}◐ 待应用${C_RESET}"
        else
            pf_badge="${C_DIM}○ 无规则${C_RESET}"
        fi
    elif [ "$pf_tbl_loaded" -eq 1 ] && [ "$pf_dirty" -eq 0 ]; then
        pf_badge="${C_GREEN}● 已生效${C_RESET}"
    else
        pf_badge="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    if [ "$ENABLE_NPM" != "yes" ]; then
        npm_badge="${C_DIM}○ 关闭${C_RESET}"
    elif [ -f "${NPM_OUT_DIR%/}/china.conf" ] && [ "$npm_dirty" -eq 0 ]; then
        npm_badge="${C_GREEN}● 已生效${C_RESET}"
    else
        npm_badge="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    printf '\n%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  %ssetip v%s%s\n' "$C_BOLD" "$SETIP_VERSION" "$C_RESET"
    printf '  SSH 端口: %s%s%s%s\n' "$C_YELLOW" "$ssh_ports" "$C_RESET" "$client_disp"
    printf '%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  端口限制 : %s\n' "$fw_badge"
    if [ "${#fw_items[@]}" -gt 0 ]; then
        if [ "${#fw_items[@]}" -eq 1 ]; then
            printf '    规则   : %s\n' "${fw_items[0]}"
        elif [ "${#fw_items[@]}" -eq 2 ]; then
            printf '    规则   : %s ; %s\n' "${fw_items[0]}" "${fw_items[1]}"
        else
            printf '    规则   : %s ; %s ... (共 %d 条)\n' "${fw_items[0]}" "${fw_items[1]}" "${#fw_items[@]}"
        fi
    fi

    printf '  端口转发 : %s\n' "$pf_badge"
    if [ "${#pf_items[@]}" -gt 0 ]; then
        if [ "${#pf_items[@]}" -eq 1 ]; then
            printf '    转发   : %s\n' "${pf_items[0]}"
        elif [ "${#pf_items[@]}" -eq 2 ]; then
            printf '    转发   : %s ; %s\n' "${pf_items[0]}" "${pf_items[1]}"
        else
            printf '    转发   : %s ; %s ... (共 %d 条)\n' "${pf_items[0]}" "${pf_items[1]}" "${#pf_items[@]}"
        fi
    fi

    printf '  NPM 规则 : %s\n' "$npm_badge"
    if [ "${#npm_items[@]}" -gt 0 ]; then
        if [ "${#npm_items[@]}" -eq 1 ]; then
            printf '    自定义 : %s\n' "${npm_items[0]}"
        elif [ "${#npm_items[@]}" -eq 2 ]; then
            printf '    自定义 : %s ; %s\n' "${npm_items[0]}" "${npm_items[1]}"
        else
            printf '    自定义 : %s ; %s ... (共 %d 条)\n' "${npm_items[0]}" "${npm_items[1]}" "${#npm_items[@]}"
        fi
    fi

    if [ -f "$FW_UNCONFIRMED_FILE" ]; then
        printf '  %s[!] 防火墙未确认已回滚，按 r 还原%s\n' "$C_RED" "$C_RESET"
    fi

    _ensure_cached_legacy_out
    if [ -n "${CACHED_LEGACY_OUT:-}" ]; then
        local legacy_cnt=""
        legacy_cnt="$(printf '%s\n' "$CACHED_LEGACY_OUT" | wc -l | tr -d '[:space:]')"
        printf '  %s[!] 检测到 %s 项旧版残留，按 c 清理%s\n' "$C_YELLOW" "$legacy_cnt" "$C_RESET"
    fi
    printf '%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
}

confirm_fw_443_with_npm() {
    local ports_str="$1"
    if [ "$ENABLE_NPM" != "yes" ]; then
        return 0
    fi
    local norm_ports=""
    norm_ports="$(normalize_list_input "$ports_str")"
    local -a pts=()
    local p has_443=0
    read -ra pts <<< "$norm_ports"
    for p in ${pts[@]+"${pts[@]}"}; do
        if _ports_overlap "$p" "443"; then
            has_443=1
            break
        fi
    done
    if [ "$has_443" -eq 0 ]; then
        return 0
    fi
    log_warn "当前已开启 NPM，全局限制 443 会覆盖站点规则"
    if prompt_confirm "仍将 443 加入端口限制？ [y/N]: " n; then
        return 0
    fi
    log_info "已取消保存含 443 的规则"
    return 1
}

# ==================== 1. 端口限制 ====================
_menu_fw_policy() {
    while true; do
        _flush_last_notice
        printf '\n%s--- 防火墙策略 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) IPv6 策略    : %s\n' "$IPV6_MODE"
        printf '  2) 内网放行     : %s\n' "$LOCAL_ALLOW"
        printf '  3) SSH 自动回滚 : %s (%ss)\n' "$ENABLE_SSH_ROLLBACK" "$SSH_ROLLBACK_TIMEOUT"
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-3]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi
        case "$act" in
            1)
                local prev_ipv6="$IPV6_MODE"
                if [ "$IPV6_MODE" = "drop" ]; then
                    IPV6_MODE="ignore"
                else
                    IPV6_MODE="drop"
                fi
                if ! _ui_save_config; then
                    IPV6_MODE="$prev_ipv6"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "IPv6 策略: ${IPV6_MODE}"
                prompt_apply_modules fw || true
                ;;
            2)
                local prev_local="$LOCAL_ALLOW"
                if [ "$LOCAL_ALLOW" = "yes" ]; then
                    LOCAL_ALLOW="no"
                else
                    LOCAL_ALLOW="yes"
                fi
                if ! _ui_save_config; then
                    LOCAL_ALLOW="$prev_local"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "内网放行: ${LOCAL_ALLOW}"
                prompt_apply_modules fw || true
                ;;
            3)
                if [ "$ENABLE_SSH_ROLLBACK" = "yes" ]; then
                    printf 'SSH 自动回滚: 开启 (%ss)\n' "$SSH_ROLLBACK_TIMEOUT"
                    printf '  1) 修改超时秒数\n'
                    printf '  2) 关闭回滚\n'
                    printf '  0) 取消\n'
                    local rb_act=""
                    rc=0
                    prompt_read rb_act "请选择 [1/2/0]: " "" 0 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    fi
                    case "$rb_act" in
                        1)
                            local new_timeout="" prev_timeout="$SSH_ROLLBACK_TIMEOUT"
                            while true; do
                                rc=0
                                prompt_read new_timeout "超时秒数 (15-300，回车保留 ${SSH_ROLLBACK_TIMEOUT}，q 取消): " "$SSH_ROLLBACK_TIMEOUT" 1 || rc=$?
                                if [ "$rc" -eq 2 ]; then
                                    return 0
                                elif [ "$rc" -eq 1 ]; then
                                    set_last_notice info "已取消"
                                    break
                                fi
                                if [[ "$new_timeout" =~ ^[1-9][0-9]{1,2}$ ]] && [ "$new_timeout" -ge 15 ] && [ "$new_timeout" -le 300 ]; then
                                    SSH_ROLLBACK_TIMEOUT="$new_timeout"
                                    if _ui_save_config; then
                                        set_last_notice ok "SSH 回滚超时: ${SSH_ROLLBACK_TIMEOUT}s"
                                    else
                                        SSH_ROLLBACK_TIMEOUT="$prev_timeout"
                                    fi
                                    break
                                fi
                                log_err "超时需在 15-300 之间"
                            done
                            ;;
                        2)
                            ENABLE_SSH_ROLLBACK="no"
                            if _ui_save_config; then
                                set_last_notice ok "SSH 自动回滚: 关闭"
                            else
                                ENABLE_SSH_ROLLBACK="yes"
                            fi
                            ;;
                        0|q|Q)
                            set_last_notice info "已取消"
                            ;;
                        *)
                            set_last_notice warn "无效选项"
                            ;;
                    esac
                else
                    local new_timeout="" prev_timeout="$SSH_ROLLBACK_TIMEOUT"
                    while true; do
                        rc=0
                        prompt_read new_timeout "超时秒数 (15-300，回车默认 ${SSH_ROLLBACK_TIMEOUT}，q 取消): " "$SSH_ROLLBACK_TIMEOUT" 1 || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            set_last_notice info "已取消"
                            break
                        fi
                        if [[ "$new_timeout" =~ ^[1-9][0-9]{1,2}$ ]] && [ "$new_timeout" -ge 15 ] && [ "$new_timeout" -le 300 ]; then
                            SSH_ROLLBACK_TIMEOUT="$new_timeout"
                            ENABLE_SSH_ROLLBACK="yes"
                            if _ui_save_config; then
                                set_last_notice ok "SSH 自动回滚: 开启 (${SSH_ROLLBACK_TIMEOUT}s)"
                            else
                                SSH_ROLLBACK_TIMEOUT="$prev_timeout"
                                ENABLE_SSH_ROLLBACK="no"
                            fi
                            break
                        fi
                        log_err "超时需在 15-300 之间"
                    done
                fi
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

menu_manage_fw() {
    while true; do
        _flush_last_notice
        _ui_warm_ssh_ports
        local ssh_ports="${CACHED_SSH_PORTS:-22}"
        local fw_st="$ENABLE_FW"
        if _is_module_paused fw; then
            fw_st="已暂停"
        fi
        printf '\n%s--- 1. 端口限制 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '开关: %s | SSH: %s%s%s\n' "$fw_st" "$C_YELLOW" "$ssh_ports" "$C_RESET"

        refresh_nft_rule_counters
        local -a fw_indices=()
        local i r codes target state labeled_ports state_tag ctr_disp ctr_tag
        for ((i = 0; i < ${#RULES[@]}; i++)); do
            r="${RULES[$i]}"
            [ -z "${r//[[:space:]]/}" ] && continue
            _parse_fw_rule "$r" codes target state || continue
            if is_port_target "$target"; then
                fw_indices+=("$i")
                labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
                state_tag=""
                ctr_tag=""
                if [ "$state" = "off" ]; then
                    state_tag=" ${C_DIM}[停用]${C_RESET}"
                else
                    ctr_disp="$(_format_fw_counter_inline "$target")"
                    if [ -n "$ctr_disp" ]; then
                        ctr_tag=" ${C_DIM}| ${ctr_disp}${C_RESET}"
                    fi
                fi
                printf '  [%d] %-22s -> %s%s%s\n' "${#fw_indices[@]}" "$labeled_ports" "$(format_regions_display "$codes")" "$state_tag" "$ctr_tag"
            fi
        done
        if [ "${#fw_indices[@]}" -eq 0 ]; then
            printf '  （暂无规则）\n'
        fi

        printf '\n  1) 添加规则\n'
        printf '  2) 修改规则\n'
        printf '  3) 删除规则\n'
        printf '  4) 切换总开关 (当前: %s)\n' "$ENABLE_FW"
        printf '  5) 防火墙策略 (IPv6: %s / 内网: %s / 回滚: %ss)\n' "$IPV6_MODE" "$LOCAL_ALLOW" "$SSH_ROLLBACK_TIMEOUT"
        printf '  6) 启停单条规则\n'
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-6]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi

        case "$act" in
            1)
                local primary_ssh="${ssh_ports%% *}"
                local port_prompt="" port_default=""
                if ! port_exists_in_rules "$primary_ssh"; then
                    port_default="$primary_ssh"
                    port_prompt="端口或端口段（回车选 SSH ${primary_ssh}，如 8096 / 50000-50010，q 取消）: "
                else
                    port_default=""
                    port_prompt="端口或端口段（如 8096 / 80,443 / 50000-50010，q 取消）: "
                fi

                local p_input="" cancelled=0
                local -a p_toks=() p_clean=()
                local pt dup j
                while true; do
                    rc=0
                    prompt_read p_input "$port_prompt" "$port_default" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    p_input="$(normalize_list_input "$p_input")"
                    if ! is_port_target "$p_input"; then
                        log_err "端口格式无效（支持 1-65535 或 START-END）"
                        continue
                    fi
                    p_toks=()
                    p_clean=()
                    dup=0
                    read -ra p_toks <<< "$p_input"
                    for pt in "${p_toks[@]}"; do
                        if port_exists_in_rules "$pt"; then
                            log_err "端口冲突: ${pt}"
                            dup=1
                            break
                        fi
                        for ((j = 0; j < ${#p_clean[@]}; j++)); do
                            if _ports_overlap "$pt" "${p_clean[$j]}"; then
                                log_err "输入端口重复或重叠: ${pt}"
                                dup=1
                                break
                            fi
                        done
                        [ "$dup" -eq 1 ] && break
                        p_clean+=("$pt")
                    done
                    if [ "$dup" -eq 0 ]; then
                        break
                    fi
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local parsed=""
                rc=0
                _prompt_regions_input parsed "允许地区（如 gx / 广西 / 20,17,19 / china，? 全表，q 取消）: " || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                if ! confirm_fw_443_with_npm "${p_clean[*]}"; then
                    set_last_notice info "已取消"
                    continue
                fi

                local -a prev_rules_add=("${RULES[@]+"${RULES[@]}"}")
                local prev_fw_add="$ENABLE_FW"
                RULES+=("$(_format_fw_rule "$parsed" "${p_clean[*]}" "on")")
                ENABLE_FW="yes"
                if ! _ui_save_config; then
                    RULES=("${prev_rules_add[@]+"${prev_rules_add[@]}"}")
                    ENABLE_FW="$prev_fw_add"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已添加: ${p_clean[*]} -> $(format_regions_display "$parsed")"
                prompt_apply_modules fw || true
                ;;
            2)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无可修改的规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "修改规则编号 [1-${#fw_indices[@]}] (q 取消): " "${#fw_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local real_idx="${fw_indices[$((10#$sel - 1))]}"
                _parse_fw_rule "${RULES[$real_idx]}" codes target state

                local new_ports="" cancelled=0
                local -a np_toks=() np_clean=()
                local pt dup j
                while true; do
                    rc=0
                    prompt_read new_ports "新端口（回车保留 ${target}，支持端口段，q 取消）: " "$target" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    new_ports="$(normalize_list_input "$new_ports")"
                    if ! is_port_target "$new_ports"; then
                        log_err "端口格式无效（支持 1-65535 或 START-END）"
                        continue
                    fi
                    np_toks=()
                    np_clean=()
                    dup=0
                    read -ra np_toks <<< "$new_ports"
                    for pt in "${np_toks[@]}"; do
                        if [ "$state" = "on" ] && port_exists_in_rules "$pt" "$real_idx"; then
                            log_err "端口冲突: ${pt}"
                            dup=1
                            break
                        fi
                        for ((j = 0; j < ${#np_clean[@]}; j++)); do
                            if _ports_overlap "$pt" "${np_clean[$j]}"; then
                                log_err "输入端口重复或重叠: ${pt}"
                                dup=1
                                break
                            fi
                        done
                        [ "$dup" -eq 1 ] && break
                        np_clean+=("$pt")
                    done
                    if [ "$dup" -eq 0 ]; then
                        break
                    fi
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local parsed=""
                rc=0
                _prompt_regions_input parsed "新地区（回车保留 $(format_regions_display "$codes")，? 全表，q 取消）: " "$codes" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                if ! confirm_fw_443_with_npm "${np_clean[*]}"; then
                    set_last_notice info "已取消"
                    continue
                fi

                local prev_rule_edit="${RULES[$real_idx]}"
                RULES[$real_idx]="$(_format_fw_rule "$parsed" "${np_clean[*]}" "$state")"
                if ! _ui_save_config; then
                    RULES[$real_idx]="$prev_rule_edit"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已修改: ${np_clean[*]} -> $(format_regions_display "$parsed")"
                prompt_apply_modules fw || true
                ;;
            3)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无可删除的规则"
                    continue
                fi
                local sel_str=""
                rc=0
                prompt_select_indices sel_str "删除规则编号 [1-${#fw_indices[@]}] (支持 1,3 / 1-4 / all，q 取消): " "${#fw_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -ne 0 ] || [ -z "$sel_str" ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local -a sel_nums=() real_del_indices=()
                local s_num real_idx
                read -ra sel_nums <<< "$sel_str"
                for s_num in "${sel_nums[@]}"; do
                    real_idx="${fw_indices[$((10#$s_num - 1))]}"
                    real_del_indices+=("$real_idx")
                    _parse_fw_rule "${RULES[$real_idx]}" codes target state
                    labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
                    printf '  将删除 [%s]: %s -> %s\n' "$s_num" "$labeled_ports" "$(format_regions_display "$codes")"
                done
                if ! prompt_confirm "确认删除以上 ${#real_del_indices[@]} 条规则？ [y/N]: " n; then
                    set_last_notice info "已取消"
                    continue
                fi

                if setip_fw_del_indices_locked "${real_del_indices[*]}" 0; then
                    CONFIG_DIRTY=1
                    log_ok "已删除 ${#real_del_indices[@]} 条规则"
                    prompt_apply_modules fw || true
                else
                    pause_if_tty
                fi
                ;;
            4)
                local prev_enable_fw="$ENABLE_FW"
                if [ "$ENABLE_FW" = "yes" ]; then
                    ENABLE_FW="no"
                else
                    ENABLE_FW="yes"
                fi
                if ! _ui_save_config; then
                    ENABLE_FW="$prev_enable_fw"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "防火墙开关: ${ENABLE_FW}"
                prompt_apply_modules fw || true
                ;;
            5)
                _menu_fw_policy
                ;;
            6)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无可启停的规则"
                    continue
                fi
                local sel_str=""
                rc=0
                prompt_select_indices sel_str "启停规则编号 [1-${#fw_indices[@]}] (支持 1,3 / 1-4 / all，q 取消): " "${#fw_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -ne 0 ] || [ -z "$sel_str" ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local -a sel_nums=() real_tog_indices=()
                local s_num real_idx
                read -ra sel_nums <<< "$sel_str"
                for s_num in "${sel_nums[@]}"; do
                    real_tog_indices+=("${fw_indices[$((10#$s_num - 1))]}")
                done
                if setip_fw_toggle_indices_locked "${real_tog_indices[*]}" "" 0; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules fw || true
                else
                    pause_if_tty
                fi
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

# ==================== 2. 端口转发 ====================
_probe_pf_domain_interactive() {
    local host="$1"
    if is_ipv4_addr "$host"; then
        return 0
    fi
    local probe_out="" probe_rc=0 p_status="" p_val=""
    probe_out="$(probe_pf_host_dns "$host" 2>/dev/null)" || probe_rc=$?
    IFS='|' read -r p_status p_val _ <<< "$probe_out"
    if [ "$probe_rc" -eq 0 ] && [ "$p_status" = "OK" ] && [ -n "$p_val" ]; then
        log_ok "DNS 解析: ${host} -> ${p_val}"
        return 0
    fi
    local err_reason="${p_val:-${probe_out:-DNS 解析失败}}"
    log_warn "域名 ${host} 解析失败: ${err_reason}"
    if prompt_confirm "仍保留该域名并继续？ [y/N]: " n; then
        return 0
    fi
    return 1
}

menu_manage_pf() {
    local -A pf_dns_map=()
    while true; do
        _flush_last_notice
        local pf_st="$ENABLE_PF"
        if _is_module_paused pf; then
            pf_st="已暂停"
        fi
        printf '\n%s--- 2. 端口转发 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '开关: %s | DNS 刷新: %s\n' "$pf_st" "$PF_DNS_CRON"

        pf_dns_map=()
        local dns_tsv="" dk dv
        if [ "${#PF_RULES[@]}" -gt 0 ] && [ -s "$PF_DNS_STATE" ]; then
            dns_tsv="$(read_pf_dns_tsv 0 2>/dev/null || true)"
            if [ -n "$dns_tsv" ]; then
                while IFS=$'\t' read -r dk dv; do
                    if [ -n "$dk" ] && [ -n "$dv" ] && [[ "$dk" =~ ^[a-z0-9._-]+$ ]]; then
                        pf_dns_map[$dk]="$dv"
                    fi
                done <<< "$dns_tsv"
            fi
        fi

        refresh_nft_rule_counters
        local -a pf_indices=()
        local i pfr_entry lport thost tport proto label state geo_disp geo_tag host_disp dom_key state_tag ctr_disp ctr_tag
        for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
            pfr_entry="${PF_RULES[$i]}"
            [ -z "${pfr_entry//[[:space:]]/}" ] && continue
            _parse_pf_rule "$pfr_entry" lport thost tport proto label state || continue
            pf_indices+=("$i")
            if is_ipv4_addr "$thost"; then
                host_disp="${thost}:${tport}"
            else
                dom_key="${thost,,}"
                while [[ "$dom_key" == *. ]]; do
                    dom_key="${dom_key%.}"
                done
                if [[ "$dom_key" =~ ^[a-z0-9._-]+$ ]] && [ -n "${pf_dns_map[$dom_key]:-}" ]; then
                    host_disp="${thost} (${pf_dns_map[$dom_key]}):${tport}"
                else
                    host_disp="${thost} (未解析):${tport}"
                fi
            fi
            if geo_disp="$(_get_port_geoip_display "$lport")"; then
                geo_tag="${C_GREEN}地区: ${geo_disp}${C_RESET}"
            else
                geo_tag="${C_DIM}未限地区${C_RESET}"
            fi
            state_tag=""
            ctr_tag=""
            if [ "$state" = "off" ]; then
                state_tag=" ${C_DIM}[停用]${C_RESET}"
            else
                ctr_disp="$(_format_pf_counter_inline "$lport" "$proto")"
                if [ -n "$ctr_disp" ]; then
                    ctr_tag=" ${C_DIM}| ${ctr_disp}${C_RESET}"
                fi
            fi
            printf '  [%d] %s/%-4s -> %s [%s] | %s%s%s\n' "${#pf_indices[@]}" "$lport" "$proto" "$host_disp" "${label:-pf_${lport}}" "$geo_tag" "$state_tag" "$ctr_tag"
        done
        if [ "${#pf_indices[@]}" -eq 0 ]; then
            printf '  （暂无规则）\n'
        fi

        printf '\n  1) 添加转发规则\n'
        printf '  2) 修改转发规则\n'
        printf '  3) 删除转发规则\n'
        printf '  4) 管理端口地区限制\n'
        printf '  5) 切换总开关 (当前: %s)\n' "$ENABLE_PF"
        printf '  6) 立即刷新域名 DNS\n'
        printf '  7) 启停单条规则\n'
        printf '  8) 域名 DNS 自动刷新: %s\n' "$PF_DNS_CRON"
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-8]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi

        case "$act" in
            1)
                local in_lport="" in_host="" in_tport="" in_proto_sel="" in_proto="tcp" in_label=""
                local cancelled=0

                while true; do
                    rc=0
                    prompt_read in_lport "1) 监听端口或端口段 (如 8096 / 50000-50010，q 取消): " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_port_or_range "$in_lport"; then
                        log_err "监听端口无效（支持 1-65535 或 START-END）"
                        continue
                    fi
                    if pf_port_proto_exists "$in_lport" "tcp" && pf_port_proto_exists "$in_lport" "udp"; then
                        log_err "端口冲突: ${in_lport} 的 TCP 与 UDP 均已占用"
                        continue
                    fi
                    if is_valid_port "$in_lport" && _is_local_port_listening "$in_lport"; then
                        log_warn "本机已有服务监听端口 ${in_lport}"
                        if ! prompt_confirm "仍继续添加转发？ [y/N]: " n; then
                            continue
                        fi
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read in_host "2) 目标 IPv4 或域名（如 emby.example.com / 1.2.3.4，q 取消）: " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_pf_host "$in_host"; then
                        log_err "目标地址无效（不支持 127.0.0.0/8 与 0.0.0.0）"
                        continue
                    fi
                    if ! _probe_pf_domain_interactive "$in_host"; then
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local tport_default="$in_lport"
                local tport_prompt="3) 目标端口 [回车默认 ${in_lport}，q 取消]: "
                if [[ "$in_lport" == *-* ]]; then
                    tport_default="same"
                    tport_prompt="3) 目标端口或范围 [回车默认 same，q 取消]: "
                fi
                while true; do
                    rc=0
                    prompt_read in_tport "$tport_prompt" "$tport_default" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! _validate_pf_tport_for_lport "$in_lport" "$in_tport"; then
                        continue
                    fi
                    [ "${in_tport,,}" = "same" ] && in_tport="same"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read in_proto_sel "4) 协议 [1=TCP(默认) 2=UDP 3=TCP+UDP] (q 取消): " "1" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    case "${in_proto_sel,,}" in
                        1|tcp) in_proto="tcp" ;;
                        2|udp) in_proto="udp" ;;
                        3|both|tcp+udp) in_proto="both" ;;
                        *)
                            log_err "协议无效（请输入 1 / 2 / 3）"
                            continue
                            ;;
                    esac
                    if [ "${SETIP_FORCE:-0}" != "1" ] && { [ "$in_proto" = "tcp" ] || [ "$in_proto" = "both" ]; } && _is_ssh_port "$in_lport"; then
                        log_err "禁止转发当前 SSH 端口: ${in_lport}/${in_proto}"
                        continue
                    fi
                    if pf_port_proto_exists "$in_lport" "$in_proto"; then
                        log_err "协议冲突: ${in_lport}/${in_proto}"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read in_label "5) 备注名（回车默认 pf_${in_lport}，q 取消）: " "pf_${in_lport}" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! _is_valid_pf_label "$in_label"; then
                        log_err "备注名不能包含 | 或首尾空白"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local -a prev_pf_add=("${PF_RULES[@]+"${PF_RULES[@]}"}")
                local prev_enable_pf_add="$ENABLE_PF"
                PF_RULES+=("$(_format_pf_rule "$in_lport" "$in_host" "$in_tport" "$in_proto" "$in_label" "on")")
                ENABLE_PF="yes"
                if ! _ui_save_config; then
                    PF_RULES=("${prev_pf_add[@]+"${prev_pf_add[@]}"}")
                    ENABLE_PF="$prev_enable_pf_add"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已添加: ${in_lport}/${in_proto} -> ${in_host}:${in_tport} [${in_label}]"

                local linked_fw=0
                if ! port_exists_in_rules "$in_lport"; then
                    if prompt_confirm "是否限制转发端口 ${in_lport} 访问地区？ [y/N]: " n; then
                        local parsed=""
                        rc=0
                        _prompt_regions_input parsed "允许地区（如 gx / 20,17,19 / china，? 全表，q 取消）: " || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 0 ]; then
                            if confirm_fw_443_with_npm "$in_lport"; then
                                local -a prev_fw_link=("${RULES[@]+"${RULES[@]}"}")
                                local prev_en_fw_link="$ENABLE_FW"
                                RULES+=("$(_format_fw_rule "$parsed" "$in_lport" "on")")
                                ENABLE_FW="yes"
                                if _ui_save_config; then
                                    CONFIG_DIRTY=1
                                    linked_fw=1
                                    log_ok "已联动限制: ${in_lport} -> $(format_regions_display "$parsed")"
                                else
                                    RULES=("${prev_fw_link[@]+"${prev_fw_link[@]}"}")
                                    ENABLE_FW="$prev_en_fw_link"
                                fi
                            fi
                        fi
                    fi
                fi

                if [ "$linked_fw" -eq 1 ]; then
                    prompt_apply_modules "pf+fw" || true
                else
                    prompt_apply_modules "pf" || true
                fi
                ;;
            2)
                if [ "${#pf_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无可修改的规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "修改规则编号 [1-${#pf_indices[@]}] (q 取消): " "${#pf_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local real_idx="${pf_indices[$((10#$sel - 1))]}"
                _parse_pf_rule "${PF_RULES[$real_idx]}" lport thost tport proto label state

                local new_lport="" new_host="" new_tport="" new_proto_sel="" new_proto="$proto" new_label=""
                local cancelled=0

                while true; do
                    rc=0
                    prompt_read new_lport "1) 新监听端口（回车保留 ${lport}，q 取消）: " "$lport" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_port_or_range "$new_lport"; then
                        log_err "监听端口无效（支持 1-65535 或 START-END）"
                        continue
                    fi
                    if [ "$state" = "on" ] && pf_port_proto_exists "$new_lport" "tcp" "$real_idx" && pf_port_proto_exists "$new_lport" "udp" "$real_idx"; then
                        log_err "端口冲突: ${new_lport} 已被占用"
                        continue
                    fi
                    if [ "$new_lport" != "$lport" ] && is_valid_port "$new_lport" && _is_local_port_listening "$new_lport"; then
                        log_warn "本机已有服务监听端口 ${new_lport}"
                        if ! prompt_confirm "仍继续修改为该端口？ [y/N]: " n; then
                            continue
                        fi
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read new_host "2) 新目标地址（回车保留 ${thost}，q 取消）: " "$thost" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_pf_host "$new_host"; then
                        log_err "目标地址无效（不支持 127.0.0.0/8 与 0.0.0.0）"
                        continue
                    fi
                    if ! is_ipv4_addr "$new_host"; then
                        local probe_key="${new_host,,}"
                        while [[ "$probe_key" == *. ]]; do
                            probe_key="${probe_key%.}"
                        done
                        local has_cached_dns=0
                        if [[ "$probe_key" =~ ^[a-z0-9._-]+$ ]] && [ -n "${pf_dns_map[$probe_key]:-}" ]; then
                            has_cached_dns=1
                        fi
                        if [ "${new_host,,}" != "${thost,,}" ] || [ "$has_cached_dns" -eq 0 ]; then
                            if ! _probe_pf_domain_interactive "$new_host"; then
                                continue
                            fi
                        fi
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local def_tport="$tport"
                if [[ "$new_lport" == *-* ]] && ! _validate_pf_tport_for_lport "$new_lport" "$def_tport" >/dev/null 2>&1; then
                    def_tport="same"
                elif [[ "$new_lport" != *-* ]] && [[ "$def_tport" == *-* || "$def_tport" == "same" ]]; then
                    def_tport="$new_lport"
                fi
                while true; do
                    rc=0
                    prompt_read new_tport "3) 新目标端口（回车保留 ${def_tport}，q 取消）: " "$def_tport" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! _validate_pf_tport_for_lport "$new_lport" "$new_tport"; then
                        continue
                    fi
                    [ "${new_tport,,}" = "same" ] && new_tport="same"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read new_proto_sel "4) 新协议 [1=TCP 2=UDP 3=TCP+UDP]（回车保留 ${proto}，q 取消）: " "$proto" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    case "${new_proto_sel,,}" in
                        1|tcp) new_proto="tcp" ;;
                        2|udp) new_proto="udp" ;;
                        3|both|tcp+udp) new_proto="both" ;;
                        *)
                            log_err "协议无效（请输入 1 / 2 / 3）"
                            continue
                            ;;
                    esac
                    if [ "${SETIP_FORCE:-0}" != "1" ] && { [ "$new_proto" = "tcp" ] || [ "$new_proto" = "both" ]; } && _is_ssh_port "$new_lport"; then
                        log_err "禁止转发当前 SSH 端口: ${new_lport}/${new_proto}"
                        continue
                    fi
                    if [ "$state" = "on" ] && pf_port_proto_exists "$new_lport" "$new_proto" "$real_idx"; then
                        log_err "协议冲突: ${new_lport}/${new_proto}"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local def_label="${label:-pf_${new_lport}}"
                if [ "$label" = "pf_${lport}" ]; then
                    def_label="pf_${new_lport}"
                fi
                while true; do
                    rc=0
                    prompt_read new_label "5) 新备注名（回车保留 ${def_label}，q 取消）: " "$def_label" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! _is_valid_pf_label "$new_label"; then
                        log_err "备注名不能包含 | 或首尾空白"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local prev_pf_edit="${PF_RULES[$real_idx]}"
                PF_RULES[$real_idx]="$(_format_pf_rule "$new_lport" "$new_host" "$new_tport" "$new_proto" "$new_label" "$state")"
                if ! _ui_save_config; then
                    PF_RULES[$real_idx]="$prev_pf_edit"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已修改: ${new_lport}/${new_proto} -> ${new_host}:${new_tport} [${new_label}]"

                local fw_touched=0
                if [ "$new_lport" != "$lport" ] && port_exists_in_rules "$lport"; then
                    if port_exists_in_rules "$new_lport"; then
                        log_warn "新端口 ${new_lport} 已有地区限制，原端口 ${lport} 保留不变"
                    elif pf_port_exists "$lport"; then
                        local orig_codes=""
                        orig_codes="$(_get_port_geoip_codes "$lport" || true)"
                        if [ -n "$orig_codes" ] && prompt_confirm "原端口 ${lport} 仍有其他转发规则，是否为新端口 ${new_lport} 复制地区限制？ [Y/n]: " y; then
                            if confirm_fw_443_with_npm "$new_lport"; then
                                local -a prev_fw_copy=("${RULES[@]+"${RULES[@]}"}")
                                RULES+=("$(_format_fw_rule "$orig_codes" "$new_lport" "on")")
                                if _ui_save_config; then
                                    fw_touched=1
                                    log_ok "已为 ${new_lport} 添加地区限制"
                                else
                                    RULES=("${prev_fw_copy[@]+"${prev_fw_copy[@]}"}")
                                fi
                            fi
                        fi
                    else
                        if prompt_confirm "是否将原端口 ${lport} 的地区限制迁移至 ${new_lport}？ [Y/n]: " y; then
                            if confirm_fw_443_with_npm "$new_lport"; then
                                local -a prev_fw_mig=("${RULES[@]+"${RULES[@]}"}")
                                _replace_port_in_fw_rules "$lport" "$new_lport"
                                if _ui_save_config; then
                                    fw_touched=1
                                    log_ok "已将地区限制迁移至 ${new_lport}"
                                else
                                    RULES=("${prev_fw_mig[@]+"${prev_fw_mig[@]}"}")
                                fi
                            fi
                        fi
                    fi
                fi

                if [ "$fw_touched" -eq 1 ]; then
                    prompt_apply_modules "pf+fw" || true
                else
                    prompt_apply_modules "pf" || true
                fi
                ;;
            3)
                if [ "${#pf_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无可删除的规则"
                    continue
                fi
                local sel_str=""
                rc=0
                prompt_select_indices sel_str "删除规则编号 [1-${#pf_indices[@]}] (支持 1,3 / 1-4 / all，q 取消): " "${#pf_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -ne 0 ] || [ -z "$sel_str" ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local -a sel_nums=() real_del_indices=() del_lports=()
                local s_num real_idx del_lport del_thost del_tport del_proto del_label del_state
                read -ra sel_nums <<< "$sel_str"
                for s_num in "${sel_nums[@]}"; do
                    real_idx="${pf_indices[$((10#$s_num - 1))]}"
                    real_del_indices+=("$real_idx")
                    _parse_pf_rule "${PF_RULES[$real_idx]}" del_lport del_thost del_tport del_proto del_label del_state
                    del_lports+=("$del_lport")
                    printf '  将删除 [%s]: %s/%s -> %s:%s [%s]%s\n' "$s_num" "$del_lport" "$del_proto" "$del_thost" "$del_tport" "${del_label:-pf_${del_lport}}" "$([ "$del_state" = "off" ] && printf ' [停用]' || true)"
                done
                if ! prompt_confirm "确认删除以上 ${#real_del_indices[@]} 条转发规则？ [y/N]: " n; then
                    set_last_notice info "已取消"
                    continue
                fi

                if ! setip_pf_del_indices_locked "${real_del_indices[*]}" 0; then
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已删除 ${#real_del_indices[@]} 条转发规则"

                local fw_touched=0 dlp=""
                local -A seen_dlp=()
                for dlp in "${del_lports[@]}"; do
                    [ -n "${seen_dlp[$dlp]:-}" ] && continue
                    seen_dlp[$dlp]=1
                    if port_exists_in_rules "$dlp" && ! pf_port_exists "$dlp"; then
                        if prompt_confirm "是否同步移除端口 ${dlp} 的地区限制？ [y/N]: " n; then
                            local -a prev_fw_rm=("${RULES[@]+"${RULES[@]}"}")
                            remove_port_from_fw_rules "$dlp" || true
                            if _ui_save_config; then
                                fw_touched=1
                                log_ok "已移除端口 ${dlp} 的地区限制"
                            else
                                RULES=("${prev_fw_rm[@]+"${prev_fw_rm[@]}"}")
                            fi
                        fi
                    fi
                done

                if [ "$fw_touched" -eq 1 ]; then
                    prompt_apply_modules "pf+fw" || true
                else
                    prompt_apply_modules "pf" || true
                fi
                ;;
            4)
                if [ "${#pf_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无转发规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "选择转发规则编号 [1-${#pf_indices[@]}] (q 取消): " "${#pf_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local real_idx="${pf_indices[$((10#$sel - 1))]}"
                local target_lport="" cur_geo="" same_port_cnt=0 chk_lp=""
                _parse_pf_rule "${PF_RULES[$real_idx]}" target_lport _ _ _ _ _
                for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                    [ -z "${PF_RULES[$i]//[[:space:]]/}" ] && continue
                    _parse_pf_rule "${PF_RULES[$i]}" chk_lp _ _ _ _ _ || continue
                    if [ "$chk_lp" = "$target_lport" ]; then
                        same_port_cnt=$((same_port_cnt + 1))
                    fi
                done
                if [ "$same_port_cnt" -gt 1 ]; then
                    log_info "端口 ${target_lport} 共有 ${same_port_cnt} 条转发规则，地区限制将作用于全部同端口规则"
                fi

                if cur_geo="$(_get_port_geoip_display "$target_lport")"; then
                    printf '端口 %s 当前地区限制: %s\n' "$target_lport" "$cur_geo"
                    printf '  1) 修改地区\n'
                    printf '  2) 移除限制\n'
                    printf '  0) 取消\n'
                    local g_act=""
                    rc=0
                    prompt_read g_act "请选择 [1/2/0]: " "" 0 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    fi
                    case "$g_act" in
                        1)
                            local parsed=""
                            rc=0
                            _prompt_regions_input parsed "允许访问端口 ${target_lport} 的地区（? 全表，q 取消）: " || rc=$?
                            if [ "$rc" -eq 2 ]; then
                                return 0
                            elif [ "$rc" -eq 1 ]; then
                                set_last_notice info "已取消"
                                continue
                            fi
                            if ! confirm_fw_443_with_npm "$target_lport"; then
                                set_last_notice info "已取消"
                                continue
                            fi
                            local -a prev_fw_g1=("${RULES[@]+"${RULES[@]}"}")
                            local prev_en_fw_g1="$ENABLE_FW"
                            remove_port_from_fw_rules "$target_lport" || true
                            RULES+=("$(_format_fw_rule "$parsed" "$target_lport" "on")")
                            ENABLE_FW="yes"
                            if ! _ui_save_config; then
                                RULES=("${prev_fw_g1[@]+"${prev_fw_g1[@]}"}")
                                ENABLE_FW="$prev_en_fw_g1"
                                continue
                            fi
                            CONFIG_DIRTY=1
                            log_ok "已更新端口 ${target_lport} 地区限制: $(format_regions_display "$parsed")"
                            prompt_apply_modules fw || true
                            ;;
                        2)
                            if ! prompt_confirm "确认移除端口 ${target_lport} 的地区限制？ [y/N]: " n; then
                                set_last_notice info "已取消"
                                continue
                            fi
                            local -a prev_fw_g2=("${RULES[@]+"${RULES[@]}"}")
                            remove_port_from_fw_rules "$target_lport" || true
                            if ! _ui_save_config; then
                                RULES=("${prev_fw_g2[@]+"${prev_fw_g2[@]}"}")
                                continue
                            fi
                            CONFIG_DIRTY=1
                            log_ok "已移除端口 ${target_lport} 的地区限制"
                            prompt_apply_modules fw || true
                            ;;
                        0|q|Q)
                            set_last_notice info "已取消"
                            ;;
                        *)
                            set_last_notice warn "无效选项"
                            ;;
                    esac
                else
                    local parsed=""
                    rc=0
                    _prompt_regions_input parsed "允许访问端口 ${target_lport} 的地区（如 gx / 20,17,19 / china，? 全表，q 取消）: " || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        set_last_notice info "已取消"
                        continue
                    fi
                    if ! confirm_fw_443_with_npm "$target_lport"; then
                        set_last_notice info "已取消"
                        continue
                    fi
                    local -a prev_fw_ga=("${RULES[@]+"${RULES[@]}"}")
                    local prev_en_fw_ga="$ENABLE_FW"
                    RULES+=("$(_format_fw_rule "$parsed" "$target_lport" "on")")
                    ENABLE_FW="yes"
                    if ! _ui_save_config; then
                        RULES=("${prev_fw_ga[@]+"${prev_fw_ga[@]}"}")
                        ENABLE_FW="$prev_en_fw_ga"
                        continue
                    fi
                    CONFIG_DIRTY=1
                    log_ok "已为端口 ${target_lport} 添加地区限制: $(format_regions_display "$parsed")"
                    prompt_apply_modules fw || true
                fi
                ;;
            5)
                local prev_en_pf="$ENABLE_PF"
                if [ "$ENABLE_PF" = "yes" ]; then
                    ENABLE_PF="no"
                else
                    ENABLE_PF="yes"
                fi
                if ! _ui_save_config; then
                    ENABLE_PF="$prev_en_pf"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "端口转发开关: ${ENABLE_PF}"
                prompt_apply_modules pf || true
                ;;
            6)
                refresh_pf_dns || true
                pause_if_tty
                ;;
            7)
                if [ "${#pf_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无可启停的规则"
                    continue
                fi
                local sel_str=""
                rc=0
                prompt_select_indices sel_str "启停规则编号 [1-${#pf_indices[@]}] (支持 1,3 / 1-4 / all，q 取消): " "${#pf_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -ne 0 ] || [ -z "$sel_str" ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local -a sel_nums=() real_tog_indices=()
                local s_num
                read -ra sel_nums <<< "$sel_str"
                for s_num in "${sel_nums[@]}"; do
                    real_tog_indices+=("${pf_indices[$((10#$s_num - 1))]}")
                done
                if setip_pf_toggle_indices_locked "${real_tog_indices[*]}" "" 0; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules pf || true
                else
                    pause_if_tty
                fi
                ;;
            8)
                local prev_pf_cron="$PF_DNS_CRON"
                if [ "$PF_DNS_CRON" = "yes" ]; then
                    PF_DNS_CRON="no"
                else
                    PF_DNS_CRON="yes"
                fi
                if ! _ui_save_config; then
                    PF_DNS_CRON="$prev_pf_cron"
                    continue
                fi
                if sync_cron; then
                    set_last_notice ok "域名 DNS 自动刷新: ${PF_DNS_CRON}"
                else
                    PF_DNS_CRON="$prev_pf_cron"
                    save_config || true
                    set_last_notice err "同步定时任务失败，已回滚为 ${PF_DNS_CRON}"
                fi
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

# ==================== 3. NPM 规则 ====================
_ui_sync_npm_if_auto() {
    if [ "$ENABLE_NPM" != "yes" ] && [ "$NPM_RUNTIME" = "auto" ]; then
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ] && [ -n "$DETECTED_NPM_OUT_DIR" ]; then
            NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
            NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
            NPM_OUT_DIR="$DETECTED_NPM_OUT_DIR"
            if [ -n "$DETECTED_NPM_INCLUDE_PREFIX" ]; then
                NPM_INCLUDE_PREFIX="$DETECTED_NPM_INCLUDE_PREFIX"
            fi
        fi
    fi
}

menu_manage_npm() {
    while true; do
        _flush_last_notice
        local ct_disp="${NPM_CONTAINER:-无}"
        if [ "$NPM_RUNTIME" = "native" ]; then
            ct_disp="无"
        fi
        printf '\n%s--- 3. NPM 规则 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '开关: %s | 方式: %s (%s) | 全 34 省: %s\n' "$ENABLE_NPM" "$NPM_RUNTIME" "$ct_disp" "$NPM_ALL_PROVINCES"
        printf '目录: %s (前缀: %s)\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX"
        if port_exists_in_rules "443"; then
            printf '443 : %s防火墙全局限制%s\n' "$C_YELLOW" "$C_RESET"
        else
            printf '443 : %sNPM 按站点%s\n' "$C_GREEN" "$C_RESET"
        fi

        local -a npm_indices=()
        local i r codes target state state_tag
        for ((i = 0; i < ${#RULES[@]}; i++)); do
            r="${RULES[$i]}"
            [ -z "${r//[[:space:]]/}" ] && continue
            _parse_fw_rule "$r" codes target state || continue
            if ! is_port_target "$target"; then
                npm_indices+=("$i")
                state_tag=""
                if [ "$state" = "off" ]; then
                    state_tag=" ${C_DIM}[停用]${C_RESET}"
                fi
                printf '  [%d] %s.conf -> %s%s\n' "${#npm_indices[@]}" "$target" "$(format_regions_display "$codes")" "$state_tag"
            fi
        done
        if [ "${#npm_indices[@]}" -eq 0 ]; then
            printf '  （暂无自定义组）\n'
        fi

        printf '\n  1) 切换 NPM 开关 (当前: %s)\n' "$ENABLE_NPM"
        printf '  2) 自动检测或修改目录\n'
        printf '  3) 配置 443 限制策略\n'
        printf '  4) 添加/修改自定义组\n'
        printf '  5) 删除自定义组\n'
        printf '  6) 查看引用清单\n'
        printf '  7) 切换全 34 省生成 (当前: %s)\n' "$NPM_ALL_PROVINCES"
        printf '  8) 启停自定义组\n'
        printf '  9) 清理站点 include\n'
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-9]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi

        case "$act" in
            1)
                if [ "$ENABLE_NPM" = "yes" ]; then
                    ENABLE_NPM="no"
                    if ! _ui_save_config; then
                        ENABLE_NPM="yes"
                        continue
                    fi
                    local npm_off_hash=""
                    npm_off_hash="$(compute_module_hash npm 2>/dev/null || true)"
                    if [ -n "$npm_off_hash" ]; then
                        write_applied_state_field "APPLIED_NPM_HASH" "$npm_off_hash" || true
                    fi
                    set_last_notice ok "NPM 开关: no（已有 .conf 已保留）"
                else
                    local prev_rt_1="$NPM_RUNTIME" prev_ct_1="$NPM_CONTAINER" prev_dir_1="$NPM_OUT_DIR" prev_pre_1="$NPM_INCLUDE_PREFIX"
                    ENABLE_NPM="yes"
                    detect_npm
                    if [ "$DETECTED_NPM_FOUND" = "yes" ] && [ -n "$DETECTED_NPM_OUT_DIR" ]; then
                        local det_pre="${DETECTED_NPM_INCLUDE_PREFIX:-/data/geoip}"
                        if [ "$NPM_RUNTIME" = "auto" ] && [ "$DETECTED_NPM_OUT_DIR" = "$NPM_OUT_DIR" ]; then
                            NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
                            NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
                            NPM_INCLUDE_PREFIX="$det_pre"
                        elif [ "$DETECTED_NPM_OUT_DIR" != "$NPM_OUT_DIR" ] \
                            || [ "$DETECTED_NPM_RUNTIME" != "$NPM_RUNTIME" ] \
                            || [ "$DETECTED_NPM_CONTAINER" != "$NPM_CONTAINER" ] \
                            || [ "$det_pre" != "$NPM_INCLUDE_PREFIX" ]; then
                            log_info "检测到 NPM: ${DETECTED_NPM_RUNTIME}${DETECTED_NPM_CONTAINER:+:${DETECTED_NPM_CONTAINER}} -> ${DETECTED_NPM_OUT_DIR}"
                            if prompt_confirm "采用检测到的 NPM 配置？ [Y/n]: " y; then
                                NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
                                NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
                                NPM_OUT_DIR="$DETECTED_NPM_OUT_DIR"
                                NPM_INCLUDE_PREFIX="$det_pre"
                            fi
                        fi
                    fi
                    if ! _ui_save_config; then
                        ENABLE_NPM="no"
                        NPM_RUNTIME="$prev_rt_1"
                        NPM_CONTAINER="$prev_ct_1"
                        NPM_OUT_DIR="$prev_dir_1"
                        NPM_INCLUDE_PREFIX="$prev_pre_1"
                        continue
                    fi
                    CONFIG_DIRTY=1
                    log_ok "NPM 开关: yes"
                    prompt_apply_modules npm || true
                fi
                ;;
            2)
                print_npm_detection
                if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
                    if prompt_confirm "采用检测结果？ [Y/n]: " y; then
                        local prev_rt_2a="$NPM_RUNTIME" prev_ct_2a="$NPM_CONTAINER" prev_dir_2a="$NPM_OUT_DIR" prev_pre_2a="$NPM_INCLUDE_PREFIX" prev_en_2a="$ENABLE_NPM"
                        NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
                        NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
                        NPM_OUT_DIR="$DETECTED_NPM_OUT_DIR"
                        NPM_INCLUDE_PREFIX="$DETECTED_NPM_INCLUDE_PREFIX"
                        ENABLE_NPM="yes"
                        if ! _ui_save_config; then
                            NPM_RUNTIME="$prev_rt_2a"
                            NPM_CONTAINER="$prev_ct_2a"
                            NPM_OUT_DIR="$prev_dir_2a"
                            NPM_INCLUDE_PREFIX="$prev_pre_2a"
                            ENABLE_NPM="$prev_en_2a"
                            continue
                        fi
                        CONFIG_DIRTY=1
                        log_ok "已保存 NPM 配置"
                        prompt_apply_modules npm || true
                        continue
                    fi
                fi

                local new_rt="$NPM_RUNTIME" new_ct="$NPM_CONTAINER" new_dir="$NPM_OUT_DIR" new_pre="$NPM_INCLUDE_PREFIX"
                local in_rt="" in_ct="" in_dir="" in_pre="" cand_dir="" cand_pre="" cancelled=0

                while true; do
                    rc=0
                    prompt_read in_rt "运行方式 [docker/podman/native/auto] (回车保留 ${NPM_RUNTIME}，q 取消): " "$NPM_RUNTIME" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    in_rt="${in_rt,,}"
                    if ! validate_npm_runtime "$in_rt"; then
                        log_err "无效运行方式: ${in_rt}"
                        continue
                    fi
                    new_rt="$in_rt"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                if [ "$new_rt" = "native" ]; then
                    new_ct=""
                else
                    local def_ct="$new_ct"
                    if { [ "$new_rt" = "docker" ] || [ "$new_rt" = "podman" ]; } && [ -z "$def_ct" ]; then
                        def_ct="npm"
                    fi
                    while true; do
                        rc=0
                        prompt_read in_ct "容器名称 (回车使用 ${def_ct:-无}，q 取消): " "$def_ct" 1 || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            cancelled=1
                            break
                        fi
                        if [ -n "$in_ct" ]; then
                            if ! validate_npm_container "$in_ct" "$new_rt"; then
                                log_err "容器名称无效: ${in_ct}"
                                continue
                            fi
                            new_ct="$in_ct"
                        elif [ "$new_rt" = "docker" ] || [ "$new_rt" = "podman" ]; then
                            log_err "容器名称不能为空"
                            continue
                        fi
                        break
                    done
                    if [ "$cancelled" -eq 1 ]; then
                        set_last_notice info "已取消"
                        continue
                    fi
                fi

                while true; do
                    rc=0
                    prompt_read in_dir "宿主机输出目录 (回车保留 ${NPM_OUT_DIR}，q 取消): " "$NPM_OUT_DIR" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    cand_dir="$(strip_trailing_slash "$in_dir")"
                    if ! validate_npm_out_dir "$cand_dir"; then
                        log_err "输出目录无效或受保护: ${cand_dir}"
                        continue
                    fi
                    new_dir="$cand_dir"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local def_pre="$NPM_INCLUDE_PREFIX"
                local clean_old_dir="" clean_old_pre=""
                clean_old_dir="$(strip_trailing_slash "$NPM_OUT_DIR")"
                clean_old_pre="$(strip_trailing_slash "$NPM_INCLUDE_PREFIX")"
                if { [ "$new_rt" = "docker" ] || [ "$new_rt" = "podman" ]; } \
                    && { [ "$NPM_RUNTIME" = "native" ] || [ "$clean_old_pre" = "$clean_old_dir" ]; } \
                    && [ "$clean_old_dir" != "/data/geoip" ]; then
                    def_pre="/data/geoip"
                elif [ "$new_rt" = "native" ] && [ "$clean_old_pre" = "/data/geoip" ] && [ "$new_dir" != "/data/geoip" ]; then
                    def_pre="$new_dir"
                fi

                while true; do
                    rc=0
                    prompt_read in_pre "include 前缀 (回车使用 ${def_pre}，q 取消): " "$def_pre" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    cand_pre="$(strip_trailing_slash "$in_pre")"
                    if ! validate_include_prefix "$cand_pre"; then
                        log_err "include 前缀无效: ${cand_pre}"
                        continue
                    fi
                    new_pre="$cand_pre"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local prev_rt_2m="$NPM_RUNTIME" prev_ct_2m="$NPM_CONTAINER" prev_dir_2m="$NPM_OUT_DIR" prev_pre_2m="$NPM_INCLUDE_PREFIX" prev_en_2m="$ENABLE_NPM"
                NPM_RUNTIME="$new_rt"
                NPM_CONTAINER="$new_ct"
                NPM_OUT_DIR="$new_dir"
                NPM_INCLUDE_PREFIX="$new_pre"
                ENABLE_NPM="yes"
                if ! _ui_save_config; then
                    NPM_RUNTIME="$prev_rt_2m"
                    NPM_CONTAINER="$prev_ct_2m"
                    NPM_OUT_DIR="$prev_dir_2m"
                    NPM_INCLUDE_PREFIX="$prev_pre_2m"
                    ENABLE_NPM="$prev_en_2m"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已保存 NPM 配置"
                prompt_apply_modules npm || true
                ;;
            3)
                printf '\n443 限制策略:\n'
                printf '  1) NPM 按站点（放行 443）\n'
                printf '  2) 防火墙全局限制 443\n'
                printf '  0) 取消\n'
                local m443=""
                rc=0
                prompt_read m443 "请选择 [1/2/0]: " "" 0 || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                fi
                case "$m443" in
                    1)
                        local had_443=0
                        if port_exists_in_rules "443"; then
                            had_443=1
                        fi
                        local -a prev_rules_443a=("${RULES[@]+"${RULES[@]}"}")
                        local prev_en_npm_443a="$ENABLE_NPM" prev_rt_443a="$NPM_RUNTIME" prev_ct_443a="$NPM_CONTAINER" prev_dir_443a="$NPM_OUT_DIR" prev_pre_443a="$NPM_INCLUDE_PREFIX"
                        _ui_sync_npm_if_auto
                        remove_port_from_fw_rules "443" || true
                        ENABLE_NPM="yes"
                        if ! _ui_save_config; then
                            RULES=("${prev_rules_443a[@]+"${prev_rules_443a[@]}"}")
                            ENABLE_NPM="$prev_en_npm_443a"
                            NPM_RUNTIME="$prev_rt_443a"
                            NPM_CONTAINER="$prev_ct_443a"
                            NPM_OUT_DIR="$prev_dir_443a"
                            NPM_INCLUDE_PREFIX="$prev_pre_443a"
                            continue
                        fi
                        CONFIG_DIRTY=1
                        log_ok "已切换为 NPM 按站点模式"
                        if [ "$had_443" -eq 1 ]; then
                            prompt_apply_modules "fw+npm" || true
                        else
                            prompt_apply_modules "npm" || true
                        fi
                        ;;
                    2)
                        local p443=""
                        rc=0
                        _prompt_regions_input p443 "允许访问 443 的地区（如 china / gx,hb，? 全表，q 取消）: " || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            set_last_notice info "已取消"
                            continue
                        fi
                        local -a prev_rules_443b=("${RULES[@]+"${RULES[@]}"}")
                        local prev_en_fw_443b="$ENABLE_FW"
                        remove_port_from_fw_rules "443" || true
                        RULES+=("$(_format_fw_rule "$p443" "443" "on")")
                        ENABLE_FW="yes"
                        if ! _ui_save_config; then
                            RULES=("${prev_rules_443b[@]+"${prev_rules_443b[@]}"}")
                            ENABLE_FW="$prev_en_fw_443b"
                            continue
                        fi
                        CONFIG_DIRTY=1
                        log_ok "已配置防火墙全局 443 限制: $(format_regions_display "$p443")"
                        prompt_apply_modules fw || true
                        ;;
                    0|q|Q)
                        set_last_notice info "已取消"
                        ;;
                    *)
                        set_last_notice warn "无效选项"
                        ;;
                esac
                ;;
            4)
                local parsed="" suggested="" gname=""
                rc=0
                _prompt_regions_input parsed "合并地区（如 20,17,19 / gx,hb,gd / 广西,湖北,广东，? 全表，q 取消）: " || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local prev_rt_4="$NPM_RUNTIME" prev_ct_4="$NPM_CONTAINER" prev_dir_4="$NPM_OUT_DIR" prev_pre_4="$NPM_INCLUDE_PREFIX"
                _ui_sync_npm_if_auto

                if [[ "$parsed" != *","* ]]; then
                    if [ "$parsed" = "china" ] || [ "$parsed" = "cn" ]; then
                        log_info "内置规则已存在:"
                        printf '  include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$parsed"
                        if ! prompt_confirm "仍新建自定义别名？ [y/N]: " n; then
                            NPM_RUNTIME="$prev_rt_4"
                            NPM_CONTAINER="$prev_ct_4"
                            NPM_OUT_DIR="$prev_dir_4"
                            NPM_INCLUDE_PREFIX="$prev_pre_4"
                            continue
                        fi
                    elif [ "$NPM_ALL_PROVINCES" = "yes" ]; then
                        log_info "单省规则已自动生成:"
                        printf '  include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$parsed"
                        if ! prompt_confirm "仍新建自定义别名？ [y/N]: " n; then
                            NPM_RUNTIME="$prev_rt_4"
                            NPM_CONTAINER="$prev_ct_4"
                            NPM_OUT_DIR="$prev_dir_4"
                            NPM_INCLUDE_PREFIX="$prev_pre_4"
                            continue
                        fi
                    else
                        log_warn "全 34 省未开启，需新建自定义组才会生成 ${parsed}.conf"
                        if ! prompt_confirm "继续新建自定义组？ [Y/n]: " y; then
                            NPM_RUNTIME="$prev_rt_4"
                            NPM_CONTAINER="$prev_ct_4"
                            NPM_OUT_DIR="$prev_dir_4"
                            NPM_INCLUDE_PREFIX="$prev_pre_4"
                            continue
                        fi
                    fi
                fi

                suggested="$(suggest_group_name "$parsed")"
                if ! is_valid_npm_group_name "$suggested"; then
                    suggested="custom_${suggested}"
                fi

                local cancelled=0
                while true; do
                    rc=0
                    prompt_read gname "自定义组名（回车默认 ${suggested}，q 取消）: " "$suggested" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        NPM_RUNTIME="$prev_rt_4"
                        NPM_CONTAINER="$prev_ct_4"
                        NPM_OUT_DIR="$prev_dir_4"
                        NPM_INCLUDE_PREFIX="$prev_pre_4"
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_npm_group_name "$gname"; then
                        log_err "组名 '${gname}' 无效"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    NPM_RUNTIME="$prev_rt_4"
                    NPM_CONTAINER="$prev_ct_4"
                    NPM_OUT_DIR="$prev_dir_4"
                    NPM_INCLUDE_PREFIX="$prev_pre_4"
                    set_last_notice info "已取消"
                    continue
                fi

                local -a prev_rules_4=("${RULES[@]+"${RULES[@]}"}")
                local prev_en_npm_4="$ENABLE_NPM"

                local updated=0 _c _t _s
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    [ -z "${RULES[$i]//[[:space:]]/}" ] && continue
                    _parse_fw_rule "${RULES[$i]}" _c _t _s || continue
                    if ! is_port_target "$_t" && [ "${_t,,}" = "${gname,,}" ]; then
                        RULES[$i]="$(_format_fw_rule "$parsed" "$gname" "on")"
                        updated=1
                        break
                    fi
                done
                if [ "$updated" -eq 0 ]; then
                    RULES+=("$(_format_fw_rule "$parsed" "$gname" "on")")
                fi
                ENABLE_NPM="yes"
                if ! _ui_save_config; then
                    RULES=("${prev_rules_4[@]+"${prev_rules_4[@]}"}")
                    ENABLE_NPM="$prev_en_npm_4"
                    NPM_RUNTIME="$prev_rt_4"
                    NPM_CONTAINER="$prev_ct_4"
                    NPM_OUT_DIR="$prev_dir_4"
                    NPM_INCLUDE_PREFIX="$prev_pre_4"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已保存: ${gname}.conf -> $(format_regions_display "$parsed")"

                local npm_apply_rc=0
                prompt_apply_modules npm || npm_apply_rc=$?
                if [ "$npm_apply_rc" -eq 0 ]; then
                    printf '  include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$gname"
                fi
                ;;
            5)
                if [ "${#npm_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无自定义组"
                    continue
                fi
                local sel_str=""
                rc=0
                prompt_select_indices sel_str "删除自定义组编号 [1-${#npm_indices[@]}] (支持 1,3 / 1-4 / all，q 取消): " "${#npm_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -ne 0 ] || [ -z "$sel_str" ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                local ref_map_out="" ref_base ref_file has_del_refs=0
                ref_map_out="$(collect_proxy_host_ref_map 2>/dev/null || true)"
                local -a sel_nums=() real_del_indices=() del_conf_names=()
                local s_num real_idx
                read -ra sel_nums <<< "$sel_str"
                for s_num in "${sel_nums[@]}"; do
                    real_idx="${npm_indices[$((10#$s_num - 1))]}"
                    real_del_indices+=("$real_idx")
                    _parse_fw_rule "${RULES[$real_idx]}" codes target state
                    del_conf_names+=("${target}.conf")
                    printf '  将删除 [%s]: %s.conf -> %s\n' "$s_num" "$target" "$(format_regions_display "$codes")"
                    if [ -n "$ref_map_out" ]; then
                        local -a matched_refs=()
                        while IFS=$'\t' read -r ref_base ref_file; do
                            if [ "$ref_base" = "${target}.conf" ] && [ -n "$ref_file" ]; then
                                matched_refs+=("$ref_file")
                            fi
                        done <<< "$ref_map_out"
                        if [ "${#matched_refs[@]}" -gt 0 ]; then
                            has_del_refs=1
                            log_warn "${target}.conf 仍被站点引用 (${matched_refs[*]})"
                        fi
                    fi
                done
                if ! prompt_confirm "确认删除以上 ${#real_del_indices[@]} 个自定义组？ [y/N]: " n; then
                    set_last_notice info "已取消"
                    continue
                fi
                if [ "$has_del_refs" -eq 1 ]; then
                    if prompt_confirm "同步移除站点 include 引用？ [Y/n]: " y; then
                        if ! clean_npm_geoip_includes "${del_conf_names[@]}"; then
                            set_last_notice err "清理站点 include 引用失败，已取消删除"
                            continue
                        fi
                    fi
                fi

                if setip_npm_del_indices_locked "${real_del_indices[*]}" 0; then
                    log_ok "已删除 ${#real_del_indices[@]} 个自定义组"
                    if [ "$ENABLE_NPM" = "yes" ]; then
                        if apply_npm_only prefer_cache; then
                            _BANNER_DIRTY_VALID=0
                            if [ -z "$(get_dirty_modules 2>/dev/null || true)" ]; then
                                CONFIG_DIRTY=0
                            else
                                CONFIG_DIRTY=1
                            fi
                            set_last_notice ok "已删除并同步 NPM"
                        else
                            CONFIG_DIRTY=1
                            _BANNER_DIRTY_VALID=0
                            set_last_notice warn "已删除自定义组，但应用至 NPM 失败，请在主菜单选 5 重试"
                        fi
                    else
                        set_last_notice ok "已删除自定义组（NPM 未开启）"
                    fi
                fi
                ;;
            6)
                show_npm_cheatsheet
                pause_if_tty
                ;;
            7)
                local prev_all_prov="$NPM_ALL_PROVINCES"
                if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
                    NPM_ALL_PROVINCES="no"
                else
                    NPM_ALL_PROVINCES="yes"
                fi
                if ! _ui_save_config; then
                    NPM_ALL_PROVINCES="$prev_all_prov"
                    continue
                fi
                log_ok "全 34 省生成: ${NPM_ALL_PROVINCES}"
                if [ "$ENABLE_NPM" = "yes" ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules npm || true
                else
                    set_last_notice ok "全 34 省生成: ${NPM_ALL_PROVINCES}（NPM 未开启）"
                fi
                ;;
            8)
                if [ "${#npm_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "暂无自定义组"
                    continue
                fi
                local sel_str=""
                rc=0
                prompt_select_indices sel_str "启停自定义组编号 [1-${#npm_indices[@]}] (支持 1,3 / 1-4 / all，q 取消): " "${#npm_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -ne 0 ] || [ -z "$sel_str" ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local -a sel_nums=() real_tog_indices=()
                local s_num
                read -ra sel_nums <<< "$sel_str"
                for s_num in "${sel_nums[@]}"; do
                    real_tog_indices+=("${npm_indices[$((10#$s_num - 1))]}")
                done
                if setip_npm_toggle_indices_locked "${real_tog_indices[*]}" "" 0; then
                    if [ "$ENABLE_NPM" = "yes" ]; then
                        if apply_npm_only prefer_cache; then
                            _BANNER_DIRTY_VALID=0
                            if [ -z "$(get_dirty_modules 2>/dev/null || true)" ]; then
                                CONFIG_DIRTY=0
                            else
                                CONFIG_DIRTY=1
                            fi
                            set_last_notice ok "已同步 NPM"
                        else
                            CONFIG_DIRTY=1
                            _BANNER_DIRTY_VALID=0
                            set_last_notice warn "状态已保存，但应用至 NPM 失败，请在主菜单选 5 重试"
                        fi
                    fi
                else
                    pause_if_tty
                fi
                ;;
            9)
                local inc_target=""
                rc=0
                prompt_read inc_target "目标规则名或 all（如 gx_gd / china.conf / all，q 取消）: " "" 1 || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ] || [ -z "$inc_target" ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local clean_arg="$inc_target"
                [ "${clean_arg,,}" = "all" ] && clean_arg="--all"
                if clean_npm_geoip_includes --reload "$clean_arg"; then
                    set_last_notice ok "已移除 ${NPM_LAST_CLEANED_INCLUDES_COUNT:-0} 处 include 引用"
                else
                    set_last_notice err "清理 include 引用失败"
                fi
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

# ==================== 4. 状态与测试 ====================
menu_diagnostics() {
    while true; do
        _flush_last_notice
        printf '\n%s--- 4. 状态与测试 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) 查看状态\n'
        printf '  2) 测试 IP\n'
        printf '  3) 查看日志\n'
        printf '  4) 健康体检\n'
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-4]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi
        case "$act" in
            1)
                show_status || true
                pause_if_tty
                ;;
            2)
                if [ ! -d "$CACHE_DIR" ] || [ ! -s "${CACHE_DIR}/china.txt" ]; then
                    log_err "缺少本地 IP 缓存 (${CACHE_DIR}/china.txt)，请先在主菜单选 5 应用"
                    pause_if_tty
                    continue
                fi
                local test_ip="" test_port="" cancelled=0
                while true; do
                    rc=0
                    prompt_read test_ip "IP 地址（IPv4/IPv6，q 取消）: " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if [ -z "$test_ip" ]; then
                        log_err "IP 地址不能为空"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read test_port "端口（回车测全部，q 取消）: " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if [ -n "$test_port" ] && ! is_valid_port "$test_port"; then
                        log_err "端口无效（1-65535）"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi

                run_ip_test "$test_ip" "$test_port" || true
                pause_if_tty
                ;;
            3)
                local has_log=0
                if [ -f "$LOG_FILE" ]; then
                    has_log=1
                    printf '\n%s[更新日志 (%s)]%s\n' "$C_BOLD" "$LOG_FILE" "$C_RESET"
                    tail -n 30 "$LOG_FILE" || true
                fi
                if [ -f "$PF_LOG_FILE" ]; then
                    has_log=1
                    printf '\n%s[DNS 刷新日志 (%s)]%s\n' "$C_BOLD" "$PF_LOG_FILE" "$C_RESET"
                    tail -n 20 "$PF_LOG_FILE" || true
                fi
                if [ "$has_log" -eq 0 ]; then
                    log_info "暂无日志"
                fi
                pause_if_tty
                ;;
            4)
                run_doctor 0 || true
                pause_if_tty
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

# ==================== 5. 应用与更新 ====================
menu_sync_apply() {
    while true; do
        _flush_last_notice
        local dirty_mods="" cache_hint=""
        dirty_mods="$(get_dirty_modules 2>/dev/null || true)"
        if [ -s "${CACHE_DIR}/china.txt" ]; then
            cache_hint="${C_GREEN}可用${C_RESET}"
        else
            cache_hint="${C_YELLOW}未拉取${C_RESET}"
        fi
        printf '\n%s--- 5. 应用与更新 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '待应用: %s | 缓存: %s\n' "${dirty_mods:-无}" "$cache_hint"
        printf '  1) 立即应用（优先复用缓存）\n'
        printf '  2) 更新 IP 库并全量同步\n'
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-2]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi
        case "$act" in
            1)
                if apply_all prefer_cache; then
                    CONFIG_DIRTY=0
                    _reset_ui_banner_caches
                    set_last_notice ok "已应用全部配置"
                else
                    _BANNER_DIRTY_VALID=0
                    set_last_notice warn "应用失败，请检查日志"
                fi
                pause_if_tty
                ;;
            2)
                if apply_all force_refresh; then
                    CONFIG_DIRTY=0
                    _reset_ui_banner_caches
                    set_last_notice ok "已更新 IP 库并应用全部配置"
                else
                    _BANNER_DIRTY_VALID=0
                    set_last_notice warn "更新或应用失败，请检查日志"
                fi
                pause_if_tty
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

# ==================== 6. 系统设置 ====================
_interactive_cleanup_legacy() {
    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        printf '\n检测到旧版残留:\n'
        printf '%s\n' "$legacy_out" | sed 's/^/  - /'
        if prompt_confirm "清理以上旧版残留？ [y/N]: " n; then
            local clean_ok=0
            if cleanup_legacy; then
                clean_ok=1
            fi
            invalidate_session_caches
            _BANNER_DIRTY_VALID=0
            if [ "$clean_ok" -eq 1 ]; then
                set_last_notice ok "旧版残留清理完成"
            else
                set_last_notice err "旧版残留清理失败，请查看错误输出"
            fi
        else
            set_last_notice info "已取消"
        fi
    else
        invalidate_session_caches
        _BANNER_DIRTY_VALID=0
        set_last_notice ok "未检测到旧版残留"
    fi
}

_interactive_pause_menu() {
    local fw_p=0 pf_p=0
    _is_module_paused fw && fw_p=1
    _is_module_paused pf && pf_p=1
    printf '\n%s--- 应急暂停 / 恢复 ---%s\n' "$C_CYAN" "$C_RESET"
    printf '  端口限制: %s | 端口转发: %s\n' \
        "$([ "$fw_p" -eq 1 ] && printf '已暂停' || printf '正常')" \
        "$([ "$pf_p" -eq 1 ] && printf '已暂停' || printf '正常')"
    printf '  1) 暂停端口限制\n'
    printf '  2) 暂停端口转发\n'
    printf '  3) 暂停全部\n'
    printf '  4) 恢复全部\n'
    printf '  0) 返回\n'
    local act="" rc=0 mins=""
    prompt_read act "请选择 [0-4]: " "" 0 || rc=$?
    [ "$rc" -eq 2 ] && return 0
    case "$act" in
        1|2|3)
            local target="all"
            [ "$act" = "1" ] && target="fw"
            [ "$act" = "2" ] && target="pf"
            rc=0
            prompt_read mins "暂停分钟数（直接回车表示手动恢复，q 取消）: " "0" 1 || rc=$?
            if [ "$rc" -ne 0 ]; then
                set_last_notice info "已取消"
                return 0
            fi
            if ! [[ "$mins" =~ ^[0-9]+$ ]] || [ "${#mins}" -gt 6 ]; then
                set_last_notice err "分钟数须为不超过 6 位的非负整数"
                return 0
            fi
            mins=$((10#$mins))
            if pause_modules "$target" "$mins"; then
                _BANNER_DIRTY_VALID=0
                set_last_notice ok "已暂停: ${target}"
            fi
            ;;
        4)
            if resume_modules all; then
                _BANNER_DIRTY_VALID=0
                set_last_notice ok "已恢复全部模块"
            fi
            ;;
        0|q|Q)
            return 0
            ;;
        *)
            set_last_notice warn "无效选项"
            ;;
    esac
}

menu_global_settings() {
    while true; do
        _flush_last_notice
        printf '\n%s--- 6. 系统设置 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) IP 白名单 : %s\n' "${EXTRA_ALLOW:-无}"
        printf '  2) 下载代理  : %s\n' "${PROXY:-直连}"
        printf '  3) 定时更新  : %s (%s)\n' "$ENABLE_CRON" "$CRON_SCHEDULE"
        printf '  4) 清理旧版残留\n'
        printf '  5) 更新脚本\n'
        printf '  6) 卸载 setip\n'
        printf '  7) 应急暂停 / 恢复\n'
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-7]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi
        case "$act" in
            1)
                local new_extra="" extra_prompt="" extra_def="" cancelled=0
                if [ -n "$EXTRA_ALLOW" ]; then
                    extra_def="$EXTRA_ALLOW"
                    extra_prompt="IPv4/IPv6 白名单（回车保留 \"${EXTRA_ALLOW}\"，- 清空，q 取消）: "
                else
                    extra_def=""
                    extra_prompt="IPv4/IPv6 白名单（如 1.2.3.4,240e::/32，回车留空，q 取消）: "
                fi
                while true; do
                    rc=0
                    prompt_read new_extra "$extra_prompt" "$extra_def" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    case "${new_extra,,}" in
                        -|clear|none)
                            if [ -n "$EXTRA_ALLOW" ]; then
                                if ! prompt_confirm "确认清空白名单 (${EXTRA_ALLOW})？ [y/N]: " n; then
                                    continue
                                fi
                            fi
                            new_extra=""
                            break
                            ;;
                    esac
                    new_extra="$(normalize_list_input "$new_extra")"
                    if validate_extra_allow "$new_extra"; then
                        break
                    fi
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local prev_extra="$EXTRA_ALLOW"
                EXTRA_ALLOW="$new_extra"
                if ! _ui_save_config; then
                    EXTRA_ALLOW="$prev_extra"
                    continue
                fi
                log_ok "已更新白名单: ${EXTRA_ALLOW:-无}"
                local fw_active=0
                if [ "$ENABLE_FW" = "yes" ] || _nft_table_exists inet "$NFT_TABLE"; then
                    fw_active=1
                fi
                if [ "$fw_active" -eq 1 ] && [ "$ENABLE_NPM" = "yes" ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules "fw+npm" || true
                elif [ "$fw_active" -eq 1 ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules fw || true
                elif [ "$ENABLE_NPM" = "yes" ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules npm || true
                else
                    set_last_notice ok "已更新白名单: ${EXTRA_ALLOW:-无}"
                fi
                ;;
            2)
                local new_proxy="" proxy_prompt="" proxy_def="" cancelled=0
                if [ -n "$PROXY" ]; then
                    proxy_def="$PROXY"
                    proxy_prompt="下载代理（回车保留 \"${PROXY}\"，- 清空，q 取消）: "
                else
                    proxy_def=""
                    proxy_prompt="下载代理（如 http://127.0.0.1:7890，回车直连，q 取消）: "
                fi
                while true; do
                    rc=0
                    prompt_read new_proxy "$proxy_prompt" "$proxy_def" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    _trim_var new_proxy
                    case "${new_proxy,,}" in
                        -|clear|none) new_proxy=""; break ;;
                    esac
                    if [ -z "$new_proxy" ] || _is_valid_proxy_url "$new_proxy"; then
                        break
                    fi
                    log_err "代理格式无效（需为 scheme://host[:port] 或 host:port，且不能包含空白或控制字符）"
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local prev_proxy="$PROXY"
                PROXY="$new_proxy"
                if ! _ui_save_config; then
                    PROXY="$prev_proxy"
                    continue
                fi
                set_last_notice ok "下载代理: ${PROXY:-直连}"
                ;;
            3)
                local prev_cron_enable="$ENABLE_CRON" prev_cron_sched="$CRON_SCHEDULE"
                local new_sched="" cand_sched="" cron_changed=0
                if [ "$ENABLE_CRON" = "yes" ]; then
                    printf '定时更新: 开启 (%s)\n' "$CRON_SCHEDULE"
                    printf '  1) 修改周期\n'
                    printf '  2) 关闭定时更新\n'
                    printf '  0) 取消\n'
                    local cron_act=""
                    rc=0
                    prompt_read cron_act "请选择 [1/2/0]: " "" 0 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    fi
                    case "$cron_act" in
                        1)
                            while true; do
                                rc=0
                                prompt_read new_sched "Cron 表达式（回车保留 \"${CRON_SCHEDULE}\"，q 取消）: " "$CRON_SCHEDULE" 1 || rc=$?
                                if [ "$rc" -eq 2 ]; then
                                    return 0
                                elif [ "$rc" -eq 1 ]; then
                                    set_last_notice info "已取消"
                                    break
                                fi
                                cand_sched="$new_sched"
                                _trim_var cand_sched
                                if ! validate_cron_schedule "$cand_sched"; then
                                    log_err "Cron 表达式无效（例: 30 4 * * 2）"
                                    continue
                                fi
                                CRON_SCHEDULE="$cand_sched"
                                cron_changed=1
                                break
                            done
                            ;;
                        2)
                            ENABLE_CRON="no"
                            cron_changed=1
                            ;;
                        0|q|Q)
                            set_last_notice info "已取消"
                            ;;
                        *)
                            set_last_notice warn "无效选项"
                            ;;
                    esac
                else
                    while true; do
                        rc=0
                        prompt_read new_sched "Cron 表达式（回车默认 \"${CRON_SCHEDULE}\"，q 取消）: " "$CRON_SCHEDULE" 1 || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            set_last_notice info "已取消"
                            break
                        fi
                        cand_sched="$new_sched"
                        _trim_var cand_sched
                        if ! validate_cron_schedule "$cand_sched"; then
                            log_err "Cron 表达式无效（例: 30 4 * * 2）"
                            continue
                        fi
                        CRON_SCHEDULE="$cand_sched"
                        ENABLE_CRON="yes"
                        cron_changed=1
                        break
                    done
                fi

                if [ "$cron_changed" -eq 1 ]; then
                    if ! _ui_save_config; then
                        ENABLE_CRON="$prev_cron_enable"
                        CRON_SCHEDULE="$prev_cron_sched"
                        continue
                    fi
                    if sync_cron; then
                        if [ "$ENABLE_CRON" = "yes" ]; then
                            set_last_notice ok "定时更新: ${CRON_SCHEDULE}"
                        else
                            set_last_notice ok "定时更新: 关闭"
                        fi
                    else
                        ENABLE_CRON="$prev_cron_enable"
                        CRON_SCHEDULE="$prev_cron_sched"
                        save_config || true
                        set_last_notice err "同步定时任务失败，已回滚"
                    fi
                fi
                ;;
            4)
                _interactive_cleanup_legacy
                pause_if_tty
                ;;
            5)
                if self_update; then
                    if [ "${SELF_UPDATE_CHANGED:-0}" -eq 1 ]; then
                        log_info "正在热重载 setip v${SELF_UPDATE_NEW_VER} ..."
                        if [ "${_SETIP_LOCK_DEPTH:-0}" -gt 0 ]; then
                            _SETIP_LOCK_DEPTH=1
                            _release_setip_lock || true
                        fi
                        cleanup_temp
                        SETIP_CONFIG_DIRTY="${CONFIG_DIRTY:-0}" \
                        SETIP_UPDATED_NOTICE="已自动热重载至最新版本 v${SELF_UPDATE_NEW_VER}（原版本 v${SETIP_VERSION}）" \
                        exec bash "$SETIP_BIN_PATH"
                    fi
                fi
                pause_if_tty
                ;;
            6)
                if uninstall_setip 0 0; then
                    if [ ! -f "$CONF_FILE" ]; then
                        return 0
                    fi
                fi
                pause_if_tty
                ;;
            7)
                _interactive_pause_menu
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                set_last_notice warn "无效选项"
                ;;
        esac
    done
}

# ==================== 主菜单入口 ====================
interactive_menu() {
    require_root
    if ! load_config; then
        log_warn "配置加载异常，使用默认配置"
        if [ -t 0 ] && [ -f "$CONF_FILE" ]; then
            if prompt_confirm "备份异常配置并重建 ${CONF_FILE}？ [y/N]: " n; then
                cp -a "$CONF_FILE" "${CONF_FILE}.broken.$$" 2>/dev/null || true
                if _ui_save_config; then
                    set_last_notice ok "已重建配置"
                fi
            fi
        fi
    fi

    if [[ "${SETIP_CONFIG_DIRTY:-}" =~ ^[01]$ ]]; then
        CONFIG_DIRTY="$SETIP_CONFIG_DIRTY"
    fi
    unset SETIP_CONFIG_DIRTY
    if [ -n "${SETIP_UPDATED_NOTICE:-}" ]; then
        set_last_notice ok "$SETIP_UPDATED_NOTICE"
    fi
    unset SETIP_UPDATED_NOTICE

    while true; do
        print_status_banner

        local dirty_mods="" sync_tag="" shortcuts=""
        if [ "${_BANNER_DIRTY_VALID:-0}" -eq 1 ]; then
            dirty_mods="${_BANNER_DIRTY_MODS:-}"
            _BANNER_DIRTY_VALID=0
        else
            dirty_mods="$(get_dirty_modules 2>/dev/null || true)"
        fi
        if [ -n "$dirty_mods" ]; then
            sync_tag=" ${C_YELLOW}[待应用: ${dirty_mods}]${C_RESET}"
        fi

        printf '  1. 端口限制\n'
        printf '  2. 端口转发\n'
        printf '  3. NPM 规则\n'
        printf '  4. 状态与测试\n'
        printf '  5. 应用与更新%s\n' "$sync_tag"
        printf '  6. 系统设置\n'
        printf '  0. 退出\n'

        if [ -f "$FW_UNCONFIRMED_FILE" ]; then
            if [ -f "$FW_LAST_GOOD_FILE" ]; then
                shortcuts="r=还原"
            else
                shortcuts="r=清空未确认规则"
            fi
        fi
        _ensure_cached_legacy_out
        if [ -n "${CACHED_LEGACY_OUT:-}" ]; then
            shortcuts="${shortcuts}${shortcuts:+ | }c=清理残留"
        fi
        if _is_module_paused fw || _is_module_paused pf; then
            shortcuts="${shortcuts}${shortcuts:+ | }p=恢复规则"
        elif _has_fw_port_rules || _has_pf_rules; then
            shortcuts="${shortcuts}${shortcuts:+ | }p=应急暂停"
        fi
        if [ -n "$shortcuts" ]; then
            printf '  %s快捷: %s%s\n' "$C_YELLOW" "$shortcuts" "$C_RESET"
        fi

        printf '\n'
        local choice="" rc=0
        prompt_read choice "请选择 [0-6]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            printf '\n'
            return 0
        fi

        case "$choice" in
            1) menu_manage_fw ;;
            2) menu_manage_pf ;;
            3) menu_manage_npm ;;
            4) menu_diagnostics ;;
            5) menu_sync_apply ;;
            6)
                menu_global_settings
                if [ ! -f "$CONF_FILE" ]; then
                    return 0
                fi
                ;;
            c|C)
                _interactive_cleanup_legacy
                pause_if_tty
                ;;
            p|P)
                _interactive_pause_menu
                ;;
            r|R)
                if [ -f "$FW_UNCONFIRMED_FILE" ]; then
                    if restore_fw_last_good; then
                        load_config || true
                        invalidate_session_caches
                        _reset_ui_banner_caches
                        if module_is_dirty fw; then
                            prompt_apply_modules fw || true
                        else
                            set_last_notice ok "已还原上次确认配置"
                        fi
                    else
                        set_last_notice err "还原配置失败"
                    fi
                else
                    set_last_notice info "无需还原"
                fi
                ;;
            0)
                if [ -t 0 ]; then
                    dirty_mods="$(get_dirty_modules 2>/dev/null || true)"
                    if [ -n "$dirty_mods" ]; then
                        if prompt_confirm "${C_YELLOW}有未应用变更 (${dirty_mods})，退出前立即应用？ [Y/n]: ${C_RESET}" y; then
                            if apply_all prefer_cache; then
                                CONFIG_DIRTY=0
                            else
                                _BANNER_DIRTY_VALID=0
                                set_last_notice warn "应用失败，按 0 选 n 可直接退出"
                                pause_if_tty
                                continue
                            fi
                        fi
                    fi
                fi
                printf '已退出 setip。\n'
                return 0
                ;;
            *)
                set_last_notice warn "无效选项: ${choice}"
                ;;
        esac
    done
}

# ==================== 状态展示与离线 IP 测试 ====================
_print_nft_table_chains() {
    local family="$1"
    local table_name="$2"
    nft list table "$family" "$table_name" 2>/dev/null | awk '
    /^[[:space:]]*chain[[:space:]]+/ { in_chain = 1; depth = 0 }
    in_chain {
        print
        line = $0
        opens = gsub(/\{/, "{", line)
        closes = gsub(/\}/, "}", line)
        depth += opens - closes
        if (depth <= 0) {
            in_chain = 0
        }
    }
    ' || true
}

_detect_scheduler_kind() {
    local has_cron=0 has_timer=0
    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local ctab=""
        ctab="$(crontab -l 2>/dev/null 9>&- || true)"
        if [[ "$ctab" == *"$CRON_TAG"* ]] || [[ "$ctab" == *"$PF_CRON_TAG"* ]]; then
            has_cron=1
        fi
    fi
    if declare -F has_active_systemd_timers >/dev/null 2>&1; then
        if has_active_systemd_timers 2>/dev/null; then
            has_timer=1
        fi
    elif [ -f "${SETIP_SYSTEMD_DIR}/${SYSTEMD_UPDATE_TIMER:-setip-update.timer}" ] || [ -f "${SETIP_SYSTEMD_DIR}/${SYSTEMD_PF_TIMER:-setip-pf-refresh.timer}" ]; then
        has_timer=1
    fi
    if [ "$has_cron" -eq 1 ]; then
        printf 'cron'
    elif [ "$has_timer" -eq 1 ]; then
        printf 'systemd timer'
    else
        printf '未启用'
    fi
}

show_status() {
    local verbose=0 json_out=0
    _detect_json_flag_strict "" "$@" && json_out=1 || true
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --verbose|-v|--raw|--logs) verbose=1 ;;
            --json) json_out=1 ;;
            -h|--help) _print_help_maybe_json "$json_out"; return 0 ;;
            *)
                _cli_fail "$json_out" "未知参数: $1"
                return 1
                ;;
        esac
        shift
    done

    if [ "$json_out" -eq 0 ] && [ "$SETIP_NO_ROOT_CHECK" != "1" ] && [ "$(id -u)" -ne 0 ]; then
        log_warn "非 root 运行，部分内核或配置状态可能受限（建议使用 sudo setip status）"
    fi
    if ! load_config_readonly; then
        _cli_fail "$json_out" "${CONFIG_LOAD_ERR:-加载配置失败}"
        return 1
    fi
    read_applied_state

    if declare -F ensure_ssh_ports_cached >/dev/null 2>&1; then
        ensure_ssh_ports_cached
    fi
    local ssh_ports="${CACHED_SSH_PORTS:-}"
    if [ -z "$ssh_ports" ]; then
        ssh_ports="$(detect_ssh_ports_cached 2>/dev/null || printf '22')"
    fi

    local has_fw_rules=0 has_pf_rules=0
    _has_fw_port_rules && has_fw_rules=1
    _has_pf_rules && has_pf_rules=1

    # 单次 nft list tables 快照
    # shellcheck disable=SC2034
    local _SETIP_NFT_TABLES_SNAPSHOT=""
    # shellcheck disable=SC2034
    local _SETIP_NFT_SNAPSHOT_SET=0
    local fw_table_loaded=0 pf_table_loaded=0 nft_perm_err=0 nft_err_msg=""
    if command -v nft >/dev/null 2>&1; then
        local nft_rc=0 nft_err_tmp=""
        nft_err_tmp="$(mktemp 2>/dev/null || true)"
        if [ -n "$nft_err_tmp" ]; then
            # shellcheck disable=SC2034
            _SETIP_NFT_TABLES_SNAPSHOT="$(nft list tables 2>"$nft_err_tmp")" || nft_rc=$?
            nft_err_msg="$(head -n 1 "$nft_err_tmp" 2>/dev/null | tr -d '\r\t' || true)"
            rm -f -- "$nft_err_tmp" 2>/dev/null || true
        else
            # shellcheck disable=SC2034
            _SETIP_NFT_TABLES_SNAPSHOT="$(nft list tables 2>/dev/null)" || nft_rc=$?
        fi
        if [ "$nft_rc" -ne 0 ]; then
            nft_perm_err=1
            # shellcheck disable=SC2034
            _SETIP_NFT_TABLES_SNAPSHOT=""
        fi
        # shellcheck disable=SC2034
        _SETIP_NFT_SNAPSHOT_SET=1
        if [ "$nft_perm_err" -eq 0 ] && [ -n "$_SETIP_NFT_TABLES_SNAPSHOT" ]; then
            _nft_table_exists inet "$NFT_TABLE" && fw_table_loaded=1
            _nft_table_exists ip "$PF_NFT_TABLE" && pf_table_loaded=1
        fi
    fi

    local fw_status="" pf_status="" npm_status="" rem_str=""
    local fw_state_code="pending" pf_state_code="pending" npm_state_code="pending"
    if _is_module_paused fw; then
        rem_str="$(_get_pause_remaining_str fw 2>/dev/null || true)"
        fw_status="${C_YELLOW}⏸ 已暂停${C_RESET}${rem_str:+ (${rem_str})}"
        fw_state_code="paused"
    elif [ "$ENABLE_FW" != "yes" ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            fw_status="${C_DIM}○ 关闭${C_RESET}"
            fw_state_code="disabled"
        elif [ "$fw_table_loaded" -eq 1 ]; then
            fw_status="${C_YELLOW}◐ 待应用${C_RESET}"
            fw_state_code="pending"
        else
            fw_status="${C_DIM}○ 关闭${C_RESET}"
            fw_state_code="disabled"
        fi
    elif [ "$has_fw_rules" -eq 0 ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            fw_status="${C_DIM}○ 无规则${C_RESET}"
            fw_state_code="no_rules"
        elif [ "$fw_table_loaded" -eq 1 ]; then
            fw_status="${C_YELLOW}◐ 待应用${C_RESET}"
            fw_state_code="pending"
        else
            fw_status="${C_DIM}○ 无规则${C_RESET}"
            fw_state_code="no_rules"
        fi
    elif [ -f "$FW_UNCONFIRMED_FILE" ]; then
        fw_status="${C_RED}◐ 待应用${C_RESET}"
        fw_state_code="unconfirmed"
    elif [ "$nft_perm_err" -eq 1 ]; then
        fw_status="${C_YELLOW}? 未知${C_RESET}"
        fw_state_code="unknown"
    elif [ "$fw_table_loaded" -eq 1 ] && ! module_is_dirty fw; then
        fw_status="${C_GREEN}● 已生效${C_RESET}"
        fw_state_code="active"
    else
        fw_status="${C_YELLOW}◐ 待应用${C_RESET}"
        fw_state_code="pending"
    fi

    if _is_module_paused pf; then
        rem_str="$(_get_pause_remaining_str pf 2>/dev/null || true)"
        pf_status="${C_YELLOW}⏸ 已暂停${C_RESET}${rem_str:+ (${rem_str})}"
        pf_state_code="paused"
    elif [ "$ENABLE_PF" != "yes" ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            pf_status="${C_DIM}○ 关闭${C_RESET}"
            pf_state_code="disabled"
        elif [ "$pf_table_loaded" -eq 1 ]; then
            pf_status="${C_YELLOW}◐ 待应用${C_RESET}"
            pf_state_code="pending"
        else
            pf_status="${C_DIM}○ 关闭${C_RESET}"
            pf_state_code="disabled"
        fi
    elif [ "$has_pf_rules" -eq 0 ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            pf_status="${C_DIM}○ 无规则${C_RESET}"
            pf_state_code="no_rules"
        elif [ "$pf_table_loaded" -eq 1 ]; then
            pf_status="${C_YELLOW}◐ 待应用${C_RESET}"
            pf_state_code="pending"
        else
            pf_status="${C_DIM}○ 无规则${C_RESET}"
            pf_state_code="no_rules"
        fi
    elif [ "$nft_perm_err" -eq 1 ]; then
        pf_status="${C_YELLOW}? 未知${C_RESET}"
        pf_state_code="unknown"
    elif [ "$pf_table_loaded" -eq 1 ] && ! module_is_dirty pf; then
        pf_status="${C_GREEN}● 已生效${C_RESET}"
        pf_state_code="active"
    else
        pf_status="${C_YELLOW}◐ 待应用${C_RESET}"
        pf_state_code="pending"
    fi

    local npm_out_clean="" npm_live_rt=0
    npm_out_clean="$(strip_trailing_slash "${NPM_OUT_DIR:-}")"
    if declare -F _has_live_npm_or_nginx_runtime >/dev/null 2>&1 && _has_live_npm_or_nginx_runtime; then
        npm_live_rt=1
    fi
    if [ "$ENABLE_NPM" != "yes" ]; then
        npm_status="${C_DIM}○ 关闭${C_RESET}"
        npm_state_code="disabled"
    elif [ "$npm_live_rt" -eq 1 ] && [ -n "$npm_out_clean" ] && [ -f "${npm_out_clean}/china.conf" ] && ! module_is_dirty npm; then
        npm_status="${C_GREEN}● 已生效${C_RESET}"
        npm_state_code="active"
    else
        npm_status="${C_YELLOW}◐ 待应用${C_RESET}"
        npm_state_code="pending"
    fi

    local ip_fwd_disp="正常" ip_fwd_err=""
    if [ -r /proc/sys/net/ipv4/ip_forward ]; then
        local ip_fwd_val=""
        read -r ip_fwd_val < /proc/sys/net/ipv4/ip_forward || true
        _trim_var ip_fwd_val
        if [ "$ip_fwd_val" != "1" ] && [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ]; then
            ip_fwd_disp="${C_RED}异常(${ip_fwd_val:-0})${C_RESET}"
            ip_fwd_err="ip_forward=${ip_fwd_val:-0}，请执行 setip apply --pf"
        elif [ "$ip_fwd_val" != "1" ]; then
            ip_fwd_disp="关闭"
        fi
    else
        ip_fwd_disp="未知"
    fi

    local sched_disp=""
    sched_disp="$(_detect_scheduler_kind)"

    local npm_conf_disp="0" npm_conf_cnt=0
    if [ -d "$NPM_OUT_DIR" ]; then
        local ng_was_set=0
        shopt -q nullglob && ng_was_set=1
        shopt -s nullglob
        local files=("$NPM_OUT_DIR"/*.conf)
        npm_conf_cnt="${#files[@]}"
        npm_conf_disp="$npm_conf_cnt"
        if [ "$ng_was_set" -eq 0 ]; then
            shopt -u nullglob
        fi
    else
        npm_conf_disp="目录不存在"
    fi

    if [ "$json_out" -eq 1 ]; then
        local dirty_mods_str=""
        dirty_mods_str="$(get_dirty_modules 2>/dev/null || true)"
        local fw_paused_b="0" pf_paused_b="0" fw_dirty_b="0" pf_dirty_b="0" npm_dirty_b="0" fw_unconf_b="0"
        _is_module_paused fw && fw_paused_b="1"
        _is_module_paused pf && pf_paused_b="1"
        module_is_dirty fw && fw_dirty_b="1"
        module_is_dirty pf && pf_dirty_b="1"
        module_is_dirty npm && npm_dirty_b="1"
        [ -f "$FW_UNCONFIRMED_FILE" ] && fw_unconf_b="1"
        local raw_ip_fwd="unknown"
        if [ -r /proc/sys/net/ipv4/ip_forward ]; then
            read -r raw_ip_fwd < /proc/sys/net/ipv4/ip_forward || true
            _trim_var raw_ip_fwd
        fi
        local rules_nl="" pf_rules_nl=""
        [ "${#RULES[@]}" -gt 0 ] && rules_nl="$(printf '%s\n' "${RULES[@]}")"
        [ "${#PF_RULES[@]}" -gt 0 ] && pf_rules_nl="$(printf '%s\n' "${PF_RULES[@]}")"
        ST_VER="$SETIP_VERSION" \
        ST_SSH="$ssh_ports" \
        ST_NFT_ERR="$nft_perm_err" \
        ST_NFT_MSG="$nft_err_msg" \
        ST_IP_FWD="$raw_ip_fwd" \
        ST_SCHED="$sched_disp" \
        ST_DIRTY="$dirty_mods_str" \
        ST_UNCONF="$fw_unconf_b" \
        ST_FW_EN="$ENABLE_FW" ST_FW_PAUSED="$fw_paused_b" ST_FW_TBL="$fw_table_loaded" ST_FW_DIRTY="$fw_dirty_b" ST_FW_STATE="$fw_state_code" \
        ST_PF_EN="$ENABLE_PF" ST_PF_PAUSED="$pf_paused_b" ST_PF_TBL="$pf_table_loaded" ST_PF_DIRTY="$pf_dirty_b" ST_PF_STATE="$pf_state_code" \
        ST_NPM_EN="$ENABLE_NPM" ST_NPM_LIVE="$npm_live_rt" ST_NPM_DIRTY="$npm_dirty_b" ST_NPM_CNT="$npm_conf_cnt" ST_NPM_STATE="$npm_state_code" \
        ST_NPM_ALL="$NPM_ALL_PROVINCES" \
        ST_RULES="$rules_nl" ST_PF_RULES="$pf_rules_nl" \
        python3 - <<'PY'
import json, os, re

def is_port_tok(s: str) -> bool:
    toks = [t for t in re.split(r"[\s,]+", s.strip()) if t]
    return bool(toks) and all(re.fullmatch(r"[1-9][0-9]{0,4}(-[1-9][0-9]{0,4})?", t) for t in toks)

fw_rules = []
npm_groups = []
fw_i = 0
npm_i = 0
for raw in os.environ.get("ST_RULES", "").splitlines():
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    parts = [p.strip() for p in s.split("|")]
    if len(parts) not in (2, 3) or not parts[0] or not parts[1]:
        continue
    st = parts[2].lower() if len(parts) == 3 else "on"
    if is_port_tok(parts[1]):
        fw_i += 1
        fw_rules.append({"index": fw_i, "ports": " ".join(re.split(r"[\s,]+", parts[1])), "regions": parts[0], "enabled": st == "on", "state": st})
    else:
        npm_i += 1
        npm_groups.append({"index": npm_i, "name": parts[1], "regions": parts[0], "enabled": st == "on", "state": st})

pf_rules = []
pf_i = 0
for raw in os.environ.get("ST_PF_RULES", "").splitlines():
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    parts = [p.strip() for p in s.split("|")]
    if len(parts) not in (4, 5, 6):
        continue
    st = parts[5].lower() if len(parts) == 6 else "on"
    lb = parts[4] if len(parts) >= 5 else ""
    pf_i += 1
    pf_rules.append({"index": pf_i, "lport": parts[0], "thost": parts[1], "tport": parts[2], "proto": parts[3].lower(), "label": lb, "enabled": st == "on", "state": st})

ssh_ports = [int(p) for p in os.environ.get("ST_SSH", "").split() if p.isdigit()]
dirty = [m for m in os.environ.get("ST_DIRTY", "").split() if m]
payload = {
    "ok": True,
    "version": os.environ["ST_VER"],
    "ssh_ports": ssh_ports,
    "nft_readable": os.environ["ST_NFT_ERR"] == "0",
    "nft_error": os.environ["ST_NFT_MSG"] if os.environ["ST_NFT_ERR"] != "0" else None,
    "ip_forward": os.environ["ST_IP_FWD"],
    "scheduler": os.environ["ST_SCHED"],
    "dirty_modules": dirty,
    "fw_unconfirmed": os.environ["ST_UNCONF"] == "1",
    "modules": {
        "fw": {
            "enabled": os.environ["ST_FW_EN"] == "yes",
            "paused": os.environ["ST_FW_PAUSED"] == "1",
            "table_loaded": os.environ["ST_FW_TBL"] == "1",
            "dirty": os.environ["ST_FW_DIRTY"] == "1",
            "state": os.environ["ST_FW_STATE"],
        },
        "pf": {
            "enabled": os.environ["ST_PF_EN"] == "yes",
            "paused": os.environ["ST_PF_PAUSED"] == "1",
            "table_loaded": os.environ["ST_PF_TBL"] == "1",
            "dirty": os.environ["ST_PF_DIRTY"] == "1",
            "state": os.environ["ST_PF_STATE"],
        },
        "npm": {
            "enabled": os.environ["ST_NPM_EN"] == "yes",
            "live_runtime": os.environ["ST_NPM_LIVE"] == "1",
            "dirty": os.environ["ST_NPM_DIRTY"] == "1",
            "conf_count": int(os.environ["ST_NPM_CNT"]),
            "all_provinces": os.environ["ST_NPM_ALL"] == "yes",
            "state": os.environ["ST_NPM_STATE"],
        },
    },
    "fw_rules": fw_rules,
    "pf_rules": pf_rules,
    "npm_groups": npm_groups,
}
print(json.dumps(payload, ensure_ascii=False))
PY
        return 0
    fi

    printf '%s=== setip v%s 状态 ===%s\n' "$C_CYAN" "$SETIP_VERSION" "$C_RESET"
    printf 'SSH 端口: %s | 端口限制: %s | 端口转发: %s | NPM: %s\n' "$ssh_ports" "$fw_status" "$pf_status" "$npm_status"
    printf '内核转发: %s | 定时: %s | NPM .conf: %s\n' "$ip_fwd_disp" "$sched_disp" "$npm_conf_disp"

    if [ -f "$FW_UNCONFIRMED_FILE" ]; then
        printf '%s[!] 防火墙未确认已回滚，主菜单按 r 还原%s\n' "$C_RED" "$C_RESET"
    fi
    if [ -n "$ip_fwd_err" ]; then
        printf '%s[!] %s%s\n' "$C_RED" "$ip_fwd_err" "$C_RESET"
    fi
    if [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ] && [ "${SETIP_SKIP_IPTABLES:-0}" != "1" ] && command -v iptables >/dev/null 2>&1; then
        local pf_mark_spec="${PF_CONNMARK:-0x5e710000}/${PF_CONNMARK_MASK:-0xffff0000}"
        local ipt_chain="" fwd_policy_out=""
        if iptables -nL DOCKER-USER >/dev/null 2>&1; then
            ipt_chain="DOCKER-USER"
        elif fwd_policy_out="$(iptables -S FORWARD 2>/dev/null)" && grep -qE -- '(-P FORWARD (DROP|REJECT)|ufw-before-forward|ufw-reject-forward)' <<< "$fwd_policy_out"; then
            ipt_chain="FORWARD"
        fi
        if [ -n "$ipt_chain" ]; then
            if ! iptables -C "$ipt_chain" -m connmark --mark "$pf_mark_spec" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null \
                && ! iptables -S "$ipt_chain" 2>/dev/null | grep -qF -- "setip-forward"; then
                printf '%s[!] %s 缺少转发放行规则，请执行 setip apply --pf%s\n' "$C_YELLOW" "$ipt_chain" "$C_RESET"
            fi
        fi
    fi

    if [ "$nft_perm_err" -eq 0 ]; then
        refresh_nft_rule_counters
    fi

    local -a fw_lines=() npm_lines=()
    local r codes target state labeled_ports st_tag ctr_disp ctr_tag
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target state || continue
        st_tag=""
        [ "$state" = "off" ] && st_tag=" [停用]"
        if is_port_target "$target"; then
            labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
            ctr_tag=""
            if [ "$state" = "on" ]; then
                ctr_disp="$(_format_fw_counter_inline "$target")"
                [ -n "$ctr_disp" ] && ctr_tag=" | ${ctr_disp}"
            fi
            fw_lines+=("  ${labeled_ports} -> $(format_regions_display "$codes")${st_tag}${ctr_tag}")
        else
            npm_lines+=("${target}.conf->$(format_regions_display "$codes")${st_tag}")
        fi
    done

    if [ "${#fw_lines[@]}" -gt 0 ]; then
        printf '[端口限制]\n'
        printf '%s\n' "${fw_lines[@]}"
    fi

    if [ "${#PF_RULES[@]}" -gt 0 ]; then
        local pf_dns_mtime=""
        local -A pf_dns_map=()
        if [ -s "$PF_DNS_STATE" ]; then
            local dns_k="" dns_v=""
            while IFS=$'\t' read -r dns_k dns_v || [ -n "$dns_k" ]; do
                [ -z "$dns_k" ] && continue
                if [ "$dns_k" = "__MTIME__" ]; then
                    pf_dns_mtime="$dns_v"
                elif [[ "$dns_k" =~ ^[a-z0-9_.-]+$ ]]; then
                    pf_dns_map[$dns_k]="$dns_v"
                fi
            done < <(read_pf_dns_tsv 1 2>/dev/null || true)
        fi

        local -a pf_lines=()
        local pfr lport thost tport proto label geo_disp norm_host resolved_note
        for pfr in "${PF_RULES[@]}"; do
            [ -z "${pfr//[[:space:]]/}" ] && continue
            _parse_pf_rule "$pfr" lport thost tport proto label state || continue
            resolved_note=""
            if ! is_ipv4_addr "$thost"; then
                norm_host="${thost,,}"
                while [[ "$norm_host" == *. ]]; do
                    norm_host="${norm_host%.}"
                done
                if [[ "$norm_host" =~ ^[a-z0-9_.-]+$ ]] && [ -n "${pf_dns_map[$norm_host]:-}" ]; then
                    resolved_note=" (${pf_dns_map[$norm_host]})"
                else
                    resolved_note=" (未解析)"
                fi
            fi
            geo_disp=""
            if geo_disp="$(_get_port_geoip_display "$lport")"; then
                geo_disp=" [地区:${geo_disp}]"
            else
                geo_disp=""
            fi
            st_tag=""
            [ "$state" = "off" ] && st_tag=" [停用]"
            ctr_tag=""
            if [ "$state" = "on" ]; then
                ctr_disp="$(_format_pf_counter_inline "$lport" "$proto")"
                [ -n "$ctr_disp" ] && ctr_tag=" | ${ctr_disp}"
            fi
            pf_lines+=("  ${lport}/${proto} -> ${thost}${resolved_note}:${tport} [${label:-pf_${lport}}]${geo_disp}${st_tag}${ctr_tag}")
        done
        if [ "${#pf_lines[@]}" -gt 0 ]; then
            printf '[端口转发]%s\n' "${pf_dns_mtime:+ (DNS: ${pf_dns_mtime})}"
            printf '%s\n' "${pf_lines[@]}"
        fi
    fi

    if [ "${#npm_lines[@]}" -gt 0 ]; then
        printf '[NPM] 自定义: %s\n' "${npm_lines[*]}"
    fi

    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        printf '%s[!] 旧版残留:%s\n' "$C_YELLOW" "$C_RESET"
        printf '%s\n' "$legacy_out" | sed 's/^/  - /'
    fi

    if [ "$verbose" -eq 1 ]; then
        printf '\n%s[nftables 详情]%s\n' "$C_BOLD" "$C_RESET"
        if command -v nft >/dev/null 2>&1; then
            if [ "$nft_perm_err" -eq 1 ]; then
                if [ "$SETIP_NO_ROOT_CHECK" != "1" ] && [ "$(id -u)" -ne 0 ]; then
                    printf '  权限不足，无法读取 nftables（建议 sudo）\n'
                else
                    printf '  读取 nftables 失败%s\n' "${nft_err_msg:+ (${nft_err_msg})}"
                fi
            else
                printf '  -- table inet %s --\n' "$NFT_TABLE"
                if [ "$fw_table_loaded" -eq 1 ]; then
                    _print_nft_table_chains inet "$NFT_TABLE"
                else
                    printf '  未加载\n'
                fi
                printf '  -- table ip %s --\n' "$PF_NFT_TABLE"
                if [ "$pf_table_loaded" -eq 1 ]; then
                    _print_nft_table_chains ip "$PF_NFT_TABLE"
                else
                    printf '  未加载\n'
                fi
            fi
        fi
        if [ -f "$LOG_FILE" ] && [ -r "$LOG_FILE" ]; then
            printf '\n%s[更新日志 (%s)]%s\n' "$C_BOLD" "$LOG_FILE" "$C_RESET"
            tail -n 20 "$LOG_FILE" || true
        fi
        if [ -f "$PF_LOG_FILE" ] && [ -r "$PF_LOG_FILE" ]; then
            printf '\n%s[DNS 日志 (%s)]%s\n' "$C_BOLD" "$PF_LOG_FILE" "$C_RESET"
            tail -n 10 "$PF_LOG_FILE" || true
        fi
    fi
}

run_ip_test() {
    local ip="${1:-}"
    local port="${2:-}"
    _trim_var ip
    _trim_var port

    if [ -z "$ip" ]; then
        log_err "用法: setip test <IP地址> [端口号]"
        return 1
    fi
    if [ "$ip" = "-h" ] || [ "$ip" = "--help" ]; then
        print_help
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        log_err "未安装 python3"
        return 1
    fi
    if [ -n "$port" ] && ! is_valid_port "$port"; then
        log_err "无效端口: ${port}"
        return 1
    fi

    if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
        log_err "配置文件 ${CONF_FILE} 不可读（建议 sudo setip test ...）"
        return 1
    fi
    if ! load_config_readonly; then
        log_err "${CONFIG_LOAD_ERR:-加载配置失败}"
        return 1
    fi

    if [ ! -d "$CACHE_DIR" ] || [ ! -s "${CACHE_DIR}/china.txt" ]; then
        log_err "本地 IP 缓存不存在 (${CACHE_DIR}/china.txt)，请先执行 setip apply"
        return 1
    fi

    local -A need_cache_map=()
    local -a missing_cache_files=()
    local r="" codes_str="" target="" state="" norm_codes="" tok="" resolved="" mapped="" rf=""
    local -a carr=()
    if [ "$ENABLE_NPM" = "yes" ]; then
        need_cache_map["cn.txt"]=1
    fi
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes_str target state || continue
        [ "$state" = "off" ] && continue
        if is_port_target "$target"; then
            [ "$ENABLE_FW" = "yes" ] || continue
        else
            [ "$ENABLE_NPM" = "yes" ] || continue
        fi
        norm_codes="$(normalize_list_input "$codes_str")"
        IFS=' ' read -ra carr <<< "$norm_codes" || true
        for tok in ${carr[@]+"${carr[@]}"}; do
            _trim_var tok
            [ -z "$tok" ] && continue
            if resolved="$(resolve_region_token "$tok" 2>/dev/null)"; then
                if [ "$resolved" = "cn" ]; then
                    need_cache_map["cn.txt"]=1
                else
                    mapped="${PROV_SHORT_TO_CODE[$resolved]:-}"
                    if [[ "$mapped" =~ ^[0-9]{6}$ ]]; then
                        need_cache_map["${mapped}.txt"]=1
                    fi
                fi
            fi
        done
    done
    if [ "${#need_cache_map[@]}" -gt 0 ]; then
        local -a sorted_need=()
        mapfile -t sorted_need < <(printf '%s\n' "${!need_cache_map[@]}" | LC_ALL=C sort)
        for rf in "${sorted_need[@]}"; do
            if [ -n "$rf" ] && [ ! -s "${CACHE_DIR}/${rf}" ]; then
                missing_cache_files+=("$rf")
            fi
        done
    fi
    if [ "${#missing_cache_files[@]}" -gt 0 ]; then
        log_warn "缺少部分地区缓存 (${missing_cache_files[*]})，未命中规则将判为 UNKNOWN"
    fi
    if { [ "$ENABLE_FW" = "yes" ] && module_is_dirty fw; } || { [ "$ENABLE_NPM" = "yes" ] && module_is_dirty npm; }; then
        log_warn "存在未应用变更，当前按 geoip.conf 最新配置测试"
    fi

    local rules_str="" detected_ssh_ports=""
    if [ "${#RULES[@]}" -gt 0 ]; then
        rules_str="$(printf '%s\n' "${RULES[@]}")"
    fi
    if declare -F ensure_ssh_ports_cached >/dev/null 2>&1; then
        ensure_ssh_ports_cached
    fi
    detected_ssh_ports="${CACHED_SSH_PORTS:-}"
    if [ -z "$detected_ssh_ports" ]; then
        detected_ssh_ports="$(detect_ssh_ports_cached 2>/dev/null || true)"
    fi

    _acquire_setip_shared_lock || return 1
    local test_rc=0
    SETIP_ENGINE_MODE="test_ip" \
    TEST_IP="$ip" \
    TEST_PORT="$port" \
    SRC_DIR="$CACHE_DIR" \
    RULES_STR="$rules_str" \
    EXTRA_ALLOW="$EXTRA_ALLOW" \
    LOCAL_ALLOW="$LOCAL_ALLOW" \
    IPV6_MODE="$IPV6_MODE" \
    ENABLE_FW="$ENABLE_FW" \
    ENABLE_NPM="$ENABLE_NPM" \
    NPM_ALL_PROVINCES="$NPM_ALL_PROVINCES" \
    DETECTED_SSH_PORTS="$detected_ssh_ports" \
    run_engine_mode "test_ip" || test_rc=$?
    _release_setip_shared_lock
    return "$test_rc"
}

# ==================== 共享加锁 CRUD 辅助与非交互子命令 ====================
_json_print_kv() {
    python3 - "$@" <<'PY'
import json, sys
out = {}
for item in sys.argv[1:]:
    k, _, v = item.partition("=")
    if k.endswith(":bool"):
        out[k[:-5]] = v.lower() in ("1", "true", "yes", "on")
    elif k.endswith(":int"):
        out[k[:-4]] = int(v)
    else:
        out[k] = v
print(json.dumps(out, ensure_ascii=False))
PY
}

_print_help_maybe_json() {
    local is_json="${1:-0}"
    if [ "$is_json" -eq 1 ]; then
        HELP_TEXT="$(print_help)" python3 - <<'PY'
import json, os
print(json.dumps({"ok": True, "help": os.environ.get("HELP_TEXT", "")}, ensure_ascii=False))
PY
    else
        print_help
    fi
}

# 严格预扫描 --json（跳过带值选项的参数并在 -- 处停止，防止将 --label --json 误判为 JSON 模式）
_detect_json_flag_strict() {
    local val_opts_pat="${1:-}"
    shift || true
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --) return 1 ;;
            --json) return 0 ;;
            --with-geoip)
                if [ "$#" -ge 2 ] && [[ "${2:-}" != -* ]]; then
                    shift
                fi
                ;;
            --*=*) ;;
            --*)
                if [ -n "$val_opts_pat" ] && [[ ",${val_opts_pat}," == *,"${1}",* ]]; then
                    [ "$#" -ge 2 ] && shift
                fi
                ;;
        esac
        shift
    done
    return 1
}

_cli_log_ok() {
    local json_out="$1"
    local msg="$2"
    if [ "$json_out" -eq 1 ]; then
        log_ok "$msg" >&2
    else
        log_ok "$msg"
    fi
}

_cli_fail() {
    local json_out="$1"
    local msg="$2"
    log_err "$msg"
    if [ "$json_out" -eq 1 ]; then
        _json_print_kv "ok:bool=false" "changed:bool=false" "error=${msg}"
    fi
}

_cli_run_apply() {
    local json_out="$1"
    local fn="$2"
    shift 2
    if [ "$json_out" -eq 1 ]; then
        "$fn" "$@" >&2
    else
        "$fn" "$@"
    fi
}

setip_fw_del_indices_locked() {
    local del_str="${1:-}"
    local do_apply="${2:-0}"
    require_root || return 1
    _acquire_setip_lock || return 1
    local rc=0
    local -A del_map=()
    local idx
    for idx in $del_str; do
        [[ "$idx" =~ ^[0-9]+$ ]] && del_map[$idx]=1
    done
    local -a prev_rules=("${RULES[@]+"${RULES[@]}"}")
    local -a next_rules=()
    local i
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        [ -n "${del_map[$i]:-}" ] && continue
        next_rules+=("${RULES[$i]}")
    done
    RULES=()
    if [ "${#next_rules[@]}" -gt 0 ]; then
        RULES=("${next_rules[@]}")
    fi
    if ! save_config; then
        RULES=("${prev_rules[@]+"${prev_rules[@]}"}")
        _release_setip_lock
        return 1
    fi
    if [ "$do_apply" = "1" ]; then
        apply_fw_only prefer_cache || rc=$?
    fi
    _release_setip_lock
    return "$rc"
}

setip_fw_toggle_indices_locked() {
    local tog_str="${1:-}"
    local explicit_state="${2:-}"
    local do_apply="${3:-0}"
    require_root || return 1
    _acquire_setip_lock || return 1
    local rc=0
    local -a prev_rules=("${RULES[@]+"${RULES[@]}"}") ok_msgs=()
    local idx codes target state new_state pt msg
    local -a pts=()
    for idx in $tog_str; do
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        [ "${#idx}" -le 9 ] || continue
        [ "$((10#$idx))" -lt "${#RULES[@]}" ] || continue
        _parse_fw_rule "${RULES[$idx]}" codes target state || continue
        if [ -n "$explicit_state" ]; then
            new_state="$explicit_state"
        elif [ "$state" = "off" ]; then
            new_state="on"
        else
            new_state="off"
        fi
        if [ "$new_state" = "on" ] && [ "$state" != "on" ]; then
            read -ra pts <<< "$(normalize_list_input "$target")"
            for pt in ${pts[@]+"${pts[@]}"}; do
                if port_exists_in_rules "$pt" "$idx"; then
                    log_err "无法启用规则 #${idx}：端口 ${pt} 与已启用规则冲突"
                    RULES=("${prev_rules[@]+"${prev_rules[@]}"}")
                    _release_setip_lock
                    return 1
                fi
            done
        fi
        RULES[$idx]="$(_format_fw_rule "$codes" "$target" "$new_state")"
        ok_msgs+=("规则 ${target}: ${new_state}")
    done
    if ! save_config; then
        RULES=("${prev_rules[@]+"${prev_rules[@]}"}")
        _release_setip_lock
        return 1
    fi
    for msg in ${ok_msgs[@]+"${ok_msgs[@]}"}; do
        log_ok "$msg"
    done
    if [ "$do_apply" = "1" ]; then
        apply_fw_only prefer_cache || rc=$?
    fi
    _release_setip_lock
    return "$rc"
}

setip_pf_del_indices_locked() {
    local del_str="${1:-}"
    local do_apply="${2:-0}"
    require_root || return 1
    _acquire_setip_lock || return 1
    local rc=0
    local -A del_map=()
    local idx
    for idx in $del_str; do
        [[ "$idx" =~ ^[0-9]+$ ]] && del_map[$idx]=1
    done
    local -a prev_pf=("${PF_RULES[@]+"${PF_RULES[@]}"}")
    local -a next_pf=()
    local i
    for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
        [ -n "${del_map[$i]:-}" ] && continue
        next_pf+=("${PF_RULES[$i]}")
    done
    PF_RULES=()
    if [ "${#next_pf[@]}" -gt 0 ]; then
        PF_RULES=("${next_pf[@]}")
    fi
    if ! save_config; then
        PF_RULES=("${prev_pf[@]+"${prev_pf[@]}"}")
        _release_setip_lock
        return 1
    fi
    if [ "$do_apply" = "1" ]; then
        apply_pf_only || rc=$?
    fi
    _release_setip_lock
    return "$rc"
}

setip_pf_toggle_indices_locked() {
    local tog_str="${1:-}"
    local explicit_state="${2:-}"
    local do_apply="${3:-0}"
    require_root || return 1
    _acquire_setip_lock || return 1
    local rc=0
    local -a prev_pf=("${PF_RULES[@]+"${PF_RULES[@]}"}") ok_msgs=()
    local idx lport thost tport proto label state new_state msg
    for idx in $tog_str; do
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        [ "${#idx}" -le 9 ] || continue
        [ "$((10#$idx))" -lt "${#PF_RULES[@]}" ] || continue
        _parse_pf_rule "${PF_RULES[$idx]}" lport thost tport proto label state || continue
        if [ -n "$explicit_state" ]; then
            new_state="$explicit_state"
        elif [ "$state" = "off" ]; then
            new_state="on"
        else
            new_state="off"
        fi
        if [ "$new_state" = "on" ] && [ "$state" != "on" ]; then
            if [ "${SETIP_FORCE:-0}" != "1" ] && { [ "$proto" = "tcp" ] || [ "$proto" = "both" ]; } && _is_ssh_port "$lport"; then
                log_err "禁止启用转发 SSH 端口规则: ${lport}/${proto}"
                PF_RULES=("${prev_pf[@]+"${prev_pf[@]}"}")
                _release_setip_lock
                return 1
            fi
            if pf_port_proto_exists "$lport" "$proto" "$idx"; then
                log_err "无法启用 ${lport}/${proto}：与已启用规则冲突"
                PF_RULES=("${prev_pf[@]+"${prev_pf[@]}"}")
                _release_setip_lock
                return 1
            fi
        fi
        PF_RULES[$idx]="$(_format_pf_rule "$lport" "$thost" "$tport" "$proto" "$label" "$new_state")"
        ok_msgs+=("转发 ${lport}/${proto}: ${new_state}")
    done
    if ! save_config; then
        PF_RULES=("${prev_pf[@]+"${prev_pf[@]}"}")
        _release_setip_lock
        return 1
    fi
    for msg in ${ok_msgs[@]+"${ok_msgs[@]}"}; do
        log_ok "$msg"
    done
    if [ "$do_apply" = "1" ]; then
        apply_pf_only || rc=$?
    fi
    _release_setip_lock
    return "$rc"
}

setip_npm_del_indices_locked() {
    local del_str="${1:-}"
    local do_apply="${2:-0}"
    require_root || return 1
    _acquire_setip_lock || return 1
    local rc=0
    local -A del_map=()
    local -a del_targets=()
    local idx _dc _dt _ds
    for idx in $del_str; do
        if [[ "$idx" =~ ^[0-9]+$ ]]; then
            del_map[$idx]=1
            if [ "$((10#$idx))" -lt "${#RULES[@]}" ] && _parse_fw_rule "${RULES[$idx]}" _dc _dt _ds; then
                ! is_port_target "$_dt" && del_targets+=("${_dt}.conf")
            fi
        fi
    done
    local -a prev_rules=("${RULES[@]+"${RULES[@]}"}")
    local -a next_rules=()
    local i
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        [ -n "${del_map[$i]:-}" ] && continue
        next_rules+=("${RULES[$i]}")
    done
    RULES=()
    if [ "${#next_rules[@]}" -gt 0 ]; then
        RULES=("${next_rules[@]}")
    fi
    if ! save_config; then
        RULES=("${prev_rules[@]+"${prev_rules[@]}"}")
        _release_setip_lock
        return 1
    fi
    if [ "$do_apply" = "1" ]; then
        if [ "$ENABLE_NPM" = "yes" ]; then
            apply_npm_only prefer_cache || rc=$?
        elif [ "${#del_targets[@]}" -gt 0 ]; then
            remove_specific_npm_confs "${del_targets[@]}" || rc=$?
        fi
    fi
    _release_setip_lock
    return "$rc"
}

setip_npm_toggle_indices_locked() {
    local tog_str="${1:-}"
    local explicit_state="${2:-}"
    local do_apply="${3:-0}"
    require_root || return 1
    _acquire_setip_lock || return 1
    local rc=0
    local -a prev_rules=("${RULES[@]+"${RULES[@]}"}") ok_msgs=() off_targets=() on_targets=()
    # shellcheck disable=SC2034
    local idx codes target state new_state j oc ot os msg
    for idx in $tog_str; do
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        [ "${#idx}" -le 9 ] || continue
        [ "$((10#$idx))" -lt "${#RULES[@]}" ] || continue
        _parse_fw_rule "${RULES[$idx]}" codes target state || continue
        if [ -n "$explicit_state" ]; then
            new_state="$explicit_state"
        elif [ "$state" = "off" ]; then
            new_state="on"
        else
            new_state="off"
        fi
        if [ "$new_state" = "on" ] && [ "$state" != "on" ]; then
            for ((j = 0; j < ${#RULES[@]}; j++)); do
                [ "$j" -eq "$idx" ] && continue
                _parse_fw_rule "${RULES[$j]}" oc ot os || continue
                if [ "$os" = "on" ] && ! is_port_target "$ot" && [ "${ot,,}" = "${target,,}" ]; then
                    log_err "无法启用 ${target}.conf：同名自定义组已处于启用状态"
                    RULES=("${prev_rules[@]+"${prev_rules[@]}"}")
                    _release_setip_lock
                    return 1
                fi
            done
        fi
        RULES[$idx]="$(_format_fw_rule "$codes" "$target" "$new_state")"
        if [ "$new_state" = "off" ]; then
            off_targets+=("${target}.conf")
        else
            on_targets+=("${target}.conf")
        fi
        ok_msgs+=("NPM 组 ${target}.conf: ${new_state}")
    done
    if ! save_config; then
        RULES=("${prev_rules[@]+"${prev_rules[@]}"}")
        _release_setip_lock
        return 1
    fi
    for msg in ${ok_msgs[@]+"${ok_msgs[@]}"}; do
        log_ok "$msg"
    done
    if [ "$do_apply" = "1" ]; then
        if [ "$ENABLE_NPM" = "yes" ]; then
            apply_npm_only prefer_cache || rc=$?
        elif [ "${#on_targets[@]}" -gt 0 ]; then
            log_err "当前 ENABLE_NPM=no，无法应用启用规则（请先执行 setip npm toggle on）"
            rc=1
        elif [ "${#off_targets[@]}" -gt 0 ]; then
            remove_specific_npm_confs "${off_targets[@]}" || rc=$?
        fi
    fi
    _release_setip_lock
    return "$rc"
}

_resolve_fw_rule_target_idx() {
    local query="$1"
    local -a fw_indices=()
    local i r codes target state norm_q
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        r="${RULES[$i]}"
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target state || continue
        if is_port_target "$target"; then
            fw_indices+=("$i")
        fi
    done

    # 显式 #N 仅按 1-based 序号解析，消除与端口号的歧义
    if [[ "$query" =~ ^#([1-9][0-9]{0,8})$ ]]; then
        local explicit_n="${BASH_REMATCH[1]}"
        if [ "$((10#$explicit_n))" -le "${#fw_indices[@]}" ]; then
            printf '%d' "${fw_indices[$((10#$explicit_n - 1))]}"
            return 0
        fi
        return 1
    fi

    local port_match_idx="" idx_match_idx="" pt=""
    norm_q="$(normalize_list_input "$query")"
    for i in ${fw_indices[@]+"${fw_indices[@]}"}; do
        _parse_fw_rule "${RULES[$i]}" codes target state || continue
        if [ "$(normalize_list_input "$target")" = "$norm_q" ]; then
            port_match_idx="$i"
            break
        fi
    done
    if [ -z "$port_match_idx" ]; then
        for i in ${fw_indices[@]+"${fw_indices[@]}"}; do
            _parse_fw_rule "${RULES[$i]}" codes target state || continue
            for pt in $(normalize_list_input "$target"); do
                if [ "$pt" = "$query" ]; then
                    port_match_idx="$i"
                    break 2
                fi
            done
        done
    fi

    if [[ "$query" =~ ^[1-9][0-9]{0,8}$ ]] && [ "$((10#$query))" -le "${#fw_indices[@]}" ]; then
        idx_match_idx="${fw_indices[$((10#$query - 1))]}"
    fi

    if [ -n "$port_match_idx" ] && [ -n "$idx_match_idx" ] && [ "$port_match_idx" != "$idx_match_idx" ]; then
        log_err "目标 '${query}' 存在歧义（同时匹配端口 ${query} 与序号 #${query}），请使用 '#${query}' 指定序号"
        return 2
    fi
    if [ -n "$port_match_idx" ]; then
        printf '%d' "$port_match_idx"
        return 0
    fi
    if [ -n "$idx_match_idx" ]; then
        printf '%d' "$idx_match_idx"
        return 0
    fi
    return 1
}

_cli_fw() {
    local sub="${1:-list}"
    [ "$#" -gt 0 ] && shift
    local do_replace=0 do_apply=0 json_out=0
    if _detect_json_flag_strict "" "$sub" "$@"; then
        json_out=1
    fi
    if [ "$sub" = "-h" ] || [ "$sub" = "--help" ]; then
        _print_help_maybe_json "$json_out"
        return 0
    fi

    local -a pos=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --)
                shift
                while [ "$#" -gt 0 ]; do
                    pos+=("$1")
                    shift
                done
                break
                ;;
            --replace) do_replace=1 ;;
            --apply) do_apply=1 ;;
            --force|-f) SETIP_FORCE="1" ;;
            --json) json_out=1 ;;
            -h|--help) _print_help_maybe_json "$json_out"; return 0 ;;
            -*)
                _cli_fail "$json_out" "未知参数: $1"
                return 1
                ;;
            *) pos+=("$1") ;;
        esac
        shift
    done

    case "$sub" in
        list)
            if [ "${#pos[@]}" -ne 0 ]; then
                _cli_fail "$json_out" "用法: setip fw list [--json]"
                return 1
            fi
            if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
                _cli_fail "$json_out" "配置文件 ${CONF_FILE} 不可读（建议 sudo）"
                return 1
            fi
            if ! load_config_readonly; then
                _cli_fail "$json_out" "${CONFIG_LOAD_ERR:-加载配置失败}"
                return 1
            fi
            if [ "$json_out" -eq 1 ]; then
                local fw_paused="false"
                _is_module_paused fw && fw_paused="true"
                local -a fw_json_args=()
                local i r codes target state idx_disp=0
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    r="${RULES[$i]}"
                    [ -z "${r//[[:space:]]/}" ] && continue
                    _parse_fw_rule "$r" codes target state || continue
                    if is_port_target "$target"; then
                        idx_disp=$((idx_disp + 1))
                        target="$(normalize_list_input "$target")"
                        codes="${codes//$'\t'/ }"
                        state="${state//$'\t'/ }"
                        fw_json_args+=("$idx_disp" "$target" "$codes" "$state")
                    fi
                done
                FW_ENABLE="$ENABLE_FW" FW_PAUSED="$fw_paused" python3 - "${fw_json_args[@]+"${fw_json_args[@]}"}" <<'PY'
import json, os, sys
rules = []
args = sys.argv[1:]
for i in range(0, len(args), 4):
    idx, ports, regions, state = args[i:i+4]
    rules.append({
        "index": int(idx),
        "ports": ports,
        "regions": regions,
        "enabled": (state == "on"),
        "state": state,
    })
print(json.dumps({
    "ok": True,
    "enabled": os.environ["FW_ENABLE"] == "yes",
    "enable_fw": os.environ["FW_ENABLE"] == "yes",
    "paused": os.environ["FW_PAUSED"] == "true",
    "rules": rules,
}, ensure_ascii=False))
PY
            else
                refresh_nft_rule_counters
                local i r codes target state idx_disp=0 ctr_disp
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    r="${RULES[$i]}"
                    [ -z "${r//[[:space:]]/}" ] && continue
                    _parse_fw_rule "$r" codes target state || continue
                    if is_port_target "$target"; then
                        idx_disp=$((idx_disp + 1))
                        ctr_disp=""
                        [ "$state" = "on" ] && ctr_disp="$(_format_fw_counter_inline "$target")"
                        printf '[%d] %s -> %s%s%s\n' "$idx_disp" "$target" "$(format_regions_display "$codes")" \
                            "$([ "$state" = "off" ] && printf ' [停用]' || true)" \
                            "${ctr_disp:+ | ${ctr_disp}}"
                    fi
                done
                [ "$idx_disp" -eq 0 ] && printf '（暂无端口限制规则）\n'
            fi
            ;;
        add)
            if [ "${#pos[@]}" -ne 2 ]; then
                _cli_fail "$json_out" "用法: setip fw add <端口/段> <地区> [--replace] [--apply] [--force] [--json]"
                return 1
            fi
            local raw_ports="${pos[0]}" raw_regions="${pos[1]}"
            local norm_ports="" parsed_regions=""
            if ! norm_ports="$(normalize_port_list "$raw_ports")"; then
                _cli_fail "$json_out" "端口格式无效: ${raw_ports}"
                return 1
            fi
            if ! parsed_regions="$(parse_regions_input "$raw_regions")"; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=地区参数无效: ${raw_regions}"
                return 1
            fi

            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi

            local -a p_toks=()
            local pt i j
            read -ra p_toks <<< "$norm_ports"
            for ((i = 0; i < ${#p_toks[@]}; i++)); do
                for ((j = i + 1; j < ${#p_toks[@]}; j++)); do
                    if _ports_overlap "${p_toks[$i]}" "${p_toks[$j]}"; then
                        _cli_fail "$json_out" "输入端口重复或重叠: ${p_toks[$i]} vs ${p_toks[$j]}"
                        _release_setip_lock
                        return 1
                    fi
                done
            done

            if [ "$ENABLE_NPM" = "yes" ] && [ "${SETIP_FORCE:-0}" != "1" ]; then
                for pt in "${p_toks[@]}"; do
                    if _ports_overlap "$pt" "443"; then
                        _cli_fail "$json_out" "当前已开启 NPM，防火墙限制 443 会覆盖站点规则（如需强制执行请加 --force）"
                        _release_setip_lock
                        return 1
                    fi
                done
            fi

            local r codes target state exact_match_idx=-1
            for ((i = 0; i < ${#RULES[@]}; i++)); do
                r="${RULES[$i]}"
                [ -z "${r//[[:space:]]/}" ] && continue
                _parse_fw_rule "$r" codes target state || continue
                if [ "$state" = "on" ] && is_port_target "$target" && [ "$(normalize_list_input "$target")" = "$norm_ports" ]; then
                    exact_match_idx="$i"
                    break
                fi
            done

            if [ "$exact_match_idx" -ge 0 ]; then
                _parse_fw_rule "${RULES[$exact_match_idx]}" codes target state
                if _codes_equal "$codes" "$parsed_regions"; then
                    _cli_log_ok "$json_out" "规则已存在: ${norm_ports} -> $(format_regions_display "$parsed_regions")"
                    local apply_rc=0 applied_str="false"
                    if [ "$do_apply" -eq 1 ]; then
                        if _cli_run_apply "$json_out" apply_fw_only prefer_cache; then
                            applied_str="true"
                        else
                            apply_rc=$?
                        fi
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$apply_rc" -eq 0 ]; then
                            _json_print_kv "ok:bool=true" "action=add" "changed:bool=false" "applied:bool=${applied_str}" "ports=${norm_ports}" "regions=${parsed_regions}"
                        else
                            local _fw_err="应用防火墙规则失败"
                            [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _fw_err="防火墙当前处于暂停状态，未应用规则"
                            [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "unconfirmed" ] && _fw_err="防火墙存在未确认回滚标记，未应用规则"
                            _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_fw_err}"
                        fi
                    fi
                    return "$apply_rc"
                elif [ "$do_replace" -eq 0 ]; then
                    _cli_fail "$json_out" "端口冲突: ${norm_ports} 已配置为 ${codes}（如需覆盖请加 --replace）"
                    _release_setip_lock
                    return 1
                fi
            fi

            if [ "$do_replace" -eq 1 ]; then
                local -a next_rules=()
                local -a kept_toks=()
                local rt_tok overlap
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    r="${RULES[$i]}"
                    [ -z "${r//[[:space:]]/}" ] && continue
                    _parse_fw_rule "$r" codes target state || { next_rules+=("$r"); continue; }
                    if is_port_target "$target"; then
                        kept_toks=()
                        for rt_tok in $(normalize_list_input "$target"); do
                            overlap=0
                            for pt in "${p_toks[@]}"; do
                                if _ports_overlap "$rt_tok" "$pt"; then
                                    overlap=1
                                    break
                                fi
                            done
                            [ "$overlap" -eq 0 ] && kept_toks+=("$rt_tok")
                        done
                        if [ "${#kept_toks[@]}" -gt 0 ]; then
                            next_rules+=("$(_format_fw_rule "$codes" "${kept_toks[*]}" "$state")")
                        fi
                    else
                        next_rules+=("$r")
                    fi
                done
                RULES=("${next_rules[@]+"${next_rules[@]}"}")
            else
                for pt in "${p_toks[@]}"; do
                    if port_exists_in_rules "$pt"; then
                        _cli_fail "$json_out" "端口冲突: ${pt} 已被现有规则占用（如需覆盖请加 --replace）"
                        _release_setip_lock
                        return 1
                    fi
                done
            fi

            RULES+=("$(_format_fw_rule "$parsed_regions" "$norm_ports" "on")")
            ENABLE_FW="yes"
            if ! save_config; then
                _release_setip_lock
                _cli_fail "$json_out" "保存配置失败"
                return 1
            fi
            _cli_log_ok "$json_out" "已添加端口限制: ${norm_ports} -> $(format_regions_display "$parsed_regions")"
            local apply_rc=0 applied_str="false"
            if [ "$do_apply" -eq 1 ]; then
                if _cli_run_apply "$json_out" apply_fw_only prefer_cache; then
                    applied_str="true"
                else
                    apply_rc=$?
                fi
            fi
            _release_setip_lock
            if [ "$json_out" -eq 1 ]; then
                if [ "$apply_rc" -eq 0 ]; then
                    _json_print_kv "ok:bool=true" "action=add" "changed:bool=true" "applied:bool=${applied_str}" "ports=${norm_ports}" "regions=${parsed_regions}"
                else
                    local _fw_err="应用防火墙规则失败"
                    [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _fw_err="防火墙当前处于暂停状态，配置已保存但未应用"
                    [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "unconfirmed" ] && _fw_err="防火墙存在未确认回滚标记，配置已保存但未应用"
                    _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_fw_err}"
                fi
            fi
            return "$apply_rc"
            ;;
        del)
            if [ "${#pos[@]}" -ne 1 ]; then
                _cli_fail "$json_out" "用法: setip fw del <端口/段|序号> [--apply] [--json]"
                return 1
            fi
            local target_arg="${pos[0]}"
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local match_idx="" res_rc=0
            match_idx="$(_resolve_fw_rule_target_idx "$target_arg")" || res_rc=$?
            if [ "$res_rc" -ne 0 ]; then
                if [ "$res_rc" -eq 2 ]; then
                    [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=目标存在序号与端口歧义: ${target_arg}"
                else
                    _cli_fail "$json_out" "未找到匹配的防火墙规则: ${target_arg}"
                fi
                _release_setip_lock
                return 1
            fi
            local codes target state
            _parse_fw_rule "${RULES[$match_idx]}" codes target state
            local -a toks=() kept=()
            read -ra toks <<< "$(normalize_list_input "$target")"
            if is_valid_port_or_range "$target_arg" && [ "${#toks[@]}" -gt 1 ]; then
                local t
                for t in "${toks[@]}"; do
                    [ "$t" != "$target_arg" ] && kept+=("$t")
                done
                if [ "${#kept[@]}" -gt 0 ] && [ "${#kept[@]}" -lt "${#toks[@]}" ]; then
                    RULES[$match_idx]="$(_format_fw_rule "$codes" "${kept[*]}" "$state")"
                    if ! save_config; then
                        _release_setip_lock
                        _cli_fail "$json_out" "保存配置失败"
                        return 1
                    fi
                    _cli_log_ok "$json_out" "已从规则移除端口 ${target_arg}"
                    local apply_rc=0 applied_str="false"
                    if [ "$do_apply" -eq 1 ]; then
                        if _cli_run_apply "$json_out" apply_fw_only prefer_cache; then
                            applied_str="true"
                        else
                            apply_rc=$?
                        fi
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$apply_rc" -eq 0 ]; then
                            _json_print_kv "ok:bool=true" "action=del" "applied:bool=${applied_str}" "target=${target_arg}"
                        else
                            local _fw_err="应用防火墙规则失败"
                            [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _fw_err="防火墙当前处于暂停状态，配置已保存但未应用"
                            _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_fw_err}"
                        fi
                    fi
                    return "$apply_rc"
                fi
            fi
            local del_rc=0 applied_str="false"
            if _cli_run_apply "$json_out" setip_fw_del_indices_locked "$match_idx" "$do_apply"; then
                [ "$do_apply" -eq 1 ] && applied_str="true"
            else
                del_rc=$?
            fi
            _release_setip_lock
            if [ "$del_rc" -eq 0 ]; then
                _cli_log_ok "$json_out" "已删除端口规则: ${target}"
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=true" "action=del" "applied:bool=${applied_str}" "target=${target}"
            elif [ "$json_out" -eq 1 ]; then
                local _fw_err="删除或应用防火墙规则失败"
                [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _fw_err="防火墙当前处于暂停状态，配置已保存但未应用"
                _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_fw_err}"
            fi
            return "$del_rc"
            ;;
        toggle)
            if [ "${#pos[@]}" -gt 2 ]; then
                _cli_fail "$json_out" "用法: setip fw toggle [端口/段|序号] [on|off] [--apply] [--force] [--json]"
                return 1
            fi
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local p0="${pos[0]:-}" p1="${pos[1]:-}"
            local target_arg="" explicit=""
            case "${p0,,}" in
                ""|on|off)
                    [ -n "$p0" ] && explicit="${p0,,}"
                    if [ -n "$p1" ]; then
                        _cli_fail "$json_out" "参数格式错误"
                        _release_setip_lock
                        return 1
                    fi
                    local new_en=""
                    if [ "$explicit" = "on" ]; then
                        new_en="yes"
                    elif [ "$explicit" = "off" ]; then
                        new_en="no"
                    elif [ "$ENABLE_FW" = "yes" ]; then
                        new_en="no"
                    else
                        new_en="yes"
                    fi
                    ENABLE_FW="$new_en"
                    if ! save_config; then
                        _release_setip_lock
                        _cli_fail "$json_out" "保存配置失败"
                        return 1
                    fi
                    _cli_log_ok "$json_out" "防火墙总开关: ${ENABLE_FW}"
                    local apply_rc=0 applied_str="false"
                    if [ "$do_apply" -eq 1 ]; then
                        if _cli_run_apply "$json_out" apply_fw_only prefer_cache; then
                            applied_str="true"
                        else
                            apply_rc=$?
                        fi
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$apply_rc" -eq 0 ]; then
                            _json_print_kv "ok:bool=true" "action=toggle" "applied:bool=${applied_str}" "enable_fw:bool=${ENABLE_FW}"
                        else
                            local _fw_err="应用防火墙规则失败"
                            [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _fw_err="防火墙当前处于暂停状态，配置已保存但未应用"
                            _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_fw_err}"
                        fi
                    fi
                    return "$apply_rc"
                    ;;
                *)
                    target_arg="$p0"
                    if [ -n "$p1" ]; then
                        case "${p1,,}" in
                            on|off) explicit="${p1,,}" ;;
                            *)
                                _cli_fail "$json_out" "状态仅支持 on / off: ${p1}"
                                _release_setip_lock
                                return 1
                                ;;
                        esac
                    fi
                    local match_idx="" res_rc=0
                    match_idx="$(_resolve_fw_rule_target_idx "$target_arg")" || res_rc=$?
                    if [ "$res_rc" -ne 0 ]; then
                        if [ "$res_rc" -eq 2 ]; then
                            [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=目标存在序号与端口歧义: ${target_arg}"
                        else
                            _cli_fail "$json_out" "未找到匹配的防火墙规则: ${target_arg}"
                        fi
                        _release_setip_lock
                        return 1
                    fi
                    local tog_rc=0 applied_str="false"
                    if _cli_run_apply "$json_out" setip_fw_toggle_indices_locked "$match_idx" "$explicit" "$do_apply"; then
                        [ "$do_apply" -eq 1 ] && applied_str="true"
                    else
                        tog_rc=$?
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$tog_rc" -eq 0 ]; then
                            _json_print_kv "ok:bool=true" "action=toggle" "applied:bool=${applied_str}" "target=${target_arg}"
                        else
                            local _fw_err="切换或应用防火墙规则状态失败"
                            [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _fw_err="防火墙当前处于暂停状态，配置已保存但未应用"
                            _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_fw_err}"
                        fi
                    fi
                    return "$tog_rc"
                    ;;
            esac
            ;;
        *)
            _cli_fail "$json_out" "未知 fw 操作: ${sub}（支持 add|del|toggle|list）"
            return 1
            ;;
    esac
}

_resolve_pf_rule_target_idx() {
    local query="$1"
    local filter_proto="${2:-}"
    local -a pf_indices=()
    local i pfr lport thost tport proto label state
    for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
        pfr="${PF_RULES[$i]}"
        [ -z "${pfr//[[:space:]]/}" ] && continue
        _parse_pf_rule "$pfr" lport thost tport proto label state || continue
        pf_indices+=("$i")
    done

    if [[ "$query" =~ ^#([1-9][0-9]{0,8})$ ]]; then
        local explicit_n="${BASH_REMATCH[1]}"
        if [ "$((10#$explicit_n))" -le "${#pf_indices[@]}" ]; then
            printf '%d' "${pf_indices[$((10#$explicit_n - 1))]}"
            return 0
        fi
        return 1
    fi

    local q_port="$query" q_proto="$filter_proto"
    if [[ "$query" == */* ]]; then
        q_port="${query%%/*}"
        q_proto="${query#*/}"
        q_proto="${q_proto,,}"
        case "$q_proto" in
            tcp|udp|both) ;;
            *) return 1 ;;
        esac
    fi

    local -a matches=()
    for i in ${pf_indices[@]+"${pf_indices[@]}"}; do
        _parse_pf_rule "${PF_RULES[$i]}" lport thost tport proto label state || continue
        if [ "$lport" = "$q_port" ]; then
            if [ -z "$q_proto" ] || [ "$proto" = "$q_proto" ]; then
                matches+=("$i")
            fi
        fi
    done

    local idx_match=""
    if [[ "$query" != */* ]] && [[ "$query" =~ ^[1-9][0-9]{0,8}$ ]] && [ "$((10#$query))" -le "${#pf_indices[@]}" ]; then
        idx_match="${pf_indices[$((10#$query - 1))]}"
    fi

    if [ "${#matches[@]}" -eq 1 ]; then
        if [ -n "$idx_match" ] && [ "${matches[0]}" != "$idx_match" ]; then
            log_err "目标 '${query}' 存在歧义（同时匹配监听端口 ${query} 与序号 #${query}），请使用 '#${query}' 指定序号或 '${query}/协议' 指定端口"
            return 2
        fi
        printf '%d' "${matches[0]}"
        return 0
    elif [ "${#matches[@]}" -gt 1 ]; then
        local -a opts=()
        for i in "${matches[@]}"; do
            _parse_pf_rule "${PF_RULES[$i]}" lport thost tport proto label state || continue
            opts+=("${lport}/${proto}")
        done
        log_err "端口 ${q_port} 存在多条协议规则 (${opts[*]})，请指定端口/协议（如 ${opts[0]}）"
        return 2
    fi

    if [ -n "$idx_match" ]; then
        printf '%d' "$idx_match"
        return 0
    fi
    return 1
}

_cli_pf() {
    local sub="${1:-list}"
    [ "$#" -gt 0 ] && shift
    local proto="tcp" proto_set=0 label="" geoip="" no_probe=0 do_apply=0 json_out=0 explicit_tport=""
    if _detect_json_flag_strict "--proto,--label,--tport,--geoip" "$sub" "$@"; then
        json_out=1
    fi
    if [ "$sub" = "-h" ] || [ "$sub" = "--help" ]; then
        _print_help_maybe_json "$json_out"
        return 0
    fi

    local -a pos=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --)
                shift
                while [ "$#" -gt 0 ]; do
                    pos+=("$1")
                    shift
                done
                break
                ;;
            --proto)
                [ "$#" -ge 2 ] || { _cli_fail "$json_out" "--proto 缺少参数"; return 1; }
                proto="${2,,}"; proto_set=1; shift
                ;;
            --label=*)
                label="${1#--label=}"
                ;;
            --label)
                [ "$#" -ge 2 ] || { _cli_fail "$json_out" "--label 缺少参数"; return 1; }
                # 兼容既有契约：--label 后的 token 一律按字面量作为备注名（含 --json 这类以 - 开头的值，
                # tests/test_setip.sh 明确断言 --label --json 应写入备注名 "--json"）。
                # 但若该值恰好是已知选项，极可能是漏写备注名，给出提示避免 --apply 被静默吞掉。
                label="$2"
                case "$label" in
                    --apply|--force|--json|--no-probe|--replace|--with-geoip|--proto|--tport|--geoip)
                        log_warn "提示：--label 的值是 ${label}，已按字面量写入备注名；若本意是传入该选项，请改用 --label=备注名，或把 ${label} 放到 --label 之前"
                        ;;
                esac
                shift
                ;;
            --tport)
                [ "$#" -ge 2 ] || { _cli_fail "$json_out" "--tport 缺少参数"; return 1; }
                explicit_tport="$2"; shift
                ;;
            --geoip)
                [ "$#" -ge 2 ] || { _cli_fail "$json_out" "--geoip 缺少参数"; return 1; }
                geoip="$2"; shift
                ;;
            --with-geoip)
                if [ "$#" -ge 2 ] && [[ "${2:-}" != -* ]]; then
                    geoip="$2"; shift
                else
                    geoip="china"
                fi
                ;;
            --no-probe) no_probe=1 ;;
            --apply) do_apply=1 ;;
            --force|-f) SETIP_FORCE="1" ;;
            --json) json_out=1 ;;
            -h|--help) _print_help_maybe_json "$json_out"; return 0 ;;
            -*)
                _cli_fail "$json_out" "未知参数: $1"
                return 1
                ;;
            *) pos+=("$1") ;;
        esac
        shift
    done

    case "$proto" in
        tcp|udp|both) ;;
        *) _cli_fail "$json_out" "无效协议: ${proto}（支持 tcp/udp/both）"; return 1 ;;
    esac

    case "$sub" in
        list)
            if [ "${#pos[@]}" -ne 0 ]; then
                _cli_fail "$json_out" "用法: setip pf list [--json]"
                return 1
            fi
            if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
                _cli_fail "$json_out" "配置文件 ${CONF_FILE} 不可读（建议 sudo）"
                return 1
            fi
            if ! load_config_readonly; then
                _cli_fail "$json_out" "${CONFIG_LOAD_ERR:-加载配置失败}"
                return 1
            fi
            local -A pf_dns_map=()
            if [ -s "$PF_DNS_STATE" ]; then
                local dk="" dv=""
                while IFS=$'\t' read -r dk dv; do
                    [ -n "$dk" ] && [ -n "$dv" ] && pf_dns_map[$dk]="$dv"
                done < <(read_pf_dns_tsv 0 2>/dev/null || true)
            fi
            if [ "$json_out" -eq 1 ]; then
                local pf_paused="false"
                _is_module_paused pf && pf_paused="true"
                local -a pf_json_args=()
                local i pfr lport thost tport rp rl rstate idx_disp=0 nk rip
                for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                    pfr="${PF_RULES[$i]}"
                    [ -z "${pfr//[[:space:]]/}" ] && continue
                    _parse_pf_rule "$pfr" lport thost tport rp rl rstate || continue
                    idx_disp=$((idx_disp + 1))
                    rip=""
                    if ! is_ipv4_addr "$thost"; then
                        nk="${thost,,}"
                        while [[ "$nk" == *. ]]; do nk="${nk%.}"; done
                        rip="${pf_dns_map[$nk]:-}"
                    fi
                    lport="${lport//$'\t'/ }"
                    thost="${thost//$'\t'/ }"
                    rip="${rip//$'\t'/ }"
                    tport="${tport//$'\t'/ }"
                    rp="${rp//$'\t'/ }"
                    rl="${rl//$'\t'/ }"
                    rstate="${rstate//$'\t'/ }"
                    pf_json_args+=("$idx_disp" "$lport" "$thost" "$rip" "$tport" "$rp" "$rl" "$rstate")
                done
                PF_ENABLE="$ENABLE_PF" PF_PAUSED="$pf_paused" python3 - "${pf_json_args[@]+"${pf_json_args[@]}"}" <<'PY'
import json, os, sys
rules = []
args = sys.argv[1:]
for i in range(0, len(args), 8):
    idx, lport, thost, rip, tport, proto, label, state = args[i:i+8]
    rules.append({
        "index": int(idx),
        "lport": lport,
        "thost": thost,
        "resolved_ip": rip,
        "tport": tport,
        "proto": proto,
        "label": label,
        "enabled": (state == "on"),
        "state": state,
    })
print(json.dumps({
    "ok": True,
    "enabled": os.environ["PF_ENABLE"] == "yes",
    "enable_pf": os.environ["PF_ENABLE"] == "yes",
    "paused": os.environ["PF_PAUSED"] == "true",
    "rules": rules,
}, ensure_ascii=False))
PY
            else
                refresh_nft_rule_counters
                local i pfr lport thost tport rp rl rstate idx_disp=0 nk rip host_disp ctr_disp
                for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                    pfr="${PF_RULES[$i]}"
                    [ -z "${pfr//[[:space:]]/}" ] && continue
                    _parse_pf_rule "$pfr" lport thost tport rp rl rstate || continue
                    idx_disp=$((idx_disp + 1))
                    if is_ipv4_addr "$thost"; then
                        host_disp="${thost}:${tport}"
                    else
                        nk="${thost,,}"
                        while [[ "$nk" == *. ]]; do nk="${nk%.}"; done
                        rip="${pf_dns_map[$nk]:-}"
                        host_disp="${thost}${rip:+ (${rip})}:${tport}"
                    fi
                    ctr_disp=""
                    [ "$rstate" = "on" ] && ctr_disp="$(_format_pf_counter_inline "$lport" "$rp")"
                    printf '[%d] %s/%s -> %s [%s]%s%s\n' "$idx_disp" "$lport" "$rp" "$host_disp" "${rl:-pf_${lport}}" \
                        "$([ "$rstate" = "off" ] && printf ' [停用]' || true)" \
                        "${ctr_disp:+ | ${ctr_disp}}"
                done
                [ "$idx_disp" -eq 0 ] && printf '（暂无端口转发规则）\n'
            fi
            ;;
        add)
            if [ "${#pos[@]}" -lt 2 ] || [ "${#pos[@]}" -gt 3 ] || { [ -n "$explicit_tport" ] && [ "${#pos[@]}" -gt 2 ]; }; then
                _cli_fail "$json_out" "用法: setip pf add <监听端口/段> <目标主机> [目标端口/same] [--tport 目标端口] [--proto tcp|udp|both] [--label 备注] [--geoip 地区|--with-geoip [地区]] [--no-probe] [--apply] [--force] [--json]"
                return 1
            fi
            local in_lport="${pos[0]}" in_host="${pos[1]}" in_tport="${explicit_tport:-${pos[2]:-}}"
            if [ -z "$in_tport" ]; then
                if [[ "$in_lport" == *-* ]]; then
                    in_tport="same"
                else
                    in_tport="$in_lport"
                fi
            fi
            if ! is_valid_port_or_range "$in_lport"; then
                _cli_fail "$json_out" "监听端口无效: ${in_lport}"
                return 1
            fi
            if ! is_valid_pf_host "$in_host"; then
                _cli_fail "$json_out" "目标地址无效: ${in_host}"
                return 1
            fi
            if ! _validate_pf_tport_for_lport "$in_lport" "$in_tport"; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=目标端口无效: ${in_tport}"
                return 1
            fi
            [ "${in_tport,,}" = "same" ] && in_tport="same"
            local label_explicit=0
            [ -n "$label" ] && label_explicit=1
            [ -n "$label" ] || label="pf_${in_lport}"
            if ! _is_valid_pf_label "$label"; then
                _cli_fail "$json_out" "备注名无效: ${label}"
                return 1
            fi

            local parsed_geo=""
            if [ -n "$geoip" ]; then
                if ! parsed_geo="$(parse_regions_input "$geoip")"; then
                    [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=地区参数无效: ${geoip}"
                    return 1
                fi
            fi

            if [ "${SETIP_FORCE:-0}" != "1" ] && { [ "$proto" = "tcp" ] || [ "$proto" = "both" ]; } && _is_ssh_port "$in_lport"; then
                _cli_fail "$json_out" "禁止转发当前 SSH 端口: ${in_lport}/${proto}（如需强制请加 --force）"
                return 1
            fi

            if ! is_ipv4_addr "$in_host" && [ "$no_probe" -eq 0 ]; then
                local probe_out="" probe_rc=0 p_status="" p_val=""
                probe_out="$(probe_pf_host_dns "$in_host" 2>/dev/null)" || probe_rc=$?
                IFS='|' read -r p_status p_val _ <<< "$probe_out"
                if [ "$probe_rc" -ne 0 ] || [ "$p_status" != "OK" ]; then
                    _cli_fail "$json_out" "域名 ${in_host} DNS 试解析失败: ${p_val:-${probe_out}}（如需离线写入请显式加 --no-probe）"
                    return 1
                fi
            fi

            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi

            if [ -n "$parsed_geo" ] && [ "$ENABLE_NPM" = "yes" ] && [ "${SETIP_FORCE:-0}" != "1" ] && _ports_overlap "$in_lport" "443"; then
                _cli_fail "$json_out" "当前已开启 NPM，防火墙限制 443 会覆盖站点规则（如需强制请加 --force）"
                _release_setip_lock
                return 1
            fi

            local i pfr lp th tp pr lb st exact_hit=0 exact_idx=-1 existing_label=""
            for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                pfr="${PF_RULES[$i]}"
                [ -z "${pfr//[[:space:]]/}" ] && continue
                _parse_pf_rule "$pfr" lp th tp pr lb st || continue
                if [ "$st" = "on" ] && [ "$lp" = "$in_lport" ] && [ "${th,,}" = "${in_host,,}" ] && [ "$tp" = "$in_tport" ] && [ "$pr" = "$proto" ]; then
                    exact_hit=1
                    exact_idx="$i"
                    existing_label="$lb"
                    break
                fi
            done

            if [ "$exact_hit" -eq 0 ] && pf_port_proto_exists "$in_lport" "$proto"; then
                _cli_fail "$json_out" "端口转发冲突: ${in_lport}/${proto}"
                _release_setip_lock
                return 1
            fi

            local fw_changed=0 pf_changed=0 effective_label="$label"
            if [ -n "$parsed_geo" ]; then
                if ! port_exists_in_rules "$in_lport"; then
                    RULES+=("$(_format_fw_rule "$parsed_geo" "$in_lport" "on")")
                    ENABLE_FW="yes"
                    fw_changed=1
                else
                    # 端口已有防火墙规则：若地区不一致则显式报错，绝不静默忽略 --geoip
                    local _fw_match_same=0 _fr="" _fc="" _ft="" _fs=""
                    for _fr in ${RULES[@]+"${RULES[@]}"}; do
                        [ -z "${_fr//[[:space:]]/}" ] && continue
                        _parse_fw_rule "$_fr" _fc _ft _fs || continue
                        if [ "$_fs" = "on" ] && [ "$_ft" = "$in_lport" ] && _codes_equal "$_fc" "$parsed_geo"; then
                            _fw_match_same=1
                            break
                        fi
                    done
                    if [ "$_fw_match_same" -eq 0 ]; then
                        _release_setip_lock
                        _cli_fail "$json_out" "端口 ${in_lport} 已存在其他地区规则，无法静默覆盖 --geoip（请先用 fw del/add 调整）"
                        return 1
                    fi
                fi
            fi

            if [ "$exact_hit" -eq 0 ]; then
                PF_RULES+=("$(_format_pf_rule "$in_lport" "$in_host" "$in_tport" "$proto" "$label" "on")")
                ENABLE_PF="yes"
                pf_changed=1
            else
                if [ "$label_explicit" -eq 1 ] && [ "$label" != "$existing_label" ]; then
                    PF_RULES[$exact_idx]="$(_format_pf_rule "$in_lport" "$in_host" "$in_tport" "$proto" "$label" "on")"
                    pf_changed=1
                    effective_label="$label"
                else
                    effective_label="$existing_label"
                fi
            fi

            if [ "$pf_changed" -eq 1 ] || [ "$fw_changed" -eq 1 ]; then
                if ! save_config; then
                    _release_setip_lock
                    _cli_fail "$json_out" "保存配置失败"
                    return 1
                fi
            fi

            if [ "$exact_hit" -eq 1 ] && [ "$pf_changed" -eq 0 ]; then
                _cli_log_ok "$json_out" "转发规则已存在: ${in_lport}/${proto} -> ${in_host}:${in_tport}"
            elif [ "$exact_hit" -eq 1 ]; then
                _cli_log_ok "$json_out" "已更新转发规则备注: ${in_lport}/${proto} -> ${in_host}:${in_tport} [${effective_label}]"
            else
                _cli_log_ok "$json_out" "已添加转发规则: ${in_lport}/${proto} -> ${in_host}:${in_tport} [${effective_label}]"
            fi

            local apply_rc=0 applied_str="false"
            if [ "$do_apply" -eq 1 ]; then
                _cli_run_apply "$json_out" apply_pf_only || apply_rc=$?
                if [ "$apply_rc" -eq 0 ] && [ "$fw_changed" -eq 1 ]; then
                    _cli_run_apply "$json_out" apply_fw_only prefer_cache || apply_rc=$?
                fi
                [ "$apply_rc" -eq 0 ] && applied_str="true"
            fi
            _release_setip_lock
            if [ "$json_out" -eq 1 ]; then
                if [ "$apply_rc" -eq 0 ]; then
                    local _pf_ch_str="false"
                    [ "$pf_changed" -eq 1 ] || [ "$fw_changed" -eq 1 ] && _pf_ch_str="true"
                    _json_print_kv "ok:bool=true" "action=add" "changed:bool=${_pf_ch_str}" "applied:bool=${applied_str}" "lport=${in_lport}" "thost=${in_host}" "tport=${in_tport}" "proto=${proto}" "label=${effective_label}"
                else
                    local _pf_err="应用端口转发规则失败"
                    [ "${PF_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _pf_err="端口转发当前处于暂停状态，配置已保存但未应用"
                    [ "${FW_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _pf_err="防火墙当前处于暂停状态，联动规则未应用"
                    _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_pf_err}"
                fi
            fi
            return "$apply_rc"
            ;;
        del)
            if [ "${#pos[@]}" -ne 1 ]; then
                _cli_fail "$json_out" "用法: setip pf del <端口[/协议]|序号> [--proto tcp|udp|both] [--apply] [--json]"
                return 1
            fi
            local target_arg="${pos[0]}"
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local filter_p=""
            [ "$proto_set" -eq 1 ] && filter_p="$proto"
            local match_idx="" res_rc=0
            match_idx="$(_resolve_pf_rule_target_idx "$target_arg" "$filter_p")" || res_rc=$?
            if [ "$res_rc" -ne 0 ]; then
                [ "$res_rc" -eq 1 ] && log_err "未找到匹配的转发规则: ${target_arg}"
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=未找到匹配的转发规则或存在多协议歧义: ${target_arg}"
                _release_setip_lock
                return 1
            fi
            local lp th tp pr lb st
            _parse_pf_rule "${PF_RULES[$match_idx]}" lp th tp pr lb st
            local del_rc=0 applied_str="false"
            if _cli_run_apply "$json_out" setip_pf_del_indices_locked "$match_idx" "$do_apply"; then
                [ "$do_apply" -eq 1 ] && applied_str="true"
            else
                del_rc=$?
            fi
            _release_setip_lock
            if [ "$del_rc" -eq 0 ]; then
                _cli_log_ok "$json_out" "已删除转发规则: ${lp}/${pr}"
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=true" "action=del" "applied:bool=${applied_str}" "lport=${lp}" "proto=${pr}"
            elif [ "$json_out" -eq 1 ]; then
                local _pf_err="删除或应用转发规则失败"
                [ "${PF_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _pf_err="端口转发当前处于暂停状态，配置已保存但未应用"
                _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_pf_err}"
            fi
            return "$del_rc"
            ;;
        toggle)
            if [ "${#pos[@]}" -gt 2 ]; then
                _cli_fail "$json_out" "用法: setip pf toggle [端口/段[/协议]|序号] [on|off] [--proto tcp|udp|both] [--apply] [--force] [--json]"
                return 1
            fi
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local p0="${pos[0]:-}" p1="${pos[1]:-}"
            local explicit=""
            case "${p0,,}" in
                ""|on|off)
                    [ -n "$p0" ] && explicit="${p0,,}"
                    if [ -n "$p1" ]; then
                        _cli_fail "$json_out" "参数格式错误"
                        _release_setip_lock
                        return 1
                    fi
                    local new_en=""
                    if [ "$explicit" = "on" ]; then
                        new_en="yes"
                    elif [ "$explicit" = "off" ]; then
                        new_en="no"
                    elif [ "$ENABLE_PF" = "yes" ]; then
                        new_en="no"
                    else
                        new_en="yes"
                    fi
                    ENABLE_PF="$new_en"
                    if ! save_config; then
                        _release_setip_lock
                        _cli_fail "$json_out" "保存配置失败"
                        return 1
                    fi
                    _cli_log_ok "$json_out" "端口转发总开关: ${ENABLE_PF}"
                    local apply_rc=0 applied_str="false"
                    if [ "$do_apply" -eq 1 ]; then
                        if _cli_run_apply "$json_out" apply_pf_only; then
                            applied_str="true"
                        else
                            apply_rc=$?
                        fi
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$apply_rc" -eq 0 ]; then
                            _json_print_kv "ok:bool=true" "action=toggle" "applied:bool=${applied_str}" "enable_pf:bool=${ENABLE_PF}"
                        else
                            local _pf_err="应用端口转发规则失败"
                            [ "${PF_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _pf_err="端口转发当前处于暂停状态，配置已保存但未应用"
                            _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_pf_err}"
                        fi
                    fi
                    return "$apply_rc"
                    ;;
                *)
                    if [ -n "$p1" ]; then
                        case "${p1,,}" in
                            on|off) explicit="${p1,,}" ;;
                            *)
                                _cli_fail "$json_out" "状态仅支持 on / off: ${p1}"
                                _release_setip_lock
                                return 1
                                ;;
                        esac
                    fi
                    local filter_p=""
                    [ "$proto_set" -eq 1 ] && filter_p="$proto"
                    local match_idx="" res_rc=0
                    match_idx="$(_resolve_pf_rule_target_idx "$p0" "$filter_p")" || res_rc=$?
                    if [ "$res_rc" -ne 0 ]; then
                        [ "$res_rc" -eq 1 ] && log_err "未找到匹配的转发规则: ${p0}"
                        [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=未找到匹配的转发规则或存在多协议歧义: ${p0}"
                        _release_setip_lock
                        return 1
                    fi
                    local tog_rc=0 applied_str="false"
                    if _cli_run_apply "$json_out" setip_pf_toggle_indices_locked "$match_idx" "$explicit" "$do_apply"; then
                        [ "$do_apply" -eq 1 ] && applied_str="true"
                    else
                        tog_rc=$?
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$tog_rc" -eq 0 ]; then
                            _json_print_kv "ok:bool=true" "action=toggle" "applied:bool=${applied_str}" "target=${p0}"
                        else
                            local _pf_err="切换或应用转发规则状态失败"
                            [ "${PF_LAST_APPLY_SKIPPED_REASON:-}" = "paused" ] && _pf_err="端口转发当前处于暂停状态，配置已保存但未应用"
                            _json_print_kv "ok:bool=false" "applied:bool=false" "error=${_pf_err}"
                        fi
                    fi
                    return "$tog_rc"
                    ;;
            esac
            ;;
        *)
            _cli_fail "$json_out" "未知 pf 操作: ${sub}（支持 add|del|toggle|list）"
            return 1
            ;;
    esac
}

_resolve_npm_rule_target_idx() {
    local query="${1%.conf}"
    local -a npm_indices=()
    local i r codes target state
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        r="${RULES[$i]}"
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target state || continue
        if ! is_port_target "$target"; then
            npm_indices+=("$i")
            if [ "${target,,}" = "${query,,}" ]; then
                printf '%d' "$i"
                return 0
            fi
        fi
    done

    local idx_cand="$1"
    [[ "$idx_cand" == \#* ]] && idx_cand="${idx_cand#\#}"
    if [[ "$idx_cand" =~ ^[1-9][0-9]*$ ]] && [ "${#idx_cand}" -le 9 ] && [ "$((10#$idx_cand))" -le "${#npm_indices[@]}" ]; then
        printf '%d' "${npm_indices[$((10#$idx_cand - 1))]}"
        return 0
    fi
    return 1
}

_print_npm_op_json() {
    local ok_flag="$1"
    local action="$2"
    local applied_flag="$3"
    local err_msg="${4:-}"
    shift 4
    local rem_nl="" ret_nl=""
    [ "${#NPM_LAST_REMOVED_CONFS[@]}" -gt 0 ] && rem_nl="$(printf '%s\n' "${NPM_LAST_REMOVED_CONFS[@]}")"
    [ "${#NPM_LAST_RETAINED_CONFS[@]}" -gt 0 ] && ret_nl="$(printf '%s\n' "${NPM_LAST_RETAINED_CONFS[@]}")"
    J_OK="$ok_flag" \
    J_ACT="$action" \
    J_APPLIED="$applied_flag" \
    J_RELOADED="${NPM_LAST_DEPLOY_RELOADED:-0}" \
    J_REMOVED="$rem_nl" \
    J_RETAINED="$ret_nl" \
    J_INC_CLEANED="${NPM_LAST_CLEANED_INCLUDES_COUNT:-0}" \
    J_HOST_INC_CLEANED="${NPM_LAST_CLEANED_HOST_INCLUDES_COUNT:-0}" \
    J_DB_INC_CLEANED="${NPM_LAST_CLEANED_DB_INCLUDES_COUNT:-0}" \
    J_ERR="$err_msg" \
    python3 - "$@" <<'PY'
import json, os, sys
out = {
    "ok": os.environ["J_OK"] == "true",
    "action": os.environ["J_ACT"],
    "applied": os.environ["J_APPLIED"] == "true",
    "reloaded": os.environ["J_RELOADED"] == "1",
    "removed": [x for x in os.environ.get("J_REMOVED", "").splitlines() if x],
    "retained": [x for x in os.environ.get("J_RETAINED", "").splitlines() if x],
    "includes_cleaned": int(os.environ.get("J_INC_CLEANED", "0") or 0),
    "host_includes_cleaned": int(os.environ.get("J_HOST_INC_CLEANED", "0") or 0),
    "db_includes_cleaned": int(os.environ.get("J_DB_INC_CLEANED", "0") or 0),
    "total_include_edits": int(os.environ.get("J_HOST_INC_CLEANED", "0") or 0) + int(os.environ.get("J_DB_INC_CLEANED", "0") or 0),
}
for kv in sys.argv[1:]:
    if "=" not in kv:
        continue
    k, v = kv.split("=", 1)
    if k.endswith(":bool"):
        out[k[:-5]] = v.lower() in ("true", "yes", "1", "on")
    elif k.endswith(":int"):
        out[k[:-4]] = int(v)
    else:
        out[k] = v
if not out["ok"] and os.environ.get("J_ERR"):
    out["error"] = os.environ["J_ERR"]
print(json.dumps(out, ensure_ascii=False))
PY
}

_npm_target_was_retained() {
    local want="${1:-}"
    local item=""
    for item in ${NPM_LAST_RETAINED_CONFS[@]+"${NPM_LAST_RETAINED_CONFS[@]}"}; do
        if [ -z "$want" ] || [ "${item,,}" = "${want,,}" ]; then
            return 0
        fi
    done
    return 1
}

_cli_npm() {
    local sub="${1:-list}"
    [ "$#" -gt 0 ] && shift
    local do_apply=0 do_replace=0 do_enable=1 do_clean_includes=0 json_out=0
    if _detect_json_flag_strict "" "$sub" "$@"; then
        json_out=1
    fi
    if [ "$sub" = "-h" ] || [ "$sub" = "--help" ]; then
        _print_help_maybe_json "$json_out"
        return 0
    fi

    NPM_LAST_REMOVED_CONFS=()
    NPM_LAST_RETAINED_CONFS=()
    NPM_LAST_CLEANED_HOST_FILES=()
    NPM_LAST_CLEANED_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
    NPM_LAST_DEPLOY_RELOADED=0

    local -a pos=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --)
                shift
                while [ "$#" -gt 0 ]; do
                    pos+=("$1")
                    shift
                done
                break
                ;;
            --replace) do_replace=1 ;;
            --enable) do_enable=1 ;;
            --no-enable) do_enable=0 ;;
            --clean-includes) do_clean_includes=1 ;;
            --apply) do_apply=1 ;;
            --force|-f) SETIP_FORCE="1" ;;
            --json) json_out=1 ;;
            -h|--help) _print_help_maybe_json "$json_out"; return 0 ;;
            -*)
                _cli_fail "$json_out" "未知参数: $1"
                return 1
                ;;
            *) pos+=("$1") ;;
        esac
        shift
    done

    case "$sub" in
        list)
            if [ "${#pos[@]}" -ne 0 ]; then
                _cli_fail "$json_out" "用法: setip npm list [--json]"
                return 1
            fi
            if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
                _cli_fail "$json_out" "配置文件 ${CONF_FILE} 不可读（建议 sudo）"
                return 1
            fi
            if ! load_config_readonly; then
                _cli_fail "$json_out" "${CONFIG_LOAD_ERR:-加载配置失败}"
                return 1
            fi
            if [ "$json_out" -eq 1 ]; then
                local -a npm_json_args=()
                local i r codes target state idx_disp=0
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    r="${RULES[$i]}"
                    [ -z "${r//[[:space:]]/}" ] && continue
                    _parse_fw_rule "$r" codes target state || continue
                    if ! is_port_target "$target"; then
                        idx_disp=$((idx_disp + 1))
                        target="${target//$'\t'/ }"
                        codes="${codes//$'\t'/ }"
                        state="${state//$'\t'/ }"
                        npm_json_args+=("$idx_disp" "$target" "$codes" "$state")
                    fi
                done
                NPM_ENABLE="$ENABLE_NPM" NPM_ALL_P="${NPM_ALL_PROVINCES:-yes}" python3 - "${npm_json_args[@]+"${npm_json_args[@]}"}" <<'PY'
import json, os, sys
groups = []
args = sys.argv[1:]
for i in range(0, len(args), 4):
    idx, name, regions, state = args[i:i+4]
    groups.append({
        "index": int(idx),
        "name": name,
        "regions": regions,
        "enabled": (state == "on"),
        "state": state,
    })
print(json.dumps({
    "ok": True,
    "enabled": os.environ["NPM_ENABLE"] == "yes",
    "enable_npm": os.environ["NPM_ENABLE"] == "yes",
    "all_provinces": os.environ["NPM_ALL_P"] == "yes",
    "groups": groups,
}, ensure_ascii=False))
PY
            else
                local i r codes target state idx_disp=0
                printf 'NPM: %s | 全 34 省: %s\n' "$ENABLE_NPM" "$NPM_ALL_PROVINCES"
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    r="${RULES[$i]}"
                    [ -z "${r//[[:space:]]/}" ] && continue
                    _parse_fw_rule "$r" codes target state || continue
                    if ! is_port_target "$target"; then
                        idx_disp=$((idx_disp + 1))
                        printf '[%d] %s.conf -> %s%s\n' "$idx_disp" "$target" "$(format_regions_display "$codes")" \
                            "$([ "$state" = "off" ] && printf ' [停用]' || true)"
                    fi
                done
                [ "$idx_disp" -eq 0 ] && printf '（暂无自定义组）\n'
            fi
            ;;
        add)
            if [ "${#pos[@]}" -lt 1 ] || [ "${#pos[@]}" -gt 2 ]; then
                _cli_fail "$json_out" "用法: setip npm add <地区> [组名] [--apply] [--force] [--json]"
                return 1
            fi
            local raw_regions="${pos[0]}" gname="${pos[1]:-}" parsed_regions=""
            if [ "${#pos[@]}" -eq 2 ] && ! parse_regions_input "${pos[0]}" >/dev/null 2>&1 && parse_regions_input "${pos[1]}" >/dev/null 2>&1; then
                gname="${pos[0]}"
                raw_regions="${pos[1]}"
            fi
            if ! parsed_regions="$(parse_regions_input "$raw_regions")"; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=地区参数无效: ${raw_regions}"
                return 1
            fi
            if [ -z "$gname" ]; then
                gname="$(suggest_group_name "$parsed_regions")"
                if ! is_valid_npm_group_name "$gname"; then
                    gname="custom_${gname}"
                fi
            fi
            if ! is_valid_npm_group_name "$gname"; then
                _cli_fail "$json_out" "无效的 NPM 组名: ${gname}"
                return 1
            fi

            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi

            local i codes target state active_idx=-1 off_idx=-1
            for ((i = 0; i < ${#RULES[@]}; i++)); do
                [ -z "${RULES[$i]//[[:space:]]/}" ] && continue
                _parse_fw_rule "${RULES[$i]}" codes target state || continue
                if ! is_port_target "$target" && [ "${target,,}" = "${gname,,}" ]; then
                    if [ "$state" = "on" ] && [ "$active_idx" -lt 0 ]; then
                        active_idx="$i"
                    elif [ "$off_idx" -lt 0 ]; then
                        off_idx="$i"
                    fi
                fi
            done
            if [ "$active_idx" -ge 0 ] || [ "$off_idx" -ge 0 ]; then
                local exist_idx="$active_idx"
                [ "$exist_idx" -lt 0 ] && exist_idx="$off_idx"
                # shellcheck disable=SC2034
                local ex_codes="" ex_unused_target="" ex_state=""
                _parse_fw_rule "${RULES[$exist_idx]}" ex_codes ex_unused_target ex_state || true
                if [ "$ex_codes" = "$parsed_regions" ] && [ "$ex_state" = "on" ]; then
                    : # 幂等同配置重复调用直接放行
                elif [ "$do_replace" -ne 1 ]; then
                    _release_setip_lock
                    _cli_fail "$json_out" "NPM 自定义组 '${gname}' 已存在 (${ex_codes}|${ex_state})，如需覆盖请加 --replace"
                    return 1
                fi
                RULES[$exist_idx]="$(_format_fw_rule "$parsed_regions" "$gname" "on")"
            else
                RULES+=("$(_format_fw_rule "$parsed_regions" "$gname" "on")")
            fi
            if [ "$do_enable" -eq 1 ]; then
                ENABLE_NPM="yes"
            fi
            if ! save_config; then
                _release_setip_lock
                _cli_fail "$json_out" "保存配置失败"
                return 1
            fi
            if [ "$do_apply" -eq 1 ]; then
                _cli_log_ok "$json_out" "已保存 NPM 自定义组: ${gname}.conf -> $(format_regions_display "$parsed_regions")"
            else
                _cli_log_ok "$json_out" "已保存 NPM 自定义组: ${gname}.conf -> $(format_regions_display "$parsed_regions")（待执行 setip apply --npm 生效）"
            fi
            local apply_rc=0 applied_str="false"
            if [ "$do_apply" -eq 1 ]; then
                if [ "$ENABLE_NPM" = "yes" ]; then
                    if _cli_run_apply "$json_out" apply_npm_only prefer_cache; then
                        applied_str="true"
                    else
                        apply_rc=$?
                    fi
                else
                    _cli_fail "$json_out" "当前 ENABLE_NPM=no（因传入 --no-enable），配置已保存但无法应用"
                    _release_setip_lock
                    return 1
                fi
            fi
            _release_setip_lock
            if [ "$json_out" -eq 1 ]; then
                if [ "$apply_rc" -eq 0 ]; then
                    _print_npm_op_json "true" "add" "$applied_str" "" "name=${gname}" "regions=${parsed_regions}" "enable_npm:bool=${ENABLE_NPM}"
                else
                    _print_npm_op_json "false" "add" "false" "应用 NPM 规则失败" "name=${gname}" "regions=${parsed_regions}" "enable_npm:bool=${ENABLE_NPM}"
                fi
            fi
            return "$apply_rc"
            ;;
        del)
            if [ "${#pos[@]}" -ne 1 ]; then
                _cli_fail "$json_out" "用法: setip npm del <组名|序号> [--clean-includes] [--apply] [--json]"
                return 1
            fi
            local target_arg="${pos[0]}"
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local match_idx=""
            if ! match_idx="$(_resolve_npm_rule_target_idx "$target_arg")"; then
                _cli_fail "$json_out" "未找到匹配的 NPM 自定义组: ${target_arg}"
                _release_setip_lock
                return 1
            fi
            local codes target state
            _parse_fw_rule "${RULES[$match_idx]}" codes target state
            if [ "$do_clean_includes" -eq 1 ]; then
                local -a _del_inc_args=()
                [ "$do_apply" -eq 1 ] && _del_inc_args+=("--reload")
                _del_inc_args+=("${target}.conf")
                _cli_run_apply "$json_out" clean_npm_geoip_includes "${_del_inc_args[@]}" || {
                    _release_setip_lock
                    [ "$json_out" -eq 1 ] && _print_npm_op_json "false" "del" "false" "自动移除站点 include 引用失败" "name=${target}"
                    return 1
                }
            else
                local ref_out="" rb rp
                ref_out="$(collect_proxy_host_ref_map 2>/dev/null || true)"
                if [ -n "$ref_out" ]; then
                    while IFS=$'\t' read -r rb rp; do
                        if [ "$rb" = "${target}.conf" ] && [ -n "$rp" ]; then
                            log_warn "${target}.conf 仍被 ${rp} 引用（可加 --clean-includes 自动移除站点 include）"
                        fi
                    done <<< "$ref_out"
                fi
            fi
            local del_rc=0 applied_str="false" err_msg=""
            _cli_run_apply "$json_out" setip_npm_del_indices_locked "$match_idx" "$do_apply" || del_rc=$?
            if [ "$do_apply" -eq 1 ]; then
                if [ "$del_rc" -ne 0 ]; then
                    err_msg="应用删除 NPM 自定义组失败"
                elif _npm_target_was_retained "${target}.conf"; then
                    del_rc=1
                    err_msg="${target}.conf 仍被站点引用而保留生效中（可加 --clean-includes 自动移除站点 include 引用）"
                    [ "$json_out" -eq 0 ] && log_err "$err_msg"
                else
                    applied_str="true"
                fi
            fi
            _release_setip_lock
            if [ "$del_rc" -eq 0 ]; then
                _cli_log_ok "$json_out" "已删除 NPM 组: ${target}.conf"
                [ "$json_out" -eq 1 ] && _print_npm_op_json "true" "del" "$applied_str" "" "name=${target}"
            elif [ "$json_out" -eq 1 ]; then
                _print_npm_op_json "false" "del" "false" "${err_msg:-删除 NPM 自定义组失败}" "name=${target}"
            fi
            return "$del_rc"
            ;;
        toggle)
            if [ "${#pos[@]}" -gt 2 ]; then
                _cli_fail "$json_out" "用法: setip npm toggle [组名|序号] [on|off] [--clean-includes] [--apply] [--json]"
                return 1
            fi
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local p0="${pos[0]:-}" p1="${pos[1]:-}"
            local explicit=""
            case "${p0,,}" in
                ""|on|off)
                    [ -n "$p0" ] && explicit="${p0,,}"
                    if [ -n "$p1" ]; then
                        _cli_fail "$json_out" "参数格式错误"
                        _release_setip_lock
                        return 1
                    fi
                    local new_en=""
                    if [ "$explicit" = "on" ]; then
                        new_en="yes"
                    elif [ "$explicit" = "off" ]; then
                        new_en="no"
                    elif [ "$ENABLE_NPM" = "yes" ]; then
                        new_en="no"
                    else
                        new_en="yes"
                    fi
                    local apply_rc=0 applied_str="false" err_msg=""
                    if [ "$new_en" = "no" ] && [ "$do_clean_includes" -eq 1 ]; then
                        local -a _tog_all_inc_args=()
                        [ "$do_apply" -eq 1 ] && _tog_all_inc_args+=("--reload")
                        _tog_all_inc_args+=("--all")
                        if ! _cli_run_apply "$json_out" clean_npm_geoip_includes "${_tog_all_inc_args[@]}"; then
                            _release_setip_lock
                            [ "$json_out" -eq 1 ] && _print_npm_op_json "false" "toggle" "false" "自动移除站点 include 引用失败" "enable_npm:bool=${ENABLE_NPM}"
                            return 1
                        fi
                    fi
                    ENABLE_NPM="$new_en"
                    if ! save_config; then
                        _release_setip_lock
                        _cli_fail "$json_out" "保存配置失败"
                        return 1
                    fi
                    _cli_log_ok "$json_out" "NPM 开关: ${ENABLE_NPM}"
                    if [ "$apply_rc" -eq 0 ] && [ "$do_apply" -eq 1 ]; then
                        if [ "$ENABLE_NPM" = "yes" ]; then
                            if _cli_run_apply "$json_out" apply_npm_only prefer_cache; then
                                applied_str="true"
                            else
                                apply_rc=$?
                                err_msg="应用 NPM 规则失败"
                            fi
                        else
                            _cli_run_apply "$json_out" cleanup_unreferenced_npm_confs || apply_rc=$?
                            if [ "$apply_rc" -ne 0 ]; then
                                err_msg="清理或重载 NPM 规则失败"
                            elif _npm_target_was_retained ""; then
                                apply_rc=1
                                err_msg="部分旧 .conf 仍被站点引用而保留生效中（可加 --clean-includes 自动移除站点 include 引用）"
                                [ "$json_out" -eq 0 ] && log_err "$err_msg"
                            else
                                applied_str="true"
                                local npm_off_h=""
                                npm_off_h="$(compute_module_hash npm 2>/dev/null || true)"
                                write_applied_state_field "APPLIED_NPM_HASH" "$npm_off_h" "APPLIED_NPM_CACHE_HASH" "" || true
                            fi
                        fi
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$apply_rc" -eq 0 ]; then
                            _print_npm_op_json "true" "toggle" "$applied_str" "" "enable_npm:bool=${ENABLE_NPM}"
                        else
                            _print_npm_op_json "false" "toggle" "false" "${err_msg:-应用 NPM 规则失败}" "enable_npm:bool=${ENABLE_NPM}"
                        fi
                    fi
                    return "$apply_rc"
                    ;;
                *)
                    if [ -n "$p1" ]; then
                        case "${p1,,}" in
                            on|off) explicit="${p1,,}" ;;
                            *)
                                _cli_fail "$json_out" "状态仅支持 on / off: ${p1}"
                                _release_setip_lock
                                return 1
                                ;;
                        esac
                    fi
                    local match_idx=""
                    if ! match_idx="$(_resolve_npm_rule_target_idx "$p0")"; then
                        _cli_fail "$json_out" "未找到匹配的 NPM 自定义组: ${p0}"
                        _release_setip_lock
                        return 1
                    fi
                    local _tc="" _tt="" _ts="" next_st=""
                    _parse_fw_rule "${RULES[$match_idx]}" _tc _tt _ts || true
                    if [ -n "$explicit" ]; then
                        next_st="$explicit"
                    elif [ "$_ts" = "off" ]; then
                        next_st="on"
                    else
                        next_st="off"
                    fi
                    local tog_rc=0 applied_str="false" err_msg=""
                    if [ "$next_st" = "off" ] && [ "$do_clean_includes" -eq 1 ]; then
                        local -a _tog_inc_args=()
                        [ "$do_apply" -eq 1 ] && _tog_inc_args+=("--reload")
                        _tog_inc_args+=("${_tt}.conf")
                        if ! _cli_run_apply "$json_out" clean_npm_geoip_includes "${_tog_inc_args[@]}"; then
                            _release_setip_lock
                            [ "$json_out" -eq 1 ] && _print_npm_op_json "false" "toggle" "false" "自动移除站点 include 引用失败" "target=${_tt}" "state=${_ts}" "enabled:bool=${_ts}"
                            return 1
                        fi
                    fi
                    if [ "$tog_rc" -eq 0 ]; then
                        _cli_run_apply "$json_out" setip_npm_toggle_indices_locked "$match_idx" "$explicit" "$do_apply" || tog_rc=$?
                    fi
                    if [ "$do_apply" -eq 1 ]; then
                        if [ "$tog_rc" -ne 0 ]; then
                            [ -z "$err_msg" ] && err_msg="应用 NPM 自定义组状态变更失败"
                        elif [ "$next_st" = "off" ] && _npm_target_was_retained "${_tt}.conf"; then
                            tog_rc=1
                            err_msg="${_tt}.conf 仍被站点引用而保留生效中（可加 --clean-includes 自动移除站点 include 引用）"
                            [ "$json_out" -eq 0 ] && log_err "$err_msg"
                        else
                            applied_str="true"
                        fi
                    fi
                    _release_setip_lock
                    if [ "$json_out" -eq 1 ]; then
                        if [ "$tog_rc" -eq 0 ]; then
                            _print_npm_op_json "true" "toggle" "$applied_str" "" "target=${_tt}" "state=${next_st}" "enabled:bool=${next_st}"
                        else
                            _print_npm_op_json "false" "toggle" "false" "${err_msg:-切换 NPM 自定义组状态失败}" "target=${_tt}" "state=${next_st}" "enabled:bool=${next_st}"
                        fi
                    fi
                    return "$tog_rc"
                    ;;
            esac
            ;;
        clean-includes)
            if [ "${#pos[@]}" -eq 0 ]; then
                pos=("--all")
            fi
            if ! require_root; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=需要 root 权限"
                return 1
            fi
            if ! _acquire_setip_lock; then
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=获取并发锁失败"
                return 1
            fi
            if ! load_config; then
                _release_setip_lock
                [ "$json_out" -eq 1 ] && _json_print_kv "ok:bool=false" "error=加载配置失败"
                return 1
            fi
            local clean_rc=0 applied_str="false"
            if [ "$do_apply" -eq 1 ]; then
                _cli_run_apply "$json_out" clean_npm_geoip_includes --reload "${pos[@]}" || clean_rc=$?
                if [ "$clean_rc" -eq 0 ]; then
                    if [ "$ENABLE_NPM" = "yes" ]; then
                        _cli_run_apply "$json_out" apply_npm_only prefer_cache || clean_rc=$?
                    else
                        _cli_run_apply "$json_out" cleanup_unreferenced_npm_confs || clean_rc=$?
                    fi
                    [ "$clean_rc" -eq 0 ] && applied_str="true"
                fi
            else
                _cli_run_apply "$json_out" clean_npm_geoip_includes "${pos[@]}" || clean_rc=$?
            fi
            _release_setip_lock
            if [ "$json_out" -eq 1 ]; then
                if [ "$clean_rc" -eq 0 ]; then
                    _print_npm_op_json "true" "clean-includes" "$applied_str" ""
                else
                    _print_npm_op_json "false" "clean-includes" "false" "清理站点 include 引用或重载失败"
                fi
            fi
            return "$clean_rc"
            ;;
        *)
            _cli_fail "$json_out" "未知 npm 操作: ${sub}（支持 add|del|toggle|list|clean-includes）"
            return 1
            ;;
    esac
}

# ==================== 应急暂停/恢复 与 健康体检 (doctor) ====================
_cli_pause() {
    local target="all" mins=0 target_set=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            fw|pf|all)
                if [ "$target_set" -eq 1 ]; then
                    log_err "重复的模块参数: $1"
                    return 1
                fi
                target="$1"
                target_set=1
                ;;
            --minutes|-m)
                [ "$#" -ge 2 ] || { log_err "--minutes 缺少参数"; return 1; }
                if ! [[ "$2" =~ ^[0-9]+$ ]] || [ "${#2}" -gt 6 ]; then
                    log_err "分钟数须为不超过 6 位的非负整数: $2"
                    return 1
                fi
                mins=$((10#$2))
                shift
                ;;
            -h|--help) print_help; return 0 ;;
            *)
                log_err "未知参数: $1"
                return 1
                ;;
        esac
        shift
    done
    pause_modules "$target" "$mins"
}

_cli_resume() {
    local target="all" target_set=0 if_expired=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            fw|pf|all)
                if [ "$target_set" -eq 1 ]; then
                    log_err "重复的模块参数: $1"
                    return 1
                fi
                target="$1"
                target_set=1
                ;;
            --if-expired)
                if_expired=1
                ;;
            -h|--help) print_help; return 0 ;;
            *)
                log_err "未知参数: $1"
                return 1
                ;;
        esac
        shift
    done
    if [ "$if_expired" -eq 1 ]; then
        resume_modules "$target" "--if-expired"
    else
        resume_modules "$target"
    fi
}

run_doctor() {
    local json_out="${1:-0}"
    local cfg_load_ok=1
    load_config_readonly || cfg_load_ok=0
    read_applied_state

    local -a check_rows=() probe_rows=()
    local crit_cnt=0 warn_cnt=0
    _doc_add_check() {
        local id="$1" level="$2" title="$3" detail="$4"
        title="${title//$'\t'/ }"
        detail="${detail//$'\t'/ }"
        detail="${detail//$'\n'/ }"
        check_rows+=("${id}"$'\t'"${level}"$'\t'"${title}"$'\t'"${detail}")
        if [ "$level" = "error" ]; then
            crit_cnt=$((crit_cnt + 1))
        elif [ "$level" = "warn" ]; then
            warn_cnt=$((warn_cnt + 1))
        fi
    }

    local has_fw_rules=0 has_pf_rules=0
    _has_fw_port_rules && has_fw_rules=1
    _has_pf_rules && has_pf_rules=1

    # 1. 配置文件与回滚/暂停/脏状态
    if [ "$cfg_load_ok" -eq 0 ]; then
        _doc_add_check "config" "error" "配置文件" "${CONFIG_LOAD_ERR:-配置异常 (${CONF_FILE})}"
    else
        _doc_add_check "config" "ok" "配置文件" "正常"
    fi

    if [ -f "$FW_UNCONFIRMED_FILE" ]; then
        _doc_add_check "fw_unconfirmed" "warn" "回滚状态" "存在未确认回滚标记"
    fi

    local p_msg=""
    if _is_module_paused fw; then
        p_msg="$(_get_pause_remaining_str fw 2>/dev/null || true)"
        _doc_add_check "pause_fw" "warn" "端口限制" "已暂停${p_msg:+ (${p_msg})}"
    fi
    if _is_module_paused pf; then
        p_msg="$(_get_pause_remaining_str pf 2>/dev/null || true)"
        _doc_add_check "pause_pf" "warn" "端口转发" "已暂停${p_msg:+ (${p_msg})}"
    fi

    # 单次 nft list tables 快照
    # shellcheck disable=SC2034
    local _SETIP_NFT_TABLES_SNAPSHOT=""
    # shellcheck disable=SC2034
    local _SETIP_NFT_SNAPSHOT_SET=0
    local nft_perm_err=0
    if command -v nft >/dev/null 2>&1; then
        local nft_rc=0
        # shellcheck disable=SC2034
        _SETIP_NFT_TABLES_SNAPSHOT="$(nft list tables 2>/dev/null)" || nft_rc=$?
        if [ "$nft_rc" -ne 0 ]; then
            nft_perm_err=1
            # shellcheck disable=SC2034
            _SETIP_NFT_TABLES_SNAPSHOT=""
        fi
        # shellcheck disable=SC2034
        _SETIP_NFT_SNAPSHOT_SET=1
    fi

    local dirty_mods=""
    dirty_mods="$(get_dirty_modules 2>/dev/null || true)"
    if [ -n "$dirty_mods" ]; then
        _doc_add_check "dirty" "warn" "配置同步" "待应用 (${dirty_mods})"
    else
        _doc_add_check "dirty" "ok" "配置同步" "已同步"
    fi

    # 2. 定时任务与开机单元
    local sched_kind=""
    sched_kind="$(_detect_scheduler_kind)"
    if [ "$sched_kind" = "未启用" ] && [ "$ENABLE_CRON" = "yes" ]; then
        _doc_add_check "scheduler" "warn" "定时任务" "未启用"
    else
        _doc_add_check "scheduler" "ok" "定时任务" "$sched_kind"
    fi

    if { [ "$ENABLE_FW" = "yes" ] && [ "$has_fw_rules" -eq 1 ]; } || { [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ]; }; then
        if [ -f "${SETIP_SYSTEMD_DIR}/${SYSTEMD_UNIT}" ]; then
            _doc_add_check "systemd_unit" "ok" "开机持久化" "${SYSTEMD_UNIT} 就绪"
        elif [ "$SETIP_SKIP_SYSTEMD" != "1" ]; then
            _doc_add_check "systemd_unit" "warn" "开机持久化" "缺少 ${SYSTEMD_UNIT}"
        fi
    fi

    # 3b. 旧版已废弃配置/残留文件检测
    local cf_legacy_notes=()
    if [ -f "$CONF_FILE" ] && grep -qE '^[[:space:]]*NPM_CF_REALIP=' "$CONF_FILE" 2>/dev/null; then
        cf_legacy_notes+=("geoip.conf 含旧键 NPM_CF_REALIP")
    fi
    if [ -n "${NPM_OUT_DIR:-}" ] && [ -f "${NPM_OUT_DIR%/}/cloudflare-realip.conf" ]; then
        cf_legacy_notes+=("残留 ${NPM_OUT_DIR%/}/cloudflare-realip.conf")
    fi
    if [ "${#cf_legacy_notes[@]}" -gt 0 ]; then
        local cf_joined=""
        cf_joined="$(IFS='; '; printf '%s' "${cf_legacy_notes[*]}")"
        _doc_add_check "cf_legacy" "warn" "旧版残留" "$cf_joined"
    fi

    # 3. IP 缓存时效
    if [ "$ENABLE_FW" = "yes" ] || [ "$ENABLE_NPM" = "yes" ]; then
        if [ ! -s "${CACHE_DIR}/china.txt" ]; then
            _doc_add_check "ip_cache" "warn" "IP 缓存" "缺失 (${CACHE_DIR}/china.txt)"
        else
            local now_ts="" mt="" ttl="${IP_CACHE_TTL:-604800}"
            now_ts="$(date +%s 2>/dev/null || printf '0')"
            mt="$(stat -c '%Y' "${CACHE_DIR}/china.txt" 2>/dev/null || stat -f '%m' "${CACHE_DIR}/china.txt" 2>/dev/null || printf '0')"
            if [[ "$now_ts" =~ ^[0-9]+$ ]] && [[ "$mt" =~ ^[0-9]+$ ]] && [ "$now_ts" -gt 0 ] && [ "$mt" -gt 0 ]; then
                local age=$((now_ts - mt))
                local age_d=$((age / 86400))
                if [ "$age" -gt "$ttl" ]; then
                    _doc_add_check "ip_cache" "warn" "IP 缓存" "已过期 (${age_d} 天)"
                else
                    _doc_add_check "ip_cache" "ok" "IP 缓存" "正常 (${age_d} 天前更新)"
                fi
            else
                _doc_add_check "ip_cache" "ok" "IP 缓存" "存在"
            fi
        fi
    fi

    # 4. 内核表与内核转发
    if [ "$nft_perm_err" -eq 0 ] && command -v nft >/dev/null 2>&1; then
        # 表是否存在必须先判：module_is_dirty 把“内核表缺失”也算作 dirty，
        # 若先判 !dirty 再查表，“表被外部清空”会被降级为“待应用”而不是 error
        if [ "$ENABLE_FW" = "yes" ] && [ "$has_fw_rules" -eq 1 ] && ! _is_module_paused fw; then
            if _nft_table_exists inet "$NFT_TABLE"; then
                if module_is_dirty fw; then
                    _doc_add_check "nft_fw" "warn" "防火墙内核表" "table inet ${NFT_TABLE} 已加载，但配置待应用"
                else
                    _doc_add_check "nft_fw" "ok" "防火墙内核表" "table inet ${NFT_TABLE} 已加载"
                fi
            else
                _doc_add_check "nft_fw" "error" "防火墙内核表" "table inet ${NFT_TABLE} 未加载"
            fi
        fi
        if [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ] && ! _is_module_paused pf; then
            if _nft_table_exists ip "$PF_NFT_TABLE"; then
                if module_is_dirty pf; then
                    _doc_add_check "nft_pf" "warn" "转发内核表" "table ip ${PF_NFT_TABLE} 已加载，但配置待应用"
                else
                    _doc_add_check "nft_pf" "ok" "转发内核表" "table ip ${PF_NFT_TABLE} 已加载"
                fi
            else
                _doc_add_check "nft_pf" "error" "转发内核表" "table ip ${PF_NFT_TABLE} 未加载"
            fi
        fi
    fi

    if [ -r /proc/sys/net/ipv4/ip_forward ]; then
        local fwd_val=""
        read -r fwd_val < /proc/sys/net/ipv4/ip_forward || true
        _trim_var fwd_val
        if [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ] && [ "$fwd_val" != "1" ]; then
            _doc_add_check "ip_forward" "error" "内核转发" "ip_forward=${fwd_val:-0}（需开启）"
        else
            _doc_add_check "ip_forward" "ok" "内核转发" "ip_forward=${fwd_val:-0}"
        fi
    fi

    # 5. 宿主机防火墙与 DOCKER-USER 兼容
    if [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ] && [ "${SETIP_SKIP_IPTABLES:-0}" != "1" ]; then
        if command -v iptables >/dev/null 2>&1; then
            local pf_mark_spec="${PF_CONNMARK:-0x5e710000}/${PF_CONNMARK_MASK:-0xffff0000}"
            local ipt_chain="" fwd_policy_out=""
            if iptables -nL DOCKER-USER >/dev/null 2>&1; then
                ipt_chain="DOCKER-USER"
            elif fwd_policy_out="$(iptables -S FORWARD 2>/dev/null)" && grep -qE -- '(-P FORWARD (DROP|REJECT)|ufw-before-forward|ufw-reject-forward)' <<< "$fwd_policy_out"; then
                ipt_chain="FORWARD"
            fi
            if [ -n "$ipt_chain" ]; then
                if iptables -C "$ipt_chain" -m connmark --mark "$pf_mark_spec" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null \
                    || iptables -S "$ipt_chain" 2>/dev/null | grep -qF -- "setip-forward"; then
                    _doc_add_check "iptables_fwd" "ok" "转发兼容 (${ipt_chain})" "已放行"
                else
                    _doc_add_check "iptables_fwd" "error" "转发兼容 (${ipt_chain})" "缺少 setip-forward 放行规则"
                fi
            fi
        fi
        local fw_coexist=""
        if _nft_table_exists inet firewalld || { [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1 && systemctl is-active -q firewalld 2>/dev/null; }; then
            fw_coexist="firewalld"
        elif command -v iptables >/dev/null 2>&1 && iptables -nL ufw-before-forward >/dev/null 2>&1; then
            fw_coexist="ufw"
        fi
        if [ -n "$fw_coexist" ]; then
            _doc_add_check "host_fw" "info" "宿主机防火墙" "检测到 ${fw_coexist}"
        fi
    fi

    # 6. nf_conntrack 使用率
    if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
        local ct_cnt="" ct_max=""
        read -r ct_cnt < /proc/sys/net/netfilter/nf_conntrack_count || true
        read -r ct_max < /proc/sys/net/netfilter/nf_conntrack_max || true
        _trim_var ct_cnt
        _trim_var ct_max
        if [[ "$ct_cnt" =~ ^[0-9]+$ ]] && [[ "$ct_max" =~ ^[1-9][0-9]*$ ]]; then
            local ct_pct=$((ct_cnt * 100 / ct_max))
            if [ "$ct_pct" -ge 95 ]; then
                _doc_add_check "conntrack" "error" "连接跟踪" "${ct_cnt}/${ct_max} (${ct_pct}%)"
            elif [ "$ct_pct" -ge 80 ]; then
                _doc_add_check "conntrack" "warn" "连接跟踪" "${ct_cnt}/${ct_max} (${ct_pct}%)"
            else
                _doc_add_check "conntrack" "ok" "连接跟踪" "${ct_cnt}/${ct_max} (${ct_pct}%)"
            fi
        fi
    fi

    # 7. NPM 容器与 nginx -t
    if [ "$ENABLE_NPM" = "yes" ]; then
        local rt="$NPM_RUNTIME" ct="$NPM_CONTAINER"
        if [ "$rt" = "auto" ]; then
            detect_npm >/dev/null 2>&1 || true
            if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
                rt="$DETECTED_NPM_RUNTIME"
                ct="$DETECTED_NPM_CONTAINER"
            fi
        fi
        if [ "$rt" = "docker" ] || [ "$rt" = "podman" ]; then
            if [ -n "$ct" ] && command -v "$rt" >/dev/null 2>&1 && "$rt" inspect -f '{{.State.Running}}' "$ct" 2>/dev/null | grep -qx true; then
                if "$rt" exec "$ct" nginx -t >/dev/null 2>&1; then
                    _doc_add_check "npm_nginx" "ok" "NPM Nginx" "容器 ${ct} 校验通过"
                else
                    _doc_add_check "npm_nginx" "error" "NPM Nginx" "容器 ${ct} nginx -t 失败"
                fi
            else
                _doc_add_check "npm_nginx" "warn" "NPM Nginx" "容器 ${ct:-npm} 未运行"
            fi
        elif [ "$rt" = "native" ]; then
            local ngx_bin=""
            if command -v nginx >/dev/null 2>&1; then
                ngx_bin="nginx"
            elif [ -x /www/server/nginx/sbin/nginx ]; then
                ngx_bin="/www/server/nginx/sbin/nginx"
            elif [ -x /usr/local/openresty/nginx/sbin/nginx ]; then
                ngx_bin="/usr/local/openresty/nginx/sbin/nginx"
            fi
            if [ -n "$ngx_bin" ]; then
                if "$ngx_bin" -t >/dev/null 2>&1; then
                    _doc_add_check "npm_nginx" "ok" "Nginx" "配置校验通过"
                else
                    _doc_add_check "npm_nginx" "error" "Nginx" "nginx -t 失败"
                fi
            fi
        fi
    fi

    # 8. PF 目标连通性探针
    if [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ] && command -v python3 >/dev/null 2>&1; then
        local pf_rules_str="" probe_tsv="" pline="" sep=$'\x1f' probe_rc=0 probe_err="" probe_err_file=""
        probe_err_file="$(mktemp 2>/dev/null || true)"
        pf_rules_str="$(printf '%s\n' "${PF_RULES[@]}")"
        if [ -n "$probe_err_file" ]; then
            probe_tsv="$(
                PF_RULES_STR="$pf_rules_str" \
                PF_DNS_CACHE_FILE="$PF_DNS_STATE" \
                SETIP_MOCK_DNS_MAP="${SETIP_MOCK_DNS_MAP:-}" \
                SETIP_MOCK_TCP_PROBE="${SETIP_MOCK_TCP_PROBE:-}" \
                SETIP_DOCTOR_TIMEOUT="${SETIP_DOCTOR_TIMEOUT:-2.0}" \
                run_engine_mode "doctor_probe" 2>"$probe_err_file"
            )" || probe_rc=$?
            probe_err="$(head -n 1 "$probe_err_file" 2>/dev/null | tr -d '\r\t' || true)"
            rm -f -- "$probe_err_file" 2>/dev/null || true
        else
            probe_tsv="$(
                PF_RULES_STR="$pf_rules_str" \
                PF_DNS_CACHE_FILE="$PF_DNS_STATE" \
                SETIP_MOCK_DNS_MAP="${SETIP_MOCK_DNS_MAP:-}" \
                SETIP_MOCK_TCP_PROBE="${SETIP_MOCK_TCP_PROBE:-}" \
                SETIP_DOCTOR_TIMEOUT="${SETIP_DOCTOR_TIMEOUT:-2.0}" \
                run_engine_mode "doctor_probe" 2>/dev/null
            )" || probe_rc=$?
        fi
        if [ "$probe_rc" -ne 0 ]; then
            _doc_add_check "pf_probe" "error" "转发连通性探测" "探测失败 (${probe_err:-exit ${probe_rc}})"
        else
            local lp pr th rip tp lb drift st lat
            while IFS= read -r pline || [ -n "$pline" ]; do
                pline="${pline%$'\r'}"
                [ -z "$pline" ] && continue
                IFS="$sep" read -r lp pr th rip tp lb drift st lat _ <<< "${pline//$'\t'/$sep}${sep}"
                probe_rows+=("${lp}"$'\t'"${pr}"$'\t'"${th}"$'\t'"${rip}"$'\t'"${tp}"$'\t'"${lb}"$'\t'"${drift}"$'\t'"${st}"$'\t'"${lat}")
                if [ "$st" = "timeout" ] || [ "$st" = "refused" ] || [ "$st" = "dns_fail" ] || [ "$st" = "reserved" ]; then
                    warn_cnt=$((warn_cnt + 1))
                elif [ -n "$drift" ] && [ "$drift" != "-" ]; then
                    warn_cnt=$((warn_cnt + 1))
                fi
            done <<< "$probe_tsv"
        fi
    fi

    if [ "$json_out" -eq 1 ]; then
        local overall="ok"
        [ "$warn_cnt" -gt 0 ] && overall="warn"
        [ "$crit_cnt" -gt 0 ] && overall="error"
        DOC_STATUS="$overall" DOC_CRIT="$crit_cnt" DOC_WARN="$warn_cnt" \
        DOC_CHECKS="$(printf '%s\n' "${check_rows[@]+"${check_rows[@]}"}")" \
        DOC_PROBES="$(printf '%s\n' "${probe_rows[@]+"${probe_rows[@]}"}")" \
        python3 - <<'PY'
import json, os

checks = []
for line in os.environ.get("DOC_CHECKS", "").splitlines():
    if not line:
        continue
    cid, level, title, detail = line.split("\t", 3)
    checks.append({"id": cid, "level": level, "title": title, "detail": detail})

probes = []
for line in os.environ.get("DOC_PROBES", "").splitlines():
    if not line:
        continue
    lp, pr, th, rip, tp, lb, drift, st, lat = line.split("\t", 8)
    lat_val = int(lat) if lat.isdigit() else None
    probes.append({
        "lport": lp,
        "proto": pr,
        "thost": th,
        "resolved_ip": rip,
        "tport": tp,
        "label": lb,
        "dns_drift": drift,
        "status": st,
        "latency_ms": lat_val,
    })

crit_n = int(os.environ["DOC_CRIT"])
print(json.dumps({
    "ok": crit_n == 0,
    "status": os.environ["DOC_STATUS"],
    "critical_count": crit_n,
    "warn_count": int(os.environ["DOC_WARN"]),
    "checks": checks,
    "probes": probes,
}, ensure_ascii=False))
PY
    else
        printf '%s=== setip v%s 健康体检 ===%s\n' "$C_CYAN" "$SETIP_VERSION" "$C_RESET"
        local row cid level title detail sep=$'\x1f'
        for row in ${check_rows[@]+"${check_rows[@]}"}; do
            # shellcheck disable=SC2034
            IFS="$sep" read -r cid level title detail _ <<< "${row//$'\t'/$sep}${sep}"
            case "$level" in
                ok)    printf '  %s[OK]%s   %s: %s\n' "$C_GREEN" "$C_RESET" "$title" "$detail" ;;
                warn)  printf '  %s[WARN]%s %s: %s\n' "$C_YELLOW" "$C_RESET" "$title" "$detail" ;;
                error) printf '  %s[ERR]%s  %s: %s\n' "$C_RED" "$C_RESET" "$title" "$detail" ;;
                *)     printf '  [INFO] %s: %s\n' "$title" "$detail" ;;
            esac
        done
        if [ "${#probe_rows[@]}" -gt 0 ]; then
            printf '%s[转发目标连通性]%s\n' "$C_BOLD" "$C_RESET"
            local lp pr th rip tp lb drift st lat msg_disp
            for row in "${probe_rows[@]}"; do
                IFS="$sep" read -r lp pr th rip tp lb drift st lat _ <<< "${row//$'\t'/$sep}${sep}"
                case "$st" in
                    ok)       msg_disp="${C_GREEN}已连通 ${lat}ms${C_RESET}" ;;
                    timeout)  msg_disp="${C_YELLOW}超时${C_RESET}" ;;
                    refused)  msg_disp="${C_YELLOW}连接被拒绝${C_RESET}" ;;
                    dns_fail) msg_disp="${C_YELLOW}DNS 解析失败${C_RESET}" ;;
                    reserved) msg_disp="${C_YELLOW}保留地址（跳过探测）${C_RESET}" ;;
                    udp_skip) msg_disp="${C_DIM}UDP 跳过${C_RESET}" ;;
                    *)        msg_disp="$st" ;;
                esac
                printf '  %s/%s -> %s (%s:%s) [%s]: %s%s\n' \
                    "$lp" "$pr" "$th" "$rip" "$tp" "$lb" "$msg_disp" \
                    "$([ -n "$drift" ] && [ "$drift" != "-" ] && printf ' [DNS漂移:%s]' "$drift" || true)"
            done
        fi
    fi

    [ "$crit_cnt" -eq 0 ]
}

_cli_doctor() {
    local json_out=0
    _detect_json_flag_strict "" "$@" && json_out=1 || true
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --json) json_out=1 ;;
            -h|--help) _print_help_maybe_json "$json_out"; return 0 ;;
            *) _cli_fail "$json_out" "未知参数: $1"; return 1 ;;
        esac
        shift
    done
    run_doctor "$json_out"
}

# ==================== 自更新与完全卸载 ====================
_extract_sha256_from_file() {
    local sha_file="${1:-}"
    [ -s "$sha_file" ] || return 1
    local line="" tok=""
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#$'\xef\xbb\xbf'}"
        _trim_var line
        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue
        tok="${line%%[[:space:]]*}"
        if [[ "$tok" =~ ^[0-9a-fA-F]{64}$ ]]; then
            printf '%s' "${tok,,}"
            return 0
        fi
    done < "$sha_file"
    return 1
}

_validate_downloaded_setip_script() {
    local script_path="${1:-}"
    local fsize="" first_line="" new_ver=""
    fsize="$(wc -c < "$script_path" 2>/dev/null | tr -d '[:space:]')" || fsize="0"
    IFS= read -r first_line < "$script_path" || true
    first_line="${first_line%$'\r'}"
    new_ver="$(grep -m1 '^SETIP_VERSION="' "$script_path" | cut -d'"' -f2 || true)"

    if ! [[ "$fsize" =~ ^[0-9]+$ ]] \
        || [ "$fsize" -lt 50000 ] \
        || [ "$first_line" != "#!/bin/bash" ] \
        || ! [[ "$new_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9._-]+)?$ ]] \
        || ! grep -q 'SETIP_ENGINE_MODE' "$script_path" \
        || ! grep -q '^main() {' "$script_path" \
        || ! tail -n 5 "$script_path" | grep -qF 'main "$@"' \
        || ! bash -n "$script_path"; then
        return 1
    fi
    printf '%s' "$new_ver"
}

self_update() {
    local do_rollback=0 allow_downgrade=0 skip_verify=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --rollback) do_rollback=1 ;;
            --allow-downgrade) allow_downgrade=1 ;;
            --skip-verify) skip_verify=1 ;;
            -h|--help) print_help; return 0 ;;
            *) log_err "未知参数: $1"; return 1 ;;
        esac
        shift
    done

    SELF_UPDATE_CHANGED=0
    SELF_UPDATE_NEW_VER=""
    require_root
    load_config_readonly || true

    if [ "$do_rollback" -eq 1 ]; then
        _acquire_setip_lock || return 1
        if [ ! -f "$PREV_BIN_FILE" ] || [ ! -s "$PREV_BIN_FILE" ]; then
            _release_setip_lock
            log_err "未找到上一版本备份: ${PREV_BIN_FILE}"
            return 1
        fi
        local rb_ver=""
        if ! rb_ver="$(_validate_downloaded_setip_script "$PREV_BIN_FILE")"; then
            _release_setip_lock
            log_err "备份脚本完整性校验失败: ${PREV_BIN_FILE}"
            return 1
        fi
        local rb_unsafe_reason=""
        if ! validate_safe_path "$SETIP_BIN_PATH"; then
            _release_setip_lock
            log_err "安全校验失败：拒绝回滚至不安全路径: ${SETIP_BIN_PATH}"
            return 1
        fi
        if rb_unsafe_reason="$(_destructive_target_reason "$SETIP_BIN_PATH")"; then
            _release_setip_lock
            log_err "安全校验失败：拒绝回滚覆盖 ${SETIP_BIN_PATH}（${rb_unsafe_reason}）"
            return 1
        fi
        if [ -L "$SETIP_BIN_PATH" ] || [ -d "$SETIP_BIN_PATH" ]; then
            _release_setip_lock
            log_err "安全校验失败：回滚目标不能为符号链接或目录: ${SETIP_BIN_PATH}"
            return 1
        fi
        local bin_dir="" tmp_rb=""
        bin_dir="$(dirname "$SETIP_BIN_PATH")"
        if ! mkdir -p "$bin_dir"; then
            _release_setip_lock
            log_err "回滚创建目录失败"
            return 1
        fi
        if ! tmp_rb="$(mktemp "${bin_dir}/.setip.rb.XXXXXX")" \
            || ! cp "$PREV_BIN_FILE" "$tmp_rb" \
            || ! chmod 0755 "$tmp_rb" \
            || ! mv -Tf -- "$tmp_rb" "$SETIP_BIN_PATH"; then
            rm -f -- "${tmp_rb:-}" 2>/dev/null || true
            _release_setip_lock
            log_err "回滚至 ${SETIP_BIN_PATH} 失败"
            return 1
        fi
        _release_setip_lock
        SELF_UPDATE_CHANGED=1
        SELF_UPDATE_NEW_VER="$rb_ver"
        log_ok "已回滚至上一版本 v${rb_ver}（${SETIP_BIN_PATH}）"
        return 0
    fi

    local clean_mark="${#CLEANUP_DIRS[@]}"
    local work="" tmp_script="" tmp_sha=""
    work="$(mktemp -d)" || return 1
    CLEANUP_DIRS+=("$work")
    tmp_script="${work}/setip.sh"
    tmp_sha="${work}/setip.sh.sha256"

    local -a curl_args=(-fsSL --proto '=https' --tlsv1.2 --max-filesize 10485760 --connect-timeout 15 --max-time 60 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache')
    local -a sha_curl_args=(-fsSL --proto '=https' --tlsv1.2 --max-filesize 4096 --connect-timeout 15 --max-time 30 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache')

    local -a update_urls=()
    if [ -n "${_SETIP_CUSTOM_UPDATE_URL:-}" ]; then
        if ! validate_https_url "$SETIP_UPDATE_URL"; then
            _cleanup_work_from_index "$clean_mark"
            log_err "安全校验失败：SETIP_UPDATE_URL 必须使用 https:// 地址"
            return 1
        fi
        update_urls=("$SETIP_UPDATE_URL")
    else
        if [ -n "${SETIP_GH_MIRROR:-}" ]; then
            if ! validate_https_url "${SETIP_GH_MIRROR%/}"; then
                _cleanup_work_from_index "$clean_mark"
                log_err "安全校验失败：SETIP_GH_MIRROR 必须使用 https:// 地址"
                return 1
            fi
            local m="${SETIP_GH_MIRROR%/}"
            update_urls+=(
                "${m}/https://raw.githubusercontent.com/${SETIP_REPO}/main/setip.sh"
                "${m}/https://github.com/${SETIP_REPO}/releases/latest/download/setip.sh"
            )
        fi
        update_urls+=(
            "https://raw.githubusercontent.com/${SETIP_REPO}/main/setip.sh"
            "https://github.com/${SETIP_REPO}/releases/latest/download/setip.sh"
            "https://cdn.jsdelivr.net/gh/${SETIP_REPO}@main/setip.sh"
            "https://fastly.jsdelivr.net/gh/${SETIP_REPO}@main/setip.sh"
        )
    fi

    local dl_ok=0 used_url="" cand_url=""
    for cand_url in "${update_urls[@]}"; do
        log_info "正在获取 setip: ${cand_url}"
        rm -f -- "$tmp_script"
        if _run_curl_no_lock "${curl_args[@]}" "$cand_url" -o "$tmp_script"; then
            dl_ok=1
            used_url="$cand_url"
            break
        fi
    done

    if [ "$dl_ok" -eq 0 ]; then
        _cleanup_work_from_index "$clean_mark"
        log_err "下载失败，请检查网络或代理"
        return 1
    fi

    # SHA-256 完整性校验
    if [ "$skip_verify" -ne 1 ]; then
        local -a sha_urls=()
        local sha_mandatory=1
        if [ -n "${SETIP_UPDATE_SHA256_URL:-}" ]; then
            sha_urls=("$SETIP_UPDATE_SHA256_URL")
        elif [ -z "${_SETIP_CUSTOM_UPDATE_URL:-}" ]; then
            sha_urls=("${used_url}.sha256")
            if [ -n "${SETIP_GH_MIRROR:-}" ]; then
                local m="${SETIP_GH_MIRROR%/}"
                sha_urls+=(
                    "${m}/https://github.com/${SETIP_REPO}/releases/latest/download/setip.sh.sha256"
                    "${m}/https://raw.githubusercontent.com/${SETIP_REPO}/main/setip.sh.sha256"
                )
            fi
            sha_urls+=(
                "https://github.com/${SETIP_REPO}/releases/latest/download/setip.sh.sha256"
                "https://raw.githubusercontent.com/${SETIP_REPO}/main/setip.sh.sha256"
                "https://cdn.jsdelivr.net/gh/${SETIP_REPO}@main/setip.sh.sha256"
                "https://fastly.jsdelivr.net/gh/${SETIP_REPO}@main/setip.sh.sha256"
            )
        else
            sha_urls=("${SETIP_UPDATE_URL}.sha256")
            sha_mandatory=0
        fi

        local sha_dl_ok=0 s_url="" expected_sha=""
        for s_url in "${sha_urls[@]}"; do
            rm -f -- "$tmp_sha"
            if _run_curl_no_lock "${sha_curl_args[@]}" "$s_url" -o "$tmp_sha" && expected_sha="$(_extract_sha256_from_file "$tmp_sha")"; then
                sha_dl_ok=1
                break
            fi
        done

        if [ "$sha_dl_ok" -eq 1 ]; then
            local actual_sha=""
            actual_sha="$(_hash_stdin_sha256 < "$tmp_script" 2>/dev/null || true)"
            actual_sha="${actual_sha,,}"
            if [ -z "$actual_sha" ] || [ "$actual_sha" != "$expected_sha" ]; then
                _cleanup_work_from_index "$clean_mark"
                log_err "SHA-256 校验不匹配（预期 ${expected_sha}，实际 ${actual_sha:-unknown}），已中止更新"
                return 1
            fi
            log_ok "SHA-256 校验通过"
        elif [ "$sha_mandatory" -eq 1 ]; then
            _cleanup_work_from_index "$clean_mark"
            log_err "未获取到有效 SHA-256 校验文件，已中止更新（可用 --skip-verify 跳过）"
            return 1
        else
            log_warn "自定义更新源未提供 .sha256 校验文件，跳过校验"
        fi
    fi

    local new_ver="" self_src="${BASH_SOURCE[0]:-}"
    if ! new_ver="$(_validate_downloaded_setip_script "$tmp_script")"; then
        _cleanup_work_from_index "$clean_mark"
        log_err "下载脚本完整性或语法校验失败，已中止更新"
        return 1
    fi

    local cmp_rc=""
    cmp_rc="$(_semver_cmp "$new_ver" "$SETIP_VERSION")"
    if [ "$cmp_rc" = "-1" ] && [ "$allow_downgrade" -ne 1 ]; then
        _cleanup_work_from_index "$clean_mark"
        log_err "拒绝降级: 目标版本 v${new_ver} 低于当前 v${SETIP_VERSION}（加 --allow-downgrade 允许降级）"
        return 1
    fi

    local is_latest=0
    if [ -f "$SETIP_BIN_PATH" ] && [ "$new_ver" = "$SETIP_VERSION" ] && cmp -s "$tmp_script" "$SETIP_BIN_PATH"; then
        if [ -z "$self_src" ] || [ ! -f "$self_src" ] || [ "$self_src" -ef "$SETIP_BIN_PATH" ] || cmp -s "$tmp_script" "$self_src"; then
            is_latest=1
        fi
    fi
    if [ "$is_latest" -eq 1 ]; then
        _cleanup_work_from_index "$clean_mark"
        log_ok "当前已是最新版本 v${SETIP_VERSION}，无需更新"
        return 0
    fi

    local unsafe_reason="" bin_dir="" tmp_target=""
    if ! validate_safe_path "$SETIP_BIN_PATH"; then
        _cleanup_work_from_index "$clean_mark"
        log_err "安全校验失败：安装目标路径不合法: ${SETIP_BIN_PATH}"
        return 1
    fi
    if unsafe_reason="$(_destructive_target_reason "$SETIP_BIN_PATH")"; then
        _cleanup_work_from_index "$clean_mark"
        log_err "安全校验失败：拒绝覆盖 ${SETIP_BIN_PATH}（${unsafe_reason}）"
        return 1
    fi
    bin_dir="$(dirname "$SETIP_BIN_PATH")"
    if ! mkdir -p "$bin_dir"; then
        _cleanup_work_from_index "$clean_mark"
        log_err "创建目标目录失败: ${bin_dir}"
        return 1
    fi

    _acquire_setip_lock || {
        _cleanup_work_from_index "$clean_mark"
        return 1
    }

    if [ -f "$SETIP_BIN_PATH" ]; then
        mkdir -p "$SETIP_DIR" 2>/dev/null || true
        local tmp_prev=""
        if tmp_prev="$(mktemp "${SETIP_DIR}/.setip.prev.XXXXXX" 2>/dev/null)"; then
            if cp "$SETIP_BIN_PATH" "$tmp_prev" 2>/dev/null \
                && chmod 0755 "$tmp_prev" 2>/dev/null \
                && mv -f -- "$tmp_prev" "$PREV_BIN_FILE" 2>/dev/null; then
                :
            else
                rm -f -- "$tmp_prev" 2>/dev/null || true
            fi
        fi
    fi

    if ! tmp_target="$(mktemp "${bin_dir}/.setip.new.XXXXXX")" \
        || ! cp "$tmp_script" "$tmp_target" \
        || ! chmod 0755 "$tmp_target" \
        || ! mv -f -- "$tmp_target" "$SETIP_BIN_PATH"; then
        rm -f -- "${tmp_target:-}" 2>/dev/null || true
        _release_setip_lock
        _cleanup_work_from_index "$clean_mark"
        log_err "安装更新至 ${SETIP_BIN_PATH} 失败"
        return 1
    fi

    _release_setip_lock
    _cleanup_work_from_index "$clean_mark"
    # shellcheck disable=SC2034
    SELF_UPDATE_CHANGED=1
    # shellcheck disable=SC2034
    SELF_UPDATE_NEW_VER="$new_ver"
    log_ok "setip 已更新: v${SETIP_VERSION} -> v${new_ver}（${SETIP_BIN_PATH}）"
}

uninstall_setip() {
    require_root
    local auto_yes="${1:-0}"
    local force_uninstall="${2:-0}"
    local purge_npm="${3:-0}"
    local clean_inc="${4:-0}"
    local uninst_err=0
    [ "$force_uninstall" = "1" ] && SETIP_FORCE="1"

    if [ "$auto_yes" != "1" ]; then
        if [ ! -t 0 ]; then
            log_err "非交互模式下卸载请显式传入 --yes"
            return 1
        fi
        if ! prompt_confirm "${C_RED}确认完全卸载 setip？（将清空规则、服务、cron、配置及 ${SETIP_BIN_PATH}） [y/N]: ${C_RESET}" n; then
            log_info "已取消卸载"
            return 0
        fi
    fi

    local orig_setip_dir="" orig_bin_path="" orig_systemd_dir="" npm_out_dir_hint=""
    orig_setip_dir="$(strip_trailing_slash "$SETIP_DIR")"
    orig_bin_path="$SETIP_BIN_PATH"
    orig_systemd_dir="$SETIP_SYSTEMD_DIR"
    npm_out_dir_hint="$NPM_OUT_DIR"

    if [ -f "$CONF_FILE" ] && [ -r "$CONF_FILE" ]; then
        local parsed_npm_dir=""
        parsed_npm_dir="$(
            if _source_conf_file_safe "$CONF_FILE" >/dev/null 2>&1; then
                printf '%s' "${NPM_OUT_DIR:-}"
            fi
        )" || true
        _trim_var parsed_npm_dir
        if [ -n "$parsed_npm_dir" ]; then
            npm_out_dir_hint="$parsed_npm_dir"
        fi
    fi

    # 1) 获取并发锁（超时时除非 --force 否则中止）
    local lock_held=0
    if [ -d "$orig_setip_dir" ]; then
        if _acquire_setip_lock; then
            lock_held=1
        elif [ "${SETIP_FORCE:-0}" = "1" ]; then
            log_warn "获取并发锁超时，因 --force 继续卸载"
            uninst_err=1
        else
            log_err "获取并发锁超时，已中止卸载（如需强制清理请加 --force）"
            return 1
        fi
    fi

    # 2) 清理 crontab
    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local current="" filtered=""
        if current="$(_read_current_crontab)"; then
            if [ -n "$current" ]; then
                if filtered="$(_filter_setip_cron_lines "$orig_bin_path" "$current")"; then
                    if _write_crontab_or_clear "$filtered" 1; then
                        log_ok "已移除 setip 定时任务"
                    else
                        log_err "写入 crontab 失败"
                        uninst_err=1
                    fi
                else
                    log_err "过滤 crontab 失败，已保留原 crontab"
                    uninst_err=1
                fi
            else
                log_ok "已移除 setip 定时任务"
            fi
        else
            log_err "读取 crontab 失败"
            uninst_err=1
        fi
    fi

    # 3) 移除 systemd 服务与 timer
    if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        local u_sfx=""
        for u_sfx in fw pf all; do
            _run_no_lock_fd systemctl --no-ask-password stop "setip-resume-${u_sfx}.timer" "setip-resume-${u_sfx}.service" >/dev/null 2>&1 || true
            _run_no_lock_fd systemctl --no-ask-password reset-failed "setip-resume-${u_sfx}.timer" "setip-resume-${u_sfx}.service" >/dev/null 2>&1 || true
        done
    fi
    cleanup_systemd_timers "$orig_systemd_dir" || uninst_err=1
    local unit_path="${orig_systemd_dir}/${SYSTEMD_UNIT}"
    if [ -f "$unit_path" ]; then
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            _run_no_lock_fd systemctl --no-ask-password disable --now "$SYSTEMD_UNIT" >/dev/null 2>&1 || true
        fi
        rm -f -- "$unit_path" || uninst_err=1
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            _run_no_lock_fd systemctl --no-ask-password daemon-reload >/dev/null 2>&1 || true
        fi
        log_ok "已移除 systemd 服务: ${SYSTEMD_UNIT}"
    fi

    # 4) 清空防火墙表、端口转发表及可选清理未引用 NPM 规则
    if ! clear_firewall_table; then
        log_warn "清空 GeoIP 防火墙表失败，继续卸载"
        uninst_err=1
    fi
    if ! clear_forward_table; then
        log_warn "清空端口转发表失败，继续卸载"
        uninst_err=1
    fi
    if [ "$clean_inc" = "1" ]; then
        if [ "$purge_npm" = "1" ] && [ -d "$npm_out_dir_hint" ]; then
            NPM_OUT_DIR="$npm_out_dir_hint" clean_npm_geoip_includes --all || uninst_err=1
        else
            NPM_OUT_DIR="$npm_out_dir_hint" clean_npm_geoip_includes --reload --all || uninst_err=1
        fi
    fi
    if [ "$purge_npm" = "1" ] && [ -d "$npm_out_dir_hint" ]; then
        NPM_OUT_DIR="$npm_out_dir_hint" cleanup_unreferenced_npm_confs || uninst_err=1
    fi

    # 5) 释放锁并切出配置目录
    if [ "$lock_held" -eq 1 ]; then
        _release_setip_lock || true
    fi
    cd / 2>/dev/null || true

    # 6) 移除配置目录与可执行文件（黑名单 + 受保护路径双重校验，防止 SETIP_DIR/SETIP_BIN_PATH 被误设）
    if [ -d "$orig_setip_dir" ]; then
        local unsafe_dir_reason=""
        if ! validate_safe_path "$orig_setip_dir"; then
            log_err "拒绝删除不安全路径: ${orig_setip_dir}"
            uninst_err=1
        elif unsafe_dir_reason="$(_destructive_target_reason "$orig_setip_dir")"; then
            log_err "拒绝删除受保护路径: ${orig_setip_dir}（${unsafe_dir_reason}）"
            uninst_err=1
        else
            rm -rf -- "$orig_setip_dir" || uninst_err=1
            log_ok "已删除配置目录: ${orig_setip_dir}"
        fi
    fi

    if [ -f "$orig_bin_path" ]; then
        local unsafe_bin_reason=""
        if ! validate_safe_path "$orig_bin_path"; then
            log_err "拒绝删除不安全路径: ${orig_bin_path}"
            uninst_err=1
        elif unsafe_bin_reason="$(_destructive_target_reason "$orig_bin_path")"; then
            log_err "拒绝删除受保护路径: ${orig_bin_path}（${unsafe_bin_reason}）"
            uninst_err=1
        else
            rm -f -- "$orig_bin_path" || uninst_err=1
            log_ok "已删除命令文件: ${orig_bin_path}"
        fi
    fi

    if command -v nft >/dev/null 2>&1; then
        local legacy_tbl=""
        for legacy_tbl in geoip_region geoip_all; do
            if _nft_table_exists inet "$legacy_tbl"; then
                log_warn "检测到旧表 table inet ${legacy_tbl}，可执行 nft delete table inet ${legacy_tbl} 清理"
            fi
        done
    fi

    if [ "$uninst_err" -ne 0 ]; then
        log_warn "setip 卸载已完成，但部分清理步骤发生异常（请核查上方告警）"
        return 1
    fi
    if [ "$purge_npm" = "1" ]; then
        log_ok "setip 已完全卸载（未被引用的受管 NPM .conf 已一并清理）"
    else
        log_ok "setip 已完全卸载（为防 Nginx 引用报错，${npm_out_dir_hint} 中的 .conf 已保留；如需一并清理未引用文件可加 --purge-npm）"
    fi
    return 0
}

# ==================== 帮助与入口 ====================
print_help() {
    cat <<EOF
setip v${SETIP_VERSION}

用法:
  setip                                        启动交互菜单
  setip apply [--fw|--pf|--npm] [--refresh] [--cache] [--force]
                                               [--allow-unsigned] [--allow-stale-manifest]
                                               应用规则（默认更新 IP 库并全量同步；
                                               --fw/--pf/--npm 默认复用缓存）
  setip update [--fw|--pf|--npm] [--cache] [--force]
                                               更新 IP 库并同步规则
  setip pf-refresh                             刷新域名转发 DNS 解析
  setip fw <add|del|toggle|list> ...           非交互管理端口限制规则 [--replace|--apply|--force|--json]
  setip pf <add|del|toggle|list> ...           非交互管理端口转发规则 [--proto|--tport|--label|--geoip|--no-probe|--apply|--force|--json]
  setip npm <add|del|toggle|list|clean-includes> [--replace|--no-enable|--clean-includes|--apply|--force|--json]
                                               非交互管理 NPM 规则与清理站点 include
  setip pause [fw|pf|all] [--minutes N]        应急暂停规则
  setip resume [fw|pf|all] [--if-expired]      恢复已暂停规则
  setip doctor [--json]                        全链路健康体检
  setip test <IP> [端口]                       离线测试 IP 归属与放行结果
  setip npm-list                               查看 NPM 引用清单
  setip status [--verbose|-v] [--json]         查看状态（-v 输出 nftables 详情与日志）
  setip detect-npm                             检测 NPM 环境
  setip cleanup-legacy                         清理旧版残留
  setip self-update [--rollback] [--allow-downgrade] [--skip-verify]
                                               更新或回滚 setip
  setip uninstall [--yes] [--purge-npm] [--clean-includes] [--force]
                                               完全卸载 setip
  setip --version                              显示版本
  setip --help                                 显示帮助
EOF
}

_check_no_extra_args() {
    local subcmd="$1"
    shift
    if [ "$#" -eq 0 ]; then
        return 0
    fi
    case "$1" in
        -h|--help)
            print_help
            return 2
            ;;
        *)
            log_err "子命令 '${subcmd}' 不接受额外参数: $1"
            return 1
            ;;
    esac
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        "")
            interactive_menu
            ;;
        apply|update)
            local is_update=0 SETIP_NONBLOCK_LOCK=0
            if [ "$cmd" = "update" ]; then
                is_update=1
                SETIP_NONBLOCK_LOCK=1
            fi
            shift
            local do_fw=0 do_pf=0 do_npm=0
            local cache_mode=""
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --force|-f) SETIP_FORCE="1" ;;
                    --fw) do_fw=1 ;;
                    --pf) do_pf=1 ;;
                    --npm) do_npm=1 ;;
                    --refresh) cache_mode="force_refresh" ;;
                    --strict-refresh) cache_mode="force_refresh"; SETIP_STRICT_REFRESH="1" ;;
                    --allow-unsigned) SETIP_ALLOW_UNSIGNED_DATA="1"; SETIP_REQUIRE_DATA_SIG="0" ;;
                    --allow-stale-manifest) SETIP_ALLOW_STALE_MANIFEST="1" ;;
                    --cache) cache_mode="prefer_cache" ;;
                    -h|--help) print_help; return 0 ;;
                    *) log_err "未知参数: $1"; return 1 ;;
                esac
                shift
            done
            if [ "$is_update" -eq 1 ] && [ "$((do_fw + do_pf + do_npm))" -gt 0 ]; then
                log_warn "update 将按指定模块执行局部同步"
            fi
            local default_partial_cache="prefer_cache"
            if [ "$is_update" -eq 1 ]; then
                default_partial_cache="force_refresh"
            fi
            if [ "$do_fw" -eq 0 ] && [ "$do_pf" -eq 0 ] && [ "$do_npm" -eq 0 ]; then
                apply_all "${cache_mode:-force_refresh}"
            elif [ "$do_fw" -eq 1 ] && [ "$do_pf" -eq 1 ] && [ "$do_npm" -eq 1 ]; then
                apply_all "${cache_mode:-$default_partial_cache}"
            else
                local eff_cache="${cache_mode:-$default_partial_cache}"
                local mod_count=0
                mod_count=$((do_fw + do_pf + do_npm))
                if [ "$mod_count" -gt 1 ]; then
                    require_root || return 1
                    ensure_dependencies || return 1
                    local lock_rc=0
                    _acquire_setip_lock "$SETIP_NONBLOCK_LOCK" || lock_rc=$?
                    if [ "$SETIP_NONBLOCK_LOCK" = "1" ] && [ "$lock_rc" -eq 2 ]; then
                        log_info "另一 setip 进程正在运行，已跳过本次操作"
                        return 0
                    elif [ "$lock_rc" -ne 0 ]; then
                        return 1
                    fi
                    local comb_rc=0
                    if [ "$do_fw" -eq 1 ]; then
                        apply_fw_only "$eff_cache" || comb_rc=$?
                    fi
                    if [ "$comb_rc" -eq 0 ] && [ "$do_pf" -eq 1 ]; then
                        apply_pf_only || comb_rc=$?
                    fi
                    if [ "$comb_rc" -eq 0 ] && [ "$do_npm" -eq 1 ]; then
                        apply_npm_only "$eff_cache" || comb_rc=$?
                    fi
                    _release_setip_lock
                    return "$comb_rc"
                else
                    if [ "$do_fw" -eq 1 ]; then
                        apply_fw_only "$eff_cache" || return 1
                    fi
                    if [ "$do_pf" -eq 1 ]; then
                        apply_pf_only || return 1
                    fi
                    if [ "$do_npm" -eq 1 ]; then
                        apply_npm_only "$eff_cache" || return 1
                    fi
                fi
            fi
            ;;
        pf-refresh)
            shift
            local arg_rc=0
            _check_no_extra_args "pf-refresh" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            refresh_pf_dns
            ;;
        fw)
            shift
            _cli_fw "$@"
            ;;
        pf)
            shift
            _cli_pf "$@"
            ;;
        npm)
            shift
            _cli_npm "$@"
            ;;
        pause)
            shift
            _cli_pause "$@"
            ;;
        resume)
            shift
            _cli_resume "$@"
            ;;
        doctor)
            shift
            _cli_doctor "$@"
            ;;
        test)
            shift
            if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
                print_help
                return 0
            fi
            if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
                log_err "用法: setip test <IP地址> [端口号]"
                return 1
            fi
            run_ip_test "$1" "${2:-}"
            ;;
        npm-list)
            shift
            local arg_rc=0
            _check_no_extra_args "npm-list" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
                log_err "配置文件 ${CONF_FILE} 不可读（建议 sudo setip npm-list）"
                return 1
            fi
            if ! load_config_readonly; then
                log_err "${CONFIG_LOAD_ERR:-加载配置失败}"
                return 1
            fi
            show_npm_cheatsheet
            ;;
        status)
            shift
            show_status "$@"
            ;;
        detect-npm)
            shift
            local arg_rc=0
            _check_no_extra_args "detect-npm" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            print_npm_detection
            ;;
        cleanup-legacy)
            shift
            local arg_rc=0
            _check_no_extra_args "cleanup-legacy" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            require_root
            load_config_readonly || true
            cleanup_legacy
            ;;
        self-update)
            shift
            self_update "$@"
            ;;
        uninstall)
            shift
            local auto_yes="0" force_uninst="0" purge_npm="0" clean_inc="0"
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --yes|-y) auto_yes="1" ;;
                    --force|-f) force_uninst="1" ;;
                    --purge-npm) purge_npm="1" ;;
                    --clean-includes) clean_inc="1"; purge_npm="1" ;;
                    -h|--help) print_help; return 0 ;;
                    *) log_err "未知参数: $1"; return 1 ;;
                esac
                shift
            done
            uninstall_setip "$auto_yes" "$force_uninst" "$purge_npm" "$clean_inc"
            ;;
        --version|-v|version)
            shift
            local arg_rc=0
            _check_no_extra_args "--version" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            printf 'setip %s\n' "$SETIP_VERSION"
            ;;
        --help|-h|help)
            print_help
            ;;
        *)
            log_err "未知子命令: ${cmd}"
            print_help >&2
            return 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]] && [ "${SETIP_LIB_ONLY:-0}" != "1" ]; then
    main "$@"
fi
