//go:build windows

package state

import (
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// FileLock is a minimal lock wrapper on Windows (for local unit tests).
type FileLock struct {
	f *os.File
}

// AcquireLock opens the lock file on Windows (setip runtime targets Linux).
func AcquireLock(lockPath string, shared bool, timeout time.Duration) (*FileLock, error) {
	dir := filepath.Dir(lockPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	if fi, err := os.Lstat(lockPath); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("锁文件不能为符号链接: %s", lockPath)
	}
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	return &FileLock{f: f}, nil
}

// Release closes the lock file.
func (l *FileLock) Release() {
	if l == nil || l.f == nil {
		return
	}
	_ = l.f.Close()
	l.f = nil
}
