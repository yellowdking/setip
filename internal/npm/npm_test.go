package npm

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/yellowdking/setip/internal/config"
)

func TestStripIncludesBOMQuotesCommentsAndMultiline(t *testing.T) {
	input := "\ufeffinclude /data/geoip/gx_gd.conf;\n" +
		"server {\n" +
		"    # include /data/geoip/gx_gd.conf;\n" +
		"    add_header X-Note \"include /data/geoip/gx_gd.conf;\";\n" +
		"    include\n" +
		"        /data/geoip/gx_gd.conf\n" +
		"        ;\n" +
		"    include /data/geoip/other.conf;\n" +
		"}\n"

	out, matches := StripIncludes(input, map[string]bool{"/data/geoip": true}, map[string]bool{"gx_gd.conf": true})
	if len(matches) != 2 {
		t.Fatalf("expected 2 matches (BOM line 1 + multiline), got %d: %+v", len(matches), matches)
	}
	if !strings.HasPrefix(out, "\ufeff") {
		t.Fatalf("expected UTF-8 BOM preserved")
	}
	if !strings.Contains(out, "# include /data/geoip/gx_gd.conf;") {
		t.Fatalf("commented include must be preserved")
	}
	if !strings.Contains(out, "add_header X-Note \"include /data/geoip/gx_gd.conf;\";") {
		t.Fatalf("quoted string literal must be preserved")
	}
	if !strings.Contains(out, "include /data/geoip/other.conf;") {
		t.Fatalf("non-target include must be preserved")
	}
}

func TestDeployConfsRejectsEmptyOrUnmanagedGenDir(t *testing.T) {
	cfg := config.Default()
	cfg.NPM.Enabled = true
	cfg.NPM.OutDir = filepath.Join(t.TempDir(), "geoip")
	genDir := t.TempDir()

	if _, _, err := DeployConfs(context.Background(), cfg, genDir); err == nil {
		t.Fatalf("expected empty genDir to be rejected")
	}

	if err := os.WriteFile(filepath.Join(genDir, "bogus.conf"), []byte("deny all;\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, _, err := DeployConfs(context.Background(), cfg, genDir); err == nil {
		t.Fatalf("expected unmanaged bogus.conf to be rejected")
	}
}

func TestRemoveCustomGroupConfsNeverDeletesPresets(t *testing.T) {
	cfg := config.Default()
	cfg.NPM.OutDir = filepath.Join(t.TempDir(), "geoip")
	for _, preset := range []string{"china", "gx", "450000"} {
		if _, err := RemoveCustomGroupConfs(context.Background(), cfg, []string{preset}); err == nil {
			t.Fatalf("expected preset %q deletion to be refused", preset)
		}
	}
}

func TestStripIncludesInNPMDBFailsClosedWithoutPython3(t *testing.T) {
	origLookPath := lookPathForNPMDB
	t.Cleanup(func() { lookPathForNPMDB = origLookPath })

	lookPathForNPMDB = func(file string) (string, error) {
		return "", exec.ErrNotFound
	}
	dbPath := filepath.Join(t.TempDir(), "database.sqlite")
	if err := os.WriteFile(dbPath, []byte("sqlite-placeholder"), 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := stripIncludesInNPMDB(context.Background(), dbPath, map[string]bool{"/data/geoip": true}, map[string]bool{"gx_gd.conf": true})
	if err == nil || !strings.Contains(err.Error(), "python3") {
		t.Fatalf("expected fail-closed error mentioning python3 when database.sqlite exists, got: %v", err)
	}
}

func TestRollbackSiteFilesSurfacesError(t *testing.T) {
	dir := t.TempDir()
	// Create a directory where the backup target file path points so AtomicWriteFile fails during rollback
	dirTarget := filepath.Join(dir, "site.conf")
	if err := os.MkdirAll(dirTarget, 0o755); err != nil {
		t.Fatal(err)
	}
	err := rollbackSiteFiles([]fileBackup{{path: dirTarget, orig: []byte("test"), mode: 0o644}})
	if err == nil || !strings.Contains(err.Error(), "恢复") {
		t.Fatalf("expected rollbackSiteFiles to surface restore error, got: %v", err)
	}
}

func TestStaleManagedSymlinkCleanupConvergenceAndRollback(t *testing.T) {
	origRes := resolveRuntimeInst
	origTest := testNginxInstFn
	origReload := testAndReloadNginxInstFn
	t.Cleanup(func() {
		resolveRuntimeInst = origRes
		testNginxInstFn = origTest
		testAndReloadNginxInstFn = origReload
	})
	resolveRuntimeInst = func(ctx context.Context, cfg *config.Config) (string, string, *NativeInstance, error) {
		return "docker", "npm", nil, nil
	}
	testNginxInstFn = func(ctx context.Context, rt, ct string, nativeInst *NativeInstance) error { return nil }
	testAndReloadNginxInstFn = func(ctx context.Context, rt, ct string, nativeInst *NativeInstance, incPrefix string) error {
		return nil
	}

	outDir := t.TempDir()
	// 1. Unmanaged symlink target (no ManagedHeader) must still be refused by RemoveCustomGroupConfs
	unmanagedReal := filepath.Join(t.TempDir(), "unmanaged.conf")
	_ = os.WriteFile(unmanagedReal, []byte("allow 1.2.3.0/24;\n"), 0o644)
	unmanagedLink := filepath.Join(outDir, "unmanaged_sym.conf")
	if err := os.Symlink(unmanagedReal, unmanagedLink); err != nil {
		if runtime.GOOS == "windows" {
			t.Skip("symlink creation requires privilege on Windows")
		}
		t.Fatal(err)
	}
	cfg := config.Default()
	cfg.NPM.OutDir = outDir
	if _, err := RemoveCustomGroupConfs(context.Background(), cfg, []string{"unmanaged_sym"}); err == nil || !strings.Contains(err.Error(), "符号链接") {
		t.Fatalf("expected unmanaged symlink to be rejected, got: %v", err)
	}
	_ = os.Remove(unmanagedLink)

	// 2. Stale managed symlink in outDir: DeployConfs unlinks symlink WITHOUT deleting target, and second apply converges
	managedReal := filepath.Join(t.TempDir(), "real_stale.conf")
	_ = os.WriteFile(managedReal, []byte(ManagedHeader+"\nallow 1.2.3.0/24;\ndeny all;\n"), 0o644)
	staleLink := filepath.Join(outDir, "old_sym.conf")
	if err := os.Symlink(managedReal, staleLink); err != nil {
		t.Fatal(err)
	}

	genDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(genDir, "china.conf"), []byte(ManagedHeader+"\nallow 1.2.3.0/24;\ndeny all;\n"), 0o644)

	reloaded1, clean1, err := DeployConfs(context.Background(), cfg, genDir)
	if err != nil || !reloaded1 || len(clean1.RemovedConfs) != 1 || clean1.RemovedConfs[0] != "old_sym.conf" {
		t.Fatalf("expected DeployConfs to unlink stale managed symlink old_sym.conf, got reloaded=%v clean=%+v err=%v", reloaded1, clean1, err)
	}
	if _, err := os.Lstat(staleLink); !os.IsNotExist(err) {
		t.Fatalf("expected stale symlink %s to be unlinked", staleLink)
	}
	if _, err := os.Stat(managedReal); err != nil {
		t.Fatalf("expected symlink target file %s to remain untouched: %v", managedReal, err)
	}

	// Second DeployConfs converges immediately (no reload, no removed confs)
	reloaded2, clean2, err := DeployConfs(context.Background(), cfg, genDir)
	if err != nil || reloaded2 || len(clean2.RemovedConfs) != 0 {
		t.Fatalf("expected second DeployConfs to converge cleanly, got reloaded=%v clean=%+v err=%v", reloaded2, clean2, err)
	}
}

func findWorkingPythonWithSQLite(t *testing.T) string {
	t.Helper()
	for _, cand := range []string{"python3", "python"} {
		p, err := exec.LookPath(cand)
		if err != nil {
			continue
		}
		if err := exec.Command(p, "-c", "import sqlite3; print(1)").Run(); err == nil {
			return p
		}
	}
	t.Skip("python3/python with sqlite3 not found in PATH")
	return ""
}

func TestStripIncludesInNPMDBLocationsAndRevertRowcount(t *testing.T) {
	py := findWorkingPythonWithSQLite(t)
	origLookPath := lookPathForNPMDB
	t.Cleanup(func() { lookPathForNPMDB = origLookPath })
	lookPathForNPMDB = func(file string) (string, error) {
		return py, nil
	}

	dir := t.TempDir()
	dbPath := filepath.Join(dir, "database.sqlite")
	setupScript := `
import json, sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
cur = conn.cursor()
cur.execute("CREATE TABLE proxy_host (id INTEGER PRIMARY KEY, advanced_config TEXT, locations TEXT)")
locs = json.dumps([
    {"id": 9007199254740993, "path": "/api", "advanced_config": "include /data/geoip/gx_old.conf;\nproxy_pass http://app/?a=1&b=2;\n# <tag>"},
    {"id": 9007199254740995, "path": "/keep", "advanced_config": "include /data/geoip/china.conf;\n"}
])
cur.execute("INSERT INTO proxy_host (id, advanced_config, locations) VALUES (1, '', ?)", (locs,))
conn.commit()
conn.close()
`
	if out, err := exec.Command(py, "-c", setupScript, dbPath).CombinedOutput(); err != nil {
		t.Fatalf("failed to create test sqlite DB: %v (%s)", err, string(out))
	}

	validDirs := map[string]bool{"/data/geoip": true}
	targets := map[string]bool{"gx_old.conf": true}
	changes, err := stripIncludesInNPMDB(context.Background(), dbPath, validDirs, targets)
	if err != nil {
		t.Fatalf("stripIncludesInNPMDB failed: %v", err)
	}
	if len(changes) != 1 || changes[0].Column != "locations" {
		t.Fatalf("expected 1 locations DB change, got %+v", changes)
	}
	if strings.Contains(changes[0].NewVal, "gx_old.conf") || !strings.Contains(changes[0].NewVal, "china.conf") || !strings.Contains(changes[0].NewVal, "proxy_pass") {
		t.Fatalf("unexpected cleaned locations payload: %s", changes[0].NewVal)
	}
	for _, want := range []string{"9007199254740993", "9007199254740995", "a=1&b=2", "<tag>"} {
		if !strings.Contains(changes[0].NewVal, want) {
			t.Fatalf("expected %q preserved verbatim without precision loss or HTML escaping in %s", want, changes[0].NewVal)
		}
	}

	// Clean revert succeeds while DB row still matches NewVal
	if err := rollbackNPMDBRows(context.Background(), dbPath, changes); err != nil {
		t.Fatalf("expected clean revert to succeed, got: %v", err)
	}

	// Re-strip, mutate row out-of-band, and assert revert fails closed on rowcount != 1
	changes2, err := stripIncludesInNPMDB(context.Background(), dbPath, validDirs, targets)
	if err != nil || len(changes2) != 1 {
		t.Fatalf("re-strip failed: %+v err=%v", changes2, err)
	}
	tamperScript := `
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("UPDATE proxy_host SET locations = '[]' WHERE id = 1")
conn.commit()
conn.close()
`
	if out, err := exec.Command(py, "-c", tamperScript, dbPath).CombinedOutput(); err != nil {
		t.Fatalf("tamper failed: %v (%s)", err, string(out))
	}
	if err := rollbackNPMDBRows(context.Background(), dbPath, changes2); err == nil || !strings.Contains(err.Error(), "rowcount=0") {
		t.Fatalf("expected revert with stale NewVal to fail closed on rowcount=0, got: %v", err)
	}

	// Malformed JSON in locations must fail closed cleanly
	badScript := `
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("UPDATE proxy_host SET locations = '{bad json' WHERE id = 1")
conn.commit()
conn.close()
`
	if out, err := exec.Command(py, "-c", badScript, dbPath).CombinedOutput(); err != nil {
		t.Fatalf("bad json setup failed: %v (%s)", err, string(out))
	}
	if _, err := stripIncludesInNPMDB(context.Background(), dbPath, validDirs, targets); err == nil {
		t.Fatalf("expected malformed locations JSON to fail closed")
	}
}

func TestCollectSiteConfFilesSkipsDanglingSymlinkAndFailClosedOnCorrupt(t *testing.T) {
	npmRoot := t.TempDir()
	outDir := filepath.Join(npmRoot, "geoip")
	proxyDir := filepath.Join(npmRoot, "nginx", "proxy_host")
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(proxyDir, 0o755); err != nil {
		t.Fatal(err)
	}
	regularSite := filepath.Join(proxyDir, "1.conf")
	_ = os.WriteFile(regularSite, []byte("server {}\n"), 0o644)

	dangling := filepath.Join(proxyDir, "stale.conf")
	if err := os.Symlink(filepath.Join(npmRoot, "missing.conf"), dangling); err == nil {
		files, err := collectSiteConfFiles("docker", outDir, nil)
		if err != nil {
			t.Fatalf("expected dangling symlink to be skipped cleanly, got: %v", err)
		}
		if len(files) != 1 || files[0] != regularSite {
			t.Fatalf("expected only regular site file, got: %v", files)
		}
	}
}

func TestResolveNativeInstanceExactMatchingAndAmbiguity(t *testing.T) {
	orig := discoverNginxMasters
	t.Cleanup(func() { discoverNginxMasters = orig })

	discoverNginxMasters = func() []NativeInstance {
		return []NativeInstance{
			{Bin: "/usr/sbin/nginx", Conf: "/etc/nginx/nginx.conf", Prefix: "/etc/nginx", PID: 100},
			{Bin: "/usr/local/openresty/nginx/sbin/nginx", Conf: "/opt/1panel/apps/openresty/conf/nginx.conf", Prefix: "/opt/1panel/apps/openresty", PID: 200},
		}
	}

	// Exact /opt/1panel/ match selects instance 200
	inst, err := ResolveNativeInstance(context.Background(), "/opt/1panel/apps/openresty/geoip")
	if err != nil || inst.PID != 200 {
		t.Fatalf("expected PID 200 for 1panel outDir, got %+v err=%v", inst, err)
	}

	// Exact /etc/nginx/ match selects instance 100
	inst, err = ResolveNativeInstance(context.Background(), "/etc/nginx/geoip")
	if err != nil || inst.PID != 100 {
		t.Fatalf("expected PID 100 for /etc/nginx/geoip, got %+v err=%v", inst, err)
	}

	// Ambiguous unrelated outDir when 2 native masters run must fail closed instead of guessing /usr/sbin/nginx
	if _, err := ResolveNativeInstance(context.Background(), "/opt/custom/geoip"); err == nil {
		t.Fatalf("expected multi-instance ambiguity without path match to fail closed")
	}
}

func TestStripIncludesInNPMDBHandlesStreamWithoutAdvancedConfig(t *testing.T) {
	py := findWorkingPythonWithSQLite(t)
	origLookPath := lookPathForNPMDB
	t.Cleanup(func() { lookPathForNPMDB = origLookPath })
	lookPathForNPMDB = func(file string) (string, error) {
		return py, nil
	}

	dbPath := filepath.Join(t.TempDir(), "database.sqlite")
	setupScript := `
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
cur = conn.cursor()
cur.execute("CREATE TABLE proxy_host (id INTEGER PRIMARY KEY, advanced_config TEXT, locations TEXT)")
cur.execute("CREATE TABLE redirection_host (id INTEGER PRIMARY KEY, advanced_config TEXT)")
cur.execute("CREATE TABLE dead_host (id INTEGER PRIMARY KEY, advanced_config TEXT)")
cur.execute("CREATE TABLE stream (id INTEGER PRIMARY KEY, incoming_port INTEGER, forwarding_host TEXT, forwarding_port INTEGER, meta TEXT)")
cur.execute("INSERT INTO proxy_host (id, advanced_config, locations) VALUES (1, 'include /data/geoip/gx_hb_gd.conf;\nproxy_pass http://127.0.0.1:8080;', '[]')")
cur.execute("INSERT INTO stream (id, incoming_port, forwarding_host, forwarding_port, meta) VALUES (1, 9000, '127.0.0.1', 9000, '{}')")
conn.commit()
conn.close()
`
	if out, err := exec.Command(py, "-c", setupScript, dbPath).CombinedOutput(); err != nil {
		t.Fatalf("failed creating sqlite db: %v (%s)", err, string(out))
	}

	validDirs := map[string]bool{"/data/geoip": true}
	targets := map[string]bool{"gx_hb_gd.conf": true}
	changes, err := stripIncludesInNPMDB(context.Background(), dbPath, validDirs, targets)
	if err != nil {
		t.Fatalf("stripIncludesInNPMDB must tolerate stream table without advanced_config: %v", err)
	}
	if len(changes) != 1 || changes[0].Table != "proxy_host" || strings.Contains(changes[0].NewVal, "gx_hb_gd.conf") || !strings.Contains(changes[0].NewVal, "proxy_pass") {
		t.Fatalf("unexpected cleaned changes: %+v", changes)
	}
}
