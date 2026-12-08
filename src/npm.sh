# ==================== NPM 自动检测与部署 ====================
_reset_detected_npm() {
    DETECTED_NPM_FOUND="no"
    DETECTED_NPM_RUNTIME="none"
    DETECTED_NPM_CONTAINER=""
    # shellcheck disable=SC2034
    DETECTED_NPM_DATA_DIR=""
    DETECTED_NPM_OUT_DIR=""
    DETECTED_NPM_INCLUDE_PREFIX="/data/geoip"
    DETECTED_NPM_STATUS=""
    # shellcheck disable=SC2034
    DETECTED_NPM_MOUNT_TYPE=""
}

detect_npm() {
    _reset_detected_npm

    local rt cname cimage cstatus ps_out
    local lower_img lower_name
    local mount_fmt=$'{{range .Mounts}}{{.Destination}}|{{.Source}}|{{.Type}}\n{{end}}'
    local fb_score=0 fb_rt="" fb_name="" fb_status="" fb_data_dir="" fb_out_dir="" fb_include_prefix="/data/geoip" fb_mount_type=""

    for rt in docker podman; do
        if ! command -v "$rt" >/dev/null 2>&1; then
            continue
        fi
        ps_out="$(_run_no_lock_fd "$rt" ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null || true)"
        [ -z "$ps_out" ] && continue

        local best_score=0 best_name="" best_status="" best_data_dir="" best_out_dir="" best_include_prefix="/data/geoip" best_mount_type="" best_has_mount=0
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
            case "$lower_name" in
                *[-_]db|[-_]db[-_]*|*[-_]db[-_]*|*[-_]redis*|*[-_]mysql*|*[-_]mariadb*|*[-_]postgres*)
                    if [[ "$lower_img" != *nginx-proxy-manager* ]] && [[ "$lower_img" != *npmplus* ]]; then
                        continue
                    fi
                    ;;
            esac

            local img_match=0 name_match=0 or_img_match=0 or_name_match=0
            if [[ "$lower_img" == *nginx-proxy-manager* ]] || [[ "$lower_img" == *npmplus* ]]; then
                img_match=1
            elif [[ "$lower_img" == *1panel/openresty* ]] || [[ "$lower_img" == *1panel-openresty* ]]; then
                or_img_match=1
            fi
            if [[ "$lower_name" == "npm" ]] \
                || [[ "$lower_name" == *nginx-proxy-manager* ]] \
                || [[ "$lower_name" == *nginxproxymanager* ]] \
                || [[ "$lower_name" == *npmplus* ]] \
                || [[ "$lower_name" == npm[-_]* ]] \
                || [[ "$lower_name" == *[-_]npm ]] \
                || [[ "$lower_name" == *[-_]npm[-_]* ]]; then
                name_match=1
            elif [[ "$lower_name" == *1panel-openresty* ]] || [[ "$lower_name" == *1panel_openresty* ]]; then
                or_name_match=1
            fi
            if [ "$img_match" -eq 0 ] && [ "$name_match" -eq 0 ] && [ "$or_img_match" -eq 0 ] && [ "$or_name_match" -eq 0 ]; then
                continue
            fi

            local score=0 c_state="stopped"
            [ "$img_match" -eq 1 ] && score=$((score + 200))
            [ "$name_match" -eq 1 ] && score=$((score + 100))
            [ "$or_img_match" -eq 1 ] && score=$((score + 20))
            [ "$or_name_match" -eq 1 ] && score=$((score + 10))
            if [[ "${cstatus,,}" == up* ]]; then
                c_state="running"
                score=$((score + 10))
            fi

            local mounts_out m_line m_dest m_src m_type
            local geoip_src="" geoip_dest="" geoip_type=""
            local data_src="" data_type=""
            local conf_src="" conf_dest="" conf_type=""
            mounts_out="$(_run_no_lock_fd "$rt" inspect --format "$mount_fmt" "$cname" 2>/dev/null || true)"
            while IFS= read -r m_line; do
                [ -z "$m_line" ] && continue
                if [[ "$m_line" == *"|"* ]]; then
                    IFS='|' read -r m_dest m_src m_type <<< "$m_line"
                    m_dest="$(strip_trailing_slash "$m_dest")"
                    m_src="$(strip_trailing_slash "$m_src")"
                    [ -z "$m_src" ] && continue
                    case "$m_dest" in
                        /data/geoip|/etc/nginx/geoip|/usr/local/openresty/nginx/conf/geoip|*/geoip)
                            if [ -z "$geoip_src" ] || [ "$m_dest" = "/data/geoip" ] || [ "$m_dest" = "/usr/local/openresty/nginx/conf/geoip" ]; then
                                geoip_src="$m_src"
                                geoip_dest="$m_dest"
                                geoip_type="${m_type:-bind}"
                            fi
                            ;;
                        /data)
                            data_src="$m_src"
                            data_type="${m_type:-bind}"
                            ;;
                        /usr/local/openresty/nginx/conf|/etc/nginx)
                            if [ -z "$conf_src" ] || [ "$m_dest" = "/usr/local/openresty/nginx/conf" ]; then
                                conf_src="$m_src"
                                conf_dest="$m_dest"
                                conf_type="${m_type:-bind}"
                            fi
                            ;;
                    esac
                elif [ -z "$data_src" ] && [[ "$m_line" == /* ]]; then
                    # 兼容仅返回单个宿主机 /data 路径的精简 inspect 输出
                    data_src="$(strip_trailing_slash "$m_line")"
                    data_type="bind"
                fi
            done <<< "$mounts_out"

            local cand_data="" cand_out="" cand_prefix="/data/geoip" cand_mtype="" cand_has_mount=0
            if [ -n "$geoip_src" ]; then
                cand_out="$geoip_src"
                cand_prefix="${geoip_dest:-/data/geoip}"
                cand_data="${data_src:-${conf_src:-$(dirname "$geoip_src")}}"
                cand_mtype="$geoip_type"
                if [ -d "$geoip_src" ] || [ -d "$(dirname "$geoip_src")" ]; then
                    cand_has_mount=1
                    score=$((score + 540))
                fi
            elif [ -n "$data_src" ]; then
                cand_data="$data_src"
                cand_out="${data_src}/geoip"
                cand_prefix="/data/geoip"
                cand_mtype="$data_type"
                if [ -d "$data_src" ]; then
                    cand_has_mount=1
                    score=$((score + 530))
                fi
            elif [ -n "$conf_src" ]; then
                cand_data="$conf_src"
                cand_out="${conf_src}/geoip"
                cand_prefix="${conf_dest}/geoip"
                cand_mtype="$conf_type"
                if [ -d "$conf_src" ]; then
                    cand_has_mount=1
                    score=$((score + 530))
                fi
            elif [ "$or_img_match" -eq 1 ] || [ "$or_name_match" -eq 1 ]; then
                cand_prefix="/usr/local/openresty/nginx/conf/geoip"
            fi

            if [ "$c_state" = "running" ] && [ "$cand_has_mount" -eq 1 ]; then
                score=$((score + 1000))
            fi

            matched_candidates+=("${cname}(${cimage}, ${c_state})")
            if [ "$score" -gt "$best_score" ]; then
                best_score="$score"
                best_name="$cname"
                best_status="$c_state"
                best_data_dir="$cand_data"
                best_out_dir="$cand_out"
                best_include_prefix="$cand_prefix"
                best_mount_type="$cand_mtype"
                best_has_mount="$cand_has_mount"
            fi
        done <<< "$ps_out"

        if [ -n "$best_name" ]; then
            if [ "${#matched_candidates[@]}" -gt 1 ]; then
                log_warn "检测到多个反代容器 (${matched_candidates[*]})，优先选择: ${best_name}"
            fi
            if [ "$best_has_mount" -eq 1 ]; then
                if [ "$best_status" = "running" ]; then
                    DETECTED_NPM_FOUND="yes"
                    DETECTED_NPM_RUNTIME="$rt"
                    DETECTED_NPM_CONTAINER="$best_name"
                    # shellcheck disable=SC2034
                    DETECTED_NPM_DATA_DIR="$best_data_dir"
                    DETECTED_NPM_OUT_DIR="$best_out_dir"
                    DETECTED_NPM_INCLUDE_PREFIX="${best_include_prefix:-/data/geoip}"
                    DETECTED_NPM_STATUS="$best_status"
                    # shellcheck disable=SC2034
                    DETECTED_NPM_MOUNT_TYPE="$best_mount_type"
                    return 0
                elif [ "$best_score" -gt "$fb_score" ]; then
                    fb_score="$best_score"
                    fb_rt="$rt"
                    fb_name="$best_name"
                    fb_status="$best_status"
                    fb_data_dir="$best_data_dir"
                    fb_out_dir="$best_out_dir"
                    fb_include_prefix="${best_include_prefix:-/data/geoip}"
                    fb_mount_type="$best_mount_type"
                fi
            else
                _reset_detected_npm
                if [ -n "$best_data_dir" ] || [ -n "$best_out_dir" ]; then
                    log_warn "${rt} 容器 '${best_name}' (${best_status}) 挂载路径 '${best_data_dir:-$best_out_dir}' 不可访问，跳过并继续探测"
                else
                    log_warn "${rt} 容器 '${best_name}' (${best_status}) 未挂载 geoip 目录，跳过并继续探测"
                fi
            fi
        fi
    done

    if [ "$fb_score" -gt 0 ]; then
        DETECTED_NPM_FOUND="yes"
        DETECTED_NPM_RUNTIME="$fb_rt"
        DETECTED_NPM_CONTAINER="$fb_name"
        # shellcheck disable=SC2034
        DETECTED_NPM_DATA_DIR="$fb_data_dir"
        DETECTED_NPM_OUT_DIR="$fb_out_dir"
        DETECTED_NPM_INCLUDE_PREFIX="${fb_include_prefix:-/data/geoip}"
        DETECTED_NPM_STATUS="$fb_status"
        # shellcheck disable=SC2034
        DETECTED_NPM_MOUNT_TYPE="$fb_mount_type"
        return 0
    fi

    # 原生目录回退检测
    local native_dirs_str="${SETIP_NATIVE_NPM_DIRS:-/opt/npm/data:/etc/nginx/geoip:/etc/nginx:/opt/1panel/apps/openresty/openresty/conf:/usr/local/openresty/nginx/conf:/www/server/nginx/conf}"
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
            # shellcheck disable=SC2034
            DETECTED_NPM_MOUNT_TYPE="local"
            if [[ "$clean_ndir" == */geoip ]]; then
                # shellcheck disable=SC2034
                DETECTED_NPM_DATA_DIR="$(dirname "$clean_ndir")"
                DETECTED_NPM_OUT_DIR="$clean_ndir"
                DETECTED_NPM_INCLUDE_PREFIX="$clean_ndir"
            else
                # shellcheck disable=SC2034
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
        local container_disp="-"
        if [ -n "$DETECTED_NPM_CONTAINER" ]; then
            container_disp="${DETECTED_NPM_CONTAINER} (${DETECTED_NPM_STATUS:-unknown})"
        fi
        log_ok "环境: ${DETECTED_NPM_RUNTIME}"
        printf '容器: %s\n' "$container_disp"
        printf '规则目录: %s\n' "$DETECTED_NPM_OUT_DIR"
        printf '映射前缀: %s\n' "$DETECTED_NPM_INCLUDE_PREFIX"
    else
        log_warn "未检测到 NPM / Nginx 环境"
    fi
}

# 判断目标 .conf 文件是否为 setip 管理的 GeoIP/Real-IP 规则文件（防误删/误覆盖用户自建站点 .conf）
_is_managed_geoip_conf() {
    local f="${1:-}"
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then
        return 1
    fi
    local first_line=""
    IFS= read -r first_line < "$f" || [ -n "$first_line" ] || true
    first_line="${first_line%$'\r'}"
    first_line="${first_line#$'\xef\xbb\xbf'}"
    if [[ "$first_line" == "# GeoIP:"* ]]; then
        return 0
    fi
    local base=""
    base="$(basename "$f")"
    if [ "$base" = "cloudflare-realip.conf" ]; then
        awk '
            BEGIN { has_realip = 0; bad = 0 }
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^[ \t]+/, "", line)
                if (line == "" || substr(line, 1, 1) == "#") next
                if (line ~ /^(set_real_ip_from|real_ip_header|real_ip_recursive)[ \t]+[^;{}]+[ \t]*;[ \t]*(#.*)?$/) {
                    has_realip = 1
                    next
                }
                bad = 1
                exit 1
            }
            END { exit((!bad && has_realip) ? 0 : 1) }
        ' "$f" 2>/dev/null
        return $?
    fi
    local stem="${base%.conf}"
    if [[ "$base" =~ ^([0-9]{6}|allow|china|cn)\.conf$ ]] \
        || { [[ "${stem,,}" =~ ^[a-z]{2}$ ]] && [ -n "${PROV_SHORT_TO_CODE[${stem,,}]:-}" ]; }; then
        if awk '
            BEGIN { has_acl = 0 }
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^[ \t]+/, "", line)
                if (line == "" || substr(line, 1, 1) == "#") next
                if (line ~ /^(allow|deny)[ \t]+[^;{}]+[ \t]*;[ \t]*(#.*)?$/) {
                    has_acl = 1
                    next
                }
                exit 1
            }
            END { exit(has_acl ? 0 : 1) }
        ' "$f" 2>/dev/null; then
            return 0
        fi
        return 1
    fi
    return 1
}

_cleanup_stale_npm_backups() {
    local setip_dir="${SETIP_DIR%/}"
    [ -n "$setip_dir" ] && [ -d "$setip_dir" ] || return 0
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a stale_baks=("${setip_dir}/npm-rollback-backup."*)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    local d
    for d in ${stale_baks[@]+"${stale_baks[@]}"}; do
        [ -d "$d" ] && rm -rf -- "$d" 2>/dev/null || true
    done
    return 0
}

_persist_failed_npm_backup() {
    local backup_dir="$1"
    local setip_dir="${SETIP_DIR%/}"
    local ts=""
    printf -v ts '%(%Y%m%d%H%M%S)T' -1 2>/dev/null || ts="$(date +%Y%m%d%H%M%S 2>/dev/null || printf '0')"
    local persist_dir=""
    if [ -n "$setip_dir" ] && [ -d "$backup_dir" ] && mkdir -p "$setip_dir" 2>/dev/null; then
        if persist_dir="$(mktemp -d "${setip_dir}/npm-rollback-backup.${ts}.XXXXXX" 2>/dev/null)"; then
            if cp -a "${backup_dir}/." "$persist_dir/" 2>/dev/null; then
                local ng_was_set=0
                shopt -q nullglob && ng_was_set=1
                shopt -s nullglob
                local -a all_baks=("${setip_dir}/npm-rollback-backup."*)
                if [ "$ng_was_set" -eq 0 ]; then
                    shopt -u nullglob
                fi
                local -a other_baks=()
                local d mtime
                for d in ${all_baks[@]+"${all_baks[@]}"}; do
                    if [ -d "$d" ] && [ "$d" != "$persist_dir" ]; then
                        other_baks+=("$d")
                    fi
                done
                if [ "${#other_baks[@]}" -gt 2 ]; then
                    local -a sorted_others=()
                    mapfile -t sorted_others < <(
                        for d in "${other_baks[@]}"; do
                            mtime="$(stat -c '%Y' "$d" 2>/dev/null || stat -f '%m' "$d" 2>/dev/null || printf '0')"
                            printf '%s\t%s\n' "$mtime" "$d"
                        done | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2r
                    )
                    local idx
                    for ((idx = 2; idx < ${#sorted_others[@]}; idx++)); do
                        d="${sorted_others[$idx]#*$'\t'}"
                        [ -n "$d" ] && rm -rf -- "$d" 2>/dev/null || true
                    done
                fi
                printf '%s' "$persist_dir"
                return 0
            fi
            rm -rf -- "$persist_dir" 2>/dev/null || true
        fi
    fi
    printf '%s' ""
    return 1
}

_restore_npm_backup() {
    local target_out_dir="$1"
    local backup_dir="$2"
    if ! validate_npm_out_dir "$target_out_dir"; then
        return 1
    fi
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a all_cur_files=("$target_out_dir"/*.conf)
    local -a bak_files=("$backup_dir"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    local -a managed_cur_files=()
    local cf
    for cf in ${all_cur_files[@]+"${all_cur_files[@]}"}; do
        if _is_managed_geoip_conf "$cf"; then
            managed_cur_files+=("$cf")
        fi
    done
    if [ "${#managed_cur_files[@]}" -gt 0 ]; then
        rm -f -- "${managed_cur_files[@]}" || true
    fi
    if [ "${#bak_files[@]}" -gt 0 ]; then
        cp -a "${bak_files[@]}" "$target_out_dir/" || return 1
    fi
    return 0
}

_rollback_npm_with_persist() {
    local target_out_dir="$1"
    local backup_dir="$2"
    local err_msg="$3"
    local ok_warn_msg="$4"
    log_err "$err_msg"
    if _restore_npm_backup "$target_out_dir" "$backup_dir"; then
        log_warn "$ok_warn_msg"
    else
        local saved_bak=""
        saved_bak="$(_persist_failed_npm_backup "$backup_dir" || true)"
        if [ -n "$saved_bak" ]; then
            log_err "自动回滚 NPM 规则文件失败，备份已转存保留于 ${saved_bak}"
        else
            log_err "自动回滚 NPM 规则文件失败，且备份持久化转存失败"
        fi
    fi
}

_resolve_npm_effective_vars() {
    _EFF_NPM_RUNTIME="${NPM_RUNTIME:-auto}"
    _EFF_NPM_CONTAINER="${NPM_CONTAINER-}"
    _EFF_NPM_OUT_DIR="$(strip_trailing_slash "${NPM_OUT_DIR-}")"
    _EFF_NPM_INCLUDE_PREFIX="$(strip_trailing_slash "${NPM_INCLUDE_PREFIX-}")"
    _EFF_NPM_AUTO_CHANGED=0
    _EFF_NPM_NEW_OUT_DIR=""
    _EFF_NPM_NEW_INCLUDE_PREFIX=""

    if [ "$_EFF_NPM_RUNTIME" = "auto" ]; then
        detect_npm
        if [ "$DETECTED_NPM_FOUND" = "yes" ]; then
            _EFF_NPM_RUNTIME="$DETECTED_NPM_RUNTIME"
            if [ -n "$DETECTED_NPM_CONTAINER" ]; then
                _EFF_NPM_CONTAINER="$DETECTED_NPM_CONTAINER"
            elif [ "$_EFF_NPM_RUNTIME" = "native" ]; then
                _EFF_NPM_CONTAINER=""
            fi
            if [ "$_EFF_NPM_OUT_DIR" = "/opt/npm/data/geoip" ]; then
                if [ -n "$DETECTED_NPM_OUT_DIR" ]; then
                    local clean_detected_out=""
                    clean_detected_out="$(strip_trailing_slash "$DETECTED_NPM_OUT_DIR")"
                    if [ -n "$clean_detected_out" ] && [ "$clean_detected_out" != "$_EFF_NPM_OUT_DIR" ]; then
                        _EFF_NPM_OUT_DIR="$clean_detected_out"
                        _EFF_NPM_NEW_OUT_DIR="$_EFF_NPM_OUT_DIR"
                        _EFF_NPM_AUTO_CHANGED=1
                    fi
                fi
                if [ -n "$DETECTED_NPM_INCLUDE_PREFIX" ]; then
                    local clean_detected_pre=""
                    clean_detected_pre="$(strip_trailing_slash "$DETECTED_NPM_INCLUDE_PREFIX")"
                    if [ -n "$clean_detected_pre" ] && [ "$clean_detected_pre" != "$_EFF_NPM_INCLUDE_PREFIX" ]; then
                        _EFF_NPM_INCLUDE_PREFIX="$clean_detected_pre"
                        _EFF_NPM_NEW_INCLUDE_PREFIX="$_EFF_NPM_INCLUDE_PREFIX"
                        _EFF_NPM_AUTO_CHANGED=1
                    fi
                fi
            fi
        fi
    fi
}

_collect_proxy_host_refs_to_file() {
    local ref_tmp="$1"
    local target_out_dir="$2"
    local runtime="$3"
    local container="$4"
    local eff_include_prefix="$5"
    # 在当前 shell 中执行采集，确保 PROXY_HOST_DIR_FOUND 状态完整回传
    local saved_npm_out_dir="${NPM_OUT_DIR-}"
    local saved_npm_runtime="${NPM_RUNTIME-}"
    local saved_npm_container="${NPM_CONTAINER-}"
    local saved_npm_include_prefix="${NPM_INCLUDE_PREFIX-}"
    NPM_OUT_DIR="$target_out_dir"
    NPM_RUNTIME="$runtime"
    NPM_CONTAINER="$container"
    NPM_INCLUDE_PREFIX="$eff_include_prefix"
    collect_proxy_host_ref_map > "$ref_tmp" || true
    NPM_OUT_DIR="$saved_npm_out_dir"
    NPM_RUNTIME="$saved_npm_runtime"
    NPM_CONTAINER="$saved_npm_container"
    NPM_INCLUDE_PREFIX="$saved_npm_include_prefix"
}

deploy_npm_confs() {
    local gen_npm="$1"
    local backup_dir="$2"

    # 先确定 NPM 运行方式与目标目录（NPM_RUNTIME=auto 时仅存局部变量，待校验与部署全部成功后再回写持久化）
    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local target_out_dir="$_EFF_NPM_OUT_DIR"
    local eff_include_prefix="$_EFF_NPM_INCLUDE_PREFIX"
    local auto_detected_cfg_changed="$_EFF_NPM_AUTO_CHANGED"
    local detected_new_out_dir="$_EFF_NPM_NEW_OUT_DIR"
    local detected_new_include_prefix="$_EFF_NPM_NEW_INCLUDE_PREFIX"
    if [ -n "$detected_new_out_dir" ]; then
        log_info "NPM_RUNTIME=auto 自动检测到规则输出目录: ${target_out_dir}"
    fi

    if ! validate_npm_out_dir "$target_out_dir"; then
        log_err "NPM_OUT_DIR 无效或为受保护目录: '${target_out_dir}'"
        return 1
    fi

    local target_dir_created=0
    if [ ! -d "$target_out_dir" ]; then
        target_dir_created=1
    fi
    mkdir -p "$backup_dir" "$target_out_dir" || return 1
    if [ "$target_dir_created" -eq 1 ]; then
        chmod 0755 "$target_out_dir" 2>/dev/null || true
    fi
    # shellcheck disable=SC2034
    NPM_LAST_DEPLOY_RELOADED=1

    # 收集当前已有文件与待部署文件（调用其他函数前先恢复 nullglob 状态）
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a raw_existing_files=("$target_out_dir"/*.conf)
    local -a new_files=("$gen_npm"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi

    # 预检：拒绝覆盖目标目录中已有的非 setip 管理的同名站点配置文件
    local nf nf_base
    for nf in ${new_files[@]+"${new_files[@]}"}; do
        nf_base="$(basename "$nf")"
        if [ -e "${target_out_dir}/${nf_base}" ] && ! _is_managed_geoip_conf "${target_out_dir}/${nf_base}"; then
            log_err "目标目录存在非受管同名文件: ${target_out_dir}/${nf_base}，已中止"
            return 1
        fi
    done

    # 仅将受 setip 管理的 GeoIP/Real-IP 文件纳入备份与陈旧清理范围，绝不触碰用户自建站点 .conf
    local -a existing_files=()
    local f base
    for f in ${raw_existing_files[@]+"${raw_existing_files[@]}"}; do
        if _is_managed_geoip_conf "$f"; then
            existing_files+=("$f")
        fi
    done

    local -a stale_files=()
    for f in ${existing_files[@]+"${existing_files[@]}"}; do
        base="$(basename "$f")"
        if [ ! -f "${gen_npm}/${base}" ]; then
            stale_files+=("$f")
        fi
    done

    # 零重载短路：无陈旧文件且所有生成文件与目标目录字节一致时直接返回
    if [ "${#stale_files[@]}" -eq 0 ] && [ "${#new_files[@]}" -gt 0 ]; then
        local all_unchanged=1
        for nf in "${new_files[@]}"; do
            nf_base="$(basename "$nf")"
            if [ ! -f "${target_out_dir}/${nf_base}" ] || ! cmp -s -- "$nf" "${target_out_dir}/${nf_base}"; then
                all_unchanged=0
                break
            fi
        done
        if [ "$all_unchanged" -eq 1 ]; then
            if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
                if ! { [ -n "$container" ] && validate_npm_container "$container" "$runtime" && command -v "$runtime" >/dev/null 2>&1 && _run_no_lock_fd "$runtime" inspect -f '{{.State.Running}}' "$container" 2>/dev/null | grep -qx true; }; then
                    # shellcheck disable=SC2034
                    NPM_LAST_DEPLOY_RELOADED=0
                fi
            fi
            if [ "$auto_detected_cfg_changed" -eq 1 ]; then
                [ -n "$detected_new_out_dir" ] && NPM_OUT_DIR="$detected_new_out_dir"
                [ -n "$detected_new_include_prefix" ] && NPM_INCLUDE_PREFIX="$detected_new_include_prefix"
                save_config || true
            fi
            _cleanup_stale_npm_backups
            log_ok "NPM 规则无变更，跳过重载"
            return 0
        fi
    fi

    if [ "${#existing_files[@]}" -gt 0 ]; then
        cp -a "${existing_files[@]}" "$backup_dir/" || return 1
    fi

    # 检查并清理陈旧/已删除的受管 .conf 文件（单次扫描全量引用映射表，循环内 O(1) 查表）
    if [ "${#stale_files[@]}" -gt 0 ]; then
        local -A ref_map=()
        local ref_tmp=""
        if ! ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX")"; then
            log_err "创建站点引用扫描临时文件失败"
            return 1
        fi
        CLEANUP_DIRS+=("$ref_tmp")
        _collect_proxy_host_refs_to_file "$ref_tmp" "$target_out_dir" "$runtime" "$container" "$eff_include_prefix"

        local ref_base ref_path
        while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
            [ -z "${ref_base:-}" ] && continue
            [ -z "${ref_path:-}" ] && continue
            [[ "$ref_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
            if [ -n "${ref_map[$ref_base]:-}" ]; then
                case ", ${ref_map[$ref_base]}, " in
                    *", ${ref_path}, "*) ;;
                    *) ref_map[$ref_base]="${ref_map[$ref_base]}, ${ref_path}" ;;
                esac
            else
                ref_map[$ref_base]="$ref_path"
            fi
        done < "$ref_tmp"
        rm -f -- "$ref_tmp"

        if [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
            local -a kept_stale_names=()
            for f in "${stale_files[@]}"; do
                kept_stale_names+=("$(basename "$f")")
            done
            log_warn "未检测到站点配置目录，保留旧规则文件: ${kept_stale_names[*]}"
        else
            local stem refs
            for f in "${stale_files[@]}"; do
                base="$(basename "$f")"
                [[ "$base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
                refs="${ref_map[$base]:-}"
                if [ -n "$refs" ]; then
                    stem="${base%.conf}"
                    if [ "$NPM_ALL_PROVINCES" != "yes" ] && [[ "${stem,,}" =~ ^[a-z]{2}$ ]] && [ -n "${PROV_SHORT_TO_CODE[${stem,,}]:-}" ]; then
                        log_warn "保留 ${base}（站点引用中: ${refs}，已关闭全 34 省将停止更新）"
                    else
                        log_warn "保留旧规则 ${base}（站点引用中: ${refs}）"
                    fi
                else
                    if ! rm -f -- "$f"; then
                        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
                            "删除旧 NPM 规则文件失败: ${base}，正在自动回滚 ${target_out_dir} ..." \
                            "已回滚到之前的 NPM 规则文件，请检查目录权限"
                        return 1
                    fi
                    log_info "已清理未被引用的旧 NPM 文件: ${base}"
                fi
            done
        fi
    fi

    if [ "${#new_files[@]}" -gt 0 ]; then
        local stage_err=0 tmp_stage=""
        local -a staged_tmps=()
        local -a staged_dests=()
        for nf in "${new_files[@]}"; do
            nf_base="$(basename "$nf")"
            tmp_stage="${target_out_dir}/.${nf_base}.tmp.$$"
            staged_tmps+=("$tmp_stage")
            staged_dests+=("${target_out_dir}/${nf_base}")
            if ! install -m 0644 "$nf" "$tmp_stage"; then
                stage_err=1
                break
            fi
        done
        if [ "$stage_err" -eq 0 ]; then
            local idx
            for ((idx = 0; idx < ${#staged_tmps[@]}; idx++)); do
                if ! mv -f -- "${staged_tmps[$idx]}" "${staged_dests[$idx]}"; then
                    stage_err=1
                    break
                fi
            done
        fi
        if [ "$stage_err" -ne 0 ]; then
            rm -f -- "${staged_tmps[@]}" "${target_out_dir}"/.*.tmp.$$ 2>/dev/null || true
            _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
                "部署新 NPM 规则文件至 ${target_out_dir} 失败，正在自动回滚..." \
                "已回滚到之前的 NPM 规则文件，请检查磁盘空间与目录权限"
            return 1
        fi
    fi

    local reload_needed=0
    local check_ok=1
    if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
        if [ -n "$container" ] && validate_npm_container "$container" "$runtime" && command -v "$runtime" >/dev/null 2>&1 && _run_no_lock_fd "$runtime" inspect -f '{{.State.Running}}' "$container" 2>/dev/null | grep -qx true; then
            reload_needed=1
            if _run_no_lock_fd "$runtime" exec "$container" nginx -t; then
                if _run_no_lock_fd "$runtime" exec "$container" nginx -s reload; then
                    log_ok "NPM (${runtime}:${container}) 配置校验通过并已重载"
                else
                    _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
                        "NPM (${runtime}:${container}) nginx -s reload 失败，正在自动回滚 ${target_out_dir} ..." \
                        "已回滚到之前的 NPM 规则文件，请检查 NPM 容器状态"
                    return 1
                fi
                # 容器内挂载可达性探针（仅告警不阻断）
                local probe_prefix="${eff_include_prefix:-/data/geoip}"
                local probe_file="${probe_prefix%/}/china.conf"
                if ! _run_no_lock_fd "$runtime" exec "$container" test -f "$probe_file" >/dev/null 2>&1; then
                    log_warn "容器 '${container}' 内未找到 ${probe_file}，请核对目录映射 (${target_out_dir} -> ${probe_prefix})"
                fi
            else
                check_ok=0
            fi
        else
            # shellcheck disable=SC2034
            NPM_LAST_DEPLOY_RELOADED=0
            log_warn "未检测到运行中的 ${runtime} 容器 '${container}'，.conf 文件已写入 ${target_out_dir} 但尚未重载（状态保持待应用）"
        fi
    elif [ "$runtime" = "native" ]; then
        local nginx_bin=""
        if command -v nginx >/dev/null 2>&1; then
            nginx_bin="$(command -v nginx)"
        else
            local cand_ngx=""
            for cand_ngx in /www/server/nginx/sbin/nginx /usr/local/openresty/nginx/sbin/nginx; do
                if [ -x "$cand_ngx" ]; then
                    nginx_bin="$cand_ngx"
                    break
                fi
            done
        fi
        if [ -n "$nginx_bin" ]; then
            reload_needed=1
            if _run_no_lock_fd "$nginx_bin" -t; then
                if _run_no_lock_fd "$nginx_bin" -s reload 2>/dev/null; then
                    log_ok "原生 Nginx 配置校验通过并已重载"
                else
                    _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
                        "原生 Nginx nginx -s reload 失败，正在自动回滚 ${target_out_dir} ..." \
                        "已回滚到之前的 NPM 规则文件，请检查 Nginx 进程状态"
                    return 1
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
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "Nginx 配置校验失败，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM 配置"
        return 1
    fi

    # 仅在路径校验、文件部署与 Nginx 校验全部成功后回写自动检测目录并持久化配置
    if [ "$auto_detected_cfg_changed" -eq 1 ]; then
        if [ -n "$detected_new_out_dir" ]; then
            NPM_OUT_DIR="$detected_new_out_dir"
        fi
        if [ -n "$detected_new_include_prefix" ]; then
            NPM_INCLUDE_PREFIX="$detected_new_include_prefix"
        fi
        save_config || true
    fi

    _cleanup_stale_npm_backups
    return 0
}

# 清理目标目录中未被任何 NPM 站点引用的受管 .conf 文件并按需重载 Nginx（供 npm toggle off --apply / uninstall --purge-npm 调用）
cleanup_unreferenced_npm_confs() {
    local work_bak=""
    work_bak="$(mktemp -d "${TMPDIR:-/tmp}/setip-npm-clean.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$work_bak")
    local empty_gen="${work_bak}/empty_gen"
    mkdir -p "$empty_gen" "${work_bak}/bak" || {
        rm -rf -- "$work_bak" 2>/dev/null || true
        return 1
    }
    local rc=0
    deploy_npm_confs "$empty_gen" "${work_bak}/bak" || rc=$?
    rm -rf -- "$work_bak" 2>/dev/null || true
    return "$rc"
}

# ==================== NPM 引用清单 ====================
show_npm_cheatsheet() {
    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local out_dir="$_EFF_NPM_OUT_DIR"
    local inc_prefix="$_EFF_NPM_INCLUDE_PREFIX"

    # 单次扫描全部 NPM/Nginx 站点配置，获取每个 .conf 被引用的站点数量与配置文件名
    local -A ref_counts=()
    local -A ref_files=()
    local -A ref_paths_raw=()
    local -A known_geoip_confs=()
    known_geoip_confs[china.conf]=1
    known_geoip_confs[cn.conf]=1
    known_geoip_confs[allow.conf]=1
    known_geoip_confs[cloudflare-realip.conf]=1
    local p_item p_short
    for p_item in "${PROVINCE_LIST[@]}"; do
        IFS='|' read -r _ _ _ p_short <<< "$p_item"
        known_geoip_confs["${p_short}.conf"]=1
    done

    local ref_tmp=""
    if ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-refs.XXXXXX" 2>/dev/null)"; then
        CLEANUP_DIRS+=("$ref_tmp")
        _collect_proxy_host_refs_to_file "$ref_tmp" "$out_dir" "$runtime" "$container" "$inc_prefix"
        local ref_base ref_path ref_file_name ref_cur
        while IFS=$'\t' read -r ref_base ref_path || [ -n "${ref_base:-}" ]; do
            [ -z "${ref_base:-}" ] && continue
            [ -z "${ref_path:-}" ] && continue
            [[ "$ref_base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
            case $'\n'"${ref_paths_raw[$ref_base]:-}"$'\n' in
                *$'\n'"${ref_path}"$'\n'*) continue ;;
            esac
            if [ -n "${ref_paths_raw[$ref_base]:-}" ]; then
                ref_paths_raw[$ref_base]="${ref_paths_raw[$ref_base]}"$'\n'"${ref_path}"
            else
                ref_paths_raw[$ref_base]="$ref_path"
            fi
            ref_cur="${ref_counts[$ref_base]:-0}"
            ref_counts[$ref_base]=$((ref_cur + 1))
            ref_file_name="$(basename "$ref_path")"
            if [ -n "${ref_files[$ref_base]:-}" ]; then
                ref_files[$ref_base]="${ref_files[$ref_base]}, ${ref_file_name}"
            else
                ref_files[$ref_base]="$ref_file_name"
            fi
        done < "$ref_tmp"
        rm -f -- "$ref_tmp"
    fi

    local has_pending=0
    local fname suffix ref_n

    printf '\n%s--- NPM 引用清单 ---%s\n' "$C_CYAN" "$C_RESET"
    if [ "$ENABLE_NPM" != "yes" ]; then
        printf '%sNPM: 已关闭（预览）%s\n' "$C_YELLOW" "$C_RESET"
    elif module_is_dirty npm; then
        printf '%s状态: 待应用%s\n' "$C_YELLOW" "$C_RESET"
    fi

    printf '%s[内置规则]%s\n' "$C_BOLD" "$C_RESET"
    local builtin_item builtin_name builtin_desc builtin_pad
    for builtin_item in "china|   |中国大陆" "cn|      |中国含港澳台"; do
        IFS='|' read -r builtin_name builtin_pad builtin_desc <<< "$builtin_item"
        fname="${builtin_name}.conf"
        suffix=""
        if [ ! -f "${out_dir%/}/${fname}" ]; then
            suffix="${suffix} [待生成]"
            has_pending=1
        fi
        ref_n="${ref_counts[$fname]:-0}"
        if [ "$ref_n" -gt 0 ]; then
            suffix="${suffix} (${ref_n} 个站点)"
        fi
        printf '  include %s/%s;%s # %s%s\n' "${inc_prefix%/}" "$fname" "$builtin_pad" "$builtin_desc" "$suffix"
    done
    if [ "${NPM_CF_REALIP:-no}" = "yes" ]; then
        fname="cloudflare-realip.conf"
        suffix=""
        if [ ! -f "${out_dir%/}/${fname}" ]; then
            suffix="${suffix} [待生成]"
            has_pending=1
        fi
        ref_n="${ref_counts[$fname]:-0}"
        if [ "$ref_n" -gt 0 ]; then
            suffix="${suffix} (${ref_n} 个站点)"
        fi
        printf '  include %s/%s; # Cloudflare Real-IP%s\n' "${inc_prefix%/}" "$fname" "$suffix"
        printf '  %s[!] 开启 CF 还原需限制源站 443 仅允许 CF 回源%s\n' "$C_YELLOW" "$C_RESET"
    fi
    printf '\n'

    local r codes target r_state has_custom=0 max_custom_len=10
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target r_state || continue
        if ! is_port_target "$target"; then
            fname="${target}.conf"
            if [ "${#fname}" -gt "$max_custom_len" ]; then
                max_custom_len="${#fname}"
            fi
        fi
    done

    local custom_pad_len custom_pad
    for r in ${RULES[@]+"${RULES[@]}"}; do
        [ -z "${r//[[:space:]]/}" ] && continue
        _parse_fw_rule "$r" codes target r_state || continue
        if ! is_port_target "$target"; then
            if [ "$has_custom" -eq 0 ]; then
                printf '%s[自定义组]%s\n' "$C_BOLD" "$C_RESET"
                has_custom=1
            fi
            fname="${target}.conf"
            if [[ "$fname" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                known_geoip_confs[$fname]=1
            fi
            suffix=""
            if [ "$r_state" = "off" ]; then
                suffix=" [停用]"
            elif [ ! -f "${out_dir%/}/${fname}" ]; then
                suffix=" [待生成]"
                has_pending=1
            fi
            ref_n=0
            if [[ "$fname" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                ref_n="${ref_counts[$fname]:-0}"
            fi
            if [ "$ref_n" -gt 0 ]; then
                suffix="${suffix} (${ref_n} 个站点)"
            fi
            custom_pad_len=$((max_custom_len - ${#fname} + 3))
            printf -v custom_pad '%*s' "$custom_pad_len" ''
            printf '  include %s/%s;%s # %s%s\n' "${inc_prefix%/}" "$fname" "$custom_pad" "$(format_regions_display "$codes")" "$suffix"
        fi
    done
    if [ "$has_custom" -eq 1 ]; then
        printf '\n'
    fi

    if [ "$NPM_ALL_PROVINCES" = "yes" ]; then
        printf '%s[单省规则]%s\n' "$C_BOLD" "$C_RESET"
        local item name short
        local prov_has_extra=0
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ _ _ short <<< "$item"
            fname="${short}.conf"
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
                    if [ "$short" = "nm" ] || [ "$short" = "hl" ]; then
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
                    suffix="${suffix} (${ref_n} 个站点)"
                fi
                printf '  include %s/%s;    # %s%s\n' "${inc_prefix%/}" "$fname" "$name" "$suffix"
            done
        fi
        printf '\n'
    else
        printf '单省规则: 已关闭\n\n'
    fi

    # 汇总当前被站点引用的 GeoIP .conf（过滤非 GeoIP 的 Nginx 公共 include）
    if [ "${#ref_counts[@]}" -gt 0 ]; then
        local -a matched_ref_keys=()
        local k
        for k in "${!ref_counts[@]}"; do
            if [ -n "${known_geoip_confs[$k]:-}" ] || [[ "$k" =~ ^[0-9]{6}\.conf$ ]] || _is_managed_geoip_conf "${out_dir%/}/${k}"; then
                matched_ref_keys+=("$k")
            fi
        done
        if [ "${#matched_ref_keys[@]}" -gt 0 ]; then
            local -a sorted_ref_keys=()
            mapfile -t sorted_ref_keys < <(printf '%s\n' "${matched_ref_keys[@]}" | LC_ALL=C sort)
            printf '%s[站点引用]%s\n' "$C_BOLD" "$C_RESET"
            for k in "${sorted_ref_keys[@]}"; do
                printf '  %s <- %s (%d 个站点)\n' "$k" "${ref_files[$k]:-}" "${ref_counts[$k]:-0}"
            done
            printf '\n'
        fi
    fi

    printf '规则目录: %s（映射: %s）\n' "$out_dir" "$inc_prefix"
    if [ "$has_pending" -eq 1 ]; then
        printf '%s待生成规则需应用后写入磁盘%s\n' "$C_YELLOW" "$C_RESET"
    fi
}
