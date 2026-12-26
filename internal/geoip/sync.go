package geoip

import (
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/region"
)

// SyncOptions configures how IP lists are fetched and cached.
type SyncOptions struct {
	BaseURL        string
	Mirror         string
	Proxy          string
	CacheDir       string
	ForceRefresh   bool
	StrictRefresh  bool
	AllowExpansion bool
	AllowShrink    bool
}

// SyncResult reports the verified dataset hash and whether it degraded to local cache.
type SyncResult struct {
	DataHash       string
	FromCache      bool
	Degraded       bool
	DegradedReason string
}

// RemoteURLForFile maps local filename to upstream URL path.
func RemoteURLForFile(baseURL, localName string) string {
	b := strings.TrimRight(baseURL, "/")
	if rel := region.RemoteRelPath(localName); rel != "" {
		return b + "/" + rel
	}
	return b + "/" + localName
}

func newHTTPSClient(proxyURL string, timeout time.Duration) (*http.Client, error) {
	tr := &http.Transport{
		TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
	}
	if strings.TrimSpace(proxyURL) != "" {
		u, err := url.Parse(strings.TrimSpace(proxyURL))
		if err != nil {
			return nil, fmt.Errorf("代理地址无效: %w", err)
		}
		tr.Proxy = http.ProxyURL(u)
	}
	return &http.Client{
		Transport: tr,
		Timeout:   timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if req.URL.Scheme != "https" {
				return fmt.Errorf("拒绝降级重定向到非 HTTPS 地址: %s", req.URL.String())
			}
			if len(via) >= 5 {
				return fmt.Errorf("重定向次数过多")
			}
			return nil
		},
	}, nil
}

func downloadBounded(ctx context.Context, client *http.Client, rawURL string, maxBytes int64, dstPath string) error {
	if err := config.ValidateHTTPSURL(rawURL); err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "setip/3.2")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d (%s)", resp.StatusCode, rawURL)
	}
	limited := io.LimitReader(resp.Body, maxBytes+1)
	data, err := io.ReadAll(limited)
	if err != nil {
		return err
	}
	if int64(len(data)) > maxBytes {
		return fmt.Errorf("文件超出体积上限 (%d bytes): %s", maxBytes, rawURL)
	}
	return os.WriteFile(dstPath, data, 0o644)
}

var (
	newSyncHTTPClient   = newHTTPSClient
	validateSyncBaseURL = config.ValidateMetowolfBaseURL
)

// SyncIPLists ensures all reqFiles exist in dstDir (preferring verified local cache unless ForceRefresh),
// downloads from the configured HTTPS source (default metowolf), verifies invariants & delta guards,
// and atomically swaps CacheDir. On network/validation error, falls back to local cache unless StrictRefresh.
func SyncIPLists(ctx context.Context, dstDir string, reqFiles []string, opts SyncOptions) (SyncResult, error) {
	if err := os.MkdirAll(dstDir, 0o755); err != nil {
		return SyncResult{}, err
	}

	baseURL := strings.TrimRight(strings.TrimSpace(opts.BaseURL), "/")
	if baseURL == "" {
		baseURL = config.DefaultIPBaseURL
	}
	if err := validateSyncBaseURL(baseURL); err != nil {
		return SyncResult{}, err
	}

	// 1. Prefer verified local cache when not refreshing
	if !opts.ForceRefresh && opts.CacheDir != "" {
		if copyAllFromDir(opts.CacheDir, dstDir, reqFiles) == nil {
			if h, err := ValidateDatasetDir(dstDir, reqFiles, ValidateOptions{}); err == nil {
				return SyncResult{DataHash: h, FromCache: true}, nil
			}
		}
		cleanDirTxts(dstDir)
	}

	// 2. HTTPS upstream download (prefer mirror via raw.githubusercontent.com when configured)
	client, err := newSyncHTTPClient(opts.Proxy, 45*time.Second)
	if err != nil {
		return SyncResult{}, err
	}
	dlDir, err := os.MkdirTemp("", "setip-dl-*")
	if err != nil {
		return SyncResult{}, err
	}
	defer os.RemoveAll(dlDir)

	mirror := strings.TrimRight(strings.TrimSpace(opts.Mirror), "/")
	if mirror != "" {
		if _, merr := config.NormalizeMirror(mirror); merr != nil {
			return SyncResult{}, fmt.Errorf("general.mirror: %w", merr)
		}
	}

	var dlErr error
	if mirror != "" {
		mirrorBase := resolveMirroredBaseURL(baseURL, mirror)
		dlErr = downloadBatch(ctx, client, mirrorBase, reqFiles, dlDir)
		if dlErr != nil {
			cleanDirTxts(dlDir)
			if directErr := downloadBatch(ctx, client, baseURL, reqFiles, dlDir); directErr == nil {
				dlErr = nil
			}
		}
	} else {
		dlErr = downloadBatch(ctx, client, baseURL, reqFiles, dlDir)
	}
	if dlErr != nil {
		return fallbackToCache(dstDir, reqFiles, opts, dlErr)
	}

	newHash, err := ValidateDatasetDir(dlDir, reqFiles, ValidateOptions{
		PrevCacheDir:   opts.CacheDir,
		AllowExpansion: opts.AllowExpansion,
		AllowShrink:    opts.AllowShrink,
	})
	if err != nil {
		return fallbackToCache(dstDir, reqFiles, opts, err)
	}

	// 3. Atomic whole-set cache directory symlink swap
	if opts.CacheDir != "" {
		if err := atomicSwapCacheDir(opts.CacheDir, dlDir, reqFiles); err != nil {
			return SyncResult{}, fmt.Errorf("原子更新缓存目录失败: %w", err)
		}
	}
	if err := copyAllFromDir(dlDir, dstDir, reqFiles); err != nil {
		return SyncResult{}, err
	}
	return SyncResult{DataHash: newHash, FromCache: false}, nil
}

func resolveMirroredBaseURL(baseURL, mirror string) string {
	u, err := url.Parse(baseURL)
	if err == nil && strings.EqualFold(u.Hostname(), "metowolf.github.io") {
		// GitHub proxies such as hubproxy do not proxy *.github.io; map to the same official GitHub repo raw path.
		return config.ApplyMirror(config.DefaultMirrorIPBaseURL, mirror)
	}
	return config.ApplyMirror(baseURL, mirror)
}

func downloadBatch(ctx context.Context, client *http.Client, baseURL string, files []string, dlDir string) error {
	sem := make(chan struct{}, 8)
	var wg sync.WaitGroup
	var mu sync.Mutex
	var firstErr error
	for _, rf := range files {
		wg.Add(1)
		go func(name string) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			u := RemoteURLForFile(baseURL, name)
			dst := filepath.Join(dlDir, name)
			var lastErr error
			for attempt := 0; attempt < 2; attempt++ {
				if lastErr = downloadBounded(ctx, client, u, MaxFileBytes, dst); lastErr == nil {
					return
				}
			}
			mu.Lock()
			if firstErr == nil {
				firstErr = fmt.Errorf("下载 %s 失败: %w", name, lastErr)
			}
			mu.Unlock()
		}(rf)
	}
	wg.Wait()
	return firstErr
}

func fallbackToCache(dstDir string, reqFiles []string, opts SyncOptions, dlErr error) (SyncResult, error) {
	if opts.ForceRefresh && opts.StrictRefresh {
		return SyncResult{}, fmt.Errorf("严格刷新模式禁止回退旧缓存: %w", dlErr)
	}
	if opts.CacheDir == "" {
		return SyncResult{}, dlErr
	}
	cleanDirTxts(dstDir)
	if err := copyAllFromDir(opts.CacheDir, dstDir, reqFiles); err != nil {
		return SyncResult{}, fmt.Errorf("下载失败 (%v) 且本地缓存不完整 (%w)", dlErr, err)
	}
	h, err := ValidateDatasetDir(dstDir, reqFiles, ValidateOptions{})
	if err != nil {
		cleanDirTxts(dstDir)
		return SyncResult{}, fmt.Errorf("下载失败 (%v) 且本地缓存未通过校验 (%w)", dlErr, err)
	}
	return SyncResult{
		DataHash:       h,
		FromCache:      true,
		Degraded:       true,
		DegradedReason: dlErr.Error(),
	}, nil
}

func copyAllFromDir(srcDir, dstDir string, reqFiles []string) error {
	for _, rf := range reqFiles {
		srcPath := filepath.Join(srcDir, rf)
		fi, err := os.Lstat(srcPath)
		if err != nil {
			return err
		}
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			return fmt.Errorf("缓存文件不能为符号链接或非常规文件: %s", srcPath)
		}
		b, err := os.ReadFile(srcPath)
		if err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(dstDir, rf), b, 0o644); err != nil {
			return err
		}
	}
	return nil
}

func cleanDirTxts(dir string) {
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".txt") {
			_ = os.Remove(filepath.Join(dir, e.Name()))
		}
	}
}

func atomicSwapCacheDir(cacheDir, newSrcDir string, reqFiles []string) error {
	parent := filepath.Dir(cacheDir)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	genDir, err := os.MkdirTemp(parent, ".cache_gen.*")
	if err != nil {
		return err
	}
	_ = os.Chmod(genDir, 0o755)
	ok := false
	defer func() {
		if !ok {
			_ = os.RemoveAll(genDir)
		}
	}()

	// Cache retains only the active reqFiles set for this apply cycle.
	if err := copyAllFromDir(newSrcDir, genDir, reqFiles); err != nil {
		return err
	}

	fi, statErr := os.Lstat(cacheDir)
	activeBase := filepath.Base(genDir)
	tmpLink := filepath.Join(parent, fmt.Sprintf(".cache_link.%d", time.Now().UnixNano()))
	if symErr := os.Symlink(activeBase, tmpLink); symErr != nil {
		if runtime.GOOS != "windows" {
			return symErr
		}
		// Windows unprivileged fallback: direct directory rename swap for local unit tests
		if statErr == nil {
			oldDir := filepath.Join(parent, fmt.Sprintf(".cache_old.%d", time.Now().UnixNano()))
			if err := os.Rename(cacheDir, oldDir); err != nil {
				return err
			}
			if err := os.Rename(genDir, cacheDir); err != nil {
				_ = os.Rename(oldDir, cacheDir)
				return err
			}
			_ = os.RemoveAll(oldDir)
		} else if err := os.Rename(genDir, cacheDir); err != nil {
			return err
		}
		ok = true
		pruneStaleCacheDirs(parent, activeBase)
		return nil
	}
	if statErr == nil && fi.Mode()&os.ModeSymlink != 0 {
		if err := os.Rename(tmpLink, cacheDir); err != nil {
			_ = os.Remove(tmpLink)
			return err
		}
		ok = true
		pruneStaleCacheDirs(parent, activeBase)
		return nil
	}
	if statErr == nil && fi.IsDir() {
		oldDir := filepath.Join(parent, fmt.Sprintf(".cache_old.%d", time.Now().UnixNano()))
		if err := os.Rename(cacheDir, oldDir); err != nil {
			_ = os.Remove(tmpLink)
			return err
		}
		if err := os.Rename(tmpLink, cacheDir); err != nil {
			_ = os.Rename(oldDir, cacheDir)
			_ = os.Remove(tmpLink)
			return err
		}
		ok = true
		_ = os.RemoveAll(oldDir)
		pruneStaleCacheDirs(parent, activeBase)
		return nil
	}
	if err := os.Rename(tmpLink, cacheDir); err != nil {
		_ = os.Remove(tmpLink)
		return err
	}
	ok = true
	pruneStaleCacheDirs(parent, activeBase)
	return nil
}

func pruneStaleCacheDirs(parent, keepGenBase string) {
	entries, err := os.ReadDir(parent)
	if err != nil {
		return
	}
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".cache_gen.") && name != keepGenBase {
			_ = os.RemoveAll(filepath.Join(parent, name))
		} else if strings.HasPrefix(name, ".cache_link.") {
			_ = os.Remove(filepath.Join(parent, name))
		}
	}
}
