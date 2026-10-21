#!/bin/bash

# Determine where to write boot_config based on what partitions are available.
# This is necessary because on a monopartition SONiC installation, /host/ is
# shared between all installs, while on a multipart installation, /host/ is
# per-install. On such systems, /mnt/shared is the place to share data between
# both, and the configwriter needs to put the config in the appropriate
# directory based on the type of install.

set -eu

readonly HOST="/host"
readonly SHARED="/mnt/shared"
readonly BOOT_CONFIG_PATH="boot_config"
readonly BOOTSTRAP_DATA_RESPONSE="/host/bootz/bootstrap-data-response.json"
readonly CONFIGWRITER_BIN="/usr/bin/configwriter"

function find_first_mountpoint_or_die() {
  local path; for path in "$@"; do
    mountpoint -q "${path}" || continue
    echo "${path}"
    return 0
  done

  echo >&2 "none of $* are mountpoints"
  exit 1
}

function main() {
  local out_mp
  out_mp="$(find_first_mountpoint_or_die "${SHARED}" "${HOST}")"

  exec "${CONFIGWRITER_BIN}" \
    -input "${BOOTSTRAP_DATA_RESPONSE}" \
    -boot-config-root "${out_mp}/${BOOT_CONFIG_PATH}/"
}

main "$@"
