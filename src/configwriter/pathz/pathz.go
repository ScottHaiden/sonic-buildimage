// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package pathz

import (
	"encoding/json"
	"os"
	"path/filepath"

	"configwriter/writer"
)

func init() {
	writer.RegisterWriter("pathz", &Writer{})
}

type Writer struct{}

type section struct {
	Policy json.RawMessage `json:"policy"`
}

func (w *Writer) Write(cfg *writer.Config, _ string, data json.RawMessage) error {
	var s section
	if err := json.Unmarshal(data, &s); err != nil {
		return err
	}

	var parsed any
	if err := json.Unmarshal(s.Policy, &parsed); err != nil {
		return err
	}
	formatted, err := json.MarshalIndent(parsed, "", "  ")
	if err != nil {
		return err
	}

	out := filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.PathzPolicy)
	if err := os.MkdirAll(filepath.Dir(out), 0755); err != nil {
		return err
	}
	return os.WriteFile(out, append(formatted, '\n'), 0644)
}
