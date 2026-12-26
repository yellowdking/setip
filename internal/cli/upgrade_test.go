package cli

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func makeFakeELFBytes(tag string) []byte {
	var b bytes.Buffer
	b.Write([]byte{0x7f, 'E', 'L', 'F', 2, 1, 1, 0})
	b.Write(make([]byte, 2048))
	b.WriteString(tag)
	return b.Bytes()
}

func startMockUpgradeServer(t *testing.T, tag string, binBytes []byte, checksumOverride string) *httptest.Server {
	t.Helper()
	sum := sha256.Sum256(binBytes)
	csLine := checksumOverride
	if csLine == "" {
		csLine = fmt.Sprintf("%s  setip-linux-amd64\n", hex.EncodeToString(sum[:]))
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/releases/latest", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/releases/tag/"+tag, http.StatusFound)
	})
	mux.HandleFunc("/releases/download/"+tag+"/checksums.txt", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(csLine))
	})
	mux.HandleFunc("/releases/download/"+tag+"/setip-linux-amd64", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(binBytes)
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

func TestCmdUpgradeLifecycleAndSafety(t *testing.T) {
	origBase := upgradeBaseURL
	origArch := upgradeGOARCH
	origRoot := upgradeIsRoot
	origVerify := verifyUpgradeBinFn
	t.Cleanup(func() {
		upgradeBaseURL = origBase
		upgradeGOARCH = origArch
		upgradeIsRoot = origRoot
		verifyUpgradeBinFn = origVerify
	})
	upgradeGOARCH = func() string { return "amd64" }
	upgradeIsRoot = func() bool { return true }
	verifyUpgradeBinFn = func(ctx context.Context, binPath string) error { return nil }

	t.Run("check only and happy path upgrade", func(t *testing.T) {
		newELF := makeFakeELFBytes("setip-v9.9.9")
		srv := startMockUpgradeServer(t, "v9.9.9", newELF, "")
		upgradeBaseURL = srv.URL

		app, outBuf, _ := newTestApp(t)
		_ = os.WriteFile(app.Paths.BinPath, []byte("old-binary"), 0o755)

		if rc := app.Run(context.Background(), []string{"upgrade", "--check", "--json"}); rc != 0 {
			t.Fatalf("upgrade --check failed: rc=%d out=%s", rc, outBuf.String())
		}
		var m map[string]any
		if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil {
			t.Fatal(err)
		}
		if m["ok"] != true || m["update_available"] != true || m["updated"] != false || m["latest"] != "9.9.9" {
			t.Fatalf("unexpected --check payload: %+v", m)
		}

		// Perform actual upgrade
		outBuf.Reset()
		if rc := app.Run(context.Background(), []string{"upgrade", "--json"}); rc != 0 {
			t.Fatalf("upgrade failed: rc=%d out=%s", rc, outBuf.String())
		}
		m = map[string]any{}
		if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil {
			t.Fatal(err)
		}
		if m["ok"] != true || m["updated"] != true || m["changed"] != true {
			t.Fatalf("unexpected upgrade payload: %+v", m)
		}
		gotBin, err := os.ReadFile(app.Paths.BinPath)
		if err != nil || !bytes.Equal(gotBin, newELF) {
			t.Fatalf("expected replaced binary, err=%v len=%d", err, len(gotBin))
		}
		if _, err := os.Stat(app.Paths.PrevBinFile); !os.IsNotExist(err) {
			t.Fatalf("upgrade must not create .setip.prev residual file")
		}
	})

	t.Run("up to date skips unless force", func(t *testing.T) {
		sameELF := makeFakeELFBytes("setip-v" + Version)
		srv := startMockUpgradeServer(t, "v"+Version, sameELF, "")
		upgradeBaseURL = srv.URL

		app, outBuf, _ := newTestApp(t)
		_ = os.WriteFile(app.Paths.BinPath, []byte("existing-bin"), 0o755)

		if rc := app.Run(context.Background(), []string{"upgrade", "--json"}); rc != 0 {
			t.Fatalf("upgrade up-to-date failed: %s", outBuf.String())
		}
		var m map[string]any
		_ = json.Unmarshal(outBuf.Bytes(), &m)
		if m["ok"] != true || m["updated"] != false || m["changed"] != false {
			t.Fatalf("expected no-op when already at Version, got %+v", m)
		}
		got, _ := os.ReadFile(app.Paths.BinPath)
		if string(got) != "existing-bin" {
			t.Fatalf("expected binary untouched on up-to-date skip")
		}

		outBuf.Reset()
		if rc := app.Run(context.Background(), []string{"upgrade", "--force", "--json"}); rc != 0 {
			t.Fatalf("upgrade --force failed: %s", outBuf.String())
		}
		m = map[string]any{}
		_ = json.Unmarshal(outBuf.Bytes(), &m)
		if m["ok"] != true || m["updated"] != true {
			t.Fatalf("expected --force to reinstall, got %+v", m)
		}
		got, _ = os.ReadFile(app.Paths.BinPath)
		if !bytes.Equal(got, sameELF) {
			t.Fatalf("expected --force to replace binary")
		}
	})

	t.Run("sha256 mismatch and verify failure preserve original binary", func(t *testing.T) {
		badELF := makeFakeELFBytes("tampered")
		srv := startMockUpgradeServer(t, "v9.9.9", badELF, strings.Repeat("0", 64)+"  setip-linux-amd64\n")
		upgradeBaseURL = srv.URL

		app, outBuf, _ := newTestApp(t)
		_ = os.WriteFile(app.Paths.BinPath, []byte("original-safe-bin"), 0o755)

		if rc := app.Run(context.Background(), []string{"upgrade", "--json"}); rc == 0 || !strings.Contains(outBuf.String(), "SHA-256") {
			t.Fatalf("expected SHA-256 mismatch failure, rc=%d out=%s", rc, outBuf.String())
		}
		got, _ := os.ReadFile(app.Paths.BinPath)
		if string(got) != "original-safe-bin" {
			t.Fatalf("original binary modified on SHA-256 failure")
		}

		// Valid SHA but non-ELF payload rejected
		nonELF := bytes.Repeat([]byte("not-an-elf-binary "), 200)
		srvNonELF := startMockUpgradeServer(t, "v9.9.9", nonELF, "")
		upgradeBaseURL = srvNonELF.URL
		outBuf.Reset()
		if rc := app.Run(context.Background(), []string{"upgrade", "--json"}); rc == 0 || !strings.Contains(outBuf.String(), "ELF") {
			t.Fatalf("expected non-ELF failure, rc=%d out=%s", rc, outBuf.String())
		}

		// Valid ELF + SHA but exec check failure rejected
		goodELF := makeFakeELFBytes("exec-fail")
		srvExec := startMockUpgradeServer(t, "v9.9.9", goodELF, "")
		upgradeBaseURL = srvExec.URL
		verifyUpgradeBinFn = func(ctx context.Context, binPath string) error {
			return errors.New("mock exec failed")
		}
		outBuf.Reset()
		if rc := app.Run(context.Background(), []string{"upgrade", "--json"}); rc == 0 || !strings.Contains(outBuf.String(), "mock exec failed") {
			t.Fatalf("expected exec verification failure, rc=%d out=%s", rc, outBuf.String())
		}
		got, _ = os.ReadFile(app.Paths.BinPath)
		if string(got) != "original-safe-bin" {
			t.Fatalf("original binary modified after exec verification failure")
		}
	})

	t.Run("interactive menu option 6->4 runs upgrade", func(t *testing.T) {
		verifyUpgradeBinFn = func(ctx context.Context, binPath string) error { return nil }
		newELF := makeFakeELFBytes("setip-v9.9.9")
		srv := startMockUpgradeServer(t, "v9.9.9", newELF, "")
		upgradeBaseURL = srv.URL

		app, outBuf, errBuf := newTestApp(t)
		_ = os.WriteFile(app.Paths.BinPath, []byte("old-binary"), 0o755)
		app.Stdin = strings.NewReader("6\n4\n0\n")

		if rc := app.RunInteractive(context.Background()); rc != 0 {
			t.Fatalf("RunInteractive failed: rc=%d out=%s err=%s", rc, outBuf.String(), errBuf.String())
		}
		if !strings.Contains(outBuf.String(), "4) 更新程序") ||
			!strings.Contains(outBuf.String(), "[OK] 已更新 setip: v"+Version+" -> v9.9.9") ||
			!strings.Contains(outBuf.String(), "程序已更新，请重新运行 setip") {
			t.Fatalf("expected interactive menu upgrade output & restart hint, got:\n%s\nerr:\n%s", outBuf.String(), errBuf.String())
		}
		if cnt := strings.Count(outBuf.String(), "setip v"+Version); cnt != 1 {
			t.Fatalf("expected interactive loop to exit immediately after upgrade (banner count=%d):\n%s", cnt, outBuf.String())
		}
		matches, _ := filepath.Glob(filepath.Join(filepath.Dir(app.Paths.BinPath), ".setip.upgrade.*.tmp"))
		if len(matches) > 0 {
			t.Fatalf("expected temp upgrade files cleaned up, found %v", matches)
		}
	})
}

func TestMirrorCommandAndAPIUpgrade(t *testing.T) {
	app, outBuf, _ := newTestApp(t)

	parseOut := func() map[string]any {
		t.Helper()
		var m map[string]any
		if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil {
			t.Fatalf("invalid json %q: %v", outBuf.String(), err)
		}
		return m
	}

	// Show default empty mirror
	if rc := app.Run(context.Background(), []string{"mirror", "--json"}); rc != 0 {
		t.Fatalf("mirror show failed: %s", outBuf.String())
	}
	if m := parseOut(); m["ok"] != true || m["mirror"] != "" {
		t.Fatalf("unexpected mirror show output: %+v", m)
	}

	// Set mirror
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"mirror", "set", "https://hubproxy.wlyarlya.space/", "--json"}); rc != 0 {
		t.Fatalf("mirror set failed: %s", outBuf.String())
	}
	if m := parseOut(); m["ok"] != true || m["mirror"] != "https://hubproxy.wlyarlya.space" || m["changed"] != true {
		t.Fatalf("unexpected mirror set output: %+v", m)
	}

	// Clear mirror
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"mirror", "clear", "--json"}); rc != 0 {
		t.Fatalf("mirror clear failed: %s", outBuf.String())
	}
	if m := parseOut(); m["ok"] != true || m["mirror"] != "" || m["changed"] != true {
		t.Fatalf("unexpected mirror clear output: %+v", m)
	}

	// Verify API-based version resolution (used when mirror is active, e.g. hubproxy)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"tag_name":"v9.8.7"}`))
	}))
	defer srv.Close()

	tag, ver, err := resolveLatestSetipVersionViaAPI(context.Background(), srv.URL, "", "")
	if err != nil || tag != "v9.8.7" || ver != "9.8.7" {
		t.Fatalf("resolveLatestSetipVersionViaAPI failed: tag=%q ver=%q err=%v", tag, ver, err)
	}
}
