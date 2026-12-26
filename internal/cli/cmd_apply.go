package cli

import (
	"context"
	"crypto/rand"
	"encoding/hex"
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
)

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
			Mirror:         cfg.General.Mirror,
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
