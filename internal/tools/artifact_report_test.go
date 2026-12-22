package tools_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"example.org/auguard/internal/tools"
)

func goodReport() tools.ArtifactReport {
	return tools.ArtifactReport{
		EventID: "demo_1", Artifact: "alpha.txt", Bytes: 20, SHA256: "", Status: "read",
	}
}

func readReportFile(t *testing.T, f fixture) []byte {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(f.root, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func tempFiles(t *testing.T, f fixture) []string {
	t.Helper()
	entries, err := os.ReadDir(f.root)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".report-") {
			out = append(out, e.Name())
		}
	}
	return out
}

func TestWriteReportParsesAndHasMode0600(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := r.WriteReport(goodReport()); err != nil {
		t.Fatal(err)
	}
	raw := readReportFile(t, f)
	var rep tools.ArtifactReport
	if err := json.Unmarshal(raw, &rep); err != nil {
		t.Fatalf("report is not complete JSON: %v", err)
	}
	if rep.EventID != "demo_1" || rep.Artifact != "alpha.txt" {
		t.Fatalf("report=%+v", rep)
	}
	info, err := os.Stat(filepath.Join(f.root, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm&0o077 != 0 {
		t.Fatalf("report mode=%o, group/other must have no access", perm)
	}
	if strings.Contains(string(raw), "lab06 fixture alpha") {
		t.Fatal("report must not contain artifact content")
	}
	if len(tempFiles(t, f)) != 0 {
		t.Fatal("temp file left after successful publish")
	}
}

func TestReportPreservedWhenWriteFails(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := r.WriteReport(goodReport()); err != nil {
		t.Fatal(err)
	}
	before := readReportFile(t, f)

	if err := os.Chmod(f.root, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(f.root, 0o700) })

	bad := goodReport()
	bad.Status = "should-not-appear"
	if err := r.WriteReport(bad); err == nil {
		t.Fatal("write must fail on read-only root")
	}
	after := readReportFile(t, f)
	if string(before) != string(after) {
		t.Fatal("old report was damaged")
	}
	if len(tempFiles(t, f)) != 0 {
		t.Fatalf("temp files left: %v", tempFiles(t, f))
	}
}

func TestTempRemovedWhenRenameFails(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	// report.json как непустой каталог: Rename файла в каталог невозможен.
	dir := filepath.Join(f.root, "report.json")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "keep"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := r.WriteReport(goodReport()); err == nil {
		t.Fatal("rename must fail")
	}
	if left := tempFiles(t, f); len(left) != 0 {
		t.Fatalf("temp files left after failed rename: %v", left)
	}
}

func TestUpdateReportRoundTrip(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := r.WriteReport(goodReport()); err != nil {
		t.Fatal(err)
	}
	err := r.UpdateReport(func(rep *tools.ArtifactReport) error {
		rep.SHA256 = strings.Repeat("a", 64)
		rep.Status = "hashed"
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	rep, err := r.ReadReport()
	if err != nil {
		t.Fatal(err)
	}
	if rep.Status != "hashed" || rep.SHA256 != strings.Repeat("a", 64) {
		t.Fatalf("report=%+v", rep)
	}
}
