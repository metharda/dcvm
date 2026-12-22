#!/usr/bin/env bash

_dcvm_commands() {
  local commands=(
    create
    create-iso
    delete
    list
    status
    info
    wait
    start
    stop
    restart
    console
    ssh
    exec
    cp
    relay
    protect
    unprotect
    share
    unshare
    ttl
    egress
    network
    backup
    restore
    template
    storage
    doctor
    fix-lock
    user
    owner
    whoami
    agent-shell
    reap
    self-update
    update
    uninstall
    version
    -v
    help
  )
  echo "${commands[*]}"
}

# dcvm's own VMs, as the caller may see them (other libvirt domains and other users' VMs are left out).
_dcvm_vm_list() {
  command -v dcvm >/dev/null 2>&1 || return 0
  dcvm list --json 2>/dev/null | grep -o '"name":"[^"]*"' | cut -d'"' -f4
}

# Root and dcvm-admin act on every VM; the server lets users act only on their own.
_dcvm_admin() { [ "$EUID" -eq 0 ] || [[ " $(id -nG 2>/dev/null) " == *" dcvm-admin "* ]]; }

_dcvm_dhcp_subs() { echo "show clear cleanup renew files help"; }
_dcvm_ports_subs() { echo "setup show add remove rules apply clear test help"; }

_dcvm_backup_subs() {
  echo "create restore list delete export import ssh-setup troubleshoot help"
}

_dcvm_backup_dir() {
  local cfg="/etc/dcvm-install.conf"
  local base="/srv/datacenter"
  if [ -r "$cfg" ]; then
    local val
    val=$(grep -E '^DATACENTER_BASE=' "$cfg" | tail -1 | cut -d= -f2-)
    val="${val%\"}"
    val="${val#\"}"
    val="${val%\'}"
    val="${val#\'}"
    [ -n "$val" ] && base="$val"
  fi
  echo "$base/backups"
}

_dcvm_backup_dates_for_vm() {
  local vm_name="$1"
  [ -z "$vm_name" ] && return 0
  local dir
  dir="$(_dcvm_backup_dir)"
  [ -d "$dir" ] || return 0

  local -a ts_list=()

  while IFS= read -r path; do
    [ -z "$path" ] && continue
    local base=$(basename "$path")
    local ts="${base#${vm_name}-}"
    [[ "$ts" =~ ^[0-9]{8}_[0-9]{6}$ ]] && ts_list+=("$ts")
  done < <(compgen -G "$dir/${vm_name}-????????_??????" 2>/dev/null || printf '')

  while IFS= read -r path; do
    [ -z "$path" ] && continue
    local base=$(basename "$path")
    local ts="${base#${vm_name}-disk-}"
    ts="${ts%.qcow2.gz}"
    ts="${ts%.qcow2}"
    [[ "$ts" =~ ^[0-9]{8}_[0-9]{6}$ ]] && ts_list+=("$ts")
  done < <(compgen -G "$dir/${vm_name}-disk-*.qcow2*" 2>/dev/null || printf '')

  [ ${#ts_list[@]} -eq 0 ] && return 0

  declare -A day_count
  local sorted_ts
  sorted_ts=$(printf "%s\n" "${ts_list[@]}" | sort -u)
  local result=""
  while IFS= read -r ts; do
    [ -z "$ts" ] && continue
    local yyyy="${ts:0:4}"
    local mm="${ts:4:2}"
    local dd="${ts:6:2}"
    local dmy="${dd}.${mm}.${yyyy}"
    local n="${day_count[$dmy]:-0}"
    n=$((n + 1))
    day_count[$dmy]=$n
    result+="${dmy}-${n} "
  done <<<"$sorted_ts"
  echo "$result"
}

_dcvm_lease_macs() {
  local bridge="${BRIDGE_NAME:-virbr-dc}"
  local status_file="${DNSMASQ_DIR:-/var/lib/libvirt/dnsmasq}/${bridge}.status"
  [ -r "$status_file" ] || return 0
  jq -r '.[]? | ."mac-address" // empty | ascii_downcase' "$status_file" 2>/dev/null | sort -u
}

_dcvm_completion() {
  local cur prev words cword
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD - 1]}"

  if [[ ${COMP_CWORD} -eq 1 ]]; then
    COMPREPLY=($(compgen -W "$(_dcvm_commands)" -- "$cur"))
    return 0
  fi

  local cmd="${COMP_WORDS[1]}"

  case "$cmd" in
  info | protect | unprotect | share | unshare | ssh | exec | fix-lock | restore)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
    ;;

  relay)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
    [[ ${COMP_CWORD} -eq 3 ]] && COMPREPLY=($(compgen -W "22 80 443" -- "$cur"))
    ;;

  ttl)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
    [[ ${COMP_CWORD} -eq 3 ]] && COMPREPLY=($(compgen -W "1h 1d off --json" -- "$cur"))
    ;;

  egress)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
    [[ ${COMP_CWORD} -eq 3 ]] && COMPREPLY=($(compgen -W "open none --json" -- "$cur"))
    ;;

  wait)
    if [[ "$prev" == --timeout ]]; then
      COMPREPLY=($(compgen -W "60 600 3600" -- "$cur"))
    elif [[ ${COMP_CWORD} -eq 2 && "$cur" != -* ]]; then
      COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
    else
      COMPREPLY=($(compgen -W "--ready --timeout --json" -- "$cur"))
    fi
    ;;

  delete | start | stop | restart | console)
    if [[ "$cur" == -* ]]; then
      case "$cmd" in
      delete) COMPREPLY=($(compgen -W "--yes --force --json $(_dcvm_admin && echo --all)" -- "$cur")) ;;
      start | restart) COMPREPLY=($(compgen -W "--all" -- "$cur")) ;;
      stop) COMPREPLY=($(compgen -W "--all --force" -- "$cur")) ;;
      esac
    elif [[ ${COMP_CWORD} -ge 2 ]]; then
      local already_selected=""
      local i
      for ((i = 2; i < COMP_CWORD; i++)); do
        already_selected+=" ${COMP_WORDS[i]}"
      done
      local available_vms=""
      local vm
      for vm in $(_dcvm_vm_list); do
        if [[ ! " $already_selected " =~ " $vm " ]]; then
          available_vms+="$vm "
        fi
      done
      COMPREPLY=($(compgen -W "$available_vms" -- "$cur"))
    fi
    ;;

  create)
    COMPREPLY=()
    [[ "$prev" == -o || "$prev" == --os ]] && COMPREPLY=($(compgen -W "1 2 3 4 5 6 7 8 9 10" -- "$cur"))
    ;;

  list | whoami | version)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "--json" -- "$cur"))
    ;;

  agent-shell)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "--name --help" -- "$cur"))
    ;;

  reap)
    [[ ${COMP_CWORD} -eq 2 ]] && COMPREPLY=($(compgen -W "--dry-run" -- "$cur"))
    ;;

  backup)
    if [[ ${COMP_CWORD} -eq 2 ]]; then
      COMPREPLY=($(compgen -W "$(_dcvm_backup_subs)" -- "$cur"))
    else
      local sub="${COMP_WORDS[2]}"
      case "$sub" in
      create | delete | export | troubleshoot | ssh-setup)
        if [[ ${COMP_CWORD} -eq 3 ]]; then
          COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
        else
          COMPREPLY=()
        fi
        ;;
      restore)
        if [[ ${COMP_CWORD} -eq 3 ]]; then
          COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
        elif [[ ${COMP_CWORD} -eq 4 ]]; then
          local vm_name="${COMP_WORDS[3]}"
          local _dates
          _dates=$(_dcvm_backup_dates_for_vm "$vm_name")
          COMPREPLY=($(compgen -W "latest $_dates" -- "$cur"))
        else
          COMPREPLY=()
        fi
        ;;
      list)
        if [[ ${COMP_CWORD} -eq 3 ]]; then
          COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
        fi
        ;;
      esac
    fi
    ;;

  network)
    if [[ ${COMP_CWORD} -eq 2 ]]; then
      COMPREPLY=($(compgen -W "show info status start stop restart leases bridge ip-forwarding config ports dhcp vnc help" -- "$cur"))
    else
      local sub1="${COMP_WORDS[2]}"
      case "$sub1" in
      start | stop | restart)
        COMPREPLY=($(compgen -W "--dry-run" -- "$cur"))
        ;;
      status | leases | bridge | config)
        COMPREPLY=()
        ;;
      ip-forwarding)
        if [[ ${COMP_CWORD} -eq 3 ]]; then
          COMPREPLY=($(compgen -W "on off show" -- "$cur"))
        else
          COMPREPLY=($(compgen -W "--dry-run" -- "$cur"))
        fi
        ;;
      ports)
        if [[ ${COMP_CWORD} -eq 3 ]]; then
          COMPREPLY=($(compgen -W "$(_dcvm_ports_subs)" -- "$cur"))
        else
          case "${COMP_WORDS[3]}" in
          add | remove) COMPREPLY=($(compgen -W "$([[ ${COMP_CWORD} -eq 4 ]] && _dcvm_vm_list) --dry-run" -- "$cur")) ;;
          setup | apply | clear) COMPREPLY=($(compgen -W "--dry-run" -- "$cur")) ;;
          esac
        fi
        ;;
      vnc)
        [[ ${COMP_CWORD} -eq 3 ]] && COMPREPLY=($(compgen -W "enable disable status help" -- "$cur"))
        [[ ${COMP_CWORD} -eq 4 ]] && COMPREPLY=($(compgen -W "$(_dcvm_vm_list)" -- "$cur"))
        ;;
      dhcp)
        if [[ ${COMP_CWORD} -eq 3 ]]; then
          COMPREPLY=($(compgen -W "$(_dcvm_dhcp_subs)" -- "$cur"))
        else
          local sub2="${COMP_WORDS[3]}"
          case "$sub2" in
          clear)
            # Lease MACs name other users' VMs; dhcp is an admin command.
            if ! _dcvm_admin; then
              COMPREPLY=()
            elif [[ ${COMP_CWORD} -eq 4 ]]; then
              COMPREPLY=($(compgen -W "$(_dcvm_vm_list) $(_dcvm_lease_macs) --dry-run" -- "$cur"))
            else
              COMPREPLY=($(compgen -W "--dry-run" -- "$cur"))
            fi
            ;;
          cleanup | renew)
            COMPREPLY=($(compgen -W "--dry-run" -- "$cur"))
            ;;
          esac
        fi
        ;;
      show | info | help)
        COMPREPLY=()
        ;;
      esac
    fi
    ;;

  *) ;;
  esac
}

if [ -n "${BASH_VERSION-}" ]; then
  complete -F _dcvm_completion dcvm
fi

if [ -n "${ZSH_VERSION-}" ]; then
  autoload -Uz bashcompinit 2>/dev/null && bashcompinit
  if typeset -f complete >/dev/null 2>&1; then
    complete -F _dcvm_completion dcvm
  fi
fi
