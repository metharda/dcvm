#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR source=lib/tools.sh
. "$BENCH_DIR/lib/tools.sh"

ALL_TOOLS=(dcvm multipass vagrant virt-install docker)
TOOLS=("${ALL_TOOLS[@]}")
RUNS=5
OUT=""
BENCH_PAUSE=10
BENCH_RUNS=/dev/null
BENCH_LIVE=()
declare -A BENCH_NAME=([dcvm]=dcvm [multipass]=Multipass [vagrant]=Vagrant ["virt-install"]=virt-install [docker]=Docker)
declare -A BENCH_KIND=([dcvm]=vm [multipass]=vm [vagrant]=vm ["virt-install"]=vm [docker]=container)
declare -A EXTRA_DISK=() IDLE_MEM=()

usage() {
  cat <<'EOF'
Usage: run.sh [--dry-run] [--runs N] [--tools dcvm,multipass,vagrant,virt-install,docker] [--out FILE]

Times dcvm, Multipass, Vagrant (vagrant-libvirt), plain virt-install and Docker
on this host and writes the results as JSON (default: results/<date>-<host>.json).
Run it as root on an otherwise idle host. See README.md for the method.

  --dry-run   print each command it would run, one per line; write nothing
  --runs N    timed runs per tool (default 5)
  --tools     comma-separated subset of the tools above
  --out FILE  where to write the results
EOF
}

die() {
  printf 'run.sh: %s\n' "$*" >&2
  exit 1
}

log() { printf '[%s] %s\n' "$(date +%T)" "$*" >&2; }

parse_args() {
  local list tool
  while [ $# -gt 0 ]; do
    case $1 in
    --dry-run) BENCH_DRY=1 ;;
    --runs)
      [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--runs needs a positive whole number"
      RUNS=$2
      shift
      ;;
    --tools)
      [ -n "${2:-}" ] || die "--tools needs a list, e.g. --tools dcvm,docker"
      IFS=, read -r -a list <<<"$2"
      for tool in "${list[@]}"; do
        [[ " ${ALL_TOOLS[*]} " == *" $tool "* ]] || die "unknown tool '$tool' (known: ${ALL_TOOLS[*]})"
      done
      TOOLS=()
      for tool in "${ALL_TOOLS[@]}"; do
        [[ ",$2," == *",$tool,"* ]] && TOOLS+=("$tool")
      done
      shift
      ;;
    --out)
      [ -n "${2:-}" ] || die "--out needs a file name"
      OUT=$2
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "unknown option '$1' (see --help)" ;;
    esac
    shift
  done
}

fn() { printf 'bench_%s_%s' "${1//-/_}" "$2"; }
uses() { [[ " ${TOOLS[*]} " == *" $1 "* ]]; }
uses_libvirt() { uses dcvm || uses vagrant || uses virt-install; }

require_commands() {
  local cmd missing=()
  local cmds=(jq ssh ssh-keygen du ps awk lsblk lscpu findmnt timeout)
  uses dcvm && cmds+=(dcvm)
  uses multipass && cmds+=(multipass)
  uses vagrant && cmds+=(vagrant)
  uses virt-install && cmds+=(virt-install qemu-img qemu-system-x86_64 genisoimage curl)
  uses_libvirt && cmds+=(virsh)
  uses docker && cmds+=(docker)
  for cmd in "${cmds[@]}"; do command -v "$cmd" >/dev/null || missing+=("$cmd"); done
  [ "${#missing[@]}" -eq 0 ] || die "missing commands: ${missing[*]}"
  if uses vagrant; then
    # grep -q would close the pipe early, and pipefail would count the writer's SIGPIPE as a failure.
    grep -q '^vagrant-libvirt ' <<<"$(vagrant plugin list 2>/dev/null)" || die "the vagrant-libvirt plugin is not installed"
  fi
  if uses multipass; then
    [ -r "$BENCH_MULTIPASS_DATA/ssh-keys/id_rsa" ] || die "can't read Multipass's SSH key at $BENCH_MULTIPASS_DATA/ssh-keys/id_rsa"
  fi
  if uses virt-install; then
    grep -Eq '^Active: +yes' <<<"$(virsh -c "$BENCH_LIBVIRT" net-info default 2>/dev/null)" ||
      die "virt-install uses libvirt's network 'default', which is not active (virsh net-start default)"
  fi
}

running_vms() {
  if dry; then
    show virsh -c "$BENCH_LIBVIRT" list --name --state-running
    show pgrep -a qemu-system
    return
  fi
  if uses_libvirt; then virsh -c "$BENCH_LIBVIRT" list --name --state-running | sed '/^$/d' || return; fi
  pgrep -a qemu-system || true
}

leftovers() {
  if dry; then
    uses_libvirt && show virsh -c "$BENCH_LIBVIRT" list --all --name
    uses multipass && show multipass list --format csv
    uses docker && show docker ps -a --format '{{.Names}}'
    return 0
  fi
  {
    if uses_libvirt; then virsh -c "$BENCH_LIBVIRT" list --all --name; fi
    if uses multipass; then multipass list --format csv | awk -F, 'NR > 1 { print $1 }'; fi
    if uses docker; then docker ps -a --format '{{.Names}}'; fi
  } 2>/dev/null | grep '^bench-' | sort -u || true
}

preflight() {
  local busy left
  busy=$(running_vms) || die "can't list the running VMs (is libvirtd running?)"
  [ -z "$busy" ] || die "other VMs are running; stop them first, the benchmark needs an idle host:
$busy"
  left=$(leftovers)
  [ -z "$left" ] || die "found bench-* machines from an earlier run; remove them by hand first:
$left"
  if ! dry && uses docker && [ -n "$(docker ps -q)" ]; then
    log "warning: Docker containers are running; they share the host with the benchmark"
  fi
}

track() { BENCH_LIVE+=("$1 $2"); }

untrack() {
  local entry kept=()
  for entry in "${BENCH_LIVE[@]}"; do [ "$entry" = "$1 $2" ] || kept+=("$entry"); done
  BENCH_LIVE=("${kept[@]}")
  unset 'BENCH_ADDR[$2]'
}

cleanup() {
  local status=$? entry tool name left=0
  trap - EXIT
  trap '' INT TERM
  for entry in "${BENCH_LIVE[@]}"; do
    read -r tool name <<<"$entry"
    log "cleaning up $name"
    "$(fn "$tool" delete)" "$name" || true
  done
  if [ "${#BENCH_LIVE[@]}" -gt 0 ] && ! dry && [ -n "$(leftovers)" ]; then
    left=1
    log "these are still on the host, remove them by hand: $(leftovers | tr '\n' ' ')"
  fi
  if [ "$status" != 0 ] && [ -s "$BENCH_RUNS" ]; then
    log "the finished runs are kept in $BENCH_RUNS"
  fi
  if ! dry && [ "$left" = 0 ] && [ -n "$BENCH_WORK" ] && [ -d "$BENCH_WORK" ]; then
    rm -rf "$BENCH_WORK"
  fi
  exit "$status"
}

now() { if dry; then echo 0; else echo "$EPOCHREALTIME"; fi; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.2f", b - a }'; }

left_behind() { grep -Eq "^$1(_|\$)" <<<"$(leftovers)"; }

forget() {
  if "$(fn "$1" delete)" "$2" || ! left_behind "$2"; then
    untrack "$1" "$2"
  else
    die "could not delete $2; stopping so it can't skew the next runs"
  fi
}

run_once() {
  local tool=$1 name=$2 warmup=${3:-false} t0 t1 ok=true create=null usable=null delete=null oneshot=""
  track "$tool" "$name"
  t0=$(now)
  if "$(fn "$tool" create)" "$name"; then
    create=$(since "$t0")
    if "$(fn "$tool" wait_usable)" "$name"; then usable=$(since "$t0"); else ok=false; fi
    t1=$(now)
    if "$(fn "$tool" delete)" "$name"; then
      delete=$(since "$t1")
      untrack "$tool" "$name"
    else
      die "could not delete $name; stopping so it can't skew the next runs"
    fi
  else
    ok=false
    forget "$tool" "$name"
  fi
  if declare -F "$(fn "$tool" oneshot)" >/dev/null; then
    t1=$(now)
    if "$(fn "$tool" oneshot)"; then
      oneshot=$(since "$t1")
    else
      oneshot=null
      ok=false
    fi
  fi
  log "$name: ok=$ok usable=$usable create=$create delete=$delete${oneshot:+ oneshot=$oneshot} (seconds)"
  dry || printf '{"tool":"%s","warmup":%s,"ok":%s,"usable_s":%s,"create_s":%s,"delete_s":%s%s}\n' \
    "$tool" "$warmup" "$ok" "$usable" "$create" "$delete" "${oneshot:+,\"oneshot_s\":$oneshot}" >>"$BENCH_RUNS"
  x sync
  x sleep "$BENCH_PAUSE"
}

up_and_settled() {
  track "$1" "$2"
  "$(fn "$1" create)" "$2" && "$(fn "$1" wait_usable)" "$2" && bench_settle "$1" "$2"
}

extra_disk() {
  local tool=$1 a="bench-$1-d1" b="bench-$1-d2" before="" after=""
  if up_and_settled "$tool" "$a"; then
    before=$("$(fn "$tool" disk_probe)") || before=""
    if up_and_settled "$tool" "$b"; then after=$("$(fn "$tool" disk_probe)") || after=""; fi
    forget "$tool" "$b"
  fi
  forget "$tool" "$a"
  if [ -n "$before" ] && [ -n "$after" ]; then
    EXTRA_DISK[$tool]=$(awk -v a="$before" -v b="$after" 'BEGIN { printf "%.1f", (b - a) / 1048576 }')
  else
    EXTRA_DISK[$tool]=null
  fi
  log "$tool: extra disk for the second VM: ${EXTRA_DISK[$tool]} MB"
}

host_disk() {
  local source disk
  source=$(findmnt -no SOURCE --target "$BENCH_LIBVIRT_IMAGES" 2>/dev/null || findmnt -no SOURCE --target /)
  source=${source%%[*}
  disk=$(lsblk -snro NAME,TYPE "$source" | awk '!found && $2 == "disk" { print $1; found = 1 }')
  [ -n "$disk" ] || {
    echo "$source"
    return
  }
  lsblk -dno ROTA,MODEL,SIZE "/dev/$disk" | awk '{
    model = ""
    for (i = 2; i < NF; i++) model = model (model ? " " : "") $i
    print ($1 == 1 ? "HDD" : "SSD") (model ? ", " model : "") " (" $NF ")"
  }'
}

host_json() {
  jq -n --arg name "$(hostname -s)" \
    --arg cpu "$(lscpu | sed -n 's/^Model name: *//p' | sed -n 1p)" \
    --argjson ram "$(awk '/^MemTotal:/ { printf "%.1f", $2 / 1048576 }' /proc/meminfo)" \
    --arg disk "$(host_disk)" \
    --arg os "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"')" \
    --arg kernel "$(uname -r)" \
    '{name: $name, cpu: $cpu, ram_gb: $ram, disk: $disk, os: $os, kernel: $kernel}'
}

tool_json() {
  local tool=$1 loop="$BENCH_DIR/loops/$1.sh" runs version image
  runs=$(jq -s --arg tool "$tool" '[.[] | select(.tool == $tool and (.warmup | not)) | del(.tool, .warmup)]' "$BENCH_RUNS")
  version=$("$(fn "$tool" version)" 2>/dev/null) || version=""
  image=$("$(fn "$tool" image)" 2>/dev/null) || image=""
  jq -n --arg id "$tool" --arg name "${BENCH_NAME[$tool]}" --arg version "$version" --arg kind "${BENCH_KIND[$tool]}" \
    --arg image "${image:-unknown}" --argjson runs "$runs" \
    --argjson disk "${EXTRA_DISK[$tool]:-null}" --argjson mem "${IDLE_MEM[$tool]:-null}" \
    --rawfile script <(sed '1{/^#!/d;}' "$loop") \
    '{id: $id, name: $name, version: (if $version == "" then null else $version end), kind: $kind, image: $image,
      runs: $runs, extra_disk_mb: $disk, idle_mem_mb: $mem,
      loop_lines: ($script | split("\n") | map(select(test("\\S"))) | length), loop_script: $script}'
}

write_results() {
  local tool libvirt=null
  uses_libvirt && libvirt=$(bench_libvirt_mem)
  for tool in "${TOOLS[@]}"; do tool_json "$tool"; done |
    jq -s --arg date "$BENCH_DATE" --argjson host "$(host_json)" --argjson libvirt "$libvirt" \
      '{schema: 1, placeholder: false, date: $date, host: $host, libvirtd_mem_mb: $libvirt, tools: .}' >"$OUT.part"
  mv "$OUT.part" "$OUT"
}

shuffled() {
  local -a a=("$@")
  local i j t
  for ((i = ${#a[@]} - 1; i > 0; i--)); do
    j=$((RANDOM % (i + 1)))
    t=${a[i]}
    a[i]=${a[j]}
    a[j]=$t
  done
  printf '%s\n' "${a[@]}"
}

main() {
  local tool round order
  parse_args "$@"
  exec 3>&1
  BENCH_DATE=$(date +%F)
  OUT=${OUT:-$BENCH_DIR/results/$BENCH_DATE-$(hostname -s).json}

  if dry; then
    BENCH_WORK=/tmp/dcvm-bench.XXXXXX
    BENCH_KEY=$BENCH_WORK/id_ed25519
    BENCH_PUBKEY="ssh-ed25519 AAAA... dcvm-bench"
  else
    [ "$EUID" -eq 0 ] || die "run it as root: it drives libvirt, Multipass and Docker"
    BENCH_RUNS=${OUT%.json}.runs.log
    if [ -e "$OUT" ] || [ -e "$BENCH_RUNS" ]; then die "$OUT or $BENCH_RUNS exists; pass --out to write somewhere else"; fi
    require_commands
  fi
  preflight

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if ! dry; then
    BENCH_WORK=$(mktemp -d /tmp/dcvm-bench.XXXXXX)
    BENCH_LOG=${OUT%.json}.log
    BENCH_KEY=$BENCH_WORK/id_ed25519
    DCVM_PASSWORD=$(head -c 18 /dev/urandom | base64)
    export DCVM_PASSWORD
    : >"$BENCH_RUNS"
    log "writing $OUT; each run goes to $BENCH_RUNS, tool output to $BENCH_LOG"
  fi
  x ssh-keygen -q -t ed25519 -N '' -C dcvm-bench -f "$BENCH_KEY"
  dry || BENCH_PUBKEY=$(cat "$BENCH_KEY.pub")

  for tool in "${TOOLS[@]}"; do
    log "warm-up: $tool"
    if [ "$tool" = virt-install ]; then bench_virt_install_prepare || die "could not download $BENCH_UBUNTU_URL"; fi
    if [ "$tool" = vagrant ]; then bench_vagrant_prepare || die "could not add the amd64 libvirt build of $BENCH_VAGRANT_BOX"; fi
    run_once "$tool" "bench-$tool-w" true
  done

  for ((round = 1; round <= RUNS; round++)); do
    mapfile -t order < <(shuffled "${TOOLS[@]}")
    log "round $round of $RUNS: ${order[*]}"
    for tool in "${order[@]}"; do run_once "$tool" "bench-$tool-$round"; done
  done

  for tool in "${TOOLS[@]}"; do extra_disk "$tool"; done

  x sleep 30
  for tool in "${TOOLS[@]}"; do IDLE_MEM[$tool]=$("$(fn "$tool" idle_mem)"); done

  if dry; then return; fi
  write_results
  log "wrote $OUT"
}

main "$@"
