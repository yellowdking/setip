package fw

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"sort"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/state"
)

// ResolvePFTargets resolves all active PF rule target hosts (with RFC 6761 .invalid block,
// sticky multi-IP selection, and pf-dns.json cache fallback).
func ResolvePFTargets(ctx context.Context, cfg *config.Config, dnsCachePath string) (map[int]string, map[string]string, []string, error) {
	cached := loadDNSCache(dnsCachePath)
	nextCache := make(map[string]string, len(cached))
	resolved := make(map[int]string)
	var staleUDPIPs []string

	for i, r := range cfg.PFRules {
		if !r.Enabled {
			continue
		}
		if addr, err := netip.ParseAddr(strings.TrimSpace(r.TargetHost)); err == nil {
			if err := config.ValidatePFHost(r.TargetHost); err != nil {
				return nil, nil, nil, err
			}
			resolved[i] = addr.String()
			continue
		}
		norm := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(r.TargetHost)), ".")
		prevIP := cached[norm]
		ips, err := resolveDomainIPv4(ctx, norm)
		if err != nil || len(ips) == 0 {
			if prevIP != "" {
				resolved[i] = prevIP
				nextCache[norm] = prevIP
				continue
			}
			return nil, nil, nil, fmt.Errorf("域名 %s 解析失败且无缓存: %v", r.TargetHost, err)
		}
		chosen := ips[0]
		if prevIP != "" {
			for _, ip := range ips {
				if ip == prevIP {
					chosen = prevIP
					break
				}
			}
		}
		if prevIP != "" && prevIP != chosen && (r.Proto == "udp" || r.Proto == "both") {
			staleUDPIPs = append(staleUDPIPs, prevIP)
		}
		resolved[i] = chosen
		nextCache[norm] = chosen
	}

	if dnsCachePath != "" && len(nextCache) > 0 {
		if b, err := json.MarshalIndent(nextCache, "", "  "); err == nil {
			_ = state.AtomicWriteFile(dnsCachePath, append(b, '\n'), 0o644)
		}
	}
	return resolved, nextCache, staleUDPIPs, nil
}

func resolveDomainIPv4(ctx context.Context, norm string) ([]string, error) {
	// RFC 6761 §6.4: .invalid MUST never resolve (immune to Fake-IP proxies)
	if norm == "invalid" || strings.HasSuffix(norm, ".invalid") {
		return nil, fmt.Errorf("RFC 6761 保留域名 .invalid 不可解析 (NXDOMAIN)")
	}
	rCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	addrs, err := net.DefaultResolver.LookupNetIP(rCtx, "ip4", norm)
	if err != nil {
		return nil, err
	}
	var valid []string
	seen := map[string]bool{}
	for _, a := range addrs {
		if !a.Is4() {
			continue
		}
		s := a.String()
		if err := config.ValidatePFHost(s); err != nil {
			continue
		}
		if !seen[s] {
			seen[s] = true
			valid = append(valid, s)
		}
	}
	sort.Strings(valid)
	if len(valid) == 0 {
		return nil, fmt.Errorf("未返回有效单播 IPv4 A 记录")
	}
	return valid, nil
}

func loadDNSCache(path string) map[string]string {
	out := map[string]string{}
	if path == "" {
		return out
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return out
	}
	_ = json.Unmarshal(raw, &out)
	return out
}

// CleanupStaleUDPConntrack flushes conntrack UDP entries for old DDNS IPs if conntrack is installed.
func CleanupStaleUDPConntrack(ctx context.Context, oldIPs []string) {
	if len(oldIPs) == 0 {
		return
	}
	if _, err := exec.LookPath("conntrack"); err != nil {
		return
	}
	for _, ip := range oldIPs {
		_ = exec.CommandContext(ctx, "conntrack", "-D", "-p", "udp", "-r", ip).Run()
	}
}

// ProbeTCP checks TCP connectivity to ip:port, returning ("ok"|"timeout"|"refused"|"reserved", latencyMs).
func ProbeTCP(ctx context.Context, ipStr string, port int, timeout time.Duration) (string, int64) {
	if addr, err := netip.ParseAddr(ipStr); err == nil && addr.Is4() {
		// Reject RFC 5737 TEST-NET / benchmark / loopback / link-local from false "connected" reports
		reserved := []string{"192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "198.18.0.0/15", "127.0.0.0/8", "169.254.0.0/16"}
		for _, c := range reserved {
			if pfx, _ := netip.ParsePrefix(c); pfx.Contains(addr) {
				return "reserved", 0
			}
		}
	}
	start := time.Now()
	d := net.Dialer{Timeout: timeout}
	conn, err := d.DialContext(ctx, "tcp", fmt.Sprintf("%s:%d", ipStr, port))
	if err != nil {
		if ne, ok := err.(net.Error); ok && ne.Timeout() {
			return "timeout", 0
		}
		return "refused", 0
	}
	_ = conn.Close()
	return "ok", time.Since(start).Milliseconds()
}
