#!/usr/bin/env bash

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

# An older version's modules would run behind this version's socket.
remove_units() {
  # disable fails when the units were never installed, so what is left decides.
  systemctl disable --now dcvm.socket dcvm-reaper.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/dcvm.socket /etc/systemd/system/dcvm@.service \
    /etc/systemd/system/dcvm-reaper.service /etc/systemd/system/dcvm-reaper.timer &&
    systemctl daemon-reload >/dev/null 2>&1 && ! systemctl is-active --quiet dcvm.socket dcvm-reaper.timer
}

# Prints each NIC of the domain XML on stdin that has a dcvm filter, without it and, with "config", without dcvm's tap name, one per line.
strip_dcvm_filterrefs() {
  python3 -I -S -c '
import re, sys, xml.etree.ElementTree as ET
for nic in ET.fromstring(sys.stdin.read()).findall("./devices/interface"):
    ref = nic.find("filterref")
    if ref is None or not (ref.get("filter") or "").startswith("dcvm-"):
        continue
    nic.remove(ref)
    tgt = nic.find("target")
    # A live NIC keeps its name; versions before 1.0.1 let libvirt pick one.
    if sys.argv[1:2] == ["config"] and tgt is not None and re.fullmatch("dc[0-9a-f]{10}[0-9]+", tgt.get("dev") or ""):
        nic.remove(tgt)
    for el in nic.iter():
        el.tail = None
        if el.text is not None and not el.text.strip():
            el.text = None
    print(ET.tostring(nic, encoding="unicode"))
' "$@"
}

# Versions before 1.0 never update the dcvm filters: their peer lists would go stale, and a VM left on dcvm-new has no network.
remove_vm_filters() {
  local locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}" vms vm flag xml nic tmp lockfd rc=0
  locks=${locks:-/run/dcvm/locks}
  mkdir -p -m 700 "$locks" && exec {lockfd}>>"$locks/nic-filters" || return 1
  # By UUID: virsh may read a 0.9 name as another domain's ID or UUID.
  flock -w 60 "$lockfd" && vms=$(virsh list --all --uuid 2>/dev/null) && tmp=$(mktemp) || {
    # Left open, the lock would block setup_vm_isolation's own flock on nic-filters in this process.
    exec {lockfd}>&-
    return 1
  }
  while read -r vm; do
    [ -n "$vm" ] || continue
    for flag in --config --live; do
      [ "$flag" = --config ] || [ "$(get_vm_state "$vm")" = running ] || continue
      if ! xml=$(virsh dumpxml $([ "$flag" = --config ] && echo --inactive) -- "$vm" 2>/dev/null); then
        check_vm_exists "$vm" && rc=1
        continue
      fi
      while read -r nic; do
        [ "$nic" != FAILED ] || rc=1
        [[ "$nic" == "<interface"* ]] || continue
        printf '%s\n' "$nic" >"$tmp"
        virsh update-device "$flag" -- "$vm" "$tmp" >/dev/null 2>&1 || ! check_vm_exists "$vm" || rc=1
      done < <(strip_dcvm_filterrefs "${flag#--}" <<<"$xml" || echo FAILED)
    done
  done <<<"$vms"
  rm -f "$tmp"
  [ "$rc" = 0 ] && undefine_vm_filters
  exec {lockfd}>&-
  return $rc
}

# Versions before 1.0 have no egress chain: these VMs may connect anywhere again.
warn_egress_lost() {
  local f n=0
  for f in "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/*; do
    [ -f "$f" ] && [[ "${f##*/}" != *.* ]] || continue
    [ "$(vm_egress_policy "${f##*/}")" = open ] || n=$((n + 1))
  done
  [ "$n" -eq 0 ] || print_warning "$(plural "$n" VM) had an egress limit, which the older version drops: they may connect anywhere again"
}

require_root

remove_units || exit 1
if [ -f /etc/dcvm-install.conf ]; then
  load_dcvm_config
  warn_egress_lost
  if ! remove_isolation_tables; then
    print_error "Could not delete dcvm's nftables tables: nft delete table inet dcvm; nft delete table bridge dcvm"
    exit 1
  fi
  if ! remove_vm_filters; then
    print_error "Could not take dcvm's network filters off every VM"
    setup_vm_isolation >/dev/null 2>&1
    exit 1
  fi
  remove_bridge_hook
  remove_nwfilter_selinux
fi
