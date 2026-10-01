// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.
//go:build !eos

package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"strings"

	"github.com/google/go-tpm/tpm2"
	"github.com/google/go-tpm/tpm2/transport"
	attestz "github.com/openconfig/attestz/proto/tpm_enrollz"
)

const (
	PlatformName = "SONiC"

	// Sonic cert definitions
	SonicIDevIDLeafCertIndex  = 0x01C90001         // IDevID Leaf cert NV Index
	SonicIDevIDInterCertIndex = 0x01C90100         // IDevID intermediate cert NV index
	SonicCertPath             = "/etc/sonic/keys"  // IDevid cert file directory
	SonicIDevIDLeafCertFile   = "idevid-chain.crt" // IDevID Leaf cert file
	SonicIDevIDInterCertFile  = ""                 // IDevID intermediate cert file

	// Manuf root cert for verifying ownership-voucher signatures
	SonicManufCertFile = "/etc/certs/ARISTA_ROOT_CA.crt"

	// ImagePath is where the downloaded image is stored on SONiC.
	ImagePath = bootzRuntimeDir + "/downloaded_image.bin"

	// VendorConfigPath is the SONiC configuration database path.
	VendorConfigPath = "/etc/sonic/config_db.json"

	// tpm2ImportCertifyPath is empty because SONiC does not support TPM 2.0
	// hardware authentication without an IDevID.
	tpm2ImportCertifyPath = ""

	// DefaultBootstrapJsonDir is where the bootstrap JSON artifact is written on SONiC.
	// (persistent folder required)
	DefaultBootstrapJsonDir = "/host/bootz"
)

// GetDefaultBootzProtocol returns the default Bootz protocol for SONiC.
func GetDefaultBootzProtocol() string {
	return "v1.0"
}

// IsSonicSupported returns true because this binary was built for SONiC.
func IsSonicSupported() bool {
	return true
}

// IsTPM20WithoutIDevIDSupported reports whether this target supports the TPM 2.0
// EK/PPK hardware-authentication flow without an IDevID.
func IsTPM20WithoutIDevIDSupported() bool {
	return false
}

// processTPMImportCertifyChallenge reports that TPM 2.0 hardware authentication
// without an IDevID is unavailable on SONiC.
func processTPMImportCertifyChallenge(
	_ string,
	_, _, _, _ []byte,
) (*attestz.HMACChallengeResponse, error) {
	return nil, fmt.Errorf("TPM 2.0 without IDevID is not supported on SONiC")
}

// GetTargetInfo populates platform specific config structure
func GetIDevIDTargetInfo() IDevIDTarget {
	return IDevIDTarget{
		LeafIndex:  SonicIDevIDLeafCertIndex,
		InterIndex: SonicIDevIDInterCertIndex,
		LeafFile:   JoinIfNotEmpty(SonicCertPath, SonicIDevIDLeafCertFile),
		InterFile:  JoinIfNotEmpty(SonicCertPath, SonicIDevIDInterCertFile),
		Name:       "SONiC",
	}
}

// GetManufTargetInfo populates platform specific config structure
func GetManufTargetInfo() ManufTarget {
	return ManufTarget{
		ManufCertFile: SonicManufCertFile,
		Name:          "SONiC",
	}
}

// ReadCurrentVersion attempts to retrieve the SONiC version string.
// It first checks for the existence of the SONiC version config file.
// If found, it runs 'sonic-cfggen' to get the version.
// Returns a default value if not running on SONiC or if the command fails.
func ReadCurrentVersion() string {
	const versionFile = "/etc/sonic/sonic_version.yml"

	// Execute sonic-cfggen to get the build version
	// -v flag queries the variable 'build_version' from the version file
	out, err := exec.Command("sonic-cfggen", "-v", "build_version", "-y", versionFile).Output()
	if err != nil {
		// If the command fails, try a simpler fallback (caching version file)
		return "SONiC-Unknown-Version"
	}

	// Clean up the output (remove newlines/spaces)
	version := strings.TrimSpace(string(out))
	if version == "" {
		return "SONiC-Development-Build"
	}

	return version
}

// GetDefaultNTPBinary gets the default NTPD binary
func GetDefaultNTPBinary() string {
	return ntpBinaryChronyd
}

// GetDefaultChassisScript returns the default chassis discovery method for SONiC.
func GetDefaultChassisScript() string {
	return "SELF"
}

// GetChassisScriptUsage returns the platform-specific help text for --chassis-script.
func GetChassisScriptUsage() string {
	return "Chassis override: Path to a script that returns the chassis descriptor, " +
		"or 'SELF' to read from " + defaultInventoryJSONPath + "."
}

// GetDefaultBootstrapJsonHandler returns the platform default handler for SONiC.
// TODO: set a real default when a SONiC handler is available.
func GetDefaultBootstrapJsonHandler() string {
	return ""
}

// GetDefaultPlatformConfigFile returns the target startup configuration path.
func GetDefaultPlatformConfigFile() string {
	return VendorConfigPath
}

// GetDefaultSendFinalReport returns false on SONiC.
func GetDefaultSendFinalReport() bool {
	return false
}

// ShouldRemoveImageAfterInstall returns true on SONiC because
// sonic-installer copies the image into its own image management.
func ShouldRemoveImageAfterInstall() bool {
	return true
}

// ReadIDevIDContext reads the TPM IDevID context from the
// pre-determined file on disk and loads it.
func ReadIDevIDContext(t transport.TPM) (tpm2.TPMHandle, error) {
	ctxFileData, err := os.ReadFile(IDevIdContextPath)
	if err != nil {
		return 0, fmt.Errorf("failed to read context file: %w", err)
	}

	if len(ctxFileData) < 18 { // 16 (Header) + 2 (Blob Size)
		return 0, fmt.Errorf("context file too small")
	}
	slog.Info("successfully read context file",
		"path", IDevIdContextPath, "bytes", len(ctxFileData))

	// The TPM Header (Sequence, Handle, Hierarchy)
	seq := binary.BigEndian.Uint64(ctxFileData[0:8])
	hnd := binary.BigEndian.Uint32(ctxFileData[8:12])
	hie := binary.BigEndian.Uint32(ctxFileData[12:16])

	// The ContextBlob starts at index 16.
	// Index 16-17 is the size. Skip these 2 bytes
	// because the go-tpm library adds them automatically.
	actualData := ctxFileData[18:]

	loadCmd := tpm2.ContextLoad{
		Context: tpm2.TPMSContext{
			Sequence:    seq,
			SavedHandle: tpm2.TPMHandle(hnd),
			Hierarchy:   tpm2.TPMHandle(hie),
			ContextBlob: tpm2.TPM2BContextData{
				Buffer: actualData,
			},
		},
	}

	// Execute the load command
	loadRsp, err := loadCmd.Execute(t)
	if err != nil {
		return 0, fmt.Errorf("TPM context load failed (DataLen=%d): %w",
			len(actualData), err)
	}
	return loadRsp.LoadedHandle, nil
}

// PlatformReboot triggers a system restart.
// On SONiC this is the standard reboot mechanism.
func PlatformReboot() error {
	slog.Info("executing SONiC reboot", "command", "reboot")
	cmd := exec.Command("reboot")
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("failed to trigger SONiC reboot: %v, output: %s", err, string(output))
	}
	return nil
}

// ExecuteSelfExtractingInstaller runs the downloaded image as a self-extracting binary and returns no output log path.
func ExecuteSelfExtractingInstaller(ctx context.Context, localPath string) (retCmd *exec.Cmd, retOutputLogPath string, retErr error) {
	slog.Info("preparing self-extracting image file", "path", localPath)
	if err := os.Chmod(localPath, 0755); err != nil {
		return nil, "", fmt.Errorf("chmod +x failed: %w", err)
	}
	slog.Info("executing self-extracting installer", "path", localPath)
	return exec.CommandContext(ctx, localPath), "", nil
}

// ExecuteInstallManager runs the downloaded image installer at localPath via a
// call to install manager and returns the path to the output result.
func ExecuteInstallManager(ctx context.Context, localPath string) (retCmd *exec.Cmd, retOutputLogPath string, retErr error) {
	// Install Manager requires us to specify an os update result path, but bootz
	// client does not examine it; it only checks the exit code for success or
	// failure, so we'll give it a temp file and then delete it here.
	installManagerUpdateResult, err := os.CreateTemp("", "installManagerUpdateResult.*.pbascii")
	// If we failed to get a tempfile, or we failed to close the FD for it,
	if err != nil {
		return nil, "", err
	}
	if err := installManagerUpdateResult.Close(); err != nil {
		return nil, "", err
	}
	cmd := []string{"sudo", "install_manager",
		"--os_update_path", localPath,
		"--os_update_result_path", installManagerUpdateResult.Name(),
		"--skip_config_migration", "true",
	}
	slog.Info("executing install_manager command", "command", cmd)
	return exec.CommandContext(ctx, cmd[0], cmd[1:]...), installManagerUpdateResult.Name(), nil
}
