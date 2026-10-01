#!/usr/bin/sh
#
# dplib - Disk Partitioning Library. Utils for
# creating, formatting & labeling SONiC partitions.
#
# Notable dependencies: sgdisk, blkid, partx, mkfs.*, partx


#
# utils
#

#######################################
# Print partitions, e.g:
#    1            2048         8390655   4.0 GiB     EF00  ESP
#    3        16779264        25167871   4.0 GiB     EA00  XBOOTLDR
# Arguments:
#   device:
dp_table() {
  # if the device is not partitioned, sgdisk fails but we shall not
  sgdisk -p "${1:?}" | grep "^\s*[0-9]" || true
}

dp_first_num_available() {
  # The first line number (awk NR) < partition number (awk $1) (see dp_table).
  # We assume there are no more than MAX partitions.
  { dp_table "${1:?}"; echo 99999; } | awk 'NR < $1 { print NR; exit }'
}

#######################################
# Get disk partition property (LABEL, PARTLABEL, fs TYPE)
dp_get() {
  local pdev="$(dp_make_partition_dev "${1:?}" "${2:?}")"
  local prop="${3:?}"
  blkid -s "${prop}" -o value "${pdev}"
}

#######################################
# Print disk partition number by name (PARTLABEL)
dp_num_by_name() {
  local dev="${1:?}"
  local label="${2:?}"

  local pdev
  pdev=$(blkid --list-one --match-token PARTLABEL="$label" -o device)

  [ -z "${pdev}" ] && return 1

  dp_find_partnum_from_dev "${pdev}"
}


#######################################
# Sync partition table changes
# (partx || partprobe || true)
# Arguments:
#   device:
#   p: Optional (if skipped, all partitions are synced)
dp_probe() {
  local dev="${1:?}"
  if [ -n "${2:-}" ]; then
    partx -a --nr "$2" "${dev}"
  else
    partx -a "${dev}"
  fi 2> /dev/null || partprobe "${dev}" 2> /dev/null || true
  # if neither partx nor partbrobe exists, we assume
  # the partition table was updated by sgdisk
}

#
# ---
#

dp_log() { echo "[dplib] $*"; }

# Get nth line of stdin
line() { sed "${1:?}q;d"; }

dp_fail() {
  echo "[dplib] ERROR: $*" >&2
  exit 1
}

#
# Partition name (PARTLABEL)
#

dp_name_set() {
  local dev="${1:?}"
  local p="${2:?}"
  local label="${3:?}"
  sgdisk -c "$p:$label" "${dev}"
  dp_probe "${dev}" "${p}"
}

dp_name_ensure() {
  local dev="${1:?}"
  local p="${2:?}"
  local name="${3:?}"
  local current_name="$(dp_get "${dev}" "${p}" PARTLABEL)"
  if [ "$current_name" != "$name" ]; then
      dp_log "Updating $dev p$p name from '$current_name' to '$name'..."
      dp_name_set "$@"
  fi
}

#
# Partition FS
#

dp_fslabel_set() {
  local pdev="$(dp_make_partition_dev "${1:?}" "${2:?}")"
  local type="${3:?}"
  local label="${4:?}"

  case "$type" in
    vfat)
      fatlabel "${pdev}" "${label}"
      ;;
    ext?)
      e2label "${pdev}" "${label}"
      ;;
    *)
  esac
}

#######################################
# Format (and label) the partition.
dp_mkfs() {
  local pdev="$(dp_make_partition_dev "${1:?}" "${2:?}")"
   local type="${3:?}"
   local label="${4:?}"

   dp_log "Formatting $pdev to $type..."
   wipefs -a "${pdev}"  # in case an old fs lingered
   case "$type" in
     vfat)
       mkfs.vfat -F 32 -n "${label}" "${pdev}"
       ;;
     ext4)
       mkfs.ext4 -L "${label}" "${pdev}"
       ;;
     *)
       dp_log "Invalid type '$type'. Supported: vfat, ext4"
       return 1
   esac
}

#######################################
# Ensure the partition is of a given fs type and label.
# Does not format if the fs type is as expected.
# Arguments:
#   device:
#   p:
#   type: FS type (vfat, ext4)
#   label:
#######################################
dp_fs_ensure() {
  local dev="${1:?}"
  local p="${2:?}"
  local type="${3:?}"
  local label="${4:?}"

  local current_type=$(dp_get "${dev}" "${p}" TYPE)
  if [ "$current_type" != "$type" ]; then
    dp_log "Will re-format '${dev}' p$p: '${current_type}' -> '${type}'"
    dp_mkfs "$@"
  else
    local current_label=$(dp_get "${dev}" "${p}" LABEL)
    if [ "${current_label}" != "${label}" ]; then
      dp_log "Relabel ${dev} p$p: '${current_label}' -> '${label}'"
      dp_fslabel_set "$@"
    fi
  fi
}

#
# EFI Partition creation
#

#######################################
# Create a new EFI partition.
# Arguments
#   device:
#   p: Partition number
#   label:
#   span: Usually "0:+$size"
#######################################
dp_efi_create() {
  local dev="${1:?}"
  local p="${2:?}"
  local label="${3:?}"
  local span="${4:?}"

  sgdisk -n "$p:${span}" -c "$p:${label}" -t "$p:EF00" "${dev}" || return 1
  dp_probe "${dev}" "${p}"
  dp_mkfs "${dev}" "${p}" vfat "${label}"
}

#######################################
# Print the [nth=1] EFI partition number.
# Arguments:
#   device:
#   n: Defaults to 1 (1st EFI partition)
#######################################
dp_efi() {
  dp_table "${1:?}" | grep EF00 | line "${2:-1}" | awk '{ print $1 }'
}

#######################################
# Ensure the nth EFI partition exists.
# It renames existing partition if needed but does not resize it.
# PRE: At least n-1 EFI partitions are present
# POST: n+ EFI paritions are present, and the nth one is named $label
# Arguments:
#   device:
#   n:
#   label:
#   size: In blocks or with unit suffix
#######################################
dp_efi_ensure() {
  local dev="${1:?}"
  local n="${2:?}"
  local label="${3:?}"
  local span="$(dp_span "${4:?}")"

  local p; p="$(dp_efi "${dev}" "$n")" || return 1

  if [ -z "$p" ]; then
    p="$(dp_first_num_available "${dev}")"
    dp_log "ESP no. $n ($label) not found. Creating a new ESP at partition $p."
    dp_efi_create "${dev}" "${p}" "${label}" "${span}"
  else
    dp_log "ESP no. $n found at partition $p."
    dp_name_ensure "${dev}" "${p}" "${label}"
    dp_fs_ensure "${dev}" "${p}" vfat "${label}"
  fi
}

#
# GPT (ext4) partitions
#


########################################
# Print a value of half available disk size, in sectors.
dp_size_half() {
  local dev="${1:?}"
  local start; start="$(sgdisk -F "${dev}")" || return
  local end; end="$(sgdisk -E "${dev}")"
  echo "$(( ($end - $start) / 2 ))"
}

dp_span() {
  local size="${1:?}"
  [ "$size" = "MAX" ] && echo "0:0" || echo "0:+$size"
}

########################################
# Create a GPT partition, fs type ext4.
# Arguments:
#   device:
#   p:
#   label:
#   span: Usually, "0:+$size"
########################################
dp_ext4_create() {
  local dev="${1:?}"
  local p="${2:?}"
  local label="${3:?}"
  local span="${4:?}"

  # TODO attributes?
  sgdisk -n "$p:${span}" -c "$p:${label}" "${dev}" || return 1
  dp_probe "${dev}" "${p}"
  dp_mkfs "${dev}" "${p}" ext4 "${label}"
}

#######################################
# Ensure a GPT partition of a given label and ext4 fs.
# If the partition with the label exists, it's re-used,
# and is only formatted if it's of a different fs type.
# Arguments:
#   device:
#   label:
#   size: In blocks or with unit suffix
######################################
dp_ext4_ensure() {
  local dev="${1:?}"
  local label="${2:?}"
  local span="$(dp_span "${3:?}")"

  local p; p="$(dp_num_by_name "${dev}" "${label}")"
  if [ -z "$p" ]; then
    p=$(dp_first_num_available "${dev}")
    dp_log "Creating '$label' on partition $p..."
    dp_ext4_create "${dev}" "${p:?}" "${label}" "${span}"
  else
    dp_log "'$label' found on partition $p."
    dp_fs_ensure "${dev}" "${p}" ext4 "${label}"
  fi
}


dp_ext4_ensure_or_fail() {
  dp_ext4_ensure "$@" || dp_fail "Unable to create partition '$2' on $1."
}

#######################################
# Resolves the parent block device from a partition name.
# Globals:
#   None
# Arguments:
#   part_path: Path or name of the partition (e.g., /dev/sda1)
# Outputs:
#   Writes the parent block device path to stdout.
#######################################
dp_find_device_from_partdev() {
  local partdev="${1##*/}"

  # Fallback to string manipulation if sysfs is missing
  local parent="${partdev}"
  while [ "${parent%[0-9]}" != "${parent}" ]; do
    parent="${parent%[0-9]}"
  done
  case "${parent}" in
    *p) parent="${parent%p}" ;;
  esac
  echo "/dev/${parent}"
}

#######################################
# Given a device path, print the partition number.
#######################################
dp_find_partnum_from_dev() {
  local partdev="${1##*/}"
  local sys_base="${SYSFS_BASE:-/sys/class/block}"

  local sys_path="${sys_base}/${partdev}"

  if [ ! -d "${sys_path}" ]; then
    log_error "Cound not find sysfs path for $1: ${sys_path} is not a directory"
    return 1
  fi

  local partfile="${sys_path}/partition"
  if [ ! -f "${partfile}" ]; then
    log_error "Could not find partition id for $1: ${partfile} is not a file"
    return 1
  fi

  cat "${partfile}"
}

#######################################
# Constructs a partition device path from a block device and partition number.
# Handles suffix logic (e.g., nvme0n1 -> nvme0n1p1, sda -> sda1).
# Globals:
#   None
# Arguments:
#   dev: Block device path (e.g., /dev/sda, /dev/nvme0n1)
#   num: Partition number
# Outputs:
#   Writes the partition device path to stdout.
#######################################
dp_make_partition_dev() {
  local dev="$1"
  local num="$2"
  case "$dev" in
    *[0-9]) echo "${dev}p${num}" ;;
    *) echo "${dev}${num}" ;;
  esac
}
