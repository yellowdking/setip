package region

import (
	"strings"
	"testing"
)

func TestProvincesOnlyMainland31(t *testing.T) {
	if len(Provinces) != 31 {
		t.Fatalf("expected 31 provinces, got %d", len(Provinces))
	}
	for _, p := range Provinces {
		if p.Num < 1 || p.Num > 31 {
			t.Fatalf("unexpected province Num %d (%s)", p.Num, p.Short)
		}
		if p.Short == "hk" || p.Short == "mo" || p.Short == "tw" {
			t.Fatalf("unexpected non-mainland province %q", p.Short)
		}
		if p.Code == "710000" || p.Code == "810000" || p.Code == "820000" {
			t.Fatalf("unexpected non-mainland code %q", p.Code)
		}
		got, err := ResolveToken(p.Short)
		if err != nil || got != p.Short {
			t.Fatalf("ResolveToken(%q) = (%q, %v), want %q", p.Short, got, err, p.Short)
		}
	}
	for _, okTok := range []string{"china", "全国", "中国大陆"} {
		got, err := ResolveToken(okTok)
		if err != nil || got != "china" {
			t.Fatalf("ResolveToken(%q) = (%q, %v), want china", okTok, got, err)
		}
	}
}

func TestRejectCNAndHKMOTW(t *testing.T) {
	cnCases := []string{"cn", "CN", "中国", "中国含港澳台", "全中国"}
	for _, tok := range cnCases {
		got, err := ResolveToken(tok)
		if err == nil {
			t.Fatalf("expected error for %q, got %q", tok, got)
		}
		if !strings.Contains(err.Error(), "china") {
			t.Fatalf("expected error for %q to suggest china, got %v", tok, err)
		}
	}

	hkmotwCases := []string{"hk", "mo", "tw", "HK", "710000", "810000", "820000", "台湾", "香港", "澳门", "香港特别行政区"}
	for _, tok := range hkmotwCases {
		got, err := ResolveToken(tok)
		if err == nil {
			t.Fatalf("expected error for %q, got %q", tok, got)
		}
		if !strings.Contains(err.Error(), "31 省") {
			t.Fatalf("expected error for %q to mention 31 省, got %v", tok, err)
		}
	}

	for _, numTok := range []string{"32", "33", "34"} {
		if got, err := ResolveToken(numTok); err == nil {
			t.Fatalf("expected error for numeric %q, got %q", numTok, got)
		}
	}
}

func TestRemoteRelPathAndReservedNPMName(t *testing.T) {
	if got := RemoteRelPath("china.txt"); got != "special/china.txt" {
		t.Fatalf("RemoteRelPath(china.txt) = %q", got)
	}
	if got := RemoteRelPath("cn.txt"); got != "" {
		t.Fatalf("expected empty RemoteRelPath(cn.txt), got %q", got)
	}
	if got := RemoteRelPath("CN.txt"); got != "" {
		t.Fatalf("expected empty RemoteRelPath(CN.txt), got %q", got)
	}
	if got := RemoteRelPath("810000.txt"); got != "" {
		t.Fatalf("expected empty RemoteRelPath(810000.txt), got %q", got)
	}
	if got := RemoteRelPath("450000.txt"); got != "cncity/450000.txt" {
		t.Fatalf("RemoteRelPath(450000.txt) = %q", got)
	}
	for _, banned := range []string{"cn", "hk", "mo", "tw", "710000", "810000", "820000"} {
		if !IsReservedNPMName(banned) {
			t.Fatalf("expected removed region %q to be reserved in NPM group names", banned)
		}
	}
	if !IsReservedNPMName("china") || !IsReservedNPMName("allow") || !IsReservedNPMName("cloudflare-realip") || !IsReservedNPMName("gd") {
		t.Fatalf("expected china/allow/cloudflare-realip/gd to remain reserved")
	}
}
