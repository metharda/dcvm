#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

FIX=false
QUIET=false
FAST=false
SUMMARY=false
ONLY="host,network,vms,backups,storage,builds"
VM_FILTER=""
PROBLEMS=0
SECTION=""
LIBVIRT_STATE=""
LIBVIRT_REPORTED=false
SELINUX_FAILED=false
RAISED=""
REBUILT=""

section() {
  SECTION="$1${2:+|$2}"
}

report() {
  local kind="$1"
  shift
  case "$kind" in
  warn | fail) PROBLEMS=$((PROBLEMS + 1)) ;;
  fixed) kind=ok ;;
  *) $QUIET && return 0 ;;
  esac
  if [ -n "$SECTION" ]; then
    ui_section "${SECTION%%|*}" "$([[ $SECTION == *"|"* ]] && echo "${SECTION#*|}")"
    SECTION=""
  fi
  ui_step "$kind" "$@"
}

# A seed's user-data holds password hashes and keys: its folder and files are root's alone.
vm_permissions() {
  local vms="$DATACENTER_BASE/vms" vm_files vm_dirs seeds open_seeds backups_open=0 net_open logs_open
  vm_files=$(find "$vms" -mindepth 2 -maxdepth 2 -type f \( -name '*.qcow2' -o -name '*.iso' \) -perm /077 -printf . 2>/dev/null | wc -c)
  vm_dirs=$(find "$vms" -maxdepth 1 -type d -perm /044 -printf . 2>/dev/null | wc -c)
  seeds=$(find "$vms" -mindepth 2 -maxdepth 2 -type d -name cloud-init -printf . 2>/dev/null | wc -c)
  open_seeds=$(find "$vms" -mindepth 2 -maxdepth 3 \( -perm /077 -o ! -user root \) \
    \( \( -type d -path "$vms/*/cloud-init" \) -o \( -type f -path "$vms/*/cloud-init/*" \) \) -printf . 2>/dev/null | wc -c)
  [ -d "$DATACENTER_BASE/backups" ] && [ -n "$(find "$DATACENTER_BASE/backups" -maxdepth 0 -perm /077 2>/dev/null)" ] && backups_open=1
  net_open=$(find "$DATACENTER_BASE/port-mappings.txt" "$DATACENTER_BASE/config/network" -maxdepth 1 -perm /044 -printf . 2>/dev/null | wc -c)
  logs_open=$(find "${DCVM_PRIVATE_LOGS[@]}" -maxdepth 0 -type f -perm /077 -printf . 2>/dev/null | wc -c)
  if [ $((vm_files + vm_dirs + open_seeds + backups_open + net_open + logs_open)) -eq 0 ]; then
    report ok "Permissions" "VM disks, $(plural "$seeds" "cloud-init seed"), backups, network records and logs closed to other users"
  elif $FIX; then
    close_vm_permissions
    close_private_logs
    report fixed "Permissions" "closed VM disks, cloud-init seeds, backups, network records and logs to other users"
  else
    report warn "Permissions" "VM disks, cloud-init seeds (password hashes), backups, the port and static IP records (VM names, addresses, host ports) or dcvm's logs (other users' VMs and backups) are open to other local users: --fix closes them"
  fi
}

# virsh has no call timeout and waits forever on a daemon whose driver failed to start (virtnwfilterd without the SELinux module).
libvirt_probe() {
  if [ -z "$LIBVIRT_STATE" ] && ! nwfilter_selinux_ok; then
    LIBVIRT_STATE=selinux
  elif [ -z "$LIBVIRT_STATE" ]; then
    if $FIX && RAISED=$(revive_libvirt); then
      report fixed "libvirt" "started again: a VM's network port that was down had kept it from starting"
    fi
    # Unbounded with --fix: it waits for libvirt applying every VM's filter again, and dcvm-boot.service has its own timeout.
    # shellcheck disable=SC2046 # no command prefix with --fix
    $($FIX || echo timeout 60) virsh list >/dev/null 2>&1
    case $? in
    0)
      LIBVIRT_STATE=ok
      $FIX || virsh_snapshot
      ;;
    124) LIBVIRT_STATE=timeout ;;
    *) LIBVIRT_STATE=down ;;
    esac
  fi
  [ "$LIBVIRT_STATE" = ok ]
}

libvirt_skipped() {
  local a s=""
  for a in ${ONLY//,/ }; do [ "$a" = host ] || s+="${s:+, }$a"; done
  [ -z "$s" ] || echo "; skipped the libvirt checks of $s"
}

libvirt_ready() {
  local unit=libvirtd since units down
  libvirt_probe && return 0
  $LIBVIRT_REPORTED && return 1
  LIBVIRT_REPORTED=true
  ! systemctl is-enabled --quiet virtqemud.socket 2>/dev/null || unit=virtqemud
  down=$(down_vm_ports | paste -sd, - | sed 's/,/, /g')
  if [ "$LIBVIRT_STATE" != selinux ] && [ -n "$down" ]; then
    report fail "libvirt" "not answering, and a VM's network port is down ($down), with which it can't start: $($FIX && echo "--fix could not get it going, journalctl -u $unit shows why" || echo "--fix gets it going again")$(libvirt_skipped)"
    return 1
  fi
  case "$LIBVIRT_STATE" in
  # The SELinux line counts the problem when it was printed.
  selinux) report "$($SELINUX_FAILED && echo skip || echo fail)" "libvirt" "not asked: virsh waits on virtnwfilterd until the SELinux module $DCVM_SELINUX_MODULE is installed (--fix)$(libvirt_skipped)" ;;
  timeout)
    units="$unit.service"
    # virtqemud waits on virtnwfilterd only while it starts; an idle one exits after 2 minutes and any filter call starts it again.
    [ "$unit" != virtqemud ] || ! systemctl is-active --quiet virtnwfilterd.service 2>/dev/null || units+=" virtnwfilterd.service"
    # A starting libvirt answers only once it applied every VM's filter again, tens of seconds per VM on some hosts.
    # shellcheck disable=SC2086 # word list
    since=$(systemctl show -P ActiveEnterTimestampMonotonic $units 2>/dev/null | sort -n | tail -1)
    if [ "${since:-0}" -gt 0 ] && since=$(($(cut -d. -f1 /proc/uptime) - since / 1000000)) && [ "$since" -lt 600 ]; then
      report warn "libvirt" "busy: started $since s ago, it answers once it applied every VM's filter again (no answer to virsh list in 60 s): run dcvm doctor again in a few minutes$(libvirt_skipped)"
    else
      report fail "libvirt" "virsh list gave no answer in 60 s (busy applying VM filters, or hung): journalctl -u $unit$([ "$unit" != virtqemud ] || echo " -u virtnwfilterd") shows why$(libvirt_skipped)"
    fi
    ;;
  *) report fail "libvirt" "not answering: sudo systemctl restart $unit$(libvirt_skipped)" ;;
  esac
  return 1
}

check_host() {
  section "Host"
  # Before virsh, which waits forever while virtnwfilterd's driver fails to start.
  if ! nwfilter_selinux_needed; then
    :
  elif nwfilter_selinux_installed; then
    report ok "SELinux" "local policy module $DCVM_SELINUX_MODULE lets virtnwfilterd learn VMs' addresses"
  elif $FIX && install_nwfilter_selinux; then
    # main's --vm check may have asked before the module was there.
    LIBVIRT_STATE=""
    report fixed "SELinux" "installed the local policy module $DCVM_SELINUX_MODULE (virtnwfilterd may use its packet socket)"
  else
    report fail "SELinux" "SELinux denies virtnwfilterd the packet socket libvirt's DHCP learning needs (VMs can't start, virsh hangs): --fix installs the local policy module $DCVM_SELINUX_MODULE"
    SELINUX_FAILED=true
  fi

  local u failed="" down="" skipped
  # Only enabled ones: virtqemud conflicts with libvirtd, so starting one the host does not use would stop libvirtd.
  for u in libvirtd virtqemud virtnetworkd virtnwfilterd; do
    ! systemctl is-failed --quiet "$u.service" 2>/dev/null || ! systemctl is-enabled --quiet "$u.service" "$u.socket" 2>/dev/null || failed+=" $u"
  done
  for u in $failed; do
    $FIX && systemctl reset-failed "$u.service" >/dev/null 2>&1 && systemctl restart "$u.service" >/dev/null 2>&1 || down+="${down:+, }$u"
  done
  if [ -n "$down" ]; then
    # This line stands for libvirt's own, which it keeps from printing; a libvirt that still answers skips nothing.
    skipped=$(libvirt_skipped)
    [ -z "$skipped" ] || ! libvirt_probe || skipped=""
    report fail "libvirt" "$down failed (journalctl -u ${down%%,*}.service shows why): --fix restarts $([ "${down#*,}" = "$down" ] && echo it || echo them)$skipped"
  elif [ -n "$failed" ]; then
    failed=${failed# }
    report fixed "libvirt" "restarted ${failed// /, }, which had failed"
  fi

  if [ ! -e /dev/kvm ]; then
    report fail "KVM" "/dev/kvm missing: enable virtualization in the firmware, or nested KVM on a VM host"
  elif [ -n "$down" ]; then
    LIBVIRT_REPORTED=true
  elif libvirt_ready; then
    report ok "KVM" "/dev/kvm present, libvirt answering"
  fi

  local cmd missing=() pkgs=()
  for cmd in qemu-img virsh virt-install jq dhcp_release iptables ebtables nft aria2c guestfish virt-customize xz curl python3 lsof; do
    command_exists "$cmd" || {
      missing+=("$cmd")
      pkgs+=("$(package_for "$cmd")")
    }
  done
  command_exists mkisofs || command_exists genisoimage || {
    missing+=(genisoimage)
    pkgs+=("$(package_for genisoimage)")
  }
  if [ ${#missing[@]} -eq 0 ]; then
    report ok "Tools" "all present"
  else
    local install="apt install"
    case "$(distro_family)" in
    arch) install="pacman -S" ;;
    fedora) install="dnf install" ;;
    esac
    report warn "Tools" "missing ${missing[*]}: $install $(printf '%s\n' "${pkgs[@]}" | sort -u | tr '\n' ' ')"
  fi

  local files
  files=$(shell_files_matching "$DCVM_ALIAS_LINE" | tr '\n' ' ')
  if [ -z "$files" ]; then
    report ok "Shell alias" "no old dcvm alias"
  elif $FIX; then
    remove_shell_lines "$DCVM_ALIAS_LINE" >/dev/null
    report fixed "Shell alias" "old dcvm alias removed from ${files% } (open a new shell)"
  else
    report warn "Shell alias" "old 'alias dcvm=' in ${files% } hides the dcvm command: --fix removes it"
  fi

  if dcvm_services_ok; then
    report ok "Services" "hourly storage check, boot service, socket for users without root, expiry of --ttl VMs"
  elif $FIX && install_dcvm_services; then
    report fixed "Services" "installed the storage check, boot service, socket and --ttl expiry"
  else
    report warn "Services" "the boot service, hourly check, socket for users without root or --ttl expiry is missing or old: --fix installs them"
  fi

  local lib=/usr/local/lib/dcvm bad="" p
  [ -d "$lib" ] && bad=$(find "$lib" /usr/local/bin/dcvm /etc/dcvm-install.conf \( ! -user root -o -perm /022 \) -print -quit 2>/dev/null)
  local parents=""
  p=$lib
  while [ "$p" != / ] && [ -d "$lib" ]; do
    p=$(dirname "$p")
    [ "$(stat -c %u "$p")" = 0 ] && [ $((0$(stat -c %a "$p") & 022)) -eq 0 ] || parents+="${parents:+, }$p"
  done
  if [ -n "$parents" ]; then
    report fail "Install" "$parents can be changed by non-root users, who could then run code as root through dcvm: make it root-owned and not group-writable"
  elif [ -z "$bad" ]; then
    report ok "Install" "dcvm's files are root-owned and not writable by others"
  elif $FIX && dcvm_tree_permissions /usr/local/bin/dcvm "$lib" && chown root:root /etc/dcvm-install.conf 2>/dev/null && chmod go-w /etc/dcvm-install.conf 2>/dev/null; then
    report fixed "Install" "dcvm's files made root-owned and not writable by others"
  else
    report fail "Install" "$bad can be changed by a non-root user, who could then run code as root through dcvm: --fix repairs it"
  fi

  local member members risky=""
  members=$(getent group "$DCVM_USER_GROUP" "$DCVM_ADMIN_GROUP" 2>/dev/null | cut -d: -f4 | tr ',' '\n' | grep . | sort -u)
  for member in $members; do
    id -nG "$member" 2>/dev/null | tr ' ' '\n' | grep -qx "$DCVM_ADMIN_GROUP" && continue
    id -nG "$member" 2>/dev/null | tr ' ' '\n' | grep -qxE 'libvirt|disk|docker' && risky+="${risky:+, }$member"
  done
  if [ -n "$risky" ]; then
    report warn "Users" "$risky also in libvirt, disk or docker: that is root on this host and bypasses dcvm's limits"
  elif [ -n "$members" ]; then
    report ok "Users" "$(plural "$(grep -c . <<<"$members")" user) without root (dcvm user list)"
  else
    report skip "Users" "only root uses dcvm (dcvm user add <user> lets others in)"
  fi

  local share="$DATACENTER_BASE/nfs-share"
  if ! awk -v p="$share" '$1 == p { f = 1 } END { exit !f }' /etc/exports 2>/dev/null; then
    report skip "NFS share" "not exported"
  elif nfs_share_secure "$share"; then
    report ok "NFS share" "VM users squashed and kept inside the share, closed to host users"
  elif $FIX && secure_nfs_share "$share" "${NETWORK_SUBNET:-10.10.10}" && nfs_share_secure "$share"; then
    report fixed "NFS share" "VM users squashed and kept inside the share, closed to host users$([ "${NFS_QUARANTINED:-0}" -gt 0 ] && echo "; moved $NFS_QUARANTINED setuid or device files to $NFS_QUARANTINE_DIR: a VM may have had root on this host")"
  else
    report fail "NFS share" "not squashed, not limited to the share (subtree_check) or open to host users: VMs may reach host files; --fix secures it"
  fi

  vm_permissions

  $FAST && return 0
  local here latest tmp
  here=$(sed -n 's/.*Version: \([0-9][0-9.]*\).*/\1/p' "$(command -v dcvm 2>/dev/null || echo /usr/local/bin/dcvm)" 2>/dev/null | head -1)
  tmp=$(mktemp)
  if timeout 8 bash -c "$(declare -f fetch_repo_file command_exists); fetch_repo_file dcvm '$tmp'" 2>/dev/null; then
    latest=$(sed -n 's/.*Version: \([0-9][0-9.]*\).*/\1/p' "$tmp" | head -1)
  fi
  rm -f "$tmp"
  if [ -z "$latest" ]; then
    report skip "dcvm" "${here:-unknown}; could not check for a newer version"
  elif [ "$here" = "$latest" ]; then
    report ok "dcvm" "$here, the latest"
  elif [ "$(printf '%s\n%s\n' "$here" "$latest" | sort -V | tail -1)" = "$here" ]; then
    report ok "dcvm" "$here, newer than the latest release ($latest)"
  else
    report warn "dcvm" "$here installed, $latest available: dcvm self-update"
  fi
}

check_network() {
  section "Network" "$NETWORK_NAME"
  if ! libvirt_ready; then
    # dcvm's tables need no libvirt; without them and libvirt's filters, VMs of different owners reach each other.
    if command_exists nft && [ -f "$DCVM_ISOLATION_NFT" ] && ! vm_isolation_table_ok; then
      if ! $FIX; then
        report fail "VM isolation" "dcvm's nftables tables (inet dcvm, bridge dcvm) missing while libvirt does not answer: --fix loads them"
      elif bridge_script_safe && nft -f "$DCVM_ISOLATION_NFT" 2>/dev/null; then
        report fixed "VM isolation" "loaded dcvm's nftables tables (inet dcvm, bridge dcvm); libvirt's filters come back once it answers"
      else
        report fail "VM isolation" "dcvm's nftables tables (inet dcvm, bridge dcvm) missing while libvirt does not answer, and not loaded: $DCVM_ISOLATION_NFT or its folder writable by others than root, or nft refused it (nft -c -f $DCVM_ISOLATION_NFT shows why)"
      fi
    fi
    return 1
  fi
  local info active autostart
  if ! info=$(virsh net-info "$NETWORK_NAME" 2>/dev/null); then
    report fail "$NETWORK_NAME" "does not exist: sudo bash $SCRIPT_DIR/../installation/install-dcvm.sh --network-only"
    return
  fi
  active=$(awk -F': *' '/^Active/ { print $2 }' <<<"$info")
  autostart=$(awk -F': *' '/^Autostart/ { print $2 }' <<<"$info")
  if [ "$active" != yes ] || [ "$autostart" != yes ]; then
    if $FIX && { [ "$active" = yes ] || start_dcvm_network; } && virsh net-autostart "$NETWORK_NAME" >/dev/null 2>&1; then
      report fixed "$NETWORK_NAME" "started and set to autostart"
      active=yes
    else
      report fail "$NETWORK_NAME" "$([ "$active" = yes ] || echo "inactive")$([ "$active" != yes ] && [ "$autostart" != yes ] && echo ", ")$([ "$autostart" = yes ] || echo "no autostart"): --fix starts it"
    fi
  fi
  if [ "$active" = yes ]; then
    if ! ip link show "$BRIDGE_NAME" >/dev/null 2>&1; then
      report fail "Bridge" "$BRIDGE_NAME missing although the network is active: dcvm network restart"
    elif ! pgrep -f "dnsmasq.*/${NETWORK_NAME}.conf" >/dev/null; then
      report fail "DHCP" "dnsmasq not running for $NETWORK_NAME: dcvm network restart"
    elif [ "$autostart" = yes ]; then
      report ok "$NETWORK_NAME" "active, autostart, bridge $BRIDGE_NAME, DHCP running"
    fi
  fi

  local fwd
  fwd=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)
  if [ "$fwd" = 1 ] && ip_forwarding_persisted; then
    report ok "IP forwarding" "on, persisted"
  elif $FIX && enable_ip_forwarding; then
    report fixed "IP forwarding" "turned on and persisted in /etc/sysctl.d/90-dcvm.conf"
  else
    report warn "IP forwarding" "$([ "$fwd" = 1 ] && echo "on but not persisted (off after a reboot)" || echo "off: VMs have no internet"): --fix turns it on"
    # systemd-sysctl reads only sysctl.d; Debian 13 no longer links /etc/sysctl.conf into it.
    grep -qsE '^[[:space:]]*net[.\/]ipv4[.\/]ip_forward[[:space:]]*=[[:space:]]*1' /etc/sysctl.conf && [ ! -e /etc/sysctl.d/99-sysctl.conf ] &&
      echo -e "      ${DIM}/etc/sysctl.conf sets it, but systemd-sysctl does not read that file at boot${NC}"
  fi

  local status="${DNSMASQ_DIR:-/var/lib/libvirt/dnsmasq}/${BRIDGE_NAME}.status" stale=0
  if [ -s "$status" ] && command_exists jq; then
    stale=$(stale_leases 2>/dev/null | grep -c .)
  fi
  if [ "${stale:-0}" -eq 0 ]; then
    report ok "DHCP leases" "no stale leases"
  elif $FIX && "$SCRIPT_DIR/../network/dhcp.sh" cleanup >/dev/null 2>&1; then
    report fixed "DHCP leases" "$(plural "$stale" "stale lease") released"
  else
    report warn "DHCP leases" "$(plural "$stale" "stale lease") (MAC of no VM): --fix releases them"
  fi

  local undefined="" old="" bare="" missing gaps=0 cut="" tables="" hung=false unit=libvirtd
  while read -r vm; do
    [ -n "$vm" ] && [ -n "$(vm_network_macs "$vm" "$NETWORK_NAME")" ] || continue
    virsh dumpxml --inactive -- "$vm" 2>/dev/null | grep -qE "<filterref filter=['\"]dcvm-shared['\"]" || bare+="${bare:+, }$vm"
    # A running VM keeps 1.0.0's filter until a refresh swaps it, and that filter's peer list is no longer updated.
    virsh dumpxml -- "$vm" 2>/dev/null | grep -qE "<filterref filter=['\"]dcvm-private['\"]" && old+="${old:+, }$vm"
  done < <(virsh list --all --name 2>/dev/null)
  missing=$(isolation_missing) || hung=true
  $hung || undefined=$(nwfilters_missing dcvm-shared dcvm-mac) || hung=true
  nwfilter_on_nftables || gaps=$(libvirt_rule_gaps)
  ! ports_left_cut || cut=1
  # libvirt_probe asked the QEMU driver, which still answers; --fix would wait forever on the filter driver.
  if $hung; then
    ! systemctl is-enabled --quiet virtqemud.socket 2>/dev/null || unit=virtnwfilterd
    report fail "libvirt" "its filter driver does not answer (a libvirt deadlock while VMs learn their addresses): sudo systemctl restart $unit; a VM still without network then needs dcvm stop --force and dcvm start"
  elif [ -n "$missing" ]; then
    report fail "VM isolation" "needs libvirt's clean-traffic filter and ebtables: install $missing, then dcvm doctor --fix"
  elif $FIX && fix_vm_isolation; then
    # Always re-derived with --fix: a filter can be there with parameters from before a change.
    report fixed "VM isolation" "VMs of different owners kept apart, no address spoofing${bare:+ (filters added to $bare)}"
  elif [ -z "$bare" ] && [ "$gaps" = 0 ] && [ -z "$cut" ] && bridge_filtering_on && [ -z "$undefined" ] && [ -z "$old" ] && vm_isolation_table_ok && ! nwfilter_on_nftables && ! libvirt_net_rules_missing; then
    report ok "VM isolation" "VMs of different owners kept apart, no address spoofing"
  elif nwfilter_on_nftables && nwfilter_pinned; then
    report fail "VM isolation" "libvirt still filters VMs with nftables, though $DCVM_NWFILTER_CONF says iptables: --fix restarts libvirt and deletes the tables it leaves behind ($(nwfilter_nft_tables | awk '{ printf "%snft delete table %s %s", (NR > 1 ? "; " : ""), $1, $2 }'))"
  elif nwfilter_on_nftables; then
    # Before the bare VMs: --fix has just given them filters, which this backend makes useless.
    report fail "VM isolation" "libvirt filters VMs with nftables, which dcvm's filters are not made for: set firewall_backend = \"iptables\" in $DCVM_NWFILTER_CONF and restart libvirt, then dcvm doctor --fix deletes the tables it leaves behind ($(nwfilter_nft_tables | awk '{ printf "%snft delete table %s %s", (NR > 1 ? "; " : ""), $1, $2 }'))"
  elif [ -n "$bare" ]; then
    report fail "VM isolation" "no owner filter on $bare: other users' VMs can reach them: --fix sets it up"
  elif [ -n "$old" ]; then
    report fail "VM isolation" "$old still on the filter of dcvm 1.0.0, which keeps out their owner's VMs created since: --fix sets it up"
  elif [ "$gaps" != 0 ]; then
    ! command_exists nft || vm_isolation_table_ok || tables="dcvm's nftables tables (inet dcvm, bridge dcvm)"
    report fail "VM isolation" "libvirt's filter rules are missing on $(plural "$gaps" VM)${tables:+, and $tables too} (nftables.service or nft flush ruleset removed them): --fix ${tables:+loads the tables and }restarts libvirt"
  elif libvirt_net_rules_missing; then
    report fail "VM isolation" "libvirt's network rules (NAT, forwarding) are missing (nftables.service or nft flush ruleset removed them): --fix restarts libvirt"
  elif [ -n "$cut" ]; then
    report fail "VM isolation" "VMs' ports left cut off by an interrupted filter change have no network: --fix lets them through again"
  elif ! command_exists nft; then
    report fail "VM isolation" "dcvm's nftables tables need nft: install $(package_for nft), then dcvm doctor --fix"
  elif ! vm_isolation_table_ok; then
    report fail "VM isolation" "dcvm's nftables tables (inet dcvm, bridge dcvm) missing or changed: nftables.service stopped or nft flush ruleset run$([ ! -f "$DCVM_ISOLATION_NFT.failed" ] || echo ", or nft refused them (nft -c -f $DCVM_ISOLATION_NFT.failed shows why)"): --fix sets it up"
  else
    report fail "VM isolation" "iptables off, STP or link-local learning on, on $BRIDGE_NAME, its udev rule, $DCVM_BRIDGE_SCRIPT or the nftables.service drop-in missing or changed, that script, $DCVM_ISOLATION_NFT or their folder writable by others than root, or dcvm's filters missing: --fix sets it up"
  fi
  local drift
  # --fix has just applied it above.
  if ! $FIX && [ -z "$missing" ] && command_exists nft && vm_isolation_table_ok && drift=$(net_policy_drift) && [ -n "$drift" ]; then
    report fail "VM network policy" "lan/nfs of $DCVM_LIMITS_CONF or egress not applied to $drift (limits.conf, an admin or a MAC changed since, or the loaded sets were changed by hand): --fix applies it"
  fi

  local vm tap back _
  if $FIX && [ "$active" = yes ]; then
    back=$(reattach_vm_ports | sort -u | paste -sd, - | sed 's/,/, /g')
    [ -z "$back" ] || report fixed "VM ports" "put $back back on $BRIDGE_NAME (the network was restarted while they ran)"
    back=$(grep . <<<"$REBUILT" | sort -u | paste -sd, - | sed 's/,/, /g')
    [ -z "$back" ] || report fixed "VM ports" "put $back back on $BRIDGE_NAME, with the filter libvirt had failed to build"
  fi
  # A stopped network has no bridge to put them on.
  while [ "$active" = yes ] && read -r vm tap _; do
    if port_still_filtered "$tap"; then
      report fail "VM ports" "$vm has no network: its port $tap is off $BRIDGE_NAME since the network was restarted: --fix puts it back"
    elif $FIX; then
      report fail "VM ports" "$vm has no network: libvirt could not build the filter of its port $tap again (journalctl -u libvirtd or virtnwfilterd shows why): dcvm restart $vm"
    else
      report fail "VM ports" "$vm has no network: libvirt took its port $tap off $BRIDGE_NAME after a failed filter: --fix rebuilds the filter and puts it back"
    fi
  done < <(detached_taps)
  local unlisted
  unlisted=$(unlisted_vm_ports | awk '{ print $1 }' | paste -sd, - | sed 's/,/, /g')
  if [ -n "$unlisted" ] && [ -f "$DCVM_ISOLATION_NFT" ] && command_exists nft && vm_isolation_table_ok; then
    # --fix has just refreshed: what is left is no port libvirt names for a dcvm VM.
    if $FIX; then
      report warn "VM ports" "$unlisted on $BRIDGE_NAME not in dcvm's tables and not a dcvm VM's port as libvirt lists them (attached outside dcvm?): VMs of their owner can't broadcast to them"
    else
      report warn "VM ports" "$unlisted on $BRIDGE_NAME not in dcvm's tables yet (a VM resumed on a new port), so broadcasts from VMs of their owner don't reach them; the reaper refreshes within 5 minutes: --fix refreshes now"
    fi
  fi

  local vm ip ssh_port http_port rules fwd saved=0 lost=0 moved=""
  rules=$(iptables -w -t nat -S PREROUTING 2>/dev/null)
  fwd=$(iptables -w -S FORWARD 2>/dev/null)
  while read -r vm ip ssh_port http_port; do
    [ -n "$vm" ] || continue
    saved=$((saved + 1))
    # Old rules (no LOCAL match on DNAT, no ctstate DNAT on FORWARD) are too broad; ports apply replaces them.
    grep -q -- "--dst-type LOCAL .*--dport $ssh_port .*--to-destination $ip:22" <<<"$rules" &&
      grep -q -- "-d $ip/32 .*--dport 22 .*--ctstate DNAT" <<<"$fwd" || lost=$((lost + 1))
    if check_vm_exists "$vm" && [ "$(get_vm_state "$vm")" = running ]; then
      local now
      now=$(get_vm_ip_trusted "$vm" 2>/dev/null)
      [[ "$now" == *.* ]] && [ "$now" != "$ip" ] && moved+="${moved:+, }$vm"
    fi
  done < <(read_port_mappings 2>/dev/null)
  if [ "$saved" -eq 0 ]; then
    report skip "Port forwards" "none saved"
  elif libvirt_nft_rejects_forwards; then
    report fail "Port forwards" "libvirt's nftables rules reject forwarded connections to $BRIDGE_NAME: set firewall_backend = \"iptables\" in /etc/libvirt/network.conf, restart libvirt, then dcvm network ports apply"
  elif [ -n "$moved" ]; then
    report warn "Port forwards" "VM address changed for $moved: dcvm network ports setup"
  elif [ "$lost" -eq 0 ]; then
    report ok "Port forwards" "$(plural "$saved" mapping) with live rules"
  elif libvirt_net_rules_missing; then
    # libvirt's network chains, back above the port forwards, would reject them.
    report warn "Port forwards" "$lost of $saved saved mappings have no rule, and go in only once libvirt's network rules are back (nftables.service or nft flush ruleset removed them): --fix restarts libvirt, then runs ports apply"
  elif $FIX && "$SCRIPT_DIR/../network/port-forward.sh" apply >/dev/null 2>&1; then
    report fixed "Port forwards" "rules restored for $(plural "$saved" mapping) (dcvm network ports apply)"
  else
    report warn "Port forwards" "$lost of $saved saved mappings have no rule (usually after a reboot): --fix runs ports apply"
  fi
}

# The sets as the kernel holds them, as one changed by hand differs from the saved file; nft prints /32 CIDRs without the suffix, so those rules come from the file.
nft_live_policy_pairs() {
  local s
  for s in host_open nfs_ok egress_open; do
    nft list set inet dcvm "$s" 2>/dev/null | grep -oE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | sed "s/^/$s /"
  done
  nft_policy_pairs 2>/dev/null <"$DCVM_ISOLATION_NFT" | grep -vE '^(host_open|nfs_ok|egress_open) '
}

# VMs whose lan/nfs or egress in the loaded table differ from their records now: limits.conf, an admin's groups or a MAC changed since the last refresh.
net_policy_drift() {
  local vm mac rows="" macs=""
  while read -r vm; do
    [ -n "$vm" ] || continue
    for mac in $(vm_network_macs "$vm" "$NETWORK_NAME"); do
      rows+="${mac,,} $(owner_net_policy "$(vm_owner_uid "$vm")") $(vm_egress_policy "$vm")"$'\n'
      macs+="${mac,,} $vm"$'\n'
    done
  done < <(virsh list --all --name 2>/dev/null)
  comm -3 <(vm_isolation_ruleset - "$rows" </dev/null | nft_policy_pairs) <(nft_live_policy_pairs | sort -u) |
    awk 'NR == FNR { bad[$2]; next } $1 in bad { print $2 }' - <(printf '%s' "$macs") | sort -u | paste -sd, - | sed 's/,/, /g'
}

# Only refresh_vm_filters, under this lock, cuts ports off: one killed midway leaves its VM without network.
ports_left_cut() {
  local locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  nft list set bridge dcvm cut 2>/dev/null | grep -q 'elements = ' && flock -n "${locks:-/run/dcvm/locks}/nic-filters" true 2>/dev/null
}

# dcvm's filters are made for libvirt's iptables backend; once nwfilter.conf says iptables, libvirt's tables without elements are only left behind.
nwfilter_on_nftables() {
  local tables
  tables=$(nwfilter_nft_tables)
  [ -n "$tables" ] && { ! nwfilter_pinned || nwfilter_daemon_predates_pin || awk '$3 > 0 { f = 1 } END { exit !f }' <<<"$tables"; }
}

# libvirt restores a learned address at start only from an unexpired lease of this "<uuid>-<mac>" in its leases file (nwfilter_dhcpsnoop.c).
nwfilter_leased() {
  awk -v k="${1,,}" -v now="$(date +%s)" '$2 == k { if ($1 == 0) delete ip[$3]; else if ($1 > now) ip[$3] = 1 } END { for (a in ip) exit 0; exit 1 }' "$DCVM_NWFILTER_LEASES" 2>/dev/null
}

# nftables.service's flush ruleset also takes libvirt's own rules (ebtables-nft, iptables-nft); only a libvirt restart puts them back.
libvirt_rule_gaps() {
  local eb fwd out vm tap mac f n=0
  eb=$(libvirt_bridge_chains)
  fwd=$(iptables -w -S FORWARD 2>/dev/null)
  out=$(iptables -w -S libvirt-out 2>/dev/null)
  while read -r vm; do
    [ -n "$vm" ] && f=$(virsh dumpxml -- "$vm" 2>/dev/null | grep -oE "<filterref filter=['\"]dcvm-(private|shared)['\"]") || continue
    while read -r tap mac; do
      # libvirt filters only a port that is up; detached_taps reports the others, which no restart brings back.
      tap_up_on_bridge "$tap" || continue
      # 1.0.0's dcvm-private has iptables rules; while a VM learns its address (no lease libvirt restores, as at every boot) libvirt builds only the root chains.
      { [[ "$f" != *private* ]] || ! nwfilter_leased "$vm-$mac" || { grep -qxF -- '-A FORWARD -j libvirt-out' <<<"$fwd" && grep -qE -- "^-A libvirt-out .*--physdev-out $tap .*-g FO-$tap\$" <<<"$out"; }; } &&
        { ! nwfilter_leased "$vm-$mac" || grep -qE "^[IO]-$tap-mac-dcvm\$" <<<"$eb"; } && grep -qE "^libvirt-[IO]-$tap\$" <<<"$eb" || {
        n=$((n + 1))
        break
      }
    done < <(virsh domiflist -- "$vm" 2>/dev/null | awk -v n="$NETWORK_NAME" '$3 == n && $1 ~ /^[A-Za-z0-9_-]+$/ { print $1, $5 }')
  done < <(virsh list --uuid 2>/dev/null)
  echo "$n"
}

# The flush also takes the network's own rules (NAT, its FORWARD chains), which libvirt adds again only when its network driver starts.
libvirt_net_rules_missing() {
  ip link show "$BRIDGE_NAME" >/dev/null 2>&1 && ! libvirt_nft_rejects_forwards &&
    ! iptables -w -S LIBVIRT_FWO 2>/dev/null | grep -qF -- "-i $BRIDGE_NAME "
}

libvirt_filters_lost() {
  { nwfilter_on_nftables && nwfilter_pinned; } || { ! nwfilter_on_nftables && [ "$(libvirt_rule_gaps)" != 0 ]; }
}

libvirt_rules_lost() {
  libvirt_filters_lost || libvirt_net_rules_missing
}

# virtnetworkd owns the network's rules, virtnwfilterd the filters; restarting virtnwfilterd applies every VM's filter again.
libvirt_units_to_restart() {
  local fell=" $* "
  # A socket-activated daemon that exited idle (virtnwfilterd) is not active, so try-restart would skip it.
  if [[ $fell == *" libvirtd "* ]] || systemctl is-active --quiet libvirtd.service libvirtd.socket; then
    echo libvirtd
    return 0
  fi
  # Network first, as libvirtd starts its drivers: a fresh virtnwfilterd then puts its FORWARD jumps above the network's.
  if [[ $fell == *" virtnetworkd "* ]] || { systemctl is-active --quiet virtnetworkd.service virtnetworkd.socket && libvirt_net_rules_missing; }; then
    echo virtnetworkd
  fi
  if [[ $fell == *" virtnwfilterd "* ]] || { systemctl is-active --quiet virtnwfilterd.service virtnwfilterd.socket && libvirt_filters_lost; }; then
    echo virtnwfilterd
  fi
  return 0
}

restart_libvirt() {
  local u
  RAISED+=" $(raise_down_ports | paste -sd ' ' -)"
  for u; do
    # libvirt 6.0 exits 0 after a failed nwfilter start, and a crash loop hits the start limit.
    systemctl reset-failed "$u.service" >/dev/null 2>&1
    systemctl restart "$u.service" >/dev/null 2>&1
  done
}

libvirt_active() {
  local u
  for u; do
    # virtnwfilterd exits after 2 idle minutes and its socket starts it again on the next filter call.
    systemctl is-active --quiet "$u.service" || { [ "$u" = virtnwfilterd ] && ! systemctl is-failed --quiet virtnwfilterd.service && systemctl is-active --quiet virtnwfilterd.socket; } || return 1
  done
}

libvirt_back() {
  libvirt_active "$@" && timeout 15 virsh list >/dev/null 2>&1 && ! libvirt_rules_lost
}

# dcvm-boot.service runs this after nftables.service flushed the ruleset; the port forwards go in only once libvirt's rules are back above them.
restore_libvirt_rules() {
  local locks lockfd units up="" fell u tries=0 i
  locks="${DCVM_STATE_DIR:+$DCVM_STATE_DIR/run/locks}"
  locks=${locks:-/run/dcvm/locks}
  { mkdir -p -m 700 "$locks" && exec {lockfd}>>"$locks/libvirt-restore" && flock -w 600 "$lockfd"; } 2>/dev/null || return 1
  remove_stale_nwfilter_tables
  libvirt_rules_lost || return 0
  for i in $(seq 600); do
    # Not while the daemons are up: applying every VM's filter again takes tens of seconds per VM on some hosts.
    # shellcheck disable=SC2086 # word lists
    if [ "$tries" = 0 ] || ! libvirt_active $up || [ "$DCVM_NFT_FLUSHED" -nt "$locks/libvirt-restore" ]; then
      [ "$tries" -lt 3 ] || break
      fell=""
      for u in $up; do libvirt_active "$u" || fell+=" $u"; done
      # Decided at each restart: a new flush may have taken the filters too.
      units=$(libvirt_units_to_restart $fell)
      [ -n "$units" ] || [ "$tries" != 0 ] || return 1
      touch "$locks/libvirt-restore"
      if [ -n "$units" ]; then
        for u in $units; do ! systemctl is-active --quiet "$u.service" || [[ " $up " == *" $u "* ]] || up+=" $u"; done
        restart_libvirt $units
        tries=$((tries + 1))
      fi
    fi
    sleep 1
    # shellcheck disable=SC2086 # word list
    if libvirt_back $up; then
      # libvirt empties its old nftables maps only once it applied every VM's filter again.
      remove_stale_nwfilter_tables
      [ ! -s "$(get_port_mappings_file)" ] || "$SCRIPT_DIR/../network/port-forward.sh" apply >/dev/null 2>&1
      return 0
    fi
  done
  # libvirt's network chains, back above the port forwards, would reject them.
  libvirt_net_rules_missing || [ ! -s "$(get_port_mappings_file)" ] || "$SCRIPT_DIR/../network/port-forward.sh" apply >/dev/null 2>&1
  report warn "libvirt" "did not bring back its rules ($(plural "$tries" restart), 10 minutes): sudo dcvm doctor shows what is missing"
  return 1
}

# dcvm's tables first: a libvirt restart applies every VM's filter again, with libvirt's gaps.
fix_vm_isolation() {
  local rc=0
  setup_vm_isolation || rc=1
  # Before a libvirt restart, which a port that is down makes fail.
  REBUILT=$(rebuild_vm_ports "$RAISED")
  RAISED=""
  # No filter change works on a port that is down.
  [ "$rc" = 0 ] || [ -z "$REBUILT" ] || ! setup_vm_isolation || rc=0
  restore_libvirt_rules || rc=1
  if [ -n "${RAISED// /}" ]; then
    # shellcheck disable=SC2086 # word list
    lower_ports $RAISED
    REBUILT+=$'\n'$(rebuild_vm_ports "$RAISED")
  fi
  [ "$rc" = 0 ] && ! nwfilter_on_nftables
}

# The deleted base file a running VM still has open, if any: after a
# re-download replaced templates/<image>, its QEMU process keeps the old
# build alive until the VM stops.
open_deleted_base() {
  local pid fd
  pid=$(pgrep -f "[g]uest=$1," | head -1)
  [ -n "$pid" ] || return 1
  for fd in /proc/"$pid"/fd/*; do
    case "$(readlink "$fd")" in
    "$(templates_dir)"/*" (deleted)")
      echo "$fd"
      return 0
      ;;
    esac
  done
  return 1
}

# Whether prepare_vm_disk really left <disk> on the current build of <img>: it returns 0 when the move fails.
on_current_build() {
  [ "$(disk_backing "$1")" = "$(current_build "$2" 2>/dev/null)" ]
}

base_status() {
  local vm="$1" disk="$2" base="$3" state="$4" img cur fd build pending live=false
  pending="${DATACENTER_BASE}/vms/$vm/base.pending"
  # Only a VM that is shut off may have its disk rewritten: paused or shutting down, QEMU still holds it.
  [ "$state" = "shut off" ] || live=true
  case "$base" in
  "") echo "ok|standalone disk" ;;
  "$(builds_dir)"/*)
    img=$(build_image "$base")
    cur=$(current_build "$img" 2>/dev/null)
    if [ ! -f "$base" ]; then
      echo "fail|base build missing: restore a backup"
    elif [ -z "$cur" ] || [ "$cur" = "$base" ]; then
      echo "ok|current build"
    elif $live; then
      echo "skip|moves to the current build at its next start"
    elif ! $FIX; then
      echo "warn|on an older build: --fix moves it"
    elif prepare_vm_disk "$vm" "$vm" >/dev/null && on_current_build "$disk" "$img"; then
      echo "ok|moved to the current build"
    else
      echo "warn|on an older build: could not move it to ${cur##*/} (dcvm start $vm shows why)"
    fi
    ;;
  "$(templates_dir)"/*)
    img=${base##*/}
    if [ -s "$pending" ]; then
      echo "ok|pinned at its next start to $(sed 's#.*/##' "$pending")"
    elif [ "$(stat -c %W "$disk" 2>/dev/null || echo 0)" -gt "$(stat -c %Y "$base" 2>/dev/null || echo 0)" ]; then
      if ! $FIX; then
        echo "warn|from before 0.9.9: --fix pins it to its build"
      elif $live; then
        build=$(current_build "$img") && echo "$build" >"$pending" && echo "ok|pinned at its next start" || echo "fail|could not register its build"
      elif ! prepare_vm_disk "$vm" "$vm" >/dev/null; then
        echo "fail|could not pin"
      elif on_current_build "$disk" "$img"; then
        echo "ok|pinned and on the current build"
      else
        echo "warn|pinned to its build; could not move it to the current build"
      fi
    elif $live && fd=$(open_deleted_base "$vm"); then
      if $FIX && build=$(register_build "$fd" "$img"); then
        echo "$build" >"$pending"
        echo "ok|original saved as ${build##*/}; pinned at its next start"
      else
        echo "warn|template replaced while it runs; the original is still open: --fix saves it"
      fi
    elif $live; then
      echo "fail|template replaced after creation, restarted since: likely broken; restore a backup"
    elif $FIX && prepare_vm_disk "$vm" "$vm" >/dev/null 2>&1; then
      on_current_build "$disk" "$img" && echo "ok|pinned to the build its disk fits, then moved to the current build" ||
        echo "warn|pinned to the build its disk fits; could not move it to the current build"
    elif $FIX; then
      echo "fail|template replaced after creation; no build fits its disk: restore a backup"
    else
      echo "warn|template replaced after creation: --fix looks for the build its disk fits"
    fi
    ;;
  *) echo "skip|not on a dcvm template" ;;
  esac
}

# A disk in the folder may be all that is left of a VM: only a record without one is removed.
stale_records() {
  local vm fixed=() left=() kept=()
  for vm in "$@"; do
    if compgen -G "$DATACENTER_BASE/vms/$vm/*.qcow2" >/dev/null; then
      kept+=("$vm")
    elif $FIX && "$SCRIPT_DIR/../core/delete-vm.sh" "$vm" >/dev/null 2>&1; then
      fixed+=("$vm")
    else
      left+=("$vm")
    fi
  done
  [ ${#fixed[@]} -eq 0 ] || report fixed "Owners" "removed the records, folders, static IPs and port forwards of deleted VMs: ${fixed[*]}"
  [ ${#left[@]} -eq 0 ] || report warn "Owners" "records of VMs that no longer exist: ${left[*]}: $($FIX && echo "dcvm delete <vm> says why --fix could not remove them" || echo "--fix removes them with their folders, static IPs and port forwards")"
  [ ${#kept[@]} -eq 0 ] || report warn "Owners" "records of VMs that no longer exist, with a disk still in their folder: ${kept[*]}: dcvm delete <vm> removes them, disk included"
}

# Reservations are read first: one added meanwhile belongs to a domain already defined, which the listing then has.
orphan_dhcp_hosts() {
  local hosts uuids uuid out macs="" h mac ip held n=0 kept=0 orphans=()
  hosts=$(virsh net-dumpxml --inactive -- "$NETWORK_NAME" 2>/dev/null | grep -oE "<host [^>]*mac=['\"][^'\"]+['\"][^>]*/>") || return 0
  held=$(
    read_port_mappings 2>/dev/null | awk '{ print $2 }'
    sed -n 's/^IP="\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' "$DATACENTER_BASE"/config/network/*.conf 2>/dev/null
  )
  uuids=$(virsh list --all --uuid 2>/dev/null) || return 0
  for uuid in $uuids; do
    out=$(virsh domiflist -- "$uuid" 2>/dev/null) || return 0
    macs+=$(awk '$5 ~ /:/ { print tolower($5) }' <<<"$out")$'\n'
  done
  while IFS= read -r h; do
    mac=$(sed -nE "s/.*mac=['\"]([^'\"]+)['\"].*/\1/p" <<<"$h")
    grep -qxF -- "${mac,,}" <<<"$macs" && continue
    ip=$(sed -nE "s/.* ip=['\"]([^'\"]+)['\"].*/\1/p" <<<"$h")
    # Unreserved, the address a gone VM's forward still leads to goes to the next guest dnsmasq leases.
    if [ -n "$ip" ] && grep -qxF -- "$ip" <<<"$held"; then
      kept=$((kept + 1))
    else
      orphans+=("$h")
    fi
  done <<<"$hosts"
  [ "$kept" -eq 0 ] || report skip "DHCP reservations" "kept $(plural "$kept" reservation) for a MAC no VM has: a port forward or static IP record still names the address (the reaper removes a gone VM's forwards)"
  [ ${#orphans[@]} -gt 0 ] || return 0
  if ! $FIX; then
    report warn "DHCP reservations" "$(plural ${#orphans[@]} reservation) on $NETWORK_NAME for a MAC no VM has: --fix removes them"
    return 0
  fi
  for h in "${orphans[@]}"; do
    virsh net-update "$NETWORK_NAME" delete ip-dhcp-host "$h" --config >/dev/null 2>&1 && n=$((n + 1))
    virsh net-update "$NETWORK_NAME" delete ip-dhcp-host "$h" --live >/dev/null 2>&1
  done
  if [ "$n" -eq ${#orphans[@]} ]; then
    report fixed "DHCP reservations" "removed $(plural "$n" reservation) for a MAC no VM has"
  else
    report warn "DHCP reservations" "could not remove $((${#orphans[@]} - n)) of $(plural ${#orphans[@]} reservation) for a MAC no VM has (virsh net-update)"
  fi
}

check_vms() {
  section "VMs"
  local vm disk base state ip st kind sym rows="" age pid cpu0 cpu1 err noip=()
  local entry stale=() defined
  libvirt_ready || return
  # Without libvirt every record would look stale, and --fix would drop the owners of live VMs.
  if defined=$(virsh list --all --name 2>/dev/null); then
    for entry in "${DCVM_STATE_DIR:-/var/lib/dcvm}"/vms/*; do
      [ -f "$entry" ] || continue
      vm=${entry##*/}
      safe_vm_name "$vm" || continue
      case "$(registry_get "$vm" state)" in
      deleting)
        [ -n "$(find "$entry" -mmin +5)" ] && report warn "$vm" "a delete was interrupted: the reaper finishes it (sudo dcvm reap)"
        continue
        ;;
      creating)
        [ -n "$(find "$entry" -mmin -60)" ] && continue
        if grep -qxF -- "$vm" <<<"$defined"; then
          report warn "$vm" "half-made by an interrupted create or restore: dcvm delete $vm"
        else
          report warn "$vm" "reservation of an interrupted create: the reaper releases it (sudo dcvm reap)"
        fi
        continue
        ;;
      esac
      grep -qxF -- "$vm" <<<"$defined" || stale+=("$vm")
    done
  fi
  stale_records "${stale[@]}"
  orphan_dhcp_hosts
  local unrecorded=""
  while read -r vm; do
    [ -n "$vm" ] && ! id_like_name "$vm" && [ ! -f "$(registry_file "$vm")" ] && is_vm_in_network "$vm" && unrecorded+="${unrecorded:+, }$vm"
  done <<<"${defined:-}"
  [ -z "$unrecorded" ] || report skip "No record" "$unrecorded: on $NETWORK_NAME without a dcvm record (made by an older dcvm or by hand), so treated as root's"
  while read -r vm; do
    report warn "Legacy names" "$vm: all-digit or UUID-shaped name from 0.9: no owner until renamed (shut it off, virsh domrename, then move its folder, ${DCVM_STATE_DIR:-/var/lib/dcvm}/vms/$vm and $DATACENTER_BASE/config/network/$vm.conf; docs/installation.md)"
  done < <(legacy_vm_names <<<"${defined:-}")
  while IFS=$'\t' read -r vm disk base; do
    # virsh may read such a name as another domain's ID; Legacy names covers it.
    id_like_name "$vm" && continue
    is_vm_in_network "$vm" || continue
    [ -z "$VM_FILTER" ] || [ "$vm" = "$VM_FILTER" ] || continue
    state=$(get_vm_state "$vm")
    ip=""
    [ "$state" = running ] && ip=$(get_vm_ip "$vm" 2>/dev/null)
    [[ "$ip" == *.* ]] || ip=""
    st=$(base_status "$vm" "$disk" "$base" "$state")
    kind=${st%%|*}
    case "$kind" in ok) sym=$SYM_OK ;; skip) sym=$SYM_DOT ;; warn) sym=$SYM_WARN ;; *) sym=$SYM_FAIL ;; esac
    rows+="$vm"$'\t'"$state"$'\t'"${ip:--}"$'\t'"${base##*/}"$'\t'"$sym ${st#*|}"$'\n'
    if $QUIET; then
      $FIX && [ "$kind" = ok ] && [[ "${st#*|}" =~ ^(moved|pinned|original) ]] && kind=fixed
      report "$kind" "$vm" "base: ${st#*|}"
    else
      case "$kind" in warn | fail) PROBLEMS=$((PROBLEMS + 1)) ;; esac
    fi

    if [ "$state" = running ] && [ -z "$ip" ]; then
      pid=$(pgrep -f "[g]uest=$vm," | head -1)
      age=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
      [ "${age:-0}" -gt 180 ] && noip+=("$vm:$age")
    fi
    if [ "$(virsh dominfo "$vm" 2>/dev/null | awk -F': *' '/^Autostart:/ { print $2 }')" = disable ]; then
      if [ "$(registry_get "$vm" autostart)" = off ]; then
        report skip "$vm" "autostart left off: a restored copy with another VM's static IP (change it in the guest, then virsh autostart $vm)"
      elif $FIX && virsh autostart "$vm" >/dev/null 2>&1; then
        report fixed "$vm" "autostart turned on (starts with the host)"
      else
        report warn "$vm" "does not start with the host: --fix turns autostart on"
      fi
    fi
    if [ "$state" = "shut off" ] && [ -f "$disk" ] && command_exists qemu-img && ! err=$(qemu-img info "$disk" 2>&1 >/dev/null); then
      if [[ "$err" == *'"write" lock'* ]]; then
        report fail "$vm" "its disk is locked although the VM is off: dcvm fix-lock $vm"
      else
        report warn "$vm" "qemu-img cannot read its disk: $(head -1 <<<"$err")"
      fi
    fi
  done < <(vm_disks)
  if [ -z "$rows" ]; then
    $QUIET || echo -e "  ${DIM}no dcvm VMs${NC}"
  elif ! $QUIET; then
    SECTION=""
    ui_section "VMs"
    printf 'VM\tSTATE\tIP\tBASE\tSTATUS\n%s' "$rows" | ui_table
  fi
  local item
  for item in "${noip[@]}"; do
    vm=${item%%:*} age=${item#*:}
    if $FAST; then
      report warn "$vm" "running $((age / 60)) min without an address: likely stuck at boot; dcvm console $vm"
      continue
    fi
    cpu0=$(virsh domstats "$vm" --cpu-total 2>/dev/null | sed -n 's/.*cpu.time=//p')
    sleep 1
    cpu1=$(virsh domstats "$vm" --cpu-total 2>/dev/null | sed -n 's/.*cpu.time=//p')
    report warn "$vm" "running $((age / 60)) min without an address, CPU $(((cpu1 - cpu0) / 10000000))%: likely stuck at boot; dcvm console $vm"
  done
}

check_backups() {
  section "Backups" "${DATACENTER_BASE}/backups"
  local folder recorded=0 legacy=0 missing="" sha vm newest age none=""
  for folder in "${DATACENTER_BASE}"/backups/*-????????_??????; do
    [ -d "$folder" ] || continue
    if [ -f "$folder/base" ]; then
      recorded=$((recorded + 1))
      sha=$(sed -n 's/^sha256=//p' "$folder/base")
      [ -z "$sha" ] || find_build "$sha" >/dev/null || missing+="${missing:+, }${folder##*/}"
    else
      legacy=$((legacy + 1))
    fi
  done
  report ok "Records" "$recorded with a base record, $legacy from before 0.9.9 (matched by a file system check when restored)"
  [ -n "$missing" ] && report warn "Base builds" "not on this host for $missing (restore fetches them from the archive if they are there)"
  libvirt_ready || return 0
  while read -r vm; do
    newest=$(ls -1d "${DATACENTER_BASE}/backups/$vm"-????????_?????? 2>/dev/null | sort | tail -1)
    if [ -z "$newest" ]; then
      none+="${none:+, }$vm"
    else
      age=$((($(date +%s) - $(stat -c %Y "$newest")) / 86400))
      [ "$age" -gt 30 ] && report skip "$vm" "newest backup is $age days old (dcvm backup create $vm)"
    fi
  done < <(list_datacenter_vm_names)
  [ -n "$none" ] && report skip "No backup" "$none (dcvm backup create <vm>)"
}

check_storage() {
  section "Storage" "$DATACENTER_BASE"
  local free largest=0 f size
  free=$(free_bytes "$DATACENTER_BASE" 2>/dev/null)
  for f in "$DATACENTER_BASE"/vms/*/*-disk.qcow2; do
    [ -f "$f" ] || continue
    size=$(file_bytes "$f")
    [ "$size" -gt "$largest" ] && largest=$size
  done
  if [[ ! "$free" =~ ^[0-9]+$ ]]; then
    report warn "Free space" "df could not read $DATACENTER_BASE"
  elif [ "$largest" -gt 0 ] && [ "$free" -lt "$largest" ]; then
    report fail "Free space" "$(format_bytes "$free") free; a backup of the largest VM disk needs $(format_bytes "$largest")"
  elif [ "$largest" -gt 0 ] && [ "$free" -lt $((largest * 2 + (1 << 30))) ]; then
    report warn "Free space" "$(format_bytes "$free") free; a backup keeps the largest VM ($(format_bytes "$largest") disk) off while it compresses"
  else
    report ok "Free space" "$(format_bytes "$free") free"
  fi

  local orphans="" d
  # Without libvirt every VM folder would look orphaned.
  for d in "$DATACENTER_BASE"/vms/*/; do
    [ -d "$d" ] && libvirt_ready || continue
    d=${d%/}
    check_vm_exists "${d##*/}" || orphans+="${orphans:+, }${d##*/}"
  done
  [ -n "$orphans" ] && report warn "VM folders" "no VM for $orphans in $DATACENTER_BASE/vms (remove them by hand if not needed)"

  # -cmin, not -mmin: cp -p gives a fresh copy (a rebase in progress) its source's old mtime.
  local files=() open
  open=$(find /proc/[0-9]*/fd -type l -printf '%l\n' 2>/dev/null)
  while IFS= read -r -d '' f; do
    grep -qxF -- "$f" <<<"$open" || files+=("$f")
  done < <(find "$DATACENTER_BASE/vms" "$DATACENTER_BASE/backups" "$(templates_dir)" "${DCVM_STATE_DIR:-/var/lib/dcvm}/vms" -maxdepth 2 -type f \
    \( -name '*.rebase' -o -name '.restore-*.qcow2' -o -name '*.tmp.*' -o -name '.fetch.*' -o -name '.rescue.tmp' -o -name installer.iso.part -o -path "${DCVM_STATE_DIR:-/var/lib/dcvm}/vms/*.tmp*" \) -cmin +60 -print0 2>/dev/null)
  # An interrupted backup, export or import leaves a folder that can hold a whole disk; one still written to has an open or recent file.
  while IFS= read -r -d '' d; do
    grep -qF -- "$d/" <<<"$open" || [ -n "$(find "$d" -cmin -60 -print -quit 2>/dev/null)" ] || files+=("$d")
  done < <(find "$DATACENTER_BASE/backups" -mindepth 1 -maxdepth 1 -type d \( -name '.*.part' -o -name '.export-*' -o -name '.import-*' \) -cmin +60 -print0 2>/dev/null)
  local count=${#files[@]}
  if [ "$count" -eq 0 ]; then
    report ok "Leftovers" "no files from interrupted operations"
  elif $FIX; then
    rm -rf -- "${files[@]}"
    report fixed "Leftovers" "removed $(plural "$count" item) from interrupted operations"
  else
    report warn "Leftovers" "$(plural "$count" item) from interrupted downloads, ISO uploads, record writes, backups, restores or base moves: --fix removes them"
  fi

  $FAST && return 0
  if ! command_exists qemu-img; then
    report skip "Templates" "not checked: qemu-img is not installed"
    return 0
  fi
  local img corrupt="" unchecked="" err
  for img in "$(templates_dir)"/*; do
    [ -f "$img" ] || continue
    err=$(qemu-img check -U "$img" 2>&1 >/dev/null)
    # Only 2 means corrupt: 1 is a failed check, 3 leaked clusters, 63 a format without checks.
    case $? in
    2) corrupt+="${corrupt:+, }${img##*/}" ;;
    1) unchecked+="${unchecked:+, }${img##*/}${err:+ ($(head -1 <<<"$err"))}" ;;
    esac
  done
  [ -n "$corrupt" ] && report fail "Templates" "corrupt: $corrupt (dcvm template download <image> --force)"
  [ -n "$unchecked" ] && report warn "Templates" "qemu-img could not check $unchecked"
  [ -n "$corrupt$unchecked" ] || report ok "Templates" "all pass qemu-img check"
}

check_builds() {
  section "Builds" "$(builds_dir)"
  local removed b users rows="" pending
  libvirt_ready || return 0
  if $FIX; then
    removed=$(prune_builds)
    [ -n "$removed" ] && report fixed "Removed" "unused builds: $(echo $removed)"
  fi
  $QUIET && return 0
  pending=$(cat "${DATACENTER_BASE}"/vms/*/base.pending 2>/dev/null)
  for b in "$(builds_dir)"/*; do
    [ -f "$b" ] && [ "${b##*.}" != sums ] || continue
    users=$(vm_disks | awk -F'\t' -v b="$b" '$3 == b { printf "%s%s", s, $1; s = ", " }')
    [ "$b" -ef "$(templates_dir)/$(build_image "$b")" ] && users="current template${users:+, }$users"
    grep -qxF "$b" <<<"$pending" && users+="${users:+, }VMs at their next start"
    [ "$(backup_builds | grep -cxF "$b")" -gt 0 ] && users+="${users:+, }$(plural "$(backup_builds | grep -cxF "$b")" backup)"
    if [ -z "$users" ]; then
      legacy_references && users="kept: disks or backups from before 0.9.9 may need it" || users="nothing (--fix deletes it)"
    fi
    rows+="${b##*/}"$'\t'"$users"$'\n'
  done
  ui_section "Builds" "$(builds_dir)"
  SECTION=""
  if [ -n "$rows" ]; then
    printf 'BUILD\tUSED BY\n%s' "$rows" | ui_table
  else
    echo -e "  ${DIM}none yet; dcvm records builds as VMs are created or templates downloaded${NC}"
  fi
}

show_help() {
  ui_help <<EOF
dcvm doctor - check the host, network, VMs, base images, backups and storage

Usage: dcvm doctor [--fix] [--quiet] [--only <areas>] [--vm <name>]

Checks:
  host        KVM and libvirt, missing tools, services, old dcvm aliases, newer dcvm
  network     the dcvm network, IP forwarding, port forward rules, stale DHCP leases
  vms         base image of each VM, VMs stuck at boot, autostart, locked disks,
              records of gone VMs, interrupted deletes and creates, DHCP reservations
  backups     base records, missing builds, VMs without a recent backup
  storage     free space for backups, orphan VM folders, leftovers, corrupt templates
  builds      the base builds kept in templates/builds/ and what uses them

Options:
  --fix              repair what is safe (network, IP forwarding, port forwards,
                     stale leases, aliases, services, autostart, base images,
                     unused builds, leftovers, records of gone VMs without
                     a disk, DHCP reservations of gone VMs)
  --quiet            print only problems and fixes; exit 1 when problems remain
  --only <areas>     comma separated, e.g. --only network,vms
  --vm <name>        only this VM in the vms area
  --fast             skip the slow checks (newer version, template integrity)
  --summary          one line, and only when there are problems (for dcvm status)
EOF
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
    --fix) FIX=true ;;
    --quiet | -q) QUIET=true ;;
    --fast) FAST=true ;;
    --summary) SUMMARY=true QUIET=true FAST=true ;;
    --only)
      [ -n "${2:-}" ] || need_value "$1"
      ONLY="$2"
      shift
      ;;
    --vm)
      [ -n "${2:-}" ] || need_value "$1"
      VM_FILTER="$2"
      shift
      ;;
    -h | --help | help)
      show_help
      return 0
      ;;
    *) die invalid-argument "Unknown option: $1 (dcvm doctor --help)" ;;
    esac
    shift
  done
  local area
  for area in ${ONLY//,/ }; do
    [[ ",host,network,vms,backups,storage,builds," == *",$area,"* ]] || die invalid-argument "Unknown area: $area (host, network, vms, backups, storage, builds)"
  done
  load_dcvm_config
  require_root
  # Modules run doctor after a failure; its checks cover every user's VMs.
  if [ "$(caller_role)" = user ]; then
    echo -e "  ${DIM}If this keeps failing, an admin can check the host: dcvm doctor${NC}"
    return 0
  fi
  # A typo'd name would otherwise match no VM and report a healthy host; a libvirt that is down is doctor's to report.
  if [ -n "$VM_FILTER" ] && libvirt_probe && ! check_vm_exists "$VM_FILTER"; then
    die not-found "VM '$VM_FILTER' does not exist"
  fi

  if $SUMMARY; then
    for area in ${ONLY//,/ }; do "check_$area"; done >/dev/null 2>&1
    [ "$PROBLEMS" -eq 0 ] || echo -e "${YELLOW}${SYM_WARN}${NC} $(plural "$PROBLEMS" problem) found  ${DIM}dcvm doctor shows them${NC}"
    [ "$PROBLEMS" -eq 0 ]
    return
  fi

  $QUIET || ui_title "Doctor" "${ONLY//,/, }$($FIX && echo " ${SYM_DOT} fixing")"
  for area in ${ONLY//,/ }; do "check_$area"; done

  if [ "$PROBLEMS" -eq 0 ]; then
    $QUIET || ui_done ok "No problems found"
  elif $FIX; then
    ui_done warn "$(plural "$PROBLEMS" problem) left" "see the lines marked ! and ✗"
  else
    ui_done warn "$(plural "$PROBLEMS" problem) found" "dcvm doctor --fix repairs what it safely can"
  fi
  $QUIET || echo ""
  [ "$PROBLEMS" -eq 0 ]
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
