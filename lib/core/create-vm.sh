#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"
source "$SCRIPT_DIR/../utils/mirror-manager.sh"

DEFAULT_PASSWORD=""
DEFAULT_MEMORY="2048"
DEFAULT_CPUS="2"
DEFAULT_DISK_SIZE="30G"
DEFAULT_OS="4"
DEFAULT_ENABLE_ROOT="y"
DEFAULT_ROOT_PASSWORD=""

declare -A MIN_DISK_SIZE_GB
MIN_DISK_SIZE_GB["debian13"]=10
MIN_DISK_SIZE_GB["debian12"]=10
MIN_DISK_SIZE_GB["debian11"]=10
MIN_DISK_SIZE_GB["ubuntu24.04"]=10
MIN_DISK_SIZE_GB["ubuntu22.04"]=10
MIN_DISK_SIZE_GB["ubuntu20.04"]=10
MIN_DISK_SIZE_GB["archlinux"]=10
MIN_DISK_SIZE_GB["fedora44"]=10
MIN_DISK_SIZE_GB["fedora45"]=10
MIN_DISK_SIZE_GB["kali"]=30 # Kali template is 25 GiB, so minimum must be larger

OS_REQUIRES_VNC=("kali" "debian13")

FORCE_MODE=false

FLAG_USERNAME=""
FLAG_PASSWORD=""
FLAG_MEMORY=""
FLAG_CPUS=""
FLAG_DISK_SIZE=""
FLAG_OS=""
FLAG_ENABLE_ROOT=""
FLAG_ROOT_PASSWORD=""
FLAG_DISABLE_ROOT=false
FLAG_WITH_SSH_KEY=false
FLAG_DISABLE_SSH_KEY=false
FLAG_STATIC_IP=""
FLAG_GRAPHICS=""
ADDITIONAL_PACKAGES=""
FLAG_TAILSCALE_AUTHKEY=""
FLAG_TTL=""
FLAG_EGRESS=""
FLAG_NO_UPGRADE=false
FLAG_WAIT=false
FLAG_JSON=false
FLAG_UEFI=false
FLAG_SHARED=false

declare -A TEMPLATE_SHA256
TEMPLATE_SHA256["ubuntu-24.04-server-cloudimg-amd64.img"]=""
TEMPLATE_SHA256["ubuntu-22.04-server-cloudimg-amd64.img"]=""
TEMPLATE_SHA256["ubuntu-20.04-server-cloudimg-amd64.img"]=""
TEMPLATE_SHA256["debian-13-genericcloud-amd64.qcow2"]=""
TEMPLATE_SHA256["debian-12-generic-amd64.qcow2"]=""
TEMPLATE_SHA256["debian-11-generic-amd64.qcow2"]=""
TEMPLATE_SHA256["Arch-Linux-x86_64-cloudimg.qcow2"]=""
TEMPLATE_SHA256["kali-linux-cloud-genericcloud-amd64.qcow2"]=""

show_usage() {
  ui_help <<EOF
dcvm create - a VM from a cloud image, set up by cloud-init

Usage: dcvm create <name>[,<name>...] [options]

Options:
  -f, --force                    No questions: defaults for everything not given (needs -p)
  -p, --password <password>      Password of the VM user (4-128 characters)
  -u, --username <name>          VM user, lowercase (default: the OS name, e.g. ubuntu; root logs in as root)
  -o, --os <1-10|file.iso>       OS (default 4, Ubuntu 24.04), or an installer ISO
  -m, --memory <MB>              Memory (default 2048)
  -c, --cpus <N>                 vCPUs (default 2)
  -d, --disk <size>              Disk size (default 30G)
  -k, --packages <list>          Packages to install on first boot, comma separated
  --ip <address>                 Static IP on the dcvm network (default: DHCP)
  --shared                       Other users' VMs may connect to it (dcvm share/unshare)
  --enable-root                  Root login with the same password
  -r, --root-password <pass>     Root login with its own password
  --disable-root                 No root login (-f turns it on otherwise)
  --with-ssh-key                 Add this host's SSH key (default)
  --without-ssh-key              Password login only
  --tailscale-authkey <key>      Install Tailscale and join the tailnet
  --graphics <none|vnc|spice>    Display (default: none; VNC for Kali and Debian 13, which refuse none)
  --uefi                         UEFI firmware instead of BIOS
  --ttl <90m|2h|3d>              Delete the VM after this long
  --egress <open|none|CIDRs>     Where it may connect past this host: anywhere (default), nowhere, or these IPv4 networks
  --no-upgrade                   Skip the OS updates at first boot: ready sooner, without the newest security fixes (not on Arch)
  --wait                         Return once SSH answers (up to 10 minutes, 30 for an ISO)
  --json                         Print the result as JSON on stdout
  -h, --help                     Show this help

OS:
   1 Debian 13     2 Debian 12      3 Debian 11      4 Ubuntu 24.04
   5 Ubuntu 22.04  6 Ubuntu 20.04   7 Arch Linux     8 Kali Linux
   9 Fedora 44    10 Fedora 45

Without -f, dcvm asks for every option you did not give.
Several names, comma separated, create one VM each (root and dcvm admins only).
Packages: nginx, apache2, mysql-server, postgresql, php, nodejs, docker.io, tailscale, or any other.

Examples:
  dcvm create web -f -p "\$VM_PASSWORD"
  dcvm create mysql -f -p "\$VM_PASSWORD" -m 4096 -c 4 -k mysql-server
  dcvm create ctf -f -p "\$VM_PASSWORD" -o 1 --ip 10.10.10.50
  dcvm create node1,node2,node3 -f -p "\$VM_PASSWORD"
  dcvm create lab
  dcvm create win -o /srv/iso/windows.iso -d 100G -m 8192
EOF
}

parse_arguments() {
  while [[ $# -gt 0 ]]; do
    case $1 in
    -u | --username)
      FLAG_USERNAME="$2"
      shift 2 || need_value "$1"
      ;;
    -p | --password)
      FLAG_PASSWORD="$2" PASSWORD_GIVEN=true
      shift 2 || need_value "$1"
      ;;
    --enable-root)
      FLAG_ENABLE_ROOT="y"
      shift
      ;;
    --disable-root)
      FLAG_DISABLE_ROOT=true
      shift
      ;;
    -r | --root-password)
      FLAG_ROOT_PASSWORD="$2"
      FLAG_ENABLE_ROOT="y"
      shift 2 || need_value "$1"
      ;;
    -m | --memory)
      FLAG_MEMORY="$2"
      shift 2 || need_value "$1"
      ;;
    -c | --cpus)
      FLAG_CPUS="$2"
      shift 2 || need_value "$1"
      ;;
    -o | --os)
      FLAG_OS="$2"
      shift 2 || need_value "$1"
      ;;
    -d | --disk)
      FLAG_DISK_SIZE="$2"
      shift 2 || need_value "$1"
      ;;
    -k | --packages)
      ADDITIONAL_PACKAGES="$2"
      shift 2 || need_value "$1"
      ;;
    --tailscale-authkey)
      FLAG_TAILSCALE_AUTHKEY="$2"
      shift 2 || need_value "$1"
      ;;
    --ip)
      FLAG_STATIC_IP="$2"
      shift 2 || need_value "$1"
      ;;
    --with-ssh-key)
      FLAG_WITH_SSH_KEY=true
      shift
      ;;
    --without-ssh-key)
      FLAG_DISABLE_SSH_KEY=true
      shift
      ;;
    --graphics)
      FLAG_GRAPHICS="$2"
      case "$FLAG_GRAPHICS" in
      none | vnc | spice | vnc,* | spice,*) ;;
      *) die invalid-argument "Invalid graphics mode '$FLAG_GRAPHICS' (none, vnc, vnc,listen=..., spice, spice,listen=...)" ;;
      esac
      shift 2 || need_value "$1"
      ;;
    -f | --force)
      FORCE_MODE=true
      shift
      ;;
    --ttl)
      FLAG_TTL="$2"
      shift 2 || need_value "$1"
      ;;
    --egress)
      FLAG_EGRESS="$2"
      shift 2 || need_value "$1"
      ;;
    --no-upgrade)
      FLAG_NO_UPGRADE=true
      shift
      ;;
    --wait)
      FLAG_WAIT=true
      shift
      ;;
    --uefi)
      FLAG_UEFI=true
      shift
      ;;
    --shared)
      FLAG_SHARED=true
      shift
      ;;
    --json)
      FLAG_JSON=true
      shift
      ;;
    -h | --help)
      show_usage
      exit 0
      ;;
    -*) die invalid-argument "Unknown option: $1 (dcvm create --help)" ;;
    *)
      [ -z "$VM_NAME" ] && {
        VM_NAME="$1"
        shift
      } || {
        die invalid-argument "Unexpected argument '$1' (packages go in -k <package1,package2,...>)"
      }
      ;;
    esac
  done
}

check_dependencies() {
  local missing_deps=()
  local iso_tool=""

  if command -v mkisofs >/dev/null 2>&1; then
    iso_tool="mkisofs"
  elif command -v genisoimage >/dev/null 2>&1; then
    iso_tool="genisoimage"
  else
    missing_deps+=("genisoimage or mkisofs")
  fi

  if ! command -v virt-customize >/dev/null 2>&1; then
    missing_deps+=("virt-customize (install libguestfs-tools)")
  fi

  for cmd in virsh virt-install qemu-img openssl bc; do
    command -v "$cmd" >/dev/null 2>&1 || missing_deps+=("$cmd")
  done
  if [ ${#missing_deps[@]} -gt 0 ]; then
    print_error "Missing required dependencies: ${missing_deps[*]}"
    echo "Please install them first and try again."
    exit 1
  fi
  vm_isolation_ready || exit $?

  if ! virsh net-info "$NETWORK_NAME" >/dev/null 2>&1; then
    print_error "Network '$NETWORK_NAME' does not exist"
    echo "Recreate it: sudo bash $SCRIPT_DIR/../installation/install-dcvm.sh --network-only"
    exit 1
  fi

  if ! virsh net-list --name | grep -qxF "$NETWORK_NAME"; then
    print_warning "Network '$NETWORK_NAME' is not active. Starting it..."
    if virsh net-start "$NETWORK_NAME" >/dev/null 2>&1; then
      print_success "Network '$NETWORK_NAME' started"
    else
      print_error "Failed to start network '$NETWORK_NAME'"
      echo "Please run: virsh net-start $NETWORK_NAME"
      exit 1
    fi
  fi
}

# These configure a cloud image through cloud-init; an installer ISO would ignore them.
iso_handoff_check() {
  local opt
  for opt in "${ADDITIONAL_PACKAGES:+-k}" "${FLAG_ROOT_PASSWORD:+-r}" "${FLAG_TAILSCALE_AUTHKEY:+--tailscale-authkey}" \
    "$([ "${PASSWORD_GIVEN:-false}" = true ] && echo -p)" \
    "$([ "$FLAG_ENABLE_ROOT" = y ] && echo --enable-root)" "$([ "$FLAG_NO_UPGRADE" = true ] && echo --no-upgrade)"; do
    [ -z "$opt" ] && continue
    die invalid-argument "$opt does nothing with an ISO: the installer sets up the OS"
  done
  if [ "${#VM_NAMES[@]}" -gt 1 ]; then
    die invalid-argument "One VM per ISO create"
  fi
}

# Only a path or an .iso name is an ISO, so a stray file named 4 in the cwd is not.
is_iso_choice() { [[ "$1" == *.[iI][sS][oO] ]] || [[ "$1" == */* && -f "$1" ]]; }

# Every option but -f, --wait, --json and the secrets (create_secrets), with defaults filled in (docs/compatibility.md#retries).
create_spec() {
  local ip="" root=on ssh_key=on
  [ -z "$BASE_STATIC_IP" ] || ip=$(compute_incremental_ip "$BASE_STATIC_IP" "$1" "${#VM_NAMES[@]}" 2>/dev/null)
  [ "$FLAG_DISABLE_ROOT" = true ] && root=off
  [ "$FLAG_DISABLE_SSH_KEY" = true ] && [ "$FLAG_WITH_SSH_KEY" != true ] && ssh_key=off
  # egress and no_upgrade only when given, so a VM made before they existed still matches its retry.
  printf 'os=%s cpus=%s memory_mb=%s disk=%s ip=%s user=%s packages=%s root=%s ssh_key=%s graphics=%s uefi=%s ttl=%s shared=%s%s%s' \
    "${FLAG_OS:-$DEFAULT_OS}" "${FLAG_CPUS:-$DEFAULT_CPUS}" "${FLAG_MEMORY:-$DEFAULT_MEMORY}" "${FLAG_DISK_SIZE:-$DEFAULT_DISK_SIZE}" \
    "$ip" "$FLAG_USERNAME" "${ADDITIONAL_PACKAGES//[[:space:]]/}" "$root" "$ssh_key" "$FLAG_GRAPHICS" "$FLAG_UEFI" "$FLAG_TTL" "$FLAG_SHARED" \
    "${FLAG_EGRESS:+ egress=$FLAG_EGRESS}" "$([ "$FLAG_NO_UPGRADE" = true ] && echo " no_upgrade=on")"
}

# Length-prefixed, so no two different sets of secrets join to the same text; a digest, as openssl passwd reads only 256 bytes.
create_secrets() {
  printf '%s:%s%s:%s%s' "${#FLAG_PASSWORD}" "$FLAG_PASSWORD" "${#FLAG_ROOT_PASSWORD}" "$FLAG_ROOT_PASSWORD" "$FLAG_TAILSCALE_AUTHKEY" | sha256sum | cut -d' ' -f1
}

# An older host's osinfo-db lacks newer releases (Ubuntu 20.04 has no debian13): use the newest one it knows.
known_os_variant() {
  local ids
  ids=$(cat /usr/share/osinfo/os/*/*.xml /etc/osinfo/os/*/*.xml 2>/dev/null | sed -n 's|.*<short-id>\(.*\)</short-id>.*|\1|p')
  if [ -z "$ids" ] || grep -qx -- "$1" <<<"$ids"; then
    echo "$1"
  else
    grep -E "^${1%%[0-9]*}[0-9.]+$" <<<"$ids" | sort -V | tail -1 | grep . || echo generic
  fi
}

select_os() {
  [ "$FORCE_MODE" = true ] && [ -z "$VM_OS_CHOICE" ] && VM_OS_CHOICE="$DEFAULT_OS"
  if [ "$FORCE_MODE" != true ] && [ -z "$FLAG_OS" ]; then
    while true; do
      ui_section "Operating system"
      cat <<-EOF
			  1  Debian 13       4  Ubuntu 24.04 (default)   7  Arch Linux
			  2  Debian 12       5  Ubuntu 22.04             8  Kali Linux
			  3  Debian 11       6  Ubuntu 20.04             9  Fedora 44
			                                                10  Fedora 45
			  or the path to an ISO file
			EOF
      read -r -p "Choose [4]: " VM_OS_CHOICE || no_input
      VM_OS_CHOICE=${VM_OS_CHOICE:-4}
      break
    done
  fi
  case "$VM_OS_CHOICE" in
  1)
    VM_OS="debian13"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/debian-13-genericcloud-amd64.qcow2"
    OS_VARIANT="debian13"
    ;;
  2)
    VM_OS="debian12"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/debian-12-generic-amd64.qcow2"
    OS_VARIANT="debian12"
    ;;
  3)
    VM_OS="debian11"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/debian-11-generic-amd64.qcow2"
    OS_VARIANT="debian11"
    print_warning "Debian 11 is end of life (no security updates since August 2026); it installs packages from archive.debian.org"
    ;;
  4)
    VM_OS="ubuntu24.04"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/ubuntu-24.04-server-cloudimg-amd64.img"
    OS_VARIANT="ubuntu24.04"
    ;;
  5)
    VM_OS="ubuntu22.04"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/ubuntu-22.04-server-cloudimg-amd64.img"
    OS_VARIANT="ubuntu22.04"
    ;;
  6)
    VM_OS="ubuntu20.04"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/ubuntu-20.04-server-cloudimg-amd64.img"
    OS_VARIANT="ubuntu20.04"
    ;;
  7)
    VM_OS="archlinux"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/Arch-Linux-x86_64-cloudimg.qcow2"
    OS_VARIANT="archlinux"
    ;;
  8)
    VM_OS="kali"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/kali-linux-cloud-genericcloud-amd64.qcow2"
    OS_VARIANT="debian12"
    ;;
  9)
    VM_OS="fedora44"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/Fedora-Cloud-Base-Generic-44.x86_64.qcow2"
    OS_VARIANT="fedora44"
    ;;
  10)
    VM_OS="fedora45"
    TEMPLATE_FILE="$DATACENTER_BASE/storage/templates/Fedora-Cloud-Base-Generic-45.x86_64.qcow2"
    OS_VARIANT="fedora45"
    ;;
  *)

    if is_iso_choice "$VM_OS_CHOICE"; then
      if [ "$(caller_role)" != root ] && [ "$VM_OS_CHOICE" != "$DATACENTER_BASE/vms/$VM_NAME/installer.iso" ]; then
        die invalid-argument "Pass the ISO as a file instead: dcvm create $VM_NAME -o <file.iso>"
      fi
      print_info "Detected ISO file - switching to custom ISO installation mode..."
      local force_flag=()
      [ "$FORCE_MODE" = true ] && force_flag=(-f)
      iso_handoff_check
      [ "$FLAG_JSON" = true ] && exec 1>&3 3>&-
      # custom-iso.sh takes the VM's lock itself; an inherited hold would make it wait on itself.
      [ -z "${VM_LOCK_FD:-}" ] || exec {VM_LOCK_FD}>&-
      exec "$SCRIPT_DIR/custom-iso.sh" "$VM_NAME" --iso "$VM_OS_CHOICE" \
        ${FLAG_MEMORY:+-m "$FLAG_MEMORY"} \
        ${FLAG_CPUS:+-c "$FLAG_CPUS"} \
        ${FLAG_DISK_SIZE:+-d "$FLAG_DISK_SIZE"} \
        ${FLAG_STATIC_IP:+--ip "$FLAG_STATIC_IP"} \
        ${FLAG_TTL:+--ttl "$FLAG_TTL"} \
        ${FLAG_EGRESS:+--egress "$FLAG_EGRESS"} \
        ${FLAG_USERNAME:+-u "$FLAG_USERNAME"} \
        ${FLAG_GRAPHICS:+--graphics "$FLAG_GRAPHICS"} \
        $([ "$FLAG_UEFI" = true ] && echo --uefi) \
        $([ "$FLAG_SHARED" = true ] && echo --shared) \
        $([ "$FLAG_JSON" = true ] && echo --json) \
        $([ "$FLAG_WAIT" = true ] && echo --wait) \
        "${force_flag[@]}"
      exit $?
    fi
    if [ "$FORCE_MODE" = true ] || [ -n "$FLAG_OS" ]; then
      die invalid-argument "Invalid OS selection: $VM_OS_CHOICE. Must be 1-10 or path to ISO file."
    else
      echo "Invalid selection! Please enter 1-10 or full path to an ISO file."
      echo ""
      select_os
      return
    fi
    ;;
  esac
  # pacman installs the base packages without upgrading the rest, a partial upgrade Arch doesn't support; openssh is one of them.
  if [ "$FLAG_NO_UPGRADE" = true ] && [ "$VM_OS" = archlinux ]; then
    die invalid-argument "--no-upgrade doesn't work on Arch: installing packages without upgrading the rest is unsupported there"
  fi
  # Without a video device their GRUB loops and the VM never boots.
  if [ "${FLAG_GRAPHICS:-}" = none ] && os_requires_vnc "$VM_OS"; then
    die invalid-argument "Kali and Debian 13 need a display: use --graphics vnc or spice, or leave --graphics out"
  fi
  if [ ! -f "$TEMPLATE_FILE" ]; then
    mkdir -p "$DATACENTER_BASE/storage/templates"
    local tmpl_key
    tmpl_key="$(basename "$TEMPLATE_FILE")"
    local expected_sha
    expected_sha="${TEMPLATE_SHA256[$tmpl_key]:-}"
    ui_title "Downloading the $(image_label "${TEMPLATE_FILE##*/}") image" "$tmpl_key, shared by every $(image_label "${TEMPLATE_FILE##*/}") VM"
    if download_image_ui "$tmpl_key" "$TEMPLATE_FILE" 104857600 "$expected_sha"; then
      TEMPLATE_DOWNLOADED=true
    else
      print_error "Could not download the $(image_label "${TEMPLATE_FILE##*/}") image. dcvm template check $tmpl_key tests the mirrors."
      "$SCRIPT_DIR/../utils/doctor.sh" --quiet --fast --only host,storage || true
      exit 1
    fi
  fi
}

os_requires_vnc() {
  local os="$1"
  for vnc_os in "${OS_REQUIRES_VNC[@]}"; do
    [[ "$os" == "$vnc_os" ]] && return 0
  done
  return 1
}

setup_user_account() {
  [ "$FORCE_MODE" = true ] && print_info "User account setup" || ui_section "User"

  if [ -n "$FLAG_USERNAME" ]; then
    VM_USERNAME="$FLAG_USERNAME"
    if ! validate_username "$VM_USERNAME"; then
      die invalid-argument "Invalid username: $VM_USERNAME (3-32 characters, starts with a lowercase letter or _, only lowercase letters, digits, _ and -, not admin, administrator, sysadmin, user or guest, nor an account the image already has, such as daemon, www-data, nobody or sshd)"
    fi
    [ "$FORCE_MODE" = true ] && print_success "Username: $VM_USERNAME" || print_success "Username set to: $VM_USERNAME"
  elif [ "$FORCE_MODE" = true ]; then
    VM_USERNAME=$(default_username "$VM_OS")
    print_success "Username: $VM_USERNAME (default)"
  else
    interactive_prompt_username
  fi

  if [ "$VM_USERNAME" = "root" ]; then
    print_warning "Warning: configuring root login for VM $VM_NAME (username 'root')"
  fi

  [ "$FORCE_MODE" != true ] && echo ""

  if [ -n "$FLAG_PASSWORD" ]; then
    [ "$FORCE_MODE" = true ] && print_info "Password setup" || ui_section "Password" "for $VM_USERNAME"
    VM_PASSWORD="$FLAG_PASSWORD"
    validation_result=$(validate_password "$VM_PASSWORD") || die invalid-argument "Invalid password: $validation_result"
    [ "$FORCE_MODE" = true ] && print_success "Password configured" || print_success "User '$VM_USERNAME' password configured successfully"
  elif [ "$FORCE_MODE" = true ]; then
    die invalid-argument "Password is required in force mode. Use -p <password>"
  else
    interactive_prompt_password
  fi

  [ "$FORCE_MODE" != true ] && echo ""
}

setup_root_access() {
  # Runs once per VM of a batch, so the parsed flags stay untouched.
  local root_flag="$FLAG_ENABLE_ROOT"
  if [ "$FLAG_DISABLE_ROOT" = true ]; then
    if [ "$VM_USERNAME" = "root" ] || [ -n "$FLAG_ENABLE_ROOT" ]; then
      die invalid-argument "--disable-root can't be combined with username root, --enable-root or --root-password"
    fi
    root_flag="n"
  fi

  if [ "$VM_USERNAME" = "root" ]; then
    if [ -n "$FLAG_ROOT_PASSWORD" ] && [ "$FLAG_ROOT_PASSWORD" != "$VM_PASSWORD" ]; then
      die invalid-argument "Username is root: use only -p for root's password (--root-password differs)"
    fi
    ENABLE_ROOT="y"
    ROOT_PASSWORD="$VM_PASSWORD"
    print_success "Root access enabled (username is root)"
    [ "$FORCE_MODE" != true ] && echo ""
    return 0
  fi

  if [ "$FORCE_MODE" = true ]; then
    print_info "Root access configuration"
    [ -n "$root_flag" ] && ENABLE_ROOT="$root_flag" || ENABLE_ROOT="$DEFAULT_ENABLE_ROOT"
    ROOT_PASSWORD=""
    if [[ "$ENABLE_ROOT" =~ ^[Yy]$ ]]; then
      if [ -n "$FLAG_ROOT_PASSWORD" ]; then
        ROOT_PASSWORD="$FLAG_ROOT_PASSWORD"
        validation_result=$(validate_password "$ROOT_PASSWORD") || die invalid-argument "Invalid root password: $validation_result"
      else
        ROOT_PASSWORD="$VM_PASSWORD"
      fi
      print_success "Root access enabled"
    else
      print_success "Root access disabled"
    fi
  else
    if [ -n "$root_flag" ]; then
      ui_section "Root login"
      ENABLE_ROOT="$root_flag"
      ROOT_PASSWORD=""
      if [[ "$ENABLE_ROOT" =~ ^[Yy]$ ]]; then
        if [ -n "$FLAG_ROOT_PASSWORD" ]; then
          ROOT_PASSWORD="$FLAG_ROOT_PASSWORD"
          validation_result=$(validate_password "$ROOT_PASSWORD") || die invalid-argument "Invalid root password: $validation_result"
        else
          ROOT_PASSWORD="$VM_PASSWORD"
        fi
        print_success "Root will use the same password"
        print_success "Root access enabled"
      else
        print_success "Root access disabled"
      fi
    else
      interactive_prompt_root
    fi
  fi

  [ "$FORCE_MODE" != true ] && echo ""
}

# The key goes into user-data as one YAML line: printable ASCII only, first valid key only.
first_ssh_key() {
  LC_ALL=C tr -cd '\040-\176\n' 2>/dev/null <"$1" | grep -m1 -E '^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-[a-z0-9@.-]+) [A-Za-z0-9+/=]+( .*)?$'
}

# YAML 1.1 reads bare yes, off, null or 123 as non-strings, and ": " or " #" end a plain value.
yaml_quote() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  printf '"%s"' "$s"
}

setup_ssh_key() {
  SSH_KEY=""
  SETUP_SSH_KEY=true

  [ "$FLAG_DISABLE_SSH_KEY" = true ] && SETUP_SSH_KEY=false
  [ "$FLAG_WITH_SSH_KEY" = true ] && SETUP_SSH_KEY=true

  if [ "$SETUP_SSH_KEY" = true ]; then
    [ "$FORCE_MODE" = true ] && print_info "SSH key setup" || ui_section "SSH key"
    if [ "$(caller_role)" != root ]; then
      SSH_KEY=$(first_ssh_key "${DCVM_SSH_PUBKEY_FILE:-/dev/null}")
      [ -n "$SSH_KEY" ] && print_success "SSH key configured (yours)" || print_warning "No SSH key of yours was found; log in with the password"
    elif [ -f ~/.ssh/id_rsa.pub ]; then
      SSH_KEY=$(first_ssh_key ~/.ssh/id_rsa.pub)
      [ "$FORCE_MODE" = true ] && print_success "SSH key configured" || print_success "Using existing RSA SSH key from ~/.ssh/id_rsa.pub"
    else
      [ "$FORCE_MODE" = true ] && print_info "Creating SSH key" || print_info "No RSA SSH key found. Creating new RSA SSH key..."
      if ssh-keygen -t rsa -b 4096 -f ~/.ssh/id_rsa -N "" -C "$VM_USERNAME@$(hostname)" >/dev/null 2>&1; then
        SSH_KEY=$(first_ssh_key ~/.ssh/id_rsa.pub)
        SSH_KEY_CREATED=true
        [ "$FORCE_MODE" = true ] && print_success "SSH key created" || print_success "Created new RSA SSH key at ~/.ssh/id_rsa"
      else
        print_error "Failed to create SSH key"
        exit 1
      fi
    fi
  else
    [ "$FORCE_MODE" = true ] && print_info "SSH key disabled" || print_info "SSH key authentication disabled - using password-only authentication"
  fi
}

compute_incremental_ip() {
  local base_ip="$1"
  local idx="$2"
  local total="$3"

  # Its reason goes to stderr, which the caller's $(...) leaves on the terminal.
  validate_ip_in_subnet "$base_ip" || return 1
  IFS='.' read -r a b c d <<<"$base_ip"
  local prefix="${a}.${b}.${c}"
  local base_last=$d

  local forward=$((base_last + idx))
  local assigned
  if [ $forward -le 254 ]; then
    assigned=$forward
  else
    local overflow=$((forward - 254))
    assigned=$((base_last - overflow))
  fi

  if [ $assigned -lt 2 ] || [ $assigned -gt 254 ]; then
    return 1
  fi

  echo "${prefix}.${assigned}"
  return 0
}

setup_static_ip() {
  if [ -n "$FLAG_STATIC_IP" ]; then
    validate_ip_in_subnet "$FLAG_STATIC_IP" >&2 || exit "$(error_status invalid-argument)"
    claim_static_ip "$VM_NAME" "$FLAG_STATIC_IP" || exit
    [ "$FORCE_MODE" = true ] && print_info "Static IP: $FLAG_STATIC_IP" || print_success "Using static IP: $FLAG_STATIC_IP"
  elif [ "$FORCE_MODE" != true ]; then
    interactive_prompt_static_ip
  fi
}

wants_tailscale() {
  local p
  local -a pkgs=()
  IFS=',' read -ra pkgs <<<"$ADDITIONAL_PACKAGES"
  for p in "${pkgs[@]}"; do
    p=$(trim_whitespace "$p")
    [ "${p,,}" = tailscale ] && return 0
  done
  return 1
}

web_servers_clash() {
  local p=",${ADDITIONAL_PACKAGES//[[:space:]]/},"
  [[ "$p" == *,nginx,* && ("$p" == *,apache2,* || "$p" == *,apache,*) ]]
}

# The key ends up in a root shell command inside the guest.
valid_tailscale_authkey() { [[ "$1" =~ ^tskey-[A-Za-z0-9_-]+$ ]]; }

setup_tailscale() {
  TAILSCALE_AUTHKEY=""
  if [ -n "$FLAG_TAILSCALE_AUTHKEY" ] && ! valid_tailscale_authkey "$FLAG_TAILSCALE_AUTHKEY"; then
    die invalid-argument "Invalid Tailscale auth key: it must look like tskey-auth-..."
  fi
  if [ -n "$FLAG_TAILSCALE_AUTHKEY" ] && ! wants_tailscale; then
    if [ -n "$ADDITIONAL_PACKAGES" ]; then
      ADDITIONAL_PACKAGES="${ADDITIONAL_PACKAGES},tailscale"
    else
      ADDITIONAL_PACKAGES="tailscale"
    fi
  fi

  if ! wants_tailscale; then
    return 0
  fi

  if [ "$FORCE_MODE" = true ]; then
    [ "$FORCE_MODE" = true ] && print_info "Tailscale VPN configuration" || ui_section "Tailscale"
    if [ -n "$FLAG_TAILSCALE_AUTHKEY" ]; then
      TAILSCALE_AUTHKEY="$FLAG_TAILSCALE_AUTHKEY"
      print_success "Tailscale will auto-connect with provided auth key"
    else
      print_success "Tailscale will be installed (manual connection required)"
    fi
  else
    echo ""
    print_info "Tailscale VPN installation detected!"
    while true; do
      read -p "Would you like to connect automatically with an auth key? (y/N): " use_authkey || no_input
      use_authkey=${use_authkey:-n}
      if [[ "$use_authkey" =~ ^[Yy]$ ]]; then
        while true; do
          read -p "Enter Tailscale auth key: " TAILSCALE_AUTHKEY || no_input
          if [ -z "$TAILSCALE_AUTHKEY" ]; then
            print_error "Auth key cannot be empty"
            continue
          fi
          if ! valid_tailscale_authkey "$TAILSCALE_AUTHKEY"; then
            print_error "Invalid auth key: it must look like tskey-auth-..."
            continue
          fi
          print_success "Tailscale will auto-connect with provided auth key"
          break
        done
        break
      elif [[ "$use_authkey" =~ ^[Nn]$ ]]; then
        print_success "Tailscale will be installed (manual connection required)"
        print_info "After VM boot, run: sudo tailscale up"
        break
      else
        print_error "Please enter 'y' for yes or 'n' for no"
      fi
    done
  fi
}

interactive_prompt_username() {
  while true; do
    read -p "Enter username for VM (default: $(default_username "$VM_OS")): " VM_USERNAME || no_input
    VM_USERNAME=${VM_USERNAME:-$(default_username "$VM_OS")}
    if validate_username "$VM_USERNAME"; then
      print_success "Username set to: $VM_USERNAME"
      break
    else
      print_error "Invalid username! Requirements:"
      cat <<-EOF
			  - 3-32 characters long
			  - Start with a lowercase letter or underscore
			  - Only lowercase letters, numbers, underscore, hyphen allowed
			  - Not a reserved name (admin, administrator, sysadmin, user, guest) or an account the image already has (daemon, www-data, nobody, sshd...)
			  - Examples: dbadmin, user1, my_user, test-vm, root
			
			EOF
    fi
  done
}

interactive_prompt_password() {
  ui_section "Password" "for $VM_USERNAME"
  while true; do
    read_password "Password: " VM_PASSWORD
    [ -z "$VM_PASSWORD" ] && {
      print_error "Password cannot be empty!"
      echo ""
      continue
    }
    validation_result=$(validate_password "$VM_PASSWORD")
    [ $? -ne 0 ] && {
      print_error "$validation_result"
      echo ""
      continue
    }
    read_password "Retype password: " VM_PASSWORD_CONFIRM
    [ "$VM_PASSWORD" = "$VM_PASSWORD_CONFIRM" ] && {
      print_success "User '$VM_USERNAME' password configured successfully"
      break
    }
    print_error "Passwords do not match! Please try again."
    echo ""
  done
}

interactive_prompt_memory() {
  while true; do
    read -p "Memory in MB (default: 2048, available: ${HOST_MEMORY_MB}MB, max recommended: ${MAX_VM_MEMORY}MB): " VM_MEMORY || no_input
    VM_MEMORY=$(echo "$VM_MEMORY" | xargs)
    VM_MEMORY=${VM_MEMORY:-2048}
    [[ ! "$VM_MEMORY" =~ ^[0-9]+$ ]] && {
      print_error "Memory must be a number"
      continue
    }
    [ "$VM_MEMORY" -lt 512 ] && {
      print_error "Memory must be at least 512MB"
      continue
    }
    if [ "$VM_MEMORY" -gt "$MAX_VM_MEMORY" ]; then
      print_warning "Warning: Requested ${VM_MEMORY}MB exceeds recommended ${MAX_VM_MEMORY}MB"
      read -p "Continue anyway? (y/N): " continue_anyway || no_input
      [[ ! "$continue_anyway" =~ ^[Yy]$ ]] && continue
    fi
    break
  done
}

interactive_prompt_cpus() {
  while true; do
    read -p "Number of CPUs (default: 2, available: ${HOST_CPUS}, max recommended: ${MAX_VM_CPUS}): " VM_CPUS || no_input
    VM_CPUS=$(echo "$VM_CPUS" | xargs)
    VM_CPUS=${VM_CPUS:-2}
    [[ ! "$VM_CPUS" =~ ^[0-9]+$ ]] && {
      print_error "CPU count must be a number"
      continue
    }
    [ "$VM_CPUS" -lt 1 ] && {
      print_error "CPU count must be at least 1"
      continue
    }
    if [ "$VM_CPUS" -gt "$MAX_VM_CPUS" ]; then
      print_warning "Warning: Requested ${VM_CPUS} CPUs exceeds recommended ${MAX_VM_CPUS}"
      read -p "Continue anyway? (y/N): " continue_anyway || no_input
      [[ ! "$continue_anyway" =~ ^[Yy]$ ]] && continue
    fi
    break
  done
}

interactive_prompt_disk() {
  local default_disk=$(get_default_disk_size)
  local min_disk_gb="${MIN_DISK_SIZE_GB[$VM_OS]:-5}"
  while true; do
    read -p "Disk size (default: ${default_disk}, min for $VM_OS: ${min_disk_gb}G, format: 10G, 500M, 2T): " VM_DISK_SIZE || no_input
    VM_DISK_SIZE=${VM_DISK_SIZE:-$default_disk}
    if validate_disk_size "$VM_DISK_SIZE"; then
      break
    fi
  done
}

interactive_prompt_root() {
  ui_section "Root login"
  while true; do
    read -p "Enable root login? (Y/n): " ENABLE_ROOT || no_input
    ENABLE_ROOT=${ENABLE_ROOT:-y}
    [[ "$ENABLE_ROOT" =~ ^[YyNn]$ ]] && break
    print_error "Please enter 'y' for yes or 'n' for no"
  done
  ROOT_PASSWORD=""
  if [[ "$ENABLE_ROOT" =~ ^[Yy]$ ]]; then
    while true; do
      read -p "Use same password for root? (Y/n): " SAME_ROOT_PASSWORD || no_input
      SAME_ROOT_PASSWORD=${SAME_ROOT_PASSWORD:-y}
      [[ "$SAME_ROOT_PASSWORD" =~ ^[YyNn]$ ]] && break
      print_error "Please enter 'y' for yes or 'n' for no"
    done
    if [[ "$SAME_ROOT_PASSWORD" =~ ^[Yy]$ ]]; then
      ROOT_PASSWORD="$VM_PASSWORD"
      print_success "Root will use the same password"
    else
      echo ""
      print_info "Setting password for root user..."
      while true; do
        read_password "Password: " ROOT_PASSWORD
        [ -z "$ROOT_PASSWORD" ] && {
          print_error "Password cannot be empty!"
          echo ""
          continue
        }
        validation_result=$(validate_password "$ROOT_PASSWORD")
        [ $? -ne 0 ] && {
          print_error "$validation_result"
          echo ""
          continue
        }
        read_password "Retype password: " ROOT_PASSWORD_CONFIRM
        [ "$ROOT_PASSWORD" = "$ROOT_PASSWORD_CONFIRM" ] && {
          print_success "Root password configured successfully"
          break
        }
        print_error "Passwords do not match! Please try again."
        echo ""
      done
    fi
    print_success "Root access enabled"
  else
    print_success "Root access disabled"
  fi
}

interactive_prompt_ssh_key() {
  SETUP_SSH_KEY=false
  while true; do
    read -p "Setup SSH key for passwordless authentication? (Y/n): " ENABLE_SSH_KEY || no_input
    ENABLE_SSH_KEY=${ENABLE_SSH_KEY:-y}
    if [[ "$ENABLE_SSH_KEY" =~ ^[YyNn]$ ]]; then
      [[ "$ENABLE_SSH_KEY" =~ ^[Yy]$ ]] && SETUP_SSH_KEY=true
      break
    fi
    print_error "Please enter 'y' for yes or 'n' for no"
  done
  if [ "$SETUP_SSH_KEY" = true ]; then
    ui_section "SSH key"
    if [ "$(caller_role)" != root ]; then
      SSH_KEY=$(first_ssh_key "${DCVM_SSH_PUBKEY_FILE:-/dev/null}")
      [ -n "$SSH_KEY" ] && print_success "SSH key configured (yours)" || print_warning "No SSH key of yours was found; log in with the password"
    elif [ -f ~/.ssh/id_rsa.pub ]; then
      SSH_KEY=$(first_ssh_key ~/.ssh/id_rsa.pub)
      print_success "Using existing RSA SSH key from ~/.ssh/id_rsa.pub"
    else
      print_info "No RSA SSH key found. Creating new RSA SSH key..."
      if ssh-keygen -t rsa -b 4096 -f ~/.ssh/id_rsa -N "" -C "$VM_USERNAME@$(hostname)" >/dev/null 2>&1; then
        SSH_KEY=$(first_ssh_key ~/.ssh/id_rsa.pub)
        SSH_KEY_CREATED=true
        print_success "Created new RSA SSH key at ~/.ssh/id_rsa"
      else
        print_error "Failed to create SSH key"
        exit 1
      fi
    fi
  else
    print_info "SSH key authentication disabled - using password-only authentication"
  fi
}

interactive_prompt_static_ip() {
  local subnet="${NETWORK_SUBNET:-10.10.10}"
  echo ""
  print_info "Static IP Configuration..."
  cat <<NETINFO
  Network subnet: ${subnet}.0/24
  Gateway: ${subnet}.1
  Valid range: ${subnet}.2 - ${subnet}.254

NETINFO

  while true; do
    read -p "Use static IP? (y/N, default: DHCP): " use_static || no_input
    use_static=${use_static:-n}

    if [[ "$use_static" =~ ^[Nn]$ ]]; then
      FLAG_STATIC_IP=""
      print_success "Using DHCP for automatic IP assignment"
      break
    elif [[ "$use_static" =~ ^[Yy]$ ]]; then
      while true; do
        read -p "Enter static IP (e.g., ${subnet}.50): " FLAG_STATIC_IP || no_input
        if [ -z "$FLAG_STATIC_IP" ]; then
          print_error "IP address cannot be empty"
          continue
        fi
        if claim_static_ip "$VM_NAME" "$FLAG_STATIC_IP"; then
          print_success "Static IP set to: $FLAG_STATIC_IP"
          break 2
        fi
      done
    else
      print_error "Please enter 'y' for static IP or 'n' for DHCP"
    fi
  done
}

validate_disk_size() {
  local disk_size="$1"
  local os_type="${2:-$VM_OS}"
  [[ ! "$disk_size" =~ ^[0-9]+[GMT]$ ]] && {
    print_error "Disk size format: number + G/M/T (e.g., 20G, 512M, 1T)"
    return 1
  }
  local size_num=$((10#${disk_size%[GMT]}))
  local size_unit=${disk_size: -1}
  local size_in_mb=0
  case "$size_unit" in
  "M") size_in_mb=$size_num ;;
  "G") size_in_mb=$((size_num * 1024)) ;;
  "T") size_in_mb=$((size_num * 1024 * 1024)) ;;
  esac

  local min_disk_gb="${MIN_DISK_SIZE_GB[$os_type]:-5}"
  local min_disk_mb=$((min_disk_gb * 1024))
  if [ "$size_in_mb" -lt "$min_disk_mb" ]; then
    print_error "$os_type requires minimum ${min_disk_gb}G disk"
    return 1
  fi

  case "$size_unit" in
  "M") [ "$size_num" -lt 100 ] && {
    print_error "Minimum disk size is 100M"
    return 1
  } ;;
  "G") [ "$size_num" -lt 1 ] || [ "$size_num" -gt 1000 ] && {
    print_error "Disk size must be between 1G and 1000G"
    return 1
  } ;;
  "T") [ "$size_num" -gt 10 ] && {
    print_error "Maximum disk size is 10T"
    return 1
  } ;;
  esac
  return 0
}

get_default_disk_size() {
  local os_type="${1:-$VM_OS}"
  local min_disk_gb="${MIN_DISK_SIZE_GB[$os_type]:-5}"
  local default_num=$(echo "$DEFAULT_DISK_SIZE" | sed 's/[GMT]$//')

  if [ "$default_num" -lt "$min_disk_gb" ]; then
    echo "${min_disk_gb}G"
  else
    echo "$DEFAULT_DISK_SIZE"
  fi
}

setup_vm_resources() {
  [ "$FORCE_MODE" = true ] && print_info "Resource configuration" || ui_section "Resources"

  if [ "$FORCE_MODE" = true ]; then
    VM_MEMORY="${FLAG_MEMORY:-$DEFAULT_MEMORY}"
    VM_CPUS="${FLAG_CPUS:-$DEFAULT_CPUS}"
    VM_DISK_SIZE="${FLAG_DISK_SIZE:-$(get_default_disk_size)}"
    [[ ! "$VM_MEMORY" =~ ^[0-9]+$ ]] && {
      die invalid-argument "Memory must be a number"
    }
    [ "$VM_MEMORY" -lt 512 ] && {
      die invalid-argument "Memory must be at least 512MB"
    }
    [ "$VM_MEMORY" -gt "$MAX_VM_MEMORY" ] && print_warning "Warning: Requested ${VM_MEMORY}MB exceeds recommended ${MAX_VM_MEMORY}MB"
    [[ ! "$VM_CPUS" =~ ^[0-9]+$ ]] && {
      die invalid-argument "CPU count must be a number"
    }
    [ "$VM_CPUS" -lt 1 ] && {
      die invalid-argument "CPU count must be at least 1"
    }
    [ "$VM_CPUS" -gt "$MAX_VM_CPUS" ] && print_warning "Warning: Requested ${VM_CPUS} CPUs exceeds recommended ${MAX_VM_CPUS}"
    validate_disk_size "$VM_DISK_SIZE" || exit "$(error_status invalid-argument)"
  else
    if [ -n "$FLAG_MEMORY" ]; then
      VM_MEMORY="$FLAG_MEMORY"
      [[ ! "$VM_MEMORY" =~ ^[0-9]+$ ]] && {
        die invalid-argument "Memory must be a number"
      }
      [ "$VM_MEMORY" -lt 512 ] && {
        die invalid-argument "Memory must be at least 512MB"
      }
      [ "$VM_MEMORY" -gt "$MAX_VM_MEMORY" ] && print_warning "Warning: Requested ${VM_MEMORY}MB exceeds recommended ${MAX_VM_MEMORY}MB"
    else
      interactive_prompt_memory
    fi
    if [ -n "$FLAG_CPUS" ]; then
      VM_CPUS="$FLAG_CPUS"
      [[ ! "$VM_CPUS" =~ ^[0-9]+$ ]] && {
        die invalid-argument "CPU count must be a number"
      }
      [ "$VM_CPUS" -lt 1 ] && {
        die invalid-argument "CPU count must be at least 1"
      }
      [ "$VM_CPUS" -gt "$MAX_VM_CPUS" ] && print_warning "Warning: Requested ${VM_CPUS} CPUs exceeds recommended ${MAX_VM_CPUS}"
    else
      interactive_prompt_cpus
    fi
    if [ -n "$FLAG_DISK_SIZE" ]; then
      VM_DISK_SIZE="$FLAG_DISK_SIZE"
      validate_disk_size "$VM_DISK_SIZE" || exit "$(error_status invalid-argument)"
    else
      interactive_prompt_disk
    fi
  fi

  print_success "VM resources configured: ${VM_MEMORY}MB RAM, ${VM_CPUS} CPUs, ${VM_DISK_SIZE} disk"
}

show_vm_summary() {
  if [ "$FORCE_MODE" = true ]; then
    print_info "Starting VM creation"
  else
    local rows=(
      "$(printf '%-11s%s' OS "$(image_label "${TEMPLATE_FILE##*/}")")"
      "$(printf '%-11s%s' Login "$VM_USERNAME, password$([ -n "$SSH_KEY" ] && echo " or SSH key")")"
      "$(printf '%-11s%s' Root "$([[ "$ENABLE_ROOT" =~ ^[Yy]$ ]] && echo "login on" || echo "login off")")"
      "$(printf '%-11s%s' Resources "$VM_CPUS vCPU, $VM_MEMORY MB RAM, $VM_DISK_SIZE disk")"
      "$(printf '%-11s%s' Network "${FLAG_STATIC_IP:-DHCP} on $NETWORK_NAME")"
    )
    [ -n "$ADDITIONAL_PACKAGES" ] && rows+=("$(printf '%-11s%s' Packages "${ADDITIONAL_PACKAGES//,/, }")")
    [ "$FLAG_NO_UPGRADE" = true ] && rows+=("$(printf '%-11s%s' Updates "not installed (--no-upgrade)")")
    if wants_tailscale; then
      rows+=("$(printf '%-11s%s' Tailscale "$([ -n "$TAILSCALE_AUTHKEY" ] && echo "joins with the auth key" || echo "connect by hand")")")
    fi
    ui_box "$VM_NAME" "${rows[@]}"
    echo ""
  fi
}

confirm_vm_creation() {
  [ "$FORCE_MODE" = true ] || confirm_action "Create it?" y || exit 130
}

prepare_vm_directory() {
  [ "$FORCE_MODE" = true ] && print_info "Creating VM files" || print_info "Starting VM creation process..."

  [ ! -d "$DATACENTER_BASE/vms" ] && {
    print_error "Directory $DATACENTER_BASE/vms does not exist"
    exit 1
  }
  [ ! -f "$TEMPLATE_FILE" ] && {
    print_error "Base template $TEMPLATE_FILE not found"
    exit 1
  }

  [ -d "$DATACENTER_BASE/vms/$VM_NAME" ] || VM_DIR_MADE=true
  # QEMU runs as its own user: it must traverse the folder, nobody else read it.
  if ! mkdir -p "$DATACENTER_BASE/vms/$VM_NAME/cloud-init" ||
    ! chmod 711 "$DATACENTER_BASE/vms/$VM_NAME" ||
    ! chmod 700 "$DATACENTER_BASE/vms/$VM_NAME/cloud-init"; then
    print_error "Failed to create cloud-init directory"
    exit 1
  fi
}

# shellcheck disable=SC2034
generate_cloud_init_userdata() {
  [ "$FORCE_MODE" = true ] && print_info "Generating password hash" || print_info "Generating secure password hash..."
  PASSWORD_HASH=$(generate_password_hash "$VM_PASSWORD")
  [ -z "$PASSWORD_HASH" ] && {
    print_error "Failed to generate password hash"
    exit 1
  }

  # Per-OS names. Only Ubuntu ships a real mysql-server; on Debian, Kali and
  # Arch an exact -k mysql-server installs MariaDB. default-mysql-server is
  # kept as named where it exists (Debian family: MariaDB, Ubuntu: MySQL).
  local mysql_package=mariadb-server mysql_service=mariadb
  case "$VM_OS" in
  ubuntu*) mysql_package=mysql-server mysql_service=mysql ;;
  archlinux) mysql_package=mariadb ;;
  esac
  local ssh_service=ssh sftp_server=/usr/lib/openssh/sftp-server
  local base_packages="openssh-server openssh-sftp-server nfs-common"
  local nginx_root=/var/www/html apache_root=/var/www/html web_owner=www-data:www-data apache_service=apache2
  local vim_package=vim
  if [ "$VM_OS" = archlinux ]; then
    ssh_service=sshd sftp_server=/usr/lib/ssh/sftp-server base_packages="openssh nfs-utils"
    nginx_root=/usr/share/nginx/html apache_root=/srv/http web_owner=http:http apache_service=httpd
  elif [[ "$VM_OS" == fedora* ]]; then
    ssh_service=sshd sftp_server=/usr/libexec/openssh/sftp-server base_packages="openssh-server nfs-utils"
    nginx_root=/usr/share/nginx/html web_owner=apache:apache apache_service=httpd vim_package=vim-enhanced
  fi
  base_packages="$base_packages htop curl wget net-tools rsync nano $vim_package tree unzip"
  local nfs_runcmd=""
  # A mount the host rejects would hold runcmd for minutes (nfs retry=): only VMs whose owner may use the share get it.
  if [ "$(caller_role)" != user ] || [ "$(user_limit "$(caller_user)" nfs)" = yes ]; then
    nfs_runcmd="  - echo \"${NETWORK_SUBNET:-10.10.10}.1:${DATACENTER_BASE}/nfs-share /mnt/shared nfs defaults,nofail,_netdev 0 0\" >> /etc/fstab
  - mount -a || true"
  fi
  case "$VM_OS" in debian*) base_packages="$base_packages unattended-upgrades" ;; esac

  # -k packages are installed one by one in runcmd, so one unavailable
  # package does not abort the install of the others (cloud-init installs
  # its packages list in a single apt-get/pacman call).
  EXTRA_PACKAGES=""
  TAILSCALE_REQUESTED=false
  MYSQL_REQUESTED=false
  APACHE_REQUESTED=false
  NGINX_REQUESTED=false
  DOCKER_REQUESTED=false
  if [ -n "$ADDITIONAL_PACKAGES" ]; then
    IFS=',' read -ra PACKAGES <<<"$ADDITIONAL_PACKAGES"
    for package in "${PACKAGES[@]}"; do
      package=$(trim_whitespace "$package")
      [ -z "$package" ] && continue
      if [[ "${package,,}" == "tailscale" ]]; then
        TAILSCALE_REQUESTED=true
        continue
      fi
      if [ "$package" = mysql-server ] || [ "$package" = default-mysql-server ] || [ "$package" = mariadb-server ] ||
        { [ "$package" = mariadb ] && [ "$VM_OS" = archlinux ]; }; then
        MYSQL_REQUESTED=true
        [[ "$package" == mariadb* ]] && mysql_service=mariadb
        if [ "$package" = mysql-server ] || [ "$VM_OS" = archlinux ] || [[ "$VM_OS" == fedora* ]]; then
          package=$mysql_package
        fi
      fi
      # Service setup only for these exact names, not for packages that
      # contain them (python3-docker, nginx-extras, libapache2-mod-php).
      case "$package" in
      apache2) APACHE_REQUESTED=true ;;
      nginx) NGINX_REQUESTED=true ;;
      docker | docker.io) DOCKER_REQUESTED=true ;;
      esac
      if [ "$VM_OS" = archlinux ] && [[ "$package" =~ ^apache2?$ ]]; then
        APACHE_REQUESTED=true
        package=apache
      fi
      [ "$VM_OS" = archlinux ] && [ "$package" = docker.io ] && package=docker
      # apt's docker package is wmdocker, an unrelated tray app.
      [[ "$VM_OS" =~ ^(debian|ubuntu|kali) ]] && [ "$package" = docker ] && package=docker.io
      if [[ "$VM_OS" == fedora* ]]; then
        case "$package" in
        apache2)
          APACHE_REQUESTED=true
          package=httpd
          ;;
        docker | docker.io) package=moby-engine ;;
        esac
      fi
      EXTRA_PACKAGES="${EXTRA_PACKAGES:+$EXTRA_PACKAGES }${package}"
    done
  fi
  EXTRA_PACKAGES_RUNCMD=""
  if [ -n "$EXTRA_PACKAGES" ]; then
    EXTRA_PACKAGES_RUNCMD=$(
      cat <<'PACKAGES_EOF'
  - |
    for pkg in __DCVM_PACKAGES__; do
      if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=300 "$pkg"
      elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "$pkg"
      else
        pacman -S --noconfirm --needed "$pkg"
      fi || echo "dcvm: failed to install package: $pkg" | tee -a /var/log/dcvm-packages.log
    done
PACKAGES_EOF
    )
    EXTRA_PACKAGES_RUNCMD="${EXTRA_PACKAGES_RUNCMD/__DCVM_PACKAGES__/$EXTRA_PACKAGES}"
  fi

  if [ "$VM_USERNAME" = "root" ]; then
    ENABLE_ROOT="y"
    ROOT_PASSWORD="$VM_PASSWORD"
  fi

  ROOT_LOGIN_SETTING="no"
  [[ "$ENABLE_ROOT" =~ ^[Yy]$ ]] && ROOT_LOGIN_SETTING="yes"

  # Username root configures the existing root account: no sudo/shell (and
  # no passwd, which cloud-init only applies when it creates the user); the
  # password hash is set by chpasswd below, the key goes to /root/.ssh.
  local vm_home="/home/$VM_USERNAME"
  [ "$VM_USERNAME" = "root" ] && vm_home="/root"

  # Passwords are set once, on first boot, and only as hashes: the user's
  # in users.passwd, root's in the chpasswd list. MySQL gets SQL-quoted
  # statements from a base64-encoded 0600 file. No password text reaches
  # the YAML or a guest shell command, so any character is taken literally.
  local root_hash="" mysql_sql=""
  if [[ "$ENABLE_ROOT" =~ ^[Yy]$ ]]; then
    root_hash=$(generate_password_hash "$ROOT_PASSWORD")
    [ -z "$root_hash" ] && {
      print_error "Failed to generate root password hash"
      exit 1
    }
  fi
  if [ "$MYSQL_REQUESTED" = true ]; then
    local sql_password=${VM_PASSWORD//\\/\\\\}
    sql_password=${sql_password//\'/\'\'}
    # MySQL has no "socket OR password" auth, so its root stays on auth_socket (sudo mysql).
    [ "$mysql_service" = mariadb ] &&
      mysql_sql="ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD('$sql_password');"
    if [ "$VM_USERNAME" != "root" ]; then
      mysql_sql+="${mysql_sql:+
}CREATE USER '$VM_USERNAME'@'localhost' IDENTIFIED BY '$sql_password';
GRANT ALL PRIVILEGES ON *.* TO '$VM_USERNAME'@'localhost' WITH GRANT OPTION;"
    fi
    mysql_sql+="${mysql_sql:+
}FLUSH PRIVILEGES;"
  fi

  cat >"$DATACENTER_BASE/vms/$VM_NAME/cloud-init/user-data" <<USERDATA_EOF
#cloud-config
hostname: $(yaml_quote "$VM_NAME")
users:
  - name: $(yaml_quote "$VM_USERNAME")$(if [ "$VM_USERNAME" != "root" ]; then echo "
    sudo: ['ALL=(ALL) NOPASSWD:ALL']
    shell: /bin/bash"; fi)
    lock_passwd: false$(if [ "$VM_USERNAME" != "root" ]; then echo "
    passwd: '$PASSWORD_HASH'"; fi)$(if [ -n "$SSH_KEY" ]; then echo "
    ssh_authorized_keys:
      - $(yaml_quote "$SSH_KEY")"; fi)

ssh_pwauth: true
disable_root: $([ "$ROOT_LOGIN_SETTING" = "yes" ] && echo "false" || echo "true")$(if [ "$ROOT_LOGIN_SETTING" = "yes" ]; then echo "
chpasswd:
  list: |
    root:$root_hash
  expire: False"; fi)
package_update: true
# Install the updates published since the base image was built.
package_upgrade: $([ "$FLAG_NO_UPGRADE" = true ] && echo false || echo true)
packages:
$(
    # shellcheck disable=SC2086 # one package per word
    printf '  - %s\n' $base_packages
  )
# netplan 1.2+ writes the networkd files at boot only from this unit, and Kali's preset disables it: later boots got no network.
bootcmd:
  - sh -c 'test -e /usr/lib/systemd/system/netplan-configure.service && ! systemctl -q is-enabled netplan-configure.service && systemctl enable netplan-configure.service || true'$(if [ "$VM_OS" = archlinux ]; then echo "
# The Arch image ships no pacman keyring; package_update runs after bootcmd. Retried until it works once.
  - sh -c 'test -e /var/lib/dcvm-pacman-keyring && exit 0; for i in 1 2 3 4 5 6; do pacman-key --init && pacman-key --populate archlinux && pacman -Sy --noconfirm archlinux-keyring && touch /var/lib/dcvm-pacman-keyring && exit 0; sleep 10; done; exit 1'"; fi)

write_files:
  - content: |
      Port 22
      Protocol 2
      PermitRootLogin $ROOT_LOGIN_SETTING
      PasswordAuthentication yes
      PubkeyAuthentication yes
      AuthorizedKeysFile .ssh/authorized_keys
      UsePAM yes
      ChallengeResponseAuthentication no
      Subsystem sftp $sftp_server
      ClientAliveInterval 300
      ClientAliveCountMax 2
      MaxAuthTries 6
      SyslogFacility AUTH
      LogLevel INFO
    path: /etc/ssh/sshd_config
    owner: root:root
    permissions: '0644'
  - content: |
      VM_NAME="$VM_NAME"
      VM_USERNAME="$VM_USERNAME"
      VM_MEMORY="${VM_MEMORY}MB"
      VM_CPUS="$VM_CPUS"
      VM_DISK="$VM_DISK_SIZE"
      ROOT_ACCESS="$ROOT_LOGIN_SETTING"
      SSH_KEY_AUTH="enabled"
      CREATED="$(date)"
    path: /etc/vm-info
    owner: root:root
    permissions: '0644'$(if [ "$VM_OS" = debian11 ]; then echo "
  - content: |
      deb http://archive.debian.org/debian bullseye main
      deb http://archive.debian.org/debian bullseye-updates main
      deb http://archive.debian.org/debian-security bullseye-security main
    path: /etc/apt/sources.list
    owner: root:root
    permissions: '0644'"; fi)$(if [ -n "$mysql_sql" ]; then
    echo "
  - encoding: b64
    content: $(printf '%s\n' "$mysql_sql" | base64 | tr -d '\n')
    path: /root/dcvm-mysql-init.sql
    owner: root:root
    permissions: '0600'"
  fi)

runcmd:
  - systemctl enable $ssh_service
  - systemctl restart $ssh_service
  - systemctl status $ssh_service --no-pager
  - mkdir -p /mnt/shared
  - chown $VM_USERNAME:$VM_USERNAME /mnt/shared
$nfs_runcmd
  - mkdir -p $vm_home/Documents $vm_home/Downloads $vm_home/Scripts
  - chown -R $VM_USERNAME:$VM_USERNAME $vm_home
$(if [ -n "$EXTRA_PACKAGES_RUNCMD" ]; then echo "$EXTRA_PACKAGES_RUNCMD"; fi)
$(if [ "$NGINX_REQUESTED" = true ]; then
    cat <<NGINX_EOF
  - systemctl enable nginx
  - systemctl start nginx
  - 'echo "<h1>Welcome to $VM_NAME</h1><p>Nginx server running!</p><p>User: $VM_USERNAME</p>" > $nginx_root/index.html'
  - chown $web_owner $nginx_root/index.html
NGINX_EOF
  fi)
$(if [ "$APACHE_REQUESTED" = true ]; then
    cat <<APACHE_EOF
  - systemctl enable $apache_service
  - systemctl start $apache_service
  - 'echo "<h1>Welcome to $VM_NAME</h1><p>Apache server running!</p><p>User: $VM_USERNAME</p>" > $apache_root/index.html'
  - chown $web_owner $apache_root/index.html
APACHE_EOF
  fi)
$(if [ "$MYSQL_REQUESTED" = true ]; then
    [ "$VM_OS" = archlinux ] && echo "  - mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql"
    cat <<MYSQL_EOF
  - systemctl enable $mysql_service
  - systemctl start $mysql_service
  - '$mysql_service < /root/dcvm-mysql-init.sql || echo "dcvm: database user setup failed, see /var/log/cloud-init-output.log" | tee -a /var/log/dcvm-packages.log; rm -f /root/dcvm-mysql-init.sql'
MYSQL_EOF
  fi)
$(if [ "$DOCKER_REQUESTED" = true ]; then
    cat <<DOCKER_EOF
  - systemctl enable docker
  - systemctl start docker
  - usermod -aG docker $VM_USERNAME
DOCKER_EOF
  fi)
$(if [ "$TAILSCALE_REQUESTED" = true ]; then
    if [[ "$VM_OS" == "archlinux" ]]; then
      cat <<'TAILSCALE_ARCH_EOF'
  - |
    for i in $(seq 1 10); do
      pacman -Sy --noconfirm tailscale && break
      echo "Pacman failed, retrying in 10s..."
      sleep 10
    done
TAILSCALE_ARCH_EOF
    else
      cat <<'TAILSCALE_APT_EOF'
  - |
    # Install tailscale using the official installer with retries for apt locks
    for i in $(seq 1 30); do
      curl -fsSL --connect-timeout 10 https://tailscale.com/install.sh | sh
      if command -v tailscale >/dev/null 2>&1; then
        echo "Tailscale installed successfully."
        break
      fi
      echo "Tailscale installation failed (likely apt lock). Retrying in 15s... ($i/30)"
      sleep 15
    done
TAILSCALE_APT_EOF
    fi
    cat <<'TAILSCALE_EOF'
  - systemctl enable tailscaled
  - systemctl start tailscaled
  - sleep 3
TAILSCALE_EOF
    if [ -n "$TAILSCALE_AUTHKEY" ]; then
      echo "  - tailscale up --authkey=$TAILSCALE_AUTHKEY"
    fi
  fi)
  - echo "VM $VM_NAME setup completed successfully" >> /var/log/cloud-init-final.log
  - 'echo "User: $VM_USERNAME configured" >> /var/log/cloud-init-final.log'
  - echo "SSH/SCP/SFTP ready for connections" >> /var/log/cloud-init-final.log
  - wall "VM $VM_NAME is ready! Login as $VM_USERNAME"
  # cloud-init's copies of this file hold the password hashes and keys; the VM user has sudo.
  - rm -f /var/lib/cloud/instance/user-data.txt* /var/lib/cloud/instance/cloud-config.txt /var/lib/cloud/instance/obj.pkl /var/lib/cloud/instance/scripts/runcmd
  # Last: the SSH banner's marker tells dcvm wait that every item above has run; sshd -t keeps a refused line from costing SSH.
  - |
    grep -q '^VersionAddendum' /etc/ssh/sshd_config || { echo 'VersionAddendum dcvm-setup-done' >>/etc/ssh/sshd_config; sshd -t && systemctl restart $ssh_service || sed -i '/^VersionAddendum dcvm-setup-done$/d' /etc/ssh/sshd_config; }

final_message: |
  VM $VM_NAME setup completed!
  Username: $VM_USERNAME
  SSH ready for connections.
USERDATA_EOF

  [ ! -f "$DATACENTER_BASE/vms/$VM_NAME/cloud-init/user-data" ] && {
    print_error "Failed to create cloud-init user-data file"
    exit 1
  }
}

generate_cloud_init_metadata() {
  cat >"$DATACENTER_BASE/vms/$VM_NAME/cloud-init/meta-data" <<METADATA_EOF
instance-id: $VM_NAME-$(date +%s)
local-hostname: $(yaml_quote "$VM_NAME")
METADATA_EOF
}

generate_cloud_init_network() {
  local network_config="$DATACENTER_BASE/vms/$VM_NAME/cloud-init/network-config"
  # Without netplan cloud-init ignores match.name and names the NIC after its key; a MAC always matches.
  VM_MAC=$(od -An -N3 -tx1 /dev/urandom | awk '{ print "52:54:00:" $1 ":" $2 ":" $3 }')
  if [ -n "$FLAG_STATIC_IP" ]; then
    if [ "$VM_OS" = "archlinux" ]; then
      cat >"$network_config" <<NETWORK_EOF
version: 2
ethernets:
  enp1s0:
    dhcp4: false
    addresses:
      - ${FLAG_STATIC_IP}/24
    gateway4: ${NETWORK_SUBNET}.1
    nameservers:
      addresses: [8.8.8.8, 8.8.4.4]
NETWORK_EOF
    else
      cat >"$network_config" <<NETWORK_EOF
version: 2
ethernets:
  enp1s0:
    match:
      macaddress: "$VM_MAC"
    set-name: enp1s0
    dhcp4: false
    addresses:
      - ${FLAG_STATIC_IP}/24
    gateway4: ${NETWORK_SUBNET}.1
    nameservers:
      addresses: [8.8.8.8, 8.8.4.4]
NETWORK_EOF
    fi
  else
    if [ "$VM_OS" = "archlinux" ]; then
      cat >"$network_config" <<'NETWORK_EOF'
version: 2
ethernets:
  enp1s0:
    dhcp4: true
    dhcp-identifier: mac
    nameservers:
      addresses: [8.8.8.8, 8.8.4.4]
NETWORK_EOF
    else
      cat >"$network_config" <<NETWORK_EOF
version: 2
ethernets:
  enp1s0:
    match:
      macaddress: "$VM_MAC"
    set-name: enp1s0
    dhcp4: true
    dhcp-identifier: mac
    nameservers:
      addresses: [8.8.8.8, 8.8.4.4]
NETWORK_EOF
    fi
  fi
}

create_cloud_init_iso() {
  [ "$FORCE_MODE" = true ] && print_info "Creating cloud-init config" || print_info "Creating cloud-init configuration..."
  cd "$DATACENTER_BASE/vms/$VM_NAME"
  local tool=genisoimage
  command -v mkisofs >/dev/null 2>&1 && tool=mkisofs
  # It holds password hashes and keys: other users may open files in the 711 folder by name.
  (umask 077 && "$tool" -output cloud-init.iso -volid cidata -joliet -rock cloud-init/) >/dev/null 2>&1 || {
    print_error "Failed to create cloud-init ISO"
    exit 1
  }
  chmod 600 cloud-init.iso cloud-init/*
}

# The seed holds password hashes and keys and the VM user has sudo, so once cloud-init has read it the
# CD-ROM gets one without user-data. It stays attached with the same instance-id: cloud-init neither
# disables itself nor runs again as a new instance, and fix-lock keeps the CD-ROM as it is.
scrub_cloud_init_seed() {
  local dir="$DATACENTER_BASE/vms/$VM_NAME" tool=genisoimage seed dev rc
  command -v mkisofs >/dev/null 2>&1 && tool=mkisofs
  seed=$(mktemp -d) || return 1
  cp "$dir/cloud-init/meta-data" "$dir/cloud-init/network-config" "$seed/" && echo '#cloud-config' >"$seed/user-data" &&
    (umask 077 && "$tool" -output "$dir/cloud-init.iso.new" -volid cidata -joliet -rock "$seed/") >/dev/null 2>&1 &&
    mv -f "$dir/cloud-init.iso.new" "$dir/cloud-init.iso"
  rc=$?
  rm -rf "$seed" "$dir/cloud-init.iso.new"
  [ "$rc" -eq 0 ] || return 1
  dev=$(virsh domblklist "$VM_NAME" --details 2>/dev/null | awk '$2 == "cdrom" { print $3; exit }')
  run_detached swap_cloud_init_seed "$VM_NAME" "$dev" "$dir/cloud-init.iso" "$(virsh domuuid "$VM_NAME" 2>/dev/null)"
}

create_vm_disk() {
  [ "$FORCE_MODE" = true ] && print_info "Creating VM disk ($VM_DISK_SIZE)" || print_info "Creating VM disk ($VM_DISK_SIZE)..."
  local disk_error base
  hold_builds
  base=$(current_build "$(basename "$TEMPLATE_FILE")") || base="$TEMPLATE_FILE"
  DISK_MADE=true
  disk_error=$(umask 077 && qemu-img create -f qcow2 -F qcow2 -b "$base" "${VM_NAME}-disk.qcow2" "$VM_DISK_SIZE" 2>&1)
  if [ $? -ne 0 ]; then
    print_error "Failed to create VM disk"
    echo "  Error: $disk_error"
    echo "  Template: $TEMPLATE_FILE"
    [ ! -f "$TEMPLATE_FILE" ] && echo "  Template file does not exist!"
    exit 1
  fi
}

install_vm() {
  [ "$FORCE_MODE" = true ] && print_info "Installing VM (${VM_MEMORY}MB, ${VM_CPUS} CPUs)" || print_info "Installing VM with $VM_MEMORY MB RAM and $VM_CPUS CPUs..."
  local virt_error
  local GRAPHICS="none"
  if [ -n "${FLAG_GRAPHICS:-}" ]; then
    GRAPHICS="$FLAG_GRAPHICS"
  elif os_requires_vnc "$VM_OS"; then
    GRAPHICS="vnc,listen=127.0.0.1"
  fi
  [ "$(caller_role)" != root ] && [ "$GRAPHICS" != none ] && GRAPHICS="${GRAPHICS%%,*},listen=127.0.0.1"
  VM_GRAPHICS_USED=$GRAPHICS
  # Undo removes this UUID, never whichever domain holds the name by then.
  VM_UUID=$(cat /proc/sys/kernel/random/uuid) || exit 1
  if ! define_vm_filters; then
    print_error "Could not define dcvm's network filters: is libvirt's nwfilter driver installed? (dcvm doctor)"
    exit 1
  fi
  local vi=(virt-install
    --name "$VM_NAME"
    --metadata "uuid=$VM_UUID"
    --virt-type kvm
    --memory "$VM_MEMORY"
    --vcpus "$VM_CPUS"
    --boot "$([ "$FLAG_UEFI" = true ] && echo uefi,)hd,menu=on"
    --disk "path=$DATACENTER_BASE/vms/$VM_NAME/${VM_NAME}-disk.qcow2,device=disk"
    --disk "path=$DATACENTER_BASE/vms/$VM_NAME/cloud-init.iso,device=cdrom,format=raw"
    --graphics "$GRAPHICS"
    --os-variant "$(known_os_variant "$OS_VARIANT")"
    --network "network=$NETWORK_NAME${VM_MAC:+,mac=$VM_MAC},filterref=dcvm-new,target.dev=$(nic_taps "$VM_UUID" <<<"- -" | cut -d" " -f1)"
    --console pty,target_type=serial
    --import
    --noautoconsole)
  local rc=0
  VNC_PW=""
  if [ "$GRAPHICS" != none ]; then
    VNC_PW=$(vnc_password)
    virt_error=$(virt_install_with_vnc_password "$VNC_PW" "${vi[@]}" 2>&1) || rc=$?
  else
    virt_error=$("${vi[@]}" 2>&1) || rc=$?
  fi

  if [ "$rc" -ne 0 ]; then
    print_error "Failed to create VM"
    "$SCRIPT_DIR/../utils/doctor.sh" --quiet --fast --only host,network,storage || true
    echo ""
    echo "  virt-install error:"
    echo "$virt_error" | sed 's/^/    /'
    echo ""
    echo "  Troubleshooting:"
    echo "    - Check if network '$NETWORK_NAME' is active: virsh net-list"
    echo "    - Check if OS variant '$OS_VARIANT' is valid: osinfo-query os | grep $OS_VARIANT"
    echo "    - Check disk permissions and space"
    exit 1
  fi

  VM_AUTOSTART_OK=true
  virsh autostart "$VM_NAME" >/dev/null 2>&1 || VM_AUTOSTART_OK=false
}

# Undo a create stopped half way (an error, Ctrl-C): only what this run made goes.
undo_create() {
  [ $? -ne 0 ] && [ "${CREATING:-false}" = true ] || return
  if [ -n "${VM_UUID:-}" ]; then
    virsh destroy "$VM_UUID" >/dev/null 2>&1
    if virsh undefine "$VM_UUID" --nvram >/dev/null 2>&1 || virsh undefine "$VM_UUID" >/dev/null 2>&1; then
      audit_vm_end "$VM_NAME" create-failed
    fi
  fi
  # A domain of that name now is not ours: its files stay.
  check_vm_exists "$VM_NAME" && return
  # This run's domain is gone: its record and its MAC in the network sets go too.
  if [ -n "${VM_UUID:-}" ]; then
    registry_remove "$VM_NAME"
    refresh_vm_filters >/dev/null 2>&1 || :
  fi
  if [ "${VM_DIR_MADE:-false}" = true ]; then
    rm -rf "${DATACENTER_BASE:?}/vms/$VM_NAME"
  elif [ "${DISK_MADE:-false}" = true ]; then
    rm -f "$DATACENTER_BASE/vms/$VM_NAME/${VM_NAME}-disk.qcow2"
  fi
}

show_create_plan() {
  local detail
  ui_title "Creating $VM_NAME" "$(image_label "${TEMPLATE_FILE##*/}") ${SYM_DOT} ${VM_CPUS} vCPU ${SYM_DOT} ${VM_MEMORY} MB ${SYM_DOT} ${VM_DISK_SIZE} disk"
  [ "$FORCE_MODE" = true ] || return 0
  ui_step ok "Image" "$(basename "$TEMPLATE_FILE")$([ "${TEMPLATE_DOWNLOADED:-}" = true ] && echo " (downloaded)")"
  detail="$VM_USERNAME with password"
  [ -n "$SSH_KEY" ] && detail+=" and SSH key$([ "${SSH_KEY_CREATED:-}" = true ] && echo " (new ~/.ssh/id_rsa)")"
  ui_step ok "User" "$detail"
  if [ "$VM_USERNAME" = root ]; then
    ui_step warn "Root login" "on (username root)"
  elif [[ "$ENABLE_ROOT" =~ ^[Yy]$ ]]; then
    ui_step warn "Root login" "on, $([ "$ROOT_PASSWORD" = "$VM_PASSWORD" ] && echo "same password" || echo "own password") (--disable-root turns it off)"
  else
    ui_step ok "Root login" "off"
  fi
  if [ -n "$FLAG_STATIC_IP" ]; then
    ui_step ok "Network" "$FLAG_STATIC_IP (static) on $NETWORK_NAME"
  else
    ui_step ok "Network" "DHCP on $NETWORK_NAME"
  fi
  if [ -n "$ADDITIONAL_PACKAGES" ]; then
    ui_step ok "Packages" "${ADDITIONAL_PACKAGES//,/, } (installed on first boot)"
  fi
}

show_post_creation_info() {
  local login="log in" rows=()
  [ -n "$SSH_KEY" ] && login="log in with the host's SSH key"
  if [ -n "$FLAG_STATIC_IP" ]; then
    rows+=("$(printf '%-11s%s' Address "$FLAG_STATIC_IP (static)")")
  else
    rows+=("$(printf '%-11s%s' Address "DHCP, shown by dcvm status")")
  fi
  rows+=("$(printf '%-11s%s' Login "$VM_USERNAME, password$([ -n "$SSH_KEY" ] && echo " or SSH key")")")
  rows+=("$(printf '%-11s%s' Resources "$VM_CPUS vCPU, $VM_MEMORY MB RAM, $VM_DISK_SIZE disk")")
  rows+=("$(printf '%-11s%s' "First boot" "about a minute (cloud-init)")")
  [ -n "$ADDITIONAL_PACKAGES" ] && rows+=("$(printf '%-11s%s' Installs "${ADDITIONAL_PACKAGES//,/, }")")
  ui_box "$VM_NAME is booting" "${rows[@]}"
  if [ -n "$FLAG_STATIC_IP" ]; then
    ui_next "ssh $VM_USERNAME@$FLAG_STATIC_IP" "$login" \
      "dcvm console $VM_NAME" "watch the first boot" \
      "dcvm network ports setup" "reach it from other machines"
  else
    ui_next "dcvm status" "shows its IP once it has booted" \
      "ssh $VM_USERNAME@<ip>" "$login" \
      "dcvm console $VM_NAME" "watch the first boot" \
      "dcvm network ports setup" "reach it from other machines"
  fi
  if wants_tailscale; then
    if [ -n "$TAILSCALE_AUTHKEY" ]; then
      echo -e "  Tailscale joins your tailnet after first boot; check with ${CYAN}tailscale status${NC} inside the VM."
    else
      echo -e "  Tailscale is installed; connect with ${CYAN}sudo tailscale up${NC} inside the VM."
    fi
    echo ""
  fi
}

show_post_creation_info_verbose() {
  cat <<EOF
==================================================
 VM $VM_NAME created successfully!
==================================================

Connection Methods:
   Console: virsh console $VM_NAME
   SSH: ssh $VM_USERNAME@<vm_ip>
   SCP: scp file $VM_USERNAME@<vm_ip>:/path/
   SFTP: sftp $VM_USERNAME@<vm_ip>

Quick Commands:
   Check status: dcvm status
   Get IP: dcvm network
   Setup ports: dcvm network ports setup
   Delete VM: dcvm delete $VM_NAME

Wait 2-3 minutes for cloud-init to complete setup
   Monitor: virsh console $VM_NAME
   Check logs: tail -f /var/log/cloud-init-output.log (inside VM)
EOF

  if wants_tailscale; then
    echo ""
    if [ -n "$TAILSCALE_AUTHKEY" ]; then
      print_success "Tailscale VPN will auto-connect after cloud-init completes"
      echo "   Check status: tailscale status (inside VM)"
      echo "   Get Tailscale IP: tailscale ip (inside VM)"
    else
      print_info "Tailscale VPN installed - manual connection required"
      echo "   Connect: sudo tailscale up (inside VM)"
      echo "   With auth key: sudo tailscale up --authkey=tskey-auth-xxx (inside VM)"
    fi
  fi
}

report_vm() {
  local vm_ip="" ready=null state
  if [ "$FLAG_WAIT" = true ]; then
    if vm_ip=$(wait_for_vm "$VM_NAME" 600); then
      ready=true
      ui_step ok "Ready" "SSH answers on $vm_ip"
    else
      ready=false WAIT_FAILED=true
      if [ -e "${DCVM_CANCEL_FILE:-}" ]; then
        ui_step warn "Ready" "Stopped waiting: the command was cancelled; the VM exists (dcvm info $VM_NAME)"
      elif state=$(get_vm_state "$VM_NAME") && { [ "$state" = "shut off" ] || [ "$state" = crashed ]; }; then
        ui_step warn "Ready" "$VM_NAME is $state, so SSH cannot answer; start it with dcvm start $VM_NAME"
      else
        ui_step warn "Ready" "SSH did not answer within 10 minutes; the VM exists (dcvm info $VM_NAME)"
      fi
    fi
  fi
  if [ "$FLAG_JSON" = true ]; then
    [ -n "$vm_ip" ] || vm_ip=$(get_vm_ip "$VM_NAME")
    valid_vm_ip "$vm_ip" || vm_ip=""
    printf '{"api":%s,"name":"%s","state":"%s","ip":%s,"user":"%s","expires":%s,"egress":%s,"ready":%s,"display_password":%s,"created":%s}\n' "$DCVM_API" "$VM_NAME" "$(get_vm_state "$VM_NAME")" \
      "$([ -n "$vm_ip" ] && echo "\"$vm_ip\"" || echo null)" "$VM_USERNAME" "$(registry_get "$VM_NAME" expires | grep . || echo null)" "$(json_str "$(vm_egress_policy "$VM_NAME")")" "$ready" \
      "$([ -n "$VNC_PW" ] && echo "\"$VNC_PW\"" || echo null)" "$1" >&3
  elif [ "$1" = false ]; then
    return 0
  elif [ "${DCVM_VERBOSE:-0}" = 1 ]; then show_post_creation_info_verbose; else show_post_creation_info; fi
}

main() {
  if [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
    show_usage
    exit 0
  fi
  if [ $# -lt 1 ]; then
    show_usage >&2
    exit "$(error_status invalid-argument)"
  fi
  load_dcvm_config

  [ -f /etc/dcvm-install.conf ] && source /etc/dcvm-install.conf || {
    print_error "/etc/dcvm-install.conf is not found!"
    exit 1
  }

  DATACENTER_BASE="${DATACENTER_BASE:-/srv/datacenter}"
  NETWORK_NAME="${NETWORK_NAME:-datacenter-net}"
  BRIDGE_NAME="${BRIDGE_NAME:-virbr-dc}"

  parse_arguments "$@"
  read_dcvm_secrets
  # For an ISO create the client sends no environment secrets, so one here was typed with -p.
  [ -n "${DCVM_SECRET_PASSWORD:-}" ] && FLAG_PASSWORD="$DCVM_SECRET_PASSWORD" PASSWORD_GIVEN=true
  [ -z "$FLAG_PASSWORD" ] && [ "$(caller_role)" = root ] && FLAG_PASSWORD="${DCVM_PASSWORD:-}"
  # Root runs without the client, which reads these for everyone else and skips them for an ISO.
  if [ "$(caller_role)" = root ] && ! is_iso_choice "${FLAG_OS:-}"; then
    [ -n "$FLAG_ROOT_PASSWORD" ] || [ -z "${DCVM_ROOT_PASSWORD:-}" ] || FLAG_ROOT_PASSWORD="$DCVM_ROOT_PASSWORD" FLAG_ENABLE_ROOT=y
    [ -n "$FLAG_TAILSCALE_AUTHKEY" ] || FLAG_TAILSCALE_AUTHKEY="${DCVM_TAILSCALE_AUTHKEY:-}"
  fi
  if [ -n "${DCVM_SECRET_ROOT_PASSWORD:-}" ]; then
    FLAG_ROOT_PASSWORD="$DCVM_SECRET_ROOT_PASSWORD"
    FLAG_ENABLE_ROOT=y
  fi
  [ -n "${DCVM_SECRET_TAILSCALE_AUTHKEY:-}" ] && FLAG_TAILSCALE_AUTHKEY="$DCVM_SECRET_TAILSCALE_AUTHKEY"
  if [ -n "$FLAG_TTL" ] && ! TTL_SECONDS=$(ttl_seconds "$FLAG_TTL"); then
    die invalid-argument "--ttl must look like 90m, 2h or 3d (at most 3650d)"
  fi
  # Not in FLAG_TTL: the spec records only what the caller typed, so a changed default_ttl never makes a retry differ.
  [ -n "$FLAG_TTL" ] || [ "$(caller_role)" != user ] || [ -z "${DCVM_DEFAULT_TTL:-}" ] || TTL_SECONDS=$(ttl_seconds "$DCVM_DEFAULT_TTL") || TTL_SECONDS=""
  if [ -n "$FLAG_EGRESS" ] && ! FLAG_EGRESS=$(egress_normalize "$FLAG_EGRESS" 2>/dev/null); then
    die invalid-argument "--egress must be open, none, or IPv4 addresses or CIDRs separated by commas (at most 32, no /0, no host bits)"
  fi
  # Without --egress a user's VM gets the limits.conf egress the service passes.
  EGRESS=${FLAG_EGRESS:-open}
  [ -n "$FLAG_EGRESS" ] || [ "$(caller_role)" != user ] || EGRESS=$(egress_normalize "${DCVM_EGRESS_CAP:-open}" 2>/dev/null) || EGRESS=none
  # Tailscale reaches its coordination server and peers across the internet; a limited VM would never join.
  if [ -n "$FLAG_TAILSCALE_AUTHKEY" ] && [ "$EGRESS" != open ]; then
    die invalid-argument "--tailscale-authkey needs a VM whose egress is open (its egress is $EGRESS)"
  fi
  if [ "${DCVM_ORIGIN:-terminal}" = agent ] && [ ! -t 0 ] && [ "$FORCE_MODE" != true ]; then
    FORCE_MODE=true
    if [ -z "$FLAG_PASSWORD" ] && [[ "$FLAG_OS" != *.iso && "$FLAG_OS" != *.ISO ]]; then
      die invalid-argument "No terminal to ask on: pass -p <password> or set DCVM_PASSWORD (and -f for defaults)"
    fi
  fi
  if [ "$FLAG_JSON" = true ]; then
    exec 3>&1 1>&2
  fi

  if [ -z "$VM_NAME" ]; then
    die invalid-argument "VM name required. Usage: dcvm create <vm_name> [options]"
  fi

  if ! validate_vm_name_list "$VM_NAME"; then
    exit "$(error_status invalid-argument)"
  fi

  if [ -n "$ADDITIONAL_PACKAGES" ] && ! validate_package_list "$ADDITIONAL_PACKAGES"; then
    exit "$(error_status invalid-argument)"
  fi
  if web_servers_clash; then
    die invalid-argument "-k nginx and apache2 both need port 80; choose one of them"
  fi

  IFS=',' read -ra VM_NAMES <<<"$VM_NAME"
  BASE_STATIC_IP="$FLAG_STATIC_IP"
  [ -z "$BASE_STATIC_IP" ] || validate_ip_in_subnet "$BASE_STATIC_IP" >&2 || exit "$(error_status invalid-argument)"

  if is_iso_choice "$FLAG_OS"; then
    VM_NAME=$(trim_whitespace "${VM_NAMES[0]}") VM_OS_CHOICE=$FLAG_OS
    select_os
  fi

  # Specs before any VM is made: setting up one changes flags (setup_tailscale adds a package).
  SPECS=()
  for i in "${!VM_NAMES[@]}"; do
    vm=$(trim_whitespace "${VM_NAMES[$i]}")
    [ -z "$vm" ] && continue
    [ "$FORCE_MODE" = true ] && SPECS[i]=$(create_spec "$i")
    if check_vm_exists "$vm" && [ "$(registry_get "$vm" state)" != creating ]; then
      same_vm_or_die "$vm" "${SPECS[i]:-}" "$(create_secrets)"
    fi
  done

  check_dependencies
  get_host_info

  if [ ${#VM_NAMES[@]} -gt 1 ] && [ "$FORCE_MODE" != true ]; then
    die invalid-argument "Multiple VMs require force mode (-f) with password (-p), e.g. dcvm create vm1,vm2,vm3 -f -p mypassword"
  fi

  for i in "${!VM_NAMES[@]}"; do
    VM_NAME=$(trim_whitespace "${VM_NAMES[$i]}")
    [ -z "$VM_NAME" ] && continue
    if ! validate_vm_name "$VM_NAME"; then
      exit "$(error_status invalid-argument)"
    fi
    lock_vm_name "$VM_NAME" || exit
    if check_vm_exists "$VM_NAME"; then
      same_vm_or_die "$VM_NAME" "${SPECS[i]:-}" "$(create_secrets)"
      VM_USERNAME=$(registry_get "$VM_NAME" user) VNC_PW=$(vnc_password_of "$VM_NAME")
      ui_done ok "$VM_NAME already exists" "made earlier with the same options; nothing was changed"
      report_vm false
      EXISTED=$((${EXISTED:-0} + 1))
      continue
    fi
    # qemu-img create would truncate a disk left in the folder.
    if [ -e "$DATACENTER_BASE/vms/$VM_NAME/${VM_NAME}-disk.qcow2" ]; then
      print_error "$DATACENTER_BASE/vms/$VM_NAME already has a disk; remove it or pick another name"
      exit 1
    fi
    if [ -n "$BASE_STATIC_IP" ]; then
      if computed_ip=$(compute_incremental_ip "$BASE_STATIC_IP" "$i" "${#VM_NAMES[@]}"); then
        FLAG_STATIC_IP="$computed_ip"
      else
        print_error "Failed to compute static IP for $VM_NAME from base $BASE_STATIC_IP"
        exit 1
      fi
    fi

    [ "$FORCE_MODE" = true ] && ui_quiet
    if [ "$FORCE_MODE" != true ]; then
      ui_title "New VM: $VM_NAME" "answer each question, or press Enter for the default"
      ui_kv "Host" "$HOST_CPU_MODEL, $HOST_CPUS CPUs, $((HOST_MEMORY_MB / 1024)) GB RAM" \
        "Per VM" "up to ${MAX_VM_CPUS} vCPUs and ${MAX_VM_MEMORY} MB suggested"
    fi
    [ -n "$FLAG_OS" ] && VM_OS_CHOICE="$FLAG_OS" || VM_OS_CHOICE="${VM_OS_CHOICE:-$DEFAULT_OS}"
    select_os
    [ "$FORCE_MODE" = true ] && print_success "Operating system set to: $VM_OS"
    setup_user_account
    setup_root_access
    setup_ssh_key
    setup_static_ip
    setup_tailscale
    setup_vm_resources
    within_quota "$VM_CPUS" "${VM_MEMORY%MB}" "$(size_gb "$VM_DISK_SIZE")" "$VM_NAME" || exit
    show_vm_summary
    confirm_vm_creation
    ui_quiet
    show_create_plan
    CREATING=true VM_DIR_MADE=false DISK_MADE=false VM_UUID=""
    trap undo_create EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    prepare_vm_directory
    generate_cloud_init_userdata
    generate_cloud_init_metadata
    generate_cloud_init_network
    create_cloud_init_iso
    ui_step ok "cloud-init" "seed with user-data, meta-data and network-config"
    create_vm_disk
    ui_step ok "Disk" "$VM_DISK_SIZE copy-on-write overlay on the image"
    install_vm
    scrub_cloud_init_seed || print_warning "Could not replace $VM_NAME's cloud-init seed: the VM user can read its password hashes and keys"
    [ -n "$FLAG_STATIC_IP" ] && save_static_ip "$VM_NAME" "$FLAG_STATIC_IP"
    [ -n "${VNC_PW:-}" ] && ui_step ok "Display" "password $VNC_PW (dcvm network vnc status $VM_NAME shows it again)"
    register_vm "$VM_NAME" "user=$VM_USERNAME" "cpus=$VM_CPUS" "memory_mb=${VM_MEMORY%MB}" \
      "disk_gb=$(size_gb "$VM_DISK_SIZE")" "expires=${TTL_SECONDS:+$(($(date +%s) + TTL_SECONDS))}" \
      "shared=$([ "$FLAG_SHARED" = true ] && echo 1 || echo 0)" "spec=${SPECS[i]:-}" \
      "spec_secret=$([ -z "${SPECS[i]:-}" ] || generate_password_hash "$(create_secrets)")"
    registry_set "$VM_NAME" "setup_marker=1"
    registry_set "$VM_NAME" "egress=$EGRESS"
    refresh_vm_filters "$VM_NAME" || print_warning "Could not give $VM_NAME its network filter: its network is limited until an admin runs dcvm doctor --fix"
    CREATING=false
    if [ "${VM_AUTOSTART_OK:-true}" = true ]; then
      ui_step ok "VM" "defined and started, starts with the host"
    else
      ui_step warn "VM" "defined and started, but autostart could not be set"
    fi
    report_vm true
  done

  if [ ${#VM_NAMES[@]} -gt 1 ] && [ "${EXISTED:-0}" -gt 0 ]; then
    echo -e "${GREEN}${SYM_OK}${NC} $(plural $((${#VM_NAMES[@]} - EXISTED)) VM) created, $EXISTED already existed"
  elif [ ${#VM_NAMES[@]} -gt 1 ]; then
    echo -e "${GREEN}${SYM_OK}${NC} All ${#VM_NAMES[@]} VMs created"
  fi
  [ "${WAIT_FAILED:-false}" = false ]
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
