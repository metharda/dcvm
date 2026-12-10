"""dcvm client: runs as the user and hands the command to the dcvm socket."""

import _signal

# A KeyboardInterrupt before talk() takes over would print a traceback (main() checks this); _signal is built in, signal imports enum first.
EARLY_INT = []
_signal.signal(_signal.SIGINT, lambda _sig, _frame: EARLY_INT.append(1))

import fcntl
import json
import os
import re
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import time

# Started with stdin, stdout or stderr closed: /dev/null takes that number, so the socket or a file can't.
for _n, _name in enumerate(("stdin", "stdout", "stderr")):
    if getattr(sys, _name) is None:
        os.dup2(os.open(os.devnull, os.O_RDWR), _n)
        setattr(sys, _name, open(_n, "w" if _n else "r"))

SOCKET = os.environ.get("DCVM_SOCKET") or "/run/dcvm/dcvm.sock"
PROTOCOL = 2
API = 1
# The same codes and statuses as error_status in common.sh and EXIT in dcvm-server.py.
EXIT = {"invalid-argument": 2, "not-found": 1, "denied": 77, "quota-exceeded": 77, "busy": 75, "exists": 1,
        "exists-different": 1, "libvirt-unavailable": 69, "unsupported": 1, "internal": 70, "failed": 1,
        "interrupted": 130, "service-unavailable": 70, "version-mismatch": 70}
JSON = False
SECRET_OPTS = {"-p": "password", "--password": "password", "-r": "root_password",
               "--root-password": "root_password", "--tailscale-authkey": "tailscale_authkey"}
SECRET_ENV = {"DCVM_PASSWORD": "password", "DCVM_ROOT_PASSWORD": "root_password",
              "DCVM_TAILSCALE_AUTHKEY": "tailscale_authkey"}
# The server checks these and passes the port ranges on for admins only.
FORWARD_ENV = ("DCVM_VERBOSE", "NO_COLOR", "SSH_PORT_START", "HTTP_PORT_START")


def emit(stream, text):
    try:
        print(text, file=stream, flush=True)
    except OSError:
        # A full or closed stdout/stderr must not end in a traceback, or in Python's status 120 at exit.
        os.dup2(os.open(os.devnull, os.O_WRONLY), stream.fileno())


def envelope(code, msg):
    # Compact, so a user's output through the socket is byte for byte root's local output.
    emit(sys.stdout, json.dumps({"api": API, "error": {"code": code, "message": shown(msg)}}, separators=(",", ":")))


def shown(msg):
    # Messages echo arguments: no escape sequences reach the terminal (print_error's rule).
    return re.sub("[\x00-\x1f\x7f]", "?", msg)


def fail(msg, code="invalid-argument"):
    emit(sys.stderr, "error: %s" % shown(msg))
    if JSON:
        envelope(code, msg)
    sys.exit(EXIT[code])


def check_secret(name, key, val):
    lo, hi = (1, 4096) if key == "tailscale_authkey" else (4, 128)
    # validate_password's rule; YAML also breaks lines at U+0085, U+2028 and U+2029.
    if not lo <= len(val) <= hi or re.search("[\n\r\x85\u2028\u2029]", val):
        fail("%s must be %d-%d characters on one line" % (name, lo, hi))


def pull_secrets(argv):
    out, secrets, i = [], {}, 0
    creating = argv[:1] == ["create"]
    while i < len(argv):
        a = argv[i]
        opt, eq, val = a.partition("=")
        if opt not in SECRET_OPTS and a[:2] in ("-p", "-r") and len(a) > 2 and not a.startswith("--"):
            fail("write %s VALUE or %s=VALUE" % (a[:2], a[:2]))
        if opt in SECRET_OPTS:
            if argv[:1] == ["create-iso"]:
                fail("%s does nothing with an ISO: the installer sets up the OS" % opt)
            if not creating:
                fail("%s only goes with create" % opt)
            if not eq:
                if i + 1 >= len(argv) or argv[i + 1].startswith("-"):
                    fail("%s needs a value (or use %s=VALUE)" % (opt, opt))
                val = argv[i + 1]
                i += 1
            check_secret(opt, SECRET_OPTS[opt], val)
            secrets[SECRET_OPTS[opt]] = val
        else:
            out.append(a)
        i += 1
    iso = any((a.partition("=")[0] in ("-o", "--os")) and not re.match(r"^(?:[1-9]|10)\Z", a.partition("=")[2] or (argv[n + 1] if n + 1 < len(argv) else "1"))
              for n, a in enumerate(argv))
    for var, key in SECRET_ENV.items():
        # An agent's environment may carry these for cloud images; an ISO create would refuse them.
        if iso:
            continue
        if os.environ.get(var) and key not in secrets and creating:
            check_secret(var, key, os.environ[var])
            secrets[key] = os.environ[var]
    return out, secrets


class Files:
    def __init__(self):
        self.fds = [0, 1, 2]
        self.rename = None

    def add(self, fd):
        self.fds.append(fd)
        return "fd:%d" % (len(self.fds) - 1)


def open_input(files, path, what):
    try:
        # O_NONBLOCK so a FIFO can't hang us; only regular files are passed on.
        fd = os.open(os.path.expanduser(path), os.O_RDONLY | os.O_NONBLOCK)
    except OSError as e:
        fail("cannot open %s %s: %s" % (what, path, e.strerror))
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        fail("%s %s is not a regular file" % (what, path))
    os.set_blocking(fd, True)
    return files.add(fd)


def attach_files(argv, files):
    if not argv:
        return argv
    out = list(argv)
    cmd = out[0]
    if cmd == "create":
        for i, a in enumerate(out):
            opt, eq, val = a.partition("=")
            if opt in ("-o", "--os"):
                v = val if eq else (out[i + 1] if i + 1 < len(out) else "")
                if v and not re.match(r"^(?:[1-9]|10)\Z", v) and ("/" in v or v.endswith(".iso") or os.path.exists(v)):
                    ref = open_input(files, v, "ISO")
                    if eq:
                        out[i:i + 1] = [opt, ref]
                    else:
                        out[i + 1] = ref
                break
    elif cmd == "create-iso":
        rebuilt, i = [], 0
        while i < len(out):
            opt, eq, val = out[i].partition("=")
            if opt in ("--iso", "-o") and (eq or i + 1 < len(out)):
                if "--iso" in rebuilt:
                    fail("give --iso once")
                if not eq:
                    i += 1
                    val = out[i]
                rebuilt += ["--iso", open_input(files, val, "ISO")]
            else:
                rebuilt.append(out[i])
            i += 1
        out = rebuilt
    elif cmd == "restore" or out[:2] == ["backup", "restore"]:
        for i, a in enumerate(out):
            opt, eq, val = a.partition("=")
            if opt == "--base":
                v = val if eq else (out[i + 1] if i + 1 < len(out) else "")
                # An empty or option-looking value is the module's usage error; a path is read from the caller's cwd.
                if v and not v.startswith("-"):
                    out[i:i + (1 if eq else 2)] = ["--base", open_input(files, v, "base image")]
                break
    elif cmd in ("import",) or out[:2] == ["backup", "import"]:
        k = 1 if cmd == "import" else 2
        if len(out) > k:
            out[k] = open_input(files, out[k], "archive")
    elif out[:2] == ["backup", "export"] and "--json" not in out and len(out) - out.count("--full") >= 3:
        full = ["--full"] if "--full" in out else []
        rest = [a for a in out[2:] if a != "--full"]
        dest = "."
        looks_like_id = re.match(r"^(latest|[0-9]{8}_[0-9]{6}|[0-9]{2}\.[0-9]{2}\.[0-9]{4}(-[0-9]+)?)\Z", rest[1]) if len(rest) == 2 else None
        if len(rest) == 3 or (len(rest) == 2 and not looks_like_id and (os.path.isdir(os.path.expanduser(rest[1])) or "/" in rest[1])):
            dest = rest.pop()
            if not os.path.isdir(os.path.expanduser(dest)):
                fail("%s is not a folder" % dest)
        vm = rest[0]
        label = rest[1] if len(rest) > 1 else "latest"
        if not re.match(r"^[A-Za-z0-9_][A-Za-z0-9_-]{2,63}\Z", vm) or not re.match(r"^[0-9A-Za-z._:-]{1,64}\Z", label) or label.startswith("fd:"):
            fail("usage: dcvm backup export <vm> [id|latest] [folder] [--full]")
        prefix = os.path.join(os.path.expanduser(dest), vm + "-")
        name = "%s%s.tar.gz" % (prefix, label.replace(":", ""))
        if re.match(r"^[0-9]{8}_[0-9]{6}\Z", label) and os.path.exists(name):
            fail("%s already exists" % name, "exists")
        tmp = name + ".part"
        try:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except OSError as e:
            fail("cannot create %s: %s" % (tmp, e.strerror), "failed")
        files.rename = (tmp, name, prefix)
        out = out[:2] + rest + [files.add(fd)] + full
    return out


def backup_id(path):
    try:
        with tarfile.open(path, "r|gz") as tar:
            m = tar.next()
            if m is not None and m.name in ("./manifest.txt", "manifest.txt") and m.isfile() and m.size < 65536:
                found = re.search(r"^backup_date=([0-9]{8}_[0-9]{6})$", tar.extractfile(m).read().decode("utf-8", "replace"), re.M)
                return found.group(1) if found else None
    except (OSError, EOFError, tarfile.TarError):
        pass
    return None


def read_key(ssh):
    for name in ("id_ed25519.pub", "id_ecdsa.pub", "id_rsa.pub"):
        try:
            # O_NONBLOCK so a FIFO can't hang us; only a regular file is a key.
            with open(os.open(os.path.join(ssh, name), os.O_RDONLY | os.O_NONBLOCK)) as f:
                if stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                    return f.read(16384).strip()
        except OSError:
            continue
    return None


def public_key():
    ssh = os.path.join(os.path.expanduser("~"), ".ssh")
    key = os.path.join(ssh, "id_ed25519")
    try:
        os.makedirs(ssh, mode=0o700, exist_ok=True)
        lock = open(os.open(os.path.join(ssh, ".dcvm-keygen.lock"), os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NONBLOCK, 0o600), "a")
    except OSError:
        return read_key(ssh)
    with lock:
        # Creates started together must not each make a key, nor read a .pub still being written; polled, so Ctrl-C still works.
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if EARLY_INT:
                    fail("interrupted before the command was sent", "interrupted")
                time.sleep(0.1)
            except OSError:
                return read_key(ssh)
        found = read_key(ssh)
        if found is not None:
            return found
        if os.path.lexists(key) or os.path.lexists(key + ".pub"):
            emit(sys.stderr, "dcvm: %s has no readable .pub file; the VM gets no SSH key of yours" % key)
            return None
        try:
            made = subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        except OSError:
            made = False
        if not made:
            return None
        # Kept whatever the create's outcome: a create started at the same time may already have sent it.
        emit(sys.stderr, "dcvm: created an SSH key for you in %s" % key)
        return read_key(ssh)


def columns():
    for fd in (2, 1, 0):
        try:
            return os.get_terminal_size(fd).columns
        except OSError:
            continue
    return 80


def recv_exact(conn, n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            return None
        data += chunk
    return data


def main(argv):
    global JSON
    JSON = "--json" in argv
    if EARLY_INT:
        fail("interrupted before the command was sent", "interrupted")
    argv, secrets = pull_secrets(argv)
    files = Files()
    argv = attach_files(argv, files)
    req = {"v": PROTOCOL, "argv": argv, "stdin": 0, "stdout": 1, "stderr": 2,
           "term": os.environ.get("TERM", "dumb"), "cols": columns(),
           "origin": os.environ.get("DCVM_ORIGIN") or ("terminal" if os.isatty(0) and os.isatty(1) else "agent"),
           "env": {k: os.environ[k] for k in FORWARD_ENV if k in os.environ}}
    if secrets:
        req["secrets"] = secrets
    try:
        conn = connect()
        # After connecting: someone the socket turns away must not get a key made in ~/.ssh.
        if argv[:1] == ["create"] and "--without-ssh-key" not in argv:
            key = public_key()
            if key:
                req["pubkey"] = key
        if EARLY_INT:
            fail("interrupted before the command was sent", "interrupted")
        sys.exit(talk(json.dumps(req).encode(), files, conn))
    finally:
        if files.rename and os.path.exists(files.rename[0]):
            os.unlink(files.rename[0])


def connect():
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    where = "%s (from DCVM_SOCKET)" % SOCKET if os.environ.get("DCVM_SOCKET") else SOCKET
    try:
        conn.connect(SOCKET)
    except OSError as e:
        try:
            other = not stat.S_ISSOCK(os.stat(SOCKET).st_mode)
        except PermissionError:
            fail("cannot reach %s: a folder on that path is closed to you" % where, "service-unavailable")
        except OSError:
            other = False
        if other:
            fail("%s is not a socket, so not the dcvm service" % where, "service-unavailable")
        if isinstance(e, FileNotFoundError):
            fail("the dcvm service is not running (%s missing); ask an admin to run: sudo dcvm doctor --fix" % where, "service-unavailable")
        if isinstance(e, PermissionError) and "DCVM_SOCKET" in os.environ:
            fail("cannot reach %s: permission denied" % where, "service-unavailable")
        if isinstance(e, PermissionError):
            fail("you are not in the dcvm group (or haven't logged in again since being added); ask an admin: sudo dcvm user add %s" % os.environ.get("USER", "<you>"), "denied")
        fail("cannot reach the dcvm service at %s: %s; ask an admin to run: sudo dcvm doctor --fix" % (where, e.strerror or e), "service-unavailable")
    return conn


def talk(data, files, conn):
    if len(data) > 262144:
        fail("the command is too long")
    try:
        conn.sendmsg([struct.pack(">I", len(data)) + data], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("%di" % len(files.fds), *files.fds))])
    except OSError:
        # The server may refuse before reading the request; its answer is still there to read.
        pass
    for fd in files.fds[3:]:
        os.close(fd)
    interrupts = [0]

    def on_int(_sig, _frame):
        interrupts[0] += 1
        if interrupts[0] == 1:
            try:
                conn.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            emit(sys.stderr, "\ndcvm: cancelling (an operation that changes a VM finishes safely first); Ctrl-C again to leave")
        else:
            if files.rename and os.path.exists(files.rename[0]):
                os.unlink(files.rename[0])
            if JSON:
                envelope("interrupted", "interrupted")
            os._exit(130)

    def on_term(sig, _frame):
        sys.exit(128 + sig)

    signal.signal(signal.SIGINT, on_int)
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGHUP, on_term)
    if EARLY_INT:
        # Ctrl-C after main() last looked, before on_int took over: the command is sent, so cancel it.
        on_int(signal.SIGINT, None)
    try:
        head = recv_exact(conn, 4)
        resp = json.loads(recv_exact(conn, struct.unpack(">I", head)[0]).decode())
        rc = resp["exit"]
        if not isinstance(rc, int):
            raise ValueError
    except (ValueError, TypeError, KeyError, AttributeError, OSError, struct.error):
        fail("the dcvm service ended without an answer; ask an admin to check: journalctl -u 'dcvm@*'", "internal")
    if "v" not in resp:
        # A service from before 1.0 refuses this protocol without naming its own.
        fail("the dcvm service is older than this dcvm client (it does not speak protocol %d); "
             "ask an admin to update it: sudo dcvm self-update" % PROTOCOL, "version-mismatch")
    if (rc == 70 or resp.get("show")) and resp.get("error"):
        emit(sys.stderr, "error: %s" % shown(str(resp["error"])))
    code = resp.get("code") if resp.get("code") in EXIT else None
    if JSON and code:
        envelope(code, str(resp.get("error") or code))
    if files.rename:
        tmp, name, prefix = files.rename
        if rc == 0 and os.path.getsize(tmp) > 0:
            # The module resolves latest and dd.mm.yyyy[-N]; the package is named after the backup it holds.
            bid = backup_id(tmp)
            if bid:
                name = "%s%s.tar.gz" % (prefix, bid)
            if os.path.exists(name):
                fail("%s already exists; delete it or export to another folder" % name, "exists")
            os.replace(tmp, name)
            emit(sys.stderr, "dcvm: exported to %s" % name)
    rc = 128 - rc if rc < 0 else rc
    # A refusal keeps its own status; a module killed by the cancel printed nothing, so this answers for it.
    if interrupts[0] and not code and rc > 128 and rc != 130:
        if JSON:
            envelope("interrupted", "interrupted")
        return 130
    return rc


if __name__ == "__main__":
    main(sys.argv[1:])
