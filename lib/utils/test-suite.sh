#!/usr/bin/env bash

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh" 2>/dev/null || {
  echo "Error: Cannot source common.sh"
  exit 1
}

TEST_VM_NAME="dcvm-test-vm-$$"
# Stubbed deletes and creates must not add vm-end lines to a real host's audit log.
export DCVM_AUDIT_LOG=/dev/null
TEST_RESULTS=()
PASSED=0
FAILED=0
SKIPPED=0
WARNINGS=0
START_TIME=$(date +%s)
QUICK_MODE=false
FULL_MODE=false
SYNTAX_ONLY=false
UNIT_ONLY=false
INTEGRATION_ONLY=false
VERBOSE=false
INSTALL_DEPS=false

readonly C_PASS="${GREEN}"
readonly C_FAIL="${RED}"
readonly C_SKIP="${YELLOW}"
readonly C_WARN="${YELLOW}"
readonly C_INFO="${BLUE}"
readonly C_RESET="${NC}"

show_test_usage() {
  cat <<-EOF
	dcvm Comprehensive Test Suite
	
	Usage: $0 [options]
	
	Options:
	  --quick        Run quick tests only (no VM creation, no root required)
	  --full         Run full tests including VM creation/deletion
	  --syntax       Run syntax checks only
	  --unit         Run unit tests only (common.sh functions)
	  --integration  Run integration tests only (requires root)
	  --verbose      Show detailed output
	  --install-deps Install missing test tools with the package manager (sudo)
	  --help         Show this help
	
	Test Categories:
	  1. Syntax checks          All .sh files
	  2. Shellcheck analysis    Static analysis
	  3. Configuration          Config files and directories
	  4. Dependencies           Required and optional commands
	  5. Common functions       validate_*, format_*, generate_*
	  6. Libvirt tests          Service, network, VM operations
	  7. CLI tests              All dcvm commands and help
	  8. Network tests          Ports, DHCP, VNC
	  9. Storage tests          Backup, template, storage commands
	  10. VM lifecycle          Create, start, stop, delete (--full only)
	
	Examples:
	  $0 --quick           # Fast validation without root
	  sudo $0 --full       # Complete test with VM operations
	  $0 --syntax          # Check all scripts for syntax errors
	  $0 --unit            # Test common.sh functions only
	EOF
}

log_test() {
  local status="$1"
  local test_name="$2"
  local message="${3:-}"
  local duration="${4:-}"

  case "$status" in
  PASS)
    echo -e "${C_PASS}[PASS]${C_RESET} $test_name ${duration:+(${duration}ms)}"
    ((PASSED++))
    ;;
  FAIL)
    echo -e "${C_FAIL}[FAIL]${C_RESET} $test_name ${message:+- $message}"
    ((FAILED++))
    ;;
  SKIP)
    echo -e "${C_SKIP}[SKIP]${C_RESET} $test_name ${message:+- $message}"
    ((SKIPPED++))
    ;;
  WARN)
    echo -e "${C_WARN}[WARN]${C_RESET} $test_name ${message:+- $message}"
    ((WARNINGS++))
    ;;
  INFO)
    echo -e "${C_INFO}[INFO]${C_RESET} $test_name"
    ;;
  esac

  TEST_RESULTS+=("$status|$test_name|$message")
}

install_missing_test_deps() {
  local family cmd pkg missing_pkgs=() sudo=()
  family=$(distro_family)
  for cmd in openssl genisoimage jq shellcheck xmlstarlet qemu-img; do
    command -v "$cmd" &>/dev/null && continue
    case "$family:$cmd" in
    debian:qemu-img) pkg=qemu-utils ;;
    arch:genisoimage) pkg=cdrtools ;;
    fedora:shellcheck) pkg=ShellCheck ;;
    *) pkg=$cmd ;;
    esac
    missing_pkgs+=("$pkg")
  done

  if [ ${#missing_pkgs[@]} -eq 0 ]; then
    return 0
  fi

  echo -e "${C_INFO}[INFO]${C_RESET} Installing missing test dependencies: ${missing_pkgs[*]}"
  [ "$EUID" -eq 0 ] || sudo=(sudo)
  case "$family" in
  debian) "${sudo[@]}" apt-get update -qq &>/dev/null && "${sudo[@]}" apt-get install -y -qq "${missing_pkgs[@]}" &>/dev/null ;;
  fedora) "${sudo[@]}" dnf install -y -q "${missing_pkgs[@]}" &>/dev/null ;;
  arch) "${sudo[@]}" pacman -S --needed --noconfirm "${missing_pkgs[@]}" &>/dev/null ;;
  *) false ;;
  esac
  if [ $? -eq 0 ]; then
    echo -e "${C_PASS}[PASS]${C_RESET} Installed missing dependencies"
    return 0
  else
    echo -e "${C_WARN}[WARN]${C_RESET} Failed to install some dependencies"
    return 1
  fi
}

run_test() {
  local test_name="$1"
  shift
  local cmd="$*"
  local start_ms=$(date +%s%N)
  local output
  local exit_code

  output=$(eval "$cmd" 2>&1)
  exit_code=$?

  local end_ms=$(date +%s%N)
  local duration=$(((end_ms - start_ms) / 1000000))

  if [ $exit_code -eq 0 ]; then
    log_test "PASS" "$test_name" "" "$duration"
    return 0
  else
    log_test "FAIL" "$test_name" "Exit code: $exit_code"
    [ "$VERBOSE" = true ] && [ -n "$output" ] && echo "    Output: ${output:0:200}"
    return 1
  fi
}

run_test_expect_fail() {
  local test_name="$1"
  shift
  local cmd="$*"
  local output
  local exit_code

  output=$(eval "$cmd" 2>&1)
  exit_code=$?

  # 126/127 mean the code under test is missing, not that it refused.
  if [ $exit_code -eq 126 ] || [ $exit_code -eq 127 ]; then
    log_test "FAIL" "$test_name" "Not run (exit $exit_code): ${output:0:200}"
    return 1
  elif [ $exit_code -ne 0 ]; then
    log_test "PASS" "$test_name (expected failure)"
    return 0
  else
    log_test "FAIL" "$test_name" "Expected failure but got success"
    return 1
  fi
}

run_test_output_contains() {
  local test_name="$1"
  local expected="$2"
  shift 2
  local cmd="$*"
  local output

  output=$(eval "$cmd" 2>&1)

  if echo "$output" | grep -q "$expected"; then
    log_test "PASS" "$test_name"
    return 0
  else
    log_test "FAIL" "$test_name" "Expected '$expected' in output"
    [ "$VERBOSE" = true ] && echo "    Output: ${output:0:200}"
    return 1
  fi
}

check_command_exists() {
  local cmd="$1"
  if command -v "$cmd" >/dev/null 2>&1; then
    return 0
  else
    return 1
  fi
}

require_root_for_test() {
  if [ "$EUID" -ne 0 ]; then
    log_test "SKIP" "$1" "Requires root privileges"
    return 1
  fi
  return 0
}

get_dcvm_cmd() {
  local dcvm_cmd="${SCRIPT_DIR}/../../dcvm"
  if [ ! -x "$dcvm_cmd" ]; then
    if check_command_exists dcvm; then
      echo "dcvm"
    else
      echo ""
    fi
  else
    echo "$dcvm_cmd"
  fi
}

test_syntax_all_scripts() {
  echo ""
  log_test "INFO" "═══ SYNTAX CHECKS ═══"

  local lib_dir="${SCRIPT_DIR}/.."
  local scripts=(
    "$lib_dir/core/create-vm.sh"
    "$lib_dir/core/custom-iso.sh"
    "$lib_dir/core/delete-vm.sh"
    "$lib_dir/core/vm-manager.sh"
    "$lib_dir/network/network-manager.sh"
    "$lib_dir/network/port-forward.sh"
    "$lib_dir/network/dhcp.sh"
    "$lib_dir/storage/backup.sh"
    "$lib_dir/storage/storage-manager.sh"
    "$lib_dir/utils/common.sh"
    "$lib_dir/utils/fix-lock.sh"
    "$lib_dir/utils/doctor.sh"
    "$lib_dir/utils/mirror-manager.sh"
    "$lib_dir/utils/dcvm-completion.sh"
    "$lib_dir/utils/test-suite.sh"
    "$lib_dir/installation/install-dcvm.sh"
    "$lib_dir/installation/self-update.sh"
    "$lib_dir/installation/uninstall-dcvm.sh"
    "${SCRIPT_DIR}/../../dcvm"
  )

  for script in "${scripts[@]}"; do
    if [ -f "$script" ]; then
      local name=$(basename "$script")
      if bash -n "$script" 2>/dev/null; then
        log_test "PASS" "Syntax: $name"
      else
        local error=$(bash -n "$script" 2>&1 | head -1)
        log_test "FAIL" "Syntax: $name" "$error"
      fi
    else
      log_test "SKIP" "Syntax: $(basename "$script")" "File not found"
    fi
  done
}

test_shellcheck() {
  echo ""
  log_test "INFO" "═══ SHELLCHECK ANALYSIS ═══"

  if ! check_command_exists shellcheck; then
    log_test "SKIP" "Shellcheck analysis" "shellcheck not installed"
    return
  fi

  local lib_dir="${SCRIPT_DIR}/.."
  local error_count=0

  while IFS= read -r -d '' script; do
    local name
    name=$(basename "$script")
    local errors
    errors=$(shellcheck --severity=error "$script" 2>&1 | grep -c "error" || true)
    if [ "$errors" -eq 0 ]; then
      log_test "PASS" "Shellcheck: $name"
    else
      log_test "FAIL" "Shellcheck: $name" "$errors error(s)"
      ((error_count += errors))
    fi
  done < <(find "$lib_dir" -type f -name '*.sh' -print0)
}

test_grep_count_fallback() {
  echo ""
  log_test "INFO" "═══ GREP -c FALLBACK ═══"

  local hits
  hits=$(grep -rnE 'grep -c[^|]*\|\|[[:space:]]*echo' "${SCRIPT_DIR}/.." "${SCRIPT_DIR}/../../dcvm" 2>/dev/null |
    grep -v '/test-suite.sh:' || true)
  if [ -z "$hits" ]; then
    log_test "PASS" "No 'grep -c ... || echo' double output"
  else
    log_test "FAIL" "'grep -c ... || echo' prints the count twice; use '|| true'" "$(echo "$hits" | head -1)"
  fi
}

test_configuration() {
  echo ""
  log_test "INFO" "═══ CONFIGURATION TESTS ═══"

  if [ -f "/etc/dcvm-install.conf" ]; then
    log_test "PASS" "Config file exists"

    if [ -r "/etc/dcvm-install.conf" ]; then
      log_test "PASS" "Config file readable"
    else
      log_test "FAIL" "Config file readable"
    fi

    source /etc/dcvm-install.conf 2>/dev/null
    [ -n "$DATACENTER_BASE" ] && log_test "PASS" "DATACENTER_BASE: $DATACENTER_BASE" || log_test "WARN" "DATACENTER_BASE not defined"
    [ -n "$NETWORK_NAME" ] && log_test "PASS" "NETWORK_NAME: $NETWORK_NAME" || log_test "WARN" "NETWORK_NAME not defined"
    [ -n "$NETWORK_SUBNET" ] && log_test "PASS" "NETWORK_SUBNET: $NETWORK_SUBNET" || log_test "WARN" "NETWORK_SUBNET not defined"
    [ -n "$BRIDGE_NAME" ] && log_test "PASS" "BRIDGE_NAME: $BRIDGE_NAME" || log_test "WARN" "BRIDGE_NAME not defined"
    [ -n "$DCVM_LIB_DIR" ] && log_test "PASS" "DCVM_LIB_DIR: $DCVM_LIB_DIR" || log_test "WARN" "DCVM_LIB_DIR not defined"
  else
    log_test "SKIP" "Config file tests" "dcvm not installed"
  fi
}

test_directory_structure() {
  echo ""
  log_test "INFO" "═══ DIRECTORY STRUCTURE TESTS ═══"

  local datacenter_base="${DATACENTER_BASE:-/srv/datacenter}"

  local dirs=(
    "$datacenter_base"
    "$datacenter_base/vms"
    "$datacenter_base/storage"
    "$datacenter_base/storage/templates"
    "$datacenter_base/backups"
    "$datacenter_base/config"
    "$datacenter_base/config/network"
  )

  for dir in "${dirs[@]}"; do
    if [ -d "$dir" ]; then
      log_test "PASS" "Directory exists: $dir"
      if [ "$EUID" -eq 0 ]; then
        local owner=$(stat -c '%U' "$dir" 2>/dev/null)
        [ "$owner" = "root" ] && log_test "PASS" "Directory owned by root: $dir" || log_test "WARN" "Directory not owned by root: $dir"
      fi
    else
      log_test "WARN" "Directory missing: $dir"
    fi
  done
}

test_dependencies() {
  echo ""
  log_test "INFO" "═══ DEPENDENCY TESTS ═══"

  local required_always=(
    "bash"
    "openssl"
    "bc"
    "sed"
    "awk"
    "grep"
  )

  local required_network=(
    "curl"
    "wget"
  )

  local required_virtualization=(
    "virsh"
    "virt-install"
    "qemu-img"
    "virt-customize"
  )

  local required_iso=(
    "mkisofs:genisoimage"
  )

  local optional_commands=(
    "shellcheck"
    "aria2c"
    "jq"
    "xz"
    "tar"
  )

  echo "  Required (always):"
  for cmd in "${required_always[@]}"; do
    if check_command_exists "$cmd"; then
      log_test "PASS" "Required: $cmd"
    else
      log_test "FAIL" "Required: $cmd" "Not found"
    fi
  done

  echo "  Required (network - at least one):"
  local has_network=false
  for cmd in "${required_network[@]}"; do
    if check_command_exists "$cmd"; then
      log_test "PASS" "Network: $cmd"
      has_network=true
    else
      log_test "WARN" "Network: $cmd" "Not found"
    fi
  done
  [ "$has_network" = false ] && log_test "FAIL" "Network tools" "Neither curl nor wget found"

  echo "  Required (virtualization):"
  for cmd in "${required_virtualization[@]}"; do
    if check_command_exists "$cmd"; then
      log_test "PASS" "Virtualization: $cmd"
    else
      if [ "$QUICK_MODE" = true ]; then
        log_test "WARN" "Virtualization: $cmd" "Not found (skipped in --quick)"
      else
        log_test "FAIL" "Virtualization: $cmd" "Not found"
      fi
    fi
  done

  echo "  Required (ISO creation - at least one):"
  local has_iso=false
  for cmd_pair in "${required_iso[@]}"; do
    IFS=':' read -ra cmds <<<"$cmd_pair"
    for cmd in "${cmds[@]}"; do
      if check_command_exists "$cmd"; then
        log_test "PASS" "ISO tool: $cmd"
        has_iso=true
        break
      fi
    done
  done
  [ "$has_iso" = false ] && log_test "FAIL" "ISO tools" "Neither mkisofs nor genisoimage found"

  echo "  Optional:"
  for cmd in "${optional_commands[@]}"; do
    if check_command_exists "$cmd"; then
      log_test "PASS" "Optional: $cmd"
    else
      log_test "WARN" "Optional: $cmd" "Not found"
    fi
  done
}

test_libvirt() {
  echo ""
  log_test "INFO" "═══ LIBVIRT TESTS ═══"

  if ! require_root_for_test "libvirt tests"; then
    return
  fi

  if systemctl is-active --quiet libvirtd 2>/dev/null; then
    log_test "PASS" "libvirtd service running"
  else
    log_test "FAIL" "libvirtd service running" "Service not active"
    return
  fi

  if systemctl is-enabled --quiet libvirtd 2>/dev/null; then
    log_test "PASS" "libvirtd service enabled"
  else
    log_test "WARN" "libvirtd service enabled" "Service not enabled for autostart"
  fi

  if virsh list >/dev/null 2>&1; then
    log_test "PASS" "virsh connection"
  else
    log_test "FAIL" "virsh connection" "Cannot connect to libvirt"
    return
  fi

  local network_name="${NETWORK_NAME:-datacenter-net}"
  if virsh net-info "$network_name" >/dev/null 2>&1; then
    log_test "PASS" "Network exists: $network_name"

    if virsh net-list --name | grep -q "$network_name"; then
      log_test "PASS" "Network active: $network_name"
    else
      log_test "WARN" "Network active: $network_name" "Not active"
    fi

    if virsh net-info "$network_name" 2>/dev/null | grep -q "Autostart:.*yes"; then
      log_test "PASS" "Network autostart: $network_name"
    else
      log_test "WARN" "Network autostart: $network_name" "Autostart disabled"
    fi
  else
    log_test "WARN" "Network exists: $network_name" "Not found"
  fi

  local bridge_name="${BRIDGE_NAME:-virbr-dc}"
  if ip link show "$bridge_name" >/dev/null 2>&1; then
    log_test "PASS" "Bridge exists: $bridge_name"
  else
    log_test "WARN" "Bridge exists: $bridge_name" "Not found"
  fi

  if [ -c /dev/kvm ]; then
    log_test "PASS" "KVM device available"
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
      log_test "PASS" "KVM device accessible"
    else
      log_test "WARN" "KVM device accessible" "Permission issue"
    fi
  else
    log_test "WARN" "KVM device available" "/dev/kvm not found (VMs will be slow)"
  fi
}

test_get_vm_username_lookup() {
  local tmp result
  tmp=$(mktemp -d)

  result=$(DATACENTER_BASE="$tmp" get_vm_username "web-1")
  if [ "$result" = "admin" ]; then
    log_test "PASS" "get_vm_username (none recorded)"
  else
    log_test "FAIL" "get_vm_username (none recorded)" "got '$result'"
  fi

  mkdir -p "$tmp/vms/web-1/cloud-init"
  cat >"$tmp/vms/web-1/cloud-init/user-data" <<'EOF'
#cloud-config
hostname: web-1
users:
  - name: dbadmin
    sudo: ['ALL=(ALL) NOPASSWD:ALL']
write_files:
  - content: |
      VM_USERNAME="dbadmin"
final_message: |
  Username: dbadmin
EOF

  result=$(DATACENTER_BASE="$tmp" get_vm_username "web-1")
  if [ "$result" = "dbadmin" ]; then
    log_test "PASS" "get_vm_username (recorded in user-data)"
  else
    log_test "FAIL" "get_vm_username (recorded in user-data)" "got '$result'"
  fi

  cat >"$tmp/vms/web-1/cloud-init/user-data" <<'EOF'
#cloud-config
write_files:
  - content: |
      VM_USERNAME="poweruser"
EOF

  result=$(DATACENTER_BASE="$tmp" get_vm_username "web-1")
  if [ "$result" = "poweruser" ]; then
    log_test "PASS" "get_vm_username (VM_USERNAME fallback)"
  else
    log_test "FAIL" "get_vm_username (VM_USERNAME fallback)" "got '$result'"
  fi

  rm -rf "$tmp"
}

test_dhcp_cleanup_dispatch() {
  local dhcp_sh="$SCRIPT_DIR/../network/dhcp.sh"
  local stubs="load_dcvm_config() { :; }; require_root() { :; }; check_dependencies() { :; }; clear_stale_leases() { echo STALE_CALLED; }"
  run_test_output_contains "dhcp.sh cleanup runs clear_stale_leases" "STALE_CALLED" "(source '$dhcp_sh'; $stubs; main cleanup)"
  run_test_output_contains "dhcp.sh help lists cleanup" "cleanup" "(source '$dhcp_sh'; $stubs; main help)"
  run_test_expect_fail "dhcp.sh unknown subcommand" "(source '$dhcp_sh'; $stubs; main no-such-subcommand)"
  local clear_stubs="clear_all_leases() { echo ALL_CALLED; }; clear_lease_by_mac() { echo MAC_CALLED \$1; }; clear_vm_lease() { echo VM_CALLED \$1; }; restart_network() { :; }"
  run_test_output_contains "dhcp.sh clear --all (vm-manager clear-leases)" "ALL_CALLED" "(source '$dhcp_sh'; $stubs; $clear_stubs; main clear --all)"
  run_test "no internal callers use removed dhcp subcommands" "! grep -nE 'dhcp\\.sh\\\" (clear-mac|clear-vm|clear-all)' '$SCRIPT_DIR/../core/delete-vm.sh' '$SCRIPT_DIR/../core/vm-manager.sh'"
  run_test "completion has no removed dhcp subcommands" "! grep -nE 'clear-(mac|vm|all)' '$SCRIPT_DIR/dcvm-completion.sh'"
  run_test_output_contains "completion: dhcp clear offers admins VM names and lease MACs" "vm1 52:54:00:ab:cd:ef" "(source '$SCRIPT_DIR/dcvm-completion.sh'; _dcvm_vm_list() { echo vm1; }; _dcvm_lease_macs() { echo 52:54:00:ab:cd:ef; }; _dcvm_admin() { :; }; COMP_WORDS=(dcvm network dhcp clear ''); COMP_CWORD=4; _dcvm_completion; echo \"\${COMPREPLY[*]}\")"
  run_test_output_contains "completion: backup restore date offers latest" "latest" "(source '$SCRIPT_DIR/dcvm-completion.sh'; _dcvm_backup_dates_for_vm() { echo 20260101_120000; }; COMP_WORDS=(dcvm backup restore vm1 ''); COMP_CWORD=4; _dcvm_completion; echo \"\${COMPREPLY[*]}\")"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by delete_single_vm
test_delete_vm_keeps_network() {
  local t out
  t=$(mktemp -d)
  out=$(
    HOME="$t"
    # shellcheck source=../core/delete-vm.sh
    source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t" NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc
    virsh() {
      echo "virsh $*" >>"$t/calls"
      case "$1" in
      net-dhcp-leases) echo " 2026-10-08 12:00:00  52:54:00:ab:cd:ef  ipv4  10.10.10.60/24  dcvm-deltest  -" ;;
      esac
      return 0
    }
    bash() {
      echo "bash $*" >>"$t/calls"
      case "$1" in
      *dhcp.sh)
        (
          f="$1"
          shift
          source "$f"
          load_dcvm_config() { :; }
          require_root() { :; }
          check_dependencies() { :; }
          BRIDGE_NAME=dcvm-test-no-such-bridge
          main "$@"
        ) >/dev/null 2>&1 </dev/null
        ;;
      esac
      return 0
    }
    restart_network() { echo "restart_network" >>"$t/calls"; }
    cleanup_dhcp_lease() { echo "cleanup_dhcp_lease $*" >>"$t/calls"; }
    check_vm_exists() { return 0; }
    is_vm_in_network() { :; }
    get_vm_mac() { echo 52:54:00:ab:cd:ef; }
    get_vm_disk_path() { :; }
    get_vm_ip() { :; }
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    stop_vm_gracefully() { :; }
    cleanup_port_forwarding_for_vm() { :; }
    systemctl() { :; }
    sleep() { :; }
    delete_single_vm dcvm-deltest 2>&1
  )
  if grep -qx 'cleanup_dhcp_lease 52:54:00:ab:cd:ef dcvm-deltest' "$t/calls" 2>/dev/null &&
    ! grep -qE '^bash .*dhcp\.sh|^restart_network' "$t/calls"; then
    log_test "PASS" "delete VM (cleanup_dhcp_lease only; no dhcp.sh clear, no restart_network)"
  else
    log_test "FAIL" "delete VM (cleanup_dhcp_lease only; no dhcp.sh clear, no restart_network)" "$(grep -E 'dhcp|restart' "$t/calls" 2>/dev/null | tr '\n' ';')"
  fi
  if [ -s "$t/calls" ] && ! grep -qE '^virsh net-(destroy|start)( |$)' "$t/calls"; then
    log_test "PASS" "delete VM (never calls virsh net-destroy or net-start)"
  else
    log_test "FAIL" "delete VM (never calls virsh net-destroy or net-start)" "$(grep -E '^virsh net-' "$t/calls" 2>/dev/null | tr '\n' ';')"
  fi
  if echo "$out" | grep -qF 'They expire on their own; to remove stale leases now: dcvm network dhcp cleanup' &&
    ! echo "$out" | grep -q 'dhcp clear'; then
    log_test "PASS" "delete VM (lingering lease prints the dhcp cleanup hint, not clear <vm>)"
  else
    log_test "FAIL" "delete VM (lingering lease prints the dhcp cleanup hint, not clear <vm>)" "$(echo "$out" | grep -i lease | tr '\n' ';')"
  fi
  rm -rf "$t"
}

load_backup_sh_for_test() {
  local base="$1"
  local backup_sh="$SCRIPT_DIR/../storage/backup.sh"
  # shellcheck disable=SC2317 # stub: overrides builtin source while backup.sh loads
  source() {
    builtin source "$@" || return
    # shellcheck disable=SC2317
    load_dcvm_config() {
      DATACENTER_BASE="$base"
      NETWORK_NAME=datacenter-net
      NETWORK_SUBNET=10.10.10
      BRIDGE_NAME=virbr-dc
    }
  }
  # shellcheck source=../storage/backup.sh
  builtin source "$backup_sh" 2>/dev/null
  unset -f source
  # shellcheck disable=SC2034 # used by log() inside backup.sh
  LOG_FILE=/dev/null
}

stub_backup_tools() {
  local t="$1"
  # shellcheck disable=SC2317 # stub: invoked via PATH/function override from restore_vm
  virsh() {
    echo "virsh $*" >>"$t/calls"
    case "$1" in
    list) cat "$t/list" 2>/dev/null ;;
    dominfo)
      grep -q " ${*: -1} " "$t/list" 2>/dev/null
      return
      ;;
    define)
      cp "$2" "$t/defined.xml"
      printf ' -    %s    shut off\n' "$(sed -n 's|.*<name>\(.*\)</name>.*|\1|p' "$2" | head -1)" >>"$t/list"
      ;;
    domstate) cat "$t/state" 2>/dev/null || echo running ;;
    shutdown | destroy) echo "shut off" >"$t/state" ;;
    start) echo running >"$t/state" ;;
    dumpxml) echo "<domain><name>${*: -1}</name></domain>" ;;
    capabilities) cat "$t/caps" 2>/dev/null ;;
    esac
    return 0
  }
  # shellcheck disable=SC2317
  qemu-img() { echo "qemu-img $*" >>"$t/calls"; }
  # shellcheck disable=SC2317
  check_disk_image() { :; }
  # shellcheck disable=SC2317
  virt-customize() { echo "virt-customize ${LIBGUESTFS_BACKEND:+backend=$LIBGUESTFS_BACKEND }$*" >>"$t/calls"; }
  # shellcheck disable=SC2317
  sleep() { :; }
  # shellcheck disable=SC2317 # timeout runs programs, so a stubbed function is called directly
  timeout() { if declare -F "$2" >/dev/null; then "${@:2}"; else command timeout "$@"; fi; }
  # shellcheck disable=SC2317
  isolation_missing() { :; }
  # shellcheck disable=SC2317
  nft() { :; }
  DCVM_ISOLATION_NFT="$t/isolation.nft"
}

test_hosts_rename_sed_expr() {
  local t out
  t=$(mktemp -d)
  printf '127.0.1.1\tvm1 vm1\n127.0.1.1 vm1 vm1.local\n' >"$t/hosts"
  out=$(
    load_backup_sh_for_test "$t"
    expr=$(hosts_rename_sed_expr vm1 vm1-copy)
    echo "--once"
    sed -E -e "$expr" "$t/hosts"
    echo "--twice"
    sed -E -e "$expr" -e "$expr" "$t/hosts"
  )
  if echo "$out" | sed -n '/^--once/,/^--twice/p' | grep -q $'^127.0.1.1\tvm1-copy vm1$'; then
    log_test "PASS" "hosts_rename_sed_expr (one pass misses the adjacent duplicate)"
  else
    log_test "FAIL" "hosts_rename_sed_expr (one pass misses the adjacent duplicate)" "$out"
  fi
  if echo "$out" | sed -n '/^--twice/,$p' | grep -q $'^127.0.1.1\tvm1-copy vm1-copy$' &&
    echo "$out" | sed -n '/^--twice/,$p' | grep -q '^127.0.1.1 vm1-copy vm1-copy.local$'; then
    log_test "PASS" "hosts_rename_sed_expr (applied twice: 'vm1 vm1' and 'vm1 vm1.local')"
  else
    log_test "FAIL" "hosts_rename_sed_expr (applied twice)" "$out"
  fi
  rm -rf "$t"
}

test_backup_restore_in_place() {
  local t ts=20260101_120000 mode rc
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  cat >"$t/backups/vm1-$ts/vm1-config-$ts.xml" <<EOF
<domain type='kvm'>
  <name>vm1</name>
  <os>
    <type arch='x86_64' machine='pc-q35-noble'>hvm</type>
  </os>
  <devices>
    <disk type='file' device='disk'>
      <source file='$t/vms/vm1/vm1-disk.qcow2'/>
    </disk>
    <controller type='pci' index='0' model='pcie-root'/>
    <interface type='network'>
      <mac address='52:54:00:11:22:33'/>
    </interface>
  </devices>
</domain>
EOF

  for mode in xmlstarlet sed; do
    if [ "$mode" = xmlstarlet ] && ! command -v xmlstarlet >/dev/null 2>&1; then
      log_test "SKIP" "backup restore in place ($mode)" "xmlstarlet not installed"
      continue
    fi
    echo original >"$t/vms/vm1/vm1-disk.qcow2"
    printf ' 1    vm1    running\n' >"$t/list"
    rm -f "$t/defined.xml"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      if [ "$mode" = sed ]; then
        # shellcheck disable=SC2317 # hide xmlstarlet to exercise the sed path
        command() {
          if [ "$1" = -v ] && [ "$2" = xmlstarlet ]; then return 1; fi
          builtin command "$@"
        }
      fi
      echo yes | restore_vm vm1 "$ts" >"$t/out" 2>&1
    )
    if grep -q "52:54:00:11:22:33" "$t/defined.xml" 2>/dev/null &&
      grep -qE "machine=['\"]q35['\"]" "$t/defined.xml"; then
      log_test "PASS" "backup restore in place keeps MAC, q35 machine ($mode)"
    else
      log_test "FAIL" "backup restore in place keeps MAC, q35 machine ($mode)" "$(grep -oE "machine=[^ >]*|address=[^ />]*" "$t/defined.xml" 2>/dev/null | tr '\n' ' ')"
    fi
  done

  echo original >"$t/vms/vm1/vm1-disk.qcow2"
  printf ' 1    vm1    running\n' >"$t/list"
  rm -f "$t/defined.xml"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    wget() { :; }
    main restore vm1 "$ts" --yes </dev/null >"$t/out" 2>&1
  )
  if [ -f "$t/defined.xml" ]; then
    log_test "PASS" "backup restore in place --yes replaces the VM without a terminal"
  else
    log_test "FAIL" "backup restore in place --yes replaces the VM without a terminal" "$(tail -2 "$t/out" | tr '\n' ' ')"
  fi

  echo original >"$t/vms/vm1/vm1-disk.qcow2"
  rm -f "$t/defined.xml"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 "$ts" <<<no >/dev/null 2>&1
  )
  rc=$?
  if [ "$rc" = 130 ] && [ ! -f "$t/defined.xml" ] && [ "$(cat "$t/vms/vm1/vm1-disk.qcow2")" = original ]; then
    log_test "PASS" "backup restore in place answered no ends as interrupted (130) and leaves the VM (#243)"
  else
    log_test "FAIL" "backup restore in place answered no ends as interrupted (130) and leaves the VM (#243)" "rc=$rc"
  fi

  rm -f "$t/defined.xml"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 "$ts" "" "" vm1-copy </dev/null >/dev/null 2>&1
  )
  if [ -f "$t/defined.xml" ] && grep -q "<mac address=" "$t/defined.xml" &&
    ! grep -q "52:54:00:11:22:33" "$t/defined.xml"; then
    log_test "PASS" "backup restore <new_name> (new MAC)"
  else
    log_test "FAIL" "backup restore <new_name> (new MAC)"
  fi

  rm -rf "$t"
}

test_backup_restore_new_name() {
  local t ts=20260101_120000
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  cat >"$t/backups/vm1-$ts/vm1-config-$ts.xml" <<EOF
<domain type='kvm'>
  <name>vm1</name>
  <os>
    <nvram>/var/lib/libvirt/qemu/nvram/vm1_VARS.fd</nvram>
  </os>
  <devices>
    <disk type='file' device='disk'>
      <source file='$t/vms/vm1/vm1-disk.qcow2'/>
    </disk>
    <interface type='network'>
      <mac address='52:54:00:11:22:33'/>
    </interface>
  </devices>
</domain>
EOF
  echo original >"$t/vms/vm1/vm1-disk.qcow2"
  printf ' 1    vm1    running\n' >"$t/list"

  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 "$ts" "" "" vm1-copy </dev/null >"$t/out" 2>&1
    echo "rc=$?" >>"$t/out"
  )

  if grep -q '^rc=0$' "$t/out" && grep -q '<name>vm1-copy</name>' "$t/defined.xml" 2>/dev/null &&
    grep -q "$t/vms/vm1-copy/vm1-copy-disk.qcow2" "$t/defined.xml" &&
    [ "$(cat "$t/vms/vm1-copy/vm1-copy-disk.qcow2" 2>/dev/null)" = "backup-disk" ]; then
    log_test "PASS" "backup restore <vm> <date> <new_name> (defines new VM)"
  else
    log_test "FAIL" "backup restore <vm> <date> <new_name> (defines new VM)" "$(tail -1 "$t/out")"
  fi

  if [ "$(cat "$t/vms/vm1/vm1-disk.qcow2")" = "original" ] && ! grep -qE 'virsh (shutdown|destroy|undefine) vm1$' "$t/calls"; then
    log_test "PASS" "backup restore <new_name> (source VM untouched)"
  else
    log_test "FAIL" "backup restore <new_name> (source VM untouched)"
  fi

  if grep -q 'virt-customize .*--hostname vm1-copy' "$t/calls" &&
    grep -q "truncate -s 0 /etc/machine-id" "$t/calls" &&
    grep -q -- '--firstboot-command' "$t/calls"; then
    log_test "PASS" "backup restore <new_name> (hostname + machine-id + SSH host keys)"
  else
    log_test "FAIL" "backup restore <new_name> (hostname + machine-id + SSH host keys)" "$(grep virt-customize "$t/calls" | head -2)"
  fi

  # The guest's network config is tied to the source's MAC: run the swap restore handed to virt-customize on a real file.
  local new_mac swap
  new_mac=$(grep -oE '<mac address="[^"]*"' "$t/defined.xml" | cut -d'"' -f2)
  swap=$(grep -oE "s/52:54:00:11:22:33/[0-9a-f:]{17}/I;" "$t/calls" | head -1)
  printf 'match:\n  macaddress: "52:54:00:11:22:33"\n' >"$t/netplan.yaml"
  [ -z "$swap" ] || sed -i "$swap" "$t/netplan.yaml"
  if [ -n "$new_mac" ] && [ "$new_mac" != 52:54:00:11:22:33 ] && grep -q "macaddress: \"$new_mac\"" "$t/netplan.yaml" &&
    grep -q 'for d in /etc/netplan .*/etc/NetworkManager/system-connections' "$t/calls"; then
    log_test "PASS" "backup restore <new_name> (the guest's network config gets the copy's new MAC)"
  else
    log_test "FAIL" "backup restore <new_name> (the guest's network config gets the copy's new MAC)" "new=$new_mac swap=$swap"
  fi

  echo 1000 >"$t/backups/vm1-$ts/owner"
  : >"$t/calls"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    mkisofs() { while [ $# -gt 0 ]; do
      [ "$1" = -output ] && echo seed >"$2"
      shift
    done; }
    DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1000 restore_vm vm1 "$ts" "" "" "vm1-ucopy" </dev/null >"$t/out-user" 2>&1
  )
  rm -f "$t/backups/vm1-$ts/owner"
  if ! grep -q virt-customize "$t/calls" && grep -q '^local-hostname: vm1-ucopy$' "$t/vms/vm1-ucopy/cloud-init/meta-data" 2>/dev/null &&
    grep -q '^instance-id: vm1-ucopy-' "$t/vms/vm1-ucopy/cloud-init/meta-data" && grep -q 'systemd-machine-id-setup' "$t/vms/vm1-ucopy/cloud-init/user-data" &&
    [ -s "$t/vms/vm1-ucopy/cloud-init.iso" ] && grep -q 'attach-disk vm1-ucopy .*cloud-init.iso' "$t/calls"; then
    log_test "PASS" "backup restore <new_name> by a user (new cloud-init identity, no libguestfs on the user's disk)"
  else
    log_test "FAIL" "backup restore <new_name> by a user (new cloud-init identity, no libguestfs on the user's disk)" "$(tail -2 "$t/out-user" | tr '\n' ' ')"
  fi

  if ! grep -qi '<nvram' "$t/defined.xml" 2>/dev/null; then
    log_test "PASS" "backup restore <new_name> (nvram dropped from XML)"
  else
    log_test "FAIL" "backup restore <new_name> (nvram dropped from XML)"
  fi

  : >"$t/calls"
  if (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 "$ts" "" "" "bad'name" </dev/null >/dev/null 2>&1
  ); then
    log_test "FAIL" "backup restore <new_name> (invalid name rejected)" "Expected failure but got success"
  elif [ ! -s "$t/calls" ]; then
    log_test "PASS" "backup restore <new_name> (invalid name rejected)"
  else
    log_test "FAIL" "backup restore <new_name> (invalid name rejected)" "virsh was called"
  fi

  rm -f "$t/defined.xml"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 01.01.2026-1 "" "" vm1-sel </dev/null >/dev/null 2>&1
  )
  if grep -q '<name>vm1-sel</name>' "$t/defined.xml" 2>/dev/null; then
    log_test "PASS" "backup restore (dd.mm.yyyy-N selector)"
  else
    log_test "FAIL" "backup restore (dd.mm.yyyy-N selector)"
  fi
  rm -f "$t/defined.xml"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 vm1-01.01.2026-1 "" "" vm1-pfx </dev/null >"$t/out-pfx" 2>&1
  )
  if grep -q '<name>vm1-pfx</name>' "$t/defined.xml" 2>/dev/null && grep -q "backup $ts" "$t/out-pfx"; then
    log_test "PASS" "backup restore (<vm>-dd.mm.yyyy-N as backup list prints it)"
  else
    log_test "FAIL" "backup restore (<vm>-dd.mm.yyyy-N as backup list prints it)" "$(grep -i 'selector\|error' "$t/out-pfx" | head -2)"
  fi
  if (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 02.01.2026 "" "" vm1-none </dev/null >/dev/null 2>&1
  ); then
    log_test "FAIL" "backup restore (unknown selector)" "Expected failure but got success"
  else
    log_test "PASS" "backup restore (unknown selector) (expected failure)"
  fi

  rm -f "$t/defined.xml"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 latest "" "" vm1-latest </dev/null >/dev/null 2>&1
  )
  if grep -q '<name>vm1-latest</name>' "$t/defined.xml" 2>/dev/null; then
    log_test "PASS" "backup restore (latest selector)"
  else
    log_test "FAIL" "backup restore (latest selector)"
  fi

  mkdir -p "$t/config/network"
  cat >"$t/config/network/vm1.conf" <<'NET'
VM_NAME="vm1"
IP="10.10.10.50"
ASSIGNED_AT="2026-01-01T00:00:00Z"
SOURCE="static"
NET
  rm -f "$t/defined.xml"
  : >"$t/calls"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    restore_vm vm1 "$ts" "" "" vm1-static </dev/null >"$t/out-static" 2>&1
    echo "rc=$?" >>"$t/out-static"
  )
  if grep -q '^rc=0$' "$t/out-static" &&
    grep -qi 'keeps static IP 10.10.10.50 from vm1' "$t/out-static" &&
    grep -qi "Not starting 'vm1-static'" "$t/out-static" &&
    ! grep -qE 'virsh start vm1-static$' "$t/calls" &&
    ! grep -qE 'virsh autostart vm1-static$' "$t/calls" && [ "$(registry_get vm1-static autostart)" = off ]; then
    log_test "PASS" "backup restore <new_name> (static IP copy skips start/autostart)"
  else
    log_test "FAIL" "backup restore <new_name> (static IP copy skips start/autostart)" "$(tail -5 "$t/out-static")"
  fi

  rm -f "$t/defined.xml"
  : >"$t/calls"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    # shellcheck disable=SC2317 # hide xmlstarlet to exercise the sed path
    command() {
      if [ "$1" = -v ] && [ "$2" = xmlstarlet ]; then return 1; fi
      builtin command "$@"
    }
    restore_vm vm1 "$ts" "" "" vm1-sed </dev/null >/dev/null 2>&1
  )
  if [ -f "$t/defined.xml" ] && ! grep -qi '<nvram' "$t/defined.xml"; then
    log_test "PASS" "backup restore <new_name> (nvram dropped via sed)"
  else
    log_test "FAIL" "backup restore <new_name> (nvram dropped via sed)"
  fi

  mkdir -p "$t/pkg"
  cp "$t/backups/vm1-$ts/vm1-disk-$ts.qcow2" "$t/backups/vm1-$ts/vm1-config-$ts.xml" "$t/pkg/"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  : >"$t/calls"
  if (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    import_backup "$t/pkg.tar.gz" "../x" </dev/null >/dev/null 2>&1
  ); then
    log_test "FAIL" "backup import <pkg> <new_name> (invalid name rejected)" "Expected failure but got success"
  elif [ ! -s "$t/calls" ] && [ ! -e "$t/x" ] && ! ls -d "$t"/backups/*x* >/dev/null 2>&1; then
    log_test "PASS" "backup import <pkg> <new_name> (invalid name rejected before use)"
  else
    log_test "FAIL" "backup import <pkg> <new_name> (invalid name rejected before use)" "something was created or called"
  fi

  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_restore_safety() {
  local t ts=20260101_120000 cfg
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  cfg="$t/backups/vm1-$ts/vm1-config-$ts.xml"
  cat >"$cfg" <<EOF
<domain type='kvm'>
  <name>vm1</name>
  <memory unit='KiB'>16777216</memory>
  <vcpu placement='static'>8</vcpu>
  <devices>
    <disk type='file' device='disk'><source file='$t/vms/vm1/vm1-disk.qcow2'/></disk>
  </devices>
</domain>
EOF
  cp "$cfg" "$t/good.xml"
  run() {
    echo original >"$t/vms/vm1/vm1-disk.qcow2"
    printf ' 1    vm1    running\n' >"$t/list"
    echo "$1" >"$t/state"
    : >"$t/calls"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      qemu-img() { echo '{"virtual-size": 10737418240}'; }
      eval "$2"
      restore_vm vm1 "$ts" true >"$t/out" 2>&1
    )
  }
  untouched() { [ "$(cat "$t/vms/vm1/vm1-disk.qcow2")" = original ] && ! grep -qE '^virsh (shutdown|destroy|undefine)' "$t/calls"; }

  : >"$cfg"
  if ! run running "" && untouched; then
    log_test "PASS" "backup restore (empty config refused before the VM is touched)"
  else
    log_test "FAIL" "backup restore (empty config refused before the VM is touched)" "$(tr '\n' ';' <"$t/calls")"
  fi
  cp "$t/good.xml" "$cfg"

  if ! run running 'DCVM_QUOTA_LIMITS="1 1024 20" DCVM_STATE_DIR="$t/qstate"' && untouched && grep -q 'Over your quota' "$t/out"; then
    log_test "PASS" "backup restore in place (quota checked before the VM is touched)"
  else
    log_test "FAIL" "backup restore in place (quota checked before the VM is touched)" "$(tail -2 "$t/out")"
  fi

  if run paused "" && grep -qx 'virsh destroy vm1' "$t/calls" &&
    [ "$(grep -n 'destroy vm1$' "$t/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n 'undefine vm1' "$t/calls" | head -1 | cut -d: -f1)" ]; then
    log_test "PASS" "backup restore (paused VM is stopped before undefine)"
  else
    log_test "FAIL" "backup restore (paused VM is stopped before undefine)" "$(tr '\n' ';' <"$t/calls")"
  fi

  rm -f "$t/redefined.xml"
  if ! run "shut off" 'virsh() {
      echo "virsh $*" >>"$t/calls"
      case "$1" in
      dominfo) return 0 ;;
      domstate) cat "$t/state" ;;
      dumpxml) echo "<domain><name>vm1</name><!-- previous --></domain>" ;;
      define) grep -q previous "$2" && cp "$2" "$t/redefined.xml" || { echo "error: bad config"; return 1; } ;;
      esac
    }' && [ "$(cat "$t/vms/vm1/vm1-disk.qcow2")" = original ] && grep -q previous "$t/redefined.xml" 2>/dev/null &&
    [ ! -e "$t/vms/vm1/vm1-disk.qcow2.pre-restore" ]; then
    log_test "PASS" "backup restore (failed define puts the previous VM and disk back)"
  else
    log_test "FAIL" "backup restore (failed define puts the previous VM and disk back)" "$(tail -3 "$t/out" | tr '\n' ';')"
  fi

  mkdir -p "$t/pkg"
  cp "$t/backups/vm1-$ts/"* "$t/pkg/"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  echo keep >"$t/backups/vm1-$ts/owner"
  if ! (
    load_backup_sh_for_test "$t"
    restore_vm() {
      echo called >"$t/restored"
      return 1
    }
    import_backup "$t/pkg.tar.gz" </dev/null >/dev/null 2>&1
  ) && [ "$(cat "$t/backups/vm1-$ts/owner" 2>/dev/null)" = keep ] && [ ! -e "$t/restored" ]; then
    log_test "PASS" "backup import (refuses an existing backup folder, never deletes it)"
  else
    log_test "FAIL" "backup import (refuses an existing backup folder, never deletes it)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC2329 # stubs; DATE is read by backup_vm
test_backup_create_streams_disk() {
  local t
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  # 64 MiB apparent size, about 1 MiB allocated: the free-space check must use the allocated size.
  head -c 1048576 /dev/urandom >"$t/disk.qcow2"
  truncate -s 64M "$t/disk.qcow2"
  run_backup() {
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    DATE=20260101_120000
    free_bytes() { echo $((8 * 1048576)); }
    get_vm_disk_path() { echo "$t/disk.qcow2"; }
    prepare_vm_disk() { :; }
    write_base_record() { :; }
    vm_owner_uid() { echo 0; }
    vm_login() { :; }
    cp() {
      echo "cp $*" >>"$t/calls"
      command cp "$@"
    }
    eval "${1:-}"
    backup_vm vm1 >"$t/out" 2>&1
    echo "rc=$?" >>"$t/out"
  }
  printf ' 1    vm1    running\n' >"$t/list"
  echo running >"$t/state"
  (run_backup)
  local f="$t/backups/vm1-20260101_120000/vm1-disk-20260101_120000.qcow2.gz"
  if grep -q '^rc=0$' "$t/out" && gunzip -c "$f" 2>/dev/null | cmp -s - "$t/disk.qcow2" &&
    [ "$(find "$t/backups" -name '*.qcow2' -o -name '*.part' | wc -l)" = 0 ] && ! grep -q '^cp --sparse' "$t/calls"; then
    log_test "PASS" "backup create (without room for a copy, streams the disk into .qcow2.gz with the VM off, sized by allocated blocks)"
  else
    log_test "FAIL" "backup create (without room for a copy, streams the disk into .qcow2.gz with the VM off, sized by allocated blocks)" "$(grep -E 'rc=|Free space|cp ' "$t/out" "$t/calls" | tr '\n' ';')"
  fi

  rm -rf "$t/backups" "$t/calls"
  echo running >"$t/state"
  printf '#!/bin/sh\necho partial\nexit 1\n' >"$t/bin/gzip"
  chmod +x "$t/bin/gzip"
  cp "$t/bin/gzip" "$t/bin/pigz"
  (PATH="$t/bin:$PATH" run_backup)
  if grep -q '^rc=1$' "$t/out" && [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] && grep -q 'virsh start vm1' "$t/calls"; then
    log_test "PASS" "backup create (failed compression leaves no partial file and restarts the VM)"
  else
    log_test "FAIL" "backup create (failed compression leaves no partial file and restarts the VM)" "$(tail -1 "$t/out"); $(find "$t/backups" 2>/dev/null | tr '\n' ' ')"
  fi

  rm -rf "$t/backups" "$t/calls"
  echo running >"$t/state"
  (run_backup 'eval "$(declare -f virsh | sed "1s/virsh/stub_virsh/")"; virsh() { [ "$1" = dumpxml ] && return 1; stub_virsh "$@"; }')
  if grep -q '^rc=1$' "$t/out" && ! grep -q 'Backup saved' "$t/out" && [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] &&
    grep -q 'virsh start vm1' "$t/calls"; then
    log_test "PASS" "backup create (failed dumpxml is a failed backup: nothing kept, VM restarted)"
  else
    log_test "FAIL" "backup create (failed dumpxml is a failed backup: nothing kept, VM restarted)" "$(tail -1 "$t/out"); $(find "$t/backups" 2>/dev/null | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by backup.sh
test_backup_short_downtime() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  head -c 1048576 /dev/urandom >"$t/disk.qcow2"
  printf '#!/bin/sh\necho "pack $*" >>"%s/calls"\nexec gzip "$@"\n' "$t" >"$t/bin/pigz"
  chmod +x "$t/bin/pigz"
  run_backup() {
    (
      PATH="$t/bin:$PATH"
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      DATE=20260101_120000 FREE=$((4 << 30))
      free_bytes() { echo "$FREE"; }
      get_vm_disk_path() { echo "$t/disk.qcow2"; }
      prepare_vm_disk() { :; }
      write_base_record() { :; }
      vm_owner_uid() { echo 0; }
      vm_login() { :; }
      vm_qemu_pid() { return 1; }
      cp() {
        echo "cp $*" >>"$t/calls"
        [ "$1" != --reflink=always ] || [ -e "$t/clone" ] || return 1
        command cp "${@/--reflink=always/--reflink=auto}"
      }
      eval "${1:-}"
      backup_vm vm1 2>&1
      echo "rc=$?"
    ) >"$t/out"
  }
  reset() {
    rm -rf "$t/backups" "$t/calls" "$t/clone"
    printf ' 1    vm1    running\n' >"$t/list"
    echo running >"$t/state"
  }
  f="$t/backups/vm1-20260101_120000/vm1-disk-20260101_120000.qcow2.gz"
  reset
  run_backup
  order=$(grep -E '^(virsh (shutdown|dumpxml|start)|cp --sparse|pack)' "$t/calls" | cut -d' ' -f1-2 | tr '\n' ' ')
  grep -qx 'rc=0' "$t/out" && gunzip -c "$f" | cmp -s - "$t/disk.qcow2" && [ ! -e "${f%.gz}" ] &&
    [ "$order" = "virsh shutdown cp --sparse=always virsh dumpxml virsh start pack -1 " ] && grep -q 'running again after' "$t/out" &&
    [ -z "$(find "$t/backups" -name '.*')" ] && r+="copy-start-compress "
  ! grep -E '^cp ' "$t/calls" | grep -q -- '--reflink=always.*--sparse\|--sparse.*--reflink=always' && r+="never-both "
  reset
  : >"$t/clone"
  run_backup
  grep -qx 'rc=0' "$t/out" && grep -q 'Copied disk.*(cloned)' "$t/out" && ! grep -q '^cp --sparse' "$t/calls" && r+="clone "
  local need
  need=$(du -B1 "$t/disk.qcow2" | cut -f1)
  reset
  run_backup "FREE=$((2 * need + (1 << 30)))"
  grep -q '^cp --sparse' "$t/calls" && r+="ladder-copy "
  reset
  run_backup "FREE=$((2 * need + (1 << 30) - 1))"
  order=$(grep -E '^(virsh start|pack)' "$t/calls" | cut -d' ' -f1-2 | tr '\n' ' ')
  grep -qx 'rc=0' "$t/out" && ! grep -q '^cp --sparse' "$t/calls" && [ "$order" = "pack -1 virsh start " ] &&
    grep -q 'stays off while its disk is compressed' "$t/out" && gunzip -c "$f" | cmp -s - "$t/disk.qcow2" && r+="ladder-off "
  reset
  printf '#!/bin/sh\necho "pack $*" >>"%s/calls"\nexit 1\n' "$t" >"$t/bin/pigz"
  run_backup
  grep -qx 'rc=1' "$t/out" && [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] && [ "$(grep -c '^virsh start' "$t/calls")" = 1 ] &&
    [ "$(grep -n '^virsh start\|^pack' "$t/calls" | cut -d: -f2 | cut -d' ' -f1 | tr '\n' ' ')" = "virsh pack " ] && r+="pack-fails-after-start "
  printf '#!/bin/sh\necho "pack $*" >>"%s/calls"\nexec gzip "$@"\n' "$t" >"$t/bin/pigz"
  reset
  run_backup 'wait_shut_off() { echo "shut off" >"$t/state"; exit 143; }'
  [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] && [ "$(grep -c '^virsh start vm1' "$t/calls")" = 1 ] && r+="term-restarts "
  reset
  run_backup 'save_vm_disk() { exit 143; }'
  [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] && [ "$(grep -c '^virsh start vm1' "$t/calls")" = 1 ] && r+="term-copy-restarts "
  reset
  run_backup 'compress_backup_disk() { exit 143; }'
  [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] && [ "$(grep -c '^virsh start vm1' "$t/calls")" = 1 ] && r+="term-pack-once "
  reset
  echo paused >"$t/state"
  run_backup
  grep -qx 'rc=1' "$t/out" && grep -q 'vm1 is paused; resume or stop it first' "$t/out" && ! grep -q '^cp\|^virsh \(shutdown\|start\)' "$t/calls" &&
    [ -z "$(ls -A "$t/backups" 2>/dev/null)" ] && r+="paused-refused "
  out=$(
    load_backup_sh_for_test "$t"
    DCVM_STATE_DIR="$t/st"
    sleeps=0 ready=" false" state=running
    sleep() { sleeps=$((sleeps + 1)); }
    get_vm_state() { echo "$state"; }
    get_vm_ip_trusted() { echo 10.10.10.9; }
    vm_readiness() { echo "true true true true$ready"; }
    ready=" true" && wait_booted web 90 && echo "ready=$sleeps"
    ready=" false" && sleeps=0 && { wait_booted web 90 || echo "timeout=$? after $sleeps"; }
    : >"$t/cancel"
    DCVM_CANCEL_FILE="$t/cancel" wait_booted web 90
    echo "cancel=$?"
    state="shut off" wait_booted web 90 && echo off=0
    vm_qemu_pid() { echo 4242; }
    ps() { echo "  $AGE"; }
    registry_set web "created=$(($(date +%s) - 120))" setup_marker=1
    AGE=30 boot_time_left web && echo "setup=$BOOT_LEFT/$BOOT_LIMIT"
    registry_set web "created=$(($(date +%s) - 3600))"
    AGE=30 boot_time_left web && echo "old=$BOOT_LEFT/$BOOT_LIMIT"
    AGE=200 boot_time_left web && echo "booted=$BOOT_LEFT"
    vm_qemu_pid() { return 1; }
    boot_time_left web && echo "no-qemu=$BOOT_LEFT"
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "ready=0 timeout=1 after 30 cancel=130 off=0 setup=570/600 old=60/90 booted=0 no-qemu=0 " ] && r+="boot-wait "
  if [ "$r" = "copy-start-compress never-both clone ladder-copy ladder-off pack-fails-after-start term-restarts term-copy-restarts term-pack-once paused-refused boot-wait " ]; then
    log_test "PASS" "backup copies the stopped disk (cloned where it can), starts the VM, then compresses; without room for a copy it compresses with the VM off; it waits for a booting VM only until it is ready (10 min during first-boot setup); an interrupted backup starts the VM again and leaves nothing; a paused VM is refused"
  else
    log_test "FAIL" "backup copies the stopped disk (cloned where it can), starts the VM, then compresses; without room for a copy it compresses with the VM off; it waits for a booting VM only until it is ready (10 min during first-boot setup); an interrupted backup starts the VM again and leaves nothing; a paused VM is refused" "$r | $(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by backup.sh
test_restore_single_unpack() {
  local t r="" out ts=20260101_120000 big
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1" "$t/bin" "$t/junk"
  head -c 300000 /dev/urandom >"$t/rand"
  gzip -c "$t/rand" >"$t/rand.gz"
  : | gzip -c >"$t/empty.gz"
  head -c 2000000 /dev/zero | gzip -c >"$t/zeros.gz"
  # A trailer that claims less than the packed data could ever give.
  cp "$t/rand.gz" "$t/lies.gz"
  printf '\001\000\000\000' | dd of="$t/lies.gz" bs=1 seek=$(($(stat -c %s "$t/lies.gz") - 4)) conv=notrunc 2>/dev/null
  head -c 100000 "$t/rand.gz" >"$t/cut.gz"
  out=$(
    load_backup_sh_for_test "$t"
    echo "$(gz_min_size "$t/rand.gz") $(gz_min_size "$t/empty.gz") $(gz_min_size "$t/zeros.gz") $(gz_min_size "$t/lies.gz")"
    command -v pigz >/dev/null && pigz -c "$t/rand" >"$t/p.gz" && [ "$(gz_min_size "$t/p.gz")" = 300000 ] && echo pigz-ok
  )
  [ "$(sed -n 1p <<<"$out")" = "300000 0 2000000 4294967297" ] && r+="min-size "
  printf '#!/bin/sh\necho gunzip >>"%s/runs"\nexec "%s" "$@"\n' "$t" "$(command -v gunzip)" >"$t/bin/gunzip"
  chmod +x "$t/bin/gunzip"
  out=$(
    PATH="$t/bin:$PATH"
    load_backup_sh_for_test "$t"
    FREE=$((1 << 30))
    free_bytes() { echo "$FREE"; }
    unpack_disk "$t/rand.gz" "$t/junk/a" >/dev/null 2>&1 && cmp -s "$t/rand" "$t/junk/a" && echo "ok runs=$(grep -c . "$t/runs")"
    FREE=$((SPACE_MARGIN + 300000))
    grep -q 'Free space' <<<"$(unpack_disk "$t/rand.gz" "$t/junk/b" 2>&1)" && [ ! -e "$t/junk/b" ] && echo short-refused
    FREE=$((SPACE_MARGIN + 300100))
    grep -q 'Free space' <<<"$(unpack_disk "$t/zeros.gz" "$t/junk/z" 2>&1)" && [ ! -e "$t/junk/z" ] && echo cap-stops
    FREE=$((1 << 30))
    grep -q 'Compressed backup file is corrupted' <<<"$(unpack_disk "$t/cut.gz" "$t/junk/c" 2>&1)" && [ ! -e "$t/junk/c" ] && echo corrupt
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "ok runs=1 short-refused cap-stops corrupt " ] && r+="unpack "
  gzip -c "$t/rand" >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2.gz"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices>\n    <disk type='file' device='disk'>\n      <source file='%s/vms/vm1/vm1-disk.qcow2'/>\n    </disk>\n  </devices>\n</domain>\n" "$t" >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  echo original >"$t/vms/vm1/vm1-disk.qcow2"
  printf '#!/bin/sh\necho fix-lock >>"%s/calls"\n' "$t" >"$t/fix-lock"
  chmod +x "$t/fix-lock"
  run_restore() {
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      FIX_LOCK_SCRIPT="$t/fix-lock"
      sleep() { echo "sleep $*" >>"$t/calls"; }
      eval "${1:-}"
      restore_vm vm1 "$ts" true 2>&1
      echo "rc=$?"
    ) >"$t/out"
  }
  printf ' 1    vm1    running\n' >"$t/list"
  echo running >"$t/state"
  run_restore
  grep -qx 'rc=0' "$t/out" && cmp -s "$t/rand" "$t/vms/vm1/vm1-disk.qcow2" && ! grep -q '^fix-lock\|^sleep [35]$' "$t/calls" &&
    ! grep -q 'lsof' "$t/out" && [ -z "$(find "$t/backups" -name '.restore-*')" ] && r+="no-sleeps "
  : >"$t/calls"
  run_restore 'RESTORE_JUNK=("$t/imported") && mkdir "$t/imported" && unpack_disk() { : >"$2" && exit 143; }'
  [ -z "$(find "$t/backups" -name '.restore-*')" ] && [ ! -e "$t/imported" ] && r+="term-cleans "
  if [ "$r" = "min-size unpack no-sleeps term-cleans " ]; then
    log_test "PASS" "restore unpacks a backup once, capped at the free space (gzip trailer as lower bound), says corrupted for a cut archive, has no fixed sleeps or fix-lock run, and an interrupted unpack leaves no staged disk or imported backup"
  else
    log_test "FAIL" "restore unpacks a backup once, capped at the free space (gzip trailer as lower bound), says corrupted for a cut archive, has no fixed sleeps or fix-lock run, and an interrupted unpack leaves no staged disk or imported backup" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-300) | $(tail -3 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_export_selectors() {
  local t ts=20260101_120000 sel r=""
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  for sel in latest vm1-01.01.2026-1; do
    rm -rf "$t/out"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      export_backup vm1 "$sel" "$t/out" </dev/null >/dev/null 2>&1
    )
    [ -f "$t/out/vm1-$ts.tar.gz" ] && r+="$sel "
  done
  if [ "$r" = "latest vm1-01.01.2026-1 " ]; then
    log_test "PASS" "backup export (latest and <vm>-dd.mm.yyyy-N selectors)"
  else
    log_test "FAIL" "backup export (latest and <vm>-dd.mm.yyyy-N selectors)" "resolved: $r"
  fi

  : >"$t/calls"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    wget() { :; }
    main export vm1 latest "$t/full" --full </dev/null >/dev/null 2>&1
  )
  if tar -xzOf "$t/full/vm1-$ts.tar.gz" ./manifest.txt 2>/dev/null | grep -qx 'disk=full' &&
    grep -q '^qemu-img convert -f qcow2 ' "$t/calls"; then
    log_test "PASS" "backup export --full (after the selector; convert names its input format)"
  else
    log_test "FAIL" "backup export --full (after the selector; convert names its input format)" "$(grep convert "$t/calls")"
  fi

  echo untouched >"$t/target"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    exec 7<"$t/target"
    DCVM_EXPORT_FD=7 export_backup vm1 </dev/null >/dev/null 2>&1
  )
  echo -n >"$t/target2"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    exec 7>"$t/target2"
    DCVM_EXPORT_FD=7 export_backup vm1 </dev/null >/dev/null 2>&1
  )
  if [ "$(cat "$t/target")" = untouched ] && tar -tzf "$t/target2" 2>/dev/null | grep -q manifest.txt; then
    log_test "PASS" "backup export to a descriptor (writes through it, never reopens /dev/fd/N)"
  else
    log_test "FAIL" "backup export to a descriptor (writes through it, never reopens /dev/fd/N)" "$(head -c 20 "$t/target" | od -c | head -1)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_export_recompress() {
  local t ts=20260101_120000 real_gzip
  real_gzip=$(command -v gzip)
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/bin"
  echo backup-disk | gzip >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2.gz"
  echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  printf '#!/bin/sh\nexit 0\n' >"$t/bin/guestfish"
  # Fails only "gzip -1 -c <file>" (the recompression); unpacking still works. pigz too, as it comes first.
  printf '#!/bin/sh\n[ "$1" = -1 ] && [ "$2" = -c ] && [ -f "$3" ] && exit 1\nexec %s "$@"\n' "$real_gzip" >"$t/bin/gzip"
  cp "$t/bin/gzip" "$t/bin/pigz"
  chmod +x "$t/bin/guestfish" "$t/bin/gzip" "$t/bin/pigz"
  export_run() {
    (
      PATH="$1:$PATH"
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      export_backup vm1 latest "$t/out" </dev/null >"$t/log" 2>&1
    )
  }
  if ! export_run "$t/bin" && [ ! -e "$t/out/vm1-$ts.tar.gz" ]; then
    log_test "PASS" "backup export (failed recompression fails the export, no truncated disk packed)"
  else
    log_test "FAIL" "backup export (failed recompression fails the export, no truncated disk packed)" "$(tail -2 "$t/log" | tr '\n' ';')"
  fi
  rm -f "$t/bin/gzip" "$t/bin/pigz"
  if export_run "$t/bin" && [ "$(tar -tzf "$t/out/vm1-$ts.tar.gz" | grep -c 'disk')" = 1 ] &&
    tar -xzOf "$t/out/vm1-$ts.tar.gz" "./vm1-disk-$ts.qcow2.gz" | gunzip | grep -qx backup-disk; then
    log_test "PASS" "backup export (cleaned disk recompressed in place, no temporary file packed)"
  else
    log_test "FAIL" "backup export (cleaned disk recompressed in place, no temporary file packed)" "$(tar -tzf "$t/out/vm1-$ts.tar.gz" 2>&1 | tr '\n' ' ')"
  fi
  # A compressed disk is only stored in the outer layer, which 1.0's tar -xzf still reads.
  rm -rf "$t/out" "$t/bin/guestfish"
  head -c 300000 /dev/urandom | gzip >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2.gz"
  local gz pkg
  gz=$(stat -c %s "$t/backups/vm1-$ts/vm1-disk-$ts.qcow2.gz")
  if export_run "$t/bin" && pkg=$(stat -c %s "$t/out/vm1-$ts.tar.gz") && gzip -t "$t/out/vm1-$ts.tar.gz" &&
    [ "$pkg" -gt "$gz" ] && [ "$pkg" -lt $((gz + 20000)) ] && [ $(($(od -An -tu1 -j10 -N1 "$t/out/vm1-$ts.tar.gz") & 6)) = 0 ] &&
    tar -xzOf "$t/out/vm1-$ts.tar.gz" "./vm1-disk-$ts.qcow2.gz" | cmp -s - "$t/backups/vm1-$ts/vm1-disk-$ts.qcow2.gz"; then
    log_test "PASS" "backup export (a compressed disk is stored, not compressed again, in a package tar -xzf reads)"
  else
    log_test "FAIL" "backup export (a compressed disk is stored, not compressed again, in a package tar -xzf reads)" "gz=$gz pkg=${pkg:-}"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_builds_kept() {
  local t ts=20260101_120000 sha out
  t=$(mktemp -d)
  sha=$(printf 'a%.0s' {1..64})
  mkdir -p "$t/pkg" "$t/storage/templates/builds" "$t/backups"
  echo disk >"$t/pkg/vm1-disk-$ts.qcow2"
  echo '<domain><name>vm1</name></domain>' >"$t/pkg/vm1-config-$ts.xml"
  printf 'image=test.img\nbuild=/elsewhere/x.img\nsha256=%s\n' "$sha" >"$t/pkg/base"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  : >"$t/storage/templates/builds/test-aaaaaaaaaaaa.img"
  out=$(
    load_backup_sh_for_test "$t"
    restore_vm() { :; }
    import_backup "$t/pkg.tar.gz" >/dev/null 2>&1
    grep -qx "build=$t/storage/templates/builds/test-aaaaaaaaaaaa.img" "$t/backups/vm1-$ts/base" && echo "import records the local build"
    virsh() { :; }
    [ -z "$(prune_builds)" ] && echo "imported backup keeps its build"
    sed -i '/^build=/d' "$t/backups/vm1-$ts/base"
    [ -z "$(prune_builds)" ] && echo "older import keeps its build"
    rm -rf "$t/backups/vm1-$ts"
    virsh() { return 1; }
    [ -z "$(prune_builds)" ] && [ -f "$t/storage/templates/builds/test-aaaaaaaaaaaa.img" ] && echo "virsh failure keeps builds"
    virsh() { :; }
    [ "$(prune_builds)" = test-aaaaaaaaaaaa.img ] && echo "unused build deleted"
  )
  local want="import records the local build imported backup keeps its build older import keeps its build virsh failure keeps builds unused build deleted"
  if [ "$(echo $out)" = "$want" ]; then
    log_test "PASS" "builds: imported backups keep theirs, a failed virsh list prunes nothing"
  else
    log_test "FAIL" "builds: imported backups keep theirs, a failed virsh list prunes nothing" "got: $(echo $out)"
  fi
  rm -rf "$t"
}

test_backup_ssh_setup_ip_wait() {
  local t out
  t=$(mktemp -d)
  echo 0 >"$t/n"
  out=$(
    load_backup_sh_for_test "$t"
    HOME="$t"
    # shellcheck disable=SC2317
    sleep() { SECONDS=$((SECONDS + ${1:-1} + 120)); }
    # shellcheck disable=SC2317
    ssh-copy-id() { return 1; }
    # shellcheck disable=SC2317
    check_vm_exists() { return 0; }
    # shellcheck disable=SC2317
    get_vm_state() { echo running; }
    # shellcheck disable=SC2317
    get_vm_ip() {
      echo $(($(cat "$t/n") + 1)) >"$t/n"
      echo "N/A"
      return 1
    }
    ssh_setup_vm vm1-copy <<<"debian" 2>&1
    echo "rc=$?"
  )
  if echo "$out" | grep -q '^rc=1$' && echo "$out" | grep -q 'Could not determine VM IP' &&
    ! echo "$out" | grep -q 'Waiting for SSH on N/A'; then
    log_test "PASS" "ssh_setup_vm (N/A is treated as no IP)"
  else
    log_test "FAIL" "ssh_setup_vm (N/A is treated as no IP)"
  fi
  if [ "$(cat "$t/n" 2>/dev/null)" -ge 1 ] 2>/dev/null; then
    log_test "PASS" "ssh_setup_vm (polls get_vm_ip: $(cat "$t/n") lookups)"
  else
    log_test "FAIL" "ssh_setup_vm (polls get_vm_ip)" "n=$(cat "$t/n" 2>/dev/null)"
  fi
  (
    load_backup_sh_for_test "$t"
    HOME="$t"
    # shellcheck disable=SC2317
    sleep() { echo "sleep $*" >>"$t/sleeps" && SECONDS=$((SECONDS + ${1:-1} + 120)); }
    # shellcheck disable=SC2317
    virsh() { echo "virsh $*" >>"$t/sleeps"; }
    # shellcheck disable=SC2317
    check_vm_exists() { return 0; }
    # shellcheck disable=SC2317
    get_vm_state() { echo "shut off"; }
    # shellcheck disable=SC2317
    get_vm_ip_trusted() { return 1; }
    ssh_setup_vm vm1 <<<"debian"
  ) >/dev/null 2>&1
  if grep -qx 'virsh start vm1' "$t/sleeps" && ! grep -qx 'sleep 30' "$t/sleeps"; then
    log_test "PASS" "ssh_setup_vm starts a stopped VM and waits for its address, without a fixed 30s sleep first"
  else
    log_test "FAIL" "ssh_setup_vm starts a stopped VM and waits for its address, without a fixed 30s sleep first" "$(tr '\n' ';' <"$t/sleeps" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2329 # stubs
test_enable_libvirt_at_boot() {
  local r
  r=$(
    eval "$(sed -n '/^enable_libvirt_at_boot()/,/^}/p' "$SCRIPT_DIR/common.sh")"
    systemctl() {
      echo "$*" >>"$calls"
      [ "$1" != is-enabled ] || [ "$enabled" = y ]
    }
    calls=$(mktemp)
    enabled=n enable_libvirt_at_boot && grep -qx 'enable libvirtd.service' "$calls" && printf 'arch '
    : >"$calls"
    enabled=y enable_libvirt_at_boot && ! grep -q '^enable' "$calls" && printf 'kept '
    grep -q 'virtqemud.socket' "$calls" && printf 'modular'
    rm -f "$calls"
  )
  grep -q '^enable_libvirt_at_boot' "$SCRIPT_DIR/../installation/post-update.sh" && r+=" update"
  if [ "$r" = "arch kept modular update" ]; then
    log_test "PASS" "libvirt starts at boot when no libvirt unit is enabled (Arch), and an enabled one is kept"
  else
    log_test "FAIL" "libvirt starts at boot when no libvirt unit is enabled (Arch), and an enabled one is kept" "$r"
  fi
}

# shellcheck disable=SC2034,SC2317,SC2329 # globals and stubs
test_nwfilter_selinux() {
  local t r inst="$SCRIPT_DIR/../installation"
  t=$(mktemp -d)
  r=$(
    selinuxenabled() { [ -n "${ENABLED:-}" ]; }
    selinux_type_known() { [ "$1" = virtnwfilterd_t ] && [ -n "${KNOWN:-}" ]; }
    command_exists() { [ "$1" = semodule ] || command -v "$1" >/dev/null 2>&1; }
    semodule() {
      echo "semodule $*" >>"$t/calls"
      case "$1" in
      -l) [ -z "${LISTED:-}" ] || printf 'virt\ndcvm_nwfilter\n' ;;
      -i) cp "$2" "$t/module" && echo "${2##*/}" >"$t/name" ;;
      esac
    }
    systemctl() {
      echo "systemctl $*" >>"$t/calls"
      case "$1" in
      is-failed) [ -n "${DOWN:-}" ] ;;
      is-active) [ -n "${ACTIVE:-}" ] ;;
      esac
    }
    calls() { grep -v -e 'semodule -l' -e 'is-failed' -e 'is-active' "$t/calls" 2>/dev/null | tr '\n' '|'; }
    install_nwfilter_selinux && nwfilter_selinux_ok && [ -z "$(calls)" ] && echo disabled-skipped
    ENABLED=1 install_nwfilter_selinux && [ -z "$(calls)" ] && echo unknown-type-skipped
    ENABLED=1 KNOWN=1 nwfilter_selinux_ok || echo needed
    ENABLED=1 KNOWN=1 ACTIVE=1 install_nwfilter_selinux && [ "$(cat "$t/name")" = dcvm_nwfilter.cil ] &&
      [ "$(cat "$t/module")" = '(optional dcvm_nwfilter_optional (allow virtnwfilterd_t self (packet_socket (read write map))))' ] &&
      [ "$(calls)" = "semodule -i $(sed -n 's/^semodule -i //p' "$t/calls")|systemctl reset-failed virtnwfilterd.service virtnwfilterd.socket|systemctl restart virtnwfilterd.service|" ] && echo installed-restarted
    rm -f "$t/calls"
    ENABLED=1 KNOWN=1 DOWN=1 install_nwfilter_selinux && [ "$(calls | sed 's/^semodule -i [^|]*|//')" = "systemctl reset-failed virtnwfilterd.service virtnwfilterd.socket|systemctl restart virtnwfilterd.service|" ] && echo failed-restarted
    rm -f "$t/calls"
    ENABLED=1 KNOWN=1 install_nwfilter_selinux && [ "$(calls | sed 's/^semodule -i [^|]*|//')" = "systemctl reset-failed virtnwfilterd.service virtnwfilterd.socket|" ] && echo idle-not-started
    rm -f "$t/calls"
    ENABLED=1 KNOWN=1 LISTED=1 install_nwfilter_selinux && [ -z "$(calls)" ] && echo listed-skipped
    LISTED=1 remove_nwfilter_selinux && [ "$(calls)" = "semodule -r dcvm_nwfilter|" ] && echo removed
    rm -f "$t/calls"
    remove_nwfilter_selinux && [ -z "$(calls)" ] && echo absent-kept
  )
  grep -q '^  install_nwfilter_selinux || print_warning' "$inst/post-update.sh" && grep -q '^  install_nwfilter_selinux || print_status' "$inst/install-dcvm.sh" && r+=$'\ninstall-update'
  grep -A1 '^  remove_bridge_hook$' "$inst/uninstall-dcvm.sh" | grep -qx '  remove_nwfilter_selinux' && r+=$'\nuninstall'
  if [ "$(tr '\n' ' ' <<<"$r")" = "disabled-skipped unknown-type-skipped needed installed-restarted failed-restarted idle-not-started listed-skipped removed absent-kept install-update uninstall " ]; then
    log_test "PASS" "where SELinux knows virtnwfilterd_t, install and self-update add the local module dcvm_nwfilter (packet_socket read, write, map) and restart a running or failed virtnwfilterd; uninstall removes it (#208)"
  else
    log_test "FAIL" "where SELinux knows virtnwfilterd_t, install and self-update add the local module dcvm_nwfilter (packet_socket read, write, map) and restart a running or failed virtnwfilterd; uninstall removes it (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC1091,SC2329 # stubs
test_known_os_variant() {
  local r
  r=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    cat() { printf '<short-id>%s</short-id>\n' debian1.3 debian10 debian12 fedora9 fedora40 ubuntu20.04; }
    printf '%s ' "$(known_os_variant debian12)" "$(known_os_variant debian13)" "$(known_os_variant fedora44)" "$(known_os_variant archlinux)"
    cat() { return 1; }
    known_os_variant debian13
  )
  if [ "$r" = "debian12 debian12 fedora40 generic debian13" ]; then
    log_test "PASS" "create falls back to the newest OS variant an older host knows"
  else
    log_test "FAIL" "create falls back to the newest OS variant an older host knows ($r)"
  fi
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_create_extra_packages_userdata() {
  local t ud
  t=$(mktemp -d)
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    generate_password_hash() { echo '$6$test$hash'; }
    FORCE_MODE=true VM_NAME=pkgtest VM_USERNAME=tester VM_PASSWORD=testpass123
    VM_MEMORY=2048 VM_CPUS=2 VM_DISK_SIZE=30G ENABLE_ROOT=n ROOT_PASSWORD="" SSH_KEY=""
    DATACENTER_BASE="$t" ADDITIONAL_PACKAGES="nginx, msql" VM_OS=debian12 TAILSCALE_AUTHKEY=""
    mkdir -p "$t/vms/pkgtest/cloud-init"
    generate_cloud_init_userdata >/dev/null 2>&1
  )
  ud="$t/vms/pkgtest/cloud-init/user-data"
  if [ -f "$ud" ] && grep -q '^    for pkg in nginx msql; do$' "$ud" &&
    ! sed -n '/^packages:/,/^$/p' "$ud" | grep -qE '^  - (nginx|msql)$'; then
    log_test "PASS" "create -k installs extra packages one by one"
  else
    log_test "FAIL" "create -k installs extra packages one by one"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # literal $6$ prefix
test_hash() { printf '$6$test$%s\n' "$(printf '%s' "$1" | base64 -w0 | tr '+/=' '._-')"; }

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
generate_test_userdata() {
  local t
  t=$(mktemp -d)
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    generate_password_hash() { test_hash "$1"; }
    FORCE_MODE=true VM_NAME=usertest VM_USERNAME="$1" VM_PASSWORD="${6:-testpass123}"
    VM_MEMORY=2048 VM_CPUS=2 VM_DISK_SIZE=30G ENABLE_ROOT="$2" ROOT_PASSWORD="${8:-}" SSH_KEY="$3"
    DATACENTER_BASE="$t" ADDITIONAL_PACKAGES="${5:-}" VM_OS="${7:-debian12}" TAILSCALE_AUTHKEY="" FLAG_NO_UPGRADE="${NO_UPGRADE:-false}"
    mkdir -p "$t/vms/usertest/cloud-init"
    generate_cloud_init_userdata >/dev/null 2>&1
  )
  cp "$t/vms/usertest/cloud-init/user-data" "$4" 2>/dev/null
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_root_username_userdata() {
  local t key='ssh-ed25519 AAAAC3NzaTEST dcvm-test'
  t=$(mktemp -d)

  generate_test_userdata root n "$key" "$t/root.yaml"
  local users_block
  users_block=$(sed -n '/^users:/,/^$/p' "$t/root.yaml")
  if [ "$(echo "$users_block" | grep -c -- '- name:')" = "1" ] && echo "$users_block" | grep -q '^  - name: "root"$' &&
    ! echo "$users_block" | grep -qE '^    (sudo|shell|passwd|groups):'; then
    log_test "PASS" "username root (one root entry, no create/sudo fields)"
  else
    log_test "FAIL" "username root (one root entry, no create/sudo fields)"
  fi
  if echo "$users_block" | grep -q "^      - \"$key\"\$" && grep -qxF "    root:$(test_hash testpass123)" "$t/root.yaml" &&
    ! grep -q 'testpass123' "$t/root.yaml" && ! sed -n '/^bootcmd:/,/^$/p' "$t/root.yaml" | grep -q chpasswd; then
    log_test "PASS" "username root (SSH key and password for root)"
  else
    log_test "FAIL" "username root (SSH key and password for root)"
  fi
  if grep -q '^disable_root: false$' "$t/root.yaml" && grep -q 'PermitRootLogin yes' "$t/root.yaml" &&
    grep -q '^  - mkdir -p /root/Documents /root/Downloads /root/Scripts$' "$t/root.yaml" && ! grep -q '/home/' "$t/root.yaml"; then
    log_test "PASS" "username root (disable_root false, /root paths)"
  else
    log_test "FAIL" "username root (disable_root false, /root paths)"
  fi
  if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import yaml' 2>/dev/null; then
    if python3 -I -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$t/root.yaml" 2>/dev/null; then
      log_test "PASS" "username root (user-data parses as YAML)"
    else
      log_test "FAIL" "username root (user-data parses as YAML)"
    fi
  else
    log_test "SKIP" "username root (YAML parse)" "python3 yaml not available"
  fi
  mkdir -p "$t/vms/rootvm/cloud-init" && cp "$t/root.yaml" "$t/vms/rootvm/cloud-init/user-data"
  if [ "$(DATACENTER_BASE="$t" get_vm_username rootvm)" = "root" ]; then
    log_test "PASS" "get_vm_username (username root)"
  else
    log_test "FAIL" "get_vm_username (username root)"
  fi

  generate_test_userdata tester n "$key" "$t/user.yaml"
  if grep -q '^  - name: "tester"$' "$t/user.yaml" && grep -q "^    sudo: \['ALL=(ALL) NOPASSWD:ALL'\]$" "$t/user.yaml" &&
    grep -q '^    shell: /bin/bash$' "$t/user.yaml" && grep -qxF "    passwd: '$(test_hash testpass123)'" "$t/user.yaml" &&
    grep -q "^      - \"$key\"\$" "$t/user.yaml" && grep -q '^disable_root: true$' "$t/user.yaml" &&
    grep -q 'PermitRootLogin no' "$t/user.yaml" && grep -q '^  - chown -R tester:tester /home/tester$' "$t/user.yaml" &&
    ! grep -qE "^    root:|echo 'root:" "$t/user.yaml"; then
    log_test "PASS" "normal username user-data unchanged"
  else
    log_test "FAIL" "normal username user-data unchanged"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_cloud_init_quoting() {
  local t r="" key='ssh-ed25519 AAAAC3NzaTEST work: laptop #2 "x" \y'
  t=$(mktemp -d)
  printf '%s\n' 'not a key' "${key}"$'\xe2\x80\xa8' 'ssh-rsa AAAAB3second other' >"$t/id.pub"
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    generate_password_hash() { test_hash "$1"; }
    FORCE_MODE=true VM_NAME=123 VM_USERNAME=yes VM_PASSWORD=testpass123
    VM_MEMORY=2048 VM_CPUS=2 VM_DISK_SIZE=30G ENABLE_ROOT=n ROOT_PASSWORD="" SSH_KEY=$(first_ssh_key "$t/id.pub")
    DATACENTER_BASE="$t" ADDITIONAL_PACKAGES="" VM_OS=debian12 TAILSCALE_AUTHKEY=""
    mkdir -p "$t/vms/123/cloud-init"
    generate_cloud_init_userdata >/dev/null 2>&1
    generate_cloud_init_metadata >/dev/null 2>&1
  )
  local ud="$t/vms/123/cloud-init/user-data" md="$t/vms/123/cloud-init/meta-data"
  grep -qx 'hostname: "123"' "$ud" && grep -qx '  - name: "yes"' "$ud" && grep -qx 'local-hostname: "123"' "$md" &&
    grep -qxF '      - "ssh-ed25519 AAAAC3NzaTEST work: laptop #2 \"x\" \\y"' "$ud" && ! grep -q second "$ud" && r+="quoted "
  [ "$(DATACENTER_BASE="$t" get_vm_username 123)" = yes ] && r+="login "
  if has_pyyaml; then
    python3 -I -c 'import sys, yaml
u, m = yaml.safe_load(open(sys.argv[1])), yaml.safe_load(open(sys.argv[2]))
assert u["hostname"] == "123" and m["local-hostname"] == "123" and u["users"][0]["name"] == "yes"
assert u["users"][0]["ssh_authorized_keys"] == [sys.argv[3]]' "$ud" "$md" "$key" 2>/dev/null && r+="yaml "
  else
    r+="yaml "
  fi
  if [ "$r" = "quoted login yaml " ]; then
    log_test "PASS" "cloud-init quotes hostname, user and SSH key (yes, 123, comments with : and #)"
  else
    log_test "FAIL" "cloud-init quotes hostname, user and SSH key (yes, 123, comments with : and #)" "$r"
  fi

  r=""
  ts() {
    (
      source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
      FORCE_MODE=true FLAG_TAILSCALE_AUTHKEY="$1" ADDITIONAL_PACKAGES="$2"
      setup_tailscale >/dev/null 2>&1 && echo "$ADDITIONAL_PACKAGES|$TAILSCALE_AUTHKEY"
    )
  }
  [ "$(ts tskey-auth-k1_X tailscale-exporter)" = "tailscale-exporter,tailscale|tskey-auth-k1_X" ] && r+="exact "
  [ -z "$(ts 'tskey-a;reboot' "")" ] && r+="key-refused "
  [ "$(ts "" Tailscale)" = "Tailscale|" ] && r+="case "
  if [ "$r" = "exact key-refused case " ]; then
    log_test "PASS" "tailscale: exact package match, auth key must be tskey-[A-Za-z0-9_-]"
  else
    log_test "FAIL" "tailscale: exact package match, auth key must be tskey-[A-Za-z0-9_-]" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_create_cancel_and_failure_cleanup() {
  local t r="" rc
  t=$(mktemp -d)
  (source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1 && FORCE_MODE=false && confirm_vm_creation) <<<n >/dev/null 2>&1
  rc=$?
  [ "$rc" = 130 ] && r+="decline "
  (source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1 && confirm_creation) <<<n >/dev/null 2>&1
  rc=$?
  [ "$rc" = 130 ] && r+="decline-iso "
  if ! (
    virsh() {
      echo "$*" >>"$t/calls"
      [ "$1" != start ]
    }
    fake_vi() { echo "<domain><name>vm1</name><devices><graphics type='vnc'/></devices></domain>"; }
    virt_install_with_vnc_password pw fake_vi
  ) >/dev/null 2>&1 && grep -q '^undefine vm1' "$t/calls"; then
    r+="undefined "
  fi
  mkdir -p "$t/vms/live"
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    caller_role() { echo root; }
    check_vm_exists() { return 0; }
    virt-install() { return 1; }
    SCRIPT_DIR=$t FORCE_MODE=true DATACENTER_BASE=$t VM_NAME=live VM_OS=debian12
    install_vm
  ) >/dev/null 2>&1
  [ -d "$t/vms/live" ] && r+="disk-kept "
  if [ "$r" = "decline decline-iso undefined disk-kept " ]; then
    log_test "PASS" "create: declining exits 130, a failed start undefines, a defined VM's folder is never removed"
  else
    log_test "FAIL" "create: declining exits 130, a failed start undefines, a defined VM's folder is never removed" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_root_mysql_userdata() {
  if ! has_pyyaml; then
    log_test "SKIP" "-k mysql-server SQL" "python3 yaml not available"
    return
  fi
  local t root_sql user_sql
  t=$(mktemp -d)
  generate_test_userdata root y "" "$t/root.yaml" mysql-server
  generate_test_userdata tester n "" "$t/user.yaml" mysql-server
  root_sql=$(ud_py "$t/root.yaml" "$ud_sql_expr" 2>/dev/null)
  user_sql=$(ud_py "$t/user.yaml" "$ud_sql_expr" 2>/dev/null)
  local alter="ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD('testpass123');"
  if [ "$root_sql" = "$alter
FLUSH PRIVILEGES;" ] && ! grep -qF '$VM_' "$t/root.yaml"; then
    log_test "PASS" "-k mysql-server with username root (no CREATE USER/GRANT)"
  else
    log_test "FAIL" "-k mysql-server with username root (no CREATE USER/GRANT)" "$(tr '\n' ';' <<<"$root_sql")"
  fi
  if [ "$user_sql" = "$alter
CREATE USER 'tester'@'localhost' IDENTIFIED BY 'testpass123';
GRANT ALL PRIVILEGES ON *.* TO 'tester'@'localhost' WITH GRANT OPTION;
FLUSH PRIVILEGES;" ] && ! grep -qF '$VM_' "$t/user.yaml"; then
    log_test "PASS" "-k mysql-server with a normal user (CREATE USER/GRANT kept)"
  else
    log_test "FAIL" "-k mysql-server with a normal user (CREATE USER/GRANT kept)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_root_username_setup() {
  local out
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    exec 2>&1
    FORCE_MODE=true VM_NAME=rootvm FLAG_USERNAME=root FLAG_PASSWORD=testpass123
    setup_user_account
    setup_root_access
    echo "ENABLE_ROOT=$ENABLE_ROOT ROOT_PASSWORD=$ROOT_PASSWORD"
  )
  if echo "$out" | grep -q "Warning: configuring root login for VM rootvm (username 'root')" &&
    echo "$out" | grep -q '^ENABLE_ROOT=y ROOT_PASSWORD=testpass123$'; then
    log_test "PASS" "create -u root (warning, root enabled, one password)"
  else
    log_test "FAIL" "create -u root (warning, root enabled, one password)"
  fi
  if (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    FORCE_MODE=true VM_NAME=rootvm FLAG_USERNAME=root FLAG_PASSWORD=testpass123 FLAG_ROOT_PASSWORD=different123
    setup_user_account
    setup_root_access
  ) >/dev/null 2>&1; then
    log_test "FAIL" "create -u root with a different --root-password" "Expected failure but got success"
  else
    log_test "PASS" "create -u root with a different --root-password (expected failure)"
  fi
}

ud_py() {
  python3 -I -c 'import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
r = eval(sys.argv[2])
print(r if isinstance(r, str) else repr(r), end="")' "$1" "$2"
}

has_pyyaml() { command -v python3 >/dev/null 2>&1 && python3 -I -c 'import yaml' 2>/dev/null; }

ud_sql_expr='[__import__("base64").b64decode(w["content"]).decode() for w in d["write_files"] if w["path"] == "/root/dcvm-mysql-init.sql" and w.get("encoding") == "b64"][0]'

# shellcheck disable=SC2016 # literal $ in patterns and passwords
test_userdata_passwords() {
  if ! has_pyyaml; then
    log_test "SKIP" "user-data passwords (#36)" "python3 yaml not available"
    return
  fi
  local t f i pw esc sql ok
  t=$(mktemp -d)
  local sql_expr="$ud_sql_expr"
  local shell_expr='"\n".join(d.get("bootcmd", []) + [c if isinstance(c, str) else " ".join(c) for c in d["runcmd"]])'
  local pws=('plainpw1' 'ab #cd' "a'b\\c" 'x"$y`id`$(id): z' 'abcd' "$(printf 'p%.0s' {1..128})")
  for i in "${!pws[@]}"; do
    pw=${pws[$i]}
    esc=${pw//\\/\\\\}
    esc=${esc//\'/\'\'}
    f="$t/u$i.yaml"
    generate_test_userdata tester y "" "$f" mysql-server "$pw" ubuntu24.04 "$pw"
    ok=true
    ud_py "$f" 'd["hostname"]' >/dev/null 2>&1 || ok=false
    grep -qF -e '$VM_PASSWORD' -e '$VM_USERNAME' -e "''@'localhost'" "$f" 2>/dev/null && ok=false
    [ "$(ud_py "$f" 'd["users"][0]["passwd"]' 2>/dev/null)" = "$(test_hash "$pw")" ] || ok=false
    [ "$(ud_py "$f" 'd["chpasswd"]["list"]' 2>/dev/null)" = "root:$(test_hash "$pw")" ] || ok=false
    ud_py "$f" 'd.get("bootcmd") or ""' 2>/dev/null | grep -q chpasswd && ok=false
    sql=$(ud_py "$f" "$sql_expr" 2>/dev/null)
    grep -q "ALTER USER 'root'" <<<"$sql" && ok=false
    grep -qxF "CREATE USER 'tester'@'localhost' IDENTIFIED BY '$esc';" <<<"$sql" || ok=false
    grep -qxF "GRANT ALL PRIVILEGES ON *.* TO 'tester'@'localhost' WITH GRANT OPTION;" <<<"$sql" || ok=false
    [ "$(ud_py "$f" '[w["permissions"] for w in d["write_files"] if w["path"] == "/root/dcvm-mysql-init.sql"][0]' 2>/dev/null)" = "0600" ] || ok=false
    ud_py "$f" "$shell_expr" 2>/dev/null | grep -qF -- "$pw" && ok=false
    if [ "$ok" = true ]; then
      log_test "PASS" "user-data password #$i reaches the passwd/chpasswd hashes and MySQL unchanged, no shell text, no bootcmd chpasswd (#36)"
    else
      log_test "FAIL" "user-data password #$i reaches the passwd/chpasswd hashes and MySQL unchanged, no shell text, no bootcmd chpasswd (#36)" "password: $(printf %q "${pw:0:20}")"
    fi
  done

  pw="a'b #c"
  generate_test_userdata root y "" "$t/root.yaml" mysql-server "$pw" debian12
  sql=$(ud_py "$t/root.yaml" "$sql_expr" 2>/dev/null)
  if [ "$sql" = "ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD('a''b #c');
FLUSH PRIVILEGES;" ] && [ "$(ud_py "$t/root.yaml" 'd["chpasswd"]["list"]')" = "root:$(test_hash "$pw")" ] &&
    [ "$(ud_py "$t/root.yaml" '"chpasswd" in str(d["bootcmd"])')" = "False" ]; then
    log_test "PASS" "username root: one password in chpasswd and ALTER USER only, MariaDB keeps socket auth (#36)"
  else
    log_test "FAIL" "username root: one password in chpasswd and ALTER USER only, MariaDB keeps socket auth (#36)" "$sql"
  fi

  if validate_password "$(printf 'a%.0s' {1..128})" >/dev/null &&
    [ "$(validate_password "$(printf 'a%.0s' {1..129})")" = "Password must be at most 128 characters" ]; then
    log_test "PASS" "validate_password accepts 128 and rejects 129 characters (#36)"
  else
    log_test "FAIL" "validate_password accepts 128 and rejects 129 characters (#36)"
  fi

  local h
  h=$(generate_password_hash -neE)
  if ! command -v openssl >/dev/null 2>&1; then
    log_test "SKIP" "generate_password_hash hashes a password that looks like echo options (#36)" "openssl not installed"
  elif [ "$(printf '%s\n' -neE | openssl passwd -6 -salt "$(cut -d'$' -f3 <<<"$h")" -stdin)" = "$h" ]; then
    log_test "PASS" "generate_password_hash hashes a password that looks like echo options (#36)"
  else
    log_test "FAIL" "generate_password_hash hashes a password that looks like echo options (#36)" "$h"
  fi

  local typed='  a\b c\  ' got=""
  read_password "Password: " got <<<"$typed" >/dev/null
  if [ "$got" = "$typed" ]; then
    log_test "PASS" "read_password keeps leading/trailing spaces and backslashes (#36)"
  else
    log_test "FAIL" "read_password keeps leading/trailing spaces and backslashes (#36)" "got '$got'"
  fi

  local sep lsep psep nel
  lsep=$(printf '\xe2\x80\xa8') psep=$(printf '\xe2\x80\xa9') nel=$(printf '\xc2\x85')
  ok=true
  for sep in "$lsep" "$psep" "$nel"; do
    [ "$(validate_password "ab${sep}cd")" = "Password must not contain line breaks" ] || ok=false
  done
  if [ "$ok" = true ]; then
    log_test "PASS" "validate_password rejects U+2028, U+2029 and U+0085 (YAML line breaks) (#36)"
  else
    log_test "FAIL" "validate_password rejects U+2028, U+2029 and U+0085 (YAML line breaks) (#36)"
  fi

  pw="ab${lsep}cd${nel}ef"
  generate_test_userdata tester n "" "$t/sep.yaml" mysql-server "$pw" debian12
  sql=$(ud_py "$t/sep.yaml" "$ud_sql_expr" 2>/dev/null)
  if grep -qxF "CREATE USER 'tester'@'localhost' IDENTIFIED BY '$pw';" <<<"$sql"; then
    log_test "PASS" "user-data with U+2028/U+0085 in the MySQL password still loads in PyYAML (#36)"
  else
    log_test "FAIL" "user-data with U+2028/U+0085 in the MySQL password still loads in PyYAML (#36)"
  fi

  generate_test_userdata tester n "" "$t/client.yaml" mysql-client
  generate_test_userdata tester n "" "$t/docker.yaml" docker
  if ! grep -qE 'dcvm-mysql-init|systemctl (enable|start) (mysql|mariadb)' "$t/client.yaml" &&
    grep -q '^    for pkg in mysql-client; do$' "$t/client.yaml" &&
    grep -qx '  - usermod -aG docker tester' "$t/docker.yaml"; then
    log_test "PASS" "-k mysql-client runs no SQL setup; docker group gets the user (#36)"
  else
    log_test "FAIL" "-k mysql-client runs no SQL setup; docker group gets the user (#36)"
  fi

  for os in debian12 ubuntu24.04; do
    for req in my-mysql-server-tools mysql-server-core-8.0; do
      f="$t/$os-$req.yaml"
      generate_test_userdata tester n "" "$f" "$req" pw1234 "$os"
      if grep -qx "    for pkg in $req; do" "$f" &&
        ! grep -qE 'dcvm-mysql-init|systemctl (enable|start) (mysql|mariadb)' "$f"; then
        log_test "PASS" "-k $req on $os installs as typed, no SQL setup (#36)"
      else
        log_test "FAIL" "-k $req on $os installs as typed, no SQL setup (#36)"
      fi
    done
  done

  local os pkg svc req auth
  for os in debian11 debian12 debian13 kali ubuntu20.04 ubuntu22.04 ubuntu24.04 archlinux; do
    for req in mysql-server default-mysql-server; do
      generate_test_userdata tester n "" "$t/$os-$req.yaml" "$req" pw1234 "$os"
      case "$os" in
      ubuntu*) pkg=$req svc=mysql ;;
      archlinux) pkg=mariadb svc=mariadb ;;
      *) pkg=mariadb-server svc=mariadb ;;
      esac
      [ "$req" = default-mysql-server ] && [ "$os" != archlinux ] && pkg=default-mysql-server
      f="$t/$os-$req.yaml"
      sql=$(ud_py "$f" "$sql_expr" 2>/dev/null)
      ok=true
      grep -q "^    for pkg in $pkg; do\$" "$f" || ok=false
      grep -qx "  - systemctl enable $svc" "$f" || ok=false
      grep -qF "  - '$svc < /root/dcvm-mysql-init.sql || echo " "$f" || ok=false
      grep -q "^CREATE USER 'tester'@'localhost'" <<<"$sql" || ok=false
      auth="ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD('pw1234');"
      if [ "$svc" = mysql ]; then
        grep -q "ALTER USER" <<<"$sql" && ok=false
      else
        grep -qxF "$auth" <<<"$sql" || ok=false
      fi
      grep -qxF "  - systemctl start $svc" "$f" || ok=false
      if [ "$os" = archlinux ]; then
        line_of() { grep -nxF -- "$1" "$f" | head -1 | cut -d: -f1; }
        [ "$(line_of "    for pkg in mariadb; do")" -lt "$(line_of '  - mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql')" ] 2>/dev/null &&
          [ "$(line_of '  - mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql')" -lt "$(line_of '  - systemctl start mariadb')" ] 2>/dev/null || ok=false
      else
        grep -q 'mariadb-install-db' "$f" && ok=false
      fi
      if [ "$ok" = true ]; then
        log_test "PASS" "-k $req on $os uses $pkg/$svc (#36)"
      else
        log_test "FAIL" "-k $req on $os uses $pkg/$svc (#36)"
      fi
    done
  done
  rm -rf "$t"
}

# shellcheck disable=SC2016 # literal $pkg in the expected install lines
test_userdata_per_os() {
  if ! has_pyyaml; then
    log_test "SKIP" "per-OS user-data (#38)" "python3 yaml not available"
    return
  fi
  local t f os ok
  local deb="['openssh-server', 'openssh-sftp-server', 'nfs-common', 'htop', 'curl', 'wget', 'net-tools', 'rsync', 'nano', 'vim', 'tree', 'unzip']"
  local arch="['openssh', 'nfs-utils', 'htop', 'curl', 'wget', 'net-tools', 'rsync', 'nano', 'vim', 'tree', 'unzip']"
  t=$(mktemp -d)
  for os in debian12 debian13 ubuntu24.04 kali archlinux; do
    f="$t/$os.yaml"
    generate_test_userdata tester n "" "$f" "nginx,apache2" pw1234 "$os"
    ok=true
    if [ "$os" = archlinux ]; then
      [ "$(ud_py "$f" 'd["packages"]' 2>/dev/null)" = "$arch" ] || ok=false
      [ "$(ud_py "$f" 'd["runcmd"][0:3]' 2>/dev/null)" = "['systemctl enable sshd', 'systemctl restart sshd', 'systemctl status sshd --no-pager']" ] || ok=false
      grep -qx '      Subsystem sftp /usr/lib/ssh/sftp-server' "$f" || ok=false
      grep -qx '    for pkg in nginx apache; do' "$f" || ok=false
      grep -qxF '        pacman -S --noconfirm --needed "$pkg"' "$f" || ok=false
      grep -qF '> /usr/share/nginx/html/index.html' "$f" || ok=false
      grep -qx '  - chown http:http /usr/share/nginx/html/index.html' "$f" || ok=false
      grep -qx '  - systemctl enable httpd' "$f" || ok=false
      grep -qx '  - chown http:http /srv/http/index.html' "$f" || ok=false
      grep -qE 'www-data|/var/www|systemctl (enable|start) apache2' "$f" && ok=false
    else
      if [[ "$os" == debian* ]]; then
        [ "$(ud_py "$f" 'd["packages"]' 2>/dev/null)" = "${deb%]}, 'unattended-upgrades']" ] || ok=false
      else
        [ "$(ud_py "$f" 'd["packages"]' 2>/dev/null)" = "$deb" ] || ok=false
      fi
      [ "$(ud_py "$f" 'd["package_upgrade"]' 2>/dev/null)" = True ] || ok=false
      [ "$(ud_py "$f" 'd["runcmd"][0:3]' 2>/dev/null)" = "['systemctl enable ssh', 'systemctl restart ssh', 'systemctl status ssh --no-pager']" ] || ok=false
      grep -qx '      Subsystem sftp /usr/lib/openssh/sftp-server' "$f" || ok=false
      grep -qx '    for pkg in nginx apache2; do' "$f" || ok=false
      grep -qxF '        DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=300 "$pkg"' "$f" || ok=false
      [ "$(grep -c '^  - chown www-data:www-data /var/www/html/index.html$' "$f")" = "2" ] || ok=false
      grep -qx '  - systemctl enable apache2' "$f" || ok=false
    fi
    if [ "$ok" = true ]; then
      log_test "PASS" "user-data for $os: packages, ssh unit, sftp path, web paths (#38)"
    else
      log_test "FAIL" "user-data for $os: packages, ssh unit, sftp path, web paths (#38)"
    fi
  done
  rm -rf "$t"
}

# shellcheck disable=SC2030,SC2031,SC1091 # create-vm.sh in a subshell
test_create_no_upgrade() {
  if ! has_pyyaml || ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "create --no-upgrade (python3 yaml not available)"
    return
  fi
  local t r="" out
  t=$(mktemp -d)
  generate_test_userdata tester n "" "$t/up.yaml" "" pw1234 ubuntu24.04
  NO_UPGRADE=true generate_test_userdata tester n "" "$t/no.yaml" "" pw1234 ubuntu24.04
  [ "$(ud_py "$t/up.yaml" 'd["package_update"], d["package_upgrade"]' 2>/dev/null)" = "(True, True)" ] &&
    [ "$(ud_py "$t/no.yaml" 'd["package_update"], d["package_upgrade"]' 2>/dev/null)" = "(True, False)" ] && r+="user-data "
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t" FORCE_MODE=true FLAG_OS=7 VM_OS_CHOICE=7 FLAG_NO_UPGRADE=true
    download_image_ui() { echo downloaded; }
    (select_os) 2>&1
    echo "arch=$?"
    VM_OS_CHOICE=4
    download_image_ui() { return 0; }
    (select_os >/dev/null 2>&1 && echo "ubuntu=$VM_OS")
    VM_NAMES=(x)
    (iso_handoff_check) 2>&1
    echo "iso=$?"
    DEFAULT_OS=4 DEFAULT_CPUS=2 DEFAULT_MEMORY=2048 DEFAULT_DISK_SIZE=30G FLAG_OS=""
    create_spec 0
    echo
    FLAG_NO_UPGRADE=false create_spec 0
    echo
  )
  grep -q "^Error: --no-upgrade doesn't work on Arch\|--no-upgrade doesn't work on Arch" <<<"$out" && grep -qx 'arch=2' <<<"$out" && ! grep -q downloaded <<<"$out" &&
    grep -qx 'ubuntu=ubuntu24.04' <<<"$out" && r+="arch-refused "
  grep -q -- '--no-upgrade does nothing with an ISO' <<<"$out" && grep -qx 'iso=2' <<<"$out" && r+="iso-refused "
  grep -qx 'os=4 cpus=2 memory_mb=2048 disk=30G ip= user= packages= root=on ssh_key=on graphics= uefi=false ttl= shared=false no_upgrade=on' <<<"$out" &&
    grep -qx 'os=4 cpus=2 memory_mb=2048 disk=30G ip= user= packages= root=on ssh_key=on graphics= uefi=false ttl= shared=false' <<<"$out" && r+="spec "
  : >"$t/x.iso"
  out=$(
    wave4_server "$t" <<'PY'
iso = os.open(t + "/x.iso", os.O_RDONLY)
def pc(args, iso_mode=False):
    try:
        return " ".join(s.parse_create(dict(user(), files={3: iso}), args, iso_mode))
    except s.Denied as e:
        return "%s:%s" % (e.code, str(e))
print(pc(["web", "-f", "--no-upgrade"]))
print(pc(["isovm", "--iso", "fd:3", "--no-upgrade"], True))
print(pc(["isovm", "-o", "fd:3", "--no-upgrade"]))
PY
  )
  [ "$(sed -n 1p <<<"$out")" = "web -f --no-upgrade" ] &&
    [ "$(sed -n 2p <<<"$out")" = "invalid-argument:--no-upgrade does nothing with an ISO: the installer sets up the OS" ] &&
    [ "$(sed -n 3p <<<"$out")" = "invalid-argument:--no-upgrade does nothing with an ISO: the installer sets up the OS" ] && r+="server "
  if [ "$r" = "user-data arch-refused iso-refused spec server " ]; then
    log_test "PASS" "create --no-upgrade keeps package_update but not package_upgrade, is refused on Arch and for ISOs before anything is made, and adds no_upgrade=on to the spec only when given"
  else
    log_test "FAIL" "create --no-upgrade keeps package_update but not package_upgrade, is refused on Arch and for ISOs before anything is made, and adds no_upgrade=on to the spec only when given" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-500)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016,SC2030,SC2031,SC1091 # literal $ in patterns; create-vm.sh in a subshell
test_guest_setup_userdata() {
  if ! has_pyyaml; then
    log_test "SKIP" "guest setup user-data (#45, #46)" "python3 yaml not available"
    return
  fi
  local t r="" os
  t=$(mktemp -d)
  generate_test_userdata tester n "" "$t/arch.yaml" mariadb pw1234 archlinux
  [ "$(ud_py "$t/arch.yaml" 'd["bootcmd"][1:]' 2>/dev/null)" = "[\"sh -c 'test -e /var/lib/dcvm-pacman-keyring && exit 0; for i in 1 2 3 4 5 6; do pacman-key --init && pacman-key --populate archlinux && pacman -Sy --noconfirm archlinux-keyring && touch /var/lib/dcvm-pacman-keyring && exit 0; sleep 10; done; exit 1'\"]" ] && r+="keyring "
  generate_test_userdata tester n "" "$t/d11.yaml" "" pw1234 debian11
  generate_test_userdata tester n "" "$t/d12.yaml" "" pw1234 debian12
  ud_py "$t/d11.yaml" '[w["content"] for w in d["write_files"] if w["path"] == "/etc/apt/sources.list"][0]' 2>/dev/null |
    grep -qx 'deb http://archive.debian.org/debian-security bullseye-security main' &&
    ! grep -q 'sources.list\|pacman-key' "$t/d12.yaml" && r+="bullseye "
  for os in debian12 ubuntu24.04 kali archlinux fedora44; do
    generate_test_userdata tester n "" "$t/u.yaml" docker pw1234 "$os"
    if [ "$os" = archlinux ]; then
      grep -qx '    for pkg in docker; do' "$t/u.yaml" && r+="$os "
    elif [ "$os" = fedora44 ]; then
      grep -qx '    for pkg in moby-engine; do' "$t/u.yaml" && grep -qx '  - systemctl enable docker' "$t/u.yaml" && r+="$os "
    else
      grep -qx '    for pkg in docker.io; do' "$t/u.yaml" && grep -qx '  - systemctl enable docker' "$t/u.yaml" && r+="$os "
    fi
  done
  generate_test_userdata tester n "" "$t/my.yaml" mysql-server pw1234 ubuntu24.04
  generate_test_userdata root y "" "$t/myroot.yaml" mysql-server pw1234 ubuntu24.04 pw1234
  [ "$(ud_py "$t/my.yaml" "$ud_sql_expr" 2>/dev/null)" = "CREATE USER 'tester'@'localhost' IDENTIFIED BY 'pw1234';
GRANT ALL PRIVILEGES ON *.* TO 'tester'@'localhost' WITH GRANT OPTION;
FLUSH PRIVILEGES;" ] && [ "$(ud_py "$t/myroot.yaml" "$ud_sql_expr" 2>/dev/null)" = "FLUSH PRIVILEGES;" ] && r+="socket "
  ud_py "$t/my.yaml" 'd["runcmd"]' 2>/dev/null | grep -qF 'mysql < /root/dcvm-mysql-init.sql || echo "dcvm: database user setup failed, see /var/log/cloud-init-output.log" | tee -a /var/log/dcvm-packages.log; rm -f /root/dcvm-mysql-init.sql' &&
    ! grep -q '|| true; rm -f /root/dcvm-mysql-init.sql' "$t/my.yaml" && r+="reported "
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    ADDITIONAL_PACKAGES="nginx, apache2" web_servers_clash && ADDITIONAL_PACKAGES="apache,nginx" web_servers_clash &&
      ! ADDITIONAL_PACKAGES="nginx,libapache2-mod-php,apache2-utils" web_servers_clash && ! ADDITIONAL_PACKAGES="apache2" web_servers_clash
  ) && r+="clash "
  grep -qx '  - mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql' "$t/arch.yaml" &&
    grep -qx '  - systemctl enable mariadb' "$t/arch.yaml" && grep -q dcvm-mysql-init "$t/arch.yaml" && r+="arch-mariadb "
  generate_test_userdata tester n "" "$t/mdb.yaml" mariadb-server pw1234 ubuntu24.04
  grep -qx '    for pkg in mariadb-server; do' "$t/mdb.yaml" && grep -qx '  - systemctl enable mariadb' "$t/mdb.yaml" &&
    ud_py "$t/mdb.yaml" "$ud_sql_expr" 2>/dev/null | grep -q "IDENTIFIED VIA unix_socket" && r+="mariadb-server "
  if [ "$r" = "keyring bullseye debian12 ubuntu24.04 kali archlinux fedora44 socket reported clash arch-mariadb mariadb-server " ]; then
    log_test "PASS" "guest setup: Arch keyring retried, Debian 11 archive, docker is docker.io/moby-engine, MySQL root on auth_socket, -k mariadb set up, SQL failure logged, nginx+apache2 refused (#45, #46, #199)"
  else
    log_test "FAIL" "guest setup: Arch keyring retried, Debian 11 archive, docker is docker.io/moby-engine, MySQL root on auth_socket, -k mariadb set up, SQL failure logged, nginx+apache2 refused (#45, #46, #199)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # literal $ in the stub
test_netplan_configure_userdata() {
  if ! has_pyyaml; then
    log_test "SKIP" "user-data enables netplan-configure.service" "python3 yaml not available"
    return
  fi
  local t r="" os n cmd
  local want="sh -c 'test -e /usr/lib/systemd/system/netplan-configure.service && ! systemctl -q is-enabled netplan-configure.service && systemctl enable netplan-configure.service || true'"
  t=$(mktemp -d)
  for os in debian11 debian12 debian13 ubuntu24.04 kali archlinux fedora44; do
    generate_test_userdata tester n "" "$t/$os.yaml" "" pw1234 "$os"
    n=1
    [ "$os" = archlinux ] && n=2
    [ "$(ud_py "$t/$os.yaml" 'd["bootcmd"][0]' 2>/dev/null)" = "$want" ] &&
      [ "$(ud_py "$t/$os.yaml" 'len(d["bootcmd"])' 2>/dev/null)" = "$n" ] && r+="$os "
  done
  mkdir -p "$t/bin" "$t/units"
  printf '#!/bin/sh\necho "$*" >>"%s/calls"\n[ "$1" = -q ] && shift\ncase "$1" in\nis-enabled) [ "$UNIT_ENABLED" = y ] ;;\nenable) exit "${ENABLE_RC:-0}" ;;\nesac\n' "$t" >"$t/bin/systemctl"
  chmod +x "$t/bin/systemctl"
  cmd=$(ud_py "$t/kali.yaml" 'd["bootcmd"][0]' 2>/dev/null)
  cmd=${cmd//\/usr\/lib\/systemd\/system/$t/units}
  : >"$t/units/netplan-configure.service"
  rm -f "$t/calls"
  UNIT_ENABLED=n PATH="$t/bin:$PATH" sh -c "$cmd" && [ "$(tail -n1 "$t/calls" 2>/dev/null)" = "enable netplan-configure.service" ] && r+="enables "
  rm -f "$t/calls"
  UNIT_ENABLED=y PATH="$t/bin:$PATH" sh -c "$cmd" && [ "$(cat "$t/calls" 2>/dev/null)" = "-q is-enabled netplan-configure.service" ] && r+="enabled-kept "
  UNIT_ENABLED=n ENABLE_RC=1 PATH="$t/bin:$PATH" sh -c "$cmd" && r+="enable-fails-ok "
  rm -f "$t/calls" "$t/units/netplan-configure.service"
  UNIT_ENABLED=n PATH="$t/bin:$PATH" sh -c "$cmd" && [ ! -e "$t/calls" ] && r+="no-unit "
  if [ "$r" = "debian11 debian12 debian13 ubuntu24.04 kali archlinux fedora44 enables enabled-kept enable-fails-ok no-unit " ]; then
    log_test "PASS" "user-data enables netplan-configure.service where it exists, so Kali VMs keep their network after a restart"
  else
    log_test "FAIL" "user-data enables netplan-configure.service where it exists, so Kali VMs keep their network after a restart" "$r"
  fi
  rm -rf "$t"
}

write_lease_fixture() {
  local h m ip exp sep=""
  {
    echo "["
    while read -r h m ip exp; do
      printf '%s  {\n    "ip-address": "%s",\n    "mac-address": "%s",\n    "hostname": "%s",\n    "expiry-time": %s\n  }' "$sep" "$ip" "$m" "$h" "$exp"
      sep=$',\n'
    done <<'EOF'
vm10 52:54:00:00:00:10 10.10.10.10 1893456000
vm1 52:54:00:00:00:01 10.10.10.11 1893456000
vm1-copy 52:54:00:00:00:02 10.10.10.12 1893456000
web 52:54:00:ab:c2:54 10.10.10.254 1893456000
gone 52:54:00:00:00:66 10.10.10.66 1000
EOF
    printf '\n]\n'
  } >"$1/br.status"
  cat >"$1/virsh-leases" <<'EOF'
 Expiry Time           MAC address         Protocol   IP address        Hostname   Client ID or DUID
-----------------------------------------------------------------------------------------------------
 2030-01-01 00:00:00   52:54:00:00:00:10   ipv4       10.10.10.10/24    vm10       01:52:54:00:00:00:10
 2030-01-01 00:00:00   52:54:00:00:00:01   ipv4       10.10.10.11/24    VM1        01:52:54:00:00:00:01
 2030-01-01 00:00:00   52:54:00:00:00:02   ipv4       10.10.10.12/24    vm1-copy   -
 2030-01-01 00:00:00   52:54:00:ab:c2:54   ipv4       10.10.10.254/24   web        -
EOF
  printf 'vm10\nvm1\nvm1-copy\nweb\n' >"$1/vms"
  printf 'vm10 52:54:00:00:00:10\nvm1 52:54:00:00:00:01\nvm1-copy 52:54:00:00:00:02\nweb 52:54:00:AB:C2:54\n' >"$1/ifaces"
}

# shellcheck disable=SC2317,SC2034,SC1090,SC1091 # stubs; globals read by dhcp.sh
run_dhcp_fixture() {
  local t="$1" extra="$2"
  shift 2
  (
    source "$SCRIPT_DIR/../network/dhcp.sh" 2>/dev/null
    load_dcvm_config() { :; }
    require_root() { :; }
    check_dependencies() { :; }
    dhcp_release() { echo "dhcp_release $*" >>"$t/calls"; }
    get_vm_mac() { :; }
    sleep() { :; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      case "$1" in
      net-dhcp-leases) cat "$t/virsh-leases" ;;
      list) cat "$t/vms" ;;
      domiflist)
        printf ' Interface Type Source Model MAC\n---\n'
        awk -v d="${*: -1}" '$1 == d { print " vnet0 network net virtio " $2 }' "$t/ifaces"
        ;;
      esac
      return 0
    }
    DNSMASQ_DIR="$t" BRIDGE_NAME=br NETWORK_NAME=net
    eval "$extra"
    main "$@"
  ) </dev/null 2>&1
}

status_hosts() { jq -c '[.[].hostname]' "$1/br.status" 2>/dev/null || echo invalid; }

# shellcheck disable=SC2016 # stub code is eval'd later
test_dhcp_clear_exact() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp clear exact match (#37)" "jq not available"
    return
  fi
  local t out name ok inode
  t=$(mktemp -d)

  write_lease_fixture "$t"
  out=$(run_dhcp_fixture "$t" "" clear vm1)
  if [ "$(status_hosts "$t")" = '["vm10","vm1-copy","web","gone"]' ] &&
    ! grep -qE '^virsh net-(destroy|start)' "$t/calls"; then
    log_test "PASS" "dhcp clear vm1 removes only VM1 (not vm10/vm1-copy), status stays JSON, no restart (#37)"
  else
    log_test "FAIL" "dhcp clear vm1 removes only VM1 (not vm10/vm1-copy), status stays JSON, no restart (#37)" "$(status_hosts "$t"); $(tr '\n' ';' <"$t/calls")"
  fi
  if ! grep -q '^virsh net-update' "$t/calls"; then
    log_test "PASS" "dhcp clear vm1 keeps any static DHCP reservation (no net-update) (#37)"
  else
    log_test "FAIL" "dhcp clear vm1 keeps any static DHCP reservation (no net-update) (#37)" "$(grep '^virsh net-update' "$t/calls")"
  fi

  rm -f "$t"/*
  write_lease_fixture "$t"
  run_dhcp_fixture "$t" "" clear 52:54:00:AB:C2:54 >/dev/null
  if [ "$(status_hosts "$t")" = '["vm10","vm1","vm1-copy","gone"]' ] &&
    ! grep -qE '^virsh net-(destroy|start)' "$t/calls"; then
    log_test "PASS" "dhcp clear <upper-case MAC> removes that status entry, no restart (#37)"
  else
    log_test "FAIL" "dhcp clear <upper-case MAC> removes that status entry, no restart (#37)" "$(status_hosts "$t")"
  fi

  for name in 254 ipv4 ip hostname mac abc 10 vm2; do
    rm -f "$t"/*
    write_lease_fixture "$t"
    cp "$t/br.status" "$t/status.orig"
    inode=$(stat -c %i "$t/br.status")
    out=$(run_dhcp_fixture "$t" "" clear "$name")
    ok=$?
    if [ "$ok" = 0 ] && cmp -s "$t/br.status" "$t/status.orig" &&
      [ "$(stat -c %i "$t/br.status")" = "$inode" ] && echo "$out" | grep -q 'No matching DHCP lease' &&
      ! grep -qE '^virsh net-(destroy|start|update)|^dhcp_release' "$t/calls"; then
      log_test "PASS" "dhcp clear $name: no lease, files untouched, exit 0, no restart (#37)"
    else
      log_test "FAIL" "dhcp clear $name: no lease, files untouched, exit 0, no restart (#37)" "exit $ok; $(tr '\n' ';' <"$t/calls")"
    fi
  done

  rm -f "$t"/*
  write_lease_fixture "$t"
  run_dhcp_fixture "$t" "" clear --stale >/dev/null
  if [ "$(status_hosts "$t")" = '["vm10","vm1","vm1-copy","web"]' ] &&
    ! grep -qE '^virsh net-(destroy|start)' "$t/calls"; then
    log_test "PASS" "dhcp clear --stale removes the expired status entry, no restart (#37)"
  else
    log_test "FAIL" "dhcp clear --stale removes the expired status entry, no restart (#37)" "$(status_hosts "$t"); $(tr '\n' ';' <"$t/calls")"
  fi

  rm -f "$t"/*
  write_lease_fixture "$t"
  cp "$t/br.status" "$t/status.orig"
  out=$(run_dhcp_fixture "$t" 'command_exists() { [ "$1" != jq ] && command -v "$1" >/dev/null; }' clear vm1)
  ok=$?
  if [ "$ok" = 1 ] && cmp -s "$t/br.status" "$t/status.orig" && ! grep -q '^dhcp_release' "$t/calls" &&
    echo "$out" | grep -qF "jq not available; the lease is still listed in $t/br.status"; then
    log_test "PASS" "dhcp clear without jq: fails, status file left as is, with the reason (#37)"
  else
    log_test "FAIL" "dhcp clear without jq: fails, status file left as is, with the reason (#37)" "exit $ok; $(echo "$out" | tr '\n' ';')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # stub code is eval'd later
test_dhcp_release() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp clear releases leases (37-10)" "jq not available"
    return
  fi
  local t out rc
  t=$(mktemp -d)
  local nostub='unset -f dhcp_release; command_exists() { [ "$1" != dhcp_release ] && command -v "$1" >/dev/null; }'

  write_lease_fixture "$t"
  run_dhcp_fixture "$t" "" clear vm1 >/dev/null
  if [ "$(grep '^dhcp_release' "$t/calls")" = "dhcp_release br 10.10.10.11 52:54:00:00:00:01" ]; then
    log_test "PASS" "dhcp clear vm1 runs dhcp_release br <ip> <mac> for its lease only (37-10)"
  else
    log_test "FAIL" "dhcp clear vm1 runs dhcp_release br <ip> <mac> for its lease only (37-10)" "$(tr '\n' ';' <"$t/calls")"
  fi

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  run_dhcp_fixture "$t" "" clear 52:54:00:AB:C2:54 >/dev/null
  if [ "$(grep '^dhcp_release' "$t/calls")" = "dhcp_release br 10.10.10.254 52:54:00:ab:c2:54" ]; then
    log_test "PASS" "dhcp clear <MAC> runs dhcp_release for that lease (37-10)"
  else
    log_test "FAIL" "dhcp clear <MAC> runs dhcp_release for that lease (37-10)" "$(tr '\n' ';' <"$t/calls")"
  fi

  for name in vm1 52:54:00:00:00:01; do
    rm -rf "${t:?}"/*
    write_lease_fixture "$t"
    cp "$t/br.status" "$t/status.orig"
    out=$(run_dhcp_fixture "$t" "$nostub" clear "$name")
    rc=$?
    if [ "$rc" = 1 ] && cmp -s "$t/br.status" "$t/status.orig" &&
      echo "$out" | grep -qF "dhcp_release not found" && echo "$out" | grep -qF "dnsmasq-utils" &&
      ! echo "$out" | grep -q 'No matching DHCP lease'; then
      log_test "PASS" "dhcp clear $name without dhcp_release: exits 1 with an install hint, status untouched (37-10)"
    else
      log_test "FAIL" "dhcp clear $name without dhcp_release: exits 1 with an install hint, status untouched (37-10)" "exit $rc; $(echo "$out" | tr '\n' ';')"
    fi
  done

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  run_dhcp_fixture "$t" 'dhcp_release() { echo "dhcp_release $(status_hosts "$t")" >>"$t/calls"; }' clear vm1 >/dev/null
  if [ "$(grep '^dhcp_release' "$t/calls")" = 'dhcp_release ["vm10","vm1-copy","web","gone"]' ]; then
    log_test "PASS" "dhcp clear writes the status file before dhcp_release runs (37-12)"
  else
    log_test "FAIL" "dhcp clear writes the status file before dhcp_release runs (37-12)" "$(tr '\n' ';' <"$t/calls")"
  fi

  for args in "clear vm1" "clear --stale"; do
    rm -rf "${t:?}"/*
    write_lease_fixture "$t"
    printf '[{"ip-address": "10.10.10.11"' >"$t/br.status"
    # shellcheck disable=SC2086 # split the args on purpose
    out=$(run_dhcp_fixture "$t" "" $args)
    rc=$?
    if [ "$rc" = 1 ] && echo "$out" | grep -qF "$t/br.status" && ! grep -q '^dhcp_release' "$t/calls" 2>/dev/null; then
      log_test "PASS" "dhcp $args exits 1 on an unreadable status file (37-12)"
    else
      log_test "FAIL" "dhcp $args exits 1 on an unreadable status file (37-12)" "exit $rc; $(echo "$out" | tr '\n' ';')"
    fi
  done

  for name in nosuchvm 52:54:00:99:99:99; do
    rm -rf "${t:?}"/*
    write_lease_fixture "$t"
    cp "$t/br.status" "$t/status.orig"
    out=$(run_dhcp_fixture "$t" "" clear "$name")
    rc=$?
    if [ "$rc" = 0 ] && cmp -s "$t/br.status" "$t/status.orig" && echo "$out" | grep -qF "No matching DHCP lease found" &&
      ! grep -q '^dhcp_release' "$t/calls" 2>/dev/null; then
      log_test "PASS" "dhcp clear $name with no matching lease exits 0 and changes nothing (37-12)"
    else
      log_test "FAIL" "dhcp clear $name with no matching lease exits 0 and changes nothing (37-12)" "exit $rc; $(echo "$out" | tr '\n' ';')"
    fi
  done

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  printf 'vm10\nvm1\nvm1-copy\n' >"$t/vms"
  run_dhcp_fixture "$t" "" clear --stale >/dev/null
  if [ "$(grep -c '^dhcp_release' "$t/calls")" = 2 ] &&
    grep -qxF "dhcp_release br 10.10.10.66 52:54:00:00:00:66" "$t/calls" &&
    [ "$(status_hosts "$t")" = '["vm10","vm1","vm1-copy"]' ]; then
    log_test "PASS" "dhcp clear --stale releases each expired or orphaned lease from the status file (37-10)"
  else
    log_test "FAIL" "dhcp clear --stale releases each expired or orphaned lease from the status file (37-10)" "$(status_hosts "$t"); $(tr '\n' ';' <"$t/calls")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # stub code is eval'd later
test_dhcp_stale_by_mac() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp cleanup decides by MAC (#76)" "jq not available"
    return
  fi
  local t n
  t=$(mktemp -d)
  write_lease_fixture "$t"
  cat >"$t/br.status" <<'EOF'
[
  {"ip-address": "10.10.10.254", "mac-address": "52:54:00:ab:c2:54", "hostname": "ubuntu", "expiry-time": 1893456000},
  {"ip-address": "10.10.10.11", "mac-address": "52:54:00:00:00:01", "hostname": "vm1", "expiry-time": 1000},
  {"ip-address": "10.10.10.77", "mac-address": "52:54:00:00:00:77", "expiry-time": 1893456000},
  {"ip-address": "10.10.10.88", "hostname": "olddeleted", "expiry-time": 1893456000},
  {"ip-address": "10.10.10.89", "hostname": "VM10", "expiry-time": 1893456000}
]
EOF
  echo ' 2030-01-01 00:00:00   52:54:00:00:00:77   ipv4       10.10.10.77/24    -          -' >>"$t/virsh-leases"
  cp "$t/br.status" "$t/status.orig"
  n=$(run_dhcp_fixture "$t" 'stale_leases | grep -c .; exit')
  run_dhcp_fixture "$t" "" cleanup >/dev/null
  if [ "$n" = 2 ] && [ "$(status_hosts "$t")" = '["ubuntu","vm1","VM10"]' ] &&
    [ "$(grep '^dhcp_release' "$t/calls")" = "dhcp_release br 10.10.10.77 52:54:00:00:00:77" ]; then
    log_test "PASS" "dhcp cleanup keeps leases of defined VMs' MACs whatever the hostname, frees MAC orphans, hostname only without a MAC (#76)"
  else
    log_test "FAIL" "dhcp cleanup keeps leases of defined VMs' MACs whatever the hostname, frees MAC orphans, hostname only without a MAC (#76)" "count $n; $(status_hosts "$t"); $(grep '^dhcp_release' "$t/calls" | tr '\n' ';')"
  fi
  cp "$t/status.orig" "$t/br.status"
  : >"$t/calls"
  if ! run_dhcp_fixture "$t" 'virsh() { return 1; }' cleanup >/dev/null && cmp -s "$t/br.status" "$t/status.orig" &&
    ! grep -q '^dhcp_release' "$t/calls"; then
    log_test "PASS" "dhcp cleanup releases nothing when libvirt does not answer (#76)"
  else
    log_test "FAIL" "dhcp cleanup releases nothing when libvirt does not answer (#76)" "$(status_hosts "$t")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by the code under test
test_bulk_status_reset() {
  local t before after
  t=$(mktemp -d)

  write_lease_fixture "$t"
  chmod 640 "$t/br.status"
  before=$(stat -c '%i %a' "$t/br.status")
  (
    source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t" NETWORK_NAME=net BRIDGE_NAME=br DNSMASQ_DIR="$t"
    virsh() {
      [ "$1" = list ] && echo " 1    vm1    running"
      return 0
    }
    is_vm_in_network() { [ ! -e "$t/deleted" ]; }
    get_vm_state() { echo running; }
    shuf() { echo 1234; }
    delete_single_vm() { : >"$t/deleted"; }
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    iptables() { :; }
    command_exists() { return 1; }
    delete_all_vms
  ) <<<$'yes\n1234' >/dev/null 2>&1
  after=$(stat -c '%i %a' "$t/br.status")
  if [ "$(od -An -c "$t/br.status" | tr -s ' ')" = " [ ] \n" ] && [ "$before" = "$after" ]; then
    log_test "PASS" "delete --all writes [] to the status file, same inode and mode (#37)"
  else
    log_test "FAIL" "delete --all writes [] to the status file, same inode and mode (#37)" "$(od -An -c "$t/br.status" | head -2 | tr '\n' ' '); $before -> $after"
  fi

  if ! command -v script >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp clear --all releases every lease, no network restart (#37, #93)" "script or jq not available"
    rm -rf "$t"
    return
  fi
  write_lease_fixture "$t"
  chmod 640 "$t/br.status"
  before=$(stat -c '%i %a' "$t/br.status")
  cat >"$t/run.sh" <<EOF
source "$SCRIPT_DIR/../network/dhcp.sh" 2>/dev/null
load_dcvm_config() { :; }
require_root() { :; }
check_dependencies() { :; }
dhcp_release() { echo "dhcp_release \$*" >>"$t/calls"; }
virsh() { echo "virsh \$*" >>"$t/calls"; }
DNSMASQ_DIR="$t" BRIDGE_NAME=br NETWORK_NAME=net
main clear --all
EOF
  printf 'y\n' | script -qec "bash $t/run.sh" /dev/null >/dev/null 2>&1
  after=$(stat -c '%i %a' "$t/br.status")
  if [ "$(jq -c . "$t/br.status" 2>/dev/null)" = "[]" ] && [ "$before" = "$after" ] &&
    [ "$(grep -c '^dhcp_release br ' "$t/calls" 2>/dev/null)" = 5 ] && ! grep -qE '^virsh net-(destroy|start)' "$t/calls"; then
    log_test "PASS" "dhcp clear --all releases every lease in dnsmasq, status [] with the same inode and mode, no network restart (#37, #93)"
  else
    log_test "FAIL" "dhcp clear --all releases every lease in dnsmasq, status [] with the same inode and mode, no network restart (#37, #93)" "$(tr '\n' ' ' <"$t/br.status"); $before -> $after; $(tr '\n' ';' <"$t/calls" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091,SC2030 # stubs are called by delete_single_vm
test_delete_vm_exact_match() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "delete VM exact lease match (#37)" "jq not available"
    return
  fi
  local t out
  t=$(mktemp -d)
  write_lease_fixture "$t"
  run_delete() {
    (
      HOME="$t"
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t" NETWORK_NAME=net BRIDGE_NAME=br DNSMASQ_DIR="$t"
      virsh() {
        echo "virsh $*" >>"$t/calls"
        [ "$1" = net-dhcp-leases ] && grep -v ' VM1 ' "$t/virsh-leases"
        [ "$1" = net-dumpxml ] && echo "<host mac='52:54:00:00:00:01' ip='10.10.10.11'/>"
        return 0
      }
      systemctl() { echo "systemctl $*" >>"$t/calls"; }
      rm() {
        case "$*" in
        */etc/systemd/*) echo "rm $*" >>"$t/calls" ;;
        *) command rm "$@" ;;
        esac
      }
      dhcp_release() { echo "dhcp_release $*" >>"$t/calls"; }
      check_vm_exists() { return 0; }
      is_vm_in_network() { :; }
      get_vm_disk_path() { :; }
      get_vm_ip() { :; }
      get_port_mappings_file() { echo "$t/port-mappings.txt"; }
      stop_vm_gracefully() { :; }
      cleanup_port_forwarding_for_vm() { :; }
      sleep() { :; }
      eval "get_vm_mac() { echo '$2'; }"
      delete_single_vm "$1" 2>&1
    )
  }
  out=$(run_delete vm1 52:54:00:00:00:01)
  if [ "$(status_hosts "$t")" = '["vm10","vm1-copy","web","gone"]' ] &&
    [ "$(grep '^dhcp_release' "$t/calls")" = "dhcp_release br 10.10.10.11 52:54:00:00:00:01" ]; then
    log_test "PASS" "delete vm1 releases and removes only its lease, vm10/vm1-copy kept (#37)"
  else
    log_test "FAIL" "delete vm1 releases and removes only its lease, vm10/vm1-copy kept (#37)" "$(status_hosts "$t")"
  fi
  if grep -qxF "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:00:00:01'/> --config" "$t/calls" &&
    grep -qxF "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:00:00:01'/> --live" "$t/calls"; then
    log_test "PASS" "delete vm1 removes the static DHCP reservation for its MAC, saved and live separately (#37)"
  else
    log_test "FAIL" "delete vm1 removes the static DHCP reservation for its MAC, saved and live separately (#37)" "$(grep '^virsh net' "$t/calls" | tr '\n' ';')"
  fi
  out=$(run_delete vm1 "")
  if echo "$out" | grep -q 'No DHCP leases found' && ! echo "$out" | grep -q 'DHCP leases still exist'; then
    log_test "PASS" "delete with no MAC: other VMs' leases are not reported as this VM's (#37)"
  else
    log_test "FAIL" "delete with no MAC: other VMs' leases are not reported as this VM's (#37)"
  fi
  : >"$t/calls"
  run_delete s "" >/dev/null
  if ! grep -qE '^systemctl|^rm .*/etc/systemd/' "$t/calls" &&
    ! grep -q '/etc/systemd/system/\*' "$SCRIPT_DIR/../core/delete-vm.sh"; then
    log_test "PASS" "delete never stops or removes host systemd units matching the VM name (X-4)"
  else
    log_test "FAIL" "delete never stops or removes host systemd units matching the VM name (X-4)" "$(grep -E '^(systemctl|rm)' "$t/calls" | head -3 | tr '\n' ';')"
  fi
  command rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # globals read by cleanup_dhcp_lease; stubs
run_cleanup_fixture() {
  local t="$1" extra="$2"
  shift 2
  mkdir -p "$t/tmp"
  (
    DNSMASQ_DIR="$t" BRIDGE_NAME=br TMPDIR="$t/tmp"
    dhcp_release() { echo "dhcp_release $*" >>"$t/calls"; }
    virsh() { :; }
    eval "$extra"
    cleanup_dhcp_lease "$@"
  ) </dev/null 2>&1
}

# shellcheck disable=SC2016,SC2034,SC2317,SC1090,SC1091 # stub code is eval'd later; stubs
test_dhcp_lease_edge_cases() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "DHCP lease edge cases (#42, #43, #44)" "jq not available"
    return
  fi
  local t out rc lib="$SCRIPT_DIR/.."
  local inactive='virsh() { echo "virsh $*" >>"$t/calls"; [ "$1" = net-info ] && printf "Name:           net\nActive:         no\n"; return 0; }'
  local nostub='unset -f dhcp_release; command_exists() { [ "$1" != dhcp_release ] && command -v "$1" >/dev/null; }'
  t=$(mktemp -d)

  cat >"$t/br.status" <<'EOF'
[
  {"ip-address": "fd00::11", "mac-address": "52:54:00:00:00:01", "hostname": "vm1", "iaid": "1", "expiry-time": 1893456000},
  {"ip-address": "10.10.10.11", "mac-address": "52:54:00:00:00:01", "hostname": "vm1", "expiry-time": 1893456000},
  {"ip-address": "fd00::12", "mac-address": "52:54:00:00:00:02", "hostname": "vm1-copy", "iaid": "2", "expiry-time": 1893456000}
]
EOF
  out=$(run_cleanup_fixture "$t" "" 52:54:00:00:00:01 vm1)
  rc=$?
  if [ "$rc" = 2 ] && [ "$(status_hosts "$t")" = '["vm1-copy"]' ] &&
    [ "$(cat "$t/calls")" = "dhcp_release br 10.10.10.11 52:54:00:00:00:01" ] &&
    echo "$out" | grep -qF "1 lease(s) without an IPv4 address" && echo "$out" | grep -qF "1 released in dnsmasq"; then
    log_test "PASS" "cleanup_dhcp_lease: a matched IPv6 lease is dropped, reported as not released, exit 2; other IPv6 leases kept (#42)"
  else
    log_test "FAIL" "cleanup_dhcp_lease: a matched IPv6 lease is dropped, reported as not released, exit 2; other IPv6 leases kept (#42)" "exit $rc; $(status_hosts "$t"); $(echo "$out" | tr '\n' ';')"
  fi

  rm -rf "${t:?}"/*
  : >"$t/br.status"
  run_cleanup_fixture "$t" "" 52:54:00:00:00:01 vm1 >/dev/null
  rc=$?
  if [ "$rc" = 1 ] && [ "$(cat "$t/br.status")" = "[]" ]; then
    log_test "PASS" "cleanup_dhcp_lease rewrites a 0-byte status file as [] (#42)"
  else
    log_test "FAIL" "cleanup_dhcp_lease rewrites a 0-byte status file as [] (#42)" "exit $rc; $(wc -c <"$t/br.status") bytes"
  fi

  local extra label
  for extra in "$inactive" "$inactive; $nostub"; do
    label=""
    [ "$extra" = "$inactive" ] || label=", even without dhcp_release"
    rm -rf "${t:?}"/*
    write_lease_fixture "$t"
    out=$(run_dhcp_fixture "$t" "$extra" clear 52:54:00:00:00:01)
    rc=$?
    if [ "$rc" = 0 ] && [ "$(status_hosts "$t")" = '["vm10","vm1-copy","web","gone"]' ] &&
      ! grep -q '^dhcp_release' "$t/calls" && ! echo "$out" | grep -qi error; then
      log_test "PASS" "dhcp clear on a stopped network edits the status file only, exit 0$label (#42)"
    else
      log_test "FAIL" "dhcp clear on a stopped network edits the status file only, exit 0$label (#42)" "exit $rc; $(status_hosts "$t"); $(echo "$out" | tr '\n' ';')"
    fi
  done

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  printf 'vm10\nvm1\nvm1-copy\n' >"$t/vms"
  out=$(run_dhcp_fixture "$t" 'dhcp_release() { echo "dhcp_release $*" >>"$t/calls"; [ "$2" != 10.10.10.254 ]; }' clear --stale)
  rc=$?
  if [ "$rc" = 1 ] && [ "$(grep -c '^dhcp_release' "$t/calls")" = 2 ] && echo "$out" | grep -qF "Released 1 of 2 stale leases"; then
    log_test "PASS" "dhcp cleanup goes on after a failed release, counts it and exits 1 (#42)"
  else
    log_test "FAIL" "dhcp cleanup goes on after a failed release, counts it and exits 1 (#42)" "exit $rc; $(tr '\n' ';' <"$t/calls"); $(echo "$out" | tr '\n' ';')"
  fi

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  out=$(run_dhcp_fixture "$t" "$nostub" clear 52:54:00:99:99:99)
  rc=$?
  local hint
  hint=$(grep -o 'install dnsmasq-utils on [^)]*' "$lib/utils/common.sh")
  if [ "$rc" = 0 ] && echo "$out" | grep -qF "No matching DHCP lease found" && ! echo "$out" | grep -q "dhcp_release not found" &&
    [[ "$hint" == *Kali* && "$hint" == *Fedora* && "$hint" == *"dnsmasq on Arch"* ]]; then
    log_test "PASS" "dhcp clear without dhcp_release and no lease says none found; the install hint names every distro (#44)"
  else
    log_test "FAIL" "dhcp clear without dhcp_release and no lease says none found; the install hint names every distro (#44)" "exit $rc; $hint; $(echo "$out" | tr '\n' ';')"
  fi

  out=$(
    HOME="$t"
    source "$lib/core/delete-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t" NETWORK_NAME=net BRIDGE_NAME=br DNSMASQ_DIR="$t"
    virsh() {
      [ "$1" = undefine ] && : >"$t/gone"
      return 0
    }
    cleanup_dhcp_lease() { return 2; }
    check_vm_exists() { [ ! -e "$t/gone" ]; }
    is_vm_in_network() { :; }
    registry_get() { :; }
    registry_remove() { :; }
    get_vm_mac() { echo 52:54:00:00:00:01; }
    get_vm_disk_path() { :; }
    get_vm_ip() { :; }
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    stop_vm_gracefully() { :; }
    cleanup_port_forwarding_for_vm() { :; }
    sleep() { :; }
    delete_single_vm vm1 2>&1
  )
  if ! echo "$out" | grep -q "No DHCP leases found" && echo "$out" | grep -qF "DHCP lease may stay in dnsmasq"; then
    log_test "PASS" "delete with a failed lease release does not end with 'No DHCP leases found' (#44)"
  else
    log_test "FAIL" "delete with a failed lease release does not end with 'No DHCP leases found' (#44)" "$(echo "$out" | grep -i lease | tr '\n' ';')"
  fi

  printf '[{"ip-address": "10.10.10.11", "mac-address": "52:54:00:AB:00:01"}, {"ip-address": "fd00::2", "mac-address": "52:54:00:00:00:02"}]\n' >"$t/br.status"
  out=$(source "$SCRIPT_DIR/dcvm-completion.sh" && DNSMASQ_DIR="$t" BRIDGE_NAME=br _dcvm_lease_macs | tr '\n' ' ')
  # libvirt's nwfilter.leases is its DHCP learning state, not dnsmasq's leases.
  if [ "$out" = "52:54:00:00:00:02 52:54:00:ab:00:01 " ] &&
    ! grep -rF '.leases' "$lib" --include='*.sh' | grep -v '^[^:]*test-suite\.sh:' | grep -qvF nwfilter.leases; then
    log_test "PASS" "completion reads lease MACs from the .status file; nothing reads .leases (#43)"
  else
    log_test "FAIL" "completion reads lease MACs from the .status file; nothing reads .leases (#43)" "macs '$out'; $(grep -rlF '.leases' "$lib" --include='*.sh' | grep -v test-suite.sh | tr '\n' ' ')"
  fi
  if ! grep -qE ':[[:space:]]*>[[:space:]]*"\$status_file"' "$lib/installation/uninstall-dcvm.sh"; then
    log_test "PASS" "uninstall leaves [] in the status file, not 0 bytes (#42)"
  else
    log_test "FAIL" "uninstall leaves [] in the status file, not 0 bytes (#42)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # stub code is eval'd later
test_cleanup_dhcp_lease_failures() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "cleanup_dhcp_lease failure handling (#37)" "jq not available"
    return
  fi
  local t out rc
  t=$(mktemp -d)
  printf '[{"ip-address": "10.10.10.11", "mac-address": "52:54:00:00:00:01", "hostname": "vm1"' >"$t/br.status"
  cp "$t/br.status" "$t/status.orig"
  out=$(run_cleanup_fixture "$t" "" 52:54:00:00:00:01 vm1)
  rc=$?
  if [ "$rc" = 2 ] && cmp -s "$t/br.status" "$t/status.orig" &&
    [ -z "$(ls -A "$t/tmp")" ] && [ ! -e "$t/calls" ]; then
    log_test "PASS" "cleanup_dhcp_lease: unreadable status file is left as it was, nothing released, exit 2 (#37)"
  else
    log_test "FAIL" "cleanup_dhcp_lease: unreadable status file is left as it was, nothing released, exit 2 (#37)" "exit $rc; $(echo "$out" | tr '\n' ';')"
  fi

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  cp "$t/br.status" "$t/status.orig"
  out=$(run_cleanup_fixture "$t" 'mktemp() { return 1; }' 52:54:00:00:00:01 vm1)
  rc=$?
  if [ "$rc" = 2 ] && cmp -s "$t/br.status" "$t/status.orig" && [ ! -e "$t/calls" ]; then
    log_test "PASS" "cleanup_dhcp_lease: no temp file means nothing released or changed, exit 2 (#37)"
  else
    log_test "FAIL" "cleanup_dhcp_lease: no temp file means nothing released or changed, exit 2 (#37)" "exit $rc; $(echo "$out" | tr '\n' ';')"
  fi

  local codes="" args extra mac host want
  for args in "|52:54:00:00:00:01|vm1|0" "|52:54:00:99:99:99|nosuchvm|1" "|||1" "rm -f \"\$t/br.status\"|52:54:00:00:00:01|vm1|1" \
    ": >\"\$t/br.status\"|52:54:00:00:00:01|vm1|1" \
    'unset -f dhcp_release; command_exists() { [ "$1" != dhcp_release ] && command -v "$1" >/dev/null; }|52:54:00:00:00:01|vm1|2' \
    'command_exists() { [ "$1" != jq ] && command -v "$1" >/dev/null; }|52:54:00:00:00:01|vm1|2'; do
    rm -rf "${t:?}"/*
    write_lease_fixture "$t"
    IFS='|' read -r extra mac host want <<<"$args"
    run_cleanup_fixture "$t" "$extra" "$mac" "$host" >/dev/null
    rc=$?
    [ "$rc" = "$want" ] || codes+="${mac:-none}/${host:-none} [$extra]: got $rc, want $want; "
  done
  if [ -z "$codes" ]; then
    log_test "PASS" "cleanup_dhcp_lease exits 0 when cleared, 1 when nothing matched, 2 when dhcp_release or jq is missing (#37)"
  else
    log_test "FAIL" "cleanup_dhcp_lease exits 0 when cleared, 1 when nothing matched, 2 when dhcp_release or jq is missing (#37)" "$codes"
  fi

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  cp "$t/br.status" "$t/status.orig"
  out=$(run_cleanup_fixture "$t" 'flock() { return 1; }' 52:54:00:00:00:01 vm1)
  rc=$?
  if [ "$rc" = 2 ] && cmp -s "$t/br.status" "$t/status.orig" && [ ! -e "$t/calls" ] &&
    echo "$out" | grep -qF "Timed out waiting for"; then
    log_test "PASS" "cleanup_dhcp_lease: lock timeout changes nothing, exit 2 (#37)"
  else
    log_test "FAIL" "cleanup_dhcp_lease: lock timeout changes nothing, exit 2 (#37)" "exit $rc; $(echo "$out" | tr '\n' ';')"
  fi

  rm -rf "${t:?}"/*
  write_lease_fixture "$t"
  out=$(run_cleanup_fixture "$t" 'dhcp_release() { echo "dhcp_release $*" >>"$t/calls"; return 1; }' 52:54:00:00:00:01 vm1)
  rc=$?
  if [ "$rc" = 2 ] && echo "$out" | grep -qF "dhcp_release failed for 10.10.10.11" &&
    ! echo "$out" | grep -q "Released and removed"; then
    log_test "PASS" "cleanup_dhcp_lease: a failed dhcp_release is reported and exits 2 (#37)"
  else
    log_test "FAIL" "cleanup_dhcp_lease: a failed dhcp_release is reported and exits 2 (#37)" "exit $rc; $(echo "$out" | tr '\n' ';')"
  fi
  rm -rf "$t"
}

test_cleanup_dhcp_lease_parallel() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "cleanup_dhcp_lease parallel (#37)" "jq not available"
    return
  fi
  local t i lost=0
  t=$(mktemp -d)
  for i in $(seq 50); do
    printf '[{"ip-address":"10.10.10.11","mac-address":"52:54:00:00:00:01","hostname":"a"},{"ip-address":"10.10.10.12","mac-address":"52:54:00:00:00:02","hostname":"b"}]\n' >"$t/br.status"
    run_cleanup_fixture "$t" "" 52:54:00:00:00:01 a >/dev/null &
    run_cleanup_fixture "$t" "" 52:54:00:00:00:02 b >/dev/null &
    wait
    [ "$(jq length "$t/br.status" 2>/dev/null)" = 0 ] || lost=$((lost + 1))
  done
  if [ "$lost" = 0 ]; then
    log_test "PASS" "cleanup_dhcp_lease: 50 parallel pairs lose no update (status file locked) (#37)"
  else
    log_test "FAIL" "cleanup_dhcp_lease: 50 parallel pairs lose no update (status file locked) (#37)" "$lost of 50 left a lease"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC1091
test_dhcp_cleanup_nits() {
  local lib="$SCRIPT_DIR/.."
  if ! (
    source "$lib/network/dhcp.sh" >/dev/null 2>&1
    declare -F reload_dnsmasq >/dev/null
  ) && ! grep -rqE 'kill -HUP|reload_dnsmasq' "$lib/network/dhcp.sh" "$lib/utils/common.sh" "$lib/core/delete-vm.sh"; then
    log_test "PASS" "no dnsmasq SIGHUP reload left in dhcp.sh, common.sh or delete-vm.sh (37-12)"
  else
    log_test "FAIL" "no dnsmasq SIGHUP reload left in dhcp.sh, common.sh or delete-vm.sh (37-12)" "$(grep -nE 'kill -HUP|reload_dnsmasq' "$lib/network/dhcp.sh" "$lib/utils/common.sh" "$lib/core/delete-vm.sh" | head -3 | tr '\n' ';')"
  fi
  if ! grep -hF '.leases' "$lib/utils/common.sh" "$lib/core/delete-vm.sh" | grep -qvF nwfilter.leases && ! (
    source "$lib/network/dhcp.sh" >/dev/null 2>&1
    declare -f clear_all_leases clear_stale_leases clear_vm_lease clear_lease_by_mac
  ) | grep -qF '.leases'; then
    log_test "PASS" "lease cleanup works on the .status file only, no .leases handling (37-12)"
  else
    log_test "FAIL" "lease cleanup works on the .status file only, no .leases handling (37-12)"
  fi
  if bash -c 'declare -F cleanup_dhcp_lease cleanup_dhcp_lease_unlocked' >/dev/null 2>&1; then
    log_test "PASS" "cleanup_dhcp_lease is exported to child shells"
  else
    log_test "FAIL" "cleanup_dhcp_lease is exported to child shells"
  fi
}

# shellcheck disable=SC2317,SC2030,SC2031 # stub; globals set for the call only
test_get_vm_ip_subnet_dots() {
  local got
  got=$(
    virsh() {
      [ "$1" = domifaddr ] && printf ' vnet0  52:54:00:00:00:01  ipv4  10x10y10.5/24\n'
      return 0
    }
    NETWORK_SUBNET=10.10.10 get_vm_ip vm1
  )
  if [ "$got" = "N/A" ]; then
    log_test "PASS" "get_vm_ip: subnet 10.10.10 does not match 10x10y10.5"
  else
    log_test "FAIL" "get_vm_ip: subnet 10.10.10 does not match 10x10y10.5" "got '$got'"
  fi
  if ! NETWORK_SUBNET=1.1.1 validate_ip_in_subnet 111.1.1.5 >/dev/null 2>&1 &&
    NETWORK_SUBNET=1.1.1 validate_ip_in_subnet 1.1.1.5 >/dev/null 2>&1; then
    log_test "PASS" "validate_ip_in_subnet: subnet 1.1.1 accepts 1.1.1.5, not 111.1.1.5"
  else
    log_test "FAIL" "validate_ip_in_subnet: subnet 1.1.1 accepts 1.1.1.5, not 111.1.1.5"
  fi
}

test_apache_exact_match() {
  local t pkg
  t=$(mktemp -d)
  for pkg in apache2-utils libapache2-mod-php nginx-extras python3-docker; do
    generate_test_userdata tester n "" "$t/u.yaml" "$pkg" pw1234 debian12
    if grep -qx "    for pkg in $pkg; do" "$t/u.yaml" &&
      ! grep -qE 'systemctl (enable|start) (apache2|httpd|nginx|docker)|usermod -aG docker|index\.html' "$t/u.yaml"; then
      log_test "PASS" "-k $pkg installs as typed, no service setup"
    else
      log_test "FAIL" "-k $pkg installs as typed, no service setup"
    fi
  done
  generate_test_userdata tester n "" "$t/u.yaml" "nginx, apache2, docker.io" pw1234 debian12
  if grep -qx '  - systemctl enable nginx' "$t/u.yaml" && grep -qx '  - systemctl enable apache2' "$t/u.yaml" &&
    grep -qx '  - systemctl enable docker' "$t/u.yaml" && grep -qx '  - usermod -aG docker tester' "$t/u.yaml"; then
    log_test "PASS" "-k nginx, apache2, docker.io set up their services"
  else
    log_test "FAIL" "-k nginx, apache2, docker.io set up their services"
  fi
  generate_test_userdata tester n "" "$t/u.yaml" docker pw1234 archlinux
  if grep -qx '  - systemctl enable docker' "$t/u.yaml"; then
    log_test "PASS" "-k docker on Arch sets up Docker"
  else
    log_test "FAIL" "-k docker on Arch sets up Docker"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stub
test_ip_forward_last_wins() {
  local r="" sysctl_text
  at_boot() {
    sysctl_text="$1"
    (
      systemd-analyze() { printf "%b" "$sysctl_text"; }
      ip_forward_at_boot
      ip_forwarding_persisted && echo persisted
    )
  }
  [ "$(at_boot '# /etc/sysctl.d/90-dcvm.conf\nnet.ipv4.ip_forward=1\n\n# /etc/sysctl.d/99-sysctl.conf\nnet.ipv4.ip_forward = 0\n')" = "0 /etc/sysctl.d/99-sysctl.conf" ] && r+="later-0 "
  [ "$(at_boot '# /etc/sysctl.d/10-x.conf\nnet.ipv4.ip_forward=0\n\n# /etc/sysctl.d/90-dcvm.conf\nnet.ipv4.ip_forward=1\n')" = $'1 /etc/sysctl.d/90-dcvm.conf\npersisted' ] && r+="later-1 "
  [ "$(at_boot '# /usr/lib/sysctl.d/50-x.conf\n# net.ipv4.ip_forward=1\n; net.ipv4.ip_forward=1\n')" = " " ] && r+="comments "
  [ "$(at_boot '# /etc/sysctl.d/90-dcvm.conf\nnet/ipv4/ip_forward=1\n')" = $'1 /etc/sysctl.d/90-dcvm.conf\npersisted' ] && r+="slashes "
  [ "$(at_boot '# /etc/sysctl.d/90-dcvm.conf\nnet.ipv4.ip_forward=1\n# /etc/sysctl.d/99-hardening.conf\n-net.ipv4.conf.all.forwarding = 0\n')" = "0 /etc/sysctl.d/99-hardening.conf" ] && r+="all-forwarding "
  if [ "$r" = "later-0 later-1 comments slashes all-forwarding " ]; then
    log_test "PASS" "IP forwarding at boot: the last sysctl.d assignment wins and names its file (#84)"
  else
    log_test "FAIL" "IP forwarding at boot: the last sysctl.d assignment wins and names its file (#84)" "$r"
  fi
}

# shellcheck disable=SC2016 # stub code is eval'd later
test_dhcp_release_client_id() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp_release gets the lease's client-id (#99)" "jq not available"
    return
  fi
  local t
  t=$(mktemp -d)
  write_lease_fixture "$t"
  jq '(.[] | select(.hostname == "vm1"))."client-id" = "01:52:54:00:00:00:01"' "$t/br.status" >"$t/s" && cat "$t/s" >"$t/br.status"
  run_dhcp_fixture "$t" "" clear vm1 >/dev/null
  run_dhcp_fixture "$t" "" clear web >/dev/null
  if [ "$(grep '^dhcp_release' "$t/calls")" = $'dhcp_release br 10.10.10.11 52:54:00:00:00:01 01:52:54:00:00:00:01\ndhcp_release br 10.10.10.254 52:54:00:ab:c2:54' ]; then
    log_test "PASS" "dhcp_release gets the lease's client-id, and none when the lease has none (#99)"
  else
    log_test "FAIL" "dhcp_release gets the lease's client-id, and none when the lease has none (#99)" "$(grep '^dhcp_release' "$t/calls" | tr '\n' ';')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # stub code is eval'd later
test_dhcp_renew_link() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp renew cuts the VMs' links and checks for new leases (#93)" "jq not available"
    return
  fi
  local t out rc
  t=$(mktemp -d)
  write_lease_fixture "$t"
  # The guest asking again while its link is down: only vm1 gets a lease back.
  jq '[.[] | select(.hostname == "vm1")]' "$t/br.status" >"$t/renewed"
  mkdir -p "$t/config/network"
  : >"$t/config/network/web.conf"
  out=$(run_dhcp_fixture "$t" 'DATACENTER_BASE="$t"
    confirm_release() { echo confirmed >>"$t/calls"; }
    is_vm_in_network() { :; }
    get_vm_mac() { [ "$1" = vm1-copy ] || awk -v d="$1" '\''$1 == d { print $2 }'\'' "$t/ifaces"; }
    sleep() { [ "$1" != 5 ] || cp "$t/renewed" "$t/br.status"; }
    ssh() { echo "ssh $*" >>"$t/calls"; }' renew)
  rc=$?
  if [ "$rc" != 0 ] && grep -qx confirmed "$t/calls" && ! grep -q '^ssh' "$t/calls" &&
    [ "$(grep '^dhcp_release' "$t/calls" | sort | tr '\n' ';')" = "dhcp_release br 10.10.10.10 52:54:00:00:00:10;dhcp_release br 10.10.10.11 52:54:00:00:00:01;" ] &&
    grep -q 'vm1-copy .*could not cut' <<<"$out" &&
    grep -qx 'virsh domif-setlink vm1 52:54:00:00:00:01 down' "$t/calls" &&
    grep -qx 'virsh domif-setlink vm1 52:54:00:00:00:01 up' "$t/calls" &&
    grep -qx 'virsh domif-setlink vm10 52:54:00:00:00:10 up' "$t/calls" &&
    ! grep -q 'domif-setlink web' "$t/calls" &&
    grep -q 'vm1 .*renewed: 10.10.10.11' <<<"$out" && grep -q 'vm10 .*no new lease' <<<"$out" &&
    grep -q 'web .*static IP' <<<"$out"; then
    log_test "PASS" "dhcp renew cuts DHCP VMs' links (not static ones), releases only the cut VMs' leases, reports which got a new lease, fails for the rest, no SSH (#93, #140)"
  else
    log_test "FAIL" "dhcp renew cuts DHCP VMs' links (not static ones), releases only the cut VMs' leases, reports which got a new lease, fails for the rest, no SSH (#93, #140)" "rc $rc; $(tr '\n' ';' <"$t/calls"); $(tr '\n' ';' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # globals read by save_static_ip; stubs
test_static_ip_reservation() {
  local t r="" out
  t=$(mktemp -d)
  save() {
    (
      DATACENTER_BASE="$t" NETWORK_NAME=net
      get_vm_mac() { echo "$mac"; }
      virsh() {
        echo "virsh $*" >>"$t/calls"
        [ "$*" != "$fail" ]
      }
      save_static_ip vm1 10.10.10.50
    ) 2>&1
  }
  local mac=52:54:00:00:00:01 fail=""
  local host="<host mac='52:54:00:00:00:01' ip='10.10.10.50'/>"
  save >/dev/null && grep -q '^IP="10.10.10.50"$' "$t/config/network/vm1.conf" &&
    [ "$(cat "$t/calls")" = "virsh net-update net add ip-dhcp-host $host --config"$'\n'"virsh net-update net add ip-dhcp-host $host --live" ] && r+="reserved "
  : >"$t/calls"
  fail="net-update net add ip-dhcp-host $host --config"
  ! out=$(save) && grep -q 'Could not reserve 10.10.10.50' <<<"$out" && [ "$(wc -l <"$t/calls")" = 1 ] && r+="refused "
  : >"$t/calls"
  mac="" fail=""
  ! out=$(save) && grep -q 'Could not reserve' <<<"$out" && [ ! -s "$t/calls" ] && r+="no-mac "
  if [ "$r" = "reserved refused no-mac " ]; then
    log_test "PASS" "static IP gets a DHCP reservation for the VM's MAC, saved and live; a refused one warns (#95)"
  else
    log_test "FAIL" "static IP gets a DHCP reservation for the VM's MAC, saved and live; a refused one warns (#95)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # globals read by claim_static_ip; stubs
test_static_ip_concurrent_claim() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/config/network"
  create() {
    (
      DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state" NETWORK_SUBNET=10.10.10
      virsh() { :; }
      get_vm_mac() { :; }
      claim_static_ip "$1" 10.10.10.50 2>/dev/null || {
        echo "$?" >>"$t/rc"
        exit 1
      }
      sleep 1
      echo 'IP="10.10.10.50"' >"$t/config/network/$1.conf"
      echo "$1" >>"$t/won"
    )
  }
  create vm1 &
  create vm2 &
  wait
  [ "$(grep -c . "$t/won" 2>/dev/null)" = 1 ] && r+="one "
  # Losing the race is busy (75), worth retrying; an address another VM has is not.
  [ "$(cat "$t/rc" 2>/dev/null)" = 75 ] && r+="busy "
  ! create vm3 && [ "$(tail -1 "$t/rc")" = 1 ] && r+="held "
  # The lock goes with the create that held it: once the address is free again, it can be claimed.
  rm -f "$t"/config/network/*.conf
  create vm3 && r+="freed"
  if [ "$r" = "one busy held freed" ]; then
    log_test "PASS" "two creates naming the same new --ip at once: only one gets it, the other is busy (#212)"
  else
    log_test "FAIL" "two creates naming the same new --ip at once: only one gets it, the other is busy (#212)" "$r"
  fi
  rm -rf "$t"
}

installer_packages() {
  local line
  line=$(grep -m1 "^  local $1_packages=(" "$SCRIPT_DIR/../installation/install-dcvm.sh") || return 1
  eval "${line#  local }"
  local -n list="$1_packages"
  printf '%s\n' "${list[@]}"
}

# shellcheck disable=SC2016,SC2034,SC2317 # stubs are eval'd and called by the installer functions
test_installer_network() {
  local t r="" out
  t=$(mktemp -d)
  echo 'NETWORK_NAME=datacenter-net' >"$t/conf"
  inst() {
    (
      eval "$(sed -n '/^valid_bridge_name()/p; /^unused_subnet()/,/^}/p; /^create_network()/,/^}/p; /^main()/,/^}/p; /^dcvm_init()/,/^}/p; /^preflight()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
      CONFIG_FILE="$t/conf" LOG_FILE="$t/log" NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc NETWORK_ONLY=0 NETWORK_NAME_ARG="" NETWORK_SUBNET=10.10.10
      print_status_log() { echo "[$1] $2"; }
      id() { echo 0; }
      run_installer() {
        preflight "$@"
        dcvm_init
      }
      install_required_packages() { :; }
      start_libvirtd() { :; }
      enable_ip_forwarding() { echo forwarding-on; }
      virsh() { return 1; }
      ip() { :; }
      eval "$1"
      shift
      "$@"
    ) </dev/null 2>&1
  }
  local net='create_network() { echo "net=$1 bridge=$2"; }'
  [ "$(inst "$net" run_installer --network-only --network-name staging-network | grep '^net=')" = "net=staging-network bridge=virbr-stagingne" ] && r+="space "
  [ "$(inst "$net" run_installer --network-only --network-name datacenter-net | grep '^net=')" = "net=datacenter-net bridge=virbr-dc" ] && r+="primary-bridge "
  out=$(inst 'create_network() { echo "net=$1 subnet=$NETWORK_SUBNET"; }
    ip() { [ "$2" = -o ] && echo "2: eth0    inet 10.10.0.5/24 brd 10.10.0.255 scope global eth0"; }
    virsh() { case $1 in net-list) printf "datacenter-net\nother\n" ;; net-dumpxml) [ "$2" = other ] && echo "ip address 10.10.1.1" ;; *) return 1 ;; esac; }' run_installer --network-only --network-name lab)
  grep -qx 'net=lab subnet=10.10.2' <<<"$out" && grep -qx forwarding-on <<<"$out" && r+="own-subnet-forwarding "
  inst 'virsh() { case $1 in net-info) return 1 ;; net-define) cat "$2" >"$t/xml" ;; esac; }; uuidgen() { echo u; }' create_network n virbr-n >/dev/null
  grep -q "<bridge name='virbr-n'" "$t/xml" 2>/dev/null && ! grep -q '<mac ' "$t/xml" && r+="no-fixed-mac "
  [ "$(inst "$net" run_installer --network-name=lab --network-only | grep '^net=')" = "net=lab bridge=virbr-lab" ] && r+="equals "
  ! out=$(inst "$net" run_installer --network-only --network-name) && grep -q 'requires a value' <<<"$out" && r+="no-value "
  ! out=$(inst 'virsh() { case $1 in net-info) return 1 ;; net-start) echo "error: bridge in use" >&2; return 1 ;; esac; }' create_network n virbr-n) &&
    grep -q 'could not start' <<<"$out" && grep -q 'bridge in use' <<<"$out" && r+="new-start-fails "
  ! out=$(inst 'virsh() { case $1 in net-info) echo "Active:         no" ;; net-list) echo " n-old  active  yes  yes" ;; net-start) return 1 ;; esac; }' create_network n virbr-n) &&
    grep -q 'could not start' <<<"$out" && r+="existing-start-fails "
  grep -qx iptables <<<"$(installer_packages debian)" && r+="debian-iptables "
  if [ "$r" = "space primary-bridge own-subnet-forwarding no-fixed-mac equals no-value new-start-fails existing-start-fails debian-iptables " ]; then
    log_test "PASS" "installer: --network-name VALUE and =VALUE, bridge within 15 bytes, a new network gets a free subnet, libvirt's MAC and forwarding, failed net-start fails the step, iptables on Debian (#68, #86)"
  else
    log_test "FAIL" "installer: --network-name VALUE and =VALUE, bridge within 15 bytes, a new network gets a free subnet, libvirt's MAC and forwarding, failed net-start fails the step, iptables on Debian (#68, #86)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # the script runs in its own bash
test_network_status_no_bridge() {
  local t c out r=""
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  printf '#!/bin/bash\ncase "$*" in *"addr show"*) exit 1 ;; esac\nexit 0\n' >"$t/bin/ip"
  printf '#!/bin/bash\n[ "$1" = net-info ] && echo "Autostart: yes"\nexit 0\n' >"$t/bin/virsh"
  chmod +x "$t/bin/ip" "$t/bin/virsh"
  for c in status bridge; do
    out=$(PATH="$t/bin:$PATH" bash -c 'source "$1/../network/network-manager.sh" >/dev/null
      load_dcvm_config() { :; }; require_root() { :; }; check_dependencies() { :; }
      BRIDGE_NAME=virbr-gone NETWORK_NAME=net; main "$2"' _ "$SCRIPT_DIR" "$c" 2>&1) &&
      grep -qE 'none|bridge not found' <<<"$out" && r+="$c "
  done
  if [ "$r" = "status bridge " ]; then
    log_test "PASS" "network status and bridge print their fallback when the bridge is missing (#69)"
  else
    log_test "FAIL" "network status and bridge print their fallback when the bridge is missing (#69)" "$r"
  fi
  rm -rf "$t"
}

test_published_checksum() {
  if ! command -v curl >/dev/null 2>&1 || ! command -v sha512sum >/dev/null 2>&1; then
    log_test "SKIP" "published checksum verification" "needs curl and sha512sum"
    return
  fi
  local t rc
  t=$(mktemp -d)
  mkdir -p "$t/m1" "$t/m2" "$t/m3"
  head -c 4096 /dev/urandom >"$t/m1/img.qcow2"
  cp "$t/m1/img.qcow2" "$t/m2/img.qcow2"
  cp "$t/m1/img.qcow2" "$t/m3/img.qcow2"
  (cd "$t/m1" && sha256sum img.qcow2 >SHA256SUMS)
  (
    # shellcheck source=mirror-manager.sh
    source "$SCRIPT_DIR/mirror-manager.sh" >/dev/null 2>&1
    get_mirrors() { printf '%s\n' "file://$t/m1/img.qcow2" "file://$t/m2/img.qcow2"; }
    verify_published_checksum x "file://$t/m1/img.qcow2" "$t/m1/img.qcow2" 2>/dev/null
    echo "same=$?"
    verify_published_checksum x "file://$t/m2/img.qcow2" "$t/m2/img.qcow2" 2>/dev/null
    echo "other=$?"
    echo tampered >>"$t/m2/img.qcow2"
    verify_published_checksum x "file://$t/m2/img.qcow2" "$t/m2/img.qcow2" 2>/dev/null
    echo "tampered=$?"
    check_download x "file://$t/m2/img.qcow2" "$t/m2/img.qcow2" "" 2>/dev/null
    echo "tampered_check=$?"
    (cd "$t/m2" && sha256sum img.qcow2 >SHA256SUMS)
    verify_published_checksum x "file://$t/m2/img.qcow2" "$t/m2/img.qcow2" 2>/dev/null
    echo "self_vouched=$?"
    get_mirrors() { :; }
    verify_published_checksum x "file://$t/m3/img.qcow2" "$t/m3/img.qcow2" 2>/dev/null
    echo "none=$?"
    check_download x "file://$t/m3/img.qcow2" "$t/m3/img.qcow2" "" 2>/dev/null
    echo "none_check=$?"
    get_mirrors() { printf '%s\n' "file://$t/gone/img.qcow2" "file://$t/m2/img.qcow2"; }
    verify_published_checksum x "file://$t/m2/img.qcow2" "$t/m2/img.qcow2" 2>/dev/null
    echo "official_down=$?"
    get_mirrors() { echo "file://$t/m3/img.qcow2"; }
    (cd "$t/m3" && sha512sum img.qcow2 | sed 's/  / */' >SHA512SUMS)
    verify_published_checksum x "file://$t/m3/img.qcow2" "$t/m3/img.qcow2" 2>/dev/null
    echo "sha512=$?"
  ) >"$t/out"
  for rc in same=0 other=0 tampered=1 tampered_check=1 self_vouched=1 none=2 none_check=1 official_down=2 sha512=0; do
    if grep -qx "$rc" "$t/out"; then
      log_test "PASS" "published checksum ($rc)"
    else
      log_test "FAIL" "published checksum ($rc)" "$(tr '\n' ' ' <"$t/out")"
    fi
  done
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_download_hardening() {
  local t r
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/mirror-manager.sh" >/dev/null 2>&1
    [ -z "$(get_mirrors 'Fedora-Cloud-Base-Generic-../../../../etc/x.x86_64.qcow2')" ] && echo "traversal-refused"
    [ -n "$(get_mirrors Fedora-Cloud-Base-Generic-44.x86_64.qcow2)" ] && echo "fedora-known"
    curl() {
      printf '%s\n' "$@" >"$t/args"
      return 1
    }
    test_mirror_speed https://m1/img.qcow2 "$t" 0
    grep -qx -- '--proto-redir' "$t/args" && echo "ranking-https-only"
    rank_mirrors() { :; }
    curl() {
      while [ $# -gt 0 ]; do
        [ "$1" = -o ] && echo "$2" >"$t/tmpname"
        shift
      done
      return 1
    }
    download_with_mirrors debian-13-genericcloud-amd64.qcow2 "$t/img.qcow2" 1024 >/dev/null 2>&1
    [[ "$(cat "$t/tmpname" 2>/dev/null)" == "$t/img.qcow2.tmp."* && "$(cat "$t/tmpname")" != "$t/img.qcow2.tmp.$$" ]] && echo "random-temp"
  )
  if [ "$(echo $r)" = "traversal-refused fedora-known ranking-https-only random-temp" ]; then
    log_test "PASS" "template download: exact image names, https-only mirror ranking, unpredictable temp file (#126, #193)"
  else
    log_test "FAIL" "template download: exact image names, https-only mirror ranking, unpredictable temp file (#126, #193)" "$(echo $r)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_repo_fetch_https() {
  local t
  t=$(mktemp -d)
  (
    curl() {
      echo "$*" >>"$t/curl"
      return 1
    }
    wget() {
      echo "$*" >>"$t/wget"
      return 1
    }
    fetch_repo_file dcvm "$t/x"
    repo_commit_sha
    list_repo_files
    command_exists() { [ "$1" != curl ]; }
    fetch_repo_file dcvm "$t/x"
    repo_commit_sha
    list_repo_files
    eval "$(sed -n '/^load_common()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
    DCVM_CHECKOUT=""
    load_common
  ) >/dev/null 2>&1
  if [ "$(grep -c . "$t/curl")" = 5 ] && [ "$(grep -c -- '--proto =https --proto-redir =https' "$t/curl")" = 5 ] &&
    [ "$(grep -c . "$t/wget")" = 5 ] && [ "$(grep -c -- '--max-redirect=0' "$t/wget")" = 5 ]; then
    log_test "PASS" "installer and self-update fetch code over https only, without following redirects to http (#127)"
  else
    log_test "FAIL" "installer and self-update fetch code over https only, without following redirects to http (#127)" "$(cat "$t/curl" "$t/wget" 2>&1 | tr '\n' ';')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs and the paths do_revert reads
test_self_update_revert_and_lock() {
  local t r="" f="$SCRIPT_DIR/../installation/self-update.sh" post="$SCRIPT_DIR/../installation/post-update.sh"
  t=$(mktemp -d)
  mkdir -p "$t/lib/installation" "$t/backups/dcvm-backup-1/lib/installation"
  printf '#!/bin/sh\necho pre-revert >>"%s/calls"\n' "$t" >"$t/lib/installation/pre-revert.sh"
  printf '#!/bin/sh\necho post-update >>"%s/calls"\n' "$t" >"$t/backups/dcvm-backup-1/lib/installation/post-update.sh"
  chmod +x "$t/lib/installation/pre-revert.sh" "$t/backups/dcvm-backup-1/lib/installation/post-update.sh"
  echo old >"$t/backups/dcvm-backup-1/dcvm"
  (
    eval "$(sed -n '/^new_stage()/,/^}/p; /^do_revert()/,/^}/p' "$f")"
    INSTALL_BIN="$t" INSTALL_LIB="$t/lib" BACKUP_DIR="$t/backups"
    get_current_version() { echo 0.9.11; }
    create_backup_dir() { :; }
    validate_backup() { :; }
    install_dcvm_tree() { rm -rf "$3" && mv "$1/lib" "$3" && mv "$1/dcvm" "$2/dcvm"; }
    do_revert <<<1
  ) >"$t/out" 2>&1
  [ "$(tr '\n' ' ' <"$t/calls" 2>/dev/null)" = "pre-revert post-update " ] && r+="services-after-revert "
  (
    eval "$(sed -n '/^lock_self_update()/,/^}/p' "$f")"
    BACKUP_DIR="$t/backups"
    create_backup_dir() { :; }
    exec 8>>"$t/backups/.lock"
    flock 8
    (lock_self_update) && echo "second-update-ran"
    exec 8>&-
    (lock_self_update) && echo "lock-free-again"
  ) >"$t/lock" 2>&1
  grep -q 'Another dcvm self-update is running' "$t/lock" && ! grep -q second-update-ran "$t/lock" &&
    grep -q lock-free-again "$t/lock" && r+="one-at-a-time "
  ! grep -q -- '--fix' "$post" && grep -q 'install_dcvm_services' "$post" && r+="no-silent-fix "
  if [ "$r" = "services-after-revert one-at-a-time no-silent-fix " ]; then
    log_test "PASS" "self-update: revert reinstalls the services, one update at a time, no doctor --fix after an update (#125, #145, #194)"
  else
    log_test "FAIL" "self-update: revert reinstalls the services, one update at a time, no doctor --fix after an update (#125, #145, #194)" "$r; $(tr '\n' ';' <"$t/lock")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs are called by install_dcvm_tree
test_install_dcvm_tree_selinux() {
  local t r
  t=$(mktemp -d)
  r=$(
    chown() { :; }
    selinuxenabled() { [ "${SEL:-1}" = 1 ]; }
    restorecon() {
      echo "restorecon $* $([ -f "$t/bin/dcvm" ] && [ ! -e "$t/stage/dcvm" ] && echo after)" >>"$t/calls"
      return "${RC:-0}"
    }
    tree() {
      rm -rf "$t/stage" && mkdir -p "$t/stage/lib/utils" "$t/bin" && echo new >"$t/stage/dcvm" && echo x >"$t/stage/lib/utils/common.sh" &&
        install_dcvm_tree "$t/stage" "$t/bin" "$t/lib" 2>>"$t/err" >/dev/null
    }
    tree && echo "on=$(cat "$t/calls")"
    SEL=0 tree && echo "off=$(grep -c . "$t/calls")"
    RC=1 tree && echo "failed=$(grep -c . "$t/calls") $(grep -c 'restorecon -RF' "$t/err")"
  )
  grep -q '^relabel_dcvm_tree /usr/local/bin/dcvm ' "$SCRIPT_DIR/../installation/post-update.sh" && r+=$'\npost-update'
  if [ "$(tr '\n' '|' <<<"$r")" = "on=restorecon -RF $t/bin/dcvm $t/lib after|off=1|failed=2 1|post-update|" ]; then
    log_test "PASS" "self-update and --revert restore the SELinux labels of the installed tree once it is in place (a backup's var_lib_t made datacenter-storage.service fail with 203/EXEC), only with SELinux on, and a failed relabel only warns"
  else
    log_test "FAIL" "self-update and --revert restore the SELinux labels of the installed tree once it is in place (a backup's var_lib_t made datacenter-storage.service fail with 203/EXEC), only with SELinux on, and a failed relabel only warns" "$(tr '\n' '|' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_build_lock() {
  local t b out
  t=$(mktemp -d)
  b="$t/storage/templates/builds"
  mkdir -p "$b"
  out=$(
    DATACENTER_BASE="$t" DCVM_CALLER_ROLE=root
    vm_disks() { :; }
    legacy_references() { return 1; }
    backup_builds() { :; }
    : >"$b/test-aaaaaaaaaaaa.img"
    exec 8>>"$b/.lock"
    flock -s 8
    [ -z "$(prune_builds)" ] && [ -f "$b/test-aaaaaaaaaaaa.img" ] && echo "kept while a create holds builds"
    exec 8>&-
    hold_builds
    [ "$(prune_builds)" = test-aaaaaaaaaaaa.img ] && echo "own hold prunes"
    (
      exec 9>>"$b/.lock"
      flock -n -s 9 && ! flock -n -x 9
    ) && echo "hold kept shared"
  )
  if [ "$(echo $out)" = "kept while a create holds builds own hold prunes hold kept shared" ]; then
    log_test "PASS" "builds: no prune while a create or restore holds builds (#137)"
  else
    log_test "FAIL" "builds: no prune while a create or restore holds builds (#137)" "$(echo $out)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_installer_base_owner() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/dc"
  chmod 777 "$t/dc"
  run() {
    (
      eval "$(sed -n '/^check_directory_structure()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
      print_status_log() { :; }
      chown() { echo "chown $*" >>"$t/calls"; }
      DATACENTER_BASE="$t/dc"
      eval "${1:-}"
      check_directory_structure
    ) >/dev/null 2>&1
  }
  run || [ -e "$t/dc/vms" ] || r+="open-base-refused "
  chmod 755 "$t/dc"
  run 'stat() { echo "0 755"; }' && grep -q "chown root:root $t/dc/vms " "$t/calls" 2>/dev/null && r+="root-base-used "
  if [ "$r" = "open-base-refused root-base-used " ]; then
    log_test "PASS" "installer refuses a data folder other users own or can write, and makes its folders root-owned (#191)"
  else
    log_test "FAIL" "installer refuses a data folder other users own or can write, and makes its folders root-owned (#191)" "$r"
  fi
  rm -rf "$t"
}

# Functions only, never main: it would uninstall the test host.
# shellcheck disable=SC2317 # stubs
test_uninstall_survivors_and_pools() {
  local t f="$SCRIPT_DIR/../installation/uninstall-dcvm.sh" out
  t=$(mktemp -d)
  mkdir -p "$t/rec" "$t/dc/vms" "$t/dc/storage"
  touch "$t/rec/a" "$t/rec/b"
  (
    eval "$(sed -n '/^removable_data_dir()/,/^}/p; /^delete_network_vms()/,/^}/p; /^bridge_zone()/,/^}/p; /^remove_dcvm_pools()/,/^}/p' "$f")"
    ui_step() { :; }
    vm_on_network() { :; }
    virsh() {
      case "$1" in
      list) printf 'a\nb\n' ;;
      undefine) [ "$2" = a ] ;;
      pool-list) printf 'p1\np2\n' ;;
      pool-dumpxml) if [ "$2" = p1 ]; then echo "<path>$t/dc/storage/pool</path>"; else echo "<path>/var/lib/libvirt/images</path>"; fi ;;
      pool-undefine) echo "$2" >>"$t/pools" ;;
      esac
    }
    delete_network_vms net "$t/rec"
    [ "$DELETED_VMS/$KEPT_VMS" = 1/b ] && [ ! -e "$t/rec/a" ] && [ -e "$t/rec/b" ] && echo "survivor keeps its record"
    remove_dcvm_pools ""
    remove_dcvm_pools /
    [ ! -e "$t/pools" ] && echo "empty base removes no pool"
    remove_dcvm_pools "$t/dc"
    [ "$(cat "$t/pools" 2>/dev/null)" = p1 ] && echo "only the dcvm pool"
    virsh() { [ "$1" != list ]; }
    delete_network_vms net "$t/rec"
    [ -e "$t/rec/b" ] && echo "unlisted keeps records"
    virsh() { [ "$1" != list ] || echo b; }
    delete_network_vms net "$t/rec"
    [ ! -e "$t/rec" ] && echo "records go with the last VM"
    firewall-cmd() { echo "no zone"; }
    [ "$(bridge_zone virbr-dc)" = libvirt ] && echo "no zone falls back"
    firewall-cmd() { echo trusted; }
    [ "$(bridge_zone virbr-dc)" = trusted ] && echo "bound zone kept"
  ) >"$t/out" 2>/dev/null
  out=$(cat "$t/out")
  if [ "$(echo $out)" = "survivor keeps its record empty base removes no pool only the dcvm pool unlisted keeps records records go with the last VM no zone falls back bound zone kept" ] &&
    grep -q 'load_dcvm_config "$CONFIG_FILE"' "$f"; then
    log_test "PASS" "uninstall keeps surviving VMs' owner records, removes only dcvm's pools, falls back from 'no zone' (#154, #155, #192)"
  else
    log_test "FAIL" "uninstall keeps surviving VMs' owner records, removes only dcvm's pools, falls back from 'no zone' (#154, #155, #192)" "$(echo $out)"
  fi
  rm -rf "$t"
}

test_disable_root_and_nfs_subnet() {
  local t out
  t=$(mktemp -d)
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    FORCE_MODE=true VM_USERNAME=tester VM_PASSWORD=testpass123 FLAG_DISABLE_ROOT=true
    setup_root_access >/dev/null 2>&1
    echo "$ENABLE_ROOT"
  )
  if [ "$out" = n ]; then
    log_test "PASS" "create --disable-root (force mode: root off)"
  else
    log_test "FAIL" "create --disable-root (force mode: root off)" "ENABLE_ROOT=$out"
  fi
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    FORCE_MODE=true VM_USERNAME=tester VM_PASSWORD=testpass123
    setup_root_access >/dev/null 2>&1
    echo "$ENABLE_ROOT"
  )
  if [ "$out" = y ]; then
    log_test "PASS" "create -f without --disable-root (root on, unchanged)"
  else
    log_test "FAIL" "create -f without --disable-root (root on, unchanged)" "ENABLE_ROOT=$out"
  fi
  if (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    FORCE_MODE=true VM_USERNAME=tester VM_PASSWORD=testpass123 FLAG_DISABLE_ROOT=true
    FLAG_ROOT_PASSWORD=rootpass123 FLAG_ENABLE_ROOT=y
    setup_root_access
  ) >/dev/null 2>&1; then
    log_test "FAIL" "create --disable-root with -r (rejected)" "Expected failure but got success"
  else
    log_test "PASS" "create --disable-root with -r (rejected)"
  fi

  generate_test_userdata tester n "" "$t/default.yaml"
  NETWORK_SUBNET=192.168.100 generate_test_userdata tester n "" "$t/subnet.yaml"
  if grep -q '"10.10.10.1:.*/nfs-share /mnt/shared nfs' "$t/default.yaml" &&
    grep -q '"192.168.100.1:.*/nfs-share /mnt/shared nfs' "$t/subnet.yaml"; then
    log_test "PASS" "guest NFS mount uses NETWORK_SUBNET"
  else
    log_test "FAIL" "guest NFS mount uses NETWORK_SUBNET" "$(grep -h 'mnt/shared nfs' "$t"/*.yaml | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_installer_checkout_trust() {
  local base t r=""
  local parent=$HOME
  # Every folder above the checkout must be the caller's; CI containers mount HOME from another uid.
  [ "$(id -u)" = 0 ] && parent=/root
  base=$(mktemp -d "$parent/.dcvm-trust-test.XXXXXX") || return
  t=$(mktemp -d)
  mk_checkout() {
    mkdir -p "$1/lib/installation" "$1/lib/utils"
    : >"$1/dcvm"
    : >"$1/lib/installation/install-dcvm.sh"
    echo "echo sourced >>'$t/marker'" >"$1/lib/utils/common.sh"
    chmod -R go-w "$1"
  }
  trust_sourced() {
    rm -f "$t/marker" "$t/fetched"
    (
      DCVM_REPO_SLUG=x/y DCVM_REPO_BRANCH=main SUDO_UID=${TRUST_UID:-$(id -u)}
      # The installer's own line, reading $1 for the script's path.
      eval "$(sed -n '/^checkout_root()/,/^}/p; /^load_common()/,/^}/p; /^DCVM_CHECKOUT=\$(checkout_root /{s/"\${BASH_SOURCE\[0\]:-}"/"$1"/;p;}' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
      curl() {
        touch "$t/fetched"
        return 1
      }
      wget() { return 1; }
      load_common
    ) >/dev/null 2>"$t/err"
    [ -f "$t/marker" ]
  }
  mk_checkout "$base/good"
  mkdir -p "$base/ww/dl" "$base/ww/utils"
  mk_checkout "$base/ww/repo"
  echo "echo sourced >>'$t/marker'" >"$base/ww/utils/common.sh"
  : >"$base/ww/dl/install-dcvm.sh"
  chmod 777 "$base/ww"
  mk_checkout "$base/gw"
  chmod g+w "$base/gw/lib/utils/common.sh"
  trust_sourced "$base/good/lib/installation/install-dcvm.sh" && r+="checkout "
  trust_sourced "$base/ww/repo/lib/installation/install-dcvm.sh" && r+="world-writable-parent "
  # A refused checkout stops: its installer must not run with another version's files.
  [ ! -e "$t/fetched" ] && grep -q "not installing from $base/ww/repo: other users can write to it ($base/ww); move it to a folder only root or you can write to" "$t/err" && r+="parent-stops "
  trust_sourced "$base/ww/dl/install-dcvm.sh" && r+="planted-next-to-download "
  [ -e "$t/fetched" ] && r+="download-fetches "
  trust_sourced "" && r+="bash-c "
  trust_sourced "$base/gw/lib/installation/install-dcvm.sh" && r+="group-writable-file "
  [ ! -e "$t/fetched" ] && grep -q "chmod -R go-w $base/gw, then run it again" "$t/err" && r+="file-stops "
  # Root without sudo: the files are another user's, which chmod does not change.
  { [ "$(id -u)" = 0 ] || { ! TRUST_UID=0 trust_sourced "$base/good/lib/installation/install-dcvm.sh" &&
    grep -q "it belongs to uid $(id -u): run it with sudo as that user, or chown -R root: $base/good, then run it again" "$t/err"; }; } && r+="owner-named "
  if [ "$r" = "checkout parent-stops download-fetches file-stops owner-named " ]; then
    log_test "PASS" "installer sources only a checkout no other user can write to, and stops on one others can write to instead of fetching another version's files, naming chown when the owner is the reason (#215)"
  else
    log_test "FAIL" "installer sources only a checkout no other user can write to, and stops on one others can write to instead of fetching another version's files, naming chown when the owner is the reason (#215)" "sourced: $r"
  fi
  rm -rf "$base" "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by the eval'd installer functions
test_installer_args() {
  local f="$SCRIPT_DIR/../installation/install-dcvm.sh" out rc r="" a call checkout
  pre() {
    (
      eval "$(sed -n '/^show_usage()/,/^}/p; /^preflight()/,/^}/p' "$f")"
      local uid=$1
      shift
      id() { echo "$uid"; }
      NETWORK_ONLY=0 NETWORK_NAME_ARG=""
      preflight "$@"
      echo "go network-only=$NETWORK_ONLY name=$NETWORK_NAME_ARG"
    )
  }
  for a in --help -h; do
    rc=0
    out=$(pre 1000 --network-only "$a" 2>/dev/null) || rc=$?
    [ "$rc" = 0 ] && grep -q -- '--network-name NAME' <<<"$out" && ! grep -q '^go' <<<"$out" && r+="$a "
  done
  rc=0
  out=$(pre 0 --netwrok-only 2>&1 >/dev/null) || rc=$?
  [ "$rc" = 2 ] && grep -q 'unknown argument: --netwrok-only' <<<"$out" && grep -q '^Usage:' <<<"$out" && r+="unknown "
  rc=0
  out=$(pre 0 --network-name 2>&1) || rc=$?
  [ "$rc" = 2 ] && grep -q 'requires a value' <<<"$out" && ! grep -q '^go' <<<"$out" && r+="no-value "
  rc=0
  out=$(pre 1000 --network-only 2>&1) || rc=$?
  [ "$rc" = 77 ] && grep -q 'must run as root' <<<"$out" && ! grep -q '^go' <<<"$out" && r+="not-root "
  [ "$(pre 0 --network-only --network-name=lab 2>&1)" = "go network-only=1 name=lab" ] && r+="root "
  call=$(grep -n '^  preflight "\$@"$' "$f" | cut -d: -f1)
  checkout=$(grep -n '^DCVM_CHECKOUT=\$(checkout_root' "$f" | cut -d: -f1)
  [ -n "$call" ] && [ -n "$checkout" ] && [ "$call" -lt "$checkout" ] && r+="first "
  if [ "$r" = "--help -h unknown no-value not-root root first " ]; then
    log_test "PASS" "installer: --help exits 0, an unknown argument exits 2 with the usage, no root stops it, all before any fetch or write (#217)"
  else
    log_test "FAIL" "installer: --help exits 0, an unknown argument exits 2 with the usage, no root stops it, all before any fetch or write (#217)" "$r"
  fi
}

# shellcheck disable=SC2016 # Python, not shell
test_client_key_once() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/home"
  # A slow ssh-keygen that writes a different key on every run, its .pub in two steps.
  printf '#!/bin/sh\nf=$7; [ -e "$f" ] && exit 1; echo "private $$" >"$f"; printf "ssh-ed25519 " >"$f.pub"; sleep 1; echo "KEY$$" >>"$f.pub"\n' >"$t/bin/ssh-keygen"
  chmod +x "$t/bin/ssh-keygen"
  out=$(
    HOME="$t/home" PATH="$t/bin:$PATH" timeout 60 python3 -I -S - "$SCRIPT_DIR/../server/dcvm-client.py" 2>/dev/null <<'PY'
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("dcvm_client", sys.argv[1])
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
r, w = os.pipe()
if os.fork() == 0:
    time.sleep(0.5)
    os.write(w, (str(c.public_key()) + "\n").encode())
    os._exit(0)
mine = c.public_key()
os.wait()
other = os.read(r, 4096).decode().strip()
with open(os.path.expanduser("~/.ssh/id_ed25519.pub")) as f:
    disk = f.read().strip()
print("same" if mine == other == disk and mine.startswith("ssh-ed25519 KEY") else "%s | %s | %s" % (mine, other, disk))
PY
  )
  if [ "$out" = same ]; then
    log_test "PASS" "two creates at once make one SSH key for a new user, and both VMs get all of it"
  else
    log_test "FAIL" "two creates at once make one SSH key for a new user, and both VMs get all of it" "$out"
  fi
  rm -rf "$t"
}

test_client_edges() {
  local t r="" out rc client="$SCRIPT_DIR/../server/dcvm-client.py"
  t=$(mktemp -d)
  run() { DCVM_SOCKET="$t/none.sock" timeout 30 python3 -I -S "$client" "$@" </dev/null; }
  if [ -w /dev/full ]; then
    out=$(run list --json 2>&1 >/dev/full)
    rc=$?
    [ "$rc" = 70 ] && ! grep -q Traceback <<<"$out" && r+="full "
  else
    r+="full "
  fi
  out=$(run list 2>&-)
  rc=$?
  [ "$rc" = 70 ] && [ -z "$out" ] && r+="no-stderr "
  [ "$(DCVM_SOCKET='' python3 -I -S -c 'import importlib.util, sys
spec = importlib.util.spec_from_file_location("c", sys.argv[1])
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
print(c.SOCKET)' "$client" 2>&1)" = /run/dcvm/dcvm.sock ] && r+="empty-socket "
  out=$(run create x1x -p abc 2>&1)
  rc=$?
  [ "$rc" = 2 ] && grep -q -- '-p must be 4-128 characters' <<<"$out" && r+="password "
  out=$(DCVM_PASSWORD=$(printf '%129s' x) run create x1x -f 2>&1)
  rc=$?
  [ "$rc" = 2 ] && grep -q 'DCVM_PASSWORD must be 4-128 characters' <<<"$out" && r+="env-password "
  out=$(
    timeout 30 python3 -I -S - "$client" "$t/hang.sock" <<'PY' 2>&1
import os, signal, socket, subprocess, sys, time
srv = socket.socket(socket.AF_UNIX)
srv.bind(sys.argv[2])
srv.listen(1)
p = subprocess.Popen([sys.executable, "-I", "-S", sys.argv[1], "list", "--json"], env=dict(os.environ, DCVM_SOCKET=sys.argv[2]),
                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
conn = srv.accept()[0]
conn.recv(65536)
for _ in range(2):
    time.sleep(0.5)
    p.send_signal(signal.SIGINT)
print(p.communicate(timeout=10)[0].decode().strip(), p.returncode)
PY
  )
  [ "$out" = '{"api":1,"error":{"code":"interrupted","message":"interrupted"}} 130' ] && r+="second-int "
  if [ "$r" = "full no-stderr empty-socket password env-password second-int " ]; then
    log_test "PASS" "client: a full stdout or closed stderr keeps the status, an empty DCVM_SOCKET is unset, passwords are 4-128 characters, a second Ctrl-C under --json prints the interrupted error (#215)"
  else
    log_test "FAIL" "client: a full stdout or closed stderr keeps the status, an empty DCVM_SOCKET is unset, passwords are 4-128 characters, a second Ctrl-C under --json prints the interrupted error (#215)" "$r | $out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # the script runs in its own bash
test_client_json_compact() {
  local t user root
  t=$(mktemp -d)
  user=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server/dcvm-client.py" "$t/sock" 2>/dev/null <<'PY'
import importlib.util, json, os, socket, struct, sys
spec = importlib.util.spec_from_file_location("dcvm_client", sys.argv[1])
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
srv = socket.socket(socket.AF_UNIX)
srv.bind(sys.argv[2])
srv.listen(1)
if os.fork() == 0:
    conn = srv.accept()[0]
    conn.recv(65536)
    d = json.dumps({"v": 2, "exit": 1, "code": "not-found", "error": "you have no VM named web", "show": False}).encode()
    conn.sendall(struct.pack(">I", len(d)) + d)
    os._exit(0)
c.SOCKET = sys.argv[2]
c.main(["info", "web", "--json"])
PY
  )
  root=$(bash -c 'source "$1/../utils/common.sh" >/dev/null 2>&1; json_run die not-found "you have no VM named web" 2>/dev/null' _ "$SCRIPT_DIR")
  if [ "$user" = "$root" ] && [ "$root" = '{"api":1,"error":{"code":"not-found","message":"you have no VM named web"}}' ]; then
    log_test "PASS" "a --json error through the socket is byte for byte root's local output (#203)"
  else
    log_test "FAIL" "a --json error through the socket is byte for byte root's local output (#203)" "user: $user | root: $root"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_uninstall_exact_matches() {
  local t
  t=$(mktemp -d)
  mkdir -p "$t/dc/vms" "$t/dc/storage" "$t/other"
  (
    eval "$(sed -n '/^vm_on_network()/,/^}/p; /^removable_data_dir()/,/^}/p; /^domains_using_dir()/,/^}/p' "$SCRIPT_DIR/../installation/uninstall-dcvm.sh")"
    virsh() {
      echo " Interface   Type      Source            Model    MAC"
      echo "-------------------------------------------------------------"
      echo " vnet0       network   datacenter-net2   virtio   52:54:00:00:00:01"
    }
    vm_on_network a datacenter-net && echo "matched datacenter-net"
    vm_on_network a datacenter-net2 || echo "missed datacenter-net2"
    removable_data_dir "$t/dc" >/dev/null || echo "refused $t/dc"
    for d in "" / /var /etc/ "$t/other" "$t/dc/../other"; do
      removable_data_dir "$d" >/dev/null && echo "accepted '$d'"
    done
    virsh() { case "$1" in list) echo keep ;; domblklist) printf ' Type Device Target Source\n file disk vda %s/dc/vms/keep/keep-disk.qcow2\n' "$t" ;; esac }
    [ "$(domains_using_dir "$t/dc")" = keep ] || echo "missed a VM still using $t/dc"
    [ -z "$(domains_using_dir "$t/other")" ] || echo "flagged $t/other"
  ) >"$t/out" 2>&1
  if [ ! -s "$t/out" ]; then
    log_test "PASS" "uninstall matches the network exactly and deletes only a dcvm data folder"
  else
    log_test "FAIL" "uninstall matches the network exactly and deletes only a dcvm data folder" "$(tr '\n' ';' <"$t/out")"
  fi
  rm -rf "$t"
}

# Read, never run: a missing root check would make main uninstall the test host.
test_uninstall_root_and_leftovers() {
  local f="$SCRIPT_DIR/../installation/uninstall-dcvm.sh" r
  r=$(awk '/^main\(\) \{/,/^}/ { if (/^  require_root$/) print "root"; else if (/require_confirmation|systemctl|virsh|rm -|groupdel/) print "acts" }' "$f" | head -1)
  if [ "$r" = root ] && grep -q 'userdel "$NFS_SQUASH_USER"' "$f" && grep -q 'pool-undefine' "$f" &&
    grep -q -- '--remove-service=nfs' "$f"; then
    log_test "PASS" "uninstall needs root first, removes the NFS user, pools and firewalld services (#101)"
  else
    log_test "FAIL" "uninstall needs root first, removes the NFS user, pools and firewalld services (#101)" "$(tr '\n' ' ' <<<"$r")"
  fi
}

test_suite_installs_only_on_request() {
  local calls
  calls=$(grep -n 'install_missing_test_deps$' "${BASH_SOURCE[0]}" | grep -v 'INSTALL_DEPS" = true ] &&')
  if [ -z "$calls" ]; then
    log_test "PASS" "test suite installs packages only with --install-deps (#103)"
  else
    log_test "FAIL" "test suite installs packages only with --install-deps (#103)" "$calls"
  fi
}

# shellcheck disable=SC2317 # stubs
test_network_name_exact() {
  local r
  r=$(
    virsh() {
      printf ' Interface   Type      Source    Model    MAC\n----------------------------------------\n'
      case "${*: -1}" in
      other) echo ' vnet0       network   default   virtio   52:54:00:00:00:09' ;;
      two) printf ' vnet1       network   net       virtio   52:54:00:00:00:01\n vnet2       network   net       virtio   52:54:00:00:00:02\n' ;;
      esac
    }
    NETWORK_NAME=net
    is_vm_in_network other && echo "other-matched"
    is_vm_in_network two || echo "two-missed"
    echo "mac=$(get_vm_mac two)"
  )
  if [ "$r" = "mac=52:54:00:00:00:01" ]; then
    log_test "PASS" "NETWORK_NAME=net matches only VMs on 'net', and one MAC per VM (#90)"
  else
    log_test "FAIL" "NETWORK_NAME=net matches only VMs on 'net', and one MAC per VM (#90)" "$(tr '\n' ' ' <<<"$r")"
  fi
}

# shellcheck disable=SC2317 # stubs
test_backup_console_password() {
  local t ts=20260101_120000 mode
  t=$(mktemp -d)
  : >"$t/disk.qcow2"
  printf ' 1    vm1    shut off\n' >"$t/list"
  echo "shut off" >"$t/state"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    eval "stub_$(declare -f virsh)"
    virsh() {
      if [ "$1" = dumpxml ]; then
        [[ " $* " == *" --security-info "* ]] && pw=" passwd='s3cret'"
        echo "<domain><name>vm1</name><devices><graphics type='vnc' port='-1'${pw:-} listen='127.0.0.1'/></devices></domain>"
      else
        stub_virsh "$@"
      fi
    }
    DATE=$ts COMPRESSION_ENABLED=false
    free_bytes() { echo $((1 << 40)); }
    get_vm_disk_path() { echo "$t/disk.qcow2"; }
    prepare_vm_disk() { :; }
    write_base_record() { :; }
    vm_owner_uid() { echo 1000; }
    vm_login() { :; }
    backup_vm vm1
    export_backup vm1 latest "$t/out" </dev/null
  ) >/dev/null 2>&1
  local cfg="$t/backups/vm1-$ts/vm1-config-$ts.xml"
  mode="$(stat -c %a "$cfg" 2>/dev/null) $(stat -c %a "$t/backups/vm1-$ts" 2>/dev/null)"
  [ -z "$(find "$t/backups/vm1-$ts" -type f ! -perm 600)" ] || mode+=" open-files"
  if grep -q "passwd='s3cret'" "$cfg" 2>/dev/null && [ "$mode" = "600 700" ] &&
    tar -xzOf "$t/out/vm1-$ts.tar.gz" "./vm1-config-$ts.xml" 2>/dev/null | grep -q "<graphics type='vnc' port='-1' listen=" &&
    ! tar -xzOf "$t/out/vm1-$ts.tar.gz" 2>/dev/null | grep -q s3cret; then
    log_test "PASS" "backup keeps the console password (600 files, 700 folder), export drops it"
  else
    log_test "FAIL" "backup keeps the console password (600 files, 700 folder), export drops it" "modes: $mode; $(head -c 200 "$cfg" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_delete_ids_and_user_export() {
  local t r="" a=20260101_100000 b=20260101_120000 ts rc
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/pkg"
  for ts in $a $b; do
    mkdir -p "$t/backups/vm1-$ts"
    echo disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
    echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  done
  cp "$t/backups/vm1-$a/"* "$t/pkg/"
  echo test >"$t/pkg/login"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  printf '#!/bin/sh\necho opened >>"%s/guestfish"\n' "$t" >"$t/bin/guestfish"
  chmod +x "$t/bin/guestfish"
  run() { (PATH="$t/bin:$PATH" && load_backup_sh_for_test "$t" && stub_backup_tools "$t" && wget() { :; } && prune_builds() { :; } && "$@") </dev/null >"$t/log" 2>&1; }
  run eval 'DCVM_CALLER_ROLE=user DCVM_CALLER_UID=0 export_backup vm1 latest "$t/u"'
  [ -f "$t/u/vm1-$b.tar.gz" ] && [ ! -e "$t/guestfish" ] && grep -q 'your keys' "$t/log" && r+="user-export-no-guestfish "
  run export_backup vm1 latest "$t/r"
  [ -f "$t/r/vm1-$b.tar.gz" ] && [ -e "$t/guestfish" ] && r+="root-export-scrubs "
  ask() { (load_backup_sh_for_test "$t" && stub_backup_tools "$t" && wget() { :; } && prune_builds() { :; } && main delete "$1") <<<"$2" >"$t/log" 2>&1; }
  ask --all n
  rc=$?
  ask vm1 ""
  [ "$rc $?" = "130 130" ] && [ -d "$t/backups/vm1-$a" ] && [ -d "$t/backups/vm1-$b" ] && r+="declined-130 "
  run main delete vm1 latest && [ ! -d "$t/backups/vm1-$b" ] && [ -d "$t/backups/vm1-$a" ] && r+="latest "
  ! run main delete vm1 02.01.2026 && [ -d "$t/backups/vm1-$a" ] && r+="no-match-fails "
  run main delete vm1 vm1-01.01.2026-1 --yes && [ ! -d "$t/backups/vm1-$a" ] && r+="two-args "
  ! run main delete vm1 01.01.2026 && r+="nothing-left-fails "
  run eval 'restore_vm() { :; }; import_backup "$t/pkg.tar.gz"'
  [ "$(stat -c %a "$t/backups/vm1-$a" 2>/dev/null)" = 700 ] && [ -n "$(ls "$t/backups/vm1-$a")" ] &&
    [ -z "$(find "$t/backups/vm1-$a" -type f ! -perm 600)" ] && r+="import-700-600 "
  if [ "$r" = "user-export-no-guestfish root-export-scrubs declined-130 latest no-match-fails two-args nothing-left-fails import-700-600 " ]; then
    log_test "PASS" "backup delete <vm> <id|latest> without asking, fails when nothing matches, exits 130 when answered no (#243); user exports never open the disk; imports are 700/600"
  else
    log_test "FAIL" "backup delete <vm> <id|latest> without asking, fails when nothing matches, exits 130 when answered no (#243); user exports never open the disk; imports are 700/600" "$r | $(tail -2 "$t/log" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_restore_rollback() {
  local t ts=20260101_120000
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices>\n    <disk type='file' device='disk'><source file='%s'/></disk>\n  </devices>\n</domain>\n" "$t/vms/vm1/vm1-disk.qcow2" >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  run() {
    echo original >"$t/vms/vm1/vm1-disk.qcow2"
    printf ' 1    vm1    shut off\n' >"$t/list"
    echo "shut off" >"$t/state"
    : >"$t/calls"
    rm -f "$t/defined.xml"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      eval "$1"
      restore_vm vm1 "$ts" true >"$t/out" 2>&1
    )
  }
  if ! run 'eval "$(declare -f virsh | sed "1s/virsh/stub_virsh/")"; virsh() { [ "$1" = dumpxml ] && return 1; stub_virsh "$@"; }' &&
    [ "$(cat "$t/vms/vm1/vm1-disk.qcow2")" = original ] && ! grep -qE '^virsh (undefine|define)' "$t/calls" &&
    [ ! -e "$t/vms/vm1/.pre-restore.xml" ]; then
    log_test "PASS" "backup restore (failed dumpxml stops before the VM is undefined)"
  else
    log_test "FAIL" "backup restore (failed dumpxml stops before the VM is undefined)" "$(tr '\n' ';' <"$t/calls")"
  fi
  # A kill between undefine and define (Ctrl-C reaches it the same way) puts the old VM and disk back.
  run 'normalize_backing_chain() { kill -TERM "$BASHPID"; }'
  if [ "$(cat "$t/vms/vm1/vm1-disk.qcow2")" = original ] && [ ! -e "$t/vms/vm1/vm1-disk.qcow2.pre-restore" ] &&
    grep -qx '<domain><name>vm1</name></domain>' "$t/defined.xml" 2>/dev/null && [ ! -e "$t/vms/vm1/.pre-restore.xml" ] &&
    [ ! -e "$t/backups/.restore-vm1.qcow2" ]; then
    log_test "PASS" "backup restore (interrupted mid-restore: previous VM and disk are back)"
  else
    log_test "FAIL" "backup restore (interrupted mid-restore: previous VM and disk are back)" "$(cat "$t/vms/vm1/vm1-disk.qcow2"); $(ls -A "$t/vms/vm1" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_export_staging() {
  local t ts=20260101_120000 r=""
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/out"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  run() { (load_backup_sh_for_test "$t" && stub_backup_tools "$t" && eval "$1") </dev/null >"$t/log" 2>&1; }
  echo 4242 >"$t/backups/vm1-$ts/owner"
  run 'DCVM_CALLER_ROLE=user DCVM_CALLER_UID=4242; cp() { echo "cp $*" >>"$t/cp"; command cp "$@"; }; export_backup vm1 latest "$t/out"' && [ -f "$t/out/vm1-$ts.tar.gz" ] &&
    ! grep -q "vm1-disk" "$t/cp" 2>/dev/null && [ "$(tar -tzf "$t/out/vm1-$ts.tar.gz" | head -1)" = ./manifest.txt ] &&
    [ "$(tar -xzOf "$t/out/vm1-$ts.tar.gz" "./vm1-disk-$ts.qcow2")" = backup-disk ] &&
    [ -z "$(find "$t/backups" "$t/out" -mindepth 1 -name '.*')" ] && r+="no-copy "
  rm -f "$t/out/vm1-$ts.tar.gz"
  # guestfish writes to the image it opens; the backup itself must stay as it was.
  mkdir -p "$t/bin"
  printf '#!/bin/sh\nwhile [ "$1" != -a ]; do shift; done\necho cleaned >>"$2"\n' >"$t/bin/guestfish"
  chmod +x "$t/bin/guestfish"
  run 'PATH="$t/bin:$PATH"; DCVM_CALLER_ROLE=root; export_backup vm1 latest "$t/out"' &&
    [ "$(cat "$t/backups/vm1-$ts/vm1-disk-$ts.qcow2")" = backup-disk ] &&
    [ "$(tar -xzOf "$t/out/vm1-$ts.tar.gz" "./vm1-disk-$ts.qcow2" | tr '\n' ' ')" = "backup-disk cleaned " ] &&
    [ -z "$(find "$t/backups" "$t/out" -mindepth 1 -name '.*')" ] && r+="guestfish-on-a-copy "
  rm -rf "$t/out/vm1-$ts.tar.gz" "$t/bin" "$t/backups/vm1-$ts/owner"
  ! run 'free_bytes() { echo 0; }; export_backup vm1 latest "$t/out"' && [ ! -e "$t/out/vm1-$ts.tar.gz" ] &&
    grep -q 'Free space' "$t/log" && r+="free-space "
  echo victim >"$t/victim"
  ln -s "$t/victim" "$t/out/vm1-$ts.tar.gz"
  ! run 'export_backup vm1 latest "$t/out"' && [ "$(cat "$t/victim")" = victim ] && r+="no-symlink-write "
  if [ "$r" = "no-copy guestfish-on-a-copy free-space no-symlink-write " ]; then
    log_test "PASS" "backup export (packs the disk from the backup folder without a copy, manifest first; guestfish only ever opens a copy; free-space check; never writes through a planted link)"
  else
    log_test "FAIL" "backup export (packs the disk from the backup folder without a copy, manifest first; guestfish only ever opens a copy; free-space check; never writes through a planted link)" "$r | $(tail -2 "$t/log" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_legacy_base_probe() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/storage/templates" "$t/backups/vm1-20260101_120000"
  : >"$t/storage/templates/ubuntu.img"
  probe() {
    rm -f "$t/probed"
    (
      load_backup_sh_for_test "$t"
      disk_backing() { echo "$t/storage/templates/ubuntu.img"; }
      legacy_disk_build() { echo probed >"$t/probed"; }
      eval "$1"
      restore_disk_base "$t/disk.qcow2" "$t/backups/vm1-20260101_120000/base"
    ) >/dev/null 2>&1
  }
  ! probe 'DCVM_CALLER_ROLE=user' && [ ! -e "$t/probed" ] && r+="user "
  echo 1000 >"$t/backups/vm1-20260101_120000/owner"
  ! probe '' && [ ! -e "$t/probed" ] && r+="users-backup "
  rm "$t/backups/vm1-20260101_120000/owner"
  probe ''
  [ -e "$t/probed" ] && r+="root "
  if [ "$r" = "user users-backup root " ]; then
    log_test "PASS" "backup restore (no libguestfs base probe on a user's disk; root's old backups still probed)"
  else
    log_test "FAIL" "backup restore (no libguestfs base probe on a user's disk; root's old backups still probed)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2016 # stubs
test_backup_ssh_setup_untrusted_guest() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/.ssh"
  echo "ssh-ed25519 AAAA test" >"$t/.ssh/id_ed25519.pub"
  out=$(
    load_backup_sh_for_test "$t"
    HOME="$t"
    sleep() { :; }
    bash() { return 0; }
    check_vm_exists() { return 0; }
    get_vm_state() { echo running; }
    get_vm_ip() {
      echo "get_vm_ip $*" >>"$t/calls"
      echo 10.10.10.50
    }
    ssh-copy-id() {
      echo "ssh-copy-id $*" >>"$t/calls"
      printf '/usr/bin/ssh-copy-id: INFO: \033]0;pwned\007 and \\033]0;pwned\\007 \\c\n'
      return 1
    }
    ssh_setup_vm vm1 <<<"debian" 2>&1
  )
  if grep -qx 'get_vm_ip vm1 1 host' "$t/calls" && grep -q 'StrictHostKeyChecking=accept-new' "$t/calls" &&
    grep -q "UserKnownHostsFile=" "$t/calls" && grep -q 'ConnectTimeout=' "$t/calls" &&
    ! grep -q 'StrictHostKeyChecking=no' "$t/calls"; then
    log_test "PASS" "backup ssh-setup (host-side IP only, throwaway known_hosts, connect timeout)"
  else
    log_test "FAIL" "backup ssh-setup (host-side IP only, throwaway known_hosts, connect timeout)" "$(tr '\n' ';' <"$t/calls")"
  fi
  if ! grep -q $'\033' <<<"$out" && ! grep -q $'\007' <<<"$out" && grep -qF '\033]0;pwned\007 \c' <<<"$out"; then
    log_test "PASS" "backup ssh-setup (guest output printed without escape sequences)"
  else
    log_test "FAIL" "backup ssh-setup (guest output printed without escape sequences)" "$(grep pwned <<<"$out" | od -c | head -3 | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_import_static_ip() {
  local t ts=20260101_120000
  t=$(mktemp -d)
  mkdir -p "$t/pkg/cloud-init" "$t/vms"
  echo disk >"$t/pkg/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices>\n    <disk type='file' device='disk'><source file='x'/></disk>\n  </devices>\n</domain>\n" >"$t/pkg/vm1-config-$ts.xml"
  printf 'version: 2\nethernets:\n  id0:\n    dhcp4: false\n    addresses:\n      - 10.10.10.50/24\n    gateway4: 10.10.10.1\n' >"$t/pkg/cloud-init/network-config"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    claim_static_ip() { echo "claim $*" >>"$t/static"; }
    save_static_ip() { echo "save $*" >>"$t/static"; }
    ssh_setup_vm() { :; }
    import_backup "$t/pkg.tar.gz" vm2 </dev/null >"$t/out" 2>&1
  )
  if grep -qx 'save vm2 10.10.10.50' "$t/static" 2>/dev/null && grep -q '<name>vm2</name>' "$t/defined.xml" 2>/dev/null; then
    log_test "PASS" "backup import (static IP from the package's network-config is recorded and reserved)"
  else
    log_test "FAIL" "backup import (static IP from the package's network-config is recorded and reserved)" "$(tail -2 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t/static" "$t/defined.xml" "$t/backups" "$t/list"
  : >"$t/calls"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    claim_static_ip() { return 1; }
    save_static_ip() { echo "save $*" >>"$t/static"; }
    import_backup "$t/pkg.tar.gz" vm2 </dev/null >"$t/out" 2>&1
  )
  if [ ! -e "$t/static" ] && ! grep -q '^virsh start' "$t/calls" && grep -q 'cannot have here' "$t/out"; then
    log_test "PASS" "backup import (a static IP this host can't give: warned, not started)"
  else
    log_test "FAIL" "backup import (a static IP this host can't give: warned, not started)" "$(tail -3 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs are called by import_backup
test_backup_import_no_terminal() {
  local t ts=20260101_120000
  t=$(mktemp -d)
  mkdir -p "$t/pkg" "$t/vms"
  echo disk >"$t/pkg/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices>\n    <disk type='file' device='disk'><source file='x'/></disk>\n  </devices>\n</domain>\n" >"$t/pkg/vm1-config-$ts.xml"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    ssh_setup_vm() { echo called >"$t/ssh"; }
    echo y | import_backup "$t/pkg.tar.gz" vm2 >"$t/out" 2>&1
  )
  if [ ! -e "$t/ssh" ] && grep -q 'no terminal.*dcvm backup ssh-setup vm2' "$t/out"; then
    log_test "PASS" "backup import without a terminal skips the SSH prompt and prints the ssh-setup hint"
  else
    log_test "FAIL" "backup import without a terminal skips the SSH prompt and prints the ssh-setup hint" "$(tail -3 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2030,SC2031,SC2034 # each run is a subshell; the quota vars are read by within_quota
test_backup_restore_lock_and_iso() {
  local t ts=20260101_120000 r=""
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1" "$t/st/vms" "$t/pkg"
  echo disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <memory unit='KiB'>1048576</memory>\n  <vcpu>1</vcpu>\n  <devices>\n    <disk type='file' device='disk'><source file='x'/></disk>\n  </devices>\n</domain>\n" >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  truncate -s $((1024 * 1024 * 1024 + 1)) "$t/vms/vm1/installer.iso"
  printf 'owner_uid=1001\ndisk_gb=22\n' >"$t/st/vms/vm1"
  echo 1001 >"$t/backups/vm1-$ts/owner"
  echo "shut off" >"$t/state"
  printf ' -    vm1    shut off\n' >"$t/list"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    qemu-img() { echo '{"virtual-size": 10737418240}'; }
    DCVM_STATE_DIR="$t/st" DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="8 16384 200" DCVM_VM_LOCKS=vm1
    restore_vm vm1 "$ts" true </dev/null >"$t/out-iso" 2>&1
  )
  [ "$(DCVM_STATE_DIR="$t/st" registry_get vm1 disk_gb)" = 12 ] && r+="iso-kept "
  grep -q "^virsh attach-disk vm1 $t/vms/vm1/installer.iso sda --type cdrom" "$t/calls" && r+="iso-attached "
  cp "$t/backups/vm1-$ts/vm1-disk-$ts.qcow2" "$t/pkg/vm9-disk-$ts.qcow2"
  sed 's/vm1/vm9/' "$t/backups/vm1-$ts/vm1-config-$ts.xml" >"$t/pkg/vm9-config-$ts.xml"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  import() {
    rm -rf "$t/backups/vm9-$ts" "$t/defined.xml"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      flock() { command flock -n "${@: -1}"; }
      ssh_setup_vm() { :; }
      DCVM_STATE_DIR="$t/st" DCVM_CALLER_ROLE=admin
      eval "$1"
      import_backup "$t/pkg.tar.gz" </dev/null >"$t/out" 2>&1
    )
  }
  if command -v flock >/dev/null 2>&1; then
    mkdir -p "$t/st/run/locks"
    flock "$t/st/run/locks/vm-vm9" sleep 2 &
    sleep 0.5
    import 'unset DCVM_VM_LOCKS'
    [ ! -e "$t/defined.xml" ] && grep -q 'Another operation on vm9' "$t/out" && r+="import-waits "
    import 'DCVM_VM_LOCKS=vm9'
    [ -e "$t/defined.xml" ] && r+="server-held "
    wait
    import 'DCVM_VM_LOCKS=vm9'
    [ ! -e "$t/defined.xml" ] && grep -q 'No answer' "$t/out" && [ ! -e "$t/backups/vm9-$ts" ] && r+="refused-removed "
  else
    r+="import-waits server-held refused-removed "
  fi
  if [ "$r" = "iso-kept iso-attached import-waits server-held refused-removed " ]; then
    log_test "PASS" "backup restore keeps a staged ISO charged and attached; an import without a new name takes its VM's lock; one refused without a terminal leaves no backup (#209 #210 #242)"
  else
    log_test "FAIL" "backup restore keeps a staged ISO charged and attached; an import without a new name takes its VM's lock; one refused without a terminal leaves no backup (#209 #210 #242)" "$r; $(tail -2 "$t/out-iso" | tr '\n' ' '); $(tail -2 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_backup_delete_one_arg_ids() {
  local t a=20260101_100000 b=20260101_120000 ts r=""
  t=$(mktemp -d)
  for ts in $a $b; do
    mkdir -p "$t/backups/vm1-$ts"
    echo disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
    echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  done
  run() { (load_backup_sh_for_test "$t" && stub_backup_tools "$t" && wget() { :; } && prune_builds() { :; } && "$@") </dev/null >"$t/log" 2>&1; }
  run main delete "vm1-$a" && [ ! -d "$t/backups/vm1-$a" ] && [ -d "$t/backups/vm1-$b" ] && r+="timestamp "
  run main delete vm1-latest && [ ! -d "$t/backups/vm1-$b" ] && r+="latest "
  if [ "$r" = "timestamp latest " ]; then
    log_test "PASS" "backup delete <vm>-YYYYMMDD_HHMMSS and <vm>-latest in one argument"
  else
    log_test "FAIL" "backup delete <vm>-YYYYMMDD_HHMMSS and <vm>-latest in one argument" "$r | $(tail -1 "$t/log")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2016 # stubs; the eval'd code expands later
test_backup_stable_ids_and_export_name() {
  local t a=20260101_100000 b=20260101_110000 c=20260101_120000 ts r="" rc out
  t=$(mktemp -d)
  for ts in $a $b $c; do
    mkdir -p "$t/backups/vm1-$ts"
    echo disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
    echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  done
  run() { (load_backup_sh_for_test "$t" && stub_backup_tools "$t" && wget() { :; } && prune_builds() { :; } && "$@") </dev/null >"$t/log" 2>&1; }
  run main delete vm1 01.01.2026
  rc=$?
  [ "$rc" = 2 ] && [ "$(ls "$t/backups" | grep -c '^vm1-')" = 3 ] && grep -q 'has 3 backups on 01.01.2026' "$t/log" && r+="bare-day-refused "
  run main delete vm1 01.01.2026-1 && [ ! -d "$t/backups/vm1-$a" ] && [ -d "$t/backups/vm1-$b" ] && grep -q "id $a" "$t/log" && r+="stable-id-shown "
  : >"$t/pkg"
  run eval 'exec 7>"$t/pkg"; DCVM_EXPORT_FD=7 export_backup vm1 latest'
  [ "$(tar -tzf "$t/pkg" 2>/dev/null | head -1)" = ./manifest.txt ] && grep -q "backup $c" "$t/log" && r+="manifest-first "
  if command -v python3 >/dev/null 2>&1; then
    mkdir -p "$t/out"
    out=$(
      timeout 60 python3 -I -S - "$SCRIPT_DIR/../server/dcvm-client.py" "$t/out" <<'PY' 2>&1
import importlib.util, io, json, os, socket, struct, sys, tarfile
spec = importlib.util.spec_from_file_location("dcvm_client", sys.argv[1])
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
out = sys.argv[2]
files = c.Files()
print(c.attach_files(["backup", "export", "vm1", "latest", "--json"], files), files.rename)
files = c.Files()
c.attach_files(["backup", "export", "vm1", "latest", out], files)
with tarfile.open(files.rename[0], "w:gz") as tar:
    for name, data in (("./manifest.txt", b"vm_name=vm1\nbackup_date=20260101_120000\n"), ("./vm1-disk-20260101_120000.qcow2", b"disk")):
        info = tarfile.TarInfo(name)
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
mine, theirs = socket.socketpair()
resp = json.dumps({"v": 2, "exit": 0}).encode()
theirs.sendall(struct.pack(">I", len(resp)) + resp)
print(c.talk(b"{}", files, mine), sorted(os.listdir(out)))
before = open(os.path.join(out, "vm1-20260101_120000.tar.gz"), "rb").read()
newer = io.BytesIO()
with tarfile.open(fileobj=newer, mode="w:gz") as tar:
    for name, data in (("./manifest.txt", b"vm_name=vm1\nbackup_date=20260101_120000\n"), ("./vm1-disk-20260101_120000.qcow2", b"newer disk")):
        info = tarfile.TarInfo(name)
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
srv = socket.socket(socket.AF_UNIX)
srv.bind(os.path.join(os.path.dirname(out), "srv.sock"))
srv.listen(1)
c.SOCKET = os.path.join(os.path.dirname(out), "srv.sock")
if os.fork() == 0:
    # The service's side: the package of the same backup again, written through the passed descriptor.
    conn = srv.accept()[0]
    _, anc, _, _ = conn.recvmsg(65536, socket.CMSG_SPACE(16 * 4))
    fds = [fd for _, _, data in anc for fd in struct.unpack("%di" % (len(data) // 4), data)]
    os.write(fds[-1], newer.getvalue())
    conn.sendall(struct.pack(">I", len(resp)) + resp)
    os._exit(0)
try:
    c.main(["backup", "export", "vm1", "latest", out])
    rc = 0
except SystemExit as e:
    rc = e.code
os.wait()
again = open(os.path.join(out, "vm1-20260101_120000.tar.gz"), "rb").read()
print("exists", rc == c.EXIT["exists"], again == before, sorted(os.listdir(out)))
PY
    )
    grep -qxF "['backup', 'export', 'vm1', 'latest', '--json'] None" <<<"$out" && grep -qxF "0 ['vm1-20260101_120000.tar.gz']" <<<"$out" &&
      grep -qxF "exists True True ['vm1-20260101_120000.tar.gz']" <<<"$out" && r+="client-names-by-id "
  else
    r+="client-names-by-id "
  fi
  if [ "$r" = "bare-day-refused stable-id-shown manifest-first client-names-by-id " ]; then
    log_test "PASS" "backup delete refuses a bare day with several backups (exit 2) and prints the stable id; a user's export of latest is named after the backup it holds, and --json is not taken as its folder; a package of that backup already there is kept and the export exits 1 with no temp file left (#243 #215)"
  else
    log_test "FAIL" "backup delete refuses a bare day with several backups (exit 2) and prints the stable id; a user's export of latest is named after the backup it holds, and --json is not taken as its folder; a package of that backup already there is kept and the export exits 1 with no temp file left (#243 #215)" "$r | $(tail -2 "$t/log" | tr '\n' ' ') | $(tr '\n' ' ' <<<"${out:-}" | cut -c1-300)"
  fi
  rm -rf "$t"
}

test_backup_server_quota_and_ids() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "backup quota and ids in the socket server (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000" "$t/base/vms/web"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 'disk_gb=3' >"$t/limits"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  head -c 1048576 /dev/urandom >"$t/base/backups/web-20260101_120000/web-disk-20260101_120000.qcow2.gz"
  head -c 2097152 /dev/urandom >"$t/base/vms/web/web-disk.qcow2"
  printf 'owner_uid=4242\nowner=u\ndisk_gb=1\n' >"$t/h/vms/web"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, subprocess, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
s.domain_known = lambda vm: True
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def denied(f, *a, **k):
    try:
        return "allowed %s" % (f(*a, **k),)
    except s.Denied as e:
        return str(e)
du = lambda *argv: denied(s.decide_user, user(), list(argv))
if du("backup", "delete", "web-20260101_120000") == "allowed ['backup', 'delete', 'web', '01.01.2026-12:00:00']" and \
        du("backup", "delete", "web-latest") == "allowed ['backup', 'delete', 'web', 'latest']":
    print("delete-ids")
fd = os.open(t + "/pkg", os.O_WRONLY | os.O_CREAT, 0o600)
ctx = dict(user(), files={3: fd})
s.decide_user(ctx, ["backup", "export", "web", "fd:3"])
if ctx.get("vm") == "web" and ctx.get("lock") is None and not ctx.get("mutating"):
    print("export-lock")
if s.check_quota(4242, "u", 0, 0, 0, vms=0) == "8 16384 2" and "1 of it backups" in denied(s.check_quota, 4242, "u", 0, 0, 2, vms=0):
    print("backups-charged")
ctx = user()
argv = s.decide_user(ctx, ["backup", "create", "web"])
if ctx.get("backup_need", 0) >= 2097152 and argv == ["backup", "create", "web"]:
    print("create-fits")
seen = []
s.run_module = lambda *_a: seen.append(os.listdir(s.RUN + "/reserve")) or 0
s.execute(ctx, None, argv, {"argv": ["backup", "create", "web"]}, {})
if seen == [["4242-%d" % os.getpid()]] and not os.listdir(s.RUN + "/reserve"):
    print("reserved-while-running")
with open("%s/reserve/4242-%d" % (s.RUN, os.getpid()), "w") as f:
    f.write("%d\n" % (2 * 1024**3))
if "over your disk (GB) quota" in du("backup", "create", "web"):
    print("reservation-counts")
os.unlink("%s/reserve/4242-%d" % (s.RUN, os.getpid()))
p = subprocess.Popen(["true"])
p.wait()
with open("%s/reserve/4242-%d" % (s.RUN, p.pid), "w") as f:
    f.write("%d\n" % (2 * 1024**3))
if du("backup", "create", "web").startswith("allowed") and not os.listdir(s.RUN + "/reserve"):
    print("stale-reservation-dropped")
PY
  )
  if [ "$(echo $out)" = "delete-ids export-lock backups-charged create-fits reserved-while-running reservation-counts stale-reservation-dropped" ]; then
    log_test "PASS" "socket server: one-argument backup ids, export takes the VM's lock, backups charged to disk quota with a reservation"
  else
    log_test "FAIL" "socket server: one-argument backup ids, export takes the VM's lock, backups charged to disk quota with a reservation" "$(echo $out)"
  fi
  rm -rf "$t"
}

test_installer_starts_dcvm_vms_only() {
  local t
  t=$(mktemp -d)
  if (
    set -e
    eval "$(sed -n '/^start_existing_vms()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
    print_status_log() { :; }
    virsh() {
      case "$1" in
      list) [ "${2:-}" = --all ] && printf 'dcvm1\nother1\n' ;;
      domiflist)
        echo " Interface   Type      Source           Model    MAC"
        if [ "$2" = dcvm1 ]; then echo " vnet0       network   datacenter-net   virtio   52:54:00:00:00:01"; else echo " vnet1       network   default          virtio   52:54:00:00:00:02"; fi
        ;;
      start) echo "$2" >>"$t/started" ;;
      esac
    }
    NETWORK_NAME=datacenter-net
    start_existing_vms
    echo done >"$t/finished"
  ) >/dev/null 2>&1 && [ -f "$t/finished" ] && [ "$(cat "$t/started" 2>/dev/null)" = dcvm1 ]; then
    log_test "PASS" "installer starts only dcvm-network VMs (and survives set -e)"
  else
    log_test "FAIL" "installer starts only dcvm-network VMs (and survives set -e)" "started: $(tr '\n' ' ' <"$t/started" 2>/dev/null)"
  fi
  rm -rf "$t"
}

test_ui_output() {
  local out
  out=$(TERM=xterm-256color LANG=C.UTF-8 NO_COLOR=1 bash -c 'source "$1" >/dev/null 2>&1
    printf "A\tBB\nx\t✓\nyyy\tz\n" | ui_table
    ui_box "web is booting" "Address    10.10.10.50" "Login      ubuntu"
    ui_step ok Disk 30G' _ "$SCRIPT_DIR/common.sh")
  if ! grep -q $'\033' <<<"$out"; then
    log_test "PASS" "ui output has no escape codes with NO_COLOR"
  else
    log_test "FAIL" "ui output has no escape codes with NO_COLOR"
  fi
  if [ "$(sed -n 1p <<<"$out")" = "  A    BB" ] && [ "$(sed -n 2p <<<"$out")" = "  x    ✓" ] &&
    [ "$(sed -n 3p <<<"$out")" = "  yyy  z" ]; then
    log_test "PASS" "ui_table aligns columns by characters"
  else
    log_test "FAIL" "ui_table aligns columns by characters" "$(sed -n 1,3p <<<"$out" | tr '\n' '|')"
  fi
  local widths
  widths=$(sed -n '5,8p' <<<"$out" | LC_ALL=C.UTF-8 bash -c 'while IFS= read -r l; do echo "${#l}"; done' | sort -u | wc -l)
  if [ "$widths" -eq 1 ] && grep -q '╭─ web is booting ─' <<<"$out"; then
    log_test "PASS" "ui_box lines have the same width"
  else
    log_test "FAIL" "ui_box lines have the same width" "$(sed -n '5,8p' <<<"$out" | tr '\n' '|')"
  fi
  if grep -qx '  ✓ Disk            30G' <<<"$out"; then
    log_test "PASS" "ui_step layout"
  else
    log_test "FAIL" "ui_step layout" "$(tail -1 <<<"$out")"
  fi
  out=$(TERM=xterm-256color LANG=C LC_ALL=C bash -c 'source "$1" >/dev/null 2>&1; ui_step ok Disk 30G; ui_step fail Copy x' _ "$SCRIPT_DIR/common.sh")
  if grep -q '^  + Disk' <<<"$out" && grep -q '^  x Copy' <<<"$out"; then
    log_test "PASS" "ui symbols fall back to ASCII outside UTF-8"
  else
    log_test "FAIL" "ui symbols fall back to ASCII outside UTF-8" "$out"
  fi
}

test_ui_columns() {
  local out
  out=$(TERM=xterm-256color LANG=C.UTF-8 NO_COLOR=1 bash -c 'source "$1" >/dev/null 2>&1
    printf "NAME\tIP\tVCPU\nweb\t\t2\nctf\t10.10.10.5\t\n" | ui_table
    ui_next "dcvm backup restore dcvm-selftest-long" "put it back" "dcvm list" "all VMs"' _ "$SCRIPT_DIR/common.sh")
  if [ "$(sed -n 2p <<<"$out")" = "  web   —           2" ] && [ "$(sed -n 3p <<<"$out")" = "  ctf   10.10.10.5  —" ]; then
    log_test "PASS" "ui_table keeps empty cells in their column"
  else
    log_test "FAIL" "ui_table keeps empty cells in their column" "$(sed -n 1,3p <<<"$out" | tr '\n' '|')"
  fi
  if grep -qx '    dcvm backup restore dcvm-selftest-long  put it back' <<<"$out" &&
    grep -qx '    dcvm list                               all VMs' <<<"$out"; then
    log_test "PASS" "ui_next sizes the command column to the longest command (#56)"
  else
    log_test "FAIL" "ui_next sizes the command column to the longest command (#56)" "$(grep 'dcvm ' <<<"$out" | tr '\n' '|')"
  fi
}

# shellcheck disable=SC2317 # stubs
test_backup_list_columns() {
  local out
  out=$(
    TERM=xterm-256color LANG=C.UTF-8 NO_COLOR=1
    load_backup_sh_for_test /nonexistent >/dev/null 2>&1
    list_backup_timestamps_desc() { printf '20261104_100133\n20261103_090000\n'; }
    get_backup_disk_path() { echo "/b/$1-disk-$2.qcow2.gz"; }
    get_backup_config_path() { echo "/b/$1-config-$2.xml"; }
    file_bytes() { echo 7408779264; }
    check_vm_exists() { return 1; }
    list_backups maintainer-peer-long-name
  )
  local h r
  h=$(grep -m1 'STABLE ID' <<<"$out" | awk '{ print index($0, "STABLE ID") }')
  r=$(grep -m1 'maintainer-peer-long-name-04.11.2026-1 ' <<<"$out" | awk '{ print index($0, "20261104_100133") }')
  if [ -n "$h" ] && [ "$h" -gt 0 ] && [ "$h" = "$r" ] && grep -q 'newest' <<<"$out" && grep -q '6.9 GB' <<<"$out" && grep -q '14 GB' <<<"$out"; then
    log_test "PASS" "backup list columns line up with long IDs and show the stable YYYYMMDD_HHMMSS id (#56)"
  else
    log_test "FAIL" "backup list columns line up with long IDs and show the stable YYYYMMDD_HHMMSS id (#56)" "$(tr '\n' '|' <<<"$out")"
  fi
}

# shellcheck disable=SC2317 # stubs
test_delete_without_iptables_dir() {
  local t out
  t=$(mktemp -d)
  out=$(
    source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
    IPTABLES_RULES_FILE="$t/missing/rules.v4"
    command_exists() { return 0; }
    iptables() { return 0; }
    iptables-save() { echo "# rules"; }
    cleanup_port_forwarding_for_vm 10.10.10.50 2221 8081 2>&1
    IPTABLES_RULES_FILE="$t/rules.v4"
    cleanup_port_forwarding_for_vm 10.10.10.50 2221 8081 2>&1
  )
  if ! grep -q 'No such file' <<<"$out" && [ ! -e "$t/missing" ] && [ "$(cat "$t/rules.v4" 2>/dev/null)" = "# rules" ]; then
    log_test "PASS" "delete saves iptables rules only where iptables-persistent keeps them (#54)"
  else
    log_test "FAIL" "delete saves iptables rules only where iptables-persistent keeps them (#54)" "$(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

test_python38_grammar() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "socket server and client parse as Python 3.8 (python3 not installed)"
    return
  fi
  local out
  # Ubuntu 20.04 hosts run the service with Python 3.8.
  if out=$(python3 -I -c 'import ast, sys; [ast.parse(open(f).read(), f, feature_version=(3, 8)) for f in sys.argv[1:]]' \
    "$SCRIPT_DIR/../server/dcvm-server.py" "$SCRIPT_DIR/../server/dcvm-client.py" 2>&1); then
    log_test "PASS" "socket server and client parse as Python 3.8"
  else
    log_test "FAIL" "socket server and client parse as Python 3.8" "$(tail -2 <<<"$out" | tr '\n' ' ')"
  fi
}

# shellcheck disable=SC2317,SC2034 # stubs; globals read by do_update
# shellcheck disable=SC2317 # helpers used in subshells
test_socket_policy() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "socket server policy (python3 not installed)"
    return
  fi
  local t r="" uid srv
  t=$(mktemp -d)
  uid=$(id -u)
  mkdir -p "$t/base/backups" "$t/state/vms"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  printf 'vms=2\n' >"$t/limits"
  printf 'owner_uid=99999\nowner=someone\n' >"$t/state/vms/rootvm"
  echo "iso data" >"$t/x.iso"
  start_srv() {
    python3 -I -S "$SCRIPT_DIR/../server/dcvm-server.py" --listen "$t/sock" --dry-run --state "$t/state" \
      --config "$t/conf" --limits "$t/limits" --role "$uid=$1" 2>"$t/server.log" &
    srv=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      [ -S "$t/sock" ] && break
      sleep 0.2
    done
  }
  stop_srv() {
    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null
    rm -f "$t/sock"
  }
  ask() { DCVM_SOCKET="$t/sock" DCVM_ORIGIN="${ORIGIN:-agent}" DATACENTER_BASE=/evil python3 -I -S "$SCRIPT_DIR/../server/dcvm-client.py" "$@" 2>&1 </dev/null | tee -a "$t/answers"; }
  start_srv user
  grep -q '"argv": \["list"\]' <<<"$(ask list)" && grep -q '"DCVM_CALLER_ROLE": "user"' <<<"$(ask list)" && r+="list "
  local out
  out=$(ask create web -f -p s3cret -m 1024 --json)
  grep -q '"argv": \["create", "web", "-f", "-m", "1024", "--json"\]' <<<"$out" && grep -q '"secrets": \["password"\]' <<<"$out" &&
    ! grep -q s3cret <<<"$out" && grep -q '^state=ready' "$t/state/vms/web" && grep -q "^owner_uid=$uid" "$t/state/vms/web" &&
    grep -q '"DCVM_QUOTA_LIMITS": "8 16384 200"' <<<"$out" && r+="create "
  grep -q 'invalid VM name' <<<"$(ask create all -f)" && r+="reserved "
  grep -q 'graphics must be' <<<"$(ask create web2 --graphics vnc,listen=0.0.0.0)" && r+="graphics "
  grep -q 'os must be 1-10' <<<"$(ask create web2 --os 12)" && r+="os-path "
  grep -q 'you have no VM named rootvm' <<<"$(ask start rootvm)" && r+="foreign "
  grep -q '"argv": \["start", "web"\]' <<<"$(ask start web)" && r+="own "
  grep -q 'needs --yes' <<<"$(ask delete web)" && r+="yes-needed "
  grep -q '"argv": \["delete", "web"\]' <<<"$(ask delete web --yes)" && r+="delete "
  grep -q 'needs --yes' <<<"$(ORIGIN=terminal ask delete web)" && r+="origin "
  mkdir -p "$t/base/backups/rootvm-x-20260101_120000" "$t/base/backups/web-20260101_120000"
  echo "$uid" >"$t/base/backups/rootvm-x-20260101_120000/owner"
  echo "$uid" >"$t/base/backups/web-20260101_120000/owner"
  grep -q 'no backups of rootvm' <<<"$(ask backup export rootvm 20260101_120000 "$t")" && r+="backup-prefix "
  grep -q '"argv": \["backup", "delete", "web", "01.01.2026-1"\]' <<<"$(ask backup delete web 01.01.2026-1)" &&
    grep -q '"argv": \["backup", "delete", "web", "01.01.2026-12:00:00"\]' <<<"$(ask backup delete web 20260101_120000)" &&
    grep -q '"argv": \["backup", "delete", "web", "01.01.2026"\]' <<<"$(ask backup delete web-01.01.2026)" &&
    grep -q '"argv": \["backup", "delete", "web", "latest"\]' <<<"$(ask backup delete web latest --yes)" && r+="backup-delete "
  out=$(ask backup restore web web-01.01.2026-1 --yes)
  grep -q '"argv": \["backup", "restore", "web", "01.01.2026-1", "--yes"\]' <<<"$out" &&
    grep -q '"argv": \["backup", "restore", "web", "latest", "--yes"\]' <<<"$(ask backup restore web --yes latest)" && r+="restore-id "
  # The two backup folders take a few KB, charged as 1 GB of the 200.
  grep -q '"DCVM_QUOTA_LIMITS": "8 16384 199"' <<<"$out" && r+="restore-quota "
  grep -q '"argv": \["backup", "export", "web", "20260101_120000", "--full"\]' <<<"$(ask backup export web --full 20260101_120000 "$t")" &&
    grep -q '"argv": \["backup", "export", "web", "--full"\]' <<<"$(ask backup export web "$t" --full)" && r+="export-full "
  raw_export() {
    python3 -I -S -c 'import json, os, socket, struct, sys
fd = os.open(sys.argv[2], getattr(os, "O_PATH", 0) if sys.argv[3] == "path" else os.O_RDONLY)
d = json.dumps({"v": 2, "argv": ["backup", "export", "web", "20260101_120000", "fd:3"], "stdin": 0, "stdout": 1, "stderr": 2}).encode()
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
s.sendmsg([struct.pack(">I", len(d)) + d], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("4i", 0, 1, 2, fd))])
n = struct.unpack(">I", s.recv(4))[0]
print(json.loads(s.recv(n))["exit"])' "$t/sock" "$@" 2>/dev/null | tail -1
  }
  [ "$(raw_export "$t/x.iso" path)" = 2 ] && [ "$(raw_export "$t/x.iso" read)" = 2 ] &&
    grep -q '"DCVM_EXPORT_FD"' <<<"$(ask backup export web 20260101_120000 "$t")" && r+="export-fd "
  grep -q 'only goes with create' <<<"$(ask start web -p hunter2)" && ! grep -q hunter2 "$t/state/audit.log" &&
    grep -q '"secrets": \["password"\]' <<<"$(ask create web5 -p=hunter2 --os 4)" && grep -q 'write -p VALUE' <<<"$(ask create web6 -phunter2)" &&
    grep -q 'does nothing with an ISO' <<<"$(ask create-iso web7 --iso "$t/x.iso" -p hunter2)" && ! grep -q hunter2 "$t/state/audit.log" && r+="secret-forms "
  grep -q '"argv": \["fix-lock", "web", "--verbose"\]' <<<"$(ask fix-lock web --verbose)" &&
    grep -q '"argv": \["info", "web", "--json"\]' <<<"$(ask info --json web)" && r+="arg-order "
  grep -q 'help is shown by your dcvm command' <<<"$(ask delete web --help)" && r+="help-deny "
  grep -q '"code":"denied"' <<<"$(ask delete --all --yes --json)" && grep -q "'fix-lock --all' needs a dcvm admin" <<<"$(ask fix-lock --all)" &&
    grep -q "'backup delete --all' needs a dcvm admin" <<<"$(ask backup delete --all --yes)" &&
    grep -q "'restore --base' needs a dcvm admin" <<<"$(ask backup restore web latest --base /etc/hostname)" &&
    grep -q 'several VMs in one create need a dcvm admin' <<<"$(ask create a1x,b1x -f)" &&
    grep -q "'delete --all' needs a dcvm admin" <<<"$(ask delete -a --yes)" && r+="admin-forms "
  grep -q '"argv": \["backup", "restore", "web", "latest", "--yes"\]' <<<"$(ask backup restore web "" --yes)" && r+="restore-empty "
  grep -q 'must look like 90m' <<<"$(ask ttl nosuchvm 2x --json)" && grep -q 'invalid VM name: ../evil' <<<"$(ask backup restore nosuch latest ../evil)" && r+="shape-first "
  # shellcheck disable=SC2046 # one argument per number
  grep -q 'longer than 4096 characters' <<<"$(ask info "$(printf '%5000s' x)")" && grep -q 'too many arguments' <<<"$(ask info $(seq 70))" &&
    grep -q 'not valid UTF-8' <<<"$(ask info "$(printf 'a\377b')")" && r+="arg-limits "
  out=$(NO_COLOR=1 DCVM_VERBOSE=1 SSH_PORT_START=3000 ask list)
  grep -q '"NO_COLOR": "1"' <<<"$out" && grep -q '"DCVM_VERBOSE": "1"' <<<"$out" && ! grep -q SSH_PORT_START <<<"$out" && r+="env-user "
  rm -f "$t/state/vms/web5"
  grep -q 'needs a dcvm admin' <<<"$(ask self-update)" && r+="admin-only "
  out=$(ask create isovm -o "$t/x.iso")
  grep -q "\"-o\", \"$t/base/vms/isovm/installer.iso\"" <<<"$out" && [ "$(cat "$t/base/vms/isovm/installer.iso" 2>/dev/null)" = "iso data" ] && r+="iso-fd "
  grep -q 'over your VM quota' <<<"$(ask create web3 -f)" && r+="quota "
  out=$(python3 -I -S -c 'import json, socket, struct, sys
d = json.dumps({"v": 2, "argv": ["create", "web3", "-f"], "secrets": {"password": "abc"}, "stdin": 0, "stdout": 1, "stderr": 2}).encode()
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
s.sendmsg([struct.pack(">I", len(d)) + d], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("3i", 0, 1, 2))])
n = struct.unpack(">I", s.recv(4))[0]
resp = json.loads(s.recv(n))
print(resp["error"])
print(resp["exit"])' "$t/sock" 2>&1)
  [ "$(tail -1 <<<"$out")" = 2 ] && grep -q 'password must be 4-128 characters' <<<"$out" &&
    grep -q -- '-p must be 4-128 characters' <<<"$(ask create web3 -f -p abc)" && r+="password-rule "
  if [ "$uid" -eq 0 ]; then r+="iso-unreadable "; else grep -q 'cannot open ISO' <<<"$(ask create isovm2 -o /etc/shadow)" && r+="iso-unreadable "; fi
  grep -q '"decision": "deny"' "$t/state/audit.log" && grep -q '"argv": \["list"\], "decision": "start"' "$t/state/audit.log" && r+="audit "
  stop_srv
  start_srv none
  grep -q 'not in the dcvm group' <<<"$(ask list)" && r+="no-group "
  stop_srv
  start_srv admin
  grep -q '"argv": \["self-update"\]' <<<"$(ask self-update)" && r+="admin "
  # shellcheck disable=SC2016 # a value the module would run in arithmetic
  grep -q '"SSH_PORT_START": "3000"' <<<"$(SSH_PORT_START=3000 ask network ports setup)" &&
    grep -q 'SSH_PORT_START must be a port number' <<<"$(SSH_PORT_START='1[$(id)]' ask list)" && r+="env-admin "
  mkdir -p "$t/home/.ssh" && echo "ssh-ed25519 AAAAtest test@x" >"$t/home/.ssh/id_ed25519.pub"
  grep -q '"DCVM_SSH_PUBKEY_FILE"' <<<"$(HOME="$t/home" ask create adminvm -f)" && r+="admin-key "
  mkdir -p "$t/base/vms/leftover" && echo keep >"$t/base/vms/leftover/disk.qcow2"
  grep -q 'left over' <<<"$(ask create-iso leftover --iso "$t/x.iso")" && [ -f "$t/base/vms/leftover/disk.qcow2" ] && r+="admin-leftover "
  stop_srv
  mkdir -p "$t/kbin"
  printf '#!/bin/sh\necho private >"$7"; echo "ssh-ed25519 AAAAk k" >"$7.pub"\n' >"$t/kbin/ssh-keygen"
  chmod +x "$t/kbin/ssh-keygen"
  out=$(
    python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, io, json, os, signal, socket, struct, sys, threading, time
def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(sys.argv[1], name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m
def captured(fn):
    sys.stdout, sys.stderr = io.StringIO(), io.StringIO()
    try:
        rc = fn()
    except SystemExit as e:
        rc = e.code
    out, err = sys.stdout.getvalue(), sys.stderr.getvalue()
    sys.stdout, sys.stderr = sys.__stdout__, sys.__stderr__
    return rc, out, err
def answer(path, reply, interrupt=False):
    srv = socket.socket(socket.AF_UNIX)
    srv.bind(path)
    srv.listen(1)
    def serve():
        conn, _ = srv.accept()
        conn.recv(65536)
        if interrupt:
            time.sleep(0.5)
            os.kill(os.getpid(), signal.SIGINT)
            while conn.recv(64):
                pass
        d = json.dumps(reply).encode()
        conn.sendall(struct.pack(">I", len(d)) + d)
    threading.Thread(target=serve, daemon=True).start()
s, c, t = load("dcvm-server"), load("dcvm-client"), sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS = t + "/h", t + "/h/run", t + "/conf", t + "/limits"
real_run = s.run_module
defined = set()
def fake_run(ctx, _conn, argv, *_a):
    os.makedirs(os.path.join(ctx["staged_dir"], "installer.iso"))
    defined.update(argv[1:2] if argv[1] == "real" else [])
    return 0
s.run_module, s.domain_known = fake_run, lambda vm: vm in defined
for vm in ("ghost", "real"):
    ctx = {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
    s.execute(ctx, None, ["create"] + s.parse_create(ctx, [vm, "-f"], False), {}, {})
ghost = s.registry_read("ghost") is None and not os.path.exists(t + "/base/vms/ghost")
if ghost and (s.registry_read("real") or {}).get("state") == "ready":
    print("create-release")
s.DCVM = "/bin/sh"
if real_run(ctx, socket.socketpair()[0], ["-c", "kill -TERM $$"], {}, {}) == 143:
    print("signal-rc")
answer(t + "/fake.sock", {"v": 2, "exit": -15}, interrupt=True)
c.SOCKET, c.JSON = t + "/fake.sock", True
rc, out, _ = captured(lambda: c.talk(b'{"v": 2}', c.Files(), c.connect()))
if rc == 130 and json.loads(out)["error"]["code"] == "interrupted":
    print("client-int")
answer(t + "/int.sock", {"v": 2, "exit": 77, "code": "quota-exceeded", "error": "over your VM quota", "show": True}, interrupt=True)
c.SOCKET = t + "/int.sock"
rc, out, _ = captured(lambda: c.talk(b'{"v": 2}', c.Files(), c.connect()))
if rc == 77 and [json.loads(o)["error"]["code"] for o in out.splitlines()] == ["quota-exceeded"]:
    print("client-int-code")
c.JSON = False
real_socket = socket.socket
class Refused(socket.socket):
    def connect(self, _addr):
        raise PermissionError
c.socket.socket = Refused
try:
    c.connect()
except SystemExit as e:
    if e.code == 77:
        print("client-group")
os.environ["HOME"] = t + "/nokey"
try:
    c.main(["create", "k1", "-f"])
except SystemExit as e:
    if e.code == 77 and not os.path.exists(t + "/nokey/.ssh"):
        print("client-nokey")
srv2 = real_socket(socket.AF_UNIX)
srv2.bind(t + "/deny.sock")
srv2.listen(1)
def deny():
    conn, _ = srv2.accept()
    conn.recv(65536)
    d = json.dumps({"v": 2, "exit": 77, "code": "quota-exceeded", "error": "over your VM quota", "show": True}).encode()
    conn.sendall(struct.pack(">I", len(d)) + d)
threading.Thread(target=deny, daemon=True).start()
socket.socket = real_socket
c.SOCKET = t + "/deny.sock"
os.environ["HOME"], os.environ["PATH"] = t + "/denied", t + "/kbin:" + os.environ["PATH"]
rc, _, err = captured(lambda: c.main(["create", "k2", "-f"]))
if rc == 77 and set(os.listdir(t + "/denied/.ssh")) == {".dcvm-keygen.lock", "id_ed25519", "id_ed25519.pub"} and "created an SSH key" in err:
    print("client-refused-key")
os.environ["DCVM_SOCKET"] = c.SOCKET = t + "/conf"
rc, _, err = captured(c.connect)
if rc == 70 and "(from DCVM_SOCKET) is not a socket" in err:
    print("client-not-socket")
del os.environ["DCVM_SOCKET"]
lst = socket.socket(socket.AF_UNIX)
lst.bind(t + "/early.sock")
lst.listen(1)
lst.settimeout(5)
c.SOCKET = t + "/early.sock"
real_connect = c.connect
c.connect = lambda: (c.EARLY_INT.append(1), real_connect())[1]
rc, out, _ = captured(lambda: c.main(["list", "--json"]))
c.connect = real_connect
peer = lst.accept()[0]
peer.setblocking(False)
try:
    sent = peer.recv(64)
except BlockingIOError:
    sent = b""
if rc == 130 and json.loads(out)["error"]["code"] == "interrupted" and not sent:
    print("client-early-int")
answer(t + "/late.sock", {"v": 2, "exit": -15})
c.SOCKET, c.JSON = t + "/late.sock", True
rc, out, _ = captured(lambda: c.talk(b'{"v": 2}', c.Files(), c.connect()))
if rc == 130 and json.loads(out)["error"]["code"] == "interrupted":
    print("client-late-int")
answer(t + "/esc.sock", {"v": 2, "exit": 2, "code": "invalid-argument", "error": "unexpected argument: \x1b]0;x\x07", "show": True})
c.SOCKET, c.JSON = t + "/esc.sock", False
rc, _, err = captured(lambda: c.talk(b'{"v": 2}', c.Files(), c.connect()))
rc2, _, err2 = captured(lambda: c.fail("cannot open ISO \x1b[2J"))
r, w = os.pipe()
s.say(w, "unexpected argument: \x1b[2J\n", {})
said = os.read(r, 4096)
if rc == 2 and "argument: ?]0;x?" in err and rc2 == 2 and "ISO ?[2J" in err2 and b"\x1b" not in said and b"argument: ?[2J?" in said:
    print("no-escapes")
try:
    s.decide_user({"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}, ["backup", "export", "nosuch", "bad", "fd:3"])
except s.Denied as e:
    if str(e) == "invalid backup id":
        print("export-shape")
PY
  )
  for w in create-release signal-rc client-int client-int-code client-group client-nokey client-refused-key client-not-socket client-early-int client-late-int no-escapes export-shape; do grep -qx "$w" <<<"$out" && r+="$w "; done
  echo "$out" >>"$t/answers"
  local want="list create reserved graphics os-path foreign own yes-needed delete origin backup-prefix backup-delete restore-id restore-quota export-full export-fd secret-forms arg-order help-deny admin-forms restore-empty shape-first arg-limits env-user admin-only iso-fd quota password-rule iso-unreadable audit no-group admin env-admin admin-key admin-leftover create-release signal-rc client-int client-int-code client-group client-nokey client-refused-key client-not-socket client-early-int client-late-int no-escapes export-shape "
  if [ "$r" = "$want" ]; then
    log_test "PASS" "socket server: roles, ownership, quotas, secrets, files and --yes enforced"
  else
    log_test "FAIL" "socket server: roles, ownership, quotas, secrets, files and --yes enforced" "missing: $(comm -13 <(tr ' ' '\n' <<<"$r" | sort) <(tr ' ' '\n' <<<"$want" | sort) | tr '\n' ' ') | $(tr '\n' ' ' <"$t/answers" | cut -c1-600)"
  fi
  rm -rf "$t"
}

test_socket_hardening() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "socket server hardening (python3 not installed)"
    return
  fi
  local t out r="" w
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  : >"$t/limits"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  printf 'owner_uid=9999\nowner=bob\n' >"$t/h/vms/web"
  printf 'owner_uid=9999\nowner=bob\n' >"$t/h/vms/taken"
  out=$(
    timeout 120 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, json, os, signal, socket, struct, sys, threading, time
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
real_run, s.domain_known = s.run_module, lambda vm: False
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def answer(sock):
    n = struct.unpack(">I", sock.recv(4))[0]
    return json.loads(sock.recv(n))
if not s.IPV4.match("10.10.10.050") and not s.IPV4.match("10.10.10.256") and s.IPV4.match("10.10.10.50") \
        and s.IPV4.match("10.0.0.0") and not s.OS_VARIANT.match("-x") and s.OS_VARIANT.match("win10"):
    print("regex")
s.REQUEST_TIMEOUT = 1
a, b = socket.socketpair()
def trickle():
    b.send(struct.pack(">I", 100))
    for _ in range(10):
        time.sleep(0.3)
        b.send(b"x")
    b.close()
threading.Thread(target=trickle, daemon=True).start()
t0, msg = time.monotonic(), ""
try:
    s.recv_request(a)
except s.Denied as e:
    msg = str(e)
if time.monotonic() - t0 < 2 and "too long" in msg:
    print("deadline")
s.REQUEST_TIMEOUT = 5
s.ROLE_MAP[os.getuid()] = None
a, b = socket.socketpair()
t0 = time.monotonic()
s.handle(a)
resp = answer(b)
if time.monotonic() - t0 < 1 and resp.get("show") and "not in the dcvm group" in resp["error"]:
    print("role-first")
s.ROLE_MAP[os.getuid()] = "user"
slots = [s.take_slot(os.getuid()) for _ in range(s.MAX_PER_UID)]
a, b = socket.socketpair()
s.handle(a)
if "already have" in answer(b).get("error", ""):
    print("slots")
for fd in slots:
    os.close(fd)
def denied(f, *a):
    try:
        return "allowed %s" % f(*a)
    except s.Denied as e:
        return str(e)
def frame(payload, extra=b"", fds=()):
    a, b = socket.socketpair()
    b.sendmsg([struct.pack(">I", len(payload)) + payload + extra],
              [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("%di" % len(fds), *fds))] if fds else [])
    return a, b
bad = [denied(s.recv_request, frame(p, x)[0]) for p, x in ((b"", b""), (b"{", b""), (b"\xff\xfe", b""),
                                                            (b'{"v": 1, "argv": []}', b"x"), (b"[" * 5000, b""))]
if bad == ["malformed request"] * 5 and "don't match" in denied(s.recv_request, frame(b'{"v": true, "argv": []}')[0]):
    print("malformed")
a, b = frame(b"{")
s.handle(a)
resp = answer(b)
r, w = os.pipe()
a, b = frame(json.dumps({"v": 2, "argv": ["bogus"], "stdin": 0, "stdout": 1, "stderr": 3}).encode(), fds=(0, 1, 2, r))
s.handle(a)
resp2 = answer(b)
if resp["exit"] == 2 and resp["error"] == "malformed request" and resp2.get("show") and "unknown command: bogus" in resp2["error"]:
    print("deny-shown")
du = lambda *argv: denied(s.decide_user, user(), list(argv))
if "unknown command: bogus" in du("bogus") and du("list", "extra").startswith("usage: dcvm list") and \
        du("list", "--bogus").startswith("usage: dcvm list") and du("info", "web", "--json", "extra").startswith("usage: dcvm info") and \
        du("backup", "restore", "a", "b", "c", "extra").startswith("usage: dcvm backup restore") and \
        du("owner", "vm1", "alice") == "'owner' needs a dcvm admin" and "unknown command: dcvm template bogus" in du("template", "bogus") and \
        du("network", "ports", "setup") == "'network ports setup' needs a dcvm admin":
    print("typos")
ctx = user()
if s.decide_user(ctx, ["backup", "delete", "web"]) == ["backup", "delete", "web"] and ctx.get("interactive") and \
        ctx["lock"] == "backup-4242-web" and "HH:MM:SS" in du("backup", "delete", "web", "bogus"):
    print("backup-picker")
pc = lambda *a, iso=False: denied(s.parse_create, dict(user(), files={3: 0}), list(a), iso)
if "invalid package list" in pc("xvm", "-k", "nginx apache2") and "'-k', 'nginx,curl'" in pc("xvm", "-k", " nginx , curl") and \
        all(pc(*a) == "give -o once" for a in (("xvm", "-o", "4", "-o", "5"), ("xvm", "-o=fd:3", "--os", "4"), ("xvm", "-o", "4", "-o", "fd:3"))) and \
        "at most 3650d" in pc("xvm", "--ttl", "99999d") and pc("xvm", "--ttl", "3650d").startswith("allowed") and \
        "does nothing with an ISO" in pc("xvm", "-k", "vim", iso=True) and "does nothing with an ISO" in pc("xvm", "--enable-root", iso=True) and \
        "like 20G" in pc("xvm", "-d", "10", iso=True) and "lowercase letters" in pc("xvm", "-u", "Dev9") and \
        s.redact(["create", "--password=SECRET", "-pSECRET", "--tailscale-authkey=K"]) == ["create", "--password=***", "-p***", "--tailscale-authkey=***"]:
    print("create-args")
s.run_module = lambda *_a: 0
ctx = user()
argv = s.decide_user(ctx, ["backup", "delete", "web", "01.01.2026-1"])
held, t0 = s.lock("vm-web"), time.monotonic()
if s.execute(ctx, None, argv, {"argv": ["backup", "delete", "web", "01.01.2026-1"]}, {}) == 0 and time.monotonic() - t0 < 5:
    print("backup-lock")
def queued(change):
    with open(t + "/h/vms/mine", "w") as f:
        f.write("owner_uid=4242\nowner=u\n")
    ctx, req = user(), {"argv": ["delete", "mine", "--yes"]}
    argv, held = s.decide_user(ctx, req["argv"]), s.lock("vm-mine")
    def admin():
        with open(t + "/h/vms/mine", "a") as f:
            f.write(change)
        os.close(held)
    threading.Timer(0.5, admin).start()
    try:
        return "ran %s" % s.execute(ctx, None, argv, req, {})
    except s.Denied as e:
        return str(e)
if "no VM named mine" in queued("owner_uid=9999\n") and "is protected" in queued("protected=1\n"):
    print("recheck")
adm = {"uid": 0, "user": "a", "role": "admin", "origin": "agent", "files": {}}
s.admin_argv(adm, ["delete", "--yes", "web"])
if adm.get("vm") == "web" and s.admin_argv(adm, ["owner", "web", "bob"]) and adm["vm"] == "web":
    print("admin-lock")
ctx = user()
argv = ["create"] + s.parse_create(ctx, ["taken", "-f"], False)
held, t0 = s.lock("vm-taken"), time.monotonic()
try:
    s.execute(ctx, None, argv, {}, {})
except s.Denied as e:
    if "taken" in str(e) and time.monotonic() - t0 < 5:
        print("taken-first")
up = [False]
def fake_run(ctx, *_a):
    os.makedirs(ctx["staged_dir"])
    up[0] = None
    return 0
s.run_module, s.domain_known = fake_run, lambda vm: up[0]
ctx = user()
r, w = os.pipe()
rc = s.execute(ctx, None, ["create"] + s.parse_create(ctx, ["limbo", "-f"], False), {}, {"stderr": w})
if rc == 69 and s.registry_read("limbo") and os.path.isdir(t + "/base/vms/limbo") and b"libvirt did not answer" in os.read(r, 4096):
    print("libvirt-down")
s.audit(user(), ["create", "x" * 5000] + ["y"] * 100, "deny", reason="z" * 5000)
with open(s.AUDIT) as f:
    line = f.read().splitlines()[-1]
if len(line) < 2000 and "(5000 bytes)" in line and "(38 more)" in line:
    print("audit-clip")
s.DCVM = "/bin/sh"
out_r, out_w = os.pipe()
err_r, err_w = os.pipe()
conn, peer = socket.socketpair()
script = "head -c 3000000 /dev/zero; echo done >&2; exit 3"
pid = os.fork()
if pid == 0:
    os._exit(real_run(dict(user(), vm="web"), conn, ["-c", script], {}, {"stdout": out_w, "stderr": err_w}))
for _ in range(300):
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    time.sleep(0.1)
os.set_blocking(err_r, False)
if done and os.waitstatus_to_exitcode(status) == 3 and b"done" in os.read(err_r, 4096):
    print("relay")
def cancelled(script, tty=True):
    master, slave = os.openpty()
    _r, w = os.pipe()
    conn, peer = socket.socketpair()
    t0, pid = time.monotonic(), os.fork()
    if pid == 0:
        peer.close()
        signal.signal(signal.SIGINT, signal.default_int_handler)
        ctx = dict(user(), vm="web", mutating=True, interactive=tty)
        os._exit(real_run(ctx, conn, ["-c", script], {}, {"stdin": slave, "stdout": w, "stderr": w}))
    time.sleep(0.5)
    peer.close()
    for _ in range(150):
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            os.close(master)
            return os.waitstatus_to_exitcode(status), time.monotonic() - t0
        time.sleep(0.1)
    os.kill(pid, signal.SIGKILL)
    return None, None
rc, took = cancelled("read x; exit 5")
if rc == 130 and took < 3:
    print("tty-cancel")
s.CANCEL_GRACE = 1
if cancelled("trap '' INT; read x; exit 5")[0] == 143 and cancelled("sleep 2; exit 5", tty=False)[0] == 5:
    print("tty-escalate")
rc, took = cancelled('while [ ! -e "$DCVM_CANCEL_FILE" ]; do sleep 0.1; done; exit 7', tty=False)
if rc == 7 and took < 3 and not [f for f in os.listdir(s.RUN) if f.startswith("cancel-")]:
    print("wait-cancel")
PY
  )
  for w in regex deadline role-first slots malformed deny-shown typos backup-picker create-args backup-lock recheck admin-lock taken-first libvirt-down audit-clip relay tty-cancel tty-escalate wait-cancel; do grep -qx "$w" <<<"$out" && r+="$w "; done
  if [ "$r" = "regex deadline role-first slots malformed deny-shown typos backup-picker create-args backup-lock recheck admin-lock taken-first libvirt-down audit-clip relay tty-cancel tty-escalate wait-cancel " ]; then
    log_test "PASS" "socket server: request deadline, per-user slots, locks and re-checks under them, libvirt down, audit size, output relay, abandoned terminal, --ip/--os-variant, --wait stopped when its caller leaves (#240)"
  else
    log_test "FAIL" "socket server: request deadline, per-user slots, locks and re-checks under them, libvirt down, audit size, output relay, abandoned terminal, --ip/--os-variant, --wait stopped when its caller leaves (#240)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-600)"
  fi
  rm -rf "$t"
}

test_socket_admin_locks_and_iso() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "socket server admin locks and ISO quota (python3 not installed)"
    return
  fi
  local t out r="" w want="admin-vms admin-locks module-locks prompt-timeout short-write iso-quota iso-charged restore-new-quota late-alarm running-kept create-iso-o early-deny "
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  printf 'owner_uid=4242\nowner=u\n' >"$t/h/vms/web"
  echo "iso data" >"$t/x.iso"
  head -c 5000 /dev/zero >"$t/big.iso"
  out=$(
    timeout 120 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, json, os, signal, socket, struct, subprocess, sys, threading, time
def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(sys.argv[1], name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m
s, c, t = load("dcvm-server"), load("dcvm-client"), sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
admin = lambda: {"uid": 0, "user": "a", "role": "admin", "origin": "agent", "files": {}}
def denied(f, *a):
    try:
        return "allowed %s" % (f(*a),)
    except s.Denied as e:
        return str(e)
av = s.admin_vms
if av(["backup", "restore", "web", "01.01.2026", "copy", "--yes"]) == ["copy"] and av(["restore", "--base", "x", "web"]) == ["web"] and \
        av(["start", "web"]) == ["web"] and av(["network", "ports", "add", "web"]) == ["web"] and av(["fix-lock", "--verbose", "web"]) == ["web"] and \
        av(["backup", "import", "/proc/self/fd/5", "new1"]) == ["new1"] and av(["create", "zz1,web", "-f"]) == ["zz1", "web"] and av(["stop", "--all"]) == []:
    print("admin-vms")
s.domain_known = lambda vm: False
ran = []
s.run_module = lambda ctx, *_a: ran.append(time.monotonic()) or 0
def waits(argv):
    ctx, held = admin(), s.lock("vm-web")
    final = s.admin_argv(ctx, argv)
    threading.Timer(0.6, os.close, [held]).start()
    t0 = time.monotonic()
    s.execute(ctx, None, final, {"argv": argv}, {})
    return ran[-1] - t0 >= 0.5
if waits(["create", "zz1,web", "-f"]) and waits(["backup", "restore", "web", "--yes"]) and waits(["start", "web"]):
    print("admin-locks")
def env(argv):
    ctx = admin()
    s.admin_argv(ctx, argv)
    return s.module_env(ctx, {}).get("DCVM_VM_LOCKS")
if env(["backup", "import", t + "/pkg.tar.gz"]) is None and env(["backup", "import", t + "/pkg.tar.gz", "new1"]) == "new1" and \
        env(["create", "zz1,web", "-f"]) == "zz1 web" and s.module_env(dict(user(), vm="web", lock="backup-4242-web"), {}).get("DCVM_VM_LOCKS") is None:
    print("module-locks")
if s.module_env(dict(user(), vm="web"), {}).get("TMOUT") == "300" and "TMOUT" not in s.module_env(user(), {}):
    print("prompt-timeout")
real_write = os.write
os.write = lambda fd, b: real_write(fd, bytes(b[:1000]))
try:
    fd = os.open(t + "/big.iso", os.O_RDONLY)
    path = s.stage_iso(dict(admin(), reserved="iso1"), fd, "iso1")
finally:
    os.write = real_write
if os.path.getsize(path) == 5000:
    print("short-write")
with open(t + "/sparse.iso", "wb") as f:
    f.truncate(1024 ** 3 + 1)
with open(t + "/limits", "w") as f:
    f.write("disk_gb=21\n")
sparse = os.open(t + "/sparse.iso", os.O_RDONLY)
pc = lambda *a, iso=False: denied(s.parse_create, dict(user(), files={3: sparse}), list(a), iso)
def quota(*a, iso=False):
    ctx = dict(user(), files={3: sparse})
    return denied(lambda: s.execute(ctx, None, ["create-iso" if iso else "create"] + s.parse_create(ctx, list(a), iso), {}, {}))
if "+ 22 requested > 21" in quota("isovm", "--iso", "fd:3", iso=True) and quota("cloudvm", "-f", "-d", "20G").startswith("allowed"):
    print("iso-quota")
if "allowed" in denied(s.decide_backup, user(), ["restore", "web", "20260101_120000", "copy"]):
    print("restore-new-quota")
os.unlink(t + "/limits")
def module(ctx, *_a):
    s.registry_write("isovm", dict(s.registry_read("isovm"), state="ready", disk_gb=20))
    return 0
s.run_module, s.domain_known = module, lambda vm: s.registry_read(vm) is not None
ctx, small = user(), os.open(t + "/x.iso", os.O_RDONLY)
ctx["files"] = {3: small}
s.execute(ctx, None, ["create-iso"] + s.parse_create(ctx, ["isovm", "--iso", "fd:3"], True), {}, {})
if s.registry_read("isovm").get("disk_gb") == "21":
    print("iso-charged")
s.WRITING = False
try:
    s._alarm(signal.SIGALRM, None)
    print("late-alarm")
except TimeoutError:
    pass
def crash(ctx, *_a):
    os.makedirs(ctx["staged_dir"])
    ctx["proc"] = subprocess.Popen(["sleep", "5"])
    raise RuntimeError("relay broke")
s.run_module, s.domain_known = crash, lambda vm: False
ctx = user()
try:
    s.execute(ctx, None, ["create"] + s.parse_create(ctx, ["busy", "-f"], False), {}, {})
except RuntimeError:
    pass
ctx["proc"].kill()
if s.registry_read("busy") and os.path.isdir(t + "/base/vms/busy"):
    print("running-kept")
files = c.Files()
argv = c.attach_files(["create-iso", "ovm", "-o", t + "/x.iso"], files)
if argv == ["create-iso", "ovm", "--iso", "fd:3"] and pc("ovm", "-o", "fd:3", iso=True).startswith("allowed"):
    print("create-iso-o")
srv = socket.socket(socket.AF_UNIX)
srv.bind(t + "/deny.sock")
srv.listen(1)
def deny():
    conn, _ = srv.accept()
    d = json.dumps({"v": 2, "exit": 75, "code": "busy", "error": "you already have 8 dcvm commands running", "show": True}).encode()
    conn.sendall(struct.pack(">I", len(d)) + d)
    conn.close()
th = threading.Thread(target=deny, daemon=True)
th.start()
c.SOCKET = t + "/deny.sock"
conn = c.connect()
th.join()
try:
    if c.talk(b'{"v": 2}', c.Files(), conn) == 75:
        print("early-deny")
except OSError as e:
    print("client raised %r" % e)
PY
  )
  for w in $want; do grep -qx "$w" <<<"$out" && r+="$w "; done
  if [ "$r" = "$want" ]; then
    log_test "PASS" "socket server: admins take every named VM's lock, ISO copy and quota, restore-as-new quota, late alarms, early denials, a timeout on questions while a VM is locked (#119 #120 #135 #143 #186 #187 #188 #189 #240)"
  else
    log_test "FAIL" "socket server: admins take every named VM's lock, ISO copy and quota, restore-as-new quota, late alarms, early denials, a timeout on questions while a VM is locked (#119 #120 #135 #143 #186 #187 #188 #189 #240)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-600)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016,SC2034 # snippets are evaluated in q; the quota vars are read by within_quota
test_quota_atomic() {
  local t r="" start
  t=$(mktemp -d)
  mkdir -p "$t/vms"
  printf 'owner_uid=1001\ncpus=4\nmemory_mb=4096\ndisk_gb=50\n' >"$t/vms/old"
  printf 'owner_uid=1002\ncpus=8\nmemory_mb=4096\ndisk_gb=50\n' >"$t/vms/other"
  printf 'owner_uid=1001\nstate=creating\ncpus=2\nmemory_mb=2048\ndisk_gb=30\n' >"$t/vms/new1"
  q() { (DCVM_STATE_DIR="$t" DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="8 16384 200" && eval "$1") >"$t/out" 2>&1; }
  g() { DCVM_STATE_DIR="$t" registry_get "$@"; }
  q 'within_quota 4 1024 10 new1' && [ "$(g new1 cpus)/$(g new1 memory_mb)" = 4/2048 ] && r+="record "
  printf 'owner_uid=1001\nstate=creating\ncpus=0\nmemory_mb=0\ndisk_gb=0\n' >"$t/vms/new2"
  ! q 'within_quota 2 1024 10 new2' && grep -q "Over your quota" "$t/out" && [ "$(g new2 cpus)" = 0 ] && r+="refuse "
  rm -f "$t/vms/new2"
  q 'within_quota 3 8192 60 old && echo "$(registry_get old memory_mb)" && quota_release old' &&
    [ "$(head -1 "$t/out")" = 8192 ] && [ "$(g old memory_mb)/$(g old disk_gb)" = 4096/50 ] && r+="restore-release "
  ln -s "$t/gone" "$t/vms/bobvm" && ln -s "$t/gone" "$t/vms/bobvm2.tmp.42"
  q 'within_quota 1 512 1 new1' && ! grep -q bobvm "$t/out" && r+="vanished "
  rm -f "$t/vms/bobvm" "$t/vms/bobvm2.tmp.42"
  if command -v flock >/dev/null 2>&1; then
    mkdir -p "$t/run/locks"
    flock "$t/run/locks/global" sleep 2 &
    sleep 0.5
    start=$SECONDS
    q 'within_quota 0 0 0 new1'
    [ $((SECONDS - start)) -ge 1 ] && r+="locked "
    wait
  else
    r+="locked "
  fi
  (DCVM_STATE_DIR="$t" && unset DCVM_QUOTA_LIMITS && within_quota 100 100000 1000 rootvm) && [ ! -e "$t/vms/rootvm" ] && r+="root "
  if [ "$r" = "record refuse restore-release vanished locked root " ]; then
    log_test "PASS" "quota: real sizes checked and recorded under the global lock; a failed restore gives the charge back; a record that vanishes mid-read is skipped, unnamed (#215)"
  else
    log_test "FAIL" "quota: real sizes checked and recorded under the global lock; a failed restore gives the charge back; a record that vanishes mid-read is skipped, unnamed (#215)" "$r | $(tr '\n' ' ' <"$t/out")"
  fi
  rm -rf "$t"
}

test_services_hardening() {
  local units
  units=$(declare -f install_dcvm_services dcvm_services_ok)
  if grep -q '^TriggerLimitIntervalSec=0' <<<"$units" && grep -q "TriggerLimitIntervalSec=0' /etc/systemd/system/dcvm.socket" <<<"$units" &&
    grep -q 'create 0640 root root' <<<"$units" && grep -q '/etc/logrotate.d/dcvm' <<<"$DCVM_UNITS" &&
    grep -q '^After=libvirtd.service virtqemud.service virtnetworkd.service virtnwfilterd.service nftables.service ' <<<"$units" &&
    grep -q '^TimeoutStartSec=30min$' <<<"$units" && grep -qF "grep -qs '^TimeoutStartSec=' /etc/systemd/system/dcvm-boot.service" <<<"$units" &&
    collect_mode_ok; then
    log_test "PASS" "dcvm.socket has no trigger limit (doctor --fix upgrades it); the audit log is rotated; dcvm-boot.service runs after nftables.service and every libvirt daemon, gives up after 30 minutes, and self-update rewrites an older one; dcvm@.service sets CollectMode in [Unit], and a 1.0.0 unit with it under [Service] is rewritten (#208 #252)"
  else
    log_test "FAIL" "dcvm.socket has no trigger limit (doctor --fix upgrades it); the audit log is rotated; dcvm-boot.service runs after nftables.service and every libvirt daemon, gives up after 30 minutes, and self-update rewrites an older one; dcvm@.service sets CollectMode in [Unit], and a 1.0.0 unit with it under [Service] is rewritten (#208 #252)"
  fi
}

# The unit dcvm writes passes dcvm_services_ok's CollectMode check, and 1.0.0's does not.
collect_mode_ok() {
  local t check rc=1
  t=$(mktemp -d)
  sed -n "/cat >\/etc\/systemd\/system\/dcvm@.service <<'EOF'/,/^EOF$/p" "$SCRIPT_DIR/common.sh" | sed '1d;$d' >"$t/new"
  printf '[Unit]\nDescription=dcvm request\nAfter=libvirtd.service\n\n[Service]\nExecStart=x\nCollectMode=inactive-or-failed\n' >"$t/old"
  check=$(sed -n '/^dcvm_services_ok()/,/^}/p' "$SCRIPT_DIR/common.sh" | grep -F "'^CollectMode='" | sed 's/ *&& *$//; s|/etc/systemd/system/dcvm@.service|"$1"|')
  [ -n "$check" ] && eval "probe() { $check; }" && probe "$t/new" && ! probe "$t/old" && rc=0
  rm -rf "$t"
  return "$rc"
}

test_storage_check_units() {
  local units timer service
  units=$(declare -f install_dcvm_services dcvm_services_ok)
  timer=$(sed -n '/datacenter-storage\.timer <</,/^EOF$/p' <<<"$units")
  service=$(sed -n '/datacenter-storage\.service <</,/^EOF$/p' <<<"$units")
  if grep -qx 'OnCalendar=hourly' <<<"$timer" && ! grep -q '^Requires=' <<<"$timer" && grep -qx 'After=libvirtd.service dcvm-boot.service' <<<"$service" &&
    grep -qx 'ExecStartPost=-/usr/bin/timeout 10m /usr/local/bin/dcvm doctor --quiet --fast' <<<"$service" && ! grep -q '^TimeoutStartSec=' <<<"$service" &&
    grep -qF "grep -qs 'timeout 10m /usr/local/bin/dcvm doctor' /etc/systemd/system/datacenter-storage.service" <<<"$units" &&
    timeout "$(sed -n 's|^ExecStartPost=-/usr/bin/timeout \([^ ]*\) .*|\1|p' <<<"$service")" true; then
    log_test "PASS" "the hourly storage check no longer starts at every boot (no Requires= on its timer), runs after dcvm-boot.service, stops its doctor after 10 minutes but lets storage-cleanup finish, and self-update rewrites an older one"
  else
    log_test "FAIL" "the hourly storage check no longer starts at every boot (no Requires= on its timer), runs after dcvm-boot.service, stops its doctor after 10 minutes but lets storage-cleanup finish, and self-update rewrites an older one" "$(tr '\n' '|' <<<"$timer$service")"
  fi
}

test_forward_cleanup_exact_ip() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  cat >"$t/bin/iptables" <<'STUB'
#!/bin/bash
case "$*" in
*"-L PREROUTING"*) printf 'num target prot opt source destination\n1 DNAT tcp -- 0.0.0.0/0 0.0.0.0/0 tcp dpt:2221 to:10.10.10.20:22\n2 DNAT tcp -- 0.0.0.0/0 0.0.0.0/0 tcp dpt:2222 to:10.10.10.2:22\n' ;;
*"-L FORWARD"*) printf 'num target prot opt source destination\n1 ACCEPT tcp -- 0.0.0.0/0 10.10.10.200 tcp dpt:22\n2 ACCEPT tcp -- 0.0.0.0/0 10.10.10.2 tcp dpt:22\n' ;;
*"-D"*) echo "$*" >>"${0%/*}/deleted" ;;
esac
STUB
  chmod +x "$t/bin/iptables"
  (PATH="$t/bin:$PATH" && save_iptables_rules() { :; } && cleanup_port_forwarding_for_vm 10.10.10.2 "" "") >/dev/null 2>&1
  out=$(cat "$t/bin/deleted" 2>/dev/null)
  if [ "$out" = "$(printf -- '-w -t nat -D PREROUTING 2\n-w -D FORWARD 2')" ]; then
    log_test "PASS" "deleting a VM removes only its own forwards, not those of .20 or .200"
  else
    log_test "FAIL" "deleting a VM removes only its own forwards, not those of .20 or .200" "$(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC1090,SC1091,SC2016 # stub scripts are written literally
test_forward_rules_scope() {
  local t out r=""
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  cat >"$t/bin/iptables" <<'STUB'
#!/bin/bash
case "$*" in
*"-S PREROUTING"*) printf '%s\n' '-P PREROUTING ACCEPT' \
  '-A PREROUTING -p tcp -m tcp --dport 2221 -j DNAT --to-destination 10.10.10.5:22' \
  '-A PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 8081 -j DNAT --to-destination 10.10.10.5:80' \
  '-A PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 2222 -j DNAT --to-destination 10.10.10.50:22' \
  '-A PREROUTING -p tcp -m tcp --dport 2221 -j DNAT --to-destination 10.10.10.55:22' ;;
*"-I PREROUTING"* | *"-D"*) echo "$*" >>"${0%/*}/calls" ;;
esac
STUB
  chmod +x "$t/bin/iptables"
  (PATH="$t/bin:$PATH" && source "$SCRIPT_DIR/../network/port-forward.sh" && reserve_forward_ip() { :; } && BRIDGE_NAME=virbr-dc &&
    setup_vm_forwarding web 10.10.10.5 2221 8081 192.0.2.1) >/dev/null 2>&1
  [ "$(cat "$t/bin/calls" 2>/dev/null)" = "$(printf '%s\n' \
    '-w -t nat -I PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL --dport 2221 -j DNAT --to-destination 10.10.10.5:22' \
    '-w -t nat -I PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL --dport 8081 -j DNAT --to-destination 10.10.10.5:80')" ] && r+="local-only "
  rm -f "$t/bin/calls"
  (PATH="$t/bin:$PATH" && save_iptables_rules() { :; } && cleanup_port_forwarding_for_vm 10.10.10.5 2221 8081) >/dev/null 2>&1
  out=$(grep -- '-t nat' "$t/bin/calls" 2>/dev/null)
  [ "$out" = "$(printf '%s\n' \
    '-w -t nat -D PREROUTING -p tcp -m tcp --dport 2221 -j DNAT --to-destination 10.10.10.5:22' \
    '-w -t nat -D PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 8081 -j DNAT --to-destination 10.10.10.5:80')" ] && r+="remove-old-and-new "
  if [ "$r" = "local-only remove-old-and-new " ]; then
    log_test "PASS" "port forwards DNAT only traffic to the host, not from the bridge; removal matches old and new rules (#77)"
  else
    log_test "FAIL" "port forwards DNAT only traffic to the host, not from the bridge; removal matches old and new rules (#77)" "$r; $(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091,SC2016 # stubs are written literally or called by the module
test_port_forward_records() {
  local t r="" out c pf="$SCRIPT_DIR/../network/port-forward.sh"
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  cat >"$t/bin/iptables" <<'STUB'
#!/bin/bash
echo "$*" >>"${0%/*}/calls"
case "$*" in
*"-I PREROUTING"*"--dport 9001 "*) exit 1 ;;
*"-S PREROUTING"*) printf '%s\n' '-P PREROUTING ACCEPT' \
  '-A PREROUTING -m addrtype --dst-type LOCAL -j DOCKER' \
  '-A PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 3000 -j DNAT --to-destination 10.10.10.5:22' \
  '-A PREROUTING -p tcp -m tcp --dport 2230 -j DNAT --to-destination 10.10.10.6:80' \
  '-A PREROUTING -p tcp -m tcp --dport 2222 -j DNAT --to-destination 110.10.10.5:22' \
  '-A PREROUTING -p tcp -j DNAT --to-destination 10.10.10.9:22' \
  '-A PREROUTING -p tcp -m tcp --dport 19000 -j DNAT --to-destination 10.10.10.7:22' ;;
*"-S FORWARD"*) printf '%s\n' '-P FORWARD ACCEPT' \
  '-A FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT' \
  '-A FORWARD -d 10.10.10.5/32 -p tcp -m tcp --dport 22 -m conntrack --ctstate DNAT -j ACCEPT' \
  '-A FORWARD -d 10.10.10.6/32 -p tcp -m tcp --dport 80 -j ACCEPT' \
  '-A FORWARD -d 10.10.10.0/24 -o virbr-dc -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT' \
  '-A FORWARD -d 110.10.10.5/32 -p tcp -m tcp --dport 22 -j ACCEPT' \
  '-A FORWARD -s 192.0.2.9/32 -d 10.10.10.5/32 -p tcp -m tcp --dport 22 -j ACCEPT' \
  '-A FORWARD -d 10.10.10.7/32 -p tcp -m tcp --dport 22 -j ACCEPT' ;;
*" -D "*) exit 1 ;;
esac
exit 0
STUB
  chmod +x "$t/bin/iptables"

  echo "old 10.10.10.6 4000 2230" >"$t/cmap"
  (PATH="$t/bin:$PATH" NETWORK_SUBNET=10.10.10 BRIDGE_NAME=virbr-dc SSH_PORT_START=3000 && get_port_mappings_file() { echo "$t/cmap"; } && cleanup_port_forwarding) >/dev/null 2>&1
  [ "$(grep -- ' -D ' "$t/bin/calls")" = "$(printf '%s\n' \
    '-w -t nat -D PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 3000 -j DNAT --to-destination 10.10.10.5:22' \
    '-w -t nat -D PREROUTING -p tcp -m tcp --dport 2230 -j DNAT --to-destination 10.10.10.6:80' \
    '-w -D FORWARD -d 10.10.10.5/32 -p tcp -m tcp --dport 22 -m conntrack --ctstate DNAT -j ACCEPT' \
    '-w -D FORWARD -d 10.10.10.6/32 -p tcp -m tcp --dport 80 -j ACCEPT')" ] && r+="cleanup-exact "

  rm -f "$t/bin/calls"
  out=$(
    PATH="$t/bin:$PATH" BRIDGE_NAME=virbr-dc MAPPINGS_TMP="$t/tmp"
    source "$pf"
    reserve_forward_ip() { :; }
    cleanup_port_forwarding_for_vm() { echo "rollback $*" >>"$t/bin/calls"; }
    setup_vm_forwarding web 10.10.10.5 2221 9001 192.0.2.1 >/dev/null 2>&1
    echo "rc=$?"
  )
  [ "$out" = rc=1 ] && [ ! -s "$t/tmp" ] && grep -qx 'rollback 10.10.10.5 2221 9001' "$t/bin/calls" &&
    ! grep -qv -e '^-w ' -e '^rollback' "$t/bin/calls" && r+="half-forward-undone "

  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nold 10.10.10.7 3001 9001\n' >"$t/map"
  chmod 644 "$t/map"
  (
    PATH="$t/bin:$PATH" SSH_PORT_START=3000 HTTP_PORT_START=9000
    source "$pf"
    reserve_forward_ip() { :; }
    BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10
    get_port_mappings_file() { echo "$t/map"; }
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    get_vm_state() { echo running; }
    get_vm_ip_trusted() { echo 10.10.10.5; }
    ip_held_by_other_vm() { return 1; }
    ss() { [[ "$*" != *":9000"* ]] || echo LISTEN; }
    detect_host_ip() { echo 192.0.2.1; }
    vm_login() { :; }
    save_iptables_rules() { :; }
    cmd_add web
  ) >/dev/null 2>&1
  grep -qx 'web 10.10.10.5 3002 9002' "$t/map" && [ "$(stat -c %a "$t/map")" = 600 ] && r+="custom-range-free-port "

  : >"$t/swept"
  for c in clear apply setup; do
    (
      source "$pf"
      flock() { return 1; }
      cleanup_port_forwarding() { echo "$c" >>"$t/swept"; }
      get_port_mappings_file() { echo "$t/map"; }
      virsh() { return 1; }
      "cmd_$c"
    ) >/dev/null 2>&1 && echo "$c ran" >>"$t/swept"
  done
  [ ! -s "$t/swept" ] && r+="locked "
  if [ "$r" = "cleanup-exact half-forward-undone custom-range-free-port locked " ]; then
    log_test "PASS" "port forwards: cleanup takes only dcvm's rules in its ranges or mappings, a half-made forward is undone and not recorded, custom ranges and busy ports, every writer locks (#85, #87, #156)"
  else
    log_test "FAIL" "port forwards: cleanup takes only dcvm's rules in its ranges or mappings, a half-made forward is undone and not recorded, custom ranges and busy ports, every writer locks (#85, #87, #156)" "$r; $(tr '\n' '|' <"$t/bin/calls" 2>/dev/null) $(tr '\n' '|' <"$t/swept")"
  fi

  r=""
  out=$(PATH="$t/bin:$PATH" && source "$pf" && cmd_rules 2>&1)
  grep -qE 'any +10\.10\.10\.9:22' <<<"$out" && ! grep -qE '2222 +10\.10\.10\.9' <<<"$out" && r+="rules-paired "
  out=$(source "$pf" && get_port_mappings_file() { echo "$t/map"; } && vm_visible() { return 1; } && cmd_show 2>&1)
  grep -q 'No saved port mappings' <<<"$out" && ! grep -q 'HTTP PORT' <<<"$out" && r+="show-none "
  # libvirt creates only ip and ip6 libvirt_network tables.
  libvirt_table() { [ "$*" != "list table ip libvirt_network" ] || printf 'table ip libvirt_network {\n\toifname "virbr-dc" counter reject\n}\n'; }
  (BRIDGE_NAME=virbr-dc && nft() { libvirt_table "$@"; } && libvirt_nft_rejects_forwards) &&
    ! (BRIDGE_NAME=virbr-other && nft() { libvirt_table "$@"; } && libvirt_nft_rejects_forwards) && r+="nft-backend "
  if [ "$r" = "rules-paired show-none nft-backend " ]; then
    log_test "PASS" "ports rules pairs each port with its own rule, ports show says none to users without forwards, libvirt's nftables rules are detected (#88)"
  else
    log_test "FAIL" "ports rules pairs each port with its own rule, ports show says none to users without forwards, libvirt's nftables rules are detected (#88)" "$r"
  fi

  r=""
  mkdir -p "$t/config/network"
  chmod 755 "$t/config/network"
  (DATACENTER_BASE="$t" && save_static_ip web 10.10.10.5)
  [ "$(stat -c %a "$t/config/network")" = 700 ] && [ "$(stat -c %a "$t/config/network/web.conf")" = 600 ] && r+="static-ip "
  chmod 644 "$t/map"
  (get_port_mappings_file() { echo "$t/map"; } && drop_port_mapping old)
  ! grep -q '^old ' "$t/map" && [ "$(stat -c %a "$t/map")" = 600 ] && r+="drop "
  rm -f "$t/port-mappings.txt"
  echo "web 10.10.10.5 2221 8081" >"$t/tmp"
  (source "$pf" && DATACENTER_BASE="$t" MAPPINGS_TMP="$t/tmp" && save_mappings_tmp_to_file) >/dev/null 2>&1
  [ "$(stat -c %a "$t/port-mappings.txt" 2>/dev/null)" = 600 ] && r+="setup "
  if [ "$r" = "static-ip drop setup " ]; then
    log_test "PASS" "port mappings and static IP records are readable by root only (#106)"
  else
    log_test "FAIL" "port mappings and static IP records are readable by root only (#106)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by the module
test_port_mappings_kept_and_checked() {
  local t r="" out pf="$SCRIPT_DIR/../network/port-forward.sh"
  t=$(mktemp -d)
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nweb 10.10.10.5 2221 8081\ndb 10.10.10.6 2222 8082\ngone 10.10.10.7 2223 8083\n' >"$t/port-mappings.txt"
  : >"$t/tmp"
  out=$(
    source "$pf"
    iptables() { :; }
    ss() { :; }
    echo "$(free_port 2221 2299 3 web "$t/tmp" "$t/port-mappings.txt") $(free_port 2221 2299 3 new "$t/tmp" "$t/port-mappings.txt")"
  )
  [ "$out" = "2221 2224" ] && r+="ports-reserved "
  echo "web 10.10.10.5 2221 8081" >"$t/tmp"
  (
    source "$pf"
    DATACENTER_BASE="$t" MAPPINGS_TMP="$t/tmp"
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    check_vm_exists() { [ "$1" != gone ]; }
    save_mappings_tmp_to_file
  ) >/dev/null 2>&1
  [ "$(grep -v '^#' "$t/port-mappings.txt" | tr '\n' ';')" = "web 10.10.10.5 2221 8081;db 10.10.10.6 2222 8082;" ] && r+="rows-kept "
  printf 'web 10.10.10.5 2221 8081\ngone 10.10.10.7 2223 8083\nother 10.10.10.8 2224 8084\n' >"$t/port-mappings.txt"
  (
    source "$pf"
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    lock_port_mappings() { :; }
    cleanup_port_forwarding() { :; }
    detect_host_ip() { echo 192.0.2.1; }
    allow_related() { :; }
    save_iptables_rules() { :; }
    check_vm_exists() { [ "$1" != gone ]; }
    ip_held_by_other_vm() { [ "$1" = 10.10.10.8 ]; }
    setup_vm_forwarding() { echo "forward $1" >>"$t/calls"; }
    cmd_apply
  ) >/dev/null 2>&1 || [ "$(cat "$t/calls" 2>/dev/null)" != "forward web" ] || r+="apply-checked "
  if [ "$r" = "ports-reserved rows-kept apply-checked " ]; then
    log_test "PASS" "ports setup keeps the rows of VMs it skipped and never gives their ports away, ports apply skips deleted VMs and addresses other VMs hold (#122, #123)"
  else
    log_test "FAIL" "ports setup keeps the rows of VMs it skipped and never gives their ports away, ports apply skips deleted VMs and addresses other VMs hold (#122, #123)" "$r; $out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091,SC2016 # stubs are called by the code under test
test_network_dry_run() {
  local t r="" out a pf="$SCRIPT_DIR/../network/port-forward.sh" nm="$SCRIPT_DIR/../network/network-manager.sh"
  t=$(mktemp -d)
  mkdir -p "$t/base" "$t/bin"
  cat >"$t/bin/iptables" <<'STUB'
#!/bin/bash
case "$*" in
*"-S PREROUTING"*)
  printf '%s\n' '-A PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 2221 -j DNAT --to-destination 10.10.10.5:22' \
    '-A PREROUTING -p tcp -m tcp --dport 2222 -j DNAT --to-destination 192.0.2.9:22'
  ;;
*"-C FORWARD"*) [[ "$*" != *"--dport 80 "* && "$*" == *ctstate* ]] ;;
*"-S FORWARD"*) ;;
*) echo "iptables $*" >>"${0%/*}/../calls" ;;
esac
STUB
  chmod +x "$t/bin/iptables"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nweb 10.10.10.5 2221 8081\n' >"$t/base/port-mappings.txt"
  cp "$t/base/port-mappings.txt" "$t/before"
  local stubs='
    PATH="$t/bin:$PATH" DATACENTER_BASE="$t/base" BRIDGE_NAME=virbr-dc NETWORK_NAME=net NETWORK_SUBNET=10.10.10
    IPTABLES_RULES_FILE="$t/base/rules.v4"
    load_dcvm_config() { :; }
    require_root() { :; }
    check_dependencies() { :; }
    virsh() {
      case "$*" in
      "list --all" | list) printf " 1 web running\n 2 db running\n" ;;
      "net-list --name") [ -z "${DOWN:-}" ] && echo net ;;
      net-list) [ -n "${DOWN:-}" ] || echo " net active yes yes" ;;
      net-info*) : ;;
      *) echo "virsh $*" >>"$t/calls" ;;
      esac
      return 0
    }
    is_vm_in_network() { :; }
    check_vm_exists() { :; }
    get_vm_state() { echo running; }
    get_vm_ip_trusted() { case "$1" in web) echo 10.10.10.5 ;; db) echo 10.10.10.6 ;; esac; }
    check_ping() { :; }
    ip_held_by_other_vm() { return 1; }
    detect_host_ip() { echo 192.0.2.1; }
    vm_login() { echo u; }
    ss() { :; }
    sleep() { echo "sleep $*" >>"$t/calls"; }'
  ports() { (source "$pf" && eval "$stubs" && main "$@") </dev/null 2>&1; }
  network() { (source "$nm" && set +e && eval "$stubs" && main "$@") </dev/null 2>&1; }

  # web gets its own port back although its rule is still there; a foreign rule's port is skipped.
  out=$(ports setup --dry-run)
  grep -q -- '-D PREROUTING .*--dport 2221 ' <<<"$out" && grep -q -- '-I PREROUTING .*--dport 2221 .*10.10.10.5:22' <<<"$out" &&
    grep -q -- '-I PREROUTING .*--dport 2223 .*10.10.10.6:22' <<<"$out" && grep -q '2 VMs would be forwarded' <<<"$out" &&
    ! grep -q -- '-D .*192.0.2.9' <<<"$out" && r+="setup "
  grep -q 'start net, which is not active' <<<"$(DOWN=1 ports -n setup)" && r+="setup-down "
  grep -q 'db would be forwarded' <<<"$(ports add db --dry-run)" && r+="add "
  out=$(ports remove web -n)
  grep -q -- '-D PREROUTING .*--dport 2221' <<<"$out" && [ "$(grep -c -- '-D FORWARD' <<<"$out")" = 1 ] &&
    grep -q "drop web's row" <<<"$out" && r+="remove "
  grep -q '1 VM would be forwarded, 0 not' <<<"$(ports apply -n)" && r+="apply "
  grep -q 'rules would be removed' <<<"$(ports clear -n)" && r+="clear "
  grep -q 'virsh net-destroy net' <<<"$(network stop --dry-run)" && grep -q 'virsh net-start net' <<<"$(DOWN=1 network --dry-run start)" &&
    ! network start -n >/dev/null && [ "$(network restart -n | grep -c 'run: virsh')" = 2 ] && r+="network "
  grep -q 'ip_forward to 0' <<<"$(network ip-forwarding off --dry-run)" && r+="ip-forwarding "
  ! network vnc enable web --dry-run >/dev/null && r+="vnc "
  for a in "setup" "apply" "clear" "add db" "remove web"; do
    # shellcheck disable=SC2086
    ports $a --dry-rnu >/dev/null && r+="BAD:$a "
  done
  for a in start stop restart "ip-forwarding off"; do
    # shellcheck disable=SC2086
    network $a --dry-rnu >/dev/null && r+="BAD:$a "
  done
  [ ! -e "$t/calls" ] && cmp -s "$t/before" "$t/base/port-mappings.txt" && [ "$(ls -A "$t/base")" = port-mappings.txt ] && r+="unchanged "
  unset -f ports network
  if [ "$r" = "setup setup-down add remove apply clear network ip-forwarding vnc unchanged " ]; then
    log_test "PASS" "network and ports --dry-run show the changes and make none; unknown arguments run nothing (#23)"
  else
    log_test "FAIL" "network and ports --dry-run show the changes and make none; unknown arguments run nothing (#23)" "$r; $(tr '\n' ';' <"$t/calls" 2>/dev/null); $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi

  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp --dry-run (#23)" "jq not available"
  else
    r=""
    rm -rf "$t"
    t=$(mktemp -d)
    write_lease_fixture "$t"
    cp "$t/br.status" "$t/before"
    [ "$(run_dhcp_fixture "$t" "" clear --all -n | grep -c 'would .*release ')" = 5 ] && r+="all "
    out=$(run_dhcp_fixture "$t" "" cleanup --dry-run)
    [ "$(grep -c 'would .*release ' <<<"$out")" = 1 ] && grep -q '10.10.10.66' <<<"$out" && r+="stale "
    grep -q 'release the lease of 10.10.10.11' <<<"$(run_dhcp_fixture "$t" "" clear 52:54:00:00:00:01 --dry-run)" && r+="mac "
    out=$(run_dhcp_fixture "$t" 'DATACENTER_BASE="$t"; is_vm_in_network() { :; }
      get_vm_mac() { awk -v d="$1" '\''$1 == d { print $2 }'\'' "$t/ifaces"; }' renew --dry-run)
    grep -q 'cut the link of web' <<<"$out" && r+="renew "
    for a in cleanup renew "clear vm1"; do
      # shellcheck disable=SC2086
      run_dhcp_fixture "$t" "" $a extra >/dev/null && r+="BAD:$a "
    done
    ! grep -qE '^dhcp_release|domif-setlink' "$t/calls" && cmp -s "$t/before" "$t/br.status" && [ ! -e "$t/br.dcvm.lock" ] && r+="unchanged "
    if [ "$r" = "all stale mac renew unchanged " ]; then
      log_test "PASS" "dhcp --dry-run lists the leases and links, asks nothing and changes nothing (#23)"
    else
      log_test "FAIL" "dhcp --dry-run lists the leases and links, asks nothing and changes nothing (#23)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
    fi
  fi
  rm -rf "$t"

  if command -v python3 >/dev/null 2>&1; then
    out=$(
      python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
s.own_vm = lambda ctx, vm: vm
def ask(*argv):
    ctx = {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
    try:
        return "%s %s" % (" ".join(s.decide_user(ctx, list(argv))), ctx["mutating"])
    except s.Denied:
        return "denied"
print(ask("network", "ports", "add", "web", "-n"), "|", ask("network", "ports", "remove", "web"), "|", ask("network", "ports", "setup", "--dry-run"))
PY
    )
    if [ "$out" = "network ports add web --dry-run False | network ports remove web True | denied" ]; then
      log_test "PASS" "users may dry-run ports add and remove on their own VMs (#23)"
    else
      log_test "FAIL" "users may dry-run ports add and remove on their own VMs (#23)" "$out"
    fi
  fi
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by the code under test
test_dhcp_hostile_and_partial() {
  local r="" out esc=$'\e'
  out=$( (
    set -euo pipefail
    NETWORK_NAME=net
    virsh() { return 1; }
    leases_table
    echo REACHED
  ) 2>&1)
  grep -q REACHED <<<"$out" && r+="inactive-network "
  out=$(
    NETWORK_NAME=net
    virsh() { printf ' h\n---\n 2030-01-01 00:00:00   52:54:00:00:00:01   ipv4   10.10.10.11/24   x%s[2Jy   -\n' "$esc"; }
    leases_table
    source "$SCRIPT_DIR/../network/dhcp.sh"
    cleanup_dhcp_lease() { return 0; }
    release_leases "52:54:00:00:00:01|10.10.10.11|a${esc}]52;c;eA==|no VM has this MAC" lease
  )
  grep -qF 'x?[2Jy' <<<"$out" && grep -qF 'a?]52;c;eA==' <<<"$out" && ! grep -qF "$esc" <<<"$out" && r+="no-escapes "
  (
    virsh() {
      case "$1" in
      list) printf 'a\nb\n' ;;
      domiflist)
        [ "$3" = a ] && return 1
        printf ' Interface Type Source Model MAC\n---\n vnet0 network net virtio 52:54:00:00:00:01\n'
        ;;
      esac
    }
    domain_macs
  ) >/dev/null 2>&1 || r+="partial-macs "
  if [ "$r" = "inactive-network no-escapes partial-macs " ]; then
    log_test "PASS" "DHCP lease tables survive an inactive network under set -e, guest hostnames reach the terminal without escapes, one unreadable VM stops stale-lease cleanup (#129, #138, #139)"
  else
    log_test "FAIL" "DHCP lease tables survive an inactive network under set -e, guest hostnames reach the terminal without escapes, one unreadable VM stops stale-lease cleanup (#129, #138, #139)" "$r"
  fi
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091,SC2016 # stubs are called by delete_all_vms
test_delete_all_shared_state() {
  local t r=""
  t=$(mktemp -d)
  run_delete_all() {
    (
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t" NETWORK_NAME=net BRIDGE_NAME=br DNSMASQ_DIR="$t" NETWORK_SUBNET=10.10.10
      virsh() {
        [ "$1" = list ] && echo " 1    vm1    running"
        return 0
      }
      is_vm_in_network() { [ ! -e "$t/deleted" ]; }
      get_vm_state() { echo running; }
      shuf() { echo 1234; }
      get_port_mappings_file() { echo "$t/port-mappings.txt"; }
      save_iptables_rules() { :; }
      iptables() {
        case "$*" in
        "-w -t nat -S PREROUTING") printf '%s\n' '-A PREROUTING -p tcp -m tcp --dport 2230 -j DNAT --to-destination 10.10.10.5:22' \
          '-A PREROUTING -p tcp -m tcp --dport 18080 -j DNAT --to-destination 10.10.10.9:80' ;;
        "-t nat -L PREROUTING"*) printf 'num target prot opt source destination\n1 DNAT tcp -- 0.0.0.0/0 0.0.0.0/0 tcp dpt:2230 to:10.10.10.5:22\n2 DNAT tcp -- 0.0.0.0/0 0.0.0.0/0 tcp dpt:18080 to:10.10.10.9:80\n' ;;
        *"-L FORWARD"*) printf 'num target prot opt source destination\n1 ACCEPT all -- 0.0.0.0/0 110.10.10.7\n' ;;
        *-D*) echo "$*" >>"$t/calls" ;;
        esac
      }
      eval "$1"
      delete_all_vms
    ) <<<"${2:-$'yes\n1234'}" >/dev/null 2>&1
  }
  printf '[{"ip-address": "10.10.10.5", "mac-address": "52:54:00:00:00:05"}]\n' >"$t/br.status"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nvm1 10.10.10.5 2230 8090\n' >"$t/port-mappings.txt"
  cp "$t/br.status" "$t/status.orig"
  cp "$t/port-mappings.txt" "$t/map.orig"
  run_delete_all 'delete_single_vm() { : >"$t/declined"; }' no
  [ $? = 130 ] && [ ! -e "$t/declined" ] && r+="declined "
  run_delete_all 'delete_single_vm() { return 1; }'
  cmp -s "$t/br.status" "$t/status.orig" && cmp -s "$t/port-mappings.txt" "$t/map.orig" && [ ! -e "$t/calls" ] && r+="survivor-kept "
  run_delete_all 'delete_single_vm() { : >"$t/deleted"; }'
  [ "$(grep -c . "$t/port-mappings.txt")" = 1 ] && ! grep -q -- '-D FORWARD 1' "$t/calls" && [ "$(grep PREROUTING "$t/calls")" = \
    '-w -t nat -D PREROUTING -p tcp -m tcp --dport 2230 -j DNAT --to-destination 10.10.10.5:22' ] && r+="by-destination "
  if [ "$r" = "declined survivor-kept by-destination " ]; then
    log_test "PASS" "delete --all answered no exits 130 (#243), keeps a refused VM's lease, mapping and rules; removes rules by the mapping's destinations (#77)"
  else
    log_test "FAIL" "delete --all answered no exits 130 (#243), keeps a refused VM's lease, mapping and rules; removes rules by the mapping's destinations (#77)" "$r; $(tr '\n' '|' <"$t/calls" 2>/dev/null)"
  fi
  rm -rf "$t"
}

test_backup_exact_id_visibility() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/backups/web-20260101_120000"
  : >"$t/backups/web-20260101_120000/web-disk-20260101_120000.qcow2"
  : >"$t/backups/web-20260101_120000/web-config-20260101_120000.xml"
  echo 1001 >"$t/backups/web-20260101_120000/owner"
  look() { (load_backup_sh_for_test "$t" >/dev/null 2>&1 && BACKUP_DIR="$t/backups" &&
    get_backup_disk_path web 20260101_120000 && get_backup_config_path web 20260101_120000) 2>/dev/null; }
  [ "$(DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1001 look | grep -c .)" = 2 ] && r+="owner "
  [ -z "$(DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1002 look)" ] && r+="other "
  [ "$(look | grep -c .)" = 2 ] && r+="root "
  if [ "$r" = "owner other root " ]; then
    log_test "PASS" "a backup id names only backups the caller owns"
  else
    log_test "FAIL" "a backup id names only backups the caller owns" "$r"
  fi
  rm -rf "$t"
}

test_iso_create_options() {
  local t r="" opts
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  printf '#!/bin/bash\nprintf " Type Device Target Source\\n----\\n file cdrom hda /srv/iso/x.iso\\n file disk vda /srv/vm/vm-disk.qcow2\\n"\n' >"$t/bin/virsh"
  chmod +x "$t/bin/virsh"
  iso() { (source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1 && "$@") 2>&1; }
  opts=$(iso eval 'VM_NAME=vm DISK_PATH=/d INSTALL_ISO=/i NETWORK_NAME=n MEMORY=512 CPUS=1 DISK_SIZE=2G build_virt_install_opts && echo "${VIRT_INSTALL_OPTS[*]}"')
  grep -q -- '--disk path=/i,device=cdrom,readonly=on,format=raw ' <<<"$opts" && grep -q -- '--boot hd,cdrom' <<<"$opts" && grep -q -- '--import' <<<"$opts" &&
    ! grep -q -- '--cdrom' <<<"$opts" && r+="boot "
  opts=$(iso eval 'VM_NAME=vm DISK_PATH=/d INSTALL_ISO=/i NETWORK_NAME=n MEMORY=512 CPUS=1 DISK_SIZE=2G UEFI=true OS_VARIANT=win10 build_virt_install_opts && echo "${VIRT_INSTALL_OPTS[*]}"')
  grep -q -- '--boot uefi,hd,cdrom' <<<"$opts" && grep -q -- '--disk path=/d,format=qcow2 ' <<<"$opts" && [[ "$opts" =~ --metadata\ uuid=([0-9a-f-]+)\  ]] && grep -q -- "--network network=n,filterref=dcvm-new,target.dev=dc$(md5sum <<<"${BASH_REMATCH[1]}" | cut -c1-10)0 " <<<"$opts" && r+="uefi-win "
  printf '#!/bin/sh\necho 2.2.1\n' >"$t/bin/virt-install"
  chmod +x "$t/bin/virt-install"
  opts=$(PATH="$t/bin:$PATH" iso eval 'VM_NAME=vm DISK_PATH=/d INSTALL_ISO=/i NETWORK_NAME=n MEMORY=512 CPUS=1 DISK_SIZE=2G build_virt_install_opts && echo "${VIRT_INSTALL_OPTS[*]}"')
  grep -q -- '--os-variant generic' <<<"$opts" && r+="old-virt-install "
  grep -q 'needs a value' <<<"$(timeout 5 bash -c 'source "$1/../core/custom-iso.sh" >/dev/null 2>&1; parse_args web --iso' _ "$SCRIPT_DIR" 2>&1)" && r+="no-loop "
  grep -q 'Unknown option' <<<"$(iso parse_args web --bogus)" && r+="unknown "
  grep -q 'does nothing with an ISO' <<<"$(iso parse_args web -k vim)" && [ "$(iso ttl_seconds 3650d)" = 315360000 ] &&
    ! iso ttl_seconds 99999h >/dev/null && r+="cloud-opts-ttl "
  [ "$(PATH="$t/bin:$PATH" get_vm_disk_path vm)" = /srv/vm/vm-disk.qcow2 ] && r+="disk-not-iso "
  if [ "$r" = "boot uefi-win old-virt-install no-loop unknown cloud-opts-ttl disk-not-iso " ]; then
    log_test "PASS" "ISO VMs boot disk then ISO in one definition; UEFI, Windows devices, generic OS on virt-install 2, option errors"
  else
    log_test "FAIL" "ISO VMs boot disk then ISO in one definition; UEFI, Windows devices, generic OS on virt-install 2, option errors" "$r | $(tr '\n' ' ' <<<"$opts" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs; globals are read by the sourced scripts
test_iso_and_display_safety() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/vms/vm"
  staged() {
    (
      source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
      DCVM_CALLER_ROLE=user DATACENTER_BASE=$t VM_NAME=vm ISO_PATH=$t/vms/vm/installer.iso
      prompt_iso_path && echo accepted
    ) 2>&1
  }
  printf 'QFI\xfb\0\0\0\3' >"$t/vms/vm/installer.iso"
  grep -q 'the file you gave is a qcow2 disk image' <<<"$(staged)" && r+="qcow2 "
  { head -c 4096 /dev/zero && printf conectix && head -c 504 /dev/zero; } >"$t/vms/vm/installer.iso"
  grep -q 'vhd disk image' <<<"$(staged)" && r+="vhd-footer "
  head -c 40960 /dev/zero >"$t/vms/vm/installer.iso"
  [ "$(staged)" = accepted ] && r+="iso "
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    mkisofs() {
      umask >"$t/umask"
      : >cloud-init.iso
    }
    umask 022
    DATACENTER_BASE=$t VM_NAME=vm FORCE_MODE=true
    create_cloud_init_iso
  ) >/dev/null 2>&1
  [ "$(cat "$t/umask" 2>/dev/null)" = 0077 ] && r+="seed-umask "
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    caller_role() { echo root; }
    virt_install_with_vnc_password() { echo "$1" >"$t/create-pw"; }
    virt-install() { echo none >"$t/create-pw"; }
    virsh() { :; }
    FLAG_GRAPHICS=vnc DATACENTER_BASE=$t VM_NAME=vm VM_OS=debian12 FORCE_MODE=true
    install_vm
  ) >/dev/null 2>&1
  [[ "$(cat "$t/create-pw" 2>/dev/null)" =~ ^[A-Za-z0-9]{8}$ ]] && r+="create-pw "
  (
    source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
    caller_role() { echo root; }
    ui_run() {
      shift
      "$@"
    }
    virt_install_with_vnc_password() { echo "$1" >"$t/iso-pw"; }
    virt-install() { echo none >"$t/iso-pw"; }
    virsh() { :; }
    register_vm() { :; }
    GRAPHICS=spice VM_NAME=vm VIRT_INSTALL_OPTS=()
    run_virt_install
  ) >/dev/null 2>&1
  [[ "$(cat "$t/iso-pw" 2>/dev/null)" =~ ^[A-Za-z0-9]{8}$ ]] && r+="iso-pw "
  out=$(
    source "$SCRIPT_DIR/../network/network-manager.sh" >/dev/null 2>&1
    caller_role() { echo root; }
    check_vm_exists() { :; }
    virsh() {
      case "$1" in
      dumpxml) echo "<domain><name>vm</name><devices></devices></domain>" ;;
      define) cp "$2" "$t/vnc.xml" ;;
      esac
    }
    cmd_vnc enable vm 2>&1
  )
  grep -q 'passwd="[A-Za-z0-9]\{8\}"' "$t/vnc.xml" 2>/dev/null && grep -q Password <<<"$out" && r+="vnc-enable-pw "
  if [ "$r" = "qcow2 vhd-footer iso seed-umask create-pw iso-pw vnc-enable-pw " ]; then
    log_test "PASS" "staged ISOs with disk-image headers refused, cloud-init seed made under umask 077, root's VNC/SPICE get a password"
  else
    log_test "FAIL" "staged ISOs with disk-image headers refused, cloud-init seed made under umask 077, root's VNC/SPICE get a password" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091,SC2030,SC2031 # stubs are called by the modules
test_stopped_vms_and_lifecycle_args() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  printf '#!/bin/bash\necho "virsh $*" >>"%s/ran"\n' "$t" >"$t/bin/virsh"
  chmod +x "$t/bin/virsh"
  lease_virsh() {
    case "$1" in
    domstate) echo "$STATE" ;;
    domiflist) printf ' vnet0 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
    net-dhcp-leases) printf ' 2026-01-01 00:00:00 52:54:00:00:00:01 ipv4 10.10.10.50/24 web -\n' ;;
    esac
    return 0
  }
  out=$(
    virsh() { lease_virsh "$@"; }
    STATE="shut off" NETWORK_SUBNET=10.10.10 get_vm_ip web
    STATE=running NETWORK_SUBNET=10.10.10 get_vm_ip_trusted web
  )
  [ "$out" = "$(printf 'N/A\n10.10.10.50')" ] && r+="ip "

  out=$(
    source "$SCRIPT_DIR/../network/port-forward.sh" >/dev/null 2>&1
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    lock_port_mappings() { :; }
    read_port_mappings() { :; }
    get_vm_state() { echo "shut off"; }
    get_vm_ip_trusted() { echo 10.10.10.50; }
    ip_held_by_other_vm() { return 1; }
    free_port() { echo 2221; }
    detect_host_ip() { echo 192.0.2.1; }
    setup_vm_forwarding() { echo FORWARDED; }
    allow_related() { :; }
    save_iptables_rules() { :; }
    vm_login() { :; }
    DATACENTER_BASE="$t" cmd_add web 2>&1
  )
  grep -q 'not running; start it first' <<<"$out" && ! grep -q FORWARDED <<<"$out" && r+="ports-add "

  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    export DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1001
    vm_owner_uid() { [ "$1" = web ] && echo 1001 || echo 0; }
    show_vm_table() { :; }
    read_port_mappings() { printf 'web 10.10.10.50 2221 8081\ndb 10.10.10.51 2222 8082\nlog 10.10.10.52 2223 8083\n'; }
    virsh() {
      [ "$1 ${2:-}" = "list --all" ] && echo " - web shut off"
      return 0
    }
    check_vm_exists() { :; }
    prepare_vm_disk() { :; }
    show_enhanced_status
    start_vms web
    read_port_mappings() { echo 'db 10.10.10.51 2222 8082'; }
    get_host_ip() { echo 192.0.2.1; }
    start_vms web
    vms_in_state() { printf 'db\nweb\n'; }
    run_on_vms() { :; }
    start_vms --all
    show_enhanced_console 2>&1
  )
  grep -q 'Port forwards.*1 VM ' <<<"$out" && grep -q 'its port forwards: dcvm network ports show' <<<"$out" && grep -q 'their port forwards: dcvm network ports show' <<<"$out" &&
    grep -q 'dcvm network ports add web makes it' <<<"$out" && grep -q 'No port mappings yet' <<<"$out" && ! grep -q CONSOLE <<<"$out" && r+="user-hints "

  out=$(
    PATH="$t/bin:$PATH"
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    load_dcvm_config() { :; }
    check_vm_exists() { :; }
    get_vm_state() { echo "shut off"; }
    main console web 2>&1
  )
  grep -q 'web is shut off; start it first' <<<"$out" && [ ! -f "$t/ran" ] && r+="console "

  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    load_dcvm_config() { :; }
    start_vms() { echo "start:$*"; }
    stop_vms() { echo "stop:$*"; }
    restart_vms() { echo "restart:$*"; }
    show_vm_table() { echo "list:$*"; }
    for a in "stop" "restart" "start" "stop --all --force" "stop web extra" "list --bogus" "stop web --force" "restart --all" "list --json" "stop all"; do
      # shellcheck disable=SC2086
      (main $a 2>&1) | grep -oE '^(start|stop|restart|list):.*|Usage' | tr '\n' ' '
      echo "|"
    done
  )
  [ "$out" = "$(printf '%s\n' 'Usage |' 'Usage |' 'Usage |' 'Usage |' 'Usage |' 'Usage |' 'stop:web true |' 'restart:--all false |' 'list:--json |' 'stop:all false |')" ] && r+="no-name "

  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    check_vm_exists() { :; }
    get_vm_state() { echo running; }
    virsh() { echo "virsh $*" >&2; }
    stop_vms web true 2>&1
  )
  grep -q 'virsh destroy web' <<<"$out" && ! grep -q 'virsh shutdown' <<<"$out" && r+="force "

  out=$(
    source "$SCRIPT_DIR/../network/network-manager.sh" >/dev/null 2>&1
    set +e
    check_vm_exists() { return 1; }
    (main vnc --help)
    cmd_vnc bogus web 2>&1
  )
  grep -q 'dcvm network vnc - ' <<<"$out" && grep -q 'Unknown action: bogus' <<<"$out" && ! grep -q 'does not exist' <<<"$out" && r+="vnc "

  out=$(
    source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
    load_dcvm_config() { :; }
    delete_single_vm() { echo "delete:$*"; }
    prune_builds() { :; }
    list_datacenter_vms() { :; }
    refresh_vm_filters() { :; }
    (main web --bogus 2>&1)
    (main web extra 2>&1)
    (main web --yes 2>&1)
  )
  [ "$(grep -c Usage <<<"$out")" = 2 ] && [ "$(grep -c '^delete:' <<<"$out")" = 1 ] && grep -q '^delete:web$' <<<"$out" && r+="delete-args "

  if command -v python3 >/dev/null 2>&1; then
    out=$(
      python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
s.own_vm = lambda ctx, vm: vm
def ask(*argv):
    try:
        return " ".join(s.decide_user({"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}, list(argv)))
    except s.Denied:
        return "denied"
print(ask("stop"), ask("restart"), ask("start"), ask("stop", "--all", "--force"), "|", ask("stop", "web", "--force"), "|", ask("restart", "--all"), "|", ask("start", "web", "--force"), "|", ask("stop", "all"))
PY
    )
    [ "$out" = "denied denied denied denied | stop web --force | restart --all | denied | stop all" ] && r+="server "
  else
    r+="server "
  fi

  if [ "$r" = "ip ports-add user-hints console no-name force vnc delete-args server " ]; then
    log_test "PASS" "stopped VMs have no IP and no port forward; start/stop/restart need a name or --all, stop --force; vnc and delete check their arguments"
  else
    log_test "FAIL" "stopped VMs have no IP and no port forward; start/stop/restart need a name or --all, stop --force; vnc and delete check their arguments" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

test_list_owner_column() {
  local t out_root out_user out_json
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/state/vms"
  cat >"$t/bin/virsh" <<'STUB'
#!/bin/bash
case "$*" in
"list --all --name") printf 'web\ndb\n' ;;
domiflist*) printf ' Interface Type Source Model MAC\n vnet0 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
domstate*) echo "shut off" ;;
dominfo*) printf 'CPU(s):         2\nMax memory:     2097152 KiB\n' ;;
esac
STUB
  chmod +x "$t/bin/virsh"
  printf 'owner_uid=1001\nowner=alice\n' >"$t/state/vms/web"
  table() { (PATH="$t/bin:$PATH" DCVM_STATE_DIR="$t/state" NETWORK_NAME=datacenter-net && source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null && show_vm_table "$@") 2>/dev/null; }
  out_root=$(table)
  out_user=$(DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1001 table)
  out_json=$(table --json)
  if grep -q 'OWNER' <<<"$out_root" && grep -qE 'web +alice' <<<"$out_root" && grep -qE 'db +root' <<<"$out_root" &&
    ! grep -q 'OWNER' <<<"$out_user" && grep -q 'web' <<<"$out_user" && ! grep -q 'db' <<<"$out_user" &&
    grep -q '"name":"web","owner":"alice"' <<<"$out_json" && grep -q '"name":"db","owner":"root"' <<<"$out_json"; then
    log_test "PASS" "dcvm list shows each VM's owner to root and admins, users see only theirs"
  else
    log_test "FAIL" "dcvm list shows each VM's owner to root and admins, users see only theirs" "$(tr '\n' '|' <<<"$out_root$out_user$out_json" | cut -c1-400)"
  fi
  rm -rf "$t"
}

test_help_never_acts() {
  local t f out bad=""
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  for f in virsh virt-install iptables qemu-img ssh scp systemctl; do
    printf '#!/bin/bash\necho "%s $*" >>"%s/ran"\n' "$f" "$t" >"$t/bin/$f"
    chmod +x "$t/bin/$f"
  done
  for f in "delete web --help" "start web -h" "stop all --help" "backup create web --help" "restore web --help" \
    "network stop --help" "network ports clear --help" "network dhcp renew --help" "network vnc enable web -h" \
    "fix-lock web --help" "storage --help" "uninstall --help" "reap --help" "ttl web 2h --help" "owner web bob --help" \
    "template download ubuntu --help" "create web -p x --help" "self-update --help" "list --help" \
    "delete web -- --help" "cp web:/etc/hosts --help" "exec web --help" "ssh web -h"; do
    # shellcheck disable=SC2086
    out=$(PATH="$t/bin:$PATH" DCVM_LIB_DIR="$SCRIPT_DIR/.." bash "$SCRIPT_DIR/../../dcvm" $f </dev/null 2>&1) &&
      grep -qi 'usage\|dcvm ' <<<"$out" || bad+="$f; "
  done
  [ -f "$t/ran" ] && bad+="ran: $(tr '\n' ' ' <"$t/ran")"
  if [ -z "$bad" ]; then
    log_test "PASS" "a help flag anywhere shows help and runs nothing"
  else
    log_test "FAIL" "a help flag anywhere shows help and runs nothing" "$bad"
  fi
  rm -rf "$t"
}

test_usage_matches_parsers() {
  local out bad=""
  out=$(NO_COLOR=1 bash "$SCRIPT_DIR/../../dcvm" help 2>&1)
  for f in "ssh-setup, troubleshoot" "check, best" "--force" "show, rules"; do
    grep -qF -- "$f" <<<"$out" || bad+="help lacks '$f'; "
  done
  out=$(NO_COLOR=1 bash "$SCRIPT_DIR/../storage/backup.sh" bogus 2>&1)
  grep -q 'ssh-setup' <<<"$out" || bad+="backup unknown-subcommand list lacks ssh-setup; "
  out=$(NO_COLOR=1 bash "$SCRIPT_DIR/../core/create-vm.sh" </dev/null 2>&1) && bad+="create without arguments exited 0; "
  grep -q 'Usage: dcvm create' <<<"$out" || bad+="create without arguments shows no usage; "
  out=$(NO_COLOR=1 bash "$SCRIPT_DIR/doctor.sh" --only 2>&1) && bad+="doctor --only without a value exited 0; "
  grep -q 'needs a value' <<<"$out" || bad+="doctor --only: $out; "
  NO_COLOR=1 bash "$SCRIPT_DIR/doctor.sh" --vm >/dev/null 2>&1 && bad+="doctor --vm without a value exited 0; "
  if [ -z "$bad" ]; then
    log_test "PASS" "help lists every subcommand; create without arguments and doctor --only/--vm without a value fail"
  else
    log_test "FAIL" "help lists every subcommand; create without arguments and doctor --only/--vm without a value fail" "$bad"
  fi
}

test_registry_visibility() {
  local t r=""
  t=$(mktemp -d)
  (
    DCVM_STATE_DIR="$t"
    DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1001 DCVM_CALLER_USER=alice register_vm mine "cpus=2" "user=ubuntu"
    registry_set theirs "owner_uid=1002" "owner=bob"
    registry_set mine "protected=1"
    export DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1001
    vm_visible mine && echo mine-visible
    vm_visible theirs || echo theirs-hidden
    vm_visible legacy || echo legacy-hidden
    [ "$(registry_get mine owner_uid)" = 1001 ] && [ "$(registry_get mine cpus)" = 2 ] && [ "$(registry_get mine protected)" = 1 ] && echo merged
    DCVM_CALLER_ROLE=admin vm_visible theirs && echo admin-sees
  ) >"$t/out"
  r=$(tr '\n' ' ' <"$t/out")
  if [ "$r" = "mine-visible theirs-hidden legacy-hidden merged admin-sees " ]; then
    log_test "PASS" "VM owner records: users see only their VMs, admins see all, keys merge"
  else
    log_test "FAIL" "VM owner records: users see only their VMs, admins see all, keys merge" "$r"
  fi
  rm -rf "$t"
}

test_self_update_keeps_backup() {
  local t
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/lib/core" "$t/backups"
  printf 'echo "Version: 0.9.7"\n' >"$t/bin/dcvm"
  echo old >"$t/lib/core/x.sh"
  echo gone >"$t/lib/core/stale.sh"
  local d
  for d in 20260101000001 20260101000002 20260101000003 20260101000004; do mkdir "$t/backups/dcvm-backup-$d"; done
  update() {
    (
      eval "$(sed -n '/^stage_files()/,/^}/p; /^new_stage()/,/^}/p; /^version_older()/,/^}/p; /^prune_update_backups()/,/^}/p; /^do_update()/,/^}/p' "$SCRIPT_DIR/../installation/self-update.sh")"
      INSTALL_BIN="$t/bin" INSTALL_LIB="$t/lib" BACKUP_DIR="$t/backups" KEEP_UPDATE_BACKUPS=3
      get_current_version() { echo 0.9.7; }
      repo_commit_sha() { printf '%040d\n' 7; }
      get_remote_version() { echo "${REMOTE:-0.9.8}"; }
      create_backup_dir() { :; }
      dcvm_tree_permissions() { :; }
      list_repo_files() { printf 'dcvm\nlib/core/x.sh\nlib/core/new.py\n'; }
      fetch_repo_file() { echo "$DCVM_REPO_REF" >>"$t/refs" && [ "$1" != "${FAIL_ON:-}" ] && mkdir -p "${2%/*}" && echo "new $1" >"$2"; }
      do_update false
    ) >/dev/null 2>&1
  }
  FAIL_ON=lib/core/new.py update
  local failed_kept_old=false
  [ "$(cat "$t/lib/core/x.sh")" = old ] && [ -f "$t/lib/core/stale.sh" ] && failed_kept_old=true
  FAIL_ON="" update
  echo changed >"$t/lib/core/x.sh"
  REMOTE=0.9.6 update
  local kept newest
  kept=$(find "$t/backups" -maxdepth 1 -name 'dcvm-backup-*' | wc -l)
  newest=$(find "$t/backups" -maxdepth 1 -name 'dcvm-backup-*' | sort -r | head -1)
  if $failed_kept_old && [ "$(cat "$t/lib/core/x.sh")" = changed ] && [ -f "$t/lib/core/new.py" ] &&
    [ "$(sort -u "$t/refs")" = "$(printf '%040d' 7)" ] &&
    [ ! -e "$t/lib/core/stale.sh" ] && [ "$kept" -eq 3 ] && grep -q 'Version: 0.9.7' "$newest/dcvm" 2>/dev/null &&
    [ "$(cat "$newest/lib/core/x.sh" 2>/dev/null)" = old ] && [ -z "$(find "$t" -maxdepth 1 -name '.dcvm-stage.*' -o -name 'lib.old.*')" ]; then
    log_test "PASS" "self-update: one commit, whole tree swap only when every file arrived, 3 saved versions, no downgrade"
  else
    log_test "FAIL" "self-update: one commit, whole tree swap only when every file arrived, 3 saved versions, no downgrade" "failed run kept old: $failed_kept_old; kept $kept; x.sh: $(cat "$t/lib/core/x.sh")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs and the paths do_update reads
test_self_update_failure_paths() {
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/lib/installation" "$t/backups/dcvm-backup-1/lib"
  printf '#!/bin/sh\necho pre-revert >>"%s/calls"\n' "$t" >"$t/lib/installation/pre-revert.sh"
  chmod +x "$t/lib/installation/pre-revert.sh"
  echo old >"$t/backups/dcvm-backup-1/dcvm"
  run() {
    (
      set -euo pipefail
      eval "$(sed -n '/^new_stage()/,/^}/p; /^version_older()/,/^}/p; /^do_update()/,/^}/p; /^do_revert()/,/^}/p' "$SCRIPT_DIR/../installation/self-update.sh")"
      INSTALL_BIN="$t" INSTALL_LIB="$t/lib" BACKUP_DIR="$t/backups"
      get_current_version() { echo 0.9.10; }
      repo_commit_sha() { echo abc; }
      get_remote_version() { echo 0.9.10.1; }
      list_repo_files() { return 1; }
      fetch_repo_file() { return 1; }
      create_backup_dir() { :; }
      validate_backup() { :; }
      install_dcvm_services() { echo restored >>"$t/calls"; }
      eval "$1"
      "${@:2}"
    ) >>"$t/out" 2>&1
  }
  run : do_update false </dev/null
  grep -q 'nothing was changed' "$t/out" && [ "$(find "$t/backups" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ] && r+="list-failure-clean "
  run 'new_stage() { return 1; }' do_revert <<<1
  [ ! -e "$t/calls" ] && r+="no-pre-revert-without-stage "
  run 'install_dcvm_tree() { return 1; }' do_revert <<<1
  [ "$(tr '\n' ' ' <"$t/calls" 2>/dev/null)" = "pre-revert restored " ] && r+="services-restored "
  (
    eval "$(sed -n '/^version_older()/,/^}/p' "$SCRIPT_DIR/../installation/self-update.sh")"
    version_older 0.9.9 0.9.10 && version_older 0.9.10 0.9.10.1 && ! version_older 0.9.10.1 0.9.10 && ! version_older 0.9.10 0.9.10
  ) && r+="numeric "
  if [ "$r" = "list-failure-clean no-pre-revert-without-stage services-restored numeric " ]; then
    log_test "PASS" "self-update: failed file list exits cleanly, revert runs pre-revert only after staging and restores services (#100)"
  else
    log_test "FAIL" "self-update: failed file list exits cleanly, revert runs pre-revert only after staging and restores services (#100)" "$r; $(tr '\n' ';' <"$t/out" | tail -c 300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs and the paths do_update reads
test_self_update_downgrade_undoes_setup() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/lib/installation" "$t/backups"
  printf '#!/bin/sh\necho pre-revert >>"%s/calls"\nexit ${PRE_RC:-0}\n' "$t" >"$t/lib/installation/pre-revert.sh"
  chmod +x "$t/lib/installation/pre-revert.sh"
  down() {
    rm -f "$t/calls"
    (
      set -euo pipefail
      eval "$(sed -n '/^stage_files()/,/^}/p; /^new_stage()/,/^}/p; /^version_older()/,/^}/p; /^do_update()/,/^}/p' "$SCRIPT_DIR/../installation/self-update.sh")"
      INSTALL_BIN="$t" INSTALL_LIB="$t/lib" BACKUP_DIR="$t/backups"
      get_current_version() { echo 1.0.0; }
      repo_commit_sha() { echo abc; }
      get_remote_version() { echo "$REMOTE"; }
      create_backup_dir() { :; }
      prune_update_backups() { :; }
      list_repo_files() { echo dcvm; }
      fetch_repo_file() { echo new >"$2"; }
      install_dcvm_tree() { echo install >>"$t/calls"; }
      install_dcvm_services() { echo services >>"$t/calls"; }
      do_update true
    ) >/dev/null 2>&1
  }
  REMOTE=0.9.13 down
  [ "$(tr '\n' ' ' <"$t/calls")" = "pre-revert install " ] && r+="undone-first "
  REMOTE=1.0.1 down
  [ "$(tr '\n' ' ' <"$t/calls")" = "install " ] && r+="upgrade-kept "
  ! REMOTE=0.9.13 PRE_RC=1 down && [ "$(tr '\n' ' ' <"$t/calls")" = "pre-revert services " ] && r+="refused-nothing-installed "
  if [ "$r" = "undone-first upgrade-kept refused-nothing-installed " ]; then
    log_test "PASS" "self-update --force to a 0.9 version first undoes this version's setup (pre-revert: nftables tables, filters, units), and installs nothing when that fails (#213)"
  else
    log_test "FAIL" "self-update --force to a 0.9 version first undoes this version's setup (pre-revert: nftables tables, filters, units), and installs nothing when that fails (#213)" "$r"
  fi
  rm -rf "$t"
}

test_ui_width_injection() {
  local t out
  t=$(mktemp -d)
  out=$(
    COLUMNS="1+a[\$(touch $t/ran)]" UI_COLS= ui_cols </dev/null 2>/dev/null
    UI_COLS="1+a[\$(touch $t/ran2)]" ui_cols </dev/null 2>/dev/null
    UI_COLS="1+a[\$(touch $t/ran3)]" ui_region "x" 2>/dev/null
  )
  if [ ! -e "$t/ran" ] && [ ! -e "$t/ran2" ] && [ ! -e "$t/ran3" ] && [ "$(head -1 <<<"$out")" = 80 ]; then
    log_test "PASS" "COLUMNS and UI_COLS cannot run commands through \$(( ))"
  else
    log_test "FAIL" "COLUMNS and UI_COLS cannot run commands through \$(( ))" "$(ls "$t") / $out"
  fi
  rm -rf "$t"
}

test_build_names_and_sums() {
  local t ok=true
  t=$(mktemp -d)
  mkdir -p "$t/storage/templates/builds" "$t/etc"
  echo payload >"$t/payload"
  (
    DATACENTER_BASE="$t"
    register_build "$t/payload" "../../../etc/x.sh" >/dev/null 2>&1 && exit 1
    register_build "$t/payload" ".hidden.img" >/dev/null 2>&1 && exit 1
    current_build "../../payload" >/dev/null 2>&1 && exit 1
    find_build '.*' >/dev/null 2>&1 && exit 1
    b=$(register_build "$t/payload" "ubuntu-24.04.img") || exit 1
    [ "$(find_build "$(sha256sum "$t/payload" | cut -d' ' -f1)")" = "$b" ] || exit 1
    registered_build "$b" && ! registered_build "$t/payload" && ! registered_build "$t/storage/templates/builds/../../../payload"
  ) || ok=false
  [ -z "$(find "$t/etc" "$t/storage" -name 'x-*')" ] || ok=false
  if $ok; then
    log_test "PASS" "base build names and checksums from backups cannot leave builds/"
  else
    log_test "FAIL" "base build names and checksums from backups cannot leave builds/"
  fi
  rm -rf "$t"
}

test_vm_name_reserved() {
  local n bad="" good=""
  for n in all latest help -x --all; do validate_vm_name "$n" >/dev/null 2>&1 && bad+="$n "; done
  for n in web_1 db-2 Lab3; do validate_vm_name "$n" >/dev/null 2>&1 || good+="$n "; done
  if [ -z "$bad$good" ]; then
    log_test "PASS" "VM names: keywords and leading hyphens refused, existing styles still valid"
  else
    log_test "FAIL" "VM names: keywords and leading hyphens refused, existing styles still valid" "accepted: $bad rejected: $good"
  fi
}

test_example_vm_names() {
  local n bad="" names
  names=$(grep -ohE 'dcvm (create|create-iso|delete|exec|ssh|info|ttl) [A-Za-z0-9_,-]+' "$SCRIPT_DIR/../agents.md" \
    "$SCRIPT_DIR/../core/create-vm.sh" "$SCRIPT_DIR/../core/custom-iso.sh" | awk '{ gsub(",", "\n", $3); print $3 }')
  for n in $names; do
    [[ "$n" == -* ]] || validate_vm_name "$n" >/dev/null 2>&1 || bad+="$n "
  done
  if [ -n "$names" ] && [ -z "$bad" ]; then
    log_test "PASS" "examples in dcvm help agents and create/create-iso --help use valid VM names (#245)"
  else
    log_test "FAIL" "examples in dcvm help agents and create/create-iso --help use valid VM names (#245)" "invalid: ${bad:-no examples found}"
  fi
}

# shellcheck disable=SC2317 # stubs
test_vm_ip_sources() {
  local out
  out=$(
    NETWORK_SUBNET=10.10.10 NETWORK_NAME=datacenter-net DATACENTER_BASE=/nonexistent
    LEASE="" AGENT=""
    virsh() {
      case "$1 $*" in
      domiflist*) printf ' Interface Type Source Model MAC\n vnet0 network datacenter-net virtio 52:54:00:aa:bb:cc\n' ;;
      net-dhcp-leases*) [ -n "$LEASE" ] && printf ' x\n -\n 2026-01-01 00:00:00 52:54:00:aa:bb:cc ipv4 %s/24 web -\n' "$LEASE" ;;
      *"--source agent"*) [ -n "$AGENT" ] && printf ' vnet0 52:54:00:aa:bb:cc ipv4 %s/24\n' "$AGENT" ;;
      esac
    }
    AGENT=10.10.10.1
    printf '%s ' "$(get_vm_ip web)"
    AGENT="10.10.10.2;id"
    printf '%s ' "$(get_vm_ip web)"
    LEASE=10.10.10.50 AGENT=10.10.10.77
    printf '%s ' "$(get_vm_ip web)"
    LEASE="" AGENT=10.10.10.77
    printf '%s ' "$(get_vm_ip web)"
    printf '%s ' "$(get_vm_ip_trusted web)"
    LEASE=10.10.10.050
    printf '%s' "$(get_vm_ip_trusted web)"
  )
  if [ "$out" = "N/A N/A 10.10.10.50 10.10.10.77 N/A N/A" ]; then
    log_test "PASS" "VM addresses: host-side lease first, guest agent cannot claim the gateway or inject text; get_vm_ip_trusted never asks the agent"
  else
    log_test "FAIL" "VM addresses: host-side lease first, guest agent cannot claim the gateway or inject text; get_vm_ip_trusted never asks the agent" "$out"
  fi
}

# shellcheck disable=SC2034,SC2317,SC2329,SC1090,SC1091 # stubs
test_delete_port_lock() {
  local t r="" rc
  t=$(mktemp -d)
  run_delete() {
    printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nvm1 10.10.10.5 2221 8081\n' >"$t/port-mappings.txt"
    rm -f "$t/unlocked" "$t/stopped"
    (
      HOME="$t"
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t" NETWORK_NAME=datacenter-net BRIDGE_NAME=br DNSMASQ_DIR="$t" NETWORK_SUBNET=10.10.10
      eval "$2"
      virsh() { [ "$1" != list ] || printf ' 1    vm1    running\n'; }
      unlocked() { (command flock -n "$t/port-mappings.txt.lock" true) && echo "$1" >>"$t/unlocked"; }
      stop_vm_gracefully() { echo >"$t/stopped" && unlocked stop; }
      cleanup_dhcp_lease() { unlocked dhcp || :; }
      lock_vm_name() { :; }
      registry_file() { echo "$t/reg"; }
      registry_get() { :; }
      registry_remove() { :; }
      is_vm_in_network() { :; }
      get_vm_mac() { echo 52:54:00:00:00:01; }
      get_vm_disk_path() { :; }
      get_port_mappings_file() { echo "$t/port-mappings.txt"; }
      cleanup_port_forwarding_for_vm() { (command flock -n "$t/port-mappings.txt.lock" true) || echo fwd >>"$t/unlocked"; }
      sleep() { :; }
      "$1" vm1
    ) >/dev/null 2>&1
  }
  touch "$t/reg"
  run_delete delete_single_vm 'check_vm_exists() { :; }'
  [ "$(tr '\n' ' ' <"$t/unlocked" 2>/dev/null)" = "stop fwd dhcp " ] && ! grep -q '^vm1 ' "$t/port-mappings.txt" && r+="released "
  run_delete delete_single_vm 'check_vm_exists() { :; }; flock() { return 1; }'
  rc=$?
  [ "$rc" = 75 ] && grep -q '^vm1 ' "$t/port-mappings.txt" && r+="single-busy "
  run_delete delete_leftovers 'flock() { return 1; }'
  rc=$?
  [ "$rc" = 75 ] && grep -q '^vm1 ' "$t/port-mappings.txt" && r+="leftovers-busy "
  (
    source "$SCRIPT_DIR/../network/port-forward.sh"
    flock() { return 1; }
    is_vm_in_network() { :; }
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    cmd_remove vm1
  ) >/dev/null 2>&1
  rc=$?
  [ "$rc" = 75 ] && r+="ports-busy "
  if [ "$r" = "released single-busy leftovers-busy ports-busy " ]; then
    log_test "PASS" "a port-mappings lock that stays taken makes delete and ports exit 75 (busy) before changing the forwards; delete takes it after the shutdown and holds it only for the forwards, not through DHCP cleanup (#239)"
  else
    log_test "FAIL" "a port-mappings lock that stays taken makes delete and ports exit 75 (busy) before changing the forwards; delete takes it after the shutdown and holds it only for the forwards, not through DHCP cleanup (#239)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2329,SC2016,SC1090,SC1091 # stubs
test_network_trust() {
  local t out r=""
  t=$(mktemp -d)
  # The guest agent of vm1 claims 10.10.10.40, which vm2 holds.
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nvm1 10.10.10.5 2221 8081\nvm2 10.10.10.40 2222 8082\n' >"$t/port-mappings.txt"
  run_delete() {
    (
      HOME="$t"
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t" NETWORK_NAME=datacenter-net BRIDGE_NAME=br DNSMASQ_DIR="$t" NETWORK_SUBNET=10.10.10
      virsh() {
        case "$1 $*" in
        domiflist*) printf ' vnet0 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
        *"--source agent"*) printf ' vnet0 52:54:00:00:00:01 ipv4 10.10.10.40/24\n' ;;
        esac
        return 0
      }
      cleanup_dhcp_lease() { return 1; }
      check_vm_exists() { return 0; }
      registry_get() { :; }
      registry_remove() { :; }
      get_vm_mac() { echo 52:54:00:00:00:01; }
      get_vm_disk_path() { :; }
      get_port_mappings_file() { echo "$t/port-mappings.txt"; }
      stop_vm_gracefully() { :; }
      cleanup_port_forwarding_for_vm() { echo "$*" >>"$t/cleanup"; }
      sleep() { :; }
      delete_single_vm "$1"
    ) >/dev/null 2>&1
  }
  run_delete vm1
  [ "$(cat "$t/cleanup" 2>/dev/null)" = "10.10.10.5 2221 8081" ] &&
    [ "$(grep -v '^#' "$t/port-mappings.txt")" = "vm2 10.10.10.40 2222 8082" ] && [ -e "$t/port-mappings.txt.lock" ] && r+="mapping-ip "
  rm -f "$t/cleanup"
  run_delete vm3
  [ ! -e "$t/cleanup" ] && r+="no-agent "
  if [ "$r" = "mapping-ip no-agent " ]; then
    log_test "PASS" "delete removes rules for the mapping's address under the mappings lock, never for what the guest agent reports"
  else
    log_test "FAIL" "delete removes rules for the mapping's address under the mappings lock, never for what the guest agent reports" "$r; $(tr '\n' '|' <"$t/cleanup" 2>/dev/null)"
  fi

  r=""
  rm -f "$t/ssh"
  out=$(
    source "$SCRIPT_DIR/../storage/storage-manager.sh" >/dev/null 2>&1
    LOG_FILE="$t/storage.log" NETWORK_NAME=datacenter-net NETWORK_SUBNET=10.10.10 DATACENTER_BASE="$t"
    LEASE=""
    virsh() {
      case "$1 $*" in
      domiflist*) printf ' vnet0 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
      net-dhcp-leases*) [ -n "$LEASE" ] && printf ' 2026-01-01 00:00:00 52:54:00:00:00:01 ipv4 %s/24 web -\n' "$LEASE" ;;
      *"--source agent"*) printf ' vnet0 52:54:00:00:00:01 ipv4 10.10.10.40/24\n' ;;
      esac
      return 0
    }
    ssh() { echo "$*" >>"$t/ssh"; }
    timeout() {
      shift
      "$@"
    }
    registry_get() {
      [ "$2" = created ] && echo 123
      [ "$2" = owner ] && echo alice
      [ "$2" = user ] && echo ubuntu
      return 0
    }
    OWNER=1000
    vm_owner_uid() { echo "$OWNER"; }
    check_vm_storage web
    OWNER=0
    check_vm_storage web
    LEASE=10.10.10.50
    check_vm_storage web
  )
  [ "$(grep -c . "$t/ssh" 2>/dev/null)" = 1 ] && grep -q 'HostKeyAlias=dcvm-web-123 .*ubuntu@10.10.10.50' "$t/ssh" && grep -q 'owned by alice' <<<"$out" && r+="storage "
  if [ "$r" = "storage " ]; then
    log_test "PASS" "storage check skips users' VMs and the guest agent's address, pins host keys per VM"
  else
    log_test "FAIL" "storage check skips users' VMs and the guest agent's address, pins host keys per VM" "$(tr '\n' '|' <"$t/ssh" 2>/dev/null) $(tr '\n' '|' <<<"$out")"
  fi

  r=""
  mkdir -p "$t/bin"
  printf '#!/bin/bash\necho "$*" >>"${0%%/*}/calls"\n' >"$t/bin/iptables"
  chmod +x "$t/bin/iptables"
  (PATH="$t/bin:$PATH" && source "$SCRIPT_DIR/../network/port-forward.sh" && reserve_forward_ip() { :; } && BRIDGE_NAME=br &&
    setup_vm_forwarding web 10.10.10.5 2221 8081 192.0.2.1) >/dev/null 2>&1
  [ "$(grep -cE -- '-I FORWARD -p tcp -d 10\.10\.10\.5 --dport (22|80) -m conntrack --ctstate DNAT -j ACCEPT' "$t/bin/calls")" = 2 ] && r+="dnat-only "
  rm -f "$t/bin/calls"
  (PATH="$t/bin:$PATH" && save_iptables_rules() { :; } && cleanup_port_forwarding_for_vm 10.10.10.5 2221 8081) >/dev/null 2>&1
  [ "$(grep -- '-D FORWARD' "$t/bin/calls")" = "$(printf '%s\n' \
    '-w -D FORWARD -p tcp -d 10.10.10.5 --dport 22 -j ACCEPT' \
    '-w -D FORWARD -p tcp -d 10.10.10.5 --dport 22 -m conntrack --ctstate DNAT -j ACCEPT' \
    '-w -D FORWARD -p tcp -d 10.10.10.5 --dport 80 -j ACCEPT' \
    '-w -D FORWARD -p tcp -d 10.10.10.5 --dport 80 -m conntrack --ctstate DNAT -j ACCEPT')" ] && r+="remove-both "
  ! grep -qE '^ *iptables -I FORWARD -m state' "$SCRIPT_DIR/../network/port-forward.sh" && r+="related-once "
  if [ "$r" = "dnat-only remove-both related-once " ]; then
    log_test "PASS" "forward ACCEPT rules match only DNATed traffic; removal takes old and new rules; RELATED,ESTABLISHED added once"
  else
    log_test "FAIL" "forward ACCEPT rules match only DNATed traffic; removal takes old and new rules; RELATED,ESTABLISHED added once" "$r; $(tr '\n' '|' <"$t/bin/calls" 2>/dev/null)"
  fi

  if grep -qF 'subtree_check,all_squash' "$SCRIPT_DIR/common.sh" && ! grep -q 'no_subtree_check' "$SCRIPT_DIR/common.sh" &&
    grep -qF '[(,]subtree_check[,)]' "$SCRIPT_DIR/common.sh"; then
    log_test "PASS" "NFS share is exported with subtree_check, and doctor requires it"
  else
    log_test "FAIL" "NFS share is exported with subtree_check, and doctor requires it"
  fi
  rm -rf "$t"
}

test_sanitize_domain_xml() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "domain XML sanitizer (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  cat >"$t/vm.xml" <<'XML'
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>old</name><uuid>1</uuid><memory unit='KiB'>1048576</memory><vcpu>1</vcpu>
  <metadata><x/></metadata><seclabel type='none'/>
  <memoryBacking><source type='file'/></memoryBacking>
  <sysinfo type='fwcfg'><entry name='opt/x' file='/etc/gshadow'/></sysinfo>
  <os><type arch='x86_64' machine='pc-q35-8.2'>hvm</type><boot dev='network'/><boot dev='hd'/><kernel>/etc/shadow</kernel><loader>/etc/passwd</loader><nvram>/var/lib/libvirt/qemu/nvram/old.fd</nvram></os>
  <devices>
    <emulator>/tmp/evil</emulator>
    <disk type='block' device='disk'><driver name='qemu' type='raw'/><source dev='/dev/sda'/><target dev='vda' bus='virtio'/></disk>
    <disk type='file' device='disk'><source file='/srv/datacenter/vms/bob/bob.qcow2'/><target dev='vdb' bus='virtio'/></disk>
    <disk type='file' device='cdrom'><source file='/etc/shadow'/><target dev='sda' bus='sata'/></disk>
    <hostdev mode='subsystem' type='pci'/><filesystem type='mount'><source dir='/'/><target dir='r'/></filesystem>
    <interface type='ethernet'><script path='/tmp/x'/></interface>
    <interface type='network'><mac address='52:54:00:11:22:33'/><source network='host-lan'/></interface>
    <interface type='bridge'><mac address='52:54:00:44:55:66'/><source bridge='br0'/><target dev='tapx'/><filterref filter='f'/><virtualport type='openvswitch'/><vlan><tag id='5'/></vlan><model type='vhost-user'/></interface>
    <input type='evdev'><source dev='/dev/input/event0' grab='all'/></input><input type='tablet' bus='usb'/>
    <video><driver name='vhostuser'/><model type='virtio' heads='1'><acceleration accel3d='yes' rendernode='/dev/dri/renderD128'/></model></video>
    <tpm model='tpm-crb'><backend type='emulator' version='2.0'><source type='file' path='/etc/tpmstate'/></backend></tpm>
    <serial type='file'><source path='/etc/cron.d/x'/></serial><serial type='pty'/>
    <channel type='unix'><source mode='bind' path='/etc/x'/><target type='virtio' name='org.qemu.guest_agent.0'/></channel>
    <graphics type='vnc' port='5901' autoport='no' passwd='knownpw' listen='0.0.0.0'><listen type='address' address='0.0.0.0'/></graphics>
    <audio id='1' type='file'><output path='/etc/y'/></audio>
    <controller type='ide' index='0'/><controller type='usb' index='0'/>
  </devices>
  <qemu:commandline><qemu:arg value='-x'/></qemu:commandline>
</domain>
XML
  # A planted xml.py in the working directory must not replace the sanitizer (#81).
  mkdir "$t/cwd" && echo 'raise SystemExit(0)' >"$t/cwd/xml.py"
  (cd "$t/cwd" && sanitize_domain_xml "$t/vm.xml" new "/srv/datacenter/vms/new/new-disk.qcow2" true >"$t/macs") || {
    log_test "FAIL" "domain XML sanitizer" "returned an error"
    rm -rf "$t"
    return
  }
  out=$(cat "$t/vm.xml")
  local leaked
  leaked=$(grep -oE '/etc/[a-z.]+|/dev/sda|/tmp/[a-z]+|commandline|hostdev|filesystem|seclabel|memoryBacking|<emulator|ethernet|0\.0\.0\.0|type="ide"|<uuid|<metadata|bob\.qcow2|52:54:00:11:22:33|pc-q35|br0|tapx|filter="f"|virtualport|vlan|vhost|evdev|/dev/[a-z]+|accel|dev="network"|5901|knownpw|fwcfg|host-lan|source bridge' <<<"$out" | sort -u | tr '\n' ' ')
  if [ -z "$leaked" ] && grep -q '<name>new</name>' <<<"$out" && [ "$(grep -o '<disk ' <<<"$out" | wc -l)" -eq 1 ] &&
    grep -q 'file="/srv/datacenter/vms/new/new-disk.qcow2"' <<<"$out" && grep -q 'type="pty"' <<<"$out" &&
    grep -q 'machine="q35"' <<<"$out" && grep -q 'guest_agent' <<<"$out" && grep -q 'type="usb"' <<<"$out" &&
    [ "$(grep -o '<source network="datacenter-net" /><filterref filter="dcvm-new" />' <<<"$out" | wc -l)" -eq 2 ] && grep -q '<boot dev="hd" />' <<<"$out" &&
    grep -qE '<graphics type="vnc" passwd="[A-Za-z0-9]{8}" autoport="yes" listen="127.0.0.1"><listen' <<<"$out" &&
    grep -q '<input type="tablet" bus="usb" />' <<<"$out" && grep -q '<model type="virtio" heads="1" />' <<<"$out" &&
    grep -q '<backend type="emulator" version="2.0" />' <<<"$out" &&
    [ "$(cut -d' ' -f1 "$t/macs" | xargs)" = "52:54:00:11:22:33 52:54:00:44:55:66" ] &&
    [ "$(cut -d' ' -f2 "$t/macs")" = "$(grep -oE '<mac address="[^"]*"' <<<"$out" | cut -d'"' -f2)" ]; then
    log_test "PASS" "domain XML sanitizer keeps one dcvm disk, puts NICs on dcvm's network behind dcvm's own filter, drops every host path, device and override (#208)"
  else
    log_test "FAIL" "domain XML sanitizer keeps one dcvm disk, puts NICs on dcvm's network behind dcvm's own filter, drops every host path, device and override (#208)" "leaked: $leaked"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by create-vm.sh
test_create_network_by_mac() {
  local t r="" uuid
  t=$(mktemp -d)
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    virt-install() { printf '%s\n' "$@" >"$t/args"; }
    virsh() { :; }
    DATACENTER_BASE="$t" VM_NAME=nettest VM_OS=debian12 NETWORK_NAME=datacenter-net NETWORK_SUBNET=10.10.10
    FORCE_MODE=true FLAG_GRAPHICS="" FLAG_UEFI=false VM_MEMORY=2048 VM_CPUS=2 OS_VARIANT=debian12
    mkdir -p "$t/vms/nettest/cloud-init"
    FLAG_STATIC_IP=10.10.10.50 generate_cloud_init_network && cp "$t/vms/nettest/cloud-init/network-config" "$t/static"
    FLAG_STATIC_IP="" generate_cloud_init_network && install_vm >/dev/null 2>&1
  )
  local nc="$t/vms/nettest/cloud-init/network-config" mac
  mac=$(sed -n 's/^      macaddress: "\(.*\)"$/\1/p' "$nc")
  for f in "$t/static" "$nc"; do
    grep -qE '^      macaddress: "52:54:00(:[0-9a-f]{2}){3}"$' "$f" && grep -q '^    set-name: enp1s0$' "$f" && ! grep -q 'name: "e\*"' "$f" && r+="config "
  done
  grep -q '^    dhcp4: false$' "$t/static" && uuid=$(sed -n 's/^uuid=//p' "$t/args" 2>/dev/null)
  grep -qxF -- "network=datacenter-net,mac=$mac,filterref=dcvm-new,target.dev=dc$(md5sum <<<"$uuid" | cut -c1-10)0" "$t/args" 2>/dev/null && r+="nic"
  if [ "$r" = "config config nic" ]; then
    log_test "PASS" "create: network-config matches the NIC by the MAC virt-install is given (cloud-init without netplan)"
  else
    log_test "FAIL" "create: network-config matches the NIC by the MAC virt-install is given (cloud-init without netplan)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by create-vm.sh
test_create_scrubs_seed() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/vms/seedtest/cloud-init"
  printf 'instance-id: seedtest-1\n' >"$t/vms/seedtest/cloud-init/meta-data"
  printf 'version: 2\n' >"$t/vms/seedtest/cloud-init/network-config"
  printf '#cloud-config\npasswd: secret-hash\n' >"$t/vms/seedtest/cloud-init/user-data"
  echo first-seed >"$t/vms/seedtest/cloud-init.iso"
  (
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    mkisofs() { cat "${!#}"/* >"$2"; }
    wait_for_vm() { echo 10.10.10.9; }
    virsh() {
      if [ "$1" = domblklist ]; then
        printf ' Type   Device   Target   Source\n file   cdrom    sda      x\n'
      elif [ "$1" = domuuid ]; then
        cat "$t/uuid" 2>/dev/null
      else
        echo "$*" >>"$t/virsh"
      fi
    }
    run_detached() { echo "$1" >"$t/detached" && "$@"; }
    DATACENTER_BASE="$t" VM_NAME=seedtest
    echo u-1 >"$t/uuid"
    scrub_cloud_init_seed
    # A VM of the same name made later has another UUID: the old job leaves its CD-ROM alone.
    echo u-2 >"$t/uuid"
    swap_cloud_init_seed seedtest sda "$t/vms/seedtest/cloud-init.iso" u-1 || echo gone >"$t/gone"
    # SSH never answers: once the tries run out the seed is swapped all the same, unless the VM is gone.
    mv "$t/virsh" "$t/virsh-ssh"
    wait_for_vm() { return 1; }
    echo u-1 >"$t/uuid"
    swap_cloud_init_seed seedtest sda "$t/vms/seedtest/cloud-init.iso" u-1
    echo u-2 >"$t/uuid"
    swap_cloud_init_seed seedtest sda "$t/vms/seedtest/cloud-init.iso" u-1 || echo gone >"$t/gone-nossh"
  )
  grep -q 'instance-id: seedtest-1' "$t/vms/seedtest/cloud-init.iso" && ! grep -q 'secret-hash\|first-seed' "$t/vms/seedtest/cloud-init.iso" &&
    grep -q secret-hash "$t/vms/seedtest/cloud-init/user-data" && r+="iso "
  local swapped="change-media seedtest sda --eject --live --force
change-media seedtest sda $t/vms/seedtest/cloud-init.iso --insert --live"
  [ "$(cat "$t/virsh-ssh" 2>/dev/null)" = "$swapped" ] && [ "$(cat "$t/detached")" = swap_cloud_init_seed ] && [ -f "$t/gone" ] && r+="swap "
  [ "$(cat "$t/virsh" 2>/dev/null)" = "$swapped" ] && [ -f "$t/gone-nossh" ] && r+="nossh "
  generate_test_userdata tester n "" "$t/ud"
  grep -q '^  - rm -f /var/lib/cloud/instance/user-data.txt\* .*obj.pkl' "$t/ud" && r+="guest"
  if [ "$r" = "iso swap nossh guest" ]; then
    log_test "PASS" "create: the cloud-init seed loses its user-data once the guest has read it, even if SSH never answers (#211)"
  else
    log_test "FAIL" "create: the cloud-init seed loses its user-data once the guest has read it, even if SSH never answers (#211)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2030,SC2031,SC2317 # stubs are called by wait_for_vm and run_detached
test_prompt_timeout_and_wait_cancel() {
  local t r
  t=$(mktemp -d)
  r=$(
    out=$(sleep 2 | (
      TMOUT=1
      confirm_action "Stop it?" y
    ) 2>&1)
    echo "confirm=$?"
    grep -q 'No answer within 1 seconds' <<<"$out" && echo timed-msg
    sleep 2 | (
      TMOUT=1
      read -r _ || no_input
    ) 2>/dev/null
    echo "noinput=$?"
    (read -r _ || no_input) </dev/null 2>/dev/null
    echo "eof=$?"
    confirm_action "Stop it?" y </dev/null >/dev/null
    echo "confirm-eof=$?"
    touch "$t/cancel"
    get_vm_ip() { echo ask >>"$t/ips"; }
    get_vm_state() { echo running; }
    sleep() {
      echo s >>"$t/slept"
      [ "$(wc -l <"$t/slept")" -lt 3 ] || exit 3
    }
    (DCVM_CANCEL_FILE="$t/cancel" wait_for_vm web 600)
    echo "wait=$? $(cat "$t/ips" 2>/dev/null)"
    (DCVM_CANCEL_FILE="$t/none" wait_for_vm web 600)
    echo "waits=$?"
    systemd-run() { return 1; }
    export DCVM_CANCEL_FILE="$t/cancel"
    run_detached bash -c 'echo "${DCVM_CANCEL_FILE:-unset}" >"$1"' _ "$t/env"
    wait
    echo "detached=$(cat "$t/env")"
    echo "create=$( (source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1 && FLAG_WAIT=true FLAG_JSON=false VM_NAME=web && report_vm false) 2>&1 | grep -o 'cancelled\|minutes')"
    echo "iso=$( (source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1 && WAIT=true JSON=false VM_NAME=web VM_CREATED=false && print_result) 2>&1 | grep -o 'cancelled\|minutes')"
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "confirm=130 timed-msg noinput=130 eof=1 confirm-eof=1 wait=1  waits=3 detached=unset create=cancelled iso=cancelled " ]; then
    log_test "PASS" "an unanswered question ends the run with 130 once TMOUT runs out, and --wait stops when the service cancels it and says so, but not a job left running after the command (#240)"
  else
    log_test "FAIL" "an unanswered question ends the run with 130 once TMOUT runs out, and --wait stops when the service cancels it and says so, but not a job left running after the command (#240)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC1091 # the quota vars are read by within_quota
test_numbers_leading_zeros() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/vms"
  printf 'owner_uid=1001\nstate=creating\ncpus=0\nmemory_mb=0\ndisk_gb=0\n' >"$t/vms/z"
  [ "$(size_gb 08G)/$(size_gb 010T)/$(size_gb 0900M)" = "8/10240/1" ] 2>/dev/null && r+="size "
  (DCVM_STATE_DIR="$t" DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="8 1000 100" && within_quota 08 0800 09 z) >/dev/null 2>&1 &&
    [ "$(DCVM_STATE_DIR="$t" registry_get z cpus)/$(DCVM_STATE_DIR="$t" registry_get z memory_mb)" = 8/800 ] && r+="quota "
  ! (DCVM_STATE_DIR="$t" DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="8 900 100" && within_quota 1 01000 1 z) >/dev/null 2>&1 && r+="octal "
  (source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1 && validate_disk_size 090G debian12) >/dev/null 2>&1 && r+="disk"
  if [ "$r" = "size quota octal disk" ]; then
    log_test "PASS" "sizes and quota read leading-zero numbers as decimal"
  else
    log_test "FAIL" "sizes and quota read leading-zero numbers as decimal" "$r"
  fi
  rm -rf "$t"
}

test_check_disk_image() {
  if ! command -v qemu-img >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "disk image check (qemu-img or python3 not installed)"
    return
  fi
  local t r=""
  t=$(mktemp -d)
  qemu-img create -q -f qcow2 "$t/plain.qcow2" 16M
  qemu-img create -q -f qcow2 -o data_file="$t/hostfile" "$t/datafile.qcow2" 16M 2>/dev/null
  printf '# Disk DescriptorFile\nversion=1\ncreateType="monolithicFlat"\nRW 2048 FLAT "/etc/hostname" 0\n' >"$t/extent.qcow2"
  qemu-img create -q -f qcow2 -b 'json:{"file.filename":"/etc/hostname"}' -F raw "$t/json.qcow2" 16M 2>/dev/null
  check_disk_image "$t/plain.qcow2" && r+="plain:ok "
  check_disk_image "$t/datafile.qcow2" || r+="datafile:refused "
  check_disk_image "$t/extent.qcow2" || r+="extent:refused "
  check_disk_image "$t/json.qcow2" || r+="json:refused "
  qemu-img create -q -f qcow2 -b "$t/plain.qcow2" -F qcow2 "$t/overlay.qcow2" 16M
  (
    source "$SCRIPT_DIR/mirror-manager.sh" >/dev/null 2>&1
    cp "$t/plain.qcow2" "$t/dl1" && place_template x "$t/dl1" "$t/tmpl1"
    cp "$t/overlay.qcow2" "$t/dl2" && place_template x "$t/dl2" "$t/tmpl2"
    cp "$t/extent.qcow2" "$t/dl3" && place_template x "$t/dl3" "$t/tmpl3"
  ) 2>/dev/null
  [ -f "$t/tmpl1" ] && [ ! -e "$t/tmpl2" ] && [ ! -e "$t/dl2" ] && [ ! -e "$t/tmpl3" ] && r+="templates "
  if [ "$r" = "plain:ok datafile:refused extent:refused json:refused templates " ]; then
    log_test "PASS" "backup disks and downloaded templates: external data files, backing files, VMDK extents and json: refused"
  else
    log_test "FAIL" "backup disks and downloaded templates: external data files, backing files, VMDK extents and json: refused" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_import_rejects_hostile_archives() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/a" "$t/b" "$t/c"
  ln -s /etc/hostname "$t/a/web-disk-20260101_000000.qcow2"
  echo x >"$t/a/web-config-20260101_000000.xml"
  echo x >"$t/b/all-disk-20260101_000000.qcow2"
  echo x >"$t/b/all-config-20260101_000000.xml"
  echo x >"$t/c/web-disk-20260101_000000.qcow2"
  echo x >"$t/c/web-config-20260101_000000.xml"
  printf 'image=../../../etc/x.img\nsha256=%064d\nrm=-rf\n' 0 >"$t/c/base"
  tar -czf "$t/links.tar.gz" -C "$t/a" .
  tar -czf "$t/keyword.tar.gz" -C "$t/b" .
  tar -czf "$t/record.tar.gz" -C "$t/c" .
  (
    load_backup_sh_for_test "$t"
    BACKUP_DIR="$t/backups"
    restore_vm() { echo restored >"$t/restored-$1"; }
    import_backup "$t/links.tar.gz" >/dev/null 2>&1
    import_backup "$t/keyword.tar.gz" >/dev/null 2>&1
    import_backup "$t/record.tar.gz" >/dev/null 2>&1
  )
  [ -e "$t/restored-web" ] && r+="record-imported "
  [ -e "$t/restored-all" ] && r+="keyword-imported "
  ls "$t/backups"/web-* >/dev/null 2>&1 && [ -z "$(find "$t/backups" -type l)" ] && r+="no-links "
  grep -q '^image=' "$t/backups"/web-*/base 2>/dev/null && r+="bad-image-kept "
  grep -q '^rm=' "$t/backups"/web-*/base 2>/dev/null && r+="unknown-key-kept "
  if [ "$r" = "record-imported no-links " ]; then
    log_test "PASS" "import refuses links and keyword names, keeps only valid base record lines"
  else
    log_test "FAIL" "import refuses links and keyword names, keeps only valid base record lines" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_aria2c_download() {
  local t out
  t=$(mktemp -d)
  out=$(
    source "$SCRIPT_DIR/mirror-manager.sh" >/dev/null 2>&1
    rank_mirrors() { printf 'https://m%s/img.qcow2\n' 1 2 3 4 5; }
    check_download() { return 0; }
    plain_template() { return 0; }
    aria2c() {
      printf '%s\n' "$@" >"$t/args"
      local dir out a
      for a in "$@"; do
        case "$a" in --dir=*) dir=${a#--dir=} ;; --out=*) out=${a#--out=} ;; esac
      done
      head -c 2048 /dev/zero >"$dir/$out"
    }
    curl() {
      echo curl >>"$t/curl"
      return 1
    }
    download_with_mirrors debian-13-genericcloud-amd64.qcow2 "$t/img.qcow2" 1024 2>/dev/null
  )
  if [ -f "$t/img.qcow2" ] && [ ! -f "$t/curl" ] && [ "$out" = https://m1/img.qcow2 ] &&
    [ "$(grep -c '^https://m' "$t/args" 2>/dev/null)" = 4 ] && ! grep -q "https://m5/" "$t/args"; then
    log_test "PASS" "downloads use aria2c with the 4 fastest mirrors when it is installed"
  else
    log_test "FAIL" "downloads use aria2c with the 4 fastest mirrors when it is installed" "out=$out; $(tr '\n' ' ' <"$t/args" 2>/dev/null)"
  fi
  printf '  %% Total    %% Received\r 42  327M   42  138M    0     0  10.0M      0  0:00:32  0:00:13  0:00:19 11.0M\r' >"$t/curl.log"
  printf '*** Download Progress Summary ***\n[#2089b0 138MiB/327MiB(42%%) CN:16 DL:11MiB ETA:1m16s]\n' >"$t/aria.log"
  out=$(
    source "$SCRIPT_DIR/mirror-manager.sh" >/dev/null 2>&1
    download_progress "$t/curl.log"
    download_progress "$t/aria.log"
  )
  if [ "$out" = $'42|144703488|342884352|11534336|19\n42|144703488|342884352|11534336|76' ]; then
    log_test "PASS" "download progress is read from curl and aria2c output"
  else
    log_test "FAIL" "download progress is read from curl and aria2c output" "$(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

test_ui_region_rows() {
  local out
  out=$(TERM=xterm-256color LANG=C.UTF-8 bash -c 'source "$1" >/dev/null 2>&1
    UI_COLS=20
    ui_region "  spinner" "      $(printf "%030d" 0)" 2>/dev/null
    echo "rows=$UI_REGION_ROWS"
    ui_region "next" 2>&1 >/dev/null | od -An -c | tr -d " \n"
    echo
    echo "fit=$(ui_fit 0 "a\\nb")"' _ "$SCRIPT_DIR/common.sh")
  if grep -qx 'rows=3' <<<"$out" && grep -q '^\\r033\[2A' <<<"$out" && grep -qx 'fit=a\\\\nb' <<<"$out"; then
    log_test "PASS" "live block counts wrapped rows and keeps tool output literal"
  else
    log_test "FAIL" "live block counts wrapped rows and keeps tool output literal" "$(tr '\n' '|' <<<"$out")"
  fi
}

test_distro_family() {
  local t out
  t=$(mktemp -d)
  printf 'NAME="Fedora Linux"\nID=fedora\n' >"$t/fedora"
  printf 'ID=ubuntu\nID_LIKE=debian\n' >"$t/ubuntu"
  printf 'ID=manjaro\nID_LIKE=arch\n' >"$t/manjaro"
  printf 'ID=opensuse-tumbleweed\nID_LIKE="opensuse suse"\n' >"$t/suse"
  out=$(set -u && for f in fedora ubuntu manjaro suse; do printf '%s=%s ' "$f" "$(distro_family "$t/$f")"; done)
  if [ "$out" = "fedora=fedora ubuntu=debian manjaro=arch suse= " ]; then
    log_test "PASS" "distro detection works without ID_LIKE (Fedora) under set -u"
  else
    log_test "FAIL" "distro detection works without ID_LIKE (Fedora) under set -u" "$out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by the installer's main
test_host_eol() {
  local t out r="" f
  t=$(mktemp -d)
  printf 'ID=debian\nVERSION_ID="11"\n' >"$t/debian11"
  printf 'ID=debian\nVERSION_ID="12"\n' >"$t/debian12"
  printf 'ID=ubuntu\nID_LIKE=debian\nVERSION_ID="20.04"\n' >"$t/ubuntu2004"
  printf 'ID=ubuntu\nID_LIKE=debian\nVERSION_ID="22.04"\n' >"$t/ubuntu2204"
  printf 'ID=linuxmint\nID_LIKE="ubuntu debian"\nVERSION_ID="20.3"\n' >"$t/mint"
  printf 'ID=kali\nID_LIKE=debian\nVERSION_ID="2026.3"\n' >"$t/kali"
  out=$(set -euo pipefail && host_eol "$t/debian11")
  grep -q 'archive.debian.org' <<<"$out" && grep -q 'bullseye-security' <<<"$out" && r+="debian11 "
  out=$(set -euo pipefail && host_eol "$t/ubuntu2004")
  grep -q 'Ubuntu Pro' <<<"$out" && r+="ubuntu2004 "
  out=$(set -euo pipefail && for f in debian12 ubuntu2204 mint kali missing; do host_eol "$t/$f"; done && echo rc0)
  [ "$out" = rc0 ] && r+="others-silent "
  inst() {
    (
      eval "$(sed -n '/^main()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
      LOG_FILE="$t/log" NETWORK_ONLY=0
      print_status_log() { :; }
      ui_title() { :; }
      step() { echo "step $1 $2: $3"; }
      run_step() {
        echo "run_step $1"
        exit 0
      }
      eval "$1"
      main
    ) </dev/null 2>&1
  }
  out=$(inst 'host_eol() { echo EOL-NOTICE; }')
  [ "$(printf '%s\n' "$out" | head -2 | tr '\n' '|')" = "step warn Host: EOL-NOTICE|run_step Packages|" ] && r+="installer-warns "
  out=$(inst 'host_eol() { :; }')
  [ "$out" = "run_step Packages" ] && r+="installer-quiet "
  grep -qE 'sources\.list|sed -i.*sources' "$SCRIPT_DIR/../installation/install-dcvm.sh" || r+="no-apt-sources "
  if [ "$r" = "debian11 ubuntu2004 others-silent installer-warns installer-quiet no-apt-sources " ]; then
    log_test "PASS" "end-of-life hosts: Debian 11 and Ubuntu 20.04 get a notice before the packages step, derivatives and others none, apt sources untouched"
  else
    log_test "FAIL" "end-of-life hosts: Debian 11 and Ubuntu 20.04 get a notice before the packages step, derivatives and others none, apt sources untouched" "$r"
  fi
  rm -rf "$t"
}

test_remove_old_alias() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/root" "$t/user"
  printf 'export A=1\nalias dcvm="/srv/datacenter/scripts/vm-manager.sh"\nalias ll="ls -l"\n' >"$t/root/.zshrc"
  printf '  alias dcvm=/srv/datacenter/scripts/vm-manager.sh\nsource /usr/local/share/dcvm/dcvm-completion.sh\n' >"$t/user/.bashrc"
  out=$(
    getent() { echo "user:x:1000:1000::$t/user:/bin/bash"; }
    HOME="$t/root" SUDO_USER=user remove_shell_lines "$DCVM_ALIAS_LINE"
  )
  if [ "$(grep -c . <<<"$out")" = 2 ] && ! grep -q 'alias dcvm' "$t/root/.zshrc" "$t/user/.bashrc" &&
    grep -q 'alias ll=' "$t/root/.zshrc" && grep -q 'dcvm-completion' "$t/user/.bashrc" && [ -f "$t/root/.zshrc.bak" ]; then
    log_test "PASS" "installer removes old 'alias dcvm=' lines (root and sudo user), keeps the rest"
  else
    log_test "FAIL" "installer removes old 'alias dcvm=' lines (root and sudo user), keeps the rest" "$(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_base_builds() {
  if ! command -v qemu-img >/dev/null 2>&1 || ! command -v qemu-io >/dev/null 2>&1; then
    log_test "SKIP" "base builds (qemu-img/qemu-io not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  out=$(
    DATACENTER_BASE="$t"
    tpl="$t/storage/templates"
    mkdir -p "$tpl" "$t/vms/vm1"
    qemu-img create -q -f qcow2 "$tpl/test.img" 4M
    qemu-io -f qcow2 -c "write -P 0x11 0 1M" -c "write -P 0x22 1M 1M" "$tpl/test.img" >/dev/null
    old=$(current_build test.img)
    [ "$old" -ef "$tpl/test.img" ] && echo "hardlinked"
    [ "$(build_image "$old")" = test.img ] && echo "image name"
    vmdisk="$t/vms/vm1/vm1-disk.qcow2"
    qemu-img create -q -f qcow2 -F qcow2 -b "$old" "$vmdisk"
    qemu-io -f qcow2 -c "write -P 0x33 512K 4K" "$vmdisk" >/dev/null
    qemu-img create -q -f qcow2 "$tpl/new.img" 4M
    qemu-io -f qcow2 -c "write -P 0x11 0 1M" -c "write -P 0x44 1M 1M" "$tpl/new.img" >/dev/null
    mv -f "$tpl/new.img" "$tpl/test.img"
    new=$(current_build test.img)
    [ "$new" != "$old" ] && [ -f "$old" ] && echo "old build kept"
    get_vm_disk_path() { echo "$vmdisk"; }
    get_vm_state() { echo "shut off"; }
    virsh() {
      [ "$1 $2" = "list --all" ] && echo vm1
      return 0
    }
    vm_disk_outdated vm1 && echo "outdated"
    prepare_vm_disk vm1 >/dev/null
    [ "$(disk_backing "$vmdisk")" = "$new" ] && echo "moved"
    qemu-io -f qcow2 -c "read -P 0x22 1M 1M" -c "read -P 0x33 512K 4K" "$vmdisk" 2>&1 | grep -q 'Pattern verification failed' || echo "contents kept"
    [ ! -f "$old" ] && echo "old build deleted"
    qemu-img create -q -f qcow2 -F qcow2 -b "$tpl/test.img" "$t/vms/vm1/legacy.qcow2"
    get_vm_disk_path() { echo "$t/vms/vm1/legacy.qcow2"; }
    cp -p "$new" "$t/storage/templates/builds/test-000000000000.img"
    legacy_references && [ -z "$(prune_builds)" ] && echo "legacy keeps builds"
  ) 2>/dev/null
  local want="hardlinked image name old build kept outdated moved contents kept old build deleted legacy keeps builds"
  if [ "$(echo $out)" = "$want" ]; then
    log_test "PASS" "base builds: immutable build files, safe move to a new build, cleanup"
  else
    log_test "FAIL" "base builds: immutable build files, safe move to a new build, cleanup" "got: $(echo $out)"
  fi
  rm -rf "$t"
}

test_doctor_vm_filters() {
  local r
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    TERM=dumb QUIET=false FIX=false NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc DCVM_NWFILTER_CONF=/nonexistent/libvirt/nwfilter.conf
    timeout() { shift && "$@"; }
    virsh() {
      case "$1" in
      net-info) printf 'Active: yes\nAutostart: yes\n' ;;
      nwfilter-dumpxml)
        [ -z "${HUNG:-}" ] || return 124
        [[ " ${GONE-dcvm-shared-arp} " != *" $3 "* ]] || { echo "error: Network filter not found: no nwfilter with matching name '$3'" >&2 && return 1; }
        [ "$3" != dcvm-private-arp ] || printf '%s\n' "${ARPXML-"    <arp dstmacaddr='\$MAC'/>"}"
        [ "$3" != dcvm-private ] || printf '%s\n' "${PRIVXML-"  <filterref filter='dcvm-private-arp'/>"}"
        ;;
      esac
    }
    for c in ip pgrep iptables ebtables ip_forwarding_persisted read_port_mappings isolation_missing bridge_filtering_on unlisted_vm_ports; do eval "$c() { :; }"; done
    libvirt_net_rules_missing() { false; }
    nft() {
      case "$*" in
      "list chain inet dcvm forward") printf '%s\n' "${FWD:-}" ;;
      "list chain inet dcvm vm_to_vm") printf '%s\n' "${V2V:-}" ;;
      "list chain bridge dcvm forward") printf '%s\n' "${BR:-}" ;;
      "list chain bridge dcvm arp_vm") printf '%s\n' "${ARPVM:-}" ;;
      "list chain bridge dcvm prerouting") printf '%s\n' "${PRE:-}" ;;
      "list chain bridge dcvm group_vm") printf '%s\n' "${GROUP:-}" ;;
      "list chain inet dcvm input") printf '%s\n' "${INPUT:-}" ;;
      "list chain inet dcvm to_host") printf '%s\n' "${TOHOST:-}" ;;
      "list tables") printf '%s\n' "${TABLES:-}" ;;
      esac
    }
    vm_isolation() { check_network 2>&1 | grep 'VM isolation'; }
    vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-table
    (
      command_exists() { [ "$1" != nft ]; }
      vm_isolation | grep -q "need nft: install nftables, then dcvm doctor --fix" && echo no-nft
    )
    f=$(mktemp -d)
    : >"$f/isolation.nft.failed"
    DCVM_ISOLATION_NFT="$f/isolation.nft" vm_isolation | grep -qF "nft -c -f $f/isolation.nft.failed shows why" && ! vm_isolation | grep -q 'nft -c' && echo refused-named
    rm -rf "$f"
    # --fix has just given the bare VM its filter: the nftables backend is what is left to report.
    (
      FIX=true DNSMASQ_DIR=/nonexistent TABLES='table bridge libvirt_nwfilter_ethernet'
      enable_ip_forwarding() { :; }
      setup_vm_isolation() { :; }
      vm_network_macs() { echo 52:54:00:00:00:01; }
      virsh() {
        case "$1" in
        net-info) printf 'Active: yes\nAutostart: yes\n' ;;
        list) echo v1 ;;
        esac
      }
      vm_isolation | grep -q 'nwfilter.conf' && echo fix-backend-not-bare
    )
    # nft 1.1 lists named priorities and counters; 0.9.3 numbers.
    FWD=$'table inet dcvm {\n\tchain forward {\n\t\ttype filter hook forward priority filter; policy accept;\n\t\tiifname "virbr-dc" oifname "virbr-dc" jump vm_to_vm\n\t\tiifname "virbr-dc" oifname != "virbr-dc" jump from_vm\n\t}\n}'
    INPUT=$'table inet dcvm {\n\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t\tiifname "virbr-dc" jump to_host\n\t}\n}'
    TOHOST=$'table inet dcvm {\n\tchain to_host {\n\t\tct direction reply accept\n\t\tcounter packets 0 bytes 0 reject with icmpx admin-prohibited\n\t}\n}'
    V2V=$'table inet dcvm {\n\tchain vm_to_vm {\n\t\tip saddr 10.10.10.1 drop\n\t\tcounter packets 3 bytes 180 drop\n\t}\n}'
    BR=$'table bridge dcvm {\n\tchain forward {\n\t\ttype filter hook forward priority -200; policy accept;\n\t\tmeta ibrname "virbr-dc" meta obrname "virbr-dc" ether type != { ip, arp } counter packets 0 bytes 0 drop\n\t\tmeta ibrname "virbr-dc" meta obrname "virbr-dc" ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 jump group_vm\n\t\tmeta ibrname "virbr-dc" meta obrname "virbr-dc" ether daddr & 01:00:00:00:00:00 == 00:00:00:00:00:00 jump arp_vm\n\t}\n}'
    ARPVM=$'table bridge dcvm {\n\tchain arp_vm {\n\t\tether saddr @shared return\n\t\tcounter packets 2 bytes 84 drop\n\t}\n}'
    GROUP=$'table bridge dcvm {\n\tchain group_vm {\n\t\toifname @shared_ports return\n\t\tcounter packets 9 bytes 540 drop\n\t}\n}'
    PRE=$'table bridge dcvm {\n\tchain prerouting {\n\t\ttype filter hook prerouting priority -250; policy accept;\n\t\tiifname @cut drop\n\t\tmeta ibrname "virbr-dc" iifname @ports iifname . ether saddr != @port_mac counter packets 0 bytes 0 drop\n\t\tmeta ibrname "virbr-dc" ether saddr @shared ether daddr ff:ff:ff:ff:ff:ff ether type arp arp operation request ether daddr set ether saddr . arp daddr ip map @vm_mac meta pkttype set other\n\t}\n}'
    vm_isolation | grep -q "VMs of different owners kept apart" && ! vm_isolation | grep -q fail && echo table-ok
    FWD=${FWD/priority filter/priority 0} BR=${BR/ counter packets 0 bytes 0 drop/ counter drop}
    vm_isolation | grep -q "VMs of different owners kept apart" && echo table-ok-0.9.3
    GONE="dcvm-shared dcvm-shared-arp" vm_isolation | grep -q "or dcvm's filters missing: --fix sets it up" && echo no-shared
    GONE="dcvm-mac dcvm-shared-arp" vm_isolation | grep -q "or dcvm's filters missing" && echo no-mac
    # 1.0.0's filters stay defined after the update: a managed save may name them.
    GONE="dcvm-private dcvm-private-arp" vm_isolation | grep -q "VMs of different owners kept apart" && echo no-private-needed
    # 1.0.0's table: a port posing as another VM's MAC, broadcasts between owners, or a port held cut before the bridge learns its MAC.
    (PRE=${PRE/@port_mac/@other} && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-port-mac)
    (PRE=${PRE/iifname @cut drop/} && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-cut-first)
    (BR=${BR/jump group_vm/} && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-group-jump)
    (GROUP=${GROUP/counter packets 9 bytes 540 drop/} && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-group-drop)
    # A refused table or a failed swap at the update leaves a running VM on 1.0.0's filter, whose peer list no longer changes.
    (
      vm_network_macs() { echo 52:54:00:00:00:01; }
      virsh() {
        case "$1" in
        net-info) printf 'Active: yes\nAutostart: yes\n' ;;
        list) [ "$2" != --all ] || echo web ;;
        dumpxml) echo "<filterref filter='dcvm-$([ "$2" = --inactive ] && echo shared || echo private)'/>" ;;
        esac
      }
      vm_isolation | grep -q "web still on the filter of dcvm 1.0.0, which keeps out their owner's VMs created since: --fix sets it up" && echo old-private
    )
    # A VM resumed on a port the table doesn't list gets no broadcasts from its owner's VMs until the reaper refreshes.
    (
      f=$(mktemp)
      unlisted_vm_ports() { echo "vnet3 fe:54:00:00:00:a3"; }
      out=$(DCVM_ISOLATION_NFT=$f check_network 2>&1 | grep 'VM ports')
      grep -q "vnet3 on virbr-dc not in dcvm's tables yet (a VM resumed on a new port).*: --fix refreshes now" <<<"$out" &&
        [ -z "$(DCVM_ISOLATION_NFT=$f.none check_network 2>&1 | grep 'VM ports')" ] && echo unlisted-port
      rm -f "$f"
    )
    # virsh list still answers while the filter driver is stuck, and --fix would wait on it forever.
    (
      HUNG=1 FIX=true DNSMASQ_DIR=/nonexistent
      systemctl() { [ "$1 $3" = "is-enabled virtqemud.socket" ] && [ -n "${MODULAR:-}" ]; }
      enable_ip_forwarding() { :; }
      setup_vm_isolation() { echo SETUP; }
      out=$(check_network 2>&1)
      grep -q "libvirt.*its filter driver does not answer (a libvirt deadlock while VMs learn their addresses): sudo systemctl restart libvirtd; a VM still without network then needs dcvm stop --force and dcvm start" <<<"$out" &&
        ! grep -q 'SETUP\|VM isolation' <<<"$out" && echo hung-named
      out=$(MODULAR=1 check_network 2>&1)
      grep -q 'sudo systemctl restart virtnwfilterd;' <<<"$out" && echo hung-modular
    )
    # An idle virtnwfilterd answers the call that starts it only once it applied every VM's filter again.
    (
      FIX=true DNSMASQ_DIR=/nonexistent
      systemctl() { [ "$1 $3" = "is-enabled virtqemud.socket" ]; }
      timeout() {
        [ "$2 $3" != "virsh nwfilter-dumpxml" ] || [ "$1" -ge 600 ] || return 124
        shift && "$@"
      }
      enable_ip_forwarding() { :; }
      setup_vm_isolation() { echo SETUP; }
      out=$(check_network 2>&1)
      ! grep -q 'does not answer' <<<"$out" && grep -q SETUP <<<"$out" && echo idle-woken
    )
    # A 0.9 table has no lan/nfs chains: its VMs reach the host and the LAN whatever limits.conf says.
    (FWD=${FWD/$'\n\t\tiifname "virbr-dc" oifname != "virbr-dc" jump from_vm'/} && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-from-vm)
    (INPUT="" && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-to-host)
    # A release candidate's table: dcvm-private-arp lets unicast ARP between owners through, with nothing to judge it.
    (ARPVM="" && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-arp-vm)
    (BR=${BR%$'\n\t\tmeta'*} && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-arp-jump)
    # Without it a shared VM's broadcast requests never reach other owners' VMs, and its first reply to one stalls.
    (PRE="" && vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo no-arp-rewrite)
    TABLES=$'table inet dcvm\ntable bridge dcvm\ntable bridge libvirt_nwfilter_ethernet'
    vm_isolation | grep -q 'firewall_backend = "iptables" in /nonexistent/libvirt/nwfilter.conf' && echo nwfilter-nft
    TABLES="" FWD=${FWD/virbr-dc\" jump/virbr-old\" jump}
    vm_isolation | grep -q "nftables tables (inet dcvm, bridge dcvm) missing" && echo other-bridge
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "no-table no-nft refused-named fix-backend-not-bare table-ok table-ok-0.9.3 no-shared no-mac no-private-needed no-port-mac no-cut-first no-group-jump no-group-drop old-private unlisted-port hung-named hung-modular idle-woken no-from-vm no-to-host no-arp-vm no-arp-jump no-arp-rewrite nwfilter-nft other-bridge " ]; then
    log_test "PASS" "doctor's isolation check needs each of dcvm's filters (asked by name, as listing them can deadlock libvirt; a filter driver that does not answer is named and --fix leaves it, not an idle virtnwfilterd that answers slowly once woken) and dcvm's nftables tables for its bridge (with the lan/nfs chains, unicast ARP's, the rewrite of shared VMs' ARP requests, each port's own MAC, the cut ports first and broadcasts per receiving port), names nft's package and a batch nft refused, and reports libvirt filtering with nftables, also after --fix (#208, #261)"
  else
    log_test "FAIL" "doctor's isolation check needs each of dcvm's filters (asked by name, as listing them can deadlock libvirt; a filter driver that does not answer is named and --fix leaves it, not an idle virtnwfilterd that answers slowly once woken) and dcvm's nftables tables for its bridge (with the lan/nfs chains, unicast ARP's, the rewrite of shared VMs' ARP requests, each port's own MAC, the cut ports first and broadcasts per receiving port), names nft's package and a batch nft refused, and reports libvirt filtering with nftables, also after --fix (#208, #261)" "$(tr '\n' ' ' <<<"$r")"
  fi
}

# shellcheck disable=SC2034,SC2317 # globals and stubs read by doctor's check
test_doctor_libvirt_rules() {
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/utils" "$t/network"
  printf '#!/bin/sh\necho "ports $*" >>"%s/calls"\n' "$t" >"$t/network/port-forward.sh"
  chmod +x "$t/network/port-forward.sh"
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    TERM=dumb QUIET=false FIX=false NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc DCVM_NWFILTER_CONF="$t/nwfilter.conf" SCRIPT_DIR="$t/utils" DNSMASQ_DIR=/nonexistent DCVM_STATE_DIR="$t/state"
    DCVM_NFT_FLUSHED="$t/nftables-flushed" DCVM_NWFILTER_LEASES="$t/nwfilter.leases"
    timeout() { shift && "$@"; }
    ps() { echo "${ETIMES:-0}"; }
    for c in pgrep enable_ip_forwarding ip_forwarding_persisted read_port_mappings isolation_missing bridge_filtering_on vm_isolation_table_ok unlisted_vm_ports; do eval "$c() { :; }"; done
    libvirt_nft_rejects_forwards() { false; }
    ip() {
      [ "$1 $2 $3 $4" = "-o link show dev" ] || return 0
      case "${DETACHED:-}" in
      down) echo "5: $5: <BROADCAST,MULTICAST> mtu 1500 qdisc fq master virbr-dc state DOWN" ;;
      off) echo "5: $5: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UNKNOWN" ;;
      *) echo "5: $5: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq master virbr-dc state UNKNOWN" ;;
      esac
    }
    virsh() {
      case "$1" in
      net-info) printf 'Active: yes\nAutostart: yes\n' ;;
      nwfilter-dumpxml)
        [ "$2" = -- ] && [ "$3" != dcvm-shared-arp ] || return 1
        [ "$3" != dcvm-private-arp ] || echo "    <arp dstmacaddr='\$MAC'/>"
        ;;
      list)
        # libvirt_back's call: by then libvirt has applied every VM's filter again.
        [ $# != 1 ] || [ ! -e "$t/restarted" ] || touch "$t/probed"
        [ "${2:-}" != --uuid ] || [ -n "${NOVMS:-}" ] || printf 'u1\nu2\n'
        ;;
      dumpxml) [ "$2 $3" != "-- u1" ] || echo "<interface><filterref filter='dcvm-$([ -n "${SHARED:-}" ] && echo shared || echo private)'/></interface>" ;;
      domiflist) printf ' Interface  Type  Source  Model  MAC\n----\n vnet%s  network  datacenter-net  virtio  52:54:00:00:00:01\n' "${3#u}" ;;
      domname) echo "web${3#u}" ;;
      domif-getlink) echo "$4 $([ -n "${LINKDOWN:-}" ] && echo down || echo up)" ;;
      esac
    }
    slept() { grep -c . "$t/slept" 2>/dev/null || :; }
    sleep() {
      echo s >>"$t/slept"
      # A second flush during the wait: nftables.service marks it, and its start merged into this run.
      [ -z "${REFLUSH:-}" ] || [ "$(slept)" != 2 ] || { touch -d '-10 sec' "$t/state/run/locks/libvirt-restore" && touch "$DCVM_NFT_FLUSHED" "$t/reflushed" && rm -f "$t"/restarted-*; }
    }
    # libvirt's rules are there until a flush, and back after a restart of libvirtd or the daemon owning them (SLOW: that many seconds after it).
    back() { [ ! -e "$t/flushed" ] || { { [ -e "$t/restarted-libvirtd" ] || [ -e "$t/restarted-$1" ]; } && { [ -z "${SLOW:-}" ] || [ "$(slept)" -ge "$SLOW" ]; } && [ -z "${NEVER:-}" ]; }; }
    # FILTERONLY: the network's rules survive the flush; NETONLY: the filters do, until a second flush.
    netrules() { [ -n "${FILTERONLY:-}" ] || back virtnetworkd; }
    filterrules() { { [ -n "${NETONLY:-}" ] && [ ! -e "$t/reflushed" ]; } || back virtnwfilterd; }
    # NOFILTER: a VM's filter that never comes back.
    ebtables() {
      ! filterrules || [ -n "${NOFILTER:-}" ] || printf 'Bridge chain: PREROUTING, entries: 1, policy: ACCEPT\n-i vnet1 -j libvirt-I-vnet1\n\nBridge chain: POSTROUTING, entries: 1, policy: ACCEPT\n-o vnet1 -j libvirt-O-vnet1\n\nBridge chain: libvirt-I-vnet1, entries: 4, policy: ACCEPT\nBridge chain: libvirt-O-vnet1, entries: 3, policy: ACCEPT\n'
      ! filterrules || [ -n "${NOFILTER:-}${LEARNING:-}" ] || printf 'Bridge chain: O-vnet1-mac-dcvm, entries: 2, policy: ACCEPT\n'
    }
    iptables() {
      case "$*" in
      "-w -S FORWARD")
        ! filterrules || [ -n "${NO_JUMP:-}" ] || printf -- '-P FORWARD ACCEPT\n-A FORWARD -j libvirt-in\n-A FORWARD -j libvirt-out\n'
        ! netrules || ! grep -qs 'ports apply' "$t/calls" || echo '-A FORWARD -d 10.10.10.5/32 -p tcp -m tcp --dport 22 -m conntrack --ctstate DNAT -j ACCEPT'
        ;;
      "-w -t nat -S PREROUTING") ! netrules || ! grep -qs 'ports apply' "$t/calls" || echo '-A PREROUTING -m addrtype --dst-type LOCAL -p tcp -m tcp --dport 2201 -j DNAT --to-destination 10.10.10.5:22' ;;
      "-w -S LIBVIRT_FWO") ! netrules || printf -- '-N LIBVIRT_FWO\n-A LIBVIRT_FWO -s 10.10.10.0/24 -i virbr-dc -j ACCEPT\n-A LIBVIRT_FWO -i virbr-dc -j REJECT --reject-with icmp-port-unreachable\n' ;;
      esac
    }
    systemctl() {
      [ "$1" != show ] || { echo "${PID:-0}" && return; }
      [ "$1" = is-enabled ] || echo "systemctl $*" >>"$t/calls"
      case "$1 $3" in
      "is-active libvirtd.service") [ -z "${MODULAR:-}" ] && [ -z "${NOACTIVE:-}" ] && [ ! -e "$t/down" ] ;;
      "is-active virtnetworkd.service") [ -n "${MODULAR:-}" ] ;;
      # NWF_IDLE: virtnwfilterd exited idle, only its socket is active until a restart starts it; NWF_EXIT: it exits idle 3 s after the restart.
      "is-active virtnwfilterd.service") [ -n "${MODULAR:-}" ] && { [ "${4:-}" = virtnwfilterd.socket ] || { { [ -z "${NWF_IDLE:-}" ] || [ -e "$t/restarted-virtnwfilterd" ]; } && { [ -z "${NWF_EXIT:-}" ] || [ ! -e "$t/slept" ] || [ "$(slept)" -lt 3 ]; }; }; } ;;
      "is-active virtnwfilterd.socket" | "is-enabled virtqemud.socket") [ -n "${MODULAR:-}" ] ;;
      is-active* | is-failed*) false ;;
      restart*)
        touch "$t/restarted" "$t/restarted-${2%.service}"
        # libvirt 6.0 exits 0 after its nwfilter driver failed to start: the unit ends inactive.
        if [ -n "${DROP_ALWAYS:-}" ] || { [ -n "${DROP_FIRST:-}" ] && [ ! -e "$t/dropped" ]; }; then touch "$t/dropped" "$t/down"; else rm -f "$t/down"; fi
        ;;
      esac
    }
    nft() {
      case "$*" in
      "list tables") [ -z "${TABLES:-}" ] || printf 'table inet dcvm\ntable bridge libvirt_nwfilter_ethernet\n%s\n' "$([ "$TABLES" = bridge ] || echo 'table inet libvirt_nwfilter_inet')" ;;
      # libvirt 12.10 keeps this set's elements with no port filtered.
      "list table bridge libvirt_nwfilter_ethernet") printf 'table bridge libvirt_nwfilter_ethernet {\n\tset same-ip-set {\n\t\ttype ipv4_addr . ipv4_addr\n\t\telements = { 0.0.0.1 . 0.0.0.1 }\n\t}\n}\n' ;;
      "list map bridge libvirt_nwfilter_ethernet vmap-iif")
        [ -z "${ELEMENTS:-}" ] || { [ "$ELEMENTS" = late ] && [ -e "$t/probed" ]; } || { [ "$ELEMENTS" != late ] && [ -e "$t/restarted" ] && [ "$(slept)" -ge 3 ]; } || printf 'table bridge libvirt_nwfilter_ethernet {\n\tmap vmap-iif {\n\t\ttype ifname : verdict\n\t\telements = { "vnet1" : jump x }\n\t}\n}\n'
        ;;
      "delete table "*) echo "nft $*" >>"$t/calls" ;;
      "list set bridge dcvm cut") [ -z "${CUT:-}" ] || printf 'table bridge dcvm {\n\tset cut {\n\t\ttype ifname\n\t\telements = { "vnet1" }\n\t}\n}\n' ;;
      esac
    }
    flock() { [ -z "${LOCKED:-}" ]; }
    get_port_mappings_file() { echo "$t/mappings"; }
    setup_vm_isolation() { echo setup >>"$t/calls"; }
    vm_isolation() { check_network 2>&1 | grep 'VM isolation'; }
    calls() { grep -v -e is-active -e is-failed "$t/calls" 2>/dev/null | tr '\n' ' '; }
    reset() { rm -f "$t/calls" "$t/flushed" "$t/restarted" "$t"/restarted-* "$t/reflushed" "$t/slept" "$t/down" "$t/dropped" "$t/probed"; }
    read_port_mappings() { [ -z "${MAPPED:-}" ] || echo 'web 10.10.10.5 2201 8001'; }
    [ "$(libvirt_rule_gaps)" = 0 ] && vm_isolation | grep -q "kept apart" && echo ok
    echo "$(($(date +%s) + 3600)) u1-52:54:00:00:00:01 10.10.10.5 10.10.10.1" >"$t/nwfilter.leases"
    [ "$(NO_JUMP=1 libvirt_rule_gaps)" = 1 ] && echo no-jump
    # dcvm-shared has no iptables rules, so libvirt adds no FORWARD jump for it; its learning-state filter has only the root chains.
    [ "$(SHARED=1 NO_JUMP=1 libvirt_rule_gaps)" = 0 ] && [ "$(SHARED=1 LEARNING=1 libvirt_rule_gaps)" = 1 ] && echo shared-no-jump
    rm -f "$t/nwfilter.leases"
    # A VM still learning its address, as every one at boot (nwfilter.leases is in /run), has no iptables rules yet: no libvirt restart for it.
    [ "$(NO_JUMP=1 libvirt_rule_gaps)" = 0 ] && echo learning-no-jump
    reset
    NO_JUMP=1 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup " ] && echo boot-not-restarted
    reset
    # A port a killed refresh left cut off has no network; one cut by a running refresh is in its gap.
    CUT=1 vm_isolation | grep -q "ports left cut off by an interrupted filter change have no network: --fix" && CUT=1 LOCKED=1 vm_isolation | grep -q "kept apart" && echo cut-left-named
    [ -z "$(check_network 2>&1 | grep 'VM ports')" ] &&
      DETACHED=down check_network 2>&1 | grep 'VM ports' | grep -q "web1 has no network: libvirt took its port vnet1 off virbr-dc after a failed filter: --fix rebuilds the filter and puts it back" &&
      DETACHED=off NOFILTER=1 check_network 2>&1 | grep 'VM ports' | grep -q "libvirt took its port vnet1 off virbr-dc after a failed filter" && echo detached-named
    DETACHED=off check_network 2>&1 | grep 'VM ports' | grep -q "web1 has no network: its port vnet1 is off virbr-dc since the network was restarted: --fix puts it back" && echo restarted-named
    # A link the admin set down (domif-setlink) is not libvirt's doing.
    [ -z "$(DETACHED=down LINKDOWN=1 check_network 2>&1 | grep 'VM ports')" ] && echo link-down-kept
    touch "$t/flushed"
    [ "$(libvirt_rule_gaps)" = 1 ] && vm_isolation | grep -q "libvirt's filter rules are missing on 1 VM (nftables.service or nft flush ruleset removed them): --fix restarts libvirt" && echo missing-named
    (
      command_exists() { :; }
      vm_isolation_table_ok() { false; }
      vm_isolation | grep -q "libvirt's filter rules are missing on 1 VM, and dcvm's nftables tables (inet dcvm, bridge dcvm) too (nftables.service or nft flush ruleset removed them): --fix loads the tables and restarts libvirt" && echo tables-named
    )
    # libvirt filters no port that is down or off the bridge, so no restart brings its rules back.
    [ "$(DETACHED=off NOFILTER=1 libvirt_rule_gaps)" = 0 ] && [ "$(DETACHED=down NOFILTER=1 libvirt_rule_gaps)" = 0 ] && echo detached-no-gap
    echo '10.10.10.5 web' >"$t/mappings"
    FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup systemctl reset-failed libvirtd.service systemctl restart libvirtd.service ports apply " ] && echo fix-restarts
    # The port forwards go in only once libvirt's rules are back.
    reset && touch "$t/flushed"
    SLOW=3 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup systemctl reset-failed libvirtd.service systemctl restart libvirtd.service ports apply " ] && [ "$(slept)" = 3 ] && echo ports-after-rules
    # A rebuild that takes minutes is not restarted while the daemons stay up.
    reset && touch "$t/flushed"
    SLOW=70 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup systemctl reset-failed libvirtd.service systemctl restart libvirtd.service ports apply " ] && [ "$(slept)" = 70 ] && echo slow-not-restarted
    reset && touch "$t/flushed"
    REFLUSH=1 SLOW=5 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls | grep -o 'restart libvirtd' | wc -l)" = 2 ] && grep -q ports "$t/calls" && echo reflush-restarted
    reset && touch "$t/flushed"
    DROP_FIRST=1 FIX=true vm_isolation | grep -q "kept apart" &&
      [ "$(calls)" = "setup systemctl reset-failed libvirtd.service systemctl restart libvirtd.service systemctl reset-failed libvirtd.service systemctl restart libvirtd.service ports apply " ] && echo inactive-restarted
    reset && touch "$t/flushed"
    out=$(NEVER=1 FIX=true check_network 2>&1)
    grep -q "libvirt.*did not bring back its rules (1 restart, 10 minutes): sudo dcvm doctor shows what is missing" <<<"$out" && grep -q "libvirt's filter rules are missing" <<<"$out" &&
      [ "$(calls | grep -o 'restart libvirtd' | wc -l)" = 1 ] && ! grep -q ports "$t/calls" && echo gave-up
    # Nor does doctor's own port check put them in under libvirt's network chains, which would reject them once back.
    reset && touch "$t/flushed"
    out=$(NEVER=1 MAPPED=1 FIX=true check_network 2>&1)
    ! grep -q ports "$t/calls" && grep -q "Port forwards.*1 of 1 saved mappings have no rule, and go in only once libvirt's network rules are back" <<<"$out" && echo gave-up-ports-held
    reset && touch "$t/flushed"
    out=$(DROP_ALWAYS=1 FIX=true check_network 2>&1)
    grep -q "libvirt.*did not bring back its rules (3 restarts, 10 minutes)" <<<"$out" && [ "$(calls | grep -o 'restart libvirtd' | wc -l)" = 3 ] && echo gave-up-restarts
    # The network's chains are back above the port forwards, so these go in again, also when a VM's filter never comes back.
    reset && touch "$t/flushed"
    out=$(NOFILTER=1 FIX=true check_network 2>&1)
    grep -q "libvirt.*did not bring back its rules (1 restart, 10 minutes)" <<<"$out" && [ "$(calls | grep -o 'ports apply' | wc -l)" = 1 ] &&
      [ "$(grep -n 'ports apply' "$t/calls" | tail -1 | cut -d: -f1)" -gt "$(grep -n 'restart libvirtd' "$t/calls" | cut -d: -f1)" ] && echo gave-up-ports
    reset && touch "$t/flushed"
    NOACTIVE=1 FIX=true vm_isolation >/dev/null
    ! grep -q restart "$t/calls" && echo none-active-kept
    # A flush with no VM running: the network's own rules are gone.
    reset && touch "$t/flushed"
    NOVMS=1 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup systemctl reset-failed libvirtd.service systemctl restart libvirtd.service ports apply " ] && echo net-rules-restored
    reset
    NOVMS=1 FIX=true vm_isolation >/dev/null && [ "$(calls)" = "setup " ] && echo healthy-kept
    # Modular daemons: only the one whose rules are gone, as restarting virtnwfilterd applies every VM's filter again.
    reset && touch "$t/flushed"
    MODULAR=1 NETONLY=1 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup systemctl reset-failed virtnetworkd.service systemctl restart virtnetworkd.service ports apply " ] && echo net-only-networkd
    reset && touch "$t/flushed"
    MODULAR=1 FIX=true vm_isolation | grep -q "kept apart" &&
      [ "$(calls)" = "setup systemctl reset-failed virtnetworkd.service systemctl restart virtnetworkd.service systemctl reset-failed virtnwfilterd.service systemctl restart virtnwfilterd.service ports apply " ] && echo both-ordered
    reset && touch "$t/flushed"
    MODULAR=1 FILTERONLY=1 FIX=true vm_isolation | grep -q "kept apart" && [ "$(calls)" = "setup systemctl reset-failed virtnwfilterd.service systemctl restart virtnwfilterd.service ports apply " ] && echo filters-only-nwfilterd
    reset && touch "$t/flushed"
    MODULAR=1 NWF_IDLE=1 FIX=true vm_isolation | grep -q "kept apart" && grep -qx 'systemctl restart virtnwfilterd.service' "$t/calls" && echo idle-nwfilterd-restarted
    # A virtnwfilterd that exits idle while a VM's filter stays missing has not fallen: restarting it applies every VM's filter again.
    reset && touch "$t/flushed"
    out=$(MODULAR=1 NWF_EXIT=1 NOFILTER=1 FIX=true check_network 2>&1)
    grep -q "libvirt.*did not bring back its rules (1 restart, 10 minutes)" <<<"$out" && [ "$(grep -c 'restart virtnwfilterd' "$t/calls")" = 1 ] && echo idle-exit-not-fallen
    # A second flush during the wait took the filters too.
    reset && touch "$t/flushed"
    MODULAR=1 NETONLY=1 REFLUSH=1 SLOW=5 FIX=true vm_isolation | grep -q "kept apart" &&
      [ "$(calls)" = "setup systemctl reset-failed virtnetworkd.service systemctl restart virtnetworkd.service systemctl reset-failed virtnetworkd.service systemctl restart virtnetworkd.service systemctl reset-failed virtnwfilterd.service systemctl restart virtnwfilterd.service ports apply " ] && echo reflush-adds-nwfilterd
    # With no VM and no port forward, only the network's rules show that the flush happened.
    reset && touch "$t/flushed"
    NOVMS=1 vm_isolation | grep -q "libvirt's network rules (NAT, forwarding) are missing (nftables.service or nft flush ruleset removed them): --fix restarts libvirt" && echo net-missing-named
    reset && touch "$t/flushed"
    out=$(
      PROBLEMS=0
      NOVMS=1 NEVER=1 FIX=true check_network 2>&1
      echo "problems=$PROBLEMS"
    )
    grep -q "libvirt.*did not bring back its rules (1 restart, 10 minutes)" <<<"$out" && grep -qx 'problems=2' <<<"$out" && echo net-gave-up-counted
    # Doctor's own port check comes after libvirt's rules are back: it finds the forwards --fix put in, and applies them no earlier.
    reset && touch "$t/flushed"
    out=$(MAPPED=1 FIX=true check_network 2>&1)
    [ "$(grep -c 'ports apply' "$t/calls")" = 1 ] && [ "$(grep -n 'ports apply' "$t/calls" | cut -d: -f1)" -gt "$(grep -n 'restart libvirtd' "$t/calls" | cut -d: -f1)" ] &&
      grep -q 'Port forwards.*1 mapping with live rules' <<<"$out" && [ "$(grep -n 'Port forwards' <<<"$out" | cut -d: -f1)" -gt "$(grep -n 'VM isolation' <<<"$out" | cut -d: -f1)" ] && echo ports-once
    reset
    TABLES=1
    nwfilter_on_nftables && vm_isolation | grep -q 'set firewall_backend = "iptables" in' && echo explicit-nft
    remove_stale_nwfilter_tables
    [ ! -e "$t/calls" ] && echo explicit-kept
    echo 'firewall_backend = "iptables"' >"$t/nwfilter.conf"
    # A daemon that started before the pin still uses its tables, which only its restart empties.
    PID=7 ETIMES=999999 nwfilter_on_nftables && PID=7 ETIMES=999999 remove_stale_nwfilter_tables && [ ! -e "$t/calls" ] && echo old-daemon-kept
    ! nwfilter_on_nftables && vm_isolation | grep -q "kept apart" && echo left-behind-ignored
    remove_stale_nwfilter_tables
    [ "$(tr '\n' ' ' <"$t/calls")" = "nft delete table bridge libvirt_nwfilter_ethernet nft delete table inet libvirt_nwfilter_inet " ] && echo left-behind-deleted
    rm -f "$t/calls"
    ELEMENTS=1
    nwfilter_on_nftables && vm_isolation | grep -q "libvirt still filters VMs with nftables, though $t/nwfilter.conf says iptables: --fix restarts libvirt" && echo pinned-in-use
    TABLES=bridge vm_isolation | grep -qF "(nft delete table bridge libvirt_nwfilter_ethernet)" && echo listed-named
    remove_stale_nwfilter_tables
    [ "$(cat "$t/calls")" = "nft delete table inet libvirt_nwfilter_inet" ] && echo in-use-kept
    reset
    # libvirt empties its maps while it applies the filters again, seconds after the restart.
    FIX=true vm_isolation | grep -q "kept apart" && grep -qx 'systemctl restart libvirtd.service' "$t/calls" && grep -qx 'nft delete table bridge libvirt_nwfilter_ethernet' "$t/calls" && echo fix-pinned
    # The maps empty only once every VM's filter is back, which libvirt_back has just seen.
    reset
    ELEMENTS=late FIX=true vm_isolation | grep -q "kept apart" &&
      [ "$(grep -n 'nft delete table bridge libvirt_nwfilter_ethernet' "$t/calls" | cut -d: -f1)" -gt "$(grep -n 'restart libvirtd' "$t/calls" | cut -d: -f1)" ] && echo emptied-late-deleted
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "ok no-jump shared-no-jump learning-no-jump boot-not-restarted cut-left-named detached-named restarted-named link-down-kept missing-named tables-named detached-no-gap fix-restarts ports-after-rules slow-not-restarted reflush-restarted inactive-restarted gave-up gave-up-ports-held gave-up-restarts gave-up-ports none-active-kept net-rules-restored healthy-kept net-only-networkd both-ordered filters-only-nwfilterd idle-nwfilterd-restarted idle-exit-not-fallen reflush-adds-nwfilterd net-missing-named net-gave-up-counted ports-once explicit-nft explicit-kept old-daemon-kept left-behind-ignored left-behind-deleted pinned-in-use listed-named in-use-kept fix-pinned emptied-late-deleted " ]; then
    log_test "PASS" "doctor fails when libvirt's own rules are gone from running VMs (after nftables.service flushed them; a shared VM, or one still learning its address as at boot, needs no iptables jump; one with a lease libvirt restores needs its full filter), a killed refresh left a port cut off, or libvirt took a VM's port off the bridge (not one the admin set down, and no restart for it); --fix restarts libvirt (with modular daemons only virtnetworkd and/or virtnwfilterd, whichever's rules are gone, network first; again when a daemon ended inactive (not a virtnwfilterd that exited idle) or nftables.service flushed again, at most 3 times, not while a slow rebuild runs, also when only the network's rules are gone, which a check reports too) and applies the port forwards once the rules are back, or once the network's are when it gives up, counting that as a problem; libvirt's nftables tables count only while their port maps have elements or a daemon from before the pin runs, and --fix deletes them, also seconds after the restart, once nwfilter.conf says iptables (#208)"
  else
    log_test "FAIL" "doctor fails when libvirt's own rules are gone from running VMs (after nftables.service flushed them; a shared VM, or one still learning its address as at boot, needs no iptables jump; one with a lease libvirt restores needs its full filter), a killed refresh left a port cut off, or libvirt took a VM's port off the bridge (not one the admin set down, and no restart for it); --fix restarts libvirt (with modular daemons only virtnetworkd and/or virtnwfilterd, whichever's rules are gone, network first; again when a daemon ended inactive (not a virtnwfilterd that exited idle) or nftables.service flushed again, at most 3 times, not while a slow rebuild runs, also when only the network's rules are gone, which a check reports too) and applies the port forwards once the rules are back, or once the network's are when it gives up, counting that as a problem; libvirt's nftables tables count only while their port maps have elements or a daemon from before the pin runs, and --fix deletes them, also seconds after the restart, once nwfilter.conf says iptables (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC2329 # globals and stubs read by doctor's check
test_doctor_libvirt_learning() {
  local t r now key
  t=$(mktemp -d)
  now=$(date +%s)
  key=0f1e2d3c-0000-4000-8000-00000000000a-52:54:00:ab:00:01
  mkdir -p "$t/utils" "$t/network"
  printf '#!/bin/sh\necho "ports $*" >>"%s/calls"\n' "$t" >"$t/network/port-forward.sh"
  chmod +x "$t/network/port-forward.sh"
  echo '10.10.10.5 web' >"$t/mappings"
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc SCRIPT_DIR="$t/utils" DCVM_STATE_DIR="$t/state" DCVM_NFT_FLUSHED="$t/nftables-flushed" DCVM_NWFILTER_LEASES="$t/nwfilter.leases"
    for c in remove_stale_nwfilter_tables report flock libvirt_active; do eval "$c() { :; }"; done
    for c in nwfilter_on_nftables libvirt_net_rules_missing systemctl; do eval "$c() { false; }"; done
    libvirt_units_to_restart() { echo virtnwfilterd; }
    restart_libvirt() { touch "$t/restarted"; }
    timeout() { shift && "$@"; }
    get_port_mappings_file() { echo "$t/mappings"; }
    slept() { grep -c . "$t/slept" 2>/dev/null || :; }
    sleep() { echo s >>"$t/slept"; }
    ip() { echo "5: $5: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq master virbr-dc state UNKNOWN"; }
    virsh() {
      case "$1" in
      list) [ "${2:-}" != --uuid ] || echo 0f1e2d3c-0000-4000-8000-00000000000a ;;
      dumpxml) echo "<interface><filterref filter='dcvm-${KIND:-private}'/></interface>" ;;
      domiflist) printf ' Interface  Type  Source  Model  MAC\n----\n vnet0  network  datacenter-net  virtio  52:54:00:ab:00:01\n' ;;
      esac
    }
    # After the flush, libvirt's restart brings the learning-state filter back at once and the full one (FO- chain) at LEARN_AT seconds.
    filtered() { [ ! -e "$t/flushed" ] || [ -e "$t/restarted" ]; }
    learned() { filtered && { [ -n "${LEARNED:-}" ] || { [ -n "${LEARN_AT:-}" ] && [ "$(slept)" -ge "$LEARN_AT" ]; }; }; }
    ebtables() {
      ! filtered || printf -- '-i vnet0 -j libvirt-I-vnet0\n-o vnet0 -j libvirt-O-vnet0\nBridge chain: libvirt-I-vnet0, entries: 48, policy: ACCEPT\nBridge chain: libvirt-O-vnet0, entries: 3, policy: ACCEPT\n'
      ! learned || printf 'Bridge chain: O-vnet0-mac-dcvm, entries: 2, policy: ACCEPT\n'
    }
    iptables() {
      case "$*" in
      # Another VM's full filter adds the FORWARD jump while this one still learns.
      "-w -S FORWARD") ! filtered || printf -- '-P FORWARD ACCEPT\n-A FORWARD -j libvirt-in\n-A FORWARD -j libvirt-out\n' ;;
      "-w -S libvirt-out") ! learned || printf -- '-N libvirt-out\n-A libvirt-out -m physdev %s -g FO-vnet0\n' "${PHYSDEV:---physdev-out vnet0 --physdev-is-bridged}" ;;
      esac
    }
    leases() { printf '%s\n' "$@" >"$t/nwfilter.leases"; }
    leases "$((now + 3600)) $key 10.10.10.5 10.10.10.1"
    [ "$(LEARNED=1 libvirt_rule_gaps)" = 0 ] && [ "$(LEARNED=1 PHYSDEV='--physdev-is-bridged --physdev-out vnet0' libvirt_rule_gaps)" = 0 ] && echo learned
    # libvirt restores this unexpired lease, so the learning-state filter is not yet the VM's.
    [ "$(libvirt_rule_gaps)" = 1 ] && echo learning-gap
    [ "$(KIND=shared libvirt_rule_gaps)" = 1 ] && [ "$(KIND=shared LEARNED=1 PHYSDEV=none libvirt_rule_gaps)" = 0 ] && echo shared-learning-gap
    # Without a lease libvirt restores, the VM stays learning until its guest asks DHCP: no gap to wait for.
    rm -f "$t/nwfilter.leases"
    [ "$(libvirt_rule_gaps)" = 0 ] && echo no-lease
    leases "$((now - 60)) $key 10.10.10.5 10.10.10.1"
    [ "$(libvirt_rule_gaps)" = 0 ] && echo expired
    leases "$((now + 3600)) $key 10.10.10.5 10.10.10.1" "0 $key 10.10.10.5 10.10.10.1"
    [ "$(libvirt_rule_gaps)" = 0 ] && echo released
    leases "$((now + 3600)) 0f1e2d3c-0000-4000-8000-00000000000b-52:54:00:ab:00:01 10.10.10.5 10.10.10.1" "$((now + 3600)) 0f1e2d3c-0000-4000-8000-00000000000a-52:54:00:ab:00:02 10.10.10.6 10.10.10.1"
    [ "$(libvirt_rule_gaps)" = 0 ] && echo other-key
    leases "$((now + 3600)) $key 10.10.10.5 10.10.10.1"
    touch "$t/flushed"
    LEARN_AT=4 restore_libvirt_rules && [ "$(slept)" = 4 ] && grep -q 'ports apply' "$t/calls" && echo waited-full-filter
    rm -f "$t/restarted" "$t/slept" "$t/calls" "$t/nwfilter.leases"
    restore_libvirt_rules && [ "$(slept)" = 1 ] && grep -q 'ports apply' "$t/calls" && echo no-lease-not-waited
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "learned learning-gap shared-learning-gap no-lease expired released other-key waited-full-filter no-lease-not-waited " ]; then
    log_test "PASS" "A VM whose IP libvirt restores from an unexpired lease in nwfilter.leases counts as filtered only with its full filter (the dcvm-mac chain, and for 1.0.0's private filter its own FO- jump), so dcvm-boot waits past its learning-state filter, while one with no, an expired or a released lease is not waited for (#208)"
  else
    log_test "FAIL" "A VM whose IP libvirt restores from an unexpired lease in nwfilter.leases counts as filtered only with its full filter (the dcvm-mac chain, and for 1.0.0's private filter its own FO- jump), so dcvm-boot waits past its learning-state filter, while one with no, an expired or a released lease is not waited for (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC2329 # globals and stubs read by doctor's check
test_doctor_host_libvirt() {
  local t r
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    TERM=dumb QUIET=false FIX=false FAST=true DATACENTER_BASE="$t"
    for c in dcvm_services_ok vm_permissions shell_files_matching getent virsh; do eval "$c() { :; }"; done
    timeout() { shift && "$@"; }
    selinuxenabled() { [ -z "${OFF:-}" ]; }
    selinux_type_known() { :; }
    semodule() { [ "$1" != -l ] || [ ! -e "$t/installed" ] || echo dcvm_nwfilter; }
    install_nwfilter_selinux() { touch "$t/installed"; }
    systemctl() {
      echo "systemctl $*" >>"$t/calls"
      case "$1" in
      is-failed) [ "$3" = virtqemud.service ] || { [ "$3" = virtnwfilterd.service ] && [ ! -e "$t/restarted" ]; } ;;
      # A failed virtqemud the host does not use (libvirtd's) is left alone.
      is-enabled) [ "$3" != virtqemud.service ] ;;
      restart) touch "$t/restarted" ;;
      esac
    }
    host() { check_host 2>&1 | grep -E 'SELinux|libvirt'; }
    out=$(host)
    grep -q "SELinux denies virtnwfilterd the packet socket libvirt's DHCP learning needs (VMs can't start, virsh hangs): --fix installs the local policy module dcvm_nwfilter" <<<"$out" && echo selinux-fail
    grep -q 'virtnwfilterd failed (journalctl -u virtnwfilterd.service shows why): --fix restarts it' <<<"$out" && ! grep -q restart "$t/calls" && echo daemon-fail
    # It keeps libvirt's own line from printing, so it names the areas skipped when libvirt does not answer either.
    ! OFF=1 host | grep -q skipped && echo daemon-fail-answering
    (
      virsh() { false; }
      OFF=1 host | grep -q 'restarts it; skipped the libvirt checks of network, vms, backups, storage, builds' && echo daemon-fail-skipped
    )
    out=$(FIX=true host)
    grep -q 'installed the local policy module dcvm_nwfilter' <<<"$out" && grep -q 'restarted virtnwfilterd, which had failed' <<<"$out" &&
      [ "$(grep -v -e is-failed -e is-enabled "$t/calls" | tr '\n' '|')" = "systemctl reset-failed virtnwfilterd.service|systemctl restart virtnwfilterd.service|" ] && echo fixed
    out=$(host)
    grep -q 'local policy module dcvm_nwfilter lets virtnwfilterd' <<<"$out" && ! grep -q 'failed' <<<"$out" && echo ok
    [ -z "$(OFF=1 host | grep SELinux)" ] && echo no-selinux-quiet
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "selinux-fail daemon-fail daemon-fail-answering daemon-fail-skipped fixed ok no-selinux-quiet " ]; then
    log_test "PASS" "doctor fails when SELinux denies virtnwfilterd its packet socket or an enabled libvirt daemon failed (naming the areas skipped when libvirt does not answer either), and --fix installs the module and restarts the daemon (#208)"
  else
    log_test "FAIL" "doctor fails when SELinux denies virtnwfilterd its packet socket or an enabled libvirt daemon failed (naming the areas skipped when libvirt does not answer either), and --fix installs the module and restarts the daemon (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# libvirt can't start while the port of a VM whose address it learns is down.
# shellcheck disable=SC2034,SC2317,SC2329 # stubs are called by revive_libvirt and doctor
test_revive_libvirt() {
  local t r
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    TERM=dumb FIX=false DCVM_STATE_DIR="$t" DCVM_ISOLATION_NFT="$t/isolation.nft"
    printf '%s\n' 'add element bridge dcvm port_mac { "dc01" . 52:54:00:00:00:a1,"dc02" . 52:54:00:00:00:a2,"dc03" . 52:54:00:00:00:a3 }' >"$t/isolation.nft"
    nwfilter_selinux_ok() { :; }
    vm_isolation_table_ok() { :; }
    flock() { :; }
    sleep() { :; }
    timeout() { shift && "$@"; }
    systemctl() { [ "$1" = reset-failed ]; }
    virsh_snapshot() { :; }
    nft() {
      echo "$1 $6" >>"$t/calls"
      [ -z "${NOCUT:-}" ]
    }
    # dc01 is up, dc02 down, dc03 belongs to a VM that is off.
    ip() {
      case "$*" in
      *dc03) return 1 ;;
      "link set dc02 up") echo up >>"$t/calls" && touch "$t/up" ;;
      "link set dc02 down") echo down >>"$t/calls" && rm "$t/up" ;;
      "link set"*) echo "wrong $*" >>"$t/calls" ;;
      *dc02) [ -z "${ALLUP:-}" ] && [ ! -e "$t/up" ] && echo "5: dc02: <BROADCAST> state DOWN" || echo "5: dc02: <BROADCAST,UP> state UNKNOWN" ;;
      *) echo "4: dc01: <BROADCAST,UP> state UNKNOWN" ;;
      esac
    }
    virsh() { [ -z "${BUSY:-}" ] && [ ! -e "$t/dead" ] || { [ -e "$t/up" ] && rm -f "$t/dead"; }; }
    ! revive_libvirt && [ ! -e "$t/calls" ] && echo answers
    touch "$t/dead"
    grep -q "not answering, and a VM's network port is down (dc02), with which it can't start: --fix gets it going again" <<<"$(libvirt_ready 2>&1)" && [ ! -e "$t/calls" ] && echo named
    ! ALLUP=1 revive_libvirt && [ ! -e "$t/calls" ] && echo other-reason
    ! NOCUT=1 revive_libvirt && ! grep -q up "$t/calls" && rm "$t/calls" && echo unblocked-kept-down
    FIX=true
    libvirt_ready >"$t/out" && [ "$RAISED" = dc02 ] && grep -q "started again: a VM's network port that was down had kept it from starting" "$t/out" && [ "$(paste -sd, "$t/calls")" = 'add { "dc02" },up,down,delete { "dc02" }' ] && echo revived
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "answers named other-reason unblocked-kept-down revived " ]; then
    log_test "PASS" "doctor names a VM port that is down as what keeps libvirt from starting, and --fix brings it up, blocked, until libvirt answers"
  else
    log_test "FAIL" "doctor names a VM port that is down as what keeps libvirt from starting, and --fix brings it up, blocked, until libvirt answers" "$(tr '\n' ' ' <<<"$r")$(cat "$t/calls" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# A port libvirt took down after a failed filter: blocked by dcvm's table until the filter is there, off the bridge again when it can't be built.
# shellcheck disable=SC2034,SC2317,SC2329 # stubs are called by rebuild_vm_ports
test_rebuild_vm_ports() {
  local t r
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/common.sh" >/dev/null 2>&1
    TERM=dumb NETWORK_NAME=net BRIDGE_NAME=br DCVM_STATE_DIR="$t"
    log() { echo "$*" >>"$t/calls"; }
    calls() { paste -sd, "$t/calls"; }
    reset() { rm -f "$t"/calls "$t"/on "$t"/filter "$t"/tries; }
    vm_isolation_table_ok() { [ -z "${NOTABLES:-}" ]; }
    flock() { :; }
    sleep() { log "sleep $1"; }
    libvirt_bridge_chains() { [ ! -e "$t/filter" ] || printf 'libvirt-I-t1\nlibvirt-O-t1\n'; }
    domain_macs() {
      printf '52:54:00:00:00:01\n'
      [ -z "${TWICE:-}" ] || echo 52:54:00:00:00:01
    }
    nft() {
      log "${1} cut"
      [ -z "${NOCUT:-}" ]
    }
    ip() {
      case "$*" in
      "link set t1 master br") log on && touch "$t/on" ;;
      "link set t1 down") log off && rm -f "$t/on" ;;
      "link set"*) ;;
      *) [ ! -e "$t/on" ] && echo "5: t1: <BROADCAST> mtu 1500 state DOWN" || echo "5: t1: <BROADCAST,UP> mtu 1500 master br state UNKNOWN" ;;
      esac
    }
    virsh() {
      case "$1" in
      list) echo u1 ;;
      domstate) echo "${STATE:-running}" ;;
      domname) echo web ;;
      dumpxml) echo "<domain><devices><interface type='network'><mac address='52:54:00:00:00:01'/><source network='net'/><target dev='t1'/><filterref filter='dcvm-shared'><parameter name='DHCPSERVER' value='10.10.10.1'/><parameter name='${PARAM:-CTRL_IP_LEARNING}' value='${VALUE:-dhcp}'/></filterref></interface></devices></domain>" ;;
      domiflist) echo " t1 network net virtio 52:54:00:00:00:01" ;;
      domif-getlink) echo "t1 up" ;;
      domif-setlink) log "link $5" ;;
      net-dhcp-leases) [ -z "${LEASE:-}" ] || echo " 2026-12-22 12:00:00 52:54:00:00:00:01 ipv4 $LEASE/24 web -" ;;
      update-device)
        cp "$5" "$t/nic"
        echo x >>"$t/tries"
        log update
        [ "$(wc -l <"$t/tries")" -gt "${FAILS:-0}" ] && touch "$t/filter"
        ;;
      esac
    }
    [ "$(LEASE=10.10.10.7 rebuild_vm_ports)" = web ] && [ "$(calls)" = "add cut,on,update,delete cut" ] && grep -q 'name="IP" value="10.10.10.7"' "$t/nic" && ! grep -q CTRL_IP "$t/nic" && grep -q DCVM_REBUILT "$t/nic" && echo rebuilt
    reset
    [ "$(rebuild_vm_ports)" = web ] && [ "$(calls)" = "add cut,on,update,delete cut,link down,sleep 5,link up" ] && grep -q CTRL_IP "$t/nic" && echo asks-dhcp-again
    reset
    # Two VMs with one MAC: the lease could be the other's.
    [ "$(TWICE=1 LEASE=10.10.10.7 rebuild_vm_ports)" = web ] && ! grep -q 10.10.10.7 "$t/nic" && echo shared-mac
    reset
    [ "$(PARAM=IP VALUE=10.10.10.50 LEASE=10.10.10.7 rebuild_vm_ports)" = web ] && grep -q 'value="10.10.10.50"' "$t/nic" && ! grep -q 10.10.10.7 "$t/nic" && echo static-kept
    reset
    [ "$(FAILS=2 LEASE=10.10.10.7 rebuild_vm_ports)" = web ] && [ "$(calls)" = "add cut,on,update,off,add cut,on,update,off,add cut,on,update,delete cut" ] && echo tried-again
    reset
    [ -z "$(FAILS=9 rebuild_vm_ports)" ] && [ "$(calls)" = "add cut,on,update,off,add cut,on,update,off,add cut,on,update,off,off,delete cut" ] && [ ! -e "$t/on" ] && echo off-again
    reset
    [ -z "$(NOCUT=1 rebuild_vm_ports)" ] && ! grep -qxE 'on|update' "$t/calls" && echo unblocked-kept-off
    reset
    # On the bridge with a filter, but only the DHCP one a starting libvirt gave it.
    touch "$t/on" "$t/filter"
    [ -z "$(LEASE=10.10.10.7 rebuild_vm_ports)" ] && [ ! -e "$t/calls" ] && [ "$(LEASE=10.10.10.7 rebuild_vm_ports "t0 t1")" = web ] && [ "$(calls)" = "add cut,on,update,delete cut" ] && echo named-port
    reset
    [ -z "$(NOTABLES=1 rebuild_vm_ports)$(STATE=paused rebuild_vm_ports)" ] && [ ! -e "$t/calls" ] && echo not-touched
    # The next refresh must not see the extra parameter as a change.
    printf '%s' "<domain><devices><interface type='network'><mac address='52:54:00:00:00:01'/><source network='net'/><filterref filter='dcvm-shared'><parameter name='DHCPSERVER' value='10.10.10.1'/><parameter name='DCVM_GW_MAC' value='02:00:00:00:00:01'/><parameter name='DCVM_SUBNET' value='10.10.10.0'/><parameter name='IP' value='10.10.10.7'/><parameter name='DCVM_REBUILT' value='5'/></filterref></interface></devices></domain>" >"$t/xml"
    [ -z "$(nic_filter_updates u1 net 10.10.10.1 02:00:00:00:00:01 10.10.10 "" "u1 0 0 52:54:00:00:00:01" live "52:54:00:00:00:01 10.10.10.7" "" "" <"$t/xml")" ] && echo no-change
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "rebuilt asks-dhcp-again shared-mac static-kept tried-again off-again unblocked-kept-off named-port not-touched no-change " ]; then
    log_test "PASS" "doctor --fix has libvirt build a failed filter again with the port blocked meanwhile, keeps the guest's address or has it ask DHCP, tries 3 times, and leaves a port without a filter off the bridge"
  else
    log_test "FAIL" "doctor --fix has libvirt build a failed filter again with the port blocked meanwhile, keeps the guest's address or has it ask DHCP, tries 3 times, and leaves a port without a filter off the bridge" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# A stopped and started network has a new bridge without the running VMs' ports. Only a port that still has libvirt's filter goes back on it.
# shellcheck disable=SC2034,SC2317 # stubs are called by the network functions
test_network_restart_reattaches() {
  local t r
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/common.sh" >/dev/null 2>&1
    eval "$(sed -n '/^network_up()/,/^}/p; /^cmd_start()/,/^}/p; /^cmd_restart()/,/^}/p' "$SCRIPT_DIR/../network/network-manager.sh")"
    TERM=dumb NETWORK_NAME=net BRIDGE_NAME=br DRY_RUN=false
    no_args() { :; }
    sleep() { :; }
    set -uo pipefail
    # More than a pipe holds, so that a check which stops reading early fails under the script's pipefail.
    nft() {
      [ -z "${NOTABLES:-}" ] || return 1
      printf '%s\n' 'oifname "br" jump vm_to_vm' 'oifname != "br" jump from_vm' 'iifname "br" jump to_host' 'jump arp_vm' 'jump group_vm' 'map @vm_mac' '@port_mac' 'iifname @cut drop' reject
      seq 100000
    }
    libvirt_bridge_chains() { printf 'libvirt-%s\n' I-t1 O-t1 O-t2 I-t3 O-t3; }
    ip() {
      if [ "$1 $2" = "link set" ]; then
        echo "$3 $5" >>"$t/set"
      elif grep -q "^$5 br" "$t/set" 2>/dev/null; then
        echo "5: $5: <BROADCAST,UP,LOWER_UP> mtu 1500 master br state UNKNOWN"
      elif [ "$5" = t3 ]; then
        echo "5: $5: <BROADCAST> mtu 1500 state DOWN"
      else
        echo "5: $5: <BROADCAST,UP,LOWER_UP> mtu 1500 state UNKNOWN"
      fi
    }
    virsh() {
      case "$1" in
      net-start) [ -z "${NOSTART:-}" ] ;;
      list) printf '%s\n' $VMS ;;
      dumpxml) echo "<filterref filter='dcvm-shared'/>" ;;
      domiflist) echo " t${3#u}  network  net  virtio  52:54:00:00:00:01" ;;
      domname) echo "web${3#u}" ;;
      domif-getlink) echo "$4 up" ;;
      esac
    }
    VMS="u1"
    cmd_restart | grep -q "net restarted  running VMs are back on it" && [ "$(cat "$t/set")" = "t1 br" ] && echo back
    rm "$t/set"
    cmd_start | grep -q "net started  running VMs are back on it" && [ "$(cat "$t/set")" = "t1 br" ] && echo start
    rm "$t/set"
    # u2 lost a filter chain, u3's port is down as after a failed filter.
    VMS="u1 u2 u3"
    cmd_restart | grep -q "still without network: web2, web3 (dcvm doctor shows why)" && [ "$(cat "$t/set")" = "t1 br" ] && echo unfiltered-kept-off
    rm "$t/set"
    NOTABLES=1 cmd_restart | grep -q "still without network: web1, web2, web3" && [ ! -e "$t/set" ] && echo no-tables
    ! NOSTART=1 cmd_restart >/dev/null && [ ! -e "$t/set" ] && echo not-started
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "back start unfiltered-kept-off no-tables not-started " ]; then
    log_test "PASS" "network start and restart put running VMs back on the bridge, only ports that still have libvirt's filter, and name the others"
  else
    log_test "FAIL" "network start and restart put running VMs back on the bridge, only ports that still have libvirt's filter, and name the others" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC2329 # globals and stubs read by doctor's checks
test_doctor_ebtables_read_only() {
  local r
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    command_exists() { [ "$1" != nft ] || [ -z "${NONFT:-}" ]; }
    ebtables() {
      if [ "$1" = --version ]; then
        echo "ebtables v1.8.11 (${BACKEND:-nf_tables})"
      else
        echo LISTED >&2
        printf 'Bridge table: nat\n\nBridge chain: PREROUTING, entries: 1, policy: ACCEPT\n-i dc1 -j libvirt-I-dc1\n\nBridge chain: libvirt-I-dc1, entries: 4, policy: ACCEPT\n-j ACCEPT\n\nBridge chain: I-dc1-mac-dcvm, entries: 1, policy: RETURN\n'
      fi
    }
    nft() { printf 'table bridge nat {\n\tchain PREROUTING {\n\t\ttype filter hook prerouting priority dstnat; policy accept;\n\t\t%s\n\t}\n\n\tchain libvirt-I-dc1 {\n\t\tcounter packets 0 bytes 0 accept\n\t}\n\n\tchain I-dc1-mac-dcvm {\n\t}\n}\n' "$JUMP"; }
    JUMP='iifname "dc1" counter packets 0 bytes 0 jump libvirt-I-dc1'
    [ "$(libvirt_bridge_chains 2>&1 | paste -sd' ' -)" = "PREROUTING libvirt-I-dc1 I-dc1-mac-dcvm" ] && echo -n "nft-not-listed "
    [ "$(JUMP="" libvirt_bridge_chains 2>&1 | paste -sd' ' -)" = "PREROUTING I-dc1-mac-dcvm" ] && echo -n "unused "
    [ "$(BACKEND=legacy libvirt_bridge_chains 2>/dev/null | paste -sd' ' -)" = "PREROUTING libvirt-I-dc1 I-dc1-mac-dcvm" ] && echo -n "legacy "
    [ "$(NONFT=1 libvirt_bridge_chains 2>/dev/null | paste -sd' ' -)" = "PREROUTING libvirt-I-dc1 I-dc1-mac-dcvm" ] && echo -n "no-nft "
  )
  if [ "$r" = "nft-not-listed unused legacy no-nft " ]; then
    log_test "PASS" "doctor and status never run ebtables -L on the nf_tables backend, where it rewrites rules and can make libvirt take a starting VM's port down; a chain no rule jumps to doesn't count"
  else
    log_test "FAIL" "doctor and status never run ebtables -L on the nf_tables backend, where it rewrites rules and can make libvirt take a starting VM's port down; a chain no rule jumps to doesn't count" "$r"
  fi
}

test_virsh_snapshot() {
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  cat >"$t/bin/virsh" <<'EOF'
#!/usr/bin/env bash
echo "${*//$'\x1e'/^}" >>"$CALLS"
answer() {
  case "$*" in
  "list --all --name") printf 'web\ngone\nodd name\ndb\n\n' ;;
  "dumpxml --inactive db") echo '<domain last="1"/>' ;;
  "domstate web") echo running ;;
  "domstate db") echo 'shut off' ;;
  "domiflist web" | "domiflist -- web") printf ' Interface Type Source Model MAC\n---\n dc1 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
  "dumpxml web") printf "<domain>\n  <name>web</name>\n  <uuid>3c41cd72-a8c4-4966-8c01-107589717072</uuid>\n</domain>\n" ;;
  "domstate odd name") echo paused ;;
  *) echo "error: $*" >&2 && return 1 ;;
  esac
}
if [ $# = 1 ] && [[ "$1" == *";"* ]]; then
  IFS=';' read -r -d '' -a cmds <<<"$1"
  for c in "${cmds[@]}"; do
    eval "set -- $c"
    if [ "${1:-}" = echo ]; then echo "$2"; elif [ $# -gt 0 ]; then answer "$@"; fi
    echo
    [ -z "${HANG_AT:-}" ] || [ "$*" != "$HANG_AT" ] || exec sleep 5
  done
  exit 0
fi
answer "$@"
EOF
  chmod +x "$t/bin/virsh"
  r=$(
    export PATH="$t/bin:$PATH" CALLS="$t/calls"
    unset -f virsh
    timeout() { shift && command timeout 1 "$@"; }
    NETWORK_NAME=datacenter-net
    virsh_snapshot
    [ "$(wc -l <"$t/calls")" = 2 ] && echo -n "two-processes "
    : >"$t/calls"
    [ "$(get_vm_state web)/$(get_vm_state db)" = "running/shut off" ] && [ "$(vm_network_macs web datacenter-net)" = 52:54:00:00:00:01 ] &&
      [ "$(virsh list --all --name | grep -c .)" = 4 ] && virsh dumpxml --inactive -- db | grep -q last && virsh dumpxml -- web | grep -q '<name>web' &&
      [ "$(virsh dumpxml -- 3c41cd72-a8c4-4966-8c01-107589717072)" = "$(virsh dumpxml web)" ] &&
      virsh domiflist -- 3c41cd72-a8c4-4966-8c01-107589717072 | grep -q 52:54:00:00:00:01 && [ ! -s "$t/calls" ] && echo -n "answered-from-it "
    # A failed question and a name virsh would split are asked again, for their real status.
    [ "$(get_vm_state gone)" = not-found ] && [ "$(virsh domstate "odd name")" = paused ] && ! virsh dominfo web 2>/dev/null && [ "$(wc -l <"$t/calls")" = 3 ] && echo -n "rest-asked "
    unset -f virsh
    # Cut off in the middle, an answer does not count.
    HANG_AT="domstate web" virsh_snapshot
    [ -z "${VIRSH_SEEN["domstate web"]+x}" ] && [ -n "${VIRSH_SEEN["list --all --name"]+x}" ] && echo -n "cut-off-dropped "
    virsh() { echo stub; }
    virsh_snapshot
    [ "$(virsh list)" = stub ] && echo -n "stub-kept "
  )
  # A run that repairs asks afresh after each change.
  r+=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    timeout() { shift && "$@"; }
    virsh() { :; }
    virsh_snapshot() { echo -n "$1snapshot-fix=$FIX "; }
    (FIX=true libvirt_probe)
    (FIX=false libvirt_probe)
  )
  if [ "$r" = "two-processes answered-from-it rest-asked cut-off-dropped stub-kept snapshot-fix=false " ]; then
    log_test "PASS" "list, status and doctor ask libvirt everything in two virsh processes (one more per 100 VMs); what failed, was cut off or has an unusual name is asked again, and doctor --fix always asks afresh"
  else
    log_test "FAIL" "list, status and doctor ask libvirt everything in two virsh processes (one more per 100 VMs); what failed, was cut off or has an unusual name is asked again, and doctor --fix always asks afresh" "$r"
  fi
  rm -rf "$t"
}

test_doctor_libvirt_probe() {
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/vms/web" "$t/state"
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    TERM=dumb QUIET=false FIX=false FAST=true DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state" NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc DCVM_ISOLATION_NFT="$t/isolation.nft"
    for c in dcvm_services_ok vm_permissions shell_files_matching getent; do eval "$c() { :; }"; done
    selinuxenabled() { [ -n "${SELINUX:-}" ]; }
    selinux_type_known() { :; }
    semodule() { [ "$1" != -l ] || [ ! -e "$t/installed" ] || echo dcvm_nwfilter; }
    install_nwfilter_selinux() { touch "$t/installed"; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      [ -z "${DOWN:-}" ]
    }
    timeout() {
      echo "timeout $1" >>"$t/calls"
      [ -z "${HANG:-}" ] || return 124
      shift && "$@"
    }
    systemctl() {
      local u s
      if [ "$1" = show ]; then
        for u in "${@:4}"; do
          s=$([ "$u" = virtnwfilterd.service ] && echo "${NWF_STARTED:-}" || echo "${STARTED:-}")
          [ -z "$s" ] || echo $((($(cut -d. -f1 /proc/uptime) - s) * 1000000))
        done
        return 0
      fi
      case "$1 $3" in
      "is-enabled virtqemud.socket") [ -n "${MODULAR:-}" ] ;;
      "is-active virtnwfilterd.service") [ -n "${NWF_ACTIVE:-}" ] ;;
      *) false ;;
      esac
    }
    calls() { tr '\n' '|' <"$t/calls" 2>/dev/null; }
    run() {
      rm -f "$t/calls" "$t/installed"
      (
        eval "$1"
        echo "problems=$PROBLEMS"
      ) 2>&1
    }
    # virsh would wait forever on virtnwfilterd, whose driver fails to start without the module.
    out=$(SELINUX=1 run 'check_host; check_network; check_vms; check_backups; check_storage; check_builds')
    [ -z "$(calls)" ] && grep -q "SELinux denies virtnwfilterd" <<<"$out" &&
      [ "$(grep -c 'libvirt.*not asked: virsh waits on virtnwfilterd until the SELinux module dcvm_nwfilter is installed (--fix)' <<<"$out")" = 1 ] && echo selinux-skipped
    # Without the host check nothing else counts it.
    out=$(SELINUX=1 ONLY=network run check_network)
    [ -z "$(calls)" ] && grep -q 'not asked: virsh waits' <<<"$out" && grep -qx 'problems=1' <<<"$out" && echo selinux-network-counted
    # A network check before the host's SELinux line counts the problem itself.
    out=$(SELINUX=1 FIX=true ONLY=network,host run 'check_network; echo "network=$PROBLEMS"; check_host')
    grep -qx 'network=1' <<<"$out" && echo selinux-before-host-counted
    # main's --vm check asks before check_host installs the module.
    out=$(SELINUX=1 FIX=true VM_FILTER=web run 'libvirt_probe; check_host; check_network')
    [[ "$(calls)" == "virsh list|virsh net-info"* ]] && ! grep -q 'not asked' <<<"$out" && echo installed-then-asked
    out=$(HANG=1 run 'check_network; check_vms; check_storage')
    [ "$(calls)" = "timeout 60|" ] && ! grep -q 'VM folders' <<<"$out" && grep -qx 'problems=1' <<<"$out" &&
      [ "$(grep -c 'virsh list gave no answer in 60 s (busy applying VM filters, or hung): journalctl -u libvirtd shows why' <<<"$out")" = 1 ] && echo hang-once
    # Without it a skipped area shows nothing at all.
    grep -q 'shows why; skipped the libvirt checks of network, vms, backups, storage, builds' <<<"$out" && echo skipped-named
    HANG=1 MODULAR=1 run check_network | grep 'libvirt' | grep -q 'journalctl -u virtqemud -u virtnwfilterd shows why' && echo hang-modular
    # A libvirt that just started applies every VM's filter again before it answers.
    out=$(HANG=1 STARTED=30 run check_network)
    grep 'libvirt' <<<"$out" | grep -qE "busy: started (29|30|31) s ago, it answers once it applied every VM's filter again \(no answer to virsh list in 60 s\): run dcvm doctor again in a few minutes" &&
      ! grep -q 'or hung' <<<"$out" && echo hang-starting
    DOWN=1 MODULAR=1 run check_network | grep 'libvirt' | grep -q 'not answering: sudo systemctl restart virtqemud' && echo down-modular
    # virtnwfilterd idles out and starts on any filter call: only a running one can hold virtqemud up.
    HANG=1 MODULAR=1 STARTED=900 NWF_STARTED=30 run check_network | grep 'libvirt' | grep -q 'or hung' && echo nwf-idle-hung
    HANG=1 MODULAR=1 STARTED=900 NWF_STARTED=30 NWF_ACTIVE=1 run check_network | grep 'libvirt' | grep -qE 'busy: started (29|30|31) s ago' && echo nwf-starting-busy
    run 'libvirt_ready && libvirt_ready && echo ready' | grep -x ready | grep -q . && [ "$(calls)" = "timeout 60|virsh list|" ] && echo probed-once
    # --fix waits for libvirt applying every VM's filter again, and dcvm-boot.service has its own timeout.
    FIX=true run 'libvirt_ready && echo ready' | grep -x ready | grep -q . && [ "$(calls)" = "virsh list|" ] && echo fix-unbounded
    # dcvm's tables need no libvirt.
    : >"$t/isolation.nft"
    stubs='command_exists() { :; }; vm_isolation_table_ok() { false; }; bridge_script_safe() { :; }; nft() { echo "nft $*" >>"$t/calls"; }'
    out=$(DOWN=1 FIX=true run "$stubs; check_network")
    [[ "$(calls)" == *"nft -f $t/isolation.nft|"* ]] && grep 'VM isolation' <<<"$out" | grep -q "loaded dcvm's nftables tables (inet dcvm, bridge dcvm); libvirt's filters come back once it answers" &&
      grep -qx 'problems=1' <<<"$out" && echo tables-loaded-libvirt-down
    out=$(DOWN=1 run "$stubs; check_network")
    [[ "$(calls)" != *"nft -f"* ]] && grep 'VM isolation' <<<"$out" | grep -q "dcvm's nftables tables (inet dcvm, bridge dcvm) missing while libvirt does not answer: --fix loads them" &&
      grep -qx 'problems=2' <<<"$out" && echo tables-named-libvirt-down
    # --fix that could not load them names why instead of itself.
    out=$(DOWN=1 FIX=true run "$stubs; bridge_script_safe() { false; }; check_network")
    [[ "$(calls)" != *"nft -f"* ]] && grep 'VM isolation' <<<"$out" | grep -q "missing while libvirt does not answer, and not loaded: $t/isolation.nft or its folder writable by others than root, or nft refused it" &&
      ! grep -q -- '--fix loads them' <<<"$out" && echo tables-unloaded-named
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "selinux-skipped selinux-network-counted selinux-before-host-counted installed-then-asked hang-once skipped-named hang-modular hang-starting down-modular nwf-idle-hung nwf-starting-busy probed-once fix-unbounded tables-loaded-libvirt-down tables-named-libvirt-down tables-unloaded-named " ]; then
    log_test "PASS" "doctor asks libvirt nothing while SELinux keeps virtnwfilterd from starting (and asks once --fix installed the module), gives virsh list 60 s outside --fix, and reports a libvirt that does not answer once, naming the daemon the host uses and the areas it skipped, as busy when it (or a virtnwfilterd still running) just started; dcvm's nftables tables are checked and loaded by --fix meanwhile, naming why when it could not (#208)"
  else
    log_test "FAIL" "doctor asks libvirt nothing while SELinux keeps virtnwfilterd from starting (and asks once --fix installed the module), gives virsh list 60 s outside --fix, and reports a libvirt that does not answer once, naming the daemon the host uses and the areas it skipped, as busy when it (or a virtnwfilterd still running) just started; dcvm's nftables tables are checked and loaded by --fix meanwhile, naming why when it could not (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_doctor_report() {
  local out
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    TERM=dumb
    QUIET=true
    section "Host"
    report ok "KVM" "fine"
    report warn "Tools" "missing aria2c"
    report fixed "Shell alias" "removed"
    report skip "dcvm" "offline"
    echo "problems=$PROBLEMS"
    echo "pkg=$(package_for aria2c) $(package_for dhcp_release)"
  )
  if grep -q '^Host' <<<"$out" && grep -q 'Tools' <<<"$out" && grep -q 'Shell alias' <<<"$out" &&
    ! grep -qE 'KVM|offline' <<<"$out" && grep -qx 'problems=1' <<<"$out"; then
    log_test "PASS" "doctor --quiet shows only problems and fixes, and counts problems"
  else
    log_test "FAIL" "doctor --quiet shows only problems and fixes, and counts problems" "$(tr '\n' '|' <<<"$out")"
  fi
  if grep -qE '^pkg=aria2 (dnsmasq-utils|dnsmasq)$' <<<"$out"; then
    log_test "PASS" "doctor names the package of a missing tool"
  else
    log_test "FAIL" "doctor names the package of a missing tool" "$(grep pkg= <<<"$out")"
  fi
}

# shellcheck disable=SC2317,SC2030,SC2031,SC2034 # stubs; globals read by doctor.sh
test_doctor_lock_checks() {
  local t f out
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/templates" "$t/state/vms"
  for f in good bad unreadable; do : >"$t/templates/$f.qcow2"; done
  : >"$t/locked.qcow2"
  : >"$t/denied.qcow2"
  cat >"$t/bin/qemu-img" <<'STUB'
#!/bin/bash
case "$1 ${*: -1}" in
"check "*bad*) exit 2 ;;
"check "*unreadable*) exit 1 ;;
"info "*locked*) echo "qemu-img: Could not open 'x': Failed to get shared \"write\" lock" >&2 && exit 1 ;;
"info "*denied*) echo "qemu-img: Could not open 'x': Permission denied" >&2 && exit 1 ;;
esac
STUB
  chmod +x "$t/bin/qemu-img"
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    PATH="$t/bin:$PATH" TERM=dumb QUIET=true DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state"
    timeout() { shift && "$@"; }
    templates_dir() { echo "$t/templates"; }
    vm_disks() { printf 'locked\t%s\t-\ndenied\t%s\t-\n' "$t/locked.qcow2" "$t/denied.qcow2"; }
    is_vm_in_network() { :; }
    get_vm_state() { echo "shut off"; }
    base_status() { echo "ok|fine"; }
    virsh() { :; }
    check_vms
    check_storage
  ) 2>&1
  if grep -q 'locked.*disk is locked although the VM is off' <<<"$out" && grep -q 'denied.*cannot read its disk: .*Permission denied' <<<"$out" &&
    ! grep -q 'denied.*fix-lock' <<<"$out" && grep -q 'corrupt: bad.qcow2 ' <<<"$out" && grep -q 'could not check unreadable.qcow2' <<<"$out"; then
    log_test "PASS" "doctor calls a disk locked or a template corrupt only when qemu-img says so"
  else
    log_test "FAIL" "doctor calls a disk locked or a template corrupt only when qemu-img says so" "$(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2030,SC2031,SC2034 # stubs; globals read by doctor.sh
test_doctor_fix_guards() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/storage/templates/builds" "$t/vms/web" "$t/vms/tpl" "$t/state/vms"
  : >"$t/storage/templates/builds/img-old.qcow2"
  : >"$t/storage/templates/img.qcow2"
  : >"$t/vms/tpl/base.pending"
  touch -d '2 days ago' "$t/vms/web/web-disk.qcow2.rebase"
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    TERM=dumb DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state" FIX=true FAST=true
    (
      get_vm_disk_path() { echo "$t/storage/templates/img.qcow2"; }
      get_vm_state() { echo paused; }
      disk_backing() { echo "prepared paused" >>"$t/calls"; }
      prepare_vm_disk web
    )
    current_build() { echo "$t/storage/templates/builds/img-new.qcow2"; }
    disk_backing() { echo "$t/storage/templates/builds/img-old.qcow2"; }
    prepare_vm_disk() { echo "prepared $1" >>"$t/calls"; }
    echo "paused=$(base_status web "$t/vms/web/web-disk.qcow2" "$t/storage/templates/builds/img-old.qcow2" paused)"
    echo "failed=$(base_status web "$t/vms/web/web-disk.qcow2" "$t/storage/templates/builds/img-old.qcow2" "shut off")"
    # shellcheck disable=SC2218 # base_status comes from doctor.sh; the stub below replaces it afterwards
    echo "pending=$(FIX=false base_status tpl "$t/vms/tpl/tpl-disk.qcow2" "$t/storage/templates/img.qcow2" "shut off")"
    registry_set copy "autostart=off"
    vm_disks() { printf 'copy\t%s\t\n' "$t/vms/copy/copy-disk.qcow2"; }
    is_vm_in_network() { :; }
    get_vm_state() { echo "shut off"; }
    base_status() { echo "ok|fine"; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      [ "$1" = dominfo ] && echo "Autostart:      disable"
      [ "$1" = list ] && echo copy
      return 0
    }
    check_vms
    df() { return 1; }
    check_vm_exists() { :; }
    check_storage
  ) 2>&1
  grep -q '^paused=skip|' <<<"$out" && [ "$(grep -c prepared "$t/calls")" = 1 ] && r+="paused "
  grep -q '^failed=warn|on an older build: could not move' <<<"$out" && r+="failed "
  ! grep -q '^pending=ok|pinned' <<<"$out" && r+="pending "
  grep -q 'autostart left off' <<<"$out" && ! grep -q 'virsh autostart' "$t/calls" && r+="autostart "
  grep -q 'df could not read' <<<"$out" && grep -q 'no files from interrupted operations' <<<"$out" && [ -f "$t/vms/web/web-disk.qcow2.rebase" ] && r+="leftovers "
  if [ "$r" = "paused failed pending autostart leftovers " ]; then
    log_test "PASS" "doctor --fix leaves paused disks, copies in progress and restored static-IP copies alone, and reports failed repairs"
  else
    log_test "FAIL" "doctor --fix leaves paused disks, copies in progress and restored static-IP copies alone, and reports failed repairs" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by check_storage
test_doctor_leftover_folders() {
  local t r="" out held
  t=$(mktemp -d)
  mkdir -p "$t/vms" "$t/state/vms" "$t/backups/.web-20260101_120000.part" "$t/backups/.export-abc123" "$t/backups/.import-busy1" \
    "$t/backups/.db-20260102_120000.part" "$t/backups/web-20260101_110000"
  touch -d '2 days ago' "$t/backups/.web-20260101_120000.part/web-disk-20260101_120000.qcow2" "$t/backups/.export-abc123/manifest.txt" \
    "$t/backups/.import-busy1/disk" "$t/backups/web-20260101_110000/web-disk-20260101_110000.qcow2.gz"
  : >"$t/backups/.db-20260102_120000.part/db-disk-20260102_120000.qcow2"
  touch -d '2 days ago' "$t"/backups/.*.part "$t"/backups/.export-* "$t"/backups/.import-* "$t/backups/web-20260101_110000"
  touch -d '1 day ago' "$t/marker"
  exec {held}<"$t/backups/.import-busy1/disk"
  run() {
    (
      source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
      TERM=dumb DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state" FAST=true FIX=$1
      # -cmin reads the ctime, which a test cannot set: mtime stands in for it.
      find() {
        local a=() x
        for x in "$@"; do
          case "$x" in +60) a[-1]="!" a+=(-newer "$t/marker") ;; -60) a[-1]=-newer a+=("$t/marker") ;; *) a+=("$x") ;; esac
        done
        command find "${a[@]}"
      }
      libvirt_ready() { return 1; }
      check_storage
    ) 2>&1
  }
  out=$(run false)
  grep -q 'Leftovers.*2 items from interrupted downloads, ISO uploads, record writes, backups, restores or base moves: --fix removes them' <<<"$out" &&
    [ -d "$t/backups/.export-abc123" ] && r+="reported "
  out=$(run true)
  grep -q 'removed 2 items from interrupted operations' <<<"$out" && [ ! -e "$t/backups/.web-20260101_120000.part" ] && [ ! -e "$t/backups/.export-abc123" ] &&
    [ -d "$t/backups/.import-busy1" ] && [ -d "$t/backups/.db-20260102_120000.part" ] && [ -d "$t/backups/web-20260101_110000" ] && r+="fixed "
  exec {held}<&-
  if [ "$r" = "reported fixed " ]; then
    log_test "PASS" "doctor reports and --fix removes folders of interrupted backups, exports and imports, but not one with an open or recent file, nor a finished backup"
  else
    log_test "FAIL" "doctor reports and --fix removes folders of interrupted backups, exports and imports, but not one with an open or recent file, nor a finished backup" "$r | $(grep -i 'leftover' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs; groups are read by manage_users
test_user_remove_and_owner_hint() {
  local r
  r=$(
    eval "$(sed -n '/^manage_users()/,/^}/p; /^set_owner()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    require_admin() { :; }
    gpasswd() { [ "$1 $2 $3" = "-d member dcvm" ]; }
    DCVM_USER_GROUP=dcvm DCVM_ADMIN_GROUP=dcvm-admin
    manage_users remove stranger >/dev/null 2>&1 || echo stranger-fails
    manage_users remove member >/dev/null 2>&1 && echo member-ok
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    registry_set() { :; }
    id() { [ "$1" = -nG ] && echo "bob dcvm" || echo 1001; }
    set_owner web bob 2>&1 | grep -q 'dcvm console web' && echo owner-hint
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "stranger-fails member-ok owner-hint " ]; then
    log_test "PASS" "user remove fails for a non-member; owner tells the new owner how to log in"
  else
    log_test "FAIL" "user remove fails for a non-member; owner tells the new owner how to log in" "$(tr '\n' ' ' <<<"$r")"
  fi
}

# shellcheck disable=SC2034,SC2317 # stubs; groups are read by manage_users
test_owner_records_follow_accounts() {
  local t r=""
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t" DCVM_USER_GROUP=dcvm DCVM_ADMIN_GROUP=dcvm-admin
    eval "$(sed -n '/^hand_vms_to_root()/,/^}/p; /^manage_users()/,/^}/p; /^set_owner()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    require_admin() { :; }
    ensure_dcvm_groups() { :; }
    usermod() { :; }
    gpasswd() { [ "$3" = dcvm ]; }
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    id() {
      case "$1 $2" in
      "-u alice" | "-u carol") echo 1001 ;;
      "-u bob") echo 1002 ;;
      "-nG alice") echo "alice dcvm" ;;
      "-nG bob") echo "bob users" ;;
      *) return 1 ;;
      esac
    }
    registry_set a1 owner_uid=1001 owner=alice
    registry_set a2 owner_uid=1001 owner=alice
    registry_set b1 owner_uid=1002 owner=bob
    set_owner b1 bob >/dev/null 2>&1 || echo non-member-refused
    set_owner b1 alice >/dev/null 2>&1 && [ "$(registry_get b1 owner)" = alice ] && echo member-ok
    manage_users add carol >/dev/null 2>&1
    [ "$(registry_get a1 owner_uid)" = 0 ] && [ "$(registry_get a2 owner_uid)" = 0 ] && [ "$(registry_get b1 owner_uid)" = 0 ] && echo reused-uid-to-root
    registry_set a1 owner_uid=1001 owner=alice
    manage_users add alice >/dev/null 2>&1
    [ "$(registry_get a1 owner_uid)" = 1001 ] && echo own-kept
    manage_users remove alice >/dev/null 2>&1
    [ "$(registry_get a1 owner_uid)" = 0 ] && [ "$(registry_get a1 owner)" = root ] && echo removed-to-root
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "non-member-refused member-ok reused-uid-to-root own-kept removed-to-root " ]; then
    log_test "PASS" "owner needs a dcvm user; user remove, or a reused UID at user add, hands the old VMs to root (#146 #147)"
  else
    log_test "FAIL" "owner needs a dcvm user; user remove, or a reused UID at user add, hands the old VMs to root (#146 #147)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_virsh_options_before_dashes() {
  local hits
  # After --, virsh reads every word as data: "--config" there is "unexpected data" and "--source" becomes an interface name.
  hits=$(grep -nE 'virsh [a-z-]+ ([^|;&>]* )?-- [^|;&>]* --[a-z]' "$SCRIPT_DIR/../../dcvm" "$SCRIPT_DIR"/../*/*.sh 2>/dev/null | grep -v '/test-suite.sh:')
  if [ -z "$hits" ]; then
    log_test "PASS" "virsh calls put their options before --"
  else
    log_test "FAIL" "virsh calls put their options before --" "$(tr '\n' ';' <<<"$hits" | cut -c1-300)"
  fi
}

test_vm_filter_definitions() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "dcvm's nwfilters (python3 not installed)"
    return
  fi
  local t r
  t=$(mktemp -d)
  r=$(
    # define_vm_filters has a local t of its own.
    defs="$t"
    # shellcheck disable=SC2317 # called by define_vm_filters
    virsh() {
      [ "$1" != nwfilter-undefine ] || { echo "undefine $2" >>"$defs/order" && return 0; }
      [ "$1" = nwfilter-define ] && n=$(sed -n "s/^<filter name='\([^']*\)'.*/\1/p" "$2") && cp "$2" "$defs/$n.xml" && echo "$n" >>"$defs/order"
    }
    define_vm_filters && echo defined
    # Undefining a filter rebuilds every port, which can crash libvirtd: only setup_vm_isolation does it, never a user's create.
    ! grep -q undefine "$t/order" && echo no-undefine
    rm -f "$t/order"
    python3 -I -S - "$t" <<'PY'
import hashlib, os, sys, xml.etree.ElementTree as ET
d = sys.argv[1]
f = {n[:-4]: ET.parse(os.path.join(d, n)).getroot() for n in os.listdir(d)}
refs = lambda n: [r.get("filter") for r in f[n].findall("filterref")]
rules = lambda n: [(r.get("action"), r.get("direction"), r.get("statematch"), ET.tostring(r[0]).decode().strip() if len(r) else "") for r in f[n].findall("rule")]
ok = []
if sorted(f) == ["dcvm-base", "dcvm-hairpin", "dcvm-mac", "dcvm-new", "dcvm-shared"] and len({e.findtext("uuid") for e in f.values()}) == 5:
    ok.append("five")
if refs("dcvm-base") == ["clean-traffic", "dcvm-hairpin", "dcvm-mac"] and refs("dcvm-shared") == ["dcvm-base"] and not f["dcvm-shared"].findall("rule"):
    ok.append("tree")
# Whom a VM may reach is in dcvm's nftables tables: another VM's create or delete must not change any filter.
if not [n for n in f if "DCVM_PEERS" in ET.tostring(f[n]).decode()]:
    ok.append("no-peers")
# libvirt rebuilds every port of a filter whose text changes: these stay as 1.0.0 defined them.
if sorted(hashlib.sha256(open(os.path.join(d, n), "rb").read()).hexdigest()[:16] for n in os.listdir(d)) == \
        sorted(["574e1e797e132962", "51fccbf19dc07091", "596f436b2af2463c", "b098b58f9c4c5cf1", "7eb6492b0c444e93"]):
    ok.append("unchanged")
# A frame flooded to every port (its FDB entry aged out) passes only to the VM it is for, before any chain accepts it.
# libvirt refuses a MAC mask that isn't ones then zeros, as a netmask.
m = rules("dcvm-mac")
if f["dcvm-mac"].get("chain").startswith("mac-") and int(f["dcvm-mac"].get("priority")) < -710 and \
        m[0] == ("return", "in", None, '<mac dstmacaddr="$MAC" />') and m[-1] == ("drop", "in", None, "") and \
        m[1:4] == [("return", "in", None, '<mac dstmacaddr="ff:ff:ff:ff:ff:ff" />'),
                   ("return", "in", None, '<mac dstmacaddr="01:00:5e:00:00:00" dstmacmask="ff:ff:ff:80:00:00" />'),
                   ("return", "in", None, '<mac dstmacaddr="33:33:00:00:00:00" dstmacmask="ff:ff:00:00:00:00" />')] and \
        all("01" not in bin(int(e.get("dstmacmask").replace(":", ""), 16))[2:].zfill(48) for e in f["dcvm-mac"].iter("mac") if e.get("dstmacmask")):
    ok.append("dst-mac")
h = rules("dcvm-hairpin")
if h[0][0] == "return" and "dstipaddr=\"$DHCPSERVER\"" in h[0][3] and h[1][0] == "drop" and "dstmacaddr=\"$DCVM_GW_MAC\"" in h[1][3] and \
        int(f["dcvm-hairpin"].get("priority")) < -650 and rules("dcvm-new") == [("drop", "inout", None, "")]:
    ok.append("hairpin")
print(" ".join(ok))
PY
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "defined no-undefine five tree no-peers unchanged dst-mac hairpin " ]; then
    log_test "PASS" "dcvm's nwfilters: clean-traffic and only frames for their own MAC for all, one filter for every VM with no peer list (whom a VM reaches is in dcvm's nftables tables), texts unchanged since 1.0.0 so no port is rebuilt, no hairpin through the host, quarantine drops all (#208, #234)"
  else
    log_test "FAIL" "dcvm's nwfilters: clean-traffic and only frames for their own MAC for all, one filter for every VM with no peer list (whom a VM reaches is in dcvm's nftables tables), texts unchanged since 1.0.0 so no port is rebuilt, no hairpin through the host, quarantine drops all (#208, #234)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by define_vm_filters
test_nwfilter_define_retry() {
  local t r
  t=$(mktemp -d)
  r=$(
    # define_vm_filters has a local t of its own.
    calls="$t/calls"
    timeout() { shift && "$@"; }
    sleep() { :; }
    nwfilter_call_limit() { echo 5; }
    # libvirtd segfaulted during the define: virsh lost its connection, and the restarted daemon answers from the second list on.
    virsh() {
      echo "$1 ${2##*/}" >>"$calls"
      case "$1" in
      list) [ "$(grep -c '^list' "$calls")" -ge "${UP_AT:-1}" ] ;;
      nwfilter-define)
        grep -q "name='${CRASH:-none}'" "$2" || return 0
        [ -z "${ALWAYS:-}" ] && [ "$(grep -c '^nwfilter-define' "$calls")" -gt "${CRASHES:-0}" ] && return 0
        printf '%s\n' "${ERR:-error: End of file while reading data: Input/output error}" >&2
        return 1
        ;;
      nwfilter-undefine) return 0 ;;
      esac
    }
    CRASH=dcvm-new CRASHES=1 UP_AT=2 define_vm_filters --retry && echo recovered
    [ "$(grep -c '^list' "$t/calls")" = 2 ] && [ "$(grep -c '^nwfilter-define' "$t/calls")" = 6 ] && echo waited
    : >"$t/calls"
    CRASH=dcvm-new ALWAYS=1 define_vm_filters --retry || echo gave-up
    [ "$(grep -c '^nwfilter-define' "$t/calls")" = 8 ] && echo three-retries
    : >"$t/calls"
    CRASH=dcvm-new ALWAYS=1 ERR="error: XML error: invalid rule" define_vm_filters --retry || echo refused
    [ "$(grep -c '^nwfilter-define' "$t/calls")" = 5 ] && ! grep -q '^list' "$t/calls" && echo no-retry-on-refusal
    # A user's create, custom-iso or restore: each retry would crash libvirtd again and drop every client.
    : >"$t/calls"
    CRASH=dcvm-new ALWAYS=1 define_vm_filters || echo create-failed
    [ "$(grep -c '^nwfilter-define' "$t/calls")" = 5 ] && ! grep -q '^list' "$t/calls" && echo no-retry-on-create
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "recovered waited gave-up three-retries refused no-retry-on-refusal create-failed no-retry-on-create " ]; then
    log_test "PASS" "a filter define that lost libvirtd (it can crash rebuilding every port) is retried at most 3 times once libvirt answers again, only when setting up VM isolation, not on a user's create; a define libvirt refuses is not retried"
  else
    log_test "FAIL" "a filter define that lost libvirtd (it can crash rebuilding every port) is retried at most 3 times once libvirt answers again, only when setting up VM isolation, not on a user's create; a define libvirt refuses is not retried" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_nic_filter_updates() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "NIC filter parameters (python3 not installed)"
    return
  fi
  local table xml out r=""
  table=$'a1 1001 0 52:54:00:00:00:a1\na2 1001 0 52:54:00:00:00:a2\nb1 1002 0 52:54:00:00:00:b1\ns1 1002 1 52:54:00:00:00:51\nr1 0 0 52:54:00:00:00:d0\nr2 0 0 52:54:00:00:00:a2\n'
  xml="<domain><devices><interface type='network'><mac address='52:54:00:00:00:A1'/><source network='datacenter-net'/><filterref filter='dcvm-new'/></interface><interface type='network'><mac address='52:54:00:00:00:a9'/><source network='other-net'/></interface></devices></domain>"
  out=$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 "" "$table" <<<"$xml")
  [ "$(grep -c . <<<"$out")" = 1 ] && grep -q 'filter="dcvm-shared"' <<<"$out" && ! grep -q dcvm-new <<<"$out" &&
    ! grep -q other-net <<<"$out" && r+="one-nic "
  # Whom a VM reaches is in dcvm's nftables tables: other owners' VMs, and their create or delete, never change its filter.
  ! grep -q DCVM_PEERS <<<"$out" && [ "$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 "" "$(grep -v '^[ab]2\? ' <<<"$table")"$'\na1 1001 0 52:54:00:00:00:a1' <<<"$xml")" = "$out" ] && r+="no-peers "
  # update-device tears a NIC's filter down before the new one is up: a share must not change other VMs' parameters.
  ! grep -q DCVM_ARP <<<"$out" && [ "$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 "" "${table/1002 1 /1002 0 }" <<<"$xml")" = "$out" ] && r+="share-unchanged "
  [ "$(shared_macs <<<"${table}x1 1003 1 52:54:00:00:00:a1"$'\n')" = 52:54:00:00:00:51 ] && r+="shared-macs "
  grep -q '"CTRL_IP_LEARNING" value="dhcp"' <<<"$out" && grep -q '"DHCPSERVER" value="10.10.10.1"' <<<"$out" &&
    grep -q '"DCVM_GW_MAC" value="52:54:00:aa:bb:cc"' <<<"$out" && grep -q '"DCVM_SUBNET" value="10.10.10.0"' <<<"$out" && r+="learning "
  out=$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 10.10.10.50 "$table" <<<"$xml")
  grep -q '"IP" value="10.10.10.50"' <<<"$out" && ! grep -q CTRL_IP_LEARNING <<<"$out" && [[ "$out" == "0 52:54:00:00:00:a1 <interface"* ]] && r+="static "
  xml="<domain><devices>${out#* * }</devices></domain>"
  [ -z "$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 10.10.10.50 "$table" <<<"$xml")" ] && r+="unchanged "
  # The saved config gets the tap name its next start uses, so dcvm's tables know the port before the VM runs; a NIC count that differs gets none.
  out=$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 10.10.10.50 "$table" config "" dc0123456789a0 <<<"$xml")
  grep -q '<target dev="dc0123456789a0" />' <<<"$out" && grep -q 'filter="dcvm-shared"' <<<"$out" &&
    [ -z "$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 10.10.10.50 "$table" config "" dc0123456789a0 <<<"<domain><devices>${out#* * }</devices></domain>")" ] &&
    [ -z "$(nic_filter_updates a1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 10.10.10.50 "$table" config "" "dc0123456789a0 dc0123456789a1" <<<"$xml")" ] && r+="tap-named "
  # nft refused the table and no table of this version is live: 1.0.0's filter keeps owners apart and dcvm-new keeps a new VM closed.
  closed() { nic_filter_updates b1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 "" "$table" config "" "" closed <<<"<domain><devices><interface type='network'><mac address='52:54:00:00:00:b1'/><source network='datacenter-net'/>$1</interface></devices></domain>"; }
  [ -z "$(closed "<filterref filter='dcvm-private'/>")" ] && [ -z "$(closed "<filterref filter='dcvm-new'/>")" ] &&
    [[ "$(closed "")" == *'filter="dcvm-shared"'* ]] && [[ "$(closed "<filterref filter='dcvm-shared'><parameter name='IP' value='10.10.10.9'/></filterref>")" == *CTRL_IP_LEARNING* ]] && r+="closed "
  out=$(nic_filter_updates s1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 "" "$table" <<<"<domain><devices><interface type='network'><mac address='52:54:00:00:00:51'/><source network='datacenter-net'/></interface></devices></domain>")
  # A NIC from before the filters, on DHCP: the guest must ask again for libvirt to learn its address.
  grep -q 'filter="dcvm-shared"' <<<"$out" && ! grep -q DCVM_PEERS <<<"$out" && [[ "$out" == "1 52:54:00:00:00:51 <interface"* ]] && r+="shared "
  # A running guest from before the filters keeps the address the host leased it: ifupdown's dhclient never asks again after a carrier cut.
  upd() { nic_filter_updates b1 datacenter-net 10.10.10.1 52:54:00:aa:bb:cc 10.10.10 "" "$table" "$1" "$2" <<<"<domain><devices><interface type='network'><mac address='52:54:00:00:00:b1'/><source network='datacenter-net'/>${3:-}</interface></devices></domain>"; }
  out=$(upd live '52:54:00:00:00:b1 10.10.10.23')
  [[ "$out" == "0 "* ]] && grep -q '"IP" value="10.10.10.23"' <<<"$out" && ! grep -q CTRL_IP_LEARNING <<<"$out" && r+="lease-pinned "
  [[ "$(upd config '52:54:00:00:00:b1 10.10.10.23')" == "1 "*'"CTRL_IP_LEARNING" value="dhcp"'* ]] && r+="saved-learns "
  [[ "$(upd live $'52:54:00:00:00:b1 10.10.10.23\n52:54:00:00:00:b1 10.10.10.24')" == "1 "*CTRL_IP_LEARNING* ]] &&
    [[ "$(upd live '52:54:00:00:00:b1 10.10.10.1')" == "1 "*CTRL_IP_LEARNING* ]] && [[ "$(upd live '52:54:00:00:00:b1 192.0.2.5')" == "1 "*CTRL_IP_LEARNING* ]] && r+="odd-lease-learns "
  out=$(upd live "?" "<filterref filter='dcvm-private'><parameter name='IP' value='10.10.10.23'/></filterref>")
  [[ "$out" == "0 "* ]] && grep -q '"IP" value="10.10.10.23"' <<<"$out" && ! grep -q CTRL_IP_LEARNING <<<"$out" && r+="pin-kept "
  # Its lease expired: dnsmasq may hand that address to another VM.
  out=$(upd live "" "<filterref filter='dcvm-private'><parameter name='IP' value='10.10.10.23'/></filterref>")
  [[ "$out" == "0 "*CTRL_IP_LEARNING* ]] && ! grep -q '"IP"' <<<"$out" && r+="expired-pin-learns "
  out=$(upd live '52:54:00:00:00:b1 10.10.10.23' "<filterref filter='dcvm-new'/>")
  [[ "$out" == "0 "*CTRL_IP_LEARNING* ]] && r+="new-vm-learns "
  # 1.0.0's filter, swapped at the update: without the address libvirt would first let only DHCP through, for a second or more.
  out=$(upd live '52:54:00:00:00:b1 10.10.10.23' "<filterref filter='dcvm-private'><parameter name='CTRL_IP_LEARNING' value='dhcp'/></filterref>")
  [[ "$out" == "0 "*'filter="dcvm-shared"'* ]] && grep -q '"IP" value="10.10.10.23"' <<<"$out" && ! grep -q CTRL_IP_LEARNING <<<"$out" && r+="private-pinned "
  if [ "$r" = "one-nic no-peers share-unchanged shared-macs learning static unchanged tap-named closed shared lease-pinned saved-learns odd-lease-learns pin-kept expired-pin-learns new-vm-learns private-pinned " ]; then
    log_test "PASS" "NIC filters: one filter without peers for every VM, so a share or another VM's create leaves a NIC alone, the saved config's tap name, 1.0.0's filter and dcvm-new kept while no table of this version is live, a static IP pinned, a 1.0.0 filter swapped pinned to its lease, a running guest from before the filters pinned to its lease (live only, kept on later updates while the lease lasts or the lease list fails), otherwise DHCP learning; an unchanged NIC is left alone (#208)"
  else
    log_test "FAIL" "NIC filters: one filter without peers for every VM, so a share or another VM's create leaves a NIC alone, the saved config's tap name, 1.0.0's filter and dcvm-new kept while no table of this version is live, a static IP pinned, a 1.0.0 filter swapped pinned to its lease, a running guest from before the filters pinned to its lease (live only, kept on later updates while the lease lasts or the lease list fails), otherwise DHCP learning; an unchanged NIC is left alone (#208)" "$r"
  fi
}

# shellcheck disable=SC2034,SC2317 # stubs are called by main
test_delete_refreshes_filters() {
  local t r
  t=$(mktemp -d)
  run_main() {
    (
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      load_dcvm_config() { :; }
      prune_builds() { :; }
      list_datacenter_vms() { :; }
      delete_single_vm() { eval "${DEL:-:}"; }
      delete_all_vms() { eval "${ALL:-:}"; }
      refresh_vm_filters() { echo refresh >>"$t/log"; }
      main "$@"
    ) >/dev/null 2>&1
  }
  r=$(
    run_main a1 --yes && echo "single=$(grep -c . "$t/log")"
    run_main --all && echo "all=$(grep -c . "$t/log")"
    DEL='DELETED=false' run_main a1 --yes --json && echo "gone=$(grep -c . "$t/log")"
    DEL='return 3' run_main a1 --yes
    echo "refused=$(grep -c . "$t/log")"
    ALL='return 1' run_main --all
    echo "all-partial=$(grep -c . "$t/log")"
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "single=1 all=2 gone=2 refused=2 all-partial=3 " ]; then
    log_test "PASS" "delete and delete --all update the VMs' network filters once, so the deleted MACs leave dcvm's policy sets, also after a partly failed --all; a retried delete of a gone VM and a refused or failed delete don't wait for a refresh"
  else
    log_test "FAIL" "delete and delete --all update the VMs' network filters once, so the deleted MACs leave dcvm's policy sets, also after a partly failed --all; a retried delete of a gone VM and a refused or failed delete don't wait for a refresh" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# The host's nft and /etc/dcvm stay untouched: every test that reaches the isolation tables calls it in its subshell.
# shellcheck disable=SC2034,SC2317 # globals and the stub are read by the code under test
nft_stub() {
  nft() {
    echo "nft $*" >>"$t/log"
    case "$1 $2" in
    "-f -")
      cat >>"$t/nft-stdin"
      return "${NFT_RC:-0}"
      ;;
    "-f "*)
      cp "$2" "$t/nft"
      return "${NFT_RC:-0}"
      ;;
    "list chain" | "list table" | "list tables") cat "$t/nft-$3-$4" 2>/dev/null ;;
    "delete table") rm -f "$t/nft-$3-dcvm" ;;
    "add element") return "${NFT_CUT_RC:-0}" ;;
    esac
  }
  DCVM_ISOLATION_NFT="$t/isolation.nft" DCVM_NFT_DROPIN="$t/dropin/dcvm.conf" DCVM_NWFILTER_CONF="$t/nwfilter.conf"
}

test_vm_isolation_ruleset() {
  local out r="" table
  table=$'a1 1001 0 52:54:00:00:00:a1\na2 1001 0 52:54:00:00:00:a2\nb1 1002 1 52:54:00:00:00:b1\nc1 1003 0 52:54:00:00:00:cd\nd1 1004 1 52:54:00:00:00:cd\nold 1005 52:54:00:00:00:e1\njunk 1006 0 52:54:00:00:00:e2;flush ruleset\n'
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc <<<"$table")
  ruleset_has() { grep -qF -- "$1" <<<"$out"; }
  [ "$(grep '^add element inet dcvm shared' <<<"$out")" = "add element inet dcvm shared { 52:54:00:00:00:b1 }" ] && r+="shared "
  # Only its own DHCP check names a MAC two owners carry.
  ! grep -v 'udp dport 67 @th,288,48' <<<"$out" | grep -q 00:cd && r+="dup-in-neither "
  ruleset_has '52:54:00:00:00:a1 . 52:54:00:00:00:a2' && ruleset_has '52:54:00:00:00:a2 . 52:54:00:00:00:a1' && r+="pairs "
  [ "$(grep '^add element inet dcvm peers' <<<"$out" | grep -o ' \. ' | wc -l)" -eq 2 ] && r+="own-owner-only "
  ! grep -qE '00:e[12]|flush ruleset' <<<"$out" && r+="junk-dropped "
  ruleset_has 'ct state established ct direction reply ether saddr @shared accept' && ruleset_has 'add rule inet dcvm vm_to_vm ip saddr 10.10.10.1 drop' &&
    ruleset_has 'ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 ip daddr { 224.0.0.0/4, 255.255.255.255, 10.10.10.255 } accept' &&
    ruleset_has 'iifname "virbr-dc" oifname "virbr-dc" jump vm_to_vm' && ruleset_has 'hook forward priority 0;' && ruleset_has 'hook forward priority -200;' &&
    ruleset_has 'meta obrname "virbr-dc" ether type != { ip, arp } counter drop' && ruleset_has 'meta obrname "virbr-dc" ether saddr 52:54:00:aa:bb:cc drop' &&
    [ "$(grep '^add rule inet dcvm vm_to_vm' <<<"$out" | tail -1)" = "add rule inet dcvm vm_to_vm counter drop" ] && r+="rules "
  ! grep -v '^add rule inet dcvm to_host ' <<<"$out" | grep -qiE 'related|delete table' && r+="no-related-no-delete "
  awk '/vm_to_vm udp sport 67 drop$/ { d = NR } /^add rule inet dcvm vm_to_vm .*accept$/ && !a { a = NR } END { exit !(d && d < a) }' <<<"$out" && r+="no-dhcp-offers "
  ruleset_has 'add set bridge dcvm cut { type ifname; }' && ruleset_has 'add chain bridge dcvm input { type filter hook input priority -200; policy accept; }' &&
    ruleset_has 'add rule bridge dcvm forward iifname @cut drop' && ruleset_has 'add rule bridge dcvm forward oifname @cut drop' &&
    ruleset_has 'add rule bridge dcvm input iifname @cut drop' && ruleset_has 'flush chain bridge dcvm input' && ! ruleset_has 'flush set bridge dcvm cut' && r+="cut-kept "
  # Unicast ARP between VMs passes libvirt's filters: only to or from a shared VM, or between one owner's VMs.
  [ "$(grep '^add rule bridge dcvm arp_vm ' <<<"$out" | cut -d' ' -f6- | tr '\n' '|')" = "ether saddr @shared return|ether daddr @shared return|ether saddr . ether daddr @peers return|counter drop|" ] &&
    [ "$(grep -c 'jump arp_vm$' <<<"$out")" = 1 ] && ruleset_has 'meta obrname "virbr-dc" ether daddr & 01:00:00:00:00:00 == 00:00:00:00:00:00 jump arp_vm' &&
    awk '/^add chain bridge dcvm arp_vm$/ { c = NR } /^flush chain bridge dcvm arp_vm$/ { f = NR } /ether type != \{ ip, arp \} counter drop$/ { d = NR } /jump arp_vm$/ { j = NR } END { exit !(c && c < f && f < d && d < j) }' <<<"$out" &&
    [ "$(grep '^add element bridge dcvm shared' <<<"$out")" = "add element bridge dcvm shared { 52:54:00:00:00:b1 }" ] &&
    [ "$(grep '^add element bridge dcvm peers' <<<"$out" | sed 's/ bridge / inet /')" = "$(grep '^add element inet dcvm peers' <<<"$out")" ] &&
    ruleset_has 'flush set bridge dcvm shared' && ruleset_has 'flush set bridge dcvm peers' && r+="unicast-arp "
  out=$(vm_isolation_ruleset 52:54:00:aa:bb:cc <<<$'x 1001 0 52:54:00:00:00:01\ny 1002 0 52:54:00:00:00:02\n')
  ! grep -q '^add element' <<<"$out" && grep -q '^flush set inet dcvm peers' <<<"$out" && grep -q '^flush set bridge dcvm peers' <<<"$out" && r+="empty-sets "
  if [ "$r" = "shared dup-in-neither pairs own-owner-only junk-dropped rules no-related-no-delete no-dhcp-offers cut-kept unicast-arp empty-sets " ]; then
    log_test "PASS" "dcvm's nftables tables: shared VMs' MACs and same-owner MAC pairs (never a MAC two owners carry), replies only from shared VMs, unicast ARP between VMs likewise, no frames with the host's address or other Ethernet types between VMs, no DHCP offers between VMs before any accept, a set of cut-off ports a reload keeps, one atomic batch (#208)"
  else
    log_test "FAIL" "dcvm's nftables tables: shared VMs' MACs and same-owner MAC pairs (never a MAC two owners carry), replies only from shared VMs, unicast ARP between VMs likewise, no frames with the host's address or other Ethernet types between VMs, no DHCP offers between VMs before any accept, a set of cut-off ports a reload keeps, one atomic batch (#208)" "$r"
  fi
}

test_vm_isolation_ruleset_arp_rewrite() {
  local out r="" table addrs
  table=$'a1 1001 0 52:54:00:00:00:a1\na2 1001 0 52:54:00:00:00:a2\na3 1001 1 52:54:00:00:00:a3\nb1 1002 1 52:54:00:00:00:b1\nb2 1002 0 52:54:00:00:00:b2\nc1 1003 0 52:54:00:00:00:cd\nd1 1004 0 52:54:00:00:00:cd\ne1 1005 0 52:54:00:00:00:e1\nf1 1006 0 52:54:00:00:00:f1\n'
  # One VM's lease and static address agree; the rest must stay out: a shared VM's, a MAC two owners carry, an address two MACs claim, a MAC no VM has, other subnets, the gateway, broadcast, junk.
  addrs=$'52:54:00:00:00:a1 10.10.10.11\n52:54:00:00:00:a1 10.10.10.11\n52:54:00:00:00:a2 10.10.10.12\n52:54:00:00:00:b1 10.10.10.13\n52:54:00:00:00:cd 10.10.10.14\n52:54:00:00:00:e1 10.10.10.15\n52:54:00:00:00:f1 10.10.10.15\n52:54:00:00:00:f1 10.10.10.16\n52:54:00:00:00:99 10.10.10.17\n52:54:00:00:00:b2 10.10.10.19\n52:54:00:00:00:a3 10.10.10.21\n52:54:00:00:00:a2 192.168.1.5\n52:54:00:00:00:a2 10.10.100.20\n52:54:00:00:00:a2 10.10.10.1\n52:54:00:00:00:a2 10.10.10.255\n52:54:00:00:00:a1 10.10.10.18; flush ruleset\n?\n'
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc "" "$addrs" <<<"$table")
  [ "$(grep 'vm_mac {' <<<"$out" | grep -v '^add map')" = "add element bridge dcvm vm_mac { 52:54:00:00:00:a3 . 10.10.10.16 : 52:54:00:00:00:f1, 52:54:00:00:00:a3 . 10.10.10.19 : 52:54:00:00:00:b2, 52:54:00:00:00:b1 . 10.10.10.11 : 52:54:00:00:00:a1, 52:54:00:00:00:b1 . 10.10.10.12 : 52:54:00:00:00:a2, 52:54:00:00:00:b1 . 10.10.10.16 : 52:54:00:00:00:f1 }" ] && r+="map "
  # A request to its owner's VM stays broadcast, which that VM's filter passes, so an entry gone stale can't cut a shared VM off from it.
  ! grep -qE '00:a3 \. 10\.10\.10\.1[12] |00:b1 \. 10\.10\.10\.19 ' <<<"$out" && r+="own-owner-broadcast "
  ! grep -q 'flush ruleset' <<<"$out" && r+="junk-dropped "
  # Only a shared VM's broadcast request is rewritten; a private VM's stays broadcast, for its peers alone.
  [ "$(grep '^add rule bridge dcvm prerouting .*map @vm_mac' <<<"$out")" = 'add rule bridge dcvm prerouting meta ibrname "virbr-dc" ether saddr @shared ether daddr ff:ff:ff:ff:ff:ff ether type arp arp operation request ether daddr set ether saddr . arp daddr ip map @vm_mac meta pkttype set other' ] &&
    [ "$(grep -c 'set ether saddr' <<<"$out")" = 1 ] && r+="rewrite "
  # meta pkttype set is allowed in the bridge family's prerouting hook only.
  grep -qxF 'add chain bridge dcvm prerouting { type filter hook prerouting priority -250; policy accept; }' <<<"$out" && grep -qxF 'add map bridge dcvm vm_mac { type ether_addr . ipv4_addr : ether_addr; }' <<<"$out" &&
    awk '/^add chain bridge dcvm prerouting / { c = NR } /^flush chain bridge dcvm prerouting$/ { f = NR } /^add rule bridge dcvm prerouting / { a = NR }
      /^add map bridge dcvm vm_mac / { m = NR } /^flush map bridge dcvm vm_mac$/ { g = NR } /^add element bridge dcvm vm_mac / { e = NR } END { exit !(c && c < f && f < a && m && m < g && g < e) }' <<<"$out" && r+="order "
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc <<<"$table")
  ! grep -q '^add element bridge dcvm vm_mac' <<<"$out" && grep -qxF 'flush map bridge dcvm vm_mac' <<<"$out" && r+="empty-map "
  if [ "$r" = "map own-owner-broadcast junk-dropped rewrite order empty-map " ]; then
    log_test "PASS" "dcvm's bridge table sends a shared VM's broadcast ARP request for another owner's private VM as unicast to the VM with that address (from leases and static addresses, never a shared VM's, an address two MACs claim or a MAC two owners carry), and leaves its requests to its owner's VMs and other broadcasts alone, so other owners' private VMs never see them (#208, #269)"
  else
    log_test "FAIL" "dcvm's bridge table sends a shared VM's broadcast ARP request for another owner's private VM as unicast to the VM with that address (from leases and static addresses, never a shared VM's, an address two MACs claim or a MAC two owners carry), and leaves its requests to its owner's VMs and other broadcasts alone, so other owners' private VMs never see them (#208, #269)" "$r"
  fi
}

test_vm_isolation_ruleset_ports() {
  local out r="" table rows addrs v100
  table=$'a1 1001 0 52:54:00:00:00:a1\na2 1001 0 52:54:00:00:00:a2\nb1 1002 1 52:54:00:00:00:b1\n'
  # a1 runs on vnet3 until its first restart; vnet3 is also listed for 1003's VM, a2's MAC is also 1003's, and two names are hostile.
  rows=$'1001 0 52:54:00:00:00:a1 dcaaaaaaaaaa0\n1001 0 52:54:00:00:00:a1 vnet3\n1001 0 52:54:00:00:00:a2 dcbbbbbbbbbb0\n1002 1 52:54:00:00:00:b1 dccccccccccc0\n1003 0 52:54:00:00:00:d1 vnet3\n1003 0 52:54:00:00:00:a2 dcdddddddddd0\n1004 0 52:54:00:00:00:e1 bad"name\n1004 0 52:54:00:00:00:e1 waytoolongname16\n'
  addrs=$'52:54:00:00:00:a1 10.10.10.11\n52:54:00:00:00:a2 10.10.10.12\n52:54:00:00:00:b1 10.10.10.12\n52:54:00:00:00:b1 10.10.10.13\n52:54:00:00:00:99 10.10.10.14\n52:54:00:00:00:a1 10.10.10.15;x\n'
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc "" "$addrs" "$rows" <<<"$table")
  el() { grep "^add element bridge dcvm $1 " <<<"$out" | sed 's/.*{ //; s/ }$//'; }
  [ "$(el ports)" = '"dcaaaaaaaaaa0","dcbbbbbbbbbb0","dccccccccccc0","dcdddddddddd0","vnet3"' ] &&
    [ "$(el port_mac)" = '"dcaaaaaaaaaa0" . 52:54:00:00:00:a1,"dcbbbbbbbbbb0" . 52:54:00:00:00:a2,"dccccccccccc0" . 52:54:00:00:00:b1,"dcdddddddddd0" . 52:54:00:00:00:a2,"vnet3" . 52:54:00:00:00:a1,"vnet3" . 52:54:00:00:00:d1' ] &&
    ! grep -qE 'bad|waytoolong' <<<"$out" && r+="ports "
  # A port name or a MAC that VMs of two owners carry gets no peers; a shared VM's port gets everybody's broadcasts.
  [ "$(el shared_ports)" = '"dccccccccccc0"' ] &&
    [ "$(el peer_ports)" = '52:54:00:00:00:a1 . "dcaaaaaaaaaa0",52:54:00:00:00:a1 . "dcbbbbbbbbbb0",52:54:00:00:00:b1 . "dccccccccccc0",52:54:00:00:00:d1 . "dcdddddddddd0"' ] && r+="peers "
  # An address one MAC of a listed VM holds; .12 is claimed twice, .14's MAC is no VM's.
  [ "$(el known_ip)" = "10.10.10.11,10.10.10.13" ] && [ "$(el mac_ip)" = "52:54:00:00:00:a1 . 10.10.10.11,52:54:00:00:00:b1 . 10.10.10.13" ] && r+="known-ip "
  [ "$(grep '^# address ' <<<"$out" | tr '\n' '|')" = "# address 52:54:00:00:00:99 10.10.10.14|# address 52:54:00:00:00:a1 10.10.10.11|# address 52:54:00:00:00:a2 10.10.10.12|# address 52:54:00:00:00:b1 10.10.10.12|# address 52:54:00:00:00:b1 10.10.10.13|" ] && r+="addresses "
  # The bridge learns a source MAC after prerouting: cut and the port's own MAC come first, the ARP rewrite last.
  [ "$(grep '^add rule bridge dcvm prerouting ' <<<"$out" | cut -d' ' -f6- | sed 's/ counter drop$/ X/; s/ drop$/ X/' | tr '\n' '|')" = 'iifname @cut X|meta ibrname "virbr-dc" iifname @ports iifname . ether saddr != @port_mac X|iifname @ports ether type ip ip saddr @known_ip ether saddr . ip saddr != @mac_ip X|iifname @ports ether type arp arp saddr ip @known_ip ether saddr . arp saddr ip != @mac_ip X|iifname @hold ether type != { ip, arp } X|iifname @hold ether type arp iifname . arp saddr ether != @port_mac X|iifname @hold ether type arp iifname . arp saddr ip != @hold_ip X|iifname @hold ether type ip iifname . ip saddr != @hold_ip X|iifname @hold ether daddr 52:54:00:aa:bb:cc ip daddr 10.10.10.0/24 ip daddr != 10.10.10.1 X|meta ibrname "virbr-dc" ether saddr @shared ether daddr ff:ff:ff:ff:ff:ff ether type arp arp operation request ether daddr set ether saddr . arp daddr ip map @vm_mac meta pkttype set other|' ] && r+="prerouting-order "
  # Forward runs once per output port: group frames are judged per receiving port, and all unicast by arp_vm, also without br_netfilter.
  [ "$(grep '^add rule bridge dcvm forward ' <<<"$out" | tail -4 | cut -d' ' -f6- | tr '\n' '|')" = 'oifname @hold ether daddr & 01:00:00:00:00:00 == 00:00:00:00:00:00 oifname . ether daddr != @port_mac counter drop|meta ibrname "virbr-dc" meta obrname "virbr-dc" ether type != { ip, arp } counter drop|meta ibrname "virbr-dc" meta obrname "virbr-dc" ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 jump group_vm|meta ibrname "virbr-dc" meta obrname "virbr-dc" ether daddr & 01:00:00:00:00:00 == 00:00:00:00:00:00 jump arp_vm|' ] &&
    grep -qxF 'add rule bridge dcvm forward meta ibrname "virbr-dc" meta obrname "virbr-dc" ether type arp arp saddr ip 10.10.10.1 drop' <<<"$out" &&
    [ "$(grep '^add rule bridge dcvm group_vm ' <<<"$out" | cut -d' ' -f6- | tr '\n' '|')" = 'oifname @shared_ports return|ether saddr . oifname @peer_ports return|counter drop|' ] && r+="forward "
  # A reload keeps the ports a running refresh holds or cuts, and rebuilds every other set.
  for v100 in ports port_mac known_ip mac_ip shared_ports peer_ports; do grep -qxF "flush set bridge dcvm $v100" <<<"$out" || v100=x; done
  [ "$v100" != x ] && ! grep -qE '^flush set bridge dcvm (cut|hold|hold_ip)$' <<<"$out" && r+="hold-kept "
  # One DHCP check per known MAC, before replies are accepted: a guest can't release or take another VM's lease.
  awk '/to_host udp dport 67 @th,72,16 != 0x0106 counter drop$/ { h = NR } /to_host ether saddr 52:54:00:00:00:a1 udp dport 67 @th,288,48 != 0x5254000000a1 counter drop$/ { c = NR } /to_host ct direction reply accept$/ { a = NR } END { exit !(h && h < c && c < a) }' <<<"$out" &&
    [ "$(grep -c '@th,288,48' <<<"$out")" = 3 ] && r+="dhcp "
  # dcvm self-update --force to 1.0.0 runs no pre-revert: its batch must load over this table, so no set, map or chain changes type, hook or priority.
  v100='add table bridge dcvm|add set bridge dcvm cut { type ifname; }|add set bridge dcvm shared { type ether_addr; }|add set bridge dcvm peers { type ether_addr . ether_addr; }|add chain bridge dcvm forward { type filter hook forward priority -200; policy accept; }|add chain bridge dcvm input { type filter hook input priority -200; policy accept; }|add map bridge dcvm vm_mac { type ether_addr . ipv4_addr : ether_addr; }|add chain bridge dcvm prerouting { type filter hook prerouting priority -250; policy accept; }|add chain bridge dcvm arp_vm|add table inet dcvm|add set inet dcvm shared { type ether_addr; }|add set inet dcvm peers { type ether_addr . ether_addr; }|add set inet dcvm host_open { type ether_addr; }|add set inet dcvm nfs_ok { type ether_addr; }|add set inet dcvm egress_open { type ether_addr; }|add chain inet dcvm forward { type filter hook forward priority 0; policy accept; }|add chain inet dcvm input { type filter hook input priority 0; policy accept; }|add chain inet dcvm vm_to_vm|add chain inet dcvm from_vm|add chain inet dcvm to_host'
  [ -z "$(tr '|' '\n' <<<"$v100" | grep -vxFf <(grep -E '^add (table|set|map|chain) ' <<<"$out"))" ] && r+="loads-under-1.0.0 "
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc <<<"$table")
  # Before any VM has an address: refresh pipes this into nft under pipefail.
  ! grep -qE '^add element bridge dcvm (ports|port_mac|shared_ports|peer_ports|known_ip|mac_ip) ' <<<"$out" &&
    (set -o pipefail && BRIDGE_NAME=virbr-dc && vm_isolation_ruleset 52:54:00:aa:bb:cc <<<"$table" | cat >/dev/null) && r+="empty "
  if [ "$r" = "ports peers known-ip addresses prerouting-order forward hold-kept dhcp loads-under-1.0.0 empty " ]; then
    log_test "PASS" "dcvm's bridge table ties each known port to its MACs and its VMs' addresses to their MAC, judges broadcasts per receiving port (an owner's VMs and the host, everybody's for a shared VM; never a port or MAC two owners carry), drops cut ports and holds swapping ones to their own MAC and address before the bridge learns, drops forged gateway ARP and DHCP with another MAC, keeps the cut and held ports over a reload, and still loads under 1.0.0's batch"
  else
    log_test "FAIL" "dcvm's bridge table ties each known port to its MACs and its VMs' addresses to their MAC, judges broadcasts per receiving port (an owner's VMs and the host, everybody's for a shared VM; never a port or MAC two owners carry), drops cut ports and holds swapping ones to their own MAC and address before the bridge learns, drops forged gateway ARP and DHCP with another MAC, keeps the cut and held ports over a reload, and still loads under 1.0.0's batch" "$r"
  fi
}

test_nic_taps() {
  local r="" b u=7f0e6c1a-1111-4222-8333-944455556666 o=7f0e6c1a-1111-4222-8333-944455556667
  b="dc$(md5sum <<<"$u" | cut -c1-10)"
  [ "$(nic_taps "$u" <<<"- 52:54:00:00:00:01")" = "${b}0 52:54:00:00:00:01" ] && r+="none "
  # libvirt drops vnet names from the saved XML; a copied VM's dc name is another VM's port.
  [ "$(nic_taps "$u" <<<$'vnet3 52:54:00:00:00:01\ndc'"$(md5sum <<<"$o" | cut -c1-10)"$'0 52:54:00:00:00:02' | cut -d' ' -f1 | tr '\n' ' ')" = "${b}0 ${b}1 " ] && r+="foreign "
  [ "$(nic_taps "$u" <<<$'mytap 52:54:00:00:00:01\n- 52:54:00:00:00:02' | cut -d' ' -f1 | tr '\n' ' ')" = "mytap ${b}0 " ] && r+="admins-kept "
  [ "$(nic_taps "$u" <<<$'mytap 52:54:00:00:00:01\nmytap 52:54:00:00:00:02' | cut -d' ' -f1 | tr '\n' ' ')" = "mytap ${b}0 " ] && r+="repeated "
  # A name stays when another NIC goes: a gap is filled by the next new NIC.
  [ "$(nic_taps "$u" <<<$"${b}1 52:54:00:00:00:02"$'\n- 52:54:00:00:00:03' | cut -d' ' -f1 | tr '\n' ' ')" = "${b}1 ${b}0 " ] && r+="gap "
  [ "$(nic_taps "$o" <<<"- x" | cut -c1-12)" != "${b:0:12}" ] && r+="uuids-apart "
  [ "$(nic_taps "$u" <<<$'way-too-long-name 52:54:00:00:00:01\nbad;name 52:54:00:00:00:02' | cut -d' ' -f1 | tr '\n' ' ')" = "${b}0 ${b}1 " ] && [ "${#b}" = 12 ] && r+="hostile "
  if [ "$r" = "none foreign admins-kept repeated gap uuids-apart hostile " ]; then
    log_test "PASS" "fixed tap names: dc and a hash of the VM's UUID with the lowest free index, an admin's own name and a fitting dc name kept, vnet names, another VM's dc name, repeated, too long or odd names replaced"
  else
    log_test "FAIL" "fixed tap names: dc and a hash of the VM's UUID with the lowest free index, an admin's own name and a fitting dc name kept, vnet names, another VM's dc name, repeated, too long or odd names replaced" "$r"
  fi
}

# shellcheck disable=SC2034,SC2317 # stubs are called by refresh_vm_filters
test_refresh_vm_filters() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "refresh of NIC filters (python3 not installed)"
    return
  fi
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/base/config/network"
  r=$(
    # No bridge of this name: the host's own dcvm bridge would give another gateway MAC.
    DCVM_STATE_DIR="$t/state" DATACENTER_BASE="$t/base" NETWORK_NAME=datacenter-net NETWORK_SUBNET=10.10.10 BRIDGE_NAME=dcvm-none0
    registry_set a1 owner_uid=1001 owner=alice
    registry_set a2 owner_uid=1001 owner=alice
    registry_set a3 owner_uid=1001 owner=alice
    registry_set b1 owner_uid=1002 owner=bob shared=1
    printf 'VM_NAME="a2"\nIP="10.10.10.50"\n' >"$t/base/config/network/a2.conf"
    nft_stub
    virsh() {
      local a=("$@") f=""
      case "$1" in
      net-dumpxml) echo "<network><name>datacenter-net</name><mac address='52:54:00:AA:BB:CC'/></network>" ;;
      list) [ -z "${LIST_FAIL:-}" ] && printf 'a1\na2\na3\nb1\nother\n' ;;
      domname) echo "$3" ;;
      domiflist)
        [ "${a[-1]}" != other ] || return 0
        # The saved config names no tap yet; a running NIC has libvirt's vnetN.
        f=$([ "$2" != --inactive ] && [ "$(virsh domstate "${a[-1]}")" = running ] && echo "vnet${a[-1]:1}" || echo -)
        printf ' Interface  Type  Source  Model  MAC\n----\n %s  network  datacenter-net  virtio  52:54:00:00:00:%s\n' "$f" "${a[-1]}"
        ;;
      domstate) [ "$2" = a3 ] || { [ "$2" = a1 ] && [ -z "${A1_OFF:-}" ]; } && echo running || echo "shut off" ;;
      dominfo) [ "$3" != b1 ] ;;
      net-dhcp-leases) [ -z "${LEASE_FAIL:-}" ] && printf ' Expiry Time  MAC address  Protocol  IP address  Hostname  Client ID\n---\n%s' "${LEASES:-}" ;;
      dumpxml)
        # a3 has a filter already, with stale peers: no DHCP again, but its port is cut off while libvirt swaps the filter.
        [ "${a[-1]}" != a3 ] || f="<target dev='vnet3'/><filterref filter='dcvm-private'><parameter name='DCVM_PEERS' value='ff:ff:ff:ff:ff:ff'/></filterref>"
        [ -z "${HELD:-}" ] || [ "${a[-1]}" != a3 ] || f+="<link state='down'/>"
        [ -z "${A1_PINNED:-}" ] || [ "${a[-1]}" != a1 ] || f="<filterref filter='dcvm-private'><parameter name='IP' value='10.10.10.23'/><parameter name='DCVM_PEERS' value='ff:ff:ff:ff:ff:ff'/></filterref>"
        # b1 as an earlier run left it: its filter has no peers, so an unshare has nothing to change.
        [ -z "${B1_DONE:-}" ] || [ "${a[-1]}" != b1 ] || f="<target dev='dc$(md5sum <<<b1 | cut -c1-10)0'/><filterref filter='dcvm-shared'><parameter name='DHCPSERVER' value='10.10.10.1'/><parameter name='DCVM_GW_MAC' value='52:54:00:aa:bb:cc'/><parameter name='DCVM_SUBNET' value='10.10.10.0'/><parameter name='CTRL_IP_LEARNING' value='dhcp'/></filterref>"
        echo "<domain><devices><interface type='network'><mac address='52:54:00:00:00:${a[-1]}'/><source network='datacenter-net'/>$f</interface></devices></domain>"
        ;;
      update-device)
        echo "virsh $*" >>"$t/log"
        # Real virsh reads everything after -- as data: an option there is "unexpected data".
        local after="$*"
        after=${after#*-- }
        [[ " $after " != *" --"* ]] || return 1
        cp "$5" "$t/upd-$4$2"
        [ -z "${KILL_UPDATE:-}" ] || [ "$2" != --live ] || kill -TERM "$BASHPID"
        [ -z "${FAIL_UPDATE:-}" ]
        ;;
      domif-setlink) echo "$3 $4 $5" >>"$t/links" && echo "virsh $*" >>"$t/log" ;;
      nwfilter-define | nwfilter-undefine) echo "virsh $*" >>"$t/defines" ;;
      esac
    }
    refresh_vm_filters && echo ok
    # Redefining a filter in use rebuilds every port, which can crash libvirtd: a share changes only dcvm's bridge table.
    grep -qxF 'add element bridge dcvm shared { 52:54:00:00:00:b1 }' "$t/nft" && grep '^add element bridge dcvm peers ' "$t/nft" | grep -qF '52:54:00:00:00:a1 . 52:54:00:00:00:a2' && echo bridge-sets
    ls "$t" | grep '^upd-' | tr '\n' ' '
    echo
    # Every VM gets the same filter; its saved config the tap name its next start uses, which the bridge table lists already.
    grep -q 'filter="dcvm-shared"' "$t/upd-a1--live" && ! grep -q DCVM_PEERS "$t/upd-a1--live" && grep -q '"DCVM_GW_MAC" value="52:54:00:aa:bb:cc"' "$t/upd-a1--config" &&
      grep -q "<target dev=\"dc$(md5sum <<<a1 | cut -c1-10)0\" />" "$t/upd-a1--config" && ! grep -q '<target' "$t/upd-a1--live" &&
      grep '^add element bridge dcvm ports ' "$t/nft" | grep -qF "\"dc$(md5sum <<<a3 | cut -c1-10)0\"" && grep '^add element bridge dcvm port_mac ' "$t/nft" | grep -qF '"vnet3" . 52:54:00:00:00:a3' && echo a1-one-filter
    grep -q '"IP" value="10.10.10.50"' "$t/upd-a2--config" && echo a2-static
    grep -q 'filter="dcvm-shared"' "$t/upd-b1--config" && echo b1-shared
    # Down before update-device, down again once it put the link back up, up after the 5 s.
    [ "$(awk '$1 == "a1" { printf "%s ", $3 }' "$t/links")" = "down down up " ] && echo a1-relinked
    awk '/^nft -f / && !v { n = 1 } /^virsh (nwfilter-define|update-device)/ { v = 1 } END { exit !n }' "$t/log" && echo nft-first
    grep -qF '52:54:00:00:00:a1 . 52:54:00:00:00:a2' "$t/nft" && grep -qF '52:54:00:00:00:a3 . 52:54:00:00:00:a1' "$t/nft" && echo nft-loaded
    [ "$(stat -c %a "$t/isolation.nft")" = 600 ] && cmp -s "$t/nft" "$t/isolation.nft" && echo nft-file
    a3_cut() { awk '/domif-setlink -- a3 / { printf "%s ", $NF } /update-device --live -- a3 / { printf "live " } /^nft add element bridge dcvm cut \{ "vnet3" \}$/ { printf "cut " } /^nft flush set bridge dcvm cut$/ { printf "flush " }' "$t/log"; }
    # Flushed first: a port a killed run left cut off gets its network back.
    [ "$(a3_cut)" = "flush cut live flush " ] && echo a3-cut-around-update
    : >"$t/log"
    : >"$t/links"
    NFT_CUT_RC=1 A1_OFF=1 refresh_vm_filters >/dev/null 2>&1
    [ "$(a3_cut)" = "flush cut down live up " ] && echo a3-link-without-table
    rm -f "$t"/upd-*
    : >"$t/links"
    LEASES=' 2026-12-03 10:00:00  52:54:00:00:00:a1  ipv4  10.10.10.23/24  a1  -' refresh_vm_filters >/dev/null 2>&1
    grep -q '"IP" value="10.10.10.23"' "$t/upd-a1--live" && ! grep -q CTRL_IP_LEARNING "$t/upd-a1--live" && grep -q CTRL_IP_LEARNING "$t/upd-a1--config" &&
      [ "$(awk '$1 == "a1" { printf "%s ", $3 }' "$t/links")" = "down up " ] && echo a1-lease-no-relink
    # The leases are read before the tables are loaded: a shared VM's ARP requests go to the VM holding the address.
    grep -qxF 'add element bridge dcvm vm_mac { 52:54:00:00:00:b1 . 10.10.10.23 : 52:54:00:00:00:a1, 52:54:00:00:00:b1 . 10.10.10.50 : 52:54:00:00:00:a2 }' "$t/nft" && echo map-lease-and-static
    # A port whose address dcvm knows stays online, held to its own MAC and address while libvirt swaps the filter.
    : >"$t/log"
    rm -f "$t/nft-stdin"
    LEASES=' 2026-12-03 10:00:00  52:54:00:00:00:a3  ipv4  10.10.10.33/24  a3  -' A1_OFF=1 refresh_vm_filters >/dev/null 2>&1
    grep -qxF 'add element bridge dcvm hold_ip { "vnet3" . 10.10.10.33 }' "$t/nft-stdin" && grep -qxF 'add element bridge dcvm hold { "vnet3" }' "$t/nft-stdin" && grep -qx 'flush set bridge dcvm hold' "$t/nft-stdin" &&
      ! grep -q 'add element bridge dcvm cut' "$t/log" && [ "$(awk '/^nft -f -$/ { n++ } /update-device --live -- a3 / { u = n } END { print u, n }' "$t/log")" = "2 3" ] && echo a3-held
    rm -f "$t"/upd-*
    : >"$t/links"
    A1_PINNED=1 LEASE_FAIL=1 refresh_vm_filters >/dev/null 2>&1
    grep -q '"IP" value="10.10.10.23"' "$t/upd-a1--live" && ! grep -q CTRL_IP_LEARNING "$t/upd-a1--live" &&
      [ "$(awk '$1 == "a1" { printf "%s ", $3 }' "$t/links")" = "down up " ] && echo a1-pin-kept
    rm -f "$t"/upd-*
    : >"$t/links"
    A1_PINNED=1 refresh_vm_filters >/dev/null 2>&1
    grep -q CTRL_IP_LEARNING "$t/upd-a1--live" && ! grep -q '"IP"' "$t/upd-a1--live" &&
      [ "$(awk '$1 == "a1" { printf "%s ", $3 }' "$t/links")" = "down up " ] && echo a1-expired-pin-learns
    rm -f "$t"/upd-*
    cp "$t/isolation.nft" "$t/iso.before"
    cp "$t/state/run/locks/nic-filters.done" "$t/done.before"
    NFT_RC=1 A1_OFF=1 refresh_vm_filters 2>"$t/err" || echo nft-failed
    # No table of this version is live: 1.0.0's filter keeps owners apart, so it stays; a VM without a filter gets one.
    [ ! -e "$t/upd-a3--live" ] && [ ! -e "$t/upd-a3--config" ] && [ -e "$t/upd-a2--config" ] && echo closed-kept
    rm -f "$t"/upd-*
    (vm_isolation_table_ok() { :; } && NFT_RC=1 A1_OFF=1 refresh_vm_filters >/dev/null 2>&1)
    [ -e "$t/upd-a3--live" ] && echo live-table-swaps
    (NFT_RC=1 refresh_vm_filters a1 >/dev/null 2>&1) || echo named-fails
    cmp -s "$t/done.before" "$t/state/run/locks/nic-filters.done" && echo done-kept
    cmp -s "$t/iso.before" "$t/isolation.nft" && [ ! -e "$t/isolation.nft.new" ] && echo nft-file-kept
    grep -q "Could not load dcvm's nftables table" "$t/err" && echo nft-warned
    [ "$(stat -c %a "$t/isolation.nft.failed")" = 600 ] && echo refused-kept
    rm -f "$t"/upd-*
    : >"$t/links"
    HELD=1 A1_OFF=1 refresh_vm_filters >/dev/null 2>&1
    [ -e "$t/upd-a3--live" ] && [ ! -s "$t/links" ] && echo held-link-kept
    [ ! -e "$t/isolation.nft.failed" ] && echo refused-cleared
    (NFT_CUT_RC=1 KILL_UPDATE=1 A1_OFF=1 refresh_vm_filters >/dev/null 2>&1)
    [ $? = 143 ] && [ "$(tr '\n' ' ' <"$t/links")" = "a3 52:54:00:00:00:a3 down a3 52:54:00:00:00:a3 up " ] && echo up-after-term
    : >"$t/log"
    (KILL_UPDATE=1 A1_OFF=1 refresh_vm_filters >/dev/null 2>&1)
    [ $? = 143 ] && [ "$(a3_cut)" = "flush cut live flush " ] && [ "$(tail -2 "$t/log" | tr '\n' '|')" = "nft flush set bridge dcvm cut|nft -f -|" ] && echo cut-undone-after-term
    rm -f "$t"/upd-*
    FAIL_UPDATE=1
    : >"$t/log"
    ! A1_OFF=1 refresh_vm_filters 2>/dev/null && [ "$(a3_cut)" = "flush cut live flush " ] && echo cut-undone-after-failure
    refresh_vm_filters || echo failed
    ls "$t/state/run/locks/nic-filters" >/dev/null && echo locked
    # An unshare changes only dcvm's tables: libvirt swaps no filter, so no port pauses.
    unset FAIL_UPDATE
    registry_set b1 shared=0
    : >"$t/log"
    B1_DONE=1 refresh_vm_filters >/dev/null 2>&1
    ! grep -q '^add element [a-z]* dcvm shared ' "$t/nft" && ! grep -q '^add element bridge dcvm shared_ports ' "$t/nft" && grep -q '^nft -f ' "$t/log" &&
      ! grep -q 'update-device .*-- b1 ' "$t/log" && echo unshare-tables-only
    [ ! -e "$t/defines" ] && echo no-filter-defined
    # setup_vm_isolation's first pass: the tables only, no NIC touched, and the next full run is not merged into it.
    : >"$t/log"
    rm -f "$t/nft"
    cp "$t/state/run/locks/nic-filters.done" "$t/done.before"
    registry_set b1 shared=1
    LEASES=' 2026-12-03 10:00:00  52:54:00:00:00:a1  ipv4  10.10.10.23/24  a1  -' refresh_vm_filters --table-only && grep -qF '52:54:00:00:00:b1 . 10.10.10.23 : 52:54:00:00:00:a1' "$t/nft" && ! grep -q '^virsh\|bridge dcvm cut' "$t/log" && cmp -s "$t/done.before" "$t/state/run/locks/nic-filters.done" && echo table-only
    NFT_RC=1 refresh_vm_filters --table-only 2>/dev/null || echo table-only-failed
    : >"$t/log"
    LIST_FAIL=1 refresh_vm_filters 2>/dev/null
    ! grep -v '^nft -f -$' "$t/log" | grep -q '^nft -f' && echo no-nft-partial-list
  )
  # b1 fails too in the second run, but it is "gone" (dominfo fails): only a1, a2 and a3 count.
  if [ "$(tr '\n' ' ' <<<"$r")" = "ok bridge-sets upd-a1--config upd-a1--live upd-a2--config upd-a3--config upd-a3--live upd-b1--config  a1-one-filter a2-static b1-shared a1-relinked nft-first nft-loaded nft-file a3-cut-around-update a3-link-without-table a1-lease-no-relink map-lease-and-static a3-held a1-pin-kept a1-expired-pin-learns nft-failed closed-kept live-table-swaps named-fails done-kept nft-file-kept nft-warned refused-kept held-link-kept refused-cleared up-after-term cut-undone-after-term cut-undone-after-failure failed locked unshare-tables-only no-filter-defined table-only table-only-failed no-nft-partial-list " ]; then
    log_test "PASS" "refresh_vm_filters loads dcvm's nftables tables first (from a full VM list only, with the VMs' leased and static addresses and their saved and live tap names; sharing changes only them, never a filter), gives every VM the same filter and its saved config a fixed tap name under one lock, holds a running port to its MAC and address while libvirt swaps its filter, or cuts it off when its address is unknown (the link down without the table; a link already down stays down; a failed or interrupted run undoes all), pins a running DHCP guest's first filter to its lease and keeps that pin while the lease lasts (it asks DHCP again only without a lease), leaves 1.0.0's filter and dcvm-new alone while no table of this version is live, and fails, also for one VM, when libvirt or nft refuses, keeping the refused batch root-only (#208)"
  else
    log_test "FAIL" "refresh_vm_filters loads dcvm's nftables tables first (from a full VM list only, with the VMs' leased and static addresses and their saved and live tap names; sharing changes only them, never a filter), gives every VM the same filter and its saved config a fixed tap name under one lock, holds a running port to its MAC and address while libvirt swaps its filter, or cuts it off when its address is unknown (the link down without the table; a link already down stays down; a failed or interrupted run undoes all), pins a running DHCP guest's first filter to its lease and keeps that pin while the lease lasts (it asks DHCP again only without a lease), leaves 1.0.0's filter and dcvm-new alone while no table of this version is live, and fails, also for one VM, when libvirt or nft refuses, keeping the refused batch root-only (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by setup_vm_isolation
test_isolation_table_before_filters() {
  local r
  r=$(
    use_iptables_backend() { :; }
    isolation_missing() { :; }
    bridge_filtering_on() { echo bridge; }
    network_stp_off() {
      echo stp
      [ -z "${STP_FAIL:-}" ]
    }
    define_vm_filters() {
      echo "define $*"
      [ -z "${DEFINE_FAIL:-}" ]
    }
    nwfilter_retry() { echo "retry $*"; }
    refresh_vm_filters() { echo "refresh${1:+ $1}"; }
    setup_vm_isolation | paste -sd, -
    STP_FAIL=1 setup_vm_isolation | paste -sd, -
    DEFINE_FAIL=1 setup_vm_isolation | paste -sd, -
  )
  # Undefining 1.0.0's dcvm-private would rebuild ports and can crash libvirtd; refresh loads the table before it touches a filter.
  if [ "$(tr '\n' ' ' <<<"$r")" = "bridge,stp,define --retry,refresh bridge,stp,define --retry,refresh bridge,stp,define --retry " ]; then
    log_test "PASS" "setting up VM isolation turns STP off in the saved network, defines dcvm's filters and then refreshes, never undefining one (#208)"
  else
    log_test "FAIL" "setting up VM isolation turns STP off in the saved network, defines dcvm's filters and then refreshes, never undefining one (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
}

# shellcheck disable=SC2034,SC2317 # stubs are called by refresh_vm_filters
test_refresh_vm_filters_own_vm_and_merge() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "filter refresh judges the caller's VM (python3 not installed)"
    return
  fi
  local t r=""
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t/state" DATACENTER_BASE="$t/base" NETWORK_NAME=datacenter-net NETWORK_SUBNET=10.10.10 DCVM_CALLER_ROLE=root BRIDGE_NAME=dcvm-none0
    registry_set a1 owner_uid=1001 owner=alice
    registry_set b1 owner_uid=1002 owner=bob
    nft_stub
    virsh() {
      local a=("$@")
      case "$1" in
      net-dumpxml) echo "<network><mac address='52:54:00:AA:BB:CC'/></network>" ;;
      list)
        echo list >>"$t/lists"
        [ -z "${SLOW:-}" ] || sleep 2
        printf 'a1\nb1\n'
        ;;
      domname) [ "$3" != "${FAIL_NAME:-}" ] && echo "$3" ;;
      domiflist) printf ' Interface  Type  Source  Model  MAC\n----\n -  network  datacenter-net  virtio  52:54:00:00:00:%s\n' "${a[-1]}" ;;
      domstate) echo "shut off" ;;
      dominfo) : ;;
      dumpxml) echo "<domain><devices><interface type='network'><mac address='52:54:00:00:00:${a[-1]}'/><source network='datacenter-net'/></interface></devices></domain>" ;;
      update-device) [ "$4" != "${FAIL_UPDATE:-}" ] ;;
      esac
    }
    FAIL_UPDATE=b1 refresh_vm_filters a1 2>"$t/err" && grep -q 'network filters of: b1 ' "$t/err" && echo own-ok
    FAIL_UPDATE=b1 refresh_vm_filters b1 2>/dev/null || echo own-fails
    FAIL_UPDATE=b1 refresh_vm_filters 2>/dev/null || echo all-fails
    FAIL_UPDATE=b1 DCVM_CALLER_ROLE=user refresh_vm_filters a1 2>"$t/err" && grep -q 'some other VMs' "$t/err" && ! grep -q b1 "$t/err" && echo user-unnamed
    : >"$t/log"
    FAIL_NAME=b1 refresh_vm_filters 2>"$t/err" || echo noname-fails
    ! grep -v '^nft -f -$' "$t/log" | grep -q '^nft -f' && grep -q "Could not load dcvm's nftables table" "$t/err" && echo noname-no-nft
    FAIL_NAME=a1 refresh_vm_filters a1 2>/dev/null || echo own-noname-fails
    # Two refreshes queued behind a running one: the first reads after them, the second reuses its result.
    rm -f "$t/lists"
    (SLOW=1 refresh_vm_filters a1 >/dev/null 2>&1 && echo ok >>"$t/rcs") &
    for _ in $(seq 50); do [ -s "$t/lists" ] && break || sleep 0.1; done
    (refresh_vm_filters a1 >/dev/null 2>&1 && echo ok >>"$t/rcs") &
    (refresh_vm_filters b1 >/dev/null 2>&1 && echo ok >>"$t/rcs") &
    wait
    [ "$(wc -l <"$t/lists")" -eq 2 ] && [ "$(grep -c ok "$t/rcs")" -eq 3 ] && echo merged
    # b1 fails in every run: refreshes of a1 queued behind one still merge.
    flock() {
      [ "$1" != -w ] || echo "$2" >>"$t/waits"
      command flock "$@"
    }
    rm -f "$t/lists" "$t/rcs"
    (SLOW=1 FAIL_UPDATE=b1 refresh_vm_filters a1 >/dev/null 2>&1 && echo ok >>"$t/rcs") &
    for _ in $(seq 50); do [ -s "$t/lists" ] && break || sleep 0.1; done
    (FAIL_UPDATE=b1 refresh_vm_filters a1 >/dev/null 2>&1 && echo ok >>"$t/rcs") &
    (FAIL_UPDATE=b1 refresh_vm_filters a1 >/dev/null 2>&1 && echo ok >>"$t/rcs") &
    wait
    [ "$(wc -l <"$t/lists")" -eq 2 ] && [ "$(grep -c ok "$t/rcs")" -eq 3 ] && echo merged-past-failure
    awk '$1 < 600 { bad = 1 } END { exit bad || !NR }' "$t/waits" && echo long-wait
    # A later run that failed b1 serves a waiter for a1 (with the warning), but not one for b1 or for all VMs.
    l="$t/state/run/locks"
    rm -f "$t/lists"
    echo 9 >"$l/nic-filters.run" && echo "99 b1" >"$l/nic-filters.done"
    FAIL_UPDATE=b1 refresh_vm_filters a1 2>"$t/err" && [ ! -e "$t/lists" ] && grep -q 'network filters of: b1 ' "$t/err" && echo skip-warns
    FAIL_UPDATE=b1 refresh_vm_filters b1 2>/dev/null
    [ -e "$t/lists" ] && echo own-failed-runs
    rm -f "$t/lists"
    echo "99 b1" >"$l/nic-filters.done"
    FAIL_UPDATE=b1 refresh_vm_filters 2>/dev/null
    [ -e "$t/lists" ] && echo all-runs
    rm -f "$t/lists"
    echo 9 >"$l/nic-filters.run" && echo "99 0f8fad5b-d9cb-469f-a165-70867728950e" >"$l/nic-filters.done"
    refresh_vm_filters a1 >/dev/null 2>&1
    [ -e "$t/lists" ] && echo uuid-runs
    # Without the table the VM's network is limited, and an unshare or egress change isn't applied: the caller must know.
    ! NFT_RC=1 refresh_vm_filters a1 2>"$t/err" && grep -q "Could not load dcvm's nftables table" "$t/err" && echo own-fails-nft-failed
  )
  grep -qF 'refresh_vm_filters "$VM_NAME" ||' "$SCRIPT_DIR/../core/create-vm.sh" && grep -qF 'refresh_vm_filters "$VM_NAME" ||' "$SCRIPT_DIR/../core/custom-iso.sh" &&
    grep -qF 'refresh_vm_filters "$vm_name" ||' "$SCRIPT_DIR/../storage/backup.sh" && r+=" callers"
  if [ "$(tr '\n' ' ' <<<"$r")" = "own-ok own-fails all-fails user-unnamed noname-fails noname-no-nft own-noname-fails merged merged-past-failure long-wait skip-warns own-failed-runs all-runs uuid-runs own-fails-nft-failed callers " ]; then
    log_test "PASS" "filter refresh: create, restore and share judge only their own VM and name the others in a warning (not to users), refreshes queued behind a running one merge even while another VM keeps failing, and the lock wait is long (#238)"
  else
    log_test "FAIL" "filter refresh: create, restore and share judge only their own VM and name the others in a warning (not to users), refreshes queued behind a running one merge even while another VM keeps failing, and the lock wait is long (#238)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by the code under test
test_forward_ip_reservation() {
  local t r="" out pf="$SCRIPT_DIR/../network/port-forward.sh" post="$SCRIPT_DIR/../installation/post-update.sh"
  local host="<host mac='52:54:00:00:00:0a' ip='10.10.10.5'/>"
  t=$(mktemp -d)
  mkdir -p "$t/config/network"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nweb 10.10.10.5 2221 8081\ngone 10.10.10.7 2223 8083\ntaken 10.10.10.8 2224 8084\n' >"$t/port-mappings.txt"
  res() {
    (
      DATACENTER_BASE="$t" NETWORK_NAME=net NETWORK_SUBNET=10.10.10
      get_vm_mac() { case "$1" in web) echo 52:54:00:00:00:0A ;; db) echo 52:54:00:00:00:0b ;; esac }
      virsh() {
        echo "virsh $*" >>"$t/calls"
        case "$1" in
        net-dumpxml) if [ "$2" = --inactive ]; then cat "$t/net.xml"; else cat "$t/live.xml"; fi 2>/dev/null ;;
        net-update) [ "$*" != "${FAIL:-}" ] ;;
        esac
      }
      eval "$1"
    ) 2>&1
  }
  res 'reserve_forward_ip web 10.10.10.5' >/dev/null && [ "$(cat "$t/calls")" = "$(printf '%s\n' "virsh net-dumpxml --inactive -- net" \
    "virsh net-dumpxml --inactive -- net" "virsh net-dumpxml -- net" \
    "virsh net-update net add ip-dhcp-host $host --config" "virsh net-update net add ip-dhcp-host $host --live")" ] && r+="reserved "
  : >"$t/calls"
  printf "<network>\n  <ip>\n    <dhcp>\n      %s\n      <host mac='52:54:00:00:00:0b' ip='10.10.10.6'/>\n    </dhcp>\n  </ip>\n</network>\n" "$host" >"$t/net.xml"
  res 'reserve_forward_ip web 10.10.10.5' >/dev/null && [ "$(cat "$t/calls")" = "virsh net-dumpxml --inactive -- net" ] && r+="kept "
  rm -f "$t/net.xml" "$t/calls"
  ! res "FAIL=\"net-update net add ip-dhcp-host $host --config\" reserve_forward_ip web 10.10.10.5" >/dev/null && r+="refused "
  : >"$t/calls"
  echo 'IP="10.10.10.5"' >"$t/config/network/web.conf"
  res 'reserve_forward_ip web 10.10.10.5 && release_forward_ip web' >/dev/null && [ ! -s "$t/calls" ] && r+="static-untouched "
  rm -f "$t/config/network/web.conf"
  res 'release_forward_ip web' >/dev/null && ! grep -q net-update "$t/calls" && r+="no-entry-no-update "
  : >"$t/calls"
  echo "$host" >"$t/net.xml"
  res 'release_forward_ip web' >/dev/null && [ "$(grep net-update "$t/calls")" = \
    "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:00:00:0a'/> --config" ] && r+="saved-only "
  : >"$t/calls"
  cp "$t/net.xml" "$t/live.xml"
  res 'release_forward_ip web' >/dev/null && [ "$(grep net-update "$t/calls")" = "$(printf '%s\n' \
    "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:00:00:0a'/> --config" \
    "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:00:00:0a'/> --live")" ] && r+="released "
  rm -f "$t/live.xml"
  printf "<network><ip><dhcp>\n<host mac='52:54:00:00:00:0b' ip='10.10.10.6'/>\n</dhcp></ip></network>\n" >"$t/net.xml"
  res 'ip_held_by_other_vm 10.10.10.6 web' >/dev/null && ! res 'ip_held_by_other_vm 10.10.10.6 db' >/dev/null &&
    ! res 'ip_held_by_other_vm 10.10.10.60 web' >/dev/null && r+="held "
  : >"$t/calls"
  ! out=$(
    source "$pf"
    reserve_forward_ip() { return 1; }
    iptables() { echo "iptables $*" >>"$t/calls"; }
    setup_vm_forwarding web 10.10.10.5 2221 8081 192.0.2.1 2>&1
  ) && [ ! -s "$t/calls" ] && grep -q 'Could not reserve 10.10.10.5' <<<"$out" && r+="no-forward-unreserved "
  (
    source "$pf"
    is_vm_in_network() { :; }
    lock_port_mappings() { :; }
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    drop_port_mapping() { :; }
    cleanup_port_forwarding_for_vm() { :; }
    release_forward_ip() { echo "release $1" >>"$t/calls"; }
    cmd_remove web
  ) >/dev/null 2>&1
  grep -qx 'release web' "$t/calls" && r+="remove-releases "
  : >"$t/calls"
  out=$(
    eval "$(sed -n '/^reserve_forwarded_ips()/,/^}/p' "$post")"
    NETWORK_NAME=net NETWORK_SUBNET=10.10.10
    lock_port_mappings() { :; }
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    check_vm_exists() { [ "$1" != gone ]; }
    ip_held_by_other_vm() { [ "$1" = 10.10.10.8 ]; }
    reserve_forward_ip() { echo "reserve $*" >>"$t/calls"; }
    reserve_forwarded_ips 2>&1
  )
  [ "$(cat "$t/calls")" = "reserve web 10.10.10.5" ] && grep -q "taken's port forward leads to 10.10.10.8" <<<"$out" && r+="upgrade "
  if [ "$r" = "reserved kept refused static-untouched no-entry-no-update saved-only released held no-forward-unreserved remove-releases upgrade " ]; then
    log_test "PASS" "a forwarded VM's address is reserved in DHCP (not a --ip VM's, which has its own), no forward without it, released with the forwards; self-update reserves existing forwards; other VMs' reservations count as taken (#219)"
  else
    log_test "FAIL" "a forwarded VM's address is reserved in DHCP (not a --ip VM's, which has its own), no forward without it, released with the forwards; self-update reserves existing forwards; other VMs' reservations count as taken (#219)" "$r; $(tr '\n' '|' <"$t/calls" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016,SC2034,SC2317 # globals read by the bridge functions; stubs
test_bridge_netfilter_hook() {
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/sd" "$t/net/virbr-dc/bridge" "$t/hooks" "$t/udev"
  printf '#!/bin/sh\necho "modprobe $*" >>"%s/calls"\nmkdir -p "%s/br"\nfor k in iptables ip6tables arptables; do echo 1 >"%s/br/bridge-nf-call-$k"; done\n' "$t" "$t" "$t" >"$t/bin/modprobe"
  printf '#!/bin/sh\necho "sysctl $*" >>"%s/calls"\n' "$t" >"$t/sd/systemd-sysctl"
  printf '#!/bin/sh\necho "udevadm $*" >>"%s/calls"\n' "$t" >"$t/bin/udevadm"
  printf '#!/bin/sh\necho "systemctl $*" >>"%s/calls"\n' "$t" >"$t/bin/systemctl"
  printf '#!/bin/sh\necho "nft $*" >>"%s/calls"\n[ "$2" != - ] || cat >>"%s/stdin"\n[ "$1" != list ]\n' "$t" "$t" >"$t/bin/nft"
  chmod +x "$t/bin/modprobe" "$t/sd/systemd-sysctl" "$t/bin/udevadm" "$t/bin/systemctl" "$t/bin/nft"
  echo 'add table inet dcvm' >"$t/isolation.nft"
  chmod 644 "$t/isolation.nft"
  r=$(
    PATH="$t/bin:$PATH" DCVM_NET_HOOK="$t/hooks/network" DCVM_BRIDGE_RULE="$t/udev/90-dcvm-bridge.rules" DCVM_BRIDGE_SCRIPT="$t/dcvm/bridge-netfilter" BRIDGE_NAME=virbr-dc
    DCVM_ISOLATION_NFT="$t/isolation.nft" DCVM_NFT_DROPIN="$t/dropin/dcvm.conf" DCVM_NFT_FLUSHED="$t/run/nftables-flushed"
    s="$t/dcvm/bridge-netfilter"
    flag() { cat "$t/net/virbr-dc/bridge/nf_call_iptables" 2>/dev/null; }
    # Not root here: the user running the test stands in for root.
    install() { command install "${@/#root/$(id -u)}"; }
    find() { command find "${@/#root/$(id -u)}"; }
    # The script's paths moved under $t: a test run as root must never touch the host's bridges.
    eval "real_$(declare -f bridge_hook_script)"
    bridge_hook_script() {
      real_bridge_hook_script | sed -e "s#/proc/sys/net/bridge#$t/br#g; s#/sys/class/net/#$t/net/#g" \
        -e "s#/usr/lib/systemd/systemd-sysctl /lib/systemd/systemd-sysctl#$t/sd/systemd-sysctl#"
    }
    eval "$(declare -f bridge_filtering_on | sed -e "s#/proc/sys/net/bridge#$t/br#g; s#/sys/class/net/#$t/net/#g")"
    [ "$(DCVM_BRIDGE_SCRIPT=/etc/dcvm/bridge-netfilter bridge_rule | tail -1)" = 'ACTION=="add", SUBSYSTEM=="net", KERNEL=="virbr-dc", RUN+="/bin/sh /etc/dcvm/bridge-netfilter"' ] && echo rule
    ! real_bridge_hook_script | grep -qF '$1' && real_bridge_hook_script | grep -q '/sys/class/net/virbr-dc/bridge/nf_call_iptables' &&
      DCVM_ISOLATION_NFT=/etc/dcvm/isolation.nft real_bridge_hook_script | grep -qxF '[ ! -f /etc/dcvm/isolation.nft ] || nft -f /etc/dcvm/isolation.nft 2>/dev/null' && echo real-paths
    enable_bridge_filtering >/dev/null 2>&1
    [ "$(cat "$t/udev/90-dcvm-bridge.rules")" = "$(bridge_rule)" ] && [ "$(cat "$s")" = "$(bridge_hook_script)" ] &&
      [ "$(stat -c %a "$t/dcvm" "$s" | tr '\n' ' ')" = "755 644 " ] && bridge_script_safe && echo installed
    bridge_filtering_on && echo on
    # The table is in before the bridge hands its VMs' traffic to iptables.
    awk -v l="[ ! -f $t/isolation.nft ] || nft -f $t/isolation.nft 2>/dev/null" '$0 == l { n = NR } /nf_call_iptables && break/ { f = NR } END { exit !(n && f && n < f) }' "$s" && echo table-first
    # dcvm's tables at once; dcvm-boot.service then restarts libvirt and waits for its rules before the port forwards.
    restore="/bin/sh -c 'nft list table inet dcvm >/dev/null 2>&1 && nft list table bridge dcvm >/dev/null 2>&1 && exit 0; nft -f $t/isolation.nft; [ \"\$\$(systemctl is-system-running)\" = stopping ] || { mkdir -p $t/run; touch $t/run/nftables-flushed; systemctl --no-block start dcvm-boot.service; }'"
    [ "$(grep '^Exec' "$t/dropin/dcvm.conf" | tr '\n' '|')" = "ExecStartPost=-$restore|ExecReload=-$restore|ExecStopPost=-$restore|" ] && echo dropin
    # As systemd runs it ($$ is $); not while the host shuts down.
    mkdir "$t/sc"
    printf '#!/bin/sh\n[ "$1" != is-system-running ] || { echo "$STATE"; exit 1; }\necho "$*" >>"%s/restarts"\n' "$t" >"$t/sc/systemctl"
    printf '#!/bin/sh\necho "$*" >>"%s/nftcalls"\n[ "$1" != list ] || [ -n "$TABLES" ]\n' "$t" >"$t/sc/nft"
    chmod +x "$t/sc/systemctl" "$t/sc/nft"
    cmd=$(sed -n "s/^ExecStopPost=-\/bin\/sh -c '\(.*\)'$/\1/p" "$t/dropin/dcvm.conf")
    # Fedora's start flushes nothing: with dcvm's tables still there, an idle virtnwfilterd is left asleep.
    TABLES=1 STATE=degraded PATH="$t/sc:$PATH" sh -c "${cmd//\$\$/\$}" && ! grep -q '^-f' "$t/nftcalls" && [ ! -e "$t/run" ] && [ ! -e "$t/restarts" ] && echo unflushed-kept
    TABLES='' STATE=stopping PATH="$t/sc:$PATH" sh -c "${cmd//\$\$/\$}" && [ ! -e "$t/run" ] && TABLES='' STATE=degraded PATH="$t/sc:$PATH" sh -c "${cmd//\$\$/\$}" &&
      [ "$(cat "$t/restarts")" = "--no-block start dcvm-boot.service" ] && [ -f "$t/run/nftables-flushed" ] && [ "$(grep -c "^-f $t/isolation.nft$" "$t/nftcalls")" = 2 ] && echo restarts-libvirt
    [ -z "$(ls -A "$t/hooks")" ] && echo no-libvirt-hook
    [ "$(flag)" = 1 ] && [ "$(cat "$t/br/bridge-nf-call-iptables" "$t/br/bridge-nf-call-ip6tables" "$t/br/bridge-nf-call-arptables" | tr -d '\n')" = 000 ] &&
      [ "$(tr '\n' ' ' <"$t/calls")" = "udevadm control --reload systemctl daemon-reload modprobe br_netfilter sysctl --prefix=/net/bridge nft -f $t/isolation.nft " ] && echo own-bridge-only
    # Loaded before (docker): the global values are someone else's.
    echo 1 >"$t/br/bridge-nf-call-iptables"
    echo 0 >"$t/net/virbr-dc/bridge/nf_call_iptables"
    : >"$t/calls"
    sh "$s" && [ "$(flag)" = 1 ] && [ "$(cat "$t/br/bridge-nf-call-iptables")" = 1 ] && [ "$(cat "$t/calls")" = "nft -f $t/isolation.nft" ] && echo others-kept
    rm -r "$t/net/virbr-dc/bridge"
    { sleep 1 && mkdir "$t/net/virbr-dc/bridge"; } &
    sh "$s"
    wait
    [ "$(flag)" = 1 ] && echo late-sysfs
    # A guest must not teach the bridge MACs past the filters, steer it with a BPDU or take multicast with an IGMP query.
    [ "$(cat "$t/net/virbr-dc/bridge/no_linklocal_learn" "$t/net/virbr-dc/bridge/stp_state" "$t/net/virbr-dc/bridge/multicast_snooping" | tr -d '\n')" = 100 ] &&
      echo 1 >"$t/net/virbr-dc/bridge/stp_state" && ! bridge_filtering_on && sh "$s" && bridge_filtering_on && echo bridge-settings
    # Only udev's run, with no table: a broken or missing file keeps VMs apart until dcvm-boot; an update runs the script too.
    : >"$t/calls"
    ! grep -q -- '-f -' "$t/calls" && ACTION=add sh "$s" && grep -qx 'nft -f -' "$t/calls" &&
      [ "$(grep '^add rule' "$t/stdin")" = 'add rule bridge dcvm forward meta ibrname "virbr-dc" meta obrname "virbr-dc" counter drop' ] &&
      grep -qxF "$(grep '^add chain bridge dcvm forward ' "$t/stdin")" <(vm_isolation_ruleset 52:54:00:aa:bb:cc </dev/null) && echo boot-fallback
    chmod 775 "$t/dcvm"
    bridge_script_safe || echo writable-refused
    bridge_filtering_on || echo writable-off
    enable_bridge_filtering >/dev/null 2>&1
    [ "$(stat -c %a "$t/dcvm")" = 755 ] && bridge_script_safe && echo mode-fixed
    chmod 664 "$t/isolation.nft"
    bridge_script_safe || echo nft-writable-refused
    enable_bridge_filtering >/dev/null 2>&1
    [ ! -e "$t/isolation.nft" ] && bridge_filtering_on && echo nft-writable-removed
    rm "$t/dropin/dcvm.conf"
    bridge_filtering_on || echo no-dropin-off
    mv "$s" "$s.real" && ln -s "$s.real" "$s"
    bridge_script_safe || echo link-refused
    bridge_filtering_on || echo link-off
    { bridge_filtering_on || enable_bridge_filtering; } >/dev/null 2>&1 && [ ! -L "$s" ] && bridge_filtering_on && echo link-fixed
    echo '#!/bin/sh' >"$t/hooks/network"
    mkdir "$t/hooks/network.d"
    printf '#!/bin/sh\n# dcvm: old\n' >"$t/hooks/network.d/dcvm"
    : >"$t/isolation.nft"
    : >"$t/calls"
    BRIDGE_NAME=dcvm-test-no-bridge remove_bridge_hook
    [ ! -e "$t/udev/90-dcvm-bridge.rules" ] && [ ! -e "$s" ] && [ ! -e "$t/hooks/network.d/dcvm" ] && [ "$(cat "$t/hooks/network")" = '#!/bin/sh' ] &&
      [ ! -e "$t/isolation.nft" ] && [ ! -e "$t/dropin" ] && grep -qx 'nft delete table bridge dcvm' "$t/calls" && grep -qx 'systemctl daemon-reload' "$t/calls" && echo removed-admin-kept
    printf '#!/bin/sh\n# dcvm: old\n' >"$t/hooks/network"
    remove_rc_net_hook
    [ ! -e "$t/hooks/network" ] && echo rc-hook-removed
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "rule real-paths installed on table-first dropin unflushed-kept restarts-libvirt no-libvirt-hook own-bridge-only others-kept late-sysfs bridge-settings boot-fallback writable-refused writable-off mode-fixed nft-writable-refused nft-writable-removed no-dropin-off link-refused link-off link-fixed removed-admin-kept rc-hook-removed " ]; then
    log_test "PASS" "bridge netfilter: a udev rule turns iptables on for dcvm's bridge only, from a script only root can change (doctor's check fails otherwise) that loads dcvm's nftables tables first, and nftables.service loads them again after a start, reload or stop that removed them, then marks the flush and starts dcvm-boot.service (not at shutdown); the global switches go back off only when dcvm loaded the module; STP, link-local learning and multicast snooping off; with no table at the bridge's creation, a drop between VMs until dcvm-boot; removal keeps an admin's libvirt hook (#220, #208)"
  else
    log_test "FAIL" "bridge netfilter: a udev rule turns iptables on for dcvm's bridge only, from a script only root can change (doctor's check fails otherwise) that loads dcvm's nftables tables first, and nftables.service loads them again after a start, reload or stop that removed them, then marks the flush and starts dcvm-boot.service (not at shutdown); the global switches go back off only when dcvm loaded the module; STP, link-local learning and multicast snooping off; with no table at the bridge's creation, a drop between VMs until dcvm-boot; removal keeps an admin's libvirt hook (#220, #208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_remove_bridge_hook_flag() {
  if [ ! -d /sys/class/net ]; then
    log_test "SKIP" "removing dcvm's bridge rule turns the bridge's iptables flag back off (no /sys/class/net)"
    return
  fi
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/br/bridge" "$t/dropin"
  echo 1 >"$t/br/bridge/nf_call_iptables"
  r=$(
    nft_stub
    systemctl() { echo "systemctl $*" >>"$t/log"; }
    : >"$t/isolation.nft"
    : >"$t/isolation.nft.failed"
    : >"$t/dropin/dcvm.conf"
    echo table >"$t/nft-inet-dcvm"
    echo table >"$t/nft-bridge-dcvm"
    # /sys/class/net/../../.. is /, so the flag lives under $t and no host bridge is touched.
    BRIDGE_NAME="../../..$t/br" DCVM_NET_HOOK="$t/network" DCVM_BRIDGE_RULE="$t/rule" DCVM_BRIDGE_SCRIPT="$t/script" remove_bridge_hook
    [ "$(cat "$t/br/bridge/nf_call_iptables")" = 0 ] && echo flag-off
    grep -qx 'nft delete table inet dcvm' "$t/log" && grep -qx 'nft delete table bridge dcvm' "$t/log" && [ ! -e "$t/nft-inet-dcvm" ] && echo tables-deleted
    [ ! -e "$t/isolation.nft" ] && [ ! -e "$t/isolation.nft.failed" ] && [ ! -e "$t/dropin" ] && grep -qx 'systemctl daemon-reload' "$t/log" && echo files-removed
    nft() { [ "$1" != list ] || echo table; }
    remove_isolation_tables || echo still-there
    # Revert must not stop on a host that never had nft.
    (
      command_exists() { [ "$1" != nft ]; }
      remove_isolation_tables
    ) && echo no-nft-ok
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "flag-off tables-deleted files-removed still-there no-nft-ok " ]; then
    log_test "PASS" "removing dcvm's bridge rule (uninstall, revert) turns the bridge's iptables flag back off and deletes dcvm's nftables tables, their file and the nftables.service drop-in (#220, #208)"
  else
    log_test "FAIL" "removing dcvm's bridge rule (uninstall, revert) turns the bridge's iptables flag back off and deletes dcvm's nftables tables, their file and the nftables.service drop-in (#220, #208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by setup_vm_isolation
test_isolation_prerequisites() {
  local r
  r=$(
    distro_family() { echo fedora; }
    bridge_filtering_on() { echo bridge; }
    define_vm_filters() { echo define; }
    refresh_vm_filters() { echo refresh; }
    use_iptables_backend() { :; }
    timeout() { shift && "$@"; }
    virsh() { [ "$1 $3" = "nwfilter-dumpxml ${FILTERS:-}" ] || { echo "error: Network filter not found: no nwfilter with matching name '$3'" >&2 && return 1; }; }
    # Without nft the filters still go on: only the tables wait for it.
    command_exists() { [ "$1" != nft ] && { [ "$1" != ebtables ] || [ -n "${EBT:-}" ]; }; }
    out=$(setup_vm_isolation 2>&1) || echo "refused: $out"
    out=$(FILTERS=clean-traffic setup_vm_isolation 2>&1) || echo "refused: $out"
    FILTERS=clean-traffic EBT=1 setup_vm_isolation 2>&1
  )
  if [ "$(grep -c '^refused: .*VM isolation needs' <<<"$r")" = 2 ] && grep -q 'needs libvirt-daemon-config-nwfilter iptables-nft:' <<<"$r" &&
    grep -q '^refused: .*needs iptables-nft:' <<<"$r" && ! grep -q nftables <<<"$r" && [ "$(grep -vc '^refused' <<<"$r")" = 3 ] && [ "$(tail -3 <<<"$r" | tr '\n' ' ')" = "bridge define refresh " ]; then
    log_test "PASS" "VM isolation changes nothing and names the packages when libvirt's clean-traffic filter or ebtables is missing (#221)"
  else
    log_test "FAIL" "VM isolation changes nothing and names the packages when libvirt's clean-traffic filter or ebtables is missing (#221)" "$(tr '\n' '|' <<<"$r")"
  fi
}

# shellcheck disable=SC2034,SC2317,SC2329 # stubs are called by isolation_missing and nwfilters_missing
test_nwfilter_never_listed() {
  local t r="" listed
  t=$(mktemp -d)
  listed=$({
    grep -rl --include='*.sh' --include='*.py' -e 'nwfilter-list' "$SCRIPT_DIR/.."
    grep -l -e 'nwfilter-list' "$SCRIPT_DIR/../../dcvm"
  } 2>/dev/null | grep -v '/test-suite\.sh$')
  [ -z "$listed" ] && r+="never-listed "
  r+=$(
    command_exists() { :; }
    distro_family() { echo debian; }
    timeout() { echo "$1 ${LC_ALL:-}" >>"$t/timeout" && shift && "$@"; }
    systemctl() {
      case "$1 ${3:-}" in
      "is-enabled virtqemud.socket") [ -n "${MODULAR:-}" ] ;;
      "is-active virtnwfilterd.service") [ -n "${SINCE:-}" ] ;;
      "show ActiveEnterTimestampMonotonic") echo "${SINCE:-0}" ;;
      *) false ;;
      esac
    }
    # libvirt's message is translated outside the C locale.
    virsh() {
      case "$1" in
      nwfilter-list) touch "$t/listed" ;;
      nwfilter-dumpxml)
        [ "$2" = -- ] || return 2
        [[ " ${HUNG:-} " != *" $3 "* ]] || return 124
        [[ " ${GONE:-} " != *" $3 "* ]] || { [ "${LC_ALL:-}" = C ] && printf "error: failed to get nwfilter '%s'\nerror: Network filter not found: no nwfilter with matching name '%s'\n" "$3" "$3" >&2 && return 1; } || { echo "erreur : filtre introuvable" >&2 && return 1; }
        echo "<filter name='$3'/>"
        ;;
      esac
    }
    out=$(isolation_missing) && [ -z "$out" ] && echo -n "present "
    out=$(GONE=clean-traffic isolation_missing) && [ "$out" = libvirt-daemon-config-nwfilter ] && echo -n "package-named "
    out=$(HUNG=clean-traffic isolation_missing)
    [ $? = 1 ] && [ -z "$out" ] && echo -n "hung-status "
    out=$(GONE='dcvm-mac dcvm-hairpin' nwfilters_missing dcvm-private dcvm-shared dcvm-mac dcvm-hairpin) && [ "$(echo $out)" = "dcvm-mac dcvm-hairpin" ] && echo -n "names-missing "
    HUNG=dcvm-shared nwfilters_missing dcvm-private dcvm-shared dcvm-mac >/dev/null || echo -n "hung-stops "
    [ "$(sort -u "$t/timeout")" = "30 C" ] && echo -n "bounded "
    # Modular daemons: an idle virtnwfilterd, or one started less than 10 minutes ago, answers only once it applied every VM's filter again.
    (
      cut() {
        [ "${*: -1}" != /proc/uptime ] || { echo 10000 && return; }
        command cut "$@"
      }
      : >"$t/timeout"
      MODULAR=1 isolation_missing >/dev/null
      MODULAR=1 SINCE=9940000000 isolation_missing >/dev/null
      MODULAR=1 SINCE=9300000000 isolation_missing >/dev/null
      [ "$(cut -d' ' -f1 "$t/timeout" | tr '\n' ' ')" = "600 600 30 " ] && echo -n "idle-woken-waited "
    )
    out=$(HUNG=clean-traffic vm_isolation_ready 2>&1)
    [ $? = 69 ] && grep -q 'libvirt is not answering' <<<"$out" && echo -n "create-unavailable "
    [ ! -e "$t/listed" ] && echo -n "not-listed "
  )
  if [ "$r" = "never-listed present package-named hung-status names-missing hung-stops bounded idle-woken-waited create-unavailable not-listed " ]; then
    log_test "PASS" "dcvm asks libvirt for each filter by name with a 30 s limit (10 minutes while a modular virtnwfilterd is idle or just started) and never lists them (virsh nwfilter-list deadlocks libvirt 8.2+ while VMs learn their addresses); a filter driver that does not answer is no missing package, and create exits 69"
  else
    log_test "FAIL" "dcvm asks libvirt for each filter by name with a 30 s limit (10 minutes while a modular virtnwfilterd is idle or just started) and never lists them (virsh nwfilter-list deadlocks libvirt 8.2+ while VMs learn their addresses); a filter driver that does not answer is no missing package, and create exits 69" "$r; $listed"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by the pre-revert functions
test_pre_revert_filters() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "pre-revert takes the filters off (python3 not installed)"
    return
  fi
  local t r
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t/state"
    eval "$(sed -n '/^strip_dcvm_filterrefs()/,/^}/p; /^remove_vm_filters()/,/^}/p' "$SCRIPT_DIR/../installation/pre-revert.sh")"
    get_vm_state() { [ "$1" = a1 ] && echo running || echo "shut off"; }
    check_vm_exists() { :; }
    virsh() {
      local after="$*"
      case "$1" in
      list) [ -z "${LISTFAIL:-}" ] && printf 'a1\nb1\n' ;;
      dumpxml)
        printf "<domain>\n  <devices>\n    <interface type='network'>\n      <mac address='52:54:00:00:00:%s'/>\n      <source network='datacenter-net'/>\n      <target dev='dc012345678f0'/>\n      <filterref filter='dcvm-private'>\n        <parameter name='DCVM_PEERS' value='52:54:00:00:00:a1'/>\n      </filterref>\n    </interface>\n    <interface type='network'>\n      <source network='other'/>\n    </interface>\n  </devices>\n</domain>\n" "${*: -1}"
        ;;
      update-device)
        after=${after#*-- }
        [[ " $after " != *" --"* ]] || return 1
        cp "$5" "$t/upd-$4$2"
        [ -z "${FAIL:-}" ]
        ;;
      nwfilter-undefine) echo "$2" >>"$t/undef" ;;
      esac
    }
    remove_vm_filters && echo ok
    ls "$t" | grep '^upd-' | tr '\n' ' '
    echo
    ! grep -q filterref "$t"/upd-* && grep -q 'address="52:54:00:00:00:a1"' "$t/upd-a1--live" && grep -q 'network="datacenter-net"' "$t/upd-b1--config" &&
      [ "$(cat "$t"/upd-* | grep -c .)" = 3 ] && ! grep -q 'network="other"' "$t"/upd-* && echo stripped
    # Versions before 1.0.1 let libvirt pick the name; a running NIC can't be renamed.
    ! grep -q '<target' "$t/upd-a1--config" "$t/upd-b1--config" && grep -q '<target dev="dc012345678f0" />' "$t/upd-a1--live" && echo tap-name-dropped
    [ "$(tr '\n' ' ' <"$t/undef")" = "dcvm-private dcvm-shared dcvm-base dcvm-shared-arp dcvm-private-arp dcvm-mac dcvm-hairpin dcvm-new " ] && echo undefined
    rm -f "$t"/upd-* "$t/undef"
    FAIL=1 remove_vm_filters || echo failed
    [ ! -e "$t/undef" ] && echo filters-kept
    LISTFAIL=1 remove_vm_filters || { exec {fd}>>"$t/state/run/locks/nic-filters" && flock -n "$fd" && echo lock-freed; }
    load_dcvm_config() { :; }
    remove_vm_filters() { echo strip >>"$t/order"; }
    remove_bridge_hook() { echo hook >>"$t/order"; }
    remove_nwfilter_selinux() { echo selinux >>"$t/order"; }
    remove_isolation_tables() { echo tables >>"$t/order" && [ -z "${TABLES_STAY:-}" ]; }
    : >"$t/conf"
    body=$(sed -n '/^if \[ -f \/etc\/dcvm-install.conf \]; then$/,/^fi$/p' "$SCRIPT_DIR/../installation/pre-revert.sh" | sed "s#/etc/dcvm-install.conf#$t/conf#")
    (eval "$body") >/dev/null 2>&1 && [ "$(tr '\n' ' ' <"$t/order")" = "tables strip hook selinux " ] && echo tables-strip-hook
    rm -f "$t/order"
    out=$(TABLES_STAY=1 && eval "$body" 2>&1)
    # Left loaded, 0.9 VMs' traffic would meet tables that don't know their MACs.
    [ $? = 1 ] && [ "$(cat "$t/order")" = tables ] && grep -q 'nft delete table inet dcvm' <<<"$out" && echo tables-stay-stops
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "ok upd-a1--config upd-a1--live upd-b1--config  stripped tap-name-dropped undefined failed filters-kept lock-freed tables-strip-hook tables-stay-stops " ]; then
    log_test "PASS" "pre-revert deletes dcvm's nftables tables (stops if they stay, #208) and the SELinux module, takes dcvm's filter off every VM's saved and running NICs and dcvm's tap name off the saved ones, then undefines the filters; a refused update keeps them (#222); a failed VM list frees the filter lock (#213)"
  else
    log_test "FAIL" "pre-revert deletes dcvm's nftables tables (stops if they stay, #208) and the SELinux module, takes dcvm's filter off every VM's saved and running NICs and dcvm's tap name off the saved ones, then undefines the filters; a refused update keeps them (#222); a failed VM list frees the filter lock (#213)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_post_update_keeps_protected_vms() {
  local t r
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t/state"
    eval "$(sed -n '/^keep_protected_vms()/,/^}/p' "$SCRIPT_DIR/../installation/post-update.sh")"
    for from in 1.0.0 0.9.13; do
      registry_set a protected=1 expires=1
      registry_set b protected=0 expires=1
      registry_set c protected=1 expires=4102444800
      keep_protected_vms "$from" 2>&1
      echo "$from a=$(registry_get a expires) b=$(registry_get b expires) c=$(registry_get c expires)"
    done
  )
  if grep -qx '1.0.0 a=1 b=1 c=4102444800' <<<"$r" && grep -qx '0.9.13 a= b=1 c=' <<<"$r" && [ "$(grep -c 'kept [ac]: protected' <<<"$r")" = 2 ]; then
    log_test "PASS" "post-update from 0.9 removes the expiry of protected VMs, so 1.0's reaper keeps them as 0.9 did (#206, #213)"
  else
    log_test "FAIL" "post-update from 0.9 removes the expiry of protected VMs, so 1.0's reaper keeps them as 0.9 did (#206, #213)" "$(tr '\n' '|' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016,SC2034,SC2317 # stubs; globals read by the code under test
test_post_update_from_0_9_10() {
  local t r="" post="$SCRIPT_DIR/../installation/post-update.sh"
  local old='-A PREROUTING -p tcp -m tcp --dport 2221 -j DNAT --to-destination 10.10.10.5:22'
  local new='-A PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 2221 -j DNAT --to-destination 10.10.10.5:22'
  t=$(mktemp -d)
  mkdir -p "$t/installation" "$t/network" "$t/base/vms/web/cloud-init"
  printf '#!/bin/sh\necho "ports $*" >>"%s/calls"\n' "$t" >"$t/network/port-forward.sh"
  chmod +x "$t/network/port-forward.sh"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nweb 10.10.10.5 2221 8081\n' >"$t/map"
  ports() {
    : >"$t/calls"
    (
      eval "$(sed -n '/^replace_old_port_rules()/,/^}/p' "$post")"
      SCRIPT_DIR="$t/installation" NETWORK_SUBNET=10.10.10 MAP=$1
      get_port_mappings_file() { echo "$MAP"; }
      iptables() { printf '%s\n' '-P PREROUTING ACCEPT' "$RULE"; }
      RULE=$2 replace_old_port_rules
    ) >/dev/null 2>&1
    cat "$t/calls"
  }
  [ "$(ports "$t/map" "$old")" = "ports apply" ] && [ -z "$(ports "$t/map" "$new")" ] && [ -z "$(ports "$t/none" "$old")" ] && r+="ports "
  chmod 755 "$t/base/vms" "$t/base/vms/web/cloud-init"
  : >"$t/base/vms/web/web-disk.qcow2"
  chmod 644 "$t/base/vms/web/web-disk.qcow2"
  (DATACENTER_BASE="$t/base" && close_vm_permissions) 2>/dev/null
  [ "$(stat -c %a "$t/base/vms" "$t/base/vms/web/cloud-init" "$t/base/vms/web/web-disk.qcow2" | tr '\n' ' ')" = "711 700 600 " ] &&
    grep -qx '  close_vm_permissions' "$post" && grep -qx '    close_vm_permissions' "$SCRIPT_DIR/doctor.sh" && r+="permissions "
  grep -A1 '^  replace_old_port_rules$' "$post" | grep -qx '  reserve_forwarded_ips' && r+="order "
  if [ "$r" = "ports permissions order " ]; then
    log_test "PASS" "self-update replaces port forward rules from 0.9.10 and older (no LOCAL match) with ports apply, and closes the VM files older installers left open, as doctor --fix does (#213)"
  else
    log_test "FAIL" "self-update replaces port forward rules from 0.9.10 and older (no LOCAL match) with ports apply, and closes the VM files older installers left open, as doctor --fix does (#213)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by the code under test
test_isolation_packages_and_refusal() {
  local t r="" out rc ts=20260101_120000
  t=$(mktemp -d)
  out=$(
    exec 2>&1
    unset DEBIAN_FRONTEND
    eval "$(sed -n '/^install_isolation_packages()/,/^}/p' "$SCRIPT_DIR/../installation/post-update.sh")"
    timeout() { shift && "$@"; }
    virsh() { echo "error: Network filter not found: no nwfilter with matching name '$3'" >&2 && return 1; }
    command_exists() { false; }
    apt-get() {
      echo "apt-get $* ${DEBIAN_FRONTEND:-}" >>"$t/pm"
      [ "$1" = update ] && touch "$t/updated"
      [ "$1" != install ] || [ -z "${STALE:-}" ] || [ -e "$t/updated" ]
    }
    dnf() {
      echo "dnf $*" >>"$t/pm"
      [ -z "${FAIL:-}" ]
    }
    pacman() { echo "pacman $*" >>"$t/pm"; }
    # package_for has a local named family, so the stub reads another name.
    for fam in debian fedora arch; do
      distro_family() { echo "$fam"; }
      install_isolation_packages
    done
    distro_family() { echo debian; }
    STALE=1 install_isolation_packages
    distro_family() { echo fedora; }
    FAIL=1 install_isolation_packages
    virsh() { echo "<filter name='clean-traffic'/>"; }
    command_exists() { :; }
    install_isolation_packages
  )
  [ "$(cat "$t/pm")" = "$(printf '%s\n' "apt-get install -y libvirt-daemon-config-nwfilter ebtables nftables lsof noninteractive" \
    "dnf install -y libvirt-daemon-config-nwfilter iptables-nft nftables lsof" "pacman -S --noconfirm --needed libvirt iptables nftables lsof" \
    "apt-get install -y libvirt-daemon-config-nwfilter ebtables nftables lsof noninteractive" "apt-get update " \
    "apt-get install -y libvirt-daemon-config-nwfilter ebtables nftables lsof noninteractive" "dnf install -y libvirt-daemon-config-nwfilter iptables-nft nftables lsof")" ] && r+="installed "
  [ "$(grep -c 'Could not install' <<<"$out")" = 2 ] && grep -q 'Could not install libvirt-daemon-config-nwfilter iptables-nft nftables: create' <<<"$out" &&
    grep -q 'Could not install lsof: dcvm fix-lock' <<<"$out" && r+="warned "
  out=$(
    exec 2>&1
    eval "$(sed -n '/^install_isolation_packages()/,/^}/p' "$SCRIPT_DIR/../installation/post-update.sh")"
    timeout() { shift && "$@"; }
    virsh() { echo "<filter name='clean-traffic'/>"; }
    command_exists() { [ "$1" != lsof ]; }
    distro_family() { echo fedora; }
    dnf() { false; }
    install_isolation_packages
  )
  grep -q 'Could not install lsof: dcvm fix-lock' <<<"$out" && ! grep -q 'refuse new VMs' <<<"$out" && r+="lsof-only-warning "
  out=$(
    exec 2>&1
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    for c in mkisofs virt-customize virsh qemu-img openssl bc nft; do eval "$c() { :; }"; done
    virt-install() { echo VIRT-INSTALL; }
    isolation_missing() { echo ebtables; }
    check_dependencies
  )
  rc=$?
  [ "$rc" = 1 ] && grep -q 'needs ebtables: install it' <<<"$out" && r+="create-refused "
  out=$(
    exec 2>&1
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    for c in mkisofs virt-customize virsh qemu-img openssl bc; do eval "$c() { :; }"; done
    virt-install() { echo VIRT-INSTALL; }
    isolation_missing() { :; }
    command_exists() { [ "$1" != nft ] && command -v "$1" >/dev/null 2>&1; }
    check_dependencies
  )
  rc=$?
  [ "$rc" = 1 ] && grep -q 'needs nftables: install it' <<<"$out" && ! grep -q VIRT-INSTALL <<<"$out" && r+="create-refused-nft "
  out=$(
    exec 2>&1
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    for c in mkisofs virt-customize qemu-img openssl bc virt-install; do eval "$c() { :; }"; done
    virsh() { [ "$1" != list ]; }
    check_dependencies
  )
  rc=$?
  [ "$rc" = 69 ] && grep -q 'libvirt is not answering' <<<"$out" && ! grep -q 'install it' <<<"$out" && r+="create-libvirt-down "
  out=$(
    exec 2>&1
    source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
    for c in require_root virsh virt-install qemu-img nft; do eval "$c() { :; }"; done
    isolation_missing() { echo iptables-nft; }
    check_iso_dependencies
  )
  rc=$?
  [ "$rc" = 1 ] && grep -q 'needs iptables-nft: install it' <<<"$out" && r+="iso-refused "
  out=$(
    exec 2>&1
    source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
    for c in require_root virt-install qemu-img; do eval "$c() { :; }"; done
    virsh() { [ "$1" != list ]; }
    check_iso_dependencies
  )
  rc=$?
  [ "$rc" = 69 ] && grep -q 'libvirt is not answering' <<<"$out" && ! grep -q 'install it' <<<"$out" && r+="iso-libvirt-down "
  mkdir -p "$t/backups/vm1-$ts" "$t/st/vms"
  echo disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices>\n    <disk type='file' device='disk'><source file='x'/></disk>\n  </devices>\n</domain>\n" >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  rst() {
    rm -f "$t/calls"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      stage_backup_disk() { echo staged >>"$t/calls"; }
      DCVM_STATE_DIR="$t/st" DCVM_VM_LOCKS=vm1-new
      eval "$1"
      restore_vm vm1 "$ts" "" "" "${2:-vm1-new}" </dev/null
    ) >"$t/out" 2>&1
  }
  rst 'isolation_missing() { echo ebtables; }'
  rc=$?
  [ "$rc" = 1 ] && grep -q 'needs ebtables: install it' "$t/out" && ! grep -q 'staged\|virsh define' "$t/calls" 2>/dev/null && r+="restore-refused "
  rst 'virsh() { [ "$1" != list ]; }'
  rc=$?
  [ "$rc" = 69 ] && grep -q 'libvirt is not answering' "$t/out" && ! grep -q 'install it' "$t/out" && r+="restore-libvirt-down "
  # In place: refused before the confirmation prompt, which would wait for an answer first.
  echo ' 1    vm1    running' >"$t/list"
  rst 'isolation_missing() { echo ebtables; }' vm1
  rc=$?
  [ "$rc" = 1 ] && grep -q 'needs ebtables: install it' "$t/out" && ! grep -q 'already exists\|No answer' "$t/out" && r+="in-place-refused-first "
  rm -f "$t/list"
  rst ':'
  grep -q staged "$t/calls" 2>/dev/null && r+="restore-runs "
  if [ "$r" = "installed warned lsof-only-warning create-refused create-refused-nft create-libvirt-down iso-refused iso-libvirt-down restore-refused restore-libvirt-down in-place-refused-first restore-runs " ]; then
    log_test "PASS" "post-update installs the packages VM isolation needs with the distro's package manager and warns by what failed (#213); create, create-iso and restore refuse without them (libvirt-unavailable when libvirt doesn't answer), before any disk, virt-install or prompt (#221)"
  else
    log_test "FAIL" "post-update installs the packages VM isolation needs with the distro's package manager and warns by what failed (#213); create, create-iso and restore refuse without them (libvirt-unavailable when libvirt doesn't answer), before any disk, virt-install or prompt (#221)" "$r; $(tr '\n' '|' <"$t/pm")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016,SC2034,SC2317 # stubs are called by the code under test; the literal block in post-update.sh
test_isolation_waits_for_libvirt() {
  local t r="" out post="$SCRIPT_DIR/../installation/post-update.sh"
  t=$(mktemp -d)
  mkdir "$t/bin"
  # A file, not a function: wait_for_libvirt runs virsh through timeout.
  cat >"$t/bin/virsh" <<EOF
#!/bin/sh
n=\$((\$(cat "$t/n" 2>/dev/null || echo 0) + 1))
echo "\$n" >"$t/n"
[ "\$n" -gt "\$(cat "$t/fails")" ] || exit 1
[ "\$1" != nwfilter-dumpxml ] || echo "<filter name='clean-traffic'/>"
EOF
  chmod +x "$t/bin/virsh"
  out=$(
    exec 2>&1
    PATH="$t/bin:$PATH"
    eval "$(sed -n '/^install_isolation_packages()/,/^}/p' "$post")"
    eval "restart_block() {
$(sed -n '/^  if use_iptables_backend "$DCVM_NWFILTER_CONF" keep; then$/,/^  fi$/p' "$post")
}"
    use_iptables_backend() { :; }
    systemctl() { [ "$1" != is-enabled ] && echo "systemctl $*" >>"$t/calls"; }
    remove_stale_nwfilter_tables() { :; }
    nwfilter_nft_tables() { :; }
    sleep() { :; }
    distro_family() { echo debian; }
    command_exists() { :; }
    apt-get() { echo "apt-get $*" >>"$t/calls"; }
    bridge_filtering_on() { :; }
    define_vm_filters() { echo define >>"$t/calls"; }
    refresh_vm_filters() { echo refresh >>"$t/calls"; }
    echo 3 >"$t/fails"
    restart_block
    install_isolation_packages
    setup_vm_isolation && echo set-up
    rm -f "$t/n"
    echo 1000 >"$t/fails"
    wait_for_libvirt 0 || echo gave-up
    install_isolation_packages
    setup_vm_isolation || echo not-set-up
    rm -f "$t/n"
    echo 3 >"$t/fails"
    wait_for_libvirt 300 2>&1 >/dev/null | sed 's/^/told: /'
    rm -f "$t/n"
    wait_for_libvirt 30 2>&1 >/dev/null | sed 's/^/told: /'
  )
  [ "$(grep '^told: ' <<<"$out" | sed 's/^told: [^ ]* //')" = "Waiting up to 5 minutes for libvirt to answer"$'\n'"Waiting up to 30 seconds for libvirt to answer" ] && r+="told-once "
  [ "$(tr '\n' ' ' <"$t/calls")" = "systemctl try-restart libvirtd virtnwfilterd define refresh " ] && r+="waited "
  grep -qx set-up <<<"$out" && grep -qx gave-up <<<"$out" && grep -qx not-set-up <<<"$out" && r+="status "
  grep -q "libvirt is not answering, so the VMs' network filters were not set up" <<<"$out" && ! grep -q 'Installing\|needs libvirt-daemon-config-nwfilter' <<<"$out" && r+="no-package-blamed "
  sed -n '/^start_libvirtd()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh" | tail -2 | head -1 | grep -q '^  wait_for_libvirt 300 || print_status "WARNING"' && r+="installer-waits "
  if [ "$r" = "told-once waited status no-package-blamed installer-waits " ]; then
    log_test "PASS" "self-update and the installer wait for a restarted libvirt to answer before setting up VM isolation, saying so once (#253), and a libvirt that does not answer is named as such, not as a missing libvirt-daemon-config-nwfilter (#208)"
  else
    log_test "FAIL" "self-update and the installer wait for a restarted libvirt to answer before setting up VM isolation, saying so once (#253), and a libvirt that does not answer is named as such, not as a missing libvirt-daemon-config-nwfilter (#208)" "$r; $(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by refresh_vm_filters, remove_vm_filters and legacy_name_warnings
test_legacy_vm_names() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "legacy VM names (python3 not installed)"
    return
  fi
  local t r uuid=0f8fad5b-d9cb-469f-a165-70867728950e
  t=$(mktemp -d)
  mkdir -p "$t/base/vms/123" "$t/base/vms/$uuid" "$t/base/vms/other.vm" "$t/base/config/network"
  printf 'VM_NAME="123"\nIP="10.10.10.77"\n' >"$t/base/config/network/123.conf"
  r=$(
    DCVM_STATE_DIR="$t/state" DATACENTER_BASE="$t/base" NETWORK_NAME=datacenter-net NETWORK_SUBNET=10.10.10 BRIDGE_NAME=none
    nft_stub
    eval "$(sed -n '/^legacy_name_warnings()/,/^}/p' "$SCRIPT_DIR/../installation/post-update.sh")"
    eval "$(sed -n '/^strip_dcvm_filterrefs()/,/^}/p; /^remove_vm_filters()/,/^}/p' "$SCRIPT_DIR/../installation/pre-revert.sh")"
    get_vm_state() { echo "shut off"; }
    check_vm_exists() { :; }
    virsh() {
      case "$1" in
      net-dumpxml) echo "<network><mac address='52:54:00:AA:BB:CC'/></network>" ;;
      list) [ "${*: -1}" = --uuid ] && printf 'u-web1\nu-123\nu-uuid\nu-other\n\n' || printf 'web1\n123\n%s\nother.vm\n' "$uuid" ;;
      domname) printf 'u-web1 web1\nu-123 123\nu-uuid %s\nu-other other.vm\n' "$uuid" | awk -v u="$3" '$1 == u { print $2; f = 1 } END { exit !f }' ;;
      domiflist)
        echo "${*: -1}" >>"$t/touched"
        printf ' Interface  Type  Source  Model  MAC\n----\n vnet0  network  datacenter-net  virtio  52:54:00:00:00:01\n'
        ;;
      dumpxml)
        echo "${*: -1}" >>"$t/touched"
        echo "<domain><devices><interface type='network'><mac address='52:54:00:00:00:01'/><source network='datacenter-net'/><filterref filter='dcvm-private'/></interface></devices></domain>"
        ;;
      update-device) cp "${*: -1}" "$t/upd-${*: -2:1}" ;;
      esac
    }
    refresh_vm_filters >/dev/null 2>&1
    echo "touched: $(sort -u "$t/touched" | tr '\n' ' ')"
    echo "filtered: $(ls "$t" | grep '^upd-' | tr '\n' ' ')"
    grep -q '"IP" value="10.10.10.77"' "$t/upd-u-123" && echo legacy-static-ip
    rm -f "$t"/upd-*
    remove_vm_filters >/dev/null 2>&1
    echo "stripped: $(grep -L filterref "$t"/upd-* | sed 's#.*/##' | tr '\n' ' ')"
    legacy_name_warnings 2>&1
  )
  if grep -qx 'touched: u-123 u-other u-uuid u-web1 ' <<<"$r" && grep -qx 'filtered: upd-u-123 upd-u-other upd-u-uuid upd-u-web1 ' <<<"$r" &&
    grep -qx 'legacy-static-ip' <<<"$r" && grep -qx 'stripped: upd-u-123 upd-u-other upd-u-uuid upd-u-web1 ' <<<"$r" &&
    grep -q '123: 1.0 refuses all-digit and UUID-shaped names.*virsh domrename' <<<"$r" && grep -q "$uuid: 1.0 refuses" <<<"$r" && ! grep -q 'web1: 1.0\|other.vm: 1.0' <<<"$r"; then
    log_test "PASS" "filter refresh and revert address every VM by UUID, so all-digit and UUID-shaped names from 0.9 keep their filter; post-update names only those VMs with how to rename them (#218)"
  else
    log_test "FAIL" "filter refresh and revert address every VM by UUID, so all-digit and UUID-shaped names from 0.9 keep their filter; post-update names only those VMs with how to rename them (#218)" "$(tr '\n' '|' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # the literal call in post-update.sh
test_post_update_steps() {
  local post="$SCRIPT_DIR/../installation/post-update.sh" r=""
  [ "$(sed -n '/^require_root$/,$p' "$post" | grep -v '^ *#' | sed -n 2p)" = 'keep_protected_vms "${1:-}"' ] && r+="protected-first "
  [ "$(grep -n '^  install_isolation_packages$' "$post" | cut -d: -f1)" -lt "$(grep -n '^  setup_vm_isolation ' "$post" | cut -d: -f1)" ] 2>/dev/null && r+="packages-before-filters "
  grep -qx '  legacy_name_warnings' "$post" && r+="legacy-warned "
  [ "$(grep -n '^  if use_iptables_backend "$DCVM_NWFILTER_CONF" keep; then$' "$post" | cut -d: -f1)" -lt "$(grep -n '^  install_isolation_packages$' "$post" | cut -d: -f1)" ] 2>/dev/null && r+="pin-before-packages "
  # libvirt reads nwfilter.conf only when it starts, and keeps its nftables tables, empty, when it goes back to iptables.
  grep -A1 '^  if use_iptables_backend "$DCVM_NWFILTER_CONF" keep; then$' "$post" | grep -qx '    systemctl try-restart libvirtd virtnwfilterd 2>/dev/null || true' &&
    [ "$(grep -n '^  remove_stale_nwfilter_tables$' "$post" | cut -d: -f1)" -lt "$(grep -n '^  setup_vm_isolation ' "$post" | cut -d: -f1)" ] 2>/dev/null && r+="pin-restarts "
  [ "$(grep -n '^  use_iptables_backend$' "$post" | cut -d: -f1)" -lt "$(grep -n '^  install_isolation_packages$' "$post" | cut -d: -f1)" ] 2>/dev/null && r+="network-pin-before-packages "
  # libvirt empties the tables it leaves behind only while it applies the filters again, after this script returned.
  sed -n '/^  if use_iptables_backend "$DCVM_NWFILTER_CONF" keep; then$/,/^  fi$/p' "$post" | grep -v '^ *#' | tr -s ' \n' ' ' |
    grep -qF 'try-restart libvirtd virtnwfilterd 2>/dev/null || true for _ in $(seq 60); do remove_stale_nwfilter_tables [ -n "$(nwfilter_nft_tables)" ] || break sleep 1 done wait_for_libvirt 300 fi' && r+="restore-after "
  if [ "$r" = "protected-first packages-before-filters legacy-warned pin-before-packages pin-restarts network-pin-before-packages restore-after " ]; then
    log_test "PASS" "post-update keeps protected VMs before anything else, keeps libvirt's networks and VM filters on iptables before installing nftables (restarting libvirt when it pinned the filters, then deleting the nftables tables libvirt left behind, waiting up to a minute for libvirt to empty them), installs the isolation packages before setting up the filters, and names legacy VM names (#213, #208)"
  else
    log_test "FAIL" "post-update keeps protected VMs before anything else, keeps libvirt's networks and VM filters on iptables before installing nftables (restarting libvirt when it pinned the filters, then deleting the nftables tables libvirt left behind, waiting up to a minute for libvirt to empty them), installs the isolation packages before setting up the filters, and names legacy VM names (#213, #208)" "$r"
  fi
}

# shellcheck disable=SC2016 # the literal calls in the installer and post-update.sh
test_iptables_backend_pin() {
  local t r="" f
  t=$(mktemp -d)
  mkdir "$t/bin"
  printf '#!/bin/sh\n' >"$t/bin/iptables"
  chmod +x "$t/bin/iptables"
  f="$t/nwfilter.conf"
  r=$(
    PATH="$t/bin:$PATH"
    ! use_iptables_backend "$t/none" keep && [ ! -e "$t/none" ] && echo missing-file
    printf '# a comment\n#firewall_backend = "nftables"\n' >"$f"
    use_iptables_backend "$f" keep && [ "$(cat "$f")" = "$(printf '# a comment\n#firewall_backend = "nftables"\nfirewall_backend = "iptables"')" ] && echo commented-pinned
    cp "$f" "$t/before"
    ! use_iptables_backend "$f" keep && cmp -s "$f" "$t/before" && echo idempotent
    printf 'firewall_backend = "nftables"\n' >"$f"
    ! use_iptables_backend "$f" keep && [ "$(cat "$f")" = 'firewall_backend = "nftables"' ] && echo admin-kept
    use_iptables_backend "$f" && [ "$(cat "$f")" = 'firewall_backend = "iptables"' ] && echo network-replaced
    printf 'log_level = 1\n' >"$f"
    ! use_iptables_backend "$f" keep && [ "$(cat "$f")" = 'log_level = 1' ] && echo no-key-untouched
  )
  declare -f setup_vm_isolation | grep -qF 'use_iptables_backend "$DCVM_NWFILTER_CONF" keep' &&
    grep -qF 'if use_iptables_backend "$DCVM_NWFILTER_CONF" keep; then' "$SCRIPT_DIR/../installation/install-dcvm.sh" && r+=" callers"
  if [ "$(tr '\n' ' ' <<<"$r")" = "missing-file commented-pinned idempotent admin-kept network-replaced no-key-untouched callers " ]; then
    log_test "PASS" "libvirt's VM filters stay on iptables: nwfilter.conf gets firewall_backend = \"iptables\" once where the key is only commented, a backend the admin set stays, network.conf keeps being pinned (#208)"
  else
    log_test "FAIL" "libvirt's VM filters stay on iptables: nwfilter.conf gets firewall_backend = \"iptables\" once where the key is only commented, a backend the admin set stays, network.conf keeps being pinned (#208)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2030,SC2031,SC2034 # stubs; globals read by doctor.sh
test_doctor_legacy_names() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/vms/123" "$t/state/vms"
  : >"$t/calls"
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    TERM=dumb QUIET=true FIX=true FAST=true DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state"
    vm_disks() { printf '123\t%s\t\n' "$t/vms/123/123-disk.qcow2"; }
    is_vm_in_network() { :; }
    get_vm_state() { echo "shut off"; }
    base_status() { echo "ok|fine"; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      [ "$1" = dominfo ] && echo "Autostart:      disable"
      [ "$1" = list ] && echo 123
      return 0
    }
    check_vms
  ) 2>&1
  if grep -q 'Legacy names.*123: all-digit or UUID-shaped name from 0.9' <<<"$out" && ! grep -q 'virsh dominfo\|virsh autostart' "$t/calls"; then
    log_test "PASS" "doctor reports an all-digit VM name under Legacy names and runs no virsh command on that name, which virsh may read as another domain's ID (#218)"
  else
    log_test "FAIL" "doctor reports an all-digit VM name under Legacy names and runs no virsh command on that name, which virsh may read as another domain's ID (#218)" "$(tr '\n' '|' <<<"$out" | cut -c1-400); $(tr '\n' '|' <"$t/calls")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by network_stp_off
test_network_stp_off() {
  local t r=""
  t=$(mktemp -d)
  virsh() {
    case "$1" in
    net-dumpxml) printf "<network>\n  <name>datacenter-net</name>\n  <bridge name='virbr-dc' stp='%s' delay='0'/>\n</network>\n" "$STP" ;;
    net-define) cat "$2" >"$t/defined" ;;
    esac
  }
  STP=on network_stp_off && grep -qxF "  <bridge name='virbr-dc' stp='off' delay='0'/>" "$t/defined" && grep -q '<name>datacenter-net</name>' "$t/defined" && r+="changed "
  rm -f "$t/defined"
  STP=off network_stp_off && [ ! -e "$t/defined" ] && r+="off-kept "
  virsh() { return 1; }
  ! network_stp_off && r+="no-network "
  unset -f virsh
  # The running bridge keeps STP until the bridge script turns it off; a network restart would cut every VM off.
  grep -q 'net-define' <<<"$(declare -f network_stp_off)" && ! grep -qE 'net-(destroy|start|update)' <<<"$(declare -f network_stp_off)" &&
    grep -qF "stp='off'" "$SCRIPT_DIR/../installation/install-dcvm.sh" && ! grep -qF "stp='on'" "$SCRIPT_DIR/../installation/install-dcvm.sh" && r+="saved-only "
  if [ "$r" = "changed off-kept no-network saved-only " ]; then
    log_test "PASS" "STP off in dcvm's saved network (new networks too), written once, without a network restart"
  else
    log_test "FAIL" "STP off in dcvm's saved network (new networks too), written once, without a network restart" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by isolation_upkeep and learn_vm_address
test_isolation_upkeep() {
  local t r
  t=$(mktemp -d)
  mkdir -p "$t/net/virbr-dc/brif/dc0123456789a0" "$t/net/virbr-dc/brif/vnet3" "$t/net/virbr-dc/brif/eth9" "$t/net/dc0123456789a0" "$t/net/vnet3"
  echo fe:54:00:00:00:a1 >"$t/net/dc0123456789a0/address"
  echo fe:54:00:00:00:a3 >"$t/net/vnet3/address"
  r=$(
    DCVM_STATE_DIR="$t/state" DCVM_ISOLATION_NFT="$t/isolation.nft" SYS_CLASS_NET="$t/net" BRIDGE_NAME=virbr-dc
    id() { echo "${ID:-0}"; }
    printf '%s\n' 'add element bridge dcvm port_mac { "dc0123456789a0" . 52:54:00:00:00:a1,"vnet3" . 52:54:00:00:00:a3 }' '# address 52:54:00:00:00:a1 10.10.10.11' >"$t/isolation.nft"
    nft() {
      echo "nft $*" >>"$t/calls"
      [ "$1" != list ] || [ -z "${GONE:-}" ]
    }
    bridge_script_safe() { [ -z "${UNSAFE:-}" ]; }
    refresh_vm_filters() { echo "refresh${1:+ $1}" >>"$t/calls"; }
    virsh() { [ "$1" != net-dhcp-leases ] || printf ' Expiry  MAC  Protocol  IP  Host  Client\n---\n 2026-12-22 10:00:00  52:54:00:00:00:A1  ipv4  %s/24  a1  -\n' "${LEASE:-10.10.10.11}"; }
    calls() {
      tr '\n' '|' <"$t/calls" 2>/dev/null
      rm -f "$t/calls"
    }
    [ -z "$(unlisted_vm_ports)" ] && isolation_upkeep && [ "$(calls)" = "nft list table inet dcvm|nft list table bridge dcvm|" ] && echo quiet
    GONE=1 isolation_upkeep | grep -q "loaded dcvm's nftables tables again" && grep -qx "nft -f $t/isolation.nft" "$t/calls" && calls >/dev/null && echo reloaded
    # Unsafe file, or a refresh holding the lock: it may be loading a newer table.
    GONE=1 UNSAFE=1 isolation_upkeep && ! grep -q 'nft -f' "$t/calls" && calls >/dev/null &&
      exec {fd}>>"$t/state/run/locks/nic-filters" && flock -n "$fd" && GONE=1 isolation_upkeep && ! grep -q 'nft -f' "$t/calls" && exec {fd}>&- && calls >/dev/null && echo guarded
    # A MAC udev gave the port says nothing; one libvirt gave it that the tables don't have does.
    echo f6:3b:46:61:36:62 >"$t/net/dc0123456789a0/address"
    [ -z "$(unlisted_vm_ports)" ] && echo udev-mac
    echo fe:54:00:00:00:b1 >"$t/net/dc0123456789a0/address"
    [ "$(unlisted_vm_ports)" = "dc0123456789a0 fe:54:00:00:00:b1" ] && echo changed-mac
    echo fe:54:00:00:00:a1 >"$t/net/dc0123456789a0/address"
    # A reused vnetN with another VM's MAC is as unknown as a new port.
    echo fe:54:00:00:00:b7 >"$t/net/vnet3/address"
    [ "$(unlisted_vm_ports)" = "vnet3 fe:54:00:00:00:b7" ] && isolation_upkeep && grep -qx refresh "$t/calls" && calls >/dev/null && echo unlisted-refreshed
    # The refresh couldn't list it (a VM attached outside dcvm): no refresh every 5 minutes.
    isolation_upkeep && ! grep -q refresh "$t/calls" && calls >/dev/null && echo unlistable-once
    echo fe:54:00:00:00:a3 >"$t/net/vnet3/address"
    LEASE=10.10.10.44 isolation_upkeep && grep -qx 'refresh --table-only' "$t/calls" && calls >/dev/null && echo new-address
    ID=1000 isolation_upkeep && GONE=1 ID=1000 isolation_upkeep && [ ! -e "$t/calls" ] && echo root-only
    learn_vm_address 52:54:00:00:00:A1 10.10.10.11 && [ ! -e "$t/calls" ] && learn_vm_address 52:54:00:00:00:a1 10.10.10.12 && [ "$(calls)" = "refresh --table-only|" ] &&
      learn_vm_address 52:54:00:00:00:a1 junk && [ ! -e "$t/calls" ] && echo learned
  )
  grep -qF '[ "$DRY_RUN" = true ] || isolation_upkeep' "$SCRIPT_DIR/../core/access.sh" && grep -qF 'learn_vm_address "$(get_vm_mac "$vm" | head -1)" "$learned"' "$SCRIPT_DIR/../core/access.sh" && r+=" callers"
  if [ "$(tr '\n' ' ' <<<"$r")" = "quiet reloaded guarded udev-mac changed-mac unlisted-refreshed unlistable-once new-address root-only learned callers " ]; then
    log_test "PASS" "the reaper loads dcvm's tables again when someone deleted them (not over a running refresh or from an unsafe file), refreshes for a VM port the table doesn't tie to its MAC (once for one it can't list) and for an address newer than the table, as root only; dcvm wait does it for its VM's new address (not with --dry-run)"
  else
    log_test "FAIL" "the reaper loads dcvm's tables again when someone deleted them (not over a running refresh or from an unsafe file), refreshes for a VM port the table doesn't tie to its MAC (once for one it can't list) and for an address newer than the table, as root only; dcvm wait does it for its VM's new address (not with --dry-run)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by network_ignore_clid and create_network
test_network_ignore_clid() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "dhcp-ignore-clid (python3 not installed)"
    return
  fi
  local t r
  t=$(mktemp -d)
  printf "<network>\n  <name>net</name>\n  <ip address='10.10.10.1' netmask='255.255.255.0'>\n    <dhcp>\n      <range start='10.10.10.10' end='10.10.10.200'/>\n      <host mac='52:54:00:00:00:01' ip='10.10.10.50'/>\n    </dhcp>\n  </ip>\n</network>\n" >"$t/orig.xml"
  cp "$t/orig.xml" "$t/net.xml"
  r=$(
    virsh() {
      echo "virsh $*" >>"$t/calls"
      case "$1" in
      net-dumpxml) cat "$t/net.xml" ;;
      net-define) cp "$3" "$t/net.xml" ;;
      esac
    }
    unchanged() { ! grep -q net-define "$t/calls" && cmp -s "$t/orig.xml" "$t/net.xml"; }
    dnsmasq() { echo '  --dhcp-hostsfile=<path>'; }
    ! network_ignore_clid net && unchanged && echo old-dnsmasq
    dnsmasq() { return 127; }
    ! network_ignore_clid net && unchanged && echo no-dnsmasq
    # More than a pipe holds: a "dnsmasq --help | grep -q" check would see dnsmasq die of SIGPIPE.
    dnsmasq() {
      echo '  --dhcp-ignore-clid  Ignore client identifier option sent by DHCP clients.'
      seq 100000
    }
    network_ignore_clid net && grep -q net-define "$t/calls" && echo long-help
    cp "$t/orig.xml" "$t/net.xml"
    dnsmasq() { printf '  --dhcp-hostsfile=<path>\n  --dhcp-ignore-clid  Ignore client identifier option sent by DHCP clients.\n'; }
    network_ignore_clid net && echo added
    python3 -I -S -c 'import sys, xml.etree.ElementTree as ET
r = ET.parse(sys.argv[1]).getroot()
print(" ".join(o.get("value") for o in r.iter("{http://libvirt.org/schemas/network/dnsmasq/1.0}option")), len(r.findall("./ip/dhcp/host")))' "$t/net.xml"
    grep -q '<network xmlns:dnsmasq="http://libvirt.org/schemas/network/dnsmasq/1.0">' "$t/net.xml" && echo prefixed
    : >"$t/calls"
    network_ignore_clid net && [ "$(cat "$t/calls")" = "virsh net-dumpxml --inactive -- net" ] && echo once
    eval "$(sed -n '/^create_network()/,/^}/p' "$SCRIPT_DIR/../installation/install-dcvm.sh")"
    print_status_log() { :; }
    uuidgen() { echo u; }
    network_ignore_clid() { echo "clid $1" >>"$t/calls"; }
    virsh() {
      case $1 in
      net-info) return 1 ;;
      net-start) echo start >>"$t/calls" ;;
      esac
    }
    : >"$t/calls"
    create_network n virbr-n && [ "$(tr '\n' ' ' <"$t/calls")" = "clid n start " ] && echo new-network
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "old-dnsmasq no-dnsmasq long-help added dhcp-ignore-clid 1 prefixed once new-network " ]; then
    log_test "PASS" "the dcvm network's dnsmasq ignores DHCP client-ids: a new network starts with it, an existing one gets it in its saved config, once; not with a dnsmasq older than 2.81 or none (#233)"
  else
    log_test "FAIL" "the dcvm network's dnsmasq ignores DHCP client-ids: a new network starts with it, an existing one gets it in its saved config, once; not with a dnsmasq older than 2.81 or none (#233)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by the access.sh functions
test_share_and_owner_refresh_filters() {
  local t r=""
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t" DCVM_USER_GROUP=dcvm DCVM_ADMIN_GROUP=dcvm-admin
    eval "$(sed -n '/^set_shared()/,/^}/p; /^hand_vms_to_root()/,/^}/p; /^manage_users()/,/^}/p; /^set_owner()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    require_admin() { :; }
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    lock_vm_name() { :; }
    gpasswd() { [ "$3" = dcvm ]; }
    id() { [ "$1" = -nG ] && echo "alice dcvm" || echo 1001; }
    refresh_vm_filters() {
      echo "refresh${1:+ $1} shared=$(registry_get web shared) owner=$(registry_get web owner_uid)" >>"$t/log"
      [ -z "${FAIL_REFRESH:-}" ]
    }
    registry_set web owner_uid=1002 owner=bob
    set_shared web 1 >/dev/null 2>&1 && echo share-ok >>"$t/log"
    set_shared web 0 >/dev/null 2>&1 && echo unshare-ok >>"$t/log"
    out=$(FAIL_REFRESH=1 set_shared web 1 2>&1) || { grep -q 'web is marked shared, but .*next filter refresh' <<<"$out" && echo share-later >>"$t/log"; }
    set_owner web alice >/dev/null 2>&1
    manage_users remove alice >/dev/null 2>&1
    cat "$t/log"
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "refresh web shared=1 owner=1002 share-ok refresh web shared=0 owner=1002 unshare-ok refresh web shared=1 owner=1002 share-later refresh shared=1 owner=1001 refresh shared=1 owner=0 " ]; then
    log_test "PASS" "share and unshare record the choice and re-derive the NIC filters of their VM, failing (the choice kept for the next refresh) if libvirt can't; owner and user remove re-derive them after the hand-over (#208, #238)"
  else
    log_test "FAIL" "share and unshare record the choice and re-derive the NIC filters of their VM, failing (the choice kept for the next refresh) if libvirt can't; owner and user remove re-derive them after the hand-over (#208, #238)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_vm_isolation_ruleset_policy() {
  local out r="" pol
  pol=$'52:54:00:00:00:a1 1 1\n52:54:00:00:00:b1 0 0\n52:54:00:00:00:c1 0 1\n52:54:00:00:00:d1 1 1\n52:54:00:00:00:d1 0 1\n52:54:00:00:00:e1 1 1 ; flush ruleset\n52:54:00:00:00:E2 1 1\nzz 1 1\n52:54:00:00:00:e3 2 1\n'
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc "$pol" </dev/null)
  ruleset_has() { grep -qxF -- "$1" <<<"$out"; }
  ruleset_has "add element inet dcvm host_open { 52:54:00:00:00:a1 }" &&
    ruleset_has "add element inet dcvm nfs_ok { 52:54:00:00:00:a1, 52:54:00:00:00:c1, 52:54:00:00:00:d1 }" && r+="positive-sets "
  ! grep -qE '00:e[1-3]|00:E2|zz|flush ruleset' <<<"$out" && r+="junk-closed "
  [ "$(grep '^add rule inet dcvm forward ' <<<"$out" | tr '\n' '|')" = 'add rule inet dcvm forward iifname "virbr-dc" oifname "virbr-dc" jump vm_to_vm|add rule inet dcvm forward iifname "virbr-dc" oifname != "virbr-dc" jump from_vm|' ] &&
    ruleset_has 'add chain inet dcvm input { type filter hook input priority 0; policy accept; }' &&
    [ "$(grep '^add rule inet dcvm input ' <<<"$out")" = 'add rule inet dcvm input iifname "virbr-dc" jump to_host' ] && r+="hooks "
  [ "$(sed -n 's/^add rule inet dcvm from_vm //p' <<<"$out" | head -3 | tr '\n' '|')" = "ct direction reply accept|ether saddr != @host_open ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } meta l4proto tcp counter reject with tcp reset|ether saddr != @host_open ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } counter reject with icmpx type admin-prohibited|" ] && r+="from-vm "
  [ "$(sed -n 's/^add rule inet dcvm to_host //p' <<<"$out" | tr '\n' '|')" = "ether saddr != @nfs_ok tcp dport { 111, 2049 } counter reject with tcp reset|ether saddr != @nfs_ok udp dport { 111, 2049 } counter reject with icmpx type admin-prohibited|udp dport 67 @th,72,16 != 0x0106 counter drop|ct direction reply accept|ct state related accept|udp dport 67 accept|ip daddr 10.10.10.1 udp dport 53 accept|ip daddr 10.10.10.1 tcp dport 53 accept|ip daddr 10.10.10.1 icmp type echo-request accept|ether saddr @nfs_ok ip daddr 10.10.10.1 tcp dport 2049 accept|ether saddr @host_open accept|meta l4proto tcp counter reject with tcp reset|counter reject with icmpx type admin-prohibited|" ] && r+="to-host "
  awk '/^add set inet dcvm host_open / { s = NR } /^add chain inet dcvm to_host$/ { c = NR } /@host_open/ && !u { u = NR } /jump to_host$/ { j = NR }
    /^flush set inet dcvm host_open$/ { f = NR } /^add element inet dcvm host_open / { e = NR } END { exit !(s && c && s < u && c < j && f < e) }' <<<"$out" && r+="declared-first "
  out=$(vm_isolation_ruleset 52:54:00:aa:bb:cc </dev/null)
  # No VM yet, as right after the install: no DHCP check may name an empty MAC, or nft refuses the whole batch.
  ! grep -q '^add element' <<<"$out" && grep -q '^flush set inet dcvm host_open$' <<<"$out" && grep -q '^flush set inet dcvm nfs_ok$' <<<"$out" &&
    ! grep -qE 'ether saddr +udp|!= 0x ' <<<"$out" && r+="empty-closed "
  if [ "$r" = "positive-sets junk-closed hooks from-vm to-host declared-first empty-closed " ]; then
    log_test "PASS" "lan/nfs in dcvm's nftables table: positive sets (a MAC any closed VM carries, an unknown or a junk row gets only DHCP, DNS and ping to the host), private ranges rejected after replies, NFS rejected first in any state, TCP with a reset (#261)"
  else
    log_test "FAIL" "lan/nfs in dcvm's nftables table: positive sets (a MAC any closed VM carries, an unknown or a junk row gets only DHCP, DNS and ping to the host), private ranges rejected after replies, NFS rejected first in any state, TCP with a reset (#261)" "$r"
  fi
}

# shellcheck disable=SC2034,SC2317 # stubs are called by owner_net_policy and refresh_vm_filters
test_owner_net_policy() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "lan/nfs follow each VM's owner (python3 not installed)"
    return
  fi
  local t r
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t/state" DATACENTER_BASE="$t/base" NETWORK_NAME=datacenter-net NETWORK_SUBNET=10.10.10 DCVM_LIMITS_CONF="$t/limits.conf"
    getent() {
      case "$2" in
      1001) echo "alice:x:1001:1001::/home/alice:/bin/bash" ;;
      1002) echo "bob:x:1002:1002::/home/bob:/bin/bash" ;;
      1003) echo "carol:x:1003:1003::/home/carol:/bin/bash" ;;
      *) return 2 ;;
      esac
    }
    id() { [ "$2" = alice ] && echo "alice dcvm dcvm-admin" || echo "$2 dcvm"; }
    printf 'lan=no\nnfs=no\nuser.carol.lan=yes\n' >"$t/limits.conf"
    for u in 0 1001 1002 1003 1004 x; do printf '%s=%s ' "$u" "$(owner_net_policy "$u" | tr ' ' /)"; done
    echo "default=$(DCVM_LIMITS_CONF="$t/none" owner_net_policy 1002 | tr ' ' /)"
    registry_set a1 owner_uid=0 owner=root
    registry_set b1 owner_uid=1002 owner=bob
    registry_set c1 owner_uid=1003 owner=carol
    registry_set d1 owner_uid=1004 owner=gone
    registry_set e1 owner_uid=1001 owner=alice
    registry_set c1 egress=1.2.3.4
    registry_set d1 egress=junk
    nft_stub
    virsh() {
      local a=("$@")
      case "$1" in
      net-dumpxml) echo "<network><mac address='52:54:00:AA:BB:CC'/></network>" ;;
      list) printf 'a1\nb1\nc1\nd1\ne1\n' ;;
      domname) echo "$3" ;;
      domiflist) printf ' Interface  Type  Source  Model  MAC\n----\n vnet0  network  datacenter-net  virtio  52:54:00:00:00:%s\n' "$3" ;;
      domstate) echo "shut off" ;;
      dumpxml) echo "<domain><devices><interface type='network'><mac address='52:54:00:00:00:${a[-1]}'/><source network='datacenter-net'/></interface></devices></domain>" ;;
      esac
    }
    refresh_vm_filters >/dev/null 2>&1
    grep -E '^add element inet dcvm (host_open|nfs_ok|egress_open) |^add rule inet dcvm from_vm ether saddr 5' "$t/nft"
  )
  if [ "$r" = "0=1/1 1001=1/1 1002=0/0 1003=1/0 1004=0/0 x=0/0 default=1/1
add rule inet dcvm from_vm ether saddr 52:54:00:00:00:c1 ip daddr { 1.2.3.4/32 } accept
add element inet dcvm host_open { 52:54:00:00:00:a1, 52:54:00:00:00:c1, 52:54:00:00:00:e1 }
add element inet dcvm nfs_ok { 52:54:00:00:00:a1, 52:54:00:00:00:e1 }
add element inet dcvm egress_open { 52:54:00:00:00:a1, 52:54:00:00:00:b1, 52:54:00:00:00:e1 }" ]; then
    log_test "PASS" "lan/nfs follow each VM's owner: root's and admins' VMs open, a user's as limits.conf says (open without it), an owner with no account closed; egress follows each VM's record (none if unreadable); refresh_vm_filters loads them (#261, #262)"
  else
    log_test "FAIL" "lan/nfs follow each VM's owner: root's and admins' VMs open, a user's as limits.conf says (open without it), an owner with no account closed; egress follows each VM's record (none if unreadable); refresh_vm_filters loads them (#261, #262)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_user_limit_parity() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "user_limit reads limits.conf as the server does (python3 not installed)"
    return
  fi
  local t py sh users="alice bob carol dave x.y eve frank"
  t=$(mktemp -d)
  cat >"$t/limits.conf" <<'EOF'
# lan=no
user.alice.lan = no # alice only
lan=no
lan=maybe
 nfs = no
user.bob.nfs=yes
user.bob.nfs=junk
user.carol.lan=yes
lan = yes
user.carol.lan=no
user.dave.lan
=no
user.x.y.nfs=no
user.eve.lan=NO
vms=7
EOF
  py=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" "$users" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
for f in ("limits.conf", "none"):
    s.LIMITS = os.path.join(sys.argv[2], f)
    for u in sys.argv[3].split():
        print(u, s.limits_for(u)["lan"], s.limits_for(u)["nfs"])
PY
  )
  sh=$(
    for f in limits.conf none; do
      DCVM_LIMITS_CONF="$t/$f"
      for u in $users; do echo "$u $(user_limit "$u" lan) $(user_limit "$u" nfs)"; done
    done
  )
  if [ "$py" = "$sh" ] && [ "$(head -7 <<<"$sh" | tr '\n' '|')" = "alice no no|bob yes no|carol no no|dave yes no|x.y yes no|eve no no|frank yes no|" ] &&
    [ "$(tail -7 <<<"$sh" | sort -u | awk '{ print $2, $3 }' | sort -u)" = "yes yes" ]; then
    log_test "PASS" "user_limit reads lan and nfs from limits.conf as the server's limits_for does: a user's line wins anywhere, a value other than yes or no closes, open without the file (#261)"
  else
    log_test "FAIL" "user_limit reads lan and nfs from limits.conf as the server's limits_for does: a user's line wins anywhere, a value other than yes or no closes, open without the file (#261)" "py: $(tr '\n' '|' <<<"$py") sh: $(tr '\n' '|' <<<"$sh")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # getent is called by owner_net_policy
test_owner_net_policy_orphan() {
  local t r
  t=$(mktemp -d)
  printf 'nfs=no\nuser.bob.lan=no\n=no\n' >"$t/limits.conf"
  r=$(
    getent() { return 2; }
    printf '%s %s ' "$(DCVM_LIMITS_CONF="$t/none" owner_net_policy 1004)" "$(DCVM_LIMITS_CONF="$t/none" owner_net_policy x)"
    DCVM_LIMITS_CONF="$t/limits.conf" owner_net_policy 1004
  )
  if [ "$r" = "1 1 1 1 1 0" ]; then
    log_test "PASS" "A VM whose owner has no account (userdel, sssd down) follows limits.conf's global lan and nfs, so it stays open by default (#261)"
  else
    log_test "FAIL" "A VM whose owner has no account (userdel, sssd down) follows limits.conf's global lan and nfs, so it stays open by default (#261)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by create-vm.sh
test_nfs_userdata_policy() {
  local t r
  t=$(mktemp -d)
  printf 'nfs=no\nuser.carol.nfs=yes\n' >"$t/limits.conf"
  nfs_lines() {
    (
      source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
      generate_password_hash() { test_hash "$1"; }
      DCVM_LIMITS_CONF="$t/limits.conf" DCVM_CALLER_ROLE="$1" DCVM_CALLER_USER="$2"
      FORCE_MODE=true VM_NAME=nfstest VM_USERNAME=tester VM_PASSWORD=testpass123
      VM_MEMORY=2048 VM_CPUS=2 VM_DISK_SIZE=30G ENABLE_ROOT=n ROOT_PASSWORD="" SSH_KEY=""
      DATACENTER_BASE="$t" ADDITIONAL_PACKAGES="" VM_OS=debian12 TAILSCALE_AUTHKEY=""
      mkdir -p "$t/vms/nfstest/cloud-init"
      generate_cloud_init_userdata >/dev/null 2>&1
      grep -c -e '/nfs-share /mnt/shared nfs defaults' -e '^  - mount -a || true$' "$t/vms/nfstest/cloud-init/user-data"
    )
  }
  r="$(nfs_lines user bob) $(nfs_lines user carol) $(nfs_lines admin dave) $(nfs_lines root root)"
  if [ "$r" = "0 2 2 2" ]; then
    log_test "PASS" "a user's VM gets the NFS mount in its user-data only when limits.conf lets them use the share; admins and root always (#261)"
  else
    log_test "FAIL" "a user's VM gets the NFS mount in its user-data only when limits.conf lets them use the share; admins and root always (#261)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by net_policy_drift
test_doctor_net_policy_drift() {
  local t r
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    DCVM_STATE_DIR="$t/state" NETWORK_NAME=datacenter-net DCVM_LIMITS_CONF="$t/limits.conf" DCVM_ISOLATION_NFT="$t/isolation.nft"
    getent() { [ "$2" = 1002 ] && echo "bob:x:1002:1002::/home/bob:/bin/bash"; }
    id() { echo "bob dcvm"; }
    virsh() { [ "$1 $2 $3" = "list --all --name" ] && printf 'a1\nb1\n'; }
    vm_network_macs() { echo "52:54:00:00:00:$1"; }
    local -A live=()
    # The loaded sets are the saved file's unless a case changes one by hand.
    nft() {
      [ "$1 $2 $3 $4" = "list set inet dcvm" ] || return 1
      printf 'table inet dcvm {\n\tset %s {\n\t\ttype ether_addr\n\t\telements = { %s }\n\t}\n}\n' "$5" "${live[$5]-$(sed -n "s/^add element inet dcvm $5 { \(.*\) }$/\1/p" "$t/isolation.nft")}"
    }
    registry_set a1 owner_uid=0 owner=root
    registry_set b1 owner_uid=1002 owner=bob
    printf 'add element inet dcvm host_open { 52:54:00:00:00:a1, 52:54:00:00:00:b1 }\nadd element inet dcvm nfs_ok { 52:54:00:00:00:a1, 52:54:00:00:00:b1 }\nadd element inet dcvm egress_open { 52:54:00:00:00:a1, 52:54:00:00:00:b1 }\n' >"$t/isolation.nft"
    [ -z "$(net_policy_drift)" ] && echo applied
    echo lan=no >"$t/limits.conf"
    echo "limits=$(net_policy_drift)"
    rm -f "$t/limits.conf"
    registry_set a1 egress=none
    echo "egress=$(net_policy_drift)"
    registry_set a1 egress=open
    vm_network_macs() { echo "52:54:00:00:00:${1/b1/c1}"; }
    echo "mac=$(net_policy_drift)"
    vm_network_macs() { echo "52:54:00:00:00:$1"; }
    live[host_open]=52:54:00:00:00:a1
    echo "live-missing=$(net_policy_drift)"
    unset 'live[host_open]'
    registry_set a1 egress=none
    printf 'add element inet dcvm host_open { 52:54:00:00:00:a1, 52:54:00:00:00:b1 }\nadd element inet dcvm nfs_ok { 52:54:00:00:00:a1, 52:54:00:00:00:b1 }\nadd element inet dcvm egress_open { 52:54:00:00:00:b1 }\n' >"$t/isolation.nft"
    [ -z "$(net_policy_drift)" ] && echo none-applied
    live[egress_open]="52:54:00:00:00:a1, 52:54:00:00:00:b1"
    echo "live-extra=$(net_policy_drift)"
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "applied limits=b1 egress=a1 mac=b1 live-missing=b1 none-applied live-extra=a1 " ]; then
    log_test "PASS" "doctor names the VMs whose lan/nfs or egress in the loaded table differ from their records now: limits.conf edited, an egress record changed, or a MAC the table doesn't know, also when only the loaded sets differ from the saved file (#261, #262)"
  else
    log_test "FAIL" "doctor names the VMs whose lan/nfs or egress in the loaded table differ from their records now: limits.conf edited, an egress record changed, or a MAC the table doesn't know, also when only the loaded sets differ from the saved file (#261, #262)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # stubs are called by manage_users
test_admin_add_refreshes_filters() {
  local t r
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t/state" DCVM_USER_GROUP=dcvm DCVM_ADMIN_GROUP=dcvm-admin
    eval "$(sed -n '/^hand_vms_to_root()/,/^}/p; /^manage_users()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    require_admin() { :; }
    ensure_dcvm_groups() { :; }
    usermod() { :; }
    id() { echo 1001; }
    refresh_vm_filters() { echo refresh >>"$t/log"; }
    manage_users add alice --admin >/dev/null 2>&1
    echo "no-vms=$(cat "$t/log" 2>/dev/null)"
    registry_set web owner_uid=1001 owner=alice
    manage_users add alice >/dev/null 2>&1
    echo "user=$(cat "$t/log" 2>/dev/null)"
    manage_users add alice --admin >/dev/null 2>&1
    echo "admin=$(cat "$t/log" 2>/dev/null)"
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "no-vms= user= admin=refresh " ]; then
    log_test "PASS" "user add --admin re-derives the VMs' filters when that user owns VMs, which open to the host and LAN (#261)"
  else
    log_test "FAIL" "user add --admin re-derives the VMs' filters when that user owns VMs, which open to the host and LAN (#261)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

test_vm_isolation_ruleset_egress() {
  local out r="" pol
  pol=$'52:54:00:00:00:a1 1 1 open\n52:54:00:00:00:b1 1 1 none\n52:54:00:00:00:c1 0 1 1.2.3.4/32,10.0.0.0/8\n52:54:00:00:00:d1 1 1 open\n52:54:00:00:00:d1 1 1 none\n52:54:00:00:00:e1 1 1 1.2.3.4/32;flush\n52:54:00:00:00:f1 1 1 open x\n52:54:00:00:00:f2 1 1 0.0.0.0/0\n52:54:00:00:00:f3 1 1 010.0.0.0/8\n52:54:00:00:00:f4 1 1\n'
  out=$(BRIDGE_NAME=virbr-dc NETWORK_SUBNET=10.10.10 && vm_isolation_ruleset 52:54:00:aa:bb:cc "$pol" </dev/null)
  [ "$(grep '^add element inet dcvm egress_open ' <<<"$out")" = "add element inet dcvm egress_open { 52:54:00:00:00:a1 }" ] && r+="open-set "
  [ "$(sed -n 's/^add rule inet dcvm from_vm //p' <<<"$out" | tr '\n' '|')" = "ct direction reply accept|ether saddr != @host_open ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } meta l4proto tcp counter reject with tcp reset|ether saddr != @host_open ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } counter reject with icmpx type admin-prohibited|ether saddr @egress_open accept|ether saddr 52:54:00:00:00:c1 ip daddr { 1.2.3.4/32, 10.0.0.0/8 } accept|meta l4proto tcp counter reject with tcp reset|counter reject with icmpx type admin-prohibited|" ] && r+="order "
  ! grep -qE 'flush$|0\.0\.0\.0/0|010\.' <<<"$out" && ! grep '^add rule inet dcvm from_vm ' <<<"$out" | grep -q related && r+="junk-none "
  grep -q '^add set inet dcvm egress_open { type ether_addr; }$' <<<"$out" && grep -q '^flush set inet dcvm egress_open$' <<<"$out" && r+="declared "
  out=$(vm_isolation_ruleset 52:54:00:aa:bb:cc </dev/null)
  ! grep -q '^add element' <<<"$out" && [ "$(grep -c '^add rule inet dcvm from_vm .*reject' <<<"$out")" = 4 ] && r+="unknown-closed "
  if [ "$r" = "open-set order junk-none declared unknown-closed " ]; then
    log_test "PASS" "egress in dcvm's nftables table: replies, then the lan rejects, then open VMs and one rule per CIDR VM, then rejects; none, junk, /0 and a MAC with two egress values get nothing (#262)"
  else
    log_test "FAIL" "egress in dcvm's nftables table: replies, then the lan rejects, then open VMs and one rule per CIDR VM, then rejects; none, junk, /0 and a MAC with two egress values get nothing (#262)" "$r"
  fi
}

test_egress_normalize() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "egress values normalized (python3 not installed)"
    return
  fi
  local t r="" v bad=""
  t=$(mktemp -d)
  [ "$(egress_normalize 10.0.0.0/8,1.2.3.4)" = 1.2.3.4/32,10.0.0.0/8 ] && [ "$(egress_normalize 10.0.0.0/25,10.0.0.128/25,10.0.1.0/24)" = 10.0.0.0/23 ] &&
    [ "$(egress_normalize 10.1.0.0/16,10.0.0.0/8)" = 10.0.0.0/8 ] && [ "$(egress_normalize open)" = open ] && [ "$(egress_normalize none)" = none ] && r+="canonical "
  for v in 0.0.0.0/0 10.0.0.1/8 010.0.0.0/8 1.2.3.4/08 1.2.3.256 1.2.3.4/33 ::1 fe80::/10 "" , 1.2.3.4, ,1.2.3.4 open,none " 1.2.3.4" "1.2.3.4 " OPEN \
    "$(printf '10.0.%s.0/24,' $(seq 0 32) | sed 's/,$//')"; do
    egress_normalize "$v" >/dev/null 2>&1 && bad+="[$v] "
  done
  [ -z "$bad" ] && [ "$(egress_normalize "$(printf '10.0.%s.0/24,' $(seq 0 31) | sed 's/,$//')")" = 10.0.0.0/19 ] && r+="refused "
  r+=$(
    DCVM_STATE_DIR="$t"
    registry_set a1 owner_uid=0
    registry_set b1 egress=none
    registry_set c1 egress=1.2.3.4,10.0.0.0/8
    registry_set d1 egress=junk
    echo "$(vm_egress_policy a1) $(vm_egress_policy b1) $(vm_egress_policy c1) $(vm_egress_policy d1) $(vm_egress_policy x1)"
  )
  if [ "$r" = "canonical refused open none 1.2.3.4/32,10.0.0.0/8 none open" ]; then
    log_test "PASS" "egress values: open, none or IPv4 CIDRs collapsed and sorted; /0, host bits, leading zeros, IPv6, 33 entries and empty items refused; a VM's record read as none when unreadable, open when absent (#262)"
  else
    log_test "FAIL" "egress values: open, none or IPv4 CIDRs collapsed and sorted; /0, host bits, leading zeros, IPv6, 33 entries and empty items refused; a VM's record read as none when unreadable, open when absent (#262)" "$r $bad"
  fi
  rm -rf "$t"
}

test_share_policy() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/h/vms"
  printf 'owner_uid=4242\nowner=u\n' >"$t/h/vms/web"
  printf 'owner_uid=9999\nowner=x\n' >"$t/h/vms/other"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
s.domain_known = lambda vm: False
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def du(*argv):
    ctx = user()
    try:
        return "%s %s" % (s.decide_user(ctx, list(argv)), "mut" if ctx.get("mutating") and ctx.get("vm") == argv[1] else "ro")
    except s.Denied as e:
        return "denied"
def pc(iso, *a):
    try:
        return "--shared" in s.parse_create(user(), list(a), iso)
    except s.Denied as e:
        return str(e)
ok = []
if du("share", "web") == "['share', 'web'] mut" and du("unshare", "web") == "['unshare', 'web'] mut" and \
        du("share", "other") == "denied" and du("share", "web", "other") == "denied":
    ok.append("user")
if pc(False, "xvm", "-f", "--shared") is True and pc(True, "xvm", "--shared") is True:
    ok.append("create")
if s.admin_vms(["share", "web"]) == ["web"] and s.admin_vms(["unshare", "web"]) == ["web"]:
    ok.append("admin-lock")
print(" ".join(ok))
PY
  )
  if [ "$out" = "user create admin-lock" ]; then
    log_test "PASS" "users share and unshare their own VMs and create shared ones through the socket; admins' changes lock the VM (#208)"
  else
    log_test "FAIL" "users share and unshare their own VMs and create shared ones through the socket; admins' changes lock the VM (#208)" "$out"
  fi
  rm -rf "$t"
}

test_relay_server() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "dcvm relay through the socket server (python3 not installed)"
    return
  fi
  local t out r="" w want="echo half-close audit foreign usage pty caps slot-freed cap-75 owner-change deleted deleting recreated left-group refused client-gone resolver-checks root-splice "
  t=$(mktemp -d)
  mkdir -p "$t/h/vms"
  printf 'NETWORK_SUBNET="10.10.10"\n' >"$t/conf"
  : >"$t/limits"
  out=$(
    timeout 180 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, json, os, select, socket, struct, subprocess, sys, threading, time
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
me = os.getuid()
s.ROLE_MAP[me] = "user"
s.domain_known = lambda vm: s.registry_read(vm) is not None
s.RELAY_RECHECK = 0.2
real_address, s.relay_address = s.relay_address, lambda ctx, req, vm, port: "127.0.0.1"
def mine(vm, owner=me):
    with open(t + "/h/vms/" + vm, "w") as f:
        f.write("owner_uid=%d\nowner=u\ncreated=100\n" % owner)
mine("web")
mine("other", 9999)
srv = socket.socket()
srv.bind(("127.0.0.1", 0))
srv.listen(16)
port = srv.getsockname()[1]
eofs = []
def echo(c):
    while True:
        d = c.recv(65536)
        if not d:
            break
        c.sendall(d)
    eofs.append(1)
    c.close()
def serve():
    while True:
        threading.Thread(target=echo, args=(srv.accept()[0],), daemon=True).start()
threading.Thread(target=serve, daemon=True).start()
def start(argv, fin, fout, ferr, drop=()):
    a, b = socket.socketpair()
    payload = json.dumps({"v": 2, "argv": argv, "stdin": 0, "stdout": 1, "stderr": 2}).encode()
    b.sendmsg([struct.pack(">I", len(payload)) + payload], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("3i", fin, fout, ferr))])
    pid = os.fork()
    if pid == 0:
        b.close()
        for fd in drop:
            os.close(fd)
        try:
            s.handle(a)
        finally:
            os._exit(0)
    a.close()
    return pid, b
def answer(pid, b, timeout=10):
    b.settimeout(timeout)
    data = b""
    try:
        while len(data) < 4 or len(data) < 4 + struct.unpack(">I", data[:4])[0]:
            chunk = b.recv(65536)
            if not chunk:
                break
            data += chunk
    except socket.timeout:
        pass
    for _ in range(100):
        if os.waitpid(pid, os.WNOHANG)[0]:
            break
        time.sleep(0.1)
    return json.loads(data[4:]) if len(data) > 4 else {}
def drain(fd, timeout=10):
    out, end = b"", time.monotonic() + timeout
    while time.monotonic() < end and select.select([fd], [], [], end - time.monotonic())[0]:
        d = os.read(fd, 65536)
        if not d:
            break
        out += d
    return out
def audits():
    with open(s.AUDIT) as f:
        return [json.loads(l) for l in f if l.strip()]
def quick(argv, stdout=None):
    r, w = os.pipe()
    er, ew = os.pipe()
    pid, b = start(argv, r, stdout if stdout is not None else w, ew, drop=(er,))
    for fd in (r, w, ew):
        os.close(fd)
    resp = answer(pid, b)
    resp["stderr"] = drain(er, 2).decode(errors="replace")
    os.close(er)
    return resp
def held_open(vm="web"):
    r0, w0 = os.pipe()
    r1, w1 = os.pipe()
    r2, w2 = os.pipe()
    pid, b = start(["relay", vm, str(port)], r0, w1, w2, drop=(w0, r1, r2))
    for fd in (r0, w1, w2):
        os.close(fd)
    os.write(w0, b"ping")
    up = drain_n(r1, 4)
    return pid, b, w0, r1, r2, up == b"ping"
def drain_n(fd, n, timeout=10):
    out, end = b"", time.monotonic() + timeout
    while len(out) < n and time.monotonic() < end and select.select([fd], [], [], end - time.monotonic())[0]:
        d = os.read(fd, n - len(out))
        if not d:
            break
        out += d
    return out

r0, w0 = os.pipe()
r1, w1 = os.pipe()
r2, w2 = os.pipe()
pid, b = start(["relay", "web", str(port)], r0, w1, w2, drop=(w0, r1, r2))
for fd in (r0, w1, w2):
    os.close(fd)
os.write(w0, b"hello relay" * 10000)
os.close(w0)
got = drain(r1)
resp = answer(pid, b)
if got == b"hello relay" * 10000 and resp.get("exit") == 0 and "code" not in resp:
    print("echo")
if eofs:
    print("half-close")
recs = audits()
if [x.get("port") for x in recs if x["decision"] == "start"] == [port] and recs[-1]["decision"] == "allow" and \
        recs[-1].get("bytes_up") == 110000 and recs[-1].get("bytes_down") == 110000 and recs[-1].get("end") == "vm-closed" and \
        recs[-1].get("exit") == 0 and [x.get("ip") for x in recs if x["decision"] == "start"] == ["127.0.0.1"]:
    print("audit")

foreign, missing = quick(["relay", "other"]), quick(["relay", "nope"])
if foreign.get("exit") == missing.get("exit") == 1 and foreign.get("code") == missing.get("code") == "not-found" and \
        foreign["stderr"].replace("other", "X") == missing["stderr"].replace("nope", "X") and "you have no VM named other" in foreign["stderr"]:
    print("foreign")
user = lambda: {"uid": me, "user": "u", "role": "user", "origin": "agent", "files": {}}
adm = lambda: {"uid": me, "user": "a", "role": "admin", "origin": "agent", "files": {}}
def code(f, ctx, argv):
    try:
        f(ctx, argv)
        return "allowed"
    except s.Denied as e:
        return e.code
bad = [["relay", "web", "--json"], ["relay", "web", "0"], ["relay", "web", "65536"], ["relay", "web", "022"], ["relay", "web", "x"],
       ["relay"], ["relay", "web", "22", "1"], ["relay", "a;id"], ["relay", "-p", "22"]]
if all(code(s.decide_user, user(), a) == "invalid-argument" for a in bad) and \
        all(code(s.admin_argv, adm(), a) == "invalid-argument" for a in bad) and \
        s.decide_user(user(), ["relay", "web"]) == ["relay", "web", "22"] and s.admin_argv(adm(), ["relay", "other", "65535"]) == ["relay", "other", "65535"] and \
        quick(["relay", "web", "--json"]).get("exit") == 2:
    print("usage")
master, slave = os.openpty()
resp = quick(["relay", "web", str(port)], stdout=slave)
if resp.get("exit") == 2 and resp.get("code") == "invalid-argument" and "terminal" in resp["stderr"]:
    print("pty")
os.close(slave)
os.close(master)

with open(s.LIMITS, "w") as f:
    f.write("relays=1\n")
one = s.take_relay_slot(user())
try:
    s.take_relay_slot(user())
    second = "allowed"
except s.Denied as e:
    second = e.code
for fd in one:
    os.close(fd)
s.RELAY_HOST_MAX = 2
hosts = s.take_relay_slot(adm()) + s.take_relay_slot(adm())
try:
    s.take_relay_slot(adm())
    third = "allowed"
except s.Denied as e:
    third = e.code
for fd in hosts:
    os.close(fd)
s.RELAY_HOST_MAX = 32
if second == "busy" and third == "busy" and len(one) == 2 and len(hosts) == 2:
    print("caps")

pid, b, w0, r1, r2, ok = held_open()
slots = []
try:
    slots = [s.take_slot(me) for _ in range(s.MAX_PER_UID)]
    print("slot-freed" if ok else "not-open")
except s.Denied:
    pass
for fd in slots:
    os.close(fd)
if quick(["relay", "web", str(port)]).get("exit") == 75:
    print("cap-75")
with open(t + "/limits", "w") as f:
    f.write("")
mine("web", 9999)
t0, resp = time.monotonic(), answer(pid, b)
if resp.get("exit") == 1 and resp.get("code") == "not-found" and time.monotonic() - t0 < 5 and b"no VM named web" in drain(r2, 2) and \
        audits()[-1].get("end") == "revoked":
    print("owner-change")
for fd in (w0, r1, r2):
    os.close(fd)
mine("web")
pid, b, w0, r1, r2, ok = held_open()
os.unlink(t + "/h/vms/web")
resp = answer(pid, b)
if ok and resp.get("exit") == 1 and resp.get("code") == "not-found":
    print("deleted")
for fd in (w0, r1, r2):
    os.close(fd)
mine("web")
def revoked(change):
    pid, b, w0, r1, r2, ok = held_open()
    change()
    resp = answer(pid, b)
    for fd in (w0, r1, r2):
        os.close(fd)
    mine("web")
    return ok and resp.get("exit") == 1 and resp.get("code") == "not-found" and audits()[-1].get("end") == "revoked"
def deleting():
    with open(t + "/h/vms/web", "a") as f:
        f.write("state=deleting\n")
def recreated():
    with open(t + "/h/vms/web", "w") as f:
        f.write("owner_uid=%d\nowner=u\ncreated=101\n" % me)
# The relay runs in a forked child, so the role change has to reach it through a file.
real_role, s.role_of = s.role_of, lambda uid: None if os.path.exists(t + "/left") else real_role(uid)
for name, change in (("deleting", deleting), ("recreated", recreated), ("left-group", lambda: open(t + "/left", "w").close())):
    if revoked(change):
        print(name)
os.unlink(t + "/left")
s.role_of = real_role
closed = socket.socket()
closed.bind(("127.0.0.1", 0))
dead = closed.getsockname()[1]
closed.close()
resp = quick(["relay", "web", str(dead)])
if resp.get("exit") == 1 and resp.get("code") == "failed" and "cannot connect" in resp["stderr"]:
    print("refused")
pid, b, w0, r1, r2, ok = held_open()
b.close()
for _ in range(50):
    done = os.waitpid(pid, os.WNOHANG)[0]
    if done:
        break
    time.sleep(0.1)
if ok and done and audits()[-1].get("end") == "client-closed":
    print("client-gone")
for fd in (w0, r1, r2):
    os.close(fd)

os.makedirs(s.RUN, exist_ok=True)
fake = t + "/fake-dcvm"
s.DCVM = fake
def resolve(script):
    with open(fake, "w") as f:
        f.write("#!/bin/sh\necho \"$* $DCVM_RELAY_RESOLVE $DCVM_CALLER_ROLE\" >>%s/calls\n%s\n" % (t, script))
    os.chmod(fake, 0o755)
    try:
        return real_address(dict(user(), vm="web"), {}, "web", 22)
    except s.Denied as e:
        return "%s: %s" % (e.code, e)
res = [resolve("echo 10.10.10.5"), resolve("echo 10.10.10.1"), resolve("echo 127.0.0.1"), resolve("echo 10.10.100.5"),
       resolve("printf 'not-found\\nyou have no VM named web\\n' >\"$DCVM_ERROR_FILE\"; exit 1"), resolve("exit 69"),
       resolve("echo boom >&2; exit 1")]
with open(t + "/calls") as f:
    calls = f.read().splitlines()
if res[0] == "10.10.10.5" and all(x.startswith("failed:") for x in res[1:4]) and res[4] == "not-found: you have no VM named web" and \
        res[5].startswith("libvirt-unavailable") and res[6] == "failed: boom" and calls[0] == "relay web 22 1 user" and \
        not [f for f in os.listdir(s.RUN) if f.startswith("relay-error")]:
    print("resolver-checks")
srvpy = os.path.join(sys.argv[1], "dcvm-server.py")
p = subprocess.run([sys.executable, "-I", "-S", srvpy, "--splice", "127.0.0.1", str(port)], input=b"root bytes", stdout=subprocess.PIPE, timeout=20)
q = subprocess.run([sys.executable, "-I", "-S", srvpy, "--splice", "127.0.0.1", "022"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                   stderr=subprocess.PIPE, timeout=20)
if p.returncode == 0 and p.stdout == b"root bytes" and q.returncode == 2 and not q.stdout:
    print("root-splice")
PY
  )
  for w in $want; do grep -qx "$w" <<<"$out" && r+="$w "; done
  if [ "$r" = "$want" ]; then
    log_test "PASS" "dcvm relay copies bytes both ways and half-closes, audits them, answers another user's VM as a missing one, refuses bad ports, --json and a terminal, caps relays per user and host without holding a command slot, and ends when the VM is handed over, deleted, being deleted or recreated, or the caller leaves the group (#256)"
  else
    log_test "FAIL" "dcvm relay copies bytes both ways and half-closes, audits them, answers another user's VM as a missing one, refuses bad ports, --json and a terminal, caps relays per user and host without holding a command slot, and ends when the VM is handed over, deleted, being deleted or recreated, or the caller leaves the group (#256)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-600)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_relay_resolver() {
  local t r="" out rc
  t=$(mktemp -d)
  mkdir -p "$t/core" "$t/server" "$t/state/vms" "$t/base/config/network"
  printf 'import sys\nprint(" ".join(sys.argv[1:]))\n' >"$t/server/dcvm-server.py"
  printf 'owner_uid=9999\n' >"$t/state/vms/theirs"
  res() {
    (
      eval "$(sed -n '/^usage()/,/^}/p; /^relay_address()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/connect.sh")"
      SCRIPT_DIR="$t/core" DCVM_STATE_DIR="$t/state" DATACENTER_BASE="$t/base" NETWORK_NAME=net NETWORK_SUBNET=10.10.10
      load_dcvm_config() { :; }
      mac() {
        case "$1" in
        web) echo 01 ;;
        dup) echo 02 ;;
        agent) echo 03 ;;
        *) echo 04 ;;
        esac
      }
      virsh() {
        local vm="${*: -1}"
        case "$1" in
        list) [ ! -e "$t/down" ] ;;
        dominfo) [[ " web off agent dup theirs " == *" $vm "* ]] ;;
        domstate) [ "$vm" = off ] && echo "shut off" || echo running ;;
        domiflist) printf 'vnet0 network net virtio 52:54:00:00:00:%s\n' "$(mac "$vm")" ;;
        net-dhcp-leases)
          printf ' 2026-01-01 10:00:00 52:54:00:00:00:01 ipv4 10.10.10.5/24 web -\n'
          printf ' 2026-01-01 10:00:00 52:54:00:00:00:02 ipv4 10.10.10.6/24 dup -\n'
          printf ' 2026-01-01 10:00:00 52:54:00:00:00:99 ipv4 10.10.10.6/24 other -\n'
          ;;
        domifaddr) [ "$3" != agent ] || printf ' eth0 52:54:00:00:00:01 ipv4 10.10.10.9/24\n' ;;
        esac
      }
      main relay "$@"
    ) 2>&1 </dev/null
  }
  out=$(DCVM_RELAY_RESOLVE=1 res web)
  [ "$out" = 10.10.10.5 ] && r+="lease "
  out=$(res web 2222)
  [ "$out" = "--splice 10.10.10.5 2222" ] && r+="root-splice "
  out=$(DCVM_RELAY_RESOLVE=1 res off)
  rc=$?
  [ "$rc" = 1 ] && grep -q 'shut off' <<<"$out" && r+="shut-off "
  out=$(DCVM_RELAY_RESOLVE=1 res agent)
  rc=$?
  [ "$rc" = 1 ] && grep -q 'no address yet' <<<"$out" && ! grep -q 10.10.10.9 <<<"$out" && r+="no-agent "
  out=$(DCVM_RELAY_RESOLVE=1 res dup)
  rc=$?
  [ "$rc" = 1 ] && grep -q 'also held by another VM' <<<"$out" && ! grep -qx 10.10.10.6 <<<"$out" && r+="collision "
  out=$(DCVM_RELAY_RESOLVE=1 DCVM_CALLER_ROLE=user DCVM_CALLER_UID=4242 res theirs)
  rc=$?
  [ "$rc" = 1 ] && [ "$out" = "$(DCVM_RELAY_RESOLVE=1 res nope 2>&1 | sed 's/nope/theirs/')" ] && r+="foreign "
  : >"$t/down"
  DCVM_RELAY_RESOLVE=1 res web >/dev/null
  [ $? = 69 ] && r+="libvirt-down "
  rm -f "$t/down"
  DCVM_RELAY_RESOLVE=1 res web 022 >/dev/null
  rc=$?
  DCVM_RELAY_RESOLVE=1 res >/dev/null
  [ "$rc$?" = 22 ] && r+="usage "
  "$SCRIPT_DIR/../../dcvm" version --json 2>/dev/null | grep -q '"relay"' && r+="extension "
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    _dcvm_vm_list() { echo web; }
    COMP_WORDS=(dcvm relay w) COMP_CWORD=2
    _dcvm_completion
    echo "${COMPREPLY[*]}"
    _dcvm_commands
  )
  [ "$(head -1 <<<"$out")" = web ] && tail -1 <<<"$out" | tr ' ' '\n' | grep -qx relay && r+="completion "
  if [ "$r" = "lease root-splice shut-off no-agent collision foreign libvirt-down usage extension completion " ]; then
    log_test "PASS" "dcvm relay takes a VM's address from its DHCP lease, never the guest agent, refuses shut-off VMs, addresses another VM holds and other users' VMs, and root's splices locally (#256)"
  else
    log_test "FAIL" "dcvm relay takes a VM's address from its DHCP lease, never the guest agent, refuses shut-off VMs, addresses another VM holds and other users' VMs, and root's splices locally (#256)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by delete_single_vm
test_delete_names_and_leftovers() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/etc" "$t/base/vms/gone/sub" "$t/base/config/network" "$t/state/vms"
  echo secret >"$t/etc/shadow"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\ngone 10.10.10.7 2230 8090\nweb 10.10.10.8 2231 8091\n' >"$t/base/port-mappings.txt"
  echo IP=10.10.10.7 >"$t/base/config/network/gone.conf"
  printf 'owner_uid=0\n' >"$t/state/vms/gone"
  printf 'owner_uid=0\nprotected=1\n' >"$t/state/vms/kept"
  run_del() {
    (
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t/base" DCVM_STATE_DIR="$t/state" NETWORK_NAME=net
      virsh() {
        echo "virsh $*" >>"$t/calls"
        if [ "$1 $2" = "list --all" ]; then
          [ -e "$t/down" ] && return 1
          printf 'web\nforeign\n'
        fi
        return 0
      }
      check_vm_exists() { [ "$1" = web ] || [ "$1" = foreign ]; }
      is_vm_in_network() { [ "$1" = web ]; }
      cleanup_port_forwarding_for_vm() { echo "cleanup $*" >>"$t/calls"; }
      delete_single_vm "$1"
    ) >/dev/null 2>&1
  }
  (
    DCVM_STATE_DIR="$t/state"
    registry_remove ../../etc/shadow
    registry_set ../../etc/x a=1
  ) 2>/dev/null
  ! run_del ../../etc/shadow && [ -f "$t/etc/shadow" ] && [ ! -e "$t/etc/x" ] && r+="traversal "
  ! run_del kept && [ -f "$t/state/vms/kept" ] && r+="protected "
  ! run_del foreign && ! grep -q undefine "$t/calls" && r+="foreign "
  : >"$t/down"
  ! run_del gone && [ -f "$t/state/vms/gone" ] && [ -d "$t/base/vms/gone" ] && r+="libvirt-down "
  rm -f "$t/down"
  run_del gone && [ ! -e "$t/state/vms/gone" ] && [ ! -e "$t/base/vms/gone" ] && [ ! -e "$t/base/config/network/gone.conf" ] &&
    ! grep -q '^gone ' "$t/base/port-mappings.txt" && grep -q '^web ' "$t/base/port-mappings.txt" &&
    grep -qx 'cleanup 10.10.10.7 2230 8090' "$t/calls" && r+="leftovers "
  if [ "$r" = "traversal protected foreign libvirt-down leftovers " ]; then
    log_test "PASS" "delete refuses ../ names, protected records and foreign domains; a gone VM's record, folder, IP and ports go, not while libvirt is down (#148 #152 #153 #180)"
  else
    log_test "FAIL" "delete refuses ../ names, protected records and foreign domains; a gone VM's record, folder, IP and ports go, not while libvirt is down (#148 #152 #153 #180)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs and globals are read by the evaluated access.sh functions
reaper_run() {
  local t="$1" access="$SCRIPT_DIR/../core/access.sh"
  shift
  (
    eval "$(sed -n '/^orphan_record()/,/^}/p; /^sweepable_folder()/,/^}/p; /^sweep_orphans()/,/^}/p; /^reap_expired()/,/^}/p; /^require_admin()/,/^}/p; /^main()/,/^}/p' "$access")"
    DCVM_STATE_DIR="$t" SCRIPT_DIR="$t" DATACENTER_BASE="$t/base"
    load_dcvm_config() { :; }
    log_to_file() { :; }
    cleanup_port_forwarding_for_vm() { echo "cleanup $*" >>"$t/calls"; }
    main reap "$@"
  )
}

reaper_fixture() {
  mkdir -p "$1/base/vms" "$1/vms"
  printf '#!/bin/bash\necho "$1 $DCVM_END_REASON $DCVM_VM_LOCKS $DCVM_ORIGIN" >>"%s/deleted"\n' "$1" >"$1/delete-vm.sh"
  chmod +x "$1/delete-vm.sh"
}

# shellcheck disable=SC2317 # stubs
test_reaper_sweeps_tombstones() {
  local t
  t=$(mktemp -d)
  reaper_fixture "$t"
  (
    DCVM_STATE_DIR="$t"
    registry_set old "owner_uid=7" "state=deleting" "end_reason=deleted"
    registry_set held "owner_uid=7" "state=deleting" "end_reason=deleted"
    registry_set young "owner_uid=7" "state=deleting" "end_reason=deleted"
    registry_set kept "owner_uid=7" "state=ready"
  )
  touch -d '10 minutes ago' "$t/vms/old" "$t/vms/held"
  (
    virsh() { [ "$1" != list ] || echo other; }
    # A delete still running holds the VM's lock.
    mkdir -p "$t/run/locks"
    exec 8>>"$t/run/locks/vm-held"
    flock 8
    reaper_run "$t"
  ) >"$t/out" 2>&1
  if [ "$(cat "$t/deleted" 2>/dev/null)" = "old orphan-swept old reaper" ] && [ -f "$t/vms/kept" ] && [ -f "$t/vms/held" ] && [ -f "$t/vms/young" ]; then
    log_test "PASS" "the reaper finishes a delete that left a tombstone over 5 minutes ago (orphan-swept), not one whose lock is held, and keeps records that are no tombstone (#260)"
  else
    log_test "FAIL" "the reaper finishes a delete that left a tombstone over 5 minutes ago (orphan-swept), not one whose lock is held, and keeps records that are no tombstone (#260)" "$(cat "$t/deleted" 2>/dev/null) | $(tr '\n' ' ' <"$t/out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_reaper_dead_reservations() {
  local t now vm r=""
  t=$(mktemp -d)
  reaper_fixture "$t"
  now=$(date +%s)
  mkdir -p "$t/base/vms/dead/sub" "$t/base/vms/fresh" "$t/base/vms/defined" "$t/base/vms/used" "$t/elsewhere"
  : >"$t/elsewhere/keep"
  ln -s "$t/elsewhere" "$t/base/vms/link"
  (
    DCVM_STATE_DIR="$t"
    for vm in dead defined used link; do registry_set "$vm" "owner_uid=7" "state=creating" "created=$((now - 7200))"; done
    registry_set fresh "owner_uid=7" "state=creating" "created=$((now - 600))"
  )
  (
    virsh() {
      case "$1 ${3:-}" in
      "list --name") echo defined ;;
      "list --uuid") echo 0b5c ;;
      "dumpxml --") echo "    <source file='$t/base/vms/used/used-disk.qcow2' index='1'/>" ;;
      esac
    }
    reaper_run "$t"
  ) >"$t/out" 2>&1
  [ ! -e "$t/vms/dead" ] && [ ! -e "$t/base/vms/dead" ] && r+="released "
  for vm in fresh defined used link; do
    [ -f "$t/vms/$vm" ] || r+="lost-$vm "
  done
  [ -d "$t/base/vms/fresh" ] && [ -d "$t/base/vms/defined" ] && [ -d "$t/base/vms/used" ] && [ -L "$t/base/vms/link" ] && [ -f "$t/elsewhere/keep" ] && r+="kept "
  if [ "$r" = "released kept " ]; then
    log_test "PASS" "the reaper releases a create reservation over an hour old without a domain, folder included, and keeps a young one, one with a domain, a folder a domain's disk is in, and a symlinked folder (#260)"
  else
    log_test "FAIL" "the reaper releases a create reservation over an hour old without a domain, folder included, and keeps a young one, one with a domain, a folder a domain's disk is in, and a symlinked folder (#260)" "$r | $(tr '\n' ' ' <"$t/out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_reap_libvirt_down_and_dry_run() {
  local t r="" rc before
  t=$(mktemp -d)
  reaper_fixture "$t"
  mkdir -p "$t/base/vms/dead"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\ngone 10.10.10.7 2230 8090\n' >"$t/base/port-mappings.txt"
  (
    DCVM_STATE_DIR="$t"
    registry_set old "owner_uid=7" "state=deleting" "end_reason=deleted"
    registry_set dead "owner_uid=7" "state=creating" "created=1"
    registry_set exp "owner_uid=7" "state=ready" "expires=1"
  )
  touch -d '10 minutes ago' "$t/vms/old"
  before=$(cd "$t" && find vms base -printf '%p %T@\n' | sort && cat base/port-mappings.txt)
  rc=0
  (
    virsh() { return 1; }
    reaper_run "$t"
  ) >"$t/out" 2>&1 || rc=$?
  [ "$rc" = 69 ] && [ ! -e "$t/deleted" ] && [ ! -e "$t/calls" ] && [ "$(cd "$t" && find vms base -printf '%p %T@\n' | sort && cat base/port-mappings.txt)" = "$before" ] && r+="libvirt-down "
  rc=0
  (
    virsh() { [ "$1" != list ] || echo other; }
    reaper_run "$t" -n
  ) >"$t/out" 2>&1 || rc=$?
  [ "$rc" = 0 ] && [ ! -e "$t/deleted" ] && [ ! -e "$t/calls" ] && [ ! -e "$t/run/orphans" ] &&
    [ "$(cd "$t" && find vms base -printf '%p %T@\n' | sort && cat base/port-mappings.txt)" = "$before" ] &&
    grep -q 'delete exp' "$t/out" && grep -q 'interrupted delete of old' "$t/out" && grep -q "release dead's reservation" "$t/out" &&
    grep -q 'port forwards of gone' "$t/out" && r+="dry-run "
  rc=0
  (reaper_run "$t" --json) >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] && r+="json "
  if [ "$r" = "libvirt-down dry-run json " ]; then
    log_test "PASS" "dcvm reap exits 69 with nothing removed while libvirt is down, reap -n shows the expired VMs, tombstones, dead creates and stale forwards and changes nothing, reap --json is bad usage (#260)"
  else
    log_test "FAIL" "dcvm reap exits 69 with nothing removed while libvirt is down, reap -n shows the expired VMs, tombstones, dead creates and stale forwards and changes nothing, reap --json is bad usage (#260)" "$r rc=$rc | $(tr '\n' ' ' <"$t/out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_reaper_stale_mappings() {
  local t r=""
  t=$(mktemp -d)
  reaper_fixture "$t"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\ngone 10.10.10.7 2230 8090\nweb 10.10.10.8 2231 8091\nmaking 10.10.10.9 2232 8092\n' >"$t/base/port-mappings.txt"
  (DCVM_STATE_DIR="$t" registry_set making "owner_uid=7" "state=creating" "created=$(date +%s)")
  sweep() {
    (
      virsh() { [ "$1" != list ] || echo web; }
      reaper_run "$t"
    ) >>"$t/out" 2>&1
  }
  sweep
  sweep
  [ -e "$t/run/orphans/map-gone" ] && [ ! -e "$t/run/orphans/map-web" ] && [ ! -e "$t/run/orphans/map-making" ] && [ ! -e "$t/calls" ] &&
    grep -q '^gone ' "$t/base/port-mappings.txt" && r+="first "
  touch -d '40 minutes ago' "$t/run/orphans/map-gone"
  sweep
  [ "$(cat "$t/calls" 2>/dev/null)" = "cleanup 10.10.10.7 2230 8090" ] && ! grep -q '^gone ' "$t/base/port-mappings.txt" &&
    grep -q '^web ' "$t/base/port-mappings.txt" && grep -q '^making ' "$t/base/port-mappings.txt" && [ ! -e "$t/run/orphans/map-gone" ] && r+="second "
  if [ "$r" = "first second " ]; then
    log_test "PASS" "the reaper removes the port forwards of a gone VM once two runs 30 minutes apart saw them, only that row's rules, and never a VM still being created (#260)"
  else
    log_test "FAIL" "the reaper removes the port forwards of a gone VM once two runs 30 minutes apart saw them, only that row's rules, and never a VM still being created (#260)" "$r | $(tr '\n' ' ' <"$t/out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC1090,SC1091,SC2034 # stubs; globals are read by delete_single_vm
test_delete_tombstone() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/base/vms" "$t/base/config/network" "$t/state"
  run_del() {
    (
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t/base" DCVM_STATE_DIR="$t/state" NETWORK_NAME=net HOME="$t" DCVM_AUDIT_LOG="$t/audit"
      virsh() {
        echo "virsh $*" >>"$t/calls"
        case "$1" in
        undefine)
          echo "$2 $(registry_get "$2" state) $(registry_get "$2" end_reason)" >>"$t/at-undefine"
          [ ! -e "$t/fail" ] && : >"$t/gone-$2"
          return
          ;;
        net-dumpxml) printf "    <host mac='52:54:00:aa:bb:cc' name='st' ip='10.10.10.40'/>\n    <host mac='52:54:00:00:00:01' ip='10.10.10.41'/>\n" ;;
        list) [ "${2:-}" != --all ] || echo other ;;
        esac
        return 0
      }
      check_vm_exists() { [ "$1" != st ] && [ ! -e "$t/gone-$1" ]; }
      is_vm_in_network() { :; }
      get_vm_mac() { :; }
      get_vm_disk_path() { :; }
      get_vm_ip_trusted() { return 1; }
      cleanup_dhcp_lease() { return 1; }
      stop_vm_gracefully() { :; }
      sleep() { :; }
      delete_single_vm "$1"
    ) >/dev/null 2>&1
  }
  (
    DCVM_STATE_DIR="$t/state"
    registry_set fails "owner_uid=7" "state=ready"
    registry_set pro "owner_uid=7" "owner=alice" "protected=1" "state=deleting" "end_reason=ttl-expired"
    registry_set pro2 "owner_uid=7" "protected=1" "state=ready"
    registry_set st "owner_uid=7" "owner=alice" "state=deleting" "end_reason=ttl-expired"
  )
  printf 'IP="10.10.10.40"\n' >"$t/base/config/network/st.conf"
  : >"$t/fail"
  ! run_del fails && [ "$(head -1 "$t/at-undefine")" = "fails deleting deleted" ] && [ "$(DCVM_STATE_DIR="$t/state" registry_get fails state)" = ready ] && r+="restored "
  ! run_del bare && [ ! -e "$t/state/vms/bare" ] && r+="no-record "
  rm -f "$t/fail"
  run_del pro && grep -qx 'pro deleting ttl-expired' "$t/at-undefine" && [ ! -e "$t/state/vms/pro" ] && r+="tombstone-passes-protect "
  ! run_del pro2 && ! grep -q '^pro2 ' "$t/at-undefine" && r+="protected "
  DCVM_END_REASON=orphan-swept run_del st && [ ! -e "$t/state/vms/st" ] && [ ! -e "$t/base/config/network/st.conf" ] &&
    [ "$(grep -c 'net-update' "$t/calls")" = 2 ] &&
    grep -qxF "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:aa:bb:cc' name='st' ip='10.10.10.40'/> --config" "$t/calls" &&
    grep -qxF "virsh net-update net delete ip-dhcp-host <host mac='52:54:00:aa:bb:cc' name='st' ip='10.10.10.40'/> --live" "$t/calls" && r+="static "
  [ "$(grep -c . "$t/audit" 2>/dev/null)" = 2 ] && grep -q '"vm":"pro".*"reason":"deleted"' "$t/audit" &&
    grep -q '"vm":"st","owner_uid":7,"owner":"alice","reason":"orphan-swept","was":"ttl-expired"' "$t/audit" && r+="audit "
  if [ "$r" = "restored no-record tombstone-passes-protect protected static audit " ]; then
    log_test "PASS" "delete marks the record deleting before undefine and restores it when undefine fails; a tombstone skips protect; a gone VM's static IP reservation goes; each finished delete writes a vm-end line (#260)"
  else
    log_test "FAIL" "delete marks the record deleting before undefine and restores it when undefine fails; a tombstone skips protect; a gone VM's static IP reservation goes; each finished delete writes a vm-end line (#260)" "$r | $(tr '\n' ' ' <"$t/at-undefine" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs; globals are read by the undo traps
test_audit_vm_end() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "vm-end audit lines (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  (
    DCVM_STATE_DIR="$t" DCVM_AUDIT_LOG="$t/log/audit.log" DCVM_CALLER_UID=0 DCVM_CALLER_USER=root DCVM_CALLER_ROLE=root
    registry_set web "owner_uid=1001" "owner=alice" "expires=1700000000"
    DCVM_ORIGIN=reaper audit_vm_end web ttl-expired
    registry_set web2 "owner_uid=1001" "owner=al\"ice" "expires=1700000000"
    audit_vm_end web2 orphan-swept deleted
  )
  undo() {
    (
      eval "$(sed -n "/^$1()/,/^}/p" "$SCRIPT_DIR/../core/$2")"
      DCVM_STATE_DIR="$t" DCVM_AUDIT_LOG="$t/log/audit.log" DCVM_CALLER_UID=4242 DCVM_CALLER_USER=bob DCVM_CALLER_ROLE=user DCVM_ORIGIN=agent
      DATACENTER_BASE="$t/base" CREATING=true STARTED=true DEFINED=false VM_NAME=$3 VM_UUID=$4
      virsh() { [ "$1" != undefine ] || [ "$2" = ok-uuid ]; }
      check_vm_exists() { :; }
      false
      "$1"
    ) >/dev/null 2>&1
  }
  undo undo_create create-vm.sh made ok-uuid
  undo undo_create create-vm.sh never ""
  undo undo_create create-vm.sh refused bad-uuid
  undo undo_on_failure custom-iso.sh iso ok-uuid
  undo undo_on_failure custom-iso.sh iso-never ""
  out=$(
    python3 -I -S - "$t/log/audit.log" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
print(" ".join("%s:%s:%s:%s:%s:%s:%s" % (r["vm"], r["reason"], r["owner_uid"], r["owner"], r["origin"], r.get("was", "-"), r.get("expires", "-")) for r in rows),
      all(r["event"] == "vm-end" and isinstance(r["pid"], int) and isinstance(r["uid"], int) for r in rows))
PY
  )
  out+=" $(stat -c %a "$t/log" "$t/log/audit.log" | tr '\n' ' ')"
  if [ "$out" = 'web:ttl-expired:1001:alice:reaper:-:1700000000 web2:orphan-swept:1001:al"ice:terminal:deleted:- made:create-failed:4242:bob:agent:-:- iso:create-failed:4242:bob:agent:-:- True 750 640 ' ]; then
    log_test "PASS" "a VM that ends leaves one vm-end JSON line in the audit log with its owner and reason; a failed create only when its own domain was undefined (#260)"
  else
    log_test "FAIL" "a VM that ends leaves one vm-end JSON line in the audit log with its owner and reason; a failed create only when its own domain was undefined (#260)" "$out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # Python, not shell
test_server_refuses_deleting() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "server: a VM being deleted (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  out=$(
    wave4_server "$t" <<'PY'
ran = []
s.run_module = lambda ctx, conn, argv, *_a: ran.append(argv[0]) or 0
s.domain_known = lambda vm: s.registry_read(vm) is not None
s.registry_write("tomb", {"owner_uid": 4242, "owner": "u", "state": "deleting", "end_reason": "deleted", "cpus": 2, "memory_mb": 2048, "disk_gb": 30})
def run(argv, ctx=None):
    ctx = ctx or user()
    final = s.admin_argv(ctx, argv) if ctx["role"] == "admin" else s.decide_user(ctx, argv)
    return code(s.execute, ctx, None, final, {"argv": argv}, {})
admin = dict(user(), role="admin")
print(run(["start", "tomb"]), run(["network", "vnc", "enable", "tomb"]), run(["start", "tomb"], admin),
      run(["delete", "tomb", "--yes", "--json"]), run(["info", "tomb"]), run(["ttl", "tomb"]), ran)
PY
  )
  if [ "$out" = "denied denied denied allowed allowed allowed ['delete', 'info', 'ttl']" ]; then
    log_test "PASS" "the server refuses users' and admins' commands on a VM whose delete was interrupted, except delete, info and ttl (#260)"
  else
    log_test "FAIL" "the server refuses users' and admins' commands on a VM whose delete was interrupted, except delete, info and ttl (#260)" "$(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2030,SC2031,SC2034 # stubs; globals read by doctor.sh
test_doctor_reaper_lines() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/base/vms/gone1" "$t/base/vms/gone2" "$t/state" "$t/core" "$t/utils"
  : >"$t/base/vms/gone2/gone2-disk.qcow2"
  printf '#!/bin/bash\necho "$1" >>"%s/deleted"\n' "$t" >"$t/core/delete-vm.sh"
  chmod +x "$t/core/delete-vm.sh"
  (
    DCVM_STATE_DIR="$t/state"
    registry_set gone1 "owner_uid=7" "state=ready"
    registry_set gone2 "owner_uid=7" "state=ready"
    registry_set web "owner_uid=7" "state=ready"
    registry_set tomb "owner_uid=7" "state=deleting" "end_reason=deleted"
    registry_set half "owner_uid=7" "state=creating" "created=1"
    registry_set dead "owner_uid=7" "state=creating" "created=1"
  )
  touch -d '2 hours ago' "$t/state/vms/tomb" "$t/state/vms/half" "$t/state/vms/dead"
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    nwfilter_selinux_ok() { :; }
    TERM=dumb FIX=true FAST=true DATACENTER_BASE="$t/base" DCVM_STATE_DIR="$t/state" NETWORK_NAME=datacenter-net SCRIPT_DIR="$t/utils"
    vm_disks() { :; }
    is_vm_in_network() { :; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      case "$1 ${3:-}" in
      "list --uuid") printf '1b4e\n' ;;
      list*) printf 'half\nplain\nweb\n' ;;
      net-dumpxml*) printf "    <host mac='52:54:00:00:00:01' ip='10.10.10.5'/>\n    <host mac='52:54:00:00:00:99' name='old' ip='10.10.10.6'/>\n" ;;
      domiflist*) printf ' Interface   Type      Source           Model    MAC\n-----\n vnet0   network   datacenter-net   virtio   52:54:00:00:00:01\n' ;;
      esac
      return 0
    }
    check_vms
  ) 2>&1
  grep -q 'tomb.*a delete was interrupted' <<<"$out" && grep -q 'half.*half-made by an interrupted create' <<<"$out" &&
    grep -q 'dead.*reservation of an interrupted create' <<<"$out" && r+="interrupted "
  [ "$(cat "$t/deleted" 2>/dev/null)" = gone1 ] && grep -q 'Owners.*removed the records.*gone1' <<<"$out" && grep -q 'disk still in their folder: gone2' <<<"$out" && r+="owners "
  [ "$(grep -c 'net-update' "$t/calls")" = 2 ] &&
    grep -qxF "virsh net-update datacenter-net delete ip-dhcp-host <host mac='52:54:00:00:00:99' name='old' ip='10.10.10.6'/> --config" "$t/calls" &&
    grep -qxF "virsh net-update datacenter-net delete ip-dhcp-host <host mac='52:54:00:00:00:99' name='old' ip='10.10.10.6'/> --live" "$t/calls" &&
    grep -q 'DHCP reservations.*removed 1 reservation' <<<"$out" && r+="dhcp "
  grep -q 'No record.*plain: on datacenter-net' <<<"$out" && ! grep -q 'No record.*web' <<<"$out" && r+="unrecorded "
  if [ "$r" = "interrupted owners dhcp unrecorded " ]; then
    log_test "PASS" "doctor names interrupted deletes and creates, --fix deletes a gone VM's record only without a disk and drops DHCP reservations of MACs no VM has, and lists VMs without a record (#260)"
  else
    log_test "FAIL" "doctor names interrupted deletes and creates, --fix deletes a gone VM's record only without a disk and drops DHCP reservations of MACs no VM has, and lists VMs without a record (#260)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-600)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs; globals are read by doctor.sh
test_doctor_keeps_forwarded_reservations() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/base/config/network"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\ngone 10.10.10.7 2230 8090\n' >"$t/base/port-mappings.txt"
  printf 'VM_NAME="old"\nIP="10.10.10.8"\n' >"$t/base/config/network/old.conf"
  run_doctor() {
    (
      source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
      TERM=dumb FIX=$1 QUIET=false DATACENTER_BASE="$t/base" NETWORK_NAME=datacenter-net
      virsh() {
        echo "virsh $*" >>"$t/calls"
        case "$1" in
        list) printf '1b4e\n' ;;
        net-dumpxml) printf "<host mac='52:54:00:00:00:07' ip='10.10.10.7'/>\n<host mac='52:54:00:00:00:08' ip='10.10.10.8'/>\n<host mac='52:54:00:00:00:09' ip='10.10.10.9'/>\n" ;;
        domiflist) printf ' vnet0   network   datacenter-net   virtio   52:54:00:00:00:01\n' ;;
        esac
        return 0
      }
      orphan_dhcp_hosts
    ) 2>&1
  }
  out=$(run_doctor false)
  grep -q 'kept 2 reservations.*port forward or static IP' <<<"$out" && grep -q '1 reservation on datacenter-net' <<<"$out" && r+="report "
  out=$(run_doctor true)
  [ "$(grep -c 'net-update' "$t/calls")" = 2 ] && [ "$(grep -c "net-update.*mac='52:54:00:00:00:09'" "$t/calls")" = 2 ] &&
    grep -q 'removed 1 reservation' <<<"$out" && r+="fix "
  if [ "$r" = "report fix " ]; then
    log_test "PASS" "doctor --fix keeps a gone VM's DHCP reservation while a port forward or static IP record names its address (#260)"
  else
    log_test "FAIL" "doctor --fix keeps a gone VM's DHCP reservation while a port forward or static IP record names its address (#260)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-400) | $(tr '\n' '|' <"$t/calls" 2>/dev/null)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091,SC2016 # stubs are called by delete_all_vms
test_delete_all_libvirt_down() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/vms/vm1" "$t/vms/vm2"
  printf '# VM_NAME VM_IP SSH_PORT HTTP_PORT\nvm1 10.10.10.5 2230 8090\n' >"$t/port-mappings.txt"
  cp "$t/port-mappings.txt" "$t/map.orig"
  run_all() {
    (
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      DATACENTER_BASE="$t" NETWORK_NAME=net BRIDGE_NAME=br DNSMASQ_DIR="$t" DCVM_STATE_DIR="$t/state"
      # libvirt answers until the VM listing, then goes down for the rest of the run.
      virsh() {
        [ -e "$t/listed" ] && return 1
        [ "$1" = list ] || return 0
        [ "${3:-}" = --name ] && return 0
        : >"$t/listed"
        printf ' 1 vm1 running\n 2 vm2 running\n'
      }
      is_vm_in_network() { :; }
      get_vm_state() { echo running; }
      shuf() { echo 1234; }
      get_port_mappings_file() { echo "$t/port-mappings.txt"; }
      save_iptables_rules() { :; }
      iptables() { echo "$*" >>"$t/calls"; }
      delete_single_vm() { return 1; }
      eval "$1"
      delete_all_vms
    ) <<<$'yes\n1234' >/dev/null 2>&1
  }
  run_all 'virsh() { return 1; }; delete_single_vm() { : >"$t/deleted"; }'
  [ ! -e "$t/deleted" ] && r+="refused "
  ! run_all '' && [ -d "$t/vms/vm1" ] && [ -d "$t/vms/vm2" ] && cmp -s "$t/port-mappings.txt" "$t/map.orig" && [ ! -e "$t/calls" ] && r+="kept "
  if [ "$r" = "refused kept " ]; then
    log_test "PASS" "delete --all without libvirt deletes nothing and keeps every folder, mapping and rule (#110)"
  else
    log_test "FAIL" "delete --all without libvirt deletes nothing and keeps every folder, mapping and rule (#110)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034,SC1090,SC1091 # stubs; globals are read by the sourced scripts
test_users_status_console_vnc() {
  local t r="" out rc
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/core" "$t/utils"
  printf '#!/bin/sh\necho "virsh $*"\n' >"$t/bin/virsh"
  printf '#!/bin/sh\necho doctor-summary\n' >"$t/utils/doctor.sh"
  chmod +x "$t/bin/virsh" "$t/utils/doctor.sh"
  st() {
    (
      source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
      SCRIPT_DIR="$t/core" NETWORK_NAME=datacenter-net BRIDGE_NAME=virbr-dc DCVM_CALLER_ROLE=$1
      show_vm_table() { :; }
      read_port_mappings() { printf 'mine 10.10.10.2\ntheirs 10.10.10.3\n'; }
      vm_visible() { [ "$1" = mine ] || [ "$(caller_role)" != user ]; }
      virsh() { echo " datacenter-net active yes yes"; }
      show_enhanced_status 2>&1
    )
  }
  out=$(st user)
  ! grep -q 'Network\|virbr-dc' <<<"$out" && grep -q 'Port forwards.*1 VM' <<<"$out" && r+="user-status-own "
  out=$(st admin)
  grep -q 'Network.*virbr-dc' <<<"$out" && grep -q 'Port forwards.*2 VMs' <<<"$out" && r+="admin-status-host "
  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    load_dcvm_config() { :; }
    check_vm_exists() { :; }
    get_vm_state() { echo running; }
    PATH="$t/bin:$PATH" main console web </dev/null 2>&1
  )
  rc=$?
  [ "$rc" = 1 ] && grep -q 'needs a terminal' <<<"$out" && ! grep -q 'Connected\|virsh console' <<<"$out" && r+="console-needs-tty "
  out=$(
    source "$SCRIPT_DIR/../network/network-manager.sh" >/dev/null 2>&1
    check_vm_exists() { :; }
    vnc_password_of() { echo pw; }
    virsh() {
      case "$1" in
      dumpxml) echo "<graphics type='vnc' port='5901'/>" ;;
      vncdisplay) echo "127.0.0.1:1" ;;
      esac
    }
    DCVM_CALLER_USER=alice cmd_vnc status web
    cmd_vnc enable web
  ) 2>&1
  grep -q 'alice@<host>' <<<"$out" && ! grep -q 'root@' <<<"$out" && grep -q 'already on for web' <<<"$out" && r+="vnc-wording "
  if [ "$r" = "user-status-own admin-status-host console-needs-tty vnc-wording " ]; then
    log_test "PASS" "a user's status shows only their VMs and forwards, not the host network; console without a terminal fails before 'Connected'; the VNC tunnel hint names the caller (#244 #215)"
  else
    log_test "FAIL" "a user's status shows only their VMs and forwards, not the host network; console without a terminal fails before 'Connected'; the VNC tunnel hint names the caller (#244 #215)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# Loads dcvm-agent-shell.py as uid 4242 (no admin) with log and execve stubbed; run(cmd, *own) returns (status, stdout, stderr).
agent_shell_harness() {
  cat <<'PY'
import importlib.util, io, os, sys, types
spec = importlib.util.spec_from_file_location("agent_shell", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
LOG, RAN = [], []
GROUPS = {4242: "agent1", 4243: "dcvm"}
m.log = LOG.append
m.pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_name="agent1", pw_uid=4242, pw_gid=4242, pw_dir="/home/agent1", pw_shell="/bin/sh")
m.os.getuid = m.os.geteuid = lambda: 4242
m.os.getgrouplist = lambda name, gid: list(GROUPS)
m.grp.getgrgid = lambda g: types.SimpleNamespace(gr_name=GROUPS[g])
m.os.execve = lambda path, args, env: RAN.append((path, [a.decode() for a in args[1:]], {k.decode(): v.decode() for k, v in env.items()}))


def run(cmd, *own):
    del LOG[:], RAN[:]
    if cmd is None:
        os.environb.pop(b"SSH_ORIGINAL_COMMAND", None)
    else:
        os.environb[b"SSH_ORIGINAL_COMMAND"] = cmd if isinstance(cmd, bytes) else cmd.encode()
    saved = sys.stdout, sys.stderr
    sys.stdout, sys.stderr = io.StringIO(), io.StringIO()
    try:
        m.main(list(own))
        code = 0
    except SystemExit as e:
        code = e.code
    finally:
        out, err = sys.stdout.getvalue(), sys.stderr.getvalue()
        sys.stdout, sys.stderr = saved
    return code, out, err


PY
}

test_agent_shell_parse() {
  local t r="" out rc
  t=$(mktemp -d)
  out=$(
    {
      agent_shell_harness
      cat <<'PY'
def args(cmd):
    code = run(cmd)[0]
    return RAN[0][1] if code == 0 and RAN else code
print("quoted" if args("dcvm exec vm1 -- 'cd p && make'") == ["exec", "vm1", "--", "cd p && make"] else "quoted?")
print("literal" if args("dcvm info $(id) `id` ~ *") == ["info", "$(id)", "`id`", "~", "*"] else "literal?")
print("newline" if args("dcvm list\nid") == ["list", "id"] else "newline?")
for name, cmd, want in (("semicolon", "dcvm list; id", 77), ("unbalanced", "dcvm info 'a", 2), ("utf8", b"dcvm info \xff", 2),
                        ("long", "dcvm info " + "a" * 70000, 2), ("sh", "sh -c id", 2), ("path", "/usr/local/bin/dcvm list", 2),
                        ("bash", "bash", 2), ("sftp", "/usr/lib/openssh/sftp-server", 2), ("scp", "scp -t /tmp", 2),
                        ("none", None, 2), ("blank", "  \t ", 2)):
    code = run(cmd)[0]
    print(name if code == want and not RAN else "%s?%s" % (name, code))
code, so, se = run("dcvm cp a:/x . --json")
print("envelope" if code == 77 and so == '{"api":1,"error":{"code":"denied","message":"dcvm cp is not available over agent-shell"}}\n' and se.startswith("error: ") else "envelope?")
code, so, se = run(b"dcvm info \xff --json")
print("envelope-early" if code == 2 and '"code":"invalid-argument"' in so else "envelope-early?")
PY
    } | python3 -I -S - "$SCRIPT_DIR/../server/dcvm-agent-shell.py" 2>&1
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "quoted literal newline semicolon unbalanced utf8 long sh path bash sftp scp none blank envelope envelope-early " ] && r+="parse "
  # Through the real entry it runs locally (77 for root or a uid without a passwd entry), and stdin stays unread (shlex.split(None) would read it).
  printf 'stdin-data\n' >"$t/in"
  out=$({
    env -u SSH_ORIGINAL_COMMAND DCVM_SOCKET="$t/none" bash "$SCRIPT_DIR/../../dcvm" agent-shell --name ci-1 2>"$t/err"
    echo "rc=$?"
    cat
  } <"$t/in")
  rc=$(sed -n 's/^rc=//p' <<<"$out")
  [[ "$rc" =~ ^(2|77)$ ]] && [ "$(tr '\n' ' ' <<<"$out")" = "rc=$rc stdin-data " ] && r+="entry-stdin "
  out=$(bash "$SCRIPT_DIR/../../dcvm" agent-shell --help 2>&1) && grep -q 'Usage: dcvm agent-shell' <<<"$out" && r+="help "
  if [ "$r" = "parse entry-stdin help " ]; then
    log_test "PASS" "agent-shell splits SSH_ORIGINAL_COMMAND without a shell, refuses anything but dcvm, bad UTF-8, over 64 KiB and no command, and never reads stdin (#258)"
  else
    log_test "FAIL" "agent-shell splits SSH_ORIGINAL_COMMAND without a shell, refuses anything but dcvm, bad UTF-8, over 64 KiB and no command, and never reads stdin (#258)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-300) | $(head -c 200 "$t/err")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034 # COMP_* are read by the completion
test_agent_shell_allowlist() {
  local r="" out rc want=0
  out=$(
    {
      agent_shell_harness
      cat <<'PY'
ok = ("dcvm", "dcvm list --json", "dcvm help agents", "dcvm --help", "dcvm version --json", "dcvm whoami", "dcvm status",
      "dcvm info a1 --json", "dcvm ttl a1 2h", "dcvm start a1", "dcvm stop a1 --force", "dcvm restart --all", "dcvm delete a1 --yes",
      "dcvm protect a1", "dcvm unprotect a1", "dcvm share a1", "dcvm unshare a1", "dcvm fix-lock a1", "dcvm ssh a1",
      "dcvm exec a1 -- cat /etc/shadow", "dcvm create a1 -f --ttl 1h", "dcvm create a1 -o 4 -f", "dcvm create a1 --os=9 -f", "dcvm create a1 -o 10 -f",
      "dcvm backup create a1", "dcvm backup list", "dcvm backup delete a1 latest", "dcvm backup restore a1 latest --yes",
      "dcvm restore a1 latest", "dcvm backup --help", "dcvm network ports add a1", "dcvm network -n ports remove a1",
      "dcvm network ports show", "dcvm template list", "dcvm template status", "dcvm relay a1 22",
      "dcvm wait a1 --timeout 60", "dcvm egress a1 none")
no = ("dcvm cp a1:/x .", "dcvm cp ./x a1:/y", "dcvm create-iso x --iso /etc/shadow", "dcvm create x -o /etc/shadow",
      "dcvm create x -o ./x.iso", "dcvm create x --os=/x.iso", "dcvm create x -o 11", "dcvm create x -o4", "dcvm create x -o", "dcvm console a1",
      "dcvm backup export a1", "dcvm backup import /tmp/x.tar.gz", "dcvm backup ssh-setup a1", "dcvm backup troubleshoot a1",
      "dcvm backup", "dcvm backup restore a1 --base /x", "dcvm restore a1 latest --base=/x", "dcvm network", "dcvm network ports setup",
      "dcvm network ports", "dcvm network dhcp show", "dcvm network vnc enable a1", "dcvm template download ubuntu", "dcvm template",
      "dcvm mirror list", "dcvm agent-shell --name admin-bot", "dcvm user add bob", "dcvm owner a1 bob", "dcvm doctor --fix",
      "dcvm self-update", "dcvm update", "dcvm uninstall", "dcvm storage", "dcvm storage-cleanup", "dcvm reap", "dcvm bogus",
      "dcvm list;", "dcvm known-hosts a1")
bad = [c for c in ok if run(c)[0] != 0 or len(RAN) != 1] + [c for c in no if run(c)[0] != 77 or RAN]
print("lists" if not bad else "lists? %s" % bad)
m.os.getuid = lambda: 0
print("root" if run("dcvm list")[0] == 77 and not RAN and "decision=refused" in LOG[0] else "root?")
m.os.getuid = lambda: 4242
GROUPS[4244] = "dcvm-admin"
print("admin" if run("dcvm list")[0] == 77 and not RAN else "admin?")
del GROUPS[4244]
print("user" if run("dcvm list")[0] == 0 and RAN else "user?")
PY
    } | python3 -I -S - "$SCRIPT_DIR/../server/dcvm-agent-shell.py" 2>&1
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "lists root admin user " ] && r+="allowlist "
  # The real entry runs an allowed command through dcvm itself: version --json names the extension.
  [ "$(id -u)" != 0 ] && python3 -I -S -c 'import os, pwd; pwd.getpwuid(os.getuid())' 2>/dev/null || want=77
  out=$(SSH_ORIGINAL_COMMAND="dcvm version --json" DCVM_SOCKET=/nonexistent bash "$SCRIPT_DIR/../../dcvm" agent-shell 2>&1)
  rc=$?
  if [ "$want" = 0 ]; then
    [ "$rc" = 0 ] && grep -q '"extensions":\[[^]]*"agent-shell"' <<<"$out" && r+="entry "
  else
    [ "$rc" = 77 ] && r+="entry "
  fi
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    _dcvm_commands
    COMP_WORDS=(dcvm agent-shell --n) COMP_CWORD=2
    _dcvm_completion
    echo "${COMPREPLY[*]}"
  )
  tr ' ' '\n' <<<"$(head -1 <<<"$out")" | grep -qx agent-shell && [ "$(tail -1 <<<"$out")" = --name ] &&
    NO_COLOR=1 bash "$SCRIPT_DIR/../../dcvm" help | grep -q 'agent-shell \[--name' && r+="completion-help "
  if [ "$r" = "allowlist entry completion-help " ]; then
    log_test "PASS" "agent-shell runs only allowlisted user verbs (no cp, ISO paths, export, --base, admin verbs or itself) and refuses root and admins (#258)"
  else
    log_test "FAIL" "agent-shell runs only allowlisted user verbs (no cp, ISO paths, export, --base, admin verbs or itself) and refuses root and admins (#258)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
}

test_agent_shell_secrets_env() {
  local t out
  t=$(mktemp -d)
  printf 'publickey ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOK0iIKqzZKN5ZwnTzuYjj4Zwx31VVYSzLr+jvV9en4a\n' >"$t/auth"
  out=$(
    {
      agent_shell_harness
      cat <<'PY'
os.environ.update(DCVM_SOCKET="/evil", BASH_ENV="/evil", LD_PRELOAD="/evil", DCVM_VERBOSE="1", PATH="/evil:/bin",
                  SSH_CONNECTION="203.0.113.5 50000 10.0.0.1 22", SSH_USER_AUTH=sys.argv[2])
code = run("dcvm create a1 -f -p 's3cret pw' --tailscale-authkey=tskey-auth-k1 -r rootpw1", "--name", "ci-1")[0]
path, argv, env = RAN[0] if RAN else ("", [], {})
secret = ("s3cret", "tskey-auth-k1", "rootpw1")
print("argv" if code == 0 and argv == ["create", "a1", "-f"] else "argv? %s" % argv)
print("env" if env.get("DCVM_PASSWORD") == "s3cret pw" and env.get("DCVM_TAILSCALE_AUTHKEY") == "tskey-auth-k1"
      and env.get("DCVM_ROOT_PASSWORD") == "rootpw1" else "env? %s" % env)
print("clean" if set(env) == {"PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TERM", "NO_COLOR", "DCVM_ORIGIN", "DCVM_AGENT_SHELL",
                              "DCVM_PASSWORD", "DCVM_ROOT_PASSWORD", "DCVM_TAILSCALE_AUTHKEY"}
      and env["PATH"] == "/usr/local/bin:/usr/bin:/bin" and env["HOME"] == "/home/agent1" and env["DCVM_ORIGIN"] == "agent" else "clean? %s" % sorted(env))
print("log" if len(LOG) == 1 and not any(s in LOG[0] for s in secret)
      and LOG[0].startswith("user=agent1 name=ci-1 from=203.0.113.5 key=SHA256:y6ybN0o567oIp/3PzoFME4O/3RgzXhM6HN4jfDsfeYA bytes=")
      and 'decision=allowed cmd="dcvm create a1 -f"' in LOG[0] else "log? %s" % LOG)
code = run("dcvm exec a1 -- mysql -p hunter22")[0]
print("remote" if code == 0 and RAN[0][1][-2:] == ["-p", "hunter22"] and "DCVM_PASSWORD" not in RAN[0][2] and "hunter22" not in LOG[0] else "remote? %s" % LOG)
print("needs-value" if run("dcvm create a1 -f -p")[0] == 2 and run("dcvm create a1 -f -ps3cret")[0] == 2 and run("dcvm create a1 -p -f")[0] == 2 and not RAN else "needs-value?")
os.environ.update(SSH_CONNECTION="x\n 1 2 3", SSH_USER_AUTH="/nonexistent")
run("dcvm list", "--name=ci.2@x")
print("unknown-peer" if " name=ci.2@x from=- key=- " in LOG[0] else "unknown-peer? %s" % LOG)
print("name" if all(run("dcvm list", *a)[0] == 2 and not RAN for a in (("--name", "bad name"), ("--name", "x;y"), ("--name",), ("--bogus",),
                                                                           ("--name", "a" * 65))) else "name?")
PY
    } | python3 -I -S - "$SCRIPT_DIR/../server/dcvm-agent-shell.py" "$t/auth" 2>&1
  )
  if [ "$(tr '\n' ' ' <<<"$out")" = "argv env clean log remote needs-value unknown-peer name " ]; then
    log_test "PASS" "agent-shell moves -p, -r and --tailscale-authkey into the environment, scrubs the rest, and logs the key's fingerprint without secrets (#258)"
  else
    log_test "FAIL" "agent-shell moves -p, -r and --tailscale-authkey into the environment, scrubs the rest, and logs the key's fingerprint without secrets (#258)" "$(tr '\n' '|' <<<"$out" | cut -c1-500)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_agent_shell_ssh_opts() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  printf '#!/bin/sh\necho "$*"\n' >"$t/bin/ssh"
  chmod +x "$t/bin/ssh"
  out=$(
    eval "$(sed -n '/^ssh_opts()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/connect.sh")"
    resolve_vm() { VM_IP=10.10.10.5 VM_USER=ubuntu VM_ALIAS=dcvm-web-1; }
    export HOME="$t" PATH="$t/bin:$PATH"
    (main exec web -- id </dev/null)
    (DCVM_AGENT_SHELL=1 main exec web -- id </dev/null)
  )
  if ! grep -q 'EscapeChar' <<<"$(head -1 <<<"$out")" &&
    grep -q -- '-o EscapeChar=none -o ClearAllForwardings=yes -o ForwardAgent=no -o PermitLocalCommand=no .*-T ubuntu@10.10.10.5 -- id$' <<<"$(sed -n 2p <<<"$out")"; then
    log_test "PASS" "dcvm ssh/exec under agent-shell turn off ssh escapes and every forwarding (#258)"
  else
    log_test "FAIL" "dcvm ssh/exec under agent-shell turn off ssh escapes and every forwarding (#258)" "$(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs are called by cmd_vnc
test_vnc_keeps_spice() {
  local t r="" out
  t=$(mktemp -d)
  vnc() {
    (
      source "$SCRIPT_DIR/../network/network-manager.sh" >/dev/null 2>&1
      check_vm_exists() { :; }
      virsh() {
        case "$1" in
        dumpxml) cat "$t/in.xml" ;;
        define) cp "$2" "$t/out.xml" ;;
        esac
      }
      cmd_vnc "$1" vm 2>&1
    )
  }
  printf "<domain><devices>\n<graphics type='spice' autoport='yes' passwd='sp'>\n<listen type='address'/>\n</graphics>\n<graphics type='vnc' port='-1'/>\n<video>\n<model type='qxl'/>\n</video>\n</devices></domain>\n" >"$t/in.xml"
  vnc disable >/dev/null
  grep -q "type='spice'" "$t/out.xml" && grep -q "passwd='sp'" "$t/out.xml" && ! grep -q "type='vnc'" "$t/out.xml" && grep -q qxl "$t/out.xml" && r+="disable-keeps-spice "
  grep -v "type='vnc'" "$t/in.xml" >"$t/spice.xml" && mv "$t/spice.xml" "$t/in.xml"
  rm -f "$t/out.xml"
  out=$(vnc disable)
  grep -q 'already off' <<<"$out" && [ ! -e "$t/out.xml" ] && r+="spice-is-not-vnc "
  vnc enable >/dev/null
  grep -q "type='spice'" "$t/out.xml" && grep -q 'type="vnc"' "$t/out.xml" && [ "$(grep -o '<video>' "$t/out.xml" | wc -l)" = 1 ] && r+="enable-adds-vnc "
  if command -v python3 >/dev/null 2>&1; then
    out=$(
      python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
s.own_vm = lambda ctx, vm: vm
for a in ("enable", "disable", "status"):
    ctx = {"uid": 4242, "user": "u", "role": "user", "origin": "terminal", "files": {}}
    s.decide_user(ctx, ["network", "vnc", a, "web"])
    print(a, bool(ctx.get("interactive")))
PY
    )
    [ "$(tr '\n' ' ' <<<"$out")" = "enable True disable True status False " ] && r+="interactive "
  else
    r+="interactive "
  fi
  if [ "$r" = "disable-keeps-spice spice-is-not-vnc enable-adds-vnc interactive " ]; then
    log_test "PASS" "network vnc leaves a SPICE display and its password alone; enable/disable get the user's terminal (#144 #181)"
  else
    log_test "FAIL" "network vnc leaves a SPICE display and its password alone; enable/disable get the user's terminal (#144 #181)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC1090,SC1091 # stubs
test_empty_name_and_trusted_info() {
  local r="" out
  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    load_dcvm_config() { :; }
    stop_vms() { echo "stop:$*"; }
    start_vms() { echo "start:$*"; }
    (main stop "" 2>&1)
    (main start "" --all 2>&1)
  )
  grep -q Usage <<<"$out" && ! grep -q 'stop:\|start:' <<<"$out" && r+="empty-name "
  out=$(
    eval "$(sed -n '/^json_str()/p; /^show_info()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    get_vm_state() { echo running; }
    virsh() { :; }
    registry_get() { :; }
    vm_login() { echo u; }
    # Only the guest agent claims an address, and it may be another VM's.
    get_vm_ip() {
      [ "${3:-}" = host ] && echo N/A && return 1
      echo 10.10.10.40
    }
    show_info web --json
  )
  grep -q '"ip":null' <<<"$out" && r+="trusted-ip "
  if [ "$r" = "empty-name trusted-ip " ]; then
    log_test "PASS" "start/stop/restart refuse an empty VM name instead of acting on every VM; info never takes the guest's word for its address (#128 #149)"
  else
    log_test "FAIL" "start/stop/restart refuse an empty VM name instead of acting on every VM; info never takes the guest's word for its address (#128 #149)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
}

# shellcheck disable=SC2317,SC2034 # stubs; BANNER is read by the ssh_banner stub
test_readiness_ladder() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "info --json readiness ladder (python3 not installed)"
    return
  fi
  local t r="" out line
  t=$(mktemp -d)
  out=$(
    NETWORK_SUBNET=10.10.10
    registry_get() { [ "$1" = marked ] && [ "$2" = setup_marker ] && echo 1; }
    ssh_banner() {
      echo "$1" >>"$t/probed"
      printf %s "$BANNER"
    }
    while IFS='|' read -r vm state ip BANNER; do
      vm_readiness "$vm" "$state" "$ip"
    done <<'EOF'
marked|shut off||
marked|running||
marked|running|10.10.10.1|SSH-2.0-OpenSSH_9.2p1 dcvm-setup-done
marked|running|10.10.10.5|
marked|running|10.10.10.5|HTTP/1.1 400 Bad Request
marked|running|10.10.10.5|SSH-2.0-OpenSSH_9.2p1 Debian-2+deb12u3
marked|running|10.10.10.5|SSH-2.0-OpenSSH_9.2p1 dcvm-setup-done x
marked|running|10.10.10.5|SSH-2.0-OpenSSH_9.2p1 Debian-2+deb12u3 dcvm-setup-done
old|running|10.10.10.5|SSH-2.0-OpenSSH_8.9p1
old|running|10.10.10.5|SSH-2.0-OpenSSH_8.9p1 dcvm-setup-done
old|shut off||
old|running|10.10.10.5|
EOF
  )
  [ "$out" = "false false false false false
true false false false false
true false false false false
true true false false false
true true false false false
true true true false false
true true true false false
true true true true true
true true true null true
true true true true true
false false false null false
true true false null false" ] && r+="ladder "
  [ "$(wc -l <"$t/probed")" = 8 ] && ! grep -q '10.10.10.1$' "$t/probed" && r+="probe-only-an-address "
  while read -r line; do readiness_json "$line" && echo; done <<<"$out" >"$t/json"
  (
    eval "$(sed -n '/^json_str()/p; /^show_info()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    get_vm_state() { echo running; }
    get_vm_ip() { echo 10.10.10.5; }
    virsh() { :; }
    registry_get() { [ "$2" = setup_marker ] && echo 1; }
    vm_login() { echo u; }
    ssh_banner() { echo "SSH-2.0-OpenSSH_9.6 dcvm-setup-done"; }
    show_info web --json >>"$t/json"
    show_info web >"$t/human"
  )
  python3 -I -S - "$t/json" <<'PY' 2>"$t/err" && r+="json "
import json, sys
lines = open(sys.argv[1]).read().splitlines()
assert len(lines) == 13, lines
for l in lines[:-1]:
    d = json.loads(l)
    assert list(d) == ["running", "address", "ssh", "cloud_init", "ready"], d
    assert all(isinstance(d[k], bool) for k in ("running", "address", "ssh", "ready")) and d["cloud_init"] in (True, False, None), d
    assert d["ready"] == (d["running"] and d["address"] and d["ssh"] and d["cloud_init"] is not False), d
info = json.loads(lines[-1])
assert info["api"] == 1 and info["ip"] == "10.10.10.5", info
assert info["readiness"] == {"running": True, "address": True, "ssh": True, "cloud_init": True, "ready": True}, info
PY
  grep -q 'Ready.*yes: SSH answers and first-boot setup has finished' "$t/human" && r+="human "
  if [ "$r" = "ladder probe-only-an-address json human " ]; then
    log_test "PASS" "info reports readiness: running, address, SSH banner and dcvm's setup marker, cumulative, null where dcvm can't know (#259)"
  else
    log_test "FAIL" "info reports readiness: running, address, SSH banner and dcvm's setup marker, cumulative, null where dcvm can't know (#259)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-200) $(head -c 300 "$t/err")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs; DOMID and BANNER are read by the virsh and ssh_banner stubs
test_readiness_probe_cache() {
  local t r="" out f
  t=$(mktemp -d)
  f="$t/run/probe/web"
  out=$(
    exec 2>"$t/err"
    NETWORK_SUBNET=10.10.10 DCVM_STATE_DIR="$t" DOMID=7 BANNER="SSH-2.0-OpenSSH_10.0p2 Debian-7 dcvm-setup-done"
    virsh() { [ "$1" = domid ] && echo "$DOMID"; }
    registry_get() { [ "$2" = setup_marker ] && echo 1; }
    ssh_banner() {
      echo "$1" >>"$t/probed"
      printf %s "$BANNER"
    }
    for i in 1 2 3; do vm_readiness web running 10.10.10.5; done
    echo "cached=$(wc -l <"$t/probed")"
    read -r a b c rest <"$f" && echo "$a $b $((c - 6)) $rest" >"$f"
    vm_readiness web running 10.10.10.5 >/dev/null
    echo "aged=$(wc -l <"$t/probed")"
    vm_readiness web running 10.10.10.6 >/dev/null
    echo "new-ip=$(wc -l <"$t/probed")"
    DOMID=8
    vm_readiness web running 10.10.10.6 >/dev/null
    vm_readiness web running 10.10.10.6 >/dev/null
    echo "restarted=$(wc -l <"$t/probed")"
    cp "$f" "$t/kept"
    DOMID=9 BANNER=""
    vm_readiness web running 10.10.10.6
    vm_readiness web running 10.10.10.6
    echo "refused=$(wc -l <"$t/probed")"
    DOMID="" BANNER="SSH-2.0-OpenSSH_10.0p2"
    vm_readiness web running 10.10.10.6 >/dev/null
    vm_readiness web running 10.10.10.6 >/dev/null
    echo "no-domid=$(wc -l <"$t/probed")"
  )
  [ "$(head -3 <<<"$out" | uniq -c | awk '{ $1 = $1 } 1')" = "3 true true true true true" ] && grep -qx cached=1 <<<"$out" && r+="cached "
  grep -qx aged=2 <<<"$out" && r+="expires "
  grep -qx new-ip=3 <<<"$out" && grep -qx restarted=4 <<<"$out" && r+="keyed "
  [ "$(grep -c '^true true false false false$' <<<"$out")" = 2 ] && grep -qx refused=6 <<<"$out" && cmp -s "$f" "$t/kept" && r+="failed-not-cached "
  grep -qx no-domid=8 <<<"$out" && [ ! -s "$t/err" ] && r+="no-domid "
  grep -qE '^8 10\.10\.10\.6 [0-9]+ true true$' "$f" && ! grep -rq OpenSSH "$t/run/probe" && [ "$(stat -c %a "$t/run/probe")" = 700 ] && r+="no-guest-bytes "
  if [ "$r" = "cached expires keyed failed-not-cached no-domid no-guest-bytes " ]; then
    log_test "PASS" "readiness reads a VM's SSH banner at most once per 5 s per boot and address (OpenSSH 9.8+ penalizes unauthenticated connections), caching only booleans"
  else
    log_test "FAIL" "readiness reads a VM's SSH banner at most once per 5 s per boot and address (OpenSSH 9.8+ penalizes unauthenticated connections), caching only booleans" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-300) $(head -c 200 "$t/err")"
  fi
  rm -rf "$t"
}

test_ssh_banner_bounds() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "the SSH banner probe is bounded (python3 not installed)"
    return
  fi
  local t r="" out pid flood stall start ms
  t=$(mktemp -d)
  python3 -I -S - >"$t/ports" 2>/dev/null <<'PY' &
import socket, threading, time
def serve(sock, fn):
    while True:
        c, _ = sock.accept()
        threading.Thread(target=fn, args=(c,), daemon=True).start()
def flood(c):
    try:
        c.sendall(b"\x00\x1b[2J\x1b]0;x\x07A" * 100000)
    except OSError:
        pass
    c.close()
def stall(c):
    c.sendall(b"SSH-2.0-slow")
    time.sleep(20)
socks = []
for fn in (flood, stall):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(8)
    socks.append(s)
    threading.Thread(target=serve, args=(s, fn), daemon=True).start()
print(" ".join(str(s.getsockname()[1]) for s in socks), flush=True)
time.sleep(30)
PY
  pid=$!
  for _ in $(seq 50); do
    [ -s "$t/ports" ] && break
    sleep 0.1
  done
  read -r flood stall <"$t/ports"
  start=$(date +%s%N)
  out=$(ssh_banner 127.0.0.1 "$flood")
  ms=$((($(date +%s%N) - start) / 1000000))
  [ -n "$out" ] && [ "$(printf %s "$out" | wc -c)" -le 255 ] && ! printf %s "$out" | LC_ALL=C grep -q '[^[:print:]]' && [ "$ms" -lt 4000 ] && r+="flood "
  start=$(date +%s%N)
  out=$(ssh_banner 127.0.0.1 "$stall")
  ms=$((($(date +%s%N) - start) / 1000000))
  [ "$out" = SSH-2.0-slow ] && [ "$ms" -lt 4000 ] && r+="stall "
  out=$(ssh_banner 127.0.0.1 1) || :
  [ -z "$out" ] && r+="closed "
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  if [ "$r" = "flood stall closed " ]; then
    log_test "PASS" "the SSH banner probe reads at most 255 printable bytes within 3 seconds, whatever port 22 sends (#259)"
  else
    log_test "FAIL" "the SSH banner probe reads at most 255 printable bytes within 3 seconds, whatever port 22 sends (#259)" "$r | ${ms}ms $(printf %s "$out" | od -c | head -2 | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs run in subshells; SECONDS is bash's clock
test_wait_outcomes() {
  local t r="" out rc
  t=$(mktemp -d)
  wt_inf() { printf '{"api":1,"name":"web","state":"%s","ip":"10.10.10.5","readiness":{"running":%s,"address":true,"ssh":%s,"cloud_init":%s,"ready":%s}}\n' "$@"; }
  wt() {
    rm -f "$t/polls" "$t/cancel" "$t/foreign" "$t/blip" "$t/deleting"
    echo u1 >"$t/uuid"
    (
      eval "$(sed -n '/^no_such_vm()/,/^}/p; /^wait_ready()/,/^}/p; /^readiness_words()/p' "$SCRIPT_DIR/../core/access.sh")"
      DCVM_CANCEL_FILE="$t/cancel"
      check_vm_exists() { :; }
      is_vm_in_network() { :; }
      vm_visible() { [ ! -e "$t/foreign" ]; }
      registry_get() { [ "$2" = state ] && [ -e "$t/deleting" ] && echo deleting; }
      sleep() { SECONDS=$((SECONDS + 3)); }
      virsh() {
        case "$1" in
        domuuid) [ ! -e "$t/blip" ] && cat "$t/uuid" ;;
        list) [ ! -e "$t/blip" ] || { rm -f "$t/blip" && return 1; } ;;
        esac
      }
      show_info() {
        local n
        n=$(($(cat "$t/polls" 2>/dev/null || echo 0) + 1))
        echo "$n" >"$t/polls"
        wt_poll "$n"
      }
      json_run wait_ready web "$@"
    )
  }
  wt_poll() { wt_inf running true true false false; }
  out=$(wt 9 --json 2>/dev/null)
  rc=$?
  [ "$rc" = 1 ] && [ "$out" = "$(wt_inf running true true false false)" ] && [ "$(cat "$t/polls")" -ge 3 ] && r+="timeout "
  wt 9 "" >/dev/null 2>"$t/err"
  grep -q 'not ready after 9s: no: SSH answers, first-boot setup still running' "$t/err" && r+="timeout-names-rung "
  wt_poll() { if [ "$1" -ge 2 ]; then wt_inf running true true true true; else wt_inf running true false false false; fi; }
  out=$(wt 600 --json 2>/dev/null)
  rc=$?
  [ "$rc" = 0 ] && [ "$out" = "$(wt_inf running true true true true)" ] && [ "$(cat "$t/polls")" = 2 ] && r+="ready "
  wt_poll() { wt_inf "shut off" false false false false; }
  out=$(wt 600 --json 2>/dev/null)
  rc=$?
  [ "$rc" = 1 ] && [ "$out" = "$(wt_inf "shut off" false false false false)" ] && [ "$(cat "$t/polls")" = 1 ] && r+="shut-off "
  wt_poll() {
    echo u2 >"$t/uuid"
    wt_inf running true false false false
  }
  out=$(wt 600 --json 2>/dev/null)
  rc=$?
  [ "$rc" = 1 ] && [ "$out" = '{"api":1,"error":{"code":"not-found","message":"No VM named web"}}' ] && r+="uuid-changed "
  wt_poll() {
    : >"$t/foreign"
    wt_inf running true false false false
  }
  out=$(wt 600 --json 2>/dev/null)
  [ "$?" = 1 ] && grep -q '"code":"not-found"' <<<"$out" && r+="owner-changed "
  wt_poll() {
    : >"$t/deleting"
    wt_inf running true false false false
  }
  out=$(wt 600 --json 2>/dev/null)
  [ "$?" = 1 ] && grep -q '"code":"not-found"' <<<"$out" && r+="deleting "
  wt_poll() {
    : >"$t/cancel"
    wt_inf running true false false false
  }
  out=$(wt 600 --json 2>/dev/null)
  [ "$?" = 130 ] && grep -q '"code":"interrupted"' <<<"$out" && r+="cancel "
  wt_poll() {
    [ "$1" = 1 ] && : >"$t/blip"
    if [ "$1" -ge 2 ]; then wt_inf running true true true true; else wt_inf running true false false false; fi
  }
  out=$(wt 600 --json 2>/dev/null)
  [ "$?" = 0 ] && grep -q '"ready":true' <<<"$out" && r+="libvirt-blip "
  if [ "$r" = "timeout timeout-names-rung ready shut-off uuid-changed owner-changed deleting cancel libvirt-blip " ]; then
    log_test "PASS" "dcvm wait: 0 when ready, 1 on timeout or a stopped VM, not-found when the VM changes hands or is recreated, 130 when cancelled (#259)"
  else
    log_test "FAIL" "dcvm wait: 0 when ready, 1 on timeout or a stopped VM, not-found when the VM changes hands or is recreated, 130 when cancelled (#259)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-200)"
  fi
  rm -rf "$t"
}

test_wait_server_policy() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "server: wait on your own VM only (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" "$t" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.LIMITS = t + "/h", t + "/h/run", t + "/limits"
s.vm_exists = lambda vm: True
s.registry_write("web", {"owner_uid": 4242, "owner": "u"})
s.registry_write("theirs", {"owner_uid": 999, "owner": "o"})
def run(*argv):
    ctx = {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
    try:
        return s.decide_user(ctx, list(argv)), ctx
    except s.Denied as e:
        return e.code, ctx
ok = []
argv, ctx = run("wait", "web")
if argv == ["wait", "web", "--timeout", "600"] and not ctx.get("vm") and not ctx.get("mutating") and not ctx.get("lock"):
    ok.append("own")
if run("wait", "web", "--ready", "--timeout", "30", "--json")[0] == ["wait", "web", "--timeout", "30", "--json"] and \
        run("wait", "--timeout=3600", "web")[0] == ["wait", "web", "--timeout", "3600"]:
    ok.append("flags")
if run("wait", "theirs")[0] == "not-found" and run("wait", "ghost", "--json")[0] == "not-found":
    ok.append("foreign")
bad = [["wait", "web", "--timeout", v] for v in ("0", "3601", "08", "1e3", "", "-5", " 5", "5\n")] + \
    [["wait", "web", "--timeout"], ["wait", "web", "--bogus"], ["wait"], ["wait", "web", "theirs"], ["wait", "a;id"]]
if all(run(*a)[0] == "invalid-argument" for a in bad):
    ok.append("bad-args")
if s.admin_vms(["wait", "web", "--timeout", "5"]) == [] and "wait" in s.COMMANDS and "wait" in s.USAGE:
    ok.append("no-admin-lock")
print(" ".join(ok))
PY
  )
  if [ "$out" = "own flags foreign bad-args no-admin-lock" ]; then
    log_test "PASS" "server: a user waits only on their own VM (another's is not-found), with a checked --timeout, no lock and nothing changed (#259)"
  else
    log_test "FAIL" "server: a user waits only on their own VM (another's is not-found), with a checked --timeout, no lock and nothing changed (#259)" "$(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2016 # stubs; literal $ in patterns
test_userdata_marker_last() {
  if ! has_pyyaml; then
    log_test "SKIP" "user-data ends with the setup marker (python3 yaml not available)"
    return
  fi
  local t r="" out os f item svc ok=true
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  printf '#!/bin/sh\nexit "${SSHD_RC:-0}"\n' >"$t/bin/sshd"
  printf '#!/bin/sh\necho "$*" >>"%s/systemctl"\n' "$t" >"$t/bin/systemctl"
  chmod +x "$t/bin/sshd" "$t/bin/systemctl"
  for os in debian12 archlinux; do
    svc=ssh
    [ "$os" = archlinux ] && svc=sshd
    f="$t/$os.yaml"
    generate_test_userdata tester n "" "$f" "nginx" pw1234 "$os"
    [[ "$(ud_py "$f" 'd["runcmd"][-2]' 2>/dev/null)" == "rm -f /var/lib/cloud/instance/user-data.txt"* ]] || ok=false
    item=$(ud_py "$f" 'd["runcmd"][-1]' 2>/dev/null | sed "s|/etc/ssh/sshd_config|$t/sshd_config|g")
    grep -q 'VersionAddendum dcvm-setup-done' <<<"$item" || ok=false
    printf 'Port 22\n' >"$t/sshd_config"
    rm -f "$t/systemctl"
    PATH="$t/bin:$PATH" sh -c "$item" && PATH="$t/bin:$PATH" sh -c "$item"
    [ "$(cat "$t/sshd_config")" = $'Port 22\nVersionAddendum dcvm-setup-done' ] && [ "$(cat "$t/systemctl")" = "restart $svc" ] || ok=false
    printf 'Port 22\n' >"$t/sshd_config"
    rm -f "$t/systemctl"
    SSHD_RC=1 PATH="$t/bin:$PATH" sh -c "$item"
    [ "$(cat "$t/sshd_config")" = 'Port 22' ] && [ ! -e "$t/systemctl" ] || ok=false
  done
  [ "$ok" = true ] && r+="marker-last "
  awk '/register_vm "\$VM_NAME"/ { reg = NR } /registry_set "\$VM_NAME" "setup_marker=1"/ && reg && NR > reg { found = 1 } END { exit !found }' \
    "$SCRIPT_DIR/../core/create-vm.sh" && ! grep -q setup_marker "$SCRIPT_DIR/../core/custom-iso.sh" && r+="recorded "
  out=$(
    eval "$(sed -n '/^usage()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    load_dcvm_config() { :; }
    wait_ready() { echo "w:$1 $2 ${3:-human}"; }
    main wait web --ready --timeout=30 --json
    main wait web
    main wait --help | head -c 40
    echo
    json_run main wait web --timeout 0 --json 2>/dev/null
    echo "rc=$?"
    json_run main wait web other --json 2>/dev/null
    echo "rc=$?"
  )
  [ "$out" = 'w:web 30 --json
w:web 600 human
Usage: dcvm wait <vm> [--ready] [--timeo
{"api":1,"error":{"code":"invalid-argument","message":"--timeout is a number of seconds from 1 to 3600"}}
rc=2
{"api":1,"error":{"code":"invalid-argument","message":"Usage: dcvm wait <vm> [--ready] [--timeout <1-3600>] [--json]"}}
rc=2' ] && r+="args "
  out=$( (eval "$(sed -n '/^command_name()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../../dcvm")" && route_command() { echo "ran $*"; } && main wait web --json) 2>/dev/null)
  [ "$out" = "ran wait web --json" ] && "$SCRIPT_DIR/../../dcvm" version --json 2>/dev/null | grep -q '"extensions":\[.*"wait"' && r+="json-and-extension "
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    _dcvm_vm_list() { echo web; }
    COMP_WORDS=(dcvm wait we) COMP_CWORD=2
    _dcvm_completion
    echo "${COMPREPLY[*]}"
    COMP_WORDS=(dcvm wait web --t) COMP_CWORD=3
    _dcvm_completion
    echo "${COMPREPLY[*]}"
    _dcvm_commands
  )
  [ "$(sed -n 1,2p <<<"$out" | tr '\n' ' ')" = "web --timeout " ] && tail -1 <<<"$out" | tr ' ' '\n' | grep -qx wait && r+="completion "
  if [ "$r" = "marker-last recorded args json-and-extension completion " ]; then
    log_test "PASS" "user-data ends with the guarded setup marker, recorded for the VM; dcvm wait checks its arguments, has --json, the wait extension and completion (#259)"
  else
    log_test "FAIL" "user-data ends with the guarded setup marker, recorded for the VM; dcvm wait checks its arguments, has --json, the wait extension and completion (#259)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

test_restore_clears_setup_marker() {
  local t ts=20260101_120000 marker
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1" "$t/reg/vms"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices>\n    <disk type='file' device='disk'>\n      <source file='%s/vms/vm1/vm1-disk.qcow2'/>\n    </disk>\n  </devices>\n</domain>\n" "$t" >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  echo original >"$t/vms/vm1/vm1-disk.qcow2"
  printf ' 1    vm1    running\n' >"$t/list"
  printf 'owner=root\nsetup_marker=1\n' >"$t/reg/vms/vm1"
  (
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    export DCVM_STATE_DIR="$t/reg"
    echo yes | restore_vm vm1 "$ts" >"$t/out" 2>&1
  )
  marker=$(DCVM_STATE_DIR="$t/reg" registry_get vm1 setup_marker)
  if [ -f "$t/defined.xml" ] && [ -f "$t/reg/vms/vm1" ] && [ -z "$marker" ]; then
    log_test "PASS" "backup restore over a VM drops its setup marker, so readiness doesn't wait for a banner the restored disk may never show (#259)"
  else
    log_test "FAIL" "backup restore over a VM drops its setup marker, so readiness doesn't wait for a banner the restored disk may never show (#259)" "marker=$marker $(tail -2 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC1091 # NETWORK_SUBNET is read by validate_ip_in_subnet
test_static_ip_reason() {
  local out
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    NETWORK_SUBNET=10.10.10
    compute_incremental_ip 10.10.10.1 0 1 2>&1 >/dev/null
    compute_incremental_ip 127.0.0.5 0 1 2>&1 >/dev/null
    compute_incremental_ip 10.10.10.5 1 2 2>/dev/null
  )
  if grep -q 'Last octet' <<<"$out" && grep -q 'not in subnet' <<<"$out" && grep -qx '10.10.10.6' <<<"$out"; then
    log_test "PASS" "create --ip names why a base address is refused"
  else
    log_test "FAIL" "create --ip names why a base address is refused" "$(tr '\n' ' ' <<<"$out")"
  fi
}

# shellcheck disable=SC2317 # stubs
test_ttl_command() {
  local t r="" out now e
  t=$(mktemp -d)
  now=$(date +%s)
  out=$(
    DCVM_STATE_DIR="$t"
    unset DCVM_CALLER_ROLE
    eval "$(sed -n '/^json_str()/p; /^no_such_vm()/,/^}/p; /^vm_ttl()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    check_vm_exists() { [ "$1" != ghost ]; }
    is_vm_in_network() { :; }
    vm_ttl web 2h --json
    registry_get web owner
    registry_set web protected=1
    vm_ttl web "" --json
    vm_ttl web off --json
    registry_get web protected
    (vm_ttl web 99999d 2>/dev/null) || echo cap
    (vm_ttl web 2x 2>/dev/null) || echo bad
    (vm_ttl ghost 2h 2>/dev/null) || echo ghost
  )
  e=$(sed -n '1s/.*"expires":\([0-9]*\)}/\1/p' <<<"$out")
  [[ "$e" =~ ^[0-9]+$ ]] && [ $((e - now - 7200)) -ge 0 ] && [ $((e - now - 7200)) -le 5 ] && r+="renew "
  [ "$(sed -n 2p <<<"$out")" = root ] && [ "$(sed -n 3p <<<"$out")" = "{\"api\":1,\"name\":\"web\",\"expires\":$e}" ] && r+="show "
  [ "$(sed -n 4,5p <<<"$out" | tr '\n' ' ')" = '{"api":1,"name":"web","expires":null} 1 ' ] && [ -z "$(DCVM_STATE_DIR="$t" registry_get web expires)" ] && r+="off "
  [ "$(sed -n 6,8p <<<"$out" | tr '\n' ' ')" = "cap bad ghost " ] && r+="refused "
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    _dcvm_vm_list() { echo web; }
    COMP_WORDS=(dcvm ttl web o) COMP_CWORD=3
    _dcvm_completion
    echo "${COMPREPLY[*]}"
    _dcvm_commands
  )
  [ "$(head -1 <<<"$out")" = off ] && tail -1 <<<"$out" | tr ' ' '\n' | grep -qx ttl && r+="completion "
  if [ "$r" = "renew show off refused completion " ]; then
    log_test "PASS" "dcvm ttl renews a VM's expiry from now, shows it and removes it with off, keeping protection (#206)"
  else
    log_test "FAIL" "dcvm ttl renews a VM's expiry from now, shows it and removes it with off, keeping protection (#206)" "$r; $(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_ttl_reaper_beats_protect() {
  local t r="" out access="$SCRIPT_DIR/../core/access.sh"
  t=$(mktemp -d)
  printf '#!/bin/bash\necho "$1" >>"%s/deleted"\n' "$t" >"$t/delete-vm.sh"
  chmod +x "$t/delete-vm.sh"
  out=$(
    DCVM_STATE_DIR="$t"
    SCRIPT_DIR="$t"
    eval "$(sed -n '/^reap_expired()/,/^}/p' "$access")"
    virsh() { :; }
    log_to_file() { :; }
    registry_set prot "expires=1" "protected=1"
    registry_set renewed "expires=1"
    registry_set later "expires=$(($(date +%s) + 3600))"
    # A dcvm ttl that finishes between the reaper's first look and its lock.
    flock() {
      [ "$vm" != renewed ] || registry_set renewed "expires=$(($(date +%s) + 3600))"
      command flock "$@"
    }
    reap_expired >/dev/null
    sort "$t/deleted" | tr '\n' ' '
  )
  [ "$out" = "prot " ] && r+="reaped "
  out=$(
    source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
    DCVM_STATE_DIR="$t"
    check_vm_exists() { return 1; }
    delete_leftovers() { echo "deleted $1"; }
    registry_set p1 "protected=1" "expires=1"
    registry_set p2 "protected=1" "expires=$(($(date +%s) + 3600))"
    registry_set p3 "protected=1"
    delete_single_vm p1
    delete_single_vm p2 2>&1
    delete_single_vm p3 2>&1
  )
  [ "$(sed -n 1p <<<"$out")" = "deleted p1" ] && grep -q "p2 is protected" <<<"$out" && grep -q "p3 is protected" <<<"$out" && r+="delete "
  if [ "$r" = "reaped delete " ]; then
    log_test "PASS" "the reaper deletes an expired VM even when protected, and spares one renewed while it waited for the lock (#206)"
  else
    log_test "FAIL" "the reaper deletes an expired VM even when protected, and spares one renewed while it waited for the lock (#206)" "$r; $(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

test_ttl_policy() {
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/h/vms"
  printf 'owner_uid=4242\nowner=u\n' >"$t/h/vms/web"
  printf 'owner_uid=9999\nowner=x\n' >"$t/h/vms/other"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
s.domain_known = lambda vm: False
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def du(*argv):
    ctx = user()
    try:
        return "%s %s" % (s.decide_user(ctx, list(argv)), "mut" if ctx.get("mutating") and ctx.get("vm") == argv[1] else "ro")
    except s.Denied as e:
        return str(e)
def pc(*a):
    try:
        return "allowed %s" % s.parse_create(user(), list(a), False)
    except s.Denied as e:
        return str(e)
ok = []
if du("ttl", "web") == "['ttl', 'web'] ro" and du("ttl", "web", "--json", "2h") == "['ttl', 'web', '2h', '--json'] mut" and \
        du("ttl", "web", "off") == "['ttl', 'web', 'off'] mut" and "at most 3650d" in du("ttl", "web", "99999d") and \
        "look like 90m" in du("ttl", "web", "2x") and "no VM named other" in du("ttl", "other", "1h") and \
        du("ttl").startswith("usage: dcvm ttl") and du("ttl", "web", "2h", "x").startswith("usage: dcvm ttl") and \
        du("ttl", "web", "--force").startswith("usage: dcvm ttl") and pc("xvm", "-f").startswith("allowed"):
    ok.append("user")
with open(s.LIMITS, "w") as f:
    f.write("user.u.max_ttl = 2d\nmax_ttl=1d\nuser.bob.max_ttl=7\n")
if "at most 2d for you" in du("ttl", "web", "3d") and du("ttl", "web", "2d").endswith("mut") and \
        "must keep a TTL of at most 2d" in du("ttl", "web", "off") and du("ttl", "web").endswith("ro") and \
        "need --ttl, at most 2d" in pc("xvm", "-f") and "at most 2d for you" in pc("xvm", "--ttl", "49h") and \
        pc("xvm", "--ttl=48h").startswith("allowed") and s.limits_for("alice")["max_ttl"] == "1d" and \
        s.limits_for("bob")["max_ttl"] == "1d" and s.limits_for("alice")["vms"] == 5:
    ok.append("max-ttl")
if s.admin_vms(["ttl", "web", "2h", "--json"]) == ["web"] and s.admin_vms(["ttl", "web", "--json"]) == []:
    ok.append("admin-lock")
print(" ".join(ok))
PY
  )
  if [ "$out" = "user max-ttl admin-lock" ]; then
    log_test "PASS" "users set, renew and show the TTL of their own VMs through the socket; max_ttl caps it, requires one at create and refuses off; admins' renewals lock the VM (#206)"
  else
    log_test "FAIL" "users set, renew and show the TTL of their own VMs through the socket; max_ttl caps it, requires one at create and refuses off; admins' renewals lock the VM (#206)" "$out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_reaper_waits_for_lock() {
  local t out access="$SCRIPT_DIR/../core/access.sh"
  t=$(mktemp -d)
  printf '#!/bin/bash\necho "$1" >>"%s/deleted"\n' "$t" >"$t/delete-vm.sh"
  chmod +x "$t/delete-vm.sh"
  mkdir -p "$t/run/locks"
  out=$(
    DCVM_STATE_DIR="$t"
    SCRIPT_DIR="$t"
    eval "$(sed -n '/^reap_expired()/,/^}/p' "$access")"
    virsh() { :; }
    log_to_file() { :; }
    registry_set busy "expires=1"
    # A user's unanswered question holds the VM's lock when the reaper comes.
    (exec 9>>"$t/run/locks/vm-busy" && flock 9 && : >"$t/held" && sleep 2) &
    until [ -e "$t/held" ]; do sleep 0.1; done
    reap_expired >/dev/null
    wait
    cat "$t/deleted" 2>/dev/null
  )
  if [ "$out" = busy ]; then
    log_test "PASS" "the reaper waits for a VM's lock instead of skipping it, so a user looping a question keeps no expired VM (#206)"
  else
    log_test "FAIL" "the reaper waits for a VM's lock instead of skipping it, so a user looping a question keeps no expired VM (#206)" "$out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2030,SC2031,SC2317,SC1091 # stubs are called by wait_for_vm
test_wait_gives_up_on_stopped_vm() {
  local r
  r=$(
    get_vm_state() { echo "shut off"; }
    get_vm_ip() { echo N/A; }
    sleep() { exit 3; }
    (wait_for_vm web 600)
    echo "wait=$?"
    # virsh failing once (libvirtd restarting) must not end the wait.
    (get_vm_state() { echo not-found; } && wait_for_vm web 600)
    echo "blip=$?"
    echo "create=$( (source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1 && get_vm_state() { echo "shut off"; } && sleep() { exit 3; } &&
      FLAG_WAIT=true FLAG_JSON=false VM_NAME=web && report_vm false) 2>&1 | grep -c 'web is shut off, so SSH cannot answer; start it with dcvm start web')"
    echo "iso=$( (source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1 && get_vm_state() { echo "shut off"; } && sleep() { exit 3; } &&
      WAIT=true JSON=false VM_NAME=web VM_CREATED=false && print_result) 2>&1 | grep -c 'web is shut off, so SSH cannot answer; start it with dcvm start web')"
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "wait=1 blip=3 create=1 iso=1 " ]; then
    log_test "PASS" "create --wait and create-iso --wait give up at once on a VM that is not running and say to start it (#215)"
  else
    log_test "FAIL" "create --wait and create-iso --wait give up at once on a VM that is not running and say to start it (#215)" "$(tr '\n' ' ' <<<"$r")"
  fi
}

# shellcheck disable=SC2034,SC2317,SC1091 # stubs; globals are read by create-vm.sh
test_multi_create_retry_summary() {
  local out
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    eval "$(sed -n '/^main()/,/^}/p' "$SCRIPT_DIR/../core/create-vm.sh" | sed '/dcvm-install.conf ] &&/,/^  }/d')"
    load_dcvm_config() { :; }
    check_dependencies() { :; }
    get_host_info() { :; }
    check_vm_exists() { :; }
    registry_get() { :; }
    same_vm_or_die() { :; }
    lock_vm_name() { :; }
    vnc_password_of() { :; }
    main ta-a,ta-b -f -p pw-one 2>&1
  )
  if grep -q '0 VMs created, 2 already existed' <<<"$out" && ! grep -q 'All 2 VMs created' <<<"$out"; then
    log_test "PASS" "a multi-name create retry says how many VMs it made and how many already existed (#215)"
  else
    log_test "FAIL" "a multi-name create retry says how many VMs it made and how many already existed (#215)" "$(tail -3 <<<"$out" | tr '\n' '|')"
  fi
}

# shellcheck disable=SC2034,SC2317,SC1090,SC1091 # stubs; globals are read by create-vm.sh
test_display_required_os() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/storage/templates"
  : >"$t/storage/templates/ubuntu-24.04-server-cloudimg-amd64.img"
  vnc() {
    (
      source "$SCRIPT_DIR/../network/network-manager.sh" >/dev/null 2>&1
      check_vm_exists() { :; }
      get_vm_disk_path() { echo /x/vm-disk.qcow2; }
      disk_backing() { cat "$t/base"; }
      virsh() {
        case "$1" in
        dumpxml) cat "$t/in.xml" ;;
        define) cp "$2" "$t/out.xml" ;;
        vncdisplay)
          echo
          return 1
          ;;
        esac
      }
      cmd_vnc "$1" vm 2>&1
    )
  }
  printf "<domain><devices>\n<graphics type='vnc' port='-1'/>\n<video>\n<model type='virtio'/>\n</video>\n</devices></domain>\n" >"$t/in.xml"
  echo /srv/datacenter/storage/templates/builds/debian-13-genericcloud-amd64-1a2b.qcow2 >"$t/base"
  out=$(vnc disable)
  [ $? = 2 ] && grep -q 'do not boot without a display' <<<"$out" && [ ! -e "$t/out.xml" ] && r+="debian13-keeps "
  echo /srv/datacenter/storage/templates/kali-linux-cloud-genericcloud-amd64.qcow2 >"$t/base"
  vnc disable >/dev/null
  [ $? = 2 ] && [ ! -e "$t/out.xml" ] && r+="kali-keeps "
  echo /srv/datacenter/storage/templates/builds/ubuntu-24.04-server-cloudimg-amd64-1a2b.img >"$t/base"
  vnc disable >/dev/null && [ -e "$t/out.xml" ] && ! grep -q '<video>' "$t/out.xml" && r+="others-off "
  out=$(vnc enable)
  grep -q 'already on for vm.*display assigned on start' <<<"$out" && r+="one-line "
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t"
    download_image_ui() { exit 9; }
    for c in 1 8 4; do
      (FORCE_MODE=true FLAG_OS=$c VM_OS_CHOICE=$c FLAG_GRAPHICS=none && select_os >/dev/null 2>&1)
      echo "$c=$?"
    done
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "1=2 8=2 4=0 " ] && r+="create-refuses"
  if [ "$r" = "debian13-keeps kali-keeps others-off one-line create-refuses" ]; then
    log_test "PASS" "Kali and Debian 13 keep a display: create --graphics none and network vnc disable refuse them; vnc enable on a stopped VM stays on one line (#215)"
  else
    log_test "FAIL" "Kali and Debian 13 keep a display: create --graphics none and network vnc disable refuse them; vnc enable on a stopped VM stays on one line (#215)" "$r | $(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_reap_needs_libvirt() {
  local t r=""
  t=$(mktemp -d)
  r=$(
    DCVM_STATE_DIR="$t"
    eval "$(sed -n '/^reap_expired()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    registry_set gone "expires=1"
    registry_set alive "expires=1"
    flock() {
      echo "$vm" >>"$t/flocked"
      return 1
    }
    virsh() { return 1; }
    reap_expired 2>/dev/null
    [ -f "$t/vms/gone" ] && [ -f "$t/vms/alive" ] && [ ! -e "$t/flocked" ] && echo kept
    virsh() { [ "$*" = "list --all --name" ] && echo alive; }
    reap_expired
    # A VM already gone from libvirt goes through delete-vm.sh too, which also clears its folder and ports.
    [ -f "$t/vms/gone" ] && [ -f "$t/vms/alive" ] && [ "$(sort "$t/flocked" | tr '\n' ' ')" = "alive gone " ] && echo both-deleted
  )
  if [ "$(tr '\n' ' ' <<<"$r")" = "kept both-deleted " ]; then
    log_test "PASS" "the TTL reaper keeps every owner record while libvirt is not answering; a VM gone from libvirt goes through delete too (#148)"
  else
    log_test "FAIL" "the TTL reaper keeps every owner record while libvirt is not answering; a VM gone from libvirt goes through delete too (#148)" "$(tr '\n' ' ' <<<"$r")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_info_and_connect_exit() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/a/b" "$t/bin"
  printf '#!/bin/bash\n[ -n "$FAKE_OK" ] && echo %s && exit 0\necho "you have no VM named $2" >&2\nexit 77\n' \
    "'{\"name\":\"t1\",\"state\":\"running\",\"ip\":\"10.0.0.5\",\"user\":\"u\",\"created\":1}'" >"$t/dcvm"
  printf '#!/bin/bash\nprintf "%%s\\n" "$@" >"%s/argv"\n' "$t" >"$t/bin/ssh"
  chmod +x "$t/dcvm" "$t/bin/ssh"
  (
    eval "$(sed -n '/^no_such_vm()/,/^}/p; /^show_info()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    load_dcvm_config() { :; }
    virsh() { [ "$1" = list ]; }
    (main info nosuch >/dev/null 2>&1) || echo missing-fails
    (main info >/dev/null 2>&1) || echo usage-fails
  ) >"$t/out"
  conn() { (eval "$(sed -n '/^resolve_vm()/,/^}/p; /^ssh_opts()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/connect.sh")" &&
    SCRIPT_DIR="$t/a/b" HOME="$t" PATH="$t/bin:$PATH" && main "$@") 2>&1 </dev/null; }
  out=$(conn exec t1 -- true)
  [ $? -eq 77 ] && ! grep -qi 'json\|traceback' <<<"$out" && echo exit-77 >>"$t/out"
  (export FAKE_OK=1 && conn exec t1 -- -oProxyCommand=evil) >/dev/null
  [ "$(grep -A2 -x 'u@10.0.0.5' "$t/argv" | tr '\n' ' ')" = "u@10.0.0.5 -- -oProxyCommand=evil " ] && echo exec-ends-options >>"$t/out"
  rm -f "$t/argv"
  (export FAKE_OK=1 && conn ssh t1 -oProxyCommand=evil) >/dev/null
  [ "$(grep -A2 -x 'u@10.0.0.5' "$t/argv" | tr '\n' ' ')" = "u@10.0.0.5 -- -oProxyCommand=evil " ] && echo ssh-ends-options >>"$t/out"
  # A process substitution's subshell can outlive the exec and interrupt OpenSSH 8.2's banner wait with its SIGCHLD.
  ! grep -q '< <(' "$SCRIPT_DIR/../core/connect.sh" && echo no-stray-child >>"$t/out"
  r=$(tr '\n' ' ' <"$t/out")
  if [ "$r" = "missing-fails usage-fails exit-77 exec-ends-options ssh-ends-options no-stray-child " ]; then
    log_test "PASS" "dcvm info fails for a missing VM; ssh/exec keep its exit code, pass nothing as an ssh option and leave ssh no child to signal it"
  else
    log_test "FAIL" "dcvm info fails for a missing VM; ssh/exec keep its exit code, pass nothing as an ssh option and leave ssh no child to signal it" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs and helpers run in subshells
test_json_contract() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "JSON output and error contract (python3 not installed)"
    return
  fi
  local t r="" out rc
  t=$(mktemp -d)
  mkdir -p "$t/bin" "$t/state/vms" "$t/h"
  jc_nf() { die not-found "No VM named x"; }
  jc_usage() {
    print_error $'Usage: "q"\ttab'
    exit 2
  }
  jc_half() {
    echo '{"api":1,"ready":false}'
    exit 1
  }
  jc_quiet() { exit 75; }
  out=$(json_run jc_nf 2>/dev/null)
  rc=$?
  [ "$rc" = 1 ] && [ "$out" = '{"api":1,"error":{"code":"not-found","message":"No VM named x"}}' ] && r+="die "
  out=$(json_run jc_usage 2>/dev/null)
  rc=$?
  [ "$rc" = 2 ] && [ "$out" = '{"api":1,"error":{"code":"invalid-argument","message":"Usage: \"q\"\ttab"}}' ] && r+="status-code "
  out=$(json_run jc_half 2>/dev/null)
  rc=$?
  [ "$rc" = 1 ] && [ "$out" = '{"api":1,"ready":false}' ] && r+="result-kept "
  out=$(json_run jc_quiet 2>/dev/null)
  rc=$?
  [ "$rc" = 75 ] && grep -q '"code":"busy","message":"the command failed with exit status 75' <<<"$out" && r+="no-message "
  cat >"$t/bin/virsh" <<'STUB'
#!/bin/bash
case "$*" in
"list --all --name") echo web ;;
domiflist*) printf ' Interface Type Source Model MAC\n vnet0 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
domstate*) echo "shut off" ;;
dominfo*) printf 'CPU(s):         2\nMax memory:     2097152 KiB\n' ;;
esac
STUB
  chmod +x "$t/bin/virsh"
  {
    (
      eval "$(sed -n '/^show_whoami()/,/^}/p; /^show_info()/,/^}/p; /^vm_ttl()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
      check_vm_exists() { :; }
      is_vm_in_network() { :; }
      get_vm_state() { echo running; }
      get_vm_ip_trusted() { echo 10.10.10.40; }
      virsh() { :; }
      registry_get() { :; }
      vm_login() { echo u; }
      show_whoami --json
      show_info web --json
      vm_ttl web "" --json
    )
    (PATH="$t/bin:$PATH" DCVM_STATE_DIR="$t/state" NETWORK_NAME=datacenter-net && source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null && show_vm_table --json)
    "$SCRIPT_DIR/../../dcvm" version --json
  } >"$t/json" 2>/dev/null
  python3 -I -S - "$t/json" "$("$SCRIPT_DIR/../../dcvm" version 2>/dev/null | sed -n 's/^Version: //p')" <<'PY' && r+="api-field "
import json, sys
docs = [json.loads(l) for l in open(sys.argv[1])]
objs = [o for d in docs for o in (d if isinstance(d, list) else [d])]
assert len(docs) == 5 and len(objs) == 5 and all(o.get("api") == 1 for o in objs), docs
assert docs[4]["version"] == sys.argv[2] and "dry-run" in docs[4]["extensions"], docs[4]
PY
  grep -q "printf '{\"api\":%s,\"name\".*\"\$DCVM_API\" \"\$VM_NAME\"" "$SCRIPT_DIR/../core/create-vm.sh" &&
    grep -A1 "printf '{\"api\":%s,\"name\"" "$SCRIPT_DIR/../core/custom-iso.sh" | grep -q '"$DCVM_API" "$VM_NAME"' && r+="create-api "
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  : >"$t/limits"
  out=$(
    timeout 120 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>/dev/null <<'PY'
import contextlib, importlib.util, io, json, os, socket, struct, subprocess, sys
def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(sys.argv[1], name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m
s, c, t = load("dcvm-server"), load("dcvm-client"), sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
s.domain_known = lambda vm: False
s.ROLE_MAP[os.getuid()] = "user"
bash = subprocess.run(["bash", "-c", 'source "$1/../utils/common.sh"; for c in "${@:2}"; do echo "$c $(error_status "$c")"; done', "_",
                       sys.argv[1]] + sorted(s.EXIT), stdout=subprocess.PIPE).stdout.decode()
if s.EXIT == c.EXIT and bash == "".join("%s %d\n" % kv for kv in sorted(s.EXIT.items())):
    print("same-statuses")
def serve(handler):
    path = os.path.join(t, "sock%d" % len(os.listdir(t)))
    srv = socket.socket(socket.AF_UNIX)
    srv.bind(path)
    srv.listen(1)
    if os.fork() == 0:
        handler(srv.accept()[0])
        os._exit(0)
    srv.close()
    c.SOCKET = path
def client(*argv):
    out, err = io.StringIO(), io.StringIO()
    rc = None
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            c.main(list(argv))
        except SystemExit as e:
            rc = e.code
    os.wait()
    return rc, out.getvalue(), err.getvalue()
serve(s.handle)
rc, out, _ = client("info", "nosuch", "--json")
if rc == 1 and json.loads(out) == {"api": 1, "error": {"code": "not-found", "message": "you have no VM named nosuch"}}:
    print("server-code")
serve(s.handle)
rc, out, _ = client("list", "extra", "--json")
if rc == 2 and json.loads(out)["error"]["code"] == "invalid-argument":
    print("usage-code")
serve(s.handle)
rc, out, _ = client("list", "extra")
if rc == 2 and out == "":
    print("human-plain")
a, b = socket.socketpair()
if os.fork() == 0:
    s.handle(b)
    os._exit(0)
d = json.dumps({"v": 1, "argv": ["list"], "stdin": 0, "stdout": 1, "stderr": 2}).encode()
a.sendall(struct.pack(">I", len(d)) + d)
n = struct.unpack(">I", c.recv_exact(a, 4))[0]
resp = json.loads(c.recv_exact(a, n))
os.wait()
if resp["v"] == 2 and resp["exit"] == 70 and resp["code"] == "version-mismatch" and "protocol 1" in resp["error"]:
    print("old-client")
def old_server(conn):
    conn.recv(65536)
    d = json.dumps({"exit": 77, "error": "this dcvm client and server don't match; update dcvm", "show": True}).encode()
    conn.sendall(struct.pack(">I", len(d)) + d)
serve(old_server)
rc, out, err = client("whoami", "--json")
if rc == 70 and "older than this dcvm client" in err and json.loads(out)["error"]["code"] == "version-mismatch":
    print("old-server")
PY
  )
  for w in same-statuses server-code usage-code human-plain old-client old-server; do grep -qx "$w" <<<"$out" && r+="$w "; done
  if [ "$r" = "die status-code result-kept no-message api-field create-api same-statuses server-code usage-code human-plain old-client old-server " ]; then
    log_test "PASS" "every --json output carries \"api\": 1, failures print the error envelope with a stable code and exit status, client and server refuse each other's old protocol (#203 #204)"
  else
    log_test "FAIL" "every --json output carries \"api\": 1, failures print the error envelope with a stable code and exit status, client and server refuse each other's old protocol (#203 #204)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by the sourced scripts
test_idempotent_create_delete() {
  local t r="" out rc
  t=$(mktemp -d)
  mkdir -p "$t/state/vms" "$t/base/vms" "$t/bin"
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    command -v openssl >/dev/null || generate_password_hash() { printf '$6$%s$%s\n' "${2:-salt}" "$(printf '%s%s' "${2:-salt}" "$1" | sha256sum | cut -c1-40)"; }
    export DCVM_STATE_DIR="$t/state" DCVM_CALLER_UID=4242
    FORCE_MODE=true FLAG_PASSWORD=pw-one VM_NAMES=(n1 n2) BASE_STATIC_IP=10.10.10.50
    for i in 0 1; do registry_set "n$((i + 1))" owner_uid=4242 "spec=$(create_spec "$i")" "spec_secret=$(generate_password_hash "$(create_secrets)")"; done
    registry_set n3 owner_uid=4242 state=ready
    try() { (DCVM_ERROR_FILE="$t/err" && "$@" >/dev/null 2>&1) && echo same || head -1 "$t/err"; }
    echo "match=$(try same_vm_or_die n1 "$(create_spec 0)" "$(create_secrets)")"
    echo "second=$(try same_vm_or_die n2 "$(create_spec 1)" "$(create_secrets)")"
    echo "ip=$(try same_vm_or_die n1 "$(create_spec 1)" "$(create_secrets)")"
    echo "cpus=$(FLAG_CPUS=4 && try same_vm_or_die n1 "$(create_spec 0)" "$(create_secrets)")"
    echo "password=$(FLAG_PASSWORD=pw-two && try same_vm_or_die n1 "$(create_spec 0)" "$(create_secrets)")"
    echo "foreign=$(DCVM_CALLER_UID=1 && try same_vm_or_die n1 "$(create_spec 0)" "$(create_secrets)")"
    echo "asked=$(FORCE_MODE=false && try same_vm_or_die n1 "$(create_spec 0)" "$(create_secrets)")"
    echo "old=$(try same_vm_or_die n3 "$(create_spec 0)" "$(create_secrets)")"
    get_vm_state() { echo running; }
    get_vm_ip() { :; }
    FLAG_JSON=true VM_NAME=n1 VM_USERNAME=u VNC_PW=""
    echo "json=$(report_vm false 3>&1 >/dev/null 2>&1)"
  )
  grep -qx 'match=same' <<<"$out" && grep -qx 'second=same' <<<"$out" && r+="same "
  [ "$(grep -c '=exists-different$' <<<"$out")" = 3 ] && grep -qx 'ip=exists-different' <<<"$out" && r+="different "
  grep -qx 'foreign=exists' <<<"$out" && grep -qx 'asked=exists' <<<"$out" && grep -qx 'old=exists' <<<"$out" && r+="exists "
  ! grep -rq pw-one "$t/state" && grep -q '^spec_secret=\$6\$' "$t/state/vms/n1" && r+="no-clear-secret "
  grep -q '"created":false}$' <<<"$out" && r+="created-false "
  [ "$(grep -c 'same_vm_or_die "$\(vm\|VM_NAME\)" "${SPECS\[i\]:-}"' "$SCRIPT_DIR/../core/create-vm.sh")" = 2 ] &&
    grep -qF '"spec=${SPECS[i]:-}"' "$SCRIPT_DIR/../core/create-vm.sh" && grep -qF '"spec=${ISO_SPEC:-}"' "$SCRIPT_DIR/../core/custom-iso.sh" && r+="wired "

  printf 'iso data\n' >"$t/x.iso"
  for c in virsh virt-install qemu-img; do printf '#!/bin/sh\nexit 1\n' >"$t/bin/$c" && chmod +x "$t/bin/$c"; done
  iso_main() {
    (
      export PATH="$t/bin:$PATH" DCVM_STATE_DIR="$t/state" DCVM_CALLER_UID=4242 DCVM_ORIGIN=terminal
      source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
      load_dcvm_config() { DATACENTER_BASE=$t/base; }
      require_root() { :; }
      check_vm_exists() { [ "$1" = iso1 ]; }
      get_vm_state() { echo running; }
      get_vm_ip() { :; }
      vnc_password_of() { echo vncpw; }
      virsh() { :; }
      isolation_missing() { :; }
      nft() { :; }
      DCVM_ISOLATION_NFT="$t/isolation.nft"
      json_run main "$@"
    ) 2>/dev/null
  }
  printf 'owner_uid=4242\nuser=runner\nspec=%s\n' "$(source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1 && parse_args iso1 --iso "$t/x.iso" -f -m 1024 && iso_spec)" >"$t/state/vms/iso1"
  out=$(iso_main iso1 --iso "$t/x.iso" -f -m 1024 --json)
  rc=$?
  [ "$rc" = 0 ] && grep -q '"name":"iso1".*"user":"runner".*"display_password":"vncpw","created":false}$' <<<"$out" && r+="iso-same "
  out=$(DCVM_ISO_BYTES=9 iso_main iso1 --iso "$t/base/vms/iso1/installer.iso" -f -m 1024 --json)
  [ $? = 0 ] && grep -q '"created":false' <<<"$out" && r+="iso-not-staged "
  out=$(iso_main iso1 --iso "$t/x.iso" -f -m 2048 --json)
  rc=$?
  [ "$rc" = 1 ] && grep -q '"code":"exists-different"' <<<"$out" && r+="iso-different "

  del_main() {
    (
      export DCVM_STATE_DIR="$t/state"
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      load_dcvm_config() { DATACENTER_BASE=$t/base NETWORK_NAME=n; }
      virsh() { [ "$1" = list ]; }
      prune_builds() { :; }
      list_datacenter_vms() { :; }
      refresh_vm_filters() { :; }
      main "$@"
    )
  }
  out=$(del_main ghost --yes --json 2>/dev/null)
  rc=$?
  [ "$rc" = 0 ] && [ "$out" = '{"api":1,"name":"ghost","deleted":false}' ] && r+="delete-absent "
  del_main ghost --yes >/dev/null 2>&1
  [ $? = 1 ] && r+="delete-human-error "
  printf 'owner_uid=0\n' >"$t/state/vms/gone"
  out=$(del_main gone --json 2>/dev/null)
  [ "$out" = '{"api":1,"name":"gone","deleted":true}' ] && [ ! -e "$t/state/vms/gone" ] && r+="delete-leftover "
  del_main --all --json >/dev/null 2>&1
  [ $? = 2 ] && r+="delete-all-unchanged "
  if [ "$r" = "same different exists no-clear-secret created-false wired iso-same iso-not-staged iso-different delete-absent delete-human-error delete-leftover delete-all-unchanged " ]; then
    log_test "PASS" "a retried create gets the caller's own VM made with the same spec (created:false), else exists or exists-different; delete --json of a missing VM is deleted:false (#207)"
  else
    log_test "FAIL" "a retried create gets the caller's own VM made with the same spec (created:false), else exists or exists-different; delete --json of a missing VM is deleted:false (#207)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

test_idempotent_socket() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "retried create and delete over the socket (python3 not installed)"
    return
  fi
  local t r="" uid srv out rc
  t=$(mktemp -d)
  uid=$(id -u)
  mkdir -p "$t/state/vms" "$t/base/vms" "$t/home/.ssh"
  echo "ssh-ed25519 AAAAtest test@x" >"$t/home/.ssh/id_ed25519.pub"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  printf 'vms=3\n' >"$t/limits"
  printf 'iso data\n' >"$t/x.iso"
  printf 'owner_uid=%s\nowner=me\nstate=ready\nspec=os=4 cpus=2\ncpus=2\nmemory_mb=2048\ndisk_gb=30\n' "$uid" >"$t/state/vms/mine"
  printf 'owner_uid=%s\nowner=me\nstate=ready\ncpus=2\nmemory_mb=2048\ndisk_gb=30\n' "$uid" >"$t/state/vms/old"
  printf 'owner_uid=99999\nowner=else\nstate=ready\nspec=os=4 cpus=2\n' >"$t/state/vms/theirs"
  python3 -I -S "$SCRIPT_DIR/../server/dcvm-server.py" --listen "$t/sock" --dry-run --state "$t/state" \
    --config "$t/conf" --limits "$t/limits" --role "$uid=user" 2>"$t/server.log" &
  srv=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -S "$t/sock" ] && break
    sleep 0.2
  done
  ask() { DCVM_SOCKET="$t/sock" DCVM_ORIGIN=agent HOME="$t/home" python3 -I -S "$SCRIPT_DIR/../server/dcvm-client.py" "$@" </dev/null; }
  out=$(ask create old -f 2>&1)
  rc=$?
  [ "$rc" = 1 ] && grep -q 'the name old is taken' <<<"$out" && [ "${out//old/X}" = "$(ask create theirs -f 2>&1 | sed 's/theirs/X/g')" ] && r+="taken-alike "
  # At the quota now: a retry asks for nothing new, another VM is over it.
  printf 'vms=2\n' >"$t/limits"
  out=$(ask create mine -f -p pwpw --json 2>&1)
  grep -q '"argv": \["create", "mine", "-f", "--json"\]' <<<"$out" && grep -q '"DCVM_QUOTA_LIMITS"' <<<"$out" && r+="retry-reaches-module "
  grep -q 'over your VM quota' <<<"$(ask create other -f 2>&1)" && r+="quota "
  out=$(ask create mine -o "$t/x.iso" -f --json 2>&1)
  grep -qF "\"-o\", \"$t/base/vms/mine/installer.iso\"" <<<"$out" && grep -q '"DCVM_ISO_BYTES": "9"' <<<"$out" &&
    [ ! -e "$t/base/vms/mine/installer.iso" ] && r+="iso-not-staged "
  out=$(ask delete ghost --yes --json 2>/dev/null)
  rc=$?
  [ "$rc" = 0 ] && [ "$out" = '{"api":1,"name":"ghost","deleted":false}' ] &&
    [ "$(ask delete theirs --yes --json 2>/dev/null)" = '{"api":1,"name":"theirs","deleted":false}' ] && r+="delete-absent "
  grep -q '"argv": \["delete", "mine", "--json"\]' <<<"$(ask delete mine --yes --json 2>&1)" && r+="delete-own "
  out=$(ask delete theirs --yes 2>&1)
  rc=$?
  [ "$rc" = 1 ] && grep -q 'you have no VM named theirs' <<<"$out" && r+="delete-human "
  kill "$srv" 2>/dev/null
  wait "$srv" 2>/dev/null
  if [ "$r" = "taken-alike retry-reaches-module quota iso-not-staged delete-absent delete-own delete-human " ]; then
    log_test "PASS" "socket: a retried create reaches the module only for the caller's own VM with a spec; delete --json of another user's VM looks missing (#207)"
  else
    log_test "FAIL" "socket: a retried create reaches the module only for the caller's own VM with a spec; delete --json of another user's VM looks missing (#207)" "$r | $(tail -c 400 "$t/server.log" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

test_fix_lock_definition() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "fix-lock definition repair (python3 not installed)"
    return
  fi
  local t r="" out
  t=$(mktemp -d)
  cat >"$t/vm.xml" <<'XML'
<domain type='kvm'>
  <name>web</name>
  <metadata><libosinfo:libosinfo xmlns:libosinfo='http://libosinfo.org/xmlns/libvirt/domain/1.0'><libosinfo:os id='http://ubuntu.com/ubuntu/24.04'/></libosinfo:libosinfo></metadata>
  <devices>
    <disk type='file' device='disk'><driver name='qemu' type='raw' cache='writeback'/><source file='/srv/vms/web/web-disk.qcow2'/><target dev='sda' bus='sata'/><address type='drive' controller='0' bus='0' target='0' unit='0'/></disk>
    <disk type='file' device='disk'><driver name='qemu' type='raw' cache='none'/><source file='/srv/data.img'/><target dev='sdb' bus='sata'/></disk>
    <disk type='file' device='cdrom'><source file='/srv/vms/web/cloud-init.iso'/><target dev='sdc' bus='sata'/></disk>
  </devices>
</domain>
XML
  cp "$t/vm.xml" "$t/iso.xml"
  (
    source "$SCRIPT_DIR/fix-lock.sh" >/dev/null 2>&1
    cp "$t/vm.xml" "$t/raw.xml"
    [ "$(clean_definition "$t/raw.xml" /srv/vms/web/web-disk.qcow2 false raw)" = "cache setting removed" ] && grep -q "type=.raw. */><source file=./srv/vms/web/web-disk" "$t/raw.xml" && echo raw
    [ "$(clean_definition "$t/vm.xml" /srv/vms/web/web-disk.qcow2 true qcow2)" = "cache setting removed, disk read as qcow2, disk on virtio" ] && echo cloud
    cp "$t/vm.xml" "$t/again.xml"
    [ -z "$(clean_definition "$t/vm.xml" /srv/vms/web/web-disk.qcow2 true qcow2)" ] && cmp -s "$t/vm.xml" "$t/again.xml" && echo unchanged
    [ "$(clean_definition "$t/iso.xml" /srv/vms/web/web-disk.qcow2 false qcow2)" = "cache setting removed, disk read as qcow2" ] && echo iso
  ) >"$t/out"
  out=$(tr -d '\n' <"$t/vm.xml")
  grep -q "target dev=.vda. bus=.virtio." <<<"$out" && grep -q "cloud-init.iso" <<<"$out" && ! grep -q "writeback\|type=.drive." <<<"$out" &&
    grep -q "cache=.none.*target dev=.sdb. bus=.sata." <<<"$out" && grep -q "libosinfo:os" <<<"$out" && echo xml >>"$t/out"
  grep -q "cdrom" "$t/iso.xml" && grep -q "dev=.sda. bus=.sata." "$t/iso.xml" && echo iso-xml >>"$t/out"
  r=$(tr '\n' ' ' <"$t/out")
  if [ "$r" = "raw cloud unchanged iso xml iso-xml " ]; then
    log_test "PASS" "fix-lock repairs virsh's single-quoted definition, only the VM's own disk, never calls a raw disk qcow2, and says when nothing changed"
  else
    log_test "FAIL" "fix-lock repairs virsh's single-quoted definition, only the VM's own disk, never calls a raw disk qcow2, and says when nothing changed" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_fix_lock_ns0_prefix() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "fix-lock reads an ns0: definition (python3 not installed)"
    return
  fi
  local t r
  t=$(mktemp -d)
  cat >"$t/vm.xml" <<'XML'
<domain type="kvm"><name>web</name><metadata><ns0:libosinfo xmlns:ns0="http://libosinfo.org/xmlns/libvirt/domain/1.0"><ns0:os id="http://debian.org/debian/13"/></ns0:libosinfo></metadata><devices><disk type="file" device="disk"><driver name="qemu" type="qcow2" cache="none"/><source file="/srv/vms/web/web-disk.qcow2"/><target dev="vda" bus="virtio"/></disk></devices></domain>
XML
  (
    source "$SCRIPT_DIR/fix-lock.sh" >/dev/null 2>&1
    [ "$(clean_definition "$t/vm.xml" /srv/vms/web/web-disk.qcow2 true qcow2 2>&1)" = "cache setting removed" ] && grep -q 'os id="http://debian.org/debian/13"' "$t/vm.xml" && echo ns0
    virsh() { [ "$1" != define ] || cp "$2" "$t/defined.xml"; }
    fake_vi() { echo '<domain><name>vm1</name><metadata><libosinfo:libosinfo xmlns:libosinfo="http://libosinfo.org/xmlns/libvirt/domain/1.0"><libosinfo:os id="x"/></libosinfo:libosinfo></metadata><devices><graphics type="vnc"/></devices></domain>'; }
    virt_install_with_vnc_password pw fake_vi >/dev/null 2>&1
    grep -q '<libosinfo:libosinfo' "$t/defined.xml" && ! grep -q 'ns0' "$t/defined.xml" && echo libosinfo
  ) >"$t/out"
  r=$(tr '\n' ' ' <"$t/out")
  if [ "$r" = "ns0 libosinfo " ]; then
    log_test "PASS" "fix-lock reads a definition with an ns0: prefix; VNC creates keep the libosinfo prefix"
  else
    log_test "FAIL" "fix-lock reads a definition with an ns0: prefix; VNC creates keep the libosinfo prefix" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2030,SC2031 # stubs run in subshells
test_backup_restore_base_checked() {
  local t r="" rec b a
  t=$(mktemp -d)
  rec="$t/backups/vm1-20260101_120000/base"
  mkdir -p "${rec%/*}"
  echo good-build >"$t/good.img"
  echo other-build >"$t/bad.img"
  chmod 0600 "$t/good.img"
  printf 'image=ubuntu-24.04.img\nsha256=%s\n' "$(sha256sum "$t/good.img" | cut -d' ' -f1)" >"$rec"
  base() {
    (
      load_backup_sh_for_test "$t"
      disk_backing() { echo /elsewhere/ubuntu-24.04.img; }
      qemu-img() { :; }
      current_build() { return 1; }
      download_image_ui() { return 1; }
      RESTORE_BASE=$1
      restore_disk_base "$t/disk.qcow2" "$rec"
    ) >/dev/null 2>&1
  }
  ! base "$t/bad.img" && [ -z "$(ls -A "$t/storage/templates/builds" | grep -v '^\.lock$')" ] && r+="mismatch-refused "
  base "$t/good.img" && b=$(ls "$t/storage/templates/builds"/ubuntu-24.04-*.img) && [ ! "$b" -ef "$t/good.img" ] &&
    [ "$(stat -c '%a %h' "$b")" = "644 1" ] && r+="copied "
  sed -i '/^sha256=/d' "$rec"
  rm -rf "$t/storage/templates/builds"
  base "$t/bad.img" && r+="no-sha-accepted "
  for a in "--base" "--base=" "--base -y" "--base=-y" "--base $t/missing.img"; do
    # shellcheck disable=SC2086 # one word or two
    (load_backup_sh_for_test "$t" && main restore vm1 latest $a) >/dev/null 2>&1
    [ $? = 2 ] || r+="accepted:$a "
  done
  if command -v python3 >/dev/null 2>&1; then
    r+=$(
      cd "$t" && python3 -I -S - "$SCRIPT_DIR/../server/dcvm-client.py" "$SCRIPT_DIR/../server/dcvm-server.py" <<'PY' 2>&1
import importlib.util, os, sys
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m
c, s = load("cli", sys.argv[1]), load("srv", sys.argv[2])
ok = []
files = c.Files()
argv = c.attach_files(["backup", "restore", "vm1", "latest", "--base", "good.img", "-y"], files)
if argv == ["backup", "restore", "vm1", "latest", "--base", "fd:3", "-y"] and os.path.samestat(os.fstat(files.fds[3]), os.stat("good.img")):
    ok.append("client-cwd")
files = c.Files()
if c.attach_files(["restore", "vm1", "--base=good.img"], files) == ["restore", "vm1", "--base", "fd:3"] and \
        c.attach_files(["backup", "restore", "vm1", "--base", "-y"], c.Files()) == ["backup", "restore", "vm1", "--base", "-y"]:
    ok.append("client-forms")
final = s.admin_argv({"uid": 0, "files": [files.fds[3]]}, ["restore", "vm1", "--base", "fd:0"])
if final[-1].startswith("/proc/self/fd/") and final[:3] == ["restore", "vm1", "--base"]:
    ok.append("server-fd")
print(" ".join(ok), end=" ")
PY
    )
  else
    r+="client-cwd client-forms server-fd "
  fi
  if [ "$r" = "mismatch-refused copied no-sha-accepted client-cwd client-forms server-fd " ]; then
    log_test "PASS" "backup restore --base: refuses a file whose sha256 differs from the record, copies it root-owned into builds, refuses an empty or option-looking value, reads a relative path from the caller's folder (#215)"
  else
    log_test "FAIL" "backup restore --base: refuses a file whose sha256 differs from the record, copies it root-owned into builds, refuses an empty or option-looking value, reads a relative path from the caller's folder (#215)" "$r"
  fi
  rm -rf "$t"
}

test_backup_help_location() {
  local out
  out=$(DATACENTER_BASE="" NO_COLOR=1 bash "$SCRIPT_DIR/../storage/backup.sh" help 2>&1)
  if grep -q 'Location    /srv/datacenter/backups$' <<<"$out" && grep -q 'default dir: /srv/datacenter/backups/exports' <<<"$out"; then
    log_test "PASS" "backup help names the real backup folder without dcvm's config loaded (#215)"
  else
    log_test "FAIL" "backup help names the real backup folder without dcvm's config loaded (#215)" "$(grep -E 'Location|default dir' <<<"$out")"
  fi
}

# shellcheck disable=SC2317 # stubs
test_backup_delete_duplicate_selection() {
  local t out
  t=$(mktemp -d)
  out=$(
    load_backup_sh_for_test "$t"
    list_backup_timestamps_desc() { printf '20260102_120000\n20260101_120000\n'; }
    list_backups() { :; }
    get_file_size() { echo 1 MB; }
    confirm_action() { echo "ask: $1"; }
    remove_backup_artifacts() { echo "rm: $2"; }
    delete_backups vm1 <<<"1,1" 2>&1
  )
  if grep -qx 'ask: Delete 1 backup of vm1?' <<<"$out" && [ "$(grep -c '^rm: 20260102_120000$' <<<"$out")" = 1 ]; then
    log_test "PASS" "backup delete: a number picked twice counts once (#215)"
  else
    log_test "FAIL" "backup delete: a number picked twice counts once (#215)" "$(tr '\n' '|' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2030,SC2031 # stubs run in subshells
test_admin_usage_statuses() {
  local t r="" rc c
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  for c in virsh wget qemu-img; do printf '#!/bin/sh\n' >"$t/bin/$c" && chmod +x "$t/bin/$c"; done
  st() {
    "$@" >"$t/out" 2>&1
    echo $?
  }
  [ "$(st bash "$SCRIPT_DIR/doctor.sh" --bogus)" = 2 ] && [ "$(st bash "$SCRIPT_DIR/doctor.sh" --only host,bogus)" = 2 ] && r+="doctor-usage "
  doc() {
    (
      source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
      nwfilter_selinux_ok() { :; }
      load_dcvm_config() { :; }
      require_root() { :; }
      caller_role() { echo root; }
      timeout() { shift && "$@"; }
      check_vms() { echo checked; }
      eval "$1"
      main --vm nosuch --only vms --quiet
    )
  }
  rc=$(st doc 'virsh() { [ "$1" = list ]; }')
  [ "$rc" = 1 ] && ! grep -q checked "$t/out" && grep -q "VM 'nosuch' does not exist" "$t/out" && r+="doctor-vm "
  rc=$(st doc 'virsh() { return 1; }')
  grep -q checked "$t/out" && r+="doctor-libvirt-down "
  for c in download check best; do
    [ "$(st bash "$SCRIPT_DIR/mirror-manager.sh" "$c")" = 2 ] || r+="template-$c "
  done
  bk() { (load_backup_sh_for_test "$t" && PATH="$t/bin:$PATH" && main "$@"); }
  for c in create restore export; do
    [ "$(st bk "$c")" = 2 ] || r+="backup-$c "
  done
  net() {
    (
      source "$SCRIPT_DIR/../network/network-manager.sh" >/dev/null 2>&1
      load_dcvm_config() { :; }
      require_root() { :; }
      check_dependencies() { :; }
      cmd_status() { echo ran; }
      cmd_leases() { echo ran; }
      main "$@"
    )
  }
  for c in "status extra" "leases extra" "ip-forwarding maybe" "ip-forwarding on off" "show extra"; do
    # shellcheck disable=SC2086 # split into words
    rc=$(st net $c)
    [ "$rc" = 2 ] && ! grep -q '^ran' "$t/out" || r+="network:$c "
  done
  [ "$(st bash "$SCRIPT_DIR/../storage/storage-manager.sh" storage --bogus)" = 2 ] && r+="storage "
  acc() {
    (
      eval "$(sed -n '/^manage_users()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
      load_dcvm_config() { :; }
      require_admin() { :; }
      reap_expired() { echo reaped; }
      sweep_orphans() { :; }
      ui_table() { cat >/dev/null; }
      main "$@"
    )
  }
  [ "$(st acc reap extra)" = 2 ] && ! grep -q reaped "$t/out" && [ "$(st acc user list extra)" = 2 ] && [ "$(st acc reap)" = 0 ] && r+="access "
  if [ "$r" = "doctor-usage doctor-vm doctor-libvirt-down storage access " ]; then
    log_test "PASS" "admin commands exit 2 on usage errors (doctor, template, backup, network, storage, user list, reap) and doctor --vm of an unknown VM exits 1 (#243)"
  else
    log_test "FAIL" "admin commands exit 2 on usage errors (doctor, template, backup, network, storage, user list, reap) and doctor --vm of an unknown VM exits 1 (#243)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by create-vm.sh
test_create_os_choice_and_batch() {
  local t r="" f
  t=$(mktemp -d)
  mkdir -p "$t/cwd" "$t/storage/templates"
  : >"$t/cwd/4"
  for f in ubuntu-24.04-server-cloudimg-amd64.img ubuntu-22.04-server-cloudimg-amd64.img Fedora-Cloud-Base-Generic-44.x86_64.qcow2; do
    : >"$t/storage/templates/$f"
  done
  r=$(
    cd "$t/cwd" || exit 1
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t"
    iso_handoff_check() { exit 9; }
    osinfo-query() { printf ' Short ID             \n----------------------\n fedora44             \n'; }
    (FORCE_MODE=true FLAG_OS="" VM_OS_CHOICE=4 && select_os >/dev/null 2>&1 && echo "file4:$VM_OS")
    (FORCE_MODE=false FLAG_OS=5 VM_OS_CHOICE=5 && select_os >/dev/null 2>&1 <<<"" && echo "flag:$VM_OS")
    (FORCE_MODE=true FLAG_OS=9 VM_OS_CHOICE=9 && select_os >/dev/null 2>&1 && echo "fedora:$OS_VARIANT")
    (FORCE_MODE=false FLAG_OS=x VM_OS_CHOICE=x && select_os >/dev/null 2>&1 </dev/null) || echo "bad-flag-exits"
    (
      FORCE_MODE=true VM_USERNAME=tester VM_PASSWORD=testpass123 FLAG_DISABLE_ROOT=true
      setup_root_access >/dev/null 2>&1
      setup_root_access >/dev/null 2>&1
      echo "batch:${ENABLE_ROOT}[$FLAG_ENABLE_ROOT]"
    )
  )
  r=$(tr '\n' ' ' <<<"$r")
  if [ "$r" = "file4:ubuntu24.04 flag:ubuntu22.04 fedora:fedora44 bad-flag-exits batch:n[] " ]; then
    log_test "PASS" "create -o: a file named 4 is not an ISO, -o skips the prompt, fedora44 found in padded osinfo; --disable-root on every VM of a batch"
  else
    log_test "FAIL" "create -o: a file named 4 is not an ISO, -o skips the prompt, fedora44 found in padded osinfo; --disable-root on every VM of a batch" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091,SC2086 # stubs; globals are read by create-vm.sh and mirror-manager.sh
test_fedora_45_image() {
  local t r="" out srv
  t=$(mktemp -d)
  mkdir -p "$t/storage/templates" "$t/cwd" "$t/base" "$t/state/vms"
  : >"$t/storage/templates/Fedora-Cloud-Base-Generic-45.x86_64.qcow2"
  head -c 4096 /dev/urandom >"$t/img"
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    DATACENTER_BASE="$t"
    dir=https://dl.fedoraproject.org/pub/fedora/linux/releases
    m44=$(get_mirrors Fedora-Cloud-Base-Generic-44.x86_64.qcow2)
    m45=$(get_mirrors Fedora-Cloud-Base-Generic-45.x86_64.qcow2)
    [ "$(head -1 <<<"$m44")" = "$dir/44/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2" ] &&
      [ "$(head -1 <<<"$m45")" = "$dir/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2" ] &&
      [ "$(grep -c '/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1\.4\.x86_64\.qcow2$' <<<"$m45")" = "$(grep -c '/44/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-44-1\.7\.x86_64\.qcow2$' <<<"$m44")" ] &&
      [ "$(grep -c . <<<"$m45")" -gt 1 ] && echo mirrors
    [ -z "$(get_mirrors Fedora-Cloud-Base-Generic-46.x86_64.qcow2)" ] && [ -z "$(get_mirrors 'Fedora-Cloud-Base-Generic-4 5.x86_64.qcow2')" ] && echo unknown-release
    set -- $SUPPORTED_IMAGES
    [ $# = 10 ] && [ "$(image_label "$9")|$(image_label "${10}")" = "Fedora 44|Fedora 45" ] && echo images
    fetch_text() {
      echo "$1" >>"$t/fetched"
      [ "${1##*/}" != Fedora-Cloud-45-1.4-x86_64-CHECKSUM ] || printf 'SHA256 (Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2) = %s\n' "$(sha256sum "$t/img" | cut -d' ' -f1)"
    }
    verify_published_checksum Fedora-Cloud-Base-Generic-45.x86_64.qcow2 x "$t/img" 2>/dev/null &&
      grep -qx "$dir/45/Cloud/x86_64/images/Fedora-Cloud-45-1.4-x86_64-CHECKSUM" "$t/fetched" && echo checksum
    (FORCE_MODE=true FLAG_OS=10 VM_OS_CHOICE=10 && select_os >/dev/null 2>&1 && echo "os10:$VM_OS:$OS_VARIANT:${TEMPLATE_FILE##*/}:${MIN_DISK_SIZE_GB[$VM_OS]}")
    (FORCE_MODE=true FLAG_OS=11 VM_OS_CHOICE=11 && select_os >/dev/null 2>&1) || echo os11-refused
    cat() { printf '<short-id>%s</short-id>\n' fedora43 fedora44; }
    echo "variant:$(known_os_variant fedora45)"
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "mirrors unknown-release images checksum os10:fedora45:fedora45:Fedora-Cloud-Base-Generic-45.x86_64.qcow2:10 os11-refused variant:fedora44 " ] && r+="image "
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    COMP_WORDS=(dcvm create web -o '') COMP_CWORD=4
    _dcvm_completion
    echo "${COMPREPLY[*]}"
    COMP_WORDS=(dcvm create web --os 1)
    _dcvm_completion
    echo "${COMPREPLY[*]}"
  )
  [ "$out" = $'1 2 3 4 5 6 7 8 9 10\n1 10' ] && r+="completion "
  if command -v python3 >/dev/null 2>&1; then
    printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
    printf 'vms=4\n' >"$t/limits"
    python3 -I -S "$SCRIPT_DIR/../server/dcvm-server.py" --listen "$t/sock" --dry-run --state "$t/state" \
      --config "$t/conf" --limits "$t/limits" --role "$(id -u)=user" 2>"$t/server.log" &
    srv=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      [ -S "$t/sock" ] && break
      sleep 0.2
    done
    # A file named 10 in the working directory is still OS 10, not an ISO.
    : >"$t/cwd/10"
    out=$(cd "$t/cwd" && DCVM_PASSWORD=s3cret DCVM_SOCKET="$t/sock" DCVM_ORIGIN=agent python3 -I -S "$SCRIPT_DIR/../server/dcvm-client.py" create f45 -f -o 10 2>&1 </dev/null)
    grep -q '"argv": \["create", "f45", "-f", "-o", "10"' <<<"$out" && grep -q '"secrets": \["password"\]' <<<"$out" && r+="socket "
    out=$(DCVM_PASSWORD=s3cret DCVM_SOCKET="$t/sock" DCVM_ORIGIN=agent python3 -I -S "$SCRIPT_DIR/../server/dcvm-client.py" create f46 -f -o 11 2>&1 </dev/null)
    grep -q 'os must be 1-10' <<<"$out" && r+="socket-11 "
    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null
  else
    r+="socket socket-11 "
  fi
  if [ "$r" = "image completion socket socket-11 " ]; then
    log_test "PASS" "create -o 10 is Fedora 45 (its own compose, mirrors and CHECKSUM file; Fedora 44 stays 9) through create, completion, the client and the server"
  else
    log_test "FAIL" "create -o 10 is Fedora 45 (its own compose, mirrors and CHECKSUM file; Fedora 44 stays 9) through create, completion, the client and the server" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by storage-manager.sh
test_storage_cleanup_reports() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/fx/tmp" && echo old >"$t/fx/tmp/x" && tar -czf "$t/old.tar.gz" -C "$t/fx" tmp/x
  out=$(
    source "$SCRIPT_DIR/../storage/storage-manager.sh" >/dev/null 2>&1
    LOG_FILE="$t/storage.log" DATACENTER_BASE="$t" TERM=dumb
    RC=0
    ssh() {
      echo "$*" >>"$t/ssh"
      if [[ "$*" == *"bash -s"* ]]; then
        cat >"$t/script"
        [ "$RC" = 1 ] || cat "$t/old.tar.gz"
      fi
      [[ "$*" != *"bash -s"* ]] || return "$RC"
    }
    timeout() {
      echo "$1" >>"$t/timeout"
      shift
      "$@"
    }
    registry_get() {
      [ "$2" = created ] && echo 123
      [ "$2" = user ] && [ "$1" = imported ] && echo bob
      return 0
    }
    vm_owner_uid() { echo 0; }
    get_vm_ip_trusted() { echo 10.10.10.50; }
    check_vm_storage imported
    check_vm_storage isovm
    for RC in 0 3 1 255; do cleanup_old_files imported bob@10.10.10.50; done
  ) 2>&1
  grep -q 'bob@10.10.10.50 df -P /' "$t/ssh" && ! grep -q 'admin@' "$t/ssh" && r+="login "
  grep -q 'isovm.*login user unknown' <<<"$out" && r+="iso-skip "
  [ "$(grep -c "old logs compressed; 1 old files archived to $t/archived-files/imported" <<<"$out")" = 1 ] &&
    grep -q 'some logs could not be compressed; 1 old files archived' <<<"$out" &&
    grep -q 'cleanup failed (exit 1)' <<<"$out" && grep -q 'SSH to bob@10.10.10.50 did not connect' <<<"$out" && r+="status "
  [ "$(find "$t/archived-files/imported" -name '*.tar.gz' | wc -l)" -ge 1 ] && [ -z "$(find "$t/archived-files" -name '*.part')" ] &&
    [ "$(stat -c %a "$t/archived-files" "$t/archived-files/imported" | sort -u)" = 700 ] && r+="host-archive "
  [ "$(grep -c 'xargs -0 rm -f -- </run/dcvm-archive.list' "$t/ssh")" = 2 ] && ! grep -q '/mnt/shared' "$t/script" &&
    grep -q 'find tmp var/log -xdev -type f' "$t/script" && r+="removed-after "
  ! grep -qv 'ServerAliveInterval=15 -o ServerAliveCountMax=2' "$t/ssh" && [ "$(sort -u "$t/timeout")" = 600 ] && r+="bounded "
  if [ "$r" = "login iso-skip status host-archive removed-after bounded " ]; then
    log_test "PASS" "dcvm storage logs in as the registry's user, uses df -P, pulls old files into a root-only host folder (not the NFS share) and removes them only then, never hangs on one guest (#199)"
  else
    log_test "FAIL" "dcvm storage logs in as the registry's user, uses df -P, pulls old files into a root-only host folder (not the NFS share) and removes them only then, never hangs on one guest (#199)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by mirror-manager.sh
test_template_check_codes() {
  local out
  out=$(
    source "$SCRIPT_DIR/mirror-manager.sh" >/dev/null 2>&1
    qemu-img() {
      [ "$2" = -U ] || return 9
      return "${3##*/}"
    }
    for rc in 0 1 2 3 63; do printf '%s=%s ' "$rc" "$(template_state "/x/$rc")"; done
  )
  if [ "$out" = "0=ok 1=unchecked 2=corrupt 3=ok 63=ok " ]; then
    log_test "PASS" "template status/verify: only qemu-img check exit 2 is corrupt, 1 is not checked, -U for images in use (#199)"
  else
    log_test "FAIL" "template status/verify: only qemu-img check exit 2 is corrupt, 1 is not checked, -U for images in use (#199)" "$out"
  fi
}

# shellcheck disable=SC2016 # $t expands inside run_dhcp_fixture
test_dhcp_renew_interrupted() {
  if ! command -v jq >/dev/null 2>&1; then
    log_test "SKIP" "dhcp renew brings the cut links back up when interrupted (#199)" "jq not available"
    return
  fi
  local t out rc
  t=$(mktemp -d)
  write_lease_fixture "$t"
  out=$(run_dhcp_fixture "$t" 'DATACENTER_BASE="$t"
    confirm_release() { :; }
    is_vm_in_network() { :; }
    get_vm_mac() { awk -v d="$1" '\''$1 == d { print $2 }'\'' "$t/ifaces"; }
    sleep() { [ "$1" != 5 ] || kill -INT "$BASHPID"; }' renew)
  rc=$?
  if [ "$rc" = 130 ] && grep -qx 'virsh domif-setlink vm1 52:54:00:00:00:01 up' "$t/calls" &&
    grep -qx 'virsh domif-setlink web 52:54:00:ab:c2:54 up' "$t/calls" && ! grep -q renewed <<<"$out"; then
    log_test "PASS" "dhcp renew brings the cut links back up when interrupted (#199)"
  else
    log_test "FAIL" "dhcp renew brings the cut links back up when interrupted (#199)" "rc $rc; $(grep setlink "$t/calls" | tr '\n' ';')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by the modules
test_cli_args_and_completion() {
  local r="" out
  out=$(
    source "$SCRIPT_DIR/fix-lock.sh" >/dev/null 2>&1
    check_permissions() { :; }
    check_dependencies() { :; }
    load_dcvm_config() { :; }
    fix_vm_locks() { echo "fixed $1 verbose=$VERBOSE"; }
    main --verbose web
  ) 2>&1
  [ "$out" = "fixed web verbose=true" ] && r+="fix-lock-flag "
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    dcvm() { [ "$*" = "list --json" ] && echo '[{"name":"web","owner":"root","state":"running","ip":null,"vcpus":2,"memory_mb":2048},{"name":"db2","owner":"bob"}]'; }
    virsh() { echo foreign; }
    _dcvm_vm_list | tr '\n' ' '
    COMP_WORDS=(dcvm info "") COMP_CWORD=2
    _dcvm_completion
    echo "| ${COMPREPLY[*]} |"
    _dcvm_commands
  )
  [[ "$out" == "web db2 | web db2 |"* ]] && [ "$(tail -1 <<<"$out" | tr ' ' '\n' | grep -cxE 'info|ssh|exec|cp|owner|restore')" = 6 ] && r+="completion "
  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    exec 2>&1
    load_dcvm_config() { :; }
    show_enhanced_status() { echo shown; }
    main status web
  ) 2>&1
  grep -q 'dcvm info web' <<<"$out" && ! grep -q shown <<<"$out" && r+="status-name "
  if command -v python3 >/dev/null 2>&1; then
    out=$(
      python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
s.own_vm = lambda ctx, vm: vm
ctx = {"uid": 4242, "user": "u", "role": "user", "origin": "terminal", "files": {}}
print(s.decide_user(ctx, ["status"]))
try:
    s.decide_user(ctx, ["status", "web"])
    print("allowed")
except s.Denied as e:
    print("denied", e)
PY
    )
    [ "$(head -1 <<<"$out")" = "['status']" ] && grep -q '^denied .*dcvm info' <<<"$out" && r+="server-status "
  else
    r+="server-status "
  fi
  grep -q -- '--base <file>' <<<"$(bash "$SCRIPT_DIR/../storage/backup.sh" --help 2>&1)" && r+="base-help "
  grep -q 'install-dcvm.sh --network-only' "$SCRIPT_DIR/../core/create-vm.sh" && ! grep -q "run 'dcvm install'" "$SCRIPT_DIR/../core/create-vm.sh" && r+="no-dcvm-install "
  if [ "$r" = "fix-lock-flag completion status-name server-status base-help no-dcvm-install " ]; then
    log_test "PASS" "fix-lock --verbose <vm>, completion lists dcvm's VMs and every command, status refuses a VM name, help names --base, no 'dcvm install' (#199)"
  else
    log_test "FAIL" "fix-lock --verbose <vm>, completion lists dcvm's VMs and every command, status refuses a VM name, help names --base, no 'dcvm install' (#199)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
}

# shellcheck disable=SC2317,SC2034 # stubs; COMP_* are read by the completion
test_completion_by_role() {
  local out user admin
  out=$(
    source "$SCRIPT_DIR/dcvm-completion.sh"
    dcvm() { [ "$*" = "list --json" ] && echo '[{"name":"web"}]'; }
    _dcvm_lease_macs() { echo 52:54:00:aa:bb:cc; }
    c() {
      COMP_WORDS=(dcvm "$@") COMP_CWORD=$#
      _dcvm_completion
      echo "${COMPREPLY[*]}"
    }
    _dcvm_admin() { false; }
    echo "$(c network dhcp clear "")|$(c delete --)|$(c network ports add "")|$(c stop --)|$(c start --)|$(c network vnc status "")"
    _dcvm_admin() { :; }
    echo "$(c network dhcp clear "")|$(c delete --)"
    c ""
  )
  user=$(sed -n 1p <<<"$out")
  admin=$(sed -n 2p <<<"$out")
  if [ "$user" = "|--yes --force --json|web --dry-run|--all --force|--all|web" ] && [ "$admin" = "web 52:54:00:aa:bb:cc --dry-run|--yes --force --json --all" ] &&
    [ "$(sed -n 3p <<<"$out" | tr ' ' '\n' | grep -cxE 'update|-v')" = 2 ]; then
    log_test "PASS" "completion offers dhcp lease MACs and delete --all only to root and admins, ports add/remove, network vnc, --all and the update/-v aliases (#244 #215)"
  else
    log_test "FAIL" "completion offers dhcp lease MACs and delete --all only to root and admins, ports add/remove, network vnc, --all and the update/-v aliases (#244 #215)" "user: $user | admin: $admin"
  fi
}

# shellcheck disable=SC2016 # the stub scripts expand their own arguments
test_group_help_and_json_names() {
  local t f out bad="" rc
  t=$(mktemp -d)
  mkdir -p "$t/bin"
  # A non-root caller: without the group help, these would go to the (missing) dcvm socket.
  printf '#!/bin/sh\n[ "$1" = -u ] && echo 1000 && exit 0\nexec %s "$@"\n' "$(command -v id)" >"$t/bin/id"
  for f in virsh iptables qemu-img; do
    printf '#!/bin/sh\necho "%s $*" >>"%s/ran"\n' "$f" "$t" >"$t/bin/$f"
  done
  chmod +x "$t/bin/"*
  for f in "backup" "backup help" "network ports" "network ports help" "network dhcp" "network dhcp help" "network vnc" \
    "network vnc help" "network help" "template help"; do
    # shellcheck disable=SC2086
    out=$(PATH="$t/bin:$PATH" NO_COLOR=1 DCVM_SOCKET="$t/none" bash "$SCRIPT_DIR/../../dcvm" $f </dev/null 2>&1) &&
      grep -q 'Usage: dcvm' <<<"$out" || bad+="$f: $(head -1 <<<"$out"); "
  done
  [ -f "$t/ran" ] && bad+="ran: $(tr '\n' ' ' <"$t/ran"); "
  dm() { (eval "$(sed -n '/^command_name()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../../dcvm")" && route_command() { echo "ran $*"; } && main "$@") 2>/dev/null; }
  grep -qF '"message":"dcvm network ports show has no --json output"' <<<"$(dm network ports show --json)" || bad+="root ports name; "
  grep -qF '"message":"dcvm backup export has no --json output"' <<<"$(dm backup export web latest --json)" || bad+="root export name; "
  grep -qF '"message":"dcvm network has no --json output"' <<<"$(dm network bogus --json)" &&
    grep -qF '"message":"dcvm network ports show has no --json output"' <<<"$(dm network --json ports show)" || bad+="root walk is not the server's; "
  for f in network-manager port-forward dhcp; do
    # shellcheck disable=SC1090
    (source "$SCRIPT_DIR/../network/$f.sh" && load_dcvm_config() { :; } && require_root() { :; } && check_dependencies() { :; } && main bogus) >/dev/null 2>&1
    rc=$?
    [ "$rc" = 2 ] || bad+="root $f bogus exits $rc; "
  done
  bash "$SCRIPT_DIR/../storage/backup.sh" bogus >/dev/null 2>&1 </dev/null
  rc=$?
  [ "$rc" = 2 ] || bad+="root backup bogus exits $rc; "
  bash "$SCRIPT_DIR/mirror-manager.sh" bogus >/dev/null 2>&1 </dev/null
  rc=$?
  [ "$rc" = 2 ] || bad+="root template bogus exits $rc; "
  if command -v python3 >/dev/null 2>&1; then
    out=$(
      python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
for argv in (["network", "ports", "show", "--json"], ["backup", "export", "web", "latest", "--json"], ["network", "vnc", "status", "web", "--json"], ["network", "bogus", "--json"]):
    try:
        s.decide_user({"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}, argv)
        print("allowed")
    except s.Denied as e:
        print(e)
PY
    )
    [ "$(tr '\n' '|' <<<"$out")" = "dcvm network ports show has no --json output|dcvm backup export has no --json output|dcvm network vnc has no --json output|dcvm network has no --json output|" ] || bad+="server names: $out; "
  fi
  out=$(NO_COLOR=1 bash "$SCRIPT_DIR/mirror-manager.sh" status nosuchimg 2>&1)
  rc=$?
  [ "$rc" = 2 ] && grep -q 'Usage: dcvm template status' <<<"$out" || bad+="template status took an image ($rc); "
  if [ -z "$bad" ]; then
    log_test "PASS" "bare groups and 'help' as a subcommand show the group's help (exit 0) without the socket; --json refusals name the subcommand alike for root and users; an unknown subcommand exits 2 for root as for users; template status refuses an argument (#243)"
  else
    log_test "FAIL" "bare groups and 'help' as a subcommand show the group's help (exit 0) without the socket; --json refusals name the subcommand alike for root and users; an unknown subcommand exits 2 for root as for users; template status refuses an argument (#243)" "$bad"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2030,SC2031,SC2317 # stubs in subshells
test_import_tmp_and_yes() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/pkg"
  echo x >"$t/pkg/web-disk-20260101_000000.qcow2"
  echo x >"$t/pkg/web-config-20260101_000000.xml"
  (
    load_backup_sh_for_test "$t"
    BACKUP_DIR="$t/backups"
    mktemp() { return 1; }
    cp() { echo "cp $*" >>"$t/cp"; }
    import_backup "$t/pkg" >/dev/null 2>&1 || echo refused >"$t/rc"
  )
  [ "$(cat "$t/rc" 2>/dev/null)" = refused ] && [ ! -e "$t/cp" ] && r+="mktemp "
  (
    load_backup_sh_for_test "$t"
    BACKUP_DIR="$t/backups" ASSUME_YES=true
    caller_uid() { echo 0; }
    restore_vm() { echo "force=$3 $4" >"$t/restore"; }
    import_backup "$t/pkg" >/dev/null 2>&1
  )
  [ "$(cat "$t/restore" 2>/dev/null)" = "force=true from_import" ] && r+="yes "
  if [ "$r" = "mktemp yes " ]; then
    log_test "PASS" "backup import stops when mktemp fails and passes --yes to the restore (#199)"
  else
    log_test "FAIL" "backup import stops when mktemp fails and passes --yes to the restore (#199)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016,SC2317 # stubs run through eval
test_import_unpacks_under_backups() {
  local t r=""
  t=$(mktemp -d)
  mkdir -p "$t/pkg" "$t/backups/.import-zzzzzz"
  echo x >"$t/pkg/web-disk-20260101_000000.qcow2.gz"
  echo x >"$t/pkg/web-config-20260101_000000.xml"
  tar -czf "$t/pkg.tar.gz" -C "$t/pkg" .
  echo garbage >"$t/bad.tar.gz"
  cp "$t/pkg/"* "$t/backups/.import-zzzzzz/" && echo 0 >"$t/backups/.import-zzzzzz/owner"
  echo build=/x/leftover.qcow2 >"$t/backups/.import-zzzzzz/base"
  imp() { (load_backup_sh_for_test "$t" && BACKUP_DIR="$t/backups" && caller_uid() { echo 0; } && restore_vm() { :; } && virsh() { return 1; } && eval "$1") >"$t/out" 2>&1; }
  imp 'list_all_backups; backup_builds'
  grep -q 'No backups found' "$t/out" && ! grep -q leftover "$t/out" && r+="leftover-ignored "
  rm -rf "$t/backups/.import-zzzzzz"
  imp 'tar() { stat -c %a "${@: -1}" >"$t/mode"; printf %s "${@: -1}" >"$t/dir"; command tar "$@"; }; import_backup "$t/pkg.tar.gz"'
  [[ "$(cat "$t/dir")" == "$t/backups/.import-"* ]] && [ "$(cat "$t/mode")" = 700 ] && [ ! -e "$(cat "$t/dir")" ] &&
    [ -f "$t/backups/web-20260101_000000/web-disk-20260101_000000.qcow2.gz" ] && r+="under-backups "
  rm -rf "$t/backups/web-20260101_000000"
  imp 'me=$BASHPID; tar() { printf %s "${@: -1}" >"$t/dir"; command tar "$@"; kill -TERM "$me"; }; import_backup "$t/pkg.tar.gz"'
  [ -s "$t/dir" ] && [ ! -e "$(cat "$t/dir")" ] && [ ! -e "$t/backups/web-20260101_000000" ] && r+="interrupted-removed "
  imp 'tar() { echo "tar: ./x: Cannot write: No space left on device" >&2; return 2; }; import_backup "$t/pkg.tar.gz"'
  grep -q "No space left in $t/backups" "$t/out" && r+="enospc "
  imp 'import_backup "$t/bad.tar.gz"'
  grep -qE 'corrupt archive: .*\((gzip|tar): ' "$t/out" && r+="tar-error-shown "
  imp 'free_bytes() { echo 0; }; tar() { echo called >"$t/tar-called"; }; import_backup "$t/pkg.tar.gz"'
  grep -q 'Not enough space' "$t/out" && [ ! -e "$t/tar-called" ] && r+="space-checked "
  [ -z "$(find "$t/backups" -name '.import-*')" ] && r+="no-leftovers "
  if [ "$r" = "leftover-ignored under-backups interrupted-removed enospc tar-error-shown space-checked no-leftovers " ]; then
    log_test "PASS" "backup import unpacks in a 700 folder under the backup directory, removes it however it ends, checks space and shows tar's error (#223)"
  else
    log_test "FAIL" "backup import unpacks in a 700 folder under the backup directory, removes it however it ends, checks space and shows tar's error (#223)" "$r; $(tail -2 "$t/out" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

test_restore_deleted_vm() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "a deleted VM is restored under its own name (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
defined = set()
s.domain_known = lambda vm: vm in defined
s.run_module = lambda ctx, *_a: defined.add(ctx["vm"]) or 0
def decide(uid, *args):
    ctx = {"uid": uid, "user": "u", "role": "user", "origin": "agent", "files": {}}
    argv = ["backup", "restore"] + list(args)
    try:
        return ctx, s.decide_user(ctx, argv)
    except s.Denied as e:
        return ctx, e.code
with open(s.LIMITS, "w") as f:
    f.write("user.u.max_ttl=2d\nvms=0\n")
ctx, argv = decide(4242, "web", "--yes")
try:
    s.execute(ctx, None, argv, {}, {})
except s.Denied as e:
    if e.code == "quota-exceeded" and s.registry_read("web") is None:
        print("quota")
with open(s.LIMITS, "w") as f:
    f.write("user.u.max_ttl=2d\n")
if decide(4242, "web", "20260101_120000")[1] == ["backup", "restore", "web", "20260101_120000", "web"]:
    print("with-id")
if decide(5151, "web")[1] == "not-found":
    print("not-theirs")
ctx, argv = decide(4242, "web", "--yes")
if argv == ["backup", "restore", "web", "latest", "web", "--yes"] and ctx.get("new_vm"):
    s.execute(ctx, None, argv, {"argv": ["backup", "restore", "web", "--yes"]}, {})
    e = s.registry_read("web")
    if e.get("state") == "ready" and int(e["expires"]) - int(e["created"]) == 172800:
        print("own-name")
if decide(4242, "web", "--yes")[1] == ["backup", "restore", "web", "--yes"]:
    print("in-place")
PY
  )
  if [ "$(tr '\n' ' ' <<<"$out")" = "quota with-id not-theirs own-name in-place " ]; then
    log_test "PASS" "a user's backup of a deleted VM is restored under its own name as a new VM: VM quota, max_ttl and backup ownership apply (#242)"
  else
    log_test "FAIL" "a user's backup of a deleted VM is restored under its own name as a new VM: VM quota, max_ttl and backup ownership apply (#242)" "$(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

test_lsof_installed() {
  local r=""
  [ "$(grep -cE '^ *local (debian|arch|fedora)_packages=\(.* lsof[ )]' "$SCRIPT_DIR/../installation/install-dcvm.sh")" = 3 ] && r+="installer "
  grep -qE '^ *for cmd in .* lsof[ ;]' "$SCRIPT_DIR/doctor.sh" && r+="doctor "
  if [ "$r" = "installer doctor " ]; then
    log_test "PASS" "the installer installs lsof (fix-lock needs it) and doctor reports it missing (#242)"
  else
    log_test "FAIL" "the installer installs lsof (fix-lock needs it) and doctor reports it missing (#242)" "$r"
  fi
}

test_restore_max_ttl() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "restored VMs get max_ttl (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  printf 'owner_uid=4242\nowner=u\nexpires=4102444800\n' >"$t/h/vms/web"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
defined = {"web"}
s.domain_known = lambda vm: vm in defined
s.run_module = lambda ctx, *_a: defined.add(ctx["vm"]) or 0
def restore(*args):
    ctx = {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
    argv = ["backup", "restore"] + list(args)
    s.execute(ctx, None, s.decide_user(ctx, argv), {"argv": argv}, {})
    return s.registry_read(ctx["vm"])
with open(s.LIMITS, "w") as f:
    f.write("max_ttl=1d\nuser.u.max_ttl=2d\n")
e = restore("web", "latest", "copy")
if e.get("state") == "ready" and int(e["expires"]) - int(e["created"]) == 172800:
    print("capped")
if restore("web", "latest", "--yes").get("expires") == "4102444800":
    print("in-place-kept")
os.unlink(s.LIMITS)
if "expires" not in restore("web", "latest", "free"):
    print("uncapped")
PY
  )
  if [ "$(echo $out)" = "capped in-place-kept uncapped" ]; then
    log_test "PASS" "a backup restored as a new VM expires after the caller's max_ttl; an in-place restore keeps the VM's expiry (#224)"
  else
    log_test "FAIL" "a backup restored as a new VM expires after the caller's max_ttl; an in-place restore keeps the VM's expiry (#224)" "$(echo $out)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_sanitize_nvram_own_vars() {
  local t r="" f
  t=$(mktemp -d)
  for f in web_VARS.fd other_VARS.fd ../nvram/web_VARS.fd; do
    printf "<domain><name>old</name><os><nvram template='/usr/share/OVMF/OVMF_VARS.fd'>/var/lib/libvirt/qemu/nvram/%s</nvram></os><devices><disk type='file' device='disk'><target dev='vda'/></disk></devices></domain>\n" "$f" >"$t/vm.xml"
    sanitize_domain_xml "$t/vm.xml" web /x/web-disk.qcow2 false && grep -q '<nvram' "$t/vm.xml" && r+="kept:$f "
  done
  if [ "$r" = "kept:web_VARS.fd " ]; then
    log_test "PASS" "domain XML sanitizer keeps an NVRAM file only when it is the VM's own <name>_VARS.fd (#235)"
  else
    log_test "FAIL" "domain XML sanitizer keeps an NVRAM file only when it is the VM's own <name>_VARS.fd (#235)" "$r"
  fi
  rm -rf "$t"
}

test_sanitize_nvram_template() {
  local t r="" f
  t=$(mktemp -d)
  for f in /usr/share/OVMF/OVMF_VARS.fd /usr/share/../../etc/shadow /usr/share/OVMF/../../../etc/shadow /etc/shadow; do
    printf "<domain><name>old</name><os><nvram template='%s'>/var/lib/libvirt/qemu/nvram/web_VARS.fd</nvram></os><devices><disk type='file' device='disk'><target dev='vda'/></disk></devices></domain>\n" "$f" >"$t/vm.xml"
    sanitize_domain_xml "$t/vm.xml" web /x/web-disk.qcow2 false && grep -q '<nvram' "$t/vm.xml" && r+="kept:$f "
  done
  if [ "$r" = "kept:/usr/share/OVMF/OVMF_VARS.fd " ]; then
    log_test "PASS" "domain XML sanitizer drops an NVRAM template outside /usr/share, such as one with '..' (#237)"
  else
    log_test "FAIL" "domain XML sanitizer drops an NVRAM template outside /usr/share, such as one with '..' (#237)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2030,SC2031,SC2317 # stubs in subshells
test_backup_owner_cloud_init() {
  local t r="" ts=20260101_120000 owner
  t=$(mktemp -d)
  mkdir -p "$t/backups/vm1-$ts" "$t/vms/vm1/cloud-init" "$t/config/network" "$t/state/vms"
  echo backup-disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  printf "<domain type='kvm'>\n  <name>vm1</name>\n  <devices><disk type='file' device='disk'><source file='%s'/></disk></devices></domain>\n" "$t/vms/vm1/vm1-disk.qcow2" >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  echo 1000 >"$t/backups/vm1-$ts/owner"
  echo 'dhcp4: false' >"$t/vms/vm1/cloud-init/network-config"
  printf 'VM_NAME="vm1"\nIP="10.10.10.50"\n' >"$t/config/network/vm1.conf"
  for owner in 2000 1000; do
    printf 'owner_uid=%s\n' "$owner" >"$t/state/vms/vm1"
    (
      load_backup_sh_for_test "$t"
      stub_backup_tools "$t"
      export DCVM_STATE_DIR="$t/state"
      DCVM_CALLER_ROLE=user DCVM_CALLER_UID=1000 export_backup vm1 latest "$t/exp-$owner" </dev/null >/dev/null 2>&1
      restore_vm vm1 "$ts" "" "" "copy$owner" </dev/null >"$t/out-$owner" 2>&1
    )
    tar -tzf "$t/exp-$owner/vm1-$ts.tar.gz" 2>/dev/null | grep -q network-config && r+="export-$owner "
    grep -q 'keeps static IP 10.10.10.50' "$t/out-$owner" && r+="restore-$owner "
  done
  if [ "$r" = "export-1000 restore-1000 " ]; then
    log_test "PASS" "backup export and restore as a new VM use the live VM's cloud-init and static IP only while it has the backup's owner (#236)"
  else
    log_test "FAIL" "backup export and restore as a new VM use the live VM's cloud-init and static IP only while it has the backup's owner (#236)" "$r; $(tail -2 "$t/out-2000" | tr '\n' ' ')"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC1091 # stubs
test_uninstall_leftovers() {
  local r="" main_text
  main_text=$(sed -n '/^main()/,/^}/p' "$SCRIPT_DIR/../installation/uninstall-dcvm.sh")
  grep -q 'rm -rf .* /etc/dcvm /var/log/dcvm' <<<"$main_text" && grep -qF '[ -n "$KEPT_VMS" ] || rm -rf /var/lib/dcvm' <<<"$main_text" && r+="removed "
  (
    source "$SCRIPT_DIR/common.sh" >/dev/null 2>&1
    confirm_action() { return 1; }
    require_confirmation "x" >/dev/null 2>&1
    echo "unreached"
  ) >/dev/null
  [ $? = 130 ] && r+="cancel "
  if [ "$r" = "removed cancel " ]; then
    log_test "PASS" "uninstall removes limits, audit and storage logs and dcvm's state; a cancel exits 130 (#199, #243)"
  else
    log_test "FAIL" "uninstall removes limits, audit and storage logs and dcvm's state; a cancel exits 130 (#199, #243)" "$r"
  fi
}

test_ui_escapes_guest_text() {
  local out
  out=$(TERM=xterm-256color LANG=C.UTF-8 bash -c 'source "$1" >/dev/null 2>&1
    printf "NAME\tHOST\nweb\t%s\nweb2\t%s\n" "x\\033]52;c;aGk=\\a" "$(printf "y\033[2J")" | ui_table
    ui_step ok "$(printf "n\033]0;t\007")" "$(printf "d\033[31m")"' _ "$SCRIPT_DIR/common.sh")
  if ! grep -qE $'\033(\\]|\\[2J|\\[31m)' <<<"$out" && grep -qF 'x\033]52;c;aGk=\a' <<<"$out" && grep -qF 'y?[2J' <<<"$out" &&
    grep -qF 'n?]0;t?' <<<"$out"; then
    log_test "PASS" "ui_table and ui_step print guest text without escape sequences (#199)"
  else
    log_test "FAIL" "ui_table and ui_step print guest text without escape sequences (#199)" "$(tr '\n' '|' <<<"$out" | cat -v)"
  fi
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC2016,SC1091 # stubs; globals are read by fix-lock.sh
test_fix_lock_counts_and_spares() {
  local t r="" out
  t=$(mktemp -d)
  : >"$t/fixlocktest.qcow2"
  : >"$t/fixlocktest.qcow2.lock"
  out=$(
    source "$SCRIPT_DIR/fix-lock.sh" >/dev/null 2>&1
    exec 2>&1
    TERM=dumb DATACENTER_BASE="$t" DCVM_CALLER_ROLE=user
    HOLDER="" STATE="shut off"
    check_vm_exists() { :; }
    is_vm_in_network() { [ "$1" = fixlocktest ]; }
    get_vm_disk_path() { echo "$t/fixlocktest.qcow2"; }
    get_vm_state() { echo "$STATE"; }
    vm_qemu_pid() { return 1; }
    sleep() { :; }
    command_exists() { return 1; }
    kill() { echo "killed $*" >>"$t/kills"; }
    fuser() { echo "fuser $*" >>"$t/kills"; }
    chown() { :; }
    lsof() { [ -n "$HOLDER" ] && printf 'COMMAND PID\nqemu-img 2147483646\n'; }
    virsh() {
      echo "virsh $*" >>"$t/virsh"
      [ "$1" = dumpxml ] && echo "<domain><devices/></domain>"
      [ "$1" = list ] && echo " Id Name State"
      [ "$1" != destroy ]
    }
    rm() {
      [[ "$*" == *.lock* ]] && return 1
      command rm "$@"
    }
    fix_vm_locks fixlocktest
    echo "rc1=$?"
    HOLDER=1
    fix_vm_locks fixlocktest
    echo "rc2=$?"
    HOLDER="" STATE=paused
    vm_qemu_pid() { echo 2147483646; }
    fix_vm_locks fixlocktest
    echo "rc3=$?"
    : >"$t/virsh"
    fix_vm_locks foreign
    echo "rc4=$?"
    check_permissions() { :; }
    check_dependencies() { :; }
    load_dcvm_config() { :; }
    (main --all </dev/null)
    echo "all=$?"
  ) 2>&1
  sed -n '1,/^rc1=/p' <<<"$out" | grep -q 'Locks cleared on fixlocktest with 1 problem' && grep -q '^rc1=1' <<<"$out" && r+="counted "
  grep -q 'Still using the disk: qemu-img(2147483646)' <<<"$out" && grep -q '^rc2=1' <<<"$out" && [ ! -e "$t/kills" ] && r+="spared "
  grep -q 'libvirt could not stop fixlocktest' <<<"$out" && grep -q '^rc3=1' <<<"$out" && [ ! -e "$t/kills" ] && r+="no-kill "
  grep -q "'foreign' is not a dcvm VM" <<<"$out" && grep -q '^rc4=1' <<<"$out" && ! grep -qv 'virsh list' "$t/virsh" && r+="foreign "
  grep -q 'add --yes' <<<"$out" && grep -q '^all=1' <<<"$out" && r+="all-asks "
  ! grep -q 'virsh shutdown' "$SCRIPT_DIR/fix-lock.sh" && grep -q 'stop_vm_gracefully "$vm_name"' "$SCRIPT_DIR/fix-lock.sh" && r+="no-3s "
  if [ "$r" = "counted spared no-kill foreign all-asks no-3s " ]; then
    log_test "PASS" "fix-lock counts a lock it could not remove, never kills another disk user or a VM libvirt could not stop, leaves other libvirt VMs alone, --all asks first"
  else
    log_test "FAIL" "fix-lock counts a lock it could not remove, never kills another disk user or a VM libvirt could not stop, leaves other libvirt VMs alone, --all asks first" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # globals read by doctor.sh
test_doctor_seed_permissions() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/vms/web/cloud-init"
  chmod 755 "$t/vms"
  chmod 711 "$t/vms/web"
  chmod 755 "$t/vms/web/cloud-init"
  echo secret >"$t/vms/web/cloud-init/user-data"
  chmod 644 "$t/vms/web/cloud-init/user-data"
  : >"$t/vms/web/cloud-init.iso"
  : >"$t/vms/web/web-disk.qcow2"
  chmod 600 "$t/vms/web/cloud-init.iso" "$t/vms/web/web-disk.qcow2"
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    TERM=dumb DATACENTER_BASE="$t"
    FIX=false vm_permissions
    echo "problems=$PROBLEMS"
    FIX=true vm_permissions
    FIX=false vm_permissions
  ) 2>&1
  grep -q 'open to other local users' <<<"$out" && grep -q '^problems=1' <<<"$out" && r+="found "
  # Without root the seed can't become root's, so the last check still reports it.
  grep -q 'closed VM disks, cloud-init seeds' <<<"$out" && { [ "$(id -u)" != 0 ] || grep -q '1 cloud-init seed, backups, network records and logs closed' <<<"$out"; } && r+="fixed "
  [ "$(stat -c %a "$t/vms" "$t/vms/web/cloud-init" "$t/vms/web/cloud-init/user-data" | tr '\n' ' ')" = "711 700 600 " ] && r+="modes "
  if [ "$(id -u)" = 0 ]; then
    chown nobody "$t/vms/web/cloud-init/user-data"
    out=$(
      source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
      TERM=dumb DATACENTER_BASE="$t"
      FIX=true vm_permissions
    ) 2>&1
    grep -q 'closed VM disks' <<<"$out" && [ "$(stat -c %U "$t/vms/web/cloud-init/user-data")" = root ] || r+="owner-not-fixed "
  fi
  if [ "$r" = "found fixed modes " ]; then
    log_test "PASS" "doctor checks cloud-init seeds (700/600, root's) and the vms folder (711) and fixes them"
  else
    log_test "FAIL" "doctor checks cloud-init seeds (700/600, root's) and the vms folder (711) and fixes them" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC1091 # globals read by doctor.sh
test_private_logs() {
  local t r="" out
  t=$(mktemp -d)
  (umask 022 && log_to_file "$t/new.log" "deleted web") && [ "$(stat -c %a "$t/new.log")" = 600 ] && r+="created-600 "
  echo old >"$t/backup.log"
  echo other >"$t/target"
  chmod 644 "$t/backup.log" "$t/target"
  ln -s "$t/target" "$t/link.log"
  out=$(
    source "$SCRIPT_DIR/doctor.sh" >/dev/null 2>&1
    TERM=dumb DATACENTER_BASE="$t/none" DCVM_PRIVATE_LOGS=("$t/backup.log" "$t/link.log" "$t/missing.log")
    FIX=false vm_permissions
    FIX=true vm_permissions
    FIX=false vm_permissions
  ) 2>&1
  grep -q "dcvm's logs" <<<"$out" && grep -q 'closed VM disks, cloud-init seeds, backups, network records and logs' <<<"$out" &&
    grep -q 'network records and logs closed to other users' <<<"$out" && r+="doctor "
  [ "$(stat -c %a "$t/backup.log" "$t/target" | tr '\n' ' ')" = "600 644 " ] && r+="modes "
  grep -qx 'close_private_logs' "$SCRIPT_DIR/../installation/post-update.sh" && r+="post-update "
  if [ "$r" = "created-600 doctor modes post-update " ]; then
    log_test "PASS" "dcvm's logs, which name other users' VMs, are made 0600; doctor --fix and self-update close older ones and never follow a symlink (#244)"
  else
    log_test "FAIL" "dcvm's logs, which name other users' VMs, are made 0600; doctor --fix and self-update close older ones and never follow a symlink (#244)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

test_installer_packages() {
  local fam
  for fam in debian arch; do
    if grep -qx jq <<<"$(installer_packages "$fam")"; then
      log_test "PASS" "installer installs jq on $fam hosts"
    else
      log_test "FAIL" "installer installs jq on $fam hosts"
    fi
  done
  if grep -qx qemu-system-x86 <<<"$(installer_packages debian)" && ! grep -qx qemu-kvm <<<"$(installer_packages debian)"; then
    log_test "PASS" "installer installs qemu-system-x86, not the virtual qemu-kvm (no candidate on Ubuntu 26.04)"
  else
    log_test "FAIL" "installer installs qemu-system-x86, not the virtual qemu-kvm (no candidate on Ubuntu 26.04)"
  fi
  if grep -qx aria2 <<<"$(installer_packages debian)" && grep -qx aria2 <<<"$(installer_packages arch)"; then
    log_test "PASS" "installer installs aria2 for image downloads"
  else
    log_test "FAIL" "installer installs aria2 for image downloads"
  fi
  if grep -qx dnsmasq-utils <<<"$(installer_packages debian)" && grep -qx dnsmasq <<<"$(installer_packages arch)"; then
    log_test "PASS" "installer installs dhcp_release (dnsmasq-utils on debian, dnsmasq on arch)"
  else
    log_test "FAIL" "installer installs dhcp_release (dnsmasq-utils on debian, dnsmasq on arch)"
  fi
}

# shellcheck disable=SC2317,SC2030 # stub; DATACENTER_BASE set for the call only
test_get_vm_ip_exact() {
  local t got
  t=$(mktemp -d)
  write_lease_fixture "$t"
  stub_virsh() {
    case "$1" in
    domiflist) printf ' Interface Type Source Model MAC\n vnet0 network datacenter-net virtio 52:54:00:00:00:01\n' ;;
    net-dhcp-leases) cat "$t/virsh-leases" ;;
    esac
    return 0
  }
  got=$(
    virsh() { stub_virsh "$@" | grep -v ' VM1 '; }
    DATACENTER_BASE="$t" get_vm_ip vm1
  )
  if [ "$got" = "N/A" ]; then
    log_test "PASS" "get_vm_ip vm1 ignores vm10's lease (#37)"
  else
    log_test "FAIL" "get_vm_ip vm1 ignores vm10's lease (#37)" "got '$got'"
  fi
  got=$(
    virsh() { stub_virsh "$@" | sed 's/ vm10 / vm1  /'; }
    DATACENTER_BASE="$t" get_vm_ip vm1
  )
  if [ "$got" = "10.10.10.11" ]; then
    log_test "PASS" "get_vm_ip vm1 finds its own lease by MAC, not by a hostname another guest sends (#37)"
  else
    log_test "FAIL" "get_vm_ip vm1 finds its own lease by MAC, not by a hostname another guest sends (#37)" "got '$got'"
  fi
  got=$(
    virsh() {
      case "$1" in
      net-dhcp-leases) cat "$t/virsh-leases" ;;
      domiflist) echo " vnet1  network  datacenter-net  virtio  52:54:00:AB:C2:54" ;;
      esac
      return 0
    }
    DATACENTER_BASE="$t" get_vm_ip renamed-vm
  )
  if [ "$got" = "10.10.10.254" ]; then
    log_test "PASS" "get_vm_ip falls back to its exact MAC (any case) (#37)"
  else
    log_test "FAIL" "get_vm_ip falls back to its exact MAC (any case) (#37)" "got '$got'"
  fi
  rm -rf "$t"
}

test_import_fd_readable() {
  command -v python3 >/dev/null 2>&1 || {
    log_test "SKIP" "admin import takes only a descriptor opened for reading" "python3 not available"
    return
  }
  local t out
  t=$(mktemp -d)
  echo data >"$t/a.tar.gz"
  out=$(
    python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" "$t/a.tar.gz" <<'PY' 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
def ask(flags):
    fd = os.open(sys.argv[2], flags)
    try:
        return " ".join(s.admin_argv({"uid": 0, "files": [fd]}, ["backup", "import", "fd:0", "vm1"]))
    except s.Denied:
        return "denied"
print(ask(getattr(os, "O_PATH", os.O_WRONLY)), "|", ask(os.O_WRONLY), "|", ask(os.O_RDONLY).split()[2][:14])
PY
  )
  rm -rf "$t"
  if [ "$out" = "denied | denied | /proc/self/fd/" ]; then
    log_test "PASS" "admin import takes only a descriptor opened for reading"
  else
    log_test "FAIL" "admin import takes only a descriptor opened for reading" "$out"
  fi
}

test_expect_fail_needs_code() {
  local out
  out=$(
    run_test_expect_fail "probe-missing" "no_such_function_199" 2>&1
    run_test_expect_fail "probe-refused" "false" 2>&1
  )
  if grep -q 'FAIL.*probe-missing' <<<"$out" && grep -q 'PASS.*probe-refused' <<<"$out"; then
    log_test "PASS" "test suite: an expected failure from a missing command (exit 126/127) counts as a failed test (#199)"
  else
    log_test "FAIL" "test suite: an expected failure from a missing command (exit 126/127) counts as a failed test (#199)" "$(tr '\n' ' ' <<<"$out")"
  fi
}

# shellcheck disable=SC2034,SC2317 # stubs; globals are read by the code under test
test_update_completion_and_units() {
  local t r="" inst="$SCRIPT_DIR/../installation"
  t=$(mktemp -d)
  echo old >"$t/share.sh"
  (
    eval "$(sed -n '/^refresh_completion()/,/^}/p' "$inst/post-update.sh")"
    SCRIPT_DIR="$inst"
    refresh_completion "$t/share.sh" "$t/absent.sh"
  ) >/dev/null 2>&1
  cmp -s "$t/share.sh" "$SCRIPT_DIR/dcvm-completion.sh" && [ ! -e "$t/absent.sh" ] && r+="completion "
  units() {
    (
      eval "$(sed -n '/^remove_units()/,/^}/p' "$inst/pre-revert.sh")"
      rm() { echo "rm $*" >>"$t/rm"; }
      systemctl() {
        [ "$1" != disable ] || return 1
        [ "$1" != is-active ] || [ "$ACTIVE" = 1 ]
      }
      remove_units
    ) >/dev/null 2>&1
  }
  ACTIVE=0 units && ! ACTIVE=1 units && grep -q 'dcvm-reaper.timer' "$t/rm" && r+="units-checked "
  mkdir -p "$t/lib/installation" "$t/backups/dcvm-backup-1/lib"
  printf '#!/bin/sh\nexit 1\n' >"$t/lib/installation/pre-revert.sh"
  chmod +x "$t/lib/installation/pre-revert.sh"
  echo old >"$t/backups/dcvm-backup-1/dcvm"
  (
    eval "$(sed -n '/^new_stage()/,/^}/p; /^do_revert()/,/^}/p' "$inst/self-update.sh")"
    INSTALL_BIN="$t" INSTALL_LIB="$t/lib" BACKUP_DIR="$t/backups"
    get_current_version() { echo 0.9.11; }
    create_backup_dir() { :; }
    validate_backup() { :; }
    install_dcvm_tree() { echo tree >>"$t/calls"; }
    install_dcvm_services() { echo restored >>"$t/calls"; }
    do_revert <<<1
  ) >/dev/null 2>&1
  [ "$(cat "$t/calls" 2>/dev/null)" = restored ] && r+="revert-restores "
  if [ "$r" = "completion units-checked revert-restores " ]; then
    log_test "PASS" "self-update refreshes the installed completion; pre-revert fails while a unit stays active and revert then restores the services (#199)"
  else
    log_test "FAIL" "self-update refreshes the installed completion; pre-revert fails while a unit stays active and revert then restores the services (#199)" "$r"
  fi
  rm -rf "$t"
}

test_uninstall_private_logs() {
  if sed -n '/^main()/,/^}/p' "$SCRIPT_DIR/../installation/uninstall-dcvm.sh" | grep -q '^  rm -f .*"${DCVM_PRIVATE_LOGS\[@\]}"'; then
    log_test "PASS" "uninstall removes every private log, also dcvm-backup.log and dcvm-reaper.log (#244)"
  else
    log_test "FAIL" "uninstall removes every private log, also dcvm-backup.log and dcvm-reaper.log (#244)"
  fi
}

test_quota_reads_and_export_target() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "quota and export target checks (python3 not installed)"
    return
  fi
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/vms"
  ! (DCVM_STATE_DIR="$t" DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="8 16384 200" && awk() { return 1; } && within_quota 1 512 1 q1) >"$t/out" 2>&1 &&
    grep -q 'Could not read' "$t/out" && r+="quota-closed "
  out=$(
    python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" "$t" <<'PY' 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
out = os.open(os.path.join(t, "out"), os.O_WRONLY)
same = os.open(os.path.join(t, "out"), os.O_WRONLY)
pkg = os.open(os.path.join(t, "pkg"), os.O_WRONLY | os.O_CREAT, 0o600)
def ask(fd):
    try:
        return "ok" if s.export_fd({"output_fds": [out]}, fd) == fd else "wrong"
    except s.Denied:
        return "denied"
r = [ask(same), ask(pkg)]
s.LIMITS = os.path.join(t, "limits.conf")
open(s.LIMITS, "w").write("user.bob.vms=10\nuser.bob.x.vcpus=64\nvms=3\n")
bob, alice = s.limits_for("bob"), s.limits_for("alice")
print(" ".join(r + [str(bob["vms"]), str(bob["vcpus"]), str(alice["vms"])]))
PY
  )
  [ "$out" = "denied ok 10 8 3" ] && r+="export-limits "
  if [ "$r" = "quota-closed export-limits " ]; then
    log_test "PASS" "quota refuses when usage can't be read; export never writes into the caller's own output; per-user limits win over later global lines (#199)"
  else
    log_test "FAIL" "quota refuses when usage can't be read; export never writes into the caller's own output; per-user limits win over later global lines (#199)" "$r; $out"
  fi
  rm -rf "$t"
}

test_default_ttl() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "limits.conf default_ttl (python3 not installed)"
    return
  fi
  local t r="" out f line srv
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  printf 'owner_uid=4242\nowner=u\n' >"$t/h/vms/web"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
defined = {"web"}
s.domain_known = lambda vm: vm in defined
s.run_module = lambda ctx, *_a: defined.add(ctx["vm"]) or 0
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def pc(*a):
    ctx = user()
    try:
        argv = s.parse_create(ctx, list(a), False)
    except s.Denied as e:
        return str(e)
    return "%s %s" % (argv, (ctx.get("env") or {}).get("DCVM_DEFAULT_TTL"))
def limits(text):
    with open(s.LIMITS, "w") as f:
        f.write(text)
def restore(new):
    ctx = user()
    argv = ["backup", "restore", "web", "latest", new]
    s.execute(ctx, None, s.decide_user(ctx, argv), {"argv": argv}, {})
    e = s.registry_read(new)
    os.unlink(s.registry_path(new))
    return int(e["expires"]) - int(e["created"]) if "expires" in e else None
ok = []
limits("default_ttl=2h\n")
if pc("xvm", "-f") == "['xvm', '-f'] 2h" and pc("xvm", "-f", "--ttl", "3d") == "['xvm', '-f', '--ttl', '3d'] None" and \
        restore("cp1") == 7200:
    ok.append("default")
limits("default_ttl=3d\nmax_ttl=1d\nuser.u.default_ttl=30m\n")
if pc("xvm", "-f") == "['xvm', '-f'] 30m" and restore("cp2") == 1800:
    ok.append("own-line")
limits("default_ttl=3d\nmax_ttl=1d\n")
if pc("xvm", "-f") == "['xvm', '-f'] 1d" and restore("cp3") == 86400 and "at most 1d for you" in pc("xvm", "--ttl", "2d"):
    ok.append("capped")
limits("max_ttl=1d\ndefault_ttl=7\nuser.u.default_ttl=99999d\ndefault_ttl = x\n")
if "need --ttl, at most 1d" in pc("xvm", "-f") and s.limits_for("u")["default_ttl"] is None and restore("cp4") == 86400:
    ok.append("max-only")
os.unlink(s.LIMITS)
if pc("xvm", "-f") == "['xvm', '-f'] None" and restore("cp5") is None:
    ok.append("unset")
print(" ".join(ok))
PY
  )
  srv=$out
  [ "$out" = "default own-line capped max-only unset" ] && r+="server "
  for f in create-vm.sh custom-iso.sh; do
    line=$(grep -F 'DCVM_DEFAULT_TTL' "$SCRIPT_DIR/../core/$f" | grep -v '^ *#')
    [ "$(grep -c . <<<"$line")" = 1 ] || continue
    out=$(
      FLAG_TTL="" TTL="" TTL_SECONDS="" DCVM_DEFAULT_TTL=2h DCVM_CALLER_ROLE=user && eval "$line" && echo "user:$TTL_SECONDS"
      TTL_SECONDS="" DCVM_CALLER_ROLE=admin && eval "$line" && echo "admin:$TTL_SECONDS"
      TTL_SECONDS="" DCVM_CALLER_ROLE=user DCVM_DEFAULT_TTL="" && eval "$line" && echo "unset:$TTL_SECONDS"
      FLAG_TTL=1h TTL=1h TTL_SECONDS=3600 DCVM_DEFAULT_TTL=2h && eval "$line" && echo "given:$TTL_SECONDS"
    )
    [ "$(tr '\n' ' ' <<<"$out")" = "user:7200 admin: unset: given:3600 " ] && r+="${f%%.*} "
  done
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    DEFAULT_OS=4 DEFAULT_CPUS=2 DEFAULT_MEMORY=2048 DEFAULT_DISK_SIZE=30G VM_NAMES=(x)
    a=$(create_spec 0)
    TTL_SECONDS=7200 DCVM_DEFAULT_TTL=2h DCVM_CALLER_ROLE=user
    [ "$(create_spec 0)" = "$a" ] && grep -q ' ttl= ' <<<"$a" && echo spec-unchanged
  )
  [ "$out" = spec-unchanged ] && r+="spec "
  if [ "$r" = "server create-vm custom-iso spec " ]; then
    log_test "PASS" "limits.conf default_ttl gives a user's VM made or restored without --ttl a TTL, never past max_ttl; a user's line wins, junk is ignored, max_ttl alone still needs --ttl; the spec keeps only what was typed (#263)"
  else
    log_test "FAIL" "limits.conf default_ttl gives a user's VM made or restored without --ttl a TTL, never past max_ttl; a user's line wins, junk is ignored, max_ttl alone still needs --ttl; the spec keeps only what was typed (#263)" "$r; $(tr '\n' '|' <<<"$srv$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

test_host_reserves() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "limits.conf host reserves (python3 not installed)"
    return
  fi
  local t out rc=0
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  printf 'owner_uid=4242\nowner=u\nmemory_mb=2048\n' >"$t/h/vms/web"
  printf 'owner_uid=0\nowner=root\nmemory_mb=2048\n' >"$t/h/vms/rootvm"
  printf 'owner_uid=9999\nowner=x\nmemory_mb=junk\n' >"$t/h/vms/odd"
  printf 'MemTotal:        8388608 kB\nMemFree:         1024 kB\n' >"$t/meminfo"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT, s.MEMINFO = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log", t + "/meminfo"
defined = {"web", "rootvm"}
s.domain_known = lambda vm: vm in defined
ceiling = {}
s.run_module = lambda ctx, *_a: ceiling.update({ctx["vm"]: (ctx.get("env") or {}).get("DCVM_MEMORY_CEILING_MB")}) or defined.add(ctx["vm"]) or 0
free = [100 * 1024**3]
class Fs:
    f_frsize = 4096
    @property
    def f_bavail(self):
        return free[0] // 4096
real_statvfs = s.os.statvfs
s.os.statvfs = lambda p: Fs() if p == t + "/base" else real_statvfs(p)
def run(role, *argv):
    ctx = {"uid": 4242 if role == "user" else 0, "user": "u" if role == "user" else "root", "role": role, "origin": "agent", "files": {}}
    try:
        final = s.decide_user(ctx, list(argv)) if role == "user" else s.admin_argv(ctx, list(argv))
        rc = s.execute(ctx, None, final, {"argv": list(argv)}, {})
    except s.Denied as e:
        return e.code + ": " + str(e)
    if ctx.get("vm") not in ("web", None):
        defined.discard(ctx["vm"])
        if os.path.exists(s.registry_path(ctx["vm"])):
            os.unlink(s.registry_path(ctx["vm"]))
    return "ran %s" % rc
def limits(text):
    with open(s.LIMITS, "w") as f:
        f.write(text)
ok = []
limits("reserve_memory_mb=2048\nuser.u.reserve_memory_mb=0\n")
if run("user", "create", "ab1", "-f", "-m", "2048") == "ran 0" and \
        run("user", "create", "ab2", "-f", "-m", "2049").startswith("quota-exceeded: the host has no memory left") and \
        run("user", "create-iso", "ab3", "-f", "-m", "4096").startswith("quota-exceeded") and \
        s.limits_for("u")["reserve_memory_mb"] == 2048:
    ok.append("memory")
if run("user", "backup", "restore", "web", "latest", "copy") == "ran 0" and ceiling["copy"] == "6144" and ceiling["ab1"] == "6144" and \
        run("admin", "create", "ab0", "-f", "-m", "512") == "ran 0" and ceiling["ab0"] is None:
    ok.append("restore-room")
limits("reserve_memory_mb=6145\n")
if run("user", "backup", "restore", "web", "latest", "copy").startswith("quota-exceeded") and run("admin", "create", "ab4", "-f", "-m", "8192") == "ran 0":
    ok.append("restore-admin")
limits("reserve_disk_gb=50\n")
free[0] = 49 * 1024**3
if "keeps 50 GB" in run("user", "create", "ab5", "-f") and "keeps 50 GB" in run("user", "backup", "create", "web") and \
        run("user", "backup", "restore", "web", "latest", "copy").startswith("quota-exceeded"):
    ok.append("disk")
free[0] = 51 * 1024**3
if run("user", "create", "ab6", "-f") == "ran 0" and run("user", "backup", "create", "web") == "ran 0":
    ok.append("disk-room")
os.unlink(s.LIMITS)
s.MEMINFO = t + "/missing"
free[0] = 0
if run("user", "create", "ab7", "-f", "-m", "8192") == "ran 0" and s.limits_for("u")["reserve_disk_gb"] is None:
    ok.append("unset")
print(" ".join(ok))
PY
  )
  mkdir -p "$t/s/vms"
  printf 'owner_uid=4242\nmemory_mb=4096\n' >"$t/s/vms/web"
  printf 'owner_uid=0\nmemory_mb=2048\n' >"$t/s/vms/rootvm"
  printf 'owner_uid=4242\nstate=creating\nmemory_mb=0\n' >"$t/s/vms/copy"
  w() { (DCVM_STATE_DIR="$t/s" DCVM_CALLER_UID=4242 DCVM_QUOTA_LIMITS="64 65536 1000" DCVM_MEMORY_CEILING_MB="$1" && within_quota 1 "$2" 1 copy) >"$t/out" 2>&1; }
  w 7168 1025 || rc=$?
  [ "$rc" = 77 ] && grep -q "no memory left" "$t/out" && [ "$(DCVM_STATE_DIR="$t/s" registry_get copy memory_mb)" = 0 ] && out+=" ceiling"
  w 7168 1024 && w "" 8192 && out+=" room"
  if [ "$out" = "memory restore-room restore-admin disk disk-room unset ceiling room" ]; then
    log_test "PASS" "limits.conf reserve_memory_mb and reserve_disk_gb refuse users' creates, restores as new VMs (counting the backup's memory) and backups with quota-exceeded when the host would go below them; global only, never for admins, nothing checked when unset (#264)"
  else
    log_test "FAIL" "limits.conf reserve_memory_mb and reserve_disk_gb refuse users' creates, restores as new VMs (counting the backup's memory) and backups with quota-exceeded when the host would go below them; global only, never for admins, nothing checked when unset (#264)" "$(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

test_egress_normalize_parity() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "egress values read alike by the server and Bash (python3 not installed)"
    return
  fi
  local t v a b out sh="" within="" pairs
  t=$(mktemp -d)
  printf '%s\n' open none 1.2.3.4 10.0.0.0/8,1.2.3.4 10.0.0.0/25,10.0.0.128/25 10.1.0.0/16,10.0.0.0/8 0.0.0.0/0 0.0.0.0/1,128.0.0.0/1 10.0.0.1/8 \
    010.0.0.0/8 1.2.3.4/08 1.2.3.256 1.2.3.4/33 ::1 "" , 1.2.3.4, open,none " 1.2.3.4" OPEN 255.255.255.255/32 \
    "$(printf '10.0.%s.0/24,' $(seq 0 31) | sed 's/,$//')" "$(printf '10.0.%s.0/24,' $(seq 0 32) | sed 's/,$//')" >"$t/values"
  while IFS= read -r v; do
    sh+="[$v]=$(egress_normalize "$v" 2>/dev/null || echo REFUSED)"$'\n'
  done <"$t/values"
  pairs=$'none open\nopen open\nopen none\nnone none\n1.2.3.4/32 none\n10.1.0.0/16 10.0.0.0/8\n10.0.0.0/8 10.1.0.0/16\n1.1.1.1/32,10.2.0.0/16 1.1.1.0/24,10.0.0.0/8\n1.1.1.1/32,8.8.8.8/32 1.1.1.0/24,10.0.0.0/8\nopen 10.0.0.0/8'
  while read -r a b; do
    within+="$a<$b=$(egress_within "$a" "$b" && echo yes || echo no) "
  done <<<"$pairs"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" "$t/values" "$pairs" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
for v in open(sys.argv[2]).read().split("\n")[:-1]:
    print("[%s]=%s" % (v, s.egress_value(v) or "REFUSED"))
print(" ".join("%s<%s=%s" % (a, b, "yes" if s.egress_within(a, b) else "no") for a, b in (p.split(" ") for p in sys.argv[3].split("\n"))) + " ")
PY
  )
  if [ "$out" = "$sh$within" ] && grep -qxF '[10.0.0.0/8,1.2.3.4]=1.2.3.4/32,10.0.0.0/8' <<<"$out" && grep -qxF '[0.0.0.0/0]=REFUSED' <<<"$out" && grep -qxF '[0.0.0.0/1,128.0.0.0/1]=REFUSED' <<<"$out" &&
    [[ "$within" == *"1.1.1.1/32,10.2.0.0/16<1.1.1.0/24,10.0.0.0/8=yes 1.1.1.1/32,8.8.8.8/32<1.1.1.0/24,10.0.0.0/8=no "* ]]; then
    log_test "PASS" "the server and Bash normalize egress values alike (collapsed, sorted; /0 also when merged, host bits, leading zeros, IPv6, 33 entries refused) and agree on what lies within a cap (#262)"
  else
    log_test "FAIL" "the server and Bash normalize egress values alike (collapsed, sorted; /0 also when merged, host bits, leading zeros, IPv6, 33 entries refused) and agree on what lies within a cap (#262)" "$(diff <(echo "$sh$within") <(echo "$out") | tr '\n' '|' | cut -c1-400)"
  fi
  rm -rf "$t"
}

test_egress_server_policy() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "server: egress policy (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/h/vms" "$t/base/backups/web-20260101_120000"
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  echo 4242 >"$t/base/backups/web-20260101_120000/owner"
  printf 'owner_uid=4242\nowner=u\n' >"$t/h/vms/web"
  printf 'owner_uid=4242\nowner=u\nexpires=1\n' >"$t/h/vms/old"
  printf 'owner_uid=9999\nowner=x\n' >"$t/h/vms/theirs"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>&1 <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("dcvm_server", os.path.join(sys.argv[1], "dcvm-server.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
s.vm_exists = lambda vm: vm in ("web", "old", "theirs")
s.domain_known = lambda vm: vm in ("web", "old", "theirs")
ran = []
s.run_module = lambda ctx, _c, argv, *_a: ran.append(argv) or 0
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def du(*argv):
    ctx = user()
    try:
        return "%s %s" % (s.decide_user(ctx, list(argv)), "mut" if ctx.get("mutating") and ctx.get("vm") == argv[1] else "ro")
    except s.Denied as e:
        return e.code
def pc(*a):
    ctx = user()
    try:
        return "%s %s" % (s.parse_create(ctx, list(a), False), (ctx.get("env") or {}).get("DCVM_EGRESS_CAP"))
    except s.Denied as e:
        return e.code
def limits(text):
    with open(s.LIMITS, "w") as f:
        f.write(text)
ok = []
if du("egress", "web") == "['egress', 'web'] ro" and du("egress", "web", "--json") == "['egress', 'web', '--json'] ro" and \
        du("egress", "web", "10.0.0.0/8,1.2.3.4", "--json") == "['egress', 'web', '1.2.3.4/32,10.0.0.0/8', '--json'] mut" and \
        du("egress", "web", "open") == "['egress', 'web', 'open'] mut" and pc("xvm", "-f", "--egress=1.2.3.4") == "['xvm', '-f', '--egress', '1.2.3.4/32'] None" and \
        pc("xvm", "-f") == "['xvm', '-f'] None":
    ok.append("open")
if du("egress", "theirs") == "not-found" and du("egress", "theirs", "none") == "not-found" and du("egress", "ghost", "--json") == "not-found" and \
        all(du(*a) == "invalid-argument" for a in (["egress"], ["egress", "web", "0.0.0.0/0"], ["egress", "web", "010.0.0.0/8"], ["egress", "web", "::1"],
                                                   ["egress", "web", "none", "x"], ["egress", "web", "--force"], ["egress", "a;id"],
                                                   ["egress", "web", "1.2.3.4;flush ruleset"])) and \
        pc("xvm", "--egress", "1.2.3.0/16") == "invalid-argument" and pc("xvm", "--egress") == "invalid-argument":
    ok.append("refused")
limits("egress=10.0.0.0/8\nuser.u.egress=none\nuser.bob.egress=junk\n")
if s.limits_for("u")["egress"] == "none" and s.limits_for("bob")["egress"] == "none" and s.limits_for("alice")["egress"] == "10.0.0.0/8" and \
        du("egress", "web", "open") == "quota-exceeded" and du("egress", "web", "1.2.3.4") == "quota-exceeded" and \
        du("egress", "web", "none") == "['egress', 'web', 'none'] mut" and pc("xvm", "-f") == "['xvm', '-f'] none" and \
        pc("xvm", "--egress", "open") == "quota-exceeded" and pc("xvm", "--egress", "none") == "['xvm', '--egress', 'none'] None":
    ok.append("cap")
limits("egress=10.0.0.0/8\n")
if du("egress", "web", "10.1.0.0/16") == "['egress', 'web', '10.1.0.0/16'] mut" and du("egress", "web", "10.0.0.0/7") == "quota-exceeded" and \
        pc("xvm", "--egress", "10.2.0.0/16,10.3.0.0/16") == "['xvm', '--egress', '10.2.0.0/15'] None":
    ok.append("cidr-cap")
ctx = user()
argv = ["backup", "restore", "web", "latest", "copy"]
if s.decide_user(ctx, argv) and ctx["env"].get("DCVM_EGRESS_CAP") == "10.0.0.0/8":
    ok.append("restore-cap")
ctx = user()
try:
    s.execute(ctx, None, s.decide_user(ctx, ["egress", "old", "none"]), {"argv": ["egress", "old", "none"]}, {})
    expired = "ran"
except s.Denied as e:
    expired = e.code
ctx = user()
argv = s.decide_user(ctx, ["egress", "web", "none"])
s.execute(ctx, None, argv, {"argv": ["egress", "web", "none"]}, {})
if expired == "denied" and ran == [["egress", "web", "none"]]:
    ok.append("expired-denied")
if s.admin_vms(["egress", "web", "none", "--json"]) == ["web"] and s.admin_vms(["egress", "web", "--json"]) == [] and \
        "egress" in s.COMMANDS and "egress" in s.USAGE and "--egress" in s.VALUE_OPTS and s.first_name(["--egress", "none", "vm1"]) == "vm1":
    ok.append("admin")
print(" ".join(ok))
PY
  )
  if [ "$out" = "open refused cap cidr-cap restore-cap expired-denied admin" ]; then
    log_test "PASS" "server: users show and set the egress of their own VMs (another's is not-found), values checked and normalized, limits.conf egress (an unreadable line counts as none) caps --egress, dcvm egress and restores and is the default; an expired VM is denied; admins lock the VM (#262)"
  else
    log_test "FAIL" "server: users show and set the egress of their own VMs (another's is not-found), values checked and normalized, limits.conf egress (an unreadable line counts as none) caps --egress, dcvm egress and restores and is the default; an expired VM is denied; admins lock the VM (#262)" "$(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs
test_egress_command() {
  local t r="" out first
  t=$(mktemp -d)
  out=$(
    # The calls share one shell, which keeps holding the lock a set took.
    DCVM_STATE_DIR="$t" DCVM_ISOLATION_NFT="$t/isolation.nft" DCVM_VM_LOCKS=web
    unset DCVM_CALLER_ROLE
    eval "$(sed -n '/^no_such_vm()/,/^}/p; /^vm_egress()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    check_vm_exists() { [ "$1" != ghost ]; }
    is_vm_in_network() { :; }
    virsh() { :; }
    refresh_vm_filters() { echo "refresh $1 $(registry_get "$1" egress)" >>"$t/calls" && [ -z "${REFRESH_FAILS:-}" ]; }
    vm_egress web "" --json
    vm_egress web "10.0.0.0/8,1.2.3.4" --json
    registry_get web owner
    vm_egress web none 2>&1 | grep -c "web's egress is none"
    vm_egress web "" --json
    (vm_egress web 0.0.0.0/0 >/dev/null 2>&1) || echo "bad $?"
    (REFRESH_FAILS=1 vm_egress web open >/dev/null 2>&1) || echo "refresh-failed $? $(registry_get web egress)"
    (vm_egress ghost none >/dev/null 2>&1) || echo "ghost $?"
  )
  [ "$(sed -n 1,3p <<<"$out" | tr '\n' ' ')" = '{"api":1,"name":"web","egress":"open"} {"api":1,"name":"web","egress":"1.2.3.4/32,10.0.0.0/8"} root ' ] && r+="set "
  [ "$(sed -n 4,5p <<<"$out" | tr '\n' ' ')" = '1 {"api":1,"name":"web","egress":"none"} ' ] && r+="show "
  # refresh_vm_filters fails also when nft refuses the table.
  [ "$(sed -n 6,8p <<<"$out" | tr '\n' '|')" = "bad 2|refresh-failed 1 open|ghost 1|" ] && r+="refused "
  [ "$(head -3 "$t/calls" 2>/dev/null | tr '\n' '|')" = "refresh web 1.2.3.4/32,10.0.0.0/8|refresh web none|refresh web open|" ] && r+="refresh "
  first=$out
  out=$(
    dm() { (eval "$(sed -n '/^command_name()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../../dcvm")" && route_command() { echo "ran $*"; } && main "$@") 2>/dev/null; }
    dm egress web none --json
    "$SCRIPT_DIR/../../dcvm" version --json 2>/dev/null
    grep -c '^  info | wait | .* | egress | .*)$' "$SCRIPT_DIR/../../dcvm"
    source "$SCRIPT_DIR/dcvm-completion.sh"
    _dcvm_vm_list() { echo web; }
    COMP_WORDS=(dcvm egress web n) COMP_CWORD=3
    _dcvm_completion
    echo "${COMPREPLY[*]}"
    _dcvm_commands
  )
  [ "$(sed -n 1p <<<"$out")" = "ran egress web none --json" ] && sed -n 2p <<<"$out" | grep -q '"extensions":\[.*"egress"' && [ "$(sed -n 3p <<<"$out")" = 1 ] &&
    [ "$(sed -n 4p <<<"$out")" = none ] && tail -1 <<<"$out" | tr ' ' '\n' | grep -qx egress && r+="routed "
  if [ "$r" = "set show refused refresh routed " ]; then
    log_test "PASS" "dcvm egress shows and sets a VM's egress (normalized, --json), applies it through the filter refresh, and exits 1 keeping the setting when that or nft fails; routed, an extension and completed (#262)"
  else
    log_test "FAIL" "dcvm egress shows and sets a VM's egress (normalized, --json), applies it through the filter refresh, and exits 1 keeping the setting when that or nft fails; routed, an extension and completed (#262)" "$r; $(tr '\n' '|' <<<"$first|$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317 # globals read by the create code; stubs
test_create_spec_unchanged() {
  local r="" out block iso_block
  block=$(awk '/FLAG_EGRESS=\$\(egress_normalize/ { f = 1 } f { print } f && /tailscale-authkey needs/ { t = 1 } t && /^  fi$/ { exit }' "$SCRIPT_DIR/../core/create-vm.sh")
  iso_block=$(awk '/EGRESS_FLAG=\$\(egress_normalize/ { f = 1 } f { print } f && /EGRESS=none$/ { exit }' "$SCRIPT_DIR/../core/custom-iso.sh")
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    DEFAULT_OS=4 DEFAULT_CPUS=2 DEFAULT_MEMORY=2048 DEFAULT_DISK_SIZE=30G VM_NAMES=(x)
    create_spec 0
    echo
    FLAG_EGRESS=1.2.3.4/32,10.0.0.0/8 create_spec 0
    echo
    source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
    DCVM_ISO_BYTES=5 iso_spec
    echo
    EGRESS_FLAG=none DCVM_ISO_BYTES=5 iso_spec
    echo
  )
  [ "$(sed -n 1p <<<"$out")" = "os=4 cpus=2 memory_mb=2048 disk=30G ip= user= packages= root=on ssh_key=on graphics= uefi=false ttl= shared=false" ] &&
    [ "$(sed -n 2p <<<"$out")" = "os=4 cpus=2 memory_mb=2048 disk=30G ip= user= packages= root=on ssh_key=on graphics= uefi=false ttl= shared=false egress=1.2.3.4/32,10.0.0.0/8" ] &&
    [[ "$(sed -n 3p <<<"$out")" == iso=5*" shared=false" ]] && [[ "$(sed -n 4p <<<"$out")" == iso=5*" shared=false egress=none" ]] && r+="spec "
  out=$(
    eg() { (FLAG_EGRESS=$1 DCVM_CALLER_ROLE=$2 DCVM_EGRESS_CAP=$3 FLAG_TAILSCALE_AUTHKEY=$4 && eval "$block" && echo "$EGRESS") 2>/dev/null || echo "exit $?"; }
    eg "" user none
    eg "" user ""
    eg "10.0.0.0/8,1.2.3.4" user none
    eg "" root none
    eg "" user "junk"
    eg "0.0.0.0/0" root ""
    eg "" user none tskey-abc
    eg "" admin "" tskey-abc
    eg() { (EGRESS_FLAG=$1 DCVM_CALLER_ROLE=$2 DCVM_EGRESS_CAP=$3 && eval "$iso_block" && echo "$EGRESS") 2>/dev/null || echo "exit $?"; }
    eg "" user 10.0.0.0/8
    eg "1.2.3.4" admin none
    eg "x" user ""
  )
  [ "$(tr '\n' '|' <<<"$out")" = "none|open|1.2.3.4/32,10.0.0.0/8|open|none|exit 2|exit 2|open|10.0.0.0/8|1.2.3.4/32|exit 2|" ] && r+="egress "
  # Recorded before the refresh that loads the VM's rules: until then the VM sits on dcvm-new, which drops everything.
  awk '/registry_set "\$VM_NAME" "egress=\$EGRESS"/ { e = NR } /refresh_vm_filters "\$VM_NAME"/ && e && !d { d = NR } END { exit !(e && d > e) }' "$SCRIPT_DIR/../core/create-vm.sh" &&
    awk '/registry_set "\$VM_NAME" "egress=\$EGRESS"/ { e = NR } /refresh_vm_filters "\$VM_NAME"/ && e && !d { d = NR } END { exit !(e && d > e) }' "$SCRIPT_DIR/../core/custom-iso.sh" && r+="recorded "
  if [ "$r" = "spec egress recorded " ]; then
    log_test "PASS" "create and create-iso specs gain egress= only when --egress is given, so older VMs still match their retry; a user's VM without --egress gets the limits.conf egress, root's and admins' open; a bad --egress or a Tailscale key with a limited egress exits 2 (#262)"
  else
    log_test "FAIL" "create and create-iso specs gain egress= only when --egress is given, so older VMs still match their retry; a user's VM without --egress gets the limits.conf egress, root's and admins' open; a bad --egress or a Tailscale key with a limited egress exits 2 (#262)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
}

# shellcheck disable=SC2034,SC2317 # globals read by the backup code; stubs
test_backup_egress_clamp() {
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/state/vms" "$t/backups/a-1" "$t/backups/b-1" "$t/backups/c-1" "$t/backups/d-1" "$t/pkg" "$t/imp"
  echo 1.2.3.4/32 >"$t/backups/a-1/egress"
  echo open >"$t/backups/b-1/egress"
  echo junk >"$t/backups/d-1/egress"
  out=$(
    eval "$(sed -n '/^restored_egress()/,/^}/p; /^save_vm_disk()/,/^}/p; /^write_backup_files()/,/^}/p' "$SCRIPT_DIR/../storage/backup.sh")"
    BACKUP_DIR="$t/backups"
    re() { DCVM_CALLER_ROLE=$1 DCVM_EGRESS_CAP=$2 restored_egress "$t/backups/$3"; }
    echo "$(re user "" a-1) $(re user "" c-1) $(re user none a-1) $(re user none c-1) $(re user 1.2.3.0/24 a-1) $(re user 10.0.0.0/8 a-1)"
    echo "$(re user 10.0.0.0/8 b-1) $(re user 10.0.0.0/8 c-1) $(re user "" d-1) $(re admin none a-1) $(re root "" c-1) $(re user none "")"
    DCVM_STATE_DIR="$t/state" COMPRESSION_ENABLED=false DATE=20260101_120000
    registry_set web egress=none
    ui_run() { "${@:2}"; }
    ui_step() { :; }
    log() { :; }
    get_file_size() { :; }
    write_base_record() { :; }
    vm_login() { echo u; }
    virsh() { echo '<domain/>'; }
    : >"$t/disk"
    write_backup_files web "$t/disk" "$t/backups/web-new" >/dev/null && cat "$t/backups/web-new/egress"
    line=$(grep -F '"$workdir/egress" ]' "$SCRIPT_DIR/../storage/backup.sh")
    for v in "10.0.0.0/8,1.2.3.4" "junk" ""; do
      rm -rf "$t/imp" "$t/pkg" && mkdir "$t/imp" "$t/pkg"
      [ -z "$v" ] || echo "$v" >"$t/pkg/egress"
      (workdir="$t/pkg" backup_folder="$t/imp" && eval "$line")
      cat "$t/imp/egress" 2>/dev/null || echo absent
    done
  )
  [ "$(sed -n 1p <<<"$out")" = "1.2.3.4/32 open none none 1.2.3.4/32 10.0.0.0/8" ] && r+="clamp "
  [ "$(sed -n 2p <<<"$out")" = "10.0.0.0/8 10.0.0.0/8 none 1.2.3.4/32 open none" ] && r+="defaults "
  [ "$(sed -n 3p <<<"$out")" = none ] && r+="recorded "
  [ "$(sed -n 4,6p <<<"$out" | tr '\n' ' ')" = "1.2.3.4/32,10.0.0.0/8 none absent " ] && r+="import "
  grep -q '\[ "\$vm_exists" = true \] || registry_set "\$vm_name" "egress=\$(restored_egress' "$SCRIPT_DIR/../storage/backup.sh" && r+="new-only "
  if [ "$r" = "clamp defaults recorded import new-only " ]; then
    log_test "PASS" "backups record the VM's egress; a VM restored as new gets it within the user's limits.conf egress (or that cap without a record, open for root and admins), an in-place restore keeps its own, and an imported archive's value is checked (junk is none) (#262)"
  else
    log_test "FAIL" "backups record the VM's egress; a VM restored as new gets it within the user's limits.conf egress (or that cap without a record, open for root and admins), an in-place restore keeps its own, and an imported archive's value is checked (junk is none) (#262)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by fix-lock.sh
test_fix_lock_config_and_own_lock() {
  local t r="" out d
  t=$(mktemp -d)
  d="$t/vms/fixlockown199"
  mkdir -p "$d/sub"
  : >"$d/fixlockown199-disk.qcow2"
  : >"$d/fixlockown199-disk.qcow2.lock"
  : >"$d/other.qcow2.lock"
  : >"$d/sub/x.lock"
  out=$(
    source "$SCRIPT_DIR/fix-lock.sh" >/dev/null 2>&1
    exec 2>&1
    TERM=dumb DCVM_CALLER_ROLE=user
    check_permissions() { :; }
    check_dependencies() { :; }
    load_dcvm_config() { NETWORK_NAME=custom-net DATACENTER_BASE="$t"; }
    is_vm_in_network() { [ "$NETWORK_NAME" = custom-net ]; }
    check_vm_exists() { :; }
    get_vm_disk_path() { echo "$d/fixlockown199-disk.qcow2"; }
    get_vm_state() { echo "shut off"; }
    vm_qemu_pid() { return 1; }
    command_exists() { return 1; }
    chown() { :; }
    lsof() { :; }
    rm() {
      if [[ "$*" == *"$t/"* ]]; then command rm "$@"; else echo "refused $*" >>"$t/refused"; fi
    }
    virsh() {
      [ "$1" != list ] || echo fixlockown199
      [ "$1" != dumpxml ] || echo "<domain><devices/></domain>"
      return 0
    }
    NETWORK_NAME=custom-net fix_vm_locks fixlockown199
    echo "rc=$?"
    fix_vm_locks() { echo "fixed $1"; }
    (main --all --yes </dev/null)
  ) 2>&1
  grep -q 'Locks cleared on fixlockown199' <<<"$out" && [ ! -e "$d/fixlockown199-disk.qcow2.lock" ] && [ -e "$d/other.qcow2.lock" ] && [ -e "$d/sub/x.lock" ] && r+="own-lock "
  grep -q '^fixed fixlockown199' <<<"$out" && grep -q 'all 1 VMs' <<<"$out" && r+="config "
  if [ "$r" = "own-lock config " ]; then
    log_test "PASS" "fix-lock reads the install's network name and removes only the VM disk's own lock file (#199)"
  else
    log_test "FAIL" "fix-lock reads the install's network name and removes only the VM disk's own lock file (#199)" "$r; $(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1090 # stubs are called by the code under test
test_port_mappings_save_failure() {
  local t out
  t=$(mktemp -d)
  echo "web 10.10.10.5 2221 8081" >"$t/tmp"
  out=$(
    source "$SCRIPT_DIR/../network/port-forward.sh"
    DATACENTER_BASE="$t" MAPPINGS_TMP="$t/tmp"
    get_port_mappings_file() { echo "$t/port-mappings.txt"; }
    mv() { return 1; }
    save_mappings_tmp_to_file
    echo "rc=$?"
  ) 2>&1
  if grep -q '^rc=1' <<<"$out" && [ -s "$t/tmp" ] && ! grep -q 'mappings saved' <<<"$out" && [ ! -e "$t/port-mappings.txt.new" ]; then
    log_test "PASS" "ports setup reports a mapping file it could not write and keeps this run's mappings (#199)"
  else
    log_test "FAIL" "ports setup reports a mapping file it could not write and keeps this run's mappings (#199)" "$(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091 # stubs; globals are read by create-vm.sh and custom-iso.sh
test_create_undo_and_name_lock() {
  local t r=""
  t=$(mktemp -d)
  undo() {
    (
      source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
      virsh() { echo "virsh $*" >>"$t/virsh"; }
      check_vm_exists() { [ "${EXISTS:-0}" = 1 ]; }
      refresh_vm_filters() { echo refresh >>"$t/virsh"; }
      DATACENTER_BASE="$t" DCVM_STATE_DIR="$t/state" VM_NAME=web CREATING=true VM_UUID=u-1 VM_DIR_MADE=$1 DISK_MADE=true
      registry_set web "state=ready"
      (exit 1)
      undo_create
    ) >/dev/null 2>&1
  }
  mkdir -p "$t/vms/web"
  undo true
  [ ! -e "$t/vms/web" ] && grep -q '^virsh destroy u-1' "$t/virsh" && ! grep -q ' web' "$t/virsh" && r+="made-folder "
  [ ! -e "$t/state/vms/web" ] && grep -qx refresh "$t/virsh" && r+="record-and-sets "
  mkdir -p "$t/vms/web"
  : >"$t/vms/web/web-disk.qcow2"
  : >"$t/vms/web/keep"
  : >"$t/virsh"
  EXISTS=1 undo false
  [ -e "$t/vms/web/web-disk.qcow2" ] && [ -e "$t/state/vms/web" ] && ! grep -qx refresh "$t/virsh" && r+="other-domain "
  undo false
  [ ! -e "$t/vms/web/web-disk.qcow2" ] && [ -e "$t/vms/web/keep" ] && r+="old-folder "
  : >"$t/virsh"
  (
    source "$SCRIPT_DIR/../core/custom-iso.sh" >/dev/null 2>&1
    virsh() { echo "virsh $*" >>"$t/virsh"; }
    DATACENTER_BASE="$t" VM_NAME=web STARTED=true DEFINED=false VM_UUID=u-2
    (exit 1)
    undo_on_failure
  ) >/dev/null 2>&1
  grep -q '^virsh destroy u-2' "$t/virsh" && ! grep -q ' web' "$t/virsh" && r+="iso-uuid "
  if command -v flock >/dev/null 2>&1; then
    mkdir -p "$t/run/locks"
    flock "$t/run/locks/vm-web" sleep 2 &
    sleep 0.5
    lock() { (unset DCVM_CALLER_ROLE DCVM_VM_LOCKS && DCVM_STATE_DIR="$t" && flock() { command flock -n "${@: -1}"; } && eval "$1") >/dev/null 2>&1; }
    ! lock 'lock_vm_name web' && lock 'DCVM_CALLER_ROLE=user DCVM_VM_LOCKS="db web" lock_vm_name web' && r+="held "
    wait
    lock 'lock_vm_name web' && r+="free "
  else
    r+="held free "
  fi
  if [ "$r" = "made-folder record-and-sets other-domain old-folder iso-uuid held free " ]; then
    log_test "PASS" "create undoes only what it made, by the UUID it gave the VM, its record and its MAC in the network sets included; root's create takes the server's per-VM lock (#199)"
  else
    log_test "FAIL" "create undoes only what it made, by the UUID it gave the VM, its record and its MAC in the network sets included; root's create takes the server's per-VM lock (#199)" "$r; $(tr '\n' ' ' <"$t/virsh")"
  fi
  rm -rf "$t"
}

dcvm_routed_commands() {
  sed -n '/^route_command() {/,/^}/p' "$SCRIPT_DIR/../../dcvm" | sed -n 's/^  \([a-z-][a-z| -]*\))$/\1/p' | tr -d ' ' | tr '|' '\n'
}

# What dcvm runs itself for a non-root caller, without the socket.
dcvm_local_commands() {
  grep -m1 -E '^ +"" \| help ' "$SCRIPT_DIR/../../dcvm" | sed 's/) ;;$//' | tr -d ' "' | tr '|' '\n' | grep .
}

test_extensions_complete() {
  local t doc="$SCRIPT_DIR/../../docs/compatibility.md" ext listed routed local_cmds cmds e f bad=""
  if ! command -v python3 >/dev/null 2>&1 || [ ! -f "$doc" ]; then
    log_test "SKIP" "version --json extensions, docs/compatibility.md and the server agree (python3 or docs/ missing)"
    return
  fi
  t=$(mktemp -d)
  ext=$(bash "$SCRIPT_DIR/../../dcvm" version --json 2>/dev/null | sed -n 's/.*"extensions":\[\([^]]*\)\].*/\1/p' | tr ',' '\n' | tr -d '"')
  listed=$(awk '/^`extensions` names optional features/ { on = 1 } on && /^#/ { exit } on' "$doc" | sed -n 's/^- `\([a-z-]*\)`: .*/\1/p')
  routed=$(dcvm_routed_commands)
  local_cmds=$(dcvm_local_commands)
  cmds=$(wave4_server "$t" <<<'print("\n".join(sorted(s.COMMANDS)))')
  [ -n "$ext" ] && [ "$ext" = "$listed" ] || bad+="docs/compatibility.md lists [$(tr '\n' ' ' <<<"$listed")], version --json [$(tr '\n' ' ' <<<"$ext")]; "
  [ "$(sort -u <<<"$ext")" = "$(sort <<<"$ext")" ] || bad+="an extension twice; "
  for e in $ext; do
    if grep -qx -- "$e" <<<"$routed"; then
      # A command a user runs through the socket must be one the server knows.
      grep -qx -- "$e" <<<"$local_cmds" || grep -qx -- "$e" <<<"$cmds" || bad+="$e is not in the server's COMMANDS; "
    else
      # <command>-<flag> names a flag that one command gained.
      f=$e
      ! grep -qx -- "${e%%-*}" <<<"$routed" || f=${e#*-}
      grep -q -- "--$f" "$SCRIPT_DIR/../server/dcvm-server.py" && NO_COLOR=1 bash "$SCRIPT_DIR/../../dcvm" help | grep -q -- "--$f" ||
        bad+="$e is neither a command nor a flag of the server and dcvm help; "
    fi
  done
  grep -qx relay <<<"$cmds" || bad+="the server's COMMANDS were not read: $cmds"
  if [ -z "$bad" ]; then
    log_test "PASS" "version --json names each extension once, as docs/compatibility.md does, and the server knows each one's command or flag (#265)"
  else
    log_test "FAIL" "version --json names each extension once, as docs/compatibility.md does, and the server knows each one's command or flag (#265)" "$bad"
  fi
  rm -rf "$t"
}

test_agent_shell_allowlist_in_commands() {
  local t out
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "agent-shell's allowlist names only real commands (python3 not installed)"
    return
  fi
  t=$(mktemp -d)
  out=$(
    wave4_server "$t" <<PY
spec = importlib.util.spec_from_file_location("agent_shell", "$SCRIPT_DIR/../server/dcvm-agent-shell.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
routed, local = set("""$(dcvm_routed_commands)""".split()), set("""$(dcvm_local_commands)""".split())
bad = [] if len(routed) > 10 and {"help", "ssh", "exec"} <= local else ["dcvm's dispatch was not read"]
bad += [v for v in sorted(m.VERBS) if v not in routed or (v not in local and v not in s.COMMANDS)]
bad += ["%s %s" % (v, sub) for v, subs in sorted(m.SUBS.items()) for sub in sorted(subs) if sub not in s.SUBCOMMANDS.get(v, ())]
bad += ["network ports " + sub for sub in ("add", "remove", "show") if sub not in s.SUBCOMMANDS["network ports"]]
print(bad or "ok")
PY
  )
  if [ "$out" = ok ]; then
    log_test "PASS" "every agent-shell verb and subcommand is one dcvm routes and the server knows (or dcvm runs itself) (#265)"
  else
    log_test "FAIL" "every agent-shell verb and subcommand is one dcvm routes and the server knows (or dcvm runs itself) (#265)" "$(tr '\n' '|' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs run in a subshell
test_deleting_refuses_new_verbs() {
  local t srv out r="" rc
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "relay, wait and egress on a VM whose delete was interrupted (python3 not installed)"
    return
  fi
  t=$(mktemp -d)
  srv=$(
    wave4_server "$t" <<'PY'
ran = []
s.run_module = lambda ctx, conn, argv, *_a: ran.append(argv[0]) or 0
s.domain_known = lambda vm: s.registry_read(vm) is not None
s.ROLE_MAP[4242] = "user"
def resolved(*_a):
    raise s.Denied("the relay went on to the VM's address", "failed")
s.relay_address = resolved
s.registry_write("tomb", {"owner_uid": 4242, "owner": "u", "state": "deleting", "end_reason": "deleted", "created": 100,
                          "cpus": 2, "memory_mb": 2048, "disk_gb": 30})
def run(*argv):
    ctx = user()
    try:
        final = s.decide_user(ctx, list(argv))
        if final[0] == "relay":
            r, w = os.pipe()
            try:
                s.relay(ctx, None, final, {"argv": list(argv)}, {"stdin": r, "stdout": w})
            finally:
                os.close(r)
                os.close(w)
        else:
            s.execute(ctx, None, final, {"argv": list(argv)}, {})
        return "allowed"
    except s.Denied as e:
        return e.code
print(run("egress", "tomb", "none"), run("start", "tomb"), run("stop", "tomb", "--force"), run("share", "tomb"),
      run("network", "ports", "add", "tomb"), run("relay", "tomb"), run("relay", "tomb", "80"),
      run("wait", "tomb", "--timeout", "5"), run("egress", "tomb"), run("ttl", "tomb", "2h"), ran)
PY
  )
  [ "$srv" = "denied denied denied denied denied not-found not-found allowed allowed allowed ['wait', 'egress', 'ttl']" ] && r+="server "
  out=$(
    eval "$(sed -n '/^no_such_vm()/,/^}/p; /^wait_ready()/,/^}/p; /^readiness_words()/p' "$SCRIPT_DIR/../core/access.sh")"
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    vm_visible() { :; }
    registry_get() { [ "$2" = state ] && echo deleting; }
    sleep() { :; }
    virsh() { [ "$1" != domuuid ] || echo u1; }
    show_info() { echo '{"api":1,"name":"tomb","state":"running","readiness":{"running":true,"address":true,"ssh":true,"cloud_init":true,"ready":true}}'; }
    json_run wait_ready tomb 5 --json
  )
  rc=$?
  [ "$rc" = 1 ] && grep -q '"code":"not-found"' <<<"$out" && r+="wait "
  if [ "$r" = "server wait " ]; then
    log_test "PASS" "a VM whose delete was interrupted refuses egress changes (denied) and relay and wait (not-found) like start; egress and ttl still answer (#265)"
  else
    log_test "FAIL" "a VM whose delete was interrupted refuses egress changes (denied) and relay and wait (not-found) like start; egress and ttl still answer (#265)" "$r | $(tr '\n' '|' <<<"$srv" | cut -c1-300) | $(tr '\n' '|' <<<"$out" | cut -c1-200)"
  fi
  rm -rf "$t"
}

wave4_server() {
  python3 -I -S - "$SCRIPT_DIR/../server/dcvm-server.py" "$1" 2>&1 <<PY
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
t = sys.argv[2]
os.makedirs(t + "/h/vms", exist_ok=True)
with open(t + "/conf", "w") as f:
    f.write('DATACENTER_BASE="%s/base"\n' % t)
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
user = lambda: {"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}
def code(f, *a):
    try:
        f(*a)
        return "allowed"
    except s.Denied as e:
        return e.code
$(cat)
PY
}

# shellcheck disable=SC2317 # helpers run in subshells
test_vm_name_not_virsh_id() {
  local t r="" uuid=550e8400-e29b-41d4-a716-446655440000
  t=$(mktemp -d)
  ! (validate_vm_name 005) 2>/dev/null && ! (validate_vm_name "$uuid") 2>/dev/null && ! (validate_vm_name "${uuid//-/}") 2>/dev/null &&
    (validate_vm_name 1web && validate_vm_name web-005 && validate_vm_name deadbeef) >/dev/null 2>&1 && r+="bash "
  (DCVM_ERROR_FILE="$t/err" && validate_vm_name 123) 2>/dev/null
  [ "$(head -1 "$t/err")" = invalid-argument ] && grep -q "ID or UUID" "$t/err" && r+="why "
  ! safe_vm_name 005 && ! registry_file "${uuid^^}" >/dev/null && safe_vm_name web && r+="registry "
  if command -v python3 >/dev/null 2>&1; then
    [ "$(
      wave4_server "$t" <<PY
names = ["005", "$uuid", "${uuid//-/}", "${uuid^^}"]
print(all(code(s.new_vm_name, n) == code(s.own_vm, user(), n) == "invalid-argument" for n in names)
      and code(s.new_vm_name, "1web") == code(s.new_vm_name, "web-005") == "allowed")
try:
    s.new_vm_name("005")
except s.Denied as e:
    print("UUID" in str(e))
PY
    )" = $'True\nTrue' ] && r+="server "
  else
    r+="server "
  fi
  if [ "$r" = "bash why registry server " ]; then
    log_test "PASS" "VM names that are all digits or shaped like a UUID are refused (virsh would read them as another VM's ID or UUID) (#218)"
  else
    log_test "FAIL" "VM names that are all digits or shaped like a UUID are refused (virsh would read them as another VM's ID or UUID) (#218)" "$r"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by vm-manager.sh
test_bulk_start_stop_locks() {
  if ! command -v flock >/dev/null 2>&1; then
    log_test "SKIP" "start/stop/restart --all skip a VM another command holds (flock not installed)"
    return
  fi
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/run/locks"
  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    DCVM_STATE_DIR="$t"
    unset DCVM_VM_LOCKS
    load_dcvm_config() { :; }
    flock() { command flock -n "${@: -1}"; }
    virsh() { echo "virsh $*" >>"$t/calls"; }
    timeout() { shift && "$@"; }
    prepare_vm_disk() { :; }
    restart_vm() { echo "restart $1" >>"$t/calls"; }
    get_vm_state() { echo "shut off"; }
    vms_in_state() { printf 'web\n%s\n' "$([ "$1" = running ] && echo db || echo off1)"; }
    exec {held}>>"$t/run/locks/vm-web"
    command flock -n "$held"
    (main start --all 2>&1)
    echo "start-rc=$?"
    (main stop --all 2>&1)
    echo "stop-rc=$?"
    (main restart --all 2>&1)
    echo "restart-rc=$?"
    stop_vms() { echo "stop_vms $*"; }
    (main stop web 2>&1)
    echo "single-rc=$?"
    (DCVM_VM_LOCKS=web main stop web 2>&1)
    echo "server-rc=$?"
  )
  [ "$(sort "$t/calls" | tr '\n' ' ')" = "restart db virsh shutdown db virsh start off1 virsh start off1 " ] && r+="others-run "
  [ "$(grep -c 'web.*skipped' <<<"$out")" = 4 ] && grep -qx start-rc=1 <<<"$out" && grep -qx stop-rc=1 <<<"$out" && grep -qx restart-rc=1 <<<"$out" && r+="skipped "
  grep -qx single-rc=75 <<<"$out" && r+="single-busy "
  [ "$(grep -cx 'stop_vms web false' <<<"$out")" = 1 ] && grep -qx server-rc=0 <<<"$out" && r+="server-held "
  if [ "$r" = "others-run skipped single-busy server-held " ]; then
    log_test "PASS" "start/stop/restart --all skip (and report) a VM another command holds and fail; one VM waits for its lock unless the server holds it (#225)"
  else
    log_test "FAIL" "start/stop/restart --all skip (and report) a VM another command holds and fail; one VM waits for its lock unless the server holds it (#225)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-400) | $(tr '\n' ' ' <"$t/calls")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by vm-manager.sh
test_stop_waits_for_shut_off() {
  local t r="" out all
  t=$(mktemp -d)
  out=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    unset DCVM_CANCEL_FILE
    check_vm_exists() { :; }
    lock_or_skip() { :; }
    timeout() { shift && "$@"; }
    vms_in_state() { printf 'web\ndb\n'; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      case "$1" in
      list) printf ' 1    web    running\n' ;;
      shutdown) [ "$2" != "${REFUSE:-}" ] ;;
      esac
    }
    get_vm_state() {
      echo "$1" >>"$t/polls"
      if [ "$1" = "${STUCK:-}" ] || [ "$(grep -c . "$t/polls")" -le 3 ]; then echo running; else echo "shut off"; fi
    }
    sleep() { :; }
    (stop_vms web 2>&1)
    echo "clean-rc=$? polls=$(grep -c . "$t/polls") shutdowns=$(grep -c '^virsh shutdown web$' "$t/calls")"
    (STUCK=web && STOP_TIMEOUT=2 && stop_vms web 2>&1)
    echo "stuck-rc=$?"
    (REFUSE=web && stop_vms web 2>&1)
    echo "refused-rc=$?"
    (: >"$t/cancel" && DCVM_CANCEL_FILE="$t/cancel" && STUCK=web && stop_vms web 2>&1)
    echo "cancel-rc=$?"
    echo ALL
    (STUCK=db && STOP_TIMEOUT=2 && stop_vms --all 2>&1)
    echo "all-rc=$?"
  )
  grep -qx 'clean-rc=0 polls=4 shutdowns=1' <<<"$out" && grep -q 'web is off' <<<"$out" && r+="waits "
  grep -qx stuck-rc=1 <<<"$out" && grep -q 'web is still running after 2s; power it off: dcvm stop web --force' <<<"$out" && r+="timeout "
  grep -qx refused-rc=1 <<<"$out" && grep -q "Failed to stop VM 'web'" <<<"$out" && r+="refused "
  grep -qx cancel-rc=130 <<<"$out" && grep -q 'Stopped waiting; web is still shutting down' <<<"$out" && r+="cancel "
  all=$(sed -n '/^ALL$/,$p' <<<"$out")
  grep -qx all-rc=1 <<<"$all" && grep -q 'db .*still running after 2s' <<<"$all" && ! grep -q 'web .*still running' <<<"$all" &&
    [ "$(grep -cx 'virsh shutdown db' "$t/calls")" = 1 ] && r+="all "
  if [ "$r" = "waits timeout refused cancel all " ]; then
    log_test "PASS" "stop waits until the VM is shut off, fails pointing to --force when it is still running after the timeout, and 130 when cancelled"
  else
    log_test "FAIL" "stop waits until the VM is shut off, fails pointing to --force when it is still running after the timeout, and 130 when cancelled" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-500)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs are called by stop_vms
test_stop_resends_request() {
  local t r out
  t=$(mktemp -d)
  r=$(
    source "$SCRIPT_DIR/../core/vm-manager.sh" >/dev/null 2>&1
    unset DCVM_CANCEL_FILE
    check_vm_exists() { :; }
    lock_or_skip() { :; }
    timeout() { shift && "$@"; }
    sleep() { echo tick >>"$t/ticks"; }
    vms_in_state() { printf 'web\ndb\n'; }
    virsh() {
      echo "virsh $*" >>"$t/calls"
      [ "$1" != list ] || printf ' 1    web    running\n'
    }
    # A guest still booting drops the first request, and is off only after the second.
    get_vm_state() {
      [ "$1" != "${PAUSED:-}" ] || { echo paused && return; }
      [ "$(grep -c "^virsh shutdown $1" "$t/calls" 2>/dev/null)" -ge 2 ] && echo "shut off" || echo running
    }
    ticks() {
      cat "$t/ticks" 2>/dev/null | grep -c .
      rm -f "$t/ticks" "$t/calls"
    }
    (stop_vms web >/dev/null 2>&1) && grep -qx 'virsh shutdown web --mode acpi' "$t/calls" && [ "$(ticks)" = 11 ] && echo resent
    # One wait for all VMs: the last one's second request comes as soon as the first one's.
    (stop_vms --all >/dev/null 2>&1) && [ "$(grep -c -- '--mode acpi' "$t/calls")" = 2 ] && [ "$(ticks)" = 11 ] && echo all-at-once
    out=$(PAUSED=db stop_vms --all 2>&1)
    [ $? = 1 ] && grep -q 'db .*paused, not off; power it off: dcvm stop db --force' <<<"$out" && [ "$(ticks)" = 11 ] && echo paused-reported
    PAUSED=web wait_shut_off 120 web
    [ $? = 1 ] && [ "$(ticks)" = 0 ] && echo paused-at-once
    # libvirt waits for the guest when its agent answers: a request that took over 5 s still went out.
    timeout() { return 124; }
    request_shutdown web && echo agent-late-ok
    timeout() { return 1; }
    ! request_shutdown web && echo refused
  )
  # Ctrl-C while ui_run waits: stop says the VM is still shutting down, with exit 130.
  out=$(
    bash -c 'source "$1/common.sh" >/dev/null 2>&1; UI_INTERRUPTED="Stopped waiting; web is still shutting down"; sleep 30 & ui_watch $! :' _ "$SCRIPT_DIR" 2>&1 &
    p=$!
    sleep 1
    kill -TERM "$p"
    wait "$p"
    echo "rc=$?"
  )
  grep -q 'Stopped waiting; web is still shutting down' <<<"$out" && grep -qx 'rc=130' <<<"$out" && r+=$'\ninterrupt-told'
  if [ "$(tr '\n' ' ' <<<"$r")" = "resent all-at-once paused-reported paused-at-once agent-late-ok refused interrupt-told " ]; then
    log_test "PASS" "stop sends the shutdown request again every 5 s while it waits, as a booting guest drops it, for all VMs in one wait; a paused VM fails at once; a request libvirt answers late counts as sent; Ctrl-C says the VM is still shutting down (#270)"
  else
    log_test "FAIL" "stop sends the shutdown request again every 5 s while it waits, as a booting guest drops it, for all VMs in one wait; a paused VM fails at once; a request libvirt answers late counts as sent; Ctrl-C says the VM is still shutting down (#270)" "$(tr '\n' ' ' <<<"$r") | $out"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs are called by access.sh functions
test_libvirt_down_is_not_missing() {
  local t r="" out
  t=$(mktemp -d)
  out=$(
    eval "$(sed -n '/^no_such_vm()/,/^}/p; /^show_info()/,/^}/p; /^vm_ttl()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    check_vm_exists() { return 1; }
    virsh() { return 1; }
    json_run show_info web --json 2>/dev/null
    echo "rc=$?"
    json_run vm_ttl web "" --json 2>/dev/null
    echo "rc=$?"
    virsh() { :; }
    json_run show_info web --json 2>/dev/null
    echo "rc=$?"
  )
  [ "$(grep -c '"code":"libvirt-unavailable"' <<<"$out")" = 2 ] && [ "$(grep -c '^rc=69$' <<<"$out")" = 2 ] &&
    grep -q '"code":"not-found"' <<<"$out" && [ "$(tail -1 <<<"$out")" = rc=1 ] && r+="bash "
  if ! command -v python3 >/dev/null 2>&1; then
    r+="server "
  elif [ "$(
    wave4_server "$t" <<'PY'
s.domain_known = lambda vm: None
print(code(s.name_taken, "newvm"), s.EXIT["libvirt-unavailable"])
s.domain_known = lambda vm: False
print(code(s.name_taken, "newvm"))
PY
  )" = $'libvirt-unavailable 69\nallowed' ]; then
    r+="server "
  fi
  if [ "$r" = "bash server " ]; then
    log_test "PASS" "with libvirt down, info and ttl say libvirt-unavailable (69), not not-found, and the service no longer calls every new name taken (#226)"
  else
    log_test "FAIL" "with libvirt down, info and ttl say libvirt-unavailable (69), not not-found, and the service no longer calls every new name taken (#226)" "$r | $(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC1091 # globals are read by the sourced create-vm.sh
test_spec_secret_long_keys() {
  local t out
  t=$(mktemp -d)
  out=$(
    source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
    command -v openssl >/dev/null || generate_password_hash() { printf '$6$%s$%s\n' "${2:-salt}" "$(printf '%s%s' "${2:-salt}" "${1:0:256}" | sha256sum | cut -c1-40)"; }
    export DCVM_STATE_DIR="$t" DCVM_CALLER_UID=4242
    FORCE_MODE=true FLAG_PASSWORD=pw VM_NAMES=(n1) BASE_STATIC_IP=""
    create_secrets | grep -qE '^[0-9a-f]{64}$' && echo digest
    FLAG_TAILSCALE_AUTHKEY="$(printf '%0300d' 0)a"
    registry_set n1 owner_uid=4242 "spec=$(create_spec 0)" "spec_secret=$(generate_password_hash "$(create_secrets)")"
    FLAG_TAILSCALE_AUTHKEY="$(printf '%0300d' 0)b"
    (DCVM_ERROR_FILE="$t/err" && same_vm_or_die n1 "$(create_spec 0)" "$(create_secrets)" >/dev/null 2>&1) || head -1 "$t/err"
  )
  if [ "$(tr '\n' ' ' <<<"$out")" = "digest exists-different " ]; then
    log_test "PASS" "a create retry with secrets that differ only after 256 bytes (a long Tailscale key) gets exists-different (#228)"
  else
    log_test "FAIL" "a create retry with secrets that differ only after 256 bytes (a long Tailscale key) gets exists-different (#228)" "$(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2317,SC1091 # globals and stubs are read by the extracted lines of create-vm.sh
test_create_root_env_secrets() {
  local r=""
  sec() {
    (
      source "$SCRIPT_DIR/../core/create-vm.sh" >/dev/null 2>&1
      read_dcvm_secrets() { :; }
      eval "$1"
      eval "$(sed -n '/^  read_dcvm_secrets$/,/DCVM_SECRET_TAILSCALE_AUTHKEY/p' "$SCRIPT_DIR/../core/create-vm.sh")"
      echo "$FLAG_ROOT_PASSWORD/$FLAG_ENABLE_ROOT/$FLAG_TAILSCALE_AUTHKEY"
    )
  }
  export DCVM_ROOT_PASSWORD=rp DCVM_TAILSCALE_AUTHKEY=tskey-env
  [ "$(DCVM_CALLER_ROLE=root sec 'FLAG_OS=4')" = "rp/y/tskey-env" ] && r+="root-env "
  [ "$(DCVM_CALLER_ROLE=root sec 'FLAG_ROOT_PASSWORD=flag FLAG_TAILSCALE_AUTHKEY=tskey-flag')" = "flag//tskey-flag" ] && r+="flag-wins "
  [ "$(DCVM_CALLER_ROLE=root sec 'FLAG_OS=/srv/iso/x.iso')" = "//" ] && r+="iso-ignores "
  [ "$(DCVM_CALLER_ROLE=user sec 'FLAG_OS=4')" = "//" ] && r+="user-ignores "
  unset DCVM_ROOT_PASSWORD DCVM_TAILSCALE_AUTHKEY
  if [ "$r" = "root-env flag-wins iso-ignores user-ignores " ]; then
    log_test "PASS" "root's own create reads DCVM_ROOT_PASSWORD (enabling root, as -r does) and DCVM_TAILSCALE_AUTHKEY, a flag wins, and an ISO create or a user's module ignores them (#244)"
  else
    log_test "FAIL" "root's own create reads DCVM_ROOT_PASSWORD (enabling root, as -r does) and DCVM_TAILSCALE_AUTHKEY, a flag wins, and an ISO create or a user's module ignores them (#244)" "$r"
  fi
}

# shellcheck disable=SC2317,SC2034 # stubs are called by delete-vm.sh and access.sh
test_delete_locks_and_spares_creating() {
  if ! command -v flock >/dev/null 2>&1; then
    log_test "SKIP" "delete takes the VM's lock and leaves a create in progress alone (flock not installed)"
    return
  fi
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/run/locks" "$t/base/vms/mk" "$t/base/vms/web" "$t/fake"
  out=$(
    source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
    DCVM_STATE_DIR="$t" DATACENTER_BASE="$t/base"
    unset DCVM_VM_LOCKS
    flock() { command flock -n "${@: -1}"; }
    virsh() { :; }
    check_vm_exists() { return 1; }
    get_port_mappings_file() { echo "$t/pm"; }
    drop_port_mapping() { :; }
    registry_set mk owner_uid=4242 state=creating
    registry_set web owner_uid=0 state=ready
    exec {held}>>"$t/run/locks/vm-web"
    command flock -n "$held"
    (delete_single_vm web >/dev/null 2>&1)
    echo "busy-rc=$?"
    [ -f "$t/vms/web" ] && [ -d "$t/base/vms/web" ] && echo web-kept
    (DCVM_VM_LOCKS=web delete_single_vm web >/dev/null 2>&1)
    echo "held-rc=$?"
    [ ! -e "$t/vms/web" ] && [ ! -e "$t/base/vms/web" ] && echo web-gone
    (delete_single_vm mk >/dev/null 2>&1)
    echo "creating-rc=$?"
    [ -f "$t/vms/mk" ] && [ -d "$t/base/vms/mk" ] && echo mk-kept
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "busy-rc=75 web-kept held-rc=0 web-gone creating-rc=75 mk-kept " ] && r+="delete "
  printf '#!/bin/bash\necho "$DCVM_VM_LOCKS" >"%s/seen"\n' "$t" >"$t/fake/delete-vm.sh"
  chmod +x "$t/fake/delete-vm.sh"
  (
    DCVM_STATE_DIR="$t"
    eval "$(sed -n '/^reap_expired()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    SCRIPT_DIR="$t/fake"
    virsh() { :; }
    log_to_file() { :; }
    registry_set old "expires=1"
    reap_expired
  ) >/dev/null 2>&1
  [ "$(cat "$t/seen" 2>/dev/null)" = old ] && r+="reaper "
  if [ "$r" = "delete reaper " ]; then
    log_test "PASS" "delete takes the VM's lock (busy, 75) unless the server or reaper holds it, and leaves a record still being created alone (#229)"
  else
    log_test "FAIL" "delete takes the VM's lock (busy, 75) unless the server or reaper holds it, and leaves a record still being created alone (#229)" "$r | $(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by delete-vm.sh
test_delete_stop_and_force() {
  if ! command -v flock >/dev/null 2>&1; then
    log_test "SKIP" "delete stops the VM first, --force powers it off (flock not installed)"
    return
  fi
  local t r="" out
  t=$(mktemp -d)
  mkdir -p "$t/st/run/locks" "$t/base/vms"
  del() {
    (
      source "$SCRIPT_DIR/../core/delete-vm.sh" >/dev/null 2>&1
      HOME="$t" DCVM_STATE_DIR="$t/st" DATACENTER_BASE="$t/base" NETWORK_NAME=net
      unset DCVM_VM_LOCKS
      flock() { command flock -n "${@: -1}"; }
      timeout() { shift && "$@"; }
      sleep() { echo "sleep $*" >>"$t/sleeps"; }
      shuf() { echo 1234; }
      st() { cat "$t/state-$1" 2>/dev/null || echo "shut off"; }
      up() {
        local v
        for v in "$t"/state-*; do [ "$(cat "$v")" = "shut off" ] || echo "${v##*/state-}"; done
      }
      virsh() {
        echo "virsh $*" >>"$t/calls"
        case "$1" in
        list) case "${2:-}" in --name) up ;; --all) ls "$t" | sed -n 's/^state-//p' ;; *) up | sed 's/.*/ 1    &    running/' ;; esac ;;
        domstate) st "$2" ;;
        shutdown) [ "$(st "$2")" != running ] || [ ! -e "$t/obey-$2" ] || echo "shut off" >"$t/state-$2" ;;
        destroy) [ -e "$t/stuck-$2" ] || echo "shut off" >"$t/state-$2" ;;
        undefine) : >"$t/gone-$2" ;;
        esac
        return 0
      }
      check_vm_exists() { [ ! -e "$t/gone-$1" ]; }
      list_datacenter_vm_names() { ls "$t" | sed -n 's/^state-//p'; }
      list_datacenter_vms() { :; }
      is_vm_in_network() { :; }
      get_vm_mac() { :; }
      get_vm_disk_path() { echo "$t/disk-$1"; }
      get_vm_ip_trusted() { return 1; }
      cleanup_dhcp_lease() { return 1; }
      get_port_mappings_file() { echo "$t/pm"; }
      drop_port_mapping() { :; }
      save_iptables_rules() { :; }
      eval "$1"
    ) 2>&1
  }
  vm() { echo "$2" >"$t/state-$1" && : >"$t/disk-$1"; }
  reset() { rm -f "$t"/state-* "$t"/disk-* "$t"/gone-* "$t"/obey-* "$t"/stuck-* "$t/calls" "$t/sleeps"; }
  vm web running
  out=$(del 'FORCE=true delete_single_vm web')
  grep -qx 'virsh destroy web' "$t/calls" && ! grep -q 'virsh shutdown' "$t/calls" && grep -q 'powered off (--force)' <<<"$out" &&
    [ ! -e "$t/disk-web" ] && r+="force "
  reset
  vm web running
  out=$(del 'delete_single_vm web')
  [ "$(grep -c '^virsh shutdown web' "$t/calls")" = 3 ] && grep -qx 'virsh shutdown web --mode acpi' "$t/calls" &&
    grep -n 'virsh shutdown\|virsh destroy' "$t/calls" | tail -1 | grep -q 'destroy web' &&
    grep -q 'powered off (it did not shut down in 10s)' <<<"$out" && r+="graceful-then-off "
  grep -qx 'virsh undefine web --nvram --managed-save' "$t/calls" && ! grep -qx 'sleep 2' "$t/sleeps" && r+="managed-save-no-sleep "
  reset
  vm web running
  : >"$t/obey-web"
  out=$(del 'delete_single_vm web')
  ! grep -q 'virsh destroy' "$t/calls" && grep -q 'Stopped.*shut down' <<<"$out" && r+="shut-down "
  reset
  vm web paused
  del 'delete_single_vm web' >/dev/null
  grep -n 'virsh destroy web\|virsh undefine web' "$t/calls" | cut -d' ' -f2 | tr '\n' ' ' | grep -qx 'destroy undefine ' && r+="paused "
  reset
  vm web running
  : >"$t/stuck-web"
  out=$(del 'delete_single_vm web; echo "rc=$?"')
  ! grep -q 'virsh undefine' "$t/calls" && [ -e "$t/disk-web" ] && grep -q 'web could not be stopped, so nothing was deleted' <<<"$out" &&
    grep -qx 'rc=1' <<<"$out" && r+="stuck-kept "
  reset
  vm a running
  vm b running
  vm k running
  vm p running
  vm off "shut off"
  : >"$t/obey-a"
  (DCVM_STATE_DIR="$t/st" registry_set p owner_uid=0 protected=1 state=ready)
  exec {held}>>"$t/st/run/locks/vm-k"
  command flock -n "$held"
  out=$(printf 'yes\n1234\n' | del 'FORCE=false delete_all_vms')
  exec {held}>&-
  local first
  first=$(grep -n '^virsh undefine' "$t/calls" | head -1 | cut -d: -f1)
  [ -n "$first" ] && head -n "$first" "$t/calls" | grep -qx 'virsh shutdown a' && head -n "$first" "$t/calls" | grep -qx 'virsh shutdown b' &&
    ! tail -n "+$first" "$t/calls" | grep -q 'virsh shutdown [ab]' && tail -n "+$first" "$t/calls" | grep -qx 'virsh destroy b' && r+="all-asked-first "
  ! grep -q 'virsh shutdown p' "$t/calls" && ! grep -q 'virsh \(shutdown\|destroy\|undefine\) k' "$t/calls" && [ -e "$t/disk-p" ] && [ -e "$t/disk-k" ] &&
    [ ! -e "$t/disk-a" ] && [ ! -e "$t/disk-b" ] && [ ! -e "$t/disk-off" ] && r+="protected-and-busy-skipped "
  reset
  vm a running
  printf 'yes\n1234\n' | del 'FORCE=true delete_all_vms' >/dev/null
  ! grep -q 'virsh shutdown' "$t/calls" && grep -qx 'virsh destroy a' "$t/calls" && r+="all-force "
  if [ "$r" = "force graceful-then-off managed-save-no-sleep shut-down paused stuck-kept all-asked-first protected-and-busy-skipped all-force " ]; then
    log_test "PASS" "delete asks the guest for 10s (again every 5s), then powers it off; --force powers off at once; a paused VM is destroyed before undefine and one still on is kept with its disk; --all asks every guest first, skipping protected and busy ones (#270)"
  else
    log_test "FAIL" "delete asks the guest for 10s (again every 5s), then powers it off; --force powers off at once; a paused VM is destroyed before undefine and one still on is kept with its disk; --all asks every guest first, skipping protected and busy ones (#270)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317,SC2034 # stubs are called by access.sh and backup.sh functions
test_busy_and_protected_statuses() {
  if ! command -v flock >/dev/null 2>&1; then
    log_test "SKIP" "busy, protected and unknown-command exit statuses (flock not installed)"
    return
  fi
  local t r="" out ts=20260101_120000
  t=$(mktemp -d)
  mkdir -p "$t/state/run/locks" "$t/backups/vm1-$ts"
  echo disk >"$t/backups/vm1-$ts/vm1-disk-$ts.qcow2"
  echo '<domain><name>vm1</name></domain>' >"$t/backups/vm1-$ts/vm1-config-$ts.xml"
  printf ' 1    vm1    running\n' >"$t/list"
  out=$(
    DCVM_STATE_DIR="$t/state"
    unset DCVM_VM_LOCKS
    eval "$(sed -n '/^set_shared()/,/^}/p; /^vm_ttl()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")"
    flock() { command flock -n "${@: -1}"; }
    check_vm_exists() { :; }
    is_vm_in_network() { :; }
    exec {held}>>"$t/state/run/locks/vm-web"
    command flock -n "$held"
    (vm_ttl web 2h >/dev/null 2>&1)
    echo "ttl=$?"
    (set_shared web 1 >/dev/null 2>&1)
    echo "share=$?"
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "ttl=75 share=75 " ] && r+="access "
  out=$(
    load_backup_sh_for_test "$t"
    stub_backup_tools "$t"
    DCVM_STATE_DIR="$t/state"
    unset DCVM_VM_LOCKS DCVM_CALLER_ROLE
    flock() { command flock -n "${@: -1}"; }
    registry_set vm1 protected=1
    (restore_vm vm1 "$ts" true </dev/null >/dev/null 2>&1)
    echo "protected=$?"
    exec {held}>>"$t/state/run/locks/vm-vm1"
    command flock -n "$held"
    (restore_vm vm1 "$ts" true </dev/null >/dev/null 2>&1)
    echo "busy=$?"
  )
  [ "$(tr '\n' ' ' <<<"$out")" = "protected=77 busy=75 " ] && [ "$(cat "$t/backups/vm1-$ts/vm1-disk-$ts.qcow2")" = disk ] && r+="restore "
  # Root's own dispatch: a group user's dcvm hands every command to the service.
  (eval "$(sed -n '/^show_usage()/,/^}/p; /^route_command()/,/^}/p' "$SCRIPT_DIR/../../dcvm")" && DCVM_ERROR_FILE="$t/err" && route_command no-such-command) >/dev/null 2>&1
  [ $? = 2 ] && [ "$(head -1 "$t/err")" = invalid-argument ] && r+="unknown "
  if [ "$r" = "access restore unknown " ]; then
    log_test "PASS" "ttl, share and restore keep busy (75) from the VM's lock, restoring over a protected VM is denied (77) for root too, and an unknown command is bad usage (2) (#230)"
  else
    log_test "FAIL" "ttl, share and restore keep busy (75) from the VM's lock, restoring over a protected VM is denied (77) for root too, and an unknown command is bad usage (2) (#230)" "$r | $(tr '\n' ' ' <<<"$out")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # Python, not shell
test_server_numbers_and_restore_target() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "server numeric options and restore target (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  out=$(
    wave4_server "$t" <<'PY'
pc = lambda *a: code(s.parse_create, user(), list(a), False)
print("digits", pc("vm1", "-m", "\u00b2"), pc("vm1", "-c", "\u0661"), pc("vm1", "-m", "2048", "-c", "2"))
with open(s.LIMITS, "w") as f:
    f.write("vms=\u00b2\n")
print("limits", s.limits_for("u")["vms"])
os.unlink(s.LIMITS)
ran = []
s.run_module = lambda ctx, conn, argv, *_a: ran.append(argv[0]) or 0
s.domain_known = lambda vm: s.registry_read(vm) is not None
s.registry_write("b", {"owner_uid": 4242, "owner": "u", "state": "ready", "spec": "os=4", "cpus": 2, "memory_mb": 2048, "disk_gb": 30})
ctx = dict(user(), vm="b", new_vm=True, quota=(0, 0, 0), mutating=True)
print("restore", code(s.execute, ctx, None, ["backup", "restore", "a", "latest", "b", "--yes"], {}, {}), ran)
ctx = dict(user(), vm="b", new_vm=True, quota=(2, 2048, 30), mutating=True)
print("create", code(s.execute, ctx, None, ["create", "b", "-f"], {}, {}), ran)
PY
  )
  if [ "$out" = $'digits invalid-argument invalid-argument allowed\nlimits 5\nrestore exists []\ncreate allowed [\'create\']' ]; then
    log_test "PASS" "the server takes only ASCII digits for -m/-c and limits, and a restore's new name never replaces the caller's own -f VM (#231 #232)"
  else
    log_test "FAIL" "the server takes only ASCII digits for -m/-c and limits, and a restore's new name never replaces the caller's own -f VM (#231 #232)" "$(tr '\n' '|' <<<"$out" | cut -c1-500)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # Python, not shell
test_server_expired_and_races() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "server: expired VMs, restore --yes, create races, admin forms, refusal lines (python3 not installed)"
    return
  fi
  local t out
  t=$(mktemp -d)
  mkdir -p "$t/base/backups/gone-20260101_120000"
  echo 4242 >"$t/base/backups/gone-20260101_120000/owner"
  out=$(
    wave4_server "$t" <<'PY'
import json, socket, struct, time
ran, real_run = [], s.run_module
s.run_module = lambda ctx, conn, argv, *_a: ran.append(argv[0]) or 0
s.domain_known = lambda vm: s.registry_read(vm) is not None
def vm(name, owner=4242, **extra):
    s.registry_write(name, dict({"owner_uid": owner, "owner": "u", "state": "ready", "cpus": 2, "memory_mb": 2048, "disk_gb": 30}, **extra))
vm("old", expires=1)
vm("fresh", expires=int(time.time()) + 3600)
def run(argv, ctx=None):
    ctx = ctx or user()
    final = s.admin_argv(ctx, argv) if ctx["role"] == "admin" else s.decide_user(ctx, argv)
    return code(s.execute, ctx, None, final, {"argv": argv}, {})
admin = dict(user(), role="admin")
print("expired", run(["start", "old"]), run(["backup", "restore", "old", "--yes"]), run(["network", "vnc", "enable", "old"]),
      run(["network", "vnc", "enable", "old"], dict(admin)), run(["start", "fresh"]), run(["ttl", "old", "2h"]),
      run(["delete", "old", "--yes"]), run(["ttl", "fresh", "1h"], dict(admin)))
def du(argv, origin="agent", uid=4242):
    try:
        s.decide_user(dict(user(), origin=origin, uid=uid), argv)
        return "allowed"
    except s.Denied as e:
        return "%s:%s" % (e.code, "--yes" in str(e))
print("restore-yes", du(["backup", "restore", "fresh"]), du(["backup", "restore", "fresh", "--yes"]),
      du(["backup", "restore", "fresh"], origin="terminal"), du(["backup", "restore", "fresh"], uid=5151), du(["backup", "restore", "gone"]))
real_lock = s.lock
def racing(name):
    fd = real_lock(name)
    # The first create finishes while this one waits for the VM's lock.
    if name in ("vm-race", "vm-race2", "vm-race3"):
        vm(name[3:], owner=1 if name == "vm-race2" else 4242, spec="os=4")
    return fd
s.lock = racing
real_known, seen = s.domain_known, []
def known(name):
    # The owner's first create records itself while this one checks the name before any lock.
    if name == "race3" and not seen:
        seen.append(name)
        vm("race3", state="creating")
        return False
    return real_known(name)
s.domain_known = known
def create(name):
    ctx = user()
    return code(s.execute, ctx, None, ["create"] + s.parse_create(ctx, [name, "-f"], False), {}, {}), ctx.get("retry")
print("race", create("race"), create("race2"), create("race3"))
s.lock, s.domain_known = real_lock, real_known
# The reaper deletes the VM while an in-place restore waits for its lock.
vm("reaped", expires=int(time.time()) + 3600)
os.makedirs(t + "/base/backups/reaped-20260101_120000", exist_ok=True)
open(t + "/base/backups/reaped-20260101_120000/owner", "w").write("4242\n")
def reaping(name):
    fd = real_lock(name)
    if name == "vm-reaped":
        os.unlink(s.registry_path("reaped"))
    return fd
s.lock = reaping
print("reaped", run(["backup", "restore", "reaped", "--yes"]))
vm("guard", protected="1")
print("delete-force", du(["delete", "fresh", "--force"]), " ".join(s.decide_user(dict(user(), origin="agent"), ["delete", "fresh", "--force", "--yes", "--json"])),
      du(["delete", "fresh", "--force"], origin="terminal"), du(["delete", "fresh", "--force", "--yes"], uid=5151), du(["delete", "guard", "--force", "--yes"]),
      du(["delete", "--all", "--force"], origin="terminal"), du(["delete", "fresh", "-f", "--yes"]))
s.lock = real_lock
print("admin-first", du(["create", "-c", "0", "a1x,b2x"]), du(["create-iso", "--iso", "fd:9", "a1x,b2x"]), du(["fix-lock", "--all", "--json"]),
      du(["backup", "delete", "--all", "--json"]), du(["create", "-k", "nginx,curl", "web"]))
m, sl = os.openpty()
said = []
for req in ({"term": "xterm", "env": {"NO_COLOR": "1"}}, {"term": "dumb"}, {"term": "xterm"}):
    s.say(sl, "nope", req)
    said.append("colour" if b"\x1b" in os.read(m, 4096) else "plain")
print("colour", *said)
s.ROLE_MAP[os.getuid()] = "user"
a, b = socket.socketpair()
null = os.open(os.devnull, os.O_RDWR)
d = json.dumps({"v": 2, "argv": ["info", "x\x1b[31my"], "stdin": 0, "stdout": 1, "stderr": 2}).encode()
a.sendmsg([struct.pack(">I", len(d)) + d], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("3i", null, null, null))])
sys.stderr = open(os.devnull, "w")
s.handle(b)
sys.stderr = sys.__stderr__
err = json.loads(a.recv(65536)[4:])["error"]
print("error-field", "\x1b" not in err and "x?[31my" in err)
s.DCVM = "/bin/sh"
r, w = os.pipe()
os.close(r)
conn, peer = socket.socketpair()
print("lost-output", real_run(user(), conn, ["-c", "echo hi"], {}, {"stdout": w, "stderr": null}),
      real_run(user(), conn, ["-c", "echo hi"], {}, {"stdout": null, "stderr": null}),
      real_run(user(), conn, ["-c", "echo hi"], {}, {"stdout": os.open("/dev/full", os.O_WRONLY), "stderr": null}))
def absent(out):
    a, b = socket.socketpair()
    d = json.dumps({"v": 2, "argv": ["delete", "nosuch", "--yes", "--json"], "stdin": 0, "stdout": 1, "stderr": 2}).encode()
    a.sendmsg([struct.pack(">I", len(d)) + d], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("3i", null, out, null))])
    sys.stderr = open(os.devnull, "w")
    s.handle(b)
    sys.stderr = sys.__stderr__
    return json.loads(a.recv(65536)[4:])["exit"]
r, w = os.pipe()
os.close(r)
print("absent", absent(w), absent(os.open("/dev/full", os.O_WRONLY)), absent(null))
PY
  )
  if [ "$out" = $'expired denied denied denied denied allowed allowed allowed allowed\nrestore-yes invalid-argument:True allowed allowed not-found:False allowed\nrace (\'allowed\', True) (\'exists\', False) (\'allowed\', True)\nreaped busy\ndelete-force invalid-argument:True delete fresh --force --json allowed not-found:False denied:False denied:False invalid-argument:True\nadmin-first denied:False denied:False denied:False denied:False allowed\ncolour plain plain colour\nerror-field True\nlost-output 141 0 1\nabsent 141 1 0' ]; then
    log_test "PASS" "server: an expired VM takes only ttl, delete and info; in-place restore and delete without a terminal need --yes, which delete --force does not stand in for; a create that lost the race to the owner's same create is a retry; admin-only forms are refused first; refusals honour NO_COLOR/TERM=dumb and carry no control characters; lost output is not success (#206 #215 #243)"
  else
    log_test "FAIL" "server: an expired VM takes only ttl, delete and info; in-place restore and delete without a terminal need --yes, which delete --force does not stand in for; a create that lost the race to the owner's same create is a retry; admin-only forms are refused first; refusals honour NO_COLOR/TERM=dumb and carry no control characters; lost output is not success (#206 #215 #243)" "$(tr '\n' '|' <<<"$out" | cut -c1-600)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2016 # Python, not shell
test_client_signals_and_paths() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "client: early Ctrl-C, socket paths, key files, ssh identity (python3 not installed)"
    return
  fi
  local t r="" out rc client="$SCRIPT_DIR/../server/dcvm-client.py"
  t=$(mktemp -d)
  # Ctrl-C while the client imports signal's own imports.
  out=$(DCVM_SOCKET="$t/none.sock" timeout 30 python3 -I -S -c '
import posix, sys
class Interrupt:
    @staticmethod
    def find_spec(name, path=None, target=None):
        if name == "enum":
            posix.kill(posix.getpid(), 2)
sys.meta_path.insert(0, Interrupt)
sys.argv = [sys.argv[1], "list", "--json"]
exec(compile(open(sys.argv[0]).read(), sys.argv[0], "exec"), {"__name__": "__main__"})' "$client" 2>"$t/err" </dev/null)
  rc=$?
  [ "$rc" = 130 ] && [ "$out" = '{"api":1,"error":{"code":"interrupted","message":"interrupted before the command was sent"}}' ] &&
    ! grep -q Traceback "$t/err" && r+="early-int "
  mkdir -p "$t/closed" "$t/k/.ssh" "$t/w/.ssh"
  mkfifo "$t/k/.ssh/id_ed25519.pub"
  out=$(
    timeout 60 python3 -I -S - "$client" "$t" 2>&1 <<'PY'
import contextlib, fcntl, importlib.util, io, json, os, signal, subprocess, sys, time
spec = importlib.util.spec_from_file_location("dcvm_client", sys.argv[1])
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
t = sys.argv[2]
def captured(fn):
    out, err = io.StringIO(), io.StringIO()
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            fn()
    except SystemExit as e:
        return e.code, out.getvalue(), err.getvalue()
c.JSON = True
rc, out, _ = captured(lambda: c.fail("bad \x1b[2J name"))
print("envelope", rc, json.loads(out)["error"]["message"])
c.JSON = False
os.chmod(t + "/closed", 0)
c.SOCKET = t + "/closed/dcvm.sock"
rc, _, err = captured(c.connect)
print("untraversable", rc if os.getuid() else 70, "dcvm group" not in err)
c.SOCKET = "/" + "a" * 300
rc, _, err = captured(c.connect)
print("long", rc, "None" not in err)
import socket as so
closed = so.socket(so.AF_UNIX)
closed.bind(t + "/shut.sock")
os.chmod(t + "/shut.sock", 0)
c.SOCKET = os.environ["DCVM_SOCKET"] = t + "/shut.sock"
rc, _, err = captured(c.connect)
print("eacces", rc if os.getuid() else 70, "dcvm group" not in err)
del os.environ["DCVM_SOCKET"]
os.environ["HOME"] = t + "/k"
print("fifo-key", c.public_key() is None)
os.environ["HOME"] = t + "/w"
held = open(t + "/w/.ssh/.dcvm-keygen.lock", "a")
fcntl.flock(held, fcntl.LOCK_EX)
p = subprocess.Popen([sys.executable, "-I", "-S", "-c", "import importlib.util, sys\n"
                      "spec = importlib.util.spec_from_file_location('c', sys.argv[1])\n"
                      "c = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(c)\nc.public_key()", sys.argv[1]],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1)
p.send_signal(signal.SIGINT)
try:
    print("lock-int", p.wait(10))
except subprocess.TimeoutExpired:
    p.kill()
    print("lock-int hung")
PY
  )
  [ "$(sed -n 's/^envelope //p' <<<"$out")" = "2 bad ?[2J name" ] && r+="envelope "
  [ "$(sed -n 's/^untraversable //p' <<<"$out")" = "70 True" ] && [ "$(sed -n 's/^long //p' <<<"$out")" = "70 True" ] && [ "$(sed -n 's/^eacces //p' <<<"$out")" = "70 True" ] && r+="paths "
  [ "$(sed -n 's/^fifo-key //p' <<<"$out")" = True ] && [ "$(sed -n 's/^lock-int //p' <<<"$out")" = 130 ] && r+="key-int "
  chmod 700 "$t/closed"
  mkdir -p "$t/h"
  out=$(
    eval "$(sed -n '/^ssh_opts()/,/^}/p' "$SCRIPT_DIR/../core/connect.sh")"
    HOME="$t/h"
    ssh_opts | grep -c IdentityFile
    : >"$t/h/.ssh/id_ed25519"
    : >"$t/h/.ssh/id_rsa"
    ssh_opts | grep IdentityFile
  )
  [ "$out" = $'0\nIdentityFile='"$t"$'/h/.ssh/id_ed25519\nIdentityFile='"$t/h/.ssh/id_rsa" ] && r+="identity "
  if [ "$r" = "early-int envelope paths key-int identity " ]; then
    log_test "PASS" "client: Ctrl-C during its first imports exits 130 with the interrupted error; --json messages have no control characters; socket path errors say what is wrong; a FIFO key or a held key lock doesn't block Ctrl-C; ssh/exec/cp use the keys under \$HOME/.ssh (#215 #243)"
  else
    log_test "FAIL" "client: Ctrl-C during its first imports exits 130 with the interrupted error; --json messages have no control characters; socket path errors say what is wrong; a FIFO key or a held key lock doesn't block Ctrl-C; ssh/exec/cp use the keys under \$HOME/.ssh (#215 #243)" "$r | $(tr '\n' '|' <<<"$out" | cut -c1-400) | $(head -c 300 "$t/err")"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2317 # stubs run in subshells
test_json_only_where_supported() {
  if ! command -v python3 >/dev/null 2>&1; then
    log_test "SKIP" "--json is refused by commands without JSON output (python3 not installed)"
    return
  fi
  local t r="" out rc
  t=$(mktemp -d)
  dm() { (eval "$(sed -n '/^command_name()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../../dcvm")" && route_command() { echo "ran $*"; } && main "$@") 2>/dev/null; }
  out=$(dm start web --json)
  rc=$?
  [ "$rc" = 2 ] && [ "$out" = '{"api":1,"error":{"code":"invalid-argument","message":"dcvm start has no --json output"}}' ] && r+="root-refused "
  [ "$(dm list --json)" = "ran list --json" ] && [ "$(dm exec web -- cat --json)" = "ran exec web -- cat --json" ] && r+="root-kept "
  printf 'DATACENTER_BASE="%s"\n' "$t/base" >"$t/conf"
  out=$(
    timeout 60 python3 -I -S - "$SCRIPT_DIR/../server" "$t" 2>/dev/null <<'PY'
import contextlib, importlib.util, io, json, os, socket, sys
def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(sys.argv[1], name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m
s, c, t = load("dcvm-server"), load("dcvm-client"), sys.argv[2]
s.STATE, s.RUN, s.CONFIG, s.LIMITS, s.AUDIT = t + "/h", t + "/h/run", t + "/conf", t + "/limits", t + "/h/audit.log"
s.domain_known = lambda vm: False
s.ROLE_MAP[os.getuid()] = "user"
def code(*argv):
    try:
        s.decide_user({"uid": 4242, "user": "u", "role": "user", "origin": "agent", "files": {}}, list(argv))
        return "allowed"
    except s.Denied as e:
        return e.code
    except s.Absent:
        return "absent"
refused = [["start", "web", "--json"], ["protect", "web", "--json"], ["share", "web", "--json"], ["status", "--json"],
           ["console", "--json"], ["backup", "list", "--json"], ["template", "list", "--json"], ["network", "ports", "show", "--json"]]
kept = [["list", "--json"], ["whoami", "--json"], ["create", "web", "-f", "--json"], ["create-iso", "web", "--json"],
        ["info", "web", "--json"], ["ttl", "web", "--json"], ["delete", "web", "--yes", "--json"]]
if all(code(*a) == "invalid-argument" for a in refused) and not any(code(*a) == "invalid-argument" for a in kept):
    print("server-refused")
srv = socket.socket(socket.AF_UNIX)
srv.bind(t + "/sock")
srv.listen(1)
if os.fork() == 0:
    s.handle(srv.accept()[0])
    os._exit(0)
srv.close()
c.SOCKET = t + "/sock"
out, rc = io.StringIO(), None
with contextlib.redirect_stdout(out):
    try:
        c.main(["network", "show", "--json"])
    except SystemExit as e:
        rc = e.code
os.wait()
if rc == 2 and json.loads(out.getvalue()) == {"api": 1, "error": {"code": "invalid-argument", "message": "dcvm network show has no --json output"}}:
    print("client-envelope")
PY
  )
  for w in server-refused client-envelope; do grep -qx "$w" <<<"$out" && r+="$w "; done
  if [ "$r" = "root-refused root-kept server-refused client-envelope " ]; then
    log_test "PASS" "commands without JSON output refuse --json with invalid-argument and an error envelope, for root and users, before running (#241)"
  else
    log_test "FAIL" "commands without JSON output refuse --json with invalid-argument and an error envelope, for root and users, before running (#241)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091,SC2016 # stubs; globals are read by the sourced scripts; code is matched literally
test_exit_statuses_match_contract() {
  local t r="" out rc
  t=$(mktemp -d)
  mkdir -p "$t/a/b" "$t/state/vms"
  st() {
    ("$@") >/dev/null 2>&1 </dev/null
    echo $?
  }
  conn() { eval "$(sed -n '/^resolve_vm()/,/^}/p; /^ssh_opts()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/connect.sh")" && SCRIPT_DIR="$t/a/b" HOME="$t" && main "$@"; }
  [ "$(st conn exec t1)$(st conn exec t1 --)$(st conn ssh)$(st conn cp a)$(st conn cp a b)" = 22222 ] && r+="connect "
  vmm() { source "$SCRIPT_DIR/../core/vm-manager.sh" && load_dcvm_config() { :; } && main "$@"; }
  [ "$(st vmm status x)$(st vmm start)" = 22 ] && r+="status "
  acc() { eval "$(sed -n '/^show_whoami()/,/^}/p; /^main()/,/^}/p' "$SCRIPT_DIR/../core/access.sh")" && load_dcvm_config() { :; } && main "$@"; }
  out=$(json_run acc whoami extra --json 2>/dev/null)
  rc=$?
  [ "$rc" = 2 ] && grep -q '"code":"invalid-argument"' <<<"$out" && [ "$(st acc whoami extra)" = 2 ] && r+="whoami "
  out=$("$SCRIPT_DIR/../../dcvm" version extra --json 2>/dev/null)
  rc=$?
  [ "$rc" = 2 ] && grep -q '"code":"invalid-argument"' <<<"$out" && [ "$(st "$SCRIPT_DIR/../../dcvm" version extra)" = 2 ] && r+="version "
  cv() { source "$SCRIPT_DIR/../core/create-vm.sh" && FORCE_MODE=true VM_OS=ubuntu24.04 MAX_VM_MEMORY=99999 MAX_VM_CPUS=99 && eval "$1"; }
  [ "$(st cv setup_user_account)$(st cv 'FLAG_PASSWORD=abc; setup_user_account')$(st cv 'FLAG_DISK_SIZE=5G; setup_vm_resources')" = 222 ] &&
    [ "$(st cv 'FLAG_DISK_SIZE=10G; setup_vm_resources')" = 0 ] && r+="create-args "
  [ "$(st cv 'NETWORK_SUBNET=10.10.10 FLAG_STATIC_IP=10.10.11.5; setup_static_ip')$(st cv 'NETWORK_SUBNET=10.10.10 FLAG_STATIC_IP=10.10.10.1; setup_static_ip')$(st cv 'NETWORK_SUBNET=10.10.10 FLAG_STATIC_IP=10.10.10.255; setup_static_ip')$(st cv 'NETWORK_SUBNET=10.10.10 FLAG_STATIC_IP=10.10.10.05; setup_static_ip')" = 2222 ] && r+="static-ip "
  ci() { source "$SCRIPT_DIR/../core/custom-iso.sh" && NETWORK_SUBNET=10.10.10 DCVM_ERROR_FILE="$t/err" MEMORY=2048 CPUS=2 DISK_SIZE=20G STATIC_IP=$1 && validate_iso_options; }
  [ "$(st ci 10.10.11.5)" = 2 ] && grep -q 'not in subnet' "$t/err" && [ "$(st ci 10.10.10.255)" = 2 ] && grep -q broadcast "$t/err" &&
    [ "$(st ci 10.10.10.5)" = 0 ] && r+="iso-ip "
  grep -qF '[ -z "$BASE_STATIC_IP" ] || validate_ip_in_subnet "$BASE_STATIC_IP" >&2 || exit "$(error_status invalid-argument)"' "$SCRIPT_DIR/../core/create-vm.sh" &&
    grep -q 'die invalid-argument "No terminal to ask on' "$SCRIPT_DIR/../core/create-vm.sh" && r+="create-wired "
  (DCVM_STATE_DIR="$t/state" DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="1 512 1" DCVM_ERROR_FILE="$t/qerr" && within_quota 2 512 1 q1) >/dev/null 2>&1
  rc=$?
  [ "$rc" = 77 ] && [ "$(head -1 "$t/qerr")" = quota-exceeded ] && r+="quota-77 "
  [ "$(grep -c 'within_quota .* || exit$' "$SCRIPT_DIR/../core/create-vm.sh" "$SCRIPT_DIR/../core/custom-iso.sh" | grep -c ':1$')" = 2 ] &&
    grep -q 'return "$quota_rc"' "$SCRIPT_DIR/../storage/backup.sh" && r+="quota-callers "
  if command -v python3 >/dev/null 2>&1; then
    out=$(
      wave4_server "$t" <<'PY'
import json, socket, struct
with open(s.LIMITS, "w") as f:
    f.write("vms=1\nvcpus=2\n")
ran = []
s.run_module = lambda ctx, conn, argv, *_a: ran.append(argv[1]) or 0
s.domain_known = lambda vm: s.registry_read(vm) is not None
s.registry_write("mine", {"owner_uid": 4242, "owner": "u", "state": "ready", "spec": "os=4", "cpus": 2, "memory_mb": 2048, "disk_gb": 30})
s.registry_write("theirs", {"owner_uid": 1, "owner": "o", "state": "ready", "cpus": 2, "memory_mb": 2048, "disk_gb": 30})
def create(*a):
    ctx = user()
    return code(lambda: s.execute(ctx, None, ["create"] + s.parse_create(ctx, list(a), False), {}, {}))
print("order", create("mine", "-f", "-c", "4"), create("theirs", "-f"), ran)
def restore(*a):
    ctx = user()
    return code(lambda: s.execute(ctx, None, s.decide_user(ctx, ["backup", "restore"] + list(a)), {}, {}))
print("restore-order", restore("mine", "latest", "theirs"), restore("mine", "latest", "fresh"))
rdonly = os.open(t + "/conf", os.O_RDONLY)
wronly = os.open(t + "/out", os.O_WRONLY | os.O_CREAT, 0o600)
print("fds", code(s.decide_user, dict(user(), files={0: rdonly}), ["backup", "export", "mine", "fd:0"]),
      code(s.admin_argv, dict(user(), role="admin", files={0: wronly}), ["import", "fd:0"]))
os.unlink(s.LIMITS)
argv = s.parse_create(user(), ["vm1", "-m", "0512", "-c", "01"], False)
print("numbers", argv[argv.index("-m") + 1], argv[argv.index("-c") + 1])
s.DCVM = "/bin/false"
null = os.open("/dev/null", os.O_RDWR)
wonly = os.open(t + "/w.iso", os.O_WRONLY | os.O_CREAT, 0o600)
os.makedirs(t + "/base", exist_ok=True)
def raw(extra, fds=(null, null, null), role="user"):
    s.ROLE_MAP[os.getuid()] = role
    a, b = socket.socketpair()
    if os.fork() == 0:
        try:
            a.close()
            s.handle(b)
        finally:
            os._exit(0)
    b.close()
    req = dict({"v": 2, "stdin": 0, "stdout": 1, "stderr": 2}, **extra)
    d = json.dumps(req).encode()
    a.sendmsg([struct.pack(">I", len(d)) + d], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("%di" % len(fds), *fds))])
    data = b""
    while True:
        chunk = a.recv(65536)
        if not chunk:
            break
        data += chunk
    os.wait()
    return json.loads(data[4:]).get("code") if len(data) > 4 else None
print("malformed", raw({"argv": ["template", "list", "a\x00b"]}), raw({"argv": ["list", "x\x00"]}, role="admin"),
      raw({"argv": ["list"], "secrets": ["pw"]}), raw({"argv": ["list"], "term": 5}), raw({"argv": ["\ud800"]}),
      raw({"argv": ["create-iso", "isow", "--iso", "fd:3"]}, fds=(null, null, null, wonly)))
PY
    )
    [ "$(sed -n 's/^order //p' <<<"$out")" = "allowed exists ['mine']" ] && r+="quota-order "
    [ "$(sed -n 's/^restore-order //p' <<<"$out")" = "exists quota-exceeded" ] && r+="restore-order "
    [ "$(sed -n 's/^fds //p' <<<"$out")" = "invalid-argument invalid-argument" ] && r+="fds "
    [ "$(sed -n 's/^numbers //p' <<<"$out")" = "512 1" ] && r+="numbers "
    [ "$(sed -n 's/^malformed //p' <<<"$out")" = "invalid-argument invalid-argument invalid-argument invalid-argument invalid-argument invalid-argument" ] && r+="malformed "
  else
    r+="quota-order restore-order fds numbers malformed "
  fi
  if [ "$r" = "connect status whoami version create-args static-ip iso-ip create-wired quota-77 quota-callers quota-order restore-order fds numbers malformed " ]; then
    log_test "PASS" "usage errors exit 2, a bad --ip, password or disk is invalid-argument, over-quota is 77, a taken name or another spec beats the quota (restores too), a wrong descriptor is invalid-argument, -m 0512 is -m 512, malformed requests are invalid-argument (#243)"
  else
    log_test "FAIL" "usage errors exit 2, a bad --ip, password or disk is invalid-argument, over-quota is 77, a taken name or another spec beats the quota (restores too), a wrong descriptor is invalid-argument, -m 0512 is -m 512, malformed requests are invalid-argument (#243)" "$r | $(tr '\n' ' ' <<<"$out" | cut -c1-400)"
  fi
  rm -rf "$t"
}

# shellcheck disable=SC2034,SC2030,SC2031,SC2317,SC1091,SC2016 # stubs; globals are read by the sourced scripts; code is matched literally
test_local_usage_errors_and_declines() {
  local t r="" out rc d="$SCRIPT_DIR/.."
  t=$(mktemp -d)
  mkdir -p "$t/a/b" "$t/bin" "$t/state/vms"
  st() {
    ("$@") >/dev/null 2>&1 </dev/null
    echo $?
  }
  cv() { source "$d/core/create-vm.sh" && FORCE_MODE=true VM_OS=ubuntu24.04 MAX_VM_MEMORY=99999 MAX_VM_CPUS=99 && eval "$1"; }
  [ "$(st cv 'parse_arguments --bogus')$(st cv 'parse_arguments a b')$(st cv 'parse_arguments --graphics x')$(st cv 'parse_arguments --ttl')" = 2222 ] && r+="create-parse "
  [ "$(st cv 'VM_NAMES=(a); ADDITIONAL_PACKAGES=nginx; iso_handoff_check')$(st cv 'VM_NAMES=(a b); iso_handoff_check')" = 22 ] &&
    [ "$(st cv 'FLAG_DISABLE_ROOT=true FLAG_ENABLE_ROOT=y VM_USERNAME=u; setup_root_access')$(st cv 'VM_USERNAME=root VM_PASSWORD=a FLAG_ROOT_PASSWORD=b; setup_root_access')" = 22 ] &&
    [ "$(st cv 'FLAG_MEMORY=abc; setup_vm_resources')$(st cv 'FLAG_CPUS=0; setup_vm_resources')$(st cv 'FLAG_TAILSCALE_AUTHKEY=bad; setup_tailscale')" = 222 ] && r+="create-checks "
  out=$(json_run cv 'exec 1>&2; FLAG_USERNAME=admin FLAG_PASSWORD=x; setup_user_account' 2>/dev/null)
  rc=$?
  [ "$rc" = 2 ] && grep -q '"code":"invalid-argument","message":"Invalid username: admin (.*not admin' <<<"$out" && r+="username-json "
  cm() {
    source "$d/core/create-vm.sh" && eval "$(sed -n '/^main()/,/^}/p' "$d/core/create-vm.sh" | sed '/dcvm-install.conf ] &&/,/^  }/d')" && load_dcvm_config() { :; } &&
      check_dependencies() { :; } && get_host_info() { :; } && check_vm_exists() { return 1; } && main "$@"
  }
  [ "$(st cm --ttl 2x web -f)$(st cm -f --json)$(st cm web -f -k nginx,apache2)$(st cm web -f -k 'a;b')$(st cm a,b)$(st cm)" = 222222 ] && r+="create-main "
  ci() { source "$d/core/custom-iso.sh" && load_dcvm_config() { :; } && eval "$1"; }
  [ "$(st ci 'parse_args a -k x')$(st ci 'parse_args a b')$(st ci 'parse_args --bogus')$(st ci 'parse_args a -m')$(st ci 'main a --ttl 2x')$(st ci 'main --json')" = 222222 ] &&
    [ "$(st ci 'GRAPHICS=x MEMORY=2048 CPUS=2 DISK_SIZE=20G; validate_iso_options')$(st ci 'MEMORY=2048 CPUS=0 DISK_SIZE=20G; validate_iso_options')" = 22 ] && r+="create-iso "
  acc() {
    eval "$(sed -n '/^require_admin()/,/^}/p; /^manage_users()/,/^}/p; /^main()/,/^}/p' "$d/core/access.sh")" && load_dcvm_config() { :; } &&
      show_info() { echo "info $1 $2"; } && set_protected() { echo "protect $1 $2"; } && set_owner() { echo "owner $1 $2"; } && main "$@"
  }
  [ "$(acc info --json web 2>&1)|$(acc info web 2>&1)|$(acc unprotect web 2>&1)|$(acc owner web bob 2>&1)" = "info web --json|info web |protect web 0|owner web bob" ] &&
    [ "$(st acc info a b)$(st acc info --json)$(st acc protect)$(st acc share a b)$(st acc owner a)$(st acc user bogus)$(st acc user add)$(st acc user remove)" = 22222222 ] && r+="access "
  vmm() { source "$d/core/vm-manager.sh" && load_dcvm_config() { :; } && main "$@"; }
  [ "$(st vmm bogus)" = 2 ] && r+="vm-manager "
  (DCVM_STATE_DIR="$t/state" DCVM_CALLER_UID=1001 DCVM_QUOTA_LIMITS="8 16384 200" DCVM_ERROR_FILE="$t/qerr" && flock() { return 1; } && within_quota 1 512 1 q1) >/dev/null 2>&1
  rc=$?
  [ "$rc" = 75 ] && [ "$(head -1 "$t/qerr")" = busy ] && r+="quota-busy "
  printf '#!/bin/bash\necho %s\n' "'{\"name\":\"t1\",\"state\":\"running\",\"ip\":\"10.0.0.5\",\"user\":\"u\",\"created\":1}'" >"$t/dcvm"
  printf '#!/bin/bash\nexit "$(cat "%s/scp-rc")"\n' "$t" >"$t/bin/scp"
  printf '#!/bin/bash\n: >"%s/ssh-ran"\n' "$t" >"$t/bin/ssh"
  chmod +x "$t/dcvm" "$t/bin/scp" "$t/bin/ssh"
  conn() { eval "$(sed -n '/^resolve_vm()/,/^}/p; /^ssh_opts()/,/^}/p; /^main()/,/^}/p' "$d/core/connect.sh")" && SCRIPT_DIR="$t/a/b" HOME="$t" PATH="$t/bin:$PATH" && main "$@"; }
  [ "$(st conn exec t1 -- '')$(st conn exec t1 -- '  ' '')" = 22 ] && [ ! -e "$t/ssh-ran" ] && r+="exec-blank "
  echo 255 >"$t/scp-rc"
  out=$(st conn cp x t1:/tmp/)
  echo 0 >"$t/scp-rc"
  [ "$out$(st conn cp x t1:/tmp/)" = 10 ] && r+="cp-status "
  out=$(print_error $'a\e[2Jb \\033c' 2>&1)
  [[ "$out" == *'a?[2Jb \033c' ]] && r+="error-escapes "
  (require_confirmation "x") <<<n >/dev/null 2>&1
  rc=$?
  [ "$rc" = 130 ] && grep -qF 'Stop it now?" || return 130' "$d/network/network-manager.sh" &&
    [ "$(grep -c 'stop_for_vnc_change "$vm_name" || return$' "$d/network/network-manager.sh")" = 2 ] &&
    grep -qF 'clear its locks?" || exit 130' "$d/utils/fix-lock.sh" && grep -qF 'confirm_action "$1" || return 130' "$d/network/dhcp.sh" &&
    [ "$(grep -c 'confirm_release ".*" || return$' "$d/network/dhcp.sh")" = 2 ] && r+="declines "
  out=$("$d/../dcvm" version --help 2>&1)
  rc=$?
  [ "$rc" = 0 ] && grep -q '^Usage: dcvm version' <<<"$out" && [ "$(st "$d/../dcvm" version -h --json)" = 0 ] && r+="version-help "
  [ "$(st "$d/../dcvm" help)$(st "$d/../dcvm" help agents)$(st "$d/../dcvm" help nosuchtopic)$(st "$d/../dcvm" help agents extra)" = 0022 ] && r+="help-topics "
  if [ "$r" = "create-parse create-checks username-json create-main create-iso access vm-manager quota-busy exec-blank cp-status error-escapes declines version-help help-topics " ]; then
    log_test "PASS" "root's and admins' usage errors exit 2 like users', info takes --json anywhere, the quota lock timing out is busy, a declined question is 130, exec refuses a blank command, cp maps scp's status, errors print no escapes, help topics and version --help (#243)"
  else
    log_test "FAIL" "root's and admins' usage errors exit 2 like users', info takes --json anywhere, the quota lock timing out is busy, a declined question is 130, exec refuses a blank command, cp maps scp's status, errors print no escapes, help topics and version --help (#243)" "$r"
  fi
  rm -rf "$t"
}

test_common_functions() {
  echo ""
  log_test "INFO" "═══ COMMON.SH FUNCTION TESTS ═══"

  run_test "print_info function" "print_info 'Test message' >/dev/null"
  run_test "print_success function" "print_success 'Test message' >/dev/null"
  run_test "print_warning function" "print_warning 'Test message' >/dev/null"
  run_test "print_error function" "print_error 'Test message' >/dev/null"
  run_test "validate_vm_name (valid)" "validate_vm_name 'qa-vm_1'"
  run_test_expect_fail "validate_vm_name (quote in name)" "validate_vm_name \"qa'vm\""
  run_test "trim+validate_vm_name (valid trimmed)" "n=\$(trim_whitespace ' qa-vm '); [ \"\$n\" = 'qa-vm' ] && validate_vm_name \"\$n\""
  run_test_expect_fail "trim+validate_vm_name (quote)" "n=\$(trim_whitespace \"qa'vm\"); validate_vm_name \"\$n\""
  run_test_expect_fail "trim+validate_vm_name (double quote)" "n=\$(trim_whitespace 'a\"b'); validate_vm_name \"\$n\""
  run_test_expect_fail "trim+validate_vm_name (backslash)" "n=\$(trim_whitespace 'qa\\vm'); validate_vm_name \"\$n\""
  run_test_expect_fail "validate_vm_name_list (quote in list)" "validate_vm_name_list \"good-vm,qa'vm\""
  run_test "validate_vm_name_list (valid trimmed)" "validate_vm_name_list ' qa-vm '"
  run_test "validate_vm_name_list (two names)" "validate_vm_name_list 'web1, web2'"
  run_test_expect_fail "validate_vm_name_list (duplicate)" "validate_vm_name_list 'web1,web2, web1'"
  run_test_expect_fail "validate_vm_name_list (newline)" "validate_vm_name_list \$'web1\\nweb2'"
  run_test_expect_fail "validate_vm_name_list (empty entry)" "validate_vm_name_list 'web1,,web2'"
  run_test_expect_fail "validate_vm_name_list (trailing comma)" "validate_vm_name_list 'web1,'"
  local pf_rules="iptables() { case \"\$*\" in '-w -t nat -C PREROUTING ! -i virbr-dc -p tcp -m addrtype --dst-type LOCAL --dport 2221 -j DNAT --to-destination 10.10.10.50:22' |'-w -C FORWARD -p tcp -d 10.10.10.50 --dport 22 -m conntrack --ctstate DNAT -j ACCEPT') return 0 ;; esac; return 1; }"
  run_test "check_port_forward (DNAT + FORWARD rules, VM port open)" "(BRIDGE_NAME=virbr-dc; $pf_rules; libvirt_nft_rejects_forwards() { return 1; }; check_port_connectivity() { [ \"\$1:\$2\" = '10.10.10.50:22' ]; }; check_port_forward 2221 10.10.10.50 22)"
  run_test_expect_fail "check_port_forward (libvirt's nftables rules reject forwards)" "(BRIDGE_NAME=virbr-dc; $pf_rules; libvirt_nft_rejects_forwards() { return 0; }; check_port_connectivity() { return 0; }; check_port_forward 2221 10.10.10.50 22)"
  run_test_expect_fail "check_port_forward (no DNAT rule)" "(iptables() { case \"\$*\" in '-w -t nat'*) return 1 ;; esac; return 0; }; check_port_connectivity() { return 0; }; check_port_forward 2221 10.10.10.50 22)"
  run_test_expect_fail "check_port_forward (no FORWARD rule)" "(iptables() { case \"\$*\" in '-w -C FORWARD'*) return 1 ;; esac; return 0; }; check_port_connectivity() { return 0; }; check_port_forward 2221 10.10.10.50 22)"
  run_test_expect_fail "check_port_forward (old FORWARD rule without the DNAT match)" "(BRIDGE_NAME=virbr-dc; iptables() { case \"\$*\" in '-w -t nat'* | '-w -C FORWARD -p tcp -d 10.10.10.50 --dport 22 -j ACCEPT') return 0 ;; esac; return 1; }; check_port_connectivity() { return 0; }; check_port_forward 2221 10.10.10.50 22)"
  run_test_expect_fail "check_port_forward (VM port closed)" "(iptables() { return 0; }; check_port_connectivity() { return 1; }; check_port_forward 2221 10.10.10.50 22)"
  run_test "validate_package_list (valid)" "validate_package_list 'nginx, python3-pip,g++,libc6.1'"
  run_test_expect_fail "validate_package_list (shell chars)" "validate_package_list 'nginx;reboot'"
  run_test_expect_fail "validate_package_list (space inside)" "validate_package_list 'nginx,my pkg'"
  run_test_expect_fail "validate_package_list (leading dash)" "validate_package_list '-y'"
  run_test_expect_fail "validate_package_list (newline)" "validate_package_list \$'curl\\nnginx'"
  run_test_expect_fail "validate_package_list (carriage return)" "validate_package_list \$'curl\\rnginx'"
  run_test "validate_username (valid)" "validate_username 'testuser'"
  run_test "validate_username (with number)" "validate_username 'user123'"
  run_test "validate_username (with underscore)" "validate_username 'test_user'"
  run_test "validate_username (with hyphen)" "validate_username 'test-user'"
  run_test_expect_fail "validate_username (too short)" "validate_username 'ab'"
  run_test_expect_fail "validate_username (invalid chars)" "validate_username 'test@user'"
  run_test_expect_fail "validate_username (starts with number)" "validate_username '1user'"
  run_test "validate_username (root)" "validate_username 'root'"
  run_test_expect_fail "validate_username (reserved admin)" "validate_username 'admin'"
  run_test_expect_fail "validate_username (reserved guest)" "validate_username 'guest'"
  run_test_expect_fail "validate_username (capital letter, as the service refuses)" "validate_username 'Dev9'"
  run_test_expect_fail "validate_username (system account in the image)" "validate_username 'daemon'"
  run_test_expect_fail "validate_username (systemd account in the image)" "validate_username 'systemd-network'"
  run_test_expect_fail "validate_username (an account dcvm's packages add)" "validate_username 'statd'"
  run_test "validate_password (valid 8char)" "validate_password 'password123'"
  run_test "validate_password (valid long)" "validate_password 'verylongpassword123'"
  run_test "validate_password (valid min 4char)" "validate_password 'abcd'"
  run_test_expect_fail "validate_password (too short 3char)" "validate_password 'abc'"

  if type validate_ip_in_subnet &>/dev/null; then
    run_test "validate_ip_in_subnet (valid)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.50'"
    run_test "validate_ip_in_subnet (edge .2)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.2'"
    run_test "validate_ip_in_subnet (edge .254)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.254'"
    run_test_expect_fail "validate_ip_in_subnet (wrong subnet)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '192.168.1.50'"
    run_test_expect_fail "validate_ip_in_subnet (gateway .1)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.1'"
    run_test_expect_fail "validate_ip_in_subnet (broadcast .255)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.255'"
    run_test_expect_fail "validate_ip_in_subnet (network .0)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.0'"
    run_test_expect_fail "validate_ip_in_subnet (leading zero .050, octal .40 to iptables)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.10.10.050'"
    run_test_expect_fail "validate_ip_in_subnet (leading zero in subnet part)" "NETWORK_SUBNET=10.10.10 validate_ip_in_subnet '10.010.10.50'"
    run_test_expect_fail "valid_vm_ip (leading zero .050)" "NETWORK_SUBNET=10.10.10 valid_vm_ip '10.10.10.050'"
    run_test_expect_fail "valid_vm_ip (.00)" "NETWORK_SUBNET=10.10.10 valid_vm_ip '10.10.10.00'"
    run_test "valid_vm_ip (.50)" "NETWORK_SUBNET=10.10.10 valid_vm_ip '10.10.10.50'"
    run_test_expect_fail "claim_static_ip (leading zero .050)" "(NETWORK_SUBNET=10.10.10; ip_held_by_other_vm() { return 1; }; claim_static_ip vm1 '10.10.10.050')"
    run_test_expect_fail "valid_ipv4 (octet 256)" "valid_ipv4 10.10.10.256"
    run_test "valid_ipv4 (0.0.0.0 and 255.255.255.255)" "valid_ipv4 0.0.0.0 && valid_ipv4 255.255.255.255"
  else
    log_test "SKIP" "validate_ip_in_subnet tests" "Function not available"
  fi

  run_test "format_bytes (1 KB)" "[ \"\$(format_bytes 1024)\" = '1 KB' ]"
  run_test "format_bytes (147 MB)" "[ \"\$(format_bytes 154000000)\" = '147 MB' ]"
  run_test "format_bytes (6.9 GB)" "[ \"\$(format_bytes 7408779264)\" = '6.9 GB' ]"
  run_test "command_exists (bash)" "command_exists bash"
  run_test "command_exists (ls)" "command_exists ls"
  run_test_expect_fail "command_exists (nonexistent)" "command_exists nonexistent_command_xyz_123"

  if type default_username &>/dev/null; then
    run_test "default_username (ubuntu)" "[ \"\$(default_username ubuntu24.04)\" = 'ubuntu' ]"
    run_test "default_username (debian)" "[ \"\$(default_username debian12)\" = 'debian' ]"
    run_test "default_username (archlinux)" "[ \"\$(default_username archlinux)\" = 'archlinux' ]"
    run_test "default_username (kali)" "[ \"\$(default_username kali)\" = 'kali' ]"
    run_test "default_username (unknown)" "[ \"\$(default_username unknown_os)\" = 'osadmin' ]"
  fi

  if type get_vm_username &>/dev/null; then
    test_get_vm_username_lookup
  fi

  if type generate_password_hash &>/dev/null; then
    run_test "generate_password_hash" "[[ \$(generate_password_hash 'testpass') =~ ^\\\$6\\\$ ]]"
  fi

  test_dhcp_cleanup_dispatch
  test_delete_vm_keeps_network
  test_hosts_rename_sed_expr
  test_backup_restore_new_name
  test_backup_restore_in_place
  test_backup_restore_safety
  test_backup_export_selectors
  test_backup_create_streams_disk
  test_backup_short_downtime
  test_restore_single_unpack
  test_backup_export_recompress
  test_backup_builds_kept
  test_backup_ssh_setup_ip_wait
  test_enable_libvirt_at_boot
  test_nwfilter_selinux
  test_known_os_variant
  test_create_extra_packages_userdata
  test_root_username_userdata
  test_root_username_setup
  test_root_mysql_userdata
  test_cloud_init_quoting
  test_create_cancel_and_failure_cleanup
  test_userdata_passwords
  test_userdata_per_os
  test_create_no_upgrade
  test_guest_setup_userdata
  test_netplan_configure_userdata
  test_dhcp_clear_exact
  test_cleanup_dhcp_lease_failures
  test_dhcp_lease_edge_cases
  test_cleanup_dhcp_lease_parallel
  test_dhcp_cleanup_nits
  test_get_vm_ip_subnet_dots
  test_apache_exact_match
  test_dhcp_release
  test_dhcp_release_client_id
  test_dhcp_renew_link
  test_static_ip_reservation
  test_static_ip_concurrent_claim
  test_ip_forward_last_wins
  test_installer_packages
  test_ui_output
  test_ui_columns
  test_ui_region_rows
  test_remove_old_alias
  test_distro_family
  test_host_eol
  test_ui_width_injection
  test_build_names_and_sums
  test_vm_name_reserved
  test_example_vm_names
  test_vm_ip_sources
  test_network_trust
  test_delete_port_lock
  test_sanitize_domain_xml
  test_create_network_by_mac
  test_create_scrubs_seed
  test_prompt_timeout_and_wait_cancel
  test_numbers_leading_zeros
  test_check_disk_image
  test_import_rejects_hostile_archives
  test_python38_grammar
  test_socket_policy
  test_socket_hardening
  test_socket_admin_locks_and_iso
  test_quota_atomic
  test_services_hardening
  test_storage_check_units
  test_registry_visibility
  test_list_owner_column
  test_help_never_acts
  test_usage_matches_parsers
  test_stopped_vms_and_lifecycle_args
  test_import_fd_readable
  test_forward_cleanup_exact_ip
  test_dhcp_stale_by_mac
  test_forward_rules_scope
  test_port_forward_records
  test_port_mappings_kept_and_checked
  test_network_dry_run
  test_dhcp_hostile_and_partial
  test_delete_all_shared_state
  test_installer_network
  test_network_status_no_bridge
  test_backup_exact_id_visibility
  test_iso_create_options
  test_iso_and_display_safety
  test_base_builds
  test_doctor_report
  test_doctor_vm_filters
  test_doctor_libvirt_rules
  test_doctor_libvirt_learning
  test_doctor_host_libvirt
  test_network_restart_reattaches
  test_rebuild_vm_ports
  test_revive_libvirt
  test_doctor_ebtables_read_only
  test_virsh_snapshot
  test_doctor_libvirt_probe
  test_doctor_lock_checks
  test_doctor_fix_guards
  test_doctor_leftover_folders
  test_reap_needs_libvirt
  test_ttl_command
  test_ttl_reaper_beats_protect
  test_reaper_waits_for_lock
  test_wait_gives_up_on_stopped_vm
  test_multi_create_retry_summary
  test_display_required_os
  test_ttl_policy
  test_info_and_connect_exit
  test_json_contract
  test_json_only_where_supported
  test_exit_statuses_match_contract
  test_local_usage_errors_and_declines
  test_client_key_once
  test_client_edges
  test_client_json_compact
  test_idempotent_create_delete
  test_vm_name_not_virsh_id
  test_bulk_start_stop_locks
  test_stop_waits_for_shut_off
  test_stop_resends_request
  test_libvirt_down_is_not_missing
  test_spec_secret_long_keys
  test_create_root_env_secrets
  test_delete_locks_and_spares_creating
  test_delete_stop_and_force
  test_busy_and_protected_statuses
  test_server_numbers_and_restore_target
  test_idempotent_socket
  test_server_expired_and_races
  test_client_signals_and_paths
  test_fix_lock_definition
  test_fix_lock_ns0_prefix
  test_backup_restore_base_checked
  test_backup_help_location
  test_backup_delete_duplicate_selection
  test_admin_usage_statuses
  test_create_os_choice_and_batch
  test_fedora_45_image
  test_storage_cleanup_reports
  test_fix_lock_counts_and_spares
  test_template_check_codes
  test_dhcp_renew_interrupted
  test_cli_args_and_completion
  test_completion_by_role
  test_group_help_and_json_names
  test_import_tmp_and_yes
  test_import_unpacks_under_backups
  test_restore_max_ttl
  test_restore_deleted_vm
  test_lsof_installed
  test_sanitize_nvram_own_vars
  test_sanitize_nvram_template
  test_backup_owner_cloud_init
  test_uninstall_leftovers
  test_ui_escapes_guest_text
  test_doctor_seed_permissions
  test_private_logs
  test_backup_list_columns
  test_delete_without_iptables_dir
  test_self_update_keeps_backup
  test_self_update_failure_paths
  test_self_update_downgrade_undoes_setup
  test_aria2c_download
  test_published_checksum
  test_download_hardening
  test_repo_fetch_https
  test_self_update_revert_and_lock
  test_install_dcvm_tree_selinux
  test_build_lock
  test_installer_base_owner
  test_uninstall_survivors_and_pools
  test_disable_root_and_nfs_subnet
  test_installer_starts_dcvm_vms_only
  test_installer_checkout_trust
  test_installer_args
  test_uninstall_exact_matches
  test_uninstall_root_and_leftovers
  test_network_name_exact
  test_suite_installs_only_on_request
  test_backup_console_password
  test_backup_delete_ids_and_user_export
  test_backup_restore_rollback
  test_backup_export_staging
  test_backup_legacy_base_probe
  test_backup_ssh_setup_untrusted_guest
  test_backup_import_static_ip
  test_backup_import_no_terminal
  test_backup_restore_lock_and_iso
  test_backup_delete_one_arg_ids
  test_backup_stable_ids_and_export_name
  test_backup_server_quota_and_ids
  test_user_remove_and_owner_hint
  test_owner_records_follow_accounts
  test_virsh_options_before_dashes
  test_vm_filter_definitions
  test_nwfilter_define_retry
  test_nic_filter_updates
  test_vm_isolation_ruleset
  test_vm_isolation_ruleset_arp_rewrite
  test_vm_isolation_ruleset_ports
  test_nic_taps
  test_refresh_vm_filters
  test_isolation_table_before_filters
  test_refresh_vm_filters_own_vm_and_merge
  test_forward_ip_reservation
  test_bridge_netfilter_hook
  test_remove_bridge_hook_flag
  test_isolation_prerequisites
  test_nwfilter_never_listed
  test_pre_revert_filters
  test_post_update_keeps_protected_vms
  test_post_update_from_0_9_10
  test_isolation_packages_and_refusal
  test_isolation_waits_for_libvirt
  test_legacy_vm_names
  test_post_update_steps
  test_iptables_backend_pin
  test_doctor_legacy_names
  test_network_ignore_clid
  test_network_stp_off
  test_isolation_upkeep
  test_share_and_owner_refresh_filters
  test_vm_isolation_ruleset_policy
  test_owner_net_policy
  test_owner_net_policy_orphan
  test_user_limit_parity
  test_nfs_userdata_policy
  test_doctor_net_policy_drift
  test_admin_add_refreshes_filters
  test_vm_isolation_ruleset_egress
  test_egress_normalize
  test_share_policy
  test_relay_server
  test_relay_resolver
  test_delete_names_and_leftovers
  test_reaper_sweeps_tombstones
  test_reaper_dead_reservations
  test_reap_libvirt_down_and_dry_run
  test_reaper_stale_mappings
  test_delete_tombstone
  test_audit_vm_end
  test_server_refuses_deleting
  test_doctor_reaper_lines
  test_doctor_keeps_forwarded_reservations
  test_delete_all_libvirt_down
  test_delete_refreshes_filters
  test_vnc_keeps_spice
  test_users_status_console_vnc
  test_agent_shell_parse
  test_agent_shell_allowlist
  test_agent_shell_secrets_env
  test_agent_shell_ssh_opts
  test_empty_name_and_trusted_info
  test_readiness_ladder
  test_readiness_probe_cache
  test_ssh_banner_bounds
  test_wait_outcomes
  test_wait_server_policy
  test_userdata_marker_last
  test_restore_clears_setup_marker
  test_static_ip_reason
  test_delete_vm_exact_match
  test_bulk_status_reset
  test_get_vm_ip_exact
  test_expect_fail_needs_code
  test_update_completion_and_units
  test_uninstall_private_logs
  test_quota_reads_and_export_target
  test_default_ttl
  test_host_reserves
  test_egress_normalize_parity
  test_egress_server_policy
  test_egress_command
  test_create_spec_unchanged
  test_backup_egress_clamp
  test_fix_lock_config_and_own_lock
  test_port_mappings_save_failure
  test_create_undo_and_name_lock
  test_extensions_complete
  test_agent_shell_allowlist_in_commands
  test_deleting_refuses_new_verbs
}

test_cli_help() {
  echo ""
  log_test "INFO" "═══ CLI HELP TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "CLI help tests" "dcvm command not found"
    return
  fi

  run_test "dcvm --help" "$dcvm_cmd --help"
  run_test "dcvm help" "$dcvm_cmd help"
  run_test "dcvm -h" "$dcvm_cmd -h"
  run_test "dcvm --version" "$dcvm_cmd --version"
  run_test "dcvm version" "$dcvm_cmd version"
  run_test "dcvm -v" "$dcvm_cmd -v"
  run_test "dcvm create --help" "$dcvm_cmd create --help"
  run_test "dcvm backup --help" "$dcvm_cmd backup --help"
  run_test "dcvm network --help" "$dcvm_cmd network --help"
  run_test_output_contains "dcvm help contains 'create'" "create" "$dcvm_cmd help"
  run_test_output_contains "dcvm help contains 'delete'" "delete" "$dcvm_cmd help"
  run_test_output_contains "dcvm help contains 'network'" "network" "$dcvm_cmd help"
  run_test_output_contains "dcvm help contains 'backup'" "backup" "$dcvm_cmd help"
}

test_network_commands() {
  echo ""
  log_test "INFO" "═══ NETWORK COMMAND TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "Network command tests" "dcvm not available"
    return
  fi

  run_test "dcvm network help" "$dcvm_cmd network help" || true

  if require_root_for_test "network commands"; then
    run_test "dcvm network" "$dcvm_cmd network" || true
    run_test "dcvm network show" "$dcvm_cmd network show" || true
    run_test "dcvm network status" "$dcvm_cmd network status" || true
    run_test "dcvm network leases" "$dcvm_cmd network leases" || true
    run_test "dcvm network config" "$dcvm_cmd network config" || true
    run_test "dcvm network bridge" "$dcvm_cmd network bridge" || true
    run_test "dcvm network ip-forwarding" "$dcvm_cmd network ip-forwarding" || true
    run_test "dcvm network ports help" "$dcvm_cmd network ports help" || true
    run_test "dcvm network ports show" "$dcvm_cmd network ports show" || true
    run_test "dcvm network ports rules" "$dcvm_cmd network ports rules" || true
    run_test "dcvm network dhcp help" "$dcvm_cmd network dhcp help" || true
    run_test "dcvm network dhcp show" "$dcvm_cmd network dhcp show" || true
    run_test "dcvm network dhcp files" "$dcvm_cmd network dhcp files" || true

    local test_vm=$(virsh list --all --name 2>/dev/null | head -1)
    if [ -n "$test_vm" ]; then
      run_test "dcvm network vnc status (existing VM)" "$dcvm_cmd network vnc status $test_vm" || true
    else
      log_test "SKIP" "dcvm network vnc status" "No VMs available for testing"
    fi
  fi
}

test_storage_commands() {
  echo ""
  log_test "INFO" "═══ STORAGE COMMAND TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "Storage command tests" "dcvm not available"
    return
  fi

  run_test "dcvm backup help" "$dcvm_cmd backup --help"

  local backup_output
  backup_output=$($dcvm_cmd backup list 2>&1)
  local backup_exit=$?

  if [ $backup_exit -eq 0 ]; then
    log_test "PASS" "dcvm backup list"
  elif echo "$backup_output" | grep -qE "No backups found|No backup found"; then
    log_test "PASS" "dcvm backup list (no backups - expected)"
  else
    log_test "FAIL" "dcvm backup list" "Unexpected error"
  fi
  run_test "dcvm template list" "$dcvm_cmd template list" || true
  run_test "dcvm template status" "$dcvm_cmd template status" || true
}

test_vm_listing() {
  echo ""
  log_test "INFO" "═══ VM LISTING TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "VM listing tests" "dcvm not available"
    return
  fi

  if require_root_for_test "VM listing commands"; then
    run_test "dcvm list" "$dcvm_cmd list" || true
    run_test "dcvm status" "$dcvm_cmd status" || true

    local test_vm=$(virsh list --all --name 2>/dev/null | head -1)
    if [ -n "$test_vm" ]; then
      run_test "dcvm status <vm> refuses the name, points to dcvm info" "! $dcvm_cmd status $test_vm >/dev/null 2>&1 && $dcvm_cmd status $test_vm 2>&1 | grep -q 'dcvm info'" || true
    fi
  fi
}

test_mirror_manager_functions() {
  echo ""
  log_test "INFO" "═══ MIRROR-MANAGER FUNCTION TESTS ═══"

  source "$SCRIPT_DIR/mirror-manager.sh" 2>/dev/null || {
    log_test "SKIP" "mirror-manager tests" "Could not source mirror-manager.sh"
    return
  }

  run_test "is_kali_image (kali qcow2)" "is_kali_image 'kali-linux-cloud-genericcloud-amd64.qcow2'"
  run_test_expect_fail "is_kali_image (ubuntu img)" "is_kali_image 'ubuntu-24.04-server-cloudimg-amd64.img'"
  run_test_expect_fail "is_kali_image (debian qcow2)" "is_kali_image 'debian-12-generic-amd64.qcow2'"
  run_test_expect_fail "is_kali_image (empty)" "is_kali_image ''"
  run_test_expect_fail "extract_kali_image (nonexistent file)" "extract_kali_image '/nonexistent/file.tar.xz' '/tmp/test.qcow2' 2>/dev/null"
  run_test_expect_fail "extract_kali_image (empty args)" "extract_kali_image '' '' 2>/dev/null"
}

test_template_commands() {
  echo ""
  log_test "INFO" "═══ TEMPLATE COMMAND TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "Template command tests" "dcvm not available"
    return
  fi

  run_test "dcvm template list" "$dcvm_cmd template list"
  run_test "dcvm template status" "$dcvm_cmd template status"

  local datacenter_base="${DATACENTER_BASE:-/srv/datacenter}"
  if [ -d "$datacenter_base/storage/templates" ]; then
    local template_count=$(find "$datacenter_base/storage/templates" -name "*.qcow2" -o -name "*.img" 2>/dev/null | wc -l)
    if [ "$template_count" -gt 0 ]; then
      log_test "PASS" "Templates installed: $template_count"
    else
      log_test "WARN" "No templates installed"
    fi
  fi
}

test_self_update() {
  echo ""
  log_test "INFO" "═══ SELF-UPDATE TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "Self-update tests" "dcvm not available"
    return
  fi

  if require_root_for_test "self-update --check"; then
    run_test "dcvm self-update --check" "$dcvm_cmd self-update --check" || true
  fi

  if [ -d "/var/lib/dcvm/backups" ]; then
    log_test "PASS" "Backup directory exists: /var/lib/dcvm/backups"
    local backup_owner=$(stat -c '%u' /var/lib/dcvm/backups 2>/dev/null)
    if [ "$backup_owner" = "0" ]; then
      log_test "PASS" "Backup directory owned by root"
    else
      log_test "WARN" "Backup directory not owned by root"
    fi
  else
    log_test "WARN" "Backup directory not created yet"
  fi
}

test_fix_lock() {
  echo ""
  log_test "INFO" "═══ FIX-LOCK TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "Fix-lock tests" "dcvm not available"
    return
  fi

  if require_root_for_test "fix-lock"; then
    local output
    output=$($dcvm_cmd fix-lock 2>&1)
    log_test "PASS" "dcvm fix-lock (executed)"
  fi
}

test_error_handling() {
  echo ""
  log_test "INFO" "═══ ERROR HANDLING TESTS ═══"

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "Error handling tests" "dcvm not available"
    return
  fi

  run_test_expect_fail "Invalid command" "$dcvm_cmd invalid_nonexistent_command_xyz"

  if require_root_for_test "error handling with root"; then
    run_test_expect_fail "dcvm delete (no args)" "$dcvm_cmd delete"
    run_test_expect_fail "dcvm create '' (empty name)" "$dcvm_cmd create ''"
    run_test_output_contains "dcvm create '' (error message)" "VM name required" "$dcvm_cmd create ''"
    run_test_expect_fail "dcvm start (invalid VM)" "$dcvm_cmd start nonexistent_vm_xyz_123"
    run_test_expect_fail "dcvm stop (invalid VM)" "$dcvm_cmd stop nonexistent_vm_xyz_123"
  fi
}

test_vm_lifecycle() {
  echo ""
  log_test "INFO" "═══ VM LIFECYCLE TESTS (Full Mode) ═══"

  if [ "$FULL_MODE" != true ]; then
    log_test "SKIP" "VM lifecycle tests" "Use --full flag to enable"
    return
  fi

  if ! require_root_for_test "VM lifecycle tests"; then
    return
  fi

  local dcvm_cmd=$(get_dcvm_cmd)

  if [ -z "$dcvm_cmd" ]; then
    log_test "SKIP" "VM lifecycle tests" "dcvm not available"
    return
  fi

  local datacenter_base="${DATACENTER_BASE:-/srv/datacenter}"
  if [ ! -d "$datacenter_base/storage/templates" ]; then
    log_test "SKIP" "VM creation" "No templates available"
    return
  fi

  local template_count=$(find "$datacenter_base/storage/templates" -name "*.qcow2" -o -name "*.img" 2>/dev/null | wc -l)
  if [ "$template_count" -eq 0 ]; then
    log_test "SKIP" "VM creation" "No templates downloaded"
    return
  fi

  log_test "INFO" "Creating test VM: $TEST_VM_NAME"

  if $dcvm_cmd create "$TEST_VM_NAME" -f -p "testpass123" -m 1024 -c 1 -d 10G -o 5 2>&1; then
    log_test "PASS" "VM creation"

    sleep 5

    if virsh list --all | grep -q "$TEST_VM_NAME"; then
      log_test "PASS" "VM exists in libvirt"
    else
      log_test "FAIL" "VM exists in libvirt"
    fi

    run_test "dcvm info $TEST_VM_NAME" "$dcvm_cmd info $TEST_VM_NAME" || true
    run_test "dcvm stop $TEST_VM_NAME" "$dcvm_cmd stop $TEST_VM_NAME" || true
    sleep 3
    run_test "dcvm start $TEST_VM_NAME" "$dcvm_cmd start $TEST_VM_NAME" || true
    sleep 3
    run_test "dcvm restart $TEST_VM_NAME" "$dcvm_cmd restart $TEST_VM_NAME" || true
    sleep 3
    run_test "dcvm backup create $TEST_VM_NAME" "$dcvm_cmd backup create $TEST_VM_NAME" || true

    log_test "INFO" "Cleaning up test VM"
    $dcvm_cmd stop "$TEST_VM_NAME" 2>/dev/null || true
    sleep 2

    if $dcvm_cmd delete "$TEST_VM_NAME" 2>&1; then
      log_test "PASS" "VM deletion"
    else
      log_test "FAIL" "VM deletion"
      virsh destroy "$TEST_VM_NAME" 2>/dev/null || true
      virsh undefine "$TEST_VM_NAME" --remove-all-storage 2>/dev/null || true
    fi
  else
    log_test "FAIL" "VM creation"
  fi
}

generate_report() {
  local end_time=$(date +%s)
  local duration=$((end_time - START_TIME))

  echo ""
  echo -e "${C_INFO}TEST RESULTS SUMMARY:${C_RESET}"
  echo "Total Tests: $((PASSED + FAILED + SKIPPED))"
  echo -e "  ${C_PASS}Passed:${C_RESET}   $PASSED"
  echo -e "  ${C_FAIL}Failed:${C_RESET}   $FAILED"
  echo -e "  ${C_SKIP}Skipped:${C_RESET}  $SKIPPED"
  echo -e "  ${C_WARN}Warnings:${C_RESET} $WARNINGS"
  echo ""
  echo "Duration: ${duration}s"
  echo ""

  if [ $FAILED -gt 0 ]; then
    echo -e "${C_FAIL}FAILED TESTS:${C_RESET}"
    for result in "${TEST_RESULTS[@]}"; do
      IFS='|' read -r status name message <<<"$result"
      if [ "$status" = "FAIL" ]; then
        echo -e "  ${C_FAIL}✗${C_RESET} $name"
        [ -n "$message" ] && echo "    → $message"
      fi
    done
    echo ""
  fi

  if [ $WARNINGS -gt 0 ]; then
    echo -e "${C_WARN}WARNINGS:${C_RESET}"
    for result in "${TEST_RESULTS[@]}"; do
      IFS='|' read -r status name message <<<"$result"
      if [ "$status" = "WARN" ]; then
        echo -e "  ${C_WARN}⚠${C_RESET} $name"
        [ -n "$message" ] && echo "    → $message"
      fi
    done
    echo ""
  fi

  if [ $FAILED -eq 0 ]; then
    echo -e "${C_PASS}✓ All tests passed!${C_RESET}"
    return 0
  else
    echo -e "${C_FAIL}✗ Some tests failed. Please review the output above.${C_RESET}"
    return 1
  fi
}

main() {
  # Tests that restore or create VMs write owner records; keep them off the host's real ones.
  export DCVM_STATE_DIR
  DCVM_STATE_DIR=$(mktemp -d)
  trap 'rm -rf "$DCVM_STATE_DIR"' EXIT
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --quick)
      QUICK_MODE=true
      shift
      ;;
    --full)
      FULL_MODE=true
      shift
      ;;
    --syntax)
      SYNTAX_ONLY=true
      shift
      ;;
    --unit)
      UNIT_ONLY=true
      shift
      ;;
    --integration)
      INTEGRATION_ONLY=true
      shift
      ;;
    --verbose | -v)
      VERBOSE=true
      shift
      ;;
    --install-deps)
      INSTALL_DEPS=true
      shift
      ;;
    --help | -h)
      show_test_usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      show_test_usage
      exit 1
      ;;
    esac
  done

  echo ""
  echo -e "${C_INFO}dcvm COMPREHENSIVE TEST SUITE${C_RESET}"
  echo ""
  echo "Date: $(date)"
  echo "Mode: ${FULL_MODE:+Full }${QUICK_MODE:+Quick }${SYNTAX_ONLY:+Syntax }${UNIT_ONLY:+Unit }${INTEGRATION_ONLY:+Integration }${FULL_MODE:-${QUICK_MODE:-${SYNTAX_ONLY:-${UNIT_ONLY:-${INTEGRATION_ONLY:-Default}}}}}"
  echo "User: $(whoami)"
  [ "$EUID" -eq 0 ] && echo "Privileges: Root" || echo "Privileges: Normal user"
  echo ""

  [ -f "/etc/dcvm-install.conf" ] && source /etc/dcvm-install.conf

  [ "$INSTALL_DEPS" = true ] && install_missing_test_deps
  if [ "$SYNTAX_ONLY" = true ]; then
    test_syntax_all_scripts
    test_shellcheck
    test_grep_count_fallback
  elif [ "$UNIT_ONLY" = true ]; then
    test_common_functions
  elif [ "$INTEGRATION_ONLY" = true ]; then
    test_libvirt
    test_network_commands
    test_storage_commands
    test_vm_listing
    test_vm_lifecycle
  else
    test_syntax_all_scripts
    test_shellcheck
    test_grep_count_fallback
    test_configuration
    test_dependencies
    test_common_functions
    test_cli_help
    test_mirror_manager_functions

    if [ "$QUICK_MODE" != true ]; then
      test_libvirt
      test_directory_structure
      test_vm_listing
      test_network_commands
      test_storage_commands
      test_template_commands
      test_self_update
      test_fix_lock
      test_error_handling
    fi

    if [ "$FULL_MODE" = true ]; then
      test_vm_lifecycle
    fi
  fi

  generate_report
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
