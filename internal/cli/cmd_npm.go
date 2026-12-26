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

func resolveNPMGroupIndex(groups []config.NPMGroup, target string) int {
	if idx, err := strconv.Atoi(target); err == nil && idx >= 1 && idx <= len(groups) {
		return idx - 1
	}
	for i, g := range groups {
		if strings.EqualFold(g.Name, target) {
			return i
		}
	}
	return -1
}

func (a *App) cmdNPM(ctx context.Context, args []string) int {
	if len(args) == 0 || strings.HasPrefix(args[0], "-") {
		a.failOut(hasFlag(args, "--json"), "用法: setip npm <list|add|edit|del|toggle> ...")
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

	applySingleNPMWithChanged := func(action string, changed bool, extra map[string]any, textMsg string) int {
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoNPM: true, Quiet: jsonOut})
			if rep.Degraded {
				if extra == nil {
					extra = map[string]any{}
				}
				extra["degraded"] = true
				extra["degraded_reason"] = rep.DegradedReason
			}
			if rc != 0 {
				return a.mutationOut(jsonOut, false, action, changed, rep.NPM.Applied, rep.NPM.SkipReason, "配置已保存但应用失败: "+rep.Error, extra, "")
			}
			applied = rep.NPM.Applied
			skipReason = rep.NPM.SkipReason
		}
		return a.mutationOut(jsonOut, true, action, changed, applied, skipReason, "", extra, textMsg)
	}
	applySingleNPM := func(action string, extra map[string]any, textMsg string) int {
		return applySingleNPMWithChanged(action, true, extra, textMsg)
	}

	switch sub {
	case "list":
		if jsonOut {
			groups := cfg.NPMGroups
			if groups == nil {
				groups = []config.NPMGroup{}
			}
			a.printJSON(map[string]any{"ok": true, "groups": groups})
			return 0
		}
		for i, g := range cfg.NPMGroups {
			fmt.Fprintf(a.stdout(), "[%d] %s.conf -> %s%s\n", i+1, g.Name, region.FormatDisplay(g.Regions), offTag(g.Enabled))
		}
		return 0
	case "add":
		if len(pos) < 2 {
			a.failOut(jsonOut, "用法: setip npm add <组名> <地区> [--apply] [--json]")
			return 1
		}
		name := pos[0]
		if err := config.ValidateNPMGroupName(name); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		regs, err := region.ParseList(pos[1])
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		updated := false
		changed := true
		for i, g := range cfg.NPMGroups {
			if strings.EqualFold(g.Name, name) {
				if g.Name == name && g.Enabled && cfg.NPM.Enabled && region.EqualSets(g.Regions, regs) {
					changed = false
				} else {
					cfg.NPMGroups[i] = config.NPMGroup{Name: name, Regions: regs, Enabled: true}
				}
				updated = true
				break
			}
		}
		if !updated {
			cfg.NPMGroups = append(cfg.NPMGroups, config.NPMGroup{Name: name, Regions: regs, Enabled: true})
		}
		if changed {
			cfg.NPM.Enabled = true
			if err := cfg.Save(a.Paths.ConfigFile); err != nil {
				a.failOut(jsonOut, err.Error())
				return 1
			}
		}
		lock.Release()
		includePath := strings.TrimRight(cfg.NPM.IncludePrefix, "/") + "/" + name + ".conf"
		return applySingleNPMWithChanged("add", changed, map[string]any{"group": name}, fmt.Sprintf("[OK] 已保存 NPM 组: %s.conf -> %s (include %s;)", name, region.FormatDisplay(regs), includePath))
	case "edit":
		if len(pos) < 2 {
			a.failOut(jsonOut, "用法: setip npm edit <组名|序号> <地区> [--apply] [--json]")
			return 1
		}
		idx := resolveNPMGroupIndex(cfg.NPMGroups, pos[0])
		if idx < 0 {
			a.failOut(jsonOut, "未找到组: "+pos[0])
			return 1
		}
		regs, err := region.ParseList(pos[1])
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		cfg.NPMGroups[idx].Regions = regs
		name := cfg.NPMGroups[idx].Name
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		includePath := strings.TrimRight(cfg.NPM.IncludePrefix, "/") + "/" + name + ".conf"
		return applySingleNPM("edit", map[string]any{"group": name}, fmt.Sprintf("[OK] 已修改 NPM 组: %s.conf -> %s (include %s;)", name, region.FormatDisplay(regs), includePath))
	case "toggle":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip npm toggle <组名|序号> [--apply] [--json]")
			return 1
		}
		idx := resolveNPMGroupIndex(cfg.NPMGroups, pos[0])
		if idx < 0 {
			a.failOut(jsonOut, "未找到组: "+pos[0])
			return 1
		}
		cfg.NPMGroups[idx].Enabled = !cfg.NPMGroups[idx].Enabled
		name := cfg.NPMGroups[idx].Name
		newEnabled := cfg.NPMGroups[idx].Enabled
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		stLabel := "停用"
		if newEnabled {
			stLabel = "启用"
		}
		return applySingleNPM("toggle", map[string]any{"group": name, "enabled": newEnabled}, fmt.Sprintf("[OK] NPM 组 %s 已%s", name, stLabel))
	case "del":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip npm del <组名|序号> [--apply] [--json]")
			return 1
		}
		idx := resolveNPMGroupIndex(cfg.NPMGroups, pos[0])
		if idx < 0 {
			a.failOut(jsonOut, "未找到组: "+pos[0])
			return 1
		}
		name := cfg.NPMGroups[idx].Name
		cfg.NPMGroups = append(cfg.NPMGroups[:idx], cfg.NPMGroups[idx+1:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		return applySingleNPM("del", map[string]any{"group": name}, fmt.Sprintf("[OK] 已删除 NPM 组: %s", name))
	default:
		a.failOut(jsonOut, "未知 npm 子命令: "+sub)
		return 1
	}
}

type PauseModuleStatus struct {
	Requested bool   `json:"requested"`
	Paused    bool   `json:"paused"`
	Error     string `json:"error,omitempty"`
}

type PauseReport struct {
	OK      bool              `json:"ok"`
	Target  string            `json:"target"`
	Minutes int               `json:"minutes"`
	Until   int64             `json:"until"`
	FW      PauseModuleStatus `json:"fw"`
	PF      PauseModuleStatus `json:"pf"`
	Error   string            `json:"error,omitempty"`
}
