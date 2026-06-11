// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package certz

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"configwriter/writer"
)

func init() {
	writer.RegisterWriter("certz_profiles", &Writer{})
}

type Writer struct{}

type Profiles struct {
	Profiles []Profile `json:"profiles"`
}

type Profile struct {
	SSLProfileID string `json:"ssl_profile_id"`
	Certz        struct {
		Entities []Entity `json:"entities"`
	} `json:"certz"`
}

type Entity struct {
	CertificateChain *CertificateChain `json:"certificate_chain,omitempty"`
	TrustBundle      *TrustBundle      `json:"trust_bundle,omitempty"`
}

type CertificateChain struct {
	Certificate CertificateData `json:"certificate"`
	Parent      *ParentCert     `json:"parent,omitempty"`
}

type ParentCert struct {
	Certificate CertificateData `json:"certificate"`
}

type TrustBundle struct {
	Certificate CertificateData `json:"certificate"`
}

type CertificateData struct {
	RawCertificate string `json:"raw_certificate"`
	RawPrivateKey  string `json:"raw_private_key,omitempty"`
}

func writeFile(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	return os.WriteFile(path, data, perm)
}

func (w *Writer) Write(cfg *writer.Config, _ string, data json.RawMessage) error {
	var cp Profiles
	if err := json.Unmarshal(data, &cp); err != nil {
		return err
	}

	for _, profile := range cp.Profiles {
		var certPEM, keyPEM, trustPEM []byte

		for _, entity := range profile.Certz.Entities {
			if chain := entity.CertificateChain; chain != nil {
				raw := chain.Certificate.RawCertificate
				decoded, err := base64.StdEncoding.DecodeString(raw)
				if err != nil {
					return fmt.Errorf("decoding certificate: %w", err)
				}
				certPEM = append(certPEM, decoded...)

				if chain.Certificate.RawPrivateKey != "" {
					raw := chain.Certificate.RawPrivateKey
					decoded, err := base64.StdEncoding.DecodeString(raw)
					if err != nil {
						return fmt.Errorf("decoding private key: %w", err)
					}
					keyPEM = append(keyPEM, decoded...)
				}

				if chain.Parent != nil {
					raw := chain.Parent.Certificate.RawCertificate
					decoded, err := base64.StdEncoding.DecodeString(raw)
					if err != nil {
						return fmt.Errorf("decoding intermediate cert: %w", err)
					}
					certPEM = append(certPEM, decoded...)
				}
			}

			if tb := entity.TrustBundle; tb != nil {
				raw := tb.Certificate.RawCertificate
				decoded, err := base64.StdEncoding.DecodeString(raw)
				if err != nil {
					return fmt.Errorf("decoding trust bundle: %w", err)
				}
				trustPEM = append(trustPEM, decoded...)
			}
		}

		paths := cfg.ArtifactPaths
		root := cfg.OutputRoot

		if len(certPEM) > 0 {
			p := filepath.Join(root, paths.ServerCert)
			if err := writeFile(p, certPEM, 0644); err != nil {
				return err
			}
		}
		if len(keyPEM) > 0 {
			p := filepath.Join(root, paths.ServerKey)
			if err := writeFile(p, keyPEM, 0600); err != nil {
				return err
			}
		}
		if len(trustPEM) > 0 {
			p := filepath.Join(root, paths.CACert)
			if err := writeFile(p, trustPEM, 0644); err != nil {
				return err
			}
		}
	}
	return nil
}
