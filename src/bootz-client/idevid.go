// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"crypto/rsa"
	"crypto/sha512"
	"encoding/asn1"
	"encoding/pem"
	"fmt"
	"log/slog"
	"math/big"
	"os"
	"strings"

	"github.com/google/go-tpm/tpm2"
	"github.com/google/go-tpm/tpm2/transport"
	"github.com/google/go-tpm/tpm2/transport/linuxtpm"
)

const (
	DefaultTPMPath    = "/dev/tpmrm0"                 // default TPM 2.0 node
	IDevIdContextPath = "/run/tpm/idevid_context.bin" // IDevID context file
)

// getIDevIDCertificate uses the provided TPM transport to read the
// IDevID certificate from the standard NV index.
func getIDevIDCertificate(t transport.TPM, name string, certIndex uint32) ([]byte, error) {
	slog.Info("reading IDevID cert",
		"name", name,
		"id", fmt.Sprintf("0x%08X", certIndex))

	// Read Public info to get the actual size of the certificate
	readPub := tpm2.NVReadPublic{
		NVIndex: tpm2.TPMHandle(certIndex),
	}
	pubRsp, err := readPub.Execute(t)
	if err != nil {
		return nil, fmt.Errorf("read IDevID NV public info: %w", err)
	}

	nvPublic, err := pubRsp.NVPublic.Contents()
	if err != nil {
		return nil, fmt.Errorf("parse NV public contents: %w", err)
	}

	// Determine Max Buffer size supported by this TPM to avoid overflow
	props := tpm2.GetCapability{
		Capability:    tpm2.TPMCapTPMProperties,
		Property:      uint32(tpm2.TPMPTNVBufferMax),
		PropertyCount: 1,
	}
	propRsp, err := props.Execute(t)
	if err != nil {
		return nil, fmt.Errorf("get TPM buffer properties: %w", err)
	}

	// Safely extract the max buffer size property
	tpmProps, err := propRsp.CapabilityData.Data.TPMProperties()
	if err != nil {
		return nil, fmt.Errorf("extract TPM properties: %w", err)
	}
	maxBuf := int(tpmProps.TPMProperty[0].Value)
	slog.Debug("extracted IDevID cert properties", "name", name)

	// Iteratively read the NV index (handling large certificates)
	size := int(nvPublic.DataSize)
	data := make([]byte, 0, size)
	offset := uint16(0)

	slog.Debug("reading IDevID certificate from TPM",
		"index", fmt.Sprintf("0x%X", certIndex),
		"total_size", size,
		"max_buffer", maxBuf)

	for len(data) < size {
		remaining := size - len(data)
		chunkSize := remaining
		if chunkSize > maxBuf {
			chunkSize = maxBuf
		}

		readCmd := tpm2.NVRead{
			AuthHandle: tpm2.AuthHandle{
				Handle: tpm2.TPMHandle(certIndex),
				Name:   pubRsp.NVName,
				Auth:   tpm2.PasswordAuth(nil),
			},
			NVIndex: tpm2.NamedHandle{
				Handle: tpm2.TPMHandle(certIndex),
				Name:   pubRsp.NVName,
			},
			Size:   uint16(chunkSize),
			Offset: offset,
		}

		readRsp, err := readCmd.Execute(t)
		if err != nil {
			return nil, fmt.Errorf("NV read failed at offset %d: %w", offset, err)
		}

		data = append(data, readRsp.Data.Buffer...)
		offset += uint16(chunkSize)
	}

	slog.Info("successfully read IDevID certificate from TPM",
		"index", fmt.Sprintf("0x%X", certIndex),
		"size_bytes", len(data))

	return data, nil
}

// resolveIDevIDCert tries to load a certificate from a file path first,
// but only if the path is specified and the file actually exists on disk.
func resolveIDevIDCert(tpm transport.TPM,
	name string,
	filePath string,
	nvIndex uint32) ([]byte, error) {
	// Check if the filename is specified (not empty)
	if filePath != "" {
		// Check if the file actually exists
		if _, err := os.Stat(filePath); err == nil {
			// File exists, attempt to read it
			data, err := os.ReadFile(filePath)
			if err == nil {
				slog.Info("resolved certificate from file",
					"name", name,
					"path", filePath,
					"size_bytes", len(data))
				return data, nil
			}
			slog.Warn("found certificate file but failed to read it",
				"path", filePath, "err", err)
		} else {
			// Some other error occurred (e.g., permission denied)
			slog.Warn("error checking certificate file status",
				"path", filePath, "err", err)
		}
	}

	// Fall back to TPM
	slog.Debug("falling back to TPM for certificate", "name", name,
		"index", fmt.Sprintf("0x%08X", nvIndex))
	return getIDevIDCertificate(tpm, name, nvIndex)
}

// ResolveIDevID acquires the IDevID credentials, handling multi-cert chains in both fields.
func ResolveIDevID(publicKeyFile, privateKeyFile string) (*rsa.PrivateKey, []byte, error) {
	// Simulation path: If files are provided, skip the TPM entirely.
	if publicKeyFile != "" && privateKeyFile != "" {
		slog.Info("using simulation IDevID", "pub", publicKeyFile, "priv", privateKeyFile)
		return LoadIDevIDFromDisk(publicKeyFile, privateKeyFile)
	}

	// Production path: check for IDevId certificate files that have been created, falling
	// back to reading the certs from the TPM directly
	slog.Info("accessing TPM for IDevID chain", "device", DefaultTPMPath)

	// Open the TPM device
	tpmDevice, err := linuxtpm.Open(DefaultTPMPath)
	if err != nil {
		return nil, nil, fmt.Errorf("open tpm at %s: %w", DefaultTPMPath, err)
	}
	defer tpmDevice.Close()

	target := GetIDevIDTargetInfo()
	slog.Info("initializing certificate NV indexes", "platform", target.Name)

	// Read Leaf Certificate (may be 1 or more certs)
	leaf, err := resolveIDevIDCert(tpmDevice, "leaf", target.LeafFile, target.LeafIndex)
	if err != nil {
		return nil, nil, fmt.Errorf("read IDevID leaf cert: %w", err)
	}
	if len(leaf) == 0 {
		return nil, nil, fmt.Errorf("read IDevID leaf cert: source is empty")
	}

	// Decode the leaf to check its contents
	var pemChain strings.Builder
	block, rest := pem.Decode(leaf)

	leafIsChain := false

	if block == nil {
		slog.Info("leaf certificate is raw DER; wrapping")
		pem.Encode(&pemChain, &pem.Block{Type: "CERTIFICATE", Bytes: leaf})
	} else {
		slog.Info("leaf certificate is PEM; preserving entire blob")
		pemChain.Write(leaf)
		// If there's non-whitespace data after the first PEM block, it's a chain
		if len(strings.TrimSpace(string(rest))) > 0 {
			leafIsChain = true
		}
	}

	// Process Intermediate (Only if leaf wasn't already a chain)
	if !leafIsChain && (target.InterFile != "" || target.InterIndex != 0) {
		intermediate, err := resolveIDevIDCert(
			tpmDevice, "intermediate", target.InterFile, target.InterIndex)

		// process each intermermediate cert (though should only be one)
		if err == nil && len(intermediate) > 0 {
			slog.Info("processing intermediate(s)")
			// Process Intermediate
			iBlock, _ := pem.Decode(intermediate)
			if iBlock == nil {
				slog.Info("intermediate is raw DER; wrapping")
				pem.Encode(&pemChain,
					&pem.Block{Type: "CERTIFICATE", Bytes: intermediate})
			} else {
				slog.Info("intermediate is PEM; preserving blob")
				pemChain.Write(intermediate)
			}
		} else if err != nil {
			slog.Warn("could not read configured intermediate", "err", err)
		} else if len(intermediate) == 0 {
			// unexpected, but as leaf exists, just issue a warning
			slog.Info("intermediate cert source returned no data; continuing with leaf only")
		}
	} else if leafIsChain {
		slog.Info("leaf already contains a chain; skipping intermediate check")
	}

	finalPEM := pemChain.String()
	certCount := strings.Count(finalPEM, "-----BEGIN CERTIFICATE-----")

	slog.Info("resolved IDevId certificate chain",
		"size_bytes", len(finalPEM),
		"cert_count", certCount)

	return nil, []byte(finalPEM), nil
}

// ResolveAndSignData signs arbitrary byte data using the IDevID credential.
// It handles both simulation (RSA) and production (TPM) signing paths.
func ResolveAndSignData(idevidPriv *rsa.PrivateKey, data []byte) ([]byte, error) {
	if idevidPriv != nil {
		slog.Info("using simulation IDevID for signing challenge data")
		return signDataWithKey(idevidPriv, data)
	}

	slog.Info("accessing hardware TPM for IDevID signing")

	tpm, err := linuxtpm.Open(DefaultTPMPath)
	if err != nil {
		return nil, fmt.Errorf("could not open TPM device: %w", err)
	}
	defer tpm.Close()

	// Load the IDevID context via the platform-specific method
	keyHandle, err := ReadIDevIDContext(tpm)
	if err != nil {
		return nil, fmt.Errorf("failed to load IDevID context: %w", err)
	}

	defer func() {
		if _, err := (tpm2.FlushContext{FlushHandle: keyHandle}).Execute(tpm); err != nil {
			slog.Warn("failed to flush IDevID handle from TPM",
				"handle", fmt.Sprintf("0x%08X", keyHandle), "err", err)
		}
	}()

	slog.Info("IDevID handle loaded for signing",
		"handle", fmt.Sprintf("0x%08X", keyHandle))

	signedData, err := signDataWithTPM(tpm, keyHandle, data)
	if err != nil {
		return nil, fmt.Errorf("failed to sign challenge data via TPM: %w", err)
	}

	slog.Info("challenge data signed successfully",
		"size_bytes", len(signedData))
	return signedData, nil
}

// signDataWithTPM signs a digest using the TPM and returns the DER encoded R|S signature.
// This is an internal helper used when in Production mode.
func signDataWithTPM(t transport.TPM,
	keyHandle tpm2.TPMHandle,
	dataToSign []byte) ([]byte, error) {
	// Prepare SHA-384 digest (Standard for Arista P-384 IDevID)
	digest := sha512.Sum384(dataToSign)

	// Configure the Signing Command
	signCmd := tpm2.Sign{
		KeyHandle: tpm2.NamedHandle{Handle: keyHandle},
		Digest:    tpm2.TPM2BDigest{Buffer: digest[:]},
		InScheme: tpm2.TPMTSigScheme{
			Scheme: tpm2.TPMAlgECDSA,
			Details: tpm2.NewTPMUSigScheme(
				tpm2.TPMAlgECDSA,
				&tpm2.TPMSSchemeHash{HashAlg: tpm2.TPMAlgSHA384},
			),
		},
		Validation: tpm2.TPMTTKHashCheck{
			Tag:       tpm2.TPMSTHashCheck,
			Hierarchy: tpm2.TPMRHNull,
		},
	}

	resp, err := signCmd.Execute(t)
	if err != nil {
		slog.Error("tpm sign operation failed", "error", err)
		return nil, fmt.Errorf("tpm sign operation failed: %w", err)
	}

	// Extract Signature R and S
	eccSig, err := resp.Signature.Signature.ECDSA()
	if err != nil {
		return nil, fmt.Errorf("failed to extract ECDSA components from TPM response: %w", err)
	}

	// encode in DER format
	r := new(big.Int).SetBytes(eccSig.SignatureR.Buffer)
	s := new(big.Int).SetBytes(eccSig.SignatureS.Buffer)

	derSig, err := asn1.Marshal(ecdsaSignature{R: r, S: s})
	if err != nil {
		return nil, fmt.Errorf("failed to encode DER: %w", err)
	}

	return derSig, nil
}

// IsIDevIDAvailable checks whether IDevId credentials are accessible
// without fully loading them. Used for hardware profile auto-detection.
func IsIDevIDAvailable() bool {
	target := GetIDevIDTargetInfo()

	// Check if leaf cert file exists on disk
	if target.LeafFile != "" {
		if _, err := os.Stat(target.LeafFile); err == nil {
			slog.Debug("IDevID available via file", "path", target.LeafFile)
			return true
		}
	}

	// Check if IDevID context file exists
	if _, err := os.Stat(IDevIdContextPath); err == nil {
		slog.Debug("IDevID available via context file", "path", IDevIdContextPath)
		return true
	}

	// Try reading the leaf cert NV index from TPM
	if target.LeafIndex != 0 {
		tpmDevice, err := linuxtpm.Open(DefaultTPMPath)
		if err != nil {
			slog.Debug("TPM not available for IDevID check", "err", err)
			return false
		}
		defer tpmDevice.Close()

		readPub := tpm2.NVReadPublic{
			NVIndex: tpm2.TPMHandle(target.LeafIndex),
		}
		if _, err := readPub.Execute(tpmDevice); err == nil {
			slog.Debug("IDevID available via TPM NV index",
				"index", fmt.Sprintf("0x%08X", target.LeafIndex))
			return true
		}
	}

	return false
}
