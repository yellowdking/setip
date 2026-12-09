package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/fw"
	"github.com/yellowdking/setip/internal/geoip"
	"github.com/yellowdking/setip/internal/npm"
	"github.com/yellowdking/setip/internal/region"
	"github.com/yellowdking/setip/internal/state"
	"github.com/yellowdking/setip/internal/sys"
)

const Version = "3.0.0"

// App coordinates CLI operations with explicit Paths and strong typing.
type App struct {
	Paths state.Paths
}

// NewApp creates an App with default paths.
func NewApp() *App {
	return &App{Paths: state.DefaultPaths()}
}

func printJSON(v any) {
	b, _ := json.Marshal(v)
	fmt.Println(string(b))
}

func (a *App) loadOrInitConfig() (*config.Config, error) {
	if _, err := os.Stat(a.Paths.ConfigFile); err == nil {
		return config.Load(a.Paths.ConfigFile)
	}
	return config.Default(), nil
}

// Run dispatches CLI arguments and returns exit code.
func (a *App) Run(ctx context.Context, args []string) int {
	if len(args) == 0 {
		return a.RunInteractive(ctx)
	}
	switch args[0] {
	case "-v", "--version", "version":
		fmt.Printf("setip v%s\n", Version)
		return 0
	case "-h", "--help", "help":
		printHelp()
		return 0
	case "migrate":
		return a.cmdMigrate(args[1:])
	case "apply":
		return a.cmdApply(ctx, args[1:], false)
	case "update":
		return a.cmdApply(ctx, args[1:], true)
	case "pf-refresh":
		return a.cmdPFRefresh(ctx)
	case "status":
		return a.cmdStatus(ctx, args[1:])
	case "doctor":
		return a.cmdDoctor(ctx, args[1:])
	case "test":
		return a.cmdTest(args[1:])
	case "fw":
		return a.cmdFW(ctx, args[1:])
	case "pf":
		return a.cmdPF(ctx, args[1:])
	case "npm":
		return a.cmdNPM(ctx, args[1:])
	case "pause":
		return a.cmdPause(ctx, args[1:])
	case "resume":
		return a.cmdResume(ctx, args[1:])
	case "uninstall":
		return a.cmdUninstall(ctx, args[1:])
	default:
		fmt.Fprintf(os.Stderr, "[ERR] 未知命令: %s（使用 setip --help 查看用法）\n", args[0])
		return 1
	}
}

func printHelp() {
	fmt.Printf(`setip v%s

用法:
  setip                                       进入交互菜单
  setip apply [--fw|--pf|--npm] [--refresh] [--strict-refresh] [--allow-unsigned] [--force]
  setip update                                联网更新 IP 库并同步规则
  setip pf-refresh                            刷新端口转发域名解析
  setip status [--json]                       查看当前状态
  setip doctor [--json]                       系统与转发体检
  setip test <IP> [端口] [--json]             离线模拟测试 IP 放行结果
  setip fw <list|add|del|toggle> ...          管理端口地区限制
  setip pf <list|add|del|toggle> ...          管理端口转发
  setip npm <list|add|del|toggle> ...         管理 NPM 地区组
  setip pause [fw|pf|all] [--minutes N]       临时暂停规则
  setip resume [fw|pf|all]                    恢复暂停规则
  setip migrate [--from path]                 迁移旧版 geoip.conf 至 config.toml
  setip uninstall --yes                       完全卸载
  setip --version                             显示版本
`, Version)
}

func (a *App) cmdMigrate(args []string) int {
	src := a.Paths.LegacyConfFile
	for i := 0; i < len(args); i++ {
		if args[i] == "--from" && i+1 < len(args) {
			src = args[i+1]
			i++
		}
	}
	cfg, err := config.MigrateLegacyConf(src)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 迁移失败: %v\n", err)
		return 1
	}
	if err := cfg.Save(a.Paths.ConfigFile); err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 保存新配置失败: %v\n", err)
		return 1
	}
	fmt.Printf("[OK] 已迁移 %s -> %s（防火墙 %d 条，转发 %d 条，NPM 组 %d 个）\n",
		src, a.Paths.ConfigFile, len(cfg.FWRules), len(cfg.PFRules), len(cfg.NPMGroups))
	return 0
}

func (a *App) cmdApply(ctx context.Context, args []string, isUpdate bool) int {
	doFW, doPF, doNPM := false, false, false
	refresh := isUpdate
	strictRefresh := false
	allowUnsigned := os.Getenv("SETIP_ALLOW_UNSIGNED_DATA") == "1"
	allowExpansion := os.Getenv("SETIP_ALLOW_EXPANSION") == "1"
	allowShrink := os.Getenv("SETIP_ALLOW_SHRINK") == "1"
	force := os.Getenv("SETIP_FORCE") == "1"

	for _, arg := range args {
		switch arg {
		case "--fw":
			doFW = true
		case "--pf":
			doPF = true
		case "--npm":
			doNPM = true
		case "--refresh":
			refresh = true
		case "--strict-refresh":
			refresh = true
			strictRefresh = true
		case "--cache":
			refresh = false
		case "--allow-unsigned":
			allowUnsigned = true
		case "--allow-expansion":
			allowExpansion = true
		case "--allow-shrink":
			allowShrink = true
		case "--force":
			force = true
		default:
			fmt.Fprintf(os.Stderr, "[ERR] 未知参数: %s\n", arg)
			return 1
		}
	}
	if !doFW && !doPF && !doNPM {
		doFW, doPF, doNPM = true, true, true
	}

	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
		return 1
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 加载配置失败: %v\n", err)
		return 1
	}
	st, err := state.LoadApplied(a.Paths.StateFile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 加载状态失败: %v\n", err)
		return 1
	}

	// Determine required IP list files
	reqSet := map[string]bool{}
	needLists := false
	if doFW && cfg.Firewall.Enabled {
		for _, r := range cfg.FWRules {
			if r.Enabled {
				needLists = true
				for _, tok := range r.Regions {
					if s, err := region.ResolveToken(tok); err == nil {
						if fk, err := region.FileKeyForShort(s); err == nil {
							reqSet[fk] = true
						}
					}
				}
			}
		}
	}
	if doNPM && cfg.NPM.Enabled {
		needLists = true
		if cfg.NPM.AllProvinces {
			for _, p := range region.Provinces {
				reqSet[p.Code+".txt"] = true
			}
		}
		for _, g := range cfg.NPMGroups {
			if g.Enabled {
				for _, tok := range g.Regions {
					if s, err := region.ResolveToken(tok); err == nil {
						if fk, err := region.FileKeyForShort(s); err == nil {
							reqSet[fk] = true
						}
					}
				}
			}
		}
	}

	workDir, err := os.MkdirTemp("", "setip-work-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 创建临时目录失败: %v\n", err)
		return 1
	}
	defer os.RemoveAll(workDir)
	srcDir := filepath.Join(workDir, "src")
	pendingDataTS := ""

	if needLists {
		reqSet["china.txt"] = true
		reqSet["cn.txt"] = true
		var reqFiles []string
		for k := range reqSet {
			reqFiles = append(reqFiles, k)
		}
		sort.Strings(reqFiles)
		pubKey := geoip.BuiltinDataPubKeyHex
		if os.Getenv("SETIP_NO_ROOT_CHECK") == "1" && os.Getenv("SETIP_DATA_PUBKEY") != "" {
			pubKey = os.Getenv("SETIP_DATA_PUBKEY")
		}
		res, err := geoip.SyncIPLists(ctx, srcDir, reqFiles, geoip.SyncOptions{
			BaseURL:        cfg.General.BaseURL,
			Proxy:          cfg.General.Proxy,
			CacheDir:       a.Paths.CacheDir,
			ForceRefresh:   refresh,
			StrictRefresh:  strictRefresh,
			AllowUnsigned:  allowUnsigned,
			AllowExpansion: allowExpansion,
			AllowShrink:    allowShrink,
			AppliedDataTS:  st.AppliedDataTS,
			PubKeyHex:      pubKey,
		})
		if err != nil {
			fmt.Fprintf(os.Stderr, "[ERR] IP 名单同步失败: %v\n", err)
			return 1
		}
		pendingDataTS = res.ManifestTS
	}

	dataApplied := false

	// 1. Firewall
	if doFW {
		if !force && state.IsPaused(a.Paths.PauseFWFile) {
			fmt.Fprintln(os.Stderr, "[WARN] 防火墙处于暂停状态，已跳过（加 --force 可覆盖）")
		} else if !force && state.IsFWUnconfirmed(a.Paths.UnconfirmedFW) {
			fmt.Fprintln(os.Stderr, "[WARN] 检测到未确认回滚标记，已跳过重载防火墙（加 --force 可覆盖）")
		} else {
			nftText, cnt, err := fw.GenerateFWRuleset(cfg, srcDir)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[ERR] 生成防火墙规则失败: %v\n", err)
				return 1
			}
			if cnt > 0 {
				if err := fw.ApplyNFTAtomic(ctx, "inet", fw.FWTable, nftText, a.Paths.RulesNFT); err != nil {
					fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
					return 1
				}
				_ = os.Remove(a.Paths.PauseFWFile)
				_ = os.Remove(a.Paths.UnconfirmedFW)
				dataApplied = true
				fmt.Printf("[OK] 防火墙规则已生效（%d 条）\n", cnt)
			} else {
				if err := fw.ClearNFTTable(ctx, "inet", fw.FWTable, a.Paths.RulesNFT); err != nil {
					fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
					return 1
				}
				fmt.Println("[OK] 防火墙已清空")
			}
			st.FWHash = state.ComputeModuleHash(cfg, "fw")
		}
	}

	// 2. Port Forwarding
	if doPF {
		if !force && state.IsPaused(a.Paths.PausePFFile) {
			fmt.Fprintln(os.Stderr, "[WARN] 端口转发处于暂停状态，已跳过（加 --force 可覆盖）")
		} else {
			resolved, _, staleUDP, err := fw.ResolvePFTargets(ctx, cfg, a.Paths.PFDNSState)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[ERR] 端口转发域名解析失败: %v\n", err)
				return 1
			}
			pfText, cnt, err := fw.GeneratePFRuleset(cfg, resolved)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[ERR] 生成端口转发规则失败: %v\n", err)
				return 1
			}
			if cnt > 0 {
				compatSnap := fw.CaptureCompatSnapshot(ctx, a.Paths.SysctlDir)
				if err := fw.ApplyNFTAtomic(ctx, "ip", fw.PFTable, pfText, a.Paths.PFNFT); err != nil {
					fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
					return 1
				}
				if err := fw.EnableForwardCompat(ctx, a.Paths.SysctlDir); err != nil {
					fw.RollbackForwardCompat(ctx, a.Paths.SysctlDir, compatSnap)
					fmt.Fprintf(os.Stderr, "[ERR] 启用内核转发兼容失败（已回滚）: %v\n", err)
					return 1
				}
				fw.CleanupStaleUDPConntrack(ctx, staleUDP)
				_ = os.Remove(a.Paths.PausePFFile)
				fmt.Printf("[OK] 端口转发已生效（%d 条）\n", cnt)
			} else {
				if err := fw.ClearNFTTable(ctx, "ip", fw.PFTable, a.Paths.PFNFT, a.Paths.PFDNSState); err != nil {
					fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
					return 1
				}
				fw.DisableForwardCompat(ctx, a.Paths.SysctlDir)
				fmt.Println("[OK] 端口转发已清空")
			}
			st.PFHash = state.ComputeModuleHash(cfg, "pf")
		}
	}

	// 3. NPM
	if doNPM && cfg.NPM.Enabled {
		genDir := filepath.Join(workDir, "npm")
		cnt, err := npm.GenerateConfs(cfg, srcDir, genDir)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[ERR] 生成 NPM 规则失败: %v\n", err)
			return 1
		}
		reloaded, err := npm.DeployConfs(ctx, cfg, genDir)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[ERR] 部署 NPM 规则失败: %v\n", err)
			return 1
		}
		if cnt > 0 {
			dataApplied = true
		}
		st.NPMHash = state.ComputeModuleHash(cfg, "npm")
		if reloaded {
			fmt.Printf("[OK] NPM 规则已重载生效（%d 个文件）\n", cnt)
		} else {
			fmt.Printf("[OK] NPM 规则无变更（%d 个文件）\n", cnt)
		}
	}

	// Commit AppliedDataTS ONLY when FW or NPM actually applied IP lists
	if dataApplied && pendingDataTS != "" {
		st.AppliedDataTS = pendingDataTS
	}
	if err := state.SaveApplied(a.Paths.StateFile, st); err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 保存应用状态失败: %v\n", err)
		return 1
	}

	needBoot := (cfg.Firewall.Enabled && len(cfg.FWRules) > 0) || (cfg.Forward.Enabled && len(cfg.PFRules) > 0)
	if err := sys.SyncBootService(ctx, a.Paths, needBoot); err != nil {
		fmt.Fprintf(os.Stderr, "[WARN] 同步开机服务失败: %v\n", err)
	}
	if err := sys.SyncScheduler(ctx, cfg, a.Paths); err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] 同步定时任务失败: %v\n", err)
		return 1
	}
	return 0
}

func (a *App) cmdPFRefresh(ctx context.Context) int {
	return a.cmdApply(ctx, []string{"--pf"}, false)
}

func (a *App) cmdStatus(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
	cfg, err := a.loadOrInitConfig()
	if err != nil {
		if jsonOut {
			printJSON(map[string]any{"ok": false, "error": err.Error()})
		} else {
			fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
		}
		return 1
	}
	st, _ := state.LoadApplied(a.Paths.StateFile)
	fwLoaded, _ := fw.NFTTableExists(ctx, "inet", fw.FWTable)
	pfLoaded, _ := fw.NFTTableExists(ctx, "ip", fw.PFTable)
	fwDirty := state.ComputeModuleHash(cfg, "fw") != st.FWHash
	pfDirty := state.ComputeModuleHash(cfg, "pf") != st.PFHash
	npmDirty := state.ComputeModuleHash(cfg, "npm") != st.NPMHash

	if jsonOut {
		printJSON(map[string]any{
			"ok":              true,
			"version":         Version,
			"applied_data_ts": st.AppliedDataTS,
			"modules": map[string]any{
				"fw":  map[string]any{"enabled": cfg.Firewall.Enabled, "table_loaded": fwLoaded, "dirty": fwDirty, "paused": state.IsPaused(a.Paths.PauseFWFile)},
				"pf":  map[string]any{"enabled": cfg.Forward.Enabled, "table_loaded": pfLoaded, "dirty": pfDirty, "paused": state.IsPaused(a.Paths.PausePFFile)},
				"npm": map[string]any{"enabled": cfg.NPM.Enabled, "dirty": npmDirty, "runtime": cfg.NPM.Runtime},
			},
			"fw_rules":   cfg.FWRules,
			"pf_rules":   cfg.PFRules,
			"npm_groups": cfg.NPMGroups,
		})
		return 0
	}
	fmt.Printf("setip v%s\n", Version)
	fmt.Printf("  防火墙: %s | 转发: %s | NPM: %s\n",
		modBadge(cfg.Firewall.Enabled, fwLoaded, fwDirty, state.IsPaused(a.Paths.PauseFWFile)),
		modBadge(cfg.Forward.Enabled, pfLoaded, pfDirty, state.IsPaused(a.Paths.PausePFFile)),
		modBadge(cfg.NPM.Enabled, cfg.NPM.Enabled && !npmDirty, npmDirty, false))
	if st.AppliedDataTS != "" {
		fmt.Printf("  IP 数据基线: %s\n", st.AppliedDataTS)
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
	cfg, err := a.loadOrInitConfig()
	type check struct {
		ID     string `json:"id"`
		Level  string `json:"level"`
		Title  string `json:"title"`
		Detail string `json:"detail"`
	}
	var checks []check
	if err != nil {
		checks = append(checks, check{"config", "critical", "配置文件", err.Error()})
		if jsonOut {
			printJSON(map[string]any{"ok": false, "checks": checks})
		} else {
			fmt.Fprintf(os.Stderr, "[ERR] 配置文件异常: %v\n", err)
		}
		return 1
	}
	checks = append(checks, check{"config", "ok", "配置文件", "正常"})
	if _, err := os.Stat(filepath.Join(a.Paths.CacheDir, "china.txt")); err != nil {
		checks = append(checks, check{"ip_cache", "warn", "IP 缓存", "缺失"})
	} else {
		checks = append(checks, check{"ip_cache", "ok", "IP 缓存", "正常"})
	}
	type probe struct {
		ListenPort string `json:"lport"`
		TargetHost string `json:"thost"`
		Status     string `json:"status"`
		LatencyMs  int64  `json:"latency_ms"`
	}
	var probes []probe
	resolved, _, _, _ := fw.ResolvePFTargets(ctx, cfg, a.Paths.PFDNSState)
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
		printJSON(map[string]any{"ok": true, "checks": checks, "probes": probes})
		return 0
	}
	for _, c := range checks {
		fmt.Printf("[%s] %s: %s\n", strings.ToUpper(c.Level), c.Title, c.Detail)
	}
	for _, p := range probes {
		if p.Status == "ok" {
			fmt.Printf("  转发 %s -> %s: 已连通 %dms\n", p.ListenPort, p.TargetHost, p.LatencyMs)
		} else {
			fmt.Printf("  转发 %s -> %s: %s\n", p.ListenPort, p.TargetHost, p.Status)
		}
	}
	return 0
}

func (a *App) cmdTest(args []string) int {
	jsonOut := hasFlag(args, "--json")
	pos := positionalArgs(args)
	if len(pos) < 1 {
		fmt.Fprintln(os.Stderr, "[ERR] 用法: setip test <IP> [端口] [--json]")
		return 1
	}
	lock, err := state.AcquireLock(a.Paths.LockFile, true, 10*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
		return 1
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
		return 1
	}
	port := ""
	if len(pos) >= 2 {
		port = pos[1]
	}
	res, err := fw.SimulateIP(cfg, a.Paths.CacheDir, pos[0], port)
	if err != nil {
		if jsonOut {
			printJSON(map[string]any{"ok": false, "error": err.Error()})
		} else {
			fmt.Fprintf(os.Stderr, "[ERR] %v\n", err)
		}
		return 1
	}
	if jsonOut {
		printJSON(map[string]any{"ok": true, "result": res})
		return 0
	}
	fmt.Printf("IP: %s | 归属: %s | 判定: %s (%s)\n", res.IP, emptyDash(res.Province), res.Verdict, res.Reason)
	return 0
}

func (a *App) cmdFW(ctx context.Context, args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "[ERR] 用法: setip fw <list|add|del|toggle> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
	doApply := hasFlag(rest, "--apply")
	pos := positionalArgs(rest)

	lock, err := state.AcquireLock(a.Paths.LockFile, sub == "list", 30*time.Second)
	if err != nil {
		failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		failOut(jsonOut, err.Error())
		return 1
	}

	switch sub {
	case "list":
		if jsonOut {
			printJSON(map[string]any{"ok": true, "rules": cfg.FWRules})
			return 0
		}
		for i, r := range cfg.FWRules {
			fmt.Printf("[%d] %s -> %s%s\n", i+1, region.FormatDisplay(r.Regions), strings.Join(r.Ports, ","), offTag(r.Enabled))
		}
		return 0
	case "add":
		if len(pos) < 2 {
			failOut(jsonOut, "用法: setip fw add <地区> <端口> [--apply] [--json]")
			return 1
		}
		regs, err := region.ParseList(pos[0])
		if err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		ports := strings.Fields(strings.ReplaceAll(pos[1], ",", " "))
		for _, p := range ports {
			if _, _, err := config.ValidatePortOrRange(p); err != nil {
				failOut(jsonOut, err.Error())
				return 1
			}
		}
		cfg.FWRules = append(cfg.FWRules, config.FWRule{Regions: regs, Ports: ports, Enabled: true})
		cfg.Firewall.Enabled = true
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		if doApply {
			if rc := a.cmdApply(ctx, []string{"--fw"}, false); rc != 0 {
				failOut(jsonOut, "配置已保存但应用失败")
				return 1
			}
			applied = true
		}
		if jsonOut {
			printJSON(map[string]any{"ok": true, "action": "add", "changed": true, "applied": applied})
		} else {
			fmt.Printf("[OK] 已添加端口限制: %s -> %s\n", region.FormatDisplay(regs), strings.Join(ports, ","))
		}
		return 0
	case "del":
		if len(pos) < 1 {
			failOut(jsonOut, "用法: setip fw del <序号> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.FWRules) {
			failOut(jsonOut, "无效序号")
			return 1
		}
		cfg.FWRules = append(cfg.FWRules[:idx-1], cfg.FWRules[idx:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		if doApply {
			if rc := a.cmdApply(ctx, []string{"--fw"}, false); rc != 0 {
				failOut(jsonOut, "配置已保存但应用失败")
				return 1
			}
			applied = true
		}
		if jsonOut {
			printJSON(map[string]any{"ok": true, "action": "del", "changed": true, "applied": applied})
		} else {
			fmt.Printf("[OK] 已删除第 %d 条端口限制\n", idx)
		}
		return 0
	default:
		failOut(jsonOut, "未知 fw 子命令: "+sub)
		return 1
	}
}

func (a *App) cmdPF(ctx context.Context, args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "[ERR] 用法: setip pf <list|add|del> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
	doApply := hasFlag(rest, "--apply")
	proto := flagVal(rest, "--proto", "tcp")
	label, labelExplicit := flagValExplicit(rest, "--label")
	geoipStr, _ := flagValExplicit(rest, "--geoip")
	pos := positionalArgs(rest)

	lock, err := state.AcquireLock(a.Paths.LockFile, sub == "list", 30*time.Second)
	if err != nil {
		failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		failOut(jsonOut, err.Error())
		return 1
	}

	switch sub {
	case "list":
		if jsonOut {
			printJSON(map[string]any{"ok": true, "rules": cfg.PFRules})
			return 0
		}
		for i, r := range cfg.PFRules {
			fmt.Printf("[%d] %s/%s -> %s:%s [%s]%s\n", i+1, r.ListenPort, r.Proto, r.TargetHost, r.TargetPort, r.Label, offTag(r.Enabled))
		}
		return 0
	case "add":
		if len(pos) < 2 {
			failOut(jsonOut, "用法: setip pf add <监听端口> <目标主机> [目标端口] [--proto tcp|udp|both] [--label 备注] [--geoip 地区] [--apply] [--json]")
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
		// Check idempotent hit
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
				failOut(jsonOut, err.Error())
				return 1
			}
			// Check existing FW rule on same port
			foundPort := false
			for _, r := range cfg.FWRules {
				for _, p := range r.Ports {
					if p == lp {
						foundPort = true
						if !region.EqualSets(r.Regions, regs) {
							failOut(jsonOut, fmt.Sprintf("端口 %s 已存在其他地区规则，无法静默覆盖 --geoip", lp))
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
				failOut(jsonOut, err.Error())
				return 1
			}
		}
		lock.Release()
		applied := false
		if doApply {
			applyFlags := []string{"--pf"}
			if fwChanged {
				applyFlags = append(applyFlags, "--fw")
			}
			if rc := a.cmdApply(ctx, applyFlags, false); rc != 0 {
				failOut(jsonOut, "配置已保存但应用失败")
				return 1
			}
			applied = true
		}
		if jsonOut {
			printJSON(map[string]any{"ok": true, "action": "add", "changed": changed, "applied": applied, "lport": lp, "thost": th, "tport": tp, "proto": proto, "label": effLabel})
		} else {
			fmt.Printf("[OK] 端口转发: %s/%s -> %s:%s [%s]\n", lp, proto, th, tp, effLabel)
		}
		return 0
	case "del":
		if len(pos) < 1 {
			failOut(jsonOut, "用法: setip pf del <序号> [--apply] [--json]")
			return 1
		}
		idx, err := strconv.Atoi(pos[0])
		if err != nil || idx < 1 || idx > len(cfg.PFRules) {
			failOut(jsonOut, "无效序号")
			return 1
		}
		cfg.PFRules = append(cfg.PFRules[:idx-1], cfg.PFRules[idx:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		if doApply {
			if rc := a.cmdApply(ctx, []string{"--pf"}, false); rc != 0 {
				failOut(jsonOut, "配置已保存但应用失败")
				return 1
			}
		}
		if jsonOut {
			printJSON(map[string]any{"ok": true, "action": "del", "changed": true, "applied": doApply})
		} else {
			fmt.Printf("[OK] 已删除第 %d 条转发规则\n", idx)
		}
		return 0
	default:
		failOut(jsonOut, "未知 pf 子命令: "+sub)
		return 1
	}
}

func (a *App) cmdNPM(ctx context.Context, args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "[ERR] 用法: setip npm <list|add|del> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
	doApply := hasFlag(rest, "--apply")
	pos := positionalArgs(rest)

	lock, err := state.AcquireLock(a.Paths.LockFile, sub == "list", 30*time.Second)
	if err != nil {
		failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		failOut(jsonOut, err.Error())
		return 1
	}

	switch sub {
	case "list":
		if jsonOut {
			printJSON(map[string]any{"ok": true, "groups": cfg.NPMGroups})
			return 0
		}
		for i, g := range cfg.NPMGroups {
			fmt.Printf("[%d] %s.conf -> %s%s\n", i+1, g.Name, region.FormatDisplay(g.Regions), offTag(g.Enabled))
		}
		return 0
	case "add":
		if len(pos) < 2 {
			failOut(jsonOut, "用法: setip npm add <组名> <地区> [--apply] [--json]")
			return 1
		}
		name := pos[0]
		if err := config.ValidateNPMGroupName(name); err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		regs, err := region.ParseList(pos[1])
		if err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		updated := false
		for i, g := range cfg.NPMGroups {
			if strings.EqualFold(g.Name, name) {
				cfg.NPMGroups[i] = config.NPMGroup{Name: name, Regions: regs, Enabled: true}
				updated = true
				break
			}
		}
		if !updated {
			cfg.NPMGroups = append(cfg.NPMGroups, config.NPMGroup{Name: name, Regions: regs, Enabled: true})
		}
		cfg.NPM.Enabled = true
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		if doApply {
			if rc := a.cmdApply(ctx, []string{"--npm"}, false); rc != 0 {
				failOut(jsonOut, "配置已保存但应用失败")
				return 1
			}
		}
		if jsonOut {
			printJSON(map[string]any{"ok": true, "action": "add", "changed": true, "applied": doApply, "group": name})
		} else {
			fmt.Printf("[OK] 已保存 NPM 组: %s.conf -> %s\n", name, region.FormatDisplay(regs))
		}
		return 0
	case "del":
		if len(pos) < 1 {
			failOut(jsonOut, "用法: setip npm del <组名> [--apply] [--json]")
			return 1
		}
		target := pos[0]
		idx := -1
		for i, g := range cfg.NPMGroups {
			if strings.EqualFold(g.Name, target) {
				idx = i
				break
			}
		}
		if idx < 0 {
			failOut(jsonOut, "未找到组: "+target)
			return 1
		}
		cfg.NPMGroups = append(cfg.NPMGroups[:idx], cfg.NPMGroups[idx+1:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		if doApply {
			if rc := a.cmdApply(ctx, []string{"--npm"}, false); rc != 0 {
				failOut(jsonOut, "配置已保存但应用失败")
				return 1
			}
		}
		if jsonOut {
			printJSON(map[string]any{"ok": true, "action": "del", "changed": true, "applied": doApply})
		} else {
			fmt.Printf("[OK] 已删除 NPM 组: %s\n", target)
		}
		return 0
	default:
		failOut(jsonOut, "未知 npm 子命令: "+sub)
		return 1
	}
}

func (a *App) cmdPause(ctx context.Context, args []string) int {
	target := "all"
	mins := 0
	if pos := positionalArgs(args); len(pos) > 0 {
		target = pos[0]
	}
	if mStr, ok := flagValExplicit(args, "--minutes"); ok {
		if v, err := strconv.Atoi(mStr); err == nil && v > 0 {
			mins = v
		}
	}
	if target == "fw" || target == "all" {
		_ = fw.ClearNFTTable(ctx, "inet", fw.FWTable)
		_ = state.WritePause(a.Paths.PauseFWFile, mins)
	}
	if target == "pf" || target == "all" {
		_ = fw.ClearNFTTable(ctx, "ip", fw.PFTable)
		_ = state.WritePause(a.Paths.PausePFFile, mins)
	}
	fmt.Printf("[OK] 已暂停: %s\n", target)
	return 0
}

func (a *App) cmdResume(ctx context.Context, args []string) int {
	target := "all"
	if pos := positionalArgs(args); len(pos) > 0 {
		target = pos[0]
	}
	var flags []string
	if target == "fw" || target == "all" {
		_ = os.Remove(a.Paths.PauseFWFile)
		flags = append(flags, "--fw")
	}
	if target == "pf" || target == "all" {
		_ = os.Remove(a.Paths.PausePFFile)
		flags = append(flags, "--pf")
	}
	return a.cmdApply(ctx, flags, false)
}

func (a *App) cmdUninstall(ctx context.Context, args []string) int {
	if !hasFlag(args, "--yes") {
		fmt.Fprintln(os.Stderr, "[ERR] 非交互卸载必须显式传入 --yes")
		return 1
	}
	if reason := state.DestructiveTargetReason(a.Paths.BaseDir); reason != "" {
		fmt.Fprintf(os.Stderr, "[ERR] 拒绝删除受保护目录 %s (%s)\n", a.Paths.BaseDir, reason)
		return 1
	}
	_ = fw.ClearNFTTable(ctx, "inet", fw.FWTable, a.Paths.RulesNFT)
	_ = fw.ClearNFTTable(ctx, "ip", fw.PFTable, a.Paths.PFNFT, a.Paths.PFDNSState)
	fw.DisableForwardCompat(ctx, a.Paths.SysctlDir)
	_ = sys.SyncBootService(ctx, a.Paths, false)
	_ = os.RemoveAll(a.Paths.BaseDir)
	if state.DestructiveTargetReason(a.Paths.BinPath) == "" {
		_ = os.Remove(a.Paths.BinPath)
	}
	fmt.Println("[OK] setip 已完全卸载")
	return 0
}

func failOut(jsonOut bool, msg string) {
	if jsonOut {
		printJSON(map[string]any{"ok": false, "changed": false, "error": msg})
	} else {
		fmt.Fprintf(os.Stderr, "[ERR] %s\n", msg)
	}
}

func hasFlag(args []string, flag string) bool {
	for _, a := range args {
		if a == flag {
			return true
		}
	}
	return false
}

func flagVal(args []string, flag, def string) string {
	if v, ok := flagValExplicit(args, flag); ok {
		return v
	}
	return def
}

func flagValExplicit(args []string, flag string) (string, bool) {
	pfx := flag + "="
	for i := 0; i < len(args); i++ {
		if strings.HasPrefix(args[i], pfx) {
			return strings.TrimPrefix(args[i], pfx), true
		}
		if args[i] == flag && i+1 < len(args) {
			return args[i+1], true
		}
	}
	return "", false
}

func positionalArgs(args []string) []string {
	var out []string
	valueFlags := map[string]bool{"--proto": true, "--label": true, "--geoip": true, "--minutes": true, "--from": true}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if valueFlags[a] {
			i++
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		out = append(out, a)
	}
	return out
}

func offTag(enabled bool) string {
	if !enabled {
		return " [停用]"
	}
	return ""
}

func emptyDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}
