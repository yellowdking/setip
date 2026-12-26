package config

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/BurntSushi/toml"
)

const (
	DefaultRepo            = "yellowdking/setip"
	DefaultIPBaseURL       = "https://metowolf.github.io/iplist/data"
	DefaultMirrorIPBaseURL = "https://raw.githubusercontent.com/metowolf/iplist/master/data"
	DefaultCron            = "30 4 * * 2"
	DefaultSSHTimeout      = 60
	DefaultNPMOutDir       = "/opt/npm/data/geoip"
	DefaultNPMPrefix       = "/data/geoip"
	DefaultNPMCont         = "npm"
	SchemaVersion          = 3
)

// Config is the strongly-typed v3 TOML configuration.
type Config struct {
	SchemaVersion int            `json:"schema_version" toml:"schema_version"`
	General       GeneralConfig  `json:"general" toml:"general"`
	Firewall      FirewallConfig `json:"firewall" toml:"firewall"`
	Forward       ForwardConfig  `json:"forward" toml:"forward"`
	NPM           NPMConfig      `json:"npm" toml:"npm"`
	Cron          CronConfig     `json:"cron" toml:"cron"`
	FWRules       []FWRule       `json:"fw_rules" toml:"fw_rules,omitempty"`
	PFRules       []PFRule       `json:"pf_rules" toml:"pf_rules,omitempty"`
	NPMGroups     []NPMGroup     `json:"npm_groups" toml:"npm_groups,omitempty"`
}

type GeneralConfig struct {
	Proxy   string `json:"proxy" toml:"proxy"`
	Mirror  string `json:"mirror" toml:"mirror"`
	BaseURL string `json:"base_url" toml:"base_url"`
}

type FirewallConfig struct {
	Enabled            bool     `json:"enabled" toml:"enabled"`
	LocalAllow         bool     `json:"local_allow" toml:"local_allow"`
	IPv6Mode           string   `json:"ipv6_mode" toml:"ipv6_mode"` // drop | ignore | allow
	ExtraAllow         []string `json:"extra_allow" toml:"extra_allow"`
	SSHRollback        bool     `json:"ssh_rollback" toml:"ssh_rollback"`
	SSHRollbackTimeout int      `json:"ssh_rollback_timeout" toml:"ssh_rollback_timeout"`
}

type ForwardConfig struct {
	Enabled bool `json:"enabled" toml:"enabled"`
	DNSCron bool `json:"dns_cron" toml:"dns_cron"`
}

type NPMConfig struct {
	Enabled       bool   `json:"enabled" toml:"enabled"`
	Runtime       string `json:"runtime" toml:"runtime"` // auto | docker | podman | native
	Container     string `json:"container" toml:"container"`
	OutDir        string `json:"out_dir" toml:"out_dir"`
	IncludePrefix string `json:"include_prefix" toml:"include_prefix"`
	AllProvinces  bool   `json:"all_provinces" toml:"all_provinces"`
}

type CronConfig struct {
	Enabled  bool   `json:"enabled" toml:"enabled"`
	Schedule string `json:"schedule" toml:"schedule"`
}

type FWRule struct {
	Regions []string `json:"regions" toml:"regions"`
	Ports   []string `json:"ports" toml:"ports"`
	Enabled bool     `json:"enabled" toml:"enabled"`
}

type PFRule struct {
	ListenPort string `json:"listen_port" toml:"listen_port"`
	TargetHost string `json:"target_host" toml:"target_host"`
	TargetPort string `json:"target_port" toml:"target_port"` // port, range, or "same"
	Proto      string `json:"proto" toml:"proto"`             // tcp | udp | both
	Label      string `json:"label" toml:"label"`
	Enabled    bool   `json:"enabled" toml:"enabled"`
}

type NPMGroup struct {
	Name    string   `json:"name" toml:"name"`
	Regions []string `json:"regions" toml:"regions"`
	Enabled bool     `json:"enabled" toml:"enabled"`
}

// Default returns a safe, valid default Config.
func Default() *Config {
	return &Config{
		SchemaVersion: SchemaVersion,
		General: GeneralConfig{
			BaseURL: DefaultIPBaseURL,
		},
		Firewall: FirewallConfig{
			Enabled:            true,
			LocalAllow:         true,
			IPv6Mode:           "drop",
			SSHRollback:        true,
			SSHRollbackTimeout: DefaultSSHTimeout,
		},
		Forward: ForwardConfig{
			Enabled: true,
			DNSCron: true,
		},
		NPM: NPMConfig{
			Enabled:       false,
			Runtime:       "auto",
			Container:     DefaultNPMCont,
			OutDir:        DefaultNPMOutDir,
			IncludePrefix: DefaultNPMPrefix,
			AllProvinces:  true,
		},
		Cron: CronConfig{
			Enabled:  true,
			Schedule: DefaultCron,
		},
	}
}

// Load reads and strictly parses a TOML config file (rejecting symlinks and unknown keys).
func Load(path string) (*Config, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("配置文件不能为符号链接: %s", path)
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("配置路径不是普通文件: %s", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseTOML(string(raw))
}

type rawTOMLConfig struct {
	SchemaVersion int            `toml:"schema_version"`
	General       GeneralConfig  `toml:"general"`
	Firewall      FirewallConfig `toml:"firewall"`
	Forward       ForwardConfig  `toml:"forward"`
	NPM           NPMConfig      `toml:"npm"`
	Cron          CronConfig     `toml:"cron"`
	FWRules       []rawFWRule    `toml:"fw_rules"`
	PFRules       []rawPFRule    `toml:"pf_rules"`
	NPMGroups     []rawNPMGroup  `toml:"npm_groups"`
}

type rawFWRule struct {
	Regions []string `toml:"regions"`
	Ports   []string `toml:"ports"`
	Enabled *bool    `toml:"enabled"`
}

type rawPFRule struct {
	ListenPort string  `toml:"listen_port"`
	TargetHost string  `toml:"target_host"`
	TargetPort string  `toml:"target_port"`
	Proto      *string `toml:"proto"`
	Label      string  `toml:"label"`
	Enabled    *bool   `toml:"enabled"`
}

type rawNPMGroup struct {
	Name    string   `toml:"name"`
	Regions []string `toml:"regions"`
	Enabled *bool    `toml:"enabled"`
}

// ParseTOML parses standard TOML v1.0.0 into Config with strict unknown-key rejection and semantic validation.
func ParseTOML(text string) (*Config, error) {
	text = strings.TrimPrefix(text, "\ufeff")
	cfg := Default()
	raw := rawTOMLConfig{
		SchemaVersion: cfg.SchemaVersion,
		General:       cfg.General,
		Firewall:      cfg.Firewall,
		Forward:       cfg.Forward,
		NPM:           cfg.NPM,
		Cron:          cfg.Cron,
	}

	md, err := toml.Decode(text, &raw)
	if err != nil {
		var pe toml.ParseError
		if errors.As(err, &pe) {
			return nil, fmt.Errorf("第 %d 行: %s", pe.Position.Line, pe.Message)
		}
		return nil, fmt.Errorf("TOML 解析失败: %w", err)
	}
	if undecoded := md.Undecoded(); len(undecoded) > 0 {
		keys := make([]string, len(undecoded))
		for i, k := range undecoded {
			keys[i] = k.String()
		}
		return nil, fmt.Errorf("未知配置键: %s", strings.Join(keys, ", "))
	}

	cfg.SchemaVersion = raw.SchemaVersion
	cfg.General = raw.General
	cfg.Firewall = raw.Firewall
	cfg.Forward = raw.Forward
	cfg.NPM = raw.NPM
	cfg.Cron = raw.Cron

	if len(raw.FWRules) > 0 {
		cfg.FWRules = make([]FWRule, len(raw.FWRules))
		for i, r := range raw.FWRules {
			enabled := true
			if r.Enabled != nil {
				enabled = *r.Enabled
			}
			cfg.FWRules[i] = FWRule{
				Regions: r.Regions,
				Ports:   r.Ports,
				Enabled: enabled,
			}
		}
	}
	if len(raw.PFRules) > 0 {
		cfg.PFRules = make([]PFRule, len(raw.PFRules))
		for i, r := range raw.PFRules {
			proto := "tcp"
			if r.Proto != nil {
				proto = *r.Proto
			}
			enabled := true
			if r.Enabled != nil {
				enabled = *r.Enabled
			}
			cfg.PFRules[i] = PFRule{
				ListenPort: r.ListenPort,
				TargetHost: r.TargetHost,
				TargetPort: r.TargetPort,
				Proto:      proto,
				Label:      r.Label,
				Enabled:    enabled,
			}
		}
	}
	if len(raw.NPMGroups) > 0 {
		cfg.NPMGroups = make([]NPMGroup, len(raw.NPMGroups))
		for i, g := range raw.NPMGroups {
			enabled := true
			if g.Enabled != nil {
				enabled = *g.Enabled
			}
			cfg.NPMGroups[i] = NPMGroup{
				Name:    g.Name,
				Regions: g.Regions,
				Enabled: enabled,
			}
		}
	}

	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	return cfg, nil
}

// RenderTOML serializes Config into clean, deterministic TOML v1.0.0.
func (c *Config) RenderTOML() string {
	out := *c
	out.SchemaVersion = SchemaVersion
	if out.Firewall.ExtraAllow == nil {
		out.Firewall.ExtraAllow = []string{}
	}

	var b strings.Builder
	b.WriteString("# setip v3 配置文件\n")
	enc := toml.NewEncoder(&b)
	enc.Indent = ""
	if err := enc.Encode(out); err != nil {
		panic(fmt.Sprintf("config.RenderTOML encode failed: %v", err))
	}
	return b.String()
}

// Save atomically writes Config as 0600 TOML after semantic validation.
func (c *Config) Save(path string) error {
	if err := c.Validate(); err != nil {
		return err
	}
	if fi, err := os.Lstat(path); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || fi.IsDir() {
			return fmt.Errorf("拒绝覆盖符号链接或目录: %s", path)
		}
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".config.toml.tmp.*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.WriteString(c.RenderTOML()); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	ok = true
	return nil
}
