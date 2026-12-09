package cli

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"strings"
)

// RunInteractive runs the minimalist 6-item interactive menu.
func (a *App) RunInteractive(ctx context.Context) int {
	reader := bufio.NewReader(os.Stdin)
	for {
		fmt.Printf("\nsetip v%s\n", Version)
		_ = a.cmdStatus(ctx, nil)
		fmt.Println(`
  1) 端口限制
  2) 端口转发
  3) NPM 规则
  4) 状态与测试
  5) 应用与更新
  6) 系统维护
  0) 退出`)
		fmt.Print("请选择 [0-6]: ")
		line, err := reader.ReadString('\n')
		if err != nil {
			return 0
		}
		switch strings.TrimSpace(line) {
		case "0", "q":
			return 0
		case "1":
			_ = a.cmdFW(ctx, []string{"list"})
		case "2":
			_ = a.cmdPF(ctx, []string{"list"})
		case "3":
			_ = a.cmdNPM(ctx, []string{"list"})
		case "4":
			fmt.Print("测试 IP (回车跳过): ")
			ipLine, _ := reader.ReadString('\n')
			if ip := strings.TrimSpace(ipLine); ip != "" {
				_ = a.cmdTest([]string{ip})
			} else {
				_ = a.cmdDoctor(ctx, nil)
			}
		case "5":
			_ = a.cmdApply(ctx, nil, false)
		case "6":
			fmt.Print("输入 migrate 迁移旧配置，或回车返回: ")
			op, _ := reader.ReadString('\n')
			if strings.TrimSpace(op) == "migrate" {
				_ = a.cmdMigrate(nil)
			}
		}
	}
}
