package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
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

const Version = "3.0.1"

type appOps struct {
	syncIPLists      func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error)
	applyNFT         func(ctx context.Context, family, name, ruleset, persistPath string) error
	clearNFT         func(ctx context.Context, family, name string, offlineFiles ...string) error
	snapshotNFT      func(ctx context.Context, family, name, diskFallback string) (string, bool, error)
	rollbackNFT      func(ctx context.Context, family, name, prevSnap string, existedBefore bool, persistPath string, prevPersist []byte, prevPersistExisted bool) error
	nftTableExists   func(ctx context.Context, family, name string) (bool, error)
	resolvePFTargets func(ctx context.Context, cfg *config.Config, dnsStatePath string) (map[int]string, map[string]string, []string, error)
	captureCompat    func(ctx context.Context, sysctlDir string) fw.CompatSnapshot
	enableCompat     func(ctx context.Context, sysctlDir string) error
	rollbackCompat   func(ctx context.Context, sysctlDir string, snap fw.CompatSnapshot) error
	disableCompat    func(ctx context.Context, sysctlDir string) error
	cleanupStaleUDP  func(ctx context.Context, staleIPs []string)
	deployNPM        func(ctx context.Context, cfg *config.Config, genDir string) (bool, npm.CleanResult, error)
	syncBoot         func(ctx context.Context, paths state.Paths, needBoot bool) error
	syncScheduler    func(ctx context.Context, cfg *config.Config, paths state.Paths) error
	detectSSHPorts   func() []int
	spawnWatchdog    func(timeoutSec int, hadPrev bool) error
	spawnPauseResume func(target string, until int64) error
	now              func() time.Time
}

func defaultAppOps() appOps {
	return appOps{
		syncIPLists:      geoip.SyncIPLists,
		applyNFT:         fw.ApplyNFTAtomic,
		clearNFT:         fw.ClearNFTTable,
		snapshotNFT:      fw.SnapshotLiveNFTTable,
		rollbackNFT:      fw.RollbackNFTTable,
		nftTableExists:   fw.NFTTableExists,
		resolvePFTargets: fw.ResolvePFTargets,
		captureCompat:    fw.CaptureCompatSnapshot,
		enableCompat:     fw.EnableForwardCompat,
		rollbackCompat:   fw.RollbackForwardCompat,
		disableCompat:    fw.DisableForwardCompat,
		cleanupStaleUDP:  fw.CleanupStaleUDPConntrack,
		deployNPM:        npm.DeployConfs,
		syncBoot:         sys.SyncBootService,
		syncScheduler:    sys.SyncScheduler,
		detectSSHPorts:   fw.DetectSSHPorts,
		spawnWatchdog: func(timeoutSec int, hadPrev bool) error {
			hp := "0"
			if hadPrev {
				hp = "1"
			}
			return spawnDetachedSelf([]string{"_ssh-watchdog", "--timeout", strconv.Itoa(timeoutSec), "--had-prev", hp})
		},
		spawnPauseResume: func(target string, until int64) error {
			return spawnDetachedSelf([]string{"_pause-resume", "--target", target, "--until", strconv.FormatInt(until, 10)})
		},
		now: time.Now,
	}
}

func spawnDetachedSelf(args []string) error {
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("定位当前可执行文件失败: %w", err)
	}
	cmd := exec.Command(exe, args...)
	cmd.Stdin = nil
	cmd.Stdout = nil
	cmd.Stderr = nil
	configureDetached(cmd)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("启动后台守护进程失败: %w", err)
	}
	_ = cmd.Process.Release()
	return nil
}

// App coordinates CLI operations with explicit Paths and strong typing.
type App struct {
	Paths  state.Paths
	Stdout io.Writer
	Stderr io.Writer
	ops    appOps
}

// NewApp creates an App with default paths.
func NewApp() *App {
	return &App{
		Paths:  state.DefaultPaths(),
		Stdout: os.Stdout,
		Stderr: os.Stderr,
		ops:    defaultAppOps(),
	}
}

func (a *App) stdout() io.Writer {
	if a.Stdout != nil {
		return a.Stdout
	}
	return os.Stdout
}

func (a *App) stderr() io.Writer {
	if a.Stderr != nil {
		return a.Stderr
	}
	return os.Stderr
}

func (a *App) getOps() appOps {
	d := defaultAppOps()
	o := a.ops
	if o.syncIPLists == nil {
		o.syncIPLists = d.syncIPLists
	}
	if o.applyNFT == nil {
		o.applyNFT = d.applyNFT
	}
	if o.clearNFT == nil {
		o.clearNFT = d.clearNFT
	}
	if o.snapshotNFT == nil {
		o.snapshotNFT = d.snapshotNFT
	}
	if o.rollbackNFT == nil {
		o.rollbackNFT = d.rollbackNFT
	}
	if o.nftTableExists == nil {
		o.nftTableExists = d.nftTableExists
	}
	if o.resolvePFTargets == nil {
		o.resolvePFTargets = d.resolvePFTargets
	}
	if o.captureCompat == nil {
		o.captureCompat = d.captureCompat
	}
	if o.enableCompat == nil {
		o.enableCompat = d.enableCompat
	}
	if o.rollbackCompat == nil {
		o.rollbackCompat = d.rollbackCompat
	}
	if o.disableCompat == nil {
		o.disableCompat = d.disableCompat
	}
	if o.cleanupStaleUDP == nil {
		o.cleanupStaleUDP = d.cleanupStaleUDP
	}
	if o.deployNPM == nil {
		o.deployNPM = d.deployNPM
	}
	if o.syncBoot == nil {
		o.syncBoot = d.syncBoot
	}
	if o.syncScheduler == nil {
		o.syncScheduler = d.syncScheduler
	}
	if o.detectSSHPorts == nil {
		o.detectSSHPorts = d.detectSSHPorts
	}
	if o.spawnWatchdog == nil {
		o.spawnWatchdog = d.spawnWatchdog
	}
	if o.spawnPauseResume == nil {
		o.spawnPauseResume = d.spawnPauseResume
	}
	if o.now == nil {
		o.now = d.now
	}
	return o
}

func (a *App) printJSON(v any) {
	b, _ := json.Marshal(v)
	fmt.Fprintln(a.stdout(), string(b))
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
		fmt.Fprintf(a.stdout(), "setip v%s\n", Version)
		return 0
	case "-h", "--help", "help":
		a.printHelp()
		return 0
	case "migrate":
		return a.cmdMigrate(args[1:])
	case "apply":
		return a.cmdApply(ctx, args[1:], false)
	case "update":
		return a.cmdApply(ctx, args[1:], true)
	case "confirm":
		return a.cmdConfirm(args[1:])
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
	case "_ssh-watchdog":
		return a.cmdSSHWatchdogInternal(ctx, args[1:])
	case "_pause-resume":
		return a.cmdPauseResumeInternal(ctx, args[1:])
	default:
		fmt.Fprintf(a.stderr(), "[ERR] 未知命令: %s（使用 setip --help 查看用法）\n", args[0])
		return 1
	}
}

func (a *App) printHelp() {
	fmt.Fprintf(a.stdout(), `setip v%s

用法:
  setip                                       进入交互菜单
  setip apply [--fw|--pf|--npm] [--refresh] [--strict-refresh] [--allow-unsigned] [--force] [--json]
  setip update [--strict-refresh] [--json]    联网更新 IP 库并同步规则
  setip confirm [--json]                      确认涉及 SSH 端口的防火墙变更
  setip pf-refresh                            刷新端口转发域名解析
  setip status [--json]                       查看当前状态
  setip doctor [--json]                       系统与转发体检
  setip test <IP> [端口] [--json]             离线模拟测试 IP 放行结果
  setip fw <list|add|del> ...                 管理端口地区限制
  setip pf <list|add|del> ...                 管理端口转发
  setip npm <list|add|del> ...                管理 NPM 地区组
  setip pause [fw|pf|all] [--minutes N]       临时暂停规则
  setip resume [fw|pf|all]                    恢复暂停规则
  setip migrate [--from path]                 迁移旧版 geoip.conf 至 config.toml
  setip uninstall --yes                       完全卸载
  setip --version                             显示版本
`, Version)
}

// ModuleApplyStatus records the exact execution result of a single module in apply.
type ModuleApplyStatus struct {
	Requested    bool   `json:"requested"`
	Applied      bool   `json:"applied"`
	Skipped      bool   `json:"skipped,omitempty"`
	SkipReason   string `json:"skip_reason,omitempty"`
	Count        int    `json:"count,omitempty"`
	Reloaded     bool   `json:"reloaded,omitempty"`
	RemovedConfs int    `json:"removed_confs,omitempty"`
	Unconfirmed  bool   `json:"unconfirmed,omitempty"`
}

// ApplyReport is the structured result returned by applyInternal.
type ApplyReport struct {
	OK             bool              `json:"ok"`
	FW             ModuleApplyStatus `json:"fw"`
	PF             ModuleApplyStatus `json:"pf"`
	NPM            ModuleApplyStatus `json:"npm"`
	CacheFallback  bool              `json:"cache_fallback,omitempty"`
	FallbackReason string            `json:"fallback_reason,omitempty"`
	Error          string            `json:"error,omitempty"`
}

type applyOptions struct {
	DoFW           bool
	DoPF           bool
	DoNPM          bool
	Refresh        bool
	StrictRefresh  bool
	AllowUnsigned  bool
	AllowExpansion bool
	AllowShrink    bool
	Force          bool
	Quiet          bool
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
		fmt.Fprintf(a.stderr(), "[ERR] 迁移失败: %v\n", err)
		return 1
	}
	if err := cfg.Save(a.Paths.ConfigFile); err != nil {
		fmt.Fprintf(a.stderr(), "[ERR] 保存新配置失败: %v\n", err)
		return 1
	}
	fmt.Fprintf(a.stdout(), "[OK] 已迁移 %s -> %s（防火墙 %d 条，转发 %d 条，NPM 组 %d 个）\n",
		src, a.Paths.ConfigFile, len(cfg.FWRules), len(cfg.PFRules), len(cfg.NPMGroups))
	return 0
}

func (a *App) cmdApply(ctx context.Context, args []string, isUpdate bool) int {
	jsonOut := hasFlag(args, "--json")
	opts := applyOptions{
		Refresh: isUpdate,
		Quiet:   jsonOut,
	}

	for _, arg := range args {
		switch arg {
		case "--fw":
			opts.DoFW = true
		case "--pf":
			opts.DoPF = true
		case "--npm":
			opts.DoNPM = true
		case "--refresh":
			opts.Refresh = true
		case "--strict-refresh":
			opts.Refresh = true
			opts.StrictRefresh = true
		case "--cache":
			opts.Refresh = false
		case "--allow-unsigned":
			opts.AllowUnsigned = true
		case "--allow-expansion":
			opts.AllowExpansion = true
		case "--allow-shrink":
			opts.AllowShrink = true
		case "--force":
			opts.Force = true
		case "--json":
			opts.Quiet = true
		default:
			a.failOut(jsonOut, "未知参数: "+arg)
			return 1
		}
	}
	if !opts.DoFW && !opts.DoPF && !opts.DoNPM {
		opts.DoFW, opts.DoPF, opts.DoNPM = true, true, true
	}

	report, rc := a.applyInternal(ctx, opts)
	if jsonOut {
		a.printJSON(report)
	}
	return rc
}

func (a *App) applyInternal(ctx context.Context, opts applyOptions) (ApplyReport, int) {
	ops := a.getOps()
	report := ApplyReport{
		FW:  ModuleApplyStatus{Requested: opts.DoFW},
		PF:  ModuleApplyStatus{Requested: opts.DoPF},
		NPM: ModuleApplyStatus{Requested: opts.DoNPM},
	}
	fail := func(msg string) (ApplyReport, int) {
		report.OK = false
		report.Error = msg
		if !opts.Quiet {
			fmt.Fprintf(a.stderr(), "[ERR] %s\n", msg)
		}
		return report, 1
	}

	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		return fail(err.Error())
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		return fail(fmt.Sprintf("加载配置失败: %v", err))
	}
	st, err := state.LoadApplied(a.Paths.StateFile)
	if err != nil {
		return fail(fmt.Sprintf("加载状态失败: %v", err))
	}

	// Determine required IP list files
	reqSet := map[string]bool{}
	needLists := false
	if opts.DoFW && cfg.Firewall.Enabled {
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
	if opts.DoNPM && cfg.NPM.Enabled {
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
		return fail(fmt.Sprintf("创建临时目录失败: %v", err))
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
		res, err := ops.syncIPLists(ctx, srcDir, reqFiles, geoip.SyncOptions{
			BaseURL:        cfg.General.BaseURL,
			Proxy:          cfg.General.Proxy,
			CacheDir:       a.Paths.CacheDir,
			ForceRefresh:   opts.Refresh,
			StrictRefresh:  opts.StrictRefresh,
			AllowUnsigned:  opts.AllowUnsigned,
			AllowExpansion: opts.AllowExpansion,
			AllowShrink:    opts.AllowShrink,
			AppliedDataTS:  st.AppliedDataTS,
			PubKeyHex:      geoip.BuiltinDataPubKeyHex,
		})
		if err != nil {
			return fail(fmt.Sprintf("IP 名单同步失败: %v", err))
		}
		pendingDataTS = res.ManifestTS
		if res.CacheFallback {
			report.CacheFallback = true
			report.FallbackReason = res.FallbackReason
			if !opts.Quiet {
				fmt.Fprintf(a.stderr(), "[WARN] 联网刷新失败，已回退本地缓存: %s\n", res.FallbackReason)
			}
		}
	}

	dataApplied := false

	// 1. Firewall
	if opts.DoFW {
		if !opts.Force && state.IsPaused(a.Paths.PauseFWFile) {
			report.FW.Skipped = true
			report.FW.SkipReason = "paused"
			if !opts.Quiet {
				fmt.Fprintln(a.stderr(), "[WARN] 防火墙处于暂停状态，已跳过（加 --force 可覆盖）")
			}
		} else if !opts.Force && state.IsFWUnconfirmed(a.Paths.UnconfirmedFW) {
			report.FW.Skipped = true
			report.FW.SkipReason = "unconfirmed"
			if !opts.Quiet {
				fmt.Fprintln(a.stderr(), "[WARN] 检测到未确认回滚标记，已跳过重载防火墙（请先运行 setip confirm 或加 --force）")
			}
		} else {
			nftText, cnt, err := fw.GenerateFWRuleset(cfg, srcDir)
			if err != nil {
				return fail(fmt.Sprintf("生成防火墙规则失败: %v", err))
			}
			if cnt > 0 {
				sshPorts := ops.detectSSHPorts()
				sshAffected := fw.FWRulesAffectSSH(cfg, sshPorts)
				sshHash := fw.ComputeSSHPolicyHash(cfg, sshPorts)
				armWatchdog := cfg.Firewall.SSHRollback && sshAffected && sshHash != st.SSHPolicyHash && !opts.Force

				if armWatchdog {
					prevSnap, hadPrev, err := ops.snapshotNFT(ctx, "inet", fw.FWTable, a.Paths.RulesNFT)
					if err != nil {
						return fail(fmt.Sprintf("SSH 回滚保护快照失败: %v", err))
					}
					if hadPrev {
						if err := state.AtomicWriteFile(a.Paths.PrevSnapFW, []byte(prevSnap), 0o600); err != nil {
							return fail(fmt.Sprintf("保存旧防火墙快照失败: %v", err))
						}
					} else {
						_ = os.Remove(a.Paths.PrevSnapFW)
					}
					marker, _ := json.Marshal(map[string]any{
						"ssh_policy_hash": sshHash,
						"armed_at":        ops.now().UTC().Format(time.RFC3339),
						"timeout_sec":     cfg.Firewall.SSHRollbackTimeout,
						"had_prev":        hadPrev,
					})
					if err := state.AtomicWriteFile(a.Paths.UnconfirmedFW, append(marker, '\n'), 0o600); err != nil {
						_ = os.Remove(a.Paths.PrevSnapFW)
						return fail(fmt.Sprintf("写入未确认回滚标记失败: %v", err))
					}
					if err := ops.spawnWatchdog(cfg.Firewall.SSHRollbackTimeout, hadPrev); err != nil {
						_ = os.Remove(a.Paths.UnconfirmedFW)
						_ = os.Remove(a.Paths.PrevSnapFW)
						return fail(fmt.Sprintf("启动 SSH 自动回滚保护失败: %v", err))
					}
				}

				if err := ops.applyNFT(ctx, "inet", fw.FWTable, nftText, a.Paths.RulesNFT); err != nil {
					if armWatchdog {
						_ = os.Remove(a.Paths.UnconfirmedFW)
						_ = os.Remove(a.Paths.PrevSnapFW)
					}
					return fail(err.Error())
				}
				_ = os.Remove(a.Paths.PauseFWFile)
				if armWatchdog {
					report.FW.Unconfirmed = true
					if !opts.Quiet {
						fmt.Fprintf(a.stderr(), "[WARN] 防火墙规则涉及 SSH 端口，已启动 %d 秒自动回滚保护；请运行 setip confirm 确认\n", cfg.Firewall.SSHRollbackTimeout)
					}
				} else {
					if opts.Force {
						_ = os.Remove(a.Paths.UnconfirmedFW)
						_ = os.Remove(a.Paths.PrevSnapFW)
					}
					st.SSHPolicyHash = sshHash
				}
				dataApplied = true
				report.FW.Applied = true
				report.FW.Count = cnt
				if !opts.Quiet {
					fmt.Fprintf(a.stdout(), "[OK] 防火墙规则已生效（%d 条）\n", cnt)
				}
			} else {
				if err := ops.clearNFT(ctx, "inet", fw.FWTable, a.Paths.RulesNFT); err != nil {
					return fail(err.Error())
				}
				_ = os.Remove(a.Paths.PauseFWFile)
				_ = os.Remove(a.Paths.UnconfirmedFW)
				_ = os.Remove(a.Paths.PrevSnapFW)
				st.SSHPolicyHash = ""
				report.FW.Applied = true
				report.FW.Count = 0
				if !opts.Quiet {
					fmt.Fprintln(a.stdout(), "[OK] 防火墙已清空")
				}
			}
			st.FWHash = state.ComputeModuleHash(cfg, "fw")
		}
	}

	// 2. Port Forwarding
	if opts.DoPF {
		if !opts.Force && state.IsPaused(a.Paths.PausePFFile) {
			report.PF.Skipped = true
			report.PF.SkipReason = "paused"
			if !opts.Quiet {
				fmt.Fprintln(a.stderr(), "[WARN] 端口转发处于暂停状态，已跳过（加 --force 可覆盖）")
			}
		} else {
			resolved, _, staleUDP, err := ops.resolvePFTargets(ctx, cfg, a.Paths.PFDNSState)
			if err != nil {
				return fail(fmt.Sprintf("端口转发域名解析失败: %v", err))
			}
			pfText, cnt, err := fw.GeneratePFRuleset(cfg, resolved)
			if err != nil {
				return fail(fmt.Sprintf("生成端口转发规则失败: %v", err))
			}
			if cnt > 0 {
				prevPFSnap, pfExisted, err := ops.snapshotNFT(ctx, "ip", fw.PFTable, a.Paths.PFNFT)
				if err != nil {
					return fail(fmt.Sprintf("端口转发回滚快照失败: %v", err))
				}
				prevPFBytes, prevPFReadErr := os.ReadFile(a.Paths.PFNFT)
				prevPFFileExisted := prevPFReadErr == nil

				compatSnap := ops.captureCompat(ctx, a.Paths.SysctlDir)
				if err := ops.applyNFT(ctx, "ip", fw.PFTable, pfText, a.Paths.PFNFT); err != nil {
					return fail(err.Error())
				}
				if err := ops.enableCompat(ctx, a.Paths.SysctlDir); err != nil {
					rbCompatErr := ops.rollbackCompat(ctx, a.Paths.SysctlDir, compatSnap)
					rbNFTErr := ops.rollbackNFT(ctx, "ip", fw.PFTable, prevPFSnap, pfExisted, a.Paths.PFNFT, prevPFBytes, prevPFFileExisted)
					if rbCompatErr != nil || rbNFTErr != nil {
						return fail(fmt.Sprintf("启用内核转发兼容失败 (%v)，且回滚未完全成功 (compat=%v, nft=%v)", err, rbCompatErr, rbNFTErr))
					}
					return fail(fmt.Sprintf("启用内核转发兼容失败（已完整回滚转发规则与兼容配置）: %v", err))
				}
				ops.cleanupStaleUDP(ctx, staleUDP)
				_ = os.Remove(a.Paths.PausePFFile)
				report.PF.Applied = true
				report.PF.Count = cnt
				if !opts.Quiet {
					fmt.Fprintf(a.stdout(), "[OK] 端口转发已生效（%d 条）\n", cnt)
				}
			} else {
				if err := ops.clearNFT(ctx, "ip", fw.PFTable, a.Paths.PFNFT, a.Paths.PFDNSState); err != nil {
					return fail(err.Error())
				}
				if err := ops.disableCompat(ctx, a.Paths.SysctlDir); err != nil && !opts.Quiet {
					fmt.Fprintf(a.stderr(), "[WARN] 清理内核转发兼容规则失败: %v\n", err)
				}
				_ = os.Remove(a.Paths.PausePFFile)
				report.PF.Applied = true
				report.PF.Count = 0
				if !opts.Quiet {
					fmt.Fprintln(a.stdout(), "[OK] 端口转发已清空")
				}
			}
			st.PFHash = state.ComputeModuleHash(cfg, "pf")
		}
	}

	// 3. NPM
	if opts.DoNPM {
		if !cfg.NPM.Enabled {
			report.NPM.Skipped = true
			report.NPM.SkipReason = "disabled"
		} else {
			genDir := filepath.Join(workDir, "npm")
			cnt, err := npm.GenerateConfs(cfg, srcDir, genDir)
			if err != nil {
				return fail(fmt.Sprintf("生成 NPM 规则失败: %v", err))
			}
			reloaded, cleanRes, err := ops.deployNPM(ctx, cfg, genDir)
			if err != nil {
				return fail(fmt.Sprintf("部署 NPM 规则失败: %v", err))
			}
			if cnt > 0 {
				dataApplied = true
			}
			st.NPMHash = state.ComputeModuleHash(cfg, "npm")
			report.NPM.Applied = true
			report.NPM.Count = cnt
			report.NPM.Reloaded = reloaded
			report.NPM.RemovedConfs = len(cleanRes.RemovedConfs)
			if !opts.Quiet {
				if reloaded {
					if len(cleanRes.RemovedConfs) > 0 {
						fmt.Fprintf(a.stdout(), "[OK] NPM 规则已重载生效（%d 个文件，已清理 %d 个过期自定义组）\n", cnt, len(cleanRes.RemovedConfs))
					} else {
						fmt.Fprintf(a.stdout(), "[OK] NPM 规则已重载生效（%d 个文件）\n", cnt)
					}
				} else {
					fmt.Fprintf(a.stdout(), "[OK] NPM 规则无变更（%d 个文件）\n", cnt)
				}
			}
		}
	}

	// Commit AppliedDataTS ONLY when FW or NPM actually applied IP lists
	if dataApplied && pendingDataTS != "" {
		st.AppliedDataTS = pendingDataTS
	}
	if err := state.SaveApplied(a.Paths.StateFile, st); err != nil {
		return fail(fmt.Sprintf("保存应用状态失败: %v", err))
	}

	needBoot := (cfg.Firewall.Enabled && len(cfg.FWRules) > 0) || (cfg.Forward.Enabled && len(cfg.PFRules) > 0)
	if err := ops.syncBoot(ctx, a.Paths, needBoot); err != nil && !opts.Quiet {
		fmt.Fprintf(a.stderr(), "[WARN] 同步开机服务失败: %v\n", err)
	}
	if err := ops.syncScheduler(ctx, cfg, a.Paths); err != nil {
		return fail(fmt.Sprintf("同步定时任务失败: %v", err))
	}

	if report.CacheFallback {
		report.OK = false
		report.Error = "联网刷新失败，已回退本地缓存: " + report.FallbackReason
		return report, 1
	}

	report.OK = true
	return report, 0
}

func (a *App) cmdConfirm(args []string) int {
	jsonOut := hasFlag(args, "--json")
	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	hadUnconfirmed := state.IsFWUnconfirmed(a.Paths.UnconfirmedFW)
	if err := os.Remove(a.Paths.UnconfirmedFW); err != nil && !os.IsNotExist(err) {
		a.failOut(jsonOut, fmt.Sprintf("清理未确认标记失败: %v", err))
		return 1
	}
	_ = os.Remove(a.Paths.PrevSnapFW)

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	st, err := state.LoadApplied(a.Paths.StateFile)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	ops := a.getOps()
	st.SSHPolicyHash = fw.ComputeSSHPolicyHash(cfg, ops.detectSSHPorts())
	if err := state.SaveApplied(a.Paths.StateFile, st); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	if jsonOut {
		a.printJSON(map[string]any{"ok": true, "confirmed": hadUnconfirmed})
	} else if hadUnconfirmed {
		fmt.Fprintln(a.stdout(), "[OK] 已确认防火墙变更，自动回滚已取消")
	} else {
		fmt.Fprintln(a.stdout(), "[OK] 当前无待确认的防火墙变更")
	}
	return 0
}

func (a *App) cmdSSHWatchdogInternal(ctx context.Context, args []string) int {
	timeoutSec := config.DefaultSSHTimeout
	if tStr, ok := flagValExplicit(args, "--timeout"); ok {
		if v, err := strconv.Atoi(tStr); err == nil && v > 0 {
			timeoutSec = v
		}
	}
	hadPrev := flagVal(args, "--had-prev", "0") == "1"
	if err := fw.RunSSHWatchdog(ctx, a.Paths.UnconfirmedFW, a.Paths.PrevSnapFW, a.Paths.RulesNFT, hadPrev, timeoutSec); err != nil {
		fmt.Fprintf(a.stderr(), "[ERR] %v\n", err)
		return 1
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
			_ = os.Remove(a.Paths.PauseFWFile)
			opts.DoFW = true
		}
	}
	if target == "pf" || target == "all" {
		if ps, exists := state.ReadPause(a.Paths.PausePFFile); exists && ps.Until == until {
			_ = os.Remove(a.Paths.PausePFFile)
			opts.DoPF = true
		}
	}
	if !opts.DoFW && !opts.DoPF {
		return 0
	}
	_, rc := a.applyInternal(ctx, opts)
	return rc
}

func (a *App) cmdPFRefresh(ctx context.Context) int {
	return a.cmdApply(ctx, []string{"--pf"}, false)
}

func (a *App) cmdStatus(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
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

	if jsonOut {
		a.printJSON(map[string]any{
			"ok":              true,
			"version":         Version,
			"applied_data_ts": st.AppliedDataTS,
			"modules": map[string]any{
				"fw":  map[string]any{"enabled": cfg.Firewall.Enabled, "table_loaded": fwLoaded, "dirty": fwDirty, "paused": state.IsPaused(a.Paths.PauseFWFile), "unconfirmed": fwUnconfirmed},
				"pf":  map[string]any{"enabled": cfg.Forward.Enabled, "table_loaded": pfLoaded, "dirty": pfDirty, "paused": state.IsPaused(a.Paths.PausePFFile)},
				"npm": map[string]any{"enabled": cfg.NPM.Enabled, "dirty": npmDirty, "runtime": cfg.NPM.Runtime},
			},
			"fw_rules":   cfg.FWRules,
			"pf_rules":   cfg.PFRules,
			"npm_groups": cfg.NPMGroups,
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
	if st.AppliedDataTS != "" {
		fmt.Fprintf(a.stdout(), "  IP 数据基线: %s\n", st.AppliedDataTS)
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
			a.printJSON(map[string]any{"ok": false, "checks": checks})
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
	type probe struct {
		ListenPort string `json:"lport"`
		TargetHost string `json:"thost"`
		Status     string `json:"status"`
		LatencyMs  int64  `json:"latency_ms"`
	}
	var probes []probe
	ops := a.getOps()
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

func (a *App) cmdFW(ctx context.Context, args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(a.stderr(), "[ERR] 用法: setip fw <list|add|del> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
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

	switch sub {
	case "list":
		if jsonOut {
			a.printJSON(map[string]any{"ok": true, "rules": cfg.FWRules})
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
		regs, err := region.ParseList(pos[0])
		if err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		ports := strings.Fields(strings.ReplaceAll(pos[1], ",", " "))
		for _, p := range ports {
			if _, _, err := config.ValidatePortOrRange(p); err != nil {
				a.failOut(jsonOut, err.Error())
				return 1
			}
		}
		cfg.FWRules = append(cfg.FWRules, config.FWRule{Regions: regs, Ports: ports, Enabled: true})
		cfg.Firewall.Enabled = true
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoFW: true, Quiet: jsonOut})
			if rc != 0 {
				a.failOut(jsonOut, "配置已保存但应用失败: "+rep.Error)
				return 1
			}
			applied = rep.FW.Applied
			skipReason = rep.FW.SkipReason
		}
		if jsonOut {
			out := map[string]any{"ok": true, "action": "add", "changed": true, "applied": applied}
			if skipReason != "" {
				out["skipped"] = true
				out["skip_reason"] = skipReason
			}
			a.printJSON(out)
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已添加端口限制: %s -> %s\n", region.FormatDisplay(regs), strings.Join(ports, ","))
		}
		return 0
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
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoFW: true, Quiet: jsonOut})
			if rc != 0 {
				a.failOut(jsonOut, "配置已保存但应用失败: "+rep.Error)
				return 1
			}
			applied = rep.FW.Applied
			skipReason = rep.FW.SkipReason
		}
		if jsonOut {
			out := map[string]any{"ok": true, "action": "del", "changed": true, "applied": applied}
			if skipReason != "" {
				out["skipped"] = true
				out["skip_reason"] = skipReason
			}
			a.printJSON(out)
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已删除第 %d 条端口限制\n", idx)
		}
		return 0
	default:
		a.failOut(jsonOut, "未知 fw 子命令: "+sub)
		return 1
	}
}

func (a *App) cmdPF(ctx context.Context, args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(a.stderr(), "[ERR] 用法: setip pf <list|add|del> ...")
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
			a.printJSON(map[string]any{"ok": true, "rules": cfg.PFRules})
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
				a.failOut(jsonOut, err.Error())
				return 1
			}
			// Check existing FW rule on same port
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
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoPF: true, DoFW: fwChanged, Quiet: jsonOut})
			if rc != 0 {
				a.failOut(jsonOut, "配置已保存但应用失败: "+rep.Error)
				return 1
			}
			applied = rep.PF.Applied && (!fwChanged || rep.FW.Applied)
			if rep.PF.SkipReason != "" {
				skipReason = rep.PF.SkipReason
			} else if fwChanged && rep.FW.SkipReason != "" {
				skipReason = rep.FW.SkipReason
			}
		}
		if jsonOut {
			out := map[string]any{"ok": true, "action": "add", "changed": changed, "applied": applied, "lport": lp, "thost": th, "tport": tp, "proto": proto, "label": effLabel}
			if skipReason != "" {
				out["skipped"] = true
				out["skip_reason"] = skipReason
			}
			a.printJSON(out)
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 端口转发: %s/%s -> %s:%s [%s]\n", lp, proto, th, tp, effLabel)
		}
		return 0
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
				a.failOut(jsonOut, "配置已保存但应用失败: "+rep.Error)
				return 1
			}
			applied = rep.PF.Applied
			skipReason = rep.PF.SkipReason
		}
		if jsonOut {
			out := map[string]any{"ok": true, "action": "del", "changed": true, "applied": applied}
			if skipReason != "" {
				out["skipped"] = true
				out["skip_reason"] = skipReason
			}
			a.printJSON(out)
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已删除第 %d 条转发规则\n", idx)
		}
		return 0
	default:
		a.failOut(jsonOut, "未知 pf 子命令: "+sub)
		return 1
	}
}

func (a *App) cmdNPM(ctx context.Context, args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(a.stderr(), "[ERR] 用法: setip npm <list|add|del> ...")
		return 1
	}
	sub := args[0]
	rest := args[1:]
	jsonOut := hasFlag(rest, "--json")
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

	switch sub {
	case "list":
		if jsonOut {
			a.printJSON(map[string]any{"ok": true, "groups": cfg.NPMGroups})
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
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoNPM: true, Quiet: jsonOut})
			if rc != 0 {
				a.failOut(jsonOut, "配置已保存但应用失败: "+rep.Error)
				return 1
			}
			applied = rep.NPM.Applied
			skipReason = rep.NPM.SkipReason
		}
		if jsonOut {
			out := map[string]any{"ok": true, "action": "add", "changed": true, "applied": applied, "group": name}
			if skipReason != "" {
				out["skipped"] = true
				out["skip_reason"] = skipReason
			}
			a.printJSON(out)
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已保存 NPM 组: %s.conf -> %s\n", name, region.FormatDisplay(regs))
		}
		return 0
	case "del":
		if len(pos) < 1 {
			a.failOut(jsonOut, "用法: setip npm del <组名> [--apply] [--json]")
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
			a.failOut(jsonOut, "未找到组: "+target)
			return 1
		}
		cfg.NPMGroups = append(cfg.NPMGroups[:idx], cfg.NPMGroups[idx+1:]...)
		if err := cfg.Save(a.Paths.ConfigFile); err != nil {
			a.failOut(jsonOut, err.Error())
			return 1
		}
		lock.Release()
		applied := false
		skipReason := ""
		if doApply {
			rep, rc := a.applyInternal(ctx, applyOptions{DoNPM: true, Quiet: jsonOut})
			if rc != 0 {
				a.failOut(jsonOut, "配置已保存但应用失败: "+rep.Error)
				return 1
			}
			applied = rep.NPM.Applied
			skipReason = rep.NPM.SkipReason
		}
		if jsonOut {
			out := map[string]any{"ok": true, "action": "del", "changed": true, "applied": applied}
			if skipReason != "" {
				out["skipped"] = true
				out["skip_reason"] = skipReason
			}
			a.printJSON(out)
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已删除 NPM 组: %s\n", target)
		}
		return 0
	default:
		a.failOut(jsonOut, "未知 npm 子命令: "+sub)
		return 1
	}
}

func (a *App) cmdPause(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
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

	if target == "fw" || target == "all" {
		if err := ops.clearNFT(ctx, "inet", fw.FWTable); err != nil {
			a.failOut(jsonOut, fmt.Sprintf("暂停防火墙失败: %v", err))
			return 1
		}
		if err := state.WritePauseUntil(a.Paths.PauseFWFile, until); err != nil {
			a.failOut(jsonOut, fmt.Sprintf("写入防火墙暂停标记失败: %v", err))
			return 1
		}
	}
	if target == "pf" || target == "all" {
		if err := ops.clearNFT(ctx, "ip", fw.PFTable); err != nil {
			a.failOut(jsonOut, fmt.Sprintf("暂停端口转发失败: %v", err))
			return 1
		}
		if err := state.WritePauseUntil(a.Paths.PausePFFile, until); err != nil {
			a.failOut(jsonOut, fmt.Sprintf("写入端口转发暂停标记失败: %v", err))
			return 1
		}
	}
	if mins > 0 {
		if err := ops.spawnPauseResume(target, until); err != nil {
			a.failOut(jsonOut, fmt.Sprintf("已暂停但启动到期自动恢复守护失败: %v", err))
			return 1
		}
	}
	if jsonOut {
		a.printJSON(map[string]any{"ok": true, "target": target, "minutes": mins, "until": until})
	} else if mins > 0 {
		fmt.Fprintf(a.stdout(), "[OK] 已暂停: %s（%d 分钟后自动恢复）\n", target, mins)
	} else {
		fmt.Fprintf(a.stdout(), "[OK] 已暂停: %s\n", target)
	}
	return 0
}

func (a *App) cmdResume(ctx context.Context, args []string) int {
	jsonOut := hasFlag(args, "--json")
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
		if err := os.Remove(a.Paths.PauseFWFile); err != nil && !os.IsNotExist(err) {
			a.failOut(jsonOut, fmt.Sprintf("移除防火墙暂停标记失败: %v", err))
			return 1
		}
		opts.DoFW = true
	}
	if target == "pf" || target == "all" {
		if err := os.Remove(a.Paths.PausePFFile); err != nil && !os.IsNotExist(err) {
			a.failOut(jsonOut, fmt.Sprintf("移除端口转发暂停标记失败: %v", err))
			return 1
		}
		opts.DoPF = true
	}
	rep, rc := a.applyInternal(ctx, opts)
	if jsonOut {
		a.printJSON(rep)
	}
	return rc
}

func (a *App) cmdUninstall(ctx context.Context, args []string) int {
	if !hasFlag(args, "--yes") {
		fmt.Fprintln(a.stderr(), "[ERR] 非交互卸载必须显式传入 --yes")
		return 1
	}
	if reason := state.DestructiveTargetReason(a.Paths.BaseDir); reason != "" {
		fmt.Fprintf(a.stderr(), "[ERR] 拒绝删除受保护目录 %s (%s)\n", a.Paths.BaseDir, reason)
		return 1
	}
	ops := a.getOps()
	_ = ops.clearNFT(ctx, "inet", fw.FWTable, a.Paths.RulesNFT)
	_ = ops.clearNFT(ctx, "ip", fw.PFTable, a.Paths.PFNFT, a.Paths.PFDNSState)
	_ = ops.disableCompat(ctx, a.Paths.SysctlDir)
	_ = ops.syncBoot(ctx, a.Paths, false)
	_ = os.RemoveAll(a.Paths.BaseDir)
	if state.DestructiveTargetReason(a.Paths.BinPath) == "" {
		_ = os.Remove(a.Paths.BinPath)
	}
	fmt.Fprintln(a.stdout(), "[OK] setip 已完全卸载")
	return 0
}

func (a *App) failOut(jsonOut bool, msg string) {
	if jsonOut {
		a.printJSON(map[string]any{"ok": false, "changed": false, "error": msg})
	} else {
		fmt.Fprintf(a.stderr(), "[ERR] %s\n", msg)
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
	valueFlags := map[string]bool{
		"--proto": true, "--label": true, "--geoip": true, "--minutes": true, "--from": true,
		"--timeout": true, "--had-prev": true, "--target": true, "--until": true,
	}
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
