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
