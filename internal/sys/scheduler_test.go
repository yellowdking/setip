package sys

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/state"
)

func TestBootUnitSymlinkSelfHealAndDanglingCleanup(t *testing.T) {
	dir := t.TempDir()
	sysDir := filepath.Join(dir, "systemd")
	if err := os.MkdirAll(sysDir, 0o755); err != nil {
		t.Fatal(err)
	}
	paths := state.Paths{
		SystemdDir: sysDir,
		BinPath:    "/usr/local/bin/setip",
	}
	unitPath := filepath.Join(sysDir, UnitBoot)

	// Directory at unitPath must fail SyncBootService cleanly
	if err := os.MkdirAll(unitPath, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := SyncBootService(context.Background(), paths, true); err == nil {
		t.Fatalf("expected SyncBootService to fail when unitPath is a directory")
	}
	_ = os.RemoveAll(unitPath)

	// Replace boot unit with symlink pointing to sentinel file
	sentinel := filepath.Join(dir, "sentinel.txt")
	if err := os.WriteFile(sentinel, []byte("keep-me"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(sentinel, unitPath); err != nil {
		if runtime.GOOS == "windows" {
			t.Skip("symlink creation requires privilege on Windows")
		}
		t.Fatal(err)
	}
	if BootServiceMatchesReality(paths, true) {
		t.Fatalf("symlink unit must NOT satisfy BootServiceMatchesReality")
	}
	if err := SyncBootService(context.Background(), paths, true); err != nil {
		t.Fatalf("SyncBootService failed to replace symlink: %v", err)
	}
	if !BootServiceMatchesReality(paths, true) {
		t.Fatalf("expected BootServiceMatchesReality=true after symlink replacement")
	}
	gotSentinel, err := os.ReadFile(sentinel)
	if err != nil || string(gotSentinel) != "keep-me" {
		t.Fatalf("symlink target file must remain untouched, got %q err=%v", string(gotSentinel), err)
	}

	// Dangling symlink must be detected and cleaned when needBoot=false
	_ = os.Remove(unitPath)
	if err := os.Symlink(filepath.Join(dir, "missing.target"), unitPath); err != nil {
		t.Fatal(err)
	}
	if BootServiceMatchesReality(paths, false) {
		t.Fatalf("dangling symlink must fail BootServiceMatchesReality(..., false)")
	}
	if err := SyncBootService(context.Background(), paths, false); err != nil {
		t.Fatalf("SyncBootService failed to clean dangling symlink: %v", err)
	}
	if !BootServiceMatchesReality(paths, false) {
		t.Fatalf("expected dangling symlink cleaned up cleanly")
	}
}

func TestSchedulerMatchesRealityAndSelfHealCrontab(t *testing.T) {
	origLook := lookPathCrontab
	origRead := readCrontabFn
	origWrite := writeCrontabFn
	t.Cleanup(func() {
		lookPathCrontab = origLook
		readCrontabFn = origRead
		writeCrontabFn = origWrite
	})

	crontabData := "0 1 * * * /usr/bin/other-job\n"
	lookPathCrontab = func(file string) (string, error) { return "/usr/bin/crontab", nil }
	readCrontabFn = func(ctx context.Context) string { return crontabData }
	writeCrontabFn = func(ctx context.Context, payload string) error {
		crontabData = payload
		return nil
	}

	cfg := config.Default()
	cfg.Cron.Enabled = true
	cfg.Forward.Enabled = true
	cfg.Forward.DNSCron = true
	cfg.PFRules = []config.PFRule{
		{ListenPort: "40588", TargetHost: "nas.example.com", TargetPort: "same", Proto: "tcp", Enabled: true},
	}
	paths := state.Paths{
		BinPath: "/usr/local/bin/setip",
		LogFile: "/opt/geoip/update.log",
	}

	if SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected empty setip cron entries to fail SchedulerMatchesReality")
	}
	if err := SyncScheduler(context.Background(), cfg, paths); err != nil {
		t.Fatalf("SyncScheduler failed: %v", err)
	}
	if !SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected SchedulerMatchesReality=true after SyncScheduler")
	}
	if !strings.Contains(crontabData, "/usr/bin/other-job") {
		t.Fatalf("unrelated crontab entry lost: %s", crontabData)
	}

	// Wipe crontab externally -> reality check detects mismatch and SyncScheduler heals it
	crontabData = ""
	if SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected wiped crontab to fail SchedulerMatchesReality")
	}
	if err := SyncScheduler(context.Background(), cfg, paths); err != nil {
		t.Fatalf("SyncScheduler self-heal failed: %v", err)
	}
	if !SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected self-healed crontab to pass SchedulerMatchesReality")
	}

	// Duplicate/tampered cron line -> fails check -> SyncScheduler deduplicates
	crontabData += "0 2 * * * /usr/local/bin/setip update " + CronTagGeoIP + "\n"
	if SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected duplicate/tampered crontab line to fail SchedulerMatchesReality")
	}
	if err := SyncScheduler(context.Background(), cfg, paths); err != nil {
		t.Fatalf("SyncScheduler dedupe failed: %v", err)
	}
	if !SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected clean deduplicated crontab to pass")
	}

	// Disable scheduling -> lingering cron lines fail check -> SyncScheduler removes them
	cfg.Cron.Enabled = false
	cfg.Forward.DNSCron = false
	if SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected lingering cron entries when disabled to fail SchedulerMatchesReality")
	}
	if err := SyncScheduler(context.Background(), cfg, paths); err != nil {
		t.Fatalf("SyncScheduler cleanup failed: %v", err)
	}
	if !SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected disabled scheduler to match reality after cleanup")
	}
}
