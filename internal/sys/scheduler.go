package sys

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/state"
)

const (
	UnitBoot     = "setip-geoip.service"
	UnitUpdSvc   = "setip-update.service"
	UnitUpdTimer = "setip-update.timer"
	UnitPFSvc    = "setip-pf-refresh.service"
	UnitPFTimer  = "setip-pf-refresh.timer"
	CronTagGeoIP = "# setip-geoip-auto-update"
	CronTagPF    = "# setip-pf-dns-refresh"
)

// BootUnitContent returns the canonical systemd unit content for setip-geoip.service.
func BootUnitContent(binPath string) string {
	return fmt.Sprintf(`[Unit]
Description=setip GeoIP Firewall & Port Forwarding
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=%s apply --cache
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
`, binPath)
}

// BootServiceMatchesReality reports whether the on-disk systemd boot unit (and enablement when using /etc/systemd/system) matches needBoot.
func BootServiceMatchesReality(paths state.Paths, needBoot bool) bool {
	return unitMatchesReality(paths, UnitBoot, BootUnitContent(paths.BinPath), needBoot, true)
}

func unitMatchesReality(paths state.Paths, unitName, expectedContent string, need, checkEnabled bool) bool {
	unitPath := filepath.Join(paths.SystemdDir, unitName)
	fi, err := os.Lstat(unitPath)
	if !need {
		return os.IsNotExist(err)
	}
	if err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return false
	}
	raw, err := os.ReadFile(unitPath)
	if err != nil || string(raw) != expectedContent {
		return false
	}
	if checkEnabled && paths.SystemdDir == "/etc/systemd/system" && hasSystemd() {
		out, err := exec.Command("systemctl", "--no-ask-password", "is-enabled", unitName).Output()
		if err != nil || strings.TrimSpace(string(out)) != "enabled" {
			return false
		}
	}
	return true
}

func writeManagedUnitFile(unitPath, content string) error {
	if fi, err := os.Lstat(unitPath); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		// Unlink symlink only (never touch target) before atomic write.
		if err := os.Remove(unitPath); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return state.AtomicWriteFile(unitPath, []byte(content), 0o644)
}

func removeManagedUnitFile(ctx context.Context, paths state.Paths, unitName string, disableFirst bool) error {
	unitPath := filepath.Join(paths.SystemdDir, unitName)
	if _, err := os.Lstat(unitPath); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	useHostSystemd := paths.SystemdDir == "/etc/systemd/system" && hasSystemd()
	if disableFirst && useHostSystemd {
		_ = exec.CommandContext(ctx, "systemctl", "--no-ask-password", "disable", "--now", unitName).Run()
	}
	if err := os.Remove(unitPath); err != nil && !os.IsNotExist(err) {
		return err
	}
	if useHostSystemd {
		_ = exec.CommandContext(ctx, "systemctl", "--no-ask-password", "daemon-reload").Run()
	}
	return nil
}

// SyncBootService atomically writes or removes setip-geoip.service and enables it when systemd is active.
func SyncBootService(ctx context.Context, paths state.Paths, needBoot bool) error {
	unitPath := filepath.Join(paths.SystemdDir, UnitBoot)
	if !needBoot {
		return removeManagedUnitFile(ctx, paths, UnitBoot, true)
	}
	if err := writeManagedUnitFile(unitPath, BootUnitContent(paths.BinPath)); err != nil {
		return fmt.Errorf("写入 %s 失败: %w", UnitBoot, err)
	}
	if paths.SystemdDir == "/etc/systemd/system" && hasSystemd() {
		if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "daemon-reload").CombinedOutput(); err != nil {
			return fmt.Errorf("systemctl daemon-reload 失败: %s", strings.TrimSpace(string(out)))
		}
		if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "enable", UnitBoot).CombinedOutput(); err != nil {
			return fmt.Errorf("启用 %s 失败: %s", UnitBoot, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

var (
	lookPathCrontab = exec.LookPath
	readCrontabFn   = readSystemCrontab
	writeCrontabFn  = writeSystemCrontab
)

func readSystemCrontab(ctx context.Context) (string, error) {
	var stdout, stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, "crontab", "-l")
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return classifyCrontabReadResult(stdout.String(), stderr.String(), err)
}

func classifyCrontabReadResult(stdout, stderr string, err error) (string, error) {
	if err == nil {
		return stdout, nil
	}
	low := strings.ToLower(strings.TrimSpace(stderr))
	if strings.Contains(low, "no crontab for") ||
		(strings.Contains(low, "can't open") && strings.Contains(low, "no such file")) {
		return "", nil
	}
	return "", fmt.Errorf("读取现有 crontab 失败: %s (%w)", strings.TrimSpace(stderr), err)
}

func isManagedCronLine(line, tag string) bool {
	s := strings.TrimSpace(line)
	return s != "" && !strings.HasPrefix(s, "#") && strings.Contains(s, tag)
}

func staleSystemdTimersExist(paths state.Paths) bool {
	for _, unit := range []string{UnitUpdSvc, UnitUpdTimer, UnitPFSvc, UnitPFTimer} {
		if _, err := os.Lstat(filepath.Join(paths.SystemdDir, unit)); !os.IsNotExist(err) {
			return true
		}
	}
	return false
}

func cleanupSystemdTimers(ctx context.Context, paths state.Paths) error {
	for _, item := range []struct {
		unit    string
		disable bool
	}{
		{UnitUpdTimer, true},
		{UnitUpdSvc, false},
		{UnitPFTimer, true},
		{UnitPFSvc, false},
	} {
		if err := removeManagedUnitFile(ctx, paths, item.unit, item.disable); err != nil {
			return err
		}
	}
	return nil
}

func writeSystemCrontab(ctx context.Context, payload string) error {
	cmd := exec.CommandContext(ctx, "crontab", "-")
	cmd.Stdin = strings.NewReader(payload)
	if b, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("写入 crontab 失败: %s", strings.TrimSpace(string(b)))
	}
	return nil
}

// NeedsScheduler reports whether GeoIP auto-update or PF DNS refresh scheduling is enabled.
func NeedsScheduler(cfg *config.Config) bool {
	return cfg.Cron.Enabled || (cfg.Forward.Enabled && cfg.Forward.DNSCron && hasPFDomainRule(cfg))
}

// ExpectedGeoIPCronLine returns the canonical crontab entry for setip GeoIP updates.
func ExpectedGeoIPCronLine(cfg *config.Config, paths state.Paths) string {
	return fmt.Sprintf("%s \"%s\" update >> \"%s\" 2>&1 %s",
		cfg.Cron.Schedule, paths.BinPath, paths.LogFile, CronTagGeoIP)
}

// ExpectedPFCronLine returns the canonical crontab entry for setip PF DNS refresh.
func ExpectedPFCronLine(paths state.Paths) string {
	return fmt.Sprintf("*/5 * * * * \"%s\" pf-refresh >/dev/null 2>&1 %s",
		paths.BinPath, CronTagPF)
}

func systemdTimerContents(paths state.Paths) (updSvc, updTimer, pfSvc, pfTimer string) {
	updSvc = fmt.Sprintf("[Unit]\nDescription=setip GeoIP auto update\n\n[Service]\nType=oneshot\nExecStart=%s update\n", paths.BinPath)
	updTimer = "[Unit]\nDescription=setip GeoIP auto update timer\n\n[Timer]\nOnCalendar=weekly\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n"
	pfSvc = fmt.Sprintf("[Unit]\nDescription=setip PF DNS refresh\n\n[Service]\nType=oneshot\nExecStart=%s pf-refresh\n", paths.BinPath)
	pfTimer = "[Unit]\nDescription=setip PF DNS refresh timer\n\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=5min\n\n[Install]\nWantedBy=timers.target\n"
	return
}

// SchedulerMatchesReality reports whether live crontab entries or systemd timers match cfg and paths.
func SchedulerMatchesReality(ctx context.Context, cfg *config.Config, paths state.Paths) bool {
	needGeoIP := cfg.Cron.Enabled
	needPF := cfg.Forward.Enabled && cfg.Forward.DNSCron && hasPFDomainRule(cfg)

	if _, err := lookPathCrontab("crontab"); err == nil {
		raw, err := readCrontabFn(ctx)
		if err != nil {
			return false
		}
		var geoLines, pfLines []string
		for _, line := range strings.Split(raw, "\n") {
			if isManagedCronLine(line, CronTagGeoIP) {
				geoLines = append(geoLines, strings.TrimSpace(line))
			}
			if isManagedCronLine(line, CronTagPF) {
				pfLines = append(pfLines, strings.TrimSpace(line))
			}
		}
		if needGeoIP {
			if len(geoLines) != 1 || geoLines[0] != ExpectedGeoIPCronLine(cfg, paths) {
				return false
			}
		} else if len(geoLines) != 0 {
			return false
		}
		if needPF {
			if len(pfLines) != 1 || pfLines[0] != ExpectedPFCronLine(paths) {
				return false
			}
		} else if len(pfLines) != 0 {
			return false
		}
		if staleSystemdTimersExist(paths) {
			return false
		}
		return true
	}

	if hasSystemd() {
		updSvc, updTimer, pfSvc, pfTimer := systemdTimerContents(paths)
		return unitMatchesReality(paths, UnitUpdSvc, updSvc, needGeoIP, false) &&
			unitMatchesReality(paths, UnitUpdTimer, updTimer, needGeoIP, true) &&
			unitMatchesReality(paths, UnitPFSvc, pfSvc, needPF, false) &&
			unitMatchesReality(paths, UnitPFTimer, pfTimer, needPF, true)
	}

	return !(needGeoIP || needPF)
}

// SyncScheduler configures crontab or systemd timers (fail-closed if neither exists when cron is enabled).
func SyncScheduler(ctx context.Context, cfg *config.Config, paths state.Paths) error {
	needGeoIP := cfg.Cron.Enabled
	needPF := cfg.Forward.Enabled && cfg.Forward.DNSCron && hasPFDomainRule(cfg)

	if _, err := lookPathCrontab("crontab"); err == nil {
		if err := syncCrontab(ctx, cfg, paths, needGeoIP, needPF); err != nil {
			return err
		}
		return cleanupSystemdTimers(ctx, paths)
	}
	if hasSystemd() {
		return syncSystemdTimers(ctx, cfg, paths, needGeoIP, needPF)
	}
	if needGeoIP || needPF {
		return fmt.Errorf("系统未安装 crontab 且无可用 systemd，无法启用定时任务")
	}
	return nil
}

func syncCrontab(ctx context.Context, cfg *config.Config, paths state.Paths, needGeoIP, needPF bool) error {
	out, err := readCrontabFn(ctx)
	if err != nil {
		return err
	}
	var kept []string
	for _, line := range strings.Split(out, "\n") {
		if isManagedCronLine(line, CronTagGeoIP) || isManagedCronLine(line, CronTagPF) {
			continue
		}
		if strings.TrimSpace(line) != "" {
			kept = append(kept, line)
		}
	}
	if needGeoIP {
		kept = append(kept, ExpectedGeoIPCronLine(cfg, paths))
	}
	if needPF {
		kept = append(kept, ExpectedPFCronLine(paths))
	}
	payload := strings.Join(kept, "\n")
	if payload != "" {
		payload += "\n"
	}
	return writeCrontabFn(ctx, payload)
}

func syncSystemdTimers(ctx context.Context, cfg *config.Config, paths state.Paths, needGeoIP, needPF bool) error {
	updSvc, updTimer, pfSvc, pfTimer := systemdTimerContents(paths)

	if needGeoIP {
		if err := writeManagedUnitFile(filepath.Join(paths.SystemdDir, UnitUpdSvc), updSvc); err != nil {
			return err
		}
		if err := writeManagedUnitFile(filepath.Join(paths.SystemdDir, UnitUpdTimer), updTimer); err != nil {
			return err
		}
	} else {
		if err := removeManagedUnitFile(ctx, paths, UnitUpdTimer, true); err != nil {
			return err
		}
		if err := removeManagedUnitFile(ctx, paths, UnitUpdSvc, false); err != nil {
			return err
		}
	}
	if needPF {
		if err := writeManagedUnitFile(filepath.Join(paths.SystemdDir, UnitPFSvc), pfSvc); err != nil {
			return err
		}
		if err := writeManagedUnitFile(filepath.Join(paths.SystemdDir, UnitPFTimer), pfTimer); err != nil {
			return err
		}
	} else {
		if err := removeManagedUnitFile(ctx, paths, UnitPFTimer, true); err != nil {
			return err
		}
		if err := removeManagedUnitFile(ctx, paths, UnitPFSvc, false); err != nil {
			return err
		}
	}
	if paths.SystemdDir == "/etc/systemd/system" && hasSystemd() {
		if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "daemon-reload").CombinedOutput(); err != nil {
			return fmt.Errorf("systemctl daemon-reload 失败: %s", strings.TrimSpace(string(out)))
		}
		if needGeoIP {
			if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "enable", "--now", UnitUpdTimer).CombinedOutput(); err != nil {
				return fmt.Errorf("启用 %s 失败: %s", UnitUpdTimer, strings.TrimSpace(string(out)))
			}
		}
		if needPF {
			if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "enable", "--now", UnitPFTimer).CombinedOutput(); err != nil {
				return fmt.Errorf("启用 %s 失败: %s", UnitPFTimer, strings.TrimSpace(string(out)))
			}
		}
	}
	return nil
}

func hasSystemd() bool {
	if _, err := os.Stat("/run/systemd/system"); err != nil {
		return false
	}
	_, err := exec.LookPath("systemctl")
	return err == nil
}

func hasPFDomainRule(cfg *config.Config) bool {
	for _, r := range cfg.PFRules {
		if r.Enabled && !strings.Contains(r.TargetHost, ":") {
			// Domain if not valid IPv4
			if err := config.ValidatePFHost(r.TargetHost); err == nil {
				parts := strings.Split(r.TargetHost, ".")
				if len(parts) != 4 {
					return true
				}
				allDigits := true
				for _, p := range parts {
					for _, c := range p {
						if c < '0' || c > '9' {
							allDigits = false
						}
					}
				}
				if !allDigits {
					return true
				}
			}
		}
	}
	return false
}
