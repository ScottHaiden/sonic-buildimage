#!/bin/bash

# shellcheck disable=SC2329,SC1090,SC2034

# Test harness for dplib.sh

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
readonly SCRIPT_DIR
readonly UTILS_SH="${SCRIPT_DIR}/../utils.sh"
readonly DPLIB_SH="${SCRIPT_DIR}/../dplib.sh"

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

setup_dplib() {
    unset UTILS_SH_SOURCED
    # shellcheck source=utils.sh
    . "${UTILS_SH}"
    # shellcheck source=dplib.sh
    . "${DPLIB_SH}"
}

# --- Tests ---

#######################################
# Verifies dp_table parsing and failure handling.
#######################################
test_dp_table() {
    echo "test_dp_table..."
    if (
        setup_dplib

        sgdisk() {
            cat <<'EOF'
Disk /dev/sda: 1000000 sectors, 488.3 MiB
Number  Start (sector)    End (sector)  Size       Code  Name
   1            2048         8390655   4.0 GiB     EF00  ESP
   3        16779264        25167871   4.0 GiB     EA00  XBOOTLDR
EOF
        }

        local res expected
        res="$(dp_table "/dev/sda")"
        expected="$(printf '   1            2048         8390655   4.0 GiB     EF00  ESP\n   3        16779264        25167871   4.0 GiB     EA00  XBOOTLDR')"
        assert_equal "${expected}" "${res}" "dp_table should return only numbered partition rows"

        # Unpartitioned disk / sgdisk failure should return 0 and empty string
        sgdisk() { return 1; }
        res="$(dp_table "/dev/sda")"
        assert_equal "" "${res}" "dp_table should return empty string when sgdisk fails"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_first_num_available logic.
#######################################
test_dp_first_num_available() {
    echo "test_dp_first_num_available..."
    if (
        setup_dplib

        # Empty table -> 1
        dp_table() { :; }
        assert_equal "1" "$(dp_first_num_available "/dev/sda")" \
            "Empty partition table should yield 1"

        # Gap at partition 2 (1 and 3 exist) -> 2
        dp_table() {
            printf '   1   2048   4095   1M   EF00   ESP\n   3   8192   10239  1M   8300   ROOT\n'
        }
        assert_equal "2" "$(dp_first_num_available "/dev/sda")" \
            "Table with partitions 1 and 3 should yield 2"

        # Contiguous partitions 1, 2, 3 -> 4
        dp_table() {
            printf '   1   2048   4095   1M   EF00   ESP\n   2   4096   8191   2M   EF00   ESP_B\n   3   8192   10239  1M   8300   ROOT\n'
        }
        assert_equal "4" "$(dp_first_num_available "/dev/sda")" \
            "Table with partitions 1, 2, 3 should yield 4"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_get invokes blkid with proper partition device and property.
#######################################
test_dp_get() {
    echo "test_dp_get..."
    if (
        setup_dplib

        blkid() {
            echo "blkid_args:$*"
        }

        assert_equal "blkid_args:-s PARTLABEL -o value /dev/nvme0n1p1" \
            "$(dp_get "/dev/nvme0n1" "1" "PARTLABEL")" \
            "dp_get on nvme device should query /dev/nvme0n1p1"

        assert_equal "blkid_args:-s TYPE -o value /dev/sda2" \
            "$(dp_get "/dev/sda" "2" "TYPE")" \
            "dp_get on sda device should query /dev/sda2"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_num_by_name resolves partition number by PARTLABEL.
#######################################
test_dp_num_by_name() {
    echo "test_dp_num_by_name..."
    if (
        setup_dplib

        # Found case
        blkid() {
            if [[ "$*" == *"PARTLABEL=XBOOTLDR"* ]]; then
                echo "/dev/nvme0n1p3"
            fi
        }
        dp_find_partnum_from_dev() {
            assert_equal "/dev/nvme0n1p3" "$1" "dp_num_by_name should pass pdev to dp_find_partnum_from_dev"
            echo "3"
        }

        assert_equal "3" "$(dp_num_by_name "/dev/nvme0n1" "XBOOTLDR")" \
            "dp_num_by_name should return partition number when found"

        # Not found case
        blkid() { :; }
        if dp_num_by_name "/dev/nvme0n1" "MISSING"; then
            echo "FAIL: expected dp_num_by_name to return non-zero when PARTLABEL not found"
            exit 1
        fi
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_probe syncs partition table with partx / partprobe.
#######################################
test_dp_probe() {
    echo "test_dp_probe..."
    if (
        setup_dplib

        local log_file
        log_file="$(mktemp)"

        partx() { echo "partx $*" >> "${log_file}"; return 0; }
        partprobe() { echo "partprobe $*" >> "${log_file}"; return 0; }

        dp_probe "/dev/sda" "2"
        assert_equal "partx -a --nr 2 /dev/sda" "$(cat "${log_file}")" \
            "dp_probe with partition number should call partx -a --nr"

        : > "${log_file}"
        dp_probe "/dev/sda"
        assert_equal "partx -a /dev/sda" "$(cat "${log_file}")" \
            "dp_probe without partition number should call partx -a"

        # Fallback to partprobe when partx fails
        : > "${log_file}"
        partx() { return 1; }
        dp_probe "/dev/sda" "2"
        assert_equal "partprobe /dev/sda" "$(cat "${log_file}")" \
            "dp_probe should fall back to partprobe when partx fails"

        # Fallback to true when both fail
        partprobe() { return 1; }
        if ! dp_probe "/dev/sda"; then
            echo "FAIL: dp_probe should succeed even if both partx and partprobe fail"
            exit 1
        fi

        rm -f "${log_file}"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_log, line, and dp_fail helpers.
#######################################
test_helpers_log_line_fail() {
    echo "test_helpers_log_line_fail..."
    if (
        setup_dplib

        assert_equal "[dplib] hello world" "$(dp_log "hello" "world")" \
            "dp_log should prefix with [dplib]"

        local input
        input="$(printf 'alpha\nbeta\ngamma\n')"
        assert_equal "beta" "$(echo "${input}" | line 2)" \
            "line 2 should extract second line"

        local err ret=0
        err="$( (dp_fail "disk error") 2>&1 )" || ret=$?
        assert_equal "1" "${ret}" "dp_fail should exit with code 1"
        assert_equal "[dplib] ERROR: disk error" "${err}" \
            "dp_fail should write error message to stderr"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_name_set and dp_name_ensure.
#######################################
test_dp_name_set_and_ensure() {
    echo "test_dp_name_set_and_ensure..."
    if (
        setup_dplib

        local calls=()
        sgdisk() { calls+=("sgdisk $*"); }
        dp_probe() { calls+=("dp_probe $*"); }

        dp_name_set "/dev/sda" "1" "ESP"
        assert_equal "sgdisk -c 1:ESP /dev/sda|dp_probe /dev/sda 1" \
            "$(IFS='|'; echo "${calls[*]}")" \
            "dp_name_set should call sgdisk -c and dp_probe"

        # dp_name_ensure when name already matches
        calls=()
        dp_get() { echo "ESP"; }
        dp_name_set() { calls+=("dp_name_set $*"); }
        dp_name_ensure "/dev/sda" "1" "ESP" >/dev/null
        assert_equal "0" "${#calls[@]}" \
            "dp_name_ensure should not call dp_name_set when name already matches"

        # dp_name_ensure when name differs
        dp_get() { echo "OLD_ESP"; }
        dp_name_ensure "/dev/sda" "1" "ESP" >/dev/null
        assert_equal "dp_name_set /dev/sda 1 ESP" "${calls[0]:-}" \
            "dp_name_ensure should call dp_name_set when name differs"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_fslabel_set for vfat, ext4, and unknown fs types.
#######################################
test_dp_fslabel_set() {
    echo "test_dp_fslabel_set..."
    if (
        setup_dplib

        fatlabel() { echo "fatlabel $*"; }
        e2label() { echo "e2label $*"; }

        assert_equal "fatlabel /dev/nvme0n1p1 ESP" \
            "$(dp_fslabel_set "/dev/nvme0n1" "1" "vfat" "ESP")" \
            "dp_fslabel_set should call fatlabel for vfat"

        assert_equal "e2label /dev/sda3 ROOT_A" \
            "$(dp_fslabel_set "/dev/sda" "3" "ext4" "ROOT_A")" \
            "dp_fslabel_set should call e2label for ext4"

        assert_equal "" \
            "$(dp_fslabel_set "/dev/sda" "3" "swap" "SWAP")" \
            "dp_fslabel_set should do nothing for unsupported fs types"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_mkfs for vfat, ext4, and invalid fs types.
#######################################
test_dp_mkfs() {
    echo "test_dp_mkfs..."
    if (
        setup_dplib

        local calls=()
        wipefs() { calls+=("wipefs $*"); }
        mkfs.vfat() { calls+=("mkfs.vfat $*"); }
        mkfs.ext4() { calls+=("mkfs.ext4 $*"); }

        dp_mkfs "/dev/nvme0n1" "1" "vfat" "ESP" >/dev/null
        assert_equal "wipefs -a /dev/nvme0n1p1|mkfs.vfat -F 32 -n ESP /dev/nvme0n1p1" \
            "$(IFS='|'; echo "${calls[*]}")" \
            "dp_mkfs should wipefs and call mkfs.vfat for vfat"

        calls=()
        dp_mkfs "/dev/sda" "4" "ext4" "ROOT_A" >/dev/null
        assert_equal "wipefs -a /dev/sda4|mkfs.ext4 -L ROOT_A /dev/sda4" \
            "$(IFS='|'; echo "${calls[*]}")" \
            "dp_mkfs should wipefs and call mkfs.ext4 for ext4"

        if dp_mkfs "/dev/sda" "4" "btrfs" "ROOT_A" >/dev/null; then
            echo "FAIL: dp_mkfs should return 1 for unsupported filesystem type"
            exit 1
        fi
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_fs_ensure re-formats only when TYPE differs and relabels when LABEL differs.
#######################################
test_dp_fs_ensure() {
    echo "test_dp_fs_ensure..."
    if (
        setup_dplib

        local action=""
        dp_mkfs() { action="mkfs $*"; }
        dp_fslabel_set() { action="relabel $*"; }

        # Case 1: TYPE differs -> formats
        dp_get() {
            if [[ "$3" == "TYPE" ]]; then echo "vfat"; fi
        }
        dp_fs_ensure "/dev/sda" "3" "ext4" "ROOT_A" >/dev/null
        assert_equal "mkfs /dev/sda 3 ext4 ROOT_A" "${action}" \
            "dp_fs_ensure should format when TYPE does not match"

        # Case 2: TYPE matches, LABEL differs -> relabels
        action=""
        dp_get() {
            if [[ "$3" == "TYPE" ]]; then echo "ext4";
            elif [[ "$3" == "LABEL" ]]; then echo "OLD_LABEL"; fi
        }
        dp_fs_ensure "/dev/sda" "3" "ext4" "ROOT_A" >/dev/null
        assert_equal "relabel /dev/sda 3 ext4 ROOT_A" "${action}" \
            "dp_fs_ensure should relabel when TYPE matches but LABEL differs"

        # Case 3: Both TYPE and LABEL match -> no-op
        action="none"
        dp_get() {
            if [[ "$3" == "TYPE" ]]; then echo "ext4";
            elif [[ "$3" == "LABEL" ]]; then echo "ROOT_A"; fi
        }
        dp_fs_ensure "/dev/sda" "3" "ext4" "ROOT_A" >/dev/null
        assert_equal "none" "${action}" \
            "dp_fs_ensure should neither format nor relabel when TYPE and LABEL match"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_efi_create, dp_efi, and dp_efi_ensure.
#######################################
test_dp_efi_functions() {
    echo "test_dp_efi_functions..."
    if (
        setup_dplib

        # 1. dp_efi_create success & failure
        local calls=()
        sgdisk() { calls+=("sgdisk $*"); return 0; }
        dp_probe() { calls+=("dp_probe $*"); }
        dp_mkfs() { calls+=("dp_mkfs $*"); }

        dp_efi_create "/dev/sda" "1" "ESP" "0:+128M"
        assert_equal "sgdisk -n 1:0:+128M -c 1:ESP -t 1:EF00 /dev/sda|dp_probe /dev/sda 1|dp_mkfs /dev/sda 1 vfat ESP" \
            "$(IFS='|'; echo "${calls[*]}")" \
            "dp_efi_create should create EF00 partition, probe, and format vfat"

        sgdisk() { return 1; }
        if dp_efi_create "/dev/sda" "1" "ESP" "0:+128M"; then
            echo "FAIL: dp_efi_create should return 1 if sgdisk fails"
            exit 1
        fi

        # 2. dp_efi (finding nth EFI partition)
        dp_table() {
            cat <<'EOF'
   1            2048         8390655   4.0 GiB     EF00  ESP
   2         8390656        16779263   4.0 GiB     EF00  ESP_BACKUP
   3        16779264        25167871   4.0 GiB     EA00  XBOOTLDR
EOF
        }
        assert_equal "1" "$(dp_efi "/dev/sda")" "dp_efi should default to 1st EFI partition"
        assert_equal "2" "$(dp_efi "/dev/sda" "2")" "dp_efi 2 should return 2nd EFI partition"
        assert_equal "" "$(dp_efi "/dev/sda" "3")" "dp_efi 3 should return empty when only 2 exist"

        # 3. dp_efi_ensure when not found -> creates
        calls=()
        dp_efi() { echo ""; }
        dp_first_num_available() { echo "2"; }
        dp_efi_create() { calls+=("dp_efi_create $*"); }
        dp_efi_ensure "/dev/sda" "2" "ESP_BACKUP" "128M" >/dev/null
        assert_equal "dp_efi_create /dev/sda 2 ESP_BACKUP 0:+128M" "${calls[0]:-}" \
            "dp_efi_ensure should create EFI partition when nth ESP is missing"

        # 4. dp_efi_ensure when found -> ensures name and fs
        calls=()
        dp_efi() { echo "1"; }
        dp_name_ensure() { calls+=("dp_name_ensure $*"); }
        dp_fs_ensure() { calls+=("dp_fs_ensure $*"); }
        dp_efi_ensure "/dev/sda" "1" "ESP" "128M" >/dev/null
        assert_equal "dp_name_ensure /dev/sda 1 ESP|dp_fs_ensure /dev/sda 1 vfat ESP" \
            "$(IFS='|'; echo "${calls[*]}")" \
            "dp_efi_ensure should ensure name and vfat fs when ESP exists"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_size_half and dp_span.
#######################################
test_dp_size_half_and_span() {
    echo "test_dp_size_half_and_span..."
    if (
        setup_dplib

        sgdisk() {
            if [[ "$1" == "-F" ]]; then echo "2000";
            elif [[ "$1" == "-E" ]]; then echo "102000"; fi
        }
        assert_equal "50000" "$(dp_size_half "/dev/sda")" \
            "dp_size_half should compute (end - start) / 2"

        assert_equal "0:0" "$(dp_span "MAX")" \
            "dp_span MAX should return 0:0"
        assert_equal "0:+4G" "$(dp_span "4G")" \
            "dp_span 4G should return 0:+4G"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_ext4_create, dp_ext4_ensure, and dp_ext4_ensure_or_fail.
#######################################
test_dp_ext4_functions() {
    echo "test_dp_ext4_functions..."
    if (
        setup_dplib

        # 1. dp_ext4_create
        local calls=()
        sgdisk() { calls+=("sgdisk $*"); return 0; }
        dp_probe() { calls+=("dp_probe $*"); }
        dp_mkfs() { calls+=("dp_mkfs $*"); }

        dp_ext4_create "/dev/sda" "4" "ROOT_A" "0:+30G"
        assert_equal "sgdisk -n 4:0:+30G -c 4:ROOT_A /dev/sda|dp_probe /dev/sda 4|dp_mkfs /dev/sda 4 ext4 ROOT_A" \
            "$(IFS='|'; echo "${calls[*]}")" \
            "dp_ext4_create should create partition, probe, and format ext4"

        sgdisk() { return 1; }
        if dp_ext4_create "/dev/sda" "4" "ROOT_A" "0:+30G"; then
            echo "FAIL: dp_ext4_create should return 1 when sgdisk fails"
            exit 1
        fi

        # 2. dp_ext4_ensure when partition does not exist -> creates
        calls=()
        dp_num_by_name() { return 1; }
        dp_first_num_available() { echo "5"; }
        dp_ext4_create() { calls+=("dp_ext4_create $*"); }
        dp_ext4_ensure "/dev/sda" "LOGS_A" "4G" >/dev/null
        assert_equal "dp_ext4_create /dev/sda 5 LOGS_A 0:+4G" "${calls[0]:-}" \
            "dp_ext4_ensure should create partition when label is not found"

        # 3. dp_ext4_ensure when partition exists -> calls dp_fs_ensure
        calls=()
        dp_num_by_name() { echo "5"; }
        dp_fs_ensure() { calls+=("dp_fs_ensure $*"); }
        dp_ext4_ensure "/dev/sda" "LOGS_A" "4G" >/dev/null
        assert_equal "dp_fs_ensure /dev/sda 5 ext4 LOGS_A" "${calls[0]:-}" \
            "dp_ext4_ensure should ensure ext4 fs when partition exists"

        # 4. dp_ext4_ensure_or_fail
        dp_ext4_ensure() { return 0; }
        dp_ext4_ensure_or_fail "/dev/sda" "SHARED" "MAX"

        dp_ext4_ensure() { return 1; }
        local err ret=0
        err="$( (dp_ext4_ensure_or_fail "/dev/sda" "SHARED" "MAX") 2>&1 )" || ret=$?
        assert_equal "1" "${ret}" "dp_ext4_ensure_or_fail should exit 1 on failure"
        assert_equal "[dplib] ERROR: Unable to create partition 'SHARED' on /dev/sda." "${err}" \
            "dp_ext4_ensure_or_fail should log error via dp_fail"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_find_device_from_partdev logic using mocked sysfs and fallback.
# (Moved from deleted utils_test.sh and extended with fallback tests)
#######################################
test_find_device_from_partdev() {
    echo "test_find_device_from_partdev..."
    if (
        setup_dplib

        assert_equal "/dev/nvme0n1" "$(dp_find_device_from_partdev "/dev/nvme0n1p1")" \
            "Expected /dev/nvme0n1 for partdev nvme0n1p1 via sysfs"
        assert_equal "/dev/sda" "$(dp_find_device_from_partdev "/dev/sda1")" \
            "Expected /dev/sda for partdev sda1 via sysfs"

        assert_equal "/dev/nvme0n1" "$(dp_find_device_from_partdev "/dev/nvme0n1p12")" \
            "Expected /dev/nvme0n1 for partdev nvme0n1p12 via fallback"
        assert_equal "/dev/sdb" "$(dp_find_device_from_partdev "/dev/sdb3")" \
            "Expected /dev/sdb for partdev sdb3 via fallback"
        assert_equal "/dev/mmcblk0" "$(dp_find_device_from_partdev "/dev/mmcblk0p2")" \
            "Expected /dev/mmcblk0 for partdev mmcblk0p2 via fallback"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies dp_find_partnum_from_dev using mocked sysfs.
#######################################
test_find_partnum_from_dev() {
    echo "test_find_partnum_from_dev..."
    if (
        setup_dplib

        local mock_sys
        mock_sys="$(mktemp -d)"
        export SYSFS_BASE="${mock_sys}"

        mkdir -p "${mock_sys}/nvme0n1p3"
        echo "3" > "${mock_sys}/nvme0n1p3/partition"

        assert_equal "3" "$(dp_find_partnum_from_dev "/dev/nvme0n1p3")" \
            "dp_find_partnum_from_dev should read partition number from sysfs"

        # Directory exists but partition file missing
        mkdir -p "${mock_sys}/nvme0n1"
        if dp_find_partnum_from_dev "/dev/nvme0n1" 2>/dev/null; then
            echo "FAIL: expected dp_find_partnum_from_dev to fail when partition file is missing"
            exit 1
        fi

        # Directory missing
        if dp_find_partnum_from_dev "/dev/nonexistent1" 2>/dev/null; then
            echo "FAIL: expected dp_find_partnum_from_dev to fail when sysfs dir is missing"
            exit 1
        fi

        rm -rf "${mock_sys}"
    ); then
        echo "PASS"
    else
        echo "FAILED"
        return 1
    fi
}

#######################################
# Verifies that dp_make_partition_dev correctly handles suffix logic.
# (Moved from deleted utils_test.sh)
#######################################
test_make_partition_dev() {
    echo "test_make_partition_dev..."
    if (
        setup_dplib

        assert_equal "/dev/nvme0n1p1" "$(dp_make_partition_dev "/dev/nvme0n1" "1")" \
            "nvme0n1 should use p suffix"
        assert_equal "/dev/sda1" "$(dp_make_partition_dev "/dev/sda" "1")" \
            "sda should not use p suffix"
        assert_equal "/dev/loop0p2" "$(dp_make_partition_dev "/dev/loop0" "2")" \
            "loop0 should use p suffix"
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
    if [ ! -f "${DPLIB_SH}" ]; then
        echo "Required library dplib.sh is missing."
        exit 1
    fi

    local failures=0
    local tcs=(
        test_dp_table
        test_dp_first_num_available
        test_dp_get
        test_dp_num_by_name
        test_dp_probe
        test_helpers_log_line_fail
        test_dp_name_set_and_ensure
        test_dp_fslabel_set
        test_dp_mkfs
        test_dp_fs_ensure
        test_dp_efi_functions
        test_dp_size_half_and_span
        test_dp_ext4_functions
        test_find_device_from_partdev
        test_find_partnum_from_dev
        test_make_partition_dev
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
