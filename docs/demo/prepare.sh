#!/usr/bin/env bash
# Puts the recording host into the starting state of a tape (see the table in
# docs/development.md). Runs as root on the host, before the tape, off camera.
# Meant for throwaway hosts (a GitHub runner or a nested test host): it adds
# accounts and VMs. It deletes only VMs of the tape's own users and refuses
# others; `cleanup` puts back the limits.conf it replaced.
#   prepare.sh hero|backup|daily|agent-loop|users|agent-isolation|agent-ttl|screens|cleanup
set -euo pipefail

src=${DCVM_SRC:-/root/dcvm-src}
password=$(cat /root/.demo-pass)
ubuntu_image="ubuntu-24.04-server-cloudimg-amd64.img"
limits=/etc/dcvm/limits.conf

install_dcvm() {
  command -v dcvm >/dev/null && return 0
  # No terminal: the installer takes its defaults and skips the NFS share.
  bash "$src/lib/installation/install-dcvm.sh" </dev/null >/dev/null
}

wait_for() {
  local _
  for _ in $(seq 120); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 5
  done
  echo "timed out waiting for: $*" >&2
  return 1
}

vm_exists() { virsh dominfo "$1" >/dev/null 2>&1; }

die() {
  echo "prepare.sh: $*" >&2
  exit 1
}

owner_of() { dcvm info "$1" --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("owner") or "")'; }

need_owner() {
  local user=$1 vm=$2 owner
  owner=$(owner_of "$vm") || true
  [ "$owner" = "$user" ] || die "VM $vm belongs to ${owner:-someone else}, not $user; remove or rename it first"
}

delete_vm() {
  local user=$1 vm
  shift
  for vm in "$@"; do
    vm_exists "$vm" || continue
    need_owner "$user" "$vm"
    dcvm delete "$vm" --yes >/dev/null
  done
}

need_jq() {
  command -v jq >/dev/null && return 0
  apt-get update -qq >/dev/null
  apt-get install -y -qq jq >/dev/null
}

place() {
  local from=$1 to=$2 user=$3
  if [ -e "$to" ]; then
    diff -rq "$from" "$to" >/dev/null || die "$to exists and isn't the demo's copy; move it away first"
    return 0
  fi
  cp -r "$from" "$to"
  chown -R "$user:" "$to"
}

save_limits() {
  [ -e "$limits.pre-demo" ] || [ -e "$limits.pre-demo-none" ] && return 0
  if [ -e "$limits" ]; then
    cp -p "$limits" "$limits.pre-demo"
  else
    install -d -m 755 /etc/dcvm
    : >"$limits.pre-demo-none"
  fi
}

restore_limits() {
  if [ -e "$limits.pre-demo" ]; then
    mv "$limits.pre-demo" "$limits"
  elif [ -e "$limits.pre-demo-none" ]; then
    rm -f "$limits" "$limits.pre-demo-none"
  fi
}

home_of() { getent passwd "$1" | cut -d: -f6; }

make_account() {
  local user=$1 home
  id "$user" >/dev/null 2>&1 || useradd -m -s /bin/bash "$user"
  home=$(home_of "$user")
  install -m 600 -o "$user" -g "$user" /root/.demo-pass "$home/.demo-pass"
  [ -f "$home/.ssh/id_ed25519" ] ||
    runuser -l "$user" -c 'mkdir -p -m 700 ~/.ssh && ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519' </dev/null
}

dcvm_user() {
  make_account "$1"
  dcvm user add "$1" >/dev/null
}

as_user() {
  local user=$1
  shift
  # No terminal, like an agent: dcvm asks nothing.
  runuser -l "$user" -c "DCVM_PASSWORD=\$(cat ~/.demo-pass) $(printf '%q ' "$@")" </dev/null
}

case "${1:?tape}" in
screens) ;;
hero)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  ;;
backup)
  if vm_exists web; then need_owner root web; else dcvm create web -f -p "$password" -k nginx --ip 10.10.10.50 >/dev/null; fi
  wait_for curl -sf -o /dev/null 10.10.10.50
  wait_for ssh -o ConnectTimeout=3 ubuntu@10.10.10.50 true
  ;;
daily)
  wait_for curl -sf -o /dev/null 10.10.10.50
  dcvm template download debian-13-genericcloud-amd64.qcow2 >/dev/null
  if vm_exists ctf; then need_owner root ctf; else dcvm create ctf -f -p "$password" -o 1 >/dev/null; fi
  wait_for sh -c 'ip=$(virsh domifaddr ctf --source lease | awk "/ipv4/ {print \$4}" | cut -d/ -f1); [ -n "$ip" ] && ssh -o ConnectTimeout=3 debian@"$ip" true'
  ;;
agent-loop)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  need_jq
  dcvm_user agent
  delete_vm agent vm1
  home=$(home_of agent)
  place "$src/docs/demo/sample-project" "$home/project" agent
  place "$src/docs/demo/capture-hero.sh" "$home/capture-hero.sh" agent
  ;;
users)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  make_account alice
  make_account bob
  delete_vm alice lab1 lab
  delete_vm bob lab2
  save_limits
  printf '%s\n' '# every student' 'vms=2' 'memory_mb=4096' '# bob gets less' 'user.bob.memory_mb=1024' >"$limits"
  chmod 644 "$limits"
  ;;
agent-isolation)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  dcvm_user agent
  dcvm_user alice
  if vm_exists lab; then need_owner alice lab; else as_user alice dcvm create lab -f --ip 10.10.10.60 >/dev/null; fi
  as_user alice dcvm unshare lab >/dev/null
  if vm_exists vm1; then need_owner agent vm1; else as_user agent dcvm create vm1 -f >/dev/null; fi
  as_user alice dcvm wait lab --timeout 900 >/dev/null
  as_user agent dcvm wait vm1 --timeout 900 >/dev/null
  # The tape's pings go through exec: check it works before the camera runs.
  as_user agent dcvm exec vm1 -- true
  ;;
agent-ttl)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  need_jq
  dcvm_user agent
  delete_vm agent vm1
  ;;
cleanup)
  restore_limits
  ;;
*)
  echo "unknown tape: $1" >&2
  exit 1
  ;;
esac
