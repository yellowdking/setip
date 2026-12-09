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
    # 先复制备份、再删除多余文件。旧实现“先删后拷”，一旦拷贝失败或进程被中断，
    # 站点配置里的 include 会整体悬空，下一次 Nginx 重启直接起不来
    local -A _rb_keep=()
    local _rb_src="" _rb_base="" _rb_tmp="" _rb_name=""
    for _rb_src in ${bak_files[@]+"${bak_files[@]}"}; do
        _rb_keep["$(basename "$_rb_src")"]=1
    done
    for _rb_src in ${bak_files[@]+"${bak_files[@]}"}; do
        _rb_base="$(basename "$_rb_src")"
        if [ -L "${target_out_dir}/${_rb_base}" ] || [ -d "${target_out_dir}/${_rb_base}" ]; then
            log_err "安全校验失败：NPM 回滚目标为符号链接或目录: ${target_out_dir}/${_rb_base}"
            return 1
        fi
        _rb_tmp="$(mktemp "${target_out_dir}/.${_rb_base}.restore.XXXXXX")" || return 1
        if ! cp -P -p -- "$_rb_src" "$_rb_tmp" || ! mv -Tf -- "$_rb_tmp" "${target_out_dir}/${_rb_base}"; then
            rm -f -- "$_rb_tmp" 2>/dev/null || true
            return 1
        fi
    done
    for cf in ${managed_cur_files[@]+"${managed_cur_files[@]}"}; do
        _rb_name="$(basename "$cf")"
        if [ -z "${_rb_keep[$_rb_name]:-}" ]; then
            rm -f -- "$cf" || true
        fi
    done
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

declare -ga NPM_LAST_REMOVED_CONFS=()
declare -ga NPM_LAST_RETAINED_CONFS=()
declare -ga NPM_LAST_CLEANED_HOST_FILES=()
NPM_LAST_CLEANED_INCLUDES_COUNT=0
NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
NPM_LAST_DEPLOY_RELOADED=0

# shellcheck disable=SC2120
_find_native_nginx_bin() {
    local hint_dir="${1:-${NPM_OUT_DIR:-}}"
    # 按输出目录归属优先匹配对应面板的 nginx/openresty 二进制，避免多实例并存时重载错实例
    if [[ "$hint_dir" == /www/server/* ]] && [ -x "/www/server/nginx/sbin/nginx" ]; then
        printf '%s' "/www/server/nginx/sbin/nginx"
        return 0
    fi
    if [[ "$hint_dir" == /opt/1panel/* ]] && [ -x "/usr/local/openresty/nginx/sbin/nginx" ]; then
        printf '%s' "/usr/local/openresty/nginx/sbin/nginx"
        return 0
    fi
    if command -v nginx >/dev/null 2>&1; then
        command -v nginx
        return 0
    fi
    local cand_ngx=""
    for cand_ngx in /www/server/nginx/sbin/nginx /usr/local/openresty/nginx/sbin/nginx; do
        if [ -x "$cand_ngx" ]; then
            printf '%s' "$cand_ngx"
            return 0
        fi
    done
    return 1
}

_is_native_nginx_process_running() {
    if [ "${SETIP_NO_ROOT_CHECK:-0}" = "1" ] && [ -n "${SETIP_MOCK_NATIVE_NGINX_RUNNING:-}" ]; then
        [ "$SETIP_MOCK_NATIVE_NGINX_RUNNING" = "1" ]
        return $?
    fi
    if command -v pgrep >/dev/null 2>&1; then
        if pgrep -x 'nginx|openresty' >/dev/null 2>&1 || pgrep -x nginx >/dev/null 2>&1 || pgrep -x openresty >/dev/null 2>&1; then
            return 0
        fi
    fi
    local pf="" pid="" comm_f="" comm_v=""
    for pf in /run/nginx.pid /var/run/nginx.pid /www/server/nginx/logs/nginx.pid /usr/local/openresty/nginx/logs/nginx.pid /opt/1panel/apps/openresty/openresty/logs/nginx.pid; do
        if [ -r "$pf" ] && [ ! -L "$pf" ]; then
            IFS= read -r pid < "$pf" 2>/dev/null || true
            pid="${pid//[[:space:]]/}"
            if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
                return 0
            fi
        fi
    done
    local ng_was=0
    shopt -q nullglob && ng_was=1
    shopt -s nullglob
    for comm_f in /proc/[0-9]*/comm; do
        if [ -r "$comm_f" ]; then
            IFS= read -r comm_v < "$comm_f" 2>/dev/null || true
            comm_v="${comm_v%$'\r'}"
            if [ "$comm_v" = "nginx" ] || [ "$comm_v" = "openresty" ]; then
                [ "$ng_was" -eq 0 ] && shopt -u nullglob
                return 0
            fi
        fi
    done
    [ "$ng_was" -eq 0 ] && shopt -u nullglob
    return 1
}

_has_live_npm_or_nginx_runtime_for() {
    local rt="${1:-}"
    local ct="${2:-}"
    if [ "$rt" = "docker" ] || [ "$rt" = "podman" ]; then
        [ -n "$ct" ] \
            && validate_npm_container "$ct" "$rt" \
            && command -v "$rt" >/dev/null 2>&1 \
            && _run_no_lock_fd "$rt" inspect -f '{{.State.Running}}' "$ct" 2>/dev/null | grep -qx true
        return $?
    elif [ "$rt" = "native" ]; then
        _find_native_nginx_bin >/dev/null 2>&1 && _is_native_nginx_process_running
        return $?
    fi
    return 1
}

_has_live_npm_or_nginx_runtime() {
    _resolve_npm_effective_vars
    _has_live_npm_or_nginx_runtime_for "$_EFF_NPM_RUNTIME" "$_EFF_NPM_CONTAINER"
}

_reload_effective_npm_nginx() {
    local rt="$1"
    local ct="$2"
    local out_dir="$3"
    local inc_prefix="$4"
    local check_probe="${5:-0}"

    if [ "$rt" = "docker" ] || [ "$rt" = "podman" ]; then
        if [ -n "$ct" ] && validate_npm_container "$ct" "$rt" && command -v "$rt" >/dev/null 2>&1 && _run_no_lock_fd "$rt" inspect -f '{{.State.Running}}' "$ct" 2>/dev/null | grep -qx true; then
            if ! _run_no_lock_fd "$rt" exec "$ct" nginx -t; then
                return 2
            fi
            if ! _run_no_lock_fd "$rt" exec "$ct" nginx -s reload; then
                return 3
            fi
            log_ok "NPM (${rt}:${ct}) 配置校验通过并已重载"
            if [ "$check_probe" -eq 1 ]; then
                local probe_prefix="${inc_prefix:-/data/geoip}"
                local probe_file="${probe_prefix%/}/china.conf"
                if [ -f "${out_dir%/}/china.conf" ] && ! _run_no_lock_fd "$rt" exec "$ct" test -f "$probe_file" >/dev/null 2>&1; then
                    log_err "容器 '${ct}' 内未找到 ${probe_file}，目录映射不一致 (${out_dir} -> ${probe_prefix})，规则实际未生效"
                    return 5
                fi
            fi
            return 0
        fi
        log_err "未检测到运行中的 ${rt} 容器 '${ct}'，NPM 规则尚未重载生效"
        return 4
    elif [ "$rt" = "native" ]; then
        local nginx_bin=""
        if ! nginx_bin="$(_find_native_nginx_bin)"; then
            log_err "未检测到本机 nginx 可执行程序，NPM 规则无法生效"
            return 4
        fi
        if ! _is_native_nginx_process_running; then
            log_err "未检测到运行中的本机 Nginx 进程，NPM 规则尚未重载生效"
            return 4
        fi
        if ! _run_no_lock_fd "$nginx_bin" -t; then
            return 2
        fi
        if ! _run_no_lock_fd "$nginx_bin" -s reload 2>/dev/null; then
            return 3
        fi
        log_ok "原生 Nginx 配置校验通过并已重载"
        return 0
    fi
    log_err "未检测到运行中的 NPM 容器或本机 Nginx 环境，NPM 规则无法生效"
    return 4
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

    # shellcheck disable=SC2034
    NPM_LAST_DEPLOY_RELOADED=0
    NPM_LAST_REMOVED_CONFS=()
    NPM_LAST_RETAINED_CONFS=()

    # 改盘前先确认存在运行中的 NPM 容器或本机 Nginx 进程，防止无运行时先改写磁盘却报告失败
    if ! _has_live_npm_or_nginx_runtime_for "$runtime" "$container"; then
        if [ "$runtime" = "docker" ] || [ "$runtime" = "podman" ]; then
            log_err "未检测到运行中的 ${runtime} 容器 '${container}'，已中止部署以保持磁盘状态一致"
        elif [ "$runtime" = "native" ]; then
            log_err "未检测到运行中的本机 Nginx 进程或可执行文件，已中止部署以保持磁盘状态一致"
        else
            log_err "未检测到运行中的 NPM 容器或本机 Nginx 环境，已中止部署"
        fi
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

    # 收集当前已有文件与待部署文件（调用其他函数前先恢复 nullglob 状态）
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local -a raw_existing_files=("$target_out_dir"/*.conf)
    local -a new_files=("$gen_npm"/*.conf)
    if [ "$ng_was_set" -eq 0 ]; then
        shopt -u nullglob
    fi
    if [ "${#new_files[@]}" -eq 0 ] && [ "${_ALLOW_EMPTY_NPM_GEN:-0}" != "1" ]; then
        log_err "待部署的 NPM 规则目录为空 (${gen_npm})，拒绝清空现有规则"
        return 1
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
                if ! _run_no_lock_fd "$runtime" exec "$container" nginx -t >/dev/null 2>&1; then
                    log_err "NPM (${runtime}:${container}) 当前 Nginx 配置校验未通过"
                    return 1
                fi
            elif [ "$runtime" = "native" ]; then
                local _unchg_ngx=""
                if ! _unchg_ngx="$(_find_native_nginx_bin)" || ! _is_native_nginx_process_running || ! _run_no_lock_fd "$_unchg_ngx" -t >/dev/null 2>&1; then
                    log_err "本机 Nginx 未运行或当前配置校验未通过"
                    return 1
                fi
            else
                log_err "未检测到运行中的 NPM 容器或本机 Nginx 环境，NPM 规则无法生效"
                return 1
            fi
            # shellcheck disable=SC2034
            NPM_LAST_DEPLOY_RELOADED=1
            if [ "$auto_detected_cfg_changed" -eq 1 ]; then
                [ -n "$detected_new_out_dir" ] && NPM_OUT_DIR="$detected_new_out_dir"
                [ -n "$detected_new_include_prefix" ] && NPM_INCLUDE_PREFIX="$detected_new_include_prefix"
                save_config || true
            fi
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
            local _kb=""
            for f in "${stale_files[@]}"; do
                _kb="$(basename "$f")"
                kept_stale_names+=("$_kb")
                NPM_LAST_RETAINED_CONFS+=("$_kb")
            done
            log_warn "未检测到站点配置目录，保留旧规则文件: ${kept_stale_names[*]}"
        else
            local stem refs
            for f in "${stale_files[@]}"; do
                base="$(basename "$f")"
                [[ "$base" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
                refs="${ref_map[$base]:-}"
                if [ -n "$refs" ]; then
                    NPM_LAST_RETAINED_CONFS+=("$base")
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
                    NPM_LAST_REMOVED_CONFS+=("$base")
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
            if [ -L "${target_out_dir}/${nf_base}" ] || [ -d "${target_out_dir}/${nf_base}" ]; then
                log_err "安全校验失败：NPM 部署目标为符号链接或目录: ${target_out_dir}/${nf_base}"
                stage_err=1
                break
            fi
            tmp_stage="$(mktemp "${target_out_dir}/.${nf_base}.tmp.XXXXXX")" || { stage_err=1; break; }
            staged_tmps+=("$tmp_stage")
            staged_dests+=("${target_out_dir}/${nf_base}")
            if ! cp -f -- "$nf" "$tmp_stage" || ! chmod 0644 "$tmp_stage"; then
                stage_err=1
                break
            fi
        done
        if [ "$stage_err" -eq 0 ]; then
            local idx
            for ((idx = 0; idx < ${#staged_tmps[@]}; idx++)); do
                if ! mv -Tf -- "${staged_tmps[$idx]}" "${staged_dests[$idx]}"; then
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

    local reload_rc=0
    _reload_effective_npm_nginx "$runtime" "$container" "$target_out_dir" "$eff_include_prefix" 1 || reload_rc=$?
    if [ "$reload_rc" -eq 0 ]; then
        # shellcheck disable=SC2034
        NPM_LAST_DEPLOY_RELOADED=1
    elif [ "$reload_rc" -eq 2 ]; then
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "Nginx 配置校验失败，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM 配置"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        return 1
    elif [ "$reload_rc" -eq 3 ]; then
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "Nginx 重载失败，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM/Nginx 进程状态"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        return 1
    elif [ "$reload_rc" -eq 5 ]; then
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "容器内未找到规则文件（目录映射与 NPM_INCLUDE_PREFIX 不一致），正在回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请核对 NPM_OUT_DIR / NPM_INCLUDE_PREFIX 与容器挂载"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        return 1
    else
        _rollback_npm_with_persist "$target_out_dir" "$backup_dir" \
            "NPM/Nginx 运行环境异常或重载中断 (rc=${reload_rc})，正在自动回滚 ${target_out_dir} ..." \
            "已回滚到之前的 NPM 规则文件，请检查 NPM/Nginx 运行状态"
        [ "$target_dir_created" -eq 1 ] && rmdir "$target_out_dir" 2>/dev/null || true
        NPM_LAST_REMOVED_CONFS=()
        NPM_LAST_RETAINED_CONFS=()
        # shellcheck disable=SC2034
        NPM_LAST_DEPLOY_RELOADED=0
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
    _ALLOW_EMPTY_NPM_GEN=1 deploy_npm_confs "$empty_gen" "${work_bak}/bak" || rc=$?
    rm -rf -- "$work_bak" 2>/dev/null || true
    return "$rc"
}

# 按指定文件名清理未被引用的受管 NPM .conf（供 ENABLE_NPM=no 时单组 off/del/cf-realip off --apply 使用）
remove_specific_npm_confs() {
    NPM_LAST_DEPLOY_RELOADED=0
    NPM_LAST_REMOVED_CONFS=()
    NPM_LAST_RETAINED_CONFS=()

    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local target_out_dir="$_EFF_NPM_OUT_DIR"
    local eff_include_prefix="$_EFF_NPM_INCLUDE_PREFIX"

    if ! validate_npm_out_dir "$target_out_dir"; then
        log_err "NPM_OUT_DIR 无效或为受保护目录: '${target_out_dir}'"
        return 1
    fi
    if ! _has_live_npm_or_nginx_runtime_for "$runtime" "$container"; then
        log_err "未检测到运行中的 NPM 容器或本机 Nginx 进程"
        return 1
    fi
    if [ ! -d "$target_out_dir" ]; then
        NPM_LAST_DEPLOY_RELOADED=1
        return 0
    fi

    local -A ref_map=()
    local ref_tmp=""
    ref_tmp="$(mktemp "${TMPDIR:-/tmp}/setip-npm-srefs.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$ref_tmp")
    _collect_proxy_host_refs_to_file "$ref_tmp" "$target_out_dir" "$runtime" "$container" "$eff_include_prefix"
    local rb="" rp=""
    while IFS=$'\t' read -r rb rp || [ -n "${rb:-}" ]; do
        [[ "${rb:-}" =~ ^[A-Za-z0-9_.-]+\.conf$ ]] || continue
        [ -n "${rp:-}" ] || continue
        ref_map[$rb]="${ref_map[$rb]:+${ref_map[$rb]}, }${rp}"
    done < "$ref_tmp"
    rm -f -- "$ref_tmp"

    local bak_dir=""
    bak_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-npm-sbak.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$bak_dir")

    local fname="" fpath=""
    for fname in "$@"; do
        [[ "$fname" == *.conf ]] || fname="${fname}.conf"
        fpath="${target_out_dir}/${fname}"
        [ -f "$fpath" ] || continue
        _is_managed_geoip_conf "$fpath" || continue
        if { [ "${PROXY_HOST_DIR_FOUND:-1}" -eq 0 ] && [ -z "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; } || [ -n "${ref_map[$fname]:-}" ]; then
            NPM_LAST_RETAINED_CONFS+=("$fname")
            if [ -n "${ref_map[$fname]:-}" ]; then
                log_warn "保留旧规则 ${fname}（站点引用中: ${ref_map[$fname]}）"
            else
                log_warn "未检测到站点配置目录，保留旧规则文件: ${fname}"
            fi
        else
            cp -a "$fpath" "${bak_dir}/${fname}" || { rm -rf -- "$bak_dir"; return 1; }
            if ! rm -f -- "$fpath"; then
                cp -a "${bak_dir}/${fname}" "$fpath" 2>/dev/null || true
                rm -rf -- "$bak_dir"
                return 1
            fi
            NPM_LAST_REMOVED_CONFS+=("$fname")
        fi
    done

    local reload_rc=0
    _reload_effective_npm_nginx "$runtime" "$container" "$target_out_dir" "$eff_include_prefix" 0 || reload_rc=$?
    if [ "$reload_rc" -ne 0 ]; then
        if [ "${#NPM_LAST_REMOVED_CONFS[@]}" -gt 0 ]; then
            cp -a "${bak_dir}"/*.conf "$target_out_dir/" 2>/dev/null || true
            NPM_LAST_REMOVED_CONFS=()
        fi
        rm -rf -- "$bak_dir"
        return 1
    fi
    NPM_LAST_DEPLOY_RELOADED=1
    rm -rf -- "$bak_dir"
    return 0
}

_rollback_npm_include_manifest() {
    local bak_dir="${1:-}"
    [ -n "$bak_dir" ] && [ -f "${bak_dir}/manifest.json" ] || return 0
    SETIP_INC_BAK_DIR="$bak_dir" python3 - <<'PY'
import json
import os
import shutil
import sqlite3
import sys
import tempfile
from pathlib import Path

mf = Path(os.environ["SETIP_INC_BAK_DIR"]) / "manifest.json"
if not mf.is_file():
    sys.exit(0)

entries = json.loads(mf.read_text(encoding="utf-8"))
errs = []

def _merge_restore_text(cur_val: str, old_val: str, new_val: str, removed_Snippets) -> str:
    if cur_val == new_val:
        return old_val
    # 并发修改保护：绝不覆盖用户并发编辑的内容，仅将缺失的原 include 语句重新补回
    cur_s = cur_val if isinstance(cur_val, str) else ""
    missing = []
    for snip in (removed_Snippets or []):
        s = snip.strip()
        if s and s not in cur_s:
            missing.append(s)
    if not missing:
        return cur_s
    prefix = "\n".join(missing) + "\n"
    return prefix + cur_s

for item in reversed(entries):
    if isinstance(item, list) and len(item) == 2:
        item = {"kind": "file", "bak": item[0], "dst": item[1]}
    kind = item.get("kind", "file")
    src_s = item.get("bak", "")
    dst_s = item.get("dst", "")
    if kind == "sqlite":
        # 严格行级增量回滚：绝不整库覆盖，彻底杜绝并发新建/修改的站点数据丢失
        rows = item.get("rows") or []
        dst_p = Path(dst_s)
        if not rows or not dst_p.is_file() or dst_p.is_symlink():
            continue
        conn = None
        in_tx = False
        try:
            conn = sqlite3.connect(dst_s, timeout=15.0, isolation_level=None)
            conn.execute("BEGIN IMMEDIATE")
            in_tx = True
            for r in reversed(rows):
                tbl = r.get("table", "")
                if tbl not in ("proxy_host", "redirection_host", "dead_host", "stream"):
                    continue
                row_id = r["id"]
                has_loc = bool(r.get("loc_changed"))
                if has_loc:
                    cur_row = conn.execute(
                        f"SELECT advanced_config, locations FROM {tbl} WHERE id = ?",
                        (row_id,),
                    ).fetchone()
                else:
                    cur_row = conn.execute(
                        f"SELECT advanced_config FROM {tbl} WHERE id = ?",
                        (row_id,),
                    ).fetchone()
                if cur_row is None:
                    # 该主机已被用户并发删除，尊重删除操作，绝不复活
                    continue
                cur_adv = cur_row[0] if isinstance(cur_row[0], str) else ""
                if r.get("adv_changed", True):
                    restored_adv = _merge_restore_text(
                        cur_adv,
                        r.get("old", ""),
                        r.get("new", ""),
                        r.get("removed_snippets", []),
                    )
                else:
                    restored_adv = cur_adv

                if has_loc:
                    cur_loc_raw = cur_row[1] if len(cur_row) > 1 and isinstance(cur_row[1], str) else ""
                    if cur_loc_raw == r.get("new_loc", ""):
                        restored_loc = r.get("old_loc", cur_loc_raw)
                    else:
                        restored_loc = cur_loc_raw
                        try:
                            loc_arr = json.loads(cur_loc_raw)
                            loc_map = r.get("loc_removed") or {}
                            if isinstance(loc_arr, list):
                                loc_mod = False
                                for k_idx, snips in loc_map.items():
                                    ii = int(k_idx)
                                    if 0 <= ii < len(loc_arr) and isinstance(loc_arr[ii], dict):
                                        ca = loc_arr[ii].get("advanced_config")
                                        if isinstance(ca, str):
                                            na = _merge_restore_text(ca, "", "", snips)
                                            if na != ca:
                                                loc_arr[ii]["advanced_config"] = na
                                                loc_mod = True
                                if loc_mod:
                                    restored_loc = json.dumps(loc_arr, ensure_ascii=False)
                        except Exception:
                            pass
                    conn.execute(
                        f"UPDATE {tbl} SET advanced_config = ?, locations = ? WHERE id = ?",
                        (restored_adv, restored_loc, row_id),
                    )
                else:
                    conn.execute(
                        f"UPDATE {tbl} SET advanced_config = ? WHERE id = ?",
                        (restored_adv, row_id),
                    )
            conn.execute("COMMIT")
            in_tx = False
        except Exception as exc:
            if in_tx and conn is not None:
                try:
                    conn.execute("ROLLBACK")
                except Exception:
                    pass
            errs.append(f"sqlite row rollback {dst_s}: {exc}")
        finally:
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass
    else:
        import hashlib
        src_p = Path(src_s)
        dst_p = Path(dst_s)
        expected_new_sha = item.get("new_sha256", "")
        removed_snippets = item.get("removed_snippets") or []
        orig_uid = item.get("uid", -1)
        orig_gid = item.get("gid", -1)
        orig_mode = item.get("mode", -1)
        tmp_name = ""
        try:
            cur_st = dst_p.stat() if dst_p.is_file() else None
            use_uid = orig_uid if isinstance(orig_uid, int) and orig_uid >= 0 else (cur_st.st_uid if cur_st else -1)
            use_gid = orig_gid if isinstance(orig_gid, int) and orig_gid >= 0 else (cur_st.st_gid if cur_st else -1)
            use_mode = orig_mode if isinstance(orig_mode, int) and orig_mode >= 0 else ((cur_st.st_mode & 0o7777) if cur_st else 0o644)

            cur_bytes = dst_p.read_bytes() if dst_p.is_file() else b""
            cur_sha = hashlib.sha256(cur_bytes).hexdigest() if dst_p.is_file() else ""
            removed_entries = item.get("removed_entries") or []
            if expected_new_sha and cur_sha and cur_sha != expected_new_sha and (removed_entries or removed_snippets):
                # 并发编辑保护：词法级忽略注释与引号检测缺失的 include，并按原行号位置精准补回
                cur_text = cur_bytes.decode("utf-8", errors="surrogateescape")

                def _active_includes(txt: str):
                    found = set()
                    t = txt[1:] if txt.startswith("\ufeff") else txt
                    n_t = len(t)
                    pos = 0
                    stmt_ok = True
                    while pos < n_t:
                        c = t[pos]
                        if c in " \t\r\n":
                            pos += 1
                            continue
                        if c == "#":
                            nl = t.find("\n", pos)
                            pos = n_t if nl < 0 else nl + 1
                            continue
                        if c in ";{}":
                            stmt_ok = True
                            pos += 1
                            continue
                        if c in ('"', "'"):
                            q = c
                            j = pos + 1
                            while j < n_t:
                                if t[j] == "\\" and j + 1 < n_t:
                                    j += 2
                                    continue
                                if t[j] == q:
                                    j += 1
                                    break
                                j += 1
                            pos = j
                            stmt_ok = False
                            continue
                        j = pos
                        while j < n_t and t[j] not in " \t\r\n;{}#":
                            j += 1
                        tok = t[pos:j]
                        if stmt_ok and tok == "include":
                            k = j
                            while k < n_t and t[k] in " \t\r\n":
                                k += 1
                            if k < n_t and t[k] not in ";{}#":
                                a_s = k
                                if t[k] in ('"', "'"):
                                    q = t[k]
                                    k += 1
                                    while k < n_t and t[k] != q:
                                        k += 2 if (t[k] == "\\" and k + 1 < n_t) else 1
                                    k = min(n_t, k + 1)
                                else:
                                    while k < n_t and t[k] not in " \t\r\n;{}#":
                                        k += 1
                                arg = t[a_s:k]
                                s_p = k
                                while s_p < n_t and t[s_p] in " \t\r\n":
                                    s_p += 1
                                if arg and s_p < n_t and t[s_p] == ";":
                                    found.add(f"include {arg};")
                                    pos = s_p + 1
                                    stmt_ok = True
                                    continue
                        pos = j if j > pos else pos + 1
                        stmt_ok = False
                    return found

                active_set = _active_includes(cur_text)
                entries_to_use = removed_entries if removed_entries else [{"snippet": s, "line": -1} for s in removed_snippets]
                missing_entries = [e for e in entries_to_use if e.get("snippet") and e["snippet"] not in active_set]
                if missing_entries:
                    cur_lines = cur_text.splitlines(keepends=True)
                    for ent in sorted(missing_entries, key=lambda x: int(x.get("line", -1)), reverse=True):
                        snip = ent["snippet"] + "\n"
                        lno = int(ent.get("line", -1))
                        if 0 <= lno <= len(cur_lines):
                            cur_lines.insert(lno, snip)
                        else:
                            cur_lines.append(snip)
                    merged = "".join(cur_lines)
                    with tempfile.NamedTemporaryFile(
                        "w",
                        encoding="utf-8",
                        errors="surrogateescape",
                        dir=str(dst_p.parent),
                        prefix=f".{dst_p.name}.rb.",
                        delete=False,
                    ) as tf:
                        tf.write(merged)
                        tmp_name = tf.name
                    os.chmod(tmp_name, use_mode)
                    if use_uid >= 0 and use_gid >= 0:
                        try:
                            os.chown(tmp_name, use_uid, use_gid)
                        except PermissionError:
                            pass
                    os.replace(tmp_name, dst_p)
            else:
                if not src_p.is_file():
                    errs.append(f"missing file backup: {src_s}")
                    continue
                with tempfile.NamedTemporaryFile(dir=str(dst_p.parent), prefix=f".{dst_p.name}.rb.", delete=False) as tf:
                    tmp_name = tf.name
                shutil.copy2(src_p, tmp_name)
                os.chmod(tmp_name, use_mode)
                if use_uid >= 0 and use_gid >= 0:
                    try:
                        os.chown(tmp_name, use_uid, use_gid)
                    except PermissionError:
                        pass
                os.replace(tmp_name, dst_p)
        except Exception as exc:
            if tmp_name:
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
            errs.append(f"file restore {dst_s}: {exc}")

if errs:
    sys.stderr.write("; ".join(errs) + "\n")
    sys.exit(1)
PY
}

# 自动移除 NPM / Nginx 站点配置及 NPM database.sqlite 中的 GeoIP include 引用
# 用法: clean_npm_geoip_includes [--reload] <组名|文件名.conf|--all> [...]
clean_npm_geoip_includes() {
    local do_reload=0
    if [ "${1:-}" = "--reload" ]; then
        do_reload=1
        shift
    fi
    NPM_LAST_CLEANED_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
    NPM_LAST_CLEANED_HOST_FILES=()
    [ "$#" -gt 0 ] || return 0

    _resolve_npm_effective_vars
    local runtime="$_EFF_NPM_RUNTIME"
    local container="$_EFF_NPM_CONTAINER"
    local out_dir="$_EFF_NPM_OUT_DIR"
    local inc_prefix="${_EFF_NPM_INCLUDE_PREFIX:-/data/geoip}"

    local clean_all=0
    local -A _inc_target_map=()
    local arg="" norm_name="" item="" short="" r="" _c="" _t="" _s="" f=""
    for arg in "$@"; do
        if [ "$arg" = "--all" ] || [ "$arg" = "all" ]; then
            clean_all=1
        else
            norm_name="$arg"
            if [ "${norm_name,,}" = "cf-realip" ]; then
                norm_name="cloudflare-realip.conf"
            elif [[ "$norm_name" != *.conf ]]; then
                norm_name="${norm_name}.conf"
            fi
            if [[ "$norm_name" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                _inc_target_map["$norm_name"]=1
            else
                log_err "无效的 include 清理目标名称: ${arg}"
                return 1
            fi
        fi
    done

    if [ "$clean_all" -eq 1 ]; then
        for norm_name in china.conf cn.conf allow.conf cloudflare-realip.conf; do
            _inc_target_map["$norm_name"]=1
        done
        for item in "${PROVINCE_LIST[@]}"; do
            IFS='|' read -r _ _ _ short <<< "$item"
            _inc_target_map["${short}.conf"]=1
        done
        for r in ${RULES[@]+"${RULES[@]}"}; do
            [ -z "${r//[[:space:]]/}" ] && continue
            _parse_fw_rule "$r" _c _t _s || continue
            if ! is_port_target "$_t" && [[ "${_t}.conf" =~ ^[A-Za-z0-9_.-]+\.conf$ ]]; then
                _inc_target_map["${_t}.conf"]=1
            fi
        done
        if [ -n "$out_dir" ] && [ -d "$out_dir" ]; then
            local ng_was=0
            shopt -q nullglob && ng_was=1
            shopt -s nullglob
            for f in "$out_dir"/*.conf; do
                if [ -f "$f" ] && _is_managed_geoip_conf "$f"; then
                    _inc_target_map["$(basename "$f")"]=1
                fi
            done
            [ "$ng_was" -eq 0 ] && shopt -u nullglob
        fi
    fi

    [ "${#_inc_target_map[@]}" -gt 0 ] || return 0

    local -a ph_files=()
    local -a db_files=()
    local ng_was_set=0
    shopt -q nullglob && ng_was_set=1
    shopt -s nullglob
    local d="" data_dir=""
    if [ -n "${SETIP_NPM_PROXY_HOST_DIR:-}" ]; then
        if [ -d "$SETIP_NPM_PROXY_HOST_DIR" ]; then
            for f in "${SETIP_NPM_PROXY_HOST_DIR%/}"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
            data_dir="$(dirname "$(dirname "${SETIP_NPM_PROXY_HOST_DIR%/}")")"
            [ -f "${data_dir}/database.sqlite" ] && db_files+=("${data_dir}/database.sqlite")
        fi
    else
        data_dir="$(dirname "$out_dir")"
        local has_npm_layout=0
        for d in proxy_host redirection_host dead_host stream custom; do
            if [ -d "${data_dir}/nginx/${d}" ]; then
                has_npm_layout=1
                for f in "${data_dir}/nginx/${d}"/*.conf; do
                    [ -f "$f" ] && ph_files+=("$f")
                done
            fi
        done
        if [ -d "${data_dir}/custom_nginx" ]; then
            has_npm_layout=1
            for f in "${data_dir}/custom_nginx"/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi
        if [ "$has_npm_layout" -eq 1 ] && [ -f "${data_dir}/database.sqlite" ] && [ ! -L "${data_dir}/database.sqlite" ]; then
            db_files+=("${data_dir}/database.sqlite")
        fi

        if [ "${#ph_files[@]}" -eq 0 ] && [ "$runtime" != "native" ]; then
            local insp_out="" insp_rt="" insp_data="" insp_has_layout=0
            if insp_out="$(_inspect_container_npm_data "$out_dir" 2>/dev/null)"; then
                IFS=$'\t' read -r insp_rt insp_data <<< "$insp_out"
                if [ -n "$insp_data" ]; then
                    for d in proxy_host redirection_host dead_host stream custom; do
                        if [ -d "${insp_data}/nginx/${d}" ]; then
                            insp_has_layout=1
                            for f in "${insp_data}/nginx/${d}"/*.conf; do
                                [ -f "$f" ] && ph_files+=("$f")
                            done
                        fi
                    done
                    if [ -d "${insp_data}/custom_nginx" ]; then
                        insp_has_layout=1
                        for f in "${insp_data}/custom_nginx"/*.conf; do
                            [ -f "$f" ] && ph_files+=("$f")
                        done
                    fi
                    if [ "$insp_has_layout" -eq 1 ] && [ -f "${insp_data}/database.sqlite" ] && [ ! -L "${insp_data}/database.sqlite" ]; then
                        db_files+=("${insp_data}/database.sqlite")
                    fi
                fi
            fi
        fi

        if [[ "$out_dir" == /opt/1panel/* ]]; then
            for f in /opt/1panel/apps/openresty/openresty/conf/conf.d/*.conf /opt/1panel/www/sites/*/proxy/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        elif [[ "$out_dir" == /www/server/* ]]; then
            [ -f "/www/server/nginx/conf/nginx.conf" ] && ph_files+=("/www/server/nginx/conf/nginx.conf")
            for f in /www/server/panel/vhost/nginx/*.conf; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        elif [[ "$out_dir" == /etc/nginx || "$out_dir" == /etc/nginx/* ]] || { [ "$runtime" = "native" ] && [ "$has_npm_layout" -eq 0 ]; }; then
            [ -f "/etc/nginx/nginx.conf" ] && ph_files+=("/etc/nginx/nginx.conf")
            for f in /etc/nginx/conf.d/*.conf /etc/nginx/snippets/*.conf /etc/nginx/sites-enabled/*; do
                [ -f "$f" ] && ph_files+=("$f")
            done
        fi
    fi
    [ "$ng_was_set" -eq 0 ] && shopt -u nullglob

    if [ "${#ph_files[@]}" -eq 0 ] && [ "${#db_files[@]}" -eq 0 ]; then
        return 0
    fi

    local bak_dir=""
    bak_dir="$(mktemp -d "${TMPDIR:-/tmp}/setip-inc-bak.XXXXXX")" || return 1
    CLEANUP_DIRS+=("$bak_dir")

    local targets_nl=""
    targets_nl="$(printf '%s\n' "${!_inc_target_map[@]}")"
    local py_out="" py_rc=0
    py_out="$(
        SETIP_INC_TARGETS="$targets_nl" \
        SETIP_INC_CLEAN_ALL="$clean_all" \
        SETIP_INC_PREFIX="$inc_prefix" \
        SETIP_INC_OUT_DIR="$out_dir" \
        SETIP_INC_BAK_DIR="$bak_dir" \
        SETIP_INC_PH_DIR="${SETIP_NPM_PROXY_HOST_DIR:-}" \
        SETIP_INC_DB_FILES="$(printf '%s\n' "${db_files[@]+"${db_files[@]}"}")" \
        python3 - "${ph_files[@]+"${ph_files[@]}"}" <<'PY'
import fnmatch
import hashlib
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
from pathlib import Path

targets = {x.strip() for x in os.environ.get("SETIP_INC_TARGETS", "").splitlines() if x.strip()}
clean_all = os.environ.get("SETIP_INC_CLEAN_ALL", "0") == "1"
inc_prefix = os.environ.get("SETIP_INC_PREFIX", "/data/geoip").rstrip("/") or "/data/geoip"
out_dir = os.environ.get("SETIP_INC_OUT_DIR", "").rstrip("/")
bak_dir = Path(os.environ["SETIP_INC_BAK_DIR"])
env_ph_dir = os.environ.get("SETIP_INC_PH_DIR", "").strip()
raw_db_files = [x.strip() for x in os.environ.get("SETIP_INC_DB_FILES", "").splitlines() if x.strip()]
raw_host_files = [x for x in sys.argv[1:] if x]

def _is_forbidden_target_file(p: Path) -> bool:
    s = str(p)
    forbidden_prefixes = (
        "/etc/ssh/", "/etc/pam.d/", "/etc/cron", "/etc/sudoers",
        "/etc/security/", "/etc/systemd/", "/etc/sysctl", "/root/",
        "/proc/", "/sys/", "/dev/", "/boot/", "/usr/bin/", "/usr/sbin/",
        "/bin/", "/sbin/",
    )
    forbidden_exact = {"/etc/shadow", "/etc/gshadow", "/etc/passwd", "/etc/group", "/etc/sudoers"}
    if s in forbidden_exact:
        return True
    return any(s.startswith(pfx) for pfx in forbidden_prefixes)

def _resolve_host_files(items):
    seen = set()
    out = []
    for p in items:
        rp = os.path.realpath(p)
        if rp in seen:
            continue
        rp_path = Path(rp)
        if not rp_path.is_file() or _is_forbidden_target_file(rp_path):
            continue
        seen.add(rp)
        out.append(rp)
    return out

def _dedup_db_files(items):
    seen = set()
    out = []
    for p in items:
        pp = Path(p)
        if pp.is_symlink() or not pp.is_file():
            continue
        rp = os.path.realpath(p)
        if rp not in seen:
            seen.add(rp)
            out.append(p)
    return out

host_files = _resolve_host_files(raw_host_files)
db_files = _dedup_db_files(raw_db_files)

valid_dirs = {inc_prefix}
if out_dir:
    valid_dirs.add(out_dir)

def is_target_include(raw_arg: str) -> bool:
    val = raw_arg.strip()
    if len(val) >= 2 and ((val[0] == '"' and val[-1] == '"') or (val[0] == "'" and val[-1] == "'")):
        val = val[1:-1].strip()
    if "/" not in val:
        return False
    dpart, base = val.rsplit("/", 1)
    dpart = dpart.rstrip("/") or "/"
    if dpart not in valid_dirs:
        return False
    if clean_all and any(ch in base for ch in "*?["):
        return any(fnmatch.fnmatchcase(t, base) for t in targets) or base == "*.conf"
    if clean_all and re.fullmatch(r"[0-9]{6}\.conf", base):
        return True
    return base in targets

def _skip_ws_and_comments(text: str, pos: int) -> int:
    n = len(text)
    while pos < n:
        ch = text[pos]
        if ch in " \t\r\n":
            pos += 1
        elif ch == "#":
            nl = text.find("\n", pos)
            pos = n if nl < 0 else nl + 1
        else:
            break
    return pos

def _read_nginx_token(text: str, pos: int):
    n = len(text)
    if pos >= n:
        return "", pos
    ch = text[pos]
    if ch in ('"', "'"):
        q = ch
        j = pos + 1
        while j < n:
            c = text[j]
            if c == "\\" and j + 1 < n:
                j += 2
                continue
            if c == q:
                return text[pos : j + 1], j + 1
            j += 1
        return text[pos:], n
    j = pos
    while j < n and text[j] not in " \t\r\n;{}#":
        if text[j] == "\\" and j + 1 < n:
            j += 2
            continue
        j += 1
    return text[pos:j], j

# 字符级 Nginx 词法扫描器：严格区分引号字符串、注释与跨行语句边界，绝不误删字符串字面量内的 include 文本，完整支持跨行 include
def strip_includes_from_text(content: str):
    bom_prefix = ""
    if content.startswith("\ufeff"):
        bom_prefix = "\ufeff"
        content = content[1:]
    n = len(content)
    spans_to_remove = []
    removed_snippets = []
    i = 0
    stmt_ready = True

    while i < n:
        ch = content[i]
        if ch in " \t\r\n":
            i += 1
            continue
        if ch == "#":
            nl = content.find("\n", i)
            i = n if nl < 0 else nl + 1
            continue
        if ch in ";{}":
            stmt_ready = True
            i += 1
            continue
        if ch in ('"', "'"):
            _, i = _read_nginx_token(content, i)
            stmt_ready = False
            continue

        tok_start = i
        tok, tok_end = _read_nginx_token(content, i)
        if stmt_ready and tok == "include" and tok_end < n and content[tok_end] in " \t\r\n\"'#":
            arg_pos = _skip_ws_and_comments(content, tok_end)
            if arg_pos < n and content[arg_pos] not in ";{}":
                arg_tok, after_arg = _read_nginx_token(content, arg_pos)
                semi_pos = _skip_ws_and_comments(content, after_arg)
                if arg_tok and semi_pos < n and content[semi_pos] == ";":
                    semi_end = semi_pos + 1
                    if is_target_include(arg_tok):
                        snippet = f"include {arg_tok};"
                        # 若该语句独占一行（或跨多行但首尾无其他指令，仅跟可选行内注释），整行连同缩进与换行一并移除
                        ls = content.rfind("\n", 0, tok_start)
                        line_head = 0 if ls < 0 else ls + 1
                        only_indent_before = all(c in " \t" for c in content[line_head:tok_start])
                        k = semi_end
                        while k < n and content[k] in " \t":
                            k += 1
                        if k < n and content[k] == "#":
                            nl2 = content.find("\n", k)
                            k = n if nl2 < 0 else nl2
                        eol_end = k
                        if eol_end < n and content[eol_end] == "\r":
                            eol_end += 1
                        if eol_end < n and content[eol_end] == "\n":
                            eol_end += 1
                        only_comment_or_eol_after = (k == n) or (k < n and content[k] in "\r\n")
                        if only_indent_before and only_comment_or_eol_after:
                            spans_to_remove.append((line_head, eol_end))
                        else:
                            end_trim = semi_end
                            while end_trim < n and content[end_trim] in " \t":
                                end_trim += 1
                            spans_to_remove.append((tok_start, end_trim))
                        removed_snippets.append(snippet)
                    i = semi_end
                    stmt_ready = True
                    continue
        i = tok_end if tok_end > tok_start else tok_start + 1
        stmt_ready = False

    if not spans_to_remove:
        return bom_prefix + content, 0, []

    pieces = []
    prev = 0
    for s, e in spans_to_remove:
        if s < prev:
            s = prev
        if s > prev:
            pieces.append(content[prev:s])
        prev = max(prev, e)
    if prev < n:
        pieces.append(content[prev:])
    return bom_prefix + "".join(pieces), len(spans_to_remove), removed_snippets

manifest_path = bak_dir / "manifest.json"
manifest = []

def flush_manifest():
    tmp_mf = bak_dir / "manifest.json.tmp"
    tmp_mf.write_text(json.dumps(manifest, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp_mf, manifest_path)

total_cleaned = 0
host_cleaned = 0
db_cleaned = 0
modified_files = []
file_counts = {}

ALLOWED_TABLES = ("proxy_host", "redirection_host", "dead_host", "stream")

try:
    for idx, fpath_s in enumerate(host_files):
        fpath = Path(fpath_s)
        if not fpath.is_file():
            continue
        raw_text = fpath.read_text(encoding="utf-8", errors="surrogateescape")
        new_text, cnt, removed_snips = strip_includes_from_text(raw_text)
        if cnt <= 0 or new_text == raw_text:
            continue
        removed_entries = []
        raw_lines_list = raw_text.splitlines()
        search_from = 0
        for rs in removed_snips:
            found_lno = -1
            for li in range(search_from, len(raw_lines_list)):
                if rs.rstrip(";") in raw_lines_list[li]:
                    found_lno = li
                    search_from = li + 1
                    break
            removed_entries.append({"snippet": rs, "line": found_lno})
        st = fpath.stat()
        st_mode = st.st_mode & 0o7777
        st_uid = st.st_uid
        st_gid = st.st_gid
        bak_path = bak_dir / f"host_{idx}.bak"
        shutil.copy2(fpath, bak_path)
        new_bytes = new_text.encode("utf-8", errors="surrogateescape")
        manifest.append({
            "kind": "file",
            "bak": str(bak_path),
            "dst": str(fpath),
            "new_sha256": hashlib.sha256(new_bytes).hexdigest(),
            "removed_snippets": removed_snips,
            "removed_entries": removed_entries,
            "uid": st_uid,
            "gid": st_gid,
            "mode": st_mode,
        })
        flush_manifest()
        tmp_name = ""
        try:
            with tempfile.NamedTemporaryFile(
                "wb",
                dir=str(fpath.parent),
                prefix=f".{fpath.name}.tmp.",
                delete=False,
            ) as tf:
                tf.write(new_bytes)
                tmp_name = tf.name
            os.chmod(tmp_name, st_mode)
            try:
                os.chown(tmp_name, st_uid, st_gid)
            except PermissionError:
                pass
            os.replace(tmp_name, fpath)
        except Exception:
            if tmp_name:
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
            raise
        host_cleaned += cnt
        total_cleaned += cnt
        file_counts[os.path.realpath(fpath)] = cnt
        modified_files.append(str(fpath))

    for d_idx, dpath_s in enumerate(db_files):
        dpath = Path(dpath_s)
        if dpath.is_symlink() or not dpath.is_file():
            continue
        conn = sqlite3.connect(str(dpath), timeout=15.0, isolation_level=None)
        try:
            cur = conn.cursor()
            existing_tables = {
                r[0]
                for r in cur.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('proxy_host','redirection_host','dead_host','stream')"
                ).fetchall()
            }
            # 校验数据库确实为 NPM 数据库（必须含带 id 与 advanced_config 列的 proxy_host 表）
            if "proxy_host" not in existing_tables:
                continue
            ph_cols = {r[1] for r in cur.execute("PRAGMA table_info(proxy_host)").fetchall()}
            if "id" not in ph_cols or "advanced_config" not in ph_cols:
                continue

            table_meta = {}
            need_write = False
            for tbl in ALLOWED_TABLES:
                if tbl not in existing_tables:
                    continue
                cols = {r[1] for r in cur.execute(f"PRAGMA table_info({tbl})").fetchall()}
                if "id" not in cols or "advanced_config" not in cols:
                    continue
                has_loc_col = ("locations" in cols)
                table_meta[tbl] = has_loc_col
                if not need_write:
                    if has_loc_col:
                        rows = cur.execute(
                            f"SELECT id, advanced_config, locations FROM {tbl} WHERE (advanced_config IS NOT NULL AND advanced_config LIKE '%include%') OR (locations IS NOT NULL AND locations LIKE '%include%')"
                        ).fetchall()
                    else:
                        rows = cur.execute(
                            f"SELECT id, advanced_config FROM {tbl} WHERE advanced_config IS NOT NULL AND advanced_config LIKE '%include%'"
                        ).fetchall()
                    for row in rows:
                        adv = row[1]
                        if isinstance(adv, str):
                            new_adv, c, _ = strip_includes_from_text(adv)
                            if c > 0 and new_adv != adv:
                                need_write = True
                                break
                        if has_loc_col and len(row) > 2 and isinstance(row[2], str) and "include" in row[2]:
                            try:
                                locs = json.loads(row[2])
                                if isinstance(locs, list):
                                    for loc in locs:
                                        if isinstance(loc, dict) and isinstance(loc.get("advanced_config"), str):
                                            na, lc, _ = strip_includes_from_text(loc["advanced_config"])
                                            if lc > 0 and na != loc["advanced_config"]:
                                                need_write = True
                                                break
                                if need_write:
                                    break
                            except Exception:
                                pass

            if not need_write:
                continue

            in_tx = False
            changed_rows = []
            try:
                conn.execute("BEGIN IMMEDIATE")
                in_tx = True
                for tbl, has_loc_col in table_meta.items():
                    if has_loc_col:
                        rows = cur.execute(
                            f"SELECT id, advanced_config, locations FROM {tbl} WHERE (advanced_config IS NOT NULL AND advanced_config LIKE '%include%') OR (locations IS NOT NULL AND locations LIKE '%include%')"
                        ).fetchall()
                    else:
                        rows = cur.execute(
                            f"SELECT id, advanced_config FROM {tbl} WHERE advanced_config IS NOT NULL AND advanced_config LIKE '%include%'"
                        ).fetchall()
                    for row in rows:
                        row_id = row[0]
                        adv = row[1] if isinstance(row[1], str) else ""
                        new_adv, c_adv, snips_adv = strip_includes_from_text(adv) if adv else ("", 0, [])
                        adv_changed = (c_adv > 0 and new_adv != adv)

                        loc_changed = False
                        c_loc_total = 0
                        old_loc_str = ""
                        new_loc_str = ""
                        loc_removed_map = {}
                        if has_loc_col and len(row) > 2 and isinstance(row[2], str) and "include" in row[2]:
                            old_loc_str = row[2]
                            try:
                                locs = json.loads(old_loc_str)
                                if isinstance(locs, list):
                                    for l_idx, loc in enumerate(locs):
                                        if isinstance(loc, dict) and isinstance(loc.get("advanced_config"), str):
                                            na, lc, l_snips = strip_includes_from_text(loc["advanced_config"])
                                            if lc > 0 and na != loc["advanced_config"]:
                                                loc["advanced_config"] = na
                                                c_loc_total += lc
                                                loc_removed_map[str(l_idx)] = l_snips
                                                loc_changed = True
                                    if loc_changed:
                                        new_loc_str = json.dumps(locs, ensure_ascii=False)
                            except Exception:
                                loc_changed = False

                        if adv_changed or loc_changed:
                            if loc_changed:
                                cur.execute(
                                    f"UPDATE {tbl} SET advanced_config = ?, locations = ? WHERE id = ?",
                                    (new_adv if adv_changed else adv, new_loc_str, row_id),
                                )
                            else:
                                cur.execute(
                                    f"UPDATE {tbl} SET advanced_config = ? WHERE id = ?",
                                    (new_adv, row_id),
                                )
                            changed_rows.append({
                                "table": tbl,
                                "id": row_id,
                                "adv_changed": adv_changed,
                                "old": adv,
                                "new": new_adv if adv_changed else adv,
                                "removed_snippets": snips_adv,
                                "loc_changed": loc_changed,
                                "old_loc": old_loc_str,
                                "new_loc": new_loc_str,
                                "loc_removed": loc_removed_map,
                                "count": (c_adv if adv_changed else 0) + c_loc_total,
                            })
                if changed_rows:
                    manifest.append({
                        "kind": "sqlite",
                        "dst": str(dpath),
                        "rows": changed_rows,
                    })
                    flush_manifest()
                    conn.execute("COMMIT")
                    in_tx = False
                else:
                    conn.execute("ROLLBACK")
                    in_tx = False
            except Exception:
                if in_tx:
                    try:
                        conn.execute("ROLLBACK")
                    except Exception:
                        pass
                raise

            if changed_rows:
                for r in changed_rows:
                    c = r["count"]
                    tbl = r["table"]
                    row_id = r["id"]
                    db_cleaned += c
                    cands = [os.path.realpath(dpath.parent / "nginx" / tbl / f"{row_id}.conf")]
                    if tbl == "proxy_host" and env_ph_dir:
                        cands.append(os.path.realpath(Path(env_ph_dir) / f"{row_id}.conf"))
                    already = max((file_counts.get(cp, 0) for cp in cands), default=0)
                    if c > already:
                        total_cleaned += (c - already)
                modified_files.append(str(dpath))
        finally:
            conn.close()

    flush_manifest()
    print(json.dumps({
        "ok": True,
        "cleaned": total_cleaned,
        "host_cleaned": host_cleaned,
        "db_cleaned": db_cleaned,
        "any_changed": len(manifest) > 0,
        "files": modified_files,
    }, ensure_ascii=False))
except Exception as exc:
    flush_manifest()
    print(json.dumps({
        "ok": False,
        "error": f"{type(exc).__name__}: {exc}",
    }, ensure_ascii=False))
    sys.exit(1)
PY
    )" || py_rc=$?

    if [ "$py_rc" -ne 0 ]; then
        local py_err=""
        py_err="$(printf '%s' "$py_out" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("error",""))' 2>/dev/null || true)"
        if ! _rollback_npm_include_manifest "$bak_dir" 2>/dev/null; then
            local saved_inc_bak=""
            saved_inc_bak="$(_persist_failed_npm_backup "$bak_dir" || true)"
            [ -n "$saved_inc_bak" ] && log_err "回滚站点配置异常，备份已保留于 ${saved_inc_bak}"
        fi
        rm -rf -- "$bak_dir" 2>/dev/null || true
        log_err "清理站点 include 引用失败${py_err:+ (${py_err})}"
        return 1
    fi

    local parsed_meta="" cleaned_cnt="0" host_cnt="0" db_cnt="0" any_changed="0"
    parsed_meta="$(
        SETIP_PY_OUT="$py_out" python3 - <<'PY' 2>/dev/null || printf '0\t0\t0\t0\n'
import json, os
d = json.loads(os.environ.get("SETIP_PY_OUT", "{}"))
print("%d\t%d\t%d\t%d" % (
    int(d.get("cleaned", 0)),
    int(d.get("host_cleaned", 0)),
    int(d.get("db_cleaned", 0)),
    1 if d.get("any_changed") else 0,
))
for f in d.get("files", []):
    print(f)
PY
    )"
    local first_meta_line="${parsed_meta%%$'\n'*}"
    IFS=$'\t' read -r cleaned_cnt host_cnt db_cnt any_changed <<< "$first_meta_line"
    [ -n "$cleaned_cnt" ] || cleaned_cnt="0"
    [ -n "$host_cnt" ] || host_cnt="0"
    [ -n "$db_cnt" ] || db_cnt="0"
    [ -n "$any_changed" ] || any_changed="0"
    NPM_LAST_CLEANED_INCLUDES_COUNT="$cleaned_cnt"
    # shellcheck disable=SC2034
    NPM_LAST_CLEANED_HOST_INCLUDES_COUNT="$host_cnt"
    # shellcheck disable=SC2034
    NPM_LAST_CLEANED_DB_INCLUDES_COUNT="$db_cnt"
    if [[ "$parsed_meta" == *$'\n'* ]]; then
        mapfile -t NPM_LAST_CLEANED_HOST_FILES <<< "${parsed_meta#*$'\n'}"
    else
        NPM_LAST_CLEANED_HOST_FILES=()
    fi

    if [ "$any_changed" -eq 1 ] || [ "$cleaned_cnt" -gt 0 ]; then
        log_ok "已从 ${#NPM_LAST_CLEANED_HOST_FILES[@]} 处站点配置/数据库自动移除 ${cleaned_cnt} 处 GeoIP include 引用"
        if [ "$do_reload" -eq 1 ]; then
            local rel_rc=0
            _reload_effective_npm_nginx "$runtime" "$container" "$out_dir" "$inc_prefix" 0 || rel_rc=$?
            if [ "$rel_rc" -eq 0 ]; then
                # shellcheck disable=SC2034
                NPM_LAST_DEPLOY_RELOADED=1
            else
                if ! _rollback_npm_include_manifest "$bak_dir" 2>/dev/null; then
                    local saved_rel_bak=""
                    saved_rel_bak="$(_persist_failed_npm_backup "$bak_dir" || true)"
                    [ -n "$saved_rel_bak" ] && log_err "回滚站点配置异常，备份已保留于 ${saved_rel_bak}"
                fi
                NPM_LAST_CLEANED_INCLUDES_COUNT=0
                # shellcheck disable=SC2034
                NPM_LAST_CLEANED_HOST_INCLUDES_COUNT=0
                # shellcheck disable=SC2034
                NPM_LAST_CLEANED_DB_INCLUDES_COUNT=0
                NPM_LAST_CLEANED_HOST_FILES=()
                rm -rf -- "$bak_dir" 2>/dev/null || true
                log_err "移除 include 后 Nginx 校验或重载失败，已自动回滚站点配置与数据库"
                return 1
            fi
        fi
    fi

    rm -rf -- "$bak_dir" 2>/dev/null || true
    return 0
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
