#!/bin/bash

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly TEST_DIR
readonly UTILS_SH="${TEST_DIR}/../utils.sh"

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

    # shellcheck source=../utils.sh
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
    else
        echo "FAIL: ${test_name}"
        exit 1
    fi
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

main() {
    test_umount_recursive_no_mountpoint
    test_umount_recursive_recursive_umount
    test_umount_recursive_decodes_escaped_mountpoint
    test_umount_recursive_logs_failure
}

main "$@"
