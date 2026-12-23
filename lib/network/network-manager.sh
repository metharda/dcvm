#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

network_state() {
  virsh net-list 2>/dev/null | grep -q " $NETWORK_NAME .*active" && echo active || echo inactive
}

network_kv() {
  local subnet="${NETWORK_SUBNET:-10.10.10}" autostart fwd
  autostart=$(virsh net-info "$NETWORK_NAME" 2>/dev/null | awk -F': *' '/^Autostart/ { print tolower($2) }')
  fwd=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)
  ui_kv "Subnet" "$subnet.0/24, gateway $subnet.1, DHCP $subnet.10-$subnet.200" \
    "Bridge" "$BRIDGE_NAME$(ip -br link show "$BRIDGE_NAME" >/dev/null 2>&1 || echo " (missing)")" \
    "Autostart" "${autostart:-unknown}" \
    "Forwarding" "$([ "$fwd" = 1 ] && echo on || echo "off (dcvm network ip-forwarding on)")"
}

network_title() {
  local state
  state=$(network_state)
  if ! virsh net-info "$NETWORK_NAME" >/dev/null 2>&1; then
    ui_title "Network" "$NETWORK_NAME not found"
    print_error "$NETWORK_NAME does not exist; re-run the installer with --network-only"
    return 1
  fi
  ui_title "Network" "$NETWORK_NAME ${SYM_DOT} $([ "$state" = active ] && echo "${SYM_RUN} active" || echo "${SYM_STOP} inactive")"
}

cmd_show() {
  network_title || return 1
  network_kv

  ui_section "DHCP leases"
  leases_table

  local static_dir="${DATACENTER_BASE:-/srv/datacenter}/config/network" f rows=""
  for f in "$static_dir"/*.conf; do
    [ -f "$f" ] || continue
    rows+=$(awk -F= -v vm="$(basename "$f" .conf)" '{ gsub(/"/, "", $2); v[$1] = $2 } END { printf "%s\t%s\t%s\t%s\n", vm, v["IP"], v["ASSIGNED_AT"], (v["SOURCE"] ? v["SOURCE"] : "static") }' "$f")$'\n'
  done
  ui_section "Static IPs"
  if [ -n "$rows" ]; then
    printf 'VM\tIP\tASSIGNED\tSOURCE\n%s' "$rows" | ui_table
  else
    echo -e "  ${DIM}none${NC}"
  fi

  local port_file rules
  port_file=$(get_port_mappings_file)
  rules=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -cE -- '--dport (22[2-9][0-9]|8[01][0-9][0-9]) .*-j DNAT' || true)
  ui_section "Port forwards" "$([ "$rules" -gt 0 ] && echo "$(plural "$rules" "DNAT rule") active")"
  if [ -f "$port_file" ] && [ -n "$(read_port_mappings)" ]; then
    {
      printf 'VM\tIP\tSSH PORT\tHTTP PORT\tPING\tSSH\tHTTP\n'
      read_port_mappings | while read -r vm ip ssh_port http_port; do
        [ -n "$vm" ] || continue
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$vm" "$ip" "$ssh_port" "$http_port" \
          "$(check_ping "$ip" && echo "$SYM_OK" || echo "$SYM_FAIL")" \
          "$(check_port_forward "$ssh_port" "$ip" 22 && echo "$SYM_OK" || echo "$SYM_FAIL")" \
          "$(check_port_forward "$http_port" "$ip" 80 && echo "$SYM_OK" || echo "$SYM_FAIL")"
      done
    } | ui_table
    echo -e "  ${DIM}$SYM_OK rules in place and the VM port answers ${SYM_DOT} saved in $port_file${NC}"
  else
    echo -e "  ${DIM}none (dcvm network ports setup)${NC}"
  fi
  echo ""
}

cmd_status() {
  network_title || return 1
  network_kv
  local addr
  addr=$(ip -br addr show "$BRIDGE_NAME" 2>/dev/null | awk '{ $1 = ""; $2 = ""; sub(/^ +/, ""); print }' || true)
  ui_kv "Address" "${addr:-none}"
  echo ""
}

dry_network() {
  local state
  if ! virsh net-info "$NETWORK_NAME" >/dev/null 2>&1; then
    print_error "$NETWORK_NAME does not exist; re-run the installer with --network-only"
    return 1
  fi
  state=$(network_state)
  case "$1:$state" in
  start:active | stop:inactive)
    ui_done fail "$NETWORK_NAME would not $1" "already $state"
    echo ""
    return 1
    ;;
  esac
  [ "$1" = start ] || [ "$state" = inactive ] || would "run: virsh net-destroy $NETWORK_NAME (its VMs lose the network)"
  [ "$1" = stop ] || would "run: virsh net-start $NETWORK_NAME"
  echo ""
}

network_up() {
  local left
  left=$(detached_taps | awk '{ print $1 }' | sort -u | paste -sd, - | sed 's/,/, /g')
  if [ -n "$left" ]; then
    ui_done warn "$NETWORK_NAME $1" "still without network: $left (dcvm doctor shows why)"
  else
    ui_done ok "$NETWORK_NAME $1" "running VMs are back on it"
  fi
}

cmd_start() {
  no_args "dcvm network start" "$@"
  if [ "$DRY_RUN" = true ]; then
    dry_network start
    return
  fi
  if start_dcvm_network; then
    network_up started
  else
    ui_done fail "$NETWORK_NAME did not start" "$(network_state)"
    return 1
  fi
  echo ""
}
cmd_stop() {
  no_args "dcvm network stop" "$@"
  if [ "$DRY_RUN" = true ]; then
    dry_network stop
    return
  fi
  if virsh net-destroy "$NETWORK_NAME" >/dev/null 2>&1; then
    ui_done ok "$NETWORK_NAME stopped" "VMs on it have no network until it starts again"
  else
    ui_done fail "$NETWORK_NAME did not stop" "$(network_state)"
    return 1
  fi
  echo ""
}
cmd_restart() {
  no_args "dcvm network restart" "$@"
  if [ "$DRY_RUN" = true ]; then
    dry_network restart
    return
  fi
  virsh net-destroy "$NETWORK_NAME" >/dev/null 2>&1 || true
  sleep 1
  if start_dcvm_network; then
    network_up restarted
  else
    ui_done fail "$NETWORK_NAME did not start again" "dcvm network start"
    return 1
  fi
  echo ""
}

cmd_leases() {
  ui_title "DHCP leases" "$NETWORK_NAME"
  leases_table
  ui_section "Lease file"
  local f="/var/lib/libvirt/dnsmasq/${BRIDGE_NAME}.status"
  ui_kv "status" "$f $([ -f "$f" ] && echo "($(wc -l <"$f") lines)" || echo "(not found)")"
  echo ""
}

cmd_bridge() {
  ui_title "Bridge" "$BRIDGE_NAME"
  local addr pid
  addr=$(ip -br addr show "$BRIDGE_NAME" 2>/dev/null | awk '{ $1 = ""; sub(/^ +/, ""); print }' || true)
  pid=$(pgrep -f "dnsmasq.*/${NETWORK_NAME}.conf" | head -1 || true)
  ui_kv "Address" "${addr:-bridge not found}" "dnsmasq" "$([ -n "$pid" ] && echo "running, pid $pid" || echo "not running")"
  ui_section "Routes"
  ip route show | sed 's/^/  /'
  echo ""
}

cmd_ip_forwarding() {
  local action="${1:-show}"
  [ $# -le 1 ] || die invalid-argument "Usage: dcvm network ip-forwarding [on|off|show] [--dry-run]"
  if [ "$DRY_RUN" = true ]; then
    case "$action" in
    on | enable)
      would "set net.ipv4.ip_forward to 1"
      ip_forwarding_persisted || would "write /etc/sysctl.d/90-dcvm.conf"
      echo ""
      return 0
      ;;
    off | disable)
      would "set net.ipv4.ip_forward to 0 (VMs lose internet access and port forwards stop working)"
      [ ! -f /etc/sysctl.d/90-dcvm.conf ] || would "remove /etc/sysctl.d/90-dcvm.conf"
      echo ""
      return 0
      ;;
    esac
  fi
  case "$action" in
  on | enable)
    enable_ip_forwarding || {
      print_error "Failed to enable ip_forward"
      exit 1
    }
    ui_done ok "IP forwarding on" "persisted in /etc/sysctl.d/90-dcvm.conf"
    ;;
  off | disable)
    if ! echo 0 >/proc/sys/net/ipv4/ip_forward || ! rm -f /etc/sysctl.d/90-dcvm.conf; then
      print_error "Failed to disable ip_forward"
      exit 1
    fi
    local v src
    read -r v src < <(ip_forward_at_boot)
    if [ "$v" = 1 ]; then
      ui_done warn "IP forwarding off until reboot" "${src:-a sysctl file} turns it on at boot"
    else
      ui_done warn "IP forwarding off" "VMs lose internet access and port forwards stop working"
    fi
    ;;
  show)
    local v
    v=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)
    echo ""
    ui_kv "Forwarding" "$([ "$v" = 1 ] && echo on || echo off) (net.ipv4.ip_forward = $v)"
    ;;
  *) die invalid-argument "Usage: dcvm network ip-forwarding [on|off|show] [--dry-run]" ;;
  esac
  echo ""
}

cmd_config() {
  ui_title "Configuration" "/etc/dcvm-install.conf"
  ui_kv "Base" "$DATACENTER_BASE" "Network" "$NETWORK_NAME" "Bridge" "$BRIDGE_NAME" \
    "Subnet" "${NETWORK_SUBNET:-10.10.10}.0/24" "Host IP" "$(get_host_ip)"
  echo ""
}

stop_for_vnc_change() {
  local vm_name="$1" confirm count=0
  virsh list | grep -q " $vm_name .*running" || return 0
  if [ ! -t 0 ]; then
    print_error "$vm_name is running; stop it first (dcvm stop $vm_name; --force if it does not shut down)"
    return 1
  fi
  confirm_action "$vm_name is running and has to stop for this. Stop it now?" || return 130
  virsh shutdown "$vm_name" >/dev/null 2>&1 || true
  while virsh list | grep -q " $vm_name .*running" && [ $count -lt 30 ]; do
    sleep 2
    count=$((count + 1))
  done
  virsh list | grep -q " $vm_name .*running" && virsh destroy "$vm_name" >/dev/null 2>&1
  ui_step ok "Stopped" "$vm_name"
}

cmd_vnc() {
  local action="${1:-}"
  local vm_name="${2:-}"

  if [ -z "$action" ] || [ -z "$vm_name" ] || [ $# -gt 2 ]; then
    print_error "Usage: dcvm network vnc <enable|disable|status> <vm_name>" invalid-argument
    exit "$(error_status invalid-argument)"
  fi
  case "$action" in
  enable | disable | status) ;;
  *)
    print_error "Unknown action: $action" invalid-argument
    echo "Usage: dcvm network vnc <enable|disable|status> <vm_name>"
    return "$(error_status invalid-argument)"
    ;;
  esac

  if ! check_vm_exists "$vm_name"; then
    print_error "VM '$vm_name' does not exist"
    return 1
  fi

  local has_vnc tmp_xml
  # VNC only: a SPICE display is not VNC, and disable must leave it alone.
  has_vnc=$(virsh dumpxml "$vm_name" 2>/dev/null | grep -c "<graphics type=.vnc." || true)
  case "$action" in
  disable)
    if [ "$has_vnc" -eq 0 ]; then
      ui_done ok "VNC is already off on $vm_name"
      echo ""
      return 0
    fi
    # Their GRUB loops without a video device, which goes with the last display.
    case "$(disk_backing "$(get_vm_disk_path "$vm_name")" | sed 's|.*/||')" in
    debian-13-* | kali-*)
      if ! virsh dumpxml "$vm_name" 2>/dev/null | grep -q "<graphics type=.spice."; then
        print_error "Kali and Debian 13 do not boot without a display; $vm_name keeps VNC" invalid-argument
        return "$(error_status invalid-argument)"
      fi
      ;;
    esac
    echo ""
    stop_for_vnc_change "$vm_name" || return
    tmp_xml="$(mktemp /tmp/remove-graphics-XXXXXX.xml)"
    # --security-info: a SPICE display that stays keeps its password.
    virsh dumpxml --security-info "$vm_name" >"$tmp_xml"
    if python3 -I -S -c '
import re, sys
p = sys.argv[1]
s = re.sub(r"<graphics type=.vnc.(?:[^>]*/>|.*?</graphics>)\s*", "", open(p).read(), flags=re.S)
if "<graphics" not in s:
    s = re.sub(r"<video>.*?</video>\s*", "", s, flags=re.S)
open(p, "w").write(s)' "$tmp_xml" && virsh define "$tmp_xml" >/dev/null 2>&1; then
      rm -f "$tmp_xml"
      ui_done ok "VNC off on $vm_name" "its VNC port is free"
      ui_next "dcvm start $vm_name" "start it again" "dcvm console $vm_name" "serial console"
    else
      rm -f "$tmp_xml"
      print_error "Failed to disable VNC"
      return 1
    fi
    ;;

  enable)
    if [ "$has_vnc" -gt 0 ]; then
      ui_done ok "VNC is already on for $vm_name" "$(virsh vncdisplay "$vm_name" 2>/dev/null | grep . || echo "display assigned on start")"
      echo ""
      return 0
    fi
    echo ""
    stop_for_vnc_change "$vm_name" || return
    local pw
    pw=$(vnc_password)
    local video_xml="<video><model type='virtio' heads='1' primary='yes'/></video>"
    tmp_xml="$(mktemp /tmp/add-graphics-XXXXXX.xml)"
    virsh dumpxml --security-info "$vm_name" >"$tmp_xml"
    VNC_PW="$pw" python3 -I -S -c '
import os, sys
p = sys.argv[1]
g = "<graphics type=\"vnc\" port=\"-1\" autoport=\"yes\" listen=\"127.0.0.1\" passwd=\"%s\"><listen type=\"address\" address=\"127.0.0.1\"/></graphics>" % os.environ["VNC_PW"]
s = open(p).read()
s = s.replace("</devices>", g + ("" if "<graphics" in s else sys.argv[2]) + "</devices>", 1)
open(p, "w").write(s)' "$tmp_xml" "$video_xml"
    if virsh define "$tmp_xml" >/dev/null 2>&1; then
      rm -f "$tmp_xml"
      ui_kv "Password" "$pw"
      ui_done ok "VNC on for $vm_name" "listens on 127.0.0.1 of this host"
      ui_next "dcvm start $vm_name" "start it" "dcvm network vnc status $vm_name" "its VNC port, once running"
    else
      rm -f "$tmp_xml"
      print_error "Failed to enable VNC"
      return 1
    fi
    ;;

  status)
    ui_title "VNC" "$vm_name"
    if [ "$has_vnc" -gt 0 ]; then
      local vnc_display
      vnc_display=$(virsh vncdisplay "$vm_name" 2>/dev/null || true)
      if [[ "$vnc_display" =~ :([0-9]+)$ ]]; then
        local vnc_port=$((5900 + BASH_REMATCH[1]))
        ui_kv "VNC" "on, display $vnc_display, port $vnc_port"
        local pw
        pw=$(vnc_password_of "$vm_name")
        [ -n "$pw" ] && ui_kv "Password" "$pw"
        ui_next "ssh -L $vnc_port:127.0.0.1:$vnc_port $(caller_user)@<host>" "then point a VNC viewer at localhost:$vnc_port"
      else
        ui_kv "VNC" "on; the port is assigned when the VM starts"
        echo ""
      fi
    else
      ui_kv "VNC" "off" "Console" "dcvm console $vm_name"
      echo ""
    fi
    ;;
  esac
}

vnc_help() {
  ui_help <<EOF
dcvm network vnc - VNC on a VM, listening on 127.0.0.1 of this host with a password

Usage: dcvm network vnc <action> <vm>

Actions:
  enable    Add VNC (the VM must be off; with a terminal it offers to stop it)
  disable   Remove VNC and free its port (the VM must be off; not Kali or Debian 13)
  status    VNC display, port and password, and how to tunnel to it

Examples:
  dcvm network vnc enable web
  dcvm network vnc status web
EOF
}

cmd_help() {
  ui_help <<EOF
dcvm network - the libvirt network, DHCP and port forwards

Usage: dcvm network [command]

Commands:
  show                    Overview: network, leases, static IPs, port forwards (default)
  status                  Network state, bridge and address
  start | stop | restart  Control ${NETWORK_NAME:-datacenter-net}
  leases                  DHCP leases and lease files
  bridge                  Bridge address, dnsmasq and routes
  ip-forwarding [on|off]  Show or set net.ipv4.ip_forward
  config                  Settings from /etc/dcvm-install.conf
  ports <command>         Port forwarding (dcvm network ports help)
  dhcp <command>          DHCP leases (dcvm network dhcp help)
  vnc <action> <vm>       VNC on a VM: enable, disable, status

Options:
  -n, --dry-run           With start, stop, restart, ip-forwarding, ports or dhcp:
                          show what would change, change nothing

Examples:
  dcvm network
  dcvm network ports setup
  dcvm network vnc status web
EOF
}

main() {
  case "${1:-}:${2:-}" in
  help:* | -h:* | --help:*)
    cmd_help
    exit 0
    ;;
  vnc:--help | vnc:-h | vnc:help)
    vnc_help
    exit 0
    ;;
  ports:--help) exec "$SCRIPT_DIR/port-forward.sh" --help ;;
  dhcp:--help) exec "$SCRIPT_DIR/dhcp.sh" --help ;;
  esac
  parse_dry_run "$@"
  set -- "${ARGS[@]}"
  if [ "$DRY_RUN" = true ] && [ "${1:-}" = vnc ]; then
    print_error "dcvm network vnc has no --dry-run"
    exit 1
  fi
  load_dcvm_config
  require_root
  check_dependencies virsh iptables

  local subcmd="${1:-show}"
  shift || true
  case "$subcmd" in ports | dhcp) ;; *) dry_run_title ;; esac
  case "$subcmd" in
  show | info)
    [ $# -eq 0 ] || die invalid-argument "Usage: dcvm network show"
    cmd_show
    ;;
  status)
    [ $# -eq 0 ] || die invalid-argument "Usage: dcvm network status"
    cmd_status
    ;;
  start) cmd_start "$@" ;;
  stop) cmd_stop "$@" ;;
  restart) cmd_restart "$@" ;;
  leases)
    [ $# -eq 0 ] || die invalid-argument "Usage: dcvm network leases"
    cmd_leases
    ;;
  bridge) cmd_bridge "$@" ;;
  ip-forwarding | ipfwd) cmd_ip_forwarding "$@" ;;
  config) cmd_config "$@" ;;
  help | -h | --help) cmd_help ;;
  ports | dhcp)
    set +e
    [ "$DRY_RUN" != true ] || set -- "$@" --dry-run
    if [ "$subcmd" = "ports" ]; then exec "$SCRIPT_DIR/port-forward.sh" "$@"; else exec "$SCRIPT_DIR/dhcp.sh" "$@"; fi
    ;;
  vnc)
    cmd_vnc "$@"
    ;;
  *)
    print_error "Unknown network subcommand: $subcmd" invalid-argument
    echo "Use: dcvm network help"
    exit "$(error_status invalid-argument)"
    ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
