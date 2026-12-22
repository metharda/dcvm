# Backup and Restore

This guide covers VM backup and restore operations in DCVM.

A backup shuts the VM down (gracefully, forced after 60 seconds), copies its
disk and libvirt configuration, starts the VM again if it was running, and
then compresses the copy with gzip (`pigz` when it is installed), at level 1.
On the demo host a fresh Ubuntu 24.04 VM took 20
seconds to back up and 80 seconds to restore. The 5 most recent backups of
each VM are kept; older ones are removed after each new backup.

> [!NOTE]
> The disk in a backup is the VM's qcow2 *overlay*: only the VM's own changes,
> on top of the exact base build it was made on. Each backup records that
> build (`base` in its folder: image, SHA-256, SHA-512), and dcvm keeps the
> build in `storage/templates/builds/` while any backup needs it. Restore and
> import find it by themselves and move the restored VM onto the current
> build of its image; see [Restore](#restore) and
> [Base images](base-images.md). A `--full` export contains a standalone disk
> that needs no base at all.

See also: [Architecture](architecture.md#backups) ·
[Security](security.md#backups-and-exports)

## Backup

Create a backup for a VM:
```bash
dcvm backup create <vm>
```

Since 1.0.1 the VM is off only while its disk is copied: a clone where the
file system can make one (btrfs, XFS), otherwise a sparse copy, which needs
free space for twice the disk's allocated size plus 1 GiB in the backups
folder, as the copy waits there to be compressed. A VM with a 400 MB
disk was off for 4 to 6 seconds. With less room the disk is compressed while the VM
stays off, as before 1.0.1, and the backup says so. A backup with less free space
than the disk's allocated size is refused before the VM is stopped.

A VM that is still booting would ignore the shutdown request, so the backup
first waits until it is ready, at most until it has run for 90 seconds; a VM
dcvm created less than 10 minutes ago may still be in its first-boot setup,
and is given until it has run for 10 minutes, so the backup doesn't stop it
halfway through. A paused VM is refused: resume or stop it first. Ctrl-C
while the VM shuts down or its disk is copied starts the VM again once it is
off (if that takes over 20 seconds, it names `dcvm start <vm>` instead), and
an interrupted backup leaves no partial backup behind.

List backups:
```bash
dcvm backup list [<vm>]
```

Each backup has two IDs. ID (`<vm>-dd.mm.yyyy-N`) numbers the backups of one
day, so it changes when an earlier backup of that day is deleted. STABLE ID
(`YYYYMMDD_HHMMSS`) never changes; use it in scripts.

Delete a backup:
```bash
# Interactive delete menu for a VM
dcvm backup delete <vm_name>

# Delete one backup, without asking: an ID as for restore (dd.mm.yyyy[-N],
# dd.mm.yyyy-HH:MM:SS, YYYYMMDD_HHMMSS or latest), or <vm>-<id> in one argument
dcvm backup delete <vm_name> <backup_id>
dcvm backup delete <vm_name>-<backup_id>

# Every backup (admin only); asks first, --yes without a terminal
dcvm backup delete --all
```

Deleting an ID that matches no backup fails (exit 1).

Backup folders are `700` and every file in them `600`, for created and
imported backups alike.

Export a backup archive:
```bash
# Thin (default): the overlay disk plus the record of its base build
dcvm backup export <vm> [<backup_date>] [/path/to/export/dir]

# Full: the disk flattened into one standalone file; larger, but restores on
# any host without the base build
dcvm backup export <vm> [<backup_date>] [/path/to/export/dir] --full
```

The default directory is `$DATACENTER_BASE/backups/exports`. A thin package
is usually much smaller; the importing host needs the recorded base build,
which import finds as described under [Restore](#restore).

Export assembles the package in a hidden folder under
`$DATACENTER_BASE/backups`, not in `/tmp` (often in RAM). It checks first that
the folder it writes the package to has room for it (about the size of the
backup's disk file), and a `--full` export, which unpacks and flattens the
whole disk, checks the free space under `$DATACENTER_BASE/backups` too. Since
1.0.1 a thin export packs the disk straight from the backup's folder, without
a copy, and only stores, without compressing it again, a disk that is
compressed already; an admin's export unpacks the disk once to remove the
`authorized_keys` files (below) and compresses it once again. Packages stay readable by 1.0. It
refuses to overwrite an existing file, and writes the package under a new name
that it renames into place once complete.

A package holds the disk, the VM definition, the base record, the VM's
[egress](usage.md#egress) when the backup was taken, and the seed's
`meta-data` and `network-config` (only while the VM of that name still belongs
to the backup's owner), without the seed's `user-data` (password
hash, Tailscale key, MySQL password).

When root or a `dcvm-admin` exports, the guest's `authorized_keys` files are
removed from the packaged disk with guestfish. A user's export never opens the
disk (it is guest-controlled, see [Restore](#restore)), so their package keeps
the VM's own `authorized_keys`: those are the user's keys, and the package goes
to that user.

Import a backup archive:
```bash
# Import and restore (optional: rename VM)
dcvm backup import /path/to/archive.tar.gz [new_vm_name]
```

Import refuses archives with links or special files, and file names that
don't give a valid VM name and backup date. Like export, it unpacks in a hidden
folder under `$DATACENTER_BASE/backups` (not `/tmp`), checks first that the
package fits there, and removes the folder however the import ends. If the
restore fails or is interrupted (Ctrl-C), the imported backup is removed
again. A folder a killed backup, export or import leaves there (`.*.part`,
`.export-*`, `.import-*`) is reported by `dcvm doctor` once it is an hour
old, and `--fix` removes it. Archives are untrusted: see
[Security](security.md#backups-and-exports) for what restore checks and drops.

## Owners

Each backup records the owner of the VM it was taken from (an `owner` file in
the backup folder). Users without root see, restore, export and delete only
their own backups, and rotation keeps the last five per owner, so a later VM
that reuses a name never touches the previous owner's backups. Backups from
before 0.9.10 belong to root, and `dcvm owner` leaves a VM's existing backups
with their owner. See [Users and agents](users.md#ownership).

A backup also records the VM's egress (an `egress` file). A VM restored from
it as a new VM, or imported, gets that egress; for a user, only within their
`egress` in limits.conf (a wider one becomes that cap), and a backup made
before 1.0 gives the cap. A restore over an existing VM keeps that VM's own
egress.

A user's backups count toward their `disk_gb` quota at their size on disk.
`backup create` reserves the VM disk's allocated size while it runs and is
refused when that would go over the quota; see
[Quotas](users.md#quotas).

## Restore

Restoring over an existing VM asks you to type `yes`, then replaces the VM's
disk and definition; `--yes` skips the question (needed without a terminal,
for example from an agent: a user's restore without it exits 2,
`invalid-argument`, and changes nothing). The VM keeps its MAC addresses, so a DHCP VM gets
its old IP back and saved port forwards still match. A protected VM is refused
until `dcvm unprotect <vm>`.

A restored VM is set to autostart and started, whatever state it was in when
the backup was taken (backups record no state; every backup is taken with the
VM shut down). The exceptions, a copy that keeps another VM's static IP and a
disk another VM still uses, are described below. Stop it afterwards with
`dcvm stop <vm>` if you want it off.

Restore (and import) unpacks a compressed disk once, into a hidden file in
the backups folder, and stops before less than 256 MiB would be left free
there: a restore that doesn't fit is refused before anything of an existing
VM is touched, and an archive that unpacks to more than it claims can't fill
the disk. A running VM that is being replaced gets the shutdown request again
every 5 seconds until it is off (forced after 60 seconds). Ctrl-C while the
disk is unpacked leaves neither the half-unpacked disk nor, for an import,
the imported backup behind.

**Base check.** Before anything of an existing VM is touched, restore (and
import) unpacks the disk and looks for the base build it was made on:

| This host has | What happens | Downloads |
| :------------ | :----------- | :-------- |
| That exact build (found by SHA-256) | Used, then the disk moves onto the current build of its image | None |
| Another build of the image | The original build is fetched from the image's archive by its checksum (Ubuntu `release-<date>`, Debian dated folders, Arch versions), the disk moves onto the installed current build | Only the original build |
| No template of that image | The current build is downloaded and installed, then as above | Current build, plus the original |
| A backup from before 0.9.9 (no record) | The disk is checked with a read-only file system check against each build of its image on this host; the one it fits is used | None |
| None of the above | Restore stops and says so; nothing is changed | None |

Moving onto another build uses qemu-img's safe rebase, so the VM sees exactly
the same disk; it works on a copy that replaces the disk only when it
succeeds. Daily builds are not kept in the archives, and Kali images are
converted locally, so their original build can only come from this host or
`--base` (admins only). The file must be the build the backup recorded: when
the backup records its SHA-256, a file that doesn't match is refused and
nothing is changed (a backup from before 0.9.9 records none, so any file is
taken). dcvm copies the file into the builds folder, owned by root and mode
`0644`. A relative path is read from your current folder. An empty value, one
starting with `-`, or a missing file exits 2:

```bash
dcvm backup restore <vm> <backup_date> --base /path/to/original-build.img
```

Restore the latest backup:
```bash
# Standard command
dcvm backup restore <vm>

# Shortcut
dcvm restore <vm>
```

When the VM is gone (you deleted it, or the reaper did), these commands bring it
back under its own name as a new VM, as `dcvm backup restore <vm> <backup_date> <vm>`
would: for a user it counts against the VM quota and expires after their `default_ttl`
or `max_ttl`, whichever is shorter.
A VM made from an ISO and restored in place gets its staged installer ISO
(`installer.iso` in the VM's folder) attached again as a CD-ROM; the VM still boots its disk.

Restore a specific backup (`backup_date` is a raw `YYYYMMDD_HHMMSS` timestamp, the ID as `backup list` shows it (`<vm>-dd.mm.yyyy[-N]`), the bare day selector `dd.mm.yyyy[-N]`, or `latest`):
```bash
dcvm backup restore <vm> <backup_date>
```

Restore as a new VM (the original VM is left as is):
```bash
dcvm backup restore <vm> <backup_date> <new_vm_name>
```

Latest backup under a new name (the date is positional, so pass `latest` or an empty one):
```bash
dcvm backup restore <vm> latest <new_vm_name>
dcvm backup restore <vm> '' <new_vm_name>
```

For a user, `<new_vm_name>` must be free: a name that is taken, by any VM, fails with `exists` (exit 1) and nothing is changed. For root and dcvm admins, a `<new_vm_name>` that already exists is replaced: restore asks you to type `yes` (`--yes` skips the question, and is needed without a terminal), then deletes that VM's disk; a protected VM is refused. The new VM gets new MAC addresses (and so its own DHCP IP) and drops the source VM's NVRAM path. Port forwards are not copied, so run `dcvm network ports setup` afterwards.

When `virt-customize` (libguestfs-tools) is installed, the copy's disk is changed offline before the VM is defined: the hostname and its `/etc/hosts` entries are set to the new name, `/etc/machine-id` is emptied so systemd generates a new one, new SSH host keys are generated on first boot, and the source's MAC is replaced with the copy's own in the guest's network config (netplan, ifupdown, systemd-networkd, NetworkManager), which cloud-init ties to it. Without `virt-customize`, restore warns and the copy keeps the source's hostname, machine-id and host keys, and has no network until you replace the MAC in its network config through `dcvm console`. For a user (not root or `dcvm-admin`), the guest disk is untrusted, so root never opens it with libguestfs, not on restore and not on export: the copy gets a fresh cloud-init seed with a new instance ID and its own hostname, and on first boot cloud-init sets the hostname and generates new SSH host keys, and the machine-id is reset once. A guest without cloud-init (an ISO install) keeps the source's identity; reset it inside the guest. `backup import` is for admins only, and an imported archive restored under a new name does go through `virt-customize` as root: the admin chose to import that archive.

A backup from before 0.9.9 records no base build, and restore finds it by
checking the disk's file systems against each build with libguestfs. That
opens the disk, so it happens only for root's own backups and never when a
user restores: there, a dcvm admin restores it with `--base <file>`.

If the source VM has a static IP recorded on this host (`$DATACENTER_BASE/config/network/<source_vm>.conf`, written by `dcvm create --ip`) and still belongs to the backup's owner, that address is set inside the guest, so the copy keeps it: restore warns, and does not start the copy or set it to autostart (`dcvm doctor --fix` leaves autostart off too). Change the IP inside the guest before starting it. The same applies to `dcvm backup import <package> <new_vm_name>` when that record exists on the importing host (for example, export and import on the same host); it also skips the SSH key setup prompt then. On another host, import reads the static address from the package's `network-config` and records and reserves it for the imported VM, as `dcvm create --ip` would. If that address is outside this host's subnet or another VM holds it, import warns and does not start the VM or set it to autostart.

## Where backups are stored
- Default path: `$DATACENTER_BASE/backups`
- File naming: `<vm>-<YYYYMMDD>_<HHMMSS>` and `<vm>-disk-<YYYYMMDD>_<HHMMSS>.qcow2(.gz)`

## Tips
- dcvm keeps the 5 most recent backups per VM; delete others with `dcvm backup delete <vm>`.
- `dcvm doctor` shows which builds your backups need and whether they are on this host.
- Store backups on a separate disk for safety.
- Test your restore process periodically.
