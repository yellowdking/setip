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
# @@EMBED_ENGINE_PY@@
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
