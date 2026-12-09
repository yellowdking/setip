package geoip

import (
	"bufio"
	"fmt"
	"math/bits"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// Span represents an inclusive IPv4 address range [Start, End].
type Span struct {
	Start uint32
	End   uint32
}

const (
	MaxFileBytes         = 1 * 1024 * 1024
	MaxNationalLines     = 25_000
	MaxProvinceLines     = 20_000
	MaxDatasetTotalLines = 160_000
	MinValidCIDRsPerFile = 5

	v4MinValidInt      uint32 = 0x01000000 // 1.0.0.0
	v4MulticastStart   uint32 = 0xE0000000 // 224.0.0.0
)

// All 15 private/reserved/CGNAT/doc/IANA special-purpose IPv4 spans (sorted).
var bogonSpans = []Span{
	{0x0A000000, 0x0AFFFFFF}, // 10.0.0.0/8
	{0x64400000, 0x647FFFFF}, // 100.64.0.0/10
	{0x7F000000, 0x7FFFFFFF}, // 127.0.0.0/8
	{0xA9FE0000, 0xA9FEFFFF}, // 169.254.0.0/16
	{0xAC100000, 0xAC1FFFFF}, // 172.16.0.0/12
	{0xC0000000, 0xC00000FF}, // 192.0.0.0/24
	{0xC0000200, 0xC00002FF}, // 192.0.2.0/24
	{0xC01FC400, 0xC01FC4FF}, // 192.31.196.0/24 (AS112-v4)
	{0xC034C100, 0xC034C1FF}, // 192.52.193.0/24 (AMT)
	{0xC0586300, 0xC05863FF}, // 192.88.99.0/24
	{0xC0A80000, 0xC0A8FFFF}, // 192.168.0.0/16
	{0xC0AF3000, 0xC0AF30FF}, // 192.175.48.0/24 (Direct Delegation AS112)
	{0xC6120000, 0xC613FFFF}, // 198.18.0.0/15
	{0xC6336400, 0xC63364FF}, // 198.51.100.0/24
	{0xCB007100, 0xCB0071FF}, // 203.0.113.0/24
}

// All 8 foreign public DNS canary /24 spans (sorted).
var foreignCanarySpans = []Span{
	{0x01000000, 0x010000FF}, // 1.0.0.0/24
	{0x01010100, 0x010101FF}, // 1.1.1.0/24
	{0x08080400, 0x080804FF}, // 8.8.4.0/24
	{0x08080800, 0x080808FF}, // 8.8.8.0/24
	{0x09090900, 0x090909FF}, // 9.9.9.0/24
	{0x95707000, 0x957070FF}, // 149.112.112.0/24
	{0xD043DC00, 0xD043DCFF}, // 208.67.220.0/24
	{0xD043DE00, 0xD043DEFF}, // 208.67.222.0/24
}

// ParseIPv4Uint32 strictly parses a dotted-quad IPv4 without leading zeros.
func ParseIPv4Uint32(s string) (uint32, error) {
	parts := strings.Split(s, ".")
	if len(parts) != 4 {
		return 0, fmt.Errorf("无效 IPv4: %q", s)
	}
	var acc uint32
	for _, p := range parts {
		if p == "" || (len(p) > 1 && p[0] == '0') {
			return 0, fmt.Errorf("无效 IPv4 段: %q", s)
		}
		v, err := strconv.Atoi(p)
		if err != nil || v < 0 || v > 255 {
			return 0, fmt.Errorf("IPv4 段越界: %q", s)
		}
		acc = (acc << 8) | uint32(v)
	}
	return acc, nil
}

// ParseCIDRSpan strictly parses an IPv4 CIDR (or single IP) into (Span, prefixLen).
func ParseCIDRSpan(s string) (Span, int, error) {
	ipPart := s
	pfx := 32
	if slash := strings.IndexByte(s, '/'); slash >= 0 {
		ipPart = s[:slash]
		pStr := s[slash+1:]
		if pStr == "" || (len(pStr) > 1 && pStr[0] == '0') {
			return Span{}, 0, fmt.Errorf("无效掩码: %q", s)
		}
		v, err := strconv.Atoi(pStr)
		if err != nil || v < 0 || v > 32 {
			return Span{}, 0, fmt.Errorf("掩码越界: %q", s)
		}
		pfx = v
	}
	ipInt, err := ParseIPv4Uint32(ipPart)
	if err != nil {
		return Span{}, 0, err
	}
	if pfx == 0 {
		return Span{0, 0xFFFFFFFF}, 0, nil
	}
	hostMask := uint32((uint64(1) << (32 - pfx)) - 1)
	netStart := ipInt &^ hostMask
	return Span{Start: netStart, End: netStart | hostMask}, pfx, nil
}

func overlapsSorted(s Span, sorted []Span) bool {
	for _, b := range sorted {
		if b.End < s.Start {
			continue
		}
		if b.Start > s.End {
			return false
		}
		return true
	}
	return false
}

// ValidateGeoIPSpan enforces prefix >= /8, global unicast, no bogon, and optional no foreign canary.
func ValidateGeoIPSpan(s Span, pfx int, checkCanary bool) error {
	if pfx == 0 {
		return fmt.Errorf("禁止 /0 全网段")
	}
	if pfx < 8 {
		return fmt.Errorf("禁止小于 /8 的超大网段")
	}
	if s.Start < v4MinValidInt {
		return fmt.Errorf("禁止 0.0.0.0/8 保留段")
	}
	if s.End >= v4MulticastStart {
		return fmt.Errorf("禁止多播/保留地址段 (224.0.0.0/3)")
	}
	if overlapsSorted(s, bogonSpans) {
		return fmt.Errorf("禁止私网/回环/CGNAT/IANA 特殊段")
	}
	if checkCanary && overlapsSorted(s, foreignCanarySpans) {
		return fmt.Errorf("检测到境外公共 DNS 金丝雀投毒段")
	}
	return nil
}

// MergeSpans sorts and merges overlapping or adjacent spans in O(N log N).
func MergeSpans(in []Span) []Span {
	if len(in) == 0 {
		return nil
	}
	cp := make([]Span, len(in))
	copy(cp, in)
	sort.Slice(cp, func(i, j int) bool {
		if cp[i].Start != cp[j].Start {
			return cp[i].Start < cp[j].Start
		}
		return cp[i].End < cp[j].End
	})
	out := make([]Span, 0, len(cp))
	cur := cp[0]
	for _, s := range cp[1:] {
		if uint64(s.Start) <= uint64(cur.End)+1 {
			if s.End > cur.End {
				cur.End = s.End
			}
		} else {
			out = append(out, cur)
			cur = s
		}
	}
	out = append(out, cur)
	return out
}

// CountIPs returns total unique IPv4 addresses across merged spans.
func CountIPs(merged []Span) uint64 {
	var total uint64
	for _, s := range merged {
		total += uint64(s.End) - uint64(s.Start) + 1
	}
	return total
}

// ContainsIP reports whether ip falls inside any sorted merged span (O(log N)).
func ContainsIP(merged []Span, ip uint32) bool {
	idx := sort.Search(len(merged), func(i int) bool {
		return merged[i].End >= ip
	})
	return idx < len(merged) && merged[idx].Start <= ip
}

// IsSubset reports whether every IP in sub is contained in sup (both merged & sorted).
func IsSubset(sub, sup []Span) bool {
	if len(sub) == 0 {
		return true
	}
	if len(sup) == 0 {
		return false
	}
	j := 0
	for _, s := range sub {
		for j < len(sup) && sup[j].End < s.Start {
			j++
		}
		if j >= len(sup) || sup[j].Start > s.Start || sup[j].End < s.End {
			return false
		}
	}
	return true
}

// OverlapsAny reports whether two sorted merged span slices share any IP (O(N + M)).
func OverlapsAny(a, b []Span) bool {
	i, j := 0, 0
	for i < len(a) && j < len(b) {
		if a[i].End < b[j].Start {
			i++
		} else if b[j].End < a[i].Start {
			j++
		} else {
			return true
		}
	}
	return false
}

// SpansToCIDRs converts merged spans into canonical minimal IPv4 CIDR strings (prefix >= /8).
func SpansToCIDRs(merged []Span) []string {
	var out []string
	for _, s := range merged {
		cur := uint64(s.Start)
		end := uint64(s.End)
		for cur <= end {
			maxAlign := 32
			if cur > 0 {
				maxAlign = bits.TrailingZeros32(uint32(cur))
			}
			if maxAlign > 24 {
				maxAlign = 24 // keep prefix >= /8
			}
			rem := end - cur + 1
			maxLen := 63 - bits.LeadingZeros64(rem)
			shift := maxAlign
			if maxLen < shift {
				shift = maxLen
			}
			pfx := 32 - shift
			out = append(out, fmt.Sprintf("%d.%d.%d.%d/%d",
				(cur>>24)&0xff, (cur>>16)&0xff, (cur>>8)&0xff, cur&0xff, pfx))
			cur += uint64(1) << shift
		}
	}
	return out
}

// LoadCIDRFile parses and validates a local GeoIP .txt file into merged spans + valid line count.
func LoadCIDRFile(path string, checkCanary bool) ([]Span, int, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return nil, 0, err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return nil, 0, fmt.Errorf("名单文件不能为符号链接或非常规文件: %s", path)
	}
	if fi.Size() > MaxFileBytes {
		return nil, 0, fmt.Errorf("名单文件 %s 体积超限 (%d > %d)", filepath.Base(path), fi.Size(), MaxFileBytes)
	}
	base := filepath.Base(path)
	maxLines := MaxNationalLines
	if len(base) == 10 && strings.HasSuffix(base, ".txt") {
		if _, err := strconv.Atoi(base[:6]); err == nil {
			maxLines = MaxProvinceLines
		}
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, 0, err
	}
	defer f.Close()

	var rawSpans []Span
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 512*1024)
	lineno := 0
	for sc.Scan() {
		lineno++
		if lineno > maxLines {
			return nil, 0, fmt.Errorf("名单文件 %s 行数超限 (>%d)", base, maxLines)
		}
		line := sc.Text()
		if lineno == 1 {
			line = strings.TrimPrefix(line, "\ufeff")
		}
		if idx := strings.IndexByte(line, '#'); idx >= 0 {
			line = line[:idx]
		}
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if strings.ContainsAny(line, "<>:") {
			return nil, 0, fmt.Errorf("名单文件 %s 第 %d 行包含非法字符: %q", base, lineno, line)
		}
		sp, pfx, err := ParseCIDRSpan(line)
		if err != nil {
			return nil, 0, fmt.Errorf("名单文件 %s 第 %d 行无效: %w", base, lineno, err)
		}
		if err := ValidateGeoIPSpan(sp, pfx, checkCanary); err != nil {
			return nil, 0, fmt.Errorf("名单文件 %s 第 %d 行非法 (%w): %s", base, lineno, err, line)
		}
		rawSpans = append(rawSpans, sp)
	}
	if err := sc.Err(); err != nil {
		return nil, 0, err
	}
	if len(rawSpans) < MinValidCIDRsPerFile {
		return nil, 0, fmt.Errorf("名单文件 %s 有效网段数过少 (%d < %d)", base, len(rawSpans), MinValidCIDRsPerFile)
	}
	return MergeSpans(rawSpans), len(rawSpans), nil
}
