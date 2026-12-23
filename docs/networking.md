# Networking Guide

This guide explains DCVM networking and how to operate it.

## Overview
- Default libvirt NAT network: name `datacenter-net`, bridge `virbr-dc`, CIDR `10.10.10.0/24`.
- Host IP on the bridge: `10.10.10.1`.
- DHCP range: `10.10.10.10` – `10.10.10.200` (dnsmasq, run by libvirt).
  dnsmasq hands out leases by MAC and ignores the DHCP client-id
  (`dhcp-ignore-clid`), so a VM can no longer get and use several addresses
  by sending different client-ids. Networks created before 1.0 get the
  option in their saved config at `self-update`, so it applies from the
  network's next start (a reboot): restarting the network would cut every VM
  off. It needs dnsmasq 2.81 or later; with an older one (Ubuntu 20.04
  without updates) dcvm leaves it out and warns; after a dnsmasq upgrade,
  `sudo dcvm self-update --force` adds it.
- VMs reach the internet through NAT on the host. Nothing outside the host
  can reach a VM until you [forward a port](#port-forwarding).
- VMs of different owners can't reach each other; a user's own VMs can
  ([Isolation between owners](#isolation-between-owners)).
- An admin can keep users' VMs off the host's services, private networks and
  the NFS share ([Host, LAN and NFS](#host-lan-and-nfs)).

See also: [Architecture](architecture.md#networking) ·
[Security](security.md#network-exposure)

## Static IP Configuration

VMs can be configured with static IP addresses during creation. The static IP must be within the network subnet.

### Creating VM with Static IP

**Interactive Mode:**
```bash
dcvm create myvm
# During interactive prompts, select "y" for static IP
# Enter an IP like 10.10.10.50
```

**Force Mode:**
```bash
dcvm create myvm -f -p password123 --ip 10.10.10.50
```

### Static IP Requirements
- IP must be in the configured subnet (default: `10.10.10.0/24`)
- Valid range: `10.10.10.2` - `10.10.10.254`
- `10.10.10.1` is reserved for the gateway
- `10.10.10.255` is the broadcast address
- dcvm reserves the address for the VM's MAC in the network's DHCP
  (`ip-dhcp-host`), so dnsmasq never hands it to another VM, also inside the
  DHCP range; `dcvm delete` removes the reservation. VMs created by older
  versions have no reservation: prefer addresses outside the DHCP range (`.2`-`.9` or
  `.201`-`.254`) for them.
- While a create is claiming an address, another create naming the same one
  is refused; run it again once the first is done.

### Custom ISO VMs
For custom ISO installations, static IP is noted during creation but must be configured manually inside the VM during OS installation.
Set the same address you gave with `--ip`: the VM's network filter lets it
use only that address, or one the host's DHCP leased to it. A guest
configured by hand without `--ip` has no network; use DHCP in it instead.

## Isolation between owners

Every VM's network card carries the same libvirt network filter,
`dcvm-shared`, which holds the VM to its own MAC and IP (dcvm's five filters
are all named `dcvm-*`; `virsh nwfilter-dumpxml dcvm-shared` shows it. Don't
run `virsh nwfilter-list` while VMs start: on libvirt 8.2 and later it can
deadlock libvirt, see [Troubleshooting](operations.md#troubleshooting)).
Who may reach whom is decided by dcvm's nftables tables, `inet dcvm` and
`bridge dcvm` (since 1.0.1; 1.0.0 kept each owner's peers in the filters).
With them:

| From \ to | the host | own VMs | other owners' VMs | a shared VM |
| :--- | :--- | :--- | :--- | :--- |
| a VM | yes (host firewall decides); DHCP, DNS and ping only for a user's VM with `lan=no` | yes | no (not even ARP) | yes |
| a shared VM | yes | yes (its owner's) | only replies to their connections | yes |
| the host, port forwards | | yes | yes | yes |

Root's VMs are one owner; each admin and each user is another. Every VM is
also held to its own MAC and IP (from `--ip`, else from its DHCP lease),
receives only frames addressed to its own MAC plus broadcasts and
multicasts, and everything but IPv4 and ARP is dropped, IPv6 included.
Broadcasts and multicasts from other VMs reach a private VM only from its
owner's VMs, and a shared VM from every VM.

```bash
dcvm share web       # every user's VMs may connect to web
dcvm unshare web     # only its owner's again (the default)
dcvm create web -f -p "$VM_PASSWORD" --shared
```

`dcvm info <vm>` shows whether a VM is shared (`"shared"` in `--json`).
Every change (`create`, `delete`, `share`, `unshare`, `restore`, an owner
change) works out dcvm's tables for all VMs and loads them as one batch, one
change at a time; changes that queue up behind a running one are applied
together. Since 1.0.1 no change touches another VM's filter, so the owner's
other VMs, and everyone else's, go on without a pause. Connections that other users' VMs opened to a shared VM
end when it is unshared. A private VM's broadcast ARP requests reach only its
owner's VMs, the shared VMs and the host. A shared VM's broadcast ARP
requests reach its owner's VMs, the other shared VMs and the host as broadcasts; a request for
another owner's private VM goes, as unicast, only to the VM that holds the
address asked for, so that VM answers at once and other owners' VMs never see
the request. dcvm takes each VM's address from its static IP or its DHCP
lease whenever it updates its tables (`create`, `delete`, `share`,
`unshare`, `restore`, an owner change, `sudo dcvm doctor --fix`), when
`dcvm wait` sees the VM's address, and otherwise within 5 minutes, when
`dcvm-reaper.timer` finds a lease the tables don't have yet. A VM that
got its lease since then isn't known yet, and one whose address went to
another VM since then is asked in its place: when a shared VM that restarted
or emptied its neighbour table first replies to another owner's VM it doesn't
know, the reply waits until that VM checks the shared VM's MAC again by
unicast ARP: about a minute, and up to about two, long enough for a
connection attempt to time out. `sudo dcvm doctor --fix` ends the wait at
once. If nft refuses dcvm's table, or the VM's own
filter can't be updated, `share`, `unshare` and `egress` fail (exit 1) but keep the
choice: the next update of the tables (anyone's `create`, `share` or
`restore`, running the command again, or `sudo dcvm doctor --fix`) applies
it. When only other VMs' filters fail, the command succeeds with a warning
(admins see those VMs' names). While nft refuses the table and no table of
1.0.1 or later is loaded, dcvm leaves VMs on 1.0.0's filter, and new VMs on
`dcvm-new`, as only those filters then keep owners apart.

A running VM's filter changes only when it gets its first one (a new or
restored VM, a VM still on 1.0.0's filter) or the address dcvm pinned in it
changes or expires. While libvirt swaps it, dcvm's `bridge dcvm` table holds
the VM's port to its own MAC and the address dcvm knows for it, so its
traffic goes on. When dcvm knows no address for it, the table drops that
VM's traffic instead, for as long as libvirt
needs: from about a second to tens of seconds, depending on libvirt and the
host (about 25 seconds on a Fedora host whose reverse DNS lookups time out).
The guest keeps its link and its DHCP lease. Without dcvm's tables its network link is down instead; a
link that was already down (cut by an admin or by `dhcp renew`) stays
down.

Since 1.0.1 each VM's network port has a fixed name: `dc`, ten hex digits
from a hash of the VM's UUID, and the NIC's number (`dc1a2b3c4d5e0` for the
first). dcvm writes it into the VM's saved configuration, and the VM uses it
from its next start, so dcvm's tables list the port before the VM runs; a VM
started before then keeps libvirt's `vnet` name until it is stopped and
started. Routed traffic of every VM passes the host's own FORWARD rules
(Docker's `DOCKER-USER`, ufw); with 1.0.0's filter, only shared VMs' traffic
did.

**Requirements.** libvirt's nwfilter driver with its standard filters
(`clean-traffic`; package `libvirt-daemon-config-nwfilter` on Debian, Ubuntu
and Fedora), `ebtables`, and bridge filtering on dcvm's bridge:
`/sys/class/net/virbr-dc/bridge/nf_call_iptables` set to 1. A udev rule,
`/etc/udev/rules.d/90-dcvm-bridge.rules`, sets it each time the bridge is
created (boot, `virsh net-start`, `dcvm network restart`) by running
`/etc/dcvm/bridge-netfilter`; the installer, `self-update` and
`dcvm doctor --fix` also set it on the bridge that is up. Only root may be
able to change that script and its folder, as udev runs it as root: doctor
reports a folder or script owned by another user, writable by a group or
others, or a symlink. The script also loads `br_netfilter` if nothing has.
Loading it turns the host-wide switches (`net.bridge.bridge-nf-call-iptables`,
`-ip6tables`, `-arptables`) on, which would send every bridge's traffic
through iptables; when it was dcvm that loaded the module, the script turns
them back off, unless the host's own sysctl.d sets them. When something else
loaded it first (Docker does, and sets `bridge-nf-call-iptables=1` itself),
dcvm leaves them alone. The script also turns STP, link-local MAC learning
and multicast snooping off on the bridge, so a guest's BPDUs, link-local
frames or IGMP queries can't steer it (since 1.0.1; the network is saved
with `stp='off'`, and the update writes that into an existing network's
saved configuration). When the bridge is created and
`/etc/dcvm/isolation.nft` is missing or nft refuses it, the script loads a
table that drops all traffic between VMs instead, until `dcvm-boot.service`
loads the real one. Without bridge filtering the address checks and
dcvm's `bridge dcvm` table still work, but `inet dcvm` doesn't see traffic
between VMs: a shared VM could then open connections to other owners' VMs,
and a VM's DHCP offers would reach its owner's VMs and the shared VMs. `sudo dcvm doctor` checks all of it
("VM isolation") and `--fix` sets it up and re-applies every VM's filter.
libvirt checks only the host-wide switch, so its journal may say "To enable
iptables filtering for the VM do 'echo 1 >
/proc/sys/net/bridge/bridge-nf-call-iptables'": that is expected, and don't
follow it, as it sends every bridge of the host through iptables.
`br_netfilter` is deprecated upstream, but dcvm's own `inet dcvm` table
sees traffic between VMs only through it, and libvirt's filters stay on
their iptables backend (`firewall_backend = "iptables"` in
`/etc/libvirt/nwfilter.conf` where libvirt ships that file with the setting
commented out). The tables need the `nftables` package; without it create
and restore refuse new VMs.
`self-update --revert` to 0.9 and `uninstall` remove the rule and the script,
delete dcvm's nftables tables with their file
`/etc/dcvm/isolation.nft` and the drop-in
`/etc/systemd/system/nftables.service.d/dcvm.conf`, and set the bridge's flag
back to 0. Every `self-update --revert` also drops dcvm's port names from the
VMs' saved configurations, as versions before 1.0.1 let libvirt pick them.
If the nwfilter package or `ebtables` is missing, the installer,
`self-update` and `doctor --fix` leave every VM as it is and name the
packages to install. They do the same, saying libvirt is not answering,
while libvirt does not answer; after restarting libvirt, the installer and
`self-update` first wait up to 5 minutes for it, and say once that they are
waiting, as a restarted libvirt answers only once it applied every VM's filter again.
If anything deletes dcvm's tables, `dcvm-reaper.timer` loads them again from
`/etc/dcvm/isolation.nft` within 5 minutes, and it updates them for VM ports
and addresses that came after the last update.

**Upgrading from 0.9.** `dcvm self-update` puts every existing VM under its
filter, running VMs included, without a restart. A running guest on DHCP
keeps the address the host leased it: its filter gets that address until
the VM's next start, or until a later filter change finds that lease
expired, so libvirt needn't learn it. Only a guest with no known
lease has its link cut for 5 seconds so that it asks for one (a guest whose
DHCP client ignores that, such as ifupdown's dhclient on Debian 11, has no
network until its lease renews or it restarts). A VM whose guest set its
address by hand (not from `--ip`) loses its network then. Either switch the
guest to DHCP, or record the address it uses (outside the DHCP range,
`.2`-`.9` or `.201`-`.254`) and re-apply the filters:

```bash
echo 'IP="10.10.10.5"' | sudo tee /srv/datacenter/config/network/<vm>.conf
sudo chmod 600 /srv/datacenter/config/network/<vm>.conf
sudo dcvm doctor --fix
```

**Upgrading from 1.0.0.** `dcvm self-update` to 1.0.1 moves every VM from
1.0.0's `dcvm-private` to `dcvm-shared`, running VMs without a restart:
while libvirt swaps the filter, the VM's port stays held to its MAC and its
leased address, and the new filter starts with that address, so the VM's
traffic doesn't pause. It also gives each VM its fixed port name, used from
the VM's next start, and turns STP off in the network's saved configuration
and on the running bridge. `dcvm doctor` names a VM still on 1.0.0's filter
(its peer list is no longer updated, so it keeps out its owner's VMs created
since), and `--fix` moves it.

**When a VM has no network.** A new or restored VM starts on the filter
`dcvm-new`, which drops everything, until dcvm gives it `dcvm-shared`. If that
failed (dcvm says so), `sudo dcvm doctor --fix` repairs it.
`virsh dumpxml <vm> | grep -A12 filterref` shows a VM's filter and its
parameters: `IP` or `CTRL_IP_LEARNING=dhcp`, and the host's address, MAC and subnet. Who
may reach whom is kept in dcvm's bridge table (`sudo nft list set bridge
dcvm <set>`): `shared` holds the shared VMs' MACs, `peers` the pairs of MACs
of one owner, `ports` and `port_mac` each VM port and the MAC it is held to,
`shared_ports` and `peer_ports` which ports receive whose broadcasts, and
`known_ip` and `mac_ip` each VM address dcvm knows and its MAC. The counters
in `sudo nft list chain bridge dcvm arp_vm` and `group_vm` count the unicast
and the broadcasts and multicasts they dropped;
`sudo nft list map bridge dcvm vm_mac` lists, for each shared VM, the other
owners' VMs' addresses it sends that VM's ARP requests to.

## Host, LAN and NFS

Two keys in `/etc/dcvm/limits.conf`, also per user as `user.<name>.lan` and
`user.<name>.nfs`, decide what users' VMs may reach besides the internet and
their own owner's VMs. Both are `yes` by default; root's and admins' VMs are
always open, and a VM whose owner has no account any more follows the global
keys.

| Key | With `no`, a user's VMs |
| :-- | :---------------------- |
| `lan` | Can't open connections to the host (any of its addresses: `10.10.10.1`, its LAN, public or Tailscale address) except DHCP, DNS to `10.10.10.1` and ping to `10.10.10.1`, nor to private (`10/8`, `172.16/12`, `192.168/16`), CGNAT (`100.64/10`, Tailscale), link-local (`169.254/16`, cloud metadata), `0/8`, `127/8`, `192.0.0/24`, `198.18/15`, multicast and `240/4` addresses |
| `nfs` | Can't reach the host's ports 111 and 2049 (TCP and UDP, in any state), and new VMs get no NFS mount in their user-data, which would otherwise hold up first boot for minutes. With `nfs=yes` and `lan=no`, NFSv4 to `10.10.10.1:2049` works |

```ini
lan=no
nfs=no
user.alice.lan=yes
```

A closed VM's TCP connection is reset (connection refused) and other traffic
gets an ICMP "administratively prohibited", at once, so tools fail fast
instead of timing out. What keeps working: the internet, replies
to connections the host opened (`dcvm ssh`, `exec`, `cp`, backups' SSH, the
storage check), port forwards from outside, and the user's VMs among
themselves (VM-to-VM traffic follows [Isolation between
owners](#isolation-between-owners)). DNS still resolves LAN names; the VM
just can't connect to them.

The policy follows the VM's owner at each refresh of the filters (`create`,
`restore`, `delete`, `share`, `owner`, `user add`/`remove`, `sudo dcvm
doctor --fix`). After editing `limits.conf`, run `sudo dcvm doctor --fix`;
until then `dcvm doctor` names the VMs as "VM network policy". Doctor reads
the sets loaded in the kernel, so it also names a VM whose MAC was added to
or removed from them by hand. A change takes
effect on the VM's next packet, also on connections it already has open.
Closing `nfs` for a user whose running VMs have the share mounted leaves
those mounts hanging (an NFS mount retries until the server answers): unmount
it first (`dcvm exec <vm> -- sudo umount -l /mnt/shared`) and remove its
line from the guest's `/etc/fstab`. `dcvm owner` doesn't change a guest's
`/etc/fstab` either.

A VM whose MAC dcvm's table doesn't know (changed outside dcvm, or made
while nft refused the table) gets only DHCP, DNS and ping to the host, and
no internet, whoever owns it, until `sudo dcvm doctor --fix`; doctor names
it.

**Limits.** Neighbours on a LAN with public addresses aren't covered: the
host firewall decides. An admin can still give closed VMs a path to a LAN
service through a shared VM of root's.

**How.** dcvm's `inet dcvm` table has two more chains: `from_vm` (forward
hook, traffic from the bridge to other interfaces) and `to_host` (input
hook, traffic from the bridge to the host), keyed by the VMs' MACs in the
sets `host_open` and `nfs_ok`, which hold only VMs that may. `from_vm` also
holds each VM's egress: the set `egress_open` for VMs open to the internet
(every VM without an egress setting), one rule for each VM limited to some
addresses, then a reject for everything else. `sudo nft list chain inet dcvm
to_host` and `from_vm` show the counters of the rejects.

## Egress

Each VM has an egress: where it may open connections past this host.

| Egress | The VM may connect to |
| :----- | :-------------------- |
| `open` (default) | Anywhere |
| `none` | Nothing past this host |
| `1.1.1.1,10.20.0.0/16` | These IPv4 addresses and networks only (at most 32) |

Set it with `dcvm create --egress` (also `create-iso`) or later with
`dcvm egress <vm> <value>` ([Usage](usage.md#egress)); a user's VMs are
limited to `egress` in `/etc/dcvm/limits.conf` ([Quotas](users.md#quotas)).
Always allowed: DHCP, DNS through `10.10.10.1` (dnsmasq), ping to
`10.10.10.1`, replies to connections made to the VM (`dcvm ssh`, `exec`,
`cp`, the relay, port forwards). The host's own addresses follow `lan`, and
other VMs on the bridge follow [Isolation between
owners](#isolation-between-owners). With `lan=no`, a user's CIDR in a
private range is still refused: `lan` wins.

A blocked TCP connection is reset at once and other traffic gets an ICMP
"administratively prohibited", so `curl` and package managers fail fast. A
change applies to the VM's next packet: `dcvm egress web none` cuts a
download that is running. The setting is kept in the VM's record
(`egress=`), loaded with the rest of dcvm's nftables table, so it survives a
reboot and `systemctl restart nftables`; when nft refuses the table,
`dcvm egress` exits 1, keeps the setting, and the next refresh or
`sudo dcvm doctor --fix` applies it (`dcvm doctor` names such a VM under
"VM network policy").

**Limits.**
- By address only: no domain names. A name's addresses change (CDNs);
  filtering by name needs a proxy ([non-goals](non-goals.md)). An admin can
  run one in a shared VM of root's and give users' VMs only its address.
- DNS through the host stays open, so a guest can still pass data out
  through DNS queries to a server it controls.
- A user's VM can relay through another VM of the same owner that has a wider
  egress (VMs of one owner reach each other); the cap covers all of a user's
  VMs.
- IPv6 is already dropped for every VM.
- First boot needs the internet for package updates, `-k` packages, NTP and
  the Arch keyring: create the VM open, `dcvm wait` for it, then limit it.
  `--tailscale-authkey` needs `open`.
- `self-update --revert` to a version before 1.0 drops every egress limit
  (it warns how many VMs had one).

**How.** The `from_vm` chain of dcvm's `inet dcvm` table (traffic the host
forwards for VMs) accepts replies, rejects the private ranges for closed
owners, accepts the MACs in the set `egress_open`, then one rule per VM with
CIDRs (`ether saddr <mac> ip daddr { ... } accept`), and rejects the rest. A
VM's MAC is pinned by its filter, so a guest can't take another VM's egress;
a MAC that VMs with different egress carry gets `none`, and a MAC the table
doesn't know gets nothing. `sudo nft list chain inet dcvm from_vm` shows the
rules and their counters.

## VNC Management

DCVM allows you to toggle VNC graphics for VMs. This is critical for saving resources (headless mode) or enabling remote desktop access.

### VNC Security

**VNC graphics are only enabled by default for specific OS types (Kali and Debian 13).** Other operating systems use headless mode (`none`) by default.

When VNC is enabled (either by default for those OS types or via `--graphics vnc,listen=127.0.0.1`), **VNC listens on `127.0.0.1` (localhost only)**. This means:
- VNC is only accessible from the host machine
- To access VNC remotely, use SSH tunneling: `ssh -L 5900:localhost:5900 user@host`
- VNC and SPICE get a random password (`dcvm create`, `dcvm create-iso`,
  `dcvm network vnc enable`), whether root or a user sets them up, because
  any local account could otherwise connect to `127.0.0.1`. The create output
  (and `"display_password"` in its JSON) shows it; `dcvm network vnc status
  <vm>` shows it again to the VM's owner, root and dcvm admins (admins are
  trusted operators and see every user's)
- This is a security feature to prevent unauthorized access

### Graphics Mode During Creation

You can set the graphics mode when creating a VM:

```bash
# Force VNC (listening on localhost)
dcvm create myvm -f -p pass123 --graphics vnc,listen=127.0.0.1

# Headless mode (no VNC, console only)
dcvm create myvm -f -p pass123 --graphics none
```

Kali and Debian 13 need a display: `--graphics none` is refused for them
(`invalid-argument`, exit 2); use `vnc` or `spice`.

By default, DCVM automatically selects the graphics mode:
- **Kali Linux and Debian 13**: VNC enabled (required for graphical installers)
- **Other cloud images**: Headless mode (console access via `virsh console`)

### VNC Commands

```bash
# Check VNC status (enabled/disabled and port)
dcvm network vnc status <vm_name>

# Enable VNC (requires VM restart)
# Assigns a local listening port (127.0.0.1:590x)
dcvm network vnc enable <vm_name>

# Disable VNC (requires VM restart)
# Converts VM to headless mode (console access only)
dcvm network vnc disable <vm_name>
```

**Note:** Disabling VNC frees up system resources and potential attack surfaces. Use `dcvm console <vm_name>` for text-based access when VNC is disabled. Kali and Debian 13 VMs need a display, so `vnc disable` refuses them unless they also have a SPICE display (`invalid-argument`, exit 2).

## Port Forwarding

DCVM provides a robust port forwarding system to expose VM services to the host network.

### Workflow

1.  **Setup/Refresh Rules:**
    Removes dcvm's previous rules, then gives each *running* VM on the dcvm
    network the next pair of host ports, starting at 2221 (to the VM's port
    22) and 8081 (to port 80). Run it again after starting or adding VMs.
    Ports something on the host already listens on are skipped.
    `SSH_PORT_START` and `HTTP_PORT_START` in the environment of root or an
    admin (1024 to 65000) change the starting ports; dcvm uses 79 SSH and 99
    HTTP ports from there.
    ```bash
    dcvm network ports setup
    ```

2.  **View Rules:**
    ```bash
    dcvm network ports show
    ```

3.  **Test Connectivity:**
    Checks that each forward's rules exist, that libvirt's nftables rules
    (see below) don't reject them, and that the VM answers on the port. The
    connection is made from the host, so it can't show a firewall in front of
    the host.
    ```bash
    dcvm network ports test
    ```

4.  **Persistence:**
    The table is saved to `$DATACENTER_BASE/port-mappings.txt`, one line per
    VM: `VM_NAME VM_IP SSH_PORT HTTP_PORT`, readable by root only (users see
    their own forwards with `ports show`). `dcvm-boot.service` rebuilds the
    iptables rules from it after a reboot (dcvm also writes
    `/etc/iptables/rules.v4` when `iptables-save` exists). Re-apply it by hand
    after editing it:
    ```bash
    dcvm network ports apply
    ```

5.  **Reserved addresses:**
    A forward leads to an address, so while a VM has forwards dcvm reserves
    that address for the VM's MAC in the network's DHCP (`ip-dhcp-host`, as
    for `--ip`). Once the VM stops and its lease runs out, dnsmasq still
    won't give the address to another VM, which would then receive the
    forwarded traffic. `ports remove` and `dcvm delete` drop the reservation
    (a `--ip` VM keeps its own); `ports clear` keeps it, since the mappings
    stay. `dcvm self-update` to 1.0 reserves the addresses of existing
    forwards, and warns about a forward whose address another VM holds by
    then (`dcvm network ports setup` gives that VM's forwards its new
    address).

### Firewalls

- **libvirt's firewall backend:** dcvm's forwards are iptables rules. Where
  libvirt uses nftables for its networks (the default on Fedora and Arch),
  it rejects forwarded connections to VMs in its own table, and no iptables
  rule can let them through. The installer and `self-update` therefore set
  `firewall_backend = "iptables"` in `/etc/libvirt/network.conf`, as libvirt
  already does on Debian and Ubuntu. If that setting is lost (for example by
  a libvirt upgrade), `ports test` and `dcvm doctor` say so.
- **Rule order:** libvirt puts its own rules first when it restarts (for
  example after a package update), above the forwards. Run
  `dcvm network ports apply` afterwards; after a reboot `dcvm-boot.service`
  does it.
- **nftables.service:** its start, restart, reload and stop flush the whole
  ruleset, the forwards included (Fedora's start flushes nothing). When
  dcvm's own tables are gone (a saved ruleset that holds them hides the
  flush: see docs/security.md), dcvm's drop-in loads them again at once and
  starts `dcvm-boot.service`, which restarts the libvirt daemon whose rules
  are gone (with the modular daemons `virtnetworkd` for the network's rules,
  `virtnwfilterd` for the VMs' filters), waits until libvirt's rules are
  back (up to 10 minutes; it restarts libvirt again, up to three times in
  all, only when a daemon stopped or nftables.service flushed again
  meanwhile), then applies the forwards again. Expect about a minute
  without forwards, longer with many VMs on hosts where libvirt takes
  long per filter, and on libvirt 6.0 (Ubuntu 20.04), whose stop can hang for
  90 seconds. If libvirt's rules never come back, `dcvm-boot.service` still
  applies the forwards once the network's own rules are back, its journal
  says what failed and `sudo dcvm doctor` shows what is missing.
- **firewalld** (Fedora): libvirt puts the dcvm bridge in its `libvirt`
  zone, which rejects NFS; the installer allows `nfs`, `rpc-bind` and
  `mountd` in it. Forwarded connections pass firewalld without extra rules.

### One VM at a time

`dcvm network ports add <vm>` forwards SSH and HTTP for one VM from the next
free ports in dcvm's ranges (skipping ports something on the host already
listens on); `dcvm network ports remove <vm>` takes them away. Users without
root use these for their own VMs; `setup`, `apply` and `clear` are for admins,
because they touch every VM's forwards.

### Dry run

`--dry-run` (or `-n`) shows what a command would do, rule by rule, and changes
nothing: no iptables rules, leases, links, sysctls or files. It asks no
questions and takes no locks, so it shows the state of that moment.

```bash
dcvm network ports setup --dry-run
dcvm network dhcp clear --all --dry-run
```

It works with `network start`, `stop`, `restart` and `ip-forwarding`, with
`ports setup`, `add`, `remove`, `apply` and `clear`, and with `dhcp clear`,
`cleanup` and `renew`. `ports setup --dry-run` does not wait for VMs that have
no address yet, and does not start a stopped network. `network vnc` has no dry
run and refuses the flag.

### Command Reference

| Command | Description |
| :--- | :--- |
| `setup` | Auto-discover VMs and create new rules |
| `show` | Display saved mapping table |
| `rules` | Show active `iptables` rules |
| `apply` | Apply rules from mappings file |
| `clear` | Remove all forwarding rules |
| `test` | Per VM: ping, and for SSH and HTTP that the DNAT and FORWARD rules exist, libvirt's nftables rules don't reject them, and the VM port accepts connections |

## Quick commands

- Show network summary:
```bash
dcvm network show
```

- DHCP lease management:
```bash
dcvm network dhcp show
# Release running DHCP VMs' leases and make them ask again (cuts their link for 5 s)
dcvm network dhcp renew

# Clear one lease: exact VM hostname (any case) or MAC; no network restart
dcvm network dhcp clear <vm_name_or_mac>
# Clear stale/orphaned leases (no network restart)
dcvm network dhcp clear -s
# Clear ALL leases; the network keeps running (asks first)
dcvm network dhcp clear -a
```

  `clear <vm_name_or_mac>` and `clear -s` release the lease in the running
  dnsmasq with `dhcp_release` (package `dnsmasq-utils` on Debian/Ubuntu and
  Fedora, part of `dnsmasq` on Arch) and remove it from libvirt's status file
  (`/var/lib/libvirt/dnsmasq/<bridge>.status`) with `jq`. The installer
  installs both. Without `dhcp_release` or `jq` they fail with an error and
  change nothing. They also fail when the status file cannot be read, another
  cleanup holds the lock for more than 30 seconds, or `dhcp_release` fails.
  When no lease matches, `clear` says so and succeeds. A static DHCP
  reservation (`ip-dhcp-host`) for the MAC is kept; `dcvm delete` removes the
  deleted VM's reservation.

- Service helpers:
```bash
dcvm network status
dcvm network bridge
dcvm network ip-forwarding on|off|show
```

`on` persists it in `/etc/sysctl.d/90-dcvm.conf` and fails, naming the file,
when a sysctl file read later sets it back to 0. `off` removes that file.

Forwarded ports listen on every host interface, and DNAT applies to
connections arriving from other machines, not to the host's own connections:
from the host itself, connect to the VM's IP. `setup`, `apply` and `clear`
delete every rule in the shape dcvm makes (a DNAT to port 22 or 80 of an
address on the dcvm network, and its FORWARD accept), on any host port; other
rules stay.

## Tips
- **Security:** Ensure your host firewall (ufw/iptables) permits traffic on the forwarded ports if you want external access.
- **Persistence:** `dcvm-boot.service` restores the forwards after a host reboot and after `nftables.service` starts, reloads or stops; run `dcvm network ports apply` after a libvirt restart if forwards stop answering (see [Firewalls](#firewalls)).
