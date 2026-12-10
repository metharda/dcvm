#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/common.sh"

usage() {
  ui_help <<EOF
dcvm ssh | exec | cp | relay - use a VM over SSH with your own key

Usage:
  dcvm ssh <vm> [-- <command>]      Log in, or run a command with a terminal
  dcvm exec <vm> -- <command>       Run a command without a terminal; exits with its status
  dcvm cp <src> <dst>               Copy files; write the VM side as <vm>:<path>
                                    (a local name with a colon needs ./ in front: ./a:b.txt)
  dcvm relay <vm> [port]            Connect stdin and stdout to a port of your VM (default 22)
                                    through the dcvm service, e.g. as ssh's ProxyCommand

Examples:
  dcvm ssh web
  dcvm exec web -- 'cd app && make test'
  dcvm cp ./app web:/home/ubuntu/app
  dcvm cp web:/var/log/syslog .
  ssh -o ProxyCommand='dcvm relay web %p' ubuntu@web
  printf 'GET / HTTP/1.0\r\n\r\n' | dcvm relay web 80
EOF
}

# Host records only (the lease by MAC, then the static record): the guest agent could name another VM's address.
relay_address() {
  local vm="$1" state ip
  virsh list --all --name >/dev/null 2>&1 || die libvirt-unavailable "libvirt is not answering; an admin can check: dcvm doctor"
  if ! safe_vm_name "$vm" || ! vm_visible "$vm" || ! check_vm_exists "$vm" || ! is_vm_in_network "$vm"; then
    die not-found "you have no VM named $vm"
  fi
  state=$(get_vm_state "$vm")
  [ "$state" != "shut off" ] || die failed "$vm is shut off; start it first: dcvm start $vm"
  [ "$state" = running ] || die failed "$vm is $state, not running (dcvm info $vm)"
  ip=$(get_vm_ip_trusted "$vm") || die failed "$vm has no address yet; wait for it to boot (dcvm info $vm)"
  ! ip_held_by_other_vm "$ip" "$vm" || die failed "$vm's address $ip is also held by another VM; an admin can check: dcvm network dhcp show"
  echo "$ip"
}

VM_IP="" VM_USER="" VM_ALIAS="" VM_STATE=""
resolve_vm() {
  local info entry="$SCRIPT_DIR/../../dcvm"
  # Installed, ../../dcvm is the library directory itself; the command sits in /usr/local/bin.
  [ -f "$entry" ] || entry=/usr/local/bin/dcvm
  info=$("$entry" info "$1" --json) || exit
  # No process substitution here: bash 5.0 leaves its subshell running, exec makes it ssh's child, and its SIGCHLD ends OpenSSH 8.2's banner wait.
  read -r VM_IP VM_USER VM_ALIAS VM_STATE <<<"$(python3 -I -S -c '
import json, sys
i = json.loads(sys.stdin.read())
print(i.get("ip") or "-", i.get("user") or "-", "dcvm-%s-%s" % (i.get("name"), i.get("created") or 0), (i.get("state") or "-").replace(" ", "_"))' <<<"$info")"
  if [ "$VM_STATE" = shut_off ]; then
    print_error "$1 is shut off; start it first: dcvm start $1"
    exit 1
  elif [ "$VM_STATE" != running ]; then
    print_error "$1 is ${VM_STATE//_/ }, not running (dcvm info $1)"
    exit 1
  fi
  if [ "$VM_USER" = - ]; then
    print_error "dcvm doesn't know $1's login user (an ISO install, or a VM without its cloud-init files); use ssh yourself"
    exit 1
  fi
  if [ "$VM_IP" = - ]; then
    print_error "$1 has no address yet; wait for it to boot (dcvm info $1)"
    exit 1
  fi
}

ssh_opts() {
  local k
  mkdir -p -m 700 "$HOME/.ssh"
  printf '%s\n' -o "HostKeyAlias=$VM_ALIAS" -o "UserKnownHostsFile=$HOME/.ssh/dcvm_known_hosts" \
    -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o ConnectTimeout=10
  # With a pty, ~C -R would open forwards on the host to other owners' VMs (ssh enables ~C by default before OpenSSH 9.2).
  [ "${DCVM_AGENT_SHELL:-}" != 1 ] ||
    printf '%s\n' -o EscapeChar=none -o ClearAllForwardings=yes -o ForwardAgent=no -o PermitLocalCommand=no
  # create sends a key from $HOME/.ssh (read_key in dcvm-client.py), but ssh looks in the passwd home.
  for k in id_ed25519 id_ecdsa id_rsa; do
    [ ! -f "$HOME/.ssh/$k" ] || printf '%s\n' -o "IdentityFile=$HOME/.ssh/$k"
  done
}

main() {
  local cmd="${1:-}" a
  shift || true
  # Help anywhere before "--"; after it, --help belongs to the remote command.
  for a in "$@"; do
    [ "$a" = -- ] && break
    case "$a" in -h | --help)
      usage
      return 0
      ;;
    esac
  done
  case "$cmd" in
  ssh | exec)
    local vm="${1:-}"
    case "$vm" in "" | -h | --help)
      usage
      [ -n "$vm" ] || return "$(error_status invalid-argument)"
      return
      ;;
    esac
    shift
    [ "${1:-}" = -- ] && shift
    local command="$*"
    # A blank command would make ssh open a login shell.
    if [ "$cmd" = exec ] && [ -z "${command//[[:space:]]/}" ]; then
      die invalid-argument "Usage: dcvm exec <vm> -- <command>"
    fi
    resolve_vm "$vm"
    local opts
    mapfile -t opts <<<"$(ssh_opts)"
    if [ "$cmd" = exec ]; then
      exec ssh "${opts[@]}" -o BatchMode=yes -T "$VM_USER@$VM_IP" -- "$@"
    fi
    exec ssh "${opts[@]}" "$([ -t 0 ] && echo -t || echo -T)" "$VM_USER@$VM_IP" -- "$@"
    ;;
  cp)
    case "${1:-}" in -h | --help)
      usage
      return 0
      ;;
    esac
    [ $# -eq 2 ] || {
      usage
      return "$(error_status invalid-argument)"
    }
    local src="$1" dst="$2" vm="" opts
    if [[ "$src" == *:* && "$src" != /* && "$src" != .* ]]; then
      vm=${src%%:*}
      resolve_vm "$vm"
      src="$VM_USER@$VM_IP:${src#*:}"
    fi
    if [[ "$dst" == *:* && "$dst" != /* && "$dst" != .* ]]; then
      [ -z "$vm" ] || die invalid-argument "dcvm cp copies between this machine and one VM, not from VM to VM"
      vm=${dst%%:*}
      resolve_vm "$vm"
      dst="$VM_USER@$VM_IP:${dst#*:}"
    fi
    [ -n "$vm" ] || die invalid-argument "One side must be <vm>:<path>"
    mapfile -t opts <<<"$(ssh_opts)"
    scp -r -q "${opts[@]}" -o BatchMode=yes -- "$src" "$dst" && return 0
    local rc=$?
    # scp's own statuses (255 for most errors) are not dcvm's; only a signal's 128+N passes through.
    [ "$rc" -gt 128 ] && [ "$rc" -lt 255 ] && return "$rc"
    die failed "dcvm cp could not copy (scp exit status $rc); scp's message above says why"
    ;;
  relay)
    local vm="${1:-}" port="${2:-22}" ip
    if [ $# -lt 1 ] || [ $# -gt 2 ] || [[ "$vm" == -* ]]; then
      usage
      return "$(error_status invalid-argument)"
    fi
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ] || die invalid-argument "The port must be a number from 1 to 65535: $port"
    # The service checks the caller's own stdout; here it is the service's pipe.
    if [ "${DCVM_RELAY_RESOLVE:-}" != 1 ] && [ -t 1 ]; then
      die invalid-argument "dcvm relay writes the VM's raw bytes to stdout, which is a terminal: use it as an ssh ProxyCommand or pipe it to a program"
    fi
    load_dcvm_config
    ip=$(relay_address "$vm") || return
    if [ "${DCVM_RELAY_RESOLVE:-}" = 1 ]; then
      echo "$ip"
      return 0
    fi
    exec python3 -I -S "$SCRIPT_DIR/../server/dcvm-server.py" --splice "$ip" "$port"
    ;;
  *) usage ;;
  esac
}

main "$@"
