package cli

import (
	"context"
	"crypto/rand"
	"encoding/hex"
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

const Version = "3.2.10"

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
	syncBoot                func(ctx context.Context, paths state.Paths, needBoot bool) error
	bootMatchesReality      func(paths state.Paths, needBoot bool) bool
	syncScheduler           func(ctx context.Context, cfg *config.Config, paths state.Paths) error
	schedulerMatchesReality func(ctx context.Context, cfg *config.Config, paths state.Paths) bool
	detectSSHPorts   func() []int
	spawnWatchdog    func(timeoutSec int, hadPrev bool, token string) error
	spawnPauseResume func(target string, until int64) error
	now              func() time.Time
}

func defaultAppOps(paths state.Paths) appOps {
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
		syncBoot:                sys.SyncBootService,
		bootMatchesReality:      sys.BootServiceMatchesReality,
		syncScheduler:           sys.SyncScheduler,
		schedulerMatchesReality: sys.SchedulerMatchesReality,
		detectSSHPorts:   fw.DetectSSHPorts,
		spawnWatchdog: func(timeoutSec int, hadPrev bool, token string) error {
			hp := "0"
			if hadPrev {
				hp = "1"
			}
			return spawnDetachedSelf([]string{
				"_ssh-watchdog",
				"--timeout", strconv.Itoa(timeoutSec),
				"--had-prev", hp,
				"--token", token,
			}, paths.WatchdogLog)
		},
		spawnPauseResume: func(target string, until int64) error {
			return spawnDetachedSelf([]string{
				"_pause-resume",
				"--target", target,
				"--until", strconv.FormatInt(until, 10),
			}, paths.WatchdogLog)
		},
		now: time.Now,
	}
}

func spawnDetachedSelf(args []string, logPath string) error {
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("定位当前可执行文件失败: %w", err)
	}
	cmd := exec.Command(exe, args...)
	cmd.Stdin = nil
	var logFile *os.File
	if strings.TrimSpace(logPath) != "" {
		_ = os.MkdirAll(filepath.Dir(logPath), 0o755)
		if f, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600); err == nil {
			logFile = f
			cmd.Stdout = f
			cmd.Stderr = f
		}
	}
	configureDetached(cmd)
	err = cmd.Start()
	if logFile != nil {
		_ = logFile.Close()
	}
	if err != nil {
		return fmt.Errorf("启动后台守护进程失败: %w", err)
	}
	_ = cmd.Process.Release()
	return nil
}

// App coordinates CLI operations with explicit Paths and strong typing.
type App struct {
	Paths  state.Paths
	Stdin  io.Reader
	Stdout io.Writer
	Stderr io.Writer
	ops    appOps
}

// NewApp creates an App with default paths.
func NewApp() *App {
	paths := state.DefaultPaths()
	return &App{
		Paths:  paths,
		Stdin:  os.Stdin,
		Stdout: os.Stdout,
		Stderr: os.Stderr,
		ops:    defaultAppOps(paths),
	}
}

func (a *App) stdin() io.Reader {
	if a.Stdin != nil {
		return a.Stdin
	}
	return os.Stdin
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
	d := defaultAppOps(a.Paths)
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
	if o.bootMatchesReality == nil {
		o.bootMatchesReality = d.bootMatchesReality
	}
	if o.syncScheduler == nil {
		o.syncScheduler = d.syncScheduler
	}
	if o.schedulerMatchesReality == nil {
		o.schedulerMatchesReality = d.schedulerMatchesReality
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
	if _, err := os.Lstat(a.Paths.ConfigFile); err == nil {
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
	case "upgrade":
		return a.cmdUpgrade(ctx, args[1:])
	case "confirm":
		return a.cmdConfirm(args[1:])
	case "pf-refresh":
		return a.cmdApply(ctx, append([]string{"--pf"}, args[1:]...), false)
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
		a.failOut(hasFlag(args[1:], "--json"), fmt.Sprintf("未知命令: %s（使用 setip --help 查看用法）", args[0]))
		return 1
	}
}

func (a *App) printHelp() {
	fmt.Fprintf(a.stdout(), `setip v%s

用法:
  setip                                       进入交互菜单
  setip apply [--fw|--pf|--npm] [--refresh] [--strict-refresh] [--force] [--json]
  setip update [--strict-refresh] [--json]    联网更新 IP 库并同步规则
  setip upgrade [--check] [--force] [--json]  检查并更新 setip 程序
  setip confirm [--json]                      确认涉及 SSH 端口的防火墙变更
  setip pf-refresh [--json]                   刷新端口转发域名解析
  setip status [--json]                       查看当前状态
  setip doctor [--json]                       系统与转发体检
  setip test <IP> [端口] [--json]             离线模拟测试 IP 放行结果
  setip fw <list|add|edit|del|toggle> ...     管理端口地区限制（edit/del/toggle 按序号）
  setip pf <list|add|edit|del|toggle> ...     管理端口转发（edit/del/toggle 按序号）
  setip npm <list|add|edit|del|toggle> ...    管理 NPM 地区组（edit/del/toggle 按组名或序号）
  setip pause [fw|pf|all] [--minutes N] [--json]
  setip resume [fw|pf|all] [--json]
  setip migrate [--from path] [--json]        迁移旧版 geoip.conf 至 config.toml
  setip uninstall --yes [--json]              完全卸载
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
	Error        string `json:"error,omitempty"`
}

// ApplyReport is the structured result returned by applyInternal.
type ApplyReport struct {
	OK             bool              `json:"ok"`
	FW             ModuleApplyStatus `json:"fw"`
	PF             ModuleApplyStatus `json:"pf"`
	NPM            ModuleApplyStatus `json:"npm"`
	Degraded       bool              `json:"degraded,omitempty"`
	DegradedReason string            `json:"degraded_reason,omitempty"`
	Error          string            `json:"error,omitempty"`
}

type applyOptions struct {
	DoFW           bool
	DoPF           bool
	DoNPM          bool
	Refresh        bool
	StrictRefresh  bool
	AllowExpansion bool
	AllowShrink    bool
	Force          bool
	IgnorePauseFW  bool
	IgnorePausePF  bool
	Quiet          bool
}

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

func randomHexNonce(nBytes int) string {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err == nil {
		return hex.EncodeToString(b)
	}
	return strconv.FormatInt(time.Now().UnixNano(), 16)
}

func (a *App) applyInternal(ctx context.Context, opts applyOptions) (ApplyReport, int) {
	ops := a.getOps()
	report := ApplyReport{
		FW:  ModuleApplyStatus{Requested: opts.DoFW},
		PF:  ModuleApplyStatus{Requested: opts.DoPF},
		NPM: ModuleApplyStatus{Requested: opts.DoNPM},
	}
	failEarly := func(msg string) (ApplyReport, int) {
		report.OK = false
		report.Error = msg
		if !opts.Quiet {
			fmt.Fprintf(a.stderr(), "[ERR] %s\n", msg)
		}
		return report, 1
	}

	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		return failEarly(err.Error())
	}
	defer lock.Release()

	cfg, err := a.loadOrInitConfig()
	if err != nil {
		return failEarly(fmt.Sprintf("加载配置失败: %v", err))
	}
	st, err := state.LoadApplied(a.Paths.StateFile)
	if err != nil {
		return failEarly(fmt.Sprintf("加载状态失败: %v", err))
	}

	// Determine skip states BEFORE checking or syncing IP lists
	runFW := false
	if opts.DoFW {
		if !opts.Force && !opts.IgnorePauseFW && state.IsPaused(a.Paths.PauseFWFile) {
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
			runFW = true
		}
	}

	runPF := false
	if opts.DoPF {
		if !opts.Force && !opts.IgnorePausePF && state.IsPaused(a.Paths.PausePFFile) {
			report.PF.Skipped = true
			report.PF.SkipReason = "paused"
			if !opts.Quiet {
				fmt.Fprintln(a.stderr(), "[WARN] 端口转发处于暂停状态，已跳过（加 --force 可覆盖）")
			}
		} else {
			runPF = true
		}
	}

	runNPM := false
	if opts.DoNPM {
		if !cfg.NPM.Enabled {
			report.NPM.Skipped = true
			report.NPM.SkipReason = "disabled"
		} else {
			runNPM = true
		}
	}

	// Determine required IP list files ONLY for modules that will actually execute
	reqSet := map[string]bool{}
	needLists := false
	if runFW && cfg.Firewall.Enabled {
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
	if runNPM {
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
		return failEarly(fmt.Sprintf("创建临时目录失败: %v", err))
	}
	defer os.RemoveAll(workDir)
	srcDir := filepath.Join(workDir, "src")
	pendingDataHash := ""

	if needLists {
		reqSet["china.txt"] = true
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
			AllowExpansion: opts.AllowExpansion,
			AllowShrink:    opts.AllowShrink,
		})
		if err != nil {
			return failEarly(fmt.Sprintf("IP 名单同步失败: %v", err))
		}
		pendingDataHash = res.DataHash
		if res.Degraded {
			report.Degraded = true
			report.DegradedReason = res.DegradedReason
			if !opts.Quiet {
				fmt.Fprintf(a.stderr(), "[WARN] 联网更新失败，已降级使用本地缓存: %s\n", res.DegradedReason)
			}
		}
	}

	dataApplied := false
	var moduleErrs []string
	recordModErr := func(mod *ModuleApplyStatus, msg string) {
		mod.Error = msg
		moduleErrs = append(moduleErrs, msg)
		if !opts.Quiet {
			fmt.Fprintf(a.stderr(), "[ERR] %s\n", msg)
		}
	}

	// 1. Firewall
	if runFW {
		nftText, cnt, err := fw.GenerateFWRuleset(cfg, srcDir)
		if err != nil {
			recordModErr(&report.FW, fmt.Sprintf("生成防火墙规则失败: %v", err))
		} else if cnt > 0 {
			sshPorts := ops.detectSSHPorts()
			sshAffected := fw.FWRulesAffectSSH(cfg, sshPorts)
			sshDataHash, dhErr := fw.ComputeSSHDataHash(cfg, sshPorts, srcDir)
			fwErr := false
			if dhErr != nil {
				recordModErr(&report.FW, fmt.Sprintf("计算 SSH 关联名单哈希失败: %v", dhErr))
				fwErr = true
			} else if sshDataHash == "" {
				sshDataHash = pendingDataHash
			}
			sshHash := ""
			armWatchdog := false
			if !fwErr {
				sshHash = fw.ComputeSSHPolicyHash(cfg, sshPorts, sshDataHash)
				armWatchdog = cfg.Firewall.SSHRollback && sshAffected && sshHash != st.SSHPolicyHash && !opts.Force
			}

			var prevSnap string
			var hadPrev bool
			var prevPersist []byte
			var prevPersistExisted bool
			var markerToken string

			if !fwErr && armWatchdog {
				var sErr error
				prevSnap, hadPrev, sErr = ops.snapshotNFT(ctx, "inet", fw.FWTable, a.Paths.RulesNFT)
				if sErr != nil {
					recordModErr(&report.FW, fmt.Sprintf("SSH 回滚保护快照失败: %v", sErr))
					fwErr = true
				} else {
					if rawP, rErr := os.ReadFile(a.Paths.RulesNFT); rErr == nil {
						prevPersist = rawP
						prevPersistExisted = true
					}
					if hadPrev {
						if wErr := state.AtomicWriteFile(a.Paths.PrevSnapFW, []byte(prevSnap), 0o600); wErr != nil {
							recordModErr(&report.FW, fmt.Sprintf("保存旧防火墙快照失败: %v", wErr))
							fwErr = true
						}
					} else {
						_ = os.Remove(a.Paths.PrevSnapFW)
					}
				}
				if !fwErr {
					markerBytes, _ := json.Marshal(map[string]any{
						"ssh_policy_hash": sshHash,
						"data_hash":       sshDataHash,
						"armed_at":        ops.now().UTC().Format(time.RFC3339Nano),
						"timeout_sec":     cfg.Firewall.SSHRollbackTimeout,
						"had_prev":        hadPrev,
						"nonce":           randomHexNonce(8),
					})
					markerBytes = append(markerBytes, '\n')
					markerToken = fw.MarkerContentHash(markerBytes)
					if wErr := state.AtomicWriteFile(a.Paths.UnconfirmedFW, markerBytes, 0o600); wErr != nil {
						_ = os.Remove(a.Paths.PrevSnapFW)
						recordModErr(&report.FW, fmt.Sprintf("写入未确认回滚标记失败: %v", wErr))
						fwErr = true
					}
				}
			}

			if !fwErr {
				if aErr := ops.applyNFT(ctx, "inet", fw.FWTable, nftText, a.Paths.RulesNFT); aErr != nil {
					if armWatchdog {
						_ = os.Remove(a.Paths.UnconfirmedFW)
						_ = os.Remove(a.Paths.PrevSnapFW)
					}
					recordModErr(&report.FW, aErr.Error())
					fwErr = true
				}
			}

			if !fwErr && armWatchdog {
				// Spawn watchdog strictly AFTER applyNFT succeeds
				if wErr := ops.spawnWatchdog(cfg.Firewall.SSHRollbackTimeout, hadPrev, markerToken); wErr != nil {
					rbErr := ops.rollbackNFT(ctx, "inet", fw.FWTable, prevSnap, hadPrev, a.Paths.RulesNFT, prevPersist, prevPersistExisted)
					if rbErr != nil {
						errText := fmt.Sprintf("启动 SSH 自动回滚保护失败 (%v)，且回滚防火墙失败: %v", wErr, rbErr)
						_ = state.AtomicWriteFile(a.Paths.RollbackErrFW, []byte(errText+"\n"), 0o600)
						recordModErr(&report.FW, errText)
					} else {
						_ = os.Remove(a.Paths.UnconfirmedFW)
						_ = os.Remove(a.Paths.PrevSnapFW)
						recordModErr(&report.FW, fmt.Sprintf("启动 SSH 自动回滚保护失败（已回滚防火墙）: %v", wErr))
					}
					fwErr = true
				}
			}

			if !fwErr {
				_ = os.Remove(a.Paths.PauseFWFile)
				_ = os.Remove(a.Paths.RollbackErrFW)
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
				st.FWHash = state.ComputeModuleHash(cfg, "fw")
				if !opts.Quiet {
					fmt.Fprintf(a.stdout(), "[OK] 防火墙规则已生效（%d 条）\n", cnt)
				}
			}
		} else {
			if cErr := ops.clearNFT(ctx, "inet", fw.FWTable, a.Paths.RulesNFT); cErr != nil {
				recordModErr(&report.FW, cErr.Error())
			} else {
				_ = os.Remove(a.Paths.PauseFWFile)
				_ = os.Remove(a.Paths.UnconfirmedFW)
				_ = os.Remove(a.Paths.PrevSnapFW)
				_ = os.Remove(a.Paths.RollbackErrFW)
				st.SSHPolicyHash = ""
				report.FW.Applied = true
				report.FW.Count = 0
				st.FWHash = state.ComputeModuleHash(cfg, "fw")
				if !opts.Quiet {
					fmt.Fprintln(a.stdout(), "[OK] 防火墙已清空")
				}
			}
		}
	}

	// 2. Port Forwarding
	if runPF {
		resolved, _, staleUDP, err := ops.resolvePFTargets(ctx, cfg, a.Paths.PFDNSState)
		if err != nil {
			recordModErr(&report.PF, fmt.Sprintf("端口转发域名解析失败: %v", err))
		} else {
			pfText, cnt, err := fw.GeneratePFRuleset(cfg, resolved)
			if err != nil {
				recordModErr(&report.PF, fmt.Sprintf("生成端口转发规则失败: %v", err))
			} else if cnt > 0 {
				prevPFSnap, pfExisted, snapErr := ops.snapshotNFT(ctx, "ip", fw.PFTable, a.Paths.PFNFT)
				if snapErr != nil {
					recordModErr(&report.PF, fmt.Sprintf("端口转发回滚快照失败: %v", snapErr))
				} else {
					prevPFBytes, prevPFReadErr := os.ReadFile(a.Paths.PFNFT)
					prevPFFileExisted := prevPFReadErr == nil
					compatSnap := ops.captureCompat(ctx, a.Paths.SysctlDir)
					if aErr := ops.applyNFT(ctx, "ip", fw.PFTable, pfText, a.Paths.PFNFT); aErr != nil {
						recordModErr(&report.PF, aErr.Error())
					} else if cErr := ops.enableCompat(ctx, a.Paths.SysctlDir); cErr != nil {
						rbCompatErr := ops.rollbackCompat(ctx, a.Paths.SysctlDir, compatSnap)
						rbNFTErr := ops.rollbackNFT(ctx, "ip", fw.PFTable, prevPFSnap, pfExisted, a.Paths.PFNFT, prevPFBytes, prevPFFileExisted)
						if rbCompatErr != nil || rbNFTErr != nil {
							recordModErr(&report.PF, fmt.Sprintf("启用内核转发兼容失败 (%v)，且回滚未完全成功 (compat=%v, nft=%v)", cErr, rbCompatErr, rbNFTErr))
						} else {
							recordModErr(&report.PF, fmt.Sprintf("启用内核转发兼容失败（已完整回滚转发规则与兼容配置）: %v", cErr))
						}
					} else {
						ops.cleanupStaleUDP(ctx, staleUDP)
						_ = os.Remove(a.Paths.PausePFFile)
						report.PF.Applied = true
						report.PF.Count = cnt
						st.PFHash = state.ComputeModuleHash(cfg, "pf")
						if !opts.Quiet {
							fmt.Fprintf(a.stdout(), "[OK] 端口转发已生效（%d 条）\n", cnt)
						}
					}
				}
			} else {
				if cErr := ops.clearNFT(ctx, "ip", fw.PFTable, a.Paths.PFNFT, a.Paths.PFDNSState); cErr != nil {
					recordModErr(&report.PF, cErr.Error())
				} else {
					if dErr := ops.disableCompat(ctx, a.Paths.SysctlDir); dErr != nil && !opts.Quiet {
						fmt.Fprintf(a.stderr(), "[WARN] 清理内核转发兼容规则失败: %v\n", dErr)
					}
					_ = os.Remove(a.Paths.PausePFFile)
					report.PF.Applied = true
					report.PF.Count = 0
					st.PFHash = state.ComputeModuleHash(cfg, "pf")
					if !opts.Quiet {
						fmt.Fprintln(a.stdout(), "[OK] 端口转发已清空")
					}
				}
			}
		}
	}

	// 3. NPM
	if runNPM {
		genDir := filepath.Join(workDir, "npm")
		cnt, err := npm.GenerateConfs(cfg, srcDir, genDir)
		if err != nil {
			recordModErr(&report.NPM, fmt.Sprintf("生成 NPM 规则失败: %v", err))
		} else {
			reloaded, cleanRes, err := ops.deployNPM(ctx, cfg, genDir)
			if err != nil {
				recordModErr(&report.NPM, fmt.Sprintf("部署 NPM 规则失败: %v", err))
			} else {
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
	}

	// Commit AppliedDataHash ONLY when FW or NPM actually applied IP lists
	if dataApplied && pendingDataHash != "" {
		st.AppliedDataHash = pendingDataHash
	}
	if err := state.SaveApplied(a.Paths.StateFile, st); err != nil {
		return failEarly(fmt.Sprintf("保存应用状态失败: %v", err))
	}

	bootHash := state.ComputeBootHash(cfg, a.Paths.RulesNFT, a.Paths.PFNFT, a.Paths.BinPath)
	schedHash := state.ComputeSchedulerHash(cfg, a.Paths.BinPath)
	stateDirty := false
	needBoot := (cfg.Firewall.Enabled && len(cfg.FWRules) > 0) || (cfg.Forward.Enabled && len(cfg.PFRules) > 0)
	syncIfDrifted := func(drifted bool, hashPtr *string, expectedHash, errPrefix string, fn func() error) {
		if !drifted {
			return
		}
		if err := fn(); err != nil {
			msg := fmt.Sprintf("%s: %v", errPrefix, err)
			moduleErrs = append(moduleErrs, msg)
			if !opts.Quiet {
				fmt.Fprintf(a.stderr(), "[ERR] %s\n", msg)
			}
			return
		}
		*hashPtr = expectedHash
		stateDirty = true
	}
	syncIfDrifted(opts.Force || st.BootHash != bootHash || !ops.bootMatchesReality(a.Paths, needBoot),
		&st.BootHash, bootHash, "同步开机服务失败", func() error {
			return ops.syncBoot(ctx, a.Paths, needBoot)
		})
	syncIfDrifted(opts.Force || st.SchedulerHash != schedHash || !ops.schedulerMatchesReality(ctx, cfg, a.Paths),
		&st.SchedulerHash, schedHash, "同步定时任务失败", func() error {
			return ops.syncScheduler(ctx, cfg, a.Paths)
		})
	if stateDirty {
		if err := state.SaveApplied(a.Paths.StateFile, st); err != nil {
			return failEarly(fmt.Sprintf("保存应用状态失败: %v", err))
		}
	}

	if len(moduleErrs) > 0 {
		report.OK = false
		report.Error = strings.Join(moduleErrs, "; ")
		return report, 1
	}

	report.OK = true
	return report, 0
}

func (a *App) cmdConfirm(args []string) int {
	jsonOut := hasFlag(args, "--json")
	if err := rejectUnknownFlags(args, map[string]bool{"--json": true}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	defer lock.Release()

	// Step 1: Load and validate config BEFORE inspecting or deleting markers
	if _, err := a.loadOrInitConfig(); err != nil {
		a.failOut(jsonOut, fmt.Sprintf("配置无效，拒绝确认: %v", err))
		return 1
	}

	// Step 2: Check whether an unconfirmed marker exists; if not, report without touching state.json
	rawMarker, err := os.ReadFile(a.Paths.UnconfirmedFW)
	if err != nil {
		if os.IsNotExist(err) {
			if jsonOut {
				a.printJSON(map[string]any{"ok": true, "confirmed": false})
			} else {
				fmt.Fprintln(a.stdout(), "[OK] 当前无待确认的防火墙变更")
			}
			return 0
		}
		a.failOut(jsonOut, fmt.Sprintf("读取未确认标记失败: %v", err))
		return 1
	}
	if strings.TrimSpace(string(rawMarker)) == "" {
		_ = os.Remove(a.Paths.UnconfirmedFW)
		if jsonOut {
			a.printJSON(map[string]any{"ok": true, "confirmed": false})
		} else {
			fmt.Fprintln(a.stdout(), "[OK] 当前无待确认的防火墙变更")
		}
		return 0
	}

	// Step 3: Strictly parse JSON marker and validate 64-hex SHA-256 ssh_policy_hash BEFORE deleting marker
	var markerDoc struct {
		SSHPolicyHash string `json:"ssh_policy_hash"`
	}
	if err := json.Unmarshal(rawMarker, &markerDoc); err != nil {
		a.failOut(jsonOut, fmt.Sprintf("未确认标记格式损坏，拒绝确认: %v", err))
		return 1
	}
	policyHash := strings.TrimSpace(markerDoc.SSHPolicyHash)
	if !isValidSHA256Hex(policyHash) {
		a.failOut(jsonOut, fmt.Sprintf("未确认标记 ssh_policy_hash 格式无效 (%q)，拒绝确认", policyHash))
		return 1
	}

	st, err := state.LoadApplied(a.Paths.StateFile)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}
	st.SSHPolicyHash = policyHash
	if err := state.SaveApplied(a.Paths.StateFile, st); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1
	}

	// Step 4: Remove markers ONLY after state.json has safely recorded confirmation
	if err := os.Remove(a.Paths.UnconfirmedFW); err != nil && !os.IsNotExist(err) {
		a.failOut(jsonOut, fmt.Sprintf("清理未确认标记失败: %v", err))
		return 1
	}
	_ = os.Remove(a.Paths.PrevSnapFW)
	_ = os.Remove(a.Paths.RollbackErrFW)

	if jsonOut {
		a.printJSON(map[string]any{"ok": true, "confirmed": true})
	} else {
		fmt.Fprintln(a.stdout(), "[OK] 已确认防火墙变更，自动回滚已取消")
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
	token := flagVal(args, "--token", "")
	if err := fw.RunSSHWatchdog(ctx, a.Paths.UnconfirmedFW, a.Paths.PrevSnapFW, a.Paths.RulesNFT, a.Paths.WatchdogLog, a.Paths.RollbackErrFW, a.Paths.LockFile, a.Paths.StateFile, token, hadPrev, timeoutSec); err != nil {
		fmt.Fprintf(a.stderr(), "[ERR] %v\n", err)
		return 1
	}
	return 0
}

func isValidSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func equalStringSets(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	m := make(map[string]int, len(a))
	for _, v := range a {
		m[v]++
	}
	for _, v := range b {
		if m[v] == 0 {
			return false
		}
		m[v]--
	}
	return true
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

func (a *App) mutationOut(jsonOut bool, ok bool, action string, changed, applied bool, skipReason, errMsg string, extra map[string]any, textMsg string) int {
	if jsonOut {
		out := map[string]any{
			"ok":      ok,
			"action":  action,
			"changed": changed,
			"applied": applied,
		}
		if skipReason != "" {
			out["skipped"] = true
			out["skip_reason"] = skipReason
		}
		if errMsg != "" {
			out["error"] = errMsg
		}
		for k, v := range extra {
			out[k] = v
		}
		a.printJSON(out)
	} else if !ok {
		fmt.Fprintf(a.stderr(), "[ERR] %s\n", errMsg)
	} else {
		fmt.Fprintln(a.stdout(), textMsg)
	}
	if ok {
		return 0
	}
	return 1
}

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

func (a *App) failOut(jsonOut bool, msg string) {
	if jsonOut {
		a.printJSON(map[string]any{"ok": false, "changed": false, "error": msg})
	} else {
		fmt.Fprintf(a.stderr(), "[ERR] %s\n", msg)
	}
}

func rejectUnknownFlags(args []string, allowedBool, allowedVal map[string]bool) error {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") || a == "-" {
			continue
		}
		if eq := strings.IndexByte(a, '='); eq > 0 {
			flagName := a[:eq]
			if allowedVal[flagName] {
				continue
			}
			return fmt.Errorf("未知参数: %s", a)
		}
		if allowedBool[a] {
			continue
		}
		if allowedVal[a] {
			if i+1 >= len(args) {
				return fmt.Errorf("参数 %s 缺少值", a)
			}
			i++
			continue
		}
		return fmt.Errorf("未知参数: %s", a)
	}
	return nil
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
		"--timeout": true, "--had-prev": true, "--target": true, "--until": true, "--token": true,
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
