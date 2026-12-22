#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

show_enhanced_console() {
  local host rows
  host=$(get_host_ip)
  rows=$(read_port_mappings 2>/dev/null | while read -r vm ip ssh_port http_port; do
    [ -n "$vm" ] && vm_visible "$vm" && printf '%s\t%s\t%s\t%s\n' "$vm" "ssh -p $ssh_port $(vm_login "$vm" | grep . || echo '<user>')@$host" "http://$host:$http_port" "dcvm console $vm"
  done)
  if [ -z "$rows" ]; then
    print_warning "No port mappings yet. Run: $(ports_hint)"
    return 0
  fi
  ui_title "Access" "from other machines, through host $host"
  printf 'VM\tSSH\tHTTP\tCONSOLE\n%s\n' "$rows" | ui_table
  echo -e "  ${DIM}Exit a console with Ctrl+]${NC}"
  echo ""
}

vms_in_state() {
  virsh list --all --name 2>/dev/null | while read -r vm; do
    [ -n "$vm" ] && is_vm_in_network "$vm" || continue
    case " $* " in *" $(get_vm_state "$vm") "*) echo "$vm" ;; esac
  done
}

# A backup or restore holds the VM's lock while it copies the disk; starting or stopping the VM then would spoil the copy.
lock_or_skip() {
  lock_vm_name "$1" 5 2>/dev/null && return 0
  ui_step warn "$1" "skipped: another dcvm command is working on it; try again when it is done"
  return 1
}

run_on_vms() {
  local title="$1" action="$2" label="$3" vms="$4" vm ok=0 n
  RUN_ON_VMS_OK=""
  n=$(grep -c . <<<"$vms" || true)
  ui_title "$title" "$(plural "$n" VM)"
  while read -r vm; do
    [ -n "$vm" ] || continue
    lock_or_skip "$vm" || continue
    if [ "$action" = start ] && ! prepare_vm_disk "$vm" "$vm"; then
      ui_step fail "$vm" "not started (base image, see above)"
      continue
    fi
    if { [ "$action" = shutdown ] && request_shutdown "$vm" 2>/dev/null; } || { [ "$action" != shutdown ] && virsh "$action" "$vm" >/dev/null 2>&1; }; then
      ui_step ok "$vm" "$label"
      ok=$((ok + 1))
      RUN_ON_VMS_OK+="$vm"$'\n'
    else
      ui_step fail "$vm" "virsh $action failed"
      [ "$action" = start ] && explain_failure "$vm"
    fi
  done <<<"$vms"
  return $((n - ok > 0))
}

STOP_TIMEOUT=120

stop_failed() {
  local state
  state=$(get_vm_state "$1")
  [ "$state" = running ] && state="still running after ${STOP_TIMEOUT}s" || state="$state, not off"
  echo "$state; power it off: dcvm stop $1 --force"
}

# Restarts a running VM. When its disk has to change (see prepare_vm_disk),
# it shuts down and starts again instead of rebooting in place, as the disk
# only changes while the VM is off; if it does not shut down within 90 s, it
# reboots in place and keeps its disk as it is.
restart_vm() {
  local vm="$1" i
  if vm_disk_outdated "$vm"; then
    virsh shutdown "$vm" >/dev/null 2>&1
    for ((i = 0; i < 45; i++)); do
      [ "$(get_vm_state "$vm")" = "shut off" ] && break
      sleep 2
    done
    if [ "$(get_vm_state "$vm")" = "shut off" ]; then
      prepare_vm_disk "$vm" "$vm" || return 1
      virsh start "$vm" >/dev/null 2>&1
      return
    fi
    ui_step warn "$vm" "did not shut down in 90s; rebooting without moving its base image"
  fi
  virsh reboot "$vm" >/dev/null 2>&1
}

# Users forward their own VMs one at a time; ports setup is for admins.
ports_hint() {
  if [ "$(caller_role)" = user ]; then echo "dcvm network ports add ${1:-<vm>}"; else echo "dcvm network ports setup"; fi
}

explain_failure() {
  "$SCRIPT_DIR/../utils/doctor.sh" --quiet --fast --only host,network,vms --vm "$1" || true
}

not_found() {
  print_error "VM '$1' does not exist"
  local vms
  vms=$(list_datacenter_vm_names | paste -sd, - | sed 's/,/, /g')
  echo -e "  ${DIM}dcvm VMs: ${vms:-none}${NC}"
}

start_vms() {
  local target="$1"

  if [ "$target" = --all ]; then
    local vms rc=0
    vms=$(vms_in_state "shut off")
    if [ -z "$vms" ]; then
      echo ""
      echo -e "  ${DIM}All dcvm VMs are already running.${NC}"
      echo ""
      return 0
    fi
    run_on_vms "Starting VMs" start "started" "$vms" || rc=1
    if read_port_mappings 2>/dev/null | awk -v vms=" $(tr '\n' ' ' <<<"$vms")" 'index(vms, " " $1 " ") { f = 1 } END { exit !f }'; then
      echo -e "  ${DIM}They boot in under a minute; their port forwards: dcvm network ports show${NC}"
    else
      echo -e "  ${DIM}They boot in under a minute; then $(ports_hint) makes them reachable from other machines.${NC}"
    fi
    echo ""
    return $rc
  else
    if ! check_vm_exists "$target"; then
      not_found "$target"
      return 1
    fi

    if virsh list | grep -q " $target .*running"; then
      echo -e "${DIM}${SYM_DOT}${NC} $target is already running"
    elif virsh list --all | grep -q " $target .*shut"; then
      prepare_vm_disk "$target" || return 1
      if virsh start "$target" >/dev/null; then
        print_success "$target started"
        if read_port_mappings 2>/dev/null | awk -v vm="$target" '$1 == vm { f = 1 } END { exit !f }'; then
          echo -e "  ${DIM}It boots in under a minute; its port forwards: dcvm network ports show${NC}"
        else
          echo -e "  ${DIM}It boots in under a minute; then $(ports_hint "$target") makes it reachable from other machines.${NC}"
        fi
      else
        print_error "Failed to start VM '$target'"
        explain_failure "$target"
        return 1
      fi
    else
      print_warning "VM '$target' is in unknown state"
    fi
  fi
}

stop_vms() {
  local target="$1" force="${2:-false}"

  if [ "$target" = --all ]; then
    local vms rc=0
    vms=$(vms_in_state running)
    if [ -z "$vms" ]; then
      echo ""
      echo -e "  ${DIM}No dcvm VMs are running.${NC}"
      echo ""
      return 0
    fi
    run_on_vms "Stopping VMs" shutdown "shutting down" "$vms" || rc=1
    local vm w=0 stuck=0
    UI_INTERRUPTED="Stopped waiting; the VMs are still shutting down (dcvm list)"
    # One wait for all: a VM still booting at the end of the list gets its request again too.
    # shellcheck disable=SC2046 # one VM per word
    [ -z "$RUN_ON_VMS_OK" ] || ui_run "Shutting down" wait_shut_off "$STOP_TIMEOUT" $(printf '%s\n' "$RUN_ON_VMS_OK") || w=$?
    [ "$w" != 130 ] || die interrupted "$UI_INTERRUPTED"
    while read -r vm; do
      [ -n "$vm" ] || continue
      [ "$(get_vm_state "$vm")" = "shut off" ] || { ui_step fail "$vm" "$(stop_failed "$vm")" && stuck=$((stuck + 1)); }
    done <<<"$RUN_ON_VMS_OK"
    UI_INTERRUPTED=""
    [ "$stuck" = 0 ] || rc=1
    [ "$stuck" != 0 ] || [ -z "$RUN_ON_VMS_OK" ] || echo -e "  ${DIM}They are off.${NC}"
    echo ""
    return $rc
  else
    if ! check_vm_exists "$target"; then
      not_found "$target"
      return 1
    fi

    if [ "$force" = true ] && [ "$(get_vm_state "$target")" != "shut off" ]; then
      if virsh destroy "$target" >/dev/null; then
        print_success "$target is off (forced)"
      else
        print_error "Failed to force off VM '$target'"
        return 1
      fi
    elif virsh list | grep -q " $target .*running"; then
      if ! request_shutdown "$target"; then
        print_error "Failed to stop VM '$target'"
        return 1
      fi
      local w=0
      UI_INTERRUPTED="Stopped waiting; $target is still shutting down (dcvm info $target)"
      ui_run "Shutting down" wait_shut_off "$STOP_TIMEOUT" "$target" || w=$?
      [ "$w" != 130 ] || die interrupted "$UI_INTERRUPTED"
      UI_INTERRUPTED=""
      if [ "$w" != 0 ]; then
        print_error "$target is $(stop_failed "$target")" failed
        return 1
      fi
      print_success "$target is off"
    else
      echo -e "${DIM}${SYM_DOT}${NC} $target is not running"
    fi
  fi
}

restart_vms() {
  local target="$1"

  if [ "$target" = --all ]; then
    local running stopped rc=0
    running=$(vms_in_state running)
    stopped=$(vms_in_state "shut off")
    if [ -z "$running$stopped" ]; then
      echo ""
      echo -e "  No dcvm VMs yet. Create one: ${CYAN}dcvm create myvm${NC}"
      echo ""
      return 0
    fi
    ui_title "Restarting VMs"
    local vm
    while read -r vm; do
      [ -n "$vm" ] || continue
      lock_or_skip "$vm" || { rc=1 && continue; }
      if restart_vm "$vm"; then ui_step ok "$vm" "restarting"; else ui_step fail "$vm" "restart failed" && rc=1; fi
    done <<<"$running"
    while read -r vm; do
      [ -n "$vm" ] || continue
      lock_or_skip "$vm" || { rc=1 && continue; }
      if prepare_vm_disk "$vm" "$vm" && virsh start "$vm" >/dev/null 2>&1; then ui_step ok "$vm" "was off, started"; else ui_step fail "$vm" "not started" && rc=1; fi
    done <<<"$stopped"
    echo -e "  ${DIM}They boot in under a minute; then $(ports_hint) makes them reachable from other machines.${NC}"
    echo ""
    return $rc
  else
    if ! check_vm_exists "$target"; then
      not_found "$target"
      return 1
    fi

    if virsh list | grep -q " $target .*running"; then
      if restart_vm "$target"; then
        print_success "$target is restarting"
      else
        print_error "Failed to restart VM '$target'"
        explain_failure "$target"
      fi
    elif virsh list --all | grep -q " $target .*shut"; then
      prepare_vm_disk "$target" || return 1
      if virsh start "$target" >/dev/null; then
        print_success "$target was stopped; started it"
      else
        print_error "Failed to start VM '$target'"
      fi
    else
      print_warning "VM '$target' is in unknown state"
    fi
  fi
}

show_vm_table() {
  local vm state ip vcpu mem owner total=0 running=0 others=0 json="${1:-}"
  local rows
  virsh_snapshot
  if ! virsh list --all --name >/dev/null 2>&1; then
    print_error "libvirt is not answering (virsh list failed); an admin can check: dcvm doctor" libvirt-unavailable
    return "$(error_status libvirt-unavailable)"
  fi
  rows=$(
    printf 'NAME\tOWNER\tSTATE\tIP\tVCPU\tMEMORY\n'
    while read -r vm; do
      [ -n "$vm" ] && is_vm_in_network "$vm" || continue
      state=$(get_vm_state "$vm")
      ip=""
      if [ "$state" = running ]; then
        ip=$(get_vm_ip "$vm") || ip=""
      fi
      owner=$(registry_get "$vm" owner)
      read -r vcpu mem < <(virsh dominfo "$vm" 2>/dev/null | awk '/^CPU\(s\)/ { c = $2 } /^Max memory/ { m = $3 } END { print c, int(m / 1024) }')
      printf '%s\t%s\t%s\t%s\t%s\t%s MB\n' "$vm" "${owner:-root}" "$state" "$ip" "$vcpu" "$mem"
    done < <(virsh list --all --name 2>/dev/null)
  )
  if [ "$json" = --json ]; then
    awk -F'\t' -v api="$DCVM_API" 'NR > 1 { sub(/ MB$/, "", $6); printf "%s{\"api\":%s,\"name\":\"%s\",\"owner\":\"%s\",\"state\":\"%s\",\"ip\":%s,\"vcpus\":%s,\"memory_mb\":%s}", (n++ ? "," : "["), api, $1, $2, $3, ($4 == "" ? "null" : "\"" $4 "\""), ($5 == "" ? "null" : $5), ($6 == "" ? "null" : $6) } END { print (n ? "]" : "[]") }' <<<"$rows"
    return 0
  fi
  total=$(($(echo "$rows" | grep -c .) - 1))
  running=$(echo "$rows" | awk -F'\t' 'NR > 1 && $3 == "running"' | grep -c . || true)
  [ "$(caller_role)" = user ] || others=$(($(virsh list --all --name 2>/dev/null | grep -c .) - total))
  echo ""
  if [ "$total" -eq 0 ]; then
    echo -e "  No dcvm VMs yet. Create one: ${CYAN}dcvm create myvm${NC}"
  else
    if [ "$(caller_role)" = user ]; then
      cut -f1,3- <<<"$rows" | ui_table
    else
      echo "$rows" | ui_table
    fi
    echo ""
    echo -e "  ${DIM}$(plural "$total" VM) on $NETWORK_NAME ${SYM_DOT} $running running$([ "$others" -gt 0 ] && echo " ${SYM_DOT} $(plural "$others" "other libvirt VM") not shown (virsh list --all)")${NC}"
  fi
  echo ""
}

show_enhanced_status() {
  local summary line found
  # Doctor's checks take longer than the table, so they start first.
  [ "$(caller_role)" = user ] || exec {summary}< <("$SCRIPT_DIR/../utils/doctor.sh" --summary)
  show_vm_table
  # Users see only their own VMs and forwards; the host's network is an admin's view.
  if [ "$(caller_role)" != user ]; then
    if virsh net-list 2>/dev/null | grep -q " $NETWORK_NAME .*active"; then
      ui_step ok "Network" "$NETWORK_NAME active, ${NETWORK_SUBNET:-10.10.10}.0/24, bridge $BRIDGE_NAME"
    else
      ui_step fail "Network" "$NETWORK_NAME is not active (dcvm network start)"
    fi
  fi
  local n
  n=$(read_port_mappings 2>/dev/null | while read -r vm _; do vm_visible "$vm" && echo "$vm"; done | grep -c . || true)
  if [ "${n:-0}" -gt 0 ]; then
    ui_step ok "Port forwards" "$(plural "$n" VM) (dcvm network ports show)"
  else
    ui_step skip "Port forwards" "none ($(ports_hint))"
  fi
  if [ -n "${summary:-}" ]; then
    # Doctor writes to a pipe here, so without colors.
    line=$(cat <&"$summary")
    found=${line%%  *}
    [ -z "$line" ] || echo -e "${YELLOW}${found:0:1}${NC}${found:1}  ${DIM}${line#*  }${NC}"
  fi
  echo ""
}

usage() {
  ui_help <<EOF
dcvm list | status | start | stop | restart | console

Usage:
  dcvm list [--json]          VMs with state, IP, vCPU and memory (and owner, for admins)
  dcvm status                 The same, plus port forwards (and the network, for admins)
  dcvm start <vm> | --all     Start one VM, or every dcvm VM (yours, without root)
  dcvm stop <vm> | --all      Shut down one VM, or every dcvm VM, and wait until off (${STOP_TIMEOUT}s at most)
  dcvm stop <vm> --force      Power off a VM whose guest ignores the shutdown request
  dcvm restart <vm> | --all   Restart one VM, or every dcvm VM
  dcvm console [vm]           Serial console of a VM (exit with Ctrl+]); without a name, access hints
EOF
}

main() {
  if [ "${2:-}" = --help ]; then
    usage
    exit 0
  fi
  load_dcvm_config

  case $1 in
  start | stop | restart)
    local cmd=$1 force=false every=false a args=()
    shift
    for a in "$@"; do
      if [ "$a" = --force ] && [ "$cmd" = stop ]; then
        force=true
      elif [ "$a" = --all ]; then
        every=true
      else
        args+=("$a")
      fi
    done
    local n=${#args[@]}
    [ "$every" = true ] && n=$((n + 1))
    # An empty name (an unset variable) must not fall through to --all.
    if [ "$n" -ne 1 ] || [[ "${args[0]:-}" == -* ]] || { [ "$every" = false ] && [ -z "${args[0]}" ]; } ||
      { [ "$force" = true ] && [ "$every" = true ]; }; then
      die invalid-argument "Usage: dcvm $cmd <vm> | --all$([ "$cmd" = stop ] && echo ", or dcvm stop <vm> --force")"
    fi
    if [ "$every" = false ] && safe_vm_name "${args[0]}"; then
      lock_vm_name "${args[0]}" || exit
    fi
    "${cmd}_vms" "${args[0]:---all}" "$force"
    ;;
  status)
    [ $# -le 1 ] || die invalid-argument "Usage: dcvm status (one VM: dcvm info $2)"
    show_enhanced_status
    ;;
  list)
    [ $# -le 2 ] && [ "${2:---json}" = --json ] || die invalid-argument "Usage: dcvm list [--json]"
    show_vm_table "${2:-}"
    ;;
  console)
    if [ -z "${2:-}" ]; then
      show_enhanced_console
    elif check_vm_exists "$2"; then
      case "$(get_vm_state "$2")" in
      running) ;;
      "shut off") print_error "$2 is shut off; start it first: dcvm start $2" && exit 1 ;;
      *) print_error "$2 is $(get_vm_state "$2"), not running (dcvm info $2)" && exit 1 ;;
      esac
      [ -t 0 ] || { print_error "dcvm console needs a terminal (without one: dcvm exec $2 <command>)" && exit 1; }
      echo -e "${DIM}Connected to $2's serial console. Exit with Ctrl+]${NC}"
      exec virsh console "$2"
    else
      not_found "$2"
      exit 1
    fi
    ;;
  *) die invalid-argument "Unknown command: $1 (dcvm help lists the commands)" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
