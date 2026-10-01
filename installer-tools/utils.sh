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
