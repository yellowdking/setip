#!/usr/bin/env bash
# shellcheck disable=SC2034  # 本文件通过 source setip.sh 后调用其函数，变量由被 source 的代码消费
# setip 回归测试：覆盖 fail-open 回滚、未确认标记、镜像探活、备注名与参数解析
# 用法: bash tests/test_regressions.sh
# 说明: 本套件不联网、不需要 nft/nginx，只加载函数并用 stub 替换外部依赖

set -uo pipefail
umask 022

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SETIP_SH="${REPO_ROOT}/setip.sh"
if [ ! -f "$SETIP_SH" ]; then
    echo "缺少构建产物: ${SETIP_SH}" >&2
    exit 1
fi

PASS_CNT=0
FAIL_CNT=0
pass() { PASS_CNT=$((PASS_CNT + 1)); printf '[PASS] %s\n' "$1"; }
fail() { FAIL_CNT=$((FAIL_CNT + 1)); printf '[FAIL] %s\n' "$1" >&2; }
assert_eq() { [ "$2" = "$3" ] && pass "$1" || fail "$1 (want=[$3] got=[$2])"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/setip-regress.XXXXXX")" || exit 1
trap 'rm -rf -- "$WORK"' EXIT

SETIP_LIB_ONLY=1
# shellcheck disable=SC2034
# shellcheck source=/dev/null
. "$SETIP_SH"
set +e

# cp 包装：默认透传，_CP_FAIL=1 时模拟拷贝失败（供 NPM 回滚用例使用）。
# 必须在使用 cp 之前定义，否则 shellcheck SC2218 会报「函数定义晚于使用」。
_CP_FAIL=0
cp() {
    if [ "$_CP_FAIL" = "1" ]; then
        return 1
    fi
    command cp "$@"
}

# ==================== 1. 失败回滚不得删除仍在生效的表 ====================
_rollback_calls=""
_nft_table_exists() { return 0; }
_run_no_lock_fd() { _rollback_calls="${_rollback_calls}$*"; }

_rollback_calls=""
_rollback_nft_before_watchdog 0 /nonexistent 1
if printf '%s' "${_rollback_calls}" | grep -q 'delete'; then
    fail "回滚: 表原本存在时不应删除内核表"
else
    pass "回滚: 表原本存在时保留内核表（fail-open 已修复）"
fi

_rollback_calls=""
_rollback_nft_before_watchdog 0 /nonexistent 0
if printf '%s' "${_rollback_calls}" | grep -q 'delete table'; then
    pass "回滚: 表原本不存在时允许清理残留表"
else
    fail "回滚: 表原本不存在时应清理残留表"
fi

# ==================== 2. 清表失败不得删除离线规则文件 ====================
_rules_file="${WORK}/fw-rules.nft"
printf 'table inet setip_geoip {}\n' > "$_rules_file"
RULES_NFT="$_rules_file"
_nft_query_table_state() { return 0; }
_run_no_lock_fd() { return 1; }   # 模拟 nft delete 失败
clear_firewall_table >/dev/null 2>&1
if [ -f "$_rules_file" ]; then
    pass "清表失败时保留离线规则文件"
else
    fail "清表失败却删除了离线规则文件（会引发 fail-open 回滚）"
fi
_run_no_lock_fd() { return 0; }   # 模拟删除成功
clear_firewall_table >/dev/null 2>&1
[ ! -f "$_rules_file" ] && pass "清表成功后清理离线规则文件" || fail "清表成功后应清理离线规则文件"

# ==================== 3. 未确认回滚标记的阻断语义 ====================
FW_UNCONFIRMED_FILE="${WORK}/.fw_unconfirmed"
printf 'deadbeef\n' > "$FW_UNCONFIRMED_FILE"
RULES=("80|gd")
SETIP_FORCE=0
_is_fw_blocked_by_unconfirmed && pass "非交互+标记存在 -> 阻断" || fail "非交互+标记存在应阻断"
# 模拟用户修改规则导致 hash 变化：标记仍须生效
RULES=("81|gd")
_is_fw_blocked_by_unconfirmed && pass "配置变更后标记仍阻断" || fail "配置变更后标记不应失效"
SETIP_FORCE=1
_is_fw_blocked_by_unconfirmed && fail "--force 应越过未确认阻断" || pass "--force 越过未确认阻断"
SETIP_FORCE=0
rm -f "$FW_UNCONFIRMED_FILE"
_is_fw_blocked_by_unconfirmed && fail "无标记时不应阻断" || pass "无标记时放行"

# ==================== 4. 镜像探活必须携带 manifest ====================
FIX="${WORK}/fix"
mkdir -p "$FIX"
i=0
while [ "$i" -lt 6 ]; do
    printf '45.0.%d.0/24\n' "$i"
    i=$((i + 1))
done > "${FIX}/china.txt"
cp "${FIX}/china.txt" "${FIX}/cn.txt"
cp "${FIX}/china.txt" "${FIX}/450000.txt"
cp "${FIX}/china.txt" "${FIX}/CN.txt"
printf '{"files":{}}\n' > "${FIX}/manifest.json"
printf 'c2ln\n' > "${FIX}/manifest.json.sig"

# stub: 除坏主源外都成功；按 URL 末尾文件名投放 fixture
_run_curl_no_lock() {
    local url="" out=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -o) out="$2"; shift 2 ;;
            http*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    [ -n "$out" ] || return 1
    case "$url" in
        *broken.invalid*) return 1 ;;
    esac
    local base="${url##*/}"
    [ -f "${FIX}/${base}" ] || return 1
    cp "${FIX}/${base}" "$out"
}
# stub: 严格模式语义——目录里没有 manifest 则判失败；同时记录探活是否传入基线缓存目录
# 注意：_probe_base_url_mirror 在命令替换（子 shell）中执行，变量无法回传，故用文件记录
SEEN_PREV_FILE="${WORK}/seen_prev.txt"
_validate_ip_dataset_dir() {
    local d="$1"
    shift
    printf '%s' "${_VALIDATE_PREV_CACHE_DIR:-}" > "$SEEN_PREV_FILE"
    [ -f "${d}/manifest.json" ] || return 1
    [ -f "${d}/manifest.json.sig" ] || return 1
    return 0
}

PROBE_DIR="${WORK}/probe"
mkdir -p "$PROBE_DIR"
CACHE_DIR="${WORK}/cache"
mkdir -p "$CACHE_DIR"
SETIP_ALLOW_UNSIGNED_DATA=0
SETIP_REQUIRE_DATA_SIG=1
SETIP_GH_MIRROR=""
SETIP_BASE_URL_MIRRORS="https://mirror.invalid/data"
RUNTIME_BASE_URL=""
_probe_out="$(_probe_base_url_mirror "https://broken.invalid/x" "$PROBE_DIR" 2>/dev/null)"
assert_eq "主源不可用时切换到带 manifest 的镜像" "$_probe_out" "https://mirror.invalid/data"
assert_eq "探活不带防回滚基线（避免拒绝滞后镜像）" "$(cat "$SEEN_PREV_FILE" 2>/dev/null)" ""

# ==================== 5. 备注名校验 ====================
for bad in 'x$(id)' 'a`id`' 'a|b' 'a;b' 'a"b' "a'b" 'a{b}' 'a&b'; do
    if _is_valid_pf_label "$bad"; then
        fail "备注名应拒绝: ${bad}"
    else
        pass "备注名拒绝: ${bad}"
    fi
done
for good in 'my-label' 'hk_01' 'a.b:c+d@e' '中文备注'; do
    if _is_valid_pf_label "$good"; then
        pass "备注名接受: ${good}"
    else
        fail "备注名应接受: ${good}"
    fi
done

# ==================== 6. 构建契约：generate 与 validate 使用同一行数上限 ====================
if grep -q 'SETIP_MAX_IPLIST_LINES="${SETIP_MAX_IPLIST_LINES:-25000}" \\' "$SETIP_SH"; then
    pass "generate 路径传入 SETIP_MAX_IPLIST_LINES"
else
    fail "generate 路径缺少 SETIP_MAX_IPLIST_LINES（validate/generate 上限将不一致）"
fi

# ==================== 7. 破坏性目标保护（uninstall / self-update 共用） ====================
for forb in /etc /etc/nginx /etc/nginx/nginx.conf /root/.ssh/id_rsa /usr/lib/systemd/system/x.service /var/lib/docker /boot/grub/grub.cfg /proc/sys/net/ipv4/ip_forward; do
    if _destructive_target_reason "$forb" >/dev/null; then
        pass "拒绝破坏性目标: ${forb}"
    else
        fail "应拒绝破坏性目标: ${forb}"
    fi
done
for ok in /usr/local/bin/setip /opt/geoip /opt/geoip/cache /root/geoip /srv/setip; do
    if _destructive_target_reason "$ok" >/dev/null; then
        fail "不应拒绝正常目标: ${ok}"
    else
        pass "允许正常目标: ${ok}"
    fi
done

# ==================== 8. 原子写：内容、权限、无残留临时文件 ====================
ATOMIC_TARGET="${WORK}/unit/setip-geoip.service"
mkdir -p "$(dirname "$ATOMIC_TARGET")"
printf '[Unit]\nDescription=test\n' | _write_file_atomic "$ATOMIC_TARGET" 0644
if [ "$(cat "$ATOMIC_TARGET")" = "[Unit]
Description=test" ]; then
    pass "原子写内容正确"
else
    fail "原子写内容不正确"
fi
_perm="$(stat -c '%a' "$ATOMIC_TARGET" 2>/dev/null || stat -f '%Lp' "$ATOMIC_TARGET" 2>/dev/null)"
assert_eq "原子写权限为 0644" "$_perm" "644"
_leftover="$(find "$(dirname "$ATOMIC_TARGET")" -name '*.tmp.*' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "原子写不残留临时文件" "$_leftover" "0"

# ==================== 9. 构建契约：systemd 单元必须原子写 ====================
if grep -q 'cat > "$unit_path"' "$SETIP_SH"; then
    fail "systemd 单元仍使用 cat > 就地截断写入"
else
    pass "systemd 单元改为原子写"
fi

# ==================== 10. NPM 回滚：拷贝失败时不得先删文件 ====================
mkdir -p "${WORK}/npm_out" "${WORK}/npm_bak"
printf '# GeoIP: managed\nset_real_ip_from 1.2.3.4;\n' > "${WORK}/npm_out/gx.conf"
printf '# GeoIP: managed\n' > "${WORK}/npm_bak/gx.conf"
_CP_FAIL=1   # 模拟拷贝失败
_restore_rc=0
_restore_npm_backup "${WORK}/npm_out" "${WORK}/npm_bak" || _restore_rc=$?
_CP_FAIL=0
if [ -f "${WORK}/npm_out/gx.conf" ]; then
    pass "NPM 回滚拷贝失败时保留现有规则文件（不再先删后拷）"
else
    fail "NPM 回滚拷贝失败却已删除规则文件（会留下悬空 include）"
fi
[ "$_restore_rc" -ne 0 ] && pass "NPM 回滚失败返回非零" || fail "NPM 回滚失败应返回非零"

# 成功路径：备份内的文件恢复、备份外的受管文件被清理
printf '# GeoIP: managed\nnew\n' > "${WORK}/npm_out/gx.conf"
printf '# GeoIP: stale\n' > "${WORK}/npm_out/bj.conf"
_restore_npm_backup "${WORK}/npm_out" "${WORK}/npm_bak" >/dev/null 2>&1
if [ -f "${WORK}/npm_out/gx.conf" ] && [ ! -f "${WORK}/npm_out/bj.conf" ]; then
    pass "NPM 回滚成功时恢复备份并清理多余受管文件"
else
    fail "NPM 回滚成功路径行为异常"
fi

# ==================== 11. Nginx 跨行 include 必须被引用扫描识别 ====================
mkdir -p "${WORK}/ph" "${WORK}/npm_out2"
cat > "${WORK}/ph/site1.conf" <<'NGINX'
server {
    include
        /data/geoip/gx.conf;
}
NGINX
refs_out="$(SETIP_NPM_PROXY_HOST_DIR="${WORK}/ph" collect_proxy_host_ref_map "${WORK}/npm_out2" 2>/dev/null)"
case "$refs_out" in
    *gx.conf*) pass "跨行 include 被引用扫描识别" ;;
    *) fail "跨行 include 未被识别（会误删仍在使用的 .conf）" ;;
esac

# ==================== 12. 验签开关收敛：单独 SETIP_REQUIRE_DATA_SIG=0 不再关闭验签 ====================
cat > "${WORK}/check_req.sh" <<'EOS'
#!/bin/bash
. "$1"
set +e
_validate_ip_dataset_dir "$2" china.txt >/dev/null 2>&1
exit $?
EOS
mkdir -p "${WORK}/nomf"
printf '45.0.0.0/24\n45.0.1.0/24\n45.0.2.0/24\n45.0.3.0/24\n45.0.4.0/24\n' > "${WORK}/nomf/china.txt"
if SETIP_REQUIRE_DATA_SIG=0 SETIP_LIB_ONLY=1 bash "${WORK}/check_req.sh" "$SETIP_SH" "${WORK}/nomf" 2>/dev/null; then
    fail "单独 SETIP_REQUIRE_DATA_SIG=0 仍能跳过验签（开关未收敛）"
else
    pass "单独 SETIP_REQUIRE_DATA_SIG=0 已无法关闭验签"
fi

# ==================== 13. 过期 manifest 的显式放行开关 ====================
mkdir -p "${WORK}/statexp"
printf '45.9.0.0/24\n45.9.1.0/24\n45.9.2.0/24\n45.9.3.0/24\n45.9.4.0/24\n' > "${WORK}/statexp/china.txt"
cp "${WORK}/statexp/china.txt" "${WORK}/statexp/cn.txt"
cp "${WORK}/statexp/china.txt" "${WORK}/statexp/450000.txt"
python3 - "${WORK}/statexp" <<'PY'
import hashlib, json, pathlib, sys
d = pathlib.Path(sys.argv[1])
mapping = {"china.txt": "special/china.txt", "cn.txt": "country/CN.txt", "450000.txt": "cncity/450000.txt"}
files = {}
for local, rel in mapping.items():
    b = (d / local).read_bytes()
    files[rel] = {"sha256": hashlib.sha256(b).hexdigest(), "bytes": len(b)}
(d / "manifest.json").write_text(
    json.dumps({"files": files, "generated_at": "2020-01-01T00:00:00Z"}), encoding="utf-8"
)
PY
if SETIP_ALLOW_UNSIGNED_DATA=1 SETIP_ALLOW_STALE_MANIFEST=0 SETIP_LIB_ONLY=1 \
    bash "${WORK}/check_req.sh" "$SETIP_SH" "${WORK}/statexp" 2>/dev/null; then
    fail "过期 manifest 在未放行时应被拒绝"
else
    pass "过期 manifest 默认被拒绝"
fi
if SETIP_ALLOW_UNSIGNED_DATA=1 SETIP_ALLOW_STALE_MANIFEST=1 SETIP_LIB_ONLY=1 \
    bash "${WORK}/check_req.sh" "$SETIP_SH" "${WORK}/statexp" 2>/dev/null; then
    pass "--allow-stale-manifest 可显式放行过期 manifest"
else
    fail "--allow-stale-manifest 未能放行过期 manifest"
fi



# ==================== 14. Ed25519 拒绝小阶公钥伪造 ====================
small_order_out="$(python3 - "$REPO_ROOT" <<'PY'
import importlib.util, sys
from pathlib import Path
repo = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("setip_engine_t", repo / "src" / "engine.py")
eng = importlib.util.module_from_spec(spec)
spec.loader.exec_module(eng)
identity = bytes([1] + [0] * 31)
s = 1
r = eng._ed_point_mul(s, eng._ED_B)
forged = eng._ed_point_compress(r) + s.to_bytes(32, "little")
print("ACCEPTED" if eng.ed25519_verify(identity, b"anything", forged) else "REJECTED")
PY
)"
assert_eq "Ed25519 拒绝 identity 公钥伪造签名" "$small_order_out" "REJECTED"

# ==================== 15. 日志截断保留 inode 与权限 ====================
LOG_T="${WORK}/trunc.log"
: > "$LOG_T"
i=0
while [ "$i" -lt 600 ]; do
    printf 'line_%d\n' "$i" >> "$LOG_T"
    i=$((i + 1))
done
chmod 0644 "$LOG_T"
_inode_before="$(stat -c '%i' "$LOG_T" 2>/dev/null || stat -f '%i' "$LOG_T" 2>/dev/null)"
_truncate_log_file "$LOG_T" 500
_lines_after="$(wc -l < "$LOG_T" | tr -d ' ')"
_inode_after="$(stat -c '%i' "$LOG_T" 2>/dev/null || stat -f '%i' "$LOG_T" 2>/dev/null)"
_mode_after="$(stat -c '%a' "$LOG_T" 2>/dev/null || stat -f '%Lp' "$LOG_T" 2>/dev/null)"
assert_eq "日志截断后保留 500 行" "$_lines_after" "500"
assert_eq "日志截断保留原 inode（并发追加不丢）" "$_inode_after" "$_inode_before"
assert_eq "日志截断保留原权限" "$_mode_after" "644"

# ==================== 16. 取锁只收紧「自己创建」的状态目录 ====================
_probe_dir="${WORK}/chmodprobe"
mkdir -p "$_probe_dir"
chmod 0700 "$_probe_dir" 2>/dev/null
_chmod_works=0
[ "$(stat -c '%a' "$_probe_dir" 2>/dev/null || stat -f '%Lp' "$_probe_dir" 2>/dev/null)" = "700" ] && _chmod_works=1

# 16a 已存在的 0755 目录不得被悄悄收紧
EXIST_DIR="${WORK}/lockdir_existing"
mkdir -p "$EXIST_DIR"
chmod 0755 "$EXIST_DIR"
SETIP_DIR="$EXIST_DIR"
LOCK_FILE="${EXIST_DIR}/.setip.lock"
if _acquire_setip_lock 2>/dev/null; then
    _release_setip_lock
    if [ "$_chmod_works" -eq 1 ]; then
        _mode="$(stat -c '%a' "$EXIST_DIR" 2>/dev/null || stat -f '%Lp' "$EXIST_DIR" 2>/dev/null)"
        assert_eq "取锁不改动已存在状态目录的权限" "$_mode" "755"
    else
        pass "取锁不改动已存在状态目录的权限（当前文件系统不支持 chmod，已跳过）"
    fi
else
    fail "取锁失败，无法验证既有目录权限"
fi

# 16b 自己新建的目录应收紧到 700
NEW_DIR="${WORK}/lockdir_new/geoip"
SETIP_DIR="$NEW_DIR"
LOCK_FILE="${NEW_DIR}/.setip.lock"
if _acquire_setip_lock 2>/dev/null; then
    _release_setip_lock
    if [ "$_chmod_works" -eq 1 ]; then
        _mode2="$(stat -c '%a' "$NEW_DIR" 2>/dev/null || stat -f '%Lp' "$NEW_DIR" 2>/dev/null)"
        assert_eq "取锁新建状态目录权限为 700" "$_mode2" "700"
    else
        pass "取锁新建状态目录权限为 700（当前文件系统不支持 chmod，已跳过）"
    fi
else
    fail "取锁失败，无法验证新建目录权限"
fi

# ==================== 17. 地区码顺序不影响幂等判定 ====================
if _codes_equal "gx,hb" "hb,gx"; then
    pass "地区码顺序不同视为同一规则（幂等）"
else
    fail "地区码顺序不同被误判为冲突"
fi
_codes_equal "gx,hb" "gx" && fail "不同地区集合应判为不等" || pass "不同地区集合判为不等"

# ==================== 18. 构建期函数重名检查覆盖多种写法 ====================
func_check_out="$(python3 - "$REPO_ROOT" <<'PY'
import importlib.util, sys
from pathlib import Path
repo = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("setip_build_t", repo / "scripts" / "build.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cases = {
    "plain": "foo() {\n  :\n}\n",
    "function_kw": "function foo() {\n  :\n}\n",
    "function_kw_noparen": "function foo {\n  :\n}\n",
    "indented": "    foo() {\n  :\n}\n",
    "brace_next_line": "foo()\n{\n  :\n}\n",
    "same_line_body": "foo() { :; }\n",
}
ok = 0
for name, text in cases.items():
    try:
        mod.verify_unique_bash_functions([("a.sh", text), ("b.sh", text)])
    except ValueError:
        ok += 1
# 不应误报：awk 的 END 块
try:
    mod.verify_unique_bash_functions([("a.sh", "END {\n  print 1\n}\n"), ("b.sh", "END {\n  print 2\n}\n")])
    fp = "no"
except ValueError:
    fp = "yes"
print(f"detected={ok}/{len(cases)} false_positive={fp}")
PY
)"
assert_eq "构建期函数重名检查覆盖 6 种写法且不误报 awk END" "$func_check_out" "detected=6/6 false_positive=no"

# ==================== 19. 空的未确认标记应被清理而不是永久阻断 ====================
FW_UNCONFIRMED_FILE="${WORK}/.fw_unconfirmed_empty"
printf '\n' > "$FW_UNCONFIRMED_FILE"
SETIP_FORCE=0
if _is_fw_blocked_by_unconfirmed; then
    fail "空未确认标记导致永久阻断"
else
    pass "空未确认标记不阻断"
fi
[ ! -f "$FW_UNCONFIRMED_FILE" ] && pass "空未确认标记被自动清理" || fail "空未确认标记未被清理"
printf 'deadbeef\n' > "$FW_UNCONFIRMED_FILE"
_is_fw_blocked_by_unconfirmed && pass "非空未确认标记仍阻断" || fail "非空未确认标记应阻断"
rm -f "$FW_UNCONFIRMED_FILE"

# ==================== 20. 破坏性路径归一化与符号链接 ====================
for bypass in "//etc/nginx" "/etc/nginx//conf.d" "/var/www/html"; do
    if _destructive_target_reason "$bypass" >/dev/null; then
        pass "拒绝归一化/前缀绕过: ${bypass}"
    else
        fail "未拦住路径绕过: ${bypass}"
    fi
done
# 符号链接解析：用 realpath 桩验证「解析后的真实路径」也参与判定
# （Windows 的 realpath 会给出 C:/... 形式，直接建链接测试不可移植）
realpath() { printf '/etc/nginx\n'; }
if _destructive_target_reason "${WORK}/link-to-etc" >/dev/null; then
    pass "拒绝符号链接解析后指向系统目录的路径"
else
    fail "符号链接解析后的系统路径未被拦截"
fi
unset -f realpath
_destructive_target_reason "/data/geoip" >/dev/null && fail "/data/geoip 不应被拒绝" || pass "/data/geoip 仍允许"

# ==================== 21. v2.5.4: APPLIED_DATA_TS 防环境注入 & 探活不传 PREV_MANIFEST_TS ====================
_inj_ts="$(APPLIED_DATA_TS="2000-01-01T00:00:00Z" SETIP_LIB_ONLY=1 bash -c 'source "$1"; printf "%s" "$APPLIED_DATA_TS"' _ "$SETIP_SH")"
assert_eq "环境变量 APPLIED_DATA_TS 启动时被清空（防注入）" "$_inj_ts" ""

SEEN_PROBE_TS_FILE="${WORK}/seen_probe_ts"
rm -f "$SEEN_PROBE_TS_FILE"
_probe_ts_check() {
    local _p_out=""
    APPLIED_DATA_TS="2099-01-01T00:00:00Z"
    _run_curl_no_lock() {
        local url="" out="" prev="" a=""
        for a in "$@"; do
            [ "$prev" = "-o" ] && out="$a"
            [[ "$a" == https://* ]] && url="$a"
            prev="$a"
        done
        [[ "$url" == https://primary.invalid/* ]] && return 22
        case "$url" in
            */manifest.json) cp "$FIX/manifest.json" "$out" ;;
            */manifest.json.sig) cp "$FIX/manifest.json.sig" "$out" ;;
            *) cp "$FIX/china.txt" "$out" ;;
        esac
        return 0
    }
    _validate_ip_dataset_dir() {
        printf '%s' "${_VALIDATE_PREV_MANIFEST_TS:-}" > "$SEEN_PROBE_TS_FILE"
        return 0
    }
    SETIP_BASE_URL_MIRRORS="https://primary.invalid/data https://mirror.invalid/data"
    _p_out="$(_probe_base_url_mirror "https://primary.invalid/data" "${WORK}/probe_ts")"
    [ "$_p_out" = "https://mirror.invalid/data" ]
}
if (_probe_ts_check); then
    pass "存在 APPLIED_DATA_TS 时探活仍能切换镜像"
else
    fail "存在 APPLIED_DATA_TS 时探活未能切换镜像"
fi
assert_eq "探活不传 _VALIDATE_PREV_MANIFEST_TS" "$(cat "$SEEN_PROBE_TS_FILE" 2>/dev/null)" ""

# ==================== 22. v2.5.4: PF 备份 cp 失败立即中止且绝不删除原有规则文件 ====================
_pf_bak_fail_test() {
    local d="${WORK}/pf_bak_fail"
    mkdir -p "$d"
    PF_NFT="${d}/pf-rules.nft"
    PF_DNS_STATE="${d}/pf-dns.json"
    printf 'good-existing-pf-rules\n' > "$PF_NFT"
    printf '{"a":"1.2.3.4"}\n' > "$PF_DNS_STATE"
    local new_nft="${d}/new.nft" new_dns="${d}/new.json"
    printf 'table ip setip_forward {}\n' > "$new_nft"
    printf '{"a":"5.6.7.8"}\n' > "$new_dns"
    _wrap_nft_atomic_table() { cp "$3" "$4"; }
    _nft_table_exists() { return 1; }
    _run_no_lock_fd() { [ "${1:-}" = "iptables" ] && [ "${2:-}" = "-C" ] && return 1; return 0; }
    _CP_FAIL=1
    _apply_pf_nft_payload "$d" "$new_nft" "$new_dns" 0 >/dev/null 2>&1
    local rc=$?
    _CP_FAIL=0
    [ "$rc" -ne 0 ] || return 1
    [ -f "$PF_NFT" ] && grep -qx 'good-existing-pf-rules' "$PF_NFT" || return 2
    [ -f "$PF_DNS_STATE" ] && grep -qx '{"a":"1.2.3.4"}' "$PF_DNS_STATE" || return 3
    return 0
}
if (_pf_bak_fail_test); then
    pass "PF 备份 cp 失败立即中止并完整保留原有 PF_NFT 与 PF_DNS_STATE"
else
    fail "PF 备份 cp 失败时误删或破坏了原有 PF 文件"
fi

# ==================== 23. v2.5.5: 原子写拒绝目录目标 ====================
_atomic_dir_t="${WORK}/atomic_is_dir"
mkdir -p "$_atomic_dir_t"
printf 'hello\n' > "${WORK}/atomic_src.txt"
if _atomic_install_file "${WORK}/atomic_src.txt" "$_atomic_dir_t" 0644 >/dev/null 2>&1; then
    fail "_atomic_install_file 目标为目录时应返回非零"
else
    pass "_atomic_install_file 目标为目录时安全拒绝"
fi
[ -z "$(ls -A "$_atomic_dir_t" 2>/dev/null)" ] && pass "_atomic_install_file 未向目录内残留临时文件" || fail "_atomic_install_file 向目录内写入了文件"

# ==================== 24. v2.5.5: 配置标量语义校验 & save_config 特殊字符往返 ====================
_bad_enum_conf="${WORK}/bad_enum.conf"
printf 'ENABLE_FW="maybe"\n' > "$_bad_enum_conf"
if _source_conf_file_safe "$_bad_enum_conf" >/dev/null 2>&1; then
    fail 'ENABLE_FW="maybe" 应被标量语义校验拒绝'
else
    pass 'ENABLE_FW="maybe" 被标量语义校验拒绝'
fi

_rt_conf_dir="${WORK}/rt_conf"
mkdir -p "$_rt_conf_dir"
_rt_special_test() {
    SETIP_DIR="$_rt_conf_dir"
    CONF_FILE="${_rt_conf_dir}/geoip.conf"
    _reset_config_defaults
    PROXY=$'http://user:p$(1)`a\tb@127.0.0.1:8080'
    save_config >/dev/null 2>&1 || return 1
    PROXY=""
    _source_conf_file_safe "$CONF_FILE" || return 2
    [ "$PROXY" = $'http://user:p$(1)`a\tb@127.0.0.1:8080' ]
}
if (_rt_special_test); then
    pass 'save_config 与加载器支持含 $(/反引号/tab 的 PROXY 密码安全往返无自锁'
else
    fail 'save_config 含特殊字符往返失败或自锁'
fi
_raw_inj_conf="${WORK}/raw_inj.conf"
printf 'PROXY="$(id)"\n' > "$_raw_inj_conf"
if _source_conf_file_safe "$_raw_inj_conf" >/dev/null 2>&1; then
    fail '手工未转义注入 PROXY="$(id)" 应继续被拒绝'
else
    pass '手工未转义注入 PROXY="$(id)" 仍被拒绝'
fi

# ==================== 25. v2.5.5: NPM restore 符号链接防护 & clean-includes 非法目标报错 ====================
_npm_sym_out="${WORK}/npm_sym_out"
_npm_sym_bak="${WORK}/npm_sym_bak"
_npm_sym_victim="${WORK}/npm_sym_victim.txt"
mkdir -p "$_npm_sym_out" "$_npm_sym_bak"
printf 'original-victim\n' > "$_npm_sym_victim"
printf '# Generated by setip\nallow 1.2.3.0/24;\ndeny all;\n' > "${_npm_sym_bak}/gx.conf"
ln -s "$_npm_sym_victim" "${_npm_sym_out}/gx.conf"
if _restore_npm_backup "$_npm_sym_out" "$_npm_sym_bak" >/dev/null 2>&1; then
    fail "_restore_npm_backup 应拒绝覆盖符号链接目标"
else
    pass "_restore_npm_backup 安全拒绝符号链接目标"
fi
assert_eq "符号链接指向的目标文件未被覆写" "$(cat "$_npm_sym_victim")" "original-victim"

if clean_npm_geoip_includes "../bad/target" >/dev/null 2>&1; then
    fail "clean_npm_geoip_includes 遇到非法目标名应返回非零"
else
    pass "clean_npm_geoip_includes 遇到非法目标名诚实返回非零"
fi

# ==================== 26. v2.5.5: PF 失败回滚清理 sysctl/compat 副作用 ====================
_pf_side_effect_rb_test() {
    local d="${WORK}/pf_se_rb"
    mkdir -p "$d"
    PF_NFT="${d}/pf-rules.nft"
    PF_DNS_STATE="${d}/pf-dns.json"
    local new_nft="${d}/new.nft" new_dns="${d}/new.json"
    printf 'table ip setip_forward {}\n' > "$new_nft"
    printf '{"a":"5.6.7.8"}\n' > "$new_dns"
    local se_log="${d}/se.log"
    _wrap_nft_atomic_table() { cp "$3" "$4"; }
    _nft_table_exists() { return 1; }
    _run_no_lock_fd() { [ "${1:-}" = "iptables" ] && [ "${2:-}" = "-C" ] && return 1; return 0; }
    sync_forward_sysctl() { printf 'sysctl:%s\n' "$1" >> "$se_log"; return 0; }
    sync_pf_forward_compat() { printf 'compat:%s\n' "$1" >> "$se_log"; return 0; }
    sync_systemd() { return 1; }
    _apply_pf_nft_payload "$d" "$new_nft" "$new_dns" 1 >/dev/null 2>&1 && return 1
    grep -qx 'compat:0' "$se_log" && grep -qx 'sysctl:0' "$se_log"
}
if (_pf_side_effect_rb_test); then
    pass "PF 失败回滚同步清理已执行的 sysctl 与 compat 副作用"
else
    fail "PF 失败回滚未清理 sysctl 或 compat 副作用"
fi

# ==================== 27. v2.5.5: self-update --rollback 拒绝受保护路径 ====================
_rb_guard_test() {
    SETIP_BIN_PATH="/etc/nginx/nginx.conf"
    PREV_BIN_FILE="${WORK}/prev_setip.sh"
    cp "$SETIP_SH" "$PREV_BIN_FILE"
    self_update --rollback >/dev/null 2>&1
}
if (_rb_guard_test); then
    fail "self-update --rollback 应拒绝覆写 /etc/nginx/nginx.conf"
else
    pass "self-update --rollback 拒绝受保护目标路径"
fi

# ==================== 28. v2.5.6: EXTRA_ALLOW/CRON_SCHEDULE 语义校验 + 报错定位 + pf add 幂等保备注 ====================
_bad_extra_conf="${WORK}/bad_extra.conf"
printf 'EXTRA_ALLOW="not-an-ip"\n' > "$_bad_extra_conf"
CONFIG_LOAD_ERR=""
if _source_conf_file_safe "$_bad_extra_conf" >/dev/null 2>&1; then
    fail 'EXTRA_ALLOW="not-an-ip" 应在加载期被语义校验拒绝'
else
    pass 'EXTRA_ALLOW="not-an-ip" 在加载期被语义校验拒绝'
fi
[[ "$CONFIG_LOAD_ERR" == *EXTRA_ALLOW* ]] && pass "配置校验失败在 CONFIG_LOAD_ERR 中明确指出出错键名 EXTRA_ALLOW" || fail "CONFIG_LOAD_ERR 未指出出错键名: ${CONFIG_LOAD_ERR}"

_bad_cron_conf="${WORK}/bad_cron.conf"
printf 'ENABLE_CRON="yes"\nCRON_SCHEDULE="99 99 99 99 99"\n' > "$_bad_cron_conf"
CONFIG_LOAD_ERR=""
if _source_conf_file_safe "$_bad_cron_conf" >/dev/null 2>&1; then
    fail '非法 CRON_SCHEDULE 应在加载期被拒绝'
else
    pass '非法 CRON_SCHEDULE 在加载期被拒绝'
fi

_pf_idemp_dir="${WORK}/pf_idemp"
mkdir -p "$_pf_idemp_dir"
_pf_idemp_test() {
    export SETIP_DIR="$_pf_idemp_dir"
    export SETIP_NO_ROOT_CHECK=1
    export SETIP_SKIP_DEPS=1
    "$SETIP_SH" pf add 19291 198.51.100.10 80 --label my_custom --geoip gx --no-probe </dev/null >/dev/null || return 1
    # 同地区重复执行且不传 --label：必须成功，且保留原备注 my_custom
    local out_json=""
    out_json="$("$SETIP_SH" pf add 19291 198.51.100.10 80 --geoip gx --no-probe --json </dev/null 2>/dev/null)" || return 2
    [[ "$out_json" == *'"ok": true'* ]] || return 3
    [[ "$out_json" == *'"label": "my_custom"'* ]] || return 4
    [[ "$out_json" == *'"changed": false'* ]] || return 5
    grep -q 'my_custom' "${_pf_idemp_dir}/geoip.conf" || return 6
    return 0
}
if (_pf_idemp_test); then
    pass "pf add --geoip 同地区幂等成功，且未传 --label 时完整保留原有自定义备注"
else
    fail "pf add --geoip 同地区幂等失败或误覆盖了原备注"
fi

# ==================== 29. v2.5.7: load_config_readonly 保留键名定位 & deploy_npm_confs 拒绝空目录 ====================
_ro_bad_conf="${WORK}/ro_bad.conf"
printf 'ENABLE_FW="maybe"\n' > "$_ro_bad_conf"
_ro_err_out="$(SETIP_NO_ROOT_CHECK=1 bash -c 'SETIP_LIB_ONLY=1 source "$1"; CONF_FILE="$2"; load_config_readonly >/dev/null 2>&1 || true; printf "%s" "$CONFIG_LOAD_ERR"' _ "$SETIP_SH" "$_ro_bad_conf")"
[[ "$_ro_err_out" == *ENABLE_FW* ]] && pass "load_config_readonly 保留具体出错键名 ENABLE_FW" || fail "load_config_readonly 覆盖了出错键名: ${_ro_err_out}"

_empty_gen_test() {
    local d="${WORK}/empty_gen_guard"
    mkdir -p "${d}/gen" "${d}/out" "${d}/bak"
    printf '# Generated by setip\nallow 1.2.3.0/24;\ndeny all;\n' > "${d}/out/gx.conf"
    NPM_RUNTIME="native"
    NPM_OUT_DIR="${d}/out"
    _has_live_npm_or_nginx_runtime_for() { return 0; }
    deploy_npm_confs "${d}/gen" "${d}/bak" >/dev/null 2>&1 && return 1
    [ -f "${d}/out/gx.conf" ]
}
if (_empty_gen_test); then
    pass "deploy_npm_confs 收到非预期空 gen_npm 目录时拒绝清空现有规则"
else
    fail "deploy_npm_confs 收到空目录时未拒绝或误删了规则"
fi

echo
echo "回归测试: ${PASS_CNT} 通过, ${FAIL_CNT} 失败"
[ "$FAIL_CNT" -eq 0 ]
