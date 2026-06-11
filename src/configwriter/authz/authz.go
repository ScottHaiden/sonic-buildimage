// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package authz

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"configwriter/writer"
)

func init() {
	writer.RegisterWriter("authz", &Writer{})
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

	// The policy field may be a JSON string (containing
	// escaped JSON) or a JSON object. Try to unwrap a
	// string first.
	var policyRaw json.RawMessage
	var str string
	if err := json.Unmarshal(s.Policy, &str); err == nil {
		policyRaw = json.RawMessage(str)
	} else {
		policyRaw = s.Policy
	}

	var parsed any
	if err := json.Unmarshal(policyRaw, &parsed); err != nil {
		return fmt.Errorf("parsing policy: %w", err)
	}
	formatted, err := json.MarshalIndent(parsed, "", "  ")
	if err != nil {
		return err
	}

	out := filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.AuthzPolicy)
	if err := os.MkdirAll(filepath.Dir(out), 0755); err != nil {
		return err
	}
	return os.WriteFile(out, append(formatted, '\n'), 0644)
}
