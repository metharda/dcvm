# shellcheck shell=bash disable=SC2317,SC2329 # run.sh calls the bench_<tool>_<step> functions by name

BENCH_LIBVIRT=qemu:///system
BENCH_LIBVIRT_IMAGES=/var/lib/libvirt/images
BENCH_IMAGES=$BENCH_LIBVIRT_IMAGES/dcvm-bench
BENCH_UBUNTU_URL=https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
BENCH_UBUNTU_IMG=$BENCH_IMAGES/noble-server-cloudimg-amd64.img
BENCH_VAGRANT_BOX=cloud-image/ubuntu-24.04
BENCH_VAGRANT_META=https://vagrantcloud.com/api/v2/vagrant/$BENCH_VAGRANT_BOX
BENCH_VAGRANT_BOXES=${VAGRANT_HOME:-$HOME/.vagrant.d}/boxes/${BENCH_VAGRANT_BOX//\//-VAGRANTSLASH-}
BENCH_MULTIPASS_DATA=/var/snap/multipass/common/data/multipassd
BENCH_SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o IdentitiesOnly=yes)

BENCH_DRY=0
BENCH_TIMEOUT=600
BENCH_WORK=""
BENCH_LOG=/dev/null
BENCH_KEY=""
BENCH_PUBKEY=""
declare -A BENCH_ADDR=()

dry() { [ "$BENCH_DRY" = 1 ]; }

show() {
  local arg words=()
  for arg in "$@"; do
    if [[ $arg =~ ^[A-Za-z0-9_./:=@,+%-]+$ ]]; then words+=("$arg"); else words+=("'${arg//\'/\'\\\'\'}'"); fi
  done
  printf '%s\n' "${words[*]}" >&3
}

x() {
  if dry; then show "$@"; else "$@"; fi
}

bench_write() {
  if dry; then
    printf 'cat >%q\n' "$1" >&3
    cat >/dev/null
  else
    cat >"$1"
  fi
}

bench_poll() {
  if dry; then
    "$@"
    return 0
  fi
  local deadline=$((SECONDS + BENCH_TIMEOUT))
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}

bench_ssh() {
  x ssh "${BENCH_SSH_OPTS[@]}" -i "$3" "$1@$2" "$4"
}

bench_vm_run() {
  local user host key
  if [ -z "${BENCH_ADDR[$2]:-}" ]; then
    BENCH_ADDR[$2]=$("bench_${1//-/_}_address" "$2") || BENCH_ADDR[$2]=""
    [ -n "${BENCH_ADDR[$2]}" ] || return 1
  fi
  read -r user host key <<<"${BENCH_ADDR[$2]}"
  bench_ssh "$user" "$host" "$key" "$3"
}

bench_settle() {
  "bench_${1//-/_}_run" "$2" 'timeout 900 cloud-init status --wait >/dev/null 2>&1; sync'
}

bench_du() {
  if dry; then
    show du -sb "$@"
    echo 0
    return
  fi
  local path paths=()
  for path in "$@"; do [ -e "$path" ] && paths+=("$path"); done
  [ "${#paths[@]}" -gt 0 ] || {
    echo 0
    return
  }
  du -sb "${paths[@]}" | awk '{ s += $1 } END { print s + 0 }'
}

bench_rss() {
  if dry; then
    show ps -o rss= -C "$1"
    echo 0
    return
  fi
  { ps -o rss= -C "$1" || true; } | awk '{ s += $1 } END { printf "%.1f\n", s / 1024 }'
}

bench_dcvm_storage() {
  local base
  base=$(sed -n 's/^DATACENTER_BASE=["'\'']\{0,1\}\([^"'\'']*\).*/\1/p' /etc/dcvm-install.conf 2>/dev/null)
  printf '%s/vms\n' "${base:-/srv/datacenter}"
}

bench_dcvm_create() {
  x dcvm create "$1" -f -o 4 -c 2 -m 2048 --json >>"$BENCH_LOG" 2>&1
}

bench_dcvm_address() {
  if dry; then
    show dcvm info "$1" --json
    echo "ubuntu IP $HOME/.ssh/id_rsa"
    return
  fi
  dcvm info "$1" --json 2>>"$BENCH_LOG" | jq -r --arg key "$HOME/.ssh/id_rsa" '.ip // empty | "ubuntu \(.) \($key)"'
}

bench_dcvm_run() { bench_vm_run dcvm "$@"; }
bench_dcvm_wait_usable() { bench_poll bench_dcvm_run "$1" true; }

bench_dcvm_delete() {
  x dcvm delete "$1" --yes --json >>"$BENCH_LOG" 2>&1
}

bench_dcvm_disk_probe() { bench_du "$(bench_dcvm_storage)"; }
bench_dcvm_idle_mem() { bench_rss dcvm,dcvm-server.py; }
bench_dcvm_version() { dcvm version --json | jq -r .version; }
bench_dcvm_image() { echo "ubuntu-24.04-server-cloudimg-amd64.img (dcvm -o 4)"; }

bench_multipass_create() {
  x multipass launch 24.04 --name "$1" --cpus 2 --memory 2G --timeout "$BENCH_TIMEOUT" >>"$BENCH_LOG" 2>&1
}

bench_multipass_address() {
  local key=$BENCH_MULTIPASS_DATA/ssh-keys/id_rsa
  if dry; then
    show multipass info "$1" --format json
    echo "ubuntu IP $key"
    return
  fi
  multipass info "$1" --format json 2>>"$BENCH_LOG" |
    jq -r --arg n "$1" --arg key "$key" '.info[$n].ipv4[0] // empty | "ubuntu \(.) \($key)"'
}

bench_multipass_run() { bench_vm_run multipass "$@"; }
bench_multipass_wait_usable() { bench_poll bench_multipass_run "$1" true; }

bench_multipass_delete() {
  x multipass delete --purge "$1" >>"$BENCH_LOG" 2>&1
}

bench_multipass_disk_probe() { bench_du "$BENCH_MULTIPASS_DATA/vault/instances"; }
bench_multipass_idle_mem() { bench_rss multipassd; }
bench_multipass_version() { multipass version | awk '$1 == "multipass" { print $2 }'; }

bench_multipass_image() {
  local version
  version=$(multipass find --format json | jq -r '.images["24.04"].version // empty')
  echo "Multipass image 24.04${version:+ ($version)}"
}

bench_vagrant_dir() { printf '%s/vagrant/%s\n' "$BENCH_WORK" "$1"; }

# vagrant-libvirt makes a pool named "default" there unless told the name of one that already owns the folder.
bench_vagrant_pool() {
  local pool
  dry && {
    echo default
    return
  }
  for pool in $(virsh -c "$BENCH_LIBVIRT" pool-list --all --name); do
    if [ "$(virsh -c "$BENCH_LIBVIRT" pool-dumpxml "$pool" | sed -n 's:.*<path>\(.*\)</path>.*:\1:p' | sed -n 1p)" = "$BENCH_LIBVIRT_IMAGES" ]; then
      echo "$pool"
      return
    fi
  done
  echo default
}

# Vagrant before 2.4 ignores box architectures and can fetch the arm64 build on an x86_64 host.
bench_vagrant_prepare() {
  local arch meta=$BENCH_WORK/vagrant-box.json
  if ! dry; then
    arch=$(jq -rs '[.[] | select(.provider == "libvirt") | .architecture // "amd64"] | unique | join(" ")' \
      "$BENCH_VAGRANT_BOXES"/*/libvirt/metadata.json 2>/dev/null) || arch=""
    case $arch in
    amd64) return 0 ;;
    "") ;;
    *)
      printf 'run.sh: %s is installed for %s; remove it (vagrant box remove %s) and its *_vagrant_box_image_* volume in %s\n' \
        "$BENCH_VAGRANT_BOX" "$arch" "$BENCH_VAGRANT_BOX" "$BENCH_LIBVIRT_IMAGES" >&2
      return 1
      ;;
    esac
  fi
  if dry; then
    show curl -fsSL --retry 3 "$BENCH_VAGRANT_META"
  else
    curl -fsSL --retry 3 "$BENCH_VAGRANT_META" | jq -e '
      {name, versions: [.versions[0] | {version, providers: [.providers[]
        | select(.name == "libvirt" and .architecture == "amd64") | {name, url}]}]}
      | if (.versions[0].providers | length) == 1 then . else error("no amd64 libvirt build") end' >"$meta" || return
  fi
  x vagrant box add "$meta" >>"$BENCH_LOG" 2>&1 || return
  printf '%s' "$BENCH_VAGRANT_META" | bench_write "$BENCH_VAGRANT_BOXES/metadata_url"
}

bench_vagrant_create() {
  local dir pool
  dir=$(bench_vagrant_dir "$1")
  pool=$(bench_vagrant_pool) || return
  x mkdir -p "$dir" || return
  bench_write "$dir/Vagrantfile" <<EOF || return
Vagrant.configure("2") do |config|
  config.vm.define "$1"
  config.vm.box = "$BENCH_VAGRANT_BOX"
  config.vm.synced_folder ".", "/vagrant", disabled: true
  config.vm.provider :libvirt do |libvirt|
    libvirt.cpus = 2
    libvirt.memory = 2048
    libvirt.storage_pool_name = "$pool"
  end
end
EOF
  x env VAGRANT_CWD="$dir" vagrant up --provider=libvirt >>"$BENCH_LOG" 2>&1
}

bench_vagrant_address() {
  local dir
  dir=$(bench_vagrant_dir "$1")
  if dry; then
    show env VAGRANT_CWD="$dir" vagrant ssh-config
    echo "vagrant IP $dir/.vagrant/machines/$1/libvirt/private_key"
    return
  fi
  env VAGRANT_CWD="$dir" vagrant ssh-config 2>>"$BENCH_LOG" |
    awk '$1 == "HostName" { h = $2 } $1 == "User" { u = $2 } $1 == "IdentityFile" { k = $2 } END { if (h) print u, h, k }'
}

bench_vagrant_run() { bench_vm_run vagrant "$@"; }
bench_vagrant_wait_usable() { bench_poll bench_vagrant_run "$1" true; }

bench_vagrant_delete() {
  x env VAGRANT_CWD="$(bench_vagrant_dir "$1")" vagrant destroy -f >>"$BENCH_LOG" 2>&1
}

bench_vagrant_disk_probe() { bench_du "$BENCH_LIBVIRT_IMAGES"; }
bench_vagrant_idle_mem() { bench_rss vagrant; }

bench_vagrant_version() {
  local plugin
  plugin=$(vagrant plugin list | awk '$1 == "vagrant-libvirt" { gsub(/[(),]/, "", $2); print $2 }')
  echo "$(vagrant --version | awk '{ print $2 }'), vagrant-libvirt $plugin"
}

bench_vagrant_image() {
  local version
  version=$(vagrant box list | awk -v box="$BENCH_VAGRANT_BOX" '!found && $1 == box && /libvirt/ { gsub(/[(),]/, ""); print $3; found = 1 }')
  echo "$BENCH_VAGRANT_BOX${version:+ v$version}"
}

bench_virt_install_prepare() {
  [ -f "$BENCH_UBUNTU_IMG" ] && ! dry && return
  x mkdir -p "$BENCH_IMAGES" &&
    x curl -fsSL --retry 3 -o "$BENCH_UBUNTU_IMG.part" "$BENCH_UBUNTU_URL" &&
    x mv "$BENCH_UBUNTU_IMG.part" "$BENCH_UBUNTU_IMG"
}

bench_virt_install_create() {
  local dir=$BENCH_IMAGES/$1
  x mkdir -p "$dir" &&
    x qemu-img create -q -f qcow2 -F qcow2 -b "$BENCH_UBUNTU_IMG" "$dir/disk.qcow2" >>"$BENCH_LOG" 2>&1 || return
  bench_write "$dir/user-data" <<EOF || return
#cloud-config
ssh_authorized_keys:
  - $BENCH_PUBKEY
EOF
  bench_write "$dir/meta-data" <<EOF || return
instance-id: $1
local-hostname: $1
EOF
  x genisoimage -quiet -output "$dir/seed.iso" -volid cidata -joliet -rock "$dir/user-data" "$dir/meta-data" >>"$BENCH_LOG" 2>&1 &&
    x virt-install --connect "$BENCH_LIBVIRT" --name "$1" --memory 2048 --vcpus 2 --import \
      --disk "path=$dir/disk.qcow2,format=qcow2,bus=virtio" --disk "path=$dir/seed.iso,device=cdrom" \
      --os-variant ubuntu24.04 --network network=default --graphics none --noautoconsole >>"$BENCH_LOG" 2>&1
}

bench_virt_install_address() {
  if dry; then
    show virsh -c "$BENCH_LIBVIRT" domifaddr "$1" --source lease
    echo "ubuntu IP $BENCH_KEY"
    return
  fi
  virsh -c "$BENCH_LIBVIRT" domifaddr "$1" --source lease 2>>"$BENCH_LOG" |
    awk -v key="$BENCH_KEY" '$3 == "ipv4" { sub("/.*", "", $4); print "ubuntu", $4, key; exit }'
}

bench_virt_install_run() { bench_vm_run virt-install "$@"; }
bench_virt_install_wait_usable() { bench_poll bench_virt_install_run "$1" true; }

bench_virt_install_delete() {
  x virsh -c "$BENCH_LIBVIRT" destroy "$1" >>"$BENCH_LOG" 2>&1
  x virsh -c "$BENCH_LIBVIRT" undefine "$1" --nvram >>"$BENCH_LOG" 2>&1 &&
    x rm -rf "${BENCH_IMAGES:?}/$1"
}

bench_virt_install_disk_probe() { bench_du "$BENCH_IMAGES"; }
bench_virt_install_idle_mem() { bench_rss virt-install; }

bench_virt_install_version() {
  echo "$(virt-install --version), libvirt $(virsh --version), QEMU $(qemu-system-x86_64 --version | awk 'NR == 1 { print $4 }')"
}

bench_virt_install_image() {
  echo "noble-server-cloudimg-amd64.img (cloud-images.ubuntu.com, downloaded $(date -r "$BENCH_UBUNTU_IMG" +%F))"
}

bench_docker_create() {
  x docker run -d --name "$1" ubuntu:24.04 sleep infinity >>"$BENCH_LOG" 2>&1
}

bench_docker_run() { x docker exec "$1" sh -c "$2"; }

bench_docker_oneshot() {
  x docker run --rm ubuntu:24.04 true >>"$BENCH_LOG" 2>&1
}
bench_docker_wait_usable() { bench_poll bench_docker_run "$1" true; }

bench_docker_delete() {
  x docker rm -f "$1" >>"$BENCH_LOG" 2>&1
}

bench_docker_disk_probe() { bench_du /var/lib/docker /var/lib/containerd; }
bench_docker_idle_mem() { bench_rss dockerd,containerd; }
bench_docker_version() { docker version --format '{{.Server.Version}}'; }
bench_docker_image() { docker image inspect --format '{{index .RepoDigests 0}}' ubuntu:24.04; }

bench_libvirt_mem() { bench_rss libvirtd,virtqemud,virtnetworkd,virtstoraged,virtnodedevd,virtnwfilterd,virtsecretd,virtinterfaced,virtproxyd,virtlogd,virtlockd; }
