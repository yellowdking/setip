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

func (a *App) cmdPF(ctx context.Context, args []string) int {
	if len(args) == 0 || strings.HasPrefix(args[0], "-") {
		a.failOut(hasFlag(args, "--json"), "用法: setip pf <list|add|edit|del|toggle> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
	if err := rejectUnknownFlags(rest, map[string]bool{"--json": true, "--apply": true}, map[string]bool{"--proto": true, "--label": true, "--geoip": true}); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	doApply := hasFlag(rest, "--apply")
	proto, protoExplicit := flagValExplicit(rest, "--proto")
	if !protoExplicit {
		proto = "tcp"
	}
	label, labelExplicit := flagValExplicit(rest, "--label")
	geoipStr, _ := flagValExplicit(rest, "--geoip")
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

	switch sub {
	case "list":
		if jsonOut {
			rules := cfg.PFRules
			if rules == nil {
				rules = []config.PFRule{}
			}
			a.printJSON(map[string]any{"ok": true, "rules": rules})
			return 0
		}
		for i, r := range cfg.PFRules {
			fmt.Fprintf(a.stdout(), "[%d] %s/%s -> %s:%s [%s]%s\n", i+1, r.ListenPort, r.Proto, r.TargetHost, r.TargetPort, r.Label, offTag(r.Enabled))
		}
		return 0
	case "add":
		if len(pos) < 2 {
			a.failOut(jsonOut, "用法: setip pf add <监听端口> <目标主机> [目标端口] [--proto tcp|udp|both] [--label 备注] [--geoip 地区] [--apply] [--json]")
			return 1
		}
		lp, th := pos[0], pos[1]
		tp := lp
		if len(pos) >= 3 {
			tp = pos[2]
		}
		if !labelExplicit {
			label = "pf_" + lp
		}
		hitIdx := -1
		for i, r := range cfg.PFRules {
			if r.Enabled && r.ListenPort == lp && strings.EqualFold(r.TargetHost, th) && r.TargetPort == tp && r.Proto == proto {
				hitIdx = i
				break
			}
		}
		changed := false
		effLabel := label
		if hitIdx >= 0 {
			if labelExplicit && label != cfg.PFRules[hitIdx].Label {
				cfg.PFRules[hitIdx].Label = label
				changed = true
			} else {
				effLabel = cfg.PFRules[hitIdx].Label
			}
		} else {
			cfg.PFRules = append(cfg.PFRules, config.PFRule{
				ListenPort: lp, TargetHost: th, TargetPort: tp, Proto: proto, Label: label, Enabled: true,
			})
			cfg.Forward.Enabled = true
			changed = true
		}
		fwChanged := false
		if geoipStr != "" {
			regs, err := region.ParseList(geoipStr)
			if err != nil {
				a.failOut(jsonOut, err.Error())
				return 1
			}
			foundPort := false
			for _, r := range cfg.FWRules {
				for _, p := range r.Ports {
					if p == lp {
						foundPort = true
						if !region.EqualSets(r.Regions, regs) {
							a.failOut(jsonOut, fmt.Sprintf("端口 %s 已存在其他地区规则，无法静默覆盖 --geoip", lp))
							return 1
						}
					}
				}
			}
			if !foundPort {
				cfg.FWRules = append(cfg.FWRules, config.FWRule{Regions: regs, Ports: []string{lp}, Enabled: true})
				cfg.Firewall.Enabled = true
				fwChanged = true
				changed = true
			}
		}
		if changed {
			if err := cfg.Save(a.Paths.ConfigFile); err != nil {
				a.failOut(jsonOut, err.Error())
				return 1
			}
		}
		lock.Release()
		applied := false
		skipReason := ""
		extra := map[string]any{"lport": lp, "thost": th, "tport": tp, "proto": proto, "label": effLabel}
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoPF: true, DoFW: fwChanged, Quiet: jsonOut})
			if rep.Degraded {
				extra["degraded"] = true
				extra["degraded_reason"] = rep.DegradedReason
			}
			if rc != 0 {
				return a.mutationOut(jsonOut, false, "add", changed, false, rep.PF.SkipReason, "配置已保存但应用失败: "+rep.Error, extra, "")
			}
			applied = rep.PF.Applied && (!fwChanged || rep.FW.Applied)
			if rep.PF.SkipReason != "" {
				skipReason = rep.PF.SkipReason
			} else if fwChanged && rep.FW.SkipReason != "" {
				skipReason = rep.FW.SkipReason
			}
		}
		return a.mutationOut(jsonOut, true, "add", changed, applied, skipReason, "", extra,
			fmt.Sprintf("[OK] 端口转发: %s/%s -> %s:%s [%s]", lp, proto, th, tp, effLabel))
	case "edit":
		if len(pos) < 3 {
			a.failOut(jsonOut, "用法: setip pf edit <序号> <监听端口> <目标主机> [目标端口] [--proto tcp|udp|both] [--label 备注] [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.PFRules) {
			a.failOut(jsonOut, "无效序号")
			return 1
		}
		cur := cfg.PFRules[idx-1]
		lp, th := pos[1], pos[2]
		tp := lp
		if len(pos) >= 4 {
			tp = pos[3]
		}
		effProto := cur.Proto
		if protoExplicit {
			effProto = proto
		}
		effLabel := cur.Label
		if labelExplicit {
			effLabel = label
		}
		cfg.PFRules[idx-1] = config.PFRule{
			ListenPort: lp, TargetHost: th, TargetPort: tp, Proto: effProto, Label: effLabel, Enabled: cur.Enabled,
		}
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoPF: true, Quiet: jsonOut})
			if rc != 0 {
				return a.mutationOut(jsonOut, false, "edit", true, rep.PF.Applied, rep.PF.SkipReason, "配置已保存但应用失败: "+rep.Error, nil, "")
			}
			applied = rep.PF.Applied
			skipReason = rep.PF.SkipReason
		}
		return a.mutationOut(jsonOut, true, "edit", true, applied, skipReason, "", nil,
			fmt.Sprintf("[OK] 已修改第 %d 条转发规则: %s/%s -> %s:%s", idx, lp, effProto, th, tp))
	case "toggle":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip pf toggle <序号> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.PFRules) {
			a.failOut(jsonOut, "无效序号")
			return 1
		}
		cfg.PFRules[idx-1].Enabled = !cfg.PFRules[idx-1].Enabled
		newEnabled := cfg.PFRules[idx-1].Enabled
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoPF: true, Quiet: jsonOut})
			if rc != 0 {
				return a.mutationOut(jsonOut, false, "toggle", true, rep.PF.Applied, rep.PF.SkipReason, "配置已保存但应用失败: "+rep.Error, nil, "")
			}
			applied = rep.PF.Applied
			skipReason = rep.PF.SkipReason
		}
		stLabel := "停用"
		if newEnabled {
			stLabel = "启用"
		}
		return a.mutationOut(jsonOut, true, "toggle", true, applied, skipReason, "", nil,
			fmt.Sprintf("[OK] 第 %d 条转发规则已%s", idx, stLabel))
	case "del":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip pf del <序号> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.PFRules) {
			a.failOut(jsonOut, "无效序号")
			return 1
		}
		cfg.PFRules = append(cfg.PFRules[:idx-1], cfg.PFRules[idx:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoPF: true, Quiet: jsonOut})
			if rc != 0 {
				return a.mutationOut(jsonOut, false, "del", true, rep.PF.Applied, rep.PF.SkipReason, "配置已保存但应用失败: "+rep.Error, nil, "")
			}
			applied = rep.PF.Applied
			skipReason = rep.PF.SkipReason
		}
		return a.mutationOut(jsonOut, true, "del", true, applied, skipReason, "", nil,
			fmt.Sprintf("[OK] 已删除第 %d 条转发规则", idx))
	default:
		a.failOut(jsonOut, "未知 pf 子命令: "+sub)
		return 1
	}
}
