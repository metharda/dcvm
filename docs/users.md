# Users and agents without root

Since 0.9.10 people and agents can use dcvm from their own accounts, without
`sudo`. Root installs dcvm once; after that, members of the `dcvm` group run
`dcvm` as themselves and manage their own VMs. Root keeps working exactly as
before.

- [Roles](#roles)
- [Adding users](#adding-users)
- [What a user can do](#what-a-user-can-do)
- [Ownership](#ownership)
- [Quotas](#quotas)
- [Agents](#agents)
- [How it works](#how-it-works)
- [Audit log](#audit-log)
- [Upgrading](#upgrading)

See also: [Security](security.md#users-without-root) ·
[Usage](usage.md) · [Architecture](architecture.md)

## Roles

| Role | Who | Can do |
| :--- | :-- | :----- |
| root | `root`, `sudo -i`, dcvm's own services | Everything, as before 0.9.10 |
| admin | members of `dcvm-admin` | Everything root can, from their own account. This role is equivalent to root on the host |
| user | members of `dcvm` | Their own VMs and backups, within quotas. Not root-equivalent |

Members of both groups are admins. `dcvm whoami` prints your role.

## Adding users

```bash
sudo dcvm user add alice            # a user
sudo dcvm user add carol --admin    # an admin
sudo dcvm user list                 # members, roles and how many VMs each owns
sudo dcvm user remove alice         # their VMs pass to root; hand them over with dcvm owner
```

Group membership takes effect at the user's next login (or `newgrp dcvm`).
The installer offers to make the user who ran `sudo` an admin.

Don't also put users in the `libvirt`, `disk` or `docker` groups: each is
root on the host and bypasses dcvm's limits. `dcvm doctor` warns about it.

## What a user can do

On their own VMs:

| Command | Notes |
| :------ | :---- |
| `create`, `create-iso` | Options are checked against an allowlist (`--graphics` only `none`, `vnc` or `spice`; `--boot` only `cdrom,hd` or `hd,cdrom`). An ISO must be a file the user can read: `-o ./debian.iso`. `-u` follows the same rule as for root: lowercase only, and system accounts such as `daemon` or `www-data` are refused ([Usage](usage.md#custom-configuration)). One VM per command |
| `list`, `status`, `info`, `whoami` | Only their VMs; `list`, `info` and `whoami` take `--json` for scripts |
| `start`, `stop`, `restart` | One VM, or `--all` of theirs; `stop <vm> --force` powers off a guest that ignores the shutdown request |
| `console`, `ssh`, `exec`, `cp` | `ssh`, `exec` and `cp` use the user's own SSH key: they offer ssh `id_ed25519`, `id_ecdsa` and `id_rsa` from `$HOME/.ssh`, the folder `create` takes the key from |
| `delete` | Without a terminal it needs `--yes` |
| `protect`, `unprotect` | A protected VM refuses `delete` and `restore`; its TTL still deletes it |
| `share`, `unshare` | A shared VM accepts connections from every user's VMs; by default only the owner's VMs reach it. `create --shared` too. Known limit: `share`, `unshare` and every create work out the network filter of every VM again, so on a busy host with many VMs they can take minutes; commands that arrive meanwhile are merged into one refresh and wait up to 15 minutes for it. Batching is planned for 1.1 |
| `ttl` | `ttl <vm>` shows the expiry, `ttl <vm> 2h` renews it from now, `ttl <vm> off` removes it (refused under `max_ttl`); `--json` |
| `backup create`, `list`, `delete`, `restore`, `export` | Only their own backups. `delete <vm>` picks from a list (needs a terminal); `delete <vm> <id>` takes a backup ID or `latest` and doesn't ask; restoring over a VM without a terminal needs `--yes`. `export` writes to a file in the user's own folder and keeps the VM's `authorized_keys` (root never opens a user's disk) |
| `network ports add`, `remove`, `show` | Forwards SSH and HTTP for one VM from dcvm's port ranges; `add` and `remove` take `--dry-run` |
| `network vnc enable`, `disable`, `status` | VNC gets a random password, shown only to the VM's owner |
| `fix-lock` | Without restarting libvirt, which serves every user |
| `template list`, `status` | A missing image is downloaded when `create` needs it |

Admin only: `network` (start, stop, config, DHCP), `ports setup`/`rules`/`test`/`apply`/`clear`,
`template download`/`check`/`best`/`verify`, `backup import`/`ssh-setup`/`troubleshoot`,
`restore --base`, `storage`, `doctor`, `self-update`, `uninstall`, `user`, `owner`, `reap`,
`fix-lock --all`, `delete --all`, and several VMs in one `create`.

A user who tries anything else is refused with a message that says why: exit
status 77 when the role may not do it or a quota is in the way, 2 for a bad
argument (all statuses and error codes: [Compatibility](compatibility.md#errors)).
A VM that isn't theirs gets the same answer as one that doesn't exist.
Other host users can still see VM names and options in the process list
(`ps`) and in some of libvirt's and systemd's files; see
[Security › Users without root](security.md#users-without-root).
`dcvm <command> --help` works for everyone and never runs the command.

## Ownership

Every VM has an owner, kept in `/var/lib/dcvm/vms/<vm>` (owner, resources,
login user, `--ttl` expiry, protection). Users see only the VMs and backups
they own. Root and admins see an OWNER column in `dcvm list` and
`dcvm status`, and `dcvm list --json` has an `owner` field. VMs from before 0.9.10 belong to root, so only admins see them;
`sudo dcvm owner <vm> <user>` hands one over to a dcvm user. VM names stay global: two users
can't both have a VM called `web`.

The owner also decides who reaches a VM on the network: VMs of different
owners can't connect to each other, a user's own VMs can (and root's can),
unless the owner shares the VM (`dcvm share`). `dcvm owner` and `dcvm user
remove` move the VM into its new owner's group at once. This keeps VMs apart
from each other only: from a shell on the host, any account (a dcvm user or
not) can connect to any VM's ports, other users' VMs included. See
[Isolation between VMs](security.md#isolation-between-vms).

Backups record the owner of the VM they were taken from, in an `owner` file
next to the backup. A later VM with the same name never sees, restores or
rotates away the previous owner's backups. `dcvm owner` doesn't move them
either: the previous owner keeps the VM's existing backups (they can still
list, export and delete them, and restore them under a new name, or under the
old one once that VM is gone), and they
stay on that owner's disk quota until deleted.

## Quotas

Users are limited by `/etc/dcvm/limits.conf` (admins and root are not):

```ini
# defaults for every user
vms=5
vcpus=8
memory_mb=16384
disk_gb=200

# one user
user.alice.vms=10
user.alice.memory_mb=32768

# optional: every VM of a user must expire within this time
max_ttl=7d
user.alice.max_ttl=30d
```

The values above are the defaults when the file doesn't exist (`max_ttl` is
unset by default: users may create VMs that never expire). A request that
would go over a limit is refused before anything is created.

`max_ttl` takes a duration like `--ttl` (`90m`, `2h`, `3d`). With it set, a
user's `create` and `create-iso` need a `--ttl` of at most that,
`dcvm ttl <vm> <duration>` is capped at it, and `dcvm ttl <vm> off` is refused.
A backup a user restores as a new VM (`backup restore <vm> <id> <new-name>`)
expires after `max_ttl`; a restore over an existing VM keeps its expiry. It doesn't change VMs that already exist: one created without a TTL before
`max_ttl` was set keeps none until its owner or an admin sets one. Admins and
root are not limited.

`disk_gb` covers a user's backups too: the VMs' disk sizes plus what their
backups take on disk (compressed, rounded up to whole GB). `dcvm backup create`
needs room for the VM disk's allocated size until the backup is written (the
finished backup is usually much smaller), and is checked before the oldest
backup is rotated away. When it doesn't fit, free space with
`dcvm backup delete <vm>`. The installer ISO of a `create-iso` VM stays in the
VM's folder and counts as well, also after the VM is restored.

## Agents

`dcvm help agents` prints a short guide written for agents. The usual flow:

```bash
dcvm create vm1 --ttl 2h --wait --json        # returns once SSH accepts connections
dcvm cp ./project vm1:/home/ubuntu/project
dcvm exec vm1 -- 'cd project && make test'    # exits with the test's status
dcvm delete vm1 --yes
```

- Without a terminal dcvm never asks: a missing value is an error that names
  the option. The password comes from `DCVM_PASSWORD`.
- `--ttl` (`90m`, `2h`, `3d`) deletes the VM by itself; `dcvm-reaper.timer`
  checks every 5 minutes, so a crashed agent leaves nothing behind (a
  protected VM is deleted too, and for a VM busy with another command the
  reaper waits up to 330 seconds for that command to end). `dcvm ttl <vm> 2h`
  renews the lease from now. Once the TTL has ended, `ttl`, `info`, `delete`,
  `exec`, `ssh` and `cp` still work; other commands on the VM are refused
  with `denied` until you renew it.
- A command killed half way leaves nothing either: the same timer finishes
  an interrupted delete after 5 minutes and frees the name, folder and
  quota of a create that never made its VM after 60 minutes. Until then
  `delete`, `info` and `ttl` still work on a VM whose delete was interrupted
  (`dcvm delete <vm>` finishes it); other commands get `denied`. A create
  of the same name gets `exists` until the reservation is freed.
- `dcvm list --json`, `dcvm info <vm> --json` and `dcvm whoami --json` give
  state for scripts. Every JSON object has `"api": 1`; a failed `--json`
  command prints `{"api":1,"error":{"code":...,"message":...}}` instead, and
  the exit status and code are stable ([Compatibility](compatibility.md)).
  `dcvm version --json` lists the optional features (`extensions`).
  With `--json` stdout has only the JSON; without it, progress text goes to
  stdout too. `backup list` has no `--json` yet (1.1).
- To wait for `-k` packages after `--wait`, accept exit 0 and 2 of
  `cloud-init status --wait` (2 means it finished with warnings, as on
  Debian 13): `dcvm exec vm1 -- 'cloud-init status --wait >/dev/null; s=$?; [ $s -eq 0 ] || [ $s -eq 2 ]'`.
- An agent in a sandbox that blocks `sudo` (the "no new privileges" flag)
  still works: dcvm talks to a socket, not to sudo.
- An agent on another machine can log in to the host over SSH with an
  account in the `dcvm` group and run the same commands.

## How it works

`dcvm` run by a user doesn't run the VM scripts itself. A small client
(`lib/server/dcvm-client.py`) sends the command to `/run/dcvm/dcvm.sock`
(group `dcvm`, mode 0660). For each connection systemd starts one root
process (`dcvm@.service`, `lib/server/dcvm-server.py`) that:

1. learns who is calling from the kernel (`SO_PEERCRED`), not from anything
   the client says, and refuses a client that speaks another protocol
   version ([Socket protocol](compatibility.md#socket-protocol));
2. checks every argument against what that role may do, the VM's owner,
   protection and quotas;
3. takes a lock on the VM;
4. runs the usual Bash scripts with a clean environment; they know the
   caller and show and change only that user's VMs;
5. writes one line to the audit log.

Files cross as open file descriptors, opened by the client with the user's
own permissions: an ISO or an export target is something the user could
read or write anyway, never a path root opens. Passwords and Tailscale keys
travel inside the request and reach the script through a pipe, never as
command-line arguments. The user's terminal is passed through, so prompts
and progress look the same as for root; Ctrl-C asks the server to stop, and
a command that changes a VM finishes safely first. Without a terminal, a
`create --wait` or `create-iso --wait` whose client goes away (Ctrl-C, killed)
finishes making the VM, then stops waiting for SSH and frees the VM; the
client exits 130 after Ctrl-C, or 128+N when killed by signal N (143 for
SIGTERM, 129 for SIGHUP, 137 for SIGKILL; see
[compatibility.md](compatibility.md#exit-statuses)). A question that holds a VM's lock (an in-place restore,
`network vnc enable` of a running VM) waits at most 5 minutes for an answer;
then the command stops there and exits 130 (`interrupted`).

Root doesn't use the socket: `sudo -i` then `dcvm …` runs the scripts
directly, as before. They take the same per-VM locks, so root's create,
restore or import waits for a user's command on that VM.

## Audit log

Every request through the socket adds one JSON line to
`/var/log/dcvm/audit.log` (and the journal of `dcvm@*`): time, user, role,
whether it came from a terminal or a script, the command, allowed or denied
and why, the exit status and how long it took. Secrets are never in it.

Every VM that ends adds a line with `"event": "vm-end"`, whoever ended it
(root's own commands and the reaper too): the VM, its owner, the reason
and who ended it. The reason is `deleted`, `ttl-expired`, `create-failed`
(a create undid the VM it had defined) or `orphan-swept` (the reaper
finished an interrupted delete; `was` gives that delete's reason).

```json
{"ts":"2026-12-05T10:00:00+0000","event":"vm-end","vm":"web","owner_uid":1001,"owner":"alice","reason":"ttl-expired","uid":0,"user":"root","role":"root","origin":"reaper","pid":4242,"expires":1764928800}
```

```bash
sudo tail -f /var/log/dcvm/audit.log
sudo grep '"vm-end"' /var/log/dcvm/audit.log
journalctl -u 'dcvm@*' --since today
```

The log's fields are not part of the
[compatibility promise](compatibility.md#what-is-stable); scripts use
`delete --json` and exit statuses instead.

## Upgrading

From 0.9.9, `sudo dcvm self-update` sets up the `dcvm` and `dcvm-admin`
groups, the socket and the `--ttl` timer. Existing VMs belong to root. Then
add users with `sudo dcvm user add`. `dcvm self-update --revert` removes the
socket before going back to 0.9.9, so an older version never runs behind it,
and from 1.0 also the VMs' network filters, which older versions don't keep
up to date (VMs of different owners then reach each other again).

From 0.9.10-0.9.13 to 1.0, VMs of different owners stop reaching each other
as soon as the update has run: share the ones other users' VMs need
(`dcvm share <vm>`). Scripts should branch on the exit statuses and JSON error
codes now fixed in [Compatibility](compatibility.md#errors); a missing VM
exits 1 for group users, where it used to exit 77.
