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
