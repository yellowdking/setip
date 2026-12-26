package config

import (
	"fmt"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"github.com/yellowdking/setip/internal/region"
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
	SchemaVersion int            `json:"schema_version"`
	General       GeneralConfig  `json:"general"`
	Firewall      FirewallConfig `json:"firewall"`
	Forward       ForwardConfig  `json:"forward"`
	NPM           NPMConfig      `json:"npm"`
	Cron          CronConfig     `json:"cron"`
	FWRules       []FWRule       `json:"fw_rules"`
	PFRules       []PFRule       `json:"pf_rules"`
	NPMGroups     []NPMGroup     `json:"npm_groups"`
}

type GeneralConfig struct {
	Proxy   string `json:"proxy"`
	Mirror  string `json:"mirror"`
	BaseURL string `json:"base_url"`
}

type FirewallConfig struct {
	Enabled            bool     `json:"enabled"`
	LocalAllow         bool     `json:"local_allow"`
	IPv6Mode           string   `json:"ipv6_mode"` // drop | ignore | allow
	ExtraAllow         []string `json:"extra_allow"`
	SSHRollback        bool     `json:"ssh_rollback"`
	SSHRollbackTimeout int      `json:"ssh_rollback_timeout"`
}

type ForwardConfig struct {
	Enabled bool `json:"enabled"`
	DNSCron bool `json:"dns_cron"`
}

type NPMConfig struct {
	Enabled       bool   `json:"enabled"`
	Runtime       string `json:"runtime"` // auto | docker | podman | native
	Container     string `json:"container"`
	OutDir        string `json:"out_dir"`
	IncludePrefix string `json:"include_prefix"`
	AllProvinces  bool   `json:"all_provinces"`
}

type CronConfig struct {
	Enabled  bool   `json:"enabled"`
	Schedule string `json:"schedule"`
}

type FWRule struct {
	Regions []string `json:"regions"`
	Ports   []string `json:"ports"`
	Enabled bool     `json:"enabled"`
}

type PFRule struct {
	ListenPort string `json:"listen_port"`
	TargetHost string `json:"target_host"`
	TargetPort string `json:"target_port"` // port, range, or "same"
	Proto      string `json:"proto"`       // tcp | udp | both
	Label      string `json:"label"`
	Enabled    bool   `json:"enabled"`
}

type NPMGroup struct {
	Name    string   `json:"name"`
	Regions []string `json:"regions"`
	Enabled bool     `json:"enabled"`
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

var (
	npmGroupRe = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_-]{0,62}$`)
	pfLabelRe  = regexp.MustCompile(`^[^\x00-\x1f\x7f"'\` + "`" + `|;&${}()<>\\]{1,64}$`)
	domainRe   = regexp.MustCompile(`^[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?)*$`)
)

// ValidatePortOrRange validates a single port (1-65535) or range (start-end).
func ValidatePortOrRange(spec string) (int, int, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return 0, 0, fmt.Errorf("端口不能为空")
	}
	if strings.Contains(s, "-") {
		parts := strings.Split(s, "-")
		if len(parts) != 2 {
			return 0, 0, fmt.Errorf("无效端口范围: %q", spec)
		}
		a, err1 := parseStrictPort(parts[0])
		b, err2 := parseStrictPort(parts[1])
		if err1 != nil || err2 != nil || a >= b {
			return 0, 0, fmt.Errorf("无效端口范围: %q", spec)
		}
		return a, b, nil
	}
	p, err := parseStrictPort(s)
	if err != nil {
		return 0, 0, err
	}
	return p, p, nil
}

func parseStrictPort(s string) (int, error) {
	if s == "" || (len(s) > 1 && s[0] == '0') {
		return 0, fmt.Errorf("无效端口: %q", s)
	}
	v, err := strconv.Atoi(s)
	if err != nil || v < 1 || v > 65535 {
		return 0, fmt.Errorf("端口超出范围 (1-65535): %q", s)
	}
	return v, nil
}

// ValidatePFHost validates an IPv4 address or normalized DNS hostname.
func ValidatePFHost(host string) error {
	h := strings.TrimSpace(host)
	if h == "" || len(h) > 253 {
		return fmt.Errorf("目标主机无效: %q", host)
	}
	if addr, err := netip.ParseAddr(h); err == nil {
		if !addr.Is4() {
			return fmt.Errorf("端口转发目标仅支持 IPv4: %q", host)
		}
		b := addr.As4()
		if b[0] == 0 || b[0] == 127 || (b[0] == 169 && b[1] == 254) || b[0] >= 224 {
			return fmt.Errorf("禁止使用保留/回环/多播地址作为转发目标: %q", host)
		}
		return nil
	}
	low := strings.TrimSuffix(strings.ToLower(h), ".")
	if low == "" || !strings.Contains(low, ".") || !domainRe.MatchString(low) {
		return fmt.Errorf("无效的目标域名: %q", host)
	}
	return nil
}

// ValidatePFLabel validates a port-forwarding label.
func ValidatePFLabel(label string) error {
	if !pfLabelRe.MatchString(label) {
		return fmt.Errorf("备注名包含非法字符或超长: %q", label)
	}
	return nil
}

// ValidateNPMGroupName validates a custom NPM group name.
func ValidateNPMGroupName(name string) error {
	if !npmGroupRe.MatchString(name) {
		return fmt.Errorf("NPM 组名仅允许字母/数字/下划线/连字符: %q", name)
	}
	if _, err := strconv.Atoi(name); err == nil {
		return fmt.Errorf("NPM 组名不能为纯数字: %q", name)
	}
	if region.IsReservedNPMName(name) {
		return fmt.Errorf("NPM 组名与保留地区名冲突: %q", name)
	}
	return nil
}

// ValidateHTTPSURL ensures a URL is strictly https:// with a valid hostname and no control/quote chars.
func ValidateHTTPSURL(raw string) error {
	if !strings.HasPrefix(raw, "https://") {
		return fmt.Errorf("必须使用 https:// 地址: %q", raw)
	}
	for _, r := range raw {
		if r <= 0x20 || r == 0x7f || r == '"' || r == '\'' {
			return fmt.Errorf("URL 包含非法字符: %q", raw)
		}
	}
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("URL 格式无效: %w", err)
	}
	if u.Scheme != "https" || strings.TrimSpace(u.Hostname()) == "" {
		return fmt.Errorf("URL 缺少有效主机名: %q", raw)
	}
	return nil
}

var (
	containerNameRe   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$`)
	specialAllowCIDRs = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"),
		netip.MustParsePrefix("127.0.0.0/8"),
		netip.MustParsePrefix("169.254.0.0/16"),
		netip.MustParsePrefix("224.0.0.0/4"),
		netip.MustParsePrefix("240.0.0.0/4"),
		netip.MustParsePrefix("::/128"),
		netip.MustParsePrefix("::1/128"),
		netip.MustParsePrefix("::ffff:0:0/96"),
		netip.MustParsePrefix("fe80::/10"),
		netip.MustParsePrefix("ff00::/8"),
	}
)

// ValidateMetowolfBaseURL restricts base_url to official metowolf iplist endpoints.
func ValidateMetowolfBaseURL(raw string) error {
	if err := ValidateHTTPSURL(raw); err != nil {
		return err
	}
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("URL 格式无效: %w", err)
	}
	if u.User != nil {
		return fmt.Errorf("base_url 禁止包含用户信息: %q", raw)
	}
	host := strings.ToLower(u.Hostname())
	if host == "metowolf.github.io" {
		return nil
	}
	if host == "raw.githubusercontent.com" && strings.HasPrefix(u.Path, "/metowolf/iplist/") {
		return nil
	}
	return fmt.Errorf("仅允许官方 metowolf.github.io 或 raw.githubusercontent.com/metowolf/iplist 数据源: %q", raw)
}

// NormalizeMirror validates and trims a GitHub mirror prefix URL (e.g. https://hubproxy.example.com).
func NormalizeMirror(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", nil
	}
	if err := ValidateHTTPSURL(s); err != nil {
		return "", err
	}
	u, err := url.Parse(s)
	if err != nil {
		return "", fmt.Errorf("加速地址无效: %w", err)
	}
	if u.User != nil {
		return "", fmt.Errorf("加速地址禁止包含用户信息: %q", s)
	}
	return strings.TrimRight(s, "/"), nil
}

// ApplyMirror prepends mirror prefix to rawURL idempotently.
func ApplyMirror(rawURL, mirror string) string {
	m := strings.TrimRight(strings.TrimSpace(mirror), "/")
	if m == "" {
		return rawURL
	}
	if strings.HasPrefix(rawURL, m+"/") {
		return rawURL
	}
	return m + "/" + rawURL
}

// ValidateExtraAllowItem validates a single IPv4/IPv6 IP or CIDR entry (rejecting host bits, /0, < /8 for v4, and special ranges).
func ValidateExtraAllowItem(item string) error {
	s := strings.TrimSpace(item)
	if s == "" {
		return fmt.Errorf("空白白名单条目")
	}
	if strings.Contains(s, "/") {
		pfx, err := netip.ParsePrefix(s)
		if err != nil {
			return fmt.Errorf("无效 CIDR: %q", s)
		}
		if pfx.Masked() != pfx {
			return fmt.Errorf("CIDR 网段不能包含主机位 (%s 应为 %s): %q", s, pfx.Masked().String(), s)
		}
		if pfx.Bits() == 0 {
			return fmt.Errorf("禁止使用 /0 全网放行: %q", s)
		}
		if pfx.Addr().Is4() && pfx.Bits() < 8 {
			return fmt.Errorf("禁止使用小于 /8 的超大 IPv4 网段: %q", s)
		}
		if err := validateAllowAddr(pfx.Addr(), s); err != nil {
			return err
		}
		for _, sp := range specialAllowCIDRs {
			if pfx.Addr().Is4() == sp.Addr().Is4() && pfx.Overlaps(sp) {
				return fmt.Errorf("禁止将特殊/保留网段 (%s) 加入 extra_allow: %q", sp.String(), s)
			}
		}
		return nil
	}
	addr, err := netip.ParseAddr(s)
	if err != nil {
		return fmt.Errorf("无效 IP 地址: %q", s)
	}
	return validateAllowAddr(addr, s)
}

func validateAllowAddr(addr netip.Addr, raw string) error {
	if addr.Is4In6() {
		return fmt.Errorf("禁止使用 IPv4 映射 IPv6 地址: %q", raw)
	}
	if !addr.IsGlobalUnicast() {
		return fmt.Errorf("禁止将非全局单播地址（回环/未指定/链路本地/组播）加入 extra_allow: %q", raw)
	}
	for _, sp := range specialAllowCIDRs {
		if addr.Is4() == sp.Addr().Is4() && sp.Contains(addr) {
			return fmt.Errorf("禁止将特殊/保留地址 (%s) 加入 extra_allow: %q", sp.String(), raw)
		}
	}
	return nil
}

// ValidateCronSchedule checks a standard 5-field cron expression.
func ValidateCronSchedule(expr string) error {
	fields := strings.Fields(expr)
	if len(fields) != 5 {
		return fmt.Errorf("cron 表达式必须为 5 段: %q", expr)
	}
	bounds := [5][2]int{{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 7}}
	for i, f := range fields {
		if err := validateCronField(f, bounds[i][0], bounds[i][1]); err != nil {
			return fmt.Errorf("cron 第 %d 段无效 (%q): %w", i+1, f, err)
		}
	}
	return nil
}

func validateCronField(field string, minV, maxV int) error {
	for _, part := range strings.Split(field, ",") {
		if part == "" {
			return fmt.Errorf("空分段")
		}
		stepParts := strings.Split(part, "/")
		if len(stepParts) > 2 {
			return fmt.Errorf("非法步长")
		}
		if len(stepParts) == 2 {
			step, err := strconv.Atoi(stepParts[1])
			if err != nil || step < 1 || step > maxV {
				return fmt.Errorf("步长超出范围")
			}
		}
		base := stepParts[0]
		if base == "*" {
			continue
		}
		if strings.Contains(base, "-") {
			rng := strings.Split(base, "-")
			if len(rng) != 2 {
				return fmt.Errorf("非法区间")
			}
			a, err1 := strconv.Atoi(rng[0])
			b, err2 := strconv.Atoi(rng[1])
			if err1 != nil || err2 != nil || a < minV || b > maxV || a > b {
				return fmt.Errorf("区间越界")
			}
			continue
		}
		v, err := strconv.Atoi(base)
		if err != nil || v < minV || v > maxV {
			return fmt.Errorf("数值越界")
		}
	}
	return nil
}

// Validate performs full semantic validation on Config, returning exact field diagnostics.
func (c *Config) Validate() error {
	if c.SchemaVersion != SchemaVersion {
		return fmt.Errorf("schema_version 不支持 (%d，期望 %d)", c.SchemaVersion, SchemaVersion)
	}
	if c.General.BaseURL == "" {
		c.General.BaseURL = DefaultIPBaseURL
	}
	if err := ValidateMetowolfBaseURL(c.General.BaseURL); err != nil {
		return fmt.Errorf("general.base_url: %w", err)
	}
	if c.General.Mirror != "" {
		norm, err := NormalizeMirror(c.General.Mirror)
		if err != nil {
			return fmt.Errorf("general.mirror: %w", err)
		}
		c.General.Mirror = norm
	}
	if c.General.Proxy != "" {
		if strings.ContainsAny(c.General.Proxy, "\r\n\x00") {
			return fmt.Errorf("general.proxy 包含非法换行或空字符: %q", c.General.Proxy)
		}
		lowP := strings.ToLower(c.General.Proxy)
		var rest string
		switch {
		case strings.HasPrefix(lowP, "http://"):
			rest = c.General.Proxy[len("http://"):]
		case strings.HasPrefix(lowP, "https://"):
			rest = c.General.Proxy[len("https://"):]
		case strings.HasPrefix(lowP, "socks5://"):
			rest = c.General.Proxy[len("socks5://"):]
		case strings.HasPrefix(lowP, "socks5h://"):
			rest = c.General.Proxy[len("socks5h://"):]
		default:
			return fmt.Errorf("general.proxy 协议无效（仅支持 http/https/socks5/socks5h）: %q", c.General.Proxy)
		}
		hostPart := rest
		if at := strings.LastIndexByte(hostPart, '@'); at >= 0 {
			hostPart = hostPart[at+1:]
		}
		if slash := strings.IndexByte(hostPart, '/'); slash >= 0 {
			hostPart = hostPart[:slash]
		}
		hostOnly := hostPart
		if strings.HasPrefix(hostPart, "[") {
			if rb := strings.IndexByte(hostPart, ']'); rb > 1 {
				hostOnly = hostPart[1:rb]
			} else {
				hostOnly = ""
			}
		} else if colon := strings.LastIndexByte(hostPart, ':'); colon >= 0 {
			hostOnly = hostPart[:colon]
		}
		if strings.TrimSpace(hostOnly) == "" || strings.ContainsAny(hostPart, " \t\r\n") {
			return fmt.Errorf("general.proxy 缺少有效主机地址: %q", c.General.Proxy)
		}
	}
	switch c.Firewall.IPv6Mode {
	case "drop", "ignore", "allow":
	default:
		return fmt.Errorf("firewall.ipv6_mode 无效（仅允许 drop/ignore/allow）: %q", c.Firewall.IPv6Mode)
	}
	if c.Firewall.SSHRollbackTimeout < 15 || c.Firewall.SSHRollbackTimeout > 600 {
		return fmt.Errorf("firewall.ssh_rollback_timeout 超出范围 (15-600): %d", c.Firewall.SSHRollbackTimeout)
	}
	for _, item := range c.Firewall.ExtraAllow {
		if err := ValidateExtraAllowItem(item); err != nil {
			return fmt.Errorf("firewall.extra_allow: %w", err)
		}
	}
	switch c.NPM.Runtime {
	case "auto", "docker", "podman", "native":
	default:
		return fmt.Errorf("npm.runtime 无效（仅允许 auto/docker/podman/native）: %q", c.NPM.Runtime)
	}
	if c.NPM.Enabled && strings.TrimSpace(c.NPM.OutDir) == "" {
		return fmt.Errorf("npm.out_dir 不能为空")
	}
	if c.NPM.Enabled && strings.TrimSpace(c.NPM.IncludePrefix) == "" {
		return fmt.Errorf("npm.include_prefix 不能为空")
	}
	if c.NPM.Enabled && (c.NPM.Runtime == "docker" || c.NPM.Runtime == "podman") && strings.TrimSpace(c.NPM.Container) == "" {
		return fmt.Errorf("npm.container 在容器模式下不能为空")
	}
	if c.NPM.OutDir != "" {
		if !strings.HasPrefix(c.NPM.OutDir, "/") || strings.Contains(c.NPM.OutDir, "..") || strings.ContainsAny(c.NPM.OutDir, " \t\r\n;\"'") {
			return fmt.Errorf("npm.out_dir 无效（须以 / 开头且不含 .. 或空白）: %q", c.NPM.OutDir)
		}
	}
	if c.NPM.IncludePrefix != "" {
		if !strings.HasPrefix(c.NPM.IncludePrefix, "/") || strings.Contains(c.NPM.IncludePrefix, "..") || strings.ContainsAny(c.NPM.IncludePrefix, " \t\r\n;\"'") {
			return fmt.Errorf("npm.include_prefix 无效（须以 / 开头且不含 .. 或空白）: %q", c.NPM.IncludePrefix)
		}
	}
	if c.NPM.Container != "" && !containerNameRe.MatchString(c.NPM.Container) {
		return fmt.Errorf("npm.container 名称格式无效（仅允许字母/数字开头及 _.-，最长 128 字符）: %q", c.NPM.Container)
	}
	if c.Cron.Enabled || strings.TrimSpace(c.Cron.Schedule) != "" {
		if err := ValidateCronSchedule(c.Cron.Schedule); err != nil {
			return fmt.Errorf("cron.schedule: %w", err)
		}
	}
	for i, r := range c.FWRules {
		if len(r.Regions) == 0 {
			return fmt.Errorf("fw_rules[%d].regions 不能为空", i)
		}
		for _, tok := range r.Regions {
			if _, err := region.ResolveToken(tok); err != nil {
				return fmt.Errorf("fw_rules[%d].regions: %w", i, err)
			}
		}
		if len(r.Ports) == 0 {
			return fmt.Errorf("fw_rules[%d].ports 不能为空", i)
		}
		for _, p := range r.Ports {
			if _, _, err := ValidatePortOrRange(p); err != nil {
				return fmt.Errorf("fw_rules[%d].ports: %w", i, err)
			}
		}
	}
	for i, r := range c.PFRules {
		ls, le, err := ValidatePortOrRange(r.ListenPort)
		if err != nil {
			return fmt.Errorf("pf_rules[%d].listen_port: %w", i, err)
		}
		if err := ValidatePFHost(r.TargetHost); err != nil {
			return fmt.Errorf("pf_rules[%d].target_host: %w", i, err)
		}
		if !strings.EqualFold(r.TargetPort, "same") {
			ts, te, err := ValidatePortOrRange(r.TargetPort)
			if err != nil {
				return fmt.Errorf("pf_rules[%d].target_port: %w", i, err)
			}
			if (le-ls) != (te-ts) || (le-ls) > 256 {
				return fmt.Errorf("pf_rules[%d].target_port 端口段长度与 listen_port 不匹配或超过 256 (%s -> %s)", i, r.ListenPort, r.TargetPort)
			}
		}
		switch r.Proto {
		case "tcp", "udp", "both":
		default:
			return fmt.Errorf("pf_rules[%d].proto 无效（仅允许 tcp/udp/both）: %q", i, r.Proto)
		}
		if r.Label != "" {
			if err := ValidatePFLabel(r.Label); err != nil {
				return fmt.Errorf("pf_rules[%d].label: %w", i, err)
			}
		}
	}
	seenGroups := map[string]bool{}
	for i, g := range c.NPMGroups {
		if err := ValidateNPMGroupName(g.Name); err != nil {
			return fmt.Errorf("npm_groups[%d].name: %w", i, err)
		}
		low := strings.ToLower(g.Name)
		if seenGroups[low] {
			return fmt.Errorf("npm_groups[%d].name 重复（忽略大小写）: %q", i, g.Name)
		}
		seenGroups[low] = true
		if len(g.Regions) == 0 {
			return fmt.Errorf("npm_groups[%d].regions 不能为空", i)
		}
		for _, tok := range g.Regions {
			if _, err := region.ResolveToken(tok); err != nil {
				return fmt.Errorf("npm_groups[%d].regions: %w", i, err)
			}
		}
	}
	return nil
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

// ParseTOML parses setip's strict TOML subset with exact line/key error diagnostics.
func ParseTOML(text string) (*Config, error) {
	text = strings.TrimPrefix(text, "\ufeff")
	cfg := Default()
	section := ""
	seenSections := map[string]bool{}
	seenKeys := map[string]bool{}
	var curFW *FWRule
	var curPF *PFRule
	var curNPM *NPMGroup

	lines := strings.Split(text, "\n")
	for idx, rawLine := range lines {
		lineno := idx + 1
		line := strings.TrimSpace(strings.TrimSuffix(rawLine, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[[") && strings.HasSuffix(line, "]]") {
			name := strings.TrimSpace(line[2 : len(line)-2])
			curFW, curPF, curNPM = nil, nil, nil
			seenKeys = map[string]bool{}
			switch name {
			case "fw_rules":
				cfg.FWRules = append(cfg.FWRules, FWRule{Enabled: true})
				curFW = &cfg.FWRules[len(cfg.FWRules)-1]
				section = "[[fw_rules]]"
			case "pf_rules":
				cfg.PFRules = append(cfg.PFRules, PFRule{Proto: "tcp", Enabled: true})
				curPF = &cfg.PFRules[len(cfg.PFRules)-1]
				section = "[[pf_rules]]"
			case "npm_groups":
				cfg.NPMGroups = append(cfg.NPMGroups, NPMGroup{Enabled: true})
				curNPM = &cfg.NPMGroups[len(cfg.NPMGroups)-1]
				section = "[[npm_groups]]"
			default:
				return nil, fmt.Errorf("第 %d 行: 未知数组节 [[%s]]", lineno, name)
			}
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			name := strings.TrimSpace(line[1 : len(line)-1])
			curFW, curPF, curNPM = nil, nil, nil
			if seenSections[name] {
				return nil, fmt.Errorf("第 %d 行: 重复配置节 [%s]", lineno, name)
			}
			seenSections[name] = true
			seenKeys = map[string]bool{}
			switch name {
			case "general", "firewall", "forward", "npm", "cron":
				section = name
			default:
				return nil, fmt.Errorf("第 %d 行: 未知配置节 [%s]", lineno, name)
			}
			continue
		}
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			return nil, fmt.Errorf("第 %d 行: 语法错误（缺少 '='）", lineno)
		}
		key := strings.TrimSpace(line[:eq])
		if seenKeys[key] {
			return nil, fmt.Errorf("第 %d 行 (%s.%s): 重复键名", lineno, section, key)
		}
		seenKeys[key] = true
		valRaw := stripTOMLComment(strings.TrimSpace(line[eq+1:]))

		if err := assignTOMLKey(cfg, section, curFW, curPF, curNPM, key, valRaw); err != nil {
			return nil, fmt.Errorf("第 %d 行 (%s.%s): %w", lineno, section, key, err)
		}
	}
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	return cfg, nil
}

func assignTOMLKey(cfg *Config, section string, curFW *FWRule, curPF *PFRule, curNPM *NPMGroup, key, valRaw string) error {
	switch section {
	case "":
		if key == "schema_version" {
			v, err := parseTOMLInt(valRaw)
			if err != nil {
				return err
			}
			cfg.SchemaVersion = v
			return nil
		}
	case "general":
		switch key {
		case "proxy":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.General.Proxy = s
			return nil
		case "mirror":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.General.Mirror = s
			return nil
		case "base_url":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.General.BaseURL = s
			return nil
		}
	case "firewall":
		switch key {
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.Firewall.Enabled = b
			return nil
		case "local_allow":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.Firewall.LocalAllow = b
			return nil
		case "ipv6_mode":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.Firewall.IPv6Mode = s
			return nil
		case "extra_allow":
			arr, err := parseTOMLStringArray(valRaw)
			if err != nil {
				return err
			}
			cfg.Firewall.ExtraAllow = arr
			return nil
		case "ssh_rollback":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.Firewall.SSHRollback = b
			return nil
		case "ssh_rollback_timeout":
			v, err := parseTOMLInt(valRaw)
			if err != nil {
				return err
			}
			cfg.Firewall.SSHRollbackTimeout = v
			return nil
		}
	case "forward":
		switch key {
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.Forward.Enabled = b
			return nil
		case "dns_cron":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.Forward.DNSCron = b
			return nil
		}
	case "npm":
		switch key {
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.NPM.Enabled = b
			return nil
		case "runtime":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.NPM.Runtime = s
			return nil
		case "container":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.NPM.Container = s
			return nil
		case "out_dir":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.NPM.OutDir = s
			return nil
		case "include_prefix":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.NPM.IncludePrefix = s
			return nil
		case "all_provinces":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.NPM.AllProvinces = b
			return nil
		}
	case "cron":
		switch key {
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			cfg.Cron.Enabled = b
			return nil
		case "schedule":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			cfg.Cron.Schedule = s
			return nil
		}
	case "[[fw_rules]]":
		switch key {
		case "regions":
			arr, err := parseTOMLStringArray(valRaw)
			if err != nil {
				return err
			}
			curFW.Regions = arr
			return nil
		case "ports":
			arr, err := parseTOMLStringArray(valRaw)
			if err != nil {
				return err
			}
			curFW.Ports = arr
			return nil
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			curFW.Enabled = b
			return nil
		}
	case "[[pf_rules]]":
		switch key {
		case "listen_port":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			curPF.ListenPort = s
			return nil
		case "target_host":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			curPF.TargetHost = s
			return nil
		case "target_port":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			curPF.TargetPort = s
			return nil
		case "proto":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			curPF.Proto = s
			return nil
		case "label":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			curPF.Label = s
			return nil
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			curPF.Enabled = b
			return nil
		}
	case "[[npm_groups]]":
		switch key {
		case "name":
			s, err := parseTOMLString(valRaw)
			if err != nil {
				return err
			}
			curNPM.Name = s
			return nil
		case "regions":
			arr, err := parseTOMLStringArray(valRaw)
			if err != nil {
				return err
			}
			curNPM.Regions = arr
			return nil
		case "enabled":
			b, err := parseTOMLBool(valRaw)
			if err != nil {
				return err
			}
			curNPM.Enabled = b
			return nil
		}
	}
	return fmt.Errorf("未知配置键 %q", key)
}

func stripTOMLComment(s string) string {
	inStr := false
	esc := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if esc {
			esc = false
			continue
		}
		if c == '\\' && inStr {
			esc = true
			continue
		}
		if c == '"' {
			inStr = !inStr
			continue
		}
		if c == '#' && !inStr {
			return strings.TrimSpace(s[:i])
		}
	}
	return s
}

func parseTOMLString(s string) (string, error) {
	if len(s) < 2 || s[0] != '"' || s[len(s)-1] != '"' {
		return "", fmt.Errorf("期望双引号字符串，得到 %q", s)
	}
	u, err := strconv.Unquote(s)
	if err != nil {
		return "", fmt.Errorf("字符串转义无效: %w", err)
	}
	return u, nil
}

func parseTOMLBool(s string) (bool, error) {
	switch s {
	case "true":
		return true, nil
	case "false":
		return false, nil
	default:
		return false, fmt.Errorf("期望布尔值 true/false，得到 %q", s)
	}
}

func parseTOMLInt(s string) (int, error) {
	v, err := strconv.Atoi(s)
	if err != nil {
		return 0, fmt.Errorf("期望整数，得到 %q", s)
	}
	return v, nil
}

func parseTOMLStringArray(s string) ([]string, error) {
	if len(s) < 2 || s[0] != '[' || s[len(s)-1] != ']' {
		return nil, fmt.Errorf("期望字符串数组 [...]，得到 %q", s)
	}
	inner := strings.TrimSpace(s[1 : len(s)-1])
	if inner == "" {
		return nil, nil
	}
	var out []string
	var cur strings.Builder
	inStr := false
	esc := false
	for i := 0; i < len(inner); i++ {
		c := inner[i]
		if esc {
			cur.WriteByte(c)
			esc = false
			continue
		}
		if c == '\\' && inStr {
			cur.WriteByte(c)
			esc = true
			continue
		}
		if c == '"' {
			inStr = !inStr
			cur.WriteByte(c)
			continue
		}
		if c == ',' && !inStr {
			item, err := parseTOMLString(strings.TrimSpace(cur.String()))
			if err != nil {
				return nil, err
			}
			out = append(out, item)
			cur.Reset()
			continue
		}
		cur.WriteByte(c)
	}
	if rem := strings.TrimSpace(cur.String()); rem != "" {
		item, err := parseTOMLString(rem)
		if err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	return out, nil
}

func formatTOMLStringArray(items []string) string {
	if len(items) == 0 {
		return "[]"
	}
	quoted := make([]string, len(items))
	for i, s := range items {
		quoted[i] = strconv.Quote(s)
	}
	return "[" + strings.Join(quoted, ", ") + "]"
}

// RenderTOML serializes Config into clean, deterministic TOML.
func (c *Config) RenderTOML() string {
	var b strings.Builder
	b.WriteString("# setip v3 配置文件\n")
	fmt.Fprintf(&b, "schema_version = %d\n\n", SchemaVersion)

	b.WriteString("[general]\n")
	fmt.Fprintf(&b, "proxy = %s\n", strconv.Quote(c.General.Proxy))
	fmt.Fprintf(&b, "mirror = %s\n", strconv.Quote(c.General.Mirror))
	fmt.Fprintf(&b, "base_url = %s\n\n", strconv.Quote(c.General.BaseURL))

	b.WriteString("[firewall]\n")
	fmt.Fprintf(&b, "enabled = %t\n", c.Firewall.Enabled)
	fmt.Fprintf(&b, "local_allow = %t\n", c.Firewall.LocalAllow)
	fmt.Fprintf(&b, "ipv6_mode = %s\n", strconv.Quote(c.Firewall.IPv6Mode))
	fmt.Fprintf(&b, "extra_allow = %s\n", formatTOMLStringArray(c.Firewall.ExtraAllow))
	fmt.Fprintf(&b, "ssh_rollback = %t\n", c.Firewall.SSHRollback)
	fmt.Fprintf(&b, "ssh_rollback_timeout = %d\n\n", c.Firewall.SSHRollbackTimeout)

	b.WriteString("[forward]\n")
	fmt.Fprintf(&b, "enabled = %t\n", c.Forward.Enabled)
	fmt.Fprintf(&b, "dns_cron = %t\n\n", c.Forward.DNSCron)

	b.WriteString("[npm]\n")
	fmt.Fprintf(&b, "enabled = %t\n", c.NPM.Enabled)
	fmt.Fprintf(&b, "runtime = %s\n", strconv.Quote(c.NPM.Runtime))
	fmt.Fprintf(&b, "container = %s\n", strconv.Quote(c.NPM.Container))
	fmt.Fprintf(&b, "out_dir = %s\n", strconv.Quote(c.NPM.OutDir))
	fmt.Fprintf(&b, "include_prefix = %s\n", strconv.Quote(c.NPM.IncludePrefix))
	fmt.Fprintf(&b, "all_provinces = %t\n\n", c.NPM.AllProvinces)

	b.WriteString("[cron]\n")
	fmt.Fprintf(&b, "enabled = %t\n", c.Cron.Enabled)
	fmt.Fprintf(&b, "schedule = %s\n", strconv.Quote(c.Cron.Schedule))

	for _, r := range c.FWRules {
		b.WriteString("\n[[fw_rules]]\n")
		fmt.Fprintf(&b, "regions = %s\n", formatTOMLStringArray(r.Regions))
		fmt.Fprintf(&b, "ports = %s\n", formatTOMLStringArray(r.Ports))
		fmt.Fprintf(&b, "enabled = %t\n", r.Enabled)
	}
	for _, r := range c.PFRules {
		b.WriteString("\n[[pf_rules]]\n")
		fmt.Fprintf(&b, "listen_port = %s\n", strconv.Quote(r.ListenPort))
		fmt.Fprintf(&b, "target_host = %s\n", strconv.Quote(r.TargetHost))
		fmt.Fprintf(&b, "target_port = %s\n", strconv.Quote(r.TargetPort))
		fmt.Fprintf(&b, "proto = %s\n", strconv.Quote(r.Proto))
		fmt.Fprintf(&b, "label = %s\n", strconv.Quote(r.Label))
		fmt.Fprintf(&b, "enabled = %t\n", r.Enabled)
	}
	for _, g := range c.NPMGroups {
		b.WriteString("\n[[npm_groups]]\n")
		fmt.Fprintf(&b, "name = %s\n", strconv.Quote(g.Name))
		fmt.Fprintf(&b, "regions = %s\n", formatTOMLStringArray(g.Regions))
		fmt.Fprintf(&b, "enabled = %t\n", g.Enabled)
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
