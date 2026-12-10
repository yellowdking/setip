package fw

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/state"
)

func TestGenerateFWAndPFRuleset(t *testing.T) {
	src := t.TempDir()
	gx := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
	if err := os.WriteFile(filepath.Join(src, "450000.txt"), []byte(gx), 0o644); err != nil {
		t.Fatal(err)
	}
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{
		{Regions: []string{"gx"}, Ports: []string{"443", "8000-8010"}, Enabled: true},
	}
	nftText, n, err := GenerateFWRuleset(cfg, src)
	if err != nil || n != 1 {
		t.Fatalf("GenerateFWRuleset failed: n=%d err=%v", n, err)
	}
	if !strings.Contains(nftText, "table inet setip_geoip") || !strings.Contains(nftText, "114.10.1.0/24") {
		t.Fatalf("unexpected fw ruleset:\n%s", nftText)
	}

	cfg.PFRules = []config.PFRule{
		{ListenPort: "40588", TargetHost: "192.168.5.14", TargetPort: "same", Proto: "both", Label: "nas", Enabled: true},
	}
	pfText, pn, err := GeneratePFRuleset(cfg, map[int]string{0: "192.168.5.14"})
	if err != nil || pn != 1 {
		t.Fatalf("GeneratePFRuleset failed: n=%d err=%v", pn, err)
	}
	if !strings.Contains(pfText, "dnat to 192.168.5.14:40588") ||
		!strings.Contains(pfText, "meta mark set meta mark & 0x0000ffff | 0x5e710000 ct mark set meta mark") ||
		strings.Contains(pfText, "~0x") ||
		!strings.Contains(pfText, "masquerade") {
		t.Fatalf("unexpected pf ruleset:\n%s", pfText)
	}
}

func TestResolvePFTargetsRejectsRFC6761Invalid(t *testing.T) {
	cfg := config.Default()
	cfg.PFRules = []config.PFRule{
		{ListenPort: "8443", TargetHost: "nonexistent.invalid", TargetPort: "443", Proto: "tcp", Enabled: true},
	}
	_, _, _, err := ResolvePFTargets(context.Background(), cfg, "")
	if err == nil || !strings.Contains(err.Error(), ".invalid") {
		t.Fatalf("expected RFC 6761 .invalid rejection, got: %v", err)
	}
}

func TestProbeTCPRejectsRFC5737Reserved(t *testing.T) {
	status, _ := ProbeTCP(context.Background(), "203.0.113.1", 443, 0)
	if status != "reserved" {
		t.Fatalf("expected reserved for 203.0.113.1, got %q", status)
	}
}

func TestSimulateIP(t *testing.T) {
	src := t.TempDir()
	gx := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
	_ = os.WriteFile(filepath.Join(src, "450000.txt"), []byte(gx), 0o644)
	cfg := config.Default()
	cfg.FWRules = []config.FWRule{
		{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true},
	}

	resAllow, err := SimulateIP(cfg, src, "114.10.1.5", "443")
	if err != nil || resAllow.Verdict != "ALLOW" {
		t.Fatalf("expected ALLOW for 114.10.1.5, got %+v err=%v", resAllow, err)
	}
	resDrop, err := SimulateIP(cfg, src, "8.8.8.8", "443")
	if err != nil || resDrop.Verdict != "DROP" {
		t.Fatalf("expected DROP for 8.8.8.8, got %+v err=%v", resDrop, err)
	}
	resLocal, err := SimulateIP(cfg, src, "192.168.1.10", "443")
	if err != nil || resLocal.Verdict != "ALLOW" {
		t.Fatalf("expected ALLOW for local IP, got %+v err=%v", resLocal, err)
	}
}

func TestSSHWatchdogPreservesMarkerLogsAndWritesRollbackErr(t *testing.T) {
	origApply := watchdogApplyNFT
	origClear := watchdogClearNFT
	t.Cleanup(func() {
		watchdogApplyNFT = origApply
		watchdogClearNFT = origClear
	})

	dir := t.TempDir()
	unconf := filepath.Join(dir, ".fw_unconfirmed")
	prevSnap := filepath.Join(dir, ".fw_prev.nft")
	rulesNFT := filepath.Join(dir, "fw-rules.nft")
	logFile := filepath.Join(dir, "watchdog.log")
	rbErrFile := filepath.Join(dir, ".fw_rollback_err")
	lockFile := filepath.Join(dir, ".setip.lock")
	stateFile := filepath.Join(dir, "state.json")

	_ = state.SaveApplied(stateFile, state.AppliedState{
		FWHash:        "fw-applied-1",
		PFHash:        "pf-applied-1",
		FWCacheHash:   "fw-cache-1",
		SSHPolicyHash: "ssh-pol-1",
	})

	markerRaw := []byte(`{"armed":true,"nonce":"gen1"}`)
	tok := MarkerContentHash(markerRaw)

	// 1. hadPrevTable=true and ApplyNFTAtomic fails -> error returned, marker + snap + rollbackErrFile + logFile persisted
	_ = os.WriteFile(unconf, markerRaw, 0o600)
	_ = os.WriteFile(prevSnap, []byte("table inet setip_geoip {}\n"), 0o600)
	watchdogApplyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		return errors.New("nft failed")
	}
	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, tok, true, 5*time.Millisecond); err == nil {
		t.Fatalf("expected watchdog to return error when rollback ApplyNFT fails")
	}
	if _, err := os.Stat(unconf); err != nil {
		t.Fatalf("unconfirmed marker must be preserved on rollback failure: %v", err)
	}
	if _, err := os.Stat(prevSnap); err != nil {
		t.Fatalf("prev snapshot must be preserved on rollback failure: %v", err)
	}
	if b, err := os.ReadFile(rbErrFile); err != nil || !strings.Contains(string(b), "nft failed") {
		t.Fatalf("rollback error file missing reason: %v %q", err, string(b))
	}
	if lb, err := os.ReadFile(logFile); err != nil || !strings.Contains(string(lb), "nft failed") {
		t.Fatalf("watchdog log missing rollback failure: %v %q", err, string(lb))
	}

	// 2. hadPrevTable=true and prevSnap missing -> error returned AND marker preserved
	_ = os.Remove(prevSnap)
	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, tok, true, 5*time.Millisecond); err == nil {
		t.Fatalf("expected watchdog to return error when prevSnap is missing")
	}
	if _, err := os.Stat(unconf); err != nil {
		t.Fatalf("unconfirmed marker must be preserved when prevSnap is missing: %v", err)
	}

	// 3. hadPrevTable=false and ClearNFTTable fails -> error returned AND marker preserved
	watchdogClearNFT = func(ctx context.Context, family, name string, offlineFiles ...string) error {
		return errors.New("nft delete failed")
	}
	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, tok, false, 5*time.Millisecond); err == nil {
		t.Fatalf("expected watchdog to return error when rollback ClearNFT fails")
	}
	if _, err := os.Stat(unconf); err != nil {
		t.Fatalf("unconfirmed marker must be preserved on clear failure: %v", err)
	}

	// 4. Rollback succeeds -> returns nil, cleans up markers, AND marks FW state dirty while preserving PFHash
	_ = os.WriteFile(prevSnap, []byte("table inet setip_geoip {}\n"), 0o600)
	watchdogApplyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		return nil
	}
	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, tok, true, 5*time.Millisecond); err != nil {
		t.Fatalf("expected watchdog rollback to succeed, got %v", err)
	}
	if _, err := os.Stat(unconf); !os.IsNotExist(err) {
		t.Fatalf("expected unconfirmed marker to be removed after successful rollback")
	}
	if _, err := os.Stat(prevSnap); !os.IsNotExist(err) {
		t.Fatalf("expected prev snapshot to be removed after successful rollback")
	}
	if _, err := os.Stat(rbErrFile); !os.IsNotExist(err) {
		t.Fatalf("expected rollbackErrFile to be cleared after successful rollback")
	}
	stAfter, err := state.LoadApplied(stateFile)
	if err != nil {
		t.Fatalf("LoadApplied failed: %v", err)
	}
	if stAfter.FWHash != "" || stAfter.FWCacheHash != "" || stAfter.SSHPolicyHash != "" {
		t.Fatalf("expected FW hashes marked dirty after rollback, got %+v", stAfter)
	}
	if stAfter.PFHash != "pf-applied-1" {
		t.Fatalf("expected unrelated PFHash preserved, got %q", stAfter.PFHash)
	}
}

func TestSSHWatchdogGenerationMismatchAndConcurrentConfirmLock(t *testing.T) {
	origClear := watchdogClearNFT
	origApply := watchdogApplyNFT
	t.Cleanup(func() {
		watchdogClearNFT = origClear
		watchdogApplyNFT = origApply
	})

	rolledBack := false
	watchdogClearNFT = func(ctx context.Context, family, name string, offlineFiles ...string) error {
		rolledBack = true
		return nil
	}
	watchdogApplyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		rolledBack = true
		return nil
	}

	dir := t.TempDir()
	unconf := filepath.Join(dir, ".fw_unconfirmed")
	prevSnap := filepath.Join(dir, ".fw_prev.nft")
	rulesNFT := filepath.Join(dir, "fw-rules.nft")
	logFile := filepath.Join(dir, "watchdog.log")
	rbErrFile := filepath.Join(dir, ".fw_rollback_err")
	lockFile := filepath.Join(dir, ".setip.lock")
	stateFile := filepath.Join(dir, "state.json")

	gen1Tok := MarkerContentHash([]byte(`{"nonce":"gen1"}`))
	gen2Raw := []byte(`{"nonce":"gen2"}`)
	_ = os.WriteFile(unconf, gen2Raw, 0o600)
	_ = os.WriteFile(prevSnap, []byte("table inet setip_geoip {}\n"), 0o600)

	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, gen1Tok, true, 5*time.Millisecond); err != nil {
		t.Fatalf("generation mismatch should exit nil cleanly, got: %v", err)
	}
	if rolledBack {
		t.Fatalf("stale watchdog must NOT roll back newer generation marker")
	}
	if _, err := os.Stat(unconf); err != nil {
		t.Fatalf("newer generation marker must NOT be removed by stale watchdog: %v", err)
	}
	if _, err := os.Stat(prevSnap); err != nil {
		t.Fatalf("newer generation prevSnap must NOT be removed by stale watchdog: %v", err)
	}
	if lb, err := os.ReadFile(logFile); err != nil || !strings.Contains(string(lb), "generation mismatch") {
		t.Fatalf("expected generation mismatch logged to watchdog.log, got %v %q", err, string(lb))
	}

	// Concurrent confirm holding exclusive flock removes unconfirmedFile before releasing lock;
	// watchdog fires during lock hold and must skip rollback once lock is acquired.
	t.Run("flock_concurrent_confirm", func(t *testing.T) {
		if runtime.GOOS == "windows" {
			t.Skip("flock contention test runs on Unix/Linux")
		}
		markerRaw := []byte(`{"nonce":"concurrent"}`)
		_ = os.WriteFile(unconf, markerRaw, 0o600)
		_ = os.WriteFile(prevSnap, []byte("table inet setip_geoip {}\n"), 0o600)
		lk, err := state.AcquireLock(lockFile, false, 5*time.Second)
		if err != nil {
			t.Fatalf("AcquireLock failed: %v", err)
		}
		doneCh := make(chan error, 1)
		go func() {
			doneCh <- RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, MarkerContentHash(markerRaw), true, 10*time.Millisecond)
		}()
		time.Sleep(40 * time.Millisecond)
		if rolledBack {
			t.Fatalf("watchdog must NOT roll back while confirm holds lock")
		}
		_ = os.Remove(unconf)
		lk.Release()
		if err := <-doneCh; err != nil {
			t.Fatalf("expected clean exit after concurrent confirm, got %v", err)
		}
		if rolledBack {
			t.Fatalf("watchdog must NOT roll back after confirm removed marker under lock")
		}
	})
}

func TestSSHWatchdogRetriesOnLockTimeoutThenRollsBack(t *testing.T) {
	origApply := watchdogApplyNFT
	origAcq := watchdogAcquireLock
	origSlice := watchdogLockSlice
	origInterval := watchdogLockRetryInterval
	t.Cleanup(func() {
		watchdogApplyNFT = origApply
		watchdogAcquireLock = origAcq
		watchdogLockSlice = origSlice
		watchdogLockRetryInterval = origInterval
	})

	watchdogLockSlice = 5 * time.Millisecond
	watchdogLockRetryInterval = 5 * time.Millisecond

	var attempts atomic.Int32
	watchdogAcquireLock = func(lockPath string, shared bool, timeout time.Duration) (*state.FileLock, error) {
		if attempts.Add(1) < 3 {
			return nil, fmt.Errorf("busy: %w", state.ErrLockTimeout)
		}
		return state.AcquireLock(lockPath, shared, timeout)
	}
	var rolledBack atomic.Bool
	watchdogApplyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		rolledBack.Store(true)
		return nil
	}

	dir := t.TempDir()
	unconf := filepath.Join(dir, ".fw_unconfirmed")
	prevSnap := filepath.Join(dir, ".fw_prev.nft")
	rulesNFT := filepath.Join(dir, "fw-rules.nft")
	logFile := filepath.Join(dir, "watchdog.log")
	rbErrFile := filepath.Join(dir, ".fw_rollback_err")
	lockFile := filepath.Join(dir, ".setip.lock")
	stateFile := filepath.Join(dir, "state.json")

	_ = state.SaveApplied(stateFile, state.AppliedState{
		FWHash:        "fw1",
		SSHPolicyHash: "ssh1",
	})
	markerRaw := []byte(`{"nonce":"retry1"}`)
	_ = os.WriteFile(unconf, markerRaw, 0o600)
	_ = os.WriteFile(prevSnap, []byte("table inet setip_geoip {}\n"), 0o600)

	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, MarkerContentHash(markerRaw), true, 2*time.Millisecond); err != nil {
		t.Fatalf("expected watchdog retry to succeed on 3rd lock attempt, got %v", err)
	}
	if !rolledBack.Load() || attempts.Load() != 3 {
		t.Fatalf("expected rollback=true after 3 attempts, got rollback=%v attempts=%d", rolledBack.Load(), attempts.Load())
	}
	if _, err := os.Stat(unconf); !os.IsNotExist(err) {
		t.Fatalf("expected marker removed after delayed rollback")
	}
	stAfter, _ := state.LoadApplied(stateFile)
	if stAfter.FWHash != "" || stAfter.SSHPolicyHash != "" {
		t.Fatalf("expected dirty FW state after delayed rollback, got %+v", stAfter)
	}
	if lb, err := os.ReadFile(logFile); err != nil || !strings.Contains(string(lb), "持续重试中") {
		t.Fatalf("expected retry warning in watchdog.log, got %v %q", err, string(lb))
	}
}

func TestSSHWatchdogLockRetryExitsEarlyWhenConfirmedOrSuperseded(t *testing.T) {
	origApply := watchdogApplyNFT
	origAcq := watchdogAcquireLock
	origSlice := watchdogLockSlice
	origInterval := watchdogLockRetryInterval
	t.Cleanup(func() {
		watchdogApplyNFT = origApply
		watchdogAcquireLock = origAcq
		watchdogLockSlice = origSlice
		watchdogLockRetryInterval = origInterval
	})

	watchdogLockSlice = 5 * time.Millisecond
	watchdogLockRetryInterval = 5 * time.Millisecond

	var rolledBack atomic.Bool
	watchdogApplyNFT = func(ctx context.Context, family, name, ruleset, persistPath string) error {
		rolledBack.Store(true)
		return nil
	}

	// Subcase A: marker deleted (confirmed) while lock keeps timing out -> exit nil without removing prevSnap outside lock
	var calls atomic.Int32
	dir := t.TempDir()
	unconf := filepath.Join(dir, ".fw_unconfirmed")
	prevSnap := filepath.Join(dir, ".fw_prev.nft")
	rulesNFT := filepath.Join(dir, "fw-rules.nft")
	logFile := filepath.Join(dir, "watchdog.log")
	rbErrFile := filepath.Join(dir, ".fw_rollback_err")
	lockFile := filepath.Join(dir, ".setip.lock")
	stateFile := filepath.Join(dir, "state.json")

	markerRaw := []byte(`{"nonce":"gen1"}`)
	_ = os.WriteFile(unconf, markerRaw, 0o600)
	_ = os.WriteFile(prevSnap, []byte("table inet setip_geoip {}\n"), 0o600)

	watchdogAcquireLock = func(lockPath string, shared bool, timeout time.Duration) (*state.FileLock, error) {
		if calls.Add(1) == 2 {
			_ = os.Remove(unconf)
		}
		return nil, fmt.Errorf("busy: %w", state.ErrLockTimeout)
	}
	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, MarkerContentHash(markerRaw), true, 2*time.Millisecond); err != nil {
		t.Fatalf("expected early clean exit on confirm during retry, got %v", err)
	}
	if rolledBack.Load() {
		t.Fatalf("must not roll back after marker confirmed")
	}
	if _, err := os.Stat(prevSnap); err != nil {
		t.Fatalf("watchdog must NOT delete prevSnap outside lock: %v", err)
	}

	// Subcase B: marker overwritten by gen2 while lock keeps timing out -> exit nil without touching gen2 files
	calls.Store(0)
	_ = os.WriteFile(unconf, markerRaw, 0o600)
	watchdogAcquireLock = func(lockPath string, shared bool, timeout time.Duration) (*state.FileLock, error) {
		if calls.Add(1) == 2 {
			_ = os.WriteFile(unconf, []byte(`{"nonce":"gen2"}`), 0o600)
		}
		return nil, fmt.Errorf("busy: %w", state.ErrLockTimeout)
	}
	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, MarkerContentHash(markerRaw), true, 2*time.Millisecond); err != nil {
		t.Fatalf("expected early clean exit on superseded marker during retry, got %v", err)
	}
	if rolledBack.Load() {
		t.Fatalf("must not roll back after marker superseded")
	}
	if _, err := os.Stat(unconf); err != nil {
		t.Fatalf("gen2 marker must remain untouched: %v", err)
	}
}

func TestSSHWatchdogLockFatalErrorFailsClosedImmediately(t *testing.T) {
	origAcq := watchdogAcquireLock
	t.Cleanup(func() { watchdogAcquireLock = origAcq })

	var calls atomic.Int32
	watchdogAcquireLock = func(lockPath string, shared bool, timeout time.Duration) (*state.FileLock, error) {
		calls.Add(1)
		return nil, errors.New("permission denied")
	}

	dir := t.TempDir()
	unconf := filepath.Join(dir, ".fw_unconfirmed")
	prevSnap := filepath.Join(dir, ".fw_prev.nft")
	rulesNFT := filepath.Join(dir, "fw-rules.nft")
	logFile := filepath.Join(dir, "watchdog.log")
	rbErrFile := filepath.Join(dir, ".fw_rollback_err")
	lockFile := filepath.Join(dir, ".setip.lock")
	stateFile := filepath.Join(dir, "state.json")

	markerRaw := []byte(`{"nonce":"fatal"}`)
	_ = os.WriteFile(unconf, markerRaw, 0o600)

	if err := RunSSHWatchdogDuration(context.Background(), unconf, prevSnap, rulesNFT, logFile, rbErrFile, lockFile, stateFile, MarkerContentHash(markerRaw), false, 2*time.Millisecond); err == nil {
		t.Fatalf("expected non-timeout lock error to fail immediately")
	}
	if calls.Load() != 1 {
		t.Fatalf("expected single lock attempt on non-timeout fatal error, got %d", calls.Load())
	}
	if _, err := os.Stat(unconf); err != nil {
		t.Fatalf("marker must be preserved on lock error: %v", err)
	}
	if b, err := os.ReadFile(rbErrFile); err != nil || !strings.Contains(string(b), "permission denied") {
		t.Fatalf("expected rollbackErrFile to record lock error, got %v %q", err, string(b))
	}
}

func TestComputeSSHPolicyHashChangesWithData(t *testing.T) {
	srcDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(srcDir, "450000.txt"), []byte("114.10.1.0/24\n"), 0o644)

	cfg := config.Default()
	cfg.FWRules = []config.FWRule{{Regions: []string{"gx"}, Ports: []string{"22"}, Enabled: true}}
	ports := []int{22}

	dh1, err := ComputeSSHDataHash(cfg, ports, srcDir)
	if err != nil || dh1 == "" {
		t.Fatalf("ComputeSSHDataHash failed: %q err=%v", dh1, err)
	}
	h1 := ComputeSSHPolicyHash(cfg, ports, dh1)

	// Change only GeoIP list content while keeping config.toml identical
	_ = os.WriteFile(filepath.Join(srcDir, "450000.txt"), []byte("114.10.1.0/24\n114.10.2.0/24\n"), 0o644)
	dh2, err := ComputeSSHDataHash(cfg, ports, srcDir)
	if err != nil || dh2 == "" || dh2 == dh1 {
		t.Fatalf("expected ComputeSSHDataHash to change with list data: dh1=%q dh2=%q err=%v", dh1, dh2, err)
	}
	h2 := ComputeSSHPolicyHash(cfg, ports, dh2)
	if h2 == h1 {
		t.Fatalf("expected ComputeSSHPolicyHash to change when only list data changes")
	}
}

func TestGenerateFWRulesetPreroutingAndUnionOrder(t *testing.T) {
	src := t.TempDir()
	sample := "114.10.1.0/24\n114.10.3.0/24\n114.10.5.0/24\n114.10.7.0/24\n114.10.9.0/24\n"
	_ = os.WriteFile(filepath.Join(src, "440000.txt"), []byte(sample), 0o644)
	_ = os.WriteFile(filepath.Join(src, "450000.txt"), []byte(sample), 0o644)

	cfg := config.Default()
	cfg.FWRules = []config.FWRule{
		{Regions: []string{"gd"}, Ports: []string{"8000-9000"}, Enabled: true},
		{Regions: []string{"gx"}, Ports: []string{"8080"}, Enabled: true},
	}

	nftText, n, err := GenerateFWRuleset(cfg, src)
	if err != nil || n != 2 {
		t.Fatalf("GenerateFWRuleset failed: n=%d err=%v", n, err)
	}
	for _, want := range []string{
		"chain geoip_filter {",
		"chain prerouting {",
		"type filter hook prerouting priority -150; policy accept;",
		"fib daddr type != local accept",
		"jump geoip_filter",
		"chain input {",
		"type filter hook input priority 0; policy accept;",
	} {
		if !strings.Contains(nftText, want) {
			t.Fatalf("expected ruleset to contain %q:\n%s", want, nftText)
		}
	}

	idxAllow0 := strings.Index(nftText, "ip saddr @allow_0 counter accept")
	idxAllow1 := strings.Index(nftText, "ip saddr @allow_1 counter accept")
	idxFirstDrop := strings.Index(nftText, "meta nfproto ipv4 counter drop")
	if idxAllow0 < 0 || idxAllow1 < 0 || idxFirstDrop < 0 {
		t.Fatalf("missing allow/drop rules:\n%s", nftText)
	}
	if idxAllow1 > idxFirstDrop || idxAllow0 > idxFirstDrop {
		t.Fatalf("all rule accept statements must precede all drop statements for overlapping ports (allow0=%d, allow1=%d, firstDrop=%d):\n%s",
			idxAllow0, idxAllow1, idxFirstDrop, nftText)
	}
}
