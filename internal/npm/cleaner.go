package npm

import (
	"bytes"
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

var discoverNginxMasters = discoverRunningNginxMasters

func pathWithinDir(child, dir string) bool {
	c := filepath.Clean(child)
	d := filepath.Clean(dir)
	if d == "" || d == "/" || d == "." {
		return false
	}
	rel, err := filepath.Rel(d, c)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

// ResolveNativeInstance locates a running native nginx master process matching outDir.
// Returns an error if no unique matching running master process is found.
func ResolveNativeInstance(ctx context.Context, outDir string) (NativeInstance, error) {
	instances := discoverNginxMasters()
	if len(instances) == 0 {
		return NativeInstance{}, fmt.Errorf("未检测到运行中的本机 Nginx 主进程")
	}
	cleanOut := filepath.Clean(outDir)
	wantBT := strings.HasPrefix(cleanOut, "/www/server/")
	want1Panel := strings.HasPrefix(cleanOut, "/opt/1panel/")

	var matched []NativeInstance
	for _, inst := range instances {
		switch {
		case wantBT:
			if strings.Contains(inst.Bin, "/www/server/") || strings.Contains(inst.Conf, "/www/server/") || strings.Contains(inst.Prefix, "/www/server/") {
				matched = append(matched, inst)
			}
		case want1Panel:
			if strings.Contains(inst.Bin, "openresty") || strings.Contains(inst.Conf, "/opt/1panel/") || strings.Contains(inst.Prefix, "/opt/1panel/") {
				matched = append(matched, inst)
			}
		default:
			if pathWithinDir(cleanOut, inst.Prefix) ||
				(inst.Conf != "" && pathWithinDir(cleanOut, filepath.Dir(inst.Conf))) ||
				(strings.HasPrefix(cleanOut, "/etc/nginx/") && (strings.HasPrefix(inst.Conf, "/etc/nginx/") || filepath.Clean(inst.Prefix) == "/etc/nginx")) {
				matched = append(matched, inst)
			}
		}
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	if len(matched) > 1 {
		return NativeInstance{}, fmt.Errorf("检测到 %d 个与 out_dir (%s) 匹配的本机 Nginx 实例，请改用更具体的配置路径", len(matched), outDir)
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
	return NativeInstance{}, fmt.Errorf("检测到 %d 个运行中的本机 Nginx 实例且无法与 out_dir (%s) 精确匹配", len(instances), outDir)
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
// Skips non-existent optional subdirectories and dangling symlinks; fails closed on real I/O or permission errors.
func collectSiteConfFiles(rt string, outDir string, nativeInst *NativeInstance) ([]string, error) {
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
			if os.IsNotExist(err) {
				continue
			}
			return nil, fmt.Errorf("扫描站点配置目录 %s 失败: %w", d, err)
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".conf") {
				continue
			}
			full := filepath.Join(d, e.Name())
			lfi, err := os.Lstat(full)
			if err != nil {
				if os.IsNotExist(err) {
					continue
				}
				return nil, fmt.Errorf("检查站点配置文件 %s 失败: %w", full, err)
			}
			target := full
			if lfi.Mode()&os.ModeSymlink != 0 {
				resolved, rErr := filepath.EvalSymlinks(full)
				if rErr != nil {
					if os.IsNotExist(rErr) {
						// Dangling symlink in sites-enabled; skip safely
						continue
					}
					return nil, fmt.Errorf("解析站点符号链接 %s 失败: %w", full, rErr)
				}
				tfi, sErr := os.Stat(resolved)
				if sErr != nil {
					if os.IsNotExist(sErr) {
						continue
					}
					return nil, fmt.Errorf("检查站点配置目标 %s 失败: %w", resolved, sErr)
				}
				if !tfi.Mode().IsRegular() {
					continue
				}
				target = resolved
			} else if !lfi.Mode().IsRegular() {
				continue
			}
			if seen[target] {
				continue
			}
			seen[target] = true
			files = append(files, target)
		}
	}
	return files, nil
}

type fileBackup struct {
	path       string
	orig       []byte
	mode       os.FileMode
	isSymlink  bool
	linkTarget string
}

type dbRowChange struct {
	Table  string `json:"table"`
	Column string `json:"column"`
	ID     int64  `json:"id"`
	OldVal string `json:"old_val"`
	NewVal string `json:"new_val"`
}

// RemoveCustomGroupConfs safely removes custom group .conf files using the exact transactional order:
// 1. Guard against deleting preset files (china, 31 provinces).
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
		if fi, err := os.Lstat(p); err == nil {
			if fi.Mode()&os.ModeSymlink != 0 {
				if !isStaleManagedSymlink(p) {
					return res, fmt.Errorf("拒绝删除非受管符号链接文件: %s", p)
				}
				confPaths = append(confPaths, p)
				continue
			}
			if !fi.Mode().IsRegular() {
				return res, fmt.Errorf("拒绝删除非常规文件: %s", p)
			}
			if !IsManagedConf(p) {
				return res, fmt.Errorf("拒绝删除非 setip 受管文件: %s", p)
			}
			confPaths = append(confPaths, p)
		} else if !os.IsNotExist(err) {
			return res, fmt.Errorf("检查规则文件 %s 失败: %w", p, err)
		}
	}
	if len(targets) == 0 {
		return res, nil
	}

	rt, ct, nativeInst, err := resolveRuntimeInst(ctx, cfg)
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

	// Step 1: Strip includes from instance-scoped site .conf files (fail-closed on read errors)
	var backups []fileBackup
	siteFiles, err := collectSiteConfFiles(rt, cfg.NPM.OutDir, nativeInst)
	if err != nil {
		return res, err
	}
	for _, sf := range siteFiles {
		fi, err := os.Stat(sf)
		if err != nil {
			if rbErr := rollbackSiteFiles(backups); rbErr != nil {
				return res, fmt.Errorf("读取站点文件 %s 失败 (%v)，且回滚失败: %v", sf, err, rbErr)
			}
			return res, fmt.Errorf("读取站点文件 %s 失败: %w", sf, err)
		}
		raw, err := os.ReadFile(sf)
		if err != nil {
			if rbErr := rollbackSiteFiles(backups); rbErr != nil {
				return res, fmt.Errorf("读取站点配置 %s 失败 (%v)，且回滚失败: %v", sf, err, rbErr)
			}
			return res, fmt.Errorf("读取站点配置 %s 失败: %w", sf, err)
		}
		cleaned, matches := StripIncludes(string(raw), validDirs, targets)
		if len(matches) == 0 {
			continue
		}
		backups = append(backups, fileBackup{path: sf, orig: raw, mode: fi.Mode().Perm()})
		if err := writePreservingMeta(sf, []byte(cleaned), fi); err != nil {
			if rbErr := rollbackSiteFiles(backups); rbErr != nil {
				return res, fmt.Errorf("清理站点配置 %s 失败 (%v)，且回滚失败: %v", sf, err, rbErr)
			}
			return res, fmt.Errorf("清理站点配置 %s 失败（已回滚）: %w", sf, err)
		}
		res.CleanedFiles = append(res.CleanedFiles, sf)
	}

	// Step 2: Strip includes from NPM SQLite DB (row-level CAS, fail-closed)
	var dbPath string
	var dbChanges []dbRowChange
	if dataDir := FindNPMDataDir(cfg.NPM.OutDir); dataDir != "" {
		cand := filepath.Join(dataDir, "database.sqlite")
		fi, err := os.Stat(cand)
		if err != nil && !os.IsNotExist(err) {
			if rbErr := rollbackSiteFiles(backups); rbErr != nil {
				return res, fmt.Errorf("检查 NPM 数据库 %s 失败 (%v)，且回滚失败: %v", cand, err, rbErr)
			}
			return res, fmt.Errorf("检查 NPM 数据库 %s 失败: %w", cand, err)
		}
		if err == nil && !fi.IsDir() {
			dbPath = cand
			changes, err := stripIncludesInNPMDB(ctx, dbPath, validDirs, targets)
			if err != nil {
				if rbErr := rollbackSiteFiles(backups); rbErr != nil {
					return res, fmt.Errorf("清理 NPM 数据库引用失败 (%v)，且站点配置回滚失败: %v", err, rbErr)
				}
				return res, fmt.Errorf("清理 NPM 数据库引用失败（已回滚）: %w", err)
			}
			dbChanges = changes
			res.CleanedDBRows = len(changes)
		}
	}

	rollbackAll := func() error {
		var errs []string
		if err := rollbackSiteFiles(backups); err != nil {
			errs = append(errs, err.Error())
		}
		if dbPath != "" && len(dbChanges) > 0 {
			if err := rollbackNPMDBRows(ctx, dbPath, dbChanges); err != nil {
				errs = append(errs, fmt.Sprintf("NPM 数据库回滚失败: %v", err))
			}
		}
		if len(errs) > 0 {
			return fmt.Errorf("%s", strings.Join(errs, "; "))
		}
		return nil
	}

	// Step 3: nginx -t -> reload (only if we modified site configs or DB or are about to delete active confs)
	if len(backups) > 0 || len(dbChanges) > 0 || len(confPaths) > 0 {
		if err := testAndReloadNginxInstFn(ctx, rt, ct, nativeInst, cfg.NPM.IncludePrefix); err != nil {
			if rbErr := rollbackAll(); rbErr != nil {
				return res, fmt.Errorf("清理引用后 Nginx 校验/重载失败 (%v)，且回滚失败: %v", err, rbErr)
			}
			return res, fmt.Errorf("清理引用后 Nginx 校验/重载失败（已回滚）: %w", err)
		}
	}

	// Step 4: Only AFTER reload succeeds, delete managed custom .conf files (or unlink stale symlinks only)
	rollbackRemoved := func(items []fileBackup) error {
		var errs []string
		for _, rb := range items {
			if rb.isSymlink {
				_ = os.Remove(rb.path)
				if err := os.Symlink(rb.linkTarget, rb.path); err != nil {
					errs = append(errs, fmt.Sprintf("恢复符号链接 %s 失败: %v", rb.path, err))
				}
				continue
			}
			if err := state.AtomicWriteFile(rb.path, rb.orig, rb.mode); err != nil {
				errs = append(errs, fmt.Sprintf("恢复 %s 失败: %v", rb.path, err))
			}
		}
		if len(errs) > 0 {
			return fmt.Errorf("%s", strings.Join(errs, "; "))
		}
		return nil
	}

	var removedBackups []fileBackup
	for _, cp := range confPaths {
		lfi, err := os.Lstat(cp)
		if err != nil {
			rb1 := rollbackRemoved(removedBackups)
			rb2 := rollbackAll()
			if rb1 != nil || rb2 != nil {
				return res, fmt.Errorf("读取待删文件 %s 失败 (%v)，且回滚失败 (%v; %v)", cp, err, rb1, rb2)
			}
			return res, fmt.Errorf("读取待删文件 %s 失败（已回滚）: %w", cp, err)
		}
		if lfi.Mode()&os.ModeSymlink != 0 {
			target, err := os.Readlink(cp)
			if err != nil {
				rb1 := rollbackRemoved(removedBackups)
				rb2 := rollbackAll()
				if rb1 != nil || rb2 != nil {
					return res, fmt.Errorf("读取符号链接 %s 目标失败 (%v)，且回滚失败 (%v; %v)", cp, err, rb1, rb2)
				}
				return res, fmt.Errorf("读取符号链接 %s 目标失败（已回滚）: %w", cp, err)
			}
			if err := os.Remove(cp); err != nil {
				rb1 := rollbackRemoved(removedBackups)
				rb2 := rollbackAll()
				if rb1 != nil || rb2 != nil {
					return res, fmt.Errorf("解除符号链接 %s 失败 (%v)，且回滚失败 (%v; %v)", cp, err, rb1, rb2)
				}
				return res, fmt.Errorf("解除符号链接 %s 失败（已回滚）: %w", cp, err)
			}
			removedBackups = append(removedBackups, fileBackup{path: cp, isSymlink: true, linkTarget: target})
			res.RemovedConfs = append(res.RemovedConfs, filepath.Base(cp))
			continue
		}
		fi, err := os.Stat(cp)
		if err != nil {
			rb1 := rollbackRemoved(removedBackups)
			rb2 := rollbackAll()
			if rb1 != nil || rb2 != nil {
				return res, fmt.Errorf("读取待删文件 %s 失败 (%v)，且回滚失败 (%v; %v)", cp, err, rb1, rb2)
			}
			return res, fmt.Errorf("读取待删文件 %s 失败（已回滚）: %w", cp, err)
		}
		orig, err := os.ReadFile(cp)
		if err != nil {
			rb1 := rollbackRemoved(removedBackups)
			rb2 := rollbackAll()
			if rb1 != nil || rb2 != nil {
				return res, fmt.Errorf("读取待删文件 %s 内容失败 (%v)，且回滚失败 (%v; %v)", cp, err, rb1, rb2)
			}
			return res, fmt.Errorf("读取待删文件 %s 内容失败（已回滚）: %w", cp, err)
		}
		if err := os.Remove(cp); err != nil {
			rb1 := rollbackRemoved(removedBackups)
			rb2 := rollbackAll()
			if rb1 != nil || rb2 != nil {
				return res, fmt.Errorf("删除规则文件 %s 失败 (%v)，且回滚失败 (%v; %v)", cp, err, rb1, rb2)
			}
			return res, fmt.Errorf("删除规则文件 %s 失败（已回滚）: %w", cp, err)
		}
		removedBackups = append(removedBackups, fileBackup{path: cp, orig: orig, mode: fi.Mode().Perm()})
		res.RemovedConfs = append(res.RemovedConfs, filepath.Base(cp))
	}

	// Final sanity test after conf removal so no lingering reference can break next nginx restart
	if len(removedBackups) > 0 {
		if err := testNginxInstFn(ctx, rt, ct, nativeInst); err != nil {
			rb1 := rollbackRemoved(removedBackups)
			rb2 := rollbackAll()
			relErr := testAndReloadNginxInstFn(ctx, rt, ct, nativeInst, cfg.NPM.IncludePrefix)
			if rb1 != nil || rb2 != nil || relErr != nil {
				return res, fmt.Errorf("删除规则文件后仍有未识别引用导致 nginx -t 失败 (%v)，且回滚未完全成功 (conf=%v, site=%v, reload=%v)", err, rb1, rb2, relErr)
			}
			return res, fmt.Errorf("删除规则文件后仍有未识别引用导致 nginx -t 失败（已完整回滚）: %w", err)
		}
	}
	return res, nil
}

func rollbackSiteFiles(backups []fileBackup) error {
	var errs []string
	for _, b := range backups {
		if err := state.AtomicWriteFile(b.path, b.orig, b.mode); err != nil {
			errs = append(errs, fmt.Sprintf("恢复 %s 失败: %v", b.path, err))
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	return nil
}

func writePreservingMeta(path string, data []byte, fi os.FileInfo) error {
	if err := state.AtomicWriteFile(path, data, fi.Mode().Perm()); err != nil {
		return err
	}
	preserveOwner(path, fi)
	return nil
}

var lookPathForNPMDB = exec.LookPath

func marshalJSONNoEscape(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

// stripIncludesInNPMDB uses python3's built-in sqlite3 module with row-level CAS to clean advanced_config and proxy_host.locations.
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
cur.execute("SELECT name FROM sqlite_master WHERE type='table'")
existing = {row[0] for row in cur.fetchall()}
out = []
for tbl in ("proxy_host", "redirection_host", "dead_host", "stream"):
    if tbl not in existing:
        continue
    cur.execute(f"PRAGMA table_info({tbl})")
    cols = {c[1] for c in cur.fetchall()}
    if "advanced_config" in cols:
        cur.execute(f"SELECT id, advanced_config FROM {tbl} WHERE advanced_config IS NOT NULL AND advanced_config != ''")
        for row in cur.fetchall():
            out.append({"table": tbl, "column": "advanced_config", "id": row[0], "val": row[1]})
    if tbl == "proxy_host" and "locations" in cols:
        cur.execute("SELECT id, locations FROM proxy_host WHERE locations IS NOT NULL AND locations != ''")
        for row in cur.fetchall():
            out.append({"table": tbl, "column": "locations", "id": row[0], "val": row[1]})
conn.close()
print(json.dumps(out))
`
	rawOut, err := exec.CommandContext(ctx, py, "-c", readScript, dbPath).CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("读取 NPM SQLite 失败: %s", strings.TrimSpace(string(rawOut)))
	}
	var rows []struct {
		Table  string `json:"table"`
		Column string `json:"column"`
		ID     int64  `json:"id"`
		Val    string `json:"val"`
	}
	if err := json.Unmarshal(rawOut, &rows); err != nil {
		return nil, err
	}

	var changes []dbRowChange
	for _, r := range rows {
		if r.Column == "locations" {
			var rawElems []json.RawMessage
			if err := json.Unmarshal([]byte(r.Val), &rawElems); err != nil || rawElems == nil {
				return nil, fmt.Errorf("解析 NPM proxy_host id=%d locations JSON 失败: %v", r.ID, err)
			}
			locChanged := false
			for i, rawElem := range rawElems {
				var obj map[string]json.RawMessage
				if err := json.Unmarshal(rawElem, &obj); err != nil || obj == nil {
					return nil, fmt.Errorf("解析 NPM proxy_host id=%d locations[%d] JSON 对象失败: %v", r.ID, i, err)
				}
				rawAdv, ok := obj["advanced_config"]
				if !ok || bytes.Equal(bytes.TrimSpace(rawAdv), []byte("null")) {
					continue
				}
				var adv string
				if err := json.Unmarshal(rawAdv, &adv); err != nil {
					return nil, fmt.Errorf("解析 NPM proxy_host id=%d locations[%d].advanced_config 失败: %w", r.ID, i, err)
				}
				if strings.TrimSpace(adv) == "" {
					continue
				}
				cleaned, matches := StripIncludes(adv, validDirs, targets)
				if len(matches) == 0 {
					continue
				}
				encodedAdv, err := marshalJSONNoEscape(cleaned)
				if err != nil {
					return nil, err
				}
				obj["advanced_config"] = json.RawMessage(encodedAdv)
				encodedObj, err := marshalJSONNoEscape(obj)
				if err != nil {
					return nil, err
				}
				rawElems[i] = json.RawMessage(encodedObj)
				locChanged = true
			}
			if !locChanged {
				continue
			}
			newBytes, err := marshalJSONNoEscape(rawElems)
			if err != nil {
				return nil, err
			}
			changes = append(changes, dbRowChange{
				Table:  r.Table,
				Column: "locations",
				ID:     r.ID,
				OldVal: r.Val,
				NewVal: string(newBytes),
			})
			continue
		}
		cleaned, matches := StripIncludes(r.Val, validDirs, targets)
		if len(matches) == 0 {
			continue
		}
		changes = append(changes, dbRowChange{
			Table:  r.Table,
			Column: "advanced_config",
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
allowed_tables = {"proxy_host", "redirection_host", "dead_host", "stream"}
allowed_cols = {"advanced_config", "locations"}
try:
    cur.execute("BEGIN IMMEDIATE")
    for ch in changes:
        tbl = ch["table"]
        col = ch.get("column") or "advanced_config"
        if tbl not in allowed_tables:
            raise RuntimeError("disallowed table: " + tbl)
        if col not in allowed_cols or (col == "locations" and tbl != "proxy_host"):
            raise RuntimeError(f"disallowed column {col} on {tbl}")
        if revert:
            cur.execute(f"UPDATE {tbl} SET {col} = ? WHERE id = ? AND {col} = ?", (ch["old_val"], ch["id"], ch["new_val"]))
        else:
            cur.execute(f"UPDATE {tbl} SET {col} = ? WHERE id = ? AND {col} = ?", (ch["new_val"], ch["id"], ch["old_val"]))
        if cur.rowcount != 1:
            mode = "revert" if revert else "update"
            raise RuntimeError(f"CAS conflict during {mode} on {tbl}.{col} id={ch['id']} (rowcount={cur.rowcount})")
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
