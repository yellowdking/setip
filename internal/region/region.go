package region

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// Province describes a Chinese provincial-level division.
type Province struct {
	Num   int
	Code  string
	Name  string
	Short string
}

// Provinces is the canonical ordered list of all 34 provincial divisions (matching GB/T 2260).
var Provinces = []Province{
	{1, "110000", "北京", "bj"},
	{2, "120000", "天津", "tj"},
	{3, "130000", "河北", "he"},
	{4, "140000", "山西", "sx"},
	{5, "150000", "内蒙古", "nm"},
	{6, "210000", "辽宁", "ln"},
	{7, "220000", "吉林", "jl"},
	{8, "230000", "黑龙江", "hl"},
	{9, "310000", "上海", "sh"},
	{10, "320000", "江苏", "js"},
	{11, "330000", "浙江", "zj"},
	{12, "340000", "安徽", "ah"},
	{13, "350000", "福建", "fj"},
	{14, "360000", "江西", "jx"},
	{15, "370000", "山东", "sd"},
	{16, "410000", "河南", "ha"},
	{17, "420000", "湖北", "hb"},
	{18, "430000", "湖南", "hn"},
	{19, "440000", "广东", "gd"},
	{20, "450000", "广西", "gx"},
	{21, "460000", "海南", "hi"},
	{22, "500000", "重庆", "cq"},
	{23, "510000", "四川", "sc"},
	{24, "520000", "贵州", "gz"},
	{25, "530000", "云南", "yn"},
	{26, "540000", "西藏", "xz"},
	{27, "610000", "陕西", "sn"},
	{28, "620000", "甘肃", "gs"},
	{29, "630000", "青海", "qh"},
	{30, "640000", "宁夏", "nx"},
	{31, "650000", "新疆", "xj"},
	{32, "710000", "台湾", "tw"},
	{33, "810000", "香港", "hk"},
	{34, "820000", "澳门", "mo"},
}

// HKMOTWCodes contains Taiwan, Hong Kong, and Macau 6-digit codes.
var HKMOTWCodes = map[string]bool{
	"710000": true,
	"810000": true,
	"820000": true,
}

var (
	ShortToCode = map[string]string{}
	CodeToShort = map[string]string{}
	ShortToName = map[string]string{}
	NameToShort = map[string]string{}
	NumToShort  = map[int]string{}
)

var provinceSuffixes = []string{
	"维吾尔自治区",
	"壮族自治区",
	"回族自治区",
	"特别行政区",
	"自治区",
	"省",
	"市",
}

func init() {
	for _, p := range Provinces {
		ShortToCode[p.Short] = p.Code
		CodeToShort[p.Code] = p.Short
		ShortToName[p.Short] = p.Name
		NameToShort[p.Name] = p.Short
		NumToShort[p.Num] = p.Short
	}
	ShortToCode["china"] = "china"
	ShortToName["china"] = "中国大陆"
	ShortToCode["cn"] = "cn"
	ShortToName["cn"] = "中国含港澳台"

	NameToShort["中国大陆"] = "china"
	NameToShort["中国内地"] = "china"
	NameToShort["内地"] = "china"
	NameToShort["大陆"] = "china"
	NameToShort["全国"] = "china"
	NameToShort["中国含港澳台"] = "cn"
	NameToShort["全中国"] = "cn"
	NameToShort["中国"] = "cn"
}

// IsReservedNPMName reports whether name collides with built-in region or special NPM conf stems.
func IsReservedNPMName(name string) bool {
	low := strings.ToLower(strings.TrimSpace(name))
	switch low {
	case "china", "cn", "allow", "cloudflare-realip":
		return true
	}
	if _, ok := ShortToCode[low]; ok {
		return true
	}
	if _, ok := CodeToShort[low]; ok {
		return true
	}
	return false
}

// ResolveToken normalizes a province short code, 6-digit code, index (1-34), Chinese name, or china/cn.
func ResolveToken(tok string) (string, error) {
	t := strings.TrimSpace(tok)
	if t == "" {
		return "", fmt.Errorf("未知的地区代码: %q", tok)
	}
	tl := strings.ToLower(t)
	if _, ok := ShortToCode[tl]; ok {
		return tl, nil
	}
	if n, err := strconv.Atoi(tl); err == nil && n >= 1 && n <= 34 {
		if s, ok := NumToShort[n]; ok {
			return s, nil
		}
	}
	if s, ok := CodeToShort[tl]; ok {
		return s, nil
	}
	if s, ok := NameToShort[t]; ok {
		return s, nil
	}
	stripped := t
	for _, suf := range provinceSuffixes {
		if strings.HasSuffix(stripped, suf) {
			stripped = strings.TrimSuffix(stripped, suf)
			break
		}
	}
	if stripped != "" {
		if s, ok := NameToShort[stripped]; ok {
			return s, nil
		}
	}
	return "", fmt.Errorf("未知的地区代码: %q", tok)
}

// ParseList splits a comma/space/Chinese-punctuation-separated region list and returns deduplicated short codes.
func ParseList(raw string) ([]string, error) {
	replacer := strings.NewReplacer(",", " ", "，", " ", "、", " ", ";", " ", "；", " ", "+", " ")
	fields := strings.Fields(replacer.Replace(raw))
	if len(fields) == 0 {
		return nil, fmt.Errorf("地区列表不能为空")
	}
	seen := make(map[string]bool, len(fields))
	out := make([]string, 0, len(fields))
	for _, f := range fields {
		s, err := ResolveToken(f)
		if err != nil {
			return nil, err
		}
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out, nil
}

// EqualSets reports whether two region slices represent the same set (order-independent).
func EqualSets(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	sa := append([]string(nil), a...)
	sb := append([]string(nil), b...)
	sort.Strings(sa)
	sort.Strings(sb)
	for i := range sa {
		if sa[i] != sb[i] {
			return false
		}
	}
	return true
}

// FormatDisplay formats short codes as "广西(gx)+广东(gd)".
func FormatDisplay(shorts []string) string {
	parts := make([]string, 0, len(shorts))
	for _, s := range shorts {
		if name, ok := ShortToName[s]; ok {
			parts = append(parts, fmt.Sprintf("%s(%s)", name, s))
		} else {
			parts = append(parts, s)
		}
	}
	return strings.Join(parts, "+")
}

// FileKeyForShort returns the local cache filename (e.g. "450000.txt", "china.txt", "cn.txt").
func FileKeyForShort(short string) (string, error) {
	code, ok := ShortToCode[short]
	if !ok {
		return "", fmt.Errorf("未知地区简码: %q", short)
	}
	return code + ".txt", nil
}

// ManifestRelPath maps a local cache filename to its manifest.json relative key.
func ManifestRelPath(localName string) string {
	switch localName {
	case "china.txt":
		return "special/china.txt"
	case "cn.txt", "CN.txt":
		return "country/CN.txt"
	}
	if len(localName) == 10 && strings.HasSuffix(localName, ".txt") {
		code := localName[:6]
		if _, ok := CodeToShort[code]; ok {
			return "cncity/" + localName
		}
	}
	return ""
}
