// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package writer

import (
	"encoding/json"
	"os"
	"testing"
)

func TestGetWriter_Unregistered(t *testing.T) {
	w := GetWriter("unknown_section")
	if _, ok := w.(*noopWriter); !ok {
		t.Fatalf("expected *noopWriter, got %T", w)
	}
}

func TestNoopWriter(t *testing.T) {
	dir := t.TempDir()
	cfg := &Config{OutputRoot: dir, ArtifactPaths: LoadTestArtifactPaths(t)}

	raw := json.RawMessage(`{"key":"value","num":42}`)
	w := &noopWriter{}
	if err := w.Write(cfg, "test_section", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	out := dir + "/test_section.json"
	if _, err := os.Stat(out); !os.IsNotExist(err) {
		t.Fatal("expected no file to be written")
	}
}

func TestParseArtifactPaths(t *testing.T) {
	raw := json.RawMessage(`{
		"certs": {
			"ca_crt": "/custom/ca.pem",
			"server_crt": "/custom/server.crt",
			"server_key": "/custom/server.key"
		},
		"gnmi": {
			"authz_policy": "/custom/authz.json",
			"pathz_policy": "/custom/pathz.pb.txt"
		}
	}`)

	paths := ParseArtifactPaths(raw)
	if paths.CACert != "/custom/ca.pem" {
		t.Errorf("CACert: got %q", paths.CACert)
	}
	if paths.ServerCert != "/custom/server.crt" {
		t.Errorf("ServerCert: got %q", paths.ServerCert)
	}
	if paths.ServerKey != "/custom/server.key" {
		t.Errorf("ServerKey: got %q", paths.ServerKey)
	}
	if paths.AuthzPolicy != "/custom/authz.json" {
		t.Errorf("AuthzPolicy: got %q", paths.AuthzPolicy)
	}
	if paths.PathzPolicy != "/custom/pathz.pb.txt" {
		t.Errorf("PathzPolicy: got %q", paths.PathzPolicy)
	}
}

func TestParseArtifactPaths_Defaults(t *testing.T) {
	raw := json.RawMessage(`{}`)
	paths := ParseArtifactPaths(raw)
	if paths != DefaultArtifactPaths {
		t.Errorf("expected defaults, got %+v", paths)
	}
}

func TestParseArtifactPaths_Partial(t *testing.T) {
	raw := json.RawMessage(`{
		"gnmi": {
			"authz_policy": "/override/authz.json"
		}
	}`)
	paths := ParseArtifactPaths(raw)
	if paths.AuthzPolicy != "/override/authz.json" {
		t.Errorf("AuthzPolicy: got %q", paths.AuthzPolicy)
	}
	if paths.CACert != DefaultArtifactPaths.CACert {
		t.Errorf("CACert should be default, got %q", paths.CACert)
	}
}

func TestParseArtifactPaths_FromTestFile(t *testing.T) {
	paths := LoadTestArtifactPaths(t)
	if paths == DefaultArtifactPaths {
		t.Fatal("test config_db should differ from defaults")
	}
	if paths.CACert != "/test/certs/ca.pem" {
		t.Errorf("CACert: got %q", paths.CACert)
	}
	if paths.ServerCert != "/test/certs/server.crt" {
		t.Errorf("ServerCert: got %q", paths.ServerCert)
	}
	if paths.ServerKey != "/test/certs/server.key" {
		t.Errorf("ServerKey: got %q", paths.ServerKey)
	}
	if paths.AuthzPolicy != "/test/policies/authz.json" {
		t.Errorf("AuthzPolicy: got %q", paths.AuthzPolicy)
	}
	if paths.PathzPolicy != "/test/policies/pathz.pb.txt" {
		t.Errorf("PathzPolicy: got %q", paths.PathzPolicy)
	}
}
