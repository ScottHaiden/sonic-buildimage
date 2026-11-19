// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package credentialz

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode"

	"configwriter/writer"

	credentialzpb "github.com/openconfig/gnsi/credentialz"
)

const (
	authorizedKeysFilename  = "authorized_keys"
	authorizedUsersFilename = "authorized_users"
)

var managedSSHFilenames = []string{
	authorizedKeysFilename,
	authorizedUsersFilename,
}

func init() {
	writer.RegisterWriter("credentials", &Writer{})
}

// Writer converts the Credentialz portion of a Bootz response into OpenSSH
// authorized_keys and authorized_users files.
type Writer struct{}

// The nested slices mirror bootz.Credentials, which contains batches of
// Credentialz request messages, each of which contains a batch of credentials
// or user policies.
type credentialsSection struct {
	Credentials []authorizedKeysRequest  `json:"credentials"`
	Users       []authorizedUsersRequest `json:"users"`
}

type authorizedKeysRequest struct {
	Credentials []accountCredentials `json:"credentials"`
}

type accountCredentials struct {
	Account        string          `json:"account"`
	AuthorizedKeys []authorizedKey `json:"authorized_keys"`
}

type authorizedKey struct {
	AuthorizedKey string                `json:"authorized_key"`
	Options       []option              `json:"options"`
	KeyType       credentialzpb.KeyType `json:"key_type"`
	Description   string                `json:"description"`
}

type authorizedUsersRequest struct {
	Policies []userPolicy `json:"policies"`
}

type userPolicy struct {
	Account         string          `json:"account"`
	AuthorizedUsers authorizedUsers `json:"authorized_principals"`
}

type authorizedUsers struct {
	AuthorizedUsers []sshAuthorizedUser `json:"authorized_principals"`
}

type sshAuthorizedUser struct {
	AuthorizedUser string   `json:"authorized_user"`
	Options        []option `json:"options"`
}

type option struct {
	ID    string `json:"id"`
	Name  string `json:"name"`
	Value string `json:"value"`
}

type optionSpec struct {
	name     string
	hasValue bool
}

// Credentialz uses enum names while OpenSSH authorization files expect OpenSSH
// option names. Keeping the value requirement here also prevents emitting
// malformed flag options such as restrict="value".
var standardOptions = map[string]optionSpec{
	"STANDARD_OPTION_AGENT_FORWARDING":    {name: "agent-forwarding"},
	"STANDARD_OPTION_CERT_AUTHORITY":      {name: "cert-authority"},
	"STANDARD_OPTION_COMMAND":             {name: "command", hasValue: true},
	"STANDARD_OPTION_ENVIRONMENT":         {name: "environment", hasValue: true},
	"STANDARD_OPTION_EXPIRY_TIME":         {name: "expiry-time", hasValue: true},
	"STANDARD_OPTION_FROM":                {name: "from", hasValue: true},
	"STANDARD_OPTION_NO_AGENT_FORWARDING": {name: "no-agent-forwarding"},
	"STANDARD_OPTION_NO_PORT_FORWARDING":  {name: "no-port-forwarding"},
	"STANDARD_OPTION_NO_PTY":              {name: "no-pty"},
	"STANDARD_OPTION_NO_USER_RC":          {name: "no-user-rc"},
	"STANDARD_OPTION_NO_X11_FORWARDING":   {name: "no-X11-forwarding"},
	"STANDARD_OPTION_PERMITLISTEN":        {name: "permitlisten", hasValue: true},
	"STANDARD_OPTION_PERMITOPEN":          {name: "permitopen", hasValue: true},
	"STANDARD_OPTION_PORT_FORWARDING":     {name: "port-forwarding"},
	"STANDARD_OPTION_PRINCIPALS":          {name: "principals", hasValue: true},
	"STANDARD_OPTION_PTY":                 {name: "pty"},
	"STANDARD_OPTION_NO_TOUCH_REQUIRED":   {name: "no-touch-required"},
	"STANDARD_OPTION_VERIFY_REQUIRED":     {name: "verify-required"},
	"STANDARD_OPTION_RESTRICT":            {name: "restrict"},
	"STANDARD_OPTION_TUNNEL":              {name: "tunnel", hasValue: true},
	"STANDARD_OPTION_USER_RC":             {name: "user-rc"},
	"STANDARD_OPTION_X11_FORWARDING":      {name: "X11-forwarding"},
}

// The key type is metadata separate from the SSH key blob. Translate it to the
// algorithm token required at the start of an authorized_keys entry. Both RSA
// sizes use the same SSH wire algorithm name; the size is encoded in the blob.
var keyAlgorithms = map[credentialzpb.KeyType]string{
	credentialzpb.KeyType_KEY_TYPE_ECDSA_P_256: "ecdsa-sha2-nistp256",
	credentialzpb.KeyType_KEY_TYPE_ECDSA_P_521: "ecdsa-sha2-nistp521",
	credentialzpb.KeyType_KEY_TYPE_ED25519:     "ssh-ed25519",
	credentialzpb.KeyType_KEY_TYPE_RSA_2048:    "ssh-rsa",
	credentialzpb.KeyType_KEY_TYPE_RSA_4096:    "ssh-rsa",
}

type sshFileKey struct {
	account  string
	filename string
}

type pendingSSHFile struct {
	key      sshFileKey
	lines    []string
	errLabel string
}

func (w *Writer) Write(cfg *writer.Config, _ string, data json.RawMessage) error {
	var section credentialsSection
	if err := json.Unmarshal(data, &section); err != nil {
		return err
	}

	// Validate and prepare all files before modifying or clearing anything on
	// disk so a malformed payload cannot wipe existing access or leave partial
	// state behind.
	var pending []pendingSSHFile

	// Each credential entry represents one account and contains all of the SSH
	// keys that should be written for that account.
	for requestIndex, request := range section.Credentials {
		for credentialIndex, credential := range request.Credentials {
			if err := validateAccount(credential.Account); err != nil {
				return fmt.Errorf("credentials[%d].credentials[%d]: %w",
					requestIndex, credentialIndex, err)
			}
			keyData := make([]string, 0, len(credential.AuthorizedKeys))
			for keyIndex, key := range credential.AuthorizedKeys {
				line, err := formatAuthorizedKey(key)
				if err != nil {
					return fmt.Errorf(
						"credentials[%d].credentials[%d].authorized_keys[%d]: %w",
						requestIndex, credentialIndex, keyIndex, err)
				}
				keyData = append(keyData, line)
			}
			pending = append(pending, pendingSSHFile{
				key:      sshFileKey{account: credential.Account, filename: authorizedKeysFilename},
				lines:    keyData,
				errLabel: "authorized keys",
			})
		}
	}

	// Each user policy represents one account and contains all of the SSH users
	// that should be written for that account.
	for requestIndex, request := range section.Users {
		for policyIndex, policy := range request.Policies {
			if err := validateAccount(policy.Account); err != nil {
				return fmt.Errorf("users[%d].policies[%d]: %w",
					requestIndex, policyIndex, err)
			}
			userData := make([]string, 0,
				len(policy.AuthorizedUsers.AuthorizedUsers))
			for userIndex, user := range policy.AuthorizedUsers.AuthorizedUsers {
				line, err := formatAuthorizedUser(user)
				if err != nil {
					return fmt.Errorf(
						"users[%d].policies[%d].authorized_principals.authorized_principals[%d]: %w",
						requestIndex, policyIndex, userIndex, err)
				}
				userData = append(userData, line)
			}
			pending = append(pending, pendingSSHFile{
				key:      sshFileKey{account: policy.Account, filename: authorizedUsersFilename},
				lines:    userData,
				errLabel: "authorized users",
			})
		}
	}

	rootPath := filepath.Join(cfg.OutputRoot, cfg.SSHKeyRoot)
	if len(pending) > 0 {
		if err := ensureSSHRootDir(rootPath); err != nil {
			return fmt.Errorf("preparing SSH key root %q: %w", rootPath, err)
		}
	}
	written := make(map[sshFileKey]bool, len(pending))
	for _, f := range pending {
		if err := writeSSHFile(rootPath, f.key.account, f.key.filename, f.lines); err != nil {
			return fmt.Errorf("writing %s for account %q: %w",
				f.errLabel, f.key.account, err)
		}
		written[f.key] = true
	}

	// Bootz credentials are authoritative: remove any pre-existing managed SSH
	// files (such as build-time dev keys) for accounts or file types omitted
	// from this Bootz response.
	if err := clearStaleSSHFiles(rootPath, written); err != nil {
		return err
	}
	return nil
}

func sshFileModes(account, filename string) (dirMode, fileMode os.FileMode) {
	if account == "root" {
		return 0700, 0600
	}
	// OpenSSH drops privileges to the authenticating user before opening
	// AuthorizedKeysFile (/etc/sonic/ssh/%u/authorized_keys), so non-root
	// account directories and authorized_keys files must be readable by that
	// user while remaining writable only by root (satisfying StrictModes yes).
	// authorized_users is read by AuthorizedPrincipalsCommandUser root, so it
	// stays 0600.
	if filename == authorizedKeysFilename {
		return 0755, 0644
	}
	return 0755, 0600
}

func ensureSSHRootDir(rootPath string) error {
	// The shared SSH root (/etc/sonic/ssh) must be traversable by non-root
	// accounts so sshd can reach /etc/sonic/ssh/<account>/authorized_keys after
	// dropping privileges, while remaining writable only by root.
	if err := os.MkdirAll(rootPath, 0755); err != nil {
		return err
	}
	return os.Chmod(rootPath, 0755)
}

func clearStaleSSHFiles(rootPath string, keep map[sshFileKey]bool) error {
	entries, err := os.ReadDir(rootPath)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("reading SSH key root %q: %w", rootPath, err)
	}
	for _, entry := range entries {
		// os.ReadDir uses lstat, so IsDir is false for top-level files (such as
		// ssh_ca_pub_key, host keys/certs, or sshd_config) and for symlinks.
		if !entry.IsDir() {
			continue
		}
		account := entry.Name()
		for _, filename := range managedSSHFilenames {
			if keep[sshFileKey{account: account, filename: filename}] {
				continue
			}
			path := filepath.Join(rootPath, account, filename)
			if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
				return fmt.Errorf("removing stale %s for account %q: %w", filename, account, err)
			}
		}
	}
	return nil
}

func writeSSHFile(basePath, account, filename string, lines []string) error {
	contents := []byte(strings.Join(lines, "\n"))
	// End non-empty files with a newline, as expected for line-oriented OpenSSH
	// files and to keep later manual appends on a separate line.
	if len(contents) > 0 {
		contents = append(contents, '\n')
	}

	dirMode, fileMode := sshFileModes(account, filename)
	path := filepath.Join(basePath, account, filename)
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, dirMode); err != nil {
		return err
	}
	if err := os.Chmod(dir, dirMode); err != nil {
		return err
	}

	// Replacing the file avoids modifying a permissive pre-existing inode. A
	// chmod-before-write would still let a process that already had that inode
	// open observe the new contents. CreateTemp uses mode 0600, and keeping the
	// temporary file in the same directory makes Rename an atomic replacement.
	tempFile, err := os.CreateTemp(dir, "."+filename+"-*")
	if err != nil {
		return err
	}
	tempPath := tempFile.Name()
	defer os.Remove(tempPath)

	if _, err := tempFile.Write(contents); err != nil {
		tempFile.Close()
		return err
	}
	if err := tempFile.Chmod(fileMode); err != nil {
		tempFile.Close()
		return err
	}
	if err := tempFile.Close(); err != nil {
		return err
	}
	return os.Rename(tempPath, path)
}

func validateAccount(account string) error {
	if account == "" {
		return fmt.Errorf("invalid account name %q", account)
	}
	// filepath.Join cleans "." and ".." components. Allowing them here would
	// collapse the account directory and write outside its intended location.
	if account == "." || account == ".." {
		return fmt.Errorf("invalid account name %q", account)
	}
	// The account is used as exactly one path component. Reject both styles of
	// separator to prevent traversal and keep behavior consistent across tools.
	// Newlines make paths and diagnostics ambiguous, while NUL cannot be safely
	// represented in an operating-system path.
	if strings.ContainsAny(account, "/\\\r\n\x00") {
		return fmt.Errorf("invalid account name %q", account)
	}
	return nil
}

func formatAuthorizedKey(key authorizedKey) (string, error) {
	algorithm, ok := keyAlgorithms[key.KeyType]
	if !ok {
		return "", fmt.Errorf("unsupported key type %v", key.KeyType)
	}

	encoded, err := validateAndEncodeAuthorizedKey(key.AuthorizedKey, algorithm)
	if err != nil {
		return "", err
	}

	formattedOptions, err := formatOptions(key.Options)
	if err != nil {
		return "", err
	}

	var fields []string
	if len(formattedOptions) > 0 {
		fields = append(fields, strings.Join(formattedOptions, ","))
	}
	fields = append(fields, algorithm, encoded)
	if key.Description != "" {
		// The description occupies the rest of this authorized_keys line. A line
		// break could inject another key, and a NUL can truncate native consumers.
		if hasInvalidText(key.Description) {
			return "", fmt.Errorf("description contains a newline or NUL byte")
		}
		fields = append(fields, key.Description)
	}
	return strings.Join(fields, " "), nil
}

func formatAuthorizedUser(user sshAuthorizedUser) (string, error) {
	if err := validateAuthorizedUser(user.AuthorizedUser); err != nil {
		return "", err
	}
	formattedOptions, err := formatOptions(user.Options)
	if err != nil {
		return "", err
	}

	// OpenSSH permits the same comma-separated authorization options before a
	// user that it permits before a public key.
	if len(formattedOptions) == 0 {
		return user.AuthorizedUser, nil
	}
	return strings.Join(formattedOptions, ",") + " " + user.AuthorizedUser, nil
}

func validateAuthorizedUser(user string) error {
	// An authorized user is one whitespace-delimited token in the OpenSSH file.
	// Reject whitespace and controls so one value cannot add a comment, option,
	// or a second user line. A leading '#' would turn the line into a comment.
	if user == "" || strings.HasPrefix(user, "#") {
		return fmt.Errorf("invalid authorized user %q", user)
	}
	for _, r := range user {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return fmt.Errorf("invalid authorized user %q", user)
		}
	}
	return nil
}

func validateAndEncodeAuthorizedKey(encoded, algorithm string) (string, error) {
	// Proto JSON represents a bytes field as base64. OpenSSH also expects its
	// binary public-key blob in base64, so decode for validation and then return
	// a canonical encoding for the output file.
	decoded, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return "", fmt.Errorf("decoding authorized key: %w", err)
	}
	if directErr := validateKeyAlgorithm(decoded, algorithm); directErr == nil {
		return base64.StdEncoding.EncodeToString(decoded), nil
	} else {
		// Some Credentialz producers store the base64 key blob in the bytes
		// field. Proto JSON base64-encodes that field again, so accept and
		// remove this additional encoding layer as well.
		inner, innerErr := base64.StdEncoding.DecodeString(string(decoded))
		if innerErr != nil {
			return "", directErr
		}
		if innerErr := validateKeyAlgorithm(inner, algorithm); innerErr != nil {
			return "", innerErr
		}
		return base64.StdEncoding.EncodeToString(inner), nil
	}
}

func validateKeyAlgorithm(key []byte, want string) error {
	// An SSH public-key blob starts with a uint32 length followed by its
	// algorithm name. Checking that embedded name catches truncated blobs and
	// prevents key_type metadata from labelling a different kind of key.
	if len(key) < 4 {
		return fmt.Errorf("authorized key is not a valid SSH public key blob")
	}
	length := binary.BigEndian.Uint32(key[:4])
	if uint64(length) > uint64(len(key)-4) {
		return fmt.Errorf("authorized key is not a valid SSH public key blob")
	}
	got := string(key[4 : 4+length])
	if got != want {
		return fmt.Errorf("authorized key algorithm %q does not match key type %q", got, want)
	}
	return nil
}

func formatOptions(options []option) ([]string, error) {
	formattedOptions := make([]string, 0, len(options))
	for _, opt := range options {
		formatted, err := formatOption(opt)
		if err != nil {
			return nil, err
		}
		formattedOptions = append(formattedOptions, formatted)
	}
	return formattedOptions, nil
}

func formatOption(opt option) (string, error) {
	// Option.id and Option.name are a protobuf oneof. Accepting both would make
	// it ambiguous whether the standard or custom spelling should win.
	if opt.ID != "" && opt.Name != "" {
		return "", fmt.Errorf("SSH option specifies both id and name")
	}

	var spec optionSpec
	if opt.ID != "" {
		var ok bool
		spec, ok = standardOptions[opt.ID]
		// Silently dropping an unknown option could remove an access restriction,
		// so reject the entire credentials section instead.
		if !ok {
			return "", fmt.Errorf("unsupported SSH option %q", opt.ID)
		}
	} else {
		if !validOptionName(opt.Name) {
			return "", fmt.Errorf("invalid SSH option name %q", opt.Name)
		}
		spec = optionSpec{name: opt.Name, hasValue: opt.Value != ""}
	}

	if !spec.hasValue {
		if opt.Value != "" {
			return "", fmt.Errorf("SSH option %q does not accept a value", spec.name)
		}
		return spec.name, nil
	}
	if opt.Value == "" {
		return "", fmt.Errorf("SSH option %q requires a value", spec.name)
	}
	if hasInvalidText(opt.Value) {
		return "", fmt.Errorf("SSH option %q contains a newline or NUL byte", spec.name)
	}
	// Option values are double-quoted in OpenSSH authorization files. Escape the
	// two characters that can otherwise terminate or alter the quoted value.
	value := strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(opt.Value)
	return fmt.Sprintf(`%s="%s"`, spec.name, value), nil
}

func validOptionName(name string) bool {
	if name == "" {
		return false
	}
	// Spaces, commas, equals signs, and quotes are OpenSSH authorization syntax.
	// Limit custom names to the token characters OpenSSH option names use so a
	// name cannot add another option or change the remainder of the line.
	for _, r := range name {
		if (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') &&
			(r < '0' || r > '9') && r != '-' {
			return false
		}
	}
	return true
}

func hasInvalidText(value string) bool {
	// OpenSSH authorization files are line-oriented: CR/LF could inject another
	// entry. NUL is rejected because native parsers and tooling can treat it as
	// end-of-string.
	return strings.ContainsAny(value, "\r\n\x00")
}
