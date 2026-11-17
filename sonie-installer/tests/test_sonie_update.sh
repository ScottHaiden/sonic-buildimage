#!/bin/bash
# test_sonie_update.sh
# Verifies that when install_env="sonie", the installer:
# 1. Skips install_esp_bootloader
# 2. Calls update_sonie_grub_config (simulated)

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER_ROOT="$(dirname "${TEST_DIR}")"
INSTALL_SCRIPT="${INSTALLER_ROOT}/install.sh"
TEMP_SCRIPT="$(mktemp)"
export SCRIPT_DIR="${INSTALLER_ROOT}"

cleanup() {
    rm -f "${TEMP_SCRIPT}"
    rm -rf "${MOCK_DIR}"
}
trap cleanup EXIT

MOCK_DIR=$(mktemp -d)

# Setup Mocks
setup_mocks() {
    export install_env="sonie"
    export is_ram_root=1
    export is_onie=0
    export platform="test_sonie_platform"
    export onie_platform="test_onie_platform"
    export blk_dev="/dev/mockblk"

    # Mock environment variables expected by default_platform.conf
    export CONSOLE_PORT="0x3f8"
    export CONSOLE_SPEED="115200"
    export CONSOLE_DEV="0"
    export sonie_part_size="100"
    export sonie_volume_label="SONIE-OS"
    export sonie_volume_revision_label="SONIE-OS-v1"

    export ONIE_INSTALLER_PAYLOAD="${MOCK_DIR}/payload.zip"
    touch "${ONIE_INSTALLER_PAYLOAD}"

    # Mock Logging
    log_info() { echo "INFO: $*"; }
    log_warn() { echo "WARN: $*"; }
    log_error() { echo "ERROR: $*"; }

    # Mock helpers
    read_conf_file() { :; }
    _trap_push() { :; }

    # Mock ESP content
    mkdir -p "${MOCK_DIR}/tmp_mount/EFI/SONiC-OS"
    touch "${MOCK_DIR}/tmp_mount/EFI/SONiC-OS/grub.cfg"
    echo "# Master Config" > "${MOCK_DIR}/tmp_mount/EFI/SONiC-OS/grub.cfg"

    # Mock System Commands
    mount() { echo "MOCK: mount $*"; }
    umount() { echo "MOCK: umount $*"; }
    mkdir() { echo "MOCK: mkdir $*"; }
    rmdir() { echo "MOCK: rmdir $*"; }
    mktemp() {
        if [[ "$*" == "-d" ]]; then
            echo "${MOCK_DIR}/tmp_mount"
        else
            echo "${MOCK_DIR}/tmp_file"
        fi
    }
    id() { echo 0; }

    unzip() { echo "MOCK: unzip $*"; }

    # Mock default_platform.conf functions
    detect_environment() { export install_env="sonie"; echo "MOCK: detect_environment set install_env=sonie"; }
    detect_block_device() {
        export blk_dev="/dev/mockblk"
        export cur_part="/dev/mockblk1"
        echo "MOCK: detect_block_device set blk_dev=$blk_dev";
    }
    load_configs() { :; }
    check_root() { :; }
    detect_machine_conf() { :; }
    check_asic_platform() { :; }

    # Mock partition creation (we don't care about details here)
    create_partition() { echo "MOCK: create_partition"; }
    mount_partition() {
        export sonie_mnt="${MOCK_DIR}/mnt"
        export demo_mnt="${sonie_mnt}"
        command mkdir -p "${sonie_mnt}/grub"
        echo "MOCK: mount_partition set sonie_mnt=$sonie_mnt"
    }

    # Mock install_esp_bootloader call (spy)

    # Mock grub-install
    grub-install() {
        echo "MOCK: grub-install $*"
        # In sonie mode, we might WANT nvram update, so don't enforce --no-nvram
        # if [[ "$*" != *"--no-nvram"* ]]; then
        #      echo "FAIL: grub-install missing --no-nvram"
        #      return 1
        # fi
        return 0
    }

    efibootmgr() {
        if [[ "$*" == *"-B"* ]]; then
             echo "FAIL: efibootmgr -B called (should skip cleanup)"
             return 1
        fi
        echo "MOCK: efibootmgr $*"
    }
}

# Source the script (stripping main)
sed '$d' "${INSTALL_SCRIPT}" > "${TEMP_SCRIPT}"
# Patch TEMP_SCRIPT to comment out sourcing of default_platform.conf
sed -i 's|\. "${SCRIPT_DIR}/default_platform.conf"|# . "${SCRIPT_DIR}/default_platform.conf"|' "${TEMP_SCRIPT}"
# Patch TEMP_SCRIPT to use the correct SCRIPT_DIR (prevent overwrite)
sed -i 's|SCRIPT_DIR="\$(cd "\${0%/\*}" && pwd)"|:|' "${TEMP_SCRIPT}"
sed -i 's|SCRIPT_DIR="\$(pwd)"|:|' "${TEMP_SCRIPT}"

# Helper to run test for a specific environment
run_test_case() {
    local test_env_name=$1
    local expect_no_nvram=$2

    echo "----------------------------------------------------------------"
    echo "Running Test Case: Env=${test_env_name}, Expect --no-nvram=${expect_no_nvram}"
    echo "----------------------------------------------------------------"

    (
        # Setup specific MOCK_DIR for this run
        MOCK_DIR=$(command mktemp -d)
        trap 'rm -rf "${MOCK_DIR}"' EXIT

        # Source default_platform.conf manually first
        . "${INSTALLER_ROOT}/default_platform.conf"

        # Now source install.sh (patched)
        # shellcheck source=/dev/null
        . "${TEMP_SCRIPT}"

        # Setup mocks with dynamic environment
        setup_mocks() {
            export install_env="${test_env_name}"
            export TARGET_BOOTLOADER="grub"
            export SCRIPT_DIR="${MOCK_DIR}"
            export efivars_path="${MOCK_DIR}/efivars"
            # Default to sonie-like behavior for other vars unless specified
            export is_ram_root=1
            export is_onie=0
            export platform="test_sonie_platform"
            export onie_platform="test_onie_platform"
            export blk_dev="/dev/mockblk"

            # Mock environment variables expected by default_platform.conf
            export CONSOLE_PORT="0x3f8"
            export CONSOLE_SPEED="115200"
            export CONSOLE_DEV="0"
            export sonie_part_size="100"
            export sonie_volume_label="SONIE-OS"
            export sonie_volume_revision_label="SONIE-OS-v1"

            export ONIE_INSTALLER_PAYLOAD="${MOCK_DIR}/payload.zip"
            touch "${ONIE_INSTALLER_PAYLOAD}"

            # Mock Logging
            log_info() { echo "INFO: $*"; }
            log_warn() { echo "WARN: $*"; }
            log_error() { echo "ERROR: $*"; }

            # Mock helpers
            read_conf_file() { :; }
            _trap_push() { :; }
            trap_push() { :; }
            dp_num_by_name() {
                if [ "$2" = "ESP" ]; then echo "1"; fi
            }

            # Mock ESP content
            command mkdir -p "${MOCK_DIR}/tmp_mount/EFI/SONiC-OS"
            touch "${MOCK_DIR}/tmp_mount/EFI/SONiC-OS/grub.cfg"
            echo "# Master Config" > "${MOCK_DIR}/tmp_mount/EFI/SONiC-OS/grub.cfg"

            # Mock System Commands
            mount() { echo "MOCK: mount $*"; }
            umount() { echo "MOCK: umount $*"; }
            mkdir() {
                if [[ "$*" == *"/host"* ]] || [[ "$*" == *"/boot"* ]] || [[ "$*" == *"/efi"* ]]; then
                     echo "MOCK: mkdir $* (simulated)"
                     return 0
                fi
                command mkdir "$@"
                echo "MOCK: mkdir $*"
            }
            rmdir() { command rm -rf "$@"; echo "MOCK: rmdir $*"; }
            mountpoint() { return 1; }
            mktemp() {
                if [[ "$*" == "-d" ]]; then
                    command mkdir -p "${MOCK_DIR}/tmp_mount"
                    echo "${MOCK_DIR}/tmp_mount"
                else
                    touch "${MOCK_DIR}/tmp_file"
                    echo "${MOCK_DIR}/tmp_file"
                fi
            }
            id() { echo 0; }

            unzip() { echo "MOCK: unzip $*"; }

            # Mock default_platform.conf functions
            detect_environment() {
                export install_env="${test_env_name}"
                echo "MOCK: detect_environment set install_env=${test_env_name}"
            }
            detect_block_device() {
                export blk_dev="/dev/mockblk"
                export cur_part="/dev/mockblk1"
                echo "MOCK: detect_block_device set blk_dev=$blk_dev";
            }
            load_configs() { :; }
            check_root() { :; }
            detect_machine_conf() { :; }
            check_asic_platform() { :; }

            # Mock partition creation (we don't care about details here)
            create_partition() { echo "MOCK: create_partition"; }
            mount_partition() {
                export sonie_mnt="${MOCK_DIR}/mnt"
                export demo_mnt="${sonie_mnt}"
                command mkdir -p "${sonie_mnt}/grub"
                echo "MOCK: mount_partition set sonie_mnt=$sonie_mnt"
            }

            # Mock grub-install
            grub-install() {
                echo "MOCK: grub-install $*"
                if [ "${expect_no_nvram}" = "yes" ]; then
                     if [[ "$*" != *"--no-nvram"* ]]; then
                          echo "FAIL: grub-install missing --no-nvram (Expected for ${test_env_name})"
                          return 1
                     fi
                else
                     if [[ "$*" == *"--no-nvram"* ]]; then
                          echo "FAIL: grub-install has --no-nvram (Unexpected for ${test_env_name})"
                          return 1
                     fi
                fi
                return 0
            }

            efibootmgr() {
                if [[ "$*" == *"-B"* ]]; then
                     echo "FAIL: efibootmgr -B called (should skip cleanup)"
                     return 1
                fi
                echo "MOCK: efibootmgr $*"
            }
        }

        # Now setup mocks (overrides functions from default_platform.conf)
        setup_mocks

        cd "${INSTALLER_ROOT}" || exit 1

        # Create a dummy UKI so find finds it
        command mkdir -p "${MOCK_DIR}/mnt"
        touch "${MOCK_DIR}/mnt/sonie-test_onie_platform.efi"

        # Seed existing grub.cfg with SONiC entries for merging test
        command mkdir -p "${MOCK_DIR}/mnt/grub"
        cat > "${MOCK_DIR}/mnt/grub/grub.cfg" <<EOF
menuentry 'SONiC-OS-Old' {
    search --label Old
    chainloader /old.efi
}
menuentry 'SONiC-OS-Older' {
    search --label Older
    chainloader /older.efi
}
EOF

        main

        # Verify Content in OUTPUT grub.cfg
        local grub_cfg="${MOCK_DIR}/mnt/grub/grub.cfg"

        if grep -q "menuentry 'SONIC_A'" "${grub_cfg}"; then
            echo "PASS: grub.cfg contains SONIC_A"
        else
            echo "FAIL: grub.cfg missing SONIC_A"
            exit 1
        fi

        if grep -q "menuentry 'SONIC_B'" "${grub_cfg}"; then
             echo "PASS: grub.cfg contains SONIC_B"
        else
             echo "FAIL: grub.cfg missing SONIC_B"
             exit 1
        fi

        # Verify SONIE is last? (or at least present)
        if grep -q "menuentry 'SONIE'" "${grub_cfg}"; then
             echo "PASS: grub.cfg contains SONIE"
        else
             echo "FAIL: grub.cfg missing SONIE"
             exit 1
        fi

        local order
        order=$(grep "menuentry " "${grub_cfg}" | cut -d "'" -f 2 | tr '\n' ',')
        if [[ "$order" == "SONIC_A,SONIC_B,SONIE,"* ]]; then
             echo "PASS: Order is correct: $order"
        else
             echo "FAIL: Order incorrect: $order"
             rm -rf "${MOCK_DIR}"
             exit 1
        fi
        rm -rf "${MOCK_DIR}"
    ) || exit 1
}

run_sonic_test_case() {
    echo "----------------------------------------------------------------"
    echo "Running Test Case: Env=sonic, Expect XBOOTLDR update only (no ESP changes)"
    echo "----------------------------------------------------------------"

    (
        MOCK_DIR=$(command mktemp -d)
        trap 'rm -rf "${MOCK_DIR}"' EXIT

        . "${INSTALLER_ROOT}/default_platform.conf"
        # shellcheck source=/dev/null
        . "${TEMP_SCRIPT}"

        export install_env="sonic"
        export TARGET_BOOTLOADER="systemd-boot"
        export SCRIPT_DIR="${MOCK_DIR}"
        export efivars_path="${MOCK_DIR}/efivars"
        export image_version="20261110.01"
        export is_ram_root=0
        export is_onie=0
        export platform="test_sonie_platform"
        export onie_platform="test_onie_platform"
        export blk_dev="/dev/mockblk"

        touch "${MOCK_DIR}/payload.zip"
        command mkdir -p "${MOCK_DIR}/tmp_mount"
        touch "${MOCK_DIR}/tmp_mount/sonie-test_onie_platform.efi"

        log_info() { echo "INFO: $*"; }
        log_warn() { echo "WARN: $*"; }
        log_error() { echo "ERROR: $*"; }

        read_conf_file() { :; }
        _trap_push() { :; }
        trap_push() { :; }
        findfs() { return 0; }

        mount() { echo "MOCK: mount $*"; }
        umount() { echo "MOCK: umount $*"; }
        mkdir() {
            if [[ "$*" == *"/host"* ]] || [[ "$*" == *"/boot"* ]] || [[ "$*" == *"/efi"* ]]; then
                echo "MOCK: mkdir $* (simulated)"
                return 0
            fi
            command mkdir "$@"
            echo "MOCK: mkdir $*"
        }
        rmdir() { command rm -rf "$@"; echo "MOCK: rmdir $*"; }
        mountpoint() { return 1; }
        mktemp() {
            if [[ "$*" == "-d" ]]; then
                command mkdir -p "${MOCK_DIR}/tmp_mount"
                echo "${MOCK_DIR}/tmp_mount"
            else
                touch "${MOCK_DIR}/tmp_file"
                echo "${MOCK_DIR}/tmp_file"
            fi
        }
        id() { echo 0; }
        unzip() { echo "MOCK: unzip $*"; }

        detect_environment() {
            export install_env="sonic"
            echo "MOCK: detect_environment set install_env=sonic"
        }
        detect_block_device() {
            export blk_dev="/dev/mockblk"
            echo "MOCK: detect_block_device set blk_dev=$blk_dev"
        }
        load_configs() { :; }
        check_root() { :; }
        detect_machine_conf() { :; }
        check_asic_platform() { :; }
        create_partition() {
            echo "FAIL: create_partition should not be called in sonic"
            exit 1
        }
        install_esp_bootloader() {
            echo "FAIL: install_esp_bootloader should not be called in sonic"
            exit 1
        }

        cd "${INSTALLER_ROOT}" || exit 1
        main

        local conf_file="${MOCK_DIR}/tmp_mount/loader/entries/sonie+1-0.conf"
        if [ ! -f "${conf_file}" ]; then
            echo "FAIL: ${conf_file} was not created"
            exit 1
        fi
        if ! grep -Fxq "version 20261110.01" "${conf_file}"; then
            echo "FAIL: ${conf_file} missing expected version"
            exit 1
        fi
        if ! grep -Fxq "linux /sonie-test_onie_platform.efi" "${conf_file}"; then
            echo "FAIL: ${conf_file} missing expected linux payload"
            rm -rf "${MOCK_DIR}"
            exit 1
        fi
        rm -rf "${MOCK_DIR}"
        echo "PASS: sonic environment updated XBOOTLDR entry without touching ESP"
    ) || exit 1
}

run_secure_boot_test_case() {
    local test_env_name="$1"
    local verify_rc="$2"
    echo "----------------------------------------------------------------"
    echo "Running Test Case: Env=${test_env_name}, Secure Boot verify_rc=${verify_rc}"
    echo "----------------------------------------------------------------"

    local rc=0
    (
        MOCK_DIR=$(command mktemp -d)
        trap 'rm -rf "${MOCK_DIR}"' EXIT

        . "${INSTALLER_ROOT}/default_platform.conf"
        # shellcheck source=/dev/null
        . "${TEMP_SCRIPT}"

        export install_env="${test_env_name}"
        export TARGET_BOOTLOADER="systemd-boot"
        export SCRIPT_DIR="${MOCK_DIR}"
        export efivars_path="${MOCK_DIR}/efivars"
        export image_version="20261110.01"
        export platform="test_sonie_platform"
        export onie_platform="test_onie_platform"

        command mkdir -p "${efivars_path}" "${MOCK_DIR}/tmp_mount"
        printf '\006\000\000\000\001' > "${efivars_path}/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
        touch "${MOCK_DIR}/payload.zip" "${MOCK_DIR}/tmp_mount/sonie-test_onie_platform.efi"

        log_info() { echo "INFO: $*"; }
        log_warn() { echo "WARN: $*"; }
        log_error() { echo "ERROR: $*"; }
        _trap_push() { :; }
        trap_push() { :; }
        detect_environment() { export install_env="${test_env_name}"; }
        load_configs() { :; }
        check_root() { :; }
        detect_machine_conf() { :; }
        check_asic_platform() { :; }

        verify_zip_efi_secure_boot() {
            [ "$1" = "${MOCK_DIR}/payload.zip" ] && [ "$2" = "sonie*.efi" ] || exit 2
            return "${verify_rc}"
        }
        # Sentinel exit 99 proves execution reached partitioning/mounting stage.
        create_partition() { exit 99; }
        mount_partition() { exit 99; }
        findfs() { exit 99; }
        mount() { exit 99; }

        main
    ) || rc=$?

    local expected_rc=1
    [ "${verify_rc}" -eq 0 ] && expected_rc=99
    if [ "${rc}" -eq "${expected_rc}" ]; then
        echo "PASS: Env=${test_env_name} verify_rc=${verify_rc} exited with ${rc}"
    else
        echo "FAIL: expected exit ${expected_rc}, got ${rc}"
        exit 1
    fi
}

# Run tests for all environments
# sonie: expects NO --no-nvram
# onie: expects --no-nvram
# sonic: expects XBOOTLDR entry update without touching ESP

run_test_case "sonie" "no"
run_sonic_test_case
run_test_case "onie" "yes"
run_secure_boot_test_case "sonie" 1
run_secure_boot_test_case "sonic" 1
run_secure_boot_test_case "sonic" 0
