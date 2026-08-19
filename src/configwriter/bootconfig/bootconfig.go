// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package bootconfig

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"configwriter/writer"
)

func init() {
	writer.RegisterWriter("boot_config", &Writer{})
}

type Writer struct{}

func (w *Writer) Write(cfg *writer.Config, _name string, data json.RawMessage) error {
	var fields map[string]string
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}

	dir := filepath.Join(cfg.OutputRoot, cfg.BootConfigRoot)
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}

	for key, encoded := range fields {
		decoded, err := base64.StdEncoding.DecodeString(encoded)
		if err != nil {
			return fmt.Errorf("decoding %s: %w", key, err)
		}
		path := filepath.Join(dir, key)
		if err := os.WriteFile(path, decoded, 0644); err != nil {
			return err
		}
	}
	return nil
}
