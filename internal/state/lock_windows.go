//go:build windows

package state

import (
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

var (
	winLocksMu sync.Mutex
	winLocks   = map[string]chan struct{}{}
)

func getWinLockChan(lockPath string) chan struct{} {
	key := filepath.Clean(lockPath)
	winLocksMu.Lock()
	defer winLocksMu.Unlock()
	ch, ok := winLocks[key]
	if !ok {
		ch = make(chan struct{}, 1)
		winLocks[key] = ch
	}
	return ch
}

// FileLock is an in-process exclusive lock wrapper on Windows (for concurrent unit tests).
type FileLock struct {
	f  *os.File
	ch chan struct{}
}

// AcquireLock acquires an in-process mutex with timeout and opens the lock file on Windows.
func AcquireLock(lockPath string, shared bool, timeout time.Duration) (*FileLock, error) {
	dir := filepath.Dir(lockPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	if fi, err := os.Lstat(lockPath); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("锁文件不能为符号链接: %s", lockPath)
	}
	if timeout <= 0 {
		timeout = 15 * time.Second
	}
	ch := getWinLockChan(lockPath)
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case ch <- struct{}{}:
	case <-timer.C:
		return nil, fmt.Errorf("等待操作锁超时 (%s): 请确认没有另一个 setip 进程正在运行", lockPath)
	}
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		<-ch
		return nil, err
	}
	return &FileLock{f: f, ch: ch}, nil
}

// Release closes the lock file and releases the in-process lock.
func (l *FileLock) Release() {
	if l == nil {
		return
	}
	if l.f != nil {
		_ = l.f.Close()
		l.f = nil
	}
	if l.ch != nil {
		<-l.ch
		l.ch = nil
	}
}
