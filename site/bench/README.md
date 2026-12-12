# Benchmarks

`run.sh` times dcvm against Multipass, Vagrant with vagrant-libvirt, plain
`virt-install` with a cloud-init seed, and Docker, on one host. It writes
every run to `results/<date>-<host>.json`. The website reads the newest file
in `results/` at build time and draws its charts from it; nothing on the page
is typed in by hand.

`results/0000-00-00-placeholder.json` has every measured value set to `null`
and `"placeholder": true`. The charts show "Not measured yet" while it is the
newest file.

## What it measures

| Metric | How |
| :- | :- |
| Time to a usable VM | From the start of the create command until `ssh -o BatchMode=yes <vm> true` succeeds, tried every 0.5 seconds once the create command has returned. |
| Create command returns | Wall time of the create command alone. |
| Delete | Wall time of the delete command, until nothing of the VM is left. |
| Extra disk per VM | Growth of the tool's storage folder (`du -sb`) when a second identical VM is created, measured after both VMs finish first boot (`cloud-init status --wait`). |
| Idle manager memory | Resident memory (`ps -o rss`) of the tool's own processes with no VM and no command running. libvirt's daemons are counted once, separately, because every libvirt tool needs them. |
| Agent loop length | Non-blank lines of `loops/<tool>.sh`: create, wait, run a test, read its status, delete. |

The SSH check finds the VM's address with the tool's own command (`dcvm info`,
`multipass info`, `vagrant ssh-config`, `virsh domifaddr`), as an agent
would, and that time counts. Times are in seconds; MB means 2^20 bytes.

Docker is timed the same way, with `docker run -d ubuntu:24.04 sleep infinity`
as the create command and `docker exec <container> true` in place of SSH. Each
Docker run also times `docker run --rm ubuntu:24.04 true` on its own
(`oneshot_s`, recorded only for containers). The site shows Docker only next
to the other approaches, never on the VM charts.

## The same job for every tool

- Ubuntu 24.04 cloud image, 2 vCPUs, 2 GB of memory, each tool's default disk,
  no extra packages, NAT network, login with an SSH key.
- dcvm: `dcvm create <vm> -f -o 4 -c 2 -m 2048 --json`, without `--wait`, so
  the create time is the command's own; the key is root's `~/.ssh/id_rsa`,
  which dcvm puts in the VM. dcvm upgrades the VM's packages on first boot by
  default, and the disk is measured after that.
- Multipass: `multipass launch 24.04 --cpus 2 --memory 2G`, logged in with
  Multipass's own key.
- Vagrant: a generated `Vagrantfile` for the `cloud-image/ubuntu-24.04` box
  with the libvirt provider. The `/vagrant` synced folder is turned off: the
  other tools share no folder, and it would use NFS. The box update check
  stays on, as it is by default: each `vagrant up` checks online
  whether the box has a newer version, and that check counts in its
  create time.
  Before the warm-up, `run.sh` adds the box's amd64 libvirt build itself if
  the box is missing: Vagrant before 2.4, as packaged by Debian and Ubuntu,
  ignores box architectures and can fetch the arm64 build instead.
- virt-install: a qcow2 overlay on `noble-server-cloudimg-amd64.img` from
  cloud-images.ubuntu.com and a NoCloud seed made with `genisoimage`, on
  libvirt's `default` network.
- Each tool runs once untimed first, so every image and box is downloaded and
  every daemon has started. Then each round runs every tool once, in a new
  random order, with `sync` and a 10-second pause between runs. 5 rounds by
  default.
- A run counts only if create, the SSH check and delete all succeed. The site
  shows the median and the range of the runs that counted and says how many
  failed; a tool whose runs all failed comes last, without a bar.
- The results record the host (CPU, memory, disk, OS, kernel) and each tool's
  version and image.

## Run it

On the benchmark host, as root, with no other VMs running:

```bash
cd site/bench
bash run.sh --dry-run --runs 1    # prints every command it would run; changes nothing
bash run.sh                       # about an hour on an HDD
bash run.sh --tools dcvm,docker --runs 3 --out /tmp/try.json
```

The host needs dcvm, Multipass (snap), Vagrant with the vagrant-libvirt plugin,
`virt-install`, `genisoimage`, `qemu-img`, Docker, `jq` and `curl`; libvirt's
`default` network must be active for virt-install. `run.sh` checks all of this
and stops with a message before it creates anything.

It refuses to start while other VMs run or while machines named `bench-*` are
left from an earlier run. It names everything it creates `bench-<tool>-<n>`
and deletes only those: at the end of each run, and again on exit if a run
fails or you press Ctrl-C. If a delete fails, it stops, so a leftover VM can't
slow the runs after it. It never runs `dcvm uninstall`. Tool output goes to
`results/<date>-<host>.log` and each finished run, as one JSON line, to
`results/<date>-<host>.runs.log`; neither is committed. When a run stops
early, the finished runs stay in that file.

Afterwards, remove what the tools left behind if the host should go back to
how it was: `multipass` (snap), the Vagrant box
(`vagrant box remove cloud-image/ubuntu-24.04`) and its volume in
`/var/lib/libvirt/images`, the `vagrant-libvirt` network,
`/var/lib/libvirt/images/dcvm-bench` and the `ubuntu:24.04` Docker image.

## The agent loops

`loops/` holds the shortest script for each tool that an agent would run to
create a machine, wait for it, run a test (`uname -a` stands in for one), read
its exit status and delete the machine. They assume what a set-up account
already has: `DCVM_PASSWORD` for dcvm, an SSH key in `~/.ssh` for
virt-install. `run.sh` copies each script and its line count into the results.
