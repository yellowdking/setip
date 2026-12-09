//go:build windows

package cli

import "os/exec"

func configureDetached(cmd *exec.Cmd) {}
