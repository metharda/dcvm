# dcvm for agents

dcvm runs KVM virtual machines on this host. You can create a VM, use it over
SSH and delete it, without root. Your account must be in the `dcvm` group
(`dcvm whoami` shows your role). From another machine, see "Over SSH from
another machine" below.

## Test something in a fresh VM

    dcvm create vm1 -o 4 --ttl 2h --json        # stdout: {"api","name","state","ip","user","expires","egress","ready","display_password","created"}
    dcvm wait vm1 --json                        # exit 0 once SSH answers and first-boot setup is done
    dcvm cp ./project vm1:/home/ubuntu/project
    dcvm exec vm1 -- 'cd project && make test'  # exits with the command's status
    dcvm delete vm1 --yes

- Set the password in `DCVM_PASSWORD`; `-p` works too, but other users can see
  it in `ps`. Without a terminal dcvm never asks questions: a missing value is
  an error that names the option, and defaults are used for the rest.
- `dcvm wait vm1` returns once the VM is running, has an address, answers on
  SSH and has finished dcvm's first-boot setup (the `-k` packages too). It
  exits 0 when ready, and 1 after `--timeout` seconds (default 600, at most
  3600) or at once when the VM is shut off or crashed; with `--json` it
  prints the `info --json` object once, `"readiness":{...,"ready":false}`
  on failure. It changes and locks nothing. `create --wait` waits only
  for SSH (up to 10 minutes; `"ready":false` and exit 1 when it doesn't
  answer, the VM still exists), so `-k` packages may still be installing.
- For a VM that lives for one job, `create --no-upgrade` skips the OS
  updates at first boot, so it is ready in about half the time (not on Arch;
  the VM keeps its base image's packages), and `dcvm delete vm1 --yes --force`
  powers it off at once instead of giving it 10 seconds to shut down (a file
  still open on `/mnt/shared` can lose what was written to it). `--force`
  doesn't replace `--yes`.
- `--ttl` deletes the VM by itself (`90m`, `2h`, `3d`), so a crashed run leaves
  nothing behind. The reaper runs every 5 minutes and deletes protected VMs
  too. `dcvm ttl vm1 2h` renews it from now, `dcvm ttl vm1 off` removes it (unless
  an admin set `max_ttl`), `dcvm ttl vm1 --json` shows `{"name","expires"}`.
  Once the TTL has ended, `ttl`, `info` and `delete` still work; `start`,
  `stop`, `backup`, a `create` retry and the other commands on the VM are
  refused with `denied` (77) until you renew it with `dcvm ttl`.
  `exec`, `ssh`, `cp` and `relay` still reach a running VM until the reaper
  deletes it.
- A delete that was killed half way leaves the VM marked as being deleted:
  then only `delete` (which finishes it), `info`, `ttl` and `egress vm1`
  (which only shows it) work on it, other commands get `denied`, and `relay`
  and `wait` get `not-found`; `exec`, `ssh` and `cp` still reach it while it
  runs. The reaper
  finishes it after 5 minutes.
- `dcvm exec`, `dcvm ssh` and `dcvm cp` use your own SSH key (`~/.ssh`); dcvm
  creates one if you have none. `exec` joins its arguments into one remote
  command line, so quote it as one string. `cp` of a folder into a folder
  that already exists puts it inside; copy to a new path when you retry.
- With `--json`, stdout carries only the JSON result; progress, messages and
  errors go to stderr. Without `--json`, progress text goes to stdout too, so
  parse output only with `--json`.

## Stop, start and wait

    dcvm stop vm1 && dcvm start vm1 && dcvm wait vm1 --json

`stop` returns once the VM is off; exit 1 after 120 seconds means the guest
ignored the request, and `dcvm stop vm1 --force` powers it off. `start`,
`backup create` (it shuts a running VM down for the copy and starts it
again) and `backup restore` return before SSH answers and have no `--wait`:
follow them with `dcvm wait vm1`. Don't use `restart` before `wait`: the VM
stays running through the reboot, so `wait` can still answer from the boot
before it. `dcvm info vm1 --json` shows the steps in `readiness`: `running`,
`address`, `ssh`, `cloud_init` (null for ISO VMs and VMs made before 1.0,
which count as ready once SSH answers) and `ready`.

## Your own ssh, scp or rsync (relay)

    ssh -o ProxyCommand='dcvm relay vm1 %p' -o StrictHostKeyChecking=accept-new ubuntu@vm1 'uname -a'
    scp -o ProxyCommand='dcvm relay vm1 %p' ./app.tar.gz ubuntu@vm1:
    printf 'GET / HTTP/1.0\r\n\r\n' | dcvm relay vm1 80 | cat   # any port; stdout can't be a terminal

`dcvm relay <vm> [port]` connects stdin and stdout to a port of your own VM
(22 by default) through the dcvm service, for OpenSSH's `ProxyCommand`; it
finds the VM's address itself. The VM must be running with an address
(`dcvm wait vm1` first): relay doesn't wait, and exits 1 when it can't
connect. Its stdout must not be a terminal (exit 2), and it has no `--json`.
It ends with exit 1 (`not-found`) when the VM is deleted or handed to
another user, and exits 0 when the VM closes the connection.

Plain ssh keeps the VM's host key in `~/.ssh/known_hosts` under the name you
gave (`vm1`): `accept-new` trusts the first key the VM shows and refuses a
changed one. After you delete `vm1` and create it again, remove the old key
with `ssh-keygen -R vm1`. (`dcvm ssh`, `exec` and `cp` keep their own file.)

## Over SSH from another machine

An admin can give you an account on the host whose SSH logins run
`dcvm agent-shell`: it runs the `dcvm` command you send, and nothing else.

    ssh agent1@host dcvm whoami --json
    ssh agent1@host "dcvm create vm1 --ttl 2h -p 'pass word' --json"
    ssh agent1@host dcvm wait vm1 --json
    ssh agent1@host "dcvm exec vm1 -- 'cd project && make test'"
    tar c project | ssh agent1@host "dcvm exec vm1 -- tar x"           # copy in
    ssh agent1@host "dcvm exec vm1 -- tar c project/out" > out.tar     # copy out

- ssh joins its arguments with spaces, and agent-shell splits them again as
  `sh` would (quotes and backslashes), without expanding `$VAR`, `$(...)`,
  `~` or globs; `;`, `|` and `&&` are plain words, never a second command.
  Quote twice when the VM's command has its own quotes, as above. Scripts
  over 64 KiB go on stdin: `ssh agent1@host "dcvm exec vm1 -- bash -s" < script.sh`.
- `-p`, `-r` and `--tailscale-authkey` are moved into the environment, so
  `ps` on the host never shows them.
- Refused with `denied` (77): `cp` (copy with `exec` and `tar` instead),
  `create-iso`, `create -o <file.iso>`, `console`, `backup export`,
  `import`, `ssh-setup` and `troubleshoot`, `--base`, `network` other than
  `ports add|remove|show`, and admin commands. An empty command, one that
  doesn't start with `dcvm`, invalid UTF-8, over 64 KiB or with an
  unbalanced quote is `invalid-argument` (2).
- Your own ssh into a VM goes through the relay. The VM has the host
  account's key, not yours, so add yours first:

      ssh agent1@host "dcvm exec vm1 -- 'cat >> .ssh/authorized_keys'" < ~/.ssh/id_ed25519.pub
      ssh -o ProxyCommand='ssh -T agent1@host dcvm relay vm1 %p' -o StrictHostKeyChecking=accept-new ubuntu@vm1

- A dropped connection doesn't stop a running command; run the same
  `create` again and it returns the VM with `"created": false`.

## Operating systems (`-o`)

1 Debian 13, 2 Debian 12, 3 Debian 11, 4 Ubuntu 24.04 (default),
5 Ubuntu 22.04, 6 Ubuntu 20.04, 7 Arch Linux, 8 Kali Linux, 9 Fedora 44,
10 Fedora 45.
The login user is the OS name (`ubuntu`, `debian`, `archlinux`, `kali`, `fedora`),
or `-u` (lowercase). Packages on first boot: `-k nginx,docker.io`.

## Your own image (ISO)

    dcvm create-iso runner1 --iso ./runner.iso -u runner --uefi --ttl 4h --wait --json

The ISO must install itself (an unattended or autoinstall ISO) and set up
SSH with your public key for the user you name with `-u`; dcvm doesn't
configure the OS inside. The VM boots its disk, or the ISO while the disk is
empty, so the installer's reboot lands in the installed OS. `--wait` waits up
to 30 minutes for SSH. The JSON adds `"display"` (e.g. `vnc://127.0.0.1:1`) and
`"display_password"` to watch the installer. Without `-u`, `"user"` is null and `ssh`/`exec`/`cp` refuse.
Not over agent-shell: it opens a host file.

## Read state as JSON

    dcvm list --json          # [{"api","name","owner","state","ip","vcpus","memory_mb"}]
    dcvm info vm1 --json      # adds "user", "protected", "expires", "created", "shared", "egress", "readiness"
    dcvm whoami --json
    dcvm version --json       # {"api","version","extensions"}: check "extensions" for a feature

Every JSON object has `"api": 1`. A `--json` command that fails prints
`{"api":1,"error":{"code":"not-found","message":"..."}}` on stdout instead.
Only `create`, `create-iso`, `list`, `info`, `wait`, `delete`, `ttl`, `egress`,
`whoami` and `version` print JSON; any other command refuses `--json` (exit 2,
`invalid-argument`) and runs nothing. `extensions` in 1.0: `agent-shell`,
`dry-run`, `egress`, `relay`, `ttl`, `wait`; 1.0.1 adds `delete-force` and
`no-upgrade`.

## Other commands you may use on your own VMs

start, stop, restart (a VM name or --all; `stop <vm> --force` powers off a guest
that ignores shutdown), console, backup create|list|restore|delete|export,
protect / unprotect (refuses delete and restore), share / unshare (other users'
VMs may connect to it; by default only your own VMs reach each other), network ports add|remove|show
(forward SSH and HTTP from the host: the `host:port` it prints works from
other machines, not from this host itself, since the forwarding rules only
see connections arriving from outside; here use `dcvm exec`/`ssh` or the
VM's IP), network vnc enable|disable|status (VNC with a
password), egress, fix-lock. `backup list` prints backup IDs for people only; its
STABLE ID (`YYYYMMDD_HHMMSS`) doesn't change when other backups are deleted.
A `--json` form comes in 1.1.

## Exit codes

These stay the same through 1.x (error codes in brackets, as `--json` prints
them):

    0    success
    1    failed: no such VM of yours [not-found], name taken [exists], a VM
         that isn't running, `--wait` or `dcvm wait` timing out or the VM
         not running, a relay that can't connect [failed]
    2    bad argument or usage [invalid-argument]: fix the command
    69   libvirt is not answering [libvirt-unavailable]
    70   the dcvm service isn't running or failed [service-unavailable,
         internal], or is another version [version-mismatch]
    75   busy: another command holds the VM, another create is claiming
         the same --ip, or too many of your commands or relays are
         running [busy]; retry later
    77   not allowed, the VM's TTL has ended or its delete was interrupted,
         or over a limit [denied, quota-exceeded]
    130  interrupted [interrupted]

`dcvm exec` exits with the remote command's status, or 255 if SSH failed.

Retrying after a lost answer is safe. The same `create` again returns your
VM with `"created": false` (exit 0) instead of making a second one; the name
taken by another VM fails with `exists`, your own VM made with other options
or another password with `exists-different`. `dcvm delete vm1 --yes --json` of
a VM that is already gone prints `"deleted": false` and exits 0.

## Limits an admin sets

You see and change only your own VMs and backups. `delete`, and
`backup restore` over an existing VM, need `--yes` without a terminal;
without it they exit 2 (`invalid-argument`) and change nothing. Admins
(`dcvm-admin`) can do everything and have no limits. `/etc/dcvm/limits.conf`
may set, for all users or for you alone:

- `vms`, `vcpus`, `memory_mb`, `disk_gb` (your backups count too): going
  over one is `quota-exceeded` (77).
- `relays`: how many relays you may have open at once (8; the host allows
  32 in all); one more is `busy` (75).
- `max_ttl`: every VM of yours needs a TTL of at most this; a longer `--ttl`
  or renewal is `quota-exceeded` (77) and `dcvm ttl vm1 off` is refused.
- `default_ttl`: a VM you create, or restore as a new VM, without `--ttl`
  gets this TTL anyway; `expires` in the JSON shows it.
- `reserve_memory_mb`, `reserve_disk_gb`: a create, a restore as a new VM
  or a backup is refused with `quota-exceeded` when the host would keep
  less memory or disk free than this.
- `lan=no`: your VMs can't connect to the host's services or to private
  networks (DHCP, DNS and ping to 10.10.10.1 still work); `nfs=no`: they
  can't use the host's NFS share.
- `egress`: the widest egress your VMs may have, and the one they get
  without `--egress`.

Where a VM may connect past the host is its egress: `open` (anywhere, the
default), `none` (nothing past the host; DHCP, DNS and ping to 10.10.10.1
still work) or IPv4 networks such as `1.1.1.1,10.20.0.0/16`. Set it with
`create --egress` or later with `dcvm egress vm1 none` (`--json` gives
`{"name","egress"}`; it applies at once, also to running connections).
Wider than the admin's `egress` is refused with `quota-exceeded`.
`--tailscale-authkey` needs `open`. A VM limited from its first boot can't
reach its package mirrors, so its first-boot setup may never be marked
done and `dcvm wait` then exits 1 at its timeout although SSH works. To
install packages and then close a VM:

    dcvm create vm1 --ttl 2h -k nginx --json && dcvm wait vm1 && dcvm egress vm1 none
