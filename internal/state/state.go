package state

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
)

// ErrLockTimeout is returned when AcquireLock cannot obtain the flock before timeout.
var ErrLockTimeout = errors.New("lock timeout")

// AppliedState is persisted atomically in /opt/geoip/state.json.
type AppliedState struct {
	FWHash          string `json:"fw_hash"`
	PFHash          string `json:"pf_hash"`
	NPMHash         string `json:"npm_hash"`
	SSHPolicyHash   string `json:"ssh_policy_hash"`
	FWCacheHash     string `json:"fw_cache_hash"`
	NPMCacheHash    string `json:"npm_cache_hash"`
	BootHash        string `json:"boot_hash"`
	SchedulerHash   string `json:"scheduler_hash"`
	AppliedDataHash string `json:"applied_data_hash"`
	AppliedAt       string `json:"applied_at"`
}

// Paths holds all resolved state paths under BaseDir (default /opt/geoip).
type Paths struct {
	BaseDir        string
	ConfigFile     string
	LegacyConfFile string
	StateFile      string
	CacheDir       string
	RulesNFT       string
	PFNFT          string
	PFDNSState     string
	LockFile       string
	PauseFWFile    string
	PausePFFile    string
	UnconfirmedFW  string
	PrevSnapFW     string
	RollbackErrFW  string
	WatchdogLog    string
	LastGoodFW     string
	LogFile        string
	BinPath        string
	PrevBinFile    string
	SystemdDir     string
	SysctlDir      string
}

// DefaultPaths returns standard paths honoring test-mode env overrides.
func DefaultPaths() Paths {
	base := envOr("SETIP_DIR", "/opt/geoip")
	return Paths{
		BaseDir:        base,
		ConfigFile:     filepath.Join(base, "config.toml"),
		LegacyConfFile: filepath.Join(base, "geoip.conf"),
		StateFile:      filepath.Join(base, "state.json"),
		CacheDir:       filepath.Join(base, "cache"),
		RulesNFT:       filepath.Join(base, "fw-rules.nft"),
		PFNFT:          filepath.Join(base, "pf-rules.nft"),
		PFDNSState:     filepath.Join(base, "pf-dns.json"),
		LockFile:       filepath.Join(base, ".setip.lock"),
		PauseFWFile:    filepath.Join(base, ".pause_fw"),
		PausePFFile:    filepath.Join(base, ".pause_pf"),
		UnconfirmedFW:  filepath.Join(base, ".fw_unconfirmed"),
		PrevSnapFW:     filepath.Join(base, ".fw_prev.nft"),
		RollbackErrFW:  filepath.Join(base, ".fw_rollback_err"),
		WatchdogLog:    filepath.Join(base, "watchdog.log"),
		LastGoodFW:     filepath.Join(base, ".fw_last_good.json"),
		LogFile:        filepath.Join(base, "update.log"),
		BinPath:        envOr("SETIP_BIN_PATH", "/usr/local/bin/setip"),
		PrevBinFile:    filepath.Join(base, ".setip.prev"),
		SystemdDir:     envOr("SETIP_SYSTEMD_DIR", "/etc/systemd/system"),
		SysctlDir:      envOr("SETIP_SYSCTL_DIR", "/etc/sysctl.d"),
	}
}

func envOr(k, def string) string {
	if v := strings.TrimSpace(os.Getenv(k)); v != "" {
		return v
	}
	return def
}

// DestructiveTargetReason returns a non-empty reason if p points to a protected system path.
func DestructiveTargetReason(p string) string {
	if strings.TrimSpace(p) == "" {
		return "路径为空"
	}
	clean := filepath.ToSlash(filepath.Clean(p))
	if resolved, err := filepath.EvalSymlinks(p); err == nil {
		clean = filepath.ToSlash(filepath.Clean(resolved))
	}
	protectedExact := map[string]bool{
		"/": true, "/bin": true, "/sbin": true, "/usr": true, "/usr/bin": true,
		"/usr/sbin": true, "/usr/local": true, "/usr/local/bin": true, "/etc": true,
		"/var": true, "/var/www": true, "/opt": true, "/root": true, "/home": true,
		"/boot": true, "/proc": true, "/sys": true, "/dev": true, "/lib": true, "/lib64": true,
	}
	if protectedExact[clean] {
		return fmt.Sprintf("受保护系统目录: %s", clean)
	}
	protectedPrefixes := []string{
		"/etc/", "/boot/", "/proc/", "/sys/", "/dev/", "/usr/lib/", "/usr/bin/",
		"/usr/sbin/", "/bin/", "/sbin/", "/var/lib/docker", "/var/www/", "/root/.ssh",
	}
	for _, pfx := range protectedPrefixes {
		if strings.HasPrefix(clean, pfx) || clean == strings.TrimSuffix(pfx, "/") {
			return fmt.Sprintf("受保护系统路径前缀: %s", pfx)
		}
	}
	return ""
}

// AtomicWriteFile writes data atomically via a same-directory temp file, rejecting directories and symlinks.
func AtomicWriteFile(dst string, data []byte, mode os.FileMode) error {
	if fi, err := os.Lstat(dst); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("拒绝写入符号链接目标: %s", dst)
		}
		if fi.IsDir() {
			return fmt.Errorf("拒绝写入目录目标: %s", dst)
		}
	}
	dir := filepath.Dir(dst)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(dst)+".tmp.*")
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
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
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
	if err := os.Rename(tmpName, dst); err != nil {
		return err
	}
	ok = true
	return nil
}

// LoadApplied reads state.json (rejecting symlinks); returns zero AppliedState if absent.
func LoadApplied(path string) (AppliedState, error) {
	var st AppliedState
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return st, nil
		}
		return st, err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return st, fmt.Errorf("state.json 不能为符号链接或非常规文件: %s", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return st, err
	}
	if err := json.Unmarshal(raw, &st); err != nil {
		return AppliedState{}, fmt.Errorf("state.json 解析失败: %w", err)
	}
	return st, nil
}

// SaveApplied atomically persists state.json.
func SaveApplied(path string, st AppliedState) error {
	st.AppliedAt = time.Now().UTC().Format(time.RFC3339)
	data, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return AtomicWriteFile(path, data, 0o600)
}

// ComputeModuleHash computes deterministic SHA-256 fingerprints for fw / pf / npm config slices.
func ComputeModuleHash(cfg *config.Config, module string) string {
	var payload any
	switch module {
	case "fw":
		payload = struct {
			FW    config.FirewallConfig `json:"fw"`
			Rules []config.FWRule       `json:"rules"`
		}{cfg.Firewall, cfg.FWRules}
	case "pf":
		payload = struct {
			PF    config.ForwardConfig `json:"pf"`
			Rules []config.PFRule      `json:"rules"`
		}{cfg.Forward, cfg.PFRules}
	case "npm":
		payload = struct {
			NPM        config.NPMConfig  `json:"npm"`
			Groups     []config.NPMGroup `json:"groups"`
			ExtraAllow []string          `json:"extra_allow"`
		}{cfg.NPM, cfg.NPMGroups, cfg.Firewall.ExtraAllow}
	default:
		return ""
	}
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// ComputeBootHash computes a deterministic SHA-256 over service/sysctl inputs affecting syncBoot.
func ComputeBootHash(cfg *config.Config, rulesNFT, pfNFT, binPath string) string {
	needBoot := (cfg.Firewall.Enabled && len(cfg.FWRules) > 0) || (cfg.Forward.Enabled && len(cfg.PFRules) > 0)
	payload := struct {
		NeedBoot  bool   `json:"need_boot"`
		FWEnabled bool   `json:"fw_enabled"`
		PFEnabled bool   `json:"pf_enabled"`
		RulesNFT  string `json:"rules_nft"`
		PFNFT     string `json:"pf_nft"`
		BinPath   string `json:"bin_path"`
	}{needBoot, cfg.Firewall.Enabled, cfg.Forward.Enabled, rulesNFT, pfNFT, binPath}
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// ComputeSchedulerHash computes a deterministic SHA-256 over cron inputs affecting syncScheduler.
func ComputeSchedulerHash(cfg *config.Config, binPath string) string {
	payload := struct {
		CronEnabled bool   `json:"cron_enabled"`
		CronSched   string `json:"cron_schedule"`
		PFEnabled   bool   `json:"pf_enabled"`
		PFDNSCron   bool   `json:"pf_dns_cron"`
		BinPath     string `json:"bin_path"`
	}{cfg.Cron.Enabled, cfg.Cron.Schedule, cfg.Forward.Enabled, cfg.Forward.DNSCron, binPath}
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// PauseState represents a module pause marker.
type PauseState struct {
	Until int64 `json:"until"` // -1 = indefinite, >0 = unix epoch
}

// IsPaused reports whether a valid, unexpired pause marker exists without mutating disk state.
func IsPaused(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	var ps PauseState
	if err := json.Unmarshal(raw, &ps); err != nil {
		return false
	}
	if ps.Until == -1 {
		return true
	}
	return ps.Until > 0 && time.Now().Unix() < ps.Until
}

// ReadPause reads a pause marker without deleting it.
func ReadPause(path string) (PauseState, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return PauseState{}, false
	}
	var ps PauseState
	if err := json.Unmarshal(raw, &ps); err != nil {
		return PauseState{}, false
	}
	return ps, true
}

// WritePause writes a pause marker (-1 for indefinite or minutes > 0).
func WritePause(path string, minutes int) error {
	until := int64(-1)
	if minutes > 0 {
		until = time.Now().Add(time.Duration(minutes) * time.Minute).Unix()
	}
	return WritePauseUntil(path, until)
}

// WritePauseUntil writes a pause marker with an explicit unix timestamp (-1 for indefinite).
func WritePauseUntil(path string, until int64) error {
	b, _ := json.Marshal(PauseState{Until: until})
	return AtomicWriteFile(path, append(b, '\n'), 0o600)
}

// IsFWUnconfirmed returns true if a non-empty .fw_unconfirmed marker exists; cleans up empty markers.
func IsFWUnconfirmed(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	if strings.TrimSpace(string(raw)) == "" {
		_ = os.Remove(path)
		return false
	}
	return true
}
