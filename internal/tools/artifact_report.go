package tools

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
)

const reportName = "report.json"
const maxReportBytes int64 = 64 * 1024

var ErrReportFormat = errors.New("invalid report document")

type ArtifactReport struct {
	EventID  string `json:"event_id"`
	Artifact string `json:"artifact"`
	Bytes    int    `json:"bytes"`
	SHA256   string `json:"sha256"`
	Status   string `json:"status"`
}

func (r *ArtifactReader) readReportLocked() (ArtifactReport, error) {
	f, err := r.root.Open(reportName)
	if err != nil {
		return ArtifactReport{}, pathSafeError("open report", err)
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxReportBytes+1))
	if err != nil {
		return ArtifactReport{}, pathSafeError("read report", err)
	}
	if int64(len(raw)) > maxReportBytes {
		return ArtifactReport{}, ErrReportFormat
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var rep ArtifactReport
	if err := dec.Decode(&rep); err != nil {
		return ArtifactReport{}, fmt.Errorf("%w: %v", ErrReportFormat, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return ArtifactReport{}, ErrReportFormat
	}
	return rep, nil
}

func (r *ArtifactReader) writeReportLocked(rep ArtifactReport) error {
	data, err := json.MarshalIndent(rep, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal report: %w", err)
	}
	data = append(data, '\n')

	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return fmt.Errorf("temp report name: %w", err)
	}
	tmp := ".report-" + hex.EncodeToString(raw[:]) + ".tmp"

	f, err := r.root.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return pathSafeError("create temp report", err)
	}
	published := false
	defer func() {
		if !published {
			_ = r.root.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return fmt.Errorf("write report: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("sync report: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close report: %w", err)
	}
	if err := r.root.Rename(tmp, reportName); err != nil {
		return pathSafeError("publish report", err)
	}
	published = true
	return nil
}

// WriteReport публикует отчёт целиком: temp -> Sync -> Close -> Rename.
func (r *ArtifactReader) WriteReport(rep ArtifactReport) error {
	r.reportMu.Lock()
	defer r.reportMu.Unlock()
	return r.writeReportLocked(rep)
}

func (r *ArtifactReader) ReadReport() (ArtifactReport, error) {
	r.reportMu.Lock()
	defer r.reportMu.Unlock()
	return r.readReportLocked()
}

// UpdateReport читает, изменяет и публикует отчёт под одной блокировкой.
func (r *ArtifactReader) UpdateReport(mutate func(*ArtifactReport) error) error {
	r.reportMu.Lock()
	defer r.reportMu.Unlock()
	rep, err := r.readReportLocked()
	if err != nil {
		return err
	}
	if err := mutate(&rep); err != nil {
		return err
	}
	return r.writeReportLocked(rep)
}
