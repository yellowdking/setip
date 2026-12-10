//go:build unix

package state

import (
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// FileLock holds an active flock descriptor.
type FileLock struct {
	f *os.File
}

// AcquireLock acquires an exclusive or shared flock with timeout (fail-closed on timeout/symlink).
func AcquireLock(lockPath string, shared bool, timeout time.Duration) (*FileLock, error) {
	dir := filepath.Dir(lockPath)
	if fi, err := os.Lstat(dir); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("锁目录不能为符号链接: %s", dir)
		}
	} else if os.IsNotExist(err) {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, err
		}
	}
	if fi, err := os.Lstat(lockPath); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("锁文件不能为符号链接: %s", lockPath)
	}
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	how := syscall.LOCK_EX | syscall.LOCK_NB
	if shared {
		how = syscall.LOCK_SH | syscall.LOCK_NB
	}
	deadline := time.Now().Add(timeout)
	for {
		err = syscall.Flock(int(f.Fd()), how)
		if err == nil {
			return &FileLock{f: f}, nil
		}
		if err != syscall.EWOULDBLOCK && err != syscall.EAGAIN {
			_ = f.Close()
			return nil, err
		}
		if time.Now().After(deadline) {
			_ = f.Close()
			return nil, fmt.Errorf("获取并发锁超时 (%s): %s: %w", timeout, lockPath, ErrLockTimeout)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// Release releases the flock and closes the file descriptor.
func (l *FileLock) Release() {
	if l == nil || l.f == nil {
		return
	}
	_ = syscall.Flock(int(l.f.Fd()), syscall.LOCK_UN)
	_ = l.f.Close()
	l.f = nil
}
