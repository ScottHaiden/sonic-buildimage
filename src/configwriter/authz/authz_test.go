// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package authz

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

func TestWriter_StringPolicy(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`{
		"version": "20250212",
		"created_on": "1739387613",
		"policy": "{\"name\":\"nonprod\",\"deny_rules\":[{\"name\":\"rule1\"}]}"
	}`)

	w := &Writer{}
	if err := w.Write(cfg, "authz", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	out := filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.AuthzPolicy)
	data, err := os.ReadFile(out)
	if err != nil {
		t.Fatalf("reading output: %v", err)
	}

	var got map[string]any
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatalf("parsing output: %v", err)
	}

	if _, ok := got["name"]; !ok {
		t.Error("output should contain 'name' from policy")
	}
	if _, ok := got["deny_rules"]; !ok {
		t.Error("output should contain 'deny_rules' from policy")
	}
	if _, ok := got["version"]; ok {
		t.Error("output should not contain 'version'")
	}
}

func TestWriter_ObjectPolicy(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`{
		"version": "v1",
		"created_on": "123",
		"policy": {"name":"prod","allow_rules":[]}
	}`)

	w := &Writer{}
	if err := w.Write(cfg, "authz", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	out := filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.AuthzPolicy)
	data, err := os.ReadFile(out)
	if err != nil {
		t.Fatalf("reading output: %v", err)
	}

	var got map[string]any
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatalf("parsing output: %v", err)
	}

	if _, ok := got["name"]; !ok {
		t.Error("output should contain 'name' from policy")
	}
}

func TestWriter_WritesToCorrectPath(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`{
		"version": "v1",
		"policy": {"name":"test"}
	}`)

	w := &Writer{}
	if err := w.Write(cfg, "authz", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	expected := filepath.Join(
		cfg.OutputRoot, "test", "policies", "authz.json")
	if _, err := os.Stat(expected); err != nil {
		t.Errorf("file not at expected path %s: %v", expected, err)
	}
}

func TestWriter_InvalidJSON(t *testing.T) {
	cfg := testConfig(t)

	raw := json.RawMessage(`not valid`)
	w := &Writer{}
	if err := w.Write(cfg, "authz", raw); err == nil {
		t.Fatal("expected error for invalid JSON")
	}
}
