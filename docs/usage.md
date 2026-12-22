# Usage Guide

Complete guide for using DCVM to manage virtual machines.

## Command Structure

```bash
dcvm <command> [options] [arguments]
dcvm version --json      # {"api":1,"version":"...","extensions":["dry-run","ttl"]}
```

Commands with `--json` print JSON on stdout, every object with `"api": 1`; on
failure they print `{"api":1,"error":{"code":"...","message":"..."}}` instead.
The other commands refuse `--json` (`invalid-argument`, exit 2) and run nothing.
Exit statuses, error codes and everything else that stays stable through 1.x
are listed in [Compatibility](compatibility.md).

## Virtual Machine Management

### Creating a VM

VM names must be 3-64 characters: letters, numbers, `_` and `-`, not
all digits and not shaped like a UUID (virsh would read those as another
VM's ID or UUID). `all`, `latest` and `help` are reserved: commands read them
as every VM, the newest backup or a request for help.

#### Interactive Mode (Default)
```bash
dcvm create myvm
```

The wizard will prompt you for:
- Operating system (Debian 11/12/13, Ubuntu 20.04/22.04/24.04, Arch Linux, Kali Linux, Fedora 44/45). Debian 11 is end of life: it gets no security updates and installs packages from archive.debian.org
- Username (default: depends on OS, e.g. ubuntu)
- Password
- Root access settings
- SSH key setup
- Static IP configuration
- Memory allocation
- CPU count
- Disk size

#### Force Mode (Non-Interactive)
```bash
dcvm create myvm -f -p password123
```

Uses default values for all unspecified options. Without a terminal (a script
or an agent run by a user), dcvm never asks: a missing value is an error that
names the option, and the password can come from `DCVM_PASSWORD`.

```bash
dcvm create vm1 --ttl 2h --wait --json    # deleted after 2 hours; returns once SSH accepts connections
```

- `--ttl 90m|2h|3d` deletes the VM when the time is up (at most 3650d;
  checked every 5 minutes by `dcvm-reaper.timer`), even if it is protected.
  `dcvm ttl` changes it later (see [Time to live](#time-to-live)).
- `--egress open|none|<CIDRs>` limits where the VM may connect past this
  host (see [Egress](#egress)).
- `--no-upgrade` (since 1.0.1) skips the OS updates at first boot, so the VM
  is ready sooner (Ubuntu 24.04: 64 s instead of 81 s on one host, 125 s
  instead of 265 s on a slower one). It
  is for short-lived VMs: the VM keeps the packages of its base image's
  build date, without the security fixes published since (see
  [Keeping VMs up to date](base-images.md#keeping-vms-up-to-date)). `-k`
  packages are still installed. Refused on Arch Linux, where installing
  packages without upgrading the rest is unsupported, and for ISOs (exit 2).
  A retry of the same `create -f` must give it again: it is part of what is
  compared.
- `--wait` returns only once the VM answers on SSH. Ctrl-C stops the wait
  (exit 130); the VM stays. If the VM is shut off or has crashed, `--wait`
  fails at once with `"ready": false` (exit 1): start it first.
- `--json` prints one JSON object per VM on stdout (`api`, `name`, `state`,
  `ip`, `user`, `expires`, `ready`, `display_password`, `created`); progress
  goes to stderr.
- Running the same `create -f` again is safe: if you already have a VM of that
  name made with the same options and password, dcvm prints it and exits 0
  (`"created": false` in JSON) instead of making another. A name taken by
  another VM fails with `exists`, your own VM made with other options with
  `exists-different`. See [Retries](compatibility.md#retries) for exactly what
  is compared.

#### Short-lived VMs

dcvm has no `--ephemeral` flag. For a VM that lives for one job (a CI run, a
test), combine the options above and delete the VM when the job is done:

```bash
dcvm create ci1 -f -p "$pw" --no-upgrade --ttl 2h --wait
dcvm exec ci1 -- 'make test'
dcvm delete ci1 --yes --force
```

`--no-upgrade` shortens the first boot, `--ttl` deletes the VM if the job never
gets to the delete, and `delete --force` powers it off at once instead of
giving it 10 seconds to shut down (see [Deleting a VM](#deleting-a-vm)).
`--wait` waits for SSH only: run `dcvm wait ci1` before the job when it needs
its `-k` packages. As the VM installs no updates, keep the base image fresh
(`dcvm template download <image> -f`).

#### Custom Configuration
```bash
dcvm create myvm \
  -u dbadmin \
  -p securepass123 \
  -m 4096 \
  -c 4 \
  -d 50G \
  -o 5 \
  --enable-root \
  -k nginx,mysql-server
```

**Options:**
- `-u, --username`: VM username (default: depends on OS, e.g., 'ubuntu', 'debian'). 3-32 characters: lowercase letters, digits, `_` and `-`, starting with a letter or `_` (the same rule for root and users); `admin`, `administrator`, `sysadmin`, `user` and `guest` are reserved, and the cloud images' system accounts (such as `daemon`, `bin`, `nobody`, `sshd` or `www-data`) are refused (exit 2), since they can't log in. `root` configures root login (root access on, one password from `-p`, SSH key in `/root/.ssh`; `-r` must be omitted or equal `-p`)
- `-p, --password`: User password (required in force mode). 4-128 characters with no line breaks (`\n`, `\r`, U+0085, U+2028, U+2029); every other character is taken literally. The user and root passwords are set once, at first boot, so a password changed later inside the VM with `passwd` is kept.
- `-m, --memory`: Memory in MB (default: 2048)
- `-c, --cpus`: Number of CPUs (default: 2)
- `-d, --disk`: Disk size (default: 30G)
- `-o, --os`: OS choice (1=Debian13, 2=Debian12, 3=Debian11, 4=Ubuntu24.04, 5=Ubuntu22.04, 6=Ubuntu20.04, 7=ArchLinux, 8=KaliLinux, 9=Fedora44, 10=Fedora45)
- `--ip`: Static IP address (e.g., 10.10.10.50) - uses DHCP if not specified
- `--shared`: Other users' VMs may connect to this VM (see [Sharing a VM](#sharing-a-vm)); also for `create-iso`

Note about multiple VMs and `--ip`:

- Root and dcvm admins can create several VMs in one command (users create one per command). When creating multiple VMs in a single command (e.g. `dcvm create vm1,vm2,vm3 --ip 10.10.10.50 -f -p pass`), DCVM will auto-assign incremental IPs starting from the provided base IP:
  - vm1 → 10.10.10.50
  - vm2 → 10.10.10.51
  - vm3 → 10.10.10.52
- If the auto-increment would exceed `.254`, DCVM uses a fallback algorithm that assigns descending addresses from the base so addresses remain within the valid `.2-.254` range. Example:
  - Base `10.10.10.254` for 3 VMs → 254, 253, 252

Be careful to choose a base IP with enough free addresses in your subnet. If DCVM cannot compute a safe address for a VM, creation will fail and you should pick a different base IP or use DHCP.
- `--enable-root`: Enable root login. Force mode (`-f`) enables root login even without this flag, with the user's password unless `-r` is given
- `--disable-root`: Keep root login off (`PermitRootLogin no`, root password locked), also in force mode. Can't be combined with `-u root`, `--enable-root` or `-r`
- `-r, --root-password`: Set root password (enables root access; same rules as `-p`)
- `-k, --packages`: Comma-separated package list (supports `tailscale` for VPN). Names must start with a letter or number and may contain letters, numbers, `@`, `.`, `_`, `+` and `-`. Each package is installed separately, so one unavailable name does not block the rest; failures are logged in the guest to `/var/log/dcvm-packages.log`. See [Service setup for `-k` packages](#service-setup-for--k-packages).
- `--tailscale-authkey`: Tailscale auth key for automatic VPN connection (also installs Tailscale if not in `-k`)
- `--with-ssh-key`: Enable SSH key authentication
- `--without-ssh-key`: Disable SSH key (password only)
- `--graphics`: Graphics mode - `vnc`, `spice` or `none` (default: auto based on OS; Kali and Debian 13 need a display, so `none` is refused for them with exit 2). Admins may add options such as `vnc,listen=127.0.0.1`; for users the display always listens on `127.0.0.1`
- `-f, --force`: Force mode (no prompts)

### Creating a VM from Custom ISO

For installing operating systems not available via cloud-init (Windows, Arch Linux, custom distros, etc.):

#### Interactive ISO Mode
```bash
dcvm create myvm -o /path/to/installer.iso
# or
dcvm create-iso myvm --iso /path/to/installer.iso
```

The wizard will prompt you for:
- Memory allocation
- CPU count
- Disk size
- Graphics type (VNC, SPICE, or none)
- OS variant (for libvirt optimization)
- Boot order
- Whether to copy the ISO next to the disk
- Static IP (optional)

The summary before "Create it?" shows the login user dcvm will use for
`ssh`/`exec`/`cp`; the wizard doesn't ask for it, so pass `-u <user>` if the
installed OS has one you want dcvm to use. `--uefi` and `--ttl` are options
only.

#### ISO Mode with Options
```bash
dcvm create-iso archvm --iso /path/to/archlinux.iso \
  -m 4096 \
  -c 4 \
  -d 50G \
  --graphics vnc \
  --os-variant archlinux \
  --uefi
```

**ISO Options:**
- `--iso`: Path to installer ISO (`-o` on `dcvm create`; root is asked for it if missing)
- `-m, --memory`: Memory in MB (default 2048)
- `-c, --cpus`: Number of CPUs (default 2)
- `-d, --disk`: Disk size, e.g. 20G (default 20G)
- `--graphics`: vnc, spice, or none (default: vnc, on 127.0.0.1)
- `--os-variant`: libosinfo variant (e.g., ubuntu24.04, win11, archlinux);
  detected from the ISO when left out, generic if unknown. dcvm sets no disk
  bus or network model: virt-install picks devices the OS variant has
  drivers for (virtio for a recognized Linux, older emulated devices such as
  IDE or SATA and e1000 for Windows or an unknown ISO)
- `--boot`: Boot order (default: hd,cdrom)
- `--uefi`: UEFI firmware instead of BIOS (needs OVMF: `ovmf`, or
  `edk2-ovmf` on Fedora and Arch)
- `--ip`: Static IP you set in the installer; refused if another VM has it
- `-u, --username`: The login user the installed OS has, so `dcvm ssh`,
  `exec` and `cp` work
- `--ttl`, `--egress`, `--wait`, `--json`, `-f`: as for `dcvm create`. `-f` answers
  every question with the defaults; `--wait` waits up to 30 minutes for SSH
- `--copy-iso`: Copy ISO to VM directory (root; users' ISOs are always copied)

**How the ISO boots:** the VM boots its disk first and falls back to the ISO
while the disk is empty. The installer runs on first boot, and when it
reboots, the VM keeps running and boots the installed OS. The ISO stays
attached until the VM is deleted. Backups leave it out; restoring the VM in
place attaches its staged copy (`installer.iso`) again, a restored copy under
another name has none.

**Connecting to Installer:**
```bash
dcvm network vnc status myvm   # VNC port (and password for users)
dcvm console myvm              # for --graphics none, if the ISO uses a serial console
```

**Unattended ISOs (agents):** an ISO that installs itself, such as an
Ubuntu autoinstall or a custom image with SSH and your public key baked in,
works without a terminal:

```bash
dcvm create-iso runner --iso ./runner.iso -u runner --uefi --ttl 4h --wait --json
dcvm exec runner -- 'uname -a'
```

`-p`, `-k`, `-r`, `--enable-root` and `--tailscale-authkey` configure cloud
images and are refused with an ISO. Secrets in the environment
(`DCVM_PASSWORD` and the others) are ignored for an ISO create.

### Listing VMs

```bash
dcvm list
```

Shows the VMs on the dcvm network as a table (state, IP, vCPU, memory). Other
libvirt VMs on the host are counted, not listed; use `virsh list --all` for
those.

### Checking VM Status

```bash
dcvm status
```

Shows the same table as `dcvm list`, plus whether the dcvm network is active
and how many VMs have port forwards. It takes no VM name.

### Starting a VM

```bash
dcvm start myvm
```

### Stopping a VM

```bash
dcvm stop myvm
dcvm stop myvm --force    # power it off when the guest ignores the shutdown request
```

`dcvm stop` asks the guest to shut down and returns once the VM is off, so a
`dcvm start` right after it starts the VM again. A guest that is still
booting ignores the request, so `stop` asks again every 5 seconds until the
VM is off. When the guest is still
running after 120 seconds (it ignored the request), `stop` exits 1 and names
`dcvm stop myvm --force`, which powers the VM off like pulling the plug.
`stop --all` asks each VM, then waits for all of them together within the same
120 seconds and names each VM still running. Ctrl-C stops the wait (exit 130); the guest goes on shutting
down.

`start`, `stop` and `restart` need a VM name, or `--all` for every dcvm VM
(for a user, every VM of theirs), without asking. `all` without the dashes is
not a VM name: `dcvm stop all` fails instead of stopping every VM. With
`--all`, a VM another command is using (a backup copying its disk, say) is
skipped and named, and the command exits 1; run it again once that command is
done.

### Restarting a VM

```bash
dcvm restart myvm
```

### Waiting until a VM is ready

```bash
dcvm wait myvm                       # up to 10 minutes
dcvm wait myvm --timeout 120 --json  # the info --json object, once
dcvm wait myvm && dcvm ssh myvm
```

`dcvm wait` returns once the VM is running, has an address, answers on SSH
and, for a VM dcvm made from a cloud image, has finished its first-boot setup
(packages from `-k`, Tailscale, services). It exits 0 when the VM is ready,
and 1 when the timeout (1 to 3600 seconds, default 600) runs out or the VM is
shut off or crashed; then it names what is missing, and `--json` prints the
VM's `info --json` object with `"ready": false`. After `dcvm restart` the VM
stays running through the reboot, so `wait` can still see the boot before
it; use `dcvm stop` and `dcvm start` before `wait` instead (`stop` returns
once the VM is off; exit 1 after 120 seconds means the guest ignored it:
`stop --force`). It never starts, stops or
locks the VM, so other commands and the TTL reaper go on meanwhile; a VM
deleted or replaced while you wait ends the wait with `not-found`. Ctrl-C
stops it (exit 130).

`dcvm info myvm` shows the same in its Ready row, and `info --json` in
`readiness`: `running`, `address`, `ssh`, `cloud_init` and `ready`, each true
or false. `cloud_init` is `null` where dcvm can't tell: ISO VMs, VMs made
before dcvm 1.0, and a VM restored from a backup until its setup marker
shows. Such a VM counts as ready once SSH answers. The marker is the text
`dcvm-setup-done` at the end of the VM's SSH banner, which the last step of
the first-boot setup adds; anyone who can reach port 22 sees it. dcvm reads
the banner at most once every 5 seconds per VM, so `ssh` and `cloud_init` can
be up to 5 seconds old. See [Compatibility](compatibility.md#json-output) for
the fields.

### Connecting to VM Console

```bash
dcvm console myvm
```

**Tip**: Press `Ctrl+]` to exit the console. Log in with the user and
password you set at create time.

Without a VM name, `dcvm console` prints SSH, HTTP and console hints for the
VMs in the port mappings file.

### Deleting a VM

```bash
dcvm delete myvm
dcvm delete myvm --yes --json   # {"api":1,"name":"myvm","deleted":true}
dcvm delete myvm --force        # power it off at once instead of waiting for it to shut down
dcvm delete --all    # every dcvm VM (admin only); asks you to type yes and a random number
```

A running VM gets 10 seconds to shut down, then it is powered off; a paused
VM is powered off. `--force` (since 1.0.1) powers it off at once, without
asking the guest. A power-off loses what the VM has not written out yet: a
file still open on the NFS share (`/mnt/shared`) can lose everything written
to it, while files the VM closed before are kept. `--force` doesn't count as
`--yes`: a user without a terminal needs both. `delete --all` asks every
running VM that isn't protected to shut down at once and waits for them
together, up to 10 seconds, before it deletes any (with `--force`, it powers
each off instead).
A VM that can't be stopped is not deleted: delete leaves it as it is and
exits 1. A VM with a managed save image (`virsh managedsave`) is deleted
together with the image.

With `--json`, a VM that doesn't exist (for a user: that isn't theirs) prints
`"deleted": false` and exits 0, so a delete retried after a lost answer
doesn't fail. Without `--json` it stays an error (`not-found`, exit 1).

> [!WARNING]
> `dcvm delete <vm>` does not ask for confirmation. It stops the VM (see above) and removes
> its disk, cloud-init files, DHCP lease and reservation, port forwards and
> static IP record. Backups are kept. If libvirt refuses to remove the VM
> (for example, because it has snapshots), the VM stays defined and stopped
> with its disk, without its forwards and lease, and delete exits 1 with
> libvirt's reason.

```bash
dcvm protect myvm      # delete and restore refuse it
dcvm unprotect myvm
```

Protection doesn't stop the VM's TTL.

### Time to live

```bash
dcvm ttl myvm            # when it expires (or never)
dcvm ttl myvm 2h         # expires 2 hours from now, whatever it was before
dcvm ttl myvm off        # never expires
dcvm ttl myvm 3d --json  # {"api":1,"name":"myvm","expires":1767225600}
```

The duration is `90m`, `2h` or `3d` (at most 3650d), counted from now, so an
agent or CI job renews its lease by running the same command again. A VM
created without `--ttl` gets one this way too. `expires` is a Unix time, or
`null` when the VM never expires; `dcvm info` shows it as well.

`dcvm-reaper.timer` deletes an expired VM within 5 minutes, even when it is
protected: `protect` guards against a manual `delete` or `restore`, not
against the TTL. When another command holds the VM, the reaper waits for it
(up to 330 seconds, else until the next run) and deletes the VM once it
ends, unless a renewal finished first. `sudo dcvm reap` runs the same check
at once, and `sudo dcvm reap -n` (`--dry-run`) only lists what it would do.
`dcvm reap` exits 69 (`libvirt-unavailable`) and removes nothing while
libvirt doesn't answer.

The same run also cleans up after commands that were killed (SIGKILL, a
power cut) half way, but only what dcvm itself wrote, and only when no live
dcvm command holds the VM:

- a delete that stopped after it marked the VM `deleting`: finished after
  5 minutes, as a delete;
- a user's create or restore that never made its VM: the reservation (record,
  quota and folder) goes after 60 minutes, unless the folder is a symlink or a
  domain still uses a file in it;
- the port forwards of a VM that is gone from libvirt: removed once two runs
  at least 30 minutes apart saw them.

A VM whose delete was interrupted refuses every command of users and admins
except `delete`, `info`, `ttl` and `egress <vm>` with no value (`denied`, exit
77; `relay` and `wait` answer `not-found`); `dcvm exec`, `ssh` and `cp` still
reach it while it runs. `dcvm delete <vm>` finishes it at once. Records without a domain, folders without a record and
domains without a record are only reported, by `dcvm doctor`.

Once a VM's TTL has ended, users and admins can still renew it (`dcvm ttl`),
look at it (`dcvm info`) or delete it. Commands that work on it through the
dcvm service, such as `start`, `stop`, `backup`, `share` or `network ports`,
are refused with `denied` (exit 77) until it is renewed, and so is running
the same `create` again. `dcvm exec`, `ssh` and `cp` still reach a running
VM until the reaper deletes it. Root is not refused.

Users can do this on their own VMs. When an admin sets `max_ttl` in
`/etc/dcvm/limits.conf`, a user's longer renewal is refused
(`quota-exceeded`) and so is `off`; `default_ttl` there gives a user's VM created without `--ttl` a TTL
anyway (see [users.md](users.md#quotas)).

### Sharing a VM

```bash
dcvm share myvm      # every user's VMs may connect to myvm
dcvm unshare myvm    # only VMs of its owner again (the default)
```

VMs of different owners can't reach each other on the dcvm network; a
user's own VMs, and root's, can. A shared VM accepts connections from every
VM, but it still can't open connections to other users' VMs. Users can
share their own VMs; `dcvm info` shows whether a VM is shared. Details:
[Isolation between owners](networking.md#isolation-between-owners). An
admin can also keep users' VMs off the host's services, private networks
and the NFS share with `lan=no` and `nfs=no` in `/etc/dcvm/limits.conf`
([Host, LAN and NFS](networking.md#host-lan-and-nfs)).

### Egress

```bash
dcvm create web -f --egress none                       # nothing past this host
dcvm create ci -f --egress 1.1.1.1,140.82.112.0/20     # only these
dcvm egress web                                        # show it
dcvm egress web open                                   # change it, at once
dcvm egress web 10.20.0.0/16 --json                    # {"api":1,"name":"web","egress":"10.20.0.0/16"}
```

A VM's egress decides where it may open connections past this host: `open`
(anywhere, the default), `none`, or IPv4 addresses and CIDRs separated by
commas (at most 32). DHCP, DNS through the host and ping to `10.10.10.1`
always work, and so do replies: `dcvm ssh`, `exec`, `cp`, port forwards and
the relay are unaffected. The host itself, private networks and the NFS
share follow `lan` and `nfs` instead, and the user's own VMs [the isolation
rules](networking.md#isolation-between-owners). A change applies to the
VM's next packet, so it also cuts connections it already has open.
`dcvm info` shows the egress too.

A VM limited from its first boot can't install its packages, updates or
`-k` packages from the internet (cloud-init goes on without them), and its
setup may never be marked done, so `dcvm wait` exits 1 at its timeout
although SSH answers (`create --wait` waits for SSH only). Create it open,
wait for its setup, then close it:

```bash
dcvm create web -f -k nginx --wait && dcvm wait web && dcvm egress web none
```

Users set the egress of their own VMs. An admin's `egress` in
`/etc/dcvm/limits.conf` caps it and is the default for users' VMs (see
[users.md](users.md#quotas)); `--tailscale-authkey` needs `open`. Details:
[Egress](networking.md#egress).

## Network Management

`dcvm network` itself, `network ports setup` and `network dhcp` are for admins
(root or `dcvm-admin`). Users have `network ports add`, `remove` and `show` and
`network vnc` for their own VMs; see [Users](users.md#what-a-user-can-do).

### View Network Information

```bash
dcvm network
```

Shows:
- Network configuration
- Bridge status
- VM IP addresses
- DHCP leases

`dcvm network show`, `status` and `leases` take no arguments, and
`dcvm network ip-forwarding` takes only `on`, `off` or `show`; anything else
exits 2.

### Setup Port Forwarding

```bash
dcvm network ports setup
```

Forwards a host port to each running VM's SSH (from 2221) and HTTP (from
8081) port. See [Networking](networking.md#port-forwarding). Add `--dry-run` to see
what would change first; see [Dry run](networking.md#dry-run).

### Clean DHCP Leases

```bash
dcvm network dhcp cleanup
```

Removes stale DHCP lease entries without restarting the network (same as
`dcvm network dhcp clear -s`). Needs `jq` and `dhcp_release`; see
[Networking](networking.md).

### VNC Management

Manage VNC graphics for VMs (useful for custom ISO installations):

```bash
# Check VNC status
dcvm network vnc status myvm

# Disable VNC (frees up port for other VMs)
dcvm network vnc disable myvm

# Enable VNC
dcvm network vnc enable myvm
```

**When to disable VNC:**
- After completing OS installation from ISO
- When you only need SSH/console access
- To conserve VNC ports for other VMs

Kali and Debian 13 need a display: `vnc disable` refuses them unless they
also have a SPICE display (exit 2).

**Note:** Disabling/enabling VNC requires the VM to be stopped. The command will offer to stop it automatically.

## Storage and Backup

### Backup a VM

```bash
dcvm backup create myvm
```

Shuts the VM down, copies its disk and configuration to
`$DATACENTER_BASE/backups`, starts it again if it was running, and then
compresses the copy (see [backups.md](backups.md#backup)). The 5 most recent backups of
each VM are kept.

### Restore a VM

```bash
dcvm restore myvm
```

Restores VM from the latest backup.

```bash
dcvm backup restore myvm <backup_date> myvm-copy
dcvm backup restore myvm latest myvm-copy
```

Restores a backup as a new VM named `myvm-copy` and leaves `myvm` as is. `backup_date` is `YYYYMMDD_HHMMSS`, `dd.mm.yyyy[-N]`, the `<vm>-dd.mm.yyyy[-N]` ID from `backup list`, `latest` or `''`. See [backups.md](backups.md#restore) for what changes in the copy.

`dcvm backup list [<vm>]` shows two IDs for each backup. ID
(`<vm>-dd.mm.yyyy-N`) numbers the backups of one day, so it changes when an
earlier backup of that day is deleted. STABLE ID (`YYYYMMDD_HHMMSS`) never
changes; use it in scripts.

### Base images and `dcvm doctor`

`template download` and `doctor` are for admins; users can run `template list`
and `template status`.

```bash
dcvm template download ubuntu-24.04-server-cloudimg-amd64.img -f   # newest build; VMs move onto it
dcvm template download -a -f --restart   # all images; restart running VMs to move them now
dcvm doctor                              # host, network, VMs, base images, backups, storage
dcvm doctor --fix                        # repair what is safe
dcvm doctor --quiet                      # only problems; exit 1 if any
```

A re-download never breaks VMs: each VM disk refers to an immutable build in
`storage/templates/builds/`. Stopped VMs move onto the new build right away,
running ones the next time dcvm stops, restarts or backs them up. See
[Base images](base-images.md) and [dcvm doctor](doctor.md).

### Storage check

For admins only.

```bash
dcvm storage           # same as storage-cleanup
dcvm storage-cleanup   # also run hourly by datacenter-storage.timer
```

It takes no arguments (exit 2 otherwise).

Connects over SSH to each running VM root created (users' VMs are skipped:
root's key is not in them) and prints its root file system
usage (also logged to `/var/log/datacenter-storage.log`). Over 85% full, it
gzips old logs and moves old `/tmp` files and logs to a root-only folder on
the host, `$DATACENTER_BASE/archived-files/<vm>/`. See
[Operations](operations.md#logs-and-monitoring). For disk use on the host,
run `du -sh /srv/datacenter/*`.

## SSH Access

### Using SSH Keys (Recommended)

If SSH key was configured during VM creation:

```bash
ssh ubuntu@<vm-ip> # or debian@<vm-ip>, etc.
```

### Using Password

```bash
ssh ubuntu@<vm-ip>
# Enter password when prompted
```

### With dcvm ssh

```bash
dcvm ssh web                           # log in with your own key
dcvm exec web -- 'uname -a'            # run a command; exits with its status
dcvm info web --json                   # state, IP, login user, owner, readiness
dcvm wait web                          # until SSH answers and first-boot setup is done
```

dcvm finds the address and login user itself and keeps the VMs' host keys in
`~/.ssh/dcvm_known_hosts`.

### Through dcvm relay

`dcvm relay <vm> [port]` connects its stdin and stdout to a port of your own
VM (22 by default) through the dcvm service. It is meant as OpenSSH's
`ProxyCommand`, so plain `ssh`, `scp`, `sftp`, `rsync` and editors that use
ssh reach the VM without knowing its address:

```bash
ssh -o ProxyCommand='dcvm relay web %p' ubuntu@web
scp -o ProxyCommand='dcvm relay web %p' ./app.tar.gz ubuntu@web:
printf 'GET / HTTP/1.0\r\n\r\n' | dcvm relay web 80 | cat   # any port; stdout can't be a terminal
```

For a fixed setup, write one block per VM in `~/.ssh/config`, with the VM's
name written out (not `%h`, which an older OpenSSH passes to the shell
unquoted, CVE-2023-51385):

```
Host web
  User ubuntu
  ProxyCommand dcvm relay web %p
```

From another machine, put the host's SSH login in front:
`ProxyCommand ssh -T you@host dcvm relay web %p`. This needs no TCP
forwarding on the host, so `AllowTcpForwarding no` (and `restrict` on the
key) can stay.

- The VM must be running and have an address: relay doesn't wait for a VM
  that is still booting (`dcvm info web` shows its IP). It exits 1 when it
  can't connect.
- Its stdout must be a program, not a terminal (exit 2): the bytes come from
  the guest unfiltered.
- A user has at most 8 relays open at once (`relays` in limits.conf, see
  [Users](users.md#quotas)). An open relay doesn't count as a running command.
- It keeps working after the VM's TTL has ended, until the reaper deletes the
  VM; a relay ends within 15 seconds when its VM is deleted or handed to
  another user.
- For root, `dcvm relay` connects directly; for everyone else it goes
  through the dcvm service, which checks that the VM is theirs and writes
  the relay to the audit log.

### Remote agents with dcvm agent-shell

An agent on another machine can use an account on the host that runs only
dcvm's user commands: force `dcvm agent-shell` for it in sshd
([Remote agents over SSH](users.md#remote-agents-over-ssh) has the setup),
then send dcvm commands over ssh:

```bash
ssh agent1@host dcvm list --json
ssh agent1@host "dcvm exec web -- 'cd app && make test'"
ssh agent1@host dcvm cp web:/etc/hosts .   # refused (77): no host paths over agent-shell
```

`dcvm agent-shell [--name <label>]` is the forced command itself
(`--name` labels the key in the journal); it refuses root and dcvm admins.

### Finding VM IP Address

```bash
dcvm status            # IP column of the VM table
dcvm info web          # one VM
dcvm network           # DHCP leases, static IPs and port mappings
```

## File Transfer

### Using dcvm cp

```bash
dcvm cp ./app web:/home/ubuntu/app     # to the VM (folders too)
dcvm cp web:/var/log/syslog .          # from the VM
```

A local path with a colon needs `./` or a full path in front
(`./a:b.txt`); otherwise dcvm reads the part before the colon as a VM name.

### Using SCP

```bash
# Copy to VM
scp file.txt ubuntu@<vm-ip>:/home/ubuntu/

# Copy from VM
scp ubuntu@<vm-ip>:/path/to/file.txt ./
```

### Using SFTP

```bash
sftp ubuntu@<vm-ip>
```

### Using Shared NFS

If you enabled the NFS share when installing (the installer asks; the default
is no), VMs mount `$DATACENTER_BASE/nfs-share` at `/mnt/shared`. Every user
of every VM reads and writes there as one unprivileged account (`dcvm-nfs`),
so any VM can change or delete any file in it, also across users. On the host the folder
belongs to `dcvm-nfs` with mode 700, so no other host user can read it. Read [Security](security.md#network-exposure) before
enabling it.

```bash
# On host
sudo cp /srv/datacenter/nfs-share/file.txt .

# On VM
ls /mnt/shared/
```

## Package Installation

### During VM Creation

```bash
dcvm create webserver -f -p pass123 -k nginx,php,mysql-server
```

### Service setup for `-k` packages

Besides installing the package, dcvm sets up a service only for these exact
names. Names that only contain them, such as `nginx-extras`,
`libapache2-mod-php` or `python3-docker`, are installed as typed with no
setup.

| `-k` name | Setup |
| --- | --- |
| `nginx` | Enables and starts nginx and writes a welcome `index.html` (`/var/www/html`; `/usr/share/nginx/html` on Arch Linux) |
| `apache2` (also `apache` on Arch Linux) | Enables and starts Apache (`apache2`; package `apache`, service `httpd` on Arch Linux) and writes a welcome `index.html` (`/var/www/html`; `/srv/http` on Arch Linux) |
| `docker`, `docker.io` | Installs Docker (`docker.io` on Debian, Ubuntu and Kali, where the `docker` package is an unrelated tray app; `docker` on Arch Linux), enables and starts it and adds the VM user to the `docker` group |
| `mysql-server`, `default-mysql-server` | Installs the database server below and sets the database passwords |

`nginx` and `apache2` (or `apache`) together are refused, since both need
port 80.

Database server installed:

| OS | `-k mysql-server` | `-k default-mysql-server` |
| --- | --- | --- |
| Ubuntu 20.04/22.04/24.04 | MySQL (`mysql-server`, service `mysql`) | `default-mysql-server` (MySQL, service `mysql`) |
| Debian 11/12/13, Kali Linux | MariaDB (`mariadb-server`, service `mariadb`) | `default-mysql-server` (MariaDB, service `mariadb`) |
| Arch Linux | MariaDB (`mariadb`, service `mariadb`) | MariaDB (`mariadb`, service `mariadb`) |
| Fedora 44/45 | MariaDB (`mariadb-server`, service `mariadb`) | MariaDB (`mariadb-server`, service `mariadb`) |

Database accounts:

- With MariaDB, the database `root@localhost` gets the VM password (`-p`) and
  keeps its passwordless login from the system root account (`sudo mariadb`).
  With MySQL, `root@localhost` keeps only that passwordless login
  (`sudo mysql`).
- Unless the username is `root`, a database user with the VM username and
  password is created with all privileges.
- If this setup fails, the VM still boots and the failure is logged in the
  guest to `/var/log/dcvm-packages.log`.

### After VM Creation

Connect to VM and use apt:

```bash
ssh ubuntu@<vm-ip>
sudo apt update
sudo apt install package-name
```

## Common Operations

### Create a Web Server VM

```bash
dcvm create webserver \
  -f -p securepass \
  -m 2048 -c 2 -d 30G \
  -k nginx,php,mysql-server
```

### Create a Database Server VM

```bash
dcvm create dbserver \
  -f -p securepass \
  -m 4096 -c 4 -d 100G \
  -k mysql-server
```

### Create a Docker Host VM

```bash
dcvm create dockerhost \
  -f -p securepass \
  -m 8192 -c 4 -d 200G \
  -k docker.io
```

### Create a VM with Tailscale VPN

```bash
# Interactive - will prompt for auth key
dcvm create vpn-server -k tailscale

# Force mode - install only (manual connect later)
dcvm create vpn-server \
  -f -p securepass \
  -k tailscale

# Force mode - auto-connect with auth key
dcvm create vpn-server \
  -f -p securepass \
  -k tailscale,nginx \
  --tailscale-authkey tskey-auth-xxxxx

# Force mode - authkey alone (auto-installs tailscale)
dcvm create vpn-server \
  -f -p securepass \
  --tailscale-authkey tskey-auth-xxxxx
```

After VM creation with Tailscale:
- **Auto-connect**: VM will automatically join your Tailscale network
- **Manual connect**: SSH into the VM and run `sudo tailscale up`
- **Check status**: Run `tailscale status` inside the VM
- **Get Tailscale IP**: Run `tailscale ip` inside the VM

## Tips and Best Practices

### 1. Resource Allocation
- Don't allocate all host resources to VMs
- Leave at least 1 CPU and 25% RAM for the host
- Monitor host resource usage

### 2. Backups
- Backup VMs regularly
- Test restore procedures
- Keep backups on separate storage

### 3. Security
- Use strong passwords
- Enable SSH key authentication
- Disable root login when not needed
- Keep VMs updated

### 4. Networking
- Use port forwarding for external access
- Configure firewall rules as needed
- Monitor network traffic

### 5. Storage
- Clean up old backups regularly
- Monitor disk usage
- Plan for growth

## Troubleshooting

### VM Won't Start

```bash
# Check VM status
dcvm info myvm

# Check system logs
journalctl -xe

# Fix locked resources (force-stops the VM)
dcvm fix-lock myvm
```

### Can't Connect to VM

```bash
# Verify VM is running
dcvm info myvm

# Check network
dcvm network

# Verify SSH service in VM
virsh console myvm
# Then: systemctl status ssh
```

### Out of Space

```bash
# Check disk use
du -sh /srv/datacenter/*

# Delete old backups and unused VMs
dcvm backup delete myvm
dcvm delete old-vm
```

## Advanced Usage

For advanced topics, see:
- [Networking Guide](networking.md)
- [Backup and Restore](backups.md)
- [Operations and troubleshooting](operations.md)
- [Examples](examples/)

## Updating DCVM

For admins only.

### Check for Updates

```bash
dcvm self-update --check
```

### Update to Latest Version

```bash
dcvm self-update
```

### Force Update

```bash
dcvm self-update --force
```

The self-update command:
- compares the installed version with the latest one on GitHub
- saves the installed version in `/var/lib/dcvm/backups` (the last 3 are kept)
- downloads and installs the new files

`dcvm self-update --revert` lists the saved versions and puts the one you pick
back.

## Uninstalling DCVM

For admins only.

```bash
dcvm uninstall
```

> [!WARNING]
> **Uninstalling is destructive and cannot be undone.** After a confirmation it
> deletes every VM on the dcvm network with its disks, and the whole
> `DATACENTER_BASE` folder with **all backups**. Copy out what you want to
> keep first. What it removes and what it leaves is listed in
> [Installation › Uninstallation](installation.md#uninstallation).

## Getting Help

```bash
# General help
dcvm help

# Command-specific help (shows help only, never runs the command)
dcvm create --help
dcvm network ports --help

# A short guide for AI agents
dcvm help agents
```

## Next Steps

- Explore [Examples](examples/)
- Read [Networking Guide](networking.md)
- Learn about [Backup Strategies](backups.md)
