#!/bin/sh
#
# Shared utility functions for SONiC/ONIE installers
#

# Include guard.
[ -n "${UTILS_SH_SOURCED:-}" ] && return 0
readonly UTILS_SH_SOURCED=1

# Logs an info message to stdout.
log_info() { printf "INFO: %s\n" "$*"; }

# Logs a warning message to stderr.
log_warn() { printf "WARN: %s\n" "$*" >&2; }

# Logs an error message to stderr.
log_error() { printf "ERROR: %s\n" "$*" >&2; }

# Checks if given directory is a mountpoint; used in cases where we can't be sure mountpoint is installed.
is_mounted() {
  local arg="$1";
  if ! echo "${arg}" | grep -q '^/'; then
    log_error "is_mounted expects an absolute path, but got '${arg}'"
  fi
  awk -v arg="$1" \
    '$1 == arg || $2 == arg { found = 1; exit } END { exit found ? 0 : 1; }' \
    /proc/mounts
}

# Recursively unmounts a device by first resolving one current mountpoint.
umount_recursive() {
    local dev="$1"
    local proc_mounts="${proc_mounts:-/proc/mounts}"
    local raw_mountpoint mountpoint

    # /proc/mounts format is:
    #   $1 = mounted source (device, bind source, tmpfs, ...)
    #   $2 = mountpoint
    # Example:
    #   /dev/nvme0n1p3 /host ext4
    #   /dev/nvme0n1p2 /host/boot vfat
    if ! raw_mountpoint="$(awk -v dev="$dev" '$1 == dev { print $2; exit }' "$proc_mounts")"; then
        log_error "Failed to read mount info for $dev from $proc_mounts"
        return 1
    fi

    if [ -z "$raw_mountpoint" ]; then
        log_info "No mountpoint found for $dev"
        return 0
    fi

    # /proc/mounts escapes spaces and tabs in mountpoints, so decode the path
    # before passing it to umount.
    mountpoint="$(printf '%b' "$raw_mountpoint")"

    # Use a mountpoint path here because recursive unmount (-R) does not work
    # with a device name. umount -A removes all targets for this filesystem,
    # and -R tears down nested mounts such as /host/boot first.
    # umount -A works only when /etc/mtab is a symlink to /proc/mounts;
    # systemd has mandated that setup since v227, more than 10 years ago.
    umount -A -R "$mountpoint" || {
        log_error "Failed to recursively unmount $mountpoint for $dev"
        return 1
    }

    log_info "Unmounted $dev via $mountpoint"
    return 0
}


# Appends a command to a trap, preserving existing traps.
_trap_push() {
    local next="${1}"
    eval "trap_push() {
        local oldcmd='$(echo "${next}" | sed -e s/\'/\'\\\\\'\'/g)'
        local newcmd=\"\${1}; \${oldcmd}\"
        trap -- \"\${newcmd}\" EXIT INT TERM HUP
        _trap_push \"\${newcmd}\"
    }"
}

# Safe wrapper for partprobe with fallback to partx/blockdev.
partprobe_safe() {
    local dev="$1"
    if command -v partprobe >/dev/null 2>&1; then
        partprobe "$@"
    elif command -v partx >/dev/null 2>&1; then
        # Fallback to partx -u if partprobe is missing
        if [ -n "$dev" ]; then
             partx -u "$dev" || partx -a "$dev" || true
        else
             echo "partx requires a device argument."
        fi
    elif command -v blockdev >/dev/null 2>&1; then
        # Fallback to blockdev --rereadpt if partprobe is missing
        if [ -n "$dev" ]; then
             blockdev --rereadpt "$dev"
        else
             echo "partprobe not found, and blockdev requires a device argument."
        fi
    else
        echo "partprobe/partx/blockdev not found, assuming partition table updated by sgdisk"
    fi
}

# Wipes the filesystem and then formats it again. Currently supports only ext4
# and vfat.
resetfs() {
    local dev="${1:?}"
    local label="${2:?}"
    local fstype="${3:?}"

    if ! wipefs -a "${dev}"; then
        echo >&2 "Failed to wipe FS from ${dev}"
        return 1
    fi

    case "${fstype}" in
        ext4)
            mkfs.ext4 -L "${label}" "${dev}"
            ;;
        vfat)
            mkfs.vfat -n "${label}" "${dev}"
            ;;
        *)
            echo >&2 "${fstype} not supported in resetfs"
            return 1
            ;;
    esac
}

# Returns 0 if UEFI Secure Boot is currently enabled on this machine.
secure_boot_enabled() {
    local sb_var="${efivars_path:-/sys/firmware/efi/efivars}/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    [ -r "${sb_var}" ] || return 1
    # efivarfs files start with a 4-byte attribute header; byte 4 is 1 when enabled.
    # We use dd to read the 5th byte instead of efi-readvar so we can point it
    # at test data. Then we use od to convert to a number.
    local state
    state="$(dd if="${sb_var}" bs=1 skip=4 count=1 status=none | od -An -tu1 2>/dev/null | tr -d ' \t\r\n')" || return 1
    [ "${state}" = "1" ]
}

# Returns 0 if target_bin matches any X.509 cert or SHA-256 hash in efivar.
_efi_matches_siglist() {
    local target_bin="${1:?}"
    local efivar="${2:?}"
    local dir="${3:?}"
    local hash_file="${4:?}"

    local esl="${dir}/list.esl"

    # Read the efivar and strip the leading 4-byte EFI variable attribute
    # header. Using cat | tail rather than efi-readvar so we can point at test
    # data, and piping through cat because efivarfs files report S_ISREG but
    # reject lseek() with ESPIPE (causing GNU coreutils 9.1 tail -c +5 to fail
    # when given the file path directly).
    # shellcheck disable=SC2002
    cat "${efivar}" 2>/dev/null | tail -c +5 > "${esl}" 2>/dev/null
    [ -s "${esl}" ] || return 1
    sig-list-to-certs "${esl}" "${dir}/e" >/dev/null 2>&1 || return 1

    # Check X.509 certificates in one sbverify call so large UKIs are hashed once.

    # We are using $@ as an array here. First clear it, and then for each pem we
    # create, append --cert ....pem to it.
    set --
    local f
    for f in "${dir}"/e-*.der; do
        [ -f "${f}" ] || continue
        openssl x509 -inform DER -in "${f}" -out "${f%.der}.pem" >/dev/null 2>&1 || continue
        set -- "$@" --cert "${f%.der}.pem"
    done
    [ "$#" -gt 0 ] && sbverify "$@" "${target_bin}" >/dev/null 2>&1 && return 0

    # Check SHA-256 Authenticode hashes, caching target_bin's hash in hash_file.
    for f in "${dir}"/e-*.hash; do
        [ -f "${f}" ] || continue
        if [ ! -s "${hash_file}" ]; then
            hash-to-efi-sig-list "${target_bin}" "${dir}/target.esl" >/dev/null 2>&1 || return 1
            [ -s "${dir}/target.esl" ] || return 1
            sig-list-to-certs "${dir}/target.esl" "${dir}/target" >/dev/null 2>&1 || return 1
            mv "${dir}/target-0.hash" "${hash_file}" 2>/dev/null || return 1
        fi
        cmp -s "${hash_file}" "${f}" && return 0
    done
    return 1
}

_check_efi_tools_exist() {
    local tool
    for tool in sig-list-to-certs hash-to-efi-sig-list openssl sbverify; do
        if ! command -v "${tool}" >/dev/null 2>&1; then
            log_error "Secure Boot verification requires '${tool}', which is not installed"
            return 1
        fi
    done
}

# Verifies that a PE/COFF EFI binary or kernel is authorized by UEFI db and not
# revoked in dbx.
verify_efi_secure_boot() {
    local target_bin="${1:?}"

    local efivars="${efivars_path:-/sys/firmware/efi/efivars}"
    local db_var="${efivars}/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    local dbx_var="${efivars}/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"

    _check_efi_tools_exist || return 1

    if [ ! -f "${target_bin}" ] || [ ! -r "${db_var}" ]; then
        log_error "Secure Boot verification failed: missing ${target_bin} or ${db_var}"
        return 1
    fi

    local tmpdir rc=1
    tmpdir="$(mktemp -d)" || return 1
    mkdir -p "${tmpdir}/db" "${tmpdir}/dbx"
    local hash_file="${tmpdir}/target.hash"

    if [ -r "${dbx_var}" ] && _efi_matches_siglist "${target_bin}" "${dbx_var}" "${tmpdir}/dbx" "${hash_file}"; then
        log_error "Secure Boot verification failed: ${target_bin} is revoked in dbx"
    elif _efi_matches_siglist "${target_bin}" "${db_var}" "${tmpdir}/db" "${hash_file}"; then
        rc=0
    else
        log_error "Secure Boot verification failed: ${target_bin} is not trusted by enrolled db"
    fi

    rm -rf "${tmpdir}"
    return "${rc}"
}

# Extracts files matching member_glob from zip_file and verifies each one
# against enrolled UEFI Secure Boot keys.
verify_zip_efi_secure_boot() {
    local zip_file="${1:?}" member_glob="${2:?}"
    if [ ! -f "${zip_file}" ]; then
        log_error "Secure Boot verification failed: payload zip not found: ${zip_file}"
        return 1
    fi

    local tmpdir
    tmpdir="$(mktemp -d)" || return 1

    local file_list 
    file_list="$(mktemp)" || return 1

    local rc=0 found=0 bin
    if unzip -oq "${zip_file}" "${member_glob}" -d "${tmpdir}"; then
        find "${tmpdir}" -type f >"${file_list}"
        while IFS= read -r bin; do
            [ -n "${bin}" ] || continue
            found=1
            log_info "Verifying Secure Boot signature of ${bin#"${tmpdir}/"}..."
            if ! verify_efi_secure_boot "${bin}"; then
                rc=1
                break
            fi
        done <"${file_list}"

        if [ "${found}" -eq 0 ]; then
            log_error "Secure Boot verification failed: no '${member_glob}' found in ${zip_file}"
            rc=1
        fi
    else
        log_error "Secure Boot verification failed: could not extract '${member_glob}' from ${zip_file}"
        rc=1
    fi

    [ -n "${file_list}" ] && rm -f "${file_list}"
    rm -rf "${tmpdir}"
    return "${rc}"
}
