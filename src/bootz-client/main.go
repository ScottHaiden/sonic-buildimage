// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

// Sonic Bootz client implementation for TPM 2.0 (with and without IDevId)
package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	flag "github.com/spf13/pflag"

	"log/slog"

	bpb "github.com/openconfig/bootz/proto/bootz"
)

// global consts
const (
	// bootzRuntimeDir stores transient bootz runtime artifacts.
	bootzRuntimeDir = "/run/bootz"

	// sonicVersionYaml is used to identify if this is a SONiC device
	sonicVersionYaml = "/etc/sonic/sonic_version.yml"

	// sonicInstallerLock is the global file-system lock used by the 'sonic-installer'
	// utility. This file must be  absent or unlocked before attempting
	// any SWI (Software Image) installation to avoid contention with native ZTP.
	sonicInstallerLock = "/run/sonic-installer.lock"

	// ztpServiceName is the systemd unit name for the native SONiC Zero Touch
	// Provisioning agent. This service must be stopped to release control of
	// the installer lock and ConfigDB during the Bootz flow.
	ztpServiceName = "ztp.service"

	// selfExtractingSentinel triggers the platform's built-in install method.
	selfExtractingSentinel = "SELF"

	// For using install-manager
	installManagerSentinel = "INSTALL-MANAGER"

	// For reading chassis info from inventory file(json)
	chassisReadSentinel = "SELF"

	// bootstrapJsonFileName is the fixed filename written inside the bootstrap JSON directory.
	bootstrapJsonFileName = "bootstrap-data-response.json"
)

// global config struct
type Config struct {
	Verbose              bool
	InsecureBoot         bool
	BootzAddresses       []string
	NtpServers           []string
	NtpCmd               string
	NtpTimeout           time.Duration
	ChassisDescriptor    string
	ChassisScript        string
	PlatformConfigFile   string
	ConfigInstaller      string
	ImageFile            string
	InstallImageCmd      string
	IgnoreImageError     bool
	IdevidCertFile       string
	IdevidKeyFile        string
	ForceInstall         bool
	ManufCertFile        string
	ConnTimeout          time.Duration
	HttpConnectTimeout   time.Duration
	HttpDownloadTimeout  time.Duration
	MaxDuration          time.Duration
	AutoReboot           bool
	Mode                 string
	ReportMessages       []string
	SendFinalReport      bool
	BootstrapJsonDir     string
	BootstrapJsonHandler string
	SkipImageInstall     bool
	SilenceZTP           bool
	VoucherValidity      bool
	BootzProtocol        string
	ResolvedHwProfile    HwProfile
}

// BootzContext encapsulates the active state of a Bootstrapping session.
// It maintains the long-lived gRPC bidirectional stream and the hardware
// metadata required to identify the device to the Bootz server.
type BootzContext struct {
	// stream is the V0.6 bidirectional gRPC channel.
	stream bpb.Bootstrap_BootstrapStreamClient

	// streamV1 is the V1.0 bidirectional gRPC channel (nil when using V0.6).
	streamV1 bpb.Bootstrap_BootstrapStreamV1Client

	// encryptedBootstrapData holds the V1 ciphertext for signature verification.
	// In V1, response_signature covers the encrypted data, not the plaintext.
	encryptedBootstrapData []byte

	// chassis contains the hardware-specific identifiers for this specific device.
	chassis *bpb.ChassisDescriptor

	// global config
	config *Config
}

// version info
var (
	version = "0.6.0" // Default, overridden from build script
)

// command-line args
var (
	insecureBoot = flag.BoolP(
		"insecure-boot", "r",
		false,
		"Start the client in non-secure mode.",
	)
	verbose = flag.BoolP(
		"verbose", "V",
		false,
		"Enable verbose logging with file and line numbers.",
	)
	bootzAddresses = flag.StringArrayP(
		"bootz-addr", "a",
		[]string{},
		"Bootz server address as host:port or bootz://host:port (repeatable).",
	)
	ntpServers = flag.StringArrayP(
		"ntp-addr", "n",
		[]string{},
		"List of NTP server addresses.",
	)
	ntpCmd = flag.StringP(
		"ntp-cmd", "N",
		"",
		"NTP override: Alternative program to invoke for NTP.",
	)
	ntpTimeout = flag.DurationP(
		"ntp-timeout", "w",
		10*time.Second,
		"Timeout for the NTP/Clock sync operation.",
	)
	chassisDescriptor = flag.StringP(
		"chassis-descriptor", "d",
		"",
		"Chassis override: JSON using the platform chassis schema.",
	)
	chassisScript = flag.StringP(
		"chassis-script", "s",
		GetDefaultChassisScript(),
		GetChassisScriptUsage(),
	)
	platformConfigFile = flag.StringP(
		"config-db", "c",
		GetDefaultPlatformConfigFile(),
		"Location of target startup config file.",
	)
	configInstaller = flag.StringP(
		"config-installer", "i",
		"",
		"Path to an executable to process/install the vendor configuration file.",
	)
	imageFile = flag.StringP(
		"image-file", "f",
		ImagePath,
		"Location of target image file",
	)
	installImageCmd = flag.StringP(
		"install-cmd", "I",
		installManagerSentinel,
		"Install override: path to an alternative program for image install, "+
			"or a special keyword for specific behavior. "+
			"use 'SELF' for self-extraction; "+
			"use 'INSTALL-MANAGER' or leave empty for install_manager.",
	)
	ignoreImageError = flag.BoolP(
		"ignore-image-error", "G",
		false,
		"Continue provisioning even if OS image download fails.",
	)
	idevidCertFile = flag.StringP(
		"idevid-public-cert", "E",
		"",
		"Identity override: Path to the IDevID public certificate file.",
	)
	idevidKeyFile = flag.StringP(
		"idevid-private-key", "K",
		"",
		"Identity override: Path to the IDevID private key file.",
	)
	forceInstall = flag.Bool(
		"force-install",
		false,
		"If true, perform install even if the image version matches the running version.",
	)
	manufCertFile = flag.StringP(
		"manuf-cert", "m",
		"",
		"Manufacturer cert override: Path to the manufacturer cert",
	)
	connTimeout = flag.DurationP(
		"timeout", "t",
		15*time.Second,
		"Timeout for each Bootz connection attempt.",
	)
	httpConnectTimeout = flag.DurationP(
		"http-connect-timeout", "C",
		10*time.Second,
		"Timeout for the initial HTTP connection attempt.",
	)
	httpDownloadTimeout = flag.DurationP(
		"http-download-timeout", "T",
		5*time.Minute,
		"Maximum time allowed for the entire image download.",
	)
	maxDuration = flag.DurationP(
		"max-duration", "x",
		1*time.Hour,
		"Total time for provisioning before forcing a reboot.",
	)
	autoReboot = flag.BoolP(
		"auto-reboot", "A",
		false,
		"Automatically reboot the device after a successful install or provisioning.",
	)
	mode = flag.StringP(
		"mode", "M",
		"provision",
		"Operation mode: 'provision' for full run, 'report' to send a status message.",
	)
	reportMessages = flag.StringArrayP(
		"report-message", "R",
		[]string{},
		fmt.Sprintf("Status and message pair. Format: '<status>%s<message>', where status is "+
			"one of %s, %s or %s.", StatusDelimiter, StatusInfo, StatusError, StatusComplete),
	)
	sendFinalReport = flag.BoolP(
		"send-final-report", "F",
		GetDefaultSendFinalReport(),
		fmt.Sprintf("Send a final 'SUCCESS' status report upon successful provisioning (default %v on %s).",
			GetDefaultSendFinalReport(), PlatformName),
	)
	bootstrapJsonDir = flag.StringP(
		"bootstrap-json-dir", "j",
		"",
		"Directory to write the received BootstrapDataResponse as "+bootstrapJsonFileName+".",
	)
	bootstrapJsonHandler = flag.StringP(
		"bootstrap-json-handler", "J",
		"",
		"Path to a binary to process bootstrap artifacts (use 'SELF' for platform default).",
	)
	showVersion = flag.BoolP(
		"version", "v",
		false,
		"Print version and exit",
	)
	skipImageInstall = flag.BoolP(
		"skip-image-install", "k",
		false,
		"Skip the image download and installation step.",
	)
	silenceZTP = flag.BoolP(
		"silence-ztp", "Z",
		false,
		"Silence competing ZTP services before starting.",
	)
	voucherValidity = flag.BoolP(
		"voucher-validity", "y",
		true,
		"Validate RFC 8366 'created-on' and 'expires-on' timestamps in the ownership voucher.",
	)
	bootzProtocol = flag.StringP(
		"bootz-protocol", "P",
		GetDefaultBootzProtocol(),
		fmt.Sprintf("Bootz protocol version: 'v0.6' or 'v1.0' (default: %s).", GetDefaultBootzProtocol()),
	)
	daemon = flag.BoolP(
		"daemon", "D",
		false,
		"Fork to background and write PID to "+pidFile+".",
	)
	hwProfile = flag.StringP(
		"hw-profile", "H",
		"auto",
		"Hardware profile: 'auto' (default), 'tpm20-idevid', or 'tpm20-no-idevid'.",
	)
	stop = flag.BoolP(
		"stop", "S",
		false,
		"Stop a running daemon by reading "+pidFile+" and sending SIGTERM.",
	)
	logFile = flag.StringP(
		"log-file", "L",
		defaultDaemonLogFile,
		"Log file path. Always used in daemon mode. In foreground mode, "+
			"enables dual logging to both console and file when explicitly set.",
	)
)

func printVersion() {
	fmt.Fprintf(os.Stderr, "bootz-client v%s\n", version)
	fmt.Fprintf(os.Stderr, "Copyright (c) 2026 Arista Networks. All rights reserved.\n")
}

// printCustomFlag is a helper function to print specific flags by name
func printCustomFlag(w io.Writer, names ...string) {
	for _, name := range names {
		f := flag.Lookup(name)
		if f == nil {
			continue
		}

		// Construct the flag name and shorthand part
		var namePart string
		if f.Shorthand != "" {
			namePart = fmt.Sprintf("-%s, --%s", f.Shorthand, f.Name)
		} else {
			namePart = fmt.Sprintf("    --%s", f.Name)
		}

		// Construct the usage part + default value
		usage := f.Usage
		if f.DefValue != "" && f.DefValue != "[]" && f.DefValue != "false" {
			usage = fmt.Sprintf("%s (default: %s)", usage, f.DefValue)
		}

		// Print formatted line: %-30s provides a fixed width for the names
		fmt.Fprintf(w, "  %-30s %s\n", namePart, usage)
	}
}

// setupFlagsConfig defines a custom usage function and parses the config flags
func setupFlagsConfig() {
	// Define the Custom Usage Help
	flag.Usage = func() {
		printVersion()
		fmt.Fprintf(os.Stderr, "\nUsage:\n\n")

		fmt.Fprintln(os.Stderr, "MANDATORY PARAMETERS:")
		printCustomFlag(os.Stderr, "bootz-addr")

		fmt.Fprintln(os.Stderr, "\nPROCESS MANAGEMENT:")
		printCustomFlag(os.Stderr,
			"daemon",
			"stop",
			"log-file")

		fmt.Fprintln(os.Stderr, "\nMODES & REPORTING:")
		printCustomFlag(os.Stderr,
			"mode",
			"report-message",
			"send-final-report")

		fmt.Fprintln(os.Stderr, "\nCONFIG INSTALL PARAMETERS:")
		printCustomFlag(os.Stderr,
			"config-db",
			"config-installer")

		fmt.Fprintln(os.Stderr, "\nOPERATIONAL PARAMETERS:")
		printCustomFlag(os.Stderr,
			"auto-reboot",
			"bootz-protocol",
			"bootstrap-json-dir",
			"bootstrap-json-handler",
			"max-duration",
			"ntp-addr",
			"ntp-timeout",
			"timeout",
			"voucher-validity",
			"verbose",
			"version")

		fmt.Fprintln(os.Stderr, "\nHTTP & IMAGE DOWNLOAD AND INSTALL SETTINGS:")
		printCustomFlag(os.Stderr,
			"image-file",
			"install-cmd",
			"http-connect-timeout",
			"http-download-timeout",
			"ignore-image-error")

		fmt.Fprintln(os.Stderr, "\nTESTING & DEVELOPMENT:")
		printCustomFlag(os.Stderr,
			"manuf-cert",
			"chassis-script", "chassis-descriptor",
			"hw-profile",
			"idevid-public-cert", "idevid-private-key",
			"insecure-boot",
			"ntp-cmd",
			"silence-ztp",
			"skip-image-install")
		fmt.Fprintln(os.Stderr)
	}

	// Parse the flags from the command line
	flag.Parse()
}

// validateFlags checks the command-line arguments for logical consistency.
// It returns an error with a user-friendly message if validation fails.
func validateFlags() error {
	if *daemon && *stop {
		return fmt.Errorf("--daemon and --stop are mutually exclusive")
	}

	// --stop needs no other flags
	if *stop {
		return nil
	}

	// Check Mandatory Bootz Address
	if len(*bootzAddresses) == 0 {
		return fmt.Errorf("mandatory option --bootz-addr (-a) is missing")
	}

	// Check Simulated IDevID Cert and Key (Both or Neither)
	if (*idevidCertFile == "") != (*idevidKeyFile == "") {
		if *idevidCertFile == "" {
			return fmt.Errorf("provided --idevid-key but missing --idevid-cert")
		}
		return fmt.Errorf("provided --idevid-cert but missing --idevid-key")
	}

	switch *mode {
	case "report", "provision":
		// valid
	default:
		return fmt.Errorf("invalid --mode %q; must be 'provision', or 'report'", *mode)
	}

	switch *bootzProtocol {
	case "v0.6", "v1.0":
		// valid
	default:
		return fmt.Errorf("invalid --bootz-protocol %q; must be 'v0.6' or 'v1.0'", *bootzProtocol)
	}

	profile, err := ParseHwProfile(*hwProfile)
	if err != nil {
		return err
	}
	if err := validateProtocolForProfile(profile, *bootzProtocol); err != nil {
		return err
	}

	// Logic for reporting mode
	if *mode == "report" {
		// Ensure at least one message is provided
		if reportMessages == nil || len(*reportMessages) == 0 {
			return fmt.Errorf("--report-message (-R) is required when mode is 'report'")
		}

		// Validate the prefix of each message if a colon is present
		for _, raw := range *reportMessages {
			level, _, found := strings.Cut(raw, ":")
			if found {
				switch level {
				case StatusInfo, StatusError, StatusComplete:
					// valid prefix
				default:
					// valid (as will treat entire string as info message), but issue a warning
					// in case this isn't the intent
					slog.Warn("unrecognised status prefix in report message",
						"level", level,
						"raw_input", raw,
						"expected", []string{StatusInfo, StatusError, StatusComplete})
				}
			}
		}
	}
	return nil
}

// exitMain cleans up resources before exiting. os.Exit does not run
// deferred functions, so this must be called explicitly on every exit
// path after the PID file or log file have been initialised.
func exitMain(code int) {
	if isDaemonized() {
		removePIDFile()
	}
	CloseLogFile()
	os.Exit(code)
}

// main serves as the primary entry point for the Bootz client.
func main() {
	start := time.Now()

	// SIGTERM/SIGINT cancel this context for graceful shutdown in both
	// foreground (Ctrl+C) and daemon mode.
	ctx, stopSignals := signalContext()
	defer stopSignals()

	setupFlagsConfig()
	if *showVersion {
		printVersion()
		os.Exit(0)
	}

	// Handle --stop before anything else
	if *stop {
		if err := stopDaemon(); err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			os.Exit(1)
		}
		os.Exit(0)
	}

	// validate command-line options (before daemonizing so the parent
	// reports errors to the terminal rather than burying them in the log file)
	if err := validateFlags(); err != nil {
		fmt.Fprintf(os.Stderr, "Configuration Error: %v\n\n", err)
		flag.Usage()
		os.Exit(1)
	}

	// Handle --daemon: re-exec in background and exit the parent.
	// The isDaemonized() guard prevents an infinite re-exec loop if the
	// --daemon/-D flag leaks through to the child (e.g. combined short flags).
	if *daemon && !isDaemonized() {
		if err := daemonize(*logFile); err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			os.Exit(1)
		}
		os.Exit(0)
	}

	// When running as the daemonized child, write PID file and
	// install a signal handler for clean shutdown.
	if isDaemonized() {
		if err := writePIDFile(); err != nil {
			fmt.Fprintf(os.Stderr, "Error: cannot write PID file: %v\n", err)
			os.Exit(1)
		}
		defer removePIDFile()
	}

	// Verify platform is correct
	if IsSONiC() != IsSonicSupported() {
		slog.Error("Platform Mismatch",
			"Actual_IsSonic", IsSONiC(),
			"Binary_IsSonicSupported", IsSonicSupported())

		fmt.Printf("FATAL: This %s binary cannot run on this platform.\n", PlatformName)
		exitMain(1)
	}

	slog.Info("Platform check passed", "target", PlatformName)

	// In foreground mode, enable file logging only when explicitly requested.
	// In daemon mode, stdout is already redirected to the log file by daemonize().
	var dualLogPath string
	if !isDaemonized() && flag.CommandLine.Changed("log-file") {
		dualLogPath = *logFile
	}
	InitLogging(*verbose, dualLogPath)
	defer CloseLogFile()

	// initialise global config
	cfg := &Config{
		Verbose:              *verbose,
		InsecureBoot:         *insecureBoot,
		BootzAddresses:       *bootzAddresses,
		NtpServers:           *ntpServers,
		NtpCmd:               *ntpCmd,
		NtpTimeout:           *ntpTimeout,
		ChassisDescriptor:    *chassisDescriptor,
		ChassisScript:        *chassisScript,
		PlatformConfigFile:   *platformConfigFile,
		ConfigInstaller:      *configInstaller,
		ImageFile:            *imageFile,
		InstallImageCmd:      *installImageCmd,
		IgnoreImageError:     *ignoreImageError,
		IdevidCertFile:       *idevidCertFile,
		IdevidKeyFile:        *idevidKeyFile,
		ForceInstall:         *forceInstall,
		ManufCertFile:        *manufCertFile,
		ConnTimeout:          *connTimeout,
		HttpConnectTimeout:   *httpConnectTimeout,
		HttpDownloadTimeout:  *httpDownloadTimeout,
		MaxDuration:          *maxDuration,
		AutoReboot:           *autoReboot,
		Mode:                 *mode,
		ReportMessages:       *reportMessages,
		SendFinalReport:      *sendFinalReport,
		BootstrapJsonDir:     *bootstrapJsonDir,
		BootstrapJsonHandler: *bootstrapJsonHandler,
		SkipImageInstall:     *skipImageInstall,
		SilenceZTP:           *silenceZTP,
		VoucherValidity:      *voucherValidity,
		BootzProtocol:        *bootzProtocol,
	}
	LogStartupConfig(cfg)

	// internal logic/platform resolution
	cfg.NtpCmd = ResolveNTPBinary(cfg.NtpCmd)

	// Resolve hardware profile (auto-detect or use override)
	resolvedProfile, err := ResolveHwProfile(cfg, *hwProfile)
	if err != nil {
		slog.Error("hardware profile resolution failed", "err", err)
		os.Exit(1)
	}
	cfg.ResolvedHwProfile = resolvedProfile
	slog.Info("hardware profile resolved", "profile", cfg.ResolvedHwProfile)

	if cfg.ResolvedHwProfile == HwProfileTPM20NoIDevID && !IsTPM20WithoutIDevIDSupported() {
		err := fmt.Errorf("TPM 2.0 without IDevId is not supported on %s", PlatformName)
		slog.Error("hardware profile is not supported on this platform",
			"profile", cfg.ResolvedHwProfile, "platform", PlatformName)
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}

	if err := validateProtocolForProfile(cfg.ResolvedHwProfile, cfg.BootzProtocol); err != nil {
		slog.Error("hardware profile is incompatible with Bootz protocol", "err", err)
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}

	if cfg.BootstrapJsonHandler == "SELF" {
		cfg.BootstrapJsonHandler = GetDefaultBootstrapJsonHandler()
		if cfg.BootstrapJsonHandler == "" {
			slog.Warn("no default bootstrap JSON handler for this platform")
		}
	}

	if cfg.BootstrapJsonDir == "" {
		cfg.BootstrapJsonDir = DefaultBootstrapJsonDir
	}

	if cfg.Verbose {
		LogBanner("Bootz Client (%s)", PlatformName)
	}

	if cfg.SilenceZTP {
		if err := EnsureNativeZTPSilenced(); err != nil {
			slog.Error("native ztp active", "err", err, "action", "aborting")
			exitMain(2)
		}
	}

	chassis, err := DiscoverChassis(cfg)
	if err != nil {
		slog.Error("failed to identify hardware platform", "err", err)
		exitMain(1)
	}
	slog.Info("platform identified",
		"manufacturer", chassis.GetManufacturer(),
		"serial", chassis.GetSerialNumber())

	controlCard := GetActiveControlCard(chassis)

	// Select the Action based on mode
	var attemptFunc func(context.Context, *Config, string, *bpb.ChassisDescriptor, *bpb.ControlCardState) error

	if cfg.Mode == "report" {
		attemptFunc = AttemptReporting
	} else {
		attemptFunc = AttemptProvisioning
	}

	// Execute
	err = ExecuteWithRetry(ctx, cfg, chassis, controlCard, attemptFunc)
	duration := time.Since(start).Truncate(time.Second)

	if err != nil {
		slog.Error(cfg.Mode+" failed, watchdog triggered",
			"duration", duration,
			"err", err,
			"server", cfg.BootzAddresses,
		)

		if cfg.Mode == "provision" {
			Reboot(cfg)
		}
		exitMain(1)
	}

	slog.Info(cfg.Mode+" complete",
		"duration", duration,
		"chassis_sn", chassis.SerialNumber,
		"status", "success",
	)

	if cfg.Verbose {
		LogBanner("Bootz %sing Complete", strings.Title(cfg.Mode))
	}

	// Mode-specific exit behavior
	if cfg.Mode == "provision" {
		if err := Reboot(cfg); err != nil {
			slog.Error("reboot failed", "err", err, "status", "provisioning_complete")
			exitMain(1)
		}
	}
}
