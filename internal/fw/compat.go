package fw

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/yellowdking/setip/internal/state"
)

// CompatSnapshot records exact pre-existing sysctl and iptables/firewalld compat state
// so rollback reverses ONLY the side effects added by this transaction.
type CompatSnapshot struct {
	PrevIPForward      string
	SysctlFileExisted  bool
	IPTExisted         map[string]bool // key: "bin|chain"
	FirewalldRunExist  bool
	FirewalldPermExist bool
}

// CaptureCompatSnapshot probes all backends (iptables, iptables-nft, iptables-legacy, firewalld) before apply.
func CaptureCompatSnapshot(ctx context.Context, sysctlDir string) CompatSnapshot {
	snap := CompatSnapshot{
		IPTExisted: map[string]bool{},
	}
	if b, err := os.ReadFile("/proc/sys/net/ipv4/ip_forward"); err == nil {
		snap.PrevIPForward = strings.TrimSpace(string(b))
	}
	sysctlFile := filepath.Join(sysctlDir, "99-zzz-setip-forward.conf")
	if _, err := os.Stat(sysctlFile); err == nil {
		snap.SysctlFileExisted = true
	}
	markSpec := PFConnmark + "/" + PFConnmarkMsk
	for _, bin := range []string{"iptables", "iptables-nft", "iptables-legacy"} {
		if _, err := exec.LookPath(bin); err != nil {
			continue
		}
		for _, chain := range []string{"DOCKER-USER", "FORWARD"} {
			if exec.CommandContext(ctx, bin, "-C", chain, "-m", "connmark", "--mark", markSpec,
				"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() == nil {
				snap.IPTExisted[bin+"|"+chain] = true
			}
		}
	}
	if _, err := exec.LookPath("firewall-cmd"); err == nil {
		if exec.CommandContext(ctx, "firewall-cmd", "--state").Run() == nil {
			if exec.CommandContext(ctx, "firewall-cmd", "--direct", "--query-rule",
				"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
				"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() == nil {
				snap.FirewalldRunExist = true
			}
		}
		if exec.CommandContext(ctx, "firewall-cmd", "--permanent", "--direct", "--query-rule",
			"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
			"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() == nil {
			snap.FirewalldPermExist = true
		}
	}
	return snap
}

// EnableForwardCompat enables net.ipv4.ip_forward=1 and installs connmark ACCEPT across active backends.
func EnableForwardCompat(ctx context.Context, sysctlDir string) error {
	sysctlFile := filepath.Join(sysctlDir, "99-zzz-setip-forward.conf")
	if err := state.AtomicWriteFile(sysctlFile, []byte("net.ipv4.ip_forward = 1\n"), 0o644); err != nil {
		return fmt.Errorf("写入 sysctl 配置失败: %w", err)
	}
	if err := os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1\n"), 0o644); err != nil {
		if _, serr := exec.LookPath("sysctl"); serr != nil {
			return fmt.Errorf("开启 ip_forward 失败: %w（且未找到 sysctl 命令）", err)
		}
		if out, cerr := exec.CommandContext(ctx, "sysctl", "-w", "net.ipv4.ip_forward=1").CombinedOutput(); cerr != nil {
			return fmt.Errorf("开启 ip_forward 失败: %w (%s)", cerr, strings.TrimSpace(string(out)))
		}
	}

	markSpec := PFConnmark + "/" + PFConnmarkMsk
	for _, bin := range []string{"iptables", "iptables-nft", "iptables-legacy"} {
		if _, err := exec.LookPath(bin); err != nil {
			continue
		}
		if exec.CommandContext(ctx, bin, "-nL", "DOCKER-USER").Run() == nil {
			if err := ensureIPTRule(ctx, bin, "DOCKER-USER", markSpec); err != nil {
				return err
			}
		} else if out, err := exec.CommandContext(ctx, bin, "-S", "FORWARD").Output(); err == nil {
			s := string(out)
			if strings.Contains(s, "-P FORWARD DROP") || strings.Contains(s, "-P FORWARD REJECT") || strings.Contains(s, "ufw-before-forward") {
				if err := ensureIPTRule(ctx, bin, "FORWARD", markSpec); err != nil {
					return err
				}
			}
		}
	}
	if _, err := exec.LookPath("firewall-cmd"); err == nil && exec.CommandContext(ctx, "firewall-cmd", "--state").Run() == nil {
		if out, err := exec.CommandContext(ctx, "nft", "list", "chain", "inet", "firewalld", "filter_FORWARD").Output(); err == nil && strings.Contains(string(out), "policy drop") {
			if out, err := exec.CommandContext(ctx, "firewall-cmd", "--direct", "--add-rule",
				"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
				"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").CombinedOutput(); err != nil {
				return fmt.Errorf("firewalld 运行时放行规则添加失败: %w (%s)", err, strings.TrimSpace(string(out)))
			}
			if out, err := exec.CommandContext(ctx, "firewall-cmd", "--permanent", "--direct", "--add-rule",
				"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
				"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").CombinedOutput(); err != nil {
				return fmt.Errorf("firewalld 永久放行规则添加失败: %w (%s)", err, strings.TrimSpace(string(out)))
			}
		}
	}
	return nil
}

// RollbackForwardCompat reverses ONLY the sysctl/iptables/firewalld changes not present in snap.
func RollbackForwardCompat(ctx context.Context, sysctlDir string, snap CompatSnapshot) error {
	var errs []string
	markSpec := PFConnmark + "/" + PFConnmarkMsk
	for _, bin := range []string{"iptables", "iptables-nft", "iptables-legacy"} {
		if _, err := exec.LookPath(bin); err != nil {
			continue
		}
		for _, chain := range []string{"DOCKER-USER", "FORWARD"} {
			if !snap.IPTExisted[bin+"|"+chain] {
				if exec.CommandContext(ctx, bin, "-C", chain, "-m", "connmark", "--mark", markSpec,
					"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() == nil {
					if out, err := exec.CommandContext(ctx, bin, "-D", chain, "-m", "connmark", "--mark", markSpec,
						"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").CombinedOutput(); err != nil {
						errs = append(errs, fmt.Sprintf("%s -D %s: %v (%s)", bin, chain, err, strings.TrimSpace(string(out))))
					}
				}
			}
		}
	}
	if _, err := exec.LookPath("firewall-cmd"); err == nil {
		if !snap.FirewalldRunExist && exec.CommandContext(ctx, "firewall-cmd", "--state").Run() == nil {
			if exec.CommandContext(ctx, "firewall-cmd", "--direct", "--query-rule",
				"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
				"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() == nil {
				if out, err := exec.CommandContext(ctx, "firewall-cmd", "--direct", "--remove-rule",
					"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
					"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").CombinedOutput(); err != nil {
					errs = append(errs, fmt.Sprintf("firewalld runtime remove: %v (%s)", err, strings.TrimSpace(string(out))))
				}
			}
		}
		if !snap.FirewalldPermExist {
			if exec.CommandContext(ctx, "firewall-cmd", "--permanent", "--direct", "--query-rule",
				"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
				"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() == nil {
				if out, err := exec.CommandContext(ctx, "firewall-cmd", "--permanent", "--direct", "--remove-rule",
					"ipv4", "filter", "FORWARD", "0", "-m", "connmark", "--mark", markSpec,
					"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").CombinedOutput(); err != nil {
					errs = append(errs, fmt.Sprintf("firewalld permanent remove: %v (%s)", err, strings.TrimSpace(string(out))))
				}
			}
		}
	}
	if !snap.SysctlFileExisted {
		if err := os.Remove(filepath.Join(sysctlDir, "99-zzz-setip-forward.conf")); err != nil && !os.IsNotExist(err) {
			errs = append(errs, fmt.Sprintf("remove sysctl conf: %v", err))
		}
	}
	if snap.PrevIPForward == "0" {
		if err := os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("0\n"), 0o644); err != nil {
			errs = append(errs, fmt.Sprintf("restore ip_forward=0: %v", err))
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	return nil
}

// DisableForwardCompat cleanly removes setip's forward compat rules & sysctl file.
func DisableForwardCompat(ctx context.Context, sysctlDir string) error {
	return RollbackForwardCompat(ctx, sysctlDir, CompatSnapshot{IPTExisted: map[string]bool{}})
}

func ensureIPTRule(ctx context.Context, bin, chain, markSpec string) error {
	if exec.CommandContext(ctx, bin, "-C", chain, "-m", "connmark", "--mark", markSpec,
		"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").Run() != nil {
		if out, err := exec.CommandContext(ctx, bin, "-I", chain, "1", "-m", "connmark", "--mark", markSpec,
			"-m", "comment", "--comment", "setip-forward", "-j", "ACCEPT").CombinedOutput(); err != nil {
			return fmt.Errorf("%s -I %s 失败: %w (%s)", bin, chain, err, strings.TrimSpace(string(out)))
		}
	}
	return nil
}
