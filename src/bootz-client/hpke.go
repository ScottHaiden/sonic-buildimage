// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"crypto/ecdh"
	"crypto/hpke"
	"fmt"
	"log/slog"
)

// GenerateX25519KeyPair generates an X25519 key pair for HPKE.
// Returns the HPKE private key and the 32-byte raw public key.
func GenerateX25519KeyPair() (hpke.PrivateKey, []byte, error) {
	kem := hpke.DHKEM(ecdh.X25519())
	privKey, err := kem.GenerateKey()
	if err != nil {
		return nil, nil, fmt.Errorf("failed to generate X25519 key pair: %w", err)
	}

	pubBytes := privKey.PublicKey().Bytes()

	slog.Info("generated X25519 key pair", "pub_key_len", len(pubBytes))
	return privKey, pubBytes, nil
}

// DecryptHPKE decrypts data using HPKE base mode with
// DHKEM(X25519, HKDF-SHA256) + HKDF-SHA256 + AES-256-GCM.
// No info or AAD, matching the C++ decryptDataX25519() implementation.
func DecryptHPKE(privKey hpke.PrivateKey, encapsulatedKey, encryptedData []byte) ([]byte, error) {
	recipient, err := hpke.NewRecipient(
		encapsulatedKey,
		privKey,
		hpke.HKDFSHA256(),
		hpke.AES256GCM(),
		nil, // no info
	)
	if err != nil {
		return nil, fmt.Errorf("HPKE decapsulation failed: %w", err)
	}

	plaintext, err := recipient.Open(nil, encryptedData) // no AAD
	if err != nil {
		return nil, fmt.Errorf("HPKE decryption failed: %w", err)
	}

	slog.Info("HPKE decryption successful",
		"encrypted_len", len(encryptedData),
		"decrypted_len", len(plaintext))
	return plaintext, nil
}
