"""dcvm socket server: policy for one connection; the Bash modules do the work."""

import errno
import fcntl
import grp
import ipaddress
import json
import os
import pwd
import re
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import termios
import time

PROTOCOL = 2
API = 1
# 1.x servers keep answering every client from 1.0 on.
OLDEST_PROTOCOL = 2
MAX_REQUEST = 256 * 1024
MAX_FDS = 8
MAX_ISO = 16 * 1024**3
REQUEST_TIMEOUT = 15
MAX_PER_UID = 8
MAX_PENDING = 1024 * 1024
WRITE_TIMEOUT = 5
CANCEL_GRACE = 30
RELAY_HOST_MAX = 32
RELAY_RECHECK = 15
RELAY_BUF = 64 * 1024
RELAY_CONNECT_TIMEOUT = 10

DCVM = "/usr/local/bin/dcvm"
CONFIG = "/etc/dcvm-install.conf"
STATE = "/var/lib/dcvm"
RUN = "/run/dcvm"
AUDIT = "/var/log/dcvm/audit.log"
LIMITS = "/etc/dcvm/limits.conf"
MEMINFO = "/proc/meminfo"
ADMIN_GROUP = "dcvm-admin"
USER_GROUP = "dcvm"
DRY_RUN = False
ROLE_MAP = {}

DEFAULT_LIMITS = {
    "vms": 5,
    "vcpus": 8,
    "memory_mb": 16384,
    "disk_gb": 200,
    "relays": 8,
    "max_ttl": None,
    "default_ttl": None,
    "lan": "yes",
    "nfs": "yes",
    "egress": "open",
    "reserve_memory_mb": None,
    "reserve_disk_gb": None,
}
# What the host keeps for itself, not a user's to change.
HOST_LIMITS = ("reserve_memory_mb", "reserve_disk_gb")

# virsh reads a domain argument as an ID, then a UUID (32 hex digits, dashes anywhere), before a name, even after --.
NAME = re.compile(r"^(?![0-9]+\Z)(?!(-*[0-9A-Fa-f]){32}-*\Z)[A-Za-z0-9_][A-Za-z0-9_-]{2,63}\Z")
RESERVED = {"all", "latest", "help"}
BACKUP_ID = re.compile(r"^([0-9]{8}_[0-9]{6}|[0-9]{2}\.[0-9]{2}\.[0-9]{4}(-[0-9]+)?|latest)\Z")
SIZE = re.compile(r"^[1-9][0-9]{0,4}[GgMmTt]\Z")
USERNAME = re.compile(r"^[a-z_][a-z0-9_-]{2,31}\Z")
PACKAGES = re.compile(r"^[A-Za-z0-9][A-Za-z0-9@._+-]*(,[A-Za-z0-9][A-Za-z0-9@._+-]*)*\Z")
# No leading zeros: iptables reads 050 as octal.
OCTET = r"(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
IPV4 = re.compile(r"^(%s\.){3}%s\Z" % (OCTET, OCTET))
EGRESS_CIDR = re.compile(r"^%s(\.%s){3}(/(3[0-2]|[12]?[0-9]))?\Z" % (OCTET, OCTET))
TTL = re.compile(r"^([1-9][0-9]{0,4})([mhd])\Z")
MAX_TTL_DAYS = 3650
OS_VARIANT = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")
TERM = re.compile(r"^[A-Za-z0-9._+-]{1,64}\Z")
PORT_ENV = ("SSH_PORT_START", "HTTP_PORT_START")


# The same codes and statuses as error_status in common.sh and EXIT in dcvm-client.py.
EXIT = {"invalid-argument": 2, "not-found": 1, "denied": 77, "quota-exceeded": 77, "busy": 75, "exists": 1,
        "exists-different": 1, "libvirt-unavailable": 69, "unsupported": 1, "internal": 70, "failed": 1,
        "interrupted": 130, "service-unavailable": 70, "version-mismatch": 70}


class Denied(Exception):
    def __init__(self, message, code="denied"):
        super().__init__(message)
        self.code = code


class Absent(Exception):
    """delete --json of a VM that isn't the caller's: the answer for one that is already gone."""


SECRET_FLAGS = ("-p", "--password", "-r", "--root-password", "--tailscale-authkey")


def redact(argv):
    out, hide = [], False
    for a in argv:
        if not isinstance(a, str):
            out.append("***" if hide else "<not text>")
            hide = False
        elif hide:
            out.append("***")
            hide = False
        elif a in SECRET_FLAGS:
            out.append(a)
            hide = True
        elif a[:2] in ("-p", "-r") and len(a) > 2 and not a.startswith("--"):
            out.append(a[:2] + "***")
        elif any(a.startswith(f) and a != f for f in SECRET_FLAGS if f.startswith("--")):
            out.append(a.partition("=")[0] + "=***" if "=" in a else a[:2] + "***")
        else:
            out.append(a)
    return out


def redact_text(text, argv):
    # Errors quote what the caller typed; a secret must not reach the log through them.
    for raw, shown in zip(argv, redact(argv)):
        if isinstance(raw, str) and raw and raw != shown:
            text = re.sub(r"(?<![^\s'\"=:(])%s(?![^\s'\",:)])" % re.escape(raw), lambda _m: shown, text)
    return text


def read_config():
    conf = {"DATACENTER_BASE": "/srv/datacenter"}
    try:
        with open(CONFIG) as f:
            for line in f:
                m = re.match(r'^([A-Z_]+)="?([^"\n]*)"?$', line.strip())
                if m:
                    conf[m.group(1)] = m.group(2)
    except OSError:
        pass
    return conf


def role_of(uid):
    if uid in ROLE_MAP:
        return ROLE_MAP[uid]
    if uid == 0:
        return "root"
    try:
        pw = pwd.getpwuid(uid)
    except KeyError:
        return None
    names = {grp.getgrgid(g).gr_name for g in os.getgrouplist(pw.pw_name, pw.pw_gid) if _gid_exists(g)}
    if ADMIN_GROUP in names:
        return "admin"
    if USER_GROUP in names:
        return "user"
    return None


def _gid_exists(g):
    try:
        grp.getgrgid(g)
        return True
    except KeyError:
        return False


def user_name(uid):
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def registry_path(vm):
    return os.path.join(STATE, "vms", vm)


def registry_read(vm):
    entry = {}
    try:
        with open(registry_path(vm)) as f:
            for line in f:
                k, _, v = line.rstrip("\n").partition("=")
                if k:
                    entry[k] = v
    except OSError:
        return None
    return entry


def registry_write(vm, entry):
    os.makedirs(os.path.join(STATE, "vms"), mode=0o700, exist_ok=True)
    tmp = registry_path(vm) + ".tmp"
    with open(tmp, "w") as f:
        for k, v in entry.items():
            f.write("%s=%s\n" % (k, str(v).replace("\n", " ")))
    os.chmod(tmp, 0o600)
    os.replace(tmp, registry_path(vm))


def registry_all():
    d = os.path.join(STATE, "vms")
    try:
        names = sorted(n for n in os.listdir(d) if NAME.match(n))
    except OSError:
        return {}
    return {n: e for n in names if (e := registry_read(n)) is not None}


def owner_of(vm):
    entry = registry_read(vm)
    return int(entry.get("owner_uid", "0")) if entry else 0


def domain_known(vm):
    """True or False when libvirt answers, None when it doesn't."""
    if DRY_RUN:
        return registry_read(vm) is not None
    r = subprocess.run(["virsh", "list", "--all", "--name"], stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, env=module_env_base())
    return vm in r.stdout.decode(errors="replace").split() if r.returncode == 0 else None


def vm_exists(vm):
    # Unknown counts as existing: nothing may be reused or removed while libvirt is down.
    return domain_known(vm) is not False


def domain_defined(vm):
    known = domain_known(vm)
    if known is None:
        raise Denied("libvirt is not answering; try again later, or ask an admin to check: dcvm doctor", "libvirt-unavailable")
    return known


def lock(name):
    os.makedirs(os.path.join(RUN, "locks"), mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(RUN, "locks", name), os.O_RDWR | os.O_CREAT, 0o600)
    deadline = time.time() + 30
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            if time.time() > deadline:
                os.close(fd)
                raise Denied("another operation on %s is still running; try again in a moment" % name.split("-", 1)[-1], "busy")
            time.sleep(0.2)


def limits_for(user):
    limits, mine = dict(DEFAULT_LIMITS), {}
    try:
        with open(LIMITS) as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                k, sep, v = line.partition("=")
                k, v = k.strip(), v.strip()
                prefix, _, name = k.rpartition(".")
                # refresh_vm_filters reads these through user_limit in common.sh, which must give the same answer.
                if name in ("lan", "nfs"):
                    # An admin's typo must not open what they meant to close: a value other than yes counts as no.
                    if sep and (k == name or prefix == "user." + user):
                        (limits if k == name else mine)[name] = "yes" if v == "yes" else "no"
                    continue
                if name in ("max_ttl", "default_ttl"):
                    if not ttl_seconds(v) or name == "default_ttl" and ttl_seconds(v) > MAX_TTL_DAYS * 86400:
                        continue
                elif name == "egress":
                    # An admin's typo must not lift the cap: a line dcvm can't read counts as none.
                    v = egress_value(v) or "none"
                elif re.fullmatch(r"[0-9]+", v):
                    v = int(v)
                else:
                    continue
                if k in limits:
                    limits[k] = v
                elif prefix == "user." + user and name in limits and name not in HOST_LIMITS:
                    mine[name] = v
    except OSError:
        pass
    # A user's own line wins over a global one wherever either stands in the file.
    limits.update(mine)
    return limits


def ttl_seconds(value):
    m = TTL.match(value)
    return int(m.group(1)) * {"m": 60, "h": 3600, "d": 86400}[m.group(2)] if m else None


# default_ttl, never past max_ttl; for a restored VM, max_ttl alone too.
def default_ttl(limits):
    ttls = [v for v in (limits["default_ttl"], limits["max_ttl"]) if v]
    return min(ttls, key=ttl_seconds) if ttls else None


def check_ttl(ctx, value, what):
    secs, cap = ttl_seconds(value), limits_for(ctx["user"])["max_ttl"]
    if secs is None:
        raise Denied("%s must look like 90m, 2h or 3d" % what, "invalid-argument")
    if secs > MAX_TTL_DAYS * 86400:
        raise Denied("%s is at most %dd" % (what, MAX_TTL_DAYS), "invalid-argument")
    if cap and secs > ttl_seconds(cap):
        raise Denied("%s is at most %s for you (max_ttl in %s)" % (what, cap, LIMITS), "quota-exceeded")


def size_gb(value, default):
    if not value:
        return default
    v = value.upper()
    if v.endswith("M"):
        return max(1, -(-int(v[:-1]) // 1024))
    if v.endswith("T"):
        return int(v[:-1]) * 1024
    return int(v.rstrip("G"))


def gib(n):
    return -(-n // 1024**3)


def backup_bytes(uid):
    """What uid's backups take on disk, plus what backups still being written have reserved."""
    total = 0
    d = os.path.join(read_config()["DATACENTER_BASE"], "backups")
    for f in os.scandir(d) if os.path.isdir(d) else []:
        if not re.search(r"-[0-9]{8}_[0-9]{6}\Z", f.name) or not f.is_dir(follow_symlinks=False):
            continue
        try:
            with open(os.path.join(f.path, "owner")) as fh:
                if fh.read().strip() != str(uid):
                    continue
            total += sum(e.stat(follow_symlinks=False).st_blocks * 512 for e in os.scandir(f.path))
        except OSError:
            continue
    r = os.path.join(RUN, "reserve")
    for n in os.listdir(r) if os.path.isdir(r) else []:
        owner, _, pid = n.partition("-")
        if owner != str(uid):
            continue
        try:
            os.kill(int(pid), 0)
            with open(os.path.join(r, n)) as fh:
                total += int(fh.read().strip() or 0)
        except (ValueError, ProcessLookupError):
            # Its server process is gone, so nothing is being written for it.
            os.unlink(os.path.join(r, n))
        except OSError:
            continue
    return total


def check_quota(uid, user, cpus, memory_mb, disk_gb, exclude=None, vms=1):
    limits = limits_for(user)
    mine = [e for n, e in registry_all().items() if e.get("owner_uid") == str(uid) and n != exclude]
    backups = gib(backup_bytes(uid))
    used = {
        "vms": len(mine),
        "vcpus": sum(int(e.get("cpus", "0") or 0) for e in mine),
        "memory_mb": sum(int(e.get("memory_mb", "0") or 0) for e in mine),
        "disk_gb": sum(int(e.get("disk_gb", "0") or 0) for e in mine) + backups,
    }
    want = {"vms": vms, "vcpus": cpus, "memory_mb": memory_mb, "disk_gb": disk_gb}
    names = {"vms": "VM", "vcpus": "vCPU", "memory_mb": "memory (MB)", "disk_gb": "disk (GB)"}
    for k, n in want.items():
        if used[k] + n > limits[k]:
            of = " (%d of it backups: dcvm backup delete <vm>)" % backups if k == "disk_gb" and backups else ""
            raise Denied("over your %s quota: %d used%s + %d requested > %d (ask an admin to raise it in %s)"
                         % (names[k], used[k], of, n, limits[k], LIMITS), "quota-exceeded")
    # Backups hold part of the disk quota, so the module's own checks see only what is left for VMs.
    return "%d %d %d" % (limits["vcpus"], limits["memory_mb"], max(0, limits["disk_gb"] - backups))


# memory_mb None checks the disk only (a backup).
def check_reserves(limits, memory_mb):
    keep_mb, keep_gb = limits["reserve_memory_mb"], limits["reserve_disk_gb"]
    if keep_mb is not None and memory_mb is not None:
        try:
            with open(MEMINFO) as f:
                total = next(int(line.split()[1]) // 1024 for line in f if line.startswith("MemTotal:"))
        except (OSError, StopIteration, ValueError, IndexError):
            raise Denied("could not read the host's memory (%s) to keep its reserve" % MEMINFO, "internal")
        used = sum(int(e.get("memory_mb")) for e in registry_all().values() if str(e.get("memory_mb", "")).isdigit())
        if used + memory_mb > total - keep_mb:
            raise Denied("the host has no memory left for this: its VMs have %d MB + %d requested > %d MB, as it keeps %d of its %d MB "
                         "(reserve_memory_mb in %s); ask an admin" % (used, memory_mb, max(0, total - keep_mb), keep_mb, total, LIMITS),
                         "quota-exceeded")
    if keep_gb is not None:
        base = read_config()["DATACENTER_BASE"]
        try:
            st = os.statvfs(base)
        except OSError:
            raise Denied("could not read the free space of %s to keep its reserve" % base, "internal")
        free = st.f_bavail * st.f_frsize
        if free < keep_gb * 1024**3:
            raise Denied("the host is low on disk: %d GB free in %s, and it keeps %d GB (reserve_disk_gb in %s); ask an admin"
                         % (free // 1024**3, base, keep_gb, LIMITS), "quota-exceeded")
    return max(0, total - keep_mb) if keep_mb is not None and memory_mb is not None else None


# egress_normalize in common.sh gives the same text: the registry and the nft batch compare it as such.
def egress_value(value):
    if value in ("open", "none"):
        return value
    items = value.split(",")
    if not 1 <= len(items) <= 32 or not all(EGRESS_CIDR.match(i) for i in items):
        return None
    try:
        nets = [ipaddress.IPv4Network(i) for i in items]
    except ValueError:
        return None
    # Checked after merging: 0.0.0.0/1 and 128.0.0.0/1 together are 0.0.0.0/0.
    nets = list(ipaddress.collapse_addresses(nets))
    if any(n.prefixlen == 0 for n in nets):
        return None
    return ",".join(str(n) for n in nets)


def egress_within(value, cap):
    if cap == "open" or value == "none":
        return True
    if value == "open" or cap == "none":
        return False
    caps = [ipaddress.IPv4Network(c) for c in cap.split(",")]
    return all(any(ipaddress.IPv4Network(v).subnet_of(c) for c in caps) for v in value.split(","))


def check_egress(ctx, value, what):
    v = egress_value(value)
    if v is None:
        raise Denied("%s must be open, none, or IPv4 addresses or CIDRs separated by commas (at most 32, no /0, no host bits)" % what,
                     "invalid-argument")
    cap = limits_for(ctx["user"])["egress"]
    if not egress_within(v, cap):
        raise Denied("%s %s is more than your VMs may reach: %s (egress in %s)" % (what, v, cap, LIMITS), "quota-exceeded")
    return v


def take_value(args, i, opt):
    a = args[i]
    if a.startswith(opt + "="):
        return a.split("=", 1)[1], i
    if i + 1 >= len(args):
        raise Denied("%s needs a value" % opt, "invalid-argument")
    return args[i + 1], i + 1


def own_vm(ctx, vm):
    if not NAME.match(vm) or vm in RESERVED:
        raise Denied("invalid VM name: %s" % vm, "invalid-argument")
    if (not vm_exists(vm) and registry_read(vm) is None) or owner_of(vm) != ctx["uid"]:
        raise Denied("you have no VM named %s" % vm, "not-found")
    return vm


def new_vm_name(vm):
    if "," in vm:
        raise Denied("create one VM per command", "invalid-argument")
    if not NAME.match(vm) or vm in RESERVED:
        raise Denied("invalid VM name: %s (3-64 letters, digits, - or _, not starting with -; not all digits or shaped like a UUID, "
                     "which virsh would read as another VM's ID or UUID)" % vm, "invalid-argument")
    return vm


VALUE_OPTS = {"-m", "--memory", "-c", "--cpus", "-d", "--disk", "-u", "--username", "-k", "--packages", "--ip", "--graphics",
              "--ttl", "-o", "--os", "--iso", "--boot", "--os-variant", "--egress"}


def first_name(args):
    skip = False
    for a in args:
        if skip:
            skip = False
        elif a in VALUE_OPTS:
            skip = True
        elif not a.startswith("-"):
            return a
    return ""


CREATE_FLAGS = {"-f", "--force", "--enable-root", "--disable-root", "--with-ssh-key", "--without-ssh-key",
                "--json", "--wait", "--uefi", "--shared", "--no-upgrade"}
ISO_FLAGS = {"-f", "--force", "--json", "--wait", "--uefi", "--shared"}
CLOUD_INIT_ONLY = {"-k", "--packages", "--enable-root", "--disable-root", "--with-ssh-key", "--without-ssh-key", "--no-upgrade"}


def parse_create(ctx, args, iso_mode):
    out, vm, i = [], None, 0
    cpus, memory, disk = 2, 2048, 20 if iso_mode else 30
    disk_given = os_given = ttl_given = egress_given = False
    while i < len(args):
        a = args[i]
        opt = a.split("=", 1)[0]
        if a in CREATE_FLAGS and (not iso_mode or a in ISO_FLAGS):
            out.append(a)
        elif iso_mode and opt in CLOUD_INIT_ONLY:
            raise Denied("%s does nothing with an ISO: the installer sets up the OS" % opt, "invalid-argument")
        elif opt in ("-m", "--memory"):
            v, i = take_value(args, i, opt)
            if not re.fullmatch(r"[0-9]+", v) or not 512 <= int(v) <= 1048576:
                raise Denied("--memory must be MB between 512 and 1048576", "invalid-argument")
            memory = int(v)
            # A retry compares options as text: -m 0512 must ask for the same VM as -m 512.
            out += ["-m", str(memory)]
        elif opt in ("-c", "--cpus"):
            v, i = take_value(args, i, opt)
            if not re.fullmatch(r"[0-9]+", v) or not 1 <= int(v) <= 256:
                raise Denied("--cpus must be a number between 1 and 256", "invalid-argument")
            cpus = int(v)
            out += ["-c", str(cpus)]
        elif opt in ("-d", "--disk"):
            v, i = take_value(args, i, opt)
            if not SIZE.match(v):
                raise Denied("--disk must look like %s" % ("20G" if iso_mode else "30G"), "invalid-argument")
            if v.upper().endswith("T") and int(v[:-1]) > 10:
                raise Denied("--disk is at most 10T", "invalid-argument")
            disk, disk_given = size_gb(v, disk), True
            out += ["-d", v.upper()]
        elif opt in ("-u", "--username"):
            v, i = take_value(args, i, opt)
            if not USERNAME.match(v):
                raise Denied("--username: 3-32 characters, lowercase letters, digits, _ and -, starting with a letter or _", "invalid-argument")
            out += ["-u", v]
        elif opt in ("-k", "--packages") and not iso_mode:
            v, i = take_value(args, i, opt)
            pkgs = ",".join(p.strip() for p in v.split(",") if p.strip())
            if not PACKAGES.match(pkgs):
                raise Denied("invalid package list: separate packages with commas, e.g. -k nginx,curl", "invalid-argument")
            out += ["-k", pkgs]
        elif opt == "--ip":
            v, i = take_value(args, i, opt)
            if not IPV4.match(v):
                raise Denied("invalid --ip", "invalid-argument")
            out += ["--ip", v]
        elif opt == "--graphics":
            v, i = take_value(args, i, opt)
            if v not in ("none", "vnc", "spice"):
                raise Denied("--graphics must be none, vnc or spice", "invalid-argument")
            out += ["--graphics", v]
        elif opt == "--ttl":
            v, i = take_value(args, i, opt)
            check_ttl(ctx, v, "--ttl")
            ttl_given = True
            out += ["--ttl", v]
        elif opt == "--egress":
            v, i = take_value(args, i, opt)
            out += ["--egress", check_egress(ctx, v, "--egress")]
            egress_given = True
        elif opt in ("-o", "--os") and not iso_mode:
            if os_given:
                raise Denied("give -o once", "invalid-argument")
            os_given = True
            v, i = take_value(args, i, opt)
            if v.startswith("fd:"):
                ctx["iso_fd"] = fd_ref(ctx, v)
            elif not re.match(r"^(?:[1-9]|10)\Z", v):
                raise Denied("--os must be 1-10, or an ISO file", "invalid-argument")
            else:
                out += ["-o", v]
        elif opt in ("--iso", "-o") and iso_mode:
            v, i = take_value(args, i, opt)
            if not v.startswith("fd:"):
                raise Denied("pass the ISO as a file", "invalid-argument")
            ctx["iso_fd"] = fd_ref(ctx, v)
        elif opt == "--boot" and iso_mode:
            v, i = take_value(args, i, opt)
            if v not in ("cdrom,hd", "hd,cdrom", "cdrom", "hd"):
                raise Denied("--boot must be cdrom,hd or hd,cdrom", "invalid-argument")
            out += ["--boot", v]
        elif opt == "--os-variant" and iso_mode:
            v, i = take_value(args, i, opt)
            if not OS_VARIANT.match(v):
                raise Denied("invalid --os-variant", "invalid-argument")
            out += ["--os-variant", v]
        elif a.startswith("-"):
            raise Denied("option not allowed: %s" % redact([opt])[0], "invalid-argument")
        elif vm is None:
            vm = new_vm_name(a)
        else:
            raise Denied("unexpected argument: %s" % a, "invalid-argument")
        i += 1
    if vm is None:
        raise Denied("VM name required", "invalid-argument")
    limits = limits_for(ctx["user"])
    if not egress_given and limits["egress"] != "open":
        # Not in argv either, so the spec stays what the caller typed.
        ctx.setdefault("env", {})["DCVM_EGRESS_CAP"] = limits["egress"]
    if not ttl_given and limits["default_ttl"]:
        # Not in argv: the spec records only what the caller typed, so a changed default never makes a retry differ.
        ctx.setdefault("env", {})["DCVM_DEFAULT_TTL"] = default_ttl(limits)
    elif limits["max_ttl"] and not ttl_given:
        raise Denied("your VMs need --ttl, at most %s (max_ttl in %s)" % (limits["max_ttl"], LIMITS), "quota-exceeded")
    if ctx.get("iso_fd") is not None:
        if "--no-upgrade" in out:
            raise Denied("--no-upgrade does nothing with an ISO: the installer sets up the OS", "invalid-argument")
        out = (["--iso"] if iso_mode else ["-o"]) + ["@ISO@"] + out
        if not disk_given:
            disk = 20
        # The staged copy stays in the VM's folder, so it counts against the disk quota too.
        ctx["iso_bytes"] = os.fstat(ctx["iso_fd"]).st_size
        ctx["iso_gb"] = -(-ctx["iso_bytes"] // 1024 ** 3)
        disk += ctx["iso_gb"]
    # execute() checks the quota after the name, so a taken name or another spec is told as such (docs/compatibility.md#retries).
    ctx.update(vm=vm, new_vm=True, mutating=True, quota=(cpus, memory, disk))
    return [vm] + out


# Like info: no ctx["vm"], so no lock and no TTL refusal; the module checks the owner again on every poll.
def decide_wait(ctx, plain):
    names, timeout, i = [], "600", 0
    while i < len(plain):
        a = plain[i]
        opt = a.split("=", 1)[0]
        if a == "--ready":
            pass
        elif opt == "--timeout":
            timeout, i = take_value(plain, i, opt)
            if not re.fullmatch(r"[1-9][0-9]{0,3}", timeout) or int(timeout) > 3600:
                raise Denied("--timeout is a number of seconds from 1 to 3600", "invalid-argument")
        elif a.startswith("-"):
            raise Denied("usage: %s" % USAGE["wait"], "invalid-argument")
        else:
            names.append(a)
        i += 1
    if len(names) != 1:
        raise Denied("usage: %s" % USAGE["wait"], "invalid-argument")
    own_vm(ctx, names[0])
    return ["wait", names[0], "--timeout", timeout]


def fd_ref(ctx, value):
    try:
        n = int(value[3:])
        return ctx["files"][n]
    except (ValueError, IndexError, KeyError):
        raise Denied("bad file reference", "invalid-argument")


def decide_user(ctx, argv):
    if not argv:
        raise Denied("no command", "invalid-argument")
    for a in argv:
        if a == "--":
            break
        if a in ("-h", "--help"):
            raise Denied("help is shown by your dcvm command itself: dcvm %s --help" % argv[0], "invalid-argument")
    cmd, args = argv[0], argv[1:]
    json_flag = [a for a in args if a == "--json"]
    plain = [a for a in args if a != "--json"]
    # An admin-only form is refused as such before its options are judged.
    if cmd in ("create", "create-iso") and "," in first_name(args):
        raise Denied("several VMs in one create need a dcvm admin")
    if cmd == "fix-lock" and "--all" in plain:
        raise Denied("'fix-lock --all' needs a dcvm admin")
    if cmd == "backup" and plain[:1] == ["delete"] and "--all" in plain:
        raise Denied("'backup delete --all' needs a dcvm admin")
    # Any other command would run and answer in text, which a --json caller can't read.
    if json_flag and cmd in COMMANDS and cmd not in (
        "create",
        "create-iso",
        "list",
        "info",
        "wait",
        "delete",
        "ttl",
        "egress",
        "whoami",
    ):
        name = cmd
        for a in plain:
            if a not in SUBCOMMANDS.get(name, ()):
                break
            name += " " + a
        raise Denied("dcvm %s has no --json output" % name, "invalid-argument")

    if cmd in ("list",) and not plain:
        return argv
    if cmd == "status" and not plain:
        return argv
    if cmd == "info" and len(plain) == 1:
        own_vm(ctx, plain[0])
        return [cmd] + plain + json_flag
    if cmd == "wait":
        return decide_wait(ctx, plain) + json_flag
    if cmd in ("start", "stop", "restart"):
        force = ["--force"] if cmd == "stop" and "--force" in plain else []
        every = "--all" in plain
        plain = [a for a in plain if a not in force and a != "--all"]
        if len(plain) + every != 1:
            raise Denied("%s takes one VM, or --all for every VM of yours" % cmd, "invalid-argument")
        if force and every:
            raise Denied("stop --force takes one VM", "invalid-argument")
        if plain:
            own_vm(ctx, plain[0])
            ctx["vm"] = plain[0]
        ctx["mutating"] = True
        return [cmd] + (plain or ["--all"]) + force
    if cmd == "console":
        if len(plain) == 1:
            own_vm(ctx, plain[0])
            ctx["interactive"] = True
        elif plain:
            raise Denied("console takes one VM", "invalid-argument")
        return argv
    if cmd == "relay":
        return decide_relay(ctx, argv)
    if cmd == "create":
        ctx["interactive"] = True
        return ["create"] + parse_create(ctx, args, iso_mode=False)
    if cmd == "create-iso":
        ctx["interactive"] = True
        return ["create-iso"] + parse_create(ctx, args, iso_mode=True)
    if cmd == "delete":
        # --force only powers off sooner; it must not count as the --yes a caller without a terminal needs.
        unforced = [a for a in plain if a != "--force"]
        force = ["--force"] if len(unforced) != len(plain) else []
        rest = [a for a in unforced if a not in ("-y", "--yes")]
        if {"--all", "-a"} & set(rest):
            raise Denied("'delete --all' needs a dcvm admin")
        if [a for a in rest if a.startswith("-")]:
            raise Denied("unknown option for delete: %s (usage: dcvm delete <vm> [--yes] [--force] [--json])" % [a for a in rest if a.startswith("-")][0], "invalid-argument")
        if len(rest) != 1:
            raise Denied("delete takes one VM", "invalid-argument")
        if ctx["origin"] != "terminal" and len(rest) == len(unforced):
            raise Denied("deleting without a terminal needs --yes", "invalid-argument")
        try:
            own_vm(ctx, rest[0])
        except Denied as e:
            # Another user's VM answers like a missing one (docs/compatibility.md#retries).
            if e.code == "not-found" and json_flag:
                raise Absent(rest[0])
            raise
        protected(rest[0])
        ctx.update(vm=rest[0], mutating=True)
        return ["delete", rest[0]] + force + json_flag
    if cmd == "ttl" and len(plain) in (1, 2) and not any(a.startswith("-") for a in plain):
        if len(plain) == 2 and plain[1] != "off":
            check_ttl(ctx, plain[1], "the TTL")
        own_vm(ctx, plain[0])
        if len(plain) == 2:
            cap = limits_for(ctx["user"])["max_ttl"]
            if plain[1] == "off" and cap:
                raise Denied("your VMs must keep a TTL of at most %s (max_ttl in %s): dcvm ttl %s %s" % (cap, LIMITS, plain[0], cap), "quota-exceeded")
            ctx.update(vm=plain[0], mutating=True)
        return [cmd] + plain + json_flag
    if cmd == "egress" and len(plain) in (1, 2) and not any(a.startswith("-") for a in plain):
        value = check_egress(ctx, plain[1], "the egress") if len(plain) == 2 else None
        own_vm(ctx, plain[0])
        if value is None:
            return [cmd] + plain + json_flag
        ctx.update(vm=plain[0], mutating=True)
        return [cmd, plain[0], value] + json_flag
    if cmd in ("protect", "unprotect", "share", "unshare") and len(plain) == 1:
        own_vm(ctx, plain[0])
        ctx.update(vm=plain[0], mutating=True)
        return [cmd] + plain
    if cmd == "fix-lock":
        rest = [a for a in plain if a != "--verbose"]
        if len(rest) == 1 and not rest[0].startswith("-"):
            own_vm(ctx, rest[0])
            ctx.update(vm=rest[0], mutating=True)
            return [cmd] + rest + (["--verbose"] if len(rest) < len(plain) else [])
    if cmd == "template" and plain[:1] in (["list"], ["status"], []):
        return argv
    if cmd == "network" and plain[:2] == ["ports", "show"] and len(plain) == 2:
        return argv
    if cmd == "network":
        rest = [a for a in plain if a not in ("-n", "--dry-run")]
        if rest[:1] == ["ports"] and len(rest) == 3 and rest[1] in ("add", "remove"):
            dry = ["--dry-run"] if len(rest) < len(plain) else []
            own_vm(ctx, rest[2])
            ctx.update(vm=rest[2], mutating=not dry)
            return [cmd] + rest + dry
    if cmd == "network" and plain[:1] == ["vnc"] and len(plain) == 3 and plain[1] in ("enable", "disable", "status"):
        own_vm(ctx, plain[2])
        # enable/disable offer to stop a running VM, which needs the user's terminal.
        ctx.update(vm=plain[2], mutating=plain[1] != "status", interactive=plain[1] != "status")
        return argv
    if cmd == "restore":
        return decide_backup(ctx, ["restore"] + args)
    if cmd == "backup":
        return decide_backup(ctx, args)
    if cmd == "whoami" and not plain:
        return argv
    refuse(argv)


# Every command the dcvm script routes, so a typo is told apart from an admin's command.
COMMANDS = {
    "create",
    "create-iso",
    "delete",
    "list",
    "status",
    "start",
    "stop",
    "restart",
    "console",
    "relay",
    "network",
    "backup",
    "restore",
    "storage",
    "storage-cleanup",
    "template",
    "mirror",
    "fix-lock",
    "info",
    "wait",
    "whoami",
    "protect",
    "unprotect",
    "share",
    "unshare",
    "ttl",
    "egress",
    "reap",
    "user",
    "owner",
    "doctor",
    "self-update",
    "update",
    "uninstall",
}
TEMPLATE_SUBS = {"list", "check", "best", "download", "status", "verify"}
SUBCOMMANDS = {
    "network": {"show", "info", "status", "start", "stop", "restart", "leases", "bridge", "ip-forwarding", "ipfwd",
                "config", "ports", "dhcp", "vnc"},
    "network ports": {"setup", "show", "add", "remove", "rules", "apply", "clear", "test"},
    "network dhcp": {"show", "clear", "cleanup", "renew", "files"},
    "template": TEMPLATE_SUBS,
    "mirror": TEMPLATE_SUBS,
    "backup": {"create", "list", "delete", "restore", "export", "import", "ssh-setup", "troubleshoot"},
}
USAGE = {
    "list": "dcvm list [--json]",
    "status": "dcvm status (one VM: dcvm info <vm>)",
    "info": "dcvm info <vm> [--json]",
    "wait": "dcvm wait <vm> [--ready] [--timeout <1-3600>] [--json]",
    "whoami": "dcvm whoami [--json]",
    "protect": "dcvm protect <vm>",
    "unprotect": "dcvm unprotect <vm>",
    "share": "dcvm share <vm>",
    "unshare": "dcvm unshare <vm>",
    "ttl": "dcvm ttl <vm> [<90m|2h|3d>|off] [--json]",
    "egress": "dcvm egress <vm> [open|none|<CIDR>[,<CIDR>...]] [--json]",
    "relay": "dcvm relay <vm> [port]",
    "fix-lock": "dcvm fix-lock <vm> [--verbose]",
    "network ports add": "dcvm network ports add <vm> [--dry-run]",
    "network ports remove": "dcvm network ports remove <vm> [--dry-run]",
    "network ports show": "dcvm network ports show",
    "network vnc": "dcvm network vnc enable|disable|status <vm>",
    "backup create": "dcvm backup create <vm>",
    "backup list": "dcvm backup list [vm]",
    "backup delete": "dcvm backup delete <vm> [YYYYMMDD_HHMMSS|dd.mm.yyyy[-N|-HH:MM:SS]|latest]",
    "backup restore": "dcvm backup restore <vm> [id] [new-name]",
    "backup export": "dcvm backup export <vm> [id|latest] [folder] [--full]",
}


def refuse(argv):
    key, rest = argv[0], argv[1:]
    if key not in COMMANDS:
        raise Denied("unknown command: %s (see dcvm help)" % key, "invalid-argument")
    while key in SUBCOMMANDS and rest and not rest[0].startswith("-"):
        if rest[0] not in SUBCOMMANDS[key]:
            raise Denied("unknown command: dcvm %s %s (see dcvm %s --help)" % (key, rest[0], key), "invalid-argument")
        key, rest = key + " " + rest[0], rest[1:]
    if key in USAGE:
        raise Denied("usage: %s" % USAGE[key], "invalid-argument")
    raise Denied("'%s' needs a dcvm admin" % key)


def decide_backup(ctx, args):
    if not args:
        raise Denied("backup needs a command", "invalid-argument")
    sub, rest = args[0], args[1:]
    if sub == "restore" and any(a == "--base" or a.startswith("--base=") for a in rest):
        raise Denied("'restore --base' needs a dcvm admin")
    yes = []
    if sub in ("delete", "restore") and {"-y", "--yes"} & set(rest):
        yes, rest = ["--yes"], [a for a in rest if a not in ("-y", "--yes")]
    if sub == "create" and len(rest) == 1:
        own_vm(ctx, rest[0])
        # A backup is never larger than the disk's allocated blocks; that much is charged before it is written.
        try:
            need = os.stat(os.path.join(read_config()["DATACENTER_BASE"], "vms", rest[0], rest[0] + "-disk.qcow2")).st_blocks * 512
        except OSError:
            need = 0
        check_quota(ctx["uid"], ctx["user"], 0, 0, gib(need), vms=0)
        ctx.update(vm=rest[0], mutating=True, interactive=True, backup_need=need)
        return ["backup", "create", rest[0]]
    if sub == "list" and len(rest) <= 1:
        if rest:
            check_backup_vm(ctx, rest[0])
        return ["backup", "list"] + rest
    if sub == "delete" and len(rest) in (1, 2):
        day = r"[0-9]{2}\.[0-9]{2}\.[0-9]{4}(-([0-9]+|[0-9]{2}:[0-9]{2}:[0-9]{2}))?"
        if len(rest) == 1:
            # Split with the module's own greedy regex for <vm>-<id>, so both name the same backup.
            m = re.match(r"^(.+)-([0-9]{8}_[0-9]{6}|latest|%s)\Z" % day, rest[0])
            if m:
                vm, bid = m.group(1), m.group(2)
            elif NAME.match(rest[0]):
                # A VM name alone: the module lists its backups and asks which to delete.
                vm, bid = rest[0], None
                ctx["interactive"] = True
            else:
                raise Denied("usage: %s" % USAGE["backup delete"], "invalid-argument")
        else:
            vm, bid = rest[0], strip_vm(rest[0], rest[1])
        if bid is not None:
            t = re.match(r"^([0-9]{4})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})\Z", bid)
            if t:
                bid = "%s.%s.%s-%s:%s:%s" % (t.group(3), t.group(2), t.group(1), t.group(4), t.group(5), t.group(6))
            if bid != "latest" and not re.match(r"^%s\Z" % day, bid):
                raise Denied("usage: %s" % USAGE["backup delete"], "invalid-argument")
        check_backup_vm(ctx, vm)
        backup_lock(ctx, vm)
        ctx["mutating"] = True
        return ["backup", "delete", vm] + ([] if bid is None else [bid])
    if sub == "restore" and 1 <= len(rest) <= 3:
        rest = rest[:1] + [strip_vm(rest[0], a) or "latest" for a in rest[1:2]] + rest[2:]
        if len(rest) >= 2 and not BACKUP_ID.match(rest[1]):
            raise Denied("invalid backup id", "invalid-argument")
        if len(rest) == 3:
            new_vm_name(rest[2])
        check_backup_vm(ctx, rest[0])
        if len(rest) < 3 and not vm_exists(rest[0]) and registry_read(rest[0]) is None:
            # A deleted VM comes back under its own name as a new VM, with a new VM's checks.
            rest = [rest[0], rest[1] if len(rest) == 2 else "latest", rest[0]]
        if len(rest) == 3:
            target = new_vm_name(rest[2])
            # execute() checks the name, then the VM count; only the backup knows its size, so the module checks that.
            ttl = default_ttl(limits_for(ctx["user"]))
            # A restored VM has no --ttl of its own: it gets the caller's default_ttl, or lives as long as max_ttl allows.
            ctx.update(vm=target, new_vm=True, quota=(0, 0, 0), expires_in=ttl_seconds(ttl) if ttl else None)
            cap = limits_for(ctx["user"])["egress"]
            if cap != "open":
                # The module clamps the backup's egress to it, and gives it to a backup made before 1.0.
                ctx.setdefault("env", {})["DCVM_EGRESS_CAP"] = cap
        else:
            own_vm(ctx, rest[0])
            if ctx["origin"] != "terminal" and not yes:
                raise Denied("restoring over a VM without a terminal needs --yes", "invalid-argument")
            protected(rest[0])
            # The restore replaces the VM's own charge, so a backup of the same size always fits.
            ctx.update(vm=rest[0], quota_limits=check_quota(ctx["uid"], ctx["user"], 0, 0, 0, exclude=rest[0]))
        ctx.update(mutating=True, interactive=True)
        return ["backup", "restore"] + rest + yes
    if sub == "export" and 1 <= len(rest) - rest.count("--full") <= 3:
        full = ["--full"] if "--full" in rest else []
        rest = [a for a in rest if a != "--full"]
        rest = rest[:1] + [strip_vm(rest[0], a) for a in rest[1:2]] + rest[2:]
        if len(rest) >= 2 and not rest[1].startswith("fd:") and not BACKUP_ID.match(rest[1]):
            raise Denied("invalid backup id", "invalid-argument")
        check_backup_vm(ctx, rest[0])
        if not rest[-1].startswith("fd:") or any(a.startswith("fd:") for a in rest[:-1]):
            raise Denied("export writes to a file you pass", "invalid-argument")
        ctx["export_fd"] = export_fd(ctx, fd_ref(ctx, rest[-1]))
        # Not mutating: a client that goes away cancels the export.
        backup_lock(ctx, rest[0])
        return ["backup", "export"] + [a for a in rest if not a.startswith("fd:")] + full
    refuse(["backup"] + args)


def backup_lock(ctx, vm):
    # A stale backup of a name now owned by someone else must not take that VM's lock.
    owns = registry_read(vm) is not None and owner_of(vm) == ctx["uid"]
    ctx.update(vm=vm, lock=None if owns else "backup-%d-%s" % (ctx["uid"], vm))


def export_fd(ctx, fd):
    # Root writes the package through this descriptor, so only the caller's own write access may count.
    flags = fcntl.fcntl(fd, fcntl.F_GETFL)
    if not stat.S_ISREG(os.fstat(fd).st_mode) or flags & getattr(os, "O_PATH", 0) or (flags & os.O_ACCMODE) not in (os.O_WRONLY, os.O_RDWR):
        raise Denied("export writes to a regular file you opened for writing", "invalid-argument")
    # dcvm's own messages would be written into the archive.
    if any(os.path.samestat(os.fstat(fd), os.fstat(o)) for o in ctx.get("output_fds", ())):
        raise Denied("export cannot write to the file your output goes to", "invalid-argument")
    return fd


def strip_vm(vm, bid):
    return bid[len(vm) + 1:] if bid.startswith(vm + "-") else bid


def check_backup_vm(ctx, vm):
    if not NAME.match(vm) or vm in RESERVED:
        raise Denied("invalid VM name: %s" % vm, "invalid-argument")
    base = read_config()["DATACENTER_BASE"]
    own = re.compile(re.escape(vm) + r"-[0-9]{8}_[0-9]{6}\Z")
    folders = [f for f in os.listdir(os.path.join(base, "backups")) if own.match(f)] if os.path.isdir(os.path.join(base, "backups")) else []
    for f in folders:
        try:
            with open(os.path.join(base, "backups", f, "owner")) as fh:
                if fh.read().strip() != str(ctx["uid"]):
                    continue
        except OSError:
            continue
        return
    if registry_read(vm) and owner_of(vm) == ctx["uid"]:
        return
    raise Denied("no backups of %s that are yours" % vm, "not-found")


def protected(vm):
    entry = registry_read(vm) or {}
    if entry.get("protected") == "1":
        raise Denied("%s is protected: dcvm unprotect %s first" % (vm, vm))


def module_env_base():
    return {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME": "/root", "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8",
            "LIBVIRT_DEFAULT_URI": "qemu:///system"}


def forwarded_env(ctx, req):
    given = req.get("env") if isinstance(req.get("env"), dict) else {}
    env = {"NO_COLOR": "1"} if given.get("NO_COLOR") else {}
    if given.get("DCVM_VERBOSE") in ("0", "1"):
        env["DCVM_VERBOSE"] = given["DCVM_VERBOSE"]
    for k in PORT_ENV:
        v = given.get(k)
        # Users get dcvm's own ranges; the module reads these in arithmetic, so only digits pass.
        if v is None or ctx["role"] == "user":
            continue
        if not isinstance(v, str) or not re.fullmatch(r"[0-9]{4,5}", v) or not 1024 <= int(v) <= 65000:
            raise Denied("%s must be a port number from 1024 to 65000" % k, "invalid-argument")
        env[k] = v
    return env


def module_env(ctx, req):
    env = module_env_base()
    env.update(ctx.get("env") or {})
    term = req.get("term") or "dumb"
    env["TERM"] = term if TERM.match(term) else "dumb"
    cols = req.get("cols")
    if isinstance(cols, int) and 20 <= cols <= 1000:
        env["UI_COLS"] = str(cols)
    env["DCVM_CALLER_UID"] = str(ctx["uid"])
    env["DCVM_CALLER_USER"] = ctx["user"]
    env["DCVM_CALLER_ROLE"] = ctx["role"]
    env["DCVM_ORIGIN"] = ctx["origin"]
    if ctx.get("quota_limits"):
        env["DCVM_QUOTA_LIMITS"] = ctx["quota_limits"]
    if ctx.get("retry") and ctx.get("iso_fd") is not None:
        env["DCVM_ISO_BYTES"] = str(os.fstat(ctx["iso_fd"]).st_size)
    if ctx.get("vm") and not ctx.get("lock"):
        # The per-VM locks execute() holds; the module takes any other VM's itself.
        env["DCVM_VM_LOCKS"] = " ".join(ctx.get("vms") or [ctx["vm"]])
    if ctx.get("vm"):
        # Bash's default read timeout: a question nobody answers must not keep the VM's lock.
        env["TMOUT"] = "300"
    return env


def stage_iso(ctx, fd, vm):
    st = os.fstat(fd)
    flags = fcntl.fcntl(fd, fcntl.F_GETFL)
    if not stat.S_ISREG(st.st_mode) or flags & getattr(os, "O_PATH", 0) or (flags & os.O_ACCMODE) == os.O_WRONLY:
        raise Denied("the ISO must be a regular file you opened for reading", "invalid-argument")
    if st.st_size > MAX_ISO:
        raise Denied("the ISO is larger than 16 GB", "invalid-argument")
    if st.st_size > ctx.get("iso_bytes", st.st_size):
        raise Denied("the ISO changed while it was being copied", "busy")
    base = read_config()["DATACENTER_BASE"]
    vm_dir = os.path.join(base, "vms", vm)
    # Users' names were checked when reserved; anyone else must not stage into (or later remove) a folder in use.
    if not ctx.get("reserved") and (domain_defined(vm) or os.path.lexists(vm_dir)):
        raise Denied("VM %s already exists (or %s is left over)" % (vm, vm_dir), "exists")
    fs = os.statvfs(base)
    if fs.f_bavail * fs.f_frsize < st.st_size + 2 * 1024 ** 3:
        raise Denied("not enough free space in %s for the ISO (and 2 GB to spare); ask an admin" % base, "quota-exceeded")
    vm_dir = os.path.join(base, "vms", vm)
    os.makedirs(vm_dir, mode=0o711, exist_ok=True)
    os.chmod(vm_dir, 0o711)
    dest = os.path.join(vm_dir, "installer.iso")
    out = os.open(dest + ".part", os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    try:
        os.lseek(fd, 0, os.SEEK_SET)
        copied = 0
        while True:
            chunk = os.read(fd, 4 * 1024 * 1024)
            if not chunk:
                break
            copied += len(chunk)
            # The caller's file may grow after the size check.
            if copied > st.st_size:
                raise Denied("the ISO changed while it was being copied", "busy")
            view = memoryview(chunk)
            while view:
                view = view[os.write(out, view):]
        if copied != st.st_size:
            raise Denied("the ISO changed while it was being copied", "busy")
    except BaseException:
        os.unlink(dest + ".part")
        raise
    finally:
        os.close(out)
    os.replace(dest + ".part", dest)
    ctx["staged_dir"] = vm_dir
    return dest


def clip(text, n=200):
    return text if len(text) <= n else "%s…(%d bytes)" % (text[:n], len(text.encode(errors="replace")))


def audit(ctx, argv, decision, rc=None, reason=None, started=None, extra=None):
    shown = "<malformed>"
    if isinstance(argv, list):
        shown = [clip(a) for a in redact(argv[:64])] + (["…(%d more)" % (len(argv) - 64)] if len(argv) > 64 else [])
    rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "uid": ctx.get("uid"), "user": ctx.get("user"),
           "role": ctx.get("role"), "origin": ctx.get("origin"), "pid": ctx.get("pid"),
           "argv": shown, "decision": decision}
    if rc is not None:
        rec["exit"] = rc
    if reason:
        rec["reason"] = clip(redact_text(reason, argv) if isinstance(argv, list) else reason)
    if started:
        rec["seconds"] = round(time.time() - started, 1)
    rec.update(extra or {})
    line = json.dumps(rec, ensure_ascii=True)
    try:
        os.makedirs(os.path.dirname(AUDIT), mode=0o750, exist_ok=True)
        fd = os.open(AUDIT, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o640)
        os.write(fd, (line + "\n").encode())
        os.close(fd)
    except OSError:
        pass
    print(line, file=sys.stderr, flush=True)


def take_slot(uid):
    d = os.path.join(RUN, "conn")
    os.makedirs(d, mode=0o700, exist_ok=True)
    for n in range(MAX_PER_UID):
        fd = os.open(os.path.join(d, "%d-%d" % (uid, n)), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            os.close(fd)
    raise Denied("you already have %d dcvm commands running; wait for one to finish" % MAX_PER_UID, "busy")


def recv_request(conn):
    # One deadline for the whole request: a client trickling bytes must not hold its slot.
    deadline = time.monotonic() + REQUEST_TIMEOUT
    data, fds = b"", []
    while len(data) < 4 or len(data) < 4 + struct.unpack(">I", data[:4])[0]:
        left = deadline - time.monotonic()
        if left <= 0:
            raise Denied("the request took too long to arrive")
        conn.settimeout(left)
        try:
            msg, anc, flags, _ = conn.recvmsg(65536, socket.CMSG_SPACE(MAX_FDS * 4))
        except socket.timeout:
            raise Denied("the request took too long to arrive")
        for level, kind, payload in anc:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                fds += list(struct.unpack("%di" % (len(payload) // 4), payload[: len(payload) - len(payload) % 4]))
        if flags & socket.MSG_CTRUNC:
            raise Denied("too many files passed", "invalid-argument")
        if not msg:
            raise Denied("connection closed")
        data += msg
        if len(data) >= 4 and struct.unpack(">I", data[:4])[0] > MAX_REQUEST:
            raise Denied("request too large", "invalid-argument")
    length = struct.unpack(">I", data[:4])[0]
    if len(data) != 4 + length:
        raise Denied("malformed request", "invalid-argument")
    try:
        req = json.loads(data[4:].decode())
    except (ValueError, RecursionError):
        raise Denied("malformed request", "invalid-argument")
    if not isinstance(req, dict):
        raise Denied("malformed request", "invalid-argument")
    # True == 1 in Python, so the type is checked too.
    if type(req.get("v")) is not int or not OLDEST_PROTOCOL <= req["v"] <= PROTOCOL:
        raise Denied("this dcvm client (protocol %s) and the dcvm service (protocol %s) don't match; use the dcvm "
                     "installed on this host, or ask an admin to reinstall it: sudo dcvm self-update --force"
                     % (clip(repr(req.get("v")), 20), "-".join(map(str, sorted({OLDEST_PROTOCOL, PROTOCOL})))), "version-mismatch")
    if not isinstance(req.get("secrets") or {}, dict) or not isinstance(req.get("term") or "", str):
        raise Denied("malformed request", "invalid-argument")
    try:
        # JSON can carry a lone surrogate ("\ud800"), which no command line or message can.
        json.dumps(req, ensure_ascii=False).encode()
    except UnicodeEncodeError:
        raise Denied("an argument or setting is not valid UTF-8 text", "invalid-argument")
    except RecursionError:
        raise Denied("malformed request", "invalid-argument")
    for k in ("password", "root_password"):
        v = (req.get("secrets") or {}).get(k)
        # The module's rule, checked here so a bad password is told as such before any quota.
        if v is not None and (not isinstance(v, str) or not 4 <= len(v) <= 128 or re.search("[\n\r\x85\u2028\u2029]", v)):
            raise Denied("the %s must be 4-128 characters on one line" % k.replace("_", " "), "invalid-argument")
    return req, fds


def send(conn, obj):
    data = json.dumps(obj).encode()
    try:
        conn.settimeout(10)
        conn.sendall(struct.pack(">I", len(data)) + data)
    except OSError:
        pass


def printable(text):
    # Messages echo arguments: no escape sequences reach the caller's terminal (print_error's rule).
    return re.sub("[\x00-\x1f\x7f]", "?", text)


def say(fd, text, req):
    """True once the caller's descriptor took the message."""
    if fd is None:
        return False
    text = printable(text)
    env = req.get("env") if isinstance(req.get("env"), dict) else {}
    # common.sh's rule for colour.
    colour = os.isatty(fd) and not env.get("NO_COLOR") and req.get("term") != "dumb"
    return write_some(fd, ("\033[0;31m✗\033[0m %s\n" % text if colour else "error: %s\n" % text).encode()) is not None


WRITING = False
WRITE_ERRNO = 0


def _alarm(_sig, _frame):
    # A late alarm must not raise in whatever code runs after the write.
    if WRITING:
        raise TimeoutError


def write_some(fd, data):
    # The caller's descriptor stays blocking (its flags are shared with the caller), so an alarm bounds a stuck write.
    global WRITING, WRITE_ERRNO
    signal.signal(signal.SIGALRM, _alarm)
    signal.setitimer(signal.ITIMER_REAL, WRITE_TIMEOUT)
    try:
        try:
            WRITING = True
            return os.write(fd, data[:4096])
        finally:
            WRITING = False
    except OSError as e:
        WRITE_ERRNO = e.errno
        return None
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)


def run_module(ctx, conn, argv, req, fds):
    env = module_env(ctx, req)
    stdin = subprocess.DEVNULL
    if ctx.get("interactive") and fds.get("stdin") is not None and os.isatty(fds["stdin"]):
        stdin = fds["stdin"]
    pass_fds = []
    secrets = req.get("secrets") or {}
    if secrets:
        r, w = os.pipe()
        for k in ("password", "root_password", "tailscale_authkey"):
            v = secrets.get(k)
            if isinstance(v, str) and v and "\n" not in v and len(v) <= 4096:
                os.write(w, ("%s=%s\n" % (k, v)).encode())
        os.close(w)
        env["DCVM_SECRETS_FD"] = str(r)
        pass_fds.append(r)
    if ctx.get("pubkey_file"):
        env["DCVM_SSH_PUBKEY_FILE"] = ctx["pubkey_file"]
    if ctx.get("export_fd") is not None:
        env["DCVM_EXPORT_FD"] = str(ctx["export_fd"])
        pass_fds.append(ctx["export_fd"])
    pass_fds += ctx.get("keep_fds", [])
    if DRY_RUN:
        shown = {k: v for k, v in env.items() if k.startswith("DCVM_") and k != "DCVM_SECRETS_FD" or k in ("NO_COLOR",) + PORT_ENV}
        out = json.dumps({"argv": argv, "env": shown, "stdin_tty": stdin is not subprocess.DEVNULL,
                          "secrets": sorted(k for k in secrets if secrets.get(k))})
        os.write(fds.get("stdout", 1), (out + "\n").encode())
        return 0
    # The module writes to us, never to a caller's descriptor that could stall it while it holds locks;
    # only an interactive terminal is handed over as it is.
    child, outs = {}, []
    for name in ("stdout", "stderr"):
        fd = fds.get(name)
        if fd is None or (stdin is not subprocess.DEVNULL and os.isatty(fd)):
            child[name] = fd
            continue
        if os.isatty(fd):
            # A pty of our own keeps colours and progress lines for a terminal.
            r, w = os.openpty()
            attrs = termios.tcgetattr(w)
            attrs[1] &= ~termios.OPOST
            termios.tcsetattr(w, termios.TCSANOW, attrs)
        else:
            r, w = os.pipe()
        child[name] = w
        outs.append([r, fd, bytearray()])
    env["DCVM_CANCEL_FILE"] = cancel = os.path.join(RUN, "cancel-%d" % os.getpid())
    try:
        os.unlink(cancel)
    except FileNotFoundError:
        pass
    proc = subprocess.Popen([DCVM] + argv, env=env, stdin=stdin, stdout=child["stdout"],
                            stderr=child["stderr"], pass_fds=pass_fds, start_new_session=True, close_fds=True)
    ctx["proc"] = proc
    for fd in pass_fds:
        if fd != ctx.get("export_fd") and fd not in ctx.get("keep_fds", []):
            os.close(fd)
    for name, fd in child.items():
        if fd is not None and fd != fds.get(name):
            os.close(fd)
    cancelled, ended, wrote, escalate, lost = False, None, 0, [], False
    while True:
        if ended is None and proc.poll() is not None:
            ended = time.monotonic()
        while ended is None and escalate and time.monotonic() >= escalate[0][0]:
            signal_group(proc, escalate.pop(0)[1])
        if ended is not None:
            now = time.monotonic()
            for o in outs:
                # Background children may keep the pipes open; what they write after the module ends is dropped.
                if o[0] is not None and now > ended + 2:
                    os.close(o[0])
                    o[0] = None
            # What is left goes to a caller that keeps reading (a pager may pause); with a VM's lock held, briefly.
            if not any(o[0] is not None or o[2] for o in outs) or now > max(ended, wrote) + (2 if ctx.get("vm") else 60):
                break
        reads = [o[0] for o in outs if o[0] is not None] + ([] if cancelled else [conn])
        try:
            ready, writable, _ = select.select(reads, [o[1] for o in outs if o[2]], [], 0.5)
        except (OSError, ValueError):
            ready, writable = [], []
            time.sleep(0.5)
        for o in outs:
            if o[0] in ready:
                try:
                    data = os.read(o[0], 65536)
                except OSError:
                    data = b""
                if not data:
                    os.close(o[0])
                    o[0] = None
                elif o[1] is not None and len(o[2]) < MAX_PENDING:
                    o[2] += data
            if o[2] and o[1] in writable:
                n = write_some(o[1], o[2])
                if n is None:
                    if not lost and o[1] == fds.get("stdout"):
                        lost = "pipe" if WRITE_ERRNO == errno.EPIPE else "full"
                    o[1] = None
                    o[2].clear()
                else:
                    del o[2][:n]
                    wrote = time.monotonic()
        if conn in ready:
            try:
                data = conn.recv(64)
            except OSError:
                data = b""
            if not data:
                cancelled = True
                if not ctx.get("mutating"):
                    signal_group(proc, signal.SIGTERM)
                    try:
                        proc.wait(5)
                    except subprocess.TimeoutExpired:
                        signal_group(proc, signal.SIGKILL)
                elif stdin is not subprocess.DEVNULL:
                    # It reads the caller's terminal, which is the shell's again: pass on the Ctrl-C it never got.
                    signal_group(proc, signal.SIGINT)
                    now = time.monotonic()
                    escalate = [(now + CANCEL_GRACE, signal.SIGTERM), (now + CANCEL_GRACE + 5, signal.SIGKILL)]
                else:
                    # A signal could land while the VM is being changed: the module stops only its --wait.
                    try:
                        open(cancel, "x").close()
                    except OSError:
                        pass
    for o in outs:
        if o[0] is not None:
            os.close(o[0])
    rc = proc.wait()
    try:
        os.unlink(cancel)
    except FileNotFoundError:
        pass
    if rc == 0 and lost == "pipe":
        # A reader that quit early (dcvm list | head -1): the 141 root's own dcvm gets from SIGPIPE, without a message.
        return 141
    if rc == 0 and lost:
        # A caller whose output was lost (stdout closed or full) must not read success.
        say(fds.get("stderr"), "the output could not be written (stdout is closed or full)", req)
        return 1
    # A signal death is -N here; callers expect the shell's 128+N.
    return 128 - rc if rc < 0 else rc


def signal_group(proc, sig):
    try:
        os.killpg(proc.pid, sig)
    except ProcessLookupError:
        pass


def handle(conn):
    ctx = {"origin": "unknown"}
    started = time.time()
    req, files, argv = {}, [], []
    try:
        pid, uid, _gid = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
        ctx.update(uid=uid, pid=pid, user=user_name(uid), role=role_of(uid))
        if ctx["role"] is None:
            raise Denied("you are not in the %s group; ask an admin: sudo dcvm user add %s" % (USER_GROUP, ctx["user"]))
        if ctx["role"] == "user":
            ctx["slot"] = take_slot(uid)
        req, files = recv_request(conn)
        if len(files) > MAX_FDS:
            raise Denied("too many files passed", "invalid-argument")
        fdmap = {}
        for name in ("stdin", "stdout", "stderr"):
            i = req.get(name)
            if isinstance(i, int) and 0 <= i < len(files):
                fdmap[name] = files[i]
        ctx["files"] = {i: fd for i, fd in enumerate(files)}
        ctx["output_fds"] = [fdmap[n] for n in ("stdout", "stderr") if n in fdmap]
        # A client may say "agent" on a terminal, never "terminal" without one.
        ttys = all(fdmap.get(n) is not None and os.isatty(fdmap[n]) for n in ("stdin", "stdout"))
        ctx["origin"] = "terminal" if req.get("origin") == "terminal" and ttys else "agent"
        argv = req.get("argv")
        if not isinstance(argv, list) or not all(isinstance(a, str) and "\0" not in a for a in argv):
            raise Denied("malformed request", "invalid-argument")
        if len(argv) > 64:
            raise Denied("too many arguments (at most 64)", "invalid-argument")
        if any(len(a) > 4096 for a in argv):
            raise Denied("an argument is longer than 4096 characters", "invalid-argument")
        ctx["env"] = forwarded_env(ctx, req)
        if ctx["role"] == "user":
            final = decide_user(ctx, argv)
        else:
            final = admin_argv(ctx, argv)
        if final[:1] == ["relay"]:
            rc = relay(ctx, conn, final, req, fdmap)
        else:
            # Logged before the module runs, so a request killed midway still leaves a trace.
            audit(ctx, argv, "start")
            rc = execute(ctx, conn, final, req, fdmap)
        audit(ctx, argv, "allow", rc=rc, started=started, extra=ctx.get("relay_end"))
        send(conn, dict({"v": PROTOCOL, "exit": rc}, **ctx.get("relay_error", {})))
    except Absent as e:
        out = fdmap_get(req, files, "stdout")
        rc = 0
        if out is not None and write_some(out, (json.dumps({"api": API, "name": str(e), "deleted": False}, separators=(",", ":")) + "\n").encode()) is None:
            rc = 141 if WRITE_ERRNO == errno.EPIPE else 1
        audit(ctx, argv, "allow", rc=rc, started=started)
        send(conn, {"v": PROTOCOL, "exit": rc})
    except Denied as e:
        err = fdmap_get(req, files, "stderr")
        shown = say(err, redact_text(str(e), argv) if isinstance(argv, list) else str(e), req)
        audit(ctx, argv, "deny", reason=str(e), started=started)
        # Refused before the request was read, or its stderr can't be written: only the client can show the reason.
        send(conn, {"v": PROTOCOL, "exit": EXIT[e.code], "code": e.code, "error": printable(str(e)), "show": not shown})
    except Exception as e:
        audit(ctx, argv, "error", reason=str(e), started=started)
        send(conn, {"v": PROTOCOL, "exit": 70, "code": "internal", "error": "dcvm server: %s" % e})


def fdmap_get(req, files, name):
    i = req.get(name) if isinstance(req, dict) else None
    return files[i] if isinstance(i, int) and 0 <= i < len(files) else None


def admin_argv(ctx, argv):
    if argv[:1] == ["relay"]:
        return decide_relay(ctx, argv)
    final = list(argv)
    for i, a in enumerate(final):
        if a.startswith("fd:"):
            fd = fd_ref(ctx, a)
            st = os.fstat(fd)
            if stat.S_ISREG(st.st_mode) and final[0] in ("create", "create-iso") and i > 0 and final[i - 1] in ("-o", "--os", "--iso"):
                ctx["iso_fd"] = fd
                final[i] = "@ISO@"
            elif final[:2] == ["backup", "export"]:
                ctx["export_fd"] = export_fd(ctx, fd)
                final[i] = None
            elif final[:2] == ["backup", "import"] or final[0] == "import" or \
                    final[i - 1] == "--base" and (final[:2] == ["backup", "restore"] or final[0] == "restore"):
                # Root reopens it by path, so only a file the caller opened for reading may count.
                flags = fcntl.fcntl(fd, fcntl.F_GETFL)
                if not stat.S_ISREG(st.st_mode) or flags & getattr(os, "O_PATH", 0) or (flags & os.O_ACCMODE) == os.O_WRONLY:
                    raise Denied("%s reads a regular file you opened for reading" % ("restore --base" if final[i - 1] == "--base" else "import"), "invalid-argument")
                final[i] = "/proc/self/fd/%d" % fd
                ctx.setdefault("keep_fds", []).append(fd)
            else:
                raise Denied("unexpected file argument", "invalid-argument")
    final = [a for a in final if a is not None]
    vms = admin_vms(final)
    if vms:
        ctx.update(vm=vms[0], vms=vms, new_vm=final[0] in ("create", "create-iso"))
    ctx["mutating"] = True
    ctx["interactive"] = True
    return final


def admin_vms(argv):
    """The VMs an admin's command changes, so it waits for the same per-VM locks as a user's."""
    pos = [a for i, a in enumerate(argv) if not a.startswith("-") and (i == 0 or argv[i - 1] != "--base")]
    names = []
    if argv[:1] in (["create"], ["create-iso"]) and len(argv) > 1 and not argv[1].startswith("-"):
        names = argv[1].split(",")
    elif pos[:1] in (["delete"], ["owner"], ["protect"], ["unprotect"], ["share"], ["unshare"], ["start"], ["stop"], ["restart"], ["fix-lock"]):
        names = pos[1:2]
    elif pos[:1] in (["ttl"], ["egress"]) and len(pos) == 3:
        names = pos[1:2]
    elif pos[:2] == ["backup", "create"]:
        names = pos[2:3]
    elif pos[:1] == ["restore"] or pos[:2] == ["backup", "restore"]:
        rest = pos[1:] if pos[0] == "restore" else pos[2:]
        names = rest[2:3] or rest[:1]
    elif pos[:2] == ["backup", "import"]:
        # Without a new name the target is named inside the archive; the module's restore takes its lock.
        names = pos[3:4]
    elif pos[:2] == ["network", "ports"] and pos[2:3] in (["add"], ["remove"]) or pos[:2] == ["network", "vnc"] and pos[2:3] in (["enable"], ["disable"]):
        names = pos[3:4]
    return [n for n in dict.fromkeys(n.strip() for n in names) if NAME.match(n) and n not in RESERVED]


def name_taken(vm):
    vm_dir = os.path.join(read_config()["DATACENTER_BASE"], "vms", vm)
    if domain_defined(vm) or registry_read(vm) is not None or os.path.lexists(vm_dir):
        raise Denied("the name %s is taken" % vm, "exists")
    return vm_dir


def own_retry(ctx, vm, settled):
    """The caller's own VM that create compares its spec with (docs/compatibility.md#retries); unsettled, also one still being made."""
    entry = registry_read(vm) or {}
    if entry.get("owner_uid") != str(ctx["uid"]):
        return False
    if not settled and entry.get("state") == "creating":
        return True
    return bool(entry.get("spec")) and domain_known(vm) is True


def execute(ctx, conn, argv, req, fds):
    vm = ctx.get("vm")
    held = []
    reserve = ctx.get("new_vm") and vm and ctx["role"] == "user"
    # Only a create compares specs; any other new name (a restore's target) must be free.
    retry = ctx.get("new_vm") and vm and argv[0] in ("create", "create-iso") and own_retry(ctx, vm, False)
    try:
        if reserve and not retry:
            # Before the VM's lock too, so asking for a taken name never holds up its owner.
            try:
                name_taken(vm)
            except Denied as e:
                # The owner's same create recorded itself during this check; it is settled under the lock below.
                if e.code != "exists" or not own_retry(ctx, vm, False):
                    raise
        if vm:
            # Sorted, so two commands naming the same VMs can't each hold one the other waits for.
            for name in [ctx["lock"]] if ctx.get("lock") else ["vm-" + n for n in sorted(ctx.get("vms") or [vm])]:
                held.append(lock(name))
        if ctx["role"] == "user" and vm and not ctx.get("new_vm"):
            # The policy ran before the lock; a request that waited must not act on a VM that changed hands meanwhile.
            again = {k: ctx[k] for k in ("uid", "user", "role", "origin", "files")}
            decide_user(again, req["argv"])
            # A VM deleted meanwhile (the reaper) would come back from its backup without its owner, TTL or quota.
            if again.get("lock") != ctx.get("lock") or again.get("new_vm"):
                raise Denied("%s changed while this command waited; run it again" % vm, "busy")
        if ctx["role"] != "root" and vm and not ctx.get("lock") and argv[0] not in ("ttl", "delete", "info"):
            # Taking an expired VM's lock again and again would keep the reaper off it.
            for n in ctx.get("vms") or [vm]:
                # A crashed delete's tombstone: the VM is half gone, and only delete (or the reaper) finishes it.
                if (registry_read(n) or {}).get("state") == "deleting":
                    raise Denied("%s is being deleted; dcvm delete %s finishes it" % (n, n))
                expires = (registry_read(n) or {}).get("expires", "")
                if expires.isdigit() and int(expires) <= time.time():
                    raise Denied("the TTL of %s has ended, so it is about to be deleted; renew it first: dcvm ttl %s 1h (or delete it)" % (n, n))
        if ctx.get("backup_need") is not None:
            # Checked and reserved under the global lock: two backups can't both fit in the same free quota.
            held.append(lock("global"))
            check_quota(ctx["uid"], ctx["user"], 0, 0, gib(ctx["backup_need"]), vms=0)
            check_reserves(limits_for(ctx["user"]), None)
            os.makedirs(os.path.join(RUN, "reserve"), mode=0o700, exist_ok=True)
            ctx["reservation"] = os.path.join(RUN, "reserve", "%d-%d" % (ctx["uid"], os.getpid()))
            with open(ctx["reservation"], "w") as f:
                f.write("%d\n" % ctx["backup_need"])
            os.close(held.pop())
        if ctx.get("new_vm") and vm and argv[0] in ("create", "create-iso"):
            # Settled under the lock: a create that was still running, even one not yet recorded, has finished or given up.
            ctx["retry"] = retry = own_retry(ctx, vm, True)
        if reserve and retry:
            # The module answers for the existing VM before any quota counts; the limits matter only should the VM vanish.
            ctx["quota_limits"] = check_quota(ctx["uid"], ctx["user"], 0, 0, 0, exclude=vm, vms=0)
        elif reserve:
            held.append(lock("global"))
            # Nothing was there, so whatever a failed run leaves in it is ours to remove.
            ctx["staged_dir"] = name_taken(vm)
            cpus, memory, disk = ctx["quota"]
            ctx["quota_limits"] = check_quota(ctx["uid"], ctx["user"], cpus, memory, disk)
            # Under the global lock, so two creates can't both take the last room the host keeps.
            room = check_reserves(limits_for(ctx["user"]), memory)
            if room is not None:
                # A restore's memory (and a prompt's answer) is known only to the module, so within_quota holds it to the reserve.
                ctx.setdefault("env", {})["DCVM_MEMORY_CEILING_MB"] = str(room)
            entry = {"owner_uid": ctx["uid"], "owner": ctx["user"], "state": "creating",
                     "cpus": cpus, "memory_mb": memory, "disk_gb": disk, "created": int(time.time())}
            if ctx.get("expires_in"):
                entry["expires"] = entry["created"] + ctx["expires_in"]
            registry_write(vm, entry)
            os.close(held.pop())
            ctx["reserved"] = vm
        try:
            if ctx.get("iso_fd") is not None:
                if not vm:
                    raise Denied("VM name required", "invalid-argument")
                # A retry's ISO is compared by size (DCVM_ISO_BYTES), never copied over the VM's own.
                path = os.path.join(read_config()["DATACENTER_BASE"], "vms", vm, "installer.iso") if retry \
                    else stage_iso(ctx, ctx["iso_fd"], vm)
                argv = [path if a == "@ISO@" else a for a in argv]
            if ctx["role"] != "root" and argv[0] in ("create", "create-iso"):
                write_pubkey(ctx, req)
            rc = run_module(ctx, conn, argv, req, fds)
        except BaseException:
            rc = None
            raise
        finally:
            # Never remove the folder under a module that still runs.
            if rc is None and ctx.get("reserved") and (ctx.get("proc") is None or ctx["proc"].poll() is not None) \
                    and domain_known(vm) is False:
                release_reservation(ctx, vm)
        # A declined or failed create may exit 0 too; only a defined domain makes the VM real.
        known = domain_known(vm) if ctx.get("staged_dir") or ctx.get("reserved") else True
        if known is None:
            say(fds.get("stderr"), "libvirt did not answer, so dcvm kept the record and folder of %s; check it with: dcvm info %s" % (vm, vm), req)
            return rc or 69
        if ctx.get("staged_dir") and not ctx.get("reserved") and not known and not DRY_RUN:
            subprocess.run(["rm", "-rf", "--", ctx["staged_dir"]])
        if ctx.get("reserved"):
            entry = registry_read(vm) or {}
            if not known:
                release_reservation(ctx, vm)
            elif entry.get("state") == "creating":
                entry["state"] = "ready"
                registry_write(vm, entry)
            elif ctx.get("iso_gb"):
                # The module recorded only the disk; the reservation already held both.
                entry["disk_gb"] = int(entry.get("disk_gb") or 0) + ctx["iso_gb"]
                registry_write(vm, entry)
        return rc
    finally:
        for fd in held:
            os.close(fd)
        for f in (ctx.get("pubkey_file"), ctx.get("reservation")):
            try:
                if f:
                    os.unlink(f)
            except OSError:
                pass


def release_reservation(ctx, vm):
    try:
        os.unlink(registry_path(vm))
    except OSError:
        pass
    if ctx.get("staged_dir") and not DRY_RUN:
        subprocess.run(["rm", "-rf", "--", ctx["staged_dir"]])


def write_pubkey(ctx, req):
    key = req.get("pubkey")
    if not isinstance(key, str) or not key.strip():
        return
    key = key.strip().splitlines()[0]
    if len(key) > 16384 or not re.match(r"^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-[a-z0-9@.-]+) [A-Za-z0-9+/=]+( [^\x00-\x1f]*)?\Z", key):
        raise Denied("your SSH public key is not in a format dcvm accepts", "invalid-argument")
    os.makedirs(os.path.join(RUN, "keys"), mode=0o700, exist_ok=True)
    path = os.path.join(RUN, "keys", "%d-%d.pub" % (ctx["uid"], os.getpid()))
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    os.write(fd, (key + "\n").encode())
    os.close(fd)
    ctx["pubkey_file"] = path


def decide_relay(ctx, argv):
    args = argv[1:]
    if "--json" in args:
        raise Denied("dcvm relay has no --json output", "invalid-argument")
    if not 1 <= len(args) <= 2 or any(a.startswith("-") for a in args):
        raise Denied("usage: %s" % USAGE["relay"], "invalid-argument")
    port = args[1] if len(args) == 2 else "22"
    if not re.fullmatch(r"[1-9][0-9]{0,4}", port) or int(port) > 65535:
        raise Denied("the port must be a number from 1 to 65535: %s" % port, "invalid-argument")
    if ctx["role"] == "user":
        own_vm(ctx, args[0])
    elif not NAME.match(args[0]) or args[0] in RESERVED:
        raise Denied("invalid VM name: %s" % args[0], "invalid-argument")
    ctx["vm"] = args[0]
    return ["relay", args[0], port]


def free_slot(prefix, n):
    d = os.path.join(RUN, "relay")
    os.makedirs(d, mode=0o700, exist_ok=True)
    for i in range(n):
        fd = os.open(os.path.join(d, "%s-%d" % (prefix, i)), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            os.close(fd)
    return None


def take_relay_slot(ctx):
    held = []
    if ctx["role"] == "user":
        n = limits_for(ctx["user"])["relays"]
        held.append(free_slot(str(ctx["uid"]), n))
        if held[-1] is None:
            raise Denied("you already have %d relays open (relays in %s); close one first" % (n, LIMITS), "busy")
    # At most half of the socket's 64 connections, so commands always get through.
    held.append(free_slot("host", RELAY_HOST_MAX))
    if held[-1] is None:
        for fd in held[:-1]:
            os.close(fd)
        raise Denied("the host already has %d relays open; try again later" % RELAY_HOST_MAX, "busy")
    return held


def relay_allowed(ctx, first, now):
    if role_of(ctx["uid"]) is None:
        return False
    if first is None:
        return ctx["role"] != "user"
    if now is None or now.get("state") == "deleting" or now.get("created") != first.get("created"):
        return False
    return ctx["role"] != "user" or now.get("owner_uid") == str(ctx["uid"])


def relay_address(ctx, req, vm, port):
    env = module_env(ctx, req)
    env["DCVM_RELAY_RESOLVE"] = "1"
    env["DCVM_ERROR_FILE"] = errfile = os.path.join(RUN, "relay-error-%d" % os.getpid())
    os.close(os.open(errfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600))
    try:
        r = subprocess.run([DCVM, "relay", vm, str(port)], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=30)
        with open(errfile) as f:
            code, msg = (f.read().splitlines() + ["", ""])[:2]
    except subprocess.TimeoutExpired:
        raise Denied("finding the address of %s took over 30 seconds; try again" % vm, "failed")
    finally:
        os.unlink(errfile)
    if r.returncode != 0:
        if code not in EXIT:
            code = {2: "invalid-argument", 69: "libvirt-unavailable", 75: "busy", 77: "denied"}.get(r.returncode, "failed")
        lines = r.stderr.decode(errors="replace").strip().splitlines()
        raise Denied(msg or (lines[-1] if lines else "could not find the address of %s" % vm), code)
    ip = r.stdout.decode(errors="replace").strip()
    subnet = read_config().get("NETWORK_SUBNET") or "10.10.10"
    host = ip[len(subnet) + 1:] if ip.startswith(subnet + ".") else ""
    # Never the host itself or anything off the VM network, whatever the records say.
    if not IPV4.match(ip) or not re.fullmatch(r"[0-9]{1,3}", host) or not 2 <= int(host) <= 254:
        raise Denied("%s has no usable address (%s)" % (vm, clip(ip, 40)), "failed")
    return ip


def relay_connect(vm, ip, port):
    try:
        sock = socket.create_connection((ip, port), RELAY_CONNECT_TIMEOUT)
    except socket.timeout:
        raise Denied("%s did not answer on port %d within %d seconds" % (vm, port, RELAY_CONNECT_TIMEOUT), "failed")
    except OSError as e:
        raise Denied("cannot connect to port %d of %s: %s" % (port, vm, e.strerror or e), "failed")
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    for opt, value in (("TCP_KEEPIDLE", 60), ("TCP_KEEPINTVL", 10), ("TCP_KEEPCNT", 6)):
        sock.setsockopt(socket.IPPROTO_TCP, getattr(socket, opt), value)
    return sock


def splice(sock, fin, fout, conn=None, allowed=None):
    """Copies fin to the VM and the VM to fout: (bytes up, bytes down, how it ended, exit status)."""
    sock.setblocking(False)
    up, down, sent, got = bytearray(), bytearray(), 0, 0
    reading, tcp_open, half_closed = True, True, False
    next_check = time.monotonic() + RELAY_RECHECK
    while tcp_open or down:
        if allowed is not None and time.monotonic() >= next_check:
            if not allowed():
                return sent, got, "revoked", 1
            next_check = time.monotonic() + RELAY_RECHECK
        if not reading and not up and not half_closed and tcp_open:
            half_closed = True
            try:
                sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
        # Once the VM has closed, only what it sent is left to deliver.
        reads = [fd for fd, want in ((fin, tcp_open and reading and len(up) < RELAY_BUF), (sock, tcp_open and len(down) < RELAY_BUF),
                                     (conn, conn is not None)) if want]
        writes = ([sock] if up and tcp_open else []) + ([fout] if down else [])
        ready, writable, _ = select.select(reads, writes, [], None if allowed is None else max(0, next_check - time.monotonic()))
        if conn is not None and conn in ready:
            try:
                gone = not conn.recv(64)
            except OSError:
                gone = True
            if gone:
                return sent, got, "client-closed", 130
        if fin in ready:
            try:
                data = os.read(fin, RELAY_BUF - len(up))
            except BlockingIOError:
                # The caller may have set O_NONBLOCK on its own stdin; that is no end of input.
                data = None
            except OSError:
                data = b""
            if data is not None:
                up += data
                reading = bool(data)
        if sock in ready:
            try:
                data = sock.recv(RELAY_BUF - len(down))
            except BlockingIOError:
                data = None
            except OSError:
                return sent, got, "error", 1
            if data == b"":
                tcp_open = False
            elif data:
                down += data
        if up and sock in writable:
            try:
                n = sock.send(up)
            except BlockingIOError:
                n = 0
            except OSError:
                return sent, got, "error", 1
            del up[:n]
            sent += n
        if down and fout in writable:
            n = write_some(fout, down)
            if n is None:
                # Like a local command killed by SIGPIPE when its reader went away.
                return sent, got, "client-closed", 141 if WRITE_ERRNO == errno.EPIPE else 1
            del down[:n]
            got += n
    return sent, got, "vm-closed", 0


def relay(ctx, conn, argv, req, fds):
    vm, port = argv[1], int(argv[2])
    fin, fout = fds.get("stdin"), fds.get("stdout")
    if fin is None or fout is None:
        raise Denied("relay copies between your stdin and stdout; pass both", "invalid-argument")
    # A guest could write escape sequences to the caller's terminal.
    if os.isatty(fout):
        raise Denied("relay writes the VM's raw bytes to stdout, which is a terminal: use it as an ssh ProxyCommand "
                     "or pipe it to a program", "invalid-argument")
    ctx["relay_slots"] = take_relay_slot(ctx)
    # The command slot goes back, so open relays never hold up the user's other commands.
    if ctx.get("slot") is not None:
        os.close(ctx.pop("slot"))
    # Held across resolve and connect, so a delete can't hand the address to another VM in between.
    held = lock("vm-" + vm)
    try:
        first = registry_read(vm)
        if not relay_allowed(ctx, first, first):
            raise Denied("you have no VM named %s" % vm, "not-found")
        ip = relay_address(ctx, req, vm, port)
        sock = relay_connect(vm, ip, port)
    finally:
        os.close(held)
    audit(ctx, req.get("argv"), "start", extra={"ip": ip, "port": port})
    sent, got, end, rc = splice(sock, fin, fout, conn, lambda: relay_allowed(ctx, first, registry_read(vm)))
    sock.close()
    ctx["relay_end"] = {"bytes_up": sent, "bytes_down": got, "end": end}
    if end in ("revoked", "error"):
        code, msg = ("not-found", "you have no VM named %s any more; the relay ended" % vm) if end == "revoked" \
            else ("failed", "the connection to port %d of %s broke" % (port, vm))
        ctx["relay_error"] = {"code": code, "error": msg, "show": not say(fds.get("stderr"), msg, req)}
    return rc


def splice_main(args):
    if len(args) != 2 or not IPV4.match(args[0]) or not re.fullmatch(r"[1-9][0-9]{0,4}", args[1]) or int(args[1]) > 65535:
        say(2, "usage: dcvm-server.py --splice <ip> <port>", {})
        return 2
    try:
        sock = relay_connect(args[0], args[0], int(args[1]))
    except Denied as e:
        say(2, str(e), {})
        return EXIT[e.code]
    rc = splice(sock, 0, 1)[3]
    if rc == 1:
        say(2, "the connection to port %s of %s broke" % (args[1], args[0]), {})
    return rc


def main(args):
    global DRY_RUN, STATE, RUN, AUDIT, LIMITS, CONFIG, DCVM
    if args[:1] == ["--splice"]:
        sys.exit(splice_main(args[1:]))
    if args[:1] == ["--listen"]:
        path, opts = args[1], args[2:]
        while opts:
            o = opts.pop(0)
            if o == "--dry-run":
                DRY_RUN = True
            elif o == "--role":
                uid, role = opts.pop(0).split("=")
                ROLE_MAP[int(uid)] = role if role != "none" else None
            elif o == "--state":
                STATE = opts.pop(0)
                RUN = os.path.join(STATE, "run")
                AUDIT = os.path.join(STATE, "audit.log")
            elif o == "--limits":
                LIMITS = opts.pop(0)
            elif o == "--config":
                CONFIG = opts.pop(0)
            elif o == "--dcvm":
                DCVM = opts.pop(0)
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if os.path.exists(path):
            os.unlink(path)
        srv.bind(path)
        srv.listen(8)
        while True:
            conn, _ = srv.accept()
            if os.fork() == 0:
                srv.close()
                handle(conn)
                os._exit(0)
            conn.close()
            while True:
                try:
                    if os.waitpid(-1, os.WNOHANG)[0] == 0:
                        break
                except ChildProcessError:
                    break
    conn = socket.socket(fileno=0)
    handle(conn)


if __name__ == "__main__":
    main(sys.argv[1:])
