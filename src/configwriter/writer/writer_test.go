// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package writer

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestGetWriter_Unregistered(t *testing.T) {
	w := GetWriter("unknown_section")
	if _, ok := w.(*JSONWriter); !ok {
		t.Fatalf("expected *JSONWriter, got %T", w)
	}
}

func TestJSONWriter(t *testing.T) {
	dir := t.TempDir()
	cfg := &Config{OutputRoot: dir, ArtifactPaths: DefaultArtifactPaths}

	raw := json.RawMessage(`{"key":"value","num":42}`)
	w := &JSONWriter{}
	if err := w.Write(cfg, "test_section", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	out := filepath.Join(dir, "test_section.json")
	data, err := os.ReadFile(out)
	if err != nil {
		t.Fatalf("reading output: %v", err)
	}

	want := "{\n  \"key\": \"value\",\n  \"num\": 42\n}\n"
	if string(data) != want {
		t.Errorf("got:\n%s\nwant:\n%s", data, want)
	}
}

func TestJSONWriter_InvalidJSON(t *testing.T) {
	dir := t.TempDir()
	cfg := &Config{OutputRoot: dir, ArtifactPaths: DefaultArtifactPaths}

	raw := json.RawMessage(`not valid json`)
	w := &JSONWriter{}
	if err := w.Write(cfg, "bad", raw); err == nil {
		t.Fatal("expected error for invalid JSON")
	}
}
