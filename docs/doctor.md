# dcvm doctor

One command that checks everything dcvm depends on, explains each problem
with its fix, and repairs what is safe to repair. It also runs by itself at
the moments problems usually appear. New in 0.9.9.

- [Running it](#running-it)
- [What it checks](#what-it-checks)
- [What --fix repairs](#what---fix-repairs)
- [Options](#options)
- [Automatic runs](#automatic-runs)
- [Reading the output](#reading-the-output)

See also: [Base images](base-images.md) · [Operations](operations.md) ·
[Troubleshooting](operations.md#troubleshooting)

## Running it

```bash
sudo dcvm doctor          # report
sudo dcvm doctor --fix    # report and repair what is safe
```

```
Doctor  host, network, vms, backups, storage, builds

Host
  ✓ KVM             /dev/kvm present, libvirt answering
  ✓ Tools           all present
  ✓ Shell alias     no old dcvm alias
  ✓ Services        hourly storage check, boot service
  ✓ dcvm            0.9.9, the latest

Network  datacenter-net
  ✓ datacenter-net  active, autostart, bridge virbr-dc, DHCP running
  ! IP forwarding   on but not persisted (off after a reboot): --fix turns it on
  ✓ DHCP leases     no stale leases
  · Port forwards   none saved

VMs
  VM       STATE      IP           BASE                                                 STATUS
  deneme   ● running  10.10.10.82  ubuntu-24.04-server-cloudimg-amd64-04e8f2461a16.img  ✓ current build
  deneme2  ● running  10.10.10.12  ubuntu-24.04-server-cloudimg-amd64-04e8f2461a16.img  ✓ current build

Backups  /srv/datacenter/backups
  ✓ Records         2 with a base record, 4 from before 0.9.9 (matched by a file system check when restored)

Storage  /srv/datacenter
  ✓ Free space      163 GB free
  ✓ Leftovers       no files from interrupted operations
  ✓ Templates       all pass qemu-img check

Builds  /srv/datacenter/storage/templates/builds
  BUILD                                                USED BY
  ubuntu-24.04-server-cloudimg-amd64-04e8f2461a16.img  current template, deneme, deneme2, 2 backups
  ubuntu-24.04-server-cloudimg-amd64-6e7016f2c9f4.img  kept: disks or backups from before 0.9.9 may need it

! 1 problem found  dcvm doctor --fix repairs what it safely can
```

It takes a few seconds; `--fast` skips the two slow checks.

## What it checks

### Host

| Check | Problem it finds |
| :---- | :--------------- |
| KVM | `/dev/kvm` missing (virtualization off in the firmware, or no nested KVM) |
| Tools | Missing `qemu-img`, `virsh`, `virt-install`, `jq`, `dhcp_release`, `iptables`, `ebtables`, `nft`, `aria2c`, `guestfish`, `virt-customize`, `xz`, `curl`, `python3`, `lsof` (for `fix-lock`) or `genisoimage`, with the `apt install` / `pacman -S` / `dnf install` command for your distribution. `dcvm self-update` replaces dcvm's files and installs only the packages VM isolation needs (`ebtables`, `nftables`, libvirt's nwfilter configuration) and `lsof`, so updated hosts can miss other tools a release needs |
| Shell alias | An `alias dcvm=…` line in `.bashrc`, `.zshrc`, `.profile`, … of root or the user who ran sudo. Installs before 0.9 added it; it hides `/usr/local/bin/dcvm` and every command fails with `no such file or directory` |
| SELinux | Where SELinux is enabled and its policy knows libvirt's `virtnwfilterd_t` (Fedora): the local policy module `dcvm_nwfilter` missing, without which SELinux denies virtnwfilterd the packet socket libvirt's DHCP address learning needs (VMs can't start, `virsh` hangs). See [Security](security.md#isolation-between-vms) |
| libvirt | An enabled libvirt daemon (`libvirtd`, `virtqemud`, `virtnetworkd`, `virtnwfilterd`) in the failed state, named with the `journalctl` command that shows why; libvirt not answering while a VM's port is down, which keeps it from starting: it gives up on that port ("That device is not up") and starts over forever; libvirt not answering `virsh list` within 60 seconds (busy applying VM filters, or hung; `--fix` waits without a limit), after which doctor skips its libvirt checks and names the areas it skipped (on the failed daemon's line when one failed). Within 10 minutes of the daemon's start that is a warning that libvirt is busy, not a failure: a starting libvirt answers only once it applied every VM's filter again, tens of seconds per VM on some hosts. With the modular daemons, a start of `virtnwfilterd` counts too, but only while it runs: an idle one exits after 2 minutes and any filter call starts it again. Once `--fix` installed the SELinux module above, the same run checks libvirt. Without the SELinux module above it skips them without asking: libvirt's filter driver then fails to start, and virtnwfilterd exits cleanly and is started again on the next request, so it never shows as failed while `virsh` waits forever. In the network checks, libvirt's filter driver not answering within 30 seconds while `virsh list` does (with the modular daemons, 10 minutes while `virtnwfilterd` is idle or started less than 10 minutes ago, as it answers only once it applied every VM's filter again): a libvirt deadlock that can happen on libvirt 8.2 and later while VMs learn their addresses (see [Troubleshooting](operations.md#troubleshooting)). Doctor names the recovery (restart `libvirtd`, or `virtnwfilterd` with the modular daemons, then `dcvm stop --force` and `dcvm start` each VM still without network), and `--fix` leaves the VMs' filters alone until the driver answers again |
| Services | `datacenter-storage.timer`, `dcvm-boot.service`, the socket for users without root (`dcvm.socket`) or the `--ttl` timer (`dcvm-reaper.timer`) missing, disabled or from an older version, such as 1.0.0's `dcvm@.service` with `CollectMode=` under `[Service]`, where systemd ignores it (see [Automatic runs](#automatic-runs)) |
| Install | dcvm's files, `/etc/dcvm-install.conf` or a folder above them (such as a group-writable `/usr/local`) changeable by a non-root user, who could then run code as root through dcvm |
| Users | Members of `dcvm` who are also in `libvirt`, `disk` or `docker`, which is root on the host and bypasses dcvm's limits |
| NFS share | An export without `all_squash`, a share other host users can open, or setuid/device files left in it: root in a VM could get root on the host this way (see [Security](security.md#network-exposure)) |
| Permissions | VM disks or installer ISOs open to other local users, cloud-init seed folders and files (password hashes) not 700/600 and owned by root, VM folders other users can list, a backups folder they can open, the port and static IP records (`port-mappings.txt`, `config/network/`) readable by them, or dcvm's logs (`/var/log/dcvm-backup.log`, `dcvm-reaper.log`, `datacenter-storage.log`, `datacenter-startup.log`) open to them |
| dcvm | A newer version on GitHub (skipped with `--fast` and when offline) |

### Network

| Check | Problem it finds |
| :---- | :--------------- |
| The dcvm network | Not defined, inactive or without autostart; its bridge missing; its DHCP server (dnsmasq) not running |
| IP forwarding | Off (VMs have no internet), or on but not applied at boot. dcvm asks systemd which files it loads: Debian 13 no longer reads `/etc/sysctl.conf` |
| DHCP leases | Leases that expired or belong to VMs that no longer exist |
| VM isolation | libvirt's `clean-traffic` filter and `ebtables`, dcvm's `dcvm-*` filters, bridge filtering on dcvm's bridge (`br_netfilter` loaded, the bridge's `nf_call_iptables`, STP and link-local MAC learning off on it, dcvm's udev rule and its script, which only root may be able to change), dcvm's nftables tables (`inet dcvm` with its `from_vm` and `to_host` chains, `bridge dcvm`; missing after `systemctl stop nftables` or `nft flush ruleset`, or without the `nftables` package, for which it names the install command; when nft refused them, it names `/etc/dcvm/isolation.nft.failed`, the refused batch, for `nft -c -f`), their file `/etc/dcvm/isolation.nft` (root's only) and the `nftables.service` drop-in, libvirt filtering VMs with its iptables backend (it fails when libvirt uses nftables: set `firewall_backend = "iptables"` in `/etc/libvirt/nwfilter.conf` and restart libvirt; once that file says iptables, the empty `libvirt_nwfilter_*` tables libvirt leaves behind don't count), libvirt's own rules for every running VM (its `libvirt-I-`/`libvirt-O-` ebtables chains, and the rules that lead to them, which `ebtables -t nat -F` removes, and, for a VM whose address libvirt has an unexpired lease for, the chains of its full filter (`I-<port>-mac-dcvm`, `O-<port>-mac-dcvm`), not only the DHCP-only ones libvirt builds while it learns the address, and for such a VM still on 1.0.0's filter also the `libvirt-out` jump in iptables' FORWARD chain and the VM's own `FO-` chain, all of which a start, restart or reload of `nftables.service` or `nft flush ruleset` removes; a VM still learning its address, as every VM at boot since libvirt keeps its leases under `/run`, has none of the latter yet, so dcvm-boot.service does not restart libvirt for it), no VM's traffic left dropped by a filter change that was interrupted (a port in `bridge dcvm`'s `cut` set while no refresh runs), dcvm's filter (`dcvm-shared`) on every VM's NIC and no running VM left on 1.0.0's `dcvm-private`, whose peer list is no longer updated, so it keeps out its owner's VMs created since ([Isolation between owners](networking.md#isolation-between-owners)) and libvirt's own network rules (NAT and forwarding for dcvm's bridge, which the same flush removes). dcvm's nftables tables are checked even while libvirt does not answer, and when `--fix` cannot load them then it names why (their file or folder writable by others than root, or nft refused it). libvirt's journal hint `echo 1 > /proc/sys/net/bridge/bridge-nf-call-iptables` is expected with dcvm; don't follow it, as it sends every bridge through iptables |
| VM network policy | VMs whose `lan`/`nfs` or egress in dcvm's nftables table differ from what their owner and their record give now ([Host, LAN and NFS](networking.md#host-lan-and-nfs)): `limits.conf` edited, a user made an admin outside dcvm, or a VM's MAC changed outside dcvm (such a VM gets only DHCP, DNS and ping to the host, and no internet), or the sets loaded in the kernel changed by hand. It names them; `--fix` applies the policy |
| VM ports | A running VM's port that libvirt took down or off dcvm's bridge after its filter failed to apply (not a link set down with `virsh domif-setlink`); every later filter change on it fails too. `--fix` has libvirt build the filter again and puts the port back; when that fails three times the port stays off, and `dcvm restart <vm>` starts the VM with a new one. A port that is off the bridge because the network was stopped and started under the running VM (`virsh net-destroy` and `net-start`) still has its filter, and `--fix` puts it back. As a warning, a VM port on dcvm's bridge that dcvm's tables don't list yet (a VM resumed on a new port): broadcasts from its owner's VMs don't reach it until the reaper refreshes the tables, within 5 minutes, and `--fix` refreshes them now; a port still not listed after `--fix` is not a dcvm VM's port as libvirt lists them, perhaps one attached outside dcvm |
| Port forwards | Saved mappings without live iptables rules, as after every reboot; a VM whose address changed since the mapping was saved. Checked after VM isolation, so `--fix` applies the forwards only once libvirt's rules are back above them; while libvirt's network rules are still missing (`--fix` gave up waiting for them) it leaves the forwards out, as libvirt's chains would reject them once back |

### VMs

A table with each VM's state, IP, base build and base status, then one line
per other problem:

| Check | Problem it finds |
| :---- | :--------------- |
| Base | On an older build (moves at its next start, or now with `--fix` if it is off); a disk from before 0.9.9 not pinned yet; a base that was replaced after the VM was created (see [Base images](base-images.md#upgrading-from-098-or-earlier)); a missing base build |
| Stuck at boot | Running for more than 3 minutes without an address, with its CPU use. A VM busy at 100% with no address is usually hung at boot; look at `dcvm console <vm>` |
| Autostart | A dcvm VM that does not start with the host |
| Locked disk | A stopped VM whose disk is still locked, so it would not start (`dcvm fix-lock <vm>`) |
| Owners | Owner records left for VMs that no longer exist (not a record still being created or deleted); a record whose folder still holds a disk is named apart: `dcvm delete <vm>` removes it, disk included |
| Interrupted deletes and creates | A VM whose delete stopped half way over 5 minutes ago (`dcvm-reaper.timer` finishes it, or `sudo dcvm reap` now); a create or restore that stopped over an hour ago, either with its domain made ("half-made": `dcvm delete <vm>`) or without one (the reaper frees its reservation) |
| DHCP reservations | A `<host>` reservation on the dcvm network for a MAC no domain has: it keeps an address no VM can get. One whose address a port forward or a static IP record still names is kept and listed as such: the reaper removes a gone VM's forwards, and the next `--fix` then removes the reservation |
| No record | Domains on the dcvm network without a dcvm record (made by an older dcvm or by hand): they count as root's (informational) |
| Legacy names | A VM from 0.9 whose name is all digits or shaped like a UUID: it has no owner (it is isolated as root's) until renamed ([Upgrading to 1.0](installation.md#upgrading-to-10)) |

### Backups

| Check | Problem it finds |
| :---- | :--------------- |
| Records | How many backups record their base build and how many are from before 0.9.9 |
| Base builds | A recorded build that is not on this host (restore then fetches it from the archive, if it is there) |
| Coverage | dcvm VMs with no backup, or whose newest backup is older than 30 days (informational) |

### Storage

| Check | Problem it finds |
| :---- | :--------------- |
| Free space | Less free space than the largest VM disk (a backup could not fit), or less than twice its size plus 1 GiB (a backup of it then keeps the VM off while it compresses the disk) |
| VM folders | Folders in `$DATACENTER_BASE/vms` without a VM (reported only: they may hold data) |
| Leftovers | Files older than an hour from interrupted downloads, ISO uploads (`installer.iso.part`), record writes (`/var/lib/dcvm/vms/*.tmp*`), restores or base moves, and folders in `backups/` that an interrupted backup, export or import left (`.*.part`, `.export-*`, `.import-*`) when no file in them is open or changed within the hour |
| Templates | Templates that fail `qemu-img check` (skipped with `--fast`) |

### Builds

The base builds in `templates/builds/` and what uses each: the current
template, VMs, backups, VMs that will be pinned at their next start, or
nothing. See [Base images](base-images.md#builds).

## What --fix repairs

`--fix` changes only what can be changed without risk or a decision from you:

| Problem | Repair |
| :------ | :----- |
| dcvm network inactive or without autostart | Started and set to autostart; running VMs are put back on its bridge |
| A running VM's port off the bridge since the network was restarted | Put back, only while libvirt's filter is still on it and dcvm's nftables tables are loaded |
| A running VM's port libvirt took off the bridge after a failed filter | dcvm's `bridge dcvm` table blocks the port, the port goes back on the bridge, libvirt builds its filter again (up to three tries, without touching other VMs), and only then the block ends; a port that gets no filter goes down again. The guest keeps the address it leased; without one its link is cut for 5 seconds, so that it asks DHCP again |
| IP forwarding off or not persisted | Turned on and written to `/etc/sysctl.d/90-dcvm.conf` |
| Port forward rules missing | `dcvm network ports apply` |
| Stale DHCP leases | `dcvm network dhcp cleanup` |
| SELinux module missing | `dcvm_nwfilter` installed with `semodule -i`, then virtnwfilterd restarted |
| Failed libvirt daemon | `systemctl reset-failed`, then a restart |
| libvirt can't start because a VM's port is down | The port is brought up, blocked by dcvm's `bridge dcvm` table, until libvirt answers; then its filter is built again as below |
| VM isolation | Bridge filtering turned on for dcvm's bridge and its udev rule and the `nftables.service` drop-in installed (the script's folder made root's own, `0755`), STP turned off in the dcvm network's saved configuration, dcvm's filters defined, dcvm's nftables tables loaded (also while libvirt does not answer), every VM's filter re-applied (always with `--fix`, so filters out of date are corrected too, and a VM still on 1.0.0's filter moves to `dcvm-shared`); the libvirt daemon whose rules are gone restarted (with the modular daemons `virtnetworkd` for the network's own rules and `virtnwfilterd` for the VMs' filters, `libvirtd` elsewhere) when its rules are gone from running VMs or the network's own rules are gone, or when it still filters with nftables although `/etc/libvirt/nwfilter.conf` says iptables; dcvm waits up to 10 minutes for libvirt's rules (ports libvirt took down excepted) and restarts it again, up to three times in all, only when a daemon ended stopped (not a `virtnwfilterd` that exited idle, which its socket starts again) or `nftables.service` flushed again meanwhile, and applies the port forwards again once the rules are back, or when it gives up, once the network's own rules are (and warns, counting it as a problem); the `libvirt_nwfilter_*` tables whose port maps are empty deleted, also while libvirt empties them after its restart, but not while a libvirt daemon from before `nwfilter.conf` said iptables runs (that counts as filtering with nftables, and `--fix` restarts it) |
| VM network policy | Applied with the VM isolation repair above, which loads every VM's `lan`/`nfs` from `limits.conf` |
| Old `alias dcvm=` lines | Removed (a `.bak` copy of the file is kept); open a new shell afterwards |
| Services missing or outdated | Installed and enabled, with the `dcvm` and `dcvm-admin` groups |
| dcvm's files changeable by others | Made root-owned and not group- or world-writable (folders above them are only reported) |
| Owner records of deleted VMs | Deleted with `dcvm delete <vm>` (record, folder, static IP and its DHCP reservation, port forwards), but only when the folder holds no disk |
| DHCP reservations for a MAC no VM has | Deleted from the network, saved config then live (`virsh net-update ... delete ip-dhcp-host`), except one whose address a port forward or static IP record still names: without it, dnsmasq could lease that address to another VM, which the forward would then reach |
| Unsafe NFS export | `all_squash` to the `dcvm-nfs` account, share mode `700`, setuid and device files moved to `$DATACENTER_BASE/quarantine/` |
| Loose permissions | VM files `600`, VM folders `711`, backups folder `700`, port and static IP records and dcvm's logs closed to other users |
| VM without autostart | Autostart turned on |
| Old base still held open by a running VM | Saved into `builds/`, and the VM is pinned to it at its next start |
| VM from before 0.9.9 | Pinned to its build (a running one at its next start) |
| Stopped VM on an older build | Moved onto the current build |
| Unused builds | Deleted (never while disks or backups from before 0.9.9 exist) |
| Leftover files and folders | Deleted |

What it leaves to you, with the command to run: missing packages, a locked
disk (`dcvm fix-lock`), a changed VM address (`dcvm network ports setup`),
low disk space, orphan VM folders, records of gone VMs whose folder holds a
disk and half-made VMs (`dcvm delete`), corrupt templates and broken VMs (restore
a backup).

## Options

| Option | Effect |
| :----- | :----- |
| `--fix` | Repair what is safe (above) |
| `--quiet` | Print only problems and what `--fix` repaired; exit status 1 when problems remain. For scripts and timers |
| `--only <areas>` | Comma separated: `host`, `network`, `vms`, `backups`, `storage`, `builds`. Example: `--only network,vms` |
| `--vm <name>` | Only this VM in the `vms` area |
| `--fast` | Skip the slow checks: the newer-version lookup, template integrity, and the CPU measurement of a VM stuck at boot |
| `--summary` | One line, and only when there are problems (used by `dcvm status`) |

```bash
dcvm doctor --only network --fix      # what dcvm-boot.service runs, with --quiet
dcvm doctor --only vms --vm web       # one VM
dcvm doctor --quiet || echo "dcvm needs attention"
```

An unknown option or `--only` area exits 2 (`invalid-argument`); `--vm` with a
VM that doesn't exist exits 1 (`not-found`).

## Automatic runs

dcvm runs the doctor by itself where problems usually show up:

| When | What runs | Why |
| :--- | :-------- | :-- |
| After `dcvm self-update` | `--quiet --fast --only host,vms` | Self-update replaces the files and installs dcvm's services when they are missing or old; this shows the rest: tools a release needs and VMs to pin |
| At boot (`dcvm-boot.service`) | `--fix --quiet --only network` | iptables rules are not saved across reboots: the network and port forwards come back on their own. Also started after `nftables.service` starts, reloads or stops when that removed dcvm's tables (Fedora's start flushes nothing); stopped after 30 minutes, so a hung `virsh` doesn't hold it |
| `dcvm start`, `restart` or a restore fails | `--quiet --fast --only host,network,vms --vm <vm>` | The reason (lock, base image, network) and the fix, right after the error |
| `dcvm create` fails | `--quiet --fast --only host,network,storage` | Missing tools, network or disk space |
| `dcvm status` | `--summary` | One line when something needs attention |
| Hourly (`datacenter-storage.timer`) | `--quiet --fast`, after the storage check | Problems go to the journal: `journalctl -u datacenter-storage.service`. Not at boot (a run missed while the host was off still runs then, after `dcvm-boot.service`); the health report is stopped after 10 minutes, so a hung `virsh` doesn't hold it (the storage check itself is not: it limits each VM's SSH calls) |

The installer sets up `dcvm-boot.service` and the timer. On hosts installed
before 0.9.9, `dcvm doctor` reports them as missing and `dcvm doctor --fix`
installs them; on hosts from before 1.0 it reports them as old, and
`dcvm self-update` or `dcvm doctor --fix` rewrites them:

```bash
systemctl status dcvm-boot.service datacenter-storage.timer
journalctl -u dcvm-boot.service -b       # what it fixed at this boot
```

## Reading the output

- `✓` fine, or repaired (`--fix`)
- `!` a problem; the text says what to do, and whether `--fix` handles it
- `✗` a problem that stops something from working
- `·` information, not a problem

The last line counts the problems: `✓ No problems found`, `! 2 problems
found`, or after `--fix`, `! 1 problem left`. With `--quiet`, only `!`, `✗`
and repaired lines are printed, and the exit status is 0 only when no
problems remain.
