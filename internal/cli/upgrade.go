package cli

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/config"
	"github.com/yellowdking/setip/internal/state"
)

const (
	defaultUpgradeBaseURL = "https://github.com/yellowdking/setip"
	defaultUpgradeAPIURL  = "https://api.github.com/repos/yellowdking/setip/releases/latest"
	maxUpgradeBinaryBytes = 32 << 20 // 32 MiB
	maxChecksumsBytes     = 64 << 10 // 64 KiB
)

var (
	upgradeBaseURL       = defaultUpgradeBaseURL
	upgradeAPIURL        = defaultUpgradeAPIURL
	upgradeGOARCH        = func() string { return runtime.GOARCH }
	upgradeIsRoot        = func() bool { return runtime.GOOS != "linux" || os.Geteuid() == 0 }
	newUpgradeHTTPClient = newHTTPSUpgradeClient
	verifyUpgradeBinFn   = verifyBinaryVersionExec

	semverTagRe = regexp.MustCompile(`v?([0-9]+\.[0-9]+\.[0-9]+)(?:[-+][0-9A-Za-z.-]+)?$`)
)

func newHTTPSUpgradeClient(proxyURL, baseURL string, followRedirects bool) (*http.Client, error) {
	baseParsed, err := url.Parse(strings.TrimSpace(baseURL))
	if err != nil {
		return nil, fmt.Errorf("更新源地址无效: %w", err)
	}
	wantScheme := strings.ToLower(baseParsed.Scheme)
	if wantScheme != "https" && wantScheme != "http" {
		return nil, fmt.Errorf("更新源协议无效: %s", baseParsed.Scheme)
	}

	tr := &http.Transport{
		TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
	}
	if strings.TrimSpace(proxyURL) != "" {
		pu, err := url.Parse(strings.TrimSpace(proxyURL))
		if err != nil {
			return nil, fmt.Errorf("代理地址无效: %w", err)
		}
		tr.Proxy = http.ProxyURL(pu)
	}

	client := &http.Client{
		Transport: tr,
		Timeout:   60 * time.Second,
	}
	if !followRedirects {
		client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		}
	} else {
		client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("重定向次数过多")
			}
			if wantScheme == "https" && !strings.EqualFold(req.URL.Scheme, "https") {
				return fmt.Errorf("拒绝降级重定向到非 HTTPS 地址: %s", req.URL.String())
			}
			return nil
		}
	}
	return client, nil
}

func verifyBinaryVersionExec(ctx context.Context, binPath string) error {
	runCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(runCtx, binPath, "--version").CombinedOutput()
	if err != nil {
		return fmt.Errorf("新程序试运行失败: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	if !strings.Contains(string(out), "setip") {
		return fmt.Errorf("新程序版本输出异常: %q", strings.TrimSpace(string(out)))
	}
	return nil
}

func parseSemverTuple(ver string) ([3]int, bool) {
	s := strings.TrimPrefix(strings.TrimSpace(ver), "v")
	s, _, _ = strings.Cut(s, "-")
	s, _, _ = strings.Cut(s, "+")
	parts := strings.Split(s, ".")
	if len(parts) != 3 {
		return [3]int{}, false
	}
	var out [3]int
	for i := 0; i < 3; i++ {
		n, err := strconv.Atoi(parts[i])
		if err != nil || n < 0 {
			return [3]int{}, false
		}
		out[i] = n
	}
	return out, true
}

func isNewerVersion(candidate, current string) bool {
	c, ok1 := parseSemverTuple(candidate)
	cur, ok2 := parseSemverTuple(current)
	if !ok1 {
		return false
	}
	if !ok2 {
		return true
	}
	for i := 0; i < 3; i++ {
		if c[i] != cur[i] {
			return c[i] > cur[i]
		}
	}
	return false
}

func resolveLatestSetipVersionViaAPI(ctx context.Context, apiURL, mirror, proxyURL string) (tag, cleanVer string, err error) {
	endpoint := config.ApplyMirror(strings.TrimSpace(apiURL), mirror)
	if err := validateUpgradeScheme(endpoint); err != nil {
		return "", "", err
	}
	client, err := newUpgradeHTTPClient(proxyURL, endpoint, true)
	if err != nil {
		return "", "", err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint, nil)
	if err != nil {
		return "", "", err
	}
	req.Header.Set("User-Agent", "setip/"+Version)
	req.Header.Set("Accept", "application/vnd.github+json")
	resp, err := client.Do(req)
	if err != nil {
		return "", "", fmt.Errorf("检查最新版本失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", "", fmt.Errorf("检查最新版本返回 HTTP %d", resp.StatusCode)
	}
	var payload struct {
		TagName string `json:"tag_name"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 256<<10)).Decode(&payload); err != nil {
		return "", "", fmt.Errorf("解析版本信息失败: %w", err)
	}
	m := semverTagRe.FindStringSubmatch(strings.TrimSpace(payload.TagName))
	if len(m) != 2 {
		return "", "", fmt.Errorf("无法识别版本标签: %q", payload.TagName)
	}
	cleanVer = m[1]
	return "v" + cleanVer, cleanVer, nil
}

func resolveLatestSetipVersion(ctx context.Context, baseURL, proxyURL string) (tag, cleanVer string, err error) {
	base := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if err := validateUpgradeScheme(base); err != nil {
		return "", "", err
	}
	client, err := newUpgradeHTTPClient(proxyURL, base, false)
	if err != nil {
		return "", "", err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodHead, base+"/releases/latest", nil)
	if err != nil {
		return "", "", err
	}
	req.Header.Set("User-Agent", "setip/"+Version)
	resp, err := client.Do(req)
	if err != nil {
		return "", "", fmt.Errorf("检查最新版本失败: %w", err)
	}
	_ = resp.Body.Close()

	// Fallback to GET if server dislikes HEAD on releases/latest
	if resp.StatusCode == http.StatusMethodNotAllowed {
		reqGet, err := http.NewRequestWithContext(reqCtx, http.MethodGet, base+"/releases/latest", nil)
		if err != nil {
			return "", "", err
		}
		reqGet.Header.Set("User-Agent", "setip/"+Version)
		resp, err = client.Do(reqGet)
		if err != nil {
			return "", "", fmt.Errorf("检查最新版本失败: %w", err)
		}
		_ = resp.Body.Close()
	}

	loc := strings.TrimSpace(resp.Header.Get("Location"))
	if loc == "" && resp.StatusCode >= 200 && resp.StatusCode < 300 && resp.Request != nil && resp.Request.URL != nil {
		loc = resp.Request.URL.String()
	}
	if loc == "" {
		return "", "", fmt.Errorf("无法解析最新版本地址 (HTTP %d)", resp.StatusCode)
	}
	resolvedURL, err := resp.Request.URL.Parse(loc)
	if err != nil {
		return "", "", fmt.Errorf("解析版本重定向失败: %w", err)
	}
	if strings.HasPrefix(strings.ToLower(base), "https://") && !strings.EqualFold(resolvedURL.Scheme, "https") {
		return "", "", fmt.Errorf("拒绝非 HTTPS 版本重定向: %s", resolvedURL.String())
	}

	m := semverTagRe.FindStringSubmatch(strings.TrimRight(resolvedURL.Path, "/"))
	if len(m) != 2 {
		return "", "", fmt.Errorf("无法识别版本标签: %s", resolvedURL.Path)
	}
	cleanVer = m[1]
	return "v" + cleanVer, cleanVer, nil
}

func validateUpgradeScheme(rawURL string) error {
	if rawURL == "" {
		return errors.New("更新源地址不能为空")
	}
	low := strings.ToLower(rawURL)
	if strings.HasPrefix(low, "https://") {
		return nil
	}
	// Permit HTTP only when unit tests point upgradeBaseURL at an explicit local test server.
	if strings.HasPrefix(low, "http://127.0.0.1") || strings.HasPrefix(low, "http://[::1]") || strings.HasPrefix(low, "http://localhost") {
		return nil
	}
	return fmt.Errorf("仅允许 HTTPS 更新源: %s", rawURL)
}

func downloadBoundedMemory(ctx context.Context, client *http.Client, rawURL string, maxBytes int64) ([]byte, error) {
	if err := validateUpgradeScheme(rawURL); err != nil {
		return nil, err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "setip/"+Version)
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("下载失败 %s (HTTP %d)", rawURL, resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("下载内容超过体积上限 (%d 字节): %s", maxBytes, rawURL)
	}
	return data, nil
}

func downloadVerifiedAssetToFile(
	ctx context.Context,
	client *http.Client,
	rawURL string,
	expectedSHA256 string,
	maxBytes int64,
	dstFile string,
) error {
	if err := validateUpgradeScheme(rawURL); err != nil {
		return err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "setip/"+Version)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("下载程序失败 (HTTP %d)", resp.StatusCode)
	}

	f, err := os.OpenFile(dstFile, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	closed := false
	defer func() {
		if !closed {
			_ = f.Close()
		}
	}()

	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return err
	}
	if n > maxBytes {
		return fmt.Errorf("下载程序超过大小限制 (%d 字节)", maxBytes)
	}
	if n < 1024 {
		return fmt.Errorf("下载程序体积异常 (%d 字节)", n)
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	closed = true

	actualSHA := hex.EncodeToString(h.Sum(nil))
	if !strings.EqualFold(actualSHA, expectedSHA256) {
		return fmt.Errorf("SHA-256 校验失败: 期望 %s，实际 %s", expectedSHA256, actualSHA)
	}

	hdr := make([]byte, 4)
	rf, err := os.Open(dstFile)
	if err != nil {
		return err
	}
	_, rErr := io.ReadFull(rf, hdr)
	_ = rf.Close()
	if rErr != nil || !bytes.Equal(hdr, []byte{0x7f, 'E', 'L', 'F'}) {
		return errors.New("下载文件不是有效的 Linux ELF 可执行程序")
	}
	return nil
}

func parseChecksumsForAsset(raw []byte, assetName string) (string, error) {
	sc := bufio.NewScanner(bytes.NewReader(raw))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		sum := strings.ToLower(strings.TrimSpace(fields[0]))
		name := strings.TrimPrefix(strings.TrimSpace(fields[1]), "*")
		if name == assetName && len(sum) == 64 {
			if _, err := hex.DecodeString(sum); err == nil {
				return sum, nil
			}
		}
	}
	return "", fmt.Errorf("checksums.txt 中未找到 %s 的有效 SHA-256", assetName)
}

func (a *App) cmdUpgrade(ctx context.Context, args []string) int {
	rc, _ := a.runUpgrade(ctx, args)
	return rc
}

func (a *App) runUpgrade(ctx context.Context, args []string) (int, bool) {
	jsonOut := hasFlag(args, "--json")
	checkOnly := hasFlag(args, "--check")
	force := hasFlag(args, "--force")
	if err := rejectUnknownFlags(args, map[string]bool{
		"--json":  true,
		"--check": true,
		"--force": true,
	}, nil); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}

	if !checkOnly && !upgradeIsRoot() {
		a.failOut(jsonOut, "更新程序需要 root 权限")
		return 1, false
	}

	arch := upgradeGOARCH()
	if arch != "amd64" && arch != "arm64" {
		a.failOut(jsonOut, fmt.Sprintf("不支持的架构: %s（仅支持 amd64/arm64）", arch))
		return 1, false
	}

	proxyURL := ""
	mirrorURL := strings.TrimSpace(os.Getenv("SETIP_MIRROR"))
	if cfg, err := config.Load(a.Paths.ConfigFile); err == nil {
		proxyURL = cfg.General.Proxy
		if mirrorURL == "" {
			mirrorURL = cfg.General.Mirror
		}
	}
	if mirrorURL != "" {
		norm, merr := config.NormalizeMirror(mirrorURL)
		if merr != nil {
			a.failOut(jsonOut, fmt.Sprintf("加速地址无效: %v", merr))
			return 1, false
		}
		mirrorURL = norm
	}

	baseURL := strings.TrimRight(strings.TrimSpace(upgradeBaseURL), "/")
	var tag, latestVer string
	var err error
	if mirrorURL != "" {
		// GitHub proxies like hubproxy follow /releases/latest redirects server-side without returning Location;
		// query GitHub Releases API through mirror first, falling back to direct redirect check.
		tag, latestVer, err = resolveLatestSetipVersionViaAPI(ctx, upgradeAPIURL, mirrorURL, proxyURL)
		if err != nil {
			tag, latestVer, err = resolveLatestSetipVersion(ctx, baseURL, proxyURL)
		}
	} else {
		tag, latestVer, err = resolveLatestSetipVersion(ctx, baseURL, proxyURL)
	}
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}

	updateAvail := isNewerVersion(latestVer, Version)
	if checkOnly {
		if jsonOut {
			a.printJSON(map[string]any{
				"ok":               true,
				"current":          Version,
				"latest":           latestVer,
				"update_available": updateAvail,
				"updated":          false,
				"changed":          false,
			})
		} else if updateAvail {
			fmt.Fprintf(a.stdout(), "发现新版本: v%s -> v%s\n", Version, latestVer)
		} else {
			fmt.Fprintf(a.stdout(), "当前 v%s，最新 v%s（已是最新）\n", Version, latestVer)
		}
		return 0, false
	}

	if !force && !updateAvail {
		if jsonOut {
			a.printJSON(map[string]any{
				"ok":               true,
				"current":          Version,
				"latest":           latestVer,
				"update_available": false,
				"updated":          false,
				"changed":          false,
			})
		} else {
			fmt.Fprintf(a.stdout(), "[OK] 已是最新版本: v%s\n", Version)
		}
		return 0, false
	}

	if strings.TrimSpace(a.Paths.BinPath) == "" {
		a.failOut(jsonOut, "程序安装路径为空")
		return 1, false
	}
	if fi, lErr := os.Lstat(a.Paths.BinPath); lErr == nil && (fi.Mode()&os.ModeSymlink != 0) {
		a.failOut(jsonOut, fmt.Sprintf("拒绝覆盖符号链接: %s", a.Paths.BinPath))
		return 1, false
	}

	lock, err := state.AcquireLock(a.Paths.LockFile, false, 30*time.Second)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}
	defer lock.Release()

	dlClient, err := newUpgradeHTTPClient(proxyURL, baseURL, true)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}

	assetName := "setip-linux-" + arch
	dlBase := fmt.Sprintf("%s/releases/download/%s", baseURL, tag)
	checksumURL := config.ApplyMirror(dlBase+"/checksums.txt", mirrorURL)
	assetURL := config.ApplyMirror(dlBase+"/"+assetName, mirrorURL)

	csRaw, err := downloadBoundedMemory(ctx, dlClient, checksumURL, maxChecksumsBytes)
	if err != nil {
		a.failOut(jsonOut, fmt.Sprintf("下载校验文件失败: %v", err))
		return 1, false
	}
	expectedSHA, err := parseChecksumsForAsset(csRaw, assetName)
	if err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}

	binDir := filepath.Dir(a.Paths.BinPath)
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		a.failOut(jsonOut, fmt.Sprintf("准备安装目录失败: %v", err))
		return 1, false
	}
	tmpPath := filepath.Join(binDir, fmt.Sprintf(".setip.upgrade.%d.tmp", os.Getpid()))
	defer func() { _ = os.Remove(tmpPath) }()

	if err := downloadVerifiedAssetToFile(ctx, dlClient, assetURL, expectedSHA, maxUpgradeBinaryBytes, tmpPath); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}

	if err := verifyUpgradeBinFn(ctx, tmpPath); err != nil {
		a.failOut(jsonOut, err.Error())
		return 1, false
	}

	if err := os.Rename(tmpPath, a.Paths.BinPath); err != nil {
		a.failOut(jsonOut, fmt.Sprintf("替换程序失败: %v", err))
		return 1, false
	}

	if jsonOut {
		a.printJSON(map[string]any{
			"ok":               true,
			"current":          Version,
			"latest":           latestVer,
			"update_available": updateAvail,
			"updated":          true,
			"changed":          true,
		})
	} else {
		fmt.Fprintf(a.stdout(), "[OK] 已更新 setip: v%s -> v%s\n", Version, latestVer)
	}
	return 0, true
}
