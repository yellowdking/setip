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
