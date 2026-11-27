# ==================== NPM 自动检测与部署 ====================
detect_npm() {
    DETECTED_NPM_FOUND="no"
    DETECTED_NPM_RUNTIME="none"
    DETECTED_NPM_CONTAINER=""
    DETECTED_NPM_DATA_DIR=""
    DETECTED_NPM_OUT_DIR=""
    DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
    DETECTED_NPM_STATUS=""
    DETECTED_NPM_MOUNT_TYPE=""

    local rt cname cimage cstatus ps_out
    local lower_img lower_name
    local mount_fmt=$'{{range .Mounts}}{{.Destination}}|{{.Source}}|{{.Type}}\n{{end}}'

    for rt in docker podman; do
        if ! command -v "$rt" >/dev/null 2>&1; then
            continue
        fi
        ps_out="$("$rt" ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null || true)"
        [ -z "$ps_out" ] && continue

        local best_score=0 best_name="" best_status="" best_data_dir="" best_out_dir="" best_mount_type="" best_has_mount=0
        local -a matched_candidates=()

        while IFS='|' read -r cname cimage cstatus; do
            [ -z "$cname" ] && continue
            lower_img="${cimage,,}"
            lower_name="${cname,,}"

            # 明确排除伴生数据库/缓存容器（如 npm-db / mariadb / mysql / postgres / redis）
            case "$lower_img" in
                *mariadb*|*mysql*|*postgres*|*redis*|*memcached*)
                    continue
                    ;;
            esac

            local img_match=0 name_match=0
            if [[ "$lower_img" == *nginx-proxy-manager* ]] || [[ "$lower_img" == *npmplus* ]]; then
                img_match=1
            fi
            if [[ "$lower_name" == "npm" ]] || [[ "$lower_name" == *nginx-proxy-manager* ]] || [[ "$lower_name" == *npmplus* ]] || [[ "$lower_name" == npm[-_]* ]] || [[ "$lower_name" == *[-_]npm ]]; then
                name_match=1
            fi
            if [ "$img_match" -eq 0 ] && [ "$name_match" -eq 0 ]; then
                continue
            fi

            local score=0 c_state="stopped"
            [ "$img_match" -eq 1 ] && score=$((score + 100))
            [ "$name_match" -eq 1 ] && score=$((score + 20))
            if [[ "${cstatus,,}" == up* ]]; then
                c_state="running"
                score=$((score + 10))
            fi

            local mounts_out m_line m_dest m_src m_type
            local geoip_src="" geoip_type="" data_src="" data_type=""
            mounts_out="$("$rt" inspect --format "$mount_fmt" "$cname" 2>/dev/null || true)"
            while IFS= read -r m_line; do
                [ -z "$m_line" ] && continue
                if [[ "$m_line" == *"|"* ]]; then
                    IFS='|' read -r m_dest m_src m_type <<< "$m_line"
                    m_dest="$(strip_trailing_slash "$m_dest")"
                    m_src="$(strip_trailing_slash "$m_src")"
                    if [ "$m_dest" = "/data/geoip" ] && [ -n "$m_src" ]; then
                        geoip_src="$m_src"
                        geoip_type="${m_type:-bind}"
                    elif [ "$m_dest" = "/data" ] && [ -n "$m_src" ]; then
                        data_src="$m_src"
                        data_type="${m_type:-bind}"
                    fi
                elif [ -z "$data_src" ] && [[ "$m_line" == /* ]]; then
                    # 兼容仅返回单个宿主机 /data 路径的精简 inspect 输出
                    data_src="$(strip_trailing_slash "$m_line")"
                    data_type="bind"
                fi
            done <<< "$mounts_out"

            local cand_data="" cand_out="" cand_mtype="" cand_has_mount=0
            if [ -n "$geoip_src" ] && [ -d "$geoip_src" ]; then
                cand_out="$geoip_src"
                cand_data="$(dirname "$geoip_src")"
                cand_mtype="$geoip_type"
                cand_has_mount=1
                score=$((score + 40))
            elif [ -n "$data_src" ] && [ -d "$data_src" ]; then
                cand_data="$data_src"
                cand_out="${data_src}/geoip"
                cand_mtype="$data_type"
                cand_has_mount=1
                score=$((score + 30))
            elif [ -n "$geoip_src" ]; then
                cand_out="$geoip_src"
                cand_data="$(dirname "$geoip_src")"
                cand_mtype="$geoip_type"
            elif [ -n "$data_src" ]; then
                cand_data="$data_src"
                cand_out="${data_src}/geoip"
                cand_mtype="$data_type"
            fi

            matched_candidates+=("${cname}(${cimage}, ${c_state})")
            if [ "$score" -gt "$best_score" ]; then
                best_score="$score"
                best_name="$cname"
                best_status="$c_state"
                best_data_dir="$cand_data"
                best_out_dir="$cand_out"
                best_mount_type="$cand_mtype"
                best_has_mount="$cand_has_mount"
            fi
        done <<< "$ps_out"

        if [ -n "$best_name" ]; then
            if [ "${#matched_candidates[@]}" -gt 1 ]; then
                log_warn "检测到多个疑似 NPM 容器 (${matched_candidates[*]})，已自动优先选择: ${best_name}"
            fi
            if [ "$best_has_mount" -eq 1 ]; then
                DETECTED_NPM_FOUND="yes"
                DETECTED_NPM_RUNTIME="$rt"
                DETECTED_NPM_CONTAINER="$best_name"
                DETECTED_NPM_DATA_DIR="$best_data_dir"
                DETECTED_NPM_OUT_DIR="$best_out_dir"
                DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
                DETECTED_NPM_STATUS="$best_status"
                DETECTED_NPM_MOUNT_TYPE="$best_mount_type"
                return 0
            else
                # 不提前 return 0：保留告警日志并继续探测后续运行时（Podman / 原生目录），避免废弃容器阻断检测
                if [ "$DETECTED_NPM_RUNTIME" = "none" ]; then
                    DETECTED_NPM_RUNTIME="$rt"
                    DETECTED_NPM_CONTAINER="$best_name"
                    DETECTED_NPM_STATUS="$best_status"
                    DETECTED_NPM_MOUNT_TYPE="${best_mount_type:-none}"
                fi
                if [ -n "$best_data_dir" ] || [ -n "$best_out_dir" ]; then
                    log_warn "检测到 ${rt} 容器 '${best_name}' (${best_status})，但宿主机挂载路径 '${best_data_dir:-$best_out_dir}' (${best_mount_type:-unknown}) 不存在或不可访问，未自动采用默认目录；将继续探测其他环境（也可在菜单中手动配置宿主机目录）。"
                else
                    log_warn "检测到 ${rt} 容器 '${best_name}' (${best_status})，但未找到 /data 或 /data/geoip 宿主机挂载目录，未自动采用默认目录；将继续探测其他环境（请确认容器挂载配置或在菜单中手动指定）。"
                fi
            fi
        fi
    done

    # 原生目录回退检测
    local native_dirs_str="${SETIP_NATIVE_NPM_DIRS:-/opt/npm/data:/etc/nginx/geoip:/etc/nginx:/usr/local/openresty/nginx/conf}"
    local -a native_dirs=()
    local ndir clean_ndir
    IFS=':' read -ra native_dirs <<< "$native_dirs_str"
    for ndir in ${native_dirs[@]+"${native_dirs[@]}"}; do
        [ -z "$ndir" ] && continue
        clean_ndir="$(strip_trailing_slash "$ndir")"
        if [ -d "$clean_ndir" ]; then
            DETECTED_NPM_FOUND="yes"
            DETECTED_NPM_RUNTIME="native"
            DETECTED_NPM_CONTAINER=""
            DETECTED_NPM_STATUS="native"
            DETECTED_NPM_MOUNT_TYPE="local"
            if [[ "$clean_ndir" == */geoip ]]; then
                DETECTED_NPM_DATA_DIR="$(dirname "$clean_ndir")"
                DETECTED_NPM_OUT_DIR="$clean_ndir"
                DETECTED_NPM_INCLUDE_PREFIX="$clean_ndir"
            else
                DETECTED_NPM_DATA_DIR="$clean_ndir"
                DETECTED_NPM_OUT_DIR="${clean_ndir}/geoip"
                DETECTED_NPM_INCLUDE_PREFIX="${clean_ndir}/geoip"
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
            printf '  容器名称 : %s (%s)\n' "$DETECTED_NPM_CONTAINER" "${DETECTED_NPM_STATUS:-unknown}"
        fi
        if [ -n "${DETECTED_NPM_MOUNT_TYPE:-}" ] && [ "$DETECTED_NPM_RUNTIME" != "native" ]; then
            printf '  挂载类型 : %s\n' "$DETECTED_NPM_MOUNT_TYPE"
        fi
        printf '  数据目录 : %s\n' "$DETECTED_NPM_DATA_DIR"
        printf '  规则目录 : %s\n' "$DETECTED_NPM_OUT_DIR"
        printf '  引用前缀 : %s\n' "$DETECTED_NPM_INCLUDE_PREFIX"
    else
        log_warn "未自动检测到可用的 Docker/Podman NPM 容器或原生 Nginx/NPM 目录"
        printf '  如需使用 NPM 规则，可在菜单中手动指定输出目录（默认 /opt/npm/data/geoip）。\n'
    fi
}

_restore_npm_backup() {
    local target_out_dir="$1"
    local backup_dir="$2"
    if ! validate_safe_path "$target_out_dir"; then
        return 1
    fi
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a cur_files=("$target_out_dir"/*.conf)
    local -a bak_files=("$backup_dir"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    if [ "${#cur_files[@]}" -gt 0 ]; then
        rm -f -- "${cur_files[@]}" || true
    fi
    if [ "${#bak_files[@]}" -gt 0 ]; then
        cp -a "${bak_files[@]}" "$target_out_dir/" || return 1
    fi
    return 0
}

deploy_npm_confs() {
    local gen_npm="$1"
    local backup_dir="$2"

    # 先确定 NPM 运行方式与目标目录（NPM_RUNTIME=auto 时仅存局部变量，待校验与部署全部成功后再回写持久化）
    local runtime="$NPM_RUNTIME"
    local container="$NPM_CONTAINER"
    local target_out_dir
    target_out_dir="$(strip_trailing_slash "$NPM_OUT_DIR")"
    local eff_include_prefix
    eff_include_prefix="$(strip_trailing_slash "$NPM_INCLUDE_PREFIX")"
    local auto_detected_dir_changed=0
    local detected_new_out_dir=""
    local detected_new_include_prefix=""

    if [ "$runtime" = "auto" ]; then
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
            runtime="$DETECTED_NPM_RUNTIME"
            if [ -n "$DETECTED_NPM_CONTAINER" ]; then
                container="$DETECTED_NPM_CONTAINER"
            elif [ "$runtime" = "native" ]; then
                container=""
            fi
            if [ "$target_out_dir" = "/opt/npm/data/geoip" ] && [ -n "$DETECTED_NPM_OUT_DIR" ]; then
                local clean_detected_out
                clean_detected_out="$(strip_trailing_slash "$DETECTED_NPM_OUT_DIR")"
                if [ -n "$clean_detected_out" ] && [ "$clean_detected_out" != "$target_out_dir" ]; then
                    target_out_dir="$clean_detected_out"
                    detected_new_out_dir="$target_out_dir"
                    if [ -n "$DETECTED_NPM_INCLUDE_PREFIX" ]; then
                        eff_include_prefix="$(strip_trailing_slash "$DETECTED_NPM_INCLUDE_PREFIX")"
                        detected_new_include_prefix="$eff_include_prefix"
                    fi
                    auto_detected_dir_changed=1
                    log_info "NPM_RUNTIME=auto 自动检测到规则输出目录: ${target_out_dir}"
                fi
            fi
        fi
    fi

    if ! validate_safe_path "$target_out_dir"; then
        log_err "NPM_OUT_DIR 路径无效或不安全: '${target_out_dir}'，已中止部署以防误删文件"
        return 1
    fi

    mkdir -p "$backup_dir" "$target_out_dir" || return 1
    chmod 0755 "$target_out_dir" 2>/dev/null || true

    # 备份当前已有 .conf（调用其他函数前先恢复 nullglob 状态）
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a existing_files=("$target_out_dir"/*.conf)
    local -a new_files=("$gen_npm"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi

    if [ "${#existing_files[@]}" -gt 0 ]; then
        cp -a "${existing_files[@]}" "$backup_dir/" || return 1
    fi

    # 检查并清理陈旧/已删除的 .conf 文件（单次扫描全量引用映射表，循环内 O(1) 查表）
    local -a stale_files=()
    local f base
    for f in ${existing_files[@]+"${existing_files[@]}"}; do
        base="$(basename "$f")"
        if [ ! -f "${gen_npm}/${base}" ]; then
            stale_files+=("$f")
        fi
    done

    if [ "${#stale_files[@]}" -gt 0 ]; then
        local -A ref_map=()
        local -A ref_seen=()
        local ref_tmp=""
        if ! ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX")"; then
            log_err "创建站点引用扫描临时文件失败"
            return 1
        fi
        # 在当前 shell 中执行采集，确保 PROXY_HOST_DIR_FOUND 状态完整回传
        local saved_npm_out_dir="$NPM_OUT_DIR"
        local saved_npm_runtime="$NPM_RUNTIME"
        NPM_OUT_DIR="$target_out_dir"
        NPM_RUNTIME="$runtime"
        collect_proxy_host_ref_map > "$ref_tmp" || true
        NPM_OUT_DIR="$saved_npm_out_dir"
        NPM_RUNTIME="$saved_npm_runtime"

        local ref_base ref_path ref_key
        while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
            [ -z "${ref_base:-}" ] && continue
            [ -z "${ref_path:-}" ] && continue
            ref_key="${ref_base}"$'\t'"${ref_path}"
            if [ -z "${ref_seen[$ref_key]:-}" ]; then
                ref_seen[$ref_key]=1
                if [ -n "${ref_map[$ref_base]:-}" ]; then
                    ref_map[$ref_base]="${ref_map[$ref_base]}, ${ref_path}"
                else
                    ref_map[$ref_base]="$ref_path"
                fi
            fi
        done < "$ref_tmp"
        rm -f -- "$ref_tmp"

        if [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
            local -a kept_stale_names=()
            for f in "${stale_files[@]}"; do
                kept_stale_names+=("$(basename "$f")")
            done
            log_warn "未检测到 NPM/Nginx 站点配置目录，为防误删已保守保留旧规则文件: ${kept_stale_names[*]}（如需自动清理，请确保宿主机挂载完整 /data 目录或显式设置 SETIP_NPM_PROXY_HOST_DIR）"
        else
            local stem refs
            for f in "${stale_files[@]}"; do
                base="$(basename "$f")"
                refs="${ref_map[$base]:-}"
                if [ -n "$refs" ]; then
                    stem="${base%.conf}"
                    if [ "$NPM_ALL_PROVINCES" != "yes" ] && [ -n "$stem" ] && [ "${stem,,}" != "china" ] && [ "${stem,,}" != "cn" ] && [ -n "${PROV_SHORT_TO_CODE[${stem,,}]:-}" ]; then
                        log_warn "保留单省规则文件 ${base}：检测到站点配置仍在引用 (${refs})；注意：关闭 NPM_ALL_PROVINCES 后该文件将停止自动更新！如需保持自动更新，请在菜单 3 -> 7 重新开启全 34 省生成或将其添加为自定义组。"
                    else
                        log_warn "保留旧规则文件 ${base}：检测到 NPM 站点配置仍在引用 (${refs})！请先在 NPM 面板更新引用路径，避免 Nginx 报错。"
                    fi
                else
                    if ! rm -f -- "$f"; then
                        log_err "删除旧 NPM 规则文件失败: ${base}，正在自动回滚 ${target_out_dir} ..."
                        if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
                            log_warn "已回滚到之前的 NPM 规则文件，请检查目录权限"
                        else
                            log_err "自动回滚 NPM 规则文件失败，备份仍保留于 ${backup_dir}"
                        fi
                        return 1
                    fi
                    log_info "已清理未被引用的旧 NPM 文件: ${base}"
                fi
            done
        fi
    fi

    if [ "${#new_files[@]}" -gt 0 ]; then
        if ! cp -a "${new_files[@]}" "$target_out_dir/"; then
            log_err "部署新 NPM 规则文件至 ${target_out_dir} 失败，正在自动回滚..."
            if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
                log_warn "已回滚到之前的 NPM 规则文件，请检查磁盘空间与目录权限"
            else
                log_err "自动回滚 NPM 规则文件失败，备份仍保留于 ${backup_dir}"
            fi
            return 1
        fi
    fi

    local reload_needed=0
    local check_ok=1
    if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
        if [ -n "$container" ] && validate_npm_container "$container" && command -v "$runtime" >/dev/null 2>&1 && "$runtime" inspect -f '{{.State.Running}}' "$container" 2>/dev/null | grep -qx true; then
            reload_needed=1
            if "$runtime" exec "$container" nginx -t; then
                if "$runtime" exec "$container" nginx -s reload; then
                    log_ok "NPM (${runtime}:${container}) 配置校验通过并已重载"
                else
                    log_warn "NPM (${runtime}:${container}) 配置校验通过，但 nginx -s reload 执行失败（请检查容器内 Nginx 进程状态）"
                fi
                # 容器内挂载可达性探针（仅告警不阻断）
                local probe_prefix="${eff_include_prefix:-/data/geoip}"
                local probe_file="${probe_prefix%/}/china.conf"
                if ! "$runtime" exec "$container" test -f "$probe_file" >/dev/null 2>&1; then
                    log_warn "容器 '${container}' 内未找到 ${probe_file}：宿主机规则目录 (${target_out_dir}) 与容器内 NPM_INCLUDE_PREFIX (${probe_prefix}) 可能映射不一致，请核对容器挂载配置！"
                fi
            else
                check_ok=0
            fi
        else
            log_info "未检测到运行中的 ${runtime} 容器 '${container}'，.conf 文件已写入 ${target_out_dir}"
        fi
    elif [ "$runtime" = "native" ]; then
        if command -v nginx >/dev/null 2>&1; then
            reload_needed=1
            if nginx -t; then
                if nginx -s reload 2>/dev/null; then
                    log_ok "原生 Nginx 配置校验通过并已重载"
                else
                    log_warn "原生 Nginx 配置校验通过，但 nginx -s reload 失败（Nginx 服务可能未启动），.conf 文件已写入 ${target_out_dir}"
                fi
            else
                check_ok=0
            fi
        else
            log_info "未检测到 nginx 命令，.conf 文件已写入 ${target_out_dir}"
        fi
    else
        log_info "NPM 规则文件已写入 ${target_out_dir}"
    fi

    if [ "$reload_needed" -eq 1 ] && [ "$check_ok" -eq 0 ]; then
        log_err "Nginx 配置校验失败，正在自动回滚 ${target_out_dir} ..."
        if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
            log_warn "已回滚到之前的 NPM 规则文件，请检查 NPM 配置"
        else
            log_err "自动回滚 NPM 规则文件失败，备份仍保留于 ${backup_dir}"
        fi
        return 1
    fi

    # 仅在路径校验、文件部署与 Nginx 校验全部成功后回写自动检测目录并持久化配置
    if [ "$auto_detected_dir_changed" -eq 1 ]; then
        NPM_OUT_DIR="$detected_new_out_dir"
        if [ -n "$detected_new_include_prefix" ]; then
            NPM_INCLUDE_PREFIX="$detected_new_include_prefix"
        fi
        save_config || true
    fi

    return 0
}

# ==================== NPM 引用清单 ====================
show_npm_cheatsheet() {
    local out_dir inc_prefix
    out_dir="$(strip_trailing_slash "$NPM_OUT_DIR")"
    inc_prefix="$(strip_trailing_slash "$NPM_INCLUDE_PREFIX")"

    # 单次扫描全部 NPM/Nginx 站点配置，获取每个 .conf 被引用的站点数量与配置文件名
    local -A ref_counts=()
    local -A ref_files=()
    local -A ref_seen=()
    local -A known_geoip_confs=()
    known_geoip_confs[china.conf]=1
    known_geoip_confs[cn.conf]=1

    local ref_tmp=""
    if ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX" 2>/dev/null)"; then
        collect_proxy_host_ref_map > "$ref_tmp" || true
        local ref_base ref_path ref_key ref_file_name ref_cur
        while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
            [ -z "${ref_base:-}" ] && continue
            [ -z "${ref_path:-}" ] && continue
            ref_key="${ref_base}"$'\t'"${ref_path}"
            if [ -z "${ref_seen[$ref_key]:-}" ]; then
                ref_seen[$ref_key]=1
                ref_cur="${ref_counts[$ref_base]:-0}"
                ref_counts[$ref_base]=$((ref_cur + 1))
                ref_file_name="$(basename "$ref_path")"
                if [ -n "${ref_files[$ref_base]:-}" ]; then
                    ref_files[$ref_base]="${ref_files[$ref_base]}, ${ref_file_name}"
                else
                    ref_files[$ref_base]="$ref_file_name"
                fi
            fi
        done < "$ref_tmp"
        rm -f -- "$ref_tmp"
    fi

    local has_pending=0
    local fname suffix ref_n

    printf '\n%s==================== NPM 面板引用清单 ====================%s\n' "$C_CYAN" "$C_RESET"
    if [ "$ENABLE_NPM" != "yes" ]; then
        printf '%s[注意] 当前 NPM 规则开关为关闭状态，以下引用清单仅作预览；请先在菜单 3 开启 NPM 并确认生效（或主菜单选 5 同步应用）。%s\n\n' "$C_YELLOW" "$C_RESET"
    fi
    printf '在 NPM 后台 -> Proxy Hosts -> 目标域名 -> Advanced -> Custom Nginx Configuration 中粘贴:\n\n'

    printf '%s[内置全国规则]%s\n' "$C_BOLD" "$C_RESET"
    local builtin_item builtin_name builtin_desc builtin_pad
    for builtin_item in "china|   |仅允许中国大陆（不含港澳台）" "cn|      |允许中国（含港澳台）"; do
        IFS='|' read -r builtin_name builtin_pad builtin_desc <<< "$builtin_item"
        fname="${builtin_name}.conf"
        suffix=""
        if [ ! -f "${out_dir%/}/${fname}" ]; then
            suffix="${suffix} [待生成]"
            has_pending=1
        fi
        ref_n="${ref_counts[$fname]:-0}"
        if [ "$ref_n" -gt 0 ]; then
            suffix="${suffix} (已被 ${ref_n} 个站点引用)"
        fi
        printf '  include %s/%s;%s # %s%s\n' "${inc_prefix%/}" "$fname" "$builtin_pad" "$builtin_desc" "$suffix"
    done
    printf '\n'

    local r codes target has_custom=0
    for r in ${RULES[@]+"${RULES[@]}"}; do
        IFS='|' read -r codes target <<< "$r"
        if ! is_port_target "$target"; then
            if [ "$has_custom" -eq 0 ]; then
                printf '%s[自定义多省合并组]%s\n' "$C_BOLD" "$C_RESET"
                has_custom=1
            fi
            fname="${target}.conf"
            known_geoip_confs[$fname]=1
            suffix=""
            if [ ! -f "${out_dir%/}/${fname}" ]; then
                suffix="${suffix} [待生成]"
                has_pending=1
            fi
            ref_n="${ref_counts[$fname]:-0}"
            if [ "$ref_n" -gt 0 ]; then
                suffix="${suffix} (已被 ${ref_n} 个站点引用)"
            fi
            printf '  include %s/%s;    # %s%s\n' "${inc_prefix%/}" "$fname" "$(format_regions_display "$codes")" "$suffix"
        fi
    done
    if [ "$has_custom" -eq 1 ]; then
        printf '\n'
    fi

    if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        printf '%s[单省规则（已开启全 34 省生成，均使用 2 位拼音简码）]%s\n' "$C_BOLD" "$C_RESET"
        local item name short
        local prov_has_extra=0
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ _ _ short <<< "$item"
            fname="${short}.conf"
            known_geoip_confs[$fname]=1
            if [ ! -f "${out_dir%/}/${fname}" ] || [ "${ref_counts[$fname]:-0}" -gt 0 ]; then
                prov_has_extra=1
            fi
        done

        if [ "$prov_has_extra" -eq 0 ]; then
            local count=0
            for item in "${PROVINCE_LIST[@]}"; do
                IFS='|' read -r _ _ name short <<< "$item"
                printf '  include %s/%s.conf; # %s' "${inc_prefix%/}" "$short" "$name"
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
        else
            for item in "${PROVINCE_LIST[@]}"; do
                IFS='|' read -r _ _ name short <<< "$item"
                fname="${short}.conf"
                suffix=""
                if [ ! -f "${out_dir%/}/${fname}" ]; then
                    suffix="${suffix} [待生成]"
                    has_pending=1
                fi
                ref_n="${ref_counts[$fname]:-0}"
                if [ "$ref_n" -gt 0 ]; then
                    suffix="${suffix} (已被 ${ref_n} 个站点引用)"
                fi
                printf '  include %s/%s;    # %s%s\n' "${inc_prefix%/}" "$fname" "$name" "$suffix"
            done
        fi
        printf '\n'
    else
        printf '%s[提示]%s 全 34 省自动生成当前为关闭状态，可在「菜单 3 -> 7」中开启。\n\n' "$C_YELLOW" "$C_RESET"
    fi

    # 汇总当前被站点引用的 GeoIP .conf（过滤非 GeoIP 的 Nginx 公共 include）
    if [ "${#ref_counts[@]}" -gt 0 ]; then
        local -a matched_ref_keys=()
        local k
        for k in "${!ref_counts[@]}"; do
            if [ -n "${known_geoip_confs[$k]:-}" ] || [ -f "${out_dir%/}/${k}" ]; then
                matched_ref_keys+=("$k")
            fi
        done
        if [ "${#matched_ref_keys[@]}" -gt 0 ]; then
            local -a sorted_ref_keys=()
            mapfile -t sorted_ref_keys < <(printf '%s\n' "${matched_ref_keys[@]}" | LC_ALL=C sort)
            printf '%s[站点引用汇总]%s\n' "$C_BOLD" "$C_RESET"
            for k in "${sorted_ref_keys[@]}"; do
                printf '  %s <- %s (共 %d 个站点)\n' "$k" "${ref_files[$k]:-}" "${ref_counts[$k]:-0}"
            done
            printf '\n'
        fi
    fi

    printf '%s[注意事项]%s\n' "$C_YELLOW" "$C_RESET"
    printf '  1. 宿主机规则目录: %s（容器内映射: %s）\n' "$NPM_OUT_DIR" "$NPM_INCLUDE_PREFIX"
    if [ "$has_pending" -eq 1 ]; then
        printf '  2. 标注 [待生成] 的规则文件尚未写入磁盘，请先在菜单 3 确认生效或在主菜单选 5（或执行 setip apply --npm）后再粘贴至 NPM。\n'
        printf '  3. 若域名套用了 Cloudflare CDN 代理，需先在 Nginx 配置 set_real_ip_from 还原真实客户端 IP，\n'
        printf '     或直接使用 Cloudflare WAF 地区规则，否则 allow/deny 匹配的是 CF 节点 IP。\n'
    else
        printf '  2. 若域名套用了 Cloudflare CDN 代理，需先在 Nginx 配置 set_real_ip_from 还原真实客户端 IP，\n'
        printf '     或直接使用 Cloudflare WAF 地区规则，否则 allow/deny 匹配的是 CF 节点 IP。\n'
    fi
    printf '==========================================================\n'
}
