// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"fmt"
	"os"

	"log/slog"

	"go.mozilla.org/pkcs7"
)

// resolveManufCert returns the override path if provided, otherwise returns the platform default.
func resolveManufCert(cfgManufCertFile string, defaultManufCertFile string) string {
	// If the user provided a command-line override
	if cfgManufCertFile != "" {
		slog.Debug("using configured manufacturer certificate override",
			"path", cfgManufCertFile)
		return cfgManufCertFile
	}

	// Fall back to platform-specific default
	slog.Debug("using platform default manufacturer certificate",
		"path", defaultManufCertFile)
	return defaultManufCertFile
}

// LoadManufCA loads manufacturer's cert into a pool that will be used to verify
// Ownership-voucher signature
func LoadManufCA(cfg *Config) (*x509.CertPool, error) {
	target := GetManufTargetInfo()
	slog.Info("initializing manufacturer root trust", "platform", target.Name)

	// Determine which file path to use (Override vs Default)
	manufCertFile := resolveManufCert(cfg.ManufCertFile, target.ManufCertFile)

	// Try read file, handling all errors
	pemBytes, err := os.ReadFile(manufCertFile)
	if err != nil {
		return nil, fmt.Errorf("failed to read vendor CA file: %w", err)
	}

	certPool := x509.NewCertPool()
	if ok := certPool.AppendCertsFromPEM(pemBytes); !ok {
		// Fallback: If not PEM, try parsing as raw DER
		cert, err := x509.ParseCertificate(pemBytes)
		if err != nil {
			return nil, fmt.Errorf("failed to parse vendor CA as PEM or DER")
		}
		certPool.AddCert(cert)
	}
	return certPool, nil
}

// GenerateNonce creates a cryptographically secure, random byte sequence
// for the bootstrap handshake. The nonce is included in the request and
// must be echoed back in the server's signed response to ensure freshness
// and protect against replay attacks. If the system's random number
// generator fails, this function will log a fatal error and terminate
// the client to prevent insecure provisioning.
func GenerateNonce() (string, error) {
	// Represents a 128 bit nonce.
	const nonceLength = 16

	b := make([]byte, nonceLength)
	_, err := rand.Read(b)
	if err != nil {
		return "", fmt.Errorf("crypto error: %w", err)
	}
	return base64.StdEncoding.EncodeToString(b), nil
}

// LoadIDevIDFromDisk handles the "simulation" case by reading cert+key from the filesystem.
// Read and parses an X.509 certificate and private key pair  to be used as the device's
// Initial Device Identity (IDevID).
func LoadIDevIDFromDisk(publicKeyFile, privateKeyFile string) (*rsa.PrivateKey, []byte, error) {
	// Read the Public Key file exactly as it is on disk
	pubKeyBytes, err := os.ReadFile(publicKeyFile)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to read public key file: %w", err)
	}

	// Read and Parse the Private Key for signing logic
	privKeyPEM, err := os.ReadFile(privateKeyFile)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to read private key file: %w", err)
	}

	block, _ := pem.Decode(privKeyPEM)
	if block == nil {
		return nil, nil, fmt.Errorf("failed to decode private key PEM")
	}

	var privKey *rsa.PrivateKey
	switch block.Type {
	case "RSA PRIVATE KEY":
		privKey, err = x509.ParsePKCS1PrivateKey(block.Bytes)
		if err != nil {
			return nil, nil, fmt.Errorf("failed to parse PKCS#1 private key: %w", err)
		}
	case "PRIVATE KEY":
		parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
		if err != nil {
			return nil, nil, fmt.Errorf("failed to parse PKCS#8 private key: %w", err)
		}
		var ok bool
		privKey, ok = parsed.(*rsa.PrivateKey)
		if !ok {
			return nil, nil, fmt.Errorf("PKCS#8 key is not RSA")
		}
	default:
		return nil, nil, fmt.Errorf("unsupported private key type: %s", block.Type)
	}

	slog.Info("IDevID key pair read successfully",
		"public_key", publicKeyFile,
		"private_key", privateKeyFile,
	)
	return privKey, pubKeyBytes, nil
}

// signDataWithKey signs raw bytes using an RSA private key with SHA-256,
// matching the expected EVP_DigestSign(EVP_sha256()) behavior.
func signDataWithKey(idevidPriv *rsa.PrivateKey, data []byte) ([]byte, error) {
	if idevidPriv == nil {
		return nil, fmt.Errorf("IDevID private key is nil")
	}

	slog.Info("signing data", "length", len(data))

	digest := sha256.Sum256(data)
	sig, err := rsa.SignPKCS1v15(
		rand.Reader,
		idevidPriv,
		crypto.SHA256,
		digest[:],
	)
	if err != nil {
		return nil, fmt.Errorf("failed to sign data: %w", err)
	}

	slog.Info("data signed successfully", "size_bytes", len(sig))
	return sig, nil
}

// extractAndVerifyOC handles the degenerate CMS extraction and PDC trust validation.
func (bc *BootzContext) extractAndVerifyOC(ocRaw []byte, pdc *x509.Certificate) (*x509.Certificate, error) {
	if len(ocRaw) == 0 {
		return nil, fmt.Errorf("ownership certificate is empty")
	}

	// Manual PKCS7 Parsing to handle degenerate bundles (no signers)
	p7, err := pkcs7.Parse(ocRaw)
	if err != nil {
		return nil, fmt.Errorf("failed to parse OC PKCS7: %w", err)
	}

	if len(p7.Certificates) == 0 {
		return nil, fmt.Errorf("no certificates in OC bundle")
	}
	slog.Info("parsed ownership-certificate pkcs7 container")

	// Extract the leaf certificate (typically the first one)
	ocCert := p7.Certificates[0]
	slog.Info("ownership-certificate",
		"subject", ocCert.Subject,
		"issuer", ocCert.Issuer)

	// Collect intermediate certificates from the PKCS7 container
	intermediates := x509.NewCertPool()
	for _, cert := range p7.Certificates[1:] {
		intermediates.AddCert(cert)
		slog.Info("added intermediate certificate",
			"subject", cert.Subject,
			"issuer", cert.Issuer)
	}

	// Verify trust chain: OC -> [intermediates] -> PDC
	roots := x509.NewCertPool()
	roots.AddCert(pdc)
	slog.Info("created trust pool with ownership-voucher PDC")
	if _, err := ocCert.Verify(x509.VerifyOptions{Roots: roots, Intermediates: intermediates}); err != nil {
		return nil, fmt.Errorf("ownership certificate not trusted by PDC: %w", err)
	}

	slog.Info("validated ownership-certificate trusted by PDC")
	return ocCert, nil
}
