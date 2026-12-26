package cli

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/fw"
	"github.com/yellowdking/setip/internal/state"
	"github.com/yellowdking/setip/internal/sys"
)

func (a *App) cmdStatus(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	cfg, err := a.loadOrInitConfig()
	if err != nil {
		if jsonOut {
			a.printJSON(map[string]any{"ok": false, "error": err.Error()})
		} else {
			fmt.Fprintf(a.stderr(), "[ERR] %v\n", err)
		}
		return 1
	}
	ops := a.getOps()
	st, _ := state.LoadApplied(a.Paths.StateFile)
	fwLoaded, _ := ops.nftTableExists(ctx, "inet", fw.FWTable)
	pfLoaded, _ := ops.nftTableExists(ctx, "ip", fw.PFTable)
	fwDirty := state.ComputeModuleHash(cfg, "fw") != st.FWHash
	pfDirty := state.ComputeModuleHash(cfg, "pf") != st.PFHash
	npmDirty := state.ComputeModuleHash(cfg, "npm") != st.NPMHash
	fwUnconfirmed := state.IsFWUnconfirmed(a.Paths.UnconfirmedFW)
	rollbackErr := ""
	if b, rErr := os.ReadFile(a.Paths.RollbackErrFW); rErr == nil {
		rollbackErr = strings.TrimSpace(string(b))
	}

	fwRules := cfg.FWRules
	if fwRules == nil {
		fwRules = []config.FWRule{}
	}
	pfRules := cfg.PFRules
	if pfRules == nil {
		pfRules = []config.PFRule{}
	}
	npmGroups := cfg.NPMGroups
	if npmGroups == nil {
		npmGroups = []config.NPMGroup{}
	}

	if jsonOut {
		fwMod := map[string]any{
			"enabled":      cfg.Firewall.Enabled,
			"table_loaded": fwLoaded,
			"dirty":        fwDirty,
			"paused":       state.IsPaused(a.Paths.PauseFWFile),
			"unconfirmed":  fwUnconfirmed,
		}
		if rollbackErr != "" {
			fwMod["rollback_error"] = rollbackErr
		}
		a.printJSON(map[string]any{
			"ok":                true,
			"version":           Version,
			"applied_data_hash": st.AppliedDataHash,
			"modules": map[string]any{
				"fw":  fwMod,
				"pf":  map[string]any{"enabled": cfg.Forward.Enabled, "table_loaded": pfLoaded, "dirty": pfDirty, "paused": state.IsPaused(a.Paths.PausePFFile)},
				"npm": map[string]any{"enabled": cfg.NPM.Enabled, "dirty": npmDirty, "runtime": cfg.NPM.Runtime},
			},
			"fw_rules":   fwRules,
			"pf_rules":   pfRules,
			"npm_groups": npmGroups,
		})
		return 0
	}
	fmt.Fprintf(a.stdout(), "setip v%s\n", Version)
	fmt.Fprintf(a.stdout(), "  防火墙: %s | 转发: %s | NPM: %s\n",
		modBadge(cfg.Firewall.Enabled, fwLoaded, fwDirty, state.IsPaused(a.Paths.PauseFWFile)),
		modBadge(cfg.Forward.Enabled, pfLoaded, pfDirty, state.IsPaused(a.Paths.PausePFFile)),
		modBadge(cfg.NPM.Enabled, cfg.NPM.Enabled && !npmDirty, npmDirty, false))
	if fwUnconfirmed {
		fmt.Fprintln(a.stdout(), "  待确认: 防火墙存在未确认 SSH 回滚保护")
	}
	if rollbackErr != "" {
		fmt.Fprintf(a.stdout(), "  回滚异常: %s\n", rollbackErr)
	}
	return 0
}

func modBadge(enabled, loaded, dirty, paused bool) string {
	if paused {
		return "已暂停"
	}
	if !enabled {
		return "关闭"
	}
	if dirty {
		return "待应用"
	}
	if loaded {
		return "已生效"
	}
	return "未加载"
}

func (a *App) cmdDoctor(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	cfg, err := a.loadOrInitConfig()
	type check struct {
		ID     string `json:"id"`
		Level  string `json:"level"`
		Title  string `json:"title"`
		Detail string `json:"detail"`
	}
	checks := []check{}
	if err != nil {
		checks = append(checks, check{"config", "critical", "配置文件", err.Error()})
		if jsonOut {
			a.printJSON(map[string]any{"ok": false, "checks": checks, "probes": []any{}})
		} else {
			fmt.Fprintf(a.stderr(), "[ERR] 配置文件异常: %v\n", err)
		}
		return 1
	}
	checks = append(checks, check{"config", "ok", "配置文件", "正常"})
	if _, err := os.Stat(filepath.Join(a.Paths.CacheDir, "china.txt")); err != nil {
		checks = append(checks, check{"ip_cache", "warn", "IP 缓存", "缺失"})
	} else {
		checks = append(checks, check{"ip_cache", "ok", "IP 缓存", "正常"})
	}
	ops := a.getOps()
	needBoot := (cfg.Firewall.Enabled && len(cfg.FWRules) > 0) || (cfg.Forward.Enabled && len(cfg.PFRules) > 0)
	if needBoot {
		if ops.bootMatchesReality(a.Paths, true) {
			checks = append(checks, check{"boot_service", "ok", "开机自启", "正常"})
		} else {
			checks = append(checks, check{"boot_service", "warn", "开机自启", "服务缺失或未启用（可运行 setip apply 修复）"})
		}
	} else if !ops.bootMatchesReality(a.Paths, false) {
		checks = append(checks, check{"boot_service", "warn", "开机自启", "存在残留开机服务（可运行 setip apply 清理）"})
	}
	if sys.NeedsScheduler(cfg) {
		if ops.schedulerMatchesReality(ctx, cfg, a.Paths) {
			checks = append(checks, check{"scheduler", "ok", "定时任务", "正常"})
		} else {
			checks = append(checks, check{"scheduler", "warn", "定时任务", "定时任务缺失或不一致（可运行 setip apply 修复）"})
		}
	} else if !ops.schedulerMatchesReality(ctx, cfg, a.Paths) {
		checks = append(checks, check{"scheduler", "warn", "定时任务", "存在残留定时任务（可运行 setip apply 清理）"})
	}
	type probe struct {
		ListenPort string `json:"lport"`
		TargetHost string `json:"thost"`
		Status     string `json:"status"`
		LatencyMs  int64  `json:"latency_ms"`
	}
	probes := []probe{}
	resolved, _, _, _ := ops.resolvePFTargets(ctx, cfg, a.Paths.PFDNSState)
	for i, r := range cfg.PFRules {
		if !r.Enabled {
			continue
		}
		ip := resolved[i]
		if ip == "" {
			probes = append(probes, probe{r.ListenPort, r.TargetHost, "dns_fail", 0})
			continue
		}
		if r.Proto == "udp" {
			probes = append(probes, probe{r.ListenPort, r.TargetHost, "udp_skip", 0})
			continue
		}
		tp := r.TargetPort
		if strings.EqualFold(tp, "same") {
			tp = r.ListenPort
		}
		pNum, _, _ := config.ValidatePortOrRange(tp)
		st, ms := fw.ProbeTCP(ctx, ip, pNum, 2*time.Second)
		probes = append(probes, probe{r.ListenPort, r.TargetHost, st, ms})
	}
	if jsonOut {
		a.printJSON(map[string]any{"ok": true, "checks": checks, "probes": probes})
		return 0
	}
	for _, c := range checks {
		fmt.Fprintf(a.stdout(), "[%s] %s: %s\n", strings.ToUpper(c.Level), c.Title, c.Detail)
	}
	for _, p := range probes {
		if p.Status == "ok" {
			fmt.Fprintf(a.stdout(), "  转发 %s -> %s: 已连通 %dms\n", p.ListenPort, p.TargetHost, p.LatencyMs)
		} else {
			fmt.Fprintf(a.stdout(), "  转发 %s -> %s: %s\n", p.ListenPort, p.TargetHost, p.Status)
		}
	}
	return 0
}

func (a *App) cmdTest(args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	pos := positionalArgs(args)
	if len(pos) < 1 {
		a.failOut(jsonOut, "用法: setip test <IP> [端口] [--json]")
		return 1
	}
	lock, err := state.AcquireLock(a.Paths.LockFile, true, 10*time.Second)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	port := ""
	if len(pos) >= 2 {
		port = pos[1]
	}
	res, err := fw.SimulateIP(cfg, a.Paths.CacheDir, pos[0], port)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	if jsonOut {
		a.printJSON(map[string]any{"ok": true, "result": res})
		return 0
	}
	fmt.Fprintf(a.stdout(), "IP: %s | 归属: %s | 判定: %s (%s)\n", res.IP, emptyDash(res.Province), res.Verdict, res.Reason)
	return 0
}
