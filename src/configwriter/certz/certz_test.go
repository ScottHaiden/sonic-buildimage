// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package certz

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"configwriter/writer"
)

var (
	testCert = "-----BEGIN CERTIFICATE-----\nTESTCERT\n-----END CERTIFICATE-----\n"
	testKey  = "-----BEGIN PRIVATE KEY-----\nTESTKEY\n-----END PRIVATE KEY-----\n"
	testCA   = "-----BEGIN CERTIFICATE-----\nTESTCA\n-----END CERTIFICATE-----\n"
)

func b64(s string) string {
	return base64.StdEncoding.EncodeToString([]byte(s))
}

func testConfig(t *testing.T) *writer.Config {
	t.Helper()
	return &writer.Config{
		OutputRoot:    t.TempDir(),
		ArtifactPaths: writer.LoadTestArtifactPaths(t),
	}
}

func makeCertzJSON(t *testing.T) json.RawMessage {
	t.Helper()
	cp := Profiles{
		Profiles: []Profile{
			{
				SSLProfileID: "myprofile",
				Certz: struct {
					Entities []Entity `json:"entities"`
				}{
					Entities: []Entity{
						{
							CertificateChain: &CertificateChain{
								Certificate: CertificateData{
									RawCertificate: b64(testCert),
									RawPrivateKey:  b64(testKey),
								},
								Parent: &ParentCert{
									Certificate: CertificateData{
										RawCertificate: b64(testCA),
									},
								},
							},
						},
						{
							TrustBundle: &TrustBundle{
								Certificate: CertificateData{
									RawCertificate: b64(testCA),
								},
							},
						},
					},
				},
			},
		},
	}
	raw, err := json.Marshal(cp)
	if err != nil {
		t.Fatalf("marshalling test certz data: %v", err)
	}
	return json.RawMessage(raw)
}

func TestWriter(t *testing.T) {
	cfg := testConfig(t)
	w := &Writer{}
	if err := w.Write(cfg, "certz_profiles", makeCertzJSON(t)); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	root := cfg.OutputRoot
	certData, err := os.ReadFile(filepath.Join(root, cfg.ArtifactPaths.ServerCert))
	if err != nil {
		t.Fatalf("reading server cert: %v", err)
	}
	wantCert := testCert + testCA
	if string(certData) != wantCert {
		t.Errorf("server cert: got %q, want %q", certData, wantCert)
	}

	keyData, err := os.ReadFile(filepath.Join(root, cfg.ArtifactPaths.ServerKey))
	if err != nil {
		t.Fatalf("reading server key: %v", err)
	}
	if string(keyData) != testKey {
		t.Errorf("server key: got %q, want %q", keyData, testKey)
	}

	caData, err := os.ReadFile(filepath.Join(root, cfg.ArtifactPaths.CACert))
	if err != nil {
		t.Fatalf("reading CA cert: %v", err)
	}
	if string(caData) != testCA {
		t.Errorf("CA cert: got %q, want %q", caData, testCA)
	}
}

func TestWriter_PrivateKeyPermissions(t *testing.T) {
	cfg := testConfig(t)
	w := &Writer{}
	if err := w.Write(cfg, "certz_profiles", makeCertzJSON(t)); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	keyPath := filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.ServerKey)
	info, err := os.Stat(keyPath)
	if err != nil {
		t.Fatalf("stat server key: %v", err)
	}
	if info.Mode().Perm() != 0600 {
		t.Errorf("server key mode: got %o, want 0600", info.Mode().Perm())
	}
}

func TestWriter_NoPrivateKey(t *testing.T) {
	cfg := testConfig(t)
	cp := Profiles{Profiles: []Profile{{SSLProfileID: "certonly", Certz: struct {
		Entities []Entity `json:"entities"`
	}{Entities: []Entity{{CertificateChain: &CertificateChain{Certificate: CertificateData{RawCertificate: b64(testCert)}}}}}}}}
	raw, _ := json.Marshal(cp)
	w := &Writer{}
	if err := w.Write(cfg, "certz_profiles", json.RawMessage(raw)); err != nil {
		t.Fatalf("Write failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.ServerCert)); err != nil {
		t.Error("server cert should exist")
	}
	if _, err := os.Stat(filepath.Join(cfg.OutputRoot, cfg.ArtifactPaths.ServerKey)); !os.IsNotExist(err) {
		t.Error("server key should not exist when no key provided")
	}
}

func TestWriter_CustomPaths(t *testing.T) {
	dir := t.TempDir()
	cfg := &writer.Config{
		OutputRoot: dir,
		ArtifactPaths: writer.ArtifactPaths{
			CACert: "/custom/ca.pem", ServerCert: "/custom/server.crt", ServerKey: "/custom/server.key",
		},
	}
	cp := Profiles{Profiles: []Profile{{SSLProfileID: "tls", Certz: struct {
		Entities []Entity `json:"entities"`
	}{Entities: []Entity{{CertificateChain: &CertificateChain{Certificate: CertificateData{RawCertificate: b64(testCert), RawPrivateKey: b64(testKey)}}}}}}}}
	raw, _ := json.Marshal(cp)
	w := &Writer{}
	if err := w.Write(cfg, "certz_profiles", json.RawMessage(raw)); err != nil {
		t.Fatalf("Write failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "custom", "server.crt")); err != nil {
		t.Errorf("cert not at custom path: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "custom", "server.key")); err != nil {
		t.Errorf("key not at custom path: %v", err)
	}
}

func TestWriter_InvalidBase64(t *testing.T) {
	cfg := testConfig(t)
	raw := json.RawMessage(`{"profiles": [{"ssl_profile_id": "bad", "certz": {"entities": [{"certificate_chain": {"certificate": {"raw_certificate": "not-valid!@#"}}}]}}]}`)
	w := &Writer{}
	err := w.Write(cfg, "certz_profiles", raw)
	if err == nil {
		t.Fatal("expected error for invalid base64")
	}
	if !strings.Contains(err.Error(), "decoding certificate") {
		t.Errorf("unexpected error: %v", err)
	}
}
