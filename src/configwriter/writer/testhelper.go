// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package writer

import (
	"encoding/json"
	"os"
	"testing"
)

func LoadTestArtifactPaths(t *testing.T) ArtifactPaths {
	t.Helper()
	data, err := os.ReadFile("../testdata/config_db_minimal.json")
	if err != nil {
		t.Fatalf("reading test config_db: %v", err)
	}
	var db map[string]json.RawMessage
	if err := json.Unmarshal(data, &db); err != nil {
		t.Fatalf("parsing test config_db: %v", err)
	}
	gnmiRaw, ok := db["GNMI"]
	if !ok {
		t.Fatal("test config_db missing GNMI section")
	}
	return ParseArtifactPaths(gnmiRaw)
}
