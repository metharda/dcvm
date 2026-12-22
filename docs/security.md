# Security

dcvm is built for labs: a student's or homelab machine, a CTF practice box, a
place to try things. It makes VMs easy to reach and log in to. This page lists
what it protects, what it deliberately leaves open, and how to tighten a host
that is reachable from untrusted networks.

- [Threat model](#threat-model)
- [Credentials](#credentials)
- [Guest defaults](#guest-defaults)
- [Network exposure](#network-exposure)
- [Isolation between VMs](#isolation-between-vms)
- [Images, installer and updates](#images-installer-and-updates)
- [Backups and exports](#backups-and-exports)
- [Hardening checklist](#hardening-checklist)

See also: [Architecture](architecture.md) · [Operations](operations.md)

## Threat model

| In scope | Out of scope |
| :------- | :----------- |
| Keeping VM passwords out of plain-text files, logs and the terminal | Local root on the host: root (and `dcvm-admin`) can read every VM disk |
| Keeping VMs off the LAN unless you forward a port | Isolating a user's own VMs from each other: they share a network on purpose |
| Not leaking SSH access when a backup is exported to another host | Attacks from inside a guest against QEMU/KVM (libvirt's own sandboxing applies) |
| Making the installer reviewable before it runs | Guests reaching services on the host itself or the host's LAN (only the host firewall limits that), unless `limits.conf` sets `lan=no` for users' VMs (since 1.0) |
| Keeping VMs of different owners apart on the shared bridge, and every VM to its own addresses (since 1.0) | Limiting what VMs reach on the internet by name (domains, TLS SNI): `--egress` limits it by IPv4 address only (since 1.0), and DNS through the host stays open |
| Members of the `dcvm` group: no path to root, to other users' VMs, backups or secrets, or to host files they can't read (since 0.9.10) | Denial of service by a user within their quota |

Root and `dcvm-admin` members administer the host. Members of `dcvm` are
treated as untrusted: see [Users without root](#users-without-root).

## Credentials

**Guest passwords are stored only as hashes.** `dcvm create` turns the user
password (and the root password, when root login is on) into a salted
SHA-512 crypt hash (`openssl passwd -6`) and writes only the hash to the
cloud-init `user-data`. The plain password never appears in a guest shell
command, the YAML, or dcvm's output; the interactive summary doesn't show it.
Passwords are applied once, at first boot, so changing a password later
inside the VM with `passwd` sticks.

Exceptions to know about:

| What | Where it ends up | Exposure |
| :--- | :--------------- | :------- |
| `-p`, `-r` or `--tailscale-authkey` on the command line | Your shell history, and the host's process list while `dcvm create` runs: every host user can read it with `ps`, also when the value comes from a variable (`-p "$VM_PASSWORD"`) | Set `DCVM_PASSWORD`, `DCVM_ROOT_PASSWORD` and `DCVM_TAILSCALE_AUTHKEY` instead, or use interactive mode, which reads it without echo |
| `DCVM_PASSWORD=...` written inside a command string, as in `bash -c 'DCVM_PASSWORD=x dcvm create ...'` or `ssh host 'DCVM_PASSWORD=x dcvm create ...'` | The command line of that `bash -c` or of the remote login shell, which every host user can read with `ps` while it runs | Export the variable from a file only you can read (`set -a; . ~/.dcvm-secrets; set +a`) or read it at a prompt (`read -rs DCVM_PASSWORD; export DCVM_PASSWORD`), then run `dcvm`; over SSH, do that in the remote session rather than in the command string |
| `-k mysql-server` / `default-mysql-server` | The SQL that sets the database passwords is base64-encoded (not encrypted) in `user-data`; the guest writes it to `/root/dcvm-mysql-init.sql` (mode 0600) and deletes it after running it | Anyone who can read the VM's seed (`cloud-init/user-data` or `cloud-init.iso`) can decode the password |
| `--tailscale-authkey` | Plain text in `user-data` (`tailscale up --authkey=...`) | Use a one-off, short-lived or ephemeral auth key |

The VM's `cloud-init/` folder is created with mode 700 (root only).
`cloud-init.iso`, built from it, is the VM's seed CD-ROM. Once the VM is
created, dcvm replaces it with a copy without `user-data` (same instance-id
and network config, so cloud-init doesn't run again), and swaps it into the
running VM as soon as SSH answers. cloud-init reads the seed early in the
first boot, before SSH comes up, so if SSH never answers (a broken image, no
network) dcvm swaps it in after 30 minutes anyway. Until then the VM user can
read the first seed; a VM powered off and started again gets the scrubbed copy.
A later VM of the same name is never touched. At the end of its first boot the
guest deletes cloud-init's own copies of the `user-data`.

**SSH keys.** Unless you pass `--without-ssh-key`, dcvm adds the creator's
public key to the VM user's `authorized_keys`: for root, `~/.ssh/id_rsa.pub`
(a 4096-bit RSA key pair without a passphrase is created first if there is
none); for a user, their own key, created as ed25519 if they have none (and
kept even when that create fails, since another create may already use it).
Anyone who can use root's private key can log in to every VM root created.

## Guest defaults

Every cloud-image VM gets:

- an `sshd_config` with `PasswordAuthentication yes` and
  `PubkeyAuthentication yes`;
- passwordless `sudo` for the VM user (`NOPASSWD:ALL`);
- `PermitRootLogin yes` and a root password when root access is on;
- since 1.0, `VersionAddendum dcvm-setup-done` once first-boot setup has
  finished, so the SSH banner shows `dcvm-setup-done` to anyone who reaches
  port 22, port forwards included (the OS version is visible there anyway).
  The line is added only if `sshd -t` accepts it.

`dcvm info` and `dcvm wait` read that banner from the host to tell whether a
VM is ready, and so do `dcvm ssh`, `exec` and `cp`, since they look the VM up
with `dcvm info`. All of them share one probe per VM: the host reads the
banner at most once every 5 seconds per VM, whatever the number of calls or
callers, and keeps only the outcome (two booleans, keyed by the VM's libvirt
domain ID and address, so it never outlives a stop or start) in
`/run/dcvm/probe`, readable by root only; a probe that got no banner is not
kept. The guest controls those bytes: dcvm reads at most 255 of them
within 3 seconds, keeps only printable characters and only compares them,
never prints them. The address comes from host-side records (DHCP lease by
MAC or static IP), never from the guest agent, and a user can probe only
their own VM. A guest can fake its own readiness and nothing else; nothing
on the host acts on it. Each probe leaves a pre-authentication line in the
guest's SSH log, as `create --wait` does, and counts as a connection that
never authenticated. One such connection every 5 seconds stays well below
OpenSSH 9.8's `PerSourcePenalties` (`noauth` adds 1 second, which runs out
in real time), so quick or parallel `exec` calls no longer get the host's
address (`.1`) blocked; an aggressive fail2ban in the guest could still
count the probes. `dcvm wait` holds no lock: the
reaper and other commands go on, and a VM deleted or recreated under the
same name while you wait ends it with `not-found` (the VM's UUID and owner
are checked on every poll), never with the new VM's address.

> [!WARNING]
> **Force mode (`-f`) turns root login on by default**, with the user's
> password unless you pass `-r`. Pass `--disable-root` to keep root login off
> (`PermitRootLogin no`, root password locked), or answer `n` to the root
> question in interactive mode.

VNC, when enabled (by default only for Kali and Debian 13, or with
`--graphics vnc,listen=127.0.0.1` / `dcvm network vnc enable`), listens on
`127.0.0.1` only. Reach it through an SSH tunnel. VNC and SPICE always get a
random password (VNC allows 8 characters), also when root sets them up, since
any local account can connect to `127.0.0.1`; it is set through the
environment, never on a command line, and `dcvm network vnc status <vm>`
shows it.

## Network exposure

- **NAT by default.** VMs sit on a private libvirt NAT network
  (`10.10.10.0/24`). They can reach out; nothing outside the host can reach
  them until you forward a port.
- **Port forwards listen on every host interface.** `dcvm network ports
  setup` adds a DNAT rule without an interface match for each running VM
  (SSH from 2221, HTTP from 8081). If the host has a public address, those
  ports are reachable from the internet, where password SSH logins are
  allowed. Restrict them with your firewall, or do not run `ports setup` on
  such a host and use the VM IPs from the host itself or over a VPN. The
  matching `FORWARD` rules accept only that forwarded (DNATed) traffic, not
  other traffic routed to a VM's ports 22 and 80.
- **dcvm owns two port ranges.** `ports setup`, `ports apply` and
  `ports clear` delete the DNAT rules in dcvm's own shape (to a VM's port 22
  or 80) on host ports 2221-2299 and 8081-8179 (or the `SSH_PORT_START` and
  `HTTP_PORT_START` ranges) or in `port-mappings.txt`, and the matching
  `FORWARD` rules no other DNAT rule still leads to. Don't use those ranges
  for other NAT rules on a dcvm host.
- **VMs of different owners can't reach each other** (since 1.0); a user's
  own VMs, and root's, can. See [Isolation between VMs](#isolation-between-vms).
- **NFS share (optional).** If you answer `y` to the installer's NFS
  question, `$DATACENTER_BASE/nfs-share` is exported read-write to the dcvm
  subnet only (`10.10.10.0/24` by default) with `all_squash`: every user of
  every VM, root included, reads and writes as the unprivileged `dcvm-nfs`
  account. No VM can create a root-owned or setuid-root file, or a device
  node, on the host. The folder is mode `700` and owned by `dcvm-nfs`, so
  local users on the host can't open it (root can). Every VM can read, change
  and delete every file in it, so don't put anything private there.
  `nfs=no` in `/etc/dcvm/limits.conf` keeps users' VMs off it (since 1.0;
  [Host, LAN and NFS](networking.md#host-lan-and-nfs)).
  The export uses `subtree_check`: without it, root in a VM that forges an NFS
  file handle could reach any file on the same host file system as
  `dcvm-nfs`. Before 1.0 it used `no_subtree_check`; `dcvm doctor` reports
  that and `--fix` rewrites the line. Putting the share on a file system of
  its own (a separate partition or LVM volume mounted at
  `$DATACENTER_BASE/nfs-share`) is stronger still.
  Before 0.9.9.1 the export used `no_root_squash` and the folder was `1777`:
  root in any VM could leave a setuid-root program there that any local user
  on the host could run. `dcvm doctor` reports such an export as a failure,
  and `sudo dcvm doctor --fix` converts it, moving setuid and device files
  out of the share into `$DATACENTER_BASE/quarantine/`. If anything was moved
  and VMs were used by people you don't fully trust, treat the host as
  possibly compromised.

## Images, installer and updates

- **Cloud images** are downloaded over HTTPS from the official project
  servers and well-known mirrors listed in `lib/utils/mirror-manager.sh`.
  Each download must be at least 100 MB and must match the checksum its
  publisher lists next to it: `SHA256SUMS` or `SHA512SUMS` in the same folder,
  `<file>.SHA256`, or Fedora's `Fedora-Cloud-<release>-<compose>-x86_64-CHECKSUM`,
  taken only from the official server (the first mirror listed; the official
  servers publish them for all ten images), so no
  mirror can vouch for its own file. A download that doesn't match is
  discarded and the next mirror is tried; if the official server gives no
  checksum (it is down, for example), the download is refused. GPG
  signatures are not checked, so a checksum file only proves the download is
  intact and is the one that server lists, not who built it. curl refuses a
  redirect from HTTPS to plain HTTP; aria2c has no such option, so a mirror
  that redirects to HTTP is left out when the mirrors are tested, and the
  checksum catches one that does it later. Before an image becomes a
  template (Kali: after its conversion to qcow2), it must be a plain qcow2
  with no backing file or external data file, since every VM's disk is
  backed by it.
- **Installer ISOs** are attached read-only as raw images, so neither QEMU
  nor libvirt reads them as qcow2 or VMDK. An ISO a user hands to
  `create-iso` is refused if it starts with a disk-image header (qcow2, QED,
  VMDK, VHDX, VHD).
- **The installer** runs as root. The README's
  [review-first install](../README.md#quick-start) downloads it to a file so
  you can read it before running it; it then fetches the rest of dcvm from the
  same repository over HTTPS (curl refuses a redirect to plain HTTP, wget
  follows no redirect), every file from the one commit the branch
  pointed to when it started. It installs from the folder it sits in only
  when that is a dcvm checkout (`lib/installation/install-dcvm.sh` next to
  the `dcvm` script) that no other user can change: owned by root or the
  `sudo` caller, with nothing in it and no folder above it up to `/`
  writable by group or others; a checkout others can change stops the
  install. A copy that is not in a checkout, run from `/tmp` or through
  `bash -c` for example, ignores the files around it and downloads.
- **`dcvm self-update`** downloads the files from GitHub (`metharda/dcvm`,
  `main`, or `DCVM_REPO_SLUG` / `DCVM_REPO_BRANCH`) over HTTPS, like the
  installer, with no signature check, all from one commit, into a staging folder, and replaces
  the installed files in one swap only when every file arrived. It refuses a
  version older than the installed one unless you pass `--force`. Every installed file is owned by root
  with fixed modes, never inherited from the folder (on Debian, `/usr/local`
  can be group `staff`). The version it replaced is kept in
  `/var/lib/dcvm/backups` for `--revert` (the last 3).
- **Files on the host.** VM folders are mode `711` and their disks,
  cloud-init seeds and copied installer ISOs `600`: the seed holds the
  password hash, and any Tailscale key or MySQL password. QEMU still opens
  them, because libvirt hands them to its own user when a VM starts.
  `$DATACENTER_BASE/backups` is mode `700`. `dcvm doctor` reports looser
  permissions on hosts set up before 0.9.9.1, and `--fix` closes them.

## Backups and exports

- Backups in `$DATACENTER_BASE/backups` are full copies of the VM disk
  overlay and contain everything in the guest (password hashes, keys, data).
  Protect them like the VMs. The saved VM configuration (mode `600`) keeps
  the VNC/SPICE password, so a restored VM's console is as closed as before;
  an exported package leaves it out.
- **Export removes SSH access and secrets.** `dcvm backup export` deletes
  `/root/.ssh/authorized_keys` and `/home/*/.ssh/authorized_keys` from the
  exported disk (needs `guestfish` from libguestfs-tools; dcvm warns if it is
  missing), and the package carries only the seed's `meta-data` and
  `network-config`: `user-data` holds the password hash and any Tailscale key
  or MySQL password, and stays on the host. Run `dcvm backup ssh-setup <vm>`
  after import to add a key; it keeps the guest's host key in a throwaway
  `known_hosts`, never in root's, and gives up on an sshd that stalls.
- **Imports and restores treat the backup as untrusted.** An archive may
  contain only plain files (no links or devices), and its file names must
  give a valid VM name and backup date. The disk must be a plain qcow2 image:
  no external data file, no other format (such as a VMDK pointing at a host
  disk), no `json:` or network backing, and its base must resolve to a build in
  `templates/builds/` (or a template, for backups from before 0.9.9). The
  base record's image name and checksums are checked before use. The VM
  definition is rebuilt from an allowlist: one disk (the restored one),
  network interfaces moved onto dcvm's network, pty serial ports, graphics on
  127.0.0.1 with a password (a new one when the backup has none); every
  kept device keeps only the attributes and child elements dcvm lists, so
  host devices, host bridges, shared folders, `qemu:commandline`, security
  labels, kernel and initrd paths, network boot, file-backed memory, audio,
  input or TPM state and any other element dcvm doesn't know are dropped.
- **Restored copies get new identities.** `dcvm backup restore <vm> <date>
  <new_name>` gives the copy new MAC addresses and, with `virt-customize`, a
  new hostname, machine-id and SSH host keys, so two VMs don't share host keys.

## Users without root

Since 0.9.10 members of the `dcvm` group run dcvm without sudo (see
[Users and agents](users.md)). The boundary:

- **One way in.** Users reach root only through `/run/dcvm/dcvm.sock` (mode
  0660, group `dcvm`). The root side identifies them with `SO_PEERCRED`, so
  nothing the client sends can claim another identity, and it starts from a
  clean environment: variables like `DATACENTER_BASE` or `COLUMNS` from the
  caller never reach root.
- **Allowlisted requests.** Each command a user may run is parsed by the
  server: VM names must be valid and owned by the caller, options are checked
  one by one (free text that reaches libvirt, such as `--graphics
  vnc,listen=0.0.0.0` or `--boot loader=…`, is refused), keywords like `all`
  and `latest` can't be VM names, and anything not listed is refused.
- **No paths into root.** Files a user passes (an ISO, an export target) are
  opened by the client with the user's own permissions and handed over as
  descriptors; root never opens a path a user chose. Prompts that would ask
  for a path refuse it for users.
- **Secrets.** Passwords and Tailscale keys travel inside the request and
  reach the script through a pipe; root's processes, the audit log and the
  journal never show them. Given with `-p`, `-r` or `--tailscale-authkey`,
  they are still in the command line of the user's own `dcvm` (the client),
  which every host user can read with `ps` while it runs; from
  `DCVM_PASSWORD`, `DCVM_ROOT_PASSWORD` and `DCVM_TAILSCALE_AUTHKEY` they
  appear in no command line. The user's own SSH key is used for their VMs,
  never root's.
- **The process list.** Every host user can read every process's command
  line with `ps`. While a command runs, that shows each user's `dcvm`
  client and the root module the server runs for it, with the user's
  arguments: VM names, sizes, options, backup IDs. Running VMs show too:
  libvirt starts QEMU with the VM's name (`-name guest=<vm>`), its MAC
  addresses, its disk and seed paths (which contain the VM's name) and its
  VNC or SPICE port. dcvm keeps only passwords and keys out of command lines.
- **Isolation between users.** Users see and change only their own VMs and
  backups; backups carry their owner, so a reused VM name gets nothing of the
  previous owner's. `fix-lock` doesn't restart libvirt for users. Every
  VNC/SPICE display has a random password that only the VM's owner, root and
  dcvm admins can read. Disks and cloud-init seeds of every VM are readable by root only;
  seeds are created that way, never readable by others even for a moment.
- **Limits.** Quotas cap each user's VMs, vCPUs, memory and disk
  (`/etc/dcvm/limits.conf`); `reserve_memory_mb` and `reserve_disk_gb` keep
  room on the host whatever the quotas add up to. They are checked when a VM
  is made, not enforced while it runs: a guest using its memory or disk
  within its size is not stopped.
- **Relay.** `dcvm relay` lets a user reach any port of their own VM without
  a host shell: the root service checks the owner (a VM shared with them, or
  another user's, answers like a missing one), takes the address only from
  host records (the DHCP lease by MAC or the static IP, never the guest
  agent; an address another VM also holds is refused, and only the VM
  network's `.2`-`.254` are dialled, never the host), and copies the bytes
  without reading them. It checks the owner again every 15 seconds, so
  `dcvm owner`, `dcvm user remove` and a delete end an open relay. Relays are
  capped per user (`relays`, 8) and at 32 for the host, so they can't use up
  the socket's 64 connections, and dead peers are dropped by TCP keepalive.
  A terminal on stdout is refused, since the guest could write escape
  sequences to it. Anyone with a shell on the host reaches the VMs anyway
  (see the limits under [Isolation between VMs](#isolation-between-vms));
  the relay gives the same reach to an account without one, for its own
  VMs only. Root's own relays don't go through the service and aren't
  audited.
- **Audit.** Every request is logged with its caller and decision
  (`/var/log/dcvm/audit.log`). It and dcvm's other logs that name VMs
  (`/var/log/dcvm-backup.log`, `dcvm-reaper.log`, `datacenter-storage.log`,
  `datacenter-startup.log`) are readable by root only.
- **Remote agents.** An account whose SSH logins are forced to
  `dcvm agent-shell` ([Remote agents over SSH](users.md#remote-agents-over-ssh))
  has no host shell: it runs only allowlisted dcvm user commands, none of
  which reads or writes a host path the caller names (`cp`, ISO paths,
  `backup export`/`import` and `--base` are refused), split without a shell
  and run with a clean environment. Root and dcvm admins are refused. Its
  safety rests on sshd: keys need `restrict` (or the account
  `DisableForwarding yes`), or `ssh -N -L` forwards ports to other owners'
  VMs without running any command; keep `AcceptEnv` to its default
  (`LANG LC_*`), since sshd's environment reaches `dcvm` before agent-shell
  cleans it. `dcvm ssh` and `exec` run there turn off ssh's escape
  character and every forwarding. Passwords given with `-p`, `-r` or
  `--tailscale-authkey` are moved into the environment before dcvm runs, so
  they never show in `ps`; the journal line has the command's length, not
  its text.
- **What still connects users:** a VM its owner shares (`dcvm share`)
  accepts connections from every user's VMs, and port forwards are open to
  anyone who can reach the host (see
  [Isolation between VMs](#isolation-between-vms)). dcvm refuses a static
  `--ip` or a port forward to an address another VM holds; that refusal tells
  a user an address is taken. A forwarded VM's address stays reserved for it
  in DHCP while it has forwards, so a stopped VM's forwards never lead to
  another user's VM that took its address. Every account with a host shell
  can connect to every VM (see the limits under
  [Isolation between VMs](#isolation-between-vms)). For port forwards, deletes, the storage check
  and `backup ssh-setup` dcvm takes a VM's address only from host-side
  records (its port mapping, its DHCP lease by MAC or its static IP), never
  from what the guest agent reports. The optional NFS share is one folder for
  every VM, users' VMs included. Don't enable the share on a host whose users
  don't trust each other. `dcvm-admin` is
  root-equivalent by design; so are the `libvirt`, `disk` and `docker` groups,
  which `dcvm doctor` warns about.

## Isolation between VMs

Since 1.0 every VM's network card has a libvirt network filter (nwfilter),
and dcvm's own nftables tables decide, from each VM's owner, which VMs may
reach it (since 1.0.1 the filter is the same for every VM, and only the
tables hold who may reach whom). Together they keep two promises:

- **VMs of different owners can't reach each other.** A VM accepts a new
  connection, or an ARP request, only from VMs of its own owner (and from the
  host; ARP requests also from shared VMs). Traffic for connections it opened itself comes back. A connection a
  private VM didn't open is accepted only from the host and its owner's VMs,
  also once established: connections other users' VMs opened to a shared VM
  end when it is unshared. A user's own
  VMs reach each other as before; so do root's. An admin's VMs are a group of
  their own, apart from root's.
- **No VM can use another address than its own.** Every frame must carry the
  VM's MAC, every packet its IP, every ARP reply its own MAC and IP; other
  Ethernet traffic (IPv6 included) is dropped. Every VM receives only frames
  addressed to its own MAC, plus broadcasts and multicasts. The IP is the static one dcvm
  recorded (`--ip`), otherwise the one the host's DHCP server leased to it:
  libvirt watches the DHCP replies of `10.10.10.1` only, so a guest's own DHCP
  server can't hand out addresses that count. Since 1.0.1 dcvm's
  `bridge dcvm` table also holds each VM port to its VM's MAC and each
  address dcvm knows to the VM that holds it, so no VM can send with another
  VM's MAC or claim another VM's address while libvirt restarts or rebuilds
  a filter either.

**Shared VMs.** `dcvm share <vm>` (or `create --shared`) lets every user's VMs
connect to that VM; `dcvm unshare <vm>` takes it back. A user can share only
their own VMs. Sharing opens the VM, not its owner's other VMs: a shared VM
can't open connections to other users' VMs, it only answers theirs (it can
see their ARP requests and ask any VM for its MAC, so it can tell which
addresses are in use). A shared VM also
receives every broadcast on the bridge, such as other VMs' DHCP requests,
which carry their hostname (the VM name), MAC and the address they ask for.

**What keeps working.** NAT to the internet, port forwards, DHCP and DNS
from the host, the NFS share, `dcvm ssh`, `exec` and `cp`, backups' SSH and
the storage check all run between the host and a VM, which the filters
don't restrict. VMs reach the host as before (the host firewall decides),
unless `limits.conf` closes a user's VMs with `lan=no` or `nfs=no`.

**Host, LAN and NFS (since 1.0).** With `lan=no`, users' VMs can't open
connections to the host's services (DHCP, DNS and ping to `10.10.10.1`
excepted) or to private, CGNAT, link-local, multicast and reserved
addresses; with `nfs=no`, not to the NFS ports. dcvm's `inet dcvm` table
enforces it by the VM's MAC, which nwfilter already holds every VM to, so a
guest can't take another VM's policy. The sets list only VMs that may
connect: a VM dcvm doesn't know gets nothing, not even the internet, and a
MAC that a closed owner's VM also carries is closed. The rules check the connection's direction, not its
state, so a forged packet the kernel picks up as an established connection
is still a VM's own and is rejected; only replies to the host's connections
and port forwards pass. Users can't change it: `limits.conf` and `owner` are
for admins. Details: [Host, LAN and NFS](networking.md#host-lan-and-nfs).

**Egress (since 1.0).** A VM's egress (`open`, `none` or IPv4 CIDRs) limits
where it may connect past the host, in the same table and by the same MAC.
A user sets it only on their own VMs (another user's VM is `not-found`) and
only within `egress` in `limits.conf` (`quota-exceeded`); the service checks
the value and stores it normalized, and the table builder checks it again
by pattern, so nothing a user types reaches nft as is. A record dcvm can't
read is `none`. What stays open: DNS through the host (a guest can tunnel
data through DNS queries), the host's own services (`lan` decides), and the
owner's other VMs, which may have a wider egress. Details and limits:
[Egress](networking.md#egress).

**How.** dcvm defines five filters (`virsh nwfilter-dumpxml <name>`):
`dcvm-shared`, which every VM's NIC references, on top of `dcvm-base`
(libvirt's `clean-traffic` with `dcvm-hairpin` and `dcvm-mac`, which passes
frames for the VM's own MAC, broadcasts and multicasts only), and
`dcvm-new`. Hosts updated from 1.0.0 keep that version's `dcvm-private` and
`dcvm-private-arp` defined, unused once no VM is left on them. Each NIC's
parameters are the host's bridge MAC and the static IP or DHCP learning:
the filter says who the VM is, not whom it may reach. Whenever an owner, a
share or the set of VMs changes (create, restore, `delete`, `owner`, `user
remove`, `share`, `unshare`), dcvm re-derives its nftables tables for every
VM and re-applies only the filters whose parameters changed, so since 1.0.1
such a change makes libvirt rebuild no other VM's filter: libvirt re-applies
every VM's filter when one they use changes, and libvirtd can crash doing so.
An update that changes a filter's text tries again up to three times when
libvirtd crashes; creating, restoring or importing a VM never does. If the
update still fails, `dcvm doctor` reports it under "VM isolation" (VMs
still on 1.0.0's filter, or filters missing), and `sudo dcvm doctor --fix`
defines the filters again.
A new or restored VM starts on
`dcvm-new`, which drops everything, until it has its own; if that step fails
the VM's network is limited until `dcvm doctor --fix` repairs it. A restored or
imported VM never keeps a filter from its backup.
The rules for new connections are in dcvm's `inet dcvm` table, which sees
traffic between VMs only when the bridge hands it to the host's IP layer:
dcvm sets `nf_call_iptables` on its own
bridge only, from a udev rule each time the bridge is created
(details in [Networking](networking.md#isolation-between-owners)), and leaves
the host-wide `bridge-nf-call-*` switches, and so the host's other bridges,
as they were. Of the traffic a private VM didn't start, it accepts from
other owners' VMs only the replies of shared VMs to its own connections,
and no related packets (ICMP errors): a VM of another owner can't forge an
error about the VM's connections. A guest can't route through the host to
another VM either: frames to the host's MAC for another address in the
subnet are dropped.
Of dcvm's two tables, `inet dcvm` says who may
open connections to whom, matched on the VMs' MACs (a VM's own owner's VMs
and the shared VMs; of other owners' VMs, only shared ones can answer a
connection; no VM can answer another's DHCP, not even its own owner's or a
shared VM's), and drops a DHCP request whose client hardware address is not
the sending VM's own MAC, so no VM can release or take another VM's lease.
`bridge dcvm` works on the bridge itself, also without bridge filtering: it
ties each VM port to its VM's MAC (`ports`, `port_mac`) and each VM address
dcvm knows to its MAC (`known_ip`, `mac_ip`); passes unicast between VMs only
within one owner and to or from a shared VM (`arp_vm`); passes a broadcast
or multicast to a port only when the port is a shared VM's or the sender is
a VM of the port's owner (`group_vm`, with `shared_ports` and `peer_ports`);
and drops every other kind of Ethernet traffic between VMs, frames between
VMs that carry the host's MAC, and ARP between VMs that claims the host's
address. libvirt never rewrites these tables, so the moments in
which libvirt rebuilds a VM's filter (it takes the old one off before the
new one is on) leave no gap. `bridge dcvm` also turns a shared VM's broadcast ARP request for
another owner's private VM into a unicast one to the VM that holds the
address asked for (its static IP or DHCP lease when dcvm last updated its
tables), so no other owner's private VM sees it; its requests for its own
owner's VMs stay broadcasts, which `group_vm` passes to them. Without dcvm's
tables (after `nft flush ruleset`, until the drop-in or `dcvm-reaper.timer`
loads them again) nothing keeps VMs of different owners apart; libvirt's
filter still holds each VM to its own MAC and IP. dcvm loads both tables as one batch, before it
changes any libvirt filter, from `/etc/dcvm/isolation.nft` (root's only: it
shows which VMs share an owner). The udev rule loads that file again each
time the bridge is created, before the bridge hands its traffic to iptables
(when the file is missing or nft refuses it, it loads a table that drops
all traffic between VMs, until `dcvm-boot.service` loads the real one),
and a drop-in for `nftables.service` loads it again after that service
flushed the ruleset (when it starts, reloads or stops). While libvirt changes a running VM's filter (in
between, libvirt checks nothing on its port), `bridge dcvm` holds the port
to the VM's MAC and the address dcvm knows for it: everything else the port
sends, and unicast to it for another MAC, is dropped. When dcvm knows no
address for the VM, `bridge dcvm` drops
everything that VM's port sends or receives, also to the host, for the few
seconds libvirt needs. Either way the guest keeps its link and its DHCP lease. Without
dcvm's tables the VM's network link is down instead (a link that was
already down stays down). A refresh that is interrupted lets the traffic
through again.

**Upgrading.** `dcvm self-update` to 1.0 (and the installer) defines the
filters and puts every existing VM under one; running VMs get it at once,
without a restart. A running guest on DHCP keeps the address the host
leased it, which its filter is given until the VM's next start (or until a
later filter change finds that lease expired, so that the address can't
outlive it), so libvirt needn't learn it (ifupdown's dhclient never asks again after a link cut);
only a guest with no known lease has its link cut for 5 seconds so that it
asks for one. `sudo dcvm doctor` reports a VM without one, and
`--fix` applies it. The update to 1.0.1 moves running VMs from 1.0.0's
`dcvm-private` to `dcvm-shared` the same way, with each port held to its MAC
and leased address meanwhile, so their traffic doesn't pause; doctor
reports a VM still on `dcvm-private`. If libvirt's `clean-traffic` filter or `ebtables` is
missing, the update changes no VM and names the packages to install.
`self-update` also installs `nftables`, writes `/etc/dcvm/isolation.nft` and
the `nftables.service` drop-in, sets `firewall_backend = "iptables"` in
`/etc/libvirt/network.conf` as the installer does (with `nft` installed,
libvirt 10.4 and later would otherwise move its network to nftables and
reject port forwards), and adds `firewall_backend = "iptables"` to
`/etc/libvirt/nwfilter.conf` where libvirt ships that file with the setting
commented out, then restarts libvirt, which reads that file only when it
starts; it and `dcvm doctor --fix` delete the empty `libvirt_nwfilter_*`
tables libvirt keeps from its nftables backend, once the libvirt daemon
running has started after that setting (doctor restarts an older one). A backend the admin set
there stays, and `dcvm doctor` reports libvirt filtering VMs with nftables,
which dcvm's filters are not made for. Older versions never update the
filters, so `dcvm self-update --revert`, and `self-update --force` to a 0.9
version, delete dcvm's nftables tables, take the filters off every VM,
remove them, the tables' file, the drop-in and dcvm's udev rule first:
after that VMs of different owners reach each other again.

**SELinux (Fedora).** libvirt learns a VM's address from its DHCP traffic,
which virtnwfilterd reads through a packet socket. Fedora's policy denies
virtnwfilterd (`virtnwfilterd_t`, the modular daemons) part of that socket's
use: selinux-policy fixed it upstream in 45.25 (RHBZ#2546569), and 44 is
affected too. Denied, libvirt's filter driver fails to start, virtnwfilterd
exits and is started again on the next request, and `virsh` and VM starts
hang; `dcvm doctor` then skips its libvirt checks. Where SELinux is
enabled and the loaded policy has `virtnwfilterd_t`, the installer and
`self-update` install a local policy module, `dcvm_nwfilter`, with one rule:
`(allow virtnwfilterd_t self (packet_socket (read write map)))`, inside an
`optional` block, so a later policy without `virtnwfilterd_t` still builds
and the rule just drops out. It lets virtnwfilterd use only the packet
sockets it opened itself; it changes no file context or boolean. `semodule -l` lists it; `dcvm doctor` fails without
it and `--fix` installs it. `self-update --revert` and `uninstall` remove it
(`semodule -r dcvm_nwfilter`). Monolithic libvirtd (`virtd_t`) is not
affected.

**Limits.**

- A VM's addresses come from the host: a guest that sets an address by hand
  (an ISO install without `--ip`) has no network. Use DHCP inside the guest,
  or create it with `--ip`.
- Port forwards are open to anyone who reaches the host, so a forwarded port
  is reachable from other users' VMs too if they go out through the internet
  and back.
- The filters act only between VMs. The host reaches every VM (dcvm needs it
  for `ssh`, backups and port forwards), so any account with a shell on the
  host, dcvm user or not, can connect to any VM's ports, other users' VMs
  included. Give host shells only to people the VMs needn't be protected
  from, or protect the services inside the VMs (passwords, keys).
- The NFS share, when enabled, is one folder for every VM that may use it
  (`nfs` in `limits.conf`).
- The host's dnsmasq answers every VM's DNS queries, so any guest can look up
  the names and addresses of all VMs on the network, other users' private
  VMs included.
- libvirt's own files show every VM to host users: libvirt leaves the DHCP
  status and MAC files of the network (`/var/lib/libvirt/dnsmasq/`), and the
  folders of VM definitions and runtime state (`/etc/libvirt/qemu`,
  `/run/libvirt/qemu`) readable by everyone, so any host account can list the
  VMs' names, MACs and addresses. The QEMU logs in `/var/log/libvirt/qemu/`
  are root's (virtlogd writes them `0600`), but each is named `<vm>.log`, so
  the names show wherever that folder can be listed. systemd-machined
  registers each running VM as `qemu-<id>-<vm>` (without any `_`): its state file in
  `/run/systemd/machines/` is mode `0644`, and its scope
  (`machine-qemu\x2d<id>\x2d<vm>.scope`) shows in `systemctl` and under
  `/sys/fs/cgroup/machine.slice/`. With AppArmor (Debian's default) a VM's
  profile is named after its UUID (`libvirt-<uuid>`), but the list of files it
  may open, `/etc/apparmor.d/libvirt/libvirt-<uuid>.files` (written `0644`),
  holds its disk and seed paths, and so its name. dcvm leaves libvirt's and
  systemd's defaults as they are.
- Two VMs of different owners with the same MAC (possible with an imported
  backup) reach neither owner's other VMs.
- Within one owner nothing is filtered between VMs except spoofing.
- A start, restart or reload of `nftables.service` (the stock
  `/etc/nftables.conf` begins with `flush ruleset`) and `nft flush ruleset`
  remove dcvm's tables and libvirt's own rules wherever ebtables or iptables
  run on nftables (ebtables does on Ubuntu 20.04 too): the VMs' filters and
  the network's NAT, and the port forwards. dcvm's tables are back at once:
  the drop-in loads them again after a start, restart, reload or stop that
  removed them (Fedora's start flushes nothing, so then nothing runs).
  A ruleset file that deletes or flushes single tables, or a saved ruleset
  (`nft list ruleset > /etc/nftables.conf`) that holds dcvm's or libvirt's
  tables, leaves dcvm's tables in place, so nothing runs either: keep those
  tables out of the file, or run `sudo dcvm doctor --fix` after a reload.
  When dcvm's tables are deleted otherwise, `dcvm-reaper.timer` loads them
  again within 5 minutes; until then nothing keeps VMs of different owners
  apart.
  libvirt's rules and the port forwards come back within about a minute,
  through `dcvm-boot.service`, which restarts the libvirt daemon whose rules
  are gone, waits for its rules and then applies the forwards; on libvirt
  6.0 (Ubuntu 20.04) a libvirtd stop can hang for 90 seconds first, and
  with many VMs on a host where libvirt takes long per filter it can take
  minutes (dcvm waits up to 10).
  A VM whose address libvirt learns from DHCP gets its full rules back from
  the lease libvirt kept; one with no unexpired lease (a stopped DHCP
  client) passes only DHCP until its guest asks again, and dcvm does not
  wait for it.
  A VM port libvirt took down after a failed filter gets no rules back from
  that; `dcvm doctor` reports it, and `dcvm doctor --fix` (as
  `dcvm-boot.service` runs it) has libvirt build its filter again, with the
  port blocked by dcvm's table until the filter is there. Until libvirt's
  rules are back only dcvm's tables hold VMs to
  their MACs and the addresses dcvm knows. After `nft flush ruleset`, `sudo dcvm doctor` reports the
  missing tables and rules, and `--fix` loads the tables and restarts
  libvirt.
- A running VM's filter changes only when it gets its first one or the
  address dcvm pinned in it changes or expires (since 1.0.1 sharing,
  unsharing, an owner change or another VM's create or restore change no
  VM's filter). When dcvm knows no address for the VM then, its traffic
  stops for as long as libvirt needs: from about a second to tens of
  seconds, depending on libvirt and the host (about 25 seconds on a Fedora
  host whose reverse DNS lookups time out). Connections survive, but
  packets sent meanwhile are lost.
- A firewalld reload makes libvirt apply every VM's filter again; each VM is
  unreachable for up to a minute or so, one after another.
- Since 1.0.1 a VM's DHCP requests must carry its own MAC as the client
  hardware address, so a guest can no longer fill the DHCP lease table with
  made-up hardware addresses. Ignoring client-ids, which stops a VM from
  getting several usable addresses with made-up client-ids, needs dnsmasq
  2.81 or later on the host.

## Hardening checklist

For a host on a shared or public network:

1. Firewall the forwarded ports (2221+, 8081+) to the addresses that need
   them, or skip `dcvm network ports setup`.
2. Leave the NFS share off unless you need it; it is exported to the VM
   subnet only and squashed, but every VM can change every file in it.
   With users or agents you don't fully trust, set `lan=no` and `nfs=no` in
   `/etc/dcvm/limits.conf`, then `sudo dcvm doctor --fix`.
3. Create VMs with `--disable-root` and SSH keys, and turn password logins
   off inside the guest (`PasswordAuthentication no`).
4. Pass passwords in `DCVM_PASSWORD` (and `DCVM_ROOT_PASSWORD`,
   `DCVM_TAILSCALE_AUTHKEY`) or at the interactive prompts, never with `-p`,
   `-r` or `--tailscale-authkey`: every host user sees a command line in `ps`.
   Don't set them inside a command string either (`bash -c '...'`,
   `ssh host '...'`): export them from a file or a prompt
   (`dcvm agent-shell` is the exception: it moves them out of the command line).
5. Use short-lived Tailscale auth keys.
6. Keep `$DATACENTER_BASE/backups` and exported packages on storage only you
   can read.
7. Give remote agents an account forced to `dcvm agent-shell`, with
   `restrict`, `from=` and `expiry-time=` on each key, instead of a host
   shell ([Remote agents over SSH](users.md#remote-agents-over-ssh)).
