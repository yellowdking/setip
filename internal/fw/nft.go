package fw

import (
	"bytes"
	"context"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/geoip"
	"github.com/yellowdking/setip/internal/region"
	"github.com/yellowdking/setip/internal/state"
)

const (
	FWTable           = "setip_geoip"
	PFTable           = "setip_forward"
	PFConnmark        = "0x5e710000"
	PFConnmarkMsk     = "0xffff0000"
	PFConnmarkClearMs = "0x0000ffff"
)

var localV4CIDRs = []string{
	"127.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10",
	"169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
}

var localV6CIDRs = []string{
	"::1/128", "fe80::/10", "fc00::/7",
}

// GenerateFWRuleset builds the atomic nftables ruleset for table inet setip_geoip.
// Returns (nftText, activeRuleCount, error).
func GenerateFWRuleset(cfg *config.Config, srcDir string) (string, int, error) {
	if !cfg.Firewall.Enabled {
		return "", 0, nil
	}
	var active []config.FWRule
	for _, r := range cfg.FWRules {
		if r.Enabled && len(r.Regions) > 0 && len(r.Ports) > 0 {
			active = append(active, r)
		}
	}
	if len(active) == 0 {
		return "", 0, nil
	}

	var extraV4, extraV6 []string
	for _, item := range cfg.Firewall.ExtraAllow {
		s := strings.TrimSpace(item)
		if s == "" {
			continue
		}
		if strings.Contains(s, ":") {
			extraV6 = append(extraV6, s)
		} else {
			extraV4 = append(extraV4, s)
		}
	}

	var b strings.Builder
	b.WriteString("table inet " + FWTable + "\n")
	b.WriteString("delete table inet " + FWTable + "\n")
	b.WriteString("table inet " + FWTable + " {\n")

	if cfg.Firewall.LocalAllow {
		b.WriteString("    set local4 {\n        type ipv4_addr\n        flags interval\n        elements = { ")
		b.WriteString(strings.Join(localV4CIDRs, ", "))
		b.WriteString(" }\n    }\n")
		b.WriteString("    set local6 {\n        type ipv6_addr\n        flags interval\n        elements = { ")
		b.WriteString(strings.Join(localV6CIDRs, ", "))
		b.WriteString(" }\n    }\n")
	}
	if len(extraV4) > 0 {
		b.WriteString("    set extra4 {\n        type ipv4_addr\n        flags interval\n        elements = { ")
		b.WriteString(strings.Join(extraV4, ", "))
		b.WriteString(" }\n    }\n")
	}
	if len(extraV6) > 0 {
		b.WriteString("    set extra6 {\n        type ipv6_addr\n        flags interval\n        elements = { ")
		b.WriteString(strings.Join(extraV6, ", "))
		b.WriteString(" }\n    }\n")
	}

	// Build one deduplicated GeoIP set per active rule
	for i, r := range active {
		var combined []geoip.Span
		for _, tok := range r.Regions {
			short, err := region.ResolveToken(tok)
			if err != nil {
				return "", 0, err
			}
			fname, err := region.FileKeyForShort(short)
			if err != nil {
				return "", 0, err
			}
			spans, _, err := geoip.LoadCIDRFile(filepath.Join(srcDir, fname), true)
			if err != nil {
				return "", 0, fmt.Errorf("加载地区 %s (%s) 失败: %w", short, fname, err)
			}
			combined = append(combined, spans...)
		}
		merged := geoip.MergeSpans(combined)
		cidrs := geoip.SpansToCIDRs(merged)
		if len(cidrs) < geoip.MinValidCIDRsPerFile {
			return "", 0, fmt.Errorf("规则 %d 合并网段数过少 (%d)", i+1, len(cidrs))
		}
		fmt.Fprintf(&b, "    set allow_%d {\n        type ipv4_addr\n        flags interval\n        elements = {\n            ", i)
		for ci, c := range cidrs {
			if ci > 0 {
				if ci%8 == 0 {
					b.WriteString(",\n            ")
				} else {
					b.WriteString(", ")
				}
			}
			b.WriteString(c)
		}
		b.WriteString("\n        }\n    }\n")
	}

	b.WriteString("    chain geoip_filter {\n")
	b.WriteString("        ct state established,related accept\n")
	b.WriteString("        iifname \"lo\" accept\n")
	if cfg.Firewall.LocalAllow {
		b.WriteString("        ip saddr @local4 accept\n")
		b.WriteString("        ip6 saddr @local6 accept\n")
	}
	if len(extraV4) > 0 {
		b.WriteString("        ip saddr @extra4 counter accept\n")
	}
	if len(extraV6) > 0 {
		b.WriteString("        ip6 saddr @extra6 counter accept\n")
	}
	for i, r := range active {
		portExpr := formatNFTPortSet(r.Ports)
		fmt.Fprintf(&b, "        tcp dport %s ip saddr @allow_%d counter accept\n", portExpr, i)
		fmt.Fprintf(&b, "        udp dport %s ip saddr @allow_%d counter accept\n", portExpr, i)
	}
	for _, r := range active {
		portExpr := formatNFTPortSet(r.Ports)
		fmt.Fprintf(&b, "        tcp dport %s meta nfproto ipv4 counter drop\n", portExpr)
		fmt.Fprintf(&b, "        udp dport %s meta nfproto ipv4 counter drop\n", portExpr)
		if cfg.Firewall.IPv6Mode == "drop" {
			fmt.Fprintf(&b, "        tcp dport %s meta nfproto ipv6 counter drop\n", portExpr)
			fmt.Fprintf(&b, "        udp dport %s meta nfproto ipv6 counter drop\n", portExpr)
		}
	}
	b.WriteString("    }\n")
	b.WriteString("    chain prerouting {\n")
	b.WriteString("        type filter hook prerouting priority -150; policy accept;\n")
	b.WriteString("        fib daddr type != local accept\n")
	b.WriteString("        jump geoip_filter\n")
	b.WriteString("    }\n")
	b.WriteString("    chain input {\n")
	b.WriteString("        type filter hook input priority 0; policy accept;\n")
	b.WriteString("        jump geoip_filter\n")
	b.WriteString("    }\n")
	b.WriteString("}\n")
	return b.String(), len(active), nil
}

// GeneratePFRuleset builds the atomic nftables ruleset for table ip setip_forward.
func GeneratePFRuleset(cfg *config.Config, resolved map[int]string) (string, int, error) {
	if !cfg.Forward.Enabled {
		return "", 0, nil
	}
	var activeIdx []int
	for i, r := range cfg.PFRules {
		if r.Enabled {
			activeIdx = append(activeIdx, i)
		}
	}
	if len(activeIdx) == 0 {
		return "", 0, nil
	}

	var b strings.Builder
	b.WriteString("table ip " + PFTable + "\n")
	b.WriteString("delete table ip " + PFTable + "\n")
	b.WriteString("table ip " + PFTable + " {\n")
	b.WriteString("    chain prerouting {\n")
	b.WriteString("        type nat hook prerouting priority dstnat; policy accept;\n")

	for _, idx := range activeIdx {
		r := cfg.PFRules[idx]
		tip, ok := resolved[idx]
		if !ok || tip == "" {
			return "", 0, fmt.Errorf("转发规则 %d (%s) 缺少解析后的目标 IP", idx+1, r.TargetHost)
		}
		protos := []string{r.Proto}
		if r.Proto == "both" {
			protos = []string{"tcp", "udp"}
		}
		isRange := strings.Contains(r.ListenPort, "-")
		for _, proto := range protos {
			if isRange && strings.EqualFold(r.TargetPort, "same") {
				fmt.Fprintf(&b, "        %s dport %s meta mark set meta mark & %s | %s ct mark set meta mark counter dnat to %s\n",
					proto, r.ListenPort, PFConnmarkClearMs, PFConnmark, tip)
			} else if isRange {
				ls, le, _ := config.ValidatePortOrRange(r.ListenPort)
				ts, te, _ := config.ValidatePortOrRange(r.TargetPort)
				if le-ls != te-ts || le-ls > 256 {
					return "", 0, fmt.Errorf("端口段映射长度不匹配或超过 256: %s -> %s", r.ListenPort, r.TargetPort)
				}
				var pairs []string
				for p := 0; p <= le-ls; p++ {
					pairs = append(pairs, fmt.Sprintf("%d : %d", ls+p, ts+p))
				}
				fmt.Fprintf(&b, "        %s dport %s meta mark set meta mark & %s | %s ct mark set meta mark counter dnat ip to %s : %s dport map { %s }\n",
					proto, r.ListenPort, PFConnmarkClearMs, PFConnmark, tip, proto, strings.Join(pairs, ", "))
			} else {
				tp := r.TargetPort
				if strings.EqualFold(tp, "same") {
					tp = r.ListenPort
				}
				fmt.Fprintf(&b, "        %s dport %s meta mark set meta mark & %s | %s ct mark set meta mark counter dnat to %s:%s\n",
					proto, r.ListenPort, PFConnmarkClearMs, PFConnmark, tip, tp)
			}
		}
	}

	b.WriteString("    }\n")
	b.WriteString("    chain postrouting {\n")
	b.WriteString("        type nat hook postrouting priority srcnat; policy accept;\n")
	fmt.Fprintf(&b, "        ct mark & %s == %s counter masquerade\n", PFConnmarkMsk, PFConnmark)
	b.WriteString("    }\n")
	b.WriteString("}\n")
	return b.String(), len(activeIdx), nil
}

func formatNFTPortSet(ports []string) string {
	if len(ports) == 1 && !strings.Contains(ports[0], "-") {
		return ports[0]
	}
	return "{ " + strings.Join(ports, ", ") + " }"
}

// NFTTableExists checks whether `table <family> <name>` exists in kernel.
// Returns (exists, error). Never treats nft execution error as "table does not exist".
func NFTTableExists(ctx context.Context, family, name string) (bool, error) {
	cmd := exec.CommandContext(ctx, "nft", "list", "tables")
	out, err := cmd.Output()
	if err != nil {
		return false, fmt.Errorf("查询 nftables 表失败: %w", err)
	}
	want := fmt.Sprintf("table %s %s", family, name)
	for _, line := range strings.Split(string(out), "\n") {
		if strings.TrimSpace(line) == want {
			return true, nil
		}
	}
	return false, nil
}

// SnapshotLiveNFTTable dumps the live kernel table wrapped in an atomic delete+recreate script.
func SnapshotLiveNFTTable(ctx context.Context, family, name, diskFallback string) (string, bool, error) {
	exists, err := NFTTableExists(ctx, family, name)
	if err != nil {
		return "", false, err
	}
	if !exists {
		return "", false, nil
	}
	out, err := exec.CommandContext(ctx, "nft", "list", "table", family, name).Output()
	if err == nil && len(bytes.TrimSpace(out)) > 0 {
		wrapped := fmt.Sprintf("table %s %s\ndelete table %s %s\n%s\n", family, name, family, name, string(out))
		return wrapped, true, nil
	}
	if diskFallback != "" {
		if raw, rerr := os.ReadFile(diskFallback); rerr == nil && len(bytes.TrimSpace(raw)) > 0 {
			return string(raw), true, nil
		}
	}
	return "", true, fmt.Errorf("内核表 table %s %s 正在生效，但无法导出快照且无有效磁盘备份，已中止以防回滚失效", family, name)
}

// ApplyNFTAtomic validates (`nft -c -f`), snapshots live kernel table, applies (`nft -f`),
// atomically writes persistPath, and rolls back to the live snapshot on any failure.
func ApplyNFTAtomic(ctx context.Context, family, name, ruleset, persistPath string) error {
	tmpFile, err := os.CreateTemp("", "setip-nft-*.nft")
	if err != nil {
		return err
	}
	tmpPath := tmpFile.Name()
	defer os.Remove(tmpPath)
	if _, err := tmpFile.WriteString(ruleset); err != nil {
		_ = tmpFile.Close()
		return err
	}
	_ = tmpFile.Close()

	// 1. Pre-check syntax with `nft -c -f`
	if out, err := exec.CommandContext(ctx, "nft", "-c", "-f", tmpPath).CombinedOutput(); err != nil {
		return fmt.Errorf("nft 语法预检失败: %w (%s)", err, strings.TrimSpace(string(out)))
	}

	// 2. Live kernel snapshot BEFORE touching kernel (fail-closed if table exists and snapshot fails)
	prevSnap, existedBefore, err := SnapshotLiveNFTTable(ctx, family, name, persistPath)
	if err != nil {
		return err
	}

	// 3. Apply atomically into kernel
	if out, err := exec.CommandContext(ctx, "nft", "-f", tmpPath).CombinedOutput(); err != nil {
		return fmt.Errorf("加载 nftables 规则失败: %w (%s)", err, strings.TrimSpace(string(out)))
	}

	// 4. Atomically persist offline file; roll back kernel on failure
	if persistPath != "" {
		if err := state.AtomicWriteFile(persistPath, []byte(ruleset), 0o644); err != nil {
			if rbErr := rollbackKernelTable(ctx, family, name, prevSnap, existedBefore); rbErr != nil {
				return fmt.Errorf("写入持久化规则文件失败 (%v) 且内核表回滚失败: %w", err, rbErr)
			}
			return fmt.Errorf("写入持久化规则文件失败（已回滚内核表）: %w", err)
		}
	}
	return nil
}

// RollbackNFTTable restores the kernel table and persisted nft file to their pre-apply snapshot.
func RollbackNFTTable(ctx context.Context, family, name, prevSnap string, existedBefore bool, persistPath string, prevPersist []byte, prevPersistExisted bool) error {
	var errs []string
	if err := rollbackKernelTable(ctx, family, name, prevSnap, existedBefore); err != nil {
		errs = append(errs, fmt.Sprintf("内核表回滚失败: %v", err))
	}
	if persistPath != "" {
		if prevPersistExisted {
			if err := state.AtomicWriteFile(persistPath, prevPersist, 0o644); err != nil {
				errs = append(errs, fmt.Sprintf("持久化文件恢复失败: %v", err))
			}
		} else {
			if err := os.Remove(persistPath); err != nil && !os.IsNotExist(err) {
				errs = append(errs, fmt.Sprintf("持久化文件清理失败: %v", err))
			}
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	return nil
}

func rollbackKernelTable(ctx context.Context, family, name, prevSnap string, existedBefore bool) error {
	if existedBefore {
		if prevSnap == "" {
			return fmt.Errorf("缺少旧表快照，保留当前 table %s %s 不予清空", family, name)
		}
		cmd := exec.CommandContext(ctx, "nft", "-f", "-")
		cmd.Stdin = strings.NewReader(prevSnap)
		return cmd.Run()
	}
	return exec.CommandContext(ctx, "nft", "delete", "table", family, name).Run()
}

// ClearNFTTable deletes a kernel table and ONLY removes offline files when kernel deletion is confirmed.
func ClearNFTTable(ctx context.Context, family, name string, offlineFiles ...string) error {
	exists, err := NFTTableExists(ctx, family, name)
	if err != nil {
		return err
	}
	if exists {
		if out, err := exec.CommandContext(ctx, "nft", "delete", "table", family, name).CombinedOutput(); err != nil {
			return fmt.Errorf("删除 table %s %s 失败: %w (%s)", family, name, err, strings.TrimSpace(string(out)))
		}
	}
	for _, f := range offlineFiles {
		if f != "" {
			_ = os.Remove(f)
		}
	}
	return nil
}

// TestIPResult describes the offline simulation verdict for an IP + optional port.
type TestIPResult struct {
	IP       string   `json:"ip"`
	Port     string   `json:"port,omitempty"`
	Province string   `json:"province"`
	InChina  bool     `json:"in_china"`
	InLocal  bool     `json:"in_local"`
	InExtra  bool     `json:"in_extra"`
	Verdict  string   `json:"verdict"` // ALLOW | DROP
	Reason   string   `json:"reason"`
	NPMMatch []string `json:"npm_match,omitempty"`
}

// SimulateIP evaluates an IP address against local cache and Config completely offline.
func SimulateIP(cfg *config.Config, cacheDir, ipStr, portStr string) (TestIPResult, error) {
	addr, err := netip.ParseAddr(strings.TrimSpace(ipStr))
	if err != nil {
		return TestIPResult{}, fmt.Errorf("无效 IP 地址: %q", ipStr)
	}
	res := TestIPResult{IP: addr.String(), Port: portStr, Verdict: "ALLOW", Reason: "未命中受限端口"}

	// Local & Extra allow checks
	for _, c := range append(append([]string(nil), localV4CIDRs...), localV6CIDRs...) {
		if pfx, err := netip.ParsePrefix(c); err == nil && pfx.Contains(addr) {
			res.InLocal = true
			break
		}
	}
	for _, item := range cfg.Firewall.ExtraAllow {
		if strings.Contains(item, "/") {
			if pfx, err := netip.ParsePrefix(item); err == nil && pfx.Contains(addr) {
				res.InExtra = true
				break
			}
		} else if ea, err := netip.ParseAddr(item); err == nil && ea == addr {
			res.InExtra = true
			break
		}
	}

	if addr.Is4() {
		ipInt, _ := geoip.ParseIPv4Uint32(addr.String())
		if sp, _, err := geoip.LoadCIDRFile(filepath.Join(cacheDir, "china.txt"), true); err == nil {
			res.InChina = geoip.ContainsIP(sp, ipInt)
		}
		for _, p := range region.Provinces {
			if sp, _, err := geoip.LoadCIDRFile(filepath.Join(cacheDir, p.Code+".txt"), true); err == nil {
				if geoip.ContainsIP(sp, ipInt) {
					res.Province = fmt.Sprintf("%s(%s)", p.Name, p.Short)
					break
				}
			}
		}
	}

	if portStr == "" {
		return res, nil
	}
	if cfg.Firewall.LocalAllow && res.InLocal {
		res.Verdict = "ALLOW"
		res.Reason = "命中内网白名单"
		return res, nil
	}
	if res.InExtra {
		res.Verdict = "ALLOW"
		res.Reason = "命中额外白名单"
		return res, nil
	}
	pNum, _, err := config.ValidatePortOrRange(portStr)
	if err != nil {
		return TestIPResult{}, err
	}
	matchedPort := false
	for _, r := range cfg.FWRules {
		if !r.Enabled {
			continue
		}
		for _, ps := range r.Ports {
			a, b, _ := config.ValidatePortOrRange(ps)
			if pNum >= a && pNum <= b {
				matchedPort = true
				if addr.Is6() {
					if cfg.Firewall.IPv6Mode == "drop" {
						res.Verdict = "DROP"
						res.Reason = "IPv6 策略为 drop"
						return res, nil
					}
					res.Verdict = "ALLOW"
					res.Reason = "IPv6 策略放行"
					return res, nil
				}
				ipInt, _ := geoip.ParseIPv4Uint32(addr.String())
				for _, tok := range r.Regions {
					short, _ := region.ResolveToken(tok)
					fname, _ := region.FileKeyForShort(short)
					if sp, _, err := geoip.LoadCIDRFile(filepath.Join(cacheDir, fname), true); err == nil && geoip.ContainsIP(sp, ipInt) {
						res.Verdict = "ALLOW"
						res.Reason = "命中允许地区 " + region.FormatDisplay(r.Regions)
						return res, nil
					}
				}
			}
		}
	}
	if matchedPort {
		res.Verdict = "DROP"
		res.Reason = "不在端口允许地区内"
	}
	sort.Strings(res.NPMMatch)
	return res, nil
}
