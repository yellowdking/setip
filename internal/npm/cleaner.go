package npm

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/region"
	"github.com/yellowdking/setip/internal/state"
)

// CleanResult reports which site configs and NPM SQLite rows had includes stripped.
type CleanResult struct {
	CleanedFiles  []string `json:"cleaned_files,omitempty"`
	CleanedDBRows int      `json:"cleaned_db_rows"`
	RemovedConfs  []string `json:"removed_confs,omitempty"`
}

// NativeInstance represents a verified running native Nginx/OpenResty master process.
type NativeInstance struct {
	Bin    string
	Conf   string
	Prefix string
	PID    int
}

// ResolveNativeInstance locates a running native nginx master process matching outDir.
// Returns an error if no matching running master process is found.
func ResolveNativeInstance(ctx context.Context, outDir string) (NativeInstance, error) {
	instances := discoverRunningNginxMasters()
	if len(instances) == 0 {
		return NativeInstance{}, fmt.Errorf("未检测到运行中的本机 Nginx 主进程")
	}
	wantBT := strings.HasPrefix(outDir, "/www/server/")
	want1Panel := strings.HasPrefix(outDir, "/opt/1panel/")

	for _, inst := range instances {
		if wantBT && strings.Contains(inst.Bin, "/www/server/") {
			return inst, nil
		}
		if want1Panel && (strings.Contains(inst.Bin, "openresty") || strings.Contains(inst.Conf, "/opt/1panel/") || strings.Contains(inst.Prefix, "/opt/1panel/")) {
			return inst, nil
		}
	}
	if wantBT {
		return NativeInstance{}, fmt.Errorf("out_dir 指向宝塔目录 (%s)，但未找到运行中的宝塔 Nginx 实例", outDir)
	}
	if want1Panel {
		return NativeInstance{}, fmt.Errorf("out_dir 指向 1Panel 目录 (%s)，但未找到运行中的 OpenResty 实例", outDir)
	}
	if len(instances) == 1 {
		return instances[0], nil
	}
	// Multiple instances: prefer standard /usr/sbin/nginx or /usr/bin/nginx
	for _, inst := range instances {
		if inst.Bin == "/usr/sbin/nginx" || inst.Bin == "/usr/bin/nginx" {
			return inst, nil
		}
	}
	return NativeInstance{}, fmt.Errorf("检测到多个运行中的本机 Nginx 实例且无法按 out_dir (%s) 唯一定位", outDir)
}

func discoverRunningNginxMasters() []NativeInstance {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var out []NativeInstance
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid <= 0 {
			continue
		}
		raw, err := os.ReadFile(filepath.Join("/proc", e.Name(), "cmdline"))
		if err != nil || len(raw) == 0 {
			continue
		}
		cmd := strings.TrimRight(strings.ReplaceAll(string(raw), "\x00", " "), " ")
		if !strings.HasPrefix(cmd, "nginx: master process ") {
			continue
		}
		rest := strings.TrimSpace(strings.TrimPrefix(cmd, "nginx: master process "))
		fields := strings.Fields(rest)
		if len(fields) == 0 {
			continue
		}
		bin := fields[0]
		if !filepath.IsAbs(bin) {
			if exe, err := os.Readlink(filepath.Join("/proc", e.Name(), "exe")); err == nil && exe != "" {
				bin = strings.TrimSuffix(exe, " (deleted)")
			} else if p, err := exec.LookPath(bin); err == nil {
				bin = p
			}
		}
		inst := NativeInstance{Bin: bin, PID: pid}
		for i := 1; i < len(fields); i++ {
			switch fields[i] {
			case "-c":
				if i+1 < len(fields) {
					inst.Conf = fields[i+1]
					i++
				}
			case "-p":
				if i+1 < len(fields) {
					inst.Prefix = fields[i+1]
					i++
				}
			}
		}
		out = append(out, inst)
	}
	return out
}

func (n NativeInstance) baseArgs() []string {
	var args []string
	if n.Prefix != "" {
		args = append(args, "-p", n.Prefix)
	}
	if n.Conf != "" {
		args = append(args, "-c", n.Conf)
	}
	return args
}

// FindNPMDataDir verifies whether dirname(outDir) is an actual NPM data directory.
func FindNPMDataDir(outDir string) string {
	parent := filepath.Dir(filepath.Clean(outDir))
	if parent == "" || parent == "/" || parent == "." {
		return ""
	}
	if fi, err := os.Stat(filepath.Join(parent, "nginx", "proxy_host")); err == nil && fi.IsDir() {
		return parent
	}
	if fi, err := os.Stat(filepath.Join(parent, "database.sqlite")); err == nil && !fi.IsDir() {
		return parent
	}
	return ""
}

// collectSiteConfFiles returns instance-scoped Nginx site .conf files to scan for includes.
func collectSiteConfFiles(rt string, outDir string, nativeInst *NativeInstance) []string {
	var dirs []string
	if dataDir := FindNPMDataDir(outDir); dataDir != "" {
		for _, sub := range []string{"proxy_host", "redirection_host", "dead_host", "stream", "custom"} {
			dirs = append(dirs, filepath.Join(dataDir, "nginx", sub))
		}
	} else if rt == "native" && nativeInst != nil {
		if nativeInst.Conf != "" {
			confDir := filepath.Dir(nativeInst.Conf)
			dirs = append(dirs,
				filepath.Join(confDir, "conf.d"),
				filepath.Join(confDir, "sites-enabled"),
				filepath.Join(confDir, "vhost"),
			)
		} else if nativeInst.Prefix != "" {
			dirs = append(dirs,
				filepath.Join(nativeInst.Prefix, "conf.d"),
				filepath.Join(nativeInst.Prefix, "conf", "vhost"),
			)
		} else {
			dirs = append(dirs, "/etc/nginx/conf.d", "/etc/nginx/sites-enabled")
		}
	}

	seen := map[string]bool{}
	var files []string
	for _, d := range dirs {
		entries, err := os.ReadDir(d)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".conf") {
				continue
			}
			full := filepath.Join(d, e.Name())
			// Resolve symlink target so we never break symlinks into regular copies
			target := full
			if resolved, err := filepath.EvalSymlinks(full); err == nil {
				target = resolved
			}
			if seen[target] {
				continue
			}
			fi, err := os.Lstat(target)
			if err != nil || !fi.Mode().IsRegular() {
				continue
			}
			seen[target] = true
			files = append(files, target)
		}
	}
	return files
}

type fileBackup struct {
	path string
	orig []byte
	mode os.FileMode
}

type dbRowChange struct {
	Table  string `json:"table"`
	ID     int64  `json:"id"`
	OldVal string `json:"old_val"`
	NewVal string `json:"new_val"`
}

// RemoveCustomGroupConfs safely removes custom group .conf files using the exact transactional order:
// 1. Guard against deleting preset files (china, cn, 34 provinces).
// 2. Strip matching include statements from site .conf files + NPM SQLite DB (row-level CAS).
// 3. Validate (nginx -t) & reload Nginx.
// 4. Delete managed custom .conf files ONLY after reload succeeds.
// On any error, roll back site files, DB rows, and any deleted .conf files.
func RemoveCustomGroupConfs(ctx context.Context, cfg *config.Config, groupNames []string) (CleanResult, error) {
	var res CleanResult
	if len(groupNames) == 0 {
		return res, nil
	}
	if reason := state.DestructiveTargetReason(cfg.NPM.OutDir); reason != "" {
		return res, fmt.Errorf("NPM_OUT_DIR 路径不安全 (%s): %s", cfg.NPM.OutDir, reason)
	}

	targets := map[string]bool{}
	var confPaths []string
	for _, raw := range groupNames {
		stem := strings.TrimSuffix(strings.TrimSpace(raw), ".conf")
		if stem == "" {
			continue
		}
		if region.IsReservedNPMName(stem) {
			return res, fmt.Errorf("拒绝删除预设地区规则文件: %s.conf", stem)
		}
		fname := stem + ".conf"
		targets[fname] = true
		p := filepath.Join(cfg.NPM.OutDir, fname)
		if fi, err := os.Lstat(p); err == nil && fi.Mode().IsRegular() {
			if !IsManagedConf(p) {
				return res, fmt.Errorf("拒绝删除非 setip 受管文件: %s", p)
			}
			confPaths = append(confPaths, p)
		}
	}
	if len(targets) == 0 {
		return res, nil
	}

	rt, ct, nativeInst, err := ResolveRuntimeInstance(ctx, cfg)
	if err != nil {
		return res, err
	}

	validDirs := map[string]bool{}
	if p := strings.TrimRight(strings.TrimSpace(cfg.NPM.IncludePrefix), "/"); p != "" {
		validDirs[p] = true
	}
	if p := strings.TrimRight(strings.TrimSpace(cfg.NPM.OutDir), "/"); p != "" {
		validDirs[p] = true
	}

	// Step 1: Strip includes from instance-scoped site .conf files
	var backups []fileBackup
	siteFiles := collectSiteConfFiles(rt, cfg.NPM.OutDir, nativeInst)
	for _, sf := range siteFiles {
		fi, err := os.Stat(sf)
		if err != nil {
			continue
		}
		raw, err := os.ReadFile(sf)
		if err != nil {
			continue
		}
		cleaned, matches := StripIncludes(string(raw), validDirs, targets)
		if len(matches) == 0 {
			continue
		}
		backups = append(backups, fileBackup{path: sf, orig: raw, mode: fi.Mode().Perm()})
		if err := writePreservingMeta(sf, []byte(cleaned), fi); err != nil {
			rollbackSiteFiles(backups)
			return res, fmt.Errorf("清理站点配置 %s 失败（已回滚）: %w", sf, err)
		}
		res.CleanedFiles = append(res.CleanedFiles, sf)
	}

	// Step 2: Strip includes from NPM SQLite DB (row-level CAS, never whole-DB restore)
	var dbPath string
	var dbChanges []dbRowChange
	if dataDir := FindNPMDataDir(cfg.NPM.OutDir); dataDir != "" {
		cand := filepath.Join(dataDir, "database.sqlite")
		if fi, err := os.Stat(cand); err == nil && !fi.IsDir() {
			dbPath = cand
			changes, err := stripIncludesInNPMDB(ctx, dbPath, validDirs, targets)
			if err != nil {
				rollbackSiteFiles(backups)
				return res, fmt.Errorf("清理 NPM 数据库引用失败（已回滚）: %w", err)
			}
			dbChanges = changes
			res.CleanedDBRows = len(changes)
		}
	}

	rollbackAll := func() {
		rollbackSiteFiles(backups)
		if dbPath != "" && len(dbChanges) > 0 {
			_ = rollbackNPMDBRows(ctx, dbPath, dbChanges)
		}
	}

	// Step 3: nginx -t -> reload (only if we modified site configs or DB or are about to delete active confs)
	if len(backups) > 0 || len(dbChanges) > 0 || len(confPaths) > 0 {
		if err := testAndReloadNginxInst(ctx, rt, ct, nativeInst, cfg.NPM.IncludePrefix); err != nil {
			rollbackAll()
			return res, fmt.Errorf("清理引用后 Nginx 校验/重载失败（已回滚）: %w", err)
		}
	}

	// Step 4: Only AFTER reload succeeds, delete managed custom .conf files
	var removedBackups []fileBackup
	for _, cp := range confPaths {
		fi, err := os.Stat(cp)
		if err != nil {
			continue
		}
		orig, err := os.ReadFile(cp)
		if err != nil {
			continue
		}
		if err := os.Remove(cp); err != nil {
			for _, rb := range removedBackups {
				_ = state.AtomicWriteFile(rb.path, rb.orig, rb.mode)
			}
			rollbackAll()
			return res, fmt.Errorf("删除规则文件 %s 失败（已回滚）: %w", cp, err)
		}
		removedBackups = append(removedBackups, fileBackup{path: cp, orig: orig, mode: fi.Mode().Perm()})
		res.RemovedConfs = append(res.RemovedConfs, filepath.Base(cp))
	}

	// Final sanity test after conf removal so no lingering reference can break next nginx restart
	if len(removedBackups) > 0 {
		if err := testNginxInst(ctx, rt, ct, nativeInst); err != nil {
			for _, rb := range removedBackups {
				_ = state.AtomicWriteFile(rb.path, rb.orig, rb.mode)
			}
			rollbackAll()
			_ = testAndReloadNginxInst(ctx, rt, ct, nativeInst, cfg.NPM.IncludePrefix)
			return res, fmt.Errorf("删除规则文件后仍有未识别引用导致 nginx -t 失败（已完整回滚）: %w", err)
		}
	}
	return res, nil
}

func rollbackSiteFiles(backups []fileBackup) {
	for _, b := range backups {
		_ = state.AtomicWriteFile(b.path, b.orig, b.mode)
	}
}

func writePreservingMeta(path string, data []byte, fi os.FileInfo) error {
	if err := state.AtomicWriteFile(path, data, fi.Mode().Perm()); err != nil {
		return err
	}
	preserveOwner(path, fi)
	return nil
}

var lookPathForNPMDB = exec.LookPath

// stripIncludesInNPMDB uses python3's built-in sqlite3 module with row-level CAS to clean advanced_config.
func stripIncludesInNPMDB(ctx context.Context, dbPath string, validDirs, targets map[string]bool) ([]dbRowChange, error) {
	py, err := lookPathForNPMDB("python3")
	if err != nil {
		return nil, fmt.Errorf("检测到 NPM 数据库 %s，但系统缺少 python3，无法安全清理数据库中的 include 引用，已中止删除以防配置复活", dbPath)
	}
	// First read candidate rows with python3 sqlite3 (read-only), strip in Go with our exact lexer, then CAS-update.
	readScript := `
import json, sqlite3, sys
conn = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True, timeout=5.0)
cur = conn.cursor()
out = []
for tbl in ("proxy_host", "redirection_host", "dead_host", "stream"):
    try:
        cur.execute(f"SELECT id, advanced_config FROM {tbl} WHERE advanced_config IS NOT NULL AND advanced_config != ''")
        for row in cur.fetchall():
            out.append({"table": tbl, "id": row[0], "val": row[1]})
    except sqlite3.OperationalError:
        pass
conn.close()
print(json.dumps(out))
`
	rawOut, err := exec.CommandContext(ctx, py, "-c", readScript, dbPath).CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("读取 NPM SQLite 失败: %s", strings.TrimSpace(string(rawOut)))
	}
	var rows []struct {
		Table string `json:"table"`
		ID    int64  `json:"id"`
		Val   string `json:"val"`
	}
	if err := json.Unmarshal(rawOut, &rows); err != nil {
		return nil, err
	}

	var changes []dbRowChange
	for _, r := range rows {
		cleaned, matches := StripIncludes(r.Val, validDirs, targets)
		if len(matches) == 0 {
			continue
		}
		changes = append(changes, dbRowChange{
			Table:  r.Table,
			ID:     r.ID,
			OldVal: r.Val,
			NewVal: cleaned,
		})
	}
	if len(changes) == 0 {
		return nil, nil
	}
	if err := applyNPMDBChanges(ctx, py, dbPath, changes, false); err != nil {
		return nil, err
	}
	return changes, nil
}

func rollbackNPMDBRows(ctx context.Context, dbPath string, changes []dbRowChange) error {
	py, err := lookPathForNPMDB("python3")
	if err != nil {
		return err
	}
	return applyNPMDBChanges(ctx, py, dbPath, changes, true)
}

func applyNPMDBChanges(ctx context.Context, py, dbPath string, changes []dbRowChange, revert bool) error {
	payload, err := json.Marshal(changes)
	if err != nil {
		return err
	}
	updateScript := `
import json, sqlite3, sys
db_path = sys.argv[1]
revert = sys.argv[2] == "1"
changes = json.loads(sys.stdin.read())
conn = sqlite3.connect(db_path, timeout=5.0)
cur = conn.cursor()
allowed = {"proxy_host", "redirection_host", "dead_host", "stream"}
try:
    cur.execute("BEGIN IMMEDIATE")
    for ch in changes:
        tbl = ch["table"]
        if tbl not in allowed:
            raise RuntimeError("disallowed table: " + tbl)
        if revert:
            cur.execute(f"UPDATE {tbl} SET advanced_config = ? WHERE id = ? AND advanced_config = ?", (ch["old_val"], ch["id"], ch["new_val"]))
        else:
            cur.execute(f"UPDATE {tbl} SET advanced_config = ? WHERE id = ? AND advanced_config = ?", (ch["new_val"], ch["id"], ch["old_val"]))
            if cur.rowcount != 1:
                raise RuntimeError(f"CAS conflict on {tbl} id={ch['id']}")
    conn.commit()
except Exception:
    conn.rollback()
    raise
finally:
    conn.close()
`
	flag := "0"
	if revert {
		flag = "1"
	}
	cmd := exec.CommandContext(ctx, py, "-c", updateScript, dbPath, flag)
	cmd.Stdin = strings.NewReader(string(payload))
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("NPM SQLite 更新失败: %s", strings.TrimSpace(string(out)))
	}
	return nil
}
