package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/fw"
	"github.com/yellowdking/setip/internal/state"
)

func (a *App) cmdMigrate(args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, map[string]bool{"--from": true}); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	src := a.Paths.LegacyConfFile
	if v, ok := flagValExplicit(args, "--from"); ok {
		src = v
	}
	rep, err := config.MigrateLegacyConfDetailed(src)
	if err != nil {
		a.failOut(jsonOut, fmt.Sprintf("迁移失败: %v", err))
		return 1
	}
	cfg := rep.Config
	if err := cfg.Save(a.Paths.ConfigFile); err != nil {
		a.failOut(jsonOut, fmt.Sprintf("保存新配置失败: %v", err))
		return 1
	}
	warnings := rep.Warnings
	if warnings == nil {
		warnings = []string{}
	}
	if jsonOut {
		a.printJSON(map[string]any{
			"ok":         true,
			"fw_count":   len(cfg.FWRules),
			"pf_count":   len(cfg.PFRules),
			"npm_groups": len(cfg.NPMGroups),
			"discarded":  rep.Discarded,
			"warnings":   warnings,
		})
	} else {
		for _, w := range warnings {
			fmt.Fprintf(a.stderr(), "[WARN] %s\n", w)
		}
		fmt.Fprintf(a.stdout(), "[OK] 已迁移 %s -> %s（防火墙 %d 条，转发 %d 条，NPM 组 %d 个，丢弃 %d 项）\n",
			src, a.Paths.ConfigFile, len(cfg.FWRules), len(cfg.PFRules), len(cfg.NPMGroups), rep.Discarded)
	}
	return 0
}

func (a *App) cmdPauseResumeInternal(ctx context.Context, args []string) int {
	target := flagVal(args, "--target", "all")
	untilStr, ok := flagValExplicit(args, "--until")
	if !ok {
		fmt.Fprintln(a.stderr(), "[ERR] 缺少 --until 参数")
		return 1
	}
	until, err := strconv.ParseInt(untilStr, 10, 64)
	if err != nil || until <= 0 {
		fmt.Fprintf(a.stderr(), "[ERR] 无效的 --until 参数: %q\n", untilStr)
		return 1
	}
	ops := a.getOps()
	wait := time.Unix(until, 0).Sub(ops.now())
	if wait > 0 {
		t := time.NewTimer(wait)
		defer t.Stop()
		select {
		case <-ctx.Done():
			return 1
		case <-t.C:
		}
	}

	opts := applyOptions{Quiet: true}
	if target == "fw" || target == "all" {
		if ps, exists := state.ReadPause(a.Paths.PauseFWFile); exists && ps.Until == until {
			opts.DoFW = true
			opts.IgnorePauseFW = true
		}
	}
	if target == "pf" || target == "all" {
		if ps, exists := state.ReadPause(a.Paths.PausePFFile); exists && ps.Until == until {
			opts.DoPF = true
			opts.IgnorePausePF = true
		}
	}
	if !opts.DoFW && !opts.DoPF {
		return 0
	}
	// applyInternal deletes each pause marker ONLY after that module successfully applies
	rep, rc := a.applyInternal(ctx, opts)
	if a.Paths.WatchdogLog != "" {
		_ = os.MkdirAll(filepath.Dir(a.Paths.WatchdogLog), 0o755)
		if f, oErr := os.OpenFile(a.Paths.WatchdogLog, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600); oErr == nil {
			b, _ := json.Marshal(rep)
			_, _ = fmt.Fprintf(f, "%s _pause-resume target=%s rc=%d report=%s\n", time.Now().UTC().Format(time.RFC3339), target, rc, string(b))
			_ = f.Close()
		}
	}
	return rc
}

func (a *App) cmdPause(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, map[string]bool{"--minutes": true}); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	target := "all"
	mins := 0
	if pos := positionalArgs(args); len(pos) > 0 {
		target = pos[0]
	}
	if target != "fw" && target != "pf" && target != "all" {
		a.failOut(jsonOut, fmt.Sprintf("无效的暂停目标 %q（仅允许 fw/pf/all）", target))
		return 1
	}
	if mStr, ok := flagValExplicit(args, "--minutes"); ok {
		v, err := strconv.Atoi(mStr)
		if err != nil || v <= 0 {
			a.failOut(jsonOut, fmt.Sprintf("--minutes 必须为正整数: %q", mStr))
			return 1
		}
		mins = v
	}

	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	ops := a.getOps()
	until := int64(-1)
	if mins > 0 {
		until = ops.now().Add(time.Duration(mins) * time.Minute).Unix()
	}

	rep := PauseReport{
		Target:  target,
		Minutes: mins,
		Until:   until,
		FW:      PauseModuleStatus{Requested: target == "fw" || target == "all"},
		PF:      PauseModuleStatus{Requested: target == "pf" || target == "all"},
	}
	var errs []string

	if rep.FW.Requested {
		if err := ops.clearNFT(ctx, "inet", fw.FWTable); err != nil {
			rep.FW.Error = fmt.Sprintf("暂停防火墙失败: %v", err)
			errs = append(errs, rep.FW.Error)
		} else if err := state.WritePauseUntil(a.Paths.PauseFWFile, until); err != nil {
			rep.FW.Error = fmt.Sprintf("写入防火墙暂停标记失败: %v", err)
			errs = append(errs, rep.FW.Error)
		} else {
			rep.FW.Paused = true
		}
	}
	if rep.PF.Requested {
		if err := ops.clearNFT(ctx, "ip", fw.PFTable); err != nil {
			rep.PF.Error = fmt.Sprintf("暂停端口转发失败: %v", err)
			errs = append(errs, rep.PF.Error)
		} else if err := state.WritePauseUntil(a.Paths.PausePFFile, until); err != nil {
			rep.PF.Error = fmt.Sprintf("写入端口转发暂停标记失败: %v", err)
			errs = append(errs, rep.PF.Error)
		} else {
			rep.PF.Paused = true
		}
	}

	if mins > 0 && (rep.FW.Paused || rep.PF.Paused) {
		schedTarget := ""
		if rep.FW.Paused && rep.PF.Paused {
			schedTarget = "all"
		} else if rep.FW.Paused {
			schedTarget = "fw"
		} else {
			schedTarget = "pf"
		}
		if err := ops.spawnPauseResume(schedTarget, until); err != nil {
			errs = append(errs, fmt.Sprintf("已暂停但启动到期自动恢复守护失败: %v", err))
		}
	}

	if len(errs) > 0 {
		rep.OK = false
		rep.Error = strings.Join(errs, "; ")
		if jsonOut {
			a.printJSON(rep)
		} else {
			fmt.Fprintf(a.stderr(), "[ERR] %s\n", rep.Error)
		}
		return 1
	}

	rep.OK = true
	if jsonOut {
		a.printJSON(rep)
	} else if mins > 0 {
		fmt.Fprintf(a.stdout(), "[OK] 已暂停: %s（%d 分钟后自动恢复）\n", target, mins)
	} else {
		fmt.Fprintf(a.stdout(), "[OK] 已暂停: %s\n", target)
	}
	return 0
}

func (a *App) cmdResume(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	target := "all"
	if pos := positionalArgs(args); len(pos) > 0 {
		target = pos[0]
	}
	if target != "fw" && target != "pf" && target != "all" {
		a.failOut(jsonOut, fmt.Sprintf("无效的恢复目标 %q（仅允许 fw/pf/all）", target))
		return 1
	}
	opts := applyOptions{Quiet: jsonOut}
	if target == "fw" || target == "all" {
		opts.DoFW = true
		opts.IgnorePauseFW = true
	}
	if target == "pf" || target == "all" {
		opts.DoPF = true
		opts.IgnorePausePF = true
	}
	// applyInternal deletes each pause marker ONLY after that module succeeds
	rep, rc := a.applyInternal(ctx, opts)
	if jsonOut {
		a.printJSON(rep)
	}
	return rc
}

func (a *App) cmdUninstall(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--yes": true, "--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	if !hasFlag(args, "--yes") {
		a.failOut(jsonOut, "非交互卸载必须显式传入 --yes")
		return 1
	}
	if reason := state.DestructiveTargetReason(a.Paths.BaseDir); reason != "" {
		a.failOut(jsonOut, fmt.Sprintf("拒绝删除受保护目录 %s (%s)", a.Paths.BaseDir, reason))
		return 1
	}
	ops := a.getOps()
	_ = ops.clearNFT(ctx, "inet", fw.FWTable, a.Paths.RulesNFT)
	_ = ops.clearNFT(ctx, "ip", fw.PFTable, a.Paths.PFNFT, a.Paths.PFDNSState)
	_ = ops.disableCompat(ctx, a.Paths.SysctlDir)
	_ = ops.syncBoot(ctx, a.Paths, false)
	disabledCfg := config.Default()
	disabledCfg.Cron.Enabled = false
	disabledCfg.Forward.DNSCron = false
	_ = ops.syncScheduler(ctx, disabledCfg, a.Paths)
	_ = os.RemoveAll(a.Paths.BaseDir)
	if state.DestructiveTargetReason(a.Paths.BinPath) == "" {
		_ = os.Remove(a.Paths.BinPath)
	}
	if jsonOut {
		a.printJSON(map[string]any{"ok": true})
	} else {
		fmt.Fprintln(a.stdout(), "[OK] setip 已完全卸载")
	}
	return 0
}

func (a *App) cmdMirror(args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	pos := positionalArgs(args)
	sub := "show"
	if len(pos) > 0 {
		sub = pos[0]
	}
	switch sub {
	case "show", "get":
		mirror := ""
		if cfg, err := config.Load(a.Paths.ConfigFile); err == nil {
			mirror = cfg.General.Mirror
		}
		if jsonOut {
			a.printJSON(map[string]any{"ok": true, "mirror": mirror})
		} else if mirror == "" {
			fmt.Fprintln(a.stdout(), "当前未设置下载加速地址（直连）")
		} else {
			fmt.Fprintln(a.stdout(), mirror)
		}
		return 0
	case "set":
		if len(pos) < 2 {
			a.failOut(jsonOut, "用法: setip mirror set <https://加速地址>")
			return 1
		}
		norm, err := config.NormalizeMirror(pos[1])
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		cfg, err := a.loadOrInitConfig()
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		changed := cfg.General.Mirror != norm
		cfg.General.Mirror = norm
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		if jsonOut {
			a.printJSON(map[string]any{"ok": true, "mirror": norm, "changed": changed})
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已保存下载加速地址: %s\n", norm)
		}
		return 0
	case "clear":
		cfg, err := a.loadOrInitConfig()
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		changed := cfg.General.Mirror != ""
		cfg.General.Mirror = ""
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		if jsonOut {
			a.printJSON(map[string]any{"ok": true, "mirror": "", "changed": changed})
		} else {
			fmt.Fprintln(a.stdout(), "[OK] 已清除下载加速地址（恢复直连）")
		}
		return 0
	default:
		a.failOut(jsonOut, "用法: setip mirror [set <url>|clear] [--json]")
		return 1
	}
}
