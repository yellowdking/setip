#!/bin/bash
# =====================================================================
# setip - Linux / Debian GeoIP 地区访问限制与端口转发管理工具
# 项目地址: https://github.com/yellowdking/setip
# =====================================================================
set -Eeuo pipefail

export PATH="${PATH:+${PATH}:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

SETIP_VERSION="1.3.1"
SETIP_REPO="${SETIP_REPO:-yellowdking/setip}"
SETIP_UPDATE_URL="${SETIP_UPDATE_URL:-https://raw.githubusercontent.com/${SETIP_REPO}/main/setip.sh}"

# 可通过环境变量覆盖，便于无 root 隔离测试
SETIP_DIR="${SETIP_DIR:-/opt/geoip}"
SETIP_BIN_PATH="${SETIP_BIN_PATH:-/usr/local/bin/setip}"
SETIP_SYSTEMD_DIR="${SETIP_SYSTEMD_DIR:-/etc/systemd/system}"
SETIP_SYSCTL_DIR="${SETIP_SYSCTL_DIR:-/etc/sysctl.d}"
SETIP_LEGACY_ROOT_DIR="${SETIP_LEGACY_ROOT_DIR:-/root/geoip}"
SETIP_NO_ROOT_CHECK="${SETIP_NO_ROOT_CHECK:-0}"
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
LOCK_FILE="${SETIP_DIR}/.setip.lock"
IP_CACHE_TTL="${SETIP_IP_CACHE_TTL:-604800}"

NFT_TABLE="setip_geoip"
PF_NFT_TABLE="setip_forward"
PF_CONNMARK="0x5e710000"
PF_CONNMARK_MASK="0xffff0000"
SYSTEMD_UNIT="setip-geoip.service"
SYSCTL_PF_FILE="${SETIP_SYSCTL_DIR}/99-setip-forward.conf"
CRON_TAG="# setip-geoip-auto-update"
PF_CRON_TAG="# setip-pf-dns-refresh"

# 运行时配置默认值（加载 geoip.conf 前初始化，避免 set -u 与 ShellCheck 告警）
PROXY=""
BASE_URL="https://metowolf.github.io/iplist/data"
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
APPLIED_AT=""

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
        if command -v flock >/dev/null 2>&1; then
            flock -u 9 2>/dev/null || true
        fi
        exec 9>&- 2>/dev/null || true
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

log_info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$1"; }
log_ok()   { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$1"; }
log_warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$1" >&2; }
log_err()  { printf '%s[ERR]%s %s\n' "$C_RED" "$C_RESET" "$1" >&2; }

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
    local raw="$1"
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
    local input="$1"
    local normalized tok resolved
    normalized="${input//，/,}"
    normalized="${normalized//、/,}"
    normalized="${normalized//；/,}"
    normalized="${normalized//;/,}"
    normalized="${normalized//$'\t'/,}"
    normalized="${normalized//$'\r'/,}"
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
    local csv="$1"
    printf '%s' "${csv//,/_}"
}

# 将逗号分隔简码格式化为中文+简码显示（如 gx,hb -> 广西(gx)+湖北(hb)）
format_regions_display() {
    local csv="$1"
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

# 显示美观的多列中文 34 省菜单（支持 compact 紧凑提示与 full 完整列表）
print_province_table() {
    local mode="${1:-full}"
    if [ "$mode" = "compact" ]; then
        printf '\n%s=== 地区快捷提示（支持序号 1-34 / 简码 / 中文省名 / 6位代码，逗号或空格分隔）===%s\n' "$C_CYAN" "$C_RESET"
        printf '  常用: %schina%s(中国大陆)  %scn%s(含港澳台)  %sbj%s(北京)  %ssh%s(上海)  %sgd%s(广东)  %szj%s(浙江)  %sjs%s(江苏)\n' \
            "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
        printf '        %ssc%s(四川)  %shb%s(湖北)  %sgx%s(广西)  %sfj%s(福建)  %ssd%s(山东)  %shk%s(香港)  %stw%s(台湾)\n' \
            "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
        printf '  示例: gx  |  20,17,19  |  广西,湖北,广东  |  450000  |  china\n'
        printf '  %s提示: 输入 ? 展开全部 34 省列表，输入 q 取消%s\n\n' "$C_DIM" "$C_RESET"
        return 0
    fi
    printf '\n%s=== 中国 34 省级地区列表（可混用序号 / 简码 / 中文名 / 6位代码，逗号或空格分隔）===%s\n' "$C_CYAN" "$C_RESET"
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
    printf '  %schina%s) 中国大陆（不含港澳台）      %scn%s) 中国（含港澳台）\n' "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '  示例: 20,17,19  或  gx,hb,gd  或  广西,湖北,广东  或  450000  或  china\n\n'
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
    local cmd
    for cmd in curl python3 nft crontab; do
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
    if [[ "$v" != *\\* && "$v" != *\"* && "$v" != *\$* && "$v" != *"$bt"* ]]; then
        printf '%s' "$v"
        return 0
    fi
    local out="" i ch len="${#v}"
    for ((i = 0; i < len; i++)); do
        ch="${v:i:1}"
        case "$ch" in
            \\|\"|\$|"$bt") out+="\\${ch}" ;;
            *) out+="$ch" ;;
        esac
    done
    printf '%s' "$out"
}

_reset_config_defaults() {
    PROXY=""
    BASE_URL="https://metowolf.github.io/iplist/data"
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

_source_conf_file_safe() {
    local conf_path="$1"
    local _orig_setip_dir="$SETIP_DIR"
    local _orig_bin_path="$SETIP_BIN_PATH"
    local _orig_systemd_dir="$SETIP_SYSTEMD_DIR"
    local _orig_sysctl_dir="$SETIP_SYSCTL_DIR"
    local _orig_legacy_dir="$SETIP_LEGACY_ROOT_DIR"
    local _orig_conf="$CONF_FILE"
    local _orig_cache="$CACHE_DIR"
    local _orig_rules_nft="$RULES_NFT"
    local _orig_pf_nft="$PF_NFT"
    local _orig_pf_dns="$PF_DNS_STATE"
    local _orig_log="$LOG_FILE"
    local _orig_pf_log="$PF_LOG_FILE"
    local _orig_applied="$APPLIED_STATE_FILE"
    local _orig_unconf="$FW_UNCONFIRMED_FILE"
    local _orig_last_good="$FW_LAST_GOOD_FILE"
    local _orig_lock="$LOCK_FILE"
    local _orig_nft_tbl="$NFT_TABLE"
    local _orig_pf_tbl="$PF_NFT_TABLE"

    _reset_config_defaults

    local src_target="$conf_path"
    local tmp_clean=""
    local raw_conf=""
    raw_conf="$(< "$conf_path")" || return 1
    if [[ "$raw_conf" == *$'\r'* ]]; then
        tmp_clean="$(mktemp "${TMPDIR:-/tmp}/setip-conf.XXXXXX")" || return 1
        chmod 0600 "$tmp_clean" 2>/dev/null || true
        if ! printf '%s\n' "${raw_conf//$'\r'/}" > "$tmp_clean"; then
            rm -f -- "$tmp_clean"
            return 1
        fi
        src_target="$tmp_clean"
    fi

    local preflight_ok=1
    if ! bash -n "$src_target" 2>/dev/null; then
        preflight_ok=0
    else
        # shellcheck source=/dev/null
        if ! ( set -e -u; source "$src_target" >/dev/null 2>&1 ); then
            preflight_ok=0
        fi
    fi

    local src_rc=0
    if [ "$preflight_ok" -eq 1 ]; then
        # shellcheck source=/dev/null
        source "$src_target" || src_rc=$?
    else
        src_rc=1
    fi

    if [ -n "$tmp_clean" ]; then
        rm -f -- "$tmp_clean" 2>/dev/null || true
    fi

    SETIP_DIR="$_orig_setip_dir"
    SETIP_BIN_PATH="$_orig_bin_path"
    SETIP_SYSTEMD_DIR="$_orig_systemd_dir"
    SETIP_SYSCTL_DIR="$_orig_sysctl_dir"
    SETIP_LEGACY_ROOT_DIR="$_orig_legacy_dir"
    CONF_FILE="$_orig_conf"
    CACHE_DIR="$_orig_cache"
    RULES_NFT="$_orig_rules_nft"
    PF_NFT="$_orig_pf_nft"
    PF_DNS_STATE="$_orig_pf_dns"
    LOG_FILE="$_orig_log"
    PF_LOG_FILE="$_orig_pf_log"
    APPLIED_STATE_FILE="$_orig_applied"
    FW_UNCONFIRMED_FILE="$_orig_unconf"
    FW_LAST_GOOD_FILE="$_orig_last_good"
    LOCK_FILE="$_orig_lock"
    NFT_TABLE="$_orig_nft_tbl"
    PF_NFT_TABLE="$_orig_pf_tbl"

    if [ "$src_rc" -ne 0 ]; then
        _reset_config_defaults
        return 1
    fi
    [ -n "${BASE_URL:-}" ] || BASE_URL="https://metowolf.github.io/iplist/data"
    return 0
}

save_config() {
    mkdir -p "$SETIP_DIR" "$CACHE_DIR" || return 1
    local tmp_conf=""
    tmp_conf="$(mktemp "${CONF_FILE}.tmp.XXXXXX")" || return 1
    if ! {
        printf '# =====================================================================\n'
        printf '# setip 配置文件（由 setip 自动生成，也可手动编辑）\n'
        printf '# =====================================================================\n'
        printf 'PROXY="%s"\n' "$(escape_conf_val "$PROXY")"
        printf 'BASE_URL="%s"\n' "$(escape_conf_val "$BASE_URL")"
        printf '\n'
        printf '# NPM 地区规则配置\n'
        printf 'ENABLE_NPM="%s"\n' "$(escape_conf_val "$ENABLE_NPM")"
        printf 'NPM_RUNTIME="%s"\n' "$(escape_conf_val "$NPM_RUNTIME")"
        printf 'NPM_CONTAINER="%s"\n' "$(escape_conf_val "$NPM_CONTAINER")"
        printf 'NPM_OUT_DIR="%s"\n' "$(escape_conf_val "$NPM_OUT_DIR")"
        printf 'NPM_INCLUDE_PREFIX="%s"\n' "$(escape_conf_val "$NPM_INCLUDE_PREFIX")"
        printf 'NPM_ALL_PROVINCES="%s"\n' "$(escape_conf_val "$NPM_ALL_PROVINCES")"
        printf '\n'
        printf '# 防火墙配置\n'
        printf 'ENABLE_FW="%s"\n' "$(escape_conf_val "$ENABLE_FW")"
        printf 'LOCAL_ALLOW="%s"\n' "$(escape_conf_val "$LOCAL_ALLOW")"
        printf 'IPV6_MODE="%s"\n' "$(escape_conf_val "$IPV6_MODE")"
        printf 'EXTRA_ALLOW="%s"\n' "$(escape_conf_val "$EXTRA_ALLOW")"
        printf 'ENABLE_SSH_ROLLBACK="%s"\n' "$(escape_conf_val "$ENABLE_SSH_ROLLBACK")"
        printf 'SSH_ROLLBACK_TIMEOUT="%s"\n' "$(escape_conf_val "$SSH_ROLLBACK_TIMEOUT")"
        printf '\n'
        printf '# 端口转发配置\n'
        printf 'ENABLE_PF="%s"\n' "$(escape_conf_val "$ENABLE_PF")"
        printf 'PF_DNS_CRON="%s"\n' "$(escape_conf_val "$PF_DNS_CRON")"
        printf '\n'
        printf '# 定时自动更新\n'
        printf 'ENABLE_CRON="%s"\n' "$(escape_conf_val "$ENABLE_CRON")"
        printf 'CRON_SCHEDULE="%s"\n' "$(escape_conf_val "$CRON_SCHEDULE")"
        printf '\n'
        printf '# GeoIP 规则列表: "地区简码或6位代码(逗号分隔)|端口(空格分隔) 或 NPM自定义组名"\n'
        printf 'RULES=(\n'
        local r
        for r in ${RULES[@]+"${RULES[@]}"}; do
            printf '    "%s"\n' "$(escape_conf_val "$r")"
        done
        printf ')\n'
        printf '\n'
        printf '# 端口转发列表: "监听端口|目标地址(IPv4或域名)|目标端口|协议(tcp/udp/both)|备注名"\n'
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
}

load_config() {
    mkdir -p "$SETIP_DIR" "$CACHE_DIR" || return 1
    if [ -f "$CONF_FILE" ]; then
        if ! _source_conf_file_safe "$CONF_FILE"; then
            RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
            log_err "配置文件语法或内容异常，加载失败: ${CONF_FILE}"
            return 1
        fi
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

load_config_readonly() {
    if [ -f "$CONF_FILE" ] && [ -r "$CONF_FILE" ]; then
        if ! _source_conf_file_safe "$CONF_FILE"; then
            log_warn "配置文件 ${CONF_FILE} 存在语法错误或损坏，当前降级展示默认配置"
        fi
    elif [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
        _reset_config_defaults
        log_warn "配置文件 ${CONF_FILE} 不可读（可能需要 root 权限），当前展示默认配置"
    else
        _reset_config_defaults
    fi

    RUNTIME_BASE_URL="${SETIP_BASE_URL:-}"
}

# ==================== 公共输入、提示与会话状态辅助 ====================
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
        log_err "编号无效，请输入 1-${_psi_max} 之间的数字（输入 q 取消）"
    done
}

# ==================== 规则分类、端口与地址校验辅助 ====================
escape_ere() {
    printf '%s' "${1:-}" | sed 's/[][\.^$*+?{}()|]/\\&/g'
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

validate_cron_schedule() {
    local sched="${1:-}"
    case "$sched" in
        *$'\n'*|*$'\r'*) return 1 ;;
    esac
    sched="${sched#"${sched%%[![:space:]]*}"}"
    sched="${sched%"${sched##*[![:space:]]}"}"
    [ -n "$sched" ] || return 1
    [[ "$sched" =~ ^([0-9*/,-]+[[:blank:]]+){4}[0-9*/,-]+$ ]]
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

validate_safe_path() {
    local raw="${1:-}"
    [ -n "$raw" ] || return 1
    case "$raw" in
        *$'\n'*|*$'\r'*|*[[:cntrl:]]*) return 1 ;;
    esac
    [[ "$raw" == /* ]] || return 1
    local p=""
    p="$(_normalize_check_path "$raw")"
    case "$p" in
        */..|*/../*|*/.|*/./*) return 1 ;;
    esac
    [[ "$p" =~ ^/.+ ]] || return 1
    case "$p" in
        /|/etc|/usr|/var|/bin|/sbin|/lib|/lib64|/boot|/root|/home|/opt|/tmp|/proc|/sys|/dev|/run|\
        /usr/local|/usr/local/bin|/usr/local/sbin|/usr/bin|/usr/sbin|/usr/lib|/usr/lib64|\
        /var/lib|/var/log|/var/run|/var/tmp|\
        /etc/systemd|/etc/systemd/system|/etc/sysctl.d|/etc/ssh)
            return 1
            ;;
    esac
    return 0
}

validate_npm_out_dir() {
    local raw="${1:-}"
    validate_safe_path "$raw" || return 1
    local p="" setip_clean="" cache_clean=""
    p="$(_normalize_check_path "$raw")"
    setip_clean="$(_normalize_check_path "${SETIP_DIR:-/opt/geoip}")"
    cache_clean="$(_normalize_check_path "${CACHE_DIR:-/opt/geoip/cache}")"
    if [ "$p" = "$setip_clean" ] || [ "$p" = "$cache_clean" ]; then
        return 1
    fi
    case "$p" in
        /etc/nginx|/etc/nginx/conf.d|/etc/nginx/sites-enabled|/etc/nginx/sites-available|/etc/nginx/modules-enabled|\
        */nginx/proxy_host|*/nginx/redirection_host|*/nginx/dead_host|*/nginx/stream|*/nginx/custom)
            return 1
            ;;
    esac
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
    local p="$1"
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

is_port_target() {
    local target
    target="$(normalize_list_input "${1:-}")"
    local -a toks=()
    local t
    IFS=' ' read -ra toks <<< "$target" || true
    [ "${#toks[@]}" -eq 0 ] && return 1
    for t in "${toks[@]}"; do
        if ! is_valid_port "$t"; then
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
        china|cn|allow)
            return 1
            ;;
    esac
    if [ -n "${PROV_SHORT_TO_CODE[${name,,}]:-}" ] || [ -n "${PROV_CODE_TO_SHORT[${name,,}]:-}" ]; then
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
            log_err "EXTRA_ALLOW 仅支持 IPv4 地址或网段，不支持 IPv6: ${tok}"
            return 1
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
    local ip="$1"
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

# 检查某端口是否已在现有防火墙规则中存在（可选跳过索引 skip_idx）
port_exists_in_rules() {
    local check_port="$1"
    local skip_idx="${2:--1}"
    local i r target norm_target t
    local -a toks=()
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        [ "$i" -eq "$skip_idx" ] && continue
        r="${RULES[$i]}"
        IFS='|' read -r _ target <<< "$r"
        if is_port_target "$target"; then
            norm_target="$(normalize_list_input "$target")"
            IFS=' ' read -ra toks <<< "$norm_target" || true
            for t in ${toks[@]+"${toks[@]}"}; do
                if [ "$t" = "$check_port" ]; then
                    return 0
                fi
            done
        fi
    done
    return 1
}

# 从所有防火墙规则中移除指定端口（如 443 切换为 NPM 模式，或联动删除转发端口限制）
remove_port_from_fw_rules() {
    local rm_port="$1"
    local -a new_rules=()
    local r codes target norm_target t
    local -a toks=() kept=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if is_port_target "$target"; then
            norm_target="$(normalize_list_input "$target")"
            IFS=' ' read -ra toks <<< "$norm_target" || true
            kept=()
            for t in ${toks[@]+"${toks[@]}"}; do
                if [ "$t" != "$rm_port" ]; then
                    kept+=("$t")
                fi
            done
            if [ "${#kept[@]}" -gt 0 ]; then
                new_rules+=("${codes}|${kept[*]}")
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

# 按监听端口与协议检查端口转发规则冲突（可选跳过索引 skip_idx）
# tcp 与 tcp/both 冲突；udp 与 udp/both 冲突；both 与任意同端口规则冲突
pf_port_proto_exists() {
    local check_port="${1:-}"
    local check_proto="${2:-both}"
    local skip_idx="${3:--1}"
    check_proto="${check_proto,,}"
    local i r lport proto
    for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
        [ "$i" -eq "$skip_idx" ] && continue
        r="${PF_RULES[$i]}"
        [ -z "$r" ] && continue
        IFS='|' read -r lport _ _ proto _ <<< "$r"
        lport="$(trim_str "$lport")"
        proto="$(trim_str "$proto")"
        proto="${proto:-both}"
        proto="${proto,,}"
        if [ "$lport" != "$check_port" ]; then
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
                [ -r "$subcfg" ] && cfg_files+=("$subcfg")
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

_header_nft_table_exists() {
    local fam="$1"
    local tbl="$2"
    if [ "${_SETIP_NFT_SNAPSHOT_SET:-0}" = "1" ]; then
        [ -n "${_SETIP_NFT_TABLES_SNAPSHOT:-}" ] || return 1
        grep -qxF -- "table ${fam} ${tbl}" <<< "$_SETIP_NFT_TABLES_SNAPSHOT"
        return $?
    fi
    if declare -F _nft_table_exists >/dev/null 2>&1; then
        _nft_table_exists "$fam" "$tbl"
        return $?
    fi
    command -v nft >/dev/null 2>&1 || return 1
    local tables_out=""
    tables_out="$(nft list tables 2>/dev/null || true)"
    [ -n "$tables_out" ] || return 1
    grep -qxF -- "table ${fam} ${tbl}" <<< "$tables_out"
}

_has_fw_port_rules() {
    local r target
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r _ target <<< "$r"
        if is_port_target "$target"; then
            return 0
        fi
    done
    return 1
}

_has_pf_rules() {
    local r trimmed
    for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        trimmed="$(trim_str "$r")"
        [ -n "$trimmed" ] && return 0
    done
    return 1
}

compute_module_hash() {
    local mod="${1:-}"
    local payload="" r codes target norm_extra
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
                    [ -z "$r" ] && continue
                    IFS='|' read -r codes target <<< "$r"
                    if is_port_target "$target"; then
                        printf 'RULE=%s|%s\n' "$(trim_str "$codes")" "$(normalize_list_input "$target")"
                    fi
                done
            )"
            ;;
        pf)
            payload="$(
                printf 'v1|pf\n'
                printf 'ENABLE_PF=%s\n' "${ENABLE_PF:-}"
                for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
                    [ -z "$r" ] && continue
                    printf 'PF=%s\n' "$(trim_str "$r")"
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
                    [ -z "$r" ] && continue
                    IFS='|' read -r codes target <<< "$r"
                    if ! is_port_target "$target"; then
                        printf 'NPM=%s|%s\n' "$(trim_str "$codes")" "$(trim_str "$target")"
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

read_applied_state() {
    APPLIED_FW_HASH=""
    APPLIED_PF_HASH=""
    APPLIED_NPM_HASH=""
    APPLIED_SSH_POLICY_HASH=""
    APPLIED_AT=""
    if [ ! -f "$APPLIED_STATE_FILE" ] || [ ! -r "$APPLIED_STATE_FILE" ]; then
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
                    APPLIED_AT) APPLIED_AT="$val" ;;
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
            APPLIED_AT|applied_at)
                APPLIED_AT="$val"
                explicit_at=1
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
    if ! {
        printf 'APPLIED_FW_HASH="%s"\n' "$(escape_conf_val "$APPLIED_FW_HASH")"
        printf 'APPLIED_PF_HASH="%s"\n' "$(escape_conf_val "$APPLIED_PF_HASH")"
        printf 'APPLIED_NPM_HASH="%s"\n' "$(escape_conf_val "$APPLIED_NPM_HASH")"
        printf 'APPLIED_SSH_POLICY_HASH="%s"\n' "$(escape_conf_val "$APPLIED_SSH_POLICY_HASH")"
        printf 'APPLIED_AT="%s"\n' "$(escape_conf_val "$APPLIED_AT")"
    } > "$tmp_state"; then
        rm -f -- "$tmp_state"
        return 1
    fi
    if ! chmod 0600 "$tmp_state" || ! mv -f -- "$tmp_state" "$APPLIED_STATE_FILE"; then
        rm -f -- "$tmp_state"
        return 1
    fi
    return 0
}

# 对比当前模块配置与已生效状态，返回 0=有待应用改动，1=已同步
module_is_dirty() {
    local mod="${1:-}"
    if [ "${_SETIP_PRELOADED_STATE:-0}" != "1" ]; then
        read_applied_state
    fi
    local cur_hash=""
    case "$mod" in
        fw)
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
                return 1
            fi
            return 0
            ;;
        pf)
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
            local _r="" _trimmed_r="" _target=""
            for _r in ${RULES[@]+"${RULES[@]}"}; do
                _trimmed_r="$(trim_str "$_r")"
                if [ -z "$_trimmed_r" ] || [[ "$_trimmed_r" == \#* ]]; then
                    continue
                fi
                IFS='|' read -r _ _target <<< "$_trimmed_r"
                _target="$(trim_str "$_target")"
                if [ -n "$_target" ] && ! is_port_target "$_target"; then
                    [ -s "${out_dir}/${_target}.conf" ] || return 0
                fi
            done
            cur_hash="$(compute_module_hash npm)" || return 0
            if [ -n "$APPLIED_NPM_HASH" ] && [ "$cur_hash" = "$APPLIED_NPM_HASH" ]; then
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
    if command -v nft >/dev/null 2>&1; then
        # shellcheck disable=SC2034
        _SETIP_NFT_TABLES_SNAPSHOT="$(nft list tables 2>/dev/null || true)"
        # shellcheck disable=SC2034
        _SETIP_NFT_SNAPSHOT_SET=1
    fi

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
    printf '%s' "${dirty[*]:-}"
}

# ==================== 防火墙、端口转发、回滚、Systemd/Cron 与旧版清理 ====================

_SETIP_LOCK_DEPTH=0

# 轻量化 nftables 表存在性检查（仅用 nft list tables，避免全表序列化导出与 pipefail SIGPIPE）
_nft_table_exists() {
    local family="${1:-}"
    local table_name="${2:-}"
    if [ -z "$family" ] || [ -z "$table_name" ]; then
        return 1
    fi
    command -v nft >/dev/null 2>&1 || return 1
    local tables_out=""
    tables_out="$(nft list tables 2>/dev/null || true)"
    [ -n "$tables_out" ] || return 1
    grep -qxF -- "table ${family} ${table_name}" <<< "$tables_out"
}

# 并发操作 flock 锁（支持同进程重入计数，无 flock 时安全降级跳过）
_acquire_setip_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        return 0
    fi
    if [ "${_SETIP_LOCK_DEPTH:-0}" -gt 0 ]; then
        _SETIP_LOCK_DEPTH=$((_SETIP_LOCK_DEPTH + 1))
        return 0
    fi
    local lock_file="${LOCK_FILE:-${SETIP_DIR}/.setip.lock}"
    local lock_dir
    lock_dir="$(dirname "$lock_file")"
    mkdir -p "$lock_dir" || {
        log_err "创建并发锁目录失败: ${lock_dir}"
        return 1
    }
    if ! exec 9>"$lock_file"; then
        log_err "无法打开并发锁文件: ${lock_file}"
        return 1
    fi
    if ! flock -w 30 9; then
        exec 9>&- 2>/dev/null || true
        log_err "等待 setip 并发锁超时 (30s): ${lock_file}（可能有其他 setip 进程正在运行）"
        return 1
    fi
    _SETIP_LOCK_DEPTH=1
    return 0
}

_release_setip_lock() {
    if [ "${_SETIP_LOCK_DEPTH:-0}" -le 0 ]; then
        _SETIP_LOCK_DEPTH=0
        return 0
    fi
    _SETIP_LOCK_DEPTH=$((_SETIP_LOCK_DEPTH - 1))
    if [ "$_SETIP_LOCK_DEPTH" -eq 0 ]; then
        flock -u 9 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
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

# 日志行数安全截断（原地覆写保持 inode 不变，兼容 cron >> 追加重定向）
_truncate_log_file() {
    local log_path="${1:-}"
    local max_lines="${2:-500}"
    if [ -z "$log_path" ] || [ ! -f "$log_path" ]; then
        return 0
    fi
    local line_count=""
    line_count="$(wc -l < "$log_path" 2>/dev/null || printf '0')"
    line_count="${line_count//[[:space:]]/}"
    if [[ "$line_count" =~ ^[0-9]+$ ]] && [ "$line_count" -gt "$max_lines" ]; then
        local tmp_log
        tmp_log="$(mktemp "${log_path}.tmp.XXXXXX" 2>/dev/null)" || return 0
        if tail -n "$max_lines" "$log_path" > "$tmp_log" 2>/dev/null; then
            cat "$tmp_log" > "$log_path" 2>/dev/null || true
        fi
        rm -f -- "$tmp_log" 2>/dev/null || true
    fi
}

clear_firewall_table() {
    if _nft_table_exists inet "$NFT_TABLE"; then
        nft delete table inet "$NFT_TABLE" || {
            log_err "清空 nftables 表失败: table inet ${NFT_TABLE}"
            return 1
        }
        log_ok "已清空 nftables 表: table inet ${NFT_TABLE}"
    fi
    if [ -f "$RULES_NFT" ]; then
        rm -f -- "$RULES_NFT" || return 1
        log_info "已移除离线规则文件: ${RULES_NFT}"
    fi
}

sync_forward_sysctl() {
    local enable="${1:-0}"
    if [ "$SETIP_SKIP_SYSCTL" = "1" ]; then
        return 0
    fi

    if [ "$enable" = "1" ]; then
        mkdir -p "$SETIP_SYSCTL_DIR" || return 1
        cat > "$SYSCTL_PF_FILE" <<'EOF' || return 1
# Managed by setip - enable IPv4 forwarding for port forwarding rules
net.ipv4.ip_forward = 1
EOF
        chmod 0644 "$SYSCTL_PF_FILE" || return 1
        if command -v sysctl >/dev/null 2>&1; then
            if ! sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
                log_warn "执行 sysctl -w net.ipv4.ip_forward=1 失败，正在核验内核转发状态..."
            fi
        fi
        local ip_fwd_file="/proc/sys/net/ipv4/ip_forward"
        if [ -r "$ip_fwd_file" ]; then
            local fwd_val=""
            IFS= read -r fwd_val < "$ip_fwd_file" || true
            fwd_val="$(trim_str "$fwd_val")"
            if [ "$fwd_val" != "1" ]; then
                if [ -w "$ip_fwd_file" ]; then
                    printf '1\n' > "$ip_fwd_file" 2>/dev/null || true
                    IFS= read -r fwd_val < "$ip_fwd_file" || true
                    fwd_val="$(trim_str "$fwd_val")"
                fi
                if [ "$fwd_val" != "1" ]; then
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

_IPT_WAIT_MODE=""

# 带会话缓存探测的 iptables -w 5 锁等待包装（自动关闭 fd 9 防止锁泄漏）
_ipt() {
    if [ -z "$_IPT_WAIT_MODE" ]; then
        local ipt_help=""
        ipt_help="$(iptables --help 2>&1 9>&- || true)"
        if [[ "$ipt_help" == *"--wait"* ]] || [[ "$ipt_help" == *"-w "* ]] || [[ "$ipt_help" == *"-w["* ]]; then
            _IPT_WAIT_MODE="wait"
        elif iptables -w 5 -nL DOCKER-USER >/dev/null 2>&1 9>&- || iptables -w 5 -S FORWARD >/dev/null 2>&1 9>&- || iptables -w 5 -nL INPUT >/dev/null 2>&1 9>&-; then
            _IPT_WAIT_MODE="wait"
        else
            _IPT_WAIT_MODE="nowait"
        fi
    fi
    if [ "$_IPT_WAIT_MODE" = "wait" ]; then
        iptables -w 5 "$@" 9>&-
    else
        iptables "$@" 9>&-
    fi
}

sync_pf_forward_compat() {
    local enable="${1:-0}"
    if [ "${SETIP_SKIP_IPTABLES:-0}" = "1" ]; then
        return 0
    fi
    if ! command -v iptables >/dev/null 2>&1; then
        return 0
    fi

    local mark="${PF_CONNMARK:-0x5e710000}"
    local mask="${PF_CONNMARK_MASK:-0xffff0000}"
    local mark_spec="${mark}/${mask}"

    if [ "$enable" = "1" ]; then
        local chain=""
        local fwd_rules=""
        local du_rc=0
        _ipt -nL DOCKER-USER >/dev/null 2>&1 || du_rc=$?
        if [ "$du_rc" -eq 0 ]; then
            chain="DOCKER-USER"
        elif [ "$du_rc" -ge 2 ]; then
            log_err "检查 iptables DOCKER-USER 链失败（退出码 ${du_rc}，可能存在 xtables 锁争用或权限异常）"
            return 1
        else
            local fwd_rc=0
            fwd_rules="$(_ipt -S FORWARD 2>/dev/null)" || fwd_rc=$?
            if [ "$fwd_rc" -ne 0 ]; then
                log_err "读取 iptables FORWARD 链策略失败（退出码 ${fwd_rc}）"
                return 1
            fi
            if [ -n "$fwd_rules" ] && grep -qx -- '-P FORWARD DROP' <<< "$fwd_rules"; then
                chain="FORWARD"
            fi
        fi

        if [ -z "$chain" ]; then
            return 0
        fi

        local chk_rc=0
        _ipt -C "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || chk_rc=$?
        if [ "$chk_rc" -eq 1 ]; then
            _ipt -I "$chain" 1 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT || {
                log_err "无法向 iptables ${chain} 链添加端口转发兼容放行规则"
                return 1
            }
            log_ok "已添加 iptables ${chain} 链端口转发放行规则（兼容 Docker/FORWARD DROP）"
        elif [ "$chk_rc" -ge 2 ]; then
            log_err "校验 iptables ${chain} 链规则失败（退出码 ${chk_rc}），已中止以避免重复插入规则"
            return 1
        fi
    else
        local chain removed=0
        for chain in DOCKER-USER FORWARD; do
            if [ "$chain" = "DOCKER-USER" ] && ! _ipt -nL DOCKER-USER >/dev/null 2>&1; then
                continue
            fi
            while _ipt -C "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1; do
                _ipt -D "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT >/dev/null 2>&1 || break
                removed=$((removed + 1))
            done
        done
        if [ "$removed" -gt 0 ]; then
            log_info "已移除 iptables 端口转发兼容放行规则（共 ${removed} 条）"
        fi
    fi
}

clear_forward_table() {
    if _nft_table_exists ip "$PF_NFT_TABLE"; then
        nft delete table ip "$PF_NFT_TABLE" || {
            log_err "清空 nftables 端口转发表失败: table ip ${PF_NFT_TABLE}"
            return 1
        }
        log_ok "已清空 nftables 端口转发表: table ip ${PF_NFT_TABLE}"
    fi
    if [ -f "$PF_NFT" ]; then
        rm -f -- "$PF_NFT" || return 1
        log_info "已移除离线端口转发规则文件: ${PF_NFT}"
    fi
    if [ -f "$PF_DNS_STATE" ]; then
        rm -f -- "$PF_DNS_STATE" || return 1
    fi
    sync_pf_forward_compat 0 || true
    sync_forward_sysctl 0 || true
}

sync_systemd() {
    if [ "$SETIP_SKIP_SYSTEMD" = "1" ]; then
        return 0
    fi
    local unit_path="${SETIP_SYSTEMD_DIR}/${SYSTEMD_UNIT}"
    mkdir -p "$SETIP_SYSTEMD_DIR" || return 1
    local nft_bin=""
    nft_bin="$(command -v nft 2>/dev/null || printf '/usr/sbin/nft')"

    case "${RULES_NFT}${PF_NFT}${nft_bin}" in
        *\'*|*\"*|*\\*|*$'\n'*|*$'\r'*|*\$*)
            log_err "systemd 单元规则路径包含不安全特殊字符，拒绝生成 ${unit_path}"
            return 1
            ;;
    esac

    local esc_rules="${RULES_NFT//%/%%}"
    local esc_pf="${PF_NFT//%/%%}"
    local esc_nft="${nft_bin//%/%%}"
    local mark_spec="${PF_CONNMARK:-0x5e710000}/${PF_CONNMARK_MASK:-0xffff0000}"

    cat > "$unit_path" <<EOF || return 1
[Unit]
Description=Load setip GeoIP & Port Forwarding nftables rules (offline)
After=network-pre.target nftables.service docker.service
ConditionPathExists=|${esc_rules}
ConditionPathExists=|${esc_pf}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'rc=0; if [ -f "${esc_rules}" ]; then "${esc_nft}" -f "${esc_rules}" || rc=1; fi; if [ -f "${esc_pf}" ]; then if "${esc_nft}" -f "${esc_pf}"; then sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || printf "1\n" > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true; if command -v iptables >/dev/null 2>&1; then iw=""; iptables -w 5 -S FORWARD >/dev/null 2>&1 && iw="-w 5"; if iptables \$\$iw -nL DOCKER-USER >/dev/null 2>&1; then iptables \$\$iw -C DOCKER-USER -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || iptables \$\$iw -I DOCKER-USER 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT || rc=1; elif iptables \$\$iw -S FORWARD 2>/dev/null | grep -qx -- "-P FORWARD DROP"; then iptables \$\$iw -C FORWARD -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || iptables \$\$iw -I FORWARD 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT || rc=1; fi; fi; else rc=1; fi; fi; exit \$\$rc'

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$unit_path" || true

    if command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password daemon-reload >/dev/null 2>&1 9>&- || true
        systemctl --no-ask-password enable "$SYSTEMD_UNIT" >/dev/null 2>&1 9>&- || true
    fi
}

has_pf_domain_rules() {
    [ "$ENABLE_PF" = "yes" ] || return 1
    local r thost
    for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r _ thost _ <<< "$r"
        thost="$(trim_str "$thost")"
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
        out="$(crontab -l 2>"$err_file" 9>&-)" || rc=$?
    else
        out="$(crontab -l 2>/dev/null 9>&-)" || rc=$?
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
    err_msg="$(trim_str "$err_msg")"
    if [ "$rc" -eq 1 ] && { [ -z "$err_msg" ] || [[ "${err_msg,,}" == *"no crontab"* ]]; }; then
        return 0
    fi
    log_err "读取当前 crontab 失败（退出码 ${rc}${err_msg:+: ${err_msg}}），已中止修改以保护现有定时任务"
    return 1
}

sync_cron() {
    if [ "$SETIP_SKIP_CRON" = "1" ]; then
        return 0
    fi
    if ! command -v crontab >/dev/null 2>&1; then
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

    local current="" filtered=""
    current="$(_read_current_crontab)" || return 1
    if [ -n "$current" ]; then
        local bin_clean="${SETIP_BIN_PATH%/}"
        local escaped_bin=""
        escaped_bin="$(escape_ere "$bin_clean")"
        local bin_re="['\"]?${escaped_bin}['\"]?[[:space:]]+(update|pf-refresh)"

        filtered="$current"
        filtered="$(_grep_filter_out -vF "$CRON_TAG" "$filtered")" || return 1
        filtered="$(_grep_filter_out -vF "$PF_CRON_TAG" "$filtered")" || return 1
        if [ -n "$bin_clean" ]; then
            filtered="$(_grep_filter_out -vE "$bin_re" "$filtered")" || return 1
        fi
    fi

    local new_tab="$filtered"

    if [ "$need_geoip_cron" -eq 1 ]; then
        local geoip_line="${CRON_SCHEDULE} \"${SETIP_BIN_PATH}\" update >> \"${LOG_FILE}\" 2>&1 ${CRON_TAG}"
        if [ -n "$new_tab" ]; then
            new_tab="${new_tab}"$'\n'"${geoip_line}"
        else
            new_tab="$geoip_line"
        fi
    fi

    if [ "$need_pf_cron" -eq 1 ]; then
        local pf_line="*/5 * * * * \"${SETIP_BIN_PATH}\" pf-refresh >> \"${PF_LOG_FILE}\" 2>&1 ${PF_CRON_TAG}"
        if [ -n "$new_tab" ]; then
            new_tab="${new_tab}"$'\n'"${pf_line}"
        else
            new_tab="$pf_line"
        fi
    fi

    if [ -n "$new_tab" ]; then
        if ! printf '%s\n' "$new_tab" | crontab - 9>&-; then
            log_err "写入 crontab 失败，请检查 Cron 表达式或系统权限"
            return 1
        fi
    elif [ -n "$current" ]; then
        crontab -r >/dev/null 2>&1 9>&- || true
    fi
}

# ==================== 旧版残留检测、单次引用全扫与清理 ====================

get_npm_proxy_host_dir() {
    if [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
        printf '%s' "$SETIP_NPM_PROXY_HOST_DIR"
        return 0
    fi
    local data_dir
    data_dir="$(dirname "${NPM_OUT_DIR%/}")"
    printf '%s/nginx/proxy_host' "$data_dir"
}

# 单次全扫 NPM/Nginx 站点配置目录，每行严格输出 2 列 TSV "<basename>\t<filepath>"（basename 必满足 ^[A-Za-z0-9_.-]+\.conf$），并设置 PROXY_HOST_DIR_FOUND=1|0
collect_proxy_host_ref_map() {
    PROXY_HOST_DIR_FOUND=0

    local -a ph_files=()
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob

    local f d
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
        if [ "${NPM_RUNTIME:-auto}" = "native" ] || [[ "$out_dir" == /etc/nginx || "$out_dir" == /etc/nginx/* ]]; then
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
    local c_base item short r _target
    for c_base in china.conf cn.conf allow.conf; do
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
        IFS='|' read -r _ _target <<< "$r"
        _target="$(trim_str "$_target")"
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

    if [ "${#ph_files[@]}" -eq 0 ]; then
        return 0
    fi

    local raw_refs=""
    raw_refs="$(awk -v sq="'" '
    function emit_stmt(raw,    s, c_after, val, c1, c2, n, parts, base, dir, i) {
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
        if (base != "" && !seen[dir "\t" base "\t" FILENAME]++) {
            printf "%s\t%s\t%s\n", dir, base, FILENAME
        }
    }
    {
        line = $0
        sub(/\r$/, "", line)
        len = length(line)
        q = ""
        buf = ""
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
                    emit_stmt(buf)
                    buf = ""
                } else if (ch == "{" || ch == "}") {
                    buf = ""
                } else {
                    buf = buf ch
                }
            }
        }
    }
    ' "${ph_files[@]}" </dev/null 2>/dev/null || true)"

    [ -n "$raw_refs" ] || return 0

    local inc_prefix=""
    inc_prefix="$(strip_trailing_slash "${NPM_INCLUDE_PREFIX:-/data/geoip}")"
    # 仅以合法 *.conf 基名作关联数组下标（绝不将任意路径放入下标，彻底杜绝 bad array subscript）
    local -A emitted_for_base=()
    local inc_dir inc_base inc_file clean_dir cand
    while IFS=$'\t' read -r inc_dir inc_base inc_file || [ -n "${inc_base:-}" ]; do
        [ -n "${inc_base:-}" ] || continue
        [ -n "${inc_file:-}" ] || continue
        if [[ "$inc_base" == *[\*\?\[]* ]]; then
            clean_dir="$(strip_trailing_slash "$inc_dir")"
            if { [ -n "$inc_prefix" ] && [ "$clean_dir" = "$inc_prefix" ]; } \
                || { [ -n "$out_dir" ] && [ "$clean_dir" = "$out_dir" ]; } \
                || [ "$clean_dir" = "geoip" ] \
                || [[ "$clean_dir" == */geoip ]]; then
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
            if [[ "${emitted_for_base[$inc_base]:-}" != *$'\n'"${inc_file}"$'\n'* ]]; then
                emitted_for_base[$inc_base]="${emitted_for_base[$inc_base]:-}"$'\n'"${inc_file}"$'\n'
                printf '%s\t%s\n' "$inc_base" "$inc_file"
            fi
        fi
    done <<< "$raw_refs"
    return 0
}

find_proxy_host_refs() {
    local fname="${1:-}"
    [ -n "$fname" ] || return 1

    local ref_tmp=""
    ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-refs.XXXXXX" 2>/dev/null)" || return 1
    collect_proxy_host_ref_map > "$ref_tmp" || true

    local -a matches=()
    local ref_base ref_path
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
    parts+=("geoip-region" "geoip-all")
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
        ctab="$(crontab -l 2>/dev/null 9>&- || true)"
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
    local tbl
    for tbl in geoip_region geoip_all; do
        if _nft_table_exists inet "$tbl"; then
            nft delete table inet "$tbl" || {
                log_err "删除旧 nftables 表失败: table inet ${tbl}"
                return 1
            }
            log_ok "已删除旧 nftables 表: table inet ${tbl}"
            cleaned=$((cleaned + 1))
        fi
    done

    local svc svc_path
    for svc in geoip-region.service geoip-all.service; do
        svc_path="${SETIP_SYSTEMD_DIR}/${svc}"
        if [ -f "$svc_path" ]; then
            if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
                systemctl --no-ask-password disable --now "$svc" >/dev/null 2>&1 9>&- || true
            fi
            rm -f -- "$svc_path"
            log_ok "已移除旧 systemd 服务: ${svc}"
            cleaned=$((cleaned + 1))
        fi
    done
    if [ "$cleaned" -gt 0 ] && [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password daemon-reload >/dev/null 2>&1 9>&- || true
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
                if [ -n "${filtered//[[:space:]]/}" ]; then
                    if ! printf '%s\n' "$filtered" | crontab - 9>&-; then
                        log_err "更新 crontab 失败"
                        return 1
                    fi
                else
                    crontab -r >/dev/null 2>&1 9>&- || true
                fi
                log_ok "已清理旧版 crontab 定时任务"
                cleaned=$((cleaned + 1))
            fi
        fi
    fi

    if [ -d "$NPM_OUT_DIR" ]; then
        local -a legacy_confs=()
        local ng_was_set=0 f base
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
            local -A ref_paths_nl=()
            local ref_tmp=""
            if ! ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-legacy-refs.XXXXXX")"; then
                log_err "创建站点引用扫描临时文件失败"
                return 1
            fi
            # 在当前 shell 中执行单次扫描，确保 PROXY_HOST_DIR_FOUND 状态完整回传
            collect_proxy_host_ref_map > "$ref_tmp" || true
            local ref_base ref_path
            while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
                [[ "${ref_base:-}" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
                [ -n "${ref_path:-}" ] || continue
                if [[ "${ref_paths_nl[$ref_base]:-}" != *$'\n'"${ref_path}"$'\n'* ]]; then
                    ref_paths_nl[$ref_base]="${ref_paths_nl[$ref_base]:-}"$'\n'"${ref_path}"$'\n'
                    if [ -n "${ref_map[$ref_base]:-}" ]; then
                        ref_map[$ref_base]="${ref_map[$ref_base]}, ${ref_path}"
                    else
                        ref_map[$ref_base]="$ref_path"
                    fi
                fi
            done < "$ref_tmp"
            rm -f -- "$ref_tmp"

            if [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
                local -a kept_names=()
                for f in "${legacy_confs[@]}"; do
                    kept_names+=("$(basename "$f")")
                done
                log_warn "未检测到 NPM/Nginx 站点配置目录，为防误删已保守跳过删除旧版 NPM 规则文件: ${kept_names[*]}（请确认宿主机挂载完整 /data 目录或显式设置 SETIP_NPM_PROXY_HOST_DIR 后再清理）"
            else
                local refs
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
    _acquire_setip_lock || return 1
    local rc=0
    _cleanup_legacy_locked || rc=$?
    _release_setip_lock
    return "$rc"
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
    local now_ts="" oldest_ts="" mt="" rf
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

# 轻量化校验 IP 名单文件至少包含 5 条合法单播 IPv4/CIDR（兼容 UTF-8 BOM 与行内 # 注释，满 5 条立即短路退出，防 HTTP 200 错误页污染缓存）
_is_valid_ip_list_file() {
    local f="${1:-}"
    [ -s "$f" ] || return 1
    awk -v bom=$'\xef\xbb\xbf' '
    BEGIN { valid = 0; found = 0 }
    NR == 1 {
        if (index($0, bom) == 1) {
            $0 = substr($0, length(bom) + 1)
        }
    }
    {
        line = $0
        sub(/\r$/, "", line)
        sub(/#.*/, "", line)
        sub(/^[ \t]+/, "", line)
        sub(/[ \t]+$/, "", line)
        if (line == "") next
        n = split(line, slash_parts, "/")
        if (n > 2) next
        ip = slash_parts[1]
        if (n == 2) {
            pfx = slash_parts[2]
            if (pfx !~ /^[0-9]+$/) next
            if (pfx + 0 < 1 || pfx + 0 > 32) next
        }
        if (split(ip, octs, ".") != 4) next
        ok = 1
        for (i = 1; i <= 4; i++) {
            if (octs[i] !~ /^[0-9]+$/ || octs[i] + 0 < 0 || octs[i] + 0 > 255) {
                ok = 0
                break
            }
        }
        if (ok && octs[1] + 0 >= 1 && octs[1] + 0 < 224) {
            valid++
            if (valid >= 5) {
                found = 1
                exit 0
            }
        }
    }
    END { exit(found ? 0 : 1) }
    ' "$f" 2>/dev/null
}

# 缓存优先同步 IP 名单：sync_ip_lists <src_dir> [prefer_cache|force_refresh]
sync_ip_lists() {
    local src_dir="$1"
    local mode="${2:-prefer_cache}"
    local eff_base_url="${RUNTIME_BASE_URL:-$BASE_URL}"
    eff_base_url="${eff_base_url%/}"

    local -A need_codes=()
    local item code

    if [ "$ENABLE_NPM" = "yes" ] && [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ code _ _ <<< "$item"
            need_codes[$code]=1
        done
    fi

    local r codes_str target norm_codes tok resolved mapped
    local -a carr=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r codes_str target <<< "$r"
        if is_port_target "$target"; then
            [ "$ENABLE_FW" = "yes" ] || continue
        else
            [ "$ENABLE_NPM" = "yes" ] || continue
        fi
        norm_codes="$(normalize_list_input "$codes_str")"
        IFS=' ' read -ra carr <<< "$norm_codes" || true
        for tok in ${carr[@]+"${carr[@]}"}; do
            tok="$(trim_str "$tok")"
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
    local c
    if [ "${#need_codes[@]}" -gt 0 ]; then
        local -a sorted_codes=()
        mapfile -t sorted_codes < <(printf '%s\n' "${!need_codes[@]}" | LC_ALL=C sort)
        for c in "${sorted_codes[@]}"; do
            [ -n "$c" ] && req_files+=("${c}.txt")
        done
    fi

    local -a missing_in_cache=()
    local rf
    for rf in "${req_files[@]}"; do
        if ! _is_valid_ip_list_file "${CACHE_DIR}/${rf}"; then
            missing_in_cache+=("$rf")
        fi
    done

    # 缓存优先模式：全部所需文件均合法命中本地缓存时，零网络等待直接复用
    if [ "$mode" != "force_refresh" ] && [ "${#missing_in_cache[@]}" -eq 0 ]; then
        for rf in "${req_files[@]}"; do
            cp -a "${CACHE_DIR}/${rf}" "${src_dir}/${rf}" || {
                log_err "从本地缓存复制 IP 名单失败: ${rf}"
                return 1
            }
        done
        _warn_if_cache_stale "${req_files[@]}"
        log_info "已复用本地 IP 缓存（${#req_files[@]} 个名单文件，零网络等待）"
        return 0
    fi

    local -a download_files=()
    if [ "$mode" != "force_refresh" ] && [ "${#missing_in_cache[@]}" -gt 0 ]; then
        download_files=("${missing_in_cache[@]}")
        log_info "本地缓存缺少 ${#download_files[@]} 个必需 IP 名单，正在按需补拉（数据源: ${eff_base_url}）..."
    else
        download_files=("${req_files[@]}")
        log_info "正在联网下载 IP 名单（共 ${#download_files[@]} 个，数据源: ${eff_base_url}）..."
    fi

    local dl_dir="${src_dir}/.dl_staging"
    rm -rf -- "$dl_dir" 2>/dev/null || true
    mkdir -p "$dl_dir" || return 1

    local dl_ok=1 url
    local -a seq_curl_args=(-fsSL --retry 2 --connect-timeout 10 --max-time 60)
    if [ -n "$PROXY" ]; then
        seq_curl_args+=(-x "$PROXY")
    fi

    if [ "${#download_files[@]}" -gt 1 ] && _curl_supports_parallel; then
        local -a par_curl_args=(-fsSL -Z --parallel-max 8 --retry 2 --connect-timeout 10 --max-time 180)
        if [ -n "$PROXY" ]; then
            par_curl_args+=(-x "$PROXY")
        fi
        local -a dl_args=()
        for rf in "${download_files[@]}"; do
            url="$(_ip_list_url_for_file "$eff_base_url" "$rf")"
            dl_args+=("$url" -o "${dl_dir}/${rf}")
        done
        local par_ok=1
        if ! curl "${par_curl_args[@]}" "${dl_args[@]}" 9>&-; then
            par_ok=0
        fi

        local -a retry_files=()
        for rf in "${download_files[@]}"; do
            if ! _is_valid_ip_list_file "${dl_dir}/${rf}"; then
                retry_files+=("$rf")
            fi
        done

        if [ "$par_ok" -eq 0 ] || [ "${#retry_files[@]}" -gt 0 ]; then
            if [ "${#retry_files[@]}" -eq 0 ]; then
                retry_files=("${download_files[@]}")
            fi
            log_warn "并发下载存在 ${#retry_files[@]} 个未完成或校验未过的名单文件，正在降级串行补拉重试..."
            for rf in "${retry_files[@]}"; do
                rm -f -- "${dl_dir}/${rf}" 2>/dev/null || true
                url="$(_ip_list_url_for_file "$eff_base_url" "$rf")"
                if ! curl "${seq_curl_args[@]}" "$url" -o "${dl_dir}/${rf}" 9>&- || ! _is_valid_ip_list_file "${dl_dir}/${rf}"; then
                    dl_ok=0
                    break
                fi
            done
        fi
    else
        for rf in "${download_files[@]}"; do
            url="$(_ip_list_url_for_file "$eff_base_url" "$rf")"
            if ! curl "${seq_curl_args[@]}" "$url" -o "${dl_dir}/${rf}" 9>&- || ! _is_valid_ip_list_file "${dl_dir}/${rf}"; then
                dl_ok=0
                break
            fi
        done
    fi

    if [ "$dl_ok" -eq 1 ]; then
        for rf in "${download_files[@]}"; do
            if ! _is_valid_ip_list_file "${dl_dir}/${rf}"; then
                log_warn "下载的 IP 名单文件为空、损坏或有效网段不足 5 条: ${rf}"
                dl_ok=0
                break
            fi
        done
    fi

    if [ "$dl_ok" -eq 1 ]; then
        mkdir -p "$CACHE_DIR" || {
            rm -rf -- "$dl_dir"
            return 1
        }
        local tmp_cache=""
        for rf in "${download_files[@]}"; do
            tmp_cache="$(mktemp "${CACHE_DIR}/.${rf}.tmp.XXXXXX")" || {
                rm -rf -- "$dl_dir"
                return 1
            }
            if ! cp -a "${dl_dir}/${rf}" "$tmp_cache" || ! mv -f -- "$tmp_cache" "${CACHE_DIR}/${rf}"; then
                rm -f -- "$tmp_cache"
                rm -rf -- "$dl_dir"
                log_err "原子更新 IP 缓存文件失败: ${rf}"
                return 1
            fi
        done
        rm -rf -- "$dl_dir"

        for rf in "${req_files[@]}"; do
            if ! _is_valid_ip_list_file "${CACHE_DIR}/${rf}"; then
                log_err "本地缓存缺少合法名单文件: ${rf}"
                return 1
            fi
            cp -a "${CACHE_DIR}/${rf}" "${src_dir}/${rf}" || {
                log_err "从本地缓存复制 IP 名单失败: ${rf}"
                return 1
            }
        done
        if [ "$mode" != "force_refresh" ]; then
            _warn_if_cache_stale "${req_files[@]}"
        fi
        log_ok "IP 名单下载成功并已原子更新缓存"
        return 0
    fi

    rm -rf -- "$dl_dir"
    rm -f -- "${src_dir}"/*.txt
    log_warn "IP 名单下载不完整或校验未过，已保护现有缓存并尝试回退复用本地缓存: ${CACHE_DIR}"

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
    _warn_if_cache_stale "${req_files[@]}"
    log_warn "已完整回退使用本地缓存中的 ${#req_files[@]} 个 IP 名单文件"
    return 0
}

# 兼容包装：默认强制联网刷新
download_ip_lists() {
    sync_ip_lists "$1" "force_refresh"
}

# 唯一嵌入式 Python 引擎入口（@@EMBED_ENGINE_PY@@ 仅允许出现一次）
run_engine_mode() {
    local mode="${1:-generate}"
    SETIP_ENGINE_MODE="$mode" python3 - <<'PY'
import bisect
import hashlib
import ipaddress
import json
import os
import re
import socket
import sys
import threading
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

LOCAL_V4_NETS = [
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("100.64.0.0/10"),
    ipaddress.ip_network("169.254.0.0/16"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
]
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
)

_FILE_NETS_CACHE = {}
_FILE_INTERVALS_CACHE = {}
_FILE_WARNED_KEYS = set()
_COLLAPSED_CACHE = {}


def _build_v4_intervals(nets):
    if not nets:
        return (), ()
    spans = sorted(
        (int(n.network_address), int(n.broadcast_address))
        for n in nets
        if n.version == 4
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


def _ip_in_intervals(addr, starts, ends) -> bool:
    if addr.version != 4 or not starts:
        return False
    ip_int = int(addr)
    idx = bisect.bisect_right(starts, ip_int) - 1
    return idx >= 0 and ip_int <= ends[idx]


def _ip_in_v4_nets(addr, nets) -> bool:
    if addr.version != 4 or not nets:
        return False
    starts, ends = _build_v4_intervals(nets)
    return _ip_in_intervals(addr, starts, ends)


LOCAL_V4_INTERVALS = _build_v4_intervals(LOCAL_V4_NETS)


def _is_prohibited_acl_v4_net(net) -> str:
    if net.prefixlen == 0:
        return "禁止使用 /0 全网放行网段"
    start_int = int(net.network_address)
    end_int = int(net.broadcast_address)
    if start_int < V4_MIN_VALID_NET_INT:
        return "不允许使用未指定/本网络保留段 0.0.0.0/8"
    if end_int >= V4_MULTICAST_START_INT:
        return "不允许使用多播/广播/保留地址段 (224.0.0.0/4, 240.0.0.0/4)"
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
    with open(p, encoding="utf-8-sig") as f:
        for lineno, line in enumerate(f, start=1):
            v = line.split("#", 1)[0].strip()
            if not v:
                continue
            try:
                n = ipaddress.ip_network(v, strict=False)
            except ValueError:
                warnings.append(
                    f"[WARN] 名单文件 {p.name} 第 {lineno} 行存在无效网段，已跳过: {v}"
                )
                continue
            if n.version == 4:
                bad_reason = _is_prohibited_acl_v4_net(n)
                if bad_reason:
                    warnings.append(
                        f"[WARN] 名单文件 {p.name} 第 {lineno} 行存在异常网段（{bad_reason}），已跳过: {v}"
                    )
                    continue
                region_nets.append(n)

    nets_tuple = tuple(region_nets)
    warnings_tuple = tuple(warnings)
    intervals = _build_v4_intervals(nets_tuple)
    _FILE_NETS_CACHE[cache_key] = (nets_tuple, warnings_tuple)
    _FILE_INTERVALS_CACHE[cache_key] = intervals
    if warn_invalid and warnings_tuple:
        _FILE_WARNED_KEYS.add(cache_key)
        for w in warnings_tuple:
            print(w, file=sys.stderr)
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
        bad_reason = _is_prohibited_acl_v4_net(net)
        if bad_reason:
            raise SystemExit(f"EXTRA_ALLOW {bad_reason}: {tok}")
        extra_v4.append(net)
    return list(ipaddress.collapse_addresses(extra_v4))


def parse_rules_entries(rules_str: str):
    parsed_fw_entries = []
    parsed_npm_entries = []
    used_ports = {}
    used_npm_groups = {}

    for idx, line in enumerate(rules_str.splitlines(), start=1):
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
            parsed_fw_entries.append((idx, norm_ports, shorts))
        else:
            if any(PORT_RANGE_RE.fullmatch(t) for t in tokens):
                raise SystemExit(
                    f"不支持端口范围写法 '{target}'（多个防火墙端口请用空格或逗号逐个列出）"
                )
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
                    f"NPM 组名 '{target}' 为内置保留名称（china/cn/allow/省简码/6位代码），禁止覆盖！"
                )
            if target_key in used_npm_groups:
                raise SystemExit(
                    f"NPM 组名冲突：'{target}' 被重复配置（不区分大小写）！"
                )
            used_npm_groups[target_key] = line
            parsed_npm_entries.append((target, shorts))

    return parsed_fw_entries, parsed_npm_entries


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
    local_v4_expr = ", ".join(str(n) for n in LOCAL_V4_NETS)
    local_v6_expr = ", ".join(str(n) for n in LOCAL_V6_NETS)
    emitted_sets = set()
    with open(out_nft, "w", encoding="utf-8", newline="\n") as f:
        f.write(f"table inet {nft_table} {{\n")
        for set_name, nets, _, _ in fw_rules:
            if not nets or set_name in emitted_sets:
                continue
            emitted_sets.add(set_name)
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
            f.write(f"        ip saddr {{ {local_v4_expr} }} accept\n")
            f.write(f"        ip6 saddr {{ {local_v6_expr} }} accept\n")
        if extra_v4:
            f.write("        ip saddr @extra counter accept\n")
        for proto in ("tcp", "udp"):
            for set_name, nets, ports, _ in fw_rules:
                if not nets:
                    continue
                f.write(
                    f"        {proto} dport {port_expr(ports)} ip saddr != @{set_name} counter drop\n"
                )
            if ipv6_drop and all_ports:
                f.write(
                    f"        meta nfproto ipv6 {proto} dport {port_expr(all_ports)} counter drop\n"
                )
        f.write("    }\n")
        f.write("}\n")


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


def _get_pf_dns_timeout() -> float:
    raw = os.environ.get("PF_DNS_TIMEOUT", "5").strip()
    try:
        val = float(raw) if raw else 5.0
        return val if val > 0 else 5.0
    except ValueError:
        return 5.0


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
    validate_connmark_pair(pf_connmark, pf_connmark_mask)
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
                    f"counter dnat to {r['resolved_ip']}:{r['tport']}\n"
                )
        f.write("    }\n")
        f.write("    chain postrouting {\n")
        f.write("        type nat hook postrouting priority 110; policy accept;\n")
        for resolved_ip, p, tport in unique_targets:
            f.write(
                f"        ct mark & {pf_connmark_mask} == {pf_connmark} "
                f"ip daddr {resolved_ip} {p} dport {tport} counter masquerade\n"
            )
        f.write("    }\n")
        f.write("}\n")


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
                cip = ipaddress.ip_address(_strip_ipv6_zone(ssh_client_ip))
            except ValueError:
                cip = None
            if cip is not None:
                if cip.version == 6 and cip.ipv4_mapped is not None:
                    cip = cip.ipv4_mapped
                    ssh_client_ip = str(cip)
                if cip.version == 6:
                    if ipv6_drop and not (local_allow and is_local_ip(cip)):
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
) -> str:
    if not fw_enabled or not fw_rules or not detected_ports:
        return ""

    covered_rules = []
    for _, nets, ports, _ in fw_rules:
        ssh_ports_in_rule = sorted(
            (p for p in set(ports) if p in detected_ports),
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
    payload = {
        "nft_table": nft_table,
        "fw_enabled": bool(fw_enabled),
        "local_allow": bool(local_allow),
        "local_v4": [str(n) for n in LOCAL_V4_NETS] if local_allow else [],
        "local_v6": [str(n) for n in LOCAL_V6_NETS] if local_allow else [],
        "ipv6_drop": bool(ipv6_drop),
        "extra_v4": sorted(str(n) for n in extra_v4),
        "rules": covered_rules,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def write_meta_tsv(out_meta_tsv: Path, meta: dict):
    out_meta_tsv.parent.mkdir(parents=True, exist_ok=True)
    cols = []
    for key in META_TSV_FIELDS:
        val = meta.get(key, "")
        text = "" if val is None else str(val)
        text = CTRL_CHARS_RE.sub(" ", text)
        cols.append(text)
    with open(out_meta_tsv, "w", encoding="utf-8", newline="\n") as f:
        f.write("\t".join(cols) + "\n")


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
        except OSError as exc:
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

    scanned_prov_codes = set()
    for code, name, short in PROVINCES:
        p = src / f"{code}.txt"
        if not p.is_file():
            continue
        try:
            hit = ip_in_file_nets(addr, p, warn_invalid=False)
        except OSError:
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
        except OSError:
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
        except OSError:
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

    extra_v4 = parse_extra_allow(os.environ.get("EXTRA_ALLOW", ""))
    parsed_fw_entries, parsed_npm_entries = parse_rules_entries(
        os.environ.get("RULES_STR", "")
    )
    detected_ssh_ports = get_detected_ssh_ports()

    in_local = is_local_ip(addr)
    in_special = is_special_ip(addr)
    in_extra = (addr.version == 4) and _ip_in_v4_nets(addr, extra_v4)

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
        for code, name, short in PROVINCES:
            p = src / f"{code}.txt"
            if not p.is_file():
                short_status_map[short] = (False, True)
                continue
            try:
                hit = ip_in_file_nets(addr, p, warn_invalid=False)
            except OSError as exc:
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
            except OSError as exc:
                raise SystemExit(f"读取本地 IP 缓存文件失败 ({p_china}): {exc}")
            has_china = True
            short_status_map["china"] = (in_china, False)
        else:
            short_status_map["china"] = (False, True)

        p_cn = src / "cn.txt"
        if p_cn.is_file():
            try:
                in_cn = ip_in_file_nets(addr, p_cn, warn_invalid=False)
            except OSError as exc:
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

    port_to_rule = {}
    for _, norm_ports, shorts in parsed_fw_entries:
        for p in norm_ports:
            port_to_rule[p] = shorts

    def eval_fw_port(port: str):
        if not fw_enabled:
            return "ALLOW", "防火墙已关闭 (ENABLE_FW=no)"
        shorts = port_to_rule.get(port)
        if shorts is None:
            return "ALLOW", "端口未配置防火墙地区限制（默认放行）"
        if local_allow and in_local:
            return "ALLOW", "命中内网放行规则 (LOCAL_ALLOW=yes)"
        if addr.version == 6:
            if ipv6_drop:
                return "DROP", "IPv6 拦截策略生效 (IPV6_MODE=drop)"
            return "ALLOW", "IPv6 未拦截 (IPV6_MODE=ignore)"
        if in_extra:
            return "ALLOW", "命中额外白名单 (EXTRA_ALLOW)"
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
        if addr.version == 6:
            return "DROP", "NPM GeoIP 规则仅放行 IPv4，匹配 deny all"
        if in_extra:
            return "ALLOW", "命中额外白名单 (EXTRA_ALLOW)"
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
        return "DROP", f"未命中 {region_desc}，匹配 deny all"

    ip_display = f"{addr} (由 {mapped_from} 解包)" if mapped_from else str(addr)
    print(f"测试 IP    : {ip_display}")
    print(f"归属地区   : {geo_label}")
    print(
        f"内网/本地  : {'是' if in_local else '否'} (LOCAL_ALLOW={'yes' if local_allow else 'no'})"
    )
    print(f"额外白名单 : {'命中' if in_extra else '未命中'}")

    print("\n[防火墙端口判定]")
    if test_port:
        verdict, reason = eval_fw_port(test_port)
        ssh_tag = " [SSH]" if test_port in detected_ssh_ports else ""
        print(f"  端口 {test_port}{ssh_tag}: {verdict} — {reason}")
    else:
        if not fw_enabled:
            print("  防火墙已关闭 (ENABLE_FW=no)，所有端口默认 ALLOW")
        elif not parsed_fw_entries:
            print("  未配置防火墙端口规则，所有端口默认 ALLOW")
        else:
            for _, norm_ports, _ in parsed_fw_entries:
                for p in norm_ports:
                    verdict, reason = eval_fw_port(p)
                    ssh_tag = " [SSH]" if p in detected_ssh_ports else ""
                    print(f"  端口 {p}{ssh_tag}: {verdict} — {reason}")
            print("  其余未配置端口: ALLOW — 默认放行 (policy accept)")

    print("\n[NPM 地区规则判定]")
    if not npm_enabled:
        if parsed_npm_entries:
            print(
                f"  NPM 规则未启用 (ENABLE_NPM=no，已配置 {len(parsed_npm_entries)} 个自定义组)"
            )
        else:
            print("  NPM 规则未启用 (ENABLE_NPM=no)")
    else:
        for builtin_name, builtin_shorts in (("china", ["china"]), ("cn", ["cn"])):
            verdict, reason = eval_npm_group(builtin_shorts)
            print(f"  {builtin_name}.conf: {verdict} — {reason}")
        for conf_name, shorts in parsed_npm_entries:
            verdict, reason = eval_npm_group(shorts)
            print(f"  {conf_name}.conf: {verdict} — {reason}")
        if npm_all_provinces:
            missing_prov_count = total_provs - cached_prov_count
            if addr.version == 6:
                print("  单省规则 (34省): 全部 DROP — NPM GeoIP 规则仅放行 IPv4")
            elif in_extra:
                print(
                    "  单省规则 (34省): 全部 ALLOW — 命中额外白名单 (EXTRA_ALLOW)"
                )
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

    timeout_raw = os.environ.get("PROBE_TIMEOUT", "3").strip()
    try:
        timeout = float(timeout_raw) if timeout_raw else 3.0
        if timeout <= 0:
            timeout = 3.0
    except ValueError:
        timeout = 3.0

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
    except OSError as exc:
        _probe_err(f"域名 {host} DNS 解析失败: {exc}")

    if not raw_ips:
        _probe_err(f"域名 {host} 未返回任何 IPv4 A 记录")

    valid_ips, rejected = _filter_valid_pf_ipv4s(raw_ips, f"域名 {host}")
    if not valid_ips:
        detail = "; ".join(rejected) if rejected else "未返回有效单播 IPv4 A 记录"
        _probe_err(detail)

    print(f"OK|{valid_ips[0]}|{len(valid_ips)}", flush=True)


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
        gen_npm_str = os.environ.get("GEN_NPM", "").strip()
        gen_npm = Path(gen_npm_str) if gen_npm_str else Path(".")

        extra_v4 = parse_extra_allow(os.environ.get("EXTRA_ALLOW", ""))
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
                    prov_file = src / f"{code}.txt"
                    if not prov_file.exists():
                        raise SystemExit(
                            f"NPM_ALL_PROVINCES=yes 模式下缺少省份名单文件：{prov_file}（{name}/{short}），中止生成以防止误删已有规则"
                        )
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
            )
    elif validate_rules_syntax:
        parse_extra_allow(os.environ.get("EXTRA_ALLOW", ""))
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

    if out_pf_dns_state_str:
        out_pf_dns_path = Path(out_pf_dns_state_str)
        out_pf_dns_path.parent.mkdir(parents=True, exist_ok=True)
        with open(out_pf_dns_path, "w", encoding="utf-8", newline="\n") as f:
            json.dump(pf_dns_map, f, ensure_ascii=False, indent=2, sort_keys=True)
            f.write("\n")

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
    }
    if out_meta_str:
        out_meta_path = Path(out_meta_str)
        out_meta_path.parent.mkdir(parents=True, exist_ok=True)
        with open(out_meta_path, "w", encoding="utf-8", newline="\n") as f:
            json.dump(meta, f, ensure_ascii=False)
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
    else:
        raise SystemExit(f"未知的 SETIP_ENGINE_MODE: {mode}")


if __name__ == "__main__":
    main()
PY
}

probe_pf_host_dns() {
    local host="${1:-}"
    local timeout="${2:-3}"
    host="$(trim_str "$host")"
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
    ip="$(trim_str "$ip")"
    [ -n "$ip" ] || return 0
    [ -d "${CACHE_DIR:-}" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    TEST_IP="$ip" \
    SRC_DIR="$CACHE_DIR" \
    run_engine_mode "lookup_ip_province" 2>/dev/null || true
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
    run_engine_mode "generate"
}

# 单次纯 Bash 读取 12 列 meta.tsv（使用非空白分隔符 \x1f 避免连续空 Tab 列折叠错位）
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

read_meta_field() {
    local meta_file="$1"
    local field="$2"
    META_FILE="$meta_file" META_FIELD="$field" python3 - <<'PY'
import json, os
with open(os.environ["META_FILE"], encoding="utf-8") as f:
    data = json.load(f)
val = data.get(os.environ["META_FIELD"], "")
if isinstance(val, list):
    print(" ".join(str(x) for x in val))
else:
    print(val)
PY
}

# ==================== FW 快照、未确认回滚标记与双层精准 SSH 回滚 ====================

_write_fw_unconfirmed() {
    local fw_hash="${1:-}"
    local target="${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}"
    mkdir -p "$(dirname "$target")" 2>/dev/null || return 1
    local tmp_f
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
    [ -f "$unconfirmed_file" ] || return 1
    local unconfirmed_hash="" cur_fw_hash=""
    IFS= read -r unconfirmed_hash < "$unconfirmed_file" || true
    unconfirmed_hash="$(trim_str "$unconfirmed_hash")"
    [ -n "$unconfirmed_hash" ] || return 1
    cur_fw_hash="$(compute_module_hash fw 2>/dev/null || true)"
    [ -n "$cur_fw_hash" ] && [ "$unconfirmed_hash" = "$cur_fw_hash" ]
}

# 识别防火墙端口类目标（含合法端口及手改畸形纯数字/端口段如 99999、022、8000-8010，防止误归类为 NPM 组）
_is_fw_port_like_target() {
    local t="${1:-}"
    if is_port_target "$t"; then
        return 0
    fi
    [[ "$t" =~ ^[[:space:]]*[0-9]+([[:space:],，、;；-]+[0-9]+)*[[:space:]]*$ ]]
}

# 仅快照防火墙相关字段及 RULES 中的合法端口规则（不触及 NPM 组与 PF_RULES）
save_fw_last_good() {
    local target="${FW_LAST_GOOD_FILE:-${SETIP_DIR}/.fw_last_good.json}"
    mkdir -p "$(dirname "$target")" || return 1

    local -a fw_only_rules=()
    local r _target
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r _ _target <<< "$r"
        if is_port_target "$_target"; then
            fw_only_rules+=("$r")
        fi
    done

    local fw_rules_str=""
    if [ "${#fw_only_rules[@]}" -gt 0 ]; then
        fw_rules_str="$(printf '%s\n' "${fw_only_rules[@]}")"
    fi

    local tmp_json=""
    tmp_json="$(mktemp "${target}.tmp.XXXXXX")" || return 1
    if ! OUT_FILE="$tmp_json" \
        SNAP_ENABLE_FW="$ENABLE_FW" \
        SNAP_LOCAL_ALLOW="$LOCAL_ALLOW" \
        SNAP_IPV6_MODE="$IPV6_MODE" \
        SNAP_EXTRA_ALLOW="$EXTRA_ALLOW" \
        SNAP_FW_RULES="$fw_rules_str" \
        python3 - <<'PY'
import json, os
rules = [line for line in os.environ.get("SNAP_FW_RULES", "").splitlines() if line]
data = {
    "ENABLE_FW": os.environ.get("SNAP_ENABLE_FW", "yes"),
    "LOCAL_ALLOW": os.environ.get("SNAP_LOCAL_ALLOW", "yes"),
    "IPV6_MODE": os.environ.get("SNAP_IPV6_MODE", "drop"),
    "EXTRA_ALLOW": os.environ.get("SNAP_EXTRA_ALLOW", ""),
    "FW_RULES": rules,
}
with open(os.environ["OUT_FILE"], "w", encoding="utf-8", newline="\n") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
    then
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
    local r _target
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r _ _target <<< "$r"
        if ! _is_fw_port_like_target "$_target"; then
            kept_npm_rules+=("$r")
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

    local snap_out=""
    if ! snap_out="$(SNAP_FILE="$target" python3 - <<'PY'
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

    if ! nft -c -f "$final_nft"; then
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
    local rb_lock="${rb_dir}/lock"
    local wd_pid_file="${rb_dir}/wd.pid"
    local wd_script="${rb_dir}/watchdog.sh"
    local has_prev=0
    if [ "$table_existed_before" -eq 1 ] && [ -f "$RULES_NFT" ]; then
        if ! cp -a "$RULES_NFT" "$prev_backup"; then
            log_err "备份当前防火墙规则失败"
            rm -rf -- "$rb_dir"
            return 1
        fi
        has_prev=1
    fi

    # 先仅将新规则加载至内核内存，严禁在确认 ok 前提前覆盖开机持久化文件 $RULES_NFT（防止硬重启永久锁死 SSH）
    if ! nft -f "$final_nft"; then
        log_err "加载 nftables 规则失败，正在恢复之前的规则..."
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            nft -f "$prev_backup" >/dev/null 2>&1 || true
        elif _nft_table_exists inet "$NFT_TABLE"; then
            nft delete table inet "$NFT_TABLE" >/dev/null 2>&1 || true
        fi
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
        if ! install -m 0644 "$final_nft" "$RULES_NFT"; then
            log_err "写入离线防火墙规则文件失败: ${RULES_NFT}"
            if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
                nft -f "$prev_backup" >/dev/null 2>&1 || true
            else
                clear_firewall_table >/dev/null 2>&1 || true
            fi
            rm -rf -- "$rb_dir"
            return 1
        fi
        rm -f -- "$unconfirmed_file" 2>/dev/null || true
        rm -rf -- "$rb_dir"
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

    local rb_timeout="${SSH_ROLLBACK_TIMEOUT:-60}"
    if ! [[ "$rb_timeout" =~ ^[0-9]+$ ]] || [ "$rb_timeout" -lt 1 ]; then
        rb_timeout=60
    fi
    local bg_wait=$((rb_timeout + 3))
    if [ "$rb_timeout" -le 3 ]; then
        bg_wait=$((rb_timeout + 1))
    fi

    cat > "$wd_script" <<'EOF' || { rm -rf -- "$rb_dir"; return 1; }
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

( trap - HUP INT TERM; exec sleep "$bg_wait" ) </dev/null >/dev/null 2>&1 3>&- &
spid=$!
printf '%s\n' "$$" > "${wd_pid_file}.tmp" 2>/dev/null && mv -f -- "${wd_pid_file}.tmp" "$wd_pid_file" 2>/dev/null || true
printf '%s\n' "$$" >&3 2>/dev/null || true
exec 3>&-
wait "$spid" || true

if mkdir "$rb_lock" 2>/dev/null; then
    if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
        install -m 0644 "$prev_backup" "$rules_nft" >/dev/null 2>&1 || true
        nft -f "$rules_nft" >/dev/null 2>&1 || true
    else
        if command -v nft >/dev/null 2>&1; then
            tbls="$(nft list tables 2>/dev/null || true)"
            if [ -n "$tbls" ] && printf '%s\n' "$tbls" | grep -qxF -- "table inet ${nft_table}"; then
                nft delete table inet "$nft_table" >/dev/null 2>&1 || true
            fi
        fi
        rm -f -- "$rules_nft" >/dev/null 2>&1 || true
    fi
    if [ -n "$unconfirmed_file" ]; then
        tmp_u="${unconfirmed_file}.tmp.$$"
        if printf '%s\n' "$cur_fw_hash" > "$tmp_u" 2>/dev/null; then
            chmod 0600 "$tmp_u" 2>/dev/null || true
            mv -f -- "$tmp_u" "$unconfirmed_file" 2>/dev/null || rm -f -- "$tmp_u" 2>/dev/null || true
        fi
    fi
    rm -rf -- "$rb_dir" >/dev/null 2>&1 || true
fi
EOF
    chmod 0700 "$wd_script" 2>/dev/null || true

    # 使用 setsid 脱离当前会话（防 KillUserProcesses=yes），并通过 fd 3 管道同步握手获取真实看门狗 PID
    local wd_pid=""
    IFS= read -r -t 2 wd_pid < <(
        if command -v setsid >/dev/null 2>&1; then
            setsid bash "$wd_script" \
                "$bg_wait" "$rb_lock" "$has_prev" "$prev_backup" "$RULES_NFT" \
                "$NFT_TABLE" "$rb_dir" "$unconfirmed_file" "$cur_fw_hash" "$wd_pid_file" \
                </dev/null 3>&1 >/dev/null 2>&1 9>&- &
        else
            bash "$wd_script" \
                "$bg_wait" "$rb_lock" "$has_prev" "$prev_backup" "$RULES_NFT" \
                "$NFT_TABLE" "$rb_dir" "$unconfirmed_file" "$cur_fw_hash" "$wd_pid_file" \
                </dev/null 3>&1 >/dev/null 2>&1 9>&- &
        fi
    ) || true
    wd_pid="$(trim_str "$wd_pid")"
    if ! [[ "$wd_pid" =~ ^[0-9]+$ ]] && [ -f "$wd_pid_file" ]; then
        IFS= read -r wd_pid < "$wd_pid_file" || true
        wd_pid="$(trim_str "$wd_pid")"
    fi

    local old_int_trap="" old_term_trap=""
    old_int_trap="$(trap -p INT || true)"
    old_term_trap="$(trap -p TERM || true)"

    local rb_interrupted=0
    local confirmed=0
    local deadline=$((SECONDS + rb_timeout))
    local rem confirm="" read_rc=0

    trap 'rb_interrupted=1' INT TERM

    log_warn "检测到当前规则涉及 SSH 端口策略变更，已启动 ${rb_timeout} 秒自动回滚保护！"
    printf '防火墙已生效，请在 %s 秒内新开一个 SSH 窗口测试连通性；确认正常后输入 ok 并回车保留规则（超时或按 Ctrl+C 将自动回滚，防止锁死）: ' "$rb_timeout"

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
            confirm="$(trim_str "$confirm")"
            if [[ "${confirm,,}" =~ ^(ok|y|yes)$ ]]; then
                confirmed=1
                break
            fi
            rem=$((deadline - SECONDS))
            if [ "$rem" -le 0 ]; then
                break
            fi
            printf '输入无效，请确认 SSH 正常后输入 ok 并回车（剩余约 %s 秒）: ' "$rem"
        else
            break
        fi
    done

    if [ -n "$old_int_trap" ]; then
        eval "$old_int_trap"
    else
        trap - INT
    fi
    if [ -n "$old_term_trap" ]; then
        eval "$old_term_trap"
    else
        trap - TERM
    fi

    if [ ! -f "$wd_pid_file" ] || ! [[ "$wd_pid" =~ ^[0-9]+$ ]]; then
        if [ -f "$wd_pid_file" ]; then
            IFS= read -r wd_pid < "$wd_pid_file" || true
            wd_pid="$(trim_str "$wd_pid")"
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
                    nft -f "$prev_backup" >/dev/null 2>&1 || true
                else
                    clear_firewall_table >/dev/null 2>&1 || true
                    write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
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
        log_warn "确认超时，后台保护已自动回滚防火墙规则，请检查规则后重新应用！"
        return 1
    fi

    printf '\n'
    if mkdir "$rb_lock" 2>/dev/null; then
        if [[ "$wd_pid" =~ ^[0-9]+$ ]]; then
            kill -USR1 "$wd_pid" 2>/dev/null || true
            _wait_pid_exit "$wd_pid"
        fi
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            install -m 0644 "$prev_backup" "$RULES_NFT" || true
            nft -f "$RULES_NFT" || true
            if [ "$rb_interrupted" -ne 0 ]; then
                log_warn "收到中断信号，已立即自动回滚至修改前的防火墙规则！"
            else
                log_warn "未确认 SSH 连通性，已自动回滚至修改前的防火墙规则！"
            fi
        else
            clear_firewall_table || true
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
            if [ "$rb_interrupted" -ne 0 ]; then
                log_warn "收到中断信号，已立即自动清空 table inet ${NFT_TABLE} 防止锁死！"
            else
                log_warn "未确认 SSH 连通性，已自动清空 table inet ${NFT_TABLE} 防止锁死！"
            fi
        fi
        _write_fw_unconfirmed "$cur_fw_hash" || true
        log_warn "已写入未确认回滚标记（${unconfirmed_file}），geoip.conf 保持原样未改动；非交互定时更新将跳过重载防火墙表，可在主菜单按 r 还原上次确认配置。"
        rm -rf -- "$rb_dir" 2>/dev/null || true
    else
        _wait_pid_exit "$wd_pid"
        if [ "$has_prev" -eq 0 ] && ! _nft_table_exists inet "$NFT_TABLE"; then
            write_applied_state_field "APPLIED_FW_HASH" "" "APPLIED_SSH_POLICY_HASH" "" || true
        fi
        [ -f "$unconfirmed_file" ] || _write_fw_unconfirmed "$cur_fw_hash" || true
        log_warn "未确认 SSH 连通性，后台保护已自动回滚防火墙规则！"
    fi
    return 1
}

# ==================== 局部作用域生成器包装与 SSH 锁死预检 ====================

_fw_rules_need_generation() {
    local r _target
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r _ _target <<< "$r"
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
                choice="$(trim_str "$choice")"
                choice="${choice:-1}"
            else
                printf '请选择处理方式:\n'
                printf '  2) 取消本次应用（推荐，请先修改 IPV6_MODE=ignore 或改用 IPv4 登录）\n'
                printf '  3) 强制继续应用（将拦截后续 IPv6 SSH 连接）\n'
                printf '请输入 [2/3] (默认 2): '
                read -r choice || true
                choice="$(trim_str "$choice")"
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
    elif [ "$ENABLE_FW" = "yes" ] && [ "$META_FW_RULE_COUNT" -gt 0 ] \
        && { [ "$META_SSH_CLIENT_UNKNOWN" = "True" ] || [ "$META_SSH_CLIENT_UNKNOWN" = "true" ]; } \
        && { [ -z "$META_SSH_RISK" ] || [ "$META_SSH_RISK" = "none" ]; }; then
        log_warn "当前防火墙规则覆盖 SSH 端口，但未能检测到客户端 IP（可能被 sudo/su/tmux 清除），无法预检当前连接是否命中白名单！"
        log_warn "交互模式下已启用 ${SSH_ROLLBACK_TIMEOUT:-60} 秒自动回滚保护；请确认当前 IP 位于允许地区或 EXTRA_ALLOW 中。"
    fi
    return 0
}

# ==================== 三大解耦局部应用函数 + 全量应用 + 域名 DNS 刷新 ====================

_apply_fw_only_locked() {
    local cache_mode="${1:-prefer_cache}"
    load_config || return 1

    if _is_fw_blocked_by_unconfirmed; then
        log_warn "检测到当前防火墙配置上次未确认已回滚（${FW_UNCONFIRMED_FILE}），非交互模式下已跳过重载防火墙表（如需强制应用请加 --force，或交互运行 setip 还原/重新确认）"
        return 0
    fi

    local applied_ssh_hash=""
    if [ "$ENABLE_FW" != "yes" ] || ! _fw_rules_need_generation; then
        clear_firewall_table || return 1
        rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
        if [ "$ENABLE_FW" = "yes" ]; then
            log_info "当前无端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
        else
            log_info "防火墙开关已关闭，已清空 table inet ${NFT_TABLE}"
        fi
        if [ -f "$PF_NFT" ]; then
            sync_systemd || return 1
        fi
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

    local work=""
    work="$(mktemp -d)" || {
        log_err "创建临时工作目录失败"
        return 1
    }
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_meta_tsv="${work}/meta.tsv"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    _run_fw_only_sync "$src_dir" "$cache_mode" || return 1
    _run_fw_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    _handle_ssh_lockout_preflight "_run_fw_only_generator" "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$out_meta_tsv" || return 1

    if [ "$META_FW_RULE_COUNT" -gt 0 ] && [ -s "$out_nft" ]; then
        local final_nft="${work}/final.nft"
        {
            printf 'table inet %s\n' "$NFT_TABLE"
            printf 'delete table inet %s\n' "$NFT_TABLE"
            cat "$out_nft"
        } > "$final_nft" || return 1

        apply_nft_with_rollback "$final_nft" "$META_SSH_PORT_COVERED" "$META_SSH_POLICY_HASH" || return 1
        applied_ssh_hash="${META_SSH_POLICY_HASH:-}"
        sync_systemd || return 1
    else
        clear_firewall_table || return 1
        rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
        log_info "当前无有效端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
        if [ -f "$PF_NFT" ]; then
            sync_systemd || return 1
        fi
    fi

    sync_cron || return 1
    local fw_hash=""
    fw_hash="$(compute_module_hash fw)" || return 1
    write_applied_state_field "APPLIED_FW_HASH" "$fw_hash" "APPLIED_SSH_POLICY_HASH" "$applied_ssh_hash" || return 1
    save_fw_last_good || return 1
    invalidate_session_caches || true
    if [ -z "$(get_dirty_modules)" ]; then
        CONFIG_DIRTY=0
    fi
    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

apply_fw_only() {
    require_root || return 1
    ensure_dependencies || return 1
    _acquire_setip_lock || return 1
    local clean_mark="${#CLEANUP_DIRS[@]}"
    local rc=0
    _apply_fw_only_locked "$@" || rc=$?
    _cleanup_work_from_index "$clean_mark"
    _release_setip_lock
    return "$rc"
}

_apply_pf_only_locked() {
    load_config || return 1

    if [ "$ENABLE_PF" != "yes" ] || [ "${#PF_RULES[@]}" -eq 0 ]; then
        clear_forward_table || return 1
        if [ "$ENABLE_PF" = "yes" ]; then
            log_info "当前无端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
        else
            log_info "端口转发开关已关闭，已清空 table ip ${PF_NFT_TABLE}"
        fi
        if [ -f "$RULES_NFT" ]; then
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
        return 0
    fi

    local work=""
    work="$(mktemp -d)" || {
        log_err "创建临时工作目录失败"
        return 1
    }
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_meta_tsv="${work}/meta.tsv"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    # PF 局部应用：PF_ONLY=1，零 IP 下载、零 SSH 回滚
    _run_pf_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 1 "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    if [ "$META_PF_RULE_COUNT" -gt 0 ] && [ -s "$out_pf_nft" ]; then
        local final_pf_nft="${work}/final_pf.nft"
        {
            printf 'table ip %s\n' "$PF_NFT_TABLE"
            printf 'delete table ip %s\n' "$PF_NFT_TABLE"
            cat "$out_pf_nft"
        } > "$final_pf_nft" || return 1

        nft -c -f "$final_pf_nft" || {
            log_err "端口转发 nftables 规则语法预检失败，已中止应用"
            return 1
        }
        nft -f "$final_pf_nft" || {
            log_err "加载端口转发 nftables 规则失败"
            return 1
        }
        install -m 0644 "$final_pf_nft" "$PF_NFT" || return 1
        if [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE" || return 1
        fi
        sync_forward_sysctl 1 || return 1
        sync_pf_forward_compat 1 || return 1
        sync_systemd || return 1
        log_ok "端口转发规则已原子替换并生效（表: table ip ${PF_NFT_TABLE}，共 ${META_PF_RULE_COUNT} 条）"
    else
        clear_forward_table || return 1
        log_info "当前无有效端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
        if [ -f "$RULES_NFT" ]; then
            sync_systemd || return 1
        fi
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
    require_root || return 1
    ensure_dependencies || return 1
    _acquire_setip_lock || return 1
    local clean_mark="${#CLEANUP_DIRS[@]}"
    local rc=0
    _apply_pf_only_locked || rc=$?
    _cleanup_work_from_index "$clean_mark"
    _release_setip_lock
    return "$rc"
}

_apply_npm_only_locked() {
    local cache_mode="${1:-prefer_cache}"
    load_config || return 1

    if [ "$ENABLE_NPM" != "yes" ]; then
        log_err "当前未开启 NPM 规则同步（ENABLE_NPM=${ENABLE_NPM}），无法应用 NPM 规则"
        return 1
    fi

    local work=""
    work="$(mktemp -d)" || {
        log_err "创建临时工作目录失败"
        return 1
    }
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_meta_tsv="${work}/meta.tsv"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    _run_npm_only_sync "$src_dir" "$cache_mode" || return 1
    _run_npm_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 "$out_meta_tsv" || return 1
    deploy_npm_confs "$gen_npm" "${work}/npm_bak" || return 1

    local npm_hash=""
    npm_hash="$(compute_module_hash npm)" || return 1
    write_applied_state_field "APPLIED_NPM_HASH" "$npm_hash" || return 1
    invalidate_session_caches || true
    if [ -z "$(get_dirty_modules)" ]; then
        CONFIG_DIRTY=0
    fi
    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

apply_npm_only() {
    require_root || return 1
    ensure_dependencies || return 1
    _acquire_setip_lock || return 1
    local clean_mark="${#CLEANUP_DIRS[@]}"
    local rc=0
    _apply_npm_only_locked "$@" || rc=$?
    _cleanup_work_from_index "$clean_mark"
    _release_setip_lock
    return "$rc"
}

_apply_all_locked() {
    local cache_mode="${1:-force_refresh}"
    load_config || return 1

    local fw_skip_unconfirmed=0
    if _is_fw_blocked_by_unconfirmed; then
        fw_skip_unconfirmed=1
        log_warn "检测到当前防火墙配置上次未确认已回滚（${FW_UNCONFIRMED_FILE}），非交互模式下已跳过重载防火墙表；端口转发、NPM 与 IP 缓存将照常更新（如需强制应用请加 --force）"
    fi

    # 若防火墙、NPM 与端口转发均关闭，无需下载，直接清空两张表并同步 cron
    if [ "$ENABLE_FW" != "yes" ] && [ "$ENABLE_NPM" != "yes" ] && [ "$ENABLE_PF" != "yes" ]; then
        if [ "$fw_skip_unconfirmed" -eq 0 ]; then
            clear_firewall_table || return 1
            rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
        fi
        clear_forward_table || return 1
        sync_cron || return 1

        local fw_h="" pf_h="" npm_h=""
        pf_h="$(compute_module_hash pf)" || return 1
        npm_h="$(compute_module_hash npm)" || return 1
        if [ "$fw_skip_unconfirmed" -eq 0 ]; then
            fw_h="$(compute_module_hash fw)" || return 1
            write_applied_state_field "APPLIED_FW_HASH" "$fw_h" "APPLIED_SSH_POLICY_HASH" "" "APPLIED_PF_HASH" "$pf_h" "APPLIED_NPM_HASH" "$npm_h" || return 1
            save_fw_last_good || return 1
        else
            write_applied_state_field "APPLIED_PF_HASH" "$pf_h" "APPLIED_NPM_HASH" "$npm_h" || return 1
        fi
        invalidate_session_caches || true
        CONFIG_DIRTY=0
        _truncate_log_file "$LOG_FILE" 500
        log_ok "防火墙、端口转发与 NPM 均已关闭，已清空所有规则"
        return 0
    fi

    local work=""
    work="$(mktemp -d)" || {
        log_err "创建临时工作目录失败"
        return 1
    }
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_meta_tsv="${work}/meta.tsv"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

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

    # SSH 防锁死检查（当因未确认回滚跳过重载 FW 时不阻断 PF/NPM 更新）
    if [ "$fw_skip_unconfirmed" -eq 0 ]; then
        _handle_ssh_lockout_preflight "run_python_generator" "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$out_meta_tsv" || return 1
    fi

    # 1) 应用或清空 GeoIP 防火墙表 (table inet setip_geoip)
    local fw_active=0
    local applied_ssh_hash=""
    if [ "$fw_skip_unconfirmed" -eq 0 ]; then
        if [ "$ENABLE_FW" = "yes" ] && [ "$META_FW_RULE_COUNT" -gt 0 ] && [ -s "$out_nft" ]; then
            local final_nft="${work}/final.nft"
            {
                printf 'table inet %s\n' "$NFT_TABLE"
                printf 'delete table inet %s\n' "$NFT_TABLE"
                cat "$out_nft"
            } > "$final_nft" || return 1

            apply_nft_with_rollback "$final_nft" "$META_SSH_PORT_COVERED" "$META_SSH_POLICY_HASH" || return 1
            fw_active=1
            applied_ssh_hash="${META_SSH_POLICY_HASH:-}"
        else
            clear_firewall_table || return 1
            rm -f -- "${FW_UNCONFIRMED_FILE:-${SETIP_DIR}/.fw_unconfirmed}" 2>/dev/null || true
            if [ "$ENABLE_FW" = "yes" ]; then
                log_info "当前无端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
            else
                log_info "防火墙开关已关闭，已清空 table inet ${NFT_TABLE}"
            fi
        fi

        local fw_hash=""
        fw_hash="$(compute_module_hash fw)" || return 1
        write_applied_state_field "APPLIED_FW_HASH" "$fw_hash" "APPLIED_SSH_POLICY_HASH" "$applied_ssh_hash" || return 1
        save_fw_last_good || return 1
    elif _nft_table_exists inet "$NFT_TABLE" && [ -f "$RULES_NFT" ]; then
        fw_active=1
    fi

    # 2) 应用或清空端口转发表 (table ip setip_forward)
    local pf_active=0
    local pf_failed=0
    if [ "$ENABLE_PF" = "yes" ] && [ "$META_PF_RULE_COUNT" -gt 0 ] && [ -s "$out_pf_nft" ]; then
        local final_pf_nft="${work}/final_pf.nft"
        {
            printf 'table ip %s\n' "$PF_NFT_TABLE"
            printf 'delete table ip %s\n' "$PF_NFT_TABLE"
            cat "$out_pf_nft"
        } > "$final_pf_nft" || pf_failed=1

        if [ "$pf_failed" -eq 0 ] && ! nft -c -f "$final_pf_nft"; then
            log_err "端口转发 nftables 规则语法预检失败，已中止应用"
            pf_failed=1
        fi
        if [ "$pf_failed" -eq 0 ]; then
            if ! nft -f "$final_pf_nft"; then
                log_err "加载端口转发 nftables 规则失败"
                pf_failed=1
            elif ! install -m 0644 "$final_pf_nft" "$PF_NFT"; then
                pf_failed=1
            fi
        fi
        if [ "$pf_failed" -eq 0 ] && [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE" || pf_failed=1
        fi
        if [ "$pf_failed" -eq 0 ]; then
            sync_forward_sysctl 1 || pf_failed=1
        fi
        if [ "$pf_failed" -eq 0 ]; then
            sync_pf_forward_compat 1 || pf_failed=1
        fi
        if [ "$pf_failed" -eq 0 ]; then
            pf_active=1
            log_ok "端口转发规则已原子替换并生效（表: table ip ${PF_NFT_TABLE}，共 ${META_PF_RULE_COUNT} 条）"
        fi
    else
        clear_forward_table || pf_failed=1
        if [ "$pf_failed" -eq 0 ]; then
            if [ "$ENABLE_PF" = "yes" ]; then
                log_info "当前无端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
            else
                log_info "端口转发开关已关闭，已清空 table ip ${PF_NFT_TABLE}"
            fi
        fi
    fi

    # 只要 FW 或 PF 成功生效就保证调用 sync_systemd，修复半失败跳过持久化的问题
    if [ "$fw_active" -eq 1 ] || [ "$pf_active" -eq 1 ]; then
        sync_systemd || {
            invalidate_session_caches || true
            return 1
        }
    fi

    if [ "$pf_failed" -ne 0 ]; then
        sync_cron || true
        invalidate_session_caches || true
        return 1
    fi

    local pf_hash=""
    pf_hash="$(compute_module_hash pf)" || return 1
    write_applied_state_field "APPLIED_PF_HASH" "$pf_hash" || return 1

    # 3) 规则生效后即时检查旧版残留（仅剩被引用旧 .conf 时仅打 WARN，不再反复弹窗打断）
    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        local has_actionable_legacy=0
        local -A legacy_ref_map=()
        local ref_tmp=""
        if ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-apply-refs.XXXXXX" 2>/dev/null)"; then
            collect_proxy_host_ref_map > "$ref_tmp" || true
            local rb rp
            while IFS=$'\t' read -r rb rp || [ -n "${rb:-}" ]; do
                [[ "${rb:-}" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
                [ -n "${rp:-}" ] || continue
                legacy_ref_map[$rb]=1
            done < "$ref_tmp"
            rm -f -- "$ref_tmp" 2>/dev/null || true
        fi

        local legacy_line legacy_path legacy_base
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
    if [ "$ENABLE_NPM" = "yes" ]; then
        if ! deploy_npm_confs "$gen_npm" "${work}/npm_bak"; then
            sync_cron || true
            invalidate_session_caches || true
            return 1
        fi
    elif [ -d "$NPM_OUT_DIR" ]; then
        local -a preserved_confs=()
        local ng_was_set=0 pf_conf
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

    local npm_hash=""
    npm_hash="$(compute_module_hash npm)" || return 1
    write_applied_state_field "APPLIED_NPM_HASH" "$npm_hash" || return 1

    sync_cron || return 1
    invalidate_session_caches || true
    if [ "$fw_skip_unconfirmed" -eq 0 ]; then
        CONFIG_DIRTY=0
    fi
    _truncate_log_file "$LOG_FILE" 500
    rm -rf -- "$work" 2>/dev/null || true
    log_ok "全部配置已同步完成！"
    return 0
}

apply_all() {
    require_root || return 1
    ensure_dependencies || return 1
    _acquire_setip_lock || return 1
    local clean_mark="${#CLEANUP_DIRS[@]}"
    local rc=0
    _apply_all_locked "$@" || rc=$?
    _cleanup_work_from_index "$clean_mark"
    _release_setip_lock
    return "$rc"
}

_format_pf_dns_diff() {
    local old_file="${1:-}"
    local new_file="${2:-}"
    [ -f "$new_file" ] || return 0
    OLD_DNS_FILE="$old_file" NEW_DNS_FILE="$new_file" python3 - <<'PY' 2>/dev/null || true
import json, os
def load_map(path):
    if not path or not os.path.isfile(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}

old_m = load_map(os.environ.get("OLD_DNS_FILE", ""))
new_m = load_map(os.environ.get("NEW_DNS_FILE", ""))
changes = []
for k in sorted(set(old_m.keys()) | set(new_m.keys())):
    ov = str(old_m.get(k, "")).strip()
    nv = str(new_m.get(k, "")).strip()
    if ov != nv:
        changes.append(f"{k}: {ov or '(none)'} -> {nv or '(removed)'}")
print(", ".join(changes))
PY
}

_refresh_pf_dns_locked() {
    load_config || return 1

    if [ "$ENABLE_PF" != "yes" ] || [ "${#PF_RULES[@]}" -eq 0 ]; then
        if [ -t 1 ]; then
            log_info "当前未启用端口转发或无端口转发规则，无需刷新域名解析"
        fi
        _truncate_log_file "$PF_LOG_FILE" 500
        _truncate_log_file "$LOG_FILE" 500
        return 0
    fi

    local work=""
    work="$(mktemp -d)" || {
        log_err "创建临时工作目录失败"
        return 1
    }
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_meta_tsv="${work}/meta.tsv"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    _run_pf_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 1 "$out_meta_tsv" || return 1
    _read_meta_tsv "$out_meta_tsv" "$out_meta" || return 1

    if [ "$META_PF_RULE_COUNT" -eq 0 ] || [ ! -s "$out_pf_nft" ]; then
        if [ -t 1 ]; then
            log_info "当前无有效的端口转发规则"
        fi
        rm -rf -- "$work" 2>/dev/null || true
        _truncate_log_file "$PF_LOG_FILE" 500
        _truncate_log_file "$LOG_FILE" 500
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
        local dns_diff_str=""
        if [ "$dns_changed" -eq 1 ]; then
            dns_diff_str="$(_format_pf_dns_diff "$PF_DNS_STATE" "$out_pf_dns_state")"
        fi

        local final_pf_nft="${work}/final_pf.nft"
        {
            printf 'table ip %s\n' "$PF_NFT_TABLE"
            printf 'delete table ip %s\n' "$PF_NFT_TABLE"
            cat "$out_pf_nft"
        } > "$final_pf_nft" || return 1

        nft -c -f "$final_pf_nft" || {
            log_err "端口转发 nftables 规则语法预检失败"
            return 1
        }
        nft -f "$final_pf_nft" || {
            log_err "加载端口转发 nftables 规则失败"
            return 1
        }
        install -m 0644 "$final_pf_nft" "$PF_NFT" || return 1
        if [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE" || return 1
        fi
        sync_forward_sysctl 1 || return 1
        sync_pf_forward_compat 1 || return 1
        sync_systemd || return 1

        local pf_hash=""
        if pf_hash="$(compute_module_hash pf 2>/dev/null)" && [ -n "$pf_hash" ]; then
            write_applied_state_field "APPLIED_PF_HASH" "$pf_hash" || true
        fi
        invalidate_session_caches || true

        if [ "$dns_changed" -eq 1 ]; then
            if [ -n "$dns_diff_str" ]; then
                log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发目标域名解析变更 (${dns_diff_str})，已刷新 table ip ${PF_NFT_TABLE}"
            else
                log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发目标域名解析变更，已刷新 table ip ${PF_NFT_TABLE}"
            fi
        else
            log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发表未加载，已自动重建并恢复 table ip ${PF_NFT_TABLE}"
        fi
    else
        # 无论 DNS 是否变化均执行 ip_forward 与 DOCKER-USER/FORWARD 放行规则自愈
        if [ "$SETIP_SKIP_SYSCTL" != "1" ] && [ -r /proc/sys/net/ipv4/ip_forward ]; then
            local cur_fwd=""
            IFS= read -r cur_fwd < /proc/sys/net/ipv4/ip_forward || true
            cur_fwd="$(trim_str "$cur_fwd")"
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

    _truncate_log_file "$PF_LOG_FILE" 500
    _truncate_log_file "$LOG_FILE" 500
    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

refresh_pf_dns() {
    require_root || return 1
    _acquire_setip_lock || return 1
    local clean_mark="${#CLEANUP_DIRS[@]}"
    local rc=0
    _refresh_pf_dns_locked || rc=$?
    _cleanup_work_from_index "$clean_mark"
    _release_setip_lock
    return "$rc"
}

# ==================== NPM 自动检测与部署 ====================
detect_npm() {
    DETECTED_NPM_FOUND="no"
    DETECTED_NPM_RUNTIME="none"
    DETECTED_NPM_CONTAINER=""
    DETECTED_NPM_DATA_DIR=""
    DETECTED_NPM_OUT_DIR=""
    DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
    DETECTED_NPM_STATUS=""
    DETECTED_NPM_MOUNT_TYPE=""

    local rt cname cimage cstatus ps_out
    local lower_img lower_name
    local mount_fmt=$'{{range .Mounts}}{{.Destination}}|{{.Source}}|{{.Type}}\n{{end}}'

    for rt in docker podman; do
        if ! command -v "$rt" >/dev/null 2>&1; then
            continue
        fi
        ps_out="$("$rt" ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null || true)"
        [ -z "$ps_out" ] && continue

        local best_score=0 best_name="" best_status="" best_data_dir="" best_out_dir="" best_mount_type="" best_has_mount=0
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

            local img_match=0 name_match=0
            if [[ "$lower_img" == *nginx-proxy-manager* ]] || [[ "$lower_img" == *npmplus* ]]; then
                img_match=1
            fi
            if [[ "$lower_name" == "npm" ]] \
                || [[ "$lower_name" == *nginx-proxy-manager* ]] \
                || [[ "$lower_name" == *nginxproxymanager* ]] \
                || [[ "$lower_name" == *npmplus* ]] \
                || [[ "$lower_name" == npm[-_]* ]] \
                || [[ "$lower_name" == *[-_]npm ]] \
                || [[ "$lower_name" == *[-_]npm[-_]* ]]; then
                name_match=1
            fi
            if [ "$img_match" -eq 0 ] && [ "$name_match" -eq 0 ]; then
                continue
            fi

            local score=0 c_state="stopped"
            [ "$img_match" -eq 1 ] && score=$((score + 100))
            [ "$name_match" -eq 1 ] && score=$((score + 20))
            if [[ "${cstatus,,}" == up* ]]; then
                c_state="running"
                score=$((score + 10))
            fi

            local mounts_out m_line m_dest m_src m_type
            local geoip_src="" geoip_type="" data_src="" data_type=""
            mounts_out="$("$rt" inspect --format "$mount_fmt" "$cname" 2>/dev/null || true)"
            while IFS= read -r m_line; do
                [ -z "$m_line" ] && continue
                if [[ "$m_line" == *"|"* ]]; then
                    IFS='|' read -r m_dest m_src m_type <<< "$m_line"
                    m_dest="$(strip_trailing_slash "$m_dest")"
                    m_src="$(strip_trailing_slash "$m_src")"
                    if [ "$m_dest" = "/data/geoip" ] && [ -n "$m_src" ]; then
                        geoip_src="$m_src"
                        geoip_type="${m_type:-bind}"
                    elif [ "$m_dest" = "/data" ] && [ -n "$m_src" ]; then
                        data_src="$m_src"
                        data_type="${m_type:-bind}"
                    fi
                elif [ -z "$data_src" ] && [[ "$m_line" == /* ]]; then
                    # 兼容仅返回单个宿主机 /data 路径的精简 inspect 输出
                    data_src="$(strip_trailing_slash "$m_line")"
                    data_type="bind"
                fi
            done <<< "$mounts_out"

            local cand_data="" cand_out="" cand_mtype="" cand_has_mount=0
            if [ -n "$geoip_src" ]; then
                cand_out="$geoip_src"
                if [ -n "$data_src" ]; then
                    cand_data="$data_src"
                else
                    cand_data="$(dirname "$geoip_src")"
                fi
                cand_mtype="$geoip_type"
                if [ -d "$geoip_src" ] || [ -d "$(dirname "$geoip_src")" ]; then
                    cand_has_mount=1
                    score=$((score + 40))
                fi
            elif [ -n "$data_src" ] && [ -d "$data_src" ]; then
                cand_data="$data_src"
                cand_out="${data_src}/geoip"
                cand_mtype="$data_type"
                cand_has_mount=1
                score=$((score + 30))
            elif [ -n "$data_src" ]; then
                cand_data="$data_src"
                cand_out="${data_src}/geoip"
                cand_mtype="$data_type"
            fi

            matched_candidates+=("${cname}(${cimage}, ${c_state})")
            if [ "$score" -gt "$best_score" ]; then
                best_score="$score"
                best_name="$cname"
                best_status="$c_state"
                best_data_dir="$cand_data"
                best_out_dir="$cand_out"
                best_mount_type="$cand_mtype"
                best_has_mount="$cand_has_mount"
            fi
        done <<< "$ps_out"

        if [ -n "$best_name" ]; then
            if [ "${#matched_candidates[@]}" -gt 1 ]; then
                log_warn "检测到多个疑似 NPM 容器 (${matched_candidates[*]})，已自动优先选择: ${best_name}"
            fi
            if [ "$best_has_mount" -eq 1 ]; then
                DETECTED_NPM_FOUND="yes"
                DETECTED_NPM_RUNTIME="$rt"
                DETECTED_NPM_CONTAINER="$best_name"
                DETECTED_NPM_DATA_DIR="$best_data_dir"
                DETECTED_NPM_OUT_DIR="$best_out_dir"
                DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
                DETECTED_NPM_STATUS="$best_status"
                DETECTED_NPM_MOUNT_TYPE="$best_mount_type"
                return 0
            else
                # 不提前 return 0：保留告警日志并继续探测后续运行时（Podman / 原生目录），避免废弃容器阻断检测
                if [ "$DETECTED_NPM_RUNTIME" = "none" ]; then
                    DETECTED_NPM_RUNTIME="$rt"
                    DETECTED_NPM_CONTAINER="$best_name"
                    DETECTED_NPM_STATUS="$best_status"
                    DETECTED_NPM_MOUNT_TYPE="${best_mount_type:-none}"
                fi
                if [ -n "$best_data_dir" ] || [ -n "$best_out_dir" ]; then
                    log_warn "检测到 ${rt} 容器 '${best_name}' (${best_status})，但宿主机挂载路径 '${best_data_dir:-$best_out_dir}' (${best_mount_type:-unknown}) 不存在或不可访问，未自动采用默认目录；将继续探测其他环境（也可在菜单中手动配置宿主机目录）。"
                else
                    log_warn "检测到 ${rt} 容器 '${best_name}' (${best_status})，但未找到 /data 或 /data/geoip 宿主机挂载目录，未自动采用默认目录；将继续探测其他环境（请确认容器挂载配置或在菜单中手动指定）。"
                fi
            fi
        fi
    done

    # 原生目录回退检测
    local native_dirs_str="${SETIP_NATIVE_NPM_DIRS:-/opt/npm/data:/etc/nginx/geoip:/etc/nginx:/usr/local/openresty/nginx/conf}"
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
            DETECTED_NPM_MOUNT_TYPE="local"
            if [[ "$clean_ndir" == */geoip ]]; then
                DETECTED_NPM_DATA_DIR="$(dirname "$clean_ndir")"
                DETECTED_NPM_OUT_DIR="$clean_ndir"
                DETECTED_NPM_INCLUDE_PREFIX="$clean_ndir"
            else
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
        log_ok "检测到 NPM 环境:"
        printf '  运行方式 : %s\n' "$DETECTED_NPM_RUNTIME"
        if [ -n "$DETECTED_NPM_CONTAINER" ]; then
            printf '  容器名称 : %s (%s)\n' "$DETECTED_NPM_CONTAINER" "${DETECTED_NPM_STATUS:-unknown}"
        fi
        if [ -n "${DETECTED_NPM_MOUNT_TYPE:-}" ] && [ "$DETECTED_NPM_RUNTIME" != "native" ]; then
            printf '  挂载类型 : %s\n' "$DETECTED_NPM_MOUNT_TYPE"
        fi
        printf '  数据目录 : %s\n' "$DETECTED_NPM_DATA_DIR"
        printf '  规则目录 : %s\n' "$DETECTED_NPM_OUT_DIR"
        printf '  引用前缀 : %s\n' "$DETECTED_NPM_INCLUDE_PREFIX"
    else
        log_warn "未自动检测到可用的 Docker/Podman NPM 容器或原生 Nginx/NPM 目录"
        printf '  如需使用 NPM 规则，可在菜单中手动指定输出目录（默认 /opt/npm/data/geoip）。\n'
    fi
}

# 判断目标 .conf 文件是否为 setip 管理的 GeoIP ACL 规则文件（防误删/误覆盖用户自建站点 .conf）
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
    if [[ "$base" =~ ^([0-9]{6}|allow)\.conf$ ]]; then
        if awk '
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^[ \t]+/, "", line)
                if (line == "" || substr(line, 1, 1) == "#") next
                if (line ~ /^(allow|deny)[ \t]+[^;{}]+[ \t]*;[ \t]*(#.*)?$/) next
                exit 1
            }
        ' "$f" 2>/dev/null; then
            return 0
        fi
        return 1
    fi
    # 兼容仅含注释 + allow ...; + deny ...;（至少含一条 ACL 指令且不含 server/location 等站点配置）的纯 ACL 片段
    awk '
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
    ' "$f" 2>/dev/null
}

_persist_failed_npm_backup() {
    local backup_dir="$1"
    local persist_dir="${SETIP_DIR%/}/npm-rollback-backup.$$"
    if [ -d "$backup_dir" ] && mkdir -p "$(dirname "$persist_dir")" 2>/dev/null; then
        rm -rf -- "$persist_dir" 2>/dev/null || true
        if cp -a "$backup_dir" "$persist_dir" 2>/dev/null; then
            printf '%s' "$persist_dir"
            return 0
        fi
    fi
    printf '%s' "$backup_dir"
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
    if [ "${#managed_cur_files[@]}" -gt 0 ]; then
        rm -f -- "${managed_cur_files[@]}" || true
    fi
    if [ "${#bak_files[@]}" -gt 0 ]; then
        cp -a "${bak_files[@]}" "$target_out_dir/" || return 1
    fi
    return 0
}

deploy_npm_confs() {
    local gen_npm="$1"
    local backup_dir="$2"

    # 先确定 NPM 运行方式与目标目录（NPM_RUNTIME=auto 时仅存局部变量，待校验与部署全部成功后再回写持久化）
    local runtime="$NPM_RUNTIME"
    local container="$NPM_CONTAINER"
    local target_out_dir=""
    target_out_dir="$(strip_trailing_slash "$NPM_OUT_DIR")"
    local eff_include_prefix=""
    eff_include_prefix="$(strip_trailing_slash "$NPM_INCLUDE_PREFIX")"
    local auto_detected_cfg_changed=0
    local detected_new_out_dir=""
    local detected_new_include_prefix=""

    if [ "$runtime" = "auto" ]; then
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
            runtime="$DETECTED_NPM_RUNTIME"
            if [ -n "$DETECTED_NPM_CONTAINER" ]; then
                container="$DETECTED_NPM_CONTAINER"
            elif [ "$runtime" = "native" ]; then
                container=""
            fi
            if [ "$target_out_dir" = "/opt/npm/data/geoip" ]; then
                if [ -n "$DETECTED_NPM_OUT_DIR" ]; then
                    local clean_detected_out=""
                    clean_detected_out="$(strip_trailing_slash "$DETECTED_NPM_OUT_DIR")"
                    if [ -n "$clean_detected_out" ] && [ "$clean_detected_out" != "$target_out_dir" ]; then
                        target_out_dir="$clean_detected_out"
                        detected_new_out_dir="$target_out_dir"
                        auto_detected_cfg_changed=1
                        log_info "NPM_RUNTIME=auto 自动检测到规则输出目录: ${target_out_dir}"
                    fi
                fi
                if [ -n "$DETECTED_NPM_INCLUDE_PREFIX" ]; then
                    local clean_detected_pre=""
                    clean_detected_pre="$(strip_trailing_slash "$DETECTED_NPM_INCLUDE_PREFIX")"
                    if [ -n "$clean_detected_pre" ] && [ "$clean_detected_pre" != "$eff_include_prefix" ]; then
                        eff_include_prefix="$clean_detected_pre"
                        detected_new_include_prefix="$eff_include_prefix"
                        auto_detected_cfg_changed=1
                    fi
                fi
            fi
        fi
    fi

    if ! validate_npm_out_dir "$target_out_dir"; then
        log_err "NPM_OUT_DIR 路径无效或属于受保护的站点配置目录: '${target_out_dir}'，已中止部署以防误删文件（请改用独立子目录如 /opt/npm/data/geoip 或 /etc/nginx/geoip）"
        return 1
    fi

    mkdir -p "$backup_dir" "$target_out_dir" || return 1
    chmod 0755 "$target_out_dir" 2>/dev/null || true

    # 收集当前已有文件与待部署文件（调用其他函数前先恢复 nullglob 状态）
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a raw_existing_files=("$target_out_dir"/*.conf)
    local -a new_files=("$gen_npm"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi

    # 预检：拒绝覆盖目标目录中已有的非 setip 管理的同名站点配置文件
    local nf nf_base
    for nf in ${new_files[@]+"${new_files[@]}"}; do
        nf_base="$(basename "$nf")"
        if [ -e "${target_out_dir}/${nf_base}" ] && ! _is_managed_geoip_conf "${target_out_dir}/${nf_base}"; then
            log_err "目标目录中已存在非 setip 管理的同名配置文件: ${target_out_dir}/${nf_base}，已中止部署以保护现有站点配置"
            return 1
        fi
    done

    # 仅将受 setip 管理的 GeoIP ACL 文件纳入备份与陈旧清理范围，绝不触碰用户自建站点 .conf
    local -a existing_files=()
    local f base
    for f in ${raw_existing_files[@]+"${raw_existing_files[@]}"}; do
        if _is_managed_geoip_conf "$f"; then
            existing_files+=("$f")
        fi
    done

    if [ "${#existing_files[@]}" -gt 0 ]; then
        cp -a "${existing_files[@]}" "$backup_dir/" || return 1
    fi

    # 检查并清理陈旧/已删除的受管 .conf 文件（单次扫描全量引用映射表，循环内 O(1) 查表）
    local -a stale_files=()
    for f in ${existing_files[@]+"${existing_files[@]}"}; do
        base="$(basename "$f")"
        if [ ! -f "${gen_npm}/${base}" ]; then
            stale_files+=("$f")
        fi
    done

    if [ "${#stale_files[@]}" -gt 0 ]; then
        local -A ref_map=()
        local ref_tmp=""
        if ! ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX")"; then
            log_err "创建站点引用扫描临时文件失败"
            return 1
        fi
        # 在当前 shell 中执行采集，确保 PROXY_HOST_DIR_FOUND 状态完整回传
        local saved_npm_out_dir="$NPM_OUT_DIR"
        local saved_npm_runtime="$NPM_RUNTIME"
        NPM_OUT_DIR="$target_out_dir"
        NPM_RUNTIME="$runtime"
        collect_proxy_host_ref_map > "$ref_tmp" || true
        NPM_OUT_DIR="$saved_npm_out_dir"
        NPM_RUNTIME="$saved_npm_runtime"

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
            for f in "${stale_files[@]}"; do
                kept_stale_names+=("$(basename "$f")")
            done
            log_warn "未检测到 NPM/Nginx 站点配置目录，为防误删已保守保留旧规则文件: ${kept_stale_names[*]}（如需自动清理，请确保宿主机挂载完整 /data 目录或显式设置 SETIP_NPM_PROXY_HOST_DIR）"
        else
            local stem refs saved_bak=""
            for f in "${stale_files[@]}"; do
                base="$(basename "$f")"
                [[ "$base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
                refs="${ref_map[$base]:-}"
                if [ -n "$refs" ]; then
                    stem="${base%.conf}"
                    if [ "$NPM_ALL_PROVINCES" != "yes" ] && [[ "${stem,,}" =~ ^[a-z]{2}$ ]] && [ -n "${PROV_SHORT_TO_CODE[${stem,,}]:-}" ]; then
                        log_warn "保留单省规则文件 ${base}：检测到站点配置仍在引用 (${refs})；注意：关闭 NPM_ALL_PROVINCES 后该文件将停止自动更新！如需保持自动更新，请在菜单 3 -> 7 重新开启全 34 省生成或将其添加为自定义组。"
                    else
                        log_warn "保留旧规则文件 ${base}：检测到 NPM 站点配置仍在引用 (${refs})！请先在 NPM 面板更新引用路径，避免 Nginx 报错。"
                    fi
                else
                    if ! rm -f -- "$f"; then
                        log_err "删除旧 NPM 规则文件失败: ${base}，正在自动回滚 ${target_out_dir} ..."
                        if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
                            log_warn "已回滚到之前的 NPM 规则文件，请检查目录权限"
                        else
                            saved_bak="$(_persist_failed_npm_backup "$backup_dir" || true)"
                            log_err "自动回滚 NPM 规则文件失败，备份已转存保留于 ${saved_bak:-$backup_dir}"
                        fi
                        return 1
                    fi
                    log_info "已清理未被引用的旧 NPM 文件: ${base}"
                fi
            done
        fi
    fi

    if [ "${#new_files[@]}" -gt 0 ]; then
        if ! cp -a "${new_files[@]}" "$target_out_dir/"; then
            log_err "部署新 NPM 规则文件至 ${target_out_dir} 失败，正在自动回滚..."
            if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
                log_warn "已回滚到之前的 NPM 规则文件，请检查磁盘空间与目录权限"
            else
                local saved_cp_bak=""
                saved_cp_bak="$(_persist_failed_npm_backup "$backup_dir" || true)"
                log_err "自动回滚 NPM 规则文件失败，备份已转存保留于 ${saved_cp_bak:-$backup_dir}"
            fi
            return 1
        fi
    fi

    local reload_needed=0
    local check_ok=1
    if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
        if [ -n "$container" ] && validate_npm_container "$container" "$runtime" && command -v "$runtime" >/dev/null 2>&1 && "$runtime" inspect -f '{{.State.Running}}' "$container" 2>/dev/null 9>&- | grep -qx true; then
            reload_needed=1
            if "$runtime" exec "$container" nginx -t 9>&-; then
                if "$runtime" exec "$container" nginx -s reload 9>&-; then
                    log_ok "NPM (${runtime}:${container}) 配置校验通过并已重载"
                else
                    log_warn "NPM (${runtime}:${container}) 配置校验通过，但 nginx -s reload 执行失败（请检查容器内 Nginx 进程状态）"
                fi
                # 容器内挂载可达性探针（仅告警不阻断）
                local probe_prefix="${eff_include_prefix:-/data/geoip}"
                local probe_file="${probe_prefix%/}/china.conf"
                if ! "$runtime" exec "$container" test -f "$probe_file" >/dev/null 2>&1 9>&-; then
                    log_warn "容器 '${container}' 内未找到 ${probe_file}：宿主机规则目录 (${target_out_dir}) 与容器内 NPM_INCLUDE_PREFIX (${probe_prefix}) 可能映射不一致，请核对容器挂载配置！"
                fi
            else
                check_ok=0
            fi
        else
            log_info "未检测到运行中的 ${runtime} 容器 '${container}'，.conf 文件已写入 ${target_out_dir}"
        fi
    elif [ "$runtime" = "native" ]; then
        if command -v nginx >/dev/null 2>&1; then
            reload_needed=1
            if nginx -t 9>&-; then
                if nginx -s reload 2>/dev/null 9>&-; then
                    log_ok "原生 Nginx 配置校验通过并已重载"
                else
                    log_warn "原生 Nginx 配置校验通过，但 nginx -s reload 失败（Nginx 服务可能未启动），.conf 文件已写入 ${target_out_dir}"
                fi
            else
                check_ok=0
            fi
        else
            log_info "未检测到 nginx 命令，.conf 文件已写入 ${target_out_dir}"
        fi
    else
        log_info "NPM 规则文件已写入 ${target_out_dir}"
    fi

    if [ "$reload_needed" -eq 1 ] && [ "$check_ok" -eq 0 ]; then
        log_err "Nginx 配置校验失败，正在自动回滚 ${target_out_dir} ..."
        if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
            log_warn "已回滚到之前的 NPM 规则文件，请检查 NPM 配置"
        else
            local saved_ngx_bak=""
            saved_ngx_bak="$(_persist_failed_npm_backup "$backup_dir" || true)"
            log_err "自动回滚 NPM 规则文件失败，备份已转存保留于 ${saved_ngx_bak:-$backup_dir}"
        fi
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

# ==================== NPM 引用清单 ====================
show_npm_cheatsheet() {
    local out_dir="" inc_prefix=""
    out_dir="$(strip_trailing_slash "$NPM_OUT_DIR")"
    inc_prefix="$(strip_trailing_slash "$NPM_INCLUDE_PREFIX")"

    # 单次扫描全部 NPM/Nginx 站点配置，获取每个 .conf 被引用的站点数量与配置文件名
    local -A ref_counts=()
    local -A ref_files=()
    local -A ref_paths_raw=()
    local -A known_geoip_confs=()
    known_geoip_confs[china.conf]=1
    known_geoip_confs[cn.conf]=1
    known_geoip_confs[allow.conf]=1
    local p_item p_short
    for p_item in "${PROVINCE_LIST[@]}"; do
        IFS='|' read -r _ _ _ p_short <<< "$p_item"
        known_geoip_confs["${p_short}.conf"]=1
    done

    local ref_tmp=""
    if ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX" 2>/dev/null)"; then
        collect_proxy_host_ref_map > "$ref_tmp" || true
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

    printf '\n%s==================== NPM 面板引用清单 ====================%s\n' "$C_CYAN" "$C_RESET"
    if [ "$ENABLE_NPM" != "yes" ]; then
        printf '%s[注意] 当前 NPM 规则开关为关闭状态，以下引用清单仅作预览；请先在菜单 3 开启 NPM 并确认生效（或主菜单选 5 同步应用）。%s\n\n' "$C_YELLOW" "$C_RESET"
    elif module_is_dirty npm; then
        printf '%s[提示] 当前 NPM 规则配置有未应用的更改，请在菜单 3 确认生效或执行 setip apply --npm 更新磁盘文件。%s\n\n' "$C_YELLOW" "$C_RESET"
    fi
    printf '在 NPM 后台 -> Proxy Hosts -> 目标域名 -> Advanced -> Custom Nginx Configuration 中粘贴:\n\n'

    printf '%s[内置全国规则]%s\n' "$C_BOLD" "$C_RESET"
    local builtin_item builtin_name builtin_desc builtin_pad
    for builtin_item in "china|   |仅允许中国大陆（不含港澳台）" "cn|      |允许中国（含港澳台）"; do
        IFS='|' read -r builtin_name builtin_pad builtin_desc <<< "$builtin_item"
        fname="${builtin_name}.conf"
        suffix=""
        if [ ! -f "${out_dir%/}/${fname}" ]; then
            suffix="${suffix} [待生成]"
            has_pending=1
        fi
        ref_n="${ref_counts[$fname]:-0}"
        if [ "$ref_n" -gt 0 ]; then
            suffix="${suffix} (已被 ${ref_n} 个站点引用)"
        fi
        printf '  include %s/%s;%s # %s%s\n' "${inc_prefix%/}" "$fname" "$builtin_pad" "$builtin_desc" "$suffix"
    done
    printf '\n'

    local r codes target has_custom=0 max_custom_len=10
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        IFS='|' read -r codes target <<< "$r"
        target="$(trim_str "${target:-}")"
        [ -z "$target" ] && continue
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
        IFS='|' read -r codes target <<< "$r"
        target="$(trim_str "${target:-}")"
        [ -z "$target" ] && continue
        if ! is_port_target "$target"; then
            if [ "$has_custom" -eq 0 ]; then
                printf '%s[自定义多省合并组]%s\n' "$C_BOLD" "$C_RESET"
                has_custom=1
            fi
            fname="${target}.conf"
            if [[ "$fname" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                known_geoip_confs[$fname]=1
            fi
            suffix=""
            if [ ! -f "${out_dir%/}/${fname}" ]; then
                suffix="${suffix} [待生成]"
                has_pending=1
            fi
            ref_n=0
            if [[ "$fname" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                ref_n="${ref_counts[$fname]:-0}"
            fi
            if [ "$ref_n" -gt 0 ]; then
                suffix="${suffix} (已被 ${ref_n} 个站点引用)"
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
        printf '%s[单省规则（已开启全 34 省生成，均使用 2 位拼音简码）]%s\n' "$C_BOLD" "$C_RESET"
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
                    suffix="${suffix} (已被 ${ref_n} 个站点引用)"
                fi
                printf '  include %s/%s;    # %s%s\n' "${inc_prefix%/}" "$fname" "$name" "$suffix"
            done
        fi
        printf '\n'
    else
        printf '%s[提示]%s 全 34 省自动生成当前为关闭状态，可在「菜单 3 -> 7」中开启。\n\n' "$C_YELLOW" "$C_RESET"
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
            printf '%s[站点引用汇总]%s\n' "$C_BOLD" "$C_RESET"
            for k in "${sorted_ref_keys[@]}"; do
                printf '  %s <- %s (共 %d 个站点)\n' "$k" "${ref_files[$k]:-}" "${ref_counts[$k]:-0}"
            done
            printf '\n'
        fi
    fi

    printf '%s[注意事项]%s\n' "$C_YELLOW" "$C_RESET"
    printf '  1. 宿主机规则目录: %s（容器内映射: %s）\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX"
    if [ "$has_pending" -eq 1 ]; then
        printf '  2. 标注 [待生成] 的规则文件尚未写入磁盘，请先在菜单 3 确认生效或在主菜单选 5（或执行 setip apply --npm）后再粘贴至 NPM。\n'
        printf '  3. 若域名套用了 Cloudflare CDN 代理，需先在 Nginx 配置 set_real_ip_from 还原真实客户端 IP，\n'
        printf '     或直接使用 Cloudflare WAF 地区规则，否则 allow/deny 匹配的是 CF 节点 IP。\n'
    else
        printf '  2. 若域名套用了 Cloudflare CDN 代理，需先在 Nginx 配置 set_real_ip_from 还原真实客户端 IP，\n'
        printf '     或直接使用 Cloudflare WAF 地区规则，否则 allow/deny 匹配的是 CF 节点 IP。\n'
    fi
    printf '==========================================================\n'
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
    if save_config; then
        _BANNER_DIRTY_VALID=0
        return 0
    fi
    log_err "保存配置文件失败: ${CONF_FILE}（请检查磁盘空间与目录权限）"
    set_last_notice err "保存配置文件失败: ${CONF_FILE}（请检查磁盘空间与目录权限）"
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

_get_cached_legacy_out() {
    _ensure_cached_legacy_out
    if [ -n "${CACHED_LEGACY_OUT:-}" ]; then
        printf '%s\n' "$CACHED_LEGACY_OUT"
        return 0
    fi
    return 1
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

_get_pf_dns_tsv() {
    [ -s "$PF_DNS_STATE" ] || return 0
    PF_DNS_FILE="$PF_DNS_STATE" python3 - <<'PY' 2>/dev/null || true
import json
import os
import re

key_re = re.compile(r"^[a-z0-9._-]+$")
try:
    with open(os.environ["PF_DNS_FILE"], "r", encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        for k, v in data.items():
            if isinstance(k, str) and isinstance(v, str):
                dk = k.strip().rstrip(".").lower()
                dv = v.replace("\r", " ").replace("\n", " ").replace("\t", " ").strip()
                if dk and dv and key_re.fullmatch(dk):
                    print(f"{dk}\t{dv}")
except Exception:
    pass
PY
}

_is_ssh_port() {
    local check_port="$1"
    _ui_warm_ssh_ports
    local ssh_ports="${CACHED_SSH_PORTS:-22}" sp
    local -a ssh_arr=()
    read -ra ssh_arr <<< "$ssh_ports"
    for sp in ${ssh_arr[@]+"${ssh_arr[@]}"}; do
        if [ "$sp" = "$check_port" ]; then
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
            if [ "$p" = "$sp" ]; then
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
    local r codes target norm_target t
    local -a toks=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        IFS='|' read -r codes target <<< "$r"
        if is_port_target "$target"; then
            norm_target="$(normalize_list_input "$target")"
            read -ra toks <<< "$norm_target"
            for t in ${toks[@]+"${toks[@]}"}; do
                if [ "$t" = "$check_port" ]; then
                    printf '%s' "$(trim_str "$codes")"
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
    local i r codes target norm_target t changed
    local -a toks=() next_toks=()
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        r="${RULES[$i]}"
        IFS='|' read -r codes target <<< "$r"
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
                RULES[$i]="${codes}|${next_toks[*]}"
            fi
        fi
    done
}

_is_local_port_listening() {
    local check_port="$1"
    if ! command -v ss >/dev/null 2>&1; then
        return 1
    fi
    ss -tulnH 2>/dev/null | awk -v p=":${check_port}" '$5 ~ (p "$") { found=1 } END { exit(found ? 0 : 1) }'
}

_is_valid_pf_label() {
    local label="${1:-}"
    [ -n "$label" ] || return 1
    case "$label" in
        *'|'*|*$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    esac
    if [[ "$label" =~ [[:cntrl:]] ]]; then
        return 1
    fi
    if [[ "$label" =~ ^[[:space:]] ]] || [[ "$label" =~ [[:space:]]$ ]]; then
        return 1
    fi
    return 0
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
            log_err "地区输入不能为空（输入 ? 查看完整 34 省列表，输入 q 取消）"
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
        fw)     label="防火墙" ;;
        pf)     label="端口转发" ;;
        npm)    label="NPM" ;;
        fw+npm) label="防火墙 + NPM" ;;
        pf+fw)  label="端口转发 + 防火墙" ;;
        fw+pf)  label="防火墙 + 端口转发" ;;
        all)    label="全部模块" ;;
        *)      label="$scope" ;;
    esac

    if ! prompt_confirm "立即生效至 ${label}？ [Y/n]: " y; then
        CONFIG_DIRTY=1
        set_last_notice info "配置已保存，可稍后在主菜单选 5 统一生效"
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
        set_last_notice ok "配置已保存并即时生效至 ${label}"
        return 0
    fi
    set_last_notice warn "配置已保存，但生效至 ${label} 时出现异常，可检查上方日志后在主菜单选 5 重试"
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

    local fw_tbl_loaded=0 pf_tbl_loaded=0
    if _nft_table_exists inet "$NFT_TABLE"; then
        fw_tbl_loaded=1
    fi
    if _nft_table_exists ip "$PF_NFT_TABLE"; then
        pf_tbl_loaded=1
    fi

    local r codes target labeled_ports
    local -a fw_items=() npm_items=() pf_items=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        IFS='|' read -r codes target <<< "$r"
        target="$(trim_str "${target:-}")"
        [ -z "$target" ] && continue
        if is_port_target "$target"; then
            labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
            fw_items+=("${labeled_ports} -> $(format_regions_display "$codes")")
        else
            npm_items+=("${target} -> $(format_regions_display "$codes")")
        fi
    done

    local pfr lport thost tport proto label
    for pfr in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        [ -z "${pfr//[[:space:]]/}" ] && continue
        IFS='|' read -r lport thost tport proto label <<< "$pfr"
        lport="$(trim_str "${lport:-}")"
        [ -z "$lport" ] && continue
        pf_items+=("${lport}/${proto} -> ${thost}:${tport} [${label:-pf_${lport}}]")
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

    local fw_badge pf_badge npm_badge rb_badge cron_badge
    if [ "$ENABLE_FW" != "yes" ]; then
        if [ "$fw_tbl_loaded" -eq 1 ]; then
            fw_badge="${C_YELLOW}◐ 待应用${C_RESET} (关闭)"
        else
            fw_badge="${C_DIM}○ 关闭${C_RESET}"
        fi
    elif [ "${#fw_items[@]}" -eq 0 ]; then
        if [ "$fw_tbl_loaded" -eq 1 ]; then
            fw_badge="${C_YELLOW}◐ 待应用${C_RESET}"
        else
            fw_badge="${C_DIM}○ 无规则${C_RESET}"
        fi
    elif [ -f "$FW_UNCONFIRMED_FILE" ]; then
        fw_badge="${C_RED}◐ 待应用${C_RESET} (上次未确认已回滚)"
    elif [ "$fw_tbl_loaded" -eq 1 ] && [ "$fw_dirty" -eq 0 ]; then
        fw_badge="${C_GREEN}● 已生效${C_RESET}"
    else
        fw_badge="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    if [ "$ENABLE_PF" != "yes" ]; then
        if [ "$pf_tbl_loaded" -eq 1 ]; then
            pf_badge="${C_YELLOW}◐ 待应用${C_RESET} (关闭)"
        else
            pf_badge="${C_DIM}○ 关闭${C_RESET}"
        fi
    elif [ "${#pf_items[@]}" -eq 0 ]; then
        if [ "$pf_tbl_loaded" -eq 1 ]; then
            pf_badge="${C_YELLOW}◐ 待应用${C_RESET}"
        else
            pf_badge="${C_DIM}○ 无规则${C_RESET}"
        fi
    elif [ "$pf_tbl_loaded" -eq 1 ] && [ "$pf_dirty" -eq 0 ]; then
        pf_badge="${C_GREEN}● 已生效${C_RESET}"
    else
        pf_badge="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    local npm_rt_disp="$NPM_RUNTIME"
    if { [ "$NPM_RUNTIME" = "docker" ] || [ "$NPM_RUNTIME" = "podman" ]; } && [ -n "${NPM_CONTAINER:-}" ]; then
        npm_rt_disp="${NPM_RUNTIME}:${NPM_CONTAINER}"
    fi

    if [ "$ENABLE_NPM" != "yes" ]; then
        npm_badge="${C_DIM}○ 关闭${C_RESET}"
    elif [ -f "${NPM_OUT_DIR%/}/china.conf" ] && [ "$npm_dirty" -eq 0 ]; then
        npm_badge="${C_GREEN}● 已生效${C_RESET} (${npm_rt_disp} -> ${NPM_OUT_DIR})"
    else
        npm_badge="${C_YELLOW}◐ 待应用${C_RESET} (${npm_rt_disp} -> ${NPM_OUT_DIR})"
    fi

    if [ "$ENABLE_SSH_ROLLBACK" = "yes" ]; then
        rb_badge="${C_GREEN}${SSH_ROLLBACK_TIMEOUT}s${C_RESET}"
    else
        rb_badge="${C_DIM}关闭${C_RESET}"
    fi

    if [ "$ENABLE_CRON" = "yes" ]; then
        cron_badge="${C_GREEN}开启${C_RESET}"
    else
        cron_badge="${C_DIM}关闭${C_RESET}"
    fi

    printf '\n%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  %ssetip v%s%s - GeoIP 地区访问限制 & 端口转发管理面板\n' "$C_BOLD" "$SETIP_VERSION" "$C_RESET"
    printf '  SSH 端口: %s%s%s%s\n' "$C_YELLOW" "$ssh_ports" "$C_RESET" "$client_disp"
    printf '%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  防火墙   : %s | IPv6: %s | 回滚: %s | 定时: %s\n' "$fw_badge" "$IPV6_MODE" "$rb_badge" "$cron_badge"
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
        if [ -f "$FW_LAST_GOOD_FILE" ]; then
            printf '  %s[!] 上次防火墙规则未确认已回滚，主菜单按 r 一键还原上次确认配置%s\n' "$C_RED" "$C_RESET"
        else
            printf '  %s[!] 上次首次配置的防火墙规则未确认已回滚，主菜单按 r 清空未确认规则%s\n' "$C_RED" "$C_RESET"
        fi
    fi

    _ensure_cached_legacy_out
    if [ -n "${CACHED_LEGACY_OUT:-}" ]; then
        local legacy_cnt=""
        legacy_cnt="$(printf '%s\n' "$CACHED_LEGACY_OUT" | wc -l | tr -d '[:space:]')"
        printf '  %s[!] 检测到 %s 项旧版残留，主菜单按 c 一键清理%s\n' "$C_YELLOW" "$legacy_cnt" "$C_RESET"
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
        if [ "$p" = "443" ]; then
            has_443=1
            break
        fi
    done
    if [ "$has_443" -eq 0 ]; then
        return 0
    fi
    log_warn "当前已开启 NPM 规则模式！在防火墙层直接限制 443 端口会覆盖 NPM 按站点的独立地区规则。"
    log_warn "推荐在「3. NPM 站点地区规则 -> 3) 一键配置 443 端口限制策略」中使用 NPM 按站点 include 模式。"
    if prompt_confirm "仍确认要将 443 端口加入防火墙全局限制规则吗？ [y/N]: " n; then
        return 0
    fi
    log_info "已取消保存含 443 端口的防火墙规则"
    return 1
}

# ==================== 1. 端口地区限制（防火墙） ====================
_menu_fw_policy() {
    while true; do
        _flush_last_notice
        printf '\n%s--- 1.5 防火墙策略设置 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) IPv6 策略 (IPV6_MODE)                   : %s\n' "$IPV6_MODE"
        printf '  2) 内网放行 (LOCAL_ALLOW)                  : %s\n' "$LOCAL_ALLOW"
        printf '  3) SSH 防锁死自动回滚 (ENABLE_SSH_ROLLBACK): %s (%ss)\n' "$ENABLE_SSH_ROLLBACK" "$SSH_ROLLBACK_TIMEOUT"
        printf '  0) 返回上一级\n'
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
                log_ok "IPv6 策略已切换为: ${IPV6_MODE}"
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
                log_ok "内网放行已切换为: ${LOCAL_ALLOW}"
                prompt_apply_modules fw || true
                ;;
            3)
                if [ "$ENABLE_SSH_ROLLBACK" = "yes" ]; then
                    printf '当前 SSH 自动回滚已开启（超时 %s 秒），请选择:\n' "$SSH_ROLLBACK_TIMEOUT"
                    printf '  1) 修改自动回滚超时秒数\n'
                    printf '  2) 关闭 SSH 防锁死自动回滚\n'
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
                                prompt_read new_timeout "请输入新的自动回滚超时秒数（15-300，直接回车保留 ${SSH_ROLLBACK_TIMEOUT}，输 q 取消）: " "$SSH_ROLLBACK_TIMEOUT" 1 || rc=$?
                                if [ "$rc" -eq 2 ]; then
                                    return 0
                                elif [ "$rc" -eq 1 ]; then
                                    set_last_notice info "已取消修改"
                                    break
                                fi
                                if [[ "$new_timeout" =~ ^[1-9][0-9]{1,2}$ ]] && [ "$new_timeout" -ge 15 ] && [ "$new_timeout" -le 300 ]; then
                                    SSH_ROLLBACK_TIMEOUT="$new_timeout"
                                    if _ui_save_config; then
                                        set_last_notice ok "已更新 SSH 自动回滚超时秒数为: ${SSH_ROLLBACK_TIMEOUT} 秒"
                                    else
                                        SSH_ROLLBACK_TIMEOUT="$prev_timeout"
                                    fi
                                    break
                                fi
                                log_err "超时秒数需在 15-300 之间"
                            done
                            ;;
                        2)
                            ENABLE_SSH_ROLLBACK="no"
                            if _ui_save_config; then
                                set_last_notice ok "已关闭 SSH 防锁死自动回滚"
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
                        prompt_read new_timeout "请输入自动回滚超时秒数（15-300，直接回车默认 ${SSH_ROLLBACK_TIMEOUT}，输 q 取消）: " "$SSH_ROLLBACK_TIMEOUT" 1 || rc=$?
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
                                set_last_notice ok "已开启 SSH 防锁死自动回滚（${SSH_ROLLBACK_TIMEOUT} 秒）"
                            else
                                SSH_ROLLBACK_TIMEOUT="$prev_timeout"
                                ENABLE_SSH_ROLLBACK="no"
                            fi
                            break
                        fi
                        log_err "超时秒数需在 15-300 之间"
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
        printf '\n%s--- 1. 端口地区限制（防火墙） ---%s\n' "$C_CYAN" "$C_RESET"
        printf '防火墙总开关: %s | 检测到 SSH 端口: %s%s%s\n' "$ENABLE_FW" "$C_YELLOW" "$ssh_ports" "$C_RESET"
        printf '%s提示: 防火墙默认放行（policy accept），仅限制下列已配置端口，未配置的应用与 Docker 端口绝不拦截。%s\n' "$C_DIM" "$C_RESET"

        local -a fw_indices=()
        local i r codes target labeled_ports
        for ((i = 0; i < ${#RULES[@]}; i++)); do
            r="${RULES[$i]}"
            [ -z "${r//[[:space:]]/}" ] && continue
            IFS='|' read -r codes target <<< "$r"
            if is_port_target "$target"; then
                fw_indices+=("$i")
                labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
                printf '  [%d] 端口: %-22s -> %s\n' "${#fw_indices[@]}" "$labeled_ports" "$(format_regions_display "$codes")"
            fi
        done
        if [ "${#fw_indices[@]}" -eq 0 ]; then
            printf '  （暂无端口防火墙规则）\n'
        fi

        printf '\n  1) 添加端口限制规则\n'
        printf '  2) 修改已有端口规则\n'
        printf '  3) 删除端口规则\n'
        printf '  4) 切换防火墙总开关 (当前: %s)\n' "$ENABLE_FW"
        printf '  5) 防火墙策略设置（IPv6: %s / 内网放行: %s / SSH 回滚: %s %ss）\n' "$IPV6_MODE" "$LOCAL_ALLOW" "$ENABLE_SSH_ROLLBACK" "$SSH_ROLLBACK_TIMEOUT"
        printf '  0) 返回主菜单\n'
        local act="" rc=0
        prompt_read act "请选择 [0-5]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi

        case "$act" in
            1)
                local primary_ssh="${ssh_ports%% *}"
                local port_prompt="" port_default=""
                if ! port_exists_in_rules "$primary_ssh"; then
                    port_default="$primary_ssh"
                    port_prompt="请输入要限制的端口（直接回车快选 SSH 端口 ${primary_ssh}，多端口用空格或逗号分隔，输 q 取消）: "
                else
                    port_default=""
                    port_prompt="请输入要限制的端口（多端口用空格或逗号分隔，例如 8096 或 80,443，输 q 取消）: "
                fi

                local p_input="" cancelled=0
                local -a p_toks=() p_clean=()
                local -A p_seen=()
                local pt dup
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
                        log_err "端口格式无效（请输入 1-65535 之间的数字，多端口用空格或逗号分隔）"
                        continue
                    fi
                    p_toks=()
                    p_clean=()
                    p_seen=()
                    dup=0
                    read -ra p_toks <<< "$p_input"
                    for pt in "${p_toks[@]}"; do
                        if [ -n "${p_seen[$pt]:-}" ] || port_exists_in_rules "$pt"; then
                            log_err "端口冲突：端口 ${pt} 已存在或重复输入"
                            dup=1
                            break
                        fi
                        p_seen[$pt]=1
                        p_clean+=("$pt")
                    done
                    if [ "$dup" -eq 0 ]; then
                        break
                    fi
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消添加端口规则"
                    continue
                fi

                local parsed=""
                rc=0
                _prompt_regions_input parsed "请输入允许访问的地区（如 gx / 广西 / 20,17,19 / china，输 ? 看全表，q 取消）: " || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消添加端口规则"
                    continue
                fi

                if ! confirm_fw_443_with_npm "${p_clean[*]}"; then
                    set_last_notice info "已取消保存含 443 端口的防火墙规则"
                    continue
                fi

                local -a prev_rules_add=("${RULES[@]+"${RULES[@]}"}")
                local prev_fw_add="$ENABLE_FW"
                RULES+=("${parsed}|${p_clean[*]}")
                ENABLE_FW="yes"
                if ! _ui_save_config; then
                    RULES=("${prev_rules_add[@]+"${prev_rules_add[@]}"}")
                    ENABLE_FW="$prev_fw_add"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已添加端口规则: ${p_clean[*]} -> $(format_regions_display "$parsed")"
                prompt_apply_modules fw || true
                ;;
            2)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "当前没有可修改的端口规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "请输入要修改的规则编号 [1-${#fw_indices[@]}] (输 q 取消): " "${#fw_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi
                local real_idx="${fw_indices[$((10#$sel - 1))]}"
                IFS='|' read -r codes target <<< "${RULES[$real_idx]}"

                local new_ports="" cancelled=0
                local -a np_toks=() np_clean=()
                local -A np_seen=()
                local pt dup
                while true; do
                    rc=0
                    prompt_read new_ports "新端口（直接回车保留当前 ${target}，支持空格或逗号分隔，输 q 取消）: " "$target" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    new_ports="$(normalize_list_input "$new_ports")"
                    if ! is_port_target "$new_ports"; then
                        log_err "端口格式无效（请输入 1-65535 之间的数字）"
                        continue
                    fi
                    np_toks=()
                    np_clean=()
                    np_seen=()
                    dup=0
                    read -ra np_toks <<< "$new_ports"
                    for pt in "${np_toks[@]}"; do
                        if [ -n "${np_seen[$pt]:-}" ] || port_exists_in_rules "$pt" "$real_idx"; then
                            log_err "端口冲突：端口 ${pt} 已被其他规则占用或重复输入"
                            dup=1
                            break
                        fi
                        np_seen[$pt]=1
                        np_clean+=("$pt")
                    done
                    if [ "$dup" -eq 0 ]; then
                        break
                    fi
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi

                local parsed=""
                rc=0
                _prompt_regions_input parsed "新地区（直接回车保留当前 $(format_regions_display "$codes")，输 ? 看全表，q 取消）: " "$codes" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi

                if ! confirm_fw_443_with_npm "${np_clean[*]}"; then
                    set_last_notice info "已取消保存含 443 端口的防火墙规则"
                    continue
                fi

                local prev_rule_edit="${RULES[$real_idx]}"
                RULES[$real_idx]="${parsed}|${np_clean[*]}"
                if ! _ui_save_config; then
                    RULES[$real_idx]="$prev_rule_edit"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已修改规则: ${np_clean[*]} -> $(format_regions_display "$parsed")"
                prompt_apply_modules fw || true
                ;;
            3)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "当前没有可删除的端口规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "请输入要删除的规则编号 [1-${#fw_indices[@]}] (输 q 取消): " "${#fw_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消删除"
                    continue
                fi
                local real_idx="${fw_indices[$((10#$sel - 1))]}"
                IFS='|' read -r codes target <<< "${RULES[$real_idx]}"
                labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
                printf '即将删除防火墙规则: %s -> %s\n' "$labeled_ports" "$(format_regions_display "$codes")"
                if ! prompt_confirm "确认删除此端口规则吗？ [y/N]: " n; then
                    set_last_notice info "已取消删除"
                    continue
                fi

                local -a prev_rules_del=("${RULES[@]+"${RULES[@]}"}")
                local -a next_rules=()
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    [ "$i" -eq "$real_idx" ] && continue
                    next_rules+=("${RULES[$i]}")
                done
                RULES=()
                if [ "${#next_rules[@]}" -gt 0 ]; then
                    RULES=("${next_rules[@]}")
                fi
                if ! _ui_save_config; then
                    RULES=("${prev_rules_del[@]+"${prev_rules_del[@]}"}")
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已删除端口规则: ${labeled_ports}"
                prompt_apply_modules fw || true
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
                log_ok "防火墙总开关已切换为: ${ENABLE_FW}"
                prompt_apply_modules fw || true
                ;;
            5)
                _menu_fw_policy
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

# ==================== 2. 端口转发加速（Emby 等） ====================
_probe_pf_domain_interactive() {
    local host="$1"
    if is_ipv4_addr "$host"; then
        return 0
    fi
    local probe_out="" probe_rc=0 p_status="" p_val="" p_cnt=""
    probe_out="$(probe_pf_host_dns "$host" 2>/dev/null)" || probe_rc=$?
    IFS='|' read -r p_status p_val p_cnt <<< "$probe_out"
    if [ "$probe_rc" -eq 0 ] && [ "$p_status" = "OK" ] && [ -n "$p_val" ]; then
        if [[ "${p_cnt:-1}" =~ ^[0-9]+$ ]] && [ "${p_cnt:-1}" -gt 1 ]; then
            log_ok "DNS 试解析成功: ${host} -> ${p_val}（共 ${p_cnt} 条 A 记录，默认取首个）"
        else
            log_ok "DNS 试解析成功: ${host} -> ${p_val}"
        fi
        return 0
    fi
    local err_reason="${p_val:-${probe_out:-DNS 解析超时或无可用 IPv4 A 记录}}"
    log_warn "域名 ${host} DNS 试解析失败: ${err_reason}"
    if prompt_confirm "仍要保留该域名并继续保存吗？ [y/N]: " n; then
        return 0
    fi
    return 1
}

menu_manage_pf() {
    local -A pf_dns_map=()
    while true; do
        _flush_last_notice
        printf '\n%s--- 2. 端口转发加速（支持 Emby 等 TCP/UDP 与域名目标） ---%s\n' "$C_CYAN" "$C_RESET"
        printf '端口转发总开关: %s | 域名 DNS 自动刷新: %s (每 5 分钟)\n' "$ENABLE_PF" "$PF_DNS_CRON"

        pf_dns_map=()
        local dns_tsv="" dk dv
        if [ "${#PF_RULES[@]}" -gt 0 ] && [ -s "$PF_DNS_STATE" ]; then
            dns_tsv="$(_get_pf_dns_tsv)"
            if [ -n "$dns_tsv" ]; then
                while IFS=$'\t' read -r dk dv; do
                    if [ -n "$dk" ] && [ -n "$dv" ] && [[ "$dk" =~ ^[a-z0-9._-]+$ ]]; then
                        pf_dns_map[$dk]="$dv"
                    fi
                done <<< "$dns_tsv"
            fi
        fi

        local i pfr_entry lport thost tport proto label geo_disp geo_tag host_disp dom_key
        if [ "${#PF_RULES[@]}" -eq 0 ]; then
            printf '  （暂无端口转发规则）\n'
        else
            for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                pfr_entry="${PF_RULES[$i]}"
                [ -z "${pfr_entry//[[:space:]]/}" ] && continue
                IFS='|' read -r lport thost tport proto label <<< "$pfr_entry"
                lport="$(trim_str "${lport:-}")"
                [ -z "$lport" ] && continue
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
                    geo_tag="${C_GREEN}地区限制: ${geo_disp}${C_RESET}"
                else
                    geo_tag="${C_DIM}未限地区${C_RESET}"
                fi
                printf '  [%d] %s/%-4s -> %s [%s] | %s\n' "$((i + 1))" "$lport" "$proto" "$host_disp" "${label:-pf_${lport}}" "$geo_tag"
            done
        fi

        printf '\n  1) 添加端口转发规则（如 Emby 加速转发）\n'
        printf '  2) 修改端口转发规则\n'
        printf '  3) 删除端口转发规则\n'
        printf '  4) 管理转发端口的地区限制\n'
        printf '  5) 切换端口转发总开关 (当前: %s)\n' "$ENABLE_PF"
        printf '  6) 立即刷新域名转发 DNS 解析 (pf-refresh)\n'
        printf '  7) 切换域名转发 5 分钟 DNS 自动刷新 (当前: %s)\n' "$PF_DNS_CRON"
        printf '  0) 返回主菜单\n'
        local act="" rc=0
        prompt_read act "请选择 [0-7]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi

        case "$act" in
            1)
                local in_lport="" in_host="" in_tport="" in_proto_sel="" in_proto="tcp" in_label=""
                local cancelled=0

                # 1) 监听端口
                while true; do
                    rc=0
                    prompt_read in_lport "1) 请输入本机监听端口 (1-65535，例如 8096，输 q 取消): " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_port "$in_lport"; then
                        log_err "监听端口无效（请输入 1-65535 之间的整数）"
                        continue
                    fi
                    if _is_ssh_port "$in_lport"; then
                        log_err "禁止转发当前 SSH 端口 (${in_lport})，避免导致 SSH 失联！"
                        continue
                    fi
                    if pf_port_proto_exists "$in_lport" "tcp" && pf_port_proto_exists "$in_lport" "udp"; then
                        log_err "端口冲突：监听端口 ${in_lport} 的 TCP 与 UDP 均已被占用"
                        continue
                    fi
                    if pf_port_exists "$in_lport"; then
                        log_info "提示：监听端口 ${in_lport} 已有部分协议转发规则，稍后请选择未冲突的协议"
                    fi
                    if _is_local_port_listening "$in_lport"; then
                        log_warn "检测到本机已有服务正在监听端口 ${in_lport}，设置 DNAT 转发将拦截到达该端口的外部流量！"
                        if ! prompt_confirm "仍确认要继续添加端口 ${in_lport} 的转发规则吗？ [y/N]: " n; then
                            continue
                        fi
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消添加端口转发"
                    continue
                fi

                # 2) 目标主机 + 域名 DNS 试解析
                while true; do
                    rc=0
                    prompt_read in_host "2) 请输入目标服务器 IPv4 或域名（如 emby.example.com 或 1.2.3.4，输 q 取消）: " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_pf_host "$in_host"; then
                        log_err "目标地址无效（请输入合法 IPv4 或域名，不允许 127.0.0.0/8 与 0.0.0.0）"
                        continue
                    fi
                    if ! _probe_pf_domain_interactive "$in_host"; then
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消添加端口转发"
                    continue
                fi

                # 3) 目标端口
                while true; do
                    rc=0
                    prompt_read in_tport "3) 请输入目标端口 [1-65535，直接回车默认 ${in_lport}，输 q 取消]: " "$in_lport" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_port "$in_tport"; then
                        log_err "目标端口无效（请输入 1-65535 之间的整数）"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消添加端口转发"
                    continue
                fi

                # 4) 协议 + 分协议冲突校验
                while true; do
                    rc=0
                    prompt_read in_proto_sel "4) 请选择协议 [1=TCP(默认) 2=UDP 3=TCP+UDP] (输 q 取消): " "1" 1 || rc=$?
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
                            log_err "协议选择无效（请输入 1 / 2 / 3）"
                            continue
                            ;;
                    esac
                    if pf_port_proto_exists "$in_lport" "$in_proto"; then
                        log_err "协议冲突：监听端口 ${in_lport}/${in_proto} 与已有转发规则冲突，请改选其他协议"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消添加端口转发"
                    continue
                fi

                # 5) 备注名（支持中文）
                while true; do
                    rc=0
                    prompt_read in_label "5) 请输入备注名（支持中文/字母/数字，禁用 |，直接回车默认 pf_${in_lport}，输 q 取消）: " "pf_${in_lport}" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! _is_valid_pf_label "$in_label"; then
                        log_err "备注名不能包含 | 或控制字符，且不能有首尾空白"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消添加端口转发"
                    continue
                fi

                local -a prev_pf_add=("${PF_RULES[@]+"${PF_RULES[@]}"}")
                local prev_enable_pf_add="$ENABLE_PF"
                PF_RULES+=("${in_lport}|${in_host}|${in_tport}|${in_proto}|${in_label}")
                ENABLE_PF="yes"
                if ! _ui_save_config; then
                    PF_RULES=("${prev_pf_add[@]+"${prev_pf_add[@]}"}")
                    ENABLE_PF="$prev_enable_pf_add"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已添加端口转发规则: ${in_lport}/${in_proto} -> ${in_host}:${in_tport} [${in_label}]"

                # 6) 联动地区限制
                local linked_fw=0
                if ! port_exists_in_rules "$in_lport"; then
                    if prompt_confirm "是否同时限制转发端口 ${in_lport} 的访问地区？ [y/N]: " n; then
                        local parsed=""
                        rc=0
                        _prompt_regions_input parsed "请输入允许访问转发端口 ${in_lport} 的地区（如 gx / 20,17,19 / china，输 ? 看全表，q 取消）: " || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 0 ]; then
                            if confirm_fw_443_with_npm "$in_lport"; then
                                local -a prev_fw_link=("${RULES[@]+"${RULES[@]}"}")
                                local prev_en_fw_link="$ENABLE_FW"
                                RULES+=("${parsed}|${in_lport}")
                                ENABLE_FW="yes"
                                if _ui_save_config; then
                                    CONFIG_DIRTY=1
                                    linked_fw=1
                                    log_ok "已联动添加地区限制: 端口 ${in_lport} -> $(format_regions_display "$parsed")"
                                else
                                    RULES=("${prev_fw_link[@]+"${prev_fw_link[@]}"}")
                                    ENABLE_FW="$prev_en_fw_link"
                                fi
                            fi
                        fi
                    fi
                fi

                # 7) 统一原地生效
                if [ "$linked_fw" -eq 1 ]; then
                    prompt_apply_modules "pf+fw" || true
                else
                    prompt_apply_modules "pf" || true
                fi
                ;;
            2)
                if [ "${#PF_RULES[@]}" -eq 0 ]; then
                    set_last_notice warn "当前没有可修改的端口转发规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "请输入要修改的转发规则编号 [1-${#PF_RULES[@]}] (输 q 取消): " "${#PF_RULES[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi
                local real_idx=$((10#$sel - 1))
                IFS='|' read -r lport thost tport proto label <<< "${PF_RULES[$real_idx]}"

                local new_lport="" new_host="" new_tport="" new_proto_sel="" new_proto="$proto" new_label=""
                local cancelled=0

                while true; do
                    rc=0
                    prompt_read new_lport "1) 新监听端口（直接回车保留 ${lport}，输 q 取消）: " "$lport" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_port "$new_lport"; then
                        log_err "监听端口无效（请输入 1-65535 之间的整数）"
                        continue
                    fi
                    if _is_ssh_port "$new_lport"; then
                        log_err "禁止转发当前 SSH 端口 (${new_lport})"
                        continue
                    fi
                    if pf_port_proto_exists "$new_lport" "tcp" "$real_idx" && pf_port_proto_exists "$new_lport" "udp" "$real_idx"; then
                        log_err "端口冲突：监听端口 ${new_lport} 的 TCP 与 UDP 均已被其他转发规则占用"
                        continue
                    fi
                    if [ "$new_lport" != "$lport" ] && _is_local_port_listening "$new_lport"; then
                        log_warn "检测到本机已有服务监听端口 ${new_lport}！"
                        if ! prompt_confirm "仍确认修改为该端口吗？ [y/N]: " n; then
                            continue
                        fi
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read new_host "2) 新目标地址（直接回车保留 ${thost}，输 q 取消）: " "$thost" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_pf_host "$new_host"; then
                        log_err "目标地址无效（请输入合法 IPv4 或域名，不允许 127.0.0.0/8 与 0.0.0.0）"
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
                    set_last_notice info "已取消修改"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read new_tport "3) 新目标端口（直接回车保留 ${tport}，输 q 取消）: " "$tport" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_port "$new_tport"; then
                        log_err "目标端口无效（请输入 1-65535 之间的整数）"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read new_proto_sel "4) 新协议 [1=TCP 2=UDP 3=TCP+UDP]（直接回车保留 ${proto}，输 q 取消）: " "$proto" 1 || rc=$?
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
                            log_err "协议选择无效（请输入 1 / 2 / 3）"
                            continue
                            ;;
                    esac
                    if pf_port_proto_exists "$new_lport" "$new_proto" "$real_idx"; then
                        log_err "协议冲突：监听端口 ${new_lport}/${new_proto} 已被其他转发规则占用"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi

                local def_label="${label:-pf_${new_lport}}"
                if [ "$label" = "pf_${lport}" ]; then
                    def_label="pf_${new_lport}"
                fi
                while true; do
                    rc=0
                    prompt_read new_label "5) 新备注名（支持中文，禁用 |，直接回车保留 ${def_label}，输 q 取消）: " "$def_label" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! _is_valid_pf_label "$new_label"; then
                        log_err "备注名不能包含 | 或控制字符，且不能有首尾空白"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi

                local prev_pf_edit="${PF_RULES[$real_idx]}"
                PF_RULES[$real_idx]="${new_lport}|${new_host}|${new_tport}|${new_proto}|${new_label}"
                if ! _ui_save_config; then
                    PF_RULES[$real_idx]="$prev_pf_edit"
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已修改转发规则: ${new_lport}/${new_proto} -> ${new_host}:${new_tport} [${new_label}]"

                local fw_touched=0
                if [ "$new_lport" != "$lport" ] && port_exists_in_rules "$lport"; then
                    if port_exists_in_rules "$new_lport"; then
                        log_warn "新端口 ${new_lport} 已有独立的地区限制规则，原端口 ${lport} 的地区限制已保留（如需调整请前往菜单 1）"
                    elif pf_port_exists "$lport"; then
                        local orig_codes=""
                        orig_codes="$(_get_port_geoip_codes "$lport" || true)"
                        if [ -n "$orig_codes" ] && prompt_confirm "检测到原端口 ${lport} 仍有其他协议转发规则且配置了地区限制，是否为新端口 ${new_lport} 同步复制相同的地区限制（保留原端口 ${lport} 限制不变）？ [Y/n]: " y; then
                            if confirm_fw_443_with_npm "$new_lport"; then
                                local -a prev_fw_copy=("${RULES[@]+"${RULES[@]}"}")
                                RULES+=("${orig_codes}|${new_lport}")
                                if _ui_save_config; then
                                    fw_touched=1
                                    log_ok "已为新端口 ${new_lport} 同步添加地区限制（原端口 ${lport} 地区限制已保留）"
                                else
                                    RULES=("${prev_fw_copy[@]+"${prev_fw_copy[@]}"}")
                                fi
                            fi
                        fi
                    else
                        if prompt_confirm "检测到原端口 ${lport} 配置了地区限制规则，是否同步迁移至新端口 ${new_lport}？ [Y/n]: " y; then
                            if confirm_fw_443_with_npm "$new_lport"; then
                                local -a prev_fw_mig=("${RULES[@]+"${RULES[@]}"}")
                                _replace_port_in_fw_rules "$lport" "$new_lport"
                                if _ui_save_config; then
                                    fw_touched=1
                                    log_ok "已将地区限制规则从端口 ${lport} 迁移至端口 ${new_lport}"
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
                if [ "${#PF_RULES[@]}" -eq 0 ]; then
                    set_last_notice warn "当前没有可删除的端口转发规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "请输入要删除的转发规则编号 [1-${#PF_RULES[@]}] (输 q 取消): " "${#PF_RULES[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消删除"
                    continue
                fi
                local real_idx=$((10#$sel - 1))
                local del_lport="" del_thost="" del_tport="" del_proto="" del_label=""
                IFS='|' read -r del_lport del_thost del_tport del_proto del_label <<< "${PF_RULES[$real_idx]}"
                printf '即将删除端口转发规则: %s/%s -> %s:%s [%s]\n' "$del_lport" "$del_proto" "$del_thost" "$del_tport" "${del_label:-pf_${del_lport}}"
                if ! prompt_confirm "确认删除此端口转发规则吗？ [y/N]: " n; then
                    set_last_notice info "已取消删除"
                    continue
                fi

                local -a prev_pf_del=("${PF_RULES[@]+"${PF_RULES[@]}"}")
                local -a next_pf=()
                for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                    [ "$i" -eq "$real_idx" ] && continue
                    next_pf+=("${PF_RULES[$i]}")
                done
                PF_RULES=()
                if [ "${#next_pf[@]}" -gt 0 ]; then
                    PF_RULES=("${next_pf[@]}")
                fi
                if ! _ui_save_config; then
                    PF_RULES=("${prev_pf_del[@]+"${prev_pf_del[@]}"}")
                    continue
                fi
                CONFIG_DIRTY=1
                log_ok "已删除端口 ${del_lport}/${del_proto} 的转发规则"

                local fw_touched=0
                if port_exists_in_rules "$del_lport" && ! pf_port_exists "$del_lport"; then
                    if prompt_confirm "检测到端口 ${del_lport} 同时配置了地区限制规则，是否一并移除该端口的地区限制？ [y/N]: " n; then
                        local -a prev_fw_rm=("${RULES[@]+"${RULES[@]}"}")
                        remove_port_from_fw_rules "$del_lport" || true
                        if _ui_save_config; then
                            fw_touched=1
                            log_ok "已同步删除端口 ${del_lport} 的地区限制规则"
                        else
                            RULES=("${prev_fw_rm[@]+"${prev_fw_rm[@]}"}")
                        fi
                    fi
                fi

                if [ "$fw_touched" -eq 1 ]; then
                    prompt_apply_modules "pf+fw" || true
                else
                    prompt_apply_modules "pf" || true
                fi
                ;;
            4)
                if [ "${#PF_RULES[@]}" -eq 0 ]; then
                    set_last_notice warn "当前没有端口转发规则，请先添加转发规则"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "请选择要管理地区限制的转发规则编号 [1-${#PF_RULES[@]}] (输 q 取消): " "${#PF_RULES[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消"
                    continue
                fi
                local real_idx=$((10#$sel - 1))
                local target_lport="" cur_geo="" same_port_cnt=0 chk_lp=""
                IFS='|' read -r target_lport _ _ _ _ <<< "${PF_RULES[$real_idx]}"
                target_lport="$(trim_str "$target_lport")"
                for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                    [ -z "${PF_RULES[$i]//[[:space:]]/}" ] && continue
                    IFS='|' read -r chk_lp _ <<< "${PF_RULES[$i]}"
                    if [ "$(trim_str "$chk_lp")" = "$target_lport" ]; then
                        same_port_cnt=$((same_port_cnt + 1))
                    fi
                done
                if [ "$same_port_cnt" -gt 1 ]; then
                    log_info "提示: 监听端口 ${target_lport} 下共有 ${same_port_cnt} 条分协议转发规则；防火墙地区限制按端口号（TCP+UDP）生效，将同时作用于该端口的全部转发规则。"
                fi

                if cur_geo="$(_get_port_geoip_display "$target_lport")"; then
                    printf '端口 %s 当前地区限制: %s\n' "$target_lport" "$cur_geo"
                    printf '  1) 修改允许访问的地区\n'
                    printf '  2) 移除该端口的地区限制\n'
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
                            _prompt_regions_input parsed "请输入端口 ${target_lport} 新的允许访问地区（输 ? 看全表，q 取消）: " || rc=$?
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
                            RULES+=("${parsed}|${target_lport}")
                            ENABLE_FW="yes"
                            if ! _ui_save_config; then
                                RULES=("${prev_fw_g1[@]+"${prev_fw_g1[@]}"}")
                                ENABLE_FW="$prev_en_fw_g1"
                                continue
                            fi
                            CONFIG_DIRTY=1
                            log_ok "已更新转发端口 ${target_lport} 的地区限制: $(format_regions_display "$parsed")"
                            prompt_apply_modules fw || true
                            ;;
                        2)
                            if ! prompt_confirm "确认移除转发端口 ${target_lport} 的地区限制吗？ [y/N]: " n; then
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
                            log_ok "已移除转发端口 ${target_lport} 的地区限制"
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
                    _prompt_regions_input parsed "请输入允许访问转发端口 ${target_lport} 的地区（如 gx / 20,17,19 / china，输 ? 看全表，q 取消）: " || rc=$?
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
                    RULES+=("${parsed}|${target_lport}")
                    ENABLE_FW="yes"
                    if ! _ui_save_config; then
                        RULES=("${prev_fw_ga[@]+"${prev_fw_ga[@]}"}")
                        ENABLE_FW="$prev_en_fw_ga"
                        continue
                    fi
                    CONFIG_DIRTY=1
                    log_ok "已为转发端口 ${target_lport} 添加地区限制: $(format_regions_display "$parsed")"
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
                log_ok "端口转发总开关已切换为: ${ENABLE_PF}"
                prompt_apply_modules pf || true
                ;;
            6)
                refresh_pf_dns || true
                pause_if_tty
                ;;
            7)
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
                    set_last_notice ok "域名转发 5 分钟 DNS 自动刷新已切换为: ${PF_DNS_CRON}"
                else
                    PF_DNS_CRON="$prev_pf_cron"
                    save_config || true
                    set_last_notice err "同步 crontab 失败，已回滚 PF_DNS_CRON 为: ${PF_DNS_CRON}"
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

# ==================== 3. NPM 站点地区规则 ====================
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
        printf '\n%s--- 3. NPM 站点地区规则 ---%s\n' "$C_CYAN" "$C_RESET"
        printf 'NPM 总开关 : %s | 运行方式: %s | 容器: %s | 全 34 省: %s\n' "$ENABLE_NPM" "$NPM_RUNTIME" "$ct_disp" "$NPM_ALL_PROVINCES"
        printf '规则目录   : %s (引用前缀: %s)\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX"
        if port_exists_in_rules "443"; then
            printf '443 策略   : %s防火墙全局限制 443%s\n' "$C_YELLOW" "$C_RESET"
        else
            printf '443 策略   : %sNPM 按站点 include 模式（防火墙不拦截 443）%s\n' "$C_GREEN" "$C_RESET"
        fi

        local -a npm_indices=()
        local i r codes target
        for ((i = 0; i < ${#RULES[@]}; i++)); do
            r="${RULES[$i]}"
            [ -z "${r//[[:space:]]/}" ] && continue
            IFS='|' read -r codes target <<< "$r"
            target="$(trim_str "${target:-}")"
            [ -z "$target" ] && continue
            if ! is_port_target "$target"; then
                npm_indices+=("$i")
                printf '  [%d] %s.conf -> %s\n' "${#npm_indices[@]}" "$target" "$(format_regions_display "$codes")"
            fi
        done
        if [ "${#npm_indices[@]}" -eq 0 ]; then
            printf '  （暂无自定义多省合并组）\n'
        fi

        printf '\n  1) 切换 NPM 规则总开关 (当前: %s)\n' "$ENABLE_NPM"
        printf '  2) 自动检测 NPM 安装方式与目录（或手动修改）\n'
        printf '  3) 一键配置 443 端口限制策略（NPM 按站点 vs 防火墙全局）\n'
        printf '  4) 添加/修改 NPM 多省合并自定义组\n'
        printf '  5) 删除 NPM 自定义组\n'
        printf '  6) 查看 NPM 引用清单与站点引用\n'
        printf '  7) 切换全 34 省 NPM 规则生成 (当前: %s)\n' "$NPM_ALL_PROVINCES"
        printf '  0) 返回主菜单\n'
        local act="" rc=0
        prompt_read act "请选择 [0-7]: " "" 0 || rc=$?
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
                    set_last_notice ok "NPM 规则总开关已关闭（已有 .conf 文件已保留，避免影响正在引用的站点）"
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
                            log_info "自动检测到 NPM 环境: ${DETECTED_NPM_RUNTIME}${DETECTED_NPM_CONTAINER:+:${DETECTED_NPM_CONTAINER}} -> ${DETECTED_NPM_OUT_DIR} (前缀: ${det_pre})"
                            if prompt_confirm "检测到的 NPM 环境与当前配置 (${NPM_RUNTIME}${NPM_CONTAINER:+:${NPM_CONTAINER}} -> ${NPM_OUT_DIR}, 前缀: ${NPM_INCLUDE_PREFIX}) 不同，是否采用检测结果？ [Y/n]: " y; then
                                NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
                                NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
                                NPM_OUT_DIR="$DETECTED_NPM_OUT_DIR"
                                NPM_INCLUDE_PREFIX="$det_pre"
                                log_ok "已更新为检测到的 NPM 路径配置"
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
                    log_ok "NPM 规则总开关已切换为: yes"
                    prompt_apply_modules npm || true
                fi
                ;;
            2)
                print_npm_detection
                if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
                    if prompt_confirm "是否采用以上自动检测结果？ [Y/n]: " y; then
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
                        log_ok "已保存自动检测到的 NPM 配置"
                        prompt_apply_modules npm || true
                        continue
                    fi
                fi

                local new_rt="$NPM_RUNTIME" new_ct="$NPM_CONTAINER" new_dir="$NPM_OUT_DIR" new_pre="$NPM_INCLUDE_PREFIX"
                local in_rt="" in_ct="" in_dir="" in_pre="" cand_dir="" cand_pre="" cancelled=0

                while true; do
                    rc=0
                    prompt_read in_rt "手动设置运行方式 [docker/podman/native/auto] (直接回车保留 ${NPM_RUNTIME}，输 q 取消): " "$NPM_RUNTIME" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    in_rt="${in_rt,,}"
                    if ! validate_npm_runtime "$in_rt"; then
                        log_err "运行方式无效: '${in_rt}'（仅支持 auto / docker / podman / native）"
                        continue
                    fi
                    new_rt="$in_rt"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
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
                        prompt_read in_ct "容器名称 (直接回车使用 ${def_ct:-无}，输 q 取消): " "$def_ct" 1 || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            cancelled=1
                            break
                        fi
                        if [ -n "$in_ct" ]; then
                            if ! validate_npm_container "$in_ct" "$new_rt"; then
                                log_err "容器名称无效: '${in_ct}'（需以字母/数字开头，仅允许字母、数字、点、下划线、横杠）"
                                continue
                            fi
                            new_ct="$in_ct"
                        elif [ "$new_rt" = "docker" ] || [ "$new_rt" = "podman" ]; then
                            log_err "${new_rt} 模式需要合法的容器名称"
                            continue
                        fi
                        break
                    done
                    if [ "$cancelled" -eq 1 ]; then
                        set_last_notice info "已取消修改"
                        continue
                    fi
                fi

                while true; do
                    rc=0
                    prompt_read in_dir "宿主机规则输出目录 (直接回车保留 ${NPM_OUT_DIR}，输 q 取消): " "$NPM_OUT_DIR" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    cand_dir="$(strip_trailing_slash "$in_dir")"
                    if ! validate_npm_out_dir "$cand_dir"; then
                        log_err "规则输出目录无效或属于受保护的站点配置目录: '${cand_dir}'（请使用独立子目录，如 /opt/npm/data/geoip 或 /etc/nginx/geoip）"
                        continue
                    fi
                    new_dir="$cand_dir"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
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
                    prompt_read in_pre "Nginx include 前缀 (直接回车使用 ${def_pre}，输 q 取消): " "$def_pre" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    cand_pre="$(strip_trailing_slash "$in_pre")"
                    if ! validate_include_prefix "$cand_pre"; then
                        log_err "Nginx include 前缀无效: '${cand_pre}'（须以 / 开头，不含空白、引号、分号或 ..）"
                        continue
                    fi
                    new_pre="$cand_pre"
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消修改"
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
                log_ok "NPM 路径配置已保存并启用 NPM 规则"
                prompt_apply_modules npm || true
                ;;
            3)
                printf '\n选择 443 端口限制策略:\n'
                printf '  1) NPM 按站点 include 模式（推荐：从防火墙移除 443，交由 NPM 域名单独 include）\n'
                printf '  2) 防火墙全局 443 限制模式（在 nftables 层面限制所有 443 流量）\n'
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
                        log_ok "已切换为 NPM 按站点 include 模式（防火墙已移除 443 限制）"
                        if [ "$had_443" -eq 1 ]; then
                            prompt_apply_modules "fw+npm" || true
                        else
                            prompt_apply_modules "npm" || true
                        fi
                        ;;
                    2)
                        local p443=""
                        rc=0
                        _prompt_regions_input p443 "请输入允许访问 443 端口的地区（例如 china 或 gx,hb，输 ? 看全表，q 取消）: " || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            set_last_notice info "已取消"
                            continue
                        fi
                        local -a prev_rules_443b=("${RULES[@]+"${RULES[@]}"}")
                        local prev_en_fw_443b="$ENABLE_FW"
                        remove_port_from_fw_rules "443" || true
                        RULES+=("${p443}|443")
                        ENABLE_FW="yes"
                        if ! _ui_save_config; then
                            RULES=("${prev_rules_443b[@]+"${prev_rules_443b[@]}"}")
                            ENABLE_FW="$prev_en_fw_443b"
                            continue
                        fi
                        CONFIG_DIRTY=1
                        log_ok "已配置防火墙全局 443 限制: 443 -> $(format_regions_display "$p443")"
                        prompt_apply_modules fw || true
                        ;;
                    0|q|Q)
                        set_last_notice info "已取消"
                        ;;
                    *)
                        set_last_notice warn "无效选择"
                        ;;
                esac
                ;;
            4)
                local parsed="" suggested="" gname=""
                rc=0
                _prompt_regions_input parsed "请输入要合并的地区（如 20,17,19 或 gx,hb,gd 或 广西,湖北,广东，输 ? 看全表，q 取消）: " || rc=$?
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
                        log_info "内置规则 ${parsed}.conf 已自动生成，可直接使用:"
                        printf '  include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$parsed"
                        if ! prompt_confirm "是否仍要为其另建自定义别名？ [y/N]: " n; then
                            NPM_RUNTIME="$prev_rt_4"
                            NPM_CONTAINER="$prev_ct_4"
                            NPM_OUT_DIR="$prev_dir_4"
                            NPM_INCLUDE_PREFIX="$prev_pre_4"
                            continue
                        fi
                    elif [ "$NPM_ALL_PROVINCES" = "yes" ]; then
                        log_info "单省 ${parsed}.conf 已由全 34 省功能自动生成，可直接使用:"
                        printf '  include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$parsed"
                        if ! prompt_confirm "是否仍要另建自定义别名？ [y/N]: " n; then
                            NPM_RUNTIME="$prev_rt_4"
                            NPM_CONTAINER="$prev_ct_4"
                            NPM_OUT_DIR="$prev_dir_4"
                            NPM_INCLUDE_PREFIX="$prev_pre_4"
                            continue
                        fi
                    else
                        log_warn "当前未开启全 34 省，单省文件 ${parsed}.conf 不会自动生成，建议开启 3 -> 7 或在此新建自定义组名。"
                        if ! prompt_confirm "是否继续为该单省新建自定义组名？ [Y/n]: " y; then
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
                    prompt_read gname "请输入自定义组名（直接回车使用默认名 ${suggested}，输 q 取消）: " "$suggested" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if ! is_valid_npm_group_name "$gname"; then
                        log_err "组名 '${gname}' 无效（仅允许字母/数字/下划线/横杠，不能为纯数字、端口或内置保留名）"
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

                # 同名自定义组覆盖更新（不区分大小写，与 engine.py 保持一致）
                local updated=0
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    [ -z "${RULES[$i]//[[:space:]]/}" ] && continue
                    IFS='|' read -r _ target <<< "${RULES[$i]}"
                    target="$(trim_str "${target:-}")"
                    if [ -n "$target" ] && ! is_port_target "$target" && [ "${target,,}" = "${gname,,}" ]; then
                        RULES[$i]="${parsed}|${gname}"
                        updated=1
                        break
                    fi
                done
                if [ "$updated" -eq 0 ]; then
                    RULES+=("${parsed}|${gname}")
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
                log_ok "已保存 NPM 自定义组: ${gname}.conf -> $(format_regions_display "$parsed")"

                local npm_apply_rc=0
                prompt_apply_modules npm || npm_apply_rc=$?
                if [ "$npm_apply_rc" -eq 0 ]; then
                    printf '  include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$gname"
                fi
                ;;
            5)
                if [ "${#npm_indices[@]}" -eq 0 ]; then
                    set_last_notice warn "当前没有自定义 NPM 组"
                    continue
                fi
                local sel=""
                rc=0
                prompt_select_index sel "请输入要删除的组编号 [1-${#npm_indices[@]}] (输 q 取消): " "${#npm_indices[@]}" || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消删除"
                    continue
                fi
                local real_idx="${npm_indices[$((10#$sel - 1))]}"
                IFS='|' read -r codes target <<< "${RULES[$real_idx]}"
                target="$(trim_str "$target")"

                local ref_map_out="" ref_base ref_file
                local -a matched_refs=()
                ref_map_out="$(collect_proxy_host_ref_map 2>/dev/null || true)"
                if [ -n "$ref_map_out" ]; then
                    while IFS=$'\t' read -r ref_base ref_file; do
                        if [ "$ref_base" = "${target}.conf" ] && [ -n "$ref_file" ]; then
                            matched_refs+=("$ref_file")
                        fi
                    done <<< "$ref_map_out"
                fi

                printf '即将删除 NPM 自定义组: %s.conf -> %s\n' "$target" "$(format_regions_display "$codes")"
                if [ "${#matched_refs[@]}" -gt 0 ]; then
                    log_warn "警告：检测到 ${#matched_refs[@]} 个站点配置正在引用 ${target}.conf: ${matched_refs[*]}"
                    log_warn "删除并应用后，被引用的旧文件会保留以防 Nginx 报错，但将停止自动更新。"
                fi
                if ! prompt_confirm "确认删除此 NPM 自定义组吗？ [y/N]: " n; then
                    set_last_notice info "已取消删除"
                    continue
                fi

                local -a prev_rules_5=("${RULES[@]+"${RULES[@]}"}")
                local -a next_rules=()
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    [ "$i" -eq "$real_idx" ] && continue
                    next_rules+=("${RULES[$i]}")
                done
                RULES=()
                if [ "${#next_rules[@]}" -gt 0 ]; then
                    RULES=("${next_rules[@]}")
                fi
                if ! _ui_save_config; then
                    RULES=("${prev_rules_5[@]+"${prev_rules_5[@]}"}")
                    continue
                fi
                log_ok "已删除自定义组: ${target}.conf"
                if [ "$ENABLE_NPM" = "yes" ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules npm || true
                else
                    set_last_notice ok "已删除自定义组: ${target}.conf（当前 NPM 未开启）"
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
                log_ok "全 34 省 NPM 规则生成开关已切换为: ${NPM_ALL_PROVINCES}"
                if [ "$ENABLE_NPM" = "yes" ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules npm || true
                else
                    set_last_notice ok "全 34 省 NPM 规则生成开关已切换为: ${NPM_ALL_PROVINCES}（当前 NPM 未开启）"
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

# ==================== 4. 状态诊断与 IP 测试 ====================
menu_diagnostics() {
    while true; do
        _flush_last_notice
        printf '\n%s--- 4. 状态诊断与 IP 测试 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) 查看详细状态与实时诊断 (show_status)\n'
        printf '  2) 测试 IP 归属与放行结果\n'
        printf '  3) 查看最近更新与 DNS 日志\n'
        printf '  0) 返回主菜单\n'
        local act="" rc=0
        prompt_read act "请选择 [0-3]: " "" 0 || rc=$?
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
                    log_err "本地 IP 库缓存不存在或不完整（缺少 ${CACHE_DIR}/china.txt）"
                    log_info "请先在主菜单选择「5. 同步应用 / 更新 IP 库」拉取 IP 库后再执行离线测试"
                    pause_if_tty
                    continue
                fi
                local test_ip="" test_port="" cancelled=0
                while true; do
                    rc=0
                    prompt_read test_ip "请输入要测试的 IP 地址（IPv4/IPv6，输 q 取消）: " "" 1 || rc=$?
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
                    set_last_notice info "已取消 IP 测试"
                    continue
                fi

                while true; do
                    rc=0
                    prompt_read test_port "请输入要测试的端口（直接回车测试全部已配置规则，输 q 取消）: " "" 1 || rc=$?
                    if [ "$rc" -eq 2 ]; then
                        return 0
                    elif [ "$rc" -eq 1 ]; then
                        cancelled=1
                        break
                    fi
                    if [ -n "$test_port" ] && ! is_valid_port "$test_port"; then
                        log_err "端口无效（请输入 1-65535 之间的整数，或直接回车）"
                        continue
                    fi
                    break
                done
                if [ "$cancelled" -eq 1 ]; then
                    set_last_notice info "已取消 IP 测试"
                    continue
                fi

                run_ip_test "$test_ip" "$test_port" || true
                pause_if_tty
                ;;
            3)
                local has_log=0
                if [ -f "$LOG_FILE" ]; then
                    has_log=1
                    printf '\n%s[最近更新日志 (%s)]%s\n' "$C_BOLD" "$LOG_FILE" "$C_RESET"
                    tail -n 30 "$LOG_FILE" || true
                fi
                if [ -f "$PF_LOG_FILE" ]; then
                    has_log=1
                    printf '\n%s[最近域名转发 DNS 刷新日志 (%s)]%s\n' "$C_BOLD" "$PF_LOG_FILE" "$C_RESET"
                    tail -n 20 "$PF_LOG_FILE" || true
                fi
                if [ "$has_log" -eq 0 ]; then
                    log_info "暂无更新或 DNS 刷新日志"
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

# ==================== 5. 同步应用 / 更新 IP 库 ====================
menu_sync_apply() {
    while true; do
        _flush_last_notice
        local dirty_mods="" cache_hint=""
        dirty_mods="$(get_dirty_modules 2>/dev/null || true)"
        if [ -f "${CACHE_DIR}/china.txt" ]; then
            cache_hint="${C_GREEN}本地 IP 缓存可用${C_RESET}"
        else
            cache_hint="${C_YELLOW}本地 IP 缓存尚未拉取（首次将自动联网下载）${C_RESET}"
        fi
        printf '\n%s--- 5. 同步应用 / 更新 IP 库 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '待应用模块: %s | 缓存状态: %s\n' "${dirty_mods:-无（全部已同步）}" "$cache_hint"
        printf '  1) 立即应用全部/待生效配置（优先复用本地缓存，秒级生效）\n'
        printf '  2) 强制联网更新 IP 库并全量同步\n'
        printf '  0) 返回主菜单\n'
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
                    set_last_notice ok "已完成全量规则同步（复用本地缓存）"
                else
                    _BANNER_DIRTY_VALID=0
                    set_last_notice warn "同步应用出现异常，请检查上方日志"
                fi
                pause_if_tty
                ;;
            2)
                if apply_all force_refresh; then
                    CONFIG_DIRTY=0
                    _reset_ui_banner_caches
                    set_last_notice ok "已完成联网更新 IP 库并全量同步"
                else
                    _BANNER_DIRTY_VALID=0
                    set_last_notice warn "联网更新或同步应用失败，请检查网络或上方日志"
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

# ==================== 6. 全局设置与系统维护 ====================
_interactive_cleanup_legacy() {
    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        printf '\n检测到以下旧版残留:\n'
        printf '%s\n' "$legacy_out" | sed 's/^/  - /'
        if prompt_confirm "是否一键清理以上旧版残留？ [y/N]: " n; then
            cleanup_legacy || true
            invalidate_session_caches
            _BANNER_DIRTY_VALID=0
            set_last_notice ok "旧版残留清理完成"
        else
            set_last_notice info "已取消清理旧版残留"
        fi
    else
        invalidate_session_caches
        _BANNER_DIRTY_VALID=0
        set_last_notice ok "未检测到任何旧版残留"
    fi
}

menu_global_settings() {
    while true; do
        _flush_last_notice
        printf '\n%s--- 6. 全局设置与系统维护 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) 额外 IPv4 白名单 (EXTRA_ALLOW，防火墙与 NPM 共用) : %s\n' "${EXTRA_ALLOW:-无}"
        printf '  2) 下载代理 (PROXY)                                : %s\n' "${PROXY:-直连}"
        printf '  3) IP 库定时自动更新 (ENABLE_CRON)                 : %s (%s)\n' "$ENABLE_CRON" "$CRON_SCHEDULE"
        printf '  4) 清理旧规则与历史残留\n'
        printf '  5) 更新 setip 到最新版本\n'
        printf '  6) 完全卸载 setip\n'
        printf '  0) 返回主菜单\n'
        local act="" rc=0
        prompt_read act "请选择 [0-6]: " "" 0 || rc=$?
        if [ "$rc" -eq 2 ]; then
            return 0
        fi
        case "$act" in
            1)
                local new_extra="" extra_prompt="" extra_def="" cancelled=0
                if [ -n "$EXTRA_ALLOW" ]; then
                    extra_def="$EXTRA_ALLOW"
                    extra_prompt="请输入额外 IPv4 白名单（多个用空格或逗号分隔；直接回车保留当前 \"${EXTRA_ALLOW}\"，输 - 或 clear 清空，输 q 取消）: "
                else
                    extra_def=""
                    extra_prompt="请输入额外 IPv4 白名单（多个用空格或逗号分隔，如 1.2.3.4,5.6.7.0/24；直接回车保持为空，输 q 取消）: "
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
                                if ! prompt_confirm "确认清空当前额外 IPv4 白名单 (${EXTRA_ALLOW}) 吗？ [y/N]: " n; then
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
                    set_last_notice info "已取消修改"
                    continue
                fi
                local prev_extra="$EXTRA_ALLOW"
                EXTRA_ALLOW="$new_extra"
                if ! _ui_save_config; then
                    EXTRA_ALLOW="$prev_extra"
                    continue
                fi
                log_ok "已更新 EXTRA_ALLOW: ${EXTRA_ALLOW:-无}"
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
                    set_last_notice ok "已更新 EXTRA_ALLOW: ${EXTRA_ALLOW:-无}"
                fi
                ;;
            2)
                local new_proxy="" proxy_prompt="" proxy_def=""
                if [ -n "$PROXY" ]; then
                    proxy_def="$PROXY"
                    proxy_prompt="请输入下载代理地址（如 http://127.0.0.1:7890；直接回车保留当前 \"${PROXY}\"，输 - 或 clear 清空为直连，输 q 取消）: "
                else
                    proxy_def=""
                    proxy_prompt="请输入下载代理地址（例如 http://127.0.0.1:7890；直接回车保持直连，输 q 取消）: "
                fi
                rc=0
                prompt_read new_proxy "$proxy_prompt" "$proxy_def" 1 || rc=$?
                if [ "$rc" -eq 2 ]; then
                    return 0
                elif [ "$rc" -eq 1 ]; then
                    set_last_notice info "已取消修改"
                    continue
                fi
                new_proxy="$(trim_str "$new_proxy")"
                case "${new_proxy,,}" in
                    -|clear|none) new_proxy="" ;;
                esac
                local prev_proxy="$PROXY"
                PROXY="$new_proxy"
                if ! _ui_save_config; then
                    PROXY="$prev_proxy"
                    continue
                fi
                set_last_notice ok "下载代理已更新为: ${PROXY:-直连}"
                ;;
            3)
                local prev_cron_enable="$ENABLE_CRON" prev_cron_sched="$CRON_SCHEDULE"
                local new_sched="" cand_sched="" cron_changed=0
                if [ "$ENABLE_CRON" = "yes" ]; then
                    printf '当前 IP 库定时自动更新已开启（%s），请选择:\n' "$CRON_SCHEDULE"
                    printf '  1) 修改 Cron 表达式\n'
                    printf '  2) 关闭定时自动更新\n'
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
                                prompt_read new_sched "请输入新的 5 段 Cron 表达式（直接回车保留 \"${CRON_SCHEDULE}\"，输 q 取消）: " "$CRON_SCHEDULE" 1 || rc=$?
                                if [ "$rc" -eq 2 ]; then
                                    return 0
                                elif [ "$rc" -eq 1 ]; then
                                    set_last_notice info "已取消"
                                    break
                                fi
                                cand_sched="$(trim_str "$new_sched")"
                                if ! validate_cron_schedule "$cand_sched"; then
                                    log_err "Cron 表达式无效: '${cand_sched}'（需为标准 5 段格式，例如 30 4 * * 2）"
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
                        prompt_read new_sched "请输入 5 段 Cron 表达式（直接回车使用默认 \"${CRON_SCHEDULE}\"，即每周二 04:30，输 q 取消）: " "$CRON_SCHEDULE" 1 || rc=$?
                        if [ "$rc" -eq 2 ]; then
                            return 0
                        elif [ "$rc" -eq 1 ]; then
                            set_last_notice info "已取消"
                            break
                        fi
                        cand_sched="$(trim_str "$new_sched")"
                        if ! validate_cron_schedule "$cand_sched"; then
                            log_err "Cron 表达式无效: '${cand_sched}'（需为标准 5 段格式，例如 30 4 * * 2）"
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
                            set_last_notice ok "已更新 IP 库定时自动更新: ${CRON_SCHEDULE}"
                        else
                            set_last_notice ok "已关闭 IP 库定时自动更新"
                        fi
                    else
                        ENABLE_CRON="$prev_cron_enable"
                        CRON_SCHEDULE="$prev_cron_sched"
                        save_config || true
                        set_last_notice err "同步 crontab 失败，已回滚定时配置 (${ENABLE_CRON}: ${CRON_SCHEDULE})"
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
                        log_info "正在自动热重载最新版 setip v${SELF_UPDATE_NEW_VER} ..."
                        cleanup_temp
                        SETIP_CONFIG_DIRTY="${CONFIG_DIRTY:-0}" \
                        SETIP_UPDATED_NOTICE="已自动热重载至最新版本 v${SELF_UPDATE_NEW_VER}（原版本 v${SETIP_VERSION}）" \
                        exec bash "$SETIP_BIN_PATH"
                    fi
                fi
                pause_if_tty
                ;;
            6)
                if uninstall_setip 0; then
                    if [ ! -f "$CONF_FILE" ]; then
                        return 0
                    fi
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

# ==================== 主菜单入口 ====================
interactive_menu() {
    require_root
    if ! load_config; then
        log_warn "配置文件 ${CONF_FILE} 加载异常（可能存在语法损坏或写入失败），当前使用安全默认配置运行"
        if [ -t 0 ] && [ -f "$CONF_FILE" ]; then
            if prompt_confirm "是否备份损坏配置文件并使用默认配置重建 ${CONF_FILE}？ [y/N]: " n; then
                cp -a "$CONF_FILE" "${CONF_FILE}.broken.$$" 2>/dev/null || true
                if _ui_save_config; then
                    set_last_notice ok "已备份损坏配置至 ${CONF_FILE}.broken.$$ 并重建默认配置"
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

        printf '  1. 端口地区限制（防火墙）\n'
        printf '  2. 端口转发加速（Emby 等）\n'
        printf '  3. NPM 站点地区规则\n'
        printf '  4. 状态诊断与 IP 测试\n'
        printf '  5. 同步应用 / 更新 IP 库%s\n' "$sync_tag"
        printf '  6. 全局设置与系统维护\n'
        printf '  0. 退出\n'

        if [ -f "$FW_UNCONFIRMED_FILE" ]; then
            if [ -f "$FW_LAST_GOOD_FILE" ]; then
                shortcuts="r=还原上次确认防火墙配置"
            else
                shortcuts="r=清空未确认防火墙规则"
            fi
        fi
        _ensure_cached_legacy_out
        if [ -n "${CACHED_LEGACY_OUT:-}" ]; then
            shortcuts="${shortcuts}${shortcuts:+ | }c=一键清理旧版残留"
        fi
        if [ -n "$shortcuts" ]; then
            printf '  %s快捷操作: %s%s\n' "$C_YELLOW" "$shortcuts" "$C_RESET"
        fi

        printf '\n'
        local choice="" rc=0
        prompt_read choice "请输入选项 [0-6]: " "" 0 || rc=$?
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
            r|R)
                if [ -f "$FW_UNCONFIRMED_FILE" ]; then
                    if restore_fw_last_good; then
                        load_config || true
                        invalidate_session_caches
                        _reset_ui_banner_caches
                        if module_is_dirty fw; then
                            prompt_apply_modules fw || true
                        else
                            set_last_notice ok "已还原上次确认的防火墙配置"
                        fi
                    else
                        set_last_notice err "还原上次确认的防火墙配置失败"
                    fi
                else
                    set_last_notice info "当前没有未确认回滚的防火墙配置需要还原"
                fi
                ;;
            0)
                if [ -t 0 ]; then
                    dirty_mods="$(get_dirty_modules 2>/dev/null || true)"
                    if [ -n "$dirty_mods" ]; then
                        if prompt_confirm "${C_YELLOW}有未应用的配置更改 (${dirty_mods})，退出前是否立即生效（优先复用缓存）？ [Y/n]: ${C_RESET}" y; then
                            if apply_all prefer_cache; then
                                CONFIG_DIRTY=0
                            else
                                _BANNER_DIRTY_VALID=0
                                set_last_notice warn "退出前应用配置未成功，已返回主菜单（请检查上方日志，或再次按 0 选 n 直接退出）"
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
_read_pf_dns_state() {
    local dns_file="$1"
    PF_DNS_FILE="$dns_file" python3 - <<'PY'
import json, os, re, time
p = os.environ["PF_DNS_FILE"]
key_re = re.compile(r"^[a-z0-9_.-]+$")
try:
    mtime = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(os.path.getmtime(p)))
    print(f"__MTIME__\t{mtime}")
    with open(p, encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        for k, v in data.items():
            nk = str(k).strip().rstrip(".").lower()
            nv = str(v).strip().replace("\t", " ").replace("\r", "").replace("\n", "")
            if nk and nv and key_re.fullmatch(nk):
                print(f"{nk}\t{nv}")
except Exception:
    pass
PY
}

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

_is_valid_ip_any() {
    local cand="${1:-}"
    [ -n "$cand" ] || return 1
    if is_ipv4_addr "$cand"; then
        return 0
    fi
    TEST_IP_CHK="$cand" python3 - <<'PY' >/dev/null 2>&1
import ipaddress, os, sys
raw = os.environ["TEST_IP_CHK"].strip()
if not raw or "%" in raw:
    sys.exit(1)
try:
    ipaddress.ip_address(raw)
except ValueError:
    sys.exit(1)
PY
}

show_status() {
    if [ "$SETIP_NO_ROOT_CHECK" != "1" ] && [ "$(id -u)" -ne 0 ]; then
        log_warn "当前以非 root 用户运行，nftables 表状态或受保护的配置文件可能无法完整读取（建议使用 sudo setip status）"
    fi
    load_config_readonly
    read_applied_state

    if declare -F ensure_ssh_ports_cached >/dev/null 2>&1; then
        ensure_ssh_ports_cached
    fi
    local ssh_ports=""
    ssh_ports="${CACHED_SSH_PORTS:-}"
    if [ -z "$ssh_ports" ]; then
        ssh_ports="$(detect_ssh_ports_cached 2>/dev/null || printf '22')"
    fi

    local has_fw_rules=0 has_pf_rules=0
    if _has_fw_port_rules; then
        has_fw_rules=1
    fi
    if _has_pf_rules; then
        has_pf_rules=1
    fi

    local fw_table_loaded=0 pf_table_loaded=0 nft_perm_err=0
    if command -v nft >/dev/null 2>&1; then
        local nft_tables_out="" nft_rc=0
        nft_tables_out="$(nft list tables 2>/dev/null)" || nft_rc=$?
        if [ "$nft_rc" -ne 0 ]; then
            nft_perm_err=1
        elif [ -n "$nft_tables_out" ]; then
            if grep -qxF -- "table inet ${NFT_TABLE}" <<< "$nft_tables_out"; then
                fw_table_loaded=1
            fi
            if grep -qxF -- "table ip ${PF_NFT_TABLE}" <<< "$nft_tables_out"; then
                pf_table_loaded=1
            fi
        fi
    fi

    local fw_status="" pf_status="" npm_status=""
    if [ "$ENABLE_FW" != "yes" ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            fw_status="${C_DIM}○ 关闭${C_RESET} (内核表需 root 核验)"
        elif [ "$fw_table_loaded" -eq 1 ]; then
            fw_status="${C_YELLOW}◐ 待应用${C_RESET} (已关闭，待清空表)"
        else
            fw_status="${C_DIM}○ 关闭${C_RESET}"
        fi
    elif [ "$has_fw_rules" -eq 0 ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            fw_status="${C_DIM}○ 无规则${C_RESET} (内核表需 root 核验)"
        elif [ "$fw_table_loaded" -eq 1 ]; then
            fw_status="${C_YELLOW}◐ 待应用${C_RESET} (规则已清空，待移表)"
        else
            fw_status="${C_DIM}○ 无规则${C_RESET}"
        fi
    elif [ -f "$FW_UNCONFIRMED_FILE" ]; then
        fw_status="${C_RED}◐ 待应用${C_RESET} (上次未确认已回滚)"
    elif [ "$nft_perm_err" -eq 1 ]; then
        fw_status="${C_YELLOW}? 未知${C_RESET} (需 root 权限读取 nftables)"
    elif [ "$fw_table_loaded" -eq 1 ] && ! module_is_dirty fw; then
        fw_status="${C_GREEN}● 已生效${C_RESET}"
    else
        fw_status="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    if [ "$ENABLE_PF" != "yes" ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            pf_status="${C_DIM}○ 关闭${C_RESET} (内核表需 root 核验)"
        elif [ "$pf_table_loaded" -eq 1 ]; then
            pf_status="${C_YELLOW}◐ 待应用${C_RESET} (已关闭，待清空表)"
        else
            pf_status="${C_DIM}○ 关闭${C_RESET}"
        fi
    elif [ "$has_pf_rules" -eq 0 ]; then
        if [ "$nft_perm_err" -eq 1 ]; then
            pf_status="${C_DIM}○ 无规则${C_RESET} (内核表需 root 核验)"
        elif [ "$pf_table_loaded" -eq 1 ]; then
            pf_status="${C_YELLOW}◐ 待应用${C_RESET} (规则已清空，待移表)"
        else
            pf_status="${C_DIM}○ 无规则${C_RESET}"
        fi
    elif [ "$nft_perm_err" -eq 1 ]; then
        pf_status="${C_YELLOW}? 未知${C_RESET} (需 root 权限读取 nftables)"
    elif [ "$pf_table_loaded" -eq 1 ] && ! module_is_dirty pf; then
        pf_status="${C_GREEN}● 已生效${C_RESET}"
    else
        pf_status="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    local npm_out_clean=""
    npm_out_clean="$(strip_trailing_slash "${NPM_OUT_DIR:-}")"
    if [ "$ENABLE_NPM" != "yes" ]; then
        npm_status="${C_DIM}○ 关闭${C_RESET}"
    elif [ -n "$npm_out_clean" ] && [ -f "${npm_out_clean}/china.conf" ] && ! module_is_dirty npm; then
        npm_status="${C_GREEN}● 已生效${C_RESET}"
    else
        npm_status="${C_YELLOW}◐ 待应用${C_RESET}"
    fi

    # 单次读取 pf-dns.json 域名解析映射与更新时间
    local pf_dns_mtime=""
    local -A pf_dns_map=()
    if [ -f "$PF_DNS_STATE" ] && [ -r "$PF_DNS_STATE" ] && command -v python3 >/dev/null 2>&1; then
        local dns_k="" dns_v=""
        while IFS=$'\t' read -r dns_k dns_v || [ -n "$dns_k" ]; do
            [ -z "$dns_k" ] && continue
            if [ "$dns_k" = "__MTIME__" ]; then
                pf_dns_mtime="$dns_v"
            elif [[ "$dns_k" =~ ^[a-z0-9_.-]+$ ]]; then
                pf_dns_map[$dns_k]="$dns_v"
            fi
        done < <(_read_pf_dns_state "$PF_DNS_STATE" 2>/dev/null || true)
    fi

    printf '\n%s==================== setip v%s 详细状态与诊断 ====================%s\n' "$C_CYAN" "$SETIP_VERSION" "$C_RESET"
    printf '配置目录   : %s\n' "$SETIP_DIR"
    printf '模块状态   : 防火墙 %s | 端口转发 %s | NPM %s\n' "$fw_status" "$pf_status" "$npm_status"
    if [ -f "$FW_UNCONFIRMED_FILE" ]; then
        printf '%s[!] 防火墙告警: 检测到未确认回滚标记 (%s)，上次防火墙规则已自动回滚！%s\n' "$C_RED" "$FW_UNCONFIRMED_FILE" "$C_RESET"
        if [ -f "$FW_LAST_GOOD_FILE" ]; then
            printf '    非交互定时更新将跳过重载未确认防火墙配置；请检查规则后重新应用，或在交互主菜单按 r 一键还原上次确认配置。\n'
        else
            printf '    非交互定时更新将跳过重载未确认防火墙配置；请检查规则后重新应用，或在交互主菜单按 r 一键清空未确认防火墙规则。\n'
        fi
    fi
    printf '检测 SSH   : %s | SSH 自动回滚: %s (%ss)\n' "$ssh_ports" "$ENABLE_SSH_ROLLBACK" "$SSH_ROLLBACK_TIMEOUT"
    printf '防火墙开关 : %s | 内网放行: %s | IPv6 策略: %s\n' "$ENABLE_FW" "$LOCAL_ALLOW" "$IPV6_MODE"
    printf '额外白名单 : %s\n' "${EXTRA_ALLOW:-无}"
    printf '端口转发   : %s | 域名 DNS 自动刷新: %s (每 5 分钟)\n' "$ENABLE_PF" "$PF_DNS_CRON"
    printf '下载代理   : %s\n' "${PROXY:-直连}"
    printf 'NPM 开关   : %s | 运行方式: %s | 容器: %s\n' "$ENABLE_NPM" "$NPM_RUNTIME" "${NPM_CONTAINER:-无}"
    printf 'NPM 目录   : %s (引用前缀: %s) | 全34省: %s\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX" "$NPM_ALL_PROVINCES"
    printf '定时更新   : %s (%s)\n' "$ENABLE_CRON" "$CRON_SCHEDULE"

    printf '\n%s[内核与转发健康诊断]%s\n' "$C_BOLD" "$C_RESET"
    if [ -r /proc/sys/net/ipv4/ip_forward ]; then
        local ip_fwd_val=""
        read -r ip_fwd_val < /proc/sys/net/ipv4/ip_forward || true
        ip_fwd_val="$(trim_str "$ip_fwd_val")"
        if [ "$ip_fwd_val" = "1" ]; then
            printf '  内核 IPv4 转发 (ip_forward) : %s1 (已开启)%s\n' "$C_GREEN" "$C_RESET"
        elif [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ]; then
            printf '  内核 IPv4 转发 (ip_forward) : %s%s (未开启，端口转发无法工作，建议执行 setip apply --pf)%s\n' "$C_RED" "${ip_fwd_val:-0}" "$C_RESET"
        else
            printf '  内核 IPv4 转发 (ip_forward) : %s (未开启)\n' "${ip_fwd_val:-0}"
        fi
    else
        printf '  内核 IPv4 转发 (ip_forward) : 不可读 (/proc/sys/net/ipv4/ip_forward)\n'
    fi

    if [ "$ENABLE_PF" = "yes" ] && [ "$has_pf_rules" -eq 1 ]; then
        if [ "${SETIP_SKIP_IPTABLES:-0}" = "1" ]; then
            printf '  iptables 转发放行兼容       : 已跳过巡检 (SETIP_SKIP_IPTABLES=1)\n'
        elif command -v iptables >/dev/null 2>&1; then
            local pf_mark_spec="${PF_CONNMARK:-0x5e710000}/${PF_CONNMARK_MASK:-0xffff0000}"
            local ipt_chain="" fwd_policy_out="" ipt_check_err=0
            if iptables -nL DOCKER-USER >/dev/null 2>&1; then
                ipt_chain="DOCKER-USER"
            elif fwd_policy_out="$(iptables -S FORWARD 2>/dev/null)"; then
                if [ -n "$fwd_policy_out" ] && grep -qx -- '-P FORWARD DROP' <<< "$fwd_policy_out"; then
                    ipt_chain="FORWARD"
                fi
            else
                ipt_check_err=1
            fi

            if [ "$ipt_check_err" -eq 1 ]; then
                printf '  iptables 转发放行兼容       : %s无法读取（可能需要 root 权限）%s\n' "$C_YELLOW" "$C_RESET"
            elif [ -n "$ipt_chain" ]; then
                if iptables -C "$ipt_chain" -m connmark --mark "$pf_mark_spec" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null \
                    || iptables -S "$ipt_chain" 2>/dev/null | grep -qF -- "setip-forward"; then
                    printf '  iptables %s 链放行规则 : %s已就绪%s (已存在 setip-forward 规则)\n' "$ipt_chain" "$C_GREEN" "$C_RESET"
                else
                    printf '  iptables %s 链放行规则 : %s缺失（建议执行 setip apply --pf）%s\n' "$ipt_chain" "$C_YELLOW" "$C_RESET"
                fi
            else
                printf '  iptables 转发放行兼容       : %s已就绪%s (无 DOCKER-USER 且 FORWARD 默认非 DROP)\n' "$C_GREEN" "$C_RESET"
            fi
        else
            printf '  iptables 转发放行兼容       : 未安装 iptables（纯 nftables 环境无需额外放行）\n'
        fi
    elif [ "$ENABLE_PF" = "yes" ]; then
        printf '  iptables 转发放行兼容       : 当前无端口转发规则，无需放行规则\n'
    else
        printf '  iptables 转发放行兼容       : 端口转发已关闭\n'
    fi

    if [ -n "$pf_dns_mtime" ]; then
        printf '  域名转发 DNS 状态缓存       : %s (更新于 %s)\n' "$PF_DNS_STATE" "$pf_dns_mtime"
    fi

    printf '\n%s[GeoIP 端口限制与 NPM 自定义组]%s\n' "$C_BOLD" "$C_RESET"
    if [ "${#RULES[@]}" -eq 0 ]; then
        printf '  （暂无规则）\n'
    else
        local r="" codes="" target="" labeled_ports=""
        for r in "${RULES[@]}"; do
            [ -z "$(trim_str "$r")" ] && continue
            IFS='|' read -r codes target <<< "$r"
            codes="$(trim_str "$codes")"
            target="$(trim_str "$target")"
            if is_port_target "$target"; then
                labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
                printf '  [防火墙端口] %s -> %s\n' "$labeled_ports" "$(format_regions_display "$codes")"
            else
                printf '  [NPM 组合]   %s.conf -> %s\n' "$target" "$(format_regions_display "$codes")"
            fi
        done
    fi

    printf '\n%s[端口转发规则]%s\n' "$C_BOLD" "$C_RESET"
    if [ "$has_pf_rules" -eq 0 ]; then
        printf '  （暂无端口转发规则）\n'
    else
        local pfr="" lport="" thost="" tport="" proto="" label="" geo_disp="" norm_host="" resolved_note=""
        for pfr in "${PF_RULES[@]}"; do
            [ -z "$(trim_str "$pfr")" ] && continue
            IFS='|' read -r lport thost tport proto label <<< "$pfr"
            lport="$(trim_str "$lport")"
            thost="$(trim_str "$thost")"
            tport="$(trim_str "$tport")"
            proto="$(trim_str "${proto:-tcp}")"
            label="$(trim_str "${label:-}")"
            resolved_note=""
            if ! is_ipv4_addr "$thost"; then
                norm_host="${thost,,}"
                while [[ "$norm_host" == *. ]]; do
                    norm_host="${norm_host%.}"
                done
                if [[ "$norm_host" =~ ^[a-z0-9_.-]+$ ]] && [ -n "${pf_dns_map[$norm_host]:-}" ]; then
                    if [ -n "$pf_dns_mtime" ]; then
                        resolved_note=" [解析 IP: ${pf_dns_map[$norm_host]}, 更新于 ${pf_dns_mtime}]"
                    else
                        resolved_note=" [解析 IP: ${pf_dns_map[$norm_host]}]"
                    fi
                else
                    resolved_note=" [解析 IP: 暂无记录]"
                fi
            fi
            if geo_disp="$(_get_port_geoip_display "$lport")"; then
                printf '  [端口转发]   %s/%s -> %s:%s [%s]%s (地区限制: %s)\n' "$lport" "$proto" "$thost" "$tport" "${label:-pf_${lport}}" "$resolved_note" "$geo_disp"
            else
                printf '  [端口转发]   %s/%s -> %s:%s [%s]%s\n' "$lport" "$proto" "$thost" "$tport" "${label:-pf_${lport}}" "$resolved_note"
            fi
        done
    fi

    printf '\n%s[nftables 生效状态]%s\n' "$C_BOLD" "$C_RESET"
    if command -v nft >/dev/null 2>&1; then
        if [ "$nft_perm_err" -eq 1 ]; then
            printf '  %s无法读取 nftables 内核表状态（需要 root 权限，请使用 sudo setip status）%s\n' "$C_YELLOW" "$C_RESET"
        else
            printf '  -- GeoIP 表 (table inet %s) --\n' "$NFT_TABLE"
            if [ "$fw_table_loaded" -eq 1 ]; then
                _print_nft_table_chains inet "$NFT_TABLE"
            else
                printf '  table inet %s 当前未加载\n' "$NFT_TABLE"
            fi
            printf '  -- 端口转发表 (table ip %s) --\n' "$PF_NFT_TABLE"
            if [ "$pf_table_loaded" -eq 1 ]; then
                _print_nft_table_chains ip "$PF_NFT_TABLE"
            else
                printf '  table ip %s 当前未加载\n' "$PF_NFT_TABLE"
            fi
        fi
    else
        printf '  未安装 nft 命令\n'
    fi

    printf '\n%s[NPM 规则文件统计]%s\n' "$C_BOLD" "$C_RESET"
    if [ -d "$NPM_OUT_DIR" ]; then
        local conf_count=0 ng_was_set=0
        shopt -q nullglob && ng_was_set=1
        shopt -s nullglob
        local files=("$NPM_OUT_DIR"/*.conf)
        conf_count="${#files[@]}"
        if [ "$ng_was_set" -eq 0 ]; then
            shopt -u nullglob
        fi
        printf '  %s 中共有 %d 个 .conf 文件\n' "$NPM_OUT_DIR" "$conf_count"
    else
        printf '  目录不存在: %s\n' "$NPM_OUT_DIR"
    fi

    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        printf '\n%s[警告：检测到旧版残留]%s\n' "$C_YELLOW" "$C_RESET"
        printf '%s\n' "$legacy_out" | sed 's/^/  - /'
    fi

    if [ -f "$LOG_FILE" ]; then
        printf '\n%s[最近更新日志 (%s)]%s\n' "$C_BOLD" "$LOG_FILE" "$C_RESET"
        if [ -r "$LOG_FILE" ]; then
            tail -n 20 "$LOG_FILE" || true
        else
            printf '  （日志文件不可读，请使用 sudo setip status 查看）\n'
        fi
    fi
    if [ -f "$PF_LOG_FILE" ]; then
        printf '\n%s[最近域名转发 DNS 刷新日志 (%s)]%s\n' "$C_BOLD" "$PF_LOG_FILE" "$C_RESET"
        if [ -r "$PF_LOG_FILE" ]; then
            tail -n 10 "$PF_LOG_FILE" || true
        else
            printf '  （日志文件不可读，请使用 sudo setip status 查看）\n'
        fi
    fi
    printf '============================================================\n'
}

run_ip_test() {
    local ip="${1:-}"
    local port="${2:-}"
    ip="$(trim_str "$ip")"
    port="$(trim_str "$port")"

    if [ -z "$ip" ]; then
        log_err "用法: setip test <IP地址> [端口号]"
        return 1
    fi
    if [ "$ip" = "-h" ] || [ "$ip" = "--help" ]; then
        print_help
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        log_err "未安装 python3，无法执行离线 IP 测试"
        return 1
    fi
    if ! _is_valid_ip_any "$ip"; then
        log_err "无效的 IP 地址: '${ip}'（请输入合法的 IPv4 或 IPv6 地址）"
        return 1
    fi
    if [ -n "$port" ] && ! is_valid_port "$port"; then
        log_err "无效的端口号: '${port}'（请输入 1-65535 之间的纯数字）"
        return 1
    fi

    if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
        log_err "配置文件 ${CONF_FILE} 不可读（可能需要 root 权限），请使用 'sudo setip test ...' 运行以获取真实放行判定"
        return 1
    fi
    load_config_readonly

    if [ ! -d "$CACHE_DIR" ] || [ ! -s "${CACHE_DIR}/china.txt" ]; then
        log_err "本地 IP 库缓存不存在或不完整（缺少 ${CACHE_DIR}/china.txt）"
        log_info "请先执行 'setip apply' 或在交互菜单选择「5. 同步应用 / 更新 IP 库」拉取 IP 库后即可离线测试"
        return 1
    fi

    # 检查当前配置规则引用的地区缓存是否齐全，以及是否存在未生效的暂存变更
    local -A need_cache_map=()
    local -a missing_cache_files=()
    local r="" codes_str="" target="" norm_codes="" tok="" resolved="" mapped="" rf=""
    local -a carr=()
    if [ "$ENABLE_NPM" = "yes" ]; then
        need_cache_map["cn.txt"]=1
    fi
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "$(trim_str "$r")" ] && continue
        IFS='|' read -r codes_str target <<< "$r"
        if is_port_target "$target"; then
            [ "$ENABLE_FW" = "yes" ] || continue
        else
            [ "$ENABLE_NPM" = "yes" ] || continue
        fi
        norm_codes="$(normalize_list_input "$codes_str")"
        IFS=' ' read -ra carr <<< "$norm_codes" || true
        for tok in ${carr[@]+"${carr[@]}"}; do
            tok="$(trim_str "$tok")"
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
        log_warn "当前配置引用的部分地区 IP 库尚未缓存 (${missing_cache_files[*]})，相关未命中规则将判定为 UNKNOWN（建议先执行 'setip apply --fw' 或 'setip apply' 补拉缓存）"
    fi
    if { [ "$ENABLE_FW" = "yes" ] && module_is_dirty fw; } || { [ "$ENABLE_NPM" = "yes" ] && module_is_dirty npm; }; then
        log_warn "提示：当前存在尚未生效的暂存配置变更，以下判定基于 geoip.conf 最新保存配置"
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
    run_engine_mode "test_ip"
}

# ==================== 自更新与完全卸载 ====================
self_update() {
    SELF_UPDATE_CHANGED=0
    SELF_UPDATE_NEW_VER=""
    require_root
    load_config_readonly
    log_info "正在从 ${SETIP_UPDATE_URL} 获取最新版 setip ..."
    local work="" tmp_script=""
    work="$(mktemp -d)" || return 1
    CLEANUP_DIRS+=("$work")
    tmp_script="${work}/setip.sh"

    local -a curl_args=(-fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache')
    if [ -n "$PROXY" ]; then
        curl_args+=(-x "$PROXY")
    fi

    if ! curl "${curl_args[@]}" "$SETIP_UPDATE_URL" -o "$tmp_script"; then
        rm -rf -- "$work"
        log_err "下载最新版失败，请检查网络或代理设置"
        return 1
    fi

    local fsize="" first_line="" new_ver="" self_src="${BASH_SOURCE[0]:-}"
    fsize="$(wc -c < "$tmp_script" 2>/dev/null | tr -d '[:space:]')" || fsize="0"
    IFS= read -r first_line < "$tmp_script" || true
    first_line="${first_line%$'\r'}"
    new_ver="$(grep -m1 '^SETIP_VERSION="' "$tmp_script" | cut -d'"' -f2 || true)"

    if ! [[ "$fsize" =~ ^[0-9]+$ ]] \
        || [ "$fsize" -lt 50000 ] \
        || [ "$first_line" != "#!/bin/bash" ] \
        || ! [[ "$new_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9._-]+)?$ ]] \
        || ! grep -q 'SETIP_ENGINE_MODE' "$tmp_script" \
        || ! grep -q '^main() {' "$tmp_script" \
        || ! tail -n 5 "$tmp_script" | grep -qF 'main "$@"' \
        || ! bash -n "$tmp_script"; then
        rm -rf -- "$work"
        log_err "下载的脚本完整性或语法校验失败，已中止更新"
        return 1
    fi

    local is_latest=0
    if [ -f "$SETIP_BIN_PATH" ] && [ "$new_ver" = "$SETIP_VERSION" ] && cmp -s "$tmp_script" "$SETIP_BIN_PATH"; then
        if [ -z "$self_src" ] || [ ! -f "$self_src" ] || [ "$self_src" -ef "$SETIP_BIN_PATH" ] || cmp -s "$tmp_script" "$self_src"; then
            is_latest=1
        fi
    fi
    if [ "$is_latest" -eq 1 ]; then
        rm -rf -- "$work"
        log_ok "当前已是最新版本 v${SETIP_VERSION}，无需更新"
        return 0
    fi

    local bin_dir="" tmp_target=""
    bin_dir="$(dirname "$SETIP_BIN_PATH")"
    if ! mkdir -p "$bin_dir"; then
        rm -rf -- "$work"
        log_err "安装更新文件至 ${SETIP_BIN_PATH} 失败"
        return 1
    fi
    if ! tmp_target="$(mktemp "${bin_dir}/.setip.new.XXXXXX")"; then
        rm -rf -- "$work"
        log_err "安装更新文件至 ${SETIP_BIN_PATH} 失败"
        return 1
    fi
    if ! cp "$tmp_script" "$tmp_target" || ! chmod 0755 "$tmp_target" || ! mv -f -- "$tmp_target" "$SETIP_BIN_PATH"; then
        rm -f -- "$tmp_target"
        rm -rf -- "$work"
        log_err "安装更新文件至 ${SETIP_BIN_PATH} 失败"
        return 1
    fi
    rm -rf -- "$work"
    SELF_UPDATE_CHANGED=1
    SELF_UPDATE_NEW_VER="$new_ver"
    log_ok "setip 已更新: v${SETIP_VERSION} -> v${new_ver}（${SETIP_BIN_PATH}）"
}

uninstall_setip() {
    require_root
    local auto_yes="${1:-0}"
    if [ "$auto_yes" != "1" ]; then
        if [ ! -t 0 ]; then
            log_err "非交互模式下卸载请显式传入 --yes"
            return 1
        fi
        if ! prompt_confirm "${C_RED}确认完全卸载 setip？（将清空 GeoIP 与端口转发 nftables 表、sysctl、systemd 服务、cron、配置目录及 ${SETIP_BIN_PATH}） [y/N]: ${C_RESET}" n; then
            log_info "已取消卸载"
            return 0
        fi
    fi

    # 锁定核心待删路径，并在隔离子 Shell 中只读提取 NPM_OUT_DIR（防止损坏或异常配置中断卸载或篡改全局变量）
    local orig_setip_dir="" orig_bin_path="" orig_systemd_dir="" npm_out_dir_hint=""
    orig_setip_dir="$(strip_trailing_slash "$SETIP_DIR")"
    orig_bin_path="$SETIP_BIN_PATH"
    orig_systemd_dir="$SETIP_SYSTEMD_DIR"
    npm_out_dir_hint="$NPM_OUT_DIR"

    if [ -f "$CONF_FILE" ] && [ -r "$CONF_FILE" ]; then
        local parsed_npm_dir=""
        parsed_npm_dir="$(
            set +e +u
            # shellcheck source=/dev/null
            source "$CONF_FILE" >/dev/null 2>&1
            printf '%s' "${NPM_OUT_DIR:-}"
        )" || true
        parsed_npm_dir="$(trim_str "$parsed_npm_dir")"
        if [ -n "$parsed_npm_dir" ]; then
            npm_out_dir_hint="$parsed_npm_dir"
        fi
    fi

    # 1) 先移除 cron 定时任务，防止卸载期间新触发 update / pf-refresh 重写规则
    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local current="" filtered="" bin_clean="" escaped_bin="" bin_re="" cron_err=0 step_rc=0 step_out=""
        current="$(crontab -l 2>/dev/null || true)"
        if [ -n "$current" ]; then
            bin_clean="${orig_bin_path%/}"
            escaped_bin="$(escape_ere "$bin_clean")"
            bin_re="['\"]?${escaped_bin}['\"]?[[:space:]]+(update|pf-refresh)"
            filtered="$current"
            cron_err=0

            if [ -n "$filtered" ]; then
                step_rc=0
                step_out="$(printf '%s\n' "$filtered" | grep -vF -- "$CRON_TAG")" || step_rc=$?
                if [ "$step_rc" -gt 1 ]; then cron_err=1; else filtered="$step_out"; fi
            fi
            if [ "$cron_err" -eq 0 ] && [ -n "$filtered" ]; then
                step_rc=0
                step_out="$(printf '%s\n' "$filtered" | grep -vF -- "$PF_CRON_TAG")" || step_rc=$?
                if [ "$step_rc" -gt 1 ]; then cron_err=1; else filtered="$step_out"; fi
            fi
            if [ "$cron_err" -eq 0 ] && [ -n "$filtered" ] && [ -n "$bin_clean" ]; then
                step_rc=0
                step_out="$(printf '%s\n' "$filtered" | grep -vE -- "$bin_re")" || step_rc=$?
                if [ "$step_rc" -gt 1 ]; then cron_err=1; else filtered="$step_out"; fi
            fi

            if [ "$cron_err" -ne 0 ]; then
                log_err "过滤 crontab 失败，已保留原 crontab 未做修改"
            else
                if [ -n "$filtered" ]; then
                    printf '%s\n' "$filtered" | crontab -
                else
                    crontab -r 2>/dev/null || true
                fi
                log_ok "已移除 setip 定时任务"
            fi
        else
            log_ok "已移除 setip 定时任务"
        fi
    fi

    # 2) 若配置目录存在则尝试获取并发锁等待在途任务结束
    local lock_held=0
    if [ -d "$orig_setip_dir" ]; then
        if _acquire_setip_lock; then
            lock_held=1
        else
            log_warn "获取并发锁超时，继续执行卸载清理"
        fi
    fi

    # 3) 移除 systemd 服务
    local unit_path="${orig_systemd_dir}/${SYSTEMD_UNIT}"
    if [ -f "$unit_path" ]; then
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            systemctl disable --now "$SYSTEMD_UNIT" >/dev/null 2>&1 || true
        fi
        rm -f -- "$unit_path"
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
        log_ok "已移除 systemd 服务: ${SYSTEMD_UNIT}"
    fi

    # 4) 清空防火墙表与端口转发表（含 sysctl 与 iptables 兼容规则）
    if ! clear_firewall_table; then
        log_warn "清空 GeoIP 防火墙表失败，继续执行后续卸载清理"
    fi
    if ! clear_forward_table; then
        log_warn "清空端口转发表失败，继续执行后续卸载清理"
    fi

    # 5) 释放锁文件句柄并切换工作目录至 /，防止当前工作目录在 /opt/geoip 下导致 EBUSY 或 getcwd 告警
    if [ "$lock_held" -eq 1 ]; then
        _release_setip_lock || true
    fi
    cd / 2>/dev/null || true

    # 6) 移除配置与缓存目录及可执行脚本
    if [ -d "$orig_setip_dir" ]; then
        if validate_safe_path "$orig_setip_dir"; then
            rm -rf -- "$orig_setip_dir"
            log_ok "已删除配置目录: ${orig_setip_dir}"
        else
            log_err "拒绝删除不安全的配置目录路径: ${orig_setip_dir}"
        fi
    fi

    if [ -f "$orig_bin_path" ]; then
        if validate_safe_path "$orig_bin_path"; then
            rm -f -- "$orig_bin_path"
            log_ok "已删除命令文件: ${orig_bin_path}"
        else
            log_err "拒绝删除不安全的命令文件路径: ${orig_bin_path}"
        fi
    fi

    if command -v nft >/dev/null 2>&1; then
        local legacy_tbl=""
        for legacy_tbl in geoip_region geoip_all; do
            if _nft_table_exists inet "$legacy_tbl"; then
                log_warn "检测到历史遗留旧表 table inet ${legacy_tbl} 仍存在，如需一并清除请执行: nft delete table inet ${legacy_tbl}"
            fi
        done
    fi

    log_ok "setip 已完全卸载！（NPM 目录 ${npm_out_dir_hint} 中的 .conf 文件已保留，避免影响正在引用的站点；如不再需要可手动删除）"
}

# ==================== 帮助与入口 ====================
print_help() {
    cat <<EOF
setip v${SETIP_VERSION} - Linux / Debian GeoIP 地区访问限制 & 端口转发管理工具 (nftables + NPM)

用法:
  setip                                        启动交互式管理菜单
  setip apply [--fw|--pf|--npm] [--refresh] [--cache] [--force]
                                               应用规则（无局部参数时更新 IP 库并全量同步；
                                               加 --cache 全量同步但优先复用本地缓存；
                                               指定 --fw/--pf/--npm 时默认复用缓存秒级生效，
                                               加 --refresh 强制联网刷新 IP 库）
  setip update [--force]                       强制联网更新 IP 库并全量同步（供 crontab 调用）
  setip pf-refresh                             仅刷新域名端口转发的 DNS 解析并按需更新规则
  setip test <IP> [端口]                       离线测试指定 IP 的归属地区及防火墙/NPM 放行结果
  setip npm-list                               查看 NPM 站点地区规则引用清单与站点引用状态
  setip status                                 查看模块同步状态、健康诊断、nftables 计数与日志
  setip detect-npm                             自动检测 NPM 安装方式与目录
  setip cleanup-legacy                         自动清理旧版 geoip_region / geoip_all 残留
  setip self-update                            更新 setip 到最新版本
  setip uninstall [--yes]                      完全卸载 setip（清空规则、转发、服务、cron 与配置）
  setip --version                              显示版本号
  setip --help                                 显示此帮助信息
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
            local is_update=0
            if [ "$cmd" = "update" ]; then
                is_update=1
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
                    --cache) cache_mode="prefer_cache" ;;
                    -h|--help) print_help; return 0 ;;
                    *) log_err "未知参数: $1"; return 1 ;;
                esac
                shift
            done
            if [ "$is_update" -eq 1 ] && [ "$((do_fw + do_pf + do_npm))" -gt 0 ]; then
                log_warn "update 子命令通常用于全量定时更新；将按指定模块执行局部同步"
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
                    _acquire_setip_lock || return 1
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
                log_err "配置文件 ${CONF_FILE} 不可读（可能需要 root 权限），请使用 'sudo setip npm-list' 运行"
                return 1
            fi
            load_config_readonly
            show_npm_cheatsheet
            ;;
        status)
            shift
            local arg_rc=0
            _check_no_extra_args "status" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            show_status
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
            load_config
            cleanup_legacy
            ;;
        self-update)
            shift
            local arg_rc=0
            _check_no_extra_args "self-update" "$@" || arg_rc=$?
            if [ "$arg_rc" -eq 2 ]; then return 0; elif [ "$arg_rc" -ne 0 ]; then return 1; fi
            self_update
            ;;
        uninstall)
            shift
            local auto_yes="0"
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --yes|-y) auto_yes="1" ;;
                    -h|--help) print_help; return 0 ;;
                    *) log_err "未知参数: $1"; return 1 ;;
                esac
                shift
            done
            uninstall_setip "$auto_yes"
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
