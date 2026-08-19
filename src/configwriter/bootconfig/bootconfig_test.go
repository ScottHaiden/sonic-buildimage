// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package bootconfig

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"configwriter/writer"
)

func TestWriter(t *testing.T) {
	dir := t.TempDir()
	cfg := &writer.Config{
		OutputRoot:     dir,
		BootConfigRoot: "/host/boot_config/",
	}

	fields := map[string]string{
		"vendor_config": base64.StdEncoding.EncodeToString(
			[]byte("hostname foo\n"),
		),
		"oc_config": base64.StdEncoding.EncodeToString(
			[]byte(`{"system":{"hostname":"bar"}}`),
		),
	}
	raw, err := json.Marshal(fields)
	if err != nil {
		t.Fatalf("marshalling test data: %v", err)
	}

	w := &Writer{}
	if err := w.Write(cfg, "boot_config", json.RawMessage(raw)); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	tests := []struct {
		file string
		want string
	}{
		{"vendor_config", "hostname foo\n"},
		{"oc_config", `{"system":{"hostname":"bar"}}`},
	}
	for _, tt := range tests {
		path := filepath.Join(dir, "/host/boot_config/", tt.file)
		data, err := os.ReadFile(path)
		if err != nil {
			t.Errorf("reading %s: %v", tt.file, err)
			continue
		}
		if string(data) != tt.want {
			t.Errorf("%s: got %q, want %q", tt.file, data, tt.want)
		}
	}
}

func TestWriter_InvalidBase64(t *testing.T) {
	dir := t.TempDir()
	cfg := &writer.Config{OutputRoot: dir}

	raw := json.RawMessage(`{"bad_field":"not-valid-base64!@#"}`)
	w := &Writer{}
	if err := w.Write(cfg, "boot_config", raw); err == nil {
		t.Fatal("expected error for invalid base64")
	}
}

func TestWriter_InvalidJSON(t *testing.T) {
	dir := t.TempDir()
	cfg := &writer.Config{OutputRoot: dir}

	raw := json.RawMessage(`"just a string"`)
	w := &Writer{}
	if err := w.Write(cfg, "boot_config", raw); err == nil {
		t.Fatal("expected error for non-object JSON")
	}
}
