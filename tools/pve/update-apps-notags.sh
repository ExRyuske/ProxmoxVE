#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Wrapper around tools/pve/update-apps.sh that discovers LXC containers by the
# presence of /usr/bin/update instead of Proxmox tags.

set -uo pipefail

# =============================================================================
# COLORS & OUTPUT HELPERS
# =============================================================================
BL="\033[36m"
GN="\033[1;92m"
YW="\033[33m"
RD="\033[01;31m"
CL="\033[m"

function msg_info() {
  echo -e "${BL}[INFO]${CL} $*"
}

function msg_ok() {
  echo -e "${GN}[OK]${CL} $*"
}

function msg_warn() {
  echo -e "${YW}[WARN]${CL} $*"
}

function msg_error() {
  echo -e "${RD}[ERROR]${CL} $*" >&2
}

function header_info() {
  clear 2>/dev/null || printf '\033[H\033[2J\033[3J'
  cat <<"EOF"
    __   _  ________   __  __          __      __
   / /  | |/ / ____/  / / / /___  ____/ /___ _/ /____
  / /   |   / /      / / / / __ \/ __  / __ `/ __/ _ \
 / /___/   / /___   / /_/ / /_/ / /_/ / /_/ / /_/  __/
/_____/_/|_\____/   \____/ .___/\__,_/\__,_/\__/\___/
                        /_/   (no-tags: /usr/bin/update)
EOF
}

# =============================================================================
# CONFIGURATION VARIABLES
# Compatible with update-apps.sh environment variables
# =============================================================================
var_backup="${var_backup:-}"
var_backup_storage="${var_backup_storage:-}"
var_container="${var_container:-}"
var_unattended="${var_unattended:-}"
var_skip_confirm="${var_skip_confirm:-no}"
var_auto_reboot="${var_auto_reboot:-}"
var_continue_on_error="${var_continue_on_error:-no}"
var_dry_run="${var_dry_run:-no}"

# Wrapper-specific options
var_check_stopped="${var_check_stopped:-yes}"
UPDATE_APPS_URL="${UPDATE_APPS_URL:-https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/tools/pve/update-apps.sh}"

# =============================================================================
# CLI OPTIONS
# =============================================================================
function export_config_json() {
  cat <<EOF
{
  "var_backup": "${var_backup}",
  "var_backup_storage": "${var_backup_storage}",
  "var_container": "${var_container}",
  "var_unattended": "${var_unattended}",
  "var_skip_confirm": "${var_skip_confirm}",
  "var_auto_reboot": "${var_auto_reboot}",
  "var_continue_on_error": "${var_continue_on_error}",
  "var_dry_run": "${var_dry_run}",
  "var_check_stopped": "${var_check_stopped}",
  "UPDATE_APPS_URL": "${UPDATE_APPS_URL}"
}
EOF
}

function print_usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Update LXC containers detected by the presence of /usr/bin/update (no Proxmox tags required),
delegating the actual update workflow to upstream update-apps.sh.

Options:
  --help, -h          Show this help message
  --export-config     Export current configuration as JSON

Environment Variables (forwarded to update-apps.sh):
  var_backup             Enable backup before update (yes/no)
  var_backup_storage     Storage location for backups
  var_container          Container selection (all/all_running/all_stopped/101,102,...)
  var_unattended         Run updates unattended (yes/no)
  var_skip_confirm       Skip initial confirmation (yes/no)
  var_auto_reboot        Auto-reboot containers if required (yes/no)
  var_continue_on_error  Continue to next container on update failure (yes/no)
  var_dry_run            Check for updates without applying them (yes/no)

Wrapper Environment Variables:
  var_check_stopped      Temporarily pct-mount stopped containers to check /usr/bin/update (yes/no, default: yes)
  UPDATE_APPS_URL        URL of upstream update-apps.sh to execute

Examples:
  # Run interactively (select from containers containing /usr/bin/update)
  $(basename "$0")

  # Update all running containers with /usr/bin/update unattended
  var_backup=no var_container=all_running var_unattended=yes var_skip_confirm=yes $(basename "$0")

  # Dry-run across all containers (including stopped) without backups
  var_container=all var_skip_confirm=yes var_dry_run=yes $(basename "$0")
EOF
}

case "${1:-}" in
--help | -h)
  print_usage
  exit 0
  ;;
--export-config)
  export_config_json
  exit 0
  ;;
esac

# =============================================================================
# CLEANUP TRAP
# =============================================================================
CURRENT_MOUNTED_CTID=""
TMP_UPDATE_APPS=""

function cleanup() {
  if [[ -n "${CURRENT_MOUNTED_CTID:-}" ]]; then
    pct unmount "$CURRENT_MOUNTED_CTID" >/dev/null 2>&1 || true
    CURRENT_MOUNTED_CTID=""
  fi
  if [[ -n "${TMP_UPDATE_APPS:-}" && -f "$TMP_UPDATE_APPS" ]]; then
    rm -f "$TMP_UPDATE_APPS"
    TMP_UPDATE_APPS=""
  fi
}

trap cleanup EXIT INT TERM

# =============================================================================
# PRE-FLIGHT CHECKS
# =============================================================================
if ! command -v pct >/dev/null 2>&1; then
  msg_error "Proxmox VE 'pct' command not found. This script must run on a Proxmox VE host."
  exit 1
fi

header_info

if [[ "$var_skip_confirm" != "yes" ]]; then
  whiptail --backtitle "Proxmox VE Helper Scripts" \
    --title "LXC App Update (No Tags)" \
    --yesno "This will scan LXC containers for /usr/bin/update and update selected apps. Proceed?" \
    10 62 || exit 0
fi

# =============================================================================
# CONTAINER DISCOVERY BY /usr/bin/update
# =============================================================================
function has_update_bin() {
  local ctid="$1"
  local status="$2"
  local lock="$3"

  if [[ "$status" == "running" ]]; then
    pct exec "$ctid" -- sh -c '[ -f /usr/bin/update ] && [ -x /usr/bin/update ]' >/dev/null 2>&1
    return $?
  elif [[ "$status" == "stopped" ]]; then
    if [[ "$var_check_stopped" != "yes" ]] || [[ -n "$lock" ]]; then
      return 1
    fi
    local mount_out rootfs found=1
    mount_out=$(pct mount "$ctid" 2>/dev/null) || return 1
    CURRENT_MOUNTED_CTID="$ctid"
    rootfs=$(printf '%s' "$mount_out" | awk -F"'" '{print $2}')
    [[ -z "$rootfs" ]] && rootfs="/var/lib/lxc/${ctid}/rootfs"

    if [[ ( -f "${rootfs}/usr/bin/update" && -x "${rootfs}/usr/bin/update" ) || -L "${rootfs}/usr/bin/update" ]]; then
      found=0
    fi

    pct unmount "$ctid" >/dev/null 2>&1 || true
    CURRENT_MOUNTED_CTID=""
    return "$found"
  fi

  return 1
}

SELECTED_CSV=""

if [[ -n "$var_container" && "$var_container" != "all" && "$var_container" != "all_running" && "$var_container" != "all_stopped" ]]; then
  # Explicit comma-separated list of CTIDs — pass straight through
  SELECTED_CSV=$(printf '%s' "$var_container" | tr -d '[:space:]')
  if [[ -z "$SELECTED_CSV" ]]; then
    msg_error "No container IDs provided in var_container."
    exit 234
  fi
  msg_ok "Selected containers: ${SELECTED_CSV//,/ }"
else
  msg_info "Scanning LXC containers for /usr/bin/update (ignoring tags)..."
  containers=$(pct list 2>/dev/null | tail -n +2)

  if [[ -z "$containers" ]]; then
    if [[ -z "$var_container" ]]; then
      whiptail --title "LXC Container Update" --msgbox "No LXC containers available!" 10 60 || true
    else
      msg_error "No LXC containers available!"
    fi
    exit 234
  fi

  matched_ids=()
  menu_items=()

  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    read -r container_id container_status col3 col4 _ <<<"$line"
    [[ -z "$container_id" ]] && continue

    if [[ -n "${col4:-}" ]]; then
      container_lock="$col3"
      container_name="$col4"
    else
      container_lock=""
      container_name="${col3:-(unnamed)}"
    fi

    if [[ "$var_container" == "all_running" && "$container_status" != "running" ]]; then
      continue
    fi
    if [[ "$var_container" == "all_stopped" && "$container_status" != "stopped" ]]; then
      continue
    fi

    if pct config "$container_id" 2>/dev/null | grep -qE '^template:[[:space:]]*1([[:space:]]|$)'; then
      continue
    fi

    if has_update_bin "$container_id" "$container_status" "$container_lock"; then
      matched_ids+=("$container_id")
      formatted_line=$(printf "%-20s %-10s" "$container_name" "$container_status")
      menu_items+=("$container_id" "$formatted_line" "OFF")
    fi
  done <<<"$containers"

  msg_ok "Found ${#matched_ids[@]} container(s) with /usr/bin/update"

  if [[ ${#matched_ids[@]} -eq 0 ]]; then
    if [[ -z "$var_container" ]]; then
      whiptail --title "LXC Container Update" --msgbox "No LXC containers with /usr/bin/update found!" 10 60 || true
    else
      msg_error "No containers with /usr/bin/update matched selection: $var_container"
    fi
    exit 234
  fi

  if [[ -n "$var_container" ]]; then
    SELECTED_CSV=$(IFS=','; echo "${matched_ids[*]}")
    msg_ok "Selected containers: ${matched_ids[*]}"
  else
    CHOICE=$(whiptail --title "LXC Container Update" \
      --checklist "Select LXC containers to update (detected by /usr/bin/update):" 25 65 13 \
      "${menu_items[@]}" 3>&2 2>&1 1>&3 | tr -d '"' || true)

    if [[ -z "$CHOICE" ]]; then
      whiptail --title "LXC Container Update" --msgbox "No containers selected!" 10 60 || true
      exit 0
    fi

    read -ra _selected_ids <<<"$CHOICE"
    SELECTED_CSV=$(IFS=','; echo "${_selected_ids[*]}")
  fi
fi

# =============================================================================
# DELEGATE TO UPSTREAM update-apps.sh
# =============================================================================
msg_info "Fetching latest update-apps.sh..."
TMP_UPDATE_APPS=$(mktemp)
if ! curl -fsSL "$UPDATE_APPS_URL" -o "$TMP_UPDATE_APPS" || [[ ! -s "$TMP_UPDATE_APPS" ]]; then
  msg_error "Failed to download update-apps.sh from $UPDATE_APPS_URL"
  exit 1
fi
msg_ok "Fetched update-apps.sh"

export var_backup var_backup_storage var_unattended var_auto_reboot var_continue_on_error var_dry_run
var_container="$SELECTED_CSV" \
var_skip_confirm="yes" \
bash "$TMP_UPDATE_APPS"
exit $?
