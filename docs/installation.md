# Installation Guide

This guide will walk you through installing dcvm, a VM manager, on your system.

## Prerequisites

### Hardware Requirements

- **CPU**: VT-x/AMD-V capable processor (hardware virtualization support)
- **RAM**: Minimum 4GB (8GB+ recommended)
- **Disk**: 50GB+ free space
- **Network**: Internet connection for downloading VM templates

### Software Requirements

- **Operating System**: Ubuntu 20.04, 22.04 or 24.04, Debian 11, 12 or 13,
  Arch Linux (current), Fedora 45. Ubuntu 20.04 and Debian 11 are end of life
  and supported best effort; see [End-of-life hosts](#end-of-life-hosts).
- **Privileges**: Root access required
- **Virtualization**: KVM/QEMU support

## Quick Installation

### Using curl

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/metharda/dcvm/main/lib/installation/install-dcvm.sh)"
```

### Using wget

```bash
bash -c "$(wget -qO- https://raw.githubusercontent.com/metharda/dcvm/main/lib/installation/install-dcvm.sh)"
```

To read the installer before it runs as root, download it first:

```bash
curl -fsSL -o install-dcvm.sh https://raw.githubusercontent.com/metharda/dcvm/main/lib/installation/install-dcvm.sh
less install-dcvm.sh
sudo bash install-dcvm.sh
```

The installer downloads the rest of dcvm from the same repository, all from
the commit the branch points to when it starts. To install from a fork or
another branch, set:

- `DCVM_REPO_SLUG`: `owner/repo` (default: `metharda/dcvm`)
- `DCVM_REPO_BRANCH`: branch name (default: `main`)

```bash
DCVM_REPO_SLUG=you/dcvm DCVM_REPO_BRANCH=my-branch \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/you/dcvm/my-branch/lib/installation/install-dcvm.sh)"
```

### Installer options

| Option | What it does |
| :----- | :----------- |
| `--network-only` | Only create the dcvm network and turn on IP forwarding (for a network that was removed) |
| `--network-name NAME` | With `--network-only`: create the network `NAME` instead, with its own bridge and a free subnet (also `--network-name=NAME`) |
| `-h`, `--help` | Print the options and exit |

To pass an option to the one-liner, put `_` before it:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/metharda/dcvm/main/lib/installation/install-dcvm.sh)" _ --network-only
```

The installer checks its arguments and that it runs as root before it
downloads or writes anything. An unknown argument prints the options and exits
with status 2; a run without root stops with status 77.

## Manual Installation

### 1. Check Virtualization Support

Verify that your CPU supports virtualization:

```bash
# Check for virtualization support
egrep -c '(vmx|svm)' /proc/cpuinfo
```

If the output is greater than 0, your CPU supports virtualization.

### 2. Clone the Repository

```bash
git clone https://github.com/metharda/dcvm.git
cd dcvm
chmod -R go-w .
```

The `chmod` matters where the default umask is `002` (Ubuntu), which
leaves the checkout group-writable; the installer refuses such a checkout.

### 3. Run the Installer

```bash
sudo bash lib/installation/install-dcvm.sh
```

It installs this checkout only when no other user can change it: the
checkout and every folder above it must belong to root or to you (the
`sudo` caller) and not be writable by group or others, and so must every
file in it. Otherwise it stops and says what to change (`chmod -R go-w`
on the checkout, `chown` when another user owns it, for example when you
run the installer as root through `su -` or `doas` rather than `sudo`, or
moving it out of a folder others can write to), rather than run with files
from another version.

### 4. Follow the Installation Wizard

In a terminal, the installer asks (press Enter for the default):

- Installation directory (default: `/srv/datacenter`)
- Network name (default: `datacenter-net`)
- Bridge name (default: `virbr-dc`)
- Network subnet (default: `10.10.10`, for `10.10.10.0/24`)
- Whether to download all ten cloud images now, or each one on its first
  `dcvm create`
- Whether to enable tab completion in your shell (default: yes)
- Whether to set up the NFS shared folder (default: no; see
  [Security](security.md#network-exposure))

Without a terminal (for example piped input) it uses the defaults, skips the
image download and does not set up NFS. The first four answers are saved to
`/etc/dcvm-install.conf`; running the installer again reuses them.

## Installation Process

The installer will:

1. Install the packages with `apt` (Debian, Ubuntu and derivatives),
   `pacman` (Arch and derivatives) or `dnf` (Fedora): QEMU/KVM, libvirt, virt-install,
   genisoimage/cdrtools, libguestfs and its tools, NFS utilities, `jq`, dnsmasq tools,
   iptables, ebtables and nftables (VM isolation), `aria2` (fast image downloads),
   Python 3 (the socket for users without root), `lsof` (`dcvm fix-lock`). On Debian 11 and Ubuntu 20.04
   it first prints that the host is end of life (see
   [End-of-life hosts](#end-of-life-hosts))
2. Check that the CPU supports KVM and `/dev/kvm` exists
3. Install `dcvm` to `/usr/local/bin` and its libraries to `/usr/local/lib/dcvm`
4. Start libvirtd
5. Create the directories under the installation directory
6. Offer to download the cloud images
7. Enable IP forwarding (and persist it in `/etc/sysctl.d/90-dcvm.conf`)
8. Create the NAT network (DHCP `.10`-`.200`, autostart on, STP off)
9. Set up VM isolation: libvirt network filters (`dcvm-*`) that stop a VM
   from using another address, dcvm's nftables tables that keep each
   owner's VMs apart (`/etc/dcvm/isolation.nft`, loaded again by the udev
   rule below and, through the drop-in
   `/etc/systemd/system/nftables.service.d/dcvm.conf`, by `nftables.service`),
   and a udev rule (`/etc/udev/rules.d/90-dcvm-bridge.rules`) that turns on
   bridge netfilter for dcvm's bridge only, so other bridges on the host are
   left as they were, and turns STP, link-local MAC learning and multicast
   snooping off on it.
   Where libvirt ships `/etc/libvirt/nwfilter.conf` with `firewall_backend`
   commented out, it adds `firewall_backend = "iptables"` there
   ([Networking](networking.md)). On Fedora with SELinux, where the policy
   (selinux-policy before 45.25, and 44) denies libvirt's virtnwfilterd the
   packet socket it learns VMs' addresses with, it installs the local policy
   module `dcvm_nwfilter` ([Security](security.md#isolation-between-vms))
10. Offer tab completion and the NFS share
11. Start stopped VMs on the dcvm network (other VMs on the host are left alone)
12. Install `datacenter-storage.timer`, which runs `dcvm storage-cleanup` and a
    quiet `dcvm doctor` hourly, `dcvm-boot.service`, which brings the dcvm
    network, libvirt's rules and the port forwards back after a reboot or
    an `nftables.service` start, reload or stop, `dcvm.socket` with the
    `dcvm` and `dcvm-admin` groups, for users without root, and
    `dcvm-reaper.timer`, which deletes VMs whose `--ttl` has passed
13. Offer to make the user who ran `sudo` a dcvm admin, so they can use dcvm
    without sudo from their next login ([Users and agents](users.md))

On a fresh Ubuntu 24.04 host (a GitHub runner, when recording the README
demo) the package install took 47 seconds and the rest a few more.

The NFS share, if you enable it, is exported to the dcvm subnet only. On a
host installed before 0.9.8 it was exported to every host; run the installer
again and answer `y` to the NFS question to limit it.

### End-of-life hosts

dcvm supports a host release while its distribution still gives it free
security updates: Debian until its LTS ends, Ubuntu until its standard support
ends. After that dcvm keeps working on it, best effort, for as long as the host
can install dcvm's packages, but no fixes are promised for it and a 1.x release
may drop it; the changelog says so first
([Compatibility](compatibility.md#what-is-stable)). Ubuntu 20.04 (standard
support ended May 2025) and Debian 11 (LTS ended 31 August 2026) are past that
date. The installer says so before it installs packages. It never changes your
package sources.

**Debian 11.** Since its LTS ended, security.debian.org no longer has the
bullseye-security packages, so the package install fails with `404 Not Found`
errors. Upgrade to Debian 12 or 13 (recommended). Otherwise point apt at
Debian's archive, which gets no more updates: replace the deb.debian.org and
security.debian.org lines in `/etc/apt/sources.list` with these, then run the
installer again:

```
deb http://archive.debian.org/debian bullseye main
deb http://archive.debian.org/debian bullseye-updates main
deb http://archive.debian.org/debian-security bullseye-security main
```

Freexian's [Extended LTS](https://wiki.debian.org/LTS/Extended) keeps some
bullseye packages patched until June 2031.

**Ubuntu 20.04.** Its packages are still on archive.ubuntu.com, so the
installer works. Install the updates (`sudo apt update && sudo apt upgrade`)
first: dnsmasq-base 2.90 from focal-updates is needed for the
`dhcp-ignore-clid` option that stops a VM from taking many DHCP addresses;
with 2.80 from the release pocket dcvm leaves the option out and warns.
Security updates for QEMU and libvirt, and for virt-install, osinfo-db and
libguestfs, which come from universe, need [Ubuntu Pro](https://ubuntu.com/pro)
(free on up to five personal machines: `sudo pro attach`). Upgrade to 22.04 or
24.04 when you can.

## Post-Installation

### Verify Installation

Check that DCVM is installed correctly:

```bash
dcvm --version
```

### Check System Status

View the status of the services dcvm relies on:

```bash
systemctl status libvirtd
systemctl list-timers datacenter-storage.timer
systemctl status nfs-server   # only if you enabled the NFS share
```

### Test Network Configuration

Verify the virtual network:

```bash
dcvm network
```

## Configuration

### Main Configuration File

Location: `/etc/dcvm-install.conf`

It holds `DATACENTER_BASE`, `NETWORK_NAME`, `BRIDGE_NAME` and
`NETWORK_SUBNET`, read by every dcvm command. Changing a value later does not
move existing files or reconfigure the network. See
[Operations › Settings](operations.md#settings) for the other knobs.
`DATACENTER_BASE` must be owned by root and not writable by other users if
it already exists; the installer refuses it otherwise, and makes the
folders it uses inside it root-owned.

### Network Configuration

For advanced network configuration, see [Networking Guide](networking.md).

## Troubleshooting

### Virtualization Not Enabled

If you get an error about virtualization support:

**BIOS Settings:**

1. Reboot your system
2. Enter BIOS/UEFI settings
3. Enable Intel VT-x or AMD-V
4. Save and reboot

### Permission Issues

Ensure you're running as root:

```bash
sudo -i
```

### Network Conflicts

If you have network conflicts:

```bash
# Check existing networks
virsh net-list --all

# Modify network settings during installation
```

### Missing Dependencies

Manually install dependencies:

```bash
# Ubuntu/Debian
sudo apt update
sudo apt install qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients \
    bridge-utils virtinst wget curl nfs-kernel-server uuid-runtime genisoimage bc \
    libguestfs-tools jq dnsmasq-utils iptables ebtables nftables aria2 python3 ovmf lsof

# Arch Linux (iptables provides ebtables)
sudo pacman -S qemu-full libvirt virt-install wget curl nfs-utils cdrtools dnsmasq \
    iptables nftables dmidecode bc util-linux libguestfs guestfs-tools jq aria2 python edk2-ovmf lsof

# Fedora
sudo dnf install qemu-system-x86 qemu-img libvirt-daemon-kvm libvirt-daemon-config-network \
    libvirt-daemon-config-nwfilter libvirt-client bridge-utils virt-install wget curl \
    nfs-utils util-linux genisoimage bc libguestfs guestfs-tools jq dnsmasq dnsmasq-utils \
    iptables-nft nftables aria2 xz python3 edk2-ovmf lsof
```

## Uninstallation

To completely remove DCVM:

```bash
dcvm uninstall
```

Or manually:

```bash
sudo bash /usr/local/lib/dcvm/installation/uninstall-dcvm.sh
```

> [!WARNING]
> **Uninstalling DCVM is destructive and cannot be undone.** `dcvm uninstall` asks for confirmation first, then will:
>
> - **Permanently delete every DCVM VM** (all VMs attached to the dcvm network, `datacenter-net` by default), including their disks and storage (`virsh undefine --remove-all-storage`). Disk volumes the domain references are removed wherever they live on the host.
> - **Remove the entire `DATACENTER_BASE` directory** (`rm -rf "$DATACENTER_BASE"`), which includes **all VM backups** stored in `$DATACENTER_BASE/backups`. It is left alone if it has no `vms/` and `storage/` folders or is a system folder such as `/`, `/var` or `/home`.
> - Remove the dcvm network, port-forwarding rules, DHCP leases, the NFS share's line in `/etc/exports`, the `dcvm` command/libraries, and `/etc/dcvm-install.conf`.
> - Stop and remove dcvm's services (`datacenter-storage.timer`, `dcvm-boot.service`, `dcvm.socket` and `dcvm-reaper.timer`), delete the `dcvm` and `dcvm-admin` groups, undefine dcvm's network filters (`dcvm-*`), delete dcvm's nftables tables (`inet dcvm`, `bridge dcvm`) and the `nftables.service` drop-in, and remove the udev rule that turns on bridge netfilter for dcvm's bridge.
> - Delete `/etc/dcvm` (user limits), `/var/log/dcvm` (the audit log), `/var/log/datacenter-startup.log` and `/var/log/datacenter-storage.log`, and `/var/lib/dcvm` unless it kept a VM.
> - Leave the NFS server enabled (it may serve other exports) and IP forwarding on until the next boot (its `/etc/sysctl.d/90-dcvm.conf` is removed).
> - A VM it could not delete keeps its owner record, and the storage pools it removes are only those inside the dcvm data folder.
> - Remove `alias dcvm` and `dcvm-completion.sh` lines from `~/.bashrc`, `~/.zshrc`, `~/.bash_profile`, and `~/.profile` (leaving `.bak` copies), and remove the bash completion scripts.
>
> To keep a VM, either detach it from the dcvm network before uninstalling (uninstall only deletes VMs attached to it), or save its definition (`virsh dumpxml <vm>`) and copy its disk images off the host. Copy any backups you want out of `$DATACENTER_BASE/backups`.

## Updating DCVM

To update to the latest version:

```bash
dcvm self-update
```

After an update, dcvm installs its services (the socket, timers and boot
service) when they are missing or old, then runs a short `dcvm doctor
--quiet` that lists anything else the new version needs from you (tools to
install, VMs to pin). Only one update or `--revert` runs at a time, and
`--revert` installs the services of the version it goes back to. On hosts
with SELinux (Fedora), both put back the SELinux labels of the files they
install (`restorecon`).
`sudo dcvm doctor --fix` repairs the safe ones; see [dcvm doctor](doctor.md).

To check for updates without installing:

```bash
dcvm self-update --check
```

Every file comes from the same commit. If GitHub has an older version than
the installed one, `dcvm self-update` changes nothing; `--force` installs it
anyway (to a 0.9 version it first undoes 1.0's network setup, as `--revert`
does), and `--revert` goes back to a version saved on this host.

### aria2 (0.9.8)

Since 0.9.8 the installer installs `aria2`, and image downloads use it to
fetch each image from the fastest mirrors at once. On a host installed
earlier, install it once (`sudo apt install aria2`, or `sudo pacman -S aria2`);
without it, downloads use curl, one mirror at a time, as before.

### Dependencies added in 0.9.6

`dcvm self-update` updates the dcvm files only; it does not install packages.
Since 0.9.6, DHCP lease cleanup (`dcvm network dhcp clear` and `dcvm delete`)
needs `jq` and `dhcp_release`, which the installer now installs. On a host
installed before 0.9.6, install them once:

```bash
# Debian, Ubuntu, Kali
sudo apt update
sudo apt install jq dnsmasq-utils

# Arch Linux (dhcp_release comes with dnsmasq)
sudo pacman -S jq
```

Without them, `dcvm network dhcp clear` (other than `--all`) fails with an
error that names the package to install, and `dcvm delete` still deletes the
VM but prints that error and leaves the VM's DHCP lease listed until it
expires.

## Next Steps

After installation:

1. Read the [Usage Guide](usage.md)
2. Create your first VM
3. Explore [Examples](examples/)

## Support

For issues and questions:

- GitHub Issues: https://github.com/metharda/dcvm/issues
- Documentation: [docs/](https://github.com/metharda/dcvm/tree/main/docs) and [Operations › Troubleshooting](operations.md#troubleshooting)

## Upgrading to 1.0.1

`sudo dcvm self-update` from 1.0.0 needs no reboot and no VM restart. Once
1.0.1's files are in place it:

- **Network filters.** Moves every VM from 1.0.0's filter `dcvm-private` to
  `dcvm-shared`, running ones without a pause in their traffic; who may
  reach whom is then kept only in dcvm's nftables tables
  ([Networking › Isolation between owners](networking.md#isolation-between-owners)).
  `dcvm doctor` names a VM left on the old filter, and `--fix` moves it.
- **Port names.** Gives each VM a fixed network port name in its saved
  configuration, used from the VM's next start.
- **Bridge.** Turns STP off in the dcvm network's saved configuration, and
  STP, link-local MAC learning and multicast snooping off on the running
  bridge.
- **Services.** Rewrites `dcvm@.service` with `CollectMode=` under `[Unit]`,
  where systemd reads it.

`sudo dcvm self-update --revert` to 1.0.0 deletes dcvm's nftables tables,
takes dcvm's filters off every VM and its port names out of the saved
configurations, and then lets 1.0.0 set up its own filters again.

## Upgrading to 1.0

`sudo dcvm self-update` from 0.9.9.1 or later does the following once 1.0's
files are in place (from 0.9.9 or older, see
[Updating from 0.9.9 or older](#updating-from-099-or-older)). It needs no reboot and no `systemctl reload libvirtd`: a
udev rule turns iptables on for dcvm's bridge whenever the bridge comes up.

- **Packages for VM isolation.** Hosts set up by 0.9 often lack them. It
  installs `ebtables` (Debian, Ubuntu) or `libvirt-daemon-config-nwfilter`
  and `iptables-nft` (Fedora) with `apt-get` or `dnf`; on Arch Linux they come
  with `libvirt` and `iptables`. It installs `nftables` everywhere, for
  dcvm's own tables, after setting `firewall_backend = "iptables"` in
  `/etc/libvirt/network.conf` (the installer does so since 0.9.10), so that
  libvirt 10.4 and later keep port forwards working. If that fails it says so, and until they are
  installed `create`, `create-iso` and `backup restore` refuse with
  `unsupported`, since a new VM would have no network. Install them, then run
  `sudo dcvm doctor --fix`. It also installs `lsof`, which `fix-lock` needs.
- **Network filters.** Every existing VM, running ones included, is put under
  its owner's network filter without a restart. A running guest on DHCP
  keeps the address the host leased it until its next start or the end of
  that lease; only one with
  no known lease has its link cut for about 5 seconds so that it asks for
  one. Where libvirt filtered VMs with nftables (Arch Linux), the update
  moves it back to iptables and restarts it. A VM
  whose guest set its address by hand (an ISO install without `--ip`) loses
  its network; see
  [Networking › Isolation between owners](networking.md#isolation-between-owners)
  for how to record its address. Update outside working hours if you have such
  VMs.
- **Protected VMs keep living.** Under 0.9 the reaper never deleted a
  protected VM; under 1.0 it deletes it when its TTL ends. So the update
  removes the expiry of every protected VM and prints `kept <vm>` for each.
  `dcvm ttl <vm> 1d` sets one again.
- **Permissions.** It closes the VM disks, cloud-init seeds, backups and
  network records that older installers left readable to other host users,
  as `dcvm doctor --fix` does.
- **Port forward rules.** 0.9.10 and older forwarded every connection to the
  forwarded ports, routed ones too. When the host still has such rules, the
  update replaces them with the current ones (`dcvm network ports apply`).
  Each forwarded VM's address also gets a DHCP reservation, so dnsmasq can't
  lease it to another VM.
- **dhcp-ignore-clid.** The dcvm network gets it from its next start (a
  reboot), and only with dnsmasq 2.81 or later; with an older dnsmasq the
  update warns and leaves the network as it was.

### VMs with all-digit or UUID-shaped names

Every 0.9 release accepted names such as `123` or
`0f8fad5b-d9cb-469f-a165-70867728950e`; 1.0 refuses them, because virsh reads
them as another VM's ID or UUID. Such a VM has no owner (it counts as root's)
and gets its network filter by its UUID. `self-update` and
`dcvm doctor` name each one.
Nothing renames it for you. virsh may read the old name as another VM's ID,
so the steps below address the VM by its UUID until it has its new name. To
rename `123` to `web123`, with dcvm's default paths:

```bash
uuid=$(sudo sed -n 's|.*<uuid>\(.*\)</uuid>.*|\1|p' /etc/libvirt/qemu/123.xml)
sudo virsh shutdown "$uuid"             # wait until sudo virsh domstate "$uuid" says shut off
sudo dcvm network ports remove 123      # if it has port forwards; add them again afterwards
sudo virsh domrename "$uuid" web123
sudo mv /srv/datacenter/vms/123 /srv/datacenter/vms/web123
sudo mv /srv/datacenter/vms/web123/123-disk.qcow2 /srv/datacenter/vms/web123/web123-disk.qcow2
sudo virsh edit web123                  # change every path that names the old folder or disk
sudo mv /var/lib/dcvm/vms/123 /var/lib/dcvm/vms/web123
sudo mv /srv/datacenter/config/network/123.conf /srv/datacenter/config/network/web123.conf   # if it has a static IP; set VM_NAME inside
sudo dcvm doctor --fix                  # applies its owner's isolation
sudo dcvm start web123
```

### Updating from 0.9.9 or older

The `self-update` of 0.9.9 and older only replaces the files and runs a short
`dcvm doctor`; it never runs the steps above (0.9.9.1 and later run them
themselves). Run them once by hand after the update:

```bash
sudo /usr/local/lib/dcvm/installation/post-update.sh 0.9.9
```

### Updating from 0.9.10

0.9.10 downloads the new files from the branch without pinning a commit, so
for a few minutes after a release it can install a mix of old and new files.
Run `sudo dcvm self-update --force` once more after the update, then run
the 0.9 migrations once by hand: the forced run passes 1.0's own version, so
it skips them (protected VMs would keep their expiry):

```bash
sudo /usr/local/lib/dcvm/installation/post-update.sh 0.9.10
dcvm info <vm> --json   # a protected VM shows "expires":null
```

### Reverting to 0.9.10 or 0.9.11

`sudo dcvm self-update --revert` deletes dcvm's nftables tables and takes
dcvm's network filters off every VM before the old version comes back (it
stops if the tables can't be deleted). `firewall_backend = "iptables"` stays
in `/etc/libvirt/nwfilter.conf`, as in `network.conf`. Backups made under 1.0 still name the
filter in their saved configuration, and 0.9.10 and 0.9.11 restore it as is,
so a VM restored from such a backup won't start: remove its `<filterref>`
line with `sudo virsh edit <vm>` before starting it. 0.9.12 and later drop it
on restore.
