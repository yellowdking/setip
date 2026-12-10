package config

import (
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/yellowdking/setip/internal/region"
)

// MigrateReport summarizes legacy config migration results including discarded items and warnings.
type MigrateReport struct {
	Config    *Config  `json:"config"`
	Discarded int      `json:"discarded"`
	Warnings  []string `json:"warnings,omitempty"`
}

// MigrateLegacyConf parses a v1/v2 shell-style geoip.conf (pure data, zero exec) into a v3 Config.
func MigrateLegacyConf(path string) (*Config, error) {
	rep, err := MigrateLegacyConfDetailed(path)
	if err != nil {
		return nil, err
	}
	return rep.Config, nil
}

// MigrateLegacyConfDetailed parses a legacy geoip.conf file and returns discarded counts and warnings.
func MigrateLegacyConfDetailed(path string) (MigrateReport, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return MigrateReport{}, err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return MigrateReport{}, fmt.Errorf("旧配置文件路径非法: %s", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return MigrateReport{}, err
	}
	return ParseLegacyConfDetailed(string(raw))
}

// ParseLegacyConf converts legacy geoip.conf text into a validated v3 Config.
func ParseLegacyConf(text string) (*Config, error) {
	rep, err := ParseLegacyConfDetailed(text)
	if err != nil {
		return nil, err
	}
	return rep.Config, nil
}

// ParseLegacyConfDetailed converts legacy geoip.conf text into a validated v3 Config with warnings.
func ParseLegacyConfDetailed(text string) (MigrateReport, error) {
	text = strings.TrimPrefix(text, "\ufeff")
	cfg := Default()
	rep := MigrateReport{Config: cfg}
	inArr := ""
	var rawRules, rawPFRules []string

	for idx, rawLine := range strings.Split(text, "\n") {
		lineNo := idx + 1
		s := strings.TrimSpace(strings.TrimSuffix(rawLine, "\r"))
		if s == "" || strings.HasPrefix(s, "#") {
			continue
		}
		if inArr != "" {
			if strings.HasPrefix(s, ")") {
				inArr = ""
				continue
			}
			val := unquoteLegacy(strings.TrimSuffix(s, ")"))
			if val != "" {
				if inArr == "RULES" {
					rawRules = append(rawRules, val)
				} else {
					rawPFRules = append(rawPFRules, val)
				}
			}
			if strings.HasSuffix(s, ")") {
				inArr = ""
			}
			continue
		}
		if strings.HasPrefix(s, "RULES=(") {
			rest := strings.TrimSpace(strings.TrimPrefix(s, "RULES=("))
			if strings.HasSuffix(rest, ")") {
				if item := unquoteLegacy(strings.TrimSuffix(rest, ")")); item != "" {
					rawRules = append(rawRules, item)
				}
			} else {
				inArr = "RULES"
			}
			continue
		}
		if strings.HasPrefix(s, "PF_RULES=(") {
			rest := strings.TrimSpace(strings.TrimPrefix(s, "PF_RULES=("))
			if strings.HasSuffix(rest, ")") {
				if item := unquoteLegacy(strings.TrimSuffix(rest, ")")); item != "" {
					rawPFRules = append(rawPFRules, item)
				}
			} else {
				inArr = "PF_RULES"
			}
			continue
		}
		eq := strings.IndexByte(s, '=')
		if eq <= 0 {
			rep.Discarded++
			rep.Warnings = append(rep.Warnings, fmt.Sprintf("第 %d 行: 已丢弃无法识别的配置行 %q", lineNo, s))
			continue
		}
		k := strings.TrimSpace(s[:eq])
		v := unquoteLegacy(strings.TrimSpace(s[eq+1:]))
		switch k {
		case "PROXY":
			cfg.General.Proxy = v
		case "BASE_URL":
			if v != "" {
				if err := ValidateMetowolfBaseURL(v); err != nil {
					rep.Discarded++
					rep.Warnings = append(rep.Warnings, fmt.Sprintf("第 %d 行: 已丢弃非官方 BASE_URL=%q，重置为默认源 %s", lineNo, v, DefaultIPBaseURL))
				} else {
					cfg.General.BaseURL = v
				}
			}
		case "ENABLE_NPM":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.NPM.Enabled = b
		case "NPM_RUNTIME":
			if v != "" {
				cfg.NPM.Runtime = v
			}
		case "NPM_CONTAINER":
			if v != "" {
				cfg.NPM.Container = v
			}
		case "NPM_OUT_DIR":
			if v != "" {
				cfg.NPM.OutDir = v
			}
		case "NPM_INCLUDE_PREFIX":
			if v != "" {
				cfg.NPM.IncludePrefix = v
			}
		case "NPM_ALL_PROVINCES":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.NPM.AllProvinces = b
		case "ENABLE_FW":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.Firewall.Enabled = b
		case "LOCAL_ALLOW":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.Firewall.LocalAllow = b
		case "IPV6_MODE":
			if v != "" {
				cfg.Firewall.IPv6Mode = v
			}
		case "EXTRA_ALLOW":
			if v != "" {
				repSep := strings.NewReplacer(",", " ", "，", " ", ";", " ")
				cfg.Firewall.ExtraAllow = strings.Fields(repSep.Replace(v))
			}
		case "ENABLE_SSH_ROLLBACK":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.Firewall.SSHRollback = b
		case "SSH_ROLLBACK_TIMEOUT":
			if n, err := strconv.Atoi(v); err == nil && n > 0 {
				cfg.Firewall.SSHRollbackTimeout = n
			} else {
				return MigrateReport{}, fmt.Errorf("旧配置键 %s 值无效: %q（需为正整数）", k, v)
			}
		case "ENABLE_PF":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.Forward.Enabled = b
		case "PF_DNS_CRON":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.Forward.DNSCron = b
		case "ENABLE_CRON":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return MigrateReport{}, err
			}
			cfg.Cron.Enabled = b
		case "CRON_SCHEDULE":
			if v != "" {
				cfg.Cron.Schedule = v
			}
		default:
			rep.Discarded++
			rep.Warnings = append(rep.Warnings, fmt.Sprintf("第 %d 行: 已丢弃不再支持的配置项 %s", lineNo, k))
		}
	}

	for _, r := range rawRules {
		parts := strings.Split(r, "|")
		if len(parts) < 2 {
			rep.Discarded++
			rep.Warnings = append(rep.Warnings, fmt.Sprintf("已丢弃格式不完整的 RULES 条目 %q", r))
			continue
		}
		regions, err := region.ParseList(parts[0])
		if err != nil {
			return MigrateReport{}, fmt.Errorf("迁移 RULES 失败 (%q): %w", r, err)
		}
		target := strings.TrimSpace(parts[1])
		enabled := true
		if len(parts) >= 3 && strings.EqualFold(strings.TrimSpace(parts[2]), "off") {
			enabled = false
		}
		// Port target vs NPM custom group
		portFields := strings.Fields(strings.ReplaceAll(target, ",", " "))
		isPort := len(portFields) > 0
		for _, pf := range portFields {
			if _, _, err := ValidatePortOrRange(pf); err != nil {
				isPort = false
				break
			}
		}
		if isPort {
			cfg.FWRules = append(cfg.FWRules, FWRule{
				Regions: regions,
				Ports:   portFields,
				Enabled: enabled,
			})
		} else {
			cfg.NPMGroups = append(cfg.NPMGroups, NPMGroup{
				Name:    target,
				Regions: regions,
				Enabled: enabled,
			})
		}
	}

	for _, r := range rawPFRules {
		parts := strings.Split(r, "|")
		if len(parts) < 4 {
			rep.Discarded++
			rep.Warnings = append(rep.Warnings, fmt.Sprintf("已丢弃格式不完整的 PF_RULES 条目 %q", r))
			continue
		}
		label := ""
		if len(parts) >= 5 {
			label = strings.TrimSpace(parts[4])
		}
		enabled := true
		if len(parts) >= 6 && strings.EqualFold(strings.TrimSpace(parts[5]), "off") {
			enabled = false
		}
		cfg.PFRules = append(cfg.PFRules, PFRule{
			ListenPort: strings.TrimSpace(parts[0]),
			TargetHost: strings.TrimSpace(parts[1]),
			TargetPort: strings.TrimSpace(parts[2]),
			Proto:      strings.ToLower(strings.TrimSpace(parts[3])),
			Label:      label,
			Enabled:    enabled,
		})
	}

	if err := cfg.Validate(); err != nil {
		return MigrateReport{}, err
	}
	return rep, nil
}

func parseLegacyBool(key, val string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(val)) {
	case "yes":
		return true, nil
	case "no":
		return false, nil
	default:
		return false, fmt.Errorf("旧配置键 %s 值无效: %q（仅允许 yes/no）", key, val)
	}
}

func unquoteLegacy(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		if u, err := strconv.Unquote(s); err == nil {
			return u
		}
		return s[1 : len(s)-1]
	}
	if len(s) >= 2 && s[0] == '\'' && s[len(s)-1] == '\'' {
		return s[1 : len(s)-1]
	}
	return s
}
