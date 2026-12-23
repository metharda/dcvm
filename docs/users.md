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
- [Remote agents over SSH](#remote-agents-over-ssh)
- [End to end: an agent on another machine](#end-to-end-an-agent-on-another-machine)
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
| `wait` | Waits until their VM answers on SSH and has finished its first-boot setup (`--timeout`, `--json`); it takes no lock and changes nothing, and another user's VM is `not-found` |
| `start`, `stop`, `restart` | One VM, or `--all` of theirs; `stop <vm> --force` powers off a guest that ignores the shutdown request |
| `console`, `ssh`, `exec`, `cp` | `ssh`, `exec` and `cp` use the user's own SSH key: they offer ssh `id_ed25519`, `id_ecdsa` and `id_rsa` from `$HOME/.ssh`, the folder `create` takes the key from |
| `relay` | `relay <vm> [port]` connects stdin and stdout to any port of the user's own VM through the dcvm service, for ssh's `ProxyCommand` ([Usage](usage.md#through-dcvm-relay)). A VM shared with them is still not theirs: it gets the answer of a missing VM. At most `relays` open at once |
| `delete` | Without a terminal it needs `--yes`; `--force` powers the VM off at once instead of giving it 10 seconds to shut down, and doesn't count as `--yes` |
| `protect`, `unprotect` | A protected VM refuses `delete` and `restore`; its TTL still deletes it |
| `share`, `unshare` | A shared VM accepts connections from every user's VMs; by default only the owner's VMs reach it. `create --shared` too. Known limit: `share`, `unshare` and every create work out dcvm's network tables for every VM again, with a few `virsh` calls per VM (since 1.0.1 they change no other VM's filter), so on a host with many VMs they take longer; commands that arrive meanwhile are merged into one refresh and wait up to 15 minutes for it. Batching is planned for 1.1 |
| `ttl` | `ttl <vm>` shows the expiry, `ttl <vm> 2h` renews it from now, `ttl <vm> off` removes it (refused under `max_ttl`); `--json` |
| `egress` | `egress <vm>` shows where the VM may connect past the host, `egress <vm> none` (or `open`, or IPv4 CIDRs) changes it at once, within `egress` in limits.conf; `--json`. `create --egress` sets it at first |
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

# open dcvm relay connections per user
relays=8

# optional: every VM of a user must expire within this time
max_ttl=7d
user.alice.max_ttl=30d

# optional: the TTL of a user's VM created without --ttl
default_ttl=2h

# optional: the widest egress users' VMs may have, and their default
# (open, none or IPv4 CIDRs; a value dcvm can't read counts as none)
egress=none
user.alice.egress=1.1.1.1,10.20.0.0/16

# optional, for all users together: what the host keeps for itself
reserve_memory_mb=4096
reserve_disk_gb=50
```

The values above are the defaults when the file doesn't exist (`max_ttl` and
`default_ttl` are unset by default: users may create VMs that never expire).
A request that would go over a limit is refused before anything is created.

`max_ttl` takes a duration like `--ttl` (`90m`, `2h`, `3d`). With it set, a
user's `create` and `create-iso` need a `--ttl` of at most that,
a longer `dcvm ttl <vm> <duration>` is refused (`quota-exceeded`), and so is
`dcvm ttl <vm> off`.
A backup a user restores as a new VM (`backup restore <vm> <id> <new-name>`)
expires after `max_ttl`; a restore over an existing VM keeps its expiry. It doesn't change VMs that already exist: one created without a TTL before
`max_ttl` was set keeps none until its owner or an admin sets one. Admins and
root are not limited.

`default_ttl` (also a duration) is the TTL a user's VM gets when `create` or
`create-iso` has no `--ttl`, and the one a backup restored as a new VM gets;
with `max_ttl` set too, the shorter of the two applies. It is a safety net,
not a cap: the user can still renew the VM, or remove its TTL with
`dcvm ttl <vm> off` unless `max_ttl` is set. It isn't part of the create's
spec, so changing it never makes a retried create differ
([Retries](compatibility.md#retries)), and it changes no VM that exists.
Keep in mind that a TTL deletes the VM even when it is protected. A host
that runs agents might set `max_ttl=1d` and `default_ttl=2h`.

`lan` and `nfs` (`yes` or `no`, both `yes` by default) decide whether a
user's VMs may connect to the host and private networks, and use the NFS
share:

```ini
# users' VMs: no host services, no LAN, no NFS share
lan=no
nfs=no
# alice's VMs may use the share (NFSv4 to 10.10.10.1:2049 only)
user.alice.nfs=yes
```

With `lan=no` a user's VMs still get DHCP, DNS and ping from the host and
reach the internet; the host, port forwards and the user's other VMs still
reach them ([Host, LAN and NFS](networking.md#host-lan-and-nfs)).
Root's and admins' VMs are never closed. The keys apply to every VM of the
user, running ones included, from the next refresh of the VMs' filters: after
editing the file run `sudo dcvm doctor --fix` (until then `dcvm doctor`
reports "VM network policy"). `create`, `restore`, `share`, `owner` and
`user add`/`remove` refresh them too.

`egress` (`open` by default) is the widest [egress](usage.md#egress) a
user's VMs may have, and the one they get when `create` or `create-iso` has
no `--egress`, or a backup is restored as a new VM (which keeps the
backup's egress when it lies within). `--egress` or `dcvm egress` beyond it
is refused with `quota-exceeded`: under `none` only `none`, under CIDRs only
CIDRs inside them. Changing it changes no VM that exists (`dcvm egress <vm>
none` closes one), and `dcvm owner` keeps a VM's egress, so an admin can hand
over a VM with a wider one.

`reserve_memory_mb` and `reserve_disk_gb` (unset by default) keep room on
the host whatever the users' quotas add up to. A user's `create`,
`create-iso` or restore as a new VM is refused with `quota-exceeded` when the
memory of every VM on the host (from their records, root's and admins' VMs
included) plus the new VM's would leave less than `reserve_memory_mb` of the
host's memory (`MemTotal`); those and `backup create` are refused when the
file system of `DATACENTER_BASE` has less than `reserve_disk_gb` free. They
are global: a `user.<name>.` line for them is ignored. Root's and admins'
commands are never refused by them.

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
  `delete`, `info`, `ttl` and `egress <vm>` with no value still work on a VM
  whose delete was interrupted (`dcvm delete <vm>` finishes it), and `exec`,
  `ssh` and `cp` still reach it while it runs; other commands get `denied`,
  and `relay` and `wait` get `not-found`. A create
  of the same name gets `exists` until the reservation is freed.
- `dcvm list --json`, `dcvm info <vm> --json` and `dcvm whoami --json` give
  state for scripts. Every JSON object has `"api": 1`; a failed `--json`
  command prints `{"api":1,"error":{"code":...,"message":...}}` instead, and
  the exit status and code are stable ([Compatibility](compatibility.md)).
  `dcvm version --json` lists the optional features (`extensions`).
  With `--json` stdout has only the JSON; without it, progress text goes to
  stdout too. `backup list` has no `--json` yet (1.1).
- `dcvm wait vm1` waits for the `-k` packages too: it exits 0 once SSH
  answers and dcvm's first-boot setup has finished, and 1 on timeout
  (`--timeout`, default 600 seconds) or when the VM is shut off. It also works
  after `start` or `backup restore`, which return before SSH answers. After
  `restart` the VM stays running through the reboot, so `wait` can still
  answer from the boot before it: use `stop`, then `start`, then `wait`.
  `stop` returns once the VM is off; exit 1 after 120 seconds means the guest
  ignored the request: `stop --force` powers it off. `dcvm info vm1 --json` shows the same steps in `readiness`. VMs
  made before 1.0 and ISO VMs count as ready once SSH answers.
- An agent in a sandbox that blocks `sudo` (the "no new privileges" flag)
  still works: dcvm talks to a socket, not to sudo.
- An agent on another machine can log in to the host over SSH with an
  account in the `dcvm` group and run the same commands; with
  `dcvm agent-shell` that account can run nothing else
  ([Remote agents over SSH](#remote-agents-over-ssh)). For its own ssh,
  scp or rsync into a VM it can use the relay as a ProxyCommand:
  `ssh -o ProxyCommand='ssh -T agent@host dcvm relay vm1 %p' ubuntu@vm1`
  ([Usage](usage.md#through-dcvm-relay)), once its own key is in the VM
  ([End to end](#end-to-end-an-agent-on-another-machine)).
- On a host that runs agents, `lan=no` and `nfs=no` in
  `/etc/dcvm/limits.conf` keep their VMs off the host's services, your LAN
  and the NFS share, and `max_ttl=1d` with `default_ttl=2h` makes their VMs
  expire even when an agent forgets `--ttl` ([Quotas](#quotas)). `egress=none`
  keeps their VMs off the internet too; an agent then opens one VM with
  `dcvm egress` only when an admin allows it (`user.<name>.egress`).

## Remote agents over SSH

An agent on another machine can get an account on the host that runs
nothing but dcvm's user commands. `dcvm agent-shell` is an sshd forced
command: sshd runs it instead of what the client asked for, and it runs the
`dcvm` command the client sent when that command is on its allowlist.
Nothing goes through a shell, and the dcvm service still checks every
command as for any user.

1. Make the account, without a password and with `/bin/sh` as its shell
   (sshd runs a forced command with the account's shell, and Debian's bash
   may read `~/.bashrc` for it):

   ```bash
   sudo useradd -m -s /bin/sh agent1
   sudo dcvm user add agent1
   ```

2. Force the command for the whole account in `/etc/ssh/sshd_config`. This
   covers every key and password of the account, and wins over a key's own
   `command=`:

   ```
   Match User agent1
       ForceCommand /usr/local/bin/dcvm agent-shell
       DisableForwarding yes
       PermitTTY no
       ExposeAuthInfo yes
   ```

   Check and reload: `sudo sshd -t && sudo systemctl reload ssh` (the unit
   is `sshd` on Fedora and Arch).

3. Make `~agent1/.ssh` the account's own, since dcvm keeps the account's
   SSH key and the VMs' host keys there (with a root-owned folder, `create`
   sends no key and `exec` and `ssh` fail with `Permission denied`):

   ```bash
   sudo install -d -m 700 -o agent1 -g agent1 ~agent1/.ssh
   ```

   Then put the agent's key in `~agent1/.ssh/authorized_keys` with
   `restrict`, a source address and an expiry:

   ```
   restrict,from="203.0.113.0/24",expiry-time="202701010000" ssh-ed25519 AAAA... ci-1
   ```

   `restrict` is required: `ssh -N -L` asks only for a port forward and runs
   no command, so only `restrict` (or `DisableForwarding`) stops it.
   `expiry-time` is the host's local time; don't add a `Z`, which OpenSSH
   before 9.1 (Ubuntu 22.04, Debian 11) refuses. Make the file root's
   (`chown root: authorized_keys; chmod 644`) so the account can't change
   it, and on Fedora run `sudo restorecon -R ~agent1/.ssh` after writing it.
   Without the `Match` block, the command goes on each key instead:
   `restrict,command="/usr/local/bin/dcvm agent-shell --name ci-1",from=...`
   (`--name` labels the key in the log).

From the agent's machine:

```bash
ssh agent1@host dcvm whoami --json
ssh agent1@host "dcvm create vm1 --ttl 2h --wait --json -p 'pass word'"
ssh agent1@host "dcvm exec vm1 -- 'cd project && make test'"
tar c project | ssh agent1@host "dcvm exec vm1 -- tar x"           # copy in
ssh agent1@host "dcvm exec vm1 -- tar c project/out" > out.tar     # copy out
ssh agent1@host "dcvm delete vm1 --yes"
```

ssh joins its arguments with spaces, and agent-shell splits them again as
`sh` would (quotes and backslashes), without expanding `$VAR`, `$(...)`,
`~` or globs; `;`, `|` and `&&` are plain text, never a second command on
the host. Quote twice when the VM's command has its own quotes, as above. Scripts over 64 KiB go
on stdin: `ssh agent1@host "dcvm exec vm1 -- bash -s" < script.sh`.
`-p`, `-r` and `--tailscale-authkey` are taken out of the command line and
passed in the environment, so `ps` on the host never shows them.

What runs: `help`, `version`, `whoami`, `list`, `status`, `info`, `ttl`,
`start`, `stop`, `restart`, `delete`, `protect`, `unprotect`, `share`,
`unshare`, `fix-lock`, `ssh`, `exec`, `create` (cloud images: `-o` with a
number), `backup create`, `list`, `delete` and `restore` (also as `restore`),
`network ports add`, `remove` and `show`, `template list` and `status`, and
`relay`, `wait` and `egress`. None of these reads or writes
a host file the account names. Everything else is refused with `denied`
(77): `cp`, `create-iso`, `create -o <file.iso>`, `console`, `backup
export`, `import`, `ssh-setup` and `troubleshoot`, `--base`, the rest of
`network`, admin commands, and `agent-shell` itself. A missing command, one
that doesn't start with `dcvm`, invalid UTF-8, over 64 KiB or with an
unbalanced quote is `invalid-argument` (2). The full list is part of the
[1.x contract](compatibility.md#system). Root and dcvm admins are refused:
an admin is root on the host, and a forced command can't make that less.

Each command adds one line to the journal (syslog `authpriv`, tag
`dcvm-agent-shell`): the account, the `--name` label, the client's address,
the key's fingerprint (with `ExposeAuthInfo`), the length of what was sent,
the dcvm command without secrets and without the VM's command of
`exec`/`ssh`, and whether it ran. The process keeps its PID when it starts
dcvm, so for commands that go to the dcvm service the journal's `_PID` is
the `pid` in the [audit log](#audit-log):

```bash
sudo journalctl -t dcvm-agent-shell --since today    # dcvm-agent-shell[<pid>]: user=agent1 ...
sudo tail /var/log/dcvm/audit.log
```

A stolen key works only from its `from=` addresses and until its
`expiry-time`; revoke it by deleting its line. A quota in
`/etc/dcvm/limits.conf` such as `user.agent1.max_ttl=1d` keeps the agent's
VMs short-lived. A dropped connection doesn't stop a running command; a
`create -f` retry then returns the VM with `"created": false`.

## End to end: an agent on another machine

An admin sets limits and an `agent-shell` account; an agent on another
machine then makes a VM with a TTL and an egress, waits for it, runs its
tests, reaches it through the relay, and leaves it to the reaper.

**On the host, as root.** Limits for every user and for `agent1` in
`/etc/dcvm/limits.conf`:

```ini
# users' VMs: no host services, no LAN, no NFS share
lan=no
nfs=no
# the host keeps 4 GB of memory and 50 GB of disk for itself
reserve_memory_mb=4096
reserve_disk_gb=50
# agent1: 3 VMs, each gone within a day (2 hours when create has no --ttl), 4 relays
user.agent1.vms=3
user.agent1.max_ttl=1d
user.agent1.default_ttl=2h
user.agent1.relays=4
# user.agent1.egress=none would keep its VMs off the internet entirely
```

The service reads the file on every request; when users' VMs already run,
`sudo dcvm doctor --fix` applies `lan` and `nfs` to them. Then make the
account as in [Remote agents over SSH](#remote-agents-over-ssh): `useradd`
and `dcvm user add agent1`, the `Match User agent1` block with
`ForceCommand /usr/local/bin/dcvm agent-shell`, the account's own `~/.ssh`
and the agent's key in `authorized_keys` with `restrict`.

**On the agent's machine:**

```bash
ssh agent1@host dcvm whoami --json      # "role":"user"
ssh agent1@host "dcvm create ci1 --ttl 3h --egress open -k make,gcc -p 'pass word' --json"
ssh agent1@host dcvm wait ci1 --timeout 900 --json    # exit 0 once first boot, make and gcc included, is done
ssh agent1@host dcvm egress ci1 none --json           # {"api":1,"name":"ci1","egress":"none"}
tar c project | ssh agent1@host "dcvm exec ci1 -- tar x"
ssh agent1@host "dcvm exec ci1 -- 'cd project && make test'"; echo "tests: $?"
```

- `create` prints the VM at once, with `"expires"` 3 hours ahead and
  `"egress":"open"` (with `lan=no` that is the internet, not your LAN). It
  returns while the VM boots; `wait` returns once SSH answers and the `-k`
  packages are installed, and exits 1 if that takes over 900 seconds.
- `dcvm egress ci1 none` closes the VM off from the internet at once, before
  the agent's code runs. DNS through the host still works, and so do `exec`,
  the relay and port forwards.
- `exec` exits with the tests' status; `tar` on stdin and stdout copies
  files, since `dcvm cp` names host paths and agent-shell refuses it.

For its own ssh, scp or rsync, the agent adds its key to the VM (the VM has
the key of the host account, `agent1`) and uses the relay as ProxyCommand:

```bash
ssh agent1@host "dcvm exec ci1 -- 'cat >> .ssh/authorized_keys'" < ~/.ssh/id_ed25519.pub
ssh -o ProxyCommand='ssh -T agent1@host dcvm relay ci1 %p' -o StrictHostKeyChecking=accept-new ubuntu@ci1
scp -r -o ProxyCommand='ssh -T agent1@host dcvm relay ci1 %p' ubuntu@ci1:project/out ./out
ssh agent1@host dcvm ttl ci1 2h         # need it longer? renew from now (at most 1d)
```

`accept-new` trusts the first host key `ci1` shows and refuses a changed
one; a later VM named `ci1` has a new key, so remove the old line with
`ssh-keygen -R ci1`. The agent doesn't have to delete the VM: when its TTL
ends, `dcvm-reaper.timer` deletes it within 5 minutes, even if the agent
crashed. After that `ssh agent1@host dcvm info ci1` exits 1 (`not-found`),
and the [audit log](#audit-log) has its `vm-end` line:

```bash
sudo grep '"vm-end"' /var/log/dcvm/audit.log    # ..."vm":"ci1",..."owner":"agent1","reason":"ttl-expired"...
```

`ssh agent1@host dcvm delete ci1 --yes --json` ends it earlier.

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

Every request through the socket adds JSON lines to
`/var/log/dcvm/audit.log` (and the journal of `dcvm@*`): one when it starts
and one when it ends, or a single `deny` line when it is refused. They hold
the time, user, role, whether it came from a terminal or a script, the
command, allowed or denied and why, the exit status and how long it took.
Secrets are never in it. A relay's start line has the VM's address and port,
and its end line the bytes sent each way and why it ended.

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
exits 1 for group users, where it used to exit 77. `lan` and `nfs` default
to `yes`, so the update closes no VM off from the host, the LAN or the NFS
share.
