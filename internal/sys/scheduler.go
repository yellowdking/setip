package sys

import (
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
	unitPath := filepath.Join(paths.SystemdDir, UnitBoot)
	fi, err := os.Lstat(unitPath)
	if !needBoot {
		return os.IsNotExist(err)
	}
	if err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return false
	}
	raw, err := os.ReadFile(unitPath)
	if err != nil || string(raw) != BootUnitContent(paths.BinPath) {
		return false
	}
	if paths.SystemdDir == "/etc/systemd/system" && hasSystemd() {
		out, err := exec.Command("systemctl", "--no-ask-password", "is-enabled", UnitBoot).Output()
		if err != nil || strings.TrimSpace(string(out)) != "enabled" {
			return false
		}
	}
	return true
}

// SyncBootService atomically writes or removes setip-geoip.service and enables it when systemd is active.
func SyncBootService(ctx context.Context, paths state.Paths, needBoot bool) error {
	unitPath := filepath.Join(paths.SystemdDir, UnitBoot)
	if !needBoot {
		if _, err := os.Stat(unitPath); err == nil {
			_ = exec.CommandContext(ctx, "systemctl", "--no-ask-password", "disable", UnitBoot).Run()
			_ = os.Remove(unitPath)
			_ = exec.CommandContext(ctx, "systemctl", "--no-ask-password", "daemon-reload").Run()
		}
		return nil
	}
	content := BootUnitContent(paths.BinPath)
	if err := state.AtomicWriteFile(unitPath, []byte(content), 0o644); err != nil {
		return fmt.Errorf("写入 %s 失败: %w", UnitBoot, err)
	}
	if hasSystemd() {
		if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "daemon-reload").CombinedOutput(); err != nil {
			return fmt.Errorf("systemctl daemon-reload 失败: %s", strings.TrimSpace(string(out)))
		}
		if out, err := exec.CommandContext(ctx, "systemctl", "--no-ask-password", "enable", UnitBoot).CombinedOutput(); err != nil {
			return fmt.Errorf("启用 %s 失败: %s", UnitBoot, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

// SyncScheduler configures crontab or systemd timers (fail-closed if neither exists when cron is enabled).
func SyncScheduler(ctx context.Context, cfg *config.Config, paths state.Paths) error {
	needGeoIP := cfg.Cron.Enabled
	needPF := cfg.Forward.Enabled && cfg.Forward.DNSCron && hasPFDomainRule(cfg)

	if _, err := exec.LookPath("crontab"); err == nil {
		return syncCrontab(ctx, cfg, paths, needGeoIP, needPF)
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
	out, _ := exec.CommandContext(ctx, "crontab", "-l").Output()
	var kept []string
	for _, line := range strings.Split(string(out), "\n") {
		if strings.Contains(line, CronTagGeoIP) || strings.Contains(line, CronTagPF) {
			continue
		}
		if strings.TrimSpace(line) != "" {
			kept = append(kept, line)
		}
	}
	if needGeoIP {
		kept = append(kept, fmt.Sprintf("%s \"%s\" update >> \"%s\" 2>&1 %s",
			cfg.Cron.Schedule, paths.BinPath, paths.LogFile, CronTagGeoIP))
	}
	if needPF {
		kept = append(kept, fmt.Sprintf("*/5 * * * * \"%s\" pf-refresh >/dev/null 2>&1 %s",
			paths.BinPath, CronTagPF))
	}
	payload := strings.Join(kept, "\n")
	if payload != "" {
		payload += "\n"
	}
	cmd := exec.CommandContext(ctx, "crontab", "-")
	cmd.Stdin = strings.NewReader(payload)
	if b, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("写入 crontab 失败: %s", strings.TrimSpace(string(b)))
	}
	return nil
}

func syncSystemdTimers(ctx context.Context, cfg *config.Config, paths state.Paths, needGeoIP, needPF bool) error {
	updSvc := fmt.Sprintf("[Unit]\nDescription=setip GeoIP auto update\n\n[Service]\nType=oneshot\nExecStart=%s update\n", paths.BinPath)
	updTimer := "[Unit]\nDescription=setip GeoIP auto update timer\n\n[Timer]\nOnCalendar=weekly\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n"
	pfSvc := fmt.Sprintf("[Unit]\nDescription=setip PF DNS refresh\n\n[Service]\nType=oneshot\nExecStart=%s pf-refresh\n", paths.BinPath)
	pfTimer := "[Unit]\nDescription=setip PF DNS refresh timer\n\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=5min\n\n[Install]\nWantedBy=timers.target\n"

	if needGeoIP {
		if err := state.AtomicWriteFile(filepath.Join(paths.SystemdDir, UnitUpdSvc), []byte(updSvc), 0o644); err != nil {
			return err
		}
		if err := state.AtomicWriteFile(filepath.Join(paths.SystemdDir, UnitUpdTimer), []byte(updTimer), 0o644); err != nil {
			return err
		}
	}
	if needPF {
		if err := state.AtomicWriteFile(filepath.Join(paths.SystemdDir, UnitPFSvc), []byte(pfSvc), 0o644); err != nil {
			return err
		}
		if err := state.AtomicWriteFile(filepath.Join(paths.SystemdDir, UnitPFTimer), []byte(pfTimer), 0o644); err != nil {
			return err
		}
	}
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
