#!/usr/bin/env bash

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
  RED='\033[31m' GREEN='\033[32m' YELLOW='\033[33m' BLUE='\033[34m'
  CYAN='\033[36m' BOLD='\033[1m' DIM='\033[2m' NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' DIM='' NC=''
fi
case "${TERM:-}:${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
dumb:*) UI_UNICODE=false ;;
*[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) UI_UNICODE=true ;;
*) UI_UNICODE=false ;;
esac
if [ "$UI_UNICODE" = true ]; then
  SYM_OK='✓' SYM_FAIL='✗' SYM_WARN='!' SYM_INFO='›' SYM_DOT='·' SYM_ARROW='→'
  SYM_RUN='●' SYM_STOP='○' SYM_DASH='—' SYM_BAR='━'
  BOX_TL='╭' BOX_TR='╮' BOX_BL='╰' BOX_BR='╯' BOX_H='─' BOX_V='│'
  SPIN_FRAMES='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
else
  SYM_OK='+' SYM_FAIL='x' SYM_WARN='!' SYM_INFO='>' SYM_DOT='-' SYM_ARROW='->'
  SYM_RUN='*' SYM_STOP='o' SYM_DASH='-' SYM_BAR='#'
  BOX_TL='+' BOX_TR='+' BOX_BL='+' BOX_BR='+' BOX_H='-' BOX_V='|'
  SPIN_FRAMES='|/-\'
fi

UI_QUIET=false
ui_quiet() { [ "${DCVM_VERBOSE:-0}" = 1 ] || UI_QUIET=true; }

print_info() { [ "$UI_QUIET" = true ] || echo -e "${BLUE}${SYM_INFO}${NC} $1"; }
print_success() { [ "$UI_QUIET" = true ] || echo -e "${GREEN}${SYM_OK}${NC} $1"; }
print_warning() { echo -e "${YELLOW}${SYM_WARN}${NC} $1" >&2; }
print_error() {
  # Messages echo arguments and guest data: no escape sequences reach the terminal.
  printf '%b %s\n' "${RED}${SYM_FAIL} error:${NC}" "${1//[[:cntrl:]]/?}" >&2
  # json_run reports the last error (and the code die gave it) in the --json envelope.
  [ -z "${DCVM_ERROR_FILE:-}" ] || { printf '%s\n%s\n' "${2:-}" "$1" >"$DCVM_ERROR_FILE"; } 2>/dev/null || :
}

DCVM_API=1

error_status() {
  case "$1" in
  invalid-argument) echo 2 ;;
  libvirt-unavailable) echo 69 ;;
  internal | service-unavailable | version-mismatch) echo 70 ;;
  busy) echo 75 ;;
  denied | quota-exceeded) echo 77 ;;
  interrupted) echo 130 ;;
  *) echo 1 ;;
  esac
}

error_code() {
  case "$1" in
  2) echo invalid-argument ;;
  69) echo libvirt-unavailable ;;
  70) echo internal ;;
  75) echo busy ;;
  77) echo denied ;;
  129 | 130 | 143) echo interrupted ;;
  *) echo failed ;;
  esac
}

die() {
  print_error "$2" "$1"
  exit "$(error_status "$1")"
}

json_str() { printf '"%s"' "$(sed 's/\x1b\[[0-9;]*m//g; s/\\/\\\\/g; s/"/\\"/g; s/\t/\\t/g' <<<"$1" | paste -sd ' ' - | tr -d '\000-\037')"; }

# A --json caller reads only stdout, so a failure must still print one JSON document there.
json_run() {
  local out rc=0 code="" message=""
  DCVM_ERROR_FILE=$(mktemp) || return 70
  export DCVM_ERROR_FILE
  out=$("$@") || rc=$?
  if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
    { read -r code && read -r message; } <"$DCVM_ERROR_FILE" || :
    printf '{"api":%s,"error":{"code":"%s","message":%s}}\n' "$DCVM_API" "${code:-$(error_code "$rc")}" \
      "$(json_str "${message:-the command failed with exit status $rc; its error output says why}")"
  elif [ -n "$out" ]; then
    printf '%s\n' "$out"
  fi
  rm -f "$DCVM_ERROR_FILE"
  return "$rc"
}

ui_title() {
  echo ""
  echo -e "${BOLD}$1${NC}${2:+  ${DIM}$2${NC}}"
  echo ""
}

ui_step() {
  local sym col
  case "$1" in
  ok) sym=$SYM_OK col=$GREEN ;;
  warn) sym=$SYM_WARN col=$YELLOW ;;
  fail) sym=$SYM_FAIL col=$RED ;;
  *) sym=$SYM_DOT col=$DIM ;;
  esac
  # Names and details can come from guests: no escape sequences reach the terminal.
  local name=${2//[[:cntrl:]]/?} detail=${3:-}
  printf '  %b%s%b %-15s %b%s%b\n' "$col" "$sym" "$NC" "$name" "$DIM" "${detail//[[:cntrl:]]/?}" "$NC"
}

ui_live() { [ -t 2 ] && [ "${TERM:-}" != dumb ] && [ "${DCVM_VERBOSE:-0}" != 1 ]; }

# The terminal's width in columns, read once from the terminal itself (tput
# in a command substitution has no terminal to ask and says 80).
# Numbers only: $(( )) runs commands hidden in an array subscript.
ui_cols() {
  if [[ ! "${UI_COLS:-}" =~ ^[1-9][0-9]{0,3}$ ]]; then
    UI_COLS=$(stty size </dev/tty 2>/dev/null | awk '{ print $2 }')
    [[ "$UI_COLS" =~ ^[1-9][0-9]{0,3}$ ]] || UI_COLS=${COLUMNS:-80}
    [[ "$UI_COLS" =~ ^[1-9][0-9]{0,3}$ ]] || UI_COLS=80
  fi
  echo "$UI_COLS"
}

UI_REGION_ROWS=0
ui_region() {
  local out="\r" first=true line plain cols rows=0
  ui_cols >/dev/null
  cols=$UI_COLS
  [ "$UI_REGION_ROWS" -gt 1 ] && out+="\033[$((UI_REGION_ROWS - 1))A"
  out+="\033[J"
  for line in "$@"; do
    $first || out+="\n"
    out+="$line"
    first=false
    plain=$(printf '%b' "$line" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g')
    rows=$((rows + (${#plain} > 0 ? (${#plain} - 1) / cols + 1 : 1)))
  done
  printf '%b' "$out" >&2
  UI_REGION_ROWS=$rows
}

# Cuts text to the room left on a line that already holds <used> columns:
# ui_fit <used> <text>. Backslashes are doubled, as ui_region prints lines
# with %b and a tool's "\n" would otherwise start a new row.
ui_fit() {
  local room=$(($(ui_cols) - $1 - 1)) text="$2"
  [ "${#text}" -gt "$room" ] && [ "$room" -gt 1 ] && text="${text:0:room-1}…"
  echo "${text//\\/\\\\}"
}

UI_SPIN_I=0
ui_spin_line() {
  printf '  %b%s%b %-15s %b%s%b' "$CYAN" "${SPIN_FRAMES:UI_SPIN_I++%${#SPIN_FRAMES}:1}" "$NC" "$1" "$DIM" "$(ui_fit 20 "${2:-}")" "$NC"
}
ui_spin_clear() { ui_region; }

ui_bar() {
  local w=${2:-20} fill on off
  fill=$((${1:-0} * w / 100))
  printf -v on '%*s' "$fill" ''
  printf -v off '%*s' $((w - fill)) ''
  printf '%b%s%b%b%s%b' "$CYAN" "${on// /$SYM_BAR}" "$NC" "$DIM" "${off// /$BOX_H}" "$NC"
}

ui_watch() {
  local _w_pid=$1 _w_tick=$2 _w_rc=0 _w_traps
  _w_traps=$(trap -p INT TERM)
  trap 'ui_spin_clear; printf "\033[?25h" >&2; pkill -P "$_w_pid" 2>/dev/null; kill "$_w_pid" 2>/dev/null; [ -z "${UI_INTERRUPTED:-}" ] || die interrupted "$UI_INTERRUPTED"; exit 130' INT TERM
  printf '\033[?25l' >&2
  while kill -0 "$_w_pid" 2>/dev/null; do
    "$_w_tick"
    sleep 0.1
  done
  wait "$_w_pid" || _w_rc=$?
  ui_spin_clear
  printf '\033[?25h' >&2
  # Put back the caller's handlers (custom-iso's undo relies on its own).
  trap - INT TERM
  eval "$_w_traps"
  return "$_w_rc"
}

ui_run() {
  local label="$1" start=$SECONDS rc=0
  shift
  UI_RUN_LOG=$(mktemp)
  if ui_live; then
    "$@" >"$UI_RUN_LOG" 2>&1 &
    ui_watch $! ui_run_tick || rc=$?
  else
    "$@" >"$UI_RUN_LOG" 2>&1 || rc=$?
  fi
  UI_RUN_SECS=$((SECONDS - start))
  return "$rc"
}
ui_run_tick() {
  local -a lines=("$(ui_spin_line "$label" "$((SECONDS - start))s")")
  local line
  if [ -n "${UI_RUN_DETAIL:-}" ]; then
    while IFS= read -r line; do lines+=("$line"); done < <("$UI_RUN_DETAIL")
  elif line=$(ui_last_line "$UI_RUN_LOG") && [ -n "$line" ]; then
    lines+=("      ${DIM}$(ui_fit 6 "$line")${NC}")
  fi
  ui_region "${lines[@]}"
}

ui_last_line() {
  local line
  line=$(tail -c 4096 "$1" 2>/dev/null | tr '\r\t' '\n ' | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/[[:space:]]*$//' | grep -v '^$' | tail -1)
  if [ "$UI_UNICODE" = true ]; then echo "$line"; else
    LC_ALL=C tr -cd '\40-\176' <<<"$line"
    echo
  fi
}

plural() { echo "$1 $2$([ "$1" = 1 ] || echo s)"; }

ui_box() {
  local title="$1" line w top bottom
  shift
  w=$((${#title} + 3))
  for line in "$@"; do [ $((${#line} + 2)) -gt "$w" ] && w=$((${#line} + 2)); done
  printf -v top '%*s' $((w - ${#title} - 3)) ''
  printf -v bottom '%*s' "$w" ''
  echo ""
  echo -e "  ${DIM}${BOX_TL}${BOX_H}${NC} ${BOLD}${title}${NC} ${DIM}${top// /$BOX_H}${BOX_TR}${NC}"
  for line in "$@"; do
    printf '  %b%s%b %-*s %b%s%b\n' "$DIM" "$BOX_V" "$NC" $((w - 2)) "$line" "$DIM" "$BOX_V" "$NC"
  done
  echo -e "  ${DIM}${BOX_BL}${bottom// /$BOX_H}${BOX_BR}${NC}"
}

ui_next() {
  local -a args=("$@")
  local i w=24
  for ((i = 0; i < ${#args[@]}; i += 2)); do
    [ "${#args[i]}" -gt "$w" ] && w=${#args[i]}
  done
  echo ""
  echo -e "  ${BOLD}Next steps${NC}"
  for ((i = 0; i < ${#args[@]}; i += 2)); do
    printf '    %b%-*s%b  %b%s%b\n' "$CYAN" "$w" "${args[i]}" "$NC" "$DIM" "${args[i + 1]:-}" "$NC"
  done
  echo ""
}

ui_section() {
  echo ""
  echo -e "${BOLD}$1${NC}${2:+  ${DIM}$2${NC}}"
}

ui_kv() {
  while [ $# -gt 0 ]; do
    printf '  %b%-12s%b %s\n' "$DIM" "$1" "$NC" "${2:-}"
    shift 2 || shift
  done
}

ui_done() {
  local sym=$SYM_OK col=$GREEN
  case "$1" in
  warn) sym=$SYM_WARN col=$YELLOW ;;
  fail) sym=$SYM_FAIL col=$RED ;;
  skip) sym=$SYM_DOT col=$DIM ;;
  esac
  echo ""
  echo -e "${col}${sym}${NC} ${BOLD}$2${NC}${3:+  ${DIM}$3${NC}}"
}

ui_help() {
  local line first=true
  if [ -z "$BOLD" ]; then
    cat
    return
  fi
  while IFS= read -r line; do
    if $first; then
      echo -e "${BOLD}${line}${NC}"
      first=false
    elif [[ $line =~ ^[A-Za-z][A-Za-z\ /\&-]*:(\ .*)?$ ]]; then
      echo -e "${BOLD}${line%%:*}:${NC}${line#*:}"
    elif [[ $line =~ ^(\ +)([^ ]+(\ [^ ]+)*)(\ {2,})(.*)$ ]]; then
      local desc=${BASH_REMATCH[5]}
      [[ $desc == "#"* ]] && desc="${DIM}${desc}${NC}"
      echo -e "${BASH_REMATCH[1]}${CYAN}${BASH_REMATCH[2]}${NC}${BASH_REMATCH[4]}${desc}"
    elif [[ $line =~ ^(\ +)(dcvm\ .*)$ ]]; then
      echo -e "${BASH_REMATCH[1]}${CYAN}${BASH_REMATCH[2]}${NC}"
    else
      echo "$line"
    fi
  done
}

ui_table() {
  local -a rows=() widths=() cells=()
  local row cell i out col pad
  while IFS= read -r row; do
    # Tabs are IFS whitespace, so read would merge "a<tab><tab>b": mark
    # empty cells first.
    row=-$'\t'$row$'\t'-
    while [[ $row == *$'\t\t'* ]]; do row=${row//$'\t\t'/$'\t'-$'\t'}; done
    row=${row#-$'\t'} row=${row%$'\t'-}
    if [ ${#rows[@]} -gt 0 ]; then
      IFS=$'\t' read -r -a cells <<<"$row"
      for i in "${!cells[@]}"; do
        case "${cells[i]}" in
        running) cells[i]="$SYM_RUN running" ;;
        "shut off") cells[i]="$SYM_STOP shut off" ;;
        paused) cells[i]="$SYM_STOP paused" ;;
        "" | -) cells[i]=$SYM_DASH ;;
        esac
      done
      row=$(
        IFS=$'\t'
        echo "${cells[*]}"
      )
    fi
    rows+=("$row")
  done
  [ ${#rows[@]} -gt 0 ] || return 0
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r -a cells <<<"$row"
    for i in "${!cells[@]}"; do
      [ "${#cells[i]}" -gt "${widths[i]:-0}" ] && widths[i]=${#cells[i]}
    done
  done
  for i in "${!rows[@]}"; do
    IFS=$'\t' read -r -a cells <<<"${rows[i]}"
    out="  "
    for col in "${!cells[@]}"; do
      # Pad by characters: printf pads by bytes, which breaks on ✓ and ✗.
      pad=""
      [ "$col" -lt $((${#cells[@]} - 1)) ] && printf -v pad '%*s' $((widths[col] - ${#cells[col]})) ''
      # Rows are printed with echo -e: data keeps its backslashes and loses control characters.
      cell=${cells[col]//\\/\\\\}
      cell=${cell//[[:cntrl:]]/?}$pad
      if [ "$i" -eq 0 ]; then
        cell="${DIM}${cell}${NC}"
      else
        case "${cells[col]}" in
        "$SYM_RUN running" | "$SYM_OK") cell="${GREEN}${cell}${NC}" ;;
        "$SYM_FAIL" | "$SYM_FAIL "*) cell="${RED}${cell}${NC}" ;;
        "$SYM_WARN "*) cell="${YELLOW}${cell}${NC}" ;;
        "$SYM_STOP shut off" | "$SYM_DASH" | deleted) cell="${DIM}${cell}${NC}" ;;
        "$SYM_STOP paused") cell="${YELLOW}${cell}${NC}" ;;
        esac
      fi
      out+="${cell}  "
    done
    echo -e "${out%"${out##*[![:space:]]}"}"
  done
}
print_status() {
  local status=$1
  local message=$2
  case $status in
  "INFO") print_info "$message" ;;
  "SUCCESS") print_success "$message" ;;
  "WARNING") print_warning "$message" ;;
  "ERROR") print_error "$message" ;;
  esac
}

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] ${*:2}"; }
log_to_file() {
  local log_file="${1:-/var/log/dcvm.log}"
  local message="$2"
  # dcvm's logs name other users' VMs and backups.
  (umask 077 && echo "[$(date +'%Y-%m-%d %H:%M:%S')] $message" >>"$log_file")
}

DCVM_PRIVATE_LOGS=(/var/log/dcvm-backup.log /var/log/dcvm-reaper.log /var/log/datacenter-storage.log /var/log/datacenter-startup.log)
# Older versions made them 0644; find skips a symlink put in a log's place.
close_private_logs() { find "${DCVM_PRIVATE_LOGS[@]}" -maxdepth 0 -type f -perm /077 -exec chmod go-rwx {} + 2>/dev/null || :; }

# Older versions left these readable by every host user; doctor --fix and self-update close them.
close_vm_permissions() {
  local vms="$DATACENTER_BASE/vms"
  find "$vms" -mindepth 2 -maxdepth 2 -type f \( -name '*.qcow2' -o -name '*.iso' \) -perm /077 -exec chmod go-rwx {} + 2>/dev/null
  find "$vms" -maxdepth 1 -type d -perm /044 -exec chmod 711 {} + 2>/dev/null
  find "$vms" -mindepth 2 -maxdepth 2 -type d -name cloud-init -exec chown -R root:root {} + -exec chmod 700 {} + 2>/dev/null
  find "$vms" -mindepth 3 -maxdepth 3 -type f -path "$vms/*/cloud-init/*" -exec chmod 600 {} + 2>/dev/null
  find "$DATACENTER_BASE/backups" -maxdepth 0 -type d -perm /077 -exec chmod 700 {} + 2>/dev/null
  find "$DATACENTER_BASE/port-mappings.txt" "$DATACENTER_BASE/config/network" -maxdepth 1 -perm /044 -exec chmod go-rwx {} + 2>/dev/null || :
}

load_dcvm_config() {
  local config_file="${1:-/etc/dcvm-install.conf}"

  if [ ! -f "$config_file" ]; then
    print_error "Configuration file not found: $config_file"
    print_info "Please run the dcvm installer first"
    exit 1
  fi

  source "$config_file"

  DATACENTER_BASE="${DATACENTER_BASE:-/srv/datacenter}"
  NETWORK_NAME="${NETWORK_NAME:-datacenter-net}"
  BRIDGE_NAME="${BRIDGE_NAME:-virbr-dc}"
  NETWORK_SUBNET="${NETWORK_SUBNET:-10.10.10}"

  if ! valid_ipv4 "$NETWORK_SUBNET.0"; then
    echo "WARNING: Invalid NETWORK_SUBNET ($NETWORK_SUBNET), using default 10.10.10" >&2
    NETWORK_SUBNET="10.10.10"
  fi
}

require_root() {
  if [ "$EUID" -ne 0 ]; then
    print_error "This script must be run as root"
    exit 1
  fi
}

check_permissions() {
  if [ "$EUID" -ne 0 ]; then
    print_warning "Script should be run as root for best results"
    print_info "Some operations may fail without root privileges"
  fi
}

leases_table() {
  local leases
  # An inactive network fails virsh; the callers run under set -e. The hostname is the guest's choice.
  leases=$(virsh net-dhcp-leases "$NETWORK_NAME" 2>/dev/null | awk 'NR > 2 && NF >= 5 { ip = $5; sub(/\/.*/, "", ip); h = $6; gsub(/[[:cntrl:]]/, "?", h); print h "\t" ip "\t" $3 "\t" $1 " " $2 }') || true
  if [ -z "$leases" ]; then
    echo -e "  ${DIM}none${NC}"
    return
  fi
  {
    printf 'VM\tIP\tMAC\tEXPIRES\n'
    echo "$leases"
  } | ui_table
}

# Every file comes from one commit: the branch can move mid-update and the raw
# CDN caches each path on its own.
repo_commit_sha() {
  local url="https://api.github.com/repos/${DCVM_REPO_SLUG:-metharda/dcvm}/commits/${DCVM_REPO_BRANCH:-main}" sha
  if command_exists curl; then
    sha=$(curl -fsSL --proto =https --proto-redir =https -H "Accept: application/vnd.github.sha" "$url" 2>>"${LOG_FILE:-/dev/null}")
  else
    sha=$(wget -q --max-redirect=0 -O - --header="Accept: application/vnd.github.sha" "$url" 2>>"${LOG_FILE:-/dev/null}")
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && echo "$sha"
}

fetch_repo_file() {
  local base_url="https://raw.githubusercontent.com/${DCVM_REPO_SLUG:-metharda/dcvm}/${DCVM_REPO_REF:-${DCVM_REPO_BRANCH:-main}}"
  mkdir -p "$(dirname "$2")" 2>/dev/null || true
  # Root runs these files: never over plain http (wget cannot limit where a redirect goes, so it follows none).
  if command_exists curl; then
    curl -fsSL --proto =https --proto-redir =https -o "$2" "$base_url/$1" 2>>"${LOG_FILE:-/dev/null}"
  else
    wget -q --max-redirect=0 -O "$2" "$base_url/$1" 2>>"${LOG_FILE:-/dev/null}"
  fi
}

# Root runs these files: on Debian /usr/local can be setgid staff, so the
# owner, the group and every mode are set, never inherited.
dcvm_tree_permissions() {
  local bin="$1" lib="$2"
  chown root:root "$bin" && chmod 755 "$bin" || return 1
  chown -R root:root "$lib" || return 1
  find "$lib" -type d -exec chmod 755 {} + -exec chmod g-s {} +
  find "$lib" -type f -exec chmod 644 {} +
  find "$lib" -type f \( -name '*.sh' -o -name '*.py' \) -exec chmod 755 {} +
}

# A revert copies from /var/lib/dcvm (var_lib_t) and the stage gives lib_t; systemd's init_t can't execute var_lib_t.
relabel_dcvm_tree() {
  command_exists restorecon && selinuxenabled 2>/dev/null || return 0
  restorecon -RF "$1" "$2"
}

install_dcvm_tree() {
  local stage="$1" bin="$2" lib="$3" old
  [ -f "$stage/dcvm" ] && [ -d "$stage/lib" ] || return 1
  dcvm_tree_permissions "$stage/dcvm" "$stage/lib" || return 1
  old=$(mktemp -d "$lib.old.XXXXXX") || return 1
  [ -d "$lib" ] && { mv "$lib" "$old/lib" || return 1; }
  if ! mv "$stage/lib" "$lib"; then
    [ -d "$old/lib" ] && mv "$old/lib" "$lib"
    return 1
  fi
  mv -f "$stage/dcvm" "$bin/dcvm" || return 1
  relabel_dcvm_tree "$bin/dcvm" "$lib" || print_warning "Could not restore the SELinux labels of dcvm's files, so its services may fail to start: sudo restorecon -RF $bin/dcvm $lib"
  rm -rf "$old"
}

list_repo_files() {
  local api_url="https://api.github.com/repos/${DCVM_REPO_SLUG:-metharda/dcvm}/git/trees/${DCVM_REPO_REF:-${DCVM_REPO_BRANCH:-main}}?recursive=1"
  local response files
  if command_exists curl; then
    response=$(curl -fsSL --proto =https --proto-redir =https -H "Accept: application/vnd.github.v3+json" "$api_url" 2>>"${LOG_FILE:-/dev/null}")
  elif command_exists wget; then
    response=$(wget -q --max-redirect=0 -O - --header="Accept: application/vnd.github.v3+json" "$api_url" 2>>"${LOG_FILE:-/dev/null}")
  else
    print_error "Neither curl nor wget is available"
    return 1
  fi
  if [[ -z "$response" || "$response" != *'"tree"'* ]]; then
    print_warning "GitHub API request failed or rate limited"
    echo "$response" >>"${LOG_FILE:-/dev/null}" 2>/dev/null
    return 1
  fi
  if command_exists jq; then
    files=$(jq -r '.tree[]? | select(.type == "blob") | select(.path == "dcvm" or (.path | startswith("lib/"))) | .path' <<<"$response" 2>/dev/null)
  elif command_exists python3; then
    files=$(python3 -I -S -c '
import sys, json
for item in json.load(sys.stdin).get("tree", []):
    p = item.get("path", "")
    if item.get("type") == "blob" and (p == "dcvm" or p.startswith("lib/")):
        print(p)' <<<"$response" 2>/dev/null)
  else
    files=$(grep -o '"path": *"[^"]*"' <<<"$response" | sed 's/"path": *"//;s/"$//' | grep -E '^(dcvm$|lib/.+\.[a-z]+$)')
  fi
  [[ -n "$files" ]] || return 1
  echo "$files"
}

templates_dir() { echo "${DATACENTER_BASE:-/srv/datacenter}/storage/templates"; }
builds_dir() { echo "$(templates_dir)/builds"; }

disk_backing() {
  qemu-img info -U "$1" 2>/dev/null | sed -n 's/^backing file: //p' | sed 's/ (actual path: .*)$//' | head -1
}

build_image() {
  local b=${1##*/}
  local stem=${b%.*}
  echo "${stem%-*}.${b##*.}"
}

build_sum() { sed -n "s/^$2=//p" "${1%.*}.sums" 2>/dev/null | head -1; }

# Names also come from backup records and archives: a slash would write anywhere.
valid_image_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] && [[ "$1" != *..* ]]; }
valid_sha256() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }
valid_sha512() { [[ "$1" =~ ^[0-9a-f]{128}$ ]]; }

inside_dir() {
  local rp dir
  rp=$(realpath -e -- "$1" 2>/dev/null) && dir=$(realpath -e -- "$2" 2>/dev/null) && [[ "$rp" == "$dir"/* ]]
}

registered_build() {
  local rp dir
  rp=$(realpath -e -- "$1" 2>/dev/null) && dir=$(realpath -e -- "$(builds_dir)" 2>/dev/null) || return 1
  [[ "$rp" == "$dir"/* ]] && [ -f "$rp" ] && [ -f "${rp%.*}.sums" ]
}

# Backups and archives are untrusted: a qcow2 can name any host file as its
# data file or backing file, and a non-qcow2 header (a VMDK extent) can too.
check_disk_image() {
  local info backing
  info=$(qemu-img info -U -f qcow2 --output=json -- "$1" 2>/dev/null) || return 1
  backing=$(python3 -I -S -c '
import json, sys
i = json.load(sys.stdin)
if i.get("format") != "qcow2": sys.exit(1)
if ((i.get("format-specific") or {}).get("data") or {}).get("data-file"): sys.exit(1)
b = i.get("full-backing-filename") or i.get("backing-filename") or ""
if b and (i.get("backing-filename-format", "qcow2") != "qcow2" or b.startswith("json:") or "://" in b): sys.exit(1)
print(b)' <<<"$info") || return 1
}

sanitize_domain_xml() {
  python3 -I -S - "$1" "$2" "$3" "$4" "${NETWORK_NAME:-datacenter-net}" <<'PY'
import os, re, secrets, string, sys, xml.etree.ElementTree as ET
path, name, disk, renamed, network = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "true", sys.argv[5]
tree = ET.parse(path)
dom = tree.getroot()
if dom.tag != "domain":
    sys.exit(1)
top = {"name", "title", "description", "memory", "currentMemory", "maxMemory", "vcpu", "vcpus", "iothreads",
       "cputune", "numatune", "memtune", "os", "features", "cpu", "clock", "on_poweroff", "on_reboot",
       "on_crash", "on_lockfailure", "pm", "devices", "genid", "sysinfo", "perf"}
# A kept device keeps only these attributes and children: any other can name a host file, device or network.
devs = {
    "disk": ({"type", "device"}, {"target", "address"}),
    "controller": ({"type", "index", "model", "ports", "vectors"}, {"model", "target", "driver", "master", "address"}),
    "interface": ({"type"}, {"mac", "model", "address"}),
    "input": ({"type", "bus"}, {"address"}),
    "graphics": ({"type", "passwd"}, set()),
    "video": (set(), {"model", "address"}),
    "sound": ({"model"}, {"address"}),
    "audio": ({"id", "type"}, set()),
    "memballoon": ({"model", "autodeflate", "freePageReporting"}, {"stats", "address"}),
    "rng": ({"model"}, {"backend", "rate", "address"}),
    "watchdog": ({"model", "action"}, {"address"}),
    "panic": ({"model"}, {"address"}),
    "tpm": ({"model"}, {"backend"}),
    "vsock": ({"model"}, {"address"}),
    "hub": ({"type"}, {"address"}),
    "serial": ({"type"}, {"target", "address"}),
    "console": ({"type"}, {"target", "address"}),
    "channel": ({"type"}, {"source", "target", "address"}),
    "iommu": ({"model"}, {"driver", "address"}),
}
for child in list(dom):
    if child.tag not in top:
        dom.remove(child)
for el in list(dom.iter()):
    for sub in [c for c in el if c.tag == "seclabel"]:
        el.remove(sub)
dom.find("name").text = name
sysinfo = dom.find("sysinfo")
if sysinfo is not None and sysinfo.get("type") != "smbios":
    dom.remove(sysinfo)
osel = dom.find("os")
if osel is not None:
    for child in list(osel):
        text = (child.text or "").strip()
        if child.tag in ("kernel", "initrd", "cmdline", "dtb", "acpi", "init", "initarg", "initenv", "initdir", "inituser", "initgroup", "shim"):
            osel.remove(child)
        elif child.tag == "boot" and child.get("dev") != "hd":
            osel.remove(child)
        elif child.tag == "loader" and (not text.startswith("/usr/share/") or ".." in text):
            osel.remove(child)
        elif child.tag == "nvram" and (renamed or text != "/var/lib/libvirt/qemu/nvram/%s_VARS.fd" % name or not child.get("template", "/usr/share/").startswith("/usr/share/") or ".." in child.get("template", "")):
            osel.remove(child)
    t = osel.find("type")
    if t is not None:
        m = t.get("machine", "")
        if m and m != "q35":
            if "q35" in m:
                t.set("machine", "q35")
            else:
                del t.attrib["machine"]
devices = dom.find("devices")
if devices is None:
    sys.exit(1)
kept_disk = False
for d in list(devices):
    tag = d.tag
    keep = tag in devs
    if keep:
        attrs, children = devs[tag]
        d.attrib = {k: v for k, v in d.attrib.items() if k in attrs}
        for c in [c for c in d if c.tag not in children]:
            d.remove(c)
    if tag == "disk":
        keep = d.get("device", "disk") == "disk" and not kept_disk
        if keep:
            kept_disk = True
            d.set("type", "file")
            d.set("device", "disk")
            ET.SubElement(d, "driver", {"name": "qemu", "type": "qcow2"})
            ET.SubElement(d, "source", {"file": disk})
    elif tag == "controller":
        keep = d.get("type") != "ide"
    elif tag == "interface":
        # Every NIC goes on dcvm's network: a host bridge or another network is outside what dcvm manages.
        keep = d.get("type") in ("network", "bridge")
        d.set("type", "network")
        ET.SubElement(d, "source", {"network": network})
        # No traffic until refresh_vm_filters gives it its owner's filter.
        ET.SubElement(d, "filterref", {"filter": "dcvm-new"})
        model = d.find("model")
        if model is not None:
            mtype = model.get("type")
            model.attrib = {"type": mtype if mtype in ("virtio", "e1000e", "e1000", "rtl8139") else "virtio"}
            for c in list(model):
                model.remove(c)
        mac = d.find("mac")
        if mac is not None:
            mac.attrib = {"address": mac.get("address", "")}
        if keep and renamed and mac is not None:
            b = os.urandom(3)
            was = mac.get("address", "")
            mac.set("address", "52:54:00:%02x:%02x:%02x" % (b[0], b[1], b[2]))
            # The guest's own network config names the old MAC: the caller swaps it there.
            if re.fullmatch("([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}", was):
                print(was, mac.get("address"))
    elif tag == "graphics":
        keep = d.get("type") in ("vnc", "spice")
        if keep:
            # Archives carry no password: without one any local user could open the console.
            if renamed or not d.get("passwd"):
                d.set("passwd", "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(8)))
            d.set("autoport", "yes")
            d.set("listen", "127.0.0.1")
            ET.SubElement(d, "listen", {"type": "address", "address": "127.0.0.1"})
    elif tag == "input":
        keep = d.get("type") in ("tablet", "mouse", "keyboard")
    elif tag == "video":
        model = d.find("model")
        keep = model is None or model.get("type") in ("virtio", "qxl", "vga", "cirrus", "bochs", "ramfb", "none")
        if model is not None:
            model.attrib = {k: v for k, v in model.attrib.items() if k in ("type", "vram", "ram", "vgamem", "vram64", "heads", "primary")}
            for c in list(model):
                model.remove(c)
    elif tag == "watchdog":
        if d.get("action") not in (None, "reset", "shutdown", "poweroff", "pause", "none", "inject-nmi"):
            del d.attrib["action"]
    elif tag == "vsock":
        ET.SubElement(d, "cid", {"auto": "yes"})
    elif tag == "audio":
        keep = d.get("type") in ("none", "spice")
    elif tag == "rng":
        b = d.find("backend")
        keep = b is not None and b.get("model") == "random" and (b.text or "/dev/urandom").strip() in ("/dev/urandom", "/dev/random")
        if keep:
            b.attrib = {"model": "random"}
            for c in list(b):
                b.remove(c)
    elif tag == "tpm":
        b = d.find("backend")
        keep = b is not None and b.get("type") == "emulator"
        if keep:
            b.attrib = {k: v for k, v in b.attrib.items() if k in ("type", "version")}
            for c in [c for c in b if c.tag != "active_pcr_banks"]:
                b.remove(c)
    elif tag in ("serial", "console"):
        keep = d.get("type") == "pty"
    elif tag == "channel":
        keep = d.get("type") in ("unix", "spicevmc", "qemu-vdagent")
        src = d.find("source")
        if keep and src is not None:
            src.attrib.pop("path", None)
    if not keep:
        devices.remove(d)
if not kept_disk:
    sys.exit(1)
tree.write(path)
PY
}

build_file() { echo "$(builds_dir)/${1%.*}-${2:0:12}.${1##*.}"; }

register_build() {
  local file="$1" img="$2" sha b
  valid_image_name "$img" || return 1
  mkdir -p "$(builds_dir)" || return 1
  sha=$(sha256sum "$file" | cut -d' ' -f1) || return 1
  b=$(build_file "$img" "$sha")
  if [ ! -e "$b" ]; then
    ln "$file" "$b" 2>/dev/null || cp -p --sparse=always "$file" "$b" || return 1
  fi
  [ -f "${b%.*}.sums" ] || printf 'image=%s\nsha256=%s\nsha512=%s\nadded=%s\n' \
    "$img" "$sha" "$(sha512sum "$file" | cut -d' ' -f1)" "$(date -Is)" >"${b%.*}.sums"
  echo "$b"
}

current_build() {
  local img="$1" file b
  valid_image_name "$img" || return 1
  file="$(templates_dir)/$img"
  [ -f "$file" ] || return 1
  for b in "$(builds_dir)/${img%.*}"-*."${img##*.}"; do
    [ -f "$b" ] && [ "$b" -ef "$file" ] && echo "$b" && return 0
  done
  b=$(register_build "$file" "$img") || return 1
  [ "$b" -ef "$file" ] || ln -f "$b" "$file"
  echo "$b"
}

find_build() {
  local f b
  valid_sha256 "$1" || return 1
  for f in "$(builds_dir)"/*.sums; do
    [ -f "$f" ] && grep -qxF "sha256=$1" "$f" || continue
    for b in "${f%.sums}".*; do [ "${b##*.}" != sums ] && [ -f "$b" ] && echo "$b" && return 0; done
  done
  return 1
}

# Fails when libvirt can't be asked: an empty list then means "unknown", not "no VMs".
vm_disks() {
  local vm disk vms
  vms=$(virsh list --all --name 2>/dev/null) || return 1
  while read -r vm; do
    [ -n "$vm" ] || continue
    disk=$(get_vm_disk_path "$vm")
    [ -n "$disk" ] || virsh domblklist "$vm" >/dev/null 2>&1 || return 1
    [ -n "$disk" ] && printf '%s\t%s\t%s\n' "$vm" "$disk" "$(disk_backing "$disk")"
  done <<<"$vms"
}

backup_builds() {
  local f img sha
  for f in "${DATACENTER_BASE:-/srv/datacenter}"/backups/*/base; do
    [ -f "$f" ] || continue
    if grep -q '^build=' "$f"; then
      sed -n 's/^build=//p' "$f"
      continue
    fi
    # Imported before build= was kept: the build is named after its image and sha256.
    img=$(sed -n 's/^image=//p' "$f" | head -1) sha=$(sed -n 's/^sha256=//p' "$f" | head -1)
    valid_image_name "$img" && valid_sha256 "$sha" && build_file "$img" "$sha"
  done
}

# Whether a disk or backup from before 0.9.9 exists: they do not record the
# build they need, so no build may be deleted while one does.
legacy_references() {
  local base="${DATACENTER_BASE:-/srv/datacenter}" f disks
  disks=$(vm_disks) || return 0
  cut -f3 <<<"$disks" | grep -q "^$(templates_dir)/[^/]*$" && return 0
  for f in "$base"/backups/*-????????_?????? "$base"/backups/*-disk-*.qcow2*; do
    [ -d "$f" ] && [ ! -f "$f/base" ] && return 0
    [ -f "$f" ] && return 0
  done
  return 1
}

# A build chosen for a new disk is unreferenced until its VM is defined: create and restore hold this until they exit.
hold_builds() {
  [ -z "${BUILDS_LOCK_FD:-}" ] || return 0
  mkdir -p "$(builds_dir)" 2>/dev/null
  { exec {BUILDS_LOCK_FD}>>"$(builds_dir)/.lock"; } 2>/dev/null && flock -s -w 30 "$BUILDS_LOCK_FD" || BUILDS_LOCK_FD=""
  return 0
}

prune_builds() {
  local b used disks fd="${BUILDS_LOCK_FD:-}"
  [ "$(caller_role)" = user ] && return 0
  [ -n "$fd" ] || { exec {fd}>>"$(builds_dir)/.lock"; } 2>/dev/null || return 0
  # Skipped while a create or restore holds builds: the next prune removes what is left.
  if flock -x -n "$fd" && disks=$(vm_disks) && ! legacy_references; then
    used=$({
      cut -f3 <<<"$disks"
      backup_builds
      cat "${DATACENTER_BASE:-/srv/datacenter}"/vms/*/base.pending 2>/dev/null
    } | sed 's#.*/##')
    for b in "$(builds_dir)"/*; do
      [ -f "$b" ] && [ "${b##*.}" != sums ] || continue
      [ "$b" -ef "$(templates_dir)/$(build_image "$b")" ] && continue
      grep -qxF "${b##*/}" <<<"$used" && continue
      rm -f "$b" "${b%.*}.sums" && echo "${b##*/}"
    done
  fi
  # flock converts a lock by dropping it first, so this process's own hold is taken again.
  if [ -n "${BUILDS_LOCK_FD:-}" ]; then flock -s -w 30 "$fd"; else exec {fd}>&-; fi
  return 0
}

# Moves a stopped VM's disk onto <build> without changing what the VM sees:
# qemu-img's safe rebase reads both bases and copies the blocks that differ
# into the disk. It works on a copy, which replaces the disk only after the
# rebase and a check succeed, so an interruption cannot damage the disk.
rebase_disk() {
  local disk="$1" build="$2" tmp="$1.rebase"
  rm -f "$tmp"
  if cp -p --sparse=always "$disk" "$tmp" && qemu-img rebase -f qcow2 -b "$build" -F qcow2 "$tmp" &&
    qemu-img check -q "$tmp" && mv -f "$tmp" "$disk"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Whether <disk> reads as clean file systems on top of <build>: every ext*
# file system passes fsck in preen mode (status 0 or 1) and every btrfs one
# btrfs check. Runs on a throwaway copy, so the check cannot change the disk.
# Used for disks from before 0.9.9, which do not record their build; a disk
# on the wrong build typically fails on /boot even when / still passes.
disk_fits_build() {
  local disk="$1" build="$2" tmp fs type rc ok=1
  tmp=$(mktemp --suffix=.qcow2) || return 1
  if ! cp --sparse=always "$disk" "$tmp" || ! qemu-img rebase -u -f qcow2 -b "$build" -F qcow2 "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  while read -r fs type; do
    case "$type" in
    ext2 | ext3 | ext4)
      rc=$(guestfish --format=qcow2 -a "$tmp" run : fsck "$type" "$fs" 2>/dev/null | tail -1)
      case "$rc" in 0 | 1 | 0x0 | 0x1) ok=0 ;; *)
        ok=1
        break
        ;;
      esac
      ;;
    btrfs)
      guestfish --format=qcow2 -a "$tmp" run : btrfs-check "$fs" >/dev/null 2>&1 && ok=0 || {
        ok=1
        break
      }
      ;;
    esac
  done < <(guestfish --ro --format=qcow2 -a "$tmp" run : list-filesystems 2>/dev/null | sed 's/: / /')
  rm -f "$tmp"
  return "$ok"
}

legacy_disk_build() {
  local disk="$1" img="$2" b fits=()
  for b in "$(builds_dir)/${img%.*}"-*."${img##*.}" "$(current_build "$img" 2>/dev/null)"; do
    [ -f "$b" ] || continue
    printf '%s\n' "${fits[@]}" | grep -qxF "$b" && continue
    disk_fits_build "$disk" "$b" && fits+=("$b")
  done
  [ ${#fits[@]} -eq 1 ] && echo "${fits[0]}"
}

pin_vm_disk() {
  local vm="$1" disk="$2" backing="$3" img build pending="${DATACENTER_BASE:-/srv/datacenter}/vms/$1/base.pending"
  img=${backing##*/}
  if [ -f "$pending" ] && [ -f "$(cat "$pending")" ]; then
    build=$(cat "$pending")
  elif [ "$(stat -c %W "$disk" 2>/dev/null || echo 0)" -gt "$(stat -c %Y "$(templates_dir)/$img" 2>/dev/null || echo 0)" ]; then
    # The template was saved before the disk was created, so it is still
    # the build the disk was made on.
    build=$(current_build "$img")
  else
    build=$(legacy_disk_build "$disk" "$img")
  fi
  if [ -z "$build" ]; then
    print_error "$vm's base image ($img) was replaced after $vm was created, and no build on this host fits its disk. Restore a backup (dcvm backup restore $vm) or see dcvm doctor."
    return 1
  fi
  qemu-img rebase -u -f qcow2 -b "$build" -F qcow2 "$disk" || return 1
  rm -f "$pending"
  echo "$build"
}

prepare_vm_disk() {
  local vm="$1" label="${2:-Base image}" disk backing img cur
  disk=$(get_vm_disk_path "$vm")
  [ -n "$disk" ] && [ -f "$disk" ] || return 0
  # Paused or shutting down, QEMU still writes the disk: a copy made now loses those writes.
  [ "$(get_vm_state "$vm")" = "shut off" ] || return 0
  backing=$(disk_backing "$disk")
  case "$backing" in
  "$(builds_dir)"/*) img=$(build_image "$backing") ;;
  "$(templates_dir)"/*)
    img=${backing##*/}
    backing=$(pin_vm_disk "$vm" "$disk" "$backing") || return 1
    ;;
  *) return 0 ;;
  esac
  if [ ! -f "$backing" ]; then
    print_error "$vm's base image is missing: $backing (see dcvm doctor)"
    return 1
  fi
  cur=$(current_build "$img" 2>/dev/null) || return 0
  [ "$cur" = "$backing" ] && return 0
  if ui_run "$label" rebase_disk "$disk" "$cur"; then
    ui_step ok "$label" "moved to the current build ${cur##*/} (${UI_RUN_SECS}s)"
    prune_builds >/dev/null
  else
    ui_step warn "$label" "could not move to ${cur##*/}; $vm stays on ${backing##*/}"
  fi
  return 0
}

vm_disk_outdated() {
  local disk backing
  disk=$(get_vm_disk_path "$1")
  [ -n "$disk" ] && [ -f "$disk" ] || return 1
  backing=$(disk_backing "$disk")
  case "$backing" in
  "$(templates_dir)"/*) return 0 ;;
  "$(builds_dir)"/*) [ "$(current_build "$(build_image "$backing")" 2>/dev/null)" != "$backing" ] && [ -f "$(templates_dir)/$(build_image "$backing")" ] ;;
  *) return 1 ;;
  esac
}

write_base_record() {
  local disk="$1" folder="$2" backing
  backing=$(disk_backing "$disk")
  [ -n "$backing" ] || return 0
  printf 'image=%s\nbuild=%s\nsha256=%s\nsha512=%s\n' "$(build_image "$backing")" "$backing" \
    "$(build_sum "$backing" sha256)" "$(build_sum "$backing" sha512)" >"$folder/base"
}

shell_files_matching() {
  local home f
  while IFS= read -r home; do
    for f in "$home/.bashrc" "$home/.zshrc" "$home/.bash_profile" "$home/.profile" "$home/.zprofile" "$home/.zshenv"; do
      [ -f "$f" ] && grep -qE "$1" "$f" 2>/dev/null && echo "$f"
    done
  done < <({
    echo "$HOME"
    [ -n "${SUDO_USER:-}" ] && getent passwd "$SUDO_USER" | cut -d: -f6
  } | awk 'NF && !seen[$0]++')
}

remove_shell_lines() {
  local f
  while IFS= read -r f; do
    if sed -i.bak -E "\#$1#d" "$f"; then echo "$f"; else print_warning "Could not update $f"; fi
  done < <(shell_files_matching "$1")
}

free_bytes() { echo $(($(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }') * 1024)); }

DCVM_UNITS="/etc/systemd/system/datacenter-storage.service /etc/systemd/system/datacenter-storage.timer /etc/systemd/system/dcvm-boot.service /etc/systemd/system/dcvm.socket /etc/systemd/system/dcvm@.service /etc/systemd/system/dcvm-reaper.service /etc/systemd/system/dcvm-reaper.timer /etc/logrotate.d/dcvm"
DCVM_USER_GROUP=dcvm
DCVM_ADMIN_GROUP=dcvm-admin

ensure_dcvm_groups() {
  getent group "$DCVM_USER_GROUP" >/dev/null || groupadd --system "$DCVM_USER_GROUP" || return 1
  getent group "$DCVM_ADMIN_GROUP" >/dev/null || groupadd --system "$DCVM_ADMIN_GROUP"
}

install_dcvm_services() {
  command_exists systemctl || return 1
  cat >/etc/systemd/system/datacenter-storage.service <<'EOF' || return 1
[Unit]
Description=dcvm storage check and health report
After=libvirtd.service dcvm-boot.service

[Service]
Type=oneshot
User=root
ExecStart=/usr/local/bin/dcvm storage-cleanup
# A hung virsh must not keep the hourly check running; storage-cleanup bounds each guest's ssh itself, and killing it mid-archive leaves parts behind.
ExecStartPost=-/usr/bin/timeout 10m /usr/local/bin/dcvm doctor --quiet --fast
EOF
  # No Requires=: it started the check at every boot, while the VMs learn their addresses.
  cat >/etc/systemd/system/datacenter-storage.timer <<'EOF' || return 1
[Unit]
Description=Run the dcvm storage check hourly

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF
  ensure_dcvm_groups || return 1
  cat >/etc/systemd/system/dcvm.socket <<EOF || return 1
[Unit]
Description=dcvm for users without root

[Socket]
ListenStream=/run/dcvm/dcvm.sock
SocketUser=root
SocketGroup=$DCVM_USER_GROUP
SocketMode=0660
DirectoryMode=0755
Accept=yes
MaxConnections=64
# The default trigger limit stops the socket for everyone after 200 connections in 2s.
TriggerLimitIntervalSec=0

[Install]
WantedBy=sockets.target
EOF
  cat >/etc/systemd/system/dcvm@.service <<'EOF' || return 1
[Unit]
Description=dcvm request
After=libvirtd.service
CollectMode=inactive-or-failed

[Service]
ExecStart=/usr/bin/python3 -I -S /usr/local/lib/dcvm/server/dcvm-server.py
StandardInput=socket
StandardOutput=journal
StandardError=journal
EOF
  cat >/etc/systemd/system/dcvm-reaper.service <<'EOF' || return 1
[Unit]
Description=dcvm: delete VMs whose --ttl has passed

[Service]
Type=oneshot
ExecStart=/usr/local/bin/dcvm reap
EOF
  cat >/etc/systemd/system/dcvm-reaper.timer <<'EOF' || return 1
[Unit]
Description=Delete expired dcvm VMs every 5 minutes

[Timer]
OnCalendar=*:0/5

[Install]
WantedBy=timers.target
EOF
  cat >/etc/systemd/system/dcvm-boot.service <<'EOF' || return 1
[Unit]
Description=dcvm: bring back the dcvm network, VM filters and port forwards after boot or a firewall reload
After=libvirtd.service virtqemud.service virtnetworkd.service virtnwfilterd.service nftables.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
# A hung virsh must not keep the unit activating, as later nftables.service events then merge into this run.
TimeoutStartSec=30min
ExecStart=-/usr/local/bin/dcvm doctor --fix --quiet --only network

[Install]
WantedBy=multi-user.target
EOF
  if command_exists logrotate && [ -d /etc/logrotate.d ]; then
    cat >/etc/logrotate.d/dcvm <<'EOF' || return 1
/var/log/dcvm/audit.log {
  weekly
  rotate 8
  compress
  missingok
  notifempty
  create 0640 root root
}
EOF
  fi
  systemctl reset-failed dcvm.socket >/dev/null 2>&1
  systemctl daemon-reload &&
    systemctl enable --now datacenter-storage.timer dcvm-reaper.timer >/dev/null 2>&1 &&
    systemctl enable dcvm-boot.service >/dev/null 2>&1 &&
    systemctl enable dcvm.socket >/dev/null 2>&1 && systemctl restart dcvm.socket >/dev/null 2>&1
}

dcvm_services_ok() {
  command_exists systemctl || return 0
  grep -qs 'dcvm doctor' /etc/systemd/system/datacenter-storage.service &&
    grep -qs 'timeout 10m /usr/local/bin/dcvm doctor' /etc/systemd/system/datacenter-storage.service &&
    grep -qs 'dcvm-server.py' /etc/systemd/system/dcvm@.service &&
    # systemd ignores CollectMode under [Service], where 1.0.0 wrote it (#252).
    sed -n '/^\[Unit\]/,/^\[Service\]/p' /etc/systemd/system/dcvm@.service 2>/dev/null | grep -q '^CollectMode=' &&
    grep -qs '^TriggerLimitIntervalSec=0' /etc/systemd/system/dcvm.socket &&
    grep -qs '^TimeoutStartSec=' /etc/systemd/system/dcvm-boot.service &&
    { ! command_exists logrotate || [ -f /etc/logrotate.d/dcvm ]; } &&
    systemctl is-enabled datacenter-storage.timer dcvm-boot.service dcvm-reaper.timer dcvm.socket >/dev/null 2>&1 &&
    systemctl is-active dcvm.socket >/dev/null 2>&1
}

# "<value> <file>" of the net.ipv4.ip_forward that boot applies: the last
# assignment wins (sysctl.d(5)). Asks systemd which files it loads, in order:
# Debian 13 no longer reads /etc/sysctl.conf.
ip_forward_at_boot() {
  local conf
  conf=$(systemd-analyze cat-config sysctl.d 2>/dev/null) || conf=$(cat /etc/sysctl.d/*.conf /etc/sysctl.conf 2>/dev/null)
  awk '/^# \/[^ ]+\.conf$/ { f = $2 }
    /^[[:space:]]*-?net[.\/]ipv4[.\/](ip_forward|conf[.\/]all[.\/]forwarding)[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); src = f
    }
    END { print v, src }' <<<"$conf"
}

ip_forwarding_persisted() {
  local v
  read -r v _ < <(ip_forward_at_boot)
  [ "$v" = 1 ]
}

enable_ip_forwarding() {
  local v src
  echo 1 >/proc/sys/net/ipv4/ip_forward 2>/dev/null || return 1
  ip_forwarding_persisted && return 0
  echo "net.ipv4.ip_forward=1" >/etc/sysctl.d/90-dcvm.conf || return 1
  read -r v src < <(ip_forward_at_boot)
  [ "$v" = 1 ] && return 0
  print_error "${src:-A sysctl file read after /etc/sysctl.d/90-dcvm.conf} sets net.ipv4.ip_forward=$v: forwarding is on now but off after a reboot"
  return 1
}

# "alias dcvm=..." lines, written by installs before 0.9 (they pointed at
# $DATACENTER_BASE/scripts/vm-manager.sh); in an interactive shell such an
# alias shadows /usr/local/bin/dcvm.
DCVM_ALIAS_LINE='^[[:space:]]*alias[[:space:]]+dcvm='

# Saves the live iptables rules for iptables-persistent, if it is set up
# (/etc/iptables exists); otherwise there is nothing to keep in sync.
IPTABLES_RULES_FILE="${IPTABLES_RULES_FILE:-/etc/iptables/rules.v4}"
save_iptables_rules() {
  [ "$DRY_RUN" = true ] && return 0
  if command_exists iptables-save && [ -d "${IPTABLES_RULES_FILE%/*}" ]; then
    iptables-save >"$IPTABLES_RULES_FILE" 2>/dev/null || true
  fi
  return 0
}

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

# Fedora sets no ID_LIKE, so it must stay optional under set -u.
# Arch enables no libvirt unit: without one, libvirt and every VM stay down after a reboot.
enable_libvirt_at_boot() {
  systemctl is-enabled --quiet libvirtd.service libvirtd.socket virtqemud.service virtqemud.socket 2>/dev/null ||
    systemctl enable libvirtd.service >/dev/null 2>&1
}

DCVM_SELINUX_MODULE=dcvm_nwfilter
# Without setools: the kernel refuses a context whose type the loaded policy lacks (libselinux's security_check_context).
selinux_type_known() { [ -e /sys/fs/selinux/context ] && printf '%s\0' "system_u:system_r:$1:s0" 2>/dev/null 1<>/sys/fs/selinux/context; }
# Fedora's policy (selinux-policy before 45.25, and 44) denies virtnwfilterd's DHCP snooping its packet socket, so the filter driver fails to start.
nwfilter_selinux_needed() { selinuxenabled 2>/dev/null && selinux_type_known virtnwfilterd_t; }
nwfilter_selinux_installed() { semodule -l 2>/dev/null | grep -qE "^$DCVM_SELINUX_MODULE([[:space:]]|$)"; }
nwfilter_selinux_ok() { ! nwfilter_selinux_needed || nwfilter_selinux_installed; }

install_nwfilter_selinux() {
  local d rc failed=""
  nwfilter_selinux_ok && return 0
  command_exists semodule && d=$(mktemp -d) || return 1
  # CIL needs no checkpolicy; the module takes its name from the file; optional, so a policy without the type still rebuilds.
  echo '(optional dcvm_nwfilter_optional (allow virtnwfilterd_t self (packet_socket (read write map))))' >"$d/$DCVM_SELINUX_MODULE.cil" &&
    semodule -i "$d/$DCVM_SELINUX_MODULE.cil" >/dev/null 2>&1
  rc=$?
  rm -rf "$d"
  [ "$rc" = 0 ] || return 1
  ! systemctl is-failed --quiet virtnwfilterd.service 2>/dev/null || failed=1
  # Crash-looping, it hit systemd's start limit.
  systemctl reset-failed virtnwfilterd.service virtnwfilterd.socket >/dev/null 2>&1
  if [ -n "$failed" ] || systemctl is-active --quiet virtnwfilterd.service virtnwfilterd.socket 2>/dev/null; then
    systemctl restart virtnwfilterd.service >/dev/null 2>&1
  fi
  return 0
}

remove_nwfilter_selinux() {
  ! command_exists semodule || ! nwfilter_selinux_installed || semodule -r "$DCVM_SELINUX_MODULE" >/dev/null 2>&1
  return 0
}

distro_family() {
  local name file="${1:-/etc/os-release}"
  for name in $( ([ -r "$file" ] && . "$file" && echo "${ID:-} ${ID_LIKE:-}") 2>/dev/null); do
    case "$name" in
    debian | ubuntu) echo debian && return ;;
    arch) echo arch && return ;;
    fedora) echo fedora && return ;;
    esac
  done
}

# ID, not ID_LIKE: a derivative such as Mint or Kali keeps its own support dates.
host_eol() {
  local file="${1:-/etc/os-release}"
  case "$( ([ -r "$file" ] && . "$file" && echo "${ID:-}:${VERSION_ID:-}") 2>/dev/null)" in
  debian:11) echo "Debian 11 is end of life: security.debian.org dropped the bullseye-security packages, point apt at archive.debian.org (docs/installation.md#end-of-life-hosts)" ;;
  ubuntu:20.04) echo "Ubuntu 20.04 is end of life: security updates need Ubuntu Pro (docs/installation.md#end-of-life-hosts)" ;;
  esac
}

package_for() {
  local family
  family=$(distro_family)
  case "${family:-debian}:$1" in
  debian:qemu-img) echo qemu-utils ;;
  debian:virsh) echo libvirt-clients ;;
  debian:virt-install) echo virtinst ;;
  debian:dhcp_release) echo dnsmasq-utils ;;
  debian:aria2c) echo aria2 ;;
  debian:virt-customize | debian:guestfish) echo libguestfs-tools ;;
  debian:xz) echo xz-utils ;;
  debian:genisoimage) echo genisoimage ;;
  debian:nwfilter | fedora:nwfilter) echo libvirt-daemon-config-nwfilter ;;
  fedora:ebtables) echo iptables-nft ;;
  arch:nwfilter) echo libvirt ;;
  arch:qemu-img) echo qemu-img ;;
  arch:virsh) echo libvirt ;;
  arch:dhcp_release) echo dnsmasq ;;
  arch:aria2c) echo aria2 ;;
  arch:virt-customize) echo guestfs-tools ;;
  arch:guestfish) echo libguestfs ;;
  arch:ebtables) echo iptables ;;
  arch:genisoimage) echo cdrtools ;;
  arch:python3) echo python ;;
  fedora:virsh) echo libvirt-client ;;
  fedora:dhcp_release) echo dnsmasq-utils ;;
  fedora:aria2c) echo aria2 ;;
  fedora:guestfish) echo libguestfs ;;
  fedora:virt-customize) echo guestfs-tools ;;
  *:nft) echo nftables ;;
  *) echo "$1" ;;
  esac
}

check_dependencies() {
  local missing_deps=()
  for cmd in "$@"; do
    if ! command_exists "$cmd"; then
      missing_deps+=("$cmd")
    fi
  done
  if [ ${#missing_deps[@]} -gt 0 ]; then
    print_error "Missing required dependencies: ${missing_deps[*]}"
    print_info "Please install them first and try again"
    exit 1
  fi
}

validate_vm_name() {
  local vm_name="$1"
  if [ -z "$vm_name" ]; then
    print_error "VM name cannot be empty"
    return 1
  fi
  if [[ ! "$vm_name" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*$ ]]; then
    print_error "VM name can only contain letters, numbers, underscores, and hyphens, and cannot start with a hyphen"
    return 1
  fi
  if ! safe_vm_name "$vm_name"; then
    print_error "VM name cannot be all digits or shaped like a UUID: virsh would read it as another VM's ID or UUID" invalid-argument
    return 1
  fi
  # Commands read these words as "every VM" or "the newest backup".
  if [[ "$vm_name" =~ ^(all|latest|help)$ ]]; then
    print_error "'$vm_name' is reserved, choose another VM name"
    return 1
  fi
  if [ ${#vm_name} -lt 3 ] || [ ${#vm_name} -gt 64 ]; then
    print_error "VM name must be between 3 and 64 characters"
    return 1
  fi
  return 0
}

# Trim leading/trailing whitespace without xargs (preserves quotes/backslashes).
trim_whitespace() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Validate a comma-separated package list (-k). Names end up in a shell
# command inside the guest, so only package-name characters are allowed.
validate_package_list() {
  local list="$1" pkg
  local -a pkgs=()
  if [[ "$list" == *$'\n'* || "$list" == *$'\r'* ]]; then
    print_error "Invalid package list: newlines and carriage returns are not allowed (separate packages with commas)"
    return 1
  fi
  IFS=',' read -ra pkgs <<<"$list"
  for pkg in "${pkgs[@]}"; do
    pkg=$(trim_whitespace "$pkg")
    [ -z "$pkg" ] && continue
    if [[ ! "$pkg" =~ ^[A-Za-z0-9][A-Za-z0-9@._+-]*$ ]]; then
      print_error "Invalid package name: '$pkg' (must start with a letter or number; allowed: letters, numbers, @ . _ + -)"
      return 1
    fi
  done
  return 0
}

validate_vm_name_list() {
  local raw="$1"
  local -a names
  local name seen=","
  if [[ "$raw" == *$'\n'* || "$raw" == *$'\r'* ]]; then
    print_error "VM names cannot contain newlines (separate them with commas)"
    return 1
  fi
  if [[ "$raw" =~ (^|,)[[:space:]]*(,|$) ]]; then
    print_error "VM name cannot be empty"
    return 1
  fi
  IFS=',' read -ra names <<<"$raw"
  for name in "${names[@]}"; do
    name=$(trim_whitespace "$name")
    if ! validate_vm_name "$name"; then
      return 1
    fi
    # A repeated name would overwrite the disk of the VM created just before it.
    if [[ "$seen" == *",$name,"* ]]; then
      print_error "VM $name is named twice"
      return 1
    fi
    seen+="$name,"
  done
  return 0
}

validate_username() {
  local username="$1"
  if [ -z "$username" ]; then
    return 1
  fi
  if [[ ! "$username" =~ ^[a-z0-9_-]+$ ]]; then
    return 1
  fi
  if [[ ! "$username" =~ ^[a-z_] ]]; then
    return 1
  fi
  if [ ${#username} -lt 3 ] || [ ${#username} -gt 32 ]; then
    return 1
  fi
  if [[ "$username" =~ ^(admin|administrator|sysadmin|user|guest)$ ]]; then
    return 1
  fi
  # Accounts the cloud images already have: cloud-init leaves them without a login shell.
  if [[ "$username" =~ ^(daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|www-data|backup|list|irc|gnats|nobody|sshd|messagebus|syslog|uuidd|tss|polkitd|dnsmasq|tcpdump|landscape|pollinate|lxd|usbmux|chrony|ftp|http|dbus|adm|halt|shutdown|operator|_apt|_rpc|_chrony|fwupd-refresh|alpm|statd|rpc|rpcuser|systemd-.*)$ ]]; then
    return 1
  fi
  return 0
}

validate_password() {
  local password="$1"
  if [ ${#password} -lt 4 ]; then
    echo "Password must be at least 4 characters long"
    return 1
  fi
  if [ ${#password} -gt 128 ]; then
    echo "Password must be at most 128 characters"
    return 1
  fi
  # YAML also breaks lines at U+0085, U+2028 and U+2029.
  if [[ "$password" == *[$'\n\r']* || "$password" == *$'\xc2\x85'* ||
    "$password" == *$'\xe2\x80\xa8'* || "$password" == *$'\xe2\x80\xa9'* ]]; then
    echo "Password must not contain line breaks"
    return 1
  fi
  return 0
}

# Each virsh process costs about 10 ms, and status and doctor ask about every VM over and over: one process asks everything, and virsh then answers from its output.
# Only for runs that read: one that changes a VM or waits for it needs fresh answers. What the snapshot lacks goes to the real virsh.
virsh_snapshot() {
  # A test's stub answers itself.
  ! declare -F virsh >/dev/null || return 0
  local net="${NETWORK_NAME:-datacenter-net}" sep=$'\x1e' names vm k v q out="" uuid keys
  declare -gA VIRSH_SEEN=()
  names=$(timeout 60 virsh list --all --name 2>/dev/null) || return 0
  VIRSH_SEEN["list --all --name"]=$names
  keys=("list --all" "list --uuid" "list --all --uuid" net-list)
  ! safe_vm_name "$net" || keys+=("net-info $net" "net-dhcp-leases $net" "net-dumpxml --inactive $net")
  while read -r vm; do
    # Any other libvirt VM's name could need quoting.
    ! safe_vm_name "$vm" || keys+=("domstate $vm" "domiflist $vm" "dominfo $vm" "domblklist $vm --details" "dumpxml $vm" "dumpxml --inactive $vm")
  done <<<"$names"
  # In parts, as the kernel takes 128 KiB per argument; the last echo proves that the answer before it is whole.
  while [ ${#keys[@]} -gt 0 ]; do
    q=""
    for k in "${keys[@]:0:600}"; do q+="echo '$sep$k'; $k; "; done
    out+=$(timeout 60 virsh "$q echo '${sep}end'" 2>/dev/null) || break
    keys=("${keys[@]:600}")
  done
  local IFS="$sep" -
  set -f
  # shellcheck disable=SC2206 # split at the separator
  out=($out)
  for v in "${out[@]:0:${#out[@]}-1}"; do
    k=${v%%$'\n'*} v=${v#*$'\n'}
    while [[ "$v" == $'\n'* ]]; do v=${v#$'\n'}; done
    while [[ "$v" == *$'\n' ]]; do v=${v%$'\n'}; done
    # Nothing: it failed, or there is nothing to list; the real virsh tells them apart.
    [ -n "$v" ] || continue
    VIRSH_SEEN[$k]=$v
    [[ "$k" == "dumpxml "* && "$k" != *--inactive* && "$v" =~ \<uuid\>([0-9a-f-]+)\</uuid\> ]] || continue
    uuid=${BASH_REMATCH[1]} vm=${k#* }
    VIRSH_SEEN["dumpxml $uuid"]=$v
    [ -z "${VIRSH_SEEN["domiflist $vm"]+x}" ] || VIRSH_SEEN["domiflist $uuid"]=${VIRSH_SEEN["domiflist $vm"]}
  done
  virsh() {
    local k="$*"
    k=${k/-- /}
    if [ -n "${VIRSH_SEEN[$k]+x}" ]; then
      printf '%s\n' "${VIRSH_SEEN[$k]}"
    else
      command virsh "$@"
    fi
  }
}

get_vm_state() {
  local vm_name="$1"
  virsh domstate "$vm_name" 2>/dev/null || echo "not-found"
}

# Decimal octets only: iptables and inet_aton read 10.10.10.050 as octal, 10.10.10.40.
valid_ipv4() {
  [[ "$1" =~ ^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$ ]]
}

valid_vm_ip() {
  local subnet="${NETWORK_SUBNET:-10.10.10}" host
  valid_ipv4 "$1" && [[ "$1" == "$subnet".* ]] || return 1
  host=${1#"$subnet".}
  [[ "$host" =~ ^[0-9]{1,3}$ ]] && [ "$host" -ge 2 ] && [ "$host" -le 254 ]
}

# Host-side sources first: the guest agent reports whatever the guest wants.
get_vm_ip() {
  local vm_name="$1" attempts="${2:-1}" agent="${3:-agent}" ip="" count=0 mac
  local network_name="${NETWORK_NAME:-datacenter-net}"
  local static_conf="${DATACENTER_BASE:-/srv/datacenter}/config/network/${vm_name}.conf"

  # A stopped VM's old lease may already be another VM's address.
  case "$(get_vm_state "$vm_name")" in "shut off" | crashed | not-found)
    echo "N/A"
    return 1
    ;;
  esac
  while [ -z "$ip" ] && [ "$count" -lt "$attempts" ]; do
    mac=$(virsh domiflist -- "$vm_name" 2>/dev/null | awk -v n="$network_name" '$3 == n { print $5; exit }')
    [ -n "$mac" ] && ip=$(virsh net-dhcp-leases "$network_name" 2>/dev/null | filter_lease_lines "$mac" 3 | awk '{ print $5 }' | cut -d/ -f1 | head -1)
    valid_vm_ip "$ip" || ip=$(virsh domifaddr --source lease -- "$vm_name" 2>/dev/null | awk '/ipv4/ { print $4 }' | cut -d/ -f1 | head -1)
    valid_vm_ip "$ip" || ip=$([ -f "$static_conf" ] && grep '^IP=' "$static_conf" | head -1 | cut -d= -f2- | sed 's/^"//;s/"$//')
    [ "$agent" = agent ] && ! valid_vm_ip "$ip" && ip=$(virsh domifaddr --source agent -- "$vm_name" 2>/dev/null | awk '/ipv4/ { print $4 }' | cut -d/ -f1 | head -1)
    valid_vm_ip "$ip" || ip=""
    [ -z "$ip" ] && [ "$attempts" -gt 1 ] && sleep 2
    count=$((count + 1))
  done

  if [ -z "$ip" ]; then
    echo "N/A"
    return 1
  fi
  echo "$ip"
}

# For rules, deletes and root SSH: never what the guest reports about itself.
get_vm_ip_trusted() { get_vm_ip "$1" "${2:-1}" host; }

get_vm_mac() {
  local vm_name="$1"
  local network_name="${NETWORK_NAME:-datacenter-net}"
  vm_network_macs "$vm_name" "$network_name" | head -1
}

# The exact Source column: a substring also hits the Type column ("network") and other networks.
vm_network_macs() {
  virsh domiflist -- "$1" 2>/dev/null | awk -v n="$2" '$3 == n { print $5 }'
}

# Reads "<tap> <mac>" for each NIC of the saved config and prints the name its next start will use.
nic_taps() {
  awk -v b="dc$(md5sum <<<"$1" | cut -c1-10)" '
    { t[NR] = $1; m[NR] = $2
      ok = $1 ~ /^[A-Za-z0-9_-]+$/ && length($1) <= 15 && $1 != "-" && $1 !~ /^(vnet|macvtap|macvlan)/
      if ($1 ~ /^dc[0-9a-f]+$/ && length($1) >= 13 && index($1, b) != 1) ok = 0
      if (ok && !used[$1]++) keep[NR] = 1 }
    END { for (i = 1; i <= NR; i++) { if (!(i in keep)) { while ((b (n + 0)) in used) n++; t[i] = b (n + 0); used[t[i]] = 1 }; print t[i], m[i] } }'
}

# "saved <tap> <mac>" for each NIC's next start, then "live <tap> <mac>" while the VM runs.
vm_nics() {
  virsh domiflist --inactive -- "$1" 2>/dev/null | awk -v n="$2" '$3 == n { print $1, $5 }' | nic_taps "$1" | sed 's/^/saved /'
  virsh domiflist -- "$1" 2>/dev/null | awk -v n="$2" '$3 == n && $1 != "-" { print "live", $1, $5 }'
}

get_vm_disk_path() {
  local vm_name="$1"
  local disk_path=""
  # Disks only: an attached ISO is never "the VM's disk" to back up or delete.
  disk_path=$(virsh domblklist "$vm_name" --details 2>/dev/null | awk '$2 == "disk" { sub(/^ *[^ ]+ +[^ ]+ +[^ ]+ +/, ""); print; exit }')
  echo "$disk_path"
}

vm_login() {
  local login
  login=$(registry_get "$1" user)
  # Without cloud-init (an ISO install) dcvm can't know the user; get_vm_username would guess "admin".
  [ -n "$login" ] || [ ! -f "${DATACENTER_BASE:-/srv/datacenter}/vms/$1/cloud-init/user-data" ] || login=$(get_vm_username "$1")
  echo "$login"
}

get_vm_username() {
  local vm_name="$1"
  local base="${DATACENTER_BASE:-/srv/datacenter}"
  local user_data="${base}/vms/${vm_name}/cloud-init/user-data"
  local username=""

  if [[ "$vm_name" =~ ^[a-zA-Z0-9_-]+$ ]] && [ -f "$user_data" ]; then
    username=$(awk '
      /^users:/ { in_users = 1; next }
      in_users && /^[^[:space:]#]/ { in_users = 0 }
      in_users && /^[[:space:]]*-[[:space:]]*name:[[:space:]]*/ {
        sub(/^[[:space:]]*-[[:space:]]*name:[[:space:]]*/, "")
        sub(/[[:space:]#].*$/, "")
        gsub(/"/, "")
        print
        exit
      }
    ' "$user_data")
    if [ -z "$username" ]; then
      username=$(awk '
        /^[[:space:]]*VM_USERNAME="/ {
          sub(/^[[:space:]]*VM_USERNAME="/, "")
          sub(/".*$/, "")
          print
          exit
        }
      ' "$user_data")
    fi
  fi

  if [[ ! "$username" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]]; then
    username="admin"
  fi
  echo "$username"
}

read_password() {
  local prompt="$1"
  local var_name="$2"
  local password=""
  echo -n "$prompt"
  IFS= read -rs password || no_input
  echo
  printf -v "$var_name" '%s' "$password"
}

generate_password_hash() {
  local password="$1"
  local salt=${2:-$(openssl rand -base64 16 | tr -d "=+/" | cut -c1-16)}
  printf '%s\n' "$password" | openssl passwd -6 -salt "$salt" -stdin
}

file_bytes() { stat -c %s "$1" 2>/dev/null || echo 0; }

format_bytes() {
  awk -v b="${1:-0}" 'BEGIN {
    split("B KB MB GB TB", u); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf (b < 10 && b != int(b) ? "%.1f %s\n" : "%.0f %s\n"), b, u[i]
  }'
}

create_dir_safe() {
  local dir_path="$1"
  local permissions="${2:-755}"
  if [ ! -d "$dir_path" ]; then
    if ! mkdir -p "$dir_path"; then
      print_error "Failed to create directory: $dir_path"
      return 1
    fi
    chmod "$permissions" "$dir_path"
  fi
  return 0
}

confirm_action() {
  local default="${2:-n}" answer
  read -r -p "  $1 ($([ "$default" = y ] && echo Y/n || echo y/N)): " answer || {
    no_answer_in_time $?
    answer=n
  }
  [[ "${answer:-$default}" =~ ^[Yy] ]] && return 0
  echo "  Cancelled."
  return 1
}

get_host_info() {
  HOST_MEMORY_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
  HOST_MEMORY_MB=$((HOST_MEMORY_KB / 1024))
  HOST_CPUS=$(nproc)
  HOST_CPU_MODEL=$(grep "model name" /proc/cpuinfo | head -1 | cut -d: -f2 | sed 's/^ *//')
  MAX_VM_MEMORY=$((HOST_MEMORY_MB * 75 / 100))
  MAX_VM_CPUS=$((HOST_CPUS - 1))
  if [ $MAX_VM_CPUS -lt 1 ]; then
    MAX_VM_CPUS=1
  fi
}

check_port_connectivity() {
  local ip="$1"
  local port="$2"
  timeout 3 bash -c "</dev/tcp/$ip/$port" 2>/dev/null
}

# Check a host-port forward: the DNAT and FORWARD rules setup_vm_forwarding
# adds must both exist, and the VM must answer on the target port. Probing
# 127.0.0.1:<host_port> from the host is not enough: locally generated packets
# skip PREROUTING, so that probe
# fails even when forwarding works for other machines.
check_port_forward() {
  local host_port="$1"
  local vm_ip="$2"
  local vm_port="$3"
  iptables -w -t nat -C PREROUTING ! -i "${BRIDGE_NAME:-virbr-dc}" -p tcp -m addrtype --dst-type LOCAL --dport "$host_port" -j DNAT --to-destination "$vm_ip:$vm_port" 2>/dev/null || return 1
  iptables -w -C FORWARD -p tcp -d "$vm_ip" --dport "$vm_port" -m conntrack --ctstate DNAT -j ACCEPT 2>/dev/null || return 1
  ! libvirt_nft_rejects_forwards && check_port_connectivity "$vm_ip" "$vm_port"
}

# libvirt's nftables backend (no firewall_backend = "iptables", or reset by an upgrade) rejects every forwarded connection to the bridge.
libvirt_nft_rejects_forwards() {
  command_exists nft && nft list table ip libvirt_network 2>/dev/null | grep -qF "\"${BRIDGE_NAME:-virbr-dc}\""
}

# libvirt's nftables backend rejects forwarded connections no iptables rule can accept.
use_iptables_backend() {
  local conf="${1:-/etc/libvirt/network.conf}" set='^[[:space:]]*firewall_backend[[:space:]]*='
  command -v iptables >/dev/null 2>&1 && [ -f "$conf" ] && grep -q 'firewall_backend' "$conf" || return 1
  grep -qE "${set}[[:space:]]*\"iptables\"" "$conf" && return 1
  # keep: a backend the admin set stays; doctor reports libvirt filtering with nftables.
  [ "${2:-}" != keep ] || ! grep -qE "$set" "$conf" || return 1
  sed -i -E "/$set/d" "$conf"
  echo 'firewall_backend = "iptables"' >>"$conf"
}

# Name characters only: a name becomes a path, and "../" would leave the folder.
# virsh reads a domain argument as an ID, then a UUID (32 hex digits, dashes anywhere), before a name, even after --.
safe_vm_name() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ && ! "$1" =~ ^[0-9]+$ && ! "${1//-/}" =~ ^[0-9A-Fa-f]{32}$ ]]; }
id_like_name() { [[ "$1" =~ ^[0-9]+$ || "${1//-/}" =~ ^[0-9A-Fa-f]{32}$ ]]; }
registry_file() { safe_vm_name "$1" && echo "${DCVM_STATE_DIR:-/var/lib/dcvm}/vms/$1"; }
registry_get() { sed -n "s/^$2=//p" "$(registry_file "$1")" 2>/dev/null | head -1; }
registry_remove() {
  local f
  f=$(registry_file "$1") && rm -f "$f"
}

registry_set() {
  local vm="$1" file tmp kv
  shift
  file=$(registry_file "$vm") || return 1
  mkdir -p -m 700 "${file%/*}" || return 1
  tmp="$file.tmp.$$"
  {
    [ -f "$file" ] && grep -v -E "^($(printf '%s\n' "$@" | cut -d= -f1 | paste -sd'|'))=" "$file"
    for kv in "$@"; do printf '%s\n' "${kv//$'\n'/ }"; done
  } >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$file"
}

caller_uid() { echo "${DCVM_CALLER_UID:-$(id -u)}"; }
caller_user() { echo "${DCVM_CALLER_USER:-$(id -un)}"; }
caller_role() { echo "${DCVM_CALLER_ROLE:-root}"; }
vm_owner_uid() {
  local o
  o=$(registry_get "$1" owner_uid)
  echo "${o:-0}"
}
vm_visible() { [ "$(caller_role)" != user ] || [ "$(vm_owner_uid "$1")" = "$(caller_uid)" ]; }

read_dcvm_secrets() {
  local line
  [[ "${DCVM_SECRETS_FD:-}" =~ ^[0-9]+$ ]] || return 0
  while IFS= read -r line <&"$DCVM_SECRETS_FD"; do
    case "$line" in
    password=*) DCVM_SECRET_PASSWORD=${line#*=} ;;
    root_password=*) DCVM_SECRET_ROOT_PASSWORD=${line#*=} ;;
    tailscale_authkey=*) DCVM_SECRET_TAILSCALE_AUTHKEY=${line#*=} ;;
    esac
  done
  exec {DCVM_SECRETS_FD}<&-
  unset DCVM_SECRETS_FD
}

# The server passes a user's limits; prompts and backups can ask for more than it charged. Usage is re-read
# and the charge recorded under the server's global lock, so concurrent requests can't overrun the limits.
within_quota() {
  [ -n "${DCVM_QUOTA_LIMITS:-}" ] || return 0
  local cpus="$1" mem="$2" disk="$3" vm="$4" c m d uc um ud oc om od hm lockfd rc=0 files ceil="${DCVM_MEMORY_CEILING_MB:-}"
  local locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks}
  read -r c m d <<<"$DCVM_QUOTA_LIMITS"
  if [[ ! "$cpus $mem $disk $c $m $d" =~ ^[0-9]+( [0-9]+){5}$ ]] || [[ ! "$ceil" =~ ^[0-9]*$ ]] || [ -z "$vm" ]; then
    print_error "Could not check your quota"
    return 1
  fi
  # A leading zero would make bash read octal: "08" is an error, "01000" is 512.
  cpus=$((10#$cpus)) mem=$((10#$mem)) disk=$((10#$disk))
  if ! { mkdir -p "$locks" && exec {lockfd}>>"$locks/global" && flock -w 30 "$lockfd"; }; then
    print_error "Another command holds dcvm's quota lock; try again in a moment" busy
    return "$(error_status busy)"
  fi
  files=("$(dirname "$(registry_file x)")"/*)
  # getline skips a record removed meanwhile (and a .tmp is never opened): awk's own open would fail and print its name.
  read -r uc um ud oc om od hm < <(awk -v uid="$(caller_uid)" -v vm="$vm" '
    BEGIN {
      for (i = 1; i < ARGC; i++) {
        n = ARGV[i]; sub(/.*\//, "", n)
        if (n ~ /\./) continue
        while ((getline line < ARGV[i]) > 0) { k = index(line, "="); if (k) v[n, substr(line, 1, k - 1)] = substr(line, k + 1); seen[n] = 1 }
        close(ARGV[i])
      }
      for (n in seen) if (n != vm) { h += v[n, "memory_mb"]; if (v[n, "owner_uid"] == uid) { c += v[n, "cpus"]; m += v[n, "memory_mb"]; d += v[n, "disk_gb"] } }
      print c + 0, m + 0, d + 0, v[vm, "cpus"] + 0, v[vm, "memory_mb"] + 0, v[vm, "disk_gb"] + 0, h + 0
    }' "${files[@]}")
  # Usage that can't be read must refuse: empty values would count as nothing used.
  if [[ ! "$uc $um $ud $oc $om $od $hm" =~ ^[0-9]+( [0-9]+){6}$ ]]; then
    print_error "Could not read your VMs' usage; try again"
    rc=1
  elif [ -n "$ceil" ] && ((hm + mem > 10#$ceil)); then
    print_error "The host has no memory left for this: its VMs have $hm MB + $mem MB > $((10#$ceil)) MB, as it keeps a reserve (reserve_memory_mb); ask an admin" quota-exceeded
    rc=$(error_status quota-exceeded)
  elif ((uc + cpus > c || um + mem > m || ud + disk > d)); then
    print_error "Over your quota: this VM needs $cpus vCPU, $mem MB, $disk GB; you have $((c - uc)) vCPU, $((m - um)) MB, $((d - ud)) GB left" quota-exceeded
    rc=$(error_status quota-exceeded)
  else
    QUOTA_PREV=("cpus=$oc" "memory_mb=$om" "disk_gb=$od")
    # The larger of the old and new size stays charged until the operation records its real one.
    registry_set "$vm" "cpus=$((cpus > oc ? cpus : oc))" "memory_mb=$((mem > om ? mem : om))" "disk_gb=$((disk > od ? disk : od))" || rc=1
  fi
  exec {lockfd}>&-
  return $rc
}

lock_vm_name() {
  [[ " ${DCVM_VM_LOCKS:-} " != *" $1 "* ]] || return 0
  local locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks}
  [ -z "${VM_LOCK_FD:-}" ] || exec {VM_LOCK_FD}>&-
  if mkdir -p -m 700 "$locks" && exec {VM_LOCK_FD}>>"$locks/vm-$1" && flock -w "${2:-30}" "$VM_LOCK_FD"; then
    return 0
  fi
  print_error "Another operation on $1 is still running; try again in a moment" busy
  return "$(error_status busy)"
}

# A failed in-place restore keeps the VM it had, so its old charge comes back.
quota_release() { [ -z "${QUOTA_PREV+x}" ] || registry_set "$1" "${QUOTA_PREV[@]}"; }

# Another VM's lease, DHCP reservation or static record: forwarding to it would reach that VM.
ip_held_by_other_vm() {
  local ip="$1" vm="$2" mac f
  mac=$(get_vm_mac "$vm" 2>/dev/null)
  virsh net-dhcp-leases "${NETWORK_NAME:-datacenter-net}" 2>/dev/null |
    awk -v ip="$ip/" -v mac="${mac,,}" 'index($5, ip) == 1 && tolower($3) != mac { f = 1 } END { exit !f }' && return 0
  virsh net-dumpxml --inactive -- "${NETWORK_NAME:-datacenter-net}" 2>/dev/null |
    awk -v ip="ip='$ip'" -v mac="mac='${mac,,}'" '/<host / && index($0, ip) && !index(tolower($0), mac) { f = 1 } END { exit !f }' && return 0
  for f in "${DATACENTER_BASE:-/srv/datacenter}"/config/network/*.conf; do
    [ -f "$f" ] && [ "${f##*/}" != "$vm.conf" ] && grep -qE "^IP=\"?${ip//./\\.}\"?$" "$f" && return 0
  done
  return 1
}

# Fixed UUIDs: libvirt refuses a filter redefined under its name with a new one.
# ESTABLISHED is outbound only: ebiptables drops a VM's replies without it, and an inbound one kept sessions that slipped in.
# dcvm-shared passes frames to the VM's own MAC and broadcasts for dcvm's nftables tables to judge, so a share redefines no filter in use.
# --retry only from setup_vm_isolation: a user's create would crash libvirtd again on each retry.
define_vm_filters() {
  local t f rc=0 tries=0
  [ "${1:-}" != --retry ] || tries=3
  t=$(mktemp -d) || return 1
  awk -v d="$t" '/^<filter /{ n++ } n { print > (d "/" n ".xml") }' <<'XML'
<filter name='dcvm-new' chain='root'>
  <uuid>92a85f3f-b855-4316-9ed1-9e87301795d1</uuid>
  <rule action='drop' direction='inout' priority='1000'/>
</filter>
<filter name='dcvm-hairpin' chain='ipv4-dcvm' priority='-680'>
  <uuid>87ed911c-4ecf-40a5-9fff-cd6a3cedb150</uuid>
  <rule action='return' direction='out' priority='100'>
    <ip dstipaddr='$DHCPSERVER'/>
  </rule>
  <rule action='drop' direction='out' priority='200'>
    <ip dstmacaddr='$DCVM_GW_MAC' dstipaddr='$DCVM_SUBNET' dstipmask='24'/>
  </rule>
</filter>
<filter name='dcvm-mac' chain='mac-dcvm' priority='-790'>
  <uuid>b8cff931-550b-44b3-8889-c90746d15703</uuid>
  <rule action='return' direction='in' priority='100'>
    <mac dstmacaddr='$MAC'/>
  </rule>
  <rule action='return' direction='in' priority='200'>
    <mac dstmacaddr='ff:ff:ff:ff:ff:ff'/>
  </rule>
  <rule action='return' direction='in' priority='210'>
    <mac dstmacaddr='01:00:5e:00:00:00' dstmacmask='ff:ff:ff:80:00:00'/>
  </rule>
  <rule action='return' direction='in' priority='220'>
    <mac dstmacaddr='33:33:00:00:00:00' dstmacmask='ff:ff:00:00:00:00'/>
  </rule>
  <rule action='drop' direction='in' priority='1000'/>
</filter>
<filter name='dcvm-base' chain='root'>
  <uuid>e05d2736-511b-43ba-86a3-3523ccff23a2</uuid>
  <filterref filter='clean-traffic'/>
  <filterref filter='dcvm-hairpin'/>
  <filterref filter='dcvm-mac'/>
</filter>
<filter name='dcvm-shared' chain='root'>
  <uuid>36048cab-6aa0-409c-801e-c413b7852927</uuid>
  <filterref filter='dcvm-base'/>
</filter>
XML
  for f in "$t"/*.xml; do
    nwfilter_retry "$tries" nwfilter-define "$f" || rc=1
  done
  rm -rf "$t"
  return $rc
}

# Changing or undefining a filter in use rebuilds every port, and libvirtd segfaults on a port whose learned address list once held two leases.
nwfilter_retry() {
  local n=0 tries=$1 err
  shift
  until err=$(LC_ALL=C virsh "$@" 2>&1 >/dev/null); do
    [ "$n" -lt "$tries" ] && grep -qE 'End of file while reading data|Cannot recv data|Disconnected from|failed to connect to the hypervisor' <<<"$err" &&
      wait_for_libvirt "$(nwfilter_call_limit)" || return 1
    n=$((n + 1))
  done
}

# Shared VMs' MACs from refresh_vm_filters' table on stdin, without one that VMs of two owners carry.
shared_macs() {
  awk '!seen[$4, $2]++ { n[$4]++ } $3 == 1 { s[$4] = 1 } END { for (m in s) if (n[m] == 1) print m }' | grep -xE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | sort
}

DCVM_LIMITS_CONF=/etc/dcvm/limits.conf

# The server's limits_for for one key: a user's own line wins over the global one wherever either stands; a value other than yes or no counts as no.
user_limit() {
  local re def
  case "$2" in
  lan | nfs) re='^(yes|no)$' def=yes ;;
  *) return 1 ;;
  esac
  if [ ! -r "$DCVM_LIMITS_CONF" ]; then
    echo "$def"
    return 0
  fi
  awk -v g="$2" -v u="${1:+user.$1.$2}" -v re="$re" -v def="$def" '
    { sub(/#.*/, ""); i = index($0, "="); if (!i) next
      k = substr($0, 1, i - 1); v = substr($0, i + 1)
      gsub(/^[ \t\r\f\v]+|[ \t\r\f\v]+$/, "", k); gsub(/^[ \t\r\f\v]+|[ \t\r\f\v]+$/, "", v)
      if (v !~ re) v = "no"
      if (k == g) gv = v; else if (u != "" && k == u) uv = v }
    END { print (uv != "" ? uv : gv != "" ? gv : def) }' "$DCVM_LIMITS_CONF"
}

# "<lan> <nfs>", 1 open or 0 closed: root's and admins' VMs are open, a user's follow limits.conf; an owner getent can't name (userdel, sssd down) follows the global keys alone, as an update must not close it.
owner_net_policy() {
  local name=""
  if [ "$1" = 0 ]; then
    echo "1 1"
    return
  fi
  [[ "$1" =~ ^[0-9]+$ ]] && name=$(getent passwd "$1" 2>/dev/null | cut -d: -f1)
  if [ -n "$name" ] && id -nG "$name" 2>/dev/null | tr ' ' '\n' | grep -qx "$DCVM_ADMIN_GROUP"; then
    echo "1 1"
  else
    echo "$([ "$(user_limit "$name" lan)" = yes ] && echo 1 || echo 0) $([ "$(user_limit "$name" nfs)" = yes ] && echo 1 || echo 0)"
  fi
}

# IPv4 only, as the server checks --egress: at most 32 entries, no leading zeros (Python 3.8's ipaddress takes 010.), no host bits, no /0; collapsed and sorted.
egress_normalize() {
  case "$1" in
  open | none)
    echo "$1"
    return 0
    ;;
  esac
  python3 -I -S -c '
import ipaddress, re, sys
items = sys.argv[1].split(",")
o = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
if not 1 <= len(items) <= 32 or not all(re.fullmatch(o + r"(\." + o + "){3}(/(3[0-2]|[12]?[0-9]))?", i) for i in items):
    sys.exit(1)
try:
    nets = [ipaddress.IPv4Network(i) for i in items]
except ValueError:
    sys.exit(1)
nets = list(ipaddress.collapse_addresses(nets))
if any(n.prefixlen == 0 for n in nets):
    sys.exit(1)
print(",".join(str(n) for n in nets))
' "$1"
}

# No record is open; a record egress_normalize refuses is none.
vm_egress_policy() {
  local e
  e=$(registry_get "$1" egress)
  egress_normalize "${e:-open}" 2>/dev/null || echo none
}

egress_text() {
  case "$1" in
  open) echo "open: it may connect anywhere" ;;
  none) echo "none: nothing past this host" ;;
  *) echo "past this host only to $1" ;;
  esac
}

# The server's egress_within, on normalized values: open caps nothing, none fits any cap, and each CIDR must lie inside one of the cap's.
egress_within() {
  case "$2:$1" in
  open:* | *:none) return 0 ;;
  none:* | *:open) return 1 ;;
  esac
  python3 -I -S -c '
import ipaddress, sys
caps = [ipaddress.IPv4Network(c) for c in sys.argv[2].split(",")]
sys.exit(0 if all(any(ipaddress.IPv4Network(v).subnet_of(c) for c in caps) for v in sys.argv[1].split(",")) else 1)
' "$1" "$2" 2>/dev/null
}

# "<set or rule> <mac>" for each MAC in the lan/nfs/egress sets and CIDR rules of the ruleset on stdin, for doctor to compare.
nft_policy_pairs() {
  awk '/^add element inet dcvm (host_open|nfs_ok|egress_open) \{/ { s = $5; sub(/^[^{]*\{ */, ""); sub(/ *\}$/, ""); n = split($0, m, / *, */); for (i = 1; i <= n; i++) print s, m[i] }
    /^add rule inet dcvm from_vm ether saddr [0-9a-f:]+ ip daddr / { r = $0; sub(/.* ip daddr /, "", r); gsub(/ /, "", r); print r, $8 }' | sort -u
}

# The owner policy for VM-to-VM traffic, for users' VMs to the host, private networks and NFS (lan, nfs), and each VM's egress, in tables libvirt never rewrites; nwfilter keeps the address and ARP checks.
vm_isolation_ruleset() {
  local b="${BRIDGE_NAME:-virbr-dc}" s="${NETWORK_SUBNET:-10.10.10}" table shared peers vmmac mac lan nfs eg rest open="" nfsok="" eopen="" cidrs=""
  local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' c priv='{ 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 }'
  local -A closed=() nonfs=() known=() egress=()
  local rows sets chaddr known_ip
  c="$o(\.$o){3}/([1-9]|[12][0-9]|3[0-2])"
  # grep, not awk: mawk 1.3.3 (Ubuntu 20.04) has no {n}; a row that is not a MAC must never reach nft.
  table=$(grep -xE '[^ ]+ [^ ]+ [01] ([0-9a-f]{2}:){5}[0-9a-f]{2}')
  shared=$(shared_macs <<<"$table" | paste -sd, -)
  # Positive sets: a MAC the batch doesn't know, or one any closed VM carries, gets only DHCP, DNS and ping to the host.
  while read -r mac lan nfs eg rest; do
    [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || continue
    [[ "$lan$nfs" =~ ^[01][01]$ && -z "$rest" ]] || lan=0 nfs=0 eg=none
    [[ "$eg" =~ ^(open|none|$c(,$c){0,31})$ ]] || eg=none
    known[$mac]=1
    [ "$lan" = 1 ] || closed[$mac]=1
    [ "$nfs" = 1 ] || nonfs[$mac]=1
    # A MAC that VMs with different egress carry gets none.
    [ "${egress[$mac]:-$eg}" = "$eg" ] && egress[$mac]=$eg || egress[$mac]=none
  done <<<"${2:-}"
  for mac in $(printf '%s\n' "${!known[@]}" | sort); do
    [ -n "${closed[$mac]:-}" ] || open+="${open:+, }$mac"
    [ -n "${nonfs[$mac]:-}" ] || nfsok+="${nfsok:+, }$mac"
    case "${egress[$mac]}" in
    open) eopen+="${eopen:+, }$mac" ;;
    none) ;;
    *) cidrs+="${cidrs:+$'\n'}add rule inet dcvm from_vm ether saddr $mac ip daddr { ${egress[$mac]//,/, } } accept" ;;
    esac
  done
  # ponytail: pairs grow n² per owner; a MAC→owner map if hosts carry hundreds of VMs
  peers=$(awk '!seen[$4, $2]++ { n[$4]++; o[$4] = $2 } END { for (a in o) for (c in o) if (a != c && n[a] == 1 && n[c] == 1 && o[a] == o[c]) print a " . " c }' <<<"$table" | sort | paste -sd, -)
  # Keyed by the asking shared VM and only for other owners' private VMs: its requests to its owner's VMs stay broadcast, which their filters pass, so an entry gone stale can't keep it from them; an address two MACs claim and a MAC two owners carry stay out.
  vmmac=$({
    printf '%s\n' "$table"
    grep -xE "([0-9a-f]{2}:){5}[0-9a-f]{2} $o(\.$o){3}" <<<"${3:-}" | sed 's/^/= /'
  } | awk -v p="$s." 'NF == 4 { if (!seen[$4, $2]++) n[$4]++; o[$4] = $2; if ($3 == 1) sh[$4] = 1; next }
    $1 == "=" && ($2 in n) && index($3, p) == 1 && substr($3, length(p) + 1) + 0 >= 2 && substr($3, length(p) + 1) + 0 <= 254 && !got[$2, $3]++ { c[$3]++; m[$3] = $2 }
    END { for (ip in c) if (c[ip] == 1 && n[m[ip]] == 1 && !(m[ip] in sh)) for (a in sh) if (n[a] == 1 && o[a] != o[m[ip]]) print a " . " ip " : " m[ip] }' | sort | paste -sd, -)
  known_ip=$({
    printf '%s\n' "$table"
    grep -xE "([0-9a-f]{2}:){5}[0-9a-f]{2} $o(\.$o){3}" <<<"${3:-}" | sort -u | sed 's/^/= /'
  } |
    awk 'NF == 4 { k[$4] = 1; next } $1 == "=" && ($2 in k) { c[$3]++; m[$3] = $2 } END { for (i in c) if (c[i] == 1) print m[i], i }' | sort)
  # A port name or a MAC that VMs of two owners carry gets no peers.
  rows=$(grep -xE '[0-9]+ [01] ([0-9a-f]{2}:){5}[0-9a-f]{2} [A-Za-z0-9_-]{1,15}' <<<"${4:-}" | sort -u)
  sets=$(awk 'NF == 4 { if (!po[$4, $1]++) pn[$4]++; if (!mo[$3, $1]++) mn[$3]++; n++; o[n] = $1; s[n] = $2; m[n] = $3; p[n] = $4 }
    END { for (i = 1; i <= n; i++) {
        print "ports \"" p[i] "\""; print "port_mac \"" p[i] "\" . " m[i]
        if (pn[p[i]] > 1) continue
        if (s[i]) print "shared_ports \"" p[i] "\""
        for (j = 1; j <= n; j++) if (o[j] == o[i] && mn[m[j]] == 1) print "peer_ports " m[j] " . \"" p[i] "\"" } }' <<<"$rows" | sort -u)
  chaddr=$(awk 'NF == 4 && !s[$4]++ { h = $4; gsub(/:/, "", h); print "add rule inet dcvm to_host ether saddr " $4 " udp dport 67 @th,288,48 != 0x" h " counter drop" }' <<<"$table")
  # dnsmasq's DHCP replies are the host's own output; a VM's offer, even to its peer or a shared VM, could hand that VM another gateway.
  # refresh_vm_filters puts a port in cut while libvirt swaps its filter, so a reload must not empty it.
  # TCP gets a reset: the kernel rate-limits ICMP errors and some guests' TCP ignores them, retrying for a second or more.
  # dcvm-shared lets unicast ARP to a VM's own MAC through: arp_vm judges it, returning so later rules still apply.
  # A shared VM's broadcast request for another owner's VM goes as unicast to that VM alone, which its filter lets through for arp_vm; a pair missing from vm_mac ends the rule, leaving the broadcast to the filters, which pass it to the shared VM's owner's VMs only.
  # pkttype other, as a real unicast between VMs carries: a promiscuous bridge passes it up, and the host's ARP then ignores it.
  # ct direction, not ct state: a flow the VM opened stays original, so a policy just closed stops its next packet; conntrack's loose pickup can't make a forged one a reply.
  cat <<EOF
add table inet dcvm
add chain inet dcvm forward { type filter hook forward priority 0; policy accept; }
add chain inet dcvm input { type filter hook input priority 0; policy accept; }
add chain inet dcvm vm_to_vm
add chain inet dcvm from_vm
add chain inet dcvm to_host
add set inet dcvm shared { type ether_addr; }
add set inet dcvm peers { type ether_addr . ether_addr; }
add set inet dcvm host_open { type ether_addr; }
add set inet dcvm nfs_ok { type ether_addr; }
add set inet dcvm egress_open { type ether_addr; }
flush chain inet dcvm forward
flush chain inet dcvm input
flush chain inet dcvm vm_to_vm
flush chain inet dcvm from_vm
flush chain inet dcvm to_host
flush set inet dcvm shared
flush set inet dcvm peers
flush set inet dcvm host_open
flush set inet dcvm nfs_ok
flush set inet dcvm egress_open
add rule inet dcvm forward iifname "$b" oifname "$b" jump vm_to_vm
add rule inet dcvm forward iifname "$b" oifname != "$b" jump from_vm
add rule inet dcvm input iifname "$b" jump to_host
add rule inet dcvm vm_to_vm ip saddr $s.1 drop
add rule inet dcvm vm_to_vm udp sport 67 drop
add rule inet dcvm vm_to_vm ct state established ct direction reply ether saddr @shared accept
add rule inet dcvm vm_to_vm ether daddr @shared accept
add rule inet dcvm vm_to_vm ether saddr . ether daddr @peers accept
add rule inet dcvm vm_to_vm ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 ip daddr { 224.0.0.0/4, 255.255.255.255, $s.255 } accept
add rule inet dcvm vm_to_vm counter drop
add rule inet dcvm from_vm ct direction reply accept
add rule inet dcvm from_vm ether saddr != @host_open ip daddr $priv meta l4proto tcp counter reject with tcp reset
add rule inet dcvm from_vm ether saddr != @host_open ip daddr $priv counter reject with icmpx type admin-prohibited
add rule inet dcvm from_vm ether saddr @egress_open accept
$cidrs
add rule inet dcvm from_vm meta l4proto tcp counter reject with tcp reset
add rule inet dcvm from_vm counter reject with icmpx type admin-prohibited
add rule inet dcvm to_host ether saddr != @nfs_ok tcp dport { 111, 2049 } counter reject with tcp reset
add rule inet dcvm to_host ether saddr != @nfs_ok udp dport { 111, 2049 } counter reject with icmpx type admin-prohibited
add rule inet dcvm to_host udp dport 67 @th,72,16 != 0x0106 counter drop
$chaddr
add rule inet dcvm to_host ct direction reply accept
add rule inet dcvm to_host ct state related accept
add rule inet dcvm to_host udp dport 67 accept
add rule inet dcvm to_host ip daddr $s.1 udp dport 53 accept
add rule inet dcvm to_host ip daddr $s.1 tcp dport 53 accept
add rule inet dcvm to_host ip daddr $s.1 icmp type echo-request accept
add rule inet dcvm to_host ether saddr @nfs_ok ip daddr $s.1 tcp dport 2049 accept
add rule inet dcvm to_host ether saddr @host_open accept
add rule inet dcvm to_host meta l4proto tcp counter reject with tcp reset
add rule inet dcvm to_host counter reject with icmpx type admin-prohibited
add table bridge dcvm
add set bridge dcvm cut { type ifname; }
add set bridge dcvm hold { type ifname; }
add set bridge dcvm hold_ip { type ifname . ipv4_addr; }
add set bridge dcvm ports { type ifname; }
add set bridge dcvm port_mac { type ifname . ether_addr; }
add set bridge dcvm known_ip { type ipv4_addr; }
add set bridge dcvm mac_ip { type ether_addr . ipv4_addr; }
add set bridge dcvm shared_ports { type ifname; }
add set bridge dcvm peer_ports { type ether_addr . ifname; }
add set bridge dcvm shared { type ether_addr; }
add set bridge dcvm peers { type ether_addr . ether_addr; }
add chain bridge dcvm forward { type filter hook forward priority -200; policy accept; }
add chain bridge dcvm input { type filter hook input priority -200; policy accept; }
add map bridge dcvm vm_mac { type ether_addr . ipv4_addr : ether_addr; }
add chain bridge dcvm prerouting { type filter hook prerouting priority -250; policy accept; }
add chain bridge dcvm arp_vm
add chain bridge dcvm group_vm
flush chain bridge dcvm prerouting
flush chain bridge dcvm forward
flush chain bridge dcvm input
flush chain bridge dcvm arp_vm
flush chain bridge dcvm group_vm
flush set bridge dcvm ports
flush set bridge dcvm port_mac
flush set bridge dcvm known_ip
flush set bridge dcvm mac_ip
flush set bridge dcvm shared_ports
flush set bridge dcvm peer_ports
flush set bridge dcvm shared
flush set bridge dcvm peers
flush map bridge dcvm vm_mac
add rule bridge dcvm prerouting iifname @cut drop
add rule bridge dcvm prerouting meta ibrname "$b" iifname @ports iifname . ether saddr != @port_mac counter drop
add rule bridge dcvm prerouting iifname @ports ether type ip ip saddr @known_ip ether saddr . ip saddr != @mac_ip counter drop
add rule bridge dcvm prerouting iifname @ports ether type arp arp saddr ip @known_ip ether saddr . arp saddr ip != @mac_ip counter drop
add rule bridge dcvm prerouting iifname @hold ether type != { ip, arp } drop
add rule bridge dcvm prerouting iifname @hold ether type arp iifname . arp saddr ether != @port_mac counter drop
add rule bridge dcvm prerouting iifname @hold ether type arp iifname . arp saddr ip != @hold_ip counter drop
add rule bridge dcvm prerouting iifname @hold ether type ip iifname . ip saddr != @hold_ip counter drop
add rule bridge dcvm prerouting iifname @hold ether daddr $1 ip daddr $s.0/24 ip daddr != $s.1 counter drop
add rule bridge dcvm prerouting meta ibrname "$b" ether saddr @shared ether daddr ff:ff:ff:ff:ff:ff ether type arp arp operation request ether daddr set ether saddr . arp daddr ip map @vm_mac meta pkttype set other
add rule bridge dcvm forward iifname @cut drop
add rule bridge dcvm forward oifname @cut drop
add rule bridge dcvm input iifname @cut drop
add rule bridge dcvm forward meta ibrname "$b" meta obrname "$b" ether saddr $1 drop
add rule bridge dcvm forward meta ibrname "$b" meta obrname "$b" ether type arp arp saddr ip $s.1 drop
add rule bridge dcvm forward oifname @hold ether daddr & 01:00:00:00:00:00 == 00:00:00:00:00:00 oifname . ether daddr != @port_mac counter drop
add rule bridge dcvm forward meta ibrname "$b" meta obrname "$b" ether type != { ip, arp } counter drop
add rule bridge dcvm forward meta ibrname "$b" meta obrname "$b" ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 jump group_vm
add rule bridge dcvm forward meta ibrname "$b" meta obrname "$b" ether daddr & 01:00:00:00:00:00 == 00:00:00:00:00:00 jump arp_vm
add rule bridge dcvm group_vm oifname @shared_ports return
add rule bridge dcvm group_vm ether saddr . oifname @peer_ports return
add rule bridge dcvm group_vm counter drop
add rule bridge dcvm arp_vm ether saddr @shared return
add rule bridge dcvm arp_vm ether daddr @shared return
add rule bridge dcvm arp_vm ether saddr . ether daddr @peers return
add rule bridge dcvm arp_vm counter drop
EOF
  [ -z "$shared" ] || printf 'add element %s dcvm shared { %s }\n' inet "$shared" bridge "$shared"
  [ -z "$peers" ] || printf 'add element %s dcvm peers { %s }\n' inet "$peers" bridge "$peers"
  [ -z "$vmmac" ] || echo "add element bridge dcvm vm_mac { ${vmmac//,/, } }"
  [ -z "$open" ] || echo "add element inet dcvm host_open { $open }"
  [ -z "$nfsok" ] || echo "add element inet dcvm nfs_ok { $nfsok }"
  [ -z "$eopen" ] || echo "add element inet dcvm egress_open { $eopen }"
  if [ -n "$known_ip" ]; then
    echo "add element bridge dcvm known_ip { $(cut -d' ' -f2 <<<"$known_ip" | paste -sd, -) }"
    echo "add element bridge dcvm mac_ip { $(sed 's/ / . /' <<<"$known_ip" | paste -sd, -) }"
  fi
  # One element list per set: nft merges them slowly one by one.
  for c in ports port_mac shared_ports peer_ports; do
    ! grep -q "^$c " <<<"$sets" || echo "add element bridge dcvm $c { $(sed -n "s/^$c //p" <<<"$sets" | paste -sd, -) }"
  done
  # Read back by learn_vm_address and the reaper: an address that is new since this batch needs another.
  { grep -xE "([0-9a-f]{2}:){5}[0-9a-f]{2} $o(\.$o){3}" <<<"${3:-}" || :; } | sort -u | sed 's/^/# address /'
}

# The file always holds what is loaded: boot and nftables.service load it again. nft's errors would show users other users' MACs, so a refused batch stays root-only for doctor.
load_vm_isolation_table() {
  (umask 077 && cat >"$DCVM_ISOLATION_NFT.new") && nft -f "$DCVM_ISOLATION_NFT.new" 2>/dev/null && mv -f "$DCVM_ISOLATION_NFT.new" "$DCVM_ISOLATION_NFT" &&
    rm -f "$DCVM_ISOLATION_NFT.failed" ||
    {
      mv -f "$DCVM_ISOLATION_NFT.new" "$DCVM_ISOLATION_NFT.failed" 2>/dev/null
      return 1
    }
}

# Left behind, the tables drop all traffic between VMs whose MACs they don't know.
remove_isolation_tables() {
  command_exists nft || return 0
  nft delete table inet dcvm 2>/dev/null
  nft delete table bridge dcvm 2>/dev/null
  ! nft list table inet dcvm >/dev/null 2>&1 && ! nft list table bridge dcvm >/dev/null 2>&1
}

nwfilter_pinned() { grep -qE '^[[:space:]]*firewall_backend[[:space:]]*=[[:space:]]*"iptables"' "$DCVM_NWFILTER_CONF" 2>/dev/null; }

# "<family> <name> <port maps with elements>" for each table of libvirt's nwfilter nftables driver.
nwfilter_nft_tables() {
  local f n m c
  nft list tables 2>/dev/null | while read -r _ f n; do
    [[ "$f $n" =~ ^[a-z0-9]+\ libvirt_nwfilter[A-Za-z0-9_]*$ ]] || continue
    c=0
    # Only the per-port verdict maps: libvirt 12.10 keeps elements in its same-ip-set with no port filtered.
    for m in vmap-iif vmap-oif; do
      ! nft list map "$f" "$n" "$m" 2>/dev/null | grep -q 'elements = ' || c=$((c + 1))
    done
    echo "$f $n $c"
  done
}

# libvirt reads nwfilter.conf only when it starts: a daemon from before the pin still owns its tables, filled or not.
nwfilter_daemon_predates_pin() {
  local u pid age
  for u in virtnwfilterd libvirtd; do
    pid=$(systemctl show -P MainPID "$u.service" 2>/dev/null)
    [ "${pid:-0}" != 0 ] && age=$(ps -o etimes= -p "$pid" 2>/dev/null) || continue
    [ "$(($(date +%s) - age))" -ge "$(stat -c %Y "$DCVM_NWFILTER_CONF" 2>/dev/null || echo 0)" ] || return 0
  done
  return 1
}

# libvirt keeps its nftables tables, empty, after it went back to iptables.
remove_stale_nwfilter_tables() {
  local f n used tables
  nwfilter_pinned && tables=$(nwfilter_nft_tables) && [ -n "$tables" ] && ! nwfilter_daemon_predates_pin || return 0
  while read -r f n used; do
    [ "$used" != 0 ] || nft delete table "$f" "$n" 2>/dev/null
  done <<<"$tables"
  return 0
}

DCVM_NET_HOOK=/etc/libvirt/hooks/network
DCVM_BRIDGE_RULE=/etc/udev/rules.d/90-dcvm-bridge.rules
DCVM_BRIDGE_SCRIPT=/etc/dcvm/bridge-netfilter
DCVM_ISOLATION_NFT=/etc/dcvm/isolation.nft
DCVM_NFT_DROPIN=/etc/systemd/system/nftables.service.d/dcvm.conf
DCVM_NWFILTER_CONF=/etc/libvirt/nwfilter.conf
DCVM_NWFILTER_LEASES=/run/libvirt/network/nwfilter.leases
DCVM_NFT_FLUSHED=/run/dcvm/nftables-flushed

# Not a libvirt hook: under SELinux virtnetworkd may not run one, and a hook that fails stops every network.
bridge_rule() {
  cat <<EOF
# dcvm: iptables, and so the VM filters, on ${BRIDGE_NAME:-virbr-dc} only; set each time the bridge is created
ACTION=="add", SUBSYSTEM=="net", KERNEL=="${BRIDGE_NAME:-virbr-dc}", RUN+="/bin/sh $DCVM_BRIDGE_SCRIPT"
EOF
}

# Loading br_netfilter turns iptables on for every bridge, which a FORWARD DROP host (ufw, firewalld) then drops.
bridge_hook_script() {
  cat <<EOF
#!/bin/sh
# dcvm: iptables, and so the VM filters, on ${BRIDGE_NAME:-virbr-dc} only; set each time the bridge is created
if [ ! -d /proc/sys/net/bridge ]; then
  modprobe br_netfilter 2>/dev/null || exit 0
  for k in iptables ip6tables arptables; do echo 0 >/proc/sys/net/bridge/bridge-nf-call-\$k; done 2>/dev/null
  # The host's own sysctl.d settings for them still win.
  for s in /usr/lib/systemd/systemd-sysctl /lib/systemd/systemd-sysctl; do [ -x "\$s" ] && "\$s" --prefix=/net/bridge && break; done 2>/dev/null
fi
# Loaded before the bridge reaches iptables, so its VMs are never filtered without it.
[ ! -f $DCVM_ISOLATION_NFT ] || nft -f $DCVM_ISOLATION_NFT 2>/dev/null
# Only as udev's job: an update runs this too, and must not cut VMs off before its own table is in.
[ "\${ACTION:-}" != add ] || nft list table bridge dcvm >/dev/null 2>&1 || nft -f - 2>/dev/null <<'NFT'
add table bridge dcvm
add chain bridge dcvm forward { type filter hook forward priority -200; policy accept; }
add rule bridge dcvm forward meta ibrname "${BRIDGE_NAME:-virbr-dc}" meta obrname "${BRIDGE_NAME:-virbr-dc}" counter drop
NFT
# Kernels before 8e63c9e6179a send the add event before the bridge's sysfs files exist.
for i in 1 2 3 4 5; do echo 1 >/sys/class/net/${BRIDGE_NAME:-virbr-dc}/bridge/nf_call_iptables && break; sleep 1; done 2>/dev/null
# Link-local frames teach the bridge MACs without passing a filter, a guest's BPDU would steer it, and its IGMP query would take others' multicast.
cd /sys/class/net/${BRIDGE_NAME:-virbr-dc}/bridge 2>/dev/null && { echo 1 >no_linklocal_learn; echo 0 >stp_state; echo 0 >multicast_snooping; } 2>/dev/null
exit 0
EOF
}

# nftables.service starts, reloads and stops with flush ruleset, which also removes dcvm's tables and libvirt's rules.
nft_dropin() {
  # dcvm-boot.service restarts libvirt and waits for its rules before the port forwards; --no-block, as nftables.service's own job is still running; \$\$ is systemd's \$.
  # The mark: a start merges into a dcvm-boot.service run already going, which must then restart libvirt again.
  # dcvm's tables still there: nothing was flushed (Fedora's start), and a request would only wake an idle virtnwfilterd, which applies every VM's filter again.
  local restore="/bin/sh -c 'nft list table inet dcvm >/dev/null 2>&1 && nft list table bridge dcvm >/dev/null 2>&1 && exit 0; nft -f $DCVM_ISOLATION_NFT; [ \"\$\$(systemctl is-system-running)\" = stopping ] || { mkdir -p ${DCVM_NFT_FLUSHED%/*}; touch $DCVM_NFT_FLUSHED; systemctl --no-block start dcvm-boot.service; }'"
  cat <<EOF
# dcvm: load dcvm's VM isolation tables again after nftables.service flushed the ruleset, then bring back libvirt's rules and the port forwards
[Service]
ExecStartPost=-$restore
ExecReload=-$restore
ExecStopPost=-$restore
EOF
}

# udev runs the script as root, so nobody else may be able to change it.
bridge_script_safe() {
  [ -z "$(find "${DCVM_BRIDGE_SCRIPT%/*}" "$DCVM_BRIDGE_SCRIPT" "$DCVM_ISOLATION_NFT" -maxdepth 0 \( -type l -o ! -user root -o -perm /022 \) -print 2>/dev/null)" ]
}

# The filters' iptables rules see VM-to-VM traffic only when the bridge hands it to iptables.
bridge_filtering_on() {
  local d="/sys/class/net/${BRIDGE_NAME:-virbr-dc}/bridge"
  [ -d /proc/sys/net/bridge ] && [ "$(cat "$d/nf_call_iptables" 2>/dev/null)" = 1 ] && [ "$(cat "$d/no_linklocal_learn" 2>/dev/null)" = 1 ] && [ "$(cat "$d/stp_state" 2>/dev/null)" = 0 ] &&
    [ "$(cat "$DCVM_BRIDGE_RULE" 2>/dev/null)" = "$(bridge_rule)" ] && [ "$(cat "$DCVM_BRIDGE_SCRIPT" 2>/dev/null)" = "$(bridge_hook_script)" ] &&
    [ "$(cat "$DCVM_NFT_DROPIN" 2>/dev/null)" = "$(nft_dropin)" ] && bridge_script_safe
}

enable_bridge_filtering() {
  local d="${DCVM_BRIDGE_SCRIPT%/*}"
  [ ! -L "$d" ] && install -d -m 0755 -o root "$d" && rm -f "$DCVM_BRIDGE_SCRIPT" && bridge_hook_script >"$DCVM_BRIDGE_SCRIPT" &&
    chmod 644 "$DCVM_BRIDGE_SCRIPT" && bridge_rule >"$DCVM_BRIDGE_RULE" &&
    install -d -m 0755 "${DCVM_NFT_DROPIN%/*}" && nft_dropin >"$DCVM_NFT_DROPIN" || return 1
  # The next refresh writes it again; udev must not load a file others can change.
  bridge_script_safe || rm -f "$DCVM_ISOLATION_NFT"
  udevadm control --reload 2>/dev/null
  systemctl daemon-reload >/dev/null 2>&1
  # The rule applies from the bridge's next creation on; the bridge is up already.
  sh "$DCVM_BRIDGE_SCRIPT" && bridge_filtering_on
}

# Release candidates of 1.0 set the flag from a libvirt network hook.
remove_rc_net_hook() {
  local f
  for f in "$DCVM_NET_HOOK" "$DCVM_NET_HOOK.d/dcvm"; do
    ! grep -qs '^# dcvm:' "$f" || rm -f "$f"
  done
}

remove_bridge_hook() {
  remove_rc_net_hook
  remove_isolation_tables
  rm -f "$DCVM_BRIDGE_RULE" "$DCVM_BRIDGE_SCRIPT" "$DCVM_ISOLATION_NFT" "$DCVM_ISOLATION_NFT.failed" "$DCVM_NFT_DROPIN"
  rmdir "${DCVM_NFT_DROPIN%/*}" 2>/dev/null
  systemctl daemon-reload >/dev/null 2>&1
  # The host-wide switch still decides when something else turned it on.
  { echo 0 >"/sys/class/net/${BRIDGE_NAME:-virbr-dc}/bridge/nf_call_iptables"; } 2>/dev/null || :
}

# Prints "<relink> <mac> <interface>" for each changed NIC of the domain XML on stdin; relink is 1 when the guest must ask DHCP again.
nic_filter_updates() {
  python3 -I -S -c '
import re, sys, xml.etree.ElementTree as ET
vm, net, gw, gwmac, subnet, ip, table = sys.argv[1:8]
live = sys.argv[8:9] == ["live"]
listed = sys.argv[9:10] not in ([], ["?"])
leased = {}
for line in (sys.argv[9] if len(sys.argv) > 9 else "").splitlines():
    if len(line.split()) == 2:
        leased.setdefault(line.split()[0], set()).add(line.split()[1])
def vm_ip(a):
    h = a[len(subnet) + 1:] if a.startswith(subnet + ".") else ""
    return a if re.fullmatch("[1-9][0-9]{0,2}", h) and 2 <= int(h) <= 254 else ""
rows = [r.split() for r in table.splitlines() if len(r.split()) == 4]
owners = {}
for name, uid, shared, mac in rows:
    owners.setdefault(mac, set()).add(uid)
# A MAC on VMs of two owners would pass both owners filters, so it passes neither.
dup = {m for m, o in owners.items() if len(o) > 1}
mine = [r for r in rows if r[0] == vm]
if not mine:
    sys.exit(0)
uid, shared = mine[0][1], mine[0][2] == "1"
taps = sys.argv[10].split() if len(sys.argv) > 10 else []
closed = sys.argv[11:12] == ["closed"]
doc = ET.fromstring(sys.stdin.read())
count = len([n for n in doc.findall("./devices/interface") if n.get("type") == "network" and n.find("source") is not None and n.find("source").get("network") == net])
taps = taps if len(taps) == count else []
idx = 0
first = True
for nic in doc.findall("./devices/interface"):
    src = nic.find("source")
    if nic.get("type") != "network" or src is None or src.get("network") != net:
        continue
    old = nic.find("filterref")
    mac = (nic.find("mac").get("address") if nic.find("mac") is not None else "").lower()
    ours = old is not None and (old.get("filter") or "").startswith("dcvm-")
    pinned = vm_ip({p.get("name"): p.get("value") or "" for p in old.findall("parameter")}.get("IP", "")) if ours else ""
    lease = vm_ip(next(iter(leased[mac]))) if len(leased.get(mac, ())) == 1 and mac not in dup else ""
    # A pin outliving its lease would let the VM claim an address dnsmasq hands to another VM; only a failed listing keeps it.
    # Also for a live 1.0.0 filter: without the address libvirt first lets only DHCP through, for a second or more.
    was_private = ours and old.get("filter") == "dcvm-private"
    seed = (lease or ("" if listed else pinned)) if pinned else ("" if ours and not was_private else lease)
    params = [("DHCPSERVER", gw), ("DCVM_GW_MAC", gwmac), ("DCVM_SUBNET", subnet + ".0")]
    if first and ip:
        params.append(("IP", ip))
    elif live and seed:
        # libvirt learns only new leases, and dhclient ignores a carrier cut: a running guest from before the filter keeps the address the host leased it.
        params.append(("IP", seed))
    else:
        params.append(("CTRL_IP_LEARNING", "dhcp"))
    first = False
    # The same for every VM: it says who the VM is; whom it may reach is in the nftables tables of dcvm.
    name = "dcvm-shared"
    if closed and old is not None and old.get("filter") in ("dcvm-private", "dcvm-new"):
        continue
    renamed = False
    if taps:
        tgt = nic.find("target")
        if tgt is None or tgt.get("dev") != taps[idx]:
            renamed = True
            if tgt is None:
                tgt = ET.SubElement(nic, "target")
            tgt.set("dev", taps[idx])
    idx += 1
    # DHCP learning sees only new leases: a running guest from before the filter must ask again.
    relink = int("CTRL_IP_LEARNING" in dict(params) and not ours)
    if not renamed and old is not None and old.get("filter") == name and \
            sorted((p.get("name"), (p.get("value") or "").lower()) for p in old.findall("parameter") if p.get("name") != "DCVM_REBUILT") == sorted(params):
        continue
    if old is not None:
        nic.remove(old)
    ref = ET.SubElement(nic, "filterref", {"filter": name})
    for k, v in params:
        ET.SubElement(ref, "parameter", {"name": k, "value": v})
    for el in nic.iter():
        el.tail = None
        if el.text is not None and not el.text.strip():
            el.text = None
    print(relink, mac or "-", ET.tostring(nic, encoding="unicode"))
' "$@"
}

warn_failed_filters() {
  local out
  out=$(tr ' ' '\n' <<<"$1" | grep -vxF -e "$2" -e '' | sort -u | paste -sd ' ' -)
  if [ -n "$out" ] && [ "$(caller_role)" = user ]; then
    # Other users' VM names are not theirs to see.
    print_warning "The network filters of some other VMs could not be updated; an admin can run: dcvm doctor --fix"
  elif [ -n "$out" ]; then
    print_warning "Could not update the network filters of: $out (dcvm doctor --fix)"
  fi
}

release_held_ports() {
  nft -f - 2>/dev/null <<<$'flush set bridge dcvm hold\nflush set bridge dcvm hold_ip'
}

# The VM with MAC $1 took address $2 after the last refresh: without it a shared VM can't answer it.
learn_vm_address() {
  [ "$(id -u)" = 0 ] && valid_ipv4 "$2" && [ -f "$DCVM_ISOLATION_NFT" ] || return 0
  grep -qxF "# address ${1,,} $2" "$DCVM_ISOLATION_NFT" || refresh_vm_filters --table-only >/dev/null 2>&1 || :
}

# "<port> <mac>" for each VM port on dcvm's bridge that isolation.nft doesn't tie to its MAC; libvirt gives a tap the guest's MAC with another first byte.
unlisted_vm_ports() {
  local p mac listed sys="${SYS_CLASS_NET:-/sys/class/net}"
  listed=$(grep -E '^add element bridge dcvm port_mac ' "$DCVM_ISOLATION_NFT" 2>/dev/null)
  for p in "$sys/${BRIDGE_NAME:-virbr-dc}/brif/"*; do
    p=${p##*/}
    [[ "$p" =~ ^(dc|vnet)[0-9a-f]+$ ]] || continue
    mac=$(cat "$sys/$p/address" 2>/dev/null)
    # udev's MACAddressPolicy can replace the MAC libvirt gave the port (fe:, or fa:); a dc name is one VM's only.
    [[ "$p" != dc* || "$mac" == f[ea]:* ]] || ! grep -qF "\"$p\" . " <<<"$listed" || continue
    grep -qE "\"$p\" \. [0-9a-f]{2}:${mac#*:}( |,|$)" <<<"$listed" || echo "$p $mac"
  done
}

# The reaper's: tables someone deleted, ports and addresses that came after the last refresh.
isolation_upkeep() {
  local locks fd new leases mac addr
  locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks}
  [ "$(id -u)" = 0 ] && [ -f "$DCVM_ISOLATION_NFT" ] && mkdir -p -m 700 "$locks" || return 0
  if ! nft list table inet dcvm >/dev/null 2>&1 || ! nft list table bridge dcvm >/dev/null 2>&1; then
    exec {fd}>>"$locks/nic-filters"
    # A refresh holding the lock is loading a newer table than the file.
    if flock -n "$fd" && { ! nft list table inet dcvm >/dev/null 2>&1 || ! nft list table bridge dcvm >/dev/null 2>&1; } && bridge_script_safe; then
      nft -f "$DCVM_ISOLATION_NFT" 2>/dev/null && echo "dcvm reap: loaded dcvm's nftables tables again"
    fi
    exec {fd}>&-
  fi
  new=$(unlisted_vm_ports)
  # A port no refresh can list, such as a VM attached outside dcvm, must not cause one every 5 minutes.
  if [ -n "$new" ] && [ "$new" != "$(cat "$locks/unlisted-ports" 2>/dev/null)" ]; then
    refresh_vm_filters >/dev/null 2>&1 && unlisted_vm_ports >"$locks/unlisted-ports"
    return 0
  fi
  leases=$(virsh net-dhcp-leases "${NETWORK_NAME:-datacenter-net}" 2>/dev/null | awk 'NR > 2 && $4 == "ipv4" { sub(/\/.*/, "", $5); print tolower($3), $5 }')
  while read -r mac addr; do
    [ -z "$addr" ] || grep -qxF "# address $mac $addr" "$DCVM_ISOLATION_NFT" || {
      refresh_vm_filters --table-only >/dev/null 2>&1
      return 0
    }
  done <<<"$leases"
}

# Reads refresh_vm_filters' $downs, $tmp and $traps from its traps: an interrupted refresh must not leave a VM's link down or its port cut off.
nic_links_up_on() {
  local vm mac
  nft flush set bridge dcvm cut 2>/dev/null
  release_held_ports
  while read -r vm mac; do
    [ -z "$vm" ] || virsh domif-setlink -- "$vm" "$mac" up >/dev/null 2>&1
  done <<<"$downs"
  rm -f "$tmp"
  trap - INT TERM HUP
  eval "$traps"
  kill -s "$1" "$BASHPID"
}

# libvirt's filter rebuilds leave gaps that only dcvm's own tables close, and an older version's table lacks the rules that keep unknown ports and MACs out.
vm_isolation_table_ok() {
  local fwd br pre bridge="${BRIDGE_NAME:-virbr-dc}"
  fwd=$(nft list chain inet dcvm forward 2>/dev/null)
  br=$(nft list chain bridge dcvm forward 2>/dev/null)
  pre=$(nft list chain bridge dcvm prerouting 2>/dev/null)
  # No pipes: grep -q ends early, and a caller's pipefail would then take nft's SIGPIPE for a missing chain.
  grep -qF "oifname \"$bridge\" jump vm_to_vm" <<<"$fwd" && grep -qF "oifname != \"$bridge\" jump from_vm" <<<"$fwd" &&
    grep -qw drop <<<"$(nft list chain inet dcvm vm_to_vm 2>/dev/null)" && grep -qw drop <<<"$br" && grep -qF 'jump arp_vm' <<<"$br" &&
    grep -qw drop <<<"$(nft list chain bridge dcvm arp_vm 2>/dev/null)" && grep -qF 'map @vm_mac' <<<"$pre" && grep -qF '@port_mac' <<<"$pre" &&
    grep -qF 'iifname @cut drop' <<<"$pre" && grep -qF 'jump group_vm' <<<"$br" && grep -qw drop <<<"$(nft list chain bridge dcvm group_vm 2>/dev/null)" &&
    grep -qF "iifname \"$bridge\" jump to_host" <<<"$(nft list chain inet dcvm input 2>/dev/null)" && grep -qw reject <<<"$(nft list chain inet dcvm to_host 2>/dev/null)"
}

# Who may reach a VM follows from every VM's owner, MACs and sharing, so each change re-derives all filters.
refresh_vm_filters() {
  local net="${NETWORK_NAME:-datacenter-net}" subnet="${NETWORK_SUBNET:-10.10.10}" locks gwmac vms vm mac ip
  local table="" names="" name xml out nic flag tmp lockfd relink relinked="" rc=0 failed="" seen run only="${1:-}" tableonly="" nftfail=""
  local downs="" cut held upd traps leases tapre='<target[^>]* dev="([A-Za-z0-9_-]{1,15})"' policy="" uid egress sip addrs=""
  local ports="" nics sh closed="" tap hip
  local -A net_policy=() taps=()
  [ "$only" != --table-only ] || { tableonly=1 && only=""; }
  locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks}
  # The bridge's own MAC is what the host's frames carry; the network's <mac> covers a bridge that is down.
  gwmac=$(cat "/sys/class/net/${BRIDGE_NAME:-virbr-dc}/address" 2>/dev/null)
  [[ "$gwmac" =~ ^[0-9a-fA-F:]{17}$ ]] ||
    gwmac=$(virsh net-dumpxml "$net" 2>/dev/null | sed -n "s/.*<mac address=['\"]\([0-9a-fA-F:]\{17\}\)['\"].*/\1/p" | head -1)
  [ -n "$gwmac" ] || return 1
  # Computed under the lock, so the last of two concurrent refreshes sees both changes.
  mkdir -p -m 700 "$locks" && exec {lockfd}>>"$locks/nic-filters" || return 1
  # Read after the caller's change was written, so a run numbered higher read the state after it.
  seen=$(cat "$locks/nic-filters.run" 2>/dev/null)
  # One run can take minutes on a busy host; the runs queued behind it merge into one.
  flock -w 900 "$lockfd" || return 1
  read -r run failed 2>/dev/null <"$locks/nic-filters.done" || :
  # A VM that keeps failing must not stop the queued refreshes for the others from merging; one listed by UUID could be the caller's.
  if [[ "$seen" =~ ^[0-9]+$ && "$run" =~ ^[0-9]+$ ]] && [ "$run" -gt "$seen" ] &&
    { [ -z "$failed" ] || [[ -n "$only" && " $failed " != *" $only "* && ! "$failed" =~ [0-9a-fA-F]{8}-[0-9a-fA-F]{4}- ]]; }; then
    exec {lockfd}>&-
    warn_failed_filters "$failed" "$only"
    return 0
  fi
  failed=""
  run=$(cat "$locks/nic-filters.run" 2>/dev/null)
  [[ "$run" =~ ^[0-9]+$ ]] || run=0
  run=$((run + 1))
  # Renamed into place: waiters read it without the lock.
  echo "$run" >"$locks/nic-filters.run.new" && mv -f "$locks/nic-filters.run.new" "$locks/nic-filters.run" || rc=1
  # By UUID: virsh may read a 0.9 name as another domain's ID or UUID, and such a VM still needs its filter.
  vms=$(virsh list --all --uuid 2>/dev/null) || rc=1
  # A few virsh calls per VM on every change; batch them if a host carries hundreds of VMs.
  while read -r vm; do
    [ -n "$vm" ] || continue
    if ! name=$(virsh domname -- "$vm" 2>/dev/null); then
      check_vm_exists "$vm" && failed+="$vm "
      continue
    fi
    names+="$vm $name"$'\n'
    uid=$(vm_owner_uid "$name")
    [ -n "${net_policy[$uid]:-}" ] || net_policy[$uid]=$(owner_net_policy "$uid")
    egress=$(vm_egress_policy "$name")
    sip=$(sed -n 's/^IP="\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' "${DATACENTER_BASE:-/srv/datacenter}/config/network/$name.conf" 2>/dev/null | head -1)
    valid_ipv4 "$sip" || sip=""
    sh=$([ "$(registry_get "$name" shared)" = 1 ] && echo 1 || echo 0)
    nics=$(vm_nics "$vm" "$net")
    taps[$vm]=$(awk '$1 == "saved" { print $2 }' <<<"$nics" | paste -sd ' ' -)
    ports+=$(awk -v p="$uid $sh" 'NF == 3 { print p, tolower($3), $2 }' <<<"$nics")$'\n'
    for mac in $(awk 'NF == 3 && !s[$3]++ { print $3 }' <<<"$nics"); do
      table+="$vm $uid $sh ${mac,,}"$'\n'
      policy+="${mac,,} ${net_policy[$uid]} $egress"$'\n'
      # The static address is the first NIC's, as nic_filter_updates pins it.
      [ -z "$sip" ] || addrs+="${mac,,} $sip"$'\n'
      sip=""
    done
  done <<<"$vms"
  tmp=$(mktemp) || rc=1
  # Read before the table is built: its map of VMs' addresses comes from the leases and the static addresses.
  leases=$(virsh net-dhcp-leases "$net" 2>/dev/null) && leases=$(awk 'NR > 2 && $4 == "ipv4" { sub(/\/.*/, "", $5); print tolower($3), $5 }' <<<"$leases") || leases="?"
  # Before nwfilter changes anything: an unshare or owner change closes here first, and libvirt's rebuilds leave gaps.
  # A VM missing from the table could make another owner's copy of its MAC look unique.
  [ "$rc" -ne 0 ] || { [ -z "$failed" ] && vm_isolation_ruleset "${gwmac,,}" "$policy" "$leases"$'\n'"$addrs" "$ports" <<<"$table" | load_vm_isolation_table; } || nftfail=1
  if [ -n "$tableonly" ]; then
    rm -f "$tmp"
    exec {lockfd}>&-
    [ "$rc" -eq 0 ] && [ -z "$nftfail" ]
    return
  fi
  # Only refresh, under this lock, cuts ports off: one a killed run left cut has no network until here.
  nft flush set bridge dcvm cut 2>/dev/null
  release_held_ports
  # A live table of this version keeps unknown ports and MACs closed; without one, only libvirt's older filters keep owners apart.
  [ -z "$nftfail" ] || vm_isolation_table_ok || closed=closed
  traps=$(trap -p INT TERM HUP)
  trap 'nic_links_up_on INT' INT
  trap 'nic_links_up_on TERM' TERM
  trap 'nic_links_up_on HUP' HUP
  while read -r vm name; do
    [ -n "$vm" ] && [ -n "$tmp" ] || continue
    ip=$(sed -n 's/^IP="\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' "${DATACENTER_BASE:-/srv/datacenter}/config/network/$name.conf" 2>/dev/null | head -1)
    valid_ipv4 "$ip" || ip=""
    for flag in --config --live; do
      [ "$flag" = --config ] || [ "$(get_vm_state "$vm")" = running ] || continue
      if ! xml=$(virsh dumpxml $([ "$flag" = --config ] && echo --inactive) -- "$vm" 2>/dev/null); then
        check_vm_exists "$vm" && failed+="$name "
        continue
      fi
      out=$(nic_filter_updates "$vm" "$net" "$subnet.1" "${gwmac,,}" "$subnet" "$ip" "$table" "${flag#--}" "$leases" "$([ "$flag" = --live ] || echo "${taps[$vm]:-}")" "$closed" <<<"$xml") || failed+="$name "
      while read -r relink mac nic; do
        [ -n "$nic" ] || continue
        printf '%s\n' "$nic" >"$tmp"
        cut="" held=""
        [[ "$nic" != *'<link state="down"'* ]] || held=1
        # update-device takes the port's filter off before the new one is on; dcvm's bridge table drops the port's frames meanwhile, so the guest keeps its carrier and lease.
        tap="" hip=""
        if [ "$flag" = --live ] && [[ "$nic" =~ $tapre ]]; then
          tap=${BASH_REMATCH[1]}
          hip=$(sed -n 's/.*<parameter name="IP" value="\([0-9.]*\)".*/\1/p' <<<"$nic")
          [ -n "$hip" ] || hip=$(awk -v m="${mac,,}" '$1 == m { n++; i = $2 } END { if (n == 1) print i }' <<<"$leases")
          valid_ipv4 "$hip" || hip=""
        fi
        # A port whose address dcvm knows stays online, held to its own MAC and address while libvirt swaps the filter.
        if [ -n "$tap" ] && [ -n "$hip" ] &&
          nft -f - 2>/dev/null <<<"add element bridge dcvm hold_ip { \"$tap\" . $hip }"$'\n'"add element bridge dcvm hold { \"$tap\" }"; then
          cut=hold
        elif [ "$flag" = --live ] && [[ "$nic" =~ $tapre ]] && nft add element bridge dcvm cut "{ \"${BASH_REMATCH[1]}\" }" 2>/dev/null; then
          cut=port
        elif [ "$flag" = --live ] && [ -z "$held" ]; then
          # Without dcvm's table the link is down instead; one already down (an admin's, dhcp renew's) stays theirs.
          cut=link
          downs+="$vm $mac"$'\n'
          virsh domif-setlink -- "$vm" "$mac" down >/dev/null 2>&1
        fi
        virsh update-device "$flag" -- "$vm" "$tmp" >/dev/null 2>&1 && upd=1 || upd=""
        # A VM deleted meanwhile needs no filter.
        [ -n "$upd" ] || ! check_vm_exists "$vm" || failed+="$name "
        [ "$cut" != hold ] || release_held_ports || failed+="$name "
        [ "$cut" != port ] || nft flush set bridge dcvm cut 2>/dev/null || failed+="$name "
        # The NIC's XML has no down state, so update-device brought a cut link back up once the new filter was on.
        if [ -n "$upd" ] && [ "$flag$relink" = --live1 ] && [ -z "$held" ] && virsh domif-setlink -- "$vm" "$mac" down >/dev/null 2>&1; then
          [ "$cut" = link ] || downs+="$vm $mac"$'\n'
          relinked+="$vm $mac $name"$'\n'
        elif [ "$cut" = link ]; then
          virsh domif-setlink -- "$vm" "$mac" up >/dev/null 2>&1 || ! check_vm_exists "$vm" || failed+="$name "
          downs=${downs/"$vm $mac"$'\n'/}
        fi
      done <<<"$out"
    done
  done <<<"$names"
  rm -f "$tmp"
  # NetworkManager ignores a link cut shorter than 4 s.
  if [ -n "$relinked" ]; then
    sleep 5
    while read -r vm mac name; do
      [ -z "$vm" ] || virsh domif-setlink -- "$vm" "$mac" up >/dev/null 2>&1 || failed+="$name "
    done <<<"$relinked"
  fi
  trap - INT TERM HUP
  eval "$traps"
  [ "$rc" -ne 0 ] || [ -n "$nftfail" ] || { echo "$run $failed" >"$locks/nic-filters.done.new" && mv -f "$locks/nic-filters.done.new" "$locks/nic-filters.done"; }
  exec {lockfd}>&-
  [ -z "$nftfail" ] || print_warning "Could not load dcvm's nftables table: new and changed VMs can't reach other VMs, the host, private networks or the internet yet, a limits.conf or egress change isn't applied, and an unshare holds only in libvirt's filters; an admin can run: dcvm doctor --fix"
  [ -z "$nftfail" ] || rc=1
  if [ -z "$only" ]; then
    [ -z "$failed" ] || rc=1
    return $rc
  fi
  warn_failed_filters "$failed" "$only"
  [ "$rc" -eq 0 ] && [[ " $failed " != *" $only "* && $'\n'"$names" == *" $only"$'\n'* ]]
}

# An idle virtnwfilterd exits after 2 minutes, and one that starts answers only once it applied every VM's filter again (about 24 s per VM on Fedora).
nwfilter_call_limit() {
  local since
  systemctl is-enabled --quiet virtqemud.socket 2>/dev/null || { echo 30 && return; }
  since=$(systemctl show -P ActiveEnterTimestampMonotonic virtnwfilterd.service 2>/dev/null)
  if systemctl is-active --quiet virtnwfilterd.service 2>/dev/null && [ "${since:-0}" -gt 0 ] && [ $(($(cut -d. -f1 /proc/uptime) - since / 1000000)) -ge 600 ]; then
    echo 30
  else
    echo 600
  fi
}

# Listing the filters locks every one at once, in hash order: libvirt >= 8.2 then deadlocks against a filter being applied.
nwfilters_missing() {
  local f err limit
  limit=$(nwfilter_call_limit)
  for f; do
    err=$(LC_ALL=C timeout "$limit" virsh nwfilter-dumpxml -- "$f" 2>&1 >/dev/null) && continue
    grep -qE 'no nwfilter with matching name|Network filter not found' <<<"$err" || return 1
    echo "$f"
  done
}

# Packages the filters need that are missing: a VM whose filter refers to a missing one can't start.
isolation_missing() {
  local m="" gone rc=0
  # A libvirt that does not answer yet (just restarted) is no missing package: status 1 instead.
  gone=$(nwfilters_missing clean-traffic) || rc=1
  [ -z "$gone" ] || m+="$(package_for nwfilter) "
  command_exists ebtables || m+="$(package_for ebtables) "
  printf '%s' "${m% }"
  return $rc
}

# A restarted libvirt answers only once it applied every VM's filter again: about a minute with 3 VMs on Arch.
wait_for_libvirt() {
  local end=$((SECONDS + $1)) told=""
  until timeout 15 virsh list --name >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || return 1
    # Said once, as libvirt can take minutes to apply many VMs' filters (#253).
    [ -n "$told" ] || { told=1 && print_info "Waiting up to $([ "$1" -ge 60 ] && echo "$(($1 / 60)) minutes" || echo "$1 seconds") for libvirt to answer" >&2; }
    sleep 1
  done
}

# A new VM starts on filter dcvm-new; without the packages it never gets its own filter, so no network.
vm_isolation_ready() {
  local missing
  # Without libvirt the nwfilter package would look missing too.
  if ! virsh list --name >/dev/null 2>&1 || ! missing=$(isolation_missing); then
    print_error "libvirt is not answering; an admin can check: dcvm doctor" libvirt-unavailable
    return "$(error_status libvirt-unavailable)"
  fi
  command_exists nft || missing="${missing:+$missing }$(package_for nft)"
  [ -z "$missing" ] && return 0
  print_error "New VMs need dcvm's network filter, which needs $missing: install it, then sudo dcvm doctor --fix" unsupported
  return "$(error_status unsupported)"
}

# Names every 0.9 release took; virsh may read them as another domain's ID or UUID.
legacy_vm_names() {
  local vm
  while read -r vm; do
    [ -n "$vm" ] && id_like_name "$vm" || continue
    [ -d "${DATACENTER_BASE:-/srv/datacenter}/vms/$vm" ] || [ -f "${DCVM_STATE_DIR:-/var/lib/dcvm}/vms/$vm" ] && echo "$vm"
  done
  return 0
}

setup_vm_isolation() {
  local missing
  use_iptables_backend "$DCVM_NWFILTER_CONF" keep
  if ! missing=$(isolation_missing); then
    print_warning "libvirt is not answering, so the VMs' network filters were not set up: sudo dcvm doctor --fix once it answers (no VM was changed)"
    return 1
  fi
  if [ -n "$missing" ]; then
    print_warning "VM isolation needs $missing: install it, then sudo dcvm doctor --fix (no VM was changed)"
    return 1
  fi
  { bridge_filtering_on || enable_bridge_filtering; } || return 1
  network_stp_off || :
  define_vm_filters --retry || return 1
  refresh_vm_filters
}

# Referencing filters first: libvirt keeps a filter another one uses.
undefine_vm_filters() {
  local f
  for f in dcvm-private dcvm-shared dcvm-base dcvm-shared-arp dcvm-private-arp dcvm-mac dcvm-hairpin dcvm-new; do
    virsh nwfilter-undefine "$f" >/dev/null 2>&1 || true
  done
}

# `shift 2` fails without shifting when the value is missing; looping on it never ends.
wants_help() {
  local a
  for a in "$@"; do
    case "$a" in -h | --help) return 0 ;; esac
  done
  return 1
}

# Set only by parse_dry_run, never taken from the environment.
DRY_RUN=false
DRY_REMOVED=""
ARGS=()

parse_dry_run() {
  local a
  ARGS=()
  for a in "$@"; do
    case "$a" in
    -n | --dry-run) DRY_RUN=true ;;
    *) ARGS+=("$a") ;;
    esac
  done
}

dry_run_title() { [ "$DRY_RUN" != true ] || ui_title "Dry run" "nothing is changed"; }

would() { ui_step skip "would" "$1"; }

run_or_show() {
  if [ "$DRY_RUN" = true ]; then would "run: $*"; else "$@"; fi
}

# no_args COMMAND ARG...: an argument the command doesn't take must not run it.
no_args() {
  [ $# -gt 1 ] || return 0
  print_error "Usage: $1 [--dry-run]"
  exit 1
}

need_value() { die invalid-argument "$1 needs a value"; }

# read exits above 128 when TMOUT, which the service sets while it holds a VM's lock, runs out.
no_answer_in_time() {
  [ "$1" -le 128 ] || die interrupted "No answer${TMOUT:+ within $TMOUT seconds}: cancelled"
}

no_input() {
  no_answer_in_time $?
  print_error "No answer (end of input): run it in a terminal, or give the answer as an option (see --help)"
  exit 1
}

# The address's lock stays held until this run ends, past save_static_ip, so two creates can't both find it free.
claim_static_ip() {
  local vm="$1" ip="$2" locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}" rc=1
  locks=${locks:-/run/dcvm/locks}
  validate_ip_in_subnet "$ip" || return 1
  [ -z "${IP_LOCK_FD:-}" ] || exec {IP_LOCK_FD}>&-
  IP_LOCK_FD=""
  if ! { mkdir -p -m 700 "$locks" && exec {IP_LOCK_FD}>>"$locks/ip-$ip" && flock -n "$IP_LOCK_FD"; }; then
    print_error "Another create is claiming $ip; try again once it is done" busy
    rc=$(error_status busy)
  elif ip_held_by_other_vm "$ip" "$vm"; then
    print_error "$ip is already used by another VM"
  else
    return 0
  fi
  [ -z "${IP_LOCK_FD:-}" ] || exec {IP_LOCK_FD}>&-
  IP_LOCK_FD=""
  return "$rc"
}

# Only once the VM is defined: a record left by a cancelled create would hold the address forever.
save_static_ip() {
  local vm="$1" ip="$2" net="${NETWORK_NAME:-datacenter-net}" host
  mkdir -p "$DATACENTER_BASE/config/network" && chmod 700 "$DATACENTER_BASE/config/network" &&
    (umask 077 && printf 'VM_NAME="%s"\nIP="%s"\nASSIGNED_AT="%s"\nSOURCE="static"\n' "$vm" "$ip" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      >"$DATACENTER_BASE/config/network/$vm.conf") || return 1
  # Without a reservation dnsmasq leases the address to the next DHCP VM; libvirt refuses one another host holds.
  host="<host mac='$(get_vm_mac "$vm" | head -1)' ip='$ip'/>"
  if [[ "$host" == "<host mac='' "* ]] || ! virsh net-update "$net" add ip-dhcp-host "$host" --config >/dev/null 2>&1; then
    print_warning "Could not reserve $ip for $vm in $net's DHCP (another VM's reservation?); dnsmasq may lease it to another VM"
    return 1
  fi
  # Separately: with --live too, an inactive network fails the whole update.
  virsh net-update "$net" add ip-dhcp-host "$host" --live >/dev/null 2>&1 || true
}

# A forward leads to an address, not a VM: unreserved, dnsmasq leases it to another guest once this one's lease ends.
reserve_forward_ip() {
  local vm="$1" ip="$2" net="${NETWORK_NAME:-datacenter-net}" mac host
  # A --ip VM's reservation is its static record's; forwards leave it alone.
  [ ! -f "${DATACENTER_BASE:-/srv/datacenter}/config/network/$vm.conf" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    would "reserve $ip for $vm in $net's DHCP"
    return 0
  fi
  mac=$(get_vm_mac "$vm")
  [ -n "$mac" ] || return 1
  host="<host mac='${mac,,}' ip='$ip'/>"
  virsh net-dumpxml --inactive -- "$net" 2>/dev/null | grep -qF "$host" && return 0
  # libvirt takes one entry per MAC: an older forward's goes first.
  release_forward_ip "$vm"
  virsh net-update "$net" add ip-dhcp-host "$host" --config >/dev/null 2>&1 || return 1
  virsh net-update "$net" add ip-dhcp-host "$host" --live >/dev/null 2>&1 || true
}

release_forward_ip() {
  local vm="$1" net="${NETWORK_NAME:-datacenter-net}" mac
  [ ! -f "${DATACENTER_BASE:-/srv/datacenter}/config/network/$vm.conf" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    would "drop $vm's DHCP reservation in $net"
    return 0
  fi
  mac=$(get_vm_mac "$vm")
  [ -n "$mac" ] || return 0
  drop_dhcp_host "$mac" "$net"
}

# Each net-update makes libvirt rewrite the network's firewall rules, so only for an entry that is there.
# Saved and live config separately: with both flags, an inactive network fails the whole update.
drop_dhcp_host() {
  local mac="${1,,}" net="${2:-${NETWORK_NAME:-datacenter-net}}" entry
  entry="<host [^>]*mac=['\"]${mac}['\"]"
  grep -qiE "$entry" <<<"$(virsh net-dumpxml --inactive -- "$net" 2>/dev/null)" &&
    virsh net-update "$net" delete ip-dhcp-host "<host mac='$mac'/>" --config >/dev/null 2>&1
  grep -qiE "$entry" <<<"$(virsh net-dumpxml -- "$net" 2>/dev/null)" &&
    virsh net-update "$net" delete ip-dhcp-host "<host mac='$mac'/>" --live >/dev/null 2>&1
  return 0
}

# Saved config only, as a network restart cuts every VM off; the bridge script turns STP off on the running bridge.
network_stp_off() {
  local net="${NETWORK_NAME:-datacenter-net}" xml
  xml=$(virsh net-dumpxml --inactive -- "$net" 2>/dev/null) || return 1
  grep -qE "<bridge [^>]*stp=['\"]on['\"]" <<<"$xml" || return 0
  sed -E "/<bridge /s/stp=(['\"])on['\"]/stp=\\1off\\1/" <<<"$xml" | virsh net-define /dev/stdin >/dev/null 2>&1
}

# A guest could take many addresses with made-up client-ids; saved config only, as a network restart cuts every VM off.
network_ignore_clid() {
  local net="${1:-${NETWORK_NAME:-datacenter-net}}" xml tmp rc=0
  xml=$(virsh net-dumpxml --inactive -- "$net" 2>/dev/null) || return 1
  grep -q "value=['\"]dhcp-ignore-clid['\"]" <<<"$xml" && return 0
  # dnsmasq before 2.81 (Ubuntu 20.04 without updates) dies on the option, and the network no longer starts.
  [[ "$(dnsmasq --help 2>/dev/null)" == *--dhcp-ignore-clid* ]] || return 1
  tmp=$(mktemp) || return 1
  python3 -I -S -c '
import sys, xml.etree.ElementTree as ET
ns = "http://libvirt.org/schemas/network/dnsmasq/1.0"
ET.register_namespace("dnsmasq", ns)
root = ET.fromstring(sys.stdin.read())
opts = root.find("{%s}options" % ns)
if opts is None:
    opts = ET.SubElement(root, "{%s}options" % ns)
ET.SubElement(opts, "{%s}option" % ns, {"value": "dhcp-ignore-clid"})
sys.stdout.write(ET.tostring(root, encoding="unicode"))
' <<<"$xml" >"$tmp" && virsh net-define -- "$tmp" >/dev/null 2>&1 || rc=1
  rm -f "$tmp"
  return $rc
}

size_gb() {
  local v="${1^^}"
  [[ "$v" =~ ^[0-9]+[MGT]?$ ]] || {
    echo 0
    return
  }
  case "$v" in
  *M) echo $(((10#${v%M} + 1023) / 1024)) ;;
  *G) echo $((10#${v%G})) ;;
  *T) echo $((10#${v%T} * 1024)) ;;
  *) echo $((10#$v)) ;;
  esac
}

# At most 3650 days, the same cap as the socket server's.
ttl_seconds() {
  [[ "$1" =~ ^([1-9][0-9]{0,4})([mhd])$ ]] || return 1
  local secs
  case "${BASH_REMATCH[2]}" in
  m) secs=$((BASH_REMATCH[1] * 60)) ;;
  h) secs=$((BASH_REMATCH[1] * 3600)) ;;
  d) secs=$((BASH_REMATCH[1] * 86400)) ;;
  esac
  [ "$secs" -le $((3650 * 86400)) ] && echo "$secs"
}

ttl_ended() {
  local e
  e=$(registry_get "$1" expires)
  [[ "$e" =~ ^[0-9]+$ ]] && [ "$e" -le "$(date +%s)" ]
}

# Called while the record still names the owner; a create's own undo may run before any record exists.
audit_vm_end() {
  local vm="$1" reason="$2" was="${3:-}" log="${DCVM_AUDIT_LOG:-/var/log/dcvm/audit.log}" uid owner expires line
  uid=$(registry_get "$vm" owner_uid) owner=$(registry_get "$vm" owner)
  if [ -z "$uid" ] && [ "$reason" = create-failed ]; then
    uid=$(caller_uid) owner=$(caller_user)
  fi
  [[ "${uid:-0}" =~ ^[0-9]+$ ]] || uid=""
  line=$(printf '{"ts":"%s","event":"vm-end","vm":%s,"owner_uid":%s,"owner":%s,"reason":%s' "$(date +%Y-%m-%dT%H:%M:%S%z)" \
    "$(json_str "$vm")" "${uid:-0}" "$(json_str "${owner:-root}")" "$(json_str "$reason")")
  [ -z "$was" ] || line+=",\"was\":$(json_str "$was")"
  line+=$(printf ',"uid":%s,"user":%s,"role":%s,"origin":%s,"pid":%s' "$(caller_uid)" "$(json_str "$(caller_user)")" \
    "$(json_str "$(caller_role)")" "$(json_str "${DCVM_ORIGIN:-terminal}")" "$$")
  expires=$(registry_get "$vm" expires)
  [ "$reason" != ttl-expired ] || [[ ! "$expires" =~ ^[0-9]+$ ]] || line+=",\"expires\":$expires"
  # One write with O_APPEND, so it can't interleave with the server's lines.
  { mkdir -p -m 750 "${log%/*}" && (umask 027 && printf '%s}\n' "$line" >>"$log"); } 2>/dev/null || :
}

# A domrenamed 0.9 VM or a hand-made domain may still use a folder no record names; unknown counts as in use.
folder_in_use_by_domain() {
  local dir="${1%/}" uuids uuid xml path
  uuids=$(virsh list --all --uuid 2>/dev/null) || return 0
  for uuid in $uuids; do
    xml=$(virsh dumpxml --inactive -- "$uuid" 2>/dev/null) || return 0
    while IFS= read -r path; do
      [[ "$path/" != "$dir/"* ]] || return 0
    done < <(sed -nE "s/.*<source (file|dir)=['\"]([^'\"]*)['\"].*/\2/p; s/.*<(nvram|loader)[^>]*>([^<]*)<.*/\2/p" <<<"$xml")
  done
  return 1
}

# A socket request's service is stopped with every process left in it, so a job that must outlive
# the request gets a transient unit of its own; it runs with dcvm's config loaded.
run_detached() {
  if command -v systemd-run >/dev/null 2>&1 && [ -d /run/systemd/system ] &&
    systemd-run --quiet --collect bash -c 'source "$1" && load_dcvm_config >/dev/null 2>&1 && shift && "$@"' _ \
      "$(realpath "${BASH_SOURCE[0]}")" "$@" >/dev/null 2>&1; then
    return 0
  fi
  # It outlives this run, so it must not keep the VM's or the address's lock, nor stop when the caller leaves.
  ({ [ -z "${VM_LOCK_FD:-}" ] || exec {VM_LOCK_FD}>&-; } && { [ -z "${IP_LOCK_FD:-}" ] || exec {IP_LOCK_FD}>&-; } &&
    unset DCVM_CANCEL_FILE && "$@") </dev/null >/dev/null 2>&1 3>&- &
}

# QEMU keeps the old seed open across reboots; cloud-init reads it in its first stage, before SSH answers or the 30 minutes of tries run out.
# Gives up once the VM it was started for (by UUID) is gone, so a later VM of that name is left alone.
swap_cloud_init_seed() {
  local tries=60
  until wait_for_vm "$1" 30 >/dev/null; do
    tries=$((tries - 1))
    [ "$(virsh domuuid "$1" 2>/dev/null)" = "$4" ] || return 1
    [ "$tries" -gt 0 ] || break
  done
  [ "$(virsh domuuid "$1" 2>/dev/null)" = "$4" ] && virsh change-media "$1" "$2" --eject --live --force &&
    virsh change-media "$1" "$2" "$3" --insert --live
}

wait_for_vm() {
  local vm="$1" timeout="${2:-300}" start=$SECONDS ip
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    # The service makes it when a caller without a terminal goes away.
    [ ! -e "${DCVM_CANCEL_FILE:-}" ] || return 1
    # Nothing starts it meanwhile: a create retry holds the VM's lock while it waits.
    case "$(get_vm_state "$vm")" in "shut off" | crashed) return 1 ;; esac
    ip=$(get_vm_ip "$vm")
    if valid_vm_ip "$ip" && timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/22"' _ "$ip" 2>/dev/null; then
      echo "$ip"
      return 0
    fi
    sleep 1
  done
  return 1
}

# The guest sends these bytes: bounded in size and time, and stripped to printable ASCII.
ssh_banner() {
  LC_ALL=C timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1; IFS= read -r -t 2 -n 255 l <&3; printf %s "${l//[^[:print:]]/}"' _ "$1" "${2:-22}" 2>/dev/null
}

# OpenSSH 9.8+ penalizes a source for each connection that never authenticates, so a VM's banner is read at most once per 5 s; the domain ID changes on every start.
probe_ssh() {
  local vm="$1" ip="$2" dir="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/probe}" id now c_id c_ip c_at c_ssh c_ci banner ssh=false ci=false
  dir=${dir:-/run/dcvm/probe}
  id=$(virsh domid -- "$vm" 2>/dev/null)
  [[ "$id" =~ ^[0-9]+$ ]] && safe_vm_name "$vm" || id=""
  printf -v now '%(%s)T' -1
  if [ -n "$id" ] && read -r c_id c_ip c_at c_ssh c_ci 2>/dev/null <"$dir/$vm" && [ "$c_id $c_ip" = "$id $ip" ] &&
    [[ "$c_at $c_ssh $c_ci" =~ ^[0-9]+\ (true|false)\ (true|false)$ ]] && ((now >= c_at && now - c_at < 5)); then
    echo "$c_ssh $c_ci"
    return 0
  fi
  banner=$(ssh_banner "$ip")
  [[ "$banner" == SSH-2.0-* ]] && ssh=true
  [ "$ssh" = true ] && [[ "$banner" == *" dcvm-setup-done" ]] && ci=true
  # Only an answered banner was a penalized connection; a failed probe is tried again at once.
  if [ "$ssh" = true ] && [ -n "$id" ] && mkdir -p -m 700 "$dir" 2>/dev/null; then
    { echo "$id $ip $now $ssh $ci" >"$dir/.$vm.$$" && mv -f "$dir/.$vm.$$" "$dir/$vm"; } 2>/dev/null || rm -f "$dir/.$vm.$$"
  fi
  echo "$ssh $ci"
}

# Cumulative rungs as five words (running address ssh cloud_init ready); cloud_init is null when dcvm can't know.
vm_readiness() {
  local vm="$1" state="$2" ip="$3" run=false addr=false ssh=false ci=false
  [ "$state" = running ] && run=true
  [ "$run" = true ] && valid_vm_ip "$ip" && addr=true
  [ "$addr" = true ] && read -r ssh ci < <(probe_ssh "$vm" "$ip")
  [ "$ci" = true ] || [ "$(registry_get "$vm" setup_marker)" = 1 ] || ci=null
  echo "$run $addr $ssh $ci $([ "$ssh" = true ] && [ "$ci" != false ] && echo true || echo false)"
}

readiness_json() {
  local r
  read -ra r <<<"$1"
  printf '{"running":%s,"address":%s,"ssh":%s,"cloud_init":%s,"ready":%s}' "${r[@]:0:5}"
}

readiness_text() {
  case "$1" in
  "true true true true true") echo "yes: SSH answers and first-boot setup has finished" ;;
  "true true true null true") echo "yes: SSH answers (dcvm can't tell when this VM's own setup is done)" ;;
  "true true true false false") echo "no: SSH answers, first-boot setup still running" ;;
  "true true false"*) echo "no: SSH doesn't answer yet" ;;
  "true false"*) echo "no: no address yet" ;;
  *) echo "no: not running" ;;
  esac
}

vnc_password() { head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-8; }

# QEMU only takes a VNC password set before it starts, and other local users
# can read a root process's arguments, so it goes into the XML through the
# environment: virt-install prints the domain, dcvm defines and starts it.
virt_install_with_vnc_password() {
  local pw="$1" dir name
  shift
  # A 0700 folder, so no file holding the password is ever readable by others.
  dir=$(mktemp -d) || return 1
  if ! "$@" --print-xml >"$dir/all" || ! VNC_PW="$pw" python3 -I -S -c '
import os, re, sys, xml.etree.ElementTree as ET
docs = re.findall(r"<domain[\s\S]*?</domain>", open(sys.argv[1]).read())
ET.register_namespace("libosinfo", "http://libosinfo.org/xmlns/libvirt/domain/1.0")
d = ET.fromstring(docs[-1])
for g in d.iter("graphics"):
    g.set("passwd", os.environ["VNC_PW"])
open(sys.argv[2], "w").write(ET.tostring(d, encoding="unicode"))
print(d.findtext("name"))' "$dir/all" "$dir/domain.xml" >"$dir/name"; then
    rm -rf "$dir"
    return 1
  fi
  name=$(cat "$dir/name")
  local rc=0
  virsh define "$dir/domain.xml" >/dev/null || rc=1
  if [ "$rc" -eq 0 ] && ! virsh start "$name" >/dev/null; then
    rc=1
    virsh undefine "$name" --nvram >/dev/null 2>&1 || virsh undefine "$name" >/dev/null 2>&1
  fi
  rm -rf "$dir"
  return $rc
}

vnc_password_of() { virsh dumpxml --security-info -- "$1" 2>/dev/null | sed -n "s/.*<graphics type='vnc'[^>]* passwd='\([^']*\)'.*/\1/p" | head -1; }

cleanup_port_forwarding_for_vm() {
  local vm_ip="$1"
  local ssh_port="$2"
  local http_port="$3"

  print_info "Cleaning up port forwarding rules"

  if [ -n "$ssh_port" ] && [ -n "$http_port" ]; then
    local rule args
    # By port and destination, whatever else the rule matches: older rules have no address match.
    while read -r rule; do
      read -ra args <<<"${rule#-A }"
      run_or_show iptables -w -t nat -D "${args[@]}" 2>/dev/null && print_info "Removed port rule: ${rule#-A PREROUTING }" || true
    done < <(iptables -w -t nat -S PREROUTING 2>/dev/null | awk -v s="$ssh_port $vm_ip:22" -v h="$http_port $vm_ip:80" '
      $1 == "-A" { d = t = ""; for (i = 2; i < NF; i++) { if ($i == "--dport") d = $(i + 1); if ($i == "--to-destination") t = $(i + 1) }
        if (d " " t == s || d " " t == h) print }')
    local port state
    for port in 22 80; do
      for state in "" "-m conntrack --ctstate DNAT"; do
        # shellcheck disable=SC2086 # $state is empty (old rule) or the match words
        [ "$DRY_RUN" != true ] || iptables -w -C FORWARD -p tcp -d "$vm_ip" --dport "$port" $state -j ACCEPT 2>/dev/null || continue
        # shellcheck disable=SC2086
        run_or_show iptables -w -D FORWARD -p tcp -d "$vm_ip" --dport "$port" $state -j ACCEPT 2>/dev/null || true
      done
    done
  else
    print_info "Searching and removing all rules with IP $vm_ip"
    local nat_rules=$(iptables -w -t nat -L PREROUTING -n --line-numbers | grep -wF "$vm_ip" | awk '{print $1}' | tac)
    for rule_num in $nat_rules; do
      iptables -w -t nat -D PREROUTING "$rule_num" 2>/dev/null && print_info "Removed NAT rule $rule_num" || true
    done

    local forward_rules=$(iptables -w -L FORWARD -n --line-numbers | grep -wF "$vm_ip" | awk '{print $1}' | tac)
    for rule_num in $forward_rules; do
      iptables -w -D FORWARD "$rule_num" 2>/dev/null && print_info "Removed FORWARD rule $rule_num" || true
    done
  fi

  save_iptables_rules
}

# Rules in the exact shape setup_vm_forwarding makes (old and new) on a host port of dcvm's ranges or a
# saved mapping; a FORWARD rule stays while another DNAT leads to it. Libvirt's, docker's and the RELATED rule stay.
cleanup_port_forwarding() {
  local net="${NETWORK_SUBNET:-10.10.10}" rule args
  local ip="${net//./\\.}\.[0-9]+"
  local dnat="^-A PREROUTING (! -i ${BRIDGE_NAME:-virbr-dc} )?-p tcp (-m addrtype --dst-type LOCAL )?(-m tcp )?--dport [0-9]+ -j DNAT --to-destination $ip:(22|80)$"
  local fwd="^-A FORWARD -d $ip/32 -p tcp (-m tcp )?--dport (22|80) (-m conntrack --ctstate DNAT )?-j ACCEPT$"
  print_info "Cleaning up existing dcvm port forwarding rules"
  while read -r rule; do
    read -ra args <<<"${rule#-A }"
    [ "$DRY_RUN" != true ] || DRY_REMOVED+="${DRY_REMOVED:+$'\n'}$rule"
    if [ "${args[0]}" = PREROUTING ]; then
      run_or_show iptables -w -t nat -D "${args[@]}" 2>/dev/null || true
    else
      run_or_show iptables -w -D "${args[@]}" 2>/dev/null || true
    fi
  done < <({ iptables -w -t nat -S PREROUTING && iptables -w -S FORWARD; } 2>/dev/null |
    DNAT_RE=$dnat FWD_RE=$fwd MAPS=$(read_port_mappings 2>/dev/null) awk -v s="${SSH_PORT_START:-2221}" -v h="${HTTP_PORT_START:-8081}" '
      BEGIN { n = split(ENVIRON["MAPS"], m, "\n"); for (i = 1; i <= n; i++) if (split(m[i], f, " ") >= 4) { own[f[3] " " f[2] ":22"]; own[f[4] " " f[2] ":80"] } }
      $2 == "PREROUTING" && / -j DNAT / {
        d = t = ""; for (i = 3; i < NF; i++) { if ($i == "--dport") d = $(i + 1); if ($i == "--to-destination") t = $(i + 1) }
        p = t; sub(/.*:/, "", p)
        if ($0 ~ ENVIRON["DNAT_RE"] && ((d " " t) in own || (p == "22" && d + 0 >= s && d + 0 <= s + 78) || (p == "80" && d + 0 >= h && d + 0 <= h + 98))) print
        else kept[t]
      }
      $2 == "FORWARD" && $0 ~ ENVIRON["FWD_RE"] {
        for (i = 3; i < NF; i++) if ($i == "--dport") d = $(i + 1)
        t = $4; sub(/\/32$/, "", t)
        if (!((t ":" d) in kept)) print
      }')
  print_success "Cleanup completed"
}

lock_port_mappings() {
  [ "$DRY_RUN" = true ] && return 0
  exec {PORT_LOCK_FD}>>"$(get_port_mappings_file).lock"
  flock -w 30 "$PORT_LOCK_FD" && return 0
  print_error "Another port change is running; try again" busy
  return "$(error_status busy)"
}

drop_port_mapping() {
  local f
  f=$(get_port_mappings_file)
  [ -f "$f" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    would "drop $1's row from $f"
    return 0
  fi
  (umask 077 && awk -v v="$1" '$1 != v' "$f" >"$f.new") && mv -f "$f.new" "$f"
}

register_vm() {
  local vm="$1"
  shift
  registry_set "$vm" "owner_uid=$(caller_uid)" "owner=$(caller_user)" "state=ready" "created=$(date +%s)" "$@"
}

# A retried create gets back the caller's own VM when it asks for exactly what made it (docs/compatibility.md#retries).
same_vm_or_die() {
  local vm="$1" spec="$2" secrets="$3" had had_secret
  had=$(registry_get "$vm" spec) had_secret=$(registry_get "$vm" spec_secret)
  # Without -f the options come from questions asked later; VMs made before 1.0 recorded none.
  if [ "$FORCE_MODE" != true ] || [ -z "$had" ] || [ "$(vm_owner_uid "$vm")" != "$(caller_uid)" ]; then
    die exists "VM $vm already exists"
  fi
  if [ "$had" != "$spec" ] || [ "$had_secret" != "$([ -z "$secrets" ] || generate_password_hash "$secrets" "$(cut -d'$' -f3 <<<"$had_secret")")" ]; then
    die exists-different "VM $vm exists with other options ($had, or other passwords); delete it or pick another name"
  fi
}

is_vm_in_network() {
  vm_visible "$1" || return 1
  local vm_name="$1"
  local network_name="${NETWORK_NAME:-datacenter-net}"
  [ -n "$(vm_network_macs "$vm_name" "$network_name")" ]
}

get_port_mappings_file() {
  echo "${DATACENTER_BASE:-/srv/datacenter}/port-mappings.txt"
}

read_port_mappings() {
  local file=$(get_port_mappings_file)
  [ -f "$file" ] && grep -v "^#" "$file" | grep -v "^$"
}

# libvirt's pidfile, checked against the command line: a pgrep pattern also
# matches other VMs whose names contain this one.
vm_qemu_pid() {
  local pid
  pid=$(cat "/run/libvirt/qemu/$1.pid" 2>/dev/null) && [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | grep -qxF -e "guest=$1,debug-threads=on" -e "guest=$1" -e "$1" || return 1
  echo "$pid"
}

NFS_SQUASH_USER=dcvm-nfs

# With no_root_squash, root in any VM could plant a setuid-root file that every
# host user can run. all_squash maps every NFS user to one unprivileged account.
nfs_unsafe_files() {
  find "$1" \( \( -perm /4000 ! -user "$2" \) -o \( -perm /2000 ! -group "$3" \) -o -type b -o -type c \) "${@:4}" 2>/dev/null
}

nfs_share_secure() {
  local share="$1" uid gid
  uid=$(id -u "$NFS_SQUASH_USER" 2>/dev/null) && gid=$(id -g "$NFS_SQUASH_USER") || return 1
  awk -v p="$share" -v u="anonuid=$uid" '$1 == p && $2 ~ /all_squash/ && $2 ~ /[(,]subtree_check[,)]/ && index($2, u) { f = 1 } END { exit !f }' /etc/exports 2>/dev/null || return 1
  [ "$(stat -c '%u %a' "$share" 2>/dev/null)" = "$uid 700" ] || return 1
  [ -z "$(nfs_unsafe_files "$share" "$uid" "$gid" -print -quit)" ]
}

secure_nfs_share() {
  local share="$1" subnet="$2" uid gid quarantine f rel moved=0 tmp rc
  if ! id -u "$NFS_SQUASH_USER" >/dev/null 2>&1; then
    useradd --system --no-create-home --home-dir /nonexistent --shell "$(command -v nologin || echo /bin/false)" "$NFS_SQUASH_USER" || return 1
  fi
  uid=$(id -u "$NFS_SQUASH_USER") gid=$(id -g "$NFS_SQUASH_USER")
  mkdir -p "$share" || return 1
  quarantine="${DATACENTER_BASE:-/srv/datacenter}/quarantine/nfs-$(date +%Y%m%d%H%M%S)"
  while IFS= read -r -d '' f; do
    rel=${f#"$share"/}
    mkdir -p "$quarantine/$(dirname "$rel")" && chmod 700 "${quarantine%/*}" "$quarantine" &&
      mv -- "$f" "$quarantine/$rel" && chmod a-s "$quarantine/$rel" 2>/dev/null
    moved=$((moved + 1))
  done < <(nfs_unsafe_files "$share" "$uid" "$gid" -print0)
  chown -R "$uid:$gid" "$share" && chmod 700 "$share" || return 1
  tmp=$(mktemp) || return 1
  {
    awk -v p="$share" '$1 != p' /etc/exports 2>/dev/null
    # subtree_check: without it a forged file handle reaches any file on the same host file system.
    echo "$share ${subnet}.0/24(rw,sync,subtree_check,all_squash,anonuid=$uid,anongid=$gid)"
  } >"$tmp" &&
    cat "$tmp" >/etc/exports
  rc=$?
  rm -f "$tmp"
  NFS_QUARANTINED=$moved NFS_QUARANTINE_DIR=$quarantine
  [ "$rc" = 0 ] && { ! command_exists exportfs || exportfs -ra; }
}

check_vm_exists() {
  virsh dominfo -- "$1" >/dev/null 2>&1
}

vm_exists() { check_vm_exists "$@"; }

list_datacenter_vm_names() {
  list_datacenter_vms | awk -F': ' '{ gsub(/^ +| +$/, "", $1); print $1 }'
}

list_datacenter_vms() {
  virsh list --all | grep -E "(running|shut off)" | while read line; do
    vm=$(echo "$line" | awk '{print $2}')
    state=$(echo "$line" | awk '{print $3}')
    if [ -n "$vm" ] && [ "$vm" != "Name" ] && is_vm_in_network "$vm"; then
      printf "  %-15s: %s\n" "$vm" "$state"
    fi
  done
}

get_host_ip() {
  local ip
  ip=$(grep "^DATACENTER_IP=" "${1:-/etc/dcvm-install.conf}" 2>/dev/null | cut -d'=' -f2 | tr -d '"')
  echo "${ip:-$(detect_host_ip)}"
}

check_ping() {
  local ip="$1"
  ping -c 1 -W 2 "$ip" >/dev/null 2>&1
}

require_confirmation() {
  local message="$1"
  print_warning "$message"
  confirm_action "Are you sure?" || exit 130
}

# libvirt answers a shutdown through the guest agent only once the guest is off: a late answer counts as sent.
request_shutdown() {
  local rc=0
  timeout 5 virsh shutdown "$1" >/dev/null || rc=$?
  [ "$rc" = 124 ] || return "$rc"
}

# wait_shut_off <seconds> <vm>...: 0 all off, 1 not in time or not running, 130 when the caller went away.
# A guest that is still booting drops the power button, so the request goes again every 5 s.
wait_shut_off() {
  local ticks=$(($1 * 2)) i vm left rc=0
  shift
  for ((i = 0; ; i++)); do
    left=()
    for vm in "$@"; do
      case "$(get_vm_state "$vm")" in
      "shut off") ;;
      running)
        left+=("$vm")
        ((i == 0 || i % 10)) || virsh shutdown "$vm" --mode acpi >/dev/null 2>&1
        ;;
      "in shutdown") left+=("$vm") ;;
      *) rc=1 ;;
      esac
    done
    [ ${#left[@]} -gt 0 ] || return "$rc"
    # The service makes it when a caller without a terminal goes away.
    [ ! -e "${DCVM_CANCEL_FILE:-}" ] || return 130
    [ "$i" -lt "$ticks" ] || return 1
    set -- "${left[@]}"
    sleep 0.5
  done
}

# Sets STOPPED_HOW; 1 when the VM is still on.
stop_vm_gracefully() {
  local vm="$1" timeout="${2:-60}"
  STOPPED_HOW="shut down"
  [ "$(get_vm_state "$vm")" != "shut off" ] || return 0
  # Without the cancel file: a caller that went away must not cut the guest's time short.
  if request_shutdown "$vm" 2>/dev/null && DCVM_CANCEL_FILE="" wait_shut_off "$timeout" "$vm"; then
    return 0
  fi
  STOPPED_HOW="powered off (it did not shut down in ${timeout}s)"
  virsh destroy "$vm" >/dev/null 2>&1
  [ "$(get_vm_state "$vm")" = "shut off" ]
}

filter_lease_lines() {
  awk -v v="$1" -v f="$2" '
    function has_mac(h) {
      h = "[0-9a-f][0-9a-f]"
      return tolower($3) ~ ("^" h ":" h ":" h ":" h ":" h ":" h "$")
    }
    v != "" && has_mac() && tolower($f) == tolower(v)'
}

# Release the lease of MAC $1 and/or hostname $2 (whole field, any case) in
# libvirt's dnsmasq with dhcp_release, and drop it from the libvirt status
# file. libvirt runs dnsmasq with --leasefile-ro, so the status file is the
# only lease store, and SIGHUP does not drop leases. Never restarts the
# network; on a stopped network only the status file is edited, which dnsmasq
# reads when it starts. Runs under a lock so parallel cleanups do not undo
# each other's edits.
# Returns 0 when a lease was cleared, 1 when nothing matched (no MAC/host given, empty or missing status file, no matching entry), 2 on any failure (dhcp_release or jq missing, lock timeout, unreadable or unparseable status file, mktemp failure, status file write failed, dhcp_release failed, a matched lease without an IPv4 address or MAC).
cleanup_dhcp_lease() {
  local lock="${DNSMASQ_DIR:-/var/lib/libvirt/dnsmasq}/${BRIDGE_NAME}.dcvm.lock"
  if [ "$DRY_RUN" = true ] || ! command_exists flock || ! { : >>"$lock"; } 2>/dev/null; then
    cleanup_dhcp_lease_unlocked "$@"
    return
  fi
  # libvirt's lease helper locks its pidfile with fcntl, which flock does not share; the write order below keeps its write last.
  (
    flock -w 30 9 || {
      print_error "Timed out waiting for $lock"
      exit 2
    }
    cleanup_dhcp_lease_unlocked "$@"
  ) 9>>"$lock"
}

cleanup_dhcp_lease_unlocked() {
  local mac="${1,,}" host="${2,,}"
  # The guest picks its own DHCP hostname; with a MAC, a hostname match could free another VM's lease.
  [ -n "$mac" ] && host=""
  local status_file="${DNSMASQ_DIR:-/var/lib/libvirt/dnsmasq}/${BRIDGE_NAME}.status"
  local tmp matches lmac ip cid n released=0 skipped=0 active=true rc=0

  [ -z "$mac" ] && [ -z "$host" ] && return 1
  print_info "Clearing DHCP lease for MAC: ${mac:-unknown}, VM: ${2:-unknown}"

  if [ ! -s "$status_file" ]; then
    # Older versions left 0 bytes; jq-based readers need valid JSON (libvirt accepts both).
    [ "$DRY_RUN" != true ] && [ -f "$status_file" ] && printf '[]\n' >"$status_file"
    print_info "No matching DHCP lease found"
    return 1
  fi
  if ! command_exists jq; then
    print_error "jq not available; the lease is still listed in $status_file (install jq)"
    return 2
  fi
  if ! tmp=$(mktemp); then
    print_error "Could not create a temp file; $status_file left unchanged"
    return 2
  fi
  # shellcheck disable=SC2016 # jq variables
  local sel='(($mac != "" and ((."mac-address" // "") | ascii_downcase) == $mac) or
    ($host != "" and ((.hostname // "") | ascii_downcase) == $host))'
  if ! jq -e 'type == "array"' "$status_file" >/dev/null 2>&1 ||
    ! matches=$(jq -r --arg mac "$mac" --arg host "$host" ".[] | select($sel) | [(.\"mac-address\" // \"\"), (.\"ip-address\" // \"\"), (.\"client-id\" // \"\")] | @tsv" "$status_file" 2>/dev/null) ||
    ! jq --arg mac "$mac" --arg host "$host" "[.[] | select($sel | not)]" "$status_file" >"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    print_error "Could not parse $status_file; left unchanged"
    return 2
  fi
  if [ -z "$matches" ]; then
    rm -f "$tmp"
    print_info "No matching DHCP lease found"
    return 1
  fi
  # A stopped network has no dnsmasq to release from; dhcp_release would fail.
  [ "$(virsh net-info "$NETWORK_NAME" 2>/dev/null | awk '/^Active:/ { print $2 }')" = no ] && active=false
  if [ "$active" = true ] && ! command_exists dhcp_release; then
    rm -f "$tmp"
    print_error "dhcp_release not found; cannot release the lease in dnsmasq (install dnsmasq-utils on Debian, Ubuntu, Kali and Fedora, dnsmasq on Arch)"
    return 2
  fi

  if [ "$DRY_RUN" = true ]; then
    rm -f "$tmp"
    while IFS=$'\t' read -r lmac ip cid; do
      would "release the lease of ${ip:-no IP} (${lmac:-no MAC})"
    done <<<"$matches"
    return 0
  fi

  # Write the status file first: dnsmasq's release makes libvirt's lease
  # helper rewrite it, and that write must come last.
  n=$(($(jq length "$status_file") - $(jq length "$tmp")))
  if ! cat "$tmp" >"$status_file"; then
    rm -f "$tmp"
    print_error "Could not write $status_file; no lease was released"
    return 2
  fi
  rm -f "$tmp"
  if [ "$active" = false ]; then
    print_info "$NETWORK_NAME is not running; removed $n lease(s) from $status_file"
    return 0
  fi
  # With the client-id dnsmasq matches the lease exactly, even when the MAC holds several.
  while IFS=$'\t' read -r lmac ip cid; do
    if [[ ! "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [ -z "$lmac" ]; then
      skipped=$((skipped + 1))
    elif dhcp_release "$BRIDGE_NAME" "$ip" "$lmac" ${cid:+"$cid"} 2>/dev/null; then
      released=$((released + 1))
    else
      print_error "dhcp_release failed for $ip ($lmac); dnsmasq keeps it until it expires"
      rc=2
    fi
  done <<<"$matches"
  if [ "$skipped" -gt 0 ]; then
    print_error "$skipped lease(s) without an IPv4 address or MAC cannot be released with dhcp_release; dnsmasq keeps them until they expire"
    rc=2
  fi
  if [ "$rc" = 0 ]; then
    print_info "Released and removed $n lease(s) from $status_file"
  else
    print_info "Removed $n lease(s) from $status_file, $released released in dnsmasq"
  fi
  return "$rc"
}

# MACs (lower case) of every interface of every defined domain; fails when libvirt does not answer for any of them.
domain_macs() {
  local names d ifs
  names=$(virsh list --all --name 2>/dev/null) || return 1
  while read -r d; do
    [ -n "$d" ] || continue
    ifs=$(virsh domiflist -- "$d" 2>/dev/null) || return 1
    awk 'NR > 2 && $5 ~ /:/ { print tolower($5) }' <<<"$ifs"
  done <<<"$names"
}

# With the nf_tables backend even ebtables -L deletes and adds a rule in every chain, and libvirt, setting up a VM's filter at that moment, fails and takes the VM's port down for good.
libvirt_bridge_chains() {
  if command_exists nft && ebtables --version 2>/dev/null | grep -q nf_tables; then
    nft list table bridge nat 2>/dev/null
  else
    ebtables -t nat -L 2>/dev/null
  fi | awk '$1 == "chain" { c[++n] = $2 } $1 " " $2 == "Bridge chain:" { sub(/,$/, "", $3); c[++n] = $3 }
    { for (i = 1; i < NF; i++) if ($i == "jump" || $i == "-j") used[$(i + 1)] = 1 }
    # A port whose root chain nothing jumps to (ebtables -F) is not filtered.
    END { for (i = 1; i <= n; i++) if (c[i] !~ /^libvirt-[IO]-/ || c[i] in used) print c[i] }'
}

tap_up_on_bridge() {
  local link up='[<,]UP[,>]'
  link=$(ip -o link show dev "$1" 2>/dev/null)
  [[ "$link" == *" master $BRIDGE_NAME "* && "$link" =~ $up ]]
}

# libvirt takes a port down and off its bridge when its filter fails to apply; every later filter change on it then fails. Ports named in $1 count as detached too.
detached_taps() {
  local uuid f tap also=" ${1:-} "
  while read -r uuid; do
    [ -n "$uuid" ] && f=$(virsh dumpxml -- "$uuid" 2>/dev/null | grep -oE "<filterref filter=['\"]dcvm-(private|shared)['\"]") || continue
    for tap in $(virsh domiflist -- "$uuid" 2>/dev/null | awk -v n="$NETWORK_NAME" '$3 == n && $1 ~ /^[A-Za-z0-9_-]+$/ { print $1 }'); do
      # A link set down on purpose (domif-setlink) takes the host's port down too.
      { [[ "$also" != *" $tap "* ]] && tap_up_on_bridge "$tap"; } || grep -qw down <<<"$(virsh domif-getlink -- "$uuid" "$tap" 2>/dev/null)" || echo "$(virsh domname -- "$uuid" 2>/dev/null) $tap $uuid"
    done
  done < <(virsh list --uuid 2>/dev/null)
}

port_has_filter() {
  local chains
  chains=$(libvirt_bridge_chains)
  grep -qxF "libvirt-I-$1" <<<"$chains" && grep -qxF "libvirt-O-$1" <<<"$chains"
}

# Whether a detached port may go back on the bridge: libvirt's filter is still on it, unlike after a failed filter, and dcvm's tables are loaded.
port_still_filtered() {
  local link up='[<,]UP[,>]'
  link=$(ip -o link show dev "$1" 2>/dev/null)
  [[ "$link" =~ $up && "$link" != *" master "* ]] && vm_isolation_table_ok && port_has_filter "$1"
}

# A network that stopped and started again has a new bridge without the running VMs' ports; libvirt puts them back only when it restarts itself.
reattach_vm_ports() {
  local vm tap _
  while read -r vm tap _; do
    port_still_filtered "$tap" && ip link set "$tap" master "$BRIDGE_NAME" 2>/dev/null && echo "$vm"
  done < <(detached_taps)
  return 0
}

# The running VM's NIC on port $1 (domain XML on stdin) with a changed filter parameter, without which libvirt keeps the filter it failed to apply; $2 is the address its guest already has.
rebuilt_nic() {
  python3 -I -S -c '
import sys, time, xml.etree.ElementTree as ET
tap, ip = sys.argv[1:3]
for nic in ET.fromstring(sys.stdin.read()).findall("./devices/interface"):
    ref = nic.find("filterref")
    if nic.find("target") is None or nic.find("target").get("dev") != tap or ref is None:
        continue
    for p in ref.findall("parameter"):
        # libvirt learns only new leases, and the guest keeps the one it has.
        if p.get("name") == "DCVM_REBUILT" or (ip and p.get("name") == "CTRL_IP_LEARNING"):
            ref.remove(p)
    if ip and not [p for p in ref.findall("parameter") if p.get("name") == "IP"]:
        ET.SubElement(ref, "parameter", {"name": "IP", "value": ip})
    ET.SubElement(ref, "parameter", {"name": "DCVM_REBUILT", "value": str(time.time_ns())})
    print(ET.tostring(nic, encoding="unicode"))
' "$1" "$2"
}

# VMs' ports that are down, by dcvm's saved tables, as libvirt may not answer.
down_vm_ports() {
  local tap link up='[<,]UP[,>]'
  for tap in $(grep -E '^add element bridge dcvm port_mac ' "$DCVM_ISOLATION_NFT" 2>/dev/null | grep -oE '"(dc|vnet)[0-9a-f]+"' | tr -d '"' | sort -u); do
    link=$(ip -o link show dev "$tap" 2>/dev/null)
    [ -z "$link" ] || [[ "$link" =~ $up ]] || echo "$tap"
  done
}

# A starting libvirt gives up when the port of a VM whose address it learns is down ("That device is not up"), and starts over forever. Up, but blocked by dcvm's table, the ports don't stop it.
raise_down_ports() {
  local tap
  vm_isolation_table_ok || return 0
  for tap in $(down_vm_ports); do
    nft add element bridge dcvm cut "{ \"$tap\" }" 2>/dev/null && ip link set "$tap" up 2>/dev/null && echo "$tap"
  done
  return 0
}

lower_ports() {
  local tap
  for tap; do
    ip link set "$tap" down 2>/dev/null
    nft delete element bridge dcvm cut "{ \"$tap\" }" 2>/dev/null
  done
  return 0
}

# With modular daemons virtqemud answers without virtnwfilterd.
libvirt_answers() {
  timeout 15 virsh list >/dev/null 2>&1 && timeout 15 virsh nwfilter-dumpxml dcvm-shared >/dev/null 2>&1
}

# Gets a libvirt that a down port keeps from starting going again, and names the ports; status 1 when that was not it.
revive_libvirt() (
  [ -n "$(down_vm_ports)" ] && ! libvirt_answers || exit 1
  locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks} raised=""
  mkdir -p -m 700 "$locks" && exec {lockfd}>>"$locks/nic-filters" && flock -w 300 "$lockfd" || exit 1
  # shellcheck disable=SC2086 # word list
  trap 'lower_ports $raised; exit 130' INT TERM HUP
  raised=$(raise_down_ports)
  [ -n "$raised" ] || exit 1
  systemctl reset-failed libvirtd.service virtqemud.service virtnwfilterd.service >/dev/null 2>&1
  end=$((SECONDS + 300))
  until libvirt_answers || [ "$SECONDS" -ge "$end" ]; do sleep 1; done
  # shellcheck disable=SC2086 # word list
  lower_ports $raised
  paste -sd ' ' - <<<"$raised"
  libvirt_answers
)

# Has libvirt build the filter of each port it took down again, and names the VMs that got their network back. dcvm's bridge table drops all of a port's frames until its filter is there; a port that gets none goes down again. Ports named in $1 are built again even if up: a starting libvirt raises them, but lets only DHCP through until the guest renews its lease.
rebuild_vm_ports() (
  locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks} tap="" relink=""
  vm_isolation_table_ok && ports=$(detached_taps "${1:-}") && [ -n "$ports" ] || exit 0
  # A refresh empties the cut set, so not beside one.
  mkdir -p -m 700 "$locks" && exec {lockfd}>>"$locks/nic-filters" && flock -w 900 "$lockfd" && tmp=$(mktemp) || exit 0
  links_up() {
    while read -r uuid mac; do
      [ -z "$uuid" ] || virsh domif-setlink -- "$uuid" "$mac" up
    done <<<"$relink"
  } >/dev/null 2>&1
  trap '[ -z "$tap" ] || lower_ports "$tap"; links_up; rm -f "$tmp"; exit 130' INT TERM HUP
  leases=$(virsh net-dhcp-leases "$NETWORK_NAME" 2>/dev/null | awk '$4 == "ipv4" { sub(/\/.*/, "", $5); print tolower($3), $5 }')
  macs=$(domain_macs) || macs=""
  # A VM still starting is paused, and its port not up yet.
  while read -r vm tap uuid; do
    [ -n "$tap" ] && [ "$(get_vm_state "$uuid")" = running ] && { [[ " ${1:-} " == *" $tap "* ]] || ! port_still_filtered "$tap"; } || continue
    mac=$(virsh domiflist -- "$uuid" 2>/dev/null | awk -v t="$tap" '$1 == t { print tolower($5) }')
    addr=""
    [ "$(grep -cxF -- "$mac" <<<"$macs")" != 1 ] || addr=$(awk -v m="$mac" '$1 == m { n++; a = $2 } END { if (n == 1) print a }' <<<"$leases")
    valid_vm_ip "$addr" || addr=""
    built=""
    # Again, as another firewall change at the same moment makes libvirt's ebtables calls fail.
    for _ in 1 2 3; do
      nft add element bridge dcvm cut "{ \"$tap\" }" 2>/dev/null || break
      if ip link set "$tap" master "$BRIDGE_NAME" 2>/dev/null && ip link set "$tap" up 2>/dev/null &&
        virsh dumpxml -- "$uuid" 2>/dev/null | rebuilt_nic "$tap" "$addr" >"$tmp" && [ -s "$tmp" ] &&
        virsh update-device --live -- "$uuid" "$tmp" >/dev/null 2>&1 && tap_up_on_bridge "$tap" && port_has_filter "$tap"; then
        built=1
        break
      fi
      ip link set "$tap" down 2>/dev/null
    done
    [ -n "$built" ] || { lower_ports "$tap" && continue; }
    nft delete element bridge dcvm cut "{ \"$tap\" }" 2>/dev/null
    echo "$vm"
    # Without an address the guest must ask DHCP again; a link cut makes it.
    grep -qF CTRL_IP_LEARNING "$tmp" && virsh domif-setlink -- "$uuid" "$mac" down >/dev/null 2>&1 && relink+="$uuid $mac"$'\n'
  done <<<"$ports"
  # NetworkManager ignores a link cut shorter than 4 s.
  [ -z "$relink" ] || { sleep 5 && links_up; }
  rm -f "$tmp"
)

start_dcvm_network() {
  virsh net-start "$NETWORK_NAME" >/dev/null 2>&1 || return 1
  reattach_vm_ports >/dev/null
}

# Status-file leases whose MAC belongs to no defined domain, whatever the guest
# calls itself; by hostname only when the lease has no MAC. One line each:
# mac, ip, hostname, reason separated by | (dnsmasq allows no | in hostnames).
stale_leases() {
  local status="${DNSMASQ_DIR:-/var/lib/libvirt/dnsmasq}/${BRIDGE_NAME}.status" macs vms
  macs=$(domain_macs) || return 1
  vms=$(virsh list --all --name 2>/dev/null | tr '[:upper:]' '[:lower:]')
  [ -s "$status" ] || return 0
  # shellcheck disable=SC2016 # jq variables
  jq -r --arg macs "$macs" --arg vms "$vms" --argjson now "$(date +%s)" '
    ($macs | split("\n")) as $m | ($vms | split("\n")) as $v | . as $all | .[]
    | ((."mac-address" // "") | ascii_downcase) as $mac | ((.hostname // "") | ascii_downcase) as $h
    | select(if $mac != "" then ($m | index($mac)) == null
      else $h != "" and ($v | index($h)) == null
        and ([$all[] | select((."mac-address" // "") != "" and ((.hostname // "") | ascii_downcase) == $h)] | length) == 0 end)
    | [$mac, (."ip-address" // ""), (.hostname // ""),
      ((if $mac != "" then "no VM has this MAC" else "no VM named \(.hostname)" end)
        + (if (."expiry-time" // 0) < $now then ", expired" else "" end))] | join("|")' "$status"
}

interactive_prompt_memory_common() {
  local var_name="${1:-VM_MEMORY}"
  local host_mem=$(free -m | awk '/^Mem:/ {print $2}')
  local max_mem=$((host_mem * 75 / 100))
  local result=""

  while true; do
    read -p "Memory in MB (available: ${host_mem}MB, recommended max: ${max_mem}MB) [2048]: " result || no_input
    result=${result:-2048}
    if [[ ! "$result" =~ ^[0-9]+$ ]]; then
      print_error "Memory must be a number"
      continue
    fi
    if [ "$result" -lt 512 ]; then
      print_error "Memory must be at least 512MB"
      continue
    fi
    if [ "$result" -gt "$max_mem" ]; then
      print_warning "Requested ${result}MB exceeds recommended ${max_mem}MB"
      read -p "Continue anyway? (y/N): " cont || no_input
      [[ ! "$cont" =~ ^[Yy]$ ]] && continue
    fi
    break
  done
  printf -v "$var_name" '%s' "$result"
}

interactive_prompt_cpus_common() {
  local var_name="${1:-VM_CPUS}"
  local host_cpus=$(nproc)
  local max_cpus=$((host_cpus > 1 ? host_cpus - 1 : 1))
  local result=""

  while true; do
    read -p "Number of CPUs (available: ${host_cpus}, recommended max: ${max_cpus}) [2]: " result || no_input
    result=${result:-2}
    if [[ ! "$result" =~ ^[0-9]+$ ]]; then
      print_error "CPU count must be a number"
      continue
    fi
    if [ "$result" -lt 1 ]; then
      print_error "CPU count must be at least 1"
      continue
    fi
    if [ "$result" -gt "$max_cpus" ]; then
      print_warning "Requested ${result} CPUs exceeds recommended ${max_cpus}"
      read -p "Continue anyway? (y/N): " cont || no_input
      [[ ! "$cont" =~ ^[Yy]$ ]] && continue
    fi
    break
  done
  printf -v "$var_name" '%s' "$result"
}

interactive_prompt_disk_common() {
  local var_name="${1:-VM_DISK_SIZE}"
  local result=""

  while true; do
    read -p "Disk size (formats: 20G, 512M, 1T) [20G]: " result || no_input
    result=${result:-20G}
    result=${result^^}
    if [[ ! "$result" =~ ^[0-9]+[GMT]$ ]]; then
      print_error "Invalid format. Use number + G/M/T (e.g., 20G, 512M, 1T)"
      continue
    fi
    local size_num=$(echo "$result" | sed 's/[GMT]$//')
    local size_unit=$(echo "$result" | sed 's/^[0-9]*//')
    case "$size_unit" in
    "M") [ "$size_num" -lt 100 ] && {
      print_error "Minimum disk size is 100M"
      continue
    } ;;
    "G") [ "$size_num" -lt 1 ] || [ "$size_num" -gt 1000 ] && {
      print_error "Disk size must be between 1G and 1000G"
      continue
    } ;;
    "T") [ "$size_num" -gt 10 ] && {
      print_error "Maximum disk size is 10T"
      continue
    } ;;
    esac
    break
  done
  printf -v "$var_name" '%s' "$result"
}

detect_host_ip() {
  local host_ip=""
  local subnet="${NETWORK_SUBNET:-10.10.10}"
  local subnet_re="${subnet//./\\.}"
  for interface in eth0 ens3 ens18 enp0s3 wlan0; do
    host_ip=$(ip addr show "$interface" 2>/dev/null | grep 'inet ' | awk '{print $2}' | cut -d'/' -f1 | head -1)
    [ -n "$host_ip" ] && [[ ! "$host_ip" =~ ^127\. ]] && [[ ! "$host_ip" =~ ^${subnet_re}\. ]] && break
  done
  [ -z "$host_ip" ] && host_ip=$(ip route get 8.8.8.8 2>/dev/null | awk '{print $7; exit}')
  [ -z "$host_ip" ] && host_ip="YOUR_HOST_IP"
  echo "$host_ip"
}

get_fix_lock_script_path() {
  local script_dir="${1:-}"
  if [ -n "$script_dir" ] && [ -f "$script_dir/../utils/fix-lock.sh" ]; then
    echo "$script_dir/../utils/fix-lock.sh"
  elif [ -f "/usr/local/lib/dcvm/utils/fix-lock.sh" ]; then
    echo "/usr/local/lib/dcvm/utils/fix-lock.sh"
  else
    echo ""
  fi
}

validate_ip_in_subnet() {
  local ip="$1"
  local subnet="${NETWORK_SUBNET:-10.10.10}"
  local subnet_re="${subnet//./\\.}"

  if ! valid_ipv4 "$ip"; then
    print_error "Invalid IP address: $ip (four numbers 0-255, no leading zeros)"
    return 1
  fi
  local oct4="${ip##*.}"

  if [[ ! "$ip" =~ ^${subnet_re}\. ]]; then
    print_error "IP address $ip is not in subnet ${subnet}.0/24"
    print_info "Valid range: ${subnet}.2 - ${subnet}.254"
    return 1
  fi

  if [ "$oct4" -lt 2 ] || [ "$oct4" -gt 254 ]; then
    print_error "Last octet must be between 2-254 (1 is gateway, 255 is broadcast)"
    return 1
  fi

  return 0
}

default_username() {
  local os_choice="$1"
  os_choice=$(echo "$os_choice" | sed 's/[0-9.].*$//')
  local os_list=("ubuntu" "debian" "archlinux" "kali" "fedora")
  if [[ " ${os_list[*]} " == *" $os_choice "* ]]; then
    echo "$os_choice"
  else
    echo "osadmin" # cannot use admin because its reserved in some OSes
  fi
}

export -f print_info print_success print_warning print_error print_status ui_quiet ui_title ui_step ui_run ui_box ui_next ui_table
export -f log log_to_file
export -f load_dcvm_config require_root check_permissions command_exists check_dependencies
export -f validate_vm_name validate_vm_name_list validate_package_list trim_whitespace validate_username validate_password
export -f vm_exists get_vm_state get_vm_ip get_vm_ip_trusted get_vm_mac vm_network_macs get_vm_disk_path get_vm_username valid_ipv4 valid_vm_ip
export -f safe_vm_name registry_file registry_get caller_uid caller_user caller_role vm_owner_uid vm_visible
export -f read_password generate_password_hash
export -f format_bytes create_dir_safe confirm_action
export -f get_host_info
export -f check_port_connectivity check_port_forward libvirt_nft_rejects_forwards is_vm_in_network get_port_mappings_file read_port_mappings
export -f check_vm_exists list_datacenter_vms get_host_ip check_ping require_confirmation
export -f stop_vm_gracefully request_shutdown wait_shut_off
export -f detect_host_ip get_fix_lock_script_path
export -f filter_lease_lines cleanup_dhcp_lease cleanup_dhcp_lease_unlocked
export -f validate_ip_in_subnet
export -f interactive_prompt_memory_common interactive_prompt_cpus_common interactive_prompt_disk_common default_username
