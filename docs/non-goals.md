# What dcvm will not become

dcvm runs throwaway and long-lived Linux VMs on one host, for people and for
agents, with plain libvirt underneath. The things below are out of scope. A
feature request for one of them gets this page as its answer; a change that
needs one is better built on top of dcvm, or with another tool.

| Not in dcvm | Why | Instead |
| :---------- | :-- | :------ |
| Scheduling or placing VMs across several hosts, live migration | dcvm is one host's VM manager; spreading VMs over hosts needs a cluster manager | Run dcvm on each host and choose the host yourself, or use a cluster manager (Proxmox VE, OpenStack, Kubernetes with KubeVirt) |
| A networking stack of its own beyond libvirt networks and the host firewall | libvirt's NAT network and iptables port forwards already cover one host; more would be a second network product to secure | libvirt networks, `dcvm network ports`, the host's firewall |
| An internal job queue | A queue inside dcvm would hide failures and hold state between commands; every dcvm command does one thing and exits with its status | The caller is the queue: a CI system, an agent's loop, or a shell script retries on exit 75 (`busy`) |
| Memory-snapshot cloning and warm pools of running VMs | They need memory snapshots, and idle VMs that hold memory and addresses while nobody uses them | `dcvm create` on a qcow2 overlay returns in seconds once the image is downloaded; `--wait` returns once SSH answers |
| An HTTP API with OAuth/OIDC, or an mTLS PKI | A network API would put the root-owned boundary on the network and bring an identity system to run | The local socket with the kernel's caller identity; remote callers log in over SSH with an account in the `dcvm` group |
| SNI or domain-name egress filtering | Filtering by name needs a proxy that inspects TLS, which dcvm would have to run and keep correct | Filter by address in the host firewall, or put a proxy in front of the VMs yourself |
| virt-v2v or Windows driver injection for foreign images | Converting images from other hypervisors is its own product | Convert with virt-v2v first, then install from an ISO with `dcvm create-iso` |
| Agent state that outlives a VM's TTL | A TTL is a promise that nothing is left behind; keeping data past it would break that | Copy results out before the TTL ends (`dcvm cp`), back the VM up (`dcvm backup create`), or renew the TTL (`dcvm ttl`) |
| A GUI, or a plugin system | A GUI and plugins are each a second interface to keep stable and secure | virt-manager works on every dcvm VM; scripts build on the commands and `--json` ([Compatibility](compatibility.md)) |

These are decisions for 1.x. Changing one would need a design discussed in an
issue first, and would come in a major release if it touched the stable
surfaces in [Compatibility](compatibility.md).
