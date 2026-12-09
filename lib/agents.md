# dcvm for agents

dcvm runs KVM virtual machines on this host. You can create a VM, use it over
SSH and delete it, without root. Your account must be in the `dcvm` group
(`dcvm whoami` shows your role).

## Test something in a fresh VM

    dcvm create vm1 -o 4 --ttl 2h --wait --json     # stdout: {"api","name","state","ip","user","expires","egress","ready","display_password","created"}
    dcvm cp ./project vm1:/home/ubuntu/project
    dcvm exec vm1 -- 'cd project && make test'      # exits with the command's status
    dcvm delete vm1 --yes

- Set the password in `DCVM_PASSWORD`; `-p` works too, but other users can see
  it in `ps`. Without a terminal dcvm never asks questions: a missing value is
  an error that names the option, and defaults are used for the rest.
- `--wait` returns once SSH accepts connections, with `"ready":true`; you can
  log in then, but packages from `-k` may still be installing. This waits for
  them (and for the rest of dcvm's first-boot setup):

      dcvm wait vm1 --json      # exit 0 when ready; the info object, once

  It exits 1 after `--timeout` seconds (default 600, at most 3600) or at
  once when the VM is shut off or crashed, printing the info object with
  `"readiness":{...,"ready":false}`; nothing is changed or locked. If SSH
  doesn't answer within 10 minutes `create --wait` exits 1 with
  `"ready":false`; the VM still exists. A VM that is shut off or crashed
  makes `--wait` fail at once the same way: start it first.
- `--ttl` deletes the VM by itself (`90m`, `2h`, `3d`), so a crashed run leaves
  nothing behind. The reaper runs every 5 minutes and deletes protected VMs
  too. `dcvm ttl vm1 2h` renews it from now, `dcvm ttl vm1 off` removes it (unless
  an admin set `max_ttl`), `dcvm ttl vm1 --json` shows `{"name","expires"}`.
  Once the TTL has ended, `ttl`, `info` and `delete` still work; `start`,
  `stop`, `backup`, a `create` retry and the other commands on the VM are
  refused with `denied` (77) until you renew it with `dcvm ttl`.
  `exec`, `ssh` and `cp` still reach a running VM until the reaper deletes it.
- `start`, `backup create` (it shuts a running VM down for the copy and
  starts it again) and `backup restore` return before SSH answers and have
  no `--wait`. Follow them with `dcvm wait vm1`. `restart` keeps the VM
  running through the reboot, so `wait` can still answer from the boot
  before it: use `dcvm stop vm1`, `dcvm start vm1`, then `dcvm wait vm1`.
  `stop` returns once the VM is off; exit 1 after 120 seconds means the
  guest ignored the request: `dcvm stop vm1 --force` powers it off.
  `dcvm info vm1 --json` shows the steps in `readiness`: `running`,
  `address`, `ssh`, `cloud_init` (null for ISO VMs and VMs made before 1.0,
  which count as ready once SSH answers) and `ready`.
- `dcvm exec`, `dcvm ssh` and `dcvm cp` use your own SSH key (`~/.ssh`); dcvm
  creates one if you have none. `exec` joins its arguments into one remote
  command line, so quote it as one string. `cp` of a folder into a folder
  that already exists puts it inside; copy to a new path when you retry.
- With `--json`, stdout carries only the JSON result; progress, messages and
  errors go to stderr. Without `--json`, progress text goes to stdout too, so
  parse output only with `--json`.

## Operating systems (`-o`)

1 Debian 13, 2 Debian 12, 3 Debian 11, 4 Ubuntu 24.04 (default),
5 Ubuntu 22.04, 6 Ubuntu 20.04, 7 Arch Linux, 8 Kali Linux, 9 Fedora 44.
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

## Read state as JSON

    dcvm list --json          # [{"api","name","owner","state","ip","vcpus","memory_mb"}]
    dcvm info vm1 --json      # adds "user", "protected", "expires", "created", "shared", "egress", "readiness"
    dcvm whoami --json
    dcvm version --json       # {"api","version","extensions"}: check "extensions" for a feature

Every JSON object has `"api": 1`. A `--json` command that fails prints
`{"api":1,"error":{"code":"not-found","message":"..."}}` on stdout instead.
Only `create`, `create-iso`, `list`, `info`, `wait`, `delete`, `ttl`, `egress`,
`whoami` and `version` print JSON; any other command refuses `--json` (exit 2,
`invalid-argument`) and runs nothing.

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
         not running [failed]
    2    bad argument or usage [invalid-argument]: fix the command
    69   libvirt is not answering [libvirt-unavailable]
    70   the dcvm service isn't running or failed [service-unavailable,
         internal], or is another version [version-mismatch]
    75   busy: another command holds the VM, or another create is claiming
         the same --ip [busy]; retry later
    77   not allowed, the VM's TTL has ended, or over a quota [denied,
         quota-exceeded]
    130  interrupted [interrupted]

`dcvm exec` exits with the remote command's status, or 255 if SSH failed.

Retrying after a lost answer is safe. The same `create` again returns your
VM with `"created": false` (exit 0) instead of making a second one; the name
taken by another VM fails with `exists`, your own VM made with other options
or another password with `exists-different`. `dcvm delete vm1 --yes --json` of
a VM that is already gone prints `"deleted": false` and exits 0.

## Limits

Each user has quotas (VMs, vCPUs, memory, disk; `/etc/dcvm/limits.conf`). A
VM you create or restore without `--ttl` may get a TTL anyway (`default_ttl`):
`expires` in the JSON shows it. A create, a restore as a new VM or a backup can
also be refused with `quota-exceeded` when the host keeps memory or disk free
for itself (`reserve_memory_mb`, `reserve_disk_gb`). An admin may also have closed your VMs off from the host's services and private
networks (`lan=no`: DHCP, DNS and ping to 10.10.10.1 still work) and from the
NFS share (`nfs=no`).

Where a VM may connect past the host is its egress: `open` (anywhere, the
default), `none` (nothing past the host; DHCP, DNS and ping to 10.10.10.1
still work) or IPv4 networks such as `1.1.1.1,10.20.0.0/16`. Set it with
`create --egress` or later with `dcvm egress vm1 none` (`--json` gives
`{"name","egress"}`; it applies at once, also to running connections). An
admin may cap it (`egress` in limits.conf): without `--egress` your VMs get
the cap, and wider values are refused with `quota-exceeded`. A limited VM
can't install packages from the internet: create it `--egress open --wait`,
`dcvm wait` for its setup, then `dcvm egress vm1 none`. `--tailscale-authkey`
needs `open`. You see and change only your own VMs and backups. `delete`, and `backup restore` over
an existing VM, need `--yes` without a terminal; without it they exit 2
(`invalid-argument`) and change nothing. Admins (`dcvm-admin`) can do
everything.
