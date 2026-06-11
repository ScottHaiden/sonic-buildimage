// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package writer

import (
	"encoding/json"
	"os"
	"path/filepath"
)

type Config struct {
	OutputRoot    string
	ArtifactPaths ArtifactPaths
}

type ArtifactPaths struct {
	CACert      string
	ServerCert  string
	ServerKey   string
	AuthzPolicy string
	PathzPolicy string
}

var DefaultArtifactPaths = ArtifactPaths{
	CACert:      "/keys/ca_cert.crt",
	ServerCert:  "/keys/server_cert.crt",
	ServerKey:   "/keys/server_key.key",
	AuthzPolicy: "/keys/authorization_policy.json",
	PathzPolicy: "/keys/pathz_policy.pb.txt",
}

type SectionWriter interface {
	Write(cfg *Config, name string, data json.RawMessage) error
}

var writers = map[string]SectionWriter{}

func RegisterWriter(name string, w SectionWriter) {
	writers[name] = w
}

func GetWriter(name string) SectionWriter {
	if w, ok := writers[name]; ok {
		return w
	}
	return &JSONWriter{}
}

type JSONWriter struct{}

func (w *JSONWriter) Write(cfg *Config, name string, data json.RawMessage) error {
	if err := os.MkdirAll(cfg.OutputRoot, 0755); err != nil {
		return err
	}

	var parsed any
	if err := json.Unmarshal(data, &parsed); err != nil {
		return err
	}
	formatted, err := json.MarshalIndent(parsed, "", "  ")
	if err != nil {
		return err
	}

	out := filepath.Join(cfg.OutputRoot, name+".json")
	return os.WriteFile(out, append(formatted, '\n'), 0644)
}
