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
