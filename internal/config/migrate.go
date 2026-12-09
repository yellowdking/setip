package config

import (
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/yellowdking/setip/internal/region"
)

// MigrateLegacyConf parses a v1/v2 shell-style geoip.conf (pure data, zero exec) into a v3 Config.
func MigrateLegacyConf(path string) (*Config, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("旧配置文件路径非法: %s", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseLegacyConf(string(raw))
}

// ParseLegacyConf converts legacy geoip.conf text into a validated v3 Config.
func ParseLegacyConf(text string) (*Config, error) {
	text = strings.TrimPrefix(text, "\ufeff")
	cfg := Default()
	inArr := ""
	var rawRules, rawPFRules []string

	for _, rawLine := range strings.Split(text, "\n") {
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
			continue
		}
		k := strings.TrimSpace(s[:eq])
		v := unquoteLegacy(strings.TrimSpace(s[eq+1:]))
		switch k {
		case "PROXY":
			cfg.General.Proxy = v
		case "BASE_URL":
			if v != "" && !strings.Contains(v, "metowolf.github.io") {
				cfg.General.BaseURL = v
			}
		case "ENABLE_NPM":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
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
				return nil, err
			}
			cfg.NPM.AllProvinces = b
		case "ENABLE_FW":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
			}
			cfg.Firewall.Enabled = b
		case "LOCAL_ALLOW":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
			}
			cfg.Firewall.LocalAllow = b
		case "IPV6_MODE":
			if v != "" {
				cfg.Firewall.IPv6Mode = v
			}
		case "EXTRA_ALLOW":
			if v != "" {
				rep := strings.NewReplacer(",", " ", "，", " ", ";", " ")
				cfg.Firewall.ExtraAllow = strings.Fields(rep.Replace(v))
			}
		case "ENABLE_SSH_ROLLBACK":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
			}
			cfg.Firewall.SSHRollback = b
		case "SSH_ROLLBACK_TIMEOUT":
			if n, err := strconv.Atoi(v); err == nil && n > 0 {
				cfg.Firewall.SSHRollbackTimeout = n
			} else {
				return nil, fmt.Errorf("旧配置键 %s 值无效: %q（需为正整数）", k, v)
			}
		case "ENABLE_PF":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
			}
			cfg.Forward.Enabled = b
		case "PF_DNS_CRON":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
			}
			cfg.Forward.DNSCron = b
		case "ENABLE_CRON":
			b, err := parseLegacyBool(k, v)
			if err != nil {
				return nil, err
			}
			cfg.Cron.Enabled = b
		case "CRON_SCHEDULE":
			if v != "" {
				cfg.Cron.Schedule = v
			}
		}
	}

	for _, r := range rawRules {
		parts := strings.Split(r, "|")
		if len(parts) < 2 {
			continue
		}
		regions, err := region.ParseList(parts[0])
		if err != nil {
			return nil, fmt.Errorf("迁移 RULES 失败 (%q): %w", r, err)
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
		return nil, err
	}
	return cfg, nil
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
