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

# 0.9.10 and older forwarded routed traffic too (no LOCAL match); doctor counts those rules as missing.
replace_old_port_rules() {
  [ -n "$(read_port_mappings 2>/dev/null)" ] || return 0
  iptables -w -t nat -S PREROUTING 2>/dev/null | awk -v d=" -j DNAT --to-destination ${NETWORK_SUBNET:-10.10.10}." 'index($0, d) && !/--dst-type LOCAL/ { old = 1 } END { exit !old }' || return 0
  "$SCRIPT_DIR/../network/port-forward.sh" apply >/dev/null 2>&1 || print_warning "Could not replace the port forward rules of an older dcvm: sudo dcvm network ports apply"
}

# 0.9 never deleted a protected VM, but 1.0's reaper deletes it when its TTL ends.
keep_protected_vms() {
  local f vm
  case "${1:-}" in 0.*) ;; *) return 0 ;; esac
  for f in "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/*; do
    vm=${f##*/}
    [ -f "$f" ] && [ "$(registry_get "$vm" protected)" = 1 ] && [ -n "$(registry_get "$vm" expires)" ] || continue
    registry_set "$vm" expires= && print_info "kept $vm: protected, so its expiry was removed (dcvm ttl $vm 1d sets one)"
  done
}

# Hosts set up by 0.9 often lack them, and a new VM then gets no network.
install_isolation_packages() {
  local missing iso
  iso=$(isolation_missing)
  command_exists nft || iso="${iso:+$iso }$(package_for nft)"
  missing=$iso
  # fix-lock needs lsof, which installs from before 1.0 lack.
  command_exists lsof || missing="${missing:+$missing }lsof"
  [ -n "$missing" ] || return 0
  print_info "Installing $missing"
  # shellcheck disable=SC2086 # one word per package
  case "$(distro_family)" in
  debian) DEBIAN_FRONTEND=noninteractive apt-get install -y $missing || { apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y $missing; } ;;
  fedora) dnf install -y $missing ;;
  arch) pacman -S --noconfirm --needed $missing ;;
  *) false ;;
  esac >/dev/null 2>&1 && return 0
  [ -z "$iso" ] || print_warning "Could not install $iso: create and restore refuse new VMs until it is installed"
  [ "$missing" = "$iso" ] || print_warning "Could not install lsof: dcvm fix-lock needs it to see what holds a VM's disk"
}

legacy_name_warnings() {
  local vm
  while read -r vm; do
    print_warning "$vm: 1.0 refuses all-digit and UUID-shaped names, so it has no owner; rename it: shut it off, virsh domrename, then move its folder, ${DCVM_STATE_DIR:-/var/lib/dcvm}/vms/$vm and $DATACENTER_BASE/config/network/$vm.conf (docs/installation.md)"
  done < <(virsh list --all --name 2>/dev/null | legacy_vm_names)
}

require_root
# The reaper may run any minute now that its new version is on disk.
keep_protected_vms "${1:-}"

refresh_completion /usr/local/share/dcvm/dcvm-completion.sh /etc/bash_completion.d/dcvm
# 0.9's self-update moves the new files in from its stage without relabelling them.
relabel_dcvm_tree /usr/local/bin/dcvm "$(cd "$SCRIPT_DIR/.." && pwd)" || print_warning "Could not restore the SELinux labels of dcvm's files: sudo restorecon -RF /usr/local/bin/dcvm /usr/local/lib/dcvm"
close_private_logs
# Only the services must match the new files; everything else is the doctor's report to act on.
dcvm_services_ok || install_dcvm_services
enable_libvirt_at_boot || print_warning "Could not enable libvirt at boot: sudo systemctl enable libvirtd"
if [ -f /etc/dcvm-install.conf ]; then
  load_dcvm_config
  close_vm_permissions
  # Development builds of 1.0 turned bridge netfilter on for every bridge; the live value stays until the next boot.
  rm -f /etc/modules-load.d/dcvm.conf /etc/sysctl.d/91-dcvm-bridge.conf
  # 1.0 release candidates ran the bridge hook from libvirt's hooks folder.
  declare -F remove_rc_net_hook >/dev/null && remove_rc_net_hook
  # Hosts set up before 0.9.10 lack this pin; with nft installed, libvirt 10.4+ networks reject forwarded connections after their next restart.
  use_iptables_backend
  # Before nftables is installed, which a socket-activated virtnwfilterd starting then would pick; libvirt reads the pin only when it starts.
  if use_iptables_backend "$DCVM_NWFILTER_CONF" keep; then
    systemctl try-restart libvirtd virtnwfilterd 2>/dev/null || true
    # libvirt empties the tables it leaves behind only while it applies every VM's filter again, after the restart returned.
    for _ in $(seq 60); do
      remove_stale_nwfilter_tables
      [ -n "$(nwfilter_nft_tables)" ] || break
      sleep 1
    done
    # Asked before it answers, libvirt makes the nwfilter package look missing, and the VMs then keep no filter.
    wait_for_libvirt 300
  fi
  remove_stale_nwfilter_tables
  install_nwfilter_selinux || print_warning "Could not install the SELinux module $DCVM_SELINUX_MODULE: virtnwfilterd may fail to start (sudo dcvm doctor shows it)"
  install_isolation_packages
  # VMs from before 1.0 have no network filter, and VMs keep theirs only while the filters match this version.
  setup_vm_isolation || print_warning "Could not set up the VMs' network filters; sudo dcvm doctor shows what is missing"
  legacy_name_warnings
  # Before reserve_forwarded_ips takes the mappings' lock, which ports apply would wait on.
  replace_old_port_rules
  reserve_forwarded_ips
  network_ignore_clid || print_warning "Could not add dhcp-ignore-clid to $NETWORK_NAME (it needs dnsmasq 2.81 or later); one VM can take several addresses"
fi
