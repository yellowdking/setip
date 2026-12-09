package geoip

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/yellowdking/setip/internal/region"
)

// BuiltinDataPubKeyHex is the pinned repository Ed25519 public key for ip-data manifest verification.
const BuiltinDataPubKeyHex = "4f71fe53510731f4ff8efb9ab40c843b3fa25c1aea6d756f57f7e211f8d47863"

const (
	MaxManifestBytes       = 512 * 1024
	MaxManifestAgeDays     = 90
	MaxNationalExpandRatio = 0.45
	MaxProvinceExpandRatio = 0.60
	MaxNationalShrinkRatio = 0.30
	MaxProvinceShrinkRatio = 0.50
)

// ManifestFileEntry holds per-file integrity metadata inside manifest.json.
type ManifestFileEntry struct {
	CIDRs  int    `json:"cidrs"`
	IPs    uint64 `json:"ips"`
	Bytes  int64  `json:"bytes"`
	SHA256 string `json:"sha256"`
}

// Manifest mirrors scripts/sync_ip_data.py schema_version 2.
type Manifest struct {
	SchemaVersion     int                          `json:"schema_version"`
	GeneratedAt       string                       `json:"generated_at"`
	DisjointProvinces bool                         `json:"disjoint_provinces"`
	TotalFiles        int                          `json:"total_files"`
	Files             map[string]ManifestFileEntry `json:"files"`
}

// ValidateOptions controls dataset verification policies.
type ValidateOptions struct {
	RequireSig          bool
	PubKeyHex           string
	PrevCacheDir        string
	PrevAppliedDataTS   string
	AllowExpansion      bool
	AllowShrink         bool
	AllowStaleManifest  bool
	RequireDisjointProv bool
}

// ParseKeyBytes decodes a hex or base64 key/signature of exact byte length.
func ParseKeyBytes(raw string, expectedLen int) ([]byte, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, fmt.Errorf("密钥/签名为空")
	}
	if len(s) == expectedLen*2 {
		if b, err := hex.DecodeString(s); err == nil && len(b) == expectedLen {
			return b, nil
		}
	}
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return nil, fmt.Errorf("编码无效: %w", err)
	}
	if len(b) != expectedLen {
		return nil, fmt.Errorf("长度不匹配: 期望 %d 字节，实际 %d", expectedLen, len(b))
	}
	return b, nil
}

// VerifyEd25519 verifies a signature over msg using stdlib crypto/ed25519 (rejects identity/small-order keys).
func VerifyEd25519(pub, msg, sig []byte) bool {
	if len(pub) != ed25519.PublicKeySize || len(sig) != ed25519.SignatureSize {
		return false
	}
	// Reject all-zero or canonical identity point (0x01, 0x00...)
	allZero := true
	for _, b := range pub {
		if b != 0 {
			allZero = false
			break
		}
	}
	if allZero {
		return false
	}
	return ed25519.Verify(ed25519.PublicKey(pub), msg, sig)
}

// ValidateDatasetDir performs full fail-closed cryptographic, completeness, invariant, and delta validation.
// Returns the verified manifest generated_at timestamp (empty if unsigned mode had no manifest).
func ValidateDatasetDir(dir string, reqFiles []string, opts ValidateOptions) (string, error) {
	pubHex := opts.PubKeyHex
	if pubHex == "" {
		pubHex = BuiltinDataPubKeyHex
	}
	pubBytes, err := ParseKeyBytes(pubHex, ed25519.PublicKeySize)
	if err != nil {
		return "", fmt.Errorf("内置公钥无效: %w", err)
	}

	mfPath := filepath.Join(dir, "manifest.json")
	sigPath := filepath.Join(dir, "manifest.json.sig")

	var mf *Manifest
	var mfTS time.Time
	hasMF := fileIsRegular(mfPath)
	hasSig := fileIsRegular(sigPath)

	if hasMF {
		mfBytes, err := os.ReadFile(mfPath)
		if err != nil {
			return "", fmt.Errorf("读取 manifest.json 失败: %w", err)
		}
		if len(mfBytes) > MaxManifestBytes {
			return "", fmt.Errorf("manifest.json 体积超限")
		}
		if hasSig || opts.RequireSig {
			if !hasSig {
				return "", fmt.Errorf("缺少 manifest.json.sig 签名文件")
			}
			sigRaw, err := os.ReadFile(sigPath)
			if err != nil {
				return "", fmt.Errorf("读取 manifest.json.sig 失败: %w", err)
			}
			sigBytes, err := ParseKeyBytes(string(sigRaw), ed25519.SignatureSize)
			if err != nil {
				return "", fmt.Errorf("签名格式无效: %w", err)
			}
			if !VerifyEd25519(pubBytes, mfBytes, sigBytes) {
				return "", fmt.Errorf("GeoIP 清单 Ed25519 签名校验失败（疑似数据源被篡改）")
			}
		}
		var parsed Manifest
		if err := json.Unmarshal(mfBytes, &parsed); err != nil {
			return "", fmt.Errorf("manifest.json 解析失败: %w", err)
		}
		if len(parsed.Files) == 0 {
			return "", fmt.Errorf("manifest.json 缺少有效的 files 条目")
		}
		if parsed.SchemaVersion != 2 {
			return "", fmt.Errorf("manifest.json schema_version 不支持 (%d，期望 2)", parsed.SchemaVersion)
		}
		if parsed.TotalFiles <= 0 || parsed.TotalFiles != len(parsed.Files) {
			return "", fmt.Errorf("manifest.json total_files (%d) 无效或与 files 数量 (%d) 不一致", parsed.TotalFiles, len(parsed.Files))
		}
		if parsed.GeneratedAt != "" || opts.RequireSig {
			ts, err := time.Parse(time.RFC3339, strings.TrimSpace(parsed.GeneratedAt))
			if err != nil {
				return "", fmt.Errorf("manifest.json generated_at 无效: %w", err)
			}
			now := time.Now().UTC()
			if ts.After(now.Add(24 * time.Hour)) {
				return "", fmt.Errorf("manifest.json generated_at 指向未来时间: %s", parsed.GeneratedAt)
			}
			if !opts.AllowStaleManifest && now.Sub(ts) > time.Duration(MaxManifestAgeDays)*24*time.Hour {
				return "", fmt.Errorf("manifest.json 已过期超过 %d 天，拒绝重放旧快照", MaxManifestAgeDays)
			}
			mfTS = ts
		}
		mf = &parsed
		if mf.DisjointProvinces || opts.RequireSig {
			opts.RequireDisjointProv = true
		}
	} else if opts.RequireSig {
		return "", fmt.Errorf("严格验签模式要求提供 manifest.json 与 manifest.json.sig")
	}

	// Anti-rollback baseline check (fail-closed on corrupted baseline or deleted prev manifest)
	if mf != nil && !mfTS.IsZero() {
		if opts.PrevAppliedDataTS != "" {
			prevTS, err := time.Parse(time.RFC3339, strings.TrimSpace(opts.PrevAppliedDataTS))
			if err != nil {
				return "", fmt.Errorf("本地防回滚基线 applied_data_ts 格式无效 (%q): %w", opts.PrevAppliedDataTS, err)
			}
			if mfTS.Before(prevTS) {
				return "", fmt.Errorf("manifest.json (%s) 早于本地已应用基线 (%s)，拒绝重放回滚",
					mf.GeneratedAt, opts.PrevAppliedDataTS)
			}
		} else if opts.PrevCacheDir != "" {
			prevMFPath := filepath.Join(opts.PrevCacheDir, "manifest.json")
			if fileIsRegular(prevMFPath) {
				prevBytes, err := os.ReadFile(prevMFPath)
				if err != nil {
					return "", fmt.Errorf("读取旧缓存 manifest.json 失败: %w", err)
				}
				if opts.RequireSig {
					prevSigRaw, err := os.ReadFile(filepath.Join(opts.PrevCacheDir, "manifest.json.sig"))
					if err != nil {
						return "", fmt.Errorf("旧缓存缺少 manifest.json.sig，无法建立防回滚基线")
					}
					prevSig, err := ParseKeyBytes(string(prevSigRaw), ed25519.SignatureSize)
					if err != nil || !VerifyEd25519(pubBytes, prevBytes, prevSig) {
						return "", fmt.Errorf("旧缓存 manifest.json 签名无效，无法建立防回滚基线")
					}
				}
				var prevMF Manifest
				if err := json.Unmarshal(prevBytes, &prevMF); err != nil {
					if opts.RequireSig {
						return "", fmt.Errorf("旧缓存 manifest.json 解析失败: %w", err)
					}
				} else {
					if opts.RequireSig && prevMF.SchemaVersion != 2 {
						return "", fmt.Errorf("旧缓存 manifest.json schema_version 不支持 (%d)", prevMF.SchemaVersion)
					}
					if strings.TrimSpace(prevMF.GeneratedAt) == "" {
						if opts.RequireSig {
							return "", fmt.Errorf("旧缓存 manifest.json 缺少 generated_at，无法建立防回滚基线")
						}
					} else if prevTS, err := time.Parse(time.RFC3339, strings.TrimSpace(prevMF.GeneratedAt)); err == nil {
						if mfTS.Before(prevTS) {
							return "", fmt.Errorf("manifest.json (%s) 早于本地缓存版本 (%s)，拒绝重放回滚",
								mf.GeneratedAt, prevMF.GeneratedAt)
						}
					} else if opts.RequireSig {
						return "", fmt.Errorf("旧缓存 manifest.json generated_at 无效: %w", err)
					}
				}
			} else if opts.RequireSig && dirHasExistingGeoIP(opts.PrevCacheDir) {
				return "", fmt.Errorf("本地缓存缺少 manifest.json，无法建立防回滚基线（如确认可丢弃旧缓存，请清空缓存目录后重试）")
			}
		}
	}

	// Collect all target files (required + any GeoIP .txt present in dir)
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
			if !e.IsDir() && !seen[name] && region.ManifestRelPath(name) != "" {
				seen[name] = true
				targets = append(targets, name)
			}
		}
	}

	loaded := make(map[string][]Span, len(targets))
	totalLines := 0
	for _, fname := range targets {
		full := filepath.Join(dir, fname)
		if !fileIsRegular(full) {
			return "", fmt.Errorf("缺少必需名单文件: %s", fname)
		}
		if mf != nil {
			relKey := region.ManifestRelPath(fname)
			if relKey != "" {
				entry, ok := mf.Files[relKey]
				if !ok {
					return "", fmt.Errorf("manifest.json 缺少必需文件条目: %s", relKey)
				}
				expHex := strings.ToLower(strings.TrimSpace(entry.SHA256))
				if len(expHex) != 64 {
					return "", fmt.Errorf("manifest.json 缺少有效 sha256 (%s)", relKey)
				}
				rawB, err := os.ReadFile(full)
				if err != nil {
					return "", err
				}
				sum := sha256.Sum256(rawB)
				if hex.EncodeToString(sum[:]) != expHex {
					return "", fmt.Errorf("名单文件 %s SHA-256 与 manifest.json 不一致", fname)
				}
				if entry.Bytes <= 0 || int64(len(rawB)) != entry.Bytes {
					return "", fmt.Errorf("名单文件 %s 字节数 (%d) 与 manifest.json (%d) 不一致", fname, len(rawB), entry.Bytes)
				}
			}
		}
		spans, lines, err := LoadCIDRFile(full, true)
		if err != nil {
			return "", err
		}
		if mf != nil {
			if relKey := region.ManifestRelPath(fname); relKey != "" {
				entry := mf.Files[relKey]
				if entry.CIDRs <= 0 {
					return "", fmt.Errorf("manifest.json %s cidrs 字段无效 (%d)", relKey, entry.CIDRs)
				}
				if entry.IPs == 0 || CountIPs(spans) != entry.IPs {
					return "", fmt.Errorf("名单文件 %s IP 总数 (%d) 与 manifest.json (%d) 不一致", fname, CountIPs(spans), entry.IPs)
				}
			}
		}
		totalLines += lines
		if totalLines > MaxDatasetTotalLines {
			return "", fmt.Errorf("GeoIP 名单总行数超限 (%d > %d)", totalLines, MaxDatasetTotalLines)
		}
		loaded[fname] = spans
	}

	// Cross-file subset & pairwise disjointness invariants
	chinaSpans, hasChina := loaded["china.txt"]
	cnSpans, hasCN := loaded["cn.txt"]
	if hasChina && hasCN && !IsSubset(chinaSpans, cnSpans) {
		return "", fmt.Errorf("GeoIP 不变量校验失败: china.txt 存在超出 cn.txt 的网段")
	}
	var seenProvSpans []Span
	for _, p := range region.Provinces {
		fname := p.Code + ".txt"
		pSpans, ok := loaded[fname]
		if !ok {
			continue
		}
		if hasCN && !IsSubset(pSpans, cnSpans) {
			return "", fmt.Errorf("GeoIP 不变量校验失败: %s (%s) 存在超出 cn.txt 的网段", fname, p.Short)
		}
		if !region.HKMOTWCodes[p.Code] && hasChina && !IsSubset(pSpans, chinaSpans) {
			return "", fmt.Errorf("GeoIP 不变量校验失败: %s (%s) 存在超出 china.txt 的网段", fname, p.Short)
		}
		if opts.RequireDisjointProv {
			if OverlapsAny(pSpans, seenProvSpans) {
				return "", fmt.Errorf("GeoIP 不变量校验失败: %s (%s) 与其他省份存在网段重叠", fname, p.Short)
			}
			seenProvSpans = MergeSpans(append(seenProvSpans, pSpans...))
		}
	}

	// Anti-expansion & anti-shrink delta guards against previous cache
	if opts.PrevCacheDir != "" && (!opts.AllowExpansion || !opts.AllowShrink) {
		prevHasData := dirHasExistingGeoIP(opts.PrevCacheDir)
		for fname, newSpans := range loaded {
			prevP := filepath.Join(opts.PrevCacheDir, fname)
			if !fileIsRegular(prevP) {
				// Fail closed if prev cache already had data and a critical national baseline file was deleted
				if prevHasData && opts.RequireSig && (fname == "china.txt" || fname == "cn.txt") {
					return "", fmt.Errorf("本地缓存缺少基线文件 %s，无法建立防暴增/防骤降基线（如确认为全新初始化请清空缓存目录后重试）", fname)
				}
				continue
			}
			prevSpans, _, err := LoadCIDRFile(prevP, true)
			if err != nil {
				if opts.RequireSig {
					return "", fmt.Errorf("本地缓存文件 %s 已损坏，无法建立防暴增/防骤降基线: %w", fname, err)
				}
				continue
			}
			prevIPs := CountIPs(prevSpans)
			if prevIPs < 4096 {
				continue
			}
			newIPs := CountIPs(newSpans)
			isNat := fname == "china.txt" || fname == "cn.txt" || fname == "CN.txt"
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

	if mf != nil {
		return mf.GeneratedAt, nil
	}
	return "", nil
}

func fileIsRegular(path string) bool {
	fi, err := os.Lstat(path)
	return err == nil && fi.Mode().IsRegular() && fi.Mode()&os.ModeSymlink == 0
}

func dirHasExistingGeoIP(dir string) bool {
	return fileIsRegular(filepath.Join(dir, "manifest.json.sig")) ||
		fileIsRegular(filepath.Join(dir, "china.txt")) ||
		fileIsRegular(filepath.Join(dir, "cn.txt"))
}
