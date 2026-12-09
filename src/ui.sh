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
        printf '开关: %s | 方式: %s (%s) | 全 34 省: %s | CF 真实 IP: %s\n' "$ENABLE_NPM" "$NPM_RUNTIME" "$ct_disp" "$NPM_ALL_PROVINCES" "${NPM_CF_REALIP:-no}"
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
        printf '  9) Cloudflare 真实 IP: %s\n' "${NPM_CF_REALIP:-no}"
        printf '  10) 清理站点 include\n'
        printf '  0) 返回\n'
        local act="" rc=0
        prompt_read act "请选择 [0-10]: " "" 0 || rc=$?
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
                local prev_cf="${NPM_CF_REALIP:-no}"
                if [ "$prev_cf" = "yes" ]; then
                    NPM_CF_REALIP="no"
                else
                    NPM_CF_REALIP="yes"
                fi
                if ! _ui_save_config; then
                    NPM_CF_REALIP="$prev_cf"
                    continue
                fi
                log_ok "Cloudflare 真实 IP: ${NPM_CF_REALIP}"
                if [ "$NPM_CF_REALIP" = "no" ] && find_proxy_host_refs "cloudflare-realip.conf" >/dev/null 2>&1; then
                    if prompt_confirm "同步移除站点 cloudflare-realip.conf 引用？ [Y/n]: " y; then
                        if ! clean_npm_geoip_includes "cloudflare-realip.conf"; then
                            log_warn "清理站点 cloudflare-realip.conf 引用失败"
                        fi
                    fi
                fi
                if [ "$ENABLE_NPM" = "yes" ]; then
                    CONFIG_DIRTY=1
                    prompt_apply_modules npm || true
                else
                    set_last_notice ok "Cloudflare 真实 IP: ${NPM_CF_REALIP}（NPM 未开启）"
                fi
                ;;
            10)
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
