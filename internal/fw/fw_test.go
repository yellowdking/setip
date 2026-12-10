package fw

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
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
	if !strings.Contains(pfText, "dnat to 192.168.5.14:40588") || !strings.Contains(pfText, "masquerade") {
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

	// Concurrent confirm holding exclusive lock removes unconfirmedFile before releasing lock;
	// watchdog fires during lock hold and must skip rollback once lock is acquired.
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
