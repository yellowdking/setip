package npm

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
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

	// Empty genDir rejected
	if _, _, err := DeployConfs(context.Background(), cfg, genDir); err == nil {
		t.Fatalf("expected empty genDir to be rejected")
	}

	// Unmanaged bogus.conf rejected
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
