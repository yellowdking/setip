package fw

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/region"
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

// ComputeSSHDataHash computes a deterministic SHA-256 over the GeoIP list files used by active SSH-port FW rules.
func ComputeSSHDataHash(cfg *config.Config, sshPorts []int, srcDir string) (string, error) {
	if !cfg.Firewall.Enabled || srcDir == "" {
		return "", nil
	}
	fileSet := map[string]bool{}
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
		if !covers {
			continue
		}
		for _, tok := range r.Regions {
			s, err := region.ResolveToken(tok)
			if err != nil {
				return "", err
			}
			fk, err := region.FileKeyForShort(s)
			if err != nil {
				return "", err
			}
			fileSet[fk] = true
		}
	}
	if len(fileSet) == 0 {
		return "", nil
	}
	files := make([]string, 0, len(fileSet))
	for fk := range fileSet {
		files = append(files, fk)
	}
	sort.Strings(files)
	h := sha256.New()
	for _, fk := range files {
		raw, err := os.ReadFile(filepath.Join(srcDir, fk))
		if err != nil {
			return "", fmt.Errorf("读取 SSH 关联名单 %s 失败: %w", fk, err)
		}
		fsum := sha256.Sum256(raw)
		h.Write([]byte(fk))
		h.Write([]byte{':'})
		h.Write([]byte(hex.EncodeToString(fsum[:])))
		h.Write([]byte{'\n'})
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// ComputeSSHPolicyHash returns a deterministic hash of rules, firewall options, and GeoIP data affecting SSH ports.
func ComputeSSHPolicyHash(cfg *config.Config, sshPorts []int, dataHash string) string {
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
		"data_hash":   dataHash,
	}
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// MarkerContentHash computes the generation token of an unconfirmed marker payload.
func MarkerContentHash(raw []byte) string {
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

var (
	watchdogApplyNFT          = ApplyNFTAtomic
	watchdogClearNFT          = ClearNFTTable
	watchdogAcquireLock       = state.AcquireLock
	watchdogLockSlice         = 10 * time.Second
	watchdogLockRetryInterval = 2 * time.Second
)

func appendWatchdogLog(logFile, msg string) {
	if strings.TrimSpace(logFile) == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(logFile), 0o755)
	f, err := os.OpenFile(logFile, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	_, _ = fmt.Fprintf(f, "%s %s\n", time.Now().UTC().Format(time.RFC3339), msg)
}

func recordRollbackFailure(logFile, rollbackErrFile string, err error) error {
	appendWatchdogLog(logFile, "[ERR] "+err.Error())
	if strings.TrimSpace(rollbackErrFile) != "" {
		_ = state.AtomicWriteFile(rollbackErrFile, []byte(err.Error()+"\n"), 0o600)
	}
	return err
}

// RunSSHWatchdog sleeps for timeoutSec; under lockFile it re-reads unconfirmedFile and rolls back if expectedToken matches,
// then marks firewall state dirty in stateFile. If rollback fails, unconfirmedFile and prevSnapFile are preserved.
func RunSSHWatchdog(ctx context.Context, unconfirmedFile, prevSnapFile, rulesNFT, logFile, rollbackErrFile, lockFile, stateFile, expectedToken string, hadPrevTable bool, timeoutSec int) error {
	if timeoutSec <= 0 {
		timeoutSec = 60
	}
	return RunSSHWatchdogDuration(ctx, unconfirmedFile, prevSnapFile, rulesNFT, logFile, rollbackErrFile, lockFile, stateFile, expectedToken, hadPrevTable, time.Duration(timeoutSec)*time.Second)
}

// RunSSHWatchdogDuration is the duration-typed core of RunSSHWatchdog.
func RunSSHWatchdogDuration(ctx context.Context, unconfirmedFile, prevSnapFile, rulesNFT, logFile, rollbackErrFile, lockFile, stateFile, expectedToken string, hadPrevTable bool, timeout time.Duration) error {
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
	if strings.TrimSpace(lockFile) == "" {
		return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚失败: 缺少 lockFile 参数"))
	}
	var lk *state.FileLock
	retryLogged := false
	for {
		var lErr error
		lk, lErr = watchdogAcquireLock(lockFile, false, watchdogLockSlice)
		if lErr == nil {
			break
		}
		if !errors.Is(lErr, state.ErrLockTimeout) {
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚获取互斥锁失败: %w", lErr))
		}
		// Read-only peek on lock timeout: never remove markers or snapshots outside the lock.
		if rawPeek, pErr := os.ReadFile(unconfirmedFile); pErr != nil {
			if os.IsNotExist(pErr) {
				appendWatchdogLog(logFile, "skip rollback: marker already removed while waiting for lock")
				return nil
			}
		} else if expectedToken != "" && MarkerContentHash(rawPeek) != expectedToken {
			appendWatchdogLog(logFile, "skip rollback: marker generation mismatch while waiting for lock")
			return nil
		}
		if !retryLogged {
			appendWatchdogLog(logFile, "[WARN] 获取回滚锁超时，持续重试中: "+lErr.Error())
			retryLogged = true
		}
		rt := time.NewTimer(watchdogLockRetryInterval)
		select {
		case <-ctx.Done():
			rt.Stop()
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚等待互斥锁被取消: %w", ctx.Err()))
		case <-rt.C:
		}
	}
	defer lk.Release()

	rawMarker, err := os.ReadFile(unconfirmedFile)
	if err != nil {
		if os.IsNotExist(err) {
			_ = os.Remove(prevSnapFile)
			appendWatchdogLog(logFile, "skip rollback: marker already removed inside lock")
			return nil
		}
		return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚读取未确认标记失败: %w", err))
	}
	if strings.TrimSpace(string(rawMarker)) == "" {
		_ = os.Remove(unconfirmedFile)
		_ = os.Remove(prevSnapFile)
		return nil
	}
	if expectedToken != "" && MarkerContentHash(rawMarker) != expectedToken {
		appendWatchdogLog(logFile, "skip rollback: marker generation mismatch (superseded by newer apply)")
		return nil
	}
	if hadPrevTable {
		snap, err := os.ReadFile(prevSnapFile)
		if err != nil {
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚失败（保留未确认标记）: 读取旧防火墙快照失败: %w", err))
		}
		if len(bytes.TrimSpace(snap)) == 0 {
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚失败（保留未确认标记）: 旧防火墙快照为空: %s", prevSnapFile))
		}
		if err := watchdogApplyNFT(context.Background(), "inet", FWTable, string(snap), rulesNFT); err != nil {
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚恢复旧防火墙规则失败（保留未确认标记）: %w", err))
		}
	} else {
		if err := watchdogClearNFT(context.Background(), "inet", FWTable, rulesNFT); err != nil {
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚清空防火墙失败（保留未确认标记）: %w", err))
		}
	}
	if strings.TrimSpace(stateFile) != "" {
		st, loadErr := state.LoadApplied(stateFile)
		if loadErr != nil {
			appendWatchdogLog(logFile, "[WARN] 回滚后读取 state.json 失败: "+loadErr.Error())
		}
		st.FWHash = ""
		st.FWCacheHash = ""
		st.SSHPolicyHash = ""
		if saveErr := state.SaveApplied(stateFile, st); saveErr != nil {
			return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚已完成但标记 state dirty 失败: %w", saveErr))
		}
	}
	if err := os.Remove(unconfirmedFile); err != nil && !os.IsNotExist(err) {
		return recordRollbackFailure(logFile, rollbackErrFile, fmt.Errorf("SSH 回滚已完成但清理未确认标记失败: %w", err))
	}
	_ = os.Remove(prevSnapFile)
	_ = os.Remove(rollbackErrFile)
	appendWatchdogLog(logFile, "[OK] SSH 超时未确认，已自动回滚防火墙规则并标记 state dirty")
	return nil
}
