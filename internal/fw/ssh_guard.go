package fw

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/state"
)

// DetectSSHPorts inspects SSH_CONNECTION and /etc/ssh/sshd_config(.d) to find active SSH ports.
func DetectSSHPorts() []int {
	seen := map[int]bool{}
	if sc := strings.TrimSpace(os.Getenv("SSH_CONNECTION")); sc != "" {
		fields := strings.Fields(sc)
		if len(fields) >= 4 {
			if p, err := strconv.Atoi(fields[3]); err == nil && p >= 1 && p <= 65535 {
				seen[p] = true
			}
		}
	}
	parseSSHDFile := func(p string) {
		raw, err := os.ReadFile(p)
		if err != nil {
			return
		}
		for _, line := range strings.Split(string(raw), "\n") {
			s := strings.TrimSpace(line)
			if s == "" || strings.HasPrefix(s, "#") {
				continue
			}
			fields := strings.Fields(s)
			if len(fields) >= 2 && strings.EqualFold(fields[0], "Port") {
				if port, err := strconv.Atoi(fields[1]); err == nil && port >= 1 && port <= 65535 {
					seen[port] = true
				}
			}
		}
	}
	parseSSHDFile("/etc/ssh/sshd_config")
	if entries, err := os.ReadDir("/etc/ssh/sshd_config.d"); err == nil {
		for _, e := range entries {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".conf") {
				parseSSHDFile(filepath.Join("/etc/ssh/sshd_config.d", e.Name()))
			}
		}
	}
	if len(seen) == 0 {
		seen[22] = true
	}
	var ports []int
	for p := range seen {
		ports = append(ports, p)
	}
	sort.Ints(ports)
	return ports
}

// FWRulesAffectSSH reports whether any active firewall rule covers any detected SSH port.
func FWRulesAffectSSH(cfg *config.Config, sshPorts []int) bool {
	if !cfg.Firewall.Enabled {
		return false
	}
	for _, r := range cfg.FWRules {
		if !r.Enabled {
			continue
		}
		for _, ps := range r.Ports {
			a, b, err := config.ValidatePortOrRange(ps)
			if err != nil {
				continue
			}
			for _, sp := range sshPorts {
				if sp >= a && sp <= b {
					return true
				}
			}
		}
	}
	return false
}

// ComputeSSHPolicyHash returns a deterministic hash of all rules/options affecting SSH ports.
func ComputeSSHPolicyHash(cfg *config.Config, sshPorts []int) string {
	var matching []config.FWRule
	for _, r := range cfg.FWRules {
		if !r.Enabled {
			continue
		}
		covers := false
		for _, ps := range r.Ports {
			a, b, err := config.ValidatePortOrRange(ps)
			if err != nil {
				continue
			}
			for _, sp := range sshPorts {
				if sp >= a && sp <= b {
					covers = true
					break
				}
			}
			if covers {
				break
			}
		}
		if covers {
			matching = append(matching, r)
		}
	}
	payload := map[string]any{
		"ports":       sshPorts,
		"local_allow": cfg.Firewall.LocalAllow,
		"ipv6_mode":   cfg.Firewall.IPv6Mode,
		"extra_allow": cfg.Firewall.ExtraAllow,
		"rules":       matching,
	}
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

var (
	watchdogApplyNFT = ApplyNFTAtomic
	watchdogClearNFT = ClearNFTTable
)

// RunSSHWatchdog sleeps for timeoutSec; if unconfirmedFile still exists, it rolls back the FW table.
// If rollback fails, unconfirmedFile and prevSnapFile are preserved and an error is returned.
func RunSSHWatchdog(ctx context.Context, unconfirmedFile, prevSnapFile, rulesNFT string, hadPrevTable bool, timeoutSec int) error {
	if timeoutSec <= 0 {
		timeoutSec = 60
	}
	return RunSSHWatchdogDuration(ctx, unconfirmedFile, prevSnapFile, rulesNFT, hadPrevTable, time.Duration(timeoutSec)*time.Second)
}

// RunSSHWatchdogDuration is the duration-typed core of RunSSHWatchdog.
func RunSSHWatchdogDuration(ctx context.Context, unconfirmedFile, prevSnapFile, rulesNFT string, hadPrevTable bool, timeout time.Duration) error {
	if timeout < 0 {
		timeout = 60 * time.Second
	}
	t := time.NewTimer(timeout)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
	}
	if !state.IsFWUnconfirmed(unconfirmedFile) {
		_ = os.Remove(prevSnapFile)
		return nil
	}
	if hadPrevTable {
		snap, err := os.ReadFile(prevSnapFile)
		if err != nil {
			return fmt.Errorf("SSH 回滚失败（保留未确认标记）: 读取旧防火墙快照失败: %w", err)
		}
		if len(bytes.TrimSpace(snap)) == 0 {
			return fmt.Errorf("SSH 回滚失败（保留未确认标记）: 旧防火墙快照为空: %s", prevSnapFile)
		}
		if err := watchdogApplyNFT(context.Background(), "inet", FWTable, string(snap), rulesNFT); err != nil {
			return fmt.Errorf("SSH 回滚恢复旧防火墙规则失败（保留未确认标记）: %w", err)
		}
	} else {
		if err := watchdogClearNFT(context.Background(), "inet", FWTable, rulesNFT); err != nil {
			return fmt.Errorf("SSH 回滚清空防火墙失败（保留未确认标记）: %w", err)
		}
	}
	if err := os.Remove(unconfirmedFile); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("SSH 回滚已完成但清理未确认标记失败: %w", err)
	}
	_ = os.Remove(prevSnapFile)
	return nil
}
