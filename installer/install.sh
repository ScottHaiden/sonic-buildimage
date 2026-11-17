#!/bin/sh

#  Copyright (C) 2020      Marvell Inc
#  Copyright (C) 2014-2015 Curt Brune <curt@cumulusnetworks.com>
#  Copyright (C) 2014-2015 david_yang <david_yang@accton.com>
#
#  SPDX-License-Identifier:     GPL-2.0

# Constants
# POSIX sh way to get script directory
if [ -n "${0%/*}" ]; then
    SCRIPT_DIR="$(cd "${0%/*}" && pwd)"
else
    SCRIPT_DIR="$(pwd)"
fi
export SCRIPT_DIR

# Source utils
if [ -r "${SCRIPT_DIR}/utils.sh" ]; then
    . "${SCRIPT_DIR}/utils.sh"
else
    echo "ERROR: utils.sh not found in ${SCRIPT_DIR}" >&2
    exit 1
fi
. "${SCRIPT_DIR}/dplib.sh"

_trap_push true

# Do not move this; it needs to match the regex /^image_version="(.*)"$/
image_version="%%IMAGE_VERSION%%"

# Magic string to signal to sonic-installer that this installer supports
# slotwise install; this variable is not used in this script, but do not move
# it, because sonic-installer checks for slotwise install support by searching
# for a line matching `slotwise_install=supported`.
slotwise_install=supported

read_conf_file() {
    local conf_file=$1
    while IFS='=' read -r var value || [ -n "$var" ]
    do
        # remove newline character
        var="$(echo "$var" | tr -d '\r\n')"
        value="$(echo "$value" | tr -d '\r\n')"
        # remove comment string
        var=${var%#*}
        value=${value%#*}
        # skip blank line
        [ -z "$var" ] && continue
        # remove double quote in the beginning
        tmp_val=${value#\"}
        # remove double quote in the end
        value=${tmp_val%\"}
        eval "$var=\"$value\""
    done < "$conf_file"
}

set -e

detect_environment() {
    if grep -q 'root=/dev/ram0' /proc/cmdline; then
        log_info "Installing SONiC in SONIE"
        install_env="sonie"
    elif [ -d "/etc/sonic" ]; then
        log_info "Installing SONiC in SONiC"
        install_env="sonic"
    elif grep -Fxqs "DISTRIB_ID=onie" /etc/lsb-release > /dev/null; then
        log_info "Installing SONiC in ONIE"
        install_env="onie"
    else
        log_info "Installing SONiC in BUILD"
        install_env="build"
    fi
    export install_env
}

detect_machine_conf() {
    # get running machine from conf file
    if [ -r /etc/machine.conf ]; then
        machine_conf=/etc/machine.conf
        read_conf_file "$machine_conf"
    elif [ -r /host/machine.conf ]; then
        machine_conf=/host/machine.conf
        read_conf_file "$machine_conf"
    elif [ -r "${SCRIPT_DIR}/machine.conf" ]; then
        machine_conf="${SCRIPT_DIR}/machine.conf"
        read_conf_file "$machine_conf"
    elif [ -r "./machine.conf" ]; then
        machine_conf="./machine.conf"
        read_conf_file "$machine_conf"
    elif [ "$install_env" != "build" ]; then
        log_error "cannot find machine.conf"
        echo "PWD: $(pwd)" >&2
        echo "SCRIPT_DIR: $SCRIPT_DIR" >&2
        ls -la . >&2
        exit 1
    fi

    if [ -z "$onie_platform" ] && [ -n "$platform" ]; then
        onie_platform="$platform"
    fi
}

check_root() {
    if [ "$(id -u)" -ne 0 ]
        then log_error "Please run as root"
        exit 1
    fi
}

# Find out what slot we're running on in. In SONiC, print A or B depending on
# which slot we're on. In SONIE, return an empty string.
#
# On error, return 1
find_current_slot() {
  if [ "${install_env}" != "sonic" ]; then
    return 0
  fi

  local cand; for cand in A B; do
    # search /proc/cmdline for image-A or image-B; if not present, that's not
    # the current slot so skip it.
    grep -q "loop=/[^/]*image-${cand}/" /proc/cmdline || continue

    echo "${cand}"
    return 0
  done

  # if we get here, we didn't find image-A or image-B, so give up and return an
  # error.
  log_error "Could not identify slot from /proc/cmdline!"
  return 1
}

# Logic for A/B slot selection
# 1. Default to A
# 2. If running SONiC, check which slot is active and pick the other
find_target_slot() {
  if [ "${install_env}" != "sonic" ]; then
    echo "A"
    return 0
  fi

  local cur_slot; cur_slot="$(find_current_slot)" || return 1

  case "${cur_slot}" in
    A) echo "B"; return 0 ;;
    B) echo "A"; return 0 ;;
  esac

  log_error "Detected cur slot as ${cur_slot}, expected A or B"
  return 1
}

TARGET_HOST="/host"

#
# Globals:
#   blk_dev (output)
is_multipartition_scheme() {
  [ -n "$blk_dev" ] || detect_block_device || return 1
  is_multipart "$blk_dev"
}

###################################
# Copy /etc/sonic from squashfs to a given partition.
# Arguments:
#   part_label: FS label of the target partition
#   squashfs_file:
setup_config_partition() {
  local part_label=${1:?}
  local squashfs_file=${2:?}

  local config_mnt; config_mnt="$(mktemp -d)" || return 1
  if mount -L "${part_label}" "${config_mnt}"; then
    local squashfs_mnt; squashfs_mnt="$(mktemp -d)" || return 1
    mount -t squashfs -o loop "${squashfs_file}" "${squashfs_mnt}"

    cp -a "${squashfs_mnt}/etc/sonic/." "${config_mnt}"

    umount "${squashfs_mnt}" && rmdir "${squashfs_mnt}"
    umount "${config_mnt}"
  else
    log_warn "Could not mount -L ${part_label}"
  fi
  rmdir "${config_mnt}"
}


main() {
    detect_environment

    cd "$(dirname "$0")"
    if [ -r ./machine.conf ]; then
        read_conf_file "./machine.conf"
    fi

    # Load generic onie-image.conf
    if [ -r ./onie-image.conf ]; then
    . ./onie-image.conf
    fi

    # Load arch-specific onie-image-[arch].conf if exists
    if [ -r ./onie-image-*.conf ]; then
    . ./onie-image-*.conf
    fi

    log_info "ONIE Installer: platform: $platform"

    check_root
    detect_machine_conf

    log_info "onie_platform: $onie_platform"

    # Get platform specific linux kernel command line arguments
    ONIE_PLATFORM_EXTRA_CMDLINE_LINUX=""

    # Start with build time value, set either using env variable
    # or from onie-image.conf. onie-mk-demo.sh will string replace
    # below value to env value. Platform specific installer.conf
    # will override this value if necessary by reading $onie_platform
    # after this.
    ONIE_IMAGE_PART_SIZE="${ONIE_IMAGE_PART_SIZE:-%%ONIE_IMAGE_PART_SIZE%%}"

    [ -r "platforms/$onie_platform" ] && . "platforms/$onie_platform"
    [ -r "platforms/$onie_platform.override" ] && . "platforms/$onie_platform.override"

    # Verify image platform is inside devices list
    if [ "$install_env" = "onie" ] || [ "$install_env" = "sonie" ]; then
        if ! grep -Fxq "$onie_platform" platforms_asic; then
            log_warn "The image you're trying to install is of a different ASIC type as the running platform's ASIC"
            while true; do
                read -r -p "Do you still wish to install this image? [y/n]: " input
                case $input in
                    [Yy])
                        log_info "Force installing..."
                        break
                        ;;
                    [Nn])
                        log_info "Exited installation!"
                        exit 1
                        ;;
                    *)
                        log_error "Error: Invalid input"
                        ;;
                esac
            done
        fi
    fi

    # If running in ONIE
    if [ "$install_env" = "onie" ]; then
        # The onie bin tool prefix
        onie_bin=
        # The persistent ONIE directory location
        onie_root_dir=${onie_root_dir:-/mnt/onie-boot/onie}
        # The onie file system root
        onie_initrd_tmp=${onie_initrd_tmp:-/}
    fi

    arch="${arch:-%%ARCH%%}"

    # The build system prepares this script by replacing %%DEMO-TYPE%%
    # with "OS" or "DIAG".
    demo_type="${demo_type:-%%DEMO_TYPE%%}"

    # take final partition size after platform installer.conf override
    demo_part_size=$ONIE_IMAGE_PART_SIZE

    # If TARGET_SLOT is nonzero, set slot_overridden=true; then, if
    # slot_overridden is empty, then TARGET_SLOT was empty so set it to false.
    # It has to be either 'true' or 'false' by the end.
    local slot_overridden
    slot_overridden="${TARGET_SLOT:+true}"
    slot_overridden="${slot_overridden:-false}"

    TARGET_SLOT="${TARGET_SLOT:-$(find_target_slot)}"
    case "${TARGET_SLOT}" in
      A|B) ;; # noop, valid.
      *)
        log_error "Invalid target slot: ${TARGET_SLOT}"
        exit 1
        ;;
    esac

    local current_slot; current_slot="$(find_current_slot)" || return 1
    if [ "${current_slot}" = "${TARGET_SLOT}" ]; then
      log_error "Refusing to install into active running slot ${current_slot}"
      return 1
    fi

    image_dir="image-$TARGET_SLOT"
    # Use SONIC_A / SONIC_B as label for A/B logic compatibility
    demo_volume_revision_label="${demo_volume_revision_label:-SONiC-OS}"

    # Set image_version here if it's not already set.
    : "${image_version:=%%IMAGE_VERSION%%}"

    # timestamp is unused currently but kept for reference
    timestamp="$(date -u +%Y%m%d)"

    bootloader_state_machine="./bootloader_state_machine.grub"
    . ./default_platform.conf

    if [ -r ./platform.conf ]; then
        . ./platform.conf
    fi

    # For monopartition installs, this is used to make SONiC create a loop
    # device for logs. For multipartition installs, this is not needed because
    # /var/log/ is already to be mounted on a partition. The size defaults to
    # 4096 if not set in the environment.
    VAR_LOG_SIZE="${VAR_LOG_SIZE:-4096}"
    case "${install_env}" in
      sonic|sonie)
        # in multipartition installs, we specifically disable it. But in 'build'
        # environments or onie, multipartition is not supported and will fail.
        is_multipartition_scheme && VAR_LOG_SIZE=0
        ;;
    esac

    # Fail before touching any partition if Secure Boot is enabled and the
    # bundled kernel would not boot under the enrolled keys.
    if [ "${install_env}" != "build" ] && secure_boot_enabled; then
        verify_zip_efi_secure_boot "${INSTALLER_PAYLOAD}" "boot/vmlinuz-*" || exit 1
    fi

    if [ "$install_env" = "onie" ] || [ "$install_env" = "sonie" ]; then
        # Create/format the flash
        create_partition
        mount_partition
    elif [ "$install_env" = "sonic" ] && is_multipartition_scheme; then
        # populate demo_part and demo_volume_label
        create_demo_gpt_partition "$blk_dev"

        # clear the target partition
        demo_dev="$(dp_make_partition_dev "${blk_dev}" "${demo_part}")"
        umount "${demo_dev}" || true
        resetfs "${demo_dev}" "${demo_volume_label}" ext4

        # prepare target mounpoint
        demo_mnt="/mnt/other_host"
        mkdir -p "${demo_mnt}"
        mount -t ext4 -o defaults,rw "$demo_dev" "$demo_mnt"

        # tell the systemd-installer where the host is
        TARGET_HOST="/mnt/other_host"
    elif [ "$install_env" = "sonic" ]; then
        demo_mnt="/host"
        demo_dev="$(awk -v mp="${demo_mnt}" '$2 == mp { print $1; exit; }' /proc/mounts)"
        [ -b "${demo_dev}" ] || return 1
        # Get current SONiC image (grub/aboot/uboot)
        running_sonic_revision="$(cat /proc/cmdline | sed -n 's/^.*loop=\/*image-\(\S\+\)\/.*$/\1/p')"
        # Verify SONiC image exists
        if [ ! -d "$demo_mnt/image-$running_sonic_revision" ]; then
            log_error "SONiC installation is corrupted: path $demo_mnt/image-$running_sonic_revision doesn't exist"
            exit 1
        fi
        # Prevent installing existing SONiC if it is running
        if [ "$image_dir" = "image-$running_sonic_revision" ]; then
            log_info "Not installing SONiC version $running_sonic_revision, as current running SONiC has the same version"
            exit 0
        fi
        # Remove extra SONiC images if any
        for f in "$demo_mnt"/image-* ; do
            # If it's not a directory (or a symlink to a directory), skip it.
            [ -d "$f" ] || continue

            # If it's the current running revision (or a symlink to it), skip.
            [ "$f" -ef "${demo_mnt}/image-${running_sonic_revision}" ] && continue

            # If it's the dir we're planning to create and not a symlink, skip it.
            [ "$f" -ef "${demo_mnt}/${image_dir}" ] && [ ! -L "$f" ] && continue

            # Otherwise, remove it.
            log_info "Removing old SONiC installation $f"
            rm -rf "$f"
        done
    else
        demo_mnt="$cur_wd/build_raw_image_mnt"
        demo_dev="$cur_wd/%%OUTPUT_RAW_IMAGE%%"
        mkfs.ext4 -L "$demo_volume_label" "$demo_dev"

        log_info "Mounting $demo_dev on $demo_mnt..."
        mkdir "$demo_mnt"
        mount -t auto -o loop "$demo_dev" "$demo_mnt"
    fi

    log_info "Installing SONiC to $demo_mnt/$image_dir"

    # Create target directory or clean it up if exists
    if [ -d "$demo_mnt/$image_dir" ]; then
        log_info "Directory $demo_mnt/$image_dir/ already exists. Cleaning up..."
        rm -rf "$demo_mnt/$image_dir/"*
    else
        mkdir "$demo_mnt/$image_dir" || {
            log_error "Unable to create SONiC directory"
            exit 1
        }
    fi

    # Create symlink for compatibility with sonic-installer which expects image-<version>
    if [ -n "$image_version" ]; then
        log_info "Creating symlink image-$image_version -> $image_dir for compatibility"
        rm -f "$demo_mnt/image-$image_version"
        ln -sf "$image_dir" "$demo_mnt/image-$image_version"
    fi

    # Enroll the UEFI Secure Boot db certificate BEFORE installing the SONiC image, so the signed
    # image is trusted by firmware on first boot. Extract only boot/DB.auth from the payload up
    # front; the full image extraction below repopulates boot/ with the rest.
    if [ "$install_env" != "build" ] && [ -d /sys/firmware/efi ]; then
        unzip -o "$INSTALLER_PAYLOAD" "boot/DB.auth" -d "$demo_mnt/$image_dir" > /dev/null 2>&1 || true
        enroll_secure_boot_db "$demo_mnt" || exit 1
    fi

    # Decompress the file for the file system directly to the partition
    # A dockerfs of 4GiB or more does not fit in the zip payload and is shipped next to it
    if [ "$docker_inram" != "on" ]; then
        if [ "$install_env" = "onie" ]; then
            TAR_EXTRA_OPTION="--numeric-owner"
        else
            TAR_EXTRA_OPTION="--numeric-owner --warning=no-timestamp"
        fi
    fi

    GRUB_EXCLUDE=""
    if [ "$install_env" = "sonie" ] && unzip -l "$INSTALLER_PAYLOAD" "boot/grub*" >/dev/null 2>&1; then
        GRUB_EXCLUDE="boot/grub*"
    fi

    if [ "$FILESYSTEM_DOCKERFS" = sonic-images.tar.gz ]; then
        unzip -o "$INSTALLER_PAYLOAD" -x "$FILESYSTEM_DOCKERFS" "platform.tar.gz" $GRUB_EXCLUDE -d "$demo_mnt/$image_dir"
        bundle_dir="$demo_mnt/$image_dir"
        if [ "$docker_inram" != "on" ]; then
            # Also visible in the new image's upgrade chroot before package migration.
            bundle_dir="$bundle_dir/$DOCKERFS_DIR"
            mkdir -p "$bundle_dir"
        fi
        bundle="$bundle_dir/$FILESYSTEM_DOCKERFS"
        if [ -f "$FILESYSTEM_DOCKERFS" ]; then
            cp "$FILESYSTEM_DOCKERFS" "$bundle.partial"
        else
            unzip -op "$INSTALLER_PAYLOAD" "$FILESYSTEM_DOCKERFS" > "$bundle.partial"
        fi
        test -s "$bundle.partial"
        mv "$bundle.partial" "$bundle"
        # ONIE BusyBox also supports sync without operands. Persist the payload
        # and its directory before making this image bootable.
        sync
    elif [ "$docker_inram" = "on" ]; then
        # when disk is small, keep dockerfs.tar.gz in disk, expand it into ramfs during initrd
        unzip -o "$INSTALLER_PAYLOAD" -x "platform.tar.gz" $GRUB_EXCLUDE -d "$demo_mnt/$image_dir"
        [ -f "$FILESYSTEM_DOCKERFS" ] && cp "$FILESYSTEM_DOCKERFS" "$demo_mnt/$image_dir/"
    else
        unzip -o "$INSTALLER_PAYLOAD" -x "$FILESYSTEM_DOCKERFS" "platform.tar.gz" $GRUB_EXCLUDE -d "$demo_mnt/$image_dir"

        if [ -f "$FILESYSTEM_DOCKERFS" ]; then
            mkdir -p "$demo_mnt/$image_dir/$DOCKERFS_DIR"
            tar xz $TAR_EXTRA_OPTION -f "$FILESYSTEM_DOCKERFS" -C "$demo_mnt/$image_dir/$DOCKERFS_DIR"
        elif unzip -l "$INSTALLER_PAYLOAD" "$FILESYSTEM_DOCKERFS" >/dev/null 2>&1; then
            mkdir -p "$demo_mnt/$image_dir/$DOCKERFS_DIR"
            if command -v zstd >/dev/null 2>&1; then
                unzip -op "$INSTALLER_PAYLOAD" "$FILESYSTEM_DOCKERFS" | zstd -dc | tar x $TAR_EXTRA_OPTION -f - -C "$demo_mnt/$image_dir/$DOCKERFS_DIR"
            else
                unzip -op "$INSTALLER_PAYLOAD" "$FILESYSTEM_DOCKERFS" | gzip -dc | tar x $TAR_EXTRA_OPTION -f - -C "$demo_mnt/$image_dir/$DOCKERFS_DIR"
            fi
        fi
    fi

    if unzip -l "$INSTALLER_PAYLOAD" "platform.tar.gz" >/dev/null 2>&1; then
        mkdir -p "$demo_mnt/$image_dir/platform"
        if command -v zstd >/dev/null 2>&1; then
            unzip -op "$INSTALLER_PAYLOAD" "platform.tar.gz" | zstd -dc | tar x $TAR_EXTRA_OPTION -f - -C "$demo_mnt/$image_dir/platform"
        else
            unzip -op "$INSTALLER_PAYLOAD" "platform.tar.gz" | gzip -dc | tar x $TAR_EXTRA_OPTION -f - -C "$demo_mnt/$image_dir/platform"
        fi
    fi

    # --- machine.conf

    local target_machine_conf=""
    if [ "$install_env" = "onie" ] || [ "$install_env" = "sonie" ]; then
        # Store machine description in target file system
        if [ -f /etc/machine-build.conf ]; then
            # onie_ variable are generate at runtime.
            # they are no longer hardcoded in /etc/machine.conf
            # also remove single quotes around the value
            set | grep ^onie | sed -e "s/='/=/" -e "s/'$//" > "$demo_mnt/machine.conf"
        else
            target_machine_conf="${demo_mnt}/machine.conf"
        fi
    elif [ "$install_env" = "sonic" ] && is_multipartition_scheme; then
        # copy machine.conf from the current sonic to the new one
        target_machine_conf="${demo_mnt}/machine.conf"
    fi

    if [ -n "${target_machine_conf}" ]; then
        if [ -n "${machine_conf}" ] && [ -r "${machine_conf}" ]; then
            cp "${machine_conf}" "${target_machine_conf}"
        else
            log_warn "machine.conf not found to copy"
        fi
    fi

    # --- set up LOGS_ and CONFIG_ partitions ---
    if [ "${install_env}" = sonic -o "${install_env}" = sonie ] && is_multipartition_scheme; then
        # unmount and wipe the config and logs directories.
        local lbl; for lbl in "LOGS_${TARGET_SLOT}" "CONFIG_${TARGET_SLOT}"; do
            # If the partition starts mounted, unmount it. 
            # In SONiC it should be /mnt/other_{logs,config} but in sonie, it
            # shouldn't be mounted.
            local lbl_mp="$(findmnt -n -o TARGET "PARTLABEL=${lbl}")"
            [ -n "${lbl_mp}" ] && umount "/dev/disk/by-partlabel/${lbl}"

            # Format the partition.
            resetfs "/dev/disk/by-partlabel/${lbl}" "${lbl}" ext4

            # If the partition started mounted, mount it back.
            [ -n "${lbl_mp}" ] && mount "/dev/disk/by-partlabel/${lbl}" "${lbl_mp}"
        done

        # Copy the config out of the newly installed squashfs as a starting
        # point for the config partition.
        setup_config_partition "CONFIG_${TARGET_SLOT}" "${demo_mnt}/${image_dir}/fs.squashfs"
    fi

    # ---

    log_info "ONIE_IMAGE_PART_SIZE=$demo_part_size"

    extra_cmdline_linux="${extra_cmdline_linux:-%%EXTRA_CMDLINE_LINUX%%}"
    # Inherit the FIPS option, so not necessary to do another reboot after upgraded
    if grep -q '\bsonic_fips=1\b' /proc/cmdline && echo " $extra_cmdline_linux" | grep -qv '\bsonic_fips=.\b'; then
        extra_cmdline_linux="$extra_cmdline_linux sonic_fips=1"
    fi

    log_info "EXTRA_CMDLINE_LINUX=$extra_cmdline_linux"

    local bootloader="${TARGET_BOOTLOADER:-%%TARGET_BOOTLOADER%%}"

    case "${bootloader}" in
        grub)
            [ "${install_env}" != build ] && ensure_mountpoints_grub
            bootloader_menu_config_grub
            ;;
        systemd-boot)
            if [ "${install_env}" != build ]; then
              # If slot_overridden, then it was called on a system where
              # overriding slots is supported, so we can pass along the -s arg.
              bootloader_config_sdboot \
                -v "${VAR_LOG_SIZE}" \
                $("${slot_overridden}" && echo -s "${TARGET_SLOT}")
            fi
            ;;
        uboot)
            bootloader_menu_config
            ;;
        *)
            log_error "Unsupported bootloader '${bootloader}'; cannot add menu entry for new install"
            exit 1
    esac

    # For an in-place upgrade on a running SONiC with Secure Boot, the old-image cleanup above may
    # have left UEFI db certificates that no longer sign any installed image. Now that the new image
    # is installed and the boot menu is updated, prune db down to the certificates still in use.
    # Best-effort; never aborts the installation.
    if [ "$install_env" = "sonic" ]; then
        demo_prune_stale_db_certs || true
    fi

    # Set NOS mode if available.  For manufacturing diag installers, you
    # probably want to skip this step so that the system remains in ONIE
    # "installer" mode for installing a true NOS later.
    if [ -x /bin/onie-nos-mode ] ; then
        /bin/onie-nos-mode -s
    fi

    # Cleanup temporary mounts manually since we are clearing the trap
    if [ -n "$demo_mnt" ] && is_mounted "$demo_mnt"; then
        if [ "$demo_mnt" != "/host" ]; then
            log_info "Unmounting temporary mount $demo_mnt"
            umount "$demo_mnt" || log_warn "Failed to unmount $demo_mnt"
            rmdir "$demo_mnt" || true
        else
            log_info "Skipping unmount of $demo_mnt (system mount)"
        fi
    fi

    # Clear traps to prevent unmounting on exit, so sonic-installer can access files
    trap - EXIT
}

main "$@"
