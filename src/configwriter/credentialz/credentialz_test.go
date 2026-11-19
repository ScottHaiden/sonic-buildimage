// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package credentialz

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"configwriter/writer"

	credentialzpb "github.com/openconfig/gnsi/credentialz"
)

const (
	defaultSSHDirectory string = "/etc/sonic/ssh"
)

func testKey(algorithm string) string {
	key := make([]byte, 4, 4+len(algorithm)+4)
	binary.BigEndian.PutUint32(key, uint32(len(algorithm)))
	key = append(key, algorithm...)
	key = append(key, 1, 2, 3, 4)
	return base64.StdEncoding.EncodeToString(key)
}

func testConfig(t *testing.T) *writer.Config {
	t.Helper()
	return &writer.Config{
		OutputRoot: t.TempDir(),
		SSHKeyRoot: defaultSSHDirectory,
	}
}

func TestWriterRegistered(t *testing.T) {
	if _, ok := writer.GetWriter("credentials").(*Writer); !ok {
		t.Fatalf("credentials writer is not registered")
	}
}

func jsonConcatKeyType(kt credentialzpb.KeyType) string {
	return strconv.Itoa(int(kt))
}

func TestWriterWritesAuthorizedKeys(t *testing.T) {
	cfg := testConfig(t)
	ed25519Key := testKey("ssh-ed25519")
	rsaKey := testKey("ssh-rsa")
	raw := json.RawMessage(`{
		"credentials": [{
			"credentials": [{
				"account": "alice",
				"authorized_keys": [{
					"authorized_key": "` + ed25519Key + `",
					"options": [
						{"id": "STANDARD_OPTION_ENVIRONMENT", "value": "name=value"},
						{"id": "STANDARD_OPTION_RESTRICT"}
					],
					"key_type": ` + jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_ED25519) + `,
					"description": "alice@example.com"
				}]
			}, {
				"account": "bob",
				"authorized_keys": [{
					"authorized_key": "` + rsaKey + `",
					"key_type": ` + jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_RSA_4096) + `
				}]
			}]
		}]
	}`)

	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	path := filepath.Join(cfg.OutputRoot, defaultSSHDirectory, "alice", "authorized_keys")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading authorized_keys: %v", err)
	}
	want := "environment=\"name=value\",restrict ssh-ed25519 " + ed25519Key +
		" alice@example.com\n"
	if string(data) != want {
		t.Errorf("authorized_keys:\n got: %q\nwant: %q", data, want)
	}
	bobPath := filepath.Join(cfg.OutputRoot, defaultSSHDirectory, "bob", "authorized_keys")
	bobData, err := os.ReadFile(bobPath)
	if err != nil {
		t.Fatalf("reading bob's authorized_keys: %v", err)
	}
	if want := "ssh-rsa " + rsaKey + "\n"; string(bobData) != want {
		t.Errorf("bob's authorized_keys:\n got: %q\nwant: %q", bobData, want)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat authorized_keys: %v", err)
	}
	if info.Mode().Perm() != 0644 {
		t.Errorf("authorized_keys mode: got %o, want 644", info.Mode().Perm())
	}
	dirInfo, err := os.Stat(filepath.Dir(path))
	if err != nil {
		t.Fatalf("stat SSH directory: %v", err)
	}
	if dirInfo.Mode().Perm() != 0755 {
		t.Errorf("SSH directory mode: got %o, want 755", dirInfo.Mode().Perm())
	}
}

func TestWriterAtomicallyReplacesInsecureAuthorizedKeys(t *testing.T) {
	cfg := testConfig(t)
	path := filepath.Join(cfg.OutputRoot, defaultSSHDirectory, "alice", "authorized_keys")
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		t.Fatalf("creating SSH directory: %v", err)
	}
	if err := os.WriteFile(path, []byte("old key\n"), 0777); err != nil {
		t.Fatalf("creating existing authorized_keys: %v", err)
	}
	if err := os.Chmod(path, 0777); err != nil {
		t.Fatalf("setting existing authorized_keys mode: %v", err)
	}
	oldFile, err := os.Open(path)
	if err != nil {
		t.Fatalf("opening existing authorized_keys: %v", err)
	}
	t.Cleanup(func() { oldFile.Close() })

	key := testKey("ssh-ed25519")
	raw := json.RawMessage(`{"credentials":[{"credentials":[{"account":"alice",` +
		`"authorized_keys":[{"authorized_key":"` + key + `",` +
		`"key_type":` + jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_ED25519) + `}]}]}]}`)
	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	newData, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading replacement authorized_keys: %v", err)
	}
	if want := "ssh-ed25519 " + key + "\n"; string(newData) != want {
		t.Errorf("replacement authorized_keys: got %q, want %q", newData, want)
	}
	oldData, err := io.ReadAll(oldFile)
	if err != nil {
		t.Fatalf("reading old authorized_keys descriptor: %v", err)
	}
	if string(oldData) != "old key\n" {
		t.Errorf("old authorized_keys descriptor observed replacement: got %q", oldData)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat authorized_keys: %v", err)
	}
	if info.Mode().Perm() != 0644 {
		t.Errorf("authorized_keys mode: got %o, want 644", info.Mode().Perm())
	}
}

func TestWriterWritesAuthorizedUsers(t *testing.T) {
	cfg := testConfig(t)
	raw := json.RawMessage(`{
		"users": [{
			"policies": [{
				"account": "alice",
				"authorized_principals": {
					"authorized_principals": [{
						"authorized_user": "root",
						"options": [{
							"id": "STANDARD_OPTION_COMMAND",
							"value": "show interfaces"
						}]
					}, {
						"authorized_user": "operator"
					}]
				}
			}, {
				"account": "bob",
				"authorized_principals": {
					"authorized_principals": [{
						"authorized_user": "root"
					}]
				}
			}]
		}]
	}`)

	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	path := filepath.Join(
		cfg.OutputRoot, defaultSSHDirectory, "alice", authorizedUsersFilename)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading authorized_users: %v", err)
	}
	want := "command=\"show interfaces\" root\noperator\n"
	if string(data) != want {
		t.Errorf("authorized_users:\n got: %q\nwant: %q", data, want)
	}

	bobPath := filepath.Join(
		cfg.OutputRoot, defaultSSHDirectory, "bob", authorizedUsersFilename)
	bobData, err := os.ReadFile(bobPath)
	if err != nil {
		t.Fatalf("reading bob's authorized_users: %v", err)
	}
	if string(bobData) != "root\n" {
		t.Errorf("bob's authorized_users: got %q, want %q", bobData, "root\n")
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat authorized_users: %v", err)
	}
	if info.Mode().Perm() != 0600 {
		t.Errorf("authorized_users mode: got %o, want 600", info.Mode().Perm())
	}
}

func TestWriterHandlesBootstrapSample(t *testing.T) {
	data, err := os.ReadFile("../testdata/boot_config.json")
	if err != nil {
		t.Fatalf("reading bootstrap sample: %v", err)
	}
	var sections map[string]json.RawMessage
	if err := json.Unmarshal(data, &sections); err != nil {
		t.Fatalf("parsing bootstrap sample: %v", err)
	}

	cfg := testConfig(t)
	if err := (&Writer{}).Write(cfg, "credentials", sections["credentials"]); err != nil {
		t.Fatalf("Write failed: %v", err)
	}
	tests := []struct {
		account string
		prefix  string
		suffix  string
	}{
		{account: "alice", prefix: `environment="name1=value1" ssh-ed25519 `, suffix: " alice@arista.com"},
		{account: "bob", prefix: `environment="name2=value2" ssh-ed25519 `, suffix: " bob@arista.com"},
		{account: "charlie", prefix: "ssh-rsa "},
	}
	for _, tt := range tests {
		path := filepath.Join(cfg.OutputRoot, defaultSSHDirectory, tt.account, "authorized_keys")
		data, err := os.ReadFile(path)
		if err != nil {
			t.Errorf("reading %s's authorized_keys: %v", tt.account, err)
			continue
		}
		line := strings.TrimSuffix(string(data), "\n")
		if !strings.HasPrefix(line, tt.prefix) || !strings.HasSuffix(line, tt.suffix) {
			t.Errorf("%s's authorized key has unexpected format: %q", tt.account, line)
		}
	}
	for _, account := range []string{"alice", "bob"} {
		path := filepath.Join(
			cfg.OutputRoot, defaultSSHDirectory, account, authorizedUsersFilename)
		data, err := os.ReadFile(path)
		if err != nil {
			t.Errorf("reading %s's authorized_users: %v", account, err)
			continue
		}
		if want := "command=\"ls -l\" root\n"; string(data) != want {
			t.Errorf("%s's authorized_users: got %q, want %q", account, data, want)
		}
	}
	charliePath := filepath.Join(
		cfg.OutputRoot, defaultSSHDirectory, "charlie", authorizedUsersFilename)
	if _, err := os.Stat(charliePath); !os.IsNotExist(err) {
		t.Errorf("charlie should not have an authorized_users file, got error %v", err)
	}
}

func TestWriterCreatesEmptyAuthorizedKeys(t *testing.T) {
	cfg := testConfig(t)
	raw := json.RawMessage(`{"credentials":[{"credentials":[{"account":"alice"}]}]}`)
	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}
	path := filepath.Join(cfg.OutputRoot, defaultSSHDirectory, "alice", "authorized_keys")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading authorized_keys: %v", err)
	}
	if len(data) != 0 {
		t.Errorf("authorized_keys should be empty, got %q", data)
	}
}

func TestWriterCreatesEmptyAuthorizedUsers(t *testing.T) {
	cfg := testConfig(t)
	raw := json.RawMessage(`{"users":[{"policies":[{"account":"alice",` +
		`"authorized_principals":{}}]}]}`)
	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}
	path := filepath.Join(
		cfg.OutputRoot, defaultSSHDirectory, "alice", authorizedUsersFilename)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading authorized_users: %v", err)
	}
	if len(data) != 0 {
		t.Errorf("authorized_users should be empty, got %q", data)
	}
}

func TestWriterRejectsUnsafeAccount(t *testing.T) {
	tests := []json.RawMessage{
		json.RawMessage(`{"credentials":[{"credentials":[{"account":"../../root"}]}]}`),
		json.RawMessage(`{"users":[{"policies":[{"account":"../../root"}]}]}`),
	}
	for _, raw := range tests {
		err := (&Writer{}).Write(testConfig(t), "credentials", raw)
		if err == nil || !strings.Contains(err.Error(), "invalid account name") {
			t.Fatalf("Write error: got %v, want invalid account error", err)
		}
	}
}

func TestWriterRejectsUnsafeAuthorizedUser(t *testing.T) {
	users := []string{"", "#comment", "root user", "root\noperator"}
	for _, user := range users {
		t.Run(user, func(t *testing.T) {
			raw, err := json.Marshal(map[string]any{
				"users": []any{map[string]any{
					"policies": []any{map[string]any{
						"account": "alice",
						"authorized_principals": map[string]any{
							"authorized_principals": []any{map[string]any{
								"authorized_user": user,
							}},
						},
					}},
				}},
			})
			if err != nil {
				t.Fatalf("marshalling input: %v", err)
			}
			err = (&Writer{}).Write(testConfig(t), "credentials", json.RawMessage(raw))
			if err == nil || !strings.Contains(err.Error(), "invalid authorized user") {
				t.Fatalf("Write error: got %v, want invalid authorized user error", err)
			}
		})
	}
}

func TestWriterRejectsInvalidJSON(t *testing.T) {
	err := (&Writer{}).Write(testConfig(t), "credentials", json.RawMessage(`not valid`))
	if err == nil {
		t.Fatal("expected invalid JSON error")
	}
}

func TestWriterRejectsInvalidKey(t *testing.T) {
	tests := []struct {
		name    string
		key     string
		keyType credentialzpb.KeyType
		want    string
	}{
		{name: "base64", key: "not-base64!", keyType: credentialzpb.KeyType_KEY_TYPE_ED25519, want: "decoding authorized key"},
		{name: "type", key: testKey("ssh-rsa"), keyType: credentialzpb.KeyType_KEY_TYPE_UNSPECIFIED, want: "unsupported key type"},
		{name: "mismatch", key: testKey("ssh-rsa"), keyType: credentialzpb.KeyType_KEY_TYPE_ED25519, want: "does not match key type"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			raw := json.RawMessage(`{"credentials":[{"credentials":[{"account":"alice","authorized_keys":[{` +
				`"authorized_key":"` + tt.key + `","key_type":` + jsonConcatKeyType(tt.keyType) + `}]}]}]}`)
			err := (&Writer{}).Write(testConfig(t), "credentials", raw)
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("Write error: got %v, want containing %q", err, tt.want)
			}
		})
	}
}

func TestWriterRejectsUnsafeDescription(t *testing.T) {
	key := testKey("ssh-ed25519")
	raw := json.RawMessage(`{"credentials":[{"credentials":[{"account":"alice","authorized_keys":[{` +
		`"authorized_key":"` + key + `","key_type":` + jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_ED25519) + `,` +
		`"description":"first line\nssh-rsa injected"}]}]}]}`)
	err := (&Writer{}).Write(testConfig(t), "credentials", raw)
	if err == nil || !strings.Contains(err.Error(), "description") {
		t.Fatalf("Write error: got %v, want unsafe description error", err)
	}
}

func TestFormatOptionRejectsInvalidValueUsage(t *testing.T) {
	tests := []struct {
		name string
		opt  option
		want string
	}{
		{
			name: "value provided to flag option",
			opt: option{
				ID:    "STANDARD_OPTION_RESTRICT",
				Value: "unexpected",
			},
			want: "does not accept a value",
		},
		{
			name: "value omitted from valued option",
			opt: option{
				ID: "STANDARD_OPTION_COMMAND",
			},
			want: "requires a value",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := formatOption(tt.opt)
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("formatOption error: got %v, want containing %q", err, tt.want)
			}
		})
	}
}

func writeTestFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		t.Fatalf("creating dir for %s: %v", path, err)
	}
	if err := os.WriteFile(path, []byte(content), 0644); err != nil {
		t.Fatalf("writing %s: %v", path, err)
	}
}

func TestWriterClearsStaleKeysAndUsers(t *testing.T) {
	cfg := testConfig(t)
	sshRoot := filepath.Join(cfg.OutputRoot, defaultSSHDirectory)

	// Pre-populate baked dev keys, stale authorized_users, unrelated files, and
	// a symlinked directory that must never be traversed.
	adminKeys := filepath.Join(sshRoot, "admin", authorizedKeysFilename)
	adminUsers := filepath.Join(sshRoot, "admin", authorizedUsersFilename)
	adminCustom := filepath.Join(sshRoot, "admin", "keep_me")
	rootKeys := filepath.Join(sshRoot, "root", authorizedKeysFilename)
	rootUsers := filepath.Join(sshRoot, "root", authorizedUsersFilename)
	caKey := filepath.Join(sshRoot, "ssh_ca_pub_key")
	sshdConfig := filepath.Join(sshRoot, "sshd_config")

	writeTestFile(t, adminKeys, "ssh-ed25519 dev-admin-key\n")
	writeTestFile(t, adminUsers, "dev-principal\n")
	writeTestFile(t, adminCustom, "unrelated\n")
	writeTestFile(t, rootKeys, "ssh-ed25519 dev-root-key\n")
	writeTestFile(t, rootUsers, "stale-root-principal\n")
	writeTestFile(t, caKey, "ssh-ed25519 ca-key\n")
	writeTestFile(t, sshdConfig, "Port 22\n")

	externalDir := t.TempDir()
	externalKeys := filepath.Join(externalDir, authorizedKeysFilename)
	writeTestFile(t, externalKeys, "external-key\n")
	if err := os.Symlink(externalDir, filepath.Join(sshRoot, "symlinked")); err != nil {
		t.Fatalf("creating symlink: %v", err)
	}

	key := testKey("ssh-ed25519")
	raw := json.RawMessage(`{"credentials":[{"credentials":[{"account":"root",` +
		`"authorized_keys":[{"authorized_key":"` + key + `",` +
		`"key_type":` + jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_ED25519) + `}]}]}]}`)
	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	gotRootKeys, err := os.ReadFile(rootKeys)
	if err != nil {
		t.Fatalf("reading root authorized_keys: %v", err)
	}
	if want := "ssh-ed25519 " + key + "\n"; string(gotRootKeys) != want {
		t.Errorf("root authorized_keys: got %q, want %q", gotRootKeys, want)
	}

	for _, removed := range []string{adminKeys, adminUsers, rootUsers} {
		if _, err := os.Stat(removed); !os.IsNotExist(err) {
			t.Errorf("expected stale file %s to be removed, stat err = %v", removed, err)
		}
	}

	for _, preserved := range []struct {
		path string
		want string
	}{
		{adminCustom, "unrelated\n"},
		{caKey, "ssh-ed25519 ca-key\n"},
		{sshdConfig, "Port 22\n"},
		{externalKeys, "external-key\n"},
	} {
		got, err := os.ReadFile(preserved.path)
		if err != nil {
			t.Errorf("expected %s to be preserved, read err = %v", preserved.path, err)
			continue
		}
		if string(got) != preserved.want {
			t.Errorf("%s: got %q, want %q", preserved.path, got, preserved.want)
		}
	}
}

func TestWriterClearsAuthorizedKeysWhenOnlyUsersProvided(t *testing.T) {
	cfg := testConfig(t)
	sshRoot := filepath.Join(cfg.OutputRoot, defaultSSHDirectory)

	adminKeys := filepath.Join(sshRoot, "admin", authorizedKeysFilename)
	rootKeys := filepath.Join(sshRoot, "root", authorizedKeysFilename)
	writeTestFile(t, adminKeys, "ssh-ed25519 dev-admin-key\n")
	writeTestFile(t, rootKeys, "ssh-ed25519 dev-root-key\n")

	raw := json.RawMessage(`{"users":[{"policies":[{"account":"root",` +
		`"authorized_principals":{"authorized_principals":[{"authorized_user":"operator"}]}}]}]}`)
	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	for _, removed := range []string{adminKeys, rootKeys} {
		if _, err := os.Stat(removed); !os.IsNotExist(err) {
			t.Errorf("expected %s to be removed when only users provided, stat err = %v", removed, err)
		}
	}
	gotUsers, err := os.ReadFile(filepath.Join(sshRoot, "root", authorizedUsersFilename))
	if err != nil {
		t.Fatalf("reading root authorized_users: %v", err)
	}
	if string(gotUsers) != "operator\n" {
		t.Errorf("root authorized_users: got %q, want %q", gotUsers, "operator\n")
	}
}

func TestWriterClearsAllManagedFilesOnEmptyCredentials(t *testing.T) {
	cfg := testConfig(t)
	sshRoot := filepath.Join(cfg.OutputRoot, defaultSSHDirectory)

	adminKeys := filepath.Join(sshRoot, "admin", authorizedKeysFilename)
	rootKeys := filepath.Join(sshRoot, "root", authorizedKeysFilename)
	adminUsers := filepath.Join(sshRoot, "admin", authorizedUsersFilename)
	caKey := filepath.Join(sshRoot, "ssh_ca_pub_key")
	writeTestFile(t, adminKeys, "dev-key\n")
	writeTestFile(t, rootKeys, "dev-key\n")
	writeTestFile(t, adminUsers, "dev-user\n")
	writeTestFile(t, caKey, "ca-key\n")

	if err := (&Writer{}).Write(cfg, "credentials", json.RawMessage(`{}`)); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	for _, removed := range []string{adminKeys, rootKeys, adminUsers} {
		if _, err := os.Stat(removed); !os.IsNotExist(err) {
			t.Errorf("expected %s to be removed on empty credentials, stat err = %v", removed, err)
		}
	}
	if _, err := os.Stat(caKey); err != nil {
		t.Errorf("expected %s to be preserved, stat err = %v", caKey, err)
	}
}

func TestWriterInvalidPayloadPreservesExistingKeys(t *testing.T) {
	cfg := testConfig(t)
	sshRoot := filepath.Join(cfg.OutputRoot, defaultSSHDirectory)

	adminKeys := filepath.Join(sshRoot, "admin", authorizedKeysFilename)
	rootKeys := filepath.Join(sshRoot, "root", authorizedKeysFilename)
	writeTestFile(t, adminKeys, "original-admin-key\n")
	writeTestFile(t, rootKeys, "original-root-key\n")

	key := testKey("ssh-ed25519")
	raw := json.RawMessage(`{
		"credentials": [{"credentials": [{"account": "root", "authorized_keys": [{
			"authorized_key": "` + key + `",
			"key_type": ` + jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_ED25519) + `
		}]}]}],
		"users": [{"policies": [{"account": "root", "authorized_principals": {
			"authorized_principals": [{"authorized_user": "#invalid"}]
		}}]}]
	}`)
	if err := (&Writer{}).Write(cfg, "credentials", raw); err == nil {
		t.Fatal("expected Write to fail on invalid authorized_user")
	}

	for _, check := range []struct {
		path string
		want string
	}{
		{adminKeys, "original-admin-key\n"},
		{rootKeys, "original-root-key\n"},
	} {
		got, err := os.ReadFile(check.path)
		if err != nil {
			t.Fatalf("reading %s: %v", check.path, err)
		}
		if string(got) != check.want {
			t.Errorf("%s modified on failed Write: got %q, want %q", check.path, got, check.want)
		}
	}
}

func TestWriterSetsPermissionsByAccount(t *testing.T) {
	cfg := testConfig(t)
	sshRoot := filepath.Join(cfg.OutputRoot, defaultSSHDirectory)

	// Start with an overly restrictive SSH root and non-root account dir to
	// verify Write adjusts both so sshd can read non-root authorized_keys.
	if err := os.MkdirAll(filepath.Join(sshRoot, "admin"), 0700); err != nil {
		t.Fatalf("creating admin SSH directory: %v", err)
	}
	if err := os.Chmod(sshRoot, 0700); err != nil {
		t.Fatalf("chmod sshRoot: %v", err)
	}

	key := testKey("ssh-ed25519")
	kt := jsonConcatKeyType(credentialzpb.KeyType_KEY_TYPE_ED25519)
	raw := json.RawMessage(`{
		"credentials": [{"credentials": [
			{"account": "root", "authorized_keys": [{"authorized_key": "` + key + `", "key_type": ` + kt + `}]},
			{"account": "admin", "authorized_keys": [{"authorized_key": "` + key + `", "key_type": ` + kt + `}]}
		]}],
		"users": [{"policies": [
			{"account": "root", "authorized_principals": {"authorized_principals": [{"authorized_user": "operator"}]}},
			{"account": "admin", "authorized_principals": {"authorized_principals": [{"authorized_user": "operator"}]}}
		]}]
	}`)

	if err := (&Writer{}).Write(cfg, "credentials", raw); err != nil {
		t.Fatalf("Write failed: %v", err)
	}

	assertMode := func(path string, want os.FileMode) {
		t.Helper()
		info, err := os.Stat(path)
		if err != nil {
			t.Fatalf("stat %s: %v", path, err)
		}
		if info.Mode().Perm() != want {
			t.Errorf("%s mode: got %o, want %o", path, info.Mode().Perm(), want)
		}
	}

	assertMode(sshRoot, 0755)

	// root stays owner-only.
	assertMode(filepath.Join(sshRoot, "root"), 0700)
	assertMode(filepath.Join(sshRoot, "root", authorizedKeysFilename), 0600)
	assertMode(filepath.Join(sshRoot, "root", authorizedUsersFilename), 0600)

	// Non-root account dirs and authorized_keys are world-readable (root-only
	// writable) so sshd can open them after dropping privileges, while
	// authorized_users stays 0600.
	assertMode(filepath.Join(sshRoot, "admin"), 0755)
	assertMode(filepath.Join(sshRoot, "admin", authorizedKeysFilename), 0644)
	assertMode(filepath.Join(sshRoot, "admin", authorizedUsersFilename), 0600)
}
