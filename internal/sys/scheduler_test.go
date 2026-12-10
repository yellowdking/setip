package sys

import (
	"context"
	"errors"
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

	sysDir := t.TempDir()
	userComment := "# user note # " + strings.TrimPrefix(CronTagGeoIP, "# ")
	crontabData := "0 1 * * * /usr/bin/other-job\n" + userComment + "\n"
	lookPathCrontab = func(file string) (string, error) { return "/usr/bin/crontab", nil }
	readCrontabFn = func(ctx context.Context) (string, error) { return crontabData, nil }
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
		BinPath:    "/usr/local/bin/setip",
		LogFile:    "/opt/geoip/update.log",
		SystemdDir: sysDir,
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
	if !strings.Contains(crontabData, "/usr/bin/other-job") || !strings.Contains(crontabData, userComment) {
		t.Fatalf("unrelated crontab entry or commented tag line lost: %s", crontabData)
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

func TestClassifyCrontabReadResult(t *testing.T) {
	if got, err := classifyCrontabReadResult("0 * * * * echo hi\n", "", nil); err != nil || got == "" {
		t.Fatalf("expected nil-error output preserved, got %q err=%v", got, err)
	}
	for _, absentMsg := range []string{
		"no crontab for root\n",
		"crontab: can't open '/var/spool/cron/crontabs/root': No such file or directory\n",
	} {
		got, err := classifyCrontabReadResult("", absentMsg, errors.New("exit status 1"))
		if err != nil || got != "" {
			t.Fatalf("expected missing crontab (%q) to return empty/nil, got %q err=%v", absentMsg, got, err)
		}
	}
	for _, fatalMsg := range []string{
		"You (root) are not allowed to use this program (crontab)\n",
		"Authentication token expired\n",
		"",
	} {
		if _, err := classifyCrontabReadResult("", fatalMsg, errors.New("exit status 1")); err == nil {
			t.Fatalf("expected fatal crontab error (%q) to fail closed", fatalMsg)
		}
	}
}

func TestSyncSchedulerFailsClosedOnCrontabReadError(t *testing.T) {
	origLook := lookPathCrontab
	origRead := readCrontabFn
	origWrite := writeCrontabFn
	t.Cleanup(func() {
		lookPathCrontab = origLook
		readCrontabFn = origRead
		writeCrontabFn = origWrite
	})

	writeCalls := 0
	lookPathCrontab = func(file string) (string, error) { return "/usr/bin/crontab", nil }
	readCrontabFn = func(ctx context.Context) (string, error) {
		return "", errors.New("读取现有 crontab 失败: PAM permission denied")
	}
	writeCrontabFn = func(ctx context.Context, payload string) error {
		writeCalls++
		return nil
	}

	cfg := config.Default()
	cfg.Cron.Enabled = true
	paths := state.Paths{BinPath: "/usr/local/bin/setip", LogFile: "/opt/geoip/update.log", SystemdDir: t.TempDir()}

	if SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected SchedulerMatchesReality=false when crontab read fails")
	}
	if err := SyncScheduler(context.Background(), cfg, paths); err == nil {
		t.Fatalf("expected SyncScheduler to fail closed when crontab read fails")
	}
	if writeCalls != 0 {
		t.Fatalf("crontab MUST NOT be overwritten when read fails (writeCalls=%d)", writeCalls)
	}
}

func TestSyncSchedulerCleansStaleSystemdTimersWhenUsingCrontab(t *testing.T) {
	origLook := lookPathCrontab
	origRead := readCrontabFn
	origWrite := writeCrontabFn
	t.Cleanup(func() {
		lookPathCrontab = origLook
		readCrontabFn = origRead
		writeCrontabFn = origWrite
	})

	crontabData := ""
	lookPathCrontab = func(file string) (string, error) { return "/usr/bin/crontab", nil }
	readCrontabFn = func(ctx context.Context) (string, error) { return crontabData, nil }
	writeCrontabFn = func(ctx context.Context, payload string) error {
		crontabData = payload
		return nil
	}

	sysDir := t.TempDir()
	for _, u := range []string{UnitUpdSvc, UnitUpdTimer, UnitPFSvc, UnitPFTimer} {
		if err := os.WriteFile(filepath.Join(sysDir, u), []byte("stale unit\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	cfg := config.Default()
	cfg.Cron.Enabled = true
	paths := state.Paths{BinPath: "/usr/local/bin/setip", LogFile: "/opt/geoip/update.log", SystemdDir: sysDir}

	// First sync writes cron AND removes stale systemd timer units
	if err := SyncScheduler(context.Background(), cfg, paths); err != nil {
		t.Fatalf("SyncScheduler failed: %v", err)
	}
	if !SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected SchedulerMatchesReality=true once stale systemd timers are cleaned")
	}
	for _, u := range []string{UnitUpdSvc, UnitUpdTimer, UnitPFSvc, UnitPFTimer} {
		if _, err := os.Lstat(filepath.Join(sysDir, u)); !os.IsNotExist(err) {
			t.Fatalf("expected stale timer unit %s removed", u)
		}
	}

	// Re-seeding a stale timer triggers SchedulerMatchesReality=false even when cron disabled
	cfg.Cron.Enabled = false
	_ = os.WriteFile(filepath.Join(sysDir, UnitUpdTimer), []byte("stale timer\n"), 0o644)
	if SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected stale timer unit to fail SchedulerMatchesReality")
	}
	if err := SyncScheduler(context.Background(), cfg, paths); err != nil {
		t.Fatalf("SyncScheduler cleanup failed: %v", err)
	}
	if !SchedulerMatchesReality(context.Background(), cfg, paths) {
		t.Fatalf("expected clean state after timer cleanup")
	}
}
