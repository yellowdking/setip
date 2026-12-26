package cli

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/region"
	"github.com/yellowdking/setip/internal/state"
)

func (a *App) cmdFW(ctx context.Context, args []string) int {
	if len(args) == 0 || strings.HasPrefix(args[0], "-") {
		a.failOut(hasFlag(args, "--json"), "用法: setip fw <list|add|edit|del|toggle> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
	if err := rejectUnknownFlags(rest, map[string]bool{"--json": true, "--apply": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	doApply := hasFlag(rest, "--apply")
	pos := positionalArgs(rest)

	lock, err := state.AcquireLock(a.Paths.LockFile, sub == "list", 30*time.Second)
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

	applySingleFWWithChanged := func(action string, changed bool, textMsg string) int {
		applied := false
		skipReason := ""
		var extra map[string]any
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoFW: true, Quiet: jsonOut})
			if rep.Degraded {
				extra = map[string]any{"degraded": true, "degraded_reason": rep.DegradedReason}
			}
			if rc != 0 {
				return a.mutationOut(jsonOut, false, action, changed, rep.FW.Applied, rep.FW.SkipReason, "配置已保存但应用失败: "+rep.Error, extra, "")
			}
			applied = rep.FW.Applied
			skipReason = rep.FW.SkipReason
		}
		return a.mutationOut(jsonOut, true, action, changed, applied, skipReason, "", extra, textMsg)
	}
	applySingleFW := func(action string, textMsg string) int {
		return applySingleFWWithChanged(action, true, textMsg)
	}

	switch sub {
	case "list":
		if jsonOut {
			rules := cfg.FWRules
			if rules == nil {
				rules = []config.FWRule{}
			}
			a.printJSON(map[string]any{"ok": true, "rules": rules})
			return 0
		}
		for i, r := range cfg.FWRules {
			fmt.Fprintf(a.stdout(), "[%d] %s -> %s%s\n", i+1, region.FormatDisplay(r.Regions), strings.Join(r.Ports, ","), offTag(r.Enabled))
		}
		return 0
	case "add":
		if len(pos) < 2 {
			a.failOut(jsonOut, "用法: setip fw add <地区> <端口> [--apply] [--json]")
			return 1
		}
		regs, ports, err := parseFWInputs(pos[0], pos[1])
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		dup := false
		if cfg.Firewall.Enabled {
			for _, r := range cfg.FWRules {
				if r.Enabled && region.EqualSets(r.Regions, regs) && equalStringSets(r.Ports, ports) {
					dup = true
					break
				}
			}
		}
		if !dup {
			cfg.FWRules = append(cfg.FWRules, config.FWRule{Regions: regs, Ports: ports, Enabled: true})
			cfg.Firewall.Enabled = true
			if err := cfg.Save(a.Paths.ConfigFile); err != nil {
				a.failOut(jsonOut, err.Error())
				return 1
			}
		}
		lock.Release()
		if dup {
			return applySingleFWWithChanged("add", false, fmt.Sprintf("[OK] 已存在相同端口限制: %s -> %s", region.FormatDisplay(regs), strings.Join(ports, ",")))
		}
		return applySingleFW("add", fmt.Sprintf("[OK] 已添加端口限制: %s -> %s", region.FormatDisplay(regs), strings.Join(ports, ",")))
	case "edit":
		if len(pos) < 3 {
			a.failOut(jsonOut, "用法: setip fw edit <序号> <地区> <端口> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.FWRules) {
			a.failOut(jsonOut, "无效序号")
			return 1
		}
		regs, ports, err := parseFWInputs(pos[1], pos[2])
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		cfg.FWRules[idx-1].Regions = regs
		cfg.FWRules[idx-1].Ports = ports
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		return applySingleFW("edit", fmt.Sprintf("[OK] 已修改第 %d 条端口限制: %s -> %s", idx, region.FormatDisplay(regs), strings.Join(ports, ",")))
	case "toggle":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip fw toggle <序号> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.FWRules) {
			a.failOut(jsonOut, "无效序号")
			return 1
		}
		cfg.FWRules[idx-1].Enabled = !cfg.FWRules[idx-1].Enabled
		newEnabled := cfg.FWRules[idx-1].Enabled
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		stLabel := "停用"
		if newEnabled {
			stLabel = "启用"
		}
		return applySingleFW("toggle", fmt.Sprintf("[OK] 第 %d 条端口限制已%s", idx, stLabel))
	case "del":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip fw del <序号> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.FWRules) {
			a.failOut(jsonOut, "无效序号")
			return 1
		}
		cfg.FWRules = append(cfg.FWRules[:idx-1], cfg.FWRules[idx:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		return applySingleFW("del", fmt.Sprintf("[OK] 已删除第 %d 条端口限制", idx))
	default:
		a.failOut(jsonOut, "未知 fw 子命令: "+sub)
		return 1
	}
}

func parseFWInputs(regionStr, portStr string) ([]string, []string, error) {
	regs, err := region.ParseList(regionStr)
	if err != nil {
		return nil, nil, err
	}
	ports := strings.Fields(strings.ReplaceAll(portStr, ",", " "))
	if len(ports) == 0 {
		return nil, nil, fmt.Errorf("端口不能为空")
	}
	for _, p := range ports {
		if _, _, err := config.ValidatePortOrRange(p); err != nil {
			return nil, nil, err
		}
	}
	return regs, ports, nil
}
