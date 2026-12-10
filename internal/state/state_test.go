package state

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAtomicWriteFileRejectsDir(t *testing.T) {
	dir := t.TempDir()
	sub := filepath.Join(dir, "existing_dir")
	if err := os.MkdirAll(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := AtomicWriteFile(sub, []byte("hello"), 0o644); err == nil {
		t.Fatalf("expected AtomicWriteFile to reject directory target")
	}
}

func TestAtomicWriteFileSuccessAndAppliedState(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "state.json")
	in := AppliedState{
		FWHash:          "abc123",
		BootHash:        "boot456",
		SchedulerHash:   "sched789",
		AppliedDataHash: "deadbeef0123",
	}
	if err := SaveApplied(p, in); err != nil {
		t.Fatalf("SaveApplied failed: %v", err)
	}
	got, err := LoadApplied(p)
	if err != nil {
		t.Fatalf("LoadApplied failed: %v", err)
	}
	if got.FWHash != in.FWHash || got.BootHash != in.BootHash || got.SchedulerHash != in.SchedulerHash || got.AppliedDataHash != in.AppliedDataHash {
		t.Fatalf("mismatch: got %+v want %+v", got, in)
	}
}

func TestDestructiveTargetReason(t *testing.T) {
	blocked := []string{"/", "/etc", "/etc/cron.d", "/root/.ssh", "/var/www/html", "/usr/bin"}
	for _, p := range blocked {
		if reason := DestructiveTargetReason(p); reason == "" {
			t.Errorf("expected %q to be blocked", p)
		}
	}
	allowed := []string{"/opt/geoip", "/opt/npm/data/geoip", "/tmp/setip-test/geoip"}
	for _, p := range allowed {
		if reason := DestructiveTargetReason(p); reason != "" {
			t.Errorf("expected %q to be allowed, got reason: %s", p, reason)
		}
	}
}
