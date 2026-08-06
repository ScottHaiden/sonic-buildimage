// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"fmt"
	"log/slog"
	"os"
)

// HwProfile represents the hardware security profile of the device.
type HwProfile int

const (
	HwProfileUnknown       HwProfile = iota
	HwProfileTPM20IDevID             // TPM 2.0 with IDevId
	HwProfileTPM20NoIDevID           // TPM 2.0 without IDevId
)

func (p HwProfile) String() string {
	switch p {
	case HwProfileTPM20IDevID:
		return "tpm20-idevid"
	case HwProfileTPM20NoIDevID:
		return "tpm20-no-idevid"
	default:
		return "unknown"
	}
}

// ParseHwProfile converts a CLI flag string to a HwProfile value.
func ParseHwProfile(s string) (HwProfile, error) {
	switch s {
	case "tpm20-idevid":
		return HwProfileTPM20IDevID, nil
	case "tpm20-no-idevid":
		return HwProfileTPM20NoIDevID, nil
	case "auto":
		return HwProfileUnknown, nil
	default:
		return HwProfileUnknown, fmt.Errorf(
			"invalid hw-profile %q; must be 'auto', 'tpm20-idevid', or 'tpm20-no-idevid'", s)
	}
}

// validateProtocolForProfile enforces protocol requirements that depend on the
// selected (or auto-detected) hardware profile.
func validateProtocolForProfile(profile HwProfile, protocol string) error {
	if profile == HwProfileTPM20NoIDevID && protocol != "v1.0" {
		return fmt.Errorf("hardware profile %q requires Bootz protocol %q (got %q)",
			profile, "v1.0", protocol)
	}
	return nil
}

// detectHwProfile probes the local system to determine the hardware profile.
// Priority: IDevId simulation files > IDevId on disk/TPM > TPM 2.0 device > unknown.
func detectHwProfile(cfg *Config) HwProfile {
	if cfg.IdevidCertFile != "" && cfg.IdevidKeyFile != "" {
		slog.Debug("IDevId simulation files provided",
			"cert", cfg.IdevidCertFile, "key", cfg.IdevidKeyFile)
		return HwProfileTPM20IDevID
	}

	if IsIDevIDAvailable() {
		slog.Debug("IDevId credentials detected on platform")
		return HwProfileTPM20IDevID
	}

	if _, err := os.Stat(DefaultTPMPath); err == nil {
		slog.Debug("TPM 2.0 device found without IDevId",
			"device", DefaultTPMPath)
		return HwProfileTPM20NoIDevID
	}

	slog.Warn("no TPM device or IDevId credentials found")
	return HwProfileUnknown
}

// ResolveHwProfile determines the hardware profile using the requested profile.
// If requestedProfile is "auto" (default), it auto-detects using cfg; otherwise
// it uses the requested override. It returns an error if the profile cannot be
// determined.
func ResolveHwProfile(cfg *Config, requestedProfile string) (HwProfile, error) {
	profile, err := ParseHwProfile(requestedProfile)
	if err != nil {
		return HwProfileUnknown, err
	}

	if profile != HwProfileUnknown {
		slog.Info("hardware profile override", "profile", profile)
		return profile, nil
	}

	profile = detectHwProfile(cfg)
	if profile == HwProfileUnknown {
		return HwProfileUnknown, fmt.Errorf(
			"failed to detect hardware profile: " +
				"no IDevId credentials or TPM 2.0 device found. " +
				"Use --hw-profile to set explicitly")
	}

	return profile, nil
}
