#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

VM_NAME=""
ISO_PATH=""
MEMORY=""
CPUS=""
DISK_SIZE=""
OS_VARIANT=""
GRAPHICS=""
BOOT_ORDER=""
STATIC_IP=""
COPY_ISO=""
FORCE_MODE=false
LOGIN_USER=""
UEFI=false
JSON=false
WAIT=false
SHARED=false
EGRESS_FLAG=""

show_usage() {
  ui_help <<EOF
dcvm create-iso - a VM that boots an installer ISO

Usage: dcvm create <name> -o <file.iso> [options]
       dcvm create-iso <name> --iso <file.iso> [options]

Options:
  --iso <path>                 Installer ISO (asked if missing)
  -m, --memory <MB>            Memory (asked if missing)
  -c, --cpus <N>               vCPUs (asked if missing)
  -d, --disk <SIZE>            Disk size, e.g. 20G (asked if missing)
  --os-variant <name>          libosinfo variant, e.g. debian12 (default: detected, else generic)
  --graphics <vnc|spice|none>  Display (default vnc, on 127.0.0.1)
  --boot <order>               hd,cdrom (default), cdrom,hd, cdrom or hd
  --uefi                       UEFI firmware instead of BIOS
  --ip <address>               Static IP you set in the installer
  --shared                     Other users' VMs may connect to it (dcvm share/unshare)
  -u, --username <name>        Login user the installed OS has, for dcvm ssh/exec/cp
  --copy-iso                   Copy the ISO next to the VM's disk (root only; a user's ISO is always copied)
  --ttl <90m|2h|3d>            Delete the VM after this long
  --egress <open|none|CIDRs>   Where it may connect past this host: anywhere (default), nowhere, or these IPv4 networks
  --wait                       Return once SSH answers (up to 30 minutes)
  --json                       Print the result as JSON on stdout
  -f, --force                  No questions: 2048 MB, 2 vCPUs, 20G disk unless given
  -h, --help                   Show this help

The VM boots its disk first and the ISO while the disk is empty, so an
installer's reboot lands in the installed OS and the VM keeps running. You
install the OS over VNC or the console, or the ISO installs itself (an
unattended or autoinstall ISO); with -u and your SSH key in the image,
dcvm ssh/exec/cp work afterwards.

Examples:
  dcvm create web -o /srv/iso/debian-13.iso
  dcvm create-iso arch --iso /srv/iso/arch.iso --graphics none
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
      show_usage
      exit 0
      ;;
    --iso | -o)
      ISO_PATH="$2"
      shift 2 || need_value "$1"
      ;;
    --iso=*)
      ISO_PATH="${1#--iso=}"
      shift
      ;;
    -m | --memory)
      MEMORY="$2"
      shift 2 || need_value "$1"
      ;;
    -c | --cpus)
      CPUS="$2"
      shift 2 || need_value "$1"
      ;;
    -d | --disk)
      DISK_SIZE="$2"
      shift 2 || need_value "$1"
      ;;
    --os-variant)
      OS_VARIANT="$2"
      shift 2 || need_value "$1"
      ;;
    --graphics)
      GRAPHICS="$2"
      shift 2 || need_value "$1"
      ;;
    --boot)
      BOOT_ORDER="$2"
      shift 2 || need_value "$1"
      ;;
    --ip)
      STATIC_IP="$2"
      shift 2 || need_value "$1"
      ;;
    --copy-iso)
      COPY_ISO="true"
      shift
      ;;
    -f | --force)
      FORCE_MODE=true
      shift
      ;;
    -u | --username)
      LOGIN_USER="$2"
      shift 2 || need_value "$1"
      ;;
    --uefi)
      UEFI=true
      shift
      ;;
    --json)
      JSON=true
      shift
      ;;
    --wait)
      WAIT=true
      shift
      ;;
    --shared)
      SHARED=true
      shift
      ;;
    --ttl)
      TTL="$2"
      shift 2 || need_value "$1"
      ;;
    --egress)
      EGRESS_FLAG="$2"
      shift 2 || need_value "$1"
      ;;
    -k | --packages | --enable-root | --disable-root | --with-ssh-key | --without-ssh-key | -p | --password | -r | --root-password | --tailscale-authkey)
      die invalid-argument "$1 does nothing with an ISO: the installer sets up the OS"
      ;;
    -*)
      die invalid-argument "Unknown option: $1 (dcvm create-iso --help)"
      ;;
    *)
      if [ -n "$VM_NAME" ]; then
        die invalid-argument "One VM per ISO create (got $VM_NAME and $1)"
      fi
      VM_NAME="$1"
      shift
      ;;
    esac
  done
}

interactive_prompt_memory() { interactive_prompt_memory_common "MEMORY"; }
interactive_prompt_cpus() { interactive_prompt_cpus_common "CPUS"; }
interactive_prompt_disk() { interactive_prompt_disk_common "DISK_SIZE"; }

interactive_prompt_graphics() {
  cat <<-EOF
	
	Graphics options:
	  1) VNC (recommended for graphical installers)
	  2) SPICE (better performance, requires virt-viewer)
	  3) None (text console only)
	EOF
  while true; do
    read -p "Select graphics [1]: " choice || no_input
    choice=${choice:-1}
    case "$choice" in
    1)
      GRAPHICS="vnc"
      break
      ;;
    2)
      GRAPHICS="spice"
      break
      ;;
    3)
      GRAPHICS="none"
      break
      ;;
    *) print_error "Please enter 1, 2, or 3" ;;
    esac
  done
}

interactive_prompt_os_variant() {
  cat <<-EOF
	
	OS Variant helps libvirt optimize settings for the guest OS.
	Common variants: ubuntu22.04, ubuntu20.04, debian12, debian11, fedora39, centos9, win10, win11
	Leave empty for generic settings, or run 'osinfo-query os' for full list.
	EOF
  read -p "OS variant (optional): " OS_VARIANT || no_input
}

interactive_prompt_boot_order() {
  cat <<-EOF
	
	Boot order determines which device boots first.
	  hd,cdrom = the disk, or the ISO while the disk is empty (default)
	  cdrom,hd = always the ISO first (the installer starts again on every boot)
	EOF
  read -p "Boot order [hd,cdrom]: " BOOT_ORDER || no_input
  BOOT_ORDER=${BOOT_ORDER:-hd,cdrom}
}

interactive_prompt_copy_iso() {
  [ "$(caller_role)" = root ] || return 0
  echo ""
  read -p "Copy ISO to VM directory? (y/N): " copy_choice || no_input
  if [[ "$copy_choice" =~ ^[Yy]$ ]]; then
    COPY_ISO="true"
  else
    COPY_ISO="false"
  fi
}

interactive_prompt_static_ip() {
  local subnet="${NETWORK_SUBNET:-10.10.10}"
  echo ""
  print_info "Static IP Configuration (manual setup required in VM)"
  echo "  Network subnet: ${subnet}.0/24"
  echo "  Gateway: ${subnet}.1"
  echo "  Valid range: ${subnet}.2 - ${subnet}.254"
  echo ""

  while true; do
    read -p "Use static IP? (y/N, default: DHCP): " use_static || no_input
    use_static=${use_static:-n}

    if [[ "$use_static" =~ ^[Nn]$ ]]; then
      STATIC_IP=""
      print_info "Using DHCP - configure network in VM after installation"
      break
    elif [[ "$use_static" =~ ^[Yy]$ ]]; then
      while true; do
        read -p "Enter static IP (e.g., ${subnet}.50): " STATIC_IP || no_input
        if [ -z "$STATIC_IP" ]; then
          print_error "IP address cannot be empty"
          continue
        fi
        if validate_ip_in_subnet "$STATIC_IP"; then
          print_success "Static IP set to: $STATIC_IP (configure manually in VM)"
          break 2
        fi
      done
    else
      print_error "Please enter 'y' for static IP or 'n' for DHCP"
    fi
  done
}

# The ISO by size, not contents: the service passes only the size when it doesn't stage the file again.
iso_spec() {
  local disk=${DISK_SIZE:-20G}
  # egress only when given, so a VM made before it existed still matches its retry.
  printf 'iso=%s cpus=%s memory_mb=%s disk=%s ip=%s user=%s graphics=%s boot=%s os_variant=%s copy_iso=%s uefi=%s ttl=%s shared=%s%s' \
    "${DCVM_ISO_BYTES:-$(stat -Lc %s -- "$ISO_PATH" 2>/dev/null)}" "${CPUS:-2}" "${MEMORY:-2048}" "${disk^^}" \
    "$STATIC_IP" "$LOGIN_USER" "${GRAPHICS:-vnc}" "${BOOT_ORDER:-hd,cdrom}" "$OS_VARIANT" "${COPY_ISO:-false}" "$UEFI" "${TTL:-}" "$SHARED" \
    "${EGRESS_FLAG:+ egress=$EGRESS_FLAG}"
}

answer_if_exists() {
  check_vm_exists "$VM_NAME" || return 0
  same_vm_or_die "$VM_NAME" "$ISO_SPEC" ""
  LOGIN_USER=$(registry_get "$VM_NAME" user) VNC_PW=$(vnc_password_of "$VM_NAME")
  ui_done ok "$VM_NAME already exists" "made earlier with the same options; nothing was changed"
  VM_CREATED=false
  print_result
  exit
}

prompt_iso_path() {
  if [ -z "$ISO_PATH" ]; then
    if [ "$(caller_role)" != root ]; then
      die invalid-argument "Pass the ISO as a file: dcvm create-iso $VM_NAME --iso <file.iso>"
    fi
    echo ""
    read -p "Enter path to ISO file: " ISO_PATH || no_input
  fi
  if [ "$(caller_role)" != root ] && [ "$ISO_PATH" != "$DATACENTER_BASE/vms/$VM_NAME/installer.iso" ]; then
    die invalid-argument "Pass the ISO as a file: dcvm create-iso $VM_NAME --iso <file.iso>"
  fi
  ISO_PATH="${ISO_PATH/#\~/$HOME}"
  if [ ! -f "$ISO_PATH" ]; then
    print_error "ISO file not found: $ISO_PATH"
    exit 1
  fi
  ISO_PATH=$(realpath "$ISO_PATH")
  local kind
  if [ "$(caller_role)" != root ] && kind=$(disk_image_kind "$ISO_PATH"); then
    print_error "$(iso_name "$ISO_PATH") is a $kind disk image, not an ISO; dcvm only boots installer ISOs"
    exit 1
  fi
}

# A non-root caller's ISO is staged as installer.iso, a name that would mean nothing to them.
iso_name() {
  if [ "$(caller_role)" = root ]; then basename "$1"; else echo "the file you gave"; fi
}

# A disk-image header can name host files as backing files or extents.
disk_image_kind() {
  case "$(head -c 21 -- "$1" | LC_ALL=C tr -c '[:print:]' '.')" in
  QFI.*) echo qcow2 ;;
  QED.*) echo qed ;;
  KDMV* | COWD* | "# Disk DescriptorFile") echo vmdk ;;
  vhdxfile*) echo vhdx ;;
  conectix*) echo vhd ;;
  *) [ "$(tail -c 512 -- "$1" | head -c 8 | tr -d '\0')" = conectix ] && echo vhd ;;
  esac
}

show_iso_header() {
  ui_title "New VM from an ISO" "$VM_NAME ${SYM_DOT} $(iso_name "$ISO_PATH")"
}

collect_vm_options() {
  [ -z "$MEMORY" ] && interactive_prompt_memory
  [ -z "$CPUS" ] && interactive_prompt_cpus
  [ -z "$DISK_SIZE" ] && interactive_prompt_disk
  [ -z "$GRAPHICS" ] && interactive_prompt_graphics
  [ -z "$OS_VARIANT" ] && interactive_prompt_os_variant
  [ -z "$BOOT_ORDER" ] && interactive_prompt_boot_order
  [ -z "$COPY_ISO" ] && interactive_prompt_copy_iso
  [ -z "$STATIC_IP" ] && interactive_prompt_static_ip
}

show_vm_summary() {
  local rows=(
    "$(printf '%-11s%s' ISO "$(iso_name "$ISO_PATH")$([ "$COPY_ISO" = true ] && echo " (copied)")")"
    "$(printf '%-11s%s' Resources "$CPUS vCPU, $MEMORY MB RAM, $DISK_SIZE disk")"
    "$(printf '%-11s%s' Display "$GRAPHICS")"
    "$(printf '%-11s%s' OS "${OS_VARIANT:-generic}")"
    "$(printf '%-11s%s' Boot "$([ "$UEFI" = true ] && echo "UEFI, ")$BOOT_ORDER")"
    "$(printf '%-11s%s' Login "${LOGIN_USER:-not known to dcvm (pass -u <user> to name it)}")"
  )
  [ -n "${TTL:-}" ] && rows+=("$(printf '%-11s%s' Deleted "after $TTL")")
  [ -n "$STATIC_IP" ] && rows+=("$(printf '%-11s%s' Address "$STATIC_IP (set it in the installer)")")
  ui_box "$VM_NAME" "${rows[@]}"
  echo ""
}

confirm_creation() {
  confirm_action "Create it?" y || exit 130
  echo ""
}

check_iso_dependencies() {
  require_root
  for cmd in virsh virt-install qemu-img; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      print_error "Required command not found: $cmd"
      exit 1
    fi
  done
  vm_isolation_ready || exit $?
}

prepare_vm_directory() {
  VM_DIR="$DATACENTER_BASE/vms/$VM_NAME"
  DISK_PATH="$VM_DIR/${VM_NAME}-disk.qcow2"
  mkdir -p "$VM_DIR" && chmod 711 "$VM_DIR" || {
    print_error "Failed to create VM directory"
    exit 1
  }
}

copy_iso_if_needed() {
  INSTALL_ISO="$ISO_PATH"
  if [ "$COPY_ISO" = "true" ] && [ "$ISO_PATH" != "$VM_DIR/installer.iso" ]; then
    INSTALL_ISO="$VM_DIR/installer.iso"
    if [ -e "$INSTALL_ISO" ]; then
      print_error "$INSTALL_ISO is left over from another run; remove it first"
      exit 1
    fi
    # Set first: undo must also remove a copy that failed half way.
    ISO_COPIED=true
    ui_run "Copying ISO" sh -c 'umask 077 && cp -- "$1" "$2"' _ "$ISO_PATH" "$INSTALL_ISO" || {
      ui_step fail "ISO" "copy failed"
      exit 1
    }
    ui_step ok "ISO" "copied to $INSTALL_ISO (${UI_RUN_SECS}s)"
  fi
}

validate_iso_size() {
  # ISO 9660 (also the bridge in UDF installer ISOs) puts CD001 at byte 32769.
  if [ "$(dd if="$INSTALL_ISO" bs=1 skip=32769 count=5 2>/dev/null)" != CD001 ]; then
    print_warning "$(iso_name "$INSTALL_ISO") doesn't look like an ISO 9660 image; the VM may not boot it"
  fi
}

check_iso_accessibility() {
  local check_path="${ISO_PATH:-$INSTALL_ISO}"
  local iso_realpath
  iso_realpath=$(realpath "$check_path" 2>/dev/null || echo "$check_path")
  # virt-install splits its options on commas, so such a path can't be passed.
  if [[ "$iso_realpath" =~ ^/root/ ]] || [[ "$iso_realpath" =~ ^/home/[^/]+/ ]] || [[ "$iso_realpath" == *,* ]]; then
    if [ "$COPY_ISO" != "true" ]; then
      ui_step warn "ISO" "in a home folder or a path with a comma; copying it next to the disk"
      COPY_ISO="true"
      copy_iso_if_needed
    fi
  fi

  if [ ! -r "$INSTALL_ISO" ]; then
    print_error "ISO file is not readable: $INSTALL_ISO"
    exit 1
  fi
}

create_vm_disk() {
  DISK_MADE=true
  (umask 077 && qemu-img create -f qcow2 "$DISK_PATH" "$DISK_SIZE") >/dev/null 2>&1 || {
    ui_step fail "Disk" "qemu-img create failed"
    exit 1
  }
  ui_step ok "Disk" "$DISK_SIZE, $DISK_PATH"
}

# --boot and --graphics reach virt-install's option parser: free text can name host files.
validate_iso_options() {
  GRAPHICS=${GRAPHICS:-vnc} BOOT_ORDER=${BOOT_ORDER:-hd,cdrom}
  case "$GRAPHICS" in none | vnc | spice) ;; *)
    die invalid-argument "Graphics must be none, vnc or spice"
    ;;
  esac
  case "$BOOT_ORDER" in cdrom,hd | hd,cdrom | cdrom | hd) ;; *)
    die invalid-argument "Boot order must be cdrom,hd or hd,cdrom"
    ;;
  esac
  if [[ ! "$OS_VARIANT" =~ ^[A-Za-z0-9._-]{0,64}$ ]]; then
    die invalid-argument "Invalid OS variant: $OS_VARIANT"
  fi
  if [ -n "$STATIC_IP" ] && ! validate_ip_in_subnet "$STATIC_IP" >&2; then
    exit "$(error_status invalid-argument)"
  fi
  if [[ ! "$LOGIN_USER" =~ ^([a-z_][a-z0-9_-]{0,31})?$ ]]; then
    die invalid-argument "Invalid username: $LOGIN_USER"
  fi
  DISK_SIZE=${DISK_SIZE^^}
  if [[ ! "$MEMORY" =~ ^[0-9]+$ ]] || [ "$MEMORY" -lt 512 ]; then
    die invalid-argument "Memory must be at least 512 (MB)"
  fi
  if [[ ! "$CPUS" =~ ^[1-9][0-9]{0,2}$ ]]; then
    die invalid-argument "vCPUs must be a number from 1"
  fi
  if [[ ! "$DISK_SIZE" =~ ^[1-9][0-9]*[GMT]$ ]]; then
    die invalid-argument "Disk size must look like 20G"
  fi
}

build_virt_install_opts() {
  validate_iso_options
  # Undo removes this UUID, never whichever domain holds the name by then.
  VM_UUID=$(cat /proc/sys/kernel/random/uuid) || exit 1
  # No bus or NIC model: libosinfo picks what the detected OS has drivers for (Windows has no virtio).
  VIRT_INSTALL_OPTS=(
    --name "$VM_NAME"
    --metadata "uuid=$VM_UUID"
    --memory "$MEMORY"
    --vcpus "$CPUS"
    --disk "path=$DISK_PATH,format=qcow2"
    --disk "path=$INSTALL_ISO,device=cdrom,readonly=on,format=raw"
    --network "network=$NETWORK_NAME,filterref=dcvm-new,target.dev=$(nic_taps "$VM_UUID" <<<"- -" | cut -d" " -f1)"
    --boot "$([ "$UEFI" = true ] && echo uefi,)$BOOT_ORDER"
    --import
    --noautoconsole
  )

  if [ "$GRAPHICS" = "none" ]; then
    VIRT_INSTALL_OPTS+=(--graphics none --console pty,target_type=serial)
  else
    VIRT_INSTALL_OPTS+=(--graphics "$GRAPHICS,listen=127.0.0.1") # VNC listens on 127.0.0.1 for security - use SSH tunnel for remote access
  fi
  # virt-install before 3.0 (Ubuntu 20.04) has no detect=: generic there.
  local detect=detect=on,require=off
  [[ "$(virt-install --version 2>/dev/null)" =~ ^[12]\. ]] && detect=generic
  VIRT_INSTALL_OPTS+=(--os-variant "${OS_VARIANT:-$detect}")
}

run_virt_install() {
  local cmd=(virt-install "${VIRT_INSTALL_OPTS[@]}")
  if ! define_vm_filters; then
    print_error "Could not define dcvm's network filters: is libvirt's nwfilter driver installed? (dcvm doctor)"
    exit 1
  fi
  if [ "$GRAPHICS" != none ]; then
    VNC_PW=$(vnc_password)
    cmd=(virt_install_with_vnc_password "$VNC_PW" "${cmd[@]}")
  fi
  ui_run "Starting VM" "${cmd[@]}" || {
    ui_step fail "VM" "virt-install failed"
    sed 's/^/    /' "$UI_RUN_LOG" | tail -10
    grep -qi 'uefi\|firmware' "$UI_RUN_LOG" && [ "$UEFI" = true ] &&
      echo -e "  ${DIM}UEFI needs OVMF on the host: ovmf (Debian, Ubuntu) or edk2-ovmf (Fedora, Arch)${NC}"
    exit 1
  }
  DEFINED=true
  [ -n "$STATIC_IP" ] && save_static_ip "$VM_NAME" "$STATIC_IP"
  virsh autostart "$VM_NAME" >/dev/null 2>&1 || true
  register_vm "$VM_NAME" "source=iso" "user=$LOGIN_USER" "cpus=$CPUS" "memory_mb=$MEMORY" "disk_gb=$(size_gb "$DISK_SIZE")" \
    "expires=${TTL_SECONDS:+$(($(date +%s) + TTL_SECONDS))}" "shared=$([ "$SHARED" = true ] && echo 1 || echo 0)" "spec=${ISO_SPEC:-}"
  registry_set "$VM_NAME" "egress=$EGRESS"
  refresh_vm_filters "$VM_NAME" || print_warning "Could not give $VM_NAME its network filter: its network is limited until an admin runs dcvm doctor --fix"
  ui_step ok "VM" "defined and booting the ISO"
  [ -n "${VNC_PW:-}" ] && ui_step ok "${GRAPHICS^^}" "password $VNC_PW (dcvm network vnc status $VM_NAME shows it again)"
}

save_vm_info() {
  cat >"$VM_DIR/vm-info.txt" <<EOF
VM_NAME=$VM_NAME
CREATED=$(date '+%Y-%m-%d %H:%M:%S')
ISO=$INSTALL_ISO
MEMORY=$MEMORY
CPUS=$CPUS
DISK_SIZE=$DISK_SIZE
STATIC_IP=$STATIC_IP
NETWORK=$NETWORK_NAME
EOF
}

show_post_creation_info() {
  local subnet="${NETWORK_SUBNET:-10.10.10}"
  if [ -n "$STATIC_IP" ]; then
    ui_box "$VM_NAME is running the installer" \
      "$(printf '%-11s%s' Address "$STATIC_IP/24")" \
      "$(printf '%-11s%s' Gateway "$subnet.1")" \
      "$(printf '%-11s%s' DNS "8.8.8.8, 8.8.4.4")"
  else
    ui_box "$VM_NAME is running the installer" "$(printf '%-11s%s' Network "DHCP on $NETWORK_NAME")"
  fi
  if [ "$GRAPHICS" = "none" ]; then
    ui_next "dcvm console $VM_NAME" "the installer, on the serial console (if the ISO uses one)" \
      "dcvm network ports add $VM_NAME" "after the install: reach it from other machines"
  else
    ui_next "dcvm network vnc status $VM_NAME" "the VNC port of the installer (127.0.0.1 only)" \
      "dcvm network ports add $VM_NAME" "after the install: reach it from other machines"
  fi
}

print_result() {
  local ip="" ready=null display="" state
  if [ "$WAIT" = true ]; then
    if ip=$(wait_for_vm "$VM_NAME" 1800); then
      ready=true
      ui_step ok "Ready" "SSH answers on $ip"
    else
      ready=false
      if [ -e "${DCVM_CANCEL_FILE:-}" ]; then
        ui_step warn "Ready" "Stopped waiting: the command was cancelled; the VM exists (dcvm info $VM_NAME)"
      elif state=$(get_vm_state "$VM_NAME") && { [ "$state" = "shut off" ] || [ "$state" = crashed ]; }; then
        ui_step warn "Ready" "$VM_NAME is $state, so SSH cannot answer; start it with dcvm start $VM_NAME"
      else
        ui_step warn "Ready" "SSH did not answer within 30 minutes; the VM exists (dcvm info $VM_NAME)"
      fi
    fi
  fi
  [ "$JSON" = true ] || {
    [ "${VM_CREATED:-true}" = false ] || show_post_creation_info
    [ "$ready" != false ]
    return
  }
  [ -n "$ip" ] || ip=$(get_vm_ip "$VM_NAME")
  valid_vm_ip "$ip" || ip=""
  [ "$GRAPHICS" = none ] || display=$(virsh domdisplay "$VM_NAME" 2>/dev/null | head -1)
  printf '{"api":%s,"name":"%s","state":"%s","ip":%s,"user":%s,"expires":%s,"egress":%s,"ready":%s,"display":%s,"display_password":%s,"created":%s}\n' \
    "$DCVM_API" "$VM_NAME" "$(get_vm_state "$VM_NAME")" "$([ -n "$ip" ] && echo "\"$ip\"" || echo null)" \
    "$([ -n "$LOGIN_USER" ] && echo "\"$LOGIN_USER\"" || echo null)" "$(registry_get "$VM_NAME" expires | grep . || echo null)" "$(json_str "$(vm_egress_policy "$VM_NAME")")" \
    "$ready" "$([ -n "$display" ] && echo "\"$display\"" || echo null)" "$([ -n "${VNC_PW:-}" ] && echo "\"$VNC_PW\"" || echo null)" "${VM_CREATED:-true}" >&3
  [ "$ready" != false ]
}

# Undo a create that stopped half way: everything here was made by this run.
undo_on_failure() {
  [ $? -ne 0 ] && [ "${STARTED:-false}" = true ] && [ "${DEFINED:-false}" = false ] || return
  if [ -n "${VM_UUID:-}" ]; then
    virsh destroy "$VM_UUID" >/dev/null 2>&1
    if virsh undefine "$VM_UUID" --nvram >/dev/null 2>&1 || virsh undefine "$VM_UUID" >/dev/null 2>&1; then
      audit_vm_end "$VM_NAME" create-failed
    fi
  fi
  [ "${DISK_MADE:-false}" = true ] && rm -f "$DISK_PATH"
  [ "${ISO_COPIED:-false}" = true ] && rm -f "$VM_DIR/installer.iso"
  rmdir "$DATACENTER_BASE/vms/$VM_NAME" 2>/dev/null
}

main() {
  parse_args "$@"
  load_dcvm_config
  if [ -n "${TTL:-}" ] && ! TTL_SECONDS=$(ttl_seconds "$TTL"); then
    die invalid-argument "--ttl must look like 90m, 2h or 3d (at most 3650d)"
  fi
  # Not in TTL: the spec records only what the caller typed, so a changed default_ttl never makes a retry differ.
  [ -n "${TTL:-}" ] || [ "$(caller_role)" != user ] || [ -z "${DCVM_DEFAULT_TTL:-}" ] || TTL_SECONDS=$(ttl_seconds "$DCVM_DEFAULT_TTL") || TTL_SECONDS=""
  if [ -n "${EGRESS_FLAG:-}" ] && ! EGRESS_FLAG=$(egress_normalize "$EGRESS_FLAG" 2>/dev/null); then
    die invalid-argument "--egress must be open, none, or IPv4 addresses or CIDRs separated by commas (at most 32, no /0, no host bits)"
  fi
  # Without --egress a user's VM gets the limits.conf egress the service passes.
  EGRESS=${EGRESS_FLAG:-open}
  [ -n "${EGRESS_FLAG:-}" ] || [ "$(caller_role)" != user ] || EGRESS=$(egress_normalize "${DCVM_EGRESS_CAP:-open}" 2>/dev/null) || EGRESS=none
  [ "${DCVM_ORIGIN:-terminal}" = agent ] && [ ! -t 0 ] && FORCE_MODE=true
  [ "$JSON" = true ] && exec 3>&1 1>&2

  [ -n "$VM_NAME" ] || die invalid-argument "VM name required. Usage: dcvm create-iso <name> --iso <file.iso> (dcvm create-iso --help)"
  validate_vm_name "$VM_NAME" || exit "$(error_status invalid-argument)"

  check_iso_dependencies
  # Before later steps change them (check_iso_accessibility can turn on --copy-iso).
  [ "$FORCE_MODE" = true ] && ISO_SPEC=$(iso_spec)
  # Before the ISO is looked at: the service doesn't stage a retry's ISO.
  lock_vm_name "$VM_NAME" || exit
  answer_if_exists
  prompt_iso_path
  if [ -e "$DATACENTER_BASE/vms/$VM_NAME/$VM_NAME-disk.qcow2" ]; then
    print_error "$DATACENTER_BASE/vms/$VM_NAME already has a disk; remove it or pick another name"
    exit 1
  fi
  show_iso_header
  if [ "$FORCE_MODE" = true ]; then
    MEMORY=${MEMORY:-2048} CPUS=${CPUS:-2} DISK_SIZE=${DISK_SIZE:-20G} COPY_ISO=${COPY_ISO:-false}
  else
    collect_vm_options
  fi
  validate_iso_options
  show_vm_summary
  [ "$FORCE_MODE" = true ] || confirm_creation
  within_quota "$CPUS" "$MEMORY" "$(size_gb "$DISK_SIZE")" "$VM_NAME" || exit
  if [ -n "$STATIC_IP" ]; then
    claim_static_ip "$VM_NAME" "$STATIC_IP" || exit
  fi
  STARTED=true
  trap undo_on_failure EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  prepare_vm_directory
  copy_iso_if_needed
  check_iso_accessibility
  validate_iso_size
  create_vm_disk
  build_virt_install_opts
  run_virt_install
  save_vm_info
  print_result
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
