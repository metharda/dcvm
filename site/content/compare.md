# Comparing dcvm with Multipass, Vagrant, virt-install and Docker

dcvm builds ready Linux VMs on a single KVM/libvirt host in one command, for
people and for AI agents, without giving callers root. This page compares it
with the tools people reach for on the same machine—Multipass, Vagrant with
`vagrant-libvirt`, plain `virt-install`, Docker containers, Firecracker
microVMs and cloud VMs—using measured runs and documented capabilities.

See also the [interactive charts on the website](https://metharda.github.io/dcvm/#compare),
[how the benchmark is run](../bench/README.md), and
[What dcvm will not become](../../docs/non-goals.md).

## Measured VM benchmark

All five tools were measured on one machine (`node4`: Intel Core i7-10700F,
15.6 GB RAM, NVMe SSD, Debian 13, kernel `6.12.107+deb13-amd64`), creating an
Ubuntu 24.04 guest with 2 vCPUs and 2 GB RAM across 5 randomized rounds with
images downloaded beforehand. Values below are medians from
[2026-12-12-node4.json](../bench/results/2026-12-12-node4.json).

| Tool | Time to usable shell | Create returns | Delete | Extra disk per VM | Idle daemon memory | Script lines |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **dcvm 1.0.0** | **18.00 s** | 3.84 s | 9.76 s | 1618.4 MB | **0 MB** | 5 |
| **Multipass 1.17.2** | 25.21 s | 24.80 s | 0.45 s | 1139.4 MB | 454.0 MB | 5 |
| **Vagrant (`vagrant-libvirt`)** | 19.79 s | 18.78 s | 2.17 s | 55.2 MB | **0 MB** | 7 |
| **`virt-install` 5.0.0** | 12.96 s | 1.38 s | 0.34 s | 50.7 MB | **0 MB** | 13 |
| **Docker 26.1.5** *(container)* | 0.27 s | 0.19 s | 0.14 s | 74.6 MB | 103.8 MB | 1 |

*(On a KVM host, `libvirtd` itself uses 39.9 MB RSS, shared by dcvm, Vagrant
and `virt-install`.)*

### Why the numbers differ

- **Usable time:** dcvm reaches an SSH shell faster than Multipass (18.00 s vs
  25.21 s) and slightly ahead of `vagrant-libvirt` (19.79 s), with zero idle
  daemon memory (`0 MB` vs Multipass's `454 MB`).
- **Extra disk per VM:** dcvm upgrades the guest's packages on first boot by
  default, so its overlay grows to `1618.4 MB`; Vagrant and `virt-install`
  leave the base image's packages untouched.
- **Delete time:** `dcvm delete` shuts the guest down cleanly and updates the
  bridge network filters (`nwfilter`) and DHCP reservation so other owners'
  VMs stay isolated; `virt-install` and Multipass only force-destroy and unlink.
- **Line count:** `virt-install` is faster when scripted by hand, because it
  does not wait for SSH, scrub the cloud-init seed, isolate owners on the
  bridge, or clean up after a TTL; writing that plumbing yourself takes more
  than twice as much code.

## Feature comparison

| Capability | dcvm | Multipass | Vagrant (`vagrant-libvirt`) | `virt-install` | Docker |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Use without root or sudo** | Yes (`dcvm` group, [not root-equivalent](../../docs/users.md#roles)) | Yes (shared daemon passphrase) | Partial (`qemu:///session`) | Partial (`qemu:///session`) | Partial (rootless opt-in; `docker` group is root-equivalent) |
| **Isolation between users' machines** | Yes ([per-owner visibility + bridge `nwfilter`](../../docs/security.md#isolation-between-vms)) | No (daemon access controls every VM) | Not documented | Not documented | No (shared daemon is root-equivalent) |
| **Auto-delete after a TTL** | Yes ([`--ttl 2h`](../../docs/usage.md#time-to-live)) | No | No | No | No (`--rm` waits for process exit) |
| **JSON output across commands** | Yes ([`--json`](../../docs/compatibility.md#json-output)) | Partial (`list`, `info`) | No (CSV-like lines) | No | Yes (`--format json`) |
| **Stable documented exit codes** | Yes ([guaranteed in 1.x](../../docs/compatibility.md#exit-statuses)) | Partial (`75` on timeout) | Not documented | Not documented | Partial (`125`–`127`) |
| **Safe to retry create and delete** | Yes ([idempotent retries](../../docs/compatibility.md#retries)) | Not documented | Not documented | Not documented | Not documented |
| **Waits until the VM is ready** | Yes ([`create --wait`, `dcvm wait`](../../docs/usage.md#waiting-until-a-vm-is-ready)) | Yes (`launch`) | Yes (`vagrant up`) | No (`--noautoconsole`) | No (`-d`) |

## VMs vs containers, microVMs and cloud VMs

Containers start in fractions of a second (`0.27 s` for Docker on the same
machine) because there is no kernel or operating system to boot. Firecracker
microVMs boot a minimal kernel and custom rootfs to `/sbin/init` in under
125 ms. A full KVM virtual machine via dcvm is the right choice when a
developer or AI agent needs:

- **Its own Linux kernel** rather than sharing the host's kernel
  ([Base images](../../docs/base-images.md#why-this-matters)).
- **A full Linux distribution with systemd** across ten cloud images—Debian,
  Ubuntu, Arch Linux, Fedora and Kali—or any installer ISO
  ([Agent guide](../../lib/agents.md#operating-systems--o)).
- **Docker inside the sandbox** without `--privileged` on the host
  ([`-k docker`](../../docs/usage.md#service-setup-for--k-packages)).
- **Multi-user and agent isolation on one machine** without an AWS account,
  cloud egress bills, or handing out `sudo`
  ([Users and agents](../../docs/users.md)).

## When to pick another tool

- Pick **Docker / Podman** when you need sub-second startup and a shared host
  kernel is acceptable.
- Pick **Firecracker** when you are building a multi-tenant microVM platform
  and can maintain custom kernels and root filesystems.
- Pick **Multipass** if you need macOS or Windows support alongside Linux on a
  single-user workstation.
- Pick **Vagrant** if your team already standardizes on `Vagrantfile`
  workflows across VirtualBox, VMware and libvirt.
- Pick **Proxmox VE, Incus or KubeVirt** when you need clustering, live
  migration across hosts, or a web UI ([Non-goals](../../docs/non-goals.md)).
