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
	"github.com/yellowdking/setip/internal/sys"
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
		RollbackErrFW:  filepath.Join(base, ".fw_rollback_err"),
		WatchdogLog:    filepath.Join(base, "watchdog.log"),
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
				return geoip.SyncResult{DataHash: "datahash-v1"}, nil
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
			spawnWatchdog:    func(timeoutSec int, hadPrev bool, token string) error { return nil },
			spawnPauseResume: func(target string, until int64) error { return nil },
			now:              time.Now,
		},
	}
	return app, &outBuf, &errBuf
}

func TestSSHWatchdogConfirmGenerationAndDataChangeArming(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"22"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}

	// 1. No-marker confirm MUST NOT write state.json SSHPolicyHash, so subsequent apply STILL arms
	rc := app.Run(context.Background(), []string{"confirm", "--json"})
	if rc != 0 {
		t.Fatalf("confirm with no marker failed: %d out=%s", rc, outBuf.String())
	}
	var cResp map[string]any
	if err := json.Unmarshal(outBuf.Bytes(), &cResp); err != nil || cResp["confirmed"] != false {
		t.Fatalf("expected confirmed=false, got %s err=%v", outBuf.String(), err)
	}
	stBefore, _ := state.LoadApplied(app.Paths.StateFile)
	if stBefore.SSHPolicyHash != "" {
		t.Fatalf("no-marker confirm must NOT write SSHPolicyHash, got %q", stBefore.SSHPolicyHash)
	}

	// 2. Apply after no-marker confirm MUST arm watchdog AFTER applyNFT and pass matching marker token
	var events []string
	var gotToken string
	var gotHadPrev bool
	app.ops.snapshotNFT = func(ctx context.Context, family, name, diskFallback string) (string, bool, error) {
		return "table inet setip_geoip {}\n", true, nil
	}
	origApply := app.ops.applyNFT
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		events = append(events, "applyNFT")
		return origApply(ctx, family, name, ruleset, persistPath)
	}
	app.ops.spawnWatchdog = func(timeoutSec int, hadPrev bool, token string) error {
		events = append(events, "spawnWatchdog")
		gotToken = token
		gotHadPrev = hadPrev
		return nil
	}

	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d (out=%s)", rc, outBuf.String())
	}
	if len(events) != 2 || events[0] != "applyNFT" || events[1] != "spawnWatchdog" {
		t.Fatalf("expected spawnWatchdog strictly AFTER applyNFT, got sequence %v", events)
	}
	if !gotHadPrev || gotToken == "" {
		t.Fatalf("watchdog token or hadPrev missing: hadPrev=%v tok=%q", gotHadPrev, gotToken)
	}
	rawMarker, err := os.ReadFile(app.Paths.UnconfirmedFW)
	if err != nil {
		t.Fatalf("expected unconfirmed marker: %v", err)
	}
	if fw.MarkerContentHash(rawMarker) != gotToken {
		t.Fatalf("watchdog token mismatch vs written marker content")
	}

	// Second apply without --force skips FW
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	var rep ApplyReport
	_ = json.Unmarshal(outBuf.Bytes(), &rep)
	if rep.FW.Applied || !rep.FW.Skipped || rep.FW.SkipReason != "unconfirmed" {
		t.Fatalf("expected FW skipped due to unconfirmed, got %+v", rep.FW)
	}

	// Broken config during confirm MUST fail BEFORE deleting unconfirmed marker
	_ = os.WriteFile(app.Paths.ConfigFile, []byte("schema_version = 99\n"), 0o600)
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"confirm", "--json"}); rc == 0 {
		t.Fatalf("expected confirm with invalid config to fail")
	}
	if !state.IsFWUnconfirmed(app.Paths.UnconfirmedFW) {
		t.Fatalf("confirm with invalid config must NOT delete unconfirmed marker")
	}
	_ = cfg.Save(app.Paths.ConfigFile)

	// Valid confirm clears marker and persists SSHPolicyHash
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"confirm", "--json"})
	if rc != 0 {
		t.Fatalf("confirm failed: rc=%d out=%s", rc, outBuf.String())
	}
	if state.IsFWUnconfirmed(app.Paths.UnconfirmedFW) {
		t.Fatalf("expected confirm to remove unconfirmed marker")
	}

	// 3. Only changing IP list data (same config.toml) STILL arms watchdog
	spawnCount := 0
	app.ops.spawnWatchdog = func(timeoutSec int, hadPrev bool, token string) error {
		spawnCount++
		return nil
	}
	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		_ = os.MkdirAll(dstDir, 0o755)
		sampleV2 := "114.20.1.0/24\n114.20.3.0/24\n114.20.5.0/24\n114.20.7.0/24\n114.20.9.0/24\n"
		for _, rf := range reqFiles {
			_ = os.WriteFile(filepath.Join(dstDir, rf), []byte(sampleV2), 0o644)
		}
		return geoip.SyncResult{DataHash: "datahash-v2"}, nil
	}
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("apply after data change failed: %d out=%s", rc, outBuf.String())
	}
	if spawnCount != 1 {
		t.Fatalf("expected watchdog to re-arm when ONLY IP list data changed, spawnCount=%d", spawnCount)
	}
}

func TestWatchdogSpawnFailureTriggersRollbackAndStatusVisibility(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"22"}, Enabled: true}}
	_ = cfg.Save(app.Paths.ConfigFile)

	rolledBack := false
	app.ops.snapshotNFT = func(ctx context.Context, family, name, diskFallback string) (string, bool, error) {
		return "table inet setip_geoip {}\n", true, nil
	}
	app.ops.spawnWatchdog = func(timeoutSec int, hadPrev bool, token string) error {
		return errors.New("fork denied")
	}
	app.ops.rollbackNFT = func(ctx context.Context, family, name, prevSnap string, existedBefore bool, persistPath string, prevPersist []byte, prevPersistExisted bool) error {
		rolledBack = true
		return errors.New("rollback nft failed")
	}

	rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc == 0 || !rolledBack {
		t.Fatalf("expected spawn failure to trigger rollback and return rc!=0, got rc=%d rolledBack=%v", rc, rolledBack)
	}

	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"status", "--json"}); rc != 0 {
		t.Fatalf("status --json failed: %d", rc)
	}
	var stMap map[string]any
	if err := json.Unmarshal(outBuf.Bytes(), &stMap); err != nil {
		t.Fatal(err)
	}
	fwMod := stMap["modules"].(map[string]any)["fw"].(map[string]any)
	if !strings.Contains(fwMod["rollback_error"].(string), "fork denied") {
		t.Fatalf("expected rollback_error surfaced in status --json, got %+v", fwMod)
	}
}

func TestDegradedUpdateUsesCacheAndStrictRefreshFails(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}

	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		if opts.StrictRefresh {
			return geoip.SyncResult{}, errors.New("严格刷新模式禁止回退旧缓存: network offline")
		}
		_ = os.MkdirAll(dstDir, 0o755)
		sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
		for _, rf := range reqFiles {
			_ = os.WriteFile(filepath.Join(dstDir, rf), []byte(sample), 0o644)
		}
		return geoip.SyncResult{
			DataHash:       "cached-hash",
			FromCache:      true,
			Degraded:       true,
			DegradedReason: "network offline",
		}, nil
	}

	// Normal update offline succeeds using cache AND reports degraded: true
	rc := app.Run(context.Background(), []string{"update", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected degraded update using cache to return rc=0, got %d (out=%s)", rc, outBuf.String())
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatalf("expected valid JSON output, got %q: %v", outBuf.String(), err)
	}
	if !rep.OK || !rep.FW.Applied || !rep.Degraded || !strings.Contains(rep.DegradedReason, "offline") {
		t.Fatalf("expected OK=true FW.Applied=true Degraded=true, got %+v", rep)
	}

	// Strict refresh offline fails hard
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"update", "--fw", "--strict-refresh", "--json"})
	if rc == 0 {
		t.Fatalf("expected --strict-refresh offline to fail")
	}
}

func TestInteractiveMenuAddsFWAndAppliesSingleDomain(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.NPM.Enabled = true
	cfg.PFRules = []config.PFRule{{ListenPort: "8080", TargetHost: "192.168.5.10", TargetPort: "80", Proto: "tcp", Label: "web", Enabled: true}}
	_ = cfg.Save(app.Paths.ConfigFile)

	var appliedTables []string
	npmCalled := false
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		appliedTables = append(appliedTables, name)
		return nil
	}
	app.ops.deployNPM = func(ctx context.Context, cfg *config.Config, genDir string) (bool, npm.CleanResult, error) {
		npmCalled = true
		return true, npm.CleanResult{}, nil
	}

	// Main -> 1 (FW) -> 1 (Add) -> region "gx" -> port "55822" -> 0 (Back) -> 0 (Exit)
	app.Stdin = strings.NewReader("1\n1\ngx\n55822\n0\n0\n")
	rc := app.Run(context.Background(), nil)
	if rc != 0 {
		t.Fatalf("interactive menu returned rc=%d out=%s", rc, outBuf.String())
	}
	if len(appliedTables) != 1 || appliedTables[0] != fw.FWTable {
		t.Fatalf("expected single-domain FW apply (%s only), got tables=%v", fw.FWTable, appliedTables)
	}
	if npmCalled {
		t.Fatalf("menu FW mutation must NOT deploy NPM")
	}
	gotCfg, err := config.Load(app.Paths.ConfigFile)
	if err != nil || len(gotCfg.FWRules) != 1 || gotCfg.FWRules[0].Ports[0] != "55822" {
		t.Fatalf("expected FW rule saved via menu, got %+v err=%v", gotCfg, err)
	}
}

func TestFWPFNPMToggleEditAndPausedBehavior(t *testing.T) {
	app, outBuf, _ := newTestApp(t)

	// 1. Add rules via CLI
	if rc := app.Run(context.Background(), []string{"fw", "add", "gx", "443", "--apply", "--json"}); rc != 0 {
		t.Fatalf("fw add failed: %d out=%s", rc, outBuf.String())
	}
	if rc := app.Run(context.Background(), []string{"pf", "add", "8080", "192.168.5.10", "80", "--apply", "--json"}); rc != 0 {
		t.Fatalf("pf add failed: %d out=%s", rc, outBuf.String())
	}
	if rc := app.Run(context.Background(), []string{"npm", "add", "south", "gx,gd", "--apply", "--json"}); rc != 0 {
		t.Fatalf("npm add failed: %d out=%s", rc, outBuf.String())
	}

	// 2. Edit + Toggle each domain verifying single-domain isolation & changed=true
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"fw", "edit", "1", "gd", "8443", "--apply", "--json"}); rc != 0 {
		t.Fatalf("fw edit failed: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"fw", "toggle", "1", "--apply", "--json"}); rc != 0 {
		t.Fatalf("fw toggle failed: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"pf", "toggle", "1", "--apply", "--json"}); rc != 0 {
		t.Fatalf("pf toggle failed: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"npm", "edit", "south", "china", "--apply", "--json"}); rc != 0 {
		t.Fatalf("npm edit failed: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"npm", "toggle", "1", "--apply", "--json"}); rc != 0 {
		t.Fatalf("npm toggle failed: %s", outBuf.String())
	}
	cfg, err := config.Load(app.Paths.ConfigFile)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.FWRules[0].Enabled || cfg.FWRules[0].Ports[0] != "8443" {
		t.Fatalf("unexpected fw state after edit+toggle: %+v", cfg.FWRules[0])
	}
	if cfg.PFRules[0].Enabled {
		t.Fatalf("expected pf rule toggled off")
	}
	if cfg.NPMGroups[0].Enabled || cfg.NPMGroups[0].Regions[0] != "china" {
		t.Fatalf("unexpected npm state after edit+toggle: %+v", cfg.NPMGroups[0])
	}

	// 3. Paused fw add --apply MUST short-circuit BEFORE syncIPLists and report changed=true, skipped=true
	_ = state.WritePause(app.Paths.PauseFWFile, 10)
	syncCalled := false
	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		syncCalled = true
		return geoip.SyncResult{}, nil
	}
	outBuf.Reset()
	rc := app.Run(context.Background(), []string{"fw", "add", "bj", "9443", "--apply", "--json"})
	if rc != 0 || syncCalled {
		t.Fatalf("paused fw add must succeed and skip syncIPLists: rc=%d syncCalled=%v out=%s", rc, syncCalled, outBuf.String())
	}
	var m map[string]any
	if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil {
		t.Fatal(err)
	}
	if m["changed"] != true || m["applied"] != false || m["skipped"] != true || m["skip_reason"] != "paused" {
		t.Fatalf("unexpected paused add output: %+v", m)
	}

	// 4. Unpaused fw add --apply failure AFTER config save MUST still report changed=true
	_ = os.Remove(app.Paths.PauseFWFile)
	_, errBuf := &bytes.Buffer{}, &bytes.Buffer{}
	_ = errBuf
	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		_ = os.MkdirAll(dstDir, 0o755)
		sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
		for _, rf := range reqFiles {
			_ = os.WriteFile(filepath.Join(dstDir, rf), []byte(sample), 0o644)
		}
		return geoip.SyncResult{DataHash: "dh"}, nil
	}
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		return errors.New("nft apply failed")
	}
	outBuf.Reset()
	rc = app.Run(context.Background(), []string{"fw", "add", "sh", "7443", "--apply", "--json"})
	if rc == 0 {
		t.Fatalf("expected apply error rc!=0")
	}
	m = nil
	if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil {
		t.Fatal(err)
	}
	if m["ok"] != false || m["changed"] != true || m["applied"] != false {
		t.Fatalf("expected ok=false changed=true applied=false when save succeeded but apply failed, got %+v", m)
	}
}

func TestPausePartialFailureAndResumePreservesMarkerUntilSuccess(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	cfg.PFRules = []config.PFRule{{ListenPort: "8080", TargetHost: "192.168.5.10", TargetPort: "80", Proto: "tcp", Label: "web", Enabled: true}}
	_ = cfg.Save(app.Paths.ConfigFile)

	// Partial failure during `pause all`: FW fails, PF succeeds
	app.ops.clearNFT = func(ctx context.Context, family, name string, offlineFiles ...string) error {
		if name == fw.FWTable {
			return errors.New("fw clear failed")
		}
		return nil
	}
	rc := app.Run(context.Background(), []string{"pause", "all", "--json"})
	if rc == 0 {
		t.Fatalf("expected partial pause failure rc!=0")
	}
	var pRep PauseReport
	if err := json.Unmarshal(outBuf.Bytes(), &pRep); err != nil {
		t.Fatal(err)
	}
	if pRep.OK || pRep.FW.Paused || !pRep.PF.Paused || pRep.FW.Error == "" {
		t.Fatalf("expected structured partial pause report (FW failed, PF paused), got %+v", pRep)
	}

	// Timed pause FW succeeds -> _pause-resume preserves marker on failure, deletes ONLY on success
	app.ops.clearNFT = func(ctx context.Context, family, name string, offlineFiles ...string) error { return nil }
	baseNow := time.Unix(1700000000, 0)
	app.ops.now = func() time.Time { return baseNow }
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"pause", "fw", "--minutes", "5", "--json"}); rc != 0 {
		t.Fatalf("timed pause failed: %s", outBuf.String())
	}

	app.ops.now = func() time.Time { return baseNow.Add(6 * time.Minute) }
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		return errors.New("nft apply temporarily failed")
	}
	if rc := app.Run(context.Background(), []string{"_pause-resume", "--target", "fw", "--until", "1700000300"}); rc == 0 {
		t.Fatalf("expected _pause-resume to fail when applyNFT fails")
	}
	if _, exists := state.ReadPause(app.Paths.PauseFWFile); !exists {
		t.Fatalf("pause marker MUST remain preserved when _pause-resume fails")
	}

	// Retry succeeds -> marker deleted
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error { return nil }
	if rc := app.Run(context.Background(), []string{"_pause-resume", "--target", "fw", "--until", "1700000300"}); rc != 0 {
		t.Fatalf("expected _pause-resume retry to succeed")
	}
	if _, exists := state.ReadPause(app.Paths.PauseFWFile); exists {
		t.Fatalf("expected pause marker removed after successful _pause-resume")
	}
}

func TestJSONEmptyArraysUnknownCommandAndUnknownFlags(t *testing.T) {
	app, outBuf, _ := newTestApp(t)

	// 1. Empty config status --json returns [] arrays, never null
	if rc := app.Run(context.Background(), []string{"status", "--json"}); rc != 0 {
		t.Fatalf("status --json failed: %d", rc)
	}
	outStr := outBuf.String()
	for _, want := range []string{`"fw_rules":[]`, `"pf_rules":[]`, `"npm_groups":[]`} {
		if !strings.Contains(outStr, want) {
			t.Fatalf("expected %s (non-null empty array) in status JSON: %s", want, outStr)
		}
	}

	// 2. Unknown command with --json returns valid JSON error
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"boguscmd", "--json"}); rc == 0 {
		t.Fatalf("expected unknown command rc!=0")
	}
	var errMap map[string]any
	if err := json.Unmarshal(outBuf.Bytes(), &errMap); err != nil || errMap["ok"] != false {
		t.Fatalf("expected valid JSON error for unknown command --json, got %q err=%v", outBuf.String(), err)
	}

	// 3. Unknown flags on confirm/status/fw rejected cleanly
	for _, cmd := range [][]string{
		{"confirm", "--bogus", "--json"},
		{"status", "--bogus", "--json"},
		{"fw", "list", "--bogus", "--json"},
	} {
		outBuf.Reset()
		if rc := app.Run(context.Background(), cmd); rc == 0 {
			t.Fatalf("expected %v to reject unknown flag", cmd)
		}
		var m map[string]any
		if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil || m["ok"] != false {
			t.Fatalf("expected JSON error for %v, got %q", cmd, outBuf.String())
		}
	}
}

func TestPolicyEnvVarsIgnored(t *testing.T) {
	t.Setenv("SETIP_ALLOW_EXPANSION", "1")
	t.Setenv("SETIP_ALLOW_SHRINK", "1")
	t.Setenv("SETIP_FORCE", "1")
	t.Setenv("SETIP_NO_ROOT_CHECK", "1")

	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	if err := cfg.Save(app.Paths.ConfigFile); err != nil {
		t.Fatal(err)
	}
	if err := state.WritePause(app.Paths.PauseFWFile, 10); err != nil {
		t.Fatal(err)
	}

	rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc != 0 {
		t.Fatalf("expected rc=0, got %d", rc)
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatal(err)
	}
	if !rep.FW.Skipped || rep.FW.Applied {
		t.Fatalf("SETIP_FORCE env var bypassed pause guard: %+v", rep.FW)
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

func TestConfirmRejectsMalformedJSONAndInvalidPolicyHash(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	_ = cfg.Save(app.Paths.ConfigFile)

	// 1. Corrupt non-JSON marker fails closed and preserves marker + state.json
	if err := os.WriteFile(app.Paths.UnconfirmedFW, []byte("not-json\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if rc := app.Run(context.Background(), []string{"confirm", "--json"}); rc == 0 {
		t.Fatalf("expected corrupt JSON marker to fail confirm")
	}
	if _, err := os.Stat(app.Paths.UnconfirmedFW); err != nil {
		t.Fatalf("corrupt marker must not be deleted on failed confirm")
	}

	// 2. Non-64-hex ssh_policy_hash fails closed and preserves marker + state.json
	badHashes := []string{
		`{"ssh_policy_hash":""}`,
		`{"ssh_policy_hash":"short-hash"}`,
		`{"ssh_policy_hash":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}`,
	}
	for _, raw := range badHashes {
		outBuf.Reset()
		_ = os.WriteFile(app.Paths.UnconfirmedFW, []byte(raw+"\n"), 0o600)
		if rc := app.Run(context.Background(), []string{"confirm", "--json"}); rc == 0 {
			t.Fatalf("expected invalid policy hash %s to fail confirm", raw)
		}
		if _, err := os.Stat(app.Paths.UnconfirmedFW); err != nil {
			t.Fatalf("marker must be preserved when ssh_policy_hash is invalid (%s)", raw)
		}
		st, _ := state.LoadApplied(app.Paths.StateFile)
		if st.SSHPolicyHash != "" {
			t.Fatalf("state.json must not record invalid hash %q", st.SSHPolicyHash)
		}
	}

	// 3. Valid 64-char lowercase hex hash succeeds and deletes marker
	validHash := strings.Repeat("a1b2c3d4", 8)
	outBuf.Reset()
	_ = os.WriteFile(app.Paths.UnconfirmedFW, []byte(`{"ssh_policy_hash":"`+validHash+`"}`+"\n"), 0o600)
	if rc := app.Run(context.Background(), []string{"confirm", "--json"}); rc != 0 {
		t.Fatalf("expected valid hash confirm to succeed, rc=%d out=%s", rc, outBuf.String())
	}
	if _, err := os.Stat(app.Paths.UnconfirmedFW); !os.IsNotExist(err) {
		t.Fatalf("expected marker removed after valid confirm")
	}
	st, _ := state.LoadApplied(app.Paths.StateFile)
	if st.SSHPolicyHash != validHash {
		t.Fatalf("expected persisted SSHPolicyHash=%q, got %q", validHash, st.SSHPolicyHash)
	}
}

func TestApplyAbortsFWOnComputeSSHDataHashFailure(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"22"}, Enabled: true}}
	_ = cfg.Save(app.Paths.ConfigFile)

	var capturedSrcDir string
	app.ops.syncIPLists = func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error) {
		capturedSrcDir = dstDir
		_ = os.MkdirAll(dstDir, 0o755)
		sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
		for _, rf := range reqFiles {
			_ = os.WriteFile(filepath.Join(dstDir, rf), []byte(sample), 0o644)
		}
		return geoip.SyncResult{DataHash: "datahash-v1"}, nil
	}
	// Simulate 450000.txt vanishing right before ComputeSSHDataHash runs
	app.ops.detectSSHPorts = func() []int {
		_ = os.Remove(filepath.Join(capturedSrcDir, "450000.txt"))
		return []int{22}
	}
	nftCalled := false
	app.ops.applyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		nftCalled = true
		return nil
	}

	rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc == 0 {
		t.Fatalf("expected apply to fail when ComputeSSHDataHash errors")
	}
	if nftCalled {
		t.Fatalf("applyNFT must NOT be called when ComputeSSHDataHash fails")
	}
	var rep ApplyReport
	_ = json.Unmarshal(outBuf.Bytes(), &rep)
	if rep.FW.Applied || !strings.Contains(rep.FW.Error, "哈希") {
		t.Fatalf("expected FW aborted with hash error, got %+v", rep.FW)
	}
}

func TestSyncBootAndSchedulerHashShortCircuit(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	_ = cfg.Save(app.Paths.ConfigFile)

	unitPath := filepath.Join(app.Paths.SystemdDir, sys.UnitBoot)
	bootCalls, schedCalls := 0, 0
	cronScheduleApplied := ""
	app.ops.syncBoot = func(ctx context.Context, paths state.Paths, needBoot bool) error {
		bootCalls++
		if !needBoot {
			return os.Remove(unitPath)
		}
		return state.AtomicWriteFile(unitPath, []byte(sys.BootUnitContent(paths.BinPath)), 0o644)
	}
	app.ops.syncScheduler = func(ctx context.Context, cfg *config.Config, paths state.Paths) error {
		schedCalls++
		if cfg.Cron.Enabled {
			cronScheduleApplied = cfg.Cron.Schedule
		} else {
			cronScheduleApplied = ""
		}
		return nil
	}
	app.ops.schedulerMatchesReality = func(ctx context.Context, cfg *config.Config, paths state.Paths) bool {
		if cfg.Cron.Enabled {
			return cronScheduleApplied == cfg.Cron.Schedule
		}
		return cronScheduleApplied == ""
	}

	// First apply creates boot unit + scheduler entry and runs both
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("first apply failed: %s", outBuf.String())
	}
	if bootCalls != 1 || schedCalls != 1 {
		t.Fatalf("expected boot=1 sched=1 after first apply, got %d, %d", bootCalls, schedCalls)
	}

	// Second apply short-circuits both when hashes match AND boot unit & scheduler exist intact
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("second apply failed: %s", outBuf.String())
	}
	if bootCalls != 1 || schedCalls != 1 {
		t.Fatalf("expected boot & sched short-circuited on repeat apply, got %d, %d", bootCalls, schedCalls)
	}

	// Deleting boot unit: doctor warns AND next apply (without --force) self-heals
	if err := os.Remove(unitPath); err != nil {
		t.Fatal(err)
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"doctor", "--json"}); rc != 0 {
		t.Fatalf("doctor failed: %s", outBuf.String())
	}
	if !strings.Contains(outBuf.String(), `"id":"boot_service","level":"warn"`) {
		t.Fatalf("expected doctor boot_service warn when unit deleted, got: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("self-heal apply failed: %s", outBuf.String())
	}
	if bootCalls != 2 || schedCalls != 1 {
		t.Fatalf("expected missing boot unit to self-heal without --force (boot=2, sched=1), got %d, %d", bootCalls, schedCalls)
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"doctor", "--json"}); rc != 0 {
		t.Fatalf("doctor after self-heal failed: %s", outBuf.String())
	}
	if !strings.Contains(outBuf.String(), `"id":"boot_service","level":"ok"`) {
		t.Fatalf("expected doctor boot_service ok after self-heal, got: %s", outBuf.String())
	}

	// Wiping crontab externally: doctor warns AND next apply (without --force) self-heals
	cronScheduleApplied = ""
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"doctor", "--json"}); rc != 0 {
		t.Fatalf("doctor with missing cron failed: %s", outBuf.String())
	}
	if !strings.Contains(outBuf.String(), `"id":"scheduler","level":"warn"`) {
		t.Fatalf("expected doctor scheduler warn when cron wiped, got: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("self-heal cron apply failed: %s", outBuf.String())
	}
	if bootCalls != 2 || schedCalls != 2 {
		t.Fatalf("expected wiped cron to self-heal without --force (boot=2, sched=2), got %d, %d", bootCalls, schedCalls)
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"doctor", "--json"}); rc != 0 {
		t.Fatalf("doctor after cron self-heal failed: %s", outBuf.String())
	}
	if !strings.Contains(outBuf.String(), `"id":"scheduler","level":"ok"`) {
		t.Fatalf("expected doctor scheduler ok after self-heal, got: %s", outBuf.String())
	}

	// Tampered boot unit content triggers self-heal as well
	if err := os.WriteFile(unitPath, []byte("corrupted"), 0o644); err != nil {
		t.Fatal(err)
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("self-heal apply on tampered unit failed: %s", outBuf.String())
	}
	if bootCalls != 3 {
		t.Fatalf("expected tampered boot unit to self-heal (boot=3), got %d", bootCalls)
	}

	// Changing cron.schedule triggers only syncScheduler
	cfg.Cron.Schedule = "0 5 * * 3"
	_ = cfg.Save(app.Paths.ConfigFile)
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("apply after cron change failed: %s", outBuf.String())
	}
	if bootCalls != 3 || schedCalls != 3 {
		t.Fatalf("expected only syncScheduler to re-run (boot=3, sched=3), got %d, %d", bootCalls, schedCalls)
	}

	// --force bypasses short-circuit and runs both
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--force", "--json"}); rc != 0 {
		t.Fatalf("forced apply failed: %s", outBuf.String())
	}
	if bootCalls != 4 || schedCalls != 4 {
		t.Fatalf("expected --force to run both (boot=4, sched=4), got %d, %d", bootCalls, schedCalls)
	}

	// Disabled cron with lingering schedule triggers doctor warn and apply cleanup
	cfg.Cron.Enabled = false
	_ = cfg.Save(app.Paths.ConfigFile)
	cronScheduleApplied = "0 5 * * 3"
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"doctor", "--json"}); rc != 0 {
		t.Fatalf("doctor with stale cron failed: %s", outBuf.String())
	}
	if !strings.Contains(outBuf.String(), `"id":"scheduler","level":"warn"`) {
		t.Fatalf("expected doctor warn for stale scheduler when cron disabled, got: %s", outBuf.String())
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"}); rc != 0 {
		t.Fatalf("cleanup apply failed: %s", outBuf.String())
	}
	if cronScheduleApplied != "" {
		t.Fatalf("expected stale cron cleaned on apply, got %q", cronScheduleApplied)
	}
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"doctor", "--json"}); rc != 0 {
		t.Fatalf("doctor after stale cron cleanup failed: %s", outBuf.String())
	}
	if strings.Contains(outBuf.String(), `"id":"scheduler"`) {
		t.Fatalf("expected no scheduler warning once disabled cron is clean, got: %s", outBuf.String())
	}
}

func TestApplyReportsSyncBootFailureInJSON(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	_ = cfg.Save(app.Paths.ConfigFile)

	app.ops.syncBoot = func(ctx context.Context, paths state.Paths, needBoot bool) error {
		return errors.New("unit path is symlink")
	}

	rc := app.Run(context.Background(), []string{"apply", "--fw", "--json"})
	if rc == 0 {
		t.Fatalf("expected rc!=0 when syncBoot fails, got rc=0 out=%s", outBuf.String())
	}
	var rep ApplyReport
	if err := json.Unmarshal(outBuf.Bytes(), &rep); err != nil {
		t.Fatal(err)
	}
	if rep.OK || !strings.Contains(rep.Error, "同步开机服务失败") {
		t.Fatalf("expected OK=false and boot error in JSON report, got %+v", rep)
	}
}

func TestDuplicateFWAndNPMAddAreIdempotentAndRejectCNHK(t *testing.T) {
	app, outBuf, _ := newTestApp(t)

	// cn & hk rejected everywhere
	for _, bad := range []string{"cn", "hk", "tw", "mo"} {
		outBuf.Reset()
		if rc := app.Run(context.Background(), []string{"fw", "add", bad, "443", "--json"}); rc == 0 {
			t.Fatalf("expected fw add %s to fail", bad)
		}
	}

	// FW add idempotent
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"fw", "add", "gx,gd", "443,8443", "--json"}); rc != 0 {
		t.Fatalf("first fw add failed: %s", outBuf.String())
	}
	var m map[string]any
	_ = json.Unmarshal(outBuf.Bytes(), &m)
	if m["changed"] != true {
		t.Fatalf("expected first fw add changed=true, got %+v", m)
	}

	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"fw", "add", "gd,gx", "8443,443", "--json"}); rc != 0 {
		t.Fatalf("duplicate fw add failed: %s", outBuf.String())
	}
	_ = json.Unmarshal(outBuf.Bytes(), &m)
	if m["changed"] != false {
		t.Fatalf("expected duplicate fw add changed=false, got %+v", m)
	}
	cfg, _ := config.Load(app.Paths.ConfigFile)
	if len(cfg.FWRules) != 1 {
		t.Fatalf("expected duplicate fw add not to append second rule, got %d", len(cfg.FWRules))
	}

	// NPM add idempotent
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"npm", "add", "mygrp", "gx,gd", "--json"}); rc != 0 {
		t.Fatalf("first npm add failed: %s", outBuf.String())
	}
	_ = json.Unmarshal(outBuf.Bytes(), &m)
	if m["changed"] != true {
		t.Fatalf("expected first npm add changed=true, got %+v", m)
	}

	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"npm", "add", "mygrp", "gd,gx", "--json"}); rc != 0 {
		t.Fatalf("duplicate npm add failed: %s", outBuf.String())
	}
	_ = json.Unmarshal(outBuf.Bytes(), &m)
	if m["changed"] != false {
		t.Fatalf("expected duplicate npm add changed=false, got %+v", m)
	}
}

func TestMigrateJSONReportsDiscardedWarningsAndRejectsCN(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	legacy := "BASE_URL=\"https://mirror.example.com/data\"\nOLD_UNUSED=\"abc\"\nRULES=(\"gx|443|on\")\n"
	_ = os.WriteFile(app.Paths.LegacyConfFile, []byte(legacy), 0o600)

	if rc := app.Run(context.Background(), []string{"migrate", "--json"}); rc != 0 {
		t.Fatalf("migrate failed: %s", outBuf.String())
	}
	var m map[string]any
	if err := json.Unmarshal(outBuf.Bytes(), &m); err != nil {
		t.Fatal(err)
	}
	if m["discarded"] != float64(2) {
		t.Fatalf("expected discarded=2, got %+v", m)
	}
	warns, _ := m["warnings"].([]any)
	if len(warns) != 2 {
		t.Fatalf("expected 2 warnings, got %+v", m["warnings"])
	}
	cfg, err := config.Load(app.Paths.ConfigFile)
	if err != nil || cfg.General.BaseURL != config.DefaultIPBaseURL {
		t.Fatalf("expected saved base_url reset to default, got %v err=%v", cfg, err)
	}

	// Legacy conf with cn must error suggesting china
	_ = os.WriteFile(app.Paths.LegacyConfFile, []byte("RULES=(\"cn|443|on\")\n"), 0o600)
	outBuf.Reset()
	if rc := app.Run(context.Background(), []string{"migrate", "--json"}); rc == 0 || !strings.Contains(outBuf.String(), "china") {
		t.Fatalf("expected migrate of cn rule to fail with china hint, rc=%d out=%s", rc, outBuf.String())
	}
}

func TestRunInteractiveHeaderClean(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	_ = os.WriteFile(app.Paths.StateFile, []byte(`{"applied_data_hash":"2ad631ad3822abcdef"}`), 0o600)
	app.Stdin = strings.NewReader("0\n")

	if rc := app.RunInteractive(context.Background()); rc != 0 {
		t.Fatalf("RunInteractive failed: rc=%d out=%s", rc, outBuf.String())
	}
	got := outBuf.String()
	header := "setip v" + Version
	if count := strings.Count(got, header); count != 1 {
		t.Fatalf("expected single %q header, got count=%d:\n%s", header, count, got)
	}
	if strings.Contains(got, "IP 数据指纹") {
		t.Fatalf("interactive status should omit raw data hash line:\n%s", got)
	}
}

func TestInteractiveMenuPrintsRegionCheatSheetAndNPMIncludeHint(t *testing.T) {
	app, outBuf, errBuf := newTestApp(t)
	app.Stdin = strings.NewReader("3\n1\ndemo_grp\n19,20\n3\ndemo_grp\n0\n0\n")

	if rc := app.RunInteractive(context.Background()); rc != 0 {
		t.Fatalf("RunInteractive failed: rc=%d out=%s err=%s", rc, outBuf.String(), errBuf.String())
	}
	got := outBuf.String()
	for _, want := range []string{
		"1)北京(bj)",
		"20)广西(gx)",
		"31)新疆(xj)",
		"china)全国",
		"组名 (生成 <组名>.conf，如 gx_gd):",
		"include /data/geoip/demo_grp.conf;",
	} {
		if !strings.Contains(got, want) {
			t.Fatalf("expected interactive NPM output to contain %q, got:\n%s\nerr:\n%s", want, got, errBuf.String())
		}
	}
	for _, banned := range []string{"(tw)", "(hk)", "(mo)", "(cn)"} {
		if strings.Contains(got, banned) {
			t.Fatalf("cheat sheet must not contain removed region %q:\n%s", banned, got)
		}
	}
}

func TestCmdUninstallCleansSchedulerAndBoot(t *testing.T) {
	app, outBuf, _ := newTestApp(t)
	if err := os.MkdirAll(app.Paths.BaseDir, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(app.Paths.BinPath, []byte("bin"), 0o755)

	bootCalled := false
	bootNeed := true
	schedCalled := false
	schedCronEnabled := true
	schedPFDNSEnabled := true

	app.ops.syncBoot = func(ctx context.Context, paths state.Paths, needBoot bool) error {
		bootCalled = true
		bootNeed = needBoot
		return nil
	}
	app.ops.syncScheduler = func(ctx context.Context, cfg *config.Config, paths state.Paths) error {
		schedCalled = true
		schedCronEnabled = cfg.Cron.Enabled
		schedPFDNSEnabled = cfg.Forward.DNSCron
		return nil
	}

	if rc := app.Run(context.Background(), []string{"uninstall", "--yes", "--json"}); rc != 0 {
		t.Fatalf("uninstall failed: rc=%d out=%s", rc, outBuf.String())
	}
	if !bootCalled || bootNeed {
		t.Fatalf("expected syncBoot(needBoot=false), got called=%v need=%v", bootCalled, bootNeed)
	}
	if !schedCalled || schedCronEnabled || schedPFDNSEnabled {
		t.Fatalf("expected syncScheduler with cron & pf dns_cron disabled, got called=%v cron=%v pfDNSCron=%v",
			schedCalled, schedCronEnabled, schedPFDNSEnabled)
	}
}
