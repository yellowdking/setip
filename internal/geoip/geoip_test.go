package geoip

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/region"
)

func TestLoadCIDRFileRejectsBogonsCanariesAndLeadingZeros(t *testing.T) {
	badLines := []string{
		"10.0.0.0/8",       // RFC 1918
		"172.0.0.0/11",     // spans 172.16.0.0/12
		"192.31.196.0/24",  // AS112-v4
		"192.52.193.0/24",  // AMT
		"192.175.48.0/24",  // Direct Delegation AS112
		"8.8.8.0/24",       // canary
		"149.112.112.0/24", // Quad9 canary
		"208.67.220.0/24",  // OpenDNS canary
		"01.2.3.4/24",      // leading zero
		"1.0.0.0/7",        // oversized prefix < /8
	}
	validBase := "114.114.114.0/24\n114.114.115.0/24\n114.114.116.0/24\n114.114.117.0/24\n114.114.118.0/24\n"

	for _, bad := range badLines {
		f := filepath.Join(t.TempDir(), "test.txt")
		if err := os.WriteFile(f, []byte(validBase+bad+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, _, err := LoadCIDRFile(f, true); err == nil {
			t.Errorf("expected LoadCIDRFile to reject %q", bad)
		}
	}
}

func sampleLines(baseOctet int, count int) string {
	var b strings.Builder
	for i := 0; i < count; i++ {
		b.WriteString("114.")
		b.WriteString(itoa(baseOctet))
		b.WriteString(".")
		b.WriteString(itoa(i + 1))
		b.WriteString(".0/24\n")
	}
	return b.String()
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var buf [12]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	return string(buf[i:])
}

func writeDatasetFiles(t *testing.T, files map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func TestDatasetValidationInvariantsAntiShrinkAndAntiExpansion(t *testing.T) {
	gx1 := sampleLines(10, 20)
	gd1 := sampleLines(20, 20)
	china1 := gx1 + gd1 + sampleLines(30, 5)
	req := []string{"china.txt", "450000.txt", "440000.txt"}

	dir1 := writeDatasetFiles(t, map[string]string{
		"china.txt":  china1,
		"450000.txt": gx1,
		"440000.txt": gd1,
	})

	// 1. Valid dataset passes and returns deterministic DataHash
	h1, err := ValidateDatasetDir(dir1, req, ValidateOptions{})
	if err != nil || h1 == "" {
		t.Fatalf("expected valid dataset to pass, err=%v hash=%q", err, h1)
	}

	// 2. Anti-shrink rejects >30% drop in china.txt
	gxShrink := sampleLines(10, 5)
	dirShrink := writeDatasetFiles(t, map[string]string{
		"china.txt":  gxShrink + gd1,
		"450000.txt": gxShrink,
		"440000.txt": gd1,
	})
	if _, err := ValidateDatasetDir(dirShrink, req, ValidateOptions{PrevCacheDir: dir1}); err == nil {
		t.Fatalf("expected >30%% shrink to be rejected")
	}

	// 3. Anti-expansion rejects >60% surge in 450000.txt
	gxSurge := gx1 + sampleLines(50, 25)
	dirSurge := writeDatasetFiles(t, map[string]string{
		"china.txt":  gxSurge + gd1 + sampleLines(30, 5),
		"450000.txt": gxSurge,
		"440000.txt": gd1,
	})
	if _, err := ValidateDatasetDir(dirSurge, req, ValidateOptions{PrevCacheDir: dir1}); err == nil {
		t.Fatalf("expected >60%% surge in province to be rejected")
	}

	// 4. Corrupted previous cache fails closed on anti-shrink
	badPrev := t.TempDir()
	_ = os.WriteFile(filepath.Join(badPrev, "china.txt"), []byte("10.0.0.0/8\n"), 0o644)
	if _, err := ValidateDatasetDir(dirShrink, req, ValidateOptions{PrevCacheDir: badPrev}); err == nil {
		t.Fatalf("expected corrupted previous cache to fail closed")
	}

	// 5. Overlapping provinces rejected
	dirOverlap := writeDatasetFiles(t, map[string]string{
		"china.txt":  china1,
		"450000.txt": gx1,
		"440000.txt": gx1, // overlaps gx
	})
	if _, err := ValidateDatasetDir(dirOverlap, req, ValidateOptions{}); err == nil {
		t.Fatalf("expected overlapping provinces to be rejected")
	}

	// 6. Province exceeding china.txt rejected
	dirBadSubset := writeDatasetFiles(t, map[string]string{
		"china.txt":  gx1 + gd1,
		"450000.txt": gx1 + sampleLines(60, 5),
		"440000.txt": gd1,
	})
	if _, err := ValidateDatasetDir(dirBadSubset, req, ValidateOptions{}); err == nil {
		t.Fatalf("expected province exceeding china.txt to be rejected")
	}

	// 7. Canary poisoned province rejected
	dirPoison := writeDatasetFiles(t, map[string]string{
		"china.txt":  china1 + "8.8.8.0/24\n",
		"450000.txt": gx1 + "8.8.8.0/24\n",
		"440000.txt": gd1,
	})
	if _, err := ValidateDatasetDir(dirPoison, req, ValidateOptions{}); err == nil {
		t.Fatalf("expected canary-poisoned dataset to be rejected")
	}
}

func TestSyncIPListsSingleSourceAndDegradedFallback(t *testing.T) {
	// Default validator must reject foreign base_url
	if _, err := SyncIPLists(context.Background(), t.TempDir(), []string{"china.txt"}, SyncOptions{
		BaseURL: "https://mirror.example.com/iplist",
	}); err == nil {
		t.Fatalf("expected foreign base_url to be rejected")
	}

	origClientFn := newSyncHTTPClient
	origValidateFn := validateSyncBaseURL
	validateSyncBaseURL = config.ValidateHTTPSURL
	t.Cleanup(func() {
		newSyncHTTPClient = origClientFn
		validateSyncBaseURL = origValidateFn
	})

	gx := sampleLines(10, 10)
	gd := sampleLines(30, 10)
	china := gx + gd + sampleLines(20, 10)
	upFiles := map[string]string{
		"/special/china.txt": china,
		"/cncity/450000.txt": gx,
		"/cncity/440000.txt": gd,
	}

	serveMode := "ok"
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch serveMode {
		case "down":
			http.Error(w, "upstream down", http.StatusServiceUnavailable)
		case "poison":
			if r.URL.Path == "/cncity/450000.txt" {
				_, _ = w.Write([]byte(gx + "8.8.8.0/24\n"))
				return
			}
			_, _ = w.Write([]byte(upFiles[r.URL.Path]))
		default:
			body, ok := upFiles[r.URL.Path]
			if !ok {
				http.NotFound(w, r)
				return
			}
			_, _ = w.Write([]byte(body))
		}
	}))
	t.Cleanup(srv.Close)

	newSyncHTTPClient = func(proxyURL string, timeout time.Duration) (*http.Client, error) {
		c := srv.Client()
		c.Timeout = timeout
		return c, nil
	}

	root := t.TempDir()
	cacheDir := filepath.Join(root, "cache")
	// Seed a stale .cache_gen directory to verify pruneStaleCacheDirs
	staleGen := filepath.Join(root, ".cache_gen.stale123")
	_ = os.MkdirAll(staleGen, 0o755)
	_ = os.WriteFile(filepath.Join(staleGen, "china.txt"), []byte("old"), 0o644)

	dstDir := filepath.Join(root, "dst1")
	req := []string{"china.txt", "450000.txt", "440000.txt"}
	res, err := SyncIPLists(context.Background(), dstDir, req, SyncOptions{
		BaseURL:      srv.URL,
		CacheDir:     cacheDir,
		ForceRefresh: true,
	})
	if err != nil || res.Degraded || res.DataHash == "" {
		t.Fatalf("expected clean HTTPS sync, got res=%+v err=%v", res, err)
	}
	if _, err := os.Stat(staleGen); !os.IsNotExist(err) {
		t.Fatalf("expected stale .cache_gen directory to be pruned")
	}

	// Next sync with smaller req set must prune dropped files (440000.txt) from cache
	reqSmaller := []string{"china.txt", "450000.txt"}
	resSmaller, err := SyncIPLists(context.Background(), filepath.Join(root, "dstSmaller"), reqSmaller, SyncOptions{
		BaseURL:      srv.URL,
		CacheDir:     cacheDir,
		ForceRefresh: true,
	})
	if err != nil || resSmaller.Degraded {
		t.Fatalf("expected smaller-req sync to succeed, got res=%+v err=%v", resSmaller, err)
	}
	if _, err := os.Stat(filepath.Join(cacheDir, "440000.txt")); !os.IsNotExist(err) {
		t.Fatalf("expected cache to prune stale unrequested file 440000.txt")
	}

	// Poisoned upstream during refresh must degrade cleanly to verified cache
	serveMode = "poison"
	dstDir2 := filepath.Join(root, "dst2")
	resDeg, err := SyncIPLists(context.Background(), dstDir2, reqSmaller, SyncOptions{
		BaseURL:      srv.URL,
		CacheDir:     cacheDir,
		ForceRefresh: true,
	})
	if err != nil || !resDeg.Degraded || !resDeg.FromCache || resDeg.DegradedReason == "" {
		t.Fatalf("expected degraded fallback on poisoned upstream, got res=%+v err=%v", resDeg, err)
	}

	// Offline + StrictRefresh must fail closed
	serveMode = "down"
	if _, err := SyncIPLists(context.Background(), filepath.Join(root, "dst3"), reqSmaller, SyncOptions{
		BaseURL:       srv.URL,
		CacheDir:      cacheDir,
		ForceRefresh:  true,
		StrictRefresh: true,
	}); err == nil {
		t.Fatalf("expected StrictRefresh to reject fallback when upstream is down")
	}
}

func TestLiveMetowolfAll32Regions(t *testing.T) {
	if os.Getenv("SETIP_LIVE_METOWOLF_TEST") != "1" {
		t.Skip("set SETIP_LIVE_METOWOLF_TEST=1 to run live metowolf 32-file check")
	}
	req := []string{"china.txt"}
	for _, p := range region.Provinces {
		req = append(req, p.Code+".txt")
	}
	if len(req) != 32 {
		t.Fatalf("expected 32 required files, got %d", len(req))
	}
	root := t.TempDir()
	res, err := SyncIPLists(context.Background(), filepath.Join(root, "dst"), req, SyncOptions{
		BaseURL:       config.DefaultIPBaseURL,
		CacheDir:      filepath.Join(root, "cache"),
		ForceRefresh:  true,
		StrictRefresh: true,
	})
	if err != nil {
		t.Fatalf("live 32-file metowolf sync/validate failed: %v", err)
	}
	if res.Degraded || res.FromCache || res.DataHash == "" {
		t.Fatalf("unexpected live sync result: %+v", res)
	}
	t.Logf("live metowolf 32-file verified OK: hash=%s", res.DataHash)
}

func TestResolveMirroredBaseURL(t *testing.T) {
	got := resolveMirroredBaseURL(config.DefaultIPBaseURL, "https://hubproxy.wlyarlya.space")
	want := "https://hubproxy.wlyarlya.space/" + config.DefaultMirrorIPBaseURL
	if got != want {
		t.Fatalf("expected metowolf.github.io mapped to mirrored raw github URL:\n got=%s\nwant=%s", got, want)
	}
	got2 := resolveMirroredBaseURL(config.DefaultMirrorIPBaseURL, "https://hubproxy.wlyarlya.space/")
	if got2 != want {
		t.Fatalf("unexpected raw URL mirror: got=%s want=%s", got2, want)
	}
}
