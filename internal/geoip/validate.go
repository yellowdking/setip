package geoip

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/yellowdking/setip/internal/region"
)

const (
	MaxNationalExpandRatio = 0.45
	MaxProvinceExpandRatio = 0.60
	MaxNationalShrinkRatio = 0.30
	MaxProvinceShrinkRatio = 0.50
)

// ValidateOptions controls client-side GeoIP dataset verification policies.
type ValidateOptions struct {
	PrevCacheDir   string
	AllowExpansion bool
	AllowShrink    bool
}

// ValidateDatasetDir enforces file/line/bogon/canary limits, subset & disjoint-province invariants,
// and anti-shrink/anti-expansion delta checks against PrevCacheDir.
// Returns a deterministic SHA-256 fingerprint over all validated files.
func ValidateDatasetDir(dir string, reqFiles []string, opts ValidateOptions) (string, error) {
	seen := map[string]bool{}
	var targets []string
	for _, rf := range reqFiles {
		if !seen[rf] {
			seen[rf] = true
			targets = append(targets, rf)
		}
	}
	if entries, err := os.ReadDir(dir); err == nil {
		for _, e := range entries {
			name := e.Name()
			if !e.IsDir() && !seen[name] && region.RemoteRelPath(name) != "" {
				seen[name] = true
				targets = append(targets, name)
			}
		}
	}
	sort.Strings(targets)

	loaded := make(map[string][]Span, len(targets))
	totalLines := 0
	hasher := sha256.New()

	for _, fname := range targets {
		full := filepath.Join(dir, fname)
		if !fileIsRegular(full) {
			return "", fmt.Errorf("缺少必需名单文件或路径非普通文件: %s", fname)
		}
		rawBytes, err := os.ReadFile(full)
		if err != nil {
			return "", fmt.Errorf("读取名单文件 %s 失败: %w", fname, err)
		}
		spans, lines, err := LoadCIDRFile(full, true)
		if err != nil {
			return "", err
		}
		totalLines += lines
		if totalLines > MaxDatasetTotalLines {
			return "", fmt.Errorf("GeoIP 名单总行数超限 (%d > %d)", totalLines, MaxDatasetTotalLines)
		}
		fsum := sha256.Sum256(rawBytes)
		hasher.Write([]byte(fname))
		hasher.Write([]byte{':'})
		hasher.Write([]byte(hex.EncodeToString(fsum[:])))
		hasher.Write([]byte{'\n'})
		loaded[fname] = spans
	}

	// Cross-file subset & pairwise disjoint-province invariants
	chinaSpans, hasChina := loaded["china.txt"]
	cnSpans, hasCN := loaded["cn.txt"]
	if hasChina && hasCN && !IsSubset(cnSpans, chinaSpans) {
		return "", fmt.Errorf("GeoIP 不变量校验失败: cn.txt 存在超出 china.txt 的网段")
	}

	var seenProvSpans []Span
	for _, p := range region.Provinces {
		fname := p.Code + ".txt"
		pSpans, ok := loaded[fname]
		if !ok {
			continue
		}
		if !region.HKMOTWCodes[p.Code] {
			if hasChina && !IsSubset(pSpans, chinaSpans) {
				return "", fmt.Errorf("GeoIP 不变量校验失败: %s (%s) 存在超出 china.txt 的网段", fname, p.Short)
			}
			if hasCN && !IsSubset(pSpans, cnSpans) {
				return "", fmt.Errorf("GeoIP 不变量校验失败: %s (%s) 存在超出 cn.txt 的网段", fname, p.Short)
			}
		}
		if OverlapsAny(pSpans, seenProvSpans) {
			return "", fmt.Errorf("GeoIP 不变量校验失败: %s (%s) 与其他省份存在网段重叠", fname, p.Short)
		}
		seenProvSpans = MergeSpans(append(seenProvSpans, pSpans...))
	}

	// Anti-expansion & anti-shrink delta guards against previous cache (fail-closed)
	if opts.PrevCacheDir != "" && (!opts.AllowExpansion || !opts.AllowShrink) {
		prevHasData := dirHasExistingGeoIP(opts.PrevCacheDir)
		for _, fname := range targets {
			newSpans := loaded[fname]
			prevP := filepath.Join(opts.PrevCacheDir, fname)
			if !fileIsRegular(prevP) {
				if prevHasData && (fname == "china.txt" || fname == "cn.txt") {
					return "", fmt.Errorf("本地缓存缺少基线文件 %s，无法建立防暴增/防骤降基线（如确认重初始化请清空缓存目录后重试）", fname)
				}
				continue
			}
			prevSpans, _, err := LoadCIDRFile(prevP, true)
			if err != nil {
				return "", fmt.Errorf("本地缓存文件 %s 已损坏，无法建立防暴增/防骤降基线: %w", fname, err)
			}
			prevIPs := CountIPs(prevSpans)
			if prevIPs < 4096 {
				continue
			}
			newIPs := CountIPs(newSpans)
			isNat := fname == "china.txt" || fname == "cn.txt" || strings.EqualFold(fname, "cn.txt")
			if !opts.AllowExpansion {
				maxGrow := MaxProvinceExpandRatio
				if isNat {
					maxGrow = MaxNationalExpandRatio
				}
				if float64(newIPs) > float64(prevIPs)*(1.0+maxGrow) {
					return "", fmt.Errorf("名单 %s IP 总量异常暴增 (+%.1f%% > %.0f%%)，如确认为合法再分配请传 --allow-expansion",
						fname, (float64(newIPs)/float64(prevIPs)-1.0)*100, maxGrow*100)
				}
			}
			if !opts.AllowShrink {
				maxDrop := MaxProvinceShrinkRatio
				if isNat {
					maxDrop = MaxNationalShrinkRatio
				}
				if float64(newIPs) < float64(prevIPs)*(1.0-maxDrop) {
					return "", fmt.Errorf("名单 %s IP 总量异常骤降 (-%.1f%% > %.0f%%)，如确认为合法再分配请传 --allow-shrink",
						fname, (1.0-float64(newIPs)/float64(prevIPs))*100, maxDrop*100)
				}
			}
		}
	}

	return hex.EncodeToString(hasher.Sum(nil)), nil
}

func fileIsRegular(path string) bool {
	fi, err := os.Lstat(path)
	return err == nil && fi.Mode().IsRegular() && fi.Mode()&os.ModeSymlink == 0
}

func dirHasExistingGeoIP(dir string) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, e := range entries {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".txt") {
			return true
		}
	}
	return false
}
