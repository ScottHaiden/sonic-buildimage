#!/bin/bash

# shellcheck disable=SC2329,SC1090,SC2034

# Test harness for utils.sh

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
readonly SCRIPT_DIR
readonly UTILS_SH="${SCRIPT_DIR}/../utils.sh"

assert_equal() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    if [[ "${expected}" != "${actual}" ]]; then
        echo "FAIL: ${message}"
        echo "Expected:"
        printf '%s\n' "${expected}"
        echo "Actual:"
        printf '%s\n' "${actual}"
        exit 1
    fi
}

teardown_test_env() {
    rm -f "${MOUNTS_FILE:-}" "${INFO_LOG:-}" "${ERROR_LOG:-}" "${UMOUNT_LOG:-}"
}

setup_test_env() {
    MOUNTS_FILE="$(mktemp)"
    INFO_LOG="$(mktemp)"
    ERROR_LOG="$(mktemp)"
    UMOUNT_LOG="$(mktemp)"
    trap 'teardown_test_env' EXIT

    # shellcheck source=utils.sh
    . "${UTILS_SH}"

    log_info() { printf '%s\n' "$*" >> "${INFO_LOG}"; }
    log_error() { printf '%s\n' "$*" >> "${ERROR_LOG}"; }
    umount() { printf '%s\n' "$*" >> "${UMOUNT_LOG}"; }
}

run_test_case() {
    local test_name="$1"
    local test_body="$2"
    local ret

    echo "${test_name}..."
    (
        setup_test_env
        "${test_body}"
    )
    ret=$?
    if [[ ${ret} -eq 0 ]]; then
        echo "PASS"
        return 0
    else
        echo "FAIL: ${test_name}"
        return 1
    fi
}

# --- Tests ---

test_include_guard() {
    echo "test_include_guard..."
    if (
        . "${UTILS_SH}"
        assert_equal "1" "${UTILS_SH_SOURCED:-}" "UTILS_SH_SOURCED should be set to 1"

        # Override log_info and re-source; include guard should prevent re-defining it
        log_info() { echo "CUSTOM_INFO: $*"; }
        . "${UTILS_SH}"
        assert_equal "CUSTOM_INFO: hello" "$(log_info "hello")" \
            "Re-sourcing utils.sh should return early without overwriting functions"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

test_log_functions() {
    echo "test_log_functions..."
    if (
        . "${UTILS_SH}"

        local out err
        out="$(log_info "info message")"
        assert_equal "INFO: info message" "${out}" "log_info should write to stdout"

        err="$(log_warn "warn message" 2>&1 >/dev/null)"
        assert_equal "WARN: warn message" "${err}" "log_warn should write to stderr"
        out="$(log_warn "warn message" 2>/dev/null)"
        assert_equal "" "${out}" "log_warn should not write to stdout"

        err="$(log_error "error message" 2>&1 >/dev/null)"
        assert_equal "ERROR: error message" "${err}" "log_error should write to stderr"
        out="$(log_error "error message" 2>/dev/null)"
        assert_equal "" "${out}" "log_error should not write to stdout"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

test_is_mounted_body() {
    cat > "${MOUNTS_FILE}" <<'EOF'
/dev/nvme0n1p3 /host ext4 rw,relatime 0 0
/dev/nvme0n1p2 /host/boot vfat rw,relatime 0 0
EOF

    # Mock awk to read from MOUNTS_FILE instead of /proc/mounts
    awk() {
        local args=()
        local arg
        for arg in "$@"; do
            if [[ "${arg}" == "/proc/mounts" ]]; then
                args+=("${MOUNTS_FILE}")
            else
                args+=("${arg}")
            fi
        done
        command awk "${args[@]}"
    }

    if ! is_mounted "/dev/nvme0n1p3"; then
        echo "FAIL: expected /dev/nvme0n1p3 device to be detected as mounted"
        exit 1
    fi

    if ! is_mounted "/host/boot"; then
        echo "FAIL: expected /host/boot mountpoint to be detected as mounted"
        exit 1
    fi

    if is_mounted "/unmounted/path"; then
        echo "FAIL: expected /unmounted/path to not be mounted"
        exit 1
    fi
    assert_equal "" "$(cat "${ERROR_LOG}")" "absolute paths should not log an error"

    if is_mounted "relative/path"; then
        echo "FAIL: expected relative/path to not be mounted"
        exit 1
    fi
    assert_equal "is_mounted expects an absolute path, but got 'relative/path'" \
        "$(cat "${ERROR_LOG}")" \
        "relative path should log an error"
}

test_is_mounted() {
    run_test_case "test_is_mounted" test_is_mounted_body
}

test_umount_recursive_no_mountpoint_body() {
    local ret

    cat > "${MOUNTS_FILE}" <<'EOF'
/dev/nvme0n1p2 /host/boot vfat rw 0 0
EOF

    proc_mounts="${MOUNTS_FILE}" umount_recursive "/dev/nvme0n1p3"
    ret=$?
    if [[ ${ret} -ne 0 ]]; then
        echo "FAIL: umount_recursive returned ${ret}"
        exit 1
    fi

    assert_equal "" "$(cat "${UMOUNT_LOG}")" \
        "umount should not be called when the device is not mounted"
    assert_equal "No mountpoint found for /dev/nvme0n1p3" "$(cat "${INFO_LOG}")" \
        "missing mountpoints should be logged as info"
    assert_equal "" "$(cat "${ERROR_LOG}")" \
        "missing mountpoints should not log an error"
}

test_umount_recursive_recursive_umount_body() {
    local ret

    cat > "${MOUNTS_FILE}" <<'EOF'
/dev/nvme0n1p3 /host ext4 rw 0 0
/dev/nvme0n1p2 /host/boot vfat rw 0 0
EOF

    proc_mounts="${MOUNTS_FILE}" umount_recursive "/dev/nvme0n1p3"
    ret=$?
    if [[ ${ret} -ne 0 ]]; then
        echo "FAIL: umount_recursive returned ${ret}"
        exit 1
    fi

    assert_equal "-A -R /host" "$(cat "${UMOUNT_LOG}")" \
        "recursive umount should use the device mountpoint"
    assert_equal "Unmounted /dev/nvme0n1p3 via /host" "$(cat "${INFO_LOG}")" \
        "successful recursive umount should be logged"
    assert_equal "" "$(cat "${ERROR_LOG}")" \
        "successful recursive umount should not log an error"
}

test_umount_recursive_decodes_escaped_mountpoint_body() {
    local ret

    cat > "${MOUNTS_FILE}" <<'EOF'
/dev/loop0 /mnt/my\040dir ext4 rw 0 0
EOF

    proc_mounts="${MOUNTS_FILE}" umount_recursive "/dev/loop0"
    ret=$?
    if [[ ${ret} -ne 0 ]]; then
        echo "FAIL: umount_recursive returned ${ret}"
        exit 1
    fi

    assert_equal "-A -R /mnt/my dir" "$(cat "${UMOUNT_LOG}")" \
        "escaped mountpoints should be decoded before umount"
}

test_umount_recursive_logs_failure_body() {
    local ret

    umount() { return 1; }

    cat > "${MOUNTS_FILE}" <<'EOF'
/dev/nvme0n1p3 /host ext4 rw 0 0
/dev/nvme0n1p2 /host/boot vfat rw 0 0
EOF

    proc_mounts="${MOUNTS_FILE}" umount_recursive "/dev/nvme0n1p3"
    ret=$?
    if [[ ${ret} -eq 0 ]]; then
        echo "FAIL: expected umount_recursive to fail"
        exit 1
    fi

    assert_equal "" "$(cat "${INFO_LOG}")" \
        "failed recursive umount should not log success"
    assert_equal "Failed to recursively unmount /host for /dev/nvme0n1p3" \
        "$(cat "${ERROR_LOG}")" \
        "failed recursive umount should be logged"
}

test_umount_recursive_read_failure_body() {
    local ret

    proc_mounts="/nonexistent/mounts/file" umount_recursive "/dev/nvme0n1p3" 2>/dev/null
    ret=$?
    if [[ ${ret} -eq 0 ]]; then
        echo "FAIL: expected umount_recursive to fail when proc_mounts is unreadable"
        exit 1
    fi

    assert_equal "Failed to read mount info for /dev/nvme0n1p3 from /nonexistent/mounts/file" \
        "$(cat "${ERROR_LOG}")" \
        "failed read from proc_mounts should be logged"
}

test_umount_recursive_no_mountpoint() {
    run_test_case "test_umount_recursive_no_mountpoint" \
        test_umount_recursive_no_mountpoint_body
}

test_umount_recursive_recursive_umount() {
    run_test_case "test_umount_recursive_recursive_umount" \
        test_umount_recursive_recursive_umount_body
}

test_umount_recursive_decodes_escaped_mountpoint() {
    run_test_case "test_umount_recursive_decodes_escaped_mountpoint" \
        test_umount_recursive_decodes_escaped_mountpoint_body
}

test_umount_recursive_logs_failure() {
    run_test_case "test_umount_recursive_logs_failure" \
        test_umount_recursive_logs_failure_body
}

test_umount_recursive_read_failure() {
    run_test_case "test_umount_recursive_read_failure" \
        test_umount_recursive_read_failure_body
}

test_trap_push() {
    echo "test_trap_push..."
    if (
        . "${UTILS_SH}"

        local trap_log
        trap_log="$(mktemp)"

        (
            _trap_push "printf 'first\n' >> '${trap_log}'"
            trap_push "printf 'second\n' >> '${trap_log}'"
            trap_push "printf 'third\n' >> '${trap_log}'"
        )

        local expected
        expected="$(printf 'third\nsecond\nfirst\n')"
        assert_equal "${expected}" "$(cat "${trap_log}")" \
            "trap_push should execute commands in LIFO order on exit"

        rm -f "${trap_log}"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

test_partprobe_safe() {
    echo "test_partprobe_safe..."
    if (
        . "${UTILS_SH}"

        # Case 1: partprobe available
        (
            partprobe() { echo "partprobe_called $*"; }
            out="$(partprobe_safe "/dev/sda")"
            assert_equal "partprobe_called /dev/sda" "${out}" \
                "partprobe_safe should use partprobe when available"
        )

        # Case 2: partprobe missing, partx available
        (
            command() {
                if [[ "${1:-}" == "-v" ]]; then
                    case "${2:-}" in
                        partprobe) return 1 ;;
                        partx) return 0 ;;
                        *) builtin command "$@" ;;
                    esac
                else
                    builtin command "$@"
                fi
            }
            partx() {
                if [[ "$1" == "-u" ]]; then
                    echo "partx_u $2"
                    return 0
                fi
            }
            out="$(partprobe_safe "/dev/nvme0n1")"
            assert_equal "partx_u /dev/nvme0n1" "${out}" \
                "partprobe_safe should fall back to partx -u"

            # Fallback from partx -u failure to partx -a
            partx() {
                if [[ "$1" == "-u" ]]; then
                    return 1
                elif [[ "$1" == "-a" ]]; then
                    echo "partx_a $2"
                    return 0
                fi
            }
            out="$(partprobe_safe "/dev/nvme0n1")"
            assert_equal "partx_a /dev/nvme0n1" "${out}" \
                "partprobe_safe should fall back to partx -a if partx -u fails"

            # Missing device argument for partx
            out="$(partprobe_safe "")"
            assert_equal "partx requires a device argument." "${out}" \
                "partprobe_safe should warn when partx has no device arg"
        )

        # Case 3: partprobe and partx missing, blockdev available
        (
            command() {
                if [[ "${1:-}" == "-v" ]]; then
                    case "${2:-}" in
                        partprobe|partx) return 1 ;;
                        blockdev) return 0 ;;
                        *) builtin command "$@" ;;
                    esac
                else
                    builtin command "$@"
                fi
            }
            blockdev() { echo "blockdev_called $*"; }
            out="$(partprobe_safe "/dev/sda")"
            assert_equal "blockdev_called --rereadpt /dev/sda" "${out}" \
                "partprobe_safe should fall back to blockdev --rereadpt"

            out="$(partprobe_safe "")"
            assert_equal "partprobe not found, and blockdev requires a device argument." "${out}" \
                "partprobe_safe should warn when blockdev has no device arg"
        )

        # Case 4: none available
        (
            command() {
                if [[ "${1:-}" == "-v" ]]; then
                    case "${2:-}" in
                        partprobe|partx|blockdev) return 1 ;;
                        *) builtin command "$@" ;;
                    esac
                else
                    builtin command "$@"
                fi
            }
            out="$(partprobe_safe "/dev/sda")"
            assert_equal "partprobe/partx/blockdev not found, assuming partition table updated by sgdisk" \
                "${out}" \
                "partprobe_safe should print fallback message when no tool exists"
        )
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Main test harness execution.
#######################################
# Helper: writes a mock UEFI efivar file with a 4-byte attribute header.
write_mock_efivar() {
    local path="$1"
    shift
    printf '\006\000\000\000' > "${path}"
    if [ "$#" -gt 0 ]; then
        # shellcheck disable=SC2059
        printf "$@" >> "${path}"
    fi
}

test_secure_boot_enabled_body() {
    local tmp
    tmp="$(mktemp -d)"
    local sb_file="${tmp}/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"

    # Missing file -> disabled
    if efivars_path="${tmp}" secure_boot_enabled; then
        echo "FAIL: should return 1 when SecureBoot efivar is missing"
        exit 1
    fi

    # Value 0 -> disabled
    write_mock_efivar "${sb_file}" '\000'
    if efivars_path="${tmp}" secure_boot_enabled; then
        echo "FAIL: should return 1 when SecureBoot efivar is 0"
        exit 1
    fi

    # Truncated (only 4-byte header) -> disabled
    write_mock_efivar "${sb_file}"
    if efivars_path="${tmp}" secure_boot_enabled; then
        echo "FAIL: should return 1 when SecureBoot efivar is truncated"
        exit 1
    fi

    # Value 1 -> enabled
    write_mock_efivar "${sb_file}" '\001'
    if ! efivars_path="${tmp}" secure_boot_enabled; then
        echo "FAIL: should return 0 when SecureBoot efivar is 1"
        exit 1
    fi

    rm -rf "${tmp}"
}

test_secure_boot_enabled() {
    run_test_case "test_secure_boot_enabled" test_secure_boot_enabled_body
}

test_verify_efi_secure_boot_errors_body() {
    local tmp
    tmp="$(mktemp -d)"
    local bin="${tmp}/vmlinuz"
    local db_file="${tmp}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"

    touch "${bin}"
    # Missing required tool
    if PATH=/nonexistent efivars_path="${tmp}" verify_efi_secure_boot "${bin}"; then
        echo "FAIL: should fail when verification tools are missing"; exit 1
    fi
    grep -q "sig-list-to-certs" "${ERROR_LOG}" || { echo "FAIL: expected missing tool error"; exit 1; }

    # Stub tools for remaining error checks
    sig-list-to-certs() { return 0; }
    hash-to-efi-sig-list() { return 0; }
    openssl() { return 0; }
    sbverify() { return 0; }

    # Missing target binary
    rm -f "${bin}"
    if efivars_path="${tmp}" verify_efi_secure_boot "${bin}"; then
        echo "FAIL: should fail when target binary is missing"; exit 1
    fi

    # Missing db efivar
    touch "${bin}"
    if efivars_path="${tmp}" verify_efi_secure_boot "${bin}"; then
        echo "FAIL: should fail when db efivar is missing"; exit 1
    fi

    # Empty db efivar (4-byte header only)
    write_mock_efivar "${db_file}"
    if efivars_path="${tmp}" verify_efi_secure_boot "${bin}"; then
        echo "FAIL: should fail when db efivar is empty"; exit 1
    fi

    rm -rf "${tmp}"
}

test_verify_efi_secure_boot_errors() {
    run_test_case "test_verify_efi_secure_boot_errors" test_verify_efi_secure_boot_errors_body
}

test_verify_efi_secure_boot_mocked_body() {
    local tmp
    tmp="$(mktemp -d)"
    local bin="${tmp}/vmlinuz"
    local db_file="${tmp}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    local dbx_file="${tmp}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    local calls="${tmp}/calls"
    touch "${bin}"
    write_mock_efivar "${db_file}" 'MOCK_DB_ESL'

    SBVERIFY_DB_RC=0
    SBVERIFY_DBX_RC=1
    hash-to-efi-sig-list() { return 0; }
    sig-list-to-certs() {
        case "$2" in
            */db/e)  printf 'D0' > "$2-0.der"; printf 'D1' > "$2-1.der" ;;
            */dbx/e) printf 'R0' > "$2-0.der" ;;
        esac
    }
    openssl() {
        while [ "$#" -gt 0 ]; do
            [ "$1" = "-out" ] && { printf 'PEM' > "$2"; return 0; }
            shift
        done
    }
    sbverify() {
        echo "sbverify $*" >> "${calls}"
        case "$*" in
            */dbx/*) return "${SBVERIFY_DBX_RC}" ;;
            *) return "${SBVERIFY_DB_RC}" ;;
        esac
    }

    # Single sbverify call with all db certs
    : > "${calls}"
    efivars_path="${tmp}" verify_efi_secure_boot "${bin}" ||
        { echo "FAIL: expected verify_efi_secure_boot to pass"; exit 1; }
    assert_equal "1" "$(wc -l < "${calls}" | tr -d ' ')" \
        "sbverify should be invoked once with all db certs"
    grep -q -- "--cert .*/db/e-0.pem --cert .*/db/e-1.pem ${bin}" "${calls}" ||
        { echo "FAIL: expected both db certs passed to sbverify: $(cat "${calls}")"; exit 1; }

    # Fails when sbverify rejects
    SBVERIFY_DB_RC=1
    if efivars_path="${tmp}" verify_efi_secure_boot "${bin}"; then
        echo "FAIL: expected failure when sbverify fails"; exit 1
    fi

    # dbx revocation overrides db
    SBVERIFY_DB_RC=0
    SBVERIFY_DBX_RC=0
    write_mock_efivar "${dbx_file}" 'MOCK_DBX_ESL'
    : > "${ERROR_LOG}"
    if efivars_path="${tmp}" verify_efi_secure_boot "${bin}"; then
        echo "FAIL: expected failure when revoked in dbx"; exit 1
    fi
    grep -q "revoked in dbx" "${ERROR_LOG}" ||
        { echo "FAIL: expected dbx revocation log, got: $(cat "${ERROR_LOG}")"; exit 1; }

    rm -rf "${tmp}"
}

test_verify_efi_secure_boot_mocked() {
    run_test_case "test_verify_efi_secure_boot_mocked" test_verify_efi_secure_boot_mocked_body
}

test_verify_efi_secure_boot_nonseekable_efivar_body() {
    local tmp
    tmp="$(mktemp -d)"
    local bin="${tmp}/vmlinuz"
    local db_file="${tmp}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    local captured_esl="${tmp}/captured.esl"
    touch "${bin}"
    write_mock_efivar "${db_file}" 'MOCK_NONSEEKABLE_DB_ESL'

    # efivarfs entries report S_ISREG but reject lseek() with ESPIPE; GNU
    # coreutils 9.1 tail -c +5 fails if given the file path directly. Reject
    # any file operand to tail to catch regressions on newer coreutils hosts.
    tail() {
        local arg skip_next=0
        for arg in "$@"; do
            if [ "${skip_next}" -eq 1 ]; then
                skip_next=0
                continue
            fi
            case "${arg}" in
                -c|-n) skip_next=1 ;;
                -*) ;;
                *)
                    echo "FAIL: tail must read efivar from stdin, not file '${arg}'" >&2
                    return 1
                    ;;
            esac
        done
        command tail "$@"
    }
    hash-to-efi-sig-list() { return 0; }
    sig-list-to-certs() {
        cp "$1" "${captured_esl}"
        printf 'D0' > "$2-0.der"
    }
    openssl() {
        while [ "$#" -gt 0 ]; do
            [ "$1" = "-out" ] && { printf 'PEM' > "$2"; return 0; }
            shift
        done
    }
    sbverify() { return 0; }

    efivars_path="${tmp}" verify_efi_secure_boot "${bin}" ||
        { echo "FAIL: verify_efi_secure_boot failed with non-seekable efivar guard"; exit 1; }
    assert_equal "MOCK_NONSEEKABLE_DB_ESL" "$(cat "${captured_esl}")" \
        "4-byte efivar header should be stripped before passing ESL to sig-list-to-certs"

    rm -rf "${tmp}"
}

test_verify_efi_secure_boot_nonseekable_efivar() {
    run_test_case "test_verify_efi_secure_boot_nonseekable_efivar" test_verify_efi_secure_boot_nonseekable_efivar_body
}

test_verify_efi_secure_boot_real_crypto_body() {
    local sample_efi="/usr/lib/systemd/boot/efi/systemd-bootx64.efi"
    if [ ! -f "${sample_efi}" ] || \
       ! command -v sbsign >/dev/null 2>&1 || \
       ! command -v sbverify >/dev/null 2>&1 || \
       ! command -v cert-to-efi-sig-list >/dev/null 2>&1 || \
       ! command -v hash-to-efi-sig-list >/dev/null 2>&1 || \
       ! command -v sig-list-to-certs >/dev/null 2>&1; then
        echo "SKIP (real UEFI signing tools or sample EFI not present)"
        return 0
    fi

    local tmp
    tmp="$(mktemp -d)"
    local efivars="${tmp}/efivars"
    mkdir -p "${efivars}"

    openssl req -new -x509 -newkey rsa:2048 -nodes \
        -keyout "${tmp}/k1.key" -out "${tmp}/k1.crt" -days 365 -subj "/CN=Key1" 2>/dev/null
    openssl req -new -x509 -newkey rsa:2048 -nodes \
        -keyout "${tmp}/k2.key" -out "${tmp}/k2.crt" -days 365 -subj "/CN=Key2" 2>/dev/null
    openssl req -new -x509 -newkey rsa:2048 -nodes \
        -keyout "${tmp}/k3.key" -out "${tmp}/k3.crt" -days 365 -subj "/CN=Key3" 2>/dev/null

    sbsign --key "${tmp}/k2.key" --cert "${tmp}/k2.crt" \
        --output "${tmp}/signed_k2.efi" "${sample_efi}" >/dev/null 2>&1
    sbsign --key "${tmp}/k3.key" --cert "${tmp}/k3.crt" \
        --output "${tmp}/signed_k3.efi" "${sample_efi}" >/dev/null 2>&1
    cp "${sample_efi}" "${tmp}/unsigned.efi"

    # Enroll k1 + k2 into db
    cert-to-efi-sig-list "${tmp}/k1.crt" "${tmp}/k1.esl"
    cert-to-efi-sig-list "${tmp}/k2.crt" "${tmp}/k2.esl"
    printf '\007\000\000\000' > "${efivars}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    cat "${tmp}/k1.esl" "${tmp}/k2.esl" >> "${efivars}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"

    # 1. Signed by enrolled k2 -> PASS
    efivars_path="${efivars}" verify_efi_secure_boot "${tmp}/signed_k2.efi" ||
        { echo "FAIL: binary signed by enrolled db key k2 should verify"; exit 1; }

    # 2. Signed by unenrolled k3 -> FAIL
    if efivars_path="${efivars}" verify_efi_secure_boot "${tmp}/signed_k3.efi"; then
        echo "FAIL: binary signed by unenrolled key k3 should fail"
        exit 1
    fi

    # 3. Unsigned binary -> FAIL
    if efivars_path="${efivars}" verify_efi_secure_boot "${tmp}/unsigned.efi"; then
        echo "FAIL: unsigned binary should fail"
        exit 1
    fi

    # 4. Revoke k2 cert in dbx -> signed_k2 should now FAIL
    printf '\007\000\000\000' > "${efivars}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    cat "${tmp}/k2.esl" >> "${efivars}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    if efivars_path="${efivars}" verify_efi_secure_boot "${tmp}/signed_k2.efi"; then
        echo "FAIL: binary signed by cert revoked in dbx should fail"
        exit 1
    fi

    # 5. Revoke binary Authenticode hash in dbx -> signed_k2 should FAIL
    hash-to-efi-sig-list "${tmp}/signed_k2.efi" "${tmp}/k2_hash.esl" >/dev/null
    printf '\007\000\000\000' > "${efivars}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    cat "${tmp}/k2_hash.esl" >> "${efivars}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    if efivars_path="${efivars}" verify_efi_secure_boot "${tmp}/signed_k2.efi"; then
        echo "FAIL: binary whose hash is revoked in dbx should fail"
        exit 1
    fi

    # 6. Hash allowlist in db (no dbx) -> unsigned binary with allowlisted hash should PASS
    rm -f "${efivars}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    printf '\007\000\000\000' > "${efivars}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    cat "${tmp}/k2_hash.esl" >> "${efivars}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    efivars_path="${efivars}" verify_efi_secure_boot "${tmp}/unsigned.efi" ||
        { echo "FAIL: binary whose Authenticode hash is in db should verify"; exit 1; }

    rm -rf "${tmp}"
}

test_verify_efi_secure_boot_real_crypto() {
    run_test_case "test_verify_efi_secure_boot_real_crypto" test_verify_efi_secure_boot_real_crypto_body
}

test_verify_zip_efi_secure_boot_body() {
    local tmp
    tmp="$(mktemp -d)"
    local verified_log="${tmp}/verified"

    mkdir -p "${tmp}/fs/boot"
    printf 'dummy-kernel' > "${tmp}/fs/boot/vmlinuz-6.1.0-29-2-amd64"
    (cd "${tmp}/fs" && zip -qr "${tmp}/fs.zip" boot/)

    mkdir -p "${tmp}/sonie"
    printf 'dummy-uki' > "${tmp}/sonie/sonie-broadcom.efi"
    (cd "${tmp}/sonie" && zip -qr "${tmp}/sonie.zip" ./*)

    VERIFY_RC=0
    verify_efi_secure_boot() {
        basename "$1" >> "${verified_log}"
        return "${VERIFY_RC}"
    }

    # SONiC kernel zip -> extracts and verifies boot/vmlinuz-*
    : > "${verified_log}"
    verify_zip_efi_secure_boot "${tmp}/fs.zip" "boot/vmlinuz-*" ||
        { echo "FAIL: verify_zip_efi_secure_boot should pass for SONiC kernel"; exit 1; }
    assert_equal "vmlinuz-6.1.0-29-2-amd64" "$(cat "${verified_log}")" \
        "should verify extracted vmlinuz kernel"

    # SONiE payload zip -> extracts and verifies sonie*.efi
    : > "${verified_log}"
    verify_zip_efi_secure_boot "${tmp}/sonie.zip" "sonie*.efi" ||
        { echo "FAIL: verify_zip_efi_secure_boot should pass for SONiE UKI"; exit 1; }
    assert_equal "sonie-broadcom.efi" "$(cat "${verified_log}")" \
        "should verify extracted sonie.efi"

    # Fails when verify_efi_secure_boot fails
    VERIFY_RC=1
    if verify_zip_efi_secure_boot "${tmp}/fs.zip" "boot/vmlinuz-*"; then
        echo "FAIL: should fail when verify_efi_secure_boot fails"
        exit 1
    fi

    # Fails when glob doesn't match any member in zip
    VERIFY_RC=0
    if verify_zip_efi_secure_boot "${tmp}/fs.zip" "sonie*.efi"; then
        echo "FAIL: should fail when zip has no matching files"
        exit 1
    fi

    # Fails when zip does not exist
    if verify_zip_efi_secure_boot "${tmp}/missing.zip" "boot/vmlinuz-*"; then
        echo "FAIL: should fail when zip file is missing"
        exit 1
    fi

    rm -rf "${tmp}"
}

test_verify_zip_efi_secure_boot() {
    run_test_case "test_verify_zip_efi_secure_boot" test_verify_zip_efi_secure_boot_body
}

main() {
    if [ ! -f "${UTILS_SH}" ]; then
        echo "Required library utils.sh is missing."
        exit 1
    fi

    local failures=0
    local tcs=(
        test_include_guard
        test_log_functions
        test_is_mounted
        test_umount_recursive_no_mountpoint
        test_umount_recursive_recursive_umount
        test_umount_recursive_decodes_escaped_mountpoint
        test_umount_recursive_logs_failure
        test_umount_recursive_read_failure
        test_trap_push
        test_partprobe_safe
        test_secure_boot_enabled
        test_verify_efi_secure_boot_errors
        test_verify_efi_secure_boot_mocked
        test_verify_efi_secure_boot_nonseekable_efivar
        test_verify_efi_secure_boot_real_crypto
        test_verify_zip_efi_secure_boot
    )

    for tc in "${tcs[@]}"; do
        if ("${tc}"); then
            echo "${tc} passed."
        else
            echo "${tc} failed."
            ((++failures))
        fi
    done

    echo "${failures} failures..."

    [[ "${failures}" -eq 0 ]] && return 0
    return 1
}

main "$@"
