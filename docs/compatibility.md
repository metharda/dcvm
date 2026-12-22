# Compatibility

dcvm 1.0 is a promise: scripts and agents written against dcvm 1.0 keep
working on every 1.x release. This page lists exactly what that covers, with
the current values. In 1.x these surfaces only grow (a new command, flag,
JSON field, error code or config key); nothing listed here is renamed,
removed or given a new meaning before 2.0.

- [What is stable](#what-is-stable)
- [Deprecation](#deprecation)
- [Commands and flags](#commands-and-flags)
- [JSON output](#json-output)
- [Errors](#errors): exit statuses and error codes
- [Retries](#retries): running create or delete again
- [Configuration](#configuration)
- [Host packages](#host-packages): versions some features need
- [Files on disk](#files-on-disk)
- [Socket protocol](#socket-protocol)

See also: [Usage](usage.md) · [Users and agents](users.md) ·
[What dcvm will not become](non-goals.md)

## What is stable

| Stable in 1.x | Not stable |
| :------------ | :--------- |
| Command and subcommand names, flags and what they do | Human-readable output: wording, colours, symbols, tables, the order of lines |
| `--json` output: field names, types and meaning | Log files and their format (`/var/log/dcvm*`, the audit log's fields) |
| Exit statuses and JSON error codes | Internal Bash function names, module paths under `/usr/local/lib/dcvm` |
| Config keys in `/etc/dcvm-install.conf` and `/etc/dcvm/limits.conf` | Error messages (the `message` text; the `code` is stable) |
| The layout under `DATACENTER_BASE` and `/var/lib/dcvm` | Files under `/run/dcvm` other than the socket |
| The socket protocol between `dcvm-client.py` and `dcvm-server.py` | Defaults that depend on the host (mirrors, image builds, OS variants) |

A 1.x release may add JSON fields, so read JSON by field name and ignore
fields you don't know. A layout change under `DATACENTER_BASE` or
`/var/lib/dcvm` comes only with a migration that `dcvm self-update` runs.
Security fixes may refuse input that was accepted before; such a change is
listed under `### Security` in the [changelog](../CHANGELOG.md).

Host releases are not part of this promise. dcvm supports a host release
while its distribution gives it free security updates (Debian until its LTS
ends, Ubuntu until its standard support ends, Fedora until its end of life).
After that the host is end of life: dcvm keeps working on it as best effort,
with no fixes promised, and a 1.x minor release may drop it, with a notice in
the [changelog](../CHANGELOG.md) first. Dropping an end-of-life host does not
break this promise. In 1.0, Ubuntu 20.04 and Debian 11 are end of life
([End-of-life hosts](installation.md#end-of-life-hosts)).

## Deprecation

Something stable is removed only in a major release:

1. It is marked deprecated in a 1.x release: the changelog says so under
   `### Deprecated`, this page marks it, and using it prints a warning on
   stderr (`dcvm: <thing> is deprecated and will be removed in 2.0; use
   <replacement>`). It keeps working as before, with the same exit status and
   JSON. The warning never goes to stdout, so `--json` output stays valid.
2. It is removed no earlier than 2.0.

Nothing is deprecated in 1.0.

## Commands and flags

Every command takes `-h`/`--help`, which shows its help and runs nothing.
`--help` always prints human-readable help on stdout and exits 0, even with
`--json`.
Users in the `dcvm` group may run the commands marked *user* on their own VMs
([Users and agents](users.md#what-a-user-can-do)); everything else needs root
or a dcvm admin.

### VMs

| Command | Flags | Who |
| :------ | :---- | :-- |
| `create <name>[,<name>...]` | `-f`/`--force`, `-p`/`--password <pw>`, `-u`/`--username <name>`, `-o`/`--os <1-10\|file.iso>`, `-m`/`--memory <MB>`, `-c`/`--cpus <N>`, `-d`/`--disk <size>`, `-k`/`--packages <list>`, `--ip <address>`, `--enable-root`, `-r`/`--root-password <pw>`, `--disable-root`, `--with-ssh-key`, `--without-ssh-key`, `--tailscale-authkey <key>`, `--graphics <none\|vnc\|spice>`, `--uefi`, `--ttl <90m\|2h\|3d>`, `--egress <open\|none\|CIDR[,...]>`, `--shared`, `--no-upgrade`, `--wait`, `--json` | user (one name) |
| `create-iso <name>` | `--iso <file>` (or `-o`), `-m`/`--memory`, `-c`/`--cpus`, `-d`/`--disk`, `--os-variant <name>`, `--graphics <vnc\|spice\|none>`, `--boot <hd,cdrom\|cdrom,hd\|cdrom\|hd>`, `--uefi`, `--ip`, `-u`/`--username`, `--copy-iso`, `--ttl`, `--egress`, `--shared`, `--wait`, `--json`, `-f`/`--force` | user (no `--copy-iso`) |
| `list` | `--json` | user |
| `status` | | user |
| `info <vm>` | `--json` | user |
| `wait <vm>` | `--ready` (the default and only condition), `--timeout <1-3600>` (seconds, default 600), `--json` | user |
| `start <vm>`, `restart <vm>` | `--all` instead of a name | user |
| `stop <vm>` | `--all` instead of a name; `--force` (one VM) | user |
| `console [vm]` | | user |
| `delete <vm>` | `-y`/`--yes`, `--force`, `--json`; `--all` instead of a name (admins) | user (one VM) |
| `ttl <vm> [<90m\|2h\|3d>\|off]` | `--json` | user |
| `egress <vm> [open\|none\|<CIDR>[,...]]` | `--json` | user |
| `protect <vm>`, `unprotect <vm>` | | user |
| `share <vm>`, `unshare <vm>` | | user |
| `ssh <vm> [-- <command>]`, `exec <vm> -- <command>`, `cp <src> <dst>` | `<vm>:<path>` names the VM side of `cp` | user |
| `relay <vm> [port]` | Port 1-65535 without leading zeros, default 22. No `--json` (stdout carries the VM's bytes); a terminal on stdout gets `invalid-argument` | user |
| `fix-lock <vm>` | `--verbose`; `--all [--yes]` instead of a name (admins) | user (one VM) |

Environment variables read by `create`: `DCVM_PASSWORD`, `DCVM_ROOT_PASSWORD`,
`DCVM_TAILSCALE_AUTHKEY` (cloud images only), `DCVM_ORIGIN`
(`terminal`/`agent`). `create -o` names the OS by number: 1 Debian 13,
2 Debian 12, 3 Debian 11, 4 Ubuntu 24.04 (default), 5 Ubuntu 22.04,
6 Ubuntu 20.04, 7 Arch Linux, 8 Kali Linux, 9 Fedora 44, 10 Fedora 45. A number
keeps its OS in 1.x; new OSes get new numbers.

An egress (`--egress`, `dcvm egress`, `egress` in limits.conf) is `open`,
`none`, or IPv4 addresses and CIDRs separated by commas: at most 32, no
leading zeros, no host bits (`10.0.0.1/8` is refused), no `/0` (nor CIDRs
that merge into it, such as `0.0.0.0/1,128.0.0.0/1`). dcvm stores
and prints it collapsed and sorted (`10.0.0.0/8,1.2.3.4` is
`1.2.3.4/32,10.0.0.0/8`). A `--tailscale-authkey` with an egress other than
`open` is `invalid-argument`.

### Network

| Command | Flags | Who |
| :------ | :---- | :-- |
| `network [show\|status\|start\|stop\|restart\|leases\|bridge\|ip-forwarding [on\|off]\|config]` | `-n`/`--dry-run` with `start`, `stop`, `restart`, `ip-forwarding` | admin |
| `network ports setup\|show\|rules\|test\|apply\|clear` | `-n`/`--dry-run` with `setup`, `apply`, `clear` | admin (`show`: user) |
| `network ports add <vm>`, `network ports remove <vm>` | `-n`/`--dry-run` | user |
| `network dhcp show\|clear <vm\|mac>\|clear --stale\|-s\|clear --all\|-a\|cleanup\|renew\|files` | `-n`/`--dry-run` with `clear`, `cleanup`, `renew` | admin |
| `network vnc enable\|disable\|status <vm>` | | user |

### Backups, images, storage

| Command | Flags | Who |
| :------ | :---- | :-- |
| `backup create <vm>` | | user |
| `backup list [vm]` | | user |
| `backup restore <vm> [id] [new-name]` (also `restore`) | `-y`/`--yes`; `--base <file>` (admins) | user |
| `backup delete <vm> [id]`, `backup delete <vm>-<id>` | `-y`/`--yes`; `--all` instead of a name (admins) | user |
| `backup export <vm> [id\|latest] [folder]` | `--full` | user |
| `backup import <file\|dir> [new-name]`, `backup ssh-setup <vm>`, `backup troubleshoot <vm>` | | admin |
| `template status\|list [image]\|download <image\|-a> [-f]\|verify [image\|-a]\|check <image\|-a>\|best <image\|-a>` (also `mirror`) | | admin (`list`, `status`: user) |
| `storage` | | admin |

Backup IDs are `dd.mm.yyyy[-N]`, `<vm>-dd.mm.yyyy-N`, `YYYYMMDD_HHMMSS` or
`latest`; `backup delete` also takes `dd.mm.yyyy-HH:MM:SS`.

### System

| Command | Flags | Who |
| :------ | :---- | :-- |
| `version` (also `-v`, `--version`) | `--json` | everyone |
| `help [agents]` (also `-h`, `--help`) | | everyone |
| `whoami` | `--json` | user |
| `agent-shell` | `--name <label>` | user (root and admins get `denied`) |
| `doctor` | `--fix`, `-q`/`--quiet`, `--only <areas>`, `--vm <name>`, `--fast`, `--summary` | admin |
| `self-update` (also `update`) | `--check`, `--force`, `--revert` | admin |
| `user add <user> [--admin]`, `user remove <user>`, `user list` | | admin |
| `owner <vm> <user>` | | admin |
| `reap` | `-n`/`--dry-run` | admin |
| `uninstall` | | admin |

`agent-shell` is an sshd forced command ([Remote agents over SSH](users.md#remote-agents-over-ssh)).
It reads the command from `SSH_ORIGINAL_COMMAND`, splits it like `sh` does
without expanding anything, and runs it only when the first word is `dcvm`
and the rest is on this allowlist, which only grows in 1.x: `help` (also `-h`,
`--help`), `version` (also `-v`, `--version`), `whoami`, `list`, `status`,
`info`, `ttl`, `start`, `stop`, `restart`, `delete`, `protect`, `unprotect`,
`share`, `unshare`, `fix-lock`, `ssh`, `exec`, `create` (`-o` only with a
number), `backup create|list|delete|restore` and `restore` (without `--base`),
`network ports add|remove|show`, `template list|status`, `relay`, `wait`
and `egress`. Anything else is `denied` (77). No command, a blank one, invalid UTF-8, over 64 KiB, an
unbalanced quote, or a first word other than `dcvm` is `invalid-argument`
(2). With `--json` before `--`, these refusals print the error object too.
`-p`, `-r` and `--tailscale-authkey` of `create` reach dcvm as
`DCVM_PASSWORD`, `DCVM_ROOT_PASSWORD` and `DCVM_TAILSCALE_AUTHKEY`. It also
reads `SSH_CONNECTION` and `SSH_USER_AUTH` (`ExposeAuthInfo`) for its log line.

## JSON output

Every JSON object dcvm prints has `"api": 1`, the version of this contract. It
stays 1 through 1.x (fields are only added); it changes only in a major
release. JSON goes to stdout, one document per line; progress and messages go
to stderr. Times are Unix seconds; a value dcvm doesn't know is `null`.

| Command | Output | Fields |
| :------ | :----- | :----- |
| `version --json` | object | `api` (1), `version` (string, e.g. `"1.0.0"`), `extensions` (array of strings) |
| `create --json` | one object per VM | `api`, `name`, `state`, `ip` (string or null), `user`, `expires` (int or null), `egress` (string), `ready` (true/false after `--wait`, otherwise null), `display_password` (string or null), `created` (false when an existing VM was returned, see [Retries](#retries)) |
| `create-iso --json`, `create -o file.iso --json` | object | `api`, `name`, `state`, `ip`, `user` (null without `-u`), `expires`, `egress`, `ready`, `display` (e.g. `"vnc://127.0.0.1:1"`, or null), `display_password`, `created` |
| `list --json` | array of objects | `api`, `name`, `owner`, `state`, `ip`, `vcpus` (int), `memory_mb` (int) |
| `info <vm> --json` | object | `api`, `name`, `state`, `ip`, `user` (login user or null), `owner`, `vcpus`, `memory_mb`, `protected` (bool), `expires`, `created` (int or null), `shared` (bool), `egress` (string: `open`, `none` or the CIDRs), `readiness` (object, see below) |
| `wait <vm> --json` | object | The `info --json` object, printed once when the wait ends |
| `delete <vm> --json` | object | `api`, `name`, `deleted` (false when there was no such VM of yours) |
| `ttl <vm> [...] --json` | object | `api`, `name`, `expires` (int, or null when the VM never expires) |
| `egress <vm> [...] --json` | object | `api`, `name`, `egress` (the VM's egress, after a change the new one) |
| `whoami --json` | object | `api`, `user`, `uid` (int), `role` (`root`, `admin` or `user`) |
| any of the above, on failure | object | `api`, `error.code` (see below), `error.message` |

`state` is libvirt's domain state as `virsh domstate` prints it (`running`,
`shut off`, `paused`, ...). `list --json` prints `[]` when there are no VMs.

`readiness` is what dcvm sees at that moment, as
`{"running","address","ssh","cloud_init","ready"}`; `ssh` and `cloud_init`
come from the VM's SSH banner, which dcvm reads at most once every 5 seconds
per VM, so they are at most 5 seconds old:

| Field | Type | True when |
| :---- | :--- | :-------- |
| `running` | bool | `state` is `running` |
| `address` | bool | The host knows the VM's address (its DHCP lease or static IP; never what the guest reports) |
| `ssh` | bool | Port 22 at that address sent an `SSH-2.0-` identification line within 3 seconds |
| `cloud_init` | bool or null | That line ends with ` dcvm-setup-done`, which the last step of dcvm's first-boot setup adds. `false` while a VM made by dcvm 1.0 or later from a cloud image hasn't shown it yet; `null` when dcvm can't know (ISO VMs, VMs made before 1.0, a VM restored from a backup until the marker shows) |
| `ready` | bool | `running`, `address` and `ssh` are true and `cloud_init` isn't `false` |

The rungs are checked in order: once one is false, the later ones are false
and not probed (`cloud_init` stays `null` for a VM where dcvm can't know). A
running VM with an address costs one TCP connection to port 22, at most about
3 seconds. `create --json`'s `ready` keeps its meaning (SSH answered after
`--wait`).

Every other command has no JSON output: given `--json`, it runs nothing and
fails with `invalid-argument` (the error object above, exit 2).

`extensions` names optional features, so a client can check for one instead
of comparing versions. Later 1.x releases add names; none is removed:

- `agent-shell`: `dcvm agent-shell`, the forced command for remote agents
- `delete-force`: `dcvm delete --force`, which powers the VM off without
  asking its OS to shut down (since 1.0.1)
- `dry-run`: `--dry-run` on network commands and `reap`
- `egress`: `--egress`, `dcvm egress` and `egress` in `info --json`
- `no-upgrade`: `dcvm create --no-upgrade`, which skips the OS upgrade on
  first boot (since 1.0.1)
- `relay`: `dcvm relay`
- `ttl`: `--ttl` and `dcvm ttl`
- `wait`: `dcvm wait` and `readiness` in `info --json`

### Failures

A `--json` command that fails prints one error object on stdout instead of
its result, and exits with the status for its code:

```json
{"api":1,"error":{"code":"not-found","message":"you have no VM named web"}}
```

Exceptions: `create --wait --json` whose VM was made but didn't answer
SSH prints its normal object with `"ready": false` and exits 1. Interrupted
while waiting (Ctrl-C), it prints that same object and exits 130: the VM
exists, and the object says how to reach it. `wait --json` that times out,
or whose VM is shut off or crashed, prints the `info --json` object (with
`"ready": false`) and exits 1; a VM deleted, made again under its name or
handed to another user while `wait` runs, or whose delete was interrupted,
gives `not-found`. A create of several VMs in one
command (root and admins) that fails after making some prints their objects
and exits with the failure's status, without an error object. The message is
for people and may change; branch on the code.

## Errors

### Exit statuses

| Status | Meaning |
| :----- | :------ |
| 0 | Success |
| 1 | Failed (`not-found`, `exists`, `exists-different`, `unsupported`, `failed`), and `--wait` or `dcvm wait` timing out (or `dcvm wait` finding the VM shut off or crashed); `stop` finding the VM still running after 120 seconds; `doctor --quiet` with problems left |
| 2 | Invalid argument or usage (`invalid-argument`) |
| 69 | libvirt is not answering (`libvirt-unavailable`); `reap` then removes nothing |
| 70 | The dcvm service is not running, failed, or speaks another protocol version (`service-unavailable`, `internal`, `version-mismatch`) |
| 75 | Busy: another command holds the VM, another create is claiming the same `--ip`, a host-wide lock (such as the port mappings) was held for over 30 seconds, or you have too many commands or relays running; try again (`busy`) |
| 77 | Refused: not allowed, not in the `dcvm` group, the VM's TTL has ended or its delete was interrupted, or over a quota (`denied`, `quota-exceeded`) |
| 130 | Interrupted (Ctrl-C), or a question answered no, such as an in-place `backup restore`, `delete --all` or `backup delete` declined, or left unanswered for 5 minutes in a command run through the dcvm socket that holds a VM (root's own questions wait) (`interrupted`) |
| 128+N | Killed by signal N (143 for SIGTERM, 129 for SIGHUP) |

`dcvm exec` and `dcvm ssh <vm> -- <command>` exit with the remote command's
status (so 126 and 127 mean the remote shell couldn't run or find it), or 255
when SSH itself failed. `dcvm cp` exits 1 (`failed`) when scp fails, or
128+N when scp is killed by signal N. A command run through the dcvm socket
whose stdout reader has gone (`dcvm list | head -1`) exits 141 without a
message, as a local command killed by SIGPIPE would; when its stdout is full
or can't be written for another reason, it exits 1 with a message. Every
other status from dcvm means one of the rows above.

`dcvm relay` exits 0 when the VM closes the connection (also after stdin
ended). It exits 1 with `failed` when the VM is not running, has no address
yet, or its address is held by another VM, and when the connection is
refused, times out (10 seconds) or breaks. It exits 1 with `not-found` when
there is no such VM of yours (also when its delete was interrupted), and
when the VM is deleted or handed to another user while the relay is open. A relay whose stdout reader has gone
exits 141.

### Error codes

| Code | Status | Meaning |
| :--- | :----- | :------ |
| `invalid-argument` | 2 | A flag, value, name or argument count is wrong; fix the command |
| `not-found` | 1 | No such VM or backup of yours (another user's VM gets the same answer) |
| `denied` | 77 | Your role may not do this, the VM is protected, its TTL has ended or its delete was interrupted, or you are not in the `dcvm` group |
| `quota-exceeded` | 77 | Over a limit in `/etc/dcvm/limits.conf` (VMs, vCPUs, memory, disk, `max_ttl`, `egress`, the host's `reserve_memory_mb` or `reserve_disk_gb`), or no room left for an ISO |
| `busy` | 75 | The VM is locked by another command, another create is claiming the same `--ip`, a host-wide lock (such as the port mappings) was held for over 30 seconds, or too many of your commands or relays (`relays` in limits.conf, 32 on the host) are running; retrying later is safe |
| `exists` | 1 | The VM name is taken |
| `exists-different` | 1 | Something with that name exists and differs from what was asked |
| `libvirt-unavailable` | 69 | libvirt did not answer |
| `unsupported` | 1 | Not supported on this host or for this kind of VM |
| `internal` | 70 | dcvm failed unexpectedly (a bug); the message and the journal say more |
| `failed` | 1 | The command failed for a reason not given a code yet; the message says why |
| `interrupted` | 130 | Cancelled or killed |
| `service-unavailable` | 70 | The dcvm socket is missing or doesn't answer |
| `version-mismatch` | 70 | The dcvm client and service speak different protocol versions |

New codes may be added in 1.x, each with one of the statuses above; treat an
unknown code by its exit status.

## Retries

A client that lost the answer to `create` or `delete` can run the same
command again: it never gets a second VM, and it fails only when the
retry asks for something else than what is there.

**`create <name> -f`** (or `create-iso`, or any create without a terminal) of
a name that is taken:

| The VM of that name | Result |
| :------------------ | :----- |
| Yours, made with the same spec | Exit 0; the VM is printed as a new one would be, with `"created": false`, and nothing is changed. `--wait` waits for its SSH; if the VM is shut off or crashed, `--wait` fails at once with `"ready": false` (exit 1): start it first |
| Yours, made with another spec | `exists-different` |
| Yours, made before 1.0 or without `-f` (no spec recorded) | `exists` |
| Another user's (or, for root, any VM not made by root) | `exists`, the same answer as for any taken name |

The spec is recorded in the VM's record (`spec=` in `/var/lib/dcvm/vms/<vm>`)
when it is made with `-f`, and compared as text:

- Cloud images: `-o` (default 4), `-c` (default 2), `-m` (default 2048),
  `-d` (default 30G), the static IP (each VM's own in a multi-name create),
  `-u`, `-k` (spaces dropped, in the order given), root login (`--disable-root`),
  the host SSH key (`--without-ssh-key`), `--graphics`, `--uefi`, `--ttl`,
  `--shared`, `--egress` (normalized) and `--no-upgrade` (these two only
  when given, so a VM made without them still matches), as the command gives them. The password, root password and
  Tailscale key are compared too, but only through a salted SHA-512 crypt hash
  of their SHA-256 digest (`spec_secret=`); they are never stored or compared in clear.
- ISOs: the ISO's size in bytes (not its path or contents), `-c` (2), `-m`
  (2048), `-d` (20G), `--ip`, `-u`, `--graphics` (vnc), `--boot` (hd,cdrom),
  `--os-variant`, `--copy-iso`, `--uefi`, `--ttl`, `--shared` and `--egress`
  (only when given).
- Not part of it: `-f`, `--wait`, `--json`, the TTL a user's VM gets from
  `default_ttl` or the egress it gets from limits.conf, and anything changed
  after the create (`dcvm ttl`, `dcvm share`, `dcvm egress`, `dcvm owner`). Options are compared as
  given: `-u ubuntu` and no `-u` differ even where `ubuntu` is the default.
  A user's `-m` and `-c` are compared as numbers: `-m 0512` is `-m 512`.

The name is checked before the VM, vCPU, memory and disk quota: a taken name gets `exists`, and your own
VM made with another spec `exists-different`, also when you are at your quota.

A multi-name create returns the names that exist with `"created": false` and
makes the rest; if one name is taken by a VM that doesn't match, nothing is
made. A retry while the first create still runs waits for the VM's lock and
gets `busy` if that takes over 30 seconds; retry again later. Two creates of
one name started at the same moment by the same owner are settled the same
way: the one that waited gets exit 0 with `"created": false`, or
`exists-different` if its spec differs.
For users and admins, a retry of your own VM whose TTL has ended is refused
with `denied` until you renew it (`dcvm ttl`).

**`delete <name> --json`** of a VM that doesn't exist exits 0 with
`{"api":1,"name":"<name>","deleted":false}`. For a user, another user's VM
gets exactly this answer too. Without `--json`, a missing VM is still a
`not-found` error.

## Configuration

`/etc/dcvm-install.conf` (written by the installer, read by every command):

| Key | Default | Meaning |
| :-- | :------ | :------ |
| `DATACENTER_BASE` | `/srv/datacenter` | Where VMs, images and backups live |
| `NETWORK_NAME` | `datacenter-net` | libvirt network of the VMs |
| `BRIDGE_NAME` | `virbr-dc` | Its bridge |
| `NETWORK_SUBNET` | `10.10.10` | First three octets of the `/24` |
| `DCVM_LIB_DIR` | `/usr/local/lib/dcvm` | Library directory (optional) |

`/etc/dcvm/limits.conf` (quotas for users; `key=value`, `#` comments):

| Key | Default | Meaning |
| :-- | :------ | :------ |
| `vms` | 5 | VMs per user |
| `vcpus` | 8 | vCPUs over all of a user's VMs |
| `memory_mb` | 16384 | Memory over all of a user's VMs |
| `disk_gb` | 200 | Disk over all of a user's VMs and backups |
| `relays` | 8 | `dcvm relay` connections a user has open at once; the host allows 32 for users and admins together |
| `max_ttl` | unset | Longest TTL a user's VM may have (`90m`, `2h`, `3d`); set, every VM needs one (`--ttl` or `default_ttl`) |
| `default_ttl` | unset | TTL a user's VM gets when `create` or `create-iso` has no `--ttl`, and a backup restored as a new VM; the shorter of it and `max_ttl` |
| `reserve_memory_mb` | unset | Global only. A user's create or restore as a new VM is refused when every VM's memory plus the new one would leave the host less than this |
| `reserve_disk_gb` | unset | Global only. A user's create, restore as a new VM or `backup create` is refused while `DATACENTER_BASE` has less than this free |
| `lan` | `yes` | `yes` or `no` (another value counts as `no`). `no`: a user's VMs can't open connections to the host (DHCP, DNS and ping to `10.10.10.1` still work) or to private, CGNAT, link-local, multicast and reserved addresses |
| `nfs` | `yes` | `yes` or `no` (another value counts as `no`). `no`: a user's VMs can't reach the host's NFS ports (111, 2049), and their new VMs get no NFS mount |
| `egress` | `open` | The widest egress a user's VM may have, and the one it gets without `--egress` (also a backup restored as a new VM). `--egress` and `dcvm egress` must lie within it: `none` always does, CIDRs each inside one of its CIDRs, `open` only under `open`. A value dcvm can't read counts as `none`. VMs that exist keep theirs |
| `user.<name>.<key>` | | Any key above but `reserve_memory_mb` and `reserve_disk_gb` for one user; wins over the global line |

Environment settings: `DCVM_VERBOSE=1` and `NO_COLOR` for everyone;
`SSH_PORT_START` (2221) and `HTTP_PORT_START` (8081) for `network ports setup`,
for root and admins only (a number from 1024 to 65000; users always get the
default ranges); `DCVM_SOCKET` (the client's socket path; empty means the
default).

## Host packages

dcvm uses the packages of the host's distribution. Some features need a
version that not every supported host has:

| Package | Needed for | On an older one |
| :------ | :--------- | :-------------- |
| dnsmasq 2.81 or later | `dhcp-ignore-clid` on the dcvm network: a VM can't get several addresses by sending different client-ids ([Networking](networking.md#overview)) | dcvm leaves the option out, since dnsmasq would not start with it, and warns. Ubuntu 20.04 ships 2.80 in its release pocket, and so did its updates before 2024-02-26 ([Launchpad](https://launchpad.net/ubuntu/focal/+source/dnsmasq)): `apt install dnsmasq-base` gets 2.90 from focal-updates, then `sudo dcvm self-update --force` adds the option |

## Files on disk

| Path | Contents |
| :--- | :------- |
| `$DATACENTER_BASE/vms/<vm>/` | `<vm>-disk.qcow2`, `cloud-init.iso`, `cloud-init/`, `installer.iso` (ISO VMs) |
| `$DATACENTER_BASE/storage/templates/` | Current build of each cloud image |
| `$DATACENTER_BASE/storage/templates/builds/` | Immutable base builds `<image>-<sha256:12>.<ext>` and their `.sums` |
| `$DATACENTER_BASE/config/network/<vm>.conf` | Static IP record (`IP=...`) |
| `$DATACENTER_BASE/port-mappings.txt` | `VM_NAME VM_IP SSH_PORT HTTP_PORT`, one line per VM |
| `$DATACENTER_BASE/backups/<vm>-YYYYMMDD_HHMMSS/` | One backup: `<vm>-disk-<date>.qcow2[.gz]`, `<vm>-config-<date>.xml`, the base build's record, `owner` (UID), `login`, `egress` (the VM's egress when it was taken; backups made before 1.0 have none) |
| `$DATACENTER_BASE/backups/exports/` | `backup export` archives (`<vm>-<id>.tar.gz` with `manifest.txt`, and `egress` from the backup) |
| `/var/lib/dcvm/vms/<vm>` | The VM's record, `key=value`: `owner_uid`, `owner`, `state` (`creating`/`ready`/`deleting`: a delete that was interrupted, which `delete` or the reaper finishes), `created`, `expires`, `protected`, `user`, `cpus`, `memory_mb`, `disk_gb`, `shared` (`1` or `0`), `egress` (absent means `open`; a value dcvm can't read counts as `none`), `spec` and `spec_secret` (see [Retries](#retries)); other keys, such as `source`, `autostart`, `setup_marker` and `end_reason`, are internal |
| `/var/lib/dcvm/backups/` | Versions `self-update` replaced, for `--revert` |
| `/etc/dcvm/isolation.nft` | dcvm's nftables tables (`inet dcvm`, `bridge dcvm`) as last loaded, root's only (mode 0600); contents not stable |
| `/etc/dcvm/isolation.nft.failed` | The last batch nft refused, root's only (mode 0600), removed once a batch loads; contents not stable |
| `/etc/systemd/system/nftables.service.d/dcvm.conf` | Drop-in that loads `/etc/dcvm/isolation.nft` again when `nftables.service` starts, reloads or stops and that removed dcvm's tables, then marks the flush in `/run/dcvm/nftables-flushed` and starts `dcvm-boot.service`, which brings back libvirt's rules and the port forwards |
| SELinux module `dcvm_nwfilter` | Only where SELinux is enabled and its policy knows `virtnwfilterd_t` (Fedora): lets virtnwfilterd use its own packet sockets (`semodule -l` lists it) |
| `/run/dcvm/dcvm.sock` | The socket (group `dcvm`, mode 0660) |
| `/var/log/dcvm/audit.log` | JSON lines for each socket request (when it starts and when it ends; a relay's first line has the VM's address and port) and one per VM that ends (`"event": "vm-end"`); format not stable |

## Socket protocol

`dcvm` run by a non-root user hands the command to `/run/dcvm/dcvm.sock`
through `dcvm-client.py`; systemd starts one `dcvm-server.py` per
connection. Version 2 is the protocol of 1.x.

**Framing.** One request, then one response, each a 4-byte big-endian length
followed by that many bytes of UTF-8 JSON. The request is at most 256 KiB and
carries up to 8 file descriptors (`SCM_RIGHTS`) in the same message.

**Request:**

| Field | Type | Meaning |
| :---- | :--- | :------ |
| `v` | int | The client's protocol version (2): the handshake |
| `argv` | array of strings | The command line after `dcvm` (at most 64 items, 4096 bytes each); `fd:N` stands for passed descriptor N |
| `stdin`, `stdout`, `stderr` | int | Indexes of the caller's descriptors among those passed |
| `term`, `cols` | string, int | Terminal type and width |
| `origin` | string | `terminal` or `agent` (`terminal` only counts with a terminal on stdin and stdout) |
| `secrets` | object | `password`, `root_password`, `tailscale_authkey` (never in `argv`) |
| `pubkey` | string | The caller's SSH public key, for `create` |
| `env` | object | The caller's `DCVM_VERBOSE`, `NO_COLOR`, `SSH_PORT_START` and `HTTP_PORT_START`; the service checks them and passes the port ranges on for admins only |

**Response:**

| Field | Type | Meaning |
| :---- | :--- | :------ |
| `v` | int | The service's protocol version |
| `exit` | int | The exit status for the client |
| `code` | string | Error code, present when the service itself refused or failed (not when the command ran and failed) |
| `error` | string | Message for `code` |
| `show` | bool | The client prints `error`, because the service couldn't write it to the caller's stderr |

The command's output goes straight to the passed descriptors. Closing the
write side of the connection cancels the command (a command that changes a
VM finishes safely first). For `relay`, the service copies the passed stdin
to the VM and the VM's bytes to the passed stdout until one side ends, then
sends the response; closing the connection ends the relay.

**Versions.** A 1.x service accepts every protocol from 2 up to its own and
refuses others with `version-mismatch` (exit 70) and its own `v`; a client
that gets a response without `v` is talking to a service from before 1.0 and
stops with the same code. Within 1.x the protocol changes only by adding
optional fields; a change a service must understand gets a new version.
