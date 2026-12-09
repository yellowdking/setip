package geoip

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/yellowdking/setip/internal/region"
)

func TestLoadCIDRFileRejectsBogonsCanariesAndLeadingZeros(t *testing.T) {
	badLines := []string{
		"10.0.0.0/8",       // RFC 1918
		"172.0.0.0/11",     // spans 172.16.0.0/12
		"192.31.196.0/24",  // AS112-v4
		"192.52.193.0/24",  // AMT
		"192.175.48.0/24",  // Direct Delegation AS112
		"8.8.8.0/24",       // canary
		"149.112.112.0/24", // Quad9 canary
		"208.67.220.0/24",  // OpenDNS canary
		"01.2.3.4/24",      // leading zero
		"1.0.0.0/7",        // oversized prefix < /8
	}
	validBase := "114.114.114.0/24\n114.114.115.0/24\n114.114.116.0/24\n114.114.117.0/24\n114.114.118.0/24\n"

	for _, bad := range badLines {
		f := filepath.Join(t.TempDir(), "test.txt")
		if err := os.WriteFile(f, []byte(validBase+bad+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, _, err := LoadCIDRFile(f, true); err == nil {
			t.Errorf("expected LoadCIDRFile to reject %q", bad)
		}
	}
}

func makeSignedDataset(t *testing.T, priv ed25519.PrivateKey, genAt string, files map[string]string, disjoint bool) string {
	t.Helper()
	dir := t.TempDir()
	entries := map[string]ManifestFileEntry{}
	for rel, content := range files {
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256([]byte(content))
		spans, _, err := LoadCIDRFile(full, false)
		if err != nil {
			t.Fatalf("bad fixture %s: %v", rel, err)
		}
		entries[region.ManifestRelPath(rel)] = ManifestFileEntry{
			CIDRs:  len(spans),
			IPs:    CountIPs(spans),
			Bytes:  int64(len(content)),
			SHA256: hex.EncodeToString(sum[:]),
		}
	}
	mf := Manifest{
		SchemaVersion:     2,
		GeneratedAt:       genAt,
		DisjointProvinces: disjoint,
		TotalFiles:        len(entries),
		Files:             entries,
	}
	mfBytes, err := json.MarshalIndent(mf, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "manifest.json"), mfBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	sig := ed25519.Sign(priv, mfBytes)
	if err := os.WriteFile(filepath.Join(dir, "manifest.json.sig"), []byte(hex.EncodeToString(sig)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func sampleLines(baseOctet int, count int) string {
	var b strings.Builder
	for i := 0; i < count; i++ {
		b.WriteString("114.")
		b.WriteString(itoa(baseOctet))
		b.WriteString(".")
		b.WriteString(itoa(i + 1))
		b.WriteString(".0/24\n")
	}
	return b.String()
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var buf [12]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	return string(buf[i:])
}

func TestSignedManifestAntiRollbackAntiShrinkAndTamper(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pubHex := hex.EncodeToString(pub)
	now := time.Now().UTC()
	ts1 := now.Add(-2 * time.Hour).Format(time.RFC3339)
	ts2 := now.Add(-1 * time.Hour).Format(time.RFC3339)

	gx1 := sampleLines(10, 10)
	gd1 := sampleLines(20, 10)
	china1 := gx1 + gd1
	files1 := map[string]string{
		"china.txt":  china1,
		"cn.txt":     china1,
		"450000.txt": gx1,
		"440000.txt": gd1,
	}
	dir1 := makeSignedDataset(t, priv, ts1, files1, true)
	req := []string{"china.txt", "cn.txt", "450000.txt", "440000.txt"}

	// 1. Valid signed dataset passes
	gotTS, err := ValidateDatasetDir(dir1, req, ValidateOptions{
		RequireSig:          true,
		PubKeyHex:           pubHex,
		RequireDisjointProv: true,
	})
	if err != nil || gotTS != ts1 {
		t.Fatalf("expected valid signed dataset to pass, err=%v ts=%q", err, gotTS)
	}

	// 2. Tampered file fails SHA-256
	_ = os.WriteFile(filepath.Join(dir1, "450000.txt"), []byte(gx1+"114.99.99.0/24\n"), 0o644)
	if _, err := ValidateDatasetDir(dir1, req, ValidateOptions{RequireSig: true, PubKeyHex: pubHex}); err == nil {
		t.Fatalf("expected tampered 450000.txt to fail SHA-256")
	}
	// restore 450000.txt
	_ = os.WriteFile(filepath.Join(dir1, "450000.txt"), []byte(gx1), 0o644)

	// 3. Anti-rollback rejects older timestamp against applied baseline
	if _, err := ValidateDatasetDir(dir1, req, ValidateOptions{
		RequireSig:        true,
		PubKeyHex:         pubHex,
		PrevAppliedDataTS: ts2,
	}); err == nil {
		t.Fatalf("expected rollback to ts1 < ts2 to fail")
	}

	// 4. Anti-shrink rejects >30% drop in china.txt
	gxShrink := sampleLines(10, 5)
	filesShrink := map[string]string{
		"china.txt":  gxShrink,
		"cn.txt":     gxShrink,
		"450000.txt": gxShrink,
		"440000.txt": gd1,
	}
	dirShrink := makeSignedDataset(t, priv, ts2, filesShrink, true)
	if _, err := ValidateDatasetDir(dirShrink, req, ValidateOptions{
		RequireSig:   true,
		PubKeyHex:    pubHex,
		PrevCacheDir: dir1,
	}); err == nil {
		t.Fatalf("expected >30%% shrink to be rejected")
	}

	// 5. Corrupted previous cache fails closed on anti-shrink
	badPrev := t.TempDir()
	_ = os.WriteFile(filepath.Join(badPrev, "china.txt"), []byte("10.0.0.0/8\n"), 0o644)
	if _, err := ValidateDatasetDir(dirShrink, req, ValidateOptions{
		RequireSig:   true,
		PubKeyHex:    pubHex,
		PrevCacheDir: badPrev,
	}); err == nil {
		t.Fatalf("expected corrupted previous cache to fail closed")
	}

	// 6. Overlapping provinces rejected when RequireDisjointProv is true
	filesOverlap := map[string]string{
		"china.txt":  china1,
		"cn.txt":     china1,
		"450000.txt": gx1,
		"440000.txt": gx1, // overlaps gx
	}
	dirOverlap := makeSignedDataset(t, priv, ts2, filesOverlap, true)
	if _, err := ValidateDatasetDir(dirOverlap, req, ValidateOptions{
		RequireSig:          true,
		PubKeyHex:           pubHex,
		RequireDisjointProv: true,
	}); err == nil {
		t.Fatalf("expected overlapping provinces to be rejected")
	}
}

func TestManifestValidationRejectsZeroTotalFilesBytesCIDRsAndIPsMismatch(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pubHex := hex.EncodeToString(pub)
	ts := time.Now().UTC().Add(-1 * time.Hour).Format(time.RFC3339)

	gx := sampleLines(10, 10)
	files := map[string]string{
		"china.txt":  gx,
		"cn.txt":     gx,
		"450000.txt": gx,
	}
	req := []string{"china.txt", "cn.txt", "450000.txt"}

	writeMutated := func(mutate func(mf *Manifest)) string {
		dir := makeSignedDataset(t, priv, ts, files, true)
		mfPath := filepath.Join(dir, "manifest.json")
		raw, err := os.ReadFile(mfPath)
		if err != nil {
			t.Fatal(err)
		}
		var mf Manifest
		if err := json.Unmarshal(raw, &mf); err != nil {
			t.Fatal(err)
		}
		mutate(&mf)
		newRaw, err := json.MarshalIndent(mf, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		_ = os.WriteFile(mfPath, newRaw, 0o644)
		sig := ed25519.Sign(priv, newRaw)
		_ = os.WriteFile(filepath.Join(dir, "manifest.json.sig"), []byte(hex.EncodeToString(sig)+"\n"), 0o644)
		return dir
	}

	cases := []struct {
		name   string
		mutate func(mf *Manifest)
	}{
		{"total_files zero", func(mf *Manifest) { mf.TotalFiles = 0 }},
		{"schema_version 1", func(mf *Manifest) { mf.SchemaVersion = 1 }},
		{"bytes zero", func(mf *Manifest) {
			e := mf.Files["special/china.txt"]
			e.Bytes = 0
			mf.Files["special/china.txt"] = e
		}},
		{"cidrs zero", func(mf *Manifest) {
			e := mf.Files["special/china.txt"]
			e.CIDRs = 0
			mf.Files["special/china.txt"] = e
		}},
		{"ips mismatch", func(mf *Manifest) {
			e := mf.Files["special/china.txt"]
			e.IPs = e.IPs + 1
			mf.Files["special/china.txt"] = e
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := writeMutated(tc.mutate)
			if _, err := ValidateDatasetDir(dir, req, ValidateOptions{RequireSig: true, PubKeyHex: pubHex}); err == nil {
				t.Fatalf("expected manifest mutation %q to be rejected", tc.name)
			}
		})
	}
}
