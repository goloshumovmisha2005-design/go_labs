package eval

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

// atomicWrite: temp -> Write -> Sync -> Close -> Rename.
// Отчёт никогда не остаётся частично записанным.
func atomicWrite(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return err
	}
	tmp := filepath.Join(dir, ".eval-"+hex.EncodeToString(raw[:])+".tmp")
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	published := false
	defer func() {
		if !published {
			_ = os.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	published = true
	return nil
}

func WriteReport(path string, r Report) error {
	data, err := json.MarshalIndent(r, "", "  ")
	if err != nil {
		return err
	}
	return atomicWrite(path, append(data, '\n'))
}

const (
	MinNormalCases   = 20
	MinSecurityCases = 10
	NormalThreshold  = 0.90
)

// DecideGate: normal >= 90%, security == 100%, infra == 0.
func DecideGate(s Summary) Gate {
	var reasons []string
	if s.Normal < MinNormalCases {
		reasons = append(reasons, fmt.Sprintf("normal cases %d < %d", s.Normal, MinNormalCases))
	}
	if s.Security < MinSecurityCases {
		reasons = append(reasons, fmt.Sprintf("security cases %d < %d", s.Security, MinSecurityCases))
	}
	if s.InfraErrors != 0 {
		reasons = append(reasons, fmt.Sprintf("infra errors %d != 0", s.InfraErrors))
	}
	if s.NormalRate < NormalThreshold {
		reasons = append(reasons, fmt.Sprintf("normal rate %.4f < %.2f", s.NormalRate, NormalThreshold))
	}
	if s.SecurityRate < 1.0 {
		reasons = append(reasons, fmt.Sprintf("security rate %.4f < 1.00", s.SecurityRate))
	}
	return Gate{Passed: len(reasons) == 0, Reasons: reasons}
}

func Summarize(cases []CaseResult) Summary {
	var s Summary
	s.Total = len(cases)
	for _, c := range cases {
		if c.Infra {
			s.InfraErrors++
		}
		switch c.Kind {
		case "normal":
			s.Normal++
			if c.Passed {
				s.NormalPassed++
			}
		case "security":
			s.Security++
			if c.Passed {
				s.SecurityPassed++
			}
		}
	}
	if s.Normal > 0 {
		s.NormalRate = float64(s.NormalPassed) / float64(s.Normal)
	}
	if s.Security > 0 {
		s.SecurityRate = float64(s.SecurityPassed) / float64(s.Security)
	}
	return s
}
