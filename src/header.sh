#!/bin/bash
# =====================================================================
# setip - Linux / Debian GeoIP 地区访问限制与端口转发管理工具
# 项目地址: https://github.com/yellowdking/setip
# =====================================================================
set -Eeuo pipefail

export PATH="${PATH:+${PATH}:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

SETIP_VERSION="1.2.0"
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
BASE_URL="${SETIP_BASE_URL:-https://metowolf.github.io/iplist/data}"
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

# NPM 检测结果变量
DETECTED_NPM_FOUND="no"
DETECTED_NPM_RUNTIME="none"
DETECTED_NPM_CONTAINER=""
DETECTED_NPM_DATA_DIR=""
DETECTED_NPM_OUT_DIR=""
DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
DETECTED_NPM_STATUS=""
DETECTED_NPM_MOUNT_TYPE=""

# 临时目录清理列表
CLEANUP_DIRS=()
cleanup_temp() {
    local d
    for d in ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}; do
        if [ -n "$d" ]; then
            rm -rf -- "$d" || true
        fi
    done
    CLEANUP_DIRS=()
}
if [ "${SETIP_LIB_ONLY:-0}" != "1" ]; then
    trap 'cleanup_temp' EXIT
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

# 显示美观的多列中文 34 省菜单
print_province_table() {
    printf '\n%s=== 中国 34 省级地区列表（可混用序号 / 简码 / 中文名 / 6位代码，逗号或空格分隔）===%s\n' "$C_CYAN" "$C_RESET"
    local rows=9 r c idx item num name short cell pad
    for ((r = 0; r < rows; r++)); do
        for ((c = 0; c < 4; c++)); do
            idx=$((c * rows + r))
            if [ "$idx" -lt "${#PROVINCE_LIST[@]}" ]; then
                item="${PROVINCE_LIST[$idx]}"
                IFS='|' read -r num _ name short <<< "$item"
                cell="$(printf '%2s) %s(%s)' "$num" "$name" "$short")"
                if [ "${#name}" -eq 3 ]; then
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
    local -a need_pkgs=()
    local cmd
    for cmd in curl python3 nft crontab; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            case "$cmd" in
                nft) need_pkgs+=(nftables) ;;
                crontab) need_pkgs+=(cron) ;;
                *) need_pkgs+=("$cmd") ;;
            esac
        fi
    done

    if [ "${#need_pkgs[@]}" -eq 0 ]; then
        return 0
    fi

    log_info "检测到缺失依赖，准备自动安装: ${need_pkgs[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_pkgs[@]}"
        log_ok "依赖安装完成"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "${need_pkgs[@]}"
        log_ok "依赖安装完成"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q "${need_pkgs[@]}"
        log_ok "依赖安装完成"
    else
        log_err "未找到支持的包管理器，请手动安装: ${need_pkgs[*]}"
        return 1
    fi
}

# ==================== 配置文件读写 ====================
escape_conf_val() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="${v//$'\n'/}"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//\$/\\\$}"
    v="${v//\`/\\\`}"
    printf '%s' "$v"
}

save_config() {
    mkdir -p "$SETIP_DIR" "$CACHE_DIR" || return 1
    local tmp_conf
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
        RULES=()
        PF_RULES=()
        # shellcheck source=/dev/null
        source "$CONF_FILE"
    else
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

    if [ -n "${SETIP_BASE_URL:-}" ]; then
        BASE_URL="$SETIP_BASE_URL"
    fi
}

load_config_readonly() {
    if [ -f "$CONF_FILE" ] && [ -r "$CONF_FILE" ]; then
        RULES=()
        PF_RULES=()
        # shellcheck source=/dev/null
        source "$CONF_FILE"
    elif [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
        log_warn "配置文件 ${CONF_FILE} 不可读（可能需要 root 权限），当前展示默认配置"
    fi

    if [ -n "${SETIP_BASE_URL:-}" ]; then
        BASE_URL="$SETIP_BASE_URL"
    fi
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

validate_safe_path() {
    local raw="${1:-}"
    [ -n "$raw" ] || return 1
    case "$raw" in
        *$'\n'*|*$'\r'*) return 1 ;;
    esac
    [[ "$raw" == /* ]] || return 1
    local p
    p="$(strip_trailing_slash "$raw")"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\//\/}"
    done
    p="$(strip_trailing_slash "$p")"
    case "$p" in
        */..|*/../*|*/.|*/./*) return 1 ;;
    esac
    [[ "$p" =~ ^/.+ ]] || return 1
    case "$p" in
        /|/etc|/usr|/var|/bin|/sbin|/lib|/lib64|/boot|/root|/home|/opt|/tmp|/proc|/sys|/dev|/run)
            return 1
            ;;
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
    local name="$1"
    [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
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
    local val
    val="$(normalize_list_input "${1:-}")"
    [ -z "$val" ] && return 0
    EXTRA_VAL="$val" python3 - <<'PY'
import ipaddress, os, sys
raw = os.environ["EXTRA_VAL"].strip()
for tok in raw.split():
    try:
        net = ipaddress.ip_network(tok, strict=False)
    except ValueError:
        sys.stderr.write(f"无效的 IP/CIDR: {tok}\n")
        sys.exit(1)
    if net.version != 4:
        sys.stderr.write(f"EXTRA_ALLOW 仅支持 IPv4 地址或网段，不支持 IPv6: {tok}\n")
        sys.exit(1)
PY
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
    local host="$1"
    [ -n "$host" ] || return 1
    if is_ipv4_addr "$host"; then
        return 0
    fi
    [ "${#host}" -le 253 ] || return 1
    [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
    [[ "$host" == .* || "$host" == *. || "$host" == *..* ]] && return 1
    local IFS='.'
    local -a labels=()
    local lbl
    read -ra labels <<< "$host"
    [ "${#labels[@]}" -ge 1 ] || return 1
    for lbl in "${labels[@]}"; do
        [ "${#lbl}" -ge 1 ] && [ "${#lbl}" -le 63 ] || return 1
        [[ "$lbl" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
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

# 检查监听端口是否已在现有端口转发规则中存在（可选跳过索引 skip_idx）
pf_port_exists() {
    local check_port="$1"
    local skip_idx="${2:--1}"
    local i r lport
    for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
        [ "$i" -eq "$skip_idx" ] && continue
        r="${PF_RULES[$i]}"
        IFS='|' read -r lport _ <<< "$r"
        if [ "$lport" = "$check_port" ]; then
            return 0
        fi
    done
    return 1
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
            while IFS= read -r line || [ -n "$line" ]; do
                case "$line" in
                    SSH_CONNECTION=*)
                        if [ -z "$found_conn" ] && [ -n "${line#SSH_CONNECTION=}" ]; then
                            found_conn="$line"
                        fi
                        ;;
                    SSH_CLIENT=*)
                        if [ -z "$found_cli" ] && [ -n "${line#SSH_CLIENT=}" ]; then
                            found_cli="$line"
                        fi
                        ;;
                esac
            done < <({ tr '\0' '\n' < "/proc/${p}/environ"; } 2>/dev/null || true)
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

    # 检查 systemd socket 激活模式（Ubuntu 22.10+/Debian ssh.socket）
    if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        local sock_unit sock_out sock_line
        for sock_unit in ssh.socket sshd.socket; do
            if systemctl is-active -q "$sock_unit" 2>/dev/null; then
                sock_out="$(systemctl show -p Listen --value "$sock_unit" 2>/dev/null || true)"
                if [ -n "$sock_out" ]; then
                    while IFS= read -r sock_line || [ -n "$sock_line" ]; do
                        sock_line="${sock_line#Listen=}"
                        sock_line="${sock_line%% *}"
                        p=""
                        if [[ "$sock_line" =~ ^([0-9]+)$ ]]; then
                            p="${BASH_REMATCH[1]}"
                        elif [[ "$sock_line" =~ :([0-9]+)$ ]]; then
                            p="${BASH_REMATCH[1]}"
                        fi
                        if [ -n "$p" ] && is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                            seen[$p]=1
                            ports+=("$p")
                        fi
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
                line="${line%$'\r'}"
                p=""
                if [[ "$line" =~ ^[Pp]ort[[:space:]]+([0-9]+)$ ]]; then
                    p="${BASH_REMATCH[1]}"
                elif [[ "$line" =~ ^[Ll]isten[Aa]ddress[[:space:]]+\[[0-9A-Za-z:.%_-]+\]:([0-9]+)$ ]]; then
                    p="${BASH_REMATCH[1]}"
                elif [[ "$line" =~ ^[Ll]isten[Aa]ddress[[:space:]]+([0-9]{1,3}\.){3}[0-9]{1,3}:([0-9]+)$ ]]; then
                    p="${BASH_REMATCH[2]}"
                fi
                if [ -n "$p" ] && is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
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
                line="${line%$'\r'}"
                line="${line%%#*}"
                p=""
                if [[ "$line" =~ ^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]=]+([0-9]+)[[:space:]]*$ ]]; then
                    p="${BASH_REMATCH[1]}"
                elif [[ "$line" =~ ^[[:space:]]*[Ll][Ii][Ss][Tt][Ee][Nn][Aa][Dd][Dd][Rr][Ee][Ss][Ss][[:space:]=]+\[[0-9A-Za-z:.%_-]+\]:([0-9]+)[[:space:]]*$ ]]; then
                    p="${BASH_REMATCH[1]}"
                elif [[ "$line" =~ ^[[:space:]]*[Ll][Ii][Ss][Tt][Ee][Nn][Aa][Dd][Dd][Rr][Ee][Ss][Ss][[:space:]=]+([0-9]{1,3}\.){3}[0-9]{1,3}:([0-9]+)[[:space:]]*$ ]]; then
                    p="${BASH_REMATCH[2]}"
                fi
                if [ -n "$p" ] && is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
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
