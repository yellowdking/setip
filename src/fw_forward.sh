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
# @@EMBED_ENGINE_PY@@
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
