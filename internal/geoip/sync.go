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
	"strings"
	"sync"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/region"
)

// SyncOptions configures how IP lists are fetched and cached.
type SyncOptions struct {
	BaseURL        string
	Proxy          string
	CacheDir       string
	ForceRefresh   bool
	StrictRefresh  bool
	AllowUnsigned  bool
	AllowExpansion bool
	AllowShrink    bool
	AppliedDataTS  string
	PubKeyHex      string
}

// SyncResult reports the verified source directory and new manifest timestamp (if any).
type SyncResult struct {
	ManifestTS     string
	FromCache      bool
	CacheFallback  bool
	FallbackReason string
	MirrorUsed     string
}

// RemoteURLForFile maps local filename to mirror URL path.
func RemoteURLForFile(baseURL, localName string) string {
	b := strings.TrimRight(baseURL, "/")
	if rel := region.ManifestRelPath(localName); rel != "" {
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
	req.Header.Set("User-Agent", "setip/3.0")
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

// ProbeMirror selects the first healthy HTTPS mirror (strictly signed ip-data mirrors by default).
// Deliberately omits PrevAppliedDataTS so a slightly lagging CDN mirror is not misclassified as dead.
func ProbeMirror(ctx context.Context, opts SyncOptions) string {
	base := strings.TrimRight(opts.BaseURL, "/")
	if base == "" {
		base = config.DefaultIPBaseURL
	}
	candidates := []string{base}
	if base == config.DefaultIPBaseURL {
		candidates = append(candidates,
			"https://cdn.jsdelivr.net/gh/"+config.DefaultRepo+"@ip-data",
			"https://fastly.jsdelivr.net/gh/"+config.DefaultRepo+"@ip-data",
		)
		if opts.AllowUnsigned {
			candidates = append(candidates,
				"https://metowolf.github.io/iplist/data",
				"https://cdn.jsdelivr.net/gh/metowolf/iplist@master/data",
			)
		}
	}
	if len(candidates) <= 1 {
		return base
	}
	client, err := newHTTPSClient(opts.Proxy, 12*time.Second)
	if err != nil {
		return base
	}
	probeDir, err := os.MkdirTemp("", "setip-probe-*")
	if err != nil {
		return base
	}
	defer os.RemoveAll(probeDir)

	probeFiles := []string{"china.txt", "cn.txt", "450000.txt"}
	for _, cand := range candidates {
		ok := true
		for _, pf := range probeFiles {
			if err := downloadBounded(ctx, client, RemoteURLForFile(cand, pf), MaxFileBytes, filepath.Join(probeDir, pf)); err != nil {
				ok = false
				break
			}
		}
		if !ok {
			continue
		}
		_ = os.Remove(filepath.Join(probeDir, "manifest.json"))
		_ = os.Remove(filepath.Join(probeDir, "manifest.json.sig"))
		if err := downloadBounded(ctx, client, cand+"/manifest.json", MaxManifestBytes, filepath.Join(probeDir, "manifest.json")); err == nil {
			_ = downloadBounded(ctx, client, cand+"/manifest.json.sig", 4096, filepath.Join(probeDir, "manifest.json.sig"))
		}
		_, err := ValidateDatasetDir(probeDir, probeFiles, ValidateOptions{
			RequireSig: !opts.AllowUnsigned,
			PubKeyHex:  opts.PubKeyHex,
		})
		if err == nil {
			return cand
		}
	}
	return base
}

// SyncIPLists ensures all reqFiles exist in dstDir (preferring verified local cache unless ForceRefresh),
// downloads missing/refreshed files in parallel, verifies signatures/hashes/invariants, and atomically swaps CacheDir.
func SyncIPLists(ctx context.Context, dstDir string, reqFiles []string, opts SyncOptions) (SyncResult, error) {
	if err := os.MkdirAll(dstDir, 0o755); err != nil {
		return SyncResult{}, err
	}
	valOpts := ValidateOptions{
		RequireSig:        !opts.AllowUnsigned,
		PubKeyHex:         opts.PubKeyHex,
		PrevAppliedDataTS: opts.AppliedDataTS,
		AllowExpansion:    opts.AllowExpansion,
		AllowShrink:       opts.AllowShrink,
	}

	// 1. Prefer verified local cache when not force-refreshing
	if !opts.ForceRefresh && opts.CacheDir != "" {
		if copyAllFromDir(opts.CacheDir, dstDir, reqFiles) == nil {
			cOpts := valOpts
			cOpts.AllowStaleManifest = true
			if ts, err := ValidateDatasetDir(dstDir, reqFiles, cOpts); err == nil {
				return SyncResult{ManifestTS: ts, FromCache: true}, nil
			}
		}
		cleanDirTxts(dstDir)
	}

	// 2. Download from best healthy mirror
	mirror := ProbeMirror(ctx, opts)
	client, err := newHTTPSClient(opts.Proxy, 45*time.Second)
	if err != nil {
		return SyncResult{}, err
	}
	dlDir, err := os.MkdirTemp("", "setip-dl-*")
	if err != nil {
		return SyncResult{}, err
	}
	defer os.RemoveAll(dlDir)

	if err := downloadBatch(ctx, client, mirror, reqFiles, dlDir); err != nil {
		return fallbackToCache(dstDir, reqFiles, opts, valOpts, err)
	}
	if err := downloadBounded(ctx, client, mirror+"/manifest.json", MaxManifestBytes, filepath.Join(dlDir, "manifest.json")); err == nil {
		_ = downloadBounded(ctx, client, mirror+"/manifest.json.sig", 4096, filepath.Join(dlDir, "manifest.json.sig"))
	}

	valOpts.PrevCacheDir = opts.CacheDir
	newTS, err := ValidateDatasetDir(dlDir, reqFiles, valOpts)
	if err != nil {
		return fallbackToCache(dstDir, reqFiles, opts, valOpts, err)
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
	return SyncResult{ManifestTS: newTS, FromCache: false, MirrorUsed: mirror}, nil
}

func downloadBatch(ctx context.Context, client *http.Client, mirror string, files []string, dlDir string) error {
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
			u := RemoteURLForFile(mirror, name)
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

func fallbackToCache(dstDir string, reqFiles []string, opts SyncOptions, valOpts ValidateOptions, dlErr error) (SyncResult, error) {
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
	fbOpts := valOpts
	fbOpts.PrevCacheDir = ""
	fbOpts.AllowStaleManifest = true
	ts, err := ValidateDatasetDir(dstDir, reqFiles, fbOpts)
	if err != nil {
		cleanDirTxts(dstDir)
		return SyncResult{}, fmt.Errorf("下载失败 (%v) 且本地缓存未通过校验 (%w)", dlErr, err)
	}
	return SyncResult{
		ManifestTS:     ts,
		FromCache:      true,
		CacheFallback:  true,
		FallbackReason: dlErr.Error(),
	}, nil
}

func copyAllFromDir(srcDir, dstDir string, reqFiles []string) error {
	for _, rf := range reqFiles {
		b, err := os.ReadFile(filepath.Join(srcDir, rf))
		if err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(dstDir, rf), b, 0o644); err != nil {
			return err
		}
	}
	for _, meta := range []string{"manifest.json", "manifest.json.sig"} {
		if b, err := os.ReadFile(filepath.Join(srcDir, meta)); err == nil {
			_ = os.WriteFile(filepath.Join(dstDir, meta), b, 0o644)
		}
	}
	return nil
}

func cleanDirTxts(dir string) {
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".txt") || e.Name() == "manifest.json" || e.Name() == "manifest.json.sig" {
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

	// Preserve unaffected cached .txt files from previous cache
	reqSet := map[string]bool{}
	for _, rf := range reqFiles {
		reqSet[rf] = true
	}
	if entries, err := os.ReadDir(cacheDir); err == nil {
		for _, e := range entries {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".txt") && !reqSet[e.Name()] {
				if b, err := os.ReadFile(filepath.Join(cacheDir, e.Name())); err == nil {
					_ = os.WriteFile(filepath.Join(genDir, e.Name()), b, 0o644)
				}
			}
		}
	}
	if err := copyAllFromDir(newSrcDir, genDir, reqFiles); err != nil {
		return err
	}

	// Single-syscall symlink swap when cacheDir is already a symlink
	fi, statErr := os.Lstat(cacheDir)
	tmpLink := filepath.Join(parent, fmt.Sprintf(".cache_link.%d", time.Now().UnixNano()))
	if err := os.Symlink(filepath.Base(genDir), tmpLink); err != nil {
		return err
	}
	if statErr == nil && fi.Mode()&os.ModeSymlink != 0 {
		oldTarget, _ := os.Readlink(cacheDir)
		if err := os.Rename(tmpLink, cacheDir); err != nil {
			_ = os.Remove(tmpLink)
			return err
		}
		ok = true
		if strings.HasPrefix(oldTarget, ".cache_gen.") {
			_ = os.RemoveAll(filepath.Join(parent, oldTarget))
		}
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
		return nil
	}
	if err := os.Rename(tmpLink, cacheDir); err != nil {
		_ = os.Remove(tmpLink)
		return err
	}
	ok = true
	return nil
}
