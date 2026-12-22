# Operations

Running a dcvm host day to day: what the commands do, how to read their
checks, updates, logs, settings and fixes for common problems. The full flag
reference is in [usage.md](usage.md).

- [Everyday commands](#everyday-commands)
- [Output](#output)
- [Reading the checks](#reading-the-checks)
- [After a host reboot](#after-a-host-reboot)
- [Updating dcvm](#updating-dcvm)
- [Logs and monitoring](#logs-and-monitoring)
- [Settings](#settings)
- [Troubleshooting](#troubleshooting)

See also: [Architecture](architecture.md) · [Security](security.md) ·
[Networking](networking.md) · [Backups](backups.md)

## Everyday commands

Shown as root. Members of the `dcvm` group run most of them on their own VMs
without sudo ([Users and agents](users.md#what-a-user-can-do)).

| Task | Command | Notes |
| :--- | :------ | :---- |
| List VMs | `dcvm list` | Table of dcvm VMs (state, IP, vCPU, memory); other libvirt VMs are only counted |
| Overview | `dcvm status` | The same table, plus the network and port-forward state (takes no VM name) |
| Start / stop / restart | `dcvm start web`, `dcvm stop web`, `dcvm restart web` | `--all` for every dcvm VM. `stop` is a graceful ACPI shutdown; `stop <vm> --force` powers off a guest that ignores it |
| Find a VM's IP | `dcvm status`, or `dcvm network` | `dcvm network` also lists static IPs and saved port mappings |
| SSH from the host | `ssh <user>@<vm-ip>` | `<user>` is `-u`, or the OS name (`ubuntu`, `debian`, `archlinux`, `kali`) |
| Reach VMs from other machines | `dcvm network ports setup` | Run again after starting or adding VMs; see [Networking](networking.md#port-forwarding) |
| Serial console | `dcvm console web` | Exit with `Ctrl+]` |
| Access summary | `dcvm console` | Without a VM name: SSH, HTTP and console hints for VMs with port mappings |
| Back up / restore | `dcvm backup create web`, `dcvm backup restore web` | The VM is shut down while the backup copies its disk; see [Backups](backups.md) |
| Delete | `dcvm delete web` | No confirmation prompt; gives the VM 10 seconds to shut down (`--force`: powers it off at once), then removes the disk, leases, port forwards and static IP record |
| Images | `dcvm template status`, `dcvm template download <file>` | Installed images with an integrity check; `-f` gets the newest build and moves VMs onto it |
| Health | `dcvm doctor`, `dcvm doctor --fix` | Base images of VMs and backups, kept builds, leftover downloads |

## Output

Long commands print one line per step: `✓` done, `!` done with something to
check, `✗` failed, `·` skipped. Slow steps (shutting a VM down, copying and
compressing a disk, installing packages) show a spinner with the seconds
elapsed. Details from the underlying tools are hidden when a step succeeds
and printed when it fails.

| Setting | Effect |
| :------ | :----- |
| `DCVM_VERBOSE=1` | Show every detail line (the old output), and no spinners |
| `NO_COLOR=1` | No colours ([no-color.org](https://no-color.org)); also off when the output is not a terminal or `TERM=dumb` |
| Non-UTF-8 locale or `TERM=dumb` | ASCII symbols (`+`, `x`, `!`, `-`) instead of `✓ ✗ ! ·` |

The installer writes everything, including the package manager's output, to
`/var/log/datacenter-startup.log`.

## Reading the checks

**`dcvm network ports test`** (also part of `dcvm network`) prints one row per
saved mapping:

```
  VM   PING  SSH  HTTP
  web  ✓     ✓    ✓
  ctf  ✓     ✓    ✗
```

| Column | ✓ means |
| :----- | :------ |
| Ping | The VM answers ICMP on its dcvm IP |
| SSH | The DNAT rule for the SSH host port and its FORWARD accept rule exist, and port 22 on the VM accepts TCP connections |
| HTTP | The same for the HTTP host port and port 80 |

An `✗` under HTTP is normal for a VM without a web server. An `✗` under SSH
with a `✓` under Ping usually means the rules are gone (run
`dcvm network ports apply`) or the VM is still booting.

**`dcvm delete`** checks that nothing is left and ends with
`✓ ctf deleted  No DHCP leases found, no VM or disk left`. Otherwise it lists
what remains as warnings. `! DHCP leases still exist` is harmless (the lease
expires); run `dcvm network dhcp cleanup` to drop it now.

**`dcvm template status`** marks each installed image `✓` (readable qcow2) or
`✗ ... CORRUPT` (redownload it with `dcvm template download <file> --force`;
VMs move onto the new build by themselves, see
[Base images](architecture.md#base-images)).

**`dcvm doctor`** checks the host, the dcvm network, VMs and their base
images, backups and storage, says how to fix each problem, and repairs what
is safe with `--fix`. dcvm also runs it by itself: after `self-update`, at
boot (to bring port forwards back), when `start`, `restart`, restore or
`create` fail, as one line in `dcvm status`, and hourly. Every check and
repair is described in [dcvm doctor](doctor.md).

## After a host reboot

- The dcvm network and every VM created by dcvm have autostart on, so they
  come back with libvirt.
- IP forwarding is persisted in `/etc/sysctl.d/90-dcvm.conf` by the installer
  (`dcvm doctor` checks that it is applied at boot).
- Port-forward rules live in iptables only. `dcvm-boot.service` (installed by
  the installer, or by `dcvm doctor --fix` on hosts set up earlier) runs
  `dcvm doctor --fix --quiet --only network` after libvirt starts: it starts
  the dcvm network if needed and rebuilds the saved port forwards. By hand:

  ```bash
  dcvm network ports apply   # rebuild rules from $DATACENTER_BASE/port-mappings.txt
  ```

  If VMs got new DHCP addresses, use `dcvm network ports setup` instead,
  which rediscovers them (`dcvm doctor` reports changed addresses).

## Updating dcvm

```bash
dcvm self-update --check    # compare the installed version with GitHub
dcvm self-update            # download and install the new files
dcvm self-update --force    # reinstall even if the version is the same
dcvm self-update --revert   # go back to a version saved by an earlier update
```

Self-update replaces the files in `/usr/local/bin` and `/usr/local/lib/dcvm`
and keeps the version it replaced in `/var/lib/dcvm/backups` (the last 3). It does not install
packages: when a release needs a new dependency, its
[CHANGELOG](../CHANGELOG.md) entry says so (0.9.6 added `jq` and
`dnsmasq-utils`; see [Installation](installation.md#updating-dcvm)). VMs,
backups and settings are not touched, except that an update to 1.0 puts every
VM under its network filter (a running VM on DHCP loses its link for 5
seconds; see [Isolation between owners](networking.md#isolation-between-owners)),
and an update to 1.0.1 moves every VM to the filter all VMs share, without a
pause, and names each VM's network port in its saved configuration
([Upgrading to 1.0.1](installation.md#upgrading-to-101)).

## Logs and monitoring

| Log | Written by |
| :-- | :--------- |
| `/var/log/datacenter-startup.log` | Installer (falls back to `/tmp/dcvm-install.log`) |
| `/var/log/dcvm-backup.log` | `dcvm backup` |
| `/var/log/dcvm/audit.log`, `journalctl -u 'dcvm@*'` | Every request from a user without root: who, what, allowed or denied, exit status; and one `vm-end` line for every VM that ends, root's too ([Users and agents](users.md#audit-log)) |
| `/var/log/dcvm-reaper.log` | VMs deleted because their `--ttl` ran out, interrupted deletes the reaper finished, reservations of dead creates it released and port forwards of gone VMs it removed |
| `/var/log/datacenter-storage.log` | `dcvm storage` / `storage-cleanup` and its hourly timer: per-VM disk usage |
| `/var/log/cloud-init-output.log`, `/var/log/dcvm-packages.log` | Inside a VM: first boot, and `-k` packages that failed to install |
| `journalctl -u libvirtd` | libvirt and QEMU |

Useful libvirt commands for a closer look:

```bash
virsh list --all                      # every VM and its state
virsh domstats web --cpu-total --balloon
virsh domblkinfo web vda              # disk size and allocation
virsh net-dhcp-leases datacenter-net  # current DHCP leases
du -sh /srv/datacenter/{vms,backups,storage/templates}
```

**Storage check.** The installer adds a systemd timer,
`datacenter-storage.timer`, that runs `dcvm storage-cleanup` every hour;
`dcvm storage` runs the same check by hand. For each running VM root created
it connects over SSH to the VM's IP with the host root's key (never prompting
for a password) and prints and logs the root file system usage. VMs of users
without root are skipped (`owned by <user>, skipped`): root's key is not in
them, so their owners watch their own disk use. A guest that stops answering
is dropped after 30 seconds, and a check that hangs after 10 minutes, so it
cannot hold up the other VMs:

```
  ✓ web             root file system 7% used
```

When a VM is more than 85% full, it gzips logs older than 7 days and moves
`/tmp` files older than 30 days and compressed logs older than 30 days into a
`.tar.gz` in `$DATACENTER_BASE/archived-files/<vm>/` on the host (root only;
not the NFS share, which every VM can read). The files leave the VM only once
the host has the archive. A VM created with `--without-ssh-key` shows
`could not check disk usage over SSH`; an ISO-installed VM with no login user
on record is skipped. If the cleanup fails (no passwordless `sudo` in the VM,
files it could not archive) the VM is reported as failed, and logs it could
not compress as a warning.

## Settings

`/etc/dcvm-install.conf` is written by the installer and read by every
command:

| Key | Default | Meaning |
| :-- | :------ | :------ |
| `DATACENTER_BASE` | `/srv/datacenter` | Where VMs, images, backups and the NFS share live |
| `NETWORK_NAME` | `datacenter-net` | libvirt network the VMs use |
| `BRIDGE_NAME` | `virbr-dc` | Bridge of that network |
| `NETWORK_SUBNET` | `10.10.10` | First three octets of the `/24` |
| `DCVM_LIB_DIR` | `/usr/local/lib/dcvm` | Library directory (optional) |

Changing these after VMs exist does not move or reconfigure anything. Other
values are fixed in the scripts: VM defaults (2048 MB, 2 vCPUs, 30G disk,
Ubuntu 24.04) in `create-vm.sh`; backup retention (5 per VM) and shutdown
timeout (60 s) in `backup.sh`. Port forwards start at `SSH_PORT_START=2221`
and `HTTP_PORT_START=8081`, which root and admins can set in the environment
of `dcvm network ports setup` (users always get these ranges).

## Troubleshooting

| Symptom | Likely cause | Fix |
| :------ | :----------- | :-- |
| Installer: `CPU does not support KVM` or `/dev/kvm not present` | Virtualization off in firmware, or a VM without nested virtualization | Enable VT-x/AMD-V in BIOS/UEFI; for a VM host, enable nested KVM. Check with `grep -cE 'vmx\|svm' /proc/cpuinfo` and `ls -l /dev/kvm` |
| `Configuration file not found: /etc/dcvm-install.conf` | dcvm not installed, or a clone run before installing | Run the installer |
| `Network 'datacenter-net' does not exist` | Network removed or never created | `sudo bash /usr/local/lib/dcvm/installation/install-dcvm.sh --network-only` |
| `dcvm create` fails at the template step | No internet, every mirror failed, or downloads didn't match their published checksum | `dcvm template check <file>` to test mirrors, then `dcvm template download <file>` |
| VM runs but `ssh` is refused | First boot still running (about a minute, longer with packages) | `dcvm wait <vm>`, or watch with `dcvm console <vm>`; inside: `cloud-init status --wait` |
| `Permission denied (publickey,password)` | Wrong user name | Use the `-u` name, or the OS name (`ubuntu`, `debian`, `archlinux`, `kali`) |
| A `-k` package is missing in the VM | That package failed to install | Read `/var/log/dcvm-packages.log` inside the VM |
| Port forward not reachable from another machine | Rules missing after reboot, host firewall, or VM not running at setup time | `dcvm network ports test`, then `ports apply` or `ports setup`; open the ports in your firewall |
| Port forward not reachable from the host itself | DNAT rules apply to traffic arriving from outside, not to the host's own connections | From the host, use the VM's IP directly |
| VM has no IP in `dcvm status` | Still booting, or a stale lease | `dcvm network dhcp show`; `dcvm network dhcp cleanup` |
| A VM can't reach another VM | They belong to different owners (isolated since 1.0) | `dcvm share <vm>` on the VM others must reach |
| A Kali VM has no network after a stop/start or reboot, `networkctl` shows its interface `unmanaged` | The VM was made before 1.0.0: Kali's image leaves `netplan-configure.service` off, and netplan 1.2 sets up the network only from it | On the VM's console (`dcvm console <vm>`): `sudo systemctl enable netplan-configure.service`, then reboot. VMs made since 1.0.0 have it on |
| A VM has no network at all since 1.0 | Its guest set its address by hand, or its filter wasn't applied | Use DHCP in the guest or record the address ([Networking](networking.md#isolation-between-owners)); `sudo dcvm doctor --fix` |
| `virsh` hangs or says "End of file while reading data", and libvirt's journal repeats "setup of pcap handle failed: That device is not up" | A running VM's network port is down (libvirt took it down after a failed filter, or `virsh domif-setlink ... down`), and libvirt can't start with it | `sudo dcvm doctor --fix` |
| VMs have no network after a host reboot or a start, `virsh nwfilter-list` hangs, `dcvm doctor` says libvirt's filter driver does not answer | A libvirt deadlock (libvirt 8.2 and later): listing the network filters (`virsh nwfilter-list`, virt-manager) while VMs learn their addresses from DHCP. dcvm itself never lists them | `sudo systemctl restart libvirtd` (`virtnwfilterd` with the modular daemons), then `dcvm stop --force <vm>` and `dcvm start <vm>` for each VM still without network. Don't list the filters while VMs start; `virsh nwfilter-dumpxml <name>` shows one safely |
| Exit status 75 (`busy`) | Another command holds the VM | Run it again later |
| `dcvm network dhcp clear` names a missing package | Host installed before 0.9.6 | Install `jq` and `dnsmasq-utils` (Arch: `jq`) |
| `Failed to get "write" lock` / VM won't start because its disk is locked | Stale QEMU process or libvirt lock, or two VMs using one disk | `dcvm fix-lock <vm>` (shuts the VM down, forced after 60 s, clears its locks and reports other VMs or processes on the same disk); `--all` for every VM (asks first; `--yes` without a terminal) |
| Restore says the base build is not on this host or in the archive | The backup's build is gone (a daily build, Kali, or deleted by hand) | Restore on the host it came from, or pass the original build with `--base <file>` |
| A VM hangs at boot after a template was re-downloaded (before 0.9.9) | The template was replaced under the VM's disk | `dcvm doctor --fix`; if the old base is gone, `dcvm backup restore <vm>` (restore finds the build a backup fits) |
| VNC port in use | Several VMs with VNC | `dcvm network vnc disable <vm>` on VMs that don't need it |
| `dcvm self-update` fails | GitHub unreachable or rate-limited | Retry later, `--force`, or re-run the installer |
| Out of disk space | Backups and images | `du -sh $DATACENTER_BASE/*`; delete old backups with `dcvm backup delete <vm>` |

If none of these fit, open an issue with the command, its output and the
relevant log from the table above.
