package config

import (
	"fmt"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"github.com/yellowdking/setip/internal/region"
)

var (
	npmGroupRe        = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_-]{0,62}$`)
	pfLabelRe         = regexp.MustCompile(`^[^\x00-\x1f\x7f"'\` + "`" + `|;&${}()<>\\]{1,64}$`)
	domainRe          = regexp.MustCompile(`^[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?)*$`)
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
