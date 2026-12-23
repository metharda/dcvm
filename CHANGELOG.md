# Changelog

All notable changes to dcvm are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versions are the `Version:` string reported by `dcvm version` (defined in
`show_version()` in the `dcvm` entry point). Each release is tagged `vX.Y.Z` on
`main`, and each version heading links to the compare between the previous tag
and its own (0.5.2, the first tag, links to its tag page). The date is the day
that version first landed on `main`. Entries were reconstructed from git
history, so the commit or PR is listed for each release.

## [Unreleased]

## [1.0.1] - 2026-12-23

### Added

- A website with recorded demos, measured comparisons and the docs: https://metharda.github.io/dcvm/
- `dcvm create --no-upgrade` skips the OS updates at first boot, so a VM is ready sooner (Ubuntu 24.04: 64 s instead of 81 s on one host, 125 s instead of 265 s on a slower one); it is for short-lived VMs, as the VM keeps the updates of its base image's build date. Refused on Arch and for ISOs; `dcvm version --json` lists it as `no-upgrade`
- `dcvm delete --force` powers the VM off at once instead of giving it 10 seconds to shut down; `dcvm version --json` lists it as `delete-force`

### Changed

- Creating, deleting, sharing or unsharing a VM, or changing its owner, no longer pauses the network of other VMs: who may reach whom is kept only in dcvm's nftables tables, and every VM has the same libvirt filter. The update to 1.0.1 swaps running VMs' filters without a pause. `dcvm owner` on Fedora takes about a second instead of minutes (#269)
- New VMs get a fixed network port name (`dc` and a hash of their UUID); existing VMs get theirs at their next start
- Routed traffic of all VMs now passes the host's own FORWARD rules (Docker's `DOCKER-USER`, ufw), as only shared VMs' traffic did before
- `dcvm share`, `unshare` and `egress` exit 1 when nft refuses dcvm's table, instead of reporting success
- `dcvm delete --all` asks every running VM to shut down first and waits once, instead of up to 10 seconds per VM
- `dcvm delete` runs `net-update` only for a DHCP reservation that exists, as each one makes libvirt rewrite the network's firewall rules, and no longer sleeps 2 seconds before its last check
- `dcvm backup create` keeps the VM off only while it copies the disk (a clone on btrfs or XFS), starts it, and then compresses the copy, with `gzip -1` or `pigz -1`; a VM with a 400 MB disk was off for 4 to 6 seconds, where 1.0.0 took 21 with 600 MB. Without room for a second copy (twice the disk plus 1 GiB) it compresses with the VM off, as before, and says so
- `dcvm backup create` waits for a VM that is still booting only until it is ready, not until it is 90 seconds old; during dcvm's first-boot setup it waits up to 10 minutes, so the backup doesn't stop the VM halfway through it
- `dcvm backup restore` unpacks the disk once instead of twice and drops 6 seconds of fixed sleeps and a fix-lock run that did nothing; it stops a running VM within seconds of a request it missed. A restore that would leave less than 256 MiB free is refused, and an archive that unpacks to more than it claims can no longer fill the disk
- `dcvm backup export` packs the disk straight from the backup folder instead of copying it first, and only stores, instead of compressing again, a disk that is compressed already; an admin's export with libguestfs unpacks and compresses the disk once instead of twice. Packages stay readable by 1.0
- `dcvm doctor` reports folders that an interrupted backup, export or import left in `backups/`, and `--fix` removes them
- `dcvm status`, `list` and `doctor` ask libvirt everything in a few `virsh` processes instead of dozens per VM, and `status` runs doctor's checks while it prints the table: `status` takes 0.4 s instead of 1.1 s with one VM, 0.8 s instead of 2.4 s with five, and about a third of the time on a busy host
- `dcvm create` and `create-iso` with `--wait` look for SSH every second instead of every 3; `dcvm backup ssh-setup` no longer sleeps 30 seconds after starting a stopped VM, as it waits for the address and SSH anyway
- Self-update and the installer say that they are waiting for libvirt, once, instead of waiting up to 5 minutes without a word (part of #253)
- `dcvm doctor` reports VMs still on 1.0.0's filter, STP or link-local learning on dcvm's bridge, and VM ports dcvm's table doesn't list yet; it waits for libvirt's full filter, not its DHCP-only one, also for shared VMs

### Fixed

- `dcvm stop` asks again every 5 seconds, so a VM still booting, which ignores the first request, shuts down within seconds instead of failing after 120; `stop --all` waits for all VMs at once (#270)
- Ctrl-C while `dcvm stop` waits says the VMs are still shutting down, as it was meant to (#270)
- `dcvm delete` of a paused VM, or one that would not power off, no longer leaves it running without a definition while its disk is removed; such a VM is now kept whole with an error
- `dcvm backup create` of a paused VM is refused instead of copying a disk that QEMU still has open, and Ctrl-C while the VM shuts down starts it again instead of leaving it off
- Ctrl-C while `dcvm backup restore` or `import` unpacks a disk no longer leaves the half-unpacked disk, or the imported backup, behind
- `CollectMode=` in `dcvm@.service` is in `[Unit]`, where systemd reads it, so failed requests no longer stay loaded and systemd no longer logs an unknown key on each request; self-update and `dcvm doctor --fix` rewrite the unit (#252)
- `dcvm delete` removes a VM that has a managed save image, which libvirt refused to undefine
- A backup that root or a `dcvm-admin` restores or imports under a new name has network again: the copy's new MAC is written into the guest's network config, which cloud-init ties to the MAC, so the copy never asked for an address (since 0.9.12)
- A shared VM can answer a VM of another owner as soon as `dcvm wait` sees its address, and otherwise within 5 minutes, instead of only after the next filter change (#271)
- `dcvm network restart`, and `stop` then `start`, no longer leave every running VM without network until libvirt or the VM restarts: they put the VMs' ports back on the new bridge, and name a VM they can't (one whose filter is gone). `dcvm doctor` names VMs cut off by `virsh net-destroy` and `net-start` as such, instead of blaming a failed filter, and `--fix` puts them back
- `dcvm doctor --fix` (and so `dcvm-boot.service`) gives a running VM its network back when libvirt cut it off after a failed filter: it has libvirt build the filter again, with the port blocked until it is there. Before, doctor only printed commands to run, and the VM stayed offline until its next start
- `dcvm doctor --fix` gets libvirt going again when a VM's port that is down keeps it from starting, and no longer runs into this itself when it restarts libvirt; `dcvm doctor` names the port
- `dcvm doctor` notices when nothing leads to a VM's libvirt filter any more (`ebtables -t nat -F`), instead of checking only that the filter's chains exist
- `dcvm doctor` no longer warns that a VM's port is "not in dcvm's tables" when systemd-udevd gave the port a MAC of its own, which `--fix` could not clear
- `dcvm status`, `dcvm doctor` and the hourly check no longer run `ebtables -L`, which on the nf_tables backend rewrites a rule in every chain: on a busy host that could make libvirt fail while it set up a starting VM's filter and take the VM's network port down until its next start

### Security

- A VM can no longer send with another VM's MAC, or claim an address another VM holds, even while libvirt restarts or rebuilds its filter, nor send the gateway's ARP to other VMs
- A VM can no longer release or take another VM's DHCP lease with a forged client hardware address
- STP, link-local MAC learning and multicast snooping are off on dcvm's bridge, so a guest's BPDUs, link-local frames or IGMP queries can't steer it; new networks are saved with `stp='off'`, and the update writes that into the existing one
- Broadcasts and multicast between VMs are judged per receiving port in dcvm's bridge table, and unicast between owners is blocked there too, also without br_netfilter
- If nftables.service, `nft flush ruleset` or anything else deletes dcvm's tables, the reaper loads them again within 5 minutes; at boot with a broken or missing `isolation.nft`, VMs can't reach each other until dcvm-boot loads the real table

## [1.0.0] - 2026-12-10

The 1.x stability promise starts here: command names, flags, `--json` fields, exit codes, JSON error codes, config keys, the on-disk layout and the socket protocol only change additively until 2.0 ([docs/compatibility.md](docs/compatibility.md)). Upgrading from 0.9.x: see "Upgrading to 1.0" in [docs/installation.md](docs/installation.md).

### Added

- docs/compatibility.md: what stays stable through 1.x (commands, flags, `--json` fields, exit statuses, error codes, config keys, on-disk layout, socket protocol) and how something is deprecated (#202)
- docs/non-goals.md: what dcvm deliberately does not do (#205)
- `dcvm ttl <vm> <90m|2h|3d>` renews a VM's expiry from now, `dcvm ttl <vm> off` removes it and `dcvm ttl <vm>` shows it (`--json` too); users can do this on their own VMs (#206)
- `max_ttl` in `/etc/dcvm/limits.conf` (global or `user.<name>.max_ttl`, e.g. `7d`): users' VMs then need a `--ttl` of at most that, renewals are capped and `dcvm ttl <vm> off` is refused (#206)
- Every `--json` output carries `"api": 1`; `dcvm version --json` prints the version, the API level and the optional features (`extensions`) (#203)
- A `--json` command that fails prints `{"api":1,"error":{"code":"...","message":"..."}}` on stdout, with a fixed error code such as `not-found`, `denied` or `quota-exceeded` (#204)
- `dcvm share <vm>` and `dcvm unshare <vm>`, and `--shared` for `create` and `create-iso`: a shared VM accepts connections from every user's VMs; users can share their own VMs (#208)
- `install-dcvm.sh --help` (or `-h`) lists the installer's options (#217)
- Running the same `create -f` again returns your existing VM with exit 0 (`"created": false` in JSON, `"created": true` for a new one) instead of failing, as long as it was made with the same options and password; your own VM made with other options fails with `exists-different` (#207)
- `dcvm delete <vm> --json` prints `{"api":1,"name":...,"deleted":true}`, and `"deleted":false` with exit 0 for a VM that doesn't exist or isn't yours, so a retried delete doesn't fail (#207)
- The installer says when the host is end of life (Debian 11, Ubuntu 20.04) and what to do; it never changes the package sources (#214)
- `dcvm relay <vm> [port]` connects ssh, scp and other tools to your own VM through the dcvm service, as an OpenSSH ProxyCommand; `relays` in limits.conf caps how many a user has open (8) (#256)
- `dcvm agent-shell` lets an SSH key or account run only dcvm's user commands (#258)
- `info --json` reports `readiness`, and `dcvm wait <vm>` waits until first-boot setup has finished (#259)
- The reaper finishes interrupted deletes and creates and removes their port forwards (#260)
- `dcvm reap -n` (`--dry-run`) shows what the reaper would delete, finish or release, and changes nothing (#260)
- The audit log gets one `vm-end` line for each VM that ends, with its owner and the reason: `deleted`, `ttl-expired`, `create-failed` or `orphan-swept` (#260)
- `dcvm doctor` reports interrupted deletes and creates, VMs on the dcvm network without a record, and DHCP reservations for a MAC no VM has, which `--fix` removes once no port forward or static IP record names their address (#260)
- limits.conf `lan=no` and `nfs=no` keep users' VMs off the host's services, private networks and the NFS share (#261)
- limits.conf `default_ttl` gives users' VMs a TTL when create has no `--ttl` (#263)
- limits.conf `reserve_memory_mb` and `reserve_disk_gb` keep room on the host (#264)
- `--egress` and `dcvm egress` limit where a VM can connect (#262)
- Fedora 45 Cloud as OS 10 (`create -o 10`), from the same ten mirrors and checked against Fedora's `CHECKSUM` file like Fedora 44, which stays OS 9; `-o` now completes the OS numbers

### Changed

- The reaper deletes an expired VM even when it is protected; `protect` only guards against a manual `delete` or `restore` (#206)
- `self-update` from 0.9 removes the expiry of every protected VM and names each one, so these VMs keep living as they did under 0.9; `dcvm ttl <vm> 1d` sets one again (#206, #213)
- `self-update` installs the packages VM isolation needs when they are missing (`ebtables` on Debian and Ubuntu, `libvirt-daemon-config-nwfilter` and `iptables-nft` on Fedora), and warns when that fails (#221)
- `self-update`, the installer and `dcvm doctor --fix` put no network filters on VMs while libvirt's `clean-traffic` filter or `ebtables` is missing, since the VMs would not start with them; they name the packages to install and change nothing (#221)
- `create`, `create-iso` and `backup restore` refuse with `unsupported` (exit 1), naming the packages, when VM isolation can't be set up, instead of making a VM without network; with `libvirt-unavailable` (exit 69) when libvirt doesn't answer (#221)
- Exit statuses are fixed and documented in docs/compatibility.md: 2 for a bad argument or usage, 69 when libvirt doesn't answer, 70 when the dcvm service fails, 75 when a VM is busy, 77 when refused or over quota, 1 for other failures such as a missing VM (which used to exit 77 for group users) (#204)
- The dcvm client and service check each other's protocol version and refuse a mismatched one with a message that says which side is older (#204)
- Traffic between VMs on dcvm's bridge passes iptables (`nf_call_iptables` on that bridge only, set each time the bridge is created by a udev rule, `/etc/udev/rules.d/90-dcvm-bridge.rules`, which runs `/etc/dcvm/bridge-netfilter`); other bridges of the host are left as they were. The installer also installs `ebtables` (Debian, Ubuntu) and `libvirt-daemon-config-nwfilter` (Fedora) (#208, #220)
- `self-update --revert` and `uninstall` turn iptables back off on dcvm's bridge (#220)
- A VM with an address set by hand inside the guest (an ISO install without `--ip`) has no network once it is filtered: give it DHCP, or record the address (see docs/networking.md) (#208)
- `dcvm delete` exits 77 for a protected VM (also as root), 69 when libvirt doesn't answer and 2 for a bad name or usage, instead of 1 (#207)
- A user at their VM quota who retries a create of their own VM gets that VM back, not `quota-exceeded` (#207)
- An invalid VM name in `create` and `create-iso` exits 2 (`invalid-argument`) instead of 1 (#218)
- A busy VM in `dcvm ttl`, `share`, `unshare` and `backup restore` exits 75 (`busy`) instead of 1, restoring over a protected VM exits 77 (`denied`) as root too, and `dcvm <unknown command>` exits 2 (#230)
- `dcvm delete` and `dcvm network ports` exit 75 (`busy`) instead of 1 when another port change holds the port mappings for 30 seconds, and `delete` takes that host-wide lock only once the VM has shut down, so `network ports setup` can no longer re-add forwards that outlive it, and holds it only while it removes the VM's port forwards, no longer through DHCP cleanup (#239)
- Ubuntu 20.04 and Debian 11 hosts are end of life: dcvm 1.0 still works on them, best effort, and a 1.x release may drop them with a notice here (docs/compatibility.md) (#214)
- Commands without JSON output (`start`, `stop`, `share`, `status`, `network`, `backup` and the others) refuse `--json` with `invalid-argument` (exit 2) and the JSON error envelope, for users and root, instead of running and printing text (#241)
- Usage errors of `ssh`, `exec`, `cp`, `status`, `start`, `stop` and `restart`, and `whoami` or `version` with extra arguments, exit 2 (`invalid-argument`, with the JSON error under `--json`) instead of 1 or a normal answer (#243)
- `create` and `create-iso` answer an `--ip` outside the dcvm subnet or on its network, gateway or broadcast address, a missing or invalid password without a terminal, and a disk below the OS's minimum with `invalid-argument` (exit 2) and the exact reason (#243)
- Going over your vCPU, memory or disk quota in `create`, `create-iso` or `backup restore` exits 77 (`quota-exceeded`) instead of 1 (#243)
- A user's `create` of a taken name gets `exists`, and a retry of their own VM with other options `exists-different`, also at their quota (#243)
- A user's `backup restore <vm> <id> <new-name>` to a taken name gets `exists` also at their VM quota (#243)
- `backup export` to a file not opened for writing, or `backup import` of one not opened for reading, gets `invalid-argument` (exit 2) instead of exit 77 (#243)
- Answering no to an in-place `backup restore`, `delete --all` or `backup delete` ends it with exit 130 (`interrupted`) instead of 0, as docs/compatibility.md says for a question answered no (#243)
- Root's and admins' usage errors in `create`, `create-iso`, `info`, `protect`, `unprotect`, `share`, `unshare`, `owner` and `user` exit 2 (`invalid-argument`) as users' already did: an unknown option, a missing or extra argument, an option without its value, a bad `--ttl`, `-m`, `-c`, `-d`, `-k`, `--graphics` or Tailscale key, nginx with apache2, a reserved username (its JSON error says what a username needs), `--disable-root` with root login, and cloud-init options with an ISO (#243)
- Answering no in `network vnc enable` or `disable`, `fix-lock --all`, `network dhcp clear --all`, `network dhcp renew` and `uninstall` ends it with exit 130 (`interrupted`) (#243)
- A create, create-iso or restore that waits over 30 seconds for dcvm's quota lock exits 75 (`busy`), so it can be retried (#243)
- `dcvm exec` with an empty or blank command exits 2 instead of opening a login shell, and `dcvm cp` exits 1 when scp fails instead of passing on scp's own status (255) (#243)
- `dcvm help` with a topic other than `agents`, or more arguments, exits 2; `dcvm version --help` shows its usage (#243)
- `dcvm info` takes `--json` before or after the VM name and refuses more than one name, for root and admins too (#243)
- `backup delete <vm> dd.mm.yyyy` refuses with exit 2 (`invalid-argument`) when that day has more than one backup, instead of deleting one of them; name it as `dd.mm.yyyy-N` or `YYYYMMDD_HHMMSS` (#243)
- A bare `dcvm backup`, `dcvm network ports`, `dcvm network dhcp` or `dcvm network vnc`, and `help` as a group's subcommand (`dcvm network ports help`), show that group's help and exit 0 for every role, as `dcvm template` does; before, users got exit 2 or 77 (#243)
- `template status` with an argument exits 2 (`invalid-argument`) instead of ignoring it; one image's mirrors are `template list <image>` (#243)
- Admin usage errors exit 2 (`invalid-argument`) instead of 1 or a normal run: `doctor` with an unknown option or `--only` area, `template download`, `check` or `best` without an image, `backup` subcommands without a VM, `network ip-forwarding` with a value other than on, off or show, `network status`, `leases` or `show` with extra arguments, `storage` with any argument, `user list` with extra arguments, and `reap` with any argument (it no longer runs); `doctor --vm` of a VM that doesn't exist exits 1 (`not-found`) instead of reporting no problems (#243)
- `backup restore --base` with an empty value or one starting with `-` exits 2 (`invalid-argument`); a relative path is read from your own folder, not the dcvm service's (#243)
- A `--json` refusal names the subcommand (`dcvm network ports show has no --json output`), the same way for root and users, and a user's `backup export ... --json` gets it too instead of `--json is not a folder` (#243)
- An unknown subcommand of `network`, `network ports`, `network dhcp`, `network vnc`, `backup` or `template`, and `network vnc` without a VM, exit 2 (`invalid-argument`) for root too, as for users, instead of 1 (#243)
- `DCVM_VERBOSE` and `NO_COLOR` work for users and admins too, not only for root; `SSH_PORT_START` and `HTTP_PORT_START` for admins (a number from 1024 to 65000; users always get the default port ranges) (#243)
- A user's `delete --all` (or `-a`), `fix-lock --all`, `backup delete --all`, `restore --base` and several VMs in one `create` are refused with `denied` (exit 77), as other admin-only commands are (#243)
- `dcvm reap` exits 69 when libvirt doesn't answer (#260)
- A VM whose delete was interrupted refuses every command of users and admins except `delete`, `info` and `ttl` (`denied`); `dcvm delete <vm>` or the reaper finishes the delete (#260)
- `dcvm doctor --fix` removes the record of a VM gone from libvirt together with its folder, static IP and port forwards, and only when that folder holds no disk; a record whose folder still has a disk is reported and kept (#260)
- `dcvm stop <vm>` and `stop --all` wait until the VM is shut off (up to 120 seconds) instead of returning while the guest is still shutting down, so a `start` right after them starts the VM again instead of finding it still running and leaving it off; a VM still running after 120 seconds exits 1 and names `dcvm stop <vm> --force`, Ctrl-C while waiting exits 130, and a shutdown request libvirt refuses exits 1 instead of 0
- `dcvm help agents` covers the remote-agent setup (#265)

### Fixed

- Updating from 0.9 installs lsof, which fix-lock needs, so doctor doesn't report it missing on every updated host (#213)
- On a busy host, `create`, `create-iso`, `backup restore`, `share` and `unshare` judge only their own VM's network filter and name other VMs whose filter failed in a warning (to admins); a filter update waits up to 15 minutes for another one, and updates queued behind a running one are merged, also while another VM's filter keeps failing. A failed `share`/`unshare` says that the choice is kept and applies at the next filter update (#238)
- A question left unanswered for 5 minutes in a command run through the dcvm socket that holds a VM (such as an in-place `backup restore` or `network vnc enable`) ends it with exit 130 (`interrupted`), so the VM is no longer locked indefinitely and the reaper can delete it on time; and `create --wait` or `create-iso --wait` run without a terminal stops waiting as soon as its caller goes away (Ctrl-C exits 130), instead of keeping the VM locked for up to 30 minutes (#240)
- A cancelled `create --wait` or `create-iso --wait` says it stopped waiting because it was cancelled (#240)
- `self-update` from 0.9.10 or older replaces its port forward rules with the current ones (`dcvm network ports apply`), so `dcvm doctor` no longer reports the saved mappings as having no rule, and closes the VM disks, cloud-init seeds, backups and network records older installers left open to other users, as `dcvm doctor --fix` does (#213)
- A new user's first creates started at the same time make one SSH key between them; before, one of the VMs could end up with no key of theirs or an outdated one (#215)
- libvirt starts at boot on hosts that enable none of its units, such as Arch Linux; before, libvirt and every VM stayed down after a reboot until someone started libvirtd (#214)
- On hosts whose libvirt filters with nftables (Arch Linux, newer Fedora), the host and port forwards reach private VMs too: those filters also see the host's own traffic (#214)
- The installer works on Arch Linux again: bridge-utils and ebtables are gone from its repositories (iptables provides ebtables) and guestfish ships in libguestfs (#214)
- VMs from an ISO can be created on Ubuntu 20.04, whose virt-install doesn't detect the OS (#214)
- `dcvm create` works on hosts whose OS database predates the chosen OS (Debian 13 on Ubuntu 20.04): it uses the newest release of that OS the host knows (#214)
- The installer works on Ubuntu 20.04, which has guestfish only inside libguestfs-tools, and a fresh install no longer makes doctor warn about the static IP records' folder (#214)
- Two creates naming the same new static `--ip` at the same time no longer both get it: the second is refused with `busy` (exit 75) while the first is still running (#212)
- An admin's `backup import` without a new name, and root's own `backup restore` and `backup import`, wait for the VM's lock, so they can't race a user's command on the same VM (#209)
- Restoring a VM made from a user's ISO keeps the staged ISO on the user's disk quota (#210)
- The reaper waits for a busy VM's lock (up to 330 seconds, longer than an unanswered question may take) instead of skipping the VM until its next run, so leaving questions unanswered in a loop no longer keeps an expired VM; it checks the TTL again once it holds the lock, so a `dcvm ttl` renewal made meanwhile wins (#206)
- The installer refuses an unknown argument (it prints the usage and exits 2) instead of starting an install, and stops at once when not run as root, before it downloads or writes anything (#217)
- A `--json` error a group user gets through the socket is byte for byte what root gets locally: compact, without spaces after `:` and `,` (#204)
- `backup import` unpacks the package in the backup directory instead of /tmp (often RAM), checks the free space first, says when the disk is full or shows tar's own error instead of "corrupt archive", and leaves no files behind when interrupted (#223)
- `dcvm start|stop|restart --all` takes each VM's lock and skips (and names) a VM another command is using, such as a backup copying its disk, then exits 1; `start|stop|restart <vm>` run as root waits for the VM's lock too (#225)
- While libvirt doesn't answer, a user's `create`, and `info`, `ttl`, `protect`, `share` and `owner`, fail with `libvirt-unavailable` (69) (#226)
- A create retry is compared with the first on its whole passwords and Tailscale key, so one that differs only after 256 bytes gets `exists-different` (#228)
- `dcvm delete` run as root waits for the VM's lock (exit 75 when it stays busy), so it can't race a user's command or the reaper, and leaves alone a VM a user is still creating (#229)
- The service answers a non-ASCII digit in `-m` or `-c` (such as `²`) with `invalid-argument` instead of an internal error (exit 70) (#231)
- `backup restore <vm> <id> <new-name>` refuses a new name taken by your own VM made with `create -f`, as for any taken name (#232)
- `self-update --revert` to a version before 1.0 takes dcvm's network filters off every VM and removes them first, so VMs keep their network under the older version (#222)
- `backup import` without a terminal (an agent, a script) no longer waits for an answer to the SSH key question; it prints the `dcvm backup ssh-setup` hint instead (#214)
- A user can restore a backup of their deleted VM under its own name (`dcvm backup restore <vm> [<id>]`), as a new VM with their VM quota and `max_ttl`; before, it was refused as `not-found` (#242)
- A `backup import` refused because the VM exists and nobody can answer (no terminal) no longer leaves the imported backup behind as that VM's newest one (#242)
- Restoring a VM made from an ISO in place attaches its staged installer ISO again, as a CD-ROM, instead of dropping it while it stays charged to the disk quota (#242)
- The installer installs `lsof`, which `dcvm fix-lock` (and restore's lock recovery) needs, and `dcvm doctor` reports it missing (#242)
- A user's `create -m 0512` or `-c 01` and its retry with `-m 512` or `-c 1` ask for the same VM (#243)
- Malformed requests to the dcvm service (a NUL byte in an argument, a field of the wrong type, text that isn't valid Unicode, an ISO file not opened for reading) get `invalid-argument` (exit 2) (#243)
- Error messages show control characters from arguments as `?`, so a VM name with terminal escape sequences can't clear or rewrite your terminal (#215)
- `backup delete`, `backup restore` and `backup export` print the backup's stable ID (`YYYYMMDD_HHMMSS`); `dd.mm.yyyy-N` counts the day's current backups, so a repeated delete by `-N` removes another backup, and the help now says so (#215)
- A user's `backup export <vm> latest` (or `dd.mm.yyyy[-N]`) names the package after the backup it holds, `<vm>-YYYYMMDD_HHMMSS.tar.gz`, instead of `<vm>-latest.tar.gz`, so exports of different backups no longer overwrite each other's name (#215)
- `dcvm console` without a terminal fails at once with a hint to `dcvm exec`, instead of printing "Connected" first; `network vnc enable` of a VM that has VNC says "already on for", and `network vnc status` shows the tunnel command with your own user instead of root (#215)
- Tab completion offers `network ports add|remove` and `network vnc` with your VMs, `--all` for `start`, `stop` and `restart`, `--force` for `stop`, the `update` and `-v` aliases, and `delete --all` only to root and admins (#215)
- `self-update --revert` closes its lock on the network filters when listing the VMs fails, instead of then waiting 15 minutes on its own lock (#213)
- When updating from 0.9 can't install the packages, the warning says what each missing one breaks: the isolation packages block new VMs, lsof only `dcvm fix-lock` (#213)
- The examples in `dcvm help agents`, `dcvm create --help` and the docs use VM names the name rules accept (3 to 64 characters) instead of `t1`, `r1` and `db`, so they work when copied (#245)
- The SSH key `create` makes for a user who has none is kept even when that create is refused or fails, since another create started at the same time may already use it; and a create no longer reads a key that is still being written (#215)
- `backup restore <vm> '' <new-name>` restores the latest backup, as documented, instead of refusing it as an invalid backup ID (#243)
- `dcvm ttl <vm> <ttl>` with a malformed TTL, `backup restore` with a malformed new name and `backup export` with a malformed backup ID get `invalid-argument` (exit 2) before the VM is looked up (#243)
- The client takes the passwords a VM takes (4-128 characters on one line) and says so; before, it allowed 1-4096, and a too short password at the quota was refused as over quota (#243)
- The client: a `DCVM_SOCKET` that isn't a socket gets `service-unavailable` (70) instead of being blamed on the `dcvm` group, and an empty one means the default socket; Ctrl-C while dcvm starts exits 130 without a traceback, a refusal that arrives after Ctrl-C keeps its own exit status, and an interrupted `--json` command prints an `interrupted` error; a full or closed stdout or stderr no longer ends in a traceback or exit 120 (#243)
- More than 64 arguments, an argument over 4096 characters or one that isn't UTF-8 get a message that names the problem instead of "malformed request" (#215)
- Once a VM's TTL has ended, the service refuses a user's or admin's command that would take the VM's lock (anything but `ttl`, `delete` and `info`) with `denied` (77), so repeating an unanswered question, such as an in-place `backup restore`, can no longer keep the VM from the reaper (#206)
- An in-place `backup restore` that waited for a VM the reaper deleted meanwhile is refused with `busy` (75) instead of bringing the VM back without its owner, TTL or quota charge (#206)
- `delete` with an unknown option names it; a `DCVM_SOCKET` you may not open says so (70) instead of blaming the `dcvm` group; `backup` help shows the real backup folder (#215)
- An in-place `backup restore` without a terminal needs `--yes`, as `delete` does: without it, a user gets `invalid-argument` (exit 2) naming `--yes` instead of exit 1 "No answer" (#243)
- The same `create` of the same VM started twice at once by its owner: the second now returns the VM with `"created": false` (exit 0), or `exists-different` for another spec, instead of `exists` (#215)
- A user's `create` of several VMs, `fix-lock --all` and `backup delete --all` get `denied` (77) before their options or `--json` are checked (#243)
- The client: Ctrl-C in its first moments exits 130 (with the `interrupted` error under `--json`) instead of a traceback, and also works while it waits for another create to finish making your SSH key; a FIFO in `~/.ssh` no longer hangs it; a `DCVM_SOCKET` behind a folder you can't open, or too long a path, gets a message that says so (70) instead of blaming the `dcvm` group or printing "None"; `--json` error messages show control characters as `?` (#243)
- The service's refusal lines follow `NO_COLOR` and `TERM=dumb`, and the error it hands the client shows control characters as `?` (#215)
- A command run through the dcvm socket whose output can't be written exits 1 with a message when stdout is full or unwritable, and 141 without one when the reader has gone (`dcvm list | head -1`), as root's own dcvm does, instead of 0 (#243)
- `dcvm ssh`, `exec` and `cp` use the SSH keys in `$HOME/.ssh`, where `create` took your key from, also when `$HOME` is not your home in the passwd database (#215)
- `create --graphics none` of Kali or Debian 13, and `network vnc disable` of such a VM, are refused (exit 2): without a display these VMs loop in GRUB and never boot (#215)
- `create --wait` and `create-iso --wait` give up at once with `"ready": false` when the VM is not running (such as a retry of your own stopped VM) and say to start it, instead of holding the VM's lock for 10 (or 30) minutes (#215)
- `-u` takes lowercase names only, for root as for users, and refuses accounts the cloud images already have (such as `daemon`, `www-data`, `nobody` or `sshd`), which could not log in; the message states the rule (#215)
- Debian, Ubuntu and Kali VMs get `~/Documents`, `~/Downloads` and `~/Scripts` instead of one folder named `{Documents,Downloads,Scripts}` (#215)
- `start <vm>` points to `network ports show` when the VM already has port forwards, `console` with no port forwards of yours says so instead of printing an empty table, and `network vnc enable` of a stopped VM that has VNC prints its message on one line (#215)
- A multi-name create says how many VMs it made and how many already existed, instead of "All 2 VMs created" when it made none (#215)
- `fix-lock` and `backup troubleshoot` no longer crash with a Python traceback on VMs whose definition has an `ns0:` prefix (VMs created with VNC or SPICE), and new VNC and SPICE VMs keep libvirt's `libosinfo:` prefix (#215)
- `backup restore --base` refuses a file whose sha256 differs from the build the backup records, instead of restoring a VM that doesn't boot; backups that record no build still take any file (#215)
- `backup list` shows each backup's stable ID (`YYYYMMDD_HHMMSS`) in place of the time it was taken, so the ID that errors and `delete` refer to is there to copy (#215)
- An interactive `backup delete` that picks the same number twice counts it once (#215)
- Port forwards: the check for libvirt's nftables backend looked in the wrong table family and never matched (#208)
- The installer stops, naming the fix (`chmod -R go-w <folder>`, `chown` when another user owns the files, or moving it), when other users can write to the checkout it runs from, instead of running with files fetched from GitHub's main branch, which failed halfway (`host_eol: command not found`) (#215)
- `self-update --force` to a 0.9 version first undoes this version's setup, as `--revert` does (dcvm's nftables tables, the VMs' filters, the services), so VMs created after it reach other VMs again (#213)
- `self-update` restarts libvirt when it moved libvirt's VM filters back to iptables, and it and `dcvm doctor --fix` delete the empty nftables tables libvirt keeps from its nftables backend; doctor no longer reports libvirt filtering with nftables for good after such an update (#213)
- `self-update` from 0.9 waits (up to 5 minutes) for libvirt to answer after that restart before it sets up VM isolation, and so does the installer; before, on Ubuntu 24.04 it could report `libvirt-daemon-config-nwfilter` missing although it was installed, and leave every VM without its owner filter until `dcvm doctor --fix`. While libvirt does not answer, they now say so instead of naming a package (#208)
- libvirt 12.10's leftover nftables table (`bridge libvirt_nwfilter_ethernet`) counts as unused once its per-port maps are empty, so `doctor --fix` and `self-update` delete it, also when libvirt empties them seconds after its restart, but not while a libvirt daemon started before the pin still runs (doctor reports it and `--fix` restarts it first); doctor names the tables to delete from the host's own listing (#213)
- On Fedora with libvirt's modular daemons, SELinux denied virtnwfilterd the packet socket its DHCP address learning needs, so the filter driver failed to start, virtnwfilterd restarted over and over, and `virsh` and every VM start hung: the installer and `self-update` add a local policy module, `dcvm_nwfilter`, where the loaded policy knows virtnwfilterd, and `--revert` and uninstall remove it; doctor fails without it (`--fix` installs it). Its rule is optional, so a later policy without virtnwfilterd still builds (#208)
- `dcvm doctor` fails when a libvirt daemon (libvirtd, virtqemud, virtnetworkd, virtnwfilterd) has failed, before `virsh` hangs on it, and `--fix` restarts it (#215)
- After nftables.service starts, reloads or stops, the port forwards come back (only once libvirt's rules are back above them, through dcvm-boot.service) instead of staying lost until `dcvm doctor --fix`; a stop (`systemctl stop nftables`, which flushes the ruleset) also loads dcvm's tables again (#208)
- `dcvm doctor --fix` restarts the libvirt daemon whose rules are gone (libvirtd, or with the modular daemons virtnetworkd for the network's rules and virtnwfilterd for the VMs' filters, so a flush that took only the network's rules no longer makes virtnwfilterd apply every VM's filter a second time, cutting VMs off for tens of seconds after dcvm-boot.service ended), also when only the network's own rules are gone, and waits up to 10 minutes for its rules, restarting it again (up to 3 times in all) only when a daemon ended inactive (libvirt 6.0 exits cleanly after its filter driver failed; a virtnwfilterd that exited idle has not ended, so its filters are not applied a third time) or nftables.service flushed the rules again meanwhile, not while libvirt is still applying many VMs' filters; it applies the port forwards once libvirt's rules are back, or, when it gives up, once the network's rules are, naming the failure in doctor's own lines and counting it as a problem (it could end "No problems found" when only the network's rules stayed missing); it reports a VM port libvirt took off the bridge after a failed filter, with the command that puts it back (not a link the admin set down), and waits for no filter on such a port; dcvm-boot.service gives up after 30 minutes, so a hung `virsh` no longer swallows later nftables.service events (#208)
- `dcvm doctor` no longer hangs on Fedora without the SELinux module: virtnwfilterd then exits cleanly and is started again on the next request, so it never shows as failed and `virsh` waits forever; doctor skips its libvirt checks with one line instead (and checks libvirt in the same run once `--fix` installed the module), gives `virsh list` 60 seconds outside `--fix`, reports a libvirt that does not answer once, naming the areas whose checks it skipped (also on the line of a libvirt daemon that failed) (as busy, not failed, within 10 minutes of its start, while it applies every VM's filter again; with the modular daemons a virtnwfilterd start counts only while it runs, as an idle one is started again by any filter call) (naming virtqemud on hosts with the modular daemons, not `systemctl start libvirtd`), and no longer calls every VM folder orphaned or hangs in the backups check when libvirt does not answer (#215)
- `dcvm doctor --fix` deletes libvirt's emptied nftables tables also when libvirt empties them only after the restart, once it applied every VM's filter again (80–100 s with 3 VMs), where they stayed until a second `--fix` (#213)
- After `nft flush ruleset`, `dcvm doctor` names dcvm's missing nftables tables as well as libvirt's missing rules (#208)
- `dcvm doctor` reports dcvm's missing nftables tables also while libvirt does not answer, and `--fix` loads them then (naming why when it could not), where VMs of different owners stayed able to reach each other until libvirt answered; it also fails when only libvirt's network rules (NAT, forwarding) are gone, which it reported as all well with no VM running and no port forward saved (#208)
- `dcvm doctor --fix` (and dcvm-boot.service after a flush) applies the port forwards only once libvirt's rules are back, no longer also seconds before, when libvirt's chains then went in above them and they stopped working for a while, nor while libvirt's network rules are still missing when it gives up; its "Port forwards" line now comes after "VM isolation" (#208)
- nftables.service events that removed nothing, such as Fedora's `systemctl start nftables`, which loads its rules without a flush, no longer start dcvm-boot.service: its requests woke an idle virtnwfilterd, which applied every VM's filter again (about 24 s per VM on Fedora). The drop-in acts only when dcvm's tables are gone; `self-update` or `dcvm doctor --fix` rewrites it (#208)
- After a flush, `dcvm doctor --fix` and dcvm-boot.service wait for the full filter of a VM that learns its address from DHCP, where they could end while libvirt had only put back the filter it uses before it knows the address, and the VM's traffic and port forwards failed for about 20 s more; a VM libvirt has no unexpired lease for (no lease yet, as for every VM at boot, a static address, a stopped DHCP client) is not waited for, and doctor reports no missing rules for it, not even libvirt's FORWARD jump, which comes only with a learned address, so dcvm-boot.service does not restart libvirt at every boot while the VMs learn their addresses (#208)
- The hourly storage check no longer also runs at every boot (its timer started it while the VMs were starting), runs after dcvm-boot.service, and stops its health report after 10 minutes, so a hung `virsh` can't keep it running; `self-update` or `dcvm doctor --fix` rewrites the older units
- `dcvm doctor` reads the free space on hosts whose awk is mawk 1.3.4 (Debian 12, Ubuntu 22.04), which printed more than 2 GB as `1.72e+11`, so the Free space line warned that df could not read the folder (#215)
- Deleting a VM that is already gone from libvirt also frees its static IP's DHCP reservation, so `--ip` can take that address again (#260)
- `dcvm doctor` counts ISO uploads and record writes left by an interrupted command as leftovers, which `--fix` removes (#260)
- `uninstall` also stops a reaper run in progress (#260)
- `self-update --revert` on SELinux hosts (Fedora) left dcvm's files labelled `var_lib_t`, so datacenter-storage.service failed with 203/EXEC; `self-update` and `--revert` now restore the files' SELinux labels
- `dcvm exec` and `dcvm ssh` no longer fail now and then with "kex_exchange_identification: Interrupted system call" on hosts with OpenSSH 8.2 or 8.3 (Ubuntu 20.04): a helper process could outlive the switch to ssh and interrupt its wait for the VM's banner
- Kali VMs had no network after their first restart: Kali's cloud image leaves `netplan-configure.service` off, and netplan 1.2 sets up the network at boot only from that service. New VMs now turn it on during first boot; for a Kali VM made before, run `sudo systemctl enable netplan-configure.service` in it

### Security

- docs/security.md says what isolation doesn't cover: any account on the host can connect to every VM, and libvirt's own files and the process list name VMs (#227)
- A VM whose SSH never answers no longer keeps the first cloud-init seed (password hashes, keys) attached: dcvm swaps in the copy without `user-data` after 30 minutes anyway (#211)
- VMs of different owners can no longer reach each other on the dcvm network, at the IP or the Ethernet level; a user's own VMs, and root's, still reach each other. Every VM gets a libvirt network filter that also stops it from using another address (IP, MAC or ARP) than its own. `self-update`, the installer and `dcvm doctor --fix` put existing VMs under it; a running VM on DHCP keeps the address the host leased it while that lease lasts or until its next start, and only one without a known lease has its link cut for 5 seconds to ask again (guests whose DHCP client ignores that, such as ifupdown's dhclient, kept no network until their lease renewed) (#208, #213)
- A backup a user restores as a new VM (or under the name of their VM the reaper deleted) expires after their `max_ttl` instead of never; an in-place restore keeps the VM's expiry (#224)
- A restored or imported VM keeps its NVRAM file only when it is the VM's own `<name>_VARS.fd`, so a crafted package can no longer point it at another VM's UEFI variables (#235)
- A restored or imported VM keeps its NVRAM template only when it lies under /usr/share with no `..` in its path, so a crafted package can no longer make libvirt copy a root-only host file, such as /etc/shadow, into the VM (#237)
- `backup export` and restoring a backup as a new VM take the cloud-init files and static IP of the VM now named so only when it still belongs to the backup's owner (#236)
- A VM name that is all digits or shaped like a UUID is refused: virsh reads such a name as another VM's ID or UUID, so `stop`, `console` or `delete` of a VM named `005` could act on another user's VM (#218)
- VMs from 0.9 with such a name still get their network filter (dcvm addresses them by UUID, as root's VMs); `self-update` and `dcvm doctor` name them with how to rename them (#218)
- While a VM has port forwards, its address is reserved for it in DHCP, so once it stops another user's VM can't take the address and receive the forwarded traffic; `ports remove` and `delete` drop the reservation, and `self-update` reserves the addresses of existing forwards (#219)
- dnsmasq on the dcvm network ignores DHCP client-ids, so a VM can no longer get and use several addresses by sending different client-ids; a new install has it at once, an existing network from its next start (a reboot), since restarting it would cut every VM off. It needs dnsmasq 2.81 or later: on an older one (Ubuntu 20.04 without updates) dcvm leaves the option out, since that dnsmasq would not start, and warns (#233)
- A private VM accepts related traffic, such as ICMP errors, only from the host and its owner's VMs (#234)
- A VM receives only the Ethernet frames addressed to its own MAC, and broadcasts and multicasts: a frame the bridge floods to every port (when it has forgotten where a VM is) no longer reaches other users' VMs, shared VMs included (#208)
- `dcvm doctor` checks each of dcvm's network filters by its whole name, so a missing filter is no longer hidden by another whose name starts the same (#208)
- A private VM accepts the traffic of a connection it didn't open only from the host and its owner's VMs, also once the connection is established; replies to its own connections still come from anyone. `share`, `unshare` and `create --shared` change only dcvm's nftables tables and that VM's own filter, never a filter other VMs use, so no connection from another user's VM gets through while sharing changes, and libvirt no longer re-applies every VM's filter (a minute on Arch) or crashes doing so; connections other users' VMs opened to a shared VM end when it is unshared. A shared VM's broadcast ARP request for another user's VM goes, as unicast, only to the VM holding the address, and other users' private VMs no longer see it (#208, #269)
- VMs of different owners are also kept apart by dcvm's own nftables tables (`inet dcvm`, `bridge dcvm`), which libvirt never rewrites: while it applied any VM's filter, or a VM was shared or unshared, libvirt left gaps of up to 0.15 s in which another owner's VM could reach a private VM; no VM can send another VM a DHCP offer, also not its own or a shared VM (#208)
- While a running VM's filter changes (share, unshare, owner, and its owner creating or restoring a VM), dcvm's bridge table drops that VM's traffic for the few seconds libvirt needs: libvirt takes the old filter off before the new one is on, and in between the VM could send with any address. The guest keeps its link and DHCP lease; without dcvm's table its link is down instead (one already down stays down), and an interrupted refresh lets the traffic through again (#208)
- `dcvm doctor` fails when libvirt's own filter rules are gone from running VMs (a start, restart or reload of nftables.service, or `nft flush ruleset`, removes them, with libvirt's NAT rules), where it said all was well while VMs could use any address, and `--fix` restarts libvirt; it also fails when an interrupted filter change left a VM's traffic dropped. The nftables.service drop-in loads dcvm's tables again at once and starts dcvm-boot.service, which restarts libvirt and waits for its rules. dcvm asks libvirt for each filter by name, with a 30 s limit, and never lists them (`virsh nwfilter-list` can deadlock libvirt 8.2 and later while VMs learn their addresses); doctor names a filter driver that does not answer, with the recovery, and `--fix` then leaves the filters alone (#208)
- dcvm needs the nftables package: the installer and self-update install it, create and restore refuse new VMs without it, and doctor reports dcvm's tables missing (naming `/etc/dcvm/isolation.nft.failed` when nft refused them). self-update now also sets `firewall_backend = "iptables"` in `/etc/libvirt/network.conf`, as the installer does, so port forwards keep working on libvirt 10.4 and later once nft is installed (#208)
- libvirt's VM filters stay on its iptables backend: where libvirt ships /etc/libvirt/nwfilter.conf with the setting commented out, dcvm sets `firewall_backend = "iptables"` there; a backend the admin set is kept, and doctor reports libvirt filtering with nftables (#208)
- dcvm's logs that name users' VMs, backups and restores (`/var/log/dcvm-backup.log`, `dcvm-reaper.log`, `datacenter-storage.log`, `datacenter-startup.log`) are readable by root only; `self-update` and `dcvm doctor --fix` close the ones older versions left readable to every host user (#244)
- Root's own `dcvm create` reads `DCVM_ROOT_PASSWORD` and `DCVM_TAILSCALE_AUTHKEY` as it already read `DCVM_PASSWORD`, so root too can keep the root password and the Tailscale key out of `ps` (#244)
- Tab completion of `network dhcp clear` offers lease MACs and VMs only to root and admins, so users no longer see other users' VMs there (#244)
- A user's `dcvm status` shows only their own VMs and port forwards, no longer the host's network, subnet and bridge (#244)
- `dcvm uninstall` removes every log that names users' VMs and backups, also `/var/log/dcvm-backup.log` and `dcvm-reaper.log` (#244)
- A user's `create` or restore no longer fails with an error naming another user's VM when that VM's record changes while the quota is read (#244)
- Error messages of the dcvm service and client show control characters as `?`, as root's own errors already did, so an argument can't put escape sequences on a user's terminal (#215)
- `backup restore --base` puts a root-owned copy of the file into the shared builds folder instead of a hard link to it, so the admin who gave it can't change a build other VMs use afterwards (#215)

## [0.9.13] - 2026-11-25

### Added

- `--dry-run` (`-n`) for `dcvm network`: `start`, `stop`, `restart`, `ip-forwarding`, `ports setup|add|remove|apply|clear` and `dhcp clear|cleanup|renew` show what they would change and change nothing (#23)

### Changed

- These commands refuse arguments they don't take instead of ignoring them and running (#23)

## [0.9.12] - 2026-11-25

Bulk bug fixes: GitHub issues #110-#156, #180-#195 and #199 from the 0.9.11
audit. See the PR for the list.

### Fixed

- Admin commands over the socket take the same per-VM lock as users' (backup, restore, start/stop, ports, fix-lock); a restore stages its disk under a per-process name (#119)
- `create a,b,c` locks every named VM, not just the first (#120)
- An ISO copy that hits a short write or changes size is refused instead of published (#135)
- `backup restore <vm> <id> <new>` no longer reserves a fixed 2 vCPU/2 GB/30 GB; the backup's real size is checked (#143)
- A late write timeout can no longer fail a request and remove a VM folder while its module still runs (#186)
- A staged installer ISO counts against the user's disk quota (#187)
- The client shows the server's reason instead of a traceback when it is refused before the request is read (#188)
- `create-iso -o <iso>` works for group users, as it does for root (#189)
- `ports setup` keeps the saved rows of VMs it skips (stopped, no address, no free port), so their host ports are not given to another VM (#122).
- `dcvm network` and `network show` no longer stop at the DHCP leases when the network is inactive (#129).
- `dhcp clear --stale` and `dcvm doctor` release no lease when libvirt can't list one VM's interfaces (#139).
- `dhcp renew` releases only the leases of the VMs whose link it cuts; static and uncut VMs keep theirs (#140).
- `ports setup`, `apply` and `clear` remove only DNAT rules on dcvm's port ranges or in `port-mappings.txt`; a hand-made DNAT to a VM, and the FORWARD rule it needs, stay (#156).
- `self-update` and `--revert` refresh the installed bash completion (#199)
- The XML sanitizer test plants a foreign network and catches a kept `<source network|bridge>` (#199)
- Tests count exit 126/127 as a failure, not an expected refusal; `--quick` runs the help and mirror tests (#199)
- `backup export` refuses a target that is the caller's own stdout or stderr file (#199)
- A quota check that can't read the VMs' usage refuses instead of allowing the create (#199)
- `user.<name>.*` limits win over global lines wherever they stand in `limits.conf` (#199)
- `fix-lock` reads the install's network name and folder, so `--all` finds VMs on custom installs (#199)
- `fix-lock` removes only the VM disk's own `.lock` file, not every lock file under its folder (#199)
- `ports setup` reports a mapping file it couldn't write instead of "saved", and keeps the run's mappings (#199)
- A revert's `pre-revert.sh` fails when a dcvm unit stays active, and the revert then restores the services (#199)
- `create` undoes a half-made VM on error or Ctrl-C (only what it made) and refuses a disk left in the folder (#199)
- `create` and `create-iso` run by root take the per-VM lock; an ISO create's undo removes only the domain it defined (#199)
- `-k docker` installs `moby-engine` on Fedora (#199).
- The Arch pacman keyring setup is retried at boot until it works once (#199).
- `-k mariadb` on Arch and `-k mariadb-server` set up and start the database like `mysql-server` (#199).
- `template status` and `verify` call only real corruption corrupt; an image a VM holds shows as not checked (#199).
- An interrupted `dhcp renew` brings the VM links it cut back up (#199).
- `fix-lock --verbose <vm>` works, the missing-network error names the installer instead of `dcvm install`, and `backup --help` lists `--base` (#199).
- `dcvm status <vm>` is refused with a pointer to `dcvm info` instead of ignoring the name (#199).
- `backup import` stops when it can't make its temporary folder and passes `--yes` to the restore (#199).
- `uninstall` also removes `/etc/dcvm`, the audit and storage logs and `/var/lib/dcvm`, and a cancel exits 1 (#199).
- Docs: static IPs get a DHCP reservation, the create summary doesn't show the password, `--graphics` options are for admins, what uninstall leaves (#199).

### Security

- `ports apply` (also run at boot by `dcvm doctor --fix`) skips rows of deleted VMs and addresses another VM holds, so a saved port can't reach someone else's VM (#123).
- Guest-chosen DHCP hostnames are shown with control characters replaced, so they can't send escape sequences to the admin's terminal (#138).
- Tables and step lines show control characters and backslash escapes in their text literally, so no guest-supplied text sends escape sequences (#199).
- Bash completion offers only the caller's dcvm VMs (from `dcvm list --json`), not every libvirt domain (#199).
- The storage check archives old guest files into a root-only folder on the host, not the NFS share every VM can read and plant links in (#199).
- `doctor --fix` and base moves leave the disk of a paused or shutting-down VM alone (#113)
- `doctor --fix` no longer turns on autostart for a restored copy that keeps another VM's static IP (#114)
- `fix-lock <vm>` refuses libvirt VMs that aren't dcvm's and never declares a raw disk qcow2 (#118)
- The hourly storage check drops a guest that stops answering instead of hanging (#141)
- `doctor --fix` reports a base move, NFS repair or `df` that failed instead of "fixed" (#142)
- Docs: the storage check skips VMs of users without root (#150)
- `fix-lock` stops when libvirt can't stop the VM and never SIGKILLs QEMU (#151)
- `doctor --fix` keeps leftover files that are open or were just copied (#195)
- `self-update --revert` installs the restored version's socket and timers instead of leaving them removed (#125).
- `self-update` installs dcvm's services when they are missing or old instead of running `doctor --fix --only host` (#145).
- Only one `self-update` or `--revert` runs at a time (#194).
- A template download no longer deletes a build a create or restore is still setting up (#137).
- `uninstall` fills in empty settings from the defaults, removes only storage pools inside a real dcvm data folder, keeps the owner records of VMs it could not delete, and reports a firewalld change only when it worked (#154, #155, #192).

### Security
- `template download` accepts only the exact supported image names and downloads to an unpredictable temporary file (#126).
- The installer and `self-update` fetch dcvm only over https: curl refuses a redirect to http and wget follows no redirect (#127).
- A downloaded image is checked only against the official server's checksum and refused when it gives none, so no mirror vouches for its own file (#136).
- Mirrors that redirect to http are not ranked, so aria2c never downloads from them (#193).
- The installer refuses a `DATACENTER_BASE` that another user owns or can write to, and makes the folders it uses inside it root-owned (#191).
### Security

- Backup restore moves every network interface onto dcvm's network and drops host bridges, `<target>`, `<filterref>`, `<virtualport>`, VLANs and network boot; graphics get autoport and a password (#115).
- Backup restore keeps only listed attributes and child elements on every device, so `<input type='evdev'>`, a vhost-user video driver, a TPM state path or `<sysinfo type='fwcfg'>` file no longer survive (#190).
- The cloud-init seed CD-ROM loses its `user-data` (password hashes, Tailscale key, MySQL password) once the guest has read it, and the guest deletes cloud-init's copies at the end of its first boot (#134).

### Fixed

- `--ip` and DHCP network-config match the NIC by its MAC, so they work on Debian, Kali and Fedora, not only with netplan (#130).
- CPU, memory and disk sizes with a leading zero (`-c 08`, `-m 01000`) are read as decimal in the quota check and size parsing (#131).
- `backup restore` stops before touching the VM when its definition can't be saved, and reports what it couldn't put back (#111).
- An interrupted `backup restore` (Ctrl-C, kill) puts the previous VM definition and disk back; the saved definition is kept in the VM's folder (#112).
- `backup export` assembles the package on the backup file system after a free-space check, not in `/tmp`; restore checks the space for the unpacked disk too (#116).
- `backup export` takes the VM's lock and never writes through a link planted at the package path; an existing file is refused (#121).
- `backup import` records and reserves the static IP from the package's `network-config` (#133).
- `backup delete <vm>-YYYYMMDD_HHMMSS` and `<vm>-latest` work in one argument (#182).

### Security

- `backup ssh-setup` uses the VM's host-side address, keeps the guest's host key in a throwaway `known_hosts`, times out on a stalled sshd and prints guest output without escape sequences (#117, #185).
- Restore never opens a user's disk with libguestfs to find the base of a pre-0.9.9 backup (#124).
- A user's backups count toward their `disk_gb` quota; `backup create` reserves room before it writes (#132).
### Security

- `dcvm delete` refuses a name with `../` instead of deleting the host file it points to; owner records check names too (#180)
- `dcvm ssh`, `exec` and `cp` connect only to an address the host knows, never one the guest agent reports (#149)

### Fixed

- `dcvm delete --all` stops when libvirt stops answering instead of removing every VM folder, mapping and rule (#110)
- `start`, `stop` and `restart` with an empty VM name fail instead of acting on every VM (#128)
- `network vnc enable/disable` can offer to stop a running VM for users too (#144)
- `dcvm owner` refuses an account that isn't a dcvm user (#146)
- `dcvm user remove` hands the user's VMs to root, and `user add` does so for VMs of an earlier account with the same UID (#147)
- The reaper and `delete` clear a VM gone from libvirt completely: record, folder, static IP and port forwards (#148)
- `dcvm delete` refuses a libvirt domain that isn't on the dcvm network (#152)
- `dcvm delete` refuses a protected VM even when its domain is already gone (#153)
- `network vnc` leaves a SPICE display and its password alone (#181)

## [0.9.11] - 2026-11-24

Bulk bug fixes: GitHub issues #42-#47 and #68-#108, a security audit, and a
live test with ten parallel testers. See the PR for the list.

**Upgrading:** `sudo dcvm self-update`. Behaviour changes: `start`, `stop` and
`restart` take a VM name or `--all` (a bare `all` is a VM name); `stop <vm>
--force` powers off a guest that ignores shutdown; a user's backup export
keeps the VM's `authorized_keys`; `--ttl` is at most 3650d.

### Fixed
- `start`, `stop` and `restart` take a VM name or `--all`; a bare `all` is a VM name, and `start` with no name no longer starts every VM.
- A create the server refuses leaves no SSH key behind in the user's `~/.ssh`.

- `dcvm help` lists `backup ssh-setup`/`troubleshoot`, `template check`/`best`, `self-update --force` and `network ports rules`; `backup`'s unknown-subcommand message lists `ssh-setup`.
- `dcvm create` without arguments exits 1 like `create-iso`; `dcvm doctor --only` or `--vm` without a value is refused instead of checking nothing.
- Docs and `create --help` say that comma-separated names in one `create` are for root and admins; the user command lists in `docs/users.md` and the routing table in `docs/architecture.md` match the code.
- Network names are matched exactly, so `uninstall`, `delete --all` and other VM lists no longer touch VMs on a network whose name merely contains dcvm's (#90).
- `self-update` handles a failed file list without leaving a backup, and `--revert` runs the old version's pre-revert step only once the saved version is staged, restoring the services if the swap fails (#100).
- `uninstall` needs root, removes the NFS squash user, the storage pools and firewalld services it added, keeps the owner records until the VMs are gone, and never deletes the data folder while a VM still uses a disk in it (#101).
- The test suite installs packages only with `--install-deps` (#103).
- A shut-off VM has no IP: `info --json` no longer shows its old lease, `delete` no longer clears rules for an address another VM may hold now, and `network ports add` refuses a VM that isn't running.
- `dcvm stop <vm> --force` powers off a guest that ignores the shutdown request, for the VM's owner too.
- `start`, `status` and `console` hints name `network ports add <vm>` for users, and a user's `status` counts only their own port forwards.
- `dcvm console` on a stopped VM says to start it first instead of claiming to connect.
- `dcvm network vnc --help` shows VNC help, and an unknown `vnc` action is reported as such.
- `delete`, `list`, `status` and `network show` refuse unknown options instead of ignoring them.

- `backup create` builds the backup in a hidden folder and renames it only when disk, config, owner and base record are all saved; a failed `virsh dumpxml` fails the backup, and the VM is started again on every failure (#91).
- `backup import` records this host's build for the backup, so pruning no longer deletes the base an imported backup needs (#92).
- `backup export` fails instead of packing a truncated disk or a temporary file when unpacking or recompressing the disk fails (#94).
- Builds are never pruned when libvirt can't list the VMs or their disks (#102).
- A user's `backup restore <vm> <id> <new-name>` gives the copy a new hostname, SSH host keys and machine-id on first boot through a fresh cloud-init seed; root never opens the user's disk with libguestfs (#107).
- `backup create` streams the disk straight into gzip (pigz if installed), so it needs at most the disk's allocated size free, not the disk plus its compressed copy; a failed or interrupted backup leaves no partial file (#47).
- Arch guests initialise the pacman keyring before installing packages (#45).
- Ubuntu MySQL keeps `root` on socket login, so `sudo mysql` works; a failed database setup is logged to `/var/log/dcvm-packages.log` (#45, #46).
- Debian 11 guests install packages from archive.debian.org (#46).
- `-k docker` installs `docker.io` on Debian, Ubuntu and Kali; `-k nginx,apache2` is refused (#46).
- `backup export` refuses a descriptor that isn't a regular file opened for writing (#82).
- Ctrl-C exits 130 and a module killed by a signal 128+N, not 241; a client outside the `dcvm` group exits 77 (#73).
- VMs created by a `dcvm-admin` get the admin's SSH key (#74).
- A cancelled create no longer leaves a VM marked ready; its name, quota and staged ISO are freed (#80).
- In-place `backup restore` checks the quota (#79).
- `dcvm backup export ... --full` works over the socket (#71).
- `backup restore` checks the backup, base build and quota before it touches the existing VM, stops a paused VM too, and puts the old VM back if define fails (#75).
- `backup import` refuses to overwrite an existing backup and never deletes one it did not create (#75).
- `backup export` writes to the caller's file through the descriptor, never by reopening it as root (#82).
- `backup export` accepts `latest` and `<vm>-<id>` (#71).
- `dcvm create web,web` no longer overwrites the disk of the VM it just made: repeated names, newlines and empty entries are refused, and a failed create never removes a defined VM's folder (#78).
- cloud-init quotes the hostname, user and SSH key, so names like `yes` or `123` and key comments with `: ` or `#` work; root uses only the first key of `~/.ssh/id_rsa.pub`; `--tailscale-authkey` must look like `tskey-...` and `-k tailscale-exporter` no longer counts as Tailscale (#70).
- Declining "Create it?" exits 130, and a VM whose first start fails is undefined instead of left without a disk (#80).
- Helpers that run Python no longer import modules from the working directory (#81).
- DHCP lease cleanup reports a matched lease without an IPv4 address as not released, works on a stopped network without `dhcp_release`, and rewrites a 0-byte status file as `[]` (uninstall too) (#42).
- `dcvm network dhcp cleanup` goes on after a failed release and reports how many were released (#42).
- Lease MAC completion reads the `.status` file; nothing lists or truncates the unused `.leases` file any more (#43).
- `delete` no longer ends with "No DHCP leases found" after a failed release; the missing `dhcp_release` error names the package for every distro and shows only when a lease needs releasing (#44).
- `dcvm reap` keeps owner records while libvirt is not answering (#72).
- `dcvm info <missing vm>` exits 1; `dcvm ssh/exec/cp` keep its exit code and work without `/usr/local/bin` in `PATH` (#73).
- `dcvm exec`/`ssh`: remote command arguments can no longer be read as ssh options.
- `dcvm fix-lock` really repairs the definition (only the VM's own disk), says when nothing changed, and keeps VNC passwords (#83).
- `dcvm fix-lock` gives a running VM 60 seconds to shut down instead of 3.
- `dcvm doctor` reports a disk as locked or a template as corrupt only when qemu-img says so (#83).
- Installer: `--network-name VALUE` works, the bridge name fits 15 bytes, and a
  network that fails to define or start fails the install (#68).
- Debian/Ubuntu install `iptables`; `dcvm doctor` checks for it (#68).
- `dcvm network status` and `bridge` no longer abort when the bridge is missing (#69).
- DHCP cleanup and `doctor --fix` keep every lease whose MAC belongs to a VM,
  whatever the guest's hostname, and clean orphans without a hostname (#76).
- Port forwards rewrite only traffic to the host, so VM egress to ports
  2221+/8081+ is no longer redirected; `doctor --fix` or `dcvm network ports apply`
  replaces older rules (#77).
- `delete --all` removes only the deleted VMs' forwards and keeps a refused
  VM's lease, mapping and rules (#77).
- `create -o` treats only a path or an `.iso` name as an ISO, skips the OS prompt, and finds Fedora 44's libosinfo variant (#89).
- `create vm1,vm2 -f --disable-root` creates every VM of the batch (#108).
- `dcvm storage` logs in as the VM's recorded user, uses `df -P`, reports a failed cleanup as failed and no longer re-archives its own links (#97).
- `fix-lock` reports a lock it could not remove, never kills another process using the disk, and `--all` asks first (`--yes` without a terminal) (#104).
- `doctor` checks cloud-init seed folders and files (700/600, owned by root) and `--fix` closes them; new seeds are written 600 (#105).
- IP forwarding counts as persisted only when the last sysctl.d setting is 1; `ip-forwarding off` removes `90-dcvm.conf` (#84).
- `--network-only --network-name` picks a free subnet, lets libvirt choose the bridge MAC and turns on IP forwarding (#86).
- `dhcp clear --all` releases leases without restarting the network, which cut every VM off; `dhcp renew` cuts DHCP VMs' links for 5 s and reports which got a new lease (#93).
- A static `--ip` gets a DHCP reservation, so dnsmasq never leases it to another VM (#95).
- Lease release passes the lease's client-id to `dhcp_release` (#99).
- `ports setup` and `add` record a forward only once all four rules exist (iptables waits for the xtables lock), and remove a half-made one (#85).
- `ports setup` skips host ports already in use and addresses leased to another VM, like `ports add`; `setup`, `apply` and `clear` take the mappings lock (#85).
- Port-forward cleanup (`setup`, `apply`, `clear`, `uninstall`) removes only rules in dcvm's own shape, on any port, never other FORWARD rules that contain the subnet (#87).
- Custom `SSH_PORT_START`/`HTTP_PORT_START` ranges are cleaned up, and `ports add` uses 79 SSH and 99 HTTP ports from them instead of stopping at 2299/8179 (#87).
- `ports rules` no longer shows the previous rule's port next to a DNAT rule without one; `ports show` says there are none when a user has no forwards (#88).
- `ports test`, `dcvm network` and `doctor` report libvirt's nftables rules that reject forwarded connections (#88).
- `backup delete <vm> <id>` works (it used to open the pick-a-number menu), takes `latest` like restore, and fails when no backup matches or the VM has none.
- `backup restore` takes `--yes` to replace a VM without a terminal; the docs say a restored VM is started whatever its state was.
- `backup delete --all` takes `--yes`.
- `dcvm user remove` fails for someone who isn't a dcvm user instead of saying they were removed.
- `dcvm owner` tells the new owner that the VM still holds only the previous owner's SSH key.
- `create --ip` says why the address is refused (gateway, broadcast, outside the subnet) instead of only "Failed to compute static IP".
- `doctor` says when `/etc/sysctl.conf` turns IP forwarding on but systemd-sysctl doesn't read it at boot.
- `fix-lock` names the right mode (600) when it can't set the disk's permissions.

- Users: a mistyped command or wrong arguments get "unknown command" or a usage line; only commands that exist for admins say "needs a dcvm admin", naming the command only.
- Users: `-k "nginx apache2"` is refused (separate packages with commas) instead of becoming one package `nginxapache2` past the nginx+apache2 check; `-o`/`--os` given twice is refused instead of dropping the ISO.
- Users: a malformed request exits 77 "malformed request" instead of 70, and the protocol version must be a number.
- Users: a refusal the server can't write to the caller's stderr is printed by the client; the client makes `~/.ssh/id_ed25519` only once the socket accepts it.
- Users can run `dcvm backup delete <vm>` (the menu) on their own backups.
- `--ttl` is at most 3650d.
- The audit log shows `--password=***` instead of `--***`.
- `create-iso` for users names "the file you gave" instead of the staged `installer.iso`, says cloud-image options (`-k`, `--enable-root`) do nothing with an ISO, marks `--copy-iso` root-only in its help and asks for a disk size like 20G.

### Security
- `backup import` by a dcvm admin takes only a file opened for reading, since root reopens it by path.

- `port-mappings.txt` and `config/network/` (VM names, addresses, host ports) are readable by root only; `doctor --fix` closes existing ones (#106).
- A user's `backup export` no longer opens their guest-controlled disk with guestfish as root; the package keeps the VM's own `authorized_keys`.
- Imported backups are `700`/`600` like created ones, and every file in a backup folder is `600`.
- `$DATACENTER_BASE/vms` is `711`, so local users can't list VM names; the installer sets it and `doctor --fix` fixes it.

- IP addresses with a leading zero (`--ip 10.10.10.050`, which iptables reads as octal `.40`) are refused everywhere, so a static IP or port forward can no longer reach another VM's address.
- `delete`, the TTL reaper, port forwards and the hourly storage check take a VM's address from host-side records only (its mapping, DHCP lease or static IP), never from the guest agent; `delete` removes the rules of the address in the VM's mapping.
- `delete` takes the port-mappings lock that `ports add` and `remove` take.
- Forward rules accept only port-forwarded (DNATed) traffic, and `RELATED,ESTABLISHED` is added once; run `sudo dcvm network ports apply` once to replace older rules.
- The storage check skips VMs owned by users and pins each VM's SSH host key, not the address's.
- The NFS share is exported with `subtree_check`, so a VM can't reach files outside it; `dcvm doctor` reports older exports and `--fix` rewrites them.
- The installer no longer sources or installs files from the folder it is run
  from unless that is a dcvm checkout no other user can write to; another user
  could plant `utils/common.sh` next to a download in `/tmp` and run code as root.
- Backups keep the VM's VNC/SPICE password (config saved `600`), so a restore
  no longer opens the console without one; exports leave it out.
- The installer and `self-update` fetch every file from one commit;
  `self-update` refuses an older version without `--force`; its staging
  folders get random names.
- `uninstall` deletes only VMs on the dcvm network itself (not `datacenter-net2`),
  refuses to `rm -rf` a `DATACENTER_BASE` without dcvm's layout, and removes its
  `/etc/exports` line.
- The installer validates the directory and network name it writes to
  `/etc/dcvm-install.conf` and makes the file `644`.
- Installer ISOs are attached as raw images; a user's ISO with a qcow2, QED, VMDK, VHDX or VHD header is refused.
- `cloud-init.iso` is created readable by root only, not made private after it is written.
- A downloaded or converted image must be a plain qcow2 without a backing or data file before it becomes a template.
- The official server's published checksum decides over the serving mirror's; curl downloads refuse HTTPS-to-HTTP redirects.
- VNC and SPICE set up by root get a random password too, shown at create (`"display_password"` in JSON) and by `network vnc status`.
- Quotas hold under concurrent creates and restores: the real sizes are checked and recorded under the server's global lock, in-place restores included.
- `dcvm.socket` has no trigger limit, so a connection flood can't stop it for everyone; `doctor --fix` upgrades and restarts it.
- The socket server reads a request within one 15 s deadline, refuses callers outside the dcvm groups before reading, and runs at most 8 requests per user at once.
- Module output goes through the server, so a caller that stops reading can't stall a command holding a VM or host lock; `backup delete` of an old backup no longer takes the lock of a VM now owned by someone else.
- The audit log clips long arguments, logs each request before it runs, and is rotated weekly.
- When libvirt doesn't answer, a create keeps its record and folder instead of freeing a name that may be in use; `--ip` refuses octets with leading zeros or over 255, and `--os-variant` must start with a letter or digit.
- A user's request checks ownership and protection again once it holds the VM's lock, so a VM handed to someone else or protected while it waited is refused (77); an admin's `delete`, `owner`, `protect` and `unprotect` over the socket take the VM's lock too (#96).
- Ctrl-C or a closed connection now reaches an interactive command that reads your terminal (create, restore, admin commands) as SIGINT, then SIGTERM after 30 s, so no root process keeps reading your shell or holding the VM's lock (#98).

## [0.9.10] - 2026-11-23

dcvm for people and agents without root, and Fedora 44. See
[Users and agents](docs/users.md).

**Upgrading:** `sudo dcvm self-update` installs the socket, the groups and the
`--ttl` timer by itself. Existing VMs and backups belong to root; let others in
with `sudo dcvm user add <user> [--admin]` and hand VMs over with
`sudo dcvm owner <vm> <user>`. Nothing changes for root.

### Added

- Users without root: members of the `dcvm` group run `dcvm` from their own
  accounts. A systemd socket starts one root process per request
  (`lib/server/dcvm-server.py`, Python standard library only) that identifies
  the caller from the kernel, checks every argument against what a user may
  do, the VM's owner, protection and quotas, takes a lock on the VM and runs
  the usual scripts with a clean environment. Files cross as file
  descriptors and secrets through a pipe, never as paths or command-line
  arguments. Members of `dcvm-admin` can do everything root can.
- VM owners (`/var/lib/dcvm/vms`) and backup owners: users see and change only
  their own VMs and backups. `dcvm list` and `dcvm status` show an OWNER
  column to root and admins, and `list --json` includes each VM's owner.
- Quotas per user (`/etc/dcvm/limits.conf`; defaults 5 VMs, 8 vCPUs, 16 GB
  memory, 200 GB disk).
- An audit log of every request through the socket
  (`/var/log/dcvm/audit.log`).
- For scripts and agents: `create --wait`, `--json` and `--ttl` (a timer
  deletes the VM afterwards), `list --json`, `info <vm> [--json]`, `whoami`,
  `ssh`, `exec` and `cp` with the caller's own key, `protect`/`unprotect`, and
  `dcvm help agents`. Without a terminal dcvm never asks; `delete` from a
  script by a non-root user needs `--yes`.
- `dcvm user add|remove|list [--admin]` and `dcvm owner <vm> <user>` for admins.
- `network ports add|remove <vm>`: forwards for one VM, without renumbering
  the others.
- VNC set up by a user without root gets a random password, shown only to the
  owner.
- Fedora 44 Cloud as OS 9, from ten mirrors, checked against Fedora's
  `CHECKSUM` file, with dnf package names and services in cloud-init.
- `dcvm doctor` checks that dcvm's files can't be changed by non-root users,
  warns about users also in `libvirt`, `disk` or `docker`, and removes owner
  records of deleted VMs.
- ISO VMs for agents: `create-iso` (and `create -o file.iso`) take
  `--json`, `--wait`, `--ttl` and `-u <login user>`, so an unattended ISO
  (an agent's own image) can be created, reached over SSH and thrown away.
- `--uefi` for ISO and cloud VMs. The installer adds the OVMF firmware.

### Changed

- Restored VMs and disks repaired by `fix-lock` are mode 600 (was 660, readable
  by the `kvm` group on Debian), and their folders 711.
- `self-update --revert` removes the socket before going back to an older
  version.

### Fixed

- `fix-lock` printed "libvirtd not responding" and "VM not found in libvirt
  after cleanup" after a successful run.
- `dcvm <command> --help` shows help for every command and role and never
  runs it. Before, `delete web --help` deleted `web`, `network stop --help`
  stopped the network and users got no help at all.
- Without a terminal, dcvm no longer waits forever on a question; errors go
  to stderr, so `--json` output stays clean.
- Agents can create VMs from an ISO (`create-iso -f` uses defaults) with
  `--ttl`; an ISO libosinfo doesn't recognize installs as a generic OS.
- `create --wait --json` reports `"ready"` and exits 1 if SSH never
  answered. `delete` exits non-zero when the VM survives and clears a record
  left by a create that never finished. `list --json` fails when libvirt
  doesn't answer.
- `ssh`, `exec` and `cp` say when the VM isn't running.
- Users can run `backup delete <vm> <id>` and use ids as `backup list`
  prints them; `--json` and `--verbose` work in any position.
- The `--ttl` reaper no longer races a command on the same VM.
- An ISO VM boots its disk and falls back to the ISO while the disk is
  empty, in a single definition: the installer's reboot lands in the
  installed OS and the VM keeps running. Before, the reboot powered the VM
  off, and restarting it mid-install lost the ISO.
- `delete --all` no longer removes the folder and disk of a VM it refused
  (a protected VM) or failed to delete, and `delete` keeps the disk when
  libvirt won't remove the VM.
- UEFI VMs can be deleted. Deleting a VM no longer lets libvirt remove
  storage, which could have taken a shared ISO with it.
- An option without its value (`dcvm create web -m`) no longer loops
  forever. `create-iso` refuses unknown options; `create -o file.iso`
  refuses options only cloud images use, including `-p`.
- `dcvm fix-lock --all` no longer stops libvirt VMs that aren't dcvm's.
  Declining `dcvm network dhcp renew` no longer renews every lease anyway.
  Restore refuses to replace a protected VM for root and admins too.
- `-k default-mysql-server` on Fedora installs MariaDB.
- A failed `create-iso` removes what it made; ISOs with a comma in their
  path work; ISO VMs get the disk and network devices the detected OS has
  drivers for, so Windows installers see their disk.

### Security

- A user could restore or export another user's backup by its exact id,
  after backing up a VM whose name starts with the other VM's name. Every
  backup path now checks the owner.
- Deleting a VM also removed the port forwards of addresses it prefixed
  (deleting `10.10.10.2` removed those of `.20` to `.29` and `.200` to
  `.254`), for root too.
- A static `--ip` or a port forward to an address another VM holds is
  refused.
- Restoring a backup as a new VM, or answering `create`'s prompts, can no
  longer go over a user's quota.
- The client's claim to run in a terminal is checked against the files it
  passes; `-pSECRET` no longer reaches the audit log; the client no longer
  overwrites an existing SSH private key.
- `dcvm console`, failure summaries and ownership errors no longer show
  other users' VMs.

## [0.9.9.1] - 2026-11-22

Security update. Hosts where other people use VMs, or that restore backups
from elsewhere, should update now.

**Upgrading:** after `sudo dcvm self-update`, run `sudo dcvm doctor --fix`.
It secures the NFS export if there is one and closes VM files and backups
to other local users. If it moved files out of the NFS share, a VM may have
had root on the host.

### Security

- NFS share: root in any VM could leave a setuid-root program in the share
  (`no_root_squash`, mode `1777`) that any local user on the host could run.
  The export now uses `all_squash` to a `dcvm-nfs` account, the share is mode
  `700`, and setuid and device files are moved to
  `$DATACENTER_BASE/quarantine/`.
- Restoring or importing a crafted backup could run commands or write files
  as root:
  - the base record's image name became a file path (`image=../../etc/…`);
  - a path in the VM definition was pasted into `sed` (whose `e` flag runs
    commands);
  - the definition itself was defined almost as is.

  Base records are now validated, and the definition is rebuilt from an
  allowlist (one disk, no host devices, shared folders, `qemu:commandline`,
  security labels or host paths).
- Backup disks must be plain qcow2: a qcow2 external data file, a VMDK
  extent or a `json:` backing could point a VM at a host file or another
  VM's disk. A backing path through `builds/../` is no longer accepted.
- Import archives may not contain links, and their file names cannot become
  VM names like `all` or `--all`, which commands read as "every VM".
- `cloud-init.iso` (password hash, Tailscale key, MySQL password), VM disks
  and backups were readable by every local user. New files are private, and
  `dcvm doctor --fix` closes existing ones.
- Exports no longer include the seed's `user-data`.
- `COLUMNS` or `UI_COLS` could run commands through shell arithmetic.
- `dcvm doctor --fix` removed leftover files with an unquoted `rm`: a file
  name with `*` deleted files in the working directory, such as `/bin`.
- `fix-lock` killed every QEMU process whose command line contained the VM
  name (`web` also matched `web-prod`) and deleted matching lock files in
  `/tmp`, `/var/tmp`, `/dev/shm` and `/var/lock`. It now uses libvirt's
  pidfile and that VM's own lock files.
- Port forwarding and the installer wrote fixed file names in `/tmp`, which
  another local user could replace with a symlink.
- VM addresses for port forwards and SSH came from the guest agent first,
  which a guest can make claim the gateway or another VM. Host-side DHCP
  leases (by MAC) and static records come first now, and only valid host
  addresses in the subnet are accepted.

### Changed

- `self-update` downloads into a staging folder and installs in one swap only
  when every file arrived, includes non-shell files, sets owner and modes
  itself, and runs the new version's `post-update.sh`; `--revert` swaps the
  saved version back in whole.
- VM names cannot start with a hyphen or be `all`, `latest` or `help`.
- The NFS line in new VMs' `/etc/fstab` has `nofail`, so a VM doesn't wait
  for the share at boot.
- `dcvm doctor` no longer suggests "updating" to an older release.

## [0.9.9] - 2026-11-21

Base images that can no longer be replaced under a VM, and `dcvm doctor`.
See [Base images](docs/base-images.md) and [dcvm doctor](docs/doctor.md).

**Upgrading:** VMs and backups made before this version refer to their
template by name and do not record their base build. Run `dcvm doctor` once:
it shows which VMs it can pin to their build and does so with `--fix` (a
running VM is pinned at its next start through dcvm). Until those disks and
backups are gone, dcvm deletes no base build.

### Added

- Immutable base builds: every downloaded cloud image is kept as
  `storage/templates/builds/<image>-<sha256:12>.<ext>` (a hardlink, no extra
  space) with its SHA-256 and SHA-512, and VM disks refer to that file instead
  of `templates/<image>`. An old build is deleted automatically once no VM,
  backup or template uses it.
- `dcvm template download -f` and `-a -f` move VMs onto the new build by
  themselves: stopped VMs at once, running ones the next time dcvm stops,
  restarts or backs them up (`--restart`: now, after asking). Moving uses
  qemu-img's safe rebase on a copy of the disk, so what the VM sees does not
  change and an interruption cannot damage the disk.
- Backups record the build their disk is on. Restore and import check for
  that build first: on the host, else they fetch exactly that build from the
  image's archive by checksum, and download a current build only when no
  template of the image exists; the restored VM then moves onto the current
  build. Backups from before this version are matched to a build with a
  read-only file system check. `--base <file>` names the build directly.
- `dcvm backup export --full` flattens the disk into one standalone file;
  the default stays thin and now includes the base record.
- `dcvm doctor [--fix] [--quiet]` checks the host (KVM, libvirt, missing
  tools with their install command, old `alias dcvm=` lines, a newer dcvm),
  the network (state, IP forwarding at boot, port forward rules missing after
  a reboot, stale leases), VMs (base build, stuck at boot without an address,
  autostart, locked disks), backups (base records, missing builds, VMs
  without a recent backup) and storage (free space for a backup, orphan VM
  folders, leftovers, corrupt templates). `--fix` repairs what is safe, for
  example restoring port forward rules, persisting IP forwarding, removing old
  aliases, saving an old base a running VM still holds open and moving VMs to
  the current build; `--quiet` prints only problems and fixes.
- dcvm runs `dcvm doctor` by itself: after `self-update` (new tools,
  services, VMs to pin), at boot through the new `dcvm-boot.service` (with
  `--fix` for the network, so port forward rules come back after a reboot),
  when `start`, `restart`, restore or `create` fail (the reason and the fix
  for that VM), as one line in `dcvm status` when a fast check finds
  problems, and hourly after the storage check (logged to the journal).
  `dcvm doctor` gained `--only <areas>`, `--vm <name>`, `--fast` and
  `--summary`.
- A backup checks the free space before it shuts the VM down, so a backup
  that cannot fit leaves the VM running.
- New VMs install pending updates on first boot (`package_upgrade`); Debian
  VMs get unattended-upgrades.
- Fedora hosts: the installer installs the packages with `dnf`, and
  `dcvm doctor` names Fedora's packages for missing tools.

### Fixed

- `dcvm template download --force` deleted the image before downloading the
  new one, so VMs and backups built on it broke at their next boot (the VM
  saw a mix of two file systems and hung), and a failed download left no
  image at all. The old build is now kept and the file is only replaced when
  the download succeeds.
- Restore downloaded the newest image when a backup's base was missing,
  which restored the disk onto a different build. It now restores only onto
  the exact build, and resolves it before touching an existing VM.
- IP forwarding was persisted in `/etc/sysctl.conf`, which Debian 13 no
  longer reads at boot. The installer and `dcvm network ip-forwarding on`
  now write `/etc/sysctl.d/90-dcvm.conf`.
- `dcvm storage` (and the hourly check) only checked the first running VM:
  `ssh` read the rest of the VM list from the loop's input.
- Backup forced a VM off 60 seconds after asking it to shut down, even while
  it was still booting. It now lets a VM that started less than 90 seconds
  ago finish booting, and on a terminal asks before forcing it off.
- The installer stopped at the packages step with `ID_LIKE: unbound variable`
  on distributions whose `/etc/os-release` has no `ID_LIKE` line, such as
  Fedora. Distribution detection is now one shared function for the
  installer and `dcvm doctor`.
- The installer stopped without a message after the packages step on Fedora
  and Arch: it looked for apt's `newly installed` line, and the failed match
  ended the script. It now reads the apt, dnf or pacman summary of this run.
- Port forwards did not reach VMs from other machines where libvirt uses its
  nftables firewall backend (the default on Fedora and Arch): libvirt rejects
  forwarded connections in its own table, which iptables rules cannot
  override. The installer sets `firewall_backend = "iptables"` in
  `/etc/libvirt/network.conf` and reapplies saved port forwards.
- With firewalld running, VMs could not mount the NFS share: libvirt's zone
  rejects NFS. The installer allows `nfs`, `rpc-bind` and `mountd` in the
  zone of dcvm's bridge.
- The NFS server was started but not enabled, so on Fedora it was off after a
  host reboot and every VM waited 90 seconds for `/mnt/shared` at boot.

## [0.9.8] - 2026-11-20

Security and correctness fixes found while rewriting the documentation.

**Upgrading:** install `aria2` once (`sudo apt install aria2`, or
`sudo pacman -S aria2`) for faster image downloads; self-update does not
install packages. `dcvm self-update` does not touch `/etc/exports`. If you
enabled the NFS share on a host installed before 0.9.8, it is exported to
every host (`*`); re-run the installer and answer `y` to the NFS question to
limit it to the dcvm subnet and make it writable for VM users.

### Added

- `dcvm create --disable-root` keeps root login off (`PermitRootLogin no`,
  root password locked), also in force mode, which otherwise turns root login
  on. It can't be combined with `-u root`, `--enable-root` or `-r`.
- Cloud image downloads are checked against the checksum their publisher
  lists next to them (`SHA256SUMS`, `SHA512SUMS` or `<file>.SHA256`), on the
  mirror used or on another mirror serving the same file name. A download
  that matches no published checksum is discarded and the next mirror is
  tried; if no mirror publishes one, the file is kept with a warning. Only
  the size was checked before.
- Image downloads use aria2c, which the installer now installs, fetching
  each image from the four fastest mirrors at once. aria2c support existed
  but never ran: the installer didn't install it. Without aria2, downloads
  use curl, one mirror at a time, as before.
- New cloud image mirrors in Europe, Asia and the Americas (GWDG,
  ftp.acc.umu.se, Yandex, NJU, CERNET and more), so the speed test picks a
  nearby one wherever dcvm runs. aria2c only combines mirrors that serve the
  same file as the fastest one (same name and size).

### Security

- The NFS share is exported to the dcvm subnet only, not to `*` (any host
  that could reach the NFS port could mount it read-write as root). Re-running
  the installer replaces the old export line.

### Changed

- New output for the long screens: `dcvm create`, `delete`, `backup create`
  and `restore`, `network ports setup/show/test`, `list`, `status`,
  `start/stop/restart` and the installer print a title, one aligned line per
  step (`✓`, `!`, `✗`), a spinner with elapsed time for slow steps, and a
  result line or box with next steps. `dcvm list` and `status` show a table
  of dcvm VMs and only count other libvirt VMs. The installer runs the
  package manager behind a spinner and logs its output. Details from the
  underlying tools are hidden on success and shown on failure;
  `DCVM_VERBOSE=1` shows everything. Colour is off when the output is not a
  terminal, with `NO_COLOR` or `TERM=dumb`, and symbols fall back to ASCII
  outside UTF-8 locales.
- The same design on every other screen: `dcvm network` (one overview of the
  network, DHCP leases, static IPs and port forwards with their checks) and
  its `status`, `leases`, `bridge`, `config`, `ip-forwarding` and `vnc`
  commands; `network ports rules/apply/clear`; `network dhcp`; `backup list`,
  `delete`, `export`, `import` and `ssh-setup`; `template`; `fix-lock` (one
  line per phase instead of `[N/9]` headers); `self-update`; `uninstall`;
  `storage`; `delete --all`; `start/stop/restart` without a VM name;
  `console` without a VM name; the interactive `dcvm create` wizard and
  `create-iso`. Help texts are reorganized and coloured on a terminal.
  `backup list` is one table for all VMs (VM state, ID, time taken, age,
  size, notes) with the total size. Image downloads (`dcvm template
  download`, `dcvm create` when the image is missing, backup restore and
  the installer) show the image with the chosen mirror, the downloader and
  a progress bar with size, speed and time left underneath, then collapse
  into one summary line.
- `dcvm self-update` keeps the version it replaced in `/var/lib/dcvm/backups`
  (the last 3), so `--revert` can undo an update that installed fine but
  broke something ([#55](https://github.com/metharda/dcvm/issues/55)). It
  deleted the copy after every successful update.
- `dcvm console <vm>` attaches to the VM's serial console, as `dcvm help`
  says. Without a name it still prints access hints, but no longer the
  incorrect `Default login: admin / admin123` line.
- `dcvm storage` / `storage-cleanup` (and the hourly timer) connect to each
  running dcvm VM's IP over SSH with the host's key and print its disk usage.
  They used the host address from `DATACENTER_IP`, which the installer never
  set, so every check failed silently; they also no longer wait 30 seconds or
  prompt for a password, run the cleanup with `sudo`, and archive to
  `/mnt/shared` only when the NFS share is mounted.
- The installer's slow steps use the same live block as downloads: a
  spinner with the step's latest output line underneath (Packages: a bar
  over downloading, unpacking and setting up), collapsing into the step's
  line when done; a failed step lists the tool's error lines under it. Every
  `ui_run` spinner (backups, exports, template checks) shows the latest
  output line the same way.

### Fixed

- `dcvm delete` printed `/etc/iptables/rules.v4: No such file or directory`
  on hosts without iptables-persistent. Rules are saved there only when
  `/etc/iptables` exists ([#54](https://github.com/metharda/dcvm/issues/54)).
- Long VM names pushed the columns of `backup list` and the `Next steps`
  lines together; both size their columns to the content now
  ([#56](https://github.com/metharda/dcvm/issues/56)).
- Tables dropped empty cells, so `dcvm list` showed a stopped VM's vCPU count
  under IP.
- `dcvm console` (without a VM name), `dcvm network config` and `dhcp renew`
  used `DATACENTER_IP` from the config for the host address, which the
  installer never sets, and printed an empty address. They detect it now,
  like `network ports setup`.
- `dcvm network bridge` always reported dnsmasq as not running.
- Most fallback mirrors were dead (404 or unreachable): Debian had 2 working
  of 5, Ubuntu 22.04 and 20.04 one each, Kali's second entry served 404.
  They are removed. Ubuntu 24.04 no longer mixes the daily `noble/current`
  build with the release build.
- The Kali image URL pointed to `cloud-images/current/` with the version in
  the file name, so it broke at every Kali release; it uses the release
  folder (`cloud-images/kali-2026.3/`) now. The second Kali URL
  (cdimage.kali.org) never worked: only kali.download has the cloud images.
- The installer started every stopped libvirt VM on the host, not only dcvm
  VMs, and stopped with an error right after starting the first one
  (`((n++))` at 0 fails under `set -e`). It now starts only VMs on the dcvm
  network and finishes.
- The installer always reported `NFS server is not installed` on hosts with
  many systemd units: `systemctl list-unit-files | grep -q` failed under
  `pipefail` when grep exited early.
- The NFS share folder was `root:root 755`, so only root in a guest could
  write to `/mnt/shared`. The installer now sets mode `1777` (writable for
  every VM user, sticky like `/tmp`).
- Guests mounted the NFS share from `10.10.10.1` and `dcvm delete --all`
  matched `10.10.10.` regardless of `NETWORK_SUBNET`; both use the configured
  subnet now, as does the installer's summary.

- The installer's network summary printed a stray `0` line under
  `NAT rules active`, and `dcvm network vnc enable|disable` printed
  `integer expression expected` from its "is the VM running" check when the
  VM was stopped. `$(... | grep -c pattern || echo 0)` captured the count
  twice (`grep -c` already prints `0` when nothing matches); these now use
  `|| true`, as does `dcvm self-update`'s file count. The test suite now fails
  on the pattern.
- `dcvm backup restore <vm>` (in place) gave the VM new MAC addresses, so a
  DHCP VM came back with a new IP and its saved port forwards pointed at the
  old one. Only a restore under a new name changes MACs now.
- Restore removed versioned q35 machine types such as `pc-q35-8.2` or
  `pc-q35-noble`, so libvirt fell back to i440fx and rejected the VM's PCIe
  controllers; every restore of a dcvm VM needed two failed `virsh define`
  attempts and printed PCI controller warnings. Restore now uses plain `q35`,
  which also works on a host with a different QEMU version.
- The installer failed on Ubuntu 26.04 with `Package 'qemu-kvm' has no
  installation candidate`: `qemu-kvm` became a virtual package there with two
  providers. It installs `qemu-system-x86` and `qemu-utils` directly, which
  works on every supported Debian and Ubuntu release, and uses `apt-get`
  instead of `apt` (no "unstable CLI" warning).
- Run through `curl … | bash` on a terminal narrower than 80 columns, the
  installer left a copy of a step's spinner line behind on every redraw
  (`Packages 14s`, `Packages 19s`, …): `tput` reported 80 columns there, so
  long output lines wrapped and the live block miscounted its height. The
  width now comes from the terminal itself, the block counts wrapped rows,
  and backslashes in tool output are printed as they are.
- On a host with an `alias dcvm=…/scripts/vm-manager.sh` line left in a shell
  startup file by an install before 0.9, every `dcvm` command failed with
  `no such file or directory: /srv/datacenter/scripts/vm-manager.sh`: the
  alias shadows `/usr/local/bin/dcvm`. The installer now removes such lines
  for root and the user who ran `sudo` (keeping a `.bak` copy), as the
  uninstaller already did.

## [0.9.7] - 2026-11-16

Small fixes for VM deletion, guest setup and DHCP lease cleanup.

### Changed

- The Kali Linux cloud image is now 2026.3; the 2025.4 image is no longer
  available (#45).
- The VM's `cloud-init` folder, which holds the user-data, is created with
  mode 700 (#45).

### Fixed

- `dcvm delete` destroys and undefines the VM's own libvirt storage pool, so
  no pool is left pointing at a removed folder. A missing pool is skipped, and
  other pools, including the templates folder, are never touched (#48).
- On Arch Linux, `-k docker.io` installs the `docker` package (#45).
- DHCP lease cleanup returns an error, and releases nothing, when it cannot
  write the lease status file back; it used to report success (#42).
- DHCP lease lines are matched only when their MAC address column holds a
  MAC address (#42).

## [0.9.6] - 2026-11-03

Bug fixes for VM passwords, DHCP lease matching and Arch Linux VMs.

**Upgrading:** `dcvm self-update` updates the dcvm files only and does not
install packages. On a host installed before 0.9.6, install `jq` and
`dnsmasq-utils` (Debian, Ubuntu, Kali) or `jq` (Arch Linux, whose `dnsmasq`
already ships `dhcp_release`); see
[Updating DCVM](docs/installation.md#updating-dcvm). Without them,
`dcvm network dhcp clear` (other than `--all`) fails with an error that names
the package to install, and `dcvm delete` still deletes the VM but prints that
error and leaves the VM's lease listed until it expires.

### Changed

- `-k mysql-server` installs MariaDB (service `mariadb`) on Debian 11/12/13,
  Kali and Arch Linux, which have no `mysql-server` package; only Ubuntu keeps
  MySQL. `-k default-mysql-server` also runs the database setup: it
  installs as named on Debian, Kali (MariaDB) and Ubuntu (MySQL), and as
  `mariadb` on Arch Linux. Other names containing `mysql` no longer trigger
  the setup (#36).
- With MariaDB (Debian, Kali, Arch Linux), the database root user keeps its
  passwordless login from the system root account (`sudo mariadb`) and also
  gets the VM password (#36).
- Passwords must not contain line breaks (`\n`, `\r`, U+0085 and the Unicode
  line and paragraph separators U+2028, U+2029). The length limit is still
  128 characters; its error now says "at most 128 characters" (#36).
- `dhcp clear <vm|mac>` and `dhcp clear --stale` no longer restart the
  network; only `dhcp clear --all` does. With no matching lease, `clear`
  says so and changes nothing (#37).
- `dhcp clear <vm|mac>`, `dhcp clear --stale` and `delete` release the
  cleared lease in the running dnsmasq with `dhcp_release` and remove it from
  libvirt's status file, so the address can be handed out again right away.
  Without `dhcp_release` or `jq`, `dhcp clear` fails with an error that names
  the package to install, and changes nothing. It also fails, instead of
  reporting success, when the status file cannot be read, the lock times out
  or `dhcp_release` itself fails (#37).
- `dhcp clear <vm>` keeps a static DHCP reservation for the VM's MAC;
  `delete` removes the deleted VM's reservation (#37).
- `delete` no longer stops or removes host systemd units whose name contains
  the VM name; dcvm does not create per-VM units.
- The installer also installs `jq` and `dhcp_release` (`dnsmasq-utils` on
  Debian/Ubuntu; Arch already gets it with `dnsmasq`), which lease cleanup
  uses (#37).

### Fixed

- Passwords containing ` #`, quotes, `\`, `$`, backticks or `: ` now work: the
  user, root and MySQL passwords are set to exactly the value entered (#36).
- MySQL setup no longer leaves `$VM_USERNAME`/`$VM_PASSWORD` unexpanded; with
  username `root` only the root password is set (#36).
- `-k docker` adds the VM user to the `docker` group (the name was not
  expanded) (#36).
- `dcvm network dhcp clear <vm>`, `delete` and the IP lookup match the whole
  hostname (any case), so `vm1` no longer hits `vm10` or `vm1-copy`, and a
  name such as `254` or `ipv4` no longer clears other leases (#37).
- Clearing a lease removes whole entries from the libvirt status file instead
  of single lines, which left invalid JSON (#37).
- `delete` without `jq`, or with a status file `jq` cannot parse, leaves the
  status file unchanged instead of emptying it, which dropped every VM's
  lease (#37).
- Arch Linux VMs get Arch package names (`openssh`, `nfs-utils`), the `sshd`
  unit, the Arch sftp-server path and Arch nginx/Apache paths (#38).
- A password changed inside the VM (`passwd`) now survives a reboot: the user
  and root passwords are set once at first boot, as SHA-512 hashes, instead of
  by a `bootcmd` that reset them on every boot (#36).
- nginx, Apache and Docker setup runs only for `-k nginx`, `-k apache2` (also
  `-k apache` on Arch Linux) and `-k docker`/`docker.io`; packages such as
  `nginx-extras`, `libapache2-mod-php` and `python3-docker` install as typed
  without it (#38).
- `dhcp clear` (all forms) and `delete` no longer send SIGHUP to dnsmasq,
  which never found libvirt's dnsmasq and does not drop leases, and no longer
  edit a `.leases` file, which libvirt does not use (#37).

### Security

- The root password is no longer written to user-data in plain text, and the
  user and root passwords are no longer part of a `bootcmd` shell command.
  With `-k mysql-server` or `-k default-mysql-server`, user-data still holds
  the VM password, base64-encoded, in the database setup file that the VM
  deletes after use (#36).

## [0.9.5] - 2026-11-03

README pitch and the dcvm name in the docs and the CLI.

### Changed

- README opens with a one-line pitch for students, homelab users, CTF and
  security practice, and anyone who wants ready Linux VMs on one machine, and
  the intro no longer describes a "virtual datacenter environment".
- README has a "Why dcvm?" section comparing dcvm with Multipass, Vagrant +
  vagrant-libvirt, virt-install and quickemu, with links to their docs.
- README shows badges for the test workflow, the Apache-2.0 license and the
  version. The version badge is static and is bumped by hand (see
  `CONTRIBUTING.md`).
- README install section has a "Review before you run" note: download the
  installer, read it, then run it.
- The docs call the project "dcvm, a VM manager" instead of "Datacenter
  Virtual Machine Manager". Config, path and network names such as
  `DATACENTER_BASE`, `/srv/datacenter` and `datacenter-net` are unchanged.
- CLI messages, help text and the systemd unit `Description=` lines say
  "dcvm" instead of "datacenter" or "DCVM", including the installer,
  uninstaller and `dcvm self-update` output, and `dcvm --version` prints
  "dcvm - a VM manager". Function, variable, unit, log and path names are
  unchanged.

### Fixed

- `docs/examples/basic-vm-creation.md` links to `docs/backups.md` instead of
  the old, missing `docs/backup-restore.md`.
- In `dcvm network help`, the fallback network name on the
  `start|stop|restart` line is `datacenter-net`, the default in
  `lib/utils/common.sh`, instead of `datacenter`. The line still shows the
  configured network name, so the printed help does not change.

## [0.9.4] - 2026-10-08

Post-merge documentation follow-up to 0.9.3.

### Changed

- `docs/usage.md` lists the `<vm>-dd.mm.yyyy[-N]` backup ID from `backup list`
  as a restore date.

## [0.9.3] - 2026-10-08

Bug fixes for VM creation, backup restore/import, DHCP and port checks.

### Added

- `dcvm backup restore <vm> [backup_date [new_vm_name]]` restores a backup as a
  new VM, leaving the original VM as is; use `latest` (or `''`) as the date
  for the latest backup (#28). Restore also accepts the backup IDs that
  `backup list` prints (`<vm>-dd.mm.yyyy[-N]`) and the bare day selector
  (`dd.mm.yyyy[-N]`).
- A copy restored or imported under a new name gets a new machine-id and new
  SSH host keys (regenerated on first boot) along with the new hostname when
  `virt-customize` is available, and the source VM's NVRAM path is dropped
  from its XML. If the source VM has a static IP recorded on this host, the
  copy is not started or set to autostart, and a warning says it keeps that
  IP.

### Changed

- `docs/CODE-ORGANIZATION.md` lists `trim_whitespace` and
  `validate_vm_name_list` and states the real `validate_vm_name` rule.
- README project tree shows `dcvm` as the CLI entry point inside the
  repository root.
- `root` is now accepted as a VM username (0.9.1 reserved it): cloud-init
  configures the existing root account (password, SSH key, `/root`, root SSH
  login) instead of creating a user, and `dcvm create` warns that root login
  is being configured. With `-k mysql-server`, the MySQL `CREATE USER` and
  `GRANT` steps are skipped for root (#29).

### Fixed

- `dcvm create ''` (or options with no VM name) now exits non-zero with
  "VM name required"; `dcvm create` with no arguments or `--help` still shows
  usage.
- `-k` packages are installed one by one, so one unavailable name no longer
  stops every package (including the base packages) from installing;
  invalid package names are rejected before anything is created (#30).
- Backup import (and restore under a new name) sets the guest hostname and
  its `/etc/hosts` entries to the new VM name when `virt-customize` is
  available. SSH key setup looks up the VM IP every 2s for up to 120s (the
  last lookup can end a few seconds later) instead of continuing with "N/A"
  (#27).
- `dcvm backup import <package> <new_vm_name>` rejects an invalid new name
  before anything is copied.
- Port connectivity checks (`dcvm network ports test`, `dcvm network show`)
  check the DNAT and FORWARD rules that `dcvm network ports setup` adds and
  the VM port, instead of probing `127.0.0.1`, which reported working forwards
  as failed (refs #31).
- `dcvm network dhcp cleanup` runs the stale-lease cleanup (same as
  `dhcp clear --stale`). After #26 it printed "Unknown command" even though
  help advertised it.
- Top-level `dcvm help`, shell completion and internal callers use the current
  `dhcp` subcommands (`clear`, `clear --all`) instead of `clear-all`,
  `clear-vm` and `clear-mac`, which #26 removed.
- `dcvm delete` no longer restarts the network: it removes the VM's lease
  entries from dnsmasq's lease and status files and reloads dnsmasq. If a
  lease is still listed afterwards, it prints "They expire on their own; to
  remove stale leases now: dcvm network dhcp cleanup (restarts <network> if
  it removes any)".

## [0.9.2] - 2026-10-06

Docs, CI reliability, and related fixes. Ships via self-update when the
installed version differs from main.

### Added

- `CHANGELOG.md` covering 0.5.2 through 0.9.2, reconstructed from git history.
- Contributor guidance in `CONTRIBUTING.md` for CI rules, the repository test
  suite, and testing a clone when DCVM is already installed.
- Pull-request formatting check: `shfmt -i 2 -d` (check-only; no rewrite or
  automatic commit on the PR branch).

### Changed

- README SSH access example uses the recorded cloud-init username (and port /
  host placeholders) instead of a hard-coded `admin@host-ip`.
- `docs/CODE-ORGANIZATION.md` documents `get_vm_username` alongside the other
  VM getters and on the `export -f` line.
- Lint CI now runs `shellcheck -S error` on each shell file (plus `bash -n`),
  fixing the `xargs -I{}` collapse that previously meant lint checked nothing.
- Six lib scripts reformatted with `shfmt -i 2` so local and CI formatting
  agree (these files ship via self-update).
- `docs/project-structure.md` tree regenerated from the tracked files
  (removed nonexistent `bin/`, `config/`, `templates/` and `tests/`); README
  port mapping corrected to start at 2221/8081, with `dcvm network ports show`.
- Lint workflow runs with read-only `contents` permission and builds its file
  list inside the lint step (`git ls-files -z`), so file names can't inject
  shell.

### Removed

- Approval-triggered format workflow that auto-committed `shfmt` results
  from the GitHub Actions account. On approval it pushed to a `<pr>/merge`
  ref instead of the PR branch.

### Fixed

- `dcvm create` now validates every VM name before creating anything: 3-64
  characters, letters, numbers, `_` and `-` only. Names with quotes or other
  unsafe characters (which produced broken cloud-init) and short names like
  `db` are now rejected.
- nginx/apache2 welcome page (`/var/www/html/index.html`) now shows the VM
  name and username instead of blanks; the heredoc was quoted, so the
  variables were never expanded.
- Cloud-init `runcmd` nginx/apache index commands are now single-quoted so
  the `User: ` in them no longer turns the item into a YAML mapping.
- Test suite: the `--full` VM lifecycle test creates its VM with `-o 5`
  (Ubuntu 22.04, the image it originally targeted) instead of `-o 3`, which
  became Debian 11 after the 0.9.0 OS menu renumber. CI does not run this
  test; it needs `--full`, root and a downloaded template.

## [0.9.1] - 2026-10-06

Self-update delivers these when the installed version differs from main.
0.9.1 is what ships Tailscale (and the related fixes) to 0.9.0 installs.
PR #32 (73624ac, a83dc88).

### Added

- Tailscale integration for VM creation (9191006, be08fb8, 95a4b6a):
  - `-k tailscale` installs Tailscale inside the VM via cloud-init.
  - `--tailscale-authkey <key>` auto-joins the VM to your tailnet when used
    with `-f` / `--force` (and installs Tailscale even if it is not listed in
    `-k`). Without `-f`, interactive mode prompts for an auth key instead.
  - Arch Linux guests install Tailscale with `pacman` (with retries);
    Debian/Ubuntu/Kali guests use the official install script, retried to
    survive apt lock contention during first boot.
  - Documented in `docs/usage.md` ("Create a VM with Tailscale VPN").

### Changed

- `validate_username` now rejects reserved names (`root`, `admin`,
  `administrator`, `sysadmin`, `user`, `guest`) for the VM user (9191006).
- Uninstall documentation now warns that `dcvm uninstall` deletes every
  dcvm VM (and its storage), removes `DATACENTER_BASE` (including
  backups), and cleans up network, logs, aliases, and completions (73624ac).

### Fixed

- Arch Linux VM networking: cloud-init network config for Arch guests now
  targets `enp1s0` (DHCP with `dhcp-identifier: mac`, or static IP with
  gateway/nameservers) instead of the generic `id0` entry used for other
  distros, fixing Arch VMs coming up without working networking (db5c65a).
- `self-update`: use `((++updated_count))` instead of `((updated_count++))`
  so the first increment no longer returns a non-zero status under
  `set -e` (db5c65a).
- Cloud-init `runcmd`: the `echo "User: ..." >> /var/log/cloud-init-final.log`
  line is now single-quoted so the `: ` inside it no longer breaks YAML
  parsing of user-data (95a4b6a).
- `get_vm_username <vm>` reads the login name from the VM's cloud-init
  user-data (users list name, then `VM_USERNAME=`), falling back to `admin`
  only when nothing is recorded; used for SSH hints, DHCP renew, and storage
  checks (a83dc88).

## [0.9.0] - 2026-01-05

PR #26 (109eb9c).

### Added

- New guest OS options: Debian 13, Ubuntu 24.04 and Kali Linux.
- `dcvm template <cmd>` (alias `dcvm mirror`) for template/mirror management
  (`list`, `download`, `check`), routed to `lib/utils/mirror-manager.sh`.

### Changed

- **Breaking:** OS menu renumbered (`-o 1` is now Debian 13; `-o 3` is Debian
  11). Default OS changed from Ubuntu 22.04 to Ubuntu 24.04 (`DEFAULT_OS=4`).
- **Breaking:** Default username is now per-OS via `default_username()` (for
  example `ubuntu`, `debian`, `archlinux`, `kali`), not a single shared
  default. Docs updates alone did not introduce this; create-time behavior
  changed.
- **Breaking:** Kali and Debian 13 require VNC (`OS_REQUIRES_VNC`). Kali disk
  size must be at least 30G (`MIN_DISK_SIZE_GB["kali"]=30`).
- `create-iso` was dropped from the main help output but is still routed to
  `lib/core/custom-iso.sh`.
- `self-update` improvements (`lib/installation/self-update.sh`).
- DHCP handling reworked (`lib/network/dhcp.sh`) and mirror manager expanded.
- Test suite (`lib/utils/test-suite.sh`) substantially expanded.
- Help output re-aligned; docs updated for default SSH usernames, VNC,
  backups and networking; `docs/backup-restore.md` renamed to `docs/backups.md`.

## [0.8.0] - 2025-12-25

PR #24 (d9336b1).

### Added

- `dcvm network vnc <enable|disable|status> <vm>` to toggle VNC graphics on
  a VM and free VNC ports after ISO installation (also listed in the main
  help output).
- Custom ISO: auto-detect and copy ISOs from restricted directories
  (`/root`, `/home`); VNC binds to `127.0.0.1` (use an SSH tunnel for remote
  access); early ISO detection with `-o file.iso`.

### Changed

- `format.yaml` workflow now runs `shfmt` when a PR review is approved
  (or on manual dispatch) instead of after all checks pass.

### Fixed

- DHCP lease corruption when deleting VMs (JSON now edited with `jq`
  instead of `sed`).
- Port forwarding variables lost in a `while read` subshell (now uses
  process substitution).
- Stdout pollution in `get_vm_ip_advanced()` (status messages go to stderr).
- `FORCE_MODE` passed incorrectly to `custom-iso.sh` (the string `"false"`
  was treated as true).

## [0.7.2] - 2025-12-19

PR #20 (25ef022), PR #21 (658ee60).

### Changed

- Lint and test workflows no longer run on pushes to `main`, only on PRs (#20).
- Installer output uses `print_status_log` consistently.

### Fixed

- Installer: `install_by_fetch` handles the `dcvm` binary explicitly after
  its move from `bin/dcvm` to the repository root, logging success/failure.

## [0.7.1] - 2025-12-18

PR #13 (12cdf24), PR #15 (c001e8b), PR #17 (e40e630), PR #19 (fde93c6).

Version jumped from 0.5.2 to 0.7.1 (no 0.6.x releases).

### Added

- Improved installer (`lib/installation/install-dcvm.sh`) (#13, 12cdf24).
- Full Arch Linux guest support and Arch cloud-init fixes (#15, c001e8b).
- `dcvm self-update` with version checks and backup/rollback (#17, e40e630).
- `dcvm create-iso` (`lib/core/custom-iso.sh`) for VMs from custom installer
  ISOs, replacing `create-from-iso.sh` (#17).
- Mirror manager (`lib/utils/mirror-manager.sh`) with mirror speed tests and
  fallbacks for Debian, Ubuntu and Arch Linux images (#17).
- Static IP option and interactive prompts for memory, CPUs and disk size (#17).
- CI workflows: version-bump enforcement (`version-bump.yaml`), quick test
  matrix (`test.yaml`), lint (`bash -n` + `shellcheck`) and `shfmt` format.
- `lib/utils/test-suite.sh` repository test suite.

### Changed

- License changed to Apache License 2.0.
- All shell scripts reformatted with `shfmt -i 2`.
- `dcvm` entry point moved from `bin/dcvm` to the repository root (#17).
- Unified logging format; `vm_exists` replaced by `check_vm_exists`;
  `fix-lock` argument handling and verbosity improved (#17).
- IP validation checks the address is inside the configured subnet (#17).

## [0.5.2] - 2025-11-18

Version `0.5.2` first appeared in `bin/dcvm` in de6400d (#12) on 2025-11-18.
Later commits (#13, #15, #17) kept the same version string, but they landed
after the `v0.5.2` tag, so they are listed under 0.7.1.

### Added

- Modular `bin/` + `lib/` layout and project documentation (#12, de6400d).

[Unreleased]: https://github.com/metharda/dcvm/compare/v1.0.1...HEAD
[1.0.1]: https://github.com/metharda/dcvm/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/metharda/dcvm/compare/v0.9.13...v1.0.0
[0.9.13]: https://github.com/metharda/dcvm/compare/v0.9.12...v0.9.13
[0.9.12]: https://github.com/metharda/dcvm/compare/v0.9.11...v0.9.12
[0.9.11]: https://github.com/metharda/dcvm/compare/v0.9.10...v0.9.11
[0.9.10]: https://github.com/metharda/dcvm/compare/v0.9.9...v0.9.10
[0.9.9.1]: https://github.com/metharda/dcvm/pull/64
[0.9.9]: https://github.com/metharda/dcvm/compare/v0.9.8...v0.9.9
[0.9.8]: https://github.com/metharda/dcvm/compare/v0.9.7...v0.9.8
[0.9.7]: https://github.com/metharda/dcvm/compare/v0.9.6...v0.9.7
[0.9.6]: https://github.com/metharda/dcvm/compare/v0.9.5...v0.9.6
[0.9.5]: https://github.com/metharda/dcvm/compare/v0.9.4...v0.9.5
[0.9.4]: https://github.com/metharda/dcvm/compare/v0.9.3...v0.9.4
[0.9.3]: https://github.com/metharda/dcvm/compare/v0.9.2...v0.9.3
[0.9.2]: https://github.com/metharda/dcvm/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/metharda/dcvm/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/metharda/dcvm/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/metharda/dcvm/compare/v0.7.2...v0.8.0
[0.7.2]: https://github.com/metharda/dcvm/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/metharda/dcvm/compare/v0.5.2...v0.7.1
[0.5.2]: https://github.com/metharda/dcvm/releases/tag/v0.5.2
