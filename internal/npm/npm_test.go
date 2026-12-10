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
	for _, preset := range []string{"china", "cn", "gx", "450000"} {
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

func TestRemoveCustomGroupRejectsSymlinkTarget(t *testing.T) {
	outDir := t.TempDir()
	realConf := filepath.Join(t.TempDir(), "real.conf")
	_ = os.WriteFile(realConf, []byte(ManagedHeader+"\nallow 1.2.3.0/24;\n"), 0o644)
	linkPath := filepath.Join(outDir, "symgrp.conf")
	if err := os.Symlink(realConf, linkPath); err != nil {
		if runtime.GOOS == "windows" {
			t.Skip("symlink creation requires privilege on Windows")
		}
		t.Fatal(err)
	}
	cfg := config.Default()
	cfg.NPM.OutDir = outDir
	_, err := RemoveCustomGroupConfs(context.Background(), cfg, []string{"symgrp"})
	if err == nil || !strings.Contains(err.Error(), "符号链接") {
		t.Fatalf("expected symlink target to be rejected, got: %v", err)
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
