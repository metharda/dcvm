#!/usr/bin/env bash
# Puts the recording host into the starting state of a tape (see the table in
# docs/development.md). Runs as root on the host, before the tape, off camera.
#   prepare.sh hero|backup|daily|agent-loop|users|agent-isolation|agent-ttl|screens
set -euo pipefail

src=${DCVM_SRC:-/root/dcvm-src}
password=$(cat /root/.demo-pass)
ubuntu_image="ubuntu-24.04-server-cloudimg-amd64.img"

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

delete_vm() {
  local vm
  for vm in "$@"; do
    vm_exists "$vm" && dcvm delete "$vm" --yes >/dev/null
  done
  return 0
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
  vm_exists web || dcvm create web -f -p "$password" -k nginx --ip 10.10.10.50 >/dev/null
  wait_for curl -sf -o /dev/null 10.10.10.50
  wait_for ssh -o ConnectTimeout=3 ubuntu@10.10.10.50 true
  ;;
daily)
  wait_for curl -sf -o /dev/null 10.10.10.50
  dcvm template download debian-13-genericcloud-amd64.qcow2 >/dev/null
  vm_exists ctf || dcvm create ctf -f -p "$password" -o 1 >/dev/null
  wait_for sh -c 'ip=$(virsh domifaddr ctf --source lease | awk "/ipv4/ {print \$4}" | cut -d/ -f1); [ -n "$ip" ] && ssh -o ConnectTimeout=3 debian@"$ip" true'
  ;;
agent-loop)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  command -v jq >/dev/null || apt-get install -y -qq jq >/dev/null
  dcvm_user agent
  delete_vm vm1
  home=$(home_of agent)
  rm -rf "$home/project"
  cp -r "$src/docs/demo/sample-project" "$home/project"
  chown -R agent: "$home/project"
  install -m 755 -o agent -g agent "$src/docs/demo/capture-hero.sh" "$home/capture-hero.sh"
  ;;
users)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  make_account alice
  make_account bob
  delete_vm lab1 lab2 lab
  install -d -m 755 /etc/dcvm
  printf '%s\n' '# every student' 'vms=2' 'memory_mb=4096' '# bob gets less' 'user.bob.memory_mb=1024' >/etc/dcvm/limits.conf
  chmod 644 /etc/dcvm/limits.conf
  ;;
agent-isolation)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  dcvm_user agent
  dcvm_user alice
  vm_exists lab || as_user alice dcvm create lab -f --ip 10.10.10.60 >/dev/null
  as_user alice dcvm unshare lab >/dev/null
  vm_exists vm1 || as_user agent dcvm create vm1 -f >/dev/null
  as_user alice dcvm wait lab --timeout 900 >/dev/null
  as_user agent dcvm wait vm1 --timeout 900 >/dev/null
  # The first exec stores the VM's host key; keep that off camera.
  as_user agent dcvm exec vm1 -- true
  ;;
agent-ttl)
  install_dcvm
  dcvm template download "$ubuntu_image" >/dev/null
  command -v jq >/dev/null || apt-get install -y -qq jq >/dev/null
  dcvm_user agent
  delete_vm vm1
  ;;
*)
  echo "unknown tape: $1" >&2
  exit 1
  ;;
esac
