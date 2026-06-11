// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package pathz

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"configwriter/writer"
)

func testConfig(t *testing.T) *writer.Config {
	t.Helper()
	return &writer.Config{
		OutputRoot:    t.TempDir(),
		ArtifactPaths: writer.LoadTestArtifactPaths(t),
	}
}

func TestWriter(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`{
		"version": "version-1",
		"created_on": "1632779276520673693",
		"policy": {
			"rules": [
				{
					"user": "bob",
					"path": {"elem": [{"name": "system"}]},
					"action": "ACTION_DENY",
					"mode": "MODE_READ"
				}
			],
			"groups": [
				{
					"name": "engineers",
					"users": [{"name": "bob"}]
				}
			]
		}
	}`)

	w := &Writer{}
	if err := w.Write(cfg, "pathz", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	out := filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.PathzPolicy)
	data, err := os.ReadFile(out)
	if err != nil {
		t.Fatalf("reading output: %v", err)
	}

	var got map[string]any
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatalf("parsing output: %v", err)
	}

	if _, ok := got["rules"]; !ok {
		t.Error("output should contain 'rules'")
	}
	if _, ok := got["groups"]; !ok {
		t.Error("output should contain 'groups'")
	}
	if _, ok := got["version"]; ok {
		t.Error("output should not contain 'version'")
	}
}

func TestWriter_WritesToCorrectPath(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`{
		"version": "v1",
		"policy": {"rules": []}
	}`)

	w := &Writer{}
	if err := w.Write(cfg, "pathz", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	expected := filepath.Join(
		cfg.OutputRoot, "test", "policies", "pathz.pb.txt")
	if _, err := os.Stat(expected); err != nil {
		t.Errorf("file not at expected path %s: %v", expected, err)
	}
}

func TestWriter_InvalidJSON(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`not valid`)
	w := &Writer{}
	if err := w.Write(cfg, "pathz", raw); err == nil {
		t.Fatal("expected error for invalid JSON")
	}
}
