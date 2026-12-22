#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

remove_vm_storage_pool() {
  local vm_dir="$DATACENTER_BASE/vms/$1" pool path
  while read -r pool; do
    [ -n "$pool" ] || continue
    path=$(virsh pool-dumpxml "$pool" 2>/dev/null | sed -n 's:.*<path>\(.*\)</path>.*:\1:p' | head -1)
    [ "${path%/}" = "$vm_dir" ] || continue
    virsh pool-destroy "$pool" >/dev/null 2>&1 || true
    if virsh pool-undefine "$pool" >/dev/null 2>&1; then
      print_info "Removed storage pool $pool"
    else
      print_warning "Could not undefine storage pool $pool"
    fi
  done < <(virsh pool-list --all --name 2>/dev/null)
  return 0
}

end_reason() {
  case "${DCVM_END_REASON:-}" in
  ttl-expired | orphan-swept) echo "$DCVM_END_REASON" ;;
  *) echo deleted ;;
  esac
}

# The reaper finishing a crashed delete names that delete's own reason.
audit_deleted() {
  local reason
  reason=$(end_reason)
  if [ "$reason" = orphan-swept ]; then
    audit_vm_end "$1" "$reason" "$(registry_get "$1" end_reason | grep . || echo deleted)"
  else
    audit_vm_end "$1" "$reason"
  fi
}

# Matched by address: the domain, and with it the MAC, is gone.
release_static_reservation() {
  local ip="$1" net="${NETWORK_NAME:-datacenter-net}" host
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  host=$(virsh net-dumpxml --inactive -- "$net" 2>/dev/null | grep -oE "<host [^>]*ip=['\"]${ip//./[.]}['\"][^>]*/>" | head -1)
  [ -n "$host" ] || return 0
  virsh net-update "$net" delete ip-dhcp-host "$host" --config >/dev/null 2>&1
  virsh net-update "$net" delete ip-dhcp-host "$host" --live >/dev/null 2>&1
  return 0
}

# A record whose domain is gone (a failed create, or a VM undefined outside dcvm) still holds the name, disk and ports.
delete_leftovers() {
  local vm="$1" names port_file ip ssh_port http_port static_ip
  # dominfo fails while libvirt is down too; only a listing that answers proves the VM gone.
  if ! names=$(virsh list --all --name 2>/dev/null); then
    print_error "libvirt is not answering; nothing of $vm was deleted" libvirt-unavailable
    return "$(error_status libvirt-unavailable)"
  fi
  # A retried delete whose first try went through is no failure (docs/compatibility.md#retries).
  if [ "$JSON" = true ] && ! grep -qxF -- "$vm" <<<"$names" && [ ! -f "$(registry_file "$vm")" ]; then
    DELETED=false
    return 0
  fi
  if grep -qxF -- "$vm" <<<"$names" || [ ! -f "$(registry_file "$vm")" ]; then
    print_error "VM $vm does not exist" not-found
    return 1
  fi
  # The service's reservation for a create in progress; the service removes it if that create fails.
  if [ "$(registry_get "$vm" state)" = creating ]; then
    print_error "$vm is still being created; try again once that finishes" busy
    return "$(error_status busy)"
  fi
  port_file=$(get_port_mappings_file)
  lock_port_mappings || return
  read -r _ ip ssh_port http_port < <(awk -v v="$vm" '$1 == v' "$port_file" 2>/dev/null | head -1)
  [ -n "$ip" ] && cleanup_port_forwarding_for_vm "$ip" "$ssh_port" "$http_port" >/dev/null
  drop_port_mapping "$vm"
  exec {PORT_LOCK_FD}>&-
  remove_vm_storage_pool "$vm"
  rm -rf "${DATACENTER_BASE:?}/vms/$vm"
  static_ip=$(sed -n 's/^IP="\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' "$DATACENTER_BASE/config/network/$vm.conf" 2>/dev/null | head -1)
  [ -z "$static_ip" ] || release_static_reservation "$static_ip"
  rm -f "$DATACENTER_BASE/config/network/$vm.conf"
  audit_deleted "$vm"
  registry_remove "$vm"
  ui_done ok "$vm deleted" "its domain was already gone; record, folder and port forwards removed"
}

delete_single_vm() {
  local VM_NAME="$1"

  if ! safe_vm_name "$VM_NAME"; then
    print_error "Invalid VM name: $VM_NAME" invalid-argument
    return "$(error_status invalid-argument)"
  fi
  lock_vm_name "$VM_NAME" || return
  local prev_state had_record=false
  prev_state=$(registry_get "$VM_NAME" state)
  [ -f "$(registry_file "$VM_NAME")" ] && had_record=true
  # TTL wins over protect, so the reaper can delete a protected VM whose time ran out; a tombstone already passed this check.
  if [ "$(registry_get "$VM_NAME" protected)" = 1 ] && ! ttl_ended "$VM_NAME" && [ "$prev_state" != deleting ]; then
    print_error "$VM_NAME is protected: dcvm unprotect $VM_NAME first" denied
    return "$(error_status denied)"
  fi
  if ! check_vm_exists "$VM_NAME"; then
    delete_leftovers "$VM_NAME"
    return
  fi
  if ! is_vm_in_network "$VM_NAME" && [ ! -f "$(registry_file "$VM_NAME")" ]; then
    print_error "$VM_NAME is not a dcvm VM (not on $NETWORK_NAME); remove it with virsh if you mean to"
    return 1
  fi

  ui_quiet
  ui_title "Deleting $VM_NAME"

  local MAC_ADDRESS=$(get_vm_mac "$VM_NAME")
  local VM_DISK_PATH=$(get_vm_disk_path "$VM_NAME")
  local VM_IP="" SSH_PORT="" HTTP_PORT=""

  if virsh list | grep -q " $VM_NAME "; then
    if [ "${FORCE:-false}" = true ]; then
      STOPPED_HOW="powered off (--force)"
      virsh destroy "$VM_NAME" >/dev/null 2>&1
    elif [[ " ${ASKED_TO_STOP:-} " == *" $VM_NAME "* ]]; then
      STOPPED_HOW="powered off (it did not shut down in 10s)"
      virsh destroy "$VM_NAME" >/dev/null 2>&1
    else
      stop_vm_gracefully "$VM_NAME" 10
    fi
    # Undefining a VM that still runs only makes it transient, and its disk would go from under it.
    if virsh list --name 2>/dev/null | grep -qxF -- "$VM_NAME"; then
      print_error "$VM_NAME could not be stopped, so nothing was deleted"
      return 1
    fi
    ui_step ok "Stopped" "$STOPPED_HOW"
  fi

  local port_file=$(get_port_mappings_file)
  # After the shutdown: ports setup doesn't take the VM lock and could re-add forwards for a running VM.
  lock_port_mappings || return
  # The address the rules were made for, not what the VM has now: a guest can take another VM's.
  if [ -f "$port_file" ]; then
    read -r _ VM_IP SSH_PORT HTTP_PORT < <(awk -v v="$VM_NAME" '$1 == v' "$port_file" | head -1)
  fi
  [ -n "$VM_IP" ] || VM_IP=$(get_vm_ip_trusted "$VM_NAME") || VM_IP=""
  [ -n "$VM_IP" ] && cleanup_port_forwarding_for_vm "$VM_IP" "$SSH_PORT" "$HTTP_PORT"
  drop_port_mapping "$VM_NAME"
  exec {PORT_LOCK_FD}>&-

  if [ -n "$SSH_PORT" ]; then
    ui_step ok "Port forwards" "$SSH_PORT $SYM_ARROW 22, $HTTP_PORT $SYM_ARROW 80 removed"
  fi
  [ -z "$MAC_ADDRESS" ] || drop_dhcp_host "$MAC_ADDRESS" "$NETWORK_NAME"
  local dhcp_rc=0
  cleanup_dhcp_lease "$MAC_ADDRESS" "$VM_NAME" || dhcp_rc=$?
  case "$dhcp_rc" in
  0) ui_step ok "DHCP lease" "released${VM_IP:+ ($VM_IP)}" ;;
  1) ui_step skip "DHCP lease" "none found" ;;
  *) ui_step warn "DHCP lease" "not released (see the error above)" ;;
  esac

  virsh autostart "$VM_NAME" --disable >/dev/null 2>&1 || true

  # A crash from here on leaves a tombstone, which the reaper finishes.
  [ "$prev_state" = deleting ] || registry_set "$VM_NAME" "state=deleting" "end_reason=$(end_reason)"

  # Not --remove-all-storage: an attached ISO may be a shared file of root's.
  # --nvram and --managed-save: libvirt refuses to undefine a VM that keeps UEFI variables or a saved state.
  local undefine_err
  if undefine_err=$(virsh undefine "$VM_NAME" --nvram --managed-save 2>&1) || undefine_err=$(virsh undefine "$VM_NAME" 2>&1); then
    [ -n "$VM_DISK_PATH" ] && [ -f "$VM_DISK_PATH" ] && rm -f "$VM_DISK_PATH"
  else
    if [ "$had_record" = false ]; then
      registry_remove "$VM_NAME"
    elif [ "$prev_state" != deleting ]; then
      registry_set "$VM_NAME" "state=${prev_state:-ready}" "end_reason="
    fi
    print_error "libvirt would not remove $VM_NAME, so its disk is kept: $undefine_err"
    return 1
  fi

  remove_vm_storage_pool "$VM_NAME"

  [ -d "$DATACENTER_BASE/vms/$VM_NAME" ] && rm -rf "$DATACENTER_BASE/vms/$VM_NAME"

  local removed="$DATACENTER_BASE/vms/$VM_NAME"
  if [ -f "$DATACENTER_BASE/config/network/${VM_NAME}.conf" ]; then
    rm -f "$DATACENTER_BASE/config/network/${VM_NAME}.conf" && removed+=" and static IP record"
  fi
  ui_step ok "Disk and files" "$removed"

  if [ "$(caller_role)" = root ] && [ -f ~/.ssh/config ] && grep -q "^Host $VM_NAME$" ~/.ssh/config; then
    sed -i "/^Host $VM_NAME$/,/^Host /{ /^Host $VM_NAME$/d; /^Host /!d; }" ~/.ssh/config
    sed -i "/^Host $VM_NAME$/,/^$/{d;}" ~/.ssh/config
    ui_step ok "SSH config" "Host $VM_NAME entry removed"
  fi

  local left=()
  if check_vm_exists "$VM_NAME"; then
    left+=("VM still exists in libvirt")
  else
    audit_deleted "$VM_NAME"
    registry_remove "$VM_NAME"
  fi
  local leases dhcp_check
  leases=$(virsh net-dhcp-leases "$NETWORK_NAME" 2>/dev/null)
  dhcp_check=$(filter_lease_lines "$VM_NAME" 6 <<<"$leases")
  [ -n "$MAC_ADDRESS" ] && dhcp_check+=$(filter_lease_lines "$MAC_ADDRESS" 3 <<<"$leases")
  [ -n "$dhcp_check" ] && left+=("DHCP leases still exist")
  [ "$dhcp_rc" = 2 ] && [ -z "$dhcp_check" ] && left+=("DHCP lease may stay in dnsmasq until it expires")
  [ -n "$VM_DISK_PATH" ] && [ -f "$VM_DISK_PATH" ] && left+=("Disk file still exists")

  if [ ${#left[@]} -eq 0 ]; then
    ui_done ok "$VM_NAME deleted" "No DHCP leases found, no VM or disk left"
  else
    echo ""
    local item
    for item in "${left[@]}"; do print_warning "$item"; done
    if [ -n "$dhcp_check" ]; then
      echo -e "  ${DIM}They expire on their own; to remove stale leases now: dcvm network dhcp cleanup${NC}"
    elif [ "$dhcp_rc" != 2 ]; then
      echo -e "  ${DIM}No DHCP leases found${NC}"
    fi
  fi

  ! check_vm_exists "$VM_NAME"
}
delete_all_vms() {
  local vms vm count failed=0 names
  # Without libvirt every VM looks gone, and the sweeps below would take their folders and rules.
  if ! virsh list --all --name >/dev/null 2>&1; then
    print_error "libvirt is not answering; nothing was deleted"
    return 1
  fi
  vms=$(list_datacenter_vm_names)
  if [ -z "$vms" ]; then
    echo ""
    echo "  No dcvm VMs to delete."
    return 0
  fi
  count=$(grep -c . <<<"$vms")

  ui_title "Delete all dcvm VMs" "$(plural "$count" VM) on $NETWORK_NAME"
  {
    printf 'NAME\tSTATE\n'
    while read -r vm; do printf '%s\t%s\n' "$vm" "$(get_vm_state "$vm")"; done <<<"$vms"
  } | ui_table
  echo ""
  print_warning "Deletes these VMs with their disks, DHCP leases, port forwards and static IPs. Backups are kept."
  echo ""
  local confirm code
  read -r -p "  Type 'yes' to continue: " confirm || no_input
  [ "$confirm" != "yes" ] && echo "  Cancelled." && return 130
  code=$(shuf -i 1000-9999 -n 1)
  read -r -p "  Type $code to confirm: " confirm || no_input
  [ "$confirm" != "$code" ] && echo "  Cancelled." && return 130

  # Every guest gets the request now, so they all shut down in one 10 s window instead of one after another.
  ASKED_TO_STOP=""
  if [ "${FORCE:-false}" != true ]; then
    while read -r vm; do
      { [ "$(registry_get "$vm" protected)" != 1 ] || ttl_ended "$vm"; } || continue
      [ "$(get_vm_state "$vm")" = running ] || continue
      lock_vm_name "$vm" 0 2>/dev/null || continue
      # Held to the end, as a start in between would be powered off; a cleared VM_LOCK_FD keeps it open.
      DCVM_VM_LOCKS+=" $vm" VM_LOCK_FD=""
      request_shutdown "$vm" 2>/dev/null && ASKED_TO_STOP+=" $vm"
    done <<<"$vms"
    # shellcheck disable=SC2086 # one VM per word
    UI_INTERRUPTED="Stopped waiting before anything was deleted; the VMs asked to shut down keep shutting down"
    [ -z "$ASKED_TO_STOP" ] || ui_run "Shutting down" wait_shut_off 10 $ASKED_TO_STOP || :
    UI_INTERRUPTED=""
  fi

  while read -r vm <&3; do
    if ! (delete_single_vm "$vm"); then
      failed=$((failed + 1))
      print_error "Failed to delete $vm"
    fi
  done 3<<<"$vms"

  if ! names=$(virsh list --all --name 2>/dev/null); then
    ui_done warn "libvirt stopped answering" "shared DHCP state, port forwards and leftover folders are kept"
    return 1
  fi
  # Shared state only once no VM is left: a refused (protected) or failed VM keeps its lease, mapping and rules.
  if [ "$failed" -eq 0 ] && [ -z "$(list_datacenter_vm_names)" ]; then
    local status_file="${DNSMASQ_DIR:-/var/lib/libvirt/dnsmasq}/${BRIDGE_NAME}.status"
    # Leave an empty JSON array so jq-based readers see valid JSON (libvirt also accepts 0 bytes).
    [ -f "$status_file" ] && printf '[]\n' >"$status_file"
    local port_file ip ssh_port http_port lockfd
    port_file=$(get_port_mappings_file)
    exec {lockfd}>>"$port_file.lock"
    flock -w 30 "$lockfd" || print_warning "Another port change is running; clearing the port mappings anyway"
    while read -r _ ip ssh_port http_port; do
      [ -n "$ip" ] && cleanup_port_forwarding_for_vm "$ip" "$ssh_port" "$http_port" >/dev/null
    done < <(read_port_mappings 2>/dev/null)
    [ -f "$port_file" ] && echo "# VM_NAME VM_IP SSH_PORT HTTP_PORT" >"$port_file"
    save_iptables_rules
    exec {lockfd}>&-
  fi
  # A VM that was refused (protected) or failed keeps its folder and disk.
  local dir base
  for dir in "$DATACENTER_BASE"/vms/*/; do
    base=$(basename "$dir")
    [ -d "$dir" ] && ! grep -qxF -- "$base" <<<"$names" && [ "$(registry_get "$base" state)" != creating ] &&
      [ "$(registry_get "$base" protected)" != 1 ] && rm -rf "$dir"
  done

  if [ "$failed" -eq 0 ] && [ -z "$(list_datacenter_vms)" ]; then
    ui_done ok "All $(plural "$count" VM) deleted" "DHCP status, port mappings and forward rules cleared"
  else
    ui_done warn "$((count - failed)) of $count VMs deleted" "dcvm list shows what is left"
    return 1
  fi
}

main() {
  if wants_help "$@"; then
    ui_help <<EOF
dcvm delete - delete a VM with its disk, DHCP lease, port forwards and static IP

Usage:
  dcvm delete <vm> [--yes] [--force] [--json]   One VM, without asking; users without a terminal must add --yes
  dcvm delete --all [--force]                   Every dcvm VM (asks twice; admins only)

The VM gets 10 seconds to shut down, then it is powered off. --force powers it
off at once. A power-off loses what the VM has not written out yet: a file
still open on the NFS share (/mnt/shared) can lose everything written to it.
Files the VM closed before are kept.

--json prints {"api":1,"name":...,"deleted":true} on stdout, and "deleted":false
(exit 0) for a VM that does not exist (or is not yours), so a retry is safe.
Backups are kept. A protected VM is refused until: dcvm unprotect <vm>
EOF
    exit 0
  fi
  load_dcvm_config
  local args=() a
  JSON=false FORCE=false
  for a in "$@"; do
    case "$a" in
    --yes | -y) ;;
    --json) JSON=true ;;
    --force) FORCE=true ;;
    *) args+=("$a") ;;
    esac
  done
  if [ ${#args[@]} -ne 1 ] || [[ "${args[0]}" == -* && ("$JSON" = true || ("${args[0]}" != --all && "${args[0]}" != -a)) ]]; then
    print_error "Usage: dcvm delete <vm> [--yes] [--force] [--json] | --all [--force]" invalid-argument
    exit "$(error_status invalid-argument)"
  fi
  [ "$JSON" = true ] && exec 3>&1 1>&2

  case "${args[0]}" in
  --all | -a)
    delete_all_vms
    ;;
  *)
    delete_single_vm "${args[0]}"
    ;;
  esac
  local rc=$?
  [ "$JSON" = true ] && [ "$rc" = 0 ] && printf '{"api":%s,"name":"%s","deleted":%s}\n' "$DCVM_API" "${args[0]}" "${DELETED:-true}" >&3
  # The deleted VMs' MACs stay in dcvm's nftables sets until the next refresh.
  { [ "$rc" = 0 ] || [[ "${args[0]}" == -a || "${args[0]}" == --all ]]; } && [ "${DELETED:-true}" != false ] && { refresh_vm_filters >/dev/null 2>&1 || :; }

  prune_builds >/dev/null

  local remaining
  remaining=$(list_datacenter_vms | awk -F': ' '{ gsub(/^ +| +$/, "", $1); printf "%s%s (%s)", sep, $1, $2; sep = ", " }')
  echo -e "  ${DIM}Remaining VMs: ${remaining:-none}${NC}"
  echo ""
  return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
