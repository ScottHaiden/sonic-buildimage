#!/bin/bash
#
# sonie-discovery.sh - Emulate SONIE discovery behavior
#
# Implements logic similar to onie-upstream:
# - discover.sh
# - exec_installer
# - functions

readonly LOGFILE="/var/log/sonie-discovery.log"
readonly INSTALLER_PATH="/tmp/sonie-installer"

TIMER_ACTIVE=true

#######################################
# Disable the 'timer'.
# Globals:
#   TIMER_ACTIVE
#######################################
disarm_timer() {
  TIMER_ACTIVE=false
}

#######################################
# Check whether we're timed out. Returns 0 if either the timer has been
# disabled, or the script has been running for less than |timeout| seconds.
# Arguments:
#   timeout: the timeout after which we're expired.
# Globals:
#   TIMER_ACTIVE: Whether the timer is active or has been disabled.
#   SECONDS: Magic bash variable that measures how long in seconds the script
#     has been running.
#######################################
check_timer() {
  local timeout="$1"
  if [[ "${TIMER_ACTIVE}" != true ]]; then
    return 0
  fi

  if [[ "${SECONDS}" -ge "${timeout}" ]]; then
    return 1
  else
    return 0
  fi
}

#######################################
# Log a message with a timestamp.
# Globals:
#   LOGFILE
# Arguments:
#   $1: Message to log
# Returns:
#   None
#######################################
log() {
  echo "$(date) - $1" | tee -a "$LOGFILE"
}

#######################################
# Import SONIE variables from /proc/cmdline.
# Globals:
#   SONIE_PLATFORM
#   SONIE_MACHINE
#   SONIE_ARCH
#   SONIE_VENDOR_ID
#   SONIE_INSTALL_URL
#   SONIE_BOOT_REASON
# Arguments:
#   None
# Returns:
#   None
#######################################
import_cmdline() {
  local x
  for x in $(cat /proc/cmdline); do
    case "$x" in
      sonie_platform=*)
        SONIE_PLATFORM="${x#*=}"
        ;;
      sonie_machine=*)
        SONIE_MACHINE="${x#*=}"
        ;;
      sonie_arch=*)
        SONIE_ARCH="${x#*=}"
        ;;
      sonie_vendor_id=*)
        SONIE_VENDOR_ID="${x#*=}"
        ;;
      sonie_install_url=*)
        SONIE_INSTALL_URL="${x#*=}"
        ;;
      boot_reason=*)
        SONIE_BOOT_REASON="${x#*=}"
        ;;
      sonie_dhcp_user_class=*)
        sonie_dhcp_user_class="${x#*=}"
        ;;
    esac
  done

  # Fallback to defaults or machine.conf if necessary
  if [[ -f /host/machine.conf ]]; then
    # shellcheck source=/dev/null
    . /host/machine.conf
    [[ -z "$SONIE_PLATFORM" ]] && SONIE_PLATFORM="$sonie_platform"
    [[ -z "$SONIE_MACHINE" ]] && SONIE_MACHINE="$sonie_machine"
    [[ -z "$SONIE_ARCH" ]] && SONIE_ARCH="$sonie_arch"
  fi
}

#######################################
# Generate default installer filenames.
# Globals:
#   SONIE_BOOT_REASON
#   SONIE_PLATFORM
#   SONIE_ARCH
#   SONIE_MACHINE
# Arguments:
#   None
# Returns:
#   List of filenames to stdout
#######################################
get_default_filenames() {
  local prefix="sonie-installer"
  if [[ "$SONIE_BOOT_REASON" == "update" ]]; then
    prefix="sonie-updater"
  fi

  # Default list based on SONIE logic
  # We keep "sonie-" prefix for compatibility with existing installer naming conventions
  echo "${prefix}-${SONIE_PLATFORM}"
  echo "${prefix}-${SONIE_ARCH}-${SONIE_MACHINE}"
  echo "${prefix}-${SONIE_MACHINE}"
  echo "${prefix}-${SONIE_ARCH}"
  echo "${prefix}"

  # Add .bin suffixes
  echo "${prefix}-${SONIE_PLATFORM}.bin"
  echo "${prefix}-${SONIE_ARCH}-${SONIE_MACHINE}.bin"
  echo "${prefix}-${SONIE_MACHINE}.bin"
  echo "${prefix}-${SONIE_ARCH}.bin"
  echo "${prefix}.bin"
}

#######################################
# Run an installer from a previously downloaded path.
# Globals:
#   INSTALLER_PATH
# Arguments:
#   None
# Returns:
#   None (Exits on success)
#######################################
run_installer() {
  log "Running installer..."
  chmod +x "$INSTALLER_PATH"
  "$INSTALLER_PATH"
  local ret=$?
  log "Installer finished with code $ret"
  if [[ $ret -eq 0 ]]; then
    log "Installer reported success."
    exit 0
  fi
}

#######################################
# Download and try to run an installer from a URL.
# Globals:
#   INSTALLER_PATH
# Arguments:
#   $1: URL to download
# Returns:
#   0 if successful (should theoretically exit before returning), 1 otherwise
#######################################
url_run() {
  disarm_timer

  local url="$1"
  log "Attempting URL: $url"

  # Clean up previous attempts
  rm -f "$INSTALLER_PATH"

  local ret=1
  if [[ "$url" == http* ]] || [[ "$url" == ftp* ]]; then
    if command -v curl >/dev/null; then
      log "Running curl -v -L -o $INSTALLER_PATH $url"
      curl -v -L -o "$INSTALLER_PATH" "$url"
      ret=$?
    elif command -v wget >/dev/null; then
      log "Running wget -T 20 -O $INSTALLER_PATH $url"
      wget -T 20 -O "$INSTALLER_PATH" "$url"
      ret=$?
    fi
  elif [[ "$url" == tftp* ]]; then
    # Try curl for tftp if available
    if command -v curl >/dev/null; then
      curl -s -o "$INSTALLER_PATH" "$url"
      ret=$?
    else
      # Parse tftp url: tftp://server/path
      local no_proto="${url#tftp://}"
      local server="${no_proto%%/*}"
      local path="${no_proto#*/}"
      # Busybox tftp
      if command -v tftp >/dev/null; then
        tftp -g -r "$path" -l "$INSTALLER_PATH" "$server"
        ret=$?
      fi
    fi
  elif [[ "$url" == file* ]]; then
    local path="${url#file://}"
    cp "$path" "$INSTALLER_PATH"
    ret=$?
  elif [[ -f "$url" ]]; then
    cp "$url" "$INSTALLER_PATH"
    ret=$?
  fi

  if [[ $ret -eq 0 ]] && [[ -f "$INSTALLER_PATH" ]]; then
    log "Download successful: $INSTALLER_PATH"
    run_installer
    return 0
  fi

  return 1
}

#######################################
# Discover installer via static URL from cmdline.
# Globals:
#   SONIE_INSTALL_URL
# Arguments:
#   None
# Returns:
#   0 if found, 1 otherwise
#######################################
discover_static() {
  if [[ -n "$SONIE_INSTALL_URL" ]]; then
    url_run "$SONIE_INSTALL_URL" && return 0
  fi
  return 1
}

#######################################
# Discover installer on local filesystems.
# Globals:
#   None
# Arguments:
#   None
# Returns:
#   0 if found, 1 otherwise
#######################################
discover_local() {
  # Scan local mounts (simple version)
  local m f
  for m in $(mount | grep "^/dev" | awk '{print $3}'); do
    for f in $(get_default_filenames); do
      if [[ -f "$m/$f" ]]; then
        url_run "file://$m/$f" && return 0
      fi
    done
  done
  return 1
}

#######################################
# Convert string to hex.
# Arguments:
#   $1: Input string
# Returns:
#   Hex string to stdout
#######################################
str2hex() {
  echo -n "$1" | hexdump -ve '1/1 "%.2x"'
}

#######################################
# Convert string to length-prefixed hex (Option 77 style).
# Arguments:
#   $1: Input string
# Returns:
#   Length+Hex string to stdout
#######################################
str2lenhex() {
  local str="$1"
  printf "%02X%s" "${#str}" "$(str2hex "$str")"
}

str2lenhex16() {
  local str="$1"
  printf "%04X%s" "${#str}" "$(str2hex "$str")"
}


#######################################
# Create a VIVSO sub-option (Code + Length + Data).
# Arguments:
#   $1: Option Code
#   $2: Data String
# Returns:
#   Hex string to stdout
#######################################
make_str_opt() {
  local code="$1"
  local str="$2"
  printf "%02X%02X%s" "$code" "${#str}" "$(str2hex "$str")"
}

#######################################
# Takes a hex string encoding a DHCP string array and turns it into a list of
# strings.
#
# The input is a hex string encoding the list of strings. Each entry contains:
# - Two byte big endian encoded string length (L)
# - (L) bytes long string value.
#
# Example:
#   _hex_encoded_string_list_to_string_list "0003646F67000363617400046669736800056170706C65"
#   should output "dog cat fish apple"
#
# Arguments:
#   $1: hex string
# Returns:
#   Prints space-separated list of decoded strings to stdout.
#######################################
_hex_encoded_string_list_to_string_list() {
  local hex="$1"
  local total="${#hex}"
  local elems=()
  local pos=0

  while (( pos < total )); do
    if (( pos + 4 > total )); then
      log "ERROR: ${FUNCNAME} unable to read a lenght from the buffer. pos=${pos} total=${total} buffer=${hex}"
      return 1
    fi

    # Length is 2 bytes = 4 hex chars; decode 4 chars as a hex number, and
    # advance pos
    local cur_len="$(( 16#${hex:$pos:4} ))"
    (( pos = pos + 4 ))

    local cur_hexchars="$(( cur_len * 2 ))"

    if (( (pos + cur_hexchars ) > total )); then
      log "ERROR: ${FUNCNAME} read past the end of the input. pos=${pos} cur_len=${cur_len} total=${total} buffer=${hex}"
      return 1
    fi

    # Extract the URI hex and convert to ASCII
    local cur_hex="${hex:$pos:$cur_hexchars}"
    local cur=""
    if [[ -n "${cur_hex}" ]]; then
      cur="$(echo -n "${cur_hex}" | sed 's/\(..\)/\\x\1/g')"
      cur="$(printf '%b' "$cur")"
    fi

    # add the entry to our array...
    elems+=("${cur}")

    pos=$((pos + cur_hexchars))
  done

  echo "${elems[*]}"
}

#######################################
# Read through the lease file looking for bootz-servers line; then extract the
# value of it as a hex string.
#
# The lease file can have bootz-servers in one of two formats: as a colon
# separated series of non-zero padded hex bytes, like the following:
#   option bootz-servers 0:13:62:6f:6f:74:7a:3a:2f:2f:31:2e:31:2e:31:2e:31:3a:34:34:33:0:f:62:6f:6f:74:7a:3a:2f:2f:32:2e:32:2e:32:2e:32;
# ... Or as an octal encooded ascii string, like the following:
#   option bootz-servers "\000\023bootz://1.1.1.1:443\000\017bootz://2.2.2.2";
#
# This function finds a line that looks like that and turns it in to a single
# hex string, which is printted to stdout.
#
# Arguments:
#   $1: Path to lease file to parse.
# Returns:
#   The bootz-servers value as a hex string.
#######################################
_extract_bootz_servers_hex_value() {
  local leasefile="$1"
  [[ -f "${leasefile}" ]] || return 1

  local line;
  line="$(awk '/bootz-servers/ { ret = $0 } END { print(ret); }' "${leasefile}")"
  [[ -n "${line}" ]] || return

  if grep -qE 'option +(dhcp6\.)?bootz-servers +[0-9a-zA-Z]' <<<"${line}"; then
    echo >&2 "DEBUG: ${line} appears byte string encoded. attempting to normalize it."
    line="${line##* }"
    line="${line%;}"

    local bytes=()
    IFS=: read -r -a bytes <<<"${line}"

    # Convert the bytes to decimal from unpadded hex, in place.
    local i
    for i in "${!bytes[@]}"; do
      bytes[$i]=$(( 16#${bytes[$i]} ))
    done

    # Now print as a 0 padded byte string
    printf '%02X' "${bytes[@]}"
  elif grep -qE 'option +(dhcp6\.)?bootz-servers +"' <<<"${line}"; then
    echo >&2 "DEBUG: ${line} is quote encoded. attempting to hex dump it."
    line="${line#*\"}"
    line="${line%\"*}"
    printf '%b' "${line}" | hexdump -v -e '/1 "%02x"'
  else
    echo >&2 "DEBUG: Could not recognize encoding of ${line}."
    return 1
  fi
}

extract_bootz_servers_from_lease() {
  local leasefile="$1"

  if [[ ! -f "${leasefile}" ]]; then
    log "ERROR: ${leasefile} is not a file."
    return 1
  fi

  local hex;
  if ! hex="$(_extract_bootz_servers_hex_value "${leasefile}")"; then
    log "ERROR: _extract_bootz_servers_hex_value ${leasefile} failed: $?"
    return 1
  fi

  local decoded;
  if ! decoded="$(_hex_encoded_string_list_to_string_list "${hex}")"; then
    log "ERROR: _hex_encoded_string_list_to_string_list ${hex} failed: $?"
    return 1
  fi

  echo "${decoded}"
}

#######################################
# Save DHCP parameters to /host/bootz_config in config_db.json format.
# Arguments:
#   $1: IP address with prefix length (CIDR)
#   $2: Default gateway
#   $3: Bootz servers (space-separated URIs)
# Returns:
#   None
#######################################
save_bootz_config() {
  local ip_addr="$1"
  local gateway="$2"
  local bootz_servers="$3"
  local ntp_servers="$4"
  local iface="$5"
  local hostname="$6"
  local syslog_servers="$7"
  local output="$8"

  local ntp_json syslog_json bootz_urls_json
  ntp_json=$(echo "$ntp_servers" | tr ' ' '\n' | grep -v '^$' | \
    jq -Rn '[inputs] | map({(.): {}}) | add // {}')
  syslog_json=$(echo "$syslog_servers" | tr ' ' '\n' | grep -v '^$' | \
    jq -Rn '[inputs] | map({(.): {}}) | add // {}')
  bootz_urls_json=$(echo "$bootz_servers" | tr ' ' '\n' | grep -v '^$' | \
    jq -Rn '[inputs]')

  jq -n \
    --arg hostname      "$hostname" \
    --arg iface_cidr    "${iface}|${ip_addr}" \
    --arg gw            "$gateway" \
    --argjson bootz_urls "$bootz_urls_json" \
    --argjson ntp        "$ntp_json" \
    --argjson syslog     "$syslog_json" \
    '{
      "DEVICE_METADATA": {"localhost": {"hostname": $hostname}},
      "NTP_SERVER": $ntp,
      "SYSLOG_SERVER": $syslog,
      "BOOTZ_SERVER_METADATA": {
        "server_info": {"server_urls": $bootz_urls, "status": "initiated"}
      },
      "MGMT_INTERFACE": {($iface_cidr): {"gwaddr": $gw}}
    }' > "$output"

  log "Saved bootz config to $output"
}

#######################################
# Copy the DHCP lease file to /host for persistence across reboots.
# Globals:
#   lease_file
# Arguments:
#   None
# Returns:
#   None
#######################################
save_lease_to_host() {
  if [[ -f /var/lib/dhcp/dhclient.leases ]]; then
    cp /var/lib/dhcp/dhclient.leases /host/dhclient.leases
    log "Saved IPv4 DHCP lease db to /host/dhclient.leases"
  fi
  if [[ -f /var/lib/dhcp/dhclient6.leases ]]; then
    cp /var/lib/dhcp/dhclient6.leases /host/dhclient6.leases
    log "Saved IPv6 DHCP lease db to /host/dhclient6.leases"
  fi
}

#######################################
# Clear DHCP-derived shell state from a previous discovery cycle.
# The sourced lease file only sets options present in the current lease,
# so omitted options must be explicitly unset before the next attempt.
# Arguments:
#   None
# Returns:
#   None
#######################################
reset_dhcp_state() {
  unset \
    DHCP_BOOTFILE \
    DHCP_SERVER \
    DHCP_TFTP \
    DHCP_BOOTZ_SERVERS \
    DHCP_NTP_SERVERS \
    DHCP_SYSLOG_SERVERS \
    DHCP_IP \
    DHCP_GW \
    DHCP_IFACE \
    DHCP_HOSTNAME \
    DHCP_VIVSO
}

#######################################
# Discover installer via DHCP.
# Globals:
#   SONIE_PLATFORM
#   SONIE_MACHINE
#   SONIE_ARCH
#   SONIE_MACHINE_REV
#   sonie_serial_num
# Arguments:
#   None
# Returns:
#   0 if found, 1 otherwise
#######################################
discover_dhcp() {
  log "Starting DHCP discovery..."
  reset_dhcp_state

  # Kill any existing dhclient processes that may have been started by
  # interfaces-config or a previous discovery cycle to avoid conflicts.
  pkill -x dhclient 2>/dev/null || true

  local lease_file="/tmp/sonie-dhcp-lease.sh"
  rm -f "$lease_file"

  local sonie_iana_enterprise=42623
  # Default to SSONIE if not set
  local sonie_dhcp_user_class="${sonie_dhcp_user_class:-SONIE}"

  # Client ID: 00 + serial (Option 61)
  local client_id_hex="00$(str2hex "${sonie_serial_num:-0}")"

  # User Class: Option 77
  local user_class_hex
  user_class_hex="$(str2lenhex "$sonie_dhcp_user_class")"

  # VIVSO: Option 125
  # code 3 - machine, code 4 - CPU arch, code 5 - machine revision
  local vivso_machine
  local vivso_arch
  local vivso_rev
  vivso_machine="$(make_str_opt 3 "${SONIE_MACHINE}")"
  vivso_arch="$(make_str_opt 4 "${SONIE_ARCH}")"
  vivso_rev="$(make_str_opt 5 "${sonie_machine_rev:-0}")"

  local vivso_payload="${vivso_machine}${vivso_arch}${vivso_rev}"
  local vivso_len=$(( ${#vivso_payload} / 2 ))
  local vivso_hex
  vivso_hex="$(printf %08X%02X%s "$onie_iana_enterprise" "$vivso_len" "$vivso_payload")"

  local iface
  local iface

  # Helper to run dhclient
  try_dhclient() {
      if ! command -v dhclient >/dev/null; then return 1; fi
      log "Using dhclient (IPv4)..."

      local lease_db="/var/lib/dhcp/dhclient.leases"
      rm -f "$lease_db"
      mkdir -p /var/lib/dhcp

      local cf="/etc/dhcp/dhclient_sonie.conf"
      mkdir -p /etc/dhcp
      # Request bootfile-name (67), tftp-server-name (66), bootz-servers (143), ntp-servers (42)
      {
        echo "option bootz-servers code 143 = text;"
        echo "request subnet-mask, broadcast-address, time-offset, routers, domain-name, domain-name-servers, host-name, bootfile-name, tftp-server-name, bootz-servers, ntp-servers, log-servers;"
      } > "$cf"
      # Optional: Send User Class to match pxe_client if needed, but let's try default first

      dhclient -4 -1 -v -cf "$cf" -lf "$lease_db" -pf /var/run/dhclient.pid
      local ret=$?
      if [[ $ret -eq 0 ]]; then
         log "dhclient finished successfully."

         if [[ -f "$lease_db" ]]; then
             echo "DEBUG: IPv4 Lease File Content:" > /dev/ttyS0
             cat "$lease_db" > /dev/ttyS0
         fi

         # Check if we got an IP?
         if ip -4 addr | grep -q "global"; then
             log "Interface configured with global IP."

             if [[ -f "$lease_db" ]]; then
                 # Parse lease for filename (bootfile) and next-server

                 local boot_file server_name next_server

                 # Simple grep/awk parsing (taking last occurrence)
                 boot_file=$(grep "filename " "$lease_db" | tail -n 1 | awk -F'"' '{print $2}')
                 server_name=$(grep "option tftp-server-name" "$lease_db" | tail -n 1 | awk -F'"' '{print $2}')
                 next_server=$(grep "next-server" "$lease_db" | tail -n 1 | awk '{print $2}' | tr -d ';')

                 if [[ -n "$boot_file" ]]; then
                     log "Found filename in IPv4 leases: $boot_file"
                     echo "DHCP_BOOTFILE='$boot_file'" >> "$lease_file"
                 fi

                 local server="${server_name:-$next_server}"
                 if [[ -n "$server" ]]; then
                     log "Found server in IPv4 leases: $server"
                     echo "DHCP_SERVER='$server'" >> "$lease_file"
                     echo "DHCP_TFTP='$server'" >> "$lease_file"
                 fi

                 local bootz_parsed;
                 if bootz_parsed="$(extract_bootz_servers_from_lease "${lease_db}")"; then
                   log "Found bootz-servers (IPv4): [${bootz_parsed}]"
                   [[ -n "${bootz_parsed}" ]] && echo "DHCP_BOOTZ_SERVERS='${bootz_parsed}'" >> "${lease_file}"
                 else
                   log "extract_bootz_servers_from_lease failed: $?"
                 fi

                 # e.g.: option ntp-servers 10.90.20.189,10.88.21.180,10.41.194.20;
                 local ntp_raw
                 ntp_raw=$(grep "option ntp-servers" "$lease_db" | tail -n 1 | sed 's/.*ntp-servers //;s/;//' | tr ',' ' ')
                 if [[ -n "$ntp_raw" ]]; then
                     log "Found ntp-servers (IPv4): $ntp_raw"
                     echo "DHCP_NTP_SERVERS='$ntp_raw'" >> "$lease_file"
                 fi

                 # e.g.: option log-servers 10.90.20.1,10.88.21.1;
                 local syslog_raw
                 syslog_raw=$(grep "option log-servers" "$lease_db" | tail -n 1 | sed 's/.*log-servers //;s/;//' | tr ',' ' ')
                 if [[ -n "$syslog_raw" ]]; then
                     log "Found log-servers (IPv4): $syslog_raw"
                     echo "DHCP_SYSLOG_SERVERS='$syslog_raw'" >> "$lease_file"
                 fi

                 local dhcp_ip dhcp_gw dhcp_iface dhcp_hostname
                 dhcp_iface=$(grep "interface " "$lease_db" | tail -n 1 | awk -F'"' '{print $2}')
                 dhcp_ip=$(ip -4 -o addr show dev "$dhcp_iface" | grep "scope global" | awk '{print $4}' | head -n 1)
                 dhcp_gw=$(grep "routers" "$lease_db" | tail -n 1 | awk '{print $3}' | tr -d ';')
                 dhcp_hostname=$(grep "option host-name" "$lease_db" | tail -n 1 | awk -F'"' '{print $2}')
                 echo "DHCP_IP='$dhcp_ip'" >> "$lease_file"
                 echo "DHCP_GW='$dhcp_gw'" >> "$lease_file"
                 echo "DHCP_IFACE='$dhcp_iface'" >> "$lease_file"
                 echo "DHCP_HOSTNAME='$dhcp_hostname'" >> "$lease_file"
             fi
             return 0
         fi
      fi
      return 1
  }

  # Helper to run dhclient for IPv6
  try_dhclient6() {
      echo "DEBUG: Entered try_dhclient6" > /dev/ttyS0
      if ! command -v dhclient >/dev/null; then
         echo "DEBUG: dhclient NOT FOUND in try_dhclient6" > /dev/ttyS0
         return 1
      fi
      log "Using dhclient (IPv6)..."

      local cf="/etc/dhcp/dhclient6_sonie.conf"
      mkdir -p /etc/dhcp
# Prepare User Class Hex (RFC 8415: Len(2 bytes) + Data)
      local uc_hex_str
      uc_hex_str=$(str2lenhex16 "$sonie_dhcp_user_class" | sed 's/../&:/g;s/:$//')

      cat > "$cf" <<EOF
option dhcp6.bootfile-url code 59 = string;
option dhcp6.user-class code 15 = string;
option dhcp6.name-servers code 23 = array of ip6-address;
option dhcp6.domain-search code 24 = domain-list;
option dhcp6.bootz-servers code 136 = string;
option dhcp6.sntp-servers code 31 = array of ip6-address;

request dhcp6.name-servers, dhcp6.domain-search, dhcp6.bootfile-url, dhcp6.ia-na, dhcp6.bootz-servers, dhcp6.sntp-servers;
send dhcp6.user-class $uc_hex_str;
EOF
      # We use a custom lease file location to separate from OS networking
      local lease_db="/var/lib/dhcp/dhclient6.leases"
      rm -f "$lease_db"
      mkdir -p /var/lib/dhcp

      # Find an active interface to run dhclient on
      local iface_found=0
      for iface in $(ip -o link show | grep -v "lo:" | awk -F': ' '{print $2}'); do
          if ip link show "$iface" | grep -q "state UP"; then
              iface_found=1
              break
          fi
      done

      if [[ "$iface_found" -eq 0 ]]; then
          log "No active interface found for dhclient (IPv6)."
          return 1
      fi

      log "Starting dhclient (IPv6) on $iface with config $cf..."
      # Disable DAD to prevent self-loop collision on TAP
      sysctl -w net.ipv6.conf.${iface}.accept_dad=0 >/dev/null 2>&1 || true
      sysctl -w net.ipv6.conf.all.accept_dad=0 >/dev/null 2>&1 || true

      echo "DEBUG: Config content:"
      cat "$cf"
      if ! command -v hexdump >/dev/null; then echo "DEBUG: hexdump NOT FOUND"; else echo "DEBUG: hexdump found"; fi

      dhclient -6 -1 -v -cf "$cf" -lf "$lease_db" -pf /var/run/dhclient6.pid "$iface"
      local ret=$?

      # DEBUG: Dump lease info
      {
          echo "DEBUG: Checking lease db: $lease_db"
          ls -l /var/lib/dhcp/
          if [[ -f "$lease_db" ]]; then cat "$lease_db"; else echo "Lease file not found"; fi
      } > /dev/ttyS0 2>&1

      if [[ $ret -eq 0 ]]; then
         log "dhclient IPv6 finished successfully."
         # Check if we got a global IPv6 address on the interface
         if ip -6 addr show dev "$iface" | grep -q "global"; then
             log "Interface configured with global IPv6 address."

             if [[ -f "$lease_db" ]]; then
                 local boot_url=""
                 boot_url=$(grep -i "bootfile-url" "$lease_db" | tail -n 1 | awk -F'"' '{print $2}')
                 if [[ -n "$boot_url" ]]; then
                     log "Found bootfile-url (IPv6): $boot_url"
                     echo "DHCP_BOOTFILE='$boot_url'" >> "$lease_file"
                     local no_proto="${boot_url#*://}"
                     local server_port="${no_proto%%/*}"
                     local server="${server_port%:*}"
                     echo "DHCP_SERVER='$server'" >> "$lease_file"
                     echo "DHCP_TFTP='$server'" >> "$lease_file"
                 fi

                 local bootz6_parsed;
                 if bootz6_parsed="$(extract_bootz_servers_from_lease "${lease_db}")"; then
                   log "Found bootz-servers (IPv6): [${bootz6_parsed}]"
                   [[ -n "${bootz6_parsed}" ]] && echo "DHCP_BOOTZ_SERVERS='${bootz6_parsed}'" >> "${lease_file}"
                 else
                   log "extract_bootz_servers_from_lease failed: $?"
                 fi

                 # e.g.: option dhcp6.sntp-servers 2001:db8::1,2001:db8::2;
                 local ntp6_raw=""
                 ntp6_raw=$(grep -i "sntp-servers" "$lease_db" | tail -n 1 | sed 's/.*sntp-servers //;s/;//' | tr ',' ' ')
                 if [[ -n "$ntp6_raw" ]]; then
                     log "Found sntp-servers (IPv6): $ntp6_raw"
                     echo "DHCP_NTP_SERVERS='$ntp6_raw'" >> "$lease_file"
                 fi

                 local v6_ip v6_gw v6_hostname
                 v6_ip=$(ip -6 -o addr show dev "$iface" | grep "scope global" | awk '{print $4}' | head -n 1)
                 v6_gw=$(ip -6 route show | grep "^default via" | head -n 1 | awk '{print $3}')
                 v6_hostname=$(grep "option host-name" "$lease_db" | tail -n 1 | awk -F'"' '{print $2}')
                 echo "DHCP_IP='$v6_ip'" >> "$lease_file"
                 echo "DHCP_GW='$v6_gw'" >> "$lease_file"
                 echo "DHCP_IFACE='$iface'" >> "$lease_file"
                 echo "DHCP_HOSTNAME='$v6_hostname'" >> "$lease_file"
             fi
             return 0
         fi
      fi
      return 1
  }


  if try_dhclient6; then
      log "dhclient (IPv6) success."
  elif try_dhclient; then
      log "dhclient (IPv4) success."
  fi

  # Proceed to process lease file content...
  if [[ -f "$lease_file" ]]; then
    # shellcheck source=/dev/null
    . "$lease_file"

    # Run bootz provision if bootz-servers were received (highest priority)
    if [[ -n "$DHCP_BOOTZ_SERVERS" ]]; then
      save_bootz_config "${DHCP_IP:-}" "${DHCP_GW:-}" "$DHCP_BOOTZ_SERVERS" "${DHCP_NTP_SERVERS:-}" "${DHCP_IFACE:-}" "${DHCP_HOSTNAME:-}" "${DHCP_SYSLOG_SERVERS:-}" /tmp/bootz_config.json
      if /usr/bin/bootz provision; then
        log "bootz provision succeeded"
        mv /tmp/bootz_config.json /host/bootz_config.json
        save_lease_to_host
        log "Rebooting after successful bootz provision..."
        reboot || {
          log "Failed to reboot after successful bootz provision"
          return 1
        }
        exit 0
      else
        log "bootz provision failed"
        return 1
      fi

    # Fall back to standard bootfile if no bootz-servers
    elif [[ -n "$DHCP_BOOTFILE" ]]; then
      # If BOOTFILE is a full URL, use it directly
      if [[ "$DHCP_BOOTFILE" == http* ]] || [[ "$DHCP_BOOTFILE" == ftp* ]] || [[ "$DHCP_BOOTFILE" == tftp* ]]; then
           log "Using bootfile URL from DHCP: $DHCP_BOOTFILE"
           url_run "$DHCP_BOOTFILE" && return 0
      else
          local server="${DHCP_TFTP:-$DHCP_SERVER}"
          if [[ -z "$server" ]]; then
            # Fallback to next-server or siaddr
            server="$siaddr"
          fi
          if [[ -n "$server" ]]; then
            # Assume TFTP path relative to server
            url_run "tftp://$server/$DHCP_BOOTFILE" && return 0
          fi
      fi

    # Check ONIE VIVSO (Option 125)
    elif [[ -n "$DHCP_VIVSO" ]]; then
      log "VIVSO option found: $DHCP_VIVSO (parsing not fully implemented)"
    fi
  fi

  return 1
}

#######################################
# Try waterfall discovery on presumed DHCP server.
# Globals:
#   DHCP_TFTP
#   DHCP_SERVER
# Arguments:
#   None
# Returns:
#   0 if found, 1 otherwise
#######################################
discover_waterfall() {
  reset_dhcp_state

  # Try generic waterfall paths on presumed servers
  if [[ -f "/tmp/sonie-dhcp-lease.sh" ]]; then
    # shellcheck source=/dev/null
    . "/tmp/sonie-dhcp-lease.sh"
    local server="${DHCP_TFTP:-$DHCP_SERVER}"
    if [[ -n "$server" ]]; then
      log "Attempting waterfall on DHCP server: $server"
      local f
      for f in $(get_default_filenames); do
        url_run "tftp://$server/$f" && return 0
      done
    fi
  fi
  return 1
}

#######################################
# Main execution loop.
# Globals:
#   None
# Arguments:
#   None
# Returns:
#   None
#######################################
main() {
  local args; args="$(getopt "-n$0" -o t: -- "$@")" || return
  eval "set -- ${args}"

  local timeout_seconds=0
  while true; do
    case "$1" in
      -t)
        timeout_seconds="$2"
        shift 2
        ;;
      --)
        shift
        break
        ;;
      *)
        echo >&2 "Unhandled argument $1"
        exit 2
        ;;
    esac
  done

  # Force output to serial console to ensure visibility
  {
      echo "DEBUG: sonie-discovery.sh STARTED"
      echo "DEBUG: IP Link Show:"
      ip link show

      echo "DEBUG: Bringing up interfaces..."
      for iface in $(ip -o link show | grep -v "lo:" | awk -F': ' '{print $2}'); do
          echo "DEBUG: Bringing up $iface"
          ip link set dev "$iface" up
      done

      echo "DEBUG: IP Link Show (After UP):"
      ip link show

      if command -v dhclient >/dev/null; then echo "DEBUG: dhclient found"; else echo "DEBUG: dhclient NOT found"; fi

  } > /dev/ttyS0 2>&1

  log "Starting SONIE discovery service..."

  import_cmdline

  # Check if we are in recovery mode
  if [[ "$SONIE_BOOT_REASON" == "recovery" ]]; then
    log "SONIE_BOOT_REASON is recovery. Exiting discovery service."
    exit 0
  fi

  # Only run if explicitly in SONIE mode or forced (optional)
  # SONIE usually runs this loop indefinitely until success
  while check_timer "${timeout_seconds}"; do
    log "Starting discovery cycle..." > /dev/ttyS0

    # 1. Static URL
    discover_static && exit 0

    # 2. Local Filesystem
    discover_local && exit 0

    # 3. DHCP / Waterfall
    discover_dhcp && exit 0
    discover_waterfall && exit 0

    log "Discovery cycle complete. No installer found. Sleeping..."
    sleep 20
  done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
