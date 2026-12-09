package fw

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/yellowdking/setip/internal/config"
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
