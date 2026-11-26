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
