# ==================== 防火墙、端口转发、回滚、Systemd/Cron 与旧版清理 ====================

clear_firewall_table() {
    if command -v nft >/dev/null 2>&1; then
        if nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
            nft delete table inet "$NFT_TABLE" || {
                log_err "清空 nftables 表失败: table inet ${NFT_TABLE}"
                return 1
            }
            log_ok "已清空 nftables 表: table inet ${NFT_TABLE}"
        fi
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
            sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
        fi
    else
        if [ -f "$SYSCTL_PF_FILE" ]; then
            rm -f -- "$SYSCTL_PF_FILE" || return 1
            log_info "已移除转发内核配置文件: ${SYSCTL_PF_FILE}"
        fi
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
        if iptables -nL DOCKER-USER >/dev/null 2>&1; then
            chain="DOCKER-USER"
        else
            fwd_rules="$(iptables -S FORWARD 2>/dev/null || true)"
            if [ -n "$fwd_rules" ] && grep -qx -- '-P FORWARD DROP' <<< "$fwd_rules"; then
                chain="FORWARD"
            fi
        fi

        if [ -z "$chain" ]; then
            return 0
        fi

        if ! iptables -C "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null; then
            iptables -I "$chain" 1 -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT || {
                log_err "无法向 iptables ${chain} 链添加端口转发兼容放行规则"
                return 1
            }
            log_ok "已添加 iptables ${chain} 链端口转发放行规则（兼容 Docker/FORWARD DROP）"
        fi
    else
        local chain removed=0
        for chain in DOCKER-USER FORWARD; do
            if [ "$chain" = "DOCKER-USER" ] && ! iptables -nL DOCKER-USER >/dev/null 2>&1; then
                continue
            fi
            while iptables -C "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null; do
                iptables -D "$chain" -m connmark --mark "$mark_spec" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || break
                removed=$((removed + 1))
            done
        done
        if [ "$removed" -gt 0 ]; then
            log_info "已移除 iptables 端口转发兼容放行规则（共 ${removed} 条）"
        fi
    fi
}

clear_forward_table() {
    if command -v nft >/dev/null 2>&1; then
        if nft list table ip "$PF_NFT_TABLE" >/dev/null 2>&1; then
            nft delete table ip "$PF_NFT_TABLE" || {
                log_err "清空 nftables 端口转发表失败: table ip ${PF_NFT_TABLE}"
                return 1
            }
            log_ok "已清空 nftables 端口转发表: table ip ${PF_NFT_TABLE}"
        fi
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
    local nft_bin
    nft_bin="$(command -v nft 2>/dev/null || printf '/usr/sbin/nft')"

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
ExecStart=/bin/sh -ec 'if [ -f "${esc_rules}" ]; then "${esc_nft}" -f "${esc_rules}"; fi; if [ -f "${esc_pf}" ]; then "${esc_nft}" -f "${esc_pf}"; if command -v iptables >/dev/null 2>&1; then if iptables -nL DOCKER-USER >/dev/null 2>&1; then iptables -C DOCKER-USER -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || iptables -I DOCKER-USER 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT; elif iptables -S FORWARD 2>/dev/null | grep -qx -- "-P FORWARD DROP"; then iptables -C FORWARD -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -m connmark --mark "${mark_spec}" -m comment --comment "setip-forward" -j ACCEPT; fi; fi; fi'

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$unit_path" || true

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
            local bin_dir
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
    current="$(crontab -l 2>/dev/null || true)"
    if [ -n "$current" ]; then
        local bin_clean="${SETIP_BIN_PATH%/}"
        local escaped_bin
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
        if ! printf '%s\n' "$new_tab" | crontab -; then
            log_err "写入 crontab 失败，请检查 Cron 表达式或系统权限"
            return 1
        fi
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
    [ -n "$fname" ] || return 1

    local -a ph_files=()
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob

    local f d
    if [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
        if [ -d "$SETIP_NPM_PROXY_HOST_DIR" ]; then
            for f in "${SETIP_NPM_PROXY_HOST_DIR%/}"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi
    else
        local out_dir="${NPM_OUT_DIR%/}"
        local data_dir
        data_dir="$(dirname "$out_dir")"
        for d in proxy_host redirection_host dead_host stream custom; do
            if [ -d "${data_dir}/nginx/${d}" ]; then
                for f in "${data_dir}/nginx/${d}"/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        done
        if [ "${NPM_RUNTIME:-auto}" = "native" ] || [[ "$out_dir" == /etc/nginx || "$out_dir" == /etc/nginx/* ]]; then
            if [ -f "/etc/nginx/nginx.conf" ]; then
                ph_files+=("/etc/nginx/nginx.conf")
            fi
            if [ -d "/etc/nginx/conf.d" ]; then
                for f in /etc/nginx/conf.d/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
            if [ -d "/etc/nginx/sites-enabled" ]; then
                for f in /etc/nginx/sites-enabled/*; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        fi
    fi

    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi

    if [ "${#ph_files[@]}" -eq 0 ]; then
        return 1
    fi

    local escaped
    escaped="$(escape_ere "$fname")"
    local matches=""
    matches="$(grep -lE -- "^[[:space:]]*include[[:space:]]+['\"]?([^'\";]*/)?${escaped}['\"]?[[:space:]]*;" "${ph_files[@]}" </dev/null 2>/dev/null || true)"
    if [ -n "$matches" ]; then
        printf '%s' "$matches"
        return 0
    fi
    return 1
}

_build_legacy_cron_re() {
    local legacy_clean="${SETIP_LEGACY_ROOT_DIR%/}"
    local dir_clean="${SETIP_DIR%/}"
    local re='/root/geoip(/|$|[[:space:]])'

    if [ -n "$legacy_clean" ] && [ "$legacy_clean" != "/root/geoip" ] && validate_safe_path "$legacy_clean"; then
        local escaped_legacy
        escaped_legacy="$(escape_ere "$legacy_clean")"
        re="${re}|${escaped_legacy}(/|\$|[[:space:]])"
    fi
    if [ -n "$dir_clean" ] && validate_safe_path "$dir_clean"; then
        local escaped_dir
        escaped_dir="$(escape_ere "$dir_clean")"
        re="${re}|${escaped_dir}/update\.sh([[:space:]]|\$)"
    fi
    printf '(%s|geoip-region|geoip-all)' "$re"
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
        local ctab legacy_cron_re
        ctab="$(crontab -l 2>/dev/null || true)"
        legacy_cron_re="$(_build_legacy_cron_re)"
        if [ -n "$ctab" ] && grep -qE -- "$legacy_cron_re" <<< "$ctab"; then
            items+=("旧版 crontab 定时任务")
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

cleanup_legacy() {
    local cleaned=0
    if command -v nft >/dev/null 2>&1; then
        local tbl
        for tbl in geoip_region geoip_all; do
            if nft list table inet "$tbl" >/dev/null 2>&1; then
                nft delete table inet "$tbl" || {
                    log_err "删除旧 nftables 表失败: table inet ${tbl}"
                    return 1
                }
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
            rm -f -- "$svc_path"
            log_ok "已移除旧 systemd 服务: ${svc}"
            cleaned=$((cleaned + 1))
        fi
    done
    if [ "$cleaned" -gt 0 ] && [ "$SETIP_SKIP_SYSTEMD" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    if [ -d "$SETIP_LEGACY_ROOT_DIR" ]; then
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
        local ctab filtered legacy_cron_re
        ctab="$(crontab -l 2>/dev/null || true)"
        legacy_cron_re="$(_build_legacy_cron_re)"
        if [ -n "$ctab" ] && grep -qE -- "$legacy_cron_re" <<< "$ctab"; then
            filtered="$(_grep_filter_out -vE "$legacy_cron_re" "$ctab")" || return 1
            if [ -n "$filtered" ]; then
                if ! printf '%s\n' "$filtered" | crontab -; then
                    log_err "更新 crontab 失败"
                    return 1
                fi
            else
                crontab -r 2>/dev/null || true
            fi
            log_ok "已清理旧版 crontab 定时任务"
            cleaned=$((cleaned + 1))
        fi
    fi

    if [ -d "$NPM_OUT_DIR" ]; then
        local -a legacy_confs=()
        local ng_was_set=0 f base refs
        shopt -q nullglob && ng_was_set=1
        shopt -s nullglob
        for f in "${NPM_OUT_DIR%/}"/[0-9][0-9][0-9][0-9][0-9][0-9].conf "${NPM_OUT_DIR%/}"/allow.conf; do
            [ -f "$f" ] && legacy_confs+=("$f")
        done
        if [ "$ng_was_set" -eq 0 ]; then
            shopt -u nullglob
        fi

        for f in ${legacy_confs[@]+"${legacy_confs[@]}"}; do
            base="$(basename "$f")"
            if refs="$(find_proxy_host_refs "$base")"; then
                log_warn "跳过删除旧文件 ${base}：仍被 NPM 站点配置引用 (${refs//$'\n'/, })，请先在 NPM 面板修改为简码文件名！"
            else
                rm -f -- "$f"
                log_ok "已清理未被引用的旧版 NPM 规则文件: ${base}"
                cleaned=$((cleaned + 1))
            fi
        done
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
        mkdir -p "$CACHE_DIR" || return 1
        cp -a "${src_dir}"/*.txt "${CACHE_DIR}/" || return 1
        log_ok "IP 名单下载成功并已更新缓存"
        return 0
    else
        log_warn "IP 名单下载不完整，清理残缺文件并回退使用本地缓存: ${CACHE_DIR}"
        rm -f -- "${src_dir}"/*.txt
        if [ -s "${CACHE_DIR}/china.txt" ]; then
            cp -a "${CACHE_DIR}"/*.txt "${src_dir}/" 2>/dev/null || {
                log_err "从本地缓存复制 IP 名单失败！"
                return 1
            }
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
    SETIP_MOCK_DNS_MAP="${SETIP_MOCK_DNS_MAP:-}" \
    python3 - <<'PY'
# @@EMBED_ENGINE_PY@@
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

    if ! nft -c -f "$final_nft"; then
        log_err "nftables 规则语法预检失败，已中止应用"
        return 1
    fi

    local rb_dir
    rb_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-rb.XXXXXX")" || {
        log_err "创建防火墙回滚临时目录失败"
        return 1
    }
    local prev_backup="${rb_dir}/prev.nft"
    local rb_lock="${rb_dir}/lock"
    local has_prev=0
    if [ -f "$RULES_NFT" ]; then
        if ! cp -a "$RULES_NFT" "$prev_backup"; then
            log_err "备份当前防火墙规则失败"
            rm -rf -- "$rb_dir"
            return 1
        fi
        has_prev=1
    fi

    if ! install -m 0644 "$final_nft" "$RULES_NFT"; then
        log_err "写入离线防火墙规则文件失败: ${RULES_NFT}"
        rm -rf -- "$rb_dir"
        return 1
    fi
    if ! nft -f "$RULES_NFT"; then
        log_err "加载 nftables 规则失败，正在恢复之前的规则..."
        if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
            install -m 0644 "$prev_backup" "$RULES_NFT" || true
            nft -f "$RULES_NFT" >/dev/null 2>&1 || true
        else
            rm -f -- "$RULES_NFT"
        fi
        rm -rf -- "$rb_dir"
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
        rm -rf -- "$rb_dir"
        log_ok "nftables 规则已原子替换并生效（表: table inet ${NFT_TABLE}）"
        return 0
    fi

    local rb_timeout="${SSH_ROLLBACK_TIMEOUT:-60}"
    if ! [[ "$rb_timeout" =~ ^[0-9]+$ ]] || [ "$rb_timeout" -lt 5 ]; then
        rb_timeout=60
    fi
    local bg_wait=$((rb_timeout + 3))

    (
        trap '' HUP INT
        spid=""
        trap '[ -n "$spid" ] && kill "$spid" 2>/dev/null || true; [ -n "$spid" ] && wait "$spid" 2>/dev/null || true; exit 0' TERM
        sleep "$bg_wait" &
        spid=$!
        wait "$spid" || true
        if mkdir "$rb_lock" 2>/dev/null; then
            if [ "$has_prev" -eq 1 ] && [ -f "$prev_backup" ]; then
                install -m 0644 "$prev_backup" "$RULES_NFT" >/dev/null 2>&1 || true
                nft -f "$RULES_NFT" >/dev/null 2>&1 || true
            else
                if command -v nft >/dev/null 2>&1 && nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
                    nft delete table inet "$NFT_TABLE" >/dev/null 2>&1 || true
                fi
                rm -f -- "$RULES_NFT" >/dev/null 2>&1 || true
            fi
            rm -rf -- "$rb_dir" >/dev/null 2>&1 || true
        fi
    ) </dev/null >/dev/null 2>&1 &
    local rb_pid=$!

    local old_int_trap old_term_trap
    old_int_trap="$(trap -p INT || true)"
    old_term_trap="$(trap -p TERM || true)"

    local rb_interrupted=0
    local confirmed=0
    local deadline=$((SECONDS + rb_timeout))
    local rem confirm="" read_rc=0

    trap 'rb_interrupted=1' INT TERM

    log_warn "检测到当前规则包含 SSH 端口，已启动 ${rb_timeout} 秒自动回滚保护！"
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
            confirm="${confirm%$'\r'}"
            confirm="${confirm#"${confirm%%[![:space:]]*}"}"
            confirm="${confirm%"${confirm##*[![:space:]]}"}"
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

    if [ "$confirmed" -eq 1 ]; then
        if mkdir "$rb_lock" 2>/dev/null; then
            kill "$rb_pid" 2>/dev/null || true
            wait "$rb_pid" 2>/dev/null || true
            rm -rf -- "$rb_dir" 2>/dev/null || true
            log_ok "已确认 SSH 连通性正常，保留当前防火墙规则（表: table inet ${NFT_TABLE}）"
            return 0
        fi
        wait "$rb_pid" 2>/dev/null || true
        log_warn "确认超时，后台保护已自动回滚防火墙规则，请重新应用！"
        return 1
    fi

    printf '\n'
    if mkdir "$rb_lock" 2>/dev/null; then
        kill "$rb_pid" 2>/dev/null || true
        wait "$rb_pid" 2>/dev/null || true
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
            if [ "$rb_interrupted" -ne 0 ]; then
                log_warn "收到中断信号，已立即自动清空 table inet ${NFT_TABLE} 防止锁死！"
            else
                log_warn "未确认 SSH 连通性，已自动清空 table inet ${NFT_TABLE} 防止锁死！"
            fi
        fi
        rm -rf -- "$rb_dir" 2>/dev/null || true
    else
        wait "$rb_pid" 2>/dev/null || true
        log_warn "未确认 SSH 连通性，后台保护已自动回滚防火墙规则！"
    fi
    return 1
}

apply_all() {
    require_root || return 1
    ensure_dependencies || return 1
    load_config || return 1

    # 若防火墙、NPM 与端口转发均关闭，无需下载，直接清空两张表并同步 cron
    if [ "$ENABLE_FW" != "yes" ] && [ "$ENABLE_NPM" != "yes" ] && [ "$ENABLE_PF" != "yes" ]; then
        clear_firewall_table || return 1
        clear_forward_table || return 1
        sync_cron || return 1
        CONFIG_DIRTY=0
        log_ok "防火墙、端口转发与 NPM 均已关闭，已清空所有规则"
        return 0
    fi

    local work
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
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    local has_fw_rules=0
    local r _target
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r _ _target <<< "$r"
        if is_port_target "$_target" || [[ "$_target" =~ ^[[:space:]]*[0-9]+([[:space:],，、;；]+[0-9]+)*[[:space:]]*$ ]]; then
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
        download_ip_lists "$src_dir" || return 1
    else
        pf_only=1
    fi

    run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" "$pf_only" || return 1

    local fw_count pf_count ssh_risk ssh_ip ssh_port ssh_port_covered ssh_client_unknown
    fw_count="$(read_meta_field "$out_meta" "fw_rule_count")" || return 1
    pf_count="$(read_meta_field "$out_meta" "pf_rule_count")" || return 1
    ssh_risk="$(read_meta_field "$out_meta" "ssh_risk")" || return 1
    ssh_ip="$(read_meta_field "$out_meta" "ssh_client_ip")" || return 1
    ssh_port="$(read_meta_field "$out_meta" "ssh_server_port")" || return 1
    ssh_port_covered="$(read_meta_field "$out_meta" "ssh_port_covered")" || return 1
    ssh_client_unknown="$(read_meta_field "$out_meta" "ssh_client_unknown")" || return 1
    fw_count="${fw_count:-0}"
    pf_count="${pf_count:-0}"

    # SSH 防锁死检查
    if [ "$ENABLE_FW" = "yes" ] && [ "$fw_count" -gt 0 ] && [ -n "$ssh_risk" ] && [ "$ssh_risk" != "none" ]; then
        log_warn "============================================================"
        log_warn "SSH 防锁死警告！当前 SSH 连接端口 ${ssh_port} 在防火墙限制范围内！"
        if [ "$ssh_risk" = "ipv6_drop" ]; then
            log_warn "您当前正通过 IPv6 (${ssh_ip}) 连接，而 IPV6_MODE=drop 将拦截新的 IPv6 SSH 登录连接！"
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
                printf '  3) 强制继续应用（将拦截后续 IPv6 SSH 连接）\n'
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
                        save_config || return 1
                        log_ok "已将 ${ssh_ip} 加入 EXTRA_ALLOW，重新生成规则..."
                        run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 || return 1
                        fw_count="$(read_meta_field "$out_meta" "fw_rule_count")" || return 1
                        pf_count="$(read_meta_field "$out_meta" "pf_rule_count")" || return 1
                        ssh_port_covered="$(read_meta_field "$out_meta" "ssh_port_covered")" || return 1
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
    elif [ "$ENABLE_FW" = "yes" ] && [ "$fw_count" -gt 0 ] \
        && { [ "$ssh_client_unknown" = "True" ] || [ "$ssh_client_unknown" = "true" ]; } \
        && { [ -z "$ssh_risk" ] || [ "$ssh_risk" = "none" ]; }; then
        log_warn "当前防火墙规则覆盖 SSH 端口，但未能检测到客户端 IP（可能被 sudo/su/tmux 清除），无法预检当前连接是否命中白名单！"
        log_warn "交互模式下已启用 ${SSH_ROLLBACK_TIMEOUT:-60} 秒自动回滚保护；请确认当前 IP 位于允许地区或 EXTRA_ALLOW 中。"
    fi

    # 应用或清空 GeoIP 防火墙表 (table inet setip_geoip)
    local fw_active=0
    if [ "$ENABLE_FW" = "yes" ] && [ "$fw_count" -gt 0 ] && [ -s "$out_nft" ]; then
        local final_nft="${work}/final.nft"
        {
            printf 'table inet %s\n' "$NFT_TABLE"
            printf 'delete table inet %s\n' "$NFT_TABLE"
            cat "$out_nft"
        } > "$final_nft" || return 1

        if ! apply_nft_with_rollback "$final_nft" "$ssh_port_covered"; then
            return 1
        fi
        fw_active=1
    else
        clear_firewall_table || return 1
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
        } > "$final_pf_nft" || return 1

        nft -c -f "$final_pf_nft" || {
            log_err "端口转发 nftables 规则语法预检失败，已中止应用"
            return 1
        }
        install -m 0644 "$final_pf_nft" "$PF_NFT" || return 1
        nft -f "$PF_NFT" || {
            log_err "加载端口转发 nftables 规则失败"
            return 1
        }
        if [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE" || return 1
        fi
        sync_forward_sysctl 1 || return 1
        sync_pf_forward_compat 1 || return 1
        pf_active=1
        log_ok "端口转发规则已原子替换并生效（表: table ip ${PF_NFT_TABLE}，共 ${pf_count} 条）"
    else
        clear_forward_table || return 1
        if [ "$ENABLE_PF" = "yes" ]; then
            log_info "当前无端口转发规则，已确保清空 table ip ${PF_NFT_TABLE}"
        else
            log_info "端口转发开关已关闭，已清空 table ip ${PF_NFT_TABLE}"
        fi
    fi

    # 同步 systemd 持久化服务（任一 nftables 规则启用时生效）
    if [ "$fw_active" -eq 1 ] || [ "$pf_active" -eq 1 ]; then
        sync_systemd || return 1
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
                cleanup_legacy || true
            else
                log_info "已跳过清理（可随时运行 setip cleanup-legacy 清理）"
            fi
        else
            log_warn "非交互模式已跳过自动清理，建议运行 'setip cleanup-legacy' 清理旧版残留"
        fi
    fi

    # 同步 NPM 规则
    if [ "$ENABLE_NPM" = "yes" ]; then
        deploy_npm_confs "$gen_npm" "${work}/npm_bak" || return 1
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

    sync_cron || return 1
    CONFIG_DIRTY=0
    rm -rf -- "$work" 2>/dev/null || true
    log_ok "全部配置已同步完成！"
}

_run_npm_only_generator() {
    # shellcheck disable=SC2034
    local ENABLE_FW="no" ENABLE_PF="no" ENABLE_NPM="yes"
    run_python_generator "$@"
}

apply_npm_only() {
    require_root || return 1
    ensure_dependencies || return 1
    load_config || return 1

    if [ "$ENABLE_NPM" != "yes" ]; then
        log_err "当前未开启 NPM 规则同步（ENABLE_NPM=${ENABLE_NPM}），无法应用 NPM 规则"
        return 1
    fi

    local work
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
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    download_ip_lists "$src_dir" || return 1
    _run_npm_only_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 0 || return 1
    deploy_npm_confs "$gen_npm" "${work}/npm_bak" || return 1

    rm -rf -- "$work" 2>/dev/null || true
    return 0
}

refresh_pf_dns() {
    require_root || return 1
    load_config || return 1

    if [ "$ENABLE_PF" != "yes" ] || [ "${#PF_RULES[@]}" -eq 0 ]; then
        if [ -t 1 ]; then
            log_info "当前未启用端口转发或无端口转发规则，无需刷新域名解析"
        fi
        return 0
    fi

    local work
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
    local out_pf_dns_state="${work}/pf-dns.json"
    mkdir -p "$src_dir" "$gen_npm" || return 1

    run_python_generator "$src_dir" "$gen_npm" "$out_nft" "$out_pf_nft" "$out_meta" "$out_pf_dns_state" 1 || return 1

    local pf_count pf_domain_count pf_dns_changed table_loaded=0
    pf_count="$(read_meta_field "$out_meta" "pf_rule_count")" || return 1
    pf_domain_count="$(read_meta_field "$out_meta" "pf_domain_count")" || return 1
    pf_dns_changed="$(read_meta_field "$out_meta" "pf_dns_changed")" || return 1
    pf_count="${pf_count:-0}"
    pf_domain_count="${pf_domain_count:-0}"

    if [ "$pf_count" -eq 0 ] || [ ! -s "$out_pf_nft" ]; then
        if [ -t 1 ]; then
            log_info "当前无有效的端口转发规则"
        fi
        rm -rf -- "$work" 2>/dev/null || true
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
        } > "$final_pf_nft" || return 1

        nft -c -f "$final_pf_nft" || {
            log_err "端口转发 nftables 规则语法预检失败"
            return 1
        }
        install -m 0644 "$final_pf_nft" "$PF_NFT" || return 1
        nft -f "$PF_NFT" || {
            log_err "加载端口转发 nftables 规则失败"
            return 1
        }
        if [ -f "$out_pf_dns_state" ]; then
            install -m 0644 "$out_pf_dns_state" "$PF_DNS_STATE" || return 1
        fi
        sync_forward_sysctl 1 || return 1
        sync_pf_forward_compat 1 || return 1
        sync_systemd || return 1
        log_ok "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到端口转发目标域名解析变更，已刷新 table ip ${PF_NFT_TABLE}"
    elif [ -t 1 ]; then
        if [ "$pf_domain_count" -eq 0 ]; then
            log_info "当前端口转发规则均为固定 IPv4 目标，无域名需要刷新"
        else
            log_info "端口转发目标域名解析未发生变化（共 ${pf_domain_count} 个域名，table ip ${PF_NFT_TABLE} 已就绪）"
        fi
    fi

    rm -rf -- "$work" 2>/dev/null || true
    return 0
}
