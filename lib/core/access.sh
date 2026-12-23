#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

show_whoami() {
  if [ "${1:-}" = --json ]; then
    printf '{"api":%s,"user":%s,"uid":%s,"role":%s}\n' "$DCVM_API" "$(json_str "$(caller_user)")" "$(caller_uid)" "$(json_str "$(caller_role)")"
    return 0
  fi
  echo ""
  ui_kv "User" "$(caller_user)" "Role" "$(caller_role)"
  echo ""
}

# dominfo fails while libvirt is down too; a caller must not read that as the VM being gone.
no_such_vm() {
  virsh list --all --name >/dev/null 2>&1 || die libvirt-unavailable "libvirt is not answering; an admin can check: dcvm doctor"
  die not-found "No VM named $1"
}

show_info() {
  local vm="$1" json="${2:-}" state ip cpus mem owner expires protected created shared ready egress
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  state=$(get_vm_state "$vm")
  # dcvm ssh/exec/cp connect to this address; a guest agent could name another VM's.
  ip=$(get_vm_ip_trusted "$vm")
  [ "$ip" = N/A ] && ip=""
  ready=$(vm_readiness "$vm" "$state" "$ip")
  cpus=$(virsh dominfo -- "$vm" 2>/dev/null | awk '/^CPU\(s\)/ { print $2 }')
  mem=$(virsh dominfo -- "$vm" 2>/dev/null | awk '/^Max memory/ { print int($3 / 1024) }')
  owner=$(registry_get "$vm" owner)
  expires=$(registry_get "$vm" expires)
  protected=$(registry_get "$vm" protected)
  created=$(registry_get "$vm" created)
  shared=$(registry_get "$vm" shared)
  egress=$(vm_egress_policy "$vm")
  if [ "$json" = --json ]; then
    printf '{"api":%s,"name":%s,"state":%s,"ip":%s,"user":%s,"owner":%s,"vcpus":%s,"memory_mb":%s,"protected":%s,"expires":%s,"created":%s,"shared":%s,"egress":%s,"readiness":%s}\n' \
      "$DCVM_API" "$(json_str "$vm")" "$(json_str "$state")" "$([ -n "$ip" ] && json_str "$ip" || echo null)" \
      "$(login=$(vm_login "$vm") && [ -n "$login" ] && json_str "$login" || echo null)" "$(json_str "${owner:-root}")" "${cpus:-null}" "${mem:-null}" \
      "$([ "$protected" = 1 ] && echo true || echo false)" "${expires:-null}" "${created:-null}" "$([ "$shared" = 1 ] && echo true || echo false)" \
      "$(json_str "$egress")" "$(readiness_json "$ready")"
    return 0
  fi
  echo ""
  ui_kv "VM" "$vm" "State" "$state" "IP" "${ip:-none yet}" "Login" "$(vm_login "$vm" | grep . || echo "not known to dcvm (an ISO install, or a VM without its cloud-init files)")" \
    "Owner" "${owner:-root}" "Resources" "${cpus:-?} vCPU, ${mem:-?} MB" \
    "Protected" "$([ "$protected" = 1 ] && echo yes || echo no)" \
    "Shared" "$([ "$shared" = 1 ] && echo "yes, every user's VMs may connect to it" || echo "no, only its owner's VMs reach it")" \
    "Expires" "$([ -n "$expires" ] && date -d "@$expires" '+%Y-%m-%d %H:%M' || echo never)" \
    "Egress" "$(egress_text "$egress")" "Ready" "$(readiness_text "$ready")"
  echo ""
}

# No lock, so the reaper and the owner's commands go on; the pinned UUID keeps a recreated name's address unprinted.
wait_ready() {
  local vm="$1" timeout="$2" json="$3" uuid now info="" end learned=""
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  uuid=$(virsh domuuid -- "$vm" 2>/dev/null)
  [ -n "$uuid" ] || no_such_vm "$vm"
  end=$((SECONDS + timeout))
  [ "$json" = --json ] || print_info "Waiting up to ${timeout}s for $vm's SSH and first-boot setup"
  while :; do
    # The service makes it when a caller without a terminal goes away.
    [ ! -e "${DCVM_CANCEL_FILE:-}" ] || die interrupted "Stopped waiting for $vm; the VM is unchanged"
    now=$(virsh domuuid -- "$vm" 2>/dev/null)
    # A failing virsh is a blip: the next poll asks again.
    if [ -n "$now" ] || virsh list --all --name >/dev/null 2>&1; then
      if [ "$now" != "$uuid" ] || ! vm_visible "$vm" || [ "$(registry_get "$vm" state)" = deleting ]; then
        die not-found "No VM named $vm"
      fi
      info=$(show_info "$vm" --json 2>/dev/null) || info=""
    fi
    # A shared VM can answer this VM only once dcvm's tables know its address.
    if [[ "$info" =~ \"ip\":\"([0-9.]+)\" ]] && [ "${BASH_REMATCH[1]}" != "$learned" ]; then
      learned=${BASH_REMATCH[1]}
      learn_vm_address "$(get_vm_mac "$vm" | head -1)" "$learned"
    fi
    case "$info" in
    *'"ready":true}'* | *'"state":"shut off"'* | *'"state":"crashed"'*) break ;;
    esac
    [ "$SECONDS" -lt "$end" ] || break
    sleep 3
  done
  [ -n "$info" ] || info=$(show_info "$vm" --json) || return
  [ "$json" != --json ] || echo "$info"
  case "$info" in
  *'"ready":true}'*)
    [ "$json" = --json ] || ui_done ok "$vm is ready" "$(readiness_text "$(readiness_words "$info")")"
    return 0
    ;;
  *'"state":"shut off"'* | *'"state":"crashed"'*) print_error "$vm is not running: start it first (dcvm start $vm)" ;;
  *) print_error "$vm is not ready after ${timeout}s: $(readiness_text "$(readiness_words "$info")")" ;;
  esac
  return 1
}

readiness_words() { sed -n 's/.*"readiness":{"running":\([a-z]*\),"address":\([a-z]*\),"ssh":\([a-z]*\),"cloud_init":\([a-z]*\),"ready":\([a-z]*\)}.*/\1 \2 \3 \4 \5/p' <<<"$1"; }

set_protected() {
  local vm="$1" value="$2"
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  [ -f "$(registry_file "$vm")" ] || registry_set "$vm" "owner_uid=0" "owner=root"
  registry_set "$vm" "protected=$value"
  if [ "$value" = 1 ]; then
    ui_done ok "$vm is protected" "delete and restore refuse it until: dcvm unprotect $vm"
  else
    ui_done ok "$vm is no longer protected"
  fi
}

set_shared() {
  local vm="$1" value="$2"
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  lock_vm_name "$vm" || return
  [ -f "$(registry_file "$vm")" ] || registry_set "$vm" "owner_uid=0" "owner=root"
  registry_set "$vm" "shared=$value" || return 1
  # The flag stays on failure: every refresh applies the registry, so a later one finishes the change.
  if ! refresh_vm_filters "$vm"; then
    print_error "$vm is $([ "$value" = 1 ] || echo "no longer ")marked shared, but its network filter is not updated yet: that happens at the next filter refresh (run this again, or an admin runs dcvm doctor --fix)"
    return 1
  fi
  if [ "$value" = 1 ]; then
    ui_done ok "$vm is shared" "every user's VMs may connect to it; it still can't open connections to theirs (dcvm unshare $vm)"
  else
    ui_done ok "$vm is no longer shared" "only VMs of its owner can reach it"
  fi
}

vm_ttl() {
  local vm="$1" value="$2" json="$3" secs expires
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  if [ -n "$value" ]; then
    if [ "$value" = off ]; then
      expires=""
    elif secs=$(ttl_seconds "$value"); then
      expires=$(($(date +%s) + secs))
    else
      die invalid-argument "The TTL must look like 90m, 2h or 3d (at most 3650d), or off"
    fi
    lock_vm_name "$vm" || return
    [ -f "$(registry_file "$vm")" ] || registry_set "$vm" "owner_uid=0" "owner=root"
    registry_set "$vm" "expires=$expires" || return 1
  else
    expires=$(registry_get "$vm" expires)
  fi
  if [ "$json" = --json ]; then
    printf '{"api":%s,"name":%s,"expires":%s}\n' "$DCVM_API" "$(json_str "$vm")" "${expires:-null}"
  elif [ -z "$value" ]; then
    echo ""
    ui_kv "VM" "$vm" "Expires" "$([ -n "$expires" ] && date -d "@$expires" '+%Y-%m-%d %H:%M' || echo never)"
    echo ""
  elif [ -n "$expires" ]; then
    ui_done ok "$vm expires $(date -d "@$expires" '+%Y-%m-%d %H:%M')" "then the reaper deletes it, even if protected; renew with: dcvm ttl $vm <duration>"
  else
    ui_done ok "$vm no longer expires"
  fi
}

vm_egress() {
  local vm="$1" value="$2" json="$3" egress
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  if [ -n "$value" ]; then
    egress=$(egress_normalize "$value" 2>/dev/null) ||
      die invalid-argument "The egress must be open, none, or IPv4 addresses or CIDRs separated by commas (at most 32, no /0, no host bits)"
    lock_vm_name "$vm" || return
    [ -f "$(registry_file "$vm")" ] || registry_set "$vm" "owner_uid=0" "owner=root"
    registry_set "$vm" "egress=$egress" || return 1
    # The setting stays on failure: every refresh applies the registry, so a later one finishes the change.
    if ! refresh_vm_filters "$vm"; then
      print_error "$vm's egress is set to $egress, but dcvm's nftables table is not updated yet: that happens at the next filter refresh (run this again, or an admin runs dcvm doctor --fix)" failed
      return 1
    fi
  else
    egress=$(vm_egress_policy "$vm")
  fi
  if [ "$json" = --json ]; then
    printf '{"api":%s,"name":%s,"egress":%s}\n' "$DCVM_API" "$(json_str "$vm")" "$(json_str "$egress")"
  elif [ -z "$value" ]; then
    echo ""
    ui_kv "VM" "$vm" "Egress" "$(egress_text "$egress")"
    echo ""
  else
    ui_done ok "$vm's egress is $egress" "$(egress_text "$egress"); running connections it no longer allows stop at their next packet"
  fi
}

reap_expired() {
  local f vm expires lockfd count=0
  local locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks}
  [ "$DRY_RUN" = true ] || isolation_upkeep
  # Without libvirt every VM looks gone, and its folder and record would be lost.
  virsh list --all --name >/dev/null 2>&1 || {
    print_error "libvirt is not answering, so nothing was reaped; the timer tries again in 5 minutes" libvirt-unavailable
    return "$(error_status libvirt-unavailable)"
  }
  mkdir -p -m 700 "$locks" || return 1
  for f in "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/*; do
    [ -f "$f" ] || continue
    vm=${f##*/}
    ttl_ended "$vm" || continue
    if [ "$DRY_RUN" = true ]; then
      would "delete $vm: its TTL ended $(date -d "@$(registry_get "$vm" expires)" '+%Y-%m-%d %H:%M')"
      continue
    fi
    # Waits past the service's 300 s TMOUT, so a looping user's next question can't take the lock first; checked again under it, so a dcvm ttl renewal meanwhile wins.
    exec {lockfd}>>"$locks/vm-$vm"
    if flock -w 330 "$lockfd" && ttl_ended "$vm" && expires=$(registry_get "$vm" expires) &&
      DCVM_VM_LOCKS="$vm" DCVM_END_REASON=ttl-expired DCVM_ORIGIN=reaper "$SCRIPT_DIR/delete-vm.sh" "$vm" >/dev/null 2>&1; then
      count=$((count + 1))
      log_to_file "/var/log/dcvm-reaper.log" "deleted $vm (ttl ended $(date -d "@$expires" -Is))" 2>/dev/null
    fi
    exec {lockfd}>&-
  done
  [ "$count" -gt 0 ] && echo "dcvm reap: deleted $(plural "$count" VM) whose time ran out"
  return 0
}

# The server writes a creating record only once name, record and folder were free, so an old one without a domain is a dead create.
orphan_record() {
  local vm="$1" names="$2" f created
  f=$(registry_file "$vm") || return 1
  case "$(registry_get "$vm" state)" in
  deleting)
    [ -n "$(find "$f" -mmin +5 2>/dev/null)" ] && echo tombstone
    ;;
  creating)
    grep -qxF -- "$vm" <<<"$names" && return 1
    created=$(registry_get "$vm" created)
    [[ "$created" =~ ^[0-9]+$ ]] || created=$(stat -c %Y "$f" 2>/dev/null) || return 1
    [ $(($(date +%s) - created)) -gt 3600 ] && echo reservation
    ;;
  esac
  return 0
}

sweepable_folder() {
  local dir="$DATACENTER_BASE/vms/$1" real
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  [ ! -L "$dir" ] && [ -d "$dir" ] || return 1
  real=$(realpath -e -- "$dir") && [ "$real" = "$(realpath -e -- "$DATACENTER_BASE/vms")/$1" ] || return 1
  ! folder_in_use_by_domain "$real" && ! folder_in_use_by_domain "$dir"
}

# Only state dcvm wrote goes, each under the VM's lock: flock frees a dead process's lock, so a held one means a live command.
sweep_orphans() {
  local f vm names action lockfd ip ssh_port http_port seen=" "
  local locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}" marks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/orphans}"
  locks=${locks:-/run/dcvm/locks} marks=${marks:-/run/dcvm/orphans}
  names=$(virsh list --all --name 2>/dev/null) || die libvirt-unavailable "libvirt is not answering, so nothing was swept; the timer tries again in 5 minutes"
  [ "$DRY_RUN" = true ] || mkdir -p -m 700 "$locks" "$marks" || return 1
  for f in "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/*; do
    vm=${f##*/}
    [ -f "$f" ] && safe_vm_name "$vm" || continue
    action=$(orphan_record "$vm" "$names") && [ -n "$action" ] || continue
    if [ "$DRY_RUN" = true ]; then
      case "$action" in
      tombstone) would "finish the interrupted delete of $vm" ;;
      reservation) would "release $vm's reservation, left by a create interrupted over an hour ago$(sweepable_folder "$vm" || echo " (its folder stays: a symlink, or a domain uses it)")" ;;
      esac
      continue
    fi
    exec {lockfd}>>"$locks/vm-$vm"
    if flock -n "$lockfd" && names=$(virsh list --all --name 2>/dev/null) && action=$(orphan_record "$vm" "$names"); then
      case "$action" in
      tombstone)
        if DCVM_VM_LOCKS="$vm" DCVM_END_REASON=orphan-swept DCVM_ORIGIN=reaper "$SCRIPT_DIR/delete-vm.sh" "$vm" >/dev/null 2>&1; then
          echo "dcvm reap: finished the interrupted delete of $vm"
          log_to_file "/var/log/dcvm-reaper.log" "finished the interrupted delete of $vm" 2>/dev/null
        fi
        ;;
      reservation)
        if sweepable_folder "$vm"; then
          rm -rf -- "${DATACENTER_BASE:?}/vms/$vm"
          registry_remove "$vm"
          echo "dcvm reap: released $vm's reservation, left by an interrupted create"
          log_to_file "/var/log/dcvm-reaper.log" "released the reservation of $vm (create interrupted)" 2>/dev/null
        else
          print_warning "dcvm reap: kept $vm's reservation: its folder is a symlink, outside $DATACENTER_BASE/vms or used by a domain"
        fi
        ;;
      esac
    fi
    exec {lockfd}>&-
  done
  # A row seen in two runs 30 minutes apart: a create or restore recording its VM is long done by then.
  while read -r vm ip ssh_port http_port; do
    safe_vm_name "$vm" && [[ "$ssh_port $http_port" =~ ^[0-9]+\ [0-9]+$ ]] && valid_ipv4 "$ip" || continue
    grep -qxF -- "$vm" <<<"$names" && continue
    [ "$(registry_get "$vm" state)" != creating ] || continue
    seen+="$vm "
    if [ "$DRY_RUN" = true ]; then
      would "remove the port forwards of $vm ($ssh_port, $http_port $SYM_ARROW $ip): its VM is gone$([ -e "$marks/map-$vm" ] || echo "; first seen now, so a run 30 minutes later does it")"
      continue
    fi
    if [ ! -e "$marks/map-$vm" ]; then
      : >"$marks/map-$vm"
      continue
    fi
    [ -n "$(find "$marks/map-$vm" -mmin +30 2>/dev/null)" ] || continue
    exec {lockfd}>>"$locks/vm-$vm"
    if flock -n "$lockfd" && lock_port_mappings; then
      if names=$(virsh list --all --name 2>/dev/null) && ! grep -qxF -- "$vm" <<<"$names" &&
        [ "$(registry_get "$vm" state)" != creating ] && [ "$(awk -v v="$vm" '$1 == v { print $1, $2, $3, $4; exit }' "$(get_port_mappings_file)")" = "$vm $ip $ssh_port $http_port" ]; then
        cleanup_port_forwarding_for_vm "$ip" "$ssh_port" "$http_port" >/dev/null 2>&1
        drop_port_mapping "$vm"
        rm -f "$marks/map-$vm"
        echo "dcvm reap: removed the port forwards of $vm, whose VM is gone"
        log_to_file "/var/log/dcvm-reaper.log" "removed the port forwards of $vm ($ssh_port, $http_port -> $ip): its VM is gone" 2>/dev/null
      fi
    fi
    [ -z "${PORT_LOCK_FD:-}" ] || exec {PORT_LOCK_FD}>&-
    PORT_LOCK_FD=""
    exec {lockfd}>&-
  done < <(read_port_mappings 2>/dev/null)
  if [ "$DRY_RUN" != true ]; then
    for f in "$marks"/map-*; do
      [ -e "$f" ] && [[ "$seen" != *" ${f##*/map-} "* ]] && rm -f "$f"
    done
  fi
  return 0
}

require_admin() {
  case "$(caller_role)" in
  root | admin) return 0 ;;
  esac
  die denied "This needs a dcvm admin"
}

# Ownership is a UID: VMs left to a removed account would pass to whoever gets its UID next.
# With a name, only records naming another account move (a reused UID); without, all of them.
hand_vms_to_root() {
  local uid="$1" keep="${2:-}" f vm owner n=0
  for f in "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/*; do
    vm=${f##*/}
    [ "$(registry_get "$vm" owner_uid)" = "$uid" ] || continue
    owner=$(registry_get "$vm" owner)
    [ -n "$keep" ] && { [ -z "$owner" ] || [ "$owner" = "$keep" ]; } && continue
    registry_set "$vm" "owner_uid=0" "owner=root" && n=$((n + 1))
  done
  echo "$n"
}

manage_users() {
  require_admin
  local action="${1:-list}" name="${2:-}" member uid n
  case "$action" in
  add)
    [ -n "$name" ] || die invalid-argument "Usage: dcvm user add <user> [--admin]"
    uid=$(id -u "$name" 2>/dev/null) || {
      print_error "No such user: $name"
      return 1
    }
    ensure_dcvm_groups || return 1
    usermod -aG "$DCVM_USER_GROUP" "$name" || return 1
    n=0
    [ "$uid" != 0 ] && n=$(hand_vms_to_root "$uid" "$name")
    if [ "$n" -gt 0 ]; then
      print_warning "$(plural "$n" VM) of an earlier account with UID $uid moved to root"
      refresh_vm_filters || print_warning "Could not update the VMs' network filters: dcvm doctor --fix"
    fi
    if [ "${3:-}" = --admin ]; then
      usermod -aG "$DCVM_ADMIN_GROUP" "$name" || return 1
      # Admins' VMs are open to the host and the LAN whatever limits.conf says.
      [ "$uid" = 0 ] || ! grep -qsx "owner_uid=$uid" "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/* || refresh_vm_filters ||
        print_warning "Could not update the VMs' network filters: dcvm doctor --fix"
      ui_done ok "$name is a dcvm admin" "admins can do everything root can; it takes effect at their next login"
    else
      ui_done ok "$name can use dcvm" "their own VMs only; it takes effect at their next login"
    fi
    ;;
  remove)
    [ -n "$name" ] || die invalid-argument "Usage: dcvm user remove <user>"
    member=false
    gpasswd -d "$name" "$DCVM_ADMIN_GROUP" >/dev/null 2>&1 && member=true
    gpasswd -d "$name" "$DCVM_USER_GROUP" >/dev/null 2>&1 && member=true
    if [ "$member" = false ]; then
      print_error "$name is not a dcvm user"
      return 1
    fi
    n=0
    uid=$(id -u "$name" 2>/dev/null) && [ "$uid" != 0 ] && n=$(hand_vms_to_root "$uid")
    [ "$n" -eq 0 ] || refresh_vm_filters || print_warning "Could not update the VMs' network filters: dcvm doctor --fix"
    ui_done ok "$name can no longer use dcvm" "$(plural "$n" VM) of theirs moved to root; dcvm owner <vm> <user> hands them to someone else"
    ;;
  list)
    [ $# -le 1 ] || die invalid-argument "Usage: dcvm user list"
    {
      printf 'USER\tROLE\tVMS\n'
      for member in $(getent group "$DCVM_USER_GROUP" "$DCVM_ADMIN_GROUP" | cut -d: -f4 | tr ',' '\n' | sort -u); do
        [ -n "$member" ] || continue
        printf '%s\t%s\t%s\n' "$member" \
          "$(id -nG "$member" 2>/dev/null | tr ' ' '\n' | grep -qx "$DCVM_ADMIN_GROUP" && echo admin || echo user)" \
          "$(grep -l "^owner_uid=$(id -u "$member" 2>/dev/null)$" "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/* 2>/dev/null | wc -l)"
      done
    } | ui_table
    ;;
  *) die invalid-argument "Usage: dcvm user add <user> [--admin] | remove <user> | list" ;;
  esac
}

set_owner() {
  require_admin
  local vm="$1" name="$2" uid
  if ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    no_such_vm "$vm"
  fi
  uid=$(id -u "$name" 2>/dev/null) || {
    print_error "No such user: $name"
    return 1
  }
  # The server serves only group members, so anyone else could never reach the VM.
  if [ "$uid" != 0 ] && ! id -nG "$name" 2>/dev/null | tr ' ' '\n' | grep -qxE "$DCVM_USER_GROUP|$DCVM_ADMIN_GROUP"; then
    print_error "$name is not a dcvm user; first: dcvm user add $name"
    return 1
  fi
  registry_set "$vm" "owner_uid=$uid" "owner=$name"
  refresh_vm_filters || print_warning "Could not update the VMs' network filters: dcvm doctor --fix"
  ui_done ok "$vm now belongs to $name" "its existing backups stay with their owner"
  echo -e "      ${DIM}The VM still holds only the previous owner's SSH key: $name logs in with the VM's password (dcvm console $vm) and adds their key to ~/.ssh/authorized_keys.${NC}"
}

usage() {
  case "$1" in
  info) echo "Usage: dcvm info <vm> [--json]     State, IP, login user, owner, resources, expiry, readiness" ;;
  wait) echo "Usage: dcvm wait <vm> [--ready] [--timeout <1-3600>] [--json]    Wait until SSH answers and first-boot setup has finished (default 600 s); exits 1 on timeout or a stopped VM" ;;
  whoami) echo "Usage: dcvm whoami [--json]        Your dcvm user and role (root, admin or user)" ;;
  protect | unprotect) echo "Usage: dcvm protect <vm> | dcvm unprotect <vm>    A protected VM refuses delete and restore" ;;
  share | unshare) echo "Usage: dcvm share <vm> | dcvm unshare <vm>    Let every user's VMs connect to it, or only its owner's (the default)" ;;
  ttl) echo "Usage: dcvm ttl <vm> [<90m|2h|3d>|off] [--json]    Show the VM's expiry, renew it from now, or remove it; the reaper deletes the VM then, even if protected" ;;
  egress) echo "Usage: dcvm egress <vm> [open|none|<CIDR>[,<CIDR>...]] [--json]    Show or set where the VM may connect past this host: anywhere (open, the default), nowhere (none), or only these IPv4 networks" ;;
  reap) echo "Usage: dcvm reap [-n|--dry-run]   Delete VMs whose TTL has passed, protected or not; finish interrupted deletes, release dead creates, remove port forwards of gone VMs (admins; the timer runs it every 5 minutes; -n only shows what it would do)" ;;
  user) echo "Usage: dcvm user add <user> [--admin] | remove <user> | list    Who may use dcvm without root (admins)" ;;
  owner) echo "Usage: dcvm owner <vm> <user>     Hand a VM to another user (admins)" ;;
  esac
}

main() {
  local cmd="$1"
  shift
  if [ "${1:-}" = --help ]; then
    usage "$cmd"
    exit 0
  fi
  load_dcvm_config
  case "$cmd" in
  whoami)
    [ $# -le 1 ] && [ "${1:---json}" = --json ] || die invalid-argument "Usage: dcvm whoami [--json]"
    show_whoami "$@"
    ;;
  info)
    local a args=() json=""
    for a in "$@"; do
      if [ "$a" = --json ]; then json=--json; else args+=("$a"); fi
    done
    [ ${#args[@]} -eq 1 ] || die invalid-argument "Usage: dcvm info <vm> [--json]"
    show_info "${args[0]}" "$json"
    ;;
  wait)
    local args=() json="" timeout=600
    while [ $# -gt 0 ]; do
      case "$1" in
      --json) json=--json ;;
      --ready) ;;
      --timeout)
        [ $# -ge 2 ] || die invalid-argument "Usage: dcvm wait <vm> [--ready] [--timeout <1-3600>] [--json]"
        timeout=$2
        shift
        ;;
      --timeout=*) timeout=${1#*=} ;;
      -*) die invalid-argument "Usage: dcvm wait <vm> [--ready] [--timeout <1-3600>] [--json]" ;;
      *) args+=("$1") ;;
      esac
      shift
    done
    [ ${#args[@]} -eq 1 ] || die invalid-argument "Usage: dcvm wait <vm> [--ready] [--timeout <1-3600>] [--json]"
    [[ "$timeout" =~ ^[1-9][0-9]{0,3}$ ]] && [ "$timeout" -le 3600 ] || die invalid-argument "--timeout is a number of seconds from 1 to 3600"
    wait_ready "${args[0]}" "$timeout" "$json"
    ;;
  protect | unprotect | share | unshare)
    [ $# -eq 1 ] || die invalid-argument "Usage: dcvm $cmd <vm>"
    case "$cmd" in
    protect) set_protected "$1" 1 ;;
    unprotect) set_protected "$1" 0 ;;
    share) set_shared "$1" 1 ;;
    unshare) set_shared "$1" 0 ;;
    esac
    ;;
  ttl)
    local a args=() json=""
    for a in "$@"; do
      if [ "$a" = --json ]; then json=--json; else args+=("$a"); fi
    done
    if [ ${#args[@]} -lt 1 ] || [ ${#args[@]} -gt 2 ]; then
      die invalid-argument "Usage: dcvm ttl <vm> [<90m|2h|3d>|off] [--json]"
    fi
    vm_ttl "${args[0]}" "${args[1]:-}" "$json"
    ;;
  egress)
    local a args=() json=""
    for a in "$@"; do
      if [ "$a" = --json ]; then json=--json; else args+=("$a"); fi
    done
    if [ ${#args[@]} -lt 1 ] || [ ${#args[@]} -gt 2 ]; then
      die invalid-argument "Usage: dcvm egress <vm> [open|none|<CIDR>[,<CIDR>...]] [--json]"
    fi
    vm_egress "${args[0]}" "${args[1]:-}" "$json"
    ;;
  reap)
    parse_dry_run "$@"
    [ ${#ARGS[@]} -eq 0 ] || die invalid-argument "Usage: dcvm reap [-n|--dry-run]"
    require_admin
    dry_run_title
    reap_expired || exit
    sweep_orphans
    ;;
  user) manage_users "$@" ;;
  owner)
    [ $# -eq 2 ] || die invalid-argument "Usage: dcvm owner <vm> <user>"
    set_owner "$1" "$2"
    ;;
  esac
}

main "$@"
