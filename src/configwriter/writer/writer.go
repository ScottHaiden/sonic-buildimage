// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package writer

import (
	"encoding/json"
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

func ParseArtifactPaths(data json.RawMessage) ArtifactPaths {
	paths := DefaultArtifactPaths
	var gnmi struct {
		Certs struct {
			CACrt     string `json:"ca_crt"`
			ServerCrt string `json:"server_crt"`
			ServerKey string `json:"server_key"`
		} `json:"certs"`
		GNMI struct {
			AuthzPolicy string `json:"authz_policy"`
			PathzPolicy string `json:"pathz_policy"`
		} `json:"gnmi"`
	}
	if err := json.Unmarshal(data, &gnmi); err != nil {
		return paths
	}
	if gnmi.Certs.CACrt != "" {
		paths.CACert = gnmi.Certs.CACrt
	}
	if gnmi.Certs.ServerCrt != "" {
		paths.ServerCert = gnmi.Certs.ServerCrt
	}
	if gnmi.Certs.ServerKey != "" {
		paths.ServerKey = gnmi.Certs.ServerKey
	}
	if gnmi.GNMI.AuthzPolicy != "" {
		paths.AuthzPolicy = gnmi.GNMI.AuthzPolicy
	}
	if gnmi.GNMI.PathzPolicy != "" {
		paths.PathzPolicy = gnmi.GNMI.PathzPolicy
	}
	return paths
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
	return &noopWriter{}
}

type noopWriter struct{}

func (w *noopWriter) Write(cfg *Config, name string, data json.RawMessage) error {
	return nil
}
