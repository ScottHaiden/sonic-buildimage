// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"context"
	"crypto/hpke"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"fmt"
	"log/slog"
	"time"

	"github.com/google/go-tpm/tpm2"
	attestz "github.com/openconfig/attestz/proto/tpm_enrollz"
	bpb "github.com/openconfig/bootz/proto/bootz"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/protobuf/proto"
)

// BootzAttemptFunc defines the function signature for provisioning or reporting actions.
type BootzAttemptFunc func(
	context.Context,
	*Config,
	string,
	*bpb.ChassisDescriptor,
	*bpb.ControlCardState) error

// ConnectToBootz attempts to establish a TLS connection to a specific address.
// Don't present a cert and always accept the server cert.
// handles both IPv4 and IPv6 addresses
func ConnectToBootz(cfg *Config, addr string) (*grpc.ClientConn, error) {
	slog.Info("attempting to connect to bootz server", "address", addr)
	tlsConfig := &tls.Config{InsecureSkipVerify: true}

	// Use a timeout to avoid hanging forever on a dead IP
	ctx, cancel := context.WithTimeout(context.Background(), cfg.ConnTimeout)
	defer cancel()

	conn, err := grpc.DialContext(ctx, addr,
		grpc.WithTransportCredentials(credentials.NewTLS(tlsConfig)),
		grpc.WithBlock(), // Wait for the connection to actually establish
	)
	if err != nil {
		return nil, fmt.Errorf("connection failed to %s: %w", addr, err)
	}
	return conn, nil
}

// AuthenticateStream handles the IDevID identity and nonce challenge exchange.
// It returns an authenticated stream and the resolved public cert string.
func AuthenticateStream(
	ctx context.Context,
	cfg *Config,
	c bpb.BootstrapClient,
	idevidPriv *rsa.PrivateKey,
	initialReq *bpb.BootstrapStreamRequest,
) (bpb.Bootstrap_BootstrapStreamClient, error) {

	slog.Info("starting bootz stream")
	stream, err := c.BootstrapStream(ctx)
	if err != nil {
		return nil, fmt.Errorf("failed to start bootstrap stream: %w", err)
	}

	// Send the Initial Request (Identity + Request Type)
	slog.Info("sending initial bootstrap stream request")
	if err := stream.Send(initialReq); err != nil {
		return nil, fmt.Errorf("failed to send initial request: %w", err)
	}

	// Receive Nonce Challenge from server
	challengeResp, err := stream.Recv()
	if err != nil {
		return nil, fmt.Errorf("failed to receive challenge: %w", err)
	}
	challenge := challengeResp.GetChallenge()
	if challenge == nil {
		return nil, fmt.Errorf("expected challenge, got %v", challengeResp)
	}

	// Sign the Nonce
	signedNonce, err := ResolveAndSignData(idevidPriv, []byte(challenge.GetNonce()))
	if err != nil {
		return nil, fmt.Errorf("failed to sign nonce: %w", err)
	}

	// Send the Signed Nonce back to the server
	authResp := &bpb.BootstrapStreamRequest{
		Type: &bpb.BootstrapStreamRequest_Response_{
			Response: &bpb.BootstrapStreamRequest_Response{
				Type: &bpb.BootstrapStreamRequest_Response_NonceSigned{
					NonceSigned: signedNonce,
				},
			},
		},
	}

	if err := stream.Send(authResp); err != nil {
		return nil, fmt.Errorf("failed to send signed nonce: %w", err)
	}

	return stream, nil
}

// resolveV1Identity builds the identity used to authenticate a V1 stream and
// returns the private key needed for an IDevID challenge. TPM HMAC challenges
// use an identity marker and do not require an IDevID private key.
func resolveV1Identity(cfg *Config) (*bpb.Identity, *rsa.PrivateKey, error) {
	if cfg.ResolvedHwProfile == HwProfileTPM20NoIDevID {
		slog.Info("using TPM 2.0 without IDevId identity (V1)")
		// For the HMAC authentication flow, tpm20_ek_pub selects the identity
		// type; the server does not interpret or compare its contents. Keep the
		// conventional marker used by the C++ ZeroTouch client.
		return &bpb.Identity{
			Type: &bpb.Identity_Tpm20EkPub{Tpm20EkPub: []byte("ek_pub")},
		}, nil, nil
	}

	idevidPriv, idevidPub, err := ResolveIDevID(cfg.IdevidCertFile, cfg.IdevidKeyFile)
	if err != nil {
		return nil, nil, fmt.Errorf("resolve idevid: %w", err)
	}
	return &bpb.Identity{
		Type: &bpb.Identity_IdevidCert{IdevidCert: string(idevidPub)},
	}, idevidPriv, nil
}

// validateV1ChallengeProfile ensures the server selected the challenge type
// advertised by this device's identity. In particular, a nil idevidPriv is
// valid for a hardware-backed IDevID, so it cannot be used to detect a profile
// mismatch at the signing layer.
func validateV1ChallengeProfile(
	profile HwProfile,
	challenge *bpb.BootstrapStreamResponseV1_ChallengeRequest,
) error {
	switch {
	case challenge == nil:
		return fmt.Errorf("missing V1 challenge request")
	case challenge.GetTpm20Idevid() != nil:
		if profile != HwProfileTPM20IDevID {
			return fmt.Errorf("received TPM 2.0 IDevID challenge for hardware profile %q", profile)
		}
	case challenge.GetTpm20Hmac() != nil:
		if profile != HwProfileTPM20NoIDevID {
			return fmt.Errorf("received TPM 2.0 HMAC challenge for hardware profile %q", profile)
		}
	default:
		return fmt.Errorf("unsupported V1 challenge type: %v", challenge)
	}
	return nil
}

// AuthenticateStreamV1 handles the V1.0 challenge-response exchange.
// It opens a BootstrapStreamV1 stream, sends the initial request, receives
// the challenge (IDevID nonce or TPM 2.0 HMAC), generates X25519 keys,
// constructs a TransportKey, and sends back the appropriate challenge response.
// The initial request may be a bootstrap request or a report status request.
// Returns the authenticated stream and the HPKE private key needed for decryption.
func AuthenticateStreamV1(
	ctx context.Context,
	cfg *Config,
	client bpb.BootstrapClient,
	idevidPriv *rsa.PrivateKey,
	initialReq *bpb.BootstrapStreamRequestV1,
) (bpb.Bootstrap_BootstrapStreamV1Client, hpke.PrivateKey, error) {

	slog.Info("starting bootz V1 stream")
	stream, err := client.BootstrapStreamV1(ctx)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to start V1 bootstrap stream: %w", err)
	}

	// Send initial request
	slog.Info("sending V1 initial stream request")
	if err := stream.Send(initialReq); err != nil {
		return nil, nil, fmt.Errorf("failed to send V1 initial request: %w", err)
	}

	// Receive challenge request
	resp1, err := stream.Recv()
	if err != nil {
		return nil, nil, fmt.Errorf("failed to receive V1 challenge: %w", err)
	}
	challengeReq := resp1.GetChallengeRequest()
	if challengeReq == nil {
		return nil, nil, fmt.Errorf("expected V1 challenge_request, got %v", resp1)
	}
	if err := validateV1ChallengeProfile(cfg.ResolvedHwProfile, challengeReq); err != nil {
		return nil, nil, err
	}

	// Generate X25519 key pair for HPKE (used by all challenge types)
	hpkePrivKey, x25519PubKey, err := GenerateX25519KeyPair()
	if err != nil {
		return nil, nil, err
	}

	// Dispatch based on challenge type
	var challengeResponse *bpb.BootstrapStreamRequestV1_ChallengeResponse

	if tpm20Idevid := challengeReq.GetTpm20Idevid(); tpm20Idevid != nil {
		challengeResponse, err = handleV1IDevIDChallenge(
			idevidPriv, tpm20Idevid, x25519PubKey)
	} else if tpm20Hmac := challengeReq.GetTpm20Hmac(); tpm20Hmac != nil {
		challengeResponse, err = handleV1HMACChallenge(
			tpm20Hmac, x25519PubKey)
	}

	if err != nil {
		return nil, nil, err
	}

	// Send challenge response
	req2 := &bpb.BootstrapStreamRequestV1{
		Type: &bpb.BootstrapStreamRequestV1_ChallengeResponse_{
			ChallengeResponse: challengeResponse,
		},
	}
	if err := stream.Send(req2); err != nil {
		return nil, nil, fmt.Errorf("failed to send V1 challenge response: %w", err)
	}

	return stream, hpkePrivKey, nil
}

// handleV1IDevIDChallenge builds a V1 IDevID challenge response.
// The server sends a nonce; client copies it into the TransportKey and sign with IDevID.
func handleV1IDevIDChallenge(
	idevidPriv *rsa.PrivateKey,
	challenge *bpb.BootstrapStreamResponseV1_ChallengeRequest_ChallengeRequestTPM20IDevID,
	x25519PubKey []byte,
) (*bpb.BootstrapStreamRequestV1_ChallengeResponse, error) {

	challengeNonce := challenge.GetNonce()
	slog.Info("received V1 TPM20 IDevID challenge", "nonce_len", len(challengeNonce))

	transportKey := &bpb.TransportKey{
		CipherSuite: bpb.HPKECipherSuite_HPKE_CIPHER_SUITE_X25519_HKDF_SHA256_HKDF_SHA256_AES_256_GCM,
		PublicKey:   x25519PubKey,
		Nonce:       challengeNonce,
	}

	serializedTransportKey, err := proto.Marshal(transportKey)
	if err != nil {
		return nil, fmt.Errorf("failed to serialize TransportKey: %w", err)
	}

	signature, err := ResolveAndSignData(idevidPriv, serializedTransportKey)
	if err != nil {
		return nil, fmt.Errorf("failed to sign TransportKey: %w", err)
	}

	return &bpb.BootstrapStreamRequestV1_ChallengeResponse{
		Type: &bpb.BootstrapStreamRequestV1_ChallengeResponse_Tpm20Idevid{
			Tpm20Idevid: &bpb.BootstrapStreamRequestV1_ChallengeResponse_ChallengeResponseTPM20IDevID{
				SerializedTransportKey: serializedTransportKey,
				Signature:              signature,
			},
		},
	}, nil
}

// handleV1HMACChallenge builds a V1 HMAC challenge response. The server sends
// an encrypted HMAC key, which is imported into the TPM and used to sign a
// certification of the IAK. A digest of the serialized TransportKey is included
// as qualifyingData to bind the certification to the HPKE transport key.
func handleV1HMACChallenge(
	challenge *bpb.BootstrapStreamResponseV1_ChallengeRequest_ChallengeRequestTPM20HMAC,
	x25519PubKey []byte,
) (*bpb.BootstrapStreamRequestV1_ChallengeResponse, error) {
	if challenge == nil {
		return nil, fmt.Errorf("missing TPM 2.0 HMAC challenge request")
	}
	hmacChallenge := challenge.GetHmacEncrypted()
	if hmacChallenge == nil {
		return nil, fmt.Errorf("missing encrypted TPM 2.0 HMAC challenge")
	}

	keyType := challenge.GetKeyType()
	slog.Info("received V1 TPM20 HMAC challenge",
		"key_type", keyType,
		"public_key_len", len(hmacChallenge.GetHmacPubKey()),
		"duplicate_len", len(hmacChallenge.GetDuplicate()),
		"symmetric_seed_len", len(hmacChallenge.GetInSymSeed()))

	var parent string
	switch keyType {
	case attestz.Key_KEY_EK:
		parent = "EK"
	case attestz.Key_KEY_PPK:
		parent = "PPK"
	default:
		return nil, fmt.Errorf("unsupported HMAC key type: %v", keyType)
	}

	// Build TransportKey (nonce not populated for HMAC per proto spec)
	transportKey := &bpb.TransportKey{
		CipherSuite: bpb.HPKECipherSuite_HPKE_CIPHER_SUITE_X25519_HKDF_SHA256_HKDF_SHA256_AES_256_GCM,
		PublicKey:   x25519PubKey,
	}

	serializedTransportKey, err := proto.Marshal(transportKey)
	if err != nil {
		return nil, fmt.Errorf("failed to serialize TransportKey: %w", err)
	}

	// Build the complete TPM2B_DATA qualifyingData wire structure per the
	// protocol specification. Its buffer is a TPMT_HA containing the digest of
	// the serialized TransportKey.
	transportKeyHash := sha256.Sum256(serializedTransportKey)
	qualifyingData := tpm2.Marshal(tpm2.TPM2BData{
		Buffer: tpm2.Marshal(tpm2.TPMTHA{
			HashAlg: tpm2.TPMAlgSHA256,
			Digest:  transportKeyHash[:],
		}),
	})

	slog.Info("processing TPM 2.0 HMAC challenge", "parent", parent)
	slog.Debug("HMAC certify qualifyingData",
		"transport_key_len", len(serializedTransportKey),
		"qualifying_data_len", len(qualifyingData),
		"hash_hex", fmt.Sprintf("%x", transportKeyHash))

	hmacResp, err := processTPMImportCertifyChallenge(
		parent,
		hmacChallenge.GetHmacPubKey(),
		hmacChallenge.GetDuplicate(),
		hmacChallenge.GetInSymSeed(),
		qualifyingData)
	if err != nil {
		return nil, fmt.Errorf("HMAC challenge processing failed: %w", err)
	}

	return &bpb.BootstrapStreamRequestV1_ChallengeResponse{
		Type: &bpb.BootstrapStreamRequestV1_ChallengeResponse_Tpm20Hmac{
			Tpm20Hmac: &bpb.BootstrapStreamRequestV1_ChallengeResponse_ChallengeResponseTPM20HMAC{
				SerializedTransportKey: serializedTransportKey,
				Hmac:                   hmacResp,
			},
		},
	}, nil
}

// ExecuteWithRetry orchestrates the connection attempts across all configured bootzAddresses
// for either provisioning or reporting. It derives a watchdog context from the provided
// maxDuration to enforce a strict global timeout across all operations, including
// network I/O, clock synchronization, and backoff periods.
//
// The function performs an exponential backoff (capped at 5 minutes) between full
// address-cycle retries. It returns nil upon a successful execution of attemptFunc,
// or a wrapped context error if the global deadline is exceeded or the parent
// context is cancelled.
func ExecuteWithRetry(ctx context.Context,
	cfg *Config,
	chassis *bpb.ChassisDescriptor,
	card *bpb.ControlCardState,
	attemptFunc BootzAttemptFunc) error {

	// Filter out invalid Uri schemes and normalize URIs to host:port
	cfg.BootzAddresses = DeduplicateStrings(
		FilterAndNormalizeBootzAddresses(cfg.BootzAddresses))
	if len(cfg.BootzAddresses) == 0 {
		return fmt.Errorf("no valid bootz server addresses available")
	}

	// Create a watchdog context derived from the parent context.
	// This ensures all operation  (NTP, gRPC, sleeps) respect the global limit and
	// remain responsive to parent cancellation (e.g., a manual shutdown signal).
	watchdogCtx, cancel := context.WithTimeout(ctx, cfg.MaxDuration)
	defer cancel()

	// Perform one-time setup (NTP/Addressing)
	// Clean up NTP Addresses and try clock-sync (only need to sync clock once)
	if len(cfg.NtpServers) == 0 {
		slog.Info("no NTP servers provided, skipping clock sync")
	} else {
		cfg.NtpServers = DeduplicateStrings(cfg.NtpServers)

		// If clock-sync fails, continue regardless as device clock may be correct
		if err := ClockSync(watchdogCtx, cfg); err != nil {
			slog.Warn("clock sync failed, continuing",
				"servers", cfg.NtpServers,
				"err", err)
		}
	}

	startTime := time.Now()
	backoff := 5 * time.Second
	cycle := 1

	for {
		// Try every address in the current cycle
		for i, addr := range cfg.BootzAddresses {
			// Check if context expired before starting work
			if watchdogCtx.Err() != nil {
				return fmt.Errorf("failed to %s: %w",
					cfg.Mode, watchdogCtx.Err())
			}

			slog.Info(cfg.Mode+"ing attempt",
				"attempt", i+1,
				"address", addr,
				"elapsed", time.Since(startTime).Truncate(time.Second),
			)

			if err := attemptFunc(watchdogCtx, cfg, addr, chassis, card); err == nil {
				return nil // Success
			} else {
				slog.Error(cfg.Mode+" attempt failed",
					"address", addr,
					"error", truncateMsgParam(err.Error(), logMsgParamMaxLen))
			}
		}

		slog.Info("cycle failed, retrying", "cycle", cycle, "backoff", backoff)
		cycle += 1
		LogBanner("Cycle %d failed, retrying in %s", cycle, backoff)

		// Sleep or Exit based on Context
		// allowing interrupted graceful shutdowns
		select {
		case <-watchdogCtx.Done():
			// This triggers immediately if maxDuration is reached OR
			// if the parent context was cancelled.
			return fmt.Errorf("global timeout reached during %s: %w",
				cfg.Mode, watchdogCtx.Err())
		case <-time.After(backoff):
			// Exponential backoff logic & continue to next iteration
			backoff *= 2
			if backoff > 5*time.Minute {
				backoff = 5 * time.Minute
			}
		}
	}
}
