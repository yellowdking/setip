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
