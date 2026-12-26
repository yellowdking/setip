package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/fw"
	"github.com/yellowdking/setip/internal/geoip"
	"github.com/yellowdking/setip/internal/npm"
	"github.com/yellowdking/setip/internal/state"
	"github.com/yellowdking/setip/internal/sys"
)

const Version = "3.3.1"

type appOps struct {
	syncIPLists             func(ctx context.Context, dstDir string, reqFiles []string, opts geoip.SyncOptions) (geoip.SyncResult, error)
	applyNFT                func(ctx context.Context, family, name, ruleset, persistPath string) error
	clearNFT                func(ctx context.Context, family, name string, offlineFiles ...string) error
	snapshotNFT             func(ctx context.Context, family, name, diskFallback string) (string, bool, error)
	rollbackNFT             func(ctx context.Context, family, name, prevSnap string, existedBefore bool, persistPath string, prevPersist []byte, prevPersistExisted bool) error
	nftTableExists          func(ctx context.Context, family, name string) (bool, error)
	resolvePFTargets        func(ctx context.Context, cfg *config.Config, dnsStatePath string) (map[int]string, map[string]string, []string, error)
	captureCompat           func(ctx context.Context, sysctlDir string) fw.CompatSnapshot
	enableCompat            func(ctx context.Context, sysctlDir string) error
	rollbackCompat          func(ctx context.Context, sysctlDir string, snap fw.CompatSnapshot) error
	disableCompat           func(ctx context.Context, sysctlDir string) error
	cleanupStaleUDP         func(ctx context.Context, staleIPs []string)
	deployNPM               func(ctx context.Context, cfg *config.Config, genDir string) (bool, npm.CleanResult, error)
	syncBoot                func(ctx context.Context, paths state.Paths, needBoot bool) error
	bootMatchesReality      func(paths state.Paths, needBoot bool) bool
	syncScheduler           func(ctx context.Context, cfg *config.Config, paths state.Paths) error
	schedulerMatchesReality func(ctx context.Context, cfg *config.Config, paths state.Paths) bool
	detectSSHPorts          func() []int
	spawnWatchdog           func(timeoutSec int, hadPrev bool, token string) error
	spawnPauseResume        func(target string, until int64) error
	now                     func() time.Time
}

func defaultAppOps(paths state.Paths) appOps {
	return appOps{
		syncIPLists:             geoip.SyncIPLists,
		applyNFT:                fw.ApplyNFTAtomic,
		clearNFT:                fw.ClearNFTTable,
		snapshotNFT:             fw.SnapshotLiveNFTTable,
		rollbackNFT:             fw.RollbackNFTTable,
		nftTableExists:          fw.NFTTableExists,
		resolvePFTargets:        fw.ResolvePFTargets,
		captureCompat:           fw.CaptureCompatSnapshot,
		enableCompat:            fw.EnableForwardCompat,
		rollbackCompat:          fw.RollbackForwardCompat,
		disableCompat:           fw.DisableForwardCompat,
		cleanupStaleUDP:         fw.CleanupStaleUDPConntrack,
		deployNPM:               npm.DeployConfs,
		syncBoot:                sys.SyncBootService,
		bootMatchesReality:      sys.BootServiceMatchesReality,
		syncScheduler:           sys.SyncScheduler,
		schedulerMatchesReality: sys.SchedulerMatchesReality,
		detectSSHPorts:          fw.DetectSSHPorts,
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
	case "mirror":
		return a.cmdMirror(args[1:])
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
  setip mirror [set <url>|clear] [--json]     查看或设置下载加速地址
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
