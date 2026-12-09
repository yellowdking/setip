package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/fw"
	"github.com/yellowdking/setip/internal/geoip"
	"github.com/yellowdking/setip/internal/npm"
	"github.com/yellowdking/setip/internal/state"
)

func newTestApp(t *testing.T) (*App, *bytes.Buffer, *bytes.Buffer) {
	t.Helper()
	base := t.TempDir()
	paths := state.Paths{
		BaseDir:        base,
		ConfigFile:     filepath.Join(base, "config.toml"),
		LegacyConfFile: filepath.Join(base, "geoip.conf"),
		StateFile:      filepath.Join(base, "state.json"),
		CacheDir:       filepath.Join(base, "cache"),
		RulesNFT:       filepath.Join(base, "fw-rules.nft"),
		PFNFT:          filepath.Join(base, "pf-rules.nft"),
		PFDNSState:     filepath.Join(base, "pf-dns.json"),
		LockFile:       filepath.Join(base, ".setip.lock"),
		PauseFWFile:    filepath.Join(base, ".pause_fw"),
		PausePFFile:    filepath.Join(base, ".pause_pf"),
		UnconfirmedFW:  filepath.Join(base, ".fw_unconfirmed"),
		PrevSnapFW:     filepath.Join(base, ".fw_prev.nft"),
		LastGoodFW:     filepath.Join(base, ".fw_last_good.json"),
		LogFile:        filepath.Join(base, "update.log"),
		BinPath:        filepath.Join(base, "setip"),
		PrevBinFile:    filepath.Join(base, ".setip.prev"),
		SystemdDir:     filepath.Join(base, "systemd"),
		SysctlDir:      filepath.Join(base, "sysctl"),
	}
	var outBuf, errBuf bytes.Buffer
	app := &App{
		Paths:  paths,
		Stdout: &outBuf,
		Stderr: &errBuf,
		ops: appOps{
			syncIPLists: func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
				if err := os.MkdirAll(dstDir, 0o755); err != nil {
					return geoip.SyncResult{}, err
				}
				sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
				for _, rf := range reqFiles {
					if err := os.WriteFile(filepath.Join(dstDir, rf), []byte(sample), 0o644); err != nil {
						return geoip.SyncResult{}, err
					}
				}
				return geoip.SyncResult{ManifestTS: "2026-12-09T00:00:00Z"}, nil
			},
			applyNFT: func(ctx context.Context, family, name, ruleset, persistPath string) error {
				if persistPath != "" {
					return state.AtomicWriteFile(persistPath, []byte(ruleset), 0o644)
				}
				return nil
			},
			clearNFT: func(ctx context.Context, family, name string, offlineFiles ...string) error {
				for _, f := range offlineFiles {
					if f != "" {
						_ = os.Remove(f)
					}
				}
				return nil
			},
			snapshotNFT: func(ctx context.Context, family, name, diskFallback string) (string, bool, error) {
				return "", false, nil
			},
			rollbackNFT: func(ctx context.Context, family, name, prevSnap string, existedBefore bool, persistPath string, prevPersist []byte, prevPersistExisted bool) error {
				return nil
			},
			nftTableExists: func(ctx context.Context, family, name string) (bool, error) {
				return true, nil
			},
			resolvePFTargets: func(ctx context.Context, cfg *config.Config, dnsStatePath string) (map[int]string, map[string]string, []string, error) {
				m := map[int]string{}
				for i, r := range cfg.PFRules {
					if r.Enabled {
						m[i] = r.TargetHost
					}
				}
				return m, nil, nil, nil
			},
			captureCompat:   func(ctx context.Context, sysctlDir string) fw.CompatSnapshot { return fw.CompatSnapshot{} },
			enableCompat:    func(ctx context.Context, sysctlDir string) error { return nil },
			rollbackCompat:  func(ctx context.Context, sysctlDir string, snap fw.CompatSnapshot) error { return nil },
			disableCompat:   func(ctx context.Context, sysctlDir string) error { return nil },
			cleanupStaleUDP: func(ctx context.Context, staleIPs []string) {},
			deployNPM: func(ctx context.Context, cfg *config.Config, genDir string) (bool, npm.CleanResult, error) {
				return true, npm.CleanResult{}, nil
			},
			syncBoot:         func(ctx context.Context, paths state.Paths, needBoot bool) error { return nil },
			syncScheduler:    func(ctx context.Context, cfg *config.Config, paths state.Paths) error { return nil },
			detectSSHPorts:   func() []int { return []int{22} },
			spawnWatchdog:    func(timeoutSec int, hadPrev bool) error { return nil },
			spawnPauseResume: func(target string, until int64) error { return nil },
			now:              time.Now,
		},
	}
	return app, &outBuf, &errBuf
}

func TestSSHWatchdogWiredAndConfirmClearsMarker(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"22"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}

	watchdogCalled := false
	var gotTimeout int
	var gotHadPrev bool
	app.ops.snapshotNFT = func(ctx context.Context, family, name, diskFallback string) (string, bool, error) {
		return "table inet setip_geoip {}\n", true, nil
	}
	app.ops.spawnWatchdog = func(timeoutSec int, hadPrev bool) error {
		watchdogCalled = true
		gotTimeout = timeoutSec
		gotHadPrev = hadPrev
		return nil
	}

	rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d (out=%s)", rc, outBuf.String())
	}
	if !watchdogCalled || gotTimeout != config.DefaultSSHTimeout || !gotHadPrev {
		t.Fatalf("watchdog not properly armed: called=%v timeout=%d hadPrev=%v", watchdogCalled, gotTimeout, gotHadPrev)
	}
	if !state.IsFWUnconfirmed(app.Paths.UnconfirmedFW) {
		t.Fatalf("expected unconfirmed marker to remain armed after SSH-affecting apply")
	}
	if _, err := os.Stat(app.Paths.PrevSnapFW); err != nil {
		t.Fatalf("expected prev snapshot file to exist: %v", err)
	}

	// Second apply without --force must skip FW and report applied=false, skipped=true
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatalf("invalid JSON output: %v (%s)", err, outBuf.String())
	}
	if rep.FW.Applied || !rep.FW.Skipped || rep.FW.SkipReason != "unconfirmed" {
		t.Fatalf("expected FW skipped due to unconfirmed, got %+v", rep.FW)
	}

	// Confirm clears marker & prev snapshot and records SSHPolicyHash
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"confirm", "--json"})
	if rc != 0 {
		t.Fatalf("confirm failed: rc=%d out=%s", rc, outBuf.String())
	}
	if state.IsFWUnconfirmed(app.Paths.UnconfirmedFW) {
		t.Fatalf("expected confirm to remove unconfirmed marker")
	}
	if _, err := os.Stat(app.Paths.PrevSnapFW); !os.IsNotExist(err) {
		t.Fatalf("expected confirm to remove prev snapshot file")
	}
	st, err := state.LoadApplied(app.Paths.StateFile)
	if err != nil || st.SSHPolicyHash == "" {
		t.Fatalf("expected confirm to persist SSHPolicyHash, got %+v err=%v", st, err)
	}
}

func TestCacheFallbackSurfacesErrorAndNonZeroRC(t *testing.T) {
	app, outBuf, errBuf := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}

	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		_ = os.MkdirAll(dstDir, 0o755)
		sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
		for _, rf := range reqFiles {
			_ = os.WriteFile(filepath.Join(dstDir, rf), []byte(sample), 0o644)
		}
		return geoip.SyncResult{
			ManifestTS:     "2026-12-01T00:00:00Z",
			FromCache:      true,
			CacheFallback:  true,
			FallbackReason: "HTTP 503 mirror down",
		}, nil
	}

	rc := app.Run(context.Background(), []string{"update", "--fw", "--json"})
	if rc == 0 {
		t.Fatalf("expected non-zero exit code when refresh falls back to cache, got 0 (out=%s err=%s)", outBuf.String(), errBuf.String())
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatalf("expected clean single JSON object on stdout, got %q: %v", outBuf.String(), err)
	}
	if rep.OK || !rep.CacheFallback || !strings.Contains(rep.FallbackReason, "503") {
		t.Fatalf("expected CacheFallback=true & OK=false, got %+v", rep)
	}
}

func TestJSONOutputUnpollutedAndAppliedNotLiedWhenPaused(t *testing.T) {
	app, outBuf, _ := newTestApp(t)

	// 1. Pause FW, then fw add --apply --json must NOT lie applied=true and stdout must be pure JSON
	if err := state.WritePause(app.Paths.PauseFWFile, 10); err != nil {
		t.Fatal(err)
	}
	rc := app.Run(context.Background(), []string{"fw", "add", "gx", "443", "--apply", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d (out=%s)", rc, outBuf.String())
	}
	var m map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(outBuf.Bytes()), &m); err != nil {
		t.Fatalf("stdout polluted with non-JSON: %q (err=%v)", outBuf.String(), err)
	}
	if m["applied"] != false || m["skipped"] != true || m["skip_reason"] != "paused" {
		t.Fatalf("expected applied=false skipped=true skip_reason=paused, got %+v", m)
	}

	// 2. Unpause FW, then fw add --apply --json reports applied=true and pure JSON (no [OK] prefix)
	_ = os.Remove(app.Paths.PauseFWFile)
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"fw", "add", "gd", "8443", "--apply", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	m = nil
	if err := json.Unmarshal(bytes.TrimSpace(outBuf.Bytes()), &m); err != nil {
		t.Fatalf("stdout polluted with non-JSON: %q (err=%v)", outBuf.String(), err)
	}
	if m["applied"] != true {
		t.Fatalf("expected applied=true, got %+v", m)
	}

	// 3. Pause PF, then pf add --apply --json reports applied=false and pure JSON
	if err := state.WritePause(app.Paths.PausePFFile, 10); err != nil {
		t.Fatal(err)
	}
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"pf", "add", "8080", "192.168.5.10", "80", "--apply", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	m = nil
	if err := json.Unmarshal(bytes.TrimSpace(outBuf.Bytes()), &m); err != nil {
		t.Fatalf("stdout polluted with non-JSON: %q (err=%v)", outBuf.String(), err)
	}
	if m["applied"] != false || m["skipped"] != true {
		t.Fatalf("expected PF applied=false when paused, got %+v", m)
	}

	// 4. npm add --apply --json outputs pure JSON without [OK] pollution
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"npm", "add", "gx_gd", "gx,gd", "--apply", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	m = nil
	if err := json.Unmarshal(bytes.TrimSpace(outBuf.Bytes()), &m); err != nil {
		t.Fatalf("npm --json stdout polluted: %q (err=%v)", outBuf.String(), err)
	}
	if m["applied"] != true {
		t.Fatalf("expected npm applied=true, got %+v", m)
	}
}

func TestPolicyEnvVarsIgnored(t *testing.T) {
	t.Setenv("SETIP_ALLOW_UNSIGNED_DATA", "1")
	t.Setenv("SETIP_ALLOW_EXPANSION", "1")
	t.Setenv("SETIP_ALLOW_SHRINK", "1")
	t.Setenv("SETIP_FORCE", "1")
	t.Setenv("SETIP_NO_ROOT_CHECK", "1")
	t.Setenv("SETIP_DATA_PUBKEY", "0000000000000000000000000000000000000000000000000000000000000001")

	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}
	if err := state.WritePause(app.Paths.PauseFWFile, 10); err != nil {
		t.Fatal(err)
	}

	var gotSyncOpts geoip.SyncOptions
	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		gotSyncOpts = opts
		_ = os.MkdirAll(dstDir, 0o755)
		sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
		for _, rf := range reqFiles {
			_ = os.WriteFile(filepath.Join(dstDir, rf), []byte(sample), 0o644)
		}
		return geoip.SyncResult{ManifestTS: "2026-12-09T00:00:00Z"}, nil
	}

	rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatal(err)
	}
	if gotSyncOpts.AllowUnsigned || gotSyncOpts.AllowExpansion || gotSyncOpts.AllowShrink {
		t.Fatalf("env vars leaked into SyncOptions: %+v", gotSyncOpts)
	}
	if gotSyncOpts.PubKeyHex != geoip.BuiltinDataPubKeyHex {
		t.Fatalf("SETIP_DATA_PUBKEY env var overrode builtin pubkey: %q", gotSyncOpts.PubKeyHex)
	}
	if !rep.FW.Skipped || rep.FW.Applied {
		t.Fatalf("SETIP_FORCE env var bypassed pause guard: %+v", rep.FW)
	}
}

func TestPauseFailsClosedAndAutoResumesOnExpiry(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}

	// 1. Invalid target & invalid minutes rejected
	if rc := app.Run(context.Background(), []string{"pause", "bogus"}); rc == 0 {
		t.Fatalf("expected invalid pause target to fail")
	}
	if rc := app.Run(context.Background(), []string{"pause", "fw", "--minutes", "0"}); rc == 0 {
		t.Fatalf("expected --minutes 0 to fail")
	}

	// 2. ClearNFTTable failure must fail closed and NOT write pause file
	app.ops.clearNFT = func(ctx context.Context, family, name string, offlineFiles ...string) error {
		return errors.New("nft permission denied")
	}
	if rc := app.Run(context.Background(), []string{"pause", "fw"}); rc == 0 {
		t.Fatalf("expected pause to fail when ClearNFTTable fails")
	}
	if state.IsPaused(app.Paths.PauseFWFile) {
		t.Fatalf("pause marker must NOT be written when ClearNFTTable fails")
	}

	// 3. Valid timed pause schedules auto-resume; _pause-resume restores rules on expiry
	app.ops.clearNFT = func(ctx context.Context, family, name string, offlineFiles ...string) error { return nil }
	baseNow := time.Unix(1700000000, 0)
	app.ops.now = func() time.Time { return baseNow }

	var schedTarget string
	var schedUntil int64
	app.ops.spawnPauseResume = func(target string, until int64) error {
		schedTarget = target
		schedUntil = until
		return nil
	}

	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"pause", "fw", "--minutes", "5", "--json"}); rc != 0 {
		t.Fatalf("expected timed pause to succeed, got rc=%d out=%s", rc, outBuf.String())
	}
	wantUntil := baseNow.Add(5 * time.Minute).Unix()
	if schedTarget != "fw" || schedUntil != wantUntil {
		t.Fatalf("expected auto-resume scheduled for fw@%d, got %s@%d", wantUntil, schedTarget, schedUntil)
	}

	// Advance clock past expiry and run internal _pause-resume
	app.ops.now = func() time.Time { return baseNow.Add(6 * time.Minute) }
	fwApplied := false
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		if name == fw.FWTable {
			fwApplied = true
		}
		return nil
	}
	if rc := app.Run(context.Background(), []string{"_pause-resume", "--target", "fw", "--until", "1700000300"}); rc != 0 {
		t.Fatalf("_pause-resume failed: rc=%d", rc)
	}
	if !fwApplied {
		t.Fatalf("expected _pause-resume to re-apply FW rules on expiry")
	}
	if _, exists := state.ReadPause(app.Paths.PauseFWFile); exists {
		t.Fatalf("expected _pause-resume to clear pause marker")
	}

	// 4. Stale _pause-resume with mismatched until must NOT clobber newer pause
	newUntil := baseNow.Add(20 * time.Minute).Unix()
	_ = state.WritePauseUntil(app.Paths.PauseFWFile, newUntil)
	fwApplied = false
	if rc := app.Run(context.Background(), []string{"_pause-resume", "--target", "fw", "--until", "1700000300"}); rc != 0 {
		t.Fatalf("stale _pause-resume returned rc=%d", rc)
	}
	if fwApplied {
		t.Fatalf("stale _pause-resume must not override newer pause")
	}
	if ps, exists := state.ReadPause(app.Paths.PauseFWFile); !exists || ps.Until != newUntil {
		t.Fatalf("newer pause marker was clobbered: exists=%v ps=%+v", exists, ps)
	}
}

func TestPFApplyRollsBackBothCompatAndNFTOnCompatFailure(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.PFRules = []config.PFRule{
		{ListenPort: "8080", TargetHost: "192.168.5.14", TargetPort: "80", Proto: "tcp", Label: "nas", Enabled: true},
	}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}
	origPFFile := []byte("table ip setip_forward { # old }\n")
	if err := os.WriteFile(app.Paths.PFNFT, origPFFile, 0o644); err != nil {
		t.Fatal(err)
	}

	compatRolledBack := false
	nftRolledBack := false
	var gotPrevSnap string
	var gotExisted bool
	var gotPrevPersist []byte
	var gotPrevPersistExisted bool

	app.ops.snapshotNFT = func(ctx context.Context, family, name, diskFallback string) (string, bool, error) {
		return "table ip setip_forward\ndelete table ip setip_forward\ntable ip setip_forward { # live }\n", true, nil
	}
	app.ops.enableCompat = func(ctx context.Context, sysctlDir string) error {
		return errors.New("sysctl ip_forward denied")
	}
	app.ops.rollbackCompat = func(ctx context.Context, sysctlDir string, snap fw.CompatSnapshot) error {
		compatRolledBack = true
		return nil
	}
	app.ops.rollbackNFT = func(ctx context.Context, family, name, prevSnap string, existedBefore bool, persistPath string, prevPersist []byte, prevPersistExisted bool) error {
		nftRolledBack = true
		gotPrevSnap = prevSnap
		gotExisted = existedBefore
		gotPrevPersist = prevPersist
		gotPrevPersistExisted = prevPersistExisted
		return nil
	}

	rc := app.Run(context.Background(), []string{"apply", "--pf", "--json"})
	if rc == 0 {
		t.Fatalf("expected apply --pf to fail when enableCompat fails")
	}
	if !compatRolledBack || !nftRolledBack {
		t.Fatalf("expected FULL rollback (compat=%v, nft=%v)", compatRolledBack, nftRolledBack)
	}
	if !gotExisted || !strings.Contains(gotPrevSnap, "# live") {
		t.Fatalf("unexpected prevSnap passed to rollbackNFT: existed=%v snap=%q", gotExisted, gotPrevSnap)
	}
	if !gotPrevPersistExisted || !bytes.Equal(gotPrevPersist, origPFFile) {
		t.Fatalf("unexpected prevPersist passed to rollbackNFT: existed=%v bytes=%q", gotPrevPersistExisted, string(gotPrevPersist))
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatalf("expected valid JSON on failure: %v (%s)", err, outBuf.String())
	}
	if rep.OK || rep.PF.Applied {
		t.Fatalf("expected OK=false and PF.Applied=false, got %+v", rep)
	}
}
