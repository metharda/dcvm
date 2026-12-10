#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

DCVM_REPO_SLUG="${DCVM_REPO_SLUG:-metharda/dcvm}"
DCVM_REPO_BRANCH="${DCVM_REPO_BRANCH:-main}"
INSTALL_BIN="/usr/local/bin"
INSTALL_LIB="/usr/local/lib/dcvm"
BACKUP_DIR="/var/lib/dcvm/backups"
LOG_FILE="/var/log/dcvm-update.log"
KEEP_UPDATE_BACKUPS=3

case " $* " in *" --help "* | *" -h "*) ;; *) require_root ;; esac

create_backup_dir() {
  if [[ ! -d "$BACKUP_DIR" ]]; then
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    chown root:root "$BACKUP_DIR"
  fi
}

validate_backup() {
  local backup_path="$1"
  local resolved_path
  if command -v realpath >/dev/null 2>&1; then
    resolved_path="$(realpath -e -- "$backup_path" 2>/dev/null)" || return 1
  elif command -v readlink >/dev/null 2>&1; then
    resolved_path="$(readlink -f -- "$backup_path" 2>/dev/null)" || return 1
  else
    if [[ -d "$backup_path" ]]; then
      resolved_path="$(cd "$backup_path" 2>/dev/null && pwd -P)" || return 1
    else
      [[ -L "$backup_path" ]] && return 1
      resolved_path="$backup_path"
    fi
  fi

  [[ "$resolved_path" != "$BACKUP_DIR"/* ]] && return 1
  [[ -e "$resolved_path" ]] || return 1
  [[ "$(stat -c '%u' "$resolved_path" 2>/dev/null)" != "0" ]] && return 1

  local mode world_perms
  mode="$(stat -c '%a' "$resolved_path" 2>/dev/null)" || return 1
  world_perms="${mode: -1}"
  [[ "$world_perms" != "0" ]] && return 1
  return 0
}

show_usage() {
  ui_help <<EOF
dcvm self-update - update dcvm from GitHub

Usage: dcvm self-update [option]

Options:
  --check      Compare the installed version with the latest one
  --force      Reinstall the same version, or install an older one
  --revert     Go back to a version saved before an update
  -h, --help   Show this help

Self-update keeps the previous version in $BACKUP_DIR
(the last $KEEP_UPDATE_BACKUPS updates). VMs, backups and settings are not touched.
EOF
}

get_current_version() {
  if [[ -f "$INSTALL_BIN/dcvm" ]]; then
    sed -n 's/.*Version: \([0-9][0-9.]*\).*/\1/p' "$INSTALL_BIN/dcvm" 2>/dev/null | head -1 || echo "unknown"
  else
    echo "not-installed"
  fi
}

get_remote_version() {
  local tmp version
  tmp=$(mktemp)
  if fetch_repo_file dcvm "$tmp"; then
    version=$(sed -n 's/.*Version: \([0-9][0-9.]*\).*/\1/p' "$tmp" | head -1)
  fi
  rm -f "$tmp"
  echo "${version:-error}"
}

stage_files() {
  local files="$1" stage="$2" result="$3" ok=true count=0 file_path dest
  while IFS= read -r file_path; do
    [[ -z "$file_path" ]] && continue
    if [[ "$file_path" == /* ]] || [[ "$file_path" == *".."* ]]; then
      print_warning "Skipping unsafe path from repository: $file_path"
      ok=false
      continue
    fi
    case "$file_path" in
    dcvm) dest="$stage/dcvm" ;;
    lib/*) dest="$stage/lib/${file_path#lib/}" ;;
    *)
      print_warning "Skipping unexpected repository path: $file_path"
      ok=false
      continue
      ;;
    esac
    if ! fetch_repo_file "$file_path" "$dest"; then
      print_warning "Could not download $file_path"
      ok=false
      continue
    fi
    count=$((count + 1))
  done <<<"$files"
  echo "$count $ok" >"$result"
}

new_stage() {
  local stage
  stage=$(mktemp -d "$(dirname "$INSTALL_LIB")/.dcvm-stage.XXXXXX") && mkdir "$stage/lib" && echo "$stage"
}

version_older() {
  [[ "$1" != "$2" && "$1" =~ ^[0-9.]+$ && "$2" =~ ^[0-9.]+$ ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]
}

prune_update_backups() {
  find "$BACKUP_DIR" -maxdepth 1 -type d -name 'dcvm-backup-*' 2>/dev/null | sort -r |
    tail -n +$((KEEP_UPDATE_BACKUPS + 1)) | while IFS= read -r old; do rm -rf "$old"; done
}

do_update() {
  local force="${1:-false}"
  local current_version remote_version
  current_version=$(get_current_version)
  DCVM_REPO_REF=$(repo_commit_sha) || DCVM_REPO_REF=""
  [[ -n "$DCVM_REPO_REF" ]] && remote_version=$(get_remote_version) || remote_version=error

  if [[ "$remote_version" == "error" ]] || [[ -z "$remote_version" ]] || [[ "$remote_version" == "unknown" ]]; then
    print_error "Could not fetch the latest version from GitHub. Check the network connection."
    exit 1
  fi

  if [[ "$force" != "true" ]] && version_older "$remote_version" "$current_version"; then
    print_error "GitHub has $remote_version, older than the installed $current_version; nothing was changed (--force installs it anyway)"
    exit 1
  fi

  if [[ "$current_version" == "$remote_version" ]] && [[ "$force" != "true" ]]; then
    ui_done ok "dcvm is up to date" "$current_version"
    echo ""
    exit 0
  fi

  ui_title "Updating dcvm" "$current_version $SYM_ARROW $remote_version"

  local files
  files=$(list_repo_files) || files=""
  if [[ -z "$files" ]]; then
    ui_step fail "Files" "could not list the repository files"
    print_error "Could not discover repository files; nothing was changed"
    exit 1
  fi

  create_backup_dir
  local backup_dir="$BACKUP_DIR/dcvm-backup-$(date +%Y%m%d%H%M%S)"
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir"
  [[ -f "$INSTALL_BIN/dcvm" ]] && cp "$INSTALL_BIN/dcvm" "$backup_dir/dcvm"
  [[ -d "$INSTALL_LIB" ]] && cp -r "$INSTALL_LIB" "$backup_dir/lib"
  ui_step ok "Backup" "$current_version saved in $backup_dir"

  local result updated_count ok stage
  result=$(mktemp)
  stage=$(new_stage) || {
    print_error "Could not create a staging folder next to $INSTALL_LIB"
    exit 1
  }
  ui_run "Downloading" stage_files "$files" "$stage" "$result" || true
  read -r updated_count ok <"$result"
  rm -f "$result"

  if [[ "$ok" != "true" ]]; then
    rm -rf "$stage"
    ui_step fail "Files" "${updated_count:-0} downloaded, some failed; nothing was changed"
    sed 's/^/  /' "$UI_RUN_LOG"
    exit 1
  fi
  local undone=""
  # 0.9's post-update knows neither this version's nftables tables nor its filters, which would cut its new VMs off from other VMs.
  if version_older "$remote_version" 1.0 && [[ -x "$INSTALL_LIB/installation/pre-revert.sh" ]]; then
    undone=1
    "$INSTALL_LIB/installation/pre-revert.sh" || {
      rm -rf "$stage"
      install_dcvm_services || print_warning "Could not restore the dcvm services: dcvm doctor --fix"
      print_error "Could not undo this version's setup; $current_version stays installed"
      exit 1
    }
  fi
  if ! install_dcvm_tree "$stage" "$INSTALL_BIN" "$INSTALL_LIB"; then
    rm -rf "$stage"
    [[ -z "$undone" ]] || install_dcvm_services || print_warning "Could not restore the dcvm services: dcvm doctor --fix"
    print_error "Could not install the new files; the previous version is in $backup_dir (dcvm self-update --revert)${undone:+, and sudo dcvm doctor --fix sets up its VM filters again}"
    exit 1
  fi
  rm -rf "$stage"
  ui_step ok "Files" "$updated_count installed (${UI_RUN_SECS}s)"
  prune_update_backups
  ui_done ok "dcvm updated to $remote_version" "dcvm self-update --revert goes back to $current_version"
  echo ""
  if [[ -x "$INSTALL_LIB/installation/post-update.sh" ]]; then
    "$INSTALL_LIB/installation/post-update.sh" "$current_version" "$remote_version" || true
  fi
  "$INSTALL_LIB/utils/doctor.sh" --quiet --fast --only host,vms || true
}

check_update() {
  local current_version remote_version
  current_version=$(get_current_version)
  DCVM_REPO_REF=$(repo_commit_sha) || DCVM_REPO_REF=""
  remote_version=$(get_remote_version)

  echo ""
  ui_kv "Installed" "$current_version" "Latest" "${remote_version:-unknown}"

  if [[ "$remote_version" == "error" ]] || [[ -z "$remote_version" ]] || [[ "$remote_version" == "unknown" ]]; then
    ui_done warn "Could not determine the latest version" "check the network connection"
    echo ""
    exit 1
  fi

  if [[ "$current_version" == "$remote_version" ]]; then
    ui_done ok "dcvm is up to date"
    echo ""
  elif version_older "$remote_version" "$current_version"; then
    ui_done ok "dcvm is newer than the latest release" "dcvm self-update --force installs $remote_version"
    echo ""
  else
    ui_done ok "Update available" "$current_version $SYM_ARROW $remote_version"
    ui_next "dcvm self-update" "install it"
  fi
}

do_revert() {
  create_backup_dir
  local backups backup
  local -a backup_array=()
  backups=$(find "$BACKUP_DIR" -maxdepth 1 -type d -name 'dcvm-backup-*' 2>/dev/null | sort -r)
  while IFS= read -r backup; do
    [[ -z "$backup" ]] && continue
    if ! validate_backup "$backup"; then
      print_warning "Skipping untrusted backup: $backup"
      continue
    fi
    backup_array+=("$backup")
  done <<<"$backups"

  if [[ ${#backup_array[@]} -eq 0 ]]; then
    print_error "No saved versions in $BACKUP_DIR (each update saves the version it replaces)"
    exit 1
  fi

  ui_title "Revert dcvm" "installed: $(get_current_version)"
  local i ts
  {
    printf '#\tSAVED\tVERSION\n'
    for i in "${!backup_array[@]}"; do
      ts=$(basename "${backup_array[i]}" | sed 's/dcvm-backup-//')
      printf '%s\t%s\t%s\n' "$((i + 1))" \
        "$(date -d "${ts:0:8} ${ts:8:2}:${ts:10:2}:${ts:12:2}" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "$ts")" \
        "$(sed -n 's/.*Version: \([0-9][0-9.]*\).*/\1/p' "${backup_array[i]}/dcvm" 2>/dev/null | head -1)"
    done
  } | ui_table
  echo ""

  local choice
  read -r -p "  Version to go back to (1-${#backup_array[@]}, q to cancel): " choice
  if [[ "$choice" == "q" || "$choice" == "Q" || -z "$choice" ]]; then
    echo "  Cancelled."
    exit 0
  fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 ]] || [[ "$choice" -gt ${#backup_array[@]} ]]; then
    print_error "Invalid selection"
    exit 1
  fi

  local selected_backup="${backup_array[$((choice - 1))]}" stage
  echo ""
  if [[ ! -f "$selected_backup/dcvm" || ! -d "$selected_backup/lib" ]]; then
    print_error "This saved version is incomplete: $selected_backup"
    exit 1
  fi
  stage=$(new_stage) && cp -a "$selected_backup/dcvm" "$stage/dcvm" && cp -a "$selected_backup/lib/." "$stage/lib/" || {
    rm -rf "$stage"
    print_error "Could not copy $selected_backup; nothing was reverted"
    exit 1
  }
  if [[ -x "$INSTALL_LIB/installation/pre-revert.sh" ]]; then
    "$INSTALL_LIB/installation/pre-revert.sh" || {
      rm -rf "$stage"
      # It may have removed part of this version's units before failing.
      install_dcvm_services || print_warning "Could not restore the dcvm services: dcvm doctor --fix"
      print_error "Could not undo this version's setup; nothing was reverted"
      exit 1
    }
  fi
  install_dcvm_tree "$stage" "$INSTALL_BIN" "$INSTALL_LIB" || {
    rm -rf "$stage"
    # pre-revert removed this version's socket and timer; this shell still has its common.sh.
    install_dcvm_services || print_warning "Could not restore the dcvm services: dcvm doctor --fix"
    print_error "Could not restore $selected_backup"
    exit 1
  }
  rm -rf "$stage"
  ui_step ok "dcvm" "$INSTALL_BIN/dcvm and $INSTALL_LIB"
  # pre-revert removed the socket and timer: the restored version installs its own.
  if [[ -x "$INSTALL_LIB/installation/post-update.sh" ]]; then
    "$INSTALL_LIB/installation/post-update.sh" || print_warning "Could not install the services of the restored version: dcvm doctor --fix"
  fi

  ui_done ok "Reverted to $(get_current_version)" "dcvm self-update installs the latest again"
  echo ""
}

# Two updates at once would swap their trees into each other.
lock_self_update() {
  create_backup_dir
  exec {SELF_UPDATE_LOCK_FD}>>"$BACKUP_DIR/.lock" && flock -n "$SELF_UPDATE_LOCK_FD" && return 0
  print_error "Another dcvm self-update is running; try again when it is done"
  exit 1
}

main() {
  local CHECK_ONLY=false
  local FORCE=false
  local REVERT=false

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --check)
      CHECK_ONLY=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    --revert)
      REVERT=true
      shift
      ;;
    -h | --help)
      show_usage
      exit 0
      ;;
    *)
      print_error "Unknown option: $1"
      show_usage
      exit 1
      ;;
    esac
  done

  [[ "$CHECK_ONLY" == "true" && "$REVERT" != "true" ]] || lock_self_update
  if [[ "$REVERT" == "true" ]]; then
    do_revert
  elif [[ "$CHECK_ONLY" == "true" ]]; then
    check_update
  else
    do_update "$FORCE"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
