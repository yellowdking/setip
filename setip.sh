#!/bin/bash
# =====================================================================
# setip - Linux / Debian GeoIP 地区访问限制与端口转发管理工具
# 项目地址: https://github.com/yellowdking/setip
# =====================================================================
set -Eeuo pipefail

export PATH="${PATH:+${PATH}:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

SETIP_VERSION="1.0.1"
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

# NPM 检测结果变量
DETECTED_NPM_FOUND="no"
DETECTED_NPM_RUNTIME="none"
DETECTED_NPM_CONTAINER=""
DETECTED_NPM_DATA_DIR=""
DETECTED_NPM_OUT_DIR=""
DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"

# 临时目录清理列表
CLEANUP_DIRS=()
cleanup_temp() {
    local d
    for d in ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}; do
        [ -n "$d" ] && rm -rf "$d"
    done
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
    if [ -n "${PROV_NAME_TO_SHORT[$stripped]:-}" ]; then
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
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//\$/\\\$}"
    v="${v//\`/\\\`}"
    printf '%s' "$v"
}

save_config() {
    mkdir -p "$SETIP_DIR" "$CACHE_DIR"
    local tmp_conf="${CONF_FILE}.tmp.$$"
    {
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
    } > "$tmp_conf"
    mv "$tmp_conf" "$CONF_FILE"
    chmod 0644 "$CONF_FILE"
}

load_config() {
    mkdir -p "$SETIP_DIR" "$CACHE_DIR"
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
        save_config
    fi

    if [ -n "${SETIP_BASE_URL:-}" ]; then
        BASE_URL="$SETIP_BASE_URL"
    fi
}

# ==================== 规则分类、端口与地址校验辅助 ====================
is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

is_port_target() {
    local target="$1"
    local -a toks=()
    local t
    read -ra toks <<< "$target"
    [ "${#toks[@]}" -eq 0 ] && return 1
    for t in "${toks[@]}"; do
        if ! is_valid_port "$t"; then
            return 1
        fi
    done
    return 0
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
    local val="$1"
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
    local i r target t
    local -a toks=()
    for ((i = 0; i < ${#RULES[@]}; i++)); do
        [ "$i" -eq "$skip_idx" ] && continue
        r="${RULES[$i]}"
        IFS='|' read -r _ target <<< "$r"
        if is_port_target "$target"; then
            read -ra toks <<< "$target"
            for t in "${toks[@]}"; do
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
    local r codes target t
    local -a toks=() kept=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if is_port_target "$target"; then
            read -ra toks <<< "$target"
            kept=()
            for t in "${toks[@]}"; do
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

# 检测当前活跃/配置的 SSH 端口（空格分隔输出，默认回退 22）
detect_ssh_ports() {
    local -a ports=()
    local -A seen=()
    local p line cfg

    if [ -n "${SSH_CONNECTION:-}" ]; then
        local -a conn_parts=()
        read -ra conn_parts <<< "$SSH_CONNECTION"
        if [ "${#conn_parts[@]}" -ge 4 ]; then
            p="${conn_parts[3]}"
            if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                seen[$p]=1
                ports+=("$p")
            fi
        fi
    fi

    if [ -n "${SSH_CLIENT:-}" ]; then
        local -a client_parts=()
        read -ra client_parts <<< "$SSH_CLIENT"
        if [ "${#client_parts[@]}" -ge 3 ]; then
            p="${client_parts[2]}"
            if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                seen[$p]=1
                ports+=("$p")
            fi
        fi
    fi

    local sshd_out=""
    if command -v sshd >/dev/null 2>&1; then
        sshd_out="$(sshd -T 2>/dev/null || true)"
        if [ -n "$sshd_out" ]; then
            while IFS= read -r line; do
                if [[ "$line" =~ ^[Pp]ort[[:space:]]+([0-9]+)$ ]]; then
                    p="${BASH_REMATCH[1]}"
                    if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                        seen[$p]=1
                        ports+=("$p")
                    fi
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
            local subcfg
            shopt -s nullglob
            for subcfg in "${sshd_cfg}.d"/*.conf; do
                [ -r "$subcfg" ] && cfg_files+=("$subcfg")
            done
            shopt -u nullglob
        fi
        for cfg in ${cfg_files[@]+"${cfg_files[@]}"}; do
            while IFS= read -r line; do
                line="${line%%#*}"
                if [[ "$line" =~ ^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]=]+([0-9]+)[[:space:]]*$ ]]; then
                    p="${BASH_REMATCH[1]}"
                    if is_valid_port "$p" && [ -z "${seen[$p]:-}" ]; then
                        seen[$p]=1
                        ports+=("$p")
                    fi
                fi
            done < "$cfg"
        done
    fi

    if [ "${#ports[@]}" -eq 0 ]; then
        ports=("22")
    fi

    printf '%s\n' "${ports[*]}"
}

# ==================== 防火墙、端口转发、回滚、Systemd/Cron 与旧版清理 ====================

clear_firewall_table() {
    if command -v nft >/dev/null 2>&1; then
        if nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
            nft delete table inet "$NFT_TABLE"
            log_ok "已清空 nftables 表: table inet ${NFT_TABLE}"
        fi
    fi
    if [ -f "$RULES_NFT" ]; then
        rm -f "$RULES_NFT"
        log_info "已移除离线规则文件: ${RULES_NFT}"
    fi
}

sync_forward_sysctl() {
    local enable="${1:-0}"
    if [ "$SETIP_SKIP_SYSCTL" = "1" ]; then
        return 0
    fi

    if [ "$enable" = "1" ]; then
        mkdir -p "$SETIP_SYSCTL_DIR"
        cat > "$SYSCTL_PF_FILE" <<'EOF'
# Managed by setip - enable IPv4 forwarding for port forwarding rules
net.ipv4.ip_forward = 1
EOF
        chmod 0644 "$SYSCTL_PF_FILE"
        if command -v sysctl >/dev/null 2>&1; then
            sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
        fi
    else
        if [ -f "$SYSCTL_PF_FILE" ]; then
            rm -f "$SYSCTL_PF_FILE"
            log_info "已移除转发内核配置文件: ${SYSCTL_PF_FILE}"
        fi
    fi
}

clear_forward_table() {
    if command -v nft >/dev/null 2>&1; then
        if nft list table ip "$PF_NFT_TABLE" >/dev/null 2>&1; then
            nft delete table ip "$PF_NFT_TABLE"
            log_ok "已清空 nftables 端口转发表: table ip ${PF_NFT_TABLE}"
        fi
    fi
    if [ -f "$PF_NFT" ]; then
        rm -f "$PF_NFT"
        log_info "已移除离线端口转发规则文件: ${PF_NFT}"
    fi
    if [ -f "$PF_DNS_STATE" ]; then
        rm -f "$PF_DNS_STATE"
    fi
    sync_forward_sysctl 0
}

sync_systemd() {
    if [ "$SETIP_SKIP_SYSTEMD" = "1" ]; then
        return 0
    fi
    local unit_path="${SETIP_SYSTEMD_DIR}/${SYSTEMD_UNIT}"
    mkdir -p "$SETIP_SYSTEMD_DIR"
    local nft_bin
    nft_bin="$(command -v nft 2>/dev/null || printf '/usr/sbin/nft')"

    cat > "$unit_path" <<EOF
[Unit]
Description=Load setip GeoIP & Port Forwarding nftables rules (offline)
After=network-pre.target docker.service
ConditionPathExists=|${RULES_NFT}
ConditionPathExists=|${PF_NFT}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -ec 'if [ -f "${RULES_NFT}" ]; then "${nft_bin}" -f "${RULES_NFT}"; fi; if [ -f "${PF_NFT}" ]; then "${nft_bin}" -f "${PF_NFT}"; fi'

[Install]
WantedBy=multi-user.target
EOF

    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$SYSTEMD_UNIT" >/dev/null 2>&1 || true
    fi
}

has_pf_domain_rules() {
    [ "$ENABLE_PF" = "yes" ] || return 1
    local r thost
    for r in ${PF_RULES[@]+"${PF_RULES[@]}"}; do
        [ -z "$r" ] && continue
        IFS='|' read -r _ thost _ <<< "$r"
        thost="${thost#"${thost%%[![:space:]]*}"}"
        thost="${thost%"${thost##*[![:space:]]}"}"
        [ -z "$thost" ] && continue
        if ! is_ipv4_addr "$thost"; then
            return 0
        fi
    done
    return 1
}

sync_cron() {
    if [ "$SETIP_SKIP_CRON" = "1" ]; then
        return 0
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        return 0
    fi

    local current="" filtered=""
    current="$(crontab -l 2>/dev/null || true)"
    if [ -n "$current" ]; then
        local escaped_bin="${SETIP_BIN_PATH//./\\.}"
        filtered="$(printf '%s\n' "$current" \
            | grep -vF "$CRON_TAG" \
            | grep -vF "$PF_CRON_TAG" \
            | grep -vE "${escaped_bin}[[:space:]]+(update|pf-refresh)" || true)"
    fi

    local new_tab="$filtered"

    if [ "$ENABLE_CRON" = "yes" ]; then
        local geoip_line="${CRON_SCHEDULE} ${SETIP_BIN_PATH} update >> ${LOG_FILE} 2>&1 ${CRON_TAG}"
        if [ -n "$new_tab" ]; then
            new_tab="${new_tab}"$'\n'"${geoip_line}"
        else
            new_tab="$geoip_line"
        fi
    fi

    if [ "$ENABLE_PF" = "yes" ] && [ "$PF_DNS_CRON" = "yes" ] && has_pf_domain_rules; then
        local pf_line="*/5 * * * * ${SETIP_BIN_PATH} pf-refresh >> ${PF_LOG_FILE} 2>&1 ${PF_CRON_TAG}"
        if [ -n "$new_tab" ]; then
            new_tab="${new_tab}"$'\n'"${pf_line}"
        else
            new_tab="$pf_line"
        fi
    fi

    if [ -n "$new_tab" ]; then
        printf '%s\n' "$new_tab" | crontab -
    else
        crontab -r 2>/dev/null || true
    fi
}

# ==================== 旧版残留检测与清理 ====================

get_npm_proxy_host_dir() {
    if [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
        printf '%s' "$SETIP_NPM_PROXY_HOST_DIR"
        return 0
    fi
    local data_dir
    data_dir="$(dirname "${NPM_OUT_DIR%/}")"
    printf '%s/nginx/proxy_host' "$data_dir"
}

find_proxy_host_refs() {
    local fname="$1"
    local ph_dir
    ph_dir="$(get_npm_proxy_host_dir)"
    if [ ! -d "$ph_dir" ]; then
        return 1
    fi
    local escaped="${fname//./\\.}"
    local matches
    matches="$(grep -lE "include[[:space:]]+[^;]*[/[:space:]]${escaped}[[:space:]]*;" "$ph_dir"/*.conf 2>/dev/null || true)"
    if [ -n "$matches" ]; then
        printf '%s' "$matches"
        return 0
    fi
    return 1
}

detect_legacy_items() {
    local -a items=()
    if command -v nft >/dev/null 2>&1; then
        if nft list table inet geoip_region >/dev/null 2>&1; then
            items+=("nftables 旧表: table inet geoip_region")
        fi
        if nft list table inet geoip_all >/dev/null 2>&1; then
            items+=("nftables 旧表: table inet geoip_all")
        fi
    fi
    if [ -f "${SETIP_SYSTEMD_DIR}/geoip-region.service" ]; then
        items+=("systemd 旧服务: ${SETIP_SYSTEMD_DIR}/geoip-region.service")
    fi
    if [ -f "${SETIP_SYSTEMD_DIR}/geoip-all.service" ]; then
        items+=("systemd 旧服务: ${SETIP_SYSTEMD_DIR}/geoip-all.service")
    fi
    if [ -d "$SETIP_LEGACY_ROOT_DIR" ]; then
        items+=("旧版目录: ${SETIP_LEGACY_ROOT_DIR}")
    fi
    if [ -f "${SETIP_DIR}/update.sh" ]; then
        items+=("旧版更新脚本: ${SETIP_DIR}/update.sh")
    fi
    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local ctab escaped_legacy escaped_dir legacy_cron_re
        ctab="$(crontab -l 2>/dev/null || true)"
        escaped_legacy="${SETIP_LEGACY_ROOT_DIR//./\\.}"
        escaped_dir="${SETIP_DIR//./\\.}"
        legacy_cron_re="(/root/geoip|${escaped_legacy}|${escaped_dir}/update\.sh|geoip-region|geoip-all)"
        if printf '%s\n' "$ctab" | grep -qE "$legacy_cron_re"; then
            items+=("旧版 crontab 定时任务")
        fi
    fi
    if [ -d "$NPM_OUT_DIR" ]; then
        local f base
        shopt -s nullglob
        for f in "$NPM_OUT_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9].conf "$NPM_OUT_DIR"/allow.conf; do
            [ -f "$f" ] || continue
            base="$(basename "$f")"
            items+=("旧版 NPM 规则文件: ${NPM_OUT_DIR}/${base}")
        done
        shopt -u nullglob
    fi

    if [ "${#items[@]}" -gt 0 ]; then
        printf '%s\n' "${items[@]}"
        return 0
    fi
    return 1
}

cleanup_legacy() {
    local cleaned=0
    if command -v nft >/dev/null 2>&1; then
        local tbl
        for tbl in geoip_region geoip_all; do
            if nft list table inet "$tbl" >/dev/null 2>&1; then
                nft delete table inet "$tbl"
                log_ok "已删除旧 nftables 表: table inet ${tbl}"
                cleaned=$((cleaned + 1))
            fi
        done
    fi

    local svc svc_path
    for svc in geoip-region.service geoip-all.service; do
        svc_path="${SETIP_SYSTEMD_DIR}/${svc}"
        if [ -f "$svc_path" ]; then
            if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
                systemctl disable --now "$svc" >/dev/null 2>&1 || true
            fi
            rm -f "$svc_path"
            log_ok "已移除旧 systemd 服务: ${svc}"
            cleaned=$((cleaned + 1))
        fi
    done
    if [ "$cleaned" -gt 0 ] && [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    if [ -d "$SETIP_LEGACY_ROOT_DIR" ]; then
        rm -rf "$SETIP_LEGACY_ROOT_DIR"
        log_ok "已删除旧版目录: ${SETIP_LEGACY_ROOT_DIR}"
        cleaned=$((cleaned + 1))
    fi

    if [ -f "${SETIP_DIR}/update.sh" ]; then
        rm -f "${SETIP_DIR}/update.sh"
        log_ok "已删除旧版更新脚本: ${SETIP_DIR}/update.sh"
        cleaned=$((cleaned + 1))
    fi

    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local ctab filtered escaped_legacy escaped_dir legacy_cron_re
        ctab="$(crontab -l 2>/dev/null || true)"
        escaped_legacy="${SETIP_LEGACY_ROOT_DIR//./\\.}"
        escaped_dir="${SETIP_DIR//./\\.}"
        legacy_cron_re="(/root/geoip|${escaped_legacy}|${escaped_dir}/update\.sh|geoip-region|geoip-all)"
        if printf '%s\n' "$ctab" | grep -qE "$legacy_cron_re"; then
            filtered="$(printf '%s\n' "$ctab" | grep -vE "$legacy_cron_re" || true)"
            if [ -n "$filtered" ]; then
                printf '%s\n' "$filtered" | crontab -
            else
                crontab -r 2>/dev/null || true
            fi
            log_ok "已清理旧版 crontab 定时任务"
            cleaned=$((cleaned + 1))
        fi
    fi

    if [ -d "$NPM_OUT_DIR" ]; then
        local f base refs
        shopt -s nullglob
        for f in "$NPM_OUT_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9].conf "$NPM_OUT_DIR"/allow.conf; do
            [ -f "$f" ] || continue
            base="$(basename "$f")"
            if refs="$(find_proxy_host_refs "$base")"; then
                log_warn "跳过删除旧文件 ${base}：仍被 NPM 站点配置引用 (${refs//$'\n'/, })，请先在 NPM 面板修改为简码文件名！"
            else
                rm -f "$f"
                log_ok "已清理未被引用的旧版 NPM 规则文件: ${base}"
                cleaned=$((cleaned + 1))
            fi
        done
        shopt -u nullglob
    fi

    if [ "$cleaned" -eq 0 ]; then
        log_info "未发现需要清理的旧版残留"
    else
        log_ok "旧版残留清理完成（共处理 ${cleaned} 项）"
    fi
}

# ==================== 核心下载、生成、回滚与应用逻辑 ====================

download_ip_lists() {
    local src_dir="$1"
    local -A need_codes=()
    local item code

    if [ "$ENABLE_NPM" = "yes" ] && [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ code _ _ <<< "$item"
            need_codes[$code]=1
        done
    fi

    local r codes_str tok resolved mapped
    local -a carr=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes_str _ <<< "$r"
        IFS=',' read -ra carr <<< "$codes_str"
        for tok in ${carr[@]+"${carr[@]}"}; do
            tok="${tok// /}"
            [ -z "$tok" ] && continue
            if resolved="$(resolve_region_token "$tok" 2>/dev/null)"; then
                mapped="${PROV_SHORT_TO_CODE[$resolved]:-}"
                if [[ "$mapped" =~ ^[0-9]{6}$ ]]; then
                    need_codes[$mapped]=1
                fi
            fi
        done
    done

    local -a curl_args=(-fsSL -Z --parallel-max 8 --retry 2 --connect-timeout 10 --max-time 180)
    if [ -n "$PROXY" ]; then
        curl_args+=(-x "$PROXY")
    fi

    local -a dl_args=(
        "${BASE_URL}/special/china.txt" -o "${src_dir}/china.txt"
        "${BASE_URL}/country/CN.txt" -o "${src_dir}/cn.txt"
    )
    local c
    if [ "${#need_codes[@]}" -gt 0 ]; then
        for c in "${!need_codes[@]}"; do
            dl_args+=("${BASE_URL}/cncity/${c}.txt" -o "${src_dir}/${c}.txt")
        done
    fi

    log_info "正在并发下载 IP 名单（数据源: ${BASE_URL}）..."
    if curl "${curl_args[@]}" "${dl_args[@]}"; then
        mkdir -p "$CACHE_DIR"
        cp -a "${src_dir}"/*.txt "${CACHE_DIR}/"
        log_ok "IP 名单下载成功并已更新缓存"
        return 0
    else
        log_warn "IP 名单下载不完整，回退使用本地缓存: ${CACHE_DIR}"
        if [ -s "${CACHE_DIR}/china.txt" ]; then
            cp -a "${CACHE_DIR}"/*.txt "${src_dir}/" 2>/dev/null || true
            return 0
        fi
        log_err "本地缓存中无可用名单文件，无法继续！"
        return 1
    fi
}

run_python_generator() {
    local src_dir="$1"
    local gen_npm="$2"
    local out_nft="$3"
    local out_pf_nft="$4"
    local out_meta="$5"
    local out_pf_dns_state="$6"
    local pf_only="${7:-0}"
    local rules_str=""
    local pf_rules_str=""
    local detected_ssh_ports=""

    if [ "${#RULES[@]}" -gt 0 ]; then
        rules_str="$(printf '%s\n' "${RULES[@]}")"
    fi
    if [ "${#PF_RULES[@]}" -gt 0 ]; then
        pf_rules_str="$(printf '%s\n' "${PF_RULES[@]}")"
    fi
    detected_ssh_ports="$(detect_ssh_ports 2>/dev/null || true)"

    RULES_STR="$rules_str" \
    PF_RULES_STR="$pf_rules_str" \
    SRC_DIR="$src_dir" \
    GEN_NPM="$gen_npm" \
    OUT_NFT="$out_nft" \
    OUT_PF_NFT="$out_pf_nft" \
    OUT_META="$out_meta" \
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
    SSH_CONNECTION="${SSH_CONNECTION:-}" \
    SSH_CLIENT="${SSH_CLIENT:-}" \
    DETECTED_SSH_PORTS="$detected_ssh_ports" \
    PF_ONLY="$pf_only" \
    SETIP_MOCK_DNS_MAP="${SETIP_MOCK_DNS_MAP:-}" \
    python3 - <<'PY'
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


def parse_port(tok: str, label: str = "端口") -> str:
    t = tok.strip()
    if not t.isdigit():
        raise SystemExit(f"无效的{label}: {tok}")
    val = int(t)
    if val < 1 or val > 65535:
        raise SystemExit(f"{label}超出范围 (1-65535): {tok}")
    return str(val)


def normalize_region(tok: str) -> str:
    t = tok.strip()
    tl = t.lower()
    if tl in SHORT_TO_CODE:
        return tl
    if tl in CODE_TO_SHORT:
        return CODE_TO_SHORT[tl]
    if t in NAME_TO_SHORT:
        return NAME_TO_SHORT[t]
    raise SystemExit(f"未知的地区代码: {tok}")


def load_and_collapse(src: Path, shorts):
    nets = []
    for s in shorts:
        file_key = SHORT_TO_CODE[s]
        p = src / f"{file_key}.txt"
        if not p.exists():
            raise SystemExit(f"缺少名单文件：{p}")
        with open(p, encoding="utf-8") as f:
            for line in f:
                v = line.strip()
                if not v or v.startswith("#"):
                    continue
                n = ipaddress.ip_network(v, strict=False)
                if n.version == 4:
                    nets.append(n)
    collapsed = list(ipaddress.collapse_addresses(nets))
    if len(collapsed) < 5:
        raise SystemExit(
            f"地区 {shorts} 网段数异常（仅 {len(collapsed)} 条，小于安全阈值 5），中止更新"
        )
    return collapsed


def parse_extra_allow(extra_str: str):
    extra_v4 = []
    for tok in extra_str.split():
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
                f"        elements = {{ {', '.join(map(str, extra_v4))} }}\n"
                f"    }}\n"
            )
        f.write("    chain prerouting {\n")
        f.write("        type filter hook prerouting priority -150; policy accept;\n")
        f.write("        ct state established,related accept\n")
        f.write('        iifname "lo" accept\n')
        if local_allow:
            f.write(
                "        ip saddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept\n"
            )
            if ipv6_drop:
                f.write("        ip6 saddr { ::1/128, fe80::/10, fc00::/7 } accept\n")
        if extra_v4:
            f.write("        ip saddr @extra accept\n")
        for proto in ("tcp", "udp"):
            for set_name, _, ports, _ in fw_rules:
                f.write(
                    f"        {proto} dport {port_expr(ports)} ip saddr != @{set_name} drop\n"
                )
            if ipv6_drop and all_ports:
                f.write(
                    f"        meta nfproto ipv6 {proto} dport {port_expr(all_ports)} drop\n"
                )
        f.write("    }\n")
        f.write("}\n")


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
            return {str(k): str(v) for k, v in data.items()}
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
    return {str(k).strip().lower(): str(v).strip() for k, v in data.items()}


def validate_ipv4_str(ip_str: str, context: str) -> str:
    try:
        addr = ipaddress.ip_address(ip_str)
    except ValueError:
        raise SystemExit(f"{context} 解析结果不是有效 IP 地址: {ip_str}")
    if addr.version != 4:
        raise SystemExit(f"{context} 仅支持 IPv4 地址，不支持 IPv6: {ip_str}")
    return str(addr)


def resolve_pf_host(host: str, mock_dns_map, cached_dns_map):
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
        return str(addr), False

    # Domain name resolution
    host_lower = host.lower()
    if host_lower in mock_dns_map:
        resolved = validate_ipv4_str(
            mock_dns_map[host_lower], f"Mock DNS ({host})"
        )
        return resolved, True

    try:
        infos = socket.getaddrinfo(host, None, socket.AF_INET)
        ips = sorted({info[4][0] for info in infos if info and info[4]})
        if ips:
            resolved = validate_ipv4_str(ips[0], f"域名 {host}")
            return resolved, True
        raise OSError("未返回任何 IPv4 A 记录")
    except OSError as exc:
        cached = cached_dns_map.get(host)
        if cached is None:
            for k, v in cached_dns_map.items():
                if k.lower() == host_lower:
                    cached = v
                    break
        if cached:
            resolved = validate_ipv4_str(cached, f"缓存 DNS ({host})")
            print(
                f"[WARN] 域名 {host} DNS 解析失败 ({exc})，回退使用缓存 IP: {resolved}",
                file=sys.stderr,
            )
            return resolved, True
        raise SystemExit(f"端口转发目标域名 {host} DNS 解析失败且无可用缓存: {exc}")


def parse_and_resolve_pf_rules(pf_rules_str: str, mock_dns_map, cached_dns_map):
    pf_rules = []
    pf_dns_map = {}
    used_lport_proto = {}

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

        protos = ["tcp", "udp"] if proto == "both" else [proto]
        for p in protos:
            key = (lport, p)
            if key in used_lport_proto:
                raise SystemExit(
                    f"端口转发冲突：监听端口 {lport}/{p} 被重复配置！"
                )
            used_lport_proto[key] = line

        resolved_ip, is_domain = resolve_pf_host(thost, mock_dns_map, cached_dns_map)
        if is_domain:
            pf_dns_map[thost] = resolved_ip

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


def write_pf_nft(out_pf_nft: Path, pf_nft_table: str, pf_rules):
    out_pf_nft.parent.mkdir(parents=True, exist_ok=True)
    # Deduplicate target tuples for postrouting & forward while preserving order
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
                    f"        {p} dport {r['lport']} dnat to {r['resolved_ip']}:{r['tport']}\n"
                )
        f.write("    }\n")
        f.write("    chain postrouting {\n")
        f.write("        type nat hook postrouting priority 110; policy accept;\n")
        for resolved_ip, p, tport in unique_targets:
            f.write(
                f"        ip daddr {resolved_ip} {p} dport {tport} masquerade\n"
            )
        f.write("    }\n")
        f.write("    chain forward {\n")
        f.write("        type filter hook forward priority -10; policy accept;\n")
        f.write("        ct state established,related accept\n")
        for resolved_ip, p, tport in unique_targets:
            f.write(
                f"        ip daddr {resolved_ip} {p} dport {tport} accept\n"
            )
        f.write("    }\n")
        f.write("}\n")


def analyze_ssh_lockout(
    fw_enabled: bool,
    fw_rules,
    all_fw_ports,
    extra_v4,
    local_allow: bool,
    ipv6_drop: bool,
):
    ssh_risk = "none"
    ssh_client_ip = ""
    ssh_server_port = ""

    ssh_conn = os.environ.get("SSH_CONNECTION", "").strip()
    ssh_cli = os.environ.get("SSH_CLIENT", "").strip()
    if ssh_conn:
        sp = ssh_conn.split()
        if len(sp) >= 4:
            ssh_client_ip, ssh_server_port = sp[0], sp[3]
    elif ssh_cli:
        sp = ssh_cli.split()
        if len(sp) >= 3:
            ssh_client_ip, ssh_server_port = sp[0], sp[2]

    if ssh_server_port.isdigit():
        ssh_server_port = str(int(ssh_server_port))

    detected_ports = set()
    for tok in os.environ.get("DETECTED_SSH_PORTS", "").split():
        if tok.isdigit() and 1 <= int(tok) <= 65535:
            detected_ports.add(str(int(tok)))
    if ssh_server_port:
        detected_ports.add(ssh_server_port)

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
    fw_enabled = os.environ.get("ENABLE_FW", "yes").strip().lower() == "yes"
    npm_enabled = os.environ.get("ENABLE_NPM", "no").strip().lower() == "yes"
    npm_all_provinces = (
        os.environ.get("NPM_ALL_PROVINCES", "yes").strip().lower() == "yes"
    )
    pf_enabled = os.environ.get("ENABLE_PF", "yes").strip().lower() == "yes"
    local_allow = os.environ.get("LOCAL_ALLOW", "yes").strip().lower() == "yes"
    ipv6_drop = os.environ.get("IPV6_MODE", "drop").strip().lower() == "drop"

    nft_table = os.environ.get("NFT_TABLE", "setip_geoip").strip() or "setip_geoip"
    pf_nft_table = (
        os.environ.get("PF_NFT_TABLE", "setip_forward").strip() or "setip_forward"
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

            raw_codes = [c.strip() for c in parts[0].split(",") if c.strip()]
            shorts = []
            for rc in raw_codes:
                s = normalize_region(rc)
                if s not in shorts:
                    shorts.append(s)
            if not shorts:
                raise SystemExit(f"规则缺少有效地区：{line}")

            target = parts[1]
            tokens = target.split()

            if all(t.isdigit() and 1 <= int(t) <= 65535 for t in tokens):
                norm_ports = []
                for t in tokens:
                    p = str(int(t))
                    if p in used_ports:
                        raise SystemExit(f"端口冲突：端口 {p} 被重复配置！")
                    used_ports[p] = line
                    norm_ports.append(p)
                if fw_enabled:
                    nets = load_and_collapse(src, shorts)
                    fw_rules.append((f"fw_{idx}", nets, norm_ports, shorts))
            else:
                if not re.fullmatch(r"[A-Za-z0-9_-]+", target):
                    raise SystemExit(
                        f"无效的 NPM 组名 '{target}'（仅支持字母、数字、下划线、横杠）"
                    )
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
        pf_rules, pf_dns_map = parse_and_resolve_pf_rules(
            os.environ.get("PF_RULES_STR", ""),
            mock_dns_map,
            cached_dns_map,
        )
        if pf_rules and out_pf_nft_str:
            write_pf_nft(Path(out_pf_nft_str), pf_nft_table, pf_rules)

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
PY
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

apply_nft_with_rollback() {
    local final_nft="$1"
    local ssh_port_covered="${2:-False}"

    nft -c -f "$final_nft"

    local rb_dir
    rb_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-rb.XXXXXX")"
    local prev_backup="${rb_dir}/prev.nft"
    local rb_marker="${rb_dir}/pending"
    local has_prev=0
    if [ -f "$RULES_NFT" ]; then
        cp -a "$RULES_NFT" "$prev_backup"
        has_prev=1
    fi

    install -m 0644 "$final_nft" "$RULES_NFT"
    if ! nft -f "$RULES_NFT"; then
        log_err "加载 nftables 规则失败，正在恢复之前的规则..."
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            install -m 0644 "$prev_backup" "$RULES_NFT" || true
            nft -f "$RULES_NFT" >/dev/null 2>&1 || true
        else
            rm -f "$RULES_NFT"
        fi
        rm -rf "$rb_dir"
        return 1
    fi

    local need_rollback=0
    if { [ "$ssh_port_covered" = "True" ] || [ "$ssh_port_covered" = "true" ]; } \
        && [ "$ENABLE_SSH_ROLLBACK" = "yes" ] \
        && [ -t 0 ] \
        && [ "$SETIP_FORCE" != "1" ]; then
        need_rollback=1
    fi

    if [ "$need_rollback" -eq 0 ]; then
        rm -rf "$rb_dir"
        log_ok "nftables 规则已原子替换并生效（表: table inet ${NFT_TABLE}）"
        return 0
    fi

    local rb_timeout="${SSH_ROLLBACK_TIMEOUT:-60}"
    if ! [[ "$rb_timeout" =~ ^[0-9]+$ ]] || [ "$rb_timeout" -lt 5 ]; then
        rb_timeout=60
    fi

    : > "$rb_marker"
    (
        trap '' HUP
        sleep "$rb_timeout"
        if [ -f "$rb_marker" ]; then
            if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
                install -m 0644 "$prev_backup" "$RULES_NFT" >/dev/null 2>&1 || true
                nft -f "$RULES_NFT" >/dev/null 2>&1 || true
            else
                if command -v nft >/dev/null 2>&1 && nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
                    nft delete table inet "$NFT_TABLE" >/dev/null 2>&1 || true
                fi
                rm -f "$RULES_NFT" >/dev/null 2>&1 || true
            fi
            rm -rf "$rb_dir" >/dev/null 2>&1 || true
        fi
    ) </dev/null >/dev/null 2>&1 &
    local rb_pid=$!

    log_warn "检测到当前规则包含 SSH 端口，已启动 ${rb_timeout} 秒自动回滚保护！"
    printf '防火墙已生效，请在 %s 秒内新开一个 SSH 窗口测试连通性；确认正常后输入 ok 并回车保留规则（超时将自动回滚，防止锁死）: ' "$rb_timeout"
    local confirm=""
    if read -r -t "$rb_timeout" confirm && [[ "${confirm,,}" =~ ^(ok|y|yes)$ ]]; then
        rm -f "$rb_marker"
        kill "$rb_pid" 2>/dev/null || true
        rm -rf "$rb_dir"
        log_ok "已确认 SSH 连通性正常，保留当前防火墙规则（表: table inet ${NFT_TABLE}）"
        return 0
    fi

    printf '\n'
    rm -f "$rb_marker"
    kill "$rb_pid" 2>/dev/null || true
    if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
        install -m 0644 "$prev_backup" "$RULES_NFT"
        nft -f "$RULES_NFT"
        log_warn "未确认 SSH 连通性，已自动回滚至修改前的防火墙规则！"
    else
        clear_firewall_table
        log_warn "未确认 SSH 连通性，已自动清空 table inet ${NFT_TABLE} 防止锁死！"
    fi
    rm -rf "$rb_dir"
    return 1
}

apply_all() {
    require_root
    ensure_dependencies
    load_config

    # 若防火墙、NPM 与端口转发均关闭，无需下载，直接清空两张表并同步 cron
    if [ "$ENABLE_FW" != "yes" ] && [ "$ENABLE_NPM" != "yes" ] && [ "$ENABLE_PF" != "yes" ]; then
        clear_firewall_table
        clear_forward_table
        sync_cron
        log_ok "防火墙、端口转发与 NPM 均已关闭，已清空所有规则"
        return 0
    fi

    local work
    work="$(mktemp -d)"
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm"

    local has_fw_rules=0
    local r _target
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r _ _target <<< "$r"
        if is_port_target "$_target"; then
            has_fw_rules=1
            break
        fi
    done

    local need_ip_lists=0
    if [ "$ENABLE_NPM" = "yes" ]; then
        need_ip_lists=1
    elif [ "$ENABLE_FW" = "yes" ] && [ "$has_fw_rules" -eq 1 ]; then
        need_ip_lists=1
    fi

    local pf_only=0
    if [ "$need_ip_lists" -eq 1 ]; then
        download_ip_lists "$src_dir"
    else
        pf_only=1
    fi

    run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$pf_only"

    local fw_count pf_count ssh_risk ssh_ip ssh_port ssh_port_covered
    fw_count="$(read_meta_field "$out_meta" "fw_rule_count")"
    pf_count="$(read_meta_field "$out_meta" "pf_rule_count")"
    ssh_risk="$(read_meta_field "$out_meta" "ssh_risk")"
    ssh_ip="$(read_meta_field "$out_meta" "ssh_client_ip")"
    ssh_port="$(read_meta_field "$out_meta" "ssh_server_port")"
    ssh_port_covered="$(read_meta_field "$out_meta" "ssh_port_covered")"
    fw_count="${fw_count:-0}"
    pf_count="${pf_count:-0}"

    # SSH 防锁死检查
    if [ "$ENABLE_FW" = "yes" ] && [ "$fw_count" -gt 0 ] && [ -n "$ssh_risk" ] && [ "$ssh_risk" != "none" ]; then
        log_warn "============================================================"
        log_warn "SSH 防锁死警告！当前 SSH 连接端口 ${ssh_port} 在防火墙限制范围内！"
        if [ "$ssh_risk" = "ipv6_drop" ]; then
            log_warn "您当前正通过 IPv6 (${ssh_ip}) 连接，而 IPV6_MODE=drop 将会直接断开您的连接！"
        else
            log_warn "您当前客户端 IPv4 (${ssh_ip}) 不在端口 ${ssh_port} 的允许地区或 EXTRA_ALLOW 白名单中！"
        fi
        log_warn "============================================================"

        if [ "$SETIP_FORCE" = "1" ]; then
            log_warn "已启用 --force，跳过 SSH 防锁死拦截继续应用"
        elif [ -t 0 ]; then
            local choice=""
            if [ "$ssh_risk" = "ipv4_blocked" ]; then
                printf '请选择处理方式:\n'
                printf '  1) 自动将当前 IP (%s) 加入 EXTRA_ALLOW 白名单并继续（推荐）\n' "$ssh_ip"
                printf '  2) 取消本次应用\n'
                printf '  3) 强制继续应用（可能导致当前 SSH 断线）\n'
                printf '请输入 [1/2/3] (默认 1): '
                read -r choice || true
                choice="${choice:-1}"
            else
                printf '请选择处理方式:\n'
                printf '  2) 取消本次应用（推荐，请先修改 IPV6_MODE=ignore 或改用 IPv4 登录）\n'
                printf '  3) 强制继续应用（将断开当前 IPv6 SSH 连接）\n'
                printf '请输入 [2/3] (默认 2): '
                read -r choice || true
                choice="${choice:-2}"
            fi

            case "$choice" in
                1)
                    if [ "$ssh_risk" = "ipv4_blocked" ]; then
                        if [ -n "$EXTRA_ALLOW" ]; then
                            EXTRA_ALLOW="${EXTRA_ALLOW} ${ssh_ip}"
                        else
                            EXTRA_ALLOW="$ssh_ip"
                        fi
                        save_config
                        log_ok "已将 ${ssh_ip} 加入 EXTRA_ALLOW，重新生成规则..."
                        run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0
                        fw_count="$(read_meta_field "$out_meta" "fw_rule_count")"
                        pf_count="$(read_meta_field "$out_meta" "pf_rule_count")"
                        ssh_port_covered="$(read_meta_field "$out_meta" "ssh_port_covered")"
                        fw_count="${fw_count:-0}"
                        pf_count="${pf_count:-0}"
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
    fi

    # 应用或清空 GeoIP 防火墙表 (table inet setip_geoip)
    local fw_active=0
    if [ "$ENABLE_FW" = "yes" ] && [ "$fw_count" -gt 0 ] && [ -s "$out_nft" ]; then
        local final_nft="${work}/final.nft"
        {
            printf 'table inet %s\n' "$NFT_TABLE"
            printf 'delete table inet %s\n' "$NFT_TABLE"
            cat "$out_nft"
        } > "$final_nft"

        if ! apply_nft_with_rollback "$final_nft" "$ssh_port_covered"; then
            return 1
        fi
        fw_active=1
    else
        clear_firewall_table
        if [ "$ENABLE_FW" = "yes" ]; then
            log_info "当前无端口防火墙规则，已确保清空 table inet ${NFT_TABLE}"
        else
            log_info "防火墙开关已关闭，已清空 table inet ${NFT_TABLE}"
        fi
    fi

    # 应用或清空端口转发表 (table ip setip_forward)
    local pf_active=0
    if [ "$ENABLE_PF" = "yes" ] && [ "$pf_count" -gt 0 ] && [ -s "$out_pf_nft" ]; then
        local final_pf_nft="${work}/final_pf.nft"
        {
            printf 'table ip %s\n' "$PF_NFT_TABLE"
            printf 'delete table ip %s\n' "$PF_NFT_TABLE"
            cat "$out_pf_nft"
        } > "$final_pf_nft"

        nft -c -f "$final_pf_nft"
        install -m 0644 "$final_pf_nft" "$PF_NFT"
        nft -f "$PF_NFT"
        if [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE"
        fi
        sync_forward_sysctl 1
        pf_active=1
        log_ok "端口转发规则已原子替换并生效（表: table ip ${PF_NFT_TABLE}，共 ${pf_count} 条）"
    else
        clear_forward_table
        if [ "$ENABLE_PF" = "yes" ]; then
            log_info "当前无端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
        else
            log_info "端口转发开关已关闭，已清空 table ip ${PF_NFT_TABLE}"
        fi
    fi

    # 同步 systemd 持久化服务（任一 nftables 规则启用时生效）
    if [ "$fw_active" -eq 1 ] || [ "$pf_active" -eq 1 ]; then
        sync_systemd
    fi

    # 规则生效后即时检查旧版残留（确保端口防护零空窗）
    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        log_warn "检测到旧版 GeoIP 残留规则，可能与当前 setip 规则产生冲突:"
        printf '%s\n' "$legacy_out" | sed 's/^/  - /' >&2
        if [ -t 0 ]; then
            printf '检测到旧版残留规则，是否立即清理以避免新旧规则冲突？ [Y/n]: '
            local clean_ans=""
            read -r clean_ans || true
            if [[ ! "${clean_ans,,}" =~ ^(n|no)$ ]]; then
                cleanup_legacy
            else
                log_info "已跳过清理（可随时运行 setip cleanup-legacy 清理）"
            fi
        else
            log_warn "非交互模式已跳过自动清理，建议运行 'setip cleanup-legacy' 清理旧版残留"
        fi
    fi

    # 同步 NPM 规则
    if [ "$ENABLE_NPM" = "yes" ]; then
        deploy_npm_confs "$gen_npm" "${work}/npm_bak"
    fi

    sync_cron
    log_ok "全部配置已同步完成！"
}

refresh_pf_dns() {
    require_root
    load_config

    if [ "$ENABLE_PF" != "yes" ] || [ "${#PF_RULES[@]}" -eq 0 ]; then
        return 0
    fi

    local work
    work="$(mktemp -d)"
    CLEANUP_DIRS+=("$work")
    local src_dir="${work}/src"
    local gen_npm="${work}/npm"
    local out_nft="${work}/body.nft"
    local out_pf_nft="${work}/pf_body.nft"
    local out_meta="${work}/meta.json"
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm"

    run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 1

    local pf_count pf_dns_changed table_loaded=0
    pf_count="$(read_meta_field "$out_meta" "pf_rule_count")"
    pf_dns_changed="$(read_meta_field "$out_meta" "pf_dns_changed")"
    pf_count="${pf_count:-0}"

    if [ "$pf_count" -eq 0 ] || [ ! -s "$out_pf_nft" ]; then
        return 0
    fi

    if command -v nft >/dev/null 2>&1 && nft list table ip "$PF_NFT_TABLE" >/dev/null 2>&1; then
        table_loaded=1
    fi

    if [ "$pf_dns_changed" = "True" ] || [ "$pf_dns_changed" = "true" ] || [ "$table_loaded" -eq 0 ]; then
        local final_pf_nft="${work}/final_pf.nft"
        {
            printf 'table ip %s\n' "$PF_NFT_TABLE"
            printf 'delete table ip %s\n' "$PF_NFT_TABLE"
            cat "$out_pf_nft"
        } > "$final_pf_nft"

        nft -c -f "$final_pf_nft"
        install -m 0644 "$final_pf_nft" "$PF_NFT"
        nft -f "$PF_NFT"
        if [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE"
        fi
        sync_forward_sysctl 1
        sync_systemd
        log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发目标域名解析变更，已刷新 table ip ${PF_NFT_TABLE}"
    fi
    return 0
}

# ==================== NPM 自动检测与部署 ====================
detect_npm() {
    DETECTED_NPM_FOUND="no"
    DETECTED_NPM_RUNTIME="none"
    DETECTED_NPM_CONTAINER=""
    DETECTED_NPM_DATA_DIR=""
    DETECTED_NPM_OUT_DIR=""
    DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"

    local rt best_name best_running cname cimage cstatus mount_src ps_out
    local lower_img lower_name is_up
    for rt in docker podman; do
        if ! command -v "$rt" >/dev/null 2>&1; then
            continue
        fi
        best_name=""
        best_running="0"
        ps_out="$("$rt" ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null || true)"
        [ -z "$ps_out" ] && continue

        while IFS='|' read -r cname cimage cstatus; do
            [ -z "$cname" ] && continue
            lower_img="${cimage,,}"
            lower_name="${cname,,}"
            if [[ "$lower_img" == *nginx-proxy-manager* ]] || [[ "$lower_name" == "npm" ]] || [[ "$lower_name" == *nginx-proxy-manager* ]] || [[ "$lower_name" == npm[-_]* ]] || [[ "$lower_name" == *[-_]npm ]]; then
                is_up="0"
                if [[ "${cstatus,,}" == up* ]]; then
                    is_up="1"
                fi
                if [ -z "$best_name" ] || { [ "$best_running" = "0" ] && [ "$is_up" = "1" ]; }; then
                    best_name="$cname"
                    best_running="$is_up"
                fi
            fi
        done <<< "$ps_out"

        if [ -n "$best_name" ]; then
            mount_src="$("$rt" inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$best_name" 2>/dev/null || true)"
            mount_src="${mount_src%%$'\n'*}"
            DETECTED_NPM_FOUND="yes"
            DETECTED_NPM_RUNTIME="$rt"
            DETECTED_NPM_CONTAINER="$best_name"
            if [ -n "$mount_src" ]; then
                DETECTED_NPM_DATA_DIR="${mount_src%/}"
                DETECTED_NPM_OUT_DIR="${DETECTED_NPM_DATA_DIR}/geoip"
            else
                DETECTED_NPM_DATA_DIR="/opt/npm/data"
                DETECTED_NPM_OUT_DIR="/opt/npm/data/geoip"
            fi
            DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
            return 0
        fi
    done

    # 原生目录回退检测
    local native_dirs_str="${SETIP_NATIVE_NPM_DIRS:-/opt/npm/data:/etc/nginx/geoip}"
    local -a native_dirs=()
    local ndir
    IFS=':' read -ra native_dirs <<< "$native_dirs_str"
    for ndir in ${native_dirs[@]+"${native_dirs[@]}"}; do
        [ -z "$ndir" ] && continue
        if [ -d "$ndir" ]; then
            DETECTED_NPM_FOUND="yes"
            DETECTED_NPM_RUNTIME="native"
            DETECTED_NPM_CONTAINER=""
            if [[ "$ndir" == */geoip ]]; then
                DETECTED_NPM_DATA_DIR="$(dirname "$ndir")"
                DETECTED_NPM_OUT_DIR="${ndir%/}"
                DETECTED_NPM_INCLUDE_PREFIX="${ndir%/}"
            else
                DETECTED_NPM_DATA_DIR="${ndir%/}"
                DETECTED_NPM_OUT_DIR="${ndir%/}/geoip"
                DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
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
            printf '  容器名称 : %s\n' "$DETECTED_NPM_CONTAINER"
        fi
        printf '  数据目录 : %s\n' "$DETECTED_NPM_DATA_DIR"
        printf '  规则目录 : %s\n' "$DETECTED_NPM_OUT_DIR"
        printf '  引用前缀 : %s\n' "$DETECTED_NPM_INCLUDE_PREFIX"
    else
        log_warn "未自动检测到 Docker/Podman NPM 容器或原生 NPM 目录"
        printf '  如需使用 NPM 规则，可在菜单中手动指定输出目录（默认 /opt/npm/data/geoip）。\n'
    fi
}

deploy_npm_confs() {
    local gen_npm="$1"
    local backup_dir="$2"
    mkdir -p "$backup_dir" "$NPM_OUT_DIR"

    # 备份当前已有 .conf
    shopt -s nullglob
    local existing_files=("$NPM_OUT_DIR"/*.conf)
    if [ "${#existing_files[@]}" -gt 0 ]; then
        cp -a "${existing_files[@]}" "$backup_dir/"
    fi

    # 检查并清理陈旧/已删除的 .conf 文件（若仍被 proxy_host 引用则保留并强警告）
    local f base refs
    for f in ${existing_files[@]+"${existing_files[@]}"}; do
        base="$(basename "$f")"
        if [ ! -f "${gen_npm}/${base}" ]; then
            if refs="$(find_proxy_host_refs "$base")"; then
                log_warn "保留旧规则文件 ${base}：检测到 NPM 站点配置仍在引用 (${refs//$'\n'/, })！请先在 NPM 面板更新引用路径，避免 Nginx 报错。"
            else
                rm -f "$f"
                log_info "已清理未被引用的旧 NPM 文件: ${base}"
            fi
        fi
    done

    local new_files=("$gen_npm"/*.conf)
    if [ "${#new_files[@]}" -gt 0 ]; then
        cp -a "${new_files[@]}" "$NPM_OUT_DIR/"
    fi
    shopt -u nullglob

    # 确定 NPM 运行方式
    local runtime="$NPM_RUNTIME"
    local container="$NPM_CONTAINER"
    if [ "$runtime" = "auto" ]; then
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
            runtime="$DETECTED_NPM_RUNTIME"
            if [ -n "$DETECTED_NPM_CONTAINER" ]; then
                container="$DETECTED_NPM_CONTAINER"
            fi
        fi
    fi

    local reload_needed=0
    local check_ok=1
    if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
        if command -v "$runtime" >/dev/null 2>&1 && "$runtime" inspect -f '{{.State.Running}}' "$container" 2>/dev/null | grep -qx true; then
            reload_needed=1
            if "$runtime" exec "$container" nginx -t; then
                "$runtime" exec "$container" nginx -s reload
                log_ok "NPM (${runtime}:${container}) 配置校验通过并已重载"
            else
                check_ok=0
            fi
        else
            log_info "未检测到运行中的 ${runtime} 容器 '${container}'，.conf 文件已写入 ${NPM_OUT_DIR}"
        fi
    elif [ "$runtime" = "native" ]; then
        if command -v nginx >/dev/null 2>&1; then
            reload_needed=1
            if nginx -t; then
                nginx -s reload
                log_ok "原生 Nginx 配置校验通过并已重载"
            else
                check_ok=0
            fi
        else
            log_info "未检测到 nginx 命令，.conf 文件已写入 ${NPM_OUT_DIR}"
        fi
    else
        log_info "NPM 规则文件已写入 ${NPM_OUT_DIR}"
    fi

    if [ "$reload_needed" -eq 1 ] && [ "$check_ok" -eq 0 ]; then
        log_err "Nginx 配置校验失败，正在自动回滚 ${NPM_OUT_DIR} ..."
        rm -f "$NPM_OUT_DIR"/*.conf
        shopt -s nullglob
        local bak_files=("$backup_dir"/*.conf)
        if [ "${#bak_files[@]}" -gt 0 ]; then
            cp -a "${bak_files[@]}" "$NPM_OUT_DIR/"
        fi
        shopt -u nullglob
        log_warn "已回滚到之前的 NPM 规则文件，请检查 NPM 配置"
        return 1
    fi
    return 0
}

# ==================== 内部展示与检测辅助 ====================
_is_ssh_port() {
    local check_port="$1"
    local ssh_ports sp
    local -a ssh_arr=()
    ssh_ports="$(detect_ssh_ports 2>/dev/null || true)"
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
    local -a pts=() ssh_arr=() out=()
    local p sp is_ssh
    read -ra pts <<< "$ports_str"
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
    printf '%s' "${out[*]}"
}

_get_port_geoip_display() {
    local check_port="$1"
    local r codes target t
    local -a toks=()
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if is_port_target "$target"; then
            read -ra toks <<< "$target"
            for t in ${toks[@]+"${toks[@]}"}; do
                if [ "$t" = "$check_port" ]; then
                    format_regions_display "$codes"
                    return 0
                fi
            done
        fi
    done
    return 1
}

_is_local_port_listening() {
    local check_port="$1"
    if ! command -v ss >/dev/null 2>&1; then
        return 1
    fi
    ss -tuln 2>/dev/null | awk '{print $5}' | grep -qE ":${check_port}$"
}

_is_valid_pf_label() {
    local label="$1"
    [[ "$label" =~ ^[A-Za-z0-9_.-]+$ ]]
}

# ==================== 状态展示与 NPM 清单 ====================
show_npm_cheatsheet() {
    printf '\n%s==================== NPM 面板引用清单 ====================%s\n' "$C_CYAN" "$C_RESET"
    printf '在 NPM 后台 -> Proxy Hosts -> 目标域名 -> Advanced -> Custom Nginx Configuration 中粘贴:\n\n'

    printf '%s[内置全国规则]%s\n' "$C_BOLD" "$C_RESET"
    printf '  include %s/china.conf;    # 仅允许中国大陆（不含港澳台）\n' "$NPM_INCLUDE_PREFIX"
    printf '  include %s/cn.conf;       # 允许中国（含港澳台）\n\n' "$NPM_INCLUDE_PREFIX"

    local r codes target has_custom=0
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if ! is_port_target "$target"; then
            if [ "$has_custom" -eq 0 ]; then
                printf '%s[自定义多省合并组]%s\n' "$C_BOLD" "$C_RESET"
                has_custom=1
            fi
            printf '  include %s/%s.conf;    # %s\n' "$NPM_INCLUDE_PREFIX" "$target" "$(format_regions_display "$codes")"
        fi
    done
    if [ "$has_custom" -eq 1 ]; then
        printf '\n'
    fi

    if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        printf '%s[单省规则（已开启全 34 省生成，均使用 2 位拼音简码）]%s\n' "$C_BOLD" "$C_RESET"
        local item name short count=0
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ _ name short <<< "$item"
            printf '  include %s/%s.conf; # %s' "$NPM_INCLUDE_PREFIX" "$short" "$name"
            count=$((count + 1))
            if [ $((count % 2)) -eq 0 ]; then
                printf '\n'
            else
                if [ "${#name}" -eq 3 ]; then
                    printf '   '
                else
                    printf '     '
                fi
            fi
        done
        if [ $((count % 2)) -ne 0 ]; then
            printf '\n'
        fi
        printf '\n'
    else
        printf '%s[提示]%s 全 34 省自动生成当前为关闭状态，可在「5. 高级设置」中开启。\n\n' "$C_YELLOW" "$C_RESET"
    fi

    printf '%s[注意事项]%s\n' "$C_YELLOW" "$C_RESET"
    printf '  1. 宿主机规则目录: %s（容器内映射: %s）\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX"
    printf '  2. 若域名套用了 Cloudflare CDN 代理，需先在 Nginx 配置 set_real_ip_from 还原真实客户端 IP，\n'
    printf '     或直接使用 Cloudflare WAF 地区规则，否则 allow/deny 匹配的是 CF 节点 IP。\n'
    printf '==========================================================\n'
}

show_status() {
    load_config
    local ssh_ports
    ssh_ports="$(detect_ssh_ports 2>/dev/null || printf '22')"

    printf '\n%s==================== setip v%s 详细状态 ====================%s\n' "$C_CYAN" "$SETIP_VERSION" "$C_RESET"
    printf '配置目录   : %s\n' "$SETIP_DIR"
    printf '检测 SSH   : %s | SSH 自动回滚: %s (%ss)\n' "$ssh_ports" "$ENABLE_SSH_ROLLBACK" "$SSH_ROLLBACK_TIMEOUT"
    printf '防火墙开关 : %s | 内网放行: %s | IPv6 策略: %s\n' "$ENABLE_FW" "$LOCAL_ALLOW" "$IPV6_MODE"
    printf '额外白名单 : %s\n' "${EXTRA_ALLOW:-无}"
    printf '端口转发   : %s | 域名 DNS 自动刷新: %s (每 5 分钟)\n' "$ENABLE_PF" "$PF_DNS_CRON"
    printf '下载代理   : %s\n' "${PROXY:-直连}"
    printf 'NPM 开关   : %s | 运行方式: %s | 容器: %s\n' "$ENABLE_NPM" "$NPM_RUNTIME" "${NPM_CONTAINER:-无}"
    printf 'NPM 目录   : %s (引用前缀: %s) | 全34省: %s\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX" "$NPM_ALL_PROVINCES"
    printf '定时更新   : %s (%s)\n' "$ENABLE_CRON" "$CRON_SCHEDULE"

    printf '\n%s[GeoIP 端口限制与 NPM 自定义组]%s\n' "$C_BOLD" "$C_RESET"
    if [ "${#RULES[@]}" -eq 0 ]; then
        printf '  （暂无规则）\n'
    else
        local r codes target labeled_ports
        for r in "${RULES[@]}"; do
            IFS='|' read -r codes target <<< "$r"
            if is_port_target "$target"; then
                labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
                printf '  [防火墙端口] %s -> %s\n' "$labeled_ports" "$(format_regions_display "$codes")"
            else
                printf '  [NPM 组合]   %s.conf -> %s\n' "$target" "$(format_regions_display "$codes")"
            fi
        done
    fi

    printf '\n%s[端口转发规则]%s\n' "$C_BOLD" "$C_RESET"
    if [ "${#PF_RULES[@]}" -eq 0 ]; then
        printf '  （暂无端口转发规则）\n'
    else
        local pfr lport thost tport proto label geo_disp
        for pfr in "${PF_RULES[@]}"; do
            IFS='|' read -r lport thost tport proto label <<< "$pfr"
            if geo_disp="$(_get_port_geoip_display "$lport")"; then
                printf '  [端口转发]   %s/%s -> %s:%s [%s] (地区限制: %s)\n' "$lport" "$proto" "$thost" "$tport" "${label:-pf_${lport}}" "$geo_disp"
            else
                printf '  [端口转发]   %s/%s -> %s:%s [%s]\n' "$lport" "$proto" "$thost" "$tport" "${label:-pf_${lport}}"
            fi
        done
    fi

    printf '\n%s[nftables 生效状态]%s\n' "$C_BOLD" "$C_RESET"
    if command -v nft >/dev/null 2>&1; then
        printf '  -- GeoIP 表 (table inet %s) --\n' "$NFT_TABLE"
        if nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
            nft list table inet "$NFT_TABLE" | grep -E 'chain prerouting|ct state|iifname|dport|saddr' || true
        else
            printf '  table inet %s 当前未加载\n' "$NFT_TABLE"
        fi
        printf '  -- 端口转发表 (table ip %s) --\n' "$PF_NFT_TABLE"
        if nft list table ip "$PF_NFT_TABLE" >/dev/null 2>&1; then
            nft list table ip "$PF_NFT_TABLE" | grep -E 'chain |ct state|dnat|masquerade|dport' || true
        else
            printf '  table ip %s 当前未加载\n' "$PF_NFT_TABLE"
        fi
    else
        printf '  未安装 nft 命令\n'
    fi

    printf '\n%s[NPM 规则文件统计]%s\n' "$C_BOLD" "$C_RESET"
    if [ -d "$NPM_OUT_DIR" ]; then
        local conf_count
        shopt -s nullglob
        local files=("$NPM_OUT_DIR"/*.conf)
        conf_count="${#files[@]}"
        shopt -u nullglob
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
        tail -n 20 "$LOG_FILE" || true
    fi
    if [ -f "$PF_LOG_FILE" ]; then
        printf '\n%s[最近域名转发 DNS 刷新日志 (%s)]%s\n' "$C_BOLD" "$PF_LOG_FILE" "$C_RESET"
        tail -n 10 "$PF_LOG_FILE" || true
    fi
    printf '============================================================\n'
}

# ==================== 自更新与完全卸载 ====================
self_update() {
    require_root
    log_info "正在从 ${SETIP_UPDATE_URL} 获取最新版 setip ..."
    local work tmp_script
    work="$(mktemp -d)"
    CLEANUP_DIRS+=("$work")
    tmp_script="${work}/setip.sh"

    local -a curl_args=(-fsSL --connect-timeout 15 --max-time 60)
    if [ -n "$PROXY" ]; then
        curl_args+=(-x "$PROXY")
    fi

    if ! curl "${curl_args[@]}" "$SETIP_UPDATE_URL" -o "$tmp_script"; then
        log_err "下载最新版失败，请检查网络或代理设置"
        return 1
    fi

    if ! grep -q '^SETIP_VERSION=' "$tmp_script" || ! bash -n "$tmp_script"; then
        log_err "下载的脚本校验失败，已中止更新"
        return 1
    fi

    local new_ver
    new_ver="$(grep -m1 '^SETIP_VERSION=' "$tmp_script" | cut -d'"' -f2)"
    mkdir -p "$(dirname "$SETIP_BIN_PATH")"
    install -m 0755 "$tmp_script" "$SETIP_BIN_PATH"
    log_ok "setip 已更新至 v${new_ver}（${SETIP_BIN_PATH}）"
}

uninstall_setip() {
    require_root
    local auto_yes="${1:-0}"
    if [ "$auto_yes" != "1" ] && [ -t 0 ]; then
        local confirm=""
        printf '%s确认完全卸载 setip？（将清空 GeoIP 与端口转发 nftables 表、sysctl、systemd 服务、cron、配置目录及 %s） [y/N]: %s' "$C_RED" "$SETIP_BIN_PATH" "$C_RESET"
        read -r confirm || true
        if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
            log_info "已取消卸载"
            return 0
        fi
    fi

    # 尝试加载配置以便得知 NPM 目录
    if [ -f "$CONF_FILE" ]; then
        # shellcheck source=/dev/null
        source "$CONF_FILE" || true
    fi

    clear_firewall_table
    clear_forward_table

    # 移除 systemd 服务
    local unit_path="${SETIP_SYSTEMD_DIR}/${SYSTEMD_UNIT}"
    if [ -f "$unit_path" ]; then
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            systemctl disable --now "$SYSTEMD_UNIT" >/dev/null 2>&1 || true
        fi
        rm -f "$unit_path"
        if [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
        log_ok "已移除 systemd 服务: ${SYSTEMD_UNIT}"
    fi

    # 移除 cron 任务（GeoIP 自动更新 + 端口转发 DNS 自动刷新）
    if [ "$SETIP_SKIP_CRON" != "1" ] && command -v crontab >/dev/null 2>&1; then
        local current filtered
        current="$(crontab -l 2>/dev/null || true)"
        if [ -n "$current" ]; then
            local escaped_bin="${SETIP_BIN_PATH//./\\.}"
            filtered="$(printf '%s\n' "$current" | grep -vF "$CRON_TAG" | grep -vF "$PF_CRON_TAG" | grep -vE "${escaped_bin}[[:space:]]+(update|pf-refresh)" || true)"
            if [ -n "$filtered" ]; then
                printf '%s\n' "$filtered" | crontab -
            else
                crontab -r 2>/dev/null || true
            fi
        fi
        log_ok "已移除 setip 定时任务"
    fi

    # 移除配置与缓存目录
    if [ -d "$SETIP_DIR" ]; then
        rm -rf "$SETIP_DIR"
        log_ok "已删除配置目录: ${SETIP_DIR}"
    fi

    # 移除可执行脚本
    if [ -f "$SETIP_BIN_PATH" ]; then
        rm -f "$SETIP_BIN_PATH"
        log_ok "已删除命令文件: ${SETIP_BIN_PATH}"
    fi

    if command -v nft >/dev/null 2>&1; then
        local legacy_tbl
        for legacy_tbl in geoip_region geoip_all; do
            if nft list table inet "$legacy_tbl" >/dev/null 2>&1; then
                log_warn "检测到历史遗留旧表 table inet ${legacy_tbl} 仍存在，如需一并清除请执行: nft delete table inet ${legacy_tbl}"
            fi
        done
    fi

    log_ok "setip 已完全卸载！（NPM 目录 ${NPM_OUT_DIR} 中的 .conf 文件已保留，避免影响正在引用的站点；如不再需要可手动删除）"
}

# ==================== 交互式菜单 ====================
print_status_banner() {
    local fw_badge pf_badge npm_badge cron_badge rb_badge ssh_ports
    ssh_ports="$(detect_ssh_ports 2>/dev/null || printf '22')"

    if [ "$ENABLE_FW" = "yes" ]; then
        if command -v nft >/dev/null 2>&1 && nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
            fw_badge="${C_GREEN}开启（已生效）${C_RESET}"
        else
            fw_badge="${C_YELLOW}开启（待应用）${C_RESET}"
        fi
    else
        fw_badge="${C_DIM}关闭${C_RESET}"
    fi

    if [ "$ENABLE_PF" = "yes" ]; then
        if command -v nft >/dev/null 2>&1 && nft list table ip "$PF_NFT_TABLE" >/dev/null 2>&1; then
            pf_badge="${C_GREEN}开启（已生效）${C_RESET}"
        elif [ "${#PF_RULES[@]}" -gt 0 ]; then
            pf_badge="${C_YELLOW}开启（待应用）${C_RESET}"
        else
            pf_badge="${C_DIM}开启（无规则）${C_RESET}"
        fi
    else
        pf_badge="${C_DIM}关闭${C_RESET}"
    fi

    if [ "$ENABLE_SSH_ROLLBACK" = "yes" ]; then
        rb_badge="${C_GREEN}${SSH_ROLLBACK_TIMEOUT}s${C_RESET}"
    else
        rb_badge="${C_DIM}关闭${C_RESET}"
    fi

    if [ "$ENABLE_NPM" = "yes" ]; then
        npm_badge="${C_GREEN}开启${C_RESET} (${NPM_RUNTIME}${NPM_CONTAINER:+:${NPM_CONTAINER}} -> ${NPM_OUT_DIR})"
    else
        npm_badge="${C_DIM}关闭${C_RESET}"
    fi

    if [ "$ENABLE_CRON" = "yes" ]; then
        cron_badge="${C_GREEN}开启${C_RESET} (${CRON_SCHEDULE})"
    else
        cron_badge="${C_DIM}关闭${C_RESET}"
    fi

    printf '\n%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  %ssetip v%s%s - GeoIP 地区访问限制 & 端口转发管理面板\n' "$C_BOLD" "$SETIP_VERSION" "$C_RESET"
    printf '%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  防火墙状态 : %s | IPv6: %s | SSH回滚: %s | 定时: %s\n' "$fw_badge" "$IPV6_MODE" "$rb_badge" "$cron_badge"

    local r codes target labeled_ports fw_shown=0 npm_shown=0 pf_shown=0
    printf '  地区限端口 : '
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if is_port_target "$target"; then
            if [ "$fw_shown" -gt 0 ]; then
                printf ' ; '
            fi
            labeled_ports="$(_format_ports_with_ssh_tag "$target" "$ssh_ports")"
            printf '%s -> %s' "$labeled_ports" "$(format_regions_display "$codes")"
            fw_shown=$((fw_shown + 1))
        fi
    done
    if [ "$fw_shown" -eq 0 ]; then
        printf '%s无%s' "$C_DIM" "$C_RESET"
    fi
    printf '\n'

    printf '  端口转发   : %s' "$pf_badge"
    if [ "${#PF_RULES[@]}" -gt 0 ]; then
        printf ' | '
        local pfr lport thost tport proto label
        for pfr in "${PF_RULES[@]}"; do
            IFS='|' read -r lport thost tport proto label <<< "$pfr"
            if [ "$pf_shown" -gt 0 ]; then
                printf ' ; '
            fi
            printf '%s(%s) -> %s:%s [%s]' "$lport" "$proto" "$thost" "$tport" "${label:-pf_${lport}}"
            pf_shown=$((pf_shown + 1))
        done
    fi
    printf '\n'

    printf '  NPM 状态   : %s\n' "$npm_badge"
    printf '  NPM 自定义 : '
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if ! is_port_target "$target"; then
            if [ "$npm_shown" -gt 0 ]; then
                printf ' ; '
            fi
            printf '%s -> %s' "$target" "$(format_regions_display "$codes")"
            npm_shown=$((npm_shown + 1))
        fi
    done
    if [ "$npm_shown" -eq 0 ]; then
        printf '%s无%s' "$C_DIM" "$C_RESET"
    fi
    printf '\n'

    local legacy_out=""
    if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
        local legacy_cnt
        legacy_cnt="$(printf '%s\n' "$legacy_out" | wc -l | tr -d ' ')"
        printf '  %s[!] 检测到 %s 项旧版残留 (geoip_region/geoip_all 等)，建议执行菜单 7 清理！%s\n' "$C_YELLOW" "$legacy_cnt" "$C_RESET"
    fi
    printf '%s==============================================================%s\n' "$C_CYAN" "$C_RESET"
}

confirm_fw_443_with_npm() {
    local ports_str="$1"
    if [ "$ENABLE_NPM" != "yes" ]; then
        return 0
    fi
    local -a pts=()
    local p has_443=0
    read -ra pts <<< "$ports_str"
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
    log_warn "推荐在「3. 管理 NPM 地区规则 -> 3) 443 端口策略」中使用 NPM 按站点 include 模式。"
    printf '仍确认要将 443 端口加入防火墙全局限制规则吗？ [y/N]: '
    local ans=""
    read -r ans || return 1
    if [[ "${ans,,}" =~ ^(y|yes)$ ]]; then
        return 0
    fi
    log_info "已取消保存含 443 端口的防火墙规则"
    return 1
}

menu_manage_fw() {
    while true; do
        local ssh_ports
        ssh_ports="$(detect_ssh_ports 2>/dev/null || printf '22')"
        printf '\n%s--- 1. 管理端口地区限制（防火墙） ---%s\n' "$C_CYAN" "$C_RESET"
        printf '防火墙总开关: %s | 检测到 SSH 端口: %s%s%s\n' "$ENABLE_FW" "$C_YELLOW" "$ssh_ports" "$C_RESET"
        printf '%s提示: 防火墙默认放行（policy accept），仅限制下列已配置端口，未配置的应用与 Docker 端口绝不拦截。%s\n' "$C_DIM" "$C_RESET"

        local -a fw_indices=()
        local i r codes target labeled_ports
        for ((i = 0; i < ${#RULES[@]}; i++)); do
            r="${RULES[$i]}"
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
        printf '  0) 返回主菜单\n'
        printf '请选择: '
        local act=""
        if ! read -r act; then
            return 0
        fi

        case "$act" in
            1)
                printf '请输入要限制的端口（多个端口用空格分隔，例如 %s 或 80 443）: ' "${ssh_ports%% *}"
                local p_input=""
                read -r p_input || return 0
                if ! is_port_target "$p_input"; then
                    log_err "端口格式无效（请输入 1-65535 之间的数字，多端口用空格分隔）"
                    continue
                fi
                local -a p_toks=() p_clean=()
                local -A p_seen=()
                local pt dup=0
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
                [ "$dup" -eq 1 ] && continue

                print_province_table
                printf '请输入允许访问的地区（如 20 或 gx 或 广西 或 20,17,19 或 china）: '
                local reg_input="" parsed=""
                read -r reg_input || return 0
                if ! parsed="$(parse_regions_input "$reg_input")"; then
                    continue
                fi
                if ! confirm_fw_443_with_npm "${p_clean[*]}"; then
                    continue
                fi
                RULES+=("${parsed}|${p_clean[*]}")
                ENABLE_FW="yes"
                save_config
                log_ok "已添加端口规则: ${p_clean[*]} -> $(format_regions_display "$parsed")（返回主菜单选 6 立即生效）"
                ;;
            2)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    log_warn "当前没有可修改的端口规则"
                    continue
                fi
                printf '请输入要修改的规则编号 [1-%d]: ' "${#fw_indices[@]}"
                local sel=""
                read -r sel || return 0
                if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#fw_indices[@]}" ]; then
                    log_err "编号无效"
                    continue
                fi
                local real_idx="${fw_indices[$((sel - 1))]}"
                IFS='|' read -r codes target <<< "${RULES[$real_idx]}"
                printf '新端口（直接回车保留当前 %s）: ' "$target"
                local new_ports=""
                read -r new_ports || return 0
                new_ports="${new_ports:-$target}"
                if ! is_port_target "$new_ports"; then
                    log_err "端口格式无效"
                    continue
                fi
                local -a np_toks=() np_clean=()
                local -A np_seen=()
                local pt dup=0
                read -ra np_toks <<< "$new_ports"
                for pt in "${np_toks[@]}"; do
                    if [ -n "${np_seen[$pt]:-}" ] || port_exists_in_rules "$pt" "$real_idx"; then
                        log_err "端口冲突：端口 ${pt} 已被其他规则占用"
                        dup=1
                        break
                    fi
                    np_seen[$pt]=1
                    np_clean+=("$pt")
                done
                [ "$dup" -eq 1 ] && continue

                print_province_table
                printf '新地区（直接回车保留当前 %s）: ' "$(format_regions_display "$codes")"
                local new_reg="" parsed=""
                read -r new_reg || return 0
                if [ -z "$new_reg" ]; then
                    parsed="$codes"
                else
                    if ! parsed="$(parse_regions_input "$new_reg")"; then
                        continue
                    fi
                fi
                if ! confirm_fw_443_with_npm "${np_clean[*]}"; then
                    continue
                fi
                RULES[$real_idx]="${parsed}|${np_clean[*]}"
                save_config
                log_ok "已修改规则: ${np_clean[*]} -> $(format_regions_display "$parsed")（返回主菜单选 6 立即生效）"
                ;;
            3)
                if [ "${#fw_indices[@]}" -eq 0 ]; then
                    log_warn "当前没有可删除的端口规则"
                    continue
                fi
                printf '请输入要删除的规则编号 [1-%d]: ' "${#fw_indices[@]}"
                local sel=""
                read -r sel || return 0
                if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#fw_indices[@]}" ]; then
                    log_err "编号无效"
                    continue
                fi
                local real_idx="${fw_indices[$((sel - 1))]}"
                local -a next_rules=()
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    [ "$i" -eq "$real_idx" ] && continue
                    next_rules+=("${RULES[$i]}")
                done
                RULES=()
                if [ "${#next_rules[@]}" -gt 0 ]; then
                    RULES=("${next_rules[@]}")
                fi
                save_config
                log_ok "已删除端口规则（返回主菜单选 6 使更改生效）"
                ;;
            4)
                if [ "$ENABLE_FW" = "yes" ]; then
                    ENABLE_FW="no"
                else
                    ENABLE_FW="yes"
                fi
                save_config
                log_ok "防火墙总开关已切换为: ${ENABLE_FW}（返回主菜单选 6 使更改生效）"
                ;;
            0)
                return 0
                ;;
            *)
                log_warn "无效选项"
                ;;
        esac
    done
}

menu_manage_pf() {
    while true; do
        printf '\n%s--- 2. 管理端口转发加速（支持 Emby 等 TCP/UDP 与域名目标） ---%s\n' "$C_CYAN" "$C_RESET"
        printf '端口转发总开关: %s | 域名 DNS 自动刷新: %s\n' "$ENABLE_PF" "$PF_DNS_CRON"

        local i lport thost tport proto label geo_disp geo_tag
        if [ "${#PF_RULES[@]}" -eq 0 ]; then
            printf '  （暂无端口转发规则）\n'
        else
            for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                IFS='|' read -r lport thost tport proto label <<< "${PF_RULES[$i]}"
                if geo_disp="$(_get_port_geoip_display "$lport")"; then
                    geo_tag="${C_GREEN}地区限制: ${geo_disp}${C_RESET}"
                else
                    geo_tag="${C_DIM}未限地区${C_RESET}"
                fi
                printf '  [%d] %s/%-4s -> %s:%s [%s] | %s\n' "$((i + 1))" "$lport" "$proto" "$thost" "$tport" "${label:-pf_${lport}}" "$geo_tag"
            done
        fi

        printf '\n  1) 添加端口转发规则（如 Emby 加速转发）\n'
        printf '  2) 修改端口转发规则\n'
        printf '  3) 删除端口转发规则\n'
        printf '  4) 切换端口转发总开关 (当前: %s)\n' "$ENABLE_PF"
        printf '  5) 立即刷新域名转发 DNS 解析 (pf-refresh)\n'
        printf '  0) 返回主菜单\n'
        printf '请选择: '
        local act=""
        if ! read -r act; then
            return 0
        fi

        case "$act" in
            1)
                printf '请输入本机监听端口 (1-65535，例如 8096): '
                local in_lport=""
                read -r in_lport || return 0
                if ! is_valid_port "$in_lport"; then
                    log_err "监听端口无效（请输入 1-65535 之间的整数）"
                    continue
                fi
                if _is_ssh_port "$in_lport"; then
                    log_err "禁止转发当前 SSH 端口 (${in_lport})，避免导致 SSH 失联！"
                    continue
                fi
                if pf_port_exists "$in_lport"; then
                    log_err "端口冲突：监听端口 ${in_lport} 已存在于端口转发规则中"
                    continue
                fi
                if _is_local_port_listening "$in_lport"; then
                    log_warn "检测到本机已有服务正在监听端口 ${in_lport}，设置 DNAT 转发将拦截到达该端口的外部流量！"
                    printf '仍确认要继续添加端口 %s 的转发规则吗？ [y/N]: ' "$in_lport"
                    local listen_ans=""
                    read -r listen_ans || return 0
                    if [[ ! "${listen_ans,,}" =~ ^(y|yes)$ ]]; then
                        log_info "已取消添加"
                        continue
                    fi
                fi

                printf '请输入目标服务器 IPv4 或域名（例如 emby.example.com 或 1.2.3.4）: '
                local in_host=""
                read -r in_host || return 0
                if ! is_valid_pf_host "$in_host"; then
                    log_err "目标地址无效（请输入合法 IPv4 或域名）"
                    continue
                fi

                printf '请输入目标端口 [1-65535，直接回车默认 %s]: ' "$in_lport"
                local in_tport=""
                read -r in_tport || return 0
                in_tport="${in_tport:-$in_lport}"
                if ! is_valid_port "$in_tport"; then
                    log_err "目标端口无效（请输入 1-65535 之间的整数）"
                    continue
                fi

                printf '请选择转发协议:\n'
                printf '  1) TCP [默认]\n'
                printf '  2) UDP\n'
                printf '  3) TCP+UDP\n'
                printf '请选择 [1/2/3] (默认 1): '
                local in_proto_sel="" in_proto="tcp"
                read -r in_proto_sel || return 0
                case "${in_proto_sel,,}" in
                    ""|1|tcp) in_proto="tcp" ;;
                    2|udp) in_proto="udp" ;;
                    3|both|tcp+udp) in_proto="both" ;;
                    *)
                        log_err "协议选择无效"
                        continue
                        ;;
                esac

                printf '请输入备注名（例如 emby，直接回车默认 pf_%s）: ' "$in_lport"
                local in_label=""
                read -r in_label || return 0
                in_label="${in_label:-pf_${in_lport}}"
                if ! _is_valid_pf_label "$in_label"; then
                    log_err "备注名仅允许字母、数字、下划线、横杠或点号"
                    continue
                fi

                PF_RULES+=("${in_lport}|${in_host}|${in_tport}|${in_proto}|${in_label}")
                ENABLE_PF="yes"
                save_config
                log_ok "已添加端口转发规则: ${in_lport}/${in_proto} -> ${in_host}:${in_tport} [${in_label}]"

                if ! port_exists_in_rules "$in_lport"; then
                    printf '是否同时限制转发端口 %s 的访问地区？ [y/N]: ' "$in_lport"
                    local geo_ans=""
                    read -r geo_ans || return 0
                    if [[ "${geo_ans,,}" =~ ^(y|yes)$ ]]; then
                        print_province_table
                        printf '请输入允许访问转发端口 %s 的地区（如 gx 或 20,17,19 或 china）: ' "$in_lport"
                        local reg_in="" parsed=""
                        read -r reg_in || return 0
                        if parsed="$(parse_regions_input "$reg_in")"; then
                            RULES+=("${parsed}|${in_lport}")
                            ENABLE_FW="yes"
                            save_config
                            log_ok "已联动添加地区限制: 端口 ${in_lport} -> $(format_regions_display "$parsed")"
                        fi
                    fi
                fi
                log_info "提示：返回主菜单选 6 立即应用全部规则"
                ;;
            2)
                if [ "${#PF_RULES[@]}" -eq 0 ]; then
                    log_warn "当前没有可修改的端口转发规则"
                    continue
                fi
                printf '请输入要修改的转发规则编号 [1-%d]: ' "${#PF_RULES[@]}"
                local sel=""
                read -r sel || return 0
                if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#PF_RULES[@]}" ]; then
                    log_err "编号无效"
                    continue
                fi
                local real_idx=$((sel - 1))
                IFS='|' read -r lport thost tport proto label <<< "${PF_RULES[$real_idx]}"

                printf '新监听端口（直接回车保留 %s）: ' "$lport"
                local new_lport=""
                read -r new_lport || return 0
                new_lport="${new_lport:-$lport}"
                if ! is_valid_port "$new_lport"; then
                    log_err "监听端口无效"
                    continue
                fi
                if _is_ssh_port "$new_lport"; then
                    log_err "禁止转发当前 SSH 端口 (${new_lport})"
                    continue
                fi
                if [ "$new_lport" != "$lport" ]; then
                    if pf_port_exists "$new_lport"; then
                        log_err "端口冲突：监听端口 ${new_lport} 已被其他转发规则占用"
                        continue
                    fi
                    if _is_local_port_listening "$new_lport"; then
                        log_warn "检测到本机已有服务监听端口 ${new_lport}！"
                        printf '仍确认修改为该端口吗？ [y/N]: '
                        local l_ans=""
                        read -r l_ans || return 0
                        if [[ ! "${l_ans,,}" =~ ^(y|yes)$ ]]; then
                            log_info "已取消修改"
                            continue
                        fi
                    fi
                fi

                printf '新目标地址（直接回车保留 %s）: ' "$thost"
                local new_host=""
                read -r new_host || return 0
                new_host="${new_host:-$thost}"
                if ! is_valid_pf_host "$new_host"; then
                    log_err "目标地址无效"
                    continue
                fi

                printf '新目标端口（直接回车保留 %s）: ' "$tport"
                local new_tport=""
                read -r new_tport || return 0
                new_tport="${new_tport:-$tport}"
                if ! is_valid_port "$new_tport"; then
                    log_err "目标端口无效"
                    continue
                fi

                printf '新协议 [1) TCP  2) UDP  3) TCP+UDP]（直接回车保留 %s）: ' "$proto"
                local new_proto_sel="" new_proto="$proto"
                read -r new_proto_sel || return 0
                case "${new_proto_sel,,}" in
                    "") new_proto="$proto" ;;
                    1|tcp) new_proto="tcp" ;;
                    2|udp) new_proto="udp" ;;
                    3|both|tcp+udp) new_proto="both" ;;
                    *)
                        log_err "协议选择无效"
                        continue
                        ;;
                esac

                printf '新备注名（直接回车保留 %s）: ' "${label:-pf_${new_lport}}"
                local new_label=""
                read -r new_label || return 0
                new_label="${new_label:-${label:-pf_${new_lport}}}"
                if ! _is_valid_pf_label "$new_label"; then
                    log_err "备注名仅允许字母、数字、下划线、横杠或点号"
                    continue
                fi

                PF_RULES[$real_idx]="${new_lport}|${new_host}|${new_tport}|${new_proto}|${new_label}"
                save_config
                log_ok "已修改转发规则: ${new_lport}/${new_proto} -> ${new_host}:${new_tport} [${new_label}]（返回主菜单选 6 立即生效）"
                ;;
            3)
                if [ "${#PF_RULES[@]}" -eq 0 ]; then
                    log_warn "当前没有可删除的端口转发规则"
                    continue
                fi
                printf '请输入要删除的转发规则编号 [1-%d]: ' "${#PF_RULES[@]}"
                local sel=""
                read -r sel || return 0
                if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#PF_RULES[@]}" ]; then
                    log_err "编号无效"
                    continue
                fi
                local real_idx=$((sel - 1))
                local del_lport=""
                IFS='|' read -r del_lport _ _ _ _ <<< "${PF_RULES[$real_idx]}"
                local -a next_pf=()
                for ((i = 0; i < ${#PF_RULES[@]}; i++)); do
                    [ "$i" -eq "$real_idx" ] && continue
                    next_pf+=("${PF_RULES[$i]}")
                done
                PF_RULES=()
                if [ "${#next_pf[@]}" -gt 0 ]; then
                    PF_RULES=("${next_pf[@]}")
                fi
                save_config
                log_ok "已删除端口 ${del_lport} 的转发规则"

                if port_exists_in_rules "$del_lport"; then
                    printf '检测到端口 %s 同时配置了地区限制规则，是否一并删除该端口的地区限制？ [y/N]: ' "$del_lport"
                    local del_geo=""
                    read -r del_geo || return 0
                    if [[ "${del_geo,,}" =~ ^(y|yes)$ ]]; then
                        remove_port_from_fw_rules "$del_lport" || true
                        save_config
                        log_ok "已同步删除端口 ${del_lport} 的地区限制规则"
                    fi
                fi
                log_info "提示：返回主菜单选 6 使更改生效"
                ;;
            4)
                if [ "$ENABLE_PF" = "yes" ]; then
                    ENABLE_PF="no"
                else
                    ENABLE_PF="yes"
                fi
                save_config
                log_ok "端口转发总开关已切换为: ${ENABLE_PF}（返回主菜单选 6 使更改生效）"
                ;;
            5)
                refresh_pf_dns || true
                ;;
            0)
                return 0
                ;;
            *)
                log_warn "无效选项"
                ;;
        esac
    done
}

menu_manage_npm() {
    while true; do
        printf '\n%s--- 3. 管理 NPM 地区规则 ---%s\n' "$C_CYAN" "$C_RESET"
        printf 'NPM 总开关 : %s | 运行方式: %s | 容器: %s\n' "$ENABLE_NPM" "$NPM_RUNTIME" "${NPM_CONTAINER:-无}"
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
            IFS='|' read -r codes target <<< "$r"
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
        printf '  4) 添加 NPM 多省合并自定义组（如 gx_hb_gd）\n'
        printf '  5) 删除 NPM 自定义组\n'
        printf '  0) 返回主菜单\n'
        printf '请选择: '
        local act=""
        if ! read -r act; then
            return 0
        fi

        case "$act" in
            1)
                if [ "$ENABLE_NPM" = "yes" ]; then
                    ENABLE_NPM="no"
                else
                    ENABLE_NPM="yes"
                fi
                save_config
                log_ok "NPM 规则总开关已切换为: ${ENABLE_NPM}"
                ;;
            2)
                print_npm_detection
                if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
                    printf '是否采用以上自动检测结果？ [Y/n]: '
                    local use_det=""
                    read -r use_det || return 0
                    if [[ ! "${use_det,,}" =~ ^(n|no)$ ]]; then
                        NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
                        NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
                        NPM_OUT_DIR="$DETECTED_NPM_OUT_DIR"
                        NPM_INCLUDE_PREFIX="$DETECTED_NPM_INCLUDE_PREFIX"
                        ENABLE_NPM="yes"
                        save_config
                        log_ok "已保存自动检测到的 NPM 配置"
                        continue
                    fi
                fi
                printf '手动设置运行方式 [docker/podman/native/auto] (当前 %s): ' "$NPM_RUNTIME"
                local in_rt="" in_ct="" in_dir="" in_pre=""
                read -r in_rt || return 0
                [ -n "$in_rt" ] && NPM_RUNTIME="$in_rt"
                printf '容器名称 (当前 %s，原生模式留空): ' "$NPM_CONTAINER"
                read -r in_ct || return 0
                [ -n "$in_ct" ] && NPM_CONTAINER="$in_ct"
                printf '宿主机规则输出目录 (当前 %s): ' "$NPM_OUT_DIR"
                read -r in_dir || return 0
                [ -n "$in_dir" ] && NPM_OUT_DIR="$in_dir"
                printf 'Nginx include 前缀 (当前 %s): ' "$NPM_INCLUDE_PREFIX"
                read -r in_pre || return 0
                [ -n "$in_pre" ] && NPM_INCLUDE_PREFIX="$in_pre"
                save_config
                log_ok "NPM 路径配置已保存"
                ;;
            3)
                printf '\n选择 443 端口限制策略:\n'
                printf '  a) NPM 按站点 include 模式（推荐：从防火墙移除 443，交由 NPM 域名单独 include）\n'
                printf '  b) 防火墙全局 443 限制模式（在 nftables 层面限制所有 443 流量）\n'
                printf '请选择 [a/b]: '
                local m443=""
                read -r m443 || return 0
                case "${m443,,}" in
                    a)
                        remove_port_from_fw_rules "443" || true
                        ENABLE_NPM="yes"
                        save_config
                        log_ok "已切换为 NPM 按站点 include 模式（防火墙已移除 443 限制）"
                        ;;
                    b)
                        remove_port_from_fw_rules "443" || true
                        print_province_table
                        printf '请输入允许访问 443 端口的地区（例如 china 或 gx,hb）: '
                        local r443="" p443=""
                        read -r r443 || return 0
                        if ! p443="$(parse_regions_input "$r443")"; then
                            continue
                        fi
                        RULES+=("${p443}|443")
                        ENABLE_FW="yes"
                        save_config
                        log_ok "已配置防火墙全局 443 限制: 443 -> $(format_regions_display "$p443")"
                        ;;
                    *)
                        log_warn "无效选择"
                        ;;
                esac
                ;;
            4)
                print_province_table
                printf '请输入要合并的多个地区（如 20,17,19 或 gx,hb,gd 或 广西,湖北,广东）: '
                local reg_in="" parsed="" suggested="" gname=""
                read -r reg_in || return 0
                if ! parsed="$(parse_regions_input "$reg_in")"; then
                    continue
                fi
                suggested="$(suggest_group_name "$parsed")"
                printf '请输入自定义组名（直接回车使用默认名 %s）: ' "$suggested"
                read -r gname || return 0
                gname="${gname:-$suggested}"
                if ! is_valid_npm_group_name "$gname"; then
                    log_err "组名 '${gname}' 无效（仅允许字母/数字/下划线/横杠，且不能为纯端口或内置保留名）"
                    continue
                fi
                # 若同名自定义组已存在则覆盖更新
                local updated=0
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    IFS='|' read -r _ target <<< "${RULES[$i]}"
                    if [ "$target" = "$gname" ]; then
                        RULES[$i]="${parsed}|${gname}"
                        updated=1
                        break
                    fi
                done
                if [ "$updated" -eq 0 ]; then
                    RULES+=("${parsed}|${gname}")
                fi
                ENABLE_NPM="yes"
                save_config
                log_ok "已保存 NPM 组合 ${gname}.conf -> $(format_regions_display "$parsed")"
                printf '  NPM 面板引用: include %s/%s.conf;\n' "$NPM_INCLUDE_PREFIX" "$gname"
                ;;
            5)
                if [ "${#npm_indices[@]}" -eq 0 ]; then
                    log_warn "当前没有自定义 NPM 组"
                    continue
                fi
                printf '请输入要删除的组编号 [1-%d]: ' "${#npm_indices[@]}"
                local sel=""
                read -r sel || return 0
                if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#npm_indices[@]}" ]; then
                    log_err "编号无效"
                    continue
                fi
                local real_idx="${npm_indices[$((sel - 1))]}"
                local -a next_rules=()
                for ((i = 0; i < ${#RULES[@]}; i++)); do
                    [ "$i" -eq "$real_idx" ] && continue
                    next_rules+=("${RULES[$i]}")
                done
                RULES=()
                if [ "${#next_rules[@]}" -gt 0 ]; then
                    RULES=("${next_rules[@]}")
                fi
                save_config
                log_ok "已删除自定义组（返回主菜单选 6 同步清理对应 .conf 文件）"
                ;;
            0)
                return 0
                ;;
            *)
                log_warn "无效选项"
                ;;
        esac
    done
}

menu_advanced_settings() {
    while true; do
        printf '\n%s--- 5. 高级设置 ---%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) 额外 IPv4 白名单 (EXTRA_ALLOW)        : %s\n' "${EXTRA_ALLOW:-无}"
        printf '  2) IPv6 策略 (IPV6_MODE)                 : %s\n' "$IPV6_MODE"
        printf '  3) 内网放行 (LOCAL_ALLOW)                : %s\n' "$LOCAL_ALLOW"
        printf '  4) SSH 防锁死自动回滚 (ENABLE_SSH_ROLLBACK): %s (%ss)\n' "$ENABLE_SSH_ROLLBACK" "$SSH_ROLLBACK_TIMEOUT"
        printf '  5) 下载代理 (PROXY)                      : %s\n' "${PROXY:-直连}"
        printf '  6) 全 34 省 NPM 规则 (NPM_ALL_PROVINCES) : %s\n' "$NPM_ALL_PROVINCES"
        printf '  7) IP 库定时自动更新 (ENABLE_CRON)       : %s (%s)\n' "$ENABLE_CRON" "$CRON_SCHEDULE"
        printf '  8) 域名转发 5 分钟 DNS 刷新 (PF_DNS_CRON): %s\n' "$PF_DNS_CRON"
        printf '  0) 返回主菜单\n'
        printf '请选择: '
        local act=""
        if ! read -r act; then
            return 0
        fi
        case "$act" in
            1)
                printf '请输入额外 IPv4 白名单（多个用空格分隔，如 1.2.3.4 5.6.7.0/24；留空清空）: '
                local new_extra=""
                read -r new_extra || return 0
                if validate_extra_allow "$new_extra"; then
                    EXTRA_ALLOW="$new_extra"
                    save_config
                    log_ok "已更新 EXTRA_ALLOW"
                fi
                ;;
            2)
                if [ "$IPV6_MODE" = "drop" ]; then
                    IPV6_MODE="ignore"
                else
                    IPV6_MODE="drop"
                fi
                save_config
                log_ok "IPv6 策略已切换为: ${IPV6_MODE}"
                ;;
            3)
                if [ "$LOCAL_ALLOW" = "yes" ]; then
                    LOCAL_ALLOW="no"
                else
                    LOCAL_ALLOW="yes"
                fi
                save_config
                log_ok "内网放行已切换为: ${LOCAL_ALLOW}"
                ;;
            4)
                if [ "$ENABLE_SSH_ROLLBACK" = "yes" ]; then
                    ENABLE_SSH_ROLLBACK="no"
                    save_config
                    log_ok "已关闭 SSH 防锁死自动回滚"
                else
                    printf '请输入自动回滚超时秒数（15-300，直接回车默认 %s）: ' "$SSH_ROLLBACK_TIMEOUT"
                    local new_timeout=""
                    read -r new_timeout || return 0
                    if [ -n "$new_timeout" ]; then
                        if [[ "$new_timeout" =~ ^[0-9]+$ ]] && [ "$new_timeout" -ge 15 ] && [ "$new_timeout" -le 300 ]; then
                            SSH_ROLLBACK_TIMEOUT="$new_timeout"
                        else
                            log_err "超时秒数需在 15-300 之间"
                            continue
                        fi
                    fi
                    ENABLE_SSH_ROLLBACK="yes"
                    save_config
                    log_ok "已开启 SSH 防锁死自动回滚（${SSH_ROLLBACK_TIMEOUT} 秒）"
                fi
                ;;
            5)
                printf '请输入下载代理地址（例如 http://127.0.0.1:7890；留空改为直连）: '
                local new_proxy=""
                read -r new_proxy || return 0
                PROXY="$new_proxy"
                save_config
                log_ok "下载代理已更新为: ${PROXY:-直连}"
                ;;
            6)
                if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
                    NPM_ALL_PROVINCES="no"
                else
                    NPM_ALL_PROVINCES="yes"
                fi
                save_config
                log_ok "全 34 省 NPM 规则生成开关已切换为: ${NPM_ALL_PROVINCES}"
                ;;
            7)
                if [ "$ENABLE_CRON" = "yes" ]; then
                    ENABLE_CRON="no"
                    save_config
                    sync_cron
                    log_ok "已关闭 IP 库定时自动更新"
                else
                    printf '请输入 Cron 表达式（直接回车使用默认 "%s"，即每周二 04:30）: ' "$CRON_SCHEDULE"
                    local new_sched=""
                    read -r new_sched || return 0
                    [ -n "$new_sched" ] && CRON_SCHEDULE="$new_sched"
                    ENABLE_CRON="yes"
                    save_config
                    sync_cron
                    log_ok "已开启 IP 库定时自动更新: ${CRON_SCHEDULE}"
                fi
                ;;
            8)
                if [ "$PF_DNS_CRON" = "yes" ]; then
                    PF_DNS_CRON="no"
                else
                    PF_DNS_CRON="yes"
                fi
                save_config
                sync_cron
                log_ok "域名转发 5 分钟 DNS 自动刷新已切换为: ${PF_DNS_CRON}"
                ;;
            0)
                return 0
                ;;
            *)
                log_warn "无效选项"
                ;;
        esac
    done
}

interactive_menu() {
    require_root
    load_config

    while true; do
        print_status_banner
        printf '  1. 管理端口地区限制（防火墙，仅作用于配置端口）\n'
        printf '  2. 管理端口转发加速（支持 Emby 等 TCP/UDP 与域名目标）\n'
        printf '  3. 管理 NPM 地区规则（自动检测目录、443 策略、多省合并组）\n'
        printf '  4. 查看 NPM 引用清单（直接复制 include /data/geoip/gx.conf; 等）\n'
        printf '  5. 高级设置（白名单、IPv6、SSH 60秒防锁死回滚、代理、定时更新）\n'
        printf '  6. 立即应用所有规则（更新 IP 库 + 防火墙 + 端口转发 + NPM）\n'
        printf '  7. 清理旧规则与历史残留（geoip-region / geoip-all / 孤立 .conf）\n'
        printf '  8. 查看当前详细状态与日志\n'
        printf '  9. 更新 setip 到最新版本\n'
        printf ' 10. 完全卸载 setip\n'
        printf '  0. 退出\n'
        printf '\n请输入选项 [0-10]: '

        local choice=""
        if ! read -r choice; then
            printf '\n'
            return 0
        fi

        case "$choice" in
            1) menu_manage_fw ;;
            2) menu_manage_pf ;;
            3) menu_manage_npm ;;
            4) show_npm_cheatsheet ;;
            5) menu_advanced_settings ;;
            6) apply_all || true ;;
            7)
                local legacy_out=""
                if legacy_out="$(detect_legacy_items 2>/dev/null)"; then
                    printf '\n检测到以下旧版残留:\n'
                    printf '%s\n' "$legacy_out" | sed 's/^/  - /'
                    printf '是否一键清理以上旧版残留？ [y/N]: '
                    local c_ans=""
                    read -r c_ans || true
                    if [[ "${c_ans,,}" =~ ^(y|yes)$ ]]; then
                        cleanup_legacy
                    else
                        log_info "已取消清理"
                    fi
                else
                    log_ok "未检测到任何旧版残留"
                fi
                ;;
            8) show_status ;;
            9) self_update || true ;;
            10)
                uninstall_setip 0
                if [ ! -f "$CONF_FILE" ]; then
                    return 0
                fi
                ;;
            0)
                printf '已退出 setip。\n'
                return 0
                ;;
            *)
                log_warn "无效选项: ${choice}"
                ;;
        esac
    done
}

# ==================== 帮助与入口 ====================
print_help() {
    cat <<EOF
setip v${SETIP_VERSION} - Linux / Debian GeoIP 地区访问限制 & 端口转发管理工具 (nftables + NPM)

用法:
  setip                     启动交互式管理菜单
  setip apply [--force]     更新 IP 库并应用防火墙、端口转发与 NPM 规则
  setip update [--force]    同 apply（供 crontab 定时任务调用）
  setip pf-refresh          仅刷新域名端口转发的 DNS 解析并按需更新规则
  setip status              查看当前规则、端口转发、nftables 与日志状态
  setip detect-npm          自动检测 NPM 安装方式与目录
  setip cleanup-legacy      自动清理旧版 geoip_region / geoip_all 残留
  setip uninstall [--yes]   完全卸载 setip（清空规则、转发、服务、cron 与配置）
  setip --version           显示版本号
  setip --help              显示此帮助信息
EOF
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        "")
            interactive_menu
            ;;
        apply|update)
            shift
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --force|-f) SETIP_FORCE="1" ;;
                    *) log_err "未知参数: $1"; exit 1 ;;
                esac
                shift
            done
            apply_all
            ;;
        pf-refresh)
            refresh_pf_dns
            ;;
        status)
            show_status
            ;;
        detect-npm)
            print_npm_detection
            ;;
        cleanup-legacy)
            require_root
            load_config
            cleanup_legacy
            ;;
        uninstall)
            shift
            local auto_yes="0"
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --yes|-y) auto_yes="1" ;;
                    *) log_err "未知参数: $1"; exit 1 ;;
                esac
                shift
            done
            uninstall_setip "$auto_yes"
            ;;
        --version|-v|version)
            printf 'setip %s\n' "$SETIP_VERSION"
            ;;
        --help|-h|help)
            print_help
            ;;
        *)
            log_err "未知子命令: ${cmd}"
            print_help >&2
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]] && [ "${SETIP_LIB_ONLY:-0}" != "1" ]; then
    main "$@"
fi
