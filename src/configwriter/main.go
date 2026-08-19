// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"

	_ "configwriter/authz"
	_ "configwriter/bootconfig"
	_ "configwriter/certz"
	_ "configwriter/credentialz"
	_ "configwriter/pathz"
	"configwriter/writer"
)

func main() {
	inputFile := flag.String("input", "",
		"path to input JSON boot config file")
	configDB := flag.String("config-db",
		"/etc/sonic/config_db.json",
		"path to SONiC config_db.json")
	outputRoot := flag.String("output-root", ".",
		"root prefix for all output paths, mainly for testing")
	bootConfigRoot := flag.String("boot-config-root", "/host/boot_config/",
		"prefix relative to --output-root to store boot configs (vendor config, etc)")
	sshKeyRoot := flag.String("ssh-key-root", "/etc/sonic/ssh/",
		"prefix relative to --output-root to store SSH pubkeys and authorized user files.")
	flag.Parse()

	if *inputFile == "" {
		fmt.Fprintf(os.Stderr,
			"usage: configwriter -input <file> [-config-db <file>] [-output-root <dir>]\n")
		os.Exit(1)
	}

	artifactPaths := writer.DefaultArtifactPaths
	dbData, err := os.ReadFile(*configDB)
	if os.IsNotExist(err) {
		fmt.Fprintf(os.Stderr,
			"warning: %s not found, using default paths\n",
			*configDB)
	} else if err != nil {
		fmt.Fprintf(os.Stderr,
			"error reading config-db: %v\n", err)
		os.Exit(1)
	} else {
		var db map[string]json.RawMessage
		if err := json.Unmarshal(dbData, &db); err != nil {
			fmt.Fprintf(os.Stderr,
				"error parsing config-db: %v\n", err)
			os.Exit(1)
		}
		if gnmiRaw, ok := db["GNMI"]; ok {
			artifactPaths = writer.ParseArtifactPaths(gnmiRaw)
		}
	}

	// Input JSON has top-level sections keyed by name, e.g.:
	// { "boot_config": {...}, "authz": {...}, "pathz": {...},
	//   "certz_profiles": {...}, "credentials": {...} }
	data, err := os.ReadFile(*inputFile)
	if os.IsNotExist(err) {
		fmt.Fprintf(os.Stderr, "input file %s not found, nothing to do\n", *inputFile)
		return
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "reading input: %v\n", err)
		os.Exit(1)
	}

	var sections map[string]json.RawMessage
	if err := json.Unmarshal(data, &sections); err != nil {
		fmt.Fprintf(os.Stderr, "parsing JSON: %v\n", err)
		os.Exit(1)
	}

	cfg := &writer.Config{
		OutputRoot:     *outputRoot,
		ArtifactPaths:  artifactPaths,
		BootConfigRoot: *bootConfigRoot,
		SSHKeyRoot:     *sshKeyRoot,
	}

	for name, raw := range sections {
		w := writer.GetWriter(name)
		if err := w.Write(cfg, name, raw); err != nil {
			fmt.Fprintf(os.Stderr,
				"writing section %q: %v\n", name, err)
			os.Exit(1)
		}
	}

	if err := os.Remove(*inputFile); err != nil {
		fmt.Fprintf(os.Stderr,
			"removing input file: %v\n", err)
		os.Exit(1)
	}

	fmt.Fprintf(os.Stderr, "successfully wrote all sections and removed %s\n", *inputFile)
}
