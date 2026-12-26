package config

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestTOMLRoundTripAndSpecialChars(t *testing.T) {
	cfg := Default()
	cfg.General.Proxy = "http://user:p$(id)`w`\t@127.0.0.1:7890"
	cfg.Firewall.ExtraAllow = []string{"203.0.113.5", "2001:db8::/32"}
	cfg.FWRules = []FWRule{
		{Regions: []string{"gx", "gd"}, Ports: []string{"443", "8000-8010"}, Enabled: true},
		{Regions: []string{"china"}, Ports: []string{"22"}, Enabled: false},
	}
	cfg.PFRules = []PFRule{
		{ListenPort: "40588", TargetHost: "192.168.5.14", TargetPort: "same", Proto: "both", Label: "int:123", Enabled: true},
	}
	cfg.NPMGroups = []NPMGroup{
		{Name: "gx_gd", Regions: []string{"gx", "gd"}, Enabled: true},
	}

	dir := t.TempDir()
	path := filepath.Join(dir, "config.toml")
	if err := cfg.Save(path); err != nil {
		t.Fatalf("Save failed: %v", err)
	}
	got, err := Load(path)
	if err != nil {
		t.Fatalf("Load failed: %v", err)
	}
	if got.General.Proxy != cfg.General.Proxy {
		t.Fatalf("proxy roundtrip mismatch: got %q want %q", got.General.Proxy, cfg.General.Proxy)
	}
	if len(got.FWRules) != 2 || got.FWRules[0].Ports[1] != "8000-8010" || got.FWRules[1].Enabled {
		t.Fatalf("fw_rules roundtrip mismatch: %+v", got.FWRules)
	}
	if len(got.PFRules) != 1 || got.PFRules[0].Label != "int:123" {
		t.Fatalf("pf_rules roundtrip mismatch: %+v", got.PFRules)
	}
	if len(got.NPMGroups) != 1 || got.NPMGroups[0].Name != "gx_gd" {
		t.Fatalf("npm_groups roundtrip mismatch: %+v", got.NPMGroups)
	}
}

func TestConfigSemanticValidationWithExactKeyDiagnostics(t *testing.T) {
	cases := []struct {
		name    string
		toml    string
		wantSub string
	}{
		{
			name:    "unknown key with line number",
			toml:    "schema_version = 3\n[firewall]\nbogus_flag = true\n",
			wantSub: "firewall.bogus_flag",
		},
		{
			name:    "invalid ipv6_mode",
			toml:    "schema_version = 3\n[firewall]\nipv6_mode = \"maybe\"\n",
			wantSub: "firewall.ipv6_mode",
		},
		{
			name:    "invalid extra_allow",
			toml:    "schema_version = 3\n[firewall]\nextra_allow = [\"not-an-ip\"]\n",
			wantSub: "firewall.extra_allow",
		},
		{
			name:    "invalid cron schedule",
			toml:    "schema_version = 3\n[cron]\nschedule = \"99 99 99 99 99\"\n",
			wantSub: "cron.schedule",
		},
		{
			name:    "plaintext http base_url rejected",
			toml:    "schema_version = 3\n[general]\nbase_url = \"http://evil.example/ip-data\"\n",
			wantSub: "general.base_url",
		},
		{
			name:    "reserved npm group name rejected",
			toml:    "schema_version = 3\n[[npm_groups]]\nname = \"china\"\nregions = [\"gx\"]\nenabled = true\n",
			wantSub: "npm_groups[0].name",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ParseTOML(tc.toml)
			if err == nil {
				t.Fatalf("expected error containing %q, got nil", tc.wantSub)
			}
			if !strings.Contains(err.Error(), tc.wantSub) {
				t.Fatalf("error %q does not mention %q", err.Error(), tc.wantSub)
			}
		})
	}
}

func TestParseLegacyConfPureData(t *testing.T) {
	legacy := `
# legacy v2 geoip.conf
ENABLE_FW="yes"
LOCAL_ALLOW="yes"
IPV6_MODE="drop"
EXTRA_ALLOW="203.0.113.10 2001:db8::/32"
PROXY="http://user:pass$(touch /tmp/pwned)@127.0.0.1:7890"
ENABLE_NPM="yes"
NPM_OUT_DIR="/opt/nginx/config/data/geoip"
NPM_INCLUDE_PREFIX="/data/geoip"
NPM_ALL_PROVINCES="yes"
RULES=(
  "gx,gd|443,8080|on"
  "china|22|off"
)
PF_RULES=(
  "40588|192.168.5.14|same|both|nas|on"
)
`
	cfg, err := ParseLegacyConf(legacy)
	if err != nil {
		t.Fatalf("ParseLegacyConf failed: %v", err)
	}
	if !cfg.Firewall.Enabled || !cfg.NPM.Enabled {
		t.Fatalf("expected fw & npm enabled")
	}
	if len(cfg.FWRules) != 2 || len(cfg.PFRules) != 1 {
		t.Fatalf("unexpected rule counts: fw=%d pf=%d", len(cfg.FWRules), len(cfg.PFRules))
	}
	if cfg.FWRules[1].Enabled {
		t.Fatalf("expected second fw rule disabled")
	}
	if !strings.Contains(cfg.General.Proxy, "$(touch /tmp/pwned)") {
		t.Fatalf("expected literal proxy value preserved without execution, got %q", cfg.General.Proxy)
	}
}

func TestMigrateRejectsInvalidBoolWithKeyName(t *testing.T) {
	_, err := ParseLegacyConf("ENABLE_FW=\"true\"\n")
	if err == nil || !strings.Contains(err.Error(), "ENABLE_FW") {
		t.Fatalf("expected ENABLE_FW bool validation error, got: %v", err)
	}
}

func TestTOMLRejectsDuplicateKeysAndInvalidSemantics(t *testing.T) {
	if _, err := ParseTOML("schema_version = 3\n[firewall]\nenabled = true\nenabled = false\n"); err == nil {
		t.Fatalf("expected duplicate key error")
	}
	if _, err := ParseTOML("schema_version = 3\n[npm]\ninclude_prefix = \"relative/path\"\n"); err == nil {
		t.Fatalf("expected invalid include_prefix error")
	}
	if _, err := ParseTOML("schema_version = 3\n[firewall]\nssh_rollback_timeout = 5\n"); err == nil {
		t.Fatalf("expected out-of-range ssh_rollback_timeout error")
	}
}

func TestConfigValidationRejectsSchemaVersionAndFieldHoles(t *testing.T) {
	cases := []struct {
		name    string
		toml    string
		wantSub string
	}{
		{
			name:    "schema_version zero",
			toml:    "schema_version = 0\n",
			wantSub: "schema_version",
		},
		{
			name:    "schema_version future",
			toml:    "schema_version = 99\n",
			wantSub: "schema_version",
		},
		{
			name:    "relative npm out_dir",
			toml:    "schema_version = 3\n[npm]\nout_dir = \"relative/geoip\"\n",
			wantSub: "npm.out_dir",
		},
		{
			name:    "traversal npm out_dir",
			toml:    "schema_version = 3\n[npm]\nout_dir = \"/opt/../etc/geoip\"\n",
			wantSub: "npm.out_dir",
		},
		{
			name:    "empty host proxy",
			toml:    "schema_version = 3\n[general]\nproxy = \"http://\"\n",
			wantSub: "general.proxy",
		},
		{
			name:    "pf range to single port mismatch",
			toml:    "schema_version = 3\n[[pf_rules]]\nlisten_port = \"10000-10005\"\ntarget_host = \"192.168.1.2\"\ntarget_port = \"80\"\nproto = \"tcp\"\n",
			wantSub: "pf_rules[0].target_port",
		},
		{
			name:    "pf range length mismatch",
			toml:    "schema_version = 3\n[[pf_rules]]\nlisten_port = \"10000-10005\"\ntarget_host = \"192.168.1.2\"\ntarget_port = \"20000-20010\"\nproto = \"tcp\"\n",
			wantSub: "pf_rules[0].target_port",
		},
		{
			name:    "invalid cron schedule even when disabled",
			toml:    "schema_version = 3\n[cron]\nenabled = false\nschedule = \"not-a-cron\"\n",
			wantSub: "cron.schedule",
		},
		{
			name:    "empty host base_url with port",
			toml:    "schema_version = 3\n[general]\nbase_url = \"https://:443/data\"\n",
			wantSub: "general.base_url",
		},
		{
			name:    "empty host proxy with port",
			toml:    "schema_version = 3\n[general]\nproxy = \"http://:8080\"\n",
			wantSub: "general.proxy",
		},
		{
			name:    "npm enabled with empty include_prefix",
			toml:    "schema_version = 3\n[npm]\nenabled = true\ninclude_prefix = \"\"\n",
			wantSub: "npm.include_prefix",
		},
		{
			name:    "npm enabled docker with empty container",
			toml:    "schema_version = 3\n[npm]\nenabled = true\nruntime = \"docker\"\ncontainer = \"\"\n",
			wantSub: "npm.container",
		},
		{
			name:    "foreign base_url rejected",
			toml:    "schema_version = 3\n[general]\nbase_url = \"https://mirror.example.com/iplist/data\"\n",
			wantSub: "metowolf",
		},
		{
			name:    "base_url userinfo spoofing rejected",
			toml:    "schema_version = 3\n[general]\nbase_url = \"https://metowolf.github.io@evil.com/data\"\n",
			wantSub: "metowolf",
		},
		{
			name:    "extra_allow CIDR host bits rejected",
			toml:    "schema_version = 3\n[firewall]\nextra_allow = [\"1.2.3.4/24\"]\n",
			wantSub: "主机位",
		},
		{
			name:    "extra_allow loopback rejected",
			toml:    "schema_version = 3\n[firewall]\nextra_allow = [\"127.0.0.1\"]\n",
			wantSub: "extra_allow",
		},
		{
			name:    "extra_allow multicast CIDR rejected",
			toml:    "schema_version = 3\n[firewall]\nextra_allow = [\"224.0.0.0/4\"]\n",
			wantSub: "extra_allow",
		},
		{
			name:    "npm container whitelist rejects leading dot or symbol",
			toml:    "schema_version = 3\n[npm]\ncontainer = \"-badname\"\n",
			wantSub: "npm.container",
		},
		{
			name:    "cn region rejected with china hint",
			toml:    "schema_version = 3\n[[fw_rules]]\nregions = [\"cn\"]\nports = [\"443\"]\n",
			wantSub: "china",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ParseTOML(tc.toml)
			if err == nil {
				t.Fatalf("expected error containing %q, got nil", tc.wantSub)
			}
			if !strings.Contains(err.Error(), tc.wantSub) {
				t.Fatalf("expected error containing %q, got %q", tc.wantSub, err.Error())
			}
		})
	}
}

func TestMigrateDetailedWarningsAndDiscardedCount(t *testing.T) {
	legacy := `
BASE_URL="https://mirror.example.com/iplist/data"
NPM_CF_REALIP="yes"
garbage_line_without_eq
RULES=(
  "gx|443|on"
  "malformed_no_pipe"
)
`
	rep, err := ParseLegacyConfDetailed(legacy)
	if err != nil {
		t.Fatalf("ParseLegacyConfDetailed failed: %v", err)
	}
	if rep.Config.General.BaseURL != DefaultIPBaseURL {
		t.Fatalf("expected foreign BASE_URL reset to %q, got %q", DefaultIPBaseURL, rep.Config.General.BaseURL)
	}
	if rep.Discarded != 4 || len(rep.Warnings) != 4 {
		t.Fatalf("expected 4 discarded warnings, got discarded=%d warnings=%v", rep.Discarded, rep.Warnings)
	}

	if _, err := ParseLegacyConf("RULES=(\"cn|443|on\")\n"); err == nil || !strings.Contains(err.Error(), "china") {
		t.Fatalf("expected cn rule in legacy conf to error suggesting china, got: %v", err)
	}
}

func TestMirrorConfigAndValidation(t *testing.T) {
	norm, err := NormalizeMirror("https://hubproxy.wlyarlya.space/")
	if err != nil || norm != "https://hubproxy.wlyarlya.space" {
		t.Fatalf("unexpected NormalizeMirror: %q err=%v", norm, err)
	}
	if _, err := NormalizeMirror("http://hubproxy.example.com"); err == nil {
		t.Fatal("expected http mirror to be rejected")
	}
	if err := ValidateMetowolfBaseURL(DefaultMirrorIPBaseURL); err != nil {
		t.Fatalf("expected official raw.githubusercontent.com/metowolf/iplist URL allowed, got %v", err)
	}
	if err := ValidateMetowolfBaseURL("https://raw.githubusercontent.com/other/repo/main/data"); err == nil {
		t.Fatal("expected foreign raw.githubusercontent.com repo to be rejected")
	}

	u := "https://github.com/yellowdking/setip/releases/download/v3.3.0/checksums.txt"
	got := ApplyMirror(u, "https://hubproxy.wlyarlya.space/")
	want := "https://hubproxy.wlyarlya.space/" + u
	if got != want || ApplyMirror(got, "https://hubproxy.wlyarlya.space") != want {
		t.Fatalf("ApplyMirror mismatch: got=%q", got)
	}

	cfg := Default()
	cfg.General.Mirror = "https://hubproxy.wlyarlya.space/"
	if err := cfg.Validate(); err != nil {
		t.Fatalf("validate mirror failed: %v", err)
	}
	parsed, err := ParseTOML(cfg.RenderTOML())
	if err != nil {
		t.Fatalf("round-trip TOML with mirror failed: %v", err)
	}
	if parsed.General.Mirror != "https://hubproxy.wlyarlya.space" {
		t.Fatalf("expected normalized mirror persisted, got %q", parsed.General.Mirror)
	}
}

func TestTOMLV1StandardFeaturesAndDefaults(t *testing.T) {
	raw := "\ufeff# BOM + standard TOML v1.0.0 syntax\r\n" +
		"schema_version = 3\r\n" +
		"general.mirror = 'https://hubproxy.wlyarlya.space/'\r\n" +
		"\r\n" +
		"[firewall]\r\n" +
		"extra_allow = [\r\n" +
		"  '203.0.113.5', # inline comment\r\n" +
		"  \"2001:db8::/32\",\r\n" +
		"]\r\n" +
		"\r\n" +
		"[[fw_rules]]\r\n" +
		"regions = [\r\n" +
		"  \"gx\",\r\n" +
		"  \"gd\",\r\n" +
		"]\r\n" +
		"ports = [\"443\", \"8000-8010\",]\r\n" +
		"\r\n" +
		"[[pf_rules]]\r\n" +
		"listen_port = \"40588\"\r\n" +
		"target_host = \"192.168.5.14\"\r\n" +
		"target_port = \"same\"\r\n" +
		"\r\n" +
		"[[npm_groups]]\r\n" +
		"name = \"gx_gd\"\r\n" +
		"regions = [\"gx\", \"gd\"]\r\n"

	cfg, err := ParseTOML(raw)
	if err != nil {
		t.Fatalf("ParseTOML standard v1.0.0 failed: %v", err)
	}
	if cfg.General.Mirror != "https://hubproxy.wlyarlya.space" {
		t.Fatalf("mirror mismatch: %q", cfg.General.Mirror)
	}
	if len(cfg.Firewall.ExtraAllow) != 2 || cfg.Firewall.ExtraAllow[0] != "203.0.113.5" {
		t.Fatalf("extra_allow mismatch: %v", cfg.Firewall.ExtraAllow)
	}
	if len(cfg.FWRules) != 1 || !cfg.FWRules[0].Enabled || len(cfg.FWRules[0].Regions) != 2 {
		t.Fatalf("fw_rules default enabled mismatch: %+v", cfg.FWRules)
	}
	if len(cfg.PFRules) != 1 || !cfg.PFRules[0].Enabled || cfg.PFRules[0].Proto != "tcp" {
		t.Fatalf("pf_rules default proto/enabled mismatch: %+v", cfg.PFRules)
	}
	if len(cfg.NPMGroups) != 1 || !cfg.NPMGroups[0].Enabled {
		t.Fatalf("npm_groups default enabled mismatch: %+v", cfg.NPMGroups)
	}

	// Explicit empty proto must still be rejected rather than defaulted.
	if _, err := ParseTOML("schema_version = 3\n[[pf_rules]]\nlisten_port = \"443\"\ntarget_host = \"192.168.1.2\"\ntarget_port = \"same\"\nproto = \"\"\n"); err == nil {
		t.Fatal("expected explicit empty proto to fail validation")
	}
	// Unknown table and unknown array-of-tables must be rejected.
	if _, err := ParseTOML("schema_version = 3\n[unknown_sec]\nfoo = 1\n"); err == nil || !strings.Contains(err.Error(), "unknown_sec") {
		t.Fatalf("expected unknown section error, got: %v", err)
	}
	if _, err := ParseTOML("schema_version = 3\n[[unknown_arr]]\nfoo = 1\n"); err == nil || !strings.Contains(err.Error(), "unknown_arr") {
		t.Fatalf("expected unknown array section error, got: %v", err)
	}
	// Duplicate section must be rejected.
	if _, err := ParseTOML("schema_version = 3\n[general]\nproxy = \"\"\n[general]\nmirror = \"\"\n"); err == nil {
		t.Fatal("expected duplicate section error")
	}
}

func TestRenderTOMLFormatFlatAndExplicit(t *testing.T) {
	cfg := Default()
	cfg.General.Mirror = "https://hubproxy.wlyarlya.space"
	cfg.FWRules = []FWRule{{Regions: []string{"gx"}, Ports: []string{"443"}, Enabled: true}}
	rendered := cfg.RenderTOML()

	for _, want := range []string{
		"# setip v3 配置文件\n",
		"schema_version = 3\n",
		"\n[general]\n",
		"mirror = \"https://hubproxy.wlyarlya.space\"\n",
		"\n[firewall]\n",
		"extra_allow = []\n",
		"\n[[fw_rules]]\n",
	} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("RenderTOML missing expected segment %q:\n%s", want, rendered)
		}
	}
	// Ensure no leading indentation on keys so simple line-based readers stay compatible.
	for _, line := range strings.Split(rendered, "\n") {
		if strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t") {
			t.Fatalf("unexpected leading indentation in RenderTOML line %q:\n%s", line, rendered)
		}
	}
}
