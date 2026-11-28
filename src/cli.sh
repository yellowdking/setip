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

    if [ -f "$CONF_FILE" ] && [ ! -r "$CONF_FILE" ]; then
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
