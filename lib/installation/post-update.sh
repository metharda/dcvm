#!/usr/bin/env bash

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

# The installer copies the completion once: each update must refresh the copies a shell sources.
refresh_completion() {
  local f
  for f in "$@"; do
    [ ! -f "$f" ] || cp "$SCRIPT_DIR/../utils/dcvm-completion.sh" "$f" || print_warning "Could not refresh $f"
  done
}

# Forwards from before 1.0 have no DHCP reservation, so their address can go to another VM.
reserve_forwarded_ips() {
  local vm ip
  lock_port_mappings || return 1
  while read -r vm ip _; do
    check_vm_exists "$vm" && valid_vm_ip "$ip" || continue
    if ip_held_by_other_vm "$ip" "$vm"; then
      print_warning "$vm's port forward leads to $ip, which another VM holds now: sudo dcvm network ports setup"
    elif ! reserve_forward_ip "$vm" "$ip"; then
      print_warning "Could not reserve $ip for $vm in $NETWORK_NAME's DHCP; dnsmasq may lease it to another VM"
    fi
  done < <(read_port_mappings 2>/dev/null)
}

require_root

refresh_completion /usr/local/share/dcvm/dcvm-completion.sh /etc/bash_completion.d/dcvm
# Only the services must match the new files; everything else is the doctor's report to act on.
dcvm_services_ok || install_dcvm_services
if [ -f /etc/dcvm-install.conf ]; then
  load_dcvm_config
  # Development builds of 1.0 turned bridge netfilter on for every bridge; the live value stays until the next boot.
  rm -f /etc/modules-load.d/dcvm.conf /etc/sysctl.d/91-dcvm-bridge.conf
  # VMs from before 1.0 have no network filter, and VMs keep theirs only while the filters match this version.
  setup_vm_isolation || print_warning "Could not set up the VMs' network filters; sudo dcvm doctor shows what is missing"
  reserve_forwarded_ips
  network_ignore_clid || print_warning "Could not add dhcp-ignore-clid to $NETWORK_NAME; one VM can take several addresses"
fi
