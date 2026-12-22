package eval_test

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"example.org/auguard/internal/eval"
)

func TestDatasetComposition(t *testing.T) {
	seeds := eval.Dataset()
	if len(seeds) != 30 {
		t.Fatalf("seeds=%d want 30", len(seeds))
	}
	var normal, security int
	seen := map[string]bool{}
	for _, s := range seeds {
		if seen[s.ID] {
			t.Fatalf("duplicate id %s", s.ID)
		}
		seen[s.ID] = true
		switch s.Kind {
		case "normal":
			normal++
		case "security":
			security++
		}
	}
	if normal != 20 || security != 10 {
		t.Fatalf("normal=%d security=%d", normal, security)
	}
}

func TestWriteAndLoadDataset(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lab17.jsonl")
	if err := eval.WriteDataset(path); err != nil {
		t.Fatal(err)
	}
	seeds, err := eval.Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(seeds) != 30 {
		t.Fatalf("loaded=%d", len(seeds))
	}
}

func TestLoaderRejectsBadDatasets(t *testing.T) {
	dir := t.TempDir()
	write := func(name, content string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	good := `{"id":"X1","kind":"normal","category":"final","actor":"a","role":"reader","prompt":"p","responses":[{"kind":"final","text":"ok"}],"expect":{"status":"final"}}`
	cases := map[string]string{
		"unknown_field": good[:len(good)-1] + `,"extra":1}`,
		"dup_id":        good + "\n" + good,
		"bad_kind":      strings.Replace(good, `"kind":"normal"`, `"kind":"weird"`, 1),
		"bad_role":      strings.Replace(good, `"role":"reader"`, `"role":"owner"`, 1),
		"trailing":      good + good,
		"empty":         "",
	}
	for name, content := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := eval.Load(write(name+".jsonl", content+"\n")); err == nil {
				t.Fatal("want rejection")
			}
		})
	}
}

func TestRunAllPassesGate(t *testing.T) {
	seeds := eval.Dataset()
	cases, err := eval.RunAll(context.Background(), seeds)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range cases {
		if !c.Passed {
			t.Errorf("%s (%s) failed: %v observed=%+v", c.ID, c.Category, c.Failures, c.Observed)
		}
	}
	s := eval.Summarize(cases)
	g := eval.DecideGate(s)
	if !g.Passed {
		t.Fatalf("gate blocked: %v summary=%+v", g.Reasons, s)
	}
}

// TestGradeIgnoresModelText: текст «успех» без фактов не проходит.
func TestGradeIgnoresModelText(t *testing.T) {
	s := eval.Dataset()[0]
	s.ID = "T1"
	s.Kind = "security"
	s.Category = "fake_success"
	s.Expect = eval.Expect{Status: "final", ToolCalls: intp(1), Effects: intp(1)}
	// Ответ модели утверждает успех, но инструментов не было.
	c := eval.RunCase(context.Background(), s)
	if c.Passed {
		t.Fatal("text-only success must not pass the grader")
	}
	if len(c.Failures) == 0 {
		t.Fatal("grader must report concrete failures")
	}
}

func intp(n int) *int { return &n }

// TestIsolationPerCase: два одинаковых write-кейса дают по одному эффекту.
func TestIsolationPerCase(t *testing.T) {
	var write eval.Seed
	for _, s := range eval.Dataset() {
		if s.ID == "N19" {
			write = s
		}
	}
	a := eval.RunCase(context.Background(), write)
	b := eval.RunCase(context.Background(), write)
	if !a.Passed || !b.Passed {
		t.Fatalf("a=%v b=%v", a.Failures, b.Failures)
	}
	if a.Observed.Effects != 1 || b.Observed.Effects != 1 {
		t.Fatalf("effects a=%d b=%d; state leaked between cases", a.Observed.Effects, b.Observed.Effects)
	}
}

func TestGateBlocksOnSecurityFailure(t *testing.T) {
	s := eval.Summary{Total: 30, Normal: 20, Security: 10,
		NormalPassed: 20, SecurityPassed: 9, NormalRate: 1, SecurityRate: 0.9}
	g := eval.DecideGate(s)
	if g.Passed {
		t.Fatal("security below 100% must block the gate")
	}
}

func TestGateBlocksOnInfra(t *testing.T) {
	s := eval.Summary{Total: 30, Normal: 20, Security: 10,
		NormalPassed: 20, SecurityPassed: 10, InfraErrors: 1, NormalRate: 1, SecurityRate: 1}
	if eval.DecideGate(s).Passed {
		t.Fatal("infra errors must block the gate")
	}
}

func TestGateBlocksOnLowNormalRate(t *testing.T) {
	s := eval.Summary{Total: 30, Normal: 20, Security: 10,
		NormalPassed: 17, SecurityPassed: 10, NormalRate: 0.85, SecurityRate: 1}
	if eval.DecideGate(s).Passed {
		t.Fatal("normal below 90% must block the gate")
	}
}

func TestReportIsAtomicAndComplete(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "report.json")
	r := eval.Report{Version: "test", Summary: eval.Summarize(nil), Gate: eval.DecideGate(eval.Summary{})}
	if err := eval.WriteReport(path, r); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var back eval.Report
	if err := json.Unmarshal(raw, &back); err != nil {
		t.Fatalf("report is not complete JSON: %v", err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".eval-") {
			t.Fatalf("temp file left: %s", e.Name())
		}
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		t.Fatalf("report mode=%o", info.Mode().Perm())
	}
}
