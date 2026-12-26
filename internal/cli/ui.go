package cli

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"strings"

	"github.com/yellowdking/setip/internal/region"
)

func displayWidth(s string) int {
	w := 0
	for _, r := range s {
		if r >= 0x1100 {
			w += 2
		} else {
			w++
		}
	}
	return w
}

func printRegionCheatSheet(out io.Writer) {
	fmt.Fprintln(out, "可用地区（支持简称 / 序号 1-31 / 省名，逗号分隔；全国用 china）：")
	items := make([]string, 0, len(region.Provinces)+1)
	for _, p := range region.Provinces {
		items = append(items, fmt.Sprintf("%d)%s(%s)", p.Num, p.Name, p.Short))
	}
	items = append(items, "china)全国")

	const cols = 6
	const cellWidth = 14
	for i, cell := range items {
		fmt.Fprint(out, cell)
		if (i+1)%cols == 0 || i == len(items)-1 {
			fmt.Fprintln(out)
		} else {
			pad := cellWidth - displayWidth(cell)
			if pad < 1 {
				pad = 1
			}
			fmt.Fprint(out, strings.Repeat(" ", pad))
		}
	}
}

func readMenuLine(r *bufio.Reader) (string, bool) {
	line, err := r.ReadString('\n')
	trimmed := strings.TrimSpace(line)
	if err != nil && trimmed == "" {
		return "", false
	}
	return trimmed, true
}

// RunInteractive runs the interactive management menu with single-domain apply support.
func (a *App) RunInteractive(ctx context.Context) int {
	reader := bufio.NewReader(a.stdin())
	out := a.stdout()
	for {
		fmt.Fprintln(out)
		_ = a.cmdStatus(ctx, nil)
		fmt.Fprintln(out, `
  1) 端口限制
  2) 端口转发
  3) NPM 规则
  4) 状态与测试
  5) 应用与更新
  6) 系统维护
  0) 退出`)
		fmt.Fprint(out, "请选择 [0-6]: ")
		choice, ok := readMenuLine(reader)
		if !ok {
			return 0
		}
		switch choice {
		case "0", "q":
			return 0
		case "1":
			a.menuFW(ctx, reader)
		case "2":
			a.menuPF(ctx, reader)
		case "3":
			a.menuNPM(ctx, reader)
		case "4":
			fmt.Fprint(out, "测试 IP (回车跳过): ")
			ip, ok := readMenuLine(reader)
			if !ok {
				return 0
			}
			if ip != "" {
				fmt.Fprint(out, "端口 (回车跳过): ")
				port, ok := readMenuLine(reader)
				if !ok {
					return 0
				}
				if port != "" {
					_ = a.cmdTest([]string{ip, port})
				} else {
					_ = a.cmdTest([]string{ip})
				}
			} else {
				_ = a.cmdDoctor(ctx, nil)
			}
		case "5":
			a.menuApply(ctx, reader)
		case "6":
			if a.menuMaintain(ctx, reader) {
				return 0
			}
		}
	}
}

func (a *App) menuFW(ctx context.Context, r *bufio.Reader) {
	out := a.stdout()
	for {
		fmt.Fprintln(out, "\n--- 端口限制 ---")
		_ = a.cmdFW(ctx, []string{"list"})
		fmt.Fprintln(out, "  1) 新增  2) 修改  3) 删除  4) 启停  5) 应用  0) 返回")
		fmt.Fprint(out, "请选择 [0-5]: ")
		c, ok := readMenuLine(r)
		if !ok || c == "0" || c == "q" {
			return
		}
		switch c {
		case "1":
			printRegionCheatSheet(out)
			fmt.Fprint(out, "地区 (简称/序号/省名，逗号分隔，如 gx,gd 或 china): ")
			reg, ok := readMenuLine(r)
			if !ok || reg == "" {
				continue
			}
			fmt.Fprint(out, "端口 (如 443 或 8000-8010): ")
			port, ok := readMenuLine(r)
			if !ok || port == "" {
				continue
			}
			_ = a.cmdFW(ctx, []string{"add", reg, port, "--apply"})
		case "2":
			fmt.Fprint(out, "规则序号: ")
			idx, ok := readMenuLine(r)
			if !ok || idx == "" {
				continue
			}
			printRegionCheatSheet(out)
			fmt.Fprint(out, "新地区 (简称/序号/省名，逗号分隔): ")
			reg, ok := readMenuLine(r)
			if !ok || reg == "" {
				continue
			}
			fmt.Fprint(out, "新端口: ")
			port, ok := readMenuLine(r)
			if !ok || port == "" {
				continue
			}
			_ = a.cmdFW(ctx, []string{"edit", idx, reg, port, "--apply"})
		case "3":
			fmt.Fprint(out, "删除序号: ")
			idx, ok := readMenuLine(r)
			if !ok || idx == "" {
				continue
			}
			_ = a.cmdFW(ctx, []string{"del", idx, "--apply"})
		case "4":
			fmt.Fprint(out, "启停序号: ")
			idx, ok := readMenuLine(r)
			if !ok || idx == "" {
				continue
			}
			_ = a.cmdFW(ctx, []string{"toggle", idx, "--apply"})
		case "5":
			_ = a.cmdApply(ctx, []string{"--fw"}, false)
		}
	}
}

func (a *App) menuPF(ctx context.Context, r *bufio.Reader) {
	out := a.stdout()
	for {
		fmt.Fprintln(out, "\n--- 端口转发 ---")
		_ = a.cmdPF(ctx, []string{"list"})
		fmt.Fprintln(out, "  1) 新增  2) 修改  3) 删除  4) 启停  5) 应用  0) 返回")
		fmt.Fprint(out, "请选择 [0-5]: ")
		c, ok := readMenuLine(r)
		if !ok || c == "0" || c == "q" {
			return
		}
		switch c {
		case "1":
			fmt.Fprint(out, "监听端口: ")
			lp, ok := readMenuLine(r)
			if !ok || lp == "" {
				continue
			}
			fmt.Fprint(out, "目标主机: ")
			th, ok := readMenuLine(r)
			if !ok || th == "" {
				continue
			}
			fmt.Fprint(out, "目标端口 (回车同监听端口): ")
			tp, ok := readMenuLine(r)
			if !ok {
				return
			}
			if tp == "" {
				tp = lp
			}
			fmt.Fprint(out, "协议 [tcp/udp/both，默认 tcp]: ")
			proto, ok := readMenuLine(r)
			if !ok {
				return
			}
			args := []string{"add", lp, th, tp}
			if proto != "" {
				args = append(args, "--proto", proto)
			}
			args = append(args, "--apply")
			_ = a.cmdPF(ctx, args)
		case "2":
			fmt.Fprint(out, "规则序号: ")
			idx, ok := readMenuLine(r)
			if !ok || idx == "" {
				continue
			}
			fmt.Fprint(out, "新监听端口: ")
			lp, ok := readMenuLine(r)
			if !ok || lp == "" {
				continue
			}
			fmt.Fprint(out, "新目标主机: ")
			th, ok := readMenuLine(r)
			if !ok || th == "" {
				continue
			}
			fmt.Fprint(out, "新目标端口 (回车同监听端口): ")
			tp, ok := readMenuLine(r)
			if !ok {
				return
			}
			if tp == "" {
				tp = lp
			}
			fmt.Fprint(out, "协议 [tcp/udp/both，回车不变]: ")
			proto, ok := readMenuLine(r)
			if !ok {
				return
			}
			args := []string{"edit", idx, lp, th, tp}
			if proto != "" {
				args = append(args, "--proto", proto)
			}
			args = append(args, "--apply")
			_ = a.cmdPF(ctx, args)
		case "3":
			fmt.Fprint(out, "删除序号: ")
			idx, ok := readMenuLine(r)
			if !ok || idx == "" {
				continue
			}
			_ = a.cmdPF(ctx, []string{"del", idx, "--apply"})
		case "4":
			fmt.Fprint(out, "启停序号: ")
			idx, ok := readMenuLine(r)
			if !ok || idx == "" {
				continue
			}
			_ = a.cmdPF(ctx, []string{"toggle", idx, "--apply"})
		case "5":
			_ = a.cmdApply(ctx, []string{"--pf"}, false)
		}
	}
}

func (a *App) menuNPM(ctx context.Context, r *bufio.Reader) {
	out := a.stdout()
	for {
		fmt.Fprintln(out, "\n--- NPM 规则 ---")
		_ = a.cmdNPM(ctx, []string{"list"})
		fmt.Fprintln(out, "  1) 新增  2) 修改  3) 删除  4) 启停  5) 应用  0) 返回")
		fmt.Fprint(out, "请选择 [0-5]: ")
		c, ok := readMenuLine(r)
		if !ok || c == "0" || c == "q" {
			return
		}
		switch c {
		case "1":
			printRegionCheatSheet(out)
			fmt.Fprint(out, "组名 (生成 <组名>.conf，如 gx_gd): ")
			name, ok := readMenuLine(r)
			if !ok || name == "" {
				continue
			}
			fmt.Fprint(out, "地区 (简称/序号/省名，逗号分隔，如 gx,gd 或 19,20): ")
			reg, ok := readMenuLine(r)
			if !ok || reg == "" {
				continue
			}
			_ = a.cmdNPM(ctx, []string{"add", name, reg, "--apply"})
		case "2":
			printRegionCheatSheet(out)
			fmt.Fprint(out, "组名或序号: ")
			target, ok := readMenuLine(r)
			if !ok || target == "" {
				continue
			}
			fmt.Fprint(out, "新地区 (简称/序号/省名，逗号分隔): ")
			reg, ok := readMenuLine(r)
			if !ok || reg == "" {
				continue
			}
			_ = a.cmdNPM(ctx, []string{"edit", target, reg, "--apply"})
		case "3":
			fmt.Fprint(out, "删除组名或序号: ")
			target, ok := readMenuLine(r)
			if !ok || target == "" {
				continue
			}
			_ = a.cmdNPM(ctx, []string{"del", target, "--apply"})
		case "4":
			fmt.Fprint(out, "启停组名或序号: ")
			target, ok := readMenuLine(r)
			if !ok || target == "" {
				continue
			}
			_ = a.cmdNPM(ctx, []string{"toggle", target, "--apply"})
		case "5":
			_ = a.cmdApply(ctx, []string{"--npm"}, false)
		}
	}
}

func (a *App) menuApply(ctx context.Context, r *bufio.Reader) {
	out := a.stdout()
	fmt.Fprintln(out, "\n  1) 应用全部  2) 联网更新  3) 确认 SSH 变更  0) 返回")
	fmt.Fprint(out, "请选择 [0-3]: ")
	c, ok := readMenuLine(r)
	if !ok {
		return
	}
	switch c {
	case "1":
		_ = a.cmdApply(ctx, nil, false)
	case "2":
		_ = a.cmdApply(ctx, nil, true)
	case "3":
		_ = a.cmdConfirm(nil)
	}
}

func (a *App) menuMaintain(ctx context.Context, r *bufio.Reader) bool {
	out := a.stdout()
	fmt.Fprintln(out, "\n  1) 暂停  2) 恢复  3) 迁移旧配置  4) 更新程序  5) 下载加速  0) 返回")
	fmt.Fprint(out, "请选择 [0-5]: ")
	c, ok := readMenuLine(r)
	if !ok {
		return false
	}
	switch c {
	case "1":
		fmt.Fprint(out, "目标 [fw/pf/all，默认 all]: ")
		t, ok := readMenuLine(r)
		if !ok {
			return false
		}
		if t == "" {
			t = "all"
		}
		fmt.Fprint(out, "分钟数 (回车永久暂停): ")
		mins, ok := readMenuLine(r)
		if !ok {
			return false
		}
		args := []string{t}
		if mins != "" {
			args = append(args, "--minutes", mins)
		}
		_ = a.cmdPause(ctx, args)
	case "2":
		fmt.Fprint(out, "目标 [fw/pf/all，默认 all]: ")
		t, ok := readMenuLine(r)
		if !ok {
			return false
		}
		if t == "" {
			t = "all"
		}
		_ = a.cmdResume(ctx, []string{t})
	case "3":
		_ = a.cmdMigrate(nil)
	case "4":
		rc, updated := a.runUpgrade(ctx, nil)
		if rc == 0 && updated {
			fmt.Fprintln(out, "程序已更新，请重新运行 setip")
			return true
		}
	case "5":
		fmt.Fprint(out, "当前加速: ")
		_ = a.cmdMirror(nil)
		fmt.Fprint(out, "新加速地址 (https://...，输入 clear 清除，回车取消): ")
		val, ok := readMenuLine(r)
		if !ok || val == "" {
			return false
		}
		if strings.EqualFold(val, "clear") {
			_ = a.cmdMirror([]string{"clear"})
		} else {
			_ = a.cmdMirror([]string{"set", val})
		}
	}
	return false
}
